//! Server lane contract (B12 wave 7): group commit in the store (PERF-03/04),
//! row-lock capacity (LIM-05), detached-read routing of session functions
//! (RB-11), the cooperative gate yield (RB-12) and durable-log torn tails
//! (RB-17, slicing-by-8 CRC: PERF-19).
const std = @import("std");
const sql = @import("sql");
const store_module = @import("db_store");
const log = @import("durable_log");
const threads = @import("worker_thread");

const DB = sql.Database(.{ .tables = 4, .columns = 3, .rows_per_table = 32, .text_bytes = 32, .transactions = 16, .row_locks = 6 });
const Store = store_module.Store(DB);
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("server contract failed at assertion {d}\n", .{assertions});
        return error.ServerContractFailed;
    }
}

fn rows(connection: *Store.Connection, query: []const u8) !usize {
    var result: DB.Result = .{};
    try connection.execute(query, &result);
    return result.row_count;
}

/// A log owner for the store: synchronous commits flush at once; staged
/// commits only append. `flush` makes everything appended durable.
const Log = struct {
    appended: u64 = 0,
    durable: u64 = 0,
    sync_commits: usize = 0,
    flushes: usize = 0,
    fail_flush: bool = false,

    fn commit(context: ?*anyopaque, payload: []const u8) anyerror!void {
        const self: *Log = @ptrCast(@alignCast(context.?));
        _ = try DB.changeRecordOps(payload);
        self.appended += 1;
        self.durable = self.appended;
        self.sync_commits += 1;
    }

    fn stage(context: ?*anyopaque, payload: []const u8) anyerror!u64 {
        const self: *Log = @ptrCast(@alignCast(context.?));
        _ = try DB.changeRecordOps(payload);
        self.appended += 1;
        return self.appended;
    }

    fn flush(context: ?*anyopaque) anyerror!u64 {
        const self: *Log = @ptrCast(@alignCast(context.?));
        if (self.fail_flush) return error.InjectedSyncFailure;
        self.flushes += 1;
        self.durable = self.appended;
        return self.durable;
    }
};

