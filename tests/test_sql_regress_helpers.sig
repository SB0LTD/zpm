//! TEST BUILDS ONLY: PostgreSQL's regression-library functions (LANGUAGE C AS
//! '.../regress.so') as the pure-Sig helpers of Config.regress_helpers
//! (src/core/sql/regress_helpers.sig). Expected values are PostgreSQL
//! 18.7's (src/test/regress/expected). Product builds refuse LANGUAGE C:
//! contract-sql-routines-trig keeps that proven.
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 256,
    .nulls_first_ascending = false, .integer_bits = 32, .routines = 64, .triggers = 8, .catalog_objects = 64,
    .expr_nodes = 2048, .work_rows = 2048, .result_rows = 64, .subqueries = 32, .relations = 8,
    .regress_helpers = true });
var db: DB = .{};
var result: DB.Result = .{};
var assertions: usize = 0;

const lib = "'/usr/lib/postgresql/18/lib/regress.so'";

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("regress helpers contract failed at assertion {d}\n", .{assertions});
        return error.RegressHelpersContractFailed;
    }
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn fails(source: []const u8, wanted: anyerror) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("{s}: accepted\n", .{source});
        return error.RegressHelpersContractFailed;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}, expected {s}\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// Rows as `a|b;c|d` (NULL for NULL), engine text output.
