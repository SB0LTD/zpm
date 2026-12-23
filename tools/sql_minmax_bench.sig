//! MIN/MAX through an ordered index under a WHERE (binder minmaxIndex,
//! exec.sig pathAggregates) against ordinary aggregates over the same
//! table: median wall time per query and a result fingerprint, so the
//! same file built from two trees compares the engines.
//!
//!   sql-minmax-bench [runs]
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql");
const page_region = @import("page_region");

const DB = sql.Database(.{
    .external_storage = true,
    .external_workspace = true,
    .external_results = true,
    .tables = 8,
    .table_indexes = 4,
    .columns = 8,
    .rows_per_table = 4096,
    .result_rows = 64,
    .expr_nodes = 4096,
    .relations = 8,
    .name_bytes = 63,
    .text_bytes = 32,
    .integer_bits = 32,
    .tx_writes = 65536,
    .work_rows = 65536,
    .compact_integral_scans = true,
    .external_indexes = 4,
});

const rows: usize = 400_000;
const work_rows = 65536;
const result_rows = 64;
const query_refs = 8 * work_rows;
const budgets: [8]DB.TableBudget = .{
    // CREATE INDEX rebuilds the table into a second slot of its size.
    .{ .rows = rows, .versions = rows + 1024 },
    .{ .rows = rows, .versions = rows + 1024 },
    .{ .rows = 1024, .versions = 2048 },
    .{ .rows = 1024, .versions = 2048 },
    .{ .rows = 1024, .versions = 2048 },
    .{ .rows = 1024, .versions = 2048 },
    .{ .rows = 1024, .versions = 2048 },
    .{ .rows = 1024, .versions = 2048 },
};
var db: DB = .{};
var r: DB.Result = .{};
var io: std.Io = undefined;

const Win = struct {
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;
};

fn nowNs() u64 {
    if (builtin.os.tag == .windows) {
        var ticks: i64 = 0;
        var frequency: i64 = 1;
        _ = Win.QueryPerformanceCounter(&ticks);
        _ = Win.QueryPerformanceFrequency(&frequency);
        return @intCast(@divTrunc(@as(i128, ticks) * 1_000_000_000, frequency));
    }
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn pages(bytes: usize) ?[]u8 {
    const region = page_region.reserve(bytes) catch return null;
    return region.bytes;
}

fn out(comptime fmt: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    std.Io.File.stdout().writeStreamingAll(io, text) catch {};
}

fn must(source: []const u8) void {
    db.execute(source, &r) catch |err| {
        out("SETUP FAILED {s}: {s}\n", .{ @errorName(err), source });
        std.process.exit(2);
    };
}

const queries = [_][]const u8{
    // The new index path: pinned leading key, range on the column.
    "SELECT max(v) FROM t WHERE g = 3",
    "SELECT min(v), max(v) FROM t WHERE g = 7 AND v > 500000",
    "SELECT min(v) FROM t WHERE v > 900000 AND id % 2 = 0",
    // Ordinary aggregates: must not pay for the new check.
    "SELECT sum(v) FROM t WHERE g = 3",
    "SELECT count(*), max(v) FROM t WHERE g = 5",
    "SELECT avg(v) FROM t WHERE id > 1000",
    "SELECT g, max(v) FROM t WHERE id > 1000 GROUP BY g",
    // Without WHERE (the older index-end path).
    "SELECT max(v) FROM t",
};

var times: [64]u64 = undefined;

pub fn main(init: std.process.Init) void {
    io = init.io;
    const vector = init.minimal.args.vector;
    var runs: usize = 31;
    if (builtin.os.tag != .windows and vector.len > 1) runs = std.fmt.parseInt(usize, std.mem.span(vector[1]), 10) catch 31;
    runs = @max(1, @min(runs, times.len));
    const storage_bytes = DB.backingBytesFor(budgets, query_refs) catch return;
    const workspace_bytes = DB.queryWorkspaceBytes(work_rows) catch return;
    const result_bytes = DB.Result.rowBytes(result_rows) catch return;
    const storage = pages(storage_bytes) orelse return;
    const workspace = pages(workspace_bytes) orelse return;
    const result_memory = pages(result_bytes) orelse return;
    r.bindMemory(result_memory, result_rows) catch return;
    db.bindMemoryFor(storage, budgets, query_refs) catch |err| {
        out("bind storage: {s}\n", .{@errorName(err)});
        return;
    };
    db.bindWorkspaceMemory(workspace, work_rows) catch return;
    must("CREATE TABLE t(id INT PRIMARY KEY, g INT, v INT)");
    var buffer: [512]u8 = undefined;
    var low: usize = 1;
    while (low <= rows) : (low += 20000) {
        const high = @min(rows, low + 19999);
        must(std.fmt.bufPrint(&buffer, "INSERT INTO t SELECT i, CASE WHEN i % 97 = 0 THEN NULL ELSE i % 50 END, CASE WHEN i % 89 = 0 THEN NULL ELSE ((i::bigint * 1103515245 + 12345) % 2147483647) % 1000003 END FROM generate_series({d}, {d}) i", .{ low, high }) catch unreachable);
    }
    must("CREATE INDEX t_gv ON t(g, v)");
    must("CREATE INDEX t_v ON t(v)");
    out("rows {d}, runs {d}\n", .{ rows, runs });
    for (queries) |query| {
        var fingerprint: u64 = 0;
        for (0..runs) |run| {
            const start = nowNs();
            db.execute(query, &r) catch |err| {
                out("FAILED {s}: {s}\n", .{ @errorName(err), query });
                break;
            };
            times[run] = nowNs() - start;
            if (run == 0) {
                var hasher = std.hash.Wyhash.init(0);
                for (0..r.row_count) |row| for (r.row(row)[0..r.column_count]) |*cell| {
                    const formatted = DB.Io.format(cell, false, &db.session, &buffer) catch "?";
                    hasher.update(formatted);
                    hasher.update("|");
                };
                fingerprint = hasher.final();
            }
        }
        std.mem.sort(u64, times[0..runs], {}, std.sort.asc(u64));
        out("{d:>10.1} us  {x:0>16}  {s}\n", .{ @as(f64, @floatFromInt(times[runs / 2])) / 1000.0, fingerprint, query });
    }
}
