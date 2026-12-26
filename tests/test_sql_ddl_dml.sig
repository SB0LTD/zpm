//! DDL / DML contracts (conformance lane B11, wave 4, ddl-dml): TRUNCATE
//! ONLY, UPDATE / DELETE through inheritance parents and partitioned tables
//! (row movement), INHERITS column merging, ATTACH / DETACH PARTITION,
//! PRIMARY KEY / UNIQUE / ON CONFLICT on partitioned tables and foreign
//! keys checked as their statement ends. Each section checks values
//! (PostgreSQL 18 text output), exact errors (SQLSTATE through the error
//! name), atomicity after a failure, concurrency where a lock decides, and
//! replay: every committed record is applied to a replica that must answer
//! every probe exactly like the primary. Expectations were checked against
//! native PostgreSQL 18.7 (row order only where PostgreSQL defines it).
//! The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

// work_rows 64: pg_constraint has PostgreSQL 18's columns since the catalog
// lane (wave 6), and an unprojected scan of it outgrew 32 work rows x 2 x 8
// cells.
const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 32, .work_rows = 448, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 8, .expr_nodes = 1024 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("ddl-dml contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.DdlDmlContractFailed;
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
        try replica.applyChangeRecord(record[0..used], &scratch);
        records_applied += 1;
    }
    return result;
}

fn run(source: []const u8) !void {
    _ = try replicate(source);
}

