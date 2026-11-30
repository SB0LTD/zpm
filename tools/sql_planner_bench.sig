//! In-process planner probe: loads a fact table and a dimension at two
//! sizes and reports, per query, the work units the engine charged to the
//! statement's ExecutionControl, the wall time and a result fingerprint.
//! The shapes are the cost cliffs of the 2026-11 read-path probe:
//! correlated and uncorrelated subqueries, and pairs of equivalent forms.
//! Work units are deterministic; times are a median of a few runs.
//!
//!   sql-planner-bench [filter-substring] [work-limit]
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
    .work_rows = 65536,
    .summary_groups = 64,
    .compact_integral_scans = true,
    .factorized_aggregates = true,
    .block_presence_filters = true,
    .typed_grouped_aggregates = true,
    .dimension_group_ids = true,
    .dimension_distinct_groups = true,
    .external_indexes = 4,
});

const work_rows = 65536;
const result_rows = 2048;
const query_refs = 80 * work_rows;
// Slots in creation order: ts, tl, ds, dl, d2, tiny, tk, spare.
const budgets: [8]DB.TableBudget = .{
    .{ .rows = 100000, .versions = 110000 },
    .{ .rows = 400000, .versions = 440000 },
    .{ .rows = 5000, .versions = 6000 },
    .{ .rows = 20000, .versions = 24000 },
    .{ .rows = 1024, .versions = 2048 },
    .{ .rows = 1024, .versions = 2048 },
    .{ .rows = 100000, .versions = 110000 },
    .{ .rows = 1024, .versions = 2048 },
};
var db: DB = .{};
var r: DB.Result = .{};
var io: std.Io = undefined;

const Win = struct {
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;
};

/// A monotonic clock in nanoseconds.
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

/// Pages from the OS, kept until the process ends: no allocator.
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

fn loadFact(name: []const u8, rows: usize, keys: usize) void {
    var buffer: [512]u8 = undefined;
    must(std.fmt.bufPrint(&buffer, "CREATE TABLE {s}(id INT PRIMARY KEY, k INT NOT NULL, grp INT NOT NULL, val INT NOT NULL, name TEXT NOT NULL)", .{name}) catch unreachable);
    var low: usize = 1;
    while (low <= rows) : (low += 20000) {
        const high = @min(rows, low + 19999);
        must(std.fmt.bufPrint(&buffer, "INSERT INTO {s} SELECT i, ((i::bigint * 7919 + 13) % 1000003) % {d} + 1, i % 10, ((i::bigint * 1103515245 + 12345) % 2147483647) % 1000003, 'row-' || i FROM generate_series({d}, {d}) i", .{ name, keys, low, high }) catch unreachable);
    }
}

fn loadDim(name: []const u8, rows: usize) void {
    var buffer: [512]u8 = undefined;
    must(std.fmt.bufPrint(&buffer, "CREATE TABLE {s}(id INT PRIMARY KEY, x INT NOT NULL, label TEXT NOT NULL)", .{name}) catch unreachable);
    must(std.fmt.bufPrint(&buffer, "INSERT INTO {s} SELECT i, i % 100, 'label-' || i FROM generate_series(1, {d}) i", .{ name, rows }) catch unreachable);
}

const Size = struct { tag: []const u8, t: []const u8, d: []const u8, fact: usize, dim: usize };
const sizes = [_]Size{
    .{ .tag = "S", .t = "ts", .d = "ds", .fact = 100000, .dim = 5000 },
    .{ .tag = "L", .t = "tl", .d = "dl", .fact = 400000, .dim = 20000 },
};

/// `{t}` fact, `{d}` dimension, `{N}` the outer-row bound (`n` at S, 4n at
/// L, so outer and inner sizes both grow 4x between the sizes; 0: the
/// whole table).
const Case = struct { name: []const u8, sql: []const u8, n: usize = 0 };

