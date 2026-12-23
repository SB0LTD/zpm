//! MIN/MAX through an ordered index (binder minmaxIndex, exec.sig
//! indexAggregates / pathAggregates) equals the full aggregate pass.
//!
//! Three tables hold the same rows (NULL keys and NULL values included):
//! `a` with ascending indexes on (g, v) and (v), `d` with (g, v DESC NULLS
//! FIRST), and `b` without indexes, which always folds every row. Every
//! WHERE shape (pinned leading keys, IS NULL keys, ranges on the column,
//! residual conditions, empty ranges, all-NULL ranges) and every
//! aggregate list runs on all three; `a` and `d` must return `b`'s cells.
//! The comparison repeats after statements that failed halfway (their
//! versions aborted) and after committed deletes and updates (dead
//! versions still in the indexes). It also proves the index path
//! ran: the qualifying shapes probe the index.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 4, .columns = 6, .rows_per_table = 1200, .work_rows = 4096, .result_rows = 64, .expr_nodes = 1024, .text_bytes = 64 });
var db: DB = .{};
var result: DB.Result = .{};
var assertions: usize = 0;
var probed: usize = 0;
var text: [4096]u8 = undefined;

fn check(ok: bool, what: []const u8) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("minmax-index assertion {d}: {s}\n", .{ assertions, what });
        return error.MinMaxIndexContract;
    }
}

