//! Records (conformance lane B11, wave 6, records lane; docs/SQL_ROUTINES.md):
//! table row types (pg_type rows, whole-row references, table types as
//! column, parameter, variable and result types, %ROWTYPE / %TYPE),
//! composite parameters and results, nested records, arrays of composite
//! values, record comparisons and the record_image operators, and ALTER
//! TYPE on composite types. Each section checks values (PostgreSQL text
//! output), column names and type OIDs, exact errors (SQLSTATE through the
//! error name), atomicity after a failure and replay: every committed record
//! is applied to a replica that must answer every probe like the primary,
//! and corrupted records fail closed. Every expectation was checked against
//! native PostgreSQL 18.7. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 24, .columns = 16, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 512, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 4, .expr_nodes = 2048, .routines = 64, .triggers = 2, .rules = 1, .casts = 4,
    .routine_args = 8, .routine_bytes = 1024, .schemas = 4, .work_rows = 640, .result_rows = 128, .relations = 8, .subqueries = 32, .catalog_objects = 96 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("records contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.RecordsContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output; user
/// type names through the primary's catalog hooks).
fn render(result: *const DB.Result) ![]const u8 {
    db.installOutputHooks();
    const session = db.routineSession();
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            text_buffer[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                text_buffer[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn same(got: []const u8, wanted: []const u8) !void {
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("  got  {s}\n  want {s}\n", .{ got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn query(target: *DB, source: []const u8) ![]const u8 {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(&result);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// The OID of a user type, read from pg_type.
fn typeOid(name: []const u8) !u32 {
    var text: [128]u8 = undefined;
    var result: DB.Result = .{};
    try db.execute(try std.fmt.bufPrint(&text, "SELECT oid FROM pg_type WHERE typname = '{s}'", .{name}), &result);
    try check(result.row_count == 1);
    return @intCast(result.row(0)[0].integer);
}

/// A result column's type OID as the wire reports it (a composite
/// column's type is its nominal identity, its typmod -1).
fn columnOid(result: *const DB.Result, column: usize) u32 {
    if (result.nominalColumnType(column)) |nominal| return nominal.oid;
    return sql.typeOid(result.column_types[column]);
}

/// Column names (`a,b`), type OIDs (below 100: the composite type of that
/// index in `composites`, comma-separated) and rows of a replicated statement.
fn expectColumns(source: []const u8, names: []const u8, oids: []const u32, composites: []const u8, wanted: []const u8) !void {
    const result = try replicate(source);
    var joined: [256]u8 = undefined;
    var at: usize = 0;
    for (0..result.column_count) |column| {
        if (column != 0) {
            joined[at] = ',';
            at += 1;
        }
        const name = result.column_names[column].slice();
        @memcpy(joined[at..][0..name.len], name);
        at += name.len;
    }
    try same(joined[0..at], names);
    try check(result.column_count == oids.len);
    for (oids, 0..) |oid, column| {
        var want = oid;
        if (oid < 100) {
            var it = std.mem.splitScalar(u8, composites, ',');
            var index: usize = 0;
            while (it.next()) |name| : (index += 1) {
                if (index == oid) want = try typeOid(name);
            }
        }
        if (columnOid(&result, column) != want) std.debug.print("{s}: column {d} type {d}, want {d}\n", .{ source, column, columnOid(&result, column), want });
        try check(columnOid(&result, column) == want);
    }
    try same(try render(&result), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the completed statement's result.
fn replicate(source: []const u8) !DB.Result {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    if (used != 0) {
        replica.applyChangeRecord(record[0..used], &scratch) catch |err| {
            std.debug.print("replay of {s}: {s}\n", .{ source, @errorName(err) });
            return err;
        };
        records_applied += 1;
    }
    return result;
}

fn run(source: []const u8) !void {
    _ = try replicate(source);
}

/// A replicated statement and its rendered result rows.
fn runRows(source: []const u8, wanted: []const u8) !void {
    const result = try replicate(source);
    try same(try render(&result), wanted);
}

/// The autocommit statement fails with `wanted`; the probe answers
/// `unchanged` afterwards (atomicity) on primary and replica.
fn rejects(source: []const u8, wanted: anyerror, probe: []const u8, unchanged: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0);
    try same(try query(&db, probe), unchanged);
    try same(try query(&replica, probe), unchanged);
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.pending_versions == 0 and usage.table_locks == 0);
}

fn fails(source: []const u8, wanted: anyerror) !void {
    try rejects(source, wanted, "SELECT 1", "1");
}

/// Every probe answers identically on the primary and the replay.
fn sameState(probes: []const []const u8) !void {
    for (probes) |probe| {
        const left = try query(&db, probe);
        var copy: [16384]u8 = undefined;
        @memcpy(copy[0..left.len], left);
        const right = try query(&replica, probe);
        try same(right, copy[0..left.len]);
    }
}

/// A change record that must fail closed on a fresh replica copy.
fn rejectRecord(bytes: []const u8, wanted: anyerror) !void {
    var probe = scratch;
    _ = &probe;
    if (replica.applyChangeRecord(bytes, &scratch)) |_| {
        std.debug.print("corrupt record accepted\n", .{});
        return error.CorruptRecordAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("corrupt record: {s} (wanted {s})\n", .{ @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// The record of one statement, kept for corruption probes.
fn captured(source: []const u8, out: []u8) !usize {
    var result: DB.Result = .{};
    var used: usize = 0;
    try db.executeChanges(source, &result, out, &used, null, null);
    return used;
}

fn find(haystack: []const u8, needle: []const u8) ?usize {
    return std.mem.indexOf(u8, haystack, needle);
}

fn le32(value: u32) [4]u8 {
    return .{ @truncate(value), @truncate(value >> 8), @truncate(value >> 16), @truncate(value >> 24) };
}


// ---- table row types -----------------------------------------------------------

/// Every table and view has a composite pg_type row and an array type
/// over it; a FROM item's name is its whole row (transformWholeRowRef).
fn rowTypes() !void {
    try run("CREATE TABLE t(a INT, b TEXT)");
    try run("INSERT INTO t VALUES (1,'x'),(2,NULL)");
    try expect("SELECT c.reltype = ty.oid, ty.typarray = (SELECT oid FROM pg_type WHERE typname = '_t'), ty.typtype, ty.typcategory, ty.typlen, ty.typrelid = c.oid, ty.typelem, ty.typinput, ty.typdelim, ty.typnotnull, ty.typtypmod, ty.typbasetype, ty.typisdefined, ty.typstorage, ty.typacl IS NULL, ty.typcollation FROM pg_class c JOIN pg_type ty ON ty.oid = c.reltype WHERE c.relname = 't'", "t|t|c|C|-1|t|0|record_in|,|f|-1|0|t|x|t|0");
    try expect("SELECT typname, typtype, typcategory, typlen, typrelid, typelem = (SELECT reltype FROM pg_class WHERE relname = 't'), typarray, typinput, typstorage FROM pg_type WHERE typname = '_t'", "_t|b|A|-1|0|t|0|array_in|x");
    try expect("SELECT typnamespace = 'public'::regnamespace, typowner = (SELECT relowner FROM pg_class WHERE relname = 't') FROM pg_type WHERE typname IN ('t', '_t') ORDER BY typname", "t|t;t|t");
    try expect("SELECT t FROM t", "(1,x);(2,)");
    try expect("SELECT pg_typeof(t), t.* FROM t", "t|1|x;t|2|NULL");
    try expect("SELECT ROW(t.*) FROM t", "(1,x);(2,)");
    try expect("SELECT ROW(t.*, 9) FROM t", "(1,x,9);(2,,9)");
    try expect("SELECT pg_typeof(ROW(t.*)) FROM t LIMIT 1", "record");
    try expect("SELECT (t).a, (t).b FROM t", "1|x;2|NULL");
    try expect("SELECT (t.*).a FROM t", "1;2");
    try expect("SELECT t IS NULL, t IS NOT NULL FROM t", "f|t;f|f");
    try expect("SELECT t = ROW(1,'x')::t FROM t", "t;f");
    try fails("SELECT t = ROW(1,'x') FROM t", error.TypeMismatch);
    try expect("SELECT ROW(1,'x')::t", "(1,x)");
    try expect("SELECT '(3,z)'::t", "(3,z)");
    try expect("SELECT x FROM t x", "(1,x);(2,)");
    try expect("SELECT x.* FROM t x", "1|x;2|NULL");
    try expect("SELECT 't'::regtype::text, '_t'::regtype::text, 't[]'::regtype::text, format_type('t'::regtype, NULL), format_type('_t'::regtype, NULL)", "t|t[]|t[]|t|t[]");
    try expect("SELECT row_to_json(t) FROM t", "{\"a\":1,\"b\":\"x\"};{\"a\":2,\"b\":null}");
    // A reg type field prints its object (regclassout), in JSON as in
    // record_out (json.out: row_to_json of oid::regclass).
    try expect("SELECT row_to_json(r) FROM (SELECT relkind, oid::regclass AS name FROM pg_class WHERE relname = 'pg_class') r", "{\"relkind\":\"r\",\"name\":\"pg_class\"}");
    try expect("SELECT r FROM (SELECT oid::regclass AS name, 1 AS k FROM pg_class WHERE relname = 'pg_class') r", "(pg_class,1)");
    try fails("SELECT t FROM t t1, t t2", error.ColumnNotFound);
    try expect("SELECT t1 FROM t t1 ORDER BY t1", "(1,x);(2,)");
    try expect("SELECT t FROM t WHERE t = ROW(1,'x')::t", "(1,x)");
    // An untyped literal in a whole row's IN list reads as the row type
    // (rowtypes: `i8 in (row(123,456)::int8_tbl, '(...)')`).
    try expect("SELECT t FROM t WHERE t IN (ROW(9,'q')::t, '(1,x)') ORDER BY 1", "(1,x)");
    try expect("SELECT count(*) FROM t GROUP BY t ORDER BY 1", "1;1");
    try expect("SELECT t FROM t ORDER BY t DESC", "(2,);(1,x)");
    try expect("SELECT s FROM (SELECT 1 AS x, 'q' AS y) s", "(1,q)");
    try expect("SELECT (s).x, (s).y FROM (SELECT 1 AS x, 'q' AS y) s", "1|q");
    try expect("WITH c AS (SELECT 1 AS k) SELECT c, (c).k FROM c", "(1)|1");
    try run("CREATE VIEW v AS SELECT a, b FROM t");
    try expect("SELECT v FROM v ORDER BY 1", "(1,x);(2,)");
    try expect("SELECT pg_typeof(v), (v).b FROM v ORDER BY 2", "v|x;v|NULL");
    try expect("SELECT typtype, typrelid = 'v'::regclass FROM pg_type WHERE typname = 'v'", "c|t");
    try expect("SELECT relname, reltype <> 0 FROM pg_class WHERE relname IN ('t', 'v') ORDER BY 1", "t|t;v|t");
    try run("CREATE SEQUENCE sq");
    try expect("SELECT relname, reltype FROM pg_class WHERE relname = 'sq'", "sq|0");
    try run("DROP VIEW v");
    try run("CREATE TABLE ck(id INT PRIMARY KEY)");
    try expect("SELECT count(*) FROM pg_type WHERE typname = 'ck_pkey'", "0");
    try sameState(&.{ "SELECT t, (t).b FROM t ORDER BY 1", "SELECT typname, typtype FROM pg_type WHERE typrelid = 't'::regclass OR typname = '_t' ORDER BY 1" });
}

// ---- table types as column and routine types -----------------------------------

/// A table's row type as a column, parameter and result type; it outlives
/// none of them (2BP01), and a column storing it fixes its fields (0A000).
fn tableTypeUses() !void {
    try run("CREATE FUNCTION f1(r t) RETURNS TEXT LANGUAGE SQL AS $$SELECT r.b || r.a$$");
    try expect("SELECT f1(t) FROM t ORDER BY 1", "x1;NULL");
    try expect("SELECT f1(t.*) FROM t ORDER BY 1", "x1;NULL");
    try expect("SELECT f1(x) FROM t x ORDER BY 1", "x1;NULL");
    try expect("SELECT f1(ROW(7,'q'))", "q7");
    try run("CREATE FUNCTION f3(n INT) RETURNS t LANGUAGE SQL AS $$SELECT * FROM t WHERE a = n$$");
    try expect("SELECT f3(1), f3(5), (f3(1)).b", "(1,x)|NULL|x");
    try run("CREATE FUNCTION f4(r t) RETURNS t LANGUAGE plpgsql AS $$BEGIN r.a := r.a * 10; RETURN r; END$$");
    try expect("SELECT f4(t) FROM t ORDER BY 1", "(10,x);(20,)");
    try run("CREATE TABLE u(id INT, r t)");
    try run("INSERT INTO u VALUES (1, ROW(5,'q')), (2, (SELECT t FROM t WHERE a = 1))");
    try run("INSERT INTO u VALUES (3, '(6,w)')");
    try expect("SELECT * FROM u ORDER BY id", "1|(5,q);2|(1,x);3|(6,w)");
    try expect("SELECT (r).a FROM u ORDER BY id", "5;1;6");
    try expect("SELECT id FROM u WHERE r = ROW(5,'q')::t", "1");
    try expect("SELECT attname, atttypid = 't'::regtype FROM pg_attribute WHERE attrelid = 'u'::regclass AND attnum > 0 ORDER BY attnum", "id|f;r|t");
    try fails("DROP TABLE t", error.DependentObjects);
    try fails("ALTER TABLE t ALTER COLUMN a TYPE BIGINT", error.UnsupportedStatement);
    try run("ALTER TABLE t RENAME COLUMN b TO bb");
    try expect("SELECT (r).bb FROM u ORDER BY id", "q;x;w");
    try run("ALTER TABLE t RENAME COLUMN bb TO b");
    try fails("CREATE TYPE t AS (z INT)", error.DuplicateObject);
    try fails("CREATE DOMAIN t AS INT", error.DuplicateObject);
    try fails("ALTER TABLE u ADD COLUMN q u", error.InvalidTableDefinition);
    try run("CREATE TABLE w2(a INT)");
    try run("CREATE TABLE w3(x w2)");
    try fails("ALTER TABLE w2 ADD COLUMN y w3", error.InvalidTableDefinition);
    try run("DROP TABLE u");
    try fails("DROP TABLE t", error.DependentObjects);
    try run("DROP FUNCTION f1(t)");
    try run("DROP FUNCTION f3(int)");
    try run("DROP FUNCTION f4(t)");
    try run("DROP TABLE t CASCADE");
    try sameState(&.{ "SELECT count(*) FROM pg_class WHERE relname IN ('t', 'u', 'w2', 'w3')" });
}

// ---- composite and row type variables ------------------------------------------

/// PL/pgSQL %ROWTYPE and %TYPE, table-typed variables and $n.field.
fn variables() !void {
    try run("CREATE TABLE t(a INT, b TEXT)");
    try run("INSERT INTO t VALUES (1,'x'),(2,'y')");
    try run("CREATE TYPE pt AS (x INT, y TEXT)");
    try run("CREATE FUNCTION c1() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r t%ROWTYPE; BEGIN SELECT * INTO r FROM t WHERE a = 2; RETURN r.b || r.a; END$$");
    try expect("SELECT c1()", "y2");
    try run("CREATE FUNCTION c2() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r t; BEGIN SELECT * INTO r FROM t WHERE a = 1; RETURN r.b; END$$");
    try expect("SELECT c2()", "x");
    try run("CREATE FUNCTION c3() RETURNS t LANGUAGE plpgsql AS $$DECLARE r t; BEGIN SELECT * INTO r FROM t WHERE a = 1; RETURN r; END$$");
    try expect("SELECT c3(), (c3()).b", "(1,x)|x");
    try run("CREATE FUNCTION c6() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r pt%ROWTYPE; BEGIN r := ROW(8,'q'); RETURN r.y || r.x; END$$");
    try expect("SELECT c6()", "q8");
    try run("CREATE FUNCTION c7() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r t%ROWTYPE; x INT; BEGIN SELECT * INTO r FROM t WHERE a = 99; RETURN coalesce(r.b, 'none') || (r IS NULL)::text; END$$");
    try expect("SELECT c7()", "nonetrue");
    try run("CREATE FUNCTION c8() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE v t.b%TYPE; BEGIN v := 'typed'; RETURN v; END$$");
    try expect("SELECT c8()", "typed");
    try run("CREATE FUNCTION c9() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE v public.t.b%TYPE; r public.t%ROWTYPE; BEGIN v := 'q'; r.a := 3; RETURN v || r.a; END$$");
    try expect("SELECT c9()", "q3");
    try fails("CREATE FUNCTION c10() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE v t.zz%TYPE; BEGIN RETURN v; END$$", error.ColumnNotFound);
    try fails("CREATE FUNCTION c11() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE v nosuch%ROWTYPE; BEGIN RETURN v; END$$", error.TableNotFound);
    try fails("CREATE FUNCTION c12() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE v nosuch.b%TYPE; BEGIN RETURN v; END$$", error.TableNotFound);
    try run("CREATE FUNCTION a5(p pt) RETURNS TEXT LANGUAGE SQL AS $$SELECT $1.y || $1.x$$");
    try run("CREATE FUNCTION a6(p INT[]) RETURNS INT LANGUAGE SQL AS $$SELECT $1[2]$$");
    try run("CREATE FUNCTION a7(p pt) RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN RETURN $1.y; END$$");
    try expect("SELECT a5(ROW(1,'a')), a6(ARRAY[4,5]), a7(ROW(2,'b'))", "a1|5|b");
    try run("CREATE FUNCTION a8(p pt) RETURNS INT LANGUAGE SQL AS $$SELECT (p).x + 1$$");
    try run("CREATE FUNCTION a9(p pt) RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN RETURN (p).y || p.x; END$$");
    try run("CREATE FUNCTION a10(p pt) RETURNS TEXT LANGUAGE SQL AS $$SELECT (a10.p).y$$");
    try run("CREATE FUNCTION a11(pt) RETURNS TEXT LANGUAGE SQL AS $$SELECT ($1).y$$");
    try expect("SELECT a8(ROW(1,'a')), a9(ROW(2,'b')), a10(ROW(3,'c')), a11(ROW(4,'d'))", "2|b2|c|d");
    try sameState(&.{ "SELECT c1(), c2(), c3(), c6(), c7(), c8(), c9()", "SELECT a5(ROW(1,'a')), a8(ROW(1,'a')), a11(ROW(4,'d'))" });
}

// ---- composite results ---------------------------------------------------------

/// Routines returning a composite or SETOF composite: one column per field in
/// FROM (a record per row or the field columns from a SQL body), a record in an
/// expression; SELECT INTO a composite variable takes the columns as fields.
fn compositeResults() !void {
    try run("CREATE TYPE rpt AS (x INT, y TEXT)");
    try run("CREATE FUNCTION rb1(n INT) RETURNS SETOF rpt LANGUAGE SQL AS $$SELECT g, 'v' || g FROM generate_series(1, n) g$$");
    try expect("SELECT * FROM rb1(3)", "1|v1;2|v2;3|v3");
    try expect("SELECT rb1(2)", "(1,v1);(2,v2)");
    try expect("SELECT (rb1(2)).*", "1|v1;2|v2");
    try expect("SELECT x FROM rb1(2) WHERE y = 'v2'", "2");
    try expect("SELECT z.y, z FROM rb1(2) z", "v1|(1,v1);v2|(2,v2)");
    try expect("SELECT * FROM rb1(2) WITH ORDINALITY", "1|v1|1;2|v2|2");
    try run("CREATE FUNCTION rb2(n INT) RETURNS SETOF rpt LANGUAGE plpgsql AS $$DECLARE r rpt; BEGIN FOR i IN 1..n LOOP r.x := i; r.y := 'p' || i; RETURN NEXT r; END LOOP; END$$");
    try expect("SELECT * FROM rb2(2)", "1|p1;2|p2");
    try expect("SELECT rb2(2)", "(1,p1);(2,p2)");
    try run("CREATE FUNCTION rb3() RETURNS rpt LANGUAGE SQL AS $$SELECT 5, 'five'$$");
    try expect("SELECT * FROM rb3()", "5|five");
    try expect("SELECT rb3()", "(5,five)");
    try expect("SELECT (rb3()).y", "five");
    try run("CREATE FUNCTION rb4() RETURNS rpt LANGUAGE SQL AS $$SELECT ROW(6, 'six')::rpt$$");
    try expect("SELECT * FROM rb4()", "6|six");
    try run("CREATE FUNCTION rb5() RETURNS rpt LANGUAGE plpgsql AS $$BEGIN RETURN ROW(7, 'seven')::rpt; END$$");
    try expect("SELECT * FROM rb5()", "7|seven");
    try expect("SELECT * FROM rb5() AS q", "7|seven");
    try run("CREATE FUNCTION rb6() RETURNS rpt LANGUAGE SQL AS $$SELECT 1, 'a' WHERE false$$");
    try expect("SELECT * FROM rb6()", "NULL|NULL");
    try expect("SELECT rb6() IS NULL", "t");
    try run("CREATE FUNCTION rb7() RETURNS SETOF rpt LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT 8, 'eight' UNION ALL SELECT 9, 'nine'; END$$");
    try expect("SELECT * FROM rb7()", "8|eight;9|nine");
    try expect("SELECT rb7()", "(8,eight);(9,nine)");
    try run("CREATE FUNCTION rb8() RETURNS SETOF rpt LANGUAGE SQL AS $$SELECT ROW(1, 'r')::rpt UNION ALL SELECT ROW(2, 's')::rpt$$");
    try expect("SELECT * FROM rb8()", "1|r;2|s");
    try fails("CREATE FUNCTION rb9() RETURNS rpt LANGUAGE SQL AS $$SELECT 1$$", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION rb10() RETURNS rpt LANGUAGE SQL AS $$SELECT 1, 2, 3$$", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION rb11() RETURNS rpt LANGUAGE SQL AS $$SELECT 'a', 1$$", error.InvalidFunctionDefinition);
    // One scalar column is the first field of a one-field composite result
    // (check_sql_fn_retval; rowtypes.sql bug #5716 price_key).
    try run("CREATE TYPE pk1 AS (id INT)");
    try run("CREATE FUNCTION rb12(rpt) RETURNS pk1 LANGUAGE SQL AS $$SELECT $1.x$$");
    try expect("SELECT rb12(ROW(3,'q')::rpt), (rb12(ROW(4,'r')::rpt)).id", "(3)|4");
    try expect("SELECT rb12(r) = ROW(2)::pk1 FROM rb1(2) r", "f;t");
    // A PREPARE body's composite literal casts as a plain SELECT's
    // (rowtypes_alter.sql rta_const, PostgreSQL 18.7).
    try run("PREPARE rpt_const AS SELECT '(5,five)'::rpt");
    try expect("EXECUTE rpt_const", "(5,five)");
    try run("DEALLOCATE rpt_const");
    try run("CREATE TABLE rt(a INT, b TEXT)");
    try run("INSERT INTO rt VALUES (1,'x'),(2,'y')");
    try run("CREATE FUNCTION rc3() RETURNS rt LANGUAGE plpgsql AS $$DECLARE r rt; BEGIN SELECT * INTO r FROM rt WHERE a = 1; RETURN r; END$$");
    try expect("SELECT * FROM rc3()", "1|x");
    try run("CREATE FUNCTION rd1() RETURNS SETOF rt LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT * FROM rt ORDER BY a; END$$");
    try expect("SELECT * FROM rd1()", "1|x;2|y");
    try expect("SELECT rd1()", "(1,x);(2,y)");
    try run("CREATE FUNCTION rd2() RETURNS TABLE(p rpt, n INT) LANGUAGE SQL AS $$SELECT ROW(1,'z')::rpt, 2$$");
    try expect("SELECT * FROM rd2()", "(1,z)|2");
    try expect("SELECT (p).y FROM rd2()", "z");
    try run("CREATE FUNCTION rd3() RETURNS SETOF rt LANGUAGE SQL AS $$SELECT * FROM rt ORDER BY a DESC$$");
    try expect("SELECT * FROM rd3()", "2|y;1|x");
    try expect("SELECT rd3()", "(2,y);(1,x)");
    try run("CREATE FUNCTION rd4(OUT p rpt, OUT q INT) LANGUAGE plpgsql AS $$BEGIN p := ROW(3,'w'); q := 4; END$$");
    try expect("SELECT * FROM rd4()", "(3,w)|4");
    try run("CREATE FUNCTION rc5() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r rpt; BEGIN SELECT ROW(7,'w')::rpt INTO r; RETURN r.y; END$$");
    try fails("SELECT rc5()", error.InvalidTextRepresentation);
    try run("CREATE TYPE rtp AS (y TEXT, x INT)");
    try fails("CREATE FUNCTION rc5() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r rpt; BEGIN SELECT ROW(7,'w')::rpt INTO r; RETURN r.y; END$$", error.DuplicateFunction);
    try fails("SELECT rc5()", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rc5c() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r rpt; BEGIN SELECT 7, 'w' INTO r; RETURN r::text; END$$");
    try expect("SELECT rc5c()", "(7,w)");
    try run("CREATE FUNCTION rc5d() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r rtp; BEGIN SELECT ROW('7','w')::rtp INTO r; RETURN r::text; END$$");
    try fails("SELECT rc5d()", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rc5e() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r rpt; BEGIN r := ROW(7,'w')::rpt; RETURN r::text; END$$");
    try expect("SELECT rc5e()", "(7,w)");
    // sql_fn_post_column_ref: `function.parameter.*` (rowtypes' fcompos3).
    try run("CREATE FUNCTION rf1(v rpt) RETURNS INT LANGUAGE SQL AS $$SELECT (v).x$$");
    try run("CREATE FUNCTION rf3(v rpt) RETURNS INT LANGUAGE SQL AS $$SELECT rf1(rf3.v.*)$$");
    try expect("SELECT rf3(ROW(4,'q'))", "4");
    try sameState(&.{ "SELECT * FROM rb1(3)", "SELECT rb2(2)", "SELECT * FROM rd2()", "SELECT * FROM rc3()" });
}

// ---- nested records ------------------------------------------------------------

/// Records of records: ROW(ROW(...)), composite types with composite fields,
/// tables storing them, whole rows holding them, record_out / record_in quoting,
/// comparisons (a nested pair compares as records) and SELECT INTO a record.
fn nestedRecords() !void {
    try expect("SELECT ROW(ROW(1,2),3)", "(\"(1,2)\",3)");
    try expect("SELECT ROW(ROW(1,'a b'),'c\"d', NULL)", "(\"(1,\"\"a b\"\")\",\"c\"\"d\",)");
    try expect("SELECT pg_typeof(ROW(ROW(1,2),3)), (ROW(ROW(1,2),3)).f1", "record|(1,2)");
    try fails("SELECT ((ROW(ROW(1,2),3)).f1).f2", error.ColumnNotFound);
    try expect("SELECT ROW(ROW(1,2),3)=ROW(ROW(1,2),3)", "t");
    try expect("SELECT ROW(ROW(1,2),3) < ROW(ROW(1,3),0)", "t");
    try expect("SELECT ROW(ROW(1,NULL::int),3) = ROW(ROW(1,NULL::int),3)", "t");
    try expect("SELECT ROW(ROW(NULL,NULL)) IS NULL, ROW(ROW(NULL,NULL)) IS NOT NULL", "f|t");
    try expect("SELECT row_to_json(ROW(ROW(1,2),3))", "{\"f1\":{\"f1\":1,\"f2\":2},\"f2\":3}");
    // The whole row of a VALUES item with an anonymous record column
    // (rowtypes: `r is null` over (values (1,row(1,2)), ...) r(a,b)).
    try expect("SELECT r, r IS NULL, r IS NOT NULL FROM (VALUES (1,ROW(1,2)),(NULL,ROW(NULL,NULL)),(NULL,NULL)) r(a,b)", "(1,\"(1,2)\")|f|t;(,\"(,)\")|f|f;(,)|t|f");
    try run("CREATE TYPE npt AS (x INT, y TEXT)");
    try run("CREATE TYPE nwrap AS (p npt, n INT)");
    try expect("SELECT ROW(ROW(1,'a'), 2)::nwrap", "(\"(1,a)\",2)");
    try expect("SELECT (ROW(ROW(1,'a'), 2)::nwrap).p, ((ROW(ROW(1,'a'), 2)::nwrap).p).y", "(1,a)|a");
    try expect("SELECT '(\"(5,q)\",7)'::nwrap", "(\"(5,q)\",7)");
    try expect("SELECT ('(\"(5,q)\",7)'::nwrap).p.x", "5");
    try expect("SELECT (('(\"(5,q)\",7)'::nwrap).p).x", "5");
    try expect("SELECT '(\"(5,\"\"q r\"\")\",7)'::nwrap", "(\"(5,\"\"q r\"\")\",7)");
    try expect("SELECT ROW(NULL, 3)::nwrap, ROW(NULL, 3)::nwrap IS NULL", "(,3)|f");
    try expect("SELECT ROW(ROW(1,'a'), 2)::nwrap = ROW(ROW(1,'a'), 2)::nwrap, ROW(ROW(1,'a'), 2)::nwrap < ROW(ROW(1,'b'), 0)::nwrap", "t|t");
    try expect("SELECT attname, atttypid = 'npt'::regtype FROM pg_attribute WHERE attrelid = (SELECT typrelid FROM pg_type WHERE typname = 'nwrap') ORDER BY attnum", "p|t;n|f");
    try run("CREATE TABLE ntw(id INT, w nwrap)");
    try run("INSERT INTO ntw VALUES (1, ROW(ROW(1,'a'),2)), (2, '(\"(3,b)\",4)'), (3, ROW(NULL, 5)), (4, NULL)");
    try expect("SELECT * FROM ntw ORDER BY id", "1|(\"(1,a)\",2);2|(\"(3,b)\",4);3|(,5);4|NULL");
    try expect("SELECT id, (w).p, ((w).p).x, (w).n FROM ntw ORDER BY id", "1|(1,a)|1|2;2|(3,b)|3|4;3|NULL|NULL|5;4|NULL|NULL|NULL");
    try expect("SELECT ntw FROM ntw ORDER BY id", "(1,\"(\"\"(1,a)\"\",2)\");(2,\"(\"\"(3,b)\"\",4)\");(3,\"(,5)\");(4,)");
    try expect("SELECT row_to_json(ntw) FROM ntw ORDER BY id", "{\"id\":1,\"w\":{\"p\":{\"x\":1,\"y\":\"a\"},\"n\":2}};{\"id\":2,\"w\":{\"p\":{\"x\":3,\"y\":\"b\"},\"n\":4}};{\"id\":3,\"w\":{\"p\":null,\"n\":5}};{\"id\":4,\"w\":null}");
    try fails("DROP TYPE npt", error.DependentObjects);
    try run("CREATE TABLE ninner(a INT, b TEXT)");
    try run("CREATE TABLE nouter(id INT, r ninner)");
    try run("INSERT INTO nouter VALUES (1, ROW(1,'x'))");
    try expect("SELECT nouter FROM nouter", "(1,\"(1,x)\")");
    try expect("SELECT row_to_json(nouter) FROM nouter", "{\"id\":1,\"r\":{\"a\":1,\"b\":\"x\"}}");
    try run("CREATE TYPE nwrap2 AS (q ninner)");
    try fails("DROP TABLE ninner", error.DependentObjects);
    try run("CREATE FUNCTION nd4(OUT p npt, OUT q INT) LANGUAGE plpgsql AS $$BEGIN p := ROW(3,'w'); q := 4; END$$");
    try expect("SELECT (nd4()).p, nd4()", "(3,w)|(\"(3,w)\",4)");
    try run("CREATE FUNCTION nc5b() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r record; BEGIN SELECT ROW(7,'w')::npt INTO r; RETURN r::text; END$$");
    try expect("SELECT nc5b()", "(\"(7,w)\")");
    try expect("SELECT ROW(ROW(ROW(ROW(ROW(ROW(ROW(ROW(1)))))))) ", "(\"(\"\"(\"\"\"\"(\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(1)\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\")\"\"\"\")\"\")\")");
    try expect("SELECT ROW(ROW(ROW(ROW(ROW(ROW(ROW(1)))))))", "(\"(\"\"(\"\"\"\"(\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(1)\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\")\"\"\"\")\"\")\")");
    try fails("SELECT ROW(ROW(1,NULL),3) = ROW(ROW(1,NULL),3)", error.UndefinedFunction);
    // A nested row in a row IN list compares as records (checked against
    // native PostgreSQL 18.7; membership oracle re-recorded).
    try expect("SELECT ROW(1, ROW(2,3)) IN (ROW(1, ROW(2,3)), ROW(0, ROW(0,0)))", "t");
    try expect("SELECT ROW(1, ROW(2,3)) IS DISTINCT FROM ROW(1, ROW(2,NULL::int))", "t");
    try expect("SELECT ROW(ROW(1,2)) BETWEEN ROW(ROW(0,0)) AND ROW(ROW(5,5))", "t");
    try run("CREATE FUNCTION nc5g() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r record; BEGIN SELECT ROW(7,'w')::npt AS q INTO r; RETURN (r.q).y; END$$");
    try expect("SELECT nc5g()", "w");
    try run("CREATE FUNCTION nc5h() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r record; BEGIN SELECT ROW(7,'w')::npt AS q, 5 AS n INTO r; RETURN r.n || (r.q).x; END$$");
    try fails("SELECT nc5h()", error.UndefinedFunction);
    try run("CREATE FUNCTION nc5i() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r record; BEGIN r := ROW(7,'w')::npt; RETURN r.y; END$$");
    try expect("SELECT nc5i()", "w");
    try run("CREATE FUNCTION nc5j() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE r record; BEGIN SELECT 1 AS a, 'b' AS b INTO r; RETURN r::text; END$$");
    try expect("SELECT nc5j()", "(1,b)");
    try sameState(&.{ "SELECT * FROM ntw ORDER BY id", "SELECT nouter FROM nouter", "SELECT ROW(ROW(1,'a'), 2)::nwrap" });
}

// ---- change-log validation of nested records ---------------------------------

/// Value tag 49 (a record with record fields): a record field's typmod is
/// its composite type, the nested record is of that type, and a built-in
/// field holds no record.
fn nestedCorruption() !void {
    var bytes: [4096]u8 = undefined;
    const wrap = try typeOid("nwrap");
    const inner = try typeOid("npt");
    const used = try captured("INSERT INTO ntw VALUES (10, ROW(ROW(7,'q'),8))", &bytes);
    const head = [_]u8{49} ++ le32(wrap) ++ [_]u8{2} ++ le32(inner);
    const at = find(bytes[0..used], &head) orelse return error.RecordTagMissing;
    const typmod = at + head.len;
    const stamp = typmod + 4;
    const nested = stamp + 6;
    // The field's typmod must be its composite type.
    bytes[typmod..][0..4].* = le32(0xffffffff);
    try rejectRecord(bytes[0..used], error.InvalidChangeRecord);
    bytes[typmod..][0..4].* = le32(inner);
    // The nested record (after its version, tag 58) must be of the
    // field's type.
    try check(bytes[at - 6] == 58 and bytes[stamp] == 58 and bytes[nested] == 57);
    bytes[nested + 1 ..][0..4].* = le32(wrap);
    try rejectRecord(bytes[0..used], error.InvalidChangeRecord);
    bytes[nested + 1 ..][0..4].* = le32(inner);
    // A built-in field type cannot hold a record.
    bytes[at + 6 ..][0..4].* = le32(23);
    try rejectRecord(bytes[0..used], error.InvalidChangeRecord);
    bytes[at + 6 ..][0..4].* = le32(inner);
    try replica.applyChangeRecord(bytes[0..used], &scratch);
    records_applied += 1;
    try sameState(&.{"SELECT id, w FROM ntw ORDER BY id"});
}

// ---- record comparisons and record_image operators -----------------------------

/// *= *<> *< *<= *> *>= compare binary images (1.0 and 1.00 differ, by-value
/// integers compare as unsigned Datums); record_eq / record_cmp need the same
/// column count and types (42804); row-wise comparisons keep SQL NULL semantics.
fn recordOperators() !void {
    try run("CREATE TYPE ipt AS (x INT, y TEXT)");
    try run("CREATE TYPE int_t AS (n NUMERIC, s TEXT)");
    try expect("SELECT ROW(1,'a')::ipt *= ROW(1,'a')::ipt", "t");
    try expect("SELECT ROW(1,'a')::ipt *<> ROW(1,'b')::ipt, ROW(1,'a')::ipt *< ROW(1,'b')::ipt, ROW(1,'a')::ipt *<= ROW(1,'a')::ipt, ROW(2,'a')::ipt *> ROW(1,'b')::ipt, ROW(1,'a')::ipt *>= ROW(1,'b')::ipt", "t|t|t|t|f");
    try expect("SELECT ROW(1.0,'a')::int_t *= ROW(1.00,'a')::int_t, ROW(1.0,'a')::int_t = ROW(1.00,'a')::int_t, ROW(1.0,'a')::int_t *< ROW(1.00,'a')::int_t, ROW(1.0,'a')::int_t *> ROW(1.00,'a')::int_t", "f|t|f|t");
    try expect("SELECT ROW(NULL,'a')::int_t *= ROW(NULL,'a')::int_t, ROW(NULL,'a')::int_t *< ROW(1,'a')::int_t, ROW(NULL,'a')::int_t *> ROW(1,'a')::int_t", "t|f|t");
    try expect("SELECT ROW(-1,'a')::ipt *< ROW(1,'a')::ipt, ROW(256,'a')::ipt *< ROW(1,'a')::ipt, ROW(1,'B')::ipt *< ROW(1,'a')::ipt, ROW(1,'ab')::ipt *< ROW(1,'b')::ipt, ROW(1,'b')::ipt *< ROW(1,'ab')::ipt", "f|f|t|t|f");
    try fails("SELECT ROW(1,'a')::ipt *= ROW(1,'a')::int_t", error.TypeMismatch);
    try fails("SELECT ROW(1,'a')::ipt *= ROW(1,'a')", error.TypeMismatch);
    try fails("SELECT ROW(1,2) *= ROW(1,2)", error.UndefinedFunction);
    try fails("SELECT 1 *= 1", error.UndefinedFunction);
    try expect("SELECT x *= x FROM (SELECT ROW(1,2) AS x) s", "t");
    try fails("SELECT x *= y FROM (SELECT ROW(1,2) AS x, ROW(1,2,3) AS y) s", error.TypeMismatch);
    try fails("SELECT x *= y FROM (SELECT ROW(1,2) AS x, ROW(1,'2'::text) AS y) s", error.TypeMismatch);
    try expect("SELECT x *< y FROM (SELECT ROW(1,2) AS x, ROW(1,3) AS y) s", "t");
    try fails("SELECT x = y FROM (SELECT ROW(1,2) AS x, ROW(1,2,3) AS y) s", error.TypeMismatch);
    try expect("SELECT x < y FROM (SELECT ROW(1,NULL::int) AS x, ROW(1,2) AS y) s", "f");
    try expect("SELECT x = y FROM (SELECT ROW(1,NULL::int) AS x, ROW(1,NULL::int) AS y) s", "t");
    try expect("SELECT ROW(1.0,'a')::int_t IN (ROW(1.00,'a')::int_t)", "t");
    try expect("SELECT NULL::ipt *= ROW(1,'a')::ipt", "NULL");
    try run("CREATE TYPE ft AS (f FLOAT8, d DATE, t TIMESTAMP, b BOOLEAN, i INTERVAL, u UUID, m MONEY)");
    try expect("SELECT ROW('-0'::float8, NULL, NULL, NULL, NULL, NULL, NULL)::ft *= ROW('0'::float8, NULL, NULL, NULL, NULL, NULL, NULL)::ft", "f");
    try expect("SELECT ROW('-1'::float8, NULL, NULL, NULL, NULL, NULL, NULL)::ft *< ROW('1'::float8, NULL, NULL, NULL, NULL, NULL, NULL)::ft", "f");
    try expect("SELECT ROW(1, '1999-01-01', NULL, NULL, NULL, NULL, NULL)::ft *< ROW(1, '2001-01-01', NULL, NULL, NULL, NULL, NULL)::ft, ROW(1, '1999-01-01', NULL, NULL, NULL, NULL, NULL)::ft *< ROW(1, '1990-01-01', NULL, NULL, NULL, NULL, NULL)::ft", "f|f");
    try expect("SELECT ROW(1, NULL, NULL, true, NULL, NULL, NULL)::ft *< ROW(1, NULL, NULL, false, NULL, NULL, NULL)::ft", "f");
    try expect("SELECT ROW(1, NULL, NULL, NULL, '1 day', NULL, NULL)::ft *= ROW(1, NULL, NULL, NULL, '24 hours', NULL, NULL)::ft, ROW(1, NULL, NULL, NULL, '1 day', NULL, NULL)::ft = ROW(1, NULL, NULL, NULL, '24 hours', NULL, NULL)::ft, ROW(1, NULL, NULL, NULL, '1 day', NULL, NULL)::ft *< ROW(1, NULL, NULL, NULL, '24 hours', NULL, NULL)::ft", "f|t|t");
    try expect("SELECT ROW(1, NULL, NULL, NULL, NULL, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', NULL)::ft *> ROW(1, NULL, NULL, NULL, NULL, '00000000-0000-0000-0000-000000000001', NULL)::ft", "t");
    try expect("SELECT ROW(1, NULL, '2020-01-01 00:00', NULL, NULL, NULL, -5)::ft *< ROW(1, NULL, '2020-01-01 00:00', NULL, NULL, NULL, 5)::ft", "f");
    try run("CREATE TYPE nt2 AS (n NUMERIC)");
    try expect("SELECT ROW(12345.678)::nt2 *< ROW(12345.68)::nt2, ROW(-5)::nt2 *< ROW(5)::nt2, ROW(0.001)::nt2 *< ROW(1000)::nt2, ROW('NaN')::nt2 *> ROW(1)::nt2, ROW(0)::nt2 *< ROW(0.0)::nt2", "f|f|f|t|t");
    try expect("SELECT ROW(-0.5)::nt2 *< ROW(-0.25)::nt2, ROW(99999999)::nt2 *< ROW(100000000)::nt2, ROW(1)::nt2 *< ROW(10000)::nt2", "f|t|t");
    try expect("SELECT ROW(1,'a')::ipt *< ROW(1,'a')::ipt", "f");
    try expect("SELECT (ROW(1,2)).*", "1|2");
    try expect("SELECT (ROW(1,'a'::text)).*", "1|a");
    try expect("SELECT ROW(1,2) = ROW(1,NULL), ROW(1,2) <> ROW(1,NULL), ROW(1,2) < ROW(2,NULL), ROW(1,NULL) < ROW(1,2), ROW(1,NULL) IS NULL, ROW(NULL,NULL) IS NULL, ROW(NULL,NULL) IS NOT NULL, ROW(1,NULL) IS NOT NULL", "NULL|NULL|t|NULL|f|t|f|f");
    try expect("SELECT ROW(1,NULL)::ipt = ROW(1,NULL)::ipt, ROW(1,NULL)::ipt < ROW(1,'b')::ipt, ROW(NULL,'a')::ipt > ROW(1,'a')::ipt", "t|f|t");
    try expect("SELECT ROW(1,2) IS DISTINCT FROM ROW(1,NULL), ROW(1,NULL) IS NOT DISTINCT FROM ROW(1,NULL)", "t|t");
    try fails("SELECT ROW(1,2) = ROW(1,2,3)", error.Syntax);
    try fails("SELECT ROW(1,2) < ROW(1,'x')", error.InvalidTextRepresentation);
    try expect("SELECT ROW(1,NULL::int)::record = ROW(1,NULL::int)::record", "t");
    try expect("SELECT ROW(1,NULL::int) = ROW(1,NULL::int)", "NULL");
    try sameState(&.{ "SELECT ROW(1.0,'a')::int_t *= ROW(1.00,'a')::int_t" });
}

// ---- record_image_ops indexes ----------------------------------------------

fn imageIndex() !void {
    try run("CREATE TYPE avg_rec AS (x NUMERIC)");
    try run("CREATE TABLE opf (a avg_rec NOT NULL, b TEXT)");
    // aggregates.sql: an index of record_image_ops admits keys equal only
    // as records, so it proves no GROUP BY column redundant.
    try run("CREATE UNIQUE INDEX opf_a ON opf (a record_image_ops)");
    try run("INSERT INTO opf VALUES (ROW(1.0), 'X'), (ROW(1.00), 'Y')");
    try expect("SELECT a, b FROM opf GROUP BY a, b ORDER BY b", "(1.0)|X;(1.00)|Y");
    try expect("SELECT count(*) FROM (SELECT a FROM opf GROUP BY a) s", "1");
    try rejects("INSERT INTO opf VALUES (ROW(1.0), 'Z')", error.PrimaryKeyViolation, "SELECT count(*) FROM opf", "2");
    try rejects("UPDATE opf SET a = ROW(1.00)::avg_rec WHERE b = 'X'", error.PrimaryKeyViolation, "SELECT a FROM opf WHERE b = 'X'", "(1.0)");
    try run("INSERT INTO opf VALUES (ROW(1.00), 'Z'), (ROW(1.000), 'Z') ON CONFLICT (a) DO NOTHING");
    try expect("SELECT a FROM opf ORDER BY b", "(1.0);(1.00);(1.000)");
    // Comparisons, ORDER BY and max keep record_ops' order: by bytes a
    // smaller integer is not first.
    try run("INSERT INTO opf VALUES (ROW(256), 'big'), (ROW(2), 'two'), (ROW(-1), 'neg')");
    try expect("SELECT count(*) FROM opf WHERE a = ROW(1)::avg_rec", "3");
    try expect("SELECT b FROM opf WHERE a > ROW(1)::avg_rec ORDER BY a", "two;big");
    try expect("SELECT b FROM opf ORDER BY a LIMIT 1", "neg");
    try expect("SELECT count(*) FROM opf x JOIN opf y ON y.a = x.a WHERE x.b = 'X'", "3");
    try expect("SELECT pg_get_indexdef('opf_a'::regclass)", "CREATE UNIQUE INDEX opf_a ON public.opf USING btree (a record_image_ops)");
    try expect("SELECT indclass::text, indoption::text FROM pg_index WHERE indexrelid = 'opf_a'::regclass", "10036|0");
    try rejects("CREATE UNIQUE INDEX opf_b ON opf (a record_ops)", error.PrimaryKeyViolation, "SELECT count(*) FROM pg_class WHERE relname = 'opf_b'", "0");
    try fails("CREATE INDEX opf_c ON opf (b record_image_ops)", error.TypeMismatch);
    try fails("CREATE INDEX opf_c ON opf USING hash (a record_image_ops)", error.UndefinedObject);
    // The replica has the same index: it refuses nothing the primary took.
    try run("DELETE FROM opf WHERE b = 'X'");
    try run("INSERT INTO opf VALUES (ROW(1.0), 'again')");
    try sameState(&.{ "SELECT a, b FROM opf ORDER BY b", "SELECT pg_get_indexdef('opf_a'::regclass)" });
    try run("DROP TABLE opf");
    try run("DROP TYPE avg_rec");
}

// ---- limits and documented deviations --------------------------------------

/// Records nest Config.record_depth (8) levels: deeper is 54001 where
/// PostgreSQL has no fixed limit. (ROW(1,'a')).* expands the anonymous
/// record (f1, f2) where PostgreSQL raises an internal error (XX000 "failed
/// to find conversion function from unknown to text"), which is not copied.
fn limits() !void {
    try expect("SELECT ROW(ROW(ROW(ROW(ROW(ROW(ROW(ROW(1))))))))",
        "(\"(\"\"(\"\"\"\"(\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"(1)\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\"\"\"\"\"\"\"\"\")\"\"\"\"\"\"\"\")\"\"\"\")\"\")\")");
    try fails("SELECT ROW(ROW(ROW(ROW(ROW(ROW(ROW(ROW(ROW(1)))))))))", error.StatementTooComplex);
    try expectColumns("SELECT (ROW(1,'a')).*", "f1,f2", &.{ 23, 25 }, "", "1|a");
    // Column names and type OIDs: a table's row type, a function scan's
    // composite fields.
    try expectColumns("SELECT t FROM t ORDER BY 1", "t", &.{0}, "t", "(1,x);(2,y)");
    try expectColumns("SELECT * FROM rb1(2)", "x,y", &.{ 23, 25 }, "", "1|v1;2|v2");
    try expectColumns("SELECT ROW(ROW(1,'a'), 2)::nwrap, (ROW(ROW(1,'a'), 2)::nwrap).p", "row,p", &.{ 0, 1 }, "nwrap,npt", "(\"(1,a)\",2)|(1,a)");
}

// ---- arrays of composite values ------------------------------------------------

/// Arrays of composite types and table row types: ARRAY[...], array_in /
/// array_out, columns, subscripts, unnest (one column per field in FROM),
/// array_agg, comparisons, ANY, array functions, pg_typeof and information_schema.
fn compositeArrays() !void {
    // Anonymous rows under a column definition list (rowtypes.sql).
    try expect("SELECT q.a, q.b = ROW(2), q.c = ARRAY[ROW(3)], q.d = ROW(ROW(4)) FROM unnest(ARRAY[ROW(1, ROW(2), ARRAY[ROW(3)], ROW(ROW(4))), ROW(2, ROW(3), ARRAY[ROW(4)], ROW(ROW(5)))]) AS q(a int, b record, c record[], d record)", "1|t|t|t;2|f|f|f");
    try fails("SELECT * FROM unnest(ARRAY[ROW(1, 2)]) AS q(a int)", error.TypeMismatch);
    try fails("SELECT * FROM unnest(ARRAY[ROW(1, 2)]) AS q(a int, b text)", error.TypeMismatch);
    try fails("SELECT * FROM unnest(ARRAY[1, 2]) AS q(a int)", error.Syntax);
    try run("CREATE TYPE arr_pt AS (x INT, y TEXT)");
    try expect("SELECT ARRAY[ROW(1,'a')::arr_pt, ROW(2,'b c')::arr_pt]", "{\"(1,a)\",\"(2,\\\"b c\\\")\"}");
    try expect("SELECT pg_typeof(ARRAY[ROW(1,'a')::arr_pt])", "arr_pt[]");
    try expect("SELECT ARRAY[ROW(1,'a')]", "{\"(1,a)\"}");
    try expect("SELECT pg_typeof(ARRAY[ROW(1,'a')])", "record[]");
    try expect("SELECT '{\"(1,a)\",\"(2,\\\"b c\\\")\"}'::arr_pt[]", "{\"(1,a)\",\"(2,\\\"b c\\\")\"}");
    try expect("SELECT ('{\"(1,a)\",\"(2,b)\"}'::arr_pt[])[2]", "(2,b)");
    try expect("SELECT (('{\"(1,a)\",\"(2,b)\"}'::arr_pt[])[2]).y", "b");
    try expect("SELECT * FROM unnest('{\"(1,a)\",\"(2,b)\"}'::arr_pt[])", "1|a;2|b");
    try expect("SELECT unnest('{\"(1,a)\",\"(2,b)\"}'::arr_pt[])", "(1,a);(2,b)");
    try expect("SELECT * FROM unnest('{\"(1,a)\",\"(2,b)\"}'::arr_pt[]) WITH ORDINALITY", "1|a|1;2|b|2");
    try expect("SELECT u.x FROM unnest('{\"(1,a)\",\"(2,b)\"}'::arr_pt[]) u", "1;2");
    try run("CREATE TABLE arr_ta(id INT, ps arr_pt[])");
    try run("INSERT INTO arr_ta VALUES (1, ARRAY[ROW(1,'a')::arr_pt, NULL]), (2, '{\"(3,c)\"}'), (3, '{}'), (4, NULL)");
    try expect("SELECT * FROM arr_ta ORDER BY id", "1|{\"(1,a)\",NULL};2|{\"(3,c)\"};3|{};4|NULL");
    try expect("SELECT id, ps[1], (ps[1]).x, array_length(ps, 1), cardinality(ps) FROM arr_ta ORDER BY id", "1|(1,a)|1|2|2;2|(3,c)|3|1|1;3|NULL|NULL|NULL|0;4|NULL|NULL|NULL|NULL");
    try expect("SELECT array_agg(p ORDER BY (p).x) FROM (SELECT unnest(ps) AS p FROM arr_ta) s", "{\"(1,a)\",\"(3,c)\",NULL}");
    try expect("SELECT array_agg(t ORDER BY id) FROM arr_ta t", "{\"(1,\\\"{\\\"\\\"(1,a)\\\"\\\",NULL}\\\")\",\"(2,\\\"{\\\"\\\"(3,c)\\\"\\\"}\\\")\",\"(3,{})\",\"(4,)\"}");
    try expect("SELECT pg_typeof(array_agg(t)) FROM arr_ta t", "arr_ta[]");
    try expect("SELECT ARRAY[ROW(1,'a')::arr_pt] = ARRAY[ROW(1,'a')::arr_pt], ARRAY[ROW(1,'a')::arr_pt] < ARRAY[ROW(1,'b')::arr_pt]", "t|t");
    try expect("SELECT ROW(1,'a')::arr_pt = ANY(ARRAY[ROW(1,'a')::arr_pt])", "t");
    try expect("SELECT attname, atttypid = '_arr_pt'::regtype, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'arr_ta'::regclass AND attname = 'ps'", "ps|t|arr_pt[]");
    try expect("SELECT ARRAY[ROW(ROW(1,'a')::arr_pt, 2)]", "{\"(\\\"(1,a)\\\",2)\"}");
    try expect("SELECT ROW(ARRAY[ROW(1,'a')::arr_pt], 3)", "(\"{\"\"(1,a)\"\"}\",3)");
    try expect("SELECT array_append(ARRAY[ROW(1,'a')::arr_pt], ROW(2,'b')::arr_pt)", "{\"(1,a)\",\"(2,b)\"}");
    try expect("SELECT ARRAY(SELECT ROW(g, 'v')::arr_pt FROM generate_series(1,2) g)", "{\"(1,v)\",\"(2,v)\"}");
    try expect("SELECT ARRAY(SELECT ROW(g, 'v') FROM generate_series(1,2) g)", "{\"(1,v)\",\"(2,v)\"}");
    try fails("SELECT '{\"(1,a)\"}'::record[]", error.UnsupportedStatement);
    try expect("SELECT ARRAY[ROW(1,'a')::arr_pt]::text", "{\"(1,a)\"}");
    try expect("SELECT ps::text FROM arr_ta WHERE id = 1", "{\"(1,a)\",NULL}");
    try expect("SELECT ARRAY[[ROW(1,'a')::arr_pt],[ROW(2,'b')::arr_pt]]", "{{\"(1,a)\"},{\"(2,b)\"}}");
    try run("UPDATE arr_ta SET ps[2] = ROW(9,'z') WHERE id = 1");
    try expect("SELECT ps FROM arr_ta WHERE id = 1", "{\"(1,a)\",\"(9,z)\"}");
    try run("CREATE TYPE apt AS (x INT, y TEXT)");
    try run("CREATE TABLE ata(id INT, ps apt[])");
    try run("INSERT INTO ata VALUES (1, ARRAY[ROW(1,'a')::apt, NULL]), (2, '{\"(3,c)\"}'), (3, '{}'), (4, NULL)");
    try fails("INSERT INTO ata VALUES (5, ARRAY[ROW(7,'g')])", error.TypeMismatch);
    try fails("INSERT INTO ata VALUES (7, ARRAY[ROW(1,'a')::apt]), (8, ARRAY[ROW(7,'g')])", error.TypeMismatch);
    try expect("SELECT * FROM ata ORDER BY id", "1|{\"(1,a)\",NULL};2|{\"(3,c)\"};3|{};4|NULL");
    try expect("SELECT column_name, data_type, udt_schema, udt_name FROM information_schema.columns WHERE table_name = 'ata' ORDER BY ordinal_position", "id|integer|pg_catalog|int4;ps|ARRAY|public|_apt");
    try expect("SELECT to_json(ARRAY[ROW(1,'a')::apt]), to_json(ps) FROM ata WHERE id = 1", "[{\"x\":1,\"y\":\"a\"}]|[{\"x\":1,\"y\":\"a\"},null]");
    try expect("SELECT ps[1] = ROW(1,'a')::apt FROM ata WHERE id = 1", "t");
    try expect("SELECT id FROM ata WHERE ROW(3,'c')::apt = ANY(ps)", "2");
    try expect("SELECT ps || ROW(9,'z')::apt FROM ata WHERE id = 2", "{\"(3,c)\",\"(9,z)\"}");
    try expect("SELECT array_length(ps, 1), cardinality(ps), array_dims(ps), array_ndims(ps) FROM ata WHERE id = 1", "2|2|[1:2]|1");
    try fails("DROP TYPE apt", error.DependentObjects);
    try fails("INSERT INTO ata VALUES (6, '{\"(1,2,3)\"}')", error.InvalidTextRepresentation);
    try fails("INSERT INTO ata VALUES (6, '{\"(x,a)\"}')", error.InvalidTextRepresentation);
    try fails("INSERT INTO ata VALUES (6, ARRAY[ROW(1,'a',3)])", error.TypeMismatch);
    try run("CREATE TYPE bpt AS (q INT)");
    try fails("INSERT INTO ata VALUES (6, ARRAY[ROW(1)::bpt])", error.TypeMismatch);
    try fails("SELECT ARRAY[ROW(1,'a')::apt, ROW(1)::bpt]", error.CannotCoerce);
    try fails("SELECT ARRAY[ROW(1,'a')::apt]::bpt[]", error.CannotCoerce);
    try expect("SELECT '{\"(1,a)\"}'::apt[] = '{\"(1,a)\"}'::apt[], '{\"(1,a)\"}'::apt[] < '{\"(1,b)\"}'::apt[]", "t|t");
    try run("UPDATE ata SET ps[2] = ROW(9,'z') WHERE id = 1");
    try expect("SELECT ps FROM ata WHERE id = 1", "{\"(1,a)\",\"(9,z)\"}");
    try run("UPDATE ata SET ps = array_append(ps, ROW(4,'d')::apt) WHERE id = 2");
    try expect("SELECT ps FROM ata WHERE id = 2", "{\"(3,c)\",\"(4,d)\"}");
    try run("CREATE TABLE atb(id INT, w ata)");
    try run("INSERT INTO atb SELECT 1, ata FROM ata WHERE id = 1");
    try expect("SELECT * FROM atb", "1|(1,\"{\"\"(1,a)\"\",\"\"(9,z)\"\"}\")");
    try run("CREATE TYPE cpt AS (inner_ apt, n INT)");
    try run("CREATE TABLE atc(id INT, cs cpt[])");
    try run("INSERT INTO atc VALUES (1, ARRAY[ROW(ROW(1,'a'),2)::cpt])");
    try expect("SELECT * FROM atc", "1|{\"(\\\"(1,a)\\\",2)\"}");
    try expect("SELECT ps FROM ata ORDER BY ps", "{};{\"(1,a)\",\"(9,z)\"};{\"(3,c)\",\"(4,d)\"};NULL");
    try expect("SELECT DISTINCT ps FROM ata ORDER BY 1", "{};{\"(1,a)\",\"(9,z)\"};{\"(3,c)\",\"(4,d)\"};NULL");
    try run("CREATE TABLE trow(a INT, b TEXT)");
    try run("CREATE TABLE tuse(r trow, rs trow[])");
    try expect("SELECT column_name, data_type, udt_schema, udt_name FROM information_schema.columns WHERE table_name = 'tuse' ORDER BY ordinal_position", "r|USER-DEFINED|public|trow;rs|ARRAY|public|_trow");
    try run("INSERT INTO tuse VALUES (ROW(1,'x'), ARRAY[ROW(2,'y')::trow])");
    try expect("SELECT * FROM tuse", "(1,x)|{\"(2,y)\"}");
    try expect("SELECT (rs[1]).b FROM tuse", "y");
    try fails("DROP TABLE trow", error.DependentObjects);
    try fails("DROP TYPE apt", error.DependentObjects);
    try sameState(&.{ "SELECT * FROM arr_ta ORDER BY id", "SELECT * FROM ata ORDER BY id", "SELECT * FROM tuse" });
}

// ---- arrays of records: change log and limits -------------------------------

/// An array of records travels as value tag 21 with element type 2249:
/// NULLs and tag-57 / tag-49 records, of the column's composite type. A
/// record's array field holds flat records only (no record-typed field in
/// its elements): storing one that does not is 0A000, where PostgreSQL
/// nests without limit, and replay refuses such bytes.
fn arrayCorruption() !void {
    var bytes: [4096]u8 = undefined;
    const element = try typeOid("arr_pt");
    const used = try captured("INSERT INTO arr_ta VALUES (20, ARRAY[ROW(5,'e')::arr_pt])", &bytes);
    const head = [_]u8{21} ++ le32(2249) ++ [_]u8{1} ++ le32(1) ++ le32(1);
    const at = find(bytes[0..used], &head) orelse return error.RecordTagMissing;
    // Its version (tag 58) comes first.
    const first = at + head.len + 6;
    try check(bytes[first - 6] == 58 and bytes[first] == 57);
    // The element's composite type must be the column's.
    const kept = bytes[first + 1 ..][0..4].*;
    bytes[first + 1 ..][0..4].* = le32(2249);
    try rejectRecord(bytes[0..used], error.ChangeRecordConflict);
    bytes[first + 1 ..][0..4].* = kept;
    try check(std.mem.eql(u8, &kept, &le32(element)));
    // A scalar array cannot hold a record.
    bytes[at + 1 ..][0..4].* = le32(23);
    try rejectRecord(bytes[0..used], error.InvalidChangeRecord);
    bytes[at + 1 ..][0..4].* = le32(2249);
    try replica.applyChangeRecord(bytes[0..used], &scratch);
    records_applied += 1;
    try sameState(&.{"SELECT id, ps FROM arr_ta ORDER BY id"});
    // A table storing an array of records with nested records, as a whole row.
    try run("CREATE TABLE atd(id INT, w atc)");
    try fails("INSERT INTO atd SELECT 1, atc FROM atc", error.UnsupportedStatement);
    try expectColumns("SELECT ps FROM arr_ta WHERE id = 20", "ps", &.{0}, "_arr_pt", "{\"(5,e)\"}");
}

// ---- ALTER TYPE on composite types ---------------------------------------------

/// ADD / DROP / ALTER / RENAME ATTRIBUTE, RENAME TO, OWNER TO and SET SCHEMA,
/// each a new catalog version replayed as ops 71 + 70.
fn alterTypes() !void {
    try run("CREATE TYPE at1 AS (x INT, y TEXT)");
    try run("ALTER TYPE at1 ADD ATTRIBUTE z NUMERIC(5,2)");
    try expect("SELECT attname, format_type(atttypid, atttypmod), attnum FROM pg_attribute WHERE attrelid = (SELECT typrelid FROM pg_type WHERE typname = 'at1') ORDER BY attnum", "x|integer|1;y|text|2;z|numeric(5,2)|3");
    try expect("SELECT ROW(1,'a',2.5)::at1", "(1,a,2.50)");
    try run("ALTER TYPE at1 DROP ATTRIBUTE y");
    try expect("SELECT ROW(1,2.5)::at1", "(1,2.50)");
    try run("ALTER TYPE at1 RENAME ATTRIBUTE x TO xx");
    try expect("SELECT (ROW(1,2.5)::at1).xx", "1");
    try run("ALTER TYPE at1 ALTER ATTRIBUTE xx TYPE BIGINT");
    try expect("SELECT pg_typeof((ROW(1,2.5)::at1).xx)", "bigint");
    try fails("ALTER TYPE at1 ADD ATTRIBUTE z INT", error.DuplicateColumn);
    try fails("ALTER TYPE at1 DROP ATTRIBUTE nosuch", error.ColumnNotFound);
    try run("ALTER TYPE at1 DROP ATTRIBUTE IF EXISTS nosuch");
    try fails("ALTER TYPE at1 RENAME ATTRIBUTE nosuch TO q", error.ColumnNotFound);
    try fails("ALTER TYPE at1 RENAME ATTRIBUTE xx TO z", error.DuplicateColumn);
    try run("ALTER TYPE at1 ADD ATTRIBUTE a INT, ADD ATTRIBUTE b TEXT");
    try expect("SELECT ROW(1,2.5,3,'b')::at1", "(1,2.50,3,b)");
    try fails("ALTER TYPE at1 ADD ATTRIBUTE c INT, DROP ATTRIBUTE c", error.ColumnNotFound);
    try expect("SELECT ROW(1,2.5,3,'b')::at1", "(1,2.50,3,b)");
    try fails("ALTER TYPE at1 ADD ATTRIBUTE d INT, ADD ATTRIBUTE d TEXT", error.DuplicateColumn);
    try expect("SELECT ROW(1,2.5,3,'b')::at1", "(1,2.50,3,b)");
    // A domain CHECK reading an attribute depends on it (domain.sql
    // comptype / dcomptype c1, PostgreSQL 18.7: 2BP01 for r, i drops).
    try run("CREATE TYPE atdom AS (r FLOAT8, i FLOAT8)");
    try run("CREATE DOMAIN datdom AS atdom");
    try run("ALTER DOMAIN datdom ADD CONSTRAINT c1 CHECK ((VALUE).r > 0)");
    // Its operators must exist over the attribute's new type (42883).
    try fails("ALTER TYPE atdom ALTER ATTRIBUTE r TYPE VARCHAR", error.UndefinedFunction);
    var refused: DB.Result = .{};
    if (db.execute("ALTER TYPE atdom ALTER ATTRIBUTE r TYPE VARCHAR", &refused)) |_| return error.RecordContractFailed else |err|
        try same(db.errorReport(err).?.text(.message), "operator does not exist: character varying > double precision");
    try run("ALTER TYPE atdom ALTER ATTRIBUTE r TYPE BIGINT");
    try fails("ALTER TYPE atdom DROP ATTRIBUTE r", error.DependentObjects);
    try run("ALTER TYPE atdom DROP ATTRIBUTE i");
    try expect("SELECT ROW(2)::datdom", "(2)");
    try run("DROP DOMAIN datdom");
    try run("DROP TYPE atdom");
    try run("ALTER TYPE at1 ALTER ATTRIBUTE b SET DATA TYPE VARCHAR(5) RESTRICT");
    try expect("SELECT pg_typeof((ROW(1,2.5,3,'b')::at1).b)", "character varying");
    try run("CREATE TABLE att(id INT, v at1)");
    try run("INSERT INTO att VALUES (1, ROW(1,2.5,3,'b'))");
    try fails("ALTER TYPE at1 ALTER ATTRIBUTE b TYPE TEXT", error.UnsupportedStatement);
    // Stored values are read with the attributes the type has now.
    try run("ALTER TYPE at1 ADD ATTRIBUTE e INT");
    try expect("SELECT v FROM att", "(1,2.50,3,b,)");
    try run("ALTER TYPE at1 DROP ATTRIBUTE a");
    try run("ALTER TYPE at1 RENAME ATTRIBUTE b TO bb");
    try expect("SELECT (v).bb FROM att", "b");
    try run("ALTER TYPE at1 RENAME TO at2");
    try expect("SELECT pg_typeof(v) FROM att", "at2");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('at1', '_at1', 'at2', '_at2') ORDER BY 1", "_at2;at2");
    try run("DROP ROLE IF EXISTS rec_at_owner");
    try run("CREATE ROLE rec_at_owner");
    try run("ALTER TYPE at2 OWNER TO rec_at_owner");
    try expect("SELECT typowner = (SELECT oid FROM pg_roles WHERE rolname = 'rec_at_owner') FROM pg_type WHERE typname = 'at2'", "t");
    try run("CREATE SCHEMA ats");
    try run("ALTER TYPE at2 SET SCHEMA ats");
    try expect("SELECT typname, typnamespace = 'ats'::regnamespace FROM pg_type WHERE typname IN ('at2', '_at2') ORDER BY typname", "_at2|t;at2|t");
    try expect("SELECT pg_typeof(v) FROM att", "ats.at2");
    try expect("SELECT v FROM att", "(1,2.50,b,)");
    try run("CREATE TYPE at4 AS (q INT)");
    try run("CREATE FUNCTION at4f(a at4) RETURNS INT LANGUAGE SQL AS $$SELECT a.q$$");
    try run("ALTER TYPE at4 ADD ATTRIBUTE r INT");
    try expect("SELECT at4f(ROW(1,2)::at4)", "1");
    try run("ALTER TYPE at4 ALTER ATTRIBUTE q TYPE TEXT");
    try fails("ALTER TYPE nosuch ADD ATTRIBUTE r INT", error.TableNotFound);
    try fails("ALTER TYPE nosuch RENAME TO x", error.UndefinedObject);
    try run("CREATE TYPE at6 AS (q INT)");
    try fails("ALTER TYPE at4 RENAME TO at6", error.TableExists);
    try fails("ALTER TYPE at4 RENAME TO at4", error.TableExists);
    try run("CREATE TABLE at_tab(a INT)");
    try fails("ALTER TYPE at_tab ADD ATTRIBUTE r INT", error.WrongObjectType);
    try fails("ALTER TYPE at4 RENAME TO at_tab", error.TableExists);
    try fails("ALTER TYPE at4 ADD ATTRIBUTE s at4", error.InvalidTableDefinition);
    try run("CREATE TYPE at5 AS (p at4)");
    try fails("ALTER TYPE at4 ADD ATTRIBUTE t at5", error.InvalidTableDefinition);
    try fails("ALTER TYPE at4 ADD ATTRIBUTE ts at5[]", error.InvalidTableDefinition);
    try run("ALTER TYPE at4 ADD ATTRIBUTE u at6[]");
    try expect("SELECT ROW('1',2,ARRAY[ROW(3)::at6])::at4", "(1,2,\"{(3)}\")");
    try run("ALTER TYPE at4 DROP ATTRIBUTE q, DROP ATTRIBUTE r, DROP ATTRIBUTE u");
    try expect("SELECT ROW()::at4", "()");
    try run("DROP TYPE at5");
    try fails("ALTER TYPE at4 OWNER TO PUBLIC", error.UndefinedObject);
    try fails("ALTER TYPE at4 OWNER TO nosuch_role", error.UndefinedObject);
    try fails("ALTER TYPE at4 SET SCHEMA nosuch_schema", error.UndefinedSchema);
    try run("CREATE TYPE ats.at4 AS (z INT)");
    try fails("ALTER TYPE at4 SET SCHEMA ats", error.DuplicateObject);
    try expect("SELECT attribute_name, data_type, attribute_udt_name FROM information_schema.attributes WHERE udt_name = 'at4' ORDER BY ordinal_position", "z|integer|int4");
    try run("CREATE TYPE at7 AS (w at6, ws at6[], n INT)");
    try expect("SELECT attribute_name, data_type, attribute_udt_schema, attribute_udt_name, ordinal_position FROM information_schema.attributes WHERE udt_name = 'at7' ORDER BY ordinal_position", "w|USER-DEFINED|public|at6|1;ws|ARRAY|public|_at6|2;n|integer|pg_catalog|int4|3");
    try expect("SELECT attname, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = (SELECT typrelid FROM pg_type WHERE typname = 'at7') ORDER BY attnum", "w|at6;ws|at6[];n|integer");
    // ALTER TYPE ... CASCADE alters the typed tables and, through them,
    // their inheritance children (alter_table.sql test_type2, PostgreSQL
    // 18.7: test_tbl2 and test_tbl2_subclass end with aa integer, c text).
    try run("CREATE TYPE att2 AS (a INT, b TEXT)");
    try run("CREATE TABLE att2_tbl OF att2");
    try run("CREATE TABLE att2_sub () INHERITS (att2_tbl)");
    try run("INSERT INTO att2_tbl VALUES (1, 'x')");
    try fails("ALTER TYPE att2 ADD ATTRIBUTE c TEXT", error.DependentObjects);
    try run("ALTER TYPE att2 ADD ATTRIBUTE c TEXT CASCADE");
    try expect("SELECT attname, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'att2_sub'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum", "a|integer;b|text;c|text");
    try run("ALTER TYPE att2 ALTER ATTRIBUTE b TYPE VARCHAR CASCADE");
    try expect("SELECT attname, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'att2_tbl'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum", "a|integer;b|character varying;c|text");
    try run("ALTER TYPE att2 DROP ATTRIBUTE b CASCADE");
    try run("ALTER TYPE att2 RENAME ATTRIBUTE a TO aa CASCADE");
    try expect("SELECT attname, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'att2_tbl'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum", "aa|integer;c|text");
    try expect("SELECT attname FROM pg_attribute WHERE attrelid = 'att2_sub'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum", "aa;c");
    try expect("SELECT * FROM att2_tbl", "1|NULL");
    try sameState(&.{ "SELECT * FROM att2_tbl", "SELECT attname FROM pg_attribute WHERE attrelid = 'att2_sub'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum" });
    try run("DROP TABLE att2_sub, att2_tbl");
    try run("DROP TYPE att2");
    try sameState(&.{ "SELECT v, pg_typeof(v) FROM att", "SELECT ROW()::at4", "SELECT typname, typnamespace = 'ats'::regnamespace FROM pg_type WHERE typname IN ('at2', '_at2') ORDER BY typname" });
}

/// DROP ATTRIBUTE's dependents (alter_table.sql test_typex, PostgreSQL
/// 18.7): expressions that select the attribute refuse the drop (2BP01, one
/// DETAIL line each) or go with it under CASCADE. The others stay.
fn attributeDependents() !void {
    try run("CREATE TYPE adx AS (a INT, b TEXT, c INT)");
    try run("CREATE TABLE adt(x INT, y adx CHECK ((y).a > 0), CONSTRAINT adt_b CHECK ((y).b <> 'no'))");
    try run("INSERT INTO adt VALUES (1, ROW(1,'one',10))");
    try fails("INSERT INTO adt VALUES (2, ROW(-1,'two',20))", error.CheckViolation);
    var refused: DB.Result = .{};
    if (db.execute("ALTER TYPE adx DROP ATTRIBUTE a", &refused)) |_| return error.RecordContractFailed else |err| {
        try check(err == error.DependentObjects);
        const report = db.errorReport(err).?;
        try same(report.text(.message), "cannot drop column a of composite type adx because other objects depend on it");
        try same(report.text(.detail), "constraint adt_y_check on table adt depends on column a of composite type adx");
        try same(report.text(.hint), "Use DROP ... CASCADE to drop the dependent objects too.");
    }
    try expect("SELECT (y).a FROM adt", "1");
    try run("ALTER TYPE adx DROP ATTRIBUTE a CASCADE");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'adt'::regclass", "adt_b");
    try run("INSERT INTO adt VALUES (2, ROW('two',20))");
    try fails("INSERT INTO adt VALUES (3, ROW('no',30))", error.CheckViolation);
    try expect("SELECT x, y FROM adt ORDER BY x", "1|(one,10);2|(two,20)");
    // A view and an inherited CHECK; two attributes dropped at once.
    try run("CREATE TABLE adc () INHERITS (adt)");
    try run("CREATE VIEW adv AS SELECT x, (y).c FROM adt");
    try fails("ALTER TYPE adx DROP ATTRIBUTE c", error.DependentObjects);
    try fails("ALTER TYPE adx DROP ATTRIBUTE b, DROP ATTRIBUTE c CASCADE", error.DependentObjects);
    try expect("SELECT * FROM adv ORDER BY x", "1|10;2|20");
    try run("ALTER TYPE adx ADD ATTRIBUTE d INT");
    try run("ALTER TYPE adx DROP ATTRIBUTE b CASCADE, DROP ATTRIBUTE c CASCADE");
    try expect("SELECT count(*) FROM pg_constraint WHERE conrelid IN ('adt'::regclass, 'adc'::regclass)", "0");
    try expect("SELECT count(*) FROM pg_class WHERE relname = 'adv'", "0");
    try run("INSERT INTO adc VALUES (4, ROW(4))");
    try expect("SELECT x, y FROM adt ORDER BY x", "1|();2|();4|(4)");
    try sameState(&.{ "SELECT x, y FROM adt ORDER BY x", "SELECT count(*) FROM pg_constraint WHERE conrelid IN ('adt'::regclass, 'adc'::regclass)", "SELECT count(*) FROM pg_class WHERE relname = 'adv'" });
    try run("DROP TABLE adc, adt");
    try run("DROP TYPE adx");
    // A domain's CHECK goes with the attribute too; the domain stays.
    try run("CREATE TYPE adx AS (r INT, i INT)");
    try run("CREATE DOMAIN adom AS adx CONSTRAINT c1 CHECK ((VALUE).i > 0)");
    try fails("ALTER TYPE adx DROP ATTRIBUTE r CASCADE, DROP ATTRIBUTE i", error.DependentObjects);
    try run("ALTER TYPE adx DROP ATTRIBUTE i CASCADE");
    try expect("SELECT ROW(-1)::adom", "(-1)");
    try run("DROP DOMAIN adom");
    try run("DROP TYPE adx");
}

// ---- row types in information_schema -------------------------------------------

/// Table row types in udt_privileges (the owner's and PUBLIC's USAGE), not in
/// user_defined_types or attributes (relkind c only); routines name them.
fn rowTypeCatalog() !void {
    try run("CREATE TABLE ut(a INT)");
    try run("CREATE TYPE uc AS (q INT)");
    try expect("SELECT udt_name, privilege_type, is_grantable FROM information_schema.udt_privileges WHERE udt_name IN ('ut', 'uc') ORDER BY 1, 2, 3", "uc|TYPE USAGE|NO;uc|TYPE USAGE|YES;ut|TYPE USAGE|NO;ut|TYPE USAGE|YES");
    try expect("SELECT user_defined_type_name FROM information_schema.user_defined_types WHERE user_defined_type_name IN ('ut', 'uc') ORDER BY 1", "uc");
    try fails("SELECT udt_name, attribute_name FROM information_schema.attributes WHERE udt_name IN ('ut', 'uc') ORDER BY 1, 2, 3", error.InvalidColumnReference);
    try expect("SELECT object_name, object_type, privilege_type FROM information_schema.usage_privileges WHERE object_name IN ('ut', 'uc') ORDER BY 1", "");
    try expect("SELECT data_type, udt_name FROM information_schema.routines WHERE routine_name = 'utf'", "");
    try run("CREATE FUNCTION utf(r ut) RETURNS ut LANGUAGE SQL AS $$SELECT r$$");
    try expect("SELECT data_type, type_udt_schema, type_udt_name FROM information_schema.routines WHERE routine_name = 'utf'", "USER-DEFINED|public|ut");
    try expect("SELECT has_type_privilege('ut', 'USAGE'), has_type_privilege('_ut', 'USAGE')", "t|t");
    try sameState(&.{ "SELECT udt_name, privilege_type, is_grantable FROM information_schema.udt_privileges WHERE udt_name IN ('ut', 'uc') ORDER BY 1, 2, 3" });
}

fn contract() !void {
    try rowTypes();
    try tableTypeUses();
    try variables();
    try compositeResults();
    try nestedRecords();
    try nestedCorruption();
    try recordOperators();
    try imageIndex();
    try limits();
    try compositeArrays();
    try arrayCorruption();
    try alterTypes();
    try attributeDependents();
    try rowTypeCatalog();
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    contract() catch |err| {
        std.debug.print("records contract stopped after {d} assertions\n", .{assertions});
        return err;
    };
    std.debug.print("{{\"suite\":\"sql-records\",\"pass\":true,\"assertions\":{d},\"records_replayed\":{d}}}\n", .{ assertions, records_applied });
}