fn groupCommit() !void {
    var encode: [4096]u8 = undefined;
    var sink: Log = .{};
    var store: Store = .{ .durability_required = true, .encode_buffer = &encode, .commit_ctx = &sink, .commit_fn = Log.commit, .stage_fn = Log.stage, .flush_fn = Log.flush };
    var a: Store.Connection = .{ .store = &store, .id = 1 };
    var b: Store.Connection = .{ .store = &store, .id = 2 };
    var c: Store.Connection = .{ .store = &store, .id = 3 };
    var out: DB.Result = .{};

    // An autocommit DDL is staged: logged, invisible to others, not durable.
    try a.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)", &out);
    try check(a.stagedSequence() == 1 and store.stagedCount() == 1 and sink.sync_commits == 0 and store.database.csn == 0);
    if (b.execute("SELECT * FROM t", &out)) |_| return error.StagedCommitVisible else |_| {}
    store.publishStagedThrough(try Log.flush(@ptrCast(&sink)));
    try check(a.stagedSequence() == 0 and store.stagedCount() == 0 and store.database.csn == 1);
    try check(try rows(&b, "SELECT * FROM t") == 0);

    // Read-your-writes: the next request of the committing connection
    // settles its own staged commit first (synchronous flush, then publish).
    try a.execute("INSERT INTO t VALUES (1, 10)", &out);
    try check(a.stagedSequence() == 2);
    const flushes = sink.flushes;
    try check(try rows(&a, "SELECT * FROM t WHERE id = 1") == 1);
    try check(sink.flushes == flushes + 1 and a.stagedSequence() == 0);

    // Two connections staged together publish in log order, each only once
    // its record is durable; locks stay held until publication.
    try a.execute("UPDATE t SET v = 11 WHERE id = 1", &out);
    try b.execute("INSERT INTO t VALUES (2, 20)", &out);
    const first = a.stagedSequence();
    const second = b.stagedSequence();
    try check(first != 0 and second == first + 1 and store.stagedCount() == 2);
    if (c.execute("UPDATE t SET v = 12 WHERE id = 1", &out)) |_| return error.StagedLockReleased else |err| try check(err == error.WouldBlock);
    sink.durable = first;
    store.publishStagedThrough(first);
    try check(a.stagedSequence() == 0 and b.stagedSequence() == second and store.stagedCount() == 1);
    try check(c.wakeReady());
    store.publishStagedThrough(second);
    try check(store.stagedCount() == 0);
    try c.execute("UPDATE t SET v = 12 WHERE id = 1", &out);
    try check(c.stagedSequence() != 0);
    store.publishStagedThrough(c.stagedSequence());
    try check(try rows(&b, "SELECT * FROM t WHERE v = 12") == 1 and try rows(&b, "SELECT * FROM t") == 2);

    // COMMIT of a block is staged the same way.
    try a.execute("BEGIN", &out);
    try a.execute("INSERT INTO t VALUES (3, 30)", &out);
    try a.execute("COMMIT", &out);
    try check(a.stagedSequence() != 0 and a.transactionStatus() == 'I');
    try check(try rows(&b, "SELECT * FROM t WHERE id = 3") == 0);
    store.publishStagedThrough(a.stagedSequence());
    try check(try rows(&b, "SELECT * FROM t WHERE id = 3") == 1);

    // NOTIFY must reach this session's own ReadyForQuery: synchronous path.
    try a.execute("LISTEN ch", &out);
    const sync_before = sink.sync_commits;
    try a.execute("BEGIN", &out);
    try a.execute("INSERT INTO t VALUES (4, 40)", &out);
    try a.execute("NOTIFY ch", &out);
    try a.execute("COMMIT", &out);
    try check(a.stagedSequence() == 0 and sink.sync_commits == sync_before + 1);
    try check(try rows(&b, "SELECT * FROM t WHERE id = 4") == 1);

    // A failed flush fails every staged commit: none publishes, the owners
    // are flagged (never acknowledged) and storage stays failed.
    try b.execute("INSERT INTO t VALUES (5, 50)", &out);
    try c.execute("INSERT INTO t VALUES (6, 60)", &out);
    try check(store.stagedCount() == 2);
    sink.fail_flush = true;
    if (store.settleStaged()) |_| return error.FailedFlushIgnored else |err| try check(err == error.InjectedSyncFailure);
    try check(store.stagedCount() == 0 and b.stagedCommitFailed() and c.stagedCommitFailed() and store.storage_failed);
    if (b.execute("SELECT * FROM t", &out)) |_| return error.FailedCommitContinued else |err| try check(err == error.StorageUnavailable);
    try check(try rows(&a, "SELECT * FROM t WHERE id >= 5") == 0);
    if (a.execute("INSERT INTO t VALUES (7, 70)", &out)) |_| return error.WriteAfterFailure else |err| try check(err == error.StorageUnavailable);
    a.disconnect();
    b.disconnect();
    c.disconnect();
}

fn fkSharers() !void {
    // More concurrent child writers than the former 8 KEY SHARE holders.
    var store: Store = .{};
    var connections: [12]Store.Connection = undefined;
    for (&connections, 0..) |*connection, index| connection.* = .{ .store = &store, .id = index + 1 };
    var out: DB.Result = .{};
    try connections[0].execute("CREATE TABLE p (id INTEGER PRIMARY KEY)", &out);
    try connections[0].execute("CREATE TABLE c (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p (id))", &out);
    try connections[0].execute("INSERT INTO p VALUES (1), (2), (3), (4), (5), (6), (7), (8)", &out);
    for (&connections, 0..) |*connection, index| {
        try connection.execute("BEGIN", &out);
        var buffer: [64]u8 = undefined;
        try connection.execute(try std.fmt.bufPrint(&buffer, "INSERT INTO c VALUES ({d}, 1)", .{index + 1}), &out);
    }
    try check(store.database.usage().row_locks == 1);
    for (&connections) |*connection| try connection.execute("COMMIT", &out);
    try check(try rows(&connections[0], "SELECT * FROM c") == 12 and store.database.usage().row_locks == 0);

    // A full row-lock table (Config.row_locks = 6) waits for another holder
    // instead of failing; only a transaction holding every entry fails.
    const a = &connections[0];
    const b = &connections[1];
    try a.execute("BEGIN", &out);
    try a.execute("INSERT INTO c VALUES (101, 1), (102, 2), (103, 3), (104, 4), (105, 5), (106, 6)", &out);
    try b.execute("BEGIN", &out);
    if (b.execute("INSERT INTO c VALUES (107, 7)", &out)) |_| return error.LockTableOverflowAccepted else |err| try check(err == error.WouldBlock);
    try a.execute("COMMIT", &out);
    try check(b.wakeReady());
    try b.execute("INSERT INTO c VALUES (107, 7)", &out);
    try b.execute("COMMIT", &out);
    try a.execute("BEGIN", &out);
    if (a.execute("INSERT INTO c VALUES (201, 1), (202, 2), (203, 3), (204, 4), (205, 5), (206, 6), (207, 7)", &out)) |_|
        return error.SelfOverflowAccepted
    else |err| try check(err == error.LockCapacity);
    try a.execute("ROLLBACK", &out);
    try check(store.database.usage().row_locks == 0 and try rows(a, "SELECT * FROM c") == 19);

    // Hashed lookups survive heavy churn (backward-shift deletion).
    for (0..40) |round| {
        try a.execute("BEGIN", &out);
        var buffer: [96]u8 = undefined;
        const low = 1 + round % 3;
        try a.execute(try std.fmt.bufPrint(&buffer, "SELECT * FROM p WHERE id >= {d} AND id < {d} FOR UPDATE", .{ low, low + 5 }), &out);
        try check(out.row_count == 5 and store.database.usage().row_locks == 5);
        if (b.execute(try std.fmt.bufPrint(&buffer, "SELECT * FROM p WHERE id = {d} FOR UPDATE NOWAIT", .{low + 2}), &out)) |_|
            return error.RowLockLost
        else |err| try check(err == error.LockNotAvailable);
        try a.execute("COMMIT", &out);
    }
    try check(store.database.usage().row_locks == 0);
}

