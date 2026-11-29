//! INTERVAL input and typmods (Layer 0): a port of PostgreSQL 18's
//! interval_in (datetime.c ParseDateTime, DecodeInterval,
//! DecodeTimeForInterval, DecodeISO8601Interval) and timestamp.c
//! AdjustIntervalForTypmod / intervaltypmodin / intervaltypmodout.
//!
//! Fields are read right to left so a unit word applies to the number
//! before it; a bare number takes its unit from the typmod's range
//! (`INTERVAL '1' YEAR` is one year), `y-m` is years-months, `d h:m:s`
//! takes days before a time, every unit may appear once, `ago` must come
//! last, and the ISO 8601 `P...` forms (designators and alternative
//! formats) are tried when the PostgreSQL syntax does not parse. Errors are
//! PostgreSQL's: malformed text 22007, a field out of range 22015, a result
//! beyond the interval range 22008. IntervalStyle is postgres. Infinite
//! intervals (PostgreSQL 17) are read by temporal.parseIntervalTyped.
const std = @import("std");
const types = @import("types.sig");
const Error = types.Error;

pub const usecs_per_second: i64 = 1000000;
pub const usecs_per_minute: i64 = 60000000;
pub const usecs_per_hour: i64 = 3600000000;
pub const usecs_per_day: i64 = 86400000000;

/// The decoded value (Interval-shaped; temporal.sig converts).
pub const Value = struct { months: i32 = 0, days: i32 = 0, us: i64 = 0 };

// INTERVAL_MASK bits (datetime.h field numbers).
pub const mask_month: i32 = 1 << 1;
pub const mask_year: i32 = 1 << 2;
pub const mask_day: i32 = 1 << 3;
pub const mask_hour: i32 = 1 << 10;
pub const mask_minute: i32 = 1 << 11;
pub const mask_second: i32 = 1 << 12;
pub const full_range: i32 = 0x7fff;
pub const full_precision: i32 = 0xffff;
pub const max_precision: i32 = 6;

/// INTERVAL_TYPMOD(precision, range).
pub fn typmod(precision: i32, range: i32) i32 {
    return (range << 16) | (precision & 0xffff);
}

pub fn rangeOf(value: i32) i32 {
    return (value >> 16) & 0x7fff;
}

pub fn precisionOf(value: i32) i32 {
    return value & 0xffff;
}

/// A typmod intervaltypmodin can produce: a field range of the grammar
/// and a precision 0..6 (or none).
pub fn validTypmod(value: i32) bool {
    if (value < 0) return value == -1;
    const precision = precisionOf(value);
    if (precision != full_precision and precision > max_precision) return false;
    return switch (rangeOf(value)) {
        mask_year, mask_month, mask_day, mask_hour, mask_minute, mask_second, mask_year | mask_month, mask_day | mask_hour,
        mask_day | mask_hour | mask_minute, mask_day | mask_hour | mask_minute | mask_second, mask_hour | mask_minute,
        mask_hour | mask_minute | mask_second, mask_minute | mask_second, full_range => true,
        else => false,
    };
}

/// intervaltypmodout: ` year to month`, `(3)`, ` second(2)` or empty.
pub fn typmodText(value: i32, out: []u8) []const u8 {
    if (value < 0) return out[0..0];
    const fields: []const u8 = switch (rangeOf(value)) {
        mask_year => " year",
        mask_month => " month",
        mask_day => " day",
        mask_hour => " hour",
        mask_minute => " minute",
        mask_second => " second",
        mask_year | mask_month => " year to month",
        mask_day | mask_hour => " day to hour",
        mask_day | mask_hour | mask_minute => " day to minute",
        mask_day | mask_hour | mask_minute | mask_second => " day to second",
        mask_hour | mask_minute => " hour to minute",
        mask_hour | mask_minute | mask_second => " hour to second",
        mask_minute | mask_second => " minute to second",
        else => "",
    };
    var at: usize = 0;
    for (fields) |byte| {
        if (at == out.len) return out[0..at];
        out[at] = byte;
        at += 1;
    }
    const precision = precisionOf(value);
    if (precision != full_precision and at + 8 <= out.len) {
        out[at] = '(';
        at += 1;
        var digits: [5]u8 = undefined;
        var count: usize = 0;
        var rest: u32 = @intCast(precision);
        while (true) {
            digits[count] = '0' + @as(u8, @intCast(rest % 10));
            count += 1;
            rest /= 10;
            if (rest == 0) break;
        }
        while (count > 0) {
            count -= 1;
            out[at] = digits[count];
            at += 1;
        }
        out[at] = ')';
        at += 1;
    }
    return out[0..at];
}

