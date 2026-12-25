//! Text, JSON and time contract (B11 wave 5 "text-json-time" lane):
//! PostgreSQL lexical forms (compound literals, NAMEDATALEN truncation with
//! its 42622 notice, U&"" identifiers, 0x / 0o / 0b and underscore
//! literals), numeric and trigonometric functions (width_bucket, the
//! hyperbolic and degree families, glibc's cbrt, factorial), ANY_VALUE,
//! NCHAR, interval input / qualifiers / typmods, LOCALTIME / LOCALTIMESTAMP
//! / CURRENT_TIME precision, AT TIME ZONE / AT LOCAL / timezone(), JSON
//! aggregates RETURNING string types, JSON_TABLE NESTED PATH, the jsonpath
//! datetime methods, jsonb subscripting and subscript assignment, and
//! querytree. Every section checks values in PostgreSQL text output, result
//! metadata (type OID, typmod, column name), NULLs, exact SQLSTATEs with
//! statement atomicity, the statement work budget and cancellation points,
//! and change-record replay compared with sameDatabase / sameCatalog.
//!
//! The batteries (tests/sql_text_json_time_batteries.sig) and the other
//! expected values were checked against native PostgreSQL 18.7 in a UTF8
//! database created with LOCALE 'C', TimeZone UTC. The clock results
//! (LOCALTIME, ...) follow from the fixed transaction time this contract
//! sets, PostgreSQL's GetSQLLocalTime / GetSQLCurrentTime rules.
const std = @import("std");
const sql = @import("sql");
const batteries = @import("sql_text_json_time_batteries.sig");

const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 512, .integer_bits = 32,
    .nulls_first_ascending = false, .expr_nodes = 2048, .work_rows = 256, .result_rows = 64 });