/// The statement's command count and rendered RETURNING rows.
fn affects(source: []const u8, count: usize, returned: []const u8) !void {
    const result = try replicate(source);
    if (result.affected_rows != count) std.debug.print("{s}: affected {d}, wanted {d}\n", .{ source, result.affected_rows, count });
    try check(result.affected_rows == count);
    try same(try render(&result), returned);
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
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

fn parks(slot: u16, source: []const u8) !void {
    try statementFails(slot, source, error.WouldBlock);
    try check(db.parked(slot));
}

fn resumed(slot: u16, source: []const u8) !DB.Result {
    var result: DB.Result = .{};
    try db.statement(slot, source, &result, .{ .@"resume" = true });
    return result;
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
    try check(db.tableCount() == replica.tableCount());
    try check(db.oid_counter == replica.oid_counter);
}

fn reset() void {
    db = .{};
    replica = .{};
}

// ---- TRUNCATE ONLY -----------------------------------------------------------

fn truncateOnly() !void {
    reset();
    try run("CREATE TABLE tp (id INT, v TEXT)");
    try run("CREATE TABLE tc (extra INT) INHERITS (tp)");
    try run("CREATE TABLE tg () INHERITS (tc)");
    const fill = "INSERT INTO tp VALUES (1, 'p')";
    try run(fill);
    try run("INSERT INTO tc VALUES (2, 'c', 20)");
    try run("INSERT INTO tg VALUES (3, 'g', 30)");
    const all = "SELECT id FROM tp ORDER BY id";
    // ONLY keeps the children; a listed child keeps its own children.
    try run("TRUNCATE ONLY tp");
    try expect(all, "2;3");
    try run(fill);
    try run("TRUNCATE ONLY tc");
    try expect(all, "1;3");
    try sameState(&.{all});
    // A child named with ONLY is still reached through a parent without it.
    try run("INSERT INTO tc VALUES (2, 'c', 20)");
    try run("TRUNCATE TABLE ONLY tc, tp");
    try expect(all, "");
    try run(fill);
    try run("INSERT INTO tg VALUES (3, 'g', 30)");
    // `name *` is the whole family, as without ONLY.
    try run("TRUNCATE ONLY tp, tc *");
    try expect(all, "");
    // A partitioned table holds no rows: ONLY is 42809.
    try run("CREATE TABLE pt (k INT) PARTITION BY LIST (k)");
    try run("CREATE TABLE pt1 PARTITION OF pt FOR VALUES IN (1)");
    try run("INSERT INTO pt VALUES (1)");
    try rejects("TRUNCATE ONLY pt", error.WrongObjectType, "SELECT k FROM pt", "1");
    try run("TRUNCATE ONLY pt1");
    try expect("SELECT COUNT(*) FROM pt", "0");
    try sameState(&.{ all, "SELECT k FROM pt" });
}

// ---- UPDATE / DELETE through an inheritance parent ---------------------------

const family_probes = [_][]const u8{
    "SELECT id, v FROM fa ORDER BY id",
    "SELECT id, v FROM ONLY fa ORDER BY id",
    "SELECT id, v, w FROM fb ORDER BY id",
};

fn familyWrites() !void {
    reset();
    try run("CREATE TABLE fa (id INT PRIMARY KEY, v INT CHECK (v < 100))");
    try run("CREATE TABLE fb (w INT) INHERITS (fa)");
    try run("CREATE TABLE fc () INHERITS (fb)");
    try run("INSERT INTO fa VALUES (1, 10), (2, 20)");
    try run("INSERT INTO fb VALUES (3, 30, 1), (4, 40, 2)");
    try run("INSERT INTO fc VALUES (5, 50, 3)");
    // Every member's rows, through grandchildren; ONLY keeps the parent's.
    try affects("UPDATE fa SET v = v + 1 WHERE id % 2 = 1", 3, "");
    try expect(family_probes[0], "1|11;2|20;3|31;4|40;5|51");
    // RETURNING reads the parent's columns of every member's row; the
    // statement's name (or alias) qualifies the columns of each member.
    try affects("UPDATE fa SET v = fa.v * 2 WHERE fa.id = 3 RETURNING *", 1, "3|62");
    try affects("UPDATE fa AS x SET v = x.v - 1 WHERE x.id = 5 RETURNING x.id, x.v", 1, "5|50");
    try affects("UPDATE ONLY fa SET v = 0", 2, "");
    try expect(family_probes[0], "1|0;2|0;3|62;4|40;5|50");
    // UPDATE ... FROM joins each member.
    try affects("UPDATE fa SET v = s.n FROM (VALUES (4, 7), (5, 8)) AS s (id, n) WHERE fa.id = s.id", 2, "");
    try expect(family_probes[0], "1|0;2|0;3|62;4|7;5|8");
    // A function in FROM is named by its function (returning.sql's foo_f).
    try affects("UPDATE fa SET v = fa.v + generate_series.generate_series - 1 FROM generate_series(1, 1) WHERE fa.id = 4 AND generate_series.generate_series = 1", 1, "");
    try expect(family_probes[0], "1|0;2|0;3|62;4|7;5|8");
    // A family in FROM / USING reads every member (its tableoid stays
    // outside *).
    try affects("UPDATE ONLY fa SET v = fa.v FROM fb f WHERE f.id = fa.id + 4 RETURNING fa.id, f.id, f.w", 1, "1|5|3");
    try affects("DELETE FROM ONLY fa USING fb f WHERE f.id = fa.id + 10", 0, "");
    try expect(family_probes[0], "1|0;2|0;3|62;4|7;5|8");
    // A member's own CHECK fails the whole statement (23514), as does an
    // inherited one; nothing changes in any member.
    try run("ALTER TABLE fb ADD CONSTRAINT fb_v CHECK (v <> 99)");
    try rejects("UPDATE fa SET v = 99", error.CheckViolation, family_probes[0], "1|0;2|0;3|62;4|7;5|8");
    try rejects("UPDATE fa SET v = 100 WHERE id = 5", error.CheckViolation, family_probes[0], "1|0;2|0;3|62;4|7;5|8");
    try expect(family_probes[2], "3|62|1;4|7|2;5|8|3");
    try sameState(&family_probes);
    // DELETE through a parent, USING, RETURNING and ONLY.
    try affects("DELETE FROM fa USING (VALUES (4)) AS s (id) WHERE fa.id = s.id", 1, "");
    try affects("DELETE FROM fb WHERE v > 7 RETURNING id", 2, "3;5");
    try affects("DELETE FROM ONLY fb", 0, "");
    try affects("DELETE FROM fa RETURNING id, v", 2, "1|0;2|0");
    try expect("SELECT COUNT(*) FROM fa", "0");
    try sameState(&family_probes);
    // Privileges are the parent's (a child needs its own for direct access).
    try run("INSERT INTO fa VALUES (1, 1)");
    try run("INSERT INTO fc VALUES (2, 2, 2)");
    try run("CREATE ROLE fr");
    try run("GRANT SELECT, UPDATE ON fa TO fr");
    try run("SET ROLE fr");
    try affects("UPDATE fa SET v = 5 WHERE id = 2", 1, "");
    try rejects("UPDATE fc SET v = 6", error.InsufficientPrivilege, "SELECT v FROM fa ORDER BY id", "1;5");
    try rejects("DELETE FROM fa", error.InsufficientPrivilege, "SELECT v FROM fa ORDER BY id", "1;5");
    try run("RESET ROLE");
    // A member's row another transaction is updating: the parent's UPDATE
    // waits for it and then sees the committed row (READ COMMITTED).
    const writer = try db.begin();
    try statement(writer, "UPDATE fc SET v = 30 WHERE id = 2");
    const reader = try db.begin();
    try parks(reader, "UPDATE fa SET v = v * 2");
    try commit(writer);
    const done = try resumed(reader, "UPDATE fa SET v = v * 2");
    try check(done.affected_rows == 2);
    try same(try rows(reader, family_probes[0]), "1|2;2|60");
    try commit(reader);
    try expect(family_probes[0], "1|2;2|60");
    // A failed member statement inside a transaction leaves earlier ones.
    const tx = try db.begin();
    try statement(tx, "UPDATE fa SET v = 1");
    try statementFails(tx, "UPDATE fa SET v = 100", error.CheckViolation);
    try same(try rows(tx, family_probes[0]), "1|1;2|1");
    try commit(tx);
    try sameState(&family_probes);
}

// ---- UPDATE / DELETE through a partitioned table: row movement ---------------

const movement_probes = [_][]const u8{
    "SELECT id, k, v FROM r ORDER BY id",
    "SELECT id FROM r1 ORDER BY id",
    "SELECT id FROM r2 ORDER BY id",
    "SELECT id, k FROM rd ORDER BY id",
};

fn rowMovement() !void {
    reset();
    try run("CREATE TABLE r (id INT, k INT, v TEXT) PARTITION BY RANGE (k)");
    try run("CREATE TABLE r1 PARTITION OF r FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE r2 PARTITION OF r FOR VALUES FROM (10) TO (20)");
    try run("CREATE TABLE rd PARTITION OF r DEFAULT");
    try run("ALTER TABLE r2 ADD CONSTRAINT r2_v CHECK (v <> 'no')");
    try run("INSERT INTO r VALUES (1, 5, 'a'), (2, 15, 'b'), (3, 25, 'c')");
    // A new key outside the row's partition moves the row; RETURNING
    // reports it once, with its new values.
    try affects("UPDATE r SET k = 12 WHERE id = 1 RETURNING id, k, v", 1, "1|12|a");
    try expect(movement_probes[1], "");
    try expect(movement_probes[2], "1;2");
    try affects("UPDATE r SET k = k + 10 WHERE k < 20", 2, "");
    try expect(movement_probes[3], "1|22;2|25;3|25");
    try sameState(&movement_probes);
    // The destination's constraints apply, not the source's.
    try affects("UPDATE r SET k = 5, v = 'no' WHERE id = 1", 1, "");
    try expect("SELECT id, k, v FROM r1", "1|5|no");
    try rejects("UPDATE r SET k = 15 WHERE id = 1", error.CheckViolation, movement_probes[0], "1|5|no;2|25|b;3|25|c");
    // A partition's own UPDATE keeps its bound (no movement): 23514.
    try rejects("UPDATE r1 SET k = 15", error.CheckViolation, movement_probes[0], "1|5|no;2|25|b;3|25|c");
    // A NULL key moves to the DEFAULT partition.
    try affects("UPDATE r SET k = NULL WHERE id = 2 RETURNING id, k", 1, "2|NULL");
    try expect(movement_probes[3], "2|NULL;3|25");
    try affects("UPDATE r SET v = 'z' WHERE id IN (1, 3)", 2, "");
    try expect(movement_probes[0], "1|5|z;2|NULL|b;3|25|z");
    try affects("DELETE FROM r WHERE k IS NULL OR k < 10 RETURNING id", 2, "1;2");
    try affects("UPDATE r SET k = 2, v = 'm' WHERE id = 3", 1, "");
    try expect("SELECT id, k, v FROM r1 ORDER BY id", "3|2|m");
    try sameState(&movement_probes);
    // Rows trade partitions in one statement: each moves once.
    try run("CREATE TABLE q (id INT, k INT) PARTITION BY LIST (k)");
    try run("CREATE TABLE q1 PARTITION OF q FOR VALUES IN (1)");
    try run("CREATE TABLE q2 PARTITION OF q FOR VALUES IN (2)");
    try run("INSERT INTO q VALUES (1, 1), (2, 2)");
    try affects("UPDATE q SET k = 3 - k", 2, "");
    try expect("SELECT id, k FROM q1", "2|1");
    try expect("SELECT id, k FROM q2", "1|2");
    // No partition for the new key: 23514 and nothing moved.
    try rejects("UPDATE q SET k = 3", error.CheckViolation, "SELECT id, k FROM q ORDER BY id", "1|2;2|1");
    try rejects("UPDATE q2 SET k = 1", error.CheckViolation, "SELECT id, k FROM q ORDER BY id", "1|2;2|1");
    try sameState(&.{ "SELECT id, k FROM q1", "SELECT id, k FROM q2" });
    // A moving row waits for another writer of it; the moved row is the
    // committed version, rerouted.
    const writer = try db.begin();
    try statement(writer, "UPDATE q1 SET id = 20");
    const mover = try db.begin();
    try parks(mover, "UPDATE q SET k = 2 WHERE k = 1");
    try commit(writer);
    const moved = try resumed(mover, "UPDATE q SET k = 2 WHERE k = 1");
    try check(moved.affected_rows == 1);
    try commit(mover);
    try expect("SELECT id, k FROM q2 ORDER BY id", "1|2;20|2");
    try expect("SELECT COUNT(*) FROM q1", "0");
    try sameState(&.{ "SELECT id, k FROM q1", "SELECT id, k FROM q2" });
}

// ---- INHERITS merges same-named columns --------------------------------------

fn inheritsMerge() !void {
    reset();
    try run("CREATE TABLE m (id INT NOT NULL, v TEXT DEFAULT 'pv', w INT CHECK (w > 0))");
    // A local column named like a parent column merges into the parent's
    // position: NOT NULL from either, the local DEFAULT wins.
    try run("CREATE TABLE mc (z INT, v TEXT DEFAULT 'cv', id INT) INHERITS (m)");
    const columns = "SELECT column_name, is_nullable, column_default FROM information_schema.columns WHERE table_name = 'mc' ORDER BY ordinal_position";
    try expect(columns, "id|NO|NULL;v|YES|'cv'::text;w|YES|NULL;z|YES|NULL");
    try run("INSERT INTO mc (id) VALUES (1)");
    try expect("SELECT * FROM mc", "1|cv|NULL|NULL");
    try expect("SELECT id, v FROM m", "1|cv");
    try rejects("INSERT INTO mc (id, w) VALUES (2, 0)", error.CheckViolation, "SELECT COUNT(*) FROM mc", "1");
    try run("CREATE TABLE mc4 (w INT NOT NULL CHECK (w < 10)) INHERITS (m)");
    // PostgreSQL 18 NOT NULL constraints (ddl-alter): an inherited one keeps
    // the parent's name.
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'mc4'::regclass ORDER BY 1", "m_id_not_null;m_w_check;mc4_w_check;mc4_w_not_null");
    try rejects("INSERT INTO mc4 (id, w) VALUES (1, NULL)", error.NotNullViolation, "SELECT COUNT(*) FROM mc4", "0");
    try rejects("INSERT INTO mc4 (id, w) VALUES (1, 10)", error.CheckViolation, "SELECT COUNT(*) FROM mc4", "0");
    // An empty element list inherits every column.
    try run("CREATE TABLE me () INHERITS (m)");
    try expect("SELECT column_name FROM information_schema.columns WHERE table_name = 'me' ORDER BY ordinal_position", "id;v;w");
    const names = "SELECT relname FROM pg_class WHERE relname LIKE 'm%' AND relkind = 'r' ORDER BY relname";
    // Type (and typmod) conflicts are 42804.
    try rejects("CREATE TABLE bad (id BIGINT) INHERITS (m)", error.TypeMismatch, names, "m;mc;mc4;me");
    try rejects("CREATE TABLE bad (v VARCHAR(3)) INHERITS (m)", error.TypeMismatch, names, "m;mc;mc4;me");
    // MergeChildAttribute: a local identity column merges into the inherited
    // one with its own sequence (PostgreSQL accepts it).
    try run("CREATE TABLE bad (id INT GENERATED ALWAYS AS IDENTITY) INHERITS (m)");
    try expect("SELECT attidentity FROM pg_attribute WHERE attrelid = 'bad'::regclass AND attname = 'id'", "a");
    try run("DROP TABLE bad");
    // Neither a partitioned table nor a partition can be a parent (42809).
    try run("CREATE TABLE pa (a INT) PARTITION BY LIST (a)");
    try run("CREATE TABLE pa1 PARTITION OF pa FOR VALUES IN (1)");
    try rejects("CREATE TABLE bad () INHERITS (pa)", error.WrongObjectType, names, "m;mc;mc4;me");
    try rejects("CREATE TABLE bad () INHERITS (pa1)", error.WrongObjectType, names, "m;mc;mc4;me");
    try run("CREATE TABLE bad ()");
    try run("DROP TABLE bad");
    try sameState(&.{ columns, "SELECT * FROM m ORDER BY id", names });
}

// ---- multiple inheritance, tableoid, INHERIT / NO INHERIT ---------------------

fn multipleInheritance() !void {
    reset();
    try run("CREATE TABLE a (aa TEXT)");
    try run("CREATE TABLE b (bb TEXT) INHERITS (a)");
    try run("CREATE TABLE c (cc TEXT) INHERITS (a)");
    // Diamond: aa merges from three parents (PostgreSQL MergeAttributes).
    try run("CREATE TABLE d (dd TEXT) INHERITS (b, c, a)");
    try expect("SELECT column_name FROM information_schema.columns WHERE table_name = 'd' ORDER BY ordinal_position", "aa;bb;cc;dd");
    const parents = "SELECT inhrelid::regclass::text, inhparent::regclass::text, inhseqno FROM pg_inherits ORDER BY 1, 3";
    try expect(parents, "b|a|1;c|a|1;d|b|1;d|c|2;d|a|3");
    const attributes = "SELECT attname, attislocal, attinhcount FROM pg_attribute WHERE attrelid = 'd'::regclass AND attnum > 0 ORDER BY attnum";
    try expect(attributes, "aa|f|3;bb|f|1;cc|f|1;dd|t|0");
    try run("INSERT INTO a VALUES ('a1')");
    try run("INSERT INTO b (aa) VALUES ('b1')");
    try run("INSERT INTO c (aa) VALUES ('c1')");
    try run("INSERT INTO d (aa, dd) VALUES ('d1', 'x')");
    // A parent reads every descendant once; tableoid names the member.
    try expect("SELECT relname, a.aa FROM a, pg_class WHERE a.tableoid = pg_class.oid ORDER BY 2", "a|a1;b|b1;c|c1;d|d1");
    try expect("SELECT tableoid::regclass::text, aa FROM b ORDER BY 2", "b|b1;d|d1");
    try expect("SELECT tableoid::regclass::text, * FROM ONLY a", "a|a1");
    try expect("SELECT * FROM c ORDER BY 1", "c1|NULL;d1|NULL");
    try affects("UPDATE a SET aa = aa || 'u' WHERE aa <> 'a1'", 3, "");
    try affects("DELETE FROM b WHERE aa = 'd1u'", 1, "");
    try expect("SELECT tableoid::regclass::text, aa FROM a ORDER BY 2", "a|a1;b|b1u;c|c1u");
    // NO INHERIT: what only that parent gave becomes local. (PostgreSQL
    // keeps the remaining inhseqno values; the probe leaves them out.)
    const links = "SELECT inhrelid::regclass::text, inhparent::regclass::text FROM pg_inherits ORDER BY 1, 2";
    try run("ALTER TABLE d NO INHERIT b");
    try expect(links, "b|a;c|a;d|a;d|c");
    try expect(attributes, "aa|f|2;bb|t|0;cc|f|1;dd|t|0");
    try rejects("ALTER TABLE d NO INHERIT b", error.TableNotFound, links, "b|a;c|a;d|a;d|c");
    try run("ALTER TABLE d INHERIT b");
    try expect(links, "b|a;c|a;d|a;d|b;d|c");
    // The remaining parents keep their inhseqno; a new one comes last.
    try expect(parents, "b|a|1;c|a|1;d|c|2;d|a|3;d|b|4");
    try rejects("ALTER TABLE a INHERIT d", error.TableExists, links, "b|a;c|a;d|a;d|b;d|c");
    try rejects("ALTER TABLE d INHERIT c", error.TableExists, links, "b|a;c|a;d|a;d|b;d|c");
    try rejects("CREATE TABLE e () INHERITS (a, a)", error.TableExists, links, "b|a;c|a;d|a;d|b;d|c");
    // ADD / RENAME / DROP COLUMN recurse; a diamond child changes once.
    try run("ALTER TABLE a ADD COLUMN extra INT");
    try expect(attributes, "aa|f|3;bb|t|1;cc|f|1;dd|t|0;extra|f|3");
    try run("ALTER TABLE a RENAME extra TO more");
    try expect("SELECT tableoid::regclass::text, more FROM a ORDER BY 1", "a|NULL;b|NULL;c|NULL");
    try rejects("ALTER TABLE b DROP COLUMN more", error.InvalidTableDefinition, attributes, "aa|f|3;bb|t|1;cc|f|1;dd|t|0;more|f|3");
    try rejects("ALTER TABLE d RENAME aa TO a2", error.InvalidTableDefinition, attributes, "aa|f|3;bb|t|1;cc|f|1;dd|t|0;more|f|3");
    try run("ALTER TABLE a DROP COLUMN more");
    try expect(attributes, "aa|f|3;bb|t|1;cc|f|1;dd|t|0;........pg.dropped.5........|f|1");
    // Children need CASCADE (2BP01).
    try rejects("DROP TABLE a", error.DependentObjects, links, "b|a;c|a;d|a;d|b;d|c");
    try sameState(&.{ links, attributes, "SELECT tableoid::regclass::text, aa FROM a ORDER BY 2" });
    try run("DROP TABLE a CASCADE");
    try expect(parents, "");
    // Inherited defaults must agree unless the child sets its own (42611).
    try run("CREATE TABLE p1 (x INT DEFAULT 1)");
    try run("CREATE TABLE p2 (x INT DEFAULT 2, y INT)");
    const tables = "SELECT relname FROM pg_class WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace ORDER BY 1";
    try rejects("CREATE TABLE j () INHERITS (p1, p2)", error.InvalidColumnDefinition, tables, "p1;p2");
    try run("CREATE TABLE j (x INT DEFAULT 3) INHERITS (p1, p2)");
    try run("INSERT INTO j (y) VALUES (9)");
    try expect("SELECT x, y FROM p2", "3|9");
    try run("CREATE TABLE p3 (x BIGINT)");
    try rejects("CREATE TABLE k () INHERITS (p1, p3)", error.TypeMismatch, tables, "j;p1;p2;p3");
    // CHECK ... NO INHERIT stays on the parent; inherited CHECKs merge.
    try run("CREATE TABLE q (f INT, CONSTRAINT q_pos CHECK (f > 0) NO INHERIT, CONSTRAINT q_small CHECK (f < 100))");
    try run("CREATE TABLE qc (CONSTRAINT q_small CHECK (f < 100)) INHERITS (q)");
    const checks = "SELECT conrelid::regclass::text, conname, conislocal, coninhcount, connoinherit FROM pg_constraint WHERE contype = 'c' AND conrelid IN ('q'::regclass, 'qc'::regclass) ORDER BY 1, 2";
    try expect(checks, "q|q_pos|t|0|t;q|q_small|t|0|f;qc|q_small|t|1|f");
    try run("INSERT INTO qc VALUES (-1)");
    try rejects("INSERT INTO qc VALUES (100)", error.CheckViolation, "SELECT f FROM q", "-1");
    try rejects("ALTER TABLE qc DROP CONSTRAINT q_small", error.InvalidTableDefinition, checks, "q|q_pos|t|0|t;q|q_small|t|0|f;qc|q_small|t|1|f");
    try sameState(&.{ checks, tables, "SELECT x, y FROM p2" });
    // A CHECK added to a parent reaches the children under the parent's
    // name (unnamed too); a child's own copy merges and stays local.
    try run("CREATE TABLE ac (aa TEXT)");
    try run("CREATE TABLE bc (bb TEXT) INHERITS (ac)");
    try run("ALTER TABLE ac ADD CHECK (aa IS NOT NULL)");
    const family_checks = "SELECT conrelid::regclass::text, conname, conislocal, coninhcount FROM pg_constraint WHERE contype = 'c' AND conrelid IN ('ac'::regclass, 'bc'::regclass) ORDER BY 1, 2";
    try expect(family_checks, "ac|ac_aa_check|t|0;bc|ac_aa_check|f|1");
    try rejects("INSERT INTO bc (bb) VALUES ('x')", error.CheckViolation, family_checks, "ac|ac_aa_check|t|0;bc|ac_aa_check|f|1");
    try rejects("ALTER TABLE bc DROP CONSTRAINT ac_aa_check", error.InvalidTableDefinition, family_checks, "ac|ac_aa_check|t|0;bc|ac_aa_check|f|1");
    try run("ALTER TABLE ac DROP CONSTRAINT ac_aa_check");
    try expect(family_checks, "");
    try run("ALTER TABLE bc ADD CONSTRAINT both_ck CHECK (aa <> 'y')");
    try run("ALTER TABLE ac ADD CONSTRAINT both_ck CHECK (aa <> 'y')");
    try run("ALTER TABLE ac ADD CONSTRAINT later_ck CHECK (aa <> 'z')");
    try run("ALTER TABLE bc ADD CONSTRAINT later_ck CHECK (aa <> 'z')");
    try expect(family_checks, "ac|both_ck|t|0;ac|later_ck|t|0;bc|both_ck|t|1;bc|later_ck|t|1");
    try run("ALTER TABLE ac ADD COLUMN a1 INT CHECK (a1 > 0)");
    try expect(family_checks, "ac|ac_a1_check|t|0;ac|both_ck|t|0;ac|later_ck|t|0;bc|ac_a1_check|f|1;bc|both_ck|t|1;bc|later_ck|t|1");
    // Parent and child dropped together need no CASCADE.
    try run("DROP TABLE ac, bc");
}

/// NOT NULL constraints as inheritable objects (PostgreSQL 18): names,
/// A partition's own NOT NULL declaration is local and named after the
/// partition; CHECK constraints merged with its parent's never are
/// (AddRelationNotNullConstraints, MergeWithExistingConstraint;
/// create_table.out, round 15 ddl).
fn partitionConstraintLocality() !void {
    reset();
    const info = "SELECT conname, conislocal, coninhcount FROM pg_constraint WHERE conrelid = 'lp_b'::regclass ORDER BY coninhcount DESC, conname";
    try run("CREATE TABLE lp (a text, b int NOT NULL DEFAULT 0, CONSTRAINT check_a CHECK (length(a) > 0)) PARTITION BY LIST (a)");
    try run("CREATE TABLE lp_a PARTITION OF lp FOR VALUES IN ('a')");
    try run("CREATE TABLE lp_b PARTITION OF lp (b NOT NULL DEFAULT 1, CONSTRAINT check_a CHECK (length(a) > 0), CONSTRAINT check_b CHECK (b >= 0)) FOR VALUES IN ('b')");
    try expect(info, "check_a|f|1;lp_b_b_not_null|t|1;check_b|t|0");
    try expect("SELECT conname, conislocal, coninhcount FROM pg_constraint WHERE conrelid = 'lp_a'::regclass AND contype = 'n'", "lp_b_not_null|f|1");
    try run("ALTER TABLE lp ADD CONSTRAINT check_b CHECK (b >= 0)");
    try expect(info, "check_a|f|1;check_b|f|1;lp_b_b_not_null|t|1");
    try run("ALTER TABLE lp DROP CONSTRAINT check_a, DROP CONSTRAINT check_b");
    try expect(info, "lp_b_b_not_null|t|1");
    try sameState(&.{info});
}

/// conislocal / coninhcount / connoinherit, NO INHERIT, merging, SET / DROP
/// NOT NULL recursion, ADD NOT NULL and ALTER CONSTRAINT [NO] INHERIT.
fn notNullInheritance() !void {
    reset();
    const nn = "SELECT conrelid::regclass::text, conname, coninhcount, conislocal, connoinherit FROM pg_constraint WHERE contype = 'n' ORDER BY 1, 2";
    try run("CREATE TABLE pp1 (f1 INT)");
    try run("CREATE TABLE cc1 (f2 TEXT) INHERITS (pp1)");
    try run("CREATE TABLE cc2 (f4 INT) INHERITS (pp1, cc1)");
    try run("ALTER TABLE pp1 ALTER f1 SET NOT NULL");
    try expect(nn, "cc1|pp1_f1_not_null|1|f|f;cc2|pp1_f1_not_null|2|f|f;pp1|pp1_f1_not_null|0|t|f");
    try run("ALTER TABLE cc1 ADD COLUMN a2 INT CONSTRAINT nn NOT NULL");
    try expect(nn, "cc1|nn|0|t|f;cc1|pp1_f1_not_null|1|f|f;cc2|nn|1|f|f;cc2|pp1_f1_not_null|2|f|f;pp1|pp1_f1_not_null|0|t|f");
    // Inherited constraints stay (42P16); NO INHERIT cannot change (55000).
    try rejects("ALTER TABLE cc2 ADD NOT NULL a2 NO INHERIT", error.ObjectNotInPrerequisiteState, "SELECT count(*) FROM pg_constraint WHERE contype = 'n'", "5");
    try rejects("ALTER TABLE cc2 ALTER COLUMN a2 DROP NOT NULL", error.InvalidTableDefinition, "SELECT count(*) FROM pg_constraint WHERE contype = 'n'", "5");
    try rejects("CREATE TABLE cc3 (a2 INT NOT NULL NO INHERIT) INHERITS (cc1)", error.TypeMismatch, "SELECT count(*) FROM pg_constraint WHERE contype = 'n'", "5");
    // Dropping the parent's drops the inherited-only copies.
    try run("ALTER TABLE cc1 ALTER COLUMN a2 DROP NOT NULL");
    try run("ALTER TABLE pp1 ALTER COLUMN f1 DROP NOT NULL");
    try expect(nn, "");
    try sameState(&.{nn});
    try run("DROP TABLE pp1 CASCADE");
    // Same names in two parents; a local constraint merges.
    try run("CREATE TABLE ip1 (a INT CONSTRAINT nn NOT NULL)");
    try run("CREATE TABLE ip2 (b INT CONSTRAINT nn NOT NULL)");
    try run("CREATE TABLE ic1 () INHERITS (ip1, ip2)");
    try run("CREATE TABLE ic2 (CONSTRAINT foo NOT NULL a) INHERITS (ip1, ip2)");
    try expect(nn, "ic1|ic1_b_not_null|1|f|f;ic1|nn|1|f|f;ic2|foo|1|t|f;ic2|nn|1|f|f;ip1|nn|0|t|f;ip2|nn|0|t|f");
    try run("ALTER TABLE ic2 NO INHERIT ip2");
    try expect(nn, "ic1|ic1_b_not_null|1|f|f;ic1|nn|1|f|f;ic2|foo|1|t|f;ic2|nn|0|t|f;ip1|nn|0|t|f;ip2|nn|0|t|f");
    try run("DROP TABLE ip1, ip2, ic1, ic2");
    // NOT NULL NO INHERIT stays with the parent; conflicting flags (42601).
    try run("CREATE TABLE np (a INT)");
    try run("CREATE TABLE nc () INHERITS (np)");
    try run("ALTER TABLE np ADD NOT NULL a NO INHERIT");
    try run("CREATE TABLE nc2 () INHERITS (np)");
    try expect(nn, "np|np_a_not_null|0|t|t");
    try rejects("ALTER TABLE np ADD CONSTRAINT nna NOT NULL a", error.ObjectNotInPrerequisiteState, nn, "np|np_a_not_null|0|t|t");
    try rejects("ALTER TABLE np ALTER a SET NOT NULL", error.ObjectNotInPrerequisiteState, nn, "np|np_a_not_null|0|t|t");
    try rejects("CREATE TABLE n1 (a INT PRIMARY KEY, NOT NULL a NO INHERIT)", error.Syntax, nn, "np|np_a_not_null|0|t|t");
    try rejects("CREATE TABLE n3 (a INT NOT NULL, NOT NULL a NO INHERIT)", error.Syntax, nn, "np|np_a_not_null|0|t|t");
    // ALTER CONSTRAINT INHERIT reaches the children (validated, named
    // like the root's); NO INHERIT leaves direct children their own.
    try run("ALTER TABLE np ALTER CONSTRAINT np_a_not_null INHERIT");
    try expect(nn, "nc|np_a_not_null|1|f|f;nc2|np_a_not_null|1|f|f;np|np_a_not_null|0|t|f");
    try run("ALTER TABLE np ALTER CONSTRAINT np_a_not_null NO INHERIT");
    try expect(nn, "nc|np_a_not_null|0|t|f;nc2|np_a_not_null|0|t|f;np|np_a_not_null|0|t|t");
    try rejects("ALTER TABLE np ALTER CONSTRAINT foo INHERIT", error.UndefinedObject, nn, "nc|np_a_not_null|0|t|f;nc2|np_a_not_null|0|t|f;np|np_a_not_null|0|t|t");
    try run("ALTER TABLE np DROP CONSTRAINT np_a_not_null");
    try expect(nn, "nc|np_a_not_null|0|t|f;nc2|np_a_not_null|0|t|f");
    try sameState(&.{nn});
    try run("DROP TABLE np CASCADE");
    // INHERIT needs the child's NOT NULL (42804), not a NO INHERIT one.
    try run("CREATE TABLE hp (a INT NOT NULL)");
    try run("CREATE TABLE hc (a INT)");
    try rejects("ALTER TABLE hc INHERIT hp", error.TypeMismatch, nn, "hp|hp_a_not_null|0|t|f");
    try run("DROP TABLE hc");
    try run("CREATE TABLE hc (a INT NOT NULL NO INHERIT)");
    try rejects("ALTER TABLE hc INHERIT hp", error.InvalidObjectDefinition, nn, "hc|hc_a_not_null|0|t|t;hp|hp_a_not_null|0|t|f");
    try run("ALTER TABLE hc ALTER CONSTRAINT hc_a_not_null INHERIT");
    try run("ALTER TABLE hc INHERIT hp");
    try expect(nn, "hc|hc_a_not_null|1|t|f;hp|hp_a_not_null|0|t|f");
    try sameState(&.{nn});
    try run("DROP TABLE hp, hc");
    // A table without columns, and a family growing columns from one.
    try run("CREATE TABLE z0 ()");
    try run("CREATE TABLE z1 () INHERITS (z0)");
    try run("INSERT INTO z0 DEFAULT VALUES");
    try expect("SELECT count(*) FROM z0", "1");
    try run("ALTER TABLE z0 ADD COLUMN i INT, ADD COLUMN j BIGINT DEFAULT 1");
    try run("INSERT INTO z1 (i) VALUES (5)");
    try expect("SELECT tableoid::regclass::text, i, j FROM z0 ORDER BY 1", "z0|NULL|1;z1|5|1");
    try sameState(&.{"SELECT tableoid::regclass::text, i, j FROM z0 ORDER BY 1"});
    // A child's row type converts to an ancestor's.
    try run("CREATE TABLE z2 () INHERITS (z1)");
    try run("INSERT INTO z2 VALUES (7, 8)");
    try expect("SELECT z2::z0 FROM z2", "(7,8)");
    try expect("SELECT NULL::z2::z0 IS NULL", "t");
    try run("DROP TABLE z0 CASCADE");
    // ADD COLUMN ... NOT NULL merging into a child's column reaches a
    // grandchild once.
    try run("CREATE TABLE w0 ()");
    try run("CREATE TABLE w1 (i INT) INHERITS (w0)");
    try run("CREATE TABLE w2 () INHERITS (w0, w1)");
    try run("ALTER TABLE w0 ADD COLUMN i INT NOT NULL");
    try expect(nn, "w0|w0_i_not_null|0|t|f;w1|w0_i_not_null|1|f|f;w2|w0_i_not_null|2|f|f");
    try sameState(&.{nn});
    try run("DROP TABLE w0, w1, w2");
}

// ---- ATTACH / DETACH PARTITION -------------------------------------------------

const attach_probes = [_][]const u8{
    "SELECT id, k, v FROM al ORDER BY id",
    "SELECT inhrelid::regclass::text, inhparent::regclass::text FROM pg_inherits ORDER BY 1",
    "SELECT relname, relispartition FROM pg_class WHERE relname LIKE 'x%' ORDER BY relname",
};

fn attachDetach() !void {
    reset();
    try run("CREATE TABLE al (id INT, k INT NOT NULL, v TEXT) PARTITION BY LIST (k)");
    try run("CREATE TABLE al1 PARTITION OF al FOR VALUES IN (1)");
    try run("CREATE TABLE x1 (id INT, k INT NOT NULL, v TEXT)");
    try run("INSERT INTO x1 VALUES (1, 2, 'a')");
    // Rows outside the bound (23514) and overlapping bounds (42P17).
    try rejects("ALTER TABLE al ATTACH PARTITION x1 FOR VALUES IN (3)", error.CheckViolation, attach_probes[0], "");
    try rejects("ALTER TABLE al ATTACH PARTITION x1 FOR VALUES IN (1)", error.InvalidObjectDefinition, attach_probes[0], "");
    const attached = try replicate("ALTER TABLE al ATTACH PARTITION x1 FOR VALUES IN (2)");
    try check(attached.command == .alter_table and attached.affected_rows == 0);
    try expect(attach_probes[0], "1|2|a");
    try expect(attach_probes[1], "al1|al;x1|al");
    // The attached partition keeps its bound for direct writes and routes.
    try run("INSERT INTO al VALUES (2, 2, 'b')");
    try rejects("INSERT INTO x1 VALUES (3, 1, 'c')", error.CheckViolation, attach_probes[0], "1|2|a;2|2|b");
    try rejects("ALTER TABLE al ATTACH PARTITION x1 FOR VALUES IN (4)", error.WrongObjectType, attach_probes[0], "1|2|a;2|2|b");
    try sameState(&attach_probes);
    // DETACH: a standalone table again, keeping its rows.
    try run("ALTER TABLE al DETACH PARTITION x1");
    try expect(attach_probes[0], "");
    try expect("SELECT id FROM x1 ORDER BY id", "1;2");
    try run("INSERT INTO x1 VALUES (3, 9, 'free')");
    try rejects("ALTER TABLE al DETACH PARTITION x1", error.TableNotFound, attach_probes[1], "al1|al");
    // Column checks (42804), reordered columns (attached, matched by
    // name: round 2 partitioning lane), an inheritance
    // child (42809), a table that is not partitioned (42809).
    try run("CREATE TABLE x2 (id INT, k INT, v TEXT)");
    try rejects("ALTER TABLE al ATTACH PARTITION x2 FOR VALUES IN (5)", error.TypeMismatch, attach_probes[1], "al1|al");
    try run("CREATE TABLE x3 (id INT, k INT NOT NULL, v TEXT, z INT)");
    try rejects("ALTER TABLE al ATTACH PARTITION x3 FOR VALUES IN (5)", error.TypeMismatch, attach_probes[1], "al1|al");
    try run("CREATE TABLE x4 (id BIGINT, k INT NOT NULL, v TEXT)");
    try rejects("ALTER TABLE al ATTACH PARTITION x4 FOR VALUES IN (5)", error.TypeMismatch, attach_probes[1], "al1|al");
    try run("CREATE TABLE x6 (id INT, k INT NOT NULL)");
    try rejects("ALTER TABLE al ATTACH PARTITION x6 FOR VALUES IN (6)", error.TypeMismatch, attach_probes[1], "al1|al");
    try run("CREATE TABLE x5 (k INT NOT NULL, id INT, v TEXT)");
    try run("ALTER TABLE al ATTACH PARTITION x5 FOR VALUES IN (5)");
    try expect(attach_probes[1], "al1|al;x5|al");
    try run("ALTER TABLE al DETACH PARTITION x5");
    try expect(attach_probes[1], "al1|al");
    try run("CREATE TABLE xp (id INT, k INT NOT NULL, v TEXT)");
    try run("CREATE TABLE xc () INHERITS (xp)");
    try rejects("ALTER TABLE al ATTACH PARTITION xc FOR VALUES IN (8)", error.WrongObjectType, attach_probes[1], "al1|al;xc|xp");
    try rejects("ALTER TABLE al ATTACH PARTITION xp FOR VALUES IN (8)", error.WrongObjectType, attach_probes[1], "al1|al;xc|xp");
    try rejects("ALTER TABLE x1 ATTACH PARTITION x2 FOR VALUES IN (7)", error.WrongObjectType, attach_probes[1], "al1|al;xc|xp");
    // FINALIZE without a pending concurrent detach (55000), and on a
    // table that is not partitioned (42809).
    try rejects("ALTER TABLE al DETACH PARTITION al1 FINALIZE", error.ObjectNotInPrerequisiteState, attach_probes[1], "al1|al;xc|xp");
    try rejects("ALTER TABLE x1 DETACH PARTITION al1 FINALIZE", error.WrongObjectType, attach_probes[1], "al1|al;xc|xp");
    // A DEFAULT partition gives up the attached bound: its rows are checked.
    try run("CREATE TABLE ald PARTITION OF al DEFAULT");
    try run("INSERT INTO al VALUES (7, 7, 'd')");
    try run("CREATE TABLE x7 (id INT, k INT NOT NULL, v TEXT)");
    try rejects("ALTER TABLE al ATTACH PARTITION x7 FOR VALUES IN (7)", error.CheckViolation, attach_probes[1], "al1|al;ald|al;xc|xp");
    try rejects("ALTER TABLE al ATTACH PARTITION x7 DEFAULT", error.InvalidObjectDefinition, attach_probes[1], "al1|al;ald|al;xc|xp");
    try run("ALTER TABLE al ATTACH PARTITION x7 FOR VALUES IN (8)");
    try run("INSERT INTO al VALUES (8, 8, 'e')");
    try expect("SELECT id FROM x7", "8");
    // CONCURRENTLY is refused while a DEFAULT partition exists (55000),
    // else detaches like the plain form here.
    try rejects("ALTER TABLE al DETACH PARTITION al1 CONCURRENTLY", error.ObjectNotInPrerequisiteState, attach_probes[1], "al1|al;ald|al;x7|al;xc|xp");
    try run("ALTER TABLE al DETACH PARTITION al1");
    try expect(attach_probes[1], "ald|al;x7|al;xc|xp");
    try run("INSERT INTO al VALUES (9, 1, 'f')");
    try expect("SELECT id FROM ald ORDER BY id", "7;9");
    try sameState(&attach_probes);
    // ATTACH waits behind a reader of the attached table (AccessExclusive)
    // and does not block a reader of the partitioned table's other rows
    // (SHARE UPDATE EXCLUSIVE on the parent).
    const reader = try db.begin();
    try same(try rows(reader, "SELECT COUNT(*) FROM x1"), "3");
    const attacher = try db.begin();
    try parks(attacher, "ALTER TABLE al ATTACH PARTITION x1 FOR VALUES IN (2, 3, 9)");
    try commit(reader);
    try check((try resumed(attacher, "ALTER TABLE al ATTACH PARTITION x1 FOR VALUES IN (2, 3, 9)")).command == .alter_table);
    try commit(attacher);
    try expect(attach_probes[0], "1|2|a;2|2|b;3|9|free;7|7|d;8|8|e;9|1|f");
    try sameState(&attach_probes);
}

// ---- PRIMARY KEY / UNIQUE / ON CONFLICT on partitioned tables --------------

fn partitionKeys() !void {
    reset();
    const names = "SELECT tablename FROM pg_tables WHERE tablename LIKE 'pk%' ORDER BY 1";
    // The key must include the partition key (0A000).
    try rejects("CREATE TABLE pk (id INT PRIMARY KEY, k INT) PARTITION BY RANGE (k)", error.UnsupportedStatement, names, "");
    try rejects("CREATE TABLE pk (id INT, k INT, UNIQUE (id)) PARTITION BY LIST (k)", error.UnsupportedStatement, names, "");
    try run("CREATE TABLE pk2 (id INT, k INT, PRIMARY KEY (id, k)) PARTITION BY RANGE (k)");
    try run("CREATE TABLE pk2a PARTITION OF pk2 FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE pk2b PARTITION OF pk2 FOR VALUES FROM (10) TO (20)");
    try expect("SELECT conname, contype FROM pg_constraint WHERE conrelid IN ('pk2'::regclass, 'pk2a'::regclass) AND contype <> 'n' ORDER BY 1", "pk2_pkey|p;pk2a_pkey|p");
    const all = "SELECT id, k FROM pk2 ORDER BY 1, 2";
    try run("INSERT INTO pk2 VALUES (1, 1)");
    try rejects("INSERT INTO pk2 VALUES (1, 1)", error.PrimaryKeyViolation, all, "1|1");
    try run("INSERT INTO pk2 VALUES (1, 11)");
    // ON CONFLICT arbitrates with the routed partition's key.
    try affects("INSERT INTO pk2 VALUES (1, 1) ON CONFLICT DO NOTHING", 0, "");
    try affects("INSERT INTO pk2 VALUES (1, 1) ON CONFLICT (id, k) DO UPDATE SET id = 7 RETURNING *", 1, "7|1");
    // DO UPDATE never moves a row across partitions (0A000); an arbiter
    // that is not a key is 42P10.
    try rejects("INSERT INTO pk2 VALUES (7, 1) ON CONFLICT (id, k) DO UPDATE SET k = 15", error.UnsupportedStatement, all, "1|11;7|1");
    try rejects("INSERT INTO pk2 VALUES (2, 2) ON CONFLICT (id) DO NOTHING", error.InvalidColumnReference, all, "1|11;7|1");
    try affects("INSERT INTO pk2 VALUES (7, 1), (8, 12) ON CONFLICT ON CONSTRAINT pk2_pkey DO UPDATE SET id = excluded.id * 10 RETURNING *", 2, "70|1;8|12");
    try expect(all, "1|11;8|12;70|1");
    // Row movement keeps the keys (here into a free key).
    try affects("UPDATE pk2 SET k = 11 WHERE id = 70", 1, "");
    try expect(all, "1|11;8|12;70|11");
    try sameState(&.{ all, names });
    // NULLS NOT DISTINCT and a single-column key equal to the partition key.
    try run("CREATE TABLE pk4 (id INT, k INT, UNIQUE NULLS NOT DISTINCT (id, k)) PARTITION BY LIST (k)");
    try run("CREATE TABLE pk4a PARTITION OF pk4 FOR VALUES IN (1)");
    try rejects("INSERT INTO pk4 VALUES (NULL, 1), (NULL, 1)", error.PrimaryKeyViolation, "SELECT COUNT(*) FROM pk4", "0");
    try run("CREATE TABLE pks (k INT PRIMARY KEY, v TEXT) PARTITION BY LIST (k)");
    try run("CREATE TABLE pks1 PARTITION OF pks FOR VALUES IN (1, 2)");
    try run("CREATE TABLE pks2 PARTITION OF pks FOR VALUES IN (3)");
    try run("INSERT INTO pks VALUES (1, 'a'), (3, 'c')");
    try affects("INSERT INTO pks VALUES (1, 'b') ON CONFLICT (k) DO UPDATE SET v = excluded.v RETURNING *", 1, "1|b");
    try rejects("INSERT INTO pks VALUES (3, 'z') ON CONFLICT (k) DO UPDATE SET k = 2", error.UnsupportedStatement, "SELECT k, v FROM pks ORDER BY k", "1|b;3|c");
    // ATTACH gives the partition the parent's key, checked over its rows.
    try run("CREATE TABLE pk5 (id INT, k INT, PRIMARY KEY (id, k)) PARTITION BY LIST (k)");
    try run("CREATE TABLE pkx (id INT NOT NULL, k INT NOT NULL)");
    try run("INSERT INTO pkx VALUES (1, 3), (1, 3)");
    try rejects("ALTER TABLE pk5 ATTACH PARTITION pkx FOR VALUES IN (3)", error.PrimaryKeyViolation, "SELECT COUNT(*) FROM pk5", "0");
    try run("DELETE FROM pkx WHERE id = 1");
    try run("INSERT INTO pkx VALUES (1, 3), (2, 3)");
    try run("ALTER TABLE pk5 ATTACH PARTITION pkx FOR VALUES IN (3)");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'pkx'::regclass AND contype <> 'n'", "pkx_pkey");
    try rejects("INSERT INTO pk5 VALUES (2, 3)", error.PrimaryKeyViolation, "SELECT id FROM pk5 ORDER BY id", "1;2");
    try run("CREATE TABLE pky (id INT, k INT)");
    // 6 partitions and their 6 keys' indexes under the parents' (round 19).
    try rejects("ALTER TABLE pk5 ATTACH PARTITION pky FOR VALUES IN (4)", error.TypeMismatch, "SELECT COUNT(*) FROM pg_inherits", "12");
    try run("CREATE TABLE pkz (k INT NOT NULL, v TEXT)");
    try run("INSERT INTO pkz VALUES (5, 'e')");
    try run("ALTER TABLE pks ATTACH PARTITION pkz FOR VALUES IN (5)");
    try rejects("INSERT INTO pks VALUES (5, 'f')", error.PrimaryKeyViolation, "SELECT k, v FROM pks ORDER BY k", "1|b;3|c;5|e");
    try sameState(&.{ all, names, "SELECT k, v FROM pks ORDER BY k", "SELECT id, k FROM pk5 ORDER BY id" });
}

/// insert_conflict.out: ON CONFLICT DO UPDATE routed to a partition that
/// numbers its columns otherwise: the SET list, its WHERE, EXCLUDED and the
/// target's whole row read the partitioned table's numbering
/// (map_variable_attnos); the row is written in the partition's.
fn conflictRemapped() !void {
    reset();
    try run("CREATE TABLE pr (a INT, b TEXT, c INT) PARTITION BY RANGE (a)");
    try run("CREATE TABLE pr1 (c INT, a INT, b TEXT)");
    try run("CREATE UNIQUE INDEX ON pr (a, b)");
    try run("ALTER TABLE pr ATTACH PARTITION pr1 FOR VALUES FROM (0) TO (1000)");
    try run("INSERT INTO pr VALUES (50, 'x', 1)");
    try run("INSERT INTO pr VALUES (50, 'x', 2) ON CONFLICT (a, b) DO UPDATE SET (a, b, c) = ROW(excluded.*) WHERE pr = (50, text 'x', 1) AND excluded = (50, text 'x', 2)");
    try expect("SELECT a, b, c FROM pr", "50|x|2");
    try expect("SELECT c, a, b FROM pr1", "2|50|x");
    try run("INSERT INTO pr VALUES (50, 'x', 3) ON CONFLICT (a, b) DO UPDATE SET c = excluded.c WHERE pr.c = 9");
    try expect("SELECT a, b, c FROM pr", "50|x|2");
    try run("INSERT INTO pr VALUES (50, 'x', 4) ON CONFLICT (a, b) DO UPDATE SET c = pr.c + excluded.c");
    try expect("SELECT a, b, c FROM pr", "50|x|6");
    // DO UPDATE still never moves the row out of its partition (0A000).
    try rejects("INSERT INTO pr VALUES (50, 'x', 5) ON CONFLICT (a, b) DO UPDATE SET a = 5000", error.UnsupportedStatement, "SELECT a, b, c FROM pr", "50|x|6");
}

// ---- foreign keys checked as the statement ends ----------------------------

fn foreignKeyTiming() !void {
    reset();
    // A row may reference one inserted later in the same statement.
    try run("CREATE TABLE t (id INT PRIMARY KEY, parent INT REFERENCES t)");
    try affects("INSERT INTO t VALUES (1, 2), (2, 1)", 2, "");
    try expect("SELECT id, parent FROM t ORDER BY id", "1|2;2|1");
    // Deleting every row of a self-referencing table is consistent at the
    // end of the statement (NO ACTION and RESTRICT alike).
    try affects("DELETE FROM t", 2, "");
    try run("CREATE TABLE tr (id INT PRIMARY KEY, parent INT REFERENCES tr ON DELETE RESTRICT)");
    try run("INSERT INTO tr VALUES (1, NULL), (2, 1)");
    try affects("DELETE FROM tr", 2, "");
    // A foreign key added by ALTER TABLE may reference its own table.
    try run("CREATE TABLE s (id INT PRIMARY KEY, ref INT)");
    try run("ALTER TABLE s ADD FOREIGN KEY (ref) REFERENCES s");
    try run("INSERT INTO s VALUES (1, 1)");
    try affects("UPDATE s SET id = 2, ref = 2", 1, "");
    try expect("SELECT id, ref FROM s", "2|2");
    try rejects("INSERT INTO s VALUES (3, 4)", error.ForeignKeyViolation, "SELECT id, ref FROM s", "2|2");
    // NO ACTION: a removed key that is live again by the end is fine;
    // RESTRICT fails whenever a changed key is referenced (23001).
    try run("CREATE TABLE p (id INT PRIMARY KEY, v INT UNIQUE)");
    try run("CREATE TABLE c (pid INT REFERENCES p (v))");
    try run("INSERT INTO p VALUES (1, 10), (2, 20)");
    try run("INSERT INTO c VALUES (10)");
    try affects("UPDATE p SET v = CASE v WHEN 10 THEN 30 WHEN 20 THEN 10 END", 2, "");
    try expect("SELECT id, v FROM p ORDER BY id", "1|30;2|10");
    try run("CREATE TABLE cr (pid INT REFERENCES p (v) ON UPDATE RESTRICT ON DELETE RESTRICT)");
    try run("INSERT INTO cr VALUES (30)");
    try rejects("UPDATE p SET v = CASE v WHEN 30 THEN 15 WHEN 10 THEN 30 END WHERE id >= 1", error.RestrictViolation, "SELECT id, v FROM p ORDER BY id", "1|30;2|10");
    try rejects("DELETE FROM p WHERE id = 1", error.RestrictViolation, "SELECT id, v FROM p ORDER BY id", "1|30;2|10");
    try affects("UPDATE p SET id = id + 5", 2, "");
    try rejects("DELETE FROM p WHERE id = 7", error.ForeignKeyViolation, "SELECT id, v FROM p ORDER BY id", "6|30;7|10");
    try rejects("INSERT INTO c VALUES (5)", error.ForeignKeyViolation, "SELECT pid FROM c", "10");
    // A deferrable RESTRICT constraint is still checked when the statement
    // ends, not at COMMIT.
    try run("CREATE TABLE cd (pid INT REFERENCES p (v) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED)");
    try run("INSERT INTO cd VALUES (10)");
    try run("DELETE FROM c");
    const tx = try db.begin();
    try statementFails(tx, "DELETE FROM p WHERE id = 7", error.RestrictViolation);
    try same(try rows(tx, "SELECT id FROM p ORDER BY id"), "6;7");
    try commit(tx);
    // Within a transaction: a statement that fails its end check rolls
    // back alone; a later statement may make the earlier ones consistent.
    try run("DELETE FROM cd");
    const tx2 = try db.begin();
    try statement(tx2, "INSERT INTO c VALUES (10)");
    try statementFails(tx2, "DELETE FROM p WHERE id = 7", error.ForeignKeyViolation);
    try statement(tx2, "DELETE FROM c");
    try statement(tx2, "DELETE FROM p WHERE id = 7");
    try commit(tx2);
    try expect("SELECT id, v FROM p ORDER BY id", "6|30");
    try sameState(&.{ "SELECT id, v FROM p ORDER BY id", "SELECT pid FROM c", "SELECT pid FROM cr", "SELECT id, ref FROM s" });
}

// ---- session_replication_role -------------------------------------------------

/// COMMIT of `slot` fails with `wanted`; the transaction is then aborted.
fn commitFails(slot: u16, wanted: anyerror) !void {
    if (db.prepareCommit(slot, &record)) |_| {
        std.debug.print("commit accepted after assertion {d}\n", .{assertions});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("commit: {s} (wanted {s})\n", .{ @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    db.abort(slot);
}

/// SET session_replication_role = replica: foreign keys are neither checked
/// nor acted on (PostgreSQL's RI triggers fire only under origin / local);
/// PRIMARY KEY, UNIQUE and CHECK still hold. SET LOCAL, RESET and ROLLBACK
/// behave as for any parameter. A deferred check queued under origin still
/// fires at COMMIT; a row written under replica is never checked.
fn replicationRole() !void {
    reset();
    try run("CREATE TABLE rp (id INT PRIMARY KEY)");
    try run("CREATE TABLE rc (id INT PRIMARY KEY, pid INT REFERENCES rp ON DELETE CASCADE, CHECK (id > 0))");
    try run("CREATE TABLE rn (pid INT REFERENCES rp ON DELETE SET NULL)");
    try run("CREATE TABLE rd (pid INT REFERENCES rp DEFERRABLE INITIALLY DEFERRED)");
    try run("INSERT INTO rp VALUES (1), (2), (3)");
    try run("INSERT INTO rc VALUES (1, 1), (2, 2), (3, 3)");
    try run("INSERT INTO rn VALUES (1), (3)");
    const children = "SELECT id, pid FROM rc ORDER BY id";
    try expect("SHOW session_replication_role", "origin");
    try rejects("INSERT INTO rc VALUES (4, 9)", error.ForeignKeyViolation, children, "1|1;2|2;3|3");
    // replica: no violation, no ON DELETE action.
    try run("SET session_replication_role = replica");
    try expect("SHOW session_replication_role", "replica");
    try affects("INSERT INTO rc VALUES (4, 9)", 1, "");
    try affects("DELETE FROM rp WHERE id = 1", 1, "");
    try affects("UPDATE rc SET pid = 7 WHERE id = 2", 1, "");
    try expect(children, "1|1;2|7;3|3;4|9");
    try expect("SELECT pid FROM rn ORDER BY pid", "1;3");
    // Other constraints are unaffected.
    try rejects("INSERT INTO rc VALUES (4, 3)", error.PrimaryKeyViolation, children, "1|1;2|7;3|3;4|9");
    try rejects("INSERT INTO rc VALUES (-1, 3)", error.CheckViolation, children, "1|1;2|7;3|3;4|9");
    // origin again: new statements are enforced and cascade.
    try run("RESET session_replication_role");
    try expect("SHOW session_replication_role", "origin");
    try rejects("INSERT INTO rc VALUES (5, 9)", error.ForeignKeyViolation, children, "1|1;2|7;3|3;4|9");
    try affects("DELETE FROM rp WHERE id = 3", 1, "");
    try expect(children, "1|1;2|7;4|9");
    try expect("SELECT pid FROM rn ORDER BY pid", "1;NULL");
    try run("SET session_replication_role = local");
    try rejects("INSERT INTO rc VALUES (5, 9)", error.ForeignKeyViolation, children, "1|1;2|7;4|9");
    try run("SET session_replication_role = origin");
    // SET LOCAL ends with its transaction.
    const local = try db.begin();
    try statement(local, "SET LOCAL session_replication_role = replica");
    try statement(local, "INSERT INTO rc VALUES (5, 9)");
    try commit(local);
    try expect("SHOW session_replication_role", "origin");
    try rejects("INSERT INTO rc VALUES (6, 9)", error.ForeignKeyViolation, children, "1|1;2|7;4|9;5|9");
    // A rolled-back SET is undone.
    const undone = try db.begin();
    try statement(undone, "SET session_replication_role = replica");
    try statement(undone, "INSERT INTO rc VALUES (6, 9)");
    db.abort(undone);
    try expect("SHOW session_replication_role", "origin");
    try rejects("INSERT INTO rc VALUES (6, 9)", error.ForeignKeyViolation, children, "1|1;2|7;4|9;5|9");
    // Deferred: a check queued under origin fires at COMMIT under replica.
    const queued = try db.begin();
    try statement(queued, "INSERT INTO rd VALUES (9)");
    try statement(queued, "SET LOCAL session_replication_role = replica");
    try statement(queued, "INSERT INTO rd VALUES (8)");
    try commitFails(queued, error.ForeignKeyViolation);
    try expect("SELECT COUNT(*) FROM rd", "0");
    // A row written under replica stays unchecked at an origin COMMIT.
    const skipped = try db.begin();
    try statement(skipped, "SET LOCAL session_replication_role = replica");
    try statement(skipped, "INSERT INTO rd VALUES (9)");
    try statement(skipped, "SET LOCAL session_replication_role = origin");
    try statement(skipped, "INSERT INTO rd VALUES (2)");
    try commit(skipped);
    try expect("SELECT pid FROM rd ORDER BY pid", "2;9");
    try expect("SHOW session_replication_role", "origin");
    try sameState(&.{ children, "SELECT pid FROM rn ORDER BY pid", "SELECT pid FROM rd ORDER BY pid", "SELECT id FROM rp ORDER BY id" });
}

// ---- NOT VALID / VALIDATE, RENAME CONSTRAINT, INDEX CONCURRENTLY ---------

fn constraintCommands() !void {
    reset();
    try run("CREATE TABLE nvt (id INT PRIMARY KEY, a INT, b INT CONSTRAINT nvt_b_key UNIQUE)");
    try run("INSERT INTO nvt VALUES (1, -1, 5), (2, 3, 6)");
    const checks = "SELECT conname, convalidated, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'nvt'::regclass AND contype = 'c' ORDER BY 1";
    try rejects("ALTER TABLE nvt ADD CONSTRAINT a_pos CHECK (a > 0)", error.CheckViolation, checks, "");
    // NOT VALID skips the existing rows (definition format 7 on the WAL):
    // a crafted later version or a NOT VALID key fails closed.
    var result: DB.Result = .{};
    var used: usize = 0;
    try db.executeChanges("ALTER TABLE nvt ADD CONSTRAINT a_pos CHECK (a > 0) NOT VALID", &result, &record, &used, null, null);
    const valid = record[0..used];
    const version_at = (std.mem.indexOf(u8, valid, &[_]u8{ 3, 'n', 'v', 't', 7, 0 }) orelse return error.DefinitionVersionNotFound) + 4;
    @memcpy(crafted[0..used], valid);
    // Version 8 is the ddl-alter lane's column-extension format (wave 5)
    // and 9 the domains lane's enum columns (wave 6); 10 is the wide
    // (16-bit column and count) format, 11 table inheritance.
    crafted[version_at] = 12;
    try check(replica.applyChangeRecord(crafted[0..used], &scratch) == error.UnsupportedLogVersion);
    const unique_at = (std.mem.indexOf(u8, valid, &[_]u8{ 2, 9, 'n', 'v', 't', '_', 'b', '_', 'k', 'e', 'y' }) orelse return error.ConstraintNotFound) + 11;
    @memcpy(crafted[0..used], valid);
    crafted[unique_at] |= 8;
    try check(replica.applyChangeRecord(crafted[0..used], &scratch) == error.InvalidChangeRecord);
    try replica.applyChangeRecord(valid, &scratch);
    records_applied += 1;
    try expect(checks, "a_pos|f|CHECK ((a > 0)) NOT VALID");
    try rejects("INSERT INTO nvt VALUES (3, -5, 1)", error.CheckViolation, "SELECT COUNT(*) FROM nvt", "2");
    try run("INSERT INTO nvt VALUES (3, 5, 1)");
    // An UPDATE checks the whole new row, also an unchanged invalid value.
    try rejects("UPDATE nvt SET b = 7 WHERE id = 1", error.CheckViolation, "SELECT id, a, b FROM nvt ORDER BY id", "1|-1|5;2|3|6;3|5|1");
    try rejects("ALTER TABLE nvt VALIDATE CONSTRAINT a_pos", error.CheckViolation, checks, "a_pos|f|CHECK ((a > 0)) NOT VALID");
    try run("UPDATE nvt SET a = 1 WHERE id = 1");
    try run("ALTER TABLE nvt VALIDATE CONSTRAINT a_pos");
    try expect(checks, "a_pos|t|CHECK ((a > 0))");
    try run("ALTER TABLE nvt VALIDATE CONSTRAINT a_pos");
    try rejects("ALTER TABLE nvt VALIDATE CONSTRAINT nope", error.UndefinedObject, checks, "a_pos|t|CHECK ((a > 0))");
    try rejects("ALTER TABLE nvt VALIDATE CONSTRAINT nvt_pkey", error.WrongObjectType, checks, "a_pos|t|CHECK ((a > 0))");
    try rejects("ALTER TABLE nvt ADD CONSTRAINT b_u UNIQUE (b) NOT VALID", error.UnsupportedStatement, checks, "a_pos|t|CHECK ((a > 0))");
    // FOREIGN KEY NOT VALID; NOT VALID in CREATE TABLE is ignored.
    try run("CREATE TABLE nvp (id INT PRIMARY KEY)");
    try run("INSERT INTO nvp VALUES (5), (6)");
    try run("CREATE TABLE nvc (pid INT, x INT)");
    try run("INSERT INTO nvc VALUES (9, 1)");
    try run("ALTER TABLE nvc ADD CONSTRAINT nvc_fk FOREIGN KEY (pid) REFERENCES nvp NOT VALID");
    const fk = "SELECT conname, convalidated, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'nvc'::regclass";
    try expect(fk, "nvc_fk|f|FOREIGN KEY (pid) REFERENCES nvp(id) NOT VALID");
    try rejects("INSERT INTO nvc VALUES (8, 1)", error.ForeignKeyViolation, "SELECT pid FROM nvc", "9");
    try run("UPDATE nvc SET x = 2");
    try rejects("ALTER TABLE nvc VALIDATE CONSTRAINT nvc_fk", error.ForeignKeyViolation, fk, "nvc_fk|f|FOREIGN KEY (pid) REFERENCES nvp(id) NOT VALID");
    try run("DELETE FROM nvc WHERE pid = 9");
    try run("ALTER TABLE nvc VALIDATE CONSTRAINT nvc_fk");
    try expect(fk, "nvc_fk|t|FOREIGN KEY (pid) REFERENCES nvp(id)");
    try run("CREATE TABLE nvn (a INT, CONSTRAINT nvn_chk CHECK (a > 0) NOT VALID)");
    try expect("SELECT convalidated FROM pg_constraint WHERE conname = 'nvn_chk'", "t");
    try sameState(&.{ checks, fk, "SELECT id, a, b FROM nvt ORDER BY id" });
    // RENAME CONSTRAINT: 42704, 42710, and 42P07 for an index-backed
    // constraint whose new name is a relation; indexes follow the name.
    try run("CREATE TABLE other (x INT)");
    try run("CREATE INDEX other_idx ON other (x)");
    const names = "SELECT conname, contype FROM pg_constraint WHERE conrelid = 'nvt'::regclass AND contype <> 'n' ORDER BY 1";
    try run("ALTER TABLE nvt RENAME CONSTRAINT a_pos TO a_positive");
    try rejects("ALTER TABLE nvt RENAME CONSTRAINT nope TO x", error.UndefinedObject, names, "a_positive|c;nvt_b_key|u;nvt_pkey|p");
    try rejects("ALTER TABLE nvt RENAME CONSTRAINT a_positive TO nvt_b_key", error.DuplicateObject, names, "a_positive|c;nvt_b_key|u;nvt_pkey|p");
    try rejects("ALTER TABLE nvt RENAME CONSTRAINT nvt_b_key TO other_idx", error.TableExists, names, "a_positive|c;nvt_b_key|u;nvt_pkey|p");
    try run("ALTER TABLE nvt RENAME CONSTRAINT nvt_b_key TO b_unique");
    try run("ALTER TABLE nvt RENAME CONSTRAINT nvt_pkey TO nvt_key");
    try expect(names, "a_positive|c;b_unique|u;nvt_key|p");
    const index_names = "SELECT indexname FROM pg_indexes WHERE tablename = 'nvt' ORDER BY 1";
    try expect(index_names, "b_unique;nvt_key");
    try rejects("INSERT INTO nvt VALUES (3, 1, 6)", error.PrimaryKeyViolation, "SELECT COUNT(*) FROM nvt", "3");
    try sameState(&.{ names, index_names });
    // CREATE / DROP INDEX CONCURRENTLY: never inside a transaction block.
    const tx = try db.begin();
    try statementFails(tx, "CREATE INDEX CONCURRENTLY nvt_a ON nvt (a)", error.ActiveSqlTransaction);
    db.abort(tx);
    try run("CREATE INDEX CONCURRENTLY nvt_a ON nvt (a)");
    try expect("SELECT indexdef FROM pg_indexes WHERE indexname = 'nvt_a'", "CREATE INDEX nvt_a ON public.nvt USING btree (a)");
    const drop = try db.begin();
    try statementFails(drop, "DROP INDEX CONCURRENTLY nvt_a", error.ActiveSqlTransaction);
    db.abort(drop);
    try run("DROP INDEX CONCURRENTLY nvt_a");
    try expect("SELECT COUNT(*) FROM pg_indexes WHERE indexname = 'nvt_a'", "0");
    try sameState(&.{index_names});
}

var crafted: [65536]u8 = undefined;

// ---- row lock strength: NO KEY UPDATE, FOR KEY SHARE; LOCK on views -------

fn rowLockStrength() !void {
    reset();
    try run("CREATE TABLE p (id INT PRIMARY KEY, note TEXT, u INT UNIQUE)");
    try run("CREATE TABLE c (pid INT REFERENCES p)");
    try run("INSERT INTO p VALUES (1, 'a', 10), (2, 'b', 20)");
    // An UPDATE that keeps every key column is FOR NO KEY UPDATE: FOR KEY
    // SHARE (and a foreign key check) does not wait for it; FOR SHARE does.
    const updater = try db.begin();
    try statement(updater, "UPDATE p SET note = 'x' WHERE id = 1");
    const sharer = try db.begin();
    try same(try rows(sharer, "SELECT id, note FROM p WHERE id = 1 FOR KEY SHARE"), "1|a");
    try statement(sharer, "INSERT INTO c VALUES (1)");
    try parks(sharer, "SELECT id FROM p WHERE id = 1 FOR SHARE");
    try commit(updater);
    const shared = try resumed(sharer, "SELECT id FROM p WHERE id = 1 FOR SHARE");
    try same(try render(&shared), "1");
    try commit(sharer);
    // A key change is FOR UPDATE strength: it waits for FOR KEY SHARE.
    const holder = try db.begin();
    try same(try rows(holder, "SELECT id FROM p WHERE id = 2 FOR KEY SHARE"), "2");
    const writer = try db.begin();
    try statement(writer, "UPDATE p SET note = 'y' WHERE id = 2");
    try parks(writer, "UPDATE p SET u = 21 WHERE id = 2");
    try commit(holder);
    try check((try resumed(writer, "UPDATE p SET u = 21 WHERE id = 2")).affected_rows == 1);
    try commit(writer);
    // A referencing row's FOR KEY SHARE holds off a DELETE of its key.
    const inserter = try db.begin();
    try statement(inserter, "INSERT INTO c VALUES (2)");
    const remover = try db.begin();
    try parks(remover, "DELETE FROM p WHERE id = 2");
    db.abort(remover);
    try commit(inserter);
    try expect("SELECT id, note, u FROM p ORDER BY id", "1|x|10;2|y|21");
    try sameState(&.{ "SELECT id, note, u FROM p ORDER BY id", "SELECT pid FROM c ORDER BY pid" });
    // LOCK on a view locks the relations its query reads, recursively.
    try run("CREATE TABLE lt (id INT)");
    try run("CREATE TABLE lu (id INT)");
    try run("CREATE VIEW lv AS SELECT lt.id FROM lt JOIN lu USING (id)");
    try run("CREATE VIEW lvv AS SELECT * FROM lv");
    try run("CREATE MATERIALIZED VIEW lm AS SELECT * FROM lt");
    const locker = try db.begin();
    try statement(locker, "LOCK TABLE ONLY lvv IN EXCLUSIVE MODE");
    const blocked = try db.begin();
    try parks(blocked, "INSERT INTO lu VALUES (1)");
    try commit(locker);
    _ = try resumed(blocked, "INSERT INTO lu VALUES (1)");
    try statementFails(blocked, "LOCK TABLE lm", error.WrongObjectType);
    try commit(blocked);
    try expect("SELECT COUNT(*) FROM lu", "1");
    try sameState(&.{"SELECT COUNT(*) FROM lu"});
}

// ---- row security: families, SELECT policies on new rows, check order -----

fn rowSecurity() !void {
    reset();
    try run("CREATE TABLE r (id INT PRIMARY KEY, owner TEXT, v INT CHECK (v > 0) NOT NULL)");
    try run("CREATE TABLE rc (extra INT) INHERITS (r)");
    try run("CREATE ROLE ru");
    try run("GRANT SELECT, INSERT, UPDATE, DELETE ON r TO ru");
    try run("GRANT SELECT, INSERT, UPDATE, DELETE ON rc TO ru");
    try run("ALTER TABLE r ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY r_sel ON r FOR SELECT USING (owner = 'ru')");
    try run("CREATE POLICY r_ins ON r FOR INSERT WITH CHECK (v < 100)");
    try run("CREATE POLICY r_upd ON r FOR UPDATE USING (owner = 'ru') WITH CHECK (v < 50)");
    try run("CREATE POLICY r_del ON r FOR DELETE USING (true)");
    try run("INSERT INTO r VALUES (1, 'ru', 10), (2, 'x', 20)");
    try run("INSERT INTO rc VALUES (3, 'ru', 30, 0), (4, 'x', 40, 0)");
    const all = "SELECT id, owner, v FROM r ORDER BY id";
    try run("SET ROLE ru");
    // Reads through the parent filter every member's rows by the parent's
    // policies; a child read on its own uses the child's (none here).
    try expect("SELECT id FROM r ORDER BY id", "1;3");
    try expect("SELECT id FROM ONLY r ORDER BY id", "1");
    try expect("SELECT id FROM rc ORDER BY id", "3;4");
    // WITH CHECK runs before NOT NULL and CHECK constraints (42501 first).
    try rejects("INSERT INTO r VALUES (5, 'x', 200)", error.InsufficientPrivilege, "SELECT COUNT(*) FROM rc", "2");
    try rejects("INSERT INTO r VALUES (5, 'x', -1)", error.CheckViolation, "SELECT COUNT(*) FROM rc", "2");
    try rejects("INSERT INTO r VALUES (5, 'x', NULL)", error.InsufficientPrivilege, "SELECT COUNT(*) FROM rc", "2");
    try run("INSERT INTO r VALUES (5, 'x', 5)");
    // A new row the statement returns must also pass the SELECT policies.
    try rejects("INSERT INTO r VALUES (6, 'x', 6) RETURNING id", error.InsufficientPrivilege, "SELECT COUNT(*) FROM rc", "2");
    try affects("INSERT INTO r VALUES (6, 'ru', 6) RETURNING id", 1, "6");
    try rejects("UPDATE r SET v = 60 WHERE id = 1", error.InsufficientPrivilege, "SELECT COUNT(*) FROM rc", "2");
    try expect("SELECT id, v FROM r ORDER BY id", "1|10;3|30;6|6");
    try rejects("UPDATE r SET v = -1 WHERE id = 1", error.CheckViolation, "SELECT COUNT(*) FROM rc", "2");
    try expect("SELECT id, v FROM r ORDER BY id", "1|10;3|30;6|6");
    // UPDATE / DELETE through the parent reach the visible child rows.
    try affects("UPDATE r SET v = v + 1 WHERE id >= 1", 3, "");
    try expect("SELECT id, v FROM r ORDER BY id", "1|11;3|31;6|7");
    try rejects("UPDATE r SET owner = 'x' WHERE id = 3 RETURNING id", error.InsufficientPrivilege, "SELECT COUNT(*) FROM rc", "2");
    try expect("SELECT id, v FROM r ORDER BY id", "1|11;3|31;6|7");
    try affects("DELETE FROM r WHERE id = 3 RETURNING id", 1, "3");
    try affects("DELETE FROM r WHERE id = 2", 0, "");
    try run("RESET ROLE");
    try expect(all, "1|ru|11;2|x|20;4|x|40;5|x|5;6|ru|7");
    try sameState(&.{all});
}

// A row an UPDATE moves to another partition meets the root's policies,
// named as the root (update.sql, RLS policies with update-row-movement):
// PERMISSIVE first, then each RESTRICTIVE one by name.
fn movedRowSecurity() !void {
    reset();
    try run("CREATE TABLE mp (a TEXT, c INT) PARTITION BY LIST (a)");
    try run("CREATE TABLE mp_a PARTITION OF mp FOR VALUES IN ('a')");
    try run("CREATE TABLE mp_b (c INT, a TEXT)");
    try run("ALTER TABLE mp ATTACH PARTITION mp_b FOR VALUES IN ('b')");
    try run("CREATE TABLE lim (c1 INT)");
    try run("INSERT INTO lim VALUES (120)");
    try run("CREATE ROLE mu");
    try run("GRANT ALL ON mp, lim TO mu");
    try run("ALTER TABLE mp ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY mp_all ON mp FOR SELECT USING (true)");
    try run("CREATE POLICY mp_upd ON mp FOR UPDATE USING (true) WITH CHECK (c % 2 = 0)");
    try run("CREATE POLICY mp_sub ON mp AS RESTRICTIVE FOR UPDATE USING (true) WITH CHECK ((SELECT mp.c <= c1 FROM lim))");
    try run("INSERT INTO mp VALUES ('a', 200), ('a', 10)");
    try run("SET ROLE mu");
    const moved = "SELECT COUNT(*) FROM mp WHERE a = 'b'";
    try rejectsSaying("UPDATE mp SET a = 'b', c = 122 WHERE c = 200", error.InsufficientPrivilege, "new row violates row-level security policy \"mp_sub\" for table \"mp\"", null, moved, "0");
    try rejectsSaying("UPDATE mp SET a = 'b', c = 119 WHERE c = 200", error.InsufficientPrivilege, "new row violates row-level security policy for table \"mp\"", null, moved, "0");
    try affects("UPDATE mp SET a = 'b', c = 120 WHERE c = 200", 1, "");
    try run("RESET ROLE");
    try expect("SELECT a, c FROM mp_b", "b|120");
    try sameState(&.{"SELECT a, c FROM mp ORDER BY c"});
}

pub fn main() !void {
    try truncateOnly();
    try familyWrites();
    try rowMovement();
    try inheritsMerge();
    try multipleInheritance();
    try notNullInheritance();
    try attachDetach();
    try partitionKeys();
    try conflictRemapped();
    try foreignKeyTiming();
    try replicationRole();
    try constraintCommands();
    try rowLockStrength();
    try rowSecurity();
    try movedRowSecurity();
    try columnCommands();
    try searchPath();
    try regressDml();
    try partitionShapes();
    try satisfiesHashPartition();
    try userHashOpclassPartition();
    try referencedPartitions();
    try partitionedReferentialActions();
    try crossPartitionReferences();
    try partitionConstraintLocality();
    try reorderedPartitions();
    try reorderedReturning();
    try partitionTrees();
    try partitionIndexes();
    try partitionPrimaryKeyOption();
    try truncateForeignKeys();
    try failingRowColumns();
    try selfReferentialCascade();
    std.debug.print("ddl-dml: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}

// ---- identity / generated columns, NOT ENFORCED, TRUNCATE CASCADE, small
// ---- grammar gaps (feature probes F171, F200, F384-F386, F492, E141-03, S111,
// ---- T178, T201)

fn columnCommands() !void {
    reset();
    try run("CREATE TABLE t (id INT GENERATED BY DEFAULT AS IDENTITY, v INT, g INT GENERATED ALWAYS AS (v * 2) STORED, w INT GENERATED ALWAYS AS (v + 1))");
    try run("INSERT INTO t (v) VALUES (1)");
    const all = "SELECT id, v, g FROM t ORDER BY v";
    // DROP IDENTITY / SET GENERATED / RESTART need an identity column (55000).
    try rejects("ALTER TABLE t ALTER COLUMN v DROP IDENTITY", error.ObjectNotInPrerequisiteState, all, "1|1|2");
    try run("ALTER TABLE t ALTER COLUMN v DROP IDENTITY IF EXISTS");
    try run("ALTER TABLE t ALTER COLUMN id SET GENERATED ALWAYS");
    try rejects("INSERT INTO t (id, v) VALUES (5, 2)", error.GeneratedAlways, all, "1|1|2");
    try run("ALTER TABLE t ALTER COLUMN id SET GENERATED BY DEFAULT");
    try rejects("ALTER TABLE t ALTER COLUMN v SET GENERATED ALWAYS", error.ObjectNotInPrerequisiteState, all, "1|1|2");
    try run("ALTER TABLE t ALTER COLUMN id RESTART WITH 50");
    try run("INSERT INTO t (v) VALUES (3)");
    try run("ALTER TABLE t ALTER COLUMN id RESTART");
    try run("INSERT INTO t (v) VALUES (4)");
    try rejects("ALTER TABLE t ALTER COLUMN v RESTART", error.ObjectNotInPrerequisiteState, all, "1|1|2;50|3|6;1|4|8");
    const sequences = "SELECT COUNT(*) FROM pg_class WHERE relkind = 'S'";
    try expect(sequences, "1");
    // DROP IDENTITY drops the sequence; the column keeps NOT NULL.
    try run("ALTER TABLE t ALTER COLUMN id DROP IDENTITY");
    try expect(sequences, "0");
    try rejects("INSERT INTO t (v) VALUES (5)", error.NotNullViolation, all, "1|1|2;50|3|6;1|4|8");
    // DROP EXPRESSION keeps a stored column's values (a virtual one: 0A000).
    try run("ALTER TABLE t ALTER COLUMN g DROP EXPRESSION");
    try rejects("ALTER TABLE t ALTER COLUMN g DROP EXPRESSION", error.ObjectNotInPrerequisiteState, all, "1|1|2;50|3|6;1|4|8");
    try run("ALTER TABLE t ALTER COLUMN g DROP EXPRESSION IF EXISTS");
    try rejects("ALTER TABLE t ALTER COLUMN w DROP EXPRESSION", error.UnsupportedStatement, all, "1|1|2;50|3|6;1|4|8");
    try run("INSERT INTO t (id, v, g) VALUES (9, 9, 9)");
    try expect(all, "1|1|2;50|3|6;1|4|8;9|9|9");
    const columns = "SELECT column_name, is_identity, is_generated FROM information_schema.columns WHERE table_name = 't' ORDER BY 1";
    try expect(columns, "g|NO|NEVER;id|NO|NEVER;v|NO|NEVER;w|NO|ALWAYS");
    try sameState(&.{ all, columns, sequences });
    // NOT ENFORCED CHECK / FOREIGN KEY (PostgreSQL 18): never checked;
    // only a foreign key's enforceability can change (42809 otherwise).
    try run("CREATE TABLE ne (a INT, CONSTRAINT a_pos CHECK (a > 0) NOT ENFORCED)");
    try run("INSERT INTO ne VALUES (-1)");
    const enforced = "SELECT conname, conenforced, convalidated, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid IN ('ne'::regclass, 'nec'::regclass) ORDER BY 1";
    try run("CREATE TABLE nep (id INT PRIMARY KEY)");
    try run("CREATE TABLE nec (pid INT REFERENCES nep NOT ENFORCED)");
    try run("INSERT INTO nec VALUES (5)");
    try expect(enforced, "a_pos|f|f|CHECK ((a > 0)) NOT ENFORCED;nec_pid_fkey|f|f|FOREIGN KEY (pid) REFERENCES nep(id) NOT ENFORCED");
    try rejects("ALTER TABLE ne ALTER CONSTRAINT a_pos ENFORCED", error.WrongObjectType, "SELECT a FROM ne", "-1");
    try rejects("ALTER TABLE ne VALIDATE CONSTRAINT a_pos", error.ObjectNotInPrerequisiteState, "SELECT a FROM ne", "-1");
    try rejects("ALTER TABLE nec ALTER CONSTRAINT nec_pid_fkey ENFORCED", error.ForeignKeyViolation, "SELECT pid FROM nec", "5");
    try run("DELETE FROM nec");
    try run("ALTER TABLE nec ALTER CONSTRAINT nec_pid_fkey ENFORCED");
    try rejects("INSERT INTO nec VALUES (6)", error.ForeignKeyViolation, "SELECT COUNT(*) FROM nec", "0");
    try run("ALTER TABLE nec ALTER CONSTRAINT nec_pid_fkey NOT ENFORCED");
    try run("INSERT INTO nec VALUES (6)");
    try run("ALTER TABLE ne ADD CONSTRAINT b CHECK (a < 10) ENFORCED NOT VALID");
    try rejects("CREATE TABLE neu (a INT UNIQUE NOT ENFORCED)", error.Syntax, "SELECT COUNT(*) FROM nec", "1");
    try expect(enforced, "a_pos|f|f|CHECK ((a > 0)) NOT ENFORCED;b|t|f|CHECK ((a < 10)) NOT VALID;nec_pid_fkey|f|f|FOREIGN KEY (pid) REFERENCES nep(id) NOT ENFORCED");
    try sameState(&.{enforced});
    // TRUNCATE ... CASCADE also empties the referencing tables (only them).
    try run("CREATE TABLE tp (id INT PRIMARY KEY)");
    try run("CREATE TABLE tc (id INT REFERENCES tp)");
    try run("CREATE TABLE tc2 (x INT REFERENCES tp)");
    try run("INSERT INTO tp VALUES (1)");
    try run("INSERT INTO tc VALUES (1)");
    try run("INSERT INTO tc2 VALUES (1)");
    const counts = "SELECT (SELECT COUNT(*) FROM tp), (SELECT COUNT(*) FROM tc), (SELECT COUNT(*) FROM tc2)";
    try rejects("TRUNCATE tp", error.UnsupportedStatement, counts, "1|1|1");
    try run("TRUNCATE tp CASCADE");
    try expect(counts, "0|0|0");
    try sameState(&.{counts});
    // Foreign keys between text and varchar (and integer widths).
    try run("CREATE TABLE fp (id BIGINT PRIMARY KEY, code VARCHAR(10) UNIQUE)");
    try run("CREATE TABLE fc (pid INT REFERENCES fp, pcode TEXT REFERENCES fp (code))");
    try run("INSERT INTO fp VALUES (1, 'a')");
    try run("INSERT INTO fc VALUES (1, 'a')");
    try rejects("INSERT INTO fc VALUES (1, 'b')", error.ForeignKeyViolation, "SELECT COUNT(*) FROM fc", "1");
    try rejects("DELETE FROM fp", error.ForeignKeyViolation, "SELECT COUNT(*) FROM fc", "1");
    try rejects("CREATE TABLE fbad (pid DATE REFERENCES fp)", error.TypeMismatch, "SELECT COUNT(*) FROM fc", "1");
    // Two primary keys: 42P16. FROM ONLY (name). An unknown statement
    // word: 42601. CREATE SCHEMA ... AUTHORIZATION.
    try rejects("CREATE TABLE two (a INT PRIMARY KEY, b INT PRIMARY KEY)", error.InvalidTableDefinition, "SELECT COUNT(*) FROM fc", "1");
    try run("CREATE TABLE parent (a INT)");
    try run("CREATE TABLE child (b INT) INHERITS (parent)");
    try run("INSERT INTO parent VALUES (1)");
    try run("INSERT INTO child VALUES (2, 3)");
    try expect("SELECT a FROM ONLY (parent)", "1");
    try expect("SELECT x.a FROM ONLY (public.parent) AS x", "1");
    try rejects("SELEC 1", error.Syntax, "SELECT COUNT(*) FROM fc", "1");
    try run("CREATE ROLE so");
    try run("CREATE SCHEMA s1 AUTHORIZATION so");
    try run("CREATE SCHEMA AUTHORIZATION so");
    try run("CREATE SCHEMA s2 AUTHORIZATION CURRENT_USER");
    const owners = "SELECT nspname, pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname IN ('s1', 's2', 'so') ORDER BY 1";
    try expect(owners, "s1|so;s2|ramsql;so|so");
    try rejects("CREATE SCHEMA s3 AUTHORIZATION public", error.UndefinedObject, owners, "s1|so;s2|ramsql;so|so");
    try rejects("CREATE SCHEMA s3 AUTHORIZATION nobody", error.UndefinedObject, owners, "s1|so;s2|ramsql;so|so");
    try sameState(&.{owners});
}

// ---- search_path over user schemas (the shared resolver) -------------------

fn searchPath() !void {
    reset();
    try run("CREATE SCHEMA s1");
    try run("CREATE SCHEMA s2");
    try run("CREATE TABLE s1.t (a INT PRIMARY KEY)");
    try run("CREATE TABLE s2.t (a INT)");
    try run("CREATE TABLE public.t (a INT)");
    try run("CREATE TABLE public.p (b INT)");
    try run("INSERT INTO s1.t VALUES (1)");
    try run("INSERT INTO s2.t VALUES (2)");
    try run("INSERT INTO public.t VALUES (0)");
    try run("INSERT INTO p VALUES (5)");
    // Unqualified names resolve in the path's order; CREATE uses its first
    // existing schema; missing schemas are skipped.
    try run("SET search_path = s2, s1");
    try expect("SHOW search_path", "s2, s1");
    try expect("SELECT a FROM t", "2");
    try affects("INSERT INTO t VALUES (22)", 1, "");
    try affects("UPDATE t SET a = a + 100", 2, "");
    try expect("SELECT a FROM s2.t ORDER BY a", "102;122");
    try run("CREATE TABLE u (b INT)");
    const homes = "SELECT tablename, schemaname FROM pg_tables WHERE tablename IN ('u', 'v1', 'w') ORDER BY 1";
    try expect(homes, "u|s2");
    try expect("SELECT current_schema(), current_schemas(false)", "s2|{s2,s1}");
    try run("SET search_path = nosuch, s1");
    try expect("SELECT a FROM t", "1");
    try run("CREATE TABLE v1 (c INT)");
    try expect(homes, "u|s2;v1|s1");
    try run("SET search_path = nosuch");
    try rejects("CREATE TABLE w (c INT)", error.UndefinedSchema, homes, "u|s2;v1|s1");
    try rejects("SELECT a FROM t", error.TableNotFound, homes, "u|s2;v1|s1");
    try expect("SELECT current_schema() IS NULL", "t");
    // DDL, sequences, regclass and routines through the same path.
    try run("SET search_path = s1, public");
    try expect("SELECT t.a, p.b FROM t, p ORDER BY 1", "1|5");
    try run("ALTER TABLE t ADD COLUMN c INT");
    try expect("SELECT 't'::regclass::text, 'p'::regclass::text", "t|p");
    try run("CREATE INDEX t_c ON t (c)");
    try run("DROP INDEX t_c");
    try run("CREATE SEQUENCE sq");
    try expect("SELECT nextval('sq'), nextval('s1.sq')", "1|2");
    try run("CREATE FUNCTION f() RETURNS INT LANGUAGE sql AS 'SELECT 42'");
    try expect("SELECT f()", "42");
    // A view resolves an unqualified name outside public in its schema
    // (ddl-alter, wave 5; 0A000 before); pg_views shows PostgreSQL 18.7's
    // deparsed text, unqualified while s1 is on the search path (catalog
    // lane, wave 6).
    try run("CREATE VIEW v AS SELECT a FROM t");
    try expect("SELECT definition FROM pg_views WHERE viewname = 'v'", " SELECT a\n   FROM t;");
    try run("DROP VIEW v");
    try run("CREATE VIEW v2 AS SELECT a FROM s1.t");
    try expect("SELECT * FROM v2", "1");
    try run("TRUNCATE t");
    try expect("SELECT COUNT(*) FROM t", "0");
    const tx = try db.begin();
    try statement(tx, "LOCK TABLE t");
    try commit(tx);
    try run("DROP TABLE t CASCADE");
    try expect("SELECT a FROM t", "0");
    try run("SET search_path TO DEFAULT");
    try expect("SHOW search_path", "\"$user\", public");
    try rejects("SELECT f()", error.UndefinedFunction, homes, "u|s2;v1|s1");
    try expect("SELECT s1.f()", "42");
    try run("SET SCHEMA 's1'");
    try expect("SHOW search_path", "s1");
    try expect("SELECT f()", "42");
    try run("RESET search_path");
    try sameState(&.{ homes, "SELECT a FROM s2.t ORDER BY a", "SELECT COUNT(*) FROM pg_tables WHERE schemaname = 's1'" });
}

// ---- regression dml lane: storage parameters, KEY as a column name, INSERT
// ---- count errors, parenthesized INSERT queries, RETURNING OLD / NEW

/// As `rejects`, and the error's message (and detail / hint when given)
/// reads as PostgreSQL 18.7's.
fn rejectsSaying(source: []const u8, wanted: anyerror, message: []const u8, detail: ?[]const u8, probe: []const u8, unchanged: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err) orelse return error.DdlDmlContractFailed;
        try same(report.text(.message), message);
        if (detail) |text| try same(report.text(.detail), text);
    }
    try same(try query(&db, probe), unchanged);
}

fn regressDml() !void {
    reset();
    // CREATE TABLE ... WITH (...): reloptions as written, replayed.
    try run("CREATE TABLE ro (i INT) WITH (FiLLFaCToR=30, autovacuum_enabled = false, autovacuum_analyze_scale_factor = 0.2)");
    const options = "SELECT relname, reloptions FROM pg_class WHERE relname IN ('ro', 'ro2', 'ro3') ORDER BY 1";
    try expect(options, "ro|{fillfactor=30,autovacuum_enabled=false,autovacuum_analyze_scale_factor=0.2}");
    try run("CREATE TABLE ro2 (i INT) WITH (autovacuum_enabled, toast.autovacuum_enabled = off, oids = false)");
    try run("CREATE TABLE ro3 (i INT) WITHOUT OIDS");
    try expect(options, "ro|{fillfactor=30,autovacuum_enabled=false,autovacuum_analyze_scale_factor=0.2};ro2|{autovacuum_enabled=true};ro3|NULL");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (fillfactor=2)", error.InvalidParameterValue, "value 2 out of bounds for option \"fillfactor\"", "Valid values are between \"10\" and \"100\".", options, "ro|{fillfactor=30,autovacuum_enabled=false,autovacuum_analyze_scale_factor=0.2};ro2|{autovacuum_enabled=true};ro3|NULL");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (autovacuum_analyze_scale_factor = -10.0)", error.InvalidParameterValue, "value -10.0 out of bounds for option \"autovacuum_analyze_scale_factor\"", "Valid values are between \"0.000000\" and \"100.000000\".", "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (not_existing_option=2)", error.InvalidParameterValue, "unrecognized parameter \"not_existing_option\"", null, "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (nsp.fillfactor=2)", error.InvalidParameterValue, "unrecognized parameter namespace \"nsp\"", null, "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (fillfactor='string')", error.InvalidParameterValue, "invalid value for integer option \"fillfactor\": string", null, "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (fillfactor)", error.InvalidParameterValue, "invalid value for integer option \"fillfactor\": true", null, "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (autovacuum_enabled=12)", error.InvalidParameterValue, "invalid value for boolean option \"autovacuum_enabled\": 12", null, "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (fillfactor=30, fillfactor=40)", error.InvalidParameterValue, "parameter \"fillfactor\" specified more than once", null, "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (oids = true)", error.UnsupportedStatement, "tables declared WITH OIDS are not supported", null, "SELECT COUNT(*) FROM ro", "0");
    try rejectsSaying("CREATE TABLE bad (i INT) WITH (toast.fillfactor = 50)", error.InvalidParameterValue, "unrecognized parameter \"fillfactor\"", null, "SELECT COUNT(*) FROM ro", "0");
    // ALTER TABLE keeps them, on the primary and on replay.
    try run("ALTER TABLE ro ADD COLUMN j INT");
    try sameState(&.{options});
    // KEY is an unreserved keyword: a column name.
    try run("CREATE TABLE kt (key INT, fruit TEXT)");
    try run("INSERT INTO kt (key, fruit) VALUES (1, 'apple')");
    try expect("SELECT key, kt.key + 1 FROM kt WHERE key = 1 ORDER BY key", "1|2");
    // INSERT count errors (42601) with PostgreSQL's words.
    try rejectsSaying("INSERT INTO kt (key, fruit) VALUES (1)", error.Syntax, "INSERT has more target columns than expressions", null, "SELECT COUNT(*) FROM kt", "1");
    try rejectsSaying("INSERT INTO kt (key) VALUES (1, 'x')", error.Syntax, "INSERT has more expressions than target columns", null, "SELECT COUNT(*) FROM kt", "1");
    try rejectsSaying("INSERT INTO kt VALUES (1, 'x', 3)", error.Syntax, "INSERT has more expressions than target columns", null, "SELECT COUNT(*) FROM kt", "1");
    try rejectsSaying("INSERT INTO kt VALUES (1, 'x'), (2)", error.Syntax, "VALUES lists must all be the same length", null, "SELECT COUNT(*) FROM kt", "1");
    try rejectsSaying("INSERT INTO kt (key, fruit) SELECT 1", error.Syntax, "INSERT has more target columns than expressions", null, "SELECT COUNT(*) FROM kt", "1");
    try rejectsSaying("UPDATE kt SET key = 1, key = 2", error.Syntax, "multiple assignments to same column \"key\"", null, "SELECT COUNT(*) FROM kt", "1");
    // A parenthesized query source.
    try affects("INSERT INTO kt (SELECT 2, 'pear')", 1, "");
    try affects("INSERT INTO kt ((SELECT 3, 'fig'))", 1, "");
    try expect("SELECT key, fruit FROM kt ORDER BY key", "1|apple;2|pear;3|fig");
    // RETURNING OLD / NEW (PostgreSQL 18).
    try affects("UPDATE kt SET key = key * 10 WHERE key < 3 RETURNING old.key, new.key, key, new.key - old.key", 2, "1|10|10|9;2|20|20|18");
    try affects("INSERT INTO kt VALUES (4, 'kiwi') RETURNING old.key, new.*", 1, "NULL|4|kiwi");
    try affects("DELETE FROM kt WHERE key = 4 RETURNING WITH (OLD AS o, NEW AS n) o.fruit, n.fruit, fruit", 1, "kiwi|NULL|kiwi");
    try rejectsSaying("INSERT INTO kt DEFAULT VALUES RETURNING WITH (old AS o, old AS p) *", error.Syntax, "OLD cannot be specified multiple times", null, "SELECT COUNT(*) FROM kt", "3");
    try rejectsSaying("INSERT INTO kt DEFAULT VALUES RETURNING WITH (new AS kt) *", error.DuplicateAlias, "table name \"kt\" specified more than once", null, "SELECT COUNT(*) FROM kt", "3");
    try rejectsSaying("UPDATE kt AS k SET key = 5 WHERE kt.key = 3", error.TableNotFound, "invalid reference to FROM-clause entry for table \"kt\"", null, "SELECT COUNT(*) FROM kt", "3");
    // Subscripted INSERT targets fold into one array per column.
    try run("CREATE TABLE ar (f1 INT, f2 INT[])");
    try affects("INSERT INTO ar (f2[1], f2[2]) VALUES (1, 2), (3, 4)", 2, "");
    try affects("INSERT INTO ar (f2[1], f2[2]) SELECT 7, 8", 1, "");
    try affects("INSERT INTO ar (f2[(SELECT 2)], f1, f2[1]) VALUES (10, 5, 9) RETURNING f1, f2", 1, "5|{9,10}");
    const arrays = "SELECT f1, f2 FROM ar ORDER BY f2[1]";
    try rejectsSaying("INSERT INTO ar (f2[1], f2[2]) VALUES (1, DEFAULT)", error.UnsupportedStatement, "cannot set an array element to DEFAULT", null, arrays, "NULL|{1,2};NULL|{3,4};NULL|{7,8};5|{9,10}");
    try rejectsSaying("INSERT INTO ar (f2, f2[1]) VALUES ('{1}', 2)", error.Syntax, "multiple assignments to same column \"f2\"", null, arrays, "NULL|{1,2};NULL|{3,4};NULL|{7,8};5|{9,10}");
    // Composite field targets: INSERT folds them over NULL, UPDATE over
    // the column's value; a target qualified by the table name is no column.
    try run("CREATE TYPE cpair AS (a INT, b TEXT)");
    try run("CREATE TABLE cf (id INT, c cpair, cs cpair[])");
    try affects("INSERT INTO cf (id, c.a, c.b) VALUES (1, 5, 'x')", 1, "");
    try affects("INSERT INTO cf (id, cs[1].a, c.b) VALUES (2, 7, 'z')", 1, "");
    try affects("UPDATE cf SET c.b = 'y' WHERE id = 1", 1, "");
    const fields = "SELECT id, (c).a, (c).b, (cs[1]).a FROM cf ORDER BY id";
    try rejectsSaying("UPDATE cf SET cf.id = 3", error.ColumnNotFound, "column \"cf\" of relation \"cf\" does not exist", null, fields, "1|5|y|NULL;2|NULL|z|7");
    try rejectsSaying("INSERT INTO cf (id, c.a) VALUES (3, DEFAULT)", error.UnsupportedStatement, "cannot set a subfield to DEFAULT", null, fields, "1|5|y|NULL;2|NULL|z|7");
    // A field step then a subscript, twice on one column.
    try run("CREATE TYPE cnest AS (n INT, tags TEXT[])");
    try run("CREATE TABLE cn (c cnest)");
    try affects("INSERT INTO cn (c.tags[1], c.tags[2]) VALUES ('p', 'q') RETURNING (c).tags", 1, "{p,q}");
    // RETURNING (new).* expands the row image's fields.
    try affects("UPDATE cf SET id = 4 WHERE id = 2 RETURNING (old).id, (new).*", 1, "2|4|(,z)|{\"(7,)\"}");
    // ON CONFLICT inference and MERGE: PostgreSQL's messages.
    try run("CREATE TABLE oc (k INT, v TEXT)");
    const oc = "SELECT k, v FROM oc ORDER BY k";
    try rejectsSaying("INSERT INTO oc VALUES (1, 'a') ON CONFLICT (k) DO NOTHING", error.InvalidColumnReference, "there is no unique or exclusion constraint matching the ON CONFLICT specification", null, oc, "");
    try rejectsSaying("INSERT INTO oc VALUES (1, 'a') ON CONFLICT (kk) DO NOTHING", error.ColumnNotFound, "column \"kk\" does not exist", null, oc, "");
    try rejectsSaying("INSERT INTO oc VALUES (1, 'a') ON CONFLICT DO UPDATE SET v = 'b'", error.Syntax, "ON CONFLICT DO UPDATE requires inference specification or constraint name", null, oc, "");
    try affects("INSERT INTO oc VALUES (1, 'a')", 1, "");
    try rejectsSaying("MERGE INTO oc t USING (VALUES (1), (1)) s(k) ON t.k = s.k WHEN MATCHED THEN UPDATE SET v = 'x'", error.CardinalityViolation, "MERGE command cannot affect row a second time", null, oc, "1|a");
    try rejectsSaying("MERGE INTO oc t USING (VALUES (1)) s(k) ON t.k = s.k WHEN MATCHED THEN DELETE WHEN MATCHED AND t.v = 'a' THEN DELETE", error.Syntax, "unreachable WHEN clause specified after unconditional WHEN clause", null, oc, "1|a");
    try sameState(&.{ options, "SELECT key, fruit FROM kt ORDER BY key", arrays, fields, oc, "SELECT c FROM cn" });
}

// ---- round 2 partitioning lane: key shapes, hash routing, bounds, errors,
// ---- partition information functions, TRUNCATE foreign keys

const Notices = struct {
    text: [512]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Notices) []const u8 {
        return self.text[0..self.len];
    }
};
var partition_notices: Notices = .{};

fn noticeSink(context: ?*anyopaque, _: []const u8, message: []const u8) void {
    const sink: *Notices = @ptrCast(@alignCast(context.?));
    if (sink.len != 0 and sink.len < sink.text.len) {
        sink.text[sink.len] = ';';
        sink.len += 1;
    }
    const take = @min(message.len, sink.text.len - sink.len);
    @memcpy(sink.text[sink.len..][0..take], message[0..take]);
    sink.len += take;
}

fn noShow(_: ?*anyopaque, _: []const u8, _: []u8) ?usize {
    return null;
}

fn noSet(_: ?*anyopaque, _: []const u8, _: []const u8, _: bool, _: bool) sql.Error!bool {
    return false;
}

/// As `rejectsSaying`, with the HINT too.
fn rejectsHinting(source: []const u8, wanted: anyerror, message: []const u8, detail: ?[]const u8, hint: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err) orelse return error.DdlDmlContractFailed;
        try same(report.text(.message), message);
        if (detail) |text| try same(report.text(.detail), text);
        try same(report.text(.hint), hint);
    }
}

