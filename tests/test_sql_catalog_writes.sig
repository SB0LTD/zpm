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

/// The open transaction block of wide_db (BEGIN ... ROLLBACK).
var open: ?u16 = null;

fn execute(d: anytype, source: []const u8) !void {
    if (std.mem.eql(u8, source, "BEGIN")) {
        open = try d.begin();
        return;
    }
    const slot = open orelse return d.execute(source, resultOf(d));
    if (std.mem.eql(u8, source, "ROLLBACK")) {
        d.abort(slot);
        open = null;
        return;
    }
    return d.statement(slot, source, resultOf(d), .{});
}

fn run(d: anytype, statements: []const []const u8) void {
    for (statements) |source| {
        execute(d, source) catch |err| {
            _ = check(false);
            std.debug.print("FAIL {s}\n  {s} {s}\n", .{ source, @errorName(err), if (d.messages.describes(err)) d.messages.text(.message) else "" });
            continue;
        };
        _ = check(true);
    }
}

/// Rows formatted as `a|b|...`, one string per row.
fn rows(d: anytype, source: []const u8, expected: []const []const u8) void {
    execute(d, source) catch |err| {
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
    if (execute(d, source)) |_| {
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

const WideDB = sql.Database(.{ .tables = 12, .columns = 40, .rows_per_table = 16, .tx_writes = 1024, .text_bytes = 512, .expr_nodes = 1024, .work_rows = 512 });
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

const dependency_rows = "SELECT refobjid::regclass::text, refobjsubid FROM pg_depend WHERE classid = 'pg_rewrite'::regclass AND deptype = 'n' AND objid = (SELECT oid FROM pg_rewrite WHERE ev_class = '";

/// create_view.sql and rangefuncs.sql: a view's dependency on a column,
/// and the view after the column went without it.
fn lostColumns() void {
    const d = &wide_db;
    run(d, &.{
        "CREATE TABLE tt14t (f1 text, f3 text, f4 text)",
        "INSERT INTO tt14t VALUES ('foo', 'baz', '42')",
        "CREATE FUNCTION tt14f() RETURNS SETOF tt14t LANGUAGE plpgsql AS $$ DECLARE rec1 record; BEGIN FOR rec1 IN SELECT * FROM tt14t LOOP RETURN NEXT rec1; END LOOP; END $$",
        "CREATE VIEW tt14v AS SELECT t.* FROM tt14f() t",
        "CREATE VIEW direct AS SELECT a.f1, b.f3 AS other FROM tt14t a JOIN tt14t b USING (f1)",
        "CREATE VIEW whole AS SELECT count(*) AS n FROM tt14t",
    });
    // One row per column read; the whole relation where none is.
    rows(d, dependency_rows ++ "tt14v'::regclass) ORDER BY 2", &.{ "tt14t|1", "tt14t|2", "tt14t|3" });
    rows(d, dependency_rows ++ "direct'::regclass) ORDER BY 2", &.{ "tt14t|1", "tt14t|2" });
    rows(d, dependency_rows ++ "whole'::regclass) ORDER BY 2", &.{"tt14t|0"});
    refuses(d, "ALTER TABLE tt14t DROP COLUMN f3", error.DependentObjects, "cannot drop column f3 of table tt14t because other objects depend on it", "view tt14v depends on column f3 of table tt14t");
    // The other rows stay.
    refuses(d, "DELETE FROM pg_depend WHERE objid = 'tt14v'::regclass", error.InsufficientPrivilege, "permission denied for table pg_depend", "Only a view's dependency on a column can be deleted.");
    refuses(d, "DELETE FROM pg_depend WHERE refobjid = 'tt14t'::regclass", error.InsufficientPrivilege, "permission denied for table pg_depend", "Only a view's dependency on a column can be deleted.");
    run(d, &.{"DROP VIEW direct"});

    const forget = "DELETE FROM pg_depend WHERE objid = (SELECT oid FROM pg_rewrite WHERE ev_class = 'tt14v'::regclass AND rulename = '_RETURN') AND refobjsubid = ";
    const described = " RETURNING pg_describe_object(classid, objid, objsubid) AS obj, pg_describe_object(refclassid, refobjid, refobjsubid) AS ref, deptype";
    run(d, &.{"BEGIN"});
    rows(d, forget ++ "2" ++ described, &.{"rule _RETURN on view tt14v|column f3 of table tt14t|n"});
    rows(d, forget ++ "2" ++ described, &.{});
    run(d, &.{"ALTER TABLE tt14t DROP COLUMN f3"});
    rows(d, "SELECT pg_get_viewdef('tt14v', true)", &.{" SELECT f1,\n    \"?dropped?column?\" AS f3,\n    f4\n   FROM tt14f() t(f1, f4);"});
    rows(d, "SELECT f1, f4 FROM tt14v", &.{"foo|42"});
    run(d, &.{"EXPLAIN (COSTS off) SELECT * FROM tt14v"});
    // Whatever reads the column fails, whatever does not works.
    rows(d, "SELECT f1 FROM tt14v WHERE f4 = '42' ORDER BY f1 LIMIT (SELECT 1)", &.{"foo"});
    rows(d, "SELECT count(*) FROM tt14v", &.{"1"});
    rows(d, "SELECT a.f1, b.f4 FROM tt14v a JOIN tt14v b ON a.f1 = b.f1", &.{"foo|42"});
    for ([_][]const u8{ "SELECT v FROM tt14v v", "SELECT row_to_json(v) FROM tt14v v", "SELECT f1 FROM tt14v WHERE f3 IS NULL", "SELECT f1 FROM tt14v ORDER BY f3", "SELECT DISTINCT f3 FROM tt14v",
        "SELECT a.f1 FROM tt14v a JOIN tt14v b ON a.f3 = b.f3", "SELECT count(f3) FROM tt14v", "SELECT x FROM tt14v v, LATERAL (SELECT v.f3 AS x) s", "SELECT f3 FROM tt14v UNION SELECT 'a'",
        "SELECT (SELECT v.f3) FROM tt14v v", "SELECT (SELECT (SELECT v.f3)) FROM tt14v v", "SELECT (SELECT max(y) FROM (SELECT v.f3 AS y) q) FROM tt14v v", "WITH c AS (SELECT * FROM tt14v) SELECT (SELECT f3 FROM c) FROM tt14t", "SELECT x FROM tt14v v, LATERAL unnest(ARRAY[v.f3]) x", "SELECT count(v) FROM tt14v v", "SELECT f1 FROM tt14v NATURAL JOIN (SELECT 'foo' AS f1, 'q' AS f3) s" }) |source|
        refuses(d, source, error.ColumnNotFound, "attribute 2 of type record has been dropped", "");
    run(d, &.{ "ALTER TABLE tt14t ADD COLUMN f5 int" });
    rows(d, "SELECT f1, f4 FROM tt14v", &.{"foo|42"});
    refuses(d, "SELECT * FROM tt14v", error.ColumnNotFound, "attribute 2 of type record has been dropped", "");
    run(d, &.{"ROLLBACK"});
    rows(d, "SELECT * FROM tt14v", &.{"foo|baz|42"});
    rows(d, dependency_rows ++ "tt14v'::regclass) ORDER BY 2", &.{ "tt14t|1", "tt14t|2", "tt14t|3" });

    run(d, &.{ "BEGIN", forget ++ "3", "ALTER TABLE tt14t ALTER COLUMN f4 TYPE integer USING f4::integer" });
    rows(d, "SELECT pg_get_viewdef('tt14v', true)", &.{" SELECT f1,\n    f3,\n    f4\n   FROM tt14f() t(f1, f3, f4);"});
    rows(d, "SELECT f1, f3 FROM tt14v", &.{"foo|baz"});
    refuses(d, "SELECT * FROM tt14v", error.TypeMismatch, "attribute 3 of type record has wrong type", "Table has type integer, but query expects text.");
    run(d, &.{"ROLLBACK"});

    // Two functions, WITH ORDINALITY, in a temporary view.
    run(d, &.{
        "CREATE TABLE users (userid text, seq int, email text, moredrop int, enabled bool)",
        "INSERT INTO users VALUES ('id', 1, 'email', 11, true), ('id2', 2, 'email2', 12, true)",
        "CREATE FUNCTION get_users() RETURNS SETOF users AS 'SELECT * FROM users ORDER BY userid' LANGUAGE sql STABLE",
        "CREATE TEMP VIEW usersview AS SELECT * FROM ROWS FROM(get_users(), generate_series(10, 11)) WITH ORDINALITY",
        "BEGIN",
        "DELETE FROM pg_depend WHERE objid = (SELECT oid FROM pg_rewrite WHERE ev_class = 'usersview'::regclass) AND refobjsubid = 4",
        "ALTER TABLE users DROP COLUMN moredrop",
    });
    rows(d, "SELECT userid, enabled, generate_series, ordinality FROM usersview", &.{ "id|t|10|1", "id2|t|11|2" });
    refuses(d, "SELECT * FROM usersview", error.ColumnNotFound, "attribute 4 of type record has been dropped", "");
    run(d, &.{
        "ROLLBACK",
        "BEGIN",
        "DELETE FROM pg_depend WHERE objid = (SELECT oid FROM pg_rewrite WHERE ev_class = 'usersview'::regclass) AND refobjsubid = 2",
        "ALTER TABLE users ALTER COLUMN seq TYPE numeric",
    });
    refuses(d, "SELECT * FROM usersview", error.TypeMismatch, "attribute 2 of type record has wrong type", "Table has type numeric, but query expects integer.");
    run(d, &.{"ROLLBACK"});
    rows(d, "SELECT * FROM usersview", &.{ "id|1|email|11|t|10|1", "id2|2|email2|12|t|11|2" });
    // CREATE OR REPLACE VIEW depends on its columns again.
    run(d, &.{ forget ++ "2", "CREATE OR REPLACE VIEW tt14v AS SELECT t.* FROM tt14f() t" });
    refuses(d, "ALTER TABLE tt14t DROP COLUMN f3", error.DependentObjects, "cannot drop column f3 of table tt14t because other objects depend on it", "view tt14v depends on column f3 of table tt14t");
}

/// rowsecurity.sql: a policy over the row's ctid.
fn rowPlacePolicies() void {
    const d = &wide_db;
    run(d, &.{
        "CREATE ROLE rls_bob",
        "CREATE TABLE current_check_2 (a int, b text)",
        "GRANT ALL ON current_check_2 TO rls_bob",
        "INSERT INTO current_check_2 VALUES (1, 'Apple')",
        "ALTER TABLE current_check_2 ENABLE ROW LEVEL SECURITY",
        "ALTER TABLE current_check_2 FORCE ROW LEVEL SECURITY",
        "CREATE POLICY p1 ON current_check_2 AS PERMISSIVE USING (ctid IN ('(0,1)', '(0,2)', '(4294967295,0)'))",
        "SET ROLE rls_bob",
    });
    rows(d, "SELECT ctid::text, * FROM current_check_2", &.{"(0,1)|1|Apple"});
    run(d, &.{
        "BEGIN",
        "DECLARE current_check_cursor CURSOR FOR SELECT * FROM current_check_2",
        "FETCH FROM current_check_cursor",
        "UPDATE current_check_2 SET b = 'Manzana' WHERE CURRENT OF current_check_cursor",
    });
    rows(d, "SELECT ctid::text, * FROM current_check_2", &.{"(0,2)|1|Manzana"});
    run(d, &.{"EXPLAIN (COSTS OFF) UPDATE current_check_2 SET b = 'x' WHERE CURRENT OF current_check_cursor"});
    run(d, &.{ "ROLLBACK", "INSERT INTO current_check_2 VALUES (2, 'Pear')" });
    // A new row has no place yet.
    run(d, &.{ "RESET ROLE", "ALTER POLICY p1 ON current_check_2 USING (current_check_2.ctid = '(0,1)')", "SET ROLE rls_bob" });
    rows(d, "SELECT ctid::text FROM current_check_2", &.{"(0,1)"});
    refuses(d, "UPDATE current_check_2 SET b = 'x'", error.InsufficientPrivilege, "new row violates row-level security policy for table \"current_check_2\"", "");
    run(d, &.{"RESET ROLE"});
    // An UPDATE's or DELETE's own reading of its rows' places.
    run(d, &.{ "CREATE TABLE placed (a int, b text)", "INSERT INTO placed VALUES (1, 'x'), (2, 'y'), (3, 'z')" });
    rows(d, "UPDATE placed SET b = ctid::text WHERE ctid = '(0,2)' RETURNING a, b, ctid::text", &.{"2|(0,2)|(0,4)"});
    rows(d, "DELETE FROM placed p WHERE p.ctid IN ('(0,1)', '(0,2)') RETURNING a", &.{"1"});
    rows(d, "UPDATE placed SET b = 'm' WHERE ctid = (SELECT q.ctid FROM placed q WHERE q.ctid = placed.ctid) AND a = 3 RETURNING a, b", &.{"3|m"});
    rows(d, "SELECT a, b FROM placed ORDER BY a", &.{ "2|(0,2)", "3|m" });
}

/// EXECUTE on the integer types' cast functions (privileges.sql).
fn castPrivileges() void {
    const d = &wide_db;
    run(d, &.{ "CREATE ROLE cast_user", "CREATE TABLE cast_from (a int4, b int4[])", "INSERT INTO cast_from VALUES (3, '{4}')", "GRANT SELECT ON cast_from TO cast_user" });
    rows(d, "SELECT has_function_privilege('cast_user', 'int8(integer)', 'EXECUTE')", &.{"t"});
    run(d, &.{ "BEGIN", "REVOKE ALL ON FUNCTION int8(integer) FROM PUBLIC" });
    rows(d, "SELECT ('{1}'::int4[]::int8[])::text", &.{"{1}"});
    rows(d, "SELECT has_function_privilege('cast_user', 'int8(integer)', 'EXECUTE'), has_function_privilege('cast_user', 'int8(smallint)', 'EXECUTE')", &.{"f|t"});
    run(d, &.{"SET ROLE cast_user"});
    rows(d, "SELECT ('{1}'::int2[]::int8[])::text, a::int2 FROM cast_from", &.{"{1}|3"});
    refuses(d, "SELECT '{1}'::int4[]::int8[]", error.InsufficientPrivilege, "permission denied for function int8", "");
    run(d, &.{"ROLLBACK"});
    run(d, &.{"SET ROLE cast_user"});
    rows(d, "SELECT b::int8[]::text, a::int8 FROM cast_from", &.{"{4}|3"});
    run(d, &.{ "RESET ROLE", "REVOKE EXECUTE ON FUNCTION pg_catalog.int8(integer) FROM PUBLIC", "SET ROLE cast_user" });
    refuses(d, "SELECT a::int8 FROM cast_from", error.InsufficientPrivilege, "permission denied for function int8", "");
    refuses(d, "SELECT int8(a) FROM cast_from", error.InsufficientPrivilege, "permission denied for function int8", "");
    run(d, &.{ "RESET ROLE", "GRANT EXECUTE ON FUNCTION int8(integer) TO cast_user", "SET ROLE cast_user" });
    rows(d, "SELECT a::int8 FROM cast_from", &.{"3"});
    refuses(d, "REVOKE EXECUTE ON FUNCTION no_such(integer) FROM PUBLIC", error.UndefinedFunction, "function no_such(integer) does not exist", "");
    run(d, &.{"RESET ROLE"});
}

/// A unique index whose WHERE reads no column (matview.c's
/// is_usable_unique_index after eval_const_expressions).
fn constantPredicates() void {
    const d = &wide_db;
    run(d, &.{
        "CREATE FUNCTION two_or_one(int) RETURNS int IMMUTABLE LANGUAGE plpgsql AS $$ BEGIN PERFORM 1/($1-1); RETURN 1; EXCEPTION WHEN OTHERS THEN RETURN 2; END $$",
        "CREATE MATERIALIZED VIEW index_mv AS SELECT 1 AS c",
        "CREATE UNIQUE INDEX index_mv_c ON index_mv (c) WHERE two_or_one(1) > 0",
        "REFRESH MATERIALIZED VIEW CONCURRENTLY index_mv",
        "REFRESH MATERIALIZED VIEW index_mv",
        "CREATE TABLE only_one (c int, d int)",
        "CREATE UNIQUE INDEX only_one_c ON only_one (c) WHERE two_or_one(1) = 2",
        "INSERT INTO only_one VALUES (1, 1)",
        "ALTER TABLE only_one ADD COLUMN e int",
    });
    refuses(d, "INSERT INTO only_one VALUES (1, 2)", error.PrimaryKeyViolation, "duplicate key value violates unique constraint \"only_one_c\"", "Key (c)=(1) already exists.");
    refuses(d, "CREATE UNIQUE INDEX ON only_one (d) WHERE two_or_one(d) = 2", error.UnsupportedStatement, "UnsupportedStatement", "");
    run(d, &.{ "DROP TABLE only_one", "DROP MATERIALIZED VIEW index_mv", "DROP TABLE placed" });
    run(d, &.{ "CREATE MATERIALIZED VIEW partial_mv AS SELECT 1 AS c", "CREATE UNIQUE INDEX ON partial_mv (c) WHERE c > 0" });
    refuses(d, "REFRESH MATERIALIZED VIEW CONCURRENTLY partial_mv", error.ObjectNotInPrerequisiteState, "cannot refresh materialized view \"public.partial_mv\" concurrently", "");
}

/// pg_policy.polqual: nodeToString (rowsecurity.sql's collation test).
fn policyTrees() void {
    const d = &db;
    run(d, &.{
        "CREATE TABLE coll_t (c text, n int)",
        "INSERT INTO coll_t VALUES ('bar', 1)",
        "CREATE POLICY coll_p ON coll_t USING (c < ('foo'::text COLLATE \"C\"))",
        "CREATE POLICY coll_q ON coll_t FOR INSERT WITH CHECK (n = 5 AND c <> 'x' AND true)",
        "CREATE POLICY coll_r ON coll_t FOR DELETE USING (length(c) > 2)",
    });
    rows(d, "SELECT (string_to_array(polqual, ':'))[7] AS inputcollid FROM pg_policy WHERE polrelid = 'coll_t'::regclass AND polname = 'coll_p'", &.{"inputcollid 950 "});
    rows(d, "SELECT polqual FROM pg_policy WHERE polname = 'coll_p'", &.{"{OPEXPR :opno 664 :opfuncid 740 :opresulttype 16 :opretset false :opcollid 0 :inputcollid 950 :args ({VAR :varno 1 :varattno 1 :vartype 25 :vartypmod -1 :varcollid 100 :varnullingrels (b) :varlevelsup 0 :varreturningtype 0 :varnosyn 1 :varattnosyn 1 :location -1} {COLLATEEXPR :arg {CONST :consttype 25 :consttypmod -1 :constcollid 100 :constlen -1 :constbyval false :constisnull false :location -1 :constvalue 7 [ 28 0 0 0 102 111 111 ]} :collOid 950 :location -1}) :location -1}"});
    rows(d, "SELECT polname, pg_get_expr(polqual, polrelid), pg_get_expr(polwithcheck, polrelid), left(polwithcheck, 30) FROM pg_policy WHERE polrelid = 'coll_t'::regclass ORDER BY 1", &.{
        "coll_p|(c < ('foo'::text COLLATE \"C\"))|NULL|NULL",
        "coll_q|NULL|(((n = 5) AND (c <> 'x'::text)) AND true)|{BOOLEXPR :boolop and :args ({",
        "coll_r|(length(c) > 2)|NULL|NULL",
    });
    rows(d, "SELECT policyname, qual FROM pg_policies WHERE tablename = 'coll_t' AND qual IS NOT NULL ORDER BY 1", &.{ "coll_p|(c < ('foo'::text COLLATE \"C\"))", "coll_r|(length(c) > 2)" });
    run(d, &.{"DROP TABLE coll_t"});
}

pub fn main() !void {
    syntaxForms();
    relationSizes();
    lostColumns();
    rowPlacePolicies();
    castPrivileges();
    constantPredicates();
    policyTrees();
    if (failures != 0) {
        std.debug.print("SQL-CATALOG-WRITES: {d} of {d} assertions failed\n", .{ failures, assertions });
        return error.CatalogWritesContractFailed;
    }
    std.debug.print("SQL-CATALOG-WRITES: {d} assertions passed\n", .{assertions});
}
