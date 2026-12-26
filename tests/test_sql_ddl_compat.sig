//! DDL and statement compatibility contracts (B12 wave 7, ddl-compat): the
//! statements ORMs, migration tools and operators send. Row locking over
//! joins, subqueries, CTEs and views (FOR UPDATE / NO KEY UPDATE / SHARE /
//! KEY SHARE with OF, NOWAIT and SKIP LOCKED; the job-queue dequeue and
//! Django's select_for_update over joins). Each section checks values
//! (PostgreSQL 18 text output), exact errors (SQLSTATE through the error
//! name, and PostgreSQL's message text), and the locks a statement holds
//! where a lock decides. Expectations were checked against native
//! PostgreSQL 18.7 (row order only where PostgreSQL defines it). The
//! assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 48, .columns = 8, .rows_per_table = 32, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 6, .sequences = 8, .schemas = 8, .expr_nodes = 1024, .row_locks = 64, .share_holders = 4, .work_rows = 8192 });

var assertions: usize = 0;
var db: DB = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("ddl-compat contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.DdlCompatContractFailed;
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

/// Autocommit statement.
fn exec(source: []const u8) !void {
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn expect(source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try same(try render(&result), wanted);
}

/// A statement of transaction `slot`.
fn run(slot: u16, source: []const u8) !DB.Result {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return result;
}

fn expectOn(slot: u16, source: []const u8, wanted: []const u8) !void {
    const result = try run(slot, source);
    try same(try render(&result), wanted);
}

/// The statement fails with `wanted`, and PostgreSQL's message when given.
fn failsOn(slot: ?u16, source: []const u8, wanted: anyerror, message: ?[]const u8) !void {
    var result: DB.Result = .{};
    const outcome = if (slot) |s| db.statement(s, source, &result, .{}) else db.execute(source, &result);
    if (outcome) |_| {
        std.debug.print("{s}: succeeded, wanted {s}\n", .{ source, @errorName(wanted) });
        return check(false);
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}, wanted {s}\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        if (message) |text| {
            const report = db.errorReport(err) orelse {
                std.debug.print("{s}: no message, wanted {s}\n", .{ source, text });
                return check(false);
            };
            try same(report.text(.message), text);
        }
    }
}

fn fails(source: []const u8, wanted: anyerror, message: ?[]const u8) !void {
    return failsOn(null, source, wanted, message);
}

fn parks(slot: u16, source: []const u8) !void {
    var result: DB.Result = .{};
    if (db.statement(slot, source, &result, .{})) |_| return check(false) else |err| try check(err == error.WouldBlock);
    try check(db.parked(slot));
}

/// Row-lock holders of `slot` across the lock table.
fn held(slot: u16) usize {
    var count: usize = 0;
    for (&db.locks.rows) |*entry| if (entry.used) {
        for (entry.holders[0..entry.count]) |holder| if (holder.slot == slot) {
            count += 1;
        };
    };
    return count;
}

fn empty() !void {
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.row_locks == 0 and usage.table_locks == 0 and usage.pending_versions == 0);
}

// ---- U-09: row locking ---------------------------------------------------

fn lockingSetup() !void {
    try exec("CREATE TABLE users (id INT PRIMARY KEY, name TEXT)");
    try exec("CREATE TABLE jobs (id INT PRIMARY KEY, uid INT REFERENCES users, status TEXT, pri INT)");
    try exec("INSERT INTO users VALUES (1, 'a'), (2, 'b')");
    try exec("INSERT INTO jobs VALUES (1, 1, 'queued', 5), (2, 2, 'queued', 3), (3, 1, 'done', 1), (4, 2, 'queued', 9)");
}

fn rowLocking() !void {
    try lockingSetup();
    // A join locks the rows of every table; OF names the ones to lock.
    const a = try db.begin();
    try expectOn(a, "SELECT j.id, u.name FROM jobs j JOIN users u ON u.id = j.uid ORDER BY j.id FOR UPDATE", "1|a;2|b;3|a;4|b");
    try check(held(a) == 6);
    db.abort(a);
    try empty();
    const o = try db.begin();
    try expectOn(o, "SELECT j.id, u.name FROM jobs j JOIN users u ON u.id = j.uid ORDER BY j.id FOR UPDATE OF j", "1|a;2|b;3|a;4|b");
    try check(held(o) == 4);
    const b = try db.begin();
    // users stay free; the jobs rows are taken.
    try expectOn(b, "SELECT name FROM users WHERE id = 1 FOR UPDATE", "a");
    try failsOn(b, "SELECT j.id FROM jobs j JOIN users u ON u.id = j.uid WHERE j.id = 1 FOR UPDATE OF j NOWAIT", error.LockNotAvailable, "could not obtain lock on row in relation \"jobs\"");
    try expectOn(b, "SELECT j.id FROM jobs j JOIN users u ON u.id = j.uid ORDER BY j.id FOR UPDATE OF j SKIP LOCKED", "");
    // The users rows stay free for FOR KEY SHARE.
    try expectOn(b, "SELECT j.id FROM jobs j, users u WHERE u.id = j.uid AND u.id = 2 ORDER BY j.id FOR KEY SHARE OF u", "2;4");
    db.abort(b);
    db.abort(o);
    try empty();
    // A blocked lock parks the statement until the holder ends.
    const h = try db.begin();
    try expectOn(h, "SELECT id FROM jobs WHERE id = 2 FOR UPDATE", "2");
    const w = try db.begin();
    try parks(w, "SELECT j.id, u.id FROM jobs j JOIN users u ON u.id = j.uid ORDER BY j.id FOR NO KEY UPDATE");
    db.abort(h);
    db.abort(w);
    try empty();
    // OFFSET rows are locked too; LIMIT counts locked rows.
    const l = try db.begin();
    try expectOn(l, "SELECT id FROM jobs ORDER BY id LIMIT 2 OFFSET 1 FOR UPDATE", "2;3");
    try check(held(l) == 3);
    const s = try db.begin();
    try expectOn(s, "SELECT id FROM jobs ORDER BY id FOR UPDATE SKIP LOCKED LIMIT 2", "4");
    try expectOn(s, "SELECT id FROM jobs ORDER BY id OFFSET 0 FOR SHARE SKIP LOCKED", "4");
    db.abort(s);
    db.abort(l);
    try empty();
}