const Fail = error{ BadFormat, FieldOverflow, Infinite };

/// pg_itm_in.
const Itm = struct { usec: i64 = 0, mday: i32 = 0, mon: i32 = 0, year: i32 = 0 };

const FieldType = enum { number, string, date, time, tz, special };

/// The units DecodeInterval accepts (DTK_* of deltatktbl) and the markers
/// it tracks. `none` is a type no number accepts (after `ago`).
const Unit = enum { ignore, none, microsecond, millisecond, second, minute, hour, day, week, month, quarter, year, decade, century, millennium, timezone, timezone_hour, timezone_minute };

// DTK_M masks (datetime.h field numbers) for the duplicate-field check.
fn dtkMask(comptime number: u5) u32 {
    return @as(u32, 1) << number;
}
const m_month = dtkMask(1);
const m_year = dtkMask(2);
const m_day = dtkMask(3);
const m_hour = dtkMask(10);
const m_minute = dtkMask(11);
const m_second = dtkMask(12);
const m_millisecond = dtkMask(13);
const m_microsecond = dtkMask(14);
const m_week = dtkMask(24);
const m_decade = dtkMask(25);
const m_century = dtkMask(26);
const m_millennium = dtkMask(27);
const all_seconds = m_second | m_millisecond | m_microsecond;
const date_mask = m_year | m_month | m_day;
const time_mask = m_hour | m_minute | all_seconds;

const max_fields = 25;
/// interval_in's work buffer (256 bytes, one terminator per field).
const work_bytes = 256;

const Fields = struct {
    text: [work_bytes]u8 = undefined,
    used: usize = 0,
    starts: [max_fields]u16 = undefined,
    ends: [max_fields]u16 = undefined,
    kinds: [max_fields]FieldType = undefined,
    count: usize = 0,

    fn field(self: *const Fields, index: usize) []const u8 {
        return self.text[self.starts[index]..self.ends[index]];
    }

    fn append(self: *Fields, byte: u8) Fail!void {
        if (self.used + 1 >= work_bytes) return error.BadFormat;
        self.text[self.used] = byte;
        self.used += 1;
    }
};

fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
}

fn digit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn alpha(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z');
}

fn lower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

fn punct(byte: u8) bool {
    return (byte >= '!' and byte <= '/') or (byte >= ':' and byte <= '@') or (byte >= '[' and byte <= '`') or (byte >= '{' and byte <= '~');
}

/// ParseDateTime: split into typed, lowercased fields.
fn parseFields(input: []const u8, out: *Fields) Fail!void {
    var at: usize = 0;
    const peek = struct {
        fn f(text: []const u8, index: usize) u8 {
            return if (index < text.len) text[index] else 0;
        }
    }.f;
    while (at < input.len) {
        const byte = input[at];
        if (space(byte)) {
            at += 1;
            continue;
        }
        if (byte == 0) return error.BadFormat;
        if (out.count >= max_fields) return error.BadFormat;
        const start = out.used;
        var kind: FieldType = .number;
        if (digit(byte)) {
            while (digit(peek(input, at))) : (at += 1) try out.append(input[at]);
            const next = peek(input, at);
            if (next == ':') {
                kind = .time;
                try out.append(':');
                at += 1;
                while (digit(peek(input, at)) or peek(input, at) == ':' or peek(input, at) == '.') : (at += 1) try out.append(input[at]);
            } else if (next == '-' or next == '/' or next == '.') {
                const delim = next;
                try out.append(delim);
                at += 1;
                if (digit(peek(input, at))) {
                    kind = if (delim == '.') .number else .date;
                    while (digit(peek(input, at))) : (at += 1) try out.append(input[at]);
                    if (peek(input, at) == delim) {
                        kind = .date;
                        try out.append(delim);
                        at += 1;
                        while (digit(peek(input, at)) or peek(input, at) == delim) : (at += 1) try out.append(input[at]);
                    }
                } else {
                    kind = .date;
                    while (alpha(peek(input, at)) or digit(peek(input, at)) or peek(input, at) == delim) : (at += 1) try out.append(lower(input[at]));
                }
            }
        } else if (byte == '.') {
            try out.append('.');
            at += 1;
            while (digit(peek(input, at))) : (at += 1) try out.append(input[at]);
        } else if (alpha(byte)) {
            kind = .string;
            while (alpha(peek(input, at))) : (at += 1) try out.append(lower(input[at]));
            // Text followed by a date punctuation, a sign or a digit is a
            // date-like field (never an interval unit).
            const next = peek(input, at);
            if (next == '-' or next == '/' or next == '.' or next == '+' or digit(next)) {
                kind = .date;
                while (true) {
                    try out.append(lower(input[at]));
                    at += 1;
                    const following = peek(input, at);
                    if (!(following == '+' or following == '-' or following == '/' or following == '_' or following == '.' or following == ':' or alpha(following) or digit(following))) break;
                }
            }
        } else if (byte == '+' or byte == '-') {
            try out.append(byte);
            at += 1;
            while (space(peek(input, at))) at += 1;
            if (digit(peek(input, at))) {
                kind = .tz;
                try out.append(input[at]);
                at += 1;
                while (digit(peek(input, at)) or peek(input, at) == ':' or peek(input, at) == '.' or peek(input, at) == '-') : (at += 1) try out.append(input[at]);
            } else if (alpha(peek(input, at))) {
                kind = .special;
                while (alpha(peek(input, at))) : (at += 1) try out.append(lower(input[at]));
            } else return error.BadFormat;
        } else if (punct(byte)) {
            at += 1;
            continue;
        } else return error.BadFormat;
        out.starts[out.count] = @intCast(start);
        out.ends[out.count] = @intCast(out.used);
        out.kinds[out.count] = kind;
        out.count += 1;
        // The field terminator.
        if (out.used >= work_bytes) return error.BadFormat;
        out.used += 1;
    }
}

