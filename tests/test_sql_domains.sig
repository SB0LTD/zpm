//! Domains lane contracts (conformance lane B11, wave 6): user-defined
//! scalar types as real column types. Domains over any base type (typmods,
//! arrays, enums, composite types and other domains) with DEFAULT,
//! COLLATE, NOT NULL and named CHECK constraints over VALUE, checked
//! wherever a value becomes a domain value (casts, INSERT, UPDATE, ON
//! CONFLICT, ALTER TABLE rewrites and added columns); ALTER DOMAIN with
//! validation of stored values; DROP DOMAIN / TYPE ... CASCADE dropping
//! dependent domains and columns; enum columns ordered by sort order,
//! ALTER TYPE ... ADD / RENAME VALUE and arrays of domains and enums;
//! USAGE on column types; the catalogs (pg_type, pg_constraint,
//! pg_attribute, pg_enum, information_schema) and the wire's
//! RowDescription. Every expectation was checked against native
//! PostgreSQL 18.7; every committed record is replayed on a replica that
//! must answer every probe like the primary, and crafted records are
//! rejected before anything applies.
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 256, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 8, .schemas = 8, .expr_nodes = 2048, .catalog_objects = 96, .object_text_bytes = 256,
    .tx_writes = 128, .work_rows = 1024, .result_rows = 64 });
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

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("domains contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.DomainsContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render(result: *const DB.Result, session: *const DB.SessionValues) ![]const u8 {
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
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(&result, &target.session);
}

/// The primary and the replica both answer `wanted`.
fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
    try same(try query(&replica, source), wanted);
}

