//! Wide SELECTs at projection_columns 1664 (PostgreSQL's target-list limit)
//! over a 1600-column table, with exact results:
//! - 1664 computed items without FROM, and 1664 output columns over a table
//!   (SELECT *, 64 more);
//! - SELECT * with ORDER BY, GROUP BY of 1601 outputs, DISTINCT of 1600, a
//!   window over 1601, a UNION of two 800-wide selects, nested derived
//!   tables three deep;
//! - the statement_targets limit (select lists and plan output columns of
//!   one statement together) refused with 54001, in the parser and in the
//!   binder, and projection_columns with 54000;
//! - the deepest stack of each statement kind, measured on a painted stack
//!   and printed (RamSQL sizes its reactor stack from these).
//! Select lists, plan columns and per-block executor state live in the
//! statement's pools and workspace, sized by the statement's real width,
//! so the build costs about what a 48-column one does (sizes printed).
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql");

const width = 1600;
const projection = 1664;
const rows = 6;
const bound_rows = 400;
const result_width = 16;
const work_rows = 8192;

const config: sql.Config = .{
    .tables = 4, .columns = width, .projection_columns = projection, .rows_per_table = 16, .work_rows = work_rows,
    .workspace_row_cells = 16, .external_workspace = true, .external_storage = true,
    .result_rows = 16, .result_width = result_width, .external_results = true,
    .text_bytes = 24, .name_bytes = 32, .integer_bits = 64, .subqueries = 24, .relations = 4,
    .expr_nodes = 16384, .expr_depth = 128, .expansion_bytes = 65000, .tx_writes = 4096,
    .nulls_first_ascending = false,
};
const DB = sql.Database(config);
/// Whether this ZPM has the statement_targets limit (the contract also
/// measures builds from before it).
const pooled = @hasField(sql.Config, "statement_targets");

var db: DB = .{};
var result: DB.Result = .{};
var result_bytes: [DB.Result.rowBytes(bound_rows) catch unreachable]u8 align(64) = undefined;
var storage: [DB.backingBytes(16, 64, 65536) catch unreachable]u8 align(64) = undefined;
var workspace: [DB.queryWorkspaceBytes(work_rows) catch unreachable]u8 align(64) = undefined;
var assertions: usize = 0;
var text: [1 << 17]u8 = undefined;

const stack_bytes: usize = 16 << 20;
/// What is painted below the statement's caller.
const painted: usize = stack_bytes - (1 << 20);
const paint_word: usize = 0x5a5a_c3c3_5a5a_c3c3;

noinline fn paint(top: usize) void {
    var at = (@frameAddress() - 512) & ~@as(usize, 7);
    const floor = top - painted;
    while (at > floor) : (at -= 8) @as(*volatile usize, @ptrFromInt(at)).* = paint_word;
}

noinline fn used(top: usize) usize {
    var at = (top - painted + 8) & ~@as(usize, 7);
    while (at < top and @as(*volatile usize, @ptrFromInt(at)).* == paint_word) at += 8;
    return top - at;
}

const Kind = struct { label: []const u8, kib: usize = 0 };
var kinds: [32]Kind = undefined;
var kind_count: usize = 0;
var deepest: usize = 0;

fn note(label: []const u8, bytes: usize) void {
    const kib = (bytes + 1023) / 1024;
    deepest = @max(deepest, kib);
    for (kinds[0..kind_count]) |*kind| if (std.mem.eql(u8, kind.label, label)) {
        kind.kib = @max(kind.kib, kib);
        return;
    };
    kinds[kind_count] = .{ .label = label, .kib = kib };
    kind_count += 1;
}

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.WideSelectContract;
}

/// Cell k of table row i.
fn value(i: usize, k: usize) i64 {
    return @intCast(i * 10_000 + k);
}

/// Runs `q` on a painted stack, recording its depth under `label`.
fn run(label: []const u8, q: []const u8) !void {
    const top = @frameAddress();
    paint(top);
    db.execute(q, &result) catch |err| {
        std.debug.print("wide select: {s} failed: {s}\n", .{ label, @errorName(err) });
        return err;
    };
    note(label, used(top));
}

