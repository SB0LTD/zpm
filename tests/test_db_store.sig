//! Sessions, databases, stores, read contexts and packets (up to 2 MiB
//! each) live in per-declaration static storage
//! (`&struct { var static_fixture: T = undefined; }.static_fixture`), so
//! the contract runs on a 4 MiB stack like RAMSQL's threads (CI gate).
const std = @import("std");
const sql = @import("sql");
const store_module = @import("db_store");
const DB = sql.Database(.{ .tables = 2, .columns = 3, .rows_per_table = 8, .text_bytes = 32 });
const Store = store_module.Store(DB);
var assertions: usize = 0;
var replay_scratch: DB.ReplayScratch = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("store contract failed at assertion {d}\n", .{assertions});
        return error.StoreContractFailed;
    }
}

fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn count(connection: *Store.Connection, expected: usize) !void {
    var result: DB.Result = .{};
    try connection.execute("SELECT * FROM t", &result);
    try check(result.row_count == expected);
}

fn label(connection: *Store.Connection, query: []const u8, expected: []const u8) !void {
    var result: DB.Result = .{};
    try connection.execute(query, &result);
    try check(result.row_count == 1 and equal(result.row(0)[1].text.slice(), expected));
}

/// No transaction, lock or uncommitted version survives.
fn quiescent(store: *const Store) !void {
    const usage = store.database.usage();
    try check(usage.transactions == 0 and usage.row_locks == 0 and usage.table_locks == 0 and usage.pending_versions == 0);
}

fn blocks(connection: *Store.Connection, source: []const u8, result: *DB.Result) !void {
    if (connection.execute(source, result)) |_| return error.ExpectedBlock else |err| try check(err == error.WouldBlock);
    try check(connection.blocked());
}

fn transactions() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    a.* = .{ .store = store, .id = 1 };
    const b = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    b.* = .{ .store = store, .id = 2 };
    const reader = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    reader.* = .{ .store = store, .id = 3 };
    var out: DB.Result = .{};
    try a.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, value TEXT)", &out);
    const created_csn = store.database.csn;
    try a.beginTransaction();
    try a.execute("INSERT INTO t VALUES (1, 'rollback')", &out);
    try count(a, 1);
    try count(b, 0);
    try count(reader, 0);
    try check(a.transactionStatus() == 'T' and b.transactionStatus() == 'I');
    try a.rollbackTransaction();
    try check(store.database.csn == created_csn);
    try count(b, 0);
    try a.execute("BEGIN", &out);
    try a.execute("INSERT INTO t VALUES (1, 'commit')", &out);
    try a.execute("COMMIT", &out);
    try count(b, 1);
    try check(store.database.csn == created_csn + 1);
    try a.beginTransaction();
    try a.execute("UPDATE t SET value = 'gone'", &out);
    a.failTransaction();
    try check(a.transactionStatus() == 'E');
    // failTransaction already released the block's work and locks.
    try label(b, "SELECT * FROM t WHERE id = 1", "commit");
    if (a.execute("SELECT * FROM t", &out)) |_| return error.AbortIgnored else |err| try check(err == error.TransactionFailed);
    try a.commitTransaction();
    try b.execute("SELECT * FROM t", &out);
    try check(equal(out.row(0)[1].text.slice(), "commit"));
    try a.setAutocommit(false);
    try a.execute("DELETE FROM t", &out);
    try check(a.transactionStatus() == 'T');
    try count(b, 1);
    a.disconnect();
    try count(b, 1);
    try check(a.transactionStatus() == 'I' and a.tx == null);
    try quiescent(store);
    try b.execute("SELECT 1", &out);
    try check(out.row(0)[0].integer == 1);
    if (b.execute("SET unknown = 1", &out)) |_| return error.UnknownSettingAccepted else |err| try check(err == error.UndefinedSetting);
    const invalid = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    invalid.* = .{ .store = store, .id = 0, .failed = true };
    invalid.disconnect();
    try check(invalid.transactionStatus() == 'I');
    if (invalid.commitTransaction()) |_| return error.InvalidConnectionAccepted else |err| try check(err == error.InvalidConnection);
    if (invalid.execute("SELECT 1", &out)) |_| return error.InvalidConnectionAccepted else |err| try check(err == error.InvalidConnection);
    try count(b, 1);
    if (b.execute("B E G I N", &out)) |_| return error.InvalidCommandAccepted else |_| {}
    if (b.execute("BEGIN; DELETE FROM t", &out)) |_| return error.BatchCommandAccepted else |_| {}
    try b.execute("CREATE TABLE bools (id INTEGER PRIMARY KEY, flag BOOLEAN)", &out);
    // Integer 0/1 into BOOLEAN is a MySQL/TDS assignment rule only (N1).
    if (b.execute("INSERT INTO bools VALUES (1, 0)", &out)) |_| return error.DialectLeaked else |err| try check(err == error.TypeMismatch);
    b.dialect = .mysql;
    try b.execute("INSERT INTO bools VALUES (1, 0)", &out);
    try b.execute("SELECT * FROM bools WHERE flag = FALSE", &out);
    try check(out.row_count == 1 and !out.row(0)[1].boolean);
    // Expression typing never coerces integers to booleans, in any dialect.
    if (b.execute("SELECT * FROM bools WHERE flag = 0", &out)) |_| return error.DialectLeaked else |err| try check(err == error.UndefinedFunction);
    try b.execute("UPDATE bools SET flag = 1 WHERE id = 1", &out);
    try b.execute("SELECT * FROM bools WHERE flag = TRUE", &out);
    try check(out.row_count == 1 and out.row(0)[1].boolean);
    if (b.execute("UPDATE bools SET flag = 2", &out)) |_| return error.InvalidBooleanAccepted else |err| try check(err == error.TypeMismatch);
    b.dialect = .postgres;

    // READ COMMITTED (replaces the copy model's SerializationFailure): each
    // statement sees every commit; writers on different rows both commit.
    try a.setAutocommit(true);
    try a.beginTransaction();
    try b.beginTransaction();
    try a.execute("INSERT INTO t VALUES (2, 'a')", &out);
    try b.execute("INSERT INTO t VALUES (3, 'b')", &out);
    try count(reader, 1);
    try count(a, 2);
    try count(b, 2);
    try a.commitTransaction();
    try count(reader, 2);
    // The next statement in b sees a's commit (a new snapshot per statement).
    try count(b, 3);
    try b.execute("SELECT * FROM t WHERE id = 2", &out);
    try check(out.row_count == 1);
    try b.commitTransaction();
    try check(b.transactionStatus() == 'I');
    try count(reader, 3);
    try b.execute("DELETE FROM t WHERE id = 3", &out);
    try count(reader, 2);

    // Read-only transactions commit without advancing the commit sequence.
    try a.beginTransaction();
    try count(a, 2);
    try b.execute("INSERT INTO t VALUES (3, 'published')", &out);
    try count(a, 3);
    const read_csn = store.database.csn;
    try a.commitTransaction();
    try check(store.database.csn == read_csn);
    try count(a, 3);
    try a.beginTransaction();
    try a.beginTransaction();
    if (a.execute("INSERT INTO missing VALUES (1)", &out)) |_| return error.InvalidTableAccepted else |err| try check(err == error.TableNotFound);
    try check(a.transactionStatus() == 'E');
    try a.execute("ROLLBACK", &out);
    try count(a, 3);

    // A same-row writer waits for the deleter; after the delete commits the
    // re-delivered UPDATE re-checks the row (EvalPlanQual) and finds nothing.
    try a.beginTransaction();
    try a.execute("DELETE FROM t WHERE id = 1", &out);
    try blocks(b, "UPDATE t SET value = 'outside' WHERE id = 1", &out);
    try check(b.wakeReady() == false);
    try a.commitTransaction();
    try check(b.wakeReady());
    try b.execute("UPDATE t SET value = 'outside' WHERE id = 1", &out);
    try check(out.affected_rows == 0 and !b.blocked());
    try b.execute("SELECT * FROM t WHERE id = 1", &out);
    try check(out.row_count == 0);
    try quiescent(store);

    // Nested control syntax, readonly-looking batches and malformed SQL never write.
    const csn = store.database.csn;
    if (reader.execute("SELECT * FROM t; DELETE FROM t", &out)) |_| return error.BatchCommandAccepted else |_| {}
    if (reader.execute("SELECTED DELETE FROM t", &out)) |_| return error.InvalidCommandAccepted else |_| {}
    try reader.execute("-- DELETE FROM t\n  SeLeCt * FROM t", &out);
    try check(out.row_count == 2 and store.database.csn == csn);
    var padded: [300]u8 = @splat(' ');
    const select = "SELECT * FROM t";
    @memcpy(padded[padded.len - select.len ..], select);
    try reader.execute(&padded, &out);
    try check(out.row_count == 2 and store.database.csn == csn);
    // Transaction slots are bounded (Config.transactions = 8 here).
    var many: [8]Store.Connection = undefined;
    for (&many, 0..) |*connection, index| {
        connection.* = .{ .store = store, .id = 100 + index };
        try connection.beginTransaction();
    }
    if (reader.beginTransaction()) |_| return error.TransactionCapacityIgnored else |err| try check(err == error.TransactionCapacity);
    for (&many) |*connection| connection.disconnect();
    try quiescent(store);
    try count(reader, 2);
}

