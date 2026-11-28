//! Domain-routines lane contracts (conformance lane B11, wave 6): domain
//! and enum types in routine signatures and PL/pgSQL (S211). Arguments,
//! results, OUT / INOUT parameters, RETURNS SETOF and RETURNS TABLE
//! columns of domains, enums and arrays of them (pg_proc keeps their
//! OIDs); calls coerce to the domain with its constraints, resolve
//! overloads as func_get_detail, report the domain's base type and typmod
//! on the wire and name the domain in pg_typeof; PL/pgSQL variables of
//! domain and enum type (DECLARE, %TYPE) pass the domain on every
//! assignment; DROP DOMAIN / DROP TYPE lists dependent routines (2BP01)
//! and CASCADE drops them; USAGE on the types at CREATE. Every expectation
//! was checked against native PostgreSQL 18.7; every committed record is
//! replayed on a replica that must answer every probe like the primary,
//! and crafted records are rejected before anything applies.
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");

const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 256, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 8, .schemas = 8, .expr_nodes = 2048, .catalog_objects = 160, .object_text_bytes = 256,
    .work_rows = 1024, .result_rows = 64, .routines = 96, .routine_variables = 32, .casts = 8 });
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var crafted: [65536]u8 = undefined;
var records_applied: usize = 0;
var store: Store = .{};
var output: [Session.responseCapacity()]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("domain-routines contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.DomainRoutinesContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render(target: *DB, result: *const DB.Result) ![]const u8 {
    target.installOutputHooks();
    const session = target.routineSession();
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
            const cell = &result.rows[row].cells[column];
            // regclass / regprocedure and other OID columns print as names.
            var nominal_buffer: [512]u8 = undefined;
            const nominal = if (cell.* == .null_value) null else try result.formatNominalTextIn(column, cell, session, &nominal_buffer);
            const text = if (cell.* == .null_value) "NULL" else if (nominal) |used| nominal_buffer[0..used] else try DB.Io.format(cell, false, session, &cell_buffer);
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
    return render(target, &result);
}

/// The primary and the replica both answer `wanted`.
fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
    try same(try query(&replica, source), wanted);
}

/// Autocommit on the primary; its change record is applied to the replica.
fn run(source: []const u8) !void {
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
}

/// A session statement (SET ROLE) on the primary and the replica.
fn sessionStatement(source: []const u8) !void {
    try run(source);
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    try replica.execute(source, &result);
}

/// The autocommit statement fails with `wanted` and writes nothing.
fn rejects(source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0);
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0);
}

/// Every probe answers identically on the primary and the replay.
fn sameState(probes: []const []const u8) !void {
    for (probes) |probe| {
        const left = try query(&db, probe);
        var copy: [16384]u8 = undefined;
        @memcpy(copy[0..left.len], left);
        const right = try query(&replica, probe);
        if (!std.mem.eql(u8, copy[0..left.len], right)) std.debug.print("replay differs: {s}\n  primary {s}\n  replica {s}\n", .{ probe, copy[0..left.len], right });
        try check(std.mem.eql(u8, copy[0..left.len], right));
    }
    try check(db.oid_counter == replica.oid_counter);
}

fn reset() void {
    db = .{};
    replica = .{};
}

const routine_probe = "SELECT proname, pg_get_function_arguments(oid), pg_get_function_result(oid) FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY proname, 2";

// ---- signatures ------------------------------------------------------------

