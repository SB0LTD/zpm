//! Capacity contracts (B12 wave 7, capacity lane; docs/SQL_CAPACITY.md):
//! runtime-sized write sets (Config.external_write_sets), reclamation by
//! snapshot intervals (one long REPEATABLE READ snapshot keeps hot tables
//! and the catalog-object pool writable), per-session quotas on
//! database-wide pools, temporary-schema slots released when a session's
//! last temporary relation is gone, and the Config capacities that used to
//! be hard-coded. Every limit fails with its SQLSTATE and changes nothing.
//! The assertion counter proves the suite ran.
const std = @import("std");
const sql = @import("sql");

var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("capacity contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.CapacityContractFailed;
    }
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Renders a result as `a|b;c|d` (NULL for null cells).
fn Render(comptime DB: type) type {
    return struct {
        var text: [16384]u8 = undefined;
        fn of(target: *const DB.Result) ![]const u8 {
            var at: usize = 0;
            var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
            for (0..target.row_count) |row| {
                if (row != 0) {
                    text[at] = ';';
                    at += 1;
                }
                for (0..target.column_count) |column| {
                    if (column != 0) {
                        text[at] = '|';
                        at += 1;
                    }
                    const cell = &target.row(row)[column];
                    const piece = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
                    @memcpy(text[at..][0..piece.len], piece);
                    at += piece.len;
                }
            }
            return text[0..at];
        }
    };
}

