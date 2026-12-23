//! Date/time text input (Layer 0): PostgreSQL's ParseDateTime,
//! DecodeDateTime and DecodeTimeOnly (src/backend/utils/adt/datetime.c)
//! with their helpers, over caller stack storage only.
//!
//! Text is split into at most 25 fields in a 153-byte work buffer
//! (MAXDATEFIELDS, MAXDATELEN + MAXDATEFIELDS); each field is then decoded
//! in context: numbers by DateStyle's field order (MDY/DMY/YMD), month and
//! weekday names, AD/BC, AM/PM, ISO "T" and Julian "J" prefixes, the
//! special words (now, today, tomorrow, yesterday, allballs, epoch,
//! infinity), numeric zones, zone abbreviations (the session zone's own
//! first, then the "Default" abbreviation set) and full zone names
//! resolved through the session's resolver.
//!
//! Errors map PostgreSQL's DTERR codes: bad format 22007, field overflow
//! 22008 (`md_overflow` marks the DateStyle hint), zone displacement 22009,
//! unknown zone 22023.
const std = @import("std");
const types = @import("types.sig");
const temporal = @import("temporal.sig");
const tzif = @import("tzif.sig");
const Zone = temporal.Zone;

pub const max_fields = 25;
/// Work buffer of timestamp_in (MAXDATELEN + MAXDATEFIELDS).
pub const timestamp_work = 128 + max_fields;
/// Work buffer of date_in, time_in and timetz_in (MAXDATELEN + 1).
pub const date_work = 128 + 1;

/// DTERR codes.
pub const Failure = enum {
    bad_format,
    field_overflow,
    md_overflow,
    tzdisp_overflow,
    bad_timezone,
    clock_unavailable,
};

pub const Context = struct {
    order: temporal.DateOrder = .mdy,
    /// The session time zone.
    zone: *const Zone,
    resolver: temporal.Resolver = .{},
    /// Transaction start (PostgreSQL-epoch UTC microseconds) for now,
    /// today, tomorrow and yesterday; null when no clock is available.
    now_us: ?i64 = null,
};

/// struct pg_tm, plus fsec.
pub const Tm = struct {
    year: i64 = 0,
    mon: i64 = 0,
    mday: i64 = 0,
    hour: i64 = 0,
    min: i64 = 0,
    sec: i64 = 0,
    yday: i64 = 0,
    wday: i64 = 0,
    isdst: i8 = -1,
    fsec: i64 = 0,
};

pub const Dtype = enum { date, time, epoch, late, early };

pub const Decoded = struct {
    dtype: Dtype,
    tm: Tm,
    /// Seconds WEST of UTC (PostgreSQL's tz sign).
    tz: i32 = 0,
};

/// A failed decode: the DTERR and, for bad_timezone, the zone text.
pub const Outcome = union(enum) {
    ok: Decoded,
    failed: Failure,
};

// ---- field types and token tables -----------------------------------------

const FieldType = enum(u8) { number, string, date, time, tz, special };

// datetktbl / zone abbreviation types (datetime.h).
const RESERV = 0;
const MONTH = 1;
const YEAR = 2;
const DAY = 3;
const TZ = 5;
const DTZ = 6;
const DYNTZ = 7;
const IGNORE_DTF = 8;
const AMPM = 9;
const HOUR = 10;
const MINUTE = 11;
const SECOND = 12;
const MILLISECOND = 13;
const MICROSECOND = 14;
const DOY = 15;
const DOW = 16;
const UNITS = 17;
const ADBC = 18;
const ISOTIME = 23;
const DTZMOD = 28;
const UNKNOWN_FIELD = 31;

fn m(comptime t: u5) u32 {
    return @as(u32, 1) << t;
}

const date_m: u32 = m(YEAR) | m(MONTH) | m(DAY);
const time_m: u32 = m(HOUR) | m(MINUTE) | m(SECOND) | m(MILLISECOND) | m(MICROSECOND);

// RESERV values.
const Reserved = enum(u8) { early, late, epoch, now, yesterday, today, tomorrow, zulu };
// UNITS values that matter as prefixes ("j" Julian, "t" ISO time); other
// units are prefixes nothing consumes.
const unit_julian = 1;
const unit_time = 2;
const unit_other = 3;
const AM = 0;
const PM = 1;
const HR24 = 2;
const AD = 0;
const BC = 1;

const Token = struct { name: []const u8, type: u8, value: i32 };

/// datetktbl (sorted, lower case).
const datetktbl = [_]Token{
    .{ .name = "+infinity", .type = RESERV, .value = @intFromEnum(Reserved.late) },
    .{ .name = "-infinity", .type = RESERV, .value = @intFromEnum(Reserved.early) },
    .{ .name = "ad", .type = ADBC, .value = AD },
    .{ .name = "allballs", .type = RESERV, .value = @intFromEnum(Reserved.zulu) },
    .{ .name = "am", .type = AMPM, .value = AM },
    .{ .name = "apr", .type = MONTH, .value = 4 },
    .{ .name = "april", .type = MONTH, .value = 4 },
    .{ .name = "at", .type = IGNORE_DTF, .value = 0 },
    .{ .name = "aug", .type = MONTH, .value = 8 },
    .{ .name = "august", .type = MONTH, .value = 8 },
    .{ .name = "bc", .type = ADBC, .value = BC },
    .{ .name = "d", .type = UNITS, .value = unit_other },
    .{ .name = "dec", .type = MONTH, .value = 12 },
    .{ .name = "december", .type = MONTH, .value = 12 },
    .{ .name = "dow", .type = UNITS, .value = unit_other },
    .{ .name = "doy", .type = UNITS, .value = unit_other },
    .{ .name = "dst", .type = DTZMOD, .value = 3600 },
    .{ .name = "epoch", .type = RESERV, .value = @intFromEnum(Reserved.epoch) },
    .{ .name = "feb", .type = MONTH, .value = 2 },
    .{ .name = "february", .type = MONTH, .value = 2 },
    .{ .name = "fri", .type = DOW, .value = 5 },
    .{ .name = "friday", .type = DOW, .value = 5 },
    .{ .name = "h", .type = UNITS, .value = unit_other },
    .{ .name = "infinity", .type = RESERV, .value = @intFromEnum(Reserved.late) },
    .{ .name = "isodow", .type = UNITS, .value = unit_other },
    .{ .name = "isoyear", .type = UNITS, .value = unit_other },
    .{ .name = "j", .type = UNITS, .value = unit_julian },
    .{ .name = "jan", .type = MONTH, .value = 1 },
    .{ .name = "january", .type = MONTH, .value = 1 },
    .{ .name = "jd", .type = UNITS, .value = unit_julian },
    .{ .name = "jul", .type = MONTH, .value = 7 },
    .{ .name = "julian", .type = UNITS, .value = unit_julian },
    .{ .name = "july", .type = MONTH, .value = 7 },
    .{ .name = "jun", .type = MONTH, .value = 6 },
    .{ .name = "june", .type = MONTH, .value = 6 },
    .{ .name = "m", .type = UNITS, .value = unit_other },
    .{ .name = "mar", .type = MONTH, .value = 3 },
    .{ .name = "march", .type = MONTH, .value = 3 },
    .{ .name = "may", .type = MONTH, .value = 5 },
    .{ .name = "mm", .type = UNITS, .value = unit_other },
    .{ .name = "mon", .type = DOW, .value = 1 },
    .{ .name = "monday", .type = DOW, .value = 1 },
    .{ .name = "nov", .type = MONTH, .value = 11 },
    .{ .name = "november", .type = MONTH, .value = 11 },
    .{ .name = "now", .type = RESERV, .value = @intFromEnum(Reserved.now) },
    .{ .name = "oct", .type = MONTH, .value = 10 },
    .{ .name = "october", .type = MONTH, .value = 10 },
    .{ .name = "on", .type = IGNORE_DTF, .value = 0 },
    .{ .name = "pm", .type = AMPM, .value = PM },
    .{ .name = "s", .type = UNITS, .value = unit_other },
    .{ .name = "sat", .type = DOW, .value = 6 },
    .{ .name = "saturday", .type = DOW, .value = 6 },
    .{ .name = "sep", .type = MONTH, .value = 9 },
    .{ .name = "sept", .type = MONTH, .value = 9 },
    .{ .name = "september", .type = MONTH, .value = 9 },
    .{ .name = "sun", .type = DOW, .value = 0 },
    .{ .name = "sunday", .type = DOW, .value = 0 },
    .{ .name = "t", .type = ISOTIME, .value = unit_time },
    .{ .name = "thu", .type = DOW, .value = 4 },
    .{ .name = "thur", .type = DOW, .value = 4 },
    .{ .name = "thurs", .type = DOW, .value = 4 },
    .{ .name = "thursday", .type = DOW, .value = 4 },
    .{ .name = "today", .type = RESERV, .value = @intFromEnum(Reserved.today) },
    .{ .name = "tomorrow", .type = RESERV, .value = @intFromEnum(Reserved.tomorrow) },
    .{ .name = "tue", .type = DOW, .value = 2 },
    .{ .name = "tues", .type = DOW, .value = 2 },
    .{ .name = "tuesday", .type = DOW, .value = 2 },
    .{ .name = "wed", .type = DOW, .value = 3 },
    .{ .name = "wednesday", .type = DOW, .value = 3 },
    .{ .name = "weds", .type = DOW, .value = 3 },
    .{ .name = "y", .type = UNITS, .value = unit_other },
    .{ .name = "yesterday", .type = RESERV, .value = @intFromEnum(Reserved.yesterday) },
};

