//! Result rows sized by the statement, not by the widest select list.
//!
//! A result binds a budget of cells (Result.bindMemory: rows at
//! Config.result_width cells each, plus value bytes); a statement of N
//! output columns gets cells / N rows from it. This contract builds 1600
//! output columns (projection_columns = columns = 1600, PostgreSQL's
//! table width) while sizing results at 16 cells per row, and checks:
//! - a 1600-column SELECT returns every value exactly, four rows at most
//!   from the bound 400 default-width rows (6400 cells);
//! - a one-column SELECT gets 6400 rows from the same bytes;
//! - a wide result past the capacity fails cleanly (RowCapacity), and so
//!   does a statement wider than the whole binding;
//! - a wide result is read in batches through a result stream and through
//!   a cursor (FETCH), each batch no larger than the cells allow.
//! A second build keeps 8 stored columns and allows 1600 output columns
//! (projection_columns above 255): 1600-expression SELECT, DISTINCT and
//! GROUP BY lists over a two-column table, results sized at 8 cells.
const std = @import("std");
const sql = @import("sql");

const width = 1600;
const rows = 6;
const bound_rows = 400;
const result_width = 16;
/// Query workspace rows of 16 cells (bound at run time, as servers do).
const work_rows = 8192;

const config: sql.Config = .{
    .tables = 4, .columns = width, .rows_per_table = 16, .work_rows = work_rows, .workspace_row_cells = 16, .external_workspace = true, .external_storage = true,
    .result_rows = 16, .result_width = result_width, .external_results = true,
    .text_bytes = 24, .name_bytes = 32, .integer_bits = 64, .subqueries = 24, .relations = 4,
    .expr_nodes = 16384, .expr_depth = 128, .expansion_bytes = 65000, .tx_writes = 4096,
    .cursor_rows = 16, .nulls_first_ascending = false,
};
const DB = sql.Database(config);

/// Narrow tables, wide select lists: 8 stored columns, 1600 output columns,
/// results sized at 8 cells per row.
const Narrow = sql.Database(.{ .tables = 2, .columns = 8, .projection_columns = width, .rows_per_table = 64, .work_rows = 1024,
    .result_rows = 64, .result_width = 8, .external_results = true,
    .text_bytes = 24, .name_bytes = 32, .integer_bits = 64, .expr_nodes = 16384, .expr_depth = 128, .expansion_bytes = 65000,
    .nulls_first_ascending = false });
var narrow_db: Narrow = .{};
var narrow_schema_result: Narrow.Result = .{};
var narrow_schema_bytes: [Narrow.Result.rowBytes(1024) catch unreachable]u8 align(64) = undefined;

var db: DB = .{};
var result: DB.Result = .{};
var narrow_result: DB.Result = .{};
var result_bytes: [DB.Result.rowBytes(bound_rows) catch unreachable]u8 align(64) = undefined;
/// Fewer cells than one 1600-column row.
var small_bytes: [DB.Result.cellBytes(width - 1) catch unreachable]u8 align(64) = undefined;
/// Table rows and versions, and the query row references (6400 series rows).
var storage: [DB.backingBytes(16, 64, 65536) catch unreachable]u8 align(64) = undefined;
var workspace: [DB.queryWorkspaceBytes(work_rows) catch unreachable]u8 align(64) = undefined;
var assertions: usize = 0;
var text: [1 << 16]u8 = undefined;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.WideResultsContract;
}

/// Cell k of row i.
fn value(i: usize, k: usize) i64 {
    return @intCast(i * 10_000 + k);
}

fn run(q: []const u8) !void {
    db.execute(q, &result) catch |err| {
        std.debug.print("wide results: {s} failed: {s}\n", .{ q[0..@min(q.len, 120)], @errorName(err) });
        return err;
    };
}

fn txRun(tx: u16, q: []const u8) !void {
    db.statement(tx, q, &result, .{}) catch |err| {
        std.debug.print("wide results: {s} failed: {s}\n", .{ q, @errorName(err) });
        return err;
    };
}

fn createTable() ![]const u8 {
    var w: std.Io.Writer = .fixed(&text);
    try w.writeAll("CREATE TABLE w (");
    for (0..width) |k| try w.print("{s}c{d} BIGINT", .{ if (k == 0) "" else ",", k });
    try w.writeAll(")");
    return w.buffered();
}