const units = [_]struct { token: []const u8, unit: Unit }{
    .{ .token = "@", .unit = .ignore },            .{ .token = "c", .unit = .century },
    .{ .token = "cent", .unit = .century },        .{ .token = "centuries", .unit = .century },
    .{ .token = "century", .unit = .century },     .{ .token = "d", .unit = .day },
    .{ .token = "day", .unit = .day },             .{ .token = "days", .unit = .day },
    .{ .token = "dec", .unit = .decade },          .{ .token = "decade", .unit = .decade },
    .{ .token = "decades", .unit = .decade },      .{ .token = "decs", .unit = .decade },
    .{ .token = "h", .unit = .hour },              .{ .token = "hour", .unit = .hour },
    .{ .token = "hours", .unit = .hour },          .{ .token = "hr", .unit = .hour },
    .{ .token = "hrs", .unit = .hour },            .{ .token = "m", .unit = .minute },
    .{ .token = "microsecon", .unit = .microsecond }, .{ .token = "mil", .unit = .millennium },
    .{ .token = "millennia", .unit = .millennium }, .{ .token = "millennium", .unit = .millennium },
    .{ .token = "millisecon", .unit = .millisecond }, .{ .token = "mils", .unit = .millennium },
    .{ .token = "min", .unit = .minute },          .{ .token = "mins", .unit = .minute },
    .{ .token = "minute", .unit = .minute },       .{ .token = "minutes", .unit = .minute },
    .{ .token = "mon", .unit = .month },           .{ .token = "mons", .unit = .month },
    .{ .token = "month", .unit = .month },         .{ .token = "months", .unit = .month },
    .{ .token = "ms", .unit = .millisecond },      .{ .token = "msec", .unit = .millisecond },
    .{ .token = "millisecond", .unit = .millisecond }, .{ .token = "mseconds", .unit = .millisecond },
    .{ .token = "msecs", .unit = .millisecond },   .{ .token = "qtr", .unit = .quarter },
    .{ .token = "quarter", .unit = .quarter },     .{ .token = "s", .unit = .second },
    .{ .token = "sec", .unit = .second },          .{ .token = "second", .unit = .second },
    .{ .token = "seconds", .unit = .second },      .{ .token = "secs", .unit = .second },
    .{ .token = "timezone", .unit = .timezone },   .{ .token = "timezone_h", .unit = .timezone_hour },
    .{ .token = "timezone_m", .unit = .timezone_minute }, .{ .token = "us", .unit = .microsecond },
    .{ .token = "usec", .unit = .microsecond },    .{ .token = "microsecond", .unit = .microsecond },
    .{ .token = "useconds", .unit = .microsecond }, .{ .token = "usecs", .unit = .microsecond },
    .{ .token = "w", .unit = .week },              .{ .token = "week", .unit = .week },
    .{ .token = "weeks", .unit = .week },          .{ .token = "y", .unit = .year },
    .{ .token = "year", .unit = .year },           .{ .token = "years", .unit = .year },
    .{ .token = "yr", .unit = .year },             .{ .token = "yrs", .unit = .year },
};

/// datebsearch with strncmp(..., TOKMAXLEN = 10): longer words match a
/// table entry on their first ten characters.
fn tokenEqual(word: []const u8, token: []const u8) bool {
    const a = word[0..@min(word.len, 10)];
    const b = token[0..@min(token.len, 10)];
    return types.same(a, b);
}