const Probe = struct {
    store: *Store,
    durable: DB = .{},
    scratch: DB = .{},
    calls: usize = 0,
    records: usize = 0,
    /// Rows a fresh snapshot sees while the record is being persisted.
    observed: ?usize = null,
    fail_after: ?usize = null,
    last_batch: [4096]u8 = undefined,
    last_length: usize = 0,

    fn commit(context: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *Probe = @ptrCast(@alignCast(context orelse return error.MissingContext));
        self.calls += 1;
        // No publish before flush: another snapshot still sees the old state.
        if (self.observed) |rows| {
            var out: DB.Result = .{};
            try self.store.database.execute("SELECT * FROM t", &out);
            try check(out.row_count == rows);
        }
        self.last_length = bytes.len;
        if (bytes.len > self.last_batch.len) return error.TestBatchCapacity;
        @memcpy(self.last_batch[0..bytes.len], bytes);
        // sql.Database stores persist kind-3 change records, one op per row
        // or DDL change; replay applies the whole record atomically.
        const ops = try DB.changeRecordOps(bytes);
        if (self.fail_after) |limit| if (ops > limit) return error.InjectedStorageFailure;
        if (ops == 0) return error.EmptyDurableCommit;
        self.scratch.copyFrom(&self.durable);
        try self.scratch.applyChangeRecord(bytes, &replay_scratch);
        self.records += ops;
        self.durable.copyFrom(&self.scratch);
    }
};

fn durability() !void {
    var encode: [1024]u8 = undefined;
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{ .durability_required = true, .encode_buffer = &encode };
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{ .store = store, .id = 1 };
    const observer = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    observer.* = .{ .store = store, .id = 2 };
    var out: DB.Result = .{};
    out.affected_rows = 73;
    if (connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, value TEXT)", &out)) |_| return error.UnloggedWrite else |err| try check(err == error.StorageUnavailable);
    try check(store.database.csn == 0 and out.affected_rows == 73);
    try quiescent(store);
    const probe = &struct { var static_fixture: Probe = undefined; }.static_fixture;
    probe.* = .{ .store = store };
    store.commit_ctx = probe;
    store.commit_fn = Probe.commit;
    try connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, value TEXT)", &out);
    try check(probe.calls == 1 and probe.records == 1 and store.database.csn == 1);
    try count(observer, 0);
    probe.observed = 0;
    try connection.execute("INSERT INTO t VALUES (1, 'one')", &out);
    try check(probe.calls == 2 and probe.records == 2 and store.database.csn == 2);
    try connection.beginTransaction();
    try connection.execute("INSERT INTO t VALUES (2, 'a;\nb')", &out);
    try connection.execute("UPDATE t SET value = 'changed' WHERE id = 1", &out);
    try count(connection, 2);
    try count(observer, 1);
    try check(probe.calls == 2);
    probe.observed = 1;
    try connection.commitTransaction();
    try check(probe.calls == 3 and probe.records == 4 and store.database.csn == 3);
    try count(observer, 2);
    try probe.durable.execute("SELECT * FROM t WHERE id = 2", &out);
    try check(equal(out.row(0)[1].text.slice(), "a;\nb"));
    // The COMMIT record carries both completed statements' row ops.
    try check(try DB.changeRecordOps(probe.last_batch[0..probe.last_length]) == 2);
    try probe.durable.execute("SELECT * FROM t WHERE id = 1", &out);
    try check(equal(out.row(0)[1].text.slice(), "changed"));
    try check(connection.tx == null);

    const calls = probe.calls;
    const csn = store.database.csn;
    // Read-only test (§4.6): a statement with no write never reaches the
    // hook, whether autocommit or in an explicit transaction; neither do
    // malformed or failed statements.
    try observer.execute("-- leading comment\n SELECT * FROM t", &out);
    try check(out.row_count == 2 and probe.calls == calls);
    try observer.beginTransaction();
    try count(observer, 2);
    try observer.commitTransaction();
    try check(probe.calls == calls and store.database.csn == csn);
    if (connection.execute("INSERT INTO t VALUES (1, 'duplicate')", &out)) |_| return error.DuplicateAccepted else |err| try check(err == error.PrimaryKeyViolation);
    if (connection.execute("SELECT * FROM t; DELETE FROM t", &out)) |_| return error.BatchCommandAccepted else |_| {}
    try check(probe.calls == calls and store.database.csn == csn);
    try connection.beginTransaction();
    try connection.execute("DELETE FROM t", &out);
    connection.disconnect();
    try count(observer, 2);
    try check(probe.calls == calls);
    try quiescent(store);
    // A mutation that matched no row has an empty write set: read-only too.
    try connection.execute("UPDATE t SET value = 'none' WHERE id = 99", &out);
    try check(probe.calls == calls and out.affected_rows == 0);

    // The hook runs before publication. Its error leaves both the public
    // database and caller result untouched, and poisons further writes.
    out.affected_rows = 91;
    probe.fail_after = 0;
    probe.observed = 2;
    if (connection.execute("DELETE FROM t", &out)) |_| return error.FailedWriteAcknowledged else |err| try check(err == error.InjectedStorageFailure);
    try check(store.storage_failed and store.database.csn == csn and out.affected_rows == 91);
    try count(observer, 2);
    try quiescent(store);
    const failed_calls = probe.calls;
    if (connection.execute("DELETE FROM t", &out)) |_| return error.PoisonedWriteAcknowledged else |err| try check(err == error.StorageUnavailable);
    try check(probe.calls == failed_calls);
    try count(observer, 2);
    // Reads still work while storage is unavailable.
    try label(observer, "SELECT * FROM t WHERE id = 1", "changed");
    // Recovery is the owner's responsibility; this test restores its fake sink.
    store.storage_failed = false;
    probe.fail_after = 1;
    try connection.beginTransaction();
    try connection.execute("INSERT INTO t VALUES (3, 'three')", &out);
    try connection.execute("DELETE FROM t WHERE id = 1", &out);
    if (connection.commitTransaction()) |_| return error.FailedTransactionAcknowledged else |err| try check(err == error.InjectedStorageFailure);
    // A failed COMMIT ends the transaction (rolled back), as in PostgreSQL.
    try check(connection.transactionStatus() == 'I' and store.storage_failed and store.database.csn == csn);
    try count(observer, 2);
    try probe.durable.execute("SELECT * FROM t", &out);
    try check(out.row_count == 2);
    try quiescent(store);

    // The encode buffer (transaction-bytes) bounds a record: overflow is
    // TransactionLogCapacity (53200) and nothing changes.
    store.storage_failed = false;
    probe.fail_after = null;
    store.encode_buffer = encode[0..16];
    if (connection.execute("UPDATE t SET value = 'too long for sixteen bytes'", &out)) |_| return error.LogCapacityIgnored else |err| try check(err == error.TransactionLogCapacity);
    try check(probe.calls == failed_calls + 1 and !store.storage_failed);
    try label(observer, "SELECT * FROM t WHERE id = 1", "changed");
    store.encode_buffer = &encode;
    try connection.beginTransaction();
    try count(connection, 2);
    try connection.commitTransaction();
    try check(store.database.csn == csn);
    try quiescent(store);
}