const Io = DB.Io;
var assertions: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};
var scratch: DB.ReplayScratch = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("text-json-time contract failed at assertion {d}\n", .{assertions});
        return error.SqlTextJsonTimeContractFailed;
    }
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("failed: {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

var text_buffer: [16384]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render(target: *const DB.Result, session: *const sql.Session) ![]const u8 {
    var at: usize = 0;
    for (0..target.row_count) |index| {
        if (index != 0) {
            text_buffer[at] = ';';
            at += 1;
        }
        for (0..target.column_count) |column| {
            if (column != 0) {
                text_buffer[at] = '|';
                at += 1;
            }
            const cell = &target.row(index)[column];
            var buffer: [Io.format_bytes]u8 = undefined;
            const text = if (cell.* == .null_value) "NULL" else try Io.format(cell, false, session, &buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn shown(source: []const u8, expected: []const u8) !void {
    const got = try render(&result, &db.session);
    if (!std.mem.eql(u8, got, expected)) std.debug.print("{s}\n  got:      {s}\n  expected: {s}\n", .{ source, got, expected });
    try check(std.mem.eql(u8, got, expected));
}

fn rows(source: []const u8, expected: []const u8) !void {
    try exec(source);
    try shown(source, expected);
}

/// Result column `index` has this type OID, typmod and name.
fn meta(index: usize, name: []const u8, oid: u32, typmod: i32) !void {
    const got_oid = sql.typeOid(result.column_types[index]);
    const got_name = result.column_names[index].slice();
    const ok = got_oid == oid and result.column_typmods[index] == typmod and std.mem.eql(u8, got_name, name);
    if (!ok) std.debug.print("column {d}: got {s} oid {d} typmod {d}, expected {s} {d} {d}\n", .{ index, got_name, got_oid, result.column_typmods[index], name, oid, typmod });
    try check(ok);
}

/// SQLSTATEs of the engine errors this contract meets, as
/// src/db/postgres.sig knownSqlstate maps them.
fn stateOf(err: anyerror) []const u8 {
    const table = [_][2][]const u8{
        .{ "UndefinedFunction", "42883" },
        .{ "CannotCoerce", "42846" },
        .{ "InvalidTextRepresentation", "22P02" },
        .{ "DivisionByZero", "22012" },
        .{ "InvalidArgumentForPowerFunction", "2201F" },
        .{ "InvalidArgumentForLogarithm", "2201E" },
        .{ "ProgramLimitExceeded", "54000" },
        .{ "WorkspaceCapacity", "54000" },
        .{ "QueryWorkLimit", "54000" },
        .{ "NullWindowFrameOffset", "22004" },
        .{ "StringDataRightTruncation", "22001" },
        .{ "InvalidTimeZoneDisplacement", "22009" },
        .{ "NumericValueOutOfRange", "22003" },
        .{ "NumericCapacity", "54000" },
        .{ "InvalidParameterValue", "22023" },
        .{ "InvalidDatetimeFormat", "22007" },
        .{ "DatetimeFieldOverflow", "22008" },
        .{ "IntervalFieldOverflow", "22015" },
        .{ "ClockUnavailable", "0A000" },
        .{ "StatementTooComplex", "54001" },
        .{ "NameCapacity", "54000" },
        .{ "TextCapacity", "54000" },
        .{ "PredicateCapacity", "54000" },
        .{ "TableNotFound", "42P01" },
        .{ "ColumnNotFound", "42703" },
        .{ "TableExists", "42P07" },
        .{ "CheckViolation", "23514" },
        .{ "IndexCapacity", "54000" },
        .{ "DuplicateObject", "42710" },
        .{ "StackDepthExceeded", "54001" },
        .{ "NullValueNotAllowed", "22004" },
        .{ "ZeroLengthCharacterString", "2200F" },
        .{ "SqlJsonArrayNotFound", "22039" },
        .{ "SqlJsonMemberNotFound", "2203A" },
        .{ "SingletonSqlJsonItemRequired", "22038" },
        .{ "SqlJsonScalarRequired", "2203F" },
        .{ "MoreThanOneSqlJsonItem", "22034" },
        .{ "NoSqlJsonItem", "22035" },
        .{ "TypeMismatch", "42804" },
        .{ "IntegerOverflow", "22003" },
        .{ "SessionCapacity", "54000" },
        .{ "QueryCanceled", "57014" },
        .{ "InvalidSettingValue", "22023" },
        .{ "Syntax", "42601" },
        .{ "InvalidArgumentForWidthBucket", "2201G" },
        .{ "DuplicateAlias", "42712" },
        .{ "InvalidArgumentForSqlJsonDatetimeFunction", "22031" },
        .{ "UnsupportedStatement", "0A000" },
        .{ "UnsupportedMessage", "0A000" },
        .{ "UnsupportedProtocol", "0A000" },
        .{ "UnsupportedEncoding", "0A000" },
        .{ "UnsupportedBinaryType", "0A000" },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], @errorName(err))) return entry[1];
    return @errorName(err);
}

/// The statement fails with SQLSTATE `state`; the previous result is
/// untouched and no transaction state leaks (statement atomicity).
fn fails(source: []const u8, state: []const u8) !void {
    try exec("SELECT 4242");
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| {
        if (!std.mem.eql(u8, stateOf(err), state)) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), state });
        try check(std.mem.eql(u8, stateOf(err), state));
    }
    try check(result.row_count == 1 and result.column_count == 1 and result.row(0)[0].integer == 4242);
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.pending_versions == 0 and usage.table_locks == 0 and usage.row_locks == 0);
}

/// One battery entry: `want` is its rendered result, or `!` and the
/// five-character SQLSTATE of the error it raises.
fn single(source: []const u8, want: []const u8) !void {
    var state_marker = want.len == 6 and want[0] == '!';
    if (state_marker) for (want[1..]) |byte| {
        if (!((byte >= '0' and byte <= '9') or (byte >= 'A' and byte <= 'Z'))) state_marker = false;
    };
    if (state_marker) return fails(source, want[1..]);
    // Commands render as no rows (psql prints nothing for them).
    try exec(source);
    if (result.column_count == 0) {
        try check(want.len == 0);
        return;
    }
    try shown(source, want);
}