const abbrevs = @import("datetime_abbrevs.sig");
const Abbrev = abbrevs.Abbrev;
const zone_abbrevs = abbrevs.default_abbrevs;

/// datebsearch's strncmp(key, token, TOKMAXLEN) == 0.
fn tokenEqual(key: []const u8, token: []const u8) bool {
    const k = key[0..@min(key.len, 10)];
    const t = token[0..@min(token.len, 10)];
    return std.mem.eql(u8, k, t);
}

fn tokenOrder(key: []const u8, token: []const u8) std.math.Order {
    const k = key[0..@min(key.len, 10)];
    const t = token[0..@min(token.len, 10)];
    return std.mem.order(u8, k, t);
}

fn searchTokens(key: []const u8) ?*const Token {
    var low: usize = 0;
    var high: usize = datetktbl.len;
    while (low < high) {
        const middle = (low + high) / 2;
        switch (tokenOrder(key, datetktbl[middle].name)) {
            .eq => return &datetktbl[middle],
            .lt => high = middle,
            .gt => low = middle + 1,
        }
    }
    return null;
}

fn searchAbbrevs(key: []const u8) ?*const Abbrev {
    var low: usize = 0;
    var high: usize = zone_abbrevs.len;
    while (low < high) {
        const middle = (low + high) / 2;
        switch (tokenOrder(key, zone_abbrevs[middle].name)) {
            .eq => return &zone_abbrevs[middle],
            .lt => high = middle,
            .gt => low = middle + 1,
        }
    }
    return null;
}

// ---- character classes ----------------------------------------------------

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
}

fn isDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn isAlpha(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z');
}

fn isAlnum(byte: u8) bool {
    return isAlpha(byte) or isDigit(byte);
}

fn isPunct(byte: u8) bool {
    return byte > 0x20 and byte < 0x7f and !isAlnum(byte);
}

fn toLower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

// ---- ParseDateTime --------------------------------------------------------

pub const Fields = struct {
    buffer: [timestamp_work]u8 = undefined,
    used: usize = 0,
    capacity: usize = timestamp_work,
    starts: [max_fields]u8 = undefined,
    lens: [max_fields]u8 = undefined,
    types: [max_fields]FieldType = undefined,
    count: usize = 0,
    /// The parsed input and where each field starts in it.
    text: []const u8 = &.{},
    sources: [max_fields]u32 = undefined,

    fn field(self: *Fields, index: usize) []u8 {
        return self.buffer[self.starts[index]..][0..self.lens[index]];
    }

    /// A date or string field as the input spelled it (not lower-cased):
    /// those fields copy their input bytes one for one.
    fn spelled(self: *const Fields, index: usize) []const u8 {
        return self.text[self.sources[index]..][0..self.lens[index]];
    }

    fn append(self: *Fields, byte: u8) bool {
        if (self.used + 1 >= self.capacity) return false;
        self.buffer[self.used] = byte;
        self.used += 1;
        return true;
    }
};

/// ParseDateTime: splits `text` into fields (letters lower-cased).
pub fn parseFields(text: []const u8, capacity: usize, out: *Fields) bool {
    out.* = .{ .capacity = capacity, .text = text };
    var at: usize = 0;
    const peek = struct {
        fn f(t: []const u8, i: usize) u8 {
            return if (i < t.len) t[i] else 0;
        }
    }.f;
    while (at < text.len) {
        if (text[at] == 0) break;
        if (isSpace(text[at])) {
            at += 1;
            continue;
        }
        if (out.count >= max_fields) return false;
        const start = out.used;
        out.sources[out.count] = @intCast(at);
        var kind: FieldType = undefined;
        const first = text[at];
        if (isDigit(first)) {
            if (!out.append(first)) return false;
            at += 1;
            while (isDigit(peek(text, at))) : (at += 1) if (!out.append(text[at])) return false;
            const c = peek(text, at);
            if (c == ':') {
                kind = .time;
                if (!out.append(c)) return false;
                at += 1;
                while (isDigit(peek(text, at)) or peek(text, at) == ':' or peek(text, at) == '.') : (at += 1) if (!out.append(text[at])) return false;
            } else if (c == '-' or c == '/' or c == '.') {
                const delim = c;
                if (!out.append(c)) return false;
                at += 1;
                if (isDigit(peek(text, at))) {
                    kind = if (delim == '.') .number else .date;
                    while (isDigit(peek(text, at))) : (at += 1) if (!out.append(text[at])) return false;
                    if (peek(text, at) == delim) {
                        kind = .date;
                        if (!out.append(delim)) return false;
                        at += 1;
                        while (isDigit(peek(text, at)) or peek(text, at) == delim) : (at += 1) if (!out.append(text[at])) return false;
                    }
                } else {
                    kind = .date;
                    while (isAlnum(peek(text, at)) or peek(text, at) == delim) : (at += 1) if (!out.append(toLower(text[at]))) return false;
                }
            } else kind = .number;
        } else if (first == '.') {
            if (!out.append(first)) return false;
            at += 1;
            while (isDigit(peek(text, at))) : (at += 1) if (!out.append(text[at])) return false;
            kind = .number;
        } else if (isAlpha(first)) {
            kind = .string;
            if (!out.append(toLower(first))) return false;
            at += 1;
            while (isAlpha(peek(text, at))) : (at += 1) if (!out.append(toLower(text[at]))) return false;
            var is_date = false;
            const c = peek(text, at);
            if (c == '-' or c == '/' or c == '.') {
                is_date = true;
            } else if (c == '+' or isDigit(c)) {
                if (searchTokens(out.buffer[start..out.used]) == null) is_date = true;
            }
            if (is_date) {
                kind = .date;
                while (true) {
                    if (!out.append(toLower(text[at]))) return false;
                    at += 1;
                    const n = peek(text, at);
                    if (!(n == '+' or n == '-' or n == '/' or n == '_' or n == '.' or n == ':' or isAlnum(n))) break;
                }
            }
        } else if (first == '+' or first == '-') {
            if (!out.append(first)) return false;
            at += 1;
            while (at < text.len and isSpace(text[at])) at += 1;
            if (isDigit(peek(text, at))) {
                kind = .tz;
                if (!out.append(text[at])) return false;
                at += 1;
                while (isDigit(peek(text, at)) or peek(text, at) == ':' or peek(text, at) == '.' or peek(text, at) == '-') : (at += 1) if (!out.append(text[at])) return false;
            } else if (isAlpha(peek(text, at))) {
                kind = .special;
                if (!out.append(toLower(text[at]))) return false;
                at += 1;
                while (isAlpha(peek(text, at))) : (at += 1) if (!out.append(toLower(text[at]))) return false;
            } else return false;
        } else if (isPunct(first)) {
            at += 1;
            continue;
        } else return false;
        out.starts[out.count] = @intCast(start);
        out.lens[out.count] = @intCast(out.used - start);
        out.types[out.count] = kind;
        // The NUL each field ends with.
        out.used += 1;
        out.count += 1;
    }
    return true;
}

// ---- number helpers -------------------------------------------------------

const Parsed = struct { value: i64, end: usize, range: bool = false };