// Two transactions update the same row: the second waits, then applies its
// change to the first one's committed version (no lost update).
fn interleavings() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    a.* = Store.Connection{ .store = store, .id = 1 };
    const b = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    b.* = Store.Connection{ .store = store, .id = 2 };
    const observer = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    observer.* = Store.Connection{ .store = store, .id = 3 };
    var out: DB.Result = .{};
    try observer.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, value TEXT, n BIGINT)", &out);
    try observer.execute("INSERT INTO t VALUES (1, 'b', 0)", &out);
    for (0..256) |iteration| {
        // The second (waiting) writer always wins; its value alternates.
        const winner: []const u8 = if (iteration % 2 == 0) "b" else "a";
        const previous: []const u8 = if (iteration == 0 or iteration % 2 == 1) "b" else "a";
        const first_value: []const u8 = if (iteration % 2 == 0) "a" else "b";
        const first = if (iteration % 2 == 0) a else b;
        const second = if (iteration % 2 == 0) b else a;
        const first_sql = if (iteration % 2 == 0) "UPDATE t SET value = 'a', n = n + 1 WHERE id = 1" else "UPDATE t SET value = 'b', n = n + 1 WHERE id = 1";
        const second_sql = if (iteration % 2 == 0) "UPDATE t SET value = 'b', n = n + 1 WHERE id = 1" else "UPDATE t SET value = 'a', n = n + 1 WHERE id = 1";
        try first.beginTransaction();
        try second.beginTransaction();
        try first.execute(first_sql, &out);
        try blocks(second, second_sql, &out);
        try check(second.transactionStatus() == 'T');
        try observer.execute("SELECT * FROM t", &out);
        try check(out.row_count == 1 and equal(out.row(0)[1].text.slice(), previous));
        // The writer sees its own change; the waiter is still parked.
        try first.execute("SELECT * FROM t", &out);
        try check(equal(out.row(0)[1].text.slice(), first_value) and second.blocked());
        const csn = store.database.csn;
        try first.commitTransaction();
        try check(store.database.csn == csn + 1 and second.wakeReady());
        try second.execute(second_sql, &out);
        try check(out.affected_rows == 1 and !second.blocked());
        try second.commitTransaction();
        try check(first.transactionStatus() == 'I' and second.transactionStatus() == 'I');
        try observer.execute("SELECT * FROM t", &out);
        try check(out.row_count == 1 and equal(out.row(0)[1].text.slice(), winner));
        try check(out.row(0)[2].integer == @as(i64, @intCast(2 * (iteration + 1))));
        try check(store.database.csn == csn + 2);
    }
    try quiescent(store);
}

fn framing() !void {
    const malformed = [_][]const u8{
        &.{1},
        &.{ 1, 0 },
        &.{ 1, 0, 0 },
        &.{ 0, 0, 0, 0 },
        &.{ 1, 0, 0, 0 },
        &.{ 255, 255, 255, 255, 1 },
        &.{ 1, 0, 1, 0, 1 },
    };
    for (malformed) |bytes| {
        var iterator = store_module.BatchIterator{ .bytes = bytes };
        if (iterator.next()) |_| return error.MalformedBatchAccepted else |err| try check(err == error.InvalidCommitBatch);
    }
    var empty = store_module.BatchIterator{ .bytes = &.{} };
    try check((try empty.next()) == null);
    var valid = store_module.BatchIterator{ .bytes = &.{ 1, 0, 0, 0, 'a', 2, 0, 0, 0, 'b', 'c' } };
    try check(equal((try valid.next()).?, "a"));
    try check(equal((try valid.next()).?, "bc"));
    try check((try valid.next()) == null);
    var invalid_tail = store_module.BatchIterator{ .bytes = &.{ 1, 0, 0, 0, 'a', 1 } };
    try check(equal((try invalid_tail.next()).?, "a"));
    if (invalid_tail.next()) |_| return error.MalformedTailAccepted else |err| try check(err == error.InvalidCommitBatch);
}

const CountingSink = struct {
    calls: usize = 0,
    fail: bool = false,

    fn commit(context: ?*anyopaque, record: []const u8) anyerror!void {
        const self: *CountingSink = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.fail) return error.InjectedStorageFailure;
        _ = try DB.changeRecordOps(record);
    }
};

// Durable point writes persist one record each with no database copy (the
// store holds exactly one Raw; connections hold none).
fn mutationBoundaryStore() !void {
    var encode: [1024]u8 = undefined;
    var sink: CountingSink = .{};
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{ .durability_required = true, .commit_ctx = &sink, .commit_fn = CountingSink.commit, .encode_buffer = &encode };
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = Store.Connection{ .store = store, .id = 1 };
    var result: DB.Result = .{};
    try check(@sizeOf(Store.Connection) < DB.storageBytes() / 4);
    try connection.execute("CREATE TABLE t (id INT PRIMARY KEY, value TEXT)", &result);
    try connection.execute("INSERT INTO t VALUES (1, 'one')", &result);
    try connection.execute("UPDATE t SET value = 'two' WHERE id = 1", &result);
    try connection.execute("SELECT * FROM t WHERE id = 1", &result);
    try check(result.row_count == 1 and equal(result.row(0)[1].text.slice(), "two"));
    try check(sink.calls == 3 and store.database.csn == 3);
    if (connection.execute("INSERT INTO t VALUES (1, 'duplicate')", &result)) |_| return error.InvalidMutationPersisted else |err| try check(err == error.PrimaryKeyViolation);
    if (connection.execute("DELETE FROM t trailing", &result)) |_| return error.InvalidMutationPersisted else |err| try check(err == error.Syntax);
    try check(sink.calls == 3 and !store.storage_failed);
    sink.fail = true;
    result.affected_rows = 91;
    if (connection.execute("DELETE FROM t", &result)) |_| return error.CommitFailureIgnored else |err| try check(err == error.InjectedStorageFailure);
    try check(store.storage_failed and store.database.csn == 3 and result.affected_rows == 91);
    try connection.execute("SELECT * FROM t WHERE id = 1", &result);
    try check(result.row_count == 1 and equal(result.row(0)[1].text.slice(), "two"));
    try check(sink.calls == 4);
    store.storage_failed = false;
    sink.fail = false;
    try connection.beginTransaction();
    try connection.execute("INSERT INTO t VALUES (2, 'private')", &result);
    try connection.commitTransaction();
    try check(store.database.csn == 4 and sink.calls == 5);
    try quiescent(store);
}

fn setup(store: *Store, connection: *Store.Connection) !void {
    var out: DB.Result = .{};
    _ = store;
    try connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, value TEXT, n BIGINT)", &out);
    try connection.execute("INSERT INTO t VALUES (1, 'one', 0)", &out);
    try connection.execute("INSERT INTO t VALUES (2, 'two', 0)", &out);
    try connection.execute("INSERT INTO t VALUES (3, 'three', 0)", &out);
}

// §4.4/§4.5 contracts: park-then-cancel and park-and-re-deliver.
fn parking() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    a.* = Store.Connection{ .store = store, .id = 1 };
    const b = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    b.* = Store.Connection{ .store = store, .id = 2 };
    const observer = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    observer.* = Store.Connection{ .store = store, .id = 3 };
    var out: DB.Result = .{};
    try setup(store, observer);
    const base = store.database.usage();
    try check(base.pending_versions == 0);

    // Park-and-re-deliver: B updates row 1, parks on row 2 (held by A), A
    // commits, the same bytes resume: three rows, UPDATE 3, row 2 re-read.
    try a.beginTransaction();
    try a.execute("UPDATE t SET n = 9 WHERE id = 2", &out);
    try blocks(b, "UPDATE t SET n = n + 1", &out);
    // A's new version and mark, plus B's applied row 1 (version and mark).
    try check(store.database.usage().pending_versions == 4);
    try check(store.database.usage().transactions == 2);
    try a.commitTransaction();
    try b.execute("UPDATE t SET n = n + 1", &out);
    try check(out.affected_rows == 3 and out.command == .update);
    try observer.execute("SELECT n FROM t ORDER BY id", &out);
    try check(out.row_count == 3 and out.row(0)[0].integer == 1 and out.row(1)[0].integer == 10 and out.row(2)[0].integer == 1);
    try quiescent(store);

    // Park-then-cancel inside a block: the statement had applied row 1. The
    // engine aborts exactly the statement subtransaction (test_sql_mvcc
    // checks the transaction keeps its earlier insert); the store then
    // applies PostgreSQL's error rule: the block fails (status E) and its
    // work and locks are released at error time, so waiters proceed.
    try b.beginTransaction();
    try b.execute("INSERT INTO t VALUES (4, 'four', 0)", &out);
    try a.beginTransaction();
    try a.execute("UPDATE t SET n = 50 WHERE id = 2", &out);
    const before = store.database.usage();
    try blocks(b, "UPDATE t SET n = n + 1 WHERE id < 4", &out);
    try check(store.database.usage().pending_versions == before.pending_versions + 2);
    b.requestCancel();
    try check(b.wakeReady());
    if (b.execute("UPDATE t SET n = n + 1 WHERE id < 4", &out)) |_| return error.CancelIgnored else |err| try check(err == error.QueryCanceled);
    try check(b.transactionStatus() == 'E' and !b.blocked());
    // The failed block released everything; a's work is untouched.
    try check(store.database.usage().pending_versions == before.pending_versions - 1);
    try a.commitTransaction();
    try b.rollbackTransaction();
    try observer.execute("SELECT n FROM t ORDER BY id", &out);
    try check(out.row_count == 3 and out.row(0)[0].integer == 1 and out.row(1)[0].integer == 50);
    try quiescent(store);

    // Park-then-cancel in autocommit: status I, nothing left behind.
    try a.beginTransaction();
    try a.execute("UPDATE t SET n = 60 WHERE id = 3", &out);
    try blocks(b, "UPDATE t SET n = 0", &out);
    try check(b.transactionStatus() == 'I');
    b.requestCancel();
    if (b.execute("UPDATE t SET n = 0", &out)) |_| return error.CancelIgnored else |err| try check(err == error.QueryCanceled);
    try check(b.transactionStatus() == 'I' and b.tx == null);
    try a.commitTransaction();
    try observer.execute("SELECT n FROM t ORDER BY id", &out);
    try check(out.row(0)[0].integer == 1 and out.row(2)[0].integer == 60);
    try quiescent(store);

    // Disconnect while parked aborts the statement and releases its locks.
    try a.beginTransaction();
    try a.execute("DELETE FROM t WHERE id = 1", &out);
    try blocks(b, "UPDATE t SET n = 7 WHERE id = 1", &out);
    b.disconnect();
    try check(!b.blocked());
    try a.rollbackTransaction();
    try quiescent(store);

    // Unique-key race: an INSERT of a key held by a live inserter waits;
    // commit -> 23505, rollback -> INSERT succeeds.
    try a.beginTransaction();
    try a.execute("INSERT INTO t VALUES (5, 'a', 0)", &out);
    try blocks(b, "INSERT INTO t VALUES (5, 'b', 0)", &out);
    try a.commitTransaction();
    if (b.execute("INSERT INTO t VALUES (5, 'b', 0)", &out)) |_| return error.DuplicateAccepted else |err| try check(err == error.PrimaryKeyViolation);
    try a.beginTransaction();
    try a.execute("INSERT INTO t VALUES (6, 'a', 0)", &out);
    try blocks(b, "INSERT INTO t VALUES (6, 'b', 0)", &out);
    try a.rollbackTransaction();
    try b.execute("INSERT INTO t VALUES (6, 'b', 0)", &out);
    try check(out.affected_rows == 1);
    try label(observer, "SELECT * FROM t WHERE id = 6", "b");
    try quiescent(store);

    // A re-delivered statement must be the parked one.
    try a.beginTransaction();
    try a.execute("UPDATE t SET n = 1 WHERE id = 1", &out);
    try blocks(b, "UPDATE t SET n = 2 WHERE id = 1", &out);
    if (b.execute("UPDATE t SET n = 3 WHERE id = 1", &out)) |_| return error.FingerprintIgnored else |err| try check(err == error.QueryCanceled);
    try a.rollbackTransaction();
    try quiescent(store);
}