fn jobQueue() !void {
    // The dequeue of pg-boss, Oban, Que, Hangfire and hand-written workers:
    // each worker locks one queued job, skipping the ones others hold.
    const a = try db.begin();
    try expectOn(a, "UPDATE jobs SET status = 'running' WHERE id = (SELECT id FROM jobs WHERE status = 'queued' ORDER BY pri FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING id, status", "2|running");
    try check(held(a) == 1);
    const b = try db.begin();
    try expectOn(b, "UPDATE jobs SET status = 'running' WHERE id = (SELECT id FROM jobs WHERE status = 'queued' ORDER BY pri FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING id, status", "1|running");
    const c = try db.begin();
    try expectOn(c, "WITH nxt AS (SELECT id FROM jobs WHERE status = 'queued' ORDER BY id FOR UPDATE SKIP LOCKED LIMIT 1) UPDATE jobs SET status = 'running' FROM nxt WHERE jobs.id = nxt.id RETURNING jobs.id", "4");
    const d = try db.begin();
    try expectOn(d, "UPDATE jobs SET status = 'running' WHERE id IN (SELECT id FROM jobs WHERE status = 'queued' ORDER BY pri FOR UPDATE SKIP LOCKED LIMIT 5) RETURNING id", "");
    db.publishCommit(a);
    db.publishCommit(b);
    db.abort(c);
    db.abort(d);
    // After the commits only job 4 is queued.
    const e = try db.begin();
    try expectOn(e, "DELETE FROM jobs WHERE id = (SELECT id FROM jobs WHERE status = 'queued' ORDER BY pri FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING id, status", "4|queued");
    db.abort(e);
    try expect("SELECT id, status FROM jobs ORDER BY id", "1|running;2|running;3|done;4|queued");
    try exec("UPDATE jobs SET status = 'queued'");
    // A correlated EXISTS with its own clause, and a subquery in FROM.
    const f = try db.begin();
    try expectOn(f, "SELECT id FROM jobs WHERE EXISTS (SELECT 1 FROM users u WHERE u.id = jobs.uid AND u.name = 'b' FOR SHARE) ORDER BY id", "2;4");
    try check(held(f) == 1);
    try expectOn(f, "SELECT * FROM (SELECT id FROM jobs WHERE pri > 4) s ORDER BY id FOR UPDATE", "1;4");
    try check(held(f) == 3);
    db.abort(f);
    try empty();
}

fn lockedViews() !void {
    try exec("CREATE VIEW queued AS SELECT id, status, pri FROM jobs WHERE status = 'queued'");
    const a = try db.begin();
    try expectOn(a, "SELECT id FROM queued WHERE id = 4 FOR UPDATE", "4");
    try check(held(a) == 1);
    const b = try db.begin();
    try expectOn(b, "SELECT id FROM queued ORDER BY pri FOR UPDATE SKIP LOCKED LIMIT 1", "3");
    try check(held(b) == 1);
    try expectOn(b, "SELECT id FROM queued ORDER BY id FOR UPDATE SKIP LOCKED", "1;2;3");
    db.abort(b);
    // A row changed under the lock is re-checked through the view.
    try expectOn(a, "UPDATE jobs SET status = 'done' WHERE id = 1", "");
    const c = try db.begin();
    try parks(c, "SELECT id FROM queued WHERE id = 1 FOR UPDATE");
    db.publishCommit(a);
    var result: DB.Result = .{};
    try db.statement(c, "SELECT id FROM queued WHERE id = 1 FOR UPDATE", &result, .{ .@"resume" = true });
    try same(try render(&result), "");
    db.abort(c);
    try exec("UPDATE jobs SET status = 'queued'");
    try empty();
}

fn lockingErrors() !void {
    try fails("SELECT j.id FROM jobs j JOIN users u ON u.id = j.uid FOR UPDATE OF x", error.TableNotFound, "relation \"x\" in FOR UPDATE clause not found in FROM clause");
    try fails("SELECT j.id FROM jobs j JOIN users u ON u.id = j.uid FOR SHARE OF jobs", error.TableNotFound, "relation \"jobs\" in FOR SHARE clause not found in FROM clause");
    try fails("SELECT j.id FROM jobs j JOIN users u ON u.id = j.uid FOR UPDATE OF public.jobs", error.Syntax, null);
    try fails("SELECT j.id FROM jobs j LEFT JOIN users u ON u.id = j.uid FOR UPDATE", error.UnsupportedStatement, "FOR UPDATE cannot be applied to the nullable side of an outer join");
    try expect("SELECT j.id FROM jobs j LEFT JOIN users u ON u.id = j.uid ORDER BY j.id FOR UPDATE OF j", "1;2;3;4");
    try fails("SELECT count(*) FROM jobs FOR UPDATE", error.UnsupportedStatement, "FOR UPDATE is not allowed with aggregate functions");
    try fails("SELECT DISTINCT status FROM jobs FOR UPDATE", error.UnsupportedStatement, "FOR UPDATE is not allowed with DISTINCT clause");
    try fails("SELECT status FROM jobs GROUP BY status FOR NO KEY UPDATE", error.UnsupportedStatement, "FOR NO KEY UPDATE is not allowed with GROUP BY clause");
    try fails("SELECT id FROM jobs HAVING true FOR UPDATE", error.UnsupportedStatement, "FOR UPDATE is not allowed with HAVING clause");
    try fails("SELECT id, row_number() OVER () FROM jobs FOR UPDATE", error.UnsupportedStatement, "FOR UPDATE is not allowed with window functions");
    try fails("SELECT id, generate_series(1, 2) FROM jobs FOR KEY SHARE", error.UnsupportedStatement, "FOR KEY SHARE is not allowed with set-returning functions in the target list");
    try fails("WITH c AS (SELECT 1 AS x) SELECT * FROM c, jobs FOR UPDATE OF c", error.UnsupportedStatement, "FOR UPDATE cannot be applied to a WITH query");
    try fails("SELECT * FROM generate_series(1, 2) g, jobs FOR UPDATE OF g", error.UnsupportedStatement, "FOR UPDATE cannot be applied to a function");
    try fails("SELECT * FROM (SELECT status, count(*) FROM jobs GROUP BY status) s FOR UPDATE", error.UnsupportedStatement, "FOR UPDATE is not allowed with GROUP BY clause");
    try fails("VALUES (1) FOR UPDATE", error.UnsupportedStatement, "FOR UPDATE cannot be applied to VALUES");
    try expect("SELECT 1 FOR UPDATE", "1");
    // Several clauses: the strongest strength and wait apply.
    try expect("SELECT id FROM jobs ORDER BY id DESC FOR UPDATE OF jobs FOR SHARE OF jobs", "4;3;2;1");
    const ro = try db.begin();
    _ = try run(ro, "SET TRANSACTION READ ONLY");
    try failsOn(ro, "SELECT j.id FROM jobs j JOIN users u ON u.id = j.uid FOR UPDATE", error.ReadOnlyTransaction, "cannot execute SELECT FOR UPDATE in a read-only transaction");
    db.abort(ro);
    try empty();
}

// ---- U-19: maintenance commands -----------------------------------------

/// Autocommit statement with its command tag.
fn tagged(source: []const u8, tag: anytype) !void {
    try exec(source);
    const got = db.lastOutcome().command;
    if (got != tag) std.debug.print("{s}: tag {s}\n", .{ source, @tagName(got) });
    try check(got == tag);
}