const RDB = sql.Database(.{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 1, .columns = 4, .rows_per_table = 4, .text_bytes = 64, .work_rows = 16, .result_rows = 4, .transactions = 4,
});
var read_db: RDB = .{};
var read_storage: [RDB.backingBytes(8, 16, 512) catch unreachable]u8 align(16) = undefined;
var read_workspace: [RDB.queryWorkspaceBytes(16) catch unreachable]u8 align(16) = undefined;
var context_workspace: [RDB.ReadContext.backingBytes(16) catch unreachable]u8 align(16) = undefined;
var read_context: RDB.ReadContext = .{};
var read_rows: [4 * @sizeOf(RDB.Row)]u8 align(16) = undefined;

fn detachedSessionFunctions() !void {
    try read_db.bindMemory(&read_storage, 8, 16, 512);
    try read_db.bindWorkspaceMemory(&read_workspace, 16);
    try read_context.bindMemory(&context_workspace, 16);
    var result: RDB.Result = .{};
    try result.bindMemory(&read_rows, 4);
    try read_db.execute("CREATE TABLE r (id INT PRIMARY KEY, v INT)", &result);
    // Session-mutating functions run on the serialized lane (RB-11): the
    // detached context refuses them before execution, so the server falls back.
    for ([_][]const u8{
        "SELECT pg_advisory_lock(1)",           "SELECT pg_advisory_lock_shared(1)",
        "SELECT pg_advisory_xact_lock(1)",      "SELECT pg_advisory_xact_lock_shared(1)",
        "SELECT pg_advisory_unlock_all()",      "SELECT pg_notify('c', 'x')",
        "SELECT pg_try_advisory_lock(1)",       "SELECT pg_advisory_unlock(1)",
        "SELECT array_shuffle(ARRAY[1, 2])",    "SELECT pg_collation_for('a'::text)",
    }) |source| {
        if (read_context.prepare(&read_db, source, .{ .csn = read_db.csn })) |_| {
            std.debug.print("detached route accepted: {s}\n", .{source});
            return error.SessionFunctionDetached;
        } else |err| try check(err == error.UnsupportedStatement);
    }
    try read_context.prepare(&read_db, "SELECT count(*) FROM r", .{ .csn = read_db.csn });
    try check(true);
}

const RStore = store_module.Store(RDB);
var block_storage: [RDB.backingBytes(8, 16, 512) catch unreachable]u8 align(16) = undefined;
var block_workspace: [RDB.queryWorkspaceBytes(16) catch unreachable]u8 align(16) = undefined;
var block_context: RDB.ReadContext = .{};
var block_context_workspace: [RDB.ReadContext.backingBytes(16) catch unreachable]u8 align(16) = undefined;
var block_rows: [4 * @sizeOf(RDB.Row)]u8 align(16) = undefined;

