//! DATE / TIMESTAMP / TIMESTAMPTZ / INTERVAL values (Layer 0, Q03).
//!
//! Representation is PostgreSQL's: DATE is i32 days and TIMESTAMP[TZ] i64
//! microseconds since 2000-01-01 (TIMESTAMPTZ in UTC), INTERVAL is
//! {months, days, microseconds}. +-infinity are the extreme values. Input is
//! ISO 8601 only (`YYYY-MM-DD[( |T)HH:MM[:SS[.frac]]][zone][ BC]`, zone `Z`,
//! `+-HH[[:]MM[[:]SS]]` or a zone name resolved through the session), plus
//! infinity, -infinity and epoch; malformed text is 22007, out-of-range
//! fields or values 22008. Output uses DateStyle ISO and IntervalStyle
//! postgres. Zones are UTC, fixed offsets, POSIX TZ strings or TZif data
//! (tzif.sig); local times in DST gaps/overlaps resolve as PostgreSQL's
//! DetermineTimeZoneOffset does.
const types = @import("types.sig");
const tzif = @import("tzif.sig");
const interval_text = @import("interval_text.sig");
const Error = types.Error;

pub const usecs_per_second: i64 = 1000000;
pub const usecs_per_day: i64 = 86400000000;
pub const usecs_per_hour: i64 = 3600000000;
pub const usecs_per_minute: i64 = 60000000;
/// Days and seconds between 1970-01-01 and 2000-01-01.
pub const unix_epoch_days: i64 = 10957;
pub const unix_epoch_seconds: i64 = 946684800;

pub const date_no_begin: i32 = -2147483648;
pub const date_no_end: i32 = 2147483647;
pub const timestamp_no_begin: i64 = -9223372036854775808;
pub const timestamp_no_end: i64 = 9223372036854775807;
/// PostgreSQL range limits (4714-11-24 BC .. 5874897-12-31 / 294276-12-31).
pub const min_date: i64 = -2451545;
pub const end_date: i64 = 2147483494 - 2451545;
pub const min_timestamp: i64 = -211813488000000000;
pub const end_timestamp: i64 = 9223371331200000000;

pub const Interval = struct {
    months: i32 = 0,
    days: i32 = 0,
    us: i64 = 0,
};

/// PostgreSQL 17's infinite intervals (INTERVAL_NOBEGIN / INTERVAL_NOEND):
/// every field at its minimum or maximum (B12 wave 7, RB-32). Input of
/// exactly those fields reads as infinity, as PostgreSQL's does.
pub const interval_no_begin: Interval = .{ .months = -2147483648, .days = -2147483648, .us = timestamp_no_begin };
pub const interval_no_end: Interval = .{ .months = 2147483647, .days = 2147483647, .us = timestamp_no_end };

pub fn intervalNoBegin(value: Interval) bool {
    return value.months == interval_no_begin.months and value.days == interval_no_begin.days and value.us == interval_no_begin.us;
}

pub fn intervalNoEnd(value: Interval) bool {
    return value.months == interval_no_end.months and value.days == interval_no_end.days and value.us == interval_no_end.us;
}

pub fn finiteInterval(value: Interval) bool {
    return !intervalNoBegin(value) and !intervalNoEnd(value);
}

/// A session time zone. `offset` is seconds EAST of UTC (fixed zones).
pub const Zone = struct {
    kind: enum(u8) { utc, fixed, posix, tzif } = .utc,
    offset: i32 = 0,
    posix: tzif.Posix = .{},
    /// Validated TZif bytes owned by the caller (kind tzif).
    bytes: []const u8 = &.{},
    /// A fixed zone spelled as a TZ string: its abbreviation is
    /// posix.std_name (possibly empty, as for '+02:00'), not the offset.
    named: bool = false,
};

/// Caller-supplied zone-name lookup (store/RAMSQL zone provider).
pub const Resolver = struct {
    context: ?*anyopaque = null,
    lookup: ?*const fn (?*anyopaque, []const u8, *Zone) Error!void = null,
};

/// Whether `zone` has one UTC offset at every date (a time-of-day input
/// may then name it without a date).
pub fn fixedOffset(zone: *const Zone) bool {
    return switch (zone.kind) {
        .utc, .fixed => true,
        .posix => !zone.posix.has_dst,
        .tzif => tzif.hasSingleOffset(zone.bytes),
    };
}

pub fn validDate(days: i64) bool {
    return days >= min_date and days < end_date;
}

pub fn validTimestamp(us: i64) bool {
    return us >= min_timestamp and us < end_timestamp;
}

pub fn finiteDate(days: i32) bool {
    return days != date_no_begin and days != date_no_end;
}

pub fn finiteTimestamp(us: i64) bool {
    return us != timestamp_no_begin and us != timestamp_no_end;
}

// ---- calendar ------------------------------------------------------------

pub fn monthLength(year: i64, month: i64) i64 {
    const lengths = [_]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    var length = lengths[@intCast(month - 1)];
    if (month == 2 and tzif.leap(year)) length += 1;
    return length;
}

/// Days since 2000-01-01 of an astronomical-year civil date.
pub fn dateOf(year: i64, month: i64, day: i64) i64 {
    return tzif.daysFromCivil(year, month, day) - unix_epoch_days;
}

pub const Civil = struct { year: i64, month: i64, day: i64 };

pub fn civilOf(days: i64) Civil {
    const z = days + unix_epoch_days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    const year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0);
    return .{ .year = year, .month = month, .day = day };
}

// ---- zones ---------------------------------------------------------------

/// Seconds east of UTC in effect at `utc_us` (PostgreSQL epoch).
pub fn offsetAt(zone: *const Zone, utc_us: i64) i32 {
    const seconds = @divFloor(utc_us, usecs_per_second) + unix_epoch_seconds;
    return switch (zone.kind) {
        .utc => 0,
        .fixed => zone.offset,
        .posix => tzif.posixInfo(&zone.posix, seconds).offset,
        .tzif => blk: {
            const v = tzif.view(zone.bytes) catch break :blk 0;
            break :blk tzif.infoAt(&v, seconds).offset;
        },
    };
}

/// UTC microseconds of a local time in `zone` (DetermineTimeZoneOffset).
pub fn toUtc(zone: *const Zone, local_us: i64) Error!i64 {
    const seconds = @divFloor(local_us, usecs_per_second);
    const sub_second = @mod(local_us, usecs_per_second);
    const local = seconds + unix_epoch_seconds;
    const utc: i64 = switch (zone.kind) {
        .utc => local,
        .fixed => local - zone.offset,
        .posix => tzif.resolveLocal(local, tzif.posixBoundary(&zone.posix, local - 86400), tzif.posixInfo(&zone.posix, local - 86400)),
        .tzif => blk: {
            const v = tzif.view(zone.bytes) catch break :blk local;
            break :blk tzif.resolveLocal(local, tzif.nextBoundary(&v, local - 86400), tzif.infoAt(&v, local - 86400));
        },
    };
    return checkedAdd(try checkedMul(utc - unix_epoch_seconds, usecs_per_second), sub_second);
}

