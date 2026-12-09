//! Row-width buffers off the stack (runtime-sized schemas, step 3): 255-column
//! tables through twelve levels of derived tables, views, IN and scalar
//! subqueries, joins and correlated blocks, on an in-memory build and on an
//! external integral-version build (whose decoded rows now come from the
//! query workspace, Exec.Work.takeRows). Every answer is checked against a
//! model of the data; the deepest statement checkpoint is printed.
//!
//! The thread stack is set here, not by the default: in Debug, CREATE TABLE
//! with 255 columns alone needs about 17 MiB (the parser's CreateTable
//! frames), more than the default 16 MiB thread.
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql");

const width = 255;
const t_rows = 40;
const u_rows = 20;
const depth = 12;

const shared: sql.Config = .{
    .tables = 16, .columns = width, .text_bytes = 24, .name_bytes = 32, .integer_bits = 64,
    .subqueries = 40, .relations = 4, .expr_nodes = 8192, .expr_depth = 128, .expansion_bytes = 32768,
    // Twelve nested levels of 255-column blocks (and joins of two) take
    // more select-list entries and plan columns than the default's four
    // full lists.
    .statement_targets = 24 * width,
    .nulls_first_ascending = false,
};
const plain_config: sql.Config = blk: {
    var c = shared;
    c.rows_per_table = 64;
    c.work_rows = 512;
    c.result_rows = 64;
    c.tx_writes = 4096;
    break :blk c;
};
const wide_config: sql.Config = blk: {
    var c = shared;
    c.external_storage = true;
    c.external_workspace = true;
    c.external_results = true;
    c.split_external_versions = true;
    c.integral_external_versions = true;
    c.compact_integral_scans = true;
    c.rows_per_table = 2;
    c.workspace_row_cells = 256;
    c.work_rows = 2048;
    c.result_rows = 256;
    c.tx_writes = 16384;
    break :blk c;
};
const Plain = sql.Database(plain_config);
const Wide = sql.Database(wide_config);

var plain: Plain = .{};
var plain_result: Plain.Result = .{};
var wide: Wide = .{};
var wide_result: Wide.Result = .{};
var result_memory: [16 << 20]u8 align(64) = undefined;
var workspace: [128 << 20]u8 align(64) = undefined;
var storage: [64 << 20]u8 align(64) = undefined;
var heap: [4 << 20]u8 align(64) = undefined;
var heap_scratch: [65536]u8 = undefined;
var assertions: usize = 0;

const Arenas = struct {
    words: [16 << 20]u64 = undefined,
    used: usize = 0,
    fn acquire(context: *anyopaque, count: usize) ?[]u64 {
        const self: *Arenas = @ptrCast(@alignCast(context));
        if (count > self.words.len - self.used) return null;
        defer self.used += count;
        return self.words[self.used..][0..count];
    }
    fn release(context: *anyopaque, block: []u64) void {
        _ = context;
        _ = block;
    }
};
var arenas: Arenas = .{};
var row_arenas: Wide.RowArenas = undefined;

/// The deepest frame address seen at a statement checkpoint.
var deepest: usize = std.math.maxInt(usize);
fn poll(_: ?*anyopaque) sql.Error!void {
    deepest = @min(deepest, @frameAddress());
}
var control: sql.ExecutionControl = .{ .poll = poll, .poll_interval = 1 };

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.WideStackContract;
}

/// Cell k of row i (c0 is the key).
fn cell(i: usize, k: usize) i64 {
    return if (k == 0) @intCast(i) else @intCast((i * 7 + k) % 13);
}

var text: [1 << 16]u8 = undefined;
var wanted_text: [4096]u8 = undefined;
var got_text: [4096]u8 = undefined;

fn render(comptime D: type, target: *const D.Result, out: []u8) ![]const u8 {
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
            const value = &target.row(row)[column];
            const piece = if (value.* == .null_value) "NULL" else try D.Io.format(value, false, D.Result.default_session, &cell_buffer);
            @memcpy(out[at..][0..piece.len], piece);
            at += piece.len;
        }
    }
    return out[0..at];
}

fn expect(comptime D: type, db: *D, result: *D.Result, label: []const u8, q: []const u8, wanted: []const u8) !void {
    deepest = std.math.maxInt(usize);
    const top = @frameAddress();
    db.execute(q, result) catch |err| {
        std.debug.print("wide stack: {s} failed: {s}\n", .{ label, @errorName(err) });
        return err;
    };
    const got = try render(D, result, &got_text);
    if (!std.mem.eql(u8, got, wanted)) {
        std.debug.print("wide stack: {s}\n  got:    {s}\n  wanted: {s}\n", .{ label, got, wanted });
        return error.WideStackContract;
    }
    assertions += 1;
    if (deepest != std.math.maxInt(usize)) std.debug.print("  {s:<22} deepest checkpoint {d} KiB below the caller\n", .{ label, (top - deepest) / 1024 });
}

