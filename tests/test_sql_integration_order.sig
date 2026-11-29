//! Integration check (bench/integration): the planner lane's stored-order
//! branch reads `WHERE .. ORDER BY <stored order>` without LIMIT through
//! the filter scan and sorts nothing; the scan lane's filter scan may split
//! that scan across lanes. On the merged code the branch passes the lane
//! hook, so the lanes must hand back the physical order the branch relies
//! on. Over a table large enough for many chunks, each ordered statement
//! must return exactly the rows, in the order, of the same statement with
//! lanes off, with helper lanes run serially in both orders and on a real
//! pool, ascending and descending, before and after deletes, and EXPLAIN
//! ANALYZE must report the filter scan (no Sort node) while lanes ran.
const std = @import("std");
const sql = @import("sql");
const lanes_module = @import("lane_pool");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 8, .columns = 4, .rows_per_table = 2, .text_bytes = 128, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .nulls_first_ascending = false, .relations = 8, .expr_nodes = 4096,
};
const Db = sql.Database(config);
const Pool = lanes_module.LanePool(7);
const n: usize = 300_000;
const work_rows: usize = 32768;

var db: Db = .{};
var results: [4]Db.Result = @splat(.{});
var result_memory: [4][8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [640 << 20]u8 align(64) = undefined;
var pool: Pool = .{};
var assertions: usize = 0;
var lane_runs: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("integration order assertion {d}\n", .{assertions});
        return error.IntegrationOrderContract;
    }
}

const Task = *const fn (arg: *anyopaque, lane: usize, lanes: usize) void;
/// Every helper first, in reverse order, then lane 0.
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
/// Lane 0 first, then the helpers.
fn leadRun(_: *anyopaque, wanted: usize, task: Task, arg: *anyopaque) usize {
    const lanes = wanted + 1;
    task(arg, 0, lanes);
    for (1..lanes) |lane| task(arg, lane, lanes);
    return lanes;
}
var serial_token: u8 = 0;