/// strtoint / strtoi64 (base 10): leading spaces, a sign, digits. `end`
/// is 0 when no digits were read; `range` reports ERANGE.
fn strtoint(text: []const u8, comptime wide: bool) Parsed {
    var at: usize = 0;
    while (at < text.len and isSpace(text[at])) at += 1;
    var negative = false;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) {
        negative = text[at] == '-';
        at += 1;
    }
    const digits_start = at;
    var value: i128 = 0;
    var range = false;
    while (at < text.len and isDigit(text[at])) : (at += 1) {
        if (value < (1 << 70)) value = value * 10 + (text[at] - '0');
    }
    if (at == digits_start) return .{ .value = 0, .end = 0 };
    if (negative) value = -value;
    const low: i128 = if (wide) std.math.minInt(i64) else std.math.minInt(i32);
    const high: i128 = if (wide) std.math.maxInt(i64) else std.math.maxInt(i32);
    if (value < low or value > high) {
        range = true;
        value = if (value < 0) low else high;
    }
    return .{ .value = @intCast(value), .end = at, .range = range };
}

/// atoi of a digit run.
fn atoi(text: []const u8) i64 {
    return strtoint(text, false).value;
}

/// rint (round half to even).
fn rint(x: f64) f64 {
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5) return 2.0 * @round(x / 2.0);
    return r;
}

/// ParseFraction: `text` starts at '.'; digits only after it.
fn parseFraction(text: []const u8) ?f64 {
    if (text.len == 1) return 0;
    for (text[1..]) |byte| if (!isDigit(byte)) return null;
    return std.fmt.parseFloat(f64, text) catch null;
}

/// ParseFractionalSecond.
fn parseFractionalSecond(text: []const u8) ?i64 {
    const frac = parseFraction(text) orelse return null;
    return @intFromFloat(rint(frac * 1000000.0));
}

fn indexOf(text: []const u8, byte: u8) ?usize {
    return std.mem.indexOfScalar(u8, text, byte);
}

// ---- calendar -------------------------------------------------------------

pub fn date2j(year: i64, month: i64, day: i64) i64 {
    var y = year;
    var mo = month;
    if (mo > 2) {
        mo += 1;
        y += 4800;
    } else {
        mo += 13;
        y += 4799;
    }
    const century = @divTrunc(y, 100);
    var julian = y * 365 - 32167;
    julian += @divTrunc(y, 4) - century + @divTrunc(century, 4);
    julian += @divTrunc(7834 * mo, 256) + day;
    return julian;
}

pub fn j2date(jd: i64, tm: *Tm) void {
    var julian: u32 = @truncate(@as(u64, @bitCast(jd)));
    julian +%= 32044;
    var quad: u32 = julian / 146097;
    const extra: u32 = (julian -% quad *% 146097) *% 4 +% 3;
    julian +%= 60 +% quad *% 3 +% extra / 146097;
    quad = julian / 1461;
    julian -%= quad *% 1461;
    var y: i64 = @intCast(julian *% 4 / 1461);
    julian = (if (y != 0) (julian +% 305) % 365 else (julian +% 306) % 366) +% 123;
    y += @as(i64, quad) * 4;
    tm.year = y - 4800;
    quad = julian *% 2141 / 65536;
    tm.mday = @as(i64, julian) - @divTrunc(7834 * @as(i64, quad), 256);
    tm.mon = @mod(@as(i64, quad) + 10, 12) + 1;
}

pub const postgres_epoch_jdate: i64 = 2451545;

fn isLeap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

const day_tab = [2][13]i64{
    .{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31, 0 },
    .{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31, 0 },
};

/// IS_VALID_JULIAN.
pub fn validJulian(year: i64, month: i64) bool {
    return (year > -4713 or (year == -4713 and month >= 11)) and (year < 5874898 or (year == 5874898 and month < 6));
}

/// The session-zone wall clock of the transaction start (GetCurrentDateTime).
fn currentTm(ctx: *const Context) ?Tm {
    const now = ctx.now_us orelse return null;
    const local = temporal.toLocal(ctx.zone, now);
    const days = @divFloor(local, temporal.usecs_per_day);
    const civil = temporal.civilOf(days);
    const time = local - days * temporal.usecs_per_day;
    return .{
        .year = civil.year,
        .mon = civil.month,
        .mday = civil.day,
        .hour = @divTrunc(time, temporal.usecs_per_hour),
        .min = @divTrunc(@mod(time, temporal.usecs_per_hour), temporal.usecs_per_minute),
        .sec = @divTrunc(@mod(time, temporal.usecs_per_minute), temporal.usecs_per_second),
        .fsec = @mod(time, temporal.usecs_per_second),
        .isdst = 0,
    };
}

/// Local microseconds of tm's fields (date2j based); null past the range.
fn localOf(tm: *const Tm) ?i64 {
    if (!validJulian(tm.year, tm.mon)) return null;
    const days = date2j(tm.year, tm.mon, tm.mday) - postgres_epoch_jdate;
    const time = ((tm.hour * 60 + tm.min) * 60 + tm.sec) * temporal.usecs_per_second;
    const product = @mulWithOverflow(days, temporal.usecs_per_day);
    if (product[1] != 0) return null;
    const sum = @addWithOverflow(product[0], time);
    if (sum[1] != 0) return null;
    return sum[0];
}

/// DetermineTimeZoneOffset: seconds WEST for tm's local time in `zone`
/// (0 when tm is outside the range zones handle).
fn determineOffset(tm: *Tm, zone: *const Zone) i32 {
    const local = localOf(tm) orelse {
        tm.isdst = 0;
        return 0;
    };
    const utc = temporal.toUtc(zone, local) catch {
        tm.isdst = 0;
        return 0;
    };
    const west = @divFloor(utc - local, temporal.usecs_per_second);
    tm.isdst = 0;
    return @intCast(std.math.clamp(west, -200000, 200000));
}

/// DetermineTimeZoneAbbrevOffset.
fn determineAbbrevOffset(tm: *Tm, abbrev: []const u8, zone: *const Zone) i32 {
    const west = determineOffset(tm, zone);
    const local = localOf(tm) orelse return west;
    const probe = local + @as(i64, west) * temporal.usecs_per_second;
    var upper: [16]u8 = undefined;
    const name = upperName(abbrev, &upper);
    if (temporal.zoneInterpretAbbrev(zone, name, probe)) |info| {
        tm.isdst = if (info.dst) 1 else 0;
        return -info.offset;
    }
    return west;
}

fn upperName(text: []const u8, out: *[16]u8) []const u8 {
    const length = @min(text.len, out.len);
    for (text[0..length], 0..) |byte, index| out[index] = if (byte >= 'a' and byte <= 'z') byte - 32 else byte;
    return out[0..length];
}

// ---- field decoders ---------------------------------------------------------

/// DecodeNumberField: concatenated date or time digits. Returns the
/// field kind found (date or time).
/// Null for bad input (DTERR_BAD_FORMAT).
fn decodeNumberField(text_in: []const u8, fmask: u32, tmask: *u32, tm: *Tm, is2digits: *bool) ?FieldType {
    var text = text_in;
    for (text) |byte| if (!(isDigit(byte) or byte == '.')) return null;
    if (indexOf(text, '.')) |dot| {
        tm.fsec = parseFractionalSecond(text[dot..]) orelse return null;
        text = text[0..dot];
    } else if ((fmask & date_m) != date_m) {
        if (text.len >= 6) {
            tmask.* = date_m;
            tm.mday = atoi(text[text.len - 2 ..]);
            tm.mon = atoi(text[text.len - 4 .. text.len - 2]);
            tm.year = atoi(text[0 .. text.len - 4]);
            if (text.len - 4 == 2) is2digits.* = true;
            return .date;
        }
    }
    if ((fmask & time_m) != time_m) {
        if (text.len == 6) {
            tmask.* = time_m;
            tm.sec = atoi(text[4..6]);
            tm.min = atoi(text[2..4]);
            tm.hour = atoi(text[0..2]);
            return .time;
        } else if (text.len == 4) {
            tmask.* = time_m;
            tm.sec = 0;
            tm.min = atoi(text[2..4]);
            tm.hour = atoi(text[0..2]);
            return .time;
        }
    }
    return null;
}

