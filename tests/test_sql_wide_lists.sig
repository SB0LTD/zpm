//! Statement lists apart from table width (runtime-sized schemas, step 2):
//! GROUP BY, ORDER BY, DISTINCT ON and WITH TIES keys follow
//! Config.list_keys, and the aggregates of one query block
//! Config.block_aggregates, not Config.columns. The tables here are 4
//! columns wide; every list below is longer than that. Contracts build in
//! Debug, so an array still sized by the column limit panics on its
//! bounds check. Wide results are checked against a model of the rows and
//! against narrow statements (one aggregate, the fewest keys) that ask the
//! same thing. The assertion counter proves the suite ran.
const std = @import("std");
const sql = @import("sql");

const keys_limit = 24;
const aggregates_limit = 24;
const Db = sql.Database(.{ .tables = 3, .columns = 4, .projection_columns = 40, .list_keys = keys_limit, .block_aggregates = aggregates_limit,
    .block_windows = 12, .block_window_keys = 128, .rows_per_table = 128, .work_rows = 4096, .expr_nodes = 8192, .expr_depth = 64, .integer_bits = 32,
    .nulls_first_ascending = false, .compact_integral_scans = true });
var db: Db = .{};
var result: Db.Result = .{};
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("wide-lists contract failed at assertion {d}\n", .{assertions});
        return error.WideListsContract;
    }
}

const Stats = @TypeOf(db.workspace.query.stream_stats);
/// The executor paths the statements took, summed.
var paths: Stats = .{};

fn run(q: []const u8) !void {
    db.execute(q, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ @errorName(err), q });
        return err;
    };
    const taken = db.workspace.query.stream_stats;
    const info = @typeInfo(Stats).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (field_type == usize) @field(paths, name) += @field(taken, name);
    }
}

/// Renders the last result as `a|b;c|d` (NULL for null cells) into `out`.
fn render(out: []u8) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [Db.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            out[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                out[at] = '|';
                at += 1;
            }
            const cell = &result.rows[row].cells[column];
            const piece = if (cell.* == .null_value) "NULL" else try Db.Io.format(cell, false, Db.Result.default_session, &cell_buffer);
            @memcpy(out[at..][0..piece.len], piece);
            at += piece.len;
        }
    }
    return out[0..at];
}

var wide_text: [65536]u8 = undefined;
var narrow_text: [65536]u8 = undefined;
var column_text: [65536]u8 = undefined;