fn battery(entries: []const [2][]const u8) !void {
    for (entries) |entry| try single(entry[0], entry[1]);
}

const Cancel = struct {
    remaining: usize,
    fn poll(raw: ?*anyopaque) sql.Error!void {
        const self: *Cancel = @ptrCast(@alignCast(raw.?));
        if (self.remaining == 0) return error.QueryCanceled;
        self.remaining -= 1;
    }
};

/// Every work budget below the statement's need fails with exactly 54000
/// at that budget, every cancellation point with 57014, and an
/// unbudgeted rerun returns `wanted` again.
fn controlled(source: []const u8, wanted: []const u8) !void {
    try rows(source, wanted);
    var control: sql.ExecutionControl = .{};
    db.session.control = &control;
    defer db.session.control = null;
    try exec(source);
    const used = control.used;
    try check(used > 0);
    var limit: u64 = 1;
    while (limit < used) : (limit += @max(1, used / 37)) {
        control.reset(limit);
        try budgetFails(source, "54000");
        try check(control.used == limit);
    }
    var cancel: Cancel = .{ .remaining = 0 };
    control.context = &cancel;
    control.poll = Cancel.poll;
    control.poll_interval = 1;
    var point: usize = 0;
    while (point < used) : (point += @max(1, used / 23)) {
        cancel.remaining = point;
        control.reset(0);
        try budgetFails(source, "57014");
    }
    db.session.control = null;
    try rows(source, wanted);
}

fn budgetFails(source: []const u8, state: []const u8) !void {
    const saved = db.session.control;
    db.session.control = null;
    try exec("SELECT 4242");
    db.session.control = saved;
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted under control: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| try check(std.mem.eql(u8, stateOf(err), state));
    try check(result.row_count == 1 and result.row(0)[0].integer == 4242);
}

// ---- replay ----------------------------------------------------------------

fn sameResult(a: *const DB.Result, b: *const DB.Result, a_db: *DB, b_db: *DB) !bool {
    if (a.column_count != b.column_count or a.row_count != b.row_count) return false;
    for (0..a.column_count) |column| {
        if (a.column_types[column] != b.column_types[column] or a.column_typmods[column] != b.column_typmods[column] or
            !std.mem.eql(u8, a.column_names[column].slice(), b.column_names[column].slice())) return false;
    }
    for (0..a.row_count) |index| for (0..a.column_count) |column| {
        const x = &a.row(index)[column];
        const y = &b.row(index)[column];
        if (std.meta.activeTag(x.*) != std.meta.activeTag(y.*) or DB.compareCells(x, y) != 0) return false;
        if (x.* == .null_value) continue;
        var p: [Io.format_bytes]u8 = undefined;
        var q: [Io.format_bytes]u8 = undefined;
        if (!std.mem.eql(u8, try Io.format(x, false, &a_db.session, &p), try Io.format(y, false, &b_db.session, &q))) return false;
    };
    return true;
}

fn sameQuery(a: *DB, b: *DB, source: []const u8) !bool {
    var x: DB.Result = .{};
    var y: DB.Result = .{};
    try a.execute(source, &x);
    try b.execute(source, &y);
    return sameResult(&x, &y, a, b);
}

fn sameDatabase(a: *DB, b: *DB, tables: []const []const u8) !bool {
    if (a.tableCount() != b.tableCount() or a.oid_counter != b.oid_counter) return false;
    for (tables) |name| {
        const left = a.storageStats(name);
        const right = b.storageStats(name);
        if ((left == null) != (right == null)) return false;
        if (left == null) continue;
        if (left.?.live_rows != right.?.live_rows or left.?.next_rowid != right.?.next_rowid) return false;
        var query: [160]u8 = undefined;
        if (!try sameQuery(a, b, try std.fmt.bufPrint(&query, "SELECT * FROM {s}", .{name}))) return false;
    }
    return true;
}

