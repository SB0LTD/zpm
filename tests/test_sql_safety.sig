//! Safety contract (B12 wave 7, safety lane): crash, undefined-behaviour
//! and silent-wrong-result paths of the production-readiness audit
//! (robustness RB-* and limits LIM-* findings), each checked against native
//! PostgreSQL 18.7 (database locale C.UTF-8) where PostgreSQL answers:
//!
//! - RB-01: recursion fails with 54001 "stack depth limit exceeded" (and
//!   PostgreSQL's HINT) before the native stack overflows, on the main
//!   thread and on a 4 MiB worker thread (RAMSQL's release reactors).
//! - RB-02: values the write path accepts replay from the change log
//!   (AT TIME ZONE displacements, timestamp(0) rounding, circle radius) or
//!   fail the statement with PostgreSQL's error (daterange extremes,
//!   AT TIME ZONE range).
//! - RB-03: the simple single-table SELECT runs every target once.
//! - RB-04: sequence CACHE in closed form (huge CACHE, i64 bounds).
//! - RB-05 to RB-09, RB-31, LIM-01, LIM-40: as their sections say.
//!
//! Every write runs autocommit on the primary; its change record (if any) is
//! applied to a replica, and probes must answer identically on both.
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql");
const workers = @import("worker_thread");
const pg_types = @import("pg_types");
const Wire = pg_types.Types(DB.Result);

