//! Publication beside readers (docs/SQL_PUBLISH_BESIDE_READERS.md).
//!
//! One reader runs a detached statement on this thread; in the middle of it a
//! writer thread executes and publishes. The hooks below are the server's
//! (ramsql src/server.sig) over the same gate. The contract proves:
//! - commits, rollbacks and ordered-index inserts of a table the reader does
//!   not read finish while it runs, and it still answers from its snapshot;
//! - the same on a table it reads (or when it has not said what it reads, or
//!   joins it, or DDL) wait: until it leaves, no byte of that table's scan
//!   projection (values, non-NULL bits, zone hulls, presence) or summary
//!   moves, whichever way neighbouring slots share words;
//! - those commits free the versions they replace: a table does not fill up
//!   under updates beside a long read of another;
//! - what waited is whole afterwards: rows, index entries, sums;
//! - staged commits publish past one that waits for a long read, none before
//!   its record is durable, and none of them after a failed flush;
//! - publishing an UPDATE by its changed columns leaves the summaries,
//!   rollups and projection exactly as replaying the log does, which takes
//!   whole rows out and in.
const std = @import("std");
const sql = @import("sql");
const store_module = @import("db_store");
const threads = @import("worker_thread");
const exclusion = sql.reader_exclusion;

const config: sql.Config = .{
    .external_storage = true, .compact_integral_scans = true, .block_presence_filters = true, .block_zone_maps = true,
    .factorized_aggregates = true, .typed_grouped_aggregates = true, .summary_groups = 16, .external_indexes = 2,
    .tables = 4, .columns = 6, .rows_per_table = 2, .work_rows = 4608, .result_rows = 64, .tx_writes = 2048,
    .text_bytes = 16, .name_bytes = 32, .integer_bits = 32, .transactions = 8,
};
const DB = sql.Database(config);
const Store = store_module.Store(DB);
const rows_cap = 4200;
const versions_cap = 12600;
const refs_cap = 32768;
const big_rows = 4000;
const small_rows = 100;

var store: Store = .{};
const db = &store.database;
var twin: DB = .{};
var memory: [2][64 << 20]u8 align(64) = undefined;
var reader: DB.ReadContext = .{};
var replay: DB.ReplayScratch = .{};
var refs: [refs_cap]u32 = undefined;
var answer: DB.Result = .{};
var other: DB.Result = .{};
var written: DB.Result = .{};
var a: Store.Connection = undefined;
var b: Store.Connection = undefined;
var text: [512]u8 = undefined;
var assertions: usize = 0;
var phase: []const u8 = "setup";

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("publish beside readers: assertion {d} failed ({s})\n", .{ assertions, phase });
        return error.PublishBesideReadersContract;
    }
}

/// The durable log: every record in log order, for the replay at the end.
const Log = struct {
    bytes: [8 << 20]u8 = undefined,
    ends: [8192]usize = undefined,
    count: usize = 0,
    encode: [1 << 20]u8 = undefined,

    fn append(self: *Log, payload: []const u8) !u64 {
        const at = if (self.count == 0) 0 else self.ends[self.count - 1];
        if (self.count == self.ends.len or payload.len > self.bytes.len - at) return error.LogCapacity;
        @memcpy(self.bytes[at..][0..payload.len], payload);
        self.ends[self.count] = at + payload.len;
        self.count += 1;
        return self.count;
    }
    fn commit(context: ?*anyopaque, payload: []const u8) anyerror!void {
        const self: *Log = @ptrCast(@alignCast(context.?));
        _ = try self.append(payload);
    }
    fn stage(context: ?*anyopaque, payload: []const u8) anyerror!u64 {
        const self: *Log = @ptrCast(@alignCast(context.?));
        return self.append(payload);
    }
    fn flush(context: ?*anyopaque) anyerror!u64 {
        const self: *Log = @ptrCast(@alignCast(context.?));
        return self.count;
    }
};
var log: Log = .{};

// ---- the server's hooks ----------------------------------------------------

const Gate = threads.ReaderSlotGate(4);
var gate: Gate = .init(2);
/// This thread is in a writer section, with the readers of `held` out.
threadlocal var writing = false;
threadlocal var held: exclusion.Scope = 0;
/// Times a writer found a reader in its way.
var waits: std.atomic.Value(u32) = .init(0);