fn sameCatalog(a: *DB, b: *DB) !bool {
    for ([_][]const u8{
        "SELECT oid, relname, relkind FROM pg_class WHERE relnamespace = 2200 ORDER BY oid",
        "SELECT attrelid, attname, atttypid FROM pg_attribute WHERE attrelid >= 16384 ORDER BY attrelid, attnum",
        "SELECT attrelid, attnum, atttypmod FROM pg_attribute WHERE attrelid >= 16384 ORDER BY attrelid, attnum",
        "SELECT COUNT(*), SUM(oid::int8), SUM(typarray::int8) FROM pg_type",
    }) |source| if (!try sameQuery(a, b, source)) {
        std.debug.print("catalog differs: {s}\n", .{source});
        return false;
    };
    return true;
}

var replay_primary: DB = .{};
var replay_replica: DB = .{};
var replay_record: [8192]u8 = undefined;

fn replay(statements: []const []const u8, tables: []const []const u8, query: []const u8, expected_text: []const u8) !void {
    replay_primary = .{};
    replay_replica = .{};
    var r: DB.Result = .{};
    for (statements) |source| {
        var used: usize = 0;
        replay_primary.executeChanges(source, &r, &replay_record, &used, null, null) catch |err| {
            std.debug.print("replay source failed: {s}: {s}\n", .{ source, @errorName(err) });
            return err;
        };
        try replay_replica.applyChangeRecord(replay_record[0..used], &scratch);
    }
    try check(try sameDatabase(&replay_primary, &replay_replica, tables));
    try check(try sameCatalog(&replay_primary, &replay_replica));
    var expected: DB.Result = .{};
    try replay_primary.execute(query, &expected);
    try replay_replica.execute(query, &result);
    try check(try sameResult(&expected, &result, &replay_primary, &replay_replica));
    const got = try render(&result, &replay_replica.session);
    if (!std.mem.eql(u8, got, expected_text)) std.debug.print("replica\n  got:      {s}\n  expected: {s}\n", .{ got, expected_text });
    try check(std.mem.eql(u8, got, expected_text));
}

// ---- notices -----------------------------------------------------------------

const Notices = struct {
    state: [8]u8 = undefined,
    state_len: usize = 0,
    message: [320]u8 = undefined,
    message_len: usize = 0,
    count: usize = 0,
};
var notices: Notices = .{};

fn noticeSink(context: ?*anyopaque, state: []const u8, message: []const u8) void {
    const sink: *Notices = @ptrCast(@alignCast(context.?));
    sink.count += 1;
    @memcpy(sink.state[0..state.len], state);
    sink.state_len = state.len;
    @memcpy(sink.message[0..message.len], message);
    sink.message_len = message.len;
}

fn noShow(_: ?*anyopaque, _: []const u8, _: []u8) ?usize {
    return null;
}

fn noSet(_: ?*anyopaque, _: []const u8, _: []const u8, _: bool, _: bool) sql.Error!bool {
    return false;
}

/// The store's zone lookup without a zone directory: UTC names, then a
/// POSIX TZ string through the engine's own parser.
fn contractZone(_: ?*anyopaque, name: []const u8, zone: *sql.Zone) sql.Error!void {
    for ([_][]const u8{ "UTC", "GMT", "Etc/UTC", "Zulu" }) |utc| if (std.ascii.eqlIgnoreCase(name, utc)) {
        zone.* = .{};
        return;
    };
    const rule = sql.tzif.parsePosix(name) catch return error.InvalidParameterValue;
    zone.* = if (rule.has_dst) .{ .kind = .posix, .posix = rule } else .{ .kind = .fixed, .offset = rule.std_offset };
}

