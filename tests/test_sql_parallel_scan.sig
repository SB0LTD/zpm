//! Filtered folds on scan lanes (docs/SQL_FILTERED_FOLDS.md): every filtered
//! single-table fold must return exactly what row evaluation returns, and the
//! same rows whether it runs on one thread, on helper lanes run serially in
//! either order, or on a real pool. Oracles spell each WHERE so no compact
//! predicate can be formed (`col + 0 * (other / 1)`), which keeps row evaluation.
const std = @import("std");
const sql = @import("sql");
const lanes_module = @import("lane_pool");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 2, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .relations = 4, .expr_nodes = 2048,
};
const Db = sql.Database(config);
const Pool = lanes_module.LanePool(7);
const n: usize = 150_000;

var db: Db = .{};
var results: [2]Db.Result = @splat(.{});
var result_memory: [2][8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [256 << 20]u8 align(64) = undefined;
var pool: Pool = .{};
var assertions: usize = 0;
var folds: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("parallel scan assertion {d}\n", .{assertions});
        return error.ParallelScanContract;
    }
}

const Task = *const fn (arg: *anyopaque, lane: usize, lanes: usize) void;
/// Helpers first, last helper first: it claims every chunk.
fn serialRun(_: *anyopaque, wanted: usize, task: Task, arg: *anyopaque) usize {
    const lanes = wanted + 1;
    var lane = lanes;
    while (lane > 1) {
        lane -= 1;
        task(arg, lane, lanes);
    }
    task(arg, 0, lanes);
    return lanes;
}
/// Lane 0 first: helpers merge empty states.
fn leadRun(_: *anyopaque, wanted: usize, task: Task, arg: *anyopaque) usize {
    const lanes = wanted + 1;
    task(arg, 0, lanes);
    for (1..lanes) |lane| task(arg, lane, lanes);
    return lanes;
}
var token: u8 = 0;