fn expect(q: []const u8, wanted: []const u8) !void {
    try run(q);
    const got = try render(&wide_text);
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ q, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn reject(q: []const u8, wanted: anyerror) !void {
    if (db.execute(q, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{q});
        return error.LimitNotEnforced;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ q, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// Column `column` of the last result, rows joined by `;`.
fn columnOf(column: usize, out: []u8) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [Db.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            out[at] = ';';
            at += 1;
        }
        const cell = &result.rows[row].cells[column];
        const piece = if (cell.* == .null_value) "NULL" else try Db.Io.format(cell, false, Db.Result.default_session, &cell_buffer);
        @memcpy(out[at..][0..piece.len], piece);
        at += piece.len;
    }
    return out[0..at];
}

/// A statement text built in a fixed buffer.
const Text = struct {
    bytes: [16384]u8 = undefined,
    len: usize = 0,
    fn add(self: *Text, piece: []const u8) void {
        @memcpy(self.bytes[self.len..][0..piece.len], piece);
        self.len += piece.len;
    }
    fn print(self: *Text, comptime format: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(self.bytes[self.len..], format, args) catch unreachable;
        self.len += written.len;
    }
    fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// `SELECT <lead>, <items...> <tail>` against `SELECT <lead>, <item> <tail>`
/// for every item: each output column of the wide statement equals the
/// narrow statement's, row for row (`tail` orders the rows). `lead` may be
/// empty. Returns the row count of the wide result.
fn wideAgainstNarrow(lead: []const u8, items: []const []const u8, tail: []const u8) !usize {
    var wide: Text = .{};
    wide.add("SELECT ");
    const lead_columns: usize = if (lead.len == 0) 0 else std.mem.count(u8, lead, ",") + 1;
    if (lead.len != 0) wide.add(lead);
    for (items, 0..) |item, index| {
        if (index != 0 or lead.len != 0) wide.add(", ");
        wide.add(item);
    }
    wide.add(" ");
    wide.add(tail);
    try run(wide.slice());
    try check(result.column_count == lead_columns + items.len);
    const rows = result.row_count;
    // Hold the wide result's text column by column.
    var held: [48][]const u8 = undefined;
    var used: usize = 0;
    for (0..result.column_count) |column| {
        const piece = try columnOf(column, wide_text[used..]);
        held[column] = piece;
        used += piece.len;
    }
    for (items, 0..) |item, index| {
        var narrow: Text = .{};
        narrow.add("SELECT ");
        if (lead.len != 0) {
            narrow.add(lead);
            narrow.add(", ");
        }
        narrow.add(item);
        narrow.add(" ");
        narrow.add(tail);
        try run(narrow.slice());
        try check(result.row_count == rows);
        if (lead.len != 0) {
            const got = try columnOf(0, &narrow_text);
            try check(std.mem.eql(u8, got, held[0]));
        }
        const got = try columnOf(lead_columns, &narrow_text);
        if (!std.mem.eql(u8, got, held[lead_columns + index])) {
            std.debug.print("column {d} ({s}) differs\n  wide   {s}\n  narrow {s}\n  {s}\n", .{ index, item, held[lead_columns + index], got, wide.slice() });
        }
        try check(std.mem.eql(u8, got, held[lead_columns + index]));
    }
    return rows;
}

// ---- the rows -----------------------------------------------------------

const rows_n = 60;
/// t(id, k, v, w): k = id % 5, v = id, w = id % 7 except NULL when id % 11 == 0.
fn kOf(id: i64) i64 {
    return @mod(id, 5);
}
fn wOf(id: i64) ?i64 {
    return if (@mod(id, 11) == 0) null else @mod(id, 7);
}

const Model = struct { count: i64 = 0, count_w: i64 = 0, sum_v: i64 = 0, sum_w: i64 = 0, min_v: i64 = std.math.maxInt(i64), max_v: i64 = std.math.minInt(i64), max_w: i64 = std.math.minInt(i64) };
fn model(k: ?i64) Model {
    var m: Model = .{};
    var id: i64 = 1;
    while (id <= rows_n) : (id += 1) {
        if (k) |wanted| if (kOf(id) != wanted) continue;
        m.count += 1;
        m.sum_v += id;
        m.min_v = @min(m.min_v, id);
        m.max_v = @max(m.max_v, id);
        if (wOf(id)) |w| {
            m.count_w += 1;
            m.sum_w += w;
            m.max_w = @max(m.max_w, w);
        }
    }
    return m;
}

/// The twenty aggregates of the wide statements: integer columns, a NULL
/// column, expressions, DISTINCT and FILTER.
const twenty = [_][]const u8{
    "sum(v)",                         "count(*)",                     "count(w)",                    "min(v)",
    "max(v)",                         "sum(w)",                       "max(w)",                      "min(w)",
    "sum(v + 1)",                     "sum(v * 2)",                   "count(DISTINCT k)",           "count(DISTINCT w)",
    "sum(k)",                         "max(k)",                       "sum(id)",                     "avg(v)",
    "sum(v) FILTER (WHERE w > 2)",    "count(*) FILTER (WHERE k = 1)", "min(v) FILTER (WHERE w IS NULL)", "sum(DISTINCT w)",
};
/// Over t joined to d (t's columns qualified).
const twenty_joined = [_][]const u8{
    "sum(t.v)",  "count(*)", "count(t.w)", "min(t.v)", "max(t.v)", "sum(t.w)", "max(t.w)",  "min(t.w)", "sum(t.id)", "count(t.v)",
    "max(t.id)", "min(t.id)", "sum(t.k)",  "max(t.k)", "min(t.k)", "count(t.k)", "count(t.id)", "sum(d.h)", "min(d.g)", "max(d.h)",
};
/// The same over integer columns only (the typed and folded fast paths).
const twenty_plain = [_][]const u8{
    "sum(v)",  "count(*)", "count(w)", "min(v)",  "max(v)",  "sum(w)",  "max(w)",  "min(w)",  "sum(id)", "count(v)",
    "max(id)", "min(id)",  "sum(k)",   "max(k)",  "min(k)",  "count(k)", "count(id)", "sum(v)", "min(w)",  "max(v)",
};

fn groupKeys(text: *Text, base: []const u8, count: usize) void {
    for (0..count) |index| {
        if (index != 0) text.add(", ");
        if (index == 0) text.add(base) else text.print("{s} + {d}", .{ base, index });
    }
}

pub fn main() !void {
    try run("CREATE TABLE t(id INTEGER PRIMARY KEY, k INTEGER, v INTEGER, w INTEGER)");
    try run("CREATE TABLE d(id INTEGER PRIMARY KEY, g INTEGER, h INTEGER)");
    {
        var insert: Text = .{};
        insert.add("INSERT INTO t VALUES ");
        var id: i64 = 1;
        while (id <= rows_n) : (id += 1) {
            if (id != 1) insert.add(", ");
            if (wOf(id)) |w| insert.print("({d}, {d}, {d}, {d})", .{ id, kOf(id), id, w }) else insert.print("({d}, {d}, {d}, NULL)", .{ id, kOf(id), id });
        }
        try run(insert.slice());
        try run("INSERT INTO d VALUES (0, 0, 10), (1, 1, 11), (2, 0, 12), (3, 1, 13), (4, 0, 14)");
    }
    try expect("SELECT count(*) FROM t", "60");

    // ---- twenty aggregates, one group -----------------------------------
    {
        const total = model(null);
        _ = try wideAgainstNarrow("", &twenty, "FROM t");
        try run("SELECT " ++ comptime join(&twenty) ++ " FROM t");
        try check(result.row_count == 1 and result.column_count == 20);
        try check(result.rows[0].cells[0].integer == total.sum_v);
        try check(result.rows[0].cells[1].integer == total.count);
        try check(result.rows[0].cells[2].integer == total.count_w);
        try check(result.rows[0].cells[3].integer == total.min_v);
        try check(result.rows[0].cells[4].integer == total.max_v);
        try check(result.rows[0].cells[5].integer == total.sum_w);
        try check(result.rows[0].cells[6].integer == total.max_w);
        try check(result.rows[0].cells[10].integer == 5);
        try check(result.rows[0].cells[11].integer == 7);
        _ = try wideAgainstNarrow("", &twenty_plain, "FROM t");
        _ = try wideAgainstNarrow("", &twenty_plain, "FROM t WHERE v > 10");
        _ = try wideAgainstNarrow("", &twenty, "FROM t WHERE k <> 3");
    }

    // ---- twenty aggregates per group --------------------------------------
    {
        const rows = try wideAgainstNarrow("k", &twenty, "FROM t GROUP BY k ORDER BY k");
        try check(rows == 5);
        try run("SELECT k, " ++ comptime join(&twenty) ++ " FROM t GROUP BY k ORDER BY k");
        for (0..5) |k| {
            const m = model(@as(i64, @intCast(k)));
            const row = &result.rows[k];
            try check(row.cells[0].integer == @as(i64, @intCast(k)));
            try check(row.cells[1].integer == m.sum_v and row.cells[2].integer == m.count and row.cells[3].integer == m.count_w);
            try check(row.cells[4].integer == m.min_v and row.cells[5].integer == m.max_v and row.cells[6].integer == m.sum_w);
        }
        _ = try wideAgainstNarrow("k", &twenty_plain, "FROM t GROUP BY k ORDER BY k");
        _ = try wideAgainstNarrow("w", &twenty_plain, "FROM t GROUP BY w ORDER BY w");
        _ = try wideAgainstNarrow("k", &twenty_plain, "FROM t WHERE v BETWEEN 5 AND 50 GROUP BY k ORDER BY k");
        _ = try wideAgainstNarrow("w", &twenty, "FROM t GROUP BY w ORDER BY w NULLS FIRST");
        // HAVING over many aggregates.
        _ = try wideAgainstNarrow("k", &twenty, "FROM t GROUP BY k HAVING sum(v) > 300 AND count(w) > 1 AND max(v) - min(v) > 40 AND sum(k) >= 0 ORDER BY k");
        _ = try wideAgainstNarrow("k", &twenty_plain, "FROM t GROUP BY k HAVING sum(v) > 360 ORDER BY k");
    }

    // ---- twenty aggregates with twelve grouping keys ---------------------
    {
        var tail: Text = .{};
        tail.add("FROM t GROUP BY ");
        groupKeys(&tail, "k", 12);
        tail.add(" ORDER BY k");
        try check(try wideAgainstNarrow("k", &twenty, tail.slice()) == 5);
        try check(try wideAgainstNarrow("k", &twenty_plain, tail.slice()) == 5);
        // The keys themselves as output columns (12 keys, 20 aggregates).
        var wide: Text = .{};
        wide.add("SELECT ");
        groupKeys(&wide, "k", 12);
        wide.add(", " ++ comptime join(&twenty_plain) ++ " FROM t GROUP BY ");
        groupKeys(&wide, "k", 12);
        wide.add(" ORDER BY ");
        groupKeys(&wide, "k", 12);
        try run(wide.slice());
        try check(result.row_count == 5 and result.column_count == 32);
        for (0..5) |k| {
            const m = model(@as(i64, @intCast(k)));
            for (0..12) |key| try check(result.rows[k].cells[key].integer == @as(i64, @intCast(k + key)));
            try check(result.rows[k].cells[12].integer == m.sum_v and result.rows[k].cells[13].integer == m.count);
        }
        // Twenty-four keys exactly; one more is refused.
        var most: Text = .{};
        most.add("SELECT count(*) FROM t GROUP BY ");
        groupKeys(&most, "v", keys_limit);
        try run(most.slice());
        try check(result.row_count == rows_n);
        var over: Text = .{};
        over.add("SELECT count(*) FROM t GROUP BY ");
        groupKeys(&over, "v", keys_limit + 1);
        try reject(over.slice(), error.ColumnCapacity);
        // Many keys over a join, grouped by dimension columns.
        _ = try wideAgainstNarrow("d.g", &[_][]const u8{ "sum(t.v)", "count(*)", "count(t.w)", "min(t.v)", "max(t.v)", "sum(t.w)", "max(t.w)", "min(t.w)", "sum(t.id)", "count(t.v)", "max(t.id)", "min(t.id)", "sum(t.k)", "max(d.h)", "min(d.h)", "sum(d.h)", "count(d.h)", "sum(t.v)", "min(t.k)", "max(t.v)" },
            "FROM t JOIN d ON t.k = d.id GROUP BY d.g ORDER BY d.g");
        _ = try wideAgainstNarrow("d.h", &twenty_joined, "FROM t JOIN d ON t.k = d.id GROUP BY d.h, d.g, d.id, t.k, d.h + 1, d.g + 1, d.id + 1, t.k + 1, d.h + 2 ORDER BY d.h");
        _ = try wideAgainstNarrow("d.g", &[_][]const u8{ "sum(t.v)", "count(*)", "count(DISTINCT t.w)", "count(DISTINCT t.k)", "sum(t.w)", "max(t.v)", "min(t.v)", "count(t.w)", "sum(t.id)", "max(t.w)" },
            "FROM t JOIN d ON t.k = d.id GROUP BY d.g ORDER BY d.g");
        _ = try wideAgainstNarrow("t.w", &[_][]const u8{ "sum(t.v)", "count(*)", "count(t.w)", "min(t.v)", "max(t.v)", "sum(d.h)", "max(d.h)", "min(d.g)", "sum(t.id)", "count(d.g)" },
            "FROM t JOIN d ON t.k = d.id GROUP BY t.w, d.g ORDER BY t.w, d.g");
    }

    // ---- ROLLUP, CUBE and GROUPING SETS (64 keys at most) ----------------
    {
        _ = try wideAgainstNarrow("k, w % 2", &twenty, "FROM t GROUP BY ROLLUP(k, w % 2) ORDER BY k, w % 2, GROUPING(w % 2)");
        _ = try wideAgainstNarrow("k, w", &twenty_plain, "FROM t GROUP BY GROUPING SETS ((k), (w), ()) ORDER BY k, w, GROUPING(k, w)");
        _ = try wideAgainstNarrow("k, w % 3", &twenty_plain, "FROM t GROUP BY CUBE(k, w % 3) ORDER BY k, w % 3, GROUPING(k, w % 3)");
        var tail: Text = .{};
        tail.add("FROM t GROUP BY ROLLUP(");
        groupKeys(&tail, "k", 10);
        tail.add(") ORDER BY k");
        // Ten keys rolled up: 5 groups at each of 10 levels (equal values
        // per k) plus the grand total.
        try check(try wideAgainstNarrow("k", &twenty_plain, tail.slice()) == 51);
        _ = try wideAgainstNarrow("d.g, t.w", &twenty_joined, "FROM t JOIN d ON t.k = d.id GROUP BY ROLLUP(d.g, t.w) ORDER BY d.g, t.w, GROUPING(d.g, t.w)");
        var over: Text = .{};
        over.add("SELECT count(*) FROM t GROUP BY ROLLUP(");
        groupKeys(&over, "v", keys_limit + 1);
        over.add(")");
        try reject(over.slice(), error.ColumnCapacity);
    }

    // ---- ORDER BY with twelve keys ----------------------------------------
    {
        // k descending, then w (NULLs last), then id: the extra keys are
        // redundant expressions and plain columns repeated.
        const order = " ORDER BY k DESC, w, k + 1, w + 1, v, v + 1, id, k * 2, w * 2, v * 2, id + 1, k";
        try run("SELECT id, k, v, w FROM t" ++ order);
        try check(result.row_count == rows_n);
        var expected_ids: [rows_n]i64 = undefined;
        for (0..rows_n) |index| expected_ids[index] = @intCast(index + 1);
        std.mem.sort(i64, &expected_ids, {}, struct {
            fn less(_: void, a: i64, b: i64) bool {
                if (kOf(a) != kOf(b)) return kOf(a) > kOf(b);
                const wa = wOf(a);
                const wb = wOf(b);
                if (wa == null and wb != null) return false;
                if (wa != null and wb == null) return true;
                if (wa != null and wb != null and wa.? != wb.?) return wa.? < wb.?;
                return a < b;
            }
        }.less);
        for (expected_ids, 0..) |id, index| try check(result.rows[index].cells[0].integer == id);
        // Top rows of the same order (a bounded sort).
        try run("SELECT id, k, v, w FROM t" ++ order ++ " LIMIT 7");
        try check(result.row_count == 7);
        for (expected_ids[0..7], 0..) |id, index| try check(result.rows[index].cells[0].integer == id);
        // Plain integer columns repeated past the table's width (the
        // single-table path and its integer top-k).
        try expect("SELECT id FROM t ORDER BY k, v, k, v, k, v, w, id, k, v, w, id LIMIT 4", "5;10;15;20");
        try expect("SELECT id FROM t WHERE v < 12 ORDER BY w DESC, k, v, w, k, v, w, k, v, w, k, v", "11;6;5;4;10;3;2;9;1;8;7");
        try run("SELECT id FROM t ORDER BY k DESC, v DESC, k, v, k, v, k, v, k, v, k, v");
        try check(result.row_count == rows_n and result.rows[0].cells[0].integer == 59 and result.rows[59].cells[0].integer == 5);
        // ORDER BY over a set operation and over VALUES.
        try expect("SELECT k, v FROM t WHERE v < 4 UNION ALL SELECT k, v FROM t WHERE v > 57 ORDER BY 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2", "0|60;1|1;2|2;3|3;3|58;4|59");
        try expect("VALUES (3, 1), (1, 2), (2, 3), (1, 1) ORDER BY 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2", "1|1;1|2;2|3;3|1");
        var most: Text = .{};
        most.add("SELECT id FROM t ORDER BY ");
        groupKeys(&most, "v", keys_limit);
        most.add(" LIMIT 2");
        try expect(most.slice(), "1;2");
        var over: Text = .{};
        over.add("SELECT id FROM t ORDER BY ");
        groupKeys(&over, "v", keys_limit + 1);
        try reject(over.slice(), error.ColumnCapacity);
    }

    // ---- FETCH FIRST ... WITH TIES over twelve keys -----------------------
    {
        var q: Text = .{};
        q.add("SELECT id FROM t ORDER BY ");
        groupKeys(&q, "k", 12);
        q.add(" FETCH FIRST 3 ROWS WITH TIES");
        try run(q.slice());
        // Every row of k = 0 ties with the first three.
        try check(result.row_count == 12);
        for (0..result.row_count) |row| try check(kOf(result.rows[row].cells[0].integer) == 0);
        try run("SELECT k, count(*) FROM t GROUP BY k ORDER BY count(*), k - k, k * 0, count(*) + 1, count(*) * 2, 1 - count(*) DESC, k * 0 + 1, count(*) - 1, count(*) + 2, count(*) + 3, count(*) + 4, count(*) + 5 FETCH FIRST 1 ROW WITH TIES");
        try check(result.row_count == 5);
    }

    // ---- DISTINCT ON eight keys -------------------------------------------
    {
        try expect("SELECT DISTINCT ON (k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7) k, v FROM t ORDER BY k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7, v DESC",
            "0|60;1|56;2|57;3|58;4|59");
        try expect("SELECT DISTINCT ON (w, k, w + 1, k + 1, w + 2, k + 2, w + 3, k + 3) w, k, v FROM t WHERE v <= 14 ORDER BY w, k, w + 1, k + 1, w + 2, k + 2, w + 3, k + 3, v",
            "0|2|7;0|4|14;1|1|1;1|3|8;2|2|2;2|4|9;3|0|10;3|3|3;4|4|4;5|0|5;5|2|12;6|1|6;6|3|13;NULL|1|11");
        var over: Text = .{};
        over.add("SELECT DISTINCT ON (");
        groupKeys(&over, "v", keys_limit + 1);
        over.add(") v FROM t");
        try reject(over.slice(), error.ColumnCapacity);
    }

    // ---- aggregates in subqueries and WITH queries ------------------------
    {
        _ = try wideAgainstNarrow("", &[_][]const u8{ "sum(s0)", "sum(s1)", "sum(s2)", "sum(s3)", "sum(s4)", "sum(s5)", "sum(s6)", "sum(s7)", "sum(s8)", "sum(s9)", "sum(s10)", "sum(s11)", "sum(s12)", "sum(s13)", "sum(s14)", "max(s15)", "sum(s16)", "sum(s17)", "sum(s18)", "sum(s19)" },
            "FROM (SELECT k, " ++ comptime aliased(&twenty) ++ " FROM t GROUP BY k) AS q");
        try run("WITH g AS (SELECT k, " ++ comptime aliased(&twenty) ++ " FROM t GROUP BY k) SELECT * FROM g ORDER BY k");
        const with_len = (try render(&column_text)).len;
        try run("SELECT k, " ++ comptime join(&twenty) ++ " FROM t GROUP BY k ORDER BY k");
        try check(result.row_count == 5 and std.mem.eql(u8, column_text[0..with_len], try render(&narrow_text)));
        // sum(v) 1830, 60 rows, 55 non-NULL w, max(v) 60, min(v) 1.
        try expect("WITH g AS (SELECT k, " ++ comptime aliased(&twenty_plain) ++ " FROM t GROUP BY k) SELECT sum(s0), sum(s1), sum(s2), max(s4), min(s3) FROM g", "1830|60|55|60|1");
        const total = model(null);
        try check(total.sum_v == 1830 and total.count == 60 and total.count_w == 55);
        try run("SELECT k, (SELECT " ++ comptime summed(&twenty_plain) ++ " FROM t AS i WHERE i.k = o.k) FROM t AS o WHERE o.v <= 5 ORDER BY k");
        try check(result.row_count == 5);
        const sub_len = (try render(&column_text)).len;
        try run("SELECT k, " ++ comptime summed(&twenty_plain) ++ " FROM t GROUP BY k ORDER BY k");
        try check(std.mem.eql(u8, column_text[0..sub_len], try render(&narrow_text)));
    }

    // ---- window functions past the table's width --------------------------
    {
        const partition = "PARTITION BY k, k + 1, k + 2, k + 3, k + 4, k + 5";
        const order = "ORDER BY v, v + 1, v + 2, v + 3, v + 4, v + 5";
        const items = [_][]const u8{
            "sum(v) OVER (" ++ partition ++ " " ++ order ++ ")",
            "rank() OVER (" ++ partition ++ " " ++ order ++ ")",
            "row_number() OVER (" ++ partition ++ " " ++ order ++ ")",
            "count(w) OVER (" ++ partition ++ " " ++ order ++ ")",
            "max(w) OVER (" ++ partition ++ ")",
            "min(v) OVER (" ++ partition ++ ")",
            "lag(v) OVER (" ++ partition ++ " " ++ order ++ ")",
            "lead(v, 2) OVER (" ++ partition ++ " " ++ order ++ ")",
            "dense_rank() OVER (" ++ order ++ ")",
            "sum(w) OVER (" ++ order ++ " ROWS BETWEEN 2 PRECEDING AND CURRENT ROW)",
        };
        const narrow = [_][]const u8{
            "sum(v) OVER (PARTITION BY k ORDER BY v)", "rank() OVER (PARTITION BY k ORDER BY v)", "row_number() OVER (PARTITION BY k ORDER BY v)",
            "count(w) OVER (PARTITION BY k ORDER BY v)", "max(w) OVER (PARTITION BY k)", "min(v) OVER (PARTITION BY k)",
            "lag(v) OVER (PARTITION BY k ORDER BY v)", "lead(v, 2) OVER (PARTITION BY k ORDER BY v)", "dense_rank() OVER (ORDER BY v)",
            "sum(w) OVER (ORDER BY v ROWS BETWEEN 2 PRECEDING AND CURRENT ROW)",
        };
        try check(try wideAgainstNarrow("id", &items, "FROM t ORDER BY id") == rows_n);
        // The redundant keys change nothing: compare with the fewest keys.
        try run("SELECT id, " ++ comptime join(&items) ++ " FROM t ORDER BY id");
        const wide_len = (try render(&column_text)).len;
        try run("SELECT id, " ++ comptime join(&narrow) ++ " FROM t ORDER BY id");
        const narrow_rendered = try render(&narrow_text);
        try check(std.mem.eql(u8, column_text[0..wide_len], narrow_rendered));
        // Windows over twenty aggregates of a grouped block.
        _ = try wideAgainstNarrow("k", &[_][]const u8{ "sum(sum(v)) OVER (ORDER BY k, k + 1, k + 2, k + 3, k + 4)", "rank() OVER (ORDER BY count(w) DESC, k, k + 1, k + 2, k + 3)", "max(v)", "min(v)", "sum(w)", "count(*)", "sum(id)", "max(w)", "min(w)", "count(w)" },
            "FROM t GROUP BY k ORDER BY k");
    }

    // ---- the aggregate limit ------------------------------------------------
    {
        var most: Text = .{};
        most.add("SELECT ");
        for (0..aggregates_limit) |index| {
            if (index != 0) most.add(", ");
            most.print("sum(v + {d})", .{index});
        }
        most.add(" FROM t");
        try run(most.slice());
        try check(result.row_count == 1 and result.column_count == aggregates_limit);
        const sum_v = model(null).sum_v;
        for (0..aggregates_limit) |index| try check(result.rows[0].cells[index].integer == sum_v + rows_n * @as(i64, @intCast(index)));
        // Equal calls count once.
        var repeated: Text = .{};
        repeated.add("SELECT ");
        for (0..aggregates_limit + 6) |index| {
            if (index != 0) repeated.add(", ");
            repeated.print("sum(v + {d})", .{index % 4});
        }
        repeated.add(" FROM t");
        try run(repeated.slice());
        try check(result.column_count == aggregates_limit + 6 and result.rows[0].cells[aggregates_limit + 5].integer == sum_v + rows_n);
        var over: Text = .{};
        over.add("SELECT ");
        for (0..aggregates_limit + 1) |index| {
            if (index != 0) over.add(", ");
            over.print("sum(v + {d})", .{index});
        }
        over.add(" FROM t");
        try reject(over.slice(), error.StatementTooComplex);
        // In HAVING and ORDER BY too.
        var hidden: Text = .{};
        hidden.add("SELECT k FROM t GROUP BY k HAVING ");
        for (0..aggregates_limit + 1) |index| {
            if (index != 0) hidden.add(" AND ");
            hidden.print("max(v + {d}) > 0", .{index});
        }
        try reject(hidden.slice(), error.StatementTooComplex);
    }

    try fastPaths();

    // The database still answers after the refusals.
    try expect("SELECT k, count(*) FROM t GROUP BY k ORDER BY k", "0|12;1|12;2|12;3|12;4|12");
    const info = @typeInfo(Stats).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (field_type == usize and comptime std.mem.endsWith(u8, name, "_plans")) if (@field(paths, name) != 0)
            std.debug.print("  {s}: {d}\n", .{ name, @field(paths, name) });
    }
    std.debug.print("PASS SQL wide lists: {d} assertions\n", .{assertions});
}

fn join(comptime items: []const []const u8) []const u8 {
    @setEvalBranchQuota(100000);
    comptime var out: []const u8 = "";
    inline for (items, 0..) |item, index| out = out ++ (if (index == 0) "" else ", ") ++ item;
    return out;
}

fn aliased(comptime items: []const []const u8) []const u8 {
    @setEvalBranchQuota(100000);
    comptime var out: []const u8 = "";
    inline for (items, 0..) |item, index| out = out ++ (if (index == 0) "" else ", ") ++ item ++ std.fmt.comptimePrint(" AS s{d}", .{index});
    return out;
}

fn summed(comptime items: []const []const u8) []const u8 {
    @setEvalBranchQuota(100000);
    comptime var out: []const u8 = "";
    inline for (items, 0..) |item, index| out = out ++ (if (index == 0) "" else " + ") ++ item;
    return out;
}

// ---- the executor's fast paths against the general one --------------------
//
// The same wide statements on a database with the typed, compact,
// factorized, dimension and summary paths turned on (external storage) and
// on one with none: results must be equal.

fn fastConfig(comptime fast_paths: bool) sql.Config {
    return .{ .external_storage = fast_paths, .tables = 4, .columns = 4, .projection_columns = 40, .list_keys = keys_limit,
        .block_aggregates = aggregates_limit, .block_windows = 12, .block_window_keys = 128, .relations = 4,
        .rows_per_table = if (fast_paths) 2 else 512, .work_rows = 16384, .result_rows = 512, .tx_writes = 4096, .expr_nodes = 8192,
        .integer_bits = 32, .nulls_first_ascending = false, .compact_integral_scans = fast_paths, .factorized_aggregates = fast_paths,
        .typed_grouped_aggregates = fast_paths, .dimension_group_ids = fast_paths, .dimension_distinct_groups = fast_paths,
        .summary_groups = if (fast_paths) 64 else 0, .fact_summaries = if (fast_paths) 4 else 0, .fact_summary_bytes = 1 << 20,
        .fact_dictionary_bytes = 1 << 18, .fact_summary_rows = 64 };
}
const Fast = sql.Database(fastConfig(true));
const Slow = sql.Database(fastConfig(false));
var fast: Fast = .{};
var slow: Slow = .{};
var fast_result: Fast.Result = .{};
var slow_result: Slow.Result = .{};
var fast_memory: [8 << 20]u8 align(64) = undefined;
var fast_taken: Stats = .{};
const fact_rows = 400;

fn renderOf(comptime D: type, target: *const D.Result, out: []u8) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [D.Io.format_bytes]u8 = undefined;
    for (0..target.row_count) |row| {
        if (row != 0) {
            out[at] = ';';
            at += 1;
        }
        for (0..target.column_count) |column| {
            if (column != 0) {
                out[at] = '|';
                at += 1;
            }
            const cell = &target.rows[row].cells[column];
            const piece = if (cell.* == .null_value) "NULL" else try D.Io.format(cell, false, D.Result.default_session, &cell_buffer);
            @memcpy(out[at..][0..piece.len], piece);
            at += piece.len;
        }
    }
    return out[0..at];
}