fn run(source: []const u8, slot: usize) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &results[slot]) catch |err| {
        std.debug.print("integration order execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

fn exec(source: []const u8) !void {
    try run(source, 3);
}

fn laneScans() usize {
    return db.workspace.query.stream_stats.lane_scans + db.workspace.query.read_stats.lane_scans;
}

fn same(a: *const Db.Result, b: *const Db.Result) !void {
    try check(a.row_count == b.row_count and a.column_count == b.column_count);
    for (a.rows[0..a.row_count], b.rows[0..b.row_count]) |x, y| for (0..a.column_count) |column| {
        try check(std.meta.activeTag(x.cells[column]) == std.meta.activeTag(y.cells[column]));
        try check(Db.compareCells(&x.cells[column], &y.cells[column]) == 0);
    };
}

/// `b` holds the rows of `a` in the opposite order.
fn reversed(a: *const Db.Result, b: *const Db.Result) !void {
    try check(a.row_count == b.row_count and a.column_count == b.column_count);
    for (0..a.row_count) |row| for (0..a.column_count) |column| {
        try check(Db.compareCells(&a.rows[row].cells[column], &b.rows[b.row_count - 1 - row].cells[column]) == 0);
    };
}

/// The first column (id) strictly ascends or descends.
fn inOrder(result: *const Db.Result, descending: bool) !void {
    for (1..result.row_count) |row| {
        const order = Db.compareCells(&result.rows[row - 1].cells[0], &result.rows[row].cells[0]);
        try check(if (descending) order > 0 else order < 0);
    }
}

/// The statement as it actually ran (EXPLAIN ANALYZE): its top node is the
/// filter scan, so it sorted nothing ("Sort" otherwise).
fn explainsFilterScan(source: []const u8) !void {
    var text: [512]u8 = undefined;
    try run(try std.fmt.bufPrint(&text, "EXPLAIN (ANALYZE, FORMAT JSON) {s}", .{source}), 3);
    try check(results[3].row_count == 1);
    var buffer: [Db.Io.format_bytes]u8 = undefined;
    const plan = try Db.Io.format(&results[3].rows[0].cells[0], false, &db.session, &buffer);
    const found = std.mem.indexOf(u8, plan, "Compact Filter Scan") != null;
    if (!found) std.debug.print("plan {s}: {s}\n", .{ plan, source });
    try check(found);
}

/// `strict`: the statement must take the stored-order filter scan and, with
/// a lane runner, split it. Otherwise only rows and order are compared.
/// `physical`: synchronized scans are off, so the ORDER BY-less form is in
/// stored order too and is compared as well.
fn orderCheck(comptime filter: []const u8, strict: bool, physical: bool) !void {
    const plain = "SELECT id, val FROM t WHERE " ++ filter;
    const hooks = [_]struct { ptr: *anyopaque, helpers: usize, run: @TypeOf(&serialRun) }{
        .{ .ptr = &serial_token, .helpers = 3, .run = &serialRun },
        .{ .ptr = &serial_token, .helpers = 2, .run = &leadRun },
        .{ .ptr = &pool, .helpers = pool.count, .run = &Pool.runOpaque },
    };
    db.workspace.query.lanes = null;
    try run(plain, 0);
    try check(results[0].row_count >= 100);
    inline for (.{ plain ++ " ORDER BY id", plain ++ " ORDER BY id DESC" }, .{ false, true }) |source, descending| {
        db.workspace.query.lanes = null;
        try run(source, 1);
        try check(laneScans() == 0);
        try check(results[1].row_count == results[0].row_count);
        try inOrder(&results[1], descending);
        if (physical) {
            if (descending) try reversed(&results[0], &results[1]) else try same(&results[0], &results[1]);
        }
        if (strict) {
            try check(db.workspace.query.read_stats.projected_filter_scans == 1);
            try explainsFilterScan(source);
        }
        for (hooks, 0..) |hook, which| {
            if (hook.helpers == 0) continue;
            db.workspace.query.lanes = .{ .ptr = hook.ptr, .helpers = hook.helpers, .run = hook.run };
            try run(source, 2);
            const scans = laneScans();
            const filter_scans = db.workspace.query.read_stats.projected_filter_scans;
            same(&results[1], &results[2]) catch |err| {
                std.debug.print("lane runner {d} differs ({d} vs {d} rows): {s}\n", .{ which, results[2].row_count, results[1].row_count, source });
                return err;
            };
            try inOrder(&results[2], descending);
            lane_runs += @intFromBool(scans != 0);
            if (strict) {
                if (scans == 0 or filter_scans != 1) std.debug.print("runner {d}: {d} lane scans, {d} filter scans: {s}\n", .{ which, scans, filter_scans, source });
                try check(scans >= 1);
                try check(filter_scans == 1);
                // The same statement observed: still the filter scan, on lanes.
                try explainsFilterScan(source);
                try check(laneScans() >= 1);
            }
        }
        db.workspace.query.lanes = null;
    }
}

fn all(strict: bool) !void {
    try exec("SET synchronize_seqscans = off");
    try orderCheck("val > 990000", strict, true);
    try orderCheck("grp = 3 AND val BETWEEN 100000 AND 130000", strict, true);
    try orderCheck("val >= 2000 AND val < 9000", strict, true);
    try exec("SET synchronize_seqscans = on");
    try orderCheck("val > 990000", strict, false);
    try orderCheck("grp = 3 AND val BETWEEN 100000 AND 130000", strict, false);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = 16, .versions = 32 });
    budgets[0] = .{ .rows = n + 64, .versions = n + 4096 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("integration order fixture needs {d} storage bytes\n", .{bytes});
        return error.IntegrationOrderContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    for (&results, &result_memory) |*result, *memory| try result.bindMemory(memory, 8192);
    try pool.start(6, 7, null);
    defer pool.stop();

    try exec("CREATE TABLE t(id INT PRIMARY KEY, grp INT NOT NULL, val INT NOT NULL)");
    var text: [512]u8 = undefined;
    var low: usize = 1;
    while (low <= n) : (low += 7000) {
        const high = @min(low + 6999, n);
        try exec(try std.fmt.bufPrint(&text, "INSERT INTO t SELECT i, i % 10, ((i * 1103515245 + 12345) % 2147483647) % 1000003 FROM generate_series({d}::bigint, {d}) i", .{ low, high }));
    }
    // Dense table: the stored-order branch and its lanes are required.
    try all(true);
    // 5 filters x 2 orders x the lane runners (the real pool needs native threads).
    try check(lane_runs == 10 * (2 + @as(usize, @intFromBool(pool.count != 0))));
    // Holes in the directory: rows and order still equal the serial run.
    try exec("DELETE FROM t WHERE id % 211 = 5");
    try all(false);
    std.debug.print("integration order contract: {d} assertions, {d} lane runs, {d} helper lanes in the pool\n", .{ assertions, lane_runs, pool.count });
}