/// `q` is refused with `wanted` and a message naming `needle`.
fn refused(label: []const u8, q: []const u8, wanted: anyerror, needle: []const u8) !void {
    const top = @frameAddress();
    paint(top);
    if (db.execute(q, &result)) |_| {
        std.debug.print("wide select: {s} ran, {s} was expected\n", .{ label, @errorName(wanted) });
        return error.WideSelectContract;
    } else |err| {
        note(label, used(top));
        const message = if (db.messages.describes(err)) db.messages.text(.message) else "";
        const ok = err == wanted and std.mem.indexOf(u8, message, needle) != null;
        if (!ok) std.debug.print("wide select: {s}: {s}: \"{s}\"\n", .{ label, @errorName(err), message });
        try check(ok);
    }
}

/// The result is `count` rows of `columns` cells, cell (r, c) = want(r, c).
fn expect(count: usize, columns: usize, comptime want: fn (usize, usize) i64) !void {
    if (result.row_count != count or result.column_count != columns) {
        std.debug.print("wide select: {d} rows of {d}, wanted {d} of {d}\n", .{ result.row_count, result.column_count, count, columns });
        return error.WideSelectContract;
    }
    for (0..count) |r| for (result.row(r), 0..) |cell, c| {
        if (cell != .integer or cell.integer != want(r, c)) {
            std.debug.print("wide select: row {d} column {d} differs: {s} {d}, wanted {d}\n", .{ r, c, @tagName(cell), if (cell == .integer) cell.integer else 0, want(r, c) });
            return error.WideSelectContract;
        }
    };
    assertions += count * columns;
}

fn statement(comptime head: []const u8, comptime item: []const u8, from: usize, to: usize, comptime tail: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(&text);
    try w.writeAll(head);
    for (from..to) |k| {
        if (k != from) try w.writeAll(",");
        try w.print(item, .{k});
    }
    try w.writeAll(tail);
    return w.buffered();
}

fn computed(_: usize, c: usize) i64 {
    return @intCast(c);
}
fn descending(r: usize, c: usize) i64 {
    return value(5 - r, c);
}
fn widest(r: usize, c: usize) i64 {
    return if (c < width) value(r, c) else value(r, 0) + @as(i64, @intCast(c - width + 1));
}
fn grouped(r: usize, c: usize) i64 {
    // Rows 0, 2, 4 (g 0) and 1, 3, 5 (g 1): max(c7) + c.
    if (c == 0) return @intCast(r);
    const sum: i64 = if (r == 0) 40_007 else 50_007;
    return sum + @as(i64, @intCast(c));
}
fn distinct(r: usize, c: usize) i64 {
    return if (c == 0) @intCast(r) else @intCast(c);
}
fn windowed(r: usize, c: usize) i64 {
    return if (c == 0) @intCast(6 - r) else value(r, c - 1);
}
fn unioned(r: usize, c: usize) i64 {
    // Rows 0, 1 of c0..c799, then rows 4, 5 of c800..c1599.
    return if (r < 2) value(r, c) else value(r + 2, c + 800);
}
fn nested(r: usize, c: usize) i64 {
    return value(5 - r, c);
}