// ---- sections ------------------------------------------------------------------

fn lexical() !void {
    try battery(&batteries.lexical_battery);
    // Truncated names reach result metadata and the catalog.
    try rows("SELECT 1 AS abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz", "1");
    try meta(0, "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk", 23, -1);
    try rows("SELECT 0x80000000, 0b101, 1_000.000_1, 1_2e1_0", "2147483648|5|1000.0001|120000000000");
    try meta(0, "?column?", 20, -1);
    try meta(1, "?column?", 23, -1);
    try meta(2, "?column?", 1700, -1);
    try meta(3, "?column?", 1700, -1);
    // NOTICE 42622 (PostgreSQL's truncate_identifier): unquoted names are
    // shown folded to lower case, quoted ones decoded.
    db.settings_provider = .{ .context = &notices, .show = noShow, .set = noSet, .notice = noticeSink };
    defer db.settings_provider = null;
    try rows("SELECT 2 AS ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMN", "2");
    try check(notices.count == 1 and std.mem.eql(u8, notices.state[0..notices.state_len], "42622"));
    try check(std.mem.eql(u8, notices.message[0..notices.message_len], "identifier \"abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmn\" will be truncated to \"abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk\""));
    try rows("SELECT 3 AS \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"\"y\"", "3");
    try check(notices.count == 2 and std.mem.eql(u8, notices.message[0..notices.message_len], "identifier \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"y\" will be truncated to \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\""));
    try rows("SELECT 4 AS short", "4");
    try check(notices.count == 2);
    // One NOTICE per clipped identifier, in the statement's order.
    try rows("SELECT 5 AS ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMy UNION ALL SELECT 6 AS ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMz", "5;6");
    try check(notices.count == 4 and std.mem.eql(u8, notices.message[0..notices.message_len], "identifier \"abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmz\" will be truncated to \"abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk\""));
    // parse_tsquery's nuisance NOTICEs (tsearch.out): a query with no
    // items at all, then one whose items were all stop words; one each.
    try rows("SELECT to_tsquery('english', '')", "");
    try check(notices.count == 5 and std.mem.eql(u8, notices.message[0..notices.message_len], "text-search query doesn't contain lexemes: \"\""));
    try rows("SELECT websearch_to_tsquery('simple', ':')", "");
    try check(notices.count == 6 and std.mem.eql(u8, notices.message[0..notices.message_len], "text-search query contains only stop words or doesn't contain lexemes, ignored"));
    try rows("SELECT plainto_tsquery('english', 'the')", "");
    try check(notices.count == 7 and std.mem.eql(u8, notices.state[0..notices.state_len], "00000"));
    try rows("SELECT to_tsquery('english', 'cats'), websearch_to_tsquery('english', 'cats')", "'cat'|'cat'");
    try check(notices.count == 7);
    // Inside a folded call the NOTICE still comes once (tsearch.out
    // ts_headline over an empty query; round 18).
    try rows("SELECT ts_headline('english', '', to_tsquery('english', ''))", "");
    try check(notices.count == 8 and std.mem.eql(u8, notices.message[0..notices.message_len], "text-search query doesn't contain lexemes: \"\""));
}