pub fn toLocal(zone: *const Zone, utc_us: i64) i64 {
    return utc_us + @as(i64, offsetAt(zone, utc_us)) * usecs_per_second;
}

// ---- text helpers --------------------------------------------------------

fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n' or byte == 0x0b or byte == 0x0c;
}

fn lower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

fn insensitive(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != y) return false;
    return true;
}

fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    var end = text.len;
    while (start < end and space(text[start])) start += 1;
    while (end > start and space(text[end - 1])) end -= 1;
    return text[start..end];
}

const Scanner = struct {
    text: []const u8,
    at: usize = 0,

    fn peek(self: *const Scanner) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn done(self: *const Scanner) bool {
        return self.at >= self.text.len;
    }

    fn digits(self: *Scanner, out: *i64, max_count: usize) usize {
        var count: usize = 0;
        var value: i64 = 0;
        while (self.at < self.text.len and types.digit(self.text[self.at]) and count < max_count) : (self.at += 1) {
            value = value * 10 + (self.text[self.at] - '0');
            count += 1;
        }
        out.* = value;
        return count;
    }

    fn skipSpace(self: *Scanner) void {
        while (self.at < self.text.len and space(self.text[self.at])) self.at += 1;
    }
};

/// Fraction digits after a point to microseconds (rounded half up).
fn fraction(s: *Scanner) i64 {
    var value: i64 = 0;
    var count: usize = 0;
    var round_up = false;
    while (s.at < s.text.len and types.digit(s.text[s.at])) : (s.at += 1) {
        const digit_value = s.text[s.at] - '0';
        if (count < 6) {
            value = value * 10 + digit_value;
        } else if (count == 6) round_up = digit_value >= 5;
        count += 1;
    }
    while (count < 6) : (count += 1) value *= 10;
    if (round_up) value += 1;
    return value;
}

pub const Kind = enum { date, timestamp, timestamptz };

pub const Fields = struct {
    year: i64 = 2000,
    month: i64 = 1,
    day: i64 = 1,
    /// Microseconds since local midnight (may equal one day for 24:00).
    time: i64 = 0,
    zone_seconds: ?i64 = null,
    named: ?[]const u8 = null,
};

/// Parses `[+-]HH[[:]MM[[:]SS]]` (east-positive, ISO 8601 sign).
fn numericZone(s: *Scanner) Error!i64 {
    const negative = s.peek() == '-';
    s.at += 1;
    var hours: i64 = 0;
    const count = s.digits(&hours, 2);
    if (count == 0) return error.InvalidDatetimeFormat;
    var minutes: i64 = 0;
    var seconds: i64 = 0;
    if (count == 2 and types.digit(s.peek())) {
        if (s.digits(&minutes, 2) != 2) return error.InvalidDatetimeFormat;
        if (types.digit(s.peek()) and s.digits(&seconds, 2) != 2) return error.InvalidDatetimeFormat;
    } else if (s.peek() == ':') {
        s.at += 1;
        if (s.digits(&minutes, 2) != 2) return error.InvalidDatetimeFormat;
        if (s.peek() == ':') {
            s.at += 1;
            if (s.digits(&seconds, 2) != 2) return error.InvalidDatetimeFormat;
        }
    }
    if (hours > 15 or minutes > 59 or seconds > 59) return error.InvalidDatetimeFormat;
    const total = hours * 3600 + minutes * 60 + seconds;
    return if (negative) -total else total;
}

fn zoneNameByte(byte: u8) bool {
    return types.letter(byte) or types.digit(byte) or byte == '/' or byte == '+' or byte == '-';
}

/// ISO date[/time[/zone]] fields; specials are handled by the callers.
fn parseFields(text: []const u8, kind: Kind) Error!Fields {
    const out = try scanFields(text, kind);
    if (out.month < 1 or out.month > 12) return error.DatetimeFieldOverflow;
    if (out.day < 1 or out.day > monthLength(out.year, out.month)) return error.DatetimeFieldOverflow;
    return out;
}

/// Whether `text` is rejected for a month outside 1-12 or a day outside
/// 1-31 (ValidateDate's DTERR_MD_FIELD_OVERFLOW, whose message carries
/// the DateStyle hint; a day past its month's end does not).
pub fn monthDayFieldOverflow(text: []const u8) bool {
    const out = scanFields(trim(text), .date) catch return false;
    return out.month < 1 or out.month > 12 or out.day < 1 or out.day > 31;
}

/// Whether `text` decodes to valid fields (date_in / timestamp_in's
/// DecodeDateTime and ValidateDate pass) that the type's range then
/// rejects ("date out of range" / "timestamp out of range").
pub fn decodesOutOfRange(text: []const u8, kind: Kind) bool {
    const trimmed = trim(text);
    if (special(trimmed) != null) return false;
    _ = parseFields(trimmed, kind) catch return false;
    return true;
}

/// The zone name of a date/time text, as its fields name it.
pub fn zoneNameOf(text: []const u8) ?[]const u8 {
    const out = scanFields(trim(text), .timestamptz) catch return null;
    return out.named;
}