fn createTable(w: *std.Io.Writer, name: []const u8) !void {
    try w.print("CREATE TABLE {s}(c0 INTEGER PRIMARY KEY", .{name});
    for (1..width) |k| try w.print(", c{d} INTEGER", .{k});
    try w.writeAll(")");
}

fn insertRow(w: *std.Io.Writer, name: []const u8, i: usize) !void {
    try w.print("INSERT INTO {s} VALUES ({d}", .{ name, i });
    for (1..width) |k| try w.print(", {d}", .{cell(i, k)});
    try w.writeAll(")");
}

fn statement(comptime f: anytype, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(&text);
    @call(.auto, f, .{&w} ++ args) catch unreachable;
    return w.buffered();
}

fn derived(w: *std.Io.Writer) !void {
    try w.writeAll("SELECT count(*), sum(c1), sum(c254) FROM ");
    for (0..depth) |_| try w.writeAll("(SELECT * FROM ");
    try w.writeAll("t");
    for (0..depth) |i| try w.print(" WHERE c0 > {d}) AS d{d}", .{ i, i });
}

fn nestedIn(w: *std.Io.Writer) !void {
    try w.writeAll("SELECT count(*), sum(c254) FROM t WHERE c0 IN ");
    for (0..depth) |i| try w.print("(SELECT c0 FROM t AS s{d} WHERE c0 > {d} AND c0 IN ", .{ i, i });
    try w.writeAll("(SELECT c0 FROM t)");
    for (0..depth) |_| try w.writeAll(")");
}

fn scalars(w: *std.Io.Writer) !void {
    try w.writeAll("SELECT c0, ");
    for (0..depth) |i| try w.print("(SELECT max(c{d}) + ", .{i + 1});
    try w.writeAll("0");
    for (0..depth) |_| try w.writeAll(" FROM t AS x WHERE x.c0 <= t.c0)");
    try w.writeAll(" FROM t ORDER BY c0 LIMIT 3");
}

fn print(comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(&wanted_text, format, args) catch unreachable;
}