/// ts_token_type in a select list, the pseudo-types' input functions and
/// the JSON parsers' stack depth error (tsearch, polymorphism, json).
fn typesRound20() !void {
    try rows("SELECT (ts_token_type('default')).tokid LIMIT 2", "1;2");
    try rows("SELECT alias FROM (SELECT (ts_token_type(3722)).*) t WHERE tokid IN (1, 23)", "asciiword;entity");
    try rows("SELECT count(*) FROM (SELECT ts_token_type(prs.oid) FROM pg_ts_parser prs) t", "23");
    try rows("SELECT array_in('{1,2,3}', 'int4'::regtype, -1)", "{1,2,3}");
    try meta(0, "array_in", 1007, -1);
    try fails("SELECT * FROM array_in('{1,2,3}', 'int4'::regtype, -1)", "42804");
    try fails("SELECT anyrange_in('[10,20)', 'int4range'::regtype, -1)", "0A000");
    try check(std.mem.eql(u8, db.errorReport(error.UnsupportedStatement).?.text(.message), "cannot accept a value of type anyrange"));
    try rows("SET max_stack_depth = '100kB'", "");
    for ([_][]const u8{ "SELECT repeat('[', 200)::json", "SELECT repeat('[', 200)::jsonb", "SELECT repeat('{\"a\":', 80)::jsonb" }) |source| {
        try fails(source, "54001");
        const report = db.errorReport(error.StackDepthExceeded).?;
        try check(std.mem.eql(u8, report.text(.message), "stack depth limit exceeded"));
        try check(std.mem.eql(u8, report.text(.hint), "Increase the configuration parameter \"max_stack_depth\" (currently 100kB), after ensuring the platform's stack depth limit is adequate."));
    }
    try rows("RESET max_stack_depth", "");
}

fn numeric() !void {
    try battery(&batteries.numeric_battery);
    try rows("SELECT width_bucket(5.5, 0, 10, 4), width_bucket(5.5::float8, 0, 10, 4), factorial(3), sinh(0), tand(45), cbrt(8)", "3|3|6|0|1|2");
    try meta(0, "width_bucket", 23, -1);
    try meta(1, "width_bucket", 23, -1);
    try meta(2, "factorial", 1700, -1);
    try meta(3, "sinh", 701, -1);
    try meta(4, "tand", 701, -1);
    try meta(5, "cbrt", 701, -1);
    try controlled("SELECT width_bucket(7.5, 0, 10, 3), factorial(12)", "3|479001600");
}

fn small() !void {
    try battery(&batteries.small_battery);
    try rows("SELECT a, b, c, d FROM t WHERE a = 'ab'", "ab |xyz|pq|z ");
    try meta(0, "a", 1042, 7);
    try meta(1, "b", 1043, 9);
    try meta(2, "c", 1043, 8);
    try meta(3, "d", 1042, 6);
    try rows("SELECT N'x', any_value(v) FROM g", "x|5");
    try meta(0, "bpchar", 1042, -1);
    try meta(1, "any_value", 23, -1);
}