fn partitionShapes() !void {
    reset();
    // Multi-column RANGE with MINVALUE / MAXVALUE; routing compares the
    // columns in order (partition_rbound_datum_cmp).
    try run("CREATE TABLE mr (a INT, b INT, v TEXT) PARTITION BY RANGE (a, b)");
    try run("CREATE TABLE mr1 PARTITION OF mr FOR VALUES FROM (MINVALUE, MINVALUE) TO (1, 10)");
    try run("CREATE TABLE mr2 PARTITION OF mr FOR VALUES FROM (1, 10) TO (1, MAXVALUE)");
    try run("CREATE TABLE mr3 PARTITION OF mr FOR VALUES FROM (2, MINVALUE) TO (MAXVALUE, MAXVALUE)");
    try run("INSERT INTO mr VALUES (0, 99, 'a'), (1, 9, 'b'), (1, 10, 'c'), (1, 1000, 'd'), (2, -5, 'e')");
    try expect("SELECT tableoid::regclass::text, v FROM mr ORDER BY v", "mr1|a;mr1|b;mr2|c;mr2|d;mr3|e");
    try expect("SELECT pg_get_expr(relpartbound, oid) FROM pg_class WHERE relname = 'mr2'", "FOR VALUES FROM (1, 10) TO (1, MAXVALUE)");
    try expect("SELECT pg_get_partkeydef('mr'::regclass)", "RANGE (a, b)");
    try expect("SELECT partstrat, partnatts, partattrs::text FROM pg_partitioned_table WHERE partrelid = 'mr'::regclass", "r|2|{1,2}");
    // A key outside every bound: PostgreSQL's message and DETAIL.
    try rejectsSaying("INSERT INTO mr VALUES (NULL, 1, 'x')", error.CheckViolation, "no partition of relation \"mr\" found for row", "Partition key of the failing row contains (a, b) = (null, 1).", "SELECT COUNT(*) FROM mr", "5");
    try rejectsSaying("INSERT INTO mr1 VALUES (5, 5, 'x')", error.CheckViolation, "new row for relation \"mr1\" violates partition constraint", "Failing row contains (5, 5, x).", "SELECT COUNT(*) FROM mr", "5");
    // Overlap (42P17) names the partition, an empty range has DETAIL.
    try rejectsSaying("CREATE TABLE mr4 PARTITION OF mr FOR VALUES FROM (1, 50) TO (1, 60)", error.InvalidObjectDefinition, "partition \"mr4\" would overlap partition \"mr2\"", null, "SELECT COUNT(*) FROM pg_inherits", "3");
    try rejectsSaying("CREATE TABLE mr4 PARTITION OF mr FOR VALUES FROM (1, 2) TO (1, 1)", error.InvalidObjectDefinition, "empty range bound specified for partition \"mr4\"", "Specified lower bound (1, 2) is greater than or equal to upper bound (1, 1).", "SELECT COUNT(*) FROM pg_inherits", "3");
    try rejectsSaying("CREATE TABLE mr4 PARTITION OF mr FOR VALUES FROM (1) TO (2)", error.InvalidTableDefinition, "FROM must specify exactly one value per partitioning column", null, "SELECT COUNT(*) FROM pg_inherits", "3");
    try rejectsSaying("CREATE TABLE mr4 PARTITION OF mr FOR VALUES FROM (MAXVALUE, 1) TO (MAXVALUE, 2)", error.InvalidTableDefinition, "every bound following MAXVALUE must also be MAXVALUE", null, "SELECT COUNT(*) FROM pg_inherits", "3");
    // LIST takes one column (42P17); a missing key column is 42703.
    try rejectsSaying("CREATE TABLE ml (a INT, b INT) PARTITION BY LIST (a, b)", error.InvalidObjectDefinition, "cannot use \"list\" partition strategy with more than one column", null, "SELECT COUNT(*) FROM pg_partitioned_table", "1");
    try rejectsSaying("CREATE TABLE ml (a INT) PARTITION BY LIST (z)", error.ColumnNotFound, "column \"z\" named in partition key does not exist", null, "SELECT COUNT(*) FROM pg_partitioned_table", "1");

    // Expression keys: routed through the key program, shown deparsed.
    try run("CREATE TABLE me (a INT, b TEXT) PARTITION BY RANGE ((a + 1), lower(b))");
    try run("CREATE TABLE me1 PARTITION OF me FOR VALUES FROM (MINVALUE, MINVALUE) TO (10, 'm')");
    try run("CREATE TABLE me2 PARTITION OF me FOR VALUES FROM (10, 'm') TO (MAXVALUE, MAXVALUE)");
    try run("INSERT INTO me VALUES (8, 'Zed'), (9, 'Abe'), (9, 'Nod')");
    try expect("SELECT tableoid::regclass::text, b FROM me ORDER BY b", "me1|Abe;me2|Nod;me1|Zed");
    try expect("SELECT pg_get_partkeydef('me'::regclass)", "RANGE (((a + 1)), lower(b))");
    try expect("SELECT partattrs::text FROM pg_partitioned_table WHERE partrelid = 'me'::regclass", "{0,0}");
    try expect("SELECT pg_get_partition_constraintdef('me2'::regclass)", "(((a + 1) IS NOT NULL) AND (lower(b) IS NOT NULL) AND (((a + 1) > 10) OR (((a + 1) = 10) AND (lower(b) >= 'm'::text))))");
    try rejectsSaying("ALTER TABLE me DROP COLUMN a", error.InvalidTableDefinition, "cannot drop column \"a\" because it is part of the partition key of relation \"me\"", null, "SELECT COUNT(*) FROM me", "3");
    try rejectsSaying("CREATE TABLE mx (a INT) PARTITION BY RANGE (random())", error.InvalidObjectDefinition, "functions in partition key expression must be marked IMMUTABLE", null, "SELECT COUNT(*) FROM pg_partitioned_table", "2");
    try rejectsSaying("CREATE TABLE mx (a INT) PARTITION BY RANGE ((1))", error.InvalidObjectDefinition, "cannot use constant expression as partition key", null, "SELECT COUNT(*) FROM pg_partitioned_table", "2");

    // HASH: PostgreSQL's hash_uint32_extended with the partition seed
    // routes int4 keys (0 and 1 to remainder 0, 3 and 5 to 1, 2 to 2,
    // 4 and 6 to 3 for modulus 4).
    try run("CREATE TABLE mh (a INT, v TEXT) PARTITION BY HASH (a)");
    try run("CREATE TABLE mh0 PARTITION OF mh FOR VALUES WITH (MODULUS 4, REMAINDER 0)");
    try run("CREATE TABLE mh1 PARTITION OF mh FOR VALUES WITH (MODULUS 4, REMAINDER 1)");
    try run("CREATE TABLE mh2 PARTITION OF mh FOR VALUES WITH (MODULUS 4, REMAINDER 2)");
    try rejectsSaying("INSERT INTO mh VALUES (4, 'x')", error.CheckViolation, "no partition of relation \"mh\" found for row", "Partition key of the failing row contains (a) = (4).", "SELECT COUNT(*) FROM mh", "0");
    try run("CREATE TABLE mh3 PARTITION OF mh FOR VALUES WITH (MODULUS 4, REMAINDER 3)");
    try run("INSERT INTO mh VALUES (0, 'a'), (1, 'b'), (2, 'c'), (3, 'd'), (4, 'e'), (5, 'f'), (6, 'g')");
    try expect("SELECT tableoid::regclass::text, string_agg(v, '' ORDER BY v) FROM mh GROUP BY 1 ORDER BY 1", "mh0|ab;mh1|df;mh2|c;mh3|eg");
    try expect("SELECT pg_get_expr(relpartbound, oid) FROM pg_class WHERE relname = 'mh3'", "FOR VALUES WITH (modulus 4, remainder 3)");
    try expect("SELECT partstrat FROM pg_partitioned_table WHERE partrelid = 'mh'::regclass", "h");
    try rejectsSaying("CREATE TABLE mh4 PARTITION OF mh FOR VALUES WITH (MODULUS 4, REMAINDER 3)", error.InvalidObjectDefinition, "partition \"mh4\" would overlap partition \"mh3\"", null, "SELECT COUNT(*) FROM mh", "7");
    try rejectsSaying("CREATE TABLE mh4 PARTITION OF mh FOR VALUES WITH (MODULUS 0, REMAINDER 0)", error.InvalidTableDefinition, "modulus for hash partition must be an integer value greater than zero", null, "SELECT COUNT(*) FROM mh", "7");
    try rejectsSaying("CREATE TABLE mh4 PARTITION OF mh FOR VALUES WITH (MODULUS 4, REMAINDER 4)", error.InvalidTableDefinition, "remainder for hash partition must be less than modulus", null, "SELECT COUNT(*) FROM mh", "7");
    try rejectsSaying("CREATE TABLE mh4 PARTITION OF mh DEFAULT", error.InvalidTableDefinition, "a hash-partitioned table may not have a default partition", null, "SELECT COUNT(*) FROM mh", "7");
    try rejectsSaying("CREATE TABLE mh4 PARTITION OF mh FOR VALUES IN (1)", error.InvalidTableDefinition, "invalid bound specification for a hash partition", null, "SELECT COUNT(*) FROM mh", "7");

    try expect("SELECT pg_get_partition_constraintdef('mr2'::regclass)", "((a IS NOT NULL) AND (b IS NOT NULL) AND (a = 1) AND (b >= 10))");
    try sameState(&.{ "SELECT tableoid::regclass::text, v FROM mr ORDER BY v", "SELECT tableoid::regclass::text, b FROM me ORDER BY b", "SELECT tableoid::regclass::text, v FROM mh ORDER BY v" });
}