fn scanFields(text: []const u8, kind: Kind) Error!Fields {
    var s: Scanner = .{ .text = text };
    var out: Fields = .{};
    var year: i64 = 0;
    if (s.digits(&year, 9) == 0 or s.peek() != '-') return error.InvalidDatetimeFormat;
    s.at += 1;
    var month: i64 = 0;
    if (s.digits(&month, 2) == 0 or s.peek() != '-') return error.InvalidDatetimeFormat;
    s.at += 1;
    var day: i64 = 0;
    if (s.digits(&day, 2) == 0) return error.InvalidDatetimeFormat;
    out.year = year;
    out.month = month;
    out.day = day;
    var have_time = false;
    if (s.peek() == 'T' or s.peek() == 't' or space(s.peek())) {
        const mark = s.at;
        if (s.peek() == 'T' or s.peek() == 't') s.at += 1 else s.skipSpace();
        if (types.digit(s.peek())) {
            var hour: i64 = 0;
            var minute: i64 = 0;
            var second: i64 = 0;
            if (s.digits(&hour, 2) == 0 or s.peek() != ':') return error.InvalidDatetimeFormat;
            s.at += 1;
            if (s.digits(&minute, 2) != 2) return error.InvalidDatetimeFormat;
            var micros: i64 = 0;
            if (s.peek() == ':') {
                s.at += 1;
                if (s.digits(&second, 2) != 2) return error.InvalidDatetimeFormat;
                if (s.peek() == '.') {
                    s.at += 1;
                    micros = fraction(&s);
                }
            }
            if (hour > 24 or minute > 59 or second > 60 or (hour == 24 and (minute != 0 or second != 0 or micros != 0)))
                return error.DatetimeFieldOverflow;
            out.time = ((hour * 60 + minute) * 60 + second) * usecs_per_second + micros;
            have_time = true;
        } else s.at = mark;
    }
    // Zone.
    s.skipSpace();
    if (!s.done()) {
        const byte = s.peek();
        if (byte == '+' or byte == '-') {
            if (!have_time) return error.InvalidDatetimeFormat;
            out.zone_seconds = try numericZone(&s);
        } else if (types.letter(byte) and !(insensitive(s.text[s.at..@min(s.text.len, s.at + 2)], "bc") and (s.at + 2 == s.text.len)) and
            !(insensitive(s.text[s.at..@min(s.text.len, s.at + 2)], "ad") and (s.at + 2 == s.text.len)))
        {
            const start = s.at;
            while (!s.done() and zoneNameByte(s.peek())) s.at += 1;
            const name = s.text[start..s.at];
            if (insensitive(name, "z") or insensitive(name, "utc") or insensitive(name, "gmt") or insensitive(name, "zulu")) {
                out.zone_seconds = 0;
            } else out.named = name;
        }
    }
    s.skipSpace();
    if (!s.done()) {
        const rest = s.text[s.at..];
        if (insensitive(rest, "bc")) {
            out.year = 1 - out.year;
        } else if (!insensitive(rest, "ad")) return error.InvalidDatetimeFormat;
    }
    if (year == 0) return error.DatetimeFieldOverflow;
    _ = kind;
    return out;
}

fn special(text: []const u8) ?enum { pos, neg, epoch } {
    if (insensitive(text, "infinity") or insensitive(text, "+infinity")) return .pos;
    if (insensitive(text, "-infinity")) return .neg;
    if (insensitive(text, "epoch")) return .epoch;
    return null;
}

pub fn parseDate(input: []const u8) Error!i32 {
    const text = trim(input);
    if (special(text)) |which| return switch (which) {
        .pos => date_no_end,
        .neg => date_no_begin,
        .epoch => -@as(i32, @intCast(unix_epoch_days)),
    };
    const fields = try parseFields(text, .date);
    if (fields.year < -4713 or fields.year > 5874898) return error.DatetimeFieldOverflow;
    const days = dateOf(fields.year, fields.month, fields.day);
    if (!validDate(days)) return error.DatetimeFieldOverflow;
    return @intCast(days);
}

/// TIMESTAMP (zone ignored) or TIMESTAMPTZ (UTC; zone from the text or the
/// session zone).
pub fn parseTimestamp(input: []const u8, kind: Kind, session_zone: *const Zone, resolver: Resolver) Error!i64 {
    const text = trim(input);
    if (special(text)) |which| return switch (which) {
        .pos => timestamp_no_end,
        .neg => timestamp_no_begin,
        .epoch => -unix_epoch_seconds * usecs_per_second,
    };
    const fields = try parseFields(text, kind);
    if (fields.year < -4713 or fields.year > 294277) return error.DatetimeFieldOverflow;
    const days = dateOf(fields.year, fields.month, fields.day);
    if (days < min_date or days > end_date) return error.DatetimeFieldOverflow;
    const local = try checkedAdd(try checkedMul(days, usecs_per_day), fields.time);
    var value = local;
    if (kind == .timestamptz) {
        if (fields.zone_seconds) |offset| {
            value = try checkedAdd(local, -offset * usecs_per_second);
        } else if (fields.named) |name| {
            var zone: Zone = .{};
            const lookup = resolver.lookup orelse return error.InvalidSettingValue;
            try lookup(resolver.context, name, &zone);
            value = try toUtc(&zone, local);
        } else value = try toUtc(session_zone, local);
    } else if (fields.named) |name| {
        // A zone name on TIMESTAMP input must still be a valid zone.
        var zone: Zone = .{};
        const lookup = resolver.lookup orelse return error.InvalidSettingValue;
        try lookup(resolver.context, name, &zone);
    }
    if (!validTimestamp(value)) return error.DatetimeFieldOverflow;
    return value;
}

/// AdjustTimestampForTypmod: precision 0..6, half away from zero.
pub fn roundTimestamp(us: i64, precision: i32) i64 {
    if (precision < 0 or precision >= 6 or !finiteTimestamp(us)) return us;
    var scale: i64 = 1;
    for (0..@intCast(6 - precision)) |_| scale *= 10;
    const offset = @divTrunc(scale, 2);
    if (us >= 0) return @divTrunc(us + offset, scale) * scale;
    return -(@divTrunc(-us + offset, scale) * scale);
}

// ---- output --------------------------------------------------------------

const Out = struct {
    bytes: []u8,
    at: usize = 0,

    fn byte(self: *Out, value: u8) void {
        self.bytes[self.at] = value;
        self.at += 1;
    }

    fn text(self: *Out, value: []const u8) void {
        @memcpy(self.bytes[self.at..][0..value.len], value);
        self.at += value.len;
    }

    fn number(self: *Out, value: u64, width: usize) void {
        var reversed: [20]u8 = undefined;
        var count: usize = 0;
        var rest = value;
        while (true) {
            reversed[count] = @intCast('0' + rest % 10);
            count += 1;
            rest /= 10;
            if (rest == 0) break;
        }
        while (count < width) : (count += 1) reversed[count] = '0';
        while (count > 0) {
            count -= 1;
            self.byte(reversed[count]);
        }
    }

    fn signed(self: *Out, value: i64) void {
        if (value < 0) self.byte('-');
        self.number(@abs(value), 1);
    }

    fn slice(self: *const Out) []const u8 {
        return self.bytes[0..self.at];
    }
};

fn writeDate(out: *Out, civil: Civil) void {
    const display: i64 = if (civil.year > 0) civil.year else 1 - civil.year;
    out.number(@intCast(display), 4);
    out.byte('-');
    out.number(@intCast(civil.month), 2);
    out.byte('-');
    out.number(@intCast(civil.day), 2);
}

fn writeSeconds(out: *Out, seconds: i64, micros: i64) void {
    out.number(@intCast(seconds), 2);
    if (micros == 0) return;
    out.byte('.');
    var digits: [6]u8 = undefined;
    var rest: u64 = @intCast(micros);
    var index: usize = 6;
    while (index > 0) {
        index -= 1;
        digits[index] = @intCast('0' + rest % 10);
        rest /= 10;
    }
    var length: usize = 6;
    while (length > 0 and digits[length - 1] == '0') length -= 1;
    out.text(digits[0..length]);
}