var fast_text: [1 << 17]u8 = undefined;
var slow_text: [1 << 17]u8 = undefined;

/// Runs `q` on both databases: equal results. Returns the row count.
fn both(q: []const u8) !usize {
    fast.execute(q, &fast_result) catch |err| {
        std.debug.print("fast {s}: {s}\n", .{ @errorName(err), q });
        return err;
    };
    const taken = fast.workspace.query.stream_stats;
    const info = @typeInfo(Stats).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (field_type == usize) @field(fast_taken, name) += @field(taken, name);
    }
    slow.execute(q, &slow_result) catch |err| {
        std.debug.print("slow {s}: {s}\n", .{ @errorName(err), q });
        return err;
    };
    const a = try renderOf(Fast, &fast_result, &fast_text);
    const b = try renderOf(Slow, &slow_result, &slow_text);
    if (!std.mem.eql(u8, a, b)) std.debug.print("{s}\n  fast {s}\n  slow {s}\n", .{ q, a, b });
    try check(std.mem.eql(u8, a, b));
    return fast_result.row_count;
}

fn bothLoad(q: []const u8) !void {
    try fast.execute(q, &fast_result);
    try slow.execute(q, &slow_result);
}

/// f(id, k, w, v): k = id % 40 (a d1 id), w = id % 10 (a d2 id) except NULL
/// when id % 37 == 0, v = id * 3 % 101 except NULL when id % 29 == 0.
fn fastPaths() !void {
    try fast.bindMemory(&fast_memory, fact_rows + 64, (fact_rows + 64) * 2, 16384);
    try bothLoad("CREATE TABLE f(id INTEGER PRIMARY KEY, k INTEGER, w INTEGER, v INTEGER)");
    try bothLoad("CREATE TABLE d1(id INTEGER PRIMARY KEY, g INTEGER, h INTEGER)");
    try bothLoad("CREATE TABLE d2(id INTEGER PRIMARY KEY, g INTEGER, h INTEGER)");
    var load: Text = .{};
    load.add("INSERT INTO d1 VALUES ");
    for (0..40) |i| {
        if (i != 0) load.add(", ");
        load.print("({d}, {d}, {d})", .{ i, i % 4, i % 7 });
    }
    try bothLoad(load.slice());
    load.len = 0;
    load.add("INSERT INTO d2 VALUES ");
    for (0..10) |i| {
        if (i != 0) load.add(", ");
        load.print("({d}, {d}, {d})", .{ i, i % 3, i % 5 });
    }
    try bothLoad(load.slice());
    var id: usize = 0;
    while (id < fact_rows) : (id += 50) {
        load.len = 0;
        load.add("INSERT INTO f VALUES ");
        for (id..id + 50) |i| {
            if (i != id) load.add(", ");
            load.print("({d}, {d}, ", .{ i, i % 40 });
            if (i % 37 == 0) load.add("NULL, ") else load.print("{d}, ", .{i % 10});
            if (i % 29 == 0) load.add("NULL)") else load.print("{d})", .{i * 3 % 101});
        }
        try bothLoad(load.slice());
    }
    try bothLoad("CREATE TABLE g(id INTEGER PRIMARY KEY, b INTEGER, w INTEGER, v INTEGER)");
    id = 0;
    while (id < fact_rows) : (id += 50) {
        load.len = 0;
        load.add("INSERT INTO g VALUES ");
        for (id..id + 50) |i| {
            if (i != id) load.add(", ");
            load.print("({d}, {d}, {d}, {d})", .{ i, (i % 25) * 1000, i % 10, i * 7 % 103 });
        }
        try bothLoad(load.slice());
    }
    try check(try both("SELECT count(*), sum(v) FROM f") == 1);

    const plain = "sum(v), count(*), count(w), min(v), max(v), sum(w), max(w), min(w), sum(id), count(v), max(id), min(id), sum(k), max(k), min(k), count(k), count(id)";
    const joined = "sum(f.v), count(*), count(f.w), min(f.v), max(f.v), sum(f.w), max(f.w), min(f.w), sum(f.id), count(f.v), max(f.id), min(f.id), sum(f.k), max(f.k), min(f.k), count(f.k), count(f.id)";
    // One table, twenty aggregates.
    _ = try both("SELECT " ++ plain ++ " FROM f");
    _ = try both("SELECT " ++ plain ++ " FROM f WHERE v > 10");
    _ = try both("SELECT " ++ plain ++ " FROM f WHERE v BETWEEN 10 AND 70 AND k < 30");
    try check(try both("SELECT k, " ++ plain ++ " FROM f GROUP BY k ORDER BY k") == 40);
    _ = try both("SELECT w, " ++ plain ++ " FROM f GROUP BY w ORDER BY w");
    _ = try both("SELECT k, " ++ plain ++ " FROM f WHERE v < 80 GROUP BY k ORDER BY k");
    _ = try both("SELECT w, " ++ plain ++ " FROM f WHERE v > 5 AND k <> 3 GROUP BY w HAVING count(*) > 2 ORDER BY w");
    _ = try both("SELECT k, w, " ++ plain ++ " FROM f GROUP BY k, w ORDER BY k, w");
    _ = try both("SELECT " ++ comptime join(&twenty) ++ " FROM f");
    _ = try both("SELECT w, count(DISTINCT k), count(DISTINCT v), " ++ plain ++ " FROM f GROUP BY w ORDER BY w");
    _ = try both("SELECT k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7, k + 8, k + 9, k + 10, k + 11, " ++ plain ++
        " FROM f GROUP BY k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7, k + 8, k + 9, k + 10, k + 11 ORDER BY k");
    _ = try both("SELECT w, k, " ++ plain ++ " FROM f GROUP BY ROLLUP(w, k) ORDER BY w, k, GROUPING(w, k)");
    // Joined to dimensions: dimension groups, factorized, star and pivot paths.
    _ = try both("SELECT d1.g, " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY d1.g ORDER BY d1.g");
    _ = try both("SELECT d1.g, f.w, " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY d1.g, f.w ORDER BY d1.g, f.w");
    _ = try both("SELECT d1.h, " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id WHERE f.v > 20 GROUP BY d1.h ORDER BY d1.h");
    _ = try both("SELECT d1.g, f.w, " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY ROLLUP(d1.g, f.w) ORDER BY d1.g, f.w, GROUPING(d1.g, f.w)");
    _ = try both("SELECT d1.g, count(DISTINCT f.v), count(DISTINCT f.w), count(DISTINCT f.k), " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY d1.g ORDER BY d1.g");
    _ = try both("SELECT d1.g, d2.g, " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id GROUP BY d1.g, d2.g ORDER BY d1.g, d2.g");
    _ = try both("SELECT d1.g, d2.h, count(DISTINCT f.v), " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id GROUP BY d1.g, d2.h ORDER BY d1.g, d2.h");
    _ = try both("SELECT d1.g, d2.g, d1.h, d2.h, " ++ joined ++ " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id GROUP BY d1.g, d2.g, d1.h, d2.h ORDER BY d1.g, d2.g, d1.h, d2.h");
    _ = try both("SELECT d1.g, count(*), sum(CASE WHEN d2.h = 0 THEN f.v ELSE 0 END), sum(CASE WHEN d2.h = 1 THEN f.v ELSE 0 END), sum(CASE WHEN d2.h = 2 THEN f.v ELSE 0 END)," ++
        " sum(CASE WHEN d2.h = 3 THEN f.v ELSE 0 END), sum(CASE WHEN d2.h = 4 THEN f.v ELSE 0 END), sum(CASE WHEN d2.g = 0 THEN f.v ELSE 0 END), sum(CASE WHEN d2.g = 1 THEN f.v ELSE 0 END)," ++
        " sum(CASE WHEN d2.g = 2 THEN f.v ELSE 0 END), sum(CASE WHEN d2.id = 7 THEN f.v ELSE 0 END), sum(CASE WHEN d2.id = 8 THEN f.v ELSE 0 END), sum(f.v)" ++
        " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id GROUP BY d1.g ORDER BY d1.g");
    _ = try both("SELECT d1.g, sum(q.s), sum(q.c), max(q.m), min(q.n), sum(q.t), count(*) FROM (SELECT k, sum(v) AS s, count(*) AS c, max(v) AS m, min(v) AS n, sum(w) AS t FROM f GROUP BY k) AS q" ++
        " JOIN d1 ON q.k = d1.id GROUP BY d1.g ORDER BY d1.g");
    // COUNT, SUM and AVG only: the typed channel paths.
    const summable = "count(*), count(v), count(w), count(k), count(id), sum(v), sum(w), sum(k), sum(id), avg(v), avg(w), avg(k), avg(id)";
    const fact_summable = "count(*), count(f.v), count(f.w), count(f.k), count(f.id), sum(f.v), sum(f.w), sum(f.k), sum(f.id), avg(f.v), avg(f.w), avg(f.k), avg(f.id)";
    _ = try both("SELECT " ++ summable ++ " FROM f");
    _ = try both("SELECT w, " ++ summable ++ " FROM f GROUP BY w ORDER BY w");
    _ = try both("SELECT k, " ++ summable ++ " FROM f WHERE v > 3 GROUP BY k ORDER BY k");
    _ = try both("SELECT b, count(*), count(v), count(w), count(b), count(id), sum(v), sum(w), sum(b), sum(id), avg(v), avg(w), avg(id) FROM g GROUP BY b ORDER BY b");
    _ = try both("SELECT b, count(*), count(v), count(w), count(b), count(id), sum(v), sum(w), sum(b), sum(id), avg(v), avg(w), avg(id) FROM g WHERE v > 9 GROUP BY b ORDER BY b");
    _ = try both("SELECT d1.g, " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY d1.g ORDER BY d1.g");
    _ = try both("SELECT d1.g, d1.h, " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY d1.g, d1.h ORDER BY d1.g, d1.h");
    _ = try both("SELECT d1.g, f.w, " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY d1.g, f.w ORDER BY d1.g, f.w");
    _ = try both("SELECT d1.h, f.w, " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY ROLLUP(d1.h, f.w) ORDER BY d1.h, f.w, GROUPING(d1.h, f.w)");
    _ = try both("SELECT d1.g, count(DISTINCT f.v), count(DISTINCT f.w), " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id GROUP BY d1.g ORDER BY d1.g");
    _ = try both("SELECT d1.g, d2.g, " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id GROUP BY d1.g, d2.g ORDER BY d1.g, d2.g");
    _ = try both("SELECT d1.h, d2.h, count(DISTINCT f.v), " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id GROUP BY d1.h, d2.h ORDER BY d1.h, d2.h");
    _ = try both("SELECT d1.g, d2.g, " ++ fact_summable ++ " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id WHERE f.v > 7 GROUP BY d1.g, d2.g ORDER BY d1.g, d2.g");
    _ = try both("SELECT d1.g, count(*), count(DISTINCT f.v), sum(CASE WHEN d2.h = 0 THEN f.v ELSE 0 END), sum(CASE WHEN d2.h = 1 THEN f.v ELSE 0 END), sum(CASE WHEN d2.h = 2 THEN f.v ELSE 0 END)," ++
        " sum(CASE WHEN d2.h = 3 THEN f.v ELSE 0 END), sum(CASE WHEN d2.h = 4 THEN f.v ELSE 0 END), sum(CASE WHEN d2.g = 0 THEN f.v ELSE 0 END), sum(CASE WHEN d2.g = 1 THEN f.v ELSE 0 END)," ++
        " sum(CASE WHEN d2.g = 2 THEN f.v ELSE 0 END), sum(CASE WHEN d2.id = 7 THEN f.v ELSE 0 END), sum(CASE WHEN d2.id = 8 THEN f.v ELSE 0 END), sum(f.v)" ++
        " FROM f JOIN d1 ON f.k = d1.id JOIN d2 ON f.w = d2.id GROUP BY d1.g ORDER BY d1.g");
    _ = try both("SELECT a.k, count(*), sum(b.v), sum(a.v), count(b.w), count(a.w), sum(b.id), sum(a.id), count(b.v), count(a.v) FROM f AS a JOIN f AS b ON a.w = b.w GROUP BY a.k ORDER BY a.k");
    _ = try both("SELECT a.k, b.b, count(*), sum(b.v), sum(a.v), count(b.w), count(a.w), sum(b.id), sum(a.id), count(b.v), count(a.v) FROM f AS a JOIN g AS b ON a.id = b.v GROUP BY a.k, b.b ORDER BY a.k, b.b");
    // Wide ORDER BY lists over integer columns (top-k paths).
    _ = try both("SELECT id, k, v FROM f ORDER BY k, v, k, v, k, v, w, id, k, v, w, id LIMIT 9");
    _ = try both("SELECT id, k, v FROM f ORDER BY k DESC, v, w, id, k, v, w, id, k, v, w, id LIMIT 20");
    _ = try both("SELECT id FROM f ORDER BY v, v + 1, v + 2, v + 3, v + 4, v + 5, v + 6, v + 7, v + 8, id LIMIT 6");
    _ = try both("SELECT id, k FROM f ORDER BY k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7, k + 8, k + 9 FETCH FIRST 3 ROWS WITH TIES");
    _ = try both("SELECT DISTINCT ON (k, w, k + 1, w + 1, k + 2, w + 2, k + 3, w + 3) k, w, id FROM f ORDER BY k, w, k + 1, w + 1, k + 2, w + 2, k + 3, w + 3, id DESC");
    // Window functions past the width.
    _ = try both("SELECT id, sum(v) OVER (PARTITION BY k, k + 1, k + 2, k + 3, k + 4 ORDER BY id, id + 1, id + 2, id + 3, id + 4), rank() OVER (PARTITION BY w ORDER BY v, id)," ++
        " row_number() OVER (ORDER BY k, w, v, id), count(*) OVER (PARTITION BY k), max(v) OVER (PARTITION BY w), min(v) OVER (PARTITION BY k, w), lag(v) OVER (ORDER BY id) FROM f ORDER BY id");

    const info = @typeInfo(Stats).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (field_type == usize and comptime std.mem.endsWith(u8, name, "_plans")) if (@field(fast_taken, name) != 0)
            std.debug.print("  fast {s}: {d}\n", .{ name, @field(fast_taken, name) });
    }
    // The wide statements reached the fast paths (and their arrays).
    try check(fast_taken.summary_plans != 0 and fast_taken.dense_plans != 0 and fast_taken.filtered_fold_plans != 0 and fast_taken.star_plans != 0);
    try check(fast_taken.dimension_group_plans != 0 and fast_taken.dimension_rollup_plans != 0 and fast_taken.dimension_distinct_plans != 0);
}