const Word = union(enum) { unit: Unit, ago, reserved, unknown };

fn decodeWord(word: []const u8) Word {
    for (units) |entry| if (tokenEqual(word, entry.token)) return .{ .unit = entry.unit };
    if (tokenEqual(word, "ago")) return .ago;
    // datetktbl (DecodeSpecial): ISO "mm" is minutes, "at" / "on" are
    // ignored, and the other units no interval field accepts.
    if (tokenEqual(word, "mm")) return .{ .unit = .minute };
    if (tokenEqual(word, "at") or tokenEqual(word, "on")) return .{ .unit = .ignore };
    for ([_][]const u8{ "dow", "doy", "isodow", "isoyear", "j", "jd", "julian" }) |other|
        if (tokenEqual(word, other)) return .{ .unit = .none };
    // datetktbl RESERV words: infinity, -infinity, epoch, now, today,
    // tomorrow, yesterday, allballs.
    for ([_][]const u8{ "infinity", "-infinity", "epoch", "now", "today", "tomorrow", "yesterday", "allballs" }) |reserved|
        if (tokenEqual(word, reserved)) return .reserved;
    return .unknown;
}

/// strtoi64 / strtoint: an optional sign and decimal digits; no digits
/// leaves `end` at `start` with value 0.
fn strtoi(comptime T: type, text: []const u8, start: usize, end: *usize) Fail!T {
    var at = start;
    var negative = false;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) {
        negative = text[at] == '-';
        at += 1;
    }
    const digits_start = at;
    var value: i128 = 0;
    var overflow = false;
    while (at < text.len and digit(text[at])) : (at += 1) {
        if (!overflow) {
            value = value * 10 + (text[at] - '0');
            if (value > @as(i128, std.math.maxInt(T)) + 1) overflow = true;
        }
    }
    if (at == digits_start) {
        end.* = start;
        return 0;
    }
    end.* = at;
    if (negative) value = -value;
    if (overflow or value > std.math.maxInt(T) or value < std.math.minInt(T)) return error.FieldOverflow;
    return @intCast(value);
}

/// ParseFraction: `.` and digits only (just `.` is zero).
fn parseFraction(text: []const u8) Fail!f64 {
    if (text.len == 1) return 0;
    for (text[1..]) |byte| if (!digit(byte)) return error.BadFormat;
    var buffer: [work_bytes + 1]u8 = undefined;
    buffer[0] = '0';
    @memcpy(buffer[1..][0..text.len], text);
    return std.fmt.parseFloat(f64, buffer[0 .. text.len + 1]) catch error.BadFormat;
}

/// rint: round half to even.
fn rint(value: f64) f64 {
    const big: f64 = 4503599627370496.0;
    if (!(@abs(value) < big)) return value;
    var shift = big;
    _ = &shift;
    const rounded = if (value >= 0) (value + shift) - shift else (value - shift) + shift;
    return if (rounded == 0 and value < 0) -0.0 else rounded;
}

fn truncate(value: f64) i64 {
    return @intFromFloat(@trunc(value));
}

fn addI64(a: i64, b: i64) Fail!i64 {
    const sum = @addWithOverflow(a, b);
    if (sum[1] != 0) return error.FieldOverflow;
    return sum[0];
}

fn mulI64(a: i64, b: i64) Fail!i64 {
    const product = @mulWithOverflow(a, b);
    if (product[1] != 0) return error.FieldOverflow;
    return product[0];
}

fn addI32(a: i32, b: i32) Fail!i32 {
    const sum = @addWithOverflow(a, b);
    if (sum[1] != 0) return error.FieldOverflow;
    return sum[0];
}

fn adjustFractMicroseconds(fraction: f64, scale: i64, itm: *Itm) Fail!void {
    if (fraction == 0) return;
    var frac = fraction * @as(f64, @floatFromInt(scale));
    var usec = truncate(frac);
    frac -= @floatFromInt(usec);
    usec += truncate(rint(frac));
    itm.usec = try addI64(itm.usec, usec);
}

fn adjustMicroseconds(value: i64, fraction: f64, scale: i64, itm: *Itm) Fail!void {
    itm.usec = try addI64(itm.usec, try mulI64(value, scale));
    try adjustFractMicroseconds(fraction, scale, itm);
}

fn adjustFractDays(fraction: f64, scale: i32, itm: *Itm) Fail!void {
    if (fraction == 0) return;
    var frac = fraction * @as(f64, @floatFromInt(scale));
    const extra: i32 = @intFromFloat(@trunc(frac));
    itm.mday = try addI32(itm.mday, extra);
    frac -= @floatFromInt(extra);
    try adjustFractMicroseconds(frac, usecs_per_day, itm);
}