/// The server's detached route, as RAMSQL's dispatchRead drives it.
fn detachedRead(connection: *RStore.Connection, source: []const u8, result: *RDB.Result) !void {
    try block_context.prepare(&connection.store.database, source, .{ .csn = connection.store.database.csn });
    connection.read_context = &block_context;
    connection.running_statement = true;
    defer {
        connection.read_context = null;
        connection.running_statement = false;
        block_context.prepared = null;
        block_context.database = null;
        block_context.source = &.{};
    }
    try connection.execute(source, result);
}

fn blockReads() !void {
    // PERF-05: reads inside a READ COMMITTED block that has not written use
    // the detached route; the block keeps their ACCESS SHARE lock.
    var store: RStore = .{};
    try store.database.bindMemory(&block_storage, 8, 16, 512);
    try store.database.bindWorkspaceMemory(&block_workspace, 16);
    try block_context.bindMemory(&block_context_workspace, 16);
    var result: RDB.Result = .{};
    try result.bindMemory(&block_rows, 4);
    var a: RStore.Connection = .{ .store = &store, .id = 1 };
    var b: RStore.Connection = .{ .store = &store, .id = 2 };
    try a.execute("CREATE TABLE r (id INT PRIMARY KEY, v INT)", &result);
    try a.execute("INSERT INTO r VALUES (1, 10), (2, 20)", &result);
    try check(a.detachedReadEligible());
    try a.execute("BEGIN", &result);
    try check(a.detachedReadEligible());
    try detachedRead(&a, "SELECT v FROM r WHERE id = 2", &result);
    try check(result.row_count == 1 and a.transactionStatus() == 'T');
    // READ COMMITTED: the next statement sees a commit made meanwhile.
    try b.execute("UPDATE r SET v = 21 WHERE id = 2", &result);
    try detachedRead(&a, "SELECT v FROM r WHERE id = 2 AND v = 21", &result);
    try check(result.row_count == 1);
    // DDL waits for the block's detached read as for a held ACCESS SHARE.
    try b.execute("BEGIN", &result);
    if (b.execute("LOCK TABLE r IN ACCESS EXCLUSIVE MODE", &result)) |_| return error.ShadowShareIgnored else |err| try check(err == error.WouldBlock);
    try a.execute("COMMIT", &result);
    try check(b.wakeReady());
    try b.execute("LOCK TABLE r IN ACCESS EXCLUSIVE MODE", &result);
    try b.execute("COMMIT", &result);
    // A block that wrote, or a REPEATABLE READ block, keeps the serialized lane.
    try a.execute("BEGIN", &result);
    try a.execute("UPDATE r SET v = 11 WHERE id = 1", &result);
    try check(!a.detachedReadEligible());
    try a.execute("ROLLBACK", &result);
    try a.execute("BEGIN ISOLATION LEVEL REPEATABLE READ", &result);
    try a.execute("SELECT * FROM r", &result);
    try check(!a.detachedReadEligible());
    try a.execute("COMMIT", &result);
    // A detached error fails the block (25P02 until ROLLBACK).
    try a.execute("BEGIN", &result);
    try a.execute("SAVEPOINT s", &result);
    if (detachedRead(&a, "SELECT 1 / (v - v) FROM r WHERE id = 1", &result)) |_| return error.DivisionAccepted else |_| {
        a.read_context = &block_context;
        a.failTransaction();
        a.read_context = null;
    }
    try check(a.transactionStatus() == 'E' and !a.detachedReadEligible());
    if (a.execute("SELECT * FROM r", &result)) |_| return error.FailedBlockContinued else |err| try check(err == error.TransactionFailed);
    try a.execute("ROLLBACK TO SAVEPOINT s", &result);
    try check(a.transactionStatus() == 'T');
    try a.execute("SELECT * FROM r", &result);
    try check(result.row_count == 2);
    try a.execute("COMMIT", &result);
    const usage = store.database.usage();
    try check(usage.transactions == 0 and usage.table_locks == 0);
}

fn gateYield() !void {
    // Without queued readers a yield keeps the lock (no release, no wait).
    var gate: threads.RwLock = .{};
    gate.lockWrite();
    const released = gate.yieldWrite();
    try check(released == (@import("builtin").os.tag == .windows));
    try check(!gate.tryLockRead());
    gate.unlockWrite();
    try check(gate.tryLockRead());
    gate.unlockRead();
}

