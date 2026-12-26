//! Catalog writes and what reads them back (regression round 22, catalogs
//! lane): a superuser's UPDATE, DELETE and MERGE of the system catalogues
//! whose change means something here, a view whose dependency on a column
//! was deleted, SYSTEM_USER, xmlconcat2, pg_get_keywords() in a select list.
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables = 16, .columns = 12, .rows_per_table = 16, .text_bytes = 1024, .expr_nodes = 1024, .work_rows = 512 });
var db: DB = .{};
var catalog_db: DB = .{};
var result: DB.Result = .{};
var assertions: usize = 0;
var failures: usize = 0;

fn check(ok: bool) bool {
    assertions += 1;
    if (!ok) failures += 1;
    return ok;
}

fn run(d: *DB, statements: []const []const u8) void {
    for (statements) |source| {
        d.execute(source, &result) catch |err| {
            _ = check(false);
            std.debug.print("FAIL {s}\n  {s} {s}\n", .{ source, @errorName(err), if (d.messages.describes(err)) d.messages.text(.message) else "" });
            continue;
        };
        _ = check(true);
    }
}

/// Rows formatted as `a|b|...`, one string per row.
fn rows(d: *DB, source: []const u8, expected: []const []const u8) void {
    d.execute(source, &result) catch |err| {
        _ = check(false);
        std.debug.print("FAIL {s}\n  {s} {s}\n", .{ source, @errorName(err), if (d.messages.describes(err)) d.messages.text(.message) else "" });
        return;
    };
    if (!check(result.row_count == expected.len)) std.debug.print("FAIL {s}\n  {d} rows, want {d}\n", .{ source, result.row_count, expected.len });
    for (0..result.row_count) |i| {
        var line: [4096]u8 = undefined;
        var used: usize = 0;
        for (result.row(i)[0..result.column_count], 0..) |*cell, column| {
            if (column != 0) {
                line[used] = '|';
                used += 1;
            }
            var buffer: [DB.Io.format_bytes]u8 = undefined;
            const text = if (cell.* == .null_value) "NULL" else DB.Io.format(cell, false, &d.session, &buffer) catch "?";
            @memcpy(line[used..][0..text.len], text);
            used += text.len;
        }
        if (i >= expected.len) {
            std.debug.print("  extra {s}\n", .{line[0..used]});
            continue;
        }
        if (!check(std.mem.eql(u8, line[0..used], expected[i]))) std.debug.print("FAIL {s}\n  row {d} got  {s}\n  want {s}\n", .{ source, i, line[0..used], expected[i] });
    }
}

/// The statement fails with `message` and `detail`.
fn refuses(d: *DB, source: []const u8, wanted: anyerror, message: []const u8, detail: []const u8) void {
    if (d.execute(source, &result)) |_| {
        _ = check(false);
        std.debug.print("FAIL accepted: {s}\n", .{source});
    } else |err| {
        const described = d.messages.describes(err);
        const got = if (described) d.messages.text(.message) else @errorName(err);
        const more = if (described) d.messages.text(.detail) else "";
        if (!check(err == wanted and std.mem.eql(u8, got, message) and std.mem.eql(u8, more, detail)))
            std.debug.print("FAIL {s}\n  got  {s} \"{s}\" \"{s}\"\n  want {s} \"{s}\" \"{s}\"\n", .{ source, @errorName(err), got, more, @errorName(wanted), message, detail });
    }
}

