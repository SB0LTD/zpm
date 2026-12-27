//! Versions of composite types (round 22; docs/SQL_COMPOSITE_VERSIONS.md):
//! ALTER TYPE / ALTER TABLE on row types whose values are stored, held by
//! cursors and variables. Expected values are PostgreSQL 18.7's
//! (attribute_version.out, rowtypes_alter.out). Every committed record is
//! applied to a replica that must answer like the primary.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 12, .columns = 8, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 256, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 2, .expr_nodes = 2048, .routines = 24, .triggers = 2, .rules = 1, .casts = 4,
    .routine_args = 6, .routine_bytes = 1024, .schemas = 4, .work_rows = 512, .catalog_objects = 48, .regress_helpers = true });

var assertions: usize = 0;
var failures: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
var text_buffer: [16384]u8 = undefined;
const altered = "row type of datum tuple was altered after the datum's creation";
const outdated = "using outdated tuple descriptor when deforming row type";

/// Counts a failure and goes on: one run shows them all.
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("composite versions contract: assertion {d} failed\n", .{assertions});
        failures += 1;
    }
}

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
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn same(source: []const u8, got: []const u8, wanted: []const u8) !void {
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn answer(target: *DB, source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}: {s}\n", .{ source, @errorName(err), target.messages.text(.message) });
        return err;
    };
    const text = render(target, &result) catch |err| {
        std.debug.print("{s}: output {s}: {s}\n", .{ source, @errorName(err), target.messages.text(.message) });
        return err;
    };
    try same(source, text, wanted);
}

/// The primary's answer.
fn expect(source: []const u8, wanted: []const u8) !void {
    try answer(&db, source, wanted);
}

/// Some line of the answer holds `part`.
fn contains(source: []const u8, part: []const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    db.messages.reset();
    try db.execute(source, &result);
    try check(std.mem.indexOf(u8, try render(&db, &result), part) != null);
}

/// The answer of the primary and of the replica its log made.
fn both(source: []const u8, wanted: []const u8) !void {
    try answer(&db, source, wanted);
    try answer(&replica, source, wanted);
}