fn maintenanceCommands() !void {
    try exec("CREATE TABLE m1 (a INT PRIMARY KEY, b TEXT)");
    try exec("CREATE TABLE m2 (a INT)");
    try exec("CREATE INDEX m1_b ON m1 (b)");
    try exec("CREATE TABLE mp (a INT, b INT) PARTITION BY RANGE (a)");
    try exec("CREATE TABLE mp1 PARTITION OF mp FOR VALUES FROM (0) TO (10)");
    try exec("INSERT INTO m1 VALUES (1, 'x'), (2, 'y')");
    try exec("INSERT INTO mp VALUES (1, 1)");
    try exec("UPDATE m1 SET b = 'z' WHERE a = 2");
    for ([_][]const u8{ "VACUUM", "VACUUM m1", "VACUUM FULL m1", "VACUUM ANALYZE m1", "VACUUM (VERBOSE, ANALYZE) m1", "VACUUM (FULL, FREEZE) m1, m2", "VACUUM (INDEX_CLEANUP off, PARALLEL 2) m1", "VACUUM VERBOSE m1", "VACUUM mp", "VACUUM ONLY mp1" }) |source| try tagged(source, .vacuum);
    for ([_][]const u8{ "ANALYZE", "ANALYZE m1", "ANALYZE VERBOSE m1", "ANALYZE m1 (b)", "ANALYZE (SKIP_LOCKED) m1 (a, b), m2", "ANALYZE mp" }) |source| try tagged(source, .analyze);
    for ([_][]const u8{ "REINDEX TABLE m1", "REINDEX INDEX m1_b", "REINDEX INDEX m1_pkey", "REINDEX SCHEMA public", "REINDEX DATABASE", "REINDEX SYSTEM", "REINDEX TABLE CONCURRENTLY m1", "REINDEX (VERBOSE) TABLE m1", "REINDEX TABLE mp" }) |source| try tagged(source, .reindex);
    for ([_][]const u8{ "CLUSTER m1 USING m1_b", "CLUSTER", "CLUSTER VERBOSE m1 USING m1_pkey" }) |source| try tagged(source, .cluster);
    try tagged("CHECKPOINT", .checkpoint);
    try expect("SELECT a, b FROM m1 ORDER BY a", "1|x;2|z");
    try fails("ANALYZE m1 (zz)", error.ColumnNotFound, "column \"zz\" of relation \"m1\" does not exist");
    try fails("VACUUM m1 (b)", error.Syntax, "ANALYZE option must be specified when a column list is provided");
    try fails("VACUUM nosuch", error.TableNotFound, null);
    try fails("VACUUM (bogus) m1", error.Syntax, "unrecognized VACUUM option \"bogus\"");
    try fails("ANALYZE (full) m1", error.Syntax, "unrecognized ANALYZE option \"full\"");
    try fails("REINDEX TABLE nosuch", error.TableNotFound, "relation \"nosuch\" does not exist");
    try fails("REINDEX INDEX nosuch", error.TableNotFound, "relation \"nosuch\" does not exist");
    try fails("REINDEX DATABASE other", error.UnsupportedStatement, "can only reindex the currently open database");
    try fails("CLUSTER m2", error.UndefinedObject, "there is no previously clustered index for table \"m2\"");
    try fails("CLUSTER m1 USING nosuch", error.UndefinedObject, "index \"nosuch\" for table \"m1\" does not exist");
    // Transaction blocks.
    const t = try db.begin();
    try failsOn(t, "VACUUM m1", error.ActiveSqlTransaction, "VACUUM cannot run inside a transaction block");
    db.abort(t);
    // ReindexPartitions: a partitioned table or index refuses a block.
    try exec("CREATE INDEX mp_b ON mp (b)");
    const partitioned_index = try db.begin();
    try failsOn(partitioned_index, "REINDEX INDEX mp_b", error.ActiveSqlTransaction, "REINDEX INDEX cannot run inside a transaction block");
    try same(db.errorReport(error.ActiveSqlTransaction).?.text(.context), "while reindexing partitioned index \"public.mp_b\"");
    db.abort(partitioned_index);
    const partitioned_table = try db.begin();
    try failsOn(partitioned_table, "REINDEX TABLE mp", error.ActiveSqlTransaction, "REINDEX TABLE cannot run inside a transaction block");
    db.abort(partitioned_table);
    try tagged("REINDEX INDEX mp_b", .reindex);
    // An exclusion constraint's index: no concurrent rebuild (0A000); a
    // table's REINDEX CONCURRENTLY skips it with a WARNING.
    try exec("CREATE TABLE mx (c1 int, c2 int4range, EXCLUDE USING gist (c2 WITH &&))");
    try fails("REINDEX INDEX CONCURRENTLY mx_c2_excl", error.UnsupportedStatement, "concurrent index creation for exclusion constraints is not supported");
    try tagged("REINDEX INDEX mx_c2_excl", .reindex);
    try tagged("REINDEX TABLE CONCURRENTLY mx", .reindex);
    const u = try db.begin();
    try failsOn(u, "REINDEX TABLE CONCURRENTLY m1", error.ActiveSqlTransaction, "REINDEX CONCURRENTLY cannot run inside a transaction block");
    db.abort(u);
    const v = try db.begin();
    try failsOn(v, "CLUSTER", error.ActiveSqlTransaction, "CLUSTER cannot run inside a transaction block");
    db.abort(v);
    const w = try db.begin();
    _ = try run(w, "CLUSTER m1 USING m1_b");
    _ = try run(w, "REINDEX TABLE m1");
    _ = try run(w, "CHECKPOINT");
    db.abort(w);
    // Privileges: VACUUM / ANALYZE skip with a WARNING; REINDEX, CLUSTER
    // and CHECKPOINT refuse (42501).
    try exec("CREATE ROLE m_user");
    try exec("SET ROLE m_user");
    try tagged("VACUUM m1", .vacuum);
    try tagged("ANALYZE m1", .analyze);
    try fails("REINDEX TABLE m1", error.InsufficientPrivilege, "permission denied for table m1");
    try fails("REINDEX INDEX m1_b", error.InsufficientPrivilege, "permission denied for index m1_b");
    try fails("CLUSTER m1 USING m1_b", error.InsufficientPrivilege, "permission denied for table m1");
    try fails("REINDEX SCHEMA public", error.InsufficientPrivilege, "must be owner of schema public");
    try fails("CHECKPOINT", error.InsufficientPrivilege, "permission denied to execute CHECKPOINT command");
    try exec("RESET ROLE");
    try empty();
}

// ---- U-14 / U-29: monitoring views --------------------------------------

/// A server's session registry: two sessions of this database (the second
/// a superuser's backend running a statement inside a transaction).
const FakeServer = struct {
    signalled: ?i32 = null,
    signal_kind: ?DB.ActivitySignal = null,
    own_slot: ?u16 = null,

    fn sessions(ptr: *anyopaque, visit: DB.ActivityVisit) sql.Error!void {
        const server: *FakeServer = @ptrCast(@alignCast(ptr));
        const own: DB.ActivitySession = .{ .pid = 4242, .engine_session = 1, .database_oid = 5, .database = "postgres", .role = app_role, .application_name = "psql",
            .client_addr = "10.1.2.3", .client_port = 51000, .backend_start_us = 1000, .xact_start_us = 2000, .query_start_us = 3000, .state_change_us = 3000,
            .state = .active, .query = "SELECT * FROM pg_stat_activity", .slot = server.own_slot };
        try visit.each(visit.context, &own);
        const other: DB.ActivitySession = .{ .pid = 4343, .engine_session = 2, .database_oid = 5, .database = "postgres", .role = 10, .application_name = "worker",
            .client_addr = "10.1.2.4", .client_port = 51001, .state = .idle_in_transaction, .query = "UPDATE jobs SET pri = 1" };
        try visit.each(visit.context, &other);
    }

    fn signal(ptr: *anyopaque, pid: i32, kind: DB.ActivitySignal) bool {
        const server: *FakeServer = @ptrCast(@alignCast(ptr));
        if (pid != 4242 and pid != 4343) return false;
        server.signalled = pid;
        server.signal_kind = kind;
        return true;
    }
};
var app_role: u32 = 10;