fn holds(scope: exclusion.Scope) bool {
    return !writing or exclusion.covers(held, scope);
}
fn tryDrain(scope: exclusion.Scope) bool {
    if (holds(scope)) return true;
    const wanted = held | scope;
    if (held != 0) {
        if (!gate.passed(wanted)) return false;
    } else if (!gate.tryLockWriteFor(wanted)) return false;
    held = wanted;
    return true;
}
fn drain(scope: exclusion.Scope, _: bool) void {
    if (tryDrain(scope)) return;
    _ = waits.fetchAdd(1, .seq_cst);
    const wanted = held | scope;
    if (held != 0) gate.awaitPassed(wanted) else gate.lockWriteFor(wanted);
    held = wanted;
}
const hooks: exclusion.Hooks = .{ .holds = &holds, .drain = &drain, .try_drain = &tryDrain };

fn beginWriter() void {
    writing = true;
}
fn endWriter() void {
    if (held != 0) gate.unlockWrite();
    held = 0;
    writing = false;
}

/// Statements of connection `a`, run by a writer thread in one section.
const Job = struct {
    statements: []const []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failed: bool = false,

    fn work(raw: ?*anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(raw.?));
        beginWriter();
        for (self.statements) |source| a.execute(source, &written) catch |err| {
            std.debug.print("publish beside readers: {s}: {s}\n", .{ @errorName(err), source });
            self.failed = true;
            break;
        };
        endWriter();
        self.done.store(true, .release);
    }
};

// ---- the reader ------------------------------------------------------------

/// Everything of a table a reader of the committed projection looks at
/// without a version stamp to check. Bytes only: how the non-NULL bits are
/// laid out (a word a slot, or a bit plane a column) is no matter here.
fn image(table: TablePointer) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(std.mem.sliceAsBytes(table.scan_values));
    hash.update(std.mem.sliceAsBytes(table.scan_nonnull));
    hash.update(table.scan_live);
    hash.update(std.mem.sliceAsBytes(table.scan_presence));
    hash.update(std.mem.sliceAsBytes(table.scan_zones));
    hash.update(std.mem.asBytes(&table.scan_high));
    hash.update(std.mem.asBytes(&table.summary.rows));
    hash.update(std.mem.asBytes(&table.summary.csn));
    for (table.summary.columns[0..table.column_count]) |*column| {
        hash.update(std.mem.asBytes(&column.nonnull));
        hash.update(std.mem.asBytes(&column.total));
    }
    return hash.final();
}

const TablePointer = @TypeOf(&db.tables[0]);
fn tableOf(database: *DB, name: []const u8) !TablePointer {
    for (&database.tables) |*table| if (table.live and std.mem.eql(u8, table.name.slice(), name)) return table;
    return error.TableMissing;
}

const Read = struct {
    job: *Job,
    declares: bool,
    watched: TablePointer,
    thread: threads.Thread = .{},
    polls: u32 = 0,
    started: bool = false,
    /// The writer finished while this read was running.
    passed: bool = false,
    /// The watched table's image never moved.
    steady: bool = true,
    before: u64 = 0,

    fn poll(raw: ?*anyopaque) DB.SqlError!void {
        const self: *Read = @ptrCast(@alignCast(raw.?));
        // Not while the statement is still being bound.
        if (reader.prepared == null) return;
        self.polls += 1;
        if (self.polls == 3) {
            self.before = image(self.watched);
            // As Client.stateReads of the server does at its first check.
            if (self.declares) if (reader.readScope()) |reads| gate.declare(0, reads);
            self.thread.start(&Job.work, self.job) catch return error.QueryCanceled;
            self.started = true;
            while (!self.job.done.load(.acquire) and waits.load(.seq_cst) == 0) threads.yieldProcessor();
            self.passed = self.job.done.load(.acquire);
        }
        if (self.started and image(self.watched) != self.before) self.steady = false;
    }
};

const Expect = enum { passes, waits };

