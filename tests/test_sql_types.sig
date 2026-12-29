//! Value-type contract (design §4.2, Q02/Q03/Q04): NUMERIC, SMALLINT,
//! REAL/DOUBLE, DATE/TIMESTAMP/TIMESTAMPTZ/INTERVAL with zones, JSON/JSONB,
//! typmods, error classes and kind-3 change-record round trips of every new
//! type. Expected strings were measured on PostgreSQL 18 (postgres:18-alpine).
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 3, .columns = 8, .rows_per_table = 16, .name_bytes = 32, .text_bytes = 256, .integer_bits = 32, .nulls_first_ascending = false });
const Io = DB.Io;
var assertions: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};
var scratch: DB.ReplayScratch = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.SqlTypesContractFailed;
}

fn first(source: []const u8, buffer: []u8) ![]const u8 {
    try db.execute(source, &result);
    try check(result.row_count == 1 and result.column_count >= 1);
    const cell = &result.row(0)[0];
    if (cell.* == .null_value) return "NULL";
    return Io.format(cell, false, &db.session, buffer);
}

/// SELECT whose single row's columns render to `expected` joined by '|'.
fn row(source: []const u8, expected: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("failed: {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    var out: [2048]u8 = undefined;
    var at: usize = 0;
    try check(result.row_count == 1);
    for (0..result.column_count) |column| {
        if (column != 0) {
            out[at] = '|';
            at += 1;
        }
        const cell = &result.row(0)[column];
        var buffer: [Io.format_bytes]u8 = undefined;
        const text = if (cell.* == .null_value) "NULL" else try Io.format(cell, false, &db.session, &buffer);
        @memcpy(out[at..][0..text.len], text);
        at += text.len;
    }
    if (!std.mem.eql(u8, out[0..at], expected)) std.debug.print("{s}\n  got:      {s}\n  expected: {s}\n", .{ source, out[0..at], expected });
    try check(std.mem.eql(u8, out[0..at], expected));
}

fn rejects(source: []const u8, wanted: anyerror) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        try check(err == wanted);
    }
}

fn rounding() !void {
    // Fixtures and overload types checked against native PostgreSQL 18.3.
    try row("SELECT ROUND(2.5),ROUND(-2.5),ROUND(2.55,1),ROUND(-2.55,1),ROUND(1234.56,-1),ROUND(150.0,-2),ROUND(-150.0,-2)","3|-3|2.6|-2.6|1230|200|-200");
    try row("SELECT ROUND(2.5::float8),ROUND(3.5::float8),ROUND(-2.5::float8),ROUND(-3.5::float8),ROUND(-0.5::float8),ROUND(0.5::float8)","2|4|-2|-4|-0|0");
    for(result.column_types[0..result.column_count]) |ty| try check(ty==.double);
    try row("SELECT ROUND(2),ROUND(2::numeric),ROUND('2.5'),ROUND(NULL),ROUND(NULL,2),ROUND(2,2)","2|2|2|NULL|NULL|2.00");
    for([_]@TypeOf(result.column_types[0]){.double,.numeric,.double,.double,.numeric,.numeric},0..) |ty,i| try check(result.column_types[i]==ty);
    try row("SELECT ROUND('NaN'::numeric,2),ROUND('Infinity'::numeric,-2),ROUND('-Infinity'::numeric,2),ROUND('NaN'::float8),ROUND('Infinity'::float8),ROUND('-Infinity'::float8)","NaN|Infinity|-Infinity|NaN|Infinity|-Infinity");
    try row("SELECT ROUND(-0.5::float8),ROUND('-0'::float8),ROUND(-0.1::float8)","-0|-0|-0");
    for(result.row(0)[0..3]) |cell| try check(@as(u64,@bitCast(cell.float8))==0x8000000000000000);
    try row("SELECT ROUND(123.45,-2147483648),ROUND(0.0,-2147483648),ROUND(NULL::numeric,2147483647),ROUND(1.5,NULL)","0|0|NULL|NULL");
    try rejects("SELECT ROUND()",error.UndefinedFunction);
    try rejects("SELECT ROUND(1,2,3)",error.UndefinedFunction);
    try rejects("SELECT ROUND(TRUE)",error.UndefinedFunction);
    try rejects("SELECT ROUND(1.5::float8,2)",error.UndefinedFunction);
    try rejects("SELECT ROUND(1.5,2::bigint)",error.UndefinedFunction);
    try rejects("SELECT ROUND(1.5,2.0)",error.UndefinedFunction);
    try rejects("SELECT ROUND('bad')",error.InvalidTextRepresentation);
    try rejects("SELECT ROUND('bad',2)",error.InvalidTextRepresentation);
    try rejects("SELECT ROUND(1.0,2147483647)",error.NumericCapacity);
    try rejects("SELECT ROUND(9999999999999999999999999999999999999999999999999999999999999999::numeric,120)",error.NumericCapacity);
    var source:[160]u8=undefined;var expected:[80]u8=undefined;
    // An integer quantization model, independent of Numeric.round.
    for(0..2001) |i| {
        const coefficient=@as(i64,@intCast(i))-1000;
        const magnitude=@abs(coefficient);
        const rounded=(magnitude+5)/10;
        const sql_text=try std.fmt.bufPrint(&source,"SELECT ROUND({s}{d}.{d:0>3},2)",.{if(coefficient<0) "-" else "",magnitude/1000,magnitude%1000});
        const wanted=try std.fmt.bufPrint(&expected,"{s}{d}.{d:0>2}",.{if(coefficient<0 and rounded!=0) "-" else "",rounded/100,rounded%100});
        try row(sql_text,wanted);
    }
    // Both signs and every odd/even half-step around zero.
    for(0..129) |i| {
        const lower=@as(i64,@intCast(i))-64;
        try db.execute(try std.fmt.bufPrint(&source,"SELECT ROUND({d}::float8+0.5::float8)",.{lower}),&result);
        const wanted=if(lower&1==0) lower else lower+1;
        try check(result.row(0)[0].float8==@as(f64,@floatFromInt(wanted)));
    }
    try db.execute("SELECT ROUND('4503599627370495.5'::float8),ROUND('-4503599627370495.5'::float8),ROUND('1e308'::float8)",&result);
    try check(result.row(0)[0].float8==4503599627370496.0 and result.row(0)[1].float8 == -4503599627370496.0 and result.row(0)[2].float8==1e308);
    try db.execute("CREATE TABLE rounding_data(id INT PRIMARY KEY,g INT,v NUMERIC)",&result);
    try db.execute("INSERT INTO rounding_data VALUES(1,1,1.235),(2,1,2.345),(3,2,NULL),(4,2,-1.255)",&result);
    try row("SELECT ROUND(AVG(v),2) FROM rounding_data WHERE g=1","1.79");
    try row("SELECT g,ROUND(AVG(v),2) FROM rounding_data GROUP BY g HAVING ROUND(AVG(v),2)>0 ORDER BY g","1|1.79");
    try row("SELECT ROUND(v,g-1) FROM rounding_data WHERE id=4","-1.3");
    try row("SELECT SUM(ROUND(v,1)) FROM rounding_data","2.2");
    const previous=result;
    try rejects("SELECT ROUND(v,2147483647) FROM rounding_data",error.NumericCapacity);
    try check(result.row_count==previous.row_count and result.column_count==previous.column_count and DB.compareCells(&result.row(0)[0],&previous.row(0)[0])==0);
    try check(db.usage().pending_versions==0 and db.usage().transactions==0);
    try db.execute("DROP TABLE rounding_data",&result);
}