/// DecodeNumber: one numeric field in the context of those before it.
fn decodeNumber(text: []const u8, have_text_month: bool, fmask: u32, tmask: *u32, tm: *Tm, is2digits: *bool, order: temporal.DateOrder) ?Failure {
    tmask.* = 0;
    const parsed = strtoint(text, false);
    if (parsed.range) return .field_overflow;
    if (parsed.end == 0) return .bad_format;
    const val = parsed.value;
    const rest = text[parsed.end..];
    if (rest.len != 0 and rest[0] == '.') {
        if (parsed.end > 2) {
            if (decodeNumberField(text, fmask | date_m, tmask, tm, is2digits) == null) return .bad_format;
            return null;
        }
        tm.fsec = parseFractionalSecond(rest) orelse return .bad_format;
    } else if (rest.len != 0) return .bad_format;

    const flen = text.len;
    if (flen == 3 and (fmask & date_m) == m(YEAR) and val >= 1 and val <= 366) {
        tmask.* = m(DOY) | m(MONTH) | m(DAY);
        tm.yday = val;
        return null;
    }
    switch (fmask & date_m) {
        0 => {
            if (flen >= 3 or order == .ymd) {
                tmask.* = m(YEAR);
                tm.year = val;
            } else if (order == .dmy) {
                tmask.* = m(DAY);
                tm.mday = val;
            } else {
                tmask.* = m(MONTH);
                tm.mon = val;
            }
        },
        m(YEAR) => {
            tmask.* = m(MONTH);
            tm.mon = val;
        },
        m(MONTH) => {
            if (have_text_month) {
                if (flen >= 3 or order == .ymd) {
                    tmask.* = m(YEAR);
                    tm.year = val;
                } else {
                    tmask.* = m(DAY);
                    tm.mday = val;
                }
            } else {
                tmask.* = m(DAY);
                tm.mday = val;
            }
        },
        m(YEAR) | m(MONTH) => {
            if (have_text_month) {
                if (flen >= 3 and is2digits.*) {
                    tmask.* = m(DAY);
                    tm.mday = tm.year;
                    tm.year = val;
                    is2digits.* = false;
                } else {
                    tmask.* = m(DAY);
                    tm.mday = val;
                }
            } else {
                tmask.* = m(DAY);
                tm.mday = val;
            }
        },
        m(DAY) => {
            tmask.* = m(MONTH);
            tm.mon = val;
        },
        m(MONTH) | m(DAY) => {
            tmask.* = m(YEAR);
            tm.year = val;
        },
        m(YEAR) | m(MONTH) | m(DAY) => {
            if (decodeNumberField(text, fmask, tmask, tm, is2digits) == null) return .bad_format;
            return null;
        },
        else => return .bad_format,
    }
    if (tmask.* == m(YEAR)) is2digits.* = flen <= 2;
    return null;
}

/// DecodeDate: a date field with delimiters (and maybe a month name).
fn decodeDate(text: []const u8, fmask_in: u32, tmask: *u32, is2digits: *bool, tm: *Tm, order: temporal.DateOrder) ?Failure {
    var fmask = fmask_in;
    tmask.* = 0;
    var starts: [max_fields]usize = undefined;
    var ends: [max_fields]usize = undefined;
    var done: [max_fields]bool = @splat(false);
    var nf: usize = 0;
    var at: usize = 0;
    while (at < text.len and nf < max_fields) {
        while (at < text.len and !isAlnum(text[at])) at += 1;
        if (at >= text.len) return .bad_format;
        starts[nf] = at;
        if (isDigit(text[at])) {
            while (at < text.len and isDigit(text[at])) at += 1;
        } else if (isAlpha(text[at])) {
            while (at < text.len and isAlpha(text[at])) at += 1;
        }
        ends[nf] = at;
        if (at < text.len) at += 1;
        nf += 1;
    }
    var have_text_month = false;
    for (0..nf) |i| {
        const f = text[starts[i]..ends[i]];
        if (f.len != 0 and isAlpha(f[0])) {
            const token = searchTokens(f);
            const ty: u8 = if (token) |t| t.type else UNKNOWN_FIELD;
            if (ty == IGNORE_DTF) continue;
            const dmask = @as(u32, 1) << @intCast(ty);
            if (ty != MONTH) return .bad_format;
            tm.mon = token.?.value;
            have_text_month = true;
            if (fmask & dmask != 0) return .bad_format;
            fmask |= dmask;
            tmask.* |= dmask;
            done[i] = true;
        }
    }
    for (0..nf) |i| {
        if (done[i]) continue;
        const f = text[starts[i]..ends[i]];
        if (f.len == 0) return .bad_format;
        var dmask: u32 = 0;
        if (decodeNumber(f, have_text_month, fmask, &dmask, tm, is2digits, order)) |failure| return failure;
        if (fmask & dmask != 0) return .bad_format;
        fmask |= dmask;
        tmask.* |= dmask;
    }
    if ((fmask & ~(m(DOY) | m(TZ))) != date_m) return .bad_format;
    return null;
}

/// DecodeTimeCommon / DecodeTime: hh:mm[:ss[.fff]] or mm:ss.fff.
fn decodeTime(text: []const u8, tmask: *u32, tm: *Tm) ?Failure {
    tmask.* = time_m;
    const hour = strtoint(text, true);
    if (hour.range) return .field_overflow;
    var at = hour.end;
    if (at >= text.len or text[at] != ':') return .bad_format;
    const minute = strtoint(text[at + 1 ..], false);
    if (minute.range) return .field_overflow;
    at = if (minute.end == 0) at + 1 else at + 1 + minute.end;
    var h = hour.value;
    var mi = minute.value;
    var sec: i64 = 0;
    var fsec: i64 = 0;
    if (at >= text.len) {
        sec = 0;
    } else if (text[at] == '.') {
        fsec = parseFractionalSecond(text[at..]) orelse return .bad_format;
        if (h > std.math.maxInt(i32) or h < std.math.minInt(i32)) return .field_overflow;
        sec = mi;
        mi = h;
        h = 0;
    } else if (text[at] == ':') {
        const second = strtoint(text[at + 1 ..], false);
        if (second.range) return .field_overflow;
        sec = second.value;
        at = if (second.end == 0) at + 1 else at + 1 + second.end;
        if (at < text.len) {
            if (text[at] == '.') {
                fsec = parseFractionalSecond(text[at..]) orelse return .bad_format;
            } else return .bad_format;
        }
    } else return .bad_format;
    if (h < 0 or mi < 0 or mi > 59 or sec < 0 or sec > 60 or fsec < 0 or fsec > 1000000) return .field_overflow;
    if (h > std.math.maxInt(i32)) return .field_overflow;
    tm.hour = h;
    tm.min = mi;
    tm.sec = sec;
    tm.fsec = fsec;
    return null;
}

/// DecodeTimezone for callers (parse_sane_timezone): seconds WEST.
pub fn numericTimezone(text: []const u8, tzp: *i32) ?Failure {
    return decodeTimezone(text, tzp);
}

/// DecodeTimezone: +-hh[:mm[:ss]] or +-hhmm; seconds WEST.
fn decodeTimezone(text: []const u8, tzp: *i32) ?Failure {
    if (text.len == 0 or (text[0] != '+' and text[0] != '-')) return .bad_format;
    const hour = strtoint(text[1..], false);
    if (hour.range) return .tzdisp_overflow;
    var at: usize = 1 + hour.end;
    var hr = hour.value;
    var min: i64 = 0;
    var sec: i64 = 0;
    if (hour.end == 0) at = 1;
    if (at < text.len and text[at] == ':') {
        const minute = strtoint(text[at + 1 ..], false);
        if (minute.range) return .tzdisp_overflow;
        min = minute.value;
        at = if (minute.end == 0) at + 1 else at + 1 + minute.end;
        if (at < text.len and text[at] == ':') {
            const second = strtoint(text[at + 1 ..], false);
            if (second.range) return .tzdisp_overflow;
            sec = second.value;
            at = if (second.end == 0) at + 1 else at + 1 + second.end;
        }
    } else if (at >= text.len and text.len > 3) {
        min = @rem(hr, 100);
        hr = @divTrunc(hr, 100);
    } else min = 0;
    if (hr < 0 or hr > 15) return .tzdisp_overflow;
    if (min < 0 or min >= 60) return .tzdisp_overflow;
    if (sec < 0 or sec >= 60) return .tzdisp_overflow;
    var tz: i64 = (hr * 60 + min) * 60 + sec;
    if (text[0] == '-') tz = -tz;
    tzp.* = @intCast(-tz);
    if (at < text.len) return .bad_format;
    return null;
}

/// DecodeTimezoneAbbrev result: TZ/DTZ (east `offset`), DYNTZ (`zone`)
/// or UNKNOWN_FIELD.
const AbbrevResult = struct { type: u8 = UNKNOWN_FIELD, offset: i32 = 0, dynamic_session: bool = false, zone_name: []const u8 = "" };

fn decodeTimezoneAbbrev(token: []const u8, ctx: *const Context) AbbrevResult {
    var upper: [16]u8 = undefined;
    if (token.len <= 16) {
        const name = upperName(token, &upper);
        if (temporal.zoneAbbrevKnown(ctx.zone, name)) |known| {
            if (known.fixed) return .{ .type = if (known.dst) DTZ else TZ, .offset = known.offset };
            return .{ .type = DYNTZ, .dynamic_session = true };
        }
    }
    const entry = searchAbbrevs(token) orelse return .{};
    if (entry.zone.len != 0) return .{ .type = DYNTZ, .zone_name = entry.zone };
    return .{ .type = if (entry.dst) DTZ else TZ, .offset = entry.offset };
}