/// A statement, its record replayed.
fn run(source: []const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}: {s}\n", .{ source, @errorName(err), db.messages.text(.message) });
        return err;
    };
    if (used != 0) replica.applyChangeRecord(record[0..used], &scratch) catch |err| {
        std.debug.print("replay of {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// The statement (or its output) fails with `state` and `message`.
fn failsOn(target: *DB, source: []const u8, state: []const u8, message: []const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    target.messages.reset();
    const raised: []const u8 = blk: {
        target.execute(source, &result) catch |err| break :blk @errorName(err);
        _ = render(target, &result) catch |err| break :blk @errorName(err);
        break :blk "";
    };
    const before = failures;
    defer if (failures != before) std.debug.print("  raised {s}\n", .{raised});
    const failed = raised.len != 0;
    if (!failed) std.debug.print("accepted: {s}\n", .{source});
    try check(failed);
    try same(source, target.messages.text(.message), message);
    if (state.len != 0) try same(source, target.messages.sqlstate() orelse namedState(raised), state);
}

/// The SQLSTATE the wire layer gives an error that carries none
/// (postgres.sig), for the errors raised here.
fn namedState(name: []const u8) []const u8 {
    const states = [_][2][]const u8{
        .{ "InvalidTextRepresentation", "22P02" }, .{ "CheckViolation", "23514" },         .{ "DataException", "22000" },
        .{ "UnsupportedStatement", "0A000" },      .{ "InvalidTableDefinition", "42P16" }, .{ "DependentObjects", "2BP01" },
        .{ "TypeMismatch", "42804" },
    };
    for (states) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return "";
}

fn fails(source: []const u8, state: []const u8, message: []const u8) !void {
    try failsOn(&db, source, state, message);
}

/// ADD, DROP ATTRIBUTE and same-statement mixes over stored values.
fn stored() !void {
    try run("CREATE TYPE ct AS (a int, b text)");
    try run("CREATE TABLE s(k int, c ct, l ct[])");
    try run("INSERT INTO s VALUES (1, ROW(1,'x'), ARRAY[ROW(10,'p')::ct])");
    try run("ALTER TYPE ct ADD ATTRIBUTE d int");
    try both("SELECT c, l FROM s", "(1,x,)|{\"(10,p,)\"}");
    try both("SELECT (c).d IS NULL, (c).b FROM s", "t|x");
    try run("INSERT INTO s VALUES (2, ROW(2,'y',22), NULL)");
    try both("SELECT c FROM s ORDER BY k", "(1,x,);(2,y,22)");
    // A dropped attribute's values are gone; the later ones move up.
    try run("ALTER TYPE ct DROP ATTRIBUTE a");
    try both("SELECT c, (c).b, (c).d FROM s ORDER BY k", "(x,)|x|NULL;(y,22)|y|22");
    try run("INSERT INTO s VALUES (3, ROW('z',33), NULL)");
    try run("ALTER TYPE ct ADD ATTRIBUTE a text, DROP ATTRIBUTE b");
    try both("SELECT c, (c).a IS NULL, (c).d FROM s ORDER BY k", "(,)|t|NULL;(22,)|t|22;(33,)|t|33");
    try run("INSERT INTO s VALUES (4, ROW(44,'new'), NULL)");
    try both("SELECT c FROM s WHERE k = 4", "(44,new)");
    try run("ALTER TYPE ct RENAME ATTRIBUTE d TO e");
    try both("SELECT (c).e FROM s ORDER BY k", "NULL;22;33;44");
    // Old and new values are equal when their attributes are.
    try run("INSERT INTO s VALUES (5, ROW(33,NULL), NULL)");
    try both("SELECT count(DISTINCT c) FROM s", "4");
    try both("SELECT x.k, y.k FROM s x JOIN s y ON x.c = y.c AND x.k < y.k", "3|5");
    try both("SELECT c, count(*) FROM s GROUP BY c ORDER BY 1", "(22,)|1;(33,)|2;(44,new)|1;(,)|1");
    try both("SELECT row_to_json(c) FROM s WHERE k = 2", "{\"e\":22,\"a\":null}");
    try both("SELECT c IS NULL FROM s ORDER BY k", "t;f;f;f;f");
    // ALTER ATTRIBUTE TYPE of a stored type is refused, as in PostgreSQL.
    try fails("ALTER TYPE ct ALTER ATTRIBUTE a TYPE int", "", "cannot alter type \"ct\" because column \"s.c\" uses it");
    // UPDATE stores today's attributes.
    try run("UPDATE s SET c.a = 'set' WHERE k = 2");
    try both("SELECT c FROM s WHERE k = 2", "(22,set)");
    // An index compares stored values: no reshaping under one.
    try run("CREATE INDEX s_c ON s (c)");
    try fails("ALTER TYPE ct DROP ATTRIBUTE a", "", "cannot alter type \"ct\" because an index on column \"s.c\" uses it");
    try run("DROP TABLE s");
    try run("DROP TYPE ct");
    // sqljson_queryfuncs.sql: an error names the place of a whole-row
    // reference, its row type altered or not.
    try run("CREATE TABLE jp (path text)");
    const whole_row = "SELECT json_value('\"aaa\"', jp RETURNING json) FROM jp";
    for (0..2) |altered_since| {
        if (altered_since != 0) try run("ALTER TABLE jp ADD COLUMN extra int");
        try fails(whole_row, "", "JSON path expression must be of type jsonpath, not of type jp");
        try check(db.messages.position == std.mem.indexOf(u8, whole_row, "jp").? + 1);
    }
    try run("DROP TABLE jp");
}

/// Values nested in another composite type and in anonymous records.
fn nested() !void {
    try run("CREATE TYPE inn AS (a int, b text)");
    try run("CREATE TYPE outr AS (i inn, n int)");
    try run("CREATE TABLE n(o outr)");
    try run("INSERT INTO n VALUES (ROW(ROW(1,'x')::inn, 5))");
    try run("ALTER TYPE inn DROP ATTRIBUTE a");
    try run("ALTER TYPE inn ADD ATTRIBUTE c int");
    try both("SELECT o, (o).i, ((o).i).b, ((o).i).c, (o).n FROM n", "(\"(x,)\",5)|(x,)|x|NULL|5");
    try run("INSERT INTO n VALUES (ROW(ROW('x',NULL)::inn, 5))");
    try both("SELECT DISTINCT o FROM n", "(\"(x,)\",5)");
    try run("DROP TABLE n");
    try run("DROP TYPE outr");
    try run("DROP TYPE inn");
}

/// A table's row type (alter_table).
fn tables() !void {
    try run("CREATE TABLE r(a int, b text)");
    try run("CREATE TABLE h(k int, v r)");
    try run("INSERT INTO h VALUES (1, ROW(1,'one'))");
    try run("ALTER TABLE r ADD COLUMN c int");
    try run("INSERT INTO h VALUES (2, ROW(2,'two',3))");
    try both("SELECT v, (v).c FROM h ORDER BY k", "(1,one,)|NULL;(2,two,3)|3");
    try run("ALTER TABLE r DROP COLUMN a");
    try both("SELECT v, (v).b, (v).c FROM h ORDER BY k", "(one,)|one|NULL;(two,3)|two|3");
    try fails("ALTER TABLE r ALTER COLUMN b TYPE varchar", "", "cannot alter table \"r\" because column \"h.v\" uses its row type");
    try run("DROP TABLE h");
    try run("DROP TABLE r");
}

/// A type without attributes; the attributes shown by pg_attribute.
fn zero() !void {
    try run("CREATE TYPE z AS ()");
    try run("CREATE TABLE zt(c z)");
    try run("INSERT INTO zt VALUES (ROW()::z)");
    try run("ALTER TYPE z ADD ATTRIBUTE a int");
    try both("SELECT c, (c).a FROM zt", "()|NULL");
    try run("ALTER TYPE z ADD ATTRIBUTE b int, ADD ATTRIBUTE d int");
    try both("SELECT count(DISTINCT attoptions[1]), bool_and(attoptions[1] LIKE 'pg\\_attver=%') FROM pg_attribute WHERE attrelid = 'z'::regclass", "2|t");
    try run("DROP TABLE zt");
    try run("DROP TYPE z");
}

/// A statement of transaction `slot` and its rendered rows.
fn within(slot: u16, source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}: {s}\n", .{ source, @errorName(err), db.messages.text(.message) });
        return err;
    };
    const text = render(&db, &result) catch |err| {
        std.debug.print("{s}: output {s}: {s}\n", .{ source, @errorName(err), db.messages.text(.message) });
        return check(false);
    };
    try same(source, text, wanted);
}

fn failsWithin(slot: u16, source: []const u8, message: []const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    db.messages.reset();
    const failed = blk: {
        db.statement(slot, source, &result, .{}) catch break :blk true;
        _ = render(&db, &result) catch break :blk true;
        break :blk false;
    };
    if (!failed) std.debug.print("accepted: {s}\n", .{source});
    try check(failed);
    try same(source, db.messages.text(.message), message);
}

/// Values formed before an ALTER ... TYPE, held by cursors.
fn cursors() !void {
    try expect("CREATE TYPE ig AS (a bytea, b bytea)", "");
    const slot = try db.begin();
    try within(slot, "DECLARE c_ig SCROLL CURSOR FOR SELECT ROW('\\x4649584d45', '\\x464958544f4f')::ig", "");
    try within(slot, "FETCH FIRST FROM c_ig", "(\"\\\\x4649584d45\",\"\\\\x464958544f4f\")");
    try within(slot, "ALTER TYPE ig ALTER ATTRIBUTE a TYPE bytea", "");
    try within(slot, "SHOW composite_type_mismatch", "error");
    try within(slot, "SET composite_type_mismatch = warn", "");
    try within(slot, "FETCH FIRST FROM c_ig", "(\"\\\\x4649584d45\",\"\\\\x464958544f4f\")");
    try within(slot, "SET composite_type_mismatch = disabled", "");
    try within(slot, "FETCH FIRST FROM c_ig", "(\"\\\\x4649584d45\",\"\\\\x464958544f4f\")");
    try within(slot, "RESET composite_type_mismatch", "");
    try failsWithin(slot, "FETCH FIRST FROM c_ig", altered);
    try same("hint", db.messages.text(.hint), "See server log for additional details.");
    try same("state", db.messages.sqlstate() orelse "", "22P07");
    db.abort(slot);
    // The ALTER is gone with its stamp.
    try expect("SELECT ROW('a','b')::ig", "(\"\\\\x61\",\"\\\\x62\")");
    try expect("CREATE ROLE nosuper", "");
    try expect("SET ROLE nosuper", "");
    try fails("SET composite_type_mismatch = disabled", "", "permission denied to set parameter \"composite_type_mismatch\"");
    try expect("RESET ROLE", "");
    try expect("DROP TYPE ig", "");
}