fn numeric() !void {
    try row("SELECT 12.34565::numeric(18,4), 1/3::numeric, 10/4::numeric, 1.5*2.25, 2/3.0, 100.0/3", "12.3457|0.33333333333333333333|2.5000000000000000|3.375|0.66666666666666666667|33.3333333333333333");
    try row("SELECT 0.001/7, 123456789/0.001, 1.0 * 1.00, 0.0001 * 0.0001, -1.5 * 0, 1e-10/3", "0.00014285714285714286|123456789000.00000000|1.000|0.00000001|0.0|0.0000000000333333333333333333");
    try row("SELECT -0.0::numeric, '-0'::numeric, 'NaN'::numeric, 'Infinity'::numeric, '-inf'::numeric, 'NaN'::numeric > 'Infinity'::numeric", "0.0|0|NaN|Infinity|-Infinity|t");
    try row("SELECT 99999999999999999999, 1e2, 1.0e1, 5 % 3.0, -7.5 % 2, 123.456::numeric(5,-1)", "99999999999999999999|100|10|2.0|-1.5|120");
    try row("SELECT 2.5::integer, -2.5::integer, 1 + 1.5, 2::bigint * 1.25, 1.5 = 1.50, 1 = 1.0", "3|-3|2.5|2.50|t|t");
    try rejects("SELECT 1000::numeric(5,2)", error.NumericValueOutOfRange);
    try rejects("SELECT 'Infinity'::numeric(5,2)", error.NumericValueOutOfRange);
    try rejects("SELECT 1::numeric(0,0)", error.InvalidParameterValue);
    // Precision up to 1000 as PostgreSQL; a value that fits stays inline.
    try row("SELECT 1::numeric(70,0), 12.5::numeric(1000,1)", "1|12.5");
    try rejects("SELECT 1::numeric(1001,0)", error.InvalidParameterValue);
    // Without bound value memory a value longer than a cell is 54000.
    try rejects("SELECT 1e100", error.NumericCapacity);
    try rejects("SELECT 1.0 / 0", error.DivisionByZero);
    try rejects("SELECT 'abc'::numeric", error.InvalidTextRepresentation);
    try rejects("SELECT 'NaN'::numeric::integer", error.UnsupportedStatement);
    try rejects("SELECT 2147483648.5::integer", error.IntegerOverflow);
    // SMALLINT bounds and promotion.
    try row("SELECT (-32768)::smallint, 1::smallint + 2, 1::smallint + 2::bigint, 32767::smallint", "-32768|3|3|32767");
    try rejects("SELECT 32768::smallint", error.NumericValueOutOfRange);
    try rejects("SELECT 32767::smallint + 1::smallint", error.NumericValueOutOfRange);
    try rejects("SELECT 32767::smallint * 2::smallint", error.NumericValueOutOfRange);
    // Typmod enforcement on storage and NaN ordering.
    try db.execute("CREATE TABLE amounts (id INTEGER PRIMARY KEY, amount NUMERIC(18,4))", &result);
    try db.execute("INSERT INTO amounts VALUES (1, 12.34565)", &result);
    try db.execute("INSERT INTO amounts VALUES (2, 'NaN')", &result);
    try db.execute("INSERT INTO amounts VALUES (3, -5)", &result);
    try check(result.affected_rows == 1);
    try row("SELECT amount FROM amounts WHERE id = 1", "12.3457");
    try db.execute("SELECT id FROM amounts ORDER BY amount DESC", &result);
    try check(result.row_count == 3 and result.row(0)[0].integer == 2 and result.row(2)[0].integer == 3);
    try check(result.column_typmods[0] == -1);
    try db.execute("SELECT amount FROM amounts", &result);
    try check(result.column_types[0] == .numeric and result.column_typmods[0] == ((18 << 16) | 4) + 4);
    try db.execute("CREATE TABLE small (id INTEGER PRIMARY KEY, amount NUMERIC(5,2))", &result);
    try rejects("INSERT INTO small VALUES (1, 1000)", error.NumericValueOutOfRange);
    try rejects("INSERT INTO small VALUES (1, 999.999)", error.NumericValueOutOfRange);
    try db.execute("INSERT INTO small VALUES (1, 999.994)", &result);
    try row("SELECT amount, amount * 2, amount / 3, -amount FROM small", "999.99|1999.98|333.3300000000000000|-999.99");
    // Base-10000 wire digits of 12.3457: weight 0, digits {12, 3457}.
    try db.execute("SELECT amount FROM amounts WHERE id = 1", &result);
    const groups = Io.Numerics.toBase10000(&result.row(0)[0].numeric);
    try check(groups.ndigits == 2 and groups.weight == 0 and groups.digits[0] == 12 and groups.digits[1] == 3457);
    const back = try Io.Numerics.fromBase10000(groups.digits[0..groups.ndigits], groups.weight, false, 4);
    try check(sql.Numeric == @TypeOf(back) and Io.Numerics.compare(&back, &result.row(0)[0].numeric) == 0);
}

fn floats() !void {
    try row("SELECT 0.1::float8 + 0.2::float8, 1e15::float8, 1e14::float8, 1e-5::float8, 0.0001::float8, 1.5e-7::float8", "0.30000000000000004|1e+15|100000000000000|1e-05|0.0001|1.5e-07");
    try row("SELECT 1e6::float4, 100000::float4, 1234567.5::float4, 3.4e38::float4, '-0'::float8, 1e100::float8", "1e+06|100000|1.2345675e+06|3.4e+38|-0|1e+100");
    try row("SELECT '0x1p3'::float8, '5.'::float8, '.5'::float8, ' 1.5 '::float8, 'inf'::float8, 'nan'::float8, '-Infinity'::float8", "8|5|0.5|1.5|Infinity|NaN|-Infinity");
    try row("SELECT 2.5::float8::integer, 3.5::float8::integer, (-2.5)::float8::integer, 2.5::float8::numeric, 0.1::float8::numeric, (1.0/3)::float8::numeric", "2|4|-2|2.5|0.1|0.333333333333333");
    try row("SELECT 1.5::float4 + 2.5::float4, 1.5::float4 + 1, 12.5::numeric::float8, 1::float8 = 1.0, 'NaN'::float8 = 'NaN'::float8", "4|2.5|12.5|t|t");
    try rejects("SELECT '1_0'::float8", error.InvalidTextRepresentation);
    try rejects("SELECT ''::float8", error.InvalidTextRepresentation);
    try rejects("SELECT 'x1'::float8", error.InvalidTextRepresentation);
    try rejects("SELECT '1e400'::float8", error.NumericValueOutOfRange);
    try rejects("SELECT '1e-400'::float8", error.NumericValueOutOfRange);
    try rejects("SELECT '1e308'::float8 * 10", error.NumericValueOutOfRange);
    try rejects("SELECT 1::float8 / 0", error.DivisionByZero);
    try rejects("SELECT 1.5::float8 % 1", error.UndefinedFunction);
    try rejects("SELECT 'NaN'::float8::integer", error.IntegerOverflow);
    try row("SELECT '4e-320'::float8", "4e-320");
}

fn fakeClock() ?i64 {
    return 830000000000000; // 2026-04-20 11:33:20 UTC in PostgreSQL-epoch microseconds
}