fn writeTime(out: *Out, time: i64) void {
    const hours = @divTrunc(time, usecs_per_hour);
    const minutes = @divTrunc(@mod(time, usecs_per_hour), usecs_per_minute);
    const seconds = @divTrunc(@mod(time, usecs_per_minute), usecs_per_second);
    out.number(@intCast(hours), 2);
    out.byte(':');
    out.number(@intCast(minutes), 2);
    out.byte(':');
    writeSeconds(out, seconds, @mod(time, usecs_per_second));
}

pub fn formatDate(days: i32, buffer: []u8) []const u8 {
    return formatDateStyle(days, .{}, buffer);
}

/// DateStyle's output style (PostgreSQL's USE_*_DATES).
pub const DateStyle = enum(u8) { iso, postgres, sql, german };
/// DateStyle's field order (DateOrder: input order, and output order of
/// the Postgres and SQL styles).
pub const DateOrder = enum(u8) { mdy, dmy, ymd };

/// The session's DateStyle setting.
pub const Style = struct {
    style: DateStyle = .iso,
    order: DateOrder = .mdy,

    /// SHOW DateStyle text ("ISO, MDY", "Postgres, DMY", ...).
    pub fn text(self: Style) []const u8 {
        return switch (self.style) {
            .iso => switch (self.order) {
                .mdy => "ISO, MDY",
                .dmy => "ISO, DMY",
                .ymd => "ISO, YMD",
            },
            .postgres => switch (self.order) {
                .mdy => "Postgres, MDY",
                .dmy => "Postgres, DMY",
                .ymd => "Postgres, YMD",
            },
            .sql => switch (self.order) {
                .mdy => "SQL, MDY",
                .dmy => "SQL, DMY",
                .ymd => "SQL, YMD",
            },
            .german => switch (self.order) {
                .mdy => "German, MDY",
                .dmy => "German, DMY",
                .ymd => "German, YMD",
            },
        };
    }

    /// check_datestyle: a comma list of at most one style keyword and at
    /// most one order keyword; DEFAULT takes `reset`'s parts not named.
    /// German alone implies DMY. Null for an invalid list.
    pub fn parse(value: []const u8, current: Style, reset: Style) ?Style {
        var out = current;
        var have_style = false;
        var have_order = false;
        var index: usize = 0;
        while (index <= value.len) {
            var end = index;
            while (end < value.len and value[end] != ',') end += 1;
            const item = trim(value[index..end]);
            if (insensitive(item, "iso")) {
                if (have_style and out.style != .iso) return null;
                out.style = .iso;
                have_style = true;
            } else if (insensitive(item, "sql")) {
                if (have_style and out.style != .sql) return null;
                out.style = .sql;
                have_style = true;
            } else if (keywordPrefix(item, "postgres")) {
                if (have_style and out.style != .postgres) return null;
                out.style = .postgres;
                have_style = true;
            } else if (insensitive(item, "german")) {
                if (have_style and out.style != .german) return null;
                out.style = .german;
                have_style = true;
                // GERMAN also sets DMY, unless explicitly overridden.
                if (!have_order) out.order = .dmy;
            } else if (insensitive(item, "ymd")) {
                if (have_order and out.order != .ymd) return null;
                out.order = .ymd;
                have_order = true;
            } else if (insensitive(item, "dmy") or keywordPrefix(item, "euro")) {
                if (have_order and out.order != .dmy) return null;
                out.order = .dmy;
                have_order = true;
            } else if (insensitive(item, "mdy") or insensitive(item, "us") or keywordPrefix(item, "noneuro")) {
                if (have_order and out.order != .mdy) return null;
                out.order = .mdy;
                have_order = true;
            } else if (insensitive(item, "default")) {
                // The reset value's style and order, where not named.
                if (!have_style) out.style = reset.style;
                if (!have_order) out.order = reset.order;
            } else return null;
            index = end + 1;
        }
        return out;
    }
};

/// check_datestyle's pg_strncasecmp(tok, WORD, strlen(WORD)) == 0: the
/// item begins with the whole word, any case.
fn keywordPrefix(item: []const u8, comptime word: []const u8) bool {
    if (item.len < word.len) return false;
    for (item[0..word.len], word) |x, y| if (lower(x) != y) return false;
    return true;
}

const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

fn displayYear(year: i64) u64 {
    return @intCast(if (year > 0) year else 1 - year);
}

/// EncodeDateOnly.
pub fn formatDateStyle(days: i32, style: Style, buffer: []u8) []const u8 {
    if (days == date_no_end) return copyText(buffer, "infinity");
    if (days == date_no_begin) return copyText(buffer, "-infinity");
    var out: Out = .{ .bytes = buffer };
    const civil = civilOf(days);
    switch (style.style) {
        .iso => writeDate(&out, civil),
        .sql, .postgres => {
            const separator: u8 = if (style.style == .sql) '/' else '-';
            if (style.order == .dmy) {
                out.number(@intCast(civil.day), 2);
                out.byte(separator);
                out.number(@intCast(civil.month), 2);
            } else {
                out.number(@intCast(civil.month), 2);
                out.byte(separator);
                out.number(@intCast(civil.day), 2);
            }
            out.byte(separator);
            out.number(displayYear(civil.year), 4);
        },
        .german => {
            out.number(@intCast(civil.day), 2);
            out.byte('.');
            out.number(@intCast(civil.month), 2);
            out.byte('.');
            out.number(displayYear(civil.year), 4);
        },
    }
    if (civil.year <= 0) out.text(" BC");
    return out.slice();
}

/// The zone abbreviation in effect at `utc_us` (pg_localtime's tm_zone):
/// the TZif or TZ-string name; a numeric zone shows its offset as
/// pg_tzset_offset names it ("+05", "-08", "+05:30").
pub fn zoneAbbrev(zone: *const Zone, utc_us: i64, out: *tzif.Name) void {
    const seconds = @divFloor(utc_us, usecs_per_second) + unix_epoch_seconds;
    switch (zone.kind) {
        .utc => {
            out.* = .{};
            @memcpy(out.bytes[0..3], "UTC");
            out.len = 3;
        },
        .fixed => {
            if (zone.named) {
                out.* = zone.posix.std_name;
                return;
            }
            var o: Out = .{ .bytes = &out.bytes };
            o.byte(if (zone.offset < 0) '-' else '+');
            const magnitude: u64 = @abs(zone.offset);
            o.number(magnitude / 3600, 2);
            if (magnitude % 3600 != 0) {
                o.byte(':');
                o.number((magnitude % 3600) / 60, 2);
                if (magnitude % 60 != 0) {
                    o.byte(':');
                    o.number(magnitude % 60, 2);
                }
            }
            out.len = @intCast(o.at);
        },
        .posix => out.* = tzif.posixAbbrevAt(&zone.posix, seconds).*,
        .tzif => {
            const v = tzif.view(zone.bytes) catch {
                out.* = .{};
                return;
            };
            tzif.abbrevAt(&v, seconds, out);
        },
    }
}