// A statement parked on a row keeps its place for it (RAMSQL isolation LK9):
// after the holder commits and before the parked statement is re-delivered,
// a later request for that row waits behind it (NOWAIT 55P03, SKIP LOCKED
// skips it), as PostgreSQL's waiter holds the tuple lock while it sleeps.
// Waiters for one row run in wait order; a holder re-locks or updates in
// place.
fn rowWaitQueue() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    a.* = Store.Connection{ .store = store, .id = 1 };
    const b = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    b.* = Store.Connection{ .store = store, .id = 2 };
    const c = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    c.* = Store.Connection{ .store = store, .id = 3 };
    const d = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    d.* = Store.Connection{ .store = store, .id = 4 };
    var out: DB.Result = .{};
    try setup(store, c);

    // LK9: B locks row 1, parks on row 2 (A's); A commits; B not re-run yet.
    try a.beginTransaction();
    try a.execute("SELECT id FROM t WHERE id = 2 FOR UPDATE", &out);
    try b.beginTransaction();
    try blocks(b, "SELECT id FROM t ORDER BY id LIMIT 2 FOR UPDATE", &out);
    try a.commitTransaction();
    try check(b.wakeReady() and b.blocked());
    try c.execute("SELECT id FROM t WHERE id = 3 FOR UPDATE NOWAIT", &out);
    try check(out.row_count == 1 and out.row(0)[0].integer == 3);
    if (c.execute("SELECT id FROM t WHERE id = 2 FOR UPDATE NOWAIT", &out)) |_| return error.RowQueueJumped else |err| try check(err == error.LockNotAvailable);
    try c.execute("SELECT id FROM t ORDER BY id FOR UPDATE SKIP LOCKED", &out);
    try check(out.row_count == 1 and out.row(0)[0].integer == 3);
    // A plain reader is not queued; a writer waits behind B.
    try c.execute("SELECT id FROM t WHERE id = 2", &out);
    try check(out.row_count == 1);
    try blocks(d, "UPDATE t SET n = 5 WHERE id = 2", &out);
    // B runs again and keeps both rows; D now waits for B's transaction.
    try b.execute("SELECT id FROM t ORDER BY id LIMIT 2 FOR UPDATE", &out);
    try check(out.row_count == 2 and out.row(0)[0].integer == 1 and out.row(1)[0].integer == 2);
    if (c.execute("SELECT id FROM t WHERE id = 2 FOR UPDATE NOWAIT", &out)) |_| return error.RowLockLost else |err| try check(err == error.LockNotAvailable);
    try check(d.wakeReady());
    try blocks(d, "UPDATE t SET n = 5 WHERE id = 2", &out);
    try b.commitTransaction();
    try check(d.wakeReady());
    try d.execute("UPDATE t SET n = 5 WHERE id = 2", &out);
    try check(out.affected_rows == 1);
    try quiescent(store);

    // Two waiters for one row: the later one, re-delivered first, waits
    // behind the earlier one, which then gets the row.
    try a.beginTransaction();
    try a.execute("SELECT id FROM t WHERE id = 1 FOR UPDATE", &out);
    try b.beginTransaction();
    try blocks(b, "SELECT id FROM t WHERE id = 1 FOR UPDATE", &out);
    try blocks(c, "SELECT id FROM t WHERE id = 1 FOR UPDATE", &out);
    try a.commitTransaction();
    try check(b.wakeReady() and c.wakeReady());
    try blocks(c, "SELECT id FROM t WHERE id = 1 FOR UPDATE", &out);
    try b.execute("SELECT id FROM t WHERE id = 1 FOR UPDATE", &out);
    try check(out.row_count == 1);
    try blocks(c, "SELECT id FROM t WHERE id = 1 FOR UPDATE", &out);
    try b.commitTransaction();
    try c.execute("SELECT id FROM t WHERE id = 1 FOR UPDATE", &out);
    try check(out.row_count == 1);
    try quiescent(store);

    // A holder upgrades in place although a waiter queued for the row.
    try b.beginTransaction();
    try b.execute("SELECT id FROM t WHERE id = 3 FOR SHARE", &out);
    try blocks(c, "SELECT id FROM t WHERE id = 3 FOR UPDATE", &out);
    try b.execute("SELECT id FROM t WHERE id = 3 FOR UPDATE", &out);
    try check(out.row_count == 1);
    try b.commitTransaction();
    try c.execute("SELECT id FROM t WHERE id = 3 FOR UPDATE", &out);
    try check(out.row_count == 1);
    try quiescent(store);

    // The writer a statement waits for updates its row again in place.
    try a.beginTransaction();
    try a.execute("UPDATE t SET n = 1 WHERE id = 3", &out);
    try blocks(b, "UPDATE t SET n = n + 10 WHERE id = 3", &out);
    try a.execute("UPDATE t SET n = 2 WHERE id = 3", &out);
    try check(out.affected_rows == 1);
    try a.commitTransaction();
    try b.execute("UPDATE t SET n = n + 10 WHERE id = 3", &out);
    try check(out.affected_rows == 1);
    try c.execute("SELECT n FROM t WHERE id = 3", &out);
    try check(out.row(0)[0].integer == 12);
    try quiescent(store);

    // A canceled waiter leaves the queue: the row is free again.
    try a.beginTransaction();
    try a.execute("SELECT id FROM t WHERE id = 2 FOR UPDATE", &out);
    try b.beginTransaction();
    try blocks(b, "SELECT id FROM t WHERE id = 2 FOR UPDATE", &out);
    try a.commitTransaction();
    b.requestCancel();
    if (b.execute("SELECT id FROM t WHERE id = 2 FOR UPDATE", &out)) |_| return error.CancelIgnored else |err| try check(err == error.QueryCanceled);
    try b.rollbackTransaction();
    try c.execute("SELECT id FROM t WHERE id = 2 FOR UPDATE NOWAIT", &out);
    try check(out.row_count == 1);
    try quiescent(store);
}