fn temporals() !void {
    db.session = .{};
    try row("SELECT '2026-10-22T12:00:00Z'::timestamptz, '2026-10-22 12:00'::timestamp, DATE '2026-01-31', '2026-01-01 12:34:56.123456789'::timestamp", "2026-10-22 12:00:00+00|2026-10-22 12:00:00|2026-01-31|2026-01-01 12:34:56.123457");
    try row("SELECT 'infinity'::timestamp, '-infinity'::timestamptz, 'epoch'::timestamp, 'epoch'::timestamptz, 'infinity'::date", "infinity|-infinity|1970-01-01 00:00:00|1970-01-01 00:00:00+00|infinity");
    try row("SELECT '2026-01-01 12:34:56.5555'::timestamp(3), '2026-01-01 12:34:56.9995'::timestamp(3), timestamp(7) '2026-01-01', '0001-01-01 BC'::date", "2026-01-01 12:34:56.556|2026-01-01 12:34:57|2026-01-01 00:00:00|0001-01-01 BC");
    try row("SELECT '1 year 2 mons 3 days 04:05:06.5'::interval, '-1 day 2 hours'::interval, '1 day -2 hours'::interval, '-1 year -2 mons'::interval, '25 hours'::interval, '0'::interval, '1.5 days'::interval", "1 year 2 mons 3 days 04:05:06.5|-1 days +02:00:00|1 day -02:00:00|-1 years -2 mons|25:00:00|00:00:00|1 day 12:00:00");
    try row("SELECT date '2026-01-31' + 1, date '2026-03-01' - date '2026-01-01', date '2026-01-31' + interval '1 month', timestamp '2026-01-31 10:00' + interval '1 month 2 hours', timestamp '2026-01-02 03:00' - timestamp '2026-01-01'", "2026-02-01|59|2026-02-28 00:00:00|2026-02-28 12:00:00|1 day 03:00:00");
    try row("SELECT timestamptz '2026-10-22 12:00:00+02' AT TIME ZONE 'UTC', '2026-10-22 12:00:00+05:30:15'::timestamptz, -interval '1 day'", "2026-10-22 10:00:00|2026-10-22 06:29:45+00|-1 days");
    try rejects("SELECT '294277-01-01'::timestamp", error.DatetimeFieldOverflow);
    try rejects("SELECT '2026-13-01'::date", error.DatetimeFieldOverflow);
    try rejects("SELECT '2026-02-30'::date", error.DatetimeFieldOverflow);
    try rejects("SELECT '5874898-01-01'::date", error.DatetimeFieldOverflow);
    try rejects("SELECT 'garbage'::date", error.InvalidDatetimeFormat);
    try rejects("SELECT 'garbage'::interval", error.InvalidDatetimeFormat);
    // PostgreSQL: time zone "Mars/Base" not recognized (22023).
    try rejects("SELECT '2026-01-01 12:00 Mars/Base'::timestamptz", error.InvalidParameterValue);
    // Exact text/error oracle captured from native PostgreSQL 16.15 (UTC).
    try rejects("SELECT '294277-06-01'::timestamp", error.DatetimeFieldOverflow);
    try rejects("SELECT '300000-01-01'::date::timestamp", error.DatetimeFieldOverflow);
    try rejects("SELECT '300000-01-01'::date::timestamptz", error.DatetimeFieldOverflow);
    try rejects("SELECT timestamp '294276-12-31' + interval '1 month'", error.DatetimeFieldOverflow);
    try rejects("SELECT timestamptz '294276-12-31 00:00:00+00' + interval '1 month'", error.DatetimeFieldOverflow);
    try rejects("SELECT date 'infinity' - date 'infinity'", error.DatetimeFieldOverflow);
    try rejects("SELECT date '-infinity' - date '2000-01-01'", error.DatetimeFieldOverflow);
    try rejects("SELECT date '2000-01-01' - date 'infinity'", error.DatetimeFieldOverflow);
    try rejects("SELECT date '2000-01-01' + 1::bigint", error.UndefinedFunction);
    try rejects("SELECT 1::bigint + date '2000-01-01'", error.UndefinedFunction);
    try rejects("SELECT date '2000-01-01' - 1::bigint", error.UndefinedFunction);
    try rejects("SELECT date '2000-01-01' - (-2147483648)::integer", error.DatetimeFieldOverflow);
    try row("SELECT (date '5874897-12-31' - date '4714-11-24 BC')::text, (date '4714-11-24 BC' - date '5874897-12-31')::text", "2147483493|-2147483493");
    try row("SELECT ('294276-12-31 23:59:59.999999'::timestamp(0))::text, ('4714-11-24 00:00:00.000001 BC'::timestamp(0))::text", "294277-01-01 00:00:00|4714-11-24 00:00:00 BC");
    try row("SELECT ('294277-01-01 00:00:00+01'::timestamptz)::text, (date 'infinity' + 1)::text, (date '-infinity' - 1)::text", "294276-12-31 23:00:00+00|infinity|-infinity");
    try row("SELECT 1", "1");
    try rejects("SELECT '9223372036854.9999999 seconds'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT '9223372036854775807.9 microseconds'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT '-9223372036854775807.9 microseconds ago'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT '9223372036854776 milliseconds'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT '153722867281 minutes'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT '2562047789 hours'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT '2147483648 days'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT '2147483648 months'::interval", error.IntervalFieldOverflow);
    try rejects("SELECT -interval '-2147483648 months'", error.DatetimeFieldOverflow);
    try rejects("SELECT interval '2147483647 months' + interval '1 month'", error.DatetimeFieldOverflow);
    try row("SELECT '-9223372036854775807.9 microseconds'::interval::text, '9223372036854775807 microseconds'::interval::text", "-2562047788:00:54.775808|2562047788:00:54.775807");
    try row("SELECT 1", "1");
    try rejects("SELECT '294277-01-09 04:00:54.775807-15:59'::timestamptz", error.DatetimeFieldOverflow);
    // Zones: fixed offset (east) and a POSIX DST rule.
    db.session.zone = .{ .kind = .fixed, .offset = 5 * 3600 + 1800 };
    try row("SELECT '2026-10-22T12:00:00Z'::timestamptz, '2026-10-22 12:00'::timestamptz", "2026-10-22 17:30:00+05:30|2026-10-22 12:00:00+05:30");
    const rule = try sql.tzif.parsePosix("EST5EDT,M3.2.0,M11.1.0");
    try check(rule.std_offset == -5 * 3600 and rule.dst_offset == -4 * 3600 and rule.has_dst);
    db.session.zone = .{ .kind = .posix, .posix = rule };
    // Spring-forward gap (offset before the transition) and fall-back overlap
    // (offset after it), PostgreSQL docs Appendix B.1.
    try row("SELECT '2026-03-08 02:30'::timestamptz, '2026-11-01 01:30'::timestamptz, '2026-10-22T12:00:00Z'::timestamptz", "2026-03-08 03:30:00-04|2026-11-01 01:30:00-05|2026-10-22 08:00:00-04");
    try row("SELECT '2026-03-08 01:00'::timestamptz + interval '1 day', '2026-03-08 01:00'::timestamptz + interval '24 hours'", "2026-03-09 01:00:00-04|2026-03-09 02:00:00-04");
    const fixed = try sql.tzif.parsePosix("<+05>-05");
    try check(!fixed.has_dst and fixed.std_offset == 5 * 3600);
    const posix_west = try sql.tzif.parsePosix("UTC+3");
    try check(posix_west.std_offset == -3 * 3600);
    try check(if (sql.tzif.parsePosix("EST5EDT,M13.1.0,M11.1.0")) |_| false else |_| true);
    db.session = .{};
    // Clocks: unavailable fails with 0A000; a clock gives transaction time.
    try rejects("SELECT now()", error.ClockUnavailable);
    db.session.transaction_us = fakeClock();
    db.session.statement_us = fakeClock();
    db.session.clock = &fakeClock;
    try row("SELECT now(), CURRENT_TIMESTAMP, now() = statement_timestamp(), clock_timestamp(), CURRENT_DATE", "2026-04-20 11:33:20+00|2026-04-20 11:33:20+00|t|2026-04-20 11:33:20+00|2026-04-20");
    db.session = .{};
    // Storage with typmod rounding.
    try db.execute("CREATE TABLE events (id INTEGER PRIMARY KEY, at TIMESTAMPTZ(3), day DATE, span INTERVAL)", &result);
    try db.execute("INSERT INTO events VALUES (1, '2026-10-22 12:00:00.12345Z', '2026-10-22', '1 day 2 hours')", &result);
    try row("SELECT at, day, span FROM events", "2026-10-22 12:00:00.123+00|2026-10-22|1 day 02:00:00");
}

/// Exercise every candidate timestamp year against wide-integer range math.
/// This is independent of the checked-i64 implementation under test.
fn temporalRangeProperties() !void {
    const t = sql.temporal;
    var text_buffer: [96]u8 = undefined;
    const zone: t.Zone = .{};
    var year: i64 = -4713;
    while (year <= 294277) : (year += 1) {
        const day = t.dateOf(year, 12, 31);
        const wide = @as(i128, day) * t.usecs_per_day;
        const valid = wide >= t.min_timestamp and wide < t.end_timestamp;
        const source = try std.fmt.bufPrint(&text_buffer, "{d:0>4}-12-31{s}", .{ @as(u64, @intCast(if (year <= 0) 1 - year else year)), if (year <= 0) " BC" else "" });
        const parsed = t.parseTimestamp(source, .timestamp, &zone, .{});
        const cast = t.dateToTimestamp(@intCast(day));
        if (valid) {
            const expected: i64 = @intCast(wide);
            const actual = parsed catch |err| {
                std.debug.print("range property {s}: {s}\n", .{ source, @errorName(err) });
                return err;
            };
            try check(actual == expected);
            try check(try cast == expected);
            const next = @as(i128, t.dateOf(year + 1, 1, 31)) * t.usecs_per_day;
            const added = t.timestampPlus(expected, .{ .months = 1 });
            if (next >= t.min_timestamp and next < t.end_timestamp) {
                try check(try added == @as(i64, @intCast(next)));
            } else if (added) |_| return error.InvalidSqlAccepted else |err| try check(err == error.DatetimeFieldOverflow);
        } else {
            if (parsed) |_| return error.InvalidSqlAccepted else |err| try check(err == error.DatetimeFieldOverflow);
            if (cast) |_| return error.InvalidSqlAccepted else |err| try check(err == error.DatetimeFieldOverflow);
        }
    }
    const west: t.Zone = .{ .kind = .fixed, .offset = -12 * 3600 };
    if (t.toUtc(&west, 9223372036854775807)) |_| return error.InvalidSqlAccepted else |err| try check(err == error.DatetimeFieldOverflow);
    for ([_]i64{ -9223372036854775808, 9223372036854775807 }) |delta| {
        if (t.datePlusDays(1, delta)) |_| return error.InvalidSqlAccepted else |err| try check(err == error.DatetimeFieldOverflow);
    }
}

/// A minimal TZif v2 file: two types (EST/EDT), two transitions in 2026,
/// footer EST5EDT rule.
fn syntheticZone(out: []u8) []const u8 {
    var at: usize = 0;
    const put = struct {
        fn bytes(buffer: []u8, position: *usize, value: []const u8) void {
            @memcpy(buffer[position.*..][0..value.len], value);
            position.* += value.len;
        }
        fn be32(buffer: []u8, position: *usize, value: u32) void {
            const b = [4]u8{ @truncate(value >> 24), @truncate(value >> 16), @truncate(value >> 8), @truncate(value) };
            bytes(buffer, position, &b);
        }
        fn be64(buffer: []u8, position: *usize, value: i64) void {
            const bits: u64 = @bitCast(value);
            be32(buffer, position, @truncate(bits >> 32));
            be32(buffer, position, @truncate(bits));
        }
    };
    // v1 header with one type and no transitions.
    put.bytes(out, &at, "TZif2");
    put.bytes(out, &at, &([_]u8{0} ** 15));
    for ([_]u32{ 0, 0, 0, 0, 1, 4 }) |count| put.be32(out, &at, count);
    put.be32(out, &at, @bitCast(@as(i32, -18000)));
    put.bytes(out, &at, &.{ 0, 0 });
    put.bytes(out, &at, "EST\x00");
    // v2 header: 2 transitions, 2 types, 8 abbreviation bytes.
    put.bytes(out, &at, "TZif2");
    put.bytes(out, &at, &([_]u8{0} ** 15));
    for ([_]u32{ 0, 0, 0, 2, 2, 8 }) |count| put.be32(out, &at, count);
    put.be64(out, &at, 1772953200); // 2026-03-08 07:00 UTC
    put.be64(out, &at, 1793512800); // 2026-11-01 06:00 UTC
    put.bytes(out, &at, &.{ 1, 0 });
    put.be32(out, &at, @bitCast(@as(i32, -18000)));
    put.bytes(out, &at, &.{ 0, 0 });
    put.be32(out, &at, @bitCast(@as(i32, -14400)));
    put.bytes(out, &at, &.{ 1, 4 });
    put.bytes(out, &at, "EST\x00EDT\x00");
    put.bytes(out, &at, "\nEST5EDT,M3.2.0,M11.1.0\n");
    return out[0..at];
}