const DB = sql.Database(.{ .tables = 24, .columns = 20, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 256, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 16, .schemas = 12, .expr_nodes = 1024, .catalog_objects = 64, .relations = 8,
    .subqueries = 16, .work_rows = 2048, .result_rows = 64, .table_indexes = 8, .routines = 16, .routine_depth = 64, .routine_bytes = 2048,
    .advisory_locks = 16 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("safety contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.SafetyContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output; reg*
/// columns print names through `target`'s catalog, as the wire does).
fn render(target: *DB, result: *const DB.Result) ![]const u8 {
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
            const text = if (cell.* == .null_value) "NULL" else if (try result.formatNominalTextIn(column, cell, &target.session, &cell_buffer)) |len| cell_buffer[0..len] else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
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

var result_storage: DB.Result = .{};

fn query(target: *DB, source: []const u8) ![]const u8 {
    const result = &result_storage;
    target.execute(source, result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(target, result);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the rendered rows.
fn replicate(source: []const u8) ![]const u8 {
    const result = &result_storage;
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
    return render(&db, result);
}

fn run(source: []const u8) !void {
    _ = try replicate(source);
}

fn rows(source: []const u8, wanted: []const u8) !void {
    try same(try replicate(source), wanted);
}

/// The autocommit statement fails with the error named `wanted`; it wrote
/// no record and left no transaction behind.
fn rejects(source: []const u8, wanted: []const u8) !void {
    const result = &result_storage;
    var used: usize = 0;
    if (db.executeChanges(source, result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s} (wanted {s})\n", .{ source, wanted });
        try check(false);
    } else |err| {
        if (!std.mem.eql(u8, @errorName(err), wanted)) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), wanted });
        try check(std.mem.eql(u8, @errorName(err), wanted));
    }
    try check(used == 0);
    try check(db.usage().transactions == 0);
}

/// The last failure's described field.
fn field(err: anyerror, which: sql.messages.Field) []const u8 {
    const report = db.errorReport(err) orelse return "";
    return report.text(which);
}

/// Every probe answers identically on the primary and the replica.
fn sameState(probes: []const []const u8) !void {
    for (probes) |probe| {
        const left = try query(&db, probe);
        var copy: [16384]u8 = undefined;
        @memcpy(copy[0..left.len], left);
        const right = try query(&replica, probe);
        if (!std.mem.eql(u8, copy[0..left.len], right)) std.debug.print("replay differs: {s}\n  primary {s}\n  replica {s}\n", .{ probe, copy[0..left.len], right });
        try check(std.mem.eql(u8, copy[0..left.len], right));
    }
}

fn reset() void {
    db.initInPlace();
    replica.initInPlace();
}

// ---- RB-01: stack depth ------------------------------------------------------

/// Six nested built-in calls per level around the recursive call (the
/// audit's repro: walk(12) overflowed a 4 MiB reactor).
const walk_function = "CREATE FUNCTION walk(n int) RETURNS text LANGUAGE plpgsql AS $$ BEGIN IF n <= 0 THEN RETURN 'x'; END IF; " ++
    "RETURN upper(coalesce(nullif(btrim(lower(substr(walk(n-1),1))),''),'x')); END $$";

/// A statement-level nest of 20 built-ins inside each routine level: 64
/// levels need far more stack than any thread has.
const nest_function = "CREATE FUNCTION nest(n int) RETURNS int LANGUAGE plpgsql AS $$ BEGIN IF n <= 0 THEN RETURN 0; END IF; " ++
    "RETURN abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(nest(n-1))))))))))))))))))))); END $$";

/// A statement as deep as the Config allows: it returns `wanted` when the
/// thread's stack holds it, or the guard fails it with 54001 first; it
/// never overflows.
fn deepest(source: []const u8, wanted: []const u8) !void {
    const outcome: []const u8 = if (replicate(source)) |text| text else |err| @errorName(err);
    std.debug.print("RB-01: {s} on the main thread ({d} KiB stack): {s}\n", .{ source, sql.stack_guard.depthKib(), outcome });
    try check(std.mem.eql(u8, outcome, wanted) or std.mem.eql(u8, outcome, "StackDepthExceeded"));
}

fn stackDepth() !void {
    reset();
    try run(walk_function);
    try run(nest_function);
    try rows("SELECT walk(3)", "X");
    // The main thread: the Config allows 64 routine levels. walk's (six
    // built-ins a level) may fit the stack; nest's cannot, and the guard
    // fails the statement first.
    try deepest("SELECT walk(63)", "X");
    try rejects("SELECT nest(63)", "StackDepthExceeded");
    try same(field(error.StackDepthExceeded, .message), "stack depth limit exceeded");
    const hint = field(error.StackDepthExceeded, .hint);
    try check(std.mem.startsWith(u8, hint, "Increase the configuration parameter \"max_stack_depth\" (currently "));
    try check(std.mem.endsWith(u8, hint, "kB), after ensuring the platform's stack depth limit is adequate."));
    // The session and the database carry on.
    try rows("SELECT walk(2), 1 + 1", "X|2");
    const main_depth = sql.stack_guard.depthKib();
    try check(main_depth != 0);
    // A worker thread with RAMSQL's reactor stack (4 MiB in release).
    if (workers.available) {
        var thread: workers.Thread = .{};
        try thread.start(deepOnWorker, null);
        try thread.join();
        std.debug.print("RB-01: worker usable depth {d} KiB, requested stack {d} KiB\n", .{ worker_depth_kib, workers.stack_bytes / 1024 });
        try check(worker_shallow_ok);
        try check(worker_depth_kib > 0 and worker_depth_kib <= workers.stack_bytes / 1024);
        try check(worker_small_stack_rejected);
        try check(worker_guard_disabled);
        try check(sql.stack_guard.depthKib() == main_depth);
        try same(worker_outcome[0..worker_outcome_len], "StackDepthExceeded");
        try rows("SELECT walk(5)", "X");
        // RB-27: one statement at the deepest nesting the Config allows (62
        // nested calls) on the reactor stack: it runs, or (with frames too
        // large for the stack) fails with 54001; it never overflows.
        var deep: workers.Thread = .{};
        try deep.start(deepStatementOnWorker, null);
        try deep.join();
        try check(worker_second_depth_kib > 0 and worker_second_depth_kib <= workers.stack_bytes / 1024);
        try check(sql.stack_guard.depthKib() == main_depth);
        const outcome = worker_outcome[0..worker_outcome_len];
        std.debug.print("RB-27: 62 nested calls on a {d} KiB worker stack: {s}\n", .{ workers.stack_bytes / 1024, outcome });
        try check(std.mem.eql(u8, outcome, "1") or std.mem.eql(u8, outcome, "StackDepthExceeded"));
    }
    try rows("SELECT nest(1)", "0");
}

const mib = 1024 * 1024;

/// A 70-deep JSON value is refused by the JSON depth limit (54001 with the
/// JSON text), not by the stack, and a deep routine runs or is refused by the
/// stack guard: under whatever RLIMIT_STACK the main thread has now.
fn usableStack(least_kib: usize) !void {
    sql.stack_guard.forgetThreadStack();
    const depth = sql.stack_guard.depthKib();
    std.debug.print("RB-01: main thread usable depth {d} KiB\n", .{depth});
    try check(depth >= least_kib and depth <= 64 * 1024);
    try rejects("SELECT '" ++ @as([70]u8, @splat('[')) ++ @as([70]u8, @splat(']')) ++ "'::json", "StatementTooComplex");
    try rows("SELECT walk(3)", "X");
    try deepest("SELECT nest(63)", "0");
}

/// `ulimit -s unlimited` used to give the main thread less room than the
/// default limit does: valid statements failed with 54001.
fn stackLimits() !void {
    const size = sql.stack_guard.mainStackSize;
    try check(size(8 * mib, 0) == 8 * mib and size(16 * mib, 5000) == 16 * mib);
    try check(size(64 * mib, 0) == 64 * mib and size(64 * mib + 1, 0) == 64 * mib);
    try check(size(std.math.maxInt(u64) - 1, 0) == 64 * mib);
    try check(size(null, 0) == 16 * mib and size(null, 3 * mib) == 19 * mib);
    try check(size(null, 60 * mib) == 64 * mib and size(null, std.math.maxInt(usize)) == 64 * mib);
    if (comptime builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    const before = sql.stack_guard.depthKib();
    var original: linux.rlimit = undefined;
    try check(linux.errno(linux.getrlimit(.STACK, &original)) == .SUCCESS);
    if (original.max == linux.RLIM.INFINITY) {
        // The soft limit alone changes, so it can be put back.
        for ([_]linux.rlim_t{ linux.RLIM.INFINITY, 1 << 40, 256 * mib }) |cur| {
            const changed: linux.rlimit = .{ .cur = cur, .max = original.max };
            try check(linux.errno(linux.setrlimit(.STACK, &changed)) == .SUCCESS);
            defer _ = linux.setrlimit(.STACK, &original);
            try usableStack(14 * 1024);
        }
    } else std.debug.print("RB-01: the hard stack limit is finite; the unlimited case is checked by its rule only\n", .{});
    sql.stack_guard.forgetThreadStack();
    const after = sql.stack_guard.depthKib();
    try check(after != 0);
    if (original.cur != linux.RLIM.INFINITY) try check(after == before);
}

var worker_outcome: [64]u8 = undefined;
var worker_outcome_len: usize = 0;
var worker_depth_kib: usize = 0;
var worker_second_depth_kib: usize = 0;
var worker_shallow_ok: bool = false;
var worker_small_stack_rejected: bool = false;
var worker_guard_disabled: bool = false;

var worker_result: DB.Result = .{};

fn deepStatementOnWorker(_: ?*anyopaque) void {
    worker_second_depth_kib = sql.stack_guard.depthKib();
    const name: []const u8 = if (db.execute("SELECT abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(1))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))", &worker_result)) |_| "1" else |err| @errorName(err);
    @memcpy(worker_outcome[0..name.len], name);
    worker_outcome_len = name.len;
}

fn deepOnWorker(_: ?*anyopaque) void {
    worker_depth_kib = sql.stack_guard.depthKib();
    const shallow = query(&db, "SELECT walk(2)") catch return;
    worker_shallow_ok = std.mem.eql(u8, shallow, "X");
    const name: []const u8 = if (db.execute("SELECT nest(63)", &worker_result)) |_| "accepted" else |err| @errorName(err);
    @memcpy(worker_outcome[0..name.len], name);
    worker_outcome_len = name.len;
    const frame = @frameAddress();
    sql.stack_guard.setThreadStack(frame - 64, frame + 64);
    worker_small_stack_rejected = if (sql.stack_guard.check()) |_| false else |err| err == error.StackDepthExceeded;
    sql.stack_guard.setThreadStack(0, 0);
    worker_guard_disabled = sql.stack_guard.depthKib() == 0;
}

// ---- RB-02: committed values replay ------------------------------------------

fn replayableValues() !void {
    reset();
    // daterange_canonical past the last date is 22008 (PostgreSQL).
    try run("CREATE TABLE d (id int PRIMARY KEY, r daterange)");
    try rejects("INSERT INTO d VALUES (1, '[5874897-12-31,5874897-12-31]')", "DatetimeFieldOverflow");
    try rejects("INSERT INTO d VALUES (1, '(5874897-12-31,)')", "DatetimeFieldOverflow");
    try rejects("INSERT INTO d VALUES (1, '(5874897-12-30,5874897-12-31]')", "DatetimeFieldOverflow");
    try rows("SELECT '[5874897-12-30,5874897-12-31)'::daterange, '(5874897-12-30,5874897-12-31)'::daterange", "[5874897-12-30,5874897-12-31)|empty");
    try run("INSERT INTO d VALUES (2, '[5874897-12-30,5874897-12-31)'), (3, '[2020-01-01,infinity]'), (4, '[infinity,infinity]'), (5, '(-infinity,2020-01-01]')");
    // timestamp(0) may round to the end of the range: PostgreSQL stores it.
    try rows("SELECT '294276-12-31 23:59:59.6'::timestamp(0)", "294277-01-01 00:00:00");
    try run("CREATE TABLE ts (id int PRIMARY KEY, a timestamp(0), b timestamptz(0))");
    try run("INSERT INTO ts VALUES (1, '294276-12-31 23:59:59.6', '294276-12-31 23:59:59.6+00')");
    try rows("SELECT a FROM ts", "294277-01-01 00:00:00");
    // AT TIME ZONE: a result outside the timestamp range is 22008.
    try rejects("SELECT '294276-12-31 23:00+00'::timestamptz AT TIME ZONE INTERVAL '14 hours'", "DatetimeFieldOverflow");
    try rows("SELECT '294276-12-31 23:00+00'::timestamptz AT TIME ZONE INTERVAL '-14 hours'", "294276-12-31 09:00:00");
    db.session.resolver = .{ .lookup = &fixedZone };
    replica.session.resolver = .{ .lookup = &fixedZone };
    try rejects("SELECT '294276-12-31 23:00+00'::timestamptz AT TIME ZONE '-14'", "DatetimeFieldOverflow");
    try rejects("SELECT '294276-12-31 23:00'::timestamp AT TIME ZONE '+14'", "DatetimeFieldOverflow");
    try rejects("SELECT '4714-11-24 00:30:00+00 BC'::timestamptz AT TIME ZONE '+14'", "DatetimeFieldOverflow");
    try rows("SELECT timestamptz '2020-01-01 00:00+00' AT TIME ZONE INTERVAL '-14 hours'", "2019-12-31 10:00:00");
    // timetz_izone / timetz_zone keep displacements past 15:59:59.
    try rows("SELECT '12:00+00'::timetz AT TIME ZONE INTERVAL '16 hours', '12:00+00'::timetz AT TIME ZONE INTERVAL '-16 hours'", "04:00:00+16|20:00:00-16");
    try rows("SELECT '12:00+00'::timetz AT TIME ZONE INTERVAL '100 hours', '12:00+00'::timetz AT TIME ZONE INTERVAL '1000 hours'", "16:00:00+100|04:00:00+1000");
    try rows("SELECT '12:00+00'::timetz AT TIME ZONE '-16'", "04:00:00+16");
    try rejects("SELECT '12:00+16'::timetz", "InvalidTimeZoneDisplacement");
    try run("CREATE TABLE tz (id int PRIMARY KEY, a timetz)");
    try run("INSERT INTO tz VALUES (1, '12:00+00'::timetz AT TIME ZONE INTERVAL '16 hours'), (2, '12:00+00'::timetz AT TIME ZONE INTERVAL '1000 hours')");
    // circle(point, radius) keeps a negative radius (circle_in rejects it).
    try rows("SELECT circle(point(0,0),-1)", "<(0,0),-1>");
    try rejects("SELECT circle '<(0,0),-1>'", "InvalidTextRepresentation");
    try run("CREATE TABLE c (id int PRIMARY KEY, a circle)");
    try run("INSERT INTO c VALUES (1, circle(point(0,0),-1))");
    try rows("SELECT a, area(a) FROM c", "<(0,0),-1>|3.141592653589793");
    try sameState(&.{
        "SELECT id, r, upper_inc(r), lower_inc(r) FROM d ORDER BY id",
        "SELECT id, a, b FROM ts ORDER BY id",
        "SELECT id, a FROM tz ORDER BY id",
        "SELECT id, a FROM c ORDER BY id",
    });
}

fn fixedZone(_: ?*anyopaque, name: []const u8, zone: *sql.Zone) sql.Error!void {
    const rule = sql.tzif.parsePosix(name) catch return error.InvalidParameterValue;
    zone.* = if (rule.has_dst) .{ .kind = .posix, .posix = rule } else .{ .kind = .fixed, .offset = rule.std_offset };
}

// ---- RB-03: one evaluation per target ----------------------------------------

fn singleEvaluation() !void {
    reset();
    try run("CREATE TABLE two (a int PRIMARY KEY)");
    try run("INSERT INTO two VALUES (1), (2)");
    try expect("SELECT a, set_config('x.cnt', (coalesce(nullif(current_setting('x.cnt', true), ''), '0')::int + 1)::text, false) FROM two", "1|1;2|2");
    try expect("SELECT current_setting('x.cnt')", "2");
    try expect("SELECT a, lo_create(500000 + a) FROM two", "1|500001;2|500002");
    try expect("SELECT count(*) FROM pg_largeobject_metadata WHERE oid IN (500001, 500002)", "2");
    try expect("SELECT lo_unlink(500001), lo_unlink(500002)", "1|1");
    try expect("SELECT a, pg_advisory_lock(a) FROM two", "1|;2|");
    try expect("SELECT pg_advisory_unlock(1), pg_advisory_unlock(1), pg_advisory_unlock(2), pg_advisory_unlock(2)", "t|f|t|f");
    // An error in a later row fails the statement (no publish-time UB) and
    // leaves the caller's result untouched.
    try rejects("SELECT a, 1 / (a - 2) FROM two", "DivisionByZero");
    try expect("SELECT 4242", "4242");
    if (db.execute("SELECT a, 1 / (a - 2) FROM two", &result_storage)) |_| try check(false) else |err| try check(err == error.DivisionByZero);
    try check(result_storage.row_count == 1 and result_storage.column_count == 1 and result_storage.row(0)[0].integer == 4242);
}

// ---- RB-04: sequence CACHE ---------------------------------------------------

fn sequences() !void {
    reset();
    try run("CREATE SEQUENCE q1 CACHE 10");
    try rows("SELECT nextval('q1'), nextval('q1')", "1|2");
    try rows("SELECT last_value, log_cnt, is_called FROM q1", "10|32|t");
    try run("CREATE SEQUENCE q2 MAXVALUE 5");
    try rows("SELECT nextval('q2')", "1");
    try rows("SELECT last_value, log_cnt, is_called FROM q2", "1|4|t");
    try rows("SELECT nextval('q2'), nextval('q2'), nextval('q2'), nextval('q2')", "2|3|4|5");
    try rows("SELECT last_value, log_cnt, is_called FROM q2", "5|0|t");
    try rejects("SELECT nextval('q2')", "SequenceLimit");
    try same(field(error.SequenceLimit, .message), "nextval: reached maximum value of sequence \"q2\" (5)");
    try run("CREATE SEQUENCE q3 MAXVALUE 3 CYCLE CACHE 2");
    try rows("SELECT nextval('q3'), nextval('q3'), nextval('q3'), nextval('q3'), nextval('q3')", "1|2|3|1|2");
    try rows("SELECT last_value, log_cnt, is_called FROM q3", "2|1|t");
    try run("CREATE SEQUENCE q4 INCREMENT -2 MINVALUE -7 MAXVALUE 0 CACHE 3 CYCLE");
    try rows("SELECT nextval('q4'), nextval('q4'), nextval('q4'), nextval('q4'), nextval('q4'), nextval('q4')", "0|-2|-4|-6|0|-2");
    try rows("SELECT last_value, log_cnt, is_called FROM q4", "-4|1|t");
    try run("CREATE SEQUENCE q5 INCREMENT 1000000000000000000 CACHE 5");
    try rows("SELECT nextval('q5'), nextval('q5')", "1|1000000000000000001");
    try rows("SELECT last_value, log_cnt, is_called FROM q5", "4000000000000000001|5|t");
    try rows("SELECT nextval('q5'), nextval('q5'), nextval('q5'), nextval('q5'), nextval('q5'), nextval('q5'), nextval('q5'), nextval('q5')",
        "2000000000000000001|3000000000000000001|4000000000000000001|5000000000000000001|6000000000000000001|7000000000000000001|8000000000000000001|9000000000000000001");
    try rejects("SELECT nextval('q5')", "SequenceLimit");
    try same(field(error.SequenceLimit, .message), "nextval: reached maximum value of sequence \"q5\" (9223372036854775807)");
    try run("CREATE SEQUENCE q6 MINVALUE -9223372036854775808 MAXVALUE 9223372036854775807 INCREMENT 9223372036854775807 START -9223372036854775808 CYCLE");
    try rows("SELECT nextval('q6'), nextval('q6'), nextval('q6'), nextval('q6')", "-9223372036854775808|-1|9223372036854775806|-9223372036854775808");
    try rows("SELECT last_value, log_cnt, is_called FROM q6", "-9223372036854775808|2|t");
    try run("CREATE SEQUENCE q7 AS smallint MAXVALUE 4 CYCLE CACHE 3");
    try rows("SELECT setval('q7', 4)", "4");
    try rows("SELECT nextval('q7'), nextval('q7')", "1|2");
    try rows("SELECT last_value, log_cnt, is_called FROM q7", "3|1|t");
    try run("CREATE SEQUENCE q9 INCREMENT -1 MAXVALUE 3 MINVALUE 1 START 1");
    try rows("SELECT nextval('q9')", "1");
    try rejects("SELECT nextval('q9')", "SequenceLimit");
    try same(field(error.SequenceLimit, .message), "nextval: reached minimum value of sequence \"q9\" (1)");
    // A huge CACHE answers at once: values up to the bound are cached.
    try run("CREATE SEQUENCE big CACHE 9223372036854775807");
    try rows("SELECT nextval('big'), nextval('big'), nextval('big')", "1|2|3");
    try rows("SELECT last_value, is_called FROM big", "9223372036854775807|t");
    try run("CREATE SEQUENCE big_down INCREMENT -1 CACHE 9223372036854775807");
    try rows("SELECT nextval('big_down'), nextval('big_down')", "-1|-2");
    try run("CREATE SEQUENCE big_cycle MAXVALUE 3 CYCLE CACHE 9223372036854775000");
    try rows("SELECT nextval('big_cycle'), nextval('big_cycle'), nextval('big_cycle'), nextval('big_cycle')", "1|2|3|1");
    try rejects("CREATE SEQUENCE bad CACHE 0", "InvalidParameterValue");
    // Replay restores the logged values (PostgreSQL's log-ahead, as after
    // a crash): q1 logged 10 + 32 values ahead, big up to its bound.
    try same(try query(&replica, "SELECT last_value, is_called FROM q1"), "42|t");
    try same(try query(&replica, "SELECT last_value, is_called FROM big"), "9223372036854775807|t");
    try same(try query(&replica, "SELECT nextval('big_cycle')"), "1");
}

// ---- RB-05, RB-06, RB-08, RB-09, RB-31 ---------------------------------------

fn wrongResults() !void {
    reset();
    // RB-05: Y,YYY in int32 arithmetic (22008 beyond).
    try rejects("SELECT to_date('18446744073709553,640', 'Y,YYY')", "DatetimeFieldOverflow");
    try rejects("SELECT to_date('3000000,000', 'Y,YYY')", "DatetimeFieldOverflow");
    try rejects("SELECT to_date('5874897,000', 'Y,YYY')", "DatetimeFieldOverflow");
    try rejects("SELECT to_date('2147483,647', 'Y,YYY')", "DatetimeFieldOverflow");
    try rejects("SELECT to_timestamp('18446744073709553,640', 'Y,YYY')", "DatetimeFieldOverflow");
    try rows("SELECT to_date('2,024', 'Y,YYY')", "2024-01-01");
    // RB-06: daterange keeps infinite bounds as written.
    try rows("SELECT '[2020-01-01,infinity]'::daterange, '[2020-01-01,infinity]'::daterange @> 'infinity'::date", "[2020-01-01,infinity]|t");
    try rows("SELECT '[infinity,infinity]'::daterange, isempty('[infinity,infinity]'::daterange)", "[infinity,infinity]|f");
    try rows("SELECT daterange('2020-01-01', 'infinity', '[]') = daterange('2020-01-01', 'infinity', '[)')", "f");
    try rows("SELECT '(-infinity,2020-01-01]'::daterange, '[-infinity,2020-01-01]'::daterange", "(-infinity,2020-01-02)|[-infinity,2020-01-02)");
    try rows("SELECT '(-infinity,infinity)'::daterange, isempty('(-infinity,infinity)'::daterange)", "(-infinity,infinity)|f");
    try rows("SELECT '(infinity,infinity]'::daterange, '[4714-11-24 BC,4714-11-24 BC)'::daterange", "empty|empty");
    try rows("SELECT upper_inc('[2020-01-01,infinity]'::daterange), lower_inc('[infinity,infinity]'::daterange)", "t|t");
    // RB-08: grouped reg* values print as names.
    try run("CREATE TABLE t (a int, b text)");
    try rows("SELECT atttypid::regtype, count(*) FROM pg_attribute WHERE attrelid = 't'::regclass AND attnum > 0 GROUP BY 1 ORDER BY 1", "integer|1;text|1");
    try rows("SELECT relnamespace::regnamespace, count(*) FROM pg_class WHERE oid = 't'::regclass GROUP BY 1", "public|1");
    // RB-09: a view over (VALUES ...) deparses its rows.
    try run("CREATE VIEW v4 AS SELECT * FROM (VALUES (1, 'a'), (2, 'b')) vv(c1, c2)");
    try rows("SELECT pg_get_viewdef('v4')", " SELECT c1,\n    c2\n   FROM ( VALUES (1,'a'::text), (2,'b'::text)) vv(c1, c2);");
    try rows("SELECT * FROM v4 ORDER BY 1", "1|a;2|b");
    try run("CREATE VIEW v5 AS SELECT c1 + 1 AS x FROM (VALUES (1), (2)) vv(c1) WHERE c1 > 0");
    try rows("SELECT pg_get_viewdef('v5')", " SELECT (c1 + 1) AS x\n   FROM ( VALUES (1), (2)) vv(c1)\n  WHERE (c1 > 0);");
    // RB-31: more than 15 direct arguments of a hypothetical-set aggregate.
    try run("CREATE TABLE h (c1 int, c2 int, c3 int, c4 int, c5 int, c6 int, c7 int, c8 int, c9 int, c10 int, c11 int, c12 int, c13 int, c14 int, c15 int, c16 int, c17 int)");
    try run("INSERT INTO h VALUES (1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17), (2,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17)");
    try rows("SELECT rank(2,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17) WITHIN GROUP (ORDER BY c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11,c12,c13,c14,c15,c16,c17) FROM h", "2");
    try rows("SELECT rank(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,0) WITHIN GROUP (ORDER BY c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11,c12,c13,c14,c15,c16,c17 DESC) FROM h", "2");
}

// ---- LIM-01, LIM-40 ------------------------------------------------------------

fn limits() !void {
    reset();
    // LIM-01: a statement that fills the node pool and fails leaves no
    // full pool behind for routine statements.
    try run("CREATE TABLE big (a int, b int, c int)");
    var statement: [16384]u8 = undefined;
    var at: usize = 0;
    const head = "INSERT INTO big VALUES ";
    @memcpy(statement[0..head.len], head);
    at = head.len;
    for (0..600) |row| {
        const piece = std.fmt.bufPrint(statement[at..], "{s}({d},{d},{d})", .{ if (row == 0) "" else ",", row, row, row }) catch unreachable;
        at += piece.len;
    }
    try rejects(statement[0..at], "StatementTooComplex");
    try rows("DO $$ BEGIN RAISE NOTICE 'still parses'; END $$", "");
    try run("CREATE FUNCTION one() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN 1; END $$");
    try rejects(statement[0..at], "StatementTooComplex");
    try rows("SELECT one()", "1");
    // LIM-40: a search path naming more schemas than search_path_schemas
    // still reaches every schema (PostgreSQL resolves the 10th).
    for (1..11) |index| {
        var name: [64]u8 = undefined;
        try run(try std.fmt.bufPrint(&name, "CREATE SCHEMA s{d}", .{index}));
    }
    try run("CREATE TABLE s10.deep (x int)");
    try run("INSERT INTO s10.deep VALUES (42)");
    try run("SET search_path = s1, s2, s3, s4, s5, s6, s7, s8, s9, s10");
    try expect("SELECT x FROM deep", "42");
    try run("RESET search_path");
    // LIM-41: an XPath union's node set is merge-sorted into document order.
    try expect("SELECT xpath('//c | //b | //a', '<r><a i=\"1\"/><b i=\"2\"/><c i=\"3\"/><a i=\"4\"/><b i=\"5\"/><c i=\"6\"/></r>')",
        "{\"<a i=\\\"1\\\"/>\",\"<b i=\\\"2\\\"/>\",\"<c i=\\\"3\\\"/>\",\"<a i=\\\"4\\\"/>\",\"<b i=\\\"5\\\"/>\",\"<c i=\\\"6\\\"/>\"}");
}

// ---- RB-20, RB-25, RB-33, RB-34, RB-35 -----------------------------------------

var ticks: i64 = 631152000000000;
fn tick() ?i64 {
    ticks += 1000;
    return ticks;
}

fn errorShapes() !void {
    reset();
    try run("CREATE TABLE two (a int PRIMARY KEY)");
    try run("INSERT INTO two VALUES (1), (2), (3)");
    // RB-33: LIMIT / OFFSET take an assignment cast to bigint.
    try expect("SELECT a FROM two ORDER BY a LIMIT 1.5", "1;2");
    try expect("SELECT a FROM two ORDER BY a LIMIT 1.5::float8", "1;2");
    try expect("SELECT a FROM two ORDER BY a OFFSET 1.5", "3");
    // pg_get_expr's first argument is pg_node_tree, which takes no input.
    try rejects("SELECT pg_get_expr('x', 9999999999)", "UnsupportedStatement");
    try same(field(error.UnsupportedStatement, .message), "cannot accept a value of type pg_node_tree");
    try rejects("SELECT pg_get_expr('x', 0)", "UnsupportedStatement");
    try rejects("SELECT a FROM two LIMIT 'x'::text", "TypeMismatch");
    // Engine errors no site described carry PostgreSQL-style text.
    try rejects("SELECT a FROM two ORDER BY a LIMIT 1 OFFSET -1", "InvalidRowCountInResultOffset");
    // RB-35: checkNameSpaceConflicts.
    try rejects("SELECT * FROM two, two", "DuplicateAlias");
    try same(field(error.DuplicateAlias, .message), "table name \"two\" specified more than once");
    try rejects("SELECT * FROM two JOIN two ON true", "DuplicateAlias");
    try expect("SELECT count(*) FROM two t, two", "9");
    try expect("SELECT count(*) FROM two x, two y", "9");
    // RB-35: a constant ORDER BY / GROUP BY / DISTINCT ON item must be an
    // integer position.
    try rejects("SELECT a FROM two ORDER BY 99999999999999999999", "Syntax");
    try same(field(error.Syntax, .message), "non-integer constant in ORDER BY");
    try rejects("SELECT a FROM two ORDER BY 1.5", "Syntax");
    try rejects("SELECT 1 ORDER BY NULL", "Syntax");
    try rejects("SELECT 1 ORDER BY true", "Syntax");
    try rejects("SELECT 1 ORDER BY 'x'", "Syntax");
    try rejects("SELECT DISTINCT ON (1.5) a FROM two", "Syntax");
    try same(field(error.Syntax, .message), "non-integer constant in DISTINCT ON");
    try rejects("SELECT 1 GROUP BY 1.5", "Syntax");
    try same(field(error.Syntax, .message), "non-integer constant in GROUP BY");
    try expect("SELECT 1 ORDER BY 1.5::numeric", "1");
    try expect("SELECT a FROM two ORDER BY 1 DESC", "3;2;1");
    // RB-35: an unterminated DO body is scan.l's 42601.
    try rejects("DO $$ BEGIN", "Syntax");
    try same(field(error.Syntax, .message), "unterminated dollar-quoted string at or near \"$$ BEGIN\"");
    // RB-35: a typmod beyond the type's range is the type's 22023.
    try rejects("SELECT 1::numeric(100001)", "InvalidParameterValue");
    try rejects("SELECT 1::numeric(1001)", "InvalidParameterValue");
    try rejects("SELECT 1::numeric(5,-1001)", "InvalidParameterValue");
    try rejects("SELECT 1::numeric(99999999999)", "Syntax");
    // RB-25: a negative scale prints signed (information_schema keeps
    // PostgreSQL's unsigned field, 2046).
    try run("CREATE TABLE ns (a numeric(5,-2))");
    try expect("SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'ns'::regclass AND attnum = 1", "numeric(5,-2)");
    try expect("SELECT numeric_scale, numeric_precision FROM information_schema.columns WHERE table_name = 'ns'", "2046|5");
    try run("CREATE VIEW nv AS SELECT a::numeric(7,-3) AS b FROM ns");
    try expect("SELECT pg_get_viewdef('nv')", " SELECT (a)::numeric(7,-3) AS b\n   FROM ns;");
    // RB-34: advisory locks return void; clock_timestamp() advances per call.
    try expect("SELECT pg_typeof(pg_advisory_lock(7)), pg_advisory_unlock(7)", "void|t");
    db.session.clock = &tick;
    try expect("SELECT count(DISTINCT c) FROM (SELECT clock_timestamp() c FROM two) s", "3");
    try expect("SELECT clock_timestamp() < clock_timestamp()", "t");
    db.session.clock = null;
}

/// RB-32: value-input gaps (array bounds, to_char backslashes, binary
/// numeric capacity).
fn valueInputs() !void {
    reset();
    try rejects("SELECT '[2147483646:2147483647]={1,2}'::int[]", "ProgramLimitExceeded");
    try rejects("SELECT '[2147483647:2147483647]={1}'::int[]", "ProgramLimitExceeded");
    try rows("SELECT '[2147483645:2147483646]={1,2}'::int[]", "[2147483645:2147483646]={1,2}");
    // parse_format: outside quotes only a backslash before a double quote
    // escapes (PostgreSQL: a doubled backslash prints doubled).
    try rows("SELECT to_char(timestamp '2020-01-02', 'YYYY\\\\MM'), to_char(timestamp '2020-01-02', 'YYYY\\MM')", "2020\\\\01|2020\\01");
    try rows("SELECT to_char(timestamp '2020-01-02', 'YYYY\\\"MM'), to_char(timestamp '2020-01-02', '\"a\\\\b\"YYYY')", "2020\"01|a\\b2020");
    // numeric_recv: a value past the inline coefficient is rendered as
    // its decimal text (numeric input keeps it out of line); digits hidden
    // by dscale are truncated; a bad sign or digit is 22P03 (not 08P01).
    var out: [256]u8 = undefined;
    var big: [8 + 41 * 2]u8 = @splat(0);
    big[1] = 41;
    var big_len = try Wire.literal(&big, 1700, 1, &out);
    try same(out[0..big_len], "'0'::numeric");
    // 41 groups 1234, weight 20, negative, dscale 6: 21 integer groups,
    // then 1234|1234 truncated to 6 digits.
    for (0..41) |index| {
        big[8 + index * 2] = 0x04;
        big[9 + index * 2] = 0xd2;
    }
    big[3] = 20;
    big[4] = 0x40;
    big[7] = 6;
    big_len = try Wire.literal(&big, 1700, 1, &out);
    try same(out[0..big_len], "'-" ++ "1234" ** 21 ++ ".123412'::numeric");
    const received = try Wire.receiveText(&big, .numeric, &out);
    try same(received, "-" ++ "1234" ** 21 ++ ".123412");
    big[8] = 0x27;
    big[9] = 0x10;
    try check(Wire.literal(&big, 1700, 1, &out) == error.InvalidBinaryRepresentation);
    big[8] = 0x04;
    big[9] = 0xd2;
    big[6] = 0x40;
    try check(Wire.literal(&big, 1700, 1, &out) == error.InvalidBinaryRepresentation);
    var sign = [_]u8{ 0, 1, 0, 0, 0x12, 0x34, 0, 0, 0, 1 };
    try check(Wire.literal(&sign, 1700, 1, &out) == error.InvalidBinaryRepresentation);
    var digit = [_]u8{ 0, 1, 0, 0, 0, 0, 0, 0, 0x27, 0x10 };
    try check(Wire.literal(&digit, 1700, 1, &out) == error.InvalidBinaryRepresentation);
    var good = [_]u8{ 0, 1, 0, 0, 0, 0, 0, 0, 0x27, 0x0f };
    const len = try Wire.literal(&good, 1700, 1, &out);
    try same(out[0..len], "'9999'::numeric");
}

/// RB-32: PostgreSQL 17 infinite intervals, as PostgreSQL 18.7.
fn infiniteIntervals() !void {
    reset();
    try rows("SELECT 'infinity'::interval, '-infinity'::interval, '+infinity'::interval, ' Infinity '::interval", "infinity|-infinity|infinity|infinity");
    try rejects("SELECT 'infinity 1 day'::interval", "InvalidDatetimeFormat");
    try rows("SELECT '2147483647 months 2147483647 days 2562047788:00:54.775807'::interval", "infinity");
    try rows("SELECT -('infinity'::interval), -('-infinity'::interval)", "-infinity|infinity");
    try rows("SELECT 'infinity'::interval + '1 day', '1 day' + '-infinity'::interval, 'infinity'::interval - '-infinity'::interval", "infinity|-infinity|infinity");
    try rejects("SELECT 'infinity'::interval + '-infinity'::interval", "DatetimeFieldOverflow");
    try rejects("SELECT 'infinity'::interval - 'infinity'::interval", "DatetimeFieldOverflow");
    try rows("SELECT timestamp '2020-01-01' + 'infinity'::interval, timestamp '2020-01-01' - 'infinity'::interval, 'infinity'::timestamp + 'infinity'::interval", "infinity|-infinity|infinity");
    try rejects("SELECT 'infinity'::timestamp - 'infinity'::interval", "DatetimeFieldOverflow");
    try rows("SELECT 'infinity'::timestamp - timestamp '2020-01-01', timestamp '2020-01-01' - 'infinity'::timestamp, '-infinity'::timestamp - timestamp '2020-01-01'", "infinity|-infinity|-infinity");
    try rejects("SELECT 'infinity'::timestamp - 'infinity'::timestamp", "DatetimeFieldOverflow");
    try rows("SELECT timestamptz '2020-01-01 00:00+00' + 'infinity'::interval, date '2020-01-01' + 'infinity'::interval, date '2020-01-01' - 'infinity'::interval", "infinity|infinity|-infinity");
    try rejects("SELECT time '10:00' + 'infinity'::interval", "DatetimeFieldOverflow");
    try same(field(error.DatetimeFieldOverflow, .message), "cannot add infinite interval to time");
    try rejects("SELECT timetz '10:00+00' - 'infinity'::interval", "DatetimeFieldOverflow");
    try same(field(error.DatetimeFieldOverflow, .message), "cannot subtract infinite interval from time");
    try rows("SELECT 'infinity'::interval * 2, 'infinity'::interval * -0.5, 'infinity'::interval / 3, '-infinity'::interval / -3, '1 day'::interval / 'infinity'::float8", "infinity|-infinity|infinity|infinity|00:00:00");
    try rejects("SELECT 'infinity'::interval * 0", "DatetimeFieldOverflow");
    try rows("SELECT '1 day'::interval * 'infinity'::float8, '-1 day'::interval * 'infinity'::float8", "infinity|-infinity");
    try rejects("SELECT '0'::interval * 'infinity'::float8", "DatetimeFieldOverflow");
    try rejects("SELECT 'infinity'::interval / 'infinity'::float8", "DatetimeFieldOverflow");
    try rows("SELECT 'infinity'::interval > '1000000 years'::interval, '-infinity'::interval < '-1000000 years', 'infinity'::interval = 'infinity'::interval", "t|t|t");
    try rows("SELECT isfinite('infinity'::interval), isfinite('1 day'::interval)", "f|t");
    try rows("SELECT justify_hours('infinity'::interval), justify_days('-infinity'::interval), justify_interval('infinity'::interval)", "infinity|-infinity|infinity");
    try rows("SELECT extract(epoch from 'infinity'::interval), extract(hour from '-infinity'::interval), extract(year from 'infinity'::interval), extract(minute from 'infinity'::interval)", "Infinity|-Infinity|Infinity|NULL");
    try rows("SELECT date_part('day', 'infinity'::interval), date_part('second', 'infinity'::interval)", "Infinity|NULL");
    try rows("SELECT date_trunc('hour', 'infinity'::interval), date_trunc('year', '-infinity'::interval)", "infinity|-infinity");
    try rows("SELECT sum(x), avg(x), max(x), min(x) FROM (VALUES ('1 day'::interval), ('infinity')) v(x)", "infinity|infinity|infinity|1 day");
    try rejects("SELECT sum(x) FROM (VALUES ('-infinity'::interval), ('infinity')) v(x)", "DatetimeFieldOverflow");
    try rejects("SELECT avg(x) FROM (VALUES ('-infinity'::interval), ('infinity')) v(x)", "DatetimeFieldOverflow");
    try rows("SELECT age('infinity'::timestamp, timestamp '2020-01-01')", "infinity");
    try rejects("SELECT 'infinity'::interval::time", "DatetimeFieldOverflow");
    try rows("SELECT interval 'infinity' hour to minute, 'infinity'::interval(2)", "infinity|infinity");
    // Stored and replayed as the sentinel fields.
    try run("CREATE TABLE iv (id int PRIMARY KEY, a interval)");
    try run("INSERT INTO iv VALUES (1, 'infinity'), (2, '-infinity'), (3, '1 day')");
    try sameState(&.{"SELECT id, a, isfinite(a) FROM iv ORDER BY a"});
    try rows("SELECT id FROM iv ORDER BY a", "2;3;1");
}

/// RB-26: checkWellFormedRecursion (42P19), as PostgreSQL 18.7.
fn recursion() !void {
    reset();
    const cases = [_]struct { sql: []const u8, message: []const u8 }{
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM t WHERE n < (SELECT max(n) FROM t)) SELECT * FROM t", .message = "recursive reference to query \"t\" must not appear within a subquery" },
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM t WHERE EXISTS (SELECT 1 FROM t WHERE false)) SELECT * FROM t", .message = "recursive reference to query \"t\" must not appear within a subquery" },
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT count(*)::int FROM t WHERE n < 3) SELECT * FROM t", .message = "aggregate functions are not allowed in a recursive query's recursive term" },
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT a.n+1 FROM t a, t b WHERE a.n < 3) SELECT * FROM t", .message = "recursive reference to query \"t\" must not appear more than once" },
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT t.n+1 FROM (SELECT 1 x) s LEFT JOIN t ON true WHERE t.n < 3) SELECT * FROM t", .message = "recursive reference to query \"t\" must not appear within an outer join" },
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT n FROM t UNION ALL SELECT 1) SELECT * FROM t", .message = "recursive reference to query \"t\" must not appear within its non-recursive term" },
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT 1 INTERSECT SELECT n+1 FROM t) SELECT * FROM t", .message = "recursive query \"t\" does not have the form non-recursive-term UNION [ALL] recursive-term" },
    };
    for (cases) |case| {
        try rejects(case.sql, "InvalidRecursion");
        try same(field(error.InvalidRecursion, .message), case.message);
    }
    try expect("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT t.n+1 FROM t LEFT JOIN (SELECT 1 x) s ON true WHERE t.n < 3) SELECT * FROM t", "1;2;3");
    try expect("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM t WHERE n < 3) SELECT * FROM t", "1;2;3");
    try expect("WITH t(n) AS (SELECT 1) SELECT * FROM t, t u", "1|1");
}