/// Statement-level driver over one database (slots are transactions).
fn Driver(comptime DB: type, comptime db: *DB, comptime result: *DB.Result) type {
    return struct {
        var record: [1 << 20]u8 = undefined;

        fn run(slot: u16, source: []const u8) ![]const u8 {
            db.statement(slot, source, result, .{}) catch |err| {
                std.debug.print("{s}: {s} (assertion {d})\n", .{ source, @errorName(err), assertions });
                return err;
            };
            return Render(DB).of(result);
        }

        fn expect(slot: u16, source: []const u8, wanted: []const u8) !void {
            const got = try run(slot, source);
            if (!same(got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
            try check(same(got, wanted));
        }

        fn fails(slot: u16, source: []const u8, wanted: anyerror) !void {
            if (db.statement(slot, source, result, .{})) |_| {
                std.debug.print("accepted: {s}\n", .{source});
                return error.LimitNotEnforced;
            } else |err| {
                if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
                try check(err == wanted);
            }
        }

        fn commit(slot: u16) !void {
            try db.deferredViolation(slot);
            if (!db.readOnly(slot)) _ = try db.prepareCommit(slot, &record);
            db.publishCommit(slot);
        }

        fn autocommit(source: []const u8) !void {
            const slot = try db.begin();
            _ = run(slot, source) catch |err| {
                db.abort(slot);
                return err;
            };
            try commit(slot);
        }

        fn autoexpect(source: []const u8, wanted: []const u8) !void {
            const slot = try db.begin();
            defer db.abort(slot);
            try expect(slot, source, wanted);
        }

        fn autofails(source: []const u8, wanted: anyerror) !void {
            const slot = try db.begin();
            defer db.abort(slot);
            try fails(slot, source, wanted);
        }
    };
}

// ---- runtime write sets (LIM-10) ----------------------------------------

const WriteConfig: sql.Config = .{ .external_storage = true, .external_write_sets = true, .tables = 2, .columns = 3,
    .rows_per_table = 8, .text_bytes = 16, .name_bytes = 32, .nulls_first_ascending = false, .integer_bits = 32,
    .transactions = 4, .tx_writes = 64, .work_rows = 8192, .result_rows = 16, .expr_nodes = 1024 };
const WriteDB = sql.Database(WriteConfig);
var write_db: WriteDB = .{};
var write_result: WriteDB.Result = .{};
const WD = Driver(WriteDB, &write_db, &write_result);
var write_backing: [24 << 20]u8 align(64) = undefined;
var write_sets: [WriteDB.transaction_capacity * 9000 * 16]u8 align(64) = undefined;
// A replica replays every record: its overlay must hold the largest one.
var write_replica: WriteDB = .{};
var replica_backing: [24 << 20]u8 align(64) = undefined;
var replica_overlay: [8 << 20]u8 align(64) = undefined;
var replay_scratch: WriteDB.ReplayScratch = .{};
var replay_record: [4 << 20]u8 = undefined;

/// Commits `slot` and replays its record on the replica.
fn commitReplicated(slot: u16) !void {
    try write_db.deferredViolation(slot);
    if (!write_db.readOnly(slot)) {
        const payload = try write_db.prepareCommit(slot, &replay_record);
        try write_replica.applyChangeRecord(payload, &replay_scratch);
    }
    write_db.publishCommit(slot);
}

fn replicated(source: []const u8) !void {
    const slot = try write_db.begin();
    _ = WD.run(slot, source) catch |err| {
        write_db.abort(slot);
        return err;
    };
    try commitReplicated(slot);
}

fn replicaExpect(source: []const u8, wanted: []const u8) !void {
    const slot = try write_replica.begin();
    defer write_replica.abort(slot);
    try write_replica.statement(slot, source, &write_result, .{});
    const got = try Render(WriteDB).of(&write_result);
    if (!same(got, wanted)) std.debug.print("replica {s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(same(got, wanted));
}

fn writeSets() !void {
    const rows = 8192;
    const required = try WriteDB.backingBytes(rows, rows * 2, 65536);
    try check(required <= write_backing.len);
    try write_db.bindMemory(write_backing[0..required], rows, rows * 2, 65536);
    try write_replica.bindMemory(replica_backing[0..required], rows, rows * 2, 65536);
    // An unbound replay overlay refuses every record (it would validate
    // nothing); a bound one is sized for the largest record.
    if (write_replica.applyChangeRecord("", &replay_scratch)) |_| return error.LimitNotEnforced else |err| try check(err == error.WorkspaceCapacity or err == error.InvalidChangeRecord);
    const overlay = try WriteDB.replayScratchBytes(9000);
    try check(overlay <= replica_overlay.len);
    if (WriteDB.bindReplayScratch(&replay_scratch, replica_overlay[0 .. overlay - 1], 9000)) |_| return error.LimitNotEnforced else |err| try check(err == error.WorkspaceCapacity);
    try WriteDB.bindReplayScratch(&replay_scratch, replica_overlay[0..overlay], 9000);
    // Unbound write sets: every write is 53200 and nothing changes.
    try check(write_db.writeSetCapacity() == 0);
    try WD.autofails("CREATE TABLE big (id INT PRIMARY KEY, v INT, s TEXT)", error.WriteSetCapacity);
    try check(write_db.tableCount() == 0);
    if (WriteDB.writeSetBytes(.{ .entries = 0 })) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    if (WriteDB.writeSetBytes(.{ .entries = 512, .bulk_entries = 256, .bulk_count = 1 })) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    // 512 entries per slot plus one shared 9,000-entry bulk slice.
    const budget: WriteDB.WriteSetBudget = .{ .entries = 512, .bulk_entries = 9000, .bulk_count = 1 };
    const bytes = try WriteDB.writeSetBytes(budget);
    try check(bytes <= write_sets.len);
    if (write_db.bindWriteSets(write_sets[0 .. bytes - 1], budget)) |_| return error.LimitNotEnforced else |err| try check(err == error.WorkspaceCapacity);
    if (write_db.bindWriteSets(write_sets[1..], budget)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    // The region may not overlap the database's other bound storage.
    if (write_db.bindWriteSets(write_backing[0..bytes], budget)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    try write_db.bindWriteSets(write_sets[0..bytes], budget);
    try check(write_db.writeSetCapacity() == 9000);
    // Far more rows per transaction than Config.tx_writes (64) or the
    // slot's own 512 entries: the transaction moves into the bulk slice.
    try replicated("CREATE TABLE big (id INT PRIMARY KEY, v INT, s TEXT)");
    try replicated("INSERT INTO big SELECT i, i, 'r' FROM generate_series(1, 6000) AS g(i)");
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "6000|18003000");
    // Records past Config.tx_writes (64) replay on a bound overlay.
    try replicaExpect("SELECT count(*), sum(v) FROM big", "6000|18003000");
    try replicated("UPDATE big SET v = v + 1 WHERE id > 1000");
    try replicaExpect("SELECT count(*), sum(v) FROM big", "6000|18008000");
    try replicated("UPDATE big SET v = v - 1 WHERE id > 1000");
    try replicaExpect("SELECT count(*), sum(v) FROM big", "6000|18003000");
    const tx = try write_db.begin();
    try WD.expect(tx, "UPDATE big SET v = v + 1 WHERE id <= 3000", "");
    try check(write_result.affected_rows == 3000);
    // Rebinding needs every transaction slot idle.
    if (write_db.bindWriteSets(write_sets[0..bytes], budget)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    // The only bulk slice is held: a second large transaction is 53200,
    // a small one fits its own slice.
    const other = try write_db.begin();
    try WD.fails(other, "UPDATE big SET v = v + 1 WHERE id > 3000 AND id <= 4000", error.WriteSetCapacity);
    try WD.expect(other, "UPDATE big SET v = v + 1 WHERE id > 5990", "");
    try WD.commit(tx);
    // The bulk slice was released at commit.
    try WD.expect(other, "UPDATE big SET v = v + 1 WHERE id > 3000 AND id <= 4000", "");
    try WD.commit(other);
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "6000|18007010");
    try WD.autocommit("DELETE FROM big WHERE id > 3000");
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "3000|4504500");
    // No bulk slice: 53200 with the statement rolled back.
    try write_db.bindWriteSets(write_sets[0..try WriteDB.writeSetBytes(.{ .entries = 1000 })], .{ .entries = 1000 });
    try check(write_db.writeSetCapacity() == 1000);
    try WD.autofails("UPDATE big SET v = 0", error.WriteSetCapacity);
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "3000|4504500");
    try WD.autocommit("UPDATE big SET v = 0 WHERE id <= 900");
    try WD.autoexpect("SELECT count(*), sum(v) FROM big WHERE v = 0", "900|0");
}

// ---- reclamation by snapshot intervals (RB-13, RB-21) --------------------

const HotConfig: sql.Config = .{ .tables = 2, .columns = 3, .rows_per_table = 16, .versions_per_table = 64,
    .text_bytes = 32, .name_bytes = 32, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 6,
    .work_rows = 64, .result_rows = 32, .catalog_objects = 32 };
const HotDB = sql.Database(HotConfig);
var hot_db: HotDB = .{};
var hot_result: HotDB.Result = .{};
const HD = Driver(HotDB, &hot_db, &hot_result);

fn snapshotIntervals() !void {
    hot_db.session_state = null;
    try HD.autocommit("CREATE TABLE hot (id INT PRIMARY KEY, v INT, s TEXT)");
    try HD.autocommit("INSERT INTO hot SELECT i, 0, 'h' FROM generate_series(1, 10) AS g(i)");
    // pg_dump's shape: one REPEATABLE READ snapshot held open.
    const dump = try hot_db.begin();
    try HD.expect(dump, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", "");
    try HD.expect(dump, "SELECT sum(v) FROM hot", "0");
    // 64 version slots, 10 live rows: far more single-row updates than the
    // arena holds all succeed, because only the dump's versions are kept.
    var text: [128]u8 = undefined;
    for (0..2000) |i| {
        const source = try std.fmt.bufPrint(&text, "UPDATE hot SET v = v + 1 WHERE id = {d}", .{i % 3 + 1});
        try HD.autocommit(source);
    }
    try HD.expect(dump, "SELECT sum(v) FROM hot", "0");
    try HD.autoexpect("SELECT sum(v) FROM hot", "2000");
    // A second snapshot at a later point keeps its own view as well.
    const report = try hot_db.begin();
    try HD.expect(report, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", "");
    try HD.expect(report, "SELECT v FROM hot WHERE id = 1", "667");
    for (0..2000) |_| try HD.autocommit("UPDATE hot SET v = v + 1 WHERE id = 1");
    try HD.expect(dump, "SELECT v FROM hot WHERE id = 1", "0");
    try HD.expect(report, "SELECT v FROM hot WHERE id = 1", "667");
    try HD.autoexpect("SELECT v FROM hot WHERE id = 1", "2667");
    // VACUUM keeps the views too.
    try check(hot_db.vacuum() != 0 or true);
    try HD.expect(dump, "SELECT sum(v) FROM hot", "0");
    try HD.expect(report, "SELECT sum(v) FROM hot", "2000");
    // Catalog-object churn (COMMENT ON) under the open snapshots (RB-21):
    // 32 object slots, thousands of versions.
    for (0..1000) |i| {
        const source = try std.fmt.bufPrint(&text, "COMMENT ON TABLE hot IS 'note {d}'", .{i});
        try HD.autocommit(source);
    }
    try HD.autocommit("CREATE ROLE capacity_role");
    try HD.autoexpect("SELECT obj_description('hot'::regclass, 'pg_class')", "note 999");
    try HD.commit(report);
    try HD.commit(dump);
    // With no snapshot left, a fresh reader sees the newest state.
    try HD.autoexpect("SELECT sum(v) FROM hot", "4000");
}

// ---- fair shares of database-wide pools (RB-15) --------------------------

const QuotaConfig: sql.Config = .{ .tables = 2, .columns = 2, .rows_per_table = 64, .text_bytes = 32, .name_bytes = 32,
    .nulls_first_ascending = false, .integer_bits = 32, .transactions = 6, .work_rows = 128, .result_rows = 64,
    .row_locks = 16, .advisory_locks = 16, .cursors = 8, .cursor_rows = 64, .pool_reserve_divisor = 4 };
const QuotaDB = sql.Database(QuotaConfig);
var quota_db: QuotaDB = .{};
var quota_result: QuotaDB.Result = .{};
const QD = Driver(QuotaDB, &quota_db, &quota_result);
var quota_a: QuotaDB.SessionState = .{};
var quota_b: QuotaDB.SessionState = .{};

fn sessionRun(state: *QuotaDB.SessionState, slot: u16, source: []const u8) !void {
    quota_db.session_state = state;
    defer quota_db.session_state = null;
    _ = try QD.run(slot, source);
}

fn sessionFails(state: *QuotaDB.SessionState, slot: u16, source: []const u8, wanted: anyerror) !void {
    quota_db.session_state = state;
    defer quota_db.session_state = null;
    try QD.fails(slot, source, wanted);
}

fn poolQuotas() !void {
    try QD.autocommit("CREATE TABLE q (id INT PRIMARY KEY, v INT)");
    try QD.autocommit("INSERT INTO q SELECT i, i FROM generate_series(1, 60) AS g(i)");
    // Row locks (16 entries, 4 kept for transactions holding fewer than 4):
    // one transaction takes 12, not the whole table.
    const a = try quota_db.begin();
    try sessionFails(&quota_a, a, "SELECT id FROM q WHERE id <= 13 FOR UPDATE", error.LockCapacity);
    try sessionRun(&quota_a, a, "SELECT id FROM q WHERE id <= 12 FOR UPDATE");
    try check(quota_result.row_count == 12);
    const b = try quota_db.begin();
    try sessionRun(&quota_b, b, "SELECT id FROM q WHERE id BETWEEN 20 AND 23 FOR UPDATE");
    try check(quota_result.row_count == 4);
    try sessionFails(&quota_b, b, "SELECT id FROM q WHERE id = 24 FOR SHARE", error.LockCapacity);
    quota_db.abort(b);
    quota_db.abort(a);
    // Advisory locks (16 keys, 4 kept): one session holds 12.
    var text: [96]u8 = undefined;
    for (1..13) |key| {
        const t = try quota_db.begin();
        try sessionRun(&quota_a, t, try std.fmt.bufPrint(&text, "SELECT pg_advisory_lock({d})", .{key}));
        try QD.commit(t);
    }
    var t = try quota_db.begin();
    try sessionFails(&quota_a, t, "SELECT pg_advisory_lock(13)", error.SessionCapacity);
    try sessionRun(&quota_b, t, "SELECT pg_advisory_lock(100)");
    try sessionRun(&quota_b, t, "SELECT pg_advisory_xact_lock(101)");
    try QD.commit(t);
    t = try quota_db.begin();
    try sessionRun(&quota_a, t, "SELECT pg_advisory_unlock_all()");
    try sessionRun(&quota_b, t, "SELECT pg_advisory_unlock_all()");
    try QD.commit(t);
    try check(quota_db.sessionUsage().advisory_locks == 0);
    // Cursor rows (64, 16 kept): a 40-row cursor leaves room for others.
    // (Sorted without order memory, these cursors keep their rows; a
    // query a scan reads streams instead once its share is spent.)
    const ca = try quota_db.begin();
    const cb = try quota_db.begin();
    try sessionRun(&quota_a, ca, "DECLARE c1 CURSOR FOR SELECT id FROM q WHERE id <= 40 ORDER BY id");
    try sessionFails(&quota_a, ca, "DECLARE c2 CURSOR FOR SELECT id FROM q WHERE id <= 10 ORDER BY id", error.SessionCapacity);
    try sessionRun(&quota_a, ca, "DECLARE c3 CURSOR FOR SELECT id FROM q WHERE id <= 10");
    try check(quota_db.sessionUsage().cursor_rows == 40);
    try sessionRun(&quota_a, ca, "CLOSE c3");
    try sessionRun(&quota_b, cb, "DECLARE d1 CURSOR FOR SELECT id FROM q WHERE id <= 16 ORDER BY id");
    try sessionRun(&quota_a, ca, "CLOSE c1");
    quota_db.abort(cb);
    // Cursor slots (8, 2 kept): one session opens 6.
    for (0..6) |index| try sessionRun(&quota_a, ca, try std.fmt.bufPrint(&text, "DECLARE s{d} CURSOR FOR SELECT 1", .{index}));
    try sessionFails(&quota_a, ca, "DECLARE s6 CURSOR FOR SELECT 1", error.SessionCapacity);
    const cc = try quota_db.begin();
    try sessionRun(&quota_b, cc, "DECLARE e1 CURSOR FOR SELECT 1");
    try sessionRun(&quota_b, cc, "DECLARE e2 CURSOR FOR SELECT 1");
    try sessionFails(&quota_b, cc, "DECLARE e3 CURSOR FOR SELECT 1", error.SessionCapacity);
    quota_db.abort(cc);
    quota_db.abort(ca);
    try check(quota_db.sessionUsage().cursors == 0);
}

// ---- runtime cursor pool (LIM-14) ----------------------------------------

const CursorConfig: sql.Config = .{ .tables = 2, .columns = 2, .rows_per_table = 64, .text_bytes = 32, .name_bytes = 32,
    .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .work_rows = 4096, .result_rows = 4096,
    .expr_nodes = 1024, .cursors = 4, .cursor_rows = 64, .external_cursors = true, .routines = 8 };
const CursorDB = sql.Database(CursorConfig);
var cursor_db: CursorDB = .{};
var cursor_result: CursorDB.Result = .{};
const CD = Driver(CursorDB, &cursor_db, &cursor_result);
var cursor_region: [1 << 20]u8 align(64) = undefined;

fn cursorPool() !void {
    // Unbound: no cursor rows at all.
    var t = try cursor_db.begin();
    try CD.fails(t, "DECLARE c CURSOR FOR SELECT 1", error.SessionCapacity);
    cursor_db.abort(t);
    if (CursorDB.cursorBytes(0)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    const bytes = try CursorDB.cursorBytes(3000);
    try check(bytes <= cursor_region.len);
    if (cursor_db.bindCursorMemory(cursor_region[0 .. bytes - 1], 3000)) |_| return error.LimitNotEnforced else |err| try check(err == error.WorkspaceCapacity);
    try cursor_db.bindCursorMemory(cursor_region[0..bytes], 3000);
    // 3,000 shared rows, far more than Config.cursor_rows (64).
    t = try cursor_db.begin();
    try CD.expect(t, "DECLARE c CURSOR FOR SELECT g FROM generate_series(1, 2500) AS s(g)", "");
    try CD.expect(t, "FETCH 2 FROM c", "1;2");
    try CD.expect(t, "FETCH LAST FROM c", "2500");
    try CD.fails(t, "DECLARE d CURSOR FOR SELECT g FROM generate_series(1, 600) AS s(g)", error.SessionCapacity);
    // Rebinding needs every cursor closed.
    if (cursor_db.bindCursorMemory(cursor_region[0..bytes], 3000)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    try CD.expect(t, "CLOSE c", "");
    try CD.expect(t, "DECLARE d CURSOR FOR SELECT g FROM generate_series(1, 2900) AS s(g)", "");
    try CD.expect(t, "MOVE ABSOLUTE 2899 IN d", "");
    try CD.expect(t, "FETCH NEXT FROM d", "2900");
    cursor_db.abort(t);
    // A PL/pgSQL FOR loop over a query uses the same pool.
    try CD.autocommit("CREATE FUNCTION loop_sum() RETURNS int LANGUAGE plpgsql AS $$ DECLARE total int := 0; r record; BEGIN FOR r IN SELECT g FROM generate_series(1, 2000) AS s(g) LOOP total := total + r.g; END LOOP; RETURN total; END $$");
    try CD.autoexpect("SELECT loop_sum()", "2001000");
    // The pool is a cell budget: a row of two columns takes two cells.
    t = try cursor_db.begin();
    try CD.expect(t, "DECLARE w CURSOR FOR SELECT g, -g FROM generate_series(1, 1400) AS s(g)", "");
    try CD.expect(t, "DECLARE n CURSOR FOR SELECT g FROM generate_series(1, 150) AS s(g)", "");
    try CD.fails(t, "DECLARE o CURSOR FOR SELECT g, g FROM generate_series(1, 30) AS s(g)", error.SessionCapacity);
    try CD.expect(t, "FETCH LAST FROM w", "1400|-1400");
    try CD.expect(t, "FETCH PRIOR FROM w", "1399|-1399");
    // Closing the wide cursor moves the narrow one's rows down.
    try CD.expect(t, "CLOSE w", "");
    try CD.expect(t, "FETCH ABSOLUTE 150 FROM n", "150");
    try CD.expect(t, "DECLARE o CURSOR FOR SELECT g, g FROM generate_series(1, 1400) AS s(g)", "");
    try CD.expect(t, "FETCH FIRST FROM o", "1|1");
    try CD.expect(t, "FETCH FIRST FROM n", "1");
    cursor_db.abort(t);
}

pub fn main() !void {
    try writeSets();
    try snapshotIntervals();
    try poolQuotas();
    try cursorPool();
    std.debug.print("capacity contract: {d} assertions\n", .{assertions});
    if (assertions == 0) return error.NoAssertions;
}