fn tzif() !void {
    var buffer: [512]u8 = undefined;
    const bytes = syntheticZone(&buffer);
    try sql.tzif.validate(bytes);
    db.session = .{ .zone = .{ .kind = .tzif, .bytes = bytes } };
    try row("SELECT '2026-03-08 02:30'::timestamptz, '2026-11-01 01:30'::timestamptz, '2026-07-01T12:00:00Z'::timestamptz, '2026-01-01T12:00:00Z'::timestamptz", "2026-03-08 03:30:00-04|2026-11-01 01:30:00-05|2026-07-01 08:00:00-04|2026-01-01 07:00:00-05");
    // Beyond the last transition the footer rule applies.
    try row("SELECT '2030-07-01T12:00:00Z'::timestamptz, '2030-12-01T12:00:00Z'::timestamptz", "2030-07-01 08:00:00-04|2030-12-01 07:00:00-05");
    try row("SELECT '2026-07-01 12:00'::timestamp AT TIME ZONE 'UTC'", "2026-07-01 08:00:00-04");
    db.session = .{};
    // Corruptions fail closed.
    var broken: [512]u8 = undefined;
    @memcpy(broken[0..bytes.len], bytes);
    broken[0] = 'X';
    try check(if (sql.tzif.validate(broken[0..bytes.len])) |_| false else |_| true);
    @memcpy(broken[0..bytes.len], bytes);
    broken[4] = '1';
    try check(if (sql.tzif.validate(broken[0..bytes.len])) |_| false else |_| true);
    try check(if (sql.tzif.validate(bytes[0 .. bytes.len - 30])) |_| false else |_| true);
    for (0..bytes.len) |index| {
        // Every truncation is rejected or still structurally valid; never a crash.
        _ = sql.tzif.validate(bytes[0..index]) catch {};
        assertions += 1;
    }
}

fn json() !void {
    try row("SELECT '{\"b\": 1, \"a\": [1, 2.50, {\"c\": null}], \"aa\": \"x\", \"a\": true}'::jsonb, '{\"b\":1,\"a\":2,\"a\":3}'::json", "{\"a\": true, \"b\": 1, \"aa\": \"x\"}|{\"b\":1,\"a\":2,\"a\":3}");
    try row("SELECT '{\"kind\":\"event\"}'::jsonb ->> 'kind', '{\"a\":{\"b\":[10,20,30]}}'::jsonb -> 'a' -> 'b' -> -1, '[1,2,3]'::jsonb -> 5, '{\"a\":1}'::jsonb -> 'z'", "event|30|NULL|NULL");
    try row("SELECT 'null'::jsonb IS NULL, '{\"a\":null}'::jsonb ->> 'a' IS NULL, '{\"a\":null}'::jsonb -> 'a'", "f|t|null");
    try row("SELECT '\"\\u00e9\"'::jsonb, '\"\\ud83d\\ude00\"'::jsonb, '\"\\u00e9\"'::json, '\"a\\tb\\\"c\\\\d\\u0001\"'::jsonb", "\"\u{e9}\"|\"\u{1f600}\"|\"\\u00e9\"|\"a\\tb\\\"c\\\\d\\u0001\"");
    try row("SELECT '1.0'::jsonb, '1e2'::jsonb, '-0'::jsonb, '1.50E-3'::jsonb, '[]'::jsonb, '{}'::jsonb, ' [ 1 , \"x\" ] '::jsonb", "1.0|100|0|0.00150|[]|{}|[1, \"x\"]");
    try row("SELECT '{\"a\":1,\"b\":{\"c\":2}}'::jsonb @> '{\"b\":{\"c\":2}}', '{\"a\":1}'::jsonb <@ '{\"a\":1,\"b\":2}', '{\"a\":1,\"b\":2}'::jsonb ? 'b', '[\"x\",\"y\"]'::jsonb ? 'y', '[1,[2,3]]'::jsonb @> '[[3]]', '[1,2]'::jsonb @> '1', '1'::jsonb @> '[1]'", "t|t|t|t|t|t|f");
    try row("SELECT '{\"a\":{\"b\":[\"x\",\"y\"]}}'::jsonb #> '{a,b,1}', '{\"a\":{\"b\":[\"x\",\"y\"]}}'::jsonb #>> '{a,b,0}', '{\"a\":1}'::jsonb #> '{}', '{\"a\":1}'::jsonb #> '{a,z}'", "\"y\"|x|{\"a\": 1}|NULL");
    try row("SELECT '{\"a\":1,\"b\":2}'::jsonb = '{\"b\":2,\"a\":1}'::jsonb, '1'::jsonb = '1.0'::jsonb, '[1,2]'::jsonb < '[1,3]'::jsonb, '[]'::jsonb < 'null'::jsonb, 'true'::jsonb < '[1]'::jsonb", "t|t|t|t|t");
    try row("SELECT jsonb_typeof('{}'), jsonb_typeof('[]'), jsonb_typeof('1'), jsonb_typeof('\"s\"'), jsonb_typeof('true'), jsonb_typeof('null'), jsonb_array_length('[1,2,3]')", "object|array|number|string|boolean|null|3");
    try rejects("SELECT '\"\\u0000\"'::jsonb", error.UntranslatableCharacter);
    try rejects("SELECT '{\"a\":}'::jsonb", error.InvalidTextRepresentation);
    try rejects("SELECT '[1,2'::json", error.InvalidTextRepresentation);
    try rejects("SELECT '\"\\ud83d\"'::jsonb", error.InvalidTextRepresentation);
    try rejects("SELECT jsonb_array_length('{}')", error.InvalidParameterValue);
    try rejects("SELECT '{\"a\":1}' -> 'a'", error.AmbiguousFunction);
    try rejects("SELECT '{\"a\":1}'::json = '{\"a\":1}'::json", error.UndefinedFunction);
    try rejects("SELECT '1'::jsonb + 1", error.UndefinedFunction);
    var deep: [200]u8 = undefined;
    @memset(deep[0..70], '[');
    @memset(deep[70..140], ']');
    var source: [256]u8 = undefined;
    const statement = try std.fmt.bufPrint(&source, "SELECT '{s}'::json", .{deep[0..140]});
    try rejects(statement, error.StatementTooComplex);
    // Canonical binary validation (change-record replay).
    try db.execute("SELECT '{\"b\":[1,\"x\"],\"a\":null}'::jsonb", &result);
    const canonical = result.row(0)[0].jsonb.slice();
    try check(validJsonb(canonical));
    var flipped: [256]u8 = undefined;
    @memcpy(flipped[0..canonical.len], canonical);
    flipped[3] +%= 1;
    try check(!validJsonb(flipped[0..canonical.len]));
    try check(!validJsonb(canonical[0 .. canonical.len - 1]));
}

/// Replays a change record carrying `bytes` as a JSONB value (exercises
/// the replay validator).
fn validJsonb(bytes: []const u8) bool {
    return replayAccepts(bytes);
}

fn replayAccepts(bytes: []const u8) bool {
    var source: DB = .{};
    var r: DB.Result = .{};
    var record: [1024]u8 = undefined;
    var used: usize = 0;
    source.execute("CREATE TABLE j (id INTEGER PRIMARY KEY, doc JSONB)", &r) catch return false;
    source.executeChanges("INSERT INTO j VALUES (1, '{}')", &r, &record, &used, null, null) catch return false;
    // Patch the encoded document with `bytes` (same layout: tag 11, len, bytes).
    var patched: [1024]u8 = undefined;
    const marker = std.mem.lastIndexOfScalar(u8, record[0..used], 11) orelse return false;
    @memcpy(patched[0..marker], record[0..marker]);
    patched[marker] = 11;
    std.mem.writeInt(u32, patched[marker + 1 ..][0..4], @intCast(bytes.len), .little);
    @memcpy(patched[marker + 5 ..][0..bytes.len], bytes);
    const length = marker + 5 + bytes.len;
    var fresh: DB = .{};
    var create_record: [1024]u8 = undefined;
    var create_used: usize = 0;
    fresh.executeChanges("CREATE TABLE j (id INTEGER PRIMARY KEY, doc JSONB)", &r, &create_record, &create_used, null, null) catch return false;
    var replica: DB = .{};
    replica.applyChangeRecord(create_record[0..create_used], &scratch) catch return false;
    if (replica.applyChangeRecord(patched[0..length], &scratch)) |_| return true else |_| return false;
}