/// A server that reports its counters and memory regions (operations lane:
/// ramsql_stat_server, ramsql_stat_memory).
const StatsServer = struct {
    fn sessions(_: *anyopaque, _: DB.ActivityVisit) sql.Error!void {}
    fn signal(_: *anyopaque, _: i32, _: DB.ActivitySignal) bool {
        return false;
    }
    fn serverStats(_: *anyopaque, out: *DB.ServerStats) void {
        out.* = .{ .start_us = 0, .uptime_us = 2500000, .connections = 3, .max_connections = 64, .connections_total = 9, .admission_rejections = 1,
            .auth_failures = 2, .statements = 77, .xact_commit = 40, .xact_rollback = 4, .wal_bytes = 4096, .wal_fsyncs = 12,
            .wal_fsync_avg_us = 150, .wal_fsync_max_us = 900, .checkpoints = 5, .checkpoints_abandoned = 1, .checkpoint_last_duration_us = 31000,
            .memory_refusals = 6 };
    }
    fn memory(_: *anyopaque, visit: DB.MemoryVisit) sql.Error!void {
        const regions = [_]DB.MemoryRegion{
            .{ .region = "ledger", .used_bytes = 1024, .capacity_bytes = 8192 },
            .{ .database_oid = 5, .database = "postgres", .region = "table_banks", .used_bytes = 64, .capacity_bytes = 4096 },
            .{ .database_oid = 5, .database = "postgres", .region = "wal_buffer", .capacity_bytes = 65540 },
        };
        for (&regions) |*region| try visit.each(visit.context, region);
    }
};

fn serverStatistics() !void {
    // Without a registry (or without its statistics hooks) the views are empty.
    try expect("SELECT count(*) FROM ramsql_stat_server", "0");
    try expect("SELECT count(*) FROM pg_catalog.ramsql_stat_memory", "0");
    var server: FakeServer = .{};
    db.activity_registry = .{ .ptr = &server, .sessions = &FakeServer.sessions, .signal = &FakeServer.signal };
    try expect("SELECT count(*) FROM ramsql_stat_server", "0");
    var stats: StatsServer = .{};
    db.activity_registry = .{ .ptr = &stats, .sessions = &StatsServer.sessions, .signal = &StatsServer.signal, .server_stats = &StatsServer.serverStats, .memory = &StatsServer.memory };
    defer db.activity_registry = null;
    try expect("SELECT server_start, uptime_seconds, connections, max_connections, connections_total, admission_rejections, auth_failures, statements FROM ramsql_stat_server",
        "2000-01-01 00:00:00+00|2.5|3|64|9|1|2|77");
    try expect("SELECT xact_commit, xact_rollback, wal_bytes, wal_fsyncs, wal_fsync_avg_us, wal_fsync_max_us FROM ramsql_stat_server", "40|4|4096|12|150|900");
    try expect("SELECT checkpoints, checkpoints_abandoned, checkpoint_last_duration_us, checkpoint_last_stall_us, memory_refusals FROM ramsql_stat_server", "5|1|31000|NULL|6");
    try expect("SELECT datid, datname, region, used_bytes, capacity_bytes FROM ramsql_stat_memory ORDER BY region",
        "NULL|NULL|ledger|1024|8192;5|postgres|table_banks|64|4096;5|postgres|wal_buffer|NULL|65540");
    try expect("SELECT sum(capacity_bytes) FROM ramsql_stat_memory WHERE datid IS NOT NULL", "69636");
    // The engine counts its top-level statements (pg_stat_database has no
    // such column; the server sums them into ramsql_stat_server).
    const before = db.database_stats.statements;
    try exec("SELECT 1");
    try exec("SELECT 2");
    try check(db.database_stats.statements == before + 2);
    try empty();
}

fn monitoring() !void {
    // Without a server registry: the running session alone.
    try expect("SELECT state, query, backend_type, datname, leader_pid IS NULL FROM pg_stat_activity", "active|SELECT state, query, backend_type, datname, leader_pid IS NULL FROM pg_stat_activity|client backend|postgres|t");
    try exec("CREATE TABLE st1 (a INT PRIMARY KEY, b TEXT)");
    try exec("INSERT INTO st1 VALUES (1, 'x'), (2, 'x'), (3, 'x'), (4, 'x'), (5, 'x')");
    try exec("UPDATE st1 SET b = 'y' WHERE a = 1");
    try exec("DELETE FROM st1 WHERE a = 2");
    try expect("SELECT b FROM st1 WHERE a = 3", "x");
    try expect("SELECT count(*) FROM st1", "4");
    try expect("SELECT relname, n_tup_ins, n_tup_upd, n_tup_del, n_live_tup FROM pg_stat_user_tables WHERE relname = 'st1'", "st1|5|1|1|4");
    try expect("SELECT vacuum_count, analyze_count, n_mod_since_analyze, n_ins_since_vacuum FROM pg_stat_user_tables WHERE relname = 'st1'", "0|0|7|5");
    try expect("SELECT seq_scan > 0, idx_scan > 0 FROM pg_stat_all_tables WHERE relname = 'st1'", "t|t");
    try exec("VACUUM ANALYZE st1");
    try expect("SELECT vacuum_count, analyze_count, n_mod_since_analyze, n_ins_since_vacuum FROM pg_stat_user_tables WHERE relname = 'st1'", "1|1|0|0");
    try expect("SELECT relname, indexrelname, idx_scan FROM pg_stat_user_indexes WHERE relname = 'st1'", "st1|st1_pkey|0");
    try expect("SELECT relname, heap_blks_read, toast_blks_read, tidx_blks_hit FROM pg_statio_user_tables WHERE relname = 'st1'", "st1|0|NULL|NULL");
    try expect("SELECT indexrelname, idx_blks_hit FROM pg_statio_user_indexes WHERE relname = 'st1'", "st1_pkey|0");
    try expect("SELECT datname, numbackends, xact_commit > 0 FROM pg_stat_database ORDER BY datid", "NULL|0|f;postgres|1|t");
    // pg_locks: the transaction's virtualxid, its table locks and advisory locks.
    const l = try db.begin();
    _ = try run(l, "LOCK TABLE st1 IN SHARE MODE");
    _ = try run(l, "SELECT pg_advisory_xact_lock(5), pg_advisory_xact_lock(1, 2)");
    try expectOn(l, "SELECT locktype, relation = 'st1'::regclass, mode, granted FROM pg_locks WHERE locktype <> 'advisory' ORDER BY 1, 3", "relation|t|ShareLock|t;virtualxid|NULL|ExclusiveLock|t");
    try expectOn(l, "SELECT locktype, classid, objid, objsubid, mode, granted FROM pg_locks WHERE locktype = 'advisory' ORDER BY objid", "advisory|1|2|2|ExclusiveLock|t;advisory|0|5|1|ExclusiveLock|t");
    db.abort(l);
    // Backend signals without a server: an unknown pid warns.
    try expect("SELECT pg_cancel_backend(99999), pg_terminate_backend(99999), pg_cancel_backend(NULL)", "f|f|NULL");
    try fails("SELECT pg_terminate_backend(1, -1)", error.NumericValueOutOfRange, "\"timeout\" must not be negative");
    // A server registry: every session, privileges per row, signals.
    var server: FakeServer = .{};
    db.activity_registry = .{ .ptr = &server, .sessions = &FakeServer.sessions, .signal = &FakeServer.signal };
    defer db.activity_registry = null;
    try expect("SELECT pid, usename, application_name, client_addr, client_port, state, query FROM pg_stat_activity ORDER BY pid",
        "4242|ramsql|psql|10.1.2.3|51000|active|SELECT * FROM pg_stat_activity;4343|ramsql|worker|10.1.2.4|51001|idle in transaction|UPDATE jobs SET pri = 1");
    try expect("SELECT pg_cancel_backend(4343), pg_terminate_backend(4242), pg_cancel_backend(7)", "t|t|f");
    try check(server.signalled.? == 4242 and server.signal_kind.? == .terminate);
    // Canceling the calling backend cancels this very statement (57014), as
    // native: the server's signal would arrive after the statement ended.
    const own_pid = db.default_session_state.pid;
    db.default_session_state.pid = 4242;
    try fails("SELECT pg_cancel_backend(pg_backend_pid())", error.QueryCanceled, "canceling statement due to user request");
    db.default_session_state.pid = own_pid;
    try check(server.signalled.? == 4242 and server.signal_kind.? == .terminate);
    try expect("SELECT numbackends FROM pg_stat_database WHERE datname = 'postgres'", "2");
    // Another role sees its own session and not the superuser's details;
    // signalling a superuser's backend is refused.
    try exec("CREATE ROLE mon_user");
    try exec("SET ROLE mon_user");
    try expect("SELECT pid, state, query, client_addr FROM pg_stat_activity ORDER BY pid", "4242|NULL|<insufficient privilege>|NULL;4343|NULL|<insufficient privilege>|NULL");
    try fails("SELECT pg_cancel_backend(4343)", error.InsufficientPrivilege, "permission denied to cancel query");
    try fails("SELECT pg_terminate_backend(4343)", error.InsufficientPrivilege, "permission denied to terminate process");
    try exec("RESET ROLE");
    try empty();
}