fn insertRow(i: usize) ![]const u8 {
    var w: std.Io.Writer = .fixed(&text);
    try w.writeAll("INSERT INTO w VALUES (");
    for (0..width) |k| try w.print("{s}{d}", .{ if (k == 0) "" else ",", value(i, k) });
    try w.writeAll(")");
    return w.buffered();
}

/// Row `at` of `r` is table row `i`, all 1600 columns.
fn checkRow(r: *const DB.Result, at: usize, i: usize) !void {
    const cells = r.row(at);
    try check(cells.len == width);
    for (cells, 0..) |cell, k| {
        if (cell != .integer or cell.integer != value(i, k)) {
            std.debug.print("wide results: row {d} column {d} differs\n", .{ at, k });
            return error.WideResultsContract;
        }
    }
}

/// 1600 expressions over a two-column table: SELECT, GROUP BY, DISTINCT.
fn narrowSchema() !void {
    const r = &narrow_schema_result;
    try r.bindMemory(&narrow_schema_bytes, 1024);
    try check(r.rowCapacityFor(width) == 1024 * 8 / width);
    try narrow_db.execute("CREATE TABLE t (a BIGINT, b BIGINT)", r);
    try narrow_db.execute("INSERT INTO t VALUES (1, 2), (3, 4), (1, 2), (5, 6)", r);
    inline for (.{ "SELECT ", "SELECT DISTINCT " }, .{ " FROM t ORDER BY a", " FROM t ORDER BY 1" }, .{ 4, 3 }) |head, tail, count| {
        var w: std.Io.Writer = .fixed(&text);
        try w.writeAll(head);
        for (0..width) |k| try w.print("{s}a * {d} + b", .{ if (k == 0) "" else ",", k });
        try w.writeAll(tail);
        try narrow_db.execute(w.buffered(), r);
        try check(r.column_count == width and r.row_count == count);
        const first = r.row(0);
        for (first, 0..) |cell, k| try check(cell.integer == @as(i64, @intCast(k)) + 2);
        try check(r.row(count - 1)[width - 1].integer == 5 * (width - 1) + 6);
    }
    var w: std.Io.Writer = .fixed(&text);
    try w.writeAll("SELECT a");
    for (1..width) |k| try w.print(",count(b) + {d}", .{k});
    try w.writeAll(" FROM t GROUP BY a ORDER BY a");
    try narrow_db.execute(w.buffered(), r);
    try check(r.column_count == width and r.row_count == 3);
    try check(r.row(0)[0].integer == 1 and r.row(0)[1].integer == 3 and r.row(0)[width - 1].integer == 2 + width - 1);
    try check(r.row(2)[0].integer == 5 and r.row(2)[width - 1].integer == 1 + width - 1);
}

fn runOn(outcome: *?anyerror) void {
    body() catch |err| {
        outcome.* = err;
    };
}

