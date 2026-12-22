//! to_char / to_timestamp / to_date / to_number (formatting.sig): PostgreSQL
//! formatting.c behavior over caller-owned buffers.
const std = @import("std");
const parts = @import("sql_parts");
const fmt = parts.formatting;
const decode = fmt.decode;
const temporal = fmt.temporal;

var assertions: usize = 0;
var long_numeric: [131080]u8 = undefined;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.DatetimeFormatContract;
}

fn same(bytes: []const u8, len: usize, want: []const u8) !void {
    assertions += 1;
    if (!std.mem.eql(u8, bytes[0..len], want)) {
        std.debug.print("got \"{s}\" want \"{s}\"\n", .{ bytes[0..len], want });
        return error.DatetimeFormatContract;
    }
}

/// Local microseconds of a civil date and time.
fn local(year: i64, mon: i64, mday: i64, hour: i64, min: i64, sec: i64, us: i64) i64 {
    const days = decode.date2j(year, mon, mday) - 2451545;
    return days * 86400000000 + ((hour * 60 + min) * 60 + sec) * 1000000 + us;
}

fn timestampText(template: []const u8, us: i64, gmtoff: i64, tzn: ?[]const u8, want: []const u8) !void {
    var out: [256]u8 = undefined;
    const tm = fmt.timestampTm(us, gmtoff, tzn);
    try same(&out, try fmt.toChar(&tm, false, template, &out, null, null), want);
}

fn intText(value: i64, int8: bool, template: []const u8, want: []const u8) !void {
    var out: [256]u8 = undefined;
    try same(&out, try fmt.intToChar(value, int8, template, &out, null, null), want);
}

fn numericText(value: []const u8, template: []const u8, want: []const u8) !void {
    var out: [256]u8 = undefined;
    try same(&out, try fmt.numericToChar(value, template, &out, null, null), want);
}

fn floatText(value: f64, float4: bool, template: []const u8, want: []const u8) !void {
    var out: [256]u8 = undefined;
    try same(&out, try fmt.floatToChar(value, float4, template, &out, null, null), want);
}

fn numberText(input: []const u8, template: []const u8, want: []const u8) !void {
    var number: fmt.Number = .{};
    try fmt.toNumber(input, template, &number, null, null);
    try same(&number.bytes, number.len, want);
}