// ---- U-15: partitioned and inheritance families -------------------------

/// pg_stats and pg_statistic (round 21, types lane): the statistics
/// analyze.c computes for a table small enough to be sampled whole.
var stat_heap: [1 << 16]u8 align(16) = undefined;
var stat_region: [4 << 20]u8 align(16) = undefined;
fn columnStatistics() !void {
    // The arrays of a statistics row outgrow a cell.
    try db.bindValueMemory(&stat_heap, &stat_region, 1 << 20);
    try exec("CREATE TABLE cs (x int, y text, z int, j json)");
    try exec("INSERT INTO cs SELECT g, 'txt' || g, CASE WHEN g = 3 THEN NULL ELSE 7 END, '{}' FROM generate_series(1, 3) g");
    // Nothing before ANALYZE.
    try expect("SELECT count(*) FROM pg_stats WHERE tablename = 'cs'", "0");
    try exec("ANALYZE cs");
    // json.sql's and jsonb.sql's queries.
    try expect("SELECT attname, to_json(histogram_bounds) histogram_bounds FROM pg_stats WHERE tablename = 'cs' AND schemaname = 'public' AND attname IN ('x', 'y') ORDER BY 1", "x|[1,2,3];y|[\"txt1\",\"txt2\",\"txt3\"]");
    try expect("SELECT attname, to_jsonb(histogram_bounds) histogram_bounds FROM pg_stats WHERE tablename = 'cs' AND attname IN ('x', 'y') ORDER BY 1", "x|[1, 2, 3];y|[\"txt1\", \"txt2\", \"txt3\"]");
    // compute_scalar_stats: unique columns are -1 distinct in order; one
    // repeated value is the most common one. json has no operators: only
    // its width and NULLs.
    try expect("SELECT attname, inherited, round(null_frac::numeric, 3), avg_width, n_distinct, most_common_vals, histogram_bounds, correlation FROM pg_stats WHERE tablename = 'cs' ORDER BY attname",
        "j|f|0.000|3|0|NULL|NULL|NULL;x|f|0.000|4|-1|NULL|{1,2,3}|1;y|f|0.000|5|-1|NULL|{txt1,txt2,txt3}|1;z|f|0.333|4|-0.33333334|{7}|NULL|1");
    // Four of five rows share a value: Haas-Stokes 2 distinct, over a
    // tenth of the rows, so -0.4; the other value is no histogram.
    try exec("CREATE TABLE mc (v text)");
    try exec("INSERT INTO mc VALUES ('x'), ('x'), ('x'), ('x'), ('y')");
    try exec("ANALYZE mc");
    try expect("SELECT n_distinct, most_common_vals, most_common_freqs, histogram_bounds FROM pg_stats WHERE tablename = 'mc'", "-0.4|{x}|{0.8}|NULL");
    // pg_statistic: slots of kind 1 (MCV, `=`), 2 (histogram, `<`), 3.
    // (An OID constant: the filter runs before a relation's rows are made.)
    var oid: DB.Result = .{};
    try db.execute("SELECT 'cs'::regclass::oid", &oid);
    var slots: [256]u8 = undefined;
    try expect(try std.fmt.bufPrint(&slots, "SELECT staattnum, stakind1, staop1, stakind2, staop2, stakind3, stavalues1 FROM pg_statistic WHERE starelid = {d} AND staattnum < 4 ORDER BY 1", .{oid.row(0)[0].integer}), "1|2|97|3|97|0|{1,2,3};2|2|664|3|664|0|{txt1,txt2,txt3};3|1|96|3|97|0|{7}");
    // An index's expression has a row of its own, over the values it
    // computes; none before ANALYZE, none for a plain key.
    try exec("CREATE TABLE ixs (c1 int, c2 boolean)");
    try exec("INSERT INTO ixs VALUES (1, false), (4, true), (8, false)");
    try exec("CREATE UNIQUE INDEX ixs_expr ON ixs ((c1::text))");
    try exec("CREATE INDEX ixs_plain ON ixs (c1)");
    const expression_rows = "SELECT tablename, null_frac, n_distinct, histogram_bounds FROM pg_stats WHERE tablename IN ('ixs_expr', 'ixs_plain')";
    try expect(expression_rows, "");
    try exec("ANALYZE ixs");
    try expect(expression_rows, "ixs_expr|0|-1|{1,4,8}");
    try exec("REINDEX TABLE CONCURRENTLY ixs");
    try expect("SELECT starelid::regclass::text, count(*) FROM pg_statistic WHERE starelid IN ('ixs_expr'::regclass, 'ixs_plain'::regclass) GROUP BY starelid", "ixs_expr|1");
    // create_index.sql: ALTER TABLE keeps the statistics of the columns and
    // indexes it does not touch, and forgets a retyped column's. A new
    // column and a new index have none before the next ANALYZE.
    const kept_rows = "SELECT tablename, CASE WHEN tablename = 'ixs' THEN attname::text END FROM pg_stats WHERE tablename LIKE 'ixs%' ORDER BY 1, 2";
    try expect(kept_rows, "ixs|c1;ixs|c2;ixs_expr|NULL");
    try exec("ALTER TABLE ixs ALTER c2 TYPE text");
    try expect(kept_rows, "ixs|c1;ixs_expr|NULL");
    try exec("ALTER TABLE ixs ADD COLUMN c3 int DEFAULT 5");
    try exec("CREATE INDEX ixs_new ON ixs ((c1 + 1))");
    try expect(kept_rows, "ixs|c1;ixs_expr|NULL");
    try expect("SELECT analyze_count, n_tup_ins FROM pg_stat_user_tables WHERE relname = 'ixs'", "1|3");
    // Undone, the column has its statistics again.
    const undone = try db.begin();
    _ = try run(undone, "ALTER TABLE ixs ALTER c1 TYPE bigint");
    try expectOn(undone, kept_rows, "");
    db.abort(undone);
    try expect(kept_rows, "ixs|c1;ixs_expr|NULL");
    try exec("ANALYZE ixs");
    try expect(kept_rows, "ixs|c1;ixs|c2;ixs|c3;ixs_expr|NULL;ixs_new|NULL");
    try exec("DROP INDEX ixs_new");
    try exec("ALTER INDEX ixs_expr ALTER COLUMN 1 SET STATISTICS 0");
    try expect(expression_rows, "");
    try exec("DROP TABLE ixs");
    // polymorphism.sql: anyarray columns under array functions; the
    // catalogs are analyzed from the start (initdb).
    try expect("SELECT DISTINCT array_ndims(histogram_bounds) FROM pg_stats WHERE histogram_bounds IS NOT NULL", "1");
    try fails("SELECT max(histogram_bounds) FROM pg_stats WHERE tablename = 'pg_am'", error.TypeMismatch, "cannot compare arrays of different element types");
    // pg_statistic_ext_data (round 22): stxdexpr's rows and their arrays
    // outgrow a cell.
    try exec("CREATE STATISTICS cs_expr ON (repeat(y, 100)), (x + z), (NULLIF(x, x)) FROM cs");
    try exec("ANALYZE cs");
    try expect("SELECT length(stxdexpr::text) > 1200, stxdexpr::text LIKE '%txt3txt3%', array_length(stxdexpr, 1), stxdexpr[3]::text FROM pg_statistic_ext s JOIN pg_statistic_ext_data d ON s.oid = d.stxoid WHERE s.stxname = 'cs_expr'",
        "t|t|3|(0,0,f,1,4,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,,,,,,,,,,)");
    // A record's text longer than a cell, in an array's.
    try expect("SELECT length(ARRAY[ROW(repeat('ab', 3000), 1), ROW('a,\"b', 2)]::text), right(ARRAY[ROW(repeat('ab', 3000), 1), ROW('a,\"b', 2)]::text, 25)", "6026|ab,1)\",\"(\\\"a,\\\"\\\"b\\\",2)\"}");
    // Every row of the view prints.
    try expect("SELECT count(*) > 100, count(*) FILTER (WHERE length(s::text) = 0) FROM pg_stats s", "t|0");
    // The view hides a table whose policies filter the reader, and
    // columns without SELECT (rowsecurity.sql).
    try exec("CREATE ROLE cs_reader");
    try exec("GRANT SELECT (x) ON cs TO cs_reader");
    try exec("SET ROLE cs_reader");
    try expect("SELECT attname FROM pg_stats WHERE tablename = 'cs'", "x");
    try exec("RESET ROLE");
    try exec("ALTER TABLE cs ENABLE ROW LEVEL SECURITY");
    try expect("SELECT count(*) FROM pg_stats WHERE tablename = 'cs'", "4");
    try exec("SET ROLE cs_reader");
    try expect("SELECT count(*) FROM pg_stats WHERE tablename = 'cs'", "0");
    try exec("RESET ROLE");
    // A partitioned table: its partition's rows and its own inherited ones.
    try exec("CREATE TABLE cp (a int) PARTITION BY RANGE (a)");
    try exec("CREATE TABLE cp1 PARTITION OF cp FOR VALUES FROM (0) TO (10)");
    try exec("CREATE TABLE cp2 PARTITION OF cp FOR VALUES FROM (10) TO (20)");
    try exec("INSERT INTO cp VALUES (1), (2), (11), (12)");
    try exec("ANALYZE cp");
    try expect("SELECT tablename, inherited, histogram_bounds FROM pg_stats WHERE tablename IN ('cp', 'cp1', 'cp2') ORDER BY 1", "cp|t|{1,2,11,12};cp1|f|{1,2};cp2|f|{11,12}");
    try exec("DROP TABLE cp, cs, mc");
    try exec("DROP ROLE cs_reader");
    try db.bindValueMemory(&.{}, &.{}, 0);
}