fn body() !void {
    try narrowSchema();
    try db.bindMemory(&storage, 16, 64, 65536);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    try result.bindMemory(&result_bytes, bound_rows);
    try check(result.boundRows() == bound_rows);
    try check(result.rowCapacityFor(width) == bound_rows * result_width / width);
    try check(result.rowCapacityFor(1) == bound_rows * result_width);

    try run(try createTable());
    for (0..rows) |i| try run(try insertRow(i));

    // A 1600-column SELECT, exact, at its capacity (4 rows of 1600).
    try run("SELECT * FROM w WHERE c0 < 40000 ORDER BY c0");
    try check(result.column_count == width and result.row_count == 4 and result.row_width == width);
    for (0..4) |i| try checkRow(&result, i, i);
    try check(std.mem.eql(u8, result.column_names[width - 1].slice(), "c1599"));

    // Past the capacity: a clean RowCapacity, no partial rows published.
    if (db.execute("SELECT * FROM w ORDER BY c0", &result)) |_| return error.ExpectedWideCapacity else |err|
        try check(err == error.RowCapacity or err == error.WorkspaceCapacity);

    // The same bytes hold 6400 one-column rows.
    try run("SELECT g FROM generate_series(1, 6400) g");
    try check(result.column_count == 1 and result.row_count == 6400 and result.rowCapacity() == 6400);
    for (0..6400) |at| try check(result.row(at)[0].integer == @as(i64, @intCast(at + 1)));
    if (db.execute("SELECT g FROM generate_series(1, 6401) g", &result)) |_| return error.ExpectedNarrowCapacity else |err|
        try check(err == error.RowCapacity or err == error.WorkspaceCapacity);
    // 16 columns (the sizing width): exactly the bound 400 rows.
    try run("SELECT g,g,g,g,g,g,g,g,g,g,g,g,g,g,g,g FROM generate_series(1, 400) g");
    try check(result.row_count == 400 and result.row(399)[15].integer == 400);

    // A narrower result can live in its own small binding.
    try narrow_result.bindCells(&small_bytes, width - 1);
    try db.execute("SELECT c0, c1599 FROM w ORDER BY c0", &narrow_result);
    try check(narrow_result.row_count == rows and narrow_result.row(5)[1].integer == value(5, 1599));
    // A statement wider than the whole binding fails cleanly.
    if (db.execute("SELECT * FROM w WHERE c0 = 0", &narrow_result)) |_| return error.ExpectedBindingCapacity else |err|
        try check(err == error.RowCapacity or err == error.WorkspaceCapacity);
    try db.execute("SELECT c1 FROM w WHERE c0 = 0", &narrow_result);
    try check(narrow_result.row_count == 1 and narrow_result.row(0)[0].integer == 1);

    // A result stream reads all six wide rows in batches of at most 4.
    {
        const slot = try db.begin();
        var scan: DB.ResultScan = .{};
        const source = "SELECT * FROM w";
        try db.statementStreaming(slot, source, &result, &scan, .{});
        var seen: [rows]bool = @splat(false);
        var count: usize = 0;
        var batches: usize = 0;
        var done = scan.active == false;
        // Rows the statement itself returned (a stream may start with some).
        for (0..result.row_count) |at| {
            const i: usize = @intCast(@divTrunc(result.row(at)[0].integer, 10_000));
            try checkRow(&result, at, i);
            seen[i] = true;
            count += 1;
        }
        while (!done) {
            done = try db.nextResultScanFor(&scan, source, &result, 100);
            batches += 1;
            try check(result.row_count <= 4);
            for (0..result.row_count) |at| {
                const i: usize = @intCast(@divTrunc(result.row(at)[0].integer, 10_000));
                try check(i < rows and !seen[i]);
                try checkRow(&result, at, i);
                seen[i] = true;
                count += 1;
            }
        }
        try check(count == rows and batches >= 2);
        db.closeResultScan(&scan);
        db.publishCommit(slot);
    }

    // A cursor over the wide rows, fetched in steps the result holds.
    const tx = try db.begin();
    try txRun(tx, "DECLARE c CURSOR FOR SELECT * FROM w");
    try txRun(tx, "FETCH 3 FROM c");
    try check(result.row_count == 3 and result.column_count == width);
    for (0..3) |i| try checkRow(&result, i, i);
    // FETCH 5 with three rows left returns the three (they fit).
    try txRun(tx, "FETCH 5 FROM c");
    try check(result.row_count == 3);
    for (0..3) |i| try checkRow(&result, i, i + 3);
    try txRun(tx, "CLOSE c");
    db.publishCommit(tx);
    // Five 1600-column rows do not fit the result: a clean RowCapacity.
    const other = try db.begin();
    try txRun(other, "DECLARE d CURSOR FOR SELECT * FROM w");
    if (db.statement(other, "FETCH 5 FROM d", &result, .{})) |_| return error.ExpectedFetchCapacity else |err|
        try check(err == error.RowCapacity);
    db.abort(other);
}

pub fn main(init: std.process.Init) !void {
    var outcome: ?anyerror = null;
    const thread = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, runOn, .{&outcome});
    thread.join();
    if (outcome) |err| return err;
    var output: [512]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&output,
        "{{\"suite\":\"wide-results\",\"passed\":true,\"assertions\":{d},\"cell_bytes\":{d},\"result_header_bytes\":{d},\"bound_bytes\":{d},\"database_bytes\":{d}}}\n",
        .{ assertions, @sizeOf(DB.Cell), @sizeOf(DB.Result), result_bytes.len, @sizeOf(DB) }));
}
