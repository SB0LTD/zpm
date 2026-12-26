//! Trigger states and row-level timing contracts: ALTER TABLE ... ENABLE /
//! DISABLE TRIGGER over foreign keys and partitions, WHEN conditions decided
//! as the event is queued, DROP ... CASCADE with queued foreign key checks,
//! data-modifying WITH entries through partitioned tables and inheritance
//! parents, held cursors run at COMMIT and FOR UPDATE cursors over rows their
//! own transaction changed. Expected values are PostgreSQL 18.7's. Every
//! committed record is applied to a replica that must answer alike. The
//! assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 32, .name_bytes = 32, .text_bytes = 256, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 4, .expr_nodes = 1024, .relations = 8, .subqueries = 32, .ctes = 8, .routines = 16, .triggers = 12, .rules = 4, .routine_depth = 16, .nested_statements = 8, .work_rows = 256, .schemas = 6 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("trigger-states contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.TriggerStatesContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
var result_slot: DB.Result = .{};
var other_slot: DB.Result = .{};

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
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    target.execute(source, result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(result);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the completed statement's result.
fn replicate(source: []const u8) !*DB.Result {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    var used: usize = 0;
    db.executeChanges(source, result, &record, &used, null, null) catch |err| {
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

/// The autocommit statement fails with `wanted`; the probe answers
/// `unchanged` afterwards (atomicity) on primary and replica.
fn rejects(source: []const u8, wanted: anyerror, probe: []const u8, unchanged: []const u8) !void {
    const result = &other_slot;
    result.* = .{};
    var used: usize = 0;
    if (db.executeChanges(source, result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0);
    try same(try query(&db, probe), unchanged);
    try same(try query(&replica, probe), unchanged);
    try idle();
}

fn fails(source: []const u8, wanted: anyerror) !void {
    try rejects(source, wanted, "SELECT 1", "1");
}

fn statement(slot: u16, source: []const u8) !void {
    const result = &other_slot;
    result.* = .{};
    db.statement(slot, source, result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn rows(slot: u16, source: []const u8) ![]const u8 {
    const result = &other_slot;
    result.* = .{};
    db.statement(slot, source, result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(result);
}

fn statementFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    const result = &other_slot;
    result.* = .{};
    if (db.statement(slot, source, result, .{})) |_| {
        std.debug.print("accepted: {s}\n", .{source});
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

var copy_buffer: [16384]u8 = undefined;

/// Every probe answers identically on the primary and the replay.
fn sameState(probes: []const []const u8) !void {
    for (probes) |probe| {
        const left = try query(&db, probe);
        @memcpy(copy_buffer[0..left.len], left);
        const right = try query(&replica, probe);
        if (!std.mem.eql(u8, copy_buffer[0..left.len], right)) std.debug.print("replay differs: {s}\n  primary {s}\n  replica {s}\n", .{ probe, copy_buffer[0..left.len], right });
        try check(std.mem.eql(u8, copy_buffer[0..left.len], right));
    }
    try check(db.tableCount() == replica.tableCount());
    try check(db.oid_counter == replica.oid_counter);
}

fn reset() void {
    db = .{};
    replica = .{};
}

fn idle() !void {
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.pending_versions == 0 and usage.table_locks == 0);
}

fn commitDeferred(slot: u16) !void {
    db.fireDeferredTriggers(slot, &other_slot) catch |err| {
        db.abort(slot);
        return err;
    };
    try commit(slot);
}

// ---- ENABLE / DISABLE TRIGGER ------------------------------------------------

/// DISABLE TRIGGER ALL turns the foreign keys' internal triggers off too
/// (superusers only), on the table named: the referencing side stops
/// checking, the referenced side stops acting.
fn foreignKeysOff() !void {
    reset();
    try run("CREATE TABLE p (id int PRIMARY KEY)");
    try run("CREATE TABLE c (id int PRIMARY KEY, pid int REFERENCES p ON DELETE CASCADE)");
    try rejects("INSERT INTO c VALUES (1, 5)", error.ForeignKeyViolation, "SELECT count(*) FROM c", "0");
    try expect("SELECT DISTINCT tgrelid::regclass::text, tgenabled FROM pg_trigger ORDER BY 1", "c|O;p|O");
    try run("ALTER TABLE c DISABLE TRIGGER ALL");
    try expect("SELECT DISTINCT tgrelid::regclass::text, tgenabled FROM pg_trigger ORDER BY 1", "c|D;p|O");
    try run("INSERT INTO c VALUES (1, 5)");
    try run("ALTER TABLE c ENABLE TRIGGER ALL");
    try rejects("INSERT INTO c VALUES (2, 5)", error.ForeignKeyViolation, "SELECT id, pid FROM c", "1|5");
    // USER leaves them alone.
    try run("ALTER TABLE c DISABLE TRIGGER USER");
    try rejects("INSERT INTO c VALUES (2, 5)", error.ForeignKeyViolation, "SELECT id, pid FROM c", "1|5");
    try run("ALTER TABLE c ENABLE TRIGGER USER");
    // The referenced side: no cascade.
    try run("INSERT INTO p VALUES (7), (8)");
    try run("INSERT INTO c VALUES (3, 7), (4, 8)");
    try run("ALTER TABLE p DISABLE TRIGGER ALL");
    try run("DELETE FROM p WHERE id = 7");
    try expect("SELECT id, pid FROM c ORDER BY id", "1|5;3|7;4|8");
    try run("ALTER TABLE p ENABLE TRIGGER ALL");
    try run("DELETE FROM p WHERE id = 8");
    try expect("SELECT id, pid FROM c ORDER BY id", "1|5;3|7");
    // An owner who is no superuser may not (EnableDisableTrigger).
    try run("CREATE ROLE owner21");
    try run("ALTER TABLE c OWNER TO owner21");
    const slot = try db.begin();
    try statement(slot, "SET ROLE owner21");
    try statement(slot, "ALTER TABLE c DISABLE TRIGGER USER");
    try statementFails(slot, "ALTER TABLE c DISABLE TRIGGER ALL", error.InsufficientPrivilege);
    db.abort(slot);
    try sameState(&.{ "SELECT id, pid FROM c ORDER BY id", "SELECT tgenabled FROM pg_trigger ORDER BY tgname" });
    try idle();
}

/// A partition's clone has its own state; ALTER TABLE on the partitioned
/// table reaches every clone, ONLY none.
fn partitionStates() !void {
    reset();
    try run("CREATE TABLE log (n serial, what text)");
    try run("CREATE TABLE pt (a int) PARTITION BY LIST (a)");
    try run("CREATE TABLE pt1 PARTITION OF pt FOR VALUES IN (1)");
    try run("CREATE TABLE pt2 PARTITION OF pt FOR VALUES IN (2)");
    try run("CREATE FUNCTION note() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN INSERT INTO log(what) VALUES (TG_TABLE_NAME || ' ' || TG_WHEN || ' ' || TG_OP); RETURN NULL; END$$");
    try run("CREATE TRIGGER tr AFTER INSERT ON pt FOR EACH ROW EXECUTE FUNCTION note()");
    const states = "SELECT tgrelid::regclass::text, tgenabled FROM pg_trigger ORDER BY 1";
    try run("ALTER TABLE pt1 DISABLE TRIGGER tr");
    try expect(states, "pt|O;pt1|D;pt2|O");
    try run("INSERT INTO pt VALUES (1), (2)");
    try expect("SELECT what FROM log ORDER BY n", "pt2 AFTER INSERT");
    try run("ALTER TABLE ONLY pt DISABLE TRIGGER tr");
    try expect(states, "pt|D;pt1|D;pt2|O");
    try run("INSERT INTO pt VALUES (1), (2)");
    try expect("SELECT what FROM log ORDER BY n", "pt2 AFTER INSERT;pt2 AFTER INSERT");
    try run("ALTER TABLE pt ENABLE TRIGGER tr");
    try expect(states, "pt|O;pt1|O;pt2|O");
    try run("ALTER TABLE pt DISABLE TRIGGER tr");
    try expect(states, "pt|D;pt1|D;pt2|D");
    try run("INSERT INTO pt VALUES (1), (2)");
    try expect("SELECT count(*) FROM log", "2");
    try run("ALTER TABLE pt2 ENABLE ALWAYS TRIGGER tr");
    try expect(states, "pt|D;pt1|D;pt2|A");
    try run("INSERT INTO pt VALUES (1), (2)");
    try expect("SELECT count(*) FROM log", "3");
    try sameState(&.{ states, "SELECT what FROM log ORDER BY n" });
    // The states go with the trigger.
    try run("DROP TRIGGER tr ON pt");
    try run("CREATE TRIGGER tr AFTER INSERT ON pt FOR EACH ROW EXECUTE FUNCTION note()");
    try expect(states, "pt|O;pt1|O;pt2|O");
    try sameState(&.{states});
    try idle();
}

/// AfterTriggerSaveEvent evaluates WHEN as the row is written: what the
/// earlier events' functions do later does not change it.
fn queuedConditions() !void {
    reset();
    try run("CREATE TABLE log (n serial, what text)");
    try run("CREATE TABLE t (a int)");
    try run("CREATE FUNCTION note() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN INSERT INTO log(what) VALUES (TG_NAME || ' ' || NEW.a); RETURN NULL; END$$");
    try run("CREATE FUNCTION quiet() RETURNS bool LANGUAGE sql VOLATILE AS 'SELECT count(*) = 0 FROM log'");
    try run("CREATE TRIGGER t1 AFTER INSERT ON t FOR EACH ROW EXECUTE FUNCTION note()");
    try run("CREATE TRIGGER t2 AFTER INSERT ON t FOR EACH ROW WHEN (quiet()) EXECUTE FUNCTION note()");
    try run("INSERT INTO t VALUES (1), (2)");
    try expect("SELECT what FROM log ORDER BY n", "t1 1;t2 1;t1 2;t2 2");
    try run("INSERT INTO t VALUES (3)");
    try expect("SELECT what FROM log WHERE n > 4 ORDER BY n", "t1 3");
    // A deferred event keeps its answer until COMMIT.
    try run("DROP TRIGGER t1 ON t");
    try run("DROP TRIGGER t2 ON t");
    try run("DELETE FROM log");
    try run("CREATE CONSTRAINT TRIGGER t3 AFTER INSERT ON t DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (quiet()) EXECUTE FUNCTION note()");
    const slot = try db.begin();
    try statement(slot, "INSERT INTO t VALUES (4)");
    try statement(slot, "INSERT INTO log(what) VALUES ('between')");
    try statement(slot, "INSERT INTO t VALUES (5)");
    try commitDeferred(slot);
    try expect("SELECT what FROM log ORDER BY n", "between;t3 4");
    try sameState(&.{"SELECT what FROM log ORDER BY n"});
    try idle();
}

/// DROP TABLE ... CASCADE takes another table's foreign key along with the
/// checks it still had queued.
fn cascadeOverQueuedChecks() !void {
    reset();
    try run("CREATE TABLE refd (id int PRIMARY KEY)");
    try run("CREATE TABLE trig (fk int REFERENCES refd INITIALLY DEFERRED)");
    const slot = try db.begin();
    try statement(slot, "INSERT INTO trig VALUES (1)");
    try statementFails(slot, "ALTER TABLE trig ADD COLUMN x int", error.ObjectInUse);
    db.abort(slot);
    const second = try db.begin();
    try statement(second, "INSERT INTO trig VALUES (1)");
    try statement(second, "DROP TABLE refd CASCADE");
    try commitDeferred(second);
    try expect("SELECT fk FROM trig", "1");
    try expect("SELECT count(*) FROM pg_constraint WHERE contype = 'f'", "0");
    try sameState(&.{"SELECT fk FROM trig"});
    try run("DROP TABLE trig");
    try idle();
}

// ---- WITH (UPDATE / DELETE) through a family ------------------------------------

fn familyEntries() !void {
    reset();
    try run("CREATE TABLE log (n serial, what text)");
    try run("CREATE FUNCTION note() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN INSERT INTO log(what) VALUES (TG_TABLE_NAME || ' ' || TG_WHEN || ' ' || TG_LEVEL); RETURN NULL; END$$");
    try run("CREATE TABLE pt (a int, b int) PARTITION BY LIST (a)");
    try run("CREATE TABLE pt1 PARTITION OF pt FOR VALUES IN (1)");
    // Another column order than its parent's.
    try run("CREATE TABLE pt2 (b int, a int)");
    try run("ALTER TABLE pt ATTACH PARTITION pt2 FOR VALUES IN (2)");
    try run("INSERT INTO pt VALUES (1, 10), (2, 20)");
    try run("CREATE TRIGGER pb BEFORE UPDATE ON pt FOR EACH STATEMENT EXECUTE FUNCTION note()");
    try run("CREATE TRIGGER pr AFTER UPDATE ON pt FOR EACH ROW EXECUTE FUNCTION note()");
    try run("CREATE TRIGGER ps AFTER UPDATE ON pt FOR EACH STATEMENT EXECUTE FUNCTION note()");
    try run("CREATE TABLE o (a int)");
    try run("INSERT INTO o VALUES (1), (2), (3)");
    try run("WITH u AS (UPDATE pt SET b = b + 1 RETURNING a, b) INSERT INTO o SELECT b FROM u");
    try expect("SELECT a FROM o ORDER BY a", "1;2;3;11;21");
    try expect("SELECT tableoid::regclass::text, a, b FROM pt ORDER BY a", "pt1|1|11;pt2|2|21");
    try expect("SELECT what FROM log ORDER BY n", "pt BEFORE STATEMENT;pt1 AFTER ROW;pt2 AFTER ROW;pt AFTER STATEMENT");
    // An entry nothing reads runs too, once.
    try run("DELETE FROM log");
    try run("WITH u AS (UPDATE pt SET b = b + 1 WHERE a = 2) DELETE FROM o WHERE a > 10");
    try expect("SELECT a, b FROM pt ORDER BY a", "1|11;2|22");
    try expect("SELECT what FROM log ORDER BY n", "pt BEFORE STATEMENT;pt2 AFTER ROW;pt AFTER STATEMENT");
    // The statement's own family beside the entry's.
    try run("CREATE TABLE qt (a int, b int) PARTITION BY LIST (a)");
    try run("CREATE TABLE qt1 PARTITION OF qt FOR VALUES IN (1)");
    try run("CREATE TABLE qt2 PARTITION OF qt FOR VALUES IN (2)");
    try run("INSERT INTO qt VALUES (1, 0), (2, 0)");
    try run("WITH u AS (UPDATE pt SET b = b * 2 RETURNING a, b) UPDATE qt SET b = u.b FROM u WHERE u.a = qt.a");
    try expect("SELECT a, b FROM pt ORDER BY a", "1|22;2|44");
    try expect("SELECT a, b FROM qt ORDER BY a", "1|22;2|44");
    // FROM in the entry, and a row that moves: one row, with its OLD image.
    try run("WITH u AS (UPDATE pt SET b = o.a FROM o WHERE o.a = pt.a) SELECT 1");
    try expect("SELECT a, b FROM pt ORDER BY a", "1|1;2|2");
    try same(try render(try replicate("WITH u AS (UPDATE pt SET a = 2 WHERE a = 1 RETURNING old.a AS was, new.a AS now, b) SELECT was, now, b FROM u")), "1|2|1");
    try expect("SELECT tableoid::regclass::text, a, b FROM pt ORDER BY b", "pt2|2|1;pt2|2|2");
    try same(try render(try replicate("WITH d AS (DELETE FROM pt WHERE b = 1 RETURNING a, b) SELECT * FROM d")), "2|1");
    try expect("SELECT a, b FROM pt", "2|2");
    // An inheritance parent: its own rows and its children's; ONLY its own.
    try run("CREATE TABLE ip (a int)");
    try run("CREATE TABLE ic (c text) INHERITS (ip)");
    try run("INSERT INTO ip VALUES (1), (2)");
    try run("INSERT INTO ic VALUES (3, 'x')");
    try same(try render(try replicate("WITH u AS (UPDATE ip SET a = a + 10 RETURNING a) SELECT a FROM u ORDER BY a")), "11;12;13");
    try same(try render(try replicate("WITH d AS (DELETE FROM ONLY ip WHERE a > 11 RETURNING a) SELECT a FROM d")), "12");
    try expect("SELECT a FROM ip ORDER BY a", "11;13");
    try same(try render(try replicate("WITH d AS (DELETE FROM ip RETURNING a) SELECT count(*) FROM d")), "2");
    try expect("SELECT count(*) FROM ip", "0");
    try sameState(&.{ "SELECT a, b FROM pt ORDER BY a", "SELECT a, b FROM qt ORDER BY a", "SELECT what FROM log ORDER BY n", "SELECT a FROM o ORDER BY a" });
    try idle();
}

/// The entries of an INSERT / UPDATE / DELETE never pass by a table's
/// policies: they are refused.
fn securedEntries() !void {
    reset();
    try run("CREATE TABLE s (a int)");
    try run("CREATE TABLE o (a int)");
    try run("INSERT INTO s VALUES (1), (2)");
    try run("INSERT INTO o VALUES (1), (2)");
    try run("CREATE ROLE reader21");
    try run("GRANT ALL ON s, o TO reader21");
    try run("ALTER TABLE s ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY one ON s USING (a = 1)");
    const slot = try db.begin();
    try statement(slot, "SET ROLE reader21");
    try same(try rows(slot, "SELECT a FROM s"), "1");
    try statementFails(slot, "WITH d AS (DELETE FROM s RETURNING a) DELETE FROM o USING d WHERE o.a = d.a", error.UnsupportedStatement);
    try statementFails(slot, "WITH d AS (UPDATE s SET a = a) INSERT INTO o VALUES (3)", error.UnsupportedStatement);
    try same(try rows(slot, "WITH d AS (DELETE FROM s RETURNING a) SELECT a FROM d"), "1");
    db.abort(slot);
    try expect("SELECT a FROM s ORDER BY a", "1;2");
    try idle();
}

// ---- cursors ---------------------------------------------------------------------

/// portals.sql: a held cursor's query runs at the first FETCH or at COMMIT
/// (HoldPortal): volatile functions see the transaction's later rows, stable
/// ones the DECLARE snapshot.
fn heldCursors() !void {
    reset();
    try run("CREATE TABLE tt (f int)");
    try run("CREATE FUNCTION cv() RETURNS int8 LANGUAGE sql VOLATILE AS 'SELECT count(*) FROM tt'");
    try run("CREATE FUNCTION cs() RETURNS int8 LANGUAGE sql STABLE AS 'SELECT count(*) FROM tt'");
    const slot = try db.begin();
    try statement(slot, "INSERT INTO tt VALUES (1)");
    try statement(slot, "DECLARE \"c \"\"2\" CURSOR WITH HOLD FOR SELECT cv(), cs()");
    try statement(slot, "INSERT INTO tt VALUES (2)");
    try commitDeferred(slot);
    try run("DELETE FROM tt");
    try expect("FETCH ALL FROM \"c \"\"2\"", "2|1");
    try run("CLOSE \"c \"\"2\"");
    // A FETCH before COMMIT fixes the row.
    const second = try db.begin();
    try statement(second, "DECLARE h CURSOR WITH HOLD FOR SELECT cv()");
    try statement(second, "INSERT INTO tt VALUES (1)");
    try same(try rows(second, "FETCH ALL FROM h"), "1");
    try statement(second, "INSERT INTO tt VALUES (2)");
    try commitDeferred(second);
    try expect("SELECT name, is_holdable FROM pg_cursors", "h|t");
    try run("CLOSE h");
    // An error of the query is the COMMIT's.
    const third = try db.begin();
    try statement(third, "INSERT INTO tt VALUES (3)");
    try statement(third, "DECLARE bad CURSOR WITH HOLD FOR SELECT 1 / (cv() - 3)");
    if (commitDeferred(third)) |_| return error.InvalidStatementAccepted else |err| try check(err == error.DivisionByZero);
    try expect("SELECT count(*) FROM tt", "2");
    try expect("SELECT count(*) FROM pg_cursors", "0");
    try idle();
}

/// ExecLockRows: a FOR UPDATE cursor passes over a row its transaction
/// updated or deleted after the DECLARE.
fn lockedCursors() !void {
    reset();
    try run("CREATE TABLE cu (a int, b text)");
    try run("INSERT INTO cu VALUES (1, 'one'), (2, 'two'), (3, 'three'), (4, 'four'), (5, 'five')");
    const slot = try db.begin();
    // A change before the DECLARE is part of what it reads.
    try statement(slot, "DELETE FROM cu WHERE a = 5");
    try statement(slot, "DECLARE c1 CURSOR FOR SELECT a, b FROM cu FOR UPDATE");
    try statement(slot, "DECLARE c2 SCROLL CURSOR WITH HOLD FOR SELECT b FROM cu WHERE a > 2 ORDER BY a");
    try same(try rows(slot, "FETCH 1 FROM c1"), "1|one");
    try statement(slot, "UPDATE cu SET b = 'uno' WHERE CURRENT OF c1");
    try statement(slot, "UPDATE cu SET b = 'dos' WHERE a = 2");
    try same(try rows(slot, "FETCH 1 FROM c1"), "3|three");
    try statement(slot, "DELETE FROM cu WHERE CURRENT OF c1");
    try statement(slot, "UPDATE cu SET b = 'cuatro' WHERE a = 4");
    try same(try rows(slot, "FETCH ALL FROM c1"), "");
    try same(try rows(slot, "FETCH ALL FROM c2"), "three;four");
    try same(try rows(slot, "SELECT a, b FROM cu ORDER BY a"), "1|uno;2|dos;4|cuatro");
    try statement(slot, "CLOSE c1");
    try same(try rows(slot, "FETCH FIRST FROM c2"), "three");
    try statement(slot, "DECLARE c3 CURSOR FOR SELECT a FROM cu FOR UPDATE");
    try statement(slot, "UPDATE cu SET a = a + 10");
    try same(try rows(slot, "FETCH ALL FROM c3"), "");
    try commitDeferred(slot);
    try sameState(&.{"SELECT a, b FROM cu ORDER BY a"});
    try run("CLOSE c2");
    try idle();
}

pub fn main() !void {
    try foreignKeysOff();
    try partitionStates();
    try queuedConditions();
    try cascadeOverQueuedChecks();
    try familyEntries();
    try securedEntries();
    try heldCursors();
    try lockedCursors();
    std.debug.print("trigger-states: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