fn familyColumns() !void {
    try exec("CREATE TABLE ev (id INT, region TEXT, ts INT) PARTITION BY RANGE (ts)");
    try exec("CREATE TABLE ev1 PARTITION OF ev FOR VALUES FROM (0) TO (100)");
    try exec("CREATE TABLE ev2 PARTITION OF ev FOR VALUES FROM (100) TO (200)");
    try exec("INSERT INTO ev VALUES (1, 'eu', 5), (2, 'us', 150)");
    // ADD COLUMN on the parent reaches every partition (the most common
    // migration of a partitioned schema); RENAME COLUMN too.
    try exec("ALTER TABLE ev ADD COLUMN payload TEXT DEFAULT 'none'");
    try expect("SELECT id, payload FROM ev ORDER BY id", "1|none;2|none");
    try exec("INSERT INTO ev VALUES (3, 'eu', 10, 'x')");
    try expect("SELECT id, payload FROM ev1 ORDER BY id", "1|none;3|x");
    try exec("ALTER TABLE ev RENAME COLUMN payload TO body");
    try expect("SELECT id, body FROM ev2", "2|none");
    try expect("SELECT id, region, ts, body FROM ONLY ev2", "2|us|150|none");
    try fails("ALTER TABLE ONLY ev ADD COLUMN z INT", error.InvalidTableDefinition, "column must be added to child tables too");
    try fails("ALTER TABLE ev1 ADD COLUMN q INT", error.WrongObjectType, "cannot add column to a partition");
    try fails("ALTER TABLE ev1 RENAME COLUMN region TO r2", error.InvalidTableDefinition, "cannot rename inherited column \"region\"");
    try exec("CREATE TABLE ev3 PARTITION OF ev FOR VALUES FROM (200) TO (300)");
    try exec("INSERT INTO ev VALUES (4, 'us', 250, 'y')");
    try expect("SELECT id, body FROM ev3", "4|y");
    // Inheritance: a child's own columns stay; the new one follows them.
    try exec("CREATE TABLE base (a INT)");
    try exec("CREATE TABLE kid (b INT) INHERITS (base)");
    try exec("INSERT INTO kid VALUES (1, 2)");
    try exec("ALTER TABLE base ADD COLUMN c INT DEFAULT 7");
    try expect("SELECT a, b, c FROM kid", "1|2|7");
    try expect("SELECT a, c FROM base", "1|7");
    try empty();
}

// ---- U-24 / U-34: refresh concurrently, row assignment from a sub-SELECT --