/// DecodeTimezoneAbbrevPrefix: the longest prefix (at most TOKMAXLEN
/// letters) of `text` that is a zone abbreviation, the session zone's own
/// first. A fixed abbreviation gives its `offset` (seconds east); a dynamic
/// one its `zone`, whose meaning the caller resolves at the parsed time.
pub const AbbrevPrefix = struct { len: usize = 0, offset: i32 = 0, dynamic: bool = false, zone: Zone = .{} };

/// The longest fixed-offset abbreviation of the default set that `text`
/// starts with (seconds east of UTC); len 0 when none. No session zone:
/// SQL/JSON .datetime() reads its input this way (round 11 json).
pub fn fixedAbbrevPrefix(text: []const u8) AbbrevPrefix {
    var low: [10]u8 = undefined;
    var len: usize = 0;
    while (len < low.len and len < text.len and isAlpha(text[len])) : (len += 1) low[len] = toLower(text[len]);
    while (len > 0) : (len -= 1) {
        if (searchAbbrevs(low[0..len])) |entry| if (entry.zone.len == 0) return .{ .len = len, .offset = entry.offset };
    }
    return .{};
}

pub fn timezoneAbbrevPrefix(text: []const u8, ctx: *const Context) AbbrevPrefix {
    var low: [10]u8 = undefined;
    var len: usize = 0;
    while (len < low.len and len < text.len and isAlpha(text[len])) : (len += 1) low[len] = toLower(text[len]);
    while (len > 0) : (len -= 1) {
        var upper: [16]u8 = undefined;
        const name = upperName(low[0..len], &upper);
        if (temporal.zoneAbbrevKnown(ctx.zone, name)) |known| {
            if (known.fixed) return .{ .len = len, .offset = known.offset };
            return .{ .len = len, .dynamic = true, .zone = ctx.zone.* };
        }
        if (searchAbbrevs(low[0..len])) |entry| {
            if (entry.zone.len == 0) return .{ .len = len, .offset = entry.offset };
            var zone: Zone = .{};
            if (lookupZone(ctx, entry.zone, &zone)) return .{ .len = len, .dynamic = true, .zone = zone };
        }
    }
    return .{};
}

/// DecodeTimezoneName's abbreviation step: `name` (any case) as a whole
/// zone abbreviation, the session zone's own first; len 0 when it is not
/// one (the caller then tries a full zone name).
pub fn timezoneAbbrevName(name: []const u8, ctx: *const Context) AbbrevPrefix {
    var low: [16]u8 = undefined;
    if (name.len == 0 or name.len > low.len) return .{};
    for (name, 0..) |byte, index| low[index] = toLower(byte);
    const found = decodeTimezoneAbbrev(low[0..name.len], ctx);
    switch (found.type) {
        TZ, DTZ => return .{ .len = name.len, .offset = found.offset },
        DYNTZ => {
            if (found.dynamic_session) return .{ .len = name.len, .dynamic = true, .zone = ctx.zone.* };
            var zone: Zone = .{};
            if (lookupZone(ctx, found.zone_name, &zone)) return .{ .len = name.len, .dynamic = true, .zone = zone };
            return .{};
        },
        else => return .{},
    }
}

/// DetermineTimeZoneAbbrevOffsetTS: seconds EAST that the abbreviation
/// `name` of `zone` means at the instant `utc_us` (the zone's own offset
/// there when the abbreviation is not in use then).
pub fn abbrevOffsetAt(name: []const u8, zone: *const Zone, utc_us: i64) i32 {
    var upper: [16]u8 = undefined;
    if (temporal.zoneInterpretAbbrev(zone, upperName(name, &upper), utc_us)) |info| return info.offset;
    return temporal.offsetAt(zone, utc_us);
}

/// DetermineTimeZoneAbbrevOffset for local microseconds: seconds WEST.
pub fn abbrevOffsetLocal(name: []const u8, zone: *const Zone, local_us: i64) i32 {
    var tm: Tm = .{};
    const days = @divFloor(local_us, temporal.usecs_per_day);
    var time = local_us - days * temporal.usecs_per_day;
    j2date(days + postgres_epoch_jdate, &tm);
    tm.hour = @divTrunc(time, temporal.usecs_per_hour);
    time -= tm.hour * temporal.usecs_per_hour;
    tm.min = @divTrunc(time, temporal.usecs_per_minute);
    time -= tm.min * temporal.usecs_per_minute;
    tm.sec = @divTrunc(time, temporal.usecs_per_second);
    tm.fsec = time - tm.sec * temporal.usecs_per_second;
    return determineAbbrevOffset(&tm, name, zone);
}

/// DetermineTimeZoneOffset: seconds WEST for tm's local time in `zone`.
pub fn timeZoneOffset(tm: *Tm, zone: *const Zone) i32 {
    return determineOffset(tm, zone);
}

/// DetermineTimeZoneAbbrevOffset: seconds WEST for `abbrev` at tm's time.
pub fn timeZoneAbbrevOffset(tm: *Tm, abbrev: []const u8, zone: *const Zone) i32 {
    return determineAbbrevOffset(tm, abbrev, zone);
}

fn lookupZone(ctx: *const Context, name: []const u8, out: *Zone) bool {
    const lookup = ctx.resolver.lookup orelse return false;
    lookup(ctx.resolver.context, name, out) catch return false;
    return true;
}

/// A zone name field: pg_tzset matches names case-insensitively, so the
/// input's own spelling is tried before the lower-cased field (a resolver
/// without a case-insensitive index, such as a bare zoneinfo directory,
/// then still finds 'America/New_York').
fn lookupZoneField(ctx: *const Context, fields: *const Fields, index: usize, out: *Zone) bool {
    const kind = fields.types[index];
    if (kind == .date or kind == .string) {
        const spelled = fields.spelled(index);
        if (!types.same(spelled, fields.buffer[fields.starts[index]..][0..fields.lens[index]]) and lookupZone(ctx, spelled, out)) return true;
    }
    return lookupZone(ctx, fields.buffer[fields.starts[index]..][0..fields.lens[index]], out);
}

// ---- ValidateDate ---------------------------------------------------------

fn validateDate(fmask: u32, isjulian: bool, is2digits: bool, bc: bool, tm: *Tm) ?Failure {
    if (fmask & m(YEAR) != 0) {
        if (isjulian) {} else if (bc) {
            if (tm.year <= 0) return .field_overflow;
            tm.year = -(tm.year - 1);
        } else if (is2digits) {
            if (tm.year < 0) return .field_overflow;
            if (tm.year < 70) tm.year += 2000 else if (tm.year < 100) tm.year += 1900;
        } else {
            if (tm.year <= 0) return .field_overflow;
        }
    }
    if (fmask & m(DOY) != 0) {
        j2date(date2j(tm.year, 1, 1) + tm.yday - 1, tm);
    }
    if (fmask & m(MONTH) != 0) {
        if (tm.mon < 1 or tm.mon > 12) return .md_overflow;
    }
    if (fmask & m(DAY) != 0) {
        if (tm.mday < 1 or tm.mday > 31) return .md_overflow;
    }
    if ((fmask & date_m) == date_m) {
        if (tm.mday > day_tab[@intFromBool(isLeap(tm.year))][@intCast(tm.mon - 1)]) return .field_overflow;
    }
    return null;
}

/// time_overflows.
fn timeOverflows(tm: *const Tm) bool {
    if (tm.hour < 0 or tm.hour > 24 or tm.min < 0 or tm.min >= 60 or tm.sec < 0 or tm.sec > 60 or tm.fsec < 0 or tm.fsec > 1000000) return true;
    return (((tm.hour * 60 + tm.min) * 60 + tm.sec) * 1000000 + tm.fsec) > temporal.usecs_per_day;
}

/// dt2time of a fraction of a day in microseconds.
fn dayFraction(time_us: f64, tm: *Tm) void {
    var time: i64 = @intFromFloat(time_us);
    tm.hour = @divTrunc(time, temporal.usecs_per_hour);
    time -= tm.hour * temporal.usecs_per_hour;
    tm.min = @divTrunc(time, temporal.usecs_per_minute);
    time -= tm.min * temporal.usecs_per_minute;
    tm.sec = @divTrunc(time, temporal.usecs_per_second);
    tm.fsec = time - tm.sec * temporal.usecs_per_second;
}