fn partitionTrees() !void {
    reset();
    // Sub-partitioning: rows route through both levels; the tree and root
    // functions walk it.
    try run("CREATE TABLE ms (a INT, b INT) PARTITION BY RANGE (a)");
    try run("CREATE TABLE ms1 PARTITION OF ms FOR VALUES FROM (0) TO (10) PARTITION BY LIST (b)");
    try run("CREATE TABLE ms11 PARTITION OF ms1 FOR VALUES IN (1)");
    try run("CREATE TABLE ms12 PARTITION OF ms1 DEFAULT");
    try run("CREATE TABLE ms2 PARTITION OF ms FOR VALUES FROM (10) TO (20)");
    try run("INSERT INTO ms VALUES (1, 1), (2, 2), (15, 1)");
    try expect("SELECT tableoid::regclass::text, a FROM ms ORDER BY a", "ms11|1;ms12|2;ms2|15");
    try expect("SELECT relid::text, parentrelid::text, isleaf, level FROM pg_partition_tree('ms') ORDER BY level, relid::text", "ms|NULL|f|0;ms1|ms|f|1;ms2|ms|t|1;ms11|ms1|t|2;ms12|ms1|t|2");
    try expect("SELECT relid::text FROM pg_partition_tree('ms1') ORDER BY 1", "ms1;ms11;ms12");
    try expect("SELECT pg_partition_root('ms11')::text, pg_partition_root('ms')::text, pg_partition_root(NULL) IS NULL", "ms|ms|t");
    try expect("SELECT relid::text FROM pg_partition_ancestors('ms11')", "ms11;ms1;ms");
    try expect("SELECT COUNT(*) FROM pg_partition_tree('ms2'::regclass::oid::int)", "1");
    try expect("SELECT pg_get_partition_constraintdef('ms11'::regclass)", "((a IS NOT NULL) AND (a >= 0) AND (a < 10) AND (b IS NOT NULL) AND (b = 1))");
    try expect("SELECT pg_get_partition_constraintdef('ms12'::regclass)", "((a IS NOT NULL) AND (a >= 0) AND (a < 10) AND (NOT ((b IS NOT NULL) AND (b = 1))))");
    try expect("SELECT pg_get_partition_constraintdef('ms'::regclass) IS NULL", "t");
    // DETACH ... CONCURRENTLY with a DEFAULT partition (55000).
    try rejectsSaying("ALTER TABLE ms1 DETACH PARTITION ms11 CONCURRENTLY", error.ObjectNotInPrerequisiteState, "cannot detach partitions concurrently when a default partition exists", null, "SELECT COUNT(*) FROM ms", "3");
    try sameState(&.{"SELECT tableoid::regclass::text, a FROM ms ORDER BY a"});
}

