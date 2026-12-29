//! Batched folds (scan_batch.sig, docs/SQL_BATCH_FOLDS.md): every filtered,
//! star-joined and factorized fold gives the same rows a zone at a time, row
//! by row, and by ordinary evaluation (the oracle adds a tautology over two
//! relations or an expression no kernel takes). Covers one-class, byte-wide
//! and wide dimension maps, NULL and dangling keys, sums past 64 bits,
//! clustered columns whose zones decide a predicate, expression filters,
//! CASE arguments, DISTINCT bitmaps, scan holes and helper lanes.
const std = @import("std");
const sql = @import("sql");
const lanes_module = @import("lane_pool");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 6, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .relations = 8, .expr_nodes = 4096,
};
const Db = sql.Database(config);
const Pool = lanes_module.LanePool(7);
const n: usize = 80_000;
const work_rows: usize = 32768;

var db: Db = .{};
var results: [2]Db.Result = @splat(.{});
var result_memory: [2][8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [256 << 20]u8 align(64) = undefined;
var pool: Pool = .{};
var assertions: usize = 0;
var batched: usize = 0;
var statements: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("scan batch assertion {d}\n", .{assertions});
        return error.ScanBatchContract;
    }
}

fn run(source: []const u8, slot: usize) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &results[slot]) catch |err| {
        std.debug.print("scan batch execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

fn exec(source: []const u8) !void {
    db.workspace.query.lanes = null;
    try run(source, 0);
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

/// `shape` has one `{s}` for the oracle's extra conjunct. `batch`: the fast
/// form is meant to fold a zone at a time (reported when it does not).
fn pair(comptime shape: []const u8, comptime tautology: []const u8, args: anytype, batch: bool) !void {
    var fast_text: [2048]u8 = undefined;
    var oracle_text: [2048]u8 = undefined;
    const fast = try std.fmt.bufPrint(&fast_text, shape, args ++ .{""});
    const oracle = try std.fmt.bufPrint(&oracle_text, shape, args ++ .{tautology});
    db.workspace.query.lanes = null;
    db.workspace.query.batch_min_rows = std.math.maxInt(usize);
    try run(oracle, 0);
    for ([_]usize{ std.math.maxInt(usize), 0 }) |least| for ([_]usize{ 0, 3, pool.count }) |helpers| {
        db.workspace.query.batch_min_rows = least;
        db.workspace.query.lanes = if (helpers == 0) null else .{ .ptr = &pool, .helpers = helpers, .run = &Pool.runOpaque };
        try run(fast, 1);
        const scans = db.workspace.query.stream_stats.batch_scans;
        same() catch |err| {
            std.debug.print("batch {s}, {d} helpers differ: {s}\n", .{ if (least == 0) "on" else "off", helpers, fast });
            return err;
        };
        if (least != 0) try check(scans == 0) else {
            // Another kernel may answer a shape first; the total is checked.
            if (batch and scans == 0 and helpers == 0) std.debug.print("not batched: {s}\n", .{fast});
            batched += scans;
        }
    };
    db.workspace.query.lanes = null;
    db.workspace.query.batch_min_rows = 4 * 16384;
    statements += 1;
}

fn stars(r: std.Random) !void {
    const seq = r.intRangeAtMost(i64, 0, n);
    const width = r.intRangeAtMost(i64, 100, n);
    const taut = " AND f.seq + 0 * a.id <> -7";
    // One class (a bit map), clustered predicate, NULL foreign keys, sums past i64.
    try pair("SELECT a.flag, COUNT(*), COUNT(f.q), SUM(f.q), SUM(f.big), AVG(f.big), MIN(f.big), MAX(f.w) FROM facts f JOIN one a ON a.id = f.k" ++
        " WHERE f.seq >= {d} AND f.seq < {d}{s} GROUP BY a.flag ORDER BY 1", taut, .{ seq, seq + width }, true);
    // A few classes (a byte map) and a fact key.
    try pair("SELECT a.grp, f.w, COUNT(*), SUM(f.q), SUM(f.q * f.w - 3), COUNT(DISTINCT f.k) FROM facts f JOIN few a ON a.id = f.k" ++
        " WHERE f.seq <> {d} AND a.id % 3 <> 1{s} GROUP BY a.grp, f.w ORDER BY 1, 2", taut, .{seq}, true);
    // More classes than a byte holds, two joins over the same table's keys.
    try pair("SELECT a.grp, COUNT(*), SUM(f.w) FROM facts f JOIN many a ON a.id = f.k JOIN one b ON b.id = f.w" ++
        " WHERE f.q + f.w > 9 AND f.seq > {d}{s} GROUP BY a.grp ORDER BY 1", taut, .{seq}, true);
    // CASE arguments with and without ELSE, constants, a NULL condition column.
    try pair("SELECT a.grp, SUM(CASE WHEN f.q > 3 THEN f.w ELSE 0 END), SUM(CASE WHEN f.q > 3 THEN f.big END), SUM(CASE WHEN f.seq > {d} THEN 1 END)," ++
        " MIN(CASE WHEN f.w > 2 THEN f.q ELSE 0 END) FROM facts f JOIN few a ON a.id = f.k WHERE f.w IN (0, 2, 3, 5, 8){s} GROUP BY a.grp ORDER BY 1",
        taut, .{seq}, true);
    // The rows of a zone nobody selects, and of none at all.
    try pair("SELECT a.grp, COUNT(*) FROM facts f JOIN few a ON a.id = f.k WHERE f.seq = {d}{s} GROUP BY a.grp ORDER BY 1", taut, .{seq}, false);
    try pair("SELECT a.grp, COUNT(*) FROM facts f JOIN few a ON a.id = f.k WHERE f.seq > {d}{s} GROUP BY a.grp ORDER BY 1", taut, .{@as(i64, n) * 2}, false);
}

fn filtered(r: std.Random) !void {
    const seq = r.intRangeAtMost(i64, 0, n);
    const width = r.intRangeAtMost(i64, 100, n);
    // COALESCE keeps the conjunct out of every kernel.
    const taut = " AND COALESCE(f.seq, 0) <> -7";
    try pair("SELECT f.q, COUNT(*), COUNT(f.k), SUM(f.w), SUM(f.big), MIN(f.k), MAX(f.big) FROM facts f" ++
        " WHERE f.w >= 3 AND f.seq BETWEEN {d} AND {d}{s} GROUP BY f.q ORDER BY 1", taut, .{ seq, seq + width }, true);
    try pair("SELECT COUNT(*), SUM(f.q), AVG(f.q * f.w), SUM(f.seq - f.w) FROM facts f WHERE f.w * 2 + f.q > 11 AND f.seq > {d}{s}", taut, .{seq}, true);
    try pair("SELECT f.w, SUM(f.k), COUNT(f.q) FROM facts f WHERE f.k NOT IN (1, 5, 9) AND f.seq < {d}{s} GROUP BY f.w ORDER BY 1", taut, .{seq}, true);
    // Joined to a dimension with a key-only ON: the factorized fold, and an
    // IN-subquery as a membership bitmap.
    try pair("SELECT a.name, COUNT(*), SUM(f.w), COUNT(f.q) FROM facts f JOIN few a ON a.id = f.k WHERE f.seq >= {d} AND f.w <> 4{s} GROUP BY a.name ORDER BY 1",
        " AND f.seq + 0 * a.id <> -7", .{seq}, false);
    try pair("SELECT a.name, COUNT(*), SUM(f.w) FROM facts f JOIN few a ON a.id = f.k WHERE f.k IN (SELECT o.id FROM one o WHERE o.flag = 1) AND f.seq >= {d}{s} GROUP BY a.name ORDER BY 1",
        " AND f.seq + 0 * a.id <> -7", .{seq}, false);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = 8192, .versions = 16384 });
    budgets[0] = .{ .rows = n + 64, .versions = 2 * n + 4096 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("scan batch fixture needs {d} storage bytes\n", .{bytes});
        return error.ScanBatchContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    for (&results, &result_memory) |*result, *memory| try result.bindMemory(memory, 8192);
    try pool.start(6, 7, null);
    defer pool.stop();

    // seq grows with the row position, so its zones decide range predicates.
    try exec("CREATE TABLE facts(id INT PRIMARY KEY,seq INT NOT NULL,k INT,q INT,w INT NOT NULL,big BIGINT)");
    try exec("CREATE TABLE one(id INT PRIMARY KEY,flag INT NOT NULL)");
    try exec("CREATE TABLE few(id INT PRIMARY KEY,grp INT NOT NULL,name TEXT NOT NULL)");
    try exec("CREATE TABLE many(id INT PRIMARY KEY,grp INT NOT NULL)");
    try exec("INSERT INTO one SELECT i, 1 FROM generate_series(0, 4000) i WHERE i % 5 <> 2");
    try exec("INSERT INTO few SELECT i, i % 11, 'name ' || (i % 7) FROM generate_series(0, 3900) i WHERE i % 13 <> 6");
    try exec("INSERT INTO many SELECT i, i % 700 FROM generate_series(0, 4100) i");
    var text: [1024]u8 = undefined;
    var low: usize = 1;
    while (low <= n) : (low += 8000) {
        // Keys up to 4,200: some dangle in every dimension.
        try exec(try std.fmt.bufPrint(&text,
            "INSERT INTO facts SELECT i, i + 5, CASE WHEN i % 23 = 0 THEN NULL ELSE (i * 742938285) % 2147483647 % 4200 END, " ++
            "CASE WHEN i % 17 = 0 THEN NULL ELSE (i * 1226874159) % 2147483647 % 9 - 2 END, (i * 630360016) % 2147483647 % 10, " ++
            "CASE WHEN i % 41 = 0 THEN NULL ELSE 4611686018427387904 - i * 1000003 END FROM generate_series({d}::bigint, {d}) i", .{ low, @min(low + 7999, n) }));
    }
    var rng = std.Random.DefaultPrng.init(52);
    for (0..4) |_| {
        try stars(rng.random());
        try filtered(rng.random());
    }
    // Holes in the slots and in the live flags, a whole zone deleted.
    try exec("DELETE FROM facts WHERE id % 7 = 3 OR id BETWEEN 20000 AND 23000");
    try exec("UPDATE facts SET w = w + 1, q = NULL WHERE id % 97 = 1");
    for (0..4) |_| {
        try stars(rng.random());
        try filtered(rng.random());
    }
    // At least one of a statement's three batch runs, on average.
    try check(batched >= statements);
    std.debug.print("PASS SQL scan batch: {d} assertions, {d} statements, {d} batched scans\n", .{ assertions, statements, batched });
}