fn adjustFractYears(fraction: f64, scale: i32, itm: *Itm) Fail!void {
    const extra: i32 = @intFromFloat(rint(fraction * @as(f64, @floatFromInt(scale)) * 12.0));
    itm.mon = try addI32(itm.mon, extra);
}

fn int32Of(value: i64) Fail!i32 {
    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) return error.FieldOverflow;
    return @intCast(value);
}

fn adjustDays(value: i64, scale: i32, itm: *Itm) Fail!void {
    const days = @mulWithOverflow(try int32Of(value), scale);
    if (days[1] != 0) return error.FieldOverflow;
    itm.mday = try addI32(itm.mday, days[0]);
}

fn adjustMonths(value: i64, itm: *Itm) Fail!void {
    itm.mon = try addI32(itm.mon, try int32Of(value));
}

fn adjustYears(value: i64, scale: i32, itm: *Itm) Fail!void {
    const years = @mulWithOverflow(try int32Of(value), scale);
    if (years[1] != 0) return error.FieldOverflow;
    itm.year = try addI32(itm.year, years[0]);
}

/// DecodeTimeCommon + DecodeTimeForInterval: `h:m[:s][.f]` (two fields
/// are mm:ss in MINUTE TO SECOND, and `m:s.f` always).
fn decodeTime(text: []const u8, range: i32, itm: *Itm) Fail!void {
    var cp: usize = 0;
    var hour = try strtoi(i64, text, 0, &cp);
    if (cp >= text.len or text[cp] != ':') return error.BadFormat;
    var minute: i64 = try strtoi(i32, text, cp + 1, &cp);
    var second: i64 = 0;
    var fsec: i64 = 0;
    if (cp >= text.len) {
        if (range == (mask_minute | mask_second)) {
            if (hour > std.math.maxInt(i32) or hour < std.math.minInt(i32)) return error.FieldOverflow;
            second = minute;
            minute = hour;
            hour = 0;
        }
    } else if (text[cp] == '.') {
        fsec = @intFromFloat(rint(try parseFraction(text[cp..]) * 1000000));
        if (hour > std.math.maxInt(i32) or hour < std.math.minInt(i32)) return error.FieldOverflow;
        second = minute;
        minute = hour;
        hour = 0;
    } else if (text[cp] == ':') {
        second = try strtoi(i32, text, cp + 1, &cp);
        if (cp < text.len) {
            if (text[cp] != '.') return error.BadFormat;
            fsec = @intFromFloat(rint(try parseFraction(text[cp..]) * 1000000));
        }
    } else return error.BadFormat;
    if (hour < 0 or minute < 0 or minute > 59 or second < 0 or second > 60 or fsec < 0 or fsec > usecs_per_second) return error.FieldOverflow;
    var usec: i64 = fsec;
    usec = try addI64(usec, try mulI64(hour, usecs_per_hour));
    usec = try addI64(usec, try mulI64(minute, usecs_per_minute));
    usec = try addI64(usec, try mulI64(second, usecs_per_second));
    itm.usec = usec;
}

/// The unit a bare number takes from the typmod's range.
fn defaultUnit(range: i32) Unit {
    return switch (range) {
        mask_year => .year,
        mask_month, mask_year | mask_month => .month,
        mask_day => .day,
        mask_hour, mask_day | mask_hour => .hour,
        mask_minute, mask_hour | mask_minute, mask_day | mask_hour | mask_minute => .minute,
        else => .second,
    };
}