fn smallForms() !void {
    try exec("CREATE TABLE t1 (a INT, b INT)");
    try exec("INSERT INTO t1 VALUES (1, 2), (3, 4)");
    try exec("CREATE MATERIALIZED VIEW mv1 AS SELECT a, b FROM t1");
    try fails("REFRESH MATERIALIZED VIEW CONCURRENTLY mv1", error.ObjectNotInPrerequisiteState, "cannot refresh materialized view \"public.mv1\" concurrently");
    try exec("CREATE UNIQUE INDEX mv1_a ON mv1 (a)");
    try exec("INSERT INTO t1 VALUES (5, 6)");
    try exec("REFRESH MATERIALIZED VIEW CONCURRENTLY mv1");
    try expect("SELECT a FROM mv1 ORDER BY a", "1;3;5");
    try fails("REFRESH MATERIALIZED VIEW CONCURRENTLY mv1 WITH NO DATA", error.Syntax, null);
    try exec("CREATE MATERIALIZED VIEW mv2 AS SELECT a FROM t1 WITH NO DATA");
    try exec("CREATE UNIQUE INDEX mv2_a ON mv2 (a)");
    try fails("REFRESH MATERIALIZED VIEW CONCURRENTLY mv2", error.UnsupportedStatement, "CONCURRENTLY cannot be used when the materialized view is not populated");
    // The unique index is looked for after the query ran (matview.sql:
    // the view's own query drops it; qualified, as REFRESH runs with a
    // restricted search_path).
    try exec("CREATE FUNCTION mv3_drop() RETURNS bool AS $$ BEGIN EXECUTE 'DROP INDEX IF EXISTS public.mv3_i'; RETURN true; END; $$ LANGUAGE plpgsql");
    try exec("CREATE MATERIALIZED VIEW mv3 AS SELECT 1 AS i WHERE mv3_drop()");
    try exec("CREATE UNIQUE INDEX mv3_i ON mv3 (i)");
    try fails("REFRESH MATERIALIZED VIEW CONCURRENTLY mv3", error.UnsupportedStatement, "could not find suitable unique index on materialized view \"mv3\"");
    // A comparison is an index key element (a boolean).
    try exec("CREATE MATERIALIZED VIEW mv4 AS SELECT sum(a) AS total FROM t1");
    try exec("CREATE UNIQUE INDEX mv4_e ON mv4 ((total > 0))");
    try expect("SELECT count(*) FROM pg_indexes WHERE indexname = 'mv4_e'", "1");
    // UPDATE ... SET (a, b) = (SELECT ...): uncorrelated and correlated.
    try exec("UPDATE t1 SET (a, b) = (SELECT 10, 20) WHERE a = 1");
    try exec("UPDATE t1 SET (a, b) = (SELECT x.a + 1, x.b + 1 FROM t1 x WHERE x.a = t1.a) WHERE a = 3");
    try expect("SELECT a, b FROM t1 ORDER BY a", "4|5;5|6;10|20");
    try fails("UPDATE t1 SET (a, b) = (SELECT 1, 2 UNION ALL SELECT 3, 4)", error.CardinalityViolation, null);
    try fails("UPDATE t1 SET (a, b) = (SELECT 1)", error.Syntax, "number of columns does not match number of values");
}

// ---- U-22: ALTER FUNCTION forms ------------------------------------------

fn alterFunctions() !void {
    try exec("CREATE FUNCTION f1(a INT) RETURNS INT LANGUAGE sql AS 'SELECT a + 1'");
    try exec("CREATE FUNCTION f2(a INT) RETURNS INT LANGUAGE sql AS 'SELECT a + 2'");
    try exec("ALTER FUNCTION f1(INT) SET search_path = public, pg_temp");
    try exec("ALTER FUNCTION f1(INT) SECURITY DEFINER");
    try exec("ALTER FUNCTION f1(INT) IMMUTABLE STRICT");
    try expect("SELECT provolatile, proisstrict, prosecdef FROM pg_proc WHERE proname = 'f1'", "i|t|t");
    try expect("SELECT array_length(proconfig, 1) FROM pg_proc WHERE proname = 'f1'", "1");
    try exec("ALTER FUNCTION f1(INT) RESET search_path");
    try expect("SELECT array_length(proconfig, 1) FROM pg_proc WHERE proname = 'f1'", "NULL");
    try exec("ALTER FUNCTION f1(INT) SET search_path = pg_catalog SET search_path TO DEFAULT");
    try expect("SELECT array_length(proconfig, 1) FROM pg_proc WHERE proname = 'f1'", "NULL");
    try exec("ALTER FUNCTION f1(INT) SET search_path = public");
    try exec("ALTER FUNCTION f1(INT) RESET ALL");
    try expect("SELECT array_length(proconfig, 1) FROM pg_proc WHERE proname = 'f1'", "NULL");
    try fails("ALTER FUNCTION f1(INT) RENAME TO f2", error.DuplicateFunction, "function f2(integer) already exists in schema \"public\"");
    try exec("ALTER FUNCTION f1(INT) RENAME TO f3");
    try expect("SELECT f3(1)", "2");
    try exec("CREATE SCHEMA s9");
    try exec("ALTER FUNCTION f3(INT) SET SCHEMA s9");
    try expect("SELECT s9.f3(5)", "6");
    try fails("ALTER FUNCTION f3(INT) COST 10", error.UndefinedFunction, "function f3(integer) does not exist");
    try exec("ALTER FUNCTION s9.f3(INT) CALLED ON NULL INPUT SECURITY INVOKER VOLATILE COST 10 PARALLEL SAFE LEAKPROOF RESTRICT");
    try expect("SELECT provolatile, proisstrict, prosecdef FROM pg_proc WHERE proname = 'f3'", "v|f|f");
}

// ---- U-18: EXPLAIN --------------------------------------------------------

fn explainForms() !void {
    try exec("CREATE TABLE ea (id INT PRIMARY KEY, v INT, g INT)");
    try exec("CREATE TABLE eb (id INT PRIMARY KEY, a_id INT, w TEXT)");
    try expect("EXPLAIN (COSTS OFF) SELECT 1", "Result");
    try expect("EXPLAIN (COSTS OFF) SELECT * FROM ea", "Seq Scan on ea");
    try expect("EXPLAIN (COSTS OFF) SELECT * FROM ea WHERE id = 1", "Index Scan using ea_pkey on ea;  Index Cond: (id = 1)");
    try expect("EXPLAIN (COSTS OFF) SELECT g, count(*) FROM ea GROUP BY g", "HashAggregate;  Group Key: g;  ->  Seq Scan on ea");
    try expect("EXPLAIN (COSTS OFF) SELECT count(*) FROM ea", "Aggregate;  ->  Seq Scan on ea");
    try expect("EXPLAIN (COSTS OFF) SELECT * FROM ea UNION ALL SELECT * FROM ea", "Append;  ->  Seq Scan on ea;  ->  Seq Scan on ea ea_1");
    // EXPLAIN prints the executor's join (49c2867c): left-deep in FROM
    // order, the later source (eb) hashed and probed by ea's rows.
    try expect("EXPLAIN (COSTS OFF) SELECT ea.id FROM ea JOIN eb ON eb.a_id = ea.id ORDER BY 1 LIMIT 3", "Limit;  ->  Sort;        Sort Key: ea.id;        ->  Hash Join;              Hash Cond: (eb.a_id = ea.id);              ->  Seq Scan on ea;              ->  Hash;                    ->  Seq Scan on eb");
    try expect("EXPLAIN (COSTS OFF) SELECT * FROM ea JOIN eb ON eb.a_id = ea.id FOR UPDATE", "LockRows;  ->  Hash Join;        Hash Cond: (eb.a_id = ea.id);        ->  Seq Scan on ea;        ->  Hash;              ->  Seq Scan on eb");
    // EXPLAIN shows what RamSQL really executes (49c2867c), and RamSQL has
    // no cost model: the costs print as zero. PostgreSQL prints
    // cost=0.00..30.40 here (10 assumed pages of a never-analysed table).
    try expect("EXPLAIN SELECT * FROM ea", "Seq Scan on ea  (cost=0.00..0.00 rows=2040 width=12)");
    try exec("INSERT INTO ea VALUES (1, 1, 1), (2, 2, 1)");
    try expect("EXPLAIN ANALYZE SELECT * FROM ea", "Seq Scan on ea  (cost=0.00..0.00 rows=2 width=12) (actual time=0.000..0.000 rows=2.00 loops=1);Planning Time: 0.000 ms;Execution Time: 0.000 ms");
    try expect("EXPLAIN (ANALYZE, COSTS OFF, SUMMARY OFF, BUFFERS) SELECT g FROM ea WHERE v > 1", "Seq Scan on ea (actual time=0.000..0.000 rows=1.00 loops=1)");
    try expect("EXPLAIN VERBOSE SELECT 1", "Result  (cost=0.00..0.00 rows=1 width=4);  Output: 1");
    try fails("EXPLAIN (FORMAT YAML) SELECT 1", error.UnsupportedStatement, null);
    try fails("EXPLAIN (BOGUS) SELECT 1", error.Syntax, null);
}

