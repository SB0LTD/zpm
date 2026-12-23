//! Join probe: ordinary join shapes (left-deep chains with a LEFT JOIN,
//! parenthesized groups, LATERAL, FROM functions, comma lists) with WHERE
//! conjuncts over several items; per query the work units, the median
//! wall time of a few runs and a result fingerprint, so trees can be
//! compared (the same source builds against older zpm checkouts).
//!
//!   join-bench [filter-substring]
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql");
const page_region = @import("page_region");

const DB = sql.Database(.{
    .external_storage = true,
    .external_workspace = true,
    .external_results = true,
    .tables = 8,
    .columns = 8,
    .projection_columns = 48,
    .rows_per_table = 4096,
    .result_rows = 2048,
    .predicates = 8,
    .expr_nodes = 8192,
    .relations = 8,
    .name_bytes = 63,
    .text_bytes = 32,
    .nulls_first_ascending = false,
    .integer_bits = 32,
    .tx_writes = 65536,
    .work_rows = 262144,
    .summary_groups = 64,
    .compact_integral_scans = true,
    .factorized_aggregates = true,
    .block_presence_filters = true,
    .typed_grouped_aggregates = true,
    .dimension_group_ids = true,
    .dimension_distinct_groups = true,
    .external_indexes = 4,
});


