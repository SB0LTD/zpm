//! MySQL's date and time text (dialect-only): its lenient literal formats,
//! DATE_FORMAT / STR_TO_DATE, WEEK's eight modes and TIMESTAMPDIFF. Values
//! cross the host-function boundary as ISO text; MySQL's zero date
//! ('0000-00-00') is stored as the engine's `-infinity`. No allocation.
const std = @import("std");

pub const DateTime = struct {
    year: i64 = 0,
    month: i64 = 0,
    day: i64 = 0,
    hour: i64 = 0,
    minute: i64 = 0,
    second: i64 = 0,
    micro: i64 = 0,
    has_time: bool = false,
    /// Minutes east of UTC when the text named an offset.
    offset: ?i64 = null,

    pub fn zero(self: *const DateTime) bool {
        return self.year == 0 and self.month == 0 and self.day == 0;
    }
};

pub const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
/// Monday first (WEEKDAY's order).
pub const day_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

fn digit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

pub fn leap(year: i64) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

pub fn monthDays(year: i64, month: i64) i64 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (leap(year)) 29 else 28,
        else => 0,
    };
}

/// Days since 1970-01-01.
pub fn dayNumber(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const shifted: i64 = if (month > 2) month - 3 else month + 9;
    const doy = @divTrunc(153 * shifted + 2, 5) + day - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn fromDayNumber(days_in: i64) DateTime {
    const shifted = days_in + 719468;
    const era = @divFloor(shifted, 146097);
    const doe = shifted - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const month: i64 = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0),
        .month = month,
        .day = doy - @divTrunc(153 * mp + 2, 5) + 1,
    };
}

pub fn days(value: *const DateTime) i64 {
    return dayNumber(value.year, value.month, value.day);
}

/// 0 Monday .. 6 Sunday.
pub fn weekday(value: *const DateTime) i64 {
    return @mod(days(value) + 3, 7);
}

pub fn dayOfYear(value: *const DateTime) i64 {
    return days(value) - dayNumber(value.year, 1, 1) + 1;
}

pub fn daySeconds(value: *const DateTime) i64 {
    return value.hour * 3600 + value.minute * 60 + value.second;
}

fn number(text: []const u8) i64 {
    var value: i64 = 0;
    for (text) |byte| value = value * 10 + (byte - '0');
    return value;
}

fn fullYear(value: i64, digits: usize) i64 {
    if (digits > 2) return value;
    return if (value < 70) 2000 + value else 1900 + value;
}

/// Fraction digits as microseconds (six digits kept, MySQL rounds the
/// seventh; `carry` is that rounding's overflow into the seconds).
fn fraction(text: []const u8, carry: *bool) i64 {
    var value: i64 = 0;
    var index: usize = 0;
    while (index < 6) : (index += 1) value = value * 10 + @as(i64, if (index < text.len) text[index] - '0' else 0);
    if (text.len > 6 and text[6] >= '5') value += 1;
    carry.* = value == 1000000;
    return if (carry.*) 0 else value;
}

fn valid(value: *const DateTime) bool {
    if (value.hour > 23 or value.minute > 59 or value.second > 59) return false;
    if (value.zero()) return true;
    return value.year <= 9999 and value.month >= 1 and value.month <= 12 and value.day >= 1 and value.day <= monthDays(value.year, value.month);
}