const Mock = struct {
    bytes: [4096]u8 = @splat(0),
    len: usize = 0,
    pub fn length(self: *Mock) !u64 {
        return self.len;
    }
    pub fn readAt(self: *Mock, offset: u64, out: []u8) !usize {
        const at: usize = @intCast(offset);
        const n = @min(out.len, self.len - @min(at, self.len));
        @memcpy(out[0..n], self.bytes[at..][0..n]);
        return n;
    }
    pub fn appendAll(self: *Mock, data: []const u8) !void {
        @memcpy(self.bytes[self.len..][0..data.len], data);
        self.len += data.len;
    }
    pub fn sync(_: *Mock) !void {}
    pub fn truncate(self: *Mock, len: u64) !void {
        self.len = @intCast(len);
    }
    pub fn poison(_: *Mock) void {}
};

const Count = struct {
    count: usize = 0,
    fn apply(self: *Count, _: u64, _: []const u8) !void {
        self.count += 1;
    }
};

fn tornTails() !void {
    // RB-17: a garbled or zero-filled final record is a torn tail, as
    // PostgreSQL ends replay at its first invalid record; the same damage
    // before a valid later record stays fatal.
    var original: Mock = .{};
    for ([_][]const u8{ "first", "second", "third" }, 0..) |payload, index| try log.append(&original, index + 1, payload);
    const third_start = original.len - (log.overhead + 5);
    var scratch: [64]u8 = undefined;
    var file = original;
    file.bytes[original.len - 3] ^= 0x40;
    var count: Count = .{};
    const torn = try log.recover(&file, &scratch, &count, Count.apply);
    try check(torn.sequence == 2 and torn.corrupt_tail and torn.truncated_tail and file.len == third_start and count.count == 2);
    file = original;
    file.bytes[log.header_size + 1] ^= 0x40;
    count = .{};
    if (log.recover(&file, &scratch, &count, Count.apply)) |_| return error.MidLogCorruptionAccepted else |err| try check(err == error.CorruptLogRecord);
    try check(file.len == original.len);
    file = original;
    file.len += 512;
    count = .{};
    const zeros = try log.recover(&file, &scratch, &count, Count.apply);
    try check(zeros.sequence == 3 and zeros.corrupt_tail and file.len == original.len);
    try check(log.checksum("123456789") == 0xcbf43926);
}

var value_heap: [1 << 20]u8 align(16) = undefined;
var value_scratch: [1 << 20]u8 align(16) = undefined;
var result_values: [1 << 20]u8 = undefined;

/// Store connections keep the database's bound value limit (wave 7
/// integration): long values go out of line through Store, as they do
/// through Database, and a statement longer than a text cell never fails
/// pg_stat_activity (out of line when value memory is bound, clipped on a
/// UTF-8 boundary otherwise).
fn storeValues() !void {
    var store: Store = .{};
    try store.database.bindValueMemory(&value_heap, &value_scratch, 1 << 20);
    var connection: Store.Connection = .{ .store = &store, .id = 1 };
    var out: DB.Result = .{};
    out.bindValueMemory(&result_values);
    try connection.execute("CREATE TABLE docs (id INTEGER PRIMARY KEY, body TEXT)", &out);
    try connection.execute("INSERT INTO docs VALUES (1, repeat('x', 5000))", &out);
    try connection.execute("SELECT length(body), body = repeat('x', 5000) FROM docs", &out);
    try check(out.row_count == 1 and out.rows[0].cells[0].integer == 5000 and out.rows[0].cells[1].boolean);
    try connection.execute("UPDATE docs SET body = body || repeat('y', 3000) WHERE id = 1", &out);
    try connection.execute("SELECT length(body) FROM docs", &out);
    try check(out.rows[0].cells[0].integer == 8000);
    const own = "SELECT length(query), state FROM pg_stat_activity";
    try connection.execute(own, &out);
    try check(out.row_count == 1 and out.rows[0].cells[0].integer == own.len);

    // Without bound value memory the statement's own workspace value region
    // still carries the full text.
    var plain: Store = .{};
    var other: Store.Connection = .{ .store = &plain, .id = 1 };
    var small: DB.Result = .{};
    try other.execute(own, &small);
    try check(small.row_count == 1 and small.rows[0].cells[0].integer == own.len);
}

pub fn main(init: std.process.Init) !void {
    try storeValues();
    try groupCommit();
    try fkSharers();
    try detachedSessionFunctions();
    try blockReads();
    try gateYield();
    try tornTails();
    var report_buf: [160]u8 = undefined;
    const report = try std.fmt.bufPrint(&report_buf, "{{\"suite\":\"sql-server\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