fn rows(source: []const u8, wanted: []const u8) !void {
    try exec(source);
    var buffer: [2048]u8 = undefined;
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            buffer[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                buffer[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, &db.session, &cell_buffer);
            @memcpy(buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    if (!std.mem.eql(u8, buffer[0..at], wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, buffer[0..at], wanted });
    try check(std.mem.eql(u8, buffer[0..at], wanted));
}

/// A failure with PostgreSQL's message text.
fn failsWith(source: []const u8, wanted: anyerror, message: []const u8) !void {
    try fails(source, wanted);
    if (db.execute(source, &result)) |_| return error.RegressHelpersContractFailed else |err| {
        const report = db.errorReport(err) orelse {
            std.debug.print("{s}: no error report\n", .{source});
            return error.RegressHelpersContractFailed;
        };
        if (!std.mem.eql(u8, report.text(.message), message)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, report.text(.message), message });
        try check(std.mem.eql(u8, report.text(.message), message));
    }
}

fn canonical(path: []const u8, wanted: []const u8) !void {
    var source: [256]u8 = undefined;
    try rows(try std.fmt.bufPrint(&source, "SELECT test_canonicalize_path('{s}')", .{path}), wanted);
}

pub fn main(init: std.process.Init) !void {
    // Only the regression library is served, and only its known symbols.
    try fails("CREATE FUNCTION nolib() RETURNS boolean AS '/x/other.so', 'test_atomic_ops' LANGUAGE C", error.UndefinedFile);
    try fails("CREATE FUNCTION nosym() RETURNS boolean AS " ++ lib ++ ", 'nosuchsymbol' LANGUAGE C", error.UndefinedFile);
    try fails("CREATE FUNCTION nosym() RETURNS boolean AS " ++ lib ++ " LANGUAGE C", error.UndefinedFile);

    // create_view / select_views: interpt_pp.
    try exec("CREATE FUNCTION interpt_pp(path, path) RETURNS point AS " ++ lib ++ " LANGUAGE C STRICT");
    try rows("SELECT interpt_pp('[(0,0),(2,2)]'::path, '[(0,2),(2,0)]'::path)", "(1,1)");
    try rows("SELECT interpt_pp('[(0,0),(1,0),(1,4)]'::path, '[(0,2),(2,2)]'::path)", "(1,2)");
    try rows("SELECT interpt_pp('[(0,0),(1,0)]'::path, '[(0,1),(1,1)]'::path)", "NULL");
    try rows("SELECT interpt_pp(NULL, '[(0,1),(1,1)]'::path)", "NULL");

    // misc: overpaid and reverse_name.
    try exec("CREATE TABLE emp (name text, salary int4)");
    try exec("INSERT INTO emp VALUES ('sharon', 1000), ('jeff', 600), ('none', NULL)");
    try exec("CREATE FUNCTION overpaid(emp) RETURNS bool AS " ++ lib ++ " LANGUAGE C STRICT");
    try rows("SELECT name, overpaid(emp.*) FROM emp ORDER BY name", "jeff|f;none|NULL;sharon|t");
    try exec("CREATE FUNCTION reverse_name(name) RETURNS name AS " ++ lib ++ " LANGUAGE C STRICT");
    try rows("SELECT reverse_name('JBAAAA')", "AAAABJ");

    // triggers: trigger_return_old keeps the old row of an UPDATE.
    try exec("CREATE FUNCTION trigger_return_old() RETURNS trigger AS " ++ lib ++ " LANGUAGE C");
    try exec("CREATE TABLE trigtest (f1 int, f2 text)");
    try exec("CREATE TRIGGER trigger_return_old BEFORE INSERT OR DELETE OR UPDATE ON trigtest FOR EACH ROW EXECUTE PROCEDURE trigger_return_old()");
    try exec("INSERT INTO trigtest VALUES (1, 'foo')");
    try exec("UPDATE trigtest SET f2 = f2 || 'bar'");
    try rows("SELECT * FROM trigtest", "1|foo");
    try exec("DELETE FROM trigtest");
    try rows("SELECT count(*) FROM trigtest", "0");

    // lock / alter_generic / test_setup.
    try exec("CREATE FUNCTION test_atomic_ops() RETURNS bool AS " ++ lib ++ " LANGUAGE C");
    try rows("SELECT test_atomic_ops()", "t");
    try exec("CREATE FUNCTION test_opclass_options_func(internal) RETURNS void AS " ++ lib ++ ", 'test_opclass_options_func' LANGUAGE C");
    try exec("CREATE FUNCTION binary_coercible(oid, oid) RETURNS bool AS " ++ lib ++ ", 'binary_coercible' LANGUAGE C STRICT STABLE PARALLEL SAFE");
    try rows("SELECT binary_coercible(23, 23), binary_coercible(23, 2276), binary_coercible(23, 2277)", "t|t|f");

    // test_setup / rowtypes: expanded records.
    try exec("CREATE FUNCTION expanded_record_identity(anyelement) RETURNS anyelement AS " ++ lib ++ ", 'expanded_record_identity' LANGUAGE C STRICT");
    try exec("CREATE FUNCTION expanded_record_info(anyelement) RETURNS text AS " ++ lib ++ ", 'expanded_record_info' LANGUAGE C STRICT");
    try exec("CREATE FUNCTION expanded_record_field_text(anyelement, int) RETURNS text AS " ++ lib ++ ", 'expanded_record_field_text' LANGUAGE C STRICT");
    try exec("CREATE TYPE expanded_comp AS (f1 int, f2 text)");
    try rows("SELECT expanded_record_info(ROW(1, 'named')::expanded_comp)", "type expanded_comp, typmod is default: yes, natts 2");
    try rows("SELECT expanded_record_info(ROW(2, 'anonymous'))", "type record, typmod is default: no, natts 2");
    try rows("SELECT expanded_record_identity(ROW(3, 'roundtrip')::expanded_comp)", "(3,roundtrip)");
    try rows("SELECT expanded_record_field_text(ROW(5, 'field')::expanded_comp, 1), expanded_record_field_text(ROW(5, 'field')::expanded_comp, 2)", "5|field");
    try fails("SELECT expanded_record_field_text(ROW(5, 'field')::expanded_comp, 3)", error.InternalError);

    // misc_functions: canonicalize_path (expected/misc_functions.out).
    try exec("CREATE FUNCTION test_canonicalize_path(text) RETURNS text AS " ++ lib ++ " LANGUAGE C STRICT IMMUTABLE");
    try canonical("/", "/");
    try canonical("/./abc/def/", "/abc/def");
    try canonical("/./../abc/def", "/abc/def");
    try canonical("/./../../abc/def/", "/abc/def");
    try canonical("/abc/.././def/ghi", "/def/ghi");
    try canonical("/abc/./../def/ghi//", "/def/ghi");
    try canonical("/abc/def/../..", "/");
    try canonical("/abc/def/../../..", "/");
    try canonical("/abc/def/../../../../ghi/jkl", "/ghi/jkl");
    try canonical(".", ".");
    try canonical("./", ".");
    try canonical("./abc/..", ".");
    try canonical("abc/../", ".");
    try canonical("abc/../def", "def");
    try canonical("..", "..");
    try canonical("../abc/def", "../abc/def");
    try canonical("../abc/..", "..");
    try canonical("../abc/../def", "../def");
    try canonical("../abc/../../def/ghi", "../../def/ghi");
    try canonical("./abc/./def/.", "abc/def");
    try canonical("./abc/././def/.", "abc/def");
    try canonical("./abc/./def/.././ghi/../../../jkl/mno", "../jkl/mno");
    try exec("CREATE FUNCTION test_relpath() RETURNS void AS " ++ lib ++ " LANGUAGE C");
    try rows("SELECT test_relpath()", "");

    // encoding.
    try exec("CREATE FUNCTION test_bytea_to_text(bytea) RETURNS text AS " ++ lib ++ " LANGUAGE C STRICT");
    try exec("CREATE FUNCTION test_text_to_bytea(text) RETURNS bytea AS " ++ lib ++ " LANGUAGE C STRICT");
    try exec("CREATE FUNCTION test_mblen_func(text, text, text, int) RETURNS int AS " ++ lib ++ " LANGUAGE C STRICT");
    try exec("CREATE FUNCTION test_text_to_wchars(text, text) RETURNS int[] AS " ++ lib ++ " LANGUAGE C STRICT");
    try exec("CREATE FUNCTION test_wchars_to_text(text, int[]) RETURNS text AS " ++ lib ++ " LANGUAGE C STRICT");
    try exec("CREATE FUNCTION test_valid_server_encoding(text) RETURNS boolean AS " ++ lib ++ " LANGUAGE C STRICT");
    try rows("SELECT test_text_to_bytea(test_bytea_to_text('\\x63c3'))", "\\x63c3");
    try rows("SELECT test_mblen_func('pg_mblen_unbounded', 'UTF8', test_bytea_to_text('\\x636166c3'), 3)", "2");
    try fails("SELECT test_mblen_func('pg_mblen_with_len', 'UTF8', test_bytea_to_text('\\x636166c3'), 3)", error.CharacterNotInRepertoire);
    try fails("SELECT test_mblen_func('pg_mblen_range', 'UTF8', test_bytea_to_text('\\x636166c3'), 3)", error.CharacterNotInRepertoire);
    try fails("SELECT test_mblen_func('pg_mblen_cstr', 'UTF8', test_bytea_to_text('\\x636166c300'), 3)", error.CharacterNotInRepertoire);
    try rows("SELECT test_mblen_func('pg_encoding_mblen', 'GB18030', test_bytea_to_text('\\x636166c300'), 3)", "2");
    try rows("SELECT test_valid_server_encoding('UTF8'), test_valid_server_encoding('KOI8U'), test_valid_server_encoding('SJIS'), test_valid_server_encoding('nope')", "t|t|f|f");
    try rows("SELECT test_text_to_wchars('UTF8', test_bytea_to_text('\\x61c3a9'))", "{97,233}");
    try rows("SELECT test_text_to_wchars('EUC_JP', test_bytea_to_text('\\x8002'))", "{32770}");
    try rows("SELECT test_text_to_wchars('EUC_JP', test_bytea_to_text('\\x80'))", "{}");
    try rows("SELECT test_text_to_wchars('UTF8', test_bytea_to_text('\\xf7828384'))", "{1843396}");
    try rows("SELECT test_text_to_wchars('MULE_INTERNAL', test_bytea_to_text('\\x908283'))", "{9470595}");
    try rows("SELECT test_text_to_bytea(test_wchars_to_text('UTF8', '{1843396}'))", "\\xf7828384");
    try rows("SELECT test_text_to_bytea(test_wchars_to_text('EUC_TW', test_text_to_wchars('EUC_TW', test_bytea_to_text('\\x8e020304'))))", "\\x8e020304");
    try rows("SELECT test_text_to_bytea(test_wchars_to_text('MULE_INTERNAL', '{9470595}'))", "\\x908283");
    try rows("SELECT test_text_to_bytea(test_wchars_to_text('LATIN1', '{233}'))", "\\xe9");
    try rows("SELECT test_text_to_wchars('EUC_TW', test_bytea_to_text('\\x8e020304'))", "{-1912470780}");
    try rows("SELECT test_text_to_bytea(test_wchars_to_text('UTF8', test_text_to_wchars('UTF8', test_bytea_to_text('\\xfb82'))))", "\\xc3bbc282");

    // create_type (expected/create_type.out): widget and int44 (city_budget)
    // base types made the "old style" way, their I/O functions first.
    try exec("CREATE FUNCTION widget_in(cstring) RETURNS widget AS " ++ lib ++ " LANGUAGE C STRICT IMMUTABLE");
    try exec("CREATE FUNCTION widget_out(widget) RETURNS cstring AS " ++ lib ++ " LANGUAGE C STRICT IMMUTABLE");
    try exec("CREATE FUNCTION int44in(cstring) RETURNS city_budget AS " ++ lib ++ " LANGUAGE C STRICT IMMUTABLE");
    try exec("CREATE FUNCTION int44out(city_budget) RETURNS cstring AS " ++ lib ++ " LANGUAGE C STRICT IMMUTABLE");
    try exec("CREATE TYPE widget (internallength = 24, input = widget_in, output = widget_out, typmod_in = numerictypmodin, typmod_out = numerictypmodout, alignment = double)");
    try exec("CREATE TYPE city_budget (internallength = 16, input = int44in, output = int44out, element = int4, category = 'x', preferred = true)");
    // compute_return_type: no shell type for a typmod, an array or a
    // missing schema.
    try failsWith("CREATE FUNCTION bogus_in(cstring) RETURNS bogus_shell(123) AS " ++ lib ++ ", 'widget_in' LANGUAGE C STRICT IMMUTABLE", error.UndefinedObject, "type \"bogus_shell\" does not exist");
    try failsWith("CREATE FUNCTION bogus_in(cstring) RETURNS bogus_shell[] AS " ++ lib ++ ", 'widget_in' LANGUAGE C STRICT IMMUTABLE", error.UndefinedObject, "type \"bogus_shell[]\" does not exist");
    try failsWith("CREATE FUNCTION bogus_in(cstring) RETURNS nonexistent_schema.bogus_shell AS " ++ lib ++ ", 'widget_in' LANGUAGE C STRICT IMMUTABLE", error.UndefinedSchema, "schema \"nonexistent_schema\" does not exist");
    try rows("SELECT '(1,2,3)'::widget, '(-44,5.5,12)'::widget, ' ( 1e7 , -0.00001, 2.50 ) '::widget", "(1,2,3)|(-44,5.5,12)|(1e+07,-1e-05,2.5)");
    try failsWith("SELECT '(1,2)'::widget", error.InternalError, "invalid input syntax for type widget: \"(1,2)\"");
    // ERRCODE_INVALID_TEXT_REPRESENTATION.
    if (db.execute("SELECT '(1,2)'::widget", &result)) |_| return error.RegressHelpersContractFailed else |err| {
        const state = (db.errorReport(err) orelse return error.RegressHelpersContractFailed).sqlstate() orelse "";
        if (!std.mem.eql(u8, state, "22P02")) std.debug.print("widget sqlstate {s}\n", .{state});
        try check(std.mem.eql(u8, state, "22P02"));
    }
    // Hard errors even where input is soft.
    try rows("SELECT pg_input_is_valid('(1,2,3)', 'widget')", "t");
    try failsWith("SELECT pg_input_is_valid('(1,2)', 'widget')", error.InternalError, "invalid input syntax for type widget: \"(1,2)\"");
    try rows("SELECT pg_input_is_valid('{\"(1,2,3)\"}', 'widget[]')", "t");
    try failsWith("SELECT pg_input_is_valid('{\"(1,2)\"}', 'widget[]')", error.InternalError, "invalid input syntax for type widget: \"(1,2)\"");
    try rows("SELECT '{\"(1,2,3)\",NULL}'::widget[]", "{\"(1,2,3)\",NULL}");
    // A column of the type with a modifier, and its table's row type.
    try failsWith("CREATE TEMP TABLE mytab (foo widget(42,13,7))", error.InvalidParameterValue, "invalid NUMERIC type modifier");
    try exec("CREATE TEMP TABLE mytab (foo widget(42,13))");
    try rows("SELECT format_type(atttypid,atttypmod) FROM pg_attribute WHERE attrelid = 'mytab'::regclass AND attnum > 0", "widget(42,13)");
    try exec("INSERT INTO mytab VALUES ('(1,2,3)'), ('(-44,5.5,12)')");
    try rows("TABLE mytab", "(1,2,3);(-44,5.5,12)");
    try rows("SELECT pg_input_is_valid('(\"(1,2,3)\")', 'mytab')", "t");
    try failsWith("SELECT pg_input_is_valid('(\"(1,2)\")', 'mytab')", error.InternalError, "invalid input syntax for type widget: \"(1,2)\"");
    try exec("CREATE FUNCTION pt_in_widget(point, widget) RETURNS bool AS " ++ lib ++ " LANGUAGE C STRICT");
    try exec("CREATE OPERATOR <% (leftarg = point, rightarg = widget, procedure = pt_in_widget, commutator = >% , negator = >=%)");
    // A user type's typed literal (AexprConst func_name Sconst).
    try rows("SELECT point '(1,2)' <% widget '(0,0,3)' AS t,\n       point '(1,2)' <% widget '(0,0,1)' AS f", "t|f");
    try rows("SELECT city_budget '1, 2'", "1,2,0,0");
    // 42704 like 'x'::nosuchtype (its text is the protocol's).
    try fails("SELECT nosuchtype 'x'", error.UndefinedObject);
    try exec("CREATE TABLE city (name name, location box, budget city_budget)");
    try exec("INSERT INTO city VALUES ('Podunk', '(1,2),(3,4)', '100,127,1000'), ('Gotham', '(1000,34),(1100,334)', '123456,127,-1000,6789')");
    try rows("TABLE city", "Podunk|(3,4),(1,2)|100,127,1000,0;Gotham|(1100,334),(1000,34)|123456,127,-1000,6789");

    var buffer: [128]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-regress-helpers\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