fn changeLog() !void {
    var primary: DB = .{};
    var replica: DB = .{};
    var r: DB.Result = .{};
    var record: [4096]u8 = undefined;
    const statements = [_][]const u8{
        "CREATE TABLE every (id SMALLINT PRIMARY KEY, n NUMERIC(10,3), f REAL, d DOUBLE PRECISION, t TIMESTAMPTZ(2), i INTERVAL, j JSONB, x JSON)",
        "INSERT INTO every VALUES (1, 12.3456, 1.5, 0.1, '2026-10-22 12:00:00.129Z', '1 mon 2 days 03:00', '{\"k\":[1,2.0]}', '{\"raw\" : 1}')",
        "INSERT INTO every VALUES (2, 'NaN', 'Infinity', '-0', 'infinity', '-1 day', 'null', '[]')",
        "UPDATE every SET n = n * 2 WHERE id = 1",
    };
    for (statements) |source| {
        var used: usize = 0;
        try primary.executeChanges(source, &r, &record, &used, null, null);
        try replica.applyChangeRecord(record[0..used], &scratch);
    }
    try primary.execute("SELECT * FROM every ORDER BY id", &result);
    var expected: DB.Result = .{};
    expected.copyFrom(&result);
    try replica.execute("SELECT * FROM every ORDER BY id", &result);
    try check(result.row_count == 2 and result.column_count == 8);
    for (0..2) |index| for (0..8) |column| {
        const a = &expected.row(index)[column];
        const b = &result.row(index)[column];
        try check(std.meta.activeTag(a.*) == std.meta.activeTag(b.*) and DB.compareCells(a, b) == 0);
    };
    try check(result.column_typmods[1] == ((10 << 16) | 3) + 4 and result.column_typmods[4] == 2);
    var buffer: [Io.format_bytes]u8 = undefined;
    try check(std.mem.eql(u8, try Io.format(&result.row(0)[1], false, &db.session, &buffer), "24.692"));
    try check(std.mem.eql(u8, try Io.format(&result.row(0)[4], false, &db.session, &buffer), "2026-10-22 12:00:00.13+00"));
    try check(std.mem.eql(u8, try Io.format(&result.row(0)[7], false, &db.session, &buffer), "{\"raw\" : 1}"));
}

/// A statement fails with `wanted` and PostgreSQL's message text.
fn rejectsWith(source: []const u8, wanted: anyerror, message: []const u8) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| {
        const actual = if (db.messages.describes(err)) db.messages.text(.message) else "";
        if (err != wanted or !std.mem.eql(u8, actual, message)) std.debug.print("{s}: {s} \"{s}\"\n", .{ source, @errorName(err), actual });
        try check(err == wanted);
        try check(std.mem.eql(u8, actual, message));
    }
}

/// Types lane (regression round 2): bit strings, bytea accessors, float
/// specials, hash functions, parse_ident, unistr, scan.l junk messages and
/// the PostgreSQL error texts of the integer, float and money types.
/// Expected values follow PostgreSQL 18 (src/test/regress expected output).
fn typesLane() !void {
    // varbit.c functions and operators.
    try row("SELECT B'1010' & B'1100', B'1010' | B'1100', B'1010' # B'1100', ~B'1010'", "1000|1110|0110|0101");
    try row("SELECT B'1010' << 1, B'1010' >> 2, B'10' || B'011', B'1010' << -1", "0100|0010|10011|0101");
    try row("SELECT length(B'10101'), octet_length(B'101010101'), bit_length(B'101'), bit_count(B'1101')", "5|2|3|3");
    try row("SELECT substring(B'0101011' from 2 for 3), position(B'11' in B'0101011'), overlay(B'010101' placing B'11' from 2)", "101|6|011101");
    try row("SELECT get_bit(B'0101', 1), set_bit(B'0101', 0, 1), x'1F', X'a'", "1|1101|00011111|1010");
    try check(std.mem.eql(u8, result.column_names[2].slice(), "?column?"));
    try rejectsWith("SELECT B'10' & B'101'", error.StringDataLengthMismatch, "cannot AND bit strings of different sizes");
    try rejectsWith("SELECT get_bit(B'0101', 10)", error.ArraySubscriptError, "bit index 10 out of valid range (0..3)");
    try rejectsWith("SELECT SUBSTRING('01010101'::varbit FROM -10 FOR -2147483646)", error.SubstringError, "negative substring length not allowed");
    try rejectsWith("SELECT x' 0'", error.InvalidTextRepresentation, "\" \" is not a valid hexadecimal digit");
    // bytea accessors.
    try row("SELECT get_bit('\\x01'::bytea, 0), set_bit('\\x00'::bytea, 0, 1), get_byte('\\x1234'::bytea, 1), set_byte('\\x1234'::bytea, 0, 255)", "1|\\x01|52|\\xff34");
    try row("SELECT reverse('\\xabcd'::bytea), position('\\x22'::bytea in '\\x1122'::bytea), substr('\\x112233'::bytea, 2), btrim('\\x0011220000'::bytea, '\\x00'::bytea)", "\\xcdab|2|\\x2233|\\x1122");
    try row("SELECT to_bin(-1234), to_oct(-1234::bigint), crc32(''), crc32('The quick brown fox jumps over the lazy dog.'), crc32c('The quick brown fox jumps over the lazy dog.')", "11111111111111111111101100101110|1777777777777777775456|0|1368401385|419469235");
    // float.c specials and operators.
    try row("SELECT float4send(1.5::float4), float8send(-2.5::float8), 2 ^ 3, |/ 16, @ -5", "\\x3fc00000|\\xc004000000000000|8|4|5");
    try row("SELECT erf(0.5), erfc(0.5), gamma(5), gamma(0.5)", "0.5204998778130465|0.4795001221869535|24|1.772453850905516");
    try rejectsWith("SELECT gamma(0::float8)", error.NumericValueOutOfRange, "value out of range: overflow");
    try rejectsWith("SELECT lgamma(-2::float8)", error.NumericValueOutOfRange, "value out of range: overflow");
    try rejectsWith("SELECT 1e300::float8 * 1e300::float8", error.NumericValueOutOfRange, "value out of range: overflow");
    try row("SELECT 'NaN'::float8 / 0", "NaN");
    // Integer, money and width_bucket messages.
    try rejectsWith("SELECT 1::int2 + 32767::int2", error.NumericValueOutOfRange, "smallint out of range");
    try rejectsWith("SELECT '92233720368547758.07'::money + '0.01'::money", error.NumericValueOutOfRange, "money out of range");
    try rejectsWith("SELECT width_bucket(5.0, 3.0, 4.0, 0)", error.InvalidArgumentForWidthBucket, "count must be greater than zero");
    try row("SELECT cash_words('123.45'::money), cashlarger(1::money, 2::money), booleq(true, false)", "One hundred twenty three dollars and forty five cents|$2.00|f");
    // Hash functions: the standard hash is the low half of the seed-0 extended one.
    try row("SELECT hashint4(1) = hashint8(1), hashint4extended(1, 0)::bit(32)::int4 = hashint4(1), hashint4extended(1, 1) <> hashint4extended(1, 0), hash_numeric(0)", "t|t|t|-1");
    try rejectsWith("SELECT hash_array('{101}'::varbit[])", error.UndefinedFunction, "could not identify a hash function for type bit varying");
    // parse_ident, unistr, function-style casts, VARIADIC concat, format().
    try row("SELECT parse_ident('Schemax.Tabley'), parse_ident('\"SchemaX\".\"TableY\"'), parse_ident('foo.boo[]', strict => false)", "{schemax,tabley}|{SchemaX,TableY}|{foo,boo}");
    try rejectsWith("SELECT parse_ident('.foo')", error.InvalidParameterValue, "string is not a valid identifier: \".foo\"");
    try row("SELECT unistr('d\\u0061t\\U000000610'), float8(5::int8), int4(4.7::numeric), concat_ws(',', variadic array[1,2,3])", "data0|5|5|1,2,3");
    try check(std.mem.eql(u8, result.column_names[1].slice(), "float8"));
    try row("SELECT format('%1$s %12$s', 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12)", "1 12");
    try rejectsWith("SELECT unistr('wrong: \\db99')", error.Syntax, "invalid Unicode surrogate pair");
    // scan.l junk and fail tokens.
    try rejectsWith("SELECT 123abc", error.Syntax, "trailing junk after numeric literal at or near \"123abc\"");
    try rejectsWith("SELECT 0.0e+a", error.Syntax, "trailing junk after numeric literal at or near \"0.0e+\"");
    try rejectsWith("SELECT 0x", error.Syntax, "invalid hexadecimal integer at or near \"0x\"");
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("failed: {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(true);
}

/// `source` fails with PostgreSQL's message and, when given, DETAIL / HINT.

fn says(source: []const u8, message: []const u8, detail: ?[]const u8, hint: ?[]const u8) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| {
        const described = db.messages.describes(err);
        for ([_]?[]const u8{ message, detail, hint }, 0..) |text, field| {
            const want = text orelse continue;
            const got = if (!described) "" else switch (field) {
                0 => db.messages.text(.message),
                1 => db.messages.text(.detail),
                else => db.messages.text(.hint),
            };
            if (!std.mem.eql(u8, got, want)) std.debug.print("{s}: {s} field {d} \"{s}\", expected \"{s}\"\n", .{ source, @errorName(err), field, got, want });
            try check(std.mem.eql(u8, got, want));
        }
    }
}