/// Reads a DATE or DATETIME in any of MySQL's formats: delimited by any
/// punctuation (`2024-1-2`, `2024/01/02 3:04:05.6`, `...T...`, with an
/// offset) or bare digits (YYYYMMDD, YYMMDD, YYYYMMDDHHMMSS,
/// YYMMDDHHMMSS). Null when it is none of them.
pub fn parse(raw: []const u8) ?DateTime {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    if (std.mem.eql(u8, text, "-infinity")) return DateTime{ .has_time = true };
    var out: DateTime = .{};
    var run: usize = 0;
    while (run < text.len and digit(text[run])) run += 1;
    var carry = false;
    if (run == text.len or (run >= 12 and text[run] == '.')) {
        const year_digits: usize = switch (run) {
            8, 14 => 4,
            6, 12 => 2,
            else => return null,
        };
        out.year = fullYear(number(text[0..year_digits]), year_digits);
        out.month = number(text[year_digits..][0..2]);
        out.day = number(text[year_digits + 2 ..][0..2]);
        if (run > year_digits + 4) {
            out.has_time = true;
            out.hour = number(text[year_digits + 4 ..][0..2]);
            out.minute = number(text[year_digits + 6 ..][0..2]);
            out.second = number(text[year_digits + 8 ..][0..2]);
            if (run < text.len) {
                for (text[run + 1 ..]) |byte| if (!digit(byte)) return null;
                out.micro = fraction(text[run + 1 ..], &carry);
            }
        }
        if (out.month == 0 and out.day == 0 and out.year == 2000) out.year = 0;
    } else {
        var parts: [6]i64 = @splat(0);
        var count: usize = 0;
        var at: usize = 0;
        while (count < 6) {
            const start = at;
            while (at < text.len and digit(text[at])) at += 1;
            if (at == start or at - start > 4) return null;
            parts[count] = number(text[start..at]);
            if (count == 0) parts[0] = fullYear(parts[0], at - start);
            if (count == 0 and at - start <= 2 and parts[0] == 2000) {
                // '00-00-00' is the zero date.
                var others = false;
                for (text[at..]) |byte| others = others or (byte >= '1' and byte <= '9');
                if (!others) parts[0] = 0;
            }
            count += 1;
            if (at == text.len) break;
            const byte = text[at];
            if (count >= 3 and (byte == '+' or byte == '-' or byte == 'Z' or byte == 'z')) break;
            if (count == 6) break;
            if (count == 3) {
                if (byte != ' ' and byte != 'T' and byte != 't') return null;
                while (at < text.len and (text[at] == ' ' or text[at] == 'T' or text[at] == 't')) at += 1;
                if (at == text.len) break;
            } else {
                if (std.ascii.isAlphabetic(byte) or byte == ' ' or byte >= 0x80) return null;
                at += 1;
            }
        }
        if (count < 3) return null;
        out.year = parts[0];
        out.month = parts[1];
        out.day = parts[2];
        out.has_time = count > 3;
        out.hour = parts[3];
        out.minute = parts[4];
        out.second = parts[5];
        if (at < text.len and text[at] == '.') {
            const start = at + 1;
            at = start;
            while (at < text.len and digit(text[at])) at += 1;
            out.micro = fraction(text[start..at], &carry);
        }
        if (at < text.len) {
            const byte = text[at];
            if (byte == 'Z' or byte == 'z') {
                out.offset = 0;
                at += 1;
            } else if ((byte == '+' or byte == '-') and at + 3 <= text.len and digit(text[at + 1]) and digit(text[at + 2])) {
                var minutes = number(text[at + 1 ..][0..2]) * 60;
                var end = at + 3;
                if (end < text.len and text[end] == ':') end += 1;
                if (end + 2 <= text.len and digit(text[end]) and digit(text[end + 1])) {
                    minutes += number(text[end..][0..2]);
                    end += 2;
                }
                out.offset = if (byte == '-') -minutes else minutes;
                at = end;
            }
        }
        if (at != text.len) return null;
    }
    if (!valid(&out)) return null;
    if (carry) addSeconds(&out, 1);
    return out;
}

/// Digits after the point of a time's seconds (0 to 6).
pub fn fractionDigits(text: []const u8) i8 {
    const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return 0;
    if (std.mem.indexOfScalar(u8, text[0..dot], ':') == null) return 0;
    var count: i8 = 0;
    for (text[dot + 1 ..]) |byte| {
        if (!digit(byte) or count == 6) break;
        count += 1;
    }
    return count;
}

pub fn addSeconds(value: *DateTime, amount: i64) void {
    const total = days(value) * 86400 + daySeconds(value) + amount;
    const micro = value.micro;
    const date = fromDayNumber(@divFloor(total, 86400));
    const rest = @mod(total, 86400);
    value.* = date;
    value.has_time = true;
    value.hour = @divTrunc(rest, 3600);
    value.minute = @divTrunc(@mod(rest, 3600), 60);
    value.second = @mod(rest, 60);
    value.micro = micro;
}