fn run(source: []const u8, slot: usize) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &results[slot]) catch |err| {
        std.debug.print("parallel scan execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

fn same() !void {
    const a = &results[0];
    const b = &results[1];
    try check(a.row_count == b.row_count and a.column_count == b.column_count);
    for (0..a.row_count, 0..b.row_count) |x_index, y_index| for (0..a.column_count) |column| {
        try check(std.meta.activeTag(a.row(x_index)[column]) == std.meta.activeTag(b.row(y_index)[column]));
        try check(Db.compareCells(&a.row(x_index)[column], &b.row(y_index)[column]) == 0);
    };
}

fn exec(source: []const u8) !void {
    db.workspace.query.lanes = null;
    try run(source, 0);
}

/// `fast` (a filtered fold) against `oracle` (row evaluation, one thread),
/// then `fast` on every lane runner.
fn compare(fast: []const u8, oracle: []const u8) !void {
    db.workspace.query.lanes = null;
    try run(oracle, 0);
    try check(db.workspace.query.stream_stats.filtered_fold_plans == 0);
    try run(fast, 1);
    if (db.workspace.query.stream_stats.filtered_fold_plans != 1) std.debug.print("no filtered fold: {s}\n", .{fast});
    try check(db.workspace.query.stream_stats.filtered_fold_plans == 1);
    same() catch |err| {
        std.debug.print("fold differs from row evaluation ({d} vs {d} rows): {s}\n", .{ results[1].row_count, results[0].row_count, fast });
        return err;
    };
    const hooks = [_]struct { ptr: *anyopaque, helpers: usize, run: @TypeOf(&serialRun) }{
        .{ .ptr = &token, .helpers = 3, .run = &serialRun },
        .{ .ptr = &token, .helpers = 2, .run = &leadRun },
        .{ .ptr = &pool, .helpers = pool.count, .run = &Pool.runOpaque },
    };
    for (hooks, 0..) |hook, which| {
        if (hook.helpers == 0) continue;
        db.workspace.query.lanes = .{ .ptr = hook.ptr, .helpers = hook.helpers, .run = hook.run };
        try run(fast, 1);
        try check(db.workspace.query.stream_stats.filtered_fold_plans == 1);
        if (db.workspace.query.stream_stats.lane_scans == 0) std.debug.print("no lanes with runner {d}: {s}\n", .{ which, fast });
        try check(db.workspace.query.stream_stats.lane_scans >= 1);
        same() catch |err| {
            std.debug.print("lane runner {d} differs ({d} vs {d} rows): {s}\n", .{ which, results[1].row_count, results[0].row_count, fast });
            return err;
        };
    }
    db.workspace.query.lanes = null;
    folds += 1;
}

var fast_text: [1024]u8 = undefined;
var oracle_text: [1024]u8 = undefined;
/// The same statement with `{w}` replaced by the compact and the
/// row-evaluated spelling of one WHERE.
fn pair(comptime shape: []const u8, compact: []const u8, evaluated: []const u8) !void {
    const fast = try std.fmt.bufPrint(&fast_text, shape, .{compact});
    const oracle = try std.fmt.bufPrint(&oracle_text, shape, .{evaluated});
    try compare(fast, oracle);
}

fn round(seed: u64) !void {
    var rng = std.Random.DefaultPrng.init(seed);
    const r = rng.random();
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    for (0..6) |_| {
        const low = r.intRangeAtMost(i64, 0, 50_000);
        const high = low + r.intRangeAtMost(i64, 0, 20_000);
        const day = r.intRangeAtMost(i64, 0, 700);
        const span = r.intRangeAtMost(i64, 0, 120);
        // Raw measure range, grouped by a 300-key store column.
        try pair("SELECT store, COUNT(*), SUM(amount), SUM(qty), AVG(qty), COUNT(note) FROM sales WHERE {s} GROUP BY store ORDER BY store",
            try std.fmt.bufPrint(&a, "amount BETWEEN {d} AND {d}", .{ low, high }),
            try std.fmt.bufPrint(&b, "amount + 0 * (qty / 1) BETWEEN {d} AND {d}", .{ low, high }));
        // Date range on the date-ordered column (zone maps), no GROUP BY.
        try pair("SELECT COUNT(*), SUM(amount), SUM(cost), AVG(amount) FROM sales WHERE {s}",
            try std.fmt.bufPrint(&a, "day >= {d} AND day < {d}", .{ day, day + span }),
            try std.fmt.bufPrint(&b, "day + 0 * (qty / 1) >= {d} AND day + 0 * (qty / 1) < {d}", .{ day, day + span }));
        // Several conjuncts, a linear form and an IN list; 5,000 customer keys.
        try pair("SELECT cust, COUNT(*), SUM(amount) FROM sales WHERE {s} GROUP BY cust ORDER BY 3 DESC, 1 LIMIT 20",
            try std.fmt.bufPrint(&a, "day >= {d} AND store IN (1,2,3,5,8,13,21) AND qty * 2 > {d}", .{ day, @mod(span, 12) }),
            try std.fmt.bufPrint(&b, "day + 0 * (qty / 1) >= {d} AND store + 0 * (qty / 1) IN (1,2,3,5,8,13,21) AND qty * 2 + 0 * (day / 1) > {d}", .{ day, @mod(span, 12) }));
        // MIN/MAX of measures and nullable columns; an id window (zone maps).
        try pair("SELECT store, COUNT(*), MIN(amount), MAX(cost), MIN(note), MAX(note), MAX(qty) FROM sales WHERE {s} GROUP BY store ORDER BY store",
            try std.fmt.bufPrint(&a, "amount BETWEEN {d} AND {d}", .{ low, high }),
            try std.fmt.bufPrint(&b, "amount + 0 * (qty / 1) BETWEEN {d} AND {d}", .{ low, high }));
        try pair("SELECT COUNT(*), SUM(amount), MAX(cost), MIN(amount), MIN(note) FROM sales WHERE {s}",
            try std.fmt.bufPrint(&a, "id BETWEEN {d} AND {d}", .{ low, low + 20_000 }),
            try std.fmt.bufPrint(&b, "id + 0 * (qty / 1) BETWEEN {d} AND {d}", .{ low, low + 20_000 }));
        // Nullable key and measures.
        try pair("SELECT note, COUNT(*), COUNT(note), SUM(note), SUM(amount) FROM sales WHERE {s} GROUP BY note ORDER BY note",
            try std.fmt.bufPrint(&a, "amount > {d}", .{low}),
            try std.fmt.bufPrint(&b, "amount + 0 * (qty / 1) > {d}", .{low}));
    }
    // The summaries' declined tautology, and an empty selection.
    try pair("SELECT store, COUNT(*), SUM(amount) FROM sales WHERE {s} GROUP BY store ORDER BY store", "id + 0 <> -5", "id + 0 * (qty / 1) <> -5");
    try pair("SELECT COUNT(*), SUM(amount), AVG(qty) FROM sales WHERE {s}", "amount < -1", "amount + 0 * (qty / 1) < -1");
    try pair("SELECT store, COUNT(*), SUM(amount) FROM sales WHERE {s} GROUP BY store", "amount < -1", "amount + 0 * (qty / 1) < -1");
    try pair("SELECT MIN(amount), MAX(note), COUNT(note) FROM sales WHERE {s}", "amount < -1", "amount + 0 * (qty / 1) < -1");
    try pair("SELECT note, MIN(amount), MAX(amount) FROM sales WHERE {s} GROUP BY note ORDER BY note", "note >= 3 AND amount > 100", "note + 0 * (qty / 1) >= 3 AND amount + 0 * (qty / 1) > 100");
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = 64, .versions = 128 });
    budgets[0] = .{ .rows = n + 64, .versions = 2 * n + 8192 };
    const refs = try Db.queryReferenceCount(32768);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("parallel scan fixture needs {d} storage bytes\n", .{bytes});
        return error.ParallelScanContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, 32768);
    for (&results, &result_memory) |*result, *memory| try result.bindMemory(memory, 8192);
    try pool.start(6, 7, null);
    defer pool.stop();
    try exec("CREATE TABLE sales (id BIGINT PRIMARY KEY, day INT NOT NULL, store INT NOT NULL, cust INT NOT NULL, qty INT NOT NULL, amount BIGINT NOT NULL, cost BIGINT NOT NULL, note INT)");
    var text: [1024]u8 = undefined;
    var low: usize = 0;
    while (low < n) : (low += 7000) {
        const high = @min(low + 6999, n - 1);
        try exec(try std.fmt.bufPrint(&text, "INSERT INTO sales SELECT i, i / 210, (i * 7) % 300, (i * 13) % 5000, 1 + i % 10, (i * 7919) % 60000, (i * 104729) % 30000, " ++
            "CASE WHEN i % 7 = 0 THEN NULL ELSE i % 11 END FROM generate_series({d}::bigint, {d}) i", .{ low, high }));
    }
    try round(1);
    // Directory holes and updated measures change the live masks and hulls.
    try exec("DELETE FROM sales WHERE id % 97 = 3");
    try exec("UPDATE sales SET amount = amount + 70000 WHERE id % 1013 = 1");
    try exec("UPDATE sales SET day = 5 WHERE id % 4099 = 2");
    try round(2);
    std.debug.print("PASS SQL parallel scan: {d} assertions, {d} filtered folds each on 4 runners, {d} helper lanes in the pool\n", .{ assertions, folds, pool.count });
}