// ---- DecodeDateTime -------------------------------------------------------

/// DecodeDateTime over parsed fields (`want_tz`: the caller takes a zone).
pub fn decodeDateTime(fields: *Fields, ctx: *const Context) Outcome {
    var tm: Tm = .{};
    var dtype: Dtype = .date;
    var tz: i32 = 0;
    var fmask: u32 = 0;
    var tmask: u32 = 0;
    var ptype: i32 = 0;
    var mer: i32 = HR24;
    var have_text_month = false;
    var isjulian = false;
    var is2digits = false;
    var bc = false;
    var named_zone: Zone = .{};
    var have_named = false;
    var abbrev_zone: Zone = .{};
    var have_abbrev_zone = false;
    var abbrev: []const u8 = "";

    var i: usize = 0;
    while (i < fields.count) : (i += 1) {
        const field = fields.field(i);
        switch (fields.types[i]) {
            .date => {
                if (ptype == unit_julian) {
                    const parsed = strtoint(field, false);
                    if (parsed.range or parsed.value < 0) return .{ .failed = .field_overflow };
                    j2date(parsed.value, &tm);
                    isjulian = true;
                    if (decodeTimezone(field[parsed.end..], &tz)) |f| return .{ .failed = f };
                    tmask = date_m | time_m | m(TZ);
                    ptype = 0;
                } else if (ptype != 0 or (fmask & (m(MONTH) | m(DAY))) == (m(MONTH) | m(DAY))) {
                    if (isDigit(field[0]) or ptype != 0) {
                        if (ptype != 0) {
                            if (ptype != unit_time) return .{ .failed = .bad_format };
                            ptype = 0;
                        }
                        if ((fmask & time_m) == time_m) return .{ .failed = .bad_format };
                        const dash = indexOf(field, '-') orelse return .{ .failed = .bad_format };
                        if (decodeTimezone(field[dash..], &tz)) |f| return .{ .failed = f };
                        if (decodeNumberField(field[0..dash], fmask, &tmask, &tm, &is2digits) == null) return .{ .failed = .bad_format };
                        tmask |= m(TZ);
                    } else {
                        if (!lookupZoneField(ctx, fields, i, &named_zone)) return .{ .failed = .bad_timezone };
                        have_named = true;
                        tmask = m(TZ);
                    }
                } else {
                    if (decodeDate(field, fmask, &tmask, &is2digits, &tm, ctx.order)) |f| return .{ .failed = f };
                }
            },
            .time => {
                if (ptype != 0) {
                    if (ptype != unit_time) return .{ .failed = .bad_format };
                    ptype = 0;
                }
                if (decodeTime(field, &tmask, &tm)) |f| return .{ .failed = f };
                if (timeOverflows(&tm)) return .{ .failed = .field_overflow };
            },
            .tz => {
                var zone_west: i32 = 0;
                if (decodeTimezone(field, &zone_west)) |f| return .{ .failed = f };
                tz = zone_west;
                tmask = m(TZ);
            },
            .number => {
                if (ptype != 0) {
                    const parsed = strtoint(field, false);
                    if (parsed.range) return .{ .failed = .field_overflow };
                    const rest = field[parsed.end..];
                    if (rest.len != 0 and rest[0] != '.') return .{ .failed = .bad_format };
                    switch (ptype) {
                        unit_julian => {
                            if (parsed.value < 0) return .{ .failed = .field_overflow };
                            tmask = date_m;
                            j2date(parsed.value, &tm);
                            isjulian = true;
                            if (rest.len != 0) {
                                const fraction = parseFraction(rest) orelse return .{ .failed = .bad_format };
                                dayFraction(fraction * @as(f64, @floatFromInt(temporal.usecs_per_day)), &tm);
                                tmask |= time_m;
                            }
                        },
                        unit_time => {
                            if (decodeNumberField(field, fmask | date_m, &tmask, &tm, &is2digits) == null) return .{ .failed = .bad_format };
                            if (tmask != time_m) return .{ .failed = .bad_format };
                        },
                        else => return .{ .failed = .bad_format },
                    }
                    ptype = 0;
                    dtype = .date;
                } else {
                    const flen = field.len;
                    const dot = indexOf(field, '.');
                    if (dot != null and (fmask & date_m) == 0) {
                        if (decodeDate(field, fmask, &tmask, &is2digits, &tm, ctx.order)) |f| return .{ .failed = f };
                    } else if (dot != null and dot.? > 2) {
                        if (decodeNumberField(field, fmask, &tmask, &tm, &is2digits) == null) return .{ .failed = .bad_format };
                    } else if (flen >= 6 and ((fmask & date_m) == 0 or (fmask & time_m) == 0)) {
                        if (decodeNumberField(field, fmask, &tmask, &tm, &is2digits) == null) return .{ .failed = .bad_format };
                    } else {
                        if (decodeNumber(field, have_text_month, fmask, &tmask, &tm, &is2digits, ctx.order)) |f| return .{ .failed = f };
                    }
                }
            },
            .string, .special => {
                const zone_abbrev = decodeTimezoneAbbrev(field, ctx);
                var ty: u8 = zone_abbrev.type;
                var val: i32 = zone_abbrev.offset;
                if (ty == UNKNOWN_FIELD) {
                    if (searchTokens(field)) |token| {
                        ty = token.type;
                        val = token.value;
                    }
                }
                if (ty == IGNORE_DTF) continue;
                tmask = @as(u32, 1) << @intCast(ty);
                switch (ty) {
                    RESERV => switch (@as(Reserved, @enumFromInt(val))) {
                        .now => {
                            tmask = date_m | time_m | m(TZ);
                            dtype = .date;
                            const now = ctx.now_us orelse return .{ .failed = .clock_unavailable };
                            tm = currentTm(ctx).?;
                            tz = -temporal.offsetAt(ctx.zone, now);
                        },
                        .yesterday, .today, .tomorrow => |which| {
                            tmask = date_m;
                            dtype = .date;
                            const current = currentTm(ctx) orelse return .{ .failed = .clock_unavailable };
                            const delta: i64 = switch (which) {
                                .yesterday => -1,
                                .tomorrow => 1,
                                else => 0,
                            };
                            j2date(date2j(current.year, current.mon, current.mday) + delta, &tm);
                        },
                        .zulu => {
                            tmask = time_m | m(TZ);
                            dtype = .date;
                            tm.hour = 0;
                            tm.min = 0;
                            tm.sec = 0;
                            tz = 0;
                        },
                        .epoch => {
                            tmask = date_m | time_m | m(TZ);
                            dtype = .epoch;
                        },
                        .late => {
                            tmask = date_m | time_m | m(TZ);
                            dtype = .late;
                        },
                        .early => {
                            tmask = date_m | time_m | m(TZ);
                            dtype = .early;
                        },
                    },
                    MONTH => {
                        if ((fmask & m(MONTH)) != 0 and !have_text_month and (fmask & m(DAY)) == 0 and tm.mon >= 1 and tm.mon <= 31) {
                            tm.mday = tm.mon;
                            tmask = m(DAY);
                        }
                        have_text_month = true;
                        tm.mon = val;
                    },
                    DTZMOD => {
                        tmask |= m(DTZ);
                        tm.isdst = 1;
                        tz -= val;
                    },
                    DTZ => {
                        tmask |= m(TZ);
                        tm.isdst = 1;
                        tz = -val;
                    },
                    TZ => {
                        tm.isdst = 0;
                        tz = -val;
                    },
                    DYNTZ => {
                        tmask |= m(TZ);
                        if (zone_abbrev.dynamic_session) {
                            abbrev_zone = ctx.zone.*;
                        } else if (!lookupZone(ctx, zone_abbrev.zone_name, &abbrev_zone)) return .{ .failed = .bad_timezone };
                        have_abbrev_zone = true;
                        abbrev = field;
                    },
                    AMPM => mer = val,
                    ADBC => bc = val == BC,
                    DOW => tm.wday = val,
                    UNITS => {
                        tmask = 0;
                        if (ptype != 0) return .{ .failed = .bad_format };
                        ptype = val;
                    },
                    ISOTIME => {
                        tmask = 0;
                        if ((fmask & date_m) != date_m) return .{ .failed = .bad_format };
                        if (ptype != 0) return .{ .failed = .bad_format };
                        ptype = val;
                    },
                    UNKNOWN_FIELD => {
                        if (!lookupZoneField(ctx, fields, i, &named_zone)) return .{ .failed = .bad_format };
                        have_named = true;
                        tmask = m(TZ);
                    },
                    else => return .{ .failed = .bad_format },
                }
            },
        }
        if (tmask & fmask != 0) return .{ .failed = .bad_format };
        fmask |= tmask;
    }
    if (ptype != 0) return .{ .failed = .bad_format };
    if (dtype == .date) {
        if (validateDate(fmask, isjulian, is2digits, bc, &tm)) |f| return .{ .failed = f };
        if (mer != HR24 and tm.hour > 12) return .{ .failed = .field_overflow };
        if (mer == AM and tm.hour == 12) {
            tm.hour = 0;
        } else if (mer == PM and tm.hour != 12) tm.hour += 12;
        if ((fmask & date_m) != date_m) {
            if ((fmask & time_m) == time_m) return .{ .ok = .{ .dtype = .time, .tm = tm, .tz = tz } };
            return .{ .failed = .bad_format };
        }
        if (have_named) {
            if (fmask & m(DTZMOD) != 0) return .{ .failed = .bad_format };
            tz = determineOffset(&tm, &named_zone);
        }
        if (have_abbrev_zone) {
            if (fmask & m(DTZMOD) != 0) return .{ .failed = .bad_format };
            tz = determineAbbrevOffset(&tm, abbrev, &abbrev_zone);
        }
        if (fmask & m(TZ) == 0) {
            if (fmask & m(DTZMOD) != 0) return .{ .failed = .bad_format };
            tz = determineOffset(&tm, ctx.zone);
        }
    }
    return .{ .ok = .{ .dtype = dtype, .tm = tm, .tz = tz } };
}