fn beside(source: []const u8, watched: []const u8, declares: bool, statements: []const []const u8, expect: Expect) !void {
    var job: Job = .{ .statements = statements };
    var read: Read = .{ .job = &job, .declares = declares, .watched = try tableOf(db, watched) };
    var control: DB.ExecutionControl = .{ .context = &read, .poll = &Read.poll, .poll_interval = 64 };
    waits.store(0, .seq_cst);
    // The same statement with nobody else around.
    const snapshot: DB.Snapshot = .{ .csn = db.csn };
    reader.session.control = null;
    try reader.execute(db, source, snapshot, &other);
    gate.lockRead(0);
    reader.session.control = &control;
    const ran = reader.execute(db, source, snapshot, &answer);
    if (read.started and image(read.watched) != read.before) read.steady = false;
    reader.session.control = null;
    gate.unlockRead(0);
    if (read.started) try read.thread.join();
    try ran;
    try check(read.started and job.done.load(.acquire) and !job.failed);
    try check(read.passed == (expect == .passes));
    try check((waits.load(.seq_cst) == 0) == (expect == .passes));
    try check(read.steady);
    try same(&answer, &other);
}

fn same(x: *const DB.Result, y: *const DB.Result) !void {
    try check(x.row_count == y.row_count and x.column_count == y.column_count);
    for (0..x.row_count) |row| for (0..x.column_count) |column| {
        try check(DB.compareCells(&x.row(row)[column], &y.row(row)[column]) == 0);
    };
}