/// RB-10: client-reachable undefined behaviour the code audit found.
fn undefinedBehaviour() !void {
    reset();
    // A LIMIT / OFFSET count past bigint is 22003, as PostgreSQL's; the
    // largest one deparses.
    try rejects("SELECT 1 LIMIT 9223372036854775808", "IntegerOverflow");
    try rejects("SELECT 1 OFFSET 9223372036854775808", "IntegerOverflow");
    try rejects("SELECT 1 LIMIT 18446744073709551615", "IntegerOverflow");
    try run("CREATE VIEW lim AS SELECT 1 AS one LIMIT 9223372036854775807 OFFSET 9223372036854775807");
    try rows("SELECT pg_get_viewdef('lim')", " SELECT 1 AS one\n OFFSET '9223372036854775807'::bigint\n LIMIT '9223372036854775807'::bigint;");
    // to_timestamp past the timestamp range: 22008 before the multiply.
    try rejects("SELECT to_timestamp('300000-01-01', 'YYYY-MM-DD')", "DatetimeFieldOverflow");
    try rejects("SELECT to_timestamp('5874897-12-31', 'YYYY-MM-DD')", "DatetimeFieldOverflow");
    // format_type(oid, integer): a bigint typmod is 42883.
    try rejects("SELECT format_type(1186, 2147483648)", "UndefinedFunction");
    try rows("SELECT format_type(1186, -1), format_type(1700, 2147483647)", "interval|numeric(32767,-5)");
    // has_type_privilege on OID 0 (no u32 underflow).
    try rows("SELECT has_type_privilege(0, 'USAGE') IS NULL", "t");
}