/// Signatures (native PostgreSQL 18.7): domain, enum and array types as
/// arguments, results, OUT / INOUT parameters, SETOF and TABLE columns;
/// pg_proc keeps the type OIDs; pg_get_function_* and information_schema
/// name them; OUT parameters decide the result type (42P13); a SQL body's
/// final column must convert by assignment (42P13; an untyped literal is
/// text); a constant enum DEFAULT is read at CREATE (22P02).
fn signatures() !void {
    reset();
    try run("CREATE DOMAIN money2 AS NUMERIC(10,2)");
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE DOMAIN nn AS TEXT NOT NULL");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE FUNCTION int_to_money2(i INT) RETURNS money2 LANGUAGE SQL AS $$SELECT (i / 100.0)::money2$$");
    try run("CREATE FUNCTION dbl(x posint) RETURNS posint LANGUAGE SQL AS $$SELECT x * 2$$");
    try run("CREATE FUNCTION up(m mood) RETURNS mood LANGUAGE SQL AS $$SELECT m$$");
    try run("CREATE FUNCTION o1(x int, OUT r posint) LANGUAGE SQL AS $$SELECT x$$");
    try run("CREATE FUNCTION o2(x int, OUT r posint, OUT m mood) LANGUAGE SQL AS $$SELECT x, 'ok'::mood$$");
    try run("CREATE FUNCTION o3(INOUT x posint) LANGUAGE SQL AS $$SELECT x + 1$$");
    try run("CREATE FUNCTION o4(x int, OUT r posint) RETURNS posint LANGUAGE SQL AS $$SELECT x$$");
    try run("CREATE FUNCTION s1(n int) RETURNS SETOF posint LANGUAGE SQL AS $$SELECT generate_series(n, 3)$$");
    try run("CREATE FUNCTION s2(n int) RETURNS TABLE (a posint, m mood) LANGUAGE SQL AS $$SELECT n, 'happy'::mood$$");
    try run("CREATE PROCEDURE pr1(x posint, INOUT y mood) LANGUAGE plpgsql AS $$BEGIN y := 'happy'; END$$");
    try expect("SELECT proname, prorettype = (SELECT oid FROM pg_type WHERE typname = 'posint'), proargtypes[0] = (SELECT oid FROM pg_type WHERE typname = 'posint') FROM pg_proc WHERE proname = 'dbl'", "dbl|t|t");
    try expect("SELECT proname, prorettype = (SELECT oid FROM pg_type WHERE typname = 'mood'), proargtypes[0] = (SELECT oid FROM pg_type WHERE typname = 'mood') FROM pg_proc WHERE proname = 'up'", "up|t|t");
    try expect("SELECT proname, prorettype = (SELECT oid FROM pg_type WHERE typname = 'money2') FROM pg_proc WHERE proname = 'int_to_money2'", "int_to_money2|t");
    try expect("SELECT proname, proretset, prorettype = (SELECT oid FROM pg_type WHERE typname = 'posint') FROM pg_proc WHERE proname IN ('o1', 'o3', 'o4', 's1') ORDER BY proname", "o1|f|t;o3|f|t;o4|f|t;s1|t|t");
    try expect("SELECT pg_get_function_arguments(oid), pg_get_function_result(oid), pg_get_function_identity_arguments(oid) FROM pg_proc WHERE proname IN ('dbl', 'up', 'o1', 'o2', 'o3', 's1', 's2', 'pr1') ORDER BY proname", "x posint|posint|x posint;x integer, OUT r posint|posint|x integer, OUT r posint;x integer, OUT r posint, OUT m mood|record|x integer, OUT r posint, OUT m mood;INOUT x posint|posint|INOUT x posint;IN x posint, INOUT y mood|NULL|IN x posint, INOUT y mood;n integer|SETOF posint|n integer;n integer|TABLE(a posint, m mood)|n integer;m mood|mood|m mood");
    try expect("SELECT routine_name, data_type, type_udt_schema, type_udt_name FROM information_schema.routines WHERE routine_schema = 'public' AND routine_name IN ('dbl', 'up', 'int_to_money2', 's1') ORDER BY routine_name", "dbl|USER-DEFINED|public|posint;int_to_money2|USER-DEFINED|public|money2;s1|USER-DEFINED|public|posint;up|USER-DEFINED|public|mood");
    try expect("SELECT p.parameter_name, p.parameter_mode, p.data_type, p.udt_name FROM information_schema.parameters p JOIN information_schema.routines r ON r.specific_name = p.specific_name WHERE r.routine_name IN ('dbl', 'o2', 'pr1') ORDER BY r.routine_name, p.ordinal_position", "x|IN|USER-DEFINED|posint;x|IN|integer|int4;r|OUT|USER-DEFINED|posint;m|OUT|USER-DEFINED|mood;x|IN|USER-DEFINED|posint;y|INOUT|USER-DEFINED|mood");
    try rejects("CREATE FUNCTION o5(x int, OUT r posint) RETURNS int LANGUAGE SQL AS $$SELECT x$$", error.InvalidFunctionDefinition);
    try rejects("CREATE FUNCTION o6(x int, OUT r posint, OUT s mood) RETURNS posint LANGUAGE SQL AS $$SELECT x, 'ok'::mood$$", error.InvalidFunctionDefinition);
    try rejects("CREATE FUNCTION bad1(x nosuch) RETURNS int LANGUAGE SQL AS $$SELECT 1$$", error.UndefinedObject);
    try rejects("CREATE FUNCTION bad2() RETURNS nosuch LANGUAGE SQL AS $$SELECT 1$$", error.UndefinedObject);
    try rejects("CREATE FUNCTION lbl2(t text) RETURNS mood LANGUAGE SQL AS $$SELECT t$$", error.InvalidFunctionDefinition);
    try rejects("CREATE FUNCTION u1() RETURNS mood LANGUAGE SQL AS $$SELECT 'ok'$$", error.InvalidFunctionDefinition);
    try rejects("CREATE FUNCTION r2() RETURNS posint LANGUAGE SQL AS $$SELECT 'x'::text$$", error.InvalidFunctionDefinition);
    try rejects("CREATE FUNCTION r5() RETURNS posint LANGUAGE SQL AS $$SELECT NULL$$", error.InvalidFunctionDefinition);
    try run("CREATE FUNCTION r6() RETURNS nn LANGUAGE SQL AS $$SELECT NULL$$");
    try run("CREATE FUNCTION r9() RETURNS posint LANGUAGE SQL AS $$SELECT 5::bigint$$");
    try rejects("CREATE FUNCTION o7(OUT a posint) LANGUAGE SQL AS $$SELECT '5'$$", error.InvalidFunctionDefinition);
    try rejects("CREATE FUNCTION d2(m mood DEFAULT 'bad') RETURNS mood LANGUAGE SQL AS $$SELECT m$$", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION d1(x posint DEFAULT 0) RETURNS int LANGUAGE SQL AS $$SELECT x$$");
    try run("CREATE FUNCTION f_dup(x posint) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try run("CREATE FUNCTION f_dup(x int) RETURNS int LANGUAGE SQL AS $$SELECT 2$$");
    try rejects("CREATE FUNCTION f_dup(x posint) RETURNS int LANGUAGE SQL AS $$SELECT 3$$", error.DuplicateFunction);
    try run("CREATE OR REPLACE FUNCTION f_dup(x posint) RETURNS int LANGUAGE SQL AS $$SELECT 4$$");
    try rejects("CREATE OR REPLACE FUNCTION dbl(x posint) RETURNS int LANGUAGE SQL AS $$SELECT x$$", error.InvalidFunctionDefinition);
    try expect("SELECT f_dup(5), f_dup(5::posint)", "2|4");
    try run("DROP FUNCTION f_dup(posint)");
    try rejects("DROP FUNCTION f_dup(nosuch)", error.UndefinedObject);
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'f_dup'", "1");
    try run("CREATE SCHEMA s");
    try run("CREATE DOMAIN s.sd AS TEXT CHECK (VALUE <> '')");
    try run("CREATE FUNCTION pubf(x s.sd) RETURNS s.sd LANGUAGE SQL AS $$SELECT x$$");
    try expect("SELECT pg_get_function_arguments(oid), pg_get_function_result(oid) FROM pg_proc WHERE proname = 'pubf'", "x s.sd|s.sd");
    try expect("SELECT routine_name, type_udt_schema, type_udt_name FROM information_schema.routines WHERE routine_name = 'pubf'", "pubf|s|sd");
    try run("CREATE FUNCTION fa(ms mood[]) RETURNS int LANGUAGE SQL AS $$SELECT array_length(ms, 1)$$");
    try run("CREATE FUNCTION fb(ps posint[]) RETURNS posint[] LANGUAGE SQL AS $$SELECT ps$$");
    try run("CREATE FUNCTION fc(ms _mood) RETURNS int LANGUAGE SQL AS $$SELECT 2$$");
    try expect("SELECT pg_get_function_arguments(oid), pg_get_function_result(oid) FROM pg_proc WHERE proname IN ('fa', 'fb', 'fc') ORDER BY proname", "ms mood[]|integer;ps posint[]|posint[];ms mood[]|integer");
    try expect("SELECT p.parameter_name, p.data_type, p.udt_name FROM information_schema.parameters p JOIN information_schema.routines r ON r.specific_name = p.specific_name WHERE r.routine_name IN ('fa', 'fb') ORDER BY r.routine_name", "ms|ARRAY|_mood;ps|ARRAY|_posint");
    try expect("SELECT routine_name, data_type, type_udt_name FROM information_schema.routines WHERE routine_name = 'fb'", "fb|ARRAY|_posint");
    try sameState(&.{ "SELECT typname, typtype FROM pg_type WHERE typname IN ('money2', 'posint', 'nn', 'mood', 'sd') ORDER BY typname", routine_probe });
}

// ---- calls -----------------------------------------------------------------

/// Calls (native PostgreSQL 18.7): arguments and results pass CoerceToDomain
/// (23514 / 23502; typmods round), literals read as the domain's base type
/// or the enum's labels (22P02), overloads resolve as func_get_detail (an
/// exact domain match first; a domain never counts as an exact type
/// otherwise: 42725), pg_typeof names the domain, STRICT and an empty SQL
/// result skip the check, FROM, SETOF, TABLE, OUT fields and arrays.
fn calls() !void {
    reset();
    try run("CREATE DOMAIN money2 AS NUMERIC(10,2)");
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE DOMAIN nn AS TEXT NOT NULL");
    try run("CREATE DOMAIN small AS posint CHECK (VALUE < 10)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE TYPE color AS ENUM ('red')");
    try run("CREATE DOMAIN dm AS mood CHECK (VALUE <> 'sad')");
    try run("CREATE TABLE t (a int)");
    try run("INSERT INTO t VALUES (2)");
    try run("CREATE FUNCTION int_to_money2(i INT) RETURNS money2 LANGUAGE SQL AS $$SELECT (i / 100.0)::money2$$");
    try expect("SELECT int_to_money2(12345), pg_typeof(int_to_money2(12345))", "123.45|money2");
    try expect("SELECT * FROM int_to_money2(-5)", "-0.05");
    try run("CREATE FUNCTION dbl(x posint) RETURNS posint LANGUAGE SQL AS $$SELECT x * 2$$");
    try expect("SELECT dbl(3), pg_typeof(dbl(3)), dbl(NULL), dbl('5')", "6|posint|NULL|10");
    try rejects("SELECT dbl(-1)", error.CheckViolation);
    try rejects("SELECT dbl(0)", error.CheckViolation);
    try rejects("SELECT dbl(5::bigint)", error.UndefinedFunction);
    try rejects("SELECT dbl(2.5)", error.UndefinedFunction);
    try expect("SELECT dbl(5::smallint), dbl(4::small)", "10|8");
    try expect("SELECT * FROM dbl(3)", "6");
    try run("CREATE FUNCTION neg(x INT) RETURNS posint LANGUAGE SQL AS $$SELECT -x$$");
    try expect("SELECT neg(-3)", "3");
    try rejects("SELECT neg(3)", error.CheckViolation);
    try run("CREATE FUNCTION mm(x money2) RETURNS numeric LANGUAGE SQL AS $$SELECT x$$");
    try expect("SELECT mm(1.234), mm('1.239'), mm(7)", "1.23|1.24|7.00");
    try rejects("SELECT mm(12345678901)", error.NumericValueOutOfRange);
    try run("CREATE FUNCTION sm(x small) RETURNS small LANGUAGE SQL AS $$SELECT x + 5$$");
    try expect("SELECT sm(4)", "9");
    try rejects("SELECT sm(5)", error.CheckViolation);
    try rejects("SELECT sm(0)", error.CheckViolation);
    try rejects("SELECT sm(10)", error.CheckViolation);
    try run("CREATE FUNCTION nnf(x nn) RETURNS text LANGUAGE SQL AS $$SELECT x$$");
    try expect("SELECT nnf('a')", "a");
    try rejects("SELECT nnf(NULL)", error.NotNullViolation);
    try run("CREATE FUNCTION nnr(x text) RETURNS nn LANGUAGE SQL AS $$SELECT x$$");
    try rejects("SELECT nnr(NULL)", error.NotNullViolation);
    try run("CREATE FUNCTION nnr2(x text) RETURNS nn LANGUAGE SQL STRICT AS $$SELECT x$$");
    try expect("SELECT nnr2(NULL)", "NULL");
    try run("CREATE FUNCTION r6() RETURNS nn LANGUAGE SQL AS $$SELECT NULL$$");
    try rejects("SELECT r6()", error.NotNullViolation);
    try run("CREATE FUNCTION r7() RETURNS nn LANGUAGE SQL AS $$SELECT 'a' WHERE false$$");
    try expect("SELECT r7()", "NULL");
    try run("CREATE FUNCTION r1() RETURNS posint LANGUAGE SQL AS $$SELECT 1.6$$");
    try run("CREATE FUNCTION r4() RETURNS money2 LANGUAGE SQL AS $$SELECT 5$$");
    try run("CREATE FUNCTION r9() RETURNS posint LANGUAGE SQL AS $$SELECT 5000000000::bigint$$");
    try expect("SELECT r1(), r4()", "2|5.00");
    try rejects("SELECT r9()", error.IntegerOverflow);
    try run("CREATE FUNCTION ft() RETURNS posint LANGUAGE SQL AS $$SELECT a - 2 FROM t$$");
    try rejects("SELECT ft()", error.CheckViolation);
    try run("CREATE FUNCTION ft2(x posint) RETURNS int LANGUAGE SQL AS $$SELECT a + x FROM t$$");
    try expect("SELECT ft2(3)", "5");
    try rejects("SELECT ft2(0)", error.CheckViolation);
    try run("CREATE FUNCTION two(x posint) RETURNS posint LANGUAGE SQL AS $$SELECT 1; SELECT x - 1$$");
    try expect("SELECT two(5)", "4");
    try rejects("SELECT two(1)", error.CheckViolation);
    try run("CREATE FUNCTION d1(x posint DEFAULT 0) RETURNS int LANGUAGE SQL AS $$SELECT x$$");
    try expect("SELECT d1(4)", "4");
    try rejects("SELECT d1()", error.CheckViolation);
    try run("CREATE FUNCTION d3(m mood DEFAULT 'ok') RETURNS mood LANGUAGE SQL AS $$SELECT m$$");
    try expect("SELECT d3(), d3('sad')", "ok|sad");
    try run("CREATE FUNCTION ov(x int) RETURNS text LANGUAGE SQL AS $$SELECT 'int'$$");
    try run("CREATE FUNCTION ov(x posint) RETURNS text LANGUAGE SQL AS $$SELECT 'posint'$$");
    try expect("SELECT ov(1), ov(1::posint), ov(1::small)", "int|posint|int");
    try rejects("SELECT ov('1')", error.AmbiguousFunction);
    try rejects("SELECT ov(1::smallint)", error.AmbiguousFunction);
    try run("CREATE FUNCTION ov2(x numeric) RETURNS text LANGUAGE SQL AS $$SELECT 'numeric'$$");
    try run("CREATE FUNCTION ov2(x money2) RETURNS text LANGUAGE SQL AS $$SELECT 'money2'$$");
    try expect("SELECT ov2(1.5), ov2(1.5::money2)", "numeric|money2");
    try rejects("SELECT ov2(1)", error.AmbiguousFunction);
    try rejects("SELECT ov2('1')", error.AmbiguousFunction);
    try run("CREATE FUNCTION ov3(x money2) RETURNS text LANGUAGE SQL AS $$SELECT 'money2'$$");
    try expect("SELECT ov3(1), ov3(1.555), ov3('2.5'), ov3(1::posint)", "money2|money2|money2|money2");
    try run("CREATE FUNCTION ov4(x text) RETURNS text LANGUAGE SQL AS $$SELECT 'text'$$");
    try run("CREATE FUNCTION ov4(x nn) RETURNS text LANGUAGE SQL AS $$SELECT 'nn'$$");
    try expect("SELECT ov4('a'), ov4('a'::nn), ov4('a'::text)", "text|nn|text");
    try run("CREATE FUNCTION ov5(m mood) RETURNS text LANGUAGE SQL AS $$SELECT 'mood'$$");
    try run("CREATE FUNCTION ov5(t text) RETURNS text LANGUAGE SQL AS $$SELECT 'text'$$");
    try expect("SELECT ov5('ok'), ov5('ok'::mood)", "text|mood");
    try run("CREATE FUNCTION up(m mood) RETURNS mood LANGUAGE SQL AS $$SELECT CASE m WHEN 'sad' THEN 'ok'::mood ELSE 'happy'::mood END$$");
    try expect("SELECT up('sad'), pg_typeof(up('sad')), up(NULL)", "ok|mood|happy");
    try rejects("SELECT up('bad')", error.InvalidTextRepresentation);
    try rejects("SELECT up('sad'::text)", error.UndefinedFunction);
    try rejects("SELECT up('red'::color)", error.UndefinedFunction);
    try expect("SELECT up(m) FROM (VALUES ('sad'::mood), ('happy'::mood)) v(m) ORDER BY 1 DESC", "happy;ok");
    try expect("SELECT max(up(m)), min(up(m)) FROM (VALUES ('sad'::mood), ('happy'::mood)) v(m)", "happy|ok");
    try expect("SELECT up('sad') < 'happy', up('ok') = 'happy'::mood, up('sad')::text, up('ok')::text::mood", "t|t|ok|happy");
    try rejects("SELECT up('ok')::color", error.CannotCoerce);
    try expect("SELECT x FROM up('ok') x", "happy");
    try run("CREATE FUNCTION lbl(t text) RETURNS mood LANGUAGE SQL AS $$SELECT t::mood$$");
    try expect("SELECT lbl('ok')", "ok");
    try rejects("SELECT lbl('nope')", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION fd(x dm) RETURNS dm LANGUAGE SQL AS $$SELECT x$$");
    try expect("SELECT fd('ok'), pg_typeof(fd('ok')), fd('ok'::mood), fd('ok'::dm)", "ok|dm|ok|ok");
    try rejects("SELECT fd('sad')", error.CheckViolation);
    try run("CREATE FUNCTION o1(x int, OUT r posint) LANGUAGE SQL AS $$SELECT x$$");
    try expect("SELECT o1(3), pg_typeof(o1(3))", "3|posint");
    try expect("SELECT * FROM o1(3)", "3");
    try rejects("SELECT o1(0)", error.CheckViolation);
    try run("CREATE FUNCTION o2(x int, OUT r posint, OUT m mood) LANGUAGE SQL AS $$SELECT x, 'ok'::mood$$");
    try expect("SELECT * FROM o2(4)", "4|ok");
    try expect("SELECT (o2(4)).m, pg_typeof((o2(4)).m), pg_typeof((o2(4)).r)", "ok|mood|posint");
    try expect("SELECT o2(4)", "(4,ok)");
    try rejects("SELECT * FROM o2(-4)", error.CheckViolation);
    try run("CREATE FUNCTION o3(INOUT x posint) LANGUAGE SQL AS $$SELECT x + 1$$");
    try expect("SELECT o3(1)", "2");
    try rejects("SELECT o3(0)", error.CheckViolation);
    try run("CREATE FUNCTION s1(n int) RETURNS SETOF posint LANGUAGE SQL AS $$SELECT generate_series(n, 3)$$");
    try expect("SELECT * FROM s1(1)", "1;2;3");
    try expect("SELECT s1(2)", "2;3");
    try expect("SELECT pg_typeof(s) FROM s1(3) s", "posint");
    try rejects("SELECT * FROM s1(0)", error.CheckViolation);
    try run("CREATE FUNCTION s2(n int) RETURNS TABLE (a posint, m mood) LANGUAGE SQL AS $$SELECT n, 'happy'::mood UNION ALL SELECT n + 1, 'sad'::mood$$");
    try expect("SELECT * FROM s2(1)", "1|happy;2|sad");
    try rejects("SELECT * FROM s2(0)", error.CheckViolation);
    try run("CREATE FUNCTION fa(ms mood[]) RETURNS int LANGUAGE SQL AS $$SELECT array_length(ms, 1)$$");
    try expect("SELECT fa(ARRAY['ok', 'sad']::mood[]), fa('{ok,sad}')", "2|2");
    try rejects("SELECT fa('{ok,bad}')", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION fb(ps posint[]) RETURNS posint[] LANGUAGE SQL AS $$SELECT ps$$");
    try expect("SELECT fb('{1,2}'), pg_typeof(fb('{1,2}'))", "{1,2}|posint[]");
    try rejects("SELECT fb('{1,0}')", error.CheckViolation);
    try rejects("SELECT fb(ARRAY[1,0])", error.CheckViolation);
    try run("CREATE FUNCTION fm(ms mood[]) RETURNS mood[] LANGUAGE SQL AS $$SELECT ms$$");
    try expect("SELECT fm('{happy,sad}'), pg_typeof(fm('{happy,sad}'))", "{happy,sad}|mood[]");
    try sameState(&.{ routine_probe });
}

// ---- plpgsql ---------------------------------------------------------------

/// PL/pgSQL (native PostgreSQL 18.7): variables of domain and enum type
/// (DECLARE, %TYPE of a domain column or variable, ALIAS) pass the domain
/// on every assignment (a NOT NULL domain without a default is 23502 at
/// block entry; the domain's DEFAULT is not used), RETURN / RETURN NEXT /
/// OUT parameters / RETURN QUERY (exact types, 42804), procedures' IN and
/// INOUT parameters and CALL from PL/pgSQL.
fn plpgsql() !void {
    reset();
    try run("CREATE DOMAIN money2 AS NUMERIC(10,2)");
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE DOMAIN nn AS TEXT NOT NULL");
    try run("CREATE DOMAIN pd AS INT DEFAULT 7 CHECK (VALUE < 100)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE TYPE color AS ENUM ('red', 'ok')");
    try run("CREATE TABLE t (a posint, b mood, c money2, i int)");
    try run("INSERT INTO t VALUES (3, 'ok', 1.5, 4)");
    try run("CREATE FUNCTION p1(a int) RETURNS posint LANGUAGE plpgsql AS $$DECLARE v posint; BEGIN v := a; RETURN v; END$$");
    try expect("SELECT p1(5), pg_typeof(p1(5))", "5|posint");
    try rejects("SELECT p1(-5)", error.CheckViolation);
    try run("CREATE FUNCTION p2() RETURNS int LANGUAGE plpgsql AS $$DECLARE v posint := 0; BEGIN RETURN v; END$$");
    try rejects("SELECT p2()", error.CheckViolation);
    try run("CREATE FUNCTION p3() RETURNS text LANGUAGE plpgsql AS $$DECLARE v nn; BEGIN RETURN coalesce(v, 'null'); END$$");
    try rejects("SELECT p3()", error.NotNullViolation);
    try run("CREATE FUNCTION p3b(x int) RETURNS text LANGUAGE plpgsql AS $$BEGIN IF x > 0 THEN DECLARE v nn; BEGIN RETURN 'inner'; END; END IF; RETURN 'outer'; END$$");
    try expect("SELECT p3b(0)", "outer");
    try rejects("SELECT p3b(1)", error.NotNullViolation);
    try run("CREATE FUNCTION p4() RETURNS text LANGUAGE plpgsql AS $$DECLARE v nn := 'x'; BEGIN v := NULL; RETURN v; END$$");
    try rejects("SELECT p4()", error.NotNullViolation);
    try run("CREATE FUNCTION p5() RETURNS int LANGUAGE plpgsql AS $$DECLARE v pd; BEGIN RETURN v; END$$");
    try expect("SELECT p5()", "NULL");
    try run("CREATE FUNCTION p5b() RETURNS int LANGUAGE plpgsql AS $$DECLARE v pd := 100; BEGIN RETURN v; END$$");
    try rejects("SELECT p5b()", error.CheckViolation);
    try run("CREATE FUNCTION p6() RETURNS text LANGUAGE plpgsql AS $$DECLARE v money2 := 1.235; BEGIN RETURN v::text || ' ' || pg_typeof(v); END$$");
    try expect("SELECT p6()", "1.24 money2");
    try run("CREATE FUNCTION p6b() RETURNS text LANGUAGE plpgsql AS $$DECLARE v money2; BEGIN v := 123456789; RETURN v; END$$");
    try rejects("SELECT p6b()", error.NumericValueOutOfRange);
    try run("CREATE FUNCTION p7() RETURNS mood LANGUAGE plpgsql AS $$DECLARE m mood := 'ok'; BEGIN IF m > 'sad' THEN RETURN 'happy'; END IF; RETURN m; END$$");
    try expect("SELECT p7(), pg_typeof(p7())", "happy|mood");
    try run("CREATE FUNCTION p8() RETURNS mood LANGUAGE plpgsql AS $$DECLARE m mood; BEGIN m := 'bad'; RETURN m; END$$");
    try rejects("SELECT p8()", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION p8b() RETURNS mood LANGUAGE plpgsql AS $$DECLARE m mood; c color := 'ok'; BEGIN m := c; RETURN m; END$$");
    try expect("SELECT p8b()", "ok");
    try run("CREATE FUNCTION p8c() RETURNS mood LANGUAGE plpgsql AS $$DECLARE m mood; c color := 'red'; BEGIN m := c; RETURN m; END$$");
    try rejects("SELECT p8c()", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION p8d() RETURNS text LANGUAGE plpgsql AS $$DECLARE m mood := 'happy'; BEGIN m := 'ok'::text; RETURN m || pg_typeof(m); END$$");
    try rejects("SELECT p8d()", error.UndefinedFunction);
    try run("CREATE FUNCTION p9() RETURNS posint LANGUAGE plpgsql AS $$BEGIN RETURN 0; END$$");
    try rejects("SELECT p9()", error.CheckViolation);
    try run("CREATE FUNCTION p9b() RETURNS posint LANGUAGE plpgsql AS $$BEGIN RETURN NULL; END$$");
    try expect("SELECT p9b()", "NULL");
    try run("CREATE FUNCTION p9c() RETURNS nn LANGUAGE plpgsql AS $$BEGIN RETURN NULL; END$$");
    try rejects("SELECT p9c()", error.NotNullViolation);
    try run("CREATE FUNCTION p10(x posint) RETURNS text LANGUAGE plpgsql AS $$BEGIN x := x - 1; RETURN x::text || pg_typeof(x); END$$");
    try expect("SELECT p10(2)", "1posint");
    try rejects("SELECT p10(1)", error.CheckViolation);
    try run("CREATE FUNCTION p11() RETURNS text LANGUAGE plpgsql AS $$DECLARE v t.a%TYPE; w t.b%TYPE; BEGIN v := 4; w := 'happy'; RETURN v::text || pg_typeof(v) || w || pg_typeof(w); END$$");
    try expect("SELECT p11()", "4posinthappymood");
    try run("CREATE FUNCTION p12() RETURNS text LANGUAGE plpgsql AS $$DECLARE v t.a%TYPE; BEGIN v := 0; RETURN v; END$$");
    try rejects("SELECT p12()", error.CheckViolation);
    try run("CREATE FUNCTION p13() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint NOT NULL := 1; w v%TYPE; BEGIN w := 5; RETURN pg_typeof(w)::text; END$$");
    try expect("SELECT p13()", "posint");
    try run("CREATE FUNCTION p13b() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint := 1; w v%TYPE; BEGIN w := -5; RETURN w; END$$");
    try rejects("SELECT p13b()", error.CheckViolation);
    try run("CREATE FUNCTION p13c() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint := 1; w ALIAS FOR v; BEGIN w := -5; RETURN w; END$$");
    try rejects("SELECT p13c()", error.CheckViolation);
    try run("CREATE FUNCTION p14() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint; BEGIN SELECT a INTO v FROM t; v := v * 0 + 9; RETURN v; END$$");
    try expect("SELECT p14()", "9");
    try run("CREATE FUNCTION p15() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint; BEGIN SELECT -1 INTO v; RETURN v; END$$");
    try rejects("SELECT p15()", error.CheckViolation);
    try run("CREATE FUNCTION p15b() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint; m mood; BEGIN SELECT a, b INTO v, m FROM t; RETURN v || m; END$$");
    try rejects("SELECT p15b()", error.UndefinedFunction);
    try run("CREATE FUNCTION p16() RETURNS mood LANGUAGE plpgsql AS $$DECLARE m mood; BEGIN m := 'ok'::text; RETURN m; END$$");
    try expect("SELECT p16()", "ok");
    try run("CREATE FUNCTION p18(OUT r posint, OUT m mood) LANGUAGE plpgsql AS $$BEGIN r := 2; m := 'sad'; END$$");
    try expect("SELECT * FROM p18()", "2|sad");
    try run("CREATE FUNCTION p18b(OUT r posint, OUT m mood) LANGUAGE plpgsql AS $$BEGIN r := 0; m := 'sad'; END$$");
    try rejects("SELECT * FROM p18b()", error.CheckViolation);
    try run("CREATE FUNCTION p19(n int) RETURNS SETOF posint LANGUAGE plpgsql AS $$BEGIN RETURN NEXT n; RETURN NEXT n - 1; END$$");
    try expect("SELECT * FROM p19(2)", "2;1");
    try rejects("SELECT * FROM p19(1)", error.CheckViolation);
    try run("CREATE FUNCTION p20(n int) RETURNS SETOF mood LANGUAGE plpgsql AS $$BEGIN RETURN NEXT 'ok'; RETURN NEXT 'sad'; END$$");
    try expect("SELECT * FROM p20(1) ORDER BY 1", "sad;ok");
    try run("CREATE FUNCTION p21(n int) RETURNS SETOF posint LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT a - n FROM t; END$$");
    try rejects("SELECT * FROM p21(1)", error.TypeMismatch);
    try rejects("SELECT * FROM p21(3)", error.TypeMismatch);
    try run("CREATE FUNCTION p22(n int) RETURNS TABLE (x posint, y mood) LANGUAGE plpgsql AS $$BEGIN x := n; y := 'happy'; RETURN NEXT; END$$");
    try expect("SELECT * FROM p22(1)", "1|happy");
    try rejects("SELECT * FROM p22(0)", error.CheckViolation);
    try run("CREATE FUNCTION p23() RETURNS mood[] LANGUAGE plpgsql AS $$DECLARE ms mood[] := '{ok}'; BEGIN ms := '{ok,sad}'; RETURN ms; END$$");
    try expect("SELECT p23(), pg_typeof(p23())", "{ok,sad}|mood[]");
    try run("CREATE FUNCTION p24() RETURNS text LANGUAGE plpgsql AS $$DECLARE ps posint[] := '{1,2}'; BEGIN ps := '{3,0}'; RETURN ps; END$$");
    try rejects("SELECT p24()", error.CheckViolation);
    try run("CREATE FUNCTION p25() RETURNS text LANGUAGE plpgsql AS $$DECLARE ps posint[] := '{1,2}'; BEGIN RETURN pg_typeof(ps); END$$");
    try expect("SELECT p25()", "posint[]");
    try run("CREATE PROCEDURE pr1(x posint, INOUT y mood) LANGUAGE plpgsql AS $$BEGIN y := 'happy'; END$$");
    try expect("CALL pr1(1, 'ok')", "happy");
    try rejects("CALL pr1(0, 'ok')", error.CheckViolation);
    try rejects("CALL pr1(1, 'bad')", error.InvalidTextRepresentation);
    try run("CREATE PROCEDURE pr2(INOUT y posint) LANGUAGE plpgsql AS $$BEGIN y := y - 1; END$$");
    try expect("CALL pr2(2)", "1");
    try rejects("CALL pr2(1)", error.CheckViolation);
    try run("CREATE PROCEDURE pr3(x posint) LANGUAGE SQL AS $$SELECT x$$");
    try run("CALL pr3(1)");
    try rejects("CALL pr3(-1)", error.CheckViolation);
    try run("CREATE PROCEDURE pr4(OUT y posint) LANGUAGE SQL AS $$SELECT 0$$");
    try rejects("CALL pr4(NULL)", error.CheckViolation);
    try run("CREATE PROCEDURE pr5(INOUT y money2) LANGUAGE plpgsql AS $$BEGIN y := y * 2; END$$");
    try expect("CALL pr5(1.234)", "2.46");
    try run("DO $$DECLARE v posint := 2; m mood := 'ok'; BEGIN CALL pr2(v); CALL pr1(v, m); RAISE NOTICE '% %', v, m; END$$");
    try rejects("DO $$DECLARE v posint := 1; BEGIN CALL pr2(v); END$$", error.CheckViolation);
    try rejects("DO $$DECLARE v nn; BEGIN NULL; END$$", error.NotNullViolation);
    try run("CREATE FUNCTION q1() RETURNS SETOF int LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT a FROM t; END$$");
    try rejects("SELECT * FROM q1()", error.TypeMismatch);
    try run("CREATE FUNCTION q2() RETURNS SETOF posint LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT a FROM t; END$$");
    try expect("SELECT * FROM q2()", "3");
    try run("CREATE FUNCTION q3() RETURNS SETOF posint LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT i::posint FROM t; END$$");
    try expect("SELECT * FROM q3()", "4");
    try run("CREATE FUNCTION q4() RETURNS SETOF mood LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT b FROM t; END$$");
    try expect("SELECT * FROM q4()", "ok");
    try run("CREATE FUNCTION q5() RETURNS SETOF mood LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT 'ok'::color; END$$");
    try rejects("SELECT * FROM q5()", error.TypeMismatch);
    try run("CREATE FUNCTION q6() RETURNS TABLE (x posint, y int) LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT a, i FROM t; END$$");
    try expect("SELECT * FROM q6()", "3|4");
    try run("CREATE FUNCTION q7() RETURNS SETOF posint LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT NULL::posint; END$$");
    try expect("SELECT * FROM q7()", "NULL");
    try run("CREATE FUNCTION q8() RETURNS SETOF posint LANGUAGE plpgsql AS $$BEGIN RETURN QUERY EXECUTE 'SELECT a FROM t'; END$$");
    try expect("SELECT * FROM q8()", "3");
    try run("CREATE FUNCTION q9() RETURNS SETOF posint LANGUAGE plpgsql AS $$BEGIN RETURN QUERY EXECUTE 'SELECT 5'; END$$");
    try rejects("SELECT * FROM q9()", error.TypeMismatch);
    try sameState(&.{ routine_probe });
}

// ---- dependencies ----------------------------------------------------------

/// Dependencies and privileges (native PostgreSQL 18.7): DROP DOMAIN /
/// DROP TYPE RESTRICT is 2BP01 while a routine names the type (its array
/// type or a domain over it), CASCADE drops the routines (DROP SCHEMA ...
/// CASCADE and DROP OWNED ... CASCADE too); USAGE on the types at CREATE
/// (42501; not for PL/pgSQL variables or calls); REASSIGN OWNED, RENAME and
/// SET SCHEMA of a type keep its routines.
fn dependencies() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE DOMAIN small AS posint CHECK (VALUE < 10)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE TABLE t (k int, a posint)");
    try run("CREATE FUNCTION dbl(x posint) RETURNS posint LANGUAGE SQL AS $$SELECT x * 2$$");
    try run("CREATE FUNCTION sm(x small) RETURNS int LANGUAGE SQL AS $$SELECT x$$");
    try run("CREATE FUNCTION arr(x posint[]) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try run("CREATE FUNCTION up(m mood) RETURNS mood LANGUAGE SQL AS $$SELECT m$$");
    try run("CREATE FUNCTION mo(OUT m mood, OUT n int) LANGUAGE SQL AS $$SELECT 'ok'::mood, 1$$");
    try run("CREATE PROCEDURE pr(x posint) LANGUAGE SQL AS $$SELECT x$$");
    try run("CREATE FUNCTION plain(x int) RETURNS int LANGUAGE plpgsql AS $$DECLARE v posint := x; BEGIN RETURN v; END$$");
    try rejects("DROP DOMAIN posint", error.DependentObjects);
    try rejects("DROP DOMAIN small", error.DependentObjects);
    try rejects("DROP TYPE mood", error.DependentObjects);
    try run("DROP FUNCTION sm(small)");
    try run("DROP DOMAIN small");
    try expect("SELECT proname FROM pg_proc WHERE proname IN ('dbl', 'sm', 'arr', 'up', 'mo', 'pr', 'plain') ORDER BY proname", "arr;dbl;mo;plain;pr;up");
    try run("DROP DOMAIN posint CASCADE");
    try expect("SELECT proname FROM pg_proc WHERE proname IN ('dbl', 'sm', 'arr', 'up', 'mo', 'pr', 'plain') ORDER BY proname", "mo;plain;up");
    try expect("SELECT attname FROM pg_attribute WHERE attrelid = 't'::regclass AND attnum > 0 AND NOT attisdropped", "k");
    try run("DROP TYPE mood CASCADE");
    try expect("SELECT proname FROM pg_proc WHERE proname IN ('dbl', 'sm', 'arr', 'up', 'mo', 'pr', 'plain') ORDER BY proname", "plain");
    try run("CREATE DOMAIN d1 AS INT");
    try run("CREATE DOMAIN d2 AS d1 CHECK (VALUE <> 0)");
    try run("CREATE FUNCTION f2(x d2) RETURNS d1 LANGUAGE SQL AS $$SELECT x$$");
    try run("DROP DOMAIN d1 CASCADE");
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'f2'", "0");
    try run("CREATE SCHEMA s");
    try run("CREATE DOMAIN s.sd AS TEXT CHECK (VALUE <> '')");
    try run("CREATE TYPE s.se AS ENUM ('x')");
    try run("CREATE FUNCTION pubf(x s.sd) RETURNS s.sd LANGUAGE SQL AS $$SELECT x$$");
    try run("CREATE FUNCTION pubg() RETURNS s.se LANGUAGE SQL AS $$SELECT 'x'::s.se$$");
    try expect("SELECT pubf('a'), pg_typeof(pubf('a')), pubg()", "a|s.sd|x");
    try rejects("SELECT pubf('')", error.CheckViolation);
    try rejects("DROP SCHEMA s", error.DependentObjects);
    try run("DROP SCHEMA s CASCADE");
    try expect("SELECT count(*) FROM pg_proc WHERE proname IN ('pubf', 'pubg')", "0");
    try run("CREATE ROLE dr_alice");
    try run("CREATE ROLE dr_bob");
    try run("GRANT CREATE ON SCHEMA public TO dr_alice, dr_bob");
    try run("CREATE DOMAIN pd AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE pm AS ENUM ('a', 'b')");
    try run("REVOKE USAGE ON TYPE pd FROM PUBLIC");
    try run("REVOKE USAGE ON TYPE pm FROM PUBLIC");
    try sessionStatement("SET ROLE dr_alice");
    try rejects("CREATE FUNCTION a1(x pd) RETURNS int LANGUAGE SQL AS $$SELECT x$$", error.InsufficientPrivilege);
    try rejects("CREATE FUNCTION a2() RETURNS pd LANGUAGE SQL AS $$SELECT 1$$", error.InsufficientPrivilege);
    try rejects("CREATE FUNCTION a3(m pm) RETURNS int LANGUAGE SQL AS $$SELECT 1$$", error.InsufficientPrivilege);
    try rejects("CREATE FUNCTION a4() RETURNS SETOF pm LANGUAGE SQL AS $$SELECT 'a'::pm$$", error.InsufficientPrivilege);
    try rejects("CREATE FUNCTION a5(OUT r pd) LANGUAGE SQL AS $$SELECT 1$$", error.InsufficientPrivilege);
    try rejects("CREATE FUNCTION a6(x pd[]) RETURNS int LANGUAGE SQL AS $$SELECT 1$$", error.InsufficientPrivilege);
    try run("CREATE FUNCTION a7() RETURNS int LANGUAGE plpgsql AS $$DECLARE v pd := 1; BEGIN RETURN v; END$$");
    try expect("SELECT a7(), 1::pd", "1|1");
    try sessionStatement("RESET ROLE");
    try run("GRANT USAGE ON TYPE pd TO dr_alice");
    try sessionStatement("SET ROLE dr_alice");
    try run("CREATE FUNCTION a1(x pd) RETURNS int LANGUAGE SQL AS $$SELECT x$$");
    try sessionStatement("RESET ROLE");
    try run("REVOKE USAGE ON TYPE pd FROM dr_alice");
    try sessionStatement("SET ROLE dr_alice");
    try expect("SELECT a1(3)", "3");
    try sessionStatement("RESET ROLE");
    try sessionStatement("SET ROLE dr_bob");
    try run("CREATE DOMAIN bd AS INT");
    try run("CREATE TYPE be AS ENUM ('x')");
    try sessionStatement("RESET ROLE");
    try run("CREATE FUNCTION usesbd(x bd, e be) RETURNS int LANGUAGE SQL AS $$SELECT x$$");
    try rejects("DROP OWNED BY dr_bob", error.DependentObjects);
    try run("DROP OWNED BY dr_bob CASCADE");
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'usesbd'", "0");
    try run("GRANT CREATE ON SCHEMA public TO dr_bob");
    try sessionStatement("SET ROLE dr_bob");
    try run("CREATE DOMAIN bd2 AS INT");
    try sessionStatement("RESET ROLE");
    try run("CREATE FUNCTION usesbd2(x bd2) RETURNS bd2 LANGUAGE SQL AS $$SELECT x$$");
    try run("REASSIGN OWNED BY dr_bob TO dr_alice");
    try expect("SELECT typname, pg_get_userbyid(typowner) FROM pg_type WHERE typname = 'bd2'", "bd2|dr_alice");
    try expect("SELECT usesbd2(4)", "4");
    try run("ALTER DOMAIN bd2 RENAME TO bd3");
    try expect("SELECT pg_get_function_arguments(oid), pg_get_function_result(oid) FROM pg_proc WHERE proname = 'usesbd2'", "x bd3|bd3");
    try run("ALTER DOMAIN bd3 ADD CONSTRAINT bd3_pos CHECK (VALUE > 0)");
    try rejects("SELECT usesbd2(-4)", error.CheckViolation);
    try run("CREATE SCHEMA t2");
    try run("ALTER DOMAIN bd3 SET SCHEMA t2");
    try expect("SELECT pg_get_function_arguments(oid) FROM pg_proc WHERE proname = 'usesbd2'", "x t2.bd3");
    try expect("SELECT usesbd2(5)", "5");
    try run("ALTER TYPE pm RENAME TO pm2");
    try run("ALTER TYPE pm2 ADD VALUE 'c'");
    try run("CREATE FUNCTION lastpm() RETURNS pm2 LANGUAGE SQL AS $$SELECT 'c'::pm2$$");
    try expect("SELECT lastpm(), lastpm() > 'a'", "c|t");
    try run("DROP DOMAIN t2.bd3 CASCADE");
    try run("DROP OWNED BY dr_alice CASCADE");
    try run("DROP ROLE dr_alice");
    try run("DROP OWNED BY dr_bob CASCADE");
    try run("DROP ROLE dr_bob");
    try sameState(&.{ "SELECT typname FROM pg_type WHERE typtype IN ('d', 'e') ORDER BY typname", routine_probe });
}

// ---- variadic --------------------------------------------------------------

/// VARIADIC over enum and domain arrays (native PostgreSQL 18.7): the
/// elements read as the enum's labels or convert to the domain's value
/// type, and the array passes the domain; a non-array VARIADIC is 42P13.
fn variadic() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE FUNCTION fv(VARIADIC ms mood[]) RETURNS int LANGUAGE SQL AS $$SELECT array_length(ms, 1)$$");
    try expect("SELECT fv('ok', 'sad'), fv('happy'), fv(VARIADIC ARRAY['ok']::mood[]), fv(VARIADIC '{ok,sad,happy}')", "2|1|1|3");
    try rejects("SELECT fv('ok', 'bad')", error.InvalidTextRepresentation);
    try expect("SELECT fv('ok'::mood, 'sad')", "2");
    try rejects("SELECT fv('ok'::text)", error.UndefinedFunction);
    try run("CREATE FUNCTION fw(VARIADIC ps posint[]) RETURNS int LANGUAGE SQL AS $$SELECT sum(p)::int FROM unnest(ps) p$$");
    try expect("SELECT fw(1, 2, 3), fw(4), fw(VARIADIC '{5,6}')", "6|4|11");
    try rejects("SELECT fw(1, 0)", error.CheckViolation);
    try rejects("SELECT fw(VARIADIC ARRAY[1, -1])", error.CheckViolation);
    try rejects("SELECT fw(1.5)", error.UndefinedFunction);
    try rejects("CREATE FUNCTION fx(VARIADIC m mood) RETURNS int LANGUAGE SQL AS $$SELECT 1$$", error.InvalidFunctionDefinition);
    try rejects("CREATE FUNCTION fy(VARIADIC p posint) RETURNS int LANGUAGE SQL AS $$SELECT 1$$", error.InvalidFunctionDefinition);
    try expect("SELECT pg_get_function_arguments(oid) FROM pg_proc WHERE proname IN ('fv', 'fw') ORDER BY proname", "VARIADIC ms mood[];VARIADIC ps posint[]");
    try sameState(&.{ routine_probe });
}

// ---- loops and cursors -----------------------------------------------------

/// FOR loops, FETCH and domains over composite types (native PostgreSQL
/// 18.7): every row assigned to a domain variable passes the domain.
fn loops() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE TYPE pt AS (x int, y int)");
    try run("CREATE DOMAIN dpt AS pt CHECK ((VALUE).x > 0)");
    try run("CREATE TABLE t (i int, m text)");
    try run("INSERT INTO t VALUES (2, 'ok'), (1, 'sad'), (0, 'happy')");
    try run("CREATE FUNCTION l1() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint; s text := ''; BEGIN FOR v IN SELECT i FROM t WHERE i > 0 ORDER BY i LOOP s := s || v; END LOOP; RETURN s; END$$");
    try expect("SELECT l1()", "12");
    try run("CREATE FUNCTION l2() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint; s text := ''; BEGIN FOR v IN SELECT i FROM t ORDER BY i DESC LOOP s := s || v; END LOOP; RETURN s; END$$");
    try rejects("SELECT l2()", error.CheckViolation);
    try run("CREATE FUNCTION l3() RETURNS text LANGUAGE plpgsql AS $$DECLARE c CURSOR FOR SELECT i FROM t ORDER BY i; v posint; BEGIN OPEN c; FETCH c INTO v; RETURN v; END$$");
    try rejects("SELECT l3()", error.CheckViolation);
    try run("CREATE FUNCTION l4() RETURNS text LANGUAGE plpgsql AS $$DECLARE v mood; s text := ''; BEGIN FOR v IN SELECT m FROM t ORDER BY i LOOP s := s || v || pg_typeof(v); END LOOP; RETURN s; END$$");
    try expect("SELECT l4()", "happymoodsadmoodokmood");
    try run("CREATE FUNCTION l5() RETURNS int LANGUAGE plpgsql AS $$DECLARE p dpt := ROW(1, 2); BEGIN RETURN (p).y; END$$");
    try expect("SELECT l5()", "2");
    try run("CREATE FUNCTION l6() RETURNS int LANGUAGE plpgsql AS $$DECLARE p dpt := ROW(0, 2); BEGIN RETURN (p).y; END$$");
    try rejects("SELECT l6()", error.CheckViolation);
    try run("CREATE FUNCTION l7() RETURNS text LANGUAGE plpgsql AS $$DECLARE v posint := 5; BEGIN v := v + 1; RETURN pg_typeof(v + 1)::text || ' ' || v; END$$");
    try expect("SELECT l7()", "integer 6");
    try run("CREATE FUNCTION l8(x posint) RETURNS posint LANGUAGE plpgsql STRICT AS $$BEGIN RETURN x; END$$");
    try expect("SELECT l8(NULL), l8(3)", "NULL|3");
    try sameState(&.{ routine_probe });
}

// ---- signature texts -------------------------------------------------------

/// Signature texts naming domains and enums (native PostgreSQL 18.7):
/// GRANT / REVOKE EXECUTE, DROP FUNCTION and has_function_privilege's
/// regprocedure text, also `name[]` for the array types.
fn grants() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE FUNCTION dbl(x posint) RETURNS posint LANGUAGE SQL AS $$SELECT x * 2$$");
    try run("CREATE FUNCTION up(m mood[]) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try run("REVOKE EXECUTE ON FUNCTION dbl(posint) FROM PUBLIC");
    try expect("SELECT has_function_privilege('dbl(posint)', 'EXECUTE'), has_function_privilege('up(mood[])', 'EXECUTE')", "t|t");
    try expect("SELECT proacl IS NULL FROM pg_proc WHERE proname = 'dbl'", "f");
    try run("GRANT EXECUTE ON FUNCTION dbl(posint) TO PUBLIC");
    try rejects("DROP FUNCTION up(mood)", error.UndefinedFunction);
    try run("DROP FUNCTION up(mood[])");
    try run("DROP FUNCTION IF EXISTS dbl(int)");
    try run("DROP FUNCTION dbl(posint)");
    try expect("SELECT count(*) FROM pg_proc WHERE proname IN ('dbl', 'up')", "0");
    try sameState(&.{ routine_probe });
}

// ---- PL/pgSQL result conversion --------------------------------------------

/// PL/pgSQL RETURN, RETURN NEXT, OUT parameters and conditions convert as
/// exec_cast_value (native PostgreSQL 18.7): an assignment cast, else I/O
/// conversion through text (the target's input function decides: 22P02,
/// 22003, 22007); signatures keep no typmods, so results and parameters
/// are neither rounded nor truncated.
fn returns() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE FUNCTION ri(x text) RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT ri('5'), ri(' 7 '), ri(NULL)", "5|7|NULL");
    try rejects("SELECT ri('x')", error.InvalidTextRepresentation);
    try rejects("SELECT ri('1.5')", error.InvalidTextRepresentation);
    try rejects("SELECT ri('99999999999')", error.IntegerOverflow);
    try run("CREATE FUNCTION rb(x boolean) RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try rejects("SELECT rb(true)", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rib(x int) RETURNS boolean LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rib(1), rib(0)", "t|f");
    try rejects("SELECT rib(2)", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rn(x numeric) RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rn(1.5), rn(2.4)", "2|2");
    try run("CREATE FUNCTION rs(x int) RETURNS smallint LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rs(5)", "5");
    try rejects("SELECT rs(300000)", error.NumericValueOutOfRange);
    try run("CREATE FUNCTION rbig(x text) RETURNS bigint LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rbig('9000000000')", "9000000000");
    try run("CREATE FUNCTION rnum(x numeric) RETURNS numeric(10,2) LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rnum(1.234)", "1.234");
    try run("CREATE FUNCTION rvc(x text) RETURNS varchar(3) LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rvc('abcdef')", "abcdef");
    try run("CREATE FUNCTION rt(x int) RETURNS text LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rt(42)", "42");
    try run("CREATE FUNCTION rd(x int) RETURNS date LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try rejects("SELECT rd(1)", error.InvalidDatetimeFormat);
    try run("CREATE FUNCTION rd2(x text) RETURNS date LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rd2('2024-02-03')", "2024-02-03");
    try run("CREATE FUNCTION rts(x timestamptz) RETURNS date LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rts('2024-02-03 10:00+00')", "2024-02-03");
    try run("CREATE FUNCTION re(x text) RETURNS mood LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT re('ok')", "ok");
    try rejects("SELECT re('bad')", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION re2() RETURNS mood LANGUAGE plpgsql AS $$BEGIN RETURN 'ok'::text; END$$");
    try expect("SELECT re2()", "ok");
    try run("CREATE FUNCTION rdom(x text) RETURNS posint LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rdom('4')", "4");
    try rejects("SELECT rdom('0')", error.CheckViolation);
    try run("CREATE FUNCTION rarr(x text) RETURNS int[] LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rarr('{1,2}')", "{1,2}");
    try run("CREATE FUNCTION rarr2(x int[]) RETURNS bigint[] LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rarr2(ARRAY[1,2])", "{1,2}");
    try run("CREATE FUNCTION rarr3(x int[]) RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try rejects("SELECT rarr3(ARRAY[1,2])", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rj(x text) RETURNS jsonb LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rj('{\"a\": 1}')", "{\"a\": 1}");
    try run("CREATE FUNCTION rj2(x jsonb) RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rj2('5')", "5");
    try rejects("SELECT rj2('\"5\"')", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rf(x float8) RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rf(2.5), rf(3.5)", "2|4");
    try run("CREATE FUNCTION rlit() RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN '5'; END$$");
    try expect("SELECT rlit()", "5");
    try run("CREATE FUNCTION rlit2() RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN '5'::text; END$$");
    try expect("SELECT rlit2()", "5");
    try run("CREATE FUNCTION rrec() RETURNS int LANGUAGE plpgsql AS $$BEGIN RETURN ROW(1, 2); END$$");
    try rejects("SELECT rrec()", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rbp(x text) RETURNS char(3) LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rbp('ab'), length(rbp('ab'))", "ab|2");
    try expect("SELECT rbp('abcd')", "abcd");
    try run("CREATE FUNCTION rint(x interval) RETURNS text LANGUAGE plpgsql AS $$BEGIN RETURN x; END$$");
    try expect("SELECT rint('1 day 2 hours')", "1 day 02:00:00");
    try run("CREATE FUNCTION rv() RETURNS void LANGUAGE plpgsql AS $$BEGIN RETURN; END$$");
    try expect("SELECT rv()", "");
    try run("CREATE FUNCTION rset(x text) RETURNS SETOF int LANGUAGE plpgsql AS $$BEGIN RETURN NEXT x; RETURN NEXT '7'; RETURN NEXT 1.5; END$$");
    try expect("SELECT * FROM rset('5')", "5;7;2");
    try rejects("SELECT * FROM rset('x')", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rsetb(x boolean) RETURNS SETOF int LANGUAGE plpgsql AS $$BEGIN RETURN NEXT x; END$$");
    try rejects("SELECT * FROM rsetb(true)", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rsete() RETURNS SETOF mood LANGUAGE plpgsql AS $$BEGIN RETURN NEXT 'ok'::text; END$$");
    try expect("SELECT * FROM rsete()", "ok");
    try run("CREATE FUNCTION rout(x text, OUT a int, OUT b mood) LANGUAGE plpgsql AS $$BEGIN a := x; b := x || ''; END$$");
    try rejects("SELECT * FROM rout('5')", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rout2(x boolean, OUT a int) LANGUAGE plpgsql AS $$BEGIN a := x; END$$");
    try rejects("SELECT rout2(true)", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rout3(OUT a int, OUT b text) RETURNS SETOF record LANGUAGE plpgsql AS $$BEGIN a := '4'; b := 5; RETURN NEXT; END$$");
    try expect("SELECT * FROM rout3()", "4|5");
    try run("CREATE FUNCTION rif(x int) RETURNS text LANGUAGE plpgsql AS $$BEGIN IF x THEN RETURN 'yes'; END IF; RETURN 'no'; END$$");
    try expect("SELECT rif(1), rif(0)", "yes|no");
    try run("CREATE FUNCTION rif2(x text) RETURNS text LANGUAGE plpgsql AS $$BEGIN IF x THEN RETURN 'yes'; END IF; RETURN 'no'; END$$");
    try expect("SELECT rif2('t'), rif2('off')", "yes|no");
    try rejects("SELECT rif2('maybe')", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rwhile(x int) RETURNS int LANGUAGE plpgsql AS $$BEGIN WHILE x LOOP x := x - 1; END LOOP; RETURN x; END$$");
    try rejects("SELECT rwhile(3)", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION rassign(x boolean) RETURNS int LANGUAGE plpgsql AS $$DECLARE v int; BEGIN v := x; RETURN v; END$$");
    try rejects("SELECT rassign(true)", error.InvalidTextRepresentation);
    try run("CREATE FUNCTION tn(x numeric(10,2), y varchar(3)) RETURNS numeric(10,2) LANGUAGE SQL AS $$SELECT x$$");
    try expect("SELECT tn(1.234, 'abcdef')", "1.234");
    try expect("SELECT pg_get_function_arguments(oid), pg_get_function_result(oid) FROM pg_proc WHERE proname = 'tn'", "x numeric, y character varying|numeric");
    try run("CREATE FUNCTION tv(y varchar(3)) RETURNS varchar(3) LANGUAGE SQL AS $$SELECT y$$");
    try expect("SELECT tv('abcdef')", "abcdef");
    try run("CREATE FUNCTION tp(y varchar(3)) RETURNS text LANGUAGE plpgsql AS $$BEGIN y := y || 'zzzz'; RETURN y; END$$");
    try expect("SELECT tp('abcdef')", "abcdefzzzz");
    try run("CREATE FUNCTION tq(OUT y varchar(3)) LANGUAGE plpgsql AS $$BEGIN y := 'abcdef'; END$$");
    try expect("SELECT tq()", "abcdef");
    try run("CREATE FUNCTION tr() RETURNS SETOF numeric(4,1) LANGUAGE plpgsql AS $$BEGIN RETURN NEXT 1.234; END$$");
    try expect("SELECT * FROM tr()", "1.234");
    try run("CREATE FUNCTION ts() RETURNS TABLE(a varchar(2)) LANGUAGE plpgsql AS $$BEGIN a := 'abcd'; RETURN NEXT; END$$");
    try expect("SELECT * FROM ts()", "abcd");
    try sameState(&.{ routine_probe });
}

// ---- CALL targets ----------------------------------------------------------

/// CALL in PL/pgSQL (native PostgreSQL 18.7): an OUT / INOUT argument must
/// be a variable (in any parentheses) of exactly the parameter's type, or
/// it is 42601 (make_callstmt_target); a CONSTANT one is 22005. Plain SQL
/// CALL converts its arguments; VARIADIC elements expand.
fn callTargets() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE PROCEDURE pd(INOUT y posint) LANGUAGE plpgsql AS $$BEGIN y := y + 1; END$$");
    try run("CREATE PROCEDURE pi(INOUT y int) LANGUAGE plpgsql AS $$BEGIN y := y + 1; END$$");
    try run("CREATE PROCEDURE pt(INOUT y text) LANGUAGE plpgsql AS $$BEGIN y := y || '!'; END$$");
    try run("CREATE PROCEDURE pm(INOUT y mood) LANGUAGE plpgsql AS $$BEGIN y := 'happy'; END$$");
    try run("CREATE PROCEDURE po(x int, OUT y posint) LANGUAGE plpgsql AS $$BEGIN y := x; END$$");
    try run("CREATE PROCEDURE pn(x int, INOUT posint) LANGUAGE plpgsql AS $$BEGIN NULL; END$$");
    try run("CREATE PROCEDURE pin(INOUT a int, INOUT b posint) LANGUAGE plpgsql AS $$BEGIN a := a + 1; b := b + 1; END$$");
    try rejects("DO $$DECLARE v int := 5; BEGIN CALL pd(v); RAISE NOTICE '%', v; END$$", error.Syntax);
    try run("DO $$DECLARE v posint := 5; BEGIN CALL pd(v); RAISE NOTICE '%', v; END$$");
    try rejects("DO $$DECLARE v posint := 5; BEGIN CALL pi(v); RAISE NOTICE '%', v; END$$", error.Syntax);
    try rejects("DO $$DECLARE v smallint := 5; BEGIN CALL pi(v); RAISE NOTICE '%', v; END$$", error.Syntax);
    try rejects("DO $$DECLARE v bigint := 5; BEGIN CALL pi(v); RAISE NOTICE '%', v; END$$", error.UndefinedFunction);
    try run("DO $$DECLARE v int := 5; BEGIN CALL pi(v); RAISE NOTICE '%', v; END$$");
    try rejects("DO $$DECLARE v varchar := 'a'; BEGIN CALL pt(v); RAISE NOTICE '%', v; END$$", error.Syntax);
    try rejects("DO $$DECLARE v varchar(3) := 'a'; BEGIN CALL pt(v); RAISE NOTICE '%', v; END$$", error.Syntax);
    try run("DO $$DECLARE v text := 'a'; BEGIN CALL pt(v); RAISE NOTICE '%', v; END$$");
    try rejects("DO $$DECLARE v text := 'ok'; BEGIN CALL pm(v); RAISE NOTICE '%', v; END$$", error.UndefinedFunction);
    try run("DO $$DECLARE v mood := 'ok'; BEGIN CALL pm(v); RAISE NOTICE '%', v; END$$");
    try rejects("DO $$DECLARE v int; BEGIN CALL po(3, v); RAISE NOTICE '%', v; END$$", error.Syntax);
    try run("DO $$DECLARE v posint; BEGIN CALL po(3, v); RAISE NOTICE '%', v; END$$");
    try rejects("DO $$DECLARE v int := 1; BEGIN CALL pn(1, v); RAISE NOTICE '%', v; END$$", error.Syntax);
    try rejects("DO $$DECLARE a int := 1; b int := 2; BEGIN CALL pin(a, b); RAISE NOTICE '% %', a, b; END$$", error.Syntax);
    try run("DO $$DECLARE a int := 1; b posint := 2; BEGIN CALL pin(b => b, a => a); RAISE NOTICE '% %', a, b; END$$");
    try rejects("DO $$DECLARE a int := 1; b int := 2; BEGIN CALL pin(b => b, a => a); RAISE NOTICE '% %', a, b; END$$", error.Syntax);
    try rejects("DO $$BEGIN CALL pd(5); END$$", error.Syntax);
    try rejects("DO $$DECLARE v int := 5; BEGIN CALL pd(v + 1); END$$", error.Syntax);
    try rejects("DO $$DECLARE v int := 5; BEGIN CALL pd((v)); END$$", error.Syntax);
    try run("DO $$DECLARE v int := 5; BEGIN CALL pi((v)); RAISE NOTICE '%', v; END$$");
    try rejects("DO $$DECLARE v CONSTANT int := 5; BEGIN CALL pi(v); END$$", error.ErrorInAssignment);
    try run("CREATE FUNCTION fcall() RETURNS int LANGUAGE plpgsql AS $$DECLARE v int := 5; BEGIN CALL pd(v); RETURN v; END$$");
    try rejects("SELECT fcall()", error.Syntax);
    try expect("CALL pd(1)", "2");
    try rejects("CALL pd(0)", error.CheckViolation);
    try expect("CALL pd('2')", "3");
    try rejects("CALL pd(2::bigint)", error.UndefinedFunction);
    try rejects("CALL pd(2.5)", error.UndefinedFunction);
    try expect("CALL pd(NULL)", "NULL");
    try expect("CALL pi(2::smallint)", "3");
    try expect("CALL pi(2::posint)", "3");
    try expect("CALL pm('ok')", "happy");
    try rejects("CALL pm('ok'::text)", error.UndefinedFunction);
    try expect("CALL po(3, NULL)", "3");
    try expect("CALL po(3, 7)", "3");
    try rejects("CALL po(0, NULL)", error.CheckViolation);
    try expect("CALL pin(1, 2)", "2|3");
    try expect("CALL pn(1, 4)", "4");
    try run("DO $$DECLARE v int := 5; BEGIN CALL pi(((v))); RAISE NOTICE '%', v; END$$");
    try rejects("DO $$BEGIN CALL po(1, NULL); END$$", error.Syntax);
    try rejects("DO $$DECLARE v int := 1; BEGIN CALL pd(x => v); END$$", error.UndefinedFunction);
    try rejects("DO $$DECLARE v int := 1; BEGIN CALL pd(y => v); END$$", error.Syntax);
    try run("CREATE PROCEDURE pv(INOUT y int, VARIADIC z int[]) LANGUAGE plpgsql AS $$BEGIN y := y + 1; END$$");
    try run("DO $$DECLARE v int := 1; BEGIN CALL pv(v, 1, 2); RAISE NOTICE '%', v; END$$");
    try run("DO $$DECLARE v posint := 3; BEGIN CALL pd(v); IF v <> 4 THEN RAISE EXCEPTION 'got %', v; END IF; END$$");
    try run("DO $$DECLARE v mood := 'sad'; BEGIN CALL pm(v); IF v <> 'happy' THEN RAISE EXCEPTION 'got %', v; END IF; END$$");
    try expect("CALL pv(1, 1, 2)", "2");
    try rejects("CALL pv(1)", error.UndefinedFunction);
    try expect("CALL pv(1, VARIADIC ARRAY[5])", "2");
    try run("CREATE PROCEDURE pve(INOUT n int, VARIADIC ms mood[]) LANGUAGE plpgsql AS $$BEGIN n := array_length(ms, 1); END$$");
    try expect("CALL pve(0, 'ok', 'sad')", "2");
    try rejects("CALL pve(0, 'ok', 'bad')", error.InvalidTextRepresentation);
    try run("CREATE PROCEDURE pvd(INOUT n int, VARIADIC ps posint[]) LANGUAGE plpgsql AS $$BEGIN n := array_length(ps, 1); END$$");
    try expect("CALL pvd(0, 1, 2, 3)", "3");
    try rejects("CALL pvd(0, 1, 0)", error.CheckViolation);
    try run("DO $$DECLARE v int := 0; BEGIN CALL pvd(v, 4, 5); IF v <> 2 THEN RAISE EXCEPTION 'got %', v; END IF; END$$");
    try sameState(&.{ routine_probe });
}

// ---- regprocedure ----------------------------------------------------------

/// regprocedure / regproc input and to_regprocedure (native PostgreSQL
/// 18.7): signature texts name domains, enums, composite and row types and
/// their arrays, schema-qualified or through the search path; 22P02, 42602,
/// 42704, 3F000, 42883 and 42725 where native raises them, NULL from
/// to_regprocedure; output is format_procedure's.
fn regprocedure() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE TYPE pt AS (x int, y int)");
    try run("CREATE TABLE tr (a int, b text)");
    try run("CREATE SCHEMA s");
    try run("CREATE DOMAIN s.sd AS text");
    try run("CREATE FUNCTION f(x posint) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try run("CREATE FUNCTION f(x int) RETURNS int LANGUAGE SQL AS $$SELECT 2$$");
    try run("CREATE FUNCTION g(m mood, p pt) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try run("CREATE FUNCTION h(r tr, ms mood[], ps posint[]) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try run("CREATE FUNCTION s.k(x s.sd) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try expect("SELECT 'f(posint)'::regprocedure, 'f(int)'::regprocedure, 'f(integer)'::regprocedure::oid = 'f(posint)'::regprocedure::oid", "f(posint)|f(integer)|f");
    try expect("SELECT 'g(mood, pt)'::regprocedure, 'g(public.mood,public.pt)'::regprocedure", "g(mood,pt)|g(mood,pt)");
    try expect("SELECT 'h(tr, mood[], posint[])'::regprocedure, 'h(tr,_mood,_posint)'::regprocedure", "h(tr,mood[],posint[])|h(tr,mood[],posint[])");
    try expect("SELECT 's.k(s.sd)'::regprocedure", "s.k(s.sd)");
    try rejects("SELECT 'k(s.sd)'::regprocedure", error.UndefinedFunction);
    try rejects("SELECT 's.k(sd)'::regprocedure", error.UndefinedObject);
    try rejects("SELECT 'nosuch(pt[])'::regprocedure", error.UndefinedFunction);
    try rejects("SELECT 'f(nosuch)'::regprocedure", error.UndefinedObject);
    try rejects("SELECT 'f(text)'::regprocedure", error.UndefinedFunction);
    try rejects("SELECT 'nosuch(int)'::regprocedure", error.UndefinedFunction);
    try rejects("SELECT 'f(posint'::regprocedure", error.InvalidTextRepresentation);
    try rejects("SELECT 'f'::regprocedure", error.InvalidTextRepresentation);
    try rejects("SELECT 'f'::regproc", error.AmbiguousFunction);
    try expect("SELECT 'g'::regproc, 'g'::regproc::regprocedure", "g|g(mood,pt)");
    try expect("SELECT 's.k'::regproc", "s.k");
    try rejects("SELECT 'nosuchfn'::regproc", error.UndefinedFunction);
    try expect("SELECT to_regprocedure('f(posint)'), to_regprocedure('f(nosuch)'), to_regprocedure('nosuch(int)'), to_regprocedure('f(text)')", "f(posint)|NULL|NULL|NULL");
    try expect("SELECT to_regproc('f'), to_regproc('g'), to_regproc('nosuch')", "NULL|g|NULL");
    try expect("SELECT to_regprocedure('f(posint')", "NULL");
    try expect("SELECT to_regprocedure('s.k(s.sd)'), to_regprocedure('x.k(s.sd)'), to_regprocedure('k(x.sd)')", "s.k(s.sd)|NULL|NULL");
    try rejects("SELECT 'x.k(s.sd)'::regprocedure", error.UndefinedFunction);
    try rejects("SELECT 'k(x.sd)'::regprocedure", error.UndefinedSchema);
    try expect("SELECT 'f(posint)'::regprocedure::oid = (SELECT oid FROM pg_proc WHERE proname = 'f' AND proargtypes[0] = 'posint'::regtype)", "t");
    try expect("SELECT oid::regprocedure FROM pg_proc WHERE proname IN ('f', 'g', 'h', 'u') ORDER BY 1::text", "f(posint);f(integer);g(mood,pt);h(tr,mood[],posint[])");
    try expect("SELECT has_function_privilege('h(tr, mood[], posint[])', 'EXECUTE')", "t");
    try expect("SELECT 'f( posint )'::regprocedure, 'F(POSINT)'::regprocedure", "f(posint)|f(posint)");
    try expect("SELECT '\"f\"(\"posint\")'::regprocedure", "f(posint)");
    try rejects("SELECT 'nosuch(_pt)'::regprocedure", error.UndefinedFunction);
    try rejects("SELECT 'nosuch(tr[])'::regprocedure", error.UndefinedFunction);
    try rejects("SELECT 'nosuch(zz[])'::regprocedure", error.UndefinedObject);
    try expect("SELECT to_regprocedure('nosuch(pt[])'), to_regprocedure('f(posint, int)')", "NULL|NULL");
    try expect("SELECT 'f(posint)'::regprocedure::regproc, 'f(posint)'::regprocedure::oid::regprocedure", "public.f|f(posint)");
    try expect("SELECT 0::regprocedure, '-'::regprocedure, 99999::regprocedure", "-|-|99999");
    try expect("SELECT 'int4pl(int, int)'::regprocedure, 'pg_catalog.int4pl(integer,integer)'::regprocedure", "int4pl(integer,integer)|int4pl(integer,integer)");
    try expect("SELECT 'f(posint)'::regprocedure = 'f(posint)'::regprocedure::oid", "t");
    try expect("SELECT pg_typeof('f(posint)'::regprocedure), pg_typeof(to_regprocedure('f(posint)'))", "regprocedure|regprocedure");
    try rejects("SELECT 'f(posint)'::regprocedure::text, 'f(numeric(10,2))'::regprocedure", error.UndefinedFunction);
    try sameState(&.{ routine_probe });
}

// ---- regprocedure and the search path --------------------------------------

/// regproc / regprocedure output qualifies a routine the search path
/// does not find first (native PostgreSQL 18.7).
fn regprocedurePath() !void {
    reset();
    try run("CREATE DOMAIN posint AS INT CHECK (VALUE > 0)");
    try run("CREATE SCHEMA s");
    try run("CREATE FUNCTION f(x posint) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try run("CREATE FUNCTION s.f(x int) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    try rejects("SELECT 'f(posint)'::regproc", error.UndefinedFunction);
    try expect("SELECT to_regproc('f(posint)')", "NULL");
    try expect("SELECT 'f'::regproc, 's.f'::regproc, 's.f'::regproc::regprocedure", "f|s.f|s.f(integer)");
    try expect("SELECT 's.f(int)'::regprocedure, 's.f(int)'::regprocedure::regproc", "s.f(integer)|s.f");
    try sessionStatement("SET search_path = s, public");
    try expect("SELECT 'f(posint)'::regprocedure, 'f(int)'::regprocedure, 'public.f(posint)'::regprocedure::regproc", "f(posint)|f(integer)|public.f");
    try expect("SELECT 'f(public.posint)'::regprocedure", "f(posint)");
    try sessionStatement("RESET search_path");
    try rejects("SELECT 'nosuch(posint, posint)'::regprocedure", error.UndefinedFunction);
    try expect("SELECT to_regprocedure(NULL), to_regprocedure(''), to_regprocedure('()')", "NULL|NULL|NULL");
    try rejects("SELECT '()'::regprocedure", error.InvalidName);
    try rejects("SELECT ''::regprocedure", error.InvalidTextRepresentation);
    try sameState(&.{ routine_probe });
}

// ---- concurrent DDL on a domain or enum type ---------------------------------

/// A statement in an open transaction.
fn txRun(slot: u16, source: []const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(true);
}

/// A statement in an open transaction fails with `wanted`.
fn txFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    if (db.statement(slot, source, &result, .{})) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// A routine and its type's drop never both commit: a routine naming a
/// domain or enum another transaction drops is 40001 (PostgreSQL waits on
/// the type's lock), DROP RESTRICT counts a routine another transaction is
/// creating (2BP01) and DROP CASCADE cannot drop it (40001).
fn concurrency() !void {
    reset();
    try run("CREATE DOMAIN cd AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE ce AS ENUM ('a')");
    const pairs = .{
        .{ "DROP DOMAIN cd", "CREATE FUNCTION cf(v cd) RETURNS INT LANGUAGE SQL AS $$SELECT 1$$" },
        .{ "DROP TYPE ce", "CREATE FUNCTION cf() RETURNS ce LANGUAGE SQL AS $$SELECT 'a'::ce$$" },
    };
    inline for (pairs) |pair| {
        const drop = pair[0];
        const create = pair[1];
        const dropper = try db.begin();
        try txRun(dropper, drop);
        const other = try db.begin();
        try txFails(other, create, error.SerializationFailure);
        db.abort(other);
        db.abort(dropper);
    }
    inline for (pairs) |pair| {
        const drop = pair[0];
        const create = pair[1];
        const creator = try db.begin();
        try txRun(creator, create);
        const other = try db.begin();
        try txFails(other, drop, error.DependentObjects);
        db.abort(other);
        const cascader = try db.begin();
        try txFails(cascader, drop ++ " CASCADE", error.SerializationFailure);
        db.abort(cascader);
        db.abort(creator);
    }
    try run("DROP DOMAIN cd");
    try run("DROP TYPE ce");
    try sameState(&.{ "SELECT count(*) FROM pg_type WHERE typname IN ('cd', 'ce')", "SELECT count(*) FROM pg_proc WHERE proname = 'cf'" });
}

// ---- crafted records -----------------------------------------------------------

fn rejectRecord(bytes: []const u8, wanted: anyerror) !void {
    const before = replica.oid_counter;
    if (replica.applyChangeRecord(bytes, &scratch)) |_| {
        std.debug.print("crafted record accepted after assertion {d}\n", .{assertions});
        return error.CraftedRecordAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("crafted record: {s} (wanted {s})\n", .{ @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(replica.oid_counter == before);
}

/// The primary's change record of `source` in `crafted` (not replayed).
fn capture(source: []const u8) ![]u8 {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    var used: usize = 0;
    try db.executeChanges(source, &result, &crafted, &used, null, null);
    return crafted[0..used];
}

/// Replay keeps every routine's types alive: a routine naming a type the
/// replica does not have, or a type drop that would leave a routine naming
/// it, is ChangeRecordConflict; the records in order replay.
fn craftedRecords() !void {
    reset();
    var held: [65536]u8 = undefined;
    // A routine naming a domain the replica has not seen.
    const domain_record = try capture("CREATE DOMAIN rd AS INT CHECK (VALUE > 0)");
    @memcpy(held[0..domain_record.len], domain_record);
    const domain_len = domain_record.len;
    const routine_record = try capture("CREATE FUNCTION rf(x rd) RETURNS rd LANGUAGE SQL AS $$SELECT x$$");
    try rejectRecord(routine_record, error.ChangeRecordConflict);
    var routine_copy: [65536]u8 = undefined;
    @memcpy(routine_copy[0..routine_record.len], routine_record);
    const routine_len = routine_record.len;
    try replica.applyChangeRecord(held[0..domain_len], &scratch);
    try replica.applyChangeRecord(routine_copy[0..routine_len], &scratch);
    try expect("SELECT rf(4)", "4");
    // An enum the same way.
    try run("CREATE TYPE re AS ENUM ('x', 'y')");
    try run("CREATE FUNCTION rg(m re) RETURNS re LANGUAGE SQL AS $$SELECT m$$");
    // The domain's drop without the routine's: the replica keeps rf.
    const drop_function = try capture("DROP FUNCTION rf(rd)");
    @memcpy(routine_copy[0..drop_function.len], drop_function);
    const drop_function_len = drop_function.len;
    const drop_domain = try capture("DROP DOMAIN rd");
    try rejectRecord(drop_domain, error.ChangeRecordConflict);
    @memcpy(held[0..drop_domain.len], drop_domain);
    const drop_domain_len = drop_domain.len;
    try replica.applyChangeRecord(routine_copy[0..drop_function_len], &scratch);
    try replica.applyChangeRecord(held[0..drop_domain_len], &scratch);
    // An enum type's drop the same way.
    const drop_rg = try capture("DROP FUNCTION rg(re)");
    @memcpy(routine_copy[0..drop_rg.len], drop_rg);
    const drop_rg_len = drop_rg.len;
    const drop_enum = try capture("DROP TYPE re");
    try rejectRecord(drop_enum, error.ChangeRecordConflict);
    @memcpy(held[0..drop_enum.len], drop_enum);
    const drop_enum_len = drop_enum.len;
    try replica.applyChangeRecord(routine_copy[0..drop_rg_len], &scratch);
    try replica.applyChangeRecord(held[0..drop_enum_len], &scratch);
    // A VARIADIC parameter names an enum's array type; the enum itself is
    // no array (ChangeRecordConflict).
    try run("CREATE TYPE ve AS ENUM ('a')");
    const enum_oid = try std.fmt.parseInt(u32, try query(&db, "SELECT oid FROM pg_type WHERE typname = 've'"), 10);
    const variadic_record = try capture("CREATE FUNCTION vf(VARIADIC xs ve[]) RETURNS int LANGUAGE SQL AS $$SELECT 1$$");
    const array_oid = enum_oid + 1;
    const pattern: [4]u8 = .{ @truncate(array_oid), @truncate(array_oid >> 8), @truncate(array_oid >> 16), @truncate(array_oid >> 24) };
    const at = std.mem.indexOf(u8, variadic_record, &pattern) orelse return error.MissingTypeOid;
    const element: [4]u8 = .{ @truncate(enum_oid), @truncate(enum_oid >> 8), @truncate(enum_oid >> 16), @truncate(enum_oid >> 24) };
    @memcpy(variadic_record[at..][0..4], &element);
    try rejectRecord(variadic_record, error.ChangeRecordConflict);
    @memcpy(variadic_record[at..][0..4], &pattern);
    try replica.applyChangeRecord(variadic_record, &scratch);
    try expect("SELECT vf('a', 'a')", "1");
    // DROP ... CASCADE drops both in one record, which replays.
    try run("CREATE DOMAIN rd2 AS TEXT");
    try run("CREATE FUNCTION rh() RETURNS SETOF rd2 LANGUAGE SQL AS $$SELECT 'a'::rd2$$");
    try run("DROP DOMAIN rd2 CASCADE");
    try sameState(&.{ "SELECT count(*) FROM pg_type WHERE typname IN ('rd', 're', 'rd2')", "SELECT count(*) FROM pg_proc WHERE proname IN ('rf', 'rg', 'rh', 'vf')" });
}

// ---- the wire ------------------------------------------------------------------

fn read16(input: []const u8) u16 {
    return (@as(u16, input[0]) << 8) | input[1];
}

fn read32(input: []const u8) u32 {
    return (@as(u32, read16(input[0..2])) << 16) | read16(input[2..4]);
}

fn frame(bytes: []const u8, tag: u8) ![]const u8 {
    var cursor = bytes;
    while (cursor.len >= 5) {
        const len: usize = read32(cursor[1..5]);
        if (len < 4 or len + 1 > cursor.len) break;
        if (cursor[0] == tag) return cursor[5 .. len + 1];
        cursor = cursor[len + 1 ..];
    }
    return error.MissingFrame;
}

fn wireQuery(wire_session: *Session, connection: *Store.Connection, command: []const u8) ![]const u8 {
    var packet: [512]u8 = undefined;
    packet[0] = 'Q';
    const length = command.len + 5;
    packet[1..5].* = .{ @intCast(length >> 24), @intCast((length >> 16) & 0xff), @intCast((length >> 8) & 0xff), @intCast(length & 0xff) };
    @memcpy(packet[5..][0..command.len], command);
    packet[length] = 0;
    const reply = try wire_session.handle(connection, packet[0 .. length + 1], &output);
    try check(reply.consumed == length + 1 and !reply.close and !reply.blocked);
    return output[0..reply.written];
}

/// RowDescription field `index`: its type OID, typlen and typmod.
fn field(description: []const u8, index: usize) ![3]i64 {
    var offset: usize = 2;
    for (0..index + 1) |current| {
        const end = std.mem.indexOfScalarPos(u8, description, offset, 0) orelse return error.MalformedFrame;
        if (current == index) {
            return .{ read32(description[end + 7 ..][0..4]), @as(i16, @bitCast(read16(description[end + 11 ..][0..2]))), @as(i32, @bitCast(read32(description[end + 13 ..][0..4]))) };
        }
        offset = end + 19;
    }
    unreachable;
}

fn oidOf(wire_session: *Session, connection: *Store.Connection, comptime name: []const u8) !i64 {
    const reply = try wireQuery(wire_session, connection, "SELECT oid FROM pg_type WHERE typname = '" ++ name ++ "'");
    const row = try frame(reply, 'D');
    return std.fmt.parseInt(i64, row[6..], 10);
}

/// RowDescription, messages and dependency lists recorded from native
/// PostgreSQL 18.7: a domain result reports its base type and typmod, a
/// domain array result its own array type, an enum (array) its type, also
/// for a CALL's INOUT parameter.
fn wireContracts() !void {
    var connection: Store.Connection = .{ .store = &store, .id = 1 };
    var wire_session: Session = .{};
    const startup = "\x00\x00\x00\x15\x00\x03\x00\x00user\x00ramsql\x00\x00";
    const initiated = try wire_session.handle(&connection, startup, &output);
    try check(initiated.consumed == startup.len and wire_session.startup);
    for ([_][]const u8{
        "CREATE DOMAIN money2 AS NUMERIC(10,2)",
        "CREATE DOMAIN posint AS INT CHECK (VALUE > 0)",
        "CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')",
        "CREATE TABLE t (k int, a posint)",
        "CREATE FUNCTION int_to_money2(i INT) RETURNS money2 LANGUAGE SQL AS $$SELECT (i / 100.0)::money2$$",
        "CREATE FUNCTION dbl(x posint) RETURNS posint LANGUAGE SQL AS $$SELECT x * 2$$",
        "CREATE FUNCTION up(m mood) RETURNS mood LANGUAGE SQL AS $$SELECT m$$",
        "CREATE FUNCTION fb(ps posint[]) RETURNS posint[] LANGUAGE SQL AS $$SELECT ps$$",
        "CREATE FUNCTION fm(ms mood[]) RETURNS mood[] LANGUAGE SQL AS $$SELECT ms$$",
        "CREATE PROCEDURE pr(x posint, INOUT y mood) LANGUAGE plpgsql AS $$BEGIN y := 'happy'; END$$",
    }) |command| _ = try frame(try wireQuery(&wire_session, &connection, command), 'C');
    const mood = try oidOf(&wire_session, &connection, "mood");
    const mood_array = try oidOf(&wire_session, &connection, "_mood");
    const posint_array = try oidOf(&wire_session, &connection, "_posint");
    const selected = try wireQuery(&wire_session, &connection, "SELECT int_to_money2(12345), dbl(3), up('ok'), fb('{1}'), fm('{sad}')");
    const description = try frame(selected, 'T');
    try check(std.mem.eql(i64, &(try field(description, 0)), &.{ 1700, -1, 655366 }));
    try check(std.mem.eql(i64, &(try field(description, 1)), &.{ 23, 4, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 2)), &.{ mood, 4, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 3)), &.{ posint_array, -1, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 4)), &.{ mood_array, -1, -1 }));
    try check(std.mem.eql(u8, try frame(selected, 'D'), "\x00\x05\x00\x00\x00\x06123.45\x00\x00\x00\x016\x00\x00\x00\x02ok\x00\x00\x00\x03{1}\x00\x00\x00\x05{sad}"));
    const from = try frame(try wireQuery(&wire_session, &connection, "SELECT * FROM int_to_money2(5)"), 'T');
    try check(std.mem.eql(i64, &(try field(from, 0)), &.{ 1700, -1, 655366 }));
    const called = try wireQuery(&wire_session, &connection, "CALL pr(1, 'ok')");
    try check(std.mem.eql(i64, &(try field(try frame(called, 'T'), 0)), &.{ mood, 4, -1 }));
    try check(std.mem.eql(u8, try frame(called, 'D'), "\x00\x01\x00\x00\x00\x05happy"));
    try check(std.mem.eql(u8, try frame(called, 'C'), "CALL\x00"));
    const invalid = try frame(try wireQuery(&wire_session, &connection, "SELECT dbl(-1)"), 'E');
    try check(std.mem.indexOf(u8, invalid, "C23514\x00Mvalue for domain posint violates check constraint \"posint_check\"\x00") != null);
    // DROP without CASCADE lists the routines among the dependents (the
    // array type's first, then creation order; a procedure is a function).
    const restricted = try frame(try wireQuery(&wire_session, &connection, "DROP DOMAIN posint"), 'E');
    try check(std.mem.indexOf(u8, restricted, "C2BP01\x00Mcannot drop type posint because other objects depend on it\x00" ++
        "Dfunction fb(posint[]) depends on type posint[]\ncolumn a of table t depends on type posint\nfunction dbl(posint) depends on type posint\nfunction pr(posint,mood) depends on type posint\x00") != null);
    const enum_restricted = try frame(try wireQuery(&wire_session, &connection, "DROP TYPE mood"), 'E');
    try check(std.mem.indexOf(u8, enum_restricted, "Dfunction fm(mood[]) depends on type mood[]\nfunction up(mood) depends on type mood\nfunction pr(posint,mood) depends on type mood\x00") != null);
    const cascaded = try wireQuery(&wire_session, &connection, "DROP DOMAIN posint CASCADE");
    try check(std.mem.indexOf(u8, try frame(cascaded, 'N'), "Mdrop cascades to 4 other objects\x00Ddrop cascades to function fb(posint[])\ndrop cascades to column a of table t\ndrop cascades to function dbl(posint)\ndrop cascades to function pr(posint,mood)\x00") != null);
    try check(std.mem.eql(u8, try frame(cascaded, 'C'), "DROP DOMAIN\x00"));
    const enum_cascaded = try wireQuery(&wire_session, &connection, "DROP TYPE mood CASCADE");
    try check(std.mem.indexOf(u8, try frame(enum_cascaded, 'N'), "Mdrop cascades to 2 other objects\x00Ddrop cascades to function fm(mood[])\ndrop cascades to function up(mood)\x00") != null);
}

/// Messages and RowDescription of the routine leftovers (native PostgreSQL
/// 18.7): CALL targets (make_callstmt_target), regprocedure input errors
/// and the regprocedure type on the wire.
fn wireLeftovers() !void {
    var connection: Store.Connection = .{ .store = &store, .id = 2 };
    var wire_session: Session = .{};
    const startup = "\x00\x00\x00\x15\x00\x03\x00\x00user\x00ramsql\x00\x00";
    const initiated = try wire_session.handle(&connection, startup, &output);
    try check(initiated.consumed == startup.len and wire_session.startup);
    for ([_][]const u8{
        "CREATE DOMAIN lp AS INT CHECK (VALUE > 0)",
        "CREATE PROCEDURE lpd(INOUT y lp) LANGUAGE plpgsql AS $$BEGIN y := y + 1; END$$",
        "CREATE PROCEDURE lpn(x int, INOUT lp) LANGUAGE plpgsql AS $$BEGIN NULL; END$$",
        "CREATE PROCEDURE lpi(INOUT y int) LANGUAGE plpgsql AS $$BEGIN y := y + 1; END$$",
        "CREATE FUNCTION lf(x lp) RETURNS int LANGUAGE SQL AS $$SELECT 1$$",
    }) |command| _ = try frame(try wireQuery(&wire_session, &connection, command), 'C');
    const named = try frame(try wireQuery(&wire_session, &connection, "DO $$DECLARE v int := 5; BEGIN CALL lpd(v); END$$"), 'E');
    try check(std.mem.indexOf(u8, named, "C42601\x00Mprocedure parameter \"y\" is an output parameter but corresponding argument is not writable\x00") != null);
    const positional = try frame(try wireQuery(&wire_session, &connection, "DO $$DECLARE v int := 1; BEGIN CALL lpn(1, v); END$$"), 'E');
    try check(std.mem.indexOf(u8, positional, "C42601\x00Mprocedure parameter 2 is an output parameter but corresponding argument is not writable\x00") != null);
    const constant = try frame(try wireQuery(&wire_session, &connection, "DO $$DECLARE v CONSTANT int := 5; BEGIN CALL lpi(v); END$$"), 'E');
    try check(std.mem.indexOf(u8, constant, "C22005\x00Mvariable \"v\" is declared CONSTANT\x00") != null);
    const selected = try wireQuery(&wire_session, &connection, "SELECT 'lf(lp)'::regprocedure, to_regprocedure('lf(lp)'), 'lf'::regproc");
    const description = try frame(selected, 'T');
    try check(std.mem.eql(i64, &(try field(description, 0)), &.{ 2202, 4, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 1)), &.{ 2202, 4, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 2)), &.{ 24, 4, -1 }));
    try check(std.mem.eql(u8, try frame(selected, 'D'), "\x00\x03\x00\x00\x00\x06lf(lp)\x00\x00\x00\x06lf(lp)\x00\x00\x00\x02lf"));
    const errors = [_]struct { []const u8, []const u8 }{
        .{ "SELECT 'lf(text)'::regprocedure", "C42883\x00Mfunction \"lf(text)\" does not exist\x00" },
        .{ "SELECT 'lf(nosuch)'::regprocedure", "C42704\x00Mtype \"nosuch\" does not exist\x00" },
        .{ "SELECT 'lf(x.y)'::regprocedure", "C3F000\x00Mschema \"x\" does not exist\x00" },
        .{ "SELECT 'lf'::regprocedure", "C22P02\x00Mexpected a left parenthesis\x00" },
        .{ "SELECT 'lf(lp'::regprocedure", "C22P02\x00Mexpected a right parenthesis\x00" },
        .{ "SELECT '()'::regprocedure", "C42602\x00Minvalid name syntax\x00" },
        .{ "SELECT 'x.lf(lp)'::regprocedure", "C42883\x00Mfunction \"x.lf(lp)\" does not exist\x00" },
    };
    for (errors) |entry| {
        const reply = try frame(try wireQuery(&wire_session, &connection, entry[0]), 'E');
        if (std.mem.indexOf(u8, reply, entry[1]) == null) std.debug.print("{s}: {s}\n", .{ entry[0], reply });
        try check(std.mem.indexOf(u8, reply, entry[1]) != null);
    }
}

pub fn main(init: std.process.Init) !void {
    const sections = [_]struct { name: []const u8, run: *const fn () anyerror!void }{
        .{ .name = "signatures", .run = &signatures },
        .{ .name = "calls", .run = &calls },
        .{ .name = "plpgsql", .run = &plpgsql },
        .{ .name = "dependencies", .run = &dependencies },
        .{ .name = "variadic", .run = &variadic },
        .{ .name = "loops", .run = &loops },
        .{ .name = "signature texts", .run = &grants },
        .{ .name = "concurrency", .run = &concurrency },
        .{ .name = "crafted records", .run = &craftedRecords },
        .{ .name = "returns", .run = &returns },
        .{ .name = "call targets", .run = &callTargets },
        .{ .name = "regprocedure", .run = &regprocedure },
        .{ .name = "regprocedure path", .run = &regprocedurePath },
        .{ .name = "wire", .run = &wireContracts },
        .{ .name = "wire leftovers", .run = &wireLeftovers },
    };
    for (sections) |section| {
        section.run() catch |err| {
            std.debug.print("domain-routines section '{s}' stopped after {d} assertions: {s}\n", .{ section.name, assertions, @errorName(err) });
            return err;
        };
    }
    var report: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"sql-domain-routines\",\"pass\":true,\"assertions\":{d},\"records_replayed\":{d}}}\n", .{ assertions, records_applied });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