fn truncateForeignKeys() !void {
    reset();
    try run("CREATE TABLE ta (id INT PRIMARY KEY)");
    try run("CREATE TABLE tb (a INT REFERENCES ta)");
    try run("CREATE TABLE tc2 (id INT PRIMARY KEY)");
    try run("CREATE TABLE td (a INT REFERENCES tc2)");
    try run("CREATE TABLE te (a INT REFERENCES ta, b INT REFERENCES tc2)");
    try run("INSERT INTO ta VALUES (1)");
    try run("INSERT INTO tb VALUES (1)");
    const hint = "Truncate table \"tb\" at the same time, or use TRUNCATE ... CASCADE.";
    try rejectsHinting("TRUNCATE ta", error.UnsupportedStatement, "cannot truncate a table referenced in a foreign key constraint", "Table \"tb\" references \"ta\".", hint);
    try rejectsHinting("TRUNCATE ta, tb", error.UnsupportedStatement, "cannot truncate a table referenced in a foreign key constraint", "Table \"te\" references \"ta\".", "Truncate table \"te\" at the same time, or use TRUNCATE ... CASCADE.");
    try rejectsHinting("TRUNCATE ta RESTRICT", error.UnsupportedStatement, "cannot truncate a table referenced in a foreign key constraint", "Table \"tb\" references \"ta\".", hint);
    try run("TRUNCATE ta, tb, te");
    // CASCADE: each round in OID order, a NOTICE per added table.
    try run("ALTER TABLE ta ADD FOREIGN KEY (id) REFERENCES tc2");
    try run("INSERT INTO tc2 VALUES (1)");
    try run("INSERT INTO ta VALUES (1)");
    try run("INSERT INTO tb VALUES (1)");
    try run("INSERT INTO td VALUES (1)");
    partition_notices = .{};
    db.settings_provider = .{ .context = &partition_notices, .show = noShow, .set = noSet, .notice = noticeSink };
    defer db.settings_provider = null;
    try run("TRUNCATE tc2 CASCADE");
    try same(partition_notices.slice(), "truncate cascades to table \"ta\";truncate cascades to table \"td\";truncate cascades to table \"te\";truncate cascades to table \"tb\"");
    try expect("SELECT (SELECT COUNT(*) FROM ta) + (SELECT COUNT(*) FROM tb) + (SELECT COUNT(*) FROM tc2) + (SELECT COUNT(*) FROM td)", "0");
    // ONLY on a partitioned table: message and HINT.
    try run("CREATE TABLE tp2 (k INT) PARTITION BY LIST (k)");
    try rejectsHinting("TRUNCATE ONLY tp2", error.WrongObjectType, "cannot truncate only a partitioned table", null, "Do not specify the ONLY keyword, or use TRUNCATE ONLY on the partitions directly.");
    try sameState(&.{"SELECT COUNT(*) FROM ta"});
}