/// TimeZoneAbbrevIsKnown over the session zone: `upper` is upper case.
pub fn zoneAbbrevKnown(zone: *const Zone, upper: []const u8) ?tzif.Known {
    return switch (zone.kind) {
        .utc => if (types.same(upper, "UTC")) .{ .fixed = true, .offset = 0, .dst = false } else null,
        .fixed => if (zone.named and zone.posix.std_name.len != 0 and types.same(zone.posix.std_name.slice(), upper))
            .{ .fixed = true, .offset = zone.offset, .dst = false }
        else
            null,
        .posix => tzif.posixAbbrevKnown(&zone.posix, upper),
        .tzif => blk: {
            const v = tzif.view(zone.bytes) catch break :blk null;
            break :blk tzif.abbrevKnown(&v, upper);
        },
    };
}

/// pg_interpret_timezone_abbrev over a zone at `utc_us` (east offsets).
pub fn zoneInterpretAbbrev(zone: *const Zone, upper: []const u8, utc_us: i64) ?tzif.Info {
    const seconds = @divFloor(utc_us, usecs_per_second) + unix_epoch_seconds;
    return switch (zone.kind) {
        .tzif => blk: {
            const v = tzif.view(zone.bytes) catch break :blk null;
            break :blk tzif.interpretAbbrev(&v, upper, seconds);
        },
        else => if (zoneAbbrevKnown(zone, upper)) |known| .{ .offset = known.offset, .dst = known.dst } else null,
    };
}

/// pg_get_timezone_offset: the zone's single offset (east), if it has one.
pub fn zoneSingleOffset(zone: *const Zone) ?i32 {
    return switch (zone.kind) {
        .utc => 0,
        .fixed => zone.offset,
        .posix => if (zone.posix.has_dst) null else zone.posix.std_offset,
        .tzif => blk: {
            const v = tzif.view(zone.bytes) catch break :blk null;
            break :blk tzif.singleOffset(&v);
        },
    };
}

fn copyText(buffer: []u8, value: []const u8) []const u8 {
    @memcpy(buffer[0..value.len], value);
    return buffer[0..value.len];
}

/// TIMESTAMP output, or TIMESTAMPTZ output in `zone` when non-null.
pub fn formatTimestamp(us: i64, zone: ?*const Zone, buffer: []u8) []const u8 {
    return formatTimestampStyle(us, zone, .{}, buffer);
}

/// EncodeTimezone: east-positive `offset` seconds as +HH[:MM[:SS]].
fn writeOffset(out: *Out, offset: i64) void {
    out.byte(if (offset < 0) '-' else '+');
    const magnitude: u64 = @abs(offset);
    out.number(magnitude / 3600, 2);
    if (magnitude % 3600 != 0) {
        out.byte(':');
        out.number((magnitude % 3600) / 60, 2);
        if (magnitude % 60 != 0) {
            out.byte(':');
            out.number(magnitude % 60, 2);
        }
    }
}

/// EncodeDateTime: TIMESTAMP output, or TIMESTAMPTZ output in `zone` when
/// non-null, in the session's DateStyle.
pub fn formatTimestampStyle(us: i64, zone: ?*const Zone, style: Style, buffer: []u8) []const u8 {
    if (us == timestamp_no_end) return copyText(buffer, "infinity");
    if (us == timestamp_no_begin) return copyText(buffer, "-infinity");
    var out: Out = .{ .bytes = buffer };
    var offset: i64 = 0;
    if (zone) |z| offset = offsetAt(z, us);
    const local = us + offset * usecs_per_second;
    const days = @divFloor(local, usecs_per_day);
    const civil = civilOf(days);
    const time = local - days * usecs_per_day;
    switch (style.style) {
        .iso => {
            writeDate(&out, civil);
            out.byte(' ');
            writeTime(&out, time);
            if (zone != null) writeOffset(&out, offset);
        },
        .sql, .german, .postgres => {
            if (style.style == .postgres) {
                out.text(day_names[@intCast(@mod(days + 6, 7))]);
                out.byte(' ');
                if (style.order == .dmy) {
                    out.number(@intCast(civil.day), 2);
                    out.byte(' ');
                    out.text(month_names[@intCast(civil.month - 1)]);
                } else {
                    out.text(month_names[@intCast(civil.month - 1)]);
                    out.byte(' ');
                    out.number(@intCast(civil.day), 2);
                }
                out.byte(' ');
                writeTime(&out, time);
                out.byte(' ');
                out.number(displayYear(civil.year), 4);
            } else {
                // SQL and German write the date as their date output does.
                const date_style: Style = .{ .style = style.style, .order = style.order };
                var date_buffer: [32]u8 = undefined;
                const date_text = formatDateStyle(@intCast(days), date_style, &date_buffer);
                out.text(date_text[0 .. date_text.len - (if (civil.year <= 0) @as(usize, 3) else 0)]);
                out.byte(' ');
                writeTime(&out, time);
            }
            if (zone) |z| {
                var name: tzif.Name = .{};
                zoneAbbrev(z, us, &name);
                // Every zone has a name here (pg_localtime's tm_zone).
                out.byte(' ');
                out.text(name.slice());
            }
        },
    }
    if (civil.year <= 0) out.text(" BC");
    return out.slice();
}

/// JsonEncodeDateTime (XSD style) of a SQL/JSON datetime: kind 0 date
/// `YYYY-MM-DD`, 1 time `HH:MM:SS[.f]`, 2 timetz with `+HH:MM[:SS]`, 3
/// timestamp `YYYY-MM-DDTHH:MM:SS[.f]`, 4 timestamptz shown at its own
/// offset (`tz_west` seconds west of UTC); BC years end in ` BC`.
pub fn formatXsd(kind: u8, value: i64, tz_west: i32, buffer: []u8) []const u8 {
    var out: Out = .{ .bytes = buffer };
    switch (kind) {
        0 => return formatDate(@intCast(value), buffer),
        1, 2 => writeTime(&out, value),
        else => {
            if (value == timestamp_no_end) return copyText(buffer, "infinity");
            if (value == timestamp_no_begin) return copyText(buffer, "-infinity");
            const local = if (kind == 4) value - @as(i64, tz_west) * usecs_per_second else value;
            const days = @divFloor(local, usecs_per_day);
            const civil = civilOf(days);
            writeDate(&out, civil);
            out.byte('T');
            writeTime(&out, local - days * usecs_per_day);
            if (kind == 4) xsdZone(&out, tz_west);
            if (civil.year <= 0) out.text(" BC");
            return out.slice();
        },
    }
    if (kind == 2) xsdZone(&out, tz_west);
    return out.slice();
}

