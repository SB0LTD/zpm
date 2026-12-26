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
    const failed = blk: {
        target.execute(source, &result) catch break :blk true;
        _ = render(target, &result) catch break :blk true;
        break :blk false;
    };
    if (!failed) std.debug.print("accepted: {s}\n", .{source});
    try check(failed);
    try same(source, target.messages.text(.message), message);
    if (state.len != 0) try same(source, target.messages.sqlstate() orelse "", state);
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