/// A TIME as signed microseconds: [-][D ]H:MM[:SS[.f]], HHMMSS, or the
/// time part of a datetime. Null when it is not one.
pub fn parseTime(raw: []const u8) ?i64 {
    var text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    if (parse(text)) |value| if (value.has_time and std.mem.indexOfScalar(u8, text, ':') != null and std.mem.indexOfScalar(u8, text, '-') != null and text[0] != '-')
        return daySeconds(&value) * 1000000 + value.micro;
    const negative = text[0] == '-';
    if (negative) text = text[1..];
    var day_part: i64 = 0;
    if (std.mem.indexOfScalar(u8, text, ' ')) |blank| {
        if (blank == 0 or blank > 2) return null;
        for (text[0..blank]) |byte| if (!digit(byte)) return null;
        day_part = number(text[0..blank]);
        text = std.mem.trimStart(u8, text[blank..], " ");
    }
    var micro: i64 = 0;
    if (std.mem.indexOfScalar(u8, text, '.')) |dot| {
        for (text[dot + 1 ..]) |byte| if (!digit(byte)) return null;
        var carry = false;
        micro = fraction(text[dot + 1 ..], &carry);
        if (carry) micro = 1000000;
        text = text[0..dot];
    }
    var seconds: i64 = 0;
    if (std.mem.indexOfScalar(u8, text, ':') == null) {
        if (text.len == 0 or text.len > 7) return null;
        for (text) |byte| if (!digit(byte)) return null;
        const value = number(text);
        if (@mod(value, 100) > 59 or @mod(@divTrunc(value, 100), 100) > 59) return null;
        seconds = @divTrunc(value, 10000) * 3600 + @mod(@divTrunc(value, 100), 100) * 60 + @mod(value, 100);
    } else {
        var parts = std.mem.splitScalar(u8, text, ':');
        var scale: i64 = 3600;
        while (parts.next()) |part| {
            if (scale == 0 or part.len == 0 or part.len > 3) return null;
            for (part) |byte| if (!digit(byte)) return null;
            const value = number(part);
            if (scale != 3600 and value > 59) return null;
            seconds += value * scale;
            scale = @divTrunc(scale, 60);
        }
    }
    seconds += day_part * 86400;
    if (seconds > 839 * 3600) return null;
    const total = seconds * 1000000 + micro;
    return if (negative) -total else total;
}