/// DecodeInterval (IntervalStyle postgres).
fn decodeInterval(fields: *const Fields, range: i32, itm: *Itm) Fail!void {
    var unit: Unit = .ignore;
    var fmask: u32 = 0;
    var before = false;
    var parsing_unit = false;
    var index = fields.count;
    while (index > 0) {
        index -= 1;
        const text = fields.field(index);
        var tmask: u32 = 0;
        const kind = fields.kinds[index];
        if (kind == .time) {
            try decodeTime(text, range, itm);
            tmask = time_mask;
            unit = .day;
            parsing_unit = false;
        } else if (kind == .tz and std.mem.indexOfScalar(u8, text[1..], ':') != null and blk: {
            var probe = itm.*;
            decodeTime(text[1..], range, &probe) catch break :blk false;
            itm.* = probe;
            break :blk true;
        }) {
            if (text[0] == '-') {
                if (itm.usec == std.math.minInt(i64)) return error.FieldOverflow;
                itm.usec = -itm.usec;
            }
            tmask = time_mask;
            unit = .day;
            parsing_unit = false;
        } else if (kind == .tz or kind == .date or kind == .number) {
            if (unit == .ignore) unit = defaultUnit(range);
            var cp: usize = 0;
            var value = try strtoi(i64, text, 0, &cp);
            var fraction: f64 = 0;
            if (cp < text.len and text[cp] == '-') {
                // SQL years-months.
                var month = try strtoi(i32, text, cp + 1, &cp);
                if (month < 0 or month >= 12) return error.FieldOverflow;
                if (cp != text.len) return error.BadFormat;
                unit = .month;
                if (text[0] == '-') month = -month;
                value = try addI64(try mulI64(value, 12), month);
            } else if (cp < text.len and text[cp] == '.') {
                fraction = try parseFraction(text[cp..]);
                if (text[0] == '-') fraction = -fraction;
            } else if (cp != text.len) return error.BadFormat;
            switch (unit) {
                .microsecond => {
                    try adjustMicroseconds(value, fraction, 1, itm);
                    tmask = m_microsecond;
                },
                .millisecond => {
                    try adjustMicroseconds(value, fraction, 1000, itm);
                    tmask = m_millisecond;
                },
                .second => {
                    try adjustMicroseconds(value, fraction, usecs_per_second, itm);
                    tmask = if (fraction == 0) m_second else all_seconds;
                },
                .minute => {
                    try adjustMicroseconds(value, fraction, usecs_per_minute, itm);
                    tmask = m_minute;
                },
                .hour => {
                    try adjustMicroseconds(value, fraction, usecs_per_hour, itm);
                    tmask = m_hour;
                    unit = .day;
                },
                .day => {
                    try adjustDays(value, 1, itm);
                    try adjustFractMicroseconds(fraction, usecs_per_day, itm);
                    tmask = m_day;
                },
                .week => {
                    try adjustDays(value, 7, itm);
                    try adjustFractDays(fraction, 7, itm);
                    tmask = m_week;
                },
                .month => {
                    try adjustMonths(value, itm);
                    try adjustFractDays(fraction, 30, itm);
                    tmask = m_month;
                },
                .year => {
                    try adjustYears(value, 1, itm);
                    try adjustFractYears(fraction, 1, itm);
                    tmask = m_year;
                },
                .decade => {
                    try adjustYears(value, 10, itm);
                    try adjustFractYears(fraction, 10, itm);
                    tmask = m_decade;
                },
                .century => {
                    try adjustYears(value, 100, itm);
                    try adjustFractYears(fraction, 100, itm);
                    tmask = m_century;
                },
                .millennium => {
                    try adjustYears(value, 1000, itm);
                    try adjustFractYears(fraction, 1000, itm);
                    tmask = m_millennium;
                },
                else => return error.BadFormat,
            }
            parsing_unit = false;
        } else {
            // string or special: a unit, ago, or a reserved word.
            if (parsing_unit) return error.BadFormat;
            switch (decodeWord(text)) {
                .unit => |found| {
                    if (found == .ignore) continue;
                    unit = found;
                    parsing_unit = true;
                },
                .ago => {
                    if (index != fields.count - 1) return error.BadFormat;
                    before = true;
                    unit = .none;
                },
                .reserved => {
                    if (fields.count != 1) return error.BadFormat;
                    if (tokenEqual(text, "infinity") or tokenEqual(text, "-infinity")) return error.Infinite;
                    return error.BadFormat;
                },
                .unknown => return error.BadFormat,
            }
        }
        if (tmask & fmask != 0) return error.BadFormat;
        fmask |= tmask;
    }
    if (fmask == 0) return error.BadFormat;
    if (parsing_unit) return error.BadFormat;
    if (before) {
        if (itm.usec == std.math.minInt(i64) or itm.mday == std.math.minInt(i32) or itm.mon == std.math.minInt(i32) or itm.year == std.math.minInt(i32)) return error.FieldOverflow;
        itm.usec = -itm.usec;
        itm.mday = -itm.mday;
        itm.mon = -itm.mon;
        itm.year = -itm.year;
    }
}

