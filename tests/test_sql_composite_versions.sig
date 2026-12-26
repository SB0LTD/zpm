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