// ---- U-20: multi-object DROP ---------------------------------------------

fn dropLists() !void {
    try exec("CREATE TABLE dp (id INT PRIMARY KEY)");
    try exec("CREATE TABLE dc (id INT, p INT REFERENCES dp)");
    try exec("CREATE TABLE dx (a INT)");
    // Objects dropped together: a referenced table before its referrer.
    try exec("DROP TABLE dp, dc");
    try exec("CREATE TABLE dp (id INT PRIMARY KEY)");
    try exec("CREATE TABLE dc (id INT, p INT REFERENCES dp)");
    // All or nothing.
    try fails("DROP TABLE dp, nosuch", error.TableNotFound, "table \"nosuch\" does not exist");
    try expect("SELECT count(*) FROM dp", "0");
    try exec("DROP TABLE IF EXISTS nosuch, dx");
    try fails("DROP TABLE dx", error.TableNotFound, null);
    // An object named twice (case-folded) is dropped once, as native.
    try exec("CREATE TABLE dd1 (id INT)");
    try exec("DROP TABLE dd1, DD1, dd1");
    try fails("DROP TABLE dd1", error.TableNotFound, null);
    try exec("CREATE FUNCTION g1() RETURNS INT LANGUAGE sql AS 'SELECT 1'");
    try exec("CREATE FUNCTION g2(INT) RETURNS INT LANGUAGE sql AS 'SELECT 1'");
    try exec("DROP FUNCTION g1(), g2(INT)");
    try fails("SELECT g1()", error.UndefinedFunction, null);
    try exec("CREATE INDEX dc_i ON dc (id)");
    try exec("CREATE INDEX dc_j ON dc (p)");
    try fails("DROP INDEX CONCURRENTLY dc_i, dc_j", error.UnsupportedStatement, "DROP INDEX CONCURRENTLY does not support dropping multiple objects");
    try exec("DROP INDEX dc_i, dc_j");
    try exec("CREATE VIEW v1 AS SELECT * FROM dc");
    try exec("CREATE VIEW v2 AS SELECT * FROM v1");
    try exec("DROP VIEW v1, v2");
    const t = try db.begin();
    _ = try run(t, "DROP TABLE dp, dc CASCADE");
    db.abort(t);
    try expect("SELECT count(*) FROM dc", "0");
    try exec("DROP TABLE dp, dc");
    try empty();
    // A partitioned table whose foreign key references itself, dropped with
    // its partition in either order (PostgreSQL collects the listed objects
    // first; one already being deleted is no error). The partition alone
    // stays 2BP01: the key's clone depends on it.
    for ([_][]const u8{ "DROP TABLE sfp, sfc1", "DROP TABLE sfc1, sfp" }) |drop| {
        try exec("CREATE TABLE sfp (a INT PRIMARY KEY, f INT REFERENCES sfp) PARTITION BY LIST (a)");
        try exec("CREATE TABLE sfc1 PARTITION OF sfp FOR VALUES IN (1)");
        try fails("DROP TABLE sfc1", error.DependentObjects, "cannot drop table sfc1 because other objects depend on it");
        try exec(drop);
        try fails("SELECT * FROM sfp", error.TableNotFound, null);
        try fails("SELECT * FROM sfc1", error.TableNotFound, null);
        try empty();
    }
    // Inheritance children listed after or before their parent.
    for ([_][]const u8{ "DROP TABLE ip2, ic2", "DROP TABLE ic2, ip2" }) |drop| {
        try exec("CREATE TABLE ip2 (a INT)");
        try exec("CREATE TABLE ic2 () INHERITS (ip2)");
        try exec(drop);
        try fails("SELECT * FROM ic2", error.TableNotFound, null);
        try empty();
    }
}

/// SERIAL in a table created unqualified in the search path's schema:
/// its default names the sequence in that schema (was 3F000).
fn serialOnPath() !void {
    try exec("CREATE SCHEMA sp");
    try exec("SET search_path TO sp");
    try exec("CREATE TABLE st (id SERIAL PRIMARY KEY, v INT)");
    try exec("INSERT INTO st (v) VALUES (10), (20)");
    try expect("SELECT id, v FROM st ORDER BY id", "1|10;2|20");
    try expect("SELECT pg_get_serial_sequence('st', 'id')", "sp.st_id_seq");
    try exec("RESET search_path");
    try expect("SELECT count(*) FROM sp.st", "2");
    try exec("INSERT INTO sp.st (v) VALUES (30)");
    try expect("SELECT max(id) FROM sp.st", "3");
    try exec("DROP SCHEMA sp CASCADE");
    try empty();
}

pub fn main(init: std.process.Init) !void {
    const sections = [_]struct { name: []const u8, run: *const fn () anyerror!void }{
        .{ .name = "row locking", .run = &rowLocking },
        .{ .name = "job queue", .run = &jobQueue },
        .{ .name = "locked views", .run = &lockedViews },
        .{ .name = "locking errors", .run = &lockingErrors },
        .{ .name = "maintenance", .run = &maintenanceCommands },
        .{ .name = "monitoring", .run = &monitoring },
        .{ .name = "server statistics", .run = &serverStatistics },
        .{ .name = "column statistics", .run = &columnStatistics },
        .{ .name = "family columns", .run = &familyColumns },
        .{ .name = "small forms", .run = &smallForms },
        .{ .name = "alter function", .run = &alterFunctions },
        .{ .name = "explain", .run = &explainForms },
        .{ .name = "drop lists", .run = &dropLists },
        .{ .name = "serial on search path", .run = &serialOnPath },
    };
    for (sections) |section| {
        section.run() catch |err| {
            std.debug.print("ddl-compat section '{s}' stopped after {d} assertions: {s}\n", .{ section.name, assertions, @errorName(err) });
            return err;
        };
    }
    var report: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"sql-ddl-compat\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