fn datetime() !void {
    db.session.resolver = .{ .lookup = &contractZone };
    // The transaction start (2024-06-15 12:34:56.789012 UTC) drives
    // CURRENT_DATE, LOCALTIME, LOCALTIMESTAMP, CURRENT_TIME and
    // CURRENT_TIMESTAMP, each rounded to its precision.
    const start: i64 = 771770096789012;
    db.session.transaction_us = start;
    db.session.statement_us = start;
    defer {
        db.session.transaction_us = null;
        db.session.statement_us = null;
    }

    try battery(&batteries.datetime_battery);
    try rows("SELECT INTERVAL '1' YEAR, INTERVAL '1-2' YEAR TO MONTH, INTERVAL '3 4:05:06' DAY TO SECOND, INTERVAL(3) '1 second', '1'::interval second(2)", "1 year|1 year 2 mons|3 days 04:05:06|00:00:01|00:00:01");
    try meta(0, "interval", 1186, 327679);
    try meta(1, "interval", 1186, 458751);
    try meta(2, "interval", 1186, 470351871);
    try meta(3, "interval", 1186, 2147418115);
    try meta(4, "interval", 1186, 268435458);
    try rows("SELECT b FROM iv WHERE c = '00:00:01.3'", "1 day 02:03:04.57");
    try meta(0, "b", 1186, 470286338);
    try controlled("SELECT '1 year 2 months 3 days 04:05:06.789 ago'::interval, 'P1Y2M3DT4H5M6S'::interval, INTERVAL '1:30' MINUTE TO SECOND", "-1 years -2 mons -3 days -04:05:06.789|1 year 2 mons 3 days 04:05:06|00:01:30");

    try rows("SELECT CURRENT_DATE, LOCALTIME, LOCALTIME(0), LOCALTIMESTAMP, LOCALTIMESTAMP(2), CURRENT_TIME(1), CURRENT_TIMESTAMP(3), CURRENT_TIMESTAMP", "2024-06-15|12:34:56.789012|12:34:57|2024-06-15 12:34:56.789012|2024-06-15 12:34:56.79|12:34:56.8+00|2024-06-15 12:34:56.789+00|2024-06-15 12:34:56.789012+00");
    try meta(0, "current_date", 1082, -1);
    try meta(1, "localtime", 1083, -1);
    try meta(2, "localtime", 1083, 0);
    try meta(3, "localtimestamp", 1114, -1);
    try meta(4, "localtimestamp", 1114, 2);
    try meta(5, "current_time", 1266, 1);
    try meta(6, "current_timestamp", 1184, 3);
    try meta(7, "current_timestamp", 1184, -1);
    try rows("SELECT LOCALTIME(9), LOCALTIMESTAMP = LOCALTIMESTAMP, CURRENT_TIMESTAMP AT LOCAL = LOCALTIMESTAMP, CURRENT_DATE > DATE '2020-01-01'", "12:34:56.789012|t|t|t");
    try meta(0, "localtime", 1083, 6);
    try rows("SELECT TIME '10:00' AT LOCAL, TIMESTAMP '2024-01-01 12:00' AT LOCAL, now() AT TIME ZONE '+02'", "10:00:00+00|2024-01-01 12:00:00+00|2024-06-15 10:34:56.789012");
    try meta(0, "timezone", 1266, -1);
    try meta(1, "timezone", 1184, -1);
}