/// Types lane, second part (regression round 2 follow-up): array input
/// and function messages, LIKE ANY / ALL, regular expression and string
/// escape messages, bytea <-> integer casts, inet messages, record input
/// and comparison, range functions and messages, pg_lsn(numeric),
/// time + time, jsonb_hash and hashenum. Texts follow PostgreSQL 18's
/// src/test/regress expected output.
fn typesLaneFollowUp() !void {
    // arrays (array_in, arrayfuncs.c, array_userfuncs.c).
    try says("SELECT '{1,2'::int[]", "malformed array literal: \"{1,2\"", "Unexpected end of input.", null);
    try says("SELECT array_fill(1, array[2,2], array[1])", "wrong number of array subscripts", "Low bound array has different size than dimensions array.", null);
    try says("SELECT trim_array(array[1,2,3], 5)", "number of elements to trim must be between 0 and 3", null, null);
    try says("SELECT array_sample(array[1,2,3], 5)", "sample size must be between 0 and 3", null, null);
    try says("SELECT array[]", "cannot determine type of empty array", null, "Explicitly cast to the desired type, for example ARRAY[]::integer[].");
    try row("SELECT 'abc' LIKE ANY (array['a%','x']), 'abc' NOT LIKE ALL (array['a%','x']), 'abc' LIKE ALL (array['a%','%c'])", "t|f|t");
    // regular expressions (regerror texts, regexp.c parameters).
    try says("SELECT regexp_match('abc', 'b', 'g')", "regexp_match() does not support the \"global\" option", null, "Use the regexp_matches function instead.");
    try says("SELECT regexp_replace('abc', '(', 'x')", "invalid regular expression: parentheses () not balanced", null, null);
    try says("SELECT regexp_count('abc', 'b', 0)", "invalid value for parameter \"start\": 0", null, null);
    try says("SELECT 'ab' SIMILAR TO 'a' ESCAPE 'xx'", "invalid escape string", null, "Escape string must be empty or one character.");
    // string escapes and string functions.
    try says("SELECT U&'\\D800'", "invalid Unicode surrogate pair", null, null);
    try says("SELECT E'\\u00'", "invalid Unicode escape", null, "Unicode escapes must be \\uXXXX or \\UXXXXXXXX.");
    try says("SELECT chr(0)", "null character not permitted", null, null);
    try says("SELECT split_part('a,b', ',', 0)", "field position must not be zero", null, null);
    try row("SELECT '\\x0102'::bytea::int2, 258::int4::bytea, '\\x0000000000000101'::bytea::int8", "258|\\x00000102|257");
    try says("SELECT '\\x010203'::bytea::int2", "smallint out of range", null, null);
    // inet / cidr (network.c).
    try says("SELECT set_masklen('1.2.3.4'::inet, 33)", "invalid mask length: 33", null, null);
    try says("SELECT inet_merge('1.2.3.4'::inet, '::1'::inet)", "cannot merge addresses from different families", null, null);
    try says("SELECT '1.2.3.4'::inet & '::1'::inet", "cannot AND inet values of different sizes", null, null);
    try says("SELECT '255.255.255.255'::inet + 1", "result is out of range", null, null);
    // records (rowtypes.c).
    try exec("CREATE TYPE r2_pair AS (a int, b text)");
    try exec("CREATE TYPE r2_ints AS (a int, b int)");
    try exec("CREATE TYPE r2_one AS (a int)");
    try says("SELECT '(1)'::r2_pair", "malformed record literal: \"(1)\"", "Too few columns.", null);
    try says("SELECT '(1,x,)'::r2_pair", "malformed record literal: \"(1,x,)\"", "Too many columns.", null);
    try says("SELECT '[]'::r2_pair", "malformed record literal: \"[]\"", "Missing left parenthesis.", null);
    try says("SELECT '(1,x) /'::r2_pair", "malformed record literal: \"(1,x) /\"", "Junk after right parenthesis.", null);
    try says("SELECT row(1, 2)::r2_ints < row(1, 'abc')::r2_pair", "cannot compare dissimilar column types integer and text at record column 2", null, null);
    try says("SELECT row(1, 2)::r2_ints <> row(1)::r2_one", "cannot compare record types with different numbers of columns", null, null);
    try says("SELECT ROW() = ROW()", "cannot compare rows of zero length", null, null);
    // ranges (rangetypes.c).
    try row("SELECT range_contains(int4range(1,5), int4range(2,3)), range_adjacent(int4range(1,2), int4range(2,3)), range_minus(int4range(1,10), int4range(5,20)), range_contains_elem(int4range(1,5), 3)", "t|t|[1,5)|t");
    try says("SELECT numrange(1.0, 2.0) + numrange(2.5, 3.0)", "result of range union would not be contiguous", null, null);
    try says("SELECT int4range(1, 10) - int4range(4, 5)", "result of range difference would not be contiguous", null, null);
    try says("SELECT int4range(2, 1)", "range lower bound must be less than or equal to range upper bound", null, null);
    try says("SELECT int4range(1, 2, 'xx')", "invalid range bound flags", null, "Valid values are \"[]\", \"[)\", \"(]\", and \"()\".");
    // pg_lsn(numeric) and pg_lsn('...').
    try row("SELECT pg_lsn(23783416::numeric), pg_lsn(18446744073709551615::numeric), pg_lsn('0/16AE7F8')", "0/16AE7F8|FFFFFFFF/FFFFFFFF|0/16AE7F8");
    try says("SELECT pg_lsn(-1::numeric)", "pg_lsn out of range", null, null);
    try says("SELECT pg_lsn('NaN'::numeric)", "cannot convert NaN to pg_lsn", null, null);
    // time + time is ambiguous (oper_select_candidate).
    try says("SELECT time '01:00' + time '00:01'", "operator is not unique: time without time zone + time without time zone", null, "Could not choose a best candidate operator. You might need to add explicit type casts.");
    // jsonb_hash folds the jsonb iterator's tokens as PostgreSQL does.
    try row("SELECT jsonb_hash('null'), jsonb_hash('true'), jsonb_hash('{}'), jsonb_hash('[]')", "-2147483647|-2147483646|0|0");
    try row("SELECT jsonb_hash('[1, \"x\", {\"k\": null}]')::bit(32) = jsonb_hash_extended('[1, \"x\", {\"k\": null}]', 0)::bit(32), jsonb_hash_extended('{\"a\": 1}', 0) = jsonb_hash_extended('{\"a\": 1}', 1)", "t|f");

    // hashenum hashes the label's pg_enum OID; VALUES reads untyped labels.
    try exec("CREATE TYPE r2_mood AS ENUM ('sad', 'ok')");
    try row("SELECT hashenum('ok'::r2_mood) = hashoid((SELECT oid FROM pg_enum WHERE enumlabel = 'ok'))", "t");
    try row("SELECT string_agg(v::text, ',') FROM (VALUES ('sad'), ('ok'::r2_mood)) x(v)", "sad,ok");
    // Temporal ranges (timestamp.c, date.c) and casts without a pathway.
    try says("SELECT -('-2147483648 months'::interval)", "interval out of range", null, null);
    try says("SELECT '3000000 months'::interval * 1000", "interval out of range", null, null);
    try says("SELECT timestamp '294276-12-31 23:59:59' - timestamp '1999-12-23 19:59:04.224192'", "interval out of range", null, null);
    try says("SELECT timestamp '2000-01-01' - interval '2483590 days'", "timestamp out of range", null, null);
    try says("SELECT '2202020-10-05'::date::timestamp", "date out of range for timestamp", null, null);
    try says("SELECT date_bin('infinity', timestamp '2001-02-16 20:38:40', timestamp '2001-02-16 20:05:00')", "timestamps cannot be binned into infinite intervals", null, null);
    try says("SELECT date_bin('5 months'::interval, timestamp '2020-02-01 01:01:01', timestamp '2001-01-01')", "timestamps cannot be binned into intervals containing months or years", null, null);
    try says("SELECT date_bin('0 days'::interval, timestamp '1970-01-01 01:00:00', timestamp '1970-01-01 00:00:00')", "stride must be greater than zero", null, null);
    try says("SELECT date_bin('15 minutes'::interval, timestamp '294276-12-30', timestamp '4000-12-20 BC')", "interval out of range", null, null);
    try says("SELECT timezone('infinity'::interval, '1995-08-06 12:12:12'::timestamp)", "interval time zone \"infinity\" must be finite", null, null);
    try says("SELECT timezone('1 day'::interval, '1995-08-06 12:12:12'::timestamp)", "interval time zone \"1 day\" must not include months or days", null, null);
    try says("SELECT '-infinity'::interval::time", "cannot convert infinite interval to time", null, null);
    try says("SELECT CAST(interval '02:03' AS time with time zone)", "cannot cast type interval to time with time zone", null, null);
    try says("SELECT 1::int4::point", "cannot cast type integer to point", null, null);
    try typesLaneRound3();
    try typesLaneRound4();
}