pub fn main() !void {
    try legacyOwnership();
    const t = local(1997, 2, 10, 17, 32, 1, 0);
    // Calendar, ISO week and Roman month fields.
    try timestampText("YYYY-MM-DD HH24:MI:SS", t, 0, null, "1997-02-10 17:32:01");
    try timestampText("IYYY IW ID IDDD", t, 0, null, "1997 07 1 043");
    try timestampText("RM rm FMRM", t, 0, null, "II   ii   II");
    try timestampText("FMY,YYY", local(2001, 1, 1, 0, 0, 0, 0), 0, null, "2,001");
    try timestampText("Day DY FMMonth Mon", t, 0, null, "Monday    MON February Feb");
    try timestampText("DDDth HH12 AM \"text\" \\\"q", t, 0, null, "041st 05 PM text \"1");
    try timestampText("CC BC J Q W WW", t, 0, null, "20 AD 2450490 1 2 06");
    try timestampText("US FF3 SSSS", local(2000, 1, 1, 1, 2, 3, 456789), 0, null, "456789 456 3723");
    // Zone fields of a timestamptz.
    try timestampText("TZ tz OF TZH:TZM", t, -28800, "PST", "PST pst -08 -08:00");
    try timestampText("OF FMOF", t, 19800, "+0530", "+05:30 +5:30");
    // Intervals: calendar names are not allowed.
    {
        var out: [64]u8 = undefined;
        const tm = fmt.intervalTm(.{ .months = 14, .days = 3, .us = 3723000000 });
        try same(&out, try fmt.toChar(&tm, true, "YYYY MM DD HH24:MI:SS RM", &out, null, null), "0001 02 03 01:02:03 II  ");
        if (fmt.toChar(&tm, true, "Month", &out, null, null)) |_| return error.ExpectedFailure else |err| try check(err == error.InvalidDatetimeFormat);
    }
    // Output capacity.
    {
        var out: [4]u8 = undefined;
        const tm = fmt.timestampTm(t, 0, null);
        if (fmt.toChar(&tm, false, "YYYY-MM", &out, null, null)) |_| return error.ExpectedCapacity else |err| try check(err == error.TextCapacity);
    }

    // Number templates.
    try intText(-1234, false, "9999", "-1234");
    try intText(1234, false, "99999", "  1234");
    try intText(1234, false, "FM9,999", "1,234");
    try intText(-45, false, "S999", " -45");
    try intText(45, false, "999PR", "  45 ");
    try intText(-45, false, "999PR", " <45>");
    try intText(12, false, "FM999th", "12th");
    try intText(2, false, "9V999999999", " 2000000000");
    try intText(1999, false, "RN", "        MCMXCIX");
    try intText(1999, false, "FMrn", "mcmxcix");
    try intText(123456, true, "9.999EEEE", " 1.235e+05");
    var scratch: [32]u8 = undefined;
    if (fmt.intToChar(3, false, "9V999999999", &scratch, null, null)) |_| return error.ExpectedOverflow else |err| try check(err == error.IntegerOverflow);
    try numericText("-34338492.215397047", "999G999G999D999", " -34,338,492.215");
    try numericText("4.31", "FM9999999.99999", "4.31");
    try numericText("0.5", "9.9", "  .5");
    try numericText("0", "FM9.99", "0.");
    try numericText("1234.5", "99.9", " ##.#");
    try numericText("-0.0001", "9.999EEEE", "-1.000e-04");
    try numericText("NaN", "9.99EEEE", " #.######");
    // numeric_out text longer than any fixed buffer (numeric.sql's
    // to_char(('1.2345e'||exp)::numeric, '9.999EEEE') rows).
    {
        @memset(long_numeric[0..131072], '0');
        @memcpy(long_numeric[0..5], "12345");
        try numericText(long_numeric[0..131072], "9.999EEEE", " 1.235e+131071");
        long_numeric[0] = '-';
        @memcpy(long_numeric[1..6], "12345");
        @memset(long_numeric[6..131073], '0');
        try numericText(long_numeric[0..131073], "9.999EEEE", "-1.235e+131071");
        @memset(long_numeric[0..16384], '0');
        long_numeric[1] = '.';
        @memcpy(long_numeric[16379..16384], "12345");
        try numericText(long_numeric[0..16384], "9.999EEEE", " 1.235e-16378");
    }
    try floatText(0.1, false, "9.999", "  .100");
    try floatText(1234567890123.0, false, "9999999999999999.99", "    1234567890123.00");
    try floatText(-1.5e-10, false, "9.99EEEE", "-1.50e-10");
    try floatText(2.5, true, "FM9", "2");
    if (fmt.describe("99.9.9", null, null)) |_| return error.ExpectedSyntax else |err| try check(err == error.Syntax);
    if (fmt.describe("9EEEE9", null, null)) |_| return error.ExpectedSyntax else |err| try check(err == error.Syntax);

    // to_number.
    try numberText("-34,338,492", "99G999G999", "-34338492");
    try numberText("<564646.654564>", "999999.999999PR", "-564646.654564");
    try numberText("  XIV", "  RN", " 14");
    try numberText("123456", "99999V99", " 123456");
    {
        var number: fmt.Number = .{};
        if (fmt.toNumber("VIX", "RN", &number, null, null)) |_| return error.ExpectedRoman else |err| try check(err == error.InvalidTextRepresentation);
        try fmt.toNumber("123456", "99999V99", &number, null, null);
        try check(number.multi == 2 and number.scale == 0 and number.precision == 7);
        var shifted: [64]u8 = undefined;
        const text = try fmt.shiftDecimal("123456", 2, 16, &shifted);
        try check(std.mem.eql(u8, text, "1234.560000000000000000"));
    }

    // to_timestamp / to_date.
    {
        const zone: temporal.Zone = .{};
        const ctx: decode.Context = .{ .zone = &zone };
        try check(try fmt.toTimestamp("2011-12-18 11:38 +05:20", "YYYY-MM-DD HH12:MI TZH:TZM", &ctx, null, null) == local(2011, 12, 18, 6, 18, 0, 0));
        try check(try fmt.toTimestamp("2011-12-18 11:38 -05", "YYYY-MM-DD HH12:MI TZH", &ctx, null, null) == local(2011, 12, 18, 16, 38, 0, 0));
        try check(try fmt.toTimestamp("2011-12-18 11:38 PST", "YYYY-MM-DD HH12:MI TZ", &ctx, null, null) == local(2011, 12, 18, 19, 38, 0, 0));
        try check(try fmt.toTimestamp("2018-11-02 12:34:56.025", "YYYY-MM-DD HH24:MI:SS.MS", &ctx, null, null) == local(2018, 11, 2, 12, 34, 56, 25000));
        try check(try fmt.toTimestamp("2018-11-02 12:34:56.123456", "YYYY-MM-DD HH24:MI:SS.FF6", &ctx, null, null) == local(2018, 11, 2, 12, 34, 56, 123456));
        if (fmt.toTimestamp("2018-11-02 12:34:56.1234567", "YYYY-MM-DD HH24:MI:SS.FF6", &ctx, null, null)) |_| return error.ExpectedOverflow else |err| try check(err == error.DatetimeFieldOverflow);
        try check(try fmt.toTimestamp("2005527", "IYYYIWID", &ctx, null, null) == local(2006, 1, 1, 0, 0, 0, 0));
        try check(try fmt.toTimestamp("1,582nd VIII 21", "Y,YYYth FMRM DD", &ctx, null, null) == local(1582, 8, 21, 0, 0, 0, 0));
        if (fmt.toTimestamp("  Infinity  ", "FMYYYY", &ctx, null, null)) |_| return error.ExpectedInteger else |err| try check(err == error.InvalidDatetimeFormat);
        if (fmt.toDate("2016-13-10", "YYYY-MM-DD", &ctx, null, null)) |_| return error.ExpectedOverflow else |err| try check(err == error.DatetimeFieldOverflow);
        try check(try fmt.toDate("3 4 21 01", "W MM CC YY", &ctx, null, null) == decode.date2j(2001, 4, 15) - 2451545);
        if (fmt.toTimestamp("2011-12-18 11:38 +16", "YYYY-MM-DD HH12:MI TZH", &ctx, null, null)) |_| return error.ExpectedDisplacement else |err| try check(err == error.InvalidTimeZoneDisplacement);
        if (fmt.toTimestamp("1997 13", "YYYY HH12", &ctx, null, null)) |_| return error.ExpectedClock else |err| try check(err == error.InvalidDatetimeFormat);
        if (fmt.toTimestamp("2000 IW 1", "YYYY \"IW\" IW", &ctx, null, null)) |_| return error.ExpectedMix else |err| try check(err == error.InvalidDatetimeFormat);
    }
    std.debug.print("PASS datetime and number templates: {d} assertions\n", .{assertions});
}