/// attribute_version: values and types from before versions.
fn unversioned() !void {
    const lib = "'/usr/lib/postgresql/18/lib/regress.so'";
    try expect("CREATE FUNCTION make_tuple_unversioned(anyelement) RETURNS anyelement AS " ++ lib ++ " LANGUAGE C STRICT", "");
    try expect("CREATE TYPE od AS (c1 int)", "");
    try expect("CREATE TABLE ot(key text, c od)", "");
    try expect("INSERT INTO ot VALUES ('1u', make_tuple_unversioned(ROW(1)::od)), ('1w', ROW(1)::od)", "");
    try expect("ALTER TYPE od ADD ATTRIBUTE c2 bytea", "");
    try expect("INSERT INTO ot VALUES ('2u', make_tuple_unversioned(ROW(2,'\\x46')::od)), ('2w', ROW(2,'\\x46')::od)", "");
    // Every attribute has a version, the values do not: rejected.
    try fails("SELECT c FROM ot WHERE key = '1u'", "22P07", altered);
    try expect("SELECT c FROM ot WHERE key = '1w'", "(1,)");
    try reset("od");
    try expect("SELECT count(attoptions) FROM pg_attribute WHERE attrelid = 'od'::regclass", "0");
    try expect("INSERT INTO ot VALUES ('2z', ROW(2,'\\x46')::od)", "");
    try expect("ALTER TYPE od ADD ATTRIBUTE c3 int", "");
    try expect("INSERT INTO ot VALUES ('3u', make_tuple_unversioned(ROW(3,'\\x46',333)::od)), ('3v', ROW(3,'\\x46',333)::od)", "");
    try expect("SELECT c FROM ot WHERE key = '1u'", "(1,,)");
    try expect("SELECT c FROM ot WHERE key = '2u'", "(2,\"\\\\x46\",)");
    try expect("SELECT c FROM ot WHERE key = '2z'", "(2,\"\\\\x46\",)");
    try fails("SELECT c FROM ot WHERE key = '3u'", "22P07", altered);
    try fails("SELECT c FROM ot WHERE key = '1w'", "22P07", outdated);
    try fails("SELECT c FROM ot WHERE key = '2w'", "22P07", outdated);
    try expect("SELECT c FROM ot WHERE key = '3v'", "(3,\"\\\\x46\",333)");
    try expect("CREATE TYPE dv AS (a int, b int)", "");
    try fails("SELECT (make_tuple_unversioned(ROW(1, 2)::dv)).b", "22P07", altered);
    try reset("dv");
    try expect("SELECT (make_tuple_unversioned(ROW(1, 2)::dv)).b", "2");
}