fn timers() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    a.* = Store.Connection{ .store = store, .id = 1 };
    const b = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    b.* = Store.Connection{ .store = store, .id = 2 };
    const observer = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    observer.* = Store.Connection{ .store = store, .id = 3 };
    var out: DB.Result = .{};
    try setup(store, observer);
    const ms: i64 = 1000000;

    // lock_timeout -> 55P03 once its deadline passes while still blocked.
    try b.execute("SET lock_timeout = '200ms'", &out);
    try check(out.command == .set);
    try b.execute("SHOW lock_timeout", &out);
    try check(out.row_count == 1 and equal(out.row(0)[0].text.slice(), "200ms") and equal(out.column_names[0].slice(), "lock_timeout"));
    try a.beginTransaction();
    try a.execute("UPDATE t SET n = 1 WHERE id = 1", &out);
    store.now_ns = 1000 * ms;
    try blocks(b, "UPDATE t SET n = 2 WHERE id = 1", &out);
    try check(b.nextDeadline().? == 1200 * ms and !b.wakeReady());
    store.now_ns = 1199 * ms;
    try check(!b.wakeReady());
    store.now_ns = 1200 * ms;
    try check(b.wakeReady());
    if (b.execute("UPDATE t SET n = 2 WHERE id = 1", &out)) |_| return error.TimeoutIgnored else |err| try check(err == error.LockNotAvailable);
    try b.execute("RESET lock_timeout", &out);
    try b.execute("SHOW lock_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "0"));

    // statement_timeout -> 57014.
    try b.execute("SET statement_timeout TO 1000", &out);
    try b.execute("SHOW statement_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "1s"));
    try blocks(b, "UPDATE t SET n = 3 WHERE id = 1", &out);
    store.now_ns += 1000 * ms;
    if (b.execute("UPDATE t SET n = 3 WHERE id = 1", &out)) |_| return error.TimeoutIgnored else |err| try check(err == error.QueryCanceled);
    try b.execute("SET statement_timeout = 0", &out);

    // NOWAIT and SKIP LOCKED.
    if (b.execute("SELECT id FROM t WHERE id = 1 FOR UPDATE NOWAIT", &out)) |_| return error.NowaitIgnored else |err| try check(err == error.LockNotAvailable);
    try b.execute("SELECT id FROM t ORDER BY id FOR UPDATE SKIP LOCKED", &out);
    try check(out.row_count == 2 and out.row(0)[0].integer == 2);
    try a.commitTransaction();
    try quiescent(store);

    // Deadlock: A waits for B, then B waits for A; A's one-time check after
    // deadlock_timeout finds the cycle and A is the victim (40P01).
    try a.beginTransaction();
    try b.beginTransaction();
    try a.execute("UPDATE t SET n = 10 WHERE id = 1", &out);
    try b.execute("UPDATE t SET n = 20 WHERE id = 2", &out);
    store.now_ns = 5000 * ms;
    try blocks(a, "UPDATE t SET n = 11 WHERE id = 2", &out);
    store.now_ns = 5300 * ms;
    try blocks(b, "UPDATE t SET n = 21 WHERE id = 1", &out);
    try check(a.nextDeadline().? == 6000 * ms);
    store.now_ns = 6000 * ms;
    try check(a.wakeReady() and !b.wakeReady());
    if (a.execute("UPDATE t SET n = 11 WHERE id = 2", &out)) |_| return error.DeadlockIgnored else |err| try check(err == error.DeadlockDetected);
    try check(a.transactionStatus() == 'E');
    // The victim's locks are gone, so the survivor proceeds and commits.
    try check(b.wakeReady());
    try b.execute("UPDATE t SET n = 21 WHERE id = 1", &out);
    try check(out.affected_rows == 1);
    try b.commitTransaction();
    try a.rollbackTransaction();
    try observer.execute("SELECT n FROM t ORDER BY id", &out);
    try check(out.row(0)[0].integer == 21 and out.row(1)[0].integer == 20);
    try quiescent(store);

    // FOR SHARE is shared; FOR UPDATE and writers wait for it.
    try a.beginTransaction();
    try b.beginTransaction();
    try a.execute("SELECT id FROM t WHERE id = 1 FOR SHARE", &out);
    try b.execute("SELECT id FROM t WHERE id = 1 FOR SHARE", &out);
    try check(out.row_count == 1 and store.database.usage().row_locks == 1);
    try blocks(observer, "UPDATE t SET n = 0 WHERE id = 1", &out);
    try a.commitTransaction();
    try blocks(observer, "UPDATE t SET n = 0 WHERE id = 1", &out);
    try b.commitTransaction();
    try observer.execute("UPDATE t SET n = 0 WHERE id = 1", &out);
    try check(out.affected_rows == 1);
    try quiescent(store);

    // SET LOCAL ends with the transaction; ROLLBACK reverts SET.
    try b.beginTransaction();
    try b.execute("SET LOCAL lock_timeout = '5s'", &out);
    try b.execute("SHOW lock_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "5s"));
    try b.commitTransaction();
    try b.execute("SHOW lock_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "0"));
    try b.beginTransaction();
    try b.execute("SET lock_timeout = 300", &out);
    try b.rollbackTransaction();
    try b.execute("SHOW lock_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "0"));
    try b.execute("SHOW transaction_isolation", &out);
    try check(equal(out.row(0)[0].text.slice(), "read committed"));
    // Isolation levels are engine transaction modes (tx-session lane).
    try b.execute("BEGIN ISOLATION LEVEL SERIALIZABLE", &out);
    try b.execute("SHOW transaction_isolation", &out);
    try check(equal(out.row(0)[0].text.slice(), "serializable"));
    try b.execute("ROLLBACK", &out);
    // Outside a block SET TRANSACTION only warns.
    try b.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", &out);
    try b.execute("SHOW transaction_isolation", &out);
    try check(equal(out.row(0)[0].text.slice(), "read committed"));
    try check(b.transactionStatus() == 'I');
    const startup = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    startup.* = .{ .store = store, .id = 9 };
    try startup.startupParameter("options", "-c statement_timeout=1000 -c lock_timeout=2s -c check_function_bodies=off");
    try startup.execute("SHOW statement_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "1s"));
    try startup.execute("SET statement_timeout = 5", &out);
    try startup.execute("RESET ALL", &out);
    try startup.execute("SHOW lock_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "2s"));
    try startup.execute("SHOW check_function_bodies", &out);
    try check(equal(out.row(0)[0].text.slice(), "off"));
    try startup.execute("BEGIN", &out);
    try startup.execute("SET LOCAL check_function_bodies = on", &out);
    try startup.execute("SAVEPOINT settings", &out);
    try startup.execute("SET check_function_bodies = off", &out);
    try startup.execute("ROLLBACK TO settings", &out);
    try startup.execute("SHOW check_function_bodies", &out);
    try check(equal(out.row(0)[0].text.slice(), "on"));
    try startup.execute("COMMIT", &out);
    try startup.execute("SHOW check_function_bodies", &out);
    try check(equal(out.row(0)[0].text.slice(), "off"));
    try b.execute("SHOW check_function_bodies", &out);
    try check(equal(out.row(0)[0].text.slice(), "on"));
}

fn savepoints() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    a.* = Store.Connection{ .store = store, .id = 1 };
    const b = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    b.* = Store.Connection{ .store = store, .id = 2 };
    var out: DB.Result = .{};
    try setup(store, a);
    if (a.execute("SAVEPOINT s", &out)) |_| return error.SavepointOutsideBlock else |err| try check(err == error.NoActiveTransaction);
    try a.beginTransaction();
    try a.execute("SAVEPOINT s1", &out);
    try check(out.command == .savepoint);
    try a.execute("UPDATE t SET value = 'x' WHERE id = 1", &out);
    try a.execute("SAVEPOINT s2", &out);
    try a.execute("UPDATE t SET value = 'y' WHERE id = 2", &out);
    try a.execute("ROLLBACK TO SAVEPOINT s1", &out);
    try check(out.command == .rollback);
    try label(a, "SELECT * FROM t WHERE id = 1", "one");
    // The row lock taken after s1 is gone: another writer proceeds.
    try b.execute("UPDATE t SET value = 'b' WHERE id = 1", &out);
    try check(out.affected_rows == 1);
    // Repeated names: the newest wins; RELEASE then ROLLBACK TO -> 3B001.
    try a.execute("SAVEPOINT r", &out);
    try a.execute("UPDATE t SET value = 'r1' WHERE id = 3", &out);
    try a.execute("SAVEPOINT r", &out);
    try a.execute("UPDATE t SET value = 'r2' WHERE id = 3", &out);
    try a.execute("ROLLBACK TO r", &out);
    try label(a, "SELECT * FROM t WHERE id = 3", "r1");
    try a.execute("RELEASE SAVEPOINT r", &out);
    try check(out.command == .release);
    try a.execute("RELEASE r", &out);
    if (a.execute("ROLLBACK TO r", &out)) |_| return error.ReleasedSavepoint else |err| try check(err == error.SavepointNotFound);
    try check(a.transactionStatus() == 'E');
    try a.execute("ROLLBACK TO s1", &out);
    try check(a.transactionStatus() == 'T');
    // A statement error then ROLLBACK TO returns to T with the earlier data.
    try a.execute("UPDATE t SET value = 'kept' WHERE id = 2", &out);
    try a.execute("SAVEPOINT e", &out);
    try a.execute("UPDATE t SET value = 'lost' WHERE id = 2", &out);
    if (a.execute("INSERT INTO t VALUES (1, 'dup', 0)", &out)) |_| return error.DuplicateAccepted else |err| try check(err == error.PrimaryKeyViolation);
    try check(a.transactionStatus() == 'E');
    if (a.execute("SELECT * FROM t", &out)) |_| return error.FailedBlockRead else |err| try check(err == error.TransactionFailed);
    try a.execute("ROLLBACK TO SAVEPOINT e", &out);
    try check(a.transactionStatus() == 'T');
    try label(a, "SELECT * FROM t WHERE id = 2", "kept");
    // DDL inside a rolled-back savepoint disappears; settings revert too.
    try a.execute("SAVEPOINT ddl", &out);
    try a.execute("SET lock_timeout = 900", &out);
    try a.execute("CREATE TABLE u (id INTEGER)", &out);
    try a.execute("INSERT INTO u VALUES (1)", &out);
    try a.execute("ROLLBACK TO ddl", &out);
    try a.execute("SHOW lock_timeout", &out);
    try check(equal(out.row(0)[0].text.slice(), "0"));
    if (a.execute("SELECT * FROM u", &out)) |_| return error.TableSurvived else |err| try check(err == error.TableNotFound);
    try check(a.transactionStatus() == 'E');
    try a.execute("ROLLBACK TO ddl", &out);
    try a.commitTransaction();
    try label(b, "SELECT * FROM t WHERE id = 2", "kept");
    try label(b, "SELECT * FROM t WHERE id = 1", "b");
    try quiescent(store);

    // Transactional DDL across sessions: an uncommitted CREATE is invisible,
    // ROLLBACK removes it, ROLLBACK of DROP restores the table and rows.
    try a.beginTransaction();
    try a.execute("CREATE TABLE u (id INTEGER PRIMARY KEY)", &out);
    try a.execute("INSERT INTO u VALUES (1)", &out);
    if (b.execute("SELECT * FROM u", &out)) |_| return error.UncommittedTableVisible else |err| try check(err == error.TableNotFound);
    try a.rollbackTransaction();
    if (b.execute("SELECT * FROM u", &out)) |_| return error.RolledBackTableVisible else |err| try check(err == error.TableNotFound);
    try a.beginTransaction();
    try a.execute("DROP TABLE t", &out);
    // The dropper no longer resolves the name (describe never fails the block).
    if (a.describe("SELECT * FROM t", &out)) |_| return error.DroppedTableVisible else |err| try check(err == error.TableNotFound);
    try blocks(b, "SELECT * FROM t", &out);
    try a.rollbackTransaction();
    try b.execute("SELECT * FROM t", &out);
    try check(out.row_count == 3);
    try quiescent(store);
}

var query_clock_ns: i64 = 0;
fn queryClock() i64 {
    query_clock_ns += 100000;
    return query_clock_ns;
}

const RunningCancel = struct {
    connection: *Store.Connection,
    calls: usize = 0,
    saw_private_changes: bool = false,

    fn poll(context: ?*anyopaque, id: u64) void {
        const self: *RunningCancel = @ptrCast(@alignCast(context.?));
        if (id != self.connection.id) return;
        self.calls += 1;
        if (self.calls == 16) {
            self.saw_private_changes = self.connection.store.database.usage().pending_versions != 0;
            self.connection.requestCancel();
        }
    }
};

fn runningControl() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = Store.Connection{ .store = store, .id = 1 };
    var result: DB.Result = .{};
    try connection.execute("CREATE TABLE t (id INT PRIMARY KEY, value INT)", &result);
    try connection.execute("INSERT INTO t VALUES (1, 10), (2, 20), (3, 30), (4, 40), (5, 50), (6, 60), (7, 70), (8, 80)", &result);
    const queries = [_][]const u8{
        "SELECT * FROM t WHERE id > 0", "SELECT id FROM t ORDER BY id DESC",
        "SELECT COUNT(*) FROM t", "SELECT a.id FROM t a CROSS JOIN t b WHERE a.id = 99",
        "UPDATE t SET value = value + 1", "DELETE FROM t",
    };
    for (queries) |source| {
        try connection.execute("SELECT * FROM t ORDER BY id", &result);
        result.affected_rows = 97;
        store.max_query_work = 5;
        if (connection.execute(source, &result)) |_| return error.WorkLimitIgnored else |err| try check(err == error.QueryWorkLimit);
        try check(result.row_count == 8 and result.affected_rows == 97 and result.row(0)[1].integer == 10);
        try check(!connection.running_statement and store.database.session.control == null);
        try quiescent(store);
        store.max_query_work = 0;
        try connection.execute("SELECT * FROM t ORDER BY id", &result);
        try check(result.row_count == 8);
        for (0..8) |row| try check(result.row(row)[1].integer == @as(i64, @intCast((row + 1) * 10)));
    }
    // A live clock expires during evaluation, without a lock wait. Changes
    // made before the interrupt are undone by the statement subtransaction.
    try connection.execute("SET statement_timeout = 1", &result);
    connection.execution.poll_interval = 1;
    store.monotonic_clock = queryClock;
    query_clock_ns = 0;
    if (connection.execute("UPDATE t SET value = value + 1", &result)) |_| return error.RunningDeadlineIgnored else |err| {
        try check(err == error.QueryCanceled);
        try told(connection, err, "canceling statement due to statement timeout");
    }
    try check(connection.execution.used > 1);
    try quiescent(store);
    store.monotonic_clock = null;
    try connection.execute("SET statement_timeout = 0", &result);

    var cancel = RunningCancel{ .connection = connection };
    store.interrupt_context = &cancel;
    store.interrupt_poll = RunningCancel.poll;
    if (connection.execute("UPDATE t SET value = value + 1", &result)) |_| return error.RunningCancelIgnored else |err| {
        try check(err == error.QueryCanceled);
        try told(connection, err, "canceling statement due to user request");
    }
    try check(cancel.calls == 16 and cancel.saw_private_changes and !connection.running_statement);
    try quiescent(store);
    // A cancel request and a passed statement deadline at the same poll:
    // the timeout is what the client is told (ProcessInterrupts reports a
    // timeout before a user's request).
    try connection.execute("SET statement_timeout = 1", &result);
    var both = RunningBoth{ .connection = connection };
    store.interrupt_context = &both;
    store.interrupt_poll = RunningBoth.poll;
    if (connection.execute("UPDATE t SET value = value + 1", &result)) |_| return error.RunningCancelIgnored else |err| {
        try check(err == error.QueryCanceled and both.calls == 16);
        try told(connection, err, "canceling statement due to statement timeout");
    }
    try quiescent(store);
    try connection.execute("SET statement_timeout = 0", &result);
    store.interrupt_poll = null;
    try connection.execute("SELECT * FROM t ORDER BY id", &result);
    for (0..8) |row| try check(result.row(row)[1].integer == @as(i64, @intCast((row + 1) * 10)));

    // Cancellation during an explicit transaction keeps its failed-block rules.
    try connection.beginTransaction();
    store.max_query_work = 5;
    if (connection.execute("DELETE FROM t", &result)) |_| return error.BudgetedTransactionPublished else |err| try check(err == error.QueryWorkLimit);
    try check(connection.transactionStatus() == 'E');
    try connection.rollbackTransaction();
    store.max_query_work = 0;
    try count(connection, 8);
    try quiescent(store);
}

/// At one poll both a cancel request and a passed statement deadline.
const RunningBoth = struct {
    connection: *Store.Connection,
    calls: usize = 0,

    fn poll(context: ?*anyopaque, id: u64) void {
        const self: *RunningBoth = @ptrCast(@alignCast(context.?));
        if (id != self.connection.id) return;
        self.calls += 1;
        if (self.calls == 16) {
            self.connection.requestCancel();
            self.connection.store.now_ns += 10000000;
        }
    }
};

/// What the client is told about the statement that just failed with `err`.
fn told(connection: *Store.Connection, err: anyerror, text: []const u8) !void {
    const report = connection.errorReport(err) orelse return error.EndingNotDescribed;
    if (!std.mem.eql(u8, report.text(.message), text)) std.debug.print("told: {s}\n", .{report.text(.message)});
    try check(std.mem.eql(u8, report.text(.message), text));
}

const RunningTransactionDeadline = struct {
    store: *Store,
    calls: usize = 0,
    saw_private_changes: bool = false,

    fn poll(context: ?*anyopaque, _: u64) void {
        const self: *RunningTransactionDeadline = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.calls == 16) {
            self.saw_private_changes = self.store.database.usage().pending_versions != 0;
            self.store.now_ns += 10000000;
        }
    }
};

fn runningTransactionTimeout() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{ .store = store, .id = 1 };
    var result: DB.Result = .{};
    try connection.execute("CREATE TABLE t (id INT PRIMARY KEY, value INT)", &result);
    try connection.execute("INSERT INTO t VALUES (1, 10), (2, 20), (3, 30), (4, 40), (5, 50), (6, 60), (7, 70), (8, 80)", &result);
    try connection.execute("SET statement_timeout = 1", &result);
    try connection.execute("SET transaction_timeout = 2", &result);
    connection.execution.poll_interval = 1;
    var advance: RunningTransactionDeadline = .{ .store = store };
    store.interrupt_context = &advance;
    store.interrupt_poll = RunningTransactionDeadline.poll;
    if (connection.execute("UPDATE t SET value = value + 100", &result)) |_| return error.RunningDeadlineIgnored else |err| try check(err == error.QueryCanceled);
    try check(advance.calls == 16 and advance.saw_private_changes and connection.transactionDeadline() == null);
    try quiescent(store);
    try connection.execute("SET transaction_timeout = 1", &result);
    try connection.beginTransaction();
    try check(connection.transactionDeadline() == store.now_ns + 1000000);
    advance.calls = 0;
    if (connection.execute("UPDATE t SET value = value + 100", &result)) |_| return error.RunningTransactionDeadlineIgnored else |err| try check(err == error.TransactionTimeout);
    connection.terminateTimedOut();
    try quiescent(store);
    try check(connection.id == 0);
    store.interrupt_poll = null;
    const witness = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    witness.* = .{ .store = store, .id = 2 };
    try witness.execute("SELECT * FROM t ORDER BY id", &result);
    for (0..8) |row| try check(result.row(row)[1].integer == @as(i64, @intCast((row + 1) * 10)));
}

fn interleavedCommitOwner() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const owner = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    owner.* = .{ .store = store, .id = 1 };
    const peer = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    peer.* = .{ .store = store, .id = 2 };
    var result: DB.Result = .{};
    try owner.beginTransaction();
    try owner.execute("SET LOCAL search_path TO public", &result);
    try owner.execute("LISTEN owner_channel", &result);
    try peer.execute("SELECT 1", &result);
    try owner.commitTransaction();

    try owner.execute("SHOW search_path", &result);
    try check(result.row_count == 1 and result.row(0)[0] == .text);
    try check(equal(result.row(0)[0].text.slice(), "\"$user\", public"));
    try peer.execute("NOTIFY owner_channel, 'actual owner'", &result);
    var message: Store.Connection.Notification = undefined;
    try check(owner.takeNotification(&message));
    try check(equal(message.payloadSlice(), "actual owner"));
    try check(!peer.takeNotification(&message));
}

fn xmlInputSetting() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const document = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    document.* = .{ .store = store, .id = 1 };
    const content = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    content.* = .{ .store = store, .id = 2 };
    var out: DB.Result = .{};
    const fragment = "SELECT 'before<r/>after'::xml";
    try document.execute("SHOW xmloption", &out);
    try check(equal(out.row(0)[0].text.slice(), "content"));
    try document.execute("BEGIN", &out);
    try document.execute("SET LOCAL XML OPTION DOCUMENT", &out);
    try document.execute("SELECT current_setting('xmloption')", &out);
    try check(equal(out.row(0)[0].text.slice(), "document"));
    try document.execute("SELECT XMLPARSE(CONTENT 'before<r/>after')", &out);
    try check(equal(out.row(0)[0].xml.slice(), "before<r/>after"));
    if (document.execute(fragment, &out)) |_| return error.FragmentAcceptedAsDocument else |err| try check(err == error.InvalidXmlDocument);
    try document.execute("ROLLBACK", &out);
    try document.execute(fragment, &out);
    try check(equal(out.row(0)[0].xml.slice(), "before<r/>after"));
    try document.startupParameter("options", "-c xmloption=document");
    try document.execute("SET xmloption = content", &out);
    try document.execute("RESET xmloption", &out);
    try document.execute("SHOW xmloption", &out);
    try check(equal(out.row(0)[0].text.slice(), "document"));
    try content.execute(fragment, &out);
    try check(equal(out.row(0)[0].xml.slice(), "before<r/>after"));
    try document.execute("CREATE TABLE markup (payload XML)", &out);
    _ = try document.copyBegin("COPY markup FROM STDIN");
    const fields = [_]?[]const u8{"<a/><b/>"};
    if (document.copyRow("COPY markup FROM STDIN", &fields)) |_| return error.InvalidCopyDocumentAccepted else |err| try check(err == error.InvalidXmlDocument);
    try quiescent(store);
}

