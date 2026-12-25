//! Small text helpers shared by the studio services: a bounded text store for
//! rows, percent-encoding, number parsing and case-insensitive search.
const std = @import("std");
const json = @import("json_pull");

/// Bump storage for row text in caller memory. A full store is an error; the
/// caller sees it and never gets a shortened name.
pub const Arena = struct {
    buf: []u8,
    len: usize = 0,

    pub fn add(self: *Arena, bytes: []const u8) error{TextFull}![]const u8 {
        if (bytes.len > self.buf.len - self.len) return error.TextFull;
        const out = self.buf[self.len..][0..bytes.len];
        @memcpy(out, bytes);
        self.len += bytes.len;
        return out;
    }

    /// Copy a JSON string's contents with the escapes resolved.
    pub fn addJson(self: *Arena, raw: []const u8) error{ TextFull, BadJson }![]const u8 {
        // Unescaping never lengthens the text.
        if (raw.len > self.buf.len - self.len) return error.TextFull;
        const out = json.unescape(raw, self.buf[self.len..][0..raw.len]) orelse return error.BadJson;
        self.len += out.len;
        return out;
    }

    pub fn clear(self: *Arena) void {
        self.len = 0;
    }
};

/// Append-only text builder over caller memory.
pub const Builder = struct {
    buf: []u8,
    len: usize = 0,

    pub const Error = error{TextFull};

    pub fn put(self: *Builder, bytes: []const u8) Error!void {
        if (bytes.len > self.buf.len - self.len) return error.TextFull;
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn number(self: *Builder, value: u64) Error!void {
        var tmp: [20]u8 = undefined;
        try self.put(std.fmt.bufPrint(&tmp, "{d}", .{value}) catch unreachable);
    }

    /// Percent-encode everything but RFC 3986 unreserved characters; '/' is
    /// kept when `path` is set.
    pub fn encoded(self: *Builder, bytes: []const u8, path: bool) Error!void {
        const hex = "0123456789ABCDEF";
        for (bytes) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or (path and c == '/')) {
                try self.put(&.{c});
            } else try self.put(&.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }

    pub fn text(self: *const Builder) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Decimal digits only (no sign, no spaces); null on anything else.
pub fn parseU64(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 20) return null;
    var v: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = std.math.mul(u64, v, 10) catch return null;
        v = std.math.add(u64, v, c - '0') catch return null;
    }
    return v;
}

pub fn eqlFold(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Position of `needle` ignoring ASCII case. Other scripts match exactly.
pub fn findFold(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const first = std.ascii.toLower(needle[0]);
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.toLower(haystack[i]) == first and std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return i;
    }
    return null;
}

/// "2026-01-31T10:20:30.000Z" as Unix seconds; null when malformed.
pub fn parseIsoTime(s: []const u8) ?i64 {
    if (s.len < 19 or s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != ' ') or s[13] != ':' or s[16] != ':') return null;
    const y: i64 = @intCast(parseU64(s[0..4]) orelse return null);
    const m: i64 = @intCast(parseU64(s[5..7]) orelse return null);
    const d: i64 = @intCast(parseU64(s[8..10]) orelse return null);
    const hour: i64 = @intCast(parseU64(s[11..13]) orelse return null);
    const min: i64 = @intCast(parseU64(s[14..16]) orelse return null);
    const sec: i64 = @intCast(parseU64(s[17..19]) orelse return null);
    if (m < 1 or m > 12 or d < 1 or d > 31 or hour > 23 or min > 59 or sec > 60) return null;
    // Days since 1970-01-01 (proleptic Gregorian, years start in March).
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + hour * 3600 + min * 60 + sec;
}

/// Largest prefix of `s` of at most `max` bytes that ends on a UTF-8 boundary.
pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "text: arena refuses instead of shortening" {
    var buf: [5]u8 = undefined;
    var a: Arena = .{ .buf = &buf };
    try testing.expectEqualStrings("abc", try a.add("abc"));
    try testing.expectError(error.TextFull, a.add("def"));
    try testing.expectEqualStrings("\n", try a.addJson("\\n"));
    try testing.expectError(error.TextFull, a.addJson("abc"));
}

test "text: percent-encoding" {
    var buf: [64]u8 = undefined;
    var b: Builder = .{ .buf = &buf };
    try b.encoded("a b/\u{e9}#", true);
    try testing.expectEqualStrings("a%20b/%C3%A9%23", b.text());
}

test "text: numbers, times, search" {
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseU64("18446744073709551615"));
    try testing.expectEqual(@as(?u64, null), parseU64("18446744073709551616"));
    try testing.expectEqual(@as(?u64, null), parseU64("-1"));
    try testing.expectEqual(@as(?i64, 1_700_000_000), parseIsoTime("2023-11-14T22:13:20.000Z"));
    try testing.expectEqual(@as(?i64, 951_782_400), parseIsoTime("2000-02-29T00:00:00Z"));
    try testing.expectEqual(@as(?i64, null), parseIsoTime("2000-13-29T00:00:00Z"));
    try testing.expectEqual(@as(?usize, 4), findFold("the QUICK fox", "quick"));
    try testing.expectEqualStrings("\u{5d0}", utf8Prefix("\u{5d0}\u{5d1}", 3));
}