const cases = [_]Case{
    // ---- correlated subqueries ----
    .{ .name = "corr_scalar_count", .sql = "SELECT COUNT(*) FROM {d} d WHERE (SELECT COUNT(*) FROM {t} t WHERE t.k = d.id) > 3" },
    .{ .name = "corr_scalar_count_as_join", .sql = "SELECT COUNT(*) FROM (SELECT d.id FROM {d} d JOIN {t} t ON t.k = d.id GROUP BY d.id HAVING COUNT(*) > 3) q" },
    .{ .name = "corr_scalar_sum_expr", .sql = "SELECT COUNT(*) FROM {d} d WHERE (SELECT SUM(t.val * 2 + t.grp) FROM {t} t WHERE t.k = d.id) > 10000000" },
    .{ .name = "corr_select_list_count", .sql = "SELECT d.id, (SELECT COUNT(*) FROM {t} t WHERE t.k = d.id) FROM {d} d WHERE d.id <= 1000" },
    .{ .name = "corr_exists", .sql = "SELECT COUNT(*) FROM {d} d WHERE EXISTS (SELECT 1 FROM {t} t WHERE t.k = d.id AND t.val > 900000)" },
    .{ .name = "corr_not_exists", .sql = "SELECT COUNT(*) FROM {d} d WHERE NOT EXISTS (SELECT 1 FROM {t} t WHERE t.k = d.id AND t.val > 900000)" },
    .{ .name = "corr_exists_as_in", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.id IN (SELECT t.k FROM {t} t WHERE t.val > 900000)" },
    .{ .name = "corr_exists_join", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.id <= {N} AND EXISTS (SELECT 1 FROM {t} t JOIN d2 ON d2.id = t.grp WHERE t.k = d.id AND d2.x = 1)", .n = 40 },
    .{ .name = "corr_exists_join_all", .sql = "SELECT COUNT(*) FROM {d} d WHERE EXISTS (SELECT 1 FROM {t} t JOIN d2 ON d2.id = t.grp WHERE t.k = d.id AND d2.x = 1)" },
    .{ .name = "corr_exists_join_as_join", .sql = "SELECT COUNT(DISTINCT t.k) FROM {t} t JOIN d2 ON d2.id = t.grp JOIN {d} d ON d.id = t.k WHERE d2.x = 1" },
    .{ .name = "corr_scalar_join", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.id <= {N} AND (SELECT COUNT(*) FROM {t} t JOIN d2 ON d2.id = t.grp WHERE t.k = d.id AND d2.x = 1) > 1", .n = 40 },
    .{ .name = "corr_exists_nested_in", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.id <= {N} AND EXISTS (SELECT 1 FROM {t} t WHERE t.k = d.id AND t.grp IN (SELECT id FROM d2 WHERE x = 1))", .n = 40 },
    .{ .name = "corr_exists_nested_in_all", .sql = "SELECT COUNT(*) FROM {d} d WHERE EXISTS (SELECT 1 FROM {t} t WHERE t.k = d.id AND t.grp IN (SELECT id FROM d2 WHERE x = 1))" },
    .{ .name = "corr_exists_join_dim_side", .sql = "SELECT COUNT(*) FROM {t} t WHERE t.id <= {N} AND EXISTS (SELECT 1 FROM {d} d JOIN d2 ON d2.id = d.x WHERE d.id = t.k AND d2.x = 1)", .n = 1000 },
    .{ .name = "corr_in_join", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.id IN (SELECT t.k FROM {t} t JOIN d2 ON d2.id = t.grp WHERE d2.x = 1)" },
    .{ .name = "corr_in_correlated", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.x IN (SELECT t.grp FROM {t} t WHERE t.k = d.id)" },
    .{ .name = "corr_not_in_correlated", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.x NOT IN (SELECT t.grp FROM {t} t WHERE t.k = d.id)" },
    .{ .name = "corr_lowcard_avg", .sql = "SELECT COUNT(*) FROM {t} t WHERE t.id <= {N} AND t.val > (SELECT AVG(t2.val) FROM {t} t2 WHERE t2.grp = t.grp)", .n = 500 },
    .{ .name = "corr_lowcard_avg_all", .sql = "SELECT COUNT(*) FROM {t} t WHERE t.val > (SELECT AVG(t2.val) FROM {t} t2 WHERE t2.grp = t.grp)" },
    .{ .name = "corr_pk_lookup", .sql = "SELECT COUNT(*) FROM {t} t WHERE (SELECT d.x FROM {d} d WHERE d.id = t.k) = 7" },
    .{ .name = "corr_selfkey_avg", .sql = "SELECT COUNT(*) FROM {t} t WHERE t.val > (SELECT AVG(t2.val) FROM {t} t2 WHERE t2.k = t.k)" },
    .{ .name = "corr_nonequal", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.id <= {N} AND (SELECT COUNT(*) FROM {t} t WHERE t.k < d.x) > 3", .n = 40 },
    .{ .name = "corr_range_count_all", .sql = "SELECT COUNT(*) FROM {d} d WHERE (SELECT COUNT(*) FROM {t} t WHERE t.k < d.id) > 3" },
    .{ .name = "corr_range_sum_all", .sql = "SELECT COUNT(*) FROM {d} d WHERE (SELECT SUM(t.val) FROM {t} t WHERE t.k >= d.id AND t.grp < 8) > 1000" },
    .{ .name = "corr_range_exists_all", .sql = "SELECT COUNT(*) FROM {d} d WHERE EXISTS (SELECT 1 FROM {t} t WHERE t.k > d.id AND t.grp = 3)" },
    .{ .name = "corr_x4", .sql = "SELECT COUNT(*) FROM {d} d WHERE d.id <= {N} AND (SELECT COUNT(*) FROM {t} t WHERE t.k = d.id) + (SELECT COUNT(*) FROM {t} t WHERE t.k = d.id AND t.grp = 1) + (SELECT COUNT(*) FROM {t} t WHERE t.k = d.id AND t.grp = 2) + (SELECT COUNT(*) FROM {t} t WHERE t.k = d.id AND t.grp = 3) > 3", .n = 100 },
    .{ .name = "lateral_count", .sql = "SELECT d.id, c.n FROM {d} d, LATERAL (SELECT COUNT(*) AS n FROM {t} t WHERE t.k = d.id) c WHERE d.id <= 5" },
    .{ .name = "lateral_count_all", .sql = "SELECT COUNT(*), SUM(c.n) FROM {d} d, LATERAL (SELECT COUNT(*) AS n FROM {t} t WHERE t.k = d.id) c" },
    // ---- uncorrelated subqueries ----
    .{ .name = "in_1pct", .sql = "SELECT COUNT(*) FROM {t} WHERE k IN (SELECT id FROM {d} WHERE x = 7)" },
    .{ .name = "in_1pct_as_join", .sql = "SELECT COUNT(*) FROM {t} t JOIN {d} d ON d.id = t.k WHERE d.x = 7" },
    .{ .name = "not_in_1pct", .sql = "SELECT COUNT(*) FROM {t} WHERE k NOT IN (SELECT id FROM {d} WHERE x = 7)" },
    .{ .name = "scalar_avg", .sql = "SELECT COUNT(*) FROM {t} WHERE val > (SELECT AVG(val) FROM {t})" },
    .{ .name = "scalar_avg_literal", .sql = "SELECT COUNT(*) FROM {t} WHERE val > 500000" },
    .{ .name = "scalar_x4", .sql = "SELECT (SELECT COUNT(*) FROM {t} WHERE grp = 1 AND val > 990000), (SELECT COUNT(*) FROM {t} WHERE grp = 2 AND val > 990000), (SELECT COUNT(*) FROM {t} WHERE grp = 3 AND val > 990000), (SELECT COUNT(*) FROM {t} WHERE grp = 4 AND val > 990000)" },
    .{ .name = "scalar_x4_as_cte", .sql = "WITH a AS (SELECT COUNT(*) AS v FROM {t} WHERE grp = 1 AND val > 990000), b AS (SELECT COUNT(*) AS v FROM {t} WHERE grp = 2 AND val > 990000), c AS (SELECT COUNT(*) AS v FROM {t} WHERE grp = 3 AND val > 990000), e AS (SELECT COUNT(*) AS v FROM {t} WHERE grp = 4 AND val > 990000) SELECT a.v, b.v, c.v, e.v FROM a, b, c, e" },
    .{ .name = "scalar_same_x4", .sql = "SELECT (SELECT COUNT(*) FROM {t} WHERE grp = 3 AND val > 990000), (SELECT COUNT(*) FROM {t} WHERE grp = 3 AND val > 990000), (SELECT COUNT(*) FROM {t} WHERE grp = 3 AND val > 990000), (SELECT COUNT(*) FROM {t} WHERE grp = 3 AND val > 990000)" },
    .{ .name = "scalar_one_standalone", .sql = "SELECT COUNT(*) FROM {t} WHERE grp = 3 AND val > 990000" },
    .{ .name = "in_pk_from_dim", .sql = "SELECT COUNT(*), SUM(val) FROM {t} WHERE id IN (SELECT id FROM {d} WHERE x = 7)" },
    // ---- equivalent forms ----
    .{ .name = "topn", .sql = "SELECT id, val FROM {t} ORDER BY val DESC LIMIT 10" },
    .{ .name = "topn_offset0", .sql = "SELECT id, val FROM {t} ORDER BY val DESC LIMIT 10 OFFSET 0" },
    .{ .name = "pk_in2", .sql = "SELECT id, val FROM {t} WHERE id IN (12345, 12346)" },
    .{ .name = "pk_or2", .sql = "SELECT id, val FROM {t} WHERE id = 12345 OR id = 12346" },
    .{ .name = "pk_range", .sql = "SELECT id, val FROM {t} WHERE id >= 5000 AND id <= 5009" },
    .{ .name = "pk_between", .sql = "SELECT id, val FROM {t} WHERE id BETWEEN 5000 AND 5009" },
    .{ .name = "val_range", .sql = "SELECT COUNT(*) FROM {t} WHERE val >= 100000 AND val <= 200000" },
    .{ .name = "val_between", .sql = "SELECT COUNT(*) FROM {t} WHERE val BETWEEN 100000 AND 200000" },
    .{ .name = "grp_ne", .sql = "SELECT COUNT(*) FROM {t} WHERE grp <> 3" },
    .{ .name = "grp_not_eq", .sql = "SELECT COUNT(*) FROM {t} WHERE NOT (grp = 3)" },
    .{ .name = "grp_eq", .sql = "SELECT COUNT(*) FROM {t} WHERE grp = 3" },
    .{ .name = "grp_in3", .sql = "SELECT COUNT(*) FROM {t} WHERE grp IN (1, 3, 5)" },
    .{ .name = "grp_or3", .sql = "SELECT COUNT(*) FROM {t} WHERE grp = 1 OR grp = 3 OR grp = 5" },
    .{ .name = "pk_le", .sql = "SELECT id, val FROM {t} WHERE id <= 10" },
    .{ .name = "pk_le_order", .sql = "SELECT id, val FROM {t} WHERE id <= 10 ORDER BY id" },
    .{ .name = "join_dim_first", .sql = "SELECT COUNT(*), SUM(t.val) FROM {d} d JOIN {t} t ON t.id = d.id WHERE d.x = 7" },
    .{ .name = "join_fact_first", .sql = "SELECT COUNT(*), SUM(t.val) FROM {t} t JOIN {d} d ON t.id = d.id WHERE d.x = 7" },
    .{ .name = "join_dim_key", .sql = "SELECT COUNT(*), SUM(t.val) FROM {d} d JOIN {t} t ON t.id = d.id WHERE d.id = 7" },
    .{ .name = "join_dim_key_fact_first", .sql = "SELECT COUNT(*), SUM(t.val) FROM {t} t JOIN {d} d ON t.id = d.id WHERE d.id = 7" },
    .{ .name = "join_nonidx_dim_key", .sql = "SELECT COUNT(*), SUM(t.val) FROM {d} d JOIN {t} t ON t.k = d.id WHERE d.id = 7" },
    .{ .name = "fact_filter", .sql = "SELECT COUNT(*), SUM(val) FROM {t} WHERE k = 7" },
    // ---- DISTINCT, bounded ORDER BY, grouped outer joins --------------
    .{ .name = "distinct_lowcard", .sql = "SELECT DISTINCT grp FROM {t}" },
    .{ .name = "distinct_lowcard_as_group", .sql = "SELECT grp FROM {t} GROUP BY grp" },
    .{ .name = "distinct_lowcard_order", .sql = "SELECT DISTINCT grp FROM {t} ORDER BY grp" },
    .{ .name = "distinct_filter", .sql = "SELECT DISTINCT grp FROM {t} WHERE val > 500000" },
    .{ .name = "distinct_keys_counted", .sql = "SELECT COUNT(*) FROM (SELECT DISTINCT k FROM {t}) q" },
    .{ .name = "distinct_keys_as_group", .sql = "SELECT COUNT(*) FROM (SELECT k FROM {t} GROUP BY k) q" },
    .{ .name = "distinct_pair", .sql = "SELECT DISTINCT grp, id % 7 FROM {t}" },
    .{ .name = "distinct_join", .sql = "SELECT DISTINCT d.x FROM {t} t JOIN {d} d ON d.id = t.k" },
    .{ .name = "topn_offset", .sql = "SELECT id, val FROM {t} ORDER BY val DESC LIMIT 10 OFFSET 100" },
    .{ .name = "topn_offset_filter", .sql = "SELECT id, val FROM {t} WHERE grp = 3 ORDER BY val DESC LIMIT 10 OFFSET 100" },
    .{ .name = "topn_limit110", .sql = "SELECT id, val FROM {t} ORDER BY val DESC LIMIT 110" },
    .{ .name = "topn_expr", .sql = "SELECT id, val FROM {t} ORDER BY val * 2 DESC LIMIT 10" },
    .{ .name = "topn_expr_sum", .sql = "SELECT id, val FROM {t} ORDER BY val + grp DESC, id LIMIT 10" },
    .{ .name = "topn_expr_offset", .sql = "SELECT id, val FROM {t} ORDER BY val + grp DESC, id LIMIT 10 OFFSET 100" },
    .{ .name = "left_join_group", .sql = "SELECT d.x, COUNT(t.id) FROM {d} d LEFT JOIN {t} t ON t.k = d.id GROUP BY d.x" },
    .{ .name = "left_join_group_keys", .sql = "SELECT COUNT(*), SUM(q.c) FROM (SELECT d.id, COUNT(t.id) AS c FROM {d} d LEFT JOIN {t} t ON t.k = d.id GROUP BY d.id) q" },
    .{ .name = "left_join_group_sum", .sql = "SELECT d.x, COUNT(*), SUM(t.val), MIN(t.val) FROM {d} d LEFT JOIN {t} t ON t.k = d.id GROUP BY d.x" },
    .{ .name = "inner_join_group", .sql = "SELECT d.x, COUNT(t.id) FROM {d} d JOIN {t} t ON t.k = d.id GROUP BY d.x" },
    .{ .name = "join_group_many", .sql = "SELECT d.x, COUNT(*), SUM(t.val) FROM {d} d JOIN {t} t ON t.grp = d.x WHERE d.id <= 500 GROUP BY d.x" },
    .{ .name = "join_count_many", .sql = "SELECT COUNT(*), SUM(t.val) FROM {d} d JOIN {t} t ON t.grp = d.x WHERE d.id <= 500" },
    .{ .name = "left_join_group_fact_first", .sql = "SELECT t.grp, COUNT(d.id) FROM {t} t LEFT JOIN {d} d ON d.id = t.k GROUP BY t.grp" },
};

fn render(buffer: []u8, template: []const u8, size: *const Size, bound: usize) []const u8 {
    var len: usize = 0;
    var at: usize = 0;
    while (at < template.len) {
        if (template[at] == '{' and at + 2 < template.len and template[at + 2] == '}') {
            const piece: []const u8 = switch (template[at + 1]) {
                't' => size.t,
                'd' => size.d,
                'N' => blk: {
                    var digits: [24]u8 = undefined;
                    const text = std.fmt.bufPrint(&digits, "{d}", .{bound}) catch unreachable;
                    @memcpy(buffer[len..][0..text.len], text);
                    len += text.len;
                    break :blk "";
                },
                else => "?",
            };
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
            at += 3;
            continue;
        }
        buffer[len] = template[at];
        len += 1;
        at += 1;
    }
    return buffer[0..len];
}

fn fingerprint() u64 {
    var code: u64 = 0xcbf29ce484222325;
    var buffer: [DB.Io.format_bytes]u8 = undefined;
    for (r.rows[0..r.row_count]) |*row| {
        for (row.cells[0..r.column_count]) |*cell| {
            const text = if (cell.* == .null_value) "\x00N" else DB.Io.format(cell, false, &db.session, &buffer) catch "?";
            for (text) |byte| code = (code ^ byte) *% 0x100000001b3;
            code = (code ^ 0x1f) *% 0x100000001b3;
        }
        code = (code ^ 0x1e) *% 0x100000001b3;
    }
    return code;
}

const Run = struct { work: u64 = 0, ns: u64 = 0, rows: usize = 0, print: u64 = 0, failure: ?anyerror = null };

fn runOnce(source: []const u8, limit: u64) Run {
    var control: sql.ExecutionControl = .{ .max_work = limit };
    db.session.control = &control;
    defer db.session.control = null;
    const start = nowNs();
    var result: Run = .{};
    db.execute(source, &r) catch |err| {
        result.failure = err;
    };
    result.ns = nowNs() - start;
    result.work = control.used;
    if (result.failure == null) {
        result.rows = r.row_count;
        result.print = fingerprint();
    }
    return result;
}

var argument_text: [256]u8 = undefined;

/// Argument `index` (1: the filter, 2: the work limit), or "". Windows
/// hands over one UTF-16 command line: its words are split at blanks.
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
        if (word == index and unit != '"' and unit < 128 and len < argument_text.len / 2) {
            argument_text[(index - 1) * (argument_text.len / 2) + len] = @intCast(unit);
            len += 1;
        }
    }
    return argument_text[(index - 1) * (argument_text.len / 2) ..][0..len];
}

pub fn main(init: std.process.Init) void {
    io = init.io;
    const filter = argument(init, 1);
    const limit: u64 = std.fmt.parseInt(u64, argument(init, 2), 10) catch 4_000_000_000;
    const storage_bytes = DB.backingBytesFor(budgets, query_refs) catch return;
    const workspace_bytes = DB.queryWorkspaceBytes(work_rows) catch return;
    const result_bytes = DB.Result.rowBytes(result_rows) catch return;
    const storage = pages(storage_bytes) orelse return;
    const workspace = pages(workspace_bytes) orelse return;
    const result_memory = pages(result_bytes) orelse return;
    r.bindMemory(result_memory, result_rows) catch |err| {
        out("bind result: {s}\n", .{@errorName(err)});
        return;
    };
    db.bindMemoryFor(storage, budgets, query_refs) catch |err| {
        out("bind storage: {s}\n", .{@errorName(err)});
        return;
    };
    db.bindWorkspaceMemory(workspace, work_rows) catch |err| {
        out("bind workspace: {s}\n", .{@errorName(err)});
        return;
    };
    const load_start = nowNs();
    loadFact("ts", 100000, 5000);
    loadFact("tl", 400000, 20000);
    loadDim("ds", 5000);
    loadDim("dl", 20000);
    must("CREATE TABLE d2(id INT PRIMARY KEY, x INT NOT NULL, label TEXT NOT NULL)");
    must("INSERT INTO d2 SELECT i, i % 3, 'g-' || i FROM generate_series(0, 9) i");
    must("CREATE TABLE tiny(id INT PRIMARY KEY, x INT NOT NULL, label TEXT NOT NULL)");
    must("INSERT INTO tiny SELECT i, i * 7 % 5, 'tiny-' || i FROM generate_series(1, 10) i");
    out("# loaded in {d} ms; work limit {d}\n", .{ (nowNs() - load_start) / 1_000_000, limit });
    out("# case\tsize\touter\twork\tms\trows\tfingerprint\tstatus\n", .{});
    var text: [2048]u8 = undefined;
    for (cases) |case| {
        if (filter.len != 0 and std.mem.indexOf(u8, case.name, filter) == null) continue;
        var works: [2]u64 = .{ 0, 0 };
        var complete = true;
        for (&sizes, 0..) |*size, which| {
            const bound = case.n * (if (which == 0) @as(usize, 1) else 4);
            const source = render(&text, case.sql, size, bound);
            var best = runOnce(source, limit);
            // Fast statements: the median of five.
            if (best.failure == null and best.ns < 300_000_000) {
                var samples: [5]u64 = undefined;
                samples[0] = best.ns;
                for (1..5) |i| samples[i] = runOnce(source, limit).ns;
                std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
                best.ns = samples[2];
            }
            works[which] = best.work;
            if (best.failure != null) complete = false;
            out("{s}\t{s}\t{d}\t{d}\t{d}.{d:0>3}\t{d}\t{x}\t{s}\n", .{ case.name, size.tag, bound, best.work, best.ns / 1_000_000, (best.ns / 1000) % 1000, best.rows, best.print, if (best.failure) |err| @errorName(err) else "ok" });
        }
        if (complete and works[0] != 0) {
            // Both sizes grow 4x: exponent of work against size.
            const ratio = @as(f64, @floatFromInt(works[1])) / @as(f64, @floatFromInt(works[0]));
            out("{s}\tgrowth\t-\t{d:.2}\t-\t-\t-\texponent {d:.2}\n", .{ case.name, ratio, @log(ratio) / @log(4.0) });
        }
    }
}