/// standard_conforming_strings = off (types lane): '...' reads backslash
/// escapes, the setting is reported, U&'...' is refused (0A000), and
/// escape_string_warning's WARNING carries the literal's position.
fn nonstandardStrings() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{ .store = store, .id = 1 };
    var out: DB.Result = .{};
    try check(connection.standardConformingStrings());
    try connection.execute("SET standard_conforming_strings = off", &out);
    try check(!connection.standardConformingStrings());
    try connection.execute("SHOW standard_conforming_strings", &out);
    try check(equal(out.row(0)[0].text.slice(), "off"));
    try connection.execute("SELECT 'a\\\\b', 'c\\'d'", &out);
    try check(equal(out.row(0)[0].text.slice(), "a\\b") and equal(out.row(0)[1].text.slice(), "c'd"));
    const first = connection.takeNotice() orelse return error.MissingEscapeWarning;
    try check(first.level == .warning and equal(first.state, "22P06") and first.position == 8);
    try check(equal(first.message, "nonstandard use of \\\\ in a string literal"));
    try check(equal(first.hint, "Use the escape string syntax for backslashes, e.g., E'\\\\'."));
    const second = connection.takeNotice() orelse return error.MissingEscapeWarning;
    try check(equal(second.message, "nonstandard use of \\' in a string literal") and second.position == 16);
    try check(connection.takeNotice() == null);
    if (connection.execute("SELECT U&'d\\0061t'", &out)) |_| return error.UnsafeUnicodeAccepted else |err| try check(err == error.UnsupportedStatement);
    // A PL/pgSQL expression's literal: the warning is about the internal
    // query (plpgsql.sql's strtest).
    try connection.execute("CREATE FUNCTION strtest() RETURNS text AS $$ begin return 'foo\\\\bar'; end $$ LANGUAGE plpgsql", &out);
    while (connection.takeNotice() != null) {}
    try connection.execute("SELECT strtest()", &out);
    try check(equal(out.row(0)[0].text.slice(), "foo\\bar"));
    const inner = connection.takeNotice() orelse return error.MissingEscapeWarning;
    try check(inner.level == .warning and equal(inner.state, "22P06") and inner.position == 0);
    try check(equal(inner.message, "nonstandard use of \\\\ in a string literal"));
    try check(equal(inner.internal_query, "'foo\\\\bar'") and inner.internal_position == 1);
    try check(connection.takeNotice() == null);
    try connection.execute("SET escape_string_warning = off", &out);
    try connection.execute("SELECT 'x\\ty'", &out);
    try check(equal(out.row(0)[0].text.slice(), "x\ty"));
    try check(connection.takeNotice() == null);
    try connection.execute("SET standard_conforming_strings = on", &out);
    try connection.execute("SELECT 'x\\ty'", &out);
    try check(equal(out.row(0)[0].text.slice(), "x\\ty"));
    if (connection.execute("SET standard_conforming_strings = maybe", &out)) |_| return error.BadSettingAccepted else |_| {}
    try quiescent(store);
}

