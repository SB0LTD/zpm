//! to_char / to_timestamp / to_date / to_number (Layer 0): PostgreSQL 18
//! formatting.c's parse_format, DCH_to_char, DCH_from_char,
//! do_to_timestamp and NUM_processor with its to_char front ends, in the C
//! locale (English names, "." decimal point, "," group separator, " "
//! currency symbol, "+"/"-" signs).
//!
//! Templates are parsed on the fly (a node iterator over the template
//! bytes), so nothing is stored per node; output goes to caller storage
//! and fails with TextCapacity when it does not fit. Errors carry
//! PostgreSQL's message, DETAIL and HINT through the caller's report.
const std = @import("std");
const types = @import("types.sig");
pub const temporal = @import("temporal.sig");
const messages = @import("messages.sig");
pub const decode = @import("datetime_decode.sig");
const Error = types.Error;

pub const Report = ?*messages.Report;
pub const Control = ?*types.ExecutionControl;

fn tick(control: Control) Error!void {
    if (control) |active| try active.checkpoint();
}

fn raise(report: Report, err: Error) messages.Builder {
    if (report) |r| return r.begin(err);
    return .{ .report = null, .err = err };
}

// ---- characters -------------------------------------------------------------

fn isSpace(c: u8) bool {
    return c == ' ' or (c >= 0x09 and c <= 0x0d);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn lowerByte(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn absInt(value: i64) i64 {
    return if (value < 0) -value else value;
}

fn upperByte(c: u8) u8 {
    return if (c >= 'a' and c <= 'z') c - 32 else c;
}

/// is_separator_char: printable ASCII that is not a letter or digit.
fn separatorChar(c: u8) bool {
    return c > 0x20 and c < 0x7f and !isAlpha(c) and !isDigit(c);
}

/// pg_mblen over UTF-8, cut at the end of `text`.
fn mblen(text: []const u8, at: usize) usize {
    const c = text[at];
    const width: usize = if (c & 0x80 == 0) 1 else if (c & 0xe0 == 0xc0) 2 else if (c & 0xf0 == 0xe0) 3 else if (c & 0xf8 == 0xf0) 4 else 1;
    return @min(width, text.len - at);
}

fn prefixed(text: []const u8, word: []const u8) bool {
    return text.len >= word.len and std.mem.eql(u8, text[0..word.len], word);
}

// ---- output -----------------------------------------------------------------

const Out = struct {
    buf: []u8,
    len: usize = 0,

    fn byte(self: *Out, c: u8) Error!void {
        if (self.len >= self.buf.len) return error.TextCapacity;
        self.buf[self.len] = c;
        self.len += 1;
    }

    fn text(self: *Out, s: []const u8) Error!void {
        for (s) |c| try self.byte(c);
    }

    fn repeat(self: *Out, c: u8, count: usize) Error!void {
        for (0..count) |_| try self.byte(c);
    }

    /// sprintf("%*s", -width, s): left-justified.
    fn padded(self: *Out, s: []const u8, width: usize) Error!void {
        try self.text(s);
        if (s.len < width) try self.repeat(' ', width - s.len);
    }
};

/// sprintf("%0*lld", width, value).
fn intText(value: i64, width: usize, buf: *[48]u8) []const u8 {
    var digits: [24]u8 = undefined;
    var at: usize = digits.len;
    var magnitude: u64 = @abs(value);
    while (true) {
        at -= 1;
        digits[at] = @intCast('0' + magnitude % 10);
        magnitude /= 10;
        if (magnitude == 0) break;
    }
    const negative = value < 0;
    const count = digits.len - at + @intFromBool(negative);
    var len: usize = 0;
    if (negative) {
        buf[0] = '-';
        len = 1;
    }
    var zeros = if (width > count) width - count else 0;
    while (zeros > 0) : (zeros -= 1) {
        buf[len] = '0';
        len += 1;
    }
    @memcpy(buf[len..][0 .. digits.len - at], digits[at..]);
    return buf[0 .. len + digits.len - at];
}

/// get_th: ST/ND/RD/TH for the number text's last digit.
fn ordinal(num: []const u8, upper: bool, report: Report) Error![]const u8 {
    if (num.len == 0 or !isDigit(num[num.len - 1])) return raise(report, error.InvalidTextRepresentation).message("\"{s}\" is not a number", .{num}).raise();
    var last = num[num.len - 1];
    if (num.len > 1 and num[num.len - 2] == '1') last = 0;
    return switch (last) {
        '1' => if (upper) "ST" else "st",
        '2' => if (upper) "ND" else "nd",
        '3' => if (upper) "RD" else "rd",
        else => if (upper) "TH" else "th",
    };
}

// ---- keywords ---------------------------------------------------------------

const DateMode = enum(u8) { none, gregorian, isoweek };

const Dch = enum(u8) {
    A_D, A_M, AD, AM, B_C, BC, CC, DAY, DDD, DD, DY, Day, Dy, D,
    FF1, FF2, FF3, FF4, FF5, FF6, FX, HH24, HH12, HH, IDDD, ID, IW, IYYY, IYY, IY, I, J,
    MI, MM, MONTH, MON, MS, Month, Mon, OF, P_M, PM, Q, RM, SSSS, SS, TZH, TZM, TZ, US,
    WW, W, Y_YYY, YYYY, YYY, YY, Y,
    a_d, a_m, ad, am, b_c, bc, day, dy, month, mon, p_m, pm, rm, tz,
};

const Num = enum(u8) { COMMA, DEC, ZERO, NINE, B, C, D, E, FM, G, L, MI, PL, PR, RN, SG, SP, S, TH, V, rn, th };

const Keyword = struct { name: []const u8, id: u8, digit: bool = false, mode: DateMode = .none };

fn dk(name: []const u8, id: Dch, digit: bool, mode: DateMode) Keyword {
    return .{ .name = name, .id = @intFromEnum(id), .digit = digit, .mode = mode };
}

fn nk(name: []const u8, id: Num) Keyword {
    return .{ .name = name, .id = @intFromEnum(id) };
}

const G = DateMode.gregorian;
const O = DateMode.isoweek;
const N = DateMode.none;

/// DCH_keywords, in PostgreSQL's order.
const dch_keywords = [_]Keyword{
    dk("A.D.", .A_D, false, N),  dk("A.M.", .A_M, false, N),   dk("AD", .AD, false, N),       dk("AM", .AM, false, N),
    dk("B.C.", .B_C, false, N),  dk("BC", .BC, false, N),      dk("CC", .CC, true, N),        dk("DAY", .DAY, false, N),
    dk("DDD", .DDD, true, G),    dk("DD", .DD, true, G),       dk("DY", .DY, false, N),       dk("Day", .Day, false, N),
    dk("Dy", .Dy, false, N),     dk("D", .D, true, G),         dk("FF1", .FF1, true, N),      dk("FF2", .FF2, true, N),
    dk("FF3", .FF3, true, N),    dk("FF4", .FF4, true, N),     dk("FF5", .FF5, true, N),      dk("FF6", .FF6, true, N),
    dk("FX", .FX, false, N),     dk("HH24", .HH24, true, N),   dk("HH12", .HH12, true, N),    dk("HH", .HH, true, N),
    dk("IDDD", .IDDD, true, O),  dk("ID", .ID, true, O),       dk("IW", .IW, true, O),        dk("IYYY", .IYYY, true, O),
    dk("IYY", .IYY, true, O),    dk("IY", .IY, true, O),       dk("I", .I, true, O),          dk("J", .J, true, N),
    dk("MI", .MI, true, N),      dk("MM", .MM, true, G),       dk("MONTH", .MONTH, false, G), dk("MON", .MON, false, G),
    dk("MS", .MS, true, N),      dk("Month", .Month, false, G), dk("Mon", .Mon, false, G),    dk("OF", .OF, false, N),
    dk("P.M.", .P_M, false, N),  dk("PM", .PM, false, N),      dk("Q", .Q, true, N),          dk("RM", .RM, false, G),
    dk("SSSSS", .SSSS, true, N), dk("SSSS", .SSSS, true, N),   dk("SS", .SS, true, N),        dk("TZH", .TZH, false, N),
    dk("TZM", .TZM, true, N),    dk("TZ", .TZ, false, N),      dk("US", .US, true, N),        dk("WW", .WW, true, G),
    dk("W", .W, true, G),        dk("Y,YYY", .Y_YYY, true, G), dk("YYYY", .YYYY, true, G),    dk("YYY", .YYY, true, G),
    dk("YY", .YY, true, G),      dk("Y", .Y, true, G),         dk("a.d.", .a_d, false, N),    dk("a.m.", .a_m, false, N),
    dk("ad", .ad, false, N),     dk("am", .am, false, N),      dk("b.c.", .b_c, false, N),    dk("bc", .bc, false, N),
    dk("cc", .CC, true, N),      dk("day", .day, false, N),    dk("ddd", .DDD, true, G),      dk("dd", .DD, true, G),
    dk("dy", .dy, false, N),     dk("d", .D, true, G),         dk("ff1", .FF1, true, N),      dk("ff2", .FF2, true, N),
    dk("ff3", .FF3, true, N),    dk("ff4", .FF4, true, N),     dk("ff5", .FF5, true, N),      dk("ff6", .FF6, true, N),
    dk("fx", .FX, false, N),     dk("hh24", .HH24, true, N),   dk("hh12", .HH12, true, N),    dk("hh", .HH, true, N),
    dk("iddd", .IDDD, true, O),  dk("id", .ID, true, O),       dk("iw", .IW, true, O),        dk("iyyy", .IYYY, true, O),
    dk("iyy", .IYY, true, O),    dk("iy", .IY, true, O),       dk("i", .I, true, O),          dk("j", .J, true, N),
    dk("mi", .MI, true, N),      dk("mm", .MM, true, G),       dk("month", .month, false, G), dk("mon", .mon, false, G),
    dk("ms", .MS, true, N),      dk("of", .OF, false, N),      dk("p.m.", .p_m, false, N),    dk("pm", .pm, false, N),
    dk("q", .Q, true, N),        dk("rm", .rm, false, G),      dk("sssss", .SSSS, true, N),   dk("ssss", .SSSS, true, N),
    dk("ss", .SS, true, N),      dk("tzh", .TZH, false, N),    dk("tzm", .TZM, true, N),      dk("tz", .tz, false, N),
    dk("us", .US, true, N),      dk("ww", .WW, true, G),       dk("w", .W, true, G),          dk("y,yyy", .Y_YYY, true, G),
    dk("yyyy", .YYYY, true, G),  dk("yyy", .YYY, true, G),     dk("yy", .YY, true, G),        dk("y", .Y, true, G),
};

/// NUM_keywords, in PostgreSQL's order.
const num_keywords = [_]Keyword{
    nk(",", .COMMA), nk(".", .DEC), nk("0", .ZERO), nk("9", .NINE), nk("B", .B),   nk("C", .C),   nk("D", .D),     nk("EEEE", .E),
    nk("FM", .FM),   nk("G", .G),   nk("L", .L),    nk("MI", .MI),  nk("PL", .PL), nk("PR", .PR), nk("RN", .RN),   nk("SG", .SG),
    nk("SP", .SP),   nk("S", .S),   nk("TH", .TH),  nk("V", .V),    nk("b", .B),   nk("c", .C),   nk("d", .D),     nk("eeee", .E),
    nk("fm", .FM),   nk("g", .G),   nk("l", .L),    nk("mi", .MI),  nk("pl", .PL), nk("pr", .PR), nk("rn", .rn),   nk("sg", .SG),
    nk("sp", .SP),   nk("s", .S),   nk("th", .th),  nk("v", .V),
};

/// index_seq_search: the first keyword of the first character's group
/// that prefixes `text`.
fn keywordAt(text: []const u8, table: []const Keyword) ?*const Keyword {
    if (text.len == 0 or text[0] <= ' ' or text[0] >= '~') return null;
    for (table) |*keyword| {
        if (keyword.name[0] != text[0]) continue;
        if (prefixed(text, keyword.name)) return keyword;
    }
    return null;
}

// ---- parse_format -----------------------------------------------------------

const S_FM: u8 = 0x01;
const S_TH: u8 = 0x02;
const S_th: u8 = 0x04;
const S_SP: u8 = 0x08;
const S_TM: u8 = 0x10;

const NodeKind = enum(u8) { end, action, char, separator, space };

const Node = struct {
    kind: NodeKind = .end,
    suffix: u8 = 0,
    key: *const Keyword = &dch_keywords[0],
    char: []const u8 = "",

    fn fm(self: Node) bool {
        return self.suffix & S_FM != 0;
    }
    fn thth(self: Node) bool {
        return self.suffix & (S_TH | S_th) != 0;
    }
    fn tm(self: Node) bool {
        return self.suffix & S_TM != 0;
    }
    fn dch(self: Node) Dch {
        return @enumFromInt(self.key.id);
    }
    fn num(self: Node) Num {
        return @enumFromInt(self.key.id);
    }
};

/// parse_format as an iterator: the DCH flavor reads the FM/TM prefixes,
/// TH/th/SP suffixes and separators; the NUM flavor only keywords.
const Parser = struct {
    text: []const u8,
    datetime: bool,
    at: usize = 0,
    quoted: bool = false,

    fn next(self: *Parser) Node {
        const text = self.text;
        const table: []const Keyword = if (self.datetime) &dch_keywords else &num_keywords;
        while (true) {
            if (self.quoted) {
                if (self.at >= text.len) {
                    self.quoted = false;
                    return .{};
                }
                if (text[self.at] == '"') {
                    self.at += 1;
                    self.quoted = false;
                    continue;
                }
                if (text[self.at] == '\\' and self.at + 1 < text.len) self.at += 1;
                const width = mblen(text, self.at);
                const node: Node = .{ .kind = .char, .char = text[self.at..][0..width] };
                self.at += width;
                return node;
            }
            if (self.at >= text.len) return .{};
            var suffix: u8 = 0;
            if (self.datetime) {
                const rest = text[self.at..];
                if (prefixed(rest, "FM") or prefixed(rest, "fm")) {
                    suffix |= S_FM;
                    self.at += 2;
                } else if (prefixed(rest, "TM") or prefixed(rest, "tm")) {
                    suffix |= S_TM;
                    self.at += 2;
                }
            }
            if (self.at >= text.len) return .{};
            if (keywordAt(text[self.at..], table)) |keyword| {
                self.at += keyword.name.len;
                if (self.datetime and self.at < text.len) {
                    const rest = text[self.at..];
                    if (prefixed(rest, "TH")) {
                        suffix |= S_TH;
                        self.at += 2;
                    } else if (prefixed(rest, "th")) {
                        suffix |= S_th;
                        self.at += 2;
                    } else if (prefixed(rest, "SP")) {
                        suffix |= S_SP;
                        self.at += 2;
                    }
                }
                return .{ .kind = .action, .suffix = suffix, .key = keyword };
            }
            if (text[self.at] == '"') {
                self.at += 1;
                self.quoted = true;
                continue;
            }
            if (text[self.at] == '\\' and self.at + 1 < text.len and text[self.at + 1] == '"') self.at += 1;
            const width = mblen(text, self.at);
            const c = text[self.at];
            const kind: NodeKind = if (self.datetime and separatorChar(c)) .separator else if (isSpace(c)) .space else .char;
            const node: Node = .{ .kind = kind, .char = text[self.at..][0..width] };
            self.at += width;
            return node;
        }
    }

    fn peek(self: *const Parser) Node {
        var copy = self.*;
        return copy.next();
    }
};

/// is_next_separator.
fn nextIsSeparator(node: Node, after: *const Parser) bool {
    if (node.kind == .end) return false;
    if (node.kind == .action and node.thth()) return true;
    const next = after.peek();
    if (next.kind == .end) return true;
    if (next.kind == .action) return !next.key.digit;
    if (next.char.len == 1 and isDigit(next.char[0])) return false;
    return true;
}

// ---- calendar ---------------------------------------------------------------

const postgres_epoch_jdate: i64 = 2451545;

fn date2j(year: i64, month: i64, day: i64) i64 {
    return decode.date2j(year, month, day);
}

const Ymd = struct { year: i64, mon: i64, mday: i64 };

fn j2date(jd: i64) Ymd {
    var tm: decode.Tm = .{};
    decode.j2date(jd, &tm);
    return .{ .year = tm.year, .mon = tm.mon, .mday = tm.mday };
}

/// j2day: 0 = Sunday.
fn j2day(jd: i64) i64 {
    var date = jd + 1;
    date = @rem(date, 7);
    if (date < 0) date += 7;
    return date;
}

fn isoweek2j(year: i64, week: i64) i64 {
    const day4 = date2j(year, 1, 4);
    const day0 = j2day(day4 - 1);
    return (week - 1) * 7 + (day4 - day0);
}

fn date2isoweek(year: i64, mon: i64, mday: i64) i64 {
    const dayn = date2j(year, mon, mday);
    var day4 = date2j(year, 1, 4);
    var day0 = j2day(day4 - 1);
    if (dayn < day4 - day0) {
        day4 = date2j(year - 1, 1, 4);
        day0 = j2day(day4 - 1);
    }
    var result = @divTrunc(dayn - (day4 - day0), 7) + 1;
    if (result >= 52) {
        day4 = date2j(year + 1, 1, 4);
        day0 = j2day(day4 - 1);
        if (dayn >= day4 - day0) result = @divTrunc(dayn - (day4 - day0), 7) + 1;
    }
    return result;
}

fn date2isoyear(year_in: i64, mon: i64, mday: i64) i64 {
    var year = year_in;
    const dayn = date2j(year, mon, mday);
    var day4 = date2j(year, 1, 4);
    var day0 = j2day(day4 - 1);
    if (dayn < day4 - day0) {
        day4 = date2j(year - 1, 1, 4);
        day0 = j2day(day4 - 1);
        year -= 1;
    }
    const result = @divTrunc(dayn - (day4 - day0), 7) + 1;
    if (result >= 52) {
        day4 = date2j(year + 1, 1, 4);
        day0 = j2day(day4 - 1);
        if (dayn >= day4 - day0) year += 1;
    }
    return year;
}

fn date2isoyearday(year: i64, mon: i64, mday: i64) i64 {
    return date2j(year, mon, mday) - isoweek2j(date2isoyear(year, mon, mday), 1) + 1;
}

fn isLeap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

// ---- to_char (DCH) ----------------------------------------------------------

/// TmToChar: broken-down time (C int semantics), fractional seconds and
/// the zone abbreviation (null for timestamp and interval).
pub const Tm = struct {
    sec: i64 = 0,
    min: i64 = 0,
    hour: i64 = 0,
    mday: i64 = 1,
    mon: i64 = 1,
    year: i64 = 0,
    wday: i64 = 0,
    yday: i64 = 0,
    /// Seconds east of UTC.
    gmtoff: i64 = 0,
    fsec: i64 = 0,
    tzn: ?[]const u8 = null,
};

/// timestamp2tm of local microseconds, with wday and yday as
/// timestamp_to_char computes them.
pub fn timestampTm(local_us: i64, gmtoff: i64, tzn: ?[]const u8) Tm {
    const days = @divFloor(local_us, temporal.usecs_per_day);
    const time = local_us - days * temporal.usecs_per_day;
    const ymd = j2date(days + postgres_epoch_jdate);
    const thisdate = date2j(ymd.year, ymd.mon, ymd.mday);
    return .{
        .year = ymd.year,
        .mon = ymd.mon,
        .mday = ymd.mday,
        .hour = @divTrunc(time, temporal.usecs_per_hour),
        .min = @rem(@divTrunc(time, temporal.usecs_per_minute), 60),
        .sec = @rem(@divTrunc(time, temporal.usecs_per_second), 60),
        .fsec = @rem(time, temporal.usecs_per_second),
        .wday = @rem(thisdate + 1, 7),
        .yday = thisdate - date2j(ymd.year, 1, 1) + 1,
        .gmtoff = gmtoff,
        .tzn = tzn,
    };
}

/// interval2itm, as interval_to_char fills TmToChar.
pub fn intervalTm(value: temporal.Interval) Tm {
    var time = value.us;
    const hour = @divTrunc(time, temporal.usecs_per_hour);
    time -= hour * temporal.usecs_per_hour;
    const min = @divTrunc(time, temporal.usecs_per_minute);
    time -= min * temporal.usecs_per_minute;
    const sec = @divTrunc(time, temporal.usecs_per_second);
    time -= sec * temporal.usecs_per_second;
    const year: i64 = @divTrunc(@as(i64, value.months), 12);
    const mon: i64 = @rem(@as(i64, value.months), 12);
    return .{
        .year = year,
        .mon = mon,
        .mday = value.days,
        .hour = hour,
        .min = min,
        .sec = sec,
        .fsec = time,
        .yday = (year * 12 + mon) * 30 + value.days,
    };
}

const months_full = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const months_short = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const days_full = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const days_short = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const rm_months_upper = [_][]const u8{ "XII", "XI", "X", "IX", "VIII", "VII", "VI", "V", "IV", "III", "II", "I" };
const rm_months_lower = [_][]const u8{ "xii", "xi", "x", "ix", "viii", "vii", "vi", "v", "iv", "iii", "ii", "i" };

const Case = enum { upper, initcap, lower };

/// A name in one case, left-justified to 9 unless FM (or TM, which
/// writes the localized name unpadded).
fn writeName(out: *Out, name: []const u8, case: Case, node: Node, pad: bool) Error!void {
    var buf: [16]u8 = undefined;
    for (name, 0..) |c, i| buf[i] = switch (case) {
        .upper => upperByte(c),
        .lower => lowerByte(c),
        .initcap => if (i == 0) upperByte(c) else lowerByte(c),
    };
    if (pad and !node.fm() and !node.tm()) try out.padded(buf[0..name.len], 9) else try out.text(buf[0..name.len]);
}

fn invalidForInterval(interval: bool, report: Report) Error!void {
    if (interval) return raise(report, error.InvalidDatetimeFormat).message("invalid format specification for an interval value", .{})
        .hint("Intervals are not tied to specific calendar dates.", .{}).raise();
}

/// A number field: "%0*lld" then the TH/th suffix.
fn numberField(out: *Out, value: i64, width: usize, node: Node, report: Report) Error!void {
    var buf: [48]u8 = undefined;
    const digits = intText(value, width, &buf);
    try out.text(digits);
    if (node.thth()) try out.text(try ordinal(digits, node.suffix & S_TH != 0, report));
}

/// ADJUST_YEAR.
fn adjustYear(year: i64, interval: bool) i64 {
    if (interval) return year;
    return if (year <= 0) -(year - 1) else year;
}

/// DCH_to_char: `template` applied to `tm` into `buffer`; returns the length.
pub fn toChar(tm: *const Tm, interval: bool, template: []const u8, buffer: []u8, report: Report, control: Control) Error!usize {
    var out: Out = .{ .buf = buffer };
    var parser: Parser = .{ .text = template, .datetime = true };
    while (true) {
        try tick(control);
        const n = parser.next();
        if (n.kind == .end) break;
        if (n.kind != .action) {
            try out.text(n.char);
            continue;
        }
        const fm = n.fm();
        switch (n.dch()) {
            .A_M, .P_M => try out.text(if (@rem(tm.hour, 24) >= 12) "P.M." else "A.M."),
            .AM, .PM => try out.text(if (@rem(tm.hour, 24) >= 12) "PM" else "AM"),
            .a_m, .p_m => try out.text(if (@rem(tm.hour, 24) >= 12) "p.m." else "a.m."),
            .am, .pm => try out.text(if (@rem(tm.hour, 24) >= 12) "pm" else "am"),
            .HH, .HH12 => try numberField(&out, if (@rem(tm.hour, 12) == 0) 12 else @rem(tm.hour, 12), if (fm) 0 else if (tm.hour >= 0) 2 else 3, n, report),
            .HH24 => try numberField(&out, tm.hour, if (fm) 0 else if (tm.hour >= 0) 2 else 3, n, report),
            .MI => try numberField(&out, tm.min, if (fm) 0 else if (tm.min >= 0) 2 else 3, n, report),
            .SS => try numberField(&out, tm.sec, if (fm) 0 else if (tm.sec >= 0) 2 else 3, n, report),
            .FF1 => try numberField(&out, @divTrunc(tm.fsec, 100000), 1, n, report),
            .FF2 => try numberField(&out, @divTrunc(tm.fsec, 10000), 2, n, report),
            .FF3, .MS => try numberField(&out, @divTrunc(tm.fsec, 1000), 3, n, report),
            .FF4 => try numberField(&out, @divTrunc(tm.fsec, 100), 4, n, report),
            .FF5 => try numberField(&out, @divTrunc(tm.fsec, 10), 5, n, report),
            .FF6, .US => try numberField(&out, tm.fsec, 6, n, report),
            .SSSS => try numberField(&out, tm.hour * 3600 + tm.min * 60 + tm.sec, 0, n, report),
            .tz => {
                try invalidForInterval(interval, report);
                if (tm.tzn) |name| for (name) |c| try out.byte(lowerByte(c));
            },
            .TZ => {
                try invalidForInterval(interval, report);
                if (tm.tzn) |name| try out.text(name);
            },
            .TZH => {
                try invalidForInterval(interval, report);
                try out.byte(if (tm.gmtoff >= 0) '+' else '-');
                var buf: [48]u8 = undefined;
                try out.text(intText(@divTrunc(absInt(tm.gmtoff), 3600), 2, &buf));
            },
            .TZM => {
                try invalidForInterval(interval, report);
                var buf: [48]u8 = undefined;
                try out.text(intText(@divTrunc(@rem(absInt(tm.gmtoff), 3600), 60), 2, &buf));
            },
            .OF => {
                try invalidForInterval(interval, report);
                const magnitude: i64 = absInt(tm.gmtoff);
                try out.byte(if (tm.gmtoff >= 0) '+' else '-');
                var buf: [48]u8 = undefined;
                try out.text(intText(@divTrunc(magnitude, 3600), if (fm) 0 else 2, &buf));
                if (@rem(magnitude, 3600) != 0) {
                    try out.byte(':');
                    try out.text(intText(@divTrunc(@rem(magnitude, 3600), 60), 2, &buf));
                }
            },
            .A_D, .B_C => {
                try invalidForInterval(interval, report);
                try out.text(if (tm.year <= 0) "B.C." else "A.D.");
            },
            .AD, .BC => {
                try invalidForInterval(interval, report);
                try out.text(if (tm.year <= 0) "BC" else "AD");
            },
            .a_d, .b_c => {
                try invalidForInterval(interval, report);
                try out.text(if (tm.year <= 0) "b.c." else "a.d.");
            },
            .ad, .bc => {
                try invalidForInterval(interval, report);
                try out.text(if (tm.year <= 0) "bc" else "ad");
            },
            .MONTH, .Month, .month => {
                try invalidForInterval(interval, report);
                if (tm.mon == 0) continue;
                const case: Case = switch (n.dch()) {
                    .MONTH => .upper,
                    .Month => .initcap,
                    else => .lower,
                };
                try writeName(&out, months_full[@intCast(tm.mon - 1)], case, n, true);
            },
            .MON, .Mon, .mon => {
                try invalidForInterval(interval, report);
                if (tm.mon == 0) continue;
                const case: Case = switch (n.dch()) {
                    .MON => .upper,
                    .Mon => .initcap,
                    else => .lower,
                };
                try writeName(&out, months_short[@intCast(tm.mon - 1)], case, n, false);
            },
            .MM => try numberField(&out, tm.mon, if (fm) 0 else if (tm.mon >= 0) 2 else 3, n, report),
            .DAY, .Day, .day => {
                try invalidForInterval(interval, report);
                const case: Case = switch (n.dch()) {
                    .DAY => .upper,
                    .Day => .initcap,
                    else => .lower,
                };
                try writeName(&out, days_full[@intCast(tm.wday)], case, n, true);
            },
            .DY, .Dy, .dy => {
                try invalidForInterval(interval, report);
                const case: Case = switch (n.dch()) {
                    .DY => .upper,
                    .Dy => .initcap,
                    else => .lower,
                };
                try writeName(&out, days_short[@intCast(tm.wday)], case, n, false);
            },
            .DDD, .IDDD => try numberField(&out, if (n.dch() == .DDD) tm.yday else date2isoyearday(tm.year, tm.mon, tm.mday), if (fm) 0 else 3, n, report),
            .DD => try numberField(&out, tm.mday, if (fm) 0 else 2, n, report),
            .D => {
                try invalidForInterval(interval, report);
                try numberField(&out, tm.wday + 1, 0, n, report);
            },
            .ID => {
                try invalidForInterval(interval, report);
                try numberField(&out, if (tm.wday == 0) 7 else tm.wday, 0, n, report);
            },
            .WW => try numberField(&out, @divTrunc(tm.yday - 1, 7) + 1, if (fm) 0 else 2, n, report),
            .IW => try numberField(&out, date2isoweek(tm.year, tm.mon, tm.mday), if (fm) 0 else 2, n, report),
            .Q => {
                if (tm.mon == 0) continue;
                try numberField(&out, @divTrunc(tm.mon - 1, 3) + 1, 0, n, report);
            },
            .CC => {
                const century: i64 = if (interval) @divTrunc(tm.year, 100) else if (tm.year > 0) @divTrunc(tm.year - 1, 100) + 1 else @divTrunc(tm.year, 100) - 1;
                const width: usize = if (century <= 99 and century >= -99) (if (fm) 0 else if (century >= 0) 2 else 3) else 0;
                try numberField(&out, century, width, n, report);
            },
            .Y_YYY => {
                const year = adjustYear(tm.year, interval);
                const thousands = @divTrunc(year, 1000);
                var buf: [48]u8 = undefined;
                var text_buf: [64]u8 = undefined;
                var text_len: usize = 0;
                const first = intText(thousands, 0, &buf);
                @memcpy(text_buf[0..first.len], first);
                text_len = first.len;
                text_buf[text_len] = ',';
                text_len += 1;
                const rest = intText(year - thousands * 1000, 3, &buf);
                @memcpy(text_buf[text_len..][0..rest.len], rest);
                text_len += rest.len;
                try out.text(text_buf[0..text_len]);
                if (n.thth()) try out.text(try ordinal(text_buf[0..text_len], n.suffix & S_TH != 0, report));
            },
            .YYYY, .IYYY => {
                const year = adjustYear(if (n.dch() == .YYYY) tm.year else date2isoyear(tm.year, tm.mon, tm.mday), interval);
                try numberField(&out, year, if (fm) 0 else if (adjustYear(tm.year, interval) >= 0) 4 else 5, n, report);
            },
            .YYY, .IYY => {
                const year = adjustYear(if (n.dch() == .YYY) tm.year else date2isoyear(tm.year, tm.mon, tm.mday), interval);
                try numberField(&out, @rem(year, 1000), if (fm) 0 else if (adjustYear(tm.year, interval) >= 0) 3 else 4, n, report);
            },
            .YY, .IY => {
                const year = adjustYear(if (n.dch() == .YY) tm.year else date2isoyear(tm.year, tm.mon, tm.mday), interval);
                try numberField(&out, @rem(year, 100), if (fm) 0 else if (adjustYear(tm.year, interval) >= 0) 2 else 3, n, report);
            },
            .Y, .I => {
                const year = adjustYear(if (n.dch() == .Y) tm.year else date2isoyear(tm.year, tm.mon, tm.mday), interval);
                try numberField(&out, @rem(year, 10), 1, n, report);
            },
            .RM, .rm => {
                if (tm.mon == 0 and tm.year == 0) continue;
                const index: i64 = if (tm.mon == 0) (if (tm.year >= 0) 0 else 11) else if (tm.mon < 0) -1 * (tm.mon + 1) else 12 - tm.mon;
                const names = if (n.dch() == .RM) &rm_months_upper else &rm_months_lower;
                const name = names[@intCast(index)];
                if (fm) try out.text(name) else try out.padded(name, 4);
            },
            .W => try numberField(&out, @divTrunc(tm.mday - 1, 7) + 1, 0, n, report),
            .J => try numberField(&out, date2j(tm.year, tm.mon, tm.mday), 0, n, report),
            .FX => {},
        }
    }
    return out.len;
}

// ---- to_timestamp / to_date (DCH_from_char, do_to_timestamp) ---------------

/// TmFromChar.
const FromChar = struct {
    mode: DateMode = .none,
    hh: i64 = 0,
    pm: i64 = 0,
    mi: i64 = 0,
    ss: i64 = 0,
    ssss: i64 = 0,
    d: i64 = 0,
    dd: i64 = 0,
    ddd: i64 = 0,
    mm: i64 = 0,
    ms: i64 = 0,
    year: i64 = 0,
    bc: i64 = 0,
    ww: i64 = 0,
    w: i64 = 0,
    cc: i64 = 0,
    j: i64 = 0,
    us: i64 = 0,
    yysz: i64 = 0,
    twelve: bool = false,
    tzsign: i64 = 0,
    tzh: i64 = 0,
    tzm: i64 = 0,
    ff: i64 = 0,
    has_tz: bool = false,
    /// Fixed abbreviation offset, seconds east.
    gmtoffset: i64 = 0,
    dynamic: bool = false,
    zone: temporal.Zone = .{},
    abbrev: [10]u8 = undefined,
    abbrev_len: usize = 0,
};

fn setMode(fc: *FromChar, mode: DateMode, report: Report) Error!void {
    if (mode == .none) return;
    if (fc.mode == .none) {
        fc.mode = mode;
    } else if (fc.mode != mode) return raise(report, error.InvalidDatetimeFormat).message("invalid combination of date conventions", .{})
        .hint("Do not mix Gregorian and ISO week date conventions in a formatting template.", .{}).raise();
}

/// from_char_set_int.
fn setInt(dest: *i64, value: i64, node: Node, report: Report) Error!void {
    if (dest.* != 0 and dest.* != value) return raise(report, error.InvalidDatetimeFormat).message("conflicting values for \"{s}\" field in formatting string", .{node.key.name})
        .detail("This value contradicts a previous setting for the same field type.", .{}).raise();
    dest.* = value;
}

const Strtol = struct { value: i64, end: usize, overflow: bool };

/// strtol(text + at, &end, 10) over `text[at..limit]`.
fn strtol(text: []const u8, at: usize, limit: usize) Strtol {
    var p = at;
    while (p < limit and isSpace(text[p])) p += 1;
    var negative = false;
    if (p < limit and (text[p] == '+' or text[p] == '-')) {
        negative = text[p] == '-';
        p += 1;
    }
    const start = p;
    var value: i64 = 0;
    var overflow = false;
    while (p < limit and isDigit(text[p])) : (p += 1) {
        const digit: i64 = text[p] - '0';
        if (overflow) continue;
        const product = @mulWithOverflow(value, 10);
        const sum = @subWithOverflow(product[0], digit);
        if (product[1] != 0 or sum[1] != 0) overflow = true else value = sum[0];
    }
    if (p == start) return .{ .value = 0, .end = at, .overflow = false };
    if (!negative) {
        if (value == std.math.minInt(i64)) overflow = true else value = -value;
    }
    return .{ .value = value, .end = p, .overflow = overflow };
}

/// from_char_parse_int_len: returns the characters consumed (leading
/// white space included).
fn parseIntLen(dest: ?*i64, input: []const u8, s: *usize, len: usize, node: Node, after: *const Parser, report: Report) Error!usize {
    const init = s.*;
    while (s.* < input.len and isSpace(input[s.*])) s.* += 1;
    const remaining = input.len - s.*;
    const copy = input[s.*..][0..@min(len, remaining)];
    var result: Strtol = undefined;
    if (node.fm() or nextIsSeparator(node, after)) {
        result = strtol(input, init, input.len);
        s.* = result.end;
    } else {
        if (remaining < len) return raise(report, error.InvalidDatetimeFormat).message("source string too short for \"{s}\" formatting field", .{node.key.name})
            .detail("Field requires {d} characters, but only {d} remain.", .{ len, remaining })
            .hint("If your source string is not fixed-width, try using the \"FM\" modifier.", .{}).raise();
        const start = s.*;
        result = strtol(input, start, start + copy.len);
        const used = if (result.end == start) 0 else result.end - start;
        if (used > 0 and used < len) return raise(report, error.InvalidDatetimeFormat).message("invalid value \"{s}\" for \"{s}\"", .{ copy, node.key.name })
            .detail("Field requires {d} characters, but only {d} could be parsed.", .{ len, used })
            .hint("If your source string is not fixed-width, try using the \"FM\" modifier.", .{}).raise();
        s.* += used;
    }
    if (s.* == init) return raise(report, error.InvalidDatetimeFormat).message("invalid value \"{s}\" for \"{s}\"", .{ copy, node.key.name })
        .detail("Value must be an integer.", .{}).raise();
    if (result.overflow or result.value < -2147483648 or result.value > 2147483647) return raise(report, error.DatetimeFieldOverflow).message("value for \"{s}\" in source string is out of range", .{node.key.name})
        .detail("Value must be in the range {d} to {d}.", .{ @as(i64, -2147483648), @as(i64, 2147483647) }).raise();
    if (dest) |target| try setInt(target, result.value, node, report);
    return s.* - init;
}

/// seq_search_ascii: the index of the first word that prefixes `text`
/// case-insensitively, and its length.
fn seqSearch(text: []const u8, words: []const []const u8) ?struct { index: usize, len: usize } {
    if (text.len == 0) return null;
    for (words, 0..) |word, index| {
        if (text.len < word.len) continue;
        var same = true;
        for (text[0..word.len], word) |a, b| if (lowerByte(a) != lowerByte(b)) {
            same = false;
            break;
        };
        if (same) return .{ .index = index, .len = word.len };
    }
    return null;
}

/// from_char_seq_search.
fn seqField(input: []const u8, s: *usize, words: []const []const u8, node: Node, report: Report) Error!i64 {
    const rest = input[s.*..];
    if (seqSearch(rest, words)) |found| {
        s.* += found.len;
        return @intCast(found.index);
    }
    var end: usize = 0;
    while (end < rest.len and !isSpace(rest[end])) end += 1;
    return raise(report, error.InvalidDatetimeFormat).message("invalid value \"{s}\" for \"{s}\"", .{ rest[0..end], node.key.name })
        .detail("The given value did not match any of the allowed values for this field.", .{}).raise();
}

fn skipThth(input: []const u8, s: *usize, node: Node) void {
    if (!node.thth()) return;
    if (s.* < input.len) s.* += mblen(input, s.*);
    if (s.* < input.len) s.* += mblen(input, s.*);
}

const ampm_strings = [_][]const u8{ "am", "pm", "AM", "PM" };
const ampm_strings_long = [_][]const u8{ "a.m.", "p.m.", "A.M.", "P.M." };
const adbc_strings = [_][]const u8{ "ad", "bc", "AD", "BC" };
const adbc_strings_long = [_][]const u8{ "a.d.", "b.c.", "A.D.", "B.C." };

/// DCH_from_char (non-standard mode).
fn fromChar(input: []const u8, template: []const u8, out: *FromChar, ctx: *const decode.Context, report: Report, control: Control) Error!void {
    var parser: Parser = .{ .text = template, .datetime = true };
    var s: usize = 0;
    var fx = false;
    var extra_skip: i64 = 0;
    var first = true;
    while (true) {
        try tick(control);
        const n = parser.next();
        if (n.kind == .end or s >= input.len) break;
        const is_first = first;
        first = false;
        if (!fx and (n.kind != .action or n.dch() != .FX) and (n.kind == .action or is_first)) {
            while (s < input.len and isSpace(input[s])) {
                s += 1;
                extra_skip += 1;
            }
        }
        if (n.kind == .space or n.kind == .separator) {
            if (!fx) {
                extra_skip -= 1;
                if (s < input.len and (isSpace(input[s]) or separatorChar(input[s]))) {
                    s += 1;
                    extra_skip += 1;
                }
            } else if (s < input.len) s += mblen(input, s);
            continue;
        } else if (n.kind != .action) {
            if (!fx) {
                if (extra_skip > 0) extra_skip -= 1 else if (s < input.len) s += mblen(input, s);
            } else if (s < input.len) s += mblen(input, s);
            continue;
        }
        try setMode(out, n.key.mode, report);
        switch (n.dch()) {
            .FX => fx = true,
            .A_M, .P_M, .a_m, .p_m => {
                const value = try seqField(input, &s, &ampm_strings_long, n, report);
                try setInt(&out.pm, @rem(value, 2), n, report);
                out.twelve = true;
            },
            .AM, .PM, .am, .pm => {
                const value = try seqField(input, &s, &ampm_strings, n, report);
                try setInt(&out.pm, @rem(value, 2), n, report);
                out.twelve = true;
            },
            .HH, .HH12 => {
                _ = try parseIntLen(&out.hh, input, &s, 2, n, &parser, report);
                out.twelve = true;
                skipThth(input, &s, n);
            },
            .HH24 => {
                _ = try parseIntLen(&out.hh, input, &s, 2, n, &parser, report);
                skipThth(input, &s, n);
            },
            .MI => {
                _ = try parseIntLen(&out.mi, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .SS => {
                _ = try parseIntLen(&out.ss, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .MS => {
                const len = try parseIntLen(&out.ms, input, &s, 3, n, &parser, report);
                out.ms *= if (len == 1) 100 else if (len == 2) 10 else 1;
                skipThth(input, &s, n);
            },
            .FF1, .FF2, .FF3, .FF4, .FF5, .FF6, .US => {
                if (n.dch() != .US) out.ff = @as(i64, @intFromEnum(n.dch())) - @intFromEnum(Dch.FF1) + 1;
                const len = try parseIntLen(&out.us, input, &s, if (n.dch() == .US) 6 else @intCast(out.ff), n, &parser, report);
                out.us *= switch (len) {
                    1 => 100000,
                    2 => 10000,
                    3 => 1000,
                    4 => 100,
                    5 => 10,
                    else => 1,
                };
                skipThth(input, &s, n);
            },
            .SSSS => {
                _ = try parseIntLen(&out.ssss, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .tz, .TZ, .OF => {
                if (n.dch() != .OF) {
                    const found = decode.timezoneAbbrevPrefix(input[s..], ctx);
                    if (found.len > 0) {
                        out.has_tz = true;
                        out.dynamic = found.dynamic;
                        out.gmtoffset = found.offset;
                        if (found.dynamic) {
                            out.zone = found.zone;
                            @memcpy(out.abbrev[0..found.len], input[s..][0..found.len]);
                            out.abbrev_len = found.len;
                        }
                        out.tzsign = 0;
                        s += found.len;
                        if (!fx) try skipAfter(input, &s, &extra_skip);
                        continue;
                    } else if (isAlpha(input[s])) {
                        return raise(report, error.InvalidDatetimeFormat).message("invalid value \"{s}\" for \"{s}\"", .{ input[s..], n.key.name })
                            .detail("Time zone abbreviation is not recognized.", .{}).raise();
                    }
                }
                try tzSign(input, &s, out, extra_skip);
                _ = try parseIntLen(&out.tzh, input, &s, 2, n, &parser, report);
                if (s < input.len and input[s] == ':') {
                    s += 1;
                    _ = try parseIntLen(&out.tzm, input, &s, 2, n, &parser, report);
                }
            },
            .TZH => {
                try tzSign(input, &s, out, extra_skip);
                _ = try parseIntLen(&out.tzh, input, &s, 2, n, &parser, report);
            },
            .TZM => {
                if (out.tzsign == 0) out.tzsign = 1;
                _ = try parseIntLen(&out.tzm, input, &s, 2, n, &parser, report);
            },
            .A_D, .B_C, .a_d, .b_c => try setInt(&out.bc, @rem(try seqField(input, &s, &adbc_strings_long, n, report), 2), n, report),
            .AD, .BC, .ad, .bc => try setInt(&out.bc, @rem(try seqField(input, &s, &adbc_strings, n, report), 2), n, report),
            .MONTH, .Month, .month => try setInt(&out.mm, try seqField(input, &s, &months_full, n, report) + 1, n, report),
            .MON, .Mon, .mon => try setInt(&out.mm, try seqField(input, &s, &months_short, n, report) + 1, n, report),
            .MM => {
                _ = try parseIntLen(&out.mm, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .DAY, .Day, .day => {
                try setInt(&out.d, try seqField(input, &s, &days_full, n, report), n, report);
                out.d += 1;
            },
            .DY, .Dy, .dy => {
                try setInt(&out.d, try seqField(input, &s, &days_short, n, report), n, report);
                out.d += 1;
            },
            .DDD => {
                _ = try parseIntLen(&out.ddd, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .IDDD => {
                _ = try parseIntLen(&out.ddd, input, &s, 3, n, &parser, report);
                skipThth(input, &s, n);
            },
            .DD => {
                _ = try parseIntLen(&out.dd, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .D => {
                _ = try parseIntLen(&out.d, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .ID => {
                _ = try parseIntLen(&out.d, input, &s, 1, n, &parser, report);
                out.d += 1;
                if (out.d > 7) out.d = 1;
                skipThth(input, &s, n);
            },
            .WW, .IW => {
                _ = try parseIntLen(&out.ww, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .Q => {
                _ = try parseIntLen(null, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .CC => {
                _ = try parseIntLen(&out.cc, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .Y_YYY => {
                // sscanf("%d,%03d%n").
                const millennia = strtol(input, s, input.len);
                var matched = millennia.end != s;
                var years: Strtol = .{ .value = 0, .end = s, .overflow = false };
                if (matched and millennia.end < input.len and input[millennia.end] == ',') {
                    var p = millennia.end + 1;
                    while (p < input.len and isSpace(input[p])) p += 1;
                    years = strtol(input, p, @min(input.len, p + 3));
                    if (years.end == p) matched = false;
                } else matched = false;
                if (!matched) return raise(report, error.InvalidDatetimeFormat).message("invalid value \"{s}\" for \"{s}\"", .{ input[s..], "Y,YYY" }).raise();
                const thousands: i64 = @as(i32, @truncate(millennia.value));
                const product = thousands * 1000;
                const total = product + @as(i32, @truncate(years.value));
                if (product < -2147483648 or product > 2147483647 or total < -2147483648 or total > 2147483647)
                    return raise(report, error.DatetimeFieldOverflow).message("value for \"{s}\" in source string is out of range", .{"Y,YYY"}).raise();
                try setInt(&out.year, total, n, report);
                out.yysz = 4;
                s = years.end;
                skipThth(input, &s, n);
            },
            .YYYY, .IYYY => {
                _ = try parseIntLen(&out.year, input, &s, n.key.name.len, n, &parser, report);
                out.yysz = 4;
                skipThth(input, &s, n);
            },
            .YYY, .IYY, .YY, .IY, .Y, .I => {
                const len = try parseIntLen(&out.year, input, &s, n.key.name.len, n, &parser, report);
                if (len < 4) out.year = adjustPartialYear(out.year);
                out.yysz = switch (n.dch()) {
                    .YYY, .IYY => 3,
                    .YY, .IY => 2,
                    else => 1,
                };
                skipThth(input, &s, n);
            },
            .RM, .rm => try setInt(&out.mm, 12 - try seqField(input, &s, &rm_months_lower, n, report), n, report),
            .W => {
                _ = try parseIntLen(&out.w, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
            .J => {
                _ = try parseIntLen(&out.j, input, &s, n.key.name.len, n, &parser, report);
                skipThth(input, &s, n);
            },
        }
        if (!fx) try skipAfter(input, &s, &extra_skip);
    }
}

/// "Ignore all spaces after fields".
fn skipAfter(input: []const u8, s: *usize, extra_skip: *i64) Error!void {
    extra_skip.* = 0;
    while (s.* < input.len and isSpace(input[s.*])) {
        s.* += 1;
        extra_skip.* += 1;
    }
}

/// The TZH / OF sign: an explicit +, - or space, else a skipped '-'.
fn tzSign(input: []const u8, s: *usize, out: *FromChar, extra_skip: i64) Error!void {
    if (s.* < input.len and (input[s.*] == '+' or input[s.*] == '-' or input[s.*] == ' ')) {
        out.tzsign = if (input[s.*] == '-') -1 else 1;
        s.* += 1;
    } else {
        out.tzsign = if (extra_skip > 0 and s.* > 0 and input[s.* - 1] == '-') -1 else 1;
    }
}

/// adjust_partial_year_to_2020.
fn adjustPartialYear(year: i64) i64 {
    if (year < 70) return year + 2000;
    if (year < 100) return year + 1900;
    if (year < 520) return year + 2000;
    if (year < 1000) return year + 1000;
    return year;
}

fn fitsInt(value: i64) bool {
    return value >= -2147483648 and value <= 2147483647;
}

fn fieldOverflow(input: []const u8, report: Report) Error {
    return raise(report, error.DatetimeFieldOverflow).message("date/time field value out of range: \"{s}\"", .{input}).raise();
}

/// do_to_timestamp's result: local fields, fraction, the zone (seconds
/// WEST, when the template had one) and the FFn precision (0: none).
pub const Parsed = struct {
    tm: decode.Tm,
    fsec: i64 = 0,
    has_tz: bool = false,
    gmtoffset: i64 = 0,
    fprec: i64 = 0,
};

/// do_to_timestamp.
pub fn parse(input: []const u8, template: []const u8, ctx: *const decode.Context, report: Report, control: Control) Error!Parsed {
    var fc: FromChar = .{};
    var tm: decode.Tm = .{ .mon = 1, .mday = 1, .isdst = 0 };
    var fsec: i64 = 0;
    var result: Parsed = .{ .tm = tm };
    const year_bit: u8 = 1;
    const month_bit: u8 = 2;
    const day_bit: u8 = 4;
    var fmask: u8 = 0;
    if (template.len != 0) try fromChar(input, template, &fc, ctx, report, control);
    if (fc.ssss != 0) {
        var x = fc.ssss;
        tm.hour = @divTrunc(x, 3600);
        x = @rem(x, 3600);
        tm.min = @divTrunc(x, 60);
        x = @rem(x, 60);
        tm.sec = x;
    }
    if (fc.ss != 0) tm.sec = fc.ss;
    if (fc.mi != 0) tm.min = fc.mi;
    if (fc.hh != 0) tm.hour = fc.hh;
    if (fc.twelve) {
        if (tm.hour < 1 or tm.hour > 12) return raise(report, error.InvalidDatetimeFormat).message("hour \"{d}\" is invalid for the 12-hour clock", .{tm.hour})
            .hint("Use the 24-hour clock, or give an hour between 1 and 12.", .{}).raise();
        if (fc.pm != 0 and tm.hour < 12) tm.hour += 12 else if (fc.pm == 0 and tm.hour == 12) tm.hour = 0;
    }
    if (fc.year != 0) {
        if (fc.cc != 0 and fc.yysz <= 2) {
            if (fc.bc != 0) fc.cc = -fc.cc;
            tm.year = @rem(fc.year, 100);
            if (tm.year != 0) {
                if (fc.cc >= 0) {
                    const tmp = (fc.cc - 1) * 100;
                    if (!fitsInt(tmp) or !fitsInt(tm.year + tmp)) return fieldOverflow(input, report);
                    tm.year += tmp;
                } else {
                    const tmp = (fc.cc + 1) * 100;
                    if (!fitsInt(tmp) or !fitsInt(tmp - tm.year) or !fitsInt(tmp - tm.year + 1)) return fieldOverflow(input, report);
                    tm.year = tmp - tm.year + 1;
                }
            } else {
                tm.year = fc.cc * 100 + @as(i64, if (fc.cc >= 0) 0 else 1);
            }
        } else {
            tm.year = fc.year;
            if (fc.bc != 0) tm.year = -tm.year;
            if (tm.year < 0) tm.year += 1;
        }
        fmask |= year_bit;
    } else if (fc.cc != 0) {
        if (fc.bc != 0) fc.cc = -fc.cc;
        const base = if (fc.cc >= 0) (fc.cc - 1) * 100 else fc.cc * 100;
        if (!fitsInt(base) or !fitsInt(base + 1)) return fieldOverflow(input, report);
        tm.year = base + 1;
        fmask |= year_bit;
    }
    if (fc.j != 0) {
        const ymd = j2date(fc.j);
        tm.year = ymd.year;
        tm.mon = ymd.mon;
        tm.mday = ymd.mday;
        fmask |= year_bit | month_bit | day_bit;
    }
    if (fc.ww != 0) {
        if (fc.mode == .isoweek) {
            var jday = isoweek2j(tm.year, fc.ww);
            if (fc.d != 0) {
                if (fc.d > 1) jday += fc.d - 2 else jday += 6;
            }
            const ymd = j2date(jday);
            tm.year = ymd.year;
            tm.mon = ymd.mon;
            tm.mday = ymd.mday;
            fmask |= year_bit | month_bit | day_bit;
        } else {
            const value = (fc.ww - 1) * 7 + 1;
            if (!fitsInt(fc.ww - 1) or !fitsInt((fc.ww - 1) * 7) or !fitsInt(value)) return fieldOverflow(input, report);
            fc.ddd = value;
        }
    }
    if (fc.w != 0) {
        const value = (fc.w - 1) * 7 + 1;
        if (!fitsInt(fc.w - 1) or !fitsInt((fc.w - 1) * 7) or !fitsInt(value)) return fieldOverflow(input, report);
        fc.dd = value;
    }
    if (fc.dd != 0) {
        tm.mday = fc.dd;
        fmask |= day_bit;
    }
    if (fc.mm != 0) {
        tm.mon = fc.mm;
        fmask |= month_bit;
    }
    if (fc.ddd != 0 and (tm.mon <= 1 or tm.mday <= 1)) {
        if (tm.year == 0 and fc.bc == 0) return raise(report, error.InvalidDatetimeFormat).message("cannot calculate day of year without year information", .{}).raise();
        if (fc.mode == .isoweek) {
            const j0 = isoweek2j(tm.year, 1) - 1;
            const ymd = j2date(j0 + fc.ddd);
            tm.year = ymd.year;
            tm.mon = ymd.mon;
            tm.mday = ymd.mday;
            fmask |= year_bit | month_bit | day_bit;
        } else {
            const sums = [2][13]i64{
                .{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365 },
                .{ 0, 31, 60, 91, 121, 152, 182, 213, 244, 274, 305, 335, 366 },
            };
            const y = &sums[@intFromBool(isLeap(tm.year))];
            var i: usize = 1;
            while (i <= 12) : (i += 1) if (fc.ddd <= y[i]) break;
            if (tm.mon <= 1) tm.mon = @intCast(i);
            if (tm.mday <= 1) tm.mday = fc.ddd - y[@min(i, 13) - 1];
            fmask |= month_bit | day_bit;
        }
    }
    if (fc.ms != 0) {
        const product = fc.ms * 1000;
        if (!fitsInt(product) or !fitsInt(fsec + product)) return fieldOverflow(input, report);
        fsec += product;
    }
    if (fc.us != 0) fsec += fc.us;
    result.fprec = fc.ff;
    // ValidateDate (isjulian).
    if (fmask & month_bit != 0 and (tm.mon < 1 or tm.mon > 12)) return fieldOverflow(input, report);
    if (fmask & day_bit != 0 and (tm.mday < 1 or tm.mday > 31)) return fieldOverflow(input, report);
    if (fmask == year_bit | month_bit | day_bit and tm.mday > temporal.monthLength(tm.year, tm.mon)) return fieldOverflow(input, report);
    if (tm.hour < 0 or tm.hour >= 24 or tm.min < 0 or tm.min >= 60 or tm.sec < 0 or tm.sec >= 60 or fsec < 0 or fsec >= temporal.usecs_per_second)
        return fieldOverflow(input, report);
    if (fc.tzsign != 0) {
        if (fc.tzh < 0 or fc.tzh > 15 or fc.tzm < 0 or fc.tzm >= 60)
            return raise(report, error.InvalidTimeZoneDisplacement).message("time zone displacement out of range: \"{s}\"", .{input}).raise();
        result.has_tz = true;
        result.gmtoffset = (fc.tzh * 60 + fc.tzm) * 60;
        if (fc.tzsign > 0) result.gmtoffset = -result.gmtoffset;
    } else if (fc.has_tz) {
        result.has_tz = true;
        if (!fc.dynamic) {
            result.gmtoffset = -fc.gmtoffset;
        } else {
            result.gmtoffset = decode.timeZoneAbbrevOffset(&tm, fc.abbrev[0..fc.abbrev_len], &fc.zone);
        }
    }
    tm.fsec = fsec;
    result.tm = tm;
    result.fsec = fsec;
    return result;
}

/// tm2timestamp: UTC microseconds of `tm` at `west` seconds west of UTC.
fn tm2timestamp(tm: *const decode.Tm, fsec: i64, west: i64) ?i64 {
    if (!decode.validJulian(tm.year, tm.mon)) return null;
    const date = date2j(tm.year, tm.mon, tm.mday) - postgres_epoch_jdate;
    const time = ((tm.hour * 60 + tm.min) * 60 + tm.sec) * temporal.usecs_per_second + fsec;
    const product = @mulWithOverflow(date, temporal.usecs_per_day);
    if (product[1] != 0) return null;
    const local = @addWithOverflow(product[0], time);
    if (local[1] != 0) return null;
    const utc = @addWithOverflow(local[0], west * temporal.usecs_per_second);
    if (utc[1] != 0 or !temporal.validTimestamp(utc[0])) return null;
    return utc[0];
}

/// to_timestamp(text, text): UTC microseconds.
pub fn toTimestamp(input: []const u8, template: []const u8, ctx: *const decode.Context, report: Report, control: Control) Error!i64 {
    var parsed = try parse(input, template, ctx, report, control);
    const west: i64 = if (parsed.has_tz) parsed.gmtoffset else decode.timeZoneOffset(&parsed.tm, ctx.zone);
    var result = tm2timestamp(&parsed.tm, parsed.fsec, west) orelse
        return raise(report, error.DatetimeFieldOverflow).message("timestamp out of range", .{}).raise();
    if (parsed.fprec != 0) result = temporal.roundTimestamp(result, @intCast(parsed.fprec));
    return result;
}

/// to_date(text, text): days since 2000-01-01.
pub fn toDate(input: []const u8, template: []const u8, ctx: *const decode.Context, report: Report, control: Control) Error!i32 {
    const parsed = try parse(input, template, ctx, report, control);
    const tm = parsed.tm;
    if (!decode.validJulian(tm.year, tm.mon)) return raise(report, error.DatetimeFieldOverflow).message("date out of range: \"{s}\"", .{input}).raise();
    const days = date2j(tm.year, tm.mon, tm.mday) - postgres_epoch_jdate;
    if (!temporal.validDate(days)) return raise(report, error.DatetimeFieldOverflow).message("date out of range: \"{s}\"", .{input}).raise();
    return @intCast(days);
}

// ---- number templates (NUM) -------------------------------------------------

const F_DECIMAL: u32 = 1 << 1;
const F_LDECIMAL: u32 = 1 << 2;
const F_ZERO: u32 = 1 << 3;
const F_BLANK: u32 = 1 << 4;
const F_FILLMODE: u32 = 1 << 5;
const F_LSIGN: u32 = 1 << 6;
const F_BRACKET: u32 = 1 << 7;
const F_MINUS: u32 = 1 << 8;
const F_PLUS: u32 = 1 << 9;
const F_ROMAN: u32 = 1 << 10;
const F_MULTI: u32 = 1 << 11;
const F_PLUS_POST: u32 = 1 << 12;
const F_MINUS_POST: u32 = 1 << 13;
const F_EEEE: u32 = 1 << 14;

const LsignKind = enum { none, pre, post };

/// NUMDesc.
pub const NumDesc = struct {
    pre: i64 = 0,
    post: i64 = 0,
    lsign: LsignKind = .none,
    flag: u32 = 0,
    pre_lsign_num: i64 = 0,
    multi: i64 = 0,
    zero_start: i64 = 0,
    zero_end: i64 = 0,

    fn has(self: *const NumDesc, bit: u32) bool {
        return self.flag & bit != 0;
    }
};

fn syntax(report: Report, comptime text: []const u8) Error {
    return raise(report, error.Syntax).message(text, .{}).raise();
}

/// NUMDesc_prepare for one node.
fn prepareNode(num: *NumDesc, n: Node, report: Report) Error!void {
    if (n.kind != .action) return;
    if (num.has(F_EEEE) and n.num() != .E) return syntax(report, "\"EEEE\" must be the last pattern used");
    switch (n.num()) {
        .NINE => {
            if (num.has(F_BRACKET)) return syntax(report, "\"9\" must be ahead of \"PR\"");
            if (num.has(F_MULTI)) {
                num.multi += 1;
            } else if (num.has(F_DECIMAL)) num.post += 1 else num.pre += 1;
        },
        .ZERO => {
            if (num.has(F_BRACKET)) return syntax(report, "\"0\" must be ahead of \"PR\"");
            if (!num.has(F_ZERO) and !num.has(F_DECIMAL)) {
                num.flag |= F_ZERO;
                num.zero_start = num.pre + 1;
            }
            if (!num.has(F_DECIMAL)) num.pre += 1 else num.post += 1;
            num.zero_end = num.pre + num.post;
        },
        .B => if (num.pre == 0 and num.post == 0 and !num.has(F_ZERO)) {
            num.flag |= F_BLANK;
        },
        .D, .DEC => {
            if (n.num() == .D) num.flag |= F_LDECIMAL;
            if (num.has(F_DECIMAL)) return syntax(report, "multiple decimal points");
            if (num.has(F_MULTI)) return syntax(report, "cannot use \"V\" and decimal point together");
            num.flag |= F_DECIMAL;
        },
        .FM => num.flag |= F_FILLMODE,
        .S => {
            if (num.has(F_LSIGN)) return syntax(report, "cannot use \"S\" twice");
            if (num.has(F_PLUS) or num.has(F_MINUS) or num.has(F_BRACKET)) return syntax(report, "cannot use \"S\" and \"PL\"/\"MI\"/\"SG\"/\"PR\" together");
            if (!num.has(F_DECIMAL)) {
                num.lsign = .pre;
                num.pre_lsign_num = num.pre;
                num.flag |= F_LSIGN;
            } else if (num.lsign == .none) {
                num.lsign = .post;
                num.flag |= F_LSIGN;
            }
        },
        .MI => {
            if (num.has(F_LSIGN)) return syntax(report, "cannot use \"S\" and \"MI\" together");
            num.flag |= F_MINUS;
            if (num.has(F_DECIMAL)) num.flag |= F_MINUS_POST;
        },
        .PL => {
            if (num.has(F_LSIGN)) return syntax(report, "cannot use \"S\" and \"PL\" together");
            num.flag |= F_PLUS;
            if (num.has(F_DECIMAL)) num.flag |= F_PLUS_POST;
        },
        .SG => {
            if (num.has(F_LSIGN)) return syntax(report, "cannot use \"S\" and \"SG\" together");
            num.flag |= F_MINUS | F_PLUS;
        },
        .PR => {
            if (num.has(F_LSIGN) or num.has(F_PLUS) or num.has(F_MINUS)) return syntax(report, "cannot use \"PR\" and \"S\"/\"PL\"/\"MI\"/\"SG\" together");
            num.flag |= F_BRACKET;
        },
        .RN, .rn => {
            if (num.has(F_ROMAN)) return syntax(report, "cannot use \"RN\" twice");
            num.flag |= F_ROMAN;
        },
        .V => {
            if (num.has(F_DECIMAL)) return syntax(report, "cannot use \"V\" and decimal point together");
            num.flag |= F_MULTI;
        },
        .E => {
            if (num.has(F_EEEE)) return syntax(report, "cannot use \"EEEE\" twice");
            if (num.has(F_BLANK) or num.has(F_FILLMODE) or num.has(F_LSIGN) or num.has(F_BRACKET) or num.has(F_MINUS) or num.has(F_PLUS) or num.has(F_ROMAN) or num.has(F_MULTI))
                return raise(report, error.Syntax).message("\"EEEE\" is incompatible with other formats", .{})
                    .detail("\"EEEE\" may only be used together with digit and decimal point patterns.", .{}).raise();
            num.flag |= F_EEEE;
        },
        else => {},
    }
    if (num.has(F_ROMAN) and (num.flag & ~(F_ROMAN | F_FILLMODE)) != 0)
        return raise(report, error.Syntax).message("\"RN\" is incompatible with other formats", .{})
            .detail("\"RN\" may only be used together with \"FM\".", .{}).raise();
}

/// NUM_cache: the template's NUMDesc.
pub fn describe(template: []const u8, report: Report, control: Control) Error!NumDesc {
    var num: NumDesc = .{};
    var parser: Parser = .{ .text = template, .datetime = false };
    while (true) {
        try tick(control);
        const n = parser.next();
        if (n.kind == .end) break;
        try prepareNode(&num, n, report);
    }
    return num;
}

/// NUMProc.
const NumProc = struct {
    num: *NumDesc,
    sign: u8 = 0,
    sign_wrote: bool = false,
    num_count: i64 = 0,
    num_in: bool = false,
    num_curr: i64 = 0,
    out_pre_spaces: i64 = 0,
    read_dec: bool = false,
    read_post: i64 = 0,
    read_pre: i64 = 0,
    /// to_char: the number text; to_number: the digits read (sign first).
    number: []u8,
    number_len: usize = 0,
    number_p: usize = 0,
    last_relevant: ?usize = null,

    fn at(self: *const NumProc, index: usize) u8 {
        return if (index < self.number_len) self.number[index] else 0;
    }

    /// IS_PREDEC_SPACE.
    fn predecSpace(self: *const NumProc) bool {
        return !self.num.has(F_ZERO) and self.number_p == 0 and self.at(0) == '0' and self.num.post != 0;
    }

    fn lastRelevantIsDot(self: *const NumProc) bool {
        return if (self.last_relevant) |index| self.at(index) == '.' else false;
    }
};

/// NUM_numpart_to_char.
fn partToChar(np: *NumProc, id: Num, out: *Out) Error!void {
    const num = np.num;
    if (num.has(F_ROMAN)) return;
    np.num_in = false;
    if (!np.sign_wrote and (np.num_curr >= np.out_pre_spaces or (num.has(F_ZERO) and num.zero_start == np.num_curr)) and
        (!np.predecSpace() or np.lastRelevantIsDot()))
    {
        if (num.has(F_LSIGN)) {
            if (num.lsign == .pre) {
                try out.text(if (np.sign == '-') "-" else "+");
                np.sign_wrote = true;
            }
        } else if (num.has(F_BRACKET)) {
            try out.byte(if (np.sign == '+') ' ' else '<');
            np.sign_wrote = true;
        } else if (np.sign == '+') {
            if (!num.has(F_FILLMODE)) try out.byte(' ');
            np.sign_wrote = true;
        } else if (np.sign == '-') {
            try out.byte('-');
            np.sign_wrote = true;
        }
    }
    if (id == .NINE or id == .ZERO or id == .D or id == .DEC) {
        if (np.num_curr < np.out_pre_spaces and (num.zero_start > np.num_curr or !num.has(F_ZERO))) {
            if (!num.has(F_FILLMODE)) try out.byte(' ');
        } else if (num.has(F_ZERO) and np.num_curr < np.out_pre_spaces and num.zero_start <= np.num_curr) {
            try out.byte('0');
            np.num_in = true;
        } else {
            if (np.at(np.number_p) == '.') {
                if (np.last_relevant == null or !np.lastRelevantIsDot()) {
                    try out.byte('.');
                } else if (num.has(F_FILLMODE) and np.lastRelevantIsDot()) try out.byte('.');
            } else {
                if (np.last_relevant != null and np.number_p > np.last_relevant.? and id != .ZERO) {
                    // past the last relevant digit
                } else if (np.predecSpace()) {
                    if (!num.has(F_FILLMODE)) {
                        try out.byte(' ');
                    } else if (np.lastRelevantIsDot()) try out.byte('0');
                } else {
                    try out.byte(np.at(np.number_p));
                    np.num_in = true;
                }
            }
            if (np.at(np.number_p) != 0) np.number_p += 1;
        }
        var end: i64 = np.num_count + @as(i64, if (np.out_pre_spaces != 0) 1 else 0) + @as(i64, if (num.has(F_DECIMAL)) 1 else 0);
        if (np.last_relevant != null and np.last_relevant.? == np.number_p) end = np.num_curr;
        if (np.num_curr + 1 == end) {
            if (np.sign_wrote and num.has(F_BRACKET)) {
                try out.byte(if (np.sign == '+') ' ' else '>');
            } else if (num.has(F_LSIGN) and num.lsign == .post) {
                try out.text(if (np.sign == '-') "-" else "+");
            }
        }
    }
    np.num_curr += 1;
}

/// get_last_relevant_decnum.
fn lastRelevantDigit(number: []const u8) ?usize {
    const dot = std.mem.indexOfScalar(u8, number, '.') orelse return null;
    var result = dot;
    var p = dot + 1;
    while (p < number.len) : (p += 1) if (number[p] != '0') {
        result = p;
    };
    return result;
}

/// NUM_processor in to_char mode: `number` is the formatted value (no
/// sign), `sign` '+' or '-'. The output stops at a NUL byte, as
/// PostgreSQL's C string does.
fn numToChar(template: []const u8, num_in: *NumDesc, number: []const u8, out_pre_spaces: i64, sign: u8, buffer: []u8, report: Report, control: Control) Error!usize {
    var number_buf: [num_text_bytes]u8 = undefined;
    if (number.len > number_buf.len) return error.TextCapacity;
    @memcpy(number_buf[0..number.len], number);
    var np: NumProc = .{ .num = num_in, .number = &number_buf, .number_len = number.len };
    const num = num_in;
    var out: Out = .{ .buf = buffer };
    if (num.zero_start != 0) num.zero_start -= 1;
    if (num.has(F_EEEE)) {
        try out.text(number);
        return out.len;
    }
    np.sign = sign;
    if (num.has(F_PLUS) or num.has(F_MINUS)) {
        np.sign_wrote = !(num.has(F_PLUS) and !num.has(F_MINUS));
    } else {
        if (np.sign != '-' and num.has(F_FILLMODE)) num.flag &= ~F_BRACKET;
        np.sign_wrote = np.sign == '+' and num.has(F_FILLMODE) and !num.has(F_LSIGN);
        if (num.lsign == .pre and num.pre == num.pre_lsign_num) num.lsign = .post;
    }
    np.num_count = num.post + num.pre - 1;
    np.out_pre_spaces = out_pre_spaces;
    if (num.has(F_FILLMODE) and num.has(F_DECIMAL)) {
        np.last_relevant = lastRelevantDigit(number);
        if (np.last_relevant != null and num.zero_end > np.out_pre_spaces) {
            var last_zero: i64 = @as(i64, @intCast(number.len)) - 1;
            last_zero = @min(last_zero, num.zero_end - np.out_pre_spaces);
            if (last_zero >= 0 and @as(i64, @intCast(np.last_relevant.?)) < last_zero) np.last_relevant = @intCast(last_zero);
        }
    }
    if (!np.sign_wrote and np.out_pre_spaces == 0) np.num_count += 1;
    var parser: Parser = .{ .text = template, .datetime = false };
    while (true) {
        try tick(control);
        const n = parser.next();
        if (n.kind == .end) break;
        if (n.kind != .action) {
            try out.text(n.char);
            continue;
        }
        switch (n.num()) {
            .NINE, .ZERO, .DEC, .D => try partToChar(&np, n.num(), &out),
            .COMMA, .G => {
                if (!np.num_in) {
                    if (num.has(F_FILLMODE)) continue;
                    try out.byte(' ');
                } else try out.byte(',');
            },
            .L => try out.byte(' '),
            .RN, .rn => {
                const roman = np.number[np.number_p..np.number_len];
                var lowered: [16]u8 = undefined;
                const shown = if (n.num() == .rn) blk: {
                    const len = @min(roman.len, lowered.len);
                    for (roman[0..len], 0..) |c, i| lowered[i] = lowerByte(c);
                    break :blk lowered[0..len];
                } else roman;
                if (num.has(F_FILLMODE)) {
                    try out.text(shown);
                } else {
                    if (shown.len < 15) try out.repeat(' ', 15 - shown.len);
                    try out.text(shown);
                }
            },
            .th, .TH => {
                if (num.has(F_ROMAN) or np.at(0) == '#' or np.sign == '-' or num.has(F_DECIMAL)) continue;
                try out.text(try ordinal(np.number[0..np.number_len], n.num() == .TH, report));
            },
            .MI => {
                if (np.sign == '-') {
                    try out.byte('-');
                } else if (num.has(F_FILLMODE)) continue else try out.byte(' ');
            },
            .PL => {
                if (np.sign == '+') {
                    try out.byte('+');
                } else if (num.has(F_FILLMODE)) continue else try out.byte(' ');
            },
            .SG => try out.byte(np.sign),
            else => {},
        }
    }
    const end = std.mem.indexOfScalar(u8, buffer[0..out.len], 0) orelse out.len;
    return end;
}

const num_text_bytes = 2048;

/// fill_str: `count` '#' with '.' at `pre` (an overflowed template).
fn hashes(pre: i64, post: i64, buf: []u8) Error![]const u8 {
    const len: usize = @intCast(pre + post + 1);
    if (len > buf.len) return error.TextCapacity;
    @memset(buf[0..len], '#');
    buf[@intCast(pre)] = '.';
    return buf[0..len];
}

/// int_to_roman.
fn intToRoman(number: i64, buf: *[16]u8) []const u8 {
    if (number > 3999 or number < 1) {
        @memset(buf[0..15], '#');
        return buf[0..15];
    }
    const rm1 = [_][]const u8{ "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX" };
    const rm10 = [_][]const u8{ "X", "XX", "XXX", "XL", "L", "LX", "LXX", "LXXX", "XC" };
    const rm100 = [_][]const u8{ "C", "CC", "CCC", "CD", "D", "DC", "DCC", "DCCC", "CM" };
    var digits: [4]u8 = undefined;
    var count: usize = 0;
    var value: u64 = @intCast(number);
    var reversed: [4]u8 = undefined;
    while (value != 0) : (value /= 10) {
        reversed[count] = @intCast(value % 10);
        count += 1;
    }
    for (0..count) |i| digits[i] = reversed[count - 1 - i];
    var len: usize = 0;
    for (digits[0..count], 0..) |digit, i| {
        if (digit == 0) continue;
        const column = count - i;
        const part: []const u8 = switch (column) {
            4 => "MMMM"[0..digit],
            3 => rm100[digit - 1],
            2 => rm10[digit - 1],
            else => rm1[digit - 1],
        };
        @memcpy(buf[len..][0..part.len], part);
        len += part.len;
    }
    return buf[0..len];
}

/// Pads the integer text with a '.' and `post` zeros when the template
/// has decimals, and finds the out_pre_spaces / overflow of int to_char.
fn integerNumber(orgnum: []const u8, num: *const NumDesc, buf: []u8, pre_spaces: *i64) Error![]const u8 {
    const pre_len: i64 = @intCast(orgnum.len);
    var text: []const u8 = orgnum;
    if (num.post != 0) {
        const len = orgnum.len + 1 + @as(usize, @intCast(num.post));
        if (len > buf.len) return error.TextCapacity;
        @memcpy(buf[0..orgnum.len], orgnum);
        buf[orgnum.len] = '.';
        @memset(buf[orgnum.len + 1 .. len], '0');
        text = buf[0..len];
    }
    if (pre_len < num.pre) {
        pre_spaces.* = num.pre - pre_len;
    } else if (pre_len > num.pre) text = try hashes(num.pre, num.post, buf);
    return text;
}

fn integerOverflow(report: Report, int8: bool) Error {
    if (int8) return raise(report, error.IntegerOverflow).message("bigint out of range", .{}).raise();
    return raise(report, error.IntegerOverflow).message("integer out of range", .{}).raise();
}

/// int4_to_char / int8_to_char.
pub fn intToChar(value_in: i64, int8: bool, template: []const u8, buffer: []u8, report: Report, control: Control) Error!usize {
    if (template.len == 0) return 0;
    var num = try describe(template, report, control);
    var number_buf: [num_text_bytes]u8 = undefined;
    var pre_spaces: i64 = 0;
    var sign: u8 = 0;
    var number: []const u8 = undefined;
    var value = value_in;
    var roman: [16]u8 = undefined;
    if (num.has(F_ROMAN)) {
        const fits = value >= -2147483648 and value <= 2147483647;
        number = intToRoman(if (fits) value else 2147483647, &roman);
    } else if (num.has(F_EEEE)) {
        if (int8) {
            var digits: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable;
            number = try decimalScientific(text, num.post, &number_buf);
        } else {
            number = try floatScientific(@floatFromInt(value), num.post, &number_buf);
        }
    } else {
        if (num.has(F_MULTI)) {
            const multi = std.math.pow(f64, 10, @floatFromInt(num.multi));
            const limit: f64 = if (int8) 9223372036854775807.0 else 2147483647.0;
            if (!(multi >= -limit - 1 and multi < limit + 1)) return integerOverflow(report, int8);
            const factor: i64 = @intFromFloat(@round(multi));
            const product = @mulWithOverflow(value, factor);
            if (product[1] != 0 or (!int8 and !fitsInt(product[0]))) return integerOverflow(report, int8);
            value = product[0];
            num.pre += num.multi;
        }
        var digits: [24]u8 = undefined;
        var text = std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable;
        if (text[0] == '-') {
            sign = '-';
            text = text[1..];
        } else sign = '+';
        number = try integerNumber(text, &num, &number_buf, &pre_spaces);
    }
    return numToChar(template, &num, number, pre_spaces, sign, buffer, report, control);
}

/// numeric_to_char over numeric_out's text of the value (or NaN,
/// Infinity, -Infinity).
pub fn numericToChar(value_text: []const u8, template: []const u8, buffer: []u8, report: Report, control: Control) Error!usize {
    if (template.len == 0) return 0;
    var num = try describe(template, report, control);
    var number_buf: [num_text_bytes]u8 = undefined;
    var pre_spaces: i64 = 0;
    var sign: u8 = 0;
    var number: []const u8 = undefined;
    var roman: [16]u8 = undefined;
    const special = std.mem.eql(u8, value_text, "NaN") or std.mem.eql(u8, value_text, "Infinity") or std.mem.eql(u8, value_text, "-Infinity");
    if (num.has(F_ROMAN)) {
        var rounded_buf: [num_text_bytes]u8 = undefined;
        var as_int: i64 = 2147483647;
        if (!special) {
            const rounded = try roundDecimal(value_text, 0, 0, &rounded_buf);
            const parsed = std.fmt.parseInt(i64, rounded, 10) catch 2147483647;
            if (fitsInt(parsed)) as_int = parsed;
        }
        number = intToRoman(as_int, &roman);
    } else if (num.has(F_EEEE)) {
        if (special) {
            number = try specialScientific(&num, &number_buf);
        } else number = try decimalScientific(value_text, num.post, &number_buf);
    } else {
        var text: []const u8 = value_text;
        var rounded_buf: [num_text_bytes]u8 = undefined;
        if (!special) {
            if (num.has(F_MULTI)) num.pre += num.multi;
            text = try roundDecimal(value_text, if (num.has(F_MULTI)) num.multi else 0, num.post, &rounded_buf);
        }
        if (text[0] == '-') {
            sign = '-';
            text = text[1..];
        } else sign = '+';
        const pre_len: i64 = @intCast(std.mem.indexOfScalar(u8, text, '.') orelse text.len);
        number = text;
        if (pre_len < num.pre) {
            pre_spaces = num.pre - pre_len;
        } else if (pre_len > num.pre) number = try hashes(num.pre, num.post, &number_buf);
    }
    return numToChar(template, &num, number, pre_spaces, sign, buffer, report, control);
}

/// float4_to_char / float8_to_char.
pub fn floatToChar(value: f64, float4: bool, template: []const u8, buffer: []u8, report: Report, control: Control) Error!usize {
    if (template.len == 0) return 0;
    var num = try describe(template, report, control);
    var number_buf: [num_text_bytes]u8 = undefined;
    var pre_spaces: i64 = 0;
    var sign: u8 = 0;
    var number: []const u8 = undefined;
    var roman: [16]u8 = undefined;
    const nan = value != value;
    const inf = !nan and @abs(value) == std.math.inf(f64);
    if (num.has(F_ROMAN)) {
        // rint: half to even.
        const rounded = if (@abs(value - @trunc(value)) == 0.5) 2.0 * @round(value / 2.0) else @round(value);
        const fits = !nan and rounded >= -2147483648.0 and rounded < 2147483648.0;
        number = intToRoman(if (fits) @as(i64, @intFromFloat(rounded)) else 2147483647, &roman);
    } else if (num.has(F_EEEE)) {
        if (nan or inf) {
            number = try specialScientific(&num, &number_buf);
        } else number = try floatScientific(value, num.post, &number_buf);
    } else {
        var val = value;
        if (num.has(F_MULTI)) {
            if (float4) {
                const multi: f32 = @floatCast(std.math.pow(f64, 10, @floatFromInt(num.multi)));
                val = @as(f32, @floatCast(value)) * multi;
            } else val = value * std.math.pow(f64, 10, @floatFromInt(num.multi));
            num.pre += num.multi;
        }
        const digits_max: i64 = if (float4) 6 else 15;
        var probe_buf: [num_text_bytes]u8 = undefined;
        const whole = try fixedText(@abs(val), 0, &probe_buf);
        const whole_len: i64 = @intCast(whole.len);
        if (whole_len >= digits_max) {
            num.post = 0;
        } else if (whole_len + num.post > digits_max) num.post = digits_max - whole_len;
        var text = try fixedText(val, @intCast(num.post), &number_buf);
        if (text[0] == '-') {
            sign = '-';
            text = text[1..];
        } else sign = '+';
        const pre_len: i64 = @intCast(std.mem.indexOfScalar(u8, text, '.') orelse text.len);
        number = text;
        if (pre_len < num.pre) {
            pre_spaces = num.pre - pre_len;
        } else if (pre_len > num.pre) {
            var hash_buf: [num_text_bytes]u8 = undefined;
            const filled = try hashes(num.pre, num.post, &hash_buf);
            @memcpy(number_buf[0..filled.len], filled);
            number = number_buf[0..filled.len];
        }
    }
    return numToChar(template, &num, number, pre_spaces, sign, buffer, report, control);
}

/// The EEEE text of NaN or an infinity: '#' with ' ' first and '.'.
fn specialScientific(num: *const NumDesc, buf: []u8) Error![]const u8 {
    const len: usize = @intCast(num.pre + num.post + 6);
    if (len > buf.len) return error.TextCapacity;
    @memset(buf[0..len], '#');
    buf[0] = ' ';
    buf[@intCast(num.pre + 1)] = '.';
    return buf[0..len];
}

/// Decimal digits of a value text: sign, digits (no point) and the
/// position of the decimal point within them.
const Digits = struct { negative: bool, digits: []const u8, point: i64 };

fn splitDecimal(text: []const u8, buf: []u8) Error!Digits {
    var at: usize = 0;
    var negative = false;
    if (at < text.len and (text[at] == '-' or text[at] == '+')) {
        negative = text[at] == '-';
        at += 1;
    }
    var len: usize = 0;
    var point: ?i64 = null;
    while (at < text.len) : (at += 1) {
        if (text[at] == '.') {
            point = @intCast(len);
            continue;
        }
        if (len >= buf.len) return error.TextCapacity;
        buf[len] = text[at];
        len += 1;
    }
    return .{ .negative = negative, .digits = buf[0..len], .point = point orelse @as(i64, @intCast(len)) };
}

/// numeric_round(value * 10^shift, scale) then numeric_out: half away
/// from zero; a zero result has no sign.
fn roundDecimal(text: []const u8, shift: i64, scale_in: i64, out: []u8) Error![]const u8 {
    var digit_buf: [num_text_bytes]u8 = undefined;
    const split = try splitDecimal(text, &digit_buf);
    const scale: i64 = @max(scale_in, 0);
    const point = split.point + shift;
    // Digit i (0-based in split.digits) has weight point-1-i; keep weights >= -scale.
    const keep_end: i64 = point + scale;
    var work: [num_text_bytes + 64]u8 = undefined;
    // Build integer digits for weights point-1 .. -scale (at least one integer digit).
    const first_weight: i64 = @max(point - 1, 0);
    var len: usize = 0;
    var weight = first_weight;
    while (weight >= -scale) : (weight -= 1) {
        const index = point - 1 - weight;
        if (len >= work.len) return error.TextCapacity;
        work[len] = if (index >= 0 and index < split.digits.len) split.digits[@intCast(index)] else '0';
        len += 1;
    }
    // Round on the first dropped digit.
    const dropped_index = keep_end;
    const round_up = dropped_index >= 0 and dropped_index < split.digits.len and split.digits[@intCast(dropped_index)] >= '5';
    var carry = round_up;
    var i = len;
    while (carry and i > 0) {
        i -= 1;
        if (work[i] == '9') {
            work[i] = '0';
        } else {
            work[i] += 1;
            carry = false;
        }
    }
    var o: Out = .{ .buf = out };
    var all_zero = !carry;
    for (work[0..len]) |c| if (c != '0') {
        all_zero = false;
    };
    if (split.negative and !all_zero) try o.byte('-');
    if (carry) try o.byte('1');
    const integer_len: usize = len - @as(usize, @intCast(scale));
    // Strip leading zeros of the integer part (keep one).
    var start: usize = 0;
    if (!carry) {
        while (start + 1 < integer_len and work[start] == '0') start += 1;
    }
    try o.text(work[start..integer_len]);
    if (scale > 0) {
        try o.byte('.');
        try o.text(work[integer_len..len]);
    }
    return out[0..o.len];
}

/// numeric_out_sci: the value / 10^exponent rounded half away from zero
/// to `scale` decimals, then e+NN. The exponent comes from the position of
/// the first significant digit; rounding half away from zero looks at one
/// digit past `scale` only, so the mantissa takes the significant digits
/// up to there and a value of any length (numeric's 131072 integer and
/// 16383 fraction digits) needs no copy of its whole text.
fn decimalScientific(text: []const u8, scale_in: i64, out: []u8) Error![]const u8 {
    const scale: i64 = @max(scale_in, 0);
    var at: usize = 0;
    var negative = false;
    if (at < text.len and (text[at] == '-' or text[at] == '+')) {
        negative = text[at] == '-';
        at += 1;
    }
    // Digit positions (the point skipped): the first nonzero one and the
    // point's.
    var count: i64 = 0;
    var point: ?i64 = null;
    var first: ?i64 = null;
    var first_at: usize = 0;
    var i = at;
    while (i < text.len) : (i += 1) {
        if (text[i] == '.') {
            point = count;
            continue;
        }
        if (first == null and text[i] != '0') {
            first = count;
            first_at = i;
        }
        count += 1;
    }
    var exponent: i64 = 0;
    var mantissa_buf: [num_text_bytes]u8 = undefined;
    var o: Out = .{ .buf = out };
    if (first) |index| {
        exponent = (point orelse count) - 1 - index;
        // value / 10^exponent = d.ddd...: the first significant digit,
        // the point, then scale + 1 digits (the last decides rounding).
        var as_text: [num_text_bytes + 16]u8 = undefined;
        var t: Out = .{ .buf = &as_text };
        if (negative) try t.byte('-');
        try t.byte(text[first_at]);
        try t.byte('.');
        var kept: i64 = 0;
        i = first_at + 1;
        while (i < text.len and kept <= scale) : (i += 1) {
            if (text[i] == '.') continue;
            try t.byte(text[i]);
            kept += 1;
        }
        if (kept == 0) try t.byte('0');
        const mantissa = try roundDecimal(as_text[0..t.len], 0, scale, &mantissa_buf);
        try o.text(mantissa);
    } else {
        const zero = try roundDecimal("0", 0, scale, &mantissa_buf);
        try o.text(zero);
    }
    try o.byte('e');
    try o.byte(if (exponent < 0) '-' else '+');
    var buf: [48]u8 = undefined;
    try o.text(intText(@intCast(@abs(exponent)), 2, &buf));
    if (out[0] != '-') {
        // A positive value gets a leading space (numeric_to_char).
        if (o.len + 1 > out.len) return error.TextCapacity;
        std.mem.copyBackwards(u8, out[1 .. o.len + 1], out[0..o.len]);
        out[0] = ' ';
        return out[0 .. o.len + 1];
    }
    return out[0..o.len];
}

/// Exact decimal expansion of a finite double: its digits and the
/// position of the decimal point (value = 0.digits... shifted).
const Exact = struct { digits: [1200]u8 = undefined, len: usize = 0, point: i64 = 0 };

fn exactDecimal(value: f64, out: *Exact) void {
    const bits: u64 = @bitCast(value);
    const biased: i32 = @intCast((bits >> 52) & 0x7ff);
    var mantissa: u64 = bits & 0xfffffffffffff;
    var exponent: i32 = undefined;
    if (biased == 0) {
        exponent = -1074;
    } else {
        mantissa |= @as(u64, 1) << 52;
        exponent = biased - 1075;
    }
    out.* = .{};
    if (mantissa == 0) {
        out.digits[0] = '0';
        out.len = 1;
        out.point = 1;
        return;
    }
    // Big integer in base 1e9 limbs (little endian).
    var limbs: [140]u32 = undefined;
    limbs[0] = @intCast(mantissa % 1000000000);
    limbs[1] = @intCast((mantissa / 1000000000) % 1000000000);
    limbs[2] = @intCast(mantissa / 1000000000000000000);
    var used: usize = 3;
    while (used > 1 and limbs[used - 1] == 0) used -= 1;
    var left: u32 = @abs(exponent);
    const factor_base: u64 = if (exponent < 0) 5 else 2;
    const chunk: u32 = if (exponent < 0) 13 else 29;
    while (left != 0) {
        const steps = @min(chunk, left);
        var factor: u64 = 1;
        for (0..steps) |_| factor *= factor_base;
        var carry: u64 = 0;
        for (limbs[0..used]) |*limb| {
            const product = @as(u64, limb.*) * factor + carry;
            limb.* = @intCast(product % 1000000000);
            carry = product / 1000000000;
        }
        while (carry != 0) {
            limbs[used] = @intCast(carry % 1000000000);
            used += 1;
            carry /= 1000000000;
        }
        left -= steps;
    }
    // Decimal digits of the integer.
    var len: usize = 0;
    var index = used;
    var leading = true;
    while (index > 0) {
        index -= 1;
        var limb_digits: [9]u8 = undefined;
        var limb = limbs[index];
        var k: usize = 9;
        while (k > 0) {
            k -= 1;
            limb_digits[k] = @intCast('0' + limb % 10);
            limb /= 10;
        }
        for (limb_digits) |c| {
            if (leading and c == '0') continue;
            leading = false;
            out.digits[len] = c;
            len += 1;
        }
    }
    out.len = len;
    // integer = value * 10^k when exponent < 0 (k = -exponent).
    out.point = if (exponent < 0) @as(i64, @intCast(len)) + exponent else @intCast(len);
}

/// Round exact digits at `keep` digits (half to even on the exact
/// value); returns the carry into a new leading digit.
fn roundExact(digits: []u8, keep: i64) bool {
    if (keep >= digits.len) return false;
    if (keep < 0) return false;
    const k: usize = @intCast(keep);
    const next = digits[k];
    var up = false;
    if (next > '5') {
        up = true;
    } else if (next == '5') {
        var sticky = false;
        for (digits[k + 1 ..]) |c| if (c != '0') {
            sticky = true;
        };
        up = sticky or (k > 0 and (digits[k - 1] - '0') % 2 == 1);
    }
    var i = k;
    var carry = up;
    while (carry and i > 0) {
        i -= 1;
        if (digits[i] == '9') {
            digits[i] = '0';
        } else {
            digits[i] += 1;
            carry = false;
        }
    }
    return carry;
}

/// printf("%.*f", places, value) with PostgreSQL's own snprintf, which
/// writes NaN and [-]Infinity.
fn fixedText(value: f64, places: usize, out: []u8) Error![]const u8 {
    var o: Out = .{ .buf = out };
    if (value != value) {
        try o.text("NaN");
        return out[0..o.len];
    }
    if (std.math.signbit(value)) try o.byte('-');
    if (@abs(value) == std.math.inf(f64)) {
        try o.text("Infinity");
        return out[0..o.len];
    }
    var exact: Exact = .{};
    exactDecimal(@abs(value), &exact);
    // Keep digits with weight >= -places: index < point + places.
    const keep: i64 = exact.point + @as(i64, @intCast(places));
    var digits = exact.digits[0..exact.len];
    var point = exact.point;
    if (keep < 0) {
        // Everything rounds to zero.
        try o.byte('0');
        if (places > 0) {
            try o.byte('.');
            try o.repeat('0', places);
        }
        return out[0..o.len];
    }
    var carried = false;
    if (keep == 0) {
        // Only the rounding of 0.ddd at the units place.
        const up = digits.len > 0 and (digits[0] > '5' or (digits[0] == '5' and blk: {
            for (digits[1..]) |c| if (c != '0') break :blk true;
            break :blk false;
        }));
        try o.byte(if (up) '1' else '0');
        if (places > 0) {
            try o.byte('.');
            try o.repeat('0', places);
        }
        return out[0..o.len];
    }
    carried = roundExact(digits, keep);
    if (keep < digits.len) digits = digits[0..@intCast(keep)];
    if (carried) {
        point += 1;
        try o.byte('1');
    }
    // Integer part: digits [0, point).
    if (point <= 0) {
        if (!carried) try o.byte('0');
    } else {
        var i: i64 = if (carried) 1 else 0;
        while (i < point) : (i += 1) {
            const index = i - @intFromBool(carried);
            try o.byte(if (index < digits.len) digits[@intCast(index)] else '0');
        }
    }
    if (places > 0) {
        try o.byte('.');
        var w: usize = 0;
        while (w < places) : (w += 1) {
            const index = point + @as(i64, @intCast(w)) - @intFromBool(carried);
            try o.byte(if (index >= 0 and index < digits.len) digits[@intCast(index)] else '0');
        }
    }
    return out[0..o.len];
}

/// printf("%+.*e", places, value) with the leading '+' as ' '.
fn floatScientific(value: f64, places_in: i64, out: []u8) Error![]const u8 {
    const places: usize = @intCast(@max(places_in, 0));
    var o: Out = .{ .buf = out };
    try o.byte(if (std.math.signbit(value)) '-' else ' ');
    var exact: Exact = .{};
    exactDecimal(@abs(value), &exact);
    var exponent: i64 = 0;
    var mantissa: [1200]u8 = undefined;
    var mlen: usize = places + 1;
    if (mlen > mantissa.len) return error.TextCapacity;
    if (value == 0) {
        @memset(mantissa[0..mlen], '0');
    } else {
        // Skip leading zeros of the expansion.
        var first: usize = 0;
        while (first < exact.len and exact.digits[first] == '0') first += 1;
        const digits = exact.digits[first..exact.len];
        exponent = exact.point - 1 - @as(i64, @intCast(first));
        var work: [1200]u8 = undefined;
        @memcpy(work[0..digits.len], digits);
        const carried = roundExact(work[0..digits.len], @intCast(mlen));
        for (0..mlen) |i| mantissa[i] = if (i < digits.len) work[i] else '0';
        if (carried) {
            exponent += 1;
            mantissa[0] = '1';
            @memset(mantissa[1..mlen], '0');
        }
    }
    try o.byte(mantissa[0]);
    if (places > 0) {
        try o.byte('.');
        try o.text(mantissa[1..mlen]);
    }
    mlen = 0;
    try o.byte('e');
    try o.byte(if (exponent < 0) '-' else '+');
    var buf: [48]u8 = undefined;
    try o.text(intText(@intCast(@abs(exponent)), 2, &buf));
    return out[0..o.len];
}

// ---- to_number --------------------------------------------------------------

/// roman_to_int over input[at..]; null when no valid numeral.
fn romanToInt(input: []const u8, at: *usize) ?i64 {
    while (at.* < input.len and isSpace(input[at.*])) at.* += 1;
    var chars: [15]u8 = undefined;
    var values: [15]i64 = undefined;
    var len: usize = 0;
    while (len < 15 and at.* < input.len) : (len += 1) {
        const c = upperByte(input[at.*]);
        const v: i64 = switch (c) {
            'I' => 1,
            'V' => 5,
            'X' => 10,
            'L' => 50,
            'C' => 100,
            'D' => 500,
            'M' => 1000,
            else => 0,
        };
        if (v == 0) break;
        chars[len] = c;
        values[len] = v;
        at.* += 1;
    }
    if (len == 0) return null;
    var result: i64 = 0;
    var repeat: i64 = 1;
    var v_count: i64 = 0;
    var l_count: i64 = 0;
    var d_count: i64 = 0;
    var subtracted = false;
    var last_subtracted: i64 = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const c = chars[i];
        const v = values[i];
        if (subtracted and v >= last_subtracted) return null;
        if ((v_count != 0 and v >= 5) or (l_count != 0 and v >= 50) or (d_count != 0 and v >= 500)) return null;
        if (c == 'V') v_count += 1 else if (c == 'L') l_count += 1 else if (c == 'D') d_count += 1;
        if (i < len - 1) {
            const nc = chars[i + 1];
            const nv = values[i + 1];
            if (v < nv) {
                const valid = (c == 'I' and (nc == 'V' or nc == 'X')) or (c == 'X' and (nc == 'L' or nc == 'C')) or (c == 'C' and (nc == 'D' or nc == 'M'));
                if (!valid) return null;
                if (repeat > 1) return null;
                if ((v_count != 0 and nv >= 5) or (l_count != 0 and nv >= 50) or (d_count != 0 and nv >= 500)) return null;
                if (nc == 'V') v_count += 1 else if (nc == 'L') l_count += 1 else if (nc == 'D') d_count += 1;
                i += 1;
                repeat = 1;
                subtracted = true;
                last_subtracted = v;
                result += nv - v;
            } else {
                if (c == nc) {
                    repeat += 1;
                    if (repeat > 3) return null;
                } else repeat = 1;
                result += v;
            }
        } else result += v;
    }
    return result;
}

/// NUM_eat_non_data_chars.
fn eatNonData(input: []const u8, at: *usize, count: usize) void {
    var left = count;
    while (left > 0) : (left -= 1) {
        if (at.* >= input.len) return;
        if (std.mem.indexOfScalar(u8, "0123456789.,+-", input[at.*]) != null) return;
        at.* += mblen(input, at.*);
    }
}

/// to_number's result: the number text for numeric_in, and the typmod
/// parts (precision, scale) and the V multiplier.
pub const Number = struct {
    pub const capacity = num_text_bytes;
    bytes: [num_text_bytes]u8 = undefined,
    len: usize = 0,
    precision: i64 = 0,
    scale: i64 = 0,
    multi: i64 = 0,

    pub fn slice(self: *const Number) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// A decimal text divided by 10^shift with `extra` more trailing zeros:
/// numeric_mul(x, power(10, -shift)), whose power has scale 16 + shift.
pub fn shiftDecimal(text: []const u8, shift: i64, extra: usize, out: []u8) Error![]const u8 {
    var digit_buf: [num_text_bytes]u8 = undefined;
    const split = try splitDecimal(text, &digit_buf);
    const scale: usize = @intCast(@as(i64, @intCast(split.digits.len)) - split.point + shift + @as(i64, @intCast(extra)));
    const point = split.point - shift;
    var o: Out = .{ .buf = out };
    if (split.negative) try o.byte('-');
    if (point <= 0) {
        try o.text("0.");
        try o.repeat('0', @intCast(-point));
        try o.text(split.digits);
    } else {
        try o.text(split.digits[0..@intCast(point)]);
        try o.byte('.');
        try o.text(split.digits[@intCast(point)..]);
    }
    const written_scale: usize = @intCast(@as(i64, @intCast(split.digits.len)) - point);
    if (scale > written_scale) try o.repeat('0', scale - written_scale);
    return out[0..o.len];
}

/// numeric_to_number up to numeric_in: NUM_processor in input mode.
pub fn toNumber(input: []const u8, template: []const u8, result: *Number, report: Report, control: Control) Error!void {
    var num = try describe(template, report, control);
    var np: NumProc = .{ .num = &num, .number = &result.bytes };
    if (num.zero_start != 0) num.zero_start -= 1;
    if (num.has(F_EEEE)) return raise(report, error.UnsupportedStatement).message("\"EEEE\" not supported for input", .{}).raise();
    np.number[0] = ' ';
    np.number_len = 1;
    np.number_p = 1;
    var s: usize = 0;
    var parser: Parser = .{ .text = template, .datetime = false };
    while (true) {
        try tick(control);
        const n = parser.next();
        if (n.kind == .end) break;
        if (s >= input.len) break;
        if (n.kind != .action) {
            s += mblen(input, s);
            continue;
        }
        switch (n.num()) {
            .NINE, .ZERO, .DEC, .D => try partFromChar(&np, n.num(), input, &s),
            .COMMA => {
                if (!np.num_in and num.has(F_FILLMODE)) continue;
                if (input[s] != ',') continue;
            },
            .G => {
                if (!np.num_in and num.has(F_FILLMODE)) continue;
                if (input[s] != ',') continue;
            },
            .L => {
                eatNonData(input, &s, 1);
                continue;
            },
            .RN, .rn => {
                const value = romanToInt(input, &s) orelse return raise(report, error.InvalidTextRepresentation).message("invalid Roman numeral", .{}).raise();
                const text = std.fmt.bufPrint(np.number[np.number_p..], "{d}", .{value}) catch return error.TextCapacity;
                np.number_p += text.len;
                np.number_len = np.number_p;
                num.pre = @intCast(text.len);
                num.post = 0;
                continue;
            },
            .th, .TH => {
                if (num.has(F_ROMAN) or np.at(0) == '#' or num.has(F_DECIMAL)) continue;
                eatNonData(input, &s, 2);
                continue;
            },
            .MI => {
                if (input[s] == '-') {
                    np.number[0] = '-';
                } else {
                    eatNonData(input, &s, 1);
                    continue;
                }
            },
            .PL => {
                if (input[s] == '+') {
                    np.number[0] = '+';
                } else {
                    eatNonData(input, &s, 1);
                    continue;
                }
            },
            .SG => {
                if (input[s] == '-') {
                    np.number[0] = '-';
                } else if (input[s] == '+') {
                    np.number[0] = '+';
                } else {
                    eatNonData(input, &s, 1);
                    continue;
                }
            },
            else => continue,
        }
        s += 1;
    }
    var len = np.number_p;
    if (len > 0 and np.number[len - 1] == '.') len -= 1;
    result.len = len;
    num.post = np.read_post;
    result.scale = num.post;
    result.precision = num.pre + num.multi + num.post;
    result.multi = if (num.has(F_MULTI)) num.multi else 0;
}

/// NUM_numpart_from_char.
fn partFromChar(np: *NumProc, id: Num, input: []const u8, s: *usize) Error!void {
    const num = np.num;
    if (s.* >= input.len) return;
    if (input[s.*] == ' ') s.* += 1;
    if (s.* >= input.len) return;
    if (np.number[0] == ' ' and (id == .ZERO or id == .NINE) and np.read_pre + np.read_post == 0) {
        if (num.has(F_LSIGN) and num.lsign == .pre) {
            if (input[s.*] == '-') {
                s.* += 1;
                np.number[0] = '-';
            } else if (input[s.*] == '+') {
                s.* += 1;
                np.number[0] = '+';
            }
        } else {
            if (input[s.*] == '-' or (num.has(F_BRACKET) and input[s.*] == '<')) {
                np.number[0] = '-';
                s.* += 1;
            } else if (input[s.*] == '+') {
                np.number[0] = '+';
                s.* += 1;
            }
        }
    }
    if (s.* >= input.len) return;
    var isread = false;
    if (isDigit(input[s.*])) {
        if (np.read_dec and np.read_post == num.post) return;
        if (np.number_p >= np.number.len) return error.TextCapacity;
        np.number[np.number_p] = input[s.*];
        np.number_p += 1;
        np.number_len = np.number_p;
        if (np.read_dec) np.read_post += 1 else np.read_pre += 1;
        isread = true;
    } else if (num.has(F_DECIMAL) and !np.read_dec) {
        if (input[s.*] == '.') {
            if (np.number_p >= np.number.len) return error.TextCapacity;
            np.number[np.number_p] = '.';
            np.number_p += 1;
            np.number_len = np.number_p;
            np.read_dec = true;
            isread = true;
        }
    }
    if (s.* >= input.len) return;
    if (np.number[0] == ' ' and np.read_pre + np.read_post > 0) {
        if (num.has(F_LSIGN) and isread and s.* + 1 < input.len and !isDigit(input[s.* + 1])) {
            const saved = s.*;
            s.* += 1;
            if (input[s.*] == '-') {
                np.number[0] = '-';
            } else if (input[s.*] == '+') {
                np.number[0] = '+';
            }
            if (np.number[0] == ' ') s.* = saved;
        } else if (!isread and !num.has(F_LSIGN) and (num.has(F_PLUS) or num.has(F_MINUS))) {
            if (input[s.*] == '-' or input[s.*] == '+') np.number[0] = input[s.*];
        }
    }
}