const work_rows = 262144;
const result_rows = 2048;
const query_refs = 16 * work_rows;
const budgets: [8]DB.TableBudget = .{
    .{ .rows = 100000, .versions = 110000 },
    .{ .rows = 5000, .versions = 6000 },
    .{ .rows = 500, .versions = 1000 },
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

const Case = struct { name: []const u8, sql: []const u8 };
const cases = [_]Case{
    .{ .name = "left3_filter", .sql = "SELECT COUNT(*) FROM a JOIN b ON b.id = a.b_id LEFT JOIN c ON c.id = a.c_id WHERE a.v > 100 AND b.x < 50 AND a.v % 7 <> 3" },
    .{ .name = "left3_pass", .sql = "SELECT COUNT(*), SUM(a.v) FROM a JOIN b ON b.id = a.b_id LEFT JOIN c ON c.id = a.c_id WHERE a.v >= 0 AND b.x >= 0 AND (c.z >= 0 OR c.z IS NULL)" },
    .{ .name = "left3_rows", .sql = "SELECT a.id, b.x, c.z FROM a JOIN b ON b.id = a.b_id LEFT JOIN c ON c.id = a.c_id WHERE a.v < 30 AND b.x < 30" },
    .{ .name = "left_first", .sql = "SELECT COUNT(*) FROM b LEFT JOIN c ON c.id = b.c_id JOIN a ON a.b_id = b.id WHERE b.x < 50 AND a.v > 100" },
    .{ .name = "inner3", .sql = "SELECT COUNT(*) FROM a JOIN b ON b.id = a.b_id JOIN c ON c.id = a.c_id WHERE a.v > 100 AND b.x < 50 AND c.z < 5" },
    .{ .name = "left2", .sql = "SELECT COUNT(*) FROM b LEFT JOIN c ON c.id = b.c_id WHERE b.x < 50 AND (c.z < 5 OR c.z IS NULL)" },
    .{ .name = "paren", .sql = "SELECT COUNT(*) FROM (SELECT * FROM a WHERE a.id <= 3000) a JOIN (b JOIN c ON c.id = b.c_id) ON b.id = a.b_id WHERE a.v > 100 AND c.z < 5" },
    .{ .name = "paren_pass", .sql = "SELECT COUNT(*) FROM b JOIN (c JOIN b b2 ON b2.c_id = c.id) ON c.id = b.c_id WHERE b.x >= 0 AND b2.x >= 0 AND b.id < 2000" },
    .{ .name = "lateral", .sql = "SELECT COUNT(*) FROM b, LATERAL (SELECT a.v FROM a WHERE a.id = b.id) s WHERE b.x < 50 AND s.v > 100" },
    .{ .name = "lateral_pass", .sql = "SELECT COUNT(*) FROM c, LATERAL (SELECT b.x FROM b WHERE b.c_id = c.id) s WHERE c.z >= 0 AND s.x >= 0" },
    .{ .name = "func", .sql = "SELECT COUNT(*) FROM b JOIN generate_series(1, 2000) g ON g = b.id WHERE b.x < 50 AND g % 3 = 0" },
    .{ .name = "func_pass", .sql = "SELECT COUNT(*) FROM c, generate_series(1, 200) g WHERE c.z >= 0 AND g >= 0" },
    .{ .name = "comma", .sql = "SELECT COUNT(*) FROM b, c WHERE b.c_id = c.id AND b.x < 50 AND c.z < 5" },
    .{ .name = "comma3", .sql = "SELECT COUNT(*) FROM a, b, c WHERE b.id = a.b_id AND c.id = a.c_id AND a.v > 100 AND b.x < 50" },
    // ORDER BY ... LIMIT over one table (PostgreSQL's bounded sort).
    .{ .name = "topn_expr10", .sql = "SELECT id, v FROM a ORDER BY v * 2, id LIMIT 10" },
    .{ .name = "topn_ties", .sql = "SELECT id FROM a ORDER BY v % 10 LIMIT 100 OFFSET 50" },
    .{ .name = "topn_text", .sql = "SELECT id FROM a ORDER BY v::text DESC LIMIT 1000" },
    .{ .name = "topn_heap", .sql = "SELECT SUM(id) FROM (SELECT id FROM a ORDER BY v * 2 LIMIT 20000) q" },
    .{ .name = "topn_whole", .sql = "SELECT SUM(id) FROM (SELECT id FROM a ORDER BY v * 2 LIMIT 60000) q" },
    .{ .name = "topn_where", .sql = "SELECT id FROM a WHERE v < 500 ORDER BY v * 3 DESC LIMIT 50" },
};

fn fingerprint() u64 {
    var code: u64 = 0xcbf29ce484222325;
    for (0..r.row_count) |index| {
        for (r.row(index)[0..r.column_count]) |*cell| {
            const value: u64 = switch (cell.*) {
                .integer => |v| @bitCast(v),
                .null_value => 0x55,
                else => 0xaa,
            };
            code = (code ^ value) *% 0x100000001b3;
        }
        code = (code ^ 0x1e) *% 0x100000001b3;
    }
    return code;
}

var argument_text: [256]u8 = undefined;

fn argument(init: std.process.Init, index: usize) []const u8 {
    const vector = init.minimal.args.vector;
    if (builtin.os.tag != .windows) return if (vector.len > index) std.mem.span(vector[index]) else "";
    var word: usize = 0;
    var len: usize = 0;
    var inside = false;
    for (vector) |unit| {
        const blank = unit == ' ' or unit == '\t' or unit == 0;
        if (blank) {
            if (inside and word == index) break;
            if (inside) word += 1;
            inside = false;
            continue;
        }
        inside = true;
        if (word == index and unit != '"' and unit < 128 and len < argument_text.len) {
            argument_text[len] = @intCast(unit);
            len += 1;
        }
    }
    return argument_text[0..len];
}

pub fn main(init: std.process.Init) void {
    io = init.io;
    const filter = argument(init, 1);
    const storage_bytes = DB.backingBytesFor(budgets, query_refs) catch return;
    const workspace_bytes = DB.queryWorkspaceBytes(work_rows) catch return;
    const result_bytes = DB.Result.rowBytes(result_rows) catch return;
    const storage = pages(storage_bytes) orelse return;
    const workspace = pages(workspace_bytes) orelse return;
    const result_memory = pages(result_bytes) orelse return;
    r.bindMemory(result_memory, result_rows) catch return;
    db.bindMemoryFor(storage, budgets, query_refs) catch return;
    db.bindWorkspaceMemory(workspace, work_rows) catch return;
    must("CREATE TABLE a(id INT PRIMARY KEY, b_id INT NOT NULL, c_id INT, v INT NOT NULL)");
    must("CREATE TABLE b(id INT PRIMARY KEY, c_id INT NOT NULL, x INT NOT NULL)");
    must("CREATE TABLE c(id INT PRIMARY KEY, z INT NOT NULL)");
    var low: usize = 1;
    var buffer: [512]u8 = undefined;
    while (low <= 100000) : (low += 20000) {
        must(std.fmt.bufPrint(&buffer, "INSERT INTO a SELECT i, (i * 7919) % 5000 + 1, CASE WHEN i % 11 = 0 THEN NULL ELSE (i * 31) % 600 + 1 END, (i::bigint * 1103515245 + 12345) % 1000 FROM generate_series({d}, {d}) i", .{ low, low + 19999 }) catch unreachable);
    }
    must("INSERT INTO b SELECT i, (i * 13) % 500 + 1, i % 100 FROM generate_series(1, 5000) i");
    must("INSERT INTO c SELECT i, i % 10 FROM generate_series(1, 500) i");
    out("case            median_ms     work       rows  fingerprint\n", .{});
    for (cases) |case| {
        if (filter.len != 0 and std.mem.indexOf(u8, case.name, filter) == null) continue;
        var times: [7]u64 = undefined;
        var work: u64 = 0;
        var print: u64 = 0;
        var rows: usize = 0;
        for (&times) |*slot| {
            var control: sql.ExecutionControl = .{};
            db.session.control = &control;
            const start = nowNs();
            db.execute(case.sql, &r) catch |err| {
                out("{s:<15} FAILED {s}\n", .{ case.name, @errorName(err) });
                break;
            };
            slot.* = nowNs() - start;
            db.session.control = null;
            work = control.used;
            rows = r.row_count;
            print = fingerprint();
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        out("{s:<15} {d:>9.3} {d:>10} {d:>8}  {x:0>16}\n", .{ case.name, @as(f64, @floatFromInt(times[3])) / 1e6, work, rows, print });
    }
}