fn partitionIndexes() !void {
    reset();
    try run("CREATE TABLE ix (a INT, b INT) PARTITION BY RANGE (a)");
    try run("CREATE TABLE ix1 PARTITION OF ix FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE ix2 PARTITION OF ix FOR VALUES FROM (10) TO (20) PARTITION BY LIST (b)");
    try run("CREATE TABLE ix21 PARTITION OF ix2 FOR VALUES IN (1)");
    // CREATE INDEX on a partitioned table reaches every partition, each
    // index named after its table; a later partition gets one too.
    try run("CREATE INDEX ix_b ON ix (b)");
    try run("CREATE TABLE ix3 PARTITION OF ix FOR VALUES FROM (20) TO (30)");
    const names = "SELECT indexrelid::regclass::text FROM pg_index WHERE indrelid::regclass::text LIKE 'ix%' ORDER BY 1";
    try expect(names, "ix1_b_idx;ix21_b_idx;ix2_b_idx;ix3_b_idx;ix_b");
    // A partition's equivalent index is kept, not doubled.
    try run("CREATE INDEX ix_ab ON ONLY ix (a, b)");
    try run("CREATE INDEX ix1_own ON ix1 (b, a)");
    try expect("SELECT COUNT(*) FROM pg_index WHERE indrelid = 'ix1'::regclass", "2");
    // UNIQUE must cover the partition key; CONCURRENTLY is refused.
    try rejectsSaying("CREATE UNIQUE INDEX ix_u ON ix (b)", error.UnsupportedStatement, "unique constraint on partitioned table must include all partitioning columns", "UNIQUE constraint on table \"ix\" lacks column \"a\" which is part of the partition key.", names, "ix1_b_idx;ix1_own;ix21_b_idx;ix2_b_idx;ix3_b_idx;ix_ab;ix_b");
    try rejectsSaying("CREATE INDEX CONCURRENTLY ix_c ON ix (a)", error.UnsupportedStatement, "cannot create index on partitioned table \"ix\" concurrently", null, names, "ix1_b_idx;ix1_own;ix21_b_idx;ix2_b_idx;ix3_b_idx;ix_ab;ix_b");
    try run("INSERT INTO ix VALUES (1, 1), (15, 1), (25, 2)");
    try expect("SELECT a FROM ix WHERE b = 1 ORDER BY a", "1;15");
    try sameState(&.{ names, "SELECT a, b FROM ix ORDER BY a" });
    // Any access method recurses (indexing.out: brin on a partitioned
    // table); a btree of the partition is no equivalent; DROP takes all.
    try run("CREATE INDEX ix_brin ON ix USING brin (b)");
    try expect("SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam WHERE a.amname = 'brin'", "5");
    try run("DROP INDEX ix_brin");
    try expect("SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam WHERE a.amname = 'brin'", "0");
}