fn exec(source: []const u8) !void {
    a.execute(source, &written) catch |err| {
        std.debug.print("publish beside readers: {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

fn number(source: []const u8) !i64 {
    try db.execute(source, &other);
    try check(other.row_count == 1 and other.row(0)[0] == .integer);
    return other.row(0)[0].integer;
}

/// Shapes the summaries, rollups, dictionaries and zone maps answer; `$` is
/// replaced by nothing (fast) or by `+ 0` (row by row).
const shapes = [_][]const u8{
    "SELECT COUNT(*), COUNT(v), SUM(v), SUM(g) FROM big WHERE id$ <> -1",
    "SELECT g, COUNT(*), COUNT(v), SUM(v) FROM big WHERE id$ <> -1 GROUP BY g ORDER BY g",
    "SELECT note, COUNT(*), SUM(v) FROM big WHERE id$ <> -1 GROUP BY note ORDER BY note",
    "SELECT COUNT(*), SUM(id) FROM big WHERE v$ BETWEEN 40 AND 60",
    "SELECT COUNT(*), SUM(v) FROM big WHERE id$ BETWEEN 1000 AND 1100",
    "SELECT g, COUNT(*) FROM big WHERE v$ > 90 GROUP BY g ORDER BY g",
};

fn shaped(source: []const u8, slow: bool) ![]const u8 {
    const at = std.mem.indexOfScalar(u8, source, '$').?;
    return std.fmt.bufPrint(&text, "{s}{s}{s}", .{ source[0..at], if (slow) " + 0" else "", source[at + 1 ..] });
}

fn exact(database: *DB) !void {
    for (shapes) |source| {
        try database.execute(try shaped(source, false), &answer);
        try database.execute(try shaped(source, true), &other);
        try same(&answer, &other);
    }
}

/// The committed summary and rollups of `name` are the same in both.
fn sameSummaries(name: []const u8) !void {
    const x = try tableOf(db, name);
    const y = try tableOf(&twin, name);
    try check(x.summary.valid and y.summary.valid and x.summary.rows == y.summary.rows and x.column_count == y.column_count);
    try check(std.meta.eql(x.summary.primary_bounds, y.summary.primary_bounds));
    for (x.summary.columns[0..x.column_count], y.summary.columns[0..x.column_count]) |*p, *q| {
        try check(p.nonnull == q.nonnull and p.total == q.total);
    }
    for (x.rollups[0..x.column_count], y.rollups[0..x.column_count]) |*p, *q| {
        try check(p.valid == q.valid);
        if (!p.valid) continue;
        try check(p.used == q.used);
        // Commits that passed each other may have met new groups in another
        // order: find each by its key.
        for (p.groups[0..p.used]) |*group| {
            const twin_group = for (q.groups[0..q.used]) |*candidate| {
                if (DB.compareCells(&group.key, &candidate.key) == 0) break candidate;
            } else return error.GroupMissing;
            try check(group.rows == twin_group.rows);
            for (group.columns[0..x.column_count], twin_group.columns[0..x.column_count]) |*m, *n| {
                try check(m.nonnull == n.nonnull and m.total == n.total);
            }
        }
    }
}

// ---- the phases ------------------------------------------------------------

const over_big = "SELECT g, COUNT(*), COUNT(v), SUM(v) FROM big WHERE id + 0 <> -1 GROUP BY g ORDER BY g";
const over_both = "SELECT COUNT(*), SUM(b.v + s.v) FROM big b JOIN small s ON s.id = b.g WHERE b.id + 0 <> -1";

fn setup() !void {
    try db.bindMemory(&memory[0], rows_cap, versions_cap, refs_cap);
    try twin.bindMemory(&memory[1], rows_cap, versions_cap, refs_cap);
    reader.workspace.query.refs = &refs;
    store.commit_ctx = &log;
    store.commit_fn = &Log.commit;
    store.encode_buffer = &log.encode;
    store.durability_required = true;
    a = .{ .store = &store, .id = 1 };
    b = .{ .store = &store, .id = 2 };
    try exec("CREATE TABLE big(id INT PRIMARY KEY, g INT, v INT, note TEXT, d DATE)");
    try exec("CREATE TABLE small(id INT PRIMARY KEY, k INT, v INT)");
    try exec("CREATE INDEX small_k ON small(k)");
    var statement: [512]u8 = undefined;
    var low: usize = 0;
    while (low < big_rows) : (low += 200) try exec(try std.fmt.bufPrint(&statement,
        "INSERT INTO big SELECT i, i % 7, CASE WHEN i % 11 = 0 THEN NULL ELSE i % 101 END, 'n' || CAST(i % 5 AS TEXT), DATE '2020-01-01' + i % 300 FROM generate_series({d}, {d}) i",
        .{ low, low + 199 }));
    try exec("INSERT INTO small SELECT i, i * 3, i FROM generate_series(0, 99) i");
    try check(try number("SELECT COUNT(*) FROM big") == big_rows and try number("SELECT COUNT(*) FROM small") == small_rows);
    try exact(db);
}

fn passing() !void {
    phase = "commits to a table the reader does not read";
    const csn = db.csn;
    // Neighbour slots of `small` are republished while a zone of `big` is
    // being read; new versions, a NULL, an index key moved, rows in and out.
    try beside(over_big, "big", true, &.{
        "UPDATE small SET v = v + 1000 WHERE id < 50",
        "UPDATE small SET v = NULL WHERE id = 7",
        "UPDATE small SET k = k + 1 WHERE id % 2 = 0",
        "INSERT INTO small VALUES (100, 5, 5), (101, 6, 6)",
        "DELETE FROM small WHERE id = 3",
    }, .passes);
    try check(db.csn == csn + 5);
    try check(db.indexTreesValid("small").? and db.indexConsistent("small").?);
    try check(try number("SELECT COUNT(*) FROM small") == small_rows + 1);
    try check(try number("SELECT COUNT(*) FROM small WHERE v >= 1000") == 48);
    try check(try number("SELECT id FROM small WHERE k = 13") == 4);
    try check(try number("SELECT COUNT(*) FROM small WHERE k = 12") == 0);

    phase = "a rollback of a table the reader does not read";
    const sum = try number("SELECT CAST(SUM(v) AS INT) FROM small");
    try beside(over_big, "big", true, &.{ "BEGIN", "UPDATE small SET v = -1, k = -1", "DELETE FROM small WHERE id < 20", "ROLLBACK" }, .passes);
    try check(try number("SELECT CAST(SUM(v) AS INT) FROM small") == sum and db.indexTreesValid("small").?);
    try check(try number("SELECT COUNT(*) FROM small WHERE k = -1") == 0 and try number("SELECT COUNT(*) FROM small") == small_rows + 1);

    phase = "versions freed beside a long read";
    // 30 commits of 50 rows: each publication frees the versions it
    // replaced, though a reader of another table is in all the while.
    const table = try tableOf(db, "small");
    const updates: [30][]const u8 = @splat("UPDATE small SET v = v + 1 WHERE id < 50 OR id = 100");
    const used = table.version_used;
    const slots = table.row_used;
    try beside(over_big, "big", true, &updates, .passes);
    try check(table.version_used == used and table.row_used == slots);
    // A held snapshot keeps the one version of each row it can see, not one
    // for each commit since.
    try b.execute("BEGIN ISOLATION LEVEL REPEATABLE READ", &written);
    try b.execute("SELECT COUNT(*) FROM small", &written);
    try beside(over_big, "big", true, &updates, .passes);
    try check(table.version_used == used + 50 and table.row_used == slots);
    try b.execute("COMMIT", &written);
}

fn waiting() !void {
    phase = "a commit to a table the reader reads";
    const sum = try number("SELECT CAST(SUM(v) AS INT) FROM big");
    // Every other slot of the first zones: each shares its non-NULL word
    // with slots the reader is using, and one value widens the zone hull.
    try beside(over_big, "big", true, &.{"UPDATE big SET v = v + 1 WHERE id % 2 = 0 AND id < 2000 AND v IS NOT NULL"}, .waits);
    const changed = try number("SELECT COUNT(*) FROM big WHERE id % 2 = 0 AND id < 2000 AND v IS NOT NULL");
    try check(try number("SELECT CAST(SUM(v) AS INT) FROM big") == sum + changed);
    try beside(over_big, "big", true, &.{"UPDATE big SET v = 70000, g = NULL, note = 'far' WHERE id = 1500"}, .waits);
    try beside(over_big, "big", true, &.{"UPDATE big SET v = NULL WHERE id = 1501"}, .waits);
    try exact(db);

    phase = "a rollback of a table the reader reads";
    const count = try number("SELECT COUNT(*) FROM big WHERE v IS NOT NULL");
    try beside(over_big, "big", true, &.{ "BEGIN", "UPDATE big SET v = NULL WHERE id < 100", "ROLLBACK" }, .waits);
    try check(try number("SELECT COUNT(*) FROM big WHERE v IS NOT NULL") == count);
    try exact(db);

    phase = "a reader that has not said what it reads";
    try beside(over_big, "big", false, &.{"UPDATE small SET v = 1 WHERE id = 1"}, .waits);
    phase = "a join";
    try beside(over_both, "small", true, &.{"UPDATE small SET v = 2 WHERE id = 1"}, .waits);
    phase = "DDL";
    try beside(over_big, "big", true, &.{"CREATE TABLE late(id INT PRIMARY KEY)"}, .waits);
    try check(try number("SELECT COUNT(*) FROM late") == 0);
}

/// Updates of every column combination, one commit each, some undone.
fn churn() !void {
    phase = "updates published by changed columns";
    var rng = std.Random.DefaultPrng.init(0x0520052);
    const random = rng.random();
    var statement: [512]u8 = undefined;
    for (0..1500) |round| {
        const id = random.uintLessThan(u32, big_rows);
        const value = random.uintLessThan(u32, 100);
        const undone = round % 13 == 0;
        if (undone) try exec("BEGIN");
        try exec(try switch (random.uintLessThan(u32, 8)) {
            0 => std.fmt.bufPrint(&statement, "UPDATE big SET v = {d} WHERE id = {d}", .{ value, id }),
            1 => std.fmt.bufPrint(&statement, "UPDATE big SET v = NULL WHERE id = {d}", .{id}),
            2 => std.fmt.bufPrint(&statement, "UPDATE big SET g = {d} WHERE id = {d}", .{ value % 7, id }),
            3 => std.fmt.bufPrint(&statement, "UPDATE big SET note = 'n{d}', v = {d} WHERE id = {d}", .{ value % 5, value, id }),
            4 => std.fmt.bufPrint(&statement, "UPDATE big SET d = d + 1, g = NULL WHERE id = {d}", .{id}),
            5 => std.fmt.bufPrint(&statement, "UPDATE big SET v = v WHERE id = {d}", .{id}),
            6 => std.fmt.bufPrint(&statement, "UPDATE big SET note = NULL, d = NULL WHERE id = {d}", .{id}),
            else => std.fmt.bufPrint(&statement, "UPDATE big SET v = -{d}, g = {d}, note = 'n{d}' WHERE id BETWEEN {d} AND {d}", .{ value, value % 7, value % 5, id, id + 3 }),
        });
        if (undone) try exec("ROLLBACK");
        // One row twice in one transaction.
        if (round % 50 == 0) {
            try exec("BEGIN");
            try exec(try std.fmt.bufPrint(&statement, "UPDATE big SET v = 1 WHERE id = {d}", .{id}));
            try exec(try std.fmt.bufPrint(&statement, "UPDATE big SET v = 2, g = 3 WHERE id = {d}", .{id}));
            try exec("COMMIT");
        }
        if (round % 300 == 299) try exact(db);
    }
}

fn staged() !void {
    phase = "staged commits beside a long read";
    store.stage_fn = &Log.stage;
    store.flush_fn = &Log.flush;
    const csn = db.csn;
    try reader.prepare(db, over_big, .{ .csn = csn });
    const reads = reader.readScope() orelse return error.ScopeMissing;
    try a.execute("UPDATE big SET v = 555 WHERE id = 1", &written);
    try b.execute("UPDATE small SET v = 555 WHERE id = 2", &written);
    const first = a.stagedSequence();
    const second = b.stagedSequence();
    try check(first != 0 and second == first + 1 and db.csn == csn);
    gate.lockRead(0);
    gate.declare(0, reads);
    beginWriter();
    // Nothing is durable yet: nothing is published, or waited for.
    try check(store.publishStagedReady(first - 1) == 0 and store.stagedCount() == 2 and db.csn == csn);
    // The first record alone: its commit waits, the second is not durable.
    try check(store.publishStagedReady(first) != 0 and store.stagedCount() == 2 and db.csn == csn);
    try check(a.stagedSequence() == first and b.stagedSequence() == second);
    // Both: the second passes the first.
    const left = store.publishStagedReady(second);
    try check(left != 0 and left & reads != 0 and store.stagedCount() == 1 and db.csn == csn + 1);
    try check(a.stagedSequence() == first and b.stagedSequence() == 0);
    endWriter();
    try check(try number("SELECT v FROM small WHERE id = 2") == 555);
    try check(try number("SELECT COUNT(*) FROM big WHERE v = 555") == 0);
    // Its row is still locked for the one that waits.
    if (b.execute("UPDATE big SET v = 556 WHERE id = 1", &written)) |_| return error.StagedLockReleased else |err| try check(err == error.WouldBlock);
    b.disconnect();
    b = .{ .store = &store, .id = 3 };
    gate.unlockRead(0);
    beginWriter();
    try check(store.publishStagedReady(second) == 0 and store.stagedCount() == 0 and db.csn == csn + 2);
    endWriter();
    try check(a.stagedSequence() == 0 and try number("SELECT COUNT(*) FROM big WHERE v = 555") == 1);
    try exact(db);
}

fn replayed() !void {
    phase = "replay of the log";
    var at: usize = 0;
    for (log.ends[0..log.count]) |end| {
        try twin.applyChangeRecord(log.bytes[at..end], &replay);
        at = end;
    }
    try exact(&twin);
    try sameSummaries("big");
    try sameSummaries("small");
    for ([_][]const u8{ "SELECT COUNT(*), SUM(id), COUNT(v), SUM(v) FROM small WHERE id + 0 <> -1" } ++ shapes) |source| {
        const plain = if (std.mem.indexOfScalar(u8, source, '$') != null) try shaped(source, false) else source;
        try db.execute(plain, &answer);
        try twin.execute(plain, &other);
        try same(&answer, &other);
    }
}

fn failedFlush() !void {
    phase = "a failed flush";
    const csn = db.csn;
    const before = image(try tableOf(db, "big"));
    try a.execute("UPDATE big SET v = 777 WHERE id = 1", &written);
    try b.execute("UPDATE small SET v = 777 WHERE id = 2", &written);
    try check(store.stagedCount() == 2);
    store.failStaged();
    try check(store.stagedCount() == 0 and a.stagedCommitFailed() and b.stagedCommitFailed() and db.csn == csn);
    try check(store.publishStagedReady(std.math.maxInt(u64)) == 0 and db.csn == csn);
    try check(image(try tableOf(db, "big")) == before);
    try check(try number("SELECT COUNT(*) FROM big WHERE v = 777") == 0 and try number("SELECT COUNT(*) FROM small WHERE v = 777") == 0);
}

pub fn main(init: std.process.Init) !void {
    try setup();
    exclusion.hooks = &hooks;
    defer exclusion.hooks = null;
    if (threads.available) {
        try passing();
        try waiting();
    }
    try churn();
    try staged();
    try replayed();
    try failedFlush();
    var line: [256]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&line,
        "PASS publish beside readers: {d} assertions; other tables' readers passed, the same table's waited for, updates equal to replay\n", .{assertions}));
}