fn exec(source: []const u8) !void {
    db.workspace.query.stream_stats = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("minmax-index execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

const shapes = [_][]const u8{
    "g = 3",                         "g = 3 AND v < 50",             "g = 3 AND v > 50",
    "g = 3 AND v >= 10 AND v <= 20", "g = 3 AND v BETWEEN 10 AND 20", "g = 3 AND v > 10 AND v < 11",
    "g IS NULL",                     "g IS NULL AND v < 40",         "g = 4 AND v IS NOT NULL",
    "v < 50",                        "v > 50",                       "v >= 100",
    "v > 1000",                      "g = 99",                       "g = 3 AND v > 1000",
    "g = 3 AND k % 2 = 0",           "g = 3 AND t LIKE '1%'",        "v < 50 AND k > 250",
    "k < 0",                         "k > 600",                      "g = 3 AND v = 40",
    "v = 40",                        "g = 5 AND v < 0",              "g = 6 AND (k % 3 = 1 OR v > 90)",
    "3 = g AND 50 > v",              "g = 2 AND v IS NULL",          "g IN (1, 2)",
    "g = 0 AND k % 13 = 0",          "g = 1 AND v <= 0",             "g = 1 AND v >= 100",
};

const lists = [_][]const u8{ "min(v)", "max(v)", "min(v), max(v)", "max(v), min(v), max(v)", "min(v), count(*)" };

const width = 3;
var expected: [width][64]u8 = undefined;
var expected_len: [width]usize = undefined;
var expected_null: [width]bool = undefined;

fn remember() !void {
    try check(result.row_count == 1, "one row");
    for (0..result.column_count) |c| {
        const cell = &result.row(0)[c];
        expected_null[c] = cell.* == .null_value;
        var buffer: [DB.Io.format_bytes]u8 = undefined;
        const formatted = if (expected_null[c]) "" else try DB.Io.format(cell, false, &db.session, &buffer);
        @memcpy(expected[c][0..formatted.len], formatted);
        expected_len[c] = formatted.len;
    }
}

fn matches(columns: usize) !bool {
    if (result.row_count != 1 or result.column_count != columns) return false;
    for (0..columns) |c| {
        const cell = &result.row(0)[c];
        if ((cell.* == .null_value) != expected_null[c]) return false;
        if (expected_null[c]) continue;
        var buffer: [DB.Io.format_bytes]u8 = undefined;
        const formatted = try DB.Io.format(cell, false, &db.session, &buffer);
        if (!std.mem.eql(u8, formatted, expected[c][0..expected_len[c]])) return false;
    }
    return true;
}

fn compare(round: []const u8) !void {
    for (shapes) |shape| for (lists) |list| {
        try exec(try std.fmt.bufPrint(&text, "SELECT {s} FROM b WHERE {s}", .{ list, shape }));
        const columns = result.column_count;
        try check(columns <= width, "width");
        try remember();
        for ([_][]const u8{ "a", "d" }) |table| {
            const query = try std.fmt.bufPrint(&text, "SELECT {s} FROM {s} WHERE {s}", .{ list, table, shape });
            try exec(query);
            if (db.workspace.query.stream_stats.index_probes != 0) probed += 1;
            const ok = try matches(columns);
            if (!ok) std.debug.print("minmax-index {s}: {s}\n", .{ round, query });
            try check(ok, "index path equals the full pass");
        }
    };
}

fn load(table: []const u8) !void {
    try exec(try std.fmt.bufPrint(&text, "CREATE TABLE {s}(k INT, g INT, v INT, t TEXT)", .{table}));
    var low: usize = 1;
    while (low <= 700) : (low += 50) {
        var at: usize = 0;
        at += (try std.fmt.bufPrint(text[at..], "INSERT INTO {s} VALUES ", .{table})).len;
        for (low..low + 50) |i| {
            const g: ?usize = if (i % 29 == 0) null else i % 7;
            const v: ?usize = if (i % 13 == 0) null else (i * 37) % 101;
            if (i != low) at += (try std.fmt.bufPrint(text[at..], ",", .{})).len;
            at += (try std.fmt.bufPrint(text[at..], "({d},", .{i})).len;
            at += (if (g) |x| try std.fmt.bufPrint(text[at..], "{d},", .{x}) else try std.fmt.bufPrint(text[at..], "NULL,", .{})).len;
            at += (if (v) |x| try std.fmt.bufPrint(text[at..], "{d},'{d}')", .{ x, x }) else try std.fmt.bufPrint(text[at..], "NULL,NULL)", .{})).len;
        }
        try exec(text[0..at]);
    }
}

fn everywhere(comptime fmt: []const u8) !void {
    for ([_][]const u8{ "a", "b", "d" }) |table| try exec(try std.fmt.bufPrint(&text, fmt, .{table}));
}

pub fn main() !void {
    try load("a");
    try load("b");
    try load("d");
    try exec("CREATE INDEX a_gv ON a(g, v)");
    try exec("CREATE INDEX a_v ON a(v)");
    try exec("CREATE INDEX d_gv ON d(g, v DESC NULLS FIRST)");
    try compare("loaded");
    const after_load = probed;
    // About 180 of the 300 indexed runs qualify (pinned g on both tables,
    // ranges on v through a_v); the rest fold every row.
    if (after_load < 150) std.debug.print("minmax-index: {d} index paths\n", .{after_load});
    try check(after_load >= 150, "the index path ran");
    // Statements that fail halfway: their versions are aborted, invisible.
    for ([_][]const u8{ "a", "b", "d" }) |table| {
        db.execute(try std.fmt.bufPrint(&text, "UPDATE {s} SET v = v + 1000, g = NULL WHERE k % 3 = 1 AND 1 / (k - 652) > -100", .{table}), &result) catch |err| {
            try check(err == error.DivisionByZero, "the update fails");
            continue;
        };
        try check(false, "the update fails");
    }
    try compare("aborted");
    // Committed changes: dead versions in the index.
    try everywhere("DELETE FROM {s} WHERE k % 4 = 1");
    try everywhere("UPDATE {s} SET v = NULL WHERE k % 9 = 0");
    try everywhere("UPDATE {s} SET v = v - 200 WHERE k % 11 = 3");
    try compare("committed");
    // Everything in a range gone: NULL.
    try everywhere("DELETE FROM {s} WHERE g = 3");
    try compare("emptied");
    std.debug.print("{{\"suite\":\"sql-minmax-index\",\"pass\":true,\"assertions\":{d},\"index_paths\":{d}}}\n", .{ assertions, probed });
}