/// Round 3 (types lane): pg_convert, int2vector / oidvector, row pattern
/// operators, date - time, interval epoch, standard_conforming_strings.
fn typesLaneRound3() !void {
    // convert_to / convert_from / convert (mbutils.c).
    try row("SELECT convert_to('a\u{e9}', 'LATIN1'), convert_from('\\x61e9', 'LATIN1'), convert_from('\\xc2b0', 'UTF8'), length(convert_to('a\u{e9}', 'UTF8'))", "\\x61e9|a\u{e9}|\u{b0}|3");
    try row("SELECT convert('ABC'::bytea, 'EUC_JP', 'UTF8'), convert('ABC'::bytea, 'WIN1251', 'KOI8R'), octet_length('\\x0102'::bytea), bit_length('\\x0102'::bytea)", "\\x414243|\\x414243|2|16");
    try says("SELECT convert_to('\u{20ac}', 'LATIN1')", "character with byte sequence 0xe2 0x82 0xac in encoding \"UTF8\" has no equivalent in encoding \"LATIN1\"", null, null);
    try says("SELECT convert_from('\\xc328', 'UTF8')", "invalid byte sequence for encoding \"UTF8\": 0xc3 0x28", null, null);
    try says("SELECT convert_from('\\x00', 'LATIN1')", "invalid byte sequence for encoding \"LATIN1\": 0x00", null, null);
    try says("SELECT convert('ABC'::bytea, 'LATIN1', 'LATIN2')", "default conversion function for encoding \"LATIN1\" to \"LATIN2\" does not exist", null, null);
    try says("SELECT convert_to('a', 'nonsense')", "invalid destination encoding name \"nonsense\"", null, null);
    try says("SELECT convert_from('a', 'nonsense')", "invalid source encoding name \"nonsense\"", null, null);
    // int2vector / oidvector (int.c, oid.c).
    try row("SELECT ' 1 2  3'::int2vector, '1 2 4'::oidvector, pg_typeof('1'::oidvector), ('1 2 3'::int2vector)[0], array[5,6]::int2vector", "1 2 3|1 2 4|oidvector|1|5 6");
    try row("SELECT pg_input_is_valid(' 1 3  5 ', 'int2vector'), pg_input_is_valid('01 01XYZ', 'oidvector'), pg_input_is_valid('01 9999999999', 'oidvector')", "t|f|f");
    try says("SELECT '1 asdf'::int2vector", "invalid input syntax for type smallint: \"asdf\"", null, null);
    try says("SELECT '50000'::int2vector", "value \"50000\" is out of range for type smallint", null, null);
    try says("SELECT array[]::oidvector", "array is not a valid oidvector", null, null);
    // pattern and LIKE operators, row comparisons (rowtypes.c).
    try row("SELECT 'a' ~<~ 'b', 'B' ~<~ 'a', 'ab  '::char(4) ~<=~ 'ab'::char(2), 'abc' ~~ 'a%', 'abc' !~~* 'A%'", "t|t|t|t|f");
    try row("SELECT ROW('ABC','DEF') ~<=~ ROW('DEF','ABC'), ROW('ABC','DEF') ~>=~ ROW('DEF','ABC')", "t|f");
    try says("SELECT ROW('ABC','DEF') ~~ ROW('DEF','ABC')", "could not determine interpretation of row comparison operator ~~", null, "Row comparison operators must be associated with btree operator families.");
    try exec("CREATE TYPE r3_point AS (a int, b point)");
    try says("SELECT row(1, '(1,2)')::r3_point < row(1, '(1,3)')::r3_point", "could not identify a comparison function for type point", null, null);
    try says("SELECT row(1, '(1,2)')::r3_point <> row(1, '(1,3)')::r3_point", "could not identify an equality operator for type point", null, null);
    try row("SELECT row(2, '(1,2)')::r3_point <> row(1, '(1,3)')::r3_point", "t");
    // The contract database holds three tables: the earlier sections' go.
    try exec("DROP TABLE IF EXISTS amounts, small, events");
    try exec("CREATE TABLE r3_name (first text, last text)");

    try exec("CREATE TABLE r3_people (fn r3_name, bd date)");
    try says("ALTER TABLE r3_name ADD COLUMN suffix text DEFAULT ''", "cannot alter table \"r3_name\" because column \"r3_people.fn\" uses its row type", null, null);
    // date - time, interval units (timestamp.c).
    try row("SELECT date '1991-02-03' - time '04:05:06', pg_typeof(date '1991-02-03' - time '04:05:06')", "1991-02-02 19:54:54|timestamp without time zone");
    try says("SELECT date_trunc('week', interval '1 month')", "unit \"week\" not supported for type interval", "Months usually have fractional weeks.", null);
    try row("SELECT extract(epoch from interval '1000000000 days'), extract(epoch from interval '1 day 2 us')", "86400000000000.000000|86400.000002");
    // The builtin provider's C.UTF-8 (pg_c_utf8; pg_locale_builtin.c).
    try says("CREATE COLLATION r3_bad (provider = builtin, locale = 'C_UTF8')", "invalid locale name \"C_UTF8\" for builtin provider", null, null);
    try exec("CREATE COLLATION r3_c_utf8 (provider = builtin, locale = 'C.UTF8')");
    try row("SELECT colllocale, collprovider FROM pg_collation WHERE collname = 'r3_c_utf8'", "C.UTF-8|b");
    try row("SELECT initcap(U&'\\039B\\03BB 1a \\FF11a' COLLATE pg_c_utf8), initcap(U&'\\039B\\03BB 1a \\FF11a'), lower(U&'\\023A' COLLATE r3_c_utf8)", "\u{39b}\u{3bb} 1a \u{ff11}A|\u{39b}\u{3bb} 1a \u{ff11}a|\u{2c65}");
    try row("SELECT casefold(U&'Ab \\0130 \\1E9E \\03A3\\03C3\\03C2' COLLATE pg_c_utf8), lower(U&'\\0391\\03A3' COLLATE pg_c_utf8), 'b' < 'B' COLLATE pg_c_utf8", "ab \u{130} \u{df} \u{3c3}\u{3c3}\u{3c3}|\u{3b1}\u{3c3}|f");
    // standard_conforming_strings = off (scan.l).

    db.session.nonstandard_strings = true;
    defer db.session.nonstandard_strings = false;
    try row("SELECT 'a\\\\b', 'c\\'d', 'x\\ty', E'\\\\'", "a\\b|c'd|x\ty|\\");
    try says("SELECT U&'d\\0061t'", "unsafe use of string constant with Unicode escapes", "String constants with Unicode escapes cannot be used when \"standard_conforming_strings\" is off.", null);
    try row("SELECT 'tricky' AS U&\"\\\" UESCAPE '!'", "tricky");
}

