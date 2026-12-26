//! Catalog writes and what reads them back (regression round 22, catalogs
//! lane): a superuser's UPDATE, DELETE and MERGE of the system catalogues
//! whose change means something here, a view whose dependency on a column
//! was deleted, SYSTEM_USER, xmlconcat2, pg_get_keywords() in a select list.
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables = 16, .columns = 12, .rows_per_table = 16, .text_bytes = 1024, .expr_nodes = 1024, .work_rows = 512 });
var db: DB = .{};
var result: DB.Result = .{};
var wide_result: WideDB.Result = .{};
var assertions: usize = 0;
var failures: usize = 0;

fn check(ok: bool) bool {
    assertions += 1;
    if (!ok) failures += 1;
    return ok;
}

fn resultOf(d: anytype) *@TypeOf(d.*).Result {
    return if (@TypeOf(d.*) == DB) &result else &wide_result;
}

fn run(d: anytype, statements: []const []const u8) void {
    for (statements) |source| {
        d.execute(source, resultOf(d)) catch |err| {
            _ = check(false);
            std.debug.print("FAIL {s}\n  {s} {s}\n", .{ source, @errorName(err), if (d.messages.describes(err)) d.messages.text(.message) else "" });
            continue;
        };
        _ = check(true);
    }
}

/// Rows formatted as `a|b|...`, one string per row.
fn rows(d: anytype, source: []const u8, expected: []const []const u8) void {
    d.execute(source, resultOf(d)) catch |err| {
        _ = check(false);
        std.debug.print("FAIL {s}\n  {s} {s}\n", .{ source, @errorName(err), if (d.messages.describes(err)) d.messages.text(.message) else "" });
        return;
    };
    const answer = resultOf(d);
    if (!check(answer.row_count == expected.len)) std.debug.print("FAIL {s}\n  {d} rows, want {d}\n", .{ source, answer.row_count, expected.len });
    for (0..answer.row_count) |i| {
        var line: [4096]u8 = undefined;
        var used: usize = 0;
        for (answer.row(i)[0..answer.column_count], 0..) |*cell, column| {
            if (column != 0) {
                line[used] = '|';
                used += 1;
            }
            const Io = @TypeOf(d.*).Io;
            var buffer: [Io.format_bytes]u8 = undefined;
            const text = if (cell.* == .null_value) "NULL" else Io.format(cell, false, &d.session, &buffer) catch "?";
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
fn refuses(d: anytype, source: []const u8, wanted: anyerror, message: []const u8, detail: []const u8) void {
    if (d.execute(source, resultOf(d))) |_| {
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

const WideDB = sql.Database(.{ .tables = 12, .columns = 40, .rows_per_table = 16, .text_bytes = 512, .expr_nodes = 1024, .work_rows = 512 });
var wide_db: WideDB = .{};

/// merge.sql: the sizes of a system catalog, by MERGE and through a view.
fn relationSizes() void {
    const d = &wide_db;
    const read = "SELECT reltuples, relpages FROM pg_class WHERE oid = 'pg_depend'::regclass";
    rows(d, "MERGE INTO pg_class c USING (SELECT 'pg_depend'::regclass AS oid) AS j ON j.oid = c.oid WHEN MATCHED THEN UPDATE SET reltuples = reltuples + 1 RETURNING j.oid::regclass::text, c.reltuples", &.{"pg_depend|0"});
    rows(d, read, &.{"0|0"});
    run(d, &.{"CREATE VIEW classv AS SELECT * FROM pg_class"});
    rows(d, "MERGE INTO classv c USING pg_namespace n ON n.oid = c.relnamespace WHEN MATCHED AND c.oid = 'pg_depend'::regclass THEN UPDATE SET reltuples = reltuples - 1 RETURNING c.oid", &.{"2608"});
    rows(d, read, &.{"-1|0"});
    rows(d, "UPDATE classv SET reltuples = 7, relpages = 3 WHERE relname = 'pg_depend' RETURNING relname::text, reltuples + 1, relpages", &.{"pg_depend|8|3"});
    rows(d, read, &.{"7|3"});
    // A second matching source row is an error for MERGE, not for UPDATE.
    refuses(d, "MERGE INTO pg_class c USING (VALUES (1), (2)) v(n) ON c.relname = 'pg_depend' WHEN MATCHED THEN UPDATE SET reltuples = v.n", error.CardinalityViolation, "MERGE command cannot affect row a second time", "");
    rows(d, "UPDATE pg_class SET reltuples = v.n FROM (VALUES (5), (6)) v(n) WHERE relname = 'pg_depend' RETURNING n", &.{"5"});
    rows(d, read, &.{"5|3"});
    // Undone with its transaction.
    const slot = d.begin() catch unreachable;
    d.statement(slot, "UPDATE pg_class SET reltuples = 9 WHERE relname = 'pg_depend'", &wide_result, .{}) catch {
        _ = check(false);
    };
    d.abort(slot);
    rows(d, read, &.{"5|3"});
    // Everything that defines a relation stays refused, by any form.
    refuses(d, "MERGE INTO pg_class c USING (VALUES (1)) v(n) ON c.relname = 'pg_depend' WHEN MATCHED THEN UPDATE SET relname = 'x'", error.InsufficientPrivilege, "permission denied for table pg_class", "");
    refuses(d, "MERGE INTO pg_class c USING (VALUES (1)) v(n) ON c.relname = 'pg_depend' WHEN MATCHED THEN DELETE", error.InsufficientPrivilege, "permission denied for table pg_class", "");
    refuses(d, "DELETE FROM pg_attribute", error.InsufficientPrivilege, "permission denied for table pg_attribute", "");
    // attoptions = NULL where there are none.
    run(d, &.{ "CREATE TYPE pair AS (a int, b int)", "UPDATE pg_catalog.pg_attribute SET attoptions = NULL WHERE attrelid = 'pair'::regclass" });
    run(d, &.{ "CREATE ROLE plain", "SET ROLE plain" });
    refuses(d, "MERGE INTO pg_class c USING (VALUES (1)) v(n) ON c.relname = 'pg_depend' WHEN MATCHED THEN UPDATE SET reltuples = 1", error.InsufficientPrivilege, "permission denied for table pg_class", "");
    run(d, &.{"RESET ROLE"});
}

pub fn main() !void {
    syntaxForms();
    relationSizes();
    if (failures != 0) {
        std.debug.print("SQL-CATALOG-WRITES: {d} of {d} assertions failed\n", .{ failures, assertions });
        return error.CatalogWritesContractFailed;
    }
    std.debug.print("SQL-CATALOG-WRITES: {d} assertions passed\n", .{assertions});
}