/// ParseISO8601Number: strtod's prefix, |value| <= 1e15, split into the
/// integer part (toward zero) and the fraction.
fn isoNumber(text: []const u8, at: *usize, whole: *i64, fraction: *f64) Fail!void {
    const start = at.*;
    if (start >= text.len or !(digit(text[start]) or text[start] == '-' or text[start] == '.')) return error.BadFormat;
    var cursor = start;
    if (text[cursor] == '-') cursor += 1;
    // strtod also reads inf / nan, which are out of range here.
    if (cursor < text.len and (lower(text[cursor]) == 'i' or lower(text[cursor]) == 'n')) {
        const rest = text[cursor..];
        if (rest.len >= 3 and (types.keyword(rest[0..3], "inf") or types.keyword(rest[0..3], "nan"))) return error.FieldOverflow;
        return error.BadFormat;
    }
    const mantissa = cursor;
    while (cursor < text.len and digit(text[cursor])) cursor += 1;
    var count = cursor - mantissa;
    if (cursor < text.len and text[cursor] == '.') {
        cursor += 1;
        const fraction_start = cursor;
        while (cursor < text.len and digit(text[cursor])) cursor += 1;
        count += cursor - fraction_start;
    }
    if (count == 0) return error.BadFormat;
    if (cursor < text.len and (text[cursor] == 'e' or text[cursor] == 'E')) {
        var exponent = cursor + 1;
        if (exponent < text.len and (text[exponent] == '+' or text[exponent] == '-')) exponent += 1;
        if (exponent < text.len and digit(text[exponent])) {
            while (exponent < text.len and digit(text[exponent])) exponent += 1;
            cursor = exponent;
        }
    }
    const value = std.fmt.parseFloat(f64, text[start..cursor]) catch return error.BadFormat;
    if (value != value or value < -1.0e15 or value > 1.0e15) return error.FieldOverflow;
    const integer: i64 = if (value >= 0) @intFromFloat(@floor(value)) else -@as(i64, @intFromFloat(@floor(-value)));
    whole.* = integer;
    fraction.* = value - @as(f64, @floatFromInt(integer));
    at.* = cursor;
}

fn isoIntegerWidth(text: []const u8, start: usize) usize {
    var at = start;
    if (at < text.len and text[at] == '-') at += 1;
    const first = at;
    while (at < text.len and digit(text[at])) at += 1;
    return at - first;
}

/// DecodeISO8601Interval: `P[nY][nM][nW][nD][T[nH][nM][nS]]` and the
/// alternative formats `PYYYYMMDDTHHMMSS` / `PYYYY-MM-DDTHH:MM:SS`.
fn decodeIso(text: []const u8, itm: *Itm) Fail!void {
    if (text.len < 2 or text[0] != 'P') return error.BadFormat;
    var at: usize = 1;
    var date_part = true;
    var have_field = false;
    while (at < text.len) {
        if (text[at] == 'T') {
            date_part = false;
            have_field = false;
            at += 1;
            continue;
        }
        const field_start = at;
        var value: i64 = 0;
        var fraction: f64 = 0;
        try isoNumber(text, &at, &value, &fraction);
        const unit: u8 = if (at < text.len) text[at] else 0;
        at += 1;
        if (date_part) {
            switch (unit) {
                'Y' => {
                    try adjustYears(value, 1, itm);
                    try adjustFractYears(fraction, 1, itm);
                },
                'M' => {
                    try adjustMonths(value, itm);
                    try adjustFractDays(fraction, 30, itm);
                },
                'W' => {
                    try adjustDays(value, 7, itm);
                    try adjustFractDays(fraction, 7, itm);
                },
                'D' => {
                    try adjustDays(value, 1, itm);
                    try adjustFractMicroseconds(fraction, usecs_per_day, itm);
                },
                'T', 0, '-' => {
                    if (unit != '-' and isoIntegerWidth(text, field_start) == 8 and !have_field) {
                        try adjustYears(@divTrunc(value, 10000), 1, itm);
                        try adjustMonths(@rem(@divTrunc(value, 100), 100), itm);
                        try adjustDays(@rem(value, 100), 1, itm);
                        try adjustFractMicroseconds(fraction, usecs_per_day, itm);
                        if (unit == 0) return;
                        date_part = false;
                        have_field = false;
                        continue;
                    }
                    if (have_field) return error.BadFormat;
                    try adjustYears(value, 1, itm);
                    try adjustFractYears(fraction, 1, itm);
                    if (unit == 0) return;
                    if (unit == 'T') {
                        date_part = false;
                        have_field = false;
                        continue;
                    }
                    try isoNumber(text, &at, &value, &fraction);
                    try adjustMonths(value, itm);
                    try adjustFractDays(fraction, 30, itm);
                    if (at >= text.len) return;
                    if (text[at] == 'T') {
                        date_part = false;
                        have_field = false;
                        continue;
                    }
                    if (text[at] != '-') return error.BadFormat;
                    at += 1;
                    try isoNumber(text, &at, &value, &fraction);
                    try adjustDays(value, 1, itm);
                    try adjustFractMicroseconds(fraction, usecs_per_day, itm);
                    if (at >= text.len) return;
                    if (text[at] == 'T') {
                        date_part = false;
                        have_field = false;
                        continue;
                    }
                    return error.BadFormat;
                },
                else => return error.BadFormat,
            }
        } else {
            switch (unit) {
                'H' => try adjustMicroseconds(value, fraction, usecs_per_hour, itm),
                'M' => try adjustMicroseconds(value, fraction, usecs_per_minute, itm),
                'S' => try adjustMicroseconds(value, fraction, usecs_per_second, itm),
                0, ':' => {
                    if (unit == 0 and isoIntegerWidth(text, field_start) == 6 and !have_field) {
                        try adjustMicroseconds(@divTrunc(value, 10000), 0, usecs_per_hour, itm);
                        try adjustMicroseconds(@rem(@divTrunc(value, 100), 100), 0, usecs_per_minute, itm);
                        try adjustMicroseconds(@rem(value, 100), 0, usecs_per_second, itm);
                        try adjustFractMicroseconds(fraction, 1, itm);
                        return;
                    }
                    if (have_field) return error.BadFormat;
                    try adjustMicroseconds(value, fraction, usecs_per_hour, itm);
                    if (unit == 0) return;
                    try isoNumber(text, &at, &value, &fraction);
                    try adjustMicroseconds(value, fraction, usecs_per_minute, itm);
                    if (at >= text.len) return;
                    if (text[at] != ':') return error.BadFormat;
                    at += 1;
                    try isoNumber(text, &at, &value, &fraction);
                    try adjustMicroseconds(value, fraction, usecs_per_second, itm);
                    if (at >= text.len) return;
                    return error.BadFormat;
                },
                else => return error.BadFormat,
            }
        }
        have_field = true;
    }
}

