//! Dates as numbers and as text (ISO 8601), without a clock.
const std = @import("std");

pub const Date = struct { year: i32, month: u8, day: u8 };

/// Days since 1970-01-01.
pub fn toDays(d: Date) i64 {
    const y: i64 = @as(i64, d.year) - @intFromBool(d.month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = d.month;
    const doy = @divFloor(153 * (m + @as(i64, if (m > 2) -3 else 9)) + 2, 5) + d.day - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}

pub fn fromDays(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = @intCast(yoe + era * 400 + @intFromBool(month <= 2)), .month = @intCast(month), .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1) };
}

pub fn daysIn(year: i32, month: u8) u8 {
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    return switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// What a file may claim: years 1 to 9999.
fn sane(days: i64) bool {
    return days >= -719162 and days <= 2932896;
}

pub fn date(out: []u8, days: i64) ?[]const u8 {
    if (!sane(days)) return null;
    const d = fromDays(days);
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(d.year)), d.month, d.day }) catch null;
}

/// `ticks` since 1970, `per` of them a second (1, 1000, 1000000, 1000000000).
/// Fractions show only when there are any.
pub fn stamp(out: []u8, ticks: i64, per: i64, zone: []const u8) ?[]const u8 {
    const s = @divFloor(ticks, per);
    const day = @divFloor(s, 86400);
    var b: [16]u8 = undefined;
    const d = date(&b, day) orelse return null;
    var c: [24]u8 = undefined;
    return std.fmt.bufPrint(out, "{s}T{s}{s}", .{ d, clock(&c, ticks - day * 86400 * per, per) orelse return null, zone }) catch null;
}

pub fn clock(out: []u8, ticks: i64, per: i64) ?[]const u8 {
    if (ticks < 0 or @divFloor(ticks, per) >= 86400) return null;
    const s: u64 = @intCast(@divFloor(ticks, per));
    const f: u64 = @intCast(@mod(ticks, per));
    var w: std.Io.Writer = .fixed(out);
    w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 }) catch return null;
    if (f != 0) switch (per) {
        1000 => w.print(".{d:0>3}", .{f}) catch return null,
        1_000_000 => w.print(".{d:0>6}", .{f}) catch return null,
        else => w.print(".{d:0>9}", .{f}) catch return null,
    };
    return w.buffered();
}

/// "2024-05-06", "2024-05-06T07:08" or with seconds (fractions and zone are
/// refused): seconds since 1970, taken as UTC.
pub fn parse(s: []const u8) ?i64 {
    if (s.len < 10 or s[4] != '-' or s[7] != '-') return null;
    const y = num(s[0..4]) orelse return null;
    const m = num(s[5..7]) orelse return null;
    const d = num(s[8..10]) orelse return null;
    if (y < 1 or m < 1 or m > 12 or d < 1 or d > daysIn(@intCast(y), @intCast(m))) return null;
    const base = toDays(.{ .year = @intCast(y), .month = @intCast(m), .day = @intCast(d) }) * 86400;
    if (s.len == 10) return base;
    var t = s[10..];
    if (t[t.len - 1] == 'Z') t = t[0 .. t.len - 1];
    if ((t.len != 6 and t.len != 9) or (t[0] != 'T' and t[0] != ' ') or t[3] != ':') return null;
    const h = num(t[1..3]) orelse return null;
    const min = num(t[4..6]) orelse return null;
    var sec: u32 = 0;
    if (t.len == 9) {
        if (t[6] != ':') return null;
        sec = num(t[7..9]) orelse return null;
    }
    if (h > 23 or min > 59 or sec > 59) return null;
    return base + @as(i64, h) * 3600 + min * 60 + sec;
}

fn num(s: []const u8) ?u32 {
    var v: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + c - '0';
    }
    return v;
}

/// Whole calendar months later; the day stays or becomes the month's last.
pub fn addMonths(seconds: i64, months: i64) i64 {
    const day = @divFloor(seconds, 86400);
    const d = fromDays(day);
    const total = @as(i64, d.year) * 12 + d.month - 1 + months;
    const y: i32 = @intCast(@divFloor(total, 12));
    const m: u8 = @intCast(@mod(total, 12) + 1);
    return toDays(.{ .year = y, .month = m, .day = @min(d.day, daysIn(y, m)) }) * 86400 + (seconds - day * 86400);
}

test "when: there and back" {
    const t = std.testing;
    var b: [40]u8 = undefined;
    var day: i64 = -800000;
    while (day < 3000000) : (day += 377) try t.expectEqual(day, toDays(fromDays(day)));
    try t.expectEqualStrings("1970-01-01", date(&b, 0).?);
    try t.expectEqualStrings("2024-02-29T12:34:56Z", stamp(&b, parse("2024-02-29T12:34:56").?, 1, "Z").?);
    try t.expectEqualStrings("1969-12-31T23:59:59.999", stamp(&b, -1, 1000, "").?);
    try t.expectEqual(null, parse("2023-02-29"));
    try t.expectEqual(null, date(&b, std.math.maxInt(i64) / 4));
    try t.expectEqualStrings("2024-02-29", date(&b, @divFloor(addMonths(parse("2024-01-31").?, 1), 86400)).?);
}