/// RB-20: every system view's rows match its width (an emitter that
/// disagrees now fails with InternalError instead of overwriting the next
/// row), checked after creating one object of each kind.
fn catalogWidths() !void {
    reset();
    const setup = [_][]const u8{
        "CREATE SCHEMA app",
        "CREATE TABLE app.p (id int PRIMARY KEY, n text NOT NULL DEFAULT 'x' CHECK (n <> ''), v numeric(7,2) UNIQUE)",
        "CREATE TABLE app.c (id int PRIMARY KEY, p int REFERENCES app.p (id))",
        "CREATE INDEX c_p ON app.c (p)",
        "CREATE VIEW app.pv AS SELECT id, n FROM app.p",
        "CREATE SEQUENCE app.s",
        "CREATE FUNCTION app.f(x int) RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN x; END $$",
        "CREATE FUNCTION app.tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$",
        "CREATE TRIGGER t_p BEFORE INSERT ON app.p FOR EACH ROW EXECUTE FUNCTION app.tf()",
        "CREATE RULE r_c AS ON DELETE TO app.c DO NOTHING",
        "CREATE ROLE reader",
        "GRANT SELECT ON app.p TO reader",
        "ALTER TABLE app.p ENABLE ROW LEVEL SECURITY",
        "CREATE POLICY pol ON app.p FOR SELECT USING (id > 0)",
        "COMMENT ON TABLE app.p IS 'parents'",
        "CREATE DOMAIN app.pos AS int CHECK (VALUE > 0)",
        "CREATE TYPE app.mood AS ENUM ('sad', 'ok')",
        "CREATE TYPE app.pair AS (a int, b text)",
        "CREATE COLLATION app.cc (locale = 'C')",
        "CREATE MATERIALIZED VIEW app.mv AS SELECT id FROM app.p",
        "SELECT lo_create(4242)",
        "BEGIN", "DECLARE cur CURSOR WITH HOLD FOR SELECT 1", "COMMIT",
    };
    for (setup) |statement| db.execute(statement, &result_storage) catch {};
    const names = @typeInfo(sql.CatalogView).@"enum".field_names;
    var checked: usize = 0;
    inline for (names) |view_name| {
        var text: [160]u8 = undefined;
        var outcome: ?anyerror = null;
        for ([_][]const u8{ "pg_catalog", "information_schema" }) |schema| {
            const statement = try std.fmt.bufPrint(&text, "SELECT count(*) FROM {s}.{s}", .{ schema, view_name });
            if (db.execute(statement, &result_storage)) |_| {
                outcome = null;
                checked += 1;
                break;
            } else |err| outcome = err;
        }
        if (outcome) |err| {
            std.debug.print("view {s}: {s}\n", .{ view_name, @errorName(err) });
            if (err == error.InternalError) std.debug.print("view {s}: row width mismatch\n", .{view_name});
            try check(err != error.InternalError);
        }
    }
    std.debug.print("catalog views checked: {d}\n", .{checked});
    try check(checked > 130);
}

pub fn main() !void {
    try stackDepth();
    try stackLimits();
    try replayableValues();
    try singleEvaluation();
    try sequences();
    try wrongResults();
    try limits();
    try errorShapes();
    try undefinedBehaviour();
    try recursion();
    try valueInputs();
    try infiniteIntervals();
    try catalogWidths();
    std.debug.print("contract-sql-safety: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