fn xsdZone(out: *Out, tz_west: i32) void {
    out.byte(if (tz_west <= 0) '+' else '-');
    const magnitude: u64 = @abs(tz_west);
    out.number(magnitude / 3600, 2);
    out.byte(':');
    out.number((magnitude / 60) % 60, 2);
    if (magnitude % 60 != 0) {
        out.byte(':');
        out.number(magnitude % 60, 2);
    }
}

/// IntervalStyle (U-05, wave 7 wire lane): EncodeInterval's four styles.
pub const IntervalStyle = enum(u8) { postgres, postgres_verbose, sql_standard, iso_8601 };

/// interval_out under `style` (EncodeInterval).
pub fn formatIntervalStyle(value: Interval, style: IntervalStyle, buffer: []u8) []const u8 {
    // EncodeSpecialInterval comes before every style.
    if (!finiteInterval(value)) return formatInterval(value, buffer);
    return switch (style) {
        .postgres => formatInterval(value, buffer),
        .postgres_verbose => formatIntervalVerbose(value, buffer),
        .sql_standard => formatIntervalSqlStandard(value, buffer),
        .iso_8601 => formatIntervalIso(value, buffer),
    };
}

/// interval2itm: every time field carries the sign of the time part.
const IntervalFields = struct { year: i64, mon: i64, mday: i64, hour: i64, min: i64, sec: i64, fsec: i64 };

fn intervalFields(value: Interval) IntervalFields {
    const time = value.us;
    return .{
        .year = @divTrunc(@as(i64, value.months), 12),
        .mon = @rem(@as(i64, value.months), 12),
        .mday = value.days,
        .hour = @divTrunc(time, usecs_per_hour),
        .min = @divTrunc(@rem(time, usecs_per_hour), usecs_per_minute),
        .sec = @divTrunc(@rem(time, usecs_per_minute), usecs_per_second),
        .fsec = @rem(time, usecs_per_second),
    };
}

/// AppendSeconds: |sec| (two digits when `fill`), then |fsec| without
/// trailing zeros.
fn appendSeconds(out: *Out, sec: i64, fsec: i64, fill: bool) void {
    out.number(@abs(sec), if (fill) 2 else 1);
    if (fsec == 0) return;
    out.byte('.');
    var digits: [6]u8 = undefined;
    var rest: u64 = @abs(fsec);
    var index: usize = 6;
    while (index > 0) {
        index -= 1;
        digits[index] = @intCast('0' + rest % 10);
        rest /= 10;
    }
    var length: usize = 6;
    while (length > 0 and digits[length - 1] == '0') length -= 1;
    out.text(digits[0..length]);
}

/// IntervalStyle iso_8601: P..Y..M..DT..H..M..S.
fn formatIntervalIso(value: Interval, buffer: []u8) []const u8 {
    var out: Out = .{ .bytes = buffer };
    const f = intervalFields(value);
    if (f.year == 0 and f.mon == 0 and f.mday == 0 and f.hour == 0 and f.min == 0 and f.sec == 0 and f.fsec == 0) {
        out.text("PT0S");
        return out.slice();
    }
    out.byte('P');
    const date_parts = [_]struct { value: i64, unit: u8 }{ .{ .value = f.year, .unit = 'Y' }, .{ .value = f.mon, .unit = 'M' }, .{ .value = f.mday, .unit = 'D' } };
    for (date_parts) |part| if (part.value != 0) {
        out.signed(part.value);
        out.byte(part.unit);
    };
    if (f.hour != 0 or f.min != 0 or f.sec != 0 or f.fsec != 0) out.byte('T');
    const time_parts = [_]struct { value: i64, unit: u8 }{ .{ .value = f.hour, .unit = 'H' }, .{ .value = f.min, .unit = 'M' } };
    for (time_parts) |part| if (part.value != 0) {
        out.signed(part.value);
        out.byte(part.unit);
    };
    if (f.sec != 0 or f.fsec != 0) {
        if (f.sec < 0 or f.fsec < 0) out.byte('-');
        appendSeconds(&out, f.sec, f.fsec, false);
        out.byte('S');
    }
    return out.slice();
}

/// IntervalStyle sql_standard: a year-month or day-time literal, or
/// explicitly signed fields when the value mixes them or signs.
fn formatIntervalSqlStandard(value: Interval, buffer: []u8) []const u8 {
    var out: Out = .{ .bytes = buffer };
    var f = intervalFields(value);
    const has_negative = f.year < 0 or f.mon < 0 or f.mday < 0 or f.hour < 0 or f.min < 0 or f.sec < 0 or f.fsec < 0;
    const has_positive = f.year > 0 or f.mon > 0 or f.mday > 0 or f.hour > 0 or f.min > 0 or f.sec > 0 or f.fsec > 0;
    const has_year_month = f.year != 0 or f.mon != 0;
    const has_day_time = f.mday != 0 or f.hour != 0 or f.min != 0 or f.sec != 0 or f.fsec != 0;
    const standard = !(has_negative and has_positive) and !(has_year_month and has_day_time);
    if (has_negative and standard) {
        out.byte('-');
        f = .{ .year = -f.year, .mon = -f.mon, .mday = -f.mday, .hour = -f.hour, .min = -f.min, .sec = -f.sec, .fsec = -f.fsec };
    }
    if (!has_negative and !has_positive) {
        out.byte('0');
    } else if (!standard) {
        out.byte(if (f.year < 0 or f.mon < 0) '-' else '+');
        out.number(@abs(f.year), 1);
        out.byte('-');
        out.number(@abs(f.mon), 1);
        out.byte(' ');
        out.byte(if (f.mday < 0) '-' else '+');
        out.number(@abs(f.mday), 1);
        out.byte(' ');
        out.byte(if (f.hour < 0 or f.min < 0 or f.sec < 0 or f.fsec < 0) '-' else '+');
        out.number(@abs(f.hour), 1);
        out.byte(':');
        out.number(@abs(f.min), 2);
        out.byte(':');
        appendSeconds(&out, f.sec, f.fsec, true);
    } else if (has_year_month) {
        out.signed(f.year);
        out.byte('-');
        out.signed(f.mon);
    } else {
        if (f.mday != 0) {
            out.signed(f.mday);
            out.byte(' ');
        }
        out.signed(f.hour);
        out.byte(':');
        out.number(@abs(f.min), 2);
        out.byte(':');
        appendSeconds(&out, f.sec, f.fsec, true);
    }
    return out.slice();
}