fn mapped(err: Fail) Error {
    return switch (err) {
        error.BadFormat => error.InvalidDatetimeFormat,
        error.FieldOverflow => error.IntervalFieldOverflow,
        // 'infinity' alone is read by temporal.parseIntervalTyped; next to
        // other fields it is DecodeInterval's syntax error (RB-32).
        error.Infinite => error.InvalidDatetimeFormat,
    };
}

/// interval_in(text, typmod).
pub fn parse(input: []const u8, type_modifier: i32) Error!Value {
    const range: i32 = if (type_modifier >= 0) rangeOf(type_modifier) else full_range;
    var fields: Fields = .{};
    var itm: Itm = .{};
    const first: ?Fail = blk: {
        parseFields(input, &fields) catch |err| break :blk err;
        decodeInterval(&fields, range, &itm) catch |err| break :blk err;
        break :blk null;
    };
    if (first) |err| {
        if (err != error.BadFormat) return mapped(err);
        // The PostgreSQL syntax did not parse: try ISO 8601.
        itm = .{};
        decodeIso(input, &itm) catch |iso| return mapped(iso);
    }
    const months = @as(i64, itm.year) * 12 + itm.mon;
    if (months < std.math.minInt(i32) or months > std.math.maxInt(i32)) return error.DatetimeFieldOverflow;
    var value: Value = .{ .months = @intCast(months), .days = itm.mday, .us = itm.usec };
    try adjust(&value, type_modifier);
    return value;
}

/// AdjustIntervalForTypmod: zero the fields right of the last one named
/// and round the seconds to the precision.
pub fn adjust(value: *Value, type_modifier: i32) Error!void {
    if (type_modifier < 0) return;
    const range = rangeOf(type_modifier);
    const precision = precisionOf(type_modifier);
    switch (range) {
        mask_year => {
            value.months = @divTrunc(value.months, 12) * 12;
            value.days = 0;
            value.us = 0;
        },
        mask_month, mask_year | mask_month => {
            value.days = 0;
            value.us = 0;
        },
        mask_day => value.us = 0,
        mask_hour, mask_day | mask_hour => value.us = @divTrunc(value.us, usecs_per_hour) * usecs_per_hour,
        mask_minute, mask_day | mask_hour | mask_minute, mask_hour | mask_minute => value.us = @divTrunc(value.us, usecs_per_minute) * usecs_per_minute,
        else => {},
    }
    if (precision != full_precision) {
        if (precision < 0 or precision > max_precision) return error.InvalidParameterValue;
        const scales = [_]i64{ 1000000, 100000, 10000, 1000, 100, 10, 1 };
        const offsets = [_]i64{ 500000, 50000, 5000, 500, 50, 5, 0 };
        const index: usize = @intCast(precision);
        const shifted = if (value.us >= 0) @addWithOverflow(value.us, offsets[index]) else @subWithOverflow(value.us, offsets[index]);
        if (shifted[1] != 0) return error.DatetimeFieldOverflow;
        value.us = shifted[0] - @rem(shifted[0], scales[index]);
    }
}