fn clientNotices() !void {

    const Level = store_module.ClientMessageLevel;
    try check(Level.info.visibleAt(.@"error"));
    try check(Level.@"error".visibleAt(.@"error") and Level.fatal.visibleAt(.@"error"));
    try check(!Level.warning.visibleAt(.@"error") and Level.warning.visibleAt(.warning));
    try check(Level.log.visibleAt(.debug1) and !Level.log.visibleAt(.notice));
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{ .store = store, .id = 1 };
    var out: DB.Result = .{};
    try connection.execute("COMMIT", &out);
    const warning = connection.takeNotice() orelse return error.MissingCommitWarning;
    try check(warning.level == .warning and equal(warning.state, "25P01"));
    try check(connection.takeNotice() == null);
    try connection.execute("SET client_min_messages = 'error'", &out);
    try connection.execute("ROLLBACK", &out);
    try check(connection.takeNotice() == null);
    try connection.execute("SHOW client_min_messages", &out);
    try check(equal(out.row(0)[0].text.slice(), "error"));
    try connection.execute("RESET client_min_messages", &out);
    try connection.execute("SET LOCAL check_function_bodies = off", &out);
    try check(connection.takeNotice() != null);
    try connection.execute("SHOW check_function_bodies", &out);
    try check(equal(out.row(0)[0].text.slice(), "on"));
    try connection.execute("SET LOCAL application_name = 'not-persisted'", &out);
    try check(connection.takeNotice() != null);
    try connection.execute("SHOW application_name", &out);
    try check(equal(out.row(0)[0].text.slice(), ""));
}