/// rowtypes_alter: PL/pgSQL variables that outlive an ALTER.
fn variables() !void {
    try expect("CREATE TYPE rt AS (a int, b bytea)", "");
    try fails("DO $$ DECLARE v rt; BEGIN v := ROW(1, '\\x46'::bytea)::rt; ALTER TYPE rt ALTER ATTRIBUTE b TYPE text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    try fails("DO $$ DECLARE v rt; t text; BEGIN v := ROW(1, '\\x46'::bytea)::rt; ALTER TYPE rt ALTER ATTRIBUTE b TYPE text; t := (v).b; END $$", "22P07", altered);
    try fails("DO $$ DECLARE v rt[]; BEGIN v := ARRAY[ROW(1, '\\x46'::bytea)::rt]; ALTER TYPE rt ALTER ATTRIBUTE b TYPE text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    try fails("DO $$ DECLARE r record; BEGIN r := ROW('(1,\\\\x46)'::rt); ALTER TYPE rt ALTER ATTRIBUTE b TYPE text; RAISE NOTICE 'r: %', r; END $$", "22P07", altered);
    // The rolled back statements left the type as it was.
    try expect("SELECT ROW(1, '\\x46'::bytea)::rt", "(1,\"\\\\x46\")");
    // Attributes added or dropped after the value was formed.
    try expect("CREATE FUNCTION grown() RETURNS text LANGUAGE plpgsql AS $$ DECLARE v rt; BEGIN v := ROW(1, '\\x46'::bytea)::rt; ALTER TYPE rt ADD ATTRIBUTE c int; RETURN v::text; END $$", "");
    try expect("SELECT grown()", "(1,\"\\\\x46\",)");
    try expect("CREATE FUNCTION shrunk() RETURNS text LANGUAGE plpgsql AS $$ DECLARE v rt; BEGIN v := ROW(1, '\\x46'::bytea, 3)::rt; ALTER TYPE rt DROP ATTRIBUTE b; RETURN v::text; END $$", "");
    try expect("SELECT shrunk()", "(1,3)");
    // A later attribute of a value that ends before the altered one.
    try fails("DO $$ DECLARE v rt; BEGIN v := ROW(1, 3)::rt; ALTER TYPE rt ADD ATTRIBUTE d int; ALTER TYPE rt ALTER ATTRIBUTE a TYPE text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    // The same in a table's row type; a table without a stored value.
    try expect("CREATE TABLE rb(a int, b bytea)", "");
    try expect("INSERT INTO rb VALUES (1, '\\x46')", "");
    try fails("DO $$ DECLARE v rb; BEGIN SELECT * INTO v FROM rb; ALTER TABLE rb ALTER COLUMN b TYPE text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    try expect("SELECT rb FROM rb", "(1,\"\\\\x46\")");
    // An attribute added, rolled back with its block and added again.
    try fails("DO $$ DECLARE v rt; BEGIN BEGIN ALTER TYPE rt ADD ATTRIBUTE d bytea; v := '(1,3,x)'::rt; RAISE EXCEPTION 'undo'; EXCEPTION WHEN raise_exception THEN NULL; END; ALTER TYPE rt ADD ATTRIBUTE d text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    // A trigger returning a row formed before the ALTER.
    try expect("CREATE FUNCTION trg() RETURNS trigger LANGUAGE plpgsql AS $$ DECLARE v rt; BEGIN v := ROW(1, 3)::rt; ALTER TYPE rt ALTER ATTRIBUTE a TYPE bigint; RETURN v; END $$", "");
    try expect("CREATE TABLE tt(a int, b int)", "");
    try expect("CREATE TRIGGER trg BEFORE INSERT ON tt FOR EACH ROW EXECUTE FUNCTION trg()", "");
    try fails("INSERT INTO tt VALUES (0, NULL)", "22P07", altered);
}

/// rowtypes_alter: assignments between variables and to them, FOR rows, a
/// variable stored unread, and the error contexts at a function's end.
fn assigned() !void {
    const incompatible = "assigned value is incompatible with the variable's type";
    try expect("CREATE TYPE av AS (b bytea)", "");
    try expect("CREATE TYPE ap AS (a int, b bytea)", "");
    try expect("CREATE TYPE ai AS (c ap)", "");
    // A variable's row has the definition its variable was first used with.
    try fails("DO $$ DECLARE r1 av; r2 av; BEGIN SELECT '\\x46'::bytea INTO r1; ALTER TYPE av ALTER ATTRIBUTE b TYPE text; r2 := ROW('new')::av; r2 := r1; END $$", "55000", incompatible);
    try same("detail", db.messages.text(.detail), "A variable can retain the type definition established when it was first used.");
    try fails("DO $$ DECLARE r1 av; r2 av; BEGIN r1 := ROW('\\x46')::av; ALTER TYPE av ALTER ATTRIBUTE b TYPE text; r2 := r1; END $$", "55000", incompatible);
    try fails("DO $$ DECLARE r1 av; r2 av; BEGIN r2 := ROW('\\x46')::av; ALTER TYPE av ALTER ATTRIBUTE b TYPE text; r1 := ROW('x')::av; r2 := r1; END $$", "55000", incompatible);
    // A value formed later than the variable's, from an expression.
    try fails("DO $$ DECLARE r av; BEGIN r := ROW('\\x46')::av; ALTER TYPE av ALTER ATTRIBUTE b TYPE text; r := ROW('x')::av; END $$", "22P07", outdated);
    // To itself, and between two variables of the old definition.
    try expect("DO $$ DECLARE r1 av; r2 av; BEGIN r1 := ROW('\\x46')::av; r2 := ROW('\\x47')::av; ALTER TYPE av ALTER ATTRIBUTE b TYPE text; r1 := r1; r2 := r1; END $$", "");
    // Strings, arrays and nested rows without a cast (COERCION_PLPGSQL).
    try expect("CREATE FUNCTION asg() RETURNS text LANGUAGE plpgsql AS $$ DECLARE r ap; l ap[]; m av[]; n ai; BEGIN r := '(1,\\\\x46)'; l := ARRAY['(2,\\\\x47)']; m := ARRAY[ROW('\\x48')]; n := ROW(ROW(3, '\\x49'::bytea)); RETURN r::text || l::text || m::text || (n.c).a; END $$", "");
    try expect("SELECT asg()", "(1,\"\\\\x46\"){\"(2,\\\"\\\\\\\\x47\\\")\"}{\"(\\\"\\\\\\\\x48\\\")\"}3");
    try fails("DO $$ DECLARE r ap; BEGIN r := 5; END $$", "22P02", "malformed record literal: \"5\"");
    // A FOR loop's only column is a field of the record variable.
    try expect("CREATE FUNCTION frow() RETURNS text LANGUAGE plpgsql AS $$ DECLARE r record; v ap; t text := ''; BEGIN FOR r IN SELECT ROW(g, NULL)::ap AS c FROM generate_series(1, 2) g LOOP v := r.c; t := t || v.a || r::text; END LOOP; RETURN t; END $$", "");
    try expect("SELECT frow()", "1(\"(1,)\")2(\"(2,)\")");
    // Stored unread, read later.
    try expect("CREATE FUNCTION sunk() RETURNS text LANGUAGE plpgsql AS $$ DECLARE r av; BEGIN r := ROW('\\x46')::av; ALTER TYPE av ALTER ATTRIBUTE b TYPE text; CREATE TABLE sink (c av); INSERT INTO sink VALUES (r); RETURN 'stored'; END $$", "");
    try expect("SELECT sunk()", "stored");
    try fails("SELECT c FROM sink", "22P07", altered);
    try expect("UPDATE sink SET c = NULL", "");
    try expect("SELECT c IS NULL FROM sink", "t");
    // The contexts at a function's end.
    try expect("CREATE FUNCTION ctx(q text) RETURNS text LANGUAGE plpgsql AS $$ DECLARE c text; BEGIN EXECUTE q; RETURN 'ok'; EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS c = PG_EXCEPTION_CONTEXT; RETURN sqlerrm || '|' || split_part(c, E'\\n', 1); END $$", "");
    try expect("CREATE TYPE ad AS (a int, b bytea)", "");
    try expect("CREATE FUNCTION other() RETURNS ad LANGUAGE plpgsql AS $$ DECLARE v ap; BEGIN v := ROW(1, '\\x46'::bytea)::ap; ALTER TYPE ap ALTER ATTRIBUTE b TYPE text; RETURN v; END $$", "");
    try expect("SELECT ctx('SELECT other()')", altered ++ "|PL/pgSQL function other() while casting return value to function's return type");
    try expect("CREATE FUNCTION tgr() RETURNS trigger LANGUAGE plpgsql AS $$ DECLARE v ap; BEGIN v := ROW(1, '\\x46'::bytea)::ap; ALTER TYPE ap ALTER ATTRIBUTE b TYPE text; RETURN v; END $$", "");
    try expect("CREATE TABLE tgt(a int, b bytea)", "");
    try expect("CREATE TRIGGER tgr BEFORE INSERT ON tgt FOR EACH ROW EXECUTE FUNCTION tgr()", "");
    try expect("SELECT ctx('INSERT INTO tgt VALUES (0, NULL)')", altered ++ "|SQL statement \"INSERT INTO tgt VALUES (0, NULL)\"");
}

/// Row types altered after a cursor's DECLARE or OPEN, and by a function of
/// the running statement.
fn planned() !void {
    try expect("CREATE TYPE pa AS (a int, b bytea)", "");
    var slot = try db.begin();
    // Rows are text, computed at DECLARE here; PostgreSQL reads the constant
    // for each.
    try within(slot, "DECLARE pc CURSOR FOR WITH w AS (SELECT '(1,\\\\x46)'::pa AS r) SELECT r::text FROM w UNION ALL SELECT r::text FROM w", "");
    try within(slot, "FETCH NEXT FROM pc", "(1,\"\\\\x46\")");
    try within(slot, "ALTER TYPE pa ALTER ATTRIBUTE b TYPE text", "");
    try failsWithin(slot, "FETCH NEXT FROM pc", altered);
    db.abort(slot);
    // A query without FROM runs at the first FETCH.
    slot = try db.begin();
    try within(slot, "DECLARE pn CURSOR FOR SELECT '(1,\\\\x46)'::pa", "");
    try within(slot, "ALTER TYPE pa ALTER ATTRIBUTE b TYPE text", "");
    try failsWithin(slot, "FETCH ALL FROM pn", altered);
    db.abort(slot);
    // An attribute added or dropped does no harm.
    slot = try db.begin();
    try within(slot, "DECLARE pg CURSOR FOR SELECT ('(1,\\\\x46)'::pa).a UNION ALL SELECT 2", "");
    try within(slot, "ALTER TYPE pa ADD ATTRIBUTE c int", "");
    try within(slot, "FETCH NEXT FROM pg", "1");
    db.abort(slot);
    // PL/pgSQL's OPEN and FETCH.
    try fails("DO $$ DECLARE r record; c CURSOR FOR SELECT NULL UNION ALL SELECT '(1,\\\\x46)'::pa::text; BEGIN OPEN c; FETCH c INTO r; ALTER TYPE pa ALTER ATTRIBUTE b TYPE text; FETCH c INTO r; END $$", "22P07", altered);
    // A FETCH whose rows cannot be printed leaves the cursor usable.
    try expect("CREATE TABLE pt (c pa)", "");
    try expect("INSERT INTO pt VALUES (ROW(1, '\\x46'))", "");
    slot = try db.begin();
    try within(slot, "DECLARE pk SCROLL CURSOR WITH HOLD FOR SELECT c FROM pt", "");
    db.publishCommit(slot);
    slot = try db.begin();
    try within(slot, "DROP TABLE pt", "");
    try within(slot, "ALTER TYPE pa ALTER ATTRIBUTE b TYPE text", "");
    try failsWithin(slot, "FETCH FIRST FROM pk", altered);
    db.abort(slot);
    slot = try db.begin();
    try within(slot, "FETCH FIRST FROM pk", "(1,\"\\\\x46\")");
    try within(slot, "CLOSE pk", "");
    db.publishCommit(slot);
    // The statement's own function alters the type.
    try expect("DROP TABLE pt", "");
    try expect("CREATE FUNCTION alt(q text) RETURNS int LANGUAGE plpgsql AS $$ BEGIN EXECUTE q; RETURN 1; END $$", "");
    try fails("SELECT '(1,\\\\x46)'::pa, alt('ALTER TYPE pa ALTER ATTRIBUTE b TYPE text')", "22P07", altered);
    try expect("SELECT ROW(1, '\\x46'::bytea)::pa", "(1,\"\\\\x46\")");
    try expect("DROP FUNCTION asg()", "");
    try expect("DROP FUNCTION frow()", "");
    try expect("DROP FUNCTION sunk()", "");
    // A row type's descriptor looked up before the ALTER: json_populate_record
    // between two rows, a SQL function's result, record_in's domain check.
    try expect("CREATE TYPE pj AS (b bytea)", "");
    try expect("CREATE FUNCTION jf(n int) RETURNS json LANGUAGE plpgsql AS $$ BEGIN IF n = 2 THEN ALTER TYPE pj ALTER ATTRIBUTE b TYPE text; END IF; RETURN '{\"b\": \"x\"}'::json; END $$", "");
    try expect("SELECT json_populate_record(NULL::pj, jf(n))::text FROM generate_series(3, 4) g(n)", "(\"\\\\x78\");(\"\\\\x78\")");
    try fails("SELECT n, json_populate_record(NULL::pj, jf(n))::text FROM generate_series(1, 2) g(n)", "22P07", altered);
    // The next statement of a function looks the type up again.
    try expect("CREATE FUNCTION jn() RETURNS text LANGUAGE plpgsql AS $$ DECLARE t text; BEGIN ALTER TYPE pj ALTER ATTRIBUTE b TYPE text; t := json_populate_record(NULL::pj, '{\"b\": \"x\"}')::text; RETURN t; END $$", "");
    try expect("SELECT jn()", "(x)");
    try expect("CREATE TYPE pf AS (b bytea)", "");
    try expect("CREATE FUNCTION sf(x anyelement) RETURNS anyelement LANGUAGE sql AS $$ ALTER TYPE pf ALTER ATTRIBUTE b TYPE text; SELECT '\\x46'::bytea AS b $$", "");
    try fails("SELECT sf(NULL::pf)::text", "22P07", altered);
    try expect("CREATE FUNCTION df(v boolean) RETURNS boolean LANGUAGE plpgsql AS $$ BEGIN IF v THEN ALTER TYPE pd ALTER ATTRIBUTE b TYPE text; END IF; RETURN v IS NOT NULL; END $$", "");
    try expect("CREATE DOMAIN pdom AS boolean CHECK (df(VALUE))", "");
    try expect("CREATE TYPE pd AS (b bytea, gate pdom)", "");
    try fails("SELECT ('(x,true)'::text::pd)::text", "22P07", altered);
    try expect("SELECT ('(x,false)'::text::pd)::text", "(\"\\\\x78\",f)");
    // domain_in checks a missing field too.
    try fails("SELECT ('(x,)'::text::pd)::text", "23514", "value for domain pdom violates check constraint \"pdom_check\"");
}

const Wide = sql.Database(.{ .tables = 64, .columns = 64, .rows_per_table = 2, .name_bytes = 32, .text_bytes = 1024, .integer_bits = 32,
    .transactions = 2, .tx_writes = 4096, .sequences = 1, .expr_nodes = 1024, .routines = 4, .routine_args = 3, .routine_bytes = 512, .work_rows = 64,
    .catalog_objects = 80, .object_text_bytes = 256 });
var wide: Wide = .{};
var wide_result: Wide.Result = .{};

/// rowtypes.sql's last cases: the type changes while an UPDATE sets a field
/// of a stored value. Fifty ALTERs' versions fit in one catalogue object.
fn mutated() !void {
    for ([_][]const u8{
        "CREATE TABLE inner_t (a int, b int)",
        "CREATE TABLE holder (v inner_t)",
        "INSERT INTO holder VALUES (ROW(1, 2)::inner_t)",
        "CREATE FUNCTION grow() RETURNS int LANGUAGE plpgsql AS $$ BEGIN FOR i IN 1..50 LOOP EXECUTE format('ALTER TABLE inner_t ADD COLUMN x%s bigint', i); END LOOP; RETURN 7; END $$",
        "UPDATE holder SET v.a = grow()",
        "CREATE FUNCTION shrink() RETURNS int LANGUAGE plpgsql AS $$ BEGIN EXECUTE 'ALTER TABLE inner_t DROP COLUMN b'; RETURN 12345; END $$",
        "UPDATE holder SET v.b = shrink()",
        "SELECT v::text, (v).a, (v).x50 IS NULL FROM holder",
    }) |source| wide.execute(source, &wide_result) catch |err| {
        std.debug.print("{s}: {s}: {s}\n", .{ source, @errorName(err), wide.messages.text(.message) });
        return err;
    };
    const wanted = "(7" ++ "," ** 50 ++ ")";
    try same("holder", wide_result.row(0)[0].text.slice(), wanted);
    try check(wide_result.row(0)[1].integer == 7 and wide_result.row(0)[2].boolean);
}

/// Database.resetTypeVersions in a transaction of its own.
fn reset(comptime name: []const u8) !void {
    var result: DB.Result = .{};
    try db.execute("SELECT '" ++ name ++ "'::regclass::oid", &result);
    const relation: u32 = @intCast(result.row(0)[0].integer);
    const slot = try db.begin();
    try check(try db.resetTypeVersions(slot, relation));
    try check(!try db.resetTypeVersions(slot, 1));
    db.publishCommit(slot);
}

/// Round 23 (ranges lane): empty databases for a group of cases.
fn fresh() void {
    db = .{};
    replica = .{};
}

/// CREATE TYPE ... AS RANGE over a table's row type, a composite type and
/// arrays of them, and domains over arrays of a table's row type.
fn rangesOverRows() !void {
    fresh();
    try run("CREATE TABLE rr(a text, b int)");
    try run("CREATE TYPE rrange AS RANGE (SUBTYPE = rr)");
    try run("CREATE TABLE hold(k int, r rrange, m rmultirange)");
    try run("INSERT INTO hold VALUES (1, rrange('(a,1)', '(b,2)'), rmultirange(rrange('(a,1)', '(b,2)'), rrange('(c,3)', '(d,4)')))");
    try both("SELECT r, lower(r), upper(r), (lower(r)).a FROM hold", "[\"(a,1)\",\"(b,2)\")|(a,1)|(b,2)|a");
    try both("SELECT m FROM hold", "{[\"(a,1)\",\"(b,2)\"),[\"(c,3)\",\"(d,4)\")}");
    try both("SELECT r @> '(a,5)'::rr, r @> ROW('c',0)::rr, r = '[\"(a,1)\",\"(b,2)\")'::rrange FROM hold", "t|f|t");
    try both("SELECT pg_typeof(r)::text, pg_typeof(m)::text, pg_typeof(lower(r))::text FROM hold", "rrange|rmultirange|rr");
    try fails("SELECT rrange('(b,1)', '(a,1)')", "22000", "range lower bound must be less than or equal to range upper bound");
    try fails("ALTER TABLE rr ALTER COLUMN b TYPE bigint", "0A000", "cannot alter table \"rr\" because column \"hold.r\" uses its row type");
    try fails("ALTER TABLE rr ADD COLUMN c rrange", "42P16", "composite type rr cannot be made a member of itself");
    try fails("DROP TABLE rr", "2BP01", "cannot drop table rr because other objects depend on it");
    try run("DROP TABLE hold");
    try fails("DROP TABLE rr", "2BP01", "cannot drop table rr because other objects depend on it");
    try same("detail", db.messages.text(.detail), "type rrange depends on type rr");
    try run("DROP TABLE rr CASCADE");
    try both("SELECT count(*) FROM pg_type WHERE typname IN ('rrange', 'rmultirange', 'rr')", "0");

    // rowtypes_alter: ranges whose bounds were formed before an ALTER.
    fresh();
    try expect("CREATE TABLE rta_tab (a text, b bytea)", "");
    try expect("CREATE TYPE rta_range AS RANGE (SUBTYPE = rta_tab)", "");
    try expect("SELECT rta_range('(aaa,\\\\x46)', '(bbb,\\\\x46)')", "[\"(aaa,\"\"\\\\\\\\x46\"\")\",\"(bbb,\"\"\\\\\\\\x46\"\")\")");
    try fails("DO $$ DECLARE v rta_range; BEGIN v := rta_range(ROW('aaa', '\\x46'::bytea)::rta_tab, ROW('bbb', '\\x46'::bytea)::rta_tab); ALTER TABLE rta_tab ALTER COLUMN b TYPE text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    try fails("DO $$ DECLARE v rta_multirange; BEGIN v := rta_multirange(rta_range(ROW('aaa', '\\x46'::bytea)::rta_tab, ROW('bbb', '\\x46'::bytea)::rta_tab)); ALTER TABLE rta_tab ALTER COLUMN b TYPE text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    try expect("DROP TYPE rta_range", "");
    try expect("CREATE TYPE rta_range AS RANGE (SUBTYPE = rta_tab[])", "");
    try expect("SELECT rta_range(ARRAY[ROW('a', NULL)::rta_tab], ARRAY[ROW('b', NULL)::rta_tab])", "[\"{\"\"(a,)\"\"}\",\"{\"\"(b,)\"\"}\")");
    try fails("DO $$ DECLARE v rta_range; BEGIN v := rta_range(ARRAY[ROW('aaa', '\\x46'::bytea)::rta_tab], ARRAY[ROW('bbb', '\\x46'::bytea)::rta_tab]); ALTER TABLE rta_tab ALTER COLUMN b TYPE text; RAISE NOTICE 'v: %', v; END $$", "22P07", altered);
    try expect("DROP TYPE rta_range", "");
    try expect("DROP TABLE rta_tab", "");

    // The same over a composite type and its array.
    fresh();
    try run("CREATE TYPE pt AS (x int, y int)");
    try run("CREATE TYPE ptrange AS RANGE (SUBTYPE = pt)");
    try run("CREATE TYPE ptsrange AS RANGE (SUBTYPE = pt[])");
    try run("CREATE TABLE p(r ptrange, s ptsrange)");
    try run("INSERT INTO p VALUES (ptrange(ROW(1,2), ROW(3,4)), ptsrange(ARRAY[ROW(1,2)::pt], ARRAY[ROW(3,4)::pt]))");
    try both("SELECT r, s, (upper(s))[1] FROM p", "[\"(1,2)\",\"(3,4)\")|[\"{\"\"(1,2)\"\"}\",\"{\"\"(3,4)\"\"}\")|(3,4)");
    try run("DROP TABLE p");
    try run("DROP TYPE pt CASCADE");
    try both("SELECT count(*) FROM pg_range WHERE rngtypid >= 16384", "0");

    // alter_table: a domain over an array of the table's row type.
    fresh();
    try run("CREATE TABLE recur1 (f1 int)");
    try run("CREATE DOMAIN array_of_recur1 AS recur1[]");
    try fails("ALTER TABLE recur1 ADD COLUMN f2 array_of_recur1", "42P16", "composite type recur1 cannot be made a member of itself");
    try run("CREATE TABLE holder(v array_of_recur1)");
    try run("INSERT INTO holder VALUES (ARRAY[ROW(5)::recur1])");
    try both("SELECT v, (v[1]).f1 FROM holder", "{(5)}|5");
    try run("DROP TABLE holder");
    try fails("DROP TABLE recur1", "2BP01", "cannot drop table recur1 because other objects depend on it");
    try run("DROP TABLE recur1 CASCADE");
    try both("SELECT count(*) FROM pg_type WHERE typname = 'array_of_recur1'", "0");
    try expect("CREATE TEMP TABLE recur1 (f1 int)", "");
    try expect("CREATE DOMAIN array_of_recur1 AS recur1[]", "");
    try fails("ALTER TABLE recur1 ADD COLUMN f2 array_of_recur1", "42P16", "composite type recur1 cannot be made a member of itself");
}

/// Constants of a table's own row type in its partition key, its
/// partitions' bounds and its column defaults (attribute_version).
fn ownRows() !void {
    fresh();
    try run("CREATE TABLE rowself_tbl (a int, b int, k int) PARTITION BY LIST ((CASE WHEN k > 0 THEN '(1,2,0)'::rowself_tbl ELSE '(3,4,0)'::rowself_tbl END))");
    try run("CREATE TABLE rowself_tbl_1 PARTITION OF rowself_tbl FOR VALUES IN ('(1,2,0)')");
    try run("CREATE TABLE rowself_tbl_2 PARTITION OF rowself_tbl FOR VALUES IN ('(3,4,0)')");
    try run("INSERT INTO rowself_tbl VALUES (7, 8, 1), (9, 10, -1)");
    try both("SELECT tableoid::regclass::text, * FROM rowself_tbl ORDER BY a", "rowself_tbl_1|7|8|1;rowself_tbl_2|9|10|-1");
    try fails("INSERT INTO rowself_tbl_1 VALUES (1, 1, -1)", "23514", "new row for relation \"rowself_tbl_1\" violates partition constraint");
    try run("UPDATE rowself_tbl SET k = -5 WHERE a = 7");
    try both("SELECT tableoid::regclass::text, * FROM rowself_tbl ORDER BY a", "rowself_tbl_2|7|8|-5;rowself_tbl_2|9|10|-1");
    try run("DROP TABLE rowself_tbl");
    // create_table: the row itself is the key.
    for ([_][]const u8{ "row(a, b)::partitioned", "partitioned" }) |key| {
        var text: [128]u8 = undefined;
        try run(try std.fmt.bufPrint(&text, "CREATE TABLE partitioned (a int, b int) PARTITION BY LIST (({s}))", .{key}));
        try run("CREATE TABLE partitioned1 PARTITION OF partitioned FOR VALUES IN ('(1,2)')");
        try run("INSERT INTO partitioned VALUES (1, 2)");
        try both("SELECT tableoid::regclass::text, * FROM partitioned", "partitioned1|1|2");
        try fails("INSERT INTO partitioned VALUES (2, 4)", "23514", "no partition of relation \"partitioned\" found for row");
        try run("CREATE TABLE partitioned_d PARTITION OF partitioned DEFAULT");
        try run("INSERT INTO partitioned VALUES (2, 4)");
        try fails("CREATE TABLE partitioned2 PARTITION OF partitioned FOR VALUES IN ('(2,4)')", "23514", "updated partition constraint for default partition \"partitioned_d\" would be violated by some row");
        try run("DROP TABLE partitioned");
    }
    try run("CREATE TABLE rowself_def (a int, b int DEFAULT ('(5,6)'::rowself_def).a)");
    try run("INSERT INTO rowself_def (a) VALUES (1)");
    try both("SELECT * FROM rowself_def", "1|5");
    try fails("CREATE TABLE rowself_bad (a int, b int DEFAULT ('(x,6)'::rowself_bad).a)", "22P02", "invalid input syntax for type integer: \"x\"");
}

/// record_send, pg_column_compression, comparisons of unlike composite
/// types and prepared statements over user types (rowtypes_alter).
fn sentAndPrepared() !void {
    fresh();
    try expect("CREATE TYPE st AS (a int, b text)", "");
    try expect("SELECT record_send(ROW(1, 'x')::st)", "\\x0000000200000017000000040000000100000019" ++ "0000000178");
    try expect("SELECT record_send(ROW(NULL, 'x')::st)", "\\x0000000200000017ffffffff00000019" ++ "0000000178");
    try expect("SELECT pg_column_compression('short'::text) IS NULL", "t");
    try expect("CREATE TYPE rta_type AS (b bytea)", "");
    try expect("CREATE FUNCTION rta_func() RETURNS rta_type LANGUAGE plpgsql AS $$ DECLARE r rta_type; BEGIN SELECT '\\x46'::bytea INTO r.b; ALTER TYPE rta_type ALTER ATTRIBUTE b TYPE text; RETURN r; END $$", "");
    try fails("SELECT r, record_send(r) FROM (SELECT rta_func() AS r OFFSET 0) s", "22P07", altered);

    // An indexed composite column against a parameter of another type.
    try expect("CREATE TYPE rta_key AS (b text)", "");
    try expect("CREATE FUNCTION rta_alter(int) RETURNS bool LANGUAGE plpgsql AS $$ BEGIN ALTER TYPE rta_type ALTER ATTRIBUTE b TYPE text; RETURN true; END $$", "");
    try expect("CREATE DOMAIN rta_dom AS integer CHECK (rta_alter(VALUE))", "");
    try expect("CREATE TABLE rta_tab (k rta_key, gate integer)", "");
    try expect("CREATE INDEX ON rta_tab (k, gate)", "");
    try expect("PREPARE rta_plain(text) AS SELECT 1 FROM rta_tab WHERE k = $1::rta_type", "");
    try expect("EXECUTE rta_plain('(\\\\x46)')", "");
    try expect("INSERT INTO rta_tab VALUES (ROW(convert_from('\\x46', 'UTF8')), 1)", "");
    try fails("EXECUTE rta_plain('(\\\\x46)')", "42804", "cannot compare dissimilar column types text and bytea at record column 1");
    try expect("PREPARE rta_stmt(text, integer) AS SELECT 1 FROM rta_tab WHERE k = $1::rta_type AND gate = $2::rta_dom", "");
    try fails("EXECUTE rta_stmt('(\\\\x46)', 1)", "22P07", altered);
    try expect("DEALLOCATE rta_stmt", "");
    try expect("DEALLOCATE rta_plain", "");

    // A routine's composite argument, of a type altered earlier in the row.
    try expect("CREATE TYPE midway AS (a text, b bytea)", "");
    try expect("CREATE FUNCTION midway_alter() RETURNS int LANGUAGE plpgsql AS $$ BEGIN ALTER TYPE midway ALTER ATTRIBUTE b TYPE text; RETURN 1; END $$", "");
    try expect("CREATE FUNCTION midway_b(m midway) RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN m.b::text; END $$", "");
    try fails("SELECT midway_b(x), midway_alter(), midway_b(x) FROM (SELECT '(aaa,x)'::midway AS x OFFSET 0) s", "22P07", altered);

    // An altered type leaves the indexes of every other type in use, also
    // of those sharing its bit of the altered-types mask (OIDs modulo 32).
    try expect("CREATE TYPE shaped AS (a int)", "");
    try expect("ALTER TYPE shaped ADD ATTRIBUTE b text", "");
    for (0..34) |i| {
        var text: [160]u8 = undefined;
        try expect(try std.fmt.bufPrint(&text, "CREATE TYPE plain_{d} AS (b text)", .{i}), "");
        try expect(try std.fmt.bufPrint(&text, "CREATE TABLE of_plain (k plain_{d})", .{i}), "");
        try expect("CREATE INDEX of_plain_k ON of_plain (k)", "");
        try contains(try std.fmt.bufPrint(&text, "EXPLAIN SELECT 1 FROM of_plain WHERE k = '(a)'::plain_{d}", .{i}), "of_plain_k");
        try expect("DROP TABLE of_plain", "");
        try expect(try std.fmt.bufPrint(&text, "DROP TYPE plain_{d}", .{i}), "");
    }

    // Parameters of a composite and of an enum type.
    try expect("CREATE TABLE par(id int)", "");
    try expect("INSERT INTO par SELECT generate_series(1, 3)", "");
    try expect("PREPARE low(rta_key) AS SELECT min($1::text || id) FROM par", "");
    try expect("SELECT parameter_types::text FROM pg_prepared_statements WHERE name = 'low'", "{rta_key}");
    try expect("EXECUTE low('(v)')", "(v)1");
    try expect("EXECUTE low(NULL)", "NULL");
    try expect("DEALLOCATE low", "");
    try expect("CREATE TYPE mood AS ENUM ('sad', 'ok')", "");
    try expect("PREPARE em(mood) AS SELECT $1, $1 > 'sad'", "");
    try expect("EXECUTE em('ok')", "ok|t");
    try expect("DEALLOCATE em", "");
}

fn contract() !void {
    try stored();
    try nested();
    try tables();
    try zero();
    try cursors();
    try unversioned();
    try variables();
    try assigned();
    try planned();
    try mutated();
    try rangesOverRows();
    try ownRows();
    try sentAndPrepared();
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    contract() catch |err| {
        std.debug.print("composite versions contract stopped after {d} assertions\n", .{assertions});
        return err;
    };
    std.debug.print("composite versions: {d} assertions, {d} failed\n", .{ assertions, failures });
    if (failures != 0) return error.CompositeVersionsContractFailed;
}