/// Text built in a caller's buffer; `full` instead of an overflow.
pub const Writer = struct {
    buffer: []u8,
    len: usize = 0,
    full: bool = false,

    pub fn text(self: *Writer, value: []const u8) void {
        if (value.len > self.buffer.len - self.len) {
            self.full = true;
            return;
        }
        @memcpy(self.buffer[self.len..][0..value.len], value);
        self.len += value.len;
    }

    pub fn byte(self: *Writer, value: u8) void {
        self.text(&.{value});
    }

    /// `value` (not negative) zero-padded to `width` digits.
    pub fn padded(self: *Writer, value: i64, width: usize) void {
        var digits: [20]u8 = undefined;
        var rest: u64 = @intCast(@max(value, 0));
        var at: usize = digits.len;
        while (rest != 0 or digits.len - at < width) {
            at -= 1;
            digits[at] = '0' + @as(u8, @intCast(rest % 10));
            rest /= 10;
        }
        self.text(digits[at..]);
    }

    pub fn slice(self: *const Writer) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub fn writeDate(out: *Writer, value: *const DateTime) void {
    out.padded(value.year, 4);
    out.byte('-');
    out.padded(value.month, 2);
    out.byte('-');
    out.padded(value.day, 2);
}

/// `YYYY-MM-DD HH:MM:SS[.ffffff]`, or `-infinity` for the zero date.
pub fn writeDateTime(out: *Writer, value: *const DateTime) void {
    if (value.zero()) return out.text("-infinity");
    writeDate(out, value);
    out.byte(' ');
    out.padded(value.hour, 2);
    out.byte(':');
    out.padded(value.minute, 2);
    out.byte(':');
    out.padded(value.second, 2);
    if (value.micro != 0) {
        out.byte('.');
        out.padded(value.micro, 6);
    }
}

pub fn writeTime(out: *Writer, micros: i64) void {
    const total: i64 = @intCast(@abs(micros));
    if (micros < 0) out.byte('-');
    out.padded(@divTrunc(total, 3600000000), 2);
    out.byte(':');
    out.padded(@mod(@divTrunc(total, 60000000), 60), 2);
    out.byte(':');
    out.padded(@mod(@divTrunc(total, 1000000), 60), 2);
    if (@mod(total, 1000000) != 0) {
        out.byte('.');
        out.padded(@mod(total, 1000000), 6);
    }
}

/// WEEK(date, mode) with the year it belongs to (calc_week's rules as the
/// manual's mode table states them): bit 0 Monday first, bit 1 weeks
/// 1-53, bit 2 the first week has the year's first `first` weekday.
pub fn week(value: *const DateTime, mode_in: i64, year: *i64) i64 {
    const mode = @as(u3, @intCast(@mod(mode_in, 8)));
    const monday_first = (mode & 1) != 0;
    // Without Monday first, bit 2's sense is inverted.
    const first_weekday = if (monday_first) (mode & 4) != 0 else (mode & 4) == 0;
    // Modes 0, 1, 4 and 5 number from 0; YEARWEEK and the others from 1.
    const from_one = (mode & 2) != 0;
    const today = days(value);
    year.* = value.year;
    var start = weekOne(value.year, monday_first, first_weekday);
    if (today < start) {
        if (!from_one) return 0;
        year.* -= 1;
        start = weekOne(value.year - 1, monday_first, first_weekday);
        return @divFloor(today - start, 7) + 1;
    }
    if (from_one and today >= weekOne(value.year + 1, monday_first, first_weekday)) {
        year.* += 1;
        return 1;
    }
    return @divFloor(today - start, 7) + 1;
}

/// The day number week 1 of `year` starts on.
fn weekOne(year: i64, monday_first: bool, first_weekday: bool) i64 {
    const january = dayNumber(year, 1, 1);
    // January 1st's position in its week.
    const position = @mod(january + @as(i64, if (monday_first) 3 else 4), 7);
    if (first_weekday) return if (position == 0) january else january + 7 - position;
    // The week with four or more days in the year.
    return if (position <= 3) january - position else january + 7 - position;
}

fn suffix(day: i64) []const u8 {
    if (day >= 11 and day <= 13) return "th";
    return switch (@mod(day, 10)) {
        1 => "st",
        2 => "nd",
        3 => "rd",
        else => "th",
    };
}

fn hour12(hour: i64) i64 {
    const rest = @mod(hour, 12);
    return if (rest == 0) 12 else rest;
}

/// DATE_FORMAT.
pub fn format(value: *const DateTime, pattern: []const u8, out: *Writer) void {
    var at: usize = 0;
    var year: i64 = 0;
    while (at < pattern.len) : (at += 1) {
        const byte = pattern[at];
        if (byte != '%' or at + 1 == pattern.len) {
            out.byte(byte);
            continue;
        }
        at += 1;
        switch (pattern[at]) {
            'Y' => out.padded(value.year, 4),
            'y' => out.padded(@mod(value.year, 100), 2),
            'm' => out.padded(value.month, 2),
            'c' => out.padded(value.month, 1),
            'M' => if (value.month >= 1) out.text(month_names[@intCast(value.month - 1)]),
            'b' => if (value.month >= 1) out.text(month_names[@intCast(value.month - 1)][0..3]),
            'd' => out.padded(value.day, 2),
            'e' => out.padded(value.day, 1),
            'D' => {
                out.padded(value.day, 1);
                out.text(suffix(value.day));
            },
            'j' => out.padded(if (value.zero()) 0 else dayOfYear(value), 3),
            'H' => out.padded(value.hour, 2),
            'k' => out.padded(value.hour, 1),
            'h', 'I' => out.padded(hour12(value.hour), 2),
            'l' => out.padded(hour12(value.hour), 1),
            'i' => out.padded(value.minute, 2),
            's', 'S' => out.padded(value.second, 2),
            'f' => out.padded(value.micro, 6),
            'p' => out.text(if (value.hour < 12) "AM" else "PM"),
            'r' => {
                out.padded(hour12(value.hour), 2);
                out.byte(':');
                out.padded(value.minute, 2);
                out.byte(':');
                out.padded(value.second, 2);
                out.text(if (value.hour < 12) " AM" else " PM");
            },
            'T' => {
                out.padded(value.hour, 2);
                out.byte(':');
                out.padded(value.minute, 2);
                out.byte(':');
                out.padded(value.second, 2);
            },
            'W' => if (!value.zero()) out.text(day_names[@intCast(weekday(value))]),
            'a' => if (!value.zero()) out.text(day_names[@intCast(weekday(value))][0..3]),
            'w' => out.padded(@mod(weekday(value) + 1, 7), 1),
            'U' => out.padded(week(value, 0, &year), 2),
            'u' => out.padded(week(value, 1, &year), 2),
            'V' => out.padded(week(value, 2, &year), 2),
            'v' => out.padded(week(value, 3, &year), 2),
            'X' => {
                _ = week(value, 2, &year);
                out.padded(year, 4);
            },
            'x' => {
                _ = week(value, 3, &year);
                out.padded(year, 4);
            },
            else => out.byte(pattern[at]),
        }
    }
}

/// Whether a DATE_FORMAT / STR_TO_DATE pattern reads a time of day.
pub fn patternHasTime(pattern: []const u8) bool {
    var at: usize = 0;
    while (at + 1 < pattern.len) : (at += 1) {
        if (pattern[at] != '%') continue;
        at += 1;
        switch (pattern[at]) {
            'H', 'k', 'h', 'I', 'l', 'i', 's', 'S', 'f', 'p', 'r', 'T' => return true,
            else => {},
        }
    }
    return false;
}

/// Whether a pattern reads any date part.
pub fn patternHasDate(pattern: []const u8) bool {
    var at: usize = 0;
    while (at + 1 < pattern.len) : (at += 1) {
        if (pattern[at] != '%') continue;
        at += 1;
        switch (pattern[at]) {
            'Y', 'y', 'm', 'c', 'M', 'b', 'd', 'e', 'D', 'j' => return true,
            else => {},
        }
    }
    return false;
}

fn takeNumber(text: []const u8, at: *usize, width: usize) ?i64 {
    const start = at.*;
    while (at.* < text.len and at.* - start < width and digit(text[at.*])) at.* += 1;
    if (at.* == start) return null;
    return number(text[start..at.*]);
}

fn takeName(text: []const u8, at: *usize, names: []const []const u8, short: bool) ?i64 {
    for (names, 1..) |full, position| {
        const name = if (short) full[0..3] else full;
        if (text.len - at.* < name.len or !std.ascii.eqlIgnoreCase(text[at.*..][0..name.len], name)) continue;
        at.* += name.len;
        return @intCast(position);
    }
    return null;
}

/// STR_TO_DATE; null when the text does not match.
pub fn parseFormat(text: []const u8, pattern: []const u8) ?DateTime {
    var out: DateTime = .{};
    var at: usize = 0;
    var index: usize = 0;
    var pm: ?bool = null;
    var year_day: ?i64 = null;
    while (index < pattern.len) : (index += 1) {
        const byte = pattern[index];
        if (byte == ' ') {
            while (at < text.len and text[at] == ' ') at += 1;
            continue;
        }
        if (byte != '%' or index + 1 == pattern.len) {
            if (at == text.len or text[at] != byte) return null;
            at += 1;
            continue;
        }
        index += 1;
        while (at < text.len and text[at] == ' ') at += 1;
        switch (pattern[index]) {
            'Y' => {
                const start = at;
                const value = takeNumber(text, &at, 4) orelse return null;
                out.year = fullYear(value, at - start);
            },
            'y' => out.year = fullYear(takeNumber(text, &at, 2) orelse return null, 2),
            'm', 'c' => out.month = takeNumber(text, &at, 2) orelse return null,
            'M' => out.month = takeName(text, &at, &month_names, false) orelse return null,
            'b' => out.month = takeName(text, &at, &month_names, true) orelse return null,
            'd', 'e' => out.day = takeNumber(text, &at, 2) orelse return null,
            'D' => {
                out.day = takeNumber(text, &at, 2) orelse return null;
                at = @min(at + 2, text.len);
            },
            'j' => year_day = takeNumber(text, &at, 3) orelse return null,
            'H', 'k', 'h', 'I', 'l' => out.hour = takeNumber(text, &at, 2) orelse return null,
            'i' => out.minute = takeNumber(text, &at, 2) orelse return null,
            's', 'S' => out.second = takeNumber(text, &at, 2) orelse return null,
            'f' => {
                const start = at;
                _ = takeNumber(text, &at, 6) orelse return null;
                var carry = false;
                out.micro = fraction(text[start..at], &carry);
            },
            'p' => {
                if (text.len - at < 2) return null;
                pm = if (std.ascii.eqlIgnoreCase(text[at..][0..2], "PM")) true else if (std.ascii.eqlIgnoreCase(text[at..][0..2], "AM")) false else return null;
                at += 2;
            },
            'T', 'r' => {
                out.hour = takeNumber(text, &at, 2) orelse return null;
                if (at == text.len or text[at] != ':') return null;
                at += 1;
                out.minute = takeNumber(text, &at, 2) orelse return null;
                if (at == text.len or text[at] != ':') return null;
                at += 1;
                out.second = takeNumber(text, &at, 2) orelse return null;
                if (pattern[index] == 'r') {
                    while (at < text.len and text[at] == ' ') at += 1;
                    if (text.len - at < 2) return null;
                    pm = std.ascii.eqlIgnoreCase(text[at..][0..2], "PM");
                    at += 2;
                }
            },
            'W' => _ = takeName(text, &at, &day_names, false) orelse return null,
            'a' => _ = takeName(text, &at, &day_names, true) orelse return null,
            '%' => {
                if (at == text.len or text[at] != '%') return null;
                at += 1;
            },
            else => return null,
        }
    }
    if (pm) |afternoon| {
        if (out.hour < 1 or out.hour > 12) return null;
        out.hour = @mod(out.hour, 12) + @as(i64, if (afternoon) 12 else 0);
    }
    if (year_day) |position| {
        if (position < 1 or position > 366 or out.year == 0) return null;
        const date = fromDayNumber(dayNumber(out.year, 1, 1) + position - 1);
        out.month = date.month;
        out.day = date.day;
    }
    out.has_time = patternHasTime(pattern);
    if (patternHasDate(pattern) and out.zero()) return null;
    if (!valid(&out)) return null;
    return out;
}

fn microseconds(value: *const DateTime) i64 {
    return (days(value) * 86400 + daySeconds(value)) * 1000000 + value.micro;
}

/// TIMESTAMPDIFF(unit, from, to): whole units, truncated toward zero.
pub fn difference(unit: []const u8, from: *const DateTime, to: *const DateTime) ?i64 {
    const table = [_]struct { name: []const u8, micros: i64, months: i64 }{
        .{ .name = "MICROSECOND", .micros = 1, .months = 0 },
        .{ .name = "SECOND", .micros = 1000000, .months = 0 },
        .{ .name = "MINUTE", .micros = 60000000, .months = 0 },
        .{ .name = "HOUR", .micros = 3600000000, .months = 0 },
        .{ .name = "DAY", .micros = 86400000000, .months = 0 },
        .{ .name = "WEEK", .micros = 604800000000, .months = 0 },
        .{ .name = "MONTH", .micros = 0, .months = 1 },
        .{ .name = "QUARTER", .micros = 0, .months = 3 },
        .{ .name = "YEAR", .micros = 0, .months = 12 },
    };
    for (table) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name, unit)) continue;
        const span = microseconds(to) - microseconds(from);
        if (entry.months == 0) return @divTrunc(span, entry.micros);
        const early = if (span >= 0) from else to;
        const late = if (span >= 0) to else from;
        var months = (late.year - early.year) * 12 + late.month - early.month;
        const early_rest = (early.day * 86400 + daySeconds(early)) * 1000000 + early.micro;
        const late_rest = (late.day * 86400 + daySeconds(late)) * 1000000 + late.micro;
        if (late_rest < early_rest) months -= 1;
        const whole = @divTrunc(months, entry.months);
        return if (span >= 0) whole else -whole;
    }
    return null;
}
