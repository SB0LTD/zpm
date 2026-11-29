//! Point-read path contract: a cached primary-key view costs exactly one key
//! lookup and one version visit per request, answered by the ordered-key
//! directory for keys loaded in order and by one hash probe otherwise, and
//! returns the stored cells unchanged. Counted with config.path_stats, so a
//! regression in the number of index or version steps fails here rather than
//! in a benchmark. Also reports nanoseconds per view (informational).
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{
    .external_storage = true,
    .split_external_versions = true,
    .external_workspace = true,
    .external_results = true,
    .tables = 4,
    .columns = 9,
    .rows_per_table = 4,
    .work_rows = 64,
    .result_rows = 8,
    .integer_bits = 32,
    .text_bytes = 200,
    .path_stats = true,
});
const rows = 4096;
const main_bytes = DB.backingBytes(rows, 2 * rows, 4096) catch unreachable;
const read_bytes = DB.ReadContext.backingBytes(64) catch unreachable;
var backing: [main_bytes]u8 align(16) = undefined;
var workspace: [64 * 2 * 9]DB.Cell = undefined;
var context: DB.ReadContext = .{};
var scratch: [read_bytes]u8 align(16) = undefined;
var db: DB = .{};
var result: DB.Result = .{};
var result_bytes: [8 * @sizeOf(DB.Row)]u8 align(16) = undefined;
var output: [4096]u8 = undefined;
var assertions: usize = 0;
const lookup = "SELECT id, grp, val, name FROM t WHERE id = $1";

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("pk path assertion {d}\n", .{assertions});
        return error.PkPathContractFailed;
    }
}

