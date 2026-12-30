//! Permanent column numbers (docs/SQL_COLUMN_NUMBERS.md) and what ALTER
//! COLUMN TYPE rebuilds: numbers that survive DROP COLUMN, RETURNING a
//! system column of a routed row, views over a table's row type, index
//! statistics targets, array type names, and the OIDs, comments and CHECK
//! text after a type change. Expectations are PostgreSQL 18.7's, most of
//! them its regression suite's own statements. Every committed record is
//! replayed; the replica must answer alike.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 32, .work_rows = 1024, .name_bytes = 64, .text_bytes = 256, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 4, .schemas = 4, .expr_nodes = 1024 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("column-numbers contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.ColumnNumbersContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render(result: *const DB.Result) ![]const u8 {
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
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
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
    return render(&result);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the completed statement's result.
fn replicate(source: []const u8) !DB.Result {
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
    return result;
}

fn run(source: []const u8) !void {
    _ = try replicate(source);
}

/// The statement writes no change record (nothing durable changes).
fn quiet(source: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(used == 0);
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
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0 and db.usage().table_locks == 0);
}

/// As `rejects`, and the error's message (and detail / hint when given)
/// reads as PostgreSQL 18.7's.
fn rejectsSaying(source: []const u8, wanted: anyerror, message: []const u8, extra: ?[]const u8, probe: []const u8, unchanged: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err) orelse return error.ColumnNumbersContractFailed;
        try same(report.text(.message), message);
        if (extra) |text| try same(if (report.text(.detail).len != 0) report.text(.detail) else report.text(.hint), text);
    }
    try check(used == 0);
    try same(try query(&db, probe), unchanged);
}

/// The statement fails with `wanted` reported at 1-based `position`
/// (0: no position), as PostgreSQL 18.7's LINE pointer.
fn rejectsAt(source: []const u8, wanted: anyerror, position: usize) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        try check(err == wanted);
        const report = db.errorReport(err) orelse return error.ColumnNumbersContractFailed;
        if (report.position != position) std.debug.print("{s}: position {d} (wanted {d})\n", .{ source, report.position, position });
        try check(report.position == position);
    }
}

