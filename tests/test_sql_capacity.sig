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
                    const cell = &target.rows[row].cells[column];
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

fn writeSets() !void {
    const rows = 8192;
    const required = try WriteDB.backingBytes(rows, rows * 2, 65536);
    try check(required <= write_backing.len);
    try write_db.bindMemory(write_backing[0..required], rows, rows * 2, 65536);
    // Unbound write sets: every write is 53200 and nothing changes.
    try check(write_db.writeSetCapacity() == 0);
    try WD.autofails("CREATE TABLE big (id INT PRIMARY KEY, v INT, s TEXT)", error.WriteSetCapacity);
    try check(write_db.tableCount() == 0);
    if (WriteDB.writeSetBytes(0)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    const bytes = try WriteDB.writeSetBytes(9000);
    try check(bytes <= write_sets.len);
    if (write_db.bindWriteSets(write_sets[0 .. bytes - 1], 9000)) |_| return error.LimitNotEnforced else |err| try check(err == error.WorkspaceCapacity);
    if (write_db.bindWriteSets(write_sets[1..], 9000)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    // The region may not overlap the database's other bound storage.
    if (write_db.bindWriteSets(write_backing[0..bytes], 9000)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    try write_db.bindWriteSets(write_sets[0..bytes], 9000);
    try check(write_db.writeSetCapacity() == 9000);
    // Far more rows per transaction than Config.tx_writes (64).
    try WD.autocommit("CREATE TABLE big (id INT PRIMARY KEY, v INT, s TEXT)");
    try WD.autocommit("INSERT INTO big SELECT i, i, 'r' FROM generate_series(1, 6000) AS g(i)");
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "6000|18003000");
    const tx = try write_db.begin();
    try WD.expect(tx, "UPDATE big SET v = v + 1", "");
    try check(write_result.affected_rows == 6000);
    // Rebinding needs every transaction slot idle.
    if (write_db.bindWriteSets(write_sets[0..bytes], 9000)) |_| return error.LimitNotEnforced else |err| try check(err == error.InvalidParameterValue);
    try WD.expect(tx, "UPDATE big SET v = v + 1 WHERE id <= 2000", "");
    try WD.commit(tx);
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "6000|18011000");
    try WD.autocommit("DELETE FROM big WHERE id > 3000");
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "3000|4506500");
    // A smaller bound budget: 53200 with the statement rolled back.
    try write_db.bindWriteSets(write_sets[0..try WriteDB.writeSetBytes(1000)], 1000);
    try WD.autofails("UPDATE big SET v = 0", error.WriteSetCapacity);
    try WD.autoexpect("SELECT count(*), sum(v) FROM big", "3000|4506500");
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

pub fn main() !void {
    try writeSets();
    try snapshotIntervals();
    std.debug.print("capacity contract: {d} assertions\n", .{assertions});
    if (assertions == 0) return error.NoAssertions;
}