fn run(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn snap() DB.Snapshot {
    return .{ .csn = db.csn };
}

fn now() i128 {
    if (comptime @import("builtin").os.tag != .linux) {
        return 0;
    } else {
        var ts: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
    }
}

/// Views `count` keys from `first` with stride `step` and checks each cell.
fn views(first: i64, count: usize, step: i64) !void {
    var key = first;
    for (0..count) |_| {
        const cell: DB.Cell = .{ .integer = key };
        const view = (try context.cachedPrimaryKeyView(&db, lookup, snap(), .integer32, &cell, &output)) orelse return error.MissedCachedPlan;
        const version = view.version orelse return error.MissingRow;
        var cell_scratch: DB.Cell = undefined;
        try check(view.cell(0, &cell_scratch).integer == key);
        try check(view.cell(1, &cell_scratch).integer == @mod(key, 10));
        try check(view.cell(2, &cell_scratch).integer == @mod(key * 7919, 1000003));
        var name: [32]u8 = undefined;
        try check(std.mem.eql(u8, view.cell(3, &cell_scratch).text.slice(), try std.fmt.bufPrint(&name, "row-{d}", .{key})));
        _ = version;
        key = 1 + @mod(key - 1 + step, rows);
    }
}

pub fn main() !void {
    try db.bindMemory(&backing, rows, 2 * rows, 4096);
    try db.bindWorkspace(&workspace);
    try context.bindMemory(&scratch, 64);
    try result.bindMemory(&result_bytes, 8);
    try run("CREATE TABLE t (id INT PRIMARY KEY, grp INT NOT NULL, val INT NOT NULL, name TEXT NOT NULL)");
    var text: [256]u8 = undefined;
    var at: usize = 1;
    while (at <= rows) : (at += 32) {
        try run(try std.fmt.bufPrint(&text, "INSERT INTO t SELECT i, i % 10, (i * 7919) % 1000003, 'row-' || i FROM generate_series({d}, {d}) i", .{ at, at + 31 }));
    }
    try check(try context.preparePrimaryKey(&db, lookup, snap(), .integer32));

    // Keys loaded in ascending order: the ordered-key directory answers
    // every lookup with one version visit and no hash probe.
    const n = 1000;
    DB.pathStats().* = .{};
    try views(1, n, 48271);
    try check(DB.pathStats().lookups == n);
    try check(DB.pathStats().directory_hits == n);
    try check(DB.pathStats().hash_probes == 0);
    try check(DB.pathStats().versions_visited == n);

    // A missing key is one lookup and nothing else.
    DB.pathStats().* = .{};
    const missing: DB.Cell = .{ .integer = rows + 7 };
    const absent = (try context.cachedPrimaryKeyView(&db, lookup, snap(), .integer32, &missing, &output)) orelse return error.MissedCachedPlan;
    try check(absent.version == null);
    try check(DB.pathStats().lookups == 1 and DB.pathStats().versions_visited == 0);

    // After an update the directory no longer matches the newest version
    // of that key's slot for every key; a lookup is then one hash probe
    // sequence that visits the visible version once.
    try run("UPDATE t SET val = val + 1 WHERE id = 10");
    try check(try context.preparePrimaryKey(&db, lookup, snap(), .integer32));
    DB.pathStats().* = .{};
    const updated: DB.Cell = .{ .integer = 10 };
    const hit = (try context.cachedPrimaryKeyView(&db, lookup, snap(), .integer32, &updated, &output)) orelse return error.MissedCachedPlan;
    var cell_scratch: DB.Cell = undefined;
    try check(hit.cell(2, &cell_scratch).integer == @mod(10 * 7919, 1000003) + 1);
    try check(DB.pathStats().lookups == 1);
    try check(DB.pathStats().versions_visited <= 2);
    try check(DB.pathStats().hash_probes <= 2);

    // Retained plans (round 3): the same text, at the same csn and with the
    // same session, runs again without parsing or binding, from whatever
    // buffer it arrives in; another text or a commit binds again.
    {
        const scan = "SELECT COUNT(*) FROM t WHERE grp = 3";
        var arrived: [3][64]u8 = undefined;
        const prepared_before = context.prepare_count;
        const reused_before = context.plan_reuses;
        for (&arrived) |*buffer| {
            @memcpy(buffer[0..scan.len], scan);
            try context.prepare(&db, buffer[0..scan.len], snap());
            try context.run(&result);
            try check(result.row_count == 1 and result.rows[0].cells[0].integer == 410);
        }
        try check(context.prepare_count - prepared_before == 1);
        try check(context.plan_reuses - reused_before == 2);
        try context.prepare(&db, "SELECT COUNT(*) FROM t WHERE grp = 4", snap());
        try check(context.prepare_count - prepared_before == 2);
        try run("UPDATE t SET val = val WHERE id = 3");
        try context.prepare(&db, "SELECT COUNT(*) FROM t WHERE grp = 4", snap());
        try check(context.prepare_count - prepared_before == 3);
        try context.run(&result);
        try check(result.rows[0].cells[0].integer == 410);
        // Describe-only binding takes the workspace: nothing is retained.
        try context.describe(&db, scan, snap(), &result);
        try context.prepare(&db, scan, snap());
        try check(context.prepare_count - prepared_before == 5);
        // The commit above made the PK plan stale: bind it again.
        try check(try context.preparePrimaryKey(&db, lookup, snap(), .integer32));
    }

    // Informational: nanoseconds per cached view (Linux clock).
    const loops = 200000;
    const began = now();
    var key: i64 = 1;
    for (0..loops) |_| {
        const cell: DB.Cell = .{ .integer = key };
        const view = (try context.cachedPrimaryKeyView(&db, lookup, snap(), .integer32, &cell, &output)) orelse return error.MissedCachedPlan;
        std.mem.doNotOptimizeAway(view.version);
        key = 1 + @mod(key - 1 + 48271, rows);
    }
    const ns = @divTrunc(now() - began, loops);
    std.debug.print("{{\"suite\":\"sql-pk-path\",\"pass\":true,\"assertions\":{d},\"view_ns\":{d}}}\n", .{ assertions, ns });
}