// ---- DecodeTimeOnly -------------------------------------------------------

/// DecodeTimeOnly over parsed fields (`want_tz`: time with time zone).
pub fn decodeTimeOnly(fields: *Fields, ctx: *const Context, want_tz: bool) Outcome {
    var tm: Tm = .{};
    var tz: i32 = 0;
    var fmask: u32 = 0;
    var tmask: u32 = 0;
    var ptype: i32 = 0;
    var mer: i32 = HR24;
    var isjulian = false;
    var is2digits = false;
    var bc = false;
    var named_zone: Zone = .{};
    var have_named = false;
    var abbrev_zone: Zone = .{};
    var have_abbrev_zone = false;
    var abbrev: []const u8 = "";
    const nf = fields.count;

    var i: usize = 0;
    while (i < nf) : (i += 1) {
        const field = fields.field(i);
        switch (fields.types[i]) {
            .date => {
                if (i == 0 and nf >= 2 and (fields.types[nf - 1] == .date or fields.types[1] == .time)) {
                    if (decodeDate(field, fmask, &tmask, &is2digits, &tm, ctx.order)) |f| return .{ .failed = f };
                } else {
                    if (isDigit(field[0])) {
                        if ((fmask & time_m) == time_m) return .{ .failed = .bad_format };
                        const dash = indexOf(field, '-') orelse return .{ .failed = .bad_format };
                        if (decodeTimezone(field[dash..], &tz)) |f| return .{ .failed = f };
                        const kind = decodeNumberField(field[0..dash], fmask | date_m, &tmask, &tm, &is2digits) orelse return .{ .failed = .bad_format };
                        fields.types[i] = kind;
                        tmask |= m(TZ);
                    } else {
                        if (!lookupZoneField(ctx, fields, i, &named_zone)) return .{ .failed = .bad_timezone };
                        have_named = true;
                        fields.types[i] = .tz;
                        tmask = m(TZ);
                    }
                }
            },
            .time => {
                if (ptype != 0) {
                    if (ptype != unit_time) return .{ .failed = .bad_format };
                    ptype = 0;
                }
                if (decodeTime(field, &tmask, &tm)) |f| return .{ .failed = f };
            },
            .tz => {
                var zone_west: i32 = 0;
                if (decodeTimezone(field, &zone_west)) |f| return .{ .failed = f };
                tz = zone_west;
                tmask = m(TZ);
            },
            .number => {
                if (ptype != 0) {
                    const parsed = strtoint(field, false);
                    if (parsed.range) return .{ .failed = .field_overflow };
                    const rest = field[parsed.end..];
                    if (rest.len != 0 and rest[0] != '.') return .{ .failed = .bad_format };
                    switch (ptype) {
                        unit_julian => {
                            if (parsed.value < 0) return .{ .failed = .field_overflow };
                            tmask = date_m;
                            j2date(parsed.value, &tm);
                            isjulian = true;
                            if (rest.len != 0) {
                                const fraction = parseFraction(rest) orelse return .{ .failed = .bad_format };
                                dayFraction(fraction * @as(f64, @floatFromInt(temporal.usecs_per_day)), &tm);
                                tmask |= time_m;
                            }
                        },
                        unit_time => {
                            const kind = decodeNumberField(field, fmask | date_m, &tmask, &tm, &is2digits) orelse return .{ .failed = .bad_format };
                            fields.types[i] = kind;
                            if (tmask != time_m) return .{ .failed = .bad_format };
                        },
                        else => return .{ .failed = .bad_format },
                    }
                    ptype = 0;
                } else {
                    const flen = field.len;
                    if (indexOf(field, '.')) |dot| {
                        if (i == 0 and nf >= 2 and fields.types[nf - 1] == .date) {
                            if (decodeDate(field, fmask, &tmask, &is2digits, &tm, ctx.order)) |f| return .{ .failed = f };
                        } else if (dot > 2) {
                            const kind = decodeNumberField(field, fmask | date_m, &tmask, &tm, &is2digits) orelse return .{ .failed = .bad_format };
                            fields.types[i] = kind;
                        } else return .{ .failed = .bad_format };
                    } else if (flen > 4) {
                        const kind = decodeNumberField(field, fmask | date_m, &tmask, &tm, &is2digits) orelse return .{ .failed = .bad_format };
                        fields.types[i] = kind;
                    } else {
                        if (decodeNumber(field, false, fmask | date_m, &tmask, &tm, &is2digits, ctx.order)) |f| return .{ .failed = f };
                    }
                }
            },
            .string, .special => {
                const zone_abbrev = decodeTimezoneAbbrev(field, ctx);
                var ty: u8 = zone_abbrev.type;
                var val: i32 = zone_abbrev.offset;
                if (ty == UNKNOWN_FIELD) {
                    if (searchTokens(field)) |token| {
                        ty = token.type;
                        val = token.value;
                    }
                }
                if (ty == IGNORE_DTF) continue;
                tmask = @as(u32, 1) << @intCast(ty);
                switch (ty) {
                    RESERV => switch (@as(Reserved, @enumFromInt(val))) {
                        .now => {
                            tmask = time_m;
                            const current = currentTm(ctx) orelse return .{ .failed = .clock_unavailable };
                            tm = current;
                        },
                        .zulu => {
                            tmask = time_m | m(TZ);
                            tm.hour = 0;
                            tm.min = 0;
                            tm.sec = 0;
                            tm.isdst = 0;
                        },
                        else => return .{ .failed = .bad_format },
                    },
                    DTZMOD => {
                        tmask |= m(DTZ);
                        tm.isdst = 1;
                        tz -= val;
                    },
                    DTZ => {
                        tmask |= m(TZ);
                        tm.isdst = 1;
                        tz = -val;
                        fields.types[i] = .tz;
                    },
                    TZ => {
                        tm.isdst = 0;
                        tz = -val;
                        fields.types[i] = .tz;
                    },
                    DYNTZ => {
                        tmask |= m(TZ);
                        if (zone_abbrev.dynamic_session) {
                            abbrev_zone = ctx.zone.*;
                        } else if (!lookupZone(ctx, zone_abbrev.zone_name, &abbrev_zone)) return .{ .failed = .bad_timezone };
                        have_abbrev_zone = true;
                        abbrev = field;
                        fields.types[i] = .tz;
                    },
                    AMPM => mer = val,
                    ADBC => bc = val == BC,
                    UNITS, ISOTIME => {
                        tmask = 0;
                        if (ptype != 0) return .{ .failed = .bad_format };
                        ptype = val;
                    },
                    UNKNOWN_FIELD => {
                        if (!lookupZoneField(ctx, fields, i, &named_zone)) return .{ .failed = .bad_format };
                        have_named = true;
                        tmask = m(TZ);
                    },
                    else => return .{ .failed = .bad_format },
                }
            },
        }
        if (tmask & fmask != 0) return .{ .failed = .bad_format };
        fmask |= tmask;
    }
    if (ptype != 0) return .{ .failed = .bad_format };
    if (validateDate(fmask, isjulian, is2digits, bc, &tm)) |f| return .{ .failed = f };
    if (mer != HR24 and tm.hour > 12) return .{ .failed = .field_overflow };
    if (mer == AM and tm.hour == 12) {
        tm.hour = 0;
    } else if (mer == PM and tm.hour != 12) tm.hour += 12;
    if (timeOverflows(&tm)) return .{ .failed = .field_overflow };
    if ((fmask & time_m) != time_m) return .{ .failed = .bad_format };
    if (have_named) {
        if (fmask & m(DTZMOD) != 0) return .{ .failed = .bad_format };
        if (temporal.zoneSingleOffset(&named_zone)) |east| {
            tz = -east;
        } else {
            if ((fmask & date_m) != date_m) return .{ .failed = .bad_format };
            tz = determineOffset(&tm, &named_zone);
        }
    }
    if (have_abbrev_zone) {
        if (fmask & m(DTZMOD) != 0) return .{ .failed = .bad_format };
        var probe: Tm = undefined;
        if ((fmask & date_m) == 0) {
            probe = currentTm(ctx) orelse return .{ .failed = .clock_unavailable };
        } else {
            if ((fmask & date_m) != date_m) return .{ .failed = .bad_format };
            probe = .{ .year = tm.year, .mon = tm.mon, .mday = tm.mday };
        }
        probe.hour = tm.hour;
        probe.min = tm.min;
        probe.sec = tm.sec;
        tz = determineAbbrevOffset(&probe, abbrev, &abbrev_zone);
        tm.isdst = probe.isdst;
    }
    if (want_tz and (fmask & m(TZ)) == 0) {
        if (fmask & m(DTZMOD) != 0) return .{ .failed = .bad_format };
        var probe: Tm = undefined;
        if ((fmask & date_m) == 0) {
            // A zone of one offset (UTC, a fixed offset) needs no date: the
            // clock is not read (sessions without one decode TIMETZ).
            if (temporal.zoneSingleOffset(ctx.zone)) |east| return .{ .ok = .{ .dtype = .time, .tm = tm, .tz = -east } };
            probe = currentTm(ctx) orelse return .{ .failed = .clock_unavailable };
        } else {
            if ((fmask & date_m) != date_m) return .{ .failed = .bad_format };
            probe = .{ .year = tm.year, .mon = tm.mon, .mday = tm.mday };
        }
        probe.hour = tm.hour;
        probe.min = tm.min;
        probe.sec = tm.sec;
        tz = determineOffset(&probe, ctx.zone);
        tm.isdst = probe.isdst;
    }
    return .{ .ok = .{ .dtype = .time, .tm = tm, .tz = tz } };
}