/// Autocommit on the primary; its change record is applied to the replica.
fn run(source: []const u8) !void {
    var result: DB.Result = .{};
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

/// The autocommit statement fails with `wanted` and writes nothing.
fn rejects(source: []const u8, wanted: anyerror) !void {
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

// ---- CREATE DOMAIN ------------------------------------------------------

fn createDomain() !void {
    reset();
    try run("CREATE TABLE x (a int CONSTRAINT pos_check CHECK (a > 0))");
    // Generated names avoid every constraint name of the schema.
    try run("CREATE DOMAIN pos AS INT CHECK (VALUE > 0) CHECK (VALUE < 1000)");
    try expect("SELECT conname, contype, convalidated, conrelid = 0 FROM pg_constraint WHERE contypid = (SELECT oid FROM pg_type WHERE typname = 'pos') ORDER BY conname",
        "pos_check1|c|t|t;pos_check2|c|t|t");
    try run("CREATE DOMAIN code AS VARCHAR(3) NOT NULL DEFAULT 'abc'");
    try run("CREATE DOMAIN money2 AS NUMERIC(5,2) CHECK (VALUE >= 0)");
    try run("CREATE DOMAIN tc AS TEXT COLLATE \"C\" CHECK (VALUE <> '')");
    try expect("SELECT typname, typtype, typtypmod, typnotnull, typcategory, typlen, typcollation FROM pg_type WHERE typname IN ('pos', 'code', 'money2', 'tc') ORDER BY typname",
        "code|d|7|t|S|-1|100;money2|d|327686|f|N|-1|0;pos|d|-1|f|N|4|0;tc|d|-1|f|S|-1|950");
    try expect("SELECT typname, typelem = (SELECT oid FROM pg_type WHERE typname = 'pos') FROM pg_type WHERE typname = '_pos'", "_pos|t");
    try expect("SELECT typname, typdefault FROM pg_type WHERE typname IN ('code', 'pos') ORDER BY typname", "code|'abc'::character varying;pos|NULL");
    try expect("SELECT domain_name, data_type, character_maximum_length, numeric_precision, numeric_scale, collation_name, domain_default, udt_name FROM information_schema.domains WHERE domain_schema = 'public' ORDER BY domain_name",
        "code|character varying|3|NULL|NULL|NULL|'abc'::character varying|varchar;money2|numeric|NULL|5|2|NULL|NULL|numeric;pos|integer|NULL|32|0|NULL|NULL|int4;tc|text|NULL|NULL|NULL|C|NULL|text");
    try expect("SELECT constraint_name, domain_name FROM information_schema.domain_constraints WHERE domain_schema = 'public' ORDER BY constraint_name",
        "code_not_null|code;money2_check|money2;pos_check1|pos;pos_check2|pos;tc_check|tc");
    try expect("SELECT constraint_name, check_clause FROM information_schema.check_constraints WHERE constraint_schema = 'public' AND constraint_name IN ('code_not_null', 'pos_check1', 'pos_check2') ORDER BY constraint_name",
        "code_not_null|VALUE IS NOT NULL;pos_check1|(VALUE > 0);pos_check2|(VALUE < 1000)");
    try rejects("CREATE DOMAIN bad1 AS INT NOT NULL NOT NULL", error.InvalidObjectDefinition);
    try rejects("CREATE DOMAIN bad2 AS INT NULL NOT NULL", error.Syntax);
    try rejects("CREATE DOMAIN bad3 AS INT CHECK (1)", error.TypeMismatch);
    try rejects("CREATE DOMAIN bad4 AS INT CHECK (VALUE > (SELECT 1))", error.UnsupportedStatement);
    try rejects("CREATE DOMAIN bad5 AS INT CHECK (sum(VALUE) > 0)", error.GroupingError);
    try rejects("CREATE DOMAIN bad6 AS INT CHECK (other > 0)", error.ColumnNotFound);
    try rejects("CREATE DOMAIN bad7 AS INT DEFAULT 1 DEFAULT 2", error.Syntax);
    try rejects("CREATE DOMAIN bad8 AS nosuchtype", error.UndefinedObject);
    try rejects("CREATE DOMAIN bad9 AS INT CONSTRAINT c1 CHECK (VALUE > 0) CONSTRAINT c1 CHECK (VALUE > 1)", error.DuplicateObject);
    try rejects("CREATE DOMAIN bad10 AS INT COLLATE \"C\"", error.TypeMismatch);
    try rejects("CREATE DOMAIN bad11 AS INT CHECK (VALUE > 0) NO INHERIT", error.InvalidObjectDefinition);
    // DefineDomain's own text reaches the client (domain.out), not a generic 42P17.
    try check(db.messages.describes(error.InvalidObjectDefinition) and std.mem.eql(u8, db.messages.text(.message), "check constraints for domains cannot be marked NO INHERIT"));
    try rejects("CREATE DOMAIN bad11 AS INT NOT NULL NO INHERIT", error.InvalidObjectDefinition);
    try check(db.messages.describes(error.InvalidObjectDefinition) and std.mem.eql(u8, db.messages.text(.message), "not-null constraints for domains cannot be marked NO INHERIT"));
    try rejects("CREATE DOMAIN bad12 AS record", error.TypeMismatch);
    try rejects("CREATE DOMAIN bad13 AS INT UNIQUE", error.Syntax);
    try rejects("CREATE DOMAIN pos AS INT", error.DuplicateObject);

    // Casts check the domain (CoerceToDomain).
    try expect("SELECT 5::pos, CAST(7 AS pos), pg_typeof(5::pos)", "5|7|pos");
    try rejects("SELECT 0::pos", error.CheckViolation);
    try rejects("SELECT 1000::pos", error.CheckViolation);
    try rejects("SELECT NULL::code", error.NotNullViolation);
    try expect("SELECT 'abcdef'::code, 1.234::money2", "abc|1.23");
    try rejects("SELECT 1234.5::money2", error.NumericValueOutOfRange);
    try rejects("SELECT (-1)::money2", error.CheckViolation);
    try rejects("SELECT ''::tc", error.CheckViolation);
    // A domain value takes its base type's operators.
    try expect("SELECT 2::pos + 3, pg_typeof(2::pos + 3)", "5|integer");

    // Domains over domains: the base's constraints first, its DEFAULT
    // copied at creation.
    try run("CREATE DOMAIN small AS pos CHECK (VALUE < 10) DEFAULT 3");
    try run("CREATE DOMAIN smaller AS small");
    try expect("SELECT 5::smaller, pg_typeof(5::smaller)", "5|smaller");
    try rejects("SELECT 0::smaller", error.CheckViolation);
    try rejects("SELECT 20::smaller", error.CheckViolation);
    try expect("SELECT typname, typdefault FROM pg_type WHERE typname IN ('small', 'smaller') ORDER BY typname", "small|3;smaller|3");
    try sameState(&.{
        "SELECT typname, typtype, typbasetype = 0, typtypmod, typnotnull FROM pg_type WHERE typtype = 'd' ORDER BY typname",
        "SELECT conname, contype, convalidated FROM pg_constraint WHERE contypid <> 0 ORDER BY conname",
    });
}

// ---- domain columns -------------------------------------------------------

fn domainColumns() !void {
    try run("CREATE TABLE t(id int PRIMARY KEY, a pos, b code, c smaller, d money2)");
    // An unlisted domain column takes its domain's DEFAULT.
    try run("INSERT INTO t(id, a) VALUES (1, 5)");
    try expect("SELECT id, a, b, c, d, pg_typeof(a), pg_typeof(b), pg_typeof(c) FROM t ORDER BY id", "1|5|abc|3|NULL|pos|code|smaller");
    try rejects("INSERT INTO t VALUES (2, 0, 'x', 1, 1)", error.CheckViolation);
    try rejects("INSERT INTO t VALUES (2, 1, NULL, 1, 1)", error.NotNullViolation);
    try rejects("INSERT INTO t VALUES (2, 1, 'x', 11, 1)", error.CheckViolation);
    try rejects("INSERT INTO t VALUES (2, 1, 'abcd', 1, 1)", error.StringDataRightTruncation);
    try rejects("INSERT INTO t VALUES (2, 1, 'x', 1, 12345)", error.NumericValueOutOfRange);
    try run("INSERT INTO t VALUES (2, 2, 'xy', DEFAULT, 9.999)");
    try expect("SELECT id, a, b, c, d FROM t ORDER BY id", "1|5|abc|3|NULL;2|2|xy|3|10.00");
    try rejects("UPDATE t SET a = -1 WHERE id = 1", error.CheckViolation);
    try rejects("UPDATE t SET b = NULL WHERE id = 1", error.NotNullViolation);
    try run("UPDATE t SET a = a + 10 WHERE id = 1");
    try rejects("INSERT INTO t VALUES (1, 3, 'z', 4, 0) ON CONFLICT (id) DO UPDATE SET a = 0", error.CheckViolation);
    try run("INSERT INTO t VALUES (1, 3, 'z', 4, 0) ON CONFLICT (id) DO UPDATE SET a = excluded.a + 100");
    try expect("SELECT id, a, b, c, d FROM t ORDER BY id", "1|103|abc|3|NULL;2|2|xy|3|10.00");
    // ADD COLUMN fills existing rows with the domain's DEFAULT; a NOT NULL
    // domain without one refuses a table with rows.
    try run("ALTER TABLE t ADD COLUMN e small");
    try expect("SELECT id, e FROM t ORDER BY id", "1|3;2|3");
    try run("CREATE DOMAIN nn AS INT NOT NULL");
    try rejects("ALTER TABLE t ADD COLUMN f nn", error.NotNullViolation);
    try run("CREATE TABLE empty_t(id int)");
    try run("ALTER TABLE empty_t ADD COLUMN f nn");
    // ALTER COLUMN TYPE to a domain checks every rewritten value.
    try rejects("ALTER TABLE t ALTER COLUMN d TYPE pos USING (d * 100)::int", error.CheckViolation);
    try expect("SELECT id, d, pg_typeof(d) FROM t ORDER BY id", "1|NULL|money2;2|10.00|money2");
    try expect("SELECT column_name, data_type, domain_name, udt_name, is_nullable FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position",
        "id|integer|NULL|int4|NO;a|integer|pos|int4|YES;b|character varying|code|varchar|NO;c|USER-DEFINED|smaller|small|YES;d|numeric|money2|numeric|YES;e|USER-DEFINED|small|pos|YES");
    try expect("SELECT table_name, column_name, domain_name FROM information_schema.column_domain_usage WHERE domain_schema = 'public' ORDER BY table_name, column_name",
        "empty_t|f|nn;t|a|pos;t|b|code;t|c|smaller;t|d|money2;t|e|small");
    try expect("SELECT attname, atttypid = (SELECT oid FROM pg_type WHERE typname = 'code'), atttypmod, attcollation FROM pg_attribute WHERE attrelid = 't'::regclass AND attname = 'b'", "b|t|-1|100");
    // DROP: RESTRICT refuses a used domain (2BP01); CASCADE drops the
    // dependent domains and columns.
    try rejects("DROP DOMAIN pos", error.DependentObjects);
    try rejects("DROP DOMAIN small", error.DependentObjects);
    try run("DROP DOMAIN smaller CASCADE");
    try expect("SELECT column_name FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position", "id;a;b;d;e");
    try run("DROP DOMAIN pos CASCADE");
    try expect("SELECT column_name FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position", "id;b;d");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('pos', 'small', '_pos') ORDER BY typname", "");
    try sameState(&.{
        "SELECT id, b, d FROM t ORDER BY id",
        "SELECT column_name, data_type, domain_name FROM information_schema.columns WHERE table_name IN ('t', 'empty_t') ORDER BY table_name, ordinal_position",
        "SELECT conname FROM pg_constraint WHERE contypid <> 0 ORDER BY conname",
    });
}

// ---- ALTER DOMAIN ---------------------------------------------------------

fn alterDomain() !void {
    reset();
    // F711 (native PostgreSQL 18.7).
    try run("CREATE DOMAIN d AS INT");
    try run("CREATE TABLE t(a d)");
    try run("INSERT INTO t VALUES (-1), (NULL)");
    try run("ALTER DOMAIN d SET DEFAULT 5");
    try run("INSERT INTO t DEFAULT VALUES");
    try rejects("ALTER DOMAIN d ADD CONSTRAINT d_pos CHECK (VALUE > 0)", error.CheckViolation);
    try run("DELETE FROM t WHERE a < 0");
    try run("ALTER DOMAIN d ADD CONSTRAINT d_pos CHECK (VALUE > 0)");
    try rejects("INSERT INTO t VALUES (-2)", error.CheckViolation);
    try run("ALTER DOMAIN d DROP CONSTRAINT d_pos");
    try run("INSERT INTO t VALUES (-2)");
    try rejects("ALTER DOMAIN d SET NOT NULL", error.NotNullViolation);
    try run("DELETE FROM t WHERE a IS NULL");
    try run("ALTER DOMAIN d SET NOT NULL");
    try run("ALTER DOMAIN d DROP DEFAULT");
    try expect("SELECT a FROM t ORDER BY a", "-2;5");
    try expect("SELECT conname, contype FROM pg_constraint WHERE contypid = (SELECT oid FROM pg_type WHERE typname = 'd')", "d_not_null|n");
    try rejects("INSERT INTO t VALUES (NULL)", error.NotNullViolation);
    try run("ALTER DOMAIN d DROP NOT NULL");
    try run("INSERT INTO t VALUES (NULL)");
    // NOT VALID skips stored values; VALIDATE checks them.
    try run("ALTER DOMAIN d ADD CONSTRAINT d_pos CHECK (VALUE > 0) NOT VALID");
    try expect("SELECT conname, convalidated FROM pg_constraint WHERE conname = 'd_pos'", "d_pos|f");
    try rejects("INSERT INTO t VALUES (-3)", error.CheckViolation);
    try rejects("ALTER DOMAIN d VALIDATE CONSTRAINT d_pos", error.CheckViolation);
    try run("DELETE FROM t WHERE a < 0");
    try run("ALTER DOMAIN d VALIDATE CONSTRAINT d_pos");
    try expect("SELECT conname, convalidated FROM pg_constraint WHERE conname = 'd_pos'", "d_pos|t");
    try run("ALTER DOMAIN d ADD CHECK (VALUE < 100)");
    try expect("SELECT conname FROM pg_constraint WHERE contypid = (SELECT oid FROM pg_type WHERE typname = 'd') ORDER BY conname", "d_check;d_pos");
    try run("ALTER DOMAIN d RENAME CONSTRAINT d_check TO d_small");
    try rejects("ALTER DOMAIN d RENAME CONSTRAINT nope TO x", error.UndefinedObject);
    try rejects("ALTER DOMAIN d RENAME CONSTRAINT d_small TO d_pos", error.DuplicateObject);
    try rejects("ALTER DOMAIN d DROP CONSTRAINT nope", error.UndefinedObject);
    try run("ALTER DOMAIN d DROP CONSTRAINT IF EXISTS nope");
    try rejects("SELECT 150::d", error.CheckViolation);
    try run("ALTER DOMAIN d DROP CONSTRAINT d_small");
    try expect("SELECT 150::d", "150");
    try rejects("ALTER DOMAIN d ADD CONSTRAINT d_nn NOT NULL", error.NotNullViolation);
    try run("DELETE FROM t WHERE a IS NULL");
    try run("ALTER DOMAIN d ADD CONSTRAINT d_nn NOT NULL");
    try expect("SELECT conname, contype FROM pg_constraint WHERE contypid = (SELECT oid FROM pg_type WHERE typname = 'd') ORDER BY conname", "d_nn|n;d_pos|c");
    try run("ALTER DOMAIN d DROP CONSTRAINT d_nn");
    try expect("SELECT typnotnull FROM pg_type WHERE typname = 'd'", "f");
    // A domain used by an array column is never validated (0A000).
    try run("CREATE TABLE arrays(b d[])");
    try rejects("ALTER DOMAIN d ADD CONSTRAINT d_more CHECK (VALUE > 1)", error.UnsupportedStatement);
    try rejects("ALTER DOMAIN d SET NOT NULL", error.UnsupportedStatement);
    try run("ALTER DOMAIN d ADD CONSTRAINT d_more CHECK (VALUE > 1) NOT VALID");
    try rejects("INSERT INTO arrays VALUES ('{2,1}')", error.CheckViolation);
    try run("INSERT INTO arrays VALUES ('{2,3}')");
    // RENAME TO renames the array type; SET SCHEMA and OWNER TO.
    try run("CREATE SCHEMA s2");
    try run("ALTER DOMAIN d RENAME TO dd");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('d', 'dd', '_d', '_dd') ORDER BY typname", "_dd;dd");
    try expect("SELECT pg_typeof(a) FROM t LIMIT 1", "dd");
    try run("ALTER DOMAIN dd SET SCHEMA s2");
    try expect("SELECT n.nspname, t.typname FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace WHERE t.typname IN ('dd', '_dd') ORDER BY t.typname", "s2|_dd;s2|dd");
    try expect("SELECT 5::s2.dd", "5");
    try run("CREATE ROLE w6d_owner");
    try run("ALTER DOMAIN s2.dd OWNER TO w6d_owner");
    try expect("SELECT r.rolname FROM pg_type t JOIN pg_roles r ON r.oid = t.typowner WHERE t.typname = 'dd'", "w6d_owner");
    try rejects("ALTER DOMAIN nosuch SET DEFAULT 1", error.UndefinedObject);
    try run("CREATE TYPE m AS ENUM ('a')");
    try rejects("ALTER DOMAIN m SET DEFAULT 'a'", error.WrongObjectType);
    try rejects("DROP DOMAIN s2.dd", error.DependentObjects);
    try sameState(&.{
        "SELECT a FROM t ORDER BY a",
        "SELECT b FROM arrays",
        "SELECT t.typname, t.typnotnull, r.rolname FROM pg_type t JOIN pg_roles r ON r.oid = t.typowner WHERE t.typtype = 'd' ORDER BY t.typname",
        "SELECT conname, contype, convalidated FROM pg_constraint WHERE contypid <> 0 ORDER BY conname",
    });
}

/// A view's output column of a domain type is of the domain
/// (domain.sql's domview): column_domain_usage lists it, ALTER DOMAIN
/// validates no view (get_rels_with_domain) and the view reads through
/// its cast's checks.
fn viewColumns() !void {
    reset();
    try run("create table domtab (col1 integer)");
    try run("create domain dom as integer");
    try run("create view domview as select cast(col1 as dom) from domtab");
    try run("insert into domtab (col1) values (null)");
    try run("insert into domtab (col1) values (5)");
    try expect("select * from domview order by col1", "5;NULL");
    try run("alter domain dom set not null");
    try rejects("select * from domview", error.NotNullViolation);
    try run("alter domain dom drop not null");
    try run("alter domain dom add constraint domchkgt6 check(value > 6)");
    try rejects("select * from domview", error.CheckViolation);
    try run("alter domain dom drop constraint domchkgt6 restrict");
    try expect("select * from domview order by col1", "5;NULL");
    try expect("SELECT domain_name, table_name, column_name FROM information_schema.column_domain_usage WHERE domain_name = 'dom'", "dom|domview|col1");
    try expect("SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'domview'::regclass AND attnum = 1", "dom");
    try sameState(&.{
        "select * from domview order by col1",
        "SELECT domain_name, table_name, column_name FROM information_schema.column_domain_usage WHERE domain_name = 'dom'",
    });
}

// ---- enums ------------------------------------------------------------------

fn enums() !void {
    reset();
    try run("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    try run("CREATE TABLE t(id int PRIMARY KEY, m mood, a mood[])");
    try run("INSERT INTO t VALUES (1, 'happy', '{sad,ok}'), (2, 'sad', ARRAY['happy']::mood[]), (3, 'ok', NULL), (4, NULL, '{}')");
    try expect("SELECT id, m, a, pg_typeof(m), pg_typeof(a), pg_typeof(a[1]) FROM t ORDER BY m, id",
        "2|sad|{happy}|mood|mood[]|mood;3|ok|NULL|mood|mood[]|mood;1|happy|{sad,ok}|mood|mood[]|mood;4|NULL|{}|mood|mood[]|mood");
    try expect("SELECT min(m), max(m), count(DISTINCT m) FROM t", "sad|happy|3");
    try expect("SELECT id FROM t WHERE m > 'sad' ORDER BY m DESC", "1;3");
    try expect("SELECT id FROM t WHERE m IN ('ok', 'happy') ORDER BY id", "1;3");
    try expect("SELECT id FROM t WHERE m BETWEEN 'sad' AND 'ok' ORDER BY id", "2;3");
    try expect("SELECT id FROM t WHERE m = ANY('{ok,sad}'::mood[]) ORDER BY id", "2;3");
    try expect("SELECT m, count(*) FROM t GROUP BY m ORDER BY m", "sad|1;ok|1;happy|1;NULL|1");
    try expect("SELECT DISTINCT m FROM t ORDER BY m NULLS FIRST", "NULL;sad;ok;happy");
    try expect("SELECT unnest(a) AS u FROM t ORDER BY u", "sad;ok;happy");
    try expect("SELECT m::text || '!', m::varchar(2), CAST('ok'::text AS mood) FROM t WHERE id = 1", "happy!|ha|ok");
    try expect("SELECT COALESCE(m, 'sad'), greatest(m, 'ok'), least(m, 'ok') FROM t ORDER BY id", "happy|happy|ok;sad|ok|sad;ok|ok|ok;sad|ok|ok");
    try expect("SELECT array_agg(m ORDER BY m) FROM t", "{sad,ok,happy,NULL}");
    try expect("SELECT to_json(m) FROM t WHERE id = 1", "\"happy\"");
    try rejects("SELECT 'bogus'::mood", error.InvalidTextRepresentation);
    try rejects("INSERT INTO t VALUES (5, 'bogus', NULL)", error.InvalidTextRepresentation);
    try rejects("INSERT INTO t VALUES (5, 'ok'::text, NULL)", error.TypeMismatch);
    try rejects("INSERT INTO t VALUES (5, NULL, '{bogus}')", error.InvalidTextRepresentation);
    try run("CREATE TYPE color AS ENUM ('red', 'ok')");
    try rejects("SELECT 'red'::color = 'ok'::mood", error.UndefinedFunction);
    try rejects("SELECT CAST('ok'::color AS mood)", error.CannotCoerce);
    try rejects("SELECT 'ok'::mood = 1", error.UndefinedFunction);
    try run("CREATE INDEX t_m ON t(m)");
    try expect("SELECT id FROM t WHERE m = 'ok'", "3");

    // ADD VALUE: AddEnumLabel's sort orders; stored values keep theirs.
    try run("ALTER TYPE mood ADD VALUE 'meh' BEFORE 'ok'");
    try run("ALTER TYPE mood ADD VALUE 'great' AFTER 'happy'");
    try run("ALTER TYPE mood ADD VALUE 'first' BEFORE 'sad'");
    try run("ALTER TYPE mood ADD VALUE 'mid' AFTER 'sad'");
    try run("ALTER TYPE mood ADD VALUE 'last'");
    try run("ALTER TYPE mood ADD VALUE IF NOT EXISTS 'meh'");
    try rejects("ALTER TYPE mood ADD VALUE 'meh'", error.DuplicateObject);
    try rejects("ALTER TYPE mood ADD VALUE 'x' BEFORE 'nope'", error.InvalidParameterValue);
    try expect("SELECT enumlabel, enumsortorder FROM pg_enum WHERE enumtypid = (SELECT oid FROM pg_type WHERE typname = 'mood') ORDER BY enumsortorder",
        "first|0;sad|1;mid|1.25;meh|1.5;ok|2;happy|3;great|4;last|5");
    try run("INSERT INTO t VALUES (5, 'meh', '{great,first}'), (6, 'mid', NULL), (7, 'last', NULL)");
    try expect("SELECT id, m, a FROM t ORDER BY m, id", "2|sad|{happy};6|mid|NULL;5|meh|{great,first};3|ok|NULL;1|happy|{sad,ok};7|last|NULL;4|NULL|{}");
    try expect("SELECT id FROM t WHERE m < 'ok' ORDER BY m", "2;6;5");
    // RENAME VALUE keeps the label's identity.
    try run("ALTER TYPE mood RENAME VALUE 'meh' TO 'blah'");
    try rejects("ALTER TYPE mood RENAME VALUE 'nope' TO 'x'", error.InvalidParameterValue);
    try rejects("ALTER TYPE mood RENAME VALUE 'blah' TO 'ok'", error.DuplicateObject);
    try expect("SELECT id, m FROM t WHERE id = 5", "5|blah");
    try expect("SELECT 'blah'::mood < 'ok'::mood", "t");

    // A label added by this transaction to an older type is 55P04; a
    // type created in the transaction takes new labels at once.
    var result: DB.Result = .{};
    const slot = try db.begin();
    try db.statement(slot, "ALTER TYPE mood ADD VALUE 'brand_new'", &result, .{});
    if (db.statement(slot, "SELECT 'brand_new'::mood", &result, .{})) |_| return error.InvalidStatementAccepted else |err| try check(err == error.UnsafeNewEnumValueUsage);
    db.abort(slot);
    try rejects("SELECT 'brand_new'::mood", error.InvalidTextRepresentation);
    const fresh = try db.begin();
    try db.statement(fresh, "CREATE TYPE fresh AS ENUM ('a')", &result, .{});
    try db.statement(fresh, "ALTER TYPE fresh ADD VALUE 'b'", &result, .{});
    try db.statement(fresh, "SELECT 'b'::fresh", &result, .{});
    try same(try render(&result, &db.session), "b");
    db.abort(fresh);
    try run("CREATE TYPE fresh AS ENUM ('a')");
    try run("ALTER TYPE fresh ADD VALUE 'b'");
    try run("ALTER TYPE fresh RENAME TO fresher");
    try expect("SELECT 'b'::fresher, pg_typeof('a'::fresher)", "b|fresher");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('fresh', '_fresh', 'fresher', '_fresher') ORDER BY typname", "_fresher;fresher");
    try expect("SELECT column_name, data_type, udt_name FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position", "id|integer|int4;m|USER-DEFINED|mood;a|ARRAY|_mood");
    try expect("SELECT attname, atttypid = (SELECT oid FROM pg_type WHERE typname = '_mood'), atttypmod FROM pg_attribute WHERE attrelid = 't'::regclass AND attname = 'a'", "a|t|-1");
    // A domain over the enum.
    try run("CREATE DOMAIN happyish AS mood CHECK (VALUE >= 'ok')");
    try expect("SELECT 'happy'::happyish, pg_typeof('happy'::happyish)", "happy|happyish");
    try rejects("SELECT 'sad'::happyish", error.CheckViolation);
    try sameState(&.{
        "SELECT id, m, a FROM t ORDER BY m, id",
        "SELECT enumlabel, enumsortorder FROM pg_enum ORDER BY enumtypid, enumsortorder",
        "SELECT oid FROM pg_enum ORDER BY oid",
    });
    try rejects("DROP TYPE mood", error.DependentObjects);
    try run("DROP TYPE mood CASCADE");
    try expect("SELECT column_name FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position", "id");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('mood', 'happyish') ORDER BY typname", "");
    try sameState(&.{"SELECT id FROM t ORDER BY id"});
}

// ---- arrays of domains and enums (S092) ------------------------------------

/// Arrays of a domain over an array (domain.sql: "you can sort of fake
/// arrays-of-arrays by putting a domain in between").
fn nestedArrays() !void {
    reset();
    try run("CREATE DOMAIN posint AS int CHECK (VALUE > 0)");
    try run("CREATE DOMAIN dposinta AS posint[]");
    try run("CREATE TABLE dposintatable (f1 dposinta[])");
    try expect("SELECT atttypid::regtype::text, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'dposintatable'::regclass AND attnum > 0", "dposinta[]|dposinta[]");
    try rejects("INSERT INTO dposintatable VALUES (array[array[42]])", error.TypeMismatch);
    try same(db.messages.text(.message), "column \"f1\" is of type dposinta[] but expression is of type integer[]");
    try same(db.messages.text(.hint), "You will need to rewrite or cast the expression.");
    try check(db.messages.position == "INSERT INTO dposintatable VALUES (".len + 1);
    try rejects("INSERT INTO dposintatable VALUES (array[array[42]::posint[]])", error.TypeMismatch);
    try same(db.messages.text(.message), "column \"f1\" is of type dposinta[] but expression is of type posint[]");
    try run("INSERT INTO dposintatable VALUES (array[array[42]::dposinta])");
    try expect("SELECT f1, f1[1], (f1[1])[1] FROM dposintatable", "{\"{42}\"}|{42}|42");
    try expect("SELECT pg_typeof(f1), pg_typeof(f1[1]), pg_typeof(f1[1][1]), pg_typeof((f1[1])[1]) FROM dposintatable", "dposinta[]|dposinta|dposinta|posint");
    try run("UPDATE dposintatable SET f1[2] = array[99]");
    try expect("SELECT f1, f1[1], (f1[2])[1] FROM dposintatable", "{\"{42}\",\"{99}\"}|{42}|99");
    try rejects("UPDATE dposintatable SET f1[2][1] = array[97]", error.ArraySubscriptError);
    try same(db.messages.text(.message), "wrong number of array subscripts");
    // Every way in reads and checks the elements (domain_in).
    try rejects("UPDATE dposintatable SET f1[2] = array[0]", error.CheckViolation);
    try rejects("INSERT INTO dposintatable VALUES ('{\"{1,-1}\"}')", error.CheckViolation);
    try rejects("INSERT INTO dposintatable VALUES ('{\"zed\"}')", error.InvalidTextRepresentation);
    try rejects("UPDATE dposintatable SET f1[1] = 5", error.TypeMismatch);
    try run("INSERT INTO dposintatable VALUES ('{\"{ 1 , 2 }\",NULL}'), (NULL)");
    try expect("SELECT f1, (f1[1])[2] FROM dposintatable ORDER BY (f1[1])[1]", "{\"{1,2}\",NULL}|2;{\"{42}\",\"{99}\"}|NULL;NULL|NULL");
    try expect("SELECT '{\"{ 7}\"}'::dposinta[], array['{3}'::int[]]::dposinta[]", "{\"{7}\"}|{\"{3}\"}");
    try rejects("SELECT array[array[3]]::dposinta[]", error.CannotCoerce);
    try same(db.messages.text(.message), "cannot cast type integer to dposinta");
    try sameState(&.{"SELECT f1, f1[1] FROM dposintatable ORDER BY (f1[1])[1]"});
    try run("DROP TABLE dposintatable");
    try run("DROP DOMAIN posint CASCADE");
}

fn arrays() !void {
    reset();
    try run("CREATE DOMAIN pos AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE mood AS ENUM ('sad', 'happy')");
    try run("CREATE TABLE t(a pos[], m mood[])");
    try run("INSERT INTO t VALUES (ARRAY[1, 2]::pos[], ARRAY['happy', 'sad']::mood[])");
    try expect("SELECT a, m, m[1] FROM t", "{1,2}|{happy,sad}|happy");
    try expect("SELECT pg_typeof(a), pg_typeof(a[1]), pg_typeof(m), pg_typeof(m[1]) FROM t", "pos[]|pos|mood[]|mood");
    try rejects("INSERT INTO t VALUES (ARRAY[0]::pos[], NULL)", error.CheckViolation);
    // ExecEvalCoerceToDomain at run time: no position; a literal reads its
    // elements through domain_in (array_in), at the literal (domain.out).
    try check(db.messages.position == 0);
    try rejects("INSERT INTO t VALUES ('{3,-1}', NULL)", error.CheckViolation);
    try check(std.mem.eql(u8, db.messages.text(.message), "value for domain pos violates check constraint \"pos_check\""));
    try check(db.messages.position == "INSERT INTO t VALUES (".len + 1);
    try expect("SELECT '{3,4}'::pos[], unnest('{5}'::pos[])", "{3,4}|5");
    try rejects("SELECT '{x}'::mood[]", error.InvalidTextRepresentation);
    try run("CREATE DOMAIN posarr AS pos[] CHECK (array_length(VALUE, 1) < 3)");
    try expect("SELECT '{1,2}'::posarr", "{1,2}");
    try rejects("SELECT '{0}'::posarr", error.CheckViolation);
    try rejects("SELECT '{1,2,3}'::posarr", error.CheckViolation);
    // An array of a domain over a composite type (domain.sql's dcomptable):
    // a record[] column whose elements pass the domain's checks.
    try run("CREATE TYPE cpair AS (cf1 INT, cf2 INT)");
    try run("CREATE DOMAIN dcp AS cpair CHECK ((VALUE).cf1 > 0)");
    try run("CREATE TABLE dct(f1 dcp[])");
    try run("INSERT INTO dct VALUES (NULL)");
    try run("UPDATE dct SET f1[1].cf2 = 5");
    try expect("TABLE dct", "{\"(,5)\"}");
    try rejects("UPDATE dct SET f1[1].cf1 = -1", error.CheckViolation);
    try run("UPDATE dct SET f1[1].cf1 = 1");
    try expect("TABLE dct", "{\"(1,5)\"}");
    try sameState(&.{ "SELECT a, m FROM t", "TABLE dct" });
}

// ---- USAGE on column types ----------------------------------------------------

fn usage() !void {
    reset();
    try run("CREATE DOMAIN pd AS INT CHECK (VALUE > 0)");
    try run("CREATE TYPE pe AS ENUM ('a', 'b')");
    try run("REVOKE USAGE ON TYPE pd FROM PUBLIC");
    try run("REVOKE USAGE ON TYPE pe FROM PUBLIC");
    try run("CREATE ROLE w6d_u");
    try run("GRANT USAGE, CREATE ON SCHEMA public TO w6d_u");
    try run("SET ROLE w6d_u");
    try rejects("CREATE TABLE u1(a pd)", error.InsufficientPrivilege);
    try rejects("CREATE TABLE u2(a pe)", error.InsufficientPrivilege);
    try rejects("CREATE TABLE u3(a pd[])", error.InsufficientPrivilege);
    try run("CREATE TABLE u4(a int)");
    try rejects("ALTER TABLE u4 ADD COLUMN b pd", error.InsufficientPrivilege);
    try rejects("ALTER TABLE u4 ALTER COLUMN a TYPE pd", error.InsufficientPrivilege);
    // Casts need no USAGE.
    try same(try query(&db, "SELECT 1::pd, 'a'::pe"), "1|a");
    try rejects("CREATE DOMAIN pd2 AS pd", error.InsufficientPrivilege);
    try run("RESET ROLE");
    try run("GRANT USAGE ON TYPE pd TO w6d_u");
    try run("SET ROLE w6d_u");
    try run("CREATE TABLE u1(a pd)");
    try run("CREATE TABLE u3(a pd[])");
    try run("RESET ROLE");
}

/// The statement fails 42501 with PostgreSQL's message.
fn denied(source: []const u8, wanted: []const u8) !void {
    try rejects(source, error.InsufficientPrivilege);
    const message = db.messages.text(.message);
    if (!std.mem.eql(u8, message, wanted)) std.debug.print("{s}: \"{s}\" (wanted \"{s}\")\n", .{ source, message, wanted });
    try check(std.mem.eql(u8, message, wanted));
}

// check_usage_on_types (privileges.sql, PostgreSQL 18.7): expressions a DDL
// statement stores need USAGE on the types they name (round 15).
fn storedUsage() !void {
    reset();
    try run("CREATE TYPE su_t AS (a int, b int)");
    try run("CREATE DOMAIN su_d AS int");
    try run("REVOKE USAGE ON TYPE su_t FROM PUBLIC");
    try run("REVOKE USAGE ON TYPE su_d FROM PUBLIC");
    try run("CREATE ROLE su_u");
    try run("GRANT USAGE, CREATE ON SCHEMA public TO su_u");
    try run("CREATE TABLE su_own (c int, d text)");
    try run("ALTER TABLE su_own OWNER TO su_u");
    try run("SET ROLE su_u");
    try denied("CREATE DOMAIN su_d4 AS int CHECK (VALUE > ('(0,1)'::su_t).a)", "permission denied for type su_t");
    try denied("CREATE FUNCTION su_f7(a int DEFAULT ('(0,1)'::su_t).a) RETURNS int LANGUAGE SQL AS $$ SELECT $1 $$", "permission denied for type su_t");
    try denied("CREATE INDEX ON su_own ((c::su_d))", "permission denied for type public.su_d");
    try denied("CREATE TABLE su_11 AS (SELECT 1::su_d AS a)", "permission denied for type su_d");
    try denied("CREATE VIEW su_16 AS SELECT ('(0,1)'::su_t).a", "permission denied for type su_t");
    try denied("CREATE TABLE su_12 (c int DEFAULT 0 CHECK (c > 0 AND '(0,1)'::su_t IS NOT NULL))", "permission denied for type su_t");
    try denied("CREATE TABLE su_13 (c int DEFAULT ('(0,1)'::su_t).a)", "permission denied for type su_t");
    try denied("ALTER TABLE su_own ALTER COLUMN c SET DEFAULT ('(0,1)'::su_t).a", "permission denied for type su_t");
    // Casts in a query need no USAGE; a table's own types are its columns'.
    try same(try query(&db, "SELECT ('(0,1)'::su_t).a"), "0");
    try run("CREATE TABLE su_ok (c int DEFAULT 0 CHECK (c >= 0))");
    try run("RESET ROLE");
    try run("GRANT USAGE ON TYPE su_t TO su_u");
    try run("SET ROLE su_u");
    try run("CREATE TABLE su_13 (c int DEFAULT ('(0,1)'::su_t).a)");
    try run("CREATE VIEW su_16 AS SELECT ('(0,1)'::su_t).a");
    try run("RESET ROLE");
}

// ---- collations (wave 6 collations lane) --------------------------------------

fn collations() !void {
    reset();
    try run("CREATE COLLATION mycoll (provider = libc, locale = 'C')");
    try run("CREATE DOMAIN dc AS TEXT COLLATE \"C\"");
    try run("CREATE DOMAIN du AS TEXT COLLATE mycoll");
    try run("CREATE DOMAIN dd AS TEXT COLLATE \"default\"");
    try rejects("CREATE DOMAIN di AS INT COLLATE \"C\"", error.TypeMismatch);
    try rejects("CREATE DOMAIN dx AS TEXT COLLATE nosuch", error.UndefinedObject);
    try run("CREATE DOMAIN dp AS TEXT COLLATE public.mycoll");
    try run("CREATE DOMAIN d2 AS du");
    try rejects("CREATE DOMAIN d3 AS TEXT COLLATE \"C\" COLLATE \"POSIX\"", error.Syntax);
    try expect("SELECT typname, collname FROM pg_type t LEFT JOIN pg_collation c ON c.oid = t.typcollation WHERE typname IN ('dc','du','dd','dp','d2','_dc','_du') ORDER BY 1",
        "_dc|C;_du|mycoll;d2|mycoll;dc|C;dd|default;dp|mycoll;du|mycoll");
    // A domain column takes the domain's collation unless COLLATE names one.
    try run("CREATE TABLE t(a dc, b du, c d2, e dd COLLATE \"C\", f du COLLATE \"default\", g dc[])");
    try expect("SELECT attname, collname FROM pg_attribute a LEFT JOIN pg_collation c ON c.oid = a.attcollation WHERE attrelid = 't'::regclass AND attnum > 0 ORDER BY attnum",
        "a|C;b|mycoll;c|mycoll;e|C;f|default;g|C");
    try expect("SELECT column_name, collation_name, domain_name FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position",
        "a|C|dc;b|mycoll|du;c|mycoll|d2;e|C|dd;f|NULL|du;g|C|NULL");
    try rejects("CREATE TABLE tk(a dc COLLATE nosuch)", error.UndefinedObject);
    // CoerceToDomain: the domain's non-default collation unless the input's
    // is explicit.
    try expect("SELECT collation for ('x'::dc), collation for ('x'::du), collation for ('x'::d2), collation for ('x'::dd), collation for (('x' COLLATE \"POSIX\")::dd), collation for (('x' COLLATE \"POSIX\")::dc)",
        "\"C\"|mycoll|mycoll|\"default\"|\"POSIX\"|\"POSIX\"");
    try run("INSERT INTO t VALUES ('b', 'b', 'b', 'b', 'b', NULL), ('A', 'A', 'A', 'A', 'A', NULL)");
    try expect("SELECT collation for (a), collation for (b), collation for (c), collation for (e), collation for (f) FROM t LIMIT 1", "\"C\"|mycoll|mycoll|\"C\"|\"default\"");
    try expect("SELECT a FROM t WHERE a < 'a' ORDER BY a", "A");
    try rejects("SELECT a = b FROM t LIMIT 1", error.IndeterminateCollation);
    try rejects("SELECT a || b FROM t ORDER BY 1", error.CollationMismatch);
    try run("CREATE TABLE tv(a TEXT)");
    try run("ALTER TABLE tv ALTER COLUMN a TYPE du");
    try run("ALTER TABLE tv ALTER COLUMN a TYPE dc COLLATE \"POSIX\"");
    try run("ALTER TABLE tv ADD COLUMN b du");
    try expect("SELECT attname, collname FROM pg_attribute a LEFT JOIN pg_collation c ON c.oid = a.attcollation WHERE attrelid = 'tv'::regclass AND attnum > 0 ORDER BY attnum", "a|POSIX;b|mycoll");
    try expect("SELECT domain_name, collation_name FROM information_schema.domains WHERE domain_name IN ('dc','du','dd','d2') ORDER BY 1", "d2|mycoll;dc|C;dd|NULL;du|mycoll");
    // DROP COLLATION: domains depend on their collation (2BP01); CASCADE
    // drops them, the domains over them and their columns.
    try rejects("DROP COLLATION mycoll", error.DependentObjects);
    try rejects("DROP COLLATION mycoll RESTRICT", error.DependentObjects);
    try run("CREATE TABLE tw(z INT, w du)");
    try run("DROP COLLATION mycoll CASCADE");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('du','d2','dp','_du') ORDER BY 1", "");
    try expect("SELECT c.relname, a.attname FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid WHERE c.relname IN ('t', 'tv', 'tw') AND a.attnum > 0 AND NOT a.attisdropped ORDER BY 1, a.attnum",
        "t|a;t|e;t|g;tv|a;tw|z");
    try sameState(&.{ "SELECT a, e FROM t ORDER BY a", "SELECT typname FROM pg_type WHERE typname IN ('dc','dd','_dc') ORDER BY 1" });

    // A domain DEFAULT naming the collation drops the domain; a domain
    // CHECK naming it drops the constraint.
    reset();
    try run("CREATE COLLATION mycoll (provider = libc, locale = 'C')");
    try run("CREATE DOMAIN dk AS TEXT CONSTRAINT kc CHECK (VALUE COLLATE mycoll > 'a')");
    try run("CREATE DOMAIN df AS TEXT DEFAULT 'x' COLLATE mycoll");
    try run("CREATE DOMAIN dn AS TEXT");
    try run("ALTER DOMAIN dn ADD CONSTRAINT nc CHECK (VALUE < 'z' COLLATE mycoll) NOT VALID");
    try run("CREATE TABLE t(a dk, b df, c dn, d INT)");
    try rejects("DROP COLLATION mycoll", error.DependentObjects);
    try run("DROP COLLATION mycoll CASCADE");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('dk','df','dn') ORDER BY 1", "dk;dn");
    try expect("SELECT conname FROM pg_constraint WHERE contypid IN ('dk'::regtype, 'dn'::regtype)", "");
    try expect("SELECT attname FROM pg_attribute WHERE attrelid = 't'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum", "a;c;d");
    try sameState(&.{"SELECT typname FROM pg_type WHERE typname IN ('dk','dn') ORDER BY 1"});
}

// ---- ALTER TYPE shared with composite types (wave 6 records lane) ------------

fn alterTypeKinds() !void {
    reset();
    try run("CREATE TYPE mood AS ENUM ('a', 'b')");
    try run("CREATE TYPE comp AS (x INT)");
    try run("CREATE DOMAIN dm AS INT");
    try rejects("ALTER TYPE mood ADD ATTRIBUTE y INT", error.TableNotFound);
    try rejects("ALTER TYPE dm ADD ATTRIBUTE y INT", error.TableNotFound);
    try rejects("ALTER TYPE comp ADD VALUE 'z'", error.WrongObjectType);
    try rejects("ALTER TYPE comp RENAME VALUE 'a' TO 'b'", error.WrongObjectType);
    try rejects("ALTER TYPE mood RENAME ATTRIBUTE a TO b", error.TableNotFound);
    try rejects("ALTER TYPE dm ADD VALUE 'z'", error.WrongObjectType);
    try rejects("ALTER TYPE nosuch ADD VALUE 'z'", error.UndefinedObject);
    try rejects("ALTER TYPE mood OWNER TO PUBLIC", error.UndefinedObject);
}

// ---- DROP OWNED / REASSIGN OWNED (wave 6 privileges lane) --------------------

fn owned() !void {
    reset();
    try run("CREATE ROLE w6d_o");
    try run("CREATE ROLE w6d_p");
    try run("GRANT USAGE, CREATE ON SCHEMA public TO w6d_o, w6d_p");
    try run("SET ROLE w6d_o");
    try run("CREATE DOMAIN od AS INT CONSTRAINT od_pos CHECK (VALUE > 0)");
    try run("CREATE DOMAIN od2 AS od");
    try run("CREATE TYPE oe AS ENUM ('a', 'b')");
    try run("CREATE TABLE ot(a od, b oe)");
    try run("RESET ROLE");
    try run("SET ROLE w6d_p");
    try run("CREATE TABLE pt(x INT, a od, b oe, c od[])");
    try run("CREATE DOMAIN pd AS od");
    try run("RESET ROLE");
    // Another role's columns and domain depend on the types (2BP01);
    // CASCADE drops them with the types and their constraints.
    try rejects("DROP OWNED BY w6d_o", error.DependentObjects);
    try rejects("DROP OWNED BY w6d_o RESTRICT", error.DependentObjects);
    try run("DROP OWNED BY w6d_o CASCADE");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('od', 'od2', 'oe', 'pd', '_od') ORDER BY 1", "");
    try expect("SELECT relname FROM pg_class WHERE relname IN ('ot', 'pt') ORDER BY 1", "pt");
    try expect("SELECT attname FROM pg_attribute WHERE attrelid = 'pt'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum", "x");
    try expect("SELECT count(*) FROM pg_constraint WHERE conname = 'od_pos'", "0");
    try run("GRANT USAGE, CREATE ON SCHEMA public TO w6d_o");
    try run("SET ROLE w6d_o");
    try run("CREATE DOMAIN od AS INT CONSTRAINT od_pos CHECK (VALUE > 0)");
    try run("CREATE TABLE ot(a od)");
    try run("RESET ROLE");
    // REASSIGN OWNED moves the domain and its array type.
    try run("REASSIGN OWNED BY w6d_o TO w6d_p");
    try expect("SELECT t.typname, r.rolname FROM pg_type t JOIN pg_roles r ON r.oid = t.typowner WHERE t.typname IN ('od', '_od') ORDER BY 1", "_od|w6d_p;od|w6d_p");
    try run("DROP OWNED BY w6d_p");
    try expect("SELECT typname FROM pg_type WHERE typname IN ('od', '_od') ORDER BY 1", "");
    try expect("SELECT count(*) FROM pg_constraint WHERE conname = 'od_pos'", "0");
    try sameState(&.{ "SELECT relname FROM pg_class WHERE relname IN ('ot', 'pt') ORDER BY 1", "SELECT typname FROM pg_type WHERE typname IN ('od', 'od2', 'oe', 'pd') ORDER BY 1" });
}

// ---- crafted records ----------------------------------------------------------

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

fn craftedRecords() !void {
    reset();
    // A version-1 domain record (before this lane) still replays.
    const zero = "\x00\x00\x00\x00";
    const legacy = "\x01\x00\x00\x00\x01\x00\x00\x00" ++ "\x46\x0a" ++ "\x00\x40\x00\x00" ++ "\x98\x08\x00\x00" ++ zero ++ zero ++
        "\x0a\x00\x00\x00" ++ zero ++ zero ++ "\x03old" ++ "\x00" ++ "\x04\x00_old" ++ "\x00\x00" ++
        "\x01\x02\x01\x05" ++ "\x00\x00\x00\x00\x00\x00\x00\x00";
    try db.applyChangeRecord(legacy, &scratch);
    var other: DB.ReplayScratch = .{};
    try replica.applyChangeRecord(legacy, &other);
    for ([_]*DB{ &db, &replica }) |target| {
        try same(try query(target, "SELECT 3::old, pg_typeof(3::old)"), "3|old");
        if (target.execute("SELECT 0::old", &result_buffer)) |_| return error.InvalidStatementAccepted else |err| try check(err == error.CheckViolation);
        if (target.execute("SELECT NULL::old", &result_buffer)) |_| return error.InvalidStatementAccepted else |err| try check(err == error.NotNullViolation);
    }
    // ALTER DOMAIN rewrites it as version 2 with constraint objects.
    try run("ALTER DOMAIN old ADD CONSTRAINT old_small CHECK (VALUE < 10)");
    try expect("SELECT conname, contype FROM pg_constraint WHERE contypid = (SELECT oid FROM pg_type WHERE typname = 'old') ORDER BY conname", "old_check|c;old_not_null|n;old_small|c");
    try rejects("SELECT 0::old", error.CheckViolation);
    try rejects("SELECT 10::old", error.CheckViolation);

    // Version 3 of a domain payload is unknown.
    var used: usize = 0;
    var result: DB.Result = .{};
    try db.executeChanges("CREATE DOMAIN crafted AS INT NOT NULL CHECK (VALUE > 0)", &result, &crafted, &used, null, null);
    const array_name = std.mem.indexOf(u8, crafted[0..used], "_crafted") orelse return error.MissingArrayName;
    const version = array_name + "_crafted".len + 2;
    try check(crafted[version] == 2);
    crafted[version] = 3;
    try rejectRecord(crafted[0..used], error.UnsupportedLogVersion);
    crafted[version] = 2;
    // A NOT NULL constraint object with CHECK text is invalid.
    const not_null = std.mem.indexOf(u8, crafted[0..used], "crafted_not_null") orelse return error.MissingConstraint;
    // flags u32 follows kind, oid, target, grantee, sub and owner; the name
    // (length-prefixed) follows grant_flags.
    const flags = not_null - 1 - 4 - 4;
    try check(crafted[flags] == 1);
    crafted[flags] = 0;
    try rejectRecord(crafted[0..used], error.InvalidChangeRecord);
    crafted[flags] = 1;
    try replica.applyChangeRecord(crafted[0..used], &scratch);
    try expect("SELECT 1::crafted", "1");

    // Enum layout version 2 with out-of-order sort keys is invalid.
    try run("CREATE TYPE e AS ENUM ('a', 'c')");
    used = 0;
    try db.executeChanges("ALTER TYPE e ADD VALUE 'b' AFTER 'a'", &result, &crafted, &used, null, null);
    const label_b = std.mem.lastIndexOf(u8, crafted[0..used], "\x01b") orelse return error.MissingLabel;
    const key = label_b + 2 + 4;
    const saved = crafted[key + 7];
    crafted[key + 7] = 0xff;
    try rejectRecord(crafted[0..used], error.InvalidChangeRecord);
    crafted[key + 7] = saved;
    try replica.applyChangeRecord(crafted[0..used], &scratch);
    try expect("SELECT enumlabel FROM pg_enum WHERE enumtypid = (SELECT oid FROM pg_type WHERE typname = 'e') ORDER BY enumsortorder", "a;b;c");

    // Value tag 47 names an enum type (an OID below 16384 is invalid).
    try run("CREATE TABLE ev(v e)");
    const enum_oid = try std.fmt.parseInt(u32, try query(&db, "SELECT oid FROM pg_type WHERE typname = 'e'"), 10);
    used = 0;
    try db.executeChanges("INSERT INTO ev VALUES ('b')", &result, &crafted, &used, null, null);
    const pattern: [5]u8 = .{ 47, @truncate(enum_oid), @truncate(enum_oid >> 8), @truncate(enum_oid >> 16), @truncate(enum_oid >> 24) };
    const tag = std.mem.indexOf(u8, crafted[0..used], &pattern) orelse return error.MissingValueTag;
    const type_oid = crafted[tag + 1 ..][0..4].*;
    @memcpy(crafted[tag + 1 ..][0..4], "\x01\x00\x00\x00");
    try rejectRecord(crafted[0..used], error.InvalidChangeRecord);
    @memcpy(crafted[tag + 1 ..][0..4], &type_oid);
    try replica.applyChangeRecord(crafted[0..used], &scratch);
    try expect("SELECT v FROM ev", "b");
    try sameState(&.{ "SELECT typname, typtype FROM pg_type WHERE typname IN ('old', 'crafted', 'e') ORDER BY typname", "SELECT v FROM ev" });
}

var result_buffer: DB.Result = .{};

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

fn wireQuery(session: *Session, connection: *Store.Connection, command: []const u8) ![]const u8 {
    var packet: [512]u8 = undefined;
    packet[0] = 'Q';
    const length = command.len + 5;
    packet[1..5].* = .{ @intCast(length >> 24), @intCast((length >> 16) & 0xff), @intCast((length >> 8) & 0xff), @intCast(length & 0xff) };
    @memcpy(packet[5..][0..command.len], command);
    packet[length] = 0;
    const reply = try session.handle(connection, packet[0 .. length + 1], &output);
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

fn oidOf(session: *Session, connection: *Store.Connection, comptime name: []const u8) !i64 {
    const reply = try wireQuery(session, connection, "SELECT oid FROM pg_type WHERE typname = '" ++ name ++ "'");
    const row = try frame(reply, 'D');
    return std.fmt.parseInt(i64, row[6..], 10);
}

fn wireContracts() !void {
    var connection: Store.Connection = .{ .store = &store, .id = 1 };
    var session: Session = .{};
    const startup = "\x00\x00\x00\x15\x00\x03\x00\x00user\x00ramsql\x00\x00";
    const initiated = try session.handle(&connection, startup, &output);
    try check(initiated.consumed == startup.len and session.startup);
    for ([_][]const u8{
        "CREATE DOMAIN pos AS INT CHECK (VALUE > 0)", "CREATE DOMAIN code AS VARCHAR(3) NOT NULL DEFAULT 'abc'",
        "CREATE TYPE mood AS ENUM ('sad', 'happy')",   "CREATE TABLE t(a pos, b code, c pos[], m mood, n mood[])",
        "INSERT INTO t(a, c, m, n) VALUES (1, '{2}', 'happy', '{sad}')",
    }) |command| _ = try frame(try wireQuery(&session, &connection, command), 'C');
    const pos_array = try oidOf(&session, &connection, "_pos");
    const mood = try oidOf(&session, &connection, "mood");
    const mood_array = try oidOf(&session, &connection, "_mood");
    // F251 / S092 (native PostgreSQL 18.7): a domain reports its base type
    // and typmod, a domain array its own array type, an enum its type.
    const selected = try wireQuery(&session, &connection, "SELECT a, b, c, m, n FROM t");
    const description = try frame(selected, 'T');
    try check(std.mem.eql(i64, &(try field(description, 0)), &.{ 23, 4, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 1)), &.{ 1043, -1, 7 }));
    try check(std.mem.eql(i64, &(try field(description, 2)), &.{ pos_array, -1, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 3)), &.{ mood, 4, -1 }));
    try check(std.mem.eql(i64, &(try field(description, 4)), &.{ mood_array, -1, -1 }));
    try check(std.mem.eql(u8, try frame(selected, 'D'), "\x00\x05\x00\x00\x00\x011\x00\x00\x00\x03abc\x00\x00\x00\x03{2}\x00\x00\x00\x05happy\x00\x00\x00\x05{sad}"));
    // Messages (wave 6 messages lane; native PostgreSQL 18.7): the domain
    // and its constraint, with the schema, datatype and constraint fields.
    const invalid = try frame(try wireQuery(&session, &connection, "INSERT INTO t(a) VALUES (0)"), 'E');
    try check(std.mem.indexOf(u8, invalid, "C23514\x00Mvalue for domain pos violates check constraint \"pos_check\"\x00") != null);
    try check(std.mem.indexOf(u8, invalid, "spublic\x00dpos\x00npos_check\x00") != null);
    const missing = try frame(try wireQuery(&session, &connection, "SELECT NULL::code"), 'E');
    try check(std.mem.indexOf(u8, missing, "C23502\x00Mdomain code does not allow null values\x00") != null);
    try check(std.mem.indexOf(u8, missing, "spublic\x00dcode\x00") != null);
    const unsafe = try wireQuery(&session, &connection, "SELECT 'nope'::mood");
    try check(std.mem.indexOf(u8, try frame(unsafe, 'E'), "C22P02\x00") != null);
    try check(std.mem.eql(u8, try frame(try wireQuery(&session, &connection, "ALTER DOMAIN pos ADD CHECK (VALUE < 100) NOT VALID"), 'C'), "ALTER DOMAIN\x00"));
    try check(std.mem.eql(u8, try frame(try wireQuery(&session, &connection, "ALTER TYPE mood ADD VALUE 'ok' BEFORE 'happy'"), 'C'), "ALTER TYPE\x00"));
    for ([_][]const u8{ "CREATE DOMAIN maybe AS INT", "CREATE TABLE w(z INT, v maybe)", "INSERT INTO w VALUES (1, NULL)" }) |command| _ = try frame(try wireQuery(&session, &connection, command), 'C');
    const nulls = try frame(try wireQuery(&session, &connection, "ALTER DOMAIN maybe SET NOT NULL"), 'E');
    try check(std.mem.indexOf(u8, nulls, "C23502\x00Mcolumn \"v\" of table \"w\" contains null values\x00") != null);
    try check(std.mem.indexOf(u8, nulls, "spublic\x00tw\x00cv\x00") != null);
    // DROP without CASCADE lists every dependent (the array type's
    // columns first); CASCADE sends one NOTICE.
    const restricted = try frame(try wireQuery(&session, &connection, "DROP DOMAIN pos"), 'E');
    try check(std.mem.indexOf(u8, restricted, "C2BP01\x00Mcannot drop type pos because other objects depend on it\x00" ++
        "Dcolumn c of table t depends on type pos[]\ncolumn a of table t depends on type pos\x00HUse DROP ... CASCADE to drop the dependent objects too.\x00") != null);
    const enum_restricted = try frame(try wireQuery(&session, &connection, "DROP TYPE mood"), 'E');
    try check(std.mem.indexOf(u8, enum_restricted, "Dcolumn n of table t depends on type mood[]\ncolumn m of table t depends on type mood\x00") != null);
    const cascaded = try wireQuery(&session, &connection, "DROP DOMAIN pos CASCADE");
    try check(std.mem.indexOf(u8, try frame(cascaded, 'N'), "Mdrop cascades to 2 other objects\x00Ddrop cascades to column c of table t\ndrop cascades to column a of table t\x00") != null);
    try check(std.mem.eql(u8, try frame(cascaded, 'C'), "DROP DOMAIN\x00"));
}

// ---- domains over user base types (create_type.sql) ----------------------

fn baseTypeDomains() !void {
    reset();
    // Base type DDL replays (round 16): the shell type (split 0, no array
    // type yet), routines over cstring, the defined type and ALTER TYPE.
    try run("CREATE TYPE myvarchar");
    try run("CREATE FUNCTION myvarcharin(cstring, oid, integer) RETURNS myvarchar LANGUAGE internal IMMUTABLE STRICT AS 'varcharin'");
    try run("CREATE FUNCTION myvarcharout(myvarchar) RETURNS cstring LANGUAGE internal IMMUTABLE STRICT AS 'varcharout'");
    try run("CREATE FUNCTION myvarcharsend(myvarchar) RETURNS bytea LANGUAGE internal STABLE STRICT AS 'varcharsend'");
    // A second shell in the same schema (its empty array name is no clash),
    // made by a C-style function's unknown result type (compute_return_type).
    try run("CREATE FUNCTION int42_in(cstring) RETURNS int42 LANGUAGE internal IMMUTABLE STRICT AS 'int4in'");
    // RETURNS internal (a planner support function, misc_functions.sql;
    // round 19): pg_catalog's pseudo-type 2281, never a new shell type.
    try run("CREATE FUNCTION w19_support(internal) RETURNS internal LANGUAGE internal STRICT AS 'int4in'");
    try expect("SELECT prorettype, pronargs FROM pg_proc WHERE proname = 'w19_support'", "2281|1");
    try expect("SELECT count(*) FROM pg_type WHERE typname = 'internal' AND typnamespace <> 'pg_catalog'::regnamespace", "0");
    try run("DROP FUNCTION w19_support(internal)");
    try sameState(&.{
        "SELECT typname, typtype, typinput FROM pg_type WHERE typname IN ('myvarchar', 'int42', '_myvarchar', '_int42') ORDER BY 1",
        "SELECT proname, pronargs, prorettype FROM pg_proc WHERE proname IN ('myvarcharin', 'myvarcharout', 'myvarcharsend', 'int42_in') ORDER BY 1",
    });
    // Shell types (create_type.out): typtype p, shell_in, no array type.
    try expect("SELECT typname, typtype, typinput FROM pg_type WHERE typname IN ('myvarchar', 'int42', '_myvarchar', '_int42') ORDER BY 1",
        "int42|p|shell_in;myvarchar|p|shell_in");
    // A shell type: typenameType's 42704.
    try rejects("CREATE DOMAIN shelldom AS myvarchar", error.UndefinedObject);
    try check(std.mem.eql(u8, db.messages.text(.message), "type \"myvarchar\" is only a shell"));
    try run("CREATE TYPE myvarchar (input = myvarcharin, output = myvarcharout, alignment = integer, storage = main)");
    try run("CREATE DOMAIN myvarchardom AS myvarchar");
    try run("ALTER TYPE myvarchar SET (storage = extended)");
    try run("ALTER TYPE myvarchar SET (send = myvarcharsend)");
    // The domain shows the base's output, send and storage (create_type.out).
    try expect("SELECT typinput, typoutput, typreceive, typsend, typmodin, typmodout, typstorage FROM pg_type WHERE typname = 'myvarchardom'",
        "domain_in|myvarcharout|domain_recv|myvarcharsend|-|-|x");
    try expect("SELECT typtype, typbasetype = (SELECT oid FROM pg_type WHERE typname = 'myvarchar') FROM pg_type WHERE typname = 'myvarchardom'", "d|t");
    try expect("SELECT typinput, typoutput, typreceive, typsend, typmodin, typmodout, typstorage FROM pg_type WHERE typname = '_myvarchardom'",
        "array_in|array_out|array_recv|array_send|-|-|x");
    try expect("SELECT typname, typtype FROM pg_type WHERE typname IN ('myvarchar', '_myvarchar') ORDER BY 1", "_myvarchar|b;myvarchar|b");
    try sameState(&.{
        "SELECT typname, typtype, typinput, typoutput, typsend, typstorage, typalign FROM pg_type WHERE typname IN ('myvarchar', '_myvarchar', 'myvarchardom', '_myvarchardom', 'int42') ORDER BY 1",
    });
    try rejects("DROP FUNCTION myvarcharsend(myvarchar)", error.DependentObjects);
    const function_detail = db.messages.text(.detail);
    try check(std.mem.startsWith(u8, function_detail, "type myvarchar depends on function myvarcharsend(myvarchar)\n"));
    try check(std.mem.endsWith(u8, function_detail, "\ntype myvarchardom depends on function myvarcharsend(myvarchar)"));
    try rejects("DROP TYPE myvarchar", error.DependentObjects);
    try check(std.mem.indexOf(u8, db.messages.text(.detail), "\ntype myvarchardom depends on type myvarchar") != null);
    try run("DROP TYPE myvarchar CASCADE");
    try expect("SELECT count(*) FROM pg_type WHERE typname IN ('myvarchar', 'myvarchardom', '_myvarchardom')", "0");
    try sameState(&.{
        "SELECT typname FROM pg_type WHERE typname IN ('myvarchar', 'myvarchardom', 'int42') ORDER BY 1",
        "SELECT proname FROM pg_proc WHERE proname LIKE 'myvarchar%' OR proname = 'int42_in' ORDER BY 1",
    });
}

// ---- composites over user base types (create_type.sql, round 17) -------

fn baseTypeComposites() !void {
    reset();
    for ([_][]const u8{
        "CREATE TYPE int42",
        "CREATE TYPE text_w_default",
        "CREATE FUNCTION int42_in(cstring) RETURNS int42 AS 'int4in' LANGUAGE internal STRICT IMMUTABLE",
        "CREATE FUNCTION int42_out(int42) RETURNS cstring AS 'int4out' LANGUAGE internal STRICT IMMUTABLE",
        "CREATE FUNCTION text_w_default_in(cstring) RETURNS text_w_default AS 'textin' LANGUAGE internal STRICT IMMUTABLE",
        "CREATE FUNCTION text_w_default_out(text_w_default) RETURNS cstring AS 'textout' LANGUAGE internal STRICT IMMUTABLE",
        "CREATE TYPE int42 (internallength = 4, input = int42_in, output = int42_out, alignment = int4, default = 42, passedbyvalue)",
        "CREATE TYPE text_w_default (internallength = variable, input = text_w_default_in, output = text_w_default_out, alignment = int4, default = 'zippo')",
        "CREATE TABLE default_test (f1 text_w_default, f2 int42)",
        "INSERT INTO default_test DEFAULT VALUES",
        // A stand-alone composite type of base type attributes, and an SQL
        // function returning its rows (create_type.out).
        "CREATE TYPE default_test_row AS (f1 text_w_default, f2 int42)",
        "CREATE FUNCTION get_default_test() RETURNS SETOF default_test_row AS ' SELECT * FROM default_test; ' LANGUAGE SQL",
    }) |command| try run(command);
    try expect("SELECT * FROM get_default_test()", "zippo|42");
    // The attributes are of the base types (atttypid), typmod -1.
    try expect("SELECT a.attname, t.typname, a.atttypmod FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid " ++
        "WHERE a.attrelid = (SELECT typrelid FROM pg_type WHERE typname = 'default_test_row') ORDER BY a.attnum", "f1|text_w_default|-1;f2|int42|-1");
    // record_in and the table's row type read the fields through the base types.
    try expect("SELECT '(abc,7)'::default_test_row", "(abc,7)");
    try expect("SELECT d FROM default_test d", "(zippo,42)");
    // Stored records with base type fields, flat (tag 57) and nested (tag
    // 49), replay as their own base types (round 18: the fields' pg_type
    // OID 0 came back as int4-like int42, a text one a conflict).
    try run("CREATE TABLE base_rows (r default_test_row)");
    try run("INSERT INTO base_rows VALUES ('(abc,7)')");
    try run("CREATE TYPE base_outer AS (i default_test_row, n int)");
    try run("CREATE TABLE base_nested (o base_outer)");
    try run("INSERT INTO base_nested VALUES (ROW('(xyz,9)'::default_test_row, 3))");
    try expect("SELECT r FROM base_rows", "(abc,7)");
    try expect("SELECT o FROM base_nested", "(\"(xyz,9)\",3)");
    try sameState(&.{ "SELECT r FROM base_rows", "SELECT o FROM base_nested" });
    try run("DROP TABLE base_nested, base_rows");
    try run("DROP TYPE base_outer");
    // COMMENT ON COLUMN of an attribute (get_object_address_attribute).
    try rejects("COMMENT ON COLUMN default_test_row.nope IS 'bad comment'", error.ColumnNotFound);
    try check(std.mem.eql(u8, db.messages.text(.message), "column \"nope\" of relation \"default_test_row\" does not exist"));
    try run("COMMENT ON TYPE default_test_row IS 'good comment'");
    try run("COMMENT ON COLUMN default_test_row.f1 IS 'good comment'");
    try expect("SELECT objsubid, description FROM pg_description WHERE objoid = (SELECT typrelid FROM pg_type WHERE typname = 'default_test_row')", "1|good comment");
    try run("COMMENT ON COLUMN default_test_row.f1 IS NULL");
    try expect("SELECT count(*) FROM pg_description WHERE objoid = (SELECT typrelid FROM pg_type WHERE typname = 'default_test_row')", "0");
    // A base type an attribute names stays (2BP01); DROP TYPE takes the
    // attribute's comment and the function along.
    try rejects("DROP TYPE int42", error.DependentObjects);
    try run("COMMENT ON COLUMN default_test_row.f2 IS 'kept until the drop'");
    try run("DROP TYPE default_test_row CASCADE");
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'get_default_test'", "0");
    try expect("SELECT count(*) FROM pg_description WHERE objsubid <> 0", "0");
    try sameState(&.{
        "SELECT typname FROM pg_type WHERE typname IN ('int42', 'text_w_default', 'default_test_row') ORDER BY 1",
        "SELECT * FROM default_test",
    });
}

/// Type modifiers of user base types through typmod_in and typmod_out
/// (create_type.out 243; round 22): checked, stored per column, shown.
fn baseTypeModifiers() !void {
    reset();
    try run("CREATE TYPE measured");
    try run("CREATE FUNCTION measured_in(cstring) RETURNS measured AS 'textin' LANGUAGE internal STRICT IMMUTABLE");
    try run("CREATE FUNCTION measured_out(measured) RETURNS cstring AS 'textout' LANGUAGE internal STRICT IMMUTABLE");
    try run("CREATE TYPE measured (internallength = variable, input = measured_in, output = measured_out, typmod_in = numerictypmodin, typmod_out = numerictypmodout)");
    try run("CREATE TYPE lettered");
    try run("CREATE FUNCTION lettered_in(cstring) RETURNS lettered AS 'textin' LANGUAGE internal STRICT IMMUTABLE");
    try run("CREATE FUNCTION lettered_out(lettered) RETURNS cstring AS 'textout' LANGUAGE internal STRICT IMMUTABLE");
    try run("CREATE TYPE lettered (internallength = variable, input = lettered_in, output = lettered_out, typmod_in = varchartypmodin, typmod_out = varchartypmodout)");
    try run("CREATE TYPE plain_base");
    try run("CREATE FUNCTION plain_in(cstring) RETURNS plain_base AS 'textin' LANGUAGE internal STRICT IMMUTABLE");
    try run("CREATE FUNCTION plain_out(plain_base) RETURNS cstring AS 'textout' LANGUAGE internal STRICT IMMUTABLE");
    try run("CREATE TYPE plain_base (internallength = variable, input = plain_in, output = plain_out)");
    const refused = [_][2][]const u8{
        .{ "measured(42,13,7)", "invalid NUMERIC type modifier" },
        .{ "measured(1001)", "NUMERIC precision 1001 must be between 1 and 1000" },
        .{ "measured(5,-1001)", "NUMERIC scale -1001 must be between -1000 and 1000" },
        .{ "lettered(0)", "length for type varchar must be at least 1" },
        .{ "lettered(3,4)", "invalid type modifier" },
    };
    for (refused) |item| {
        var buffer: [96]u8 = undefined;
        try rejects(try std.fmt.bufPrint(&buffer, "CREATE TABLE modified (a {s})", .{item[0]}), error.InvalidParameterValue);
        try check(std.mem.eql(u8, db.messages.text(.message), item[1]) and db.messages.position == 26);
    }
    try rejects("CREATE TABLE modified (a plain_base(3))", error.Syntax);
    try check(std.mem.eql(u8, db.messages.text(.message), "type modifier is not allowed for type \"plain_base\""));
    try run("CREATE TABLE modified (a measured(42,13), b measured(7)[], c lettered(9), d measured)");
    try run("INSERT INTO modified VALUES ('one', NULL, 'three', 'four')");
    try run("ALTER TABLE modified ADD COLUMN e lettered(8)");
    const modifiers = "SELECT attname, format_type(atttypid, atttypmod), atttypmod, attcollation FROM pg_attribute WHERE attrelid = 'modified'::regclass AND attnum > 0 ORDER BY attnum";
    try expect(modifiers, "a|measured(42,13)|2752529|0;b|measured(7,0)[]|458756|0;c|lettered(9)|13|0;d|measured|-1|0;e|lettered(8)|12|0");
    try sameState(&.{ modifiers, "SELECT * FROM modified" });
    try run("DROP TABLE modified");
    try run("DROP TYPE measured, lettered, plain_base CASCADE");
}

pub fn main(init: std.process.Init) !void {
    const sections = [_]struct { name: []const u8, run: *const fn () anyerror!void }{
        .{ .name = "create domain", .run = &createDomain },
        .{ .name = "domain columns", .run = &domainColumns },
        .{ .name = "alter domain", .run = &alterDomain },
        .{ .name = "view columns", .run = &viewColumns },
        .{ .name = "enums", .run = &enums },
        .{ .name = "arrays", .run = &arrays },
        .{ .name = "nested arrays", .run = &nestedArrays },
        .{ .name = "usage", .run = &usage },
        .{ .name = "stored usage", .run = &storedUsage },
        .{ .name = "collations", .run = &collations },
        .{ .name = "owned", .run = &owned },
        .{ .name = "alter type kinds", .run = &alterTypeKinds },
        .{ .name = "base type domains", .run = &baseTypeDomains },
        .{ .name = "base type composites", .run = &baseTypeComposites },
        .{ .name = "base type modifiers", .run = &baseTypeModifiers },
        .{ .name = "crafted records", .run = &craftedRecords },
        .{ .name = "wire", .run = &wireContracts },
    };
    for (sections) |section| {
        section.run() catch |err| {
            std.debug.print("domains section '{s}' stopped after {d} assertions: {s}\n", .{ section.name, assertions, @errorName(err) });
            return err;
        };
    }
    var report: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"sql-domains\",\"pass\":true,\"assertions\":{d},\"records_replayed\":{d}}}\n", .{ assertions, records_applied });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