fn workload() !void {
    try run("CREATE TABLE", try statement("CREATE TABLE w (", "c{d} BIGINT", 0, width, ")"));
    for (0..rows) |i| {
        var w: std.Io.Writer = .fixed(&text);
        try w.writeAll("INSERT INTO w VALUES (");
        for (0..width) |k| try w.print("{s}{d}", .{ if (k == 0) "" else ",", value(i, k) });
        try w.writeAll(")");
        try run("INSERT", w.buffered());
    }

    try run("1664 items", try statement("SELECT ", "{d}+0", 0, projection, ""));
    try expect(1, projection, computed);

    try run("SELECT * ORDER BY", "SELECT * FROM w ORDER BY c0 DESC LIMIT 4");
    try expect(4, width, descending);

    try run("1664 over a table", try statement("SELECT *,", "c0+{d}", 1, projection - width + 1, " FROM w ORDER BY c0 LIMIT 3"));
    try expect(3, projection, widest);

    try run("GROUP BY 1601", try statement("SELECT c0 / 10000 % 2 AS g,", "max(c7)+{d}", 1, width + 1, " FROM w GROUP BY c0 / 10000 % 2 ORDER BY g"));
    try expect(2, width + 1, grouped);

    try run("DISTINCT 1600", try statement("SELECT DISTINCT c0 / 10000 % 2,", "c{d}-c0", 1, width, " FROM w ORDER BY 1"));
    try expect(2, width, distinct);

    try run("window 1601", "SELECT row_number() OVER (ORDER BY c0 DESC) AS rn, w.* FROM w ORDER BY c0 LIMIT 3");
    try expect(3, width + 1, windowed);

    {
        var w: std.Io.Writer = .fixed(&text);
        try w.writeAll("SELECT ");
        for (0..800) |k| try w.print("{s}c{d}", .{ if (k == 0) "" else ",", k });
        try w.writeAll(" FROM w WHERE c0 < 20000 UNION SELECT ");
        for (800..width) |k| try w.print("{s}c{d}", .{ if (k == 800) "" else ",", k });
        try w.writeAll(" FROM w WHERE c0 >= 40000 ORDER BY 1");
        try run("UNION 2 x 800", w.buffered());
        try expect(4, 800, unioned);
    }

    try run("derived x3", "SELECT * FROM (SELECT * FROM (SELECT * FROM (SELECT * FROM w WHERE c0 > 0) a WHERE c1 > 20000) b WHERE c2 > 30000) c ORDER BY c0 DESC LIMIT 2");
    try expect(2, width, nested);

    // One column past projection_columns: 54000.
    try refused("1665 items", try statement("SELECT ", "{d}+0", 0, projection + 1, ""), error.ColumnCapacity, "projection_columns");
    if (comptime pooled) {
        // statement_targets 0: 4 x projection_columns + 4 x subqueries.
        const targets = 4 * projection + 4 * config.subqueries;
        // Five 1600-column select lists (8000 entries) in the parser...
        {
            var w: std.Io.Writer = .fixed(&text);
            for (0..5) |branch| {
                if (branch != 0) try w.writeAll(" UNION ALL ");
                try w.writeAll("SELECT ");
                for (0..width) |k| try w.print("{s}c{d}", .{ if (k == 0) "" else ",", k });
                try w.writeAll(" FROM w");
            }
            try check(5 * width > targets);
            try refused("5 x 1600 listed", w.buffered(), error.StatementTooComplex, "statement_targets");
        }
        // ... and five SELECT * (9 plans of 1600 columns) in the binder.
        try refused("5 x SELECT *", "SELECT * FROM w UNION ALL SELECT * FROM w UNION ALL SELECT * FROM w UNION ALL SELECT * FROM w UNION ALL SELECT * FROM w", error.StatementTooComplex, "statement_targets");
        // The statement after a refusal runs as before.
        try run("SELECT * ORDER BY", "SELECT * FROM w ORDER BY c0 DESC LIMIT 4");
        try expect(4, width, descending);
    }
    try run("DROP TABLE", "DROP TABLE w");
}

fn body() !void {
    try db.bindMemory(&storage, 16, 64, 65536);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    try result.bindMemory(&result_bytes, bound_rows);
    try workload();
    std.debug.print("wide select, {d} output columns over {d}, {s}, {d} MiB thread; deepest stack per statement:\n", .{ projection, width, @tagName(builtin.mode), stack_bytes >> 20 });
    for (kinds[0..kind_count]) |*kind| std.debug.print("  {s:<20} {d} KiB\n", .{ kind.label, kind.kib });
    // Measured (Windows x64): every statement here within 2.5 MiB in
    // ReleaseSafe and 5.7 MiB in Debug, the SELECTs within 1.7 / 4.4 MiB.
    // A fixed 8 MiB thread holds them, whatever projection_columns is.
    try check(deepest < 8 * 1024);
}

fn runOn(outcome: *?anyerror) void {
    body() catch |err| {
        outcome.* = err;
    };
}

pub fn main(init: std.process.Init) !void {
    var outcome: ?anyerror = null;
    const thread = try std.Thread.spawn(.{ .stack_size = stack_bytes }, runOn, .{&outcome});
    thread.join();
    if (outcome) |err| return err;
    var output: [512]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&output,
        "{{\"suite\":\"wide-select\",\"passed\":true,\"assertions\":{d},\"deepest_stack_kib\":{d},\"database_bytes\":{d},\"result_header_bytes\":{d}}}\n",
        .{ assertions, deepest, @sizeOf(DB), @sizeOf(DB.Result) }));
}