// ---- type input functions -----------------------------------------------

/// What an input function's failure is, for its message.
pub const InputFailure = enum {
    /// invalid input syntax for type T: "x" (22007)
    syntax,
    /// date/time field value out of range: "x" (22008)
    field,
    /// ... plus HINT: Perhaps you need a different "DateStyle" setting.
    field_hint,
    /// time zone displacement out of range: "x" (22009)
    displacement,
    /// time zone "z" not recognized (22023)
    zone,
    /// date out of range: "x" / timestamp out of range: "x" (22008)
    range,
    /// no clock for now/today (0A000)
    clock,
};

pub const DateResult = union(enum) { ok: i32, failed: InputFailure };
pub const TimestampResult = union(enum) { ok: i64, failed: InputFailure };
pub const TimeResult = union(enum) { ok: struct { us: i64, zone: i32 }, failed: InputFailure };

fn inputFailure(failure: Failure) InputFailure {
    return switch (failure) {
        .bad_format => .syntax,
        .field_overflow => .field,
        .md_overflow => .field_hint,
        .tzdisp_overflow => .displacement,
        .bad_timezone => .zone,
        .clock_unavailable => .clock,
    };
}

/// date_in.
pub fn dateIn(text: []const u8, ctx: *const Context) DateResult {
    var fields: Fields = .{};
    if (!parseFields(text, date_work, &fields)) return .{ .failed = .syntax };
    const decoded = switch (decodeDateTime(&fields, ctx)) {
        .ok => |d| d,
        .failed => |f| return .{ .failed = inputFailure(f) },
    };
    var tm = decoded.tm;
    switch (decoded.dtype) {
        .date => {},
        .epoch => return .{ .ok = -@as(i32, @intCast(temporal.unix_epoch_days)) },
        .late => return .{ .ok = temporal.date_no_end },
        .early => return .{ .ok = temporal.date_no_begin },
        .time => return .{ .failed = .syntax },
    }
    if (!validJulian(tm.year, tm.mon)) return .{ .failed = .range };
    const days = date2j(tm.year, tm.mon, tm.mday) - postgres_epoch_jdate;
    if (!temporal.validDate(days)) return .{ .failed = .range };
    tm.fsec = 0;
    return .{ .ok = @intCast(days) };
}

/// timestamp_in (`with_zone` false) and timestamptz_in.
pub fn timestampIn(text: []const u8, with_zone: bool, ctx: *const Context) TimestampResult {
    var fields: Fields = .{};
    if (!parseFields(text, timestamp_work, &fields)) return .{ .failed = .syntax };
    const decoded = switch (decodeDateTime(&fields, ctx)) {
        .ok => |d| d,
        .failed => |f| return .{ .failed = inputFailure(f) },
    };
    const tm = decoded.tm;
    switch (decoded.dtype) {
        .date => {},
        .epoch => return .{ .ok = -temporal.unix_epoch_seconds * temporal.usecs_per_second },
        .late => return .{ .ok = temporal.timestamp_no_end },
        .early => return .{ .ok = temporal.timestamp_no_begin },
        .time => return .{ .failed = .syntax },
    }
    // tm2timestamp.
    if (!validJulian(tm.year, tm.mon)) return .{ .failed = .range };
    const days = date2j(tm.year, tm.mon, tm.mday) - postgres_epoch_jdate;
    const time = (((tm.hour * 60) + tm.min) * 60 + tm.sec) * temporal.usecs_per_second + tm.fsec;
    const product = @mulWithOverflow(days, temporal.usecs_per_day);
    if (product[1] != 0) return .{ .failed = .range };
    const sum = @addWithOverflow(product[0], time);
    if (sum[1] != 0) return .{ .failed = .range };
    var result = sum[0];
    if (with_zone) {
        const shifted = @addWithOverflow(result, @as(i64, decoded.tz) * temporal.usecs_per_second);
        if (shifted[1] != 0) return .{ .failed = .range };
        result = shifted[0];
    }
    if (!temporal.validTimestamp(result)) return .{ .failed = .range };
    return .{ .ok = result };
}

/// time_in (`with_zone` false: the zone is decoded but unused) and
/// timetz_in. `zone` is seconds WEST.
pub fn timeIn(text: []const u8, with_zone: bool, ctx: *const Context) TimeResult {
    var fields: Fields = .{};
    if (!parseFields(text, date_work, &fields)) return .{ .failed = .syntax };
    // time_in also asks for the zone, but discards it: TIME decodes
    // without one, so it needs no clock (a session without a clock reads
    // TIME '12:34:56').
    const decoded = switch (decodeTimeOnly(&fields, ctx, with_zone)) {
        .ok => |d| d,
        .failed => |f| return .{ .failed = inputFailure(f) },
    };
    const tm = decoded.tm;
    const us = (((tm.hour * 60) + tm.min) * 60 + tm.sec) * temporal.usecs_per_second + tm.fsec;
    return .{ .ok = .{ .us = us, .zone = decoded.tz } };
}

/// The zone text of a bad_timezone failure: the first field a zone lookup
/// rejects (for `time zone "x" not recognized`).
pub fn rejectedZone(text: []const u8, ctx: *const Context, out: []u8) []const u8 {
    var fields: Fields = .{};
    if (!parseFields(text, timestamp_work, &fields)) return "";
    for (0..fields.count) |index| {
        const field = fields.field(index);
        if (field.len == 0 or isDigit(field[0])) continue;
        if (fields.types[index] != .date and fields.types[index] != .string) continue;
        var zone: Zone = .{};
        if (searchTokens(field) != null) continue;
        const abbrev = searchAbbrevs(field);
        const name = if (abbrev) |entry| (if (entry.zone.len != 0) entry.zone else continue) else field;
        const found = if (abbrev != null) lookupZone(ctx, name, &zone) else lookupZoneField(ctx, &fields, index, &zone);
        if (!found) {
            const length = @min(name.len, out.len);
            @memcpy(out[0..length], name[0..length]);
            return out[0..length];
        }
    }
    return "";
}