fn json() !void {
    try battery(&batteries.json_battery);
    try rows("SELECT JSON_OBJECTAGG(k : v ABSENT ON NULL RETURNING varchar(100)), JSON_ARRAYAGG(v RETURNING text) FROM ja", "{ \"a\" : 1, \"b\" : 2 }|[1, 2]");
    try meta(0, "json_objectagg", 1043, 104);
    try meta(1, "json_arrayagg", 25, -1);
    try rows("SELECT * FROM JSON_TABLE(jsonb '[{\"id\": 1, \"t\": [\"a\"]}]', '$[*]' COLUMNS (id INT PATH '$.id', NESTED PATH '$.t[*]' COLUMNS (tag VARCHAR(3) PATH '$', o FOR ORDINALITY))) jt", "1|a|1");
    try meta(0, "id", 23, -1);
    try meta(1, "tag", 1043, 7);
    try meta(2, "o", 23, -1);
    try rows("SELECT j['b'], j['b']['c'] FROM js WHERE id = 1", "{\"c\": \"x\"}|\"x\"");
    try meta(0, "j", 3802, -1);
    try rows("SELECT querytree('a & !b'::tsquery)", "'a'");
    try meta(0, "querytree", 25, -1);
    // JSON_TABLE nesting deeper than ast.json_table_nesting is 54001.
    try fails("SELECT * FROM JSON_TABLE(jsonb '1', '$' COLUMNS (NESTED '$' COLUMNS (NESTED '$' COLUMNS (NESTED '$' COLUMNS (NESTED '$' COLUMNS (NESTED '$' COLUMNS (NESTED '$' COLUMNS (NESTED '$' COLUMNS (NESTED '$' COLUMNS (v INT PATH '$')))))))))) jt", "54001");
    try controlled("SELECT * FROM JSON_TABLE(jsonb '{\"a\":[{\"b\":[1,2]},{\"b\":[3]}]}', '$.a[*]' COLUMNS (i FOR ORDINALITY, NESTED PATH '$.b[*]' COLUMNS (b INT PATH '$'))) t", "1|1;1|2;2|3");
    try controlled("SELECT jsonb_path_query_array('[\"2024-01-03\", \"2024-01-01 10:00:00\", \"10:00:00+02\"]', '$[*].datetime()')", "[\"2024-01-03\", \"2024-01-01T10:00:00\", \"10:00:00+02:00\"]");
    try controlled("SELECT jsonb_path_query_first('\"2017-03-10 12:34:56.789 +05:20\"', '$.datetime(\"yyyy-mm-dd HH24:MI:SS.FF2 TZH:TZM\")')", "\"2017-03-10T12:34:56.79+05:20\"");
    try controlled("SELECT j['b']['c'] FROM js WHERE id = 1", "\"x\"");
    try controlled("SELECT querytree('(a | b) & !(c | d) & e'::tsquery)", "( 'a' | 'b' ) & 'e'");
    // jsonpath's .time(n) / .timestamp_tz(n) above 6 (jsonb_jsonpath.out):
    // anytime_typmod_check's WARNING (22023) as the value is converted.
    db.settings_provider = .{ .context = &notices, .show = noShow, .set = noSet, .notice = noticeSink, .warn = noticeSink };
    defer db.settings_provider = null;
    const before = notices.count;
    try rows("SELECT jsonb_path_query('\"12:34:56.789\"', '$.time(10)')", "\"12:34:56.789\"");
    try check(notices.count == before + 1 and std.mem.eql(u8, notices.state[0..notices.state_len], "22023"));
    try check(std.mem.eql(u8, notices.message[0..notices.message_len], "TIME(10) precision reduced to maximum allowed, 6"));
    try rows("SELECT jsonb_path_query('\"2023-08-15 12:34:56.789012 +05:30\"', '$.timestamp_tz(8)')", "\"2023-08-15T12:34:56.789012+05:30\"");
    try check(notices.count == before + 2);
    try check(std.mem.eql(u8, notices.message[0..notices.message_len], "TIMESTAMP(8) WITH TIME ZONE precision reduced to maximum allowed, 6"));
    try rows("SELECT jsonb_path_query('\"12:34:56.789\"', '$.time(6)')", "\"12:34:56.789\"");
    try check(notices.count == before + 2);
}

fn replays() !void {
    try replay(&.{
        "CREATE TABLE nt(a NCHAR(3), b NATIONAL CHARACTER VARYING(5), i INTERVAL DAY TO SECOND(1), y INTERVAL YEAR, j JSONB)",
        "INSERT INTO nt VALUES (N'ab', N'xyz', '1 2:03:04.56', '7', '{\"a\": 1}')",
        "INSERT INTO nt VALUES ('q', 'r', INTERVAL '5' MINUTE, INTERVAL '2-3' YEAR TO MONTH, NULL)",
        "UPDATE nt SET j['b'][1] = '\"z\"', j['a'] = NULL WHERE a = 'ab'",
        "UPDATE nt SET j[0] = to_jsonb(y) WHERE a = 'q'",
        "CREATE TABLE abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopq(U&\"d\\0061ta\" INT)",
        "INSERT INTO abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk VALUES (0x1F)",
    }, &.{ "nt", "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk" }, "SELECT a, b, i, y, j FROM nt ORDER BY a", "ab |xyz|1 day 02:03:04.6|7 years|{\"a\": null, \"b\": [null, \"z\"]};q  |r|00:05:00|2 years|[\"2 years\"]");
    try replay(&.{
        "CREATE TABLE abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopq(U&\"d\\0061ta\" INT)",
        "INSERT INTO abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk VALUES (0x1F), (1_000)",
    }, &.{"abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk"}, "SELECT data FROM abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk ORDER BY 1", "31;1000");
}

pub fn main() !void {
    try lexical();
    try typesRound20();
    try numeric();
    try small();
    try datetime();
    try json();
    try replays();
    std.debug.print("{{\"suite\":\"sql-text-json-time\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