/// Types lane, fourth part: ADD COLUMN ... DEFAULT NULL on a table whose
/// row type is stored (the stored values read the new field as NULL), and
/// the `~~` operator taking no ESCAPE clause.
fn typesLaneRound4() !void {
    try exec("DROP TABLE r3_people");
    try exec("DROP TABLE r3_name");
    try exec("CREATE TABLE r4_name (first text, last text)");
    try exec("CREATE TABLE r4_people (fn r4_name, bd date)");
    try exec("INSERT INTO r4_people VALUES ('(Joe,Blow)', '1984-01-10')");
    try exec("ALTER TABLE r4_name ADD COLUMN suffix text DEFAULT NULL");
    try row("SELECT fn, (fn).suffix IS NULL, (fn).last FROM r4_people", "(Joe,Blow,)|t|Blow");
    try row("SELECT fn = '(Joe,Blow,)'::r4_name, fn < '(Joe,Blow,Jr)'::r4_name, fn IS NOT DISTINCT FROM ROW('Joe', 'Blow', NULL)::r4_name FROM r4_people", "t|f|t");
    try exec("INSERT INTO r4_people VALUES ('(Joe,Blow,)', '1984-01-11')");
    try row("SELECT count(DISTINCT fn), count(*) FROM r4_people", "1|2");
    try exec("UPDATE r4_people SET fn.suffix = 'Jr' WHERE bd = '1984-01-10'");
    try row("SELECT fn FROM r4_people WHERE bd = '1984-01-10'", "(Joe,Blow,Jr)");
    try says("ALTER TABLE r4_name ADD COLUMN x int DEFAULT 1", "cannot alter table \"r4_name\" because column \"r4_people.fn\" uses its row type", null, null);
    try exec("DROP TABLE r4_people");
    try exec("DROP TABLE r4_name");
    // `~~` is an operator: an ESCAPE after it is a syntax error there.
    try says("SELECT 'abc' ~~ 'a%' ESCAPE 'x'", "syntax error at or near \"ESCAPE\"", null, null);
    try says("SELECT 'abc' !~~* 'a%' escape 'x'", "syntax error at or near \"escape\"", null, null);
    try row("SELECT 'abc' ~~ 'a%', 'abc' LIKE 'a!%' ESCAPE '!', 'a%' ~~ 'a\\%'", "t|f|t");
    // The builtin provider's PG_UNICODE_FAST (pg_unicode_fast): full case
    // mapping, title case, Final_Sigma, full case folding and Unicode
    // classes (collate.utf8 regression texts).
    try says("CREATE COLLATION r4_bad (provider = builtin, locale = 'unicode')", "invalid locale name \"unicode\" for builtin provider", null, null);
    try exec("CREATE COLLATION r4_fast (provider = builtin, locale = 'PG_UNICODE_FAST')");
    try row("SELECT colllocale, collprovider, collencoding FROM pg_collation WHERE collname = 'r4_fast'", "PG_UNICODE_FAST|b|6");
    try row("SELECT oid, colllocale FROM pg_collation WHERE collname = 'pg_unicode_fast'", "812|PG_UNICODE_FAST");
    try row("SELECT lower('\u{e1}bc s\u{df}s \u{df}ss D\u{c9}F' COLLATE pg_unicode_fast), initcap('\u{e1}bc s\u{df}s \u{df}ss D\u{c9}F' COLLATE pg_unicode_fast), upper('\u{e1}bc s\u{df}s \u{df}ss D\u{c9}F' COLLATE r4_fast)", "\u{e1}bc s\u{df}s \u{df}ss d\u{e9}f|\u{c1}bc S\u{df}s Ssss D\u{e9}f|\u{c1}BC SSSS SSSS D\u{c9}F");
    try row("SELECT lower('\u{1c4}xx\u{1c4} \u{1c6}xx\u{1c5} \u{1c5}xx\u{1c6}' COLLATE pg_unicode_fast), initcap('\u{1c4}xx\u{1c4} \u{1c6}xx\u{1c5} \u{1c5}xx\u{1c6}' COLLATE pg_unicode_fast), upper('\u{1c4}xx\u{1c4} \u{1c6}xx\u{1c5} \u{1c5}xx\u{1c6}' COLLATE pg_unicode_fast)", "\u{1c6}xx\u{1c6} \u{1c6}xx\u{1c6} \u{1c6}xx\u{1c6}|\u{1c5}xx\u{1c6} \u{1c5}xx\u{1c6} \u{1c5}xx\u{1c6}|\u{1c4}XX\u{1c4} \u{1c4}XX\u{1c4} \u{1c4}XX\u{1c4}");
    try row("SELECT initcap(U&'\\039B\\03BB 1a \\FF11a' COLLATE pg_unicode_fast), initcap('\u{2c65}\u{23a}' COLLATE pg_unicode_fast), length(convert_to(lower('\u{23a}\u{23a}\u{23a}' COLLATE pg_unicode_fast), 'UTF8')), upper('\u{fb03}' COLLATE pg_unicode_fast)", "\u{39b}\u{3bb} 1a \u{ff11}a|\u{23a}\u{2c65}|9|FFI");
    try row("SELECT lower(U&'\\0391\\03A3' COLLATE pg_unicode_fast), lower(U&'\\0391\\03A3\\0030' COLLATE pg_unicode_fast), lower(U&'\\0391\\0343\\03A3\\0343' COLLATE pg_unicode_fast), lower(U&'\\0391\\0345\\03A3\\0345' COLLATE pg_unicode_fast)", "\u{3b1}\u{3c2}|\u{3b1}\u{3c2}0|\u{3b1}\u{343}\u{3c2}\u{343}|\u{3b1}\u{345}\u{3c2}\u{345}");
    try row("SELECT lower(U&'\\03A3' COLLATE pg_unicode_fast), lower(U&'\\0030\\03A3' COLLATE pg_unicode_fast), lower(U&'\\0391\\03A3\\0391' COLLATE pg_unicode_fast), lower(U&'\\0391\\0343\\03A3\\0343\\0391' COLLATE pg_unicode_fast), lower(U&'\\0300\\03A3' COLLATE pg_unicode_fast)", "\u{3c3}|0\u{3c3}|\u{3b1}\u{3c3}\u{3b1}|\u{3b1}\u{343}\u{3c3}\u{343}\u{3b1}|\u{300}\u{3c3}");
    try row("SELECT casefold(U&'AbCd 123 #$% \\0131iI\\0130 \\1E9E \\00DF \\01C4\\01C5\\01C6 \\03A3\\03C3\\03C2' COLLATE pg_unicode_fast)", "abcd 123 #$% \u{131}iii\u{307} ss ss \u{1c6}\u{1c6}\u{1c6} \u{3c3}\u{3c3}\u{3c3}");
    try row("SELECT '=' !~ '[[:punct:]]' COLLATE pg_unicode_fast, '=' ~ '[[:punct:]]' COLLATE pg_c_utf8, '!' ~ '[[:punct:]]' COLLATE pg_unicode_fast, '\u{d67}' ~ '\\d' COLLATE pg_unicode_fast, '\u{d67}' ~ '\\d' COLLATE pg_c_utf8, regexp_like('\u{d67}', '^[[:alnum:]]$' COLLATE pg_unicode_fast)", "t|t|t|t|f|t");
    try row("SELECT 'x\u{394}b' ~* '[\u{3b3}-\u{3bb}]' COLLATE pg_unicode_fast, 'b' < 'B' COLLATE pg_unicode_fast, 'a' < '\u{e9}' COLLATE r4_fast", "t|f|t");
    try exec("DROP COLLATION r4_fast");
    // EUC_KR and EUC_JP <-> UTF8 over PostgreSQL's conversion maps.
    try row("SELECT POSITION(convert_from('\\xbcf6c7d0', 'EUC_KR') IN convert_from('\\xb0fac7d02c20bcf6c7d02c20b1e2bcfa2c20bbee', 'EUC_KR')), convert_from('\\xb0fac7d0', 'EUC_KR'), convert_to('\u{c218}\u{d559} x', 'EUC_KR')", "5|\u{acfc}\u{d559}|\\xbcf6c7d02078");
    try row("SELECT convert_to('\u{3042}\u{ff71}\u{4e02}', 'EUC_JP'), convert_from('\\xa4a28eb18fb0a1', 'EUC_JP'), convert('\\xa4a2'::bytea, 'EUC_JP', 'UTF8'), convert('\\xe38182'::bytea, 'UTF8', 'EUC_JP')", "\\xa4a28eb18fb0a1|\u{3042}\u{ff71}\u{4e02}|\\xe38182|\\xa4a2");
    try says("SELECT convert_to('\u{c218}\u{ff71}', 'EUC_KR')", "character with byte sequence 0xef 0xbd 0xb1 in encoding \"UTF8\" has no equivalent in encoding \"EUC_KR\"", null, null);
    try says("SELECT convert_to('\u{c218}', 'EUC_JP')", "character with byte sequence 0xec 0x88 0x98 in encoding \"UTF8\" has no equivalent in encoding \"EUC_JP\"", null, null);
    try says("SELECT convert_from('\\xa1a2a1', 'EUC_KR')", "invalid byte sequence for encoding \"EUC_KR\": 0xa1", null, null);
    try says("SELECT convert_from('\\xa4a2a4', 'EUC_JP')", "invalid byte sequence for encoding \"EUC_JP\": 0xa4", null, null);
}






/// A name before a string constant is a typed literal whatever stands
/// between them or opens the string; before anything else it is a column.
fn typedLiteralSpelling() !void {
    try row("SELECT xid '7', xid\n'8', xid /* c */ '9', xid -- c\n'10', xid E'11', xid $$12$$, xid U&'\\0031\\0033'", "7|8|9|10|11|12|13");
    try row("SELECT date /* c */ '2020-01-02', tid E'(1,2)', bpchar $$ab$$", "2020-01-02|(1,2)|ab");
    try row("SELECT xid + 1, tid - 1, v.n FROM (VALUES (4, 5, 6)) v(xid, tid, n)", "5|4|6");
    try row("SELECT xid/2, tid -- c\n - 1 FROM (VALUES (4, 5)) v(xid, tid)", "2|4");
    try rejects("SELECT nosuchtype 'a'", error.UndefinedObject);
    // The identity tables answer as the functions they are built from.
    try row("SELECT concat('a', 1), concat_ws('-', 'a', 'b'), round(1.5), md5('a')", "a1|a-b|2|0cc175b9c0f1b6a831c399e269772661");
}

pub fn main(init: std.process.Init) !void {
    try rounding();
    try numeric();
    try floats();
    try temporals();
    try temporalRangeProperties();
    try tzif();
    try json();
    try changeLog();
    try typesLane();
    try typesLaneFollowUp();
    try typedLiteralSpelling();
    var buffer: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-types\",\"pass\":true,\"assertions\":{d},\"database_bytes\":{d}}}\n", .{ assertions, DB.storageBytes() });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