/// The older template renderer (datetime_format.sig) keeps its buffer
/// ownership contract.
fn legacyOwnership() !void {
    const old = parts.datetime_format;

    var bytes:[64]u8=@splat(0xa5);
    const before=bytes;
    if(old.format(0,"YYYY-MM-DD",bytes[0..9])) |_| return error.ExpectedCapacity else |err| try check(err==error.TextCapacity);
    try check(std.mem.eql(u8,&bytes,&before));
    if(old.format(0,"YYYY IYYY",&bytes)) |_| return error.ExpectedUnsupported else |err| try check(err==error.UnsupportedStatement);
    try check(std.mem.eql(u8,&bytes,&before));
    if(old.format(-9223372036854775808,"YYYY",&bytes)) |_| return error.ExpectedRange else |err| try check(err==error.DatetimeFieldOverflow);
    try check(std.mem.eql(u8,&bytes,&before));
    @memcpy(bytes[0..4],"YYYY");const alias_before=bytes;
    if(old.format(0,bytes[0..4],bytes[1..])) |_| return error.ExpectedAlias else |err| try check(err==error.InvalidParameterValue);
    try check(std.mem.eql(u8,&bytes,&alias_before));
    const n=try old.format(0,"YYYY-MM-DD",&bytes);try check(n==10 and std.mem.eql(u8,bytes[0..n],"2000-01-01"));
    }
