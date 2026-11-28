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
const sql = @import("sql");
const workers = @import("worker_thread");

const DB = sql.Database(.{ .tables = 24, .columns = 20, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 256, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 16, .schemas = 12, .expr_nodes = 1024, .catalog_objects = 64, .relations = 8,
    .subqueries = 16, .work_rows = 128, .result_rows = 64, .table_indexes = 8, .routines = 16, .routine_depth = 64, .routine_bytes = 2048,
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
            const cell = &result.rows[row].cells[column];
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
    db = .{};
    replica = .{};
}

// ---- RB-01: stack depth ------------------------------------------------------

/// Six nested built-in calls per level around the recursive call (the
/// audit's repro: walk(12) overflowed a 4 MiB reactor).
const walk_function = "CREATE FUNCTION walk(n int) RETURNS text LANGUAGE plpgsql AS $$ BEGIN IF n <= 0 THEN RETURN 'x'; END IF; " ++
    "RETURN upper(coalesce(nullif(btrim(lower(substr(walk(n-1),1))),''),'x')); END $$";

fn stackDepth() !void {
    reset();
    try run(walk_function);
    try rows("SELECT walk(3)", "X");
    // The main thread: the Config allows 64 routine levels, which the
    // stack cannot hold; the guard fails the statement first.
    try rejects("SELECT walk(63)", "StackDepthExceeded");
    try same(field(error.StackDepthExceeded, .message), "stack depth limit exceeded");
    const hint = field(error.StackDepthExceeded, .hint);
    try check(std.mem.startsWith(u8, hint, "Increase the configuration parameter \"max_stack_depth\" (currently "));
    try check(std.mem.endsWith(u8, hint, "kB), after ensuring the platform's stack depth limit is adequate."));
    // The session and the database carry on.
    try rows("SELECT walk(2), 1 + 1", "X|2");
    try check(sql.stack_guard.depthKib() != 0);
    // A worker thread with RAMSQL's reactor stack (4 MiB in release).
    if (workers.available) {
        var thread: workers.Thread = .{};
        try thread.start(deepOnWorker, null);
        try thread.join();
        try same(worker_outcome[0..worker_outcome_len], "StackDepthExceeded");
        try rows("SELECT walk(5)", "X");
    }
    // A statement-level nest of built-ins inside nested routine calls.
    try run("CREATE FUNCTION nest(n int) RETURNS int LANGUAGE plpgsql AS $$ BEGIN IF n <= 0 THEN RETURN 0; END IF; " ++
        "RETURN abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(abs(nest(n-1))))))))))))))))))))); END $$");
    try rejects("SELECT nest(63)", "StackDepthExceeded");
    try rows("SELECT nest(1)", "0");
}

var worker_outcome: [64]u8 = undefined;
var worker_outcome_len: usize = 0;

fn deepOnWorker(_: ?*anyopaque) void {
    var result: DB.Result = .{};
    const name: []const u8 = if (db.execute("SELECT walk(63)", &result)) |_| "accepted" else |err| @errorName(err);
    @memcpy(worker_outcome[0..name.len], name);
    worker_outcome_len = name.len;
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
    // An error in a later row fails the statement (no publish-time UB).
    try rejects("SELECT a, 1 / (a - 2) FROM two", "DivisionByZero");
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
}

pub fn main() !void {
    try stackDepth();
    try replayableValues();
    try singleEvaluation();
    try sequences();
    try wrongResults();
    try limits();
    std.debug.print("contract-sql-safety: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