fn workload(comptime D: type, db: *D, result: *D.Result) !void {
    db.session.control = &control;
    try db.execute(statement(createTable, .{"t"}), result);
    try db.execute(statement(createTable, .{"u"}), result);
    for (0..t_rows) |i| try db.execute(statement(insertRow, .{ "t", i }), result);
    for (0..u_rows) |i| try db.execute(statement(insertRow, .{ "u", i }), result);
    try db.execute("CREATE VIEW v0 AS SELECT * FROM t WHERE c0 >= 0", result);
    var buffer: [256]u8 = undefined;
    for (1..depth) |i| try db.execute(try std.fmt.bufPrint(&buffer, "CREATE VIEW v{d} AS SELECT * FROM v{d} WHERE c0 >= {d}", .{ i, i - 1, i % 3 }), result);

    // Point read, scan and update of the widest columns.
    try expect(D, db, result, "point read", "SELECT c0, c1, c128, c254 FROM t WHERE c0 = 5", print("5|{d}|{d}|{d}", .{ cell(5, 1), cell(5, 128), cell(5, 254) }));
    try db.execute("UPDATE t SET c254 = c254 + 100 WHERE c0 = 7", result);
    try expect(D, db, result, "updated row", "SELECT c253, c254 FROM t WHERE c0 = 7", print("{d}|{d}", .{ cell(7, 253), cell(7, 254) + 100 }));
    try db.execute("UPDATE t SET c254 = c254 - 100 WHERE c0 = 7", result);

    // Twelve derived tables: c0 > 11 survives.
    {
        var count: i64 = 0;
        var s1: i64 = 0;
        var s254: i64 = 0;
        for (depth..t_rows) |i| {
            count += 1;
            s1 += cell(i, 1);
            s254 += cell(i, 254);
        }
        try expect(D, db, result, "derived x12", statement(derived, .{}), print("{d}|{d}|{d}", .{ count, s1, s254 }));
        try expect(D, db, result, "IN x12", statement(nestedIn, .{}), print("{d}|{d}", .{ count, s254 }));
    }
    // Twelve views: v1 and v2 lift the floor to c0 >= 2.
    {
        var count: i64 = 0;
        var s254: i64 = 0;
        for (2..t_rows) |i| if (cell(i, 1) > 1) {
            count += 1;
            s254 += cell(i, 254);
        };
        try expect(D, db, result, "view chain x12", "SELECT count(*), sum(c254) FROM v11 WHERE c1 > 1", print("{d}|{d}", .{ count, s254 }));
        try expect(D, db, result, "view row x12", "SELECT c0, c200, c254 FROM v11 WHERE c0 = 3", print("3|{d}|{d}", .{ cell(3, 200), cell(3, 254) }));
    }
    // Twelve correlated scalar levels.
    {
        var w: std.Io.Writer = .fixed(&wanted_text);
        for (0..3) |r| {
            var total: i64 = 0;
            for (1..depth + 1) |k| {
                var best: i64 = 0;
                for (0..r + 1) |i| best = @max(best, cell(i, k));
                total += best;
            }
            if (r != 0) try w.writeAll(";");
            try w.print("{d}|{d}", .{ r, total });
        }
        try expect(D, db, result, "scalar x12", statement(scalars, .{}), w.buffered());
    }
    // Join, grouped, ordered.
    {
        var w: std.Io.Writer = .fixed(&wanted_text);
        var first = true;
        for (0..13) |key| {
            var count: i64 = 0;
            var s: i64 = 0;
            for (0..u_rows) |i| if (cell(i, 2) == key) {
                count += 1;
                s += cell(i, 254);
            };
            if (count == 0) continue;
            if (!first) try w.writeAll(";");
            first = false;
            try w.print("{d}|{d}|{d}", .{ key, count, s });
        }
        try expect(D, db, result, "join group", "SELECT a.c2, count(*), sum(b.c254) FROM t AS a JOIN u AS b ON a.c0 = b.c0 GROUP BY a.c2 ORDER BY a.c2", w.buffered());
    }
    // A correlated join per outer row: its decoded rows are taken and given
    // back once per execution while keyed results are kept below them.
    {
        var count: i64 = 0;
        for (0..t_rows) |i| {
            var best: ?i64 = null;
            for (0..u_rows) |j| if (cell(j, 2) == cell(i, 2)) {
                best = @max(best orelse cell(j, 1), cell(j, 1));
            };
            if (best != null and best.? == cell(i, 1)) count += 1;
        }
        try expect(D, db, result, "correlated join", "SELECT count(*) FROM t WHERE c1 = (SELECT max(x.c1) FROM t AS x JOIN u AS y ON x.c0 = y.c0 WHERE x.c2 = t.c2)", print("{d}", .{count}));
        for (0..3) |_| try expect(D, db, result, "correlated join again", "SELECT count(*) FROM t WHERE c1 = (SELECT max(x.c1) FROM t AS x JOIN u AS y ON x.c0 = y.c0 WHERE x.c2 = t.c2)", print("{d}", .{count}));
    }
    // ORDER BY over every column of a derived table, top rows.
    try expect(D, db, result, "ordered derived", "SELECT c0, c254 FROM (SELECT * FROM t WHERE c0 < 30) AS d ORDER BY c5 DESC, c0 LIMIT 2", blk: {
        var w: std.Io.Writer = .fixed(&wanted_text);
        var order: [30]usize = undefined;
        for (&order, 0..) |*item, i| item.* = i;
        std.mem.sort(usize, &order, {}, struct {
            fn less(_: void, a: usize, b: usize) bool {
                return if (cell(a, 5) != cell(b, 5)) cell(a, 5) > cell(b, 5) else a < b;
            }
        }.less);
        try w.print("{d}|{d};{d}|{d}", .{ order[0], cell(order[0], 254), order[1], cell(order[1], 254) });
        break :blk w.buffered();
    });
    db.session.control = null;
}

fn run() !void {
    std.debug.print("in-memory build, 255 columns:\n", .{});
    try workload(Plain, &plain, &plain_result);
    const budgets: [wide_config.tables]Wide.TableBudget = @splat(.{ .rows = 128, .versions = 1024, .typed_rows = true });
    const refs = try Wide.queryReferenceCount(2048);
    const bytes = try Wide.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("wide stack fixture needs {d} storage bytes\n", .{bytes});
        return error.WideStackContract;
    }
    try wide.bindMemoryFor(storage[0..bytes], budgets, refs);
    try wide.bindWorkspaceMemory(&workspace, 2048);
    try wide.bindValueMemory(&heap, &heap_scratch, heap_scratch.len);
    try wide_result.bindMemory(&result_memory, 256);
    row_arenas = .{ .context = &arenas, .acquire = Arenas.acquire, .release = Arenas.release };
    wide.bindRowArenas(&row_arenas);
    std.debug.print("external integral versions, 255 columns:\n", .{});
    try workload(Wide, &wide, &wide_result);
    try check(wide.workspace.query.row_hole_count <= 8);
    std.debug.print("wide stack contract: {d} assertions\n", .{assertions});
}

const stack_bytes: usize = if (builtin.mode == .debug) 64 << 20 else 16 << 20;

fn runOn(outcome: *anyerror!void) void {
    outcome.* = run();
}

pub fn main() !void {
    var outcome: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = stack_bytes }, runOn, .{&outcome});
    thread.join();
    return outcome;
}