fn relationRestrictions() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const limited = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    limited.* = .{ .store = store, .id = 1 };
    const other = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    other.* = .{ .store = store, .id = 2 };
    var out: DB.Result = .{};
    const scan = "SELECT id FROM public.restricted_v";
    try limited.execute("CREATE TABLE restriction_base (id INT PRIMARY KEY)", &out);
    try limited.execute("INSERT INTO restriction_base VALUES (31)", &out);
    try limited.execute("CREATE VIEW restricted_v AS SELECT id FROM restriction_base", &out);
    try limited.execute("SHOW restrict_nonsystem_relation_kind", &out);
    try check(equal(out.row(0)[0].text.slice(), ""));
    try limited.execute("BEGIN", &out);
    try limited.execute("SET LOCAL restrict_nonsystem_relation_kind = 'VIEW, foreign-table'", &out);
    try limited.describe("SELECT id FROM restriction_base", &out);
    if (limited.describe(scan, &out)) |_| return error.UnsafeViewDescribe else |err| try check(err == error.RestrictedNonSystemView);
    if (limited.execute(scan, &out)) |_| return error.UnsafeViewRead else |err| try check(err == error.RestrictedNonSystemView);
    try other.execute(scan, &out);
    try check(out.row_count == 1 and out.row(0)[0].integer == 31);
    try limited.execute("ROLLBACK", &out);
    try limited.execute(scan, &out);
    try check(out.row_count == 1 and out.row(0)[0].integer == 31);
    try limited.execute("SET restrict_nonsystem_relation_kind TO view, 'foreign-table'", &out);
    try limited.execute("SHOW restrict_nonsystem_relation_kind", &out);
    try check(equal(out.row(0)[0].text.slice(), "view, foreign-table"));
    if (limited.execute("SET restrict_nonsystem_relation_kind = 'view, bogus'", &out)) |_| return error.UnknownRelationKindAccepted else |err| try check(err == error.InvalidSettingValue);
    if (limited.execute("INSERT INTO restricted_v VALUES (32)", &out)) |_| return error.UnsafeViewWrite else |err| try check(err == error.RestrictedNonSystemView);
    // Writes through an automatically updatable view are restricted too.
    if (limited.execute("UPDATE restricted_v SET id = 33", &out)) |_| return error.UnsafeViewWrite else |err| try check(err == error.RestrictedNonSystemView);
    if (limited.execute("DELETE FROM restricted_v", &out)) |_| return error.UnsafeViewWrite else |err| try check(err == error.RestrictedNonSystemView);
    try other.execute("SELECT count(*) FROM restriction_base", &out);
    try check(out.row(0)[0].integer == 1);
    try limited.execute("SELECT count(*) FROM pg_catalog.pg_views WHERE viewname = 'restricted_v'", &out);
    try check(out.row_count == 1 and out.row(0)[0].integer == 1);
    try limited.execute("DROP VIEW restricted_v", &out);
}

fn extendedSync() !void {
    var encoding: [4096]u8 = undefined;
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{ .durability_required = true, .encode_buffer = &encoding };
    const probe = &struct { var static_fixture: Probe = undefined; }.static_fixture;
    probe.* = .{ .store = store };
    store.commit_fn = Probe.commit;
    store.commit_ctx = probe;
    const writer = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    writer.* = .{ .store = store, .id = 1 };
    const observer = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    observer.* = .{ .store = store, .id = 2 };
    var out: DB.Result = .{};
    try writer.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, value TEXT)", &out);
    try writer.executeExtended("INSERT INTO t VALUES (1,'first')", &out);
    try writer.executeExtended("INSERT INTO t VALUES (2,'second')", &out);
    try count(observer, 0);
    try check(probe.calls == 1);
    try writer.finishExtended();
    try check(probe.calls == 2 and try DB.changeRecordOps(probe.last_batch[0..probe.last_length]) == 2);
    try count(observer, 2);

    try writer.executeExtended("INSERT INTO t VALUES (3,'failed group')", &out);
    if (writer.executeExtended("INSERT INTO t VALUES (1,'duplicate')", &out)) |_| return error.DuplicateAccepted else |err| try check(err == error.PrimaryKeyViolation);
    try writer.finishExtended();
    try count(observer, 2);
    try check(probe.calls == 2);

    try writer.executeExtended("INSERT INTO t VALUES (3,'disconnected')", &out);
    writer.disconnect();
    try count(observer, 2);
    try check(probe.calls == 2);
    try quiescent(store);

    try writer.execute("BEGIN", &out);
    try writer.executeExtended("INSERT INTO t VALUES (3,'explicit')", &out);
    try writer.finishExtended();
    try check(writer.transactionStatus() == 'T');
    try count(observer, 2);
    try writer.execute("COMMIT", &out);
    try count(observer, 3);
    try check(probe.calls == 3);

    probe.fail_after = 0;
    try writer.executeExtended("INSERT INTO t VALUES (4,'storage failure')", &out);
    try check(probe.calls == 3);
    if (writer.finishExtended()) |_| return error.FailedWriteAcknowledged else |err| try check(err == error.InjectedStorageFailure);
    try check(probe.calls == 4 and store.storage_failed and writer.transactionStatus() == 'I');
    try count(observer, 3);
    try quiescent(store);
}

var sleep_wall_us:i64=0;
var sleep_elapsed_ns:i64=0;
var sleep_calls:usize=0;
fn sleepWall() ?i64 { return sleep_wall_us; }
fn sleepMonotonic() i64 { return sleep_elapsed_ns; }
fn sleepPause(us:u64) void {
    sleep_calls+=1;
    sleep_elapsed_ns+=@as(i64,@intCast(us))*1000;
    sleep_wall_us+=@as(i64,@intCast(us))+100000;
}
fn relativeSleepClock() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    store.wall_clock=&sleepWall;store.monotonic_clock=&sleepMonotonic;store.sleep=&sleepPause;
    sleep_wall_us=0;sleep_elapsed_ns=0;sleep_calls=0;
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{.store=store,.id=1};
    var out:DB.Result=.{};
    try connection.execute("SELECT pg_sleep(0.02)",&out);
    try check(out.row_count==1 and sleep_elapsed_ns==20000000 and sleep_calls==2);
    var control:sql.ExecutionControl=.{};
    const detached=connection.detachedReadSession(&control,null);
    try check(detached.monotonic_clock!=null);
    try check(detached.monotonic_clock.?()==sleep_elapsed_ns);
    store.monotonic_clock=null;
    try connection.execute("SELECT 1",&out);
    try check(store.database.session.monotonic_clock==null);
    try quiescent(store);
}

// A detached read (autocommit SELECT) runs on detachedReadSession:
// SET default_text_search_config must reach it (tsearch's to_tsvector(text)).
fn detachedTextSearchConfig() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{.store=store,.id=1};
    var out:DB.Result=.{};
    var control:sql.ExecutionControl=.{};
    try check(connection.detachedReadSession(&control,null).text_search_config==DB.textSearchSetting("pg_catalog.english"));
    try connection.execute("SET default_text_search_config=simple",&out);
    try check(connection.detachedReadSession(&control,null).text_search_config==DB.textSearchSetting("pg_catalog.simple"));
    try check(DB.textSearchSetting("pg_catalog.simple")!=DB.textSearchSetting("pg_catalog.english"));
    try connection.execute("RESET default_text_search_config",&out);
    try check(connection.detachedReadSession(&control,null).text_search_config==DB.textSearchSetting("pg_catalog.english"));
    try quiescent(store);
}

pub fn main() !void {
    try transactions();
    try durability();
    try interleavings();
    try framing();
    try mutationBoundaryStore();
    try parking();
    try rowWaitQueue();
    try timers();
    try savepoints();
    try runningControl();
    try relativeSleepClock();
    try detachedTextSearchConfig();
    try runningTransactionTimeout();
    try interleavedCommitOwner();
    try xmlInputSetting();
    try clientNotices();
    try nonstandardStrings();
    try relationRestrictions();
    try extendedSync();
    try check(assertions >= 2177);
    std.debug.print("store: {d} assertions passed\n", .{assertions});
}