fn statement(slot: u16, source: []const u8) !void {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn rows(slot: u16, source: []const u8) ![]const u8 {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(&result);
}

fn statementFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    if (db.statement(slot, source, &result, .{})) |_| {
        std.debug.print("accepted in transaction: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// Encodes, replays and publishes a transaction (Store.commit order).
fn commit(slot: u16) !void {
    if (!db.readOnly(slot)) {
        const payload = db.prepareCommit(slot, &record) catch |err| {
            std.debug.print("commit of slot {d} after assertion {d}: {s}\n", .{ slot, assertions, @errorName(err) });
            return err;
        };
        try replica.applyChangeRecord(payload, &scratch);
        records_applied += 1;
    }
    db.publishCommit(slot);
}

/// Primary and replica both answer `wanted`.
fn both(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
    try same(try query(&replica, source), wanted);
}

fn numbers(comptime table: []const u8, wanted: []const u8) !void {
    try both("SELECT attname, attnum, attisdropped FROM pg_attribute WHERE attrelid = '" ++ table ++ "'::regclass AND attnum > 0 ORDER BY attnum", wanted);
}

fn droppedNumbers() !void {
    try run("CREATE TABLE t (d1 int, d2 text, k int, d3 varchar(5))");
    try run("INSERT INTO t VALUES (1, 'x', 7, 'y')");
    try numbers("t", "d1|1|f;d2|2|f;k|3|f;d3|4|f");
    try run("ALTER TABLE t DROP COLUMN d1");
    try run("ALTER TABLE t DROP COLUMN d2");
    try run("ALTER TABLE t DROP COLUMN d3");
    try numbers("t", "........pg.dropped.1........|1|t;........pg.dropped.2........|2|t;k|3|f;........pg.dropped.4........|4|t");
    // RemoveAttributeById: no type, the lengths and typmod stay.
    try both("SELECT attnum, atttypid, attlen, atttypmod, attnotnull, atthasdef FROM pg_attribute WHERE attrelid = 't'::regclass AND attisdropped ORDER BY attnum", "1|0|4|-1|f|f;2|0|-1|-1|f|f;4|0|-1|9|f|f");
    try both("SELECT relnatts FROM pg_class WHERE relname = 't'", "4");
    // A number is not used again.
    try run("ALTER TABLE t ADD COLUMN d1 int DEFAULT 5");
    try numbers("t", "........pg.dropped.1........|1|t;........pg.dropped.2........|2|t;k|3|f;........pg.dropped.4........|4|t;d1|5|f");
    try both("SELECT * FROM t", "7|5");
    // Keys, defaults and comments name the numbers.
    try run("ALTER TABLE t ADD CONSTRAINT tk UNIQUE (d1, k)");
    try both("SELECT conkey::text FROM pg_constraint WHERE conname = 'tk'", "{5,3}");
    try both("SELECT indkey::text FROM pg_index WHERE indexrelid = 'tk'::regclass", "5 3");
    try both("SELECT adnum FROM pg_attrdef WHERE adrelid = 't'::regclass", "5");
    try run("COMMENT ON COLUMN t.d1 IS 'five'");
    try both("SELECT objsubid, col_description('t'::regclass, 5), col_description('t'::regclass, 2) FROM pg_description WHERE objoid = 't'::regclass AND objsubid <> 0", "5|five|NULL");
    // ROLLBACK keeps the column and its number.
    const slot = try db.begin();
    try statement(slot, "ALTER TABLE t DROP COLUMN k");
    try same(try rows(slot, "SELECT count(*) FROM pg_attribute WHERE attrelid = 't'::regclass AND attisdropped"), "4");
    db.abort(slot);
    try both("SELECT attnum FROM pg_attribute WHERE attrelid = 't'::regclass AND attname = 'k'", "3");
    try run("DROP TABLE t");
    // insert.out: the number of `a` after two drops.
    try run("CREATE TABLE m (b int NOT NULL, a int NOT NULL)");
    try run("ALTER TABLE m DROP a");
    try run("ALTER TABLE m ADD a int");
    try run("ALTER TABLE m DROP a");
    try run("ALTER TABLE m ADD a int NOT NULL");
    try both("SELECT attnum FROM pg_attribute WHERE attrelid = 'm'::regclass AND attname = 'a'", "4");
    try run("DROP TABLE m");
}

/// privileges.out: has_column_privilege of a dropped or missing number, or
/// of a dropped column's placeholder name, is NULL; its old name is an error.
fn columnPrivileges() !void {
    try run("CREATE TABLE mytable (f1 int, f2 int, f3 int)");
    try run("ALTER TABLE mytable DROP COLUMN f2");
    try both("SELECT has_column_privilege('mytable', 2::int2, 'select'), has_column_privilege('mytable', 3::int2, 'select'), has_column_privilege('mytable', 99::int2, 'select')", "NULL|t|NULL");
    try rejectsSaying("SELECT has_column_privilege('mytable', 'f2', 'select')", error.ColumnNotFound, "column \"f2\" of relation \"mytable\" does not exist", null, "SELECT 1", "1");
    try both("SELECT has_column_privilege('mytable', '........pg.dropped.2........', 'select')", "NULL");
    try run("DROP TABLE mytable");
}

/// update.out 812-860.
fn routedSystemColumns() !void {
    try run("CREATE TABLE utrtest (a int, b text) PARTITION BY LIST (a)");
    try run("CREATE TABLE utr1 (a int CHECK (a IN (1)), q text, b text)");
    try run("CREATE TABLE utr2 (a int CHECK (a IN (2)), b text)");
    try run("ALTER TABLE utr1 DROP COLUMN q");
    try run("ALTER TABLE utrtest ATTACH PARTITION utr1 FOR VALUES IN (1)");
    try run("ALTER TABLE utrtest ATTACH PARTITION utr2 FOR VALUES IN (2)");
    const slot = try db.begin();
    try same(try rows(slot, "INSERT INTO utrtest VALUES (1, 'foo') RETURNING *, tableoid::regclass::text, xmin = pg_current_xact_id()::xid AS xmin_ok"), "1|foo|utr1|t");
    try commit(slot);
    try rejectsSaying("INSERT INTO utrtest VALUES (2, 'bar') RETURNING *, tableoid::regclass, xmin = pg_current_xact_id()::xid AS xmin_ok", error.UnsupportedStatement, "cannot retrieve a system column in this context", null, "SELECT count(*) FROM utrtest", "1");
    try same(try render(&try replicate("INSERT INTO utrtest VALUES (2, 'bar') RETURNING *, tableoid::regclass::text")), "2|bar|utr2");
    try same(try render(&try replicate("UPDATE utrtest SET b = b || b FROM (VALUES (1), (2)) s(x) WHERE a = s.x RETURNING *, tableoid::regclass::text")), "1|foofoo|1|utr1;2|barbar|2|utr2");
    try both("SELECT * FROM utrtest ORDER BY a", "1|foofoo;2|barbar");
    const updated = try db.begin();
    try same(try rows(updated, "UPDATE utrtest SET b = b || b FROM (VALUES (1), (2)) s(x) WHERE a = s.x RETURNING *, tableoid::regclass::text, xmin = pg_current_xact_id()::xid"), "1|foofoofoofoo|1|utr1|t;2|barbarbarbar|2|utr2|t");
    db.abort(updated);
    try rejectsSaying("UPDATE utrtest SET a = 3 - a FROM (VALUES (1), (2)) s(x) WHERE a = s.x RETURNING *, tableoid::regclass, xmin = pg_current_xact_id()::xid AS xmin_ok", error.UnsupportedStatement, "cannot retrieve a system column in this context", null, "SELECT * FROM utrtest ORDER BY a", "1|foofoo;2|barbar");
    try same(try render(&try replicate("UPDATE utrtest SET a = 3 - a FROM (VALUES (1), (2)) s(x) WHERE a = s.x RETURNING *, tableoid::regclass::text")), "2|foofoo|1|utr2;1|barbar|2|utr1");
    try both("SELECT *, tableoid::regclass::text FROM utrtest ORDER BY a", "1|barbar|utr1;2|foofoo|utr2");
    const deleted = try db.begin();
    try same(try rows(deleted, "DELETE FROM utrtest RETURNING *, tableoid::regclass::text, xmax = pg_current_xact_id()::xid"), "1|barbar|utr1|t;2|foofoo|utr2|t");
    try commit(deleted);
    try run("DROP TABLE utrtest");
}

/// indexing.out 987, insert.out 633 and rangefuncs.out 2177.
fn numbersThroughPartitions() !void {
    try run("CREATE TABLE idxpart1 (drop_1 int, drop_2 int, col_keep int, drop_3 int)");
    try run("ALTER TABLE idxpart1 DROP COLUMN drop_1");
    try run("ALTER TABLE idxpart1 DROP COLUMN drop_2");
    try run("ALTER TABLE idxpart1 DROP COLUMN drop_3");
    try run("CREATE INDEX ON idxpart1 (col_keep)");
    try run("CREATE TABLE idxpart (col_keep int) PARTITION BY RANGE (col_keep)");
    try run("CREATE INDEX ON idxpart (col_keep)");
    try run("ALTER TABLE idxpart ATTACH PARTITION idxpart1 FOR VALUES FROM (0) TO (1000)");
    try both("SELECT attrelid::regclass::text, attname, attnum FROM pg_attribute WHERE attrelid::regclass::text LIKE 'idxpart%' AND attnum > 0 ORDER BY attrelid::regclass, attnum", "idxpart1|........pg.dropped.1........|1;idxpart1|........pg.dropped.2........|2;idxpart1|col_keep|3;idxpart1|........pg.dropped.4........|4;idxpart1_col_keep_idx|col_keep|1;idxpart|col_keep|1;idxpart_col_keep_idx|col_keep|1");
    try run("DROP TABLE idxpart");
    try run("CREATE TABLE mlparted (a int, b int) PARTITION BY RANGE (a, b)");
    try run("CREATE TABLE mlparted1 (b int NOT NULL, a int NOT NULL) PARTITION BY RANGE ((b+0))");
    try run("CREATE TABLE mlparted11 (LIKE mlparted1)");
    try run("ALTER TABLE mlparted11 DROP a");
    try run("ALTER TABLE mlparted11 ADD a int NOT NULL");
    try run("ALTER TABLE mlparted1 ATTACH PARTITION mlparted11 FOR VALUES FROM (2) TO (5)");
    try run("ALTER TABLE mlparted ATTACH PARTITION mlparted1 FOR VALUES FROM (1, 2) TO (1, 10)");
    try run("INSERT INTO mlparted VALUES (1, 2)");
    try both("SELECT tableoid::regclass::text, * FROM mlparted", "mlparted11|1|2");
    try run("DROP TABLE mlparted");

    try run("CREATE TABLE users (userid text, seq int, email text, todrop bool, moredrop int, enabled bool)");
    try run("INSERT INTO users VALUES ('id', 1, 'email', true, 11, true), ('id2', 2, 'email2', true, 12, true)");
    try run("ALTER TABLE users DROP COLUMN todrop");
    try run("CREATE FUNCTION get_users() RETURNS SETOF users LANGUAGE sql STABLE AS 'SELECT * FROM users ORDER BY userid'");
    try both("SELECT get_users()", "(id,1,email,11,t);(id2,2,email2,12,t)");
    try run("CREATE VIEW usersview AS SELECT * FROM ROWS FROM (get_users(), generate_series(10, 11)) WITH ORDINALITY");
    try run("ALTER TABLE users ADD COLUMN junk text");
    try both("SELECT * FROM usersview", "id|1|email|11|t|10|1;id2|2|email2|12|t|11|2");
    try rejects("ALTER TABLE users DROP COLUMN moredrop", error.DependentObjects, "SELECT count(*) FROM usersview", "2");
    try run("DROP VIEW usersview");
    try run("DROP FUNCTION get_users()");
    try run("DROP TABLE users");
}

/// alter_table.out: a view reading a table's row type keeps its columns.
fn rowTypeViews() !void {
    try run("CREATE TABLE f (a int, b int)");
    try run("INSERT INTO f VALUES (1, 2)");
    try run("CREATE FUNCTION fall() RETURNS SETOF f LANGUAGE sql AS 'SELECT * FROM f'");
    try run("CREATE VIEW fv AS SELECT * FROM fall()");
    try run("ALTER TABLE f ADD COLUMN c int DEFAULT 3");
    try both("SELECT * FROM fv", "1|2");
    try both("SELECT * FROM fall()", "1|2|3");
    try run("DROP VIEW fv");
    try run("DROP FUNCTION fall()");
    try run("DROP TABLE f");
}

/// alter_table.out 109 and 515.
fn statisticsAndArrayNames() !void {
    try run("CREATE TABLE attmp (a int, d float8, b name)");
    try run("CREATE INDEX attmp_idx ON attmp (a, (d + a), b)");
    try rejectsSaying("ALTER INDEX attmp_idx ALTER COLUMN 1 SET STATISTICS 1000", error.UnsupportedStatement, "cannot alter statistics on non-expression column \"a\" of index \"attmp_idx\"", "Alter statistics on table column instead.", "SELECT 1", "1");
    try run("ALTER INDEX attmp_idx ALTER COLUMN 2 SET STATISTICS 1000");
    try both("SELECT attnum, attstattarget FROM pg_attribute WHERE attrelid = 'attmp_idx'::regclass ORDER BY attnum", "1|NULL;2|1000;3|NULL");
    // name_ops stores cstring.
    try both("SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'attmp_idx'::regclass AND attnum = 3", "cstring");
    try run("ALTER INDEX attmp_idx ALTER COLUMN 2 SET STATISTICS -1");
    try both("SELECT attstattarget FROM pg_attribute WHERE attrelid = 'attmp_idx'::regclass AND attnum = 2", "NULL");
    try run("DROP TABLE attmp");
    try run("CREATE TABLE attmp_array (id int)");
    try run("CREATE TABLE attmp_array2 (id int)");
    try both("SELECT typname FROM pg_type WHERE oid = (SELECT typarray FROM pg_type WHERE typname = 'attmp_array2')", "_attmp_array2");
    try run("ALTER TABLE attmp_array2 RENAME TO _attmp_array");
    try both("SELECT t.typname, a.typname FROM pg_type t JOIN pg_type a ON a.oid = t.typarray WHERE t.typname IN ('attmp_array', '_attmp_array') ORDER BY t.oid", "attmp_array|__attmp_array;_attmp_array|__attmp_array_1");
    try run("DROP TABLE attmp_array, _attmp_array");
    try run("CREATE TABLE attmp (id int)");
    try run("CREATE TABLE _attmp (id int)");
    try both("SELECT t.typname, a.typname FROM pg_type t JOIN pg_type a ON a.oid = t.typarray WHERE t.typname IN ('attmp', '_attmp') ORDER BY t.oid", "attmp|__attmp;_attmp|__attmp_1");
    try run("DROP TABLE attmp, _attmp");
}

/// alter_table.out 2603.
fn rebuiltKeys() !void {
    try run("CREATE TABLE atp (id int, name varchar(64), UNIQUE (id, name)) PARTITION BY HASH (id)");
    try run("CREATE TABLE atp_0 PARTITION OF atp FOR VALUES WITH (MODULUS 2, REMAINDER 0)");
    try run("CREATE TABLE atp_1 PARTITION OF atp FOR VALUES WITH (MODULUS 2, REMAINDER 1)");
    try run("INSERT INTO atp VALUES (1, 'foo'), (3, 'bar')");
    try run("COMMENT ON CONSTRAINT atp_id_name_key ON atp IS 'parent constraint'");
    try run("COMMENT ON CONSTRAINT atp_0_id_name_key ON atp_0 IS 'child 0 constraint'");
    try run("COMMENT ON INDEX atp_id_name_key IS 'parent index'");
    try run("COMMENT ON INDEX atp_0_id_name_key IS 'child 0 index'");
    try run("CREATE TABLE old_oids AS SELECT relname::text AS name, oid::int AS oldoid FROM pg_class WHERE relname LIKE 'atp%'");
    try run("ALTER TABLE atp ALTER COLUMN name TYPE varchar(127)");
    try both("SELECT c.relname, c.oid::int = o.oldoid, obj_description(c.oid, 'pg_class') FROM pg_class c JOIN old_oids o ON o.name = c.relname::text ORDER BY c.relname", "atp|t|NULL;atp_0|t|NULL;atp_0_id_name_key|f|NULL;atp_1|t|NULL;atp_1_id_name_key|f|NULL;atp_id_name_key|f|parent index");
    try both("SELECT conname, obj_description(oid, 'pg_constraint') FROM pg_constraint WHERE conname LIKE 'atp%' ORDER BY conname", "atp_0_id_name_key|NULL;atp_1_id_name_key|NULL;atp_id_name_key|parent constraint");
    // The keys are still one hierarchy, and still enforced.
    try both("SELECT inhrelid::regclass::text, inhparent::regclass::text FROM pg_inherits WHERE inhparent = 'atp_id_name_key'::regclass ORDER BY 1", "atp_0_id_name_key|atp_id_name_key;atp_1_id_name_key|atp_id_name_key");
    try rejects("INSERT INTO atp VALUES (1, 'foo')", error.PrimaryKeyViolation, "SELECT count(*) FROM atp", "2");
    try run("DROP TABLE atp, old_oids");

    // A plain index: new OID, its comment stays, its statistics target
    // does not (the index is created again without it);
    // an index over other columns is left alone.
    try run("CREATE TABLE p (a int, b int)");
    try run("CREATE INDEX pa ON p ((a + 1))");
    try run("CREATE INDEX pb ON p (b)");
    try run("COMMENT ON INDEX pa IS 'on a'");
    try run("COMMENT ON INDEX pb IS 'on b'");
    try run("ALTER INDEX pa ALTER COLUMN 1 SET STATISTICS 500");
    try run("CREATE TABLE old_oids AS SELECT relname::text AS name, oid::int AS oldoid FROM pg_class WHERE relname IN ('pa', 'pb')");
    try run("ALTER TABLE p ALTER COLUMN a TYPE bigint");
    try both("SELECT c.relname, c.oid::int = o.oldoid, obj_description(c.oid, 'pg_class') FROM pg_class c JOIN old_oids o ON o.name = c.relname::text ORDER BY 1", "pa|f|on a;pb|t|on b");
    try both("SELECT attstattarget FROM pg_attribute WHERE attrelid = 'pa'::regclass", "NULL");
    try run("DROP TABLE p, old_oids");
}

/// alter_table.out 2656 and 2732-2822.
fn storageAndChecks() !void {
    try run("CREATE TABLE ts (a text, c text STORAGE plain)");
    const toasted = "SELECT reltoastrelid <> 0 FROM pg_class WHERE oid = 'ts'::regclass";
    try both(toasted, "t");
    try run("ALTER TABLE ts ALTER a SET STORAGE plain");
    try run("ALTER TABLE ts ADD b int DEFAULT random()::int");
    try both("SELECT attname, attstorage FROM pg_attribute WHERE attrelid = 'ts'::regclass AND attnum > 0 ORDER BY attnum", "a|p;c|p;b|p");
    try both(toasted, "f");
    try run("ALTER TABLE ts ALTER a SET STORAGE default");
    try both(toasted, "t");
    try run("DROP TABLE ts");

    // A rewrite's log record carries the table's settings.
    try run("CREATE UNLOGGED TABLE ts (a int, b text STORAGE external) WITH (fillfactor = 70)");
    try run("INSERT INTO ts VALUES (1, 'x')");
    try run("ALTER TABLE ts ALTER a TYPE text USING a::text || 'y'");
    try both("SELECT c.relpersistence, c.reloptions, a.attstorage, t.a FROM pg_class c, pg_attribute a, ts t WHERE c.oid = 'ts'::regclass AND a.attrelid = c.oid AND a.attname = 'b'", "u|{fillfactor=70}|e|1y");
    try run("DROP TABLE ts");

    try run("CREATE TABLE ic (a float CHECK (a > 10.2), b float)");
    try run("CREATE TABLE icc () INHERITS (ic)");
    const checks = "SELECT conrelid::regclass::text, conname, pg_get_constraintdef(oid, true), coninhcount, conislocal, connoinherit FROM pg_constraint WHERE contype = 'c' AND conrelid <> 0 ORDER BY 1, 2";
    try both(checks, "ic|ic_a_check|CHECK (a > 10.2::double precision)|0|t|f;icc|ic_a_check|CHECK (a > 10.2::double precision)|1|f|f");
    try run("ALTER TABLE ic ALTER COLUMN a TYPE numeric");
    try both(checks, "ic|ic_a_check|CHECK (a::double precision > 10.2::double precision)|0|t|f;icc|ic_a_check|CHECK (a::double precision > 10.2::double precision)|1|f|f");
    try run("ALTER TABLE ic ADD CONSTRAINT bnoinherit CHECK (b > 100) NO INHERIT");
    try run("ALTER TABLE icc ADD CONSTRAINT blocal CHECK (b < 1000)");
    try run("ALTER TABLE icc ADD CONSTRAINT bmerged CHECK (b > 1)");
    try run("ALTER TABLE ic ADD CONSTRAINT bmerged CHECK (b > 1)");
    try run("ALTER TABLE ic ALTER COLUMN b TYPE numeric");
    try same(db.notice_record.text(.message), "merging constraint \"bmerged\" with inherited definition");
    try both(checks, "ic|bmerged|CHECK (b::double precision > 1::double precision)|0|t|f;ic|bnoinherit|CHECK (b::double precision > 100::double precision) NO INHERIT|0|t|t;ic|ic_a_check|CHECK (a::double precision > 10.2::double precision)|0|t|f;icc|blocal|CHECK (b::double precision < 1000::double precision)|0|t|f;icc|bmerged|CHECK (b::double precision > 1::double precision)|1|t|f;icc|ic_a_check|CHECK (a::double precision > 10.2::double precision)|1|f|f");
    // The rebuilt checks still hold rows to them.
    try run("INSERT INTO icc VALUES (11, 5)");
    try rejects("INSERT INTO icc VALUES (10, 5)", error.CheckViolation, "SELECT count(*) FROM ic", "1");
    try run("DROP TABLE icc");
    try run("DROP TABLE ic");
}

pub fn main() !void {
    try droppedNumbers();
    try columnPrivileges();
    try routedSystemColumns();
    try numbersThroughPartitions();
    try rowTypeViews();
    try statisticsAndArrayNames();
    try rebuiltKeys();
    try storageAndChecks();
    std.debug.print("contract-sql-column-numbers: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
