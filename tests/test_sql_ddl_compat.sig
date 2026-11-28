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

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 32, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 6, .sequences = 8, .schemas = 8, .expr_nodes = 1024, .row_locks = 64, .share_holders = 4 });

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
            const cell = &result.rows[row].cells[column];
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

pub fn main(init: std.process.Init) !void {
    const sections = [_]struct { name: []const u8, run: *const fn () anyerror!void }{
        .{ .name = "row locking", .run = &rowLocking },
        .{ .name = "job queue", .run = &jobQueue },
        .{ .name = "locked views", .run = &lockedViews },
        .{ .name = "locking errors", .run = &lockingErrors },
        .{ .name = "maintenance", .run = &maintenanceCommands },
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