/// IntervalStyle postgres_verbose: `@ 1 year 2 mons ... ago`.
fn formatIntervalVerbose(value: Interval, buffer: []u8) []const u8 {
    var out: Out = .{ .bytes = buffer };
    const f = intervalFields(value);
    var is_zero = true;
    var is_before = false;
    out.byte('@');
    const parts = [_]struct { value: i64, unit: []const u8 }{
        .{ .value = f.year, .unit = "year" }, .{ .value = f.mon, .unit = "mon" }, .{ .value = f.mday, .unit = "day" },
        .{ .value = f.hour, .unit = "hour" }, .{ .value = f.min, .unit = "min" },
    };
    for (parts) |part| {
        if (part.value == 0) continue;
        var shown = part.value;
        // The first nonzero field decides "ago"; later ones print relative to it.
        if (is_zero) {
            is_before = shown < 0;
            shown = if (shown < 0) -shown else shown;
        } else if (is_before) shown = -shown;
        out.byte(' ');
        out.signed(shown);
        out.byte(' ');
        out.text(part.unit);
        if (shown != 1) out.byte('s');
        is_zero = false;
    }
    if (f.sec != 0 or f.fsec != 0) {
        out.byte(' ');
        if (f.sec < 0 or (f.sec == 0 and f.fsec < 0)) {
            if (is_zero) {
                is_before = true;
            } else if (!is_before) out.byte('-');
        } else if (is_before) out.byte('-');
        appendSeconds(&out, f.sec, f.fsec, false);
        out.text(" sec");
        if (@abs(f.sec) != 1 or f.fsec != 0) out.byte('s');
        is_zero = false;
    }
    if (is_zero) out.text(" 0");
    if (is_before) out.text(" ago");
    return out.slice();
}

/// IntervalStyle postgres (EncodeInterval).
pub fn formatInterval(value: Interval, buffer: []u8) []const u8 {
    var out: Out = .{ .bytes = buffer };
    if (!finiteInterval(value)) {
        out.text(if (intervalNoBegin(value)) "-infinity" else "infinity");
        return out.slice();
    }
    var is_zero = true;
    var is_before = false;
    const year: i64 = @divTrunc(@as(i64, value.months), 12);
    const month: i64 = @rem(@as(i64, value.months), 12);
    const parts = [_]struct { value: i64, unit: []const u8 }{
        .{ .value = year, .unit = "year" }, .{ .value = month, .unit = "mon" }, .{ .value = value.days, .unit = "day" },
    };
    for (parts) |part| {
        if (part.value == 0) continue;
        if (!is_zero) out.byte(' ');
        if (is_before and part.value > 0) out.byte('+');
        out.signed(part.value);
        out.byte(' ');
        out.text(part.unit);
        if (part.value != 1) out.byte('s');
        is_before = part.value < 0;
        is_zero = false;
    }
    const time = value.us;
    if (is_zero or time != 0) {
        if (!is_zero) out.byte(' ');
        if (time < 0) out.byte('-') else if (is_before) out.byte('+');
        const magnitude: u64 = @abs(time);
        out.number(magnitude / @as(u64, usecs_per_hour), 2);
        out.byte(':');
        out.number((magnitude % @as(u64, usecs_per_hour)) / @as(u64, usecs_per_minute), 2);
        out.byte(':');
        writeSeconds(&out, @intCast((magnitude % @as(u64, usecs_per_minute)) / @as(u64, usecs_per_second)), @intCast(magnitude % @as(u64, usecs_per_second)));
    }
    return out.slice();
}

// ---- interval input -------------------------------------------------------

fn checkedAdd(a: i64, b: i64) Error!i64 {
    const sum = @addWithOverflow(a, b);
    if (sum[1] != 0) return error.DatetimeFieldOverflow;
    return sum[0];
}

fn checkedMul(a: i64, b: i64) Error!i64 {
    const product = @mulWithOverflow(a, b);
    if (product[1] != 0) return error.DatetimeFieldOverflow;
    return product[0];
}

/// interval_in without a typmod (interval_text.sig ports PostgreSQL's).
pub fn parseInterval(input: []const u8) Error!Interval {
    return parseIntervalTyped(input, -1);
}

/// interval_in(text, typmod): the typmod's range decides a bare number's
/// unit, then AdjustIntervalForTypmod applies.
pub fn parseIntervalTyped(input: []const u8, typmod: i32) Error!Interval {
    return parseIntervalStyled(input, typmod, .postgres);
}

/// interval_in(text, typmod) under the session's IntervalStyle (only
/// sql_standard reads differently: its leading-sign rule).
pub fn parseIntervalStyled(input: []const u8, typmod: i32, style: IntervalStyle) Error!Interval {
    // DecodeInterval's special words (a typmod does not apply to them).
    var start: usize = 0;
    var end = input.len;
    while (start < end and (input[start] == ' ' or (input[start] >= 9 and input[start] <= 13))) start += 1;
    while (end > start and (input[end - 1] == ' ' or (input[end - 1] >= 9 and input[end - 1] <= 13))) end -= 1;
    const word = input[start..end];
    if (types.keyword(word, "infinity") or types.keyword(word, "+infinity")) return interval_no_end;
    if (types.keyword(word, "-infinity")) return interval_no_begin;
    const value = try interval_text.parseStyled(input, typmod, style == .sql_standard);
    return .{ .months = value.months, .days = value.days, .us = value.us };
}

/// AdjustIntervalForTypmod (INTERVAL fields / precision).
pub fn adjustInterval(value: Interval, typmod: i32) Error!Interval {
    if (!finiteInterval(value)) return value;
    var out: interval_text.Value = .{ .months = value.months, .days = value.days, .us = value.us };
    try interval_text.adjust(&out, typmod);
    return .{ .months = out.months, .days = out.days, .us = out.us };
}

// ---- arithmetic ----------------------------------------------------------

pub fn intervalSpan(value: Interval) i128 {
    return (@as(i128, value.months) * 30 + value.days) * usecs_per_day + value.us;
}

pub fn compareInterval(a: Interval, b: Interval) i8 {
    const left = intervalSpan(a);
    const right = intervalSpan(b);
    return if (left < right) -1 else if (left > right) 1 else 0;
}

pub fn negateInterval(value: Interval) Error!Interval {
    if (intervalNoBegin(value)) return interval_no_end;
    if (intervalNoEnd(value)) return interval_no_begin;
    if (value.months == -2147483648 or value.days == -2147483648 or value.us == timestamp_no_begin) return error.DatetimeFieldOverflow;
    const negated: Interval = .{ .months = -value.months, .days = -value.days, .us = -value.us };
    if (!finiteInterval(negated)) return error.DatetimeFieldOverflow;
    return negated;
}

/// interval_pl: an infinity absorbs a finite interval; opposite
/// infinities are 22008; a finite sum that lands on a sentinel too.
pub fn addIntervals(a: Interval, b: Interval) Error!Interval {
    if (!finiteInterval(a)) {
        if (!finiteInterval(b) and intervalNoBegin(a) != intervalNoBegin(b)) return error.DatetimeFieldOverflow;
        return a;
    }
    if (!finiteInterval(b)) return b;
    const months = @addWithOverflow(a.months, b.months);
    const days = @addWithOverflow(a.days, b.days);
    const us = @addWithOverflow(a.us, b.us);
    if (months[1] != 0 or days[1] != 0 or us[1] != 0) return error.DatetimeFieldOverflow;
    const sum: Interval = .{ .months = months[0], .days = days[0], .us = us[0] };
    if (!finiteInterval(sum)) return error.DatetimeFieldOverflow;
    return sum;
}