/// PARTITION OF's `column PRIMARY KEY` option (indexing.out): the
/// partition's own key, or 42P16 under a parent that has one.
fn partitionPrimaryKeyOption() !void {
    reset();
    try run("CREATE TABLE pkp (a INT PRIMARY KEY, b INT) PARTITION BY RANGE (a)");
    try rejectsSaying("CREATE TABLE pkp1 PARTITION OF pkp (b PRIMARY KEY) FOR VALUES FROM (0) TO (100)", error.InvalidTableDefinition, "multiple primary keys for table \"pkp1\" are not allowed", null, "SELECT count(*) FROM pg_class WHERE relname = 'pkp1'", "0");
    try run("CREATE TABLE pkq (a INT) PARTITION BY RANGE (a)");
    try run("CREATE TABLE pkq1 PARTITION OF pkq (a PRIMARY KEY) FOR VALUES FROM (0) TO (100)");
    try expect("SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'pkq1'::regclass AND contype = 'p'", "pkq1_pkey|PRIMARY KEY (a)");
}

/// satisfies_hash_partition (partbounds.c): argument checks in
/// PostgreSQL's order and wording, VARIADIC arrays, and agreement with the
/// routing of rows into hash partitions.
fn satisfiesHashPartition() !void {
    reset();
    try run("CREATE TABLE sh (a INT, b TEXT) PARTITION BY HASH (a, b)");
    try run("CREATE TABLE sh0 PARTITION OF sh FOR VALUES WITH (MODULUS 2, REMAINDER 0)");
    try run("CREATE TABLE sh1 PARTITION OF sh FOR VALUES WITH (MODULUS 2, REMAINDER 1)");
    try run("CREATE TABLE si (a INT, b INT) PARTITION BY HASH (a, b)");
    try run("CREATE TABLE sr (a INT) PARTITION BY RANGE (a)");
    const probe = "SELECT COUNT(*) FROM sh";
    try rejectsSaying("SELECT satisfies_hash_partition(0, 4, 0, NULL)", error.InternalError, "could not open relation with OID 0", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('sr'::regclass, 4, 0, NULL)", error.InvalidParameterValue, "\"sr\" is not a hash partitioned table", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('sh0'::regclass, 4, 0, NULL)", error.InvalidParameterValue, "\"sh0\" is not a hash partitioned table", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('sh'::regclass, 0, 0, NULL)", error.InvalidParameterValue, "modulus for hash partition must be an integer value greater than zero", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('sh'::regclass, 1, -1, NULL)", error.InvalidParameterValue, "remainder for hash partition must be an integer value greater than or equal to zero", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('sh'::regclass, 1, 1, NULL)", error.InvalidParameterValue, "remainder for hash partition must be less than modulus", null, probe, "0");
    try expect("SELECT satisfies_hash_partition('sh'::regclass, NULL, 0, NULL)", "f");
    try expect("SELECT satisfies_hash_partition('sh'::regclass, 4, NULL, NULL)", "f");
    try expect("SELECT satisfies_hash_partition('sh'::regclass, 4, 0, VARIADIC NULL::int[])", "f");
    try rejectsSaying("SELECT satisfies_hash_partition('sh'::regclass, 4, 0, NULL::int, NULL::text, NULL::json)", error.InvalidParameterValue, "number of partitioning columns (2) does not match number of partition keys provided (3)", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('sh'::regclass, 2, 1, NULL::int, NULL::int)", error.InvalidParameterValue, "column 2 of the partition key has type text, but supplied value is of type integer", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('sh'::regclass, 2, 1, VARIADIC ARRAY[1,2]::int[])", error.InvalidParameterValue, "column 2 of the partition key has type \"text\", but supplied value is of type \"integer\"", null, probe, "0");
    try rejectsSaying("SELECT satisfies_hash_partition('si'::regclass, 4, 0, VARIADIC ARRAY[]::int[])", error.InvalidParameterValue, "number of partitioning columns (2) does not match number of partition keys provided (0)", null, probe, "0");
    // Every row lands in the partition whose remainder the function
    // accepts, and in no other.
    try run("INSERT INTO sh SELECT g, 'v' || g FROM generate_series(1, 20) g");
    try expect("SELECT COUNT(*) > 0 FROM sh0", "t");
    try expect("SELECT COUNT(*) > 0 FROM sh1", "t");
    try expect("SELECT COUNT(*) FROM sh0 WHERE NOT satisfies_hash_partition('sh'::regclass, 2, 0, a, b) OR satisfies_hash_partition('sh'::regclass, 2, 1, a, b)", "0");
    try expect("SELECT COUNT(*) FROM sh1 WHERE NOT satisfies_hash_partition('sh'::regclass, 2, 1, a, b)", "0");
    try expect("SELECT satisfies_hash_partition('si'::regclass, 4, 0, VARIADIC ARRAY[0, 0]) = satisfies_hash_partition('si'::regclass, 4, 0, 0, 0)", "t");
}

/// A user hash operator class on a partition key (test_setup.sql's
/// part_test_int4_ops / part_test_text_ops): its extended hash function
/// (support 2, called with the partition seed) hashes the key, for routing
/// and satisfies_hash_partition alike (hash_part.out, insert.out).
fn userHashOpclassPartition() !void {
    reset();
    try run("CREATE FUNCTION part_hashint4_noop(value int4, seed int8) RETURNS int8 AS $$ SELECT value + seed $$ LANGUAGE sql STRICT IMMUTABLE");
    try run("CREATE OPERATOR CLASS part_test_int4_ops FOR TYPE int4 USING hash AS OPERATOR 1 =, FUNCTION 2 part_hashint4_noop(int4, int8)");
    try run("CREATE FUNCTION part_hashtext_length(value text, seed int8) RETURNS int8 AS $$ SELECT length(coalesce(value, ''))::int8 $$ LANGUAGE sql STRICT IMMUTABLE");
    try run("CREATE OPERATOR CLASS part_test_text_ops FOR TYPE text USING hash AS OPERATOR 1 =, FUNCTION 2 part_hashtext_length(text, int8)");
    try run("CREATE TABLE mchash (a int, b text) PARTITION BY HASH (a part_test_int4_ops, b part_test_text_ops)");
    try expect("SELECT satisfies_hash_partition('mchash'::regclass, 4, 0, 0, ''::text)", "f");
    try expect("SELECT satisfies_hash_partition('mchash'::regclass, 4, 0, 2, ''::text)", "t");
    try expect("SELECT pg_get_partkeydef('mchash'::regclass)", "HASH (a part_test_int4_ops, b part_test_text_ops)");
    try run("CREATE TABLE mcinthash (a int, b int) PARTITION BY HASH (a part_test_int4_ops, b part_test_int4_ops)");
    try expect("SELECT satisfies_hash_partition('mcinthash'::regclass, 4, 0, VARIADIC ARRAY[0, 0])", "f");
    try expect("SELECT satisfies_hash_partition('mcinthash'::regclass, 4, 0, VARIADIC ARRAY[0, 1])", "t");
    try rejectsSaying("CREATE TABLE hbad (a int) PARTITION BY HASH (a part_test_text_ops)", error.TypeMismatch, "operator class \"part_test_text_ops\" does not accept data type integer", null, "SELECT COUNT(*) FROM pg_class WHERE relname = 'hbad'", "0");
    try rejectsSaying("CREATE TABLE hbad (a int) PARTITION BY HASH (a no_such_ops)", error.UndefinedObject, "operator class \"no_such_ops\" does not exist for access method \"hash\"", null, "SELECT COUNT(*) FROM pg_class WHERE relname = 'hbad'", "0");
    // insert.out: with part_test_int4_ops a value's remainder is its own.
    try run("CREATE TABLE hp (a int) PARTITION BY HASH (a part_test_int4_ops)");
    try run("CREATE TABLE hp0 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 0)");
    try run("CREATE TABLE hp1 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 1)");
    try run("CREATE TABLE hp2 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 2)");
    try run("CREATE TABLE hp3 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 3)");
    try run("INSERT INTO hp SELECT generate_series(1, 10)");
    try expect("SELECT tableoid::regclass::text, string_agg(a::text, ',' ORDER BY a) FROM hp GROUP BY 1 ORDER BY 1", "hp0|4,8;hp1|1,5,9;hp2|2,6,10;hp3|3,7");
    try rejectsSaying("INSERT INTO hp0 VALUES (11)", error.CheckViolation, "new row for relation \"hp0\" violates partition constraint", null, "SELECT COUNT(*) FROM hp", "10");
    try run("INSERT INTO hp3 VALUES (11)");
    try expect("SELECT COUNT(*) FROM hp WHERE a = 11", "1");
    // create_function_sql.sql: the hash function is called by the engine,
    // so its error names it and its statement.
    try run("CREATE FUNCTION part_hashint4_error(value int4, seed int8) RETURNS int8 LANGUAGE sql STRICT IMMUTABLE AS $$ SELECT value + seed + random()::int/0 $$");
    try run("CREATE OPERATOR CLASS part_bad_ops FOR TYPE int4 USING hash AS FUNCTION 2 part_hashint4_error(int4, int8)");
    try run("CREATE TABLE hpbad (i int) PARTITION BY HASH (i part_bad_ops)");
    try run("CREATE TABLE hpbad1 PARTITION OF hpbad FOR VALUES WITH (MODULUS 4, REMAINDER 0)");
    for (0..2) |_| {
        // The protocol adds the message; the report holds the context until
        // the next statement.
        var result: DB.Result = .{};
        var used: usize = 0;
        if (db.executeChanges("INSERT INTO hpbad VALUES (1)", &result, &record, &used, null, null)) |_| return error.InvalidStatementAccepted else |err| {
            try check(err == error.DivisionByZero);
            const report = db.errorReport(err) orelse return error.DdlDmlContractFailed;
            try same(report.text(.message), "");
            try same(report.text(.context), "SQL function \"part_hashint4_error\" statement 1");
        }
        try expect("SELECT COUNT(*) FROM hpbad", "0");
    }
    try run("DROP TABLE hpbad");
    try run("DROP OPERATOR CLASS part_bad_ops USING hash");
    try run("DROP FUNCTION part_hashint4_error(int4, int8)");
    // DefineOpClass: the items are the family's pg_amop / pg_amproc rows;
    // DROP OPERATOR CLASS takes them and leaves the family.
    try expect("SELECT p.amprocnum, p.amproc::regproc::text FROM pg_amproc p JOIN pg_opclass c ON c.opcfamily = p.amprocfamily WHERE c.opcname = 'part_test_int4_ops'", "2|part_hashint4_noop");
    try expect("SELECT COUNT(*) FROM pg_amop p JOIN pg_opclass c ON c.opcfamily = p.amopfamily WHERE c.opcname = 'part_test_int4_ops' AND p.amopstrategy = 1", "1");
    try run("DROP TABLE hp");
    try run("DROP TABLE mchash");
    try run("DROP TABLE mcinthash");
    try run("DROP OPERATOR CLASS part_test_int4_ops USING hash");
    try expect("SELECT COUNT(*) FROM pg_amproc p JOIN pg_opfamily f ON f.oid = p.amprocfamily WHERE f.opfname = 'part_test_int4_ops'", "0");
    try expect("SELECT COUNT(*) FROM pg_opfamily WHERE opfname = 'part_test_int4_ops'", "1");
}

/// Foreign keys to a partitioned table (CloneFkReferenced): a key is found
/// in whichever leaf holds it, deleting it there runs the action, and
/// TRUNCATE of a partition reaches the referencing tables.
/// Referential actions on a partitioned referencing table run through it
/// (RI_FKey_setdefault's UPDATE names the constraint's table): SET DEFAULT
/// takes its defaults, and a new row leaving its partition moves. A key of a
/// partitioned table reports the partition and the constraint's clone for
/// it, numbered depth-first (foreign_key.out; round 15 ddl).
fn partitionedReferentialActions() !void {
    reset();
    try run("CREATE TABLE ap (a int, b int, PRIMARY KEY (a, b))");
    try run("CREATE TABLE af (a int DEFAULT 2501, b int DEFAULT 142857) PARTITION BY LIST (a)");
    try run("CREATE TABLE af1 PARTITION OF af FOR VALUES IN (NULL, 500)");
    try run("CREATE TABLE af3 (a int, b int)");
    try run("ALTER TABLE af ATTACH PARTITION af3 FOR VALUES IN (2501, 2502)");
    try run("ALTER TABLE af ADD FOREIGN KEY (a, b) REFERENCES ap ON DELETE SET NULL ON UPDATE SET NULL");
    try run("INSERT INTO ap VALUES (2502, 2503)");
    try run("INSERT INTO af3 VALUES (2502, 2503)");
    try run("UPDATE ap SET a = a + 1 WHERE a = 2502");
    try expect("SELECT tableoid::regclass::text, a, b FROM af", "af1|NULL|NULL");
    try run("ALTER TABLE af DROP CONSTRAINT af_a_b_fkey");
    try run("ALTER TABLE af ADD FOREIGN KEY (a, b) REFERENCES ap ON DELETE SET DEFAULT ON UPDATE SET DEFAULT");
    try run("INSERT INTO ap VALUES (2502, 2503)");
    try run("INSERT INTO af3 VALUES (2502, 2503)");
    try rejectsSaying("UPDATE ap SET a = 1500 WHERE a = 2502", error.ForeignKeyViolation, "insert or update on table \"af3\" violates foreign key constraint \"af_a_b_fkey\"", "Key (a, b)=(2501, 142857) is not present in table \"ap\".", "SELECT a FROM ap ORDER BY a", "2502;2503");
    try run("INSERT INTO ap VALUES (2501, 142857)");
    try run("UPDATE ap SET a = 1500 WHERE a = 2502");
    try expect("SELECT tableoid::regclass::text, a, b FROM af WHERE b = 142857", "af3|2501|142857");
    try run("CREATE TABLE cp (a int PRIMARY KEY) PARTITION BY RANGE (a)");
    try run("CREATE TABLE cp1 PARTITION OF cp FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE cp2 PARTITION OF cp FOR VALUES FROM (10) TO (20) PARTITION BY RANGE (a)");
    try run("CREATE TABLE cp21 PARTITION OF cp2 FOR VALUES FROM (10) TO (20)");
    try run("CREATE TABLE cf (a int REFERENCES cp)");
    try run("CREATE TABLE cp3 PARTITION OF cp FOR VALUES FROM (20) TO (30)");
    try run("INSERT INTO cp VALUES (1), (11), (21)");
    try run("INSERT INTO cf VALUES (1), (11), (21)");
    try rejectsSaying("DELETE FROM cp WHERE a = 1", error.ForeignKeyViolation, "update or delete on table \"cp1\" violates foreign key constraint \"cf_a_fkey_1\" on table \"cf\"", "Key (a)=(1) is still referenced from table \"cf\".", "SELECT count(*) FROM cp", "3");
    try rejectsSaying("DELETE FROM cp WHERE a = 11", error.ForeignKeyViolation, "update or delete on table \"cp21\" violates foreign key constraint \"cf_a_fkey_3\" on table \"cf\"", "Key (a)=(11) is still referenced from table \"cf\".", "SELECT count(*) FROM cp", "3");
    try rejectsSaying("UPDATE cp SET a = 22 WHERE a = 21", error.ForeignKeyViolation, "update or delete on table \"cp3\" violates foreign key constraint \"cf_a_fkey_4\" on table \"cf\"", "Key (a)=(21) is still referenced from table \"cf\".", "SELECT count(*) FROM cp", "3");
    try sameState(&.{ "SELECT tableoid::regclass::text, a, b FROM af ORDER BY a, b", "SELECT a, b FROM ap ORDER BY a, b", "SELECT a FROM cf ORDER BY a" });
}

fn referencedPartitions() !void {
    reset();
    try run("CREATE TABLE rp (a INT PRIMARY KEY) PARTITION BY RANGE (a)");
    try run("CREATE TABLE rp1 PARTITION OF rp FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE rp2 PARTITION OF rp FOR VALUES FROM (10) TO (20) PARTITION BY RANGE (a)");
    try run("CREATE TABLE rp21 PARTITION OF rp2 FOR VALUES FROM (10) TO (15)");
    try run("CREATE TABLE rp3 PARTITION OF rp FOR VALUES FROM (20) TO (30)");
    try run("INSERT INTO rp VALUES (0), (5), (10), (20), (25)");
    try run("CREATE TABLE rc (b INT PRIMARY KEY, a INT REFERENCES rp (a) ON DELETE CASCADE)");
    try run("INSERT INTO rc VALUES (1, 0), (2, 20), (3, 10), (4, 25)");
    const probe = "SELECT b, a FROM rc ORDER BY b";
    try rejectsSaying("INSERT INTO rc VALUES (5, 7)", error.ForeignKeyViolation, "insert or update on table \"rc\" violates foreign key constraint \"rc_a_fkey\"", "Key (a)=(7) is not present in table \"rp\".", probe, "1|0;2|20;3|10;4|25");
    try run("DELETE FROM rp WHERE a = 20");
    try expect(probe, "1|0;3|10;4|25");
    try run("DELETE FROM rp1 WHERE a = 0");
    try expect(probe, "3|10;4|25");
    try run("CREATE TABLE rn (a INT REFERENCES rp)");
    try run("INSERT INTO rn VALUES (5)");
    try rejectsSaying("DELETE FROM rp WHERE a = 5", error.ForeignKeyViolation, "update or delete on table \"rp1\" violates foreign key constraint \"rn_a_fkey_1\" on table \"rn\"", "Key (a)=(5) is still referenced from table \"rn\".", "SELECT a FROM rp ORDER BY a", "5;10;25");
    try rejectsHinting("TRUNCATE TABLE rp21", error.UnsupportedStatement, "cannot truncate a table referenced in a foreign key constraint", "Table \"rc\" references \"rp21\".", "Truncate table \"rc\" at the same time, or use TRUNCATE ... CASCADE.");
    try run("TRUNCATE TABLE rp21 CASCADE");
    try expect(probe, "");
    try expect("SELECT a FROM rp ORDER BY a", "5;25");
}

/// foreign_key.sql fkpart10 / fkpart11 (round 17, ddl lane): a row an UPDATE
/// moves between partitions is an update of the statement target's row for
/// the foreign keys into it (ExecCrossPartitionUpdateForeignKey): ON UPDATE
/// CASCADE follows it, a key into a non-root ancestor is 0A000, and a
/// deferred check reports the partitioned table and its own constraint.
fn crossPartitionReferences() !void {
    reset();
    try run("CREATE TABLE xpk (a int PRIMARY KEY, b text) PARTITION BY LIST (a)");
    try run("CREATE TABLE xpk1 PARTITION OF xpk FOR VALUES IN (1, 2) PARTITION BY LIST (a)");
    try run("CREATE TABLE xpk11 PARTITION OF xpk1 FOR VALUES IN (1)");
    try run("CREATE TABLE xpk12 PARTITION OF xpk1 FOR VALUES IN (2)");
    try run("CREATE TABLE xpk2 PARTITION OF xpk FOR VALUES IN (3)");
    try run("CREATE TABLE xpk3 PARTITION OF xpk FOR VALUES IN (4)");
    try run("CREATE TABLE xfk (a int, CONSTRAINT fkey FOREIGN KEY (a) REFERENCES xpk (a) ON UPDATE CASCADE ON DELETE CASCADE)");
    try run("INSERT INTO xpk VALUES (1, 'xxx'), (3, 'yyy')");
    try run("INSERT INTO xfk VALUES (1), (3)");
    try run("UPDATE xpk SET a = a + 1");
    try expect("SELECT a FROM xfk ORDER BY a", "2;4");
    try expect("SELECT tableoid::regclass::text, a FROM xpk ORDER BY a", "xpk12|2;xpk3|4");
    try run("ALTER TABLE xfk DROP CONSTRAINT fkey");
    try run("DELETE FROM xfk WHERE a = 4");
    try run("ALTER TABLE xfk ADD CONSTRAINT fkey FOREIGN KEY (a) REFERENCES xpk1 (a) ON UPDATE CASCADE ON DELETE CASCADE");
    try rejectsHinting("UPDATE xpk SET a = a - 1", error.UnsupportedStatement, "cannot move tuple across partitions when a non-root ancestor of the source partition is directly referenced in a foreign key",
        "A foreign key points to ancestor \"xpk1\" but not the root ancestor \"xpk\".", "Consider defining the foreign key on table \"xpk\".");
    try run("UPDATE xpk1 SET a = a - 1");
    try expect("SELECT tableoid::regclass::text, a FROM xpk ORDER BY a", "xpk11|1;xpk3|4");
    try expect("SELECT a FROM xfk", "1");
    try sameState(&.{ "SELECT tableoid::regclass::text, a FROM xpk ORDER BY a", "SELECT a FROM xfk" });
    reset();
    try run("CREATE TABLE xt3 (f1 int PRIMARY KEY) PARTITION BY RANGE (f1)");
    try run("CREATE TABLE xt3_p1 PARTITION OF xt3 FOR VALUES FROM (minvalue) TO (1)");
    try run("CREATE TABLE xt3_p2 PARTITION OF xt3 FOR VALUES FROM (1) TO (maxvalue)");
    try run("CREATE TABLE xt4 (f1 int REFERENCES xt3 DEFERRABLE INITIALLY DEFERRED)");
    try run("INSERT INTO xt3 VALUES (-2), (-1), (0)");
    try run("INSERT INTO xt4 VALUES (-2), (-1)");
    const tx = try db.begin();
    try statement(tx, "UPDATE xt3 SET f1 = f1 * -1");
    if (db.prepareCommit(tx, &record)) |_| {
        return error.InvalidStatementAccepted;
    } else |err| {
        try check(err == error.ForeignKeyViolation);
        const report = db.errorReport(err) orelse return error.DdlDmlContractFailed;
        try same(report.text(.message), "update or delete on table \"xt3\" violates foreign key constraint \"xt4_f1_fkey\" on table \"xt4\"");
        try same(report.text(.detail), "Key (f1)=(-2) is still referenced from table \"xt4\".");
    }
    db.abort(tx);
    try expect("SELECT f1 FROM xt3 ORDER BY f1", "-2;-1;0");
}

/// Partitions that order their columns otherwise (ATTACH PARTITION of an
/// existing table): rows are routed, checked and stored by column name.
fn reorderedPartitions() !void {
    reset();
    try run("CREATE TABLE op (f1 INT PRIMARY KEY, f2 TEXT) PARTITION BY RANGE (f1)");
    try run("CREATE TABLE oc1 (f2 TEXT, f1 INT PRIMARY KEY)");
    try run("CREATE TABLE oc2 (f1 INT PRIMARY KEY, f2 TEXT)");
    try run("ALTER TABLE op ATTACH PARTITION oc1 FOR VALUES FROM (1) TO (5)");
    try run("ALTER TABLE op ATTACH PARTITION oc2 FOR VALUES FROM (5) TO (100)");
    try run("INSERT INTO op SELECT x, x::text FROM generate_series(1, 6) x");
    try expect("SELECT tableoid::regclass::text, f1, f2 FROM op ORDER BY f1", "oc1|1|1;oc1|2|2;oc1|3|3;oc1|4|4;oc2|5|5;oc2|6|6");
    try expect("SELECT * FROM oc1 ORDER BY f1", "1|1;2|2;3|3;4|4");
    try rejectsSaying("INSERT INTO oc1 VALUES ('x', 7)", error.CheckViolation, "new row for relation \"oc1\" violates partition constraint", "Failing row contains (x, 7).", "SELECT COUNT(*) FROM op", "6");
    try run("UPDATE op SET f1 = 50 WHERE f1 = 2");
    try expect("SELECT tableoid::regclass::text, f1, f2 FROM op WHERE f2 = '2'", "oc2|50|2");
    // A sub-partitioned level in yet another order.
    try run("CREATE TABLE lp (a INT, b TEXT, c TEXT) PARTITION BY LIST (a)");
    try run("CREATE TABLE lc (b TEXT, c TEXT, a INT) PARTITION BY LIST (b)");
    try run("CREATE TABLE lg (c TEXT, b TEXT, a INT)");
    try run("ALTER TABLE lc ATTACH PARTITION lg FOR VALUES IN ('a')");
    try run("ALTER TABLE lp ATTACH PARTITION lc FOR VALUES IN (1)");
    try run("INSERT INTO lp VALUES (1, 'a', 'c')");
    try rejectsSaying("INSERT INTO lp VALUES (1, 'b', 'c')", error.CheckViolation, "no partition of relation \"lc\" found for row", "Partition key of the failing row contains (b) = (b).", "SELECT COUNT(*) FROM lp", "1");
    try expect("SELECT tableoid::regclass::text, a, b, c FROM lp", "lg|1|a|c");
    try expect("SELECT * FROM lg", "c|a|1");
}

/// RETURNING through a partitioned table whose partitions order their
/// columns otherwise: the list is bound against the parent, so every row a
/// partition wrote is read in the parent's numbering on each write path
/// (a misread cell once panicked in RETURNING's arithmetic).
fn reorderedReturning() !void {
    reset();
    try run("CREATE TABLE rr (a INT, b INT, c TEXT) PARTITION BY RANGE (a)");
    try run("CREATE TABLE rr1 PARTITION OF rr FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE rr2 (c TEXT, b INT, a INT)");
    try run("ALTER TABLE rr ATTACH PARTITION rr2 FOR VALUES FROM (10) TO (20)");
    try run("CREATE TABLE rr3 (b INT, c TEXT, a INT)");
    try run("ALTER TABLE rr ATTACH PARTITION rr3 FOR VALUES FROM (20) TO (30)");
    const probe = "SELECT tableoid::regclass::text, a, b, c FROM rr ORDER BY a";
    // INSERT routed into each partition.
    try affects("INSERT INTO rr VALUES (1, 100, 'x'), (12, 200, 'y'), (25, 300, 'z') RETURNING a + b, c, rr", 3, "101|x|(1,100,x);212|y|(12,200,y);325|z|(25,300,z)");
    // UPDATE in place, inside a reordered partition.
    try affects("UPDATE rr SET b = b + 1 WHERE a >= 10 RETURNING a, b - a, c", 2, "12|189|y;25|276|z");
    // UPDATE moving rows out of, into and between reordered partitions;
    // OLD and NEW read the parent's numbering too.
    try affects("UPDATE rr SET a = a + 10 WHERE a = 12 RETURNING a + b, c, new.b", 1, "223|y|201");
    try affects("UPDATE rr SET a = 15 WHERE a = 1 RETURNING a + b, c", 1, "115|x");
    try affects("UPDATE rr SET a = a - 20 WHERE a = 22 RETURNING a * b, c", 1, "402|y");
    try expect(probe, "rr1|2|201|y;rr2|15|100|x;rr3|25|301|z");
    // DELETE from a reordered partition.
    try affects("DELETE FROM rr WHERE a > 20 RETURNING a + b, c", 1, "326|z");
    // INSERT ... ON CONFLICT DO NOTHING routed into a reordered partition.
    try affects("INSERT INTO rr VALUES (16, 5, 'w') ON CONFLICT DO NOTHING RETURNING a + b, c", 1, "21|w");
    // A data-modifying WITH query returns the rows its partitions got.
    const with_rows = try replicate("WITH w AS (INSERT INTO rr VALUES (17, 7, 'v') RETURNING a + b AS s, c) SELECT s, c FROM w");
    try same(try render(&with_rows), "24|v");
    try expect(probe, "rr1|2|201|y;rr2|15|100|x;rr2|16|5|w;rr2|17|7|v");
    try sameState(&.{probe});
    // MERGE into a reordered partition itself, RETURNING its own numbering.
    try affects("MERGE INTO rr2 t USING (VALUES (15, 9)) s(a, b) ON t.a = s.a WHEN MATCHED THEN UPDATE SET b = s.b RETURNING merge_action(), t.a + t.b, t.c", 1, "UPDATE|24|x");
    try sameState(&.{probe});
    // RETURNING *: the source's columns, then the target's
    // (transformMergeStmt's namespace order, r13 security).
    try affects("MERGE INTO rr2 t USING (VALUES (15, 100)) s(a, b) ON t.a = s.a WHEN MATCHED THEN UPDATE SET b = s.b RETURNING *", 1, "15|100|x|100|15");
    try expect(probe, "rr1|2|201|y;rr2|15|100|x;rr2|16|5|w;rr2|17|7|v");
    try sameState(&.{probe});
}

// ---- the failing row a role may see (round 16, security lane) ---------------

/// ExecBuildSlotValueDescription (privileges.sql): without SELECT on the
/// table the DETAIL names the columns the role may read or the statement
/// writes; a partition's row is described through its root.
/// A foreign key to its own table ON UPDATE CASCADE (foreign_key.sql bug
/// #6268, PostgreSQL 18.7): the RI action runs after the row is updated,
/// so it cascades into the new version.
fn selfReferentialCascade() !void {
    reset();
    try run("CREATE TABLE selfref (a int PRIMARY KEY, b int, FOREIGN KEY (b) REFERENCES selfref (a) ON UPDATE CASCADE ON DELETE CASCADE)");
    try run("INSERT INTO selfref (a, b) VALUES (0, 0), (1, 1)");
    try run("UPDATE selfref SET a = 123 WHERE a = 0");
    try expect("SELECT a, b FROM selfref ORDER BY a", "1|1;123|123");
    try run("UPDATE selfref SET a = 456 WHERE a = 123");
    try expect("SELECT a, b FROM selfref ORDER BY a", "1|1;456|456");
    try sameState(&.{"SELECT a, b FROM selfref ORDER BY a"});
}

fn failingRowColumns() !void {
    reset();
    try run("CREATE ROLE frc");
    try run("CREATE TABLE frt (c1 int, c2 int, c3 int CHECK (c3 < 5), PRIMARY KEY (c1, c2))");
    try run("GRANT SELECT (c1) ON frt TO frc");
    try run("GRANT INSERT (c1, c2, c3) ON frt TO frc");
    try run("GRANT UPDATE (c1, c2, c3) ON frt TO frc");
    try run("INSERT INTO frt VALUES (1, 1, 1)");
    try run("CREATE TABLE errt (a text, b text NOT NULL, c text, s1 text, s2 text) PARTITION BY LIST (a)");
    try run("CREATE TABLE errt_1 (s2 text, c text, a text, b text NOT NULL, s1 text)");
    try run("ALTER TABLE errt ATTACH PARTITION errt_1 FOR VALUES IN ('aaa')");
    try run("GRANT SELECT (a, b, c) ON TABLE errt TO frc");
    try run("GRANT UPDATE (a, b, c) ON TABLE errt TO frc");
    try run("GRANT INSERT (a, b, c) ON TABLE errt TO frc");
    try run("INSERT INTO errt_1 (a, b, c, s1, s2) VALUES ('aaa', 'bbb', 'ccc', 'the body', 'is in the attic')");
    // The superuser sees the whole row.
    try rejectsSaying("INSERT INTO frt (c1) VALUES (5)", error.NotNullViolation, "null value in column \"c2\" of relation \"frt\" violates not-null constraint", "Failing row contains (5, null, null).", "SELECT c1 FROM frt", "1");
    try run("SET ROLE frc");
    try rejectsSaying("INSERT INTO frt (c1, c2) VALUES (null, null)", error.NotNullViolation, "null value in column \"c1\" of relation \"frt\" violates not-null constraint", "Failing row contains (c1, c2) = (null, null).", "SELECT c1 FROM frt", "1");
    try rejectsSaying("INSERT INTO frt (c3) VALUES (null)", error.NotNullViolation, "null value in column \"c1\" of relation \"frt\" violates not-null constraint", "Failing row contains (c1, c3) = (null, null).", "SELECT c1 FROM frt", "1");
    try rejectsSaying("INSERT INTO frt (c1) VALUES (5)", error.NotNullViolation, "null value in column \"c2\" of relation \"frt\" violates not-null constraint", "Failing row contains (c1) = (5).", "SELECT c1 FROM frt", "1");
    try rejectsSaying("UPDATE frt SET c3 = 10", error.CheckViolation, "new row for relation \"frt\" violates check constraint \"frt_c3_check\"", "Failing row contains (c1, c3) = (1, 10).", "SELECT c1 FROM frt", "1");
    try rejectsSaying("INSERT INTO errt (a, b) VALUES ('aaa', NULL)", error.NotNullViolation, "null value in column \"b\" of relation \"errt_1\" violates not-null constraint", "Failing row contains (a, b, c) = (aaa, null, null).", "SELECT a FROM errt", "aaa");
    try rejectsSaying("UPDATE errt SET b = NULL", error.NotNullViolation, "null value in column \"b\" of relation \"errt_1\" violates not-null constraint", "Failing row contains (a, b, c) = (aaa, null, ccc).", "SELECT b FROM errt", "bbb");
    try run("RESET ROLE");
}