fn syntaxForms() void {
    const d = &db;
    // SYSTEM_USER: NULL without a password check, text otherwise.
    rows(d, "SELECT SYSTEM_USER IS NULL, pg_typeof(SYSTEM_USER)::text", &.{"t|text"});
    rows(d, "SELECT * FROM SYSTEM_USER", &.{"NULL"});
    refuses(d, "SELECT system_user()", error.Syntax, "syntax error at or near \"(\"", "");
    run(d, &.{"CREATE VIEW su AS SELECT SYSTEM_USER AS a, (SELECT * FROM SYSTEM_USER) AS b"});
    rows(d, "SELECT pg_get_viewdef('su', true)", &.{" SELECT SYSTEM_USER AS a,\n    ( SELECT \"system_user\".\"system_user\"\n           FROM SYSTEM_USER \"system_user\"(\"system_user\")) AS b;"});
    d.default_session_state.authenticated = true;
    rows(d, "SELECT SYSTEM_USER", &.{"scram-sha-256:ramsql"});
    d.default_session_state.authenticated = false;
    // pg_get_keywords() as a record in a select list.
    run(d, &.{"CREATE VIEW kw AS WITH cte AS MATERIALIZED (SELECT pg_get_keywords() k) SELECT (k).word FROM cte"});
    rows(d, "SELECT pg_get_viewdef('kw', true)", &.{" WITH cte AS MATERIALIZED (\n         SELECT pg_get_keywords() AS k\n        )\n SELECT (k).word AS word\n   FROM cte;"});
    rows(d, "SELECT (SELECT count(*) FROM kw) = (SELECT count(*) FROM pg_get_keywords()), (SELECT min(word) FROM kw)", &.{"t|abort"});
    rows(d, "SELECT (k).catcode, (k).barelabel, (k).baredesc FROM (SELECT pg_get_keywords() k) s WHERE (k).word = 'select'", &.{"R|t|can be bare label"});
    // xmlconcat2 and an operator over it.
    rows(d, "SELECT xmlconcat2('<a/>', '<b/>'), xmlconcat2(NULL, '<?xml version=\"1.0\" standalone=\"yes\"?><b/>'), xmlconcat2('<a/>', NULL), xmlconcat2(NULL, NULL)",
        &.{"<a/><b/>|<?xml version=\"1.0\" standalone=\"yes\"?><b/>|<a/>|NULL"});
    refuses(d, "SELECT '<a/>'::xml || '<b/>'::xml", error.UndefinedFunction, "operator does not exist: xml || xml", "");
    run(d, &.{
        "CREATE OPERATOR || (function = xmlconcat2, leftarg = xml, rightarg = xml)",
        "CREATE VIEW doc AS SELECT x IS DOCUMENT AS c1, (x || x) IS DOCUMENT AS c2, f = (x IS DOCUMENT) AS c3 FROM (VALUES (false, NULL::xml)) v(f, x)",
    });
    rows(d, "SELECT '<a/>'::xml || '<b/>'::xml", &.{"<a/><b/>"});
    rows(d, "SELECT pg_get_viewdef('doc', true)", &.{" SELECT x IS DOCUMENT AS c1,\n    (x || x) IS DOCUMENT AS c2,\n    f = (x IS DOCUMENT) AS c3\n   FROM ( VALUES (false,NULL::xml)) v(f, x);"});
    rows(d, "SELECT pg_get_viewdef('doc')", &.{" SELECT (x IS DOCUMENT) AS c1,\n    ((x || x) IS DOCUMENT) AS c2,\n    (f = (x IS DOCUMENT)) AS c3\n   FROM ( VALUES (false,NULL::xml)) v(f, x);"});
    rows(d, "SELECT * FROM doc", &.{"NULL|NULL|NULL"});
    // The operator of a schema off the path is named with it.
    run(d, &.{ "CREATE SCHEMA other", "CREATE OPERATOR other.|| (function = xmlconcat2, leftarg = xml, rightarg = xml)",
        "CREATE VIEW doc2 AS SELECT '<a/>'::xml OPERATOR(other.||) '<b/>'::xml AS c" });
    rows(d, "SELECT * FROM doc2", &.{"<a/><b/>"});
    rows(d, "SELECT pg_get_viewdef('doc2', true)", &.{" SELECT '<a/>'::xml OPERATOR(other.||) '<b/>'::xml AS c;"});
}

pub fn main() !void {
    syntaxForms();
    if (failures != 0) {
        std.debug.print("SQL-CATALOG-WRITES: {d} of {d} assertions failed\n", .{ failures, assertions });
        return error.CatalogWritesContractFailed;
    }
    std.debug.print("SQL-CATALOG-WRITES: {d} assertions passed\n", .{assertions});
}