/// interval_mi: infinities as interval_pl with b negated (same
/// infinities are 22008); finite fields subtract with overflow checks.
pub fn subIntervals(a: Interval, b: Interval) Error!Interval {
    if (finiteInterval(b) and !finiteInterval(a)) return a;
    if (!finiteInterval(b)) return addIntervals(a, try negateInterval(b));
    const months = @subWithOverflow(a.months, b.months);
    const days = @subWithOverflow(a.days, b.days);
    const us = @subWithOverflow(a.us, b.us);
    if (months[1] != 0 or days[1] != 0 or us[1] != 0) return error.DatetimeFieldOverflow;
    const difference: Interval = .{ .months = months[0], .days = days[0], .us = us[0] };
    if (!finiteInterval(difference)) return error.DatetimeFieldOverflow;
    return difference;
}

/// timestamp_pl_interval with an infinite interval: the infinite
/// timestamp of its sign; an opposite infinite timestamp is 22008.
fn infiniteShift(us: i64, span: Interval) Error!i64 {
    const end = intervalNoEnd(span);
    if (!finiteTimestamp(us)) {
        if ((us == timestamp_no_end) != end) return error.DatetimeFieldOverflow;
        return us;
    }
    return if (end) timestamp_no_end else timestamp_no_begin;
}

/// Adds months (clamping the day) and days to a local timestamp.
fn addCalendar(local: i64, months: i32, days: i32) Error!i64 {
    var value = local;
    if (months != 0) {
        const day_index = @divFloor(value, usecs_per_day);
        const time = value - day_index * usecs_per_day;
        const civil = civilOf(day_index);
        const total = civil.year * 12 + (civil.month - 1) + months;
        const year = @divFloor(total, 12);
        const month = total - year * 12 + 1;
        if (year < -4713 or year > 294277) return error.DatetimeFieldOverflow;
        const day = @min(civil.day, monthLength(year, month));
        value = try checkedAdd(try checkedMul(dateOf(year, month, day), usecs_per_day), time);
    }
    if (days != 0) {
        // Through the day number (date2j + days), so a span of days wider
        // than the microsecond range still lands inside it.
        const day_index = @divFloor(value, usecs_per_day);
        const time = value - day_index * usecs_per_day;
        value = try checkedAdd(try checkedMul(day_index + days, usecs_per_day), time);
    }
    return value;
}

pub fn timestampPlus(us: i64, span: Interval) Error!i64 {
    if (!finiteInterval(span)) return infiniteShift(us, span);
    if (!finiteTimestamp(us)) return us;
    var value = try addCalendar(us, span.months, span.days);
    value = try checkedAdd(value, span.us);
    if (!validTimestamp(value)) return error.DatetimeFieldOverflow;
    return value;
}

/// timestamptz + interval: months and days in local time of `zone`.
pub fn timestamptzPlus(us: i64, span: Interval, zone: *const Zone) Error!i64 {
    if (!finiteInterval(span)) return infiniteShift(us, span);
    if (!finiteTimestamp(us)) return us;
    var value = us;
    if (span.months != 0 or span.days != 0) {
        const local = try addCalendar(toLocal(zone, us), span.months, span.days);
        value = try toUtc(zone, local);
    }
    value = try checkedAdd(value, span.us);
    if (!validTimestamp(value)) return error.DatetimeFieldOverflow;
    return value;
}

/// timestamp - timestamp, then justify_hours.
pub fn timestampDifference(a: i64, b: i64) Error!Interval {
    // timestamp_mi: an infinite operand gives an infinite interval; equal
    // infinities are 22008.
    if (!finiteTimestamp(a)) {
        if (a == b) return error.DatetimeFieldOverflow;
        return if (a == timestamp_no_end) interval_no_end else interval_no_begin;
    }
    if (!finiteTimestamp(b)) return if (b == timestamp_no_end) interval_no_begin else interval_no_end;
    const difference = @subWithOverflow(a, b);
    if (difference[1] != 0) return error.DatetimeFieldOverflow;
    var time = difference[0];
    var days = @divTrunc(time, usecs_per_day);
    time -= days * usecs_per_day;
    if (days > 0 and time < 0) {
        time += usecs_per_day;
        days -= 1;
    } else if (days < 0 and time > 0) {
        time -= usecs_per_day;
        days += 1;
    }
    return .{ .months = 0, .days = @intCast(days), .us = time };
}

pub fn datePlusDays(days: i32, delta: i64) Error!i32 {
    if (!finiteDate(days)) return days;
    const value = try checkedAdd(days, delta);
    if (!validDate(value)) return error.DatetimeFieldOverflow;
    return @intCast(value);
}

pub fn dateToTimestamp(days: i32) Error!i64 {
    if (days == date_no_begin) return timestamp_no_begin;
    if (days == date_no_end) return timestamp_no_end;
    const value = try checkedMul(days, usecs_per_day);
    if (!validTimestamp(value)) return error.DatetimeFieldOverflow;
    return value;
}

pub fn timestampToDate(us: i64) i32 {
    if (us == timestamp_no_begin) return date_no_begin;
    if (us == timestamp_no_end) return date_no_end;
    return @intCast(@divFloor(us, usecs_per_day));
}

/// Unix microseconds (wall clock) to the PostgreSQL epoch.
pub fn fromUnixUs(unix_us: i64) i64 {
    return unix_us - unix_epoch_seconds * usecs_per_second;
}

/// map_sql_value_to_xml_value's XML Schema form of a timestamp (USE_XSD_DATES,
/// whatever the DateStyle): ISO output with 'T' between date and time and an
/// offset (`zone` non-null: TIMESTAMPTZ) as +hh:mm. `buffer` needs room for
/// the three bytes an +hh offset grows by.
pub fn formatXsdTimestamp(us: i64, zone: ?*const Zone, buffer: []u8) []const u8 {
    const shown = formatTimestampStyle(us, zone, .{ .style = .iso }, buffer[0 .. buffer.len - 3]);
    for (buffer[0..shown.len]) |*c| if (c.* == ' ') {
        c.* = 'T';
        break;
    };
    var len = shown.len;
    if (zone != null and len >= 3 and (buffer[len - 3] == '+' or buffer[len - 3] == '-')) {
        buffer[len] = ':';
        buffer[len + 1] = '0';
        buffer[len + 2] = '0';
        len += 3;
    }
    return buffer[0..len];
}

/// The XML Schema date form (ISO, whatever the DateStyle).
pub fn formatXsdDate(days: i32, buffer: []u8) []const u8 {
    return formatDateStyle(days, .{ .style = .iso }, buffer);
}
