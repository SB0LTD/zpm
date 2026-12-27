//! User range types contract (range types lane): CREATE TYPE ... AS RANGE
//! (SUBTYPE, SUBTYPE_OPCLASS, COLLATION, CANONICAL, SUBTYPE_DIFF,
//! MULTIRANGE_TYPE_NAME) makes the range type, its multirange type and
//! their array types; the type names are the constructors; values,
//! operators and functions of the built-in ranges work for them; the
//! pg_type / pg_range rows, result type OIDs, pg_typeof, DROP TYPE with its
//! dependents and PostgreSQL's errors (SQLSTATE, message, DETAIL, HINT);
//! and change-record replay. Expected values and messages were checked
//! against native PostgreSQL 18.7 (src/test/regress rangetypes,
//! multirangetypes and test_setup).
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 4, .columns = 8, .rows_per_table = 16, .name_bytes = 63, .text_bytes = 256, .integer_bits = 32,
    .nulls_first_ascending = false, .work_rows = 1024, .result_rows = 32, .transactions = 4, .catalog_objects = 64, .schemas = 4 });
const Io = DB.Io;
var assertions: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};
var scratch: DB.ReplayScratch = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("range types contract failed at assertion {d}\n", .{assertions});
        return error.SqlRangeTypesContractFailed;
    }
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("failed: {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

var shown_buffer: [4096]u8 = undefined;

fn render(target: *const DB.Result, database: *DB) ![]const u8 {
    var at: usize = 0;
    for (0..target.row_count) |index| {
        if (index != 0) {
            shown_buffer[at] = ';';
            at += 1;
        }
        for (0..target.column_count) |column| {
            if (column != 0) {
                shown_buffer[at] = '|';
                at += 1;
            }
            const cell = &target.row(index)[column];
            var buffer: [Io.format_bytes]u8 = undefined;
            const text = if (cell.* == .null_value) "NULL" else try Io.format(cell, false, &database.session, &buffer);
            @memcpy(shown_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return shown_buffer[0..at];
}

/// Every row of a query, columns joined by '|' and rows by ';'.
fn rows(source: []const u8, expected: []const u8) !void {
    try exec(source);
    const got = try render(&result, &db);
    if (!std.mem.eql(u8, got, expected)) std.debug.print("{s}\n  got:      {s}\n  expected: {s}\n", .{ source, got, expected });
    try check(std.mem.eql(u8, got, expected));
}

/// Result column `index` is named `name`.
fn named(index: usize, name: []const u8) !void {
    const got = result.column_names[index].slice();
    if (!std.mem.eql(u8, got, name)) std.debug.print("column {d}: named {s}, expected {s}\n", .{ index, got, name });
    try check(std.mem.eql(u8, got, name));
}

/// Result column `index` reports type OID `oid` (its nominal type when the
/// column has one).
fn typed(index: usize, oid: u32) !void {
    const got = if (result.has_nominal_types and result.nominal_types[index].oid != 0) result.nominal_types[index].oid else sql.typeOid(result.column_types[index]);
    if (got != oid) std.debug.print("column {d}: type {d}, expected {d}\n", .{ index, got, oid });
    try check(got == oid);
}

/// `source` fails with `wanted` and, when given, PostgreSQL's message,
/// DETAIL and HINT; nothing stays pending.
fn rejects(source: []const u8, wanted: anyerror, message: ?[]const u8, detail: ?[]const u8, hint: ?[]const u8) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err);
        for ([_]?[]const u8{ message, detail, hint }, 0..) |text, field| {
            const want = text orelse continue;
            const got = if (report) |r| switch (field) {
                0 => r.text(.message),
                1 => r.text(.detail),
                else => r.text(.hint),
            } else "";
            if (!std.mem.eql(u8, got, want)) std.debug.print("{s}: field {d} \"{s}\", expected \"{s}\"\n", .{ source, field, got, want });
            try check(std.mem.eql(u8, got, want));
        }
    }
    try check(db.usage().pending_versions == 0 and db.usage().transactions == 0);
}

fn oidOf(source: []const u8) !u32 {
    try exec(source);
    try check(result.row_count == 1);
    return @intCast(result.row(0)[0].integer);
}

// ---- replay ------------------------------------------------------------------

var replay_primary: DB = .{};
var replay_replica: DB = .{};
var replay_left: DB.Result = .{};
var replay_right: DB.Result = .{};

/// Replays `statements` into a replica through change records; `probes`
/// answer the same text on both.
fn replay(statements: []const []const u8, probes: []const []const u8) !void {
    replay_primary = .{};
    replay_replica = .{};
    var r: DB.Result = .{};
    var record: [8192]u8 = undefined;
    for (statements) |source| {
        var used: usize = 0;
        replay_primary.executeChanges(source, &r, &record, &used, null, null) catch |err| {
            std.debug.print("replay source failed: {s}: {s}\n", .{ source, @errorName(err) });
            return err;
        };
        replay_replica.applyChangeRecord(record[0..used], &scratch) catch |err| {
            std.debug.print("replay apply failed: {s}: {s}\n", .{ source, @errorName(err) });
            return err;
        };
    }
    for (probes) |probe| {
        try replay_primary.execute(probe, &replay_left);
        var left: [4096]u8 = undefined;
        const left_text = try render(&replay_left, &replay_primary);
        @memcpy(left[0..left_text.len], left_text);
        try replay_replica.execute(probe, &replay_right);
        const right_text = try render(&replay_right, &replay_replica);
        if (!std.mem.eql(u8, left[0..left_text.len], right_text)) std.debug.print("replay differs: {s}\n  primary {s}\n  replica {s}\n", .{ probe, left[0..left_text.len], right_text });
        try check(std.mem.eql(u8, left[0..left_text.len], right_text));
    }
}

pub fn main() !void {
    // test_setup.sql's two range types.
    try exec("create type float8range as range (subtype = float8, subtype_diff = float8mi)");
    try exec("create type textrange as range (subtype = text, collation = \"C\")");

    // Values: input, output, constructors, operators and functions.
    try rows("select '[123.001, 5.e9)'::float8range @> 888.882::float8", "t");
    try rows("select float8range(-100.00007, '1.111113e9')", "[-100.00007,1111113000)");
    try named(0, "float8range");
    try rows("select '(1.5,2.5]'::float8range", "(1.5,2.5]");
    try named(0, "float8range");
    try rows("select float8range(1, 2, '[]') * float8range(1.5, 3), float8range(1, 2) + float8range(2, 3), lower(float8range(1.25, 2)), upper_inc(float8range(1, 2, '[]'))",
        "[1.5,2]|[1,3)|1.25|t");
    try rows("select '  empty  '::textrange, '(a,)'::textrange, '[,z]'::textrange, ' ( \" a \" \" a \", \" z \" \" z \" )  '::textrange",
        "empty|(a,)|(,z]|(\"  a   a \",\"  z   z  \")");
    try rows("select textrange('a', 'c') && textrange('b', 'd'), textrange('a', 'c') -|- textrange('c', 'd'), 'b'::text <@ textrange('a', 'c')", "t|t|t");
    // COLLATION "C": 'Z' sorts before 'a'.
    try rejects("select textrange('a', 'Z')", error.DataException, null, null, null);
    try rejects("select '[z,a]'::textrange", error.DataException, null, null, null);
    try rejects("select ''::textrange", error.InvalidTextRepresentation, null, null, null);
    try rejects("select '(a,))'::textrange", error.InvalidTextRepresentation, null, null, null);

    // The multirange types and their constructors.
    try rows("select textmultirange(textrange('a', 'c'), textrange('f', 'g')), textmultirange(), textrange('a', 'c')::textmultirange, 'empty'::textrange::textmultirange",
        "{[a,c),[f,g)}|{}|{[a,c)}|{}");
    try named(0, "textmultirange");
    try rows("select '{[1,2), [3,4]}'::float8multirange, multirange(float8range(1, 2)), range_merge('{[1,2), [3,4]}'::float8multirange)", "{[1,2),[3,4]}|{[1,2)}|[1,4]");
    try rows("select unnest(textmultirange(textrange('a', 'b'), textrange('d', 'e')))", "[a,b);[d,e)");
    try rows("select '{[1,5)}'::float8multirange @> 2.5::float8, '{[1,5)}'::float8multirange - '{[2,3)}'::float8multirange", "t|{[1,2),[3,5)}");

    // Catalog rows, result type OIDs and pg_typeof.
    const range_oid = try oidOf("select oid from pg_type where typname = 'float8range'");
    try check(range_oid >= 16384);
    try rows("select typtype, typcategory from pg_type where oid = 'float8range'::regtype", "r|R");
    try rows("select typname, typtype from pg_type where typname in ('_float8range', 'float8multirange', '_float8multirange') order by oid",
        "_float8range|b;float8multirange|m;_float8multirange|b");
    try rows("select rngsubtype::regtype::text, rngmultitypid::regtype::text, rngcollation, rngsubdiff::oid from pg_range where rngtypid = 'float8range'::regtype",
        "double precision|float8multirange|0|219");
    try rows("select rngsubtype::regtype::text, rngcollation from pg_range where rngtypid = 'textrange'::regtype", "text|950");
    try rows("select pg_typeof(float8range(1, 2))::text, pg_typeof('{}'::textmultirange)::text, pg_typeof(multirange(textrange('a', 'b')))::text", "float8range|textmultirange|textmultirange");
    try exec("select float8range(1, 2), '{}'::float8multirange");
    try typed(0, range_oid);
    try typed(1, range_oid + 2);

    // A table column of the range type; DROP TYPE needs CASCADE then.
    try exec("create table float8range_test(f8r float8range, i int)");
    try exec("insert into float8range_test values(float8range(-100.00007, '1.111113e9'), 42)");
    try rows("select * from float8range_test", "[-100.00007,1111113000)|42");
    try exec("select f8r from float8range_test");
    try typed(0, range_oid);
    try rows("select atttypid = 'float8range'::regtype from pg_attribute where attrelid = 'float8range_test'::regclass and attname = 'f8r'", "t");
    try rejects("drop type float8range", error.DependentObjects, "cannot drop type float8range because other objects depend on it",
        "column f8r of table float8range_test depends on type float8range", "Use DROP ... CASCADE to drop the dependent objects too.");
    try rejects("drop type float8multirange", error.DependentObjects, "cannot drop type float8multirange because type float8range requires it", null, "You can drop type float8range instead.");
    try exec("drop table float8range_test");

    // CREATE TYPE errors.
    try rejects("create type bogus_float8range as range (subtype=float8, subtype_diff=float4mi)", error.UndefinedFunction,
        "function float4mi(double precision, double precision) does not exist", null, null);
    try rejects("create type bogus as range (subtype=float8, color=red)", error.Syntax, "type attribute \"color\" not recognized", null, null);
    try rejects("create type bogus as range (collation=\"C\")", error.InvalidObjectDefinition, "type attribute \"subtype\" is required", null, null);
    try rejects("create type bogus as range (subtype=int4, collation=\"C\")", error.WrongObjectType, "range collation specified but subtype does not support collation", null, null);
    try rejects("create type bogus as range (subtype=nosuchtype)", error.UndefinedObject, "type \"nosuchtype\" does not exist", null, null);
    try rejects("create type textrange as range (subtype=text)", error.DuplicateObject, "type \"textrange\" already exists", null, null);
    try exec("create type intmultirange as (x int, y int)");
    try rejects("create type intrange as range(subtype=int)", error.DuplicateObject, "type \"intmultirange\" already exists",
        "Failed while creating a multirange type for type \"intrange\".", "You can manually specify a multirange type name using the \"multirange_type_name\" attribute.");
    try exec("drop type intmultirange");
    try rejects("create type textrange1 as range(subtype=text, multirange_type_name=int, collation=\"C\")", error.DuplicateObject, "type \"int4\" already exists", null, null);

    // Names: `range` becomes `multirange`, else `_multirange` is appended;
    // MULTIRANGE_TYPE_NAME names it.
    try exec("create type intr as range(subtype=int)");
    try rows("select intr_multirange(intr(1,10)), intr(1, 3)", "{[1,10)}|[1,3)");
    try exec("drop type intr");
    try rejects("select intr(1, 2)", error.UndefinedFunction, null, null, null);
    try exec("create type textrange1 as range(subtype=text, multirange_type_name=multirange_of_text, collation=\"C\")");
    try exec("create type textrange2 as range(subtype=text, collation=\"C\")");
    try rows("select multirange_of_text(textrange1('a','b'), textrange1('d','e')), textrange2('a','z') @> 'b'::text", "{[a,b),[d,e)}|t");
    // funcname_signature_string names the user range type (format_type_be).
    try rejects("select multirange_of_text(textrange2('a','Z'))", error.UndefinedFunction, "function multirange_of_text(textrange2) does not exist", null, null);
    try exec("drop type textrange1, textrange2");
    try rejects("select '{}'::multirange_of_text", error.UndefinedObject, null, null, null);

    // A range over a domain; dropping the domain cascades to it.
    try exec("create domain mydomain as int4");
    try exec("create type mydomainrange as range(subtype=mydomain)");
    try rows("select '[4,50)'::mydomainrange @> 7::mydomain, '{[4,50)}'::mydomainmultirange @> 7::mydomain", "t|t");
    try rejects("drop domain mydomain", error.DependentObjects, "cannot drop type mydomain because other objects depend on it", "type mydomainrange depends on type mydomain", null);
    try exec("drop domain mydomain cascade");
    try rejects("select '[1,2)'::mydomainrange", error.UndefinedObject, null, null, null);
    // range_in reads each bound through the subtype's input: a domain's
    // CHECK holds for a literal's bounds (without_overlaps.out).
    try exec("create domain int4_d as integer check (value <> 10)");
    try exec("create type int4_d_range as range (subtype = int4_d)");
    try exec("create table rd (r int4_d_range)");
    try rejects("insert into rd values ('[9,10)')", error.CheckViolation, "value for domain int4_d violates check constraint \"int4_d_check\"", null, null);
    try rejects("insert into rd values ('[10,11)')", error.CheckViolation, "value for domain int4_d violates check constraint \"int4_d_check\"", null, null);
    try exec("insert into rd values ('[1,9)'), ('[11,)'), ('empty')");
    try rows("select count(*) from rd", "3");
    try exec("drop table rd");
    try exec("drop domain int4_d cascade");

    // Types lane (round 12): a range constructor of one argument of the
    // range type is a cast; the multirange follows its range's owner and
    // privileges; a multirange may take a name only an array type holds
    // (moveArrayTypeName renames the array type).
    try rows("select int4range(int4range(1, 2))", "[1,2)");
    try exec("create type textrange1 as range(subtype=text, multirange_type_name=multitextrange1, collation=\"C\")");
    try rejects("alter type multitextrange1 owner to current_user", error.WrongObjectType, "cannot alter multirange type multitextrange1", null,
        "You can alter type textrange1, which will alter the multirange type as well.");
    try exec("alter type textrange1 owner to current_user");
    try rejects("revoke usage on type multitextrange1 from public", error.InvalidGrantOperation, "cannot set privileges of multirange types", null,
        "Set the privileges of the range type instead.");
    try exec("create type textrange2 as range(subtype=text, multirange_type_name=_textrange1, collation=\"C\")");
    try rows("select typname, typtype from pg_type where typname like '%textrange1' order by typname", "___textrange1|b;__textrange1|b;_multitextrange1|b;_textrange1|m;multitextrange1|m;textrange1|r");
    try exec("drop type textrange1, textrange2");

    // The multirange's schema needs CREATE only (LookupCreationNamespace),
    // not USAGE (multirangetypes: mr_sch.mr_type).
    try exec("grant create on schema public to public");
    try exec("create role regress_mr");
    try exec("create schema mr_sch");
    try exec("set role regress_mr");
    try rejects("create type mytype as range (subtype=int4, multirange_type_name=mr_sch.mr_type)", error.InsufficientPrivilege, "permission denied for schema mr_sch", null, null);
    try exec("reset role");
    try exec("grant create on schema mr_sch to regress_mr");
    try exec("set role regress_mr");
    try exec("create type mytype as range (subtype=int4, multirange_type_name=mr_sch.mr_type)");
    try exec("reset role");
    try exec("drop type mytype");
    try exec("drop schema mr_sch");
    try exec("drop role regress_mr");

    // Types lane (round 15): ranges of arrays and of composites
    // (rangetypes.sql); a composite type cannot contain a range over
    // itself; dropping the subtype cascades to the range.
    try exec("create type arrayrange as range (subtype=int4[])");
    try rows("select arrayrange(ARRAY[1,2], ARRAY[2,1])", "[\"{1,2}\",\"{2,1}\")");
    try rejects("select arrayrange(ARRAY[2,1], ARRAY[1,2])", error.DataException, "range lower bound must be less than or equal to range upper bound", null, null);
    try rows("select array[1,1] <@ arrayrange(array[1,2], array[2,1]), array[1,3] <@ arrayrange(array[1,2], array[2,1])", "f|t");
    try rows("select upper(arrayrange(array[1,2], array[2,1]))", "{2,1}");
    try rows("select arraymultirange(arrayrange(ARRAY[1,2], ARRAY[2,1]))", "{[\"{1,2}\",\"{2,1}\")}");
    try rows("select array[1,1] <@ arraymultirange(arrayrange(array[1,2], array[2,1])), array[1,3] <@ arraymultirange(arrayrange(array[1,2], array[2,1]))", "f|t");
    try exec("drop type arrayrange");
    try exec("create type two_ints as (a int, b int)");
    try exec("create type two_ints_range as range (subtype = two_ints)");
    try rows("select *, row_to_json(upper(t)) as u from (values (two_ints_range(row(1,2), row(3,4))), (two_ints_range(row(5,6), row(7,8)))) v(t)",
        "[\"(1,2)\",\"(3,4)\")|{\"a\":3,\"b\":4};[\"(5,6)\",\"(7,8)\")|{\"a\":7,\"b\":8}");
    try rejects("alter type two_ints add attribute c two_ints_range", error.InvalidTableDefinition, "composite type two_ints cannot be made a member of itself", null, null);
    try rows("select *, row_to_json(upper(t)) as u from (values (two_ints_multirange(two_ints_range(row(1,2), row(3,4)))), (two_ints_multirange(two_ints_range(row(5,6), row(7,8))))) v(t)",
        "{[\"(1,2)\",\"(3,4)\")}|{\"a\":3,\"b\":4};{[\"(5,6)\",\"(7,8)\")}|{\"a\":7,\"b\":8}");
    try rejects("alter type two_ints add attribute c two_ints_multirange", error.InvalidTableDefinition, "composite type two_ints cannot be made a member of itself", null, null);
    try exec("drop type two_ints cascade");
    try rejects("select two_ints_range(null, null)", error.UndefinedFunction, null, null, null);
    try exec("create role regress_subtype");
    try exec("create type mytype as (a int, b int)");
    try exec("revoke usage on type mytype from public");
    try exec("set role regress_subtype");
    try rejects("create type myrange as range (subtype = mytype)", error.InsufficientPrivilege, "permission denied for type mytype", null, null);
    try exec("reset role");
    try exec("grant usage on type mytype to regress_subtype");
    try exec("set role regress_subtype");
    try exec("create type myrange as range (subtype = mytype)");
    try exec("reset role");
    try rejects("drop type mytype", error.DependentObjects, "cannot drop type mytype because other objects depend on it", "type myrange depends on type mytype", null);
    try exec("drop type mytype cascade");
    try exec("drop role regress_subtype");

    // Range types named in routine signatures and DECLARE; the routines go
    // with their type.
    try exec("create type rf as range (subtype = float8)");
    try exec("create type rpair as (a int)");
    try exec("create type rpairs as range (subtype = rpair)");
    try exec("create function rf1(x rpairs) returns rpairs language sql as 'select x'");
    try exec("create function rf2(x rf) returns rf language plpgsql as 'declare y rf := x; begin return y; end'");
    try exec("create function rf3(x rf_multirange, y rf[]) returns int language sql as 'select 1'");
    try exec("do $$ declare v rf; m rf_multirange; a rf[]; begin v := '[1,2)'; m := '{[1,2)}'; a := array[v]; end $$");
    try rows("select rf1(rpairs(row(1)::rpair, row(2)::rpair)), pg_typeof(rf1(null))", "[\"(1)\",\"(2)\")|rpairs");
    try rows("select rf2('[1,2)'), rf2(rf(1, 2)), rf3(rf_multirange(rf(1, 2)), array[rf(1, 2)])", "[1,2)|[1,2)|1");
    try rejects("select rf1('[1,2)'::rf)", error.UndefinedFunction, null, null, null);
    try rejects("drop type rf", error.DependentObjects, "cannot drop type rf because other objects depend on it", null, null);
    try exec("drop type rf cascade");
    try rows("select proname from pg_proc where proname in ('rf1', 'rf2', 'rf3')", "rf1");
    try exec("drop type rpair cascade");

    // Durability: the types, a column of each and its values replay.
    try replay(&.{
        "create type arrayrange as range (subtype=int4[])",
        "create table ar(r arrayrange)",
        "insert into ar values (arrayrange(array[1,2], array[2,1])), (arrayrange(null, array[5]))",
    }, &.{
        "select * from ar",
        "select r @> array[1,5] from ar",
    });
    try replay(&.{
        "create type rf as range (subtype = float8)",
        "create function rf2(x rf, y rf[]) returns rf_multirange language sql as 'select rf_multirange(x)'",
    }, &.{"select rf2(rf(1, 2), null), pg_typeof(rf2(null, null))"});
    try replay(&.{
        "create type float8range as range (subtype = float8, subtype_diff = float8mi)",
        "create type textrange as range (subtype = text, collation = \"C\")",
        "create table t(r float8range, m textmultirange, a float8range[])",
        "insert into t values (float8range(1, 2), textmultirange(textrange('a', 'b'), textrange('c', 'd')), array[float8range(3, 4)])",
    }, &.{
        "select * from t",
        "select pg_typeof(r), pg_typeof(m), pg_typeof(a) from t",
        "select oid, typname, typtype, typarray from pg_type where oid >= 16384 order by oid",
        "select rngtypid, rngsubtype, rngmultitypid, rngcollation, rngsubdiff::oid from pg_range where rngtypid >= 16384",
    });

    std.debug.print("range types contract passed ({d} assertions)\n", .{assertions});
}
