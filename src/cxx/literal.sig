//! @zpm/cxx: what the spelling of a number, character or string literal means.

const std = @import("std");
const lex = @import("lex.sig");

pub const Error = error{ BadLiteral, TooLarge, NoSpace };

pub const Number = struct {
    float: bool = false,
    /// An integer's value.
    int: u128 = 0,
    /// A floating value, read in its own precision and then widened.
    real: f128 = 0,
    decimal: bool = true,
    unsigned: bool = false,
    rank: Rank = .plain,
    /// The suffix of a user-defined literal, "" when there is none.
    suffix: []const u8 = "",
    /// How much of the text is the number itself.
    body: u32 = 0,

    /// Integers: plain, l, ll, z. Floats: plain (double), f, l, f16, f128.
    pub const Rank = enum(u8) { plain, l, ll, z, f, f16, f128 };
};

fn eqlLower(x: []const u8, low: []const u8) bool {
    return std.ascii.eqlIgnoreCase(x, low);
}

/// `long_double`: the type that holds an `l` float, from its bits (64, 80 or 128).
pub fn number(text: []const u8, long_double: u32) Error!Number {
    var clean: [512]u8 = undefined;
    var n: Number = .{};
    var base: u32 = 10;
    var i: usize = 0;
    if (text.len >= 2 and text[0] == '0') {
        switch (text[1]) {
            'x', 'X' => base = 16,
            'b', 'B' => base = 2,
            else => base = 8,
        }
        if (base != 8) i = 2;
    }
    // The digits, without separators.
    var len: usize = 0;
    var exponent = false;
    var ndigits: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\'') continue;
        const hex = base == 16 and !exponent;
        if (c == '.') {
            if (n.float or base == 2) return error.BadLiteral;
            n.float = true;
        } else if (std.ascii.isDigit(c) or (hex and std.ascii.isHex(c))) {
            ndigits += 1;
        } else if (!exponent and ((base != 16 and base != 2 and (c == 'e' or c == 'E')) or (base == 16 and (c == 'p' or c == 'P')))) {
            // `1else` is no exponent; then the letter begins a suffix.
            var j = i + 1;
            if (j < text.len and (text[j] == '+' or text[j] == '-')) j += 1;
            if (j >= text.len or !std.ascii.isDigit(text[j])) break;
            exponent = true;
            n.float = true;
            if (len + 2 > clean.len) return error.TooLarge;
            clean[len] = c;
            len += 1;
            if (j == i + 2) {
                clean[len] = text[i + 1];
                len += 1;
                i += 1;
            }
            continue;
        } else break;
        if (len + 2 > clean.len) return error.TooLarge;
        clean[len] = c;
        len += 1;
        // The parser of std wants a digit on both sides of the point.
        const after = if (i + 1 < text.len) text[i + 1] else 0;
        if (c == '.' and !(if (hex) std.ascii.isHex(after) else std.ascii.isDigit(after))) {
            clean[len] = '0';
            len += 1;
        }
    }
    if (ndigits == 0) return error.BadLiteral;
    n.body = @intCast(i);
    const tail = text[i..];
    if (n.float) {
        if (base == 8) base = 10;
        if (base == 16 and !exponent) return error.BadLiteral;
        if (tail.len == 0) {
            n.rank = .plain;
        } else if (eqlLower(tail, "f")) {
            n.rank = .f;
        } else if (eqlLower(tail, "l")) {
            n.rank = .l;
        } else if (eqlLower(tail, "f16")) {
            n.rank = .f16;
        } else if (eqlLower(tail, "f128") or eqlLower(tail, "q")) {
            n.rank = .f128;
        } else if (eqlLower(tail, "f32")) {
            n.rank = .f;
        } else if (eqlLower(tail, "f64")) {
            n.rank = .plain;
        } else if (lex.isIdentStart(tail[0])) {
            n.suffix = tail;
        } else return error.BadLiteral;
        var full: [516]u8 = undefined;
        var at: usize = 0;
        if (base == 16) {
            full[0..2].* = "0x".*;
            at = 2;
        }
        if (clean[0] == '.') {
            full[at] = '0';
            at += 1;
        }
        @memcpy(full[at..][0..len], clean[0..len]);
        const s = full[0 .. at + len];
        n.real = switch (n.rank) {
            .f => std.fmt.parseFloat(f32, s) catch return error.BadLiteral,
            .f16 => std.fmt.parseFloat(f16, s) catch return error.BadLiteral,
            .f128 => std.fmt.parseFloat(f128, s) catch return error.BadLiteral,
            .l => switch (long_double) {
                80 => @floatCast(std.fmt.parseFloat(f80, s) catch return error.BadLiteral),
                128 => std.fmt.parseFloat(f128, s) catch return error.BadLiteral,
                else => std.fmt.parseFloat(f64, s) catch return error.BadLiteral,
            },
            else => std.fmt.parseFloat(f64, s) catch return error.BadLiteral,
        };
        return n;
    }
    n.decimal = base == 10;
    for (clean[0..len]) |c| {
        const d: u32 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            else => c - 'A' + 10,
        };
        if (d >= base) return error.BadLiteral;
        const m = @mulWithOverflow(n.int, @as(u128, base));
        const s = @addWithOverflow(m[0], @as(u128, d));
        if (m[1] != 0 or s[1] != 0) return error.TooLarge;
        n.int = s[0];
    }
    if (tail.len == 0) return n;
    const int_suffixes = [_]struct { []const u8, bool, Number.Rank }{
        .{ "u", true, .plain }, .{ "l", false, .l },   .{ "ul", true, .l },   .{ "lu", true, .l },
        .{ "ll", false, .ll },  .{ "ull", true, .ll }, .{ "llu", true, .ll }, .{ "z", false, .z },
        .{ "uz", true, .z },    .{ "zu", true, .z },
    };
    for (int_suffixes) |s| if (eqlLower(tail, s[0])) {
        // `lL` is not a suffix.
        if (std.mem.indexOf(u8, tail, "lL") != null or std.mem.indexOf(u8, tail, "Ll") != null) return error.BadLiteral;
        n.unsigned = s[1];
        n.rank = s[2];
        return n;
    };
    if (!lex.isIdentStart(tail[0])) return error.BadLiteral;
    n.suffix = tail;
    return n;
}

/// `i64`, `ui32`: suffixes of Visual C++, with the bits of the type. null: another suffix.
pub fn withBits(suffix: []const u8) ?struct { bits: u32, unsigned: bool } {
    const unsigned = suffix.len != 0 and (suffix[0] == 'u' or suffix[0] == 'U');
    const s = suffix[@intFromBool(unsigned)..];
    if (s.len < 2 or (s[0] != 'i' and s[0] != 'I')) return null;
    for ([_]u32{ 8, 16, 32, 64, 128 }, [_][]const u8{ "8", "16", "32", "64", "128" }) |bits, text| if (std.mem.eql(u8, s[1..], text)) return .{ .bits = bits, .unsigned = unsigned };
    return null;
}

/// `wb`, `uwb`, `wbu` of C23: a _BitInt just large enough; whether it is unsigned. null: another suffix.
pub fn bitPrecise(suffix: []const u8) ?bool {
    var s = suffix;
    var unsigned = false;
    if (s.len == 3) {
        const first = std.ascii.toLower(s[0]) == 'u';
        if (!first and std.ascii.toLower(s[2]) != 'u') return null;
        unsigned = true;
        s = if (first) s[1..] else s[0..2];
    }
    return if (std.mem.eql(u8, s, "wb") or std.mem.eql(u8, s, "WB")) unsigned else null;
}

/// The suffix of an imaginary number without its `i` or `j`: "", "f", "l"; null: it is none.
pub fn withoutI(suffix: []const u8) ?[]const u8 {
    const isI = struct {
        fn is(c: u8) bool {
            return switch (c) {
                'i', 'I', 'j', 'J' => true,
                else => false,
            };
        }
    }.is;
    if (suffix.len == 0 or suffix.len > 2) return null;
    const rest = if (isI(suffix[0])) suffix[1..] else if (isI(suffix[suffix.len - 1])) suffix[0 .. suffix.len - 1] else return null;
    return if (rest.len == 0 or eqlLower(rest, "f") or eqlLower(rest, "l")) rest else null;
}

pub const Encoding = enum(u8) { char, wide, utf8, utf16, utf32 };

pub const Text = struct {
    encoding: Encoding,
    raw: bool,
    /// Between the quotes (and, of a raw string, the parentheses).
    body: []const u8,
    suffix: []const u8,
};

/// The parts of a character or string literal the tokenizer has accepted.
pub fn split(text: []const u8) Error!Text {
    var i: usize = 0;
    var t: Text = .{ .encoding = .char, .raw = false, .body = "", .suffix = "" };
    if (std.mem.startsWith(u8, text, "u8")) {
        t.encoding = .utf8;
        i = 2;
    } else switch (text[0]) {
        'L' => {
            t.encoding = .wide;
            i = 1;
        },
        'u' => {
            t.encoding = .utf16;
            i = 1;
        },
        'U' => {
            t.encoding = .utf32;
            i = 1;
        },
        else => {},
    }
    if (text[i] == 'R') {
        t.raw = true;
        i += 1;
    }
    const quote = text[i];
    const last = std.mem.lastIndexOfScalar(u8, text, quote) orelse return error.BadLiteral;
    if (last <= i) return error.BadLiteral;
    t.suffix = text[last + 1 ..];
    t.body = text[i + 1 .. last];
    if (t.raw) {
        const open = std.mem.indexOfScalar(u8, t.body, '(') orelse return error.BadLiteral;
        if (t.body.len < 2 * open + 2) return error.BadLiteral;
        t.body = t.body[open + 1 .. t.body.len - open - 1];
    }
    return t;
}

/// Bytes of one code unit; `wchar` is the size of wchar_t.
pub fn unitSize(e: Encoding, wchar: u32) u32 {
    return switch (e) {
        .char, .utf8 => 1,
        .wide => wchar,
        .utf16 => 2,
        .utf32 => 4,
    };
}

pub const Units = struct {
    out: []u8,
    len: usize = 0,
    size: u32,
    /// There was a `\` before a character that it does nothing to.
    odd: bool = false,

    fn unit(u: *Units, x: u32) Error!void {
        if (u.out.len - u.len < u.size) return error.NoSpace;
        for (0..u.size) |k| u.out[u.len + k] = @truncate(x >> @intCast(8 * k));
        u.len += u.size;
    }
    fn code(u: *Units, x: u32) Error!void {
        if (x > 0x10ffff or (x >= 0xd800 and x < 0xe000)) return error.BadLiteral;
        switch (u.size) {
            1 => {
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(x), &b) catch return error.BadLiteral;
                for (b[0..n]) |c| try u.unit(c);
            },
            2 => if (x < 0x10000) try u.unit(x) else {
                try u.unit(0xd800 + ((x - 0x10000) >> 10));
                try u.unit(0xdc00 + ((x - 0x10000) & 0x3ff));
            },
            else => try u.unit(x),
        }
    }
};

/// Appends the units of a literal's body to `u`, little endian, without the final zero.
pub fn decode(body: []const u8, raw: bool, u: *Units) Error!void {
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c != '\\' or raw) {
            if (u.size == 1 or c < 0x80) {
                try u.unit(c);
                i += 1;
                continue;
            }
            const n = std.unicode.utf8ByteSequenceLength(c) catch return error.BadLiteral;
            if (i + n > body.len) return error.BadLiteral;
            try u.code(std.unicode.utf8Decode(body[i..][0..n]) catch return error.BadLiteral);
            i += n;
            continue;
        }
        i += 1;
        if (i == body.len) return error.BadLiteral;
        const e = body[i];
        i += 1;
        switch (e) {
            'n' => try u.unit('\n'),
            't' => try u.unit('\t'),
            'r' => try u.unit('\r'),
            'a' => try u.unit(7),
            'b' => try u.unit(8),
            'f' => try u.unit(12),
            'v' => try u.unit(11),
            'e', 'E' => try u.unit(27),
            '\\', '\'', '"', '?' => try u.unit(e),
            '0'...'7' => {
                var x: u32 = e - '0';
                for (0..2) |_| if (i < body.len and body[i] >= '0' and body[i] <= '7') {
                    x = x * 8 + (body[i] - '0');
                    i += 1;
                };
                try u.unit(try fits(x, u.size));
            },
            'x' => try u.unit(try fits(try digits(body, &i, 16, 0), u.size)),
            'o' => {
                if (i == body.len or body[i] != '{') return error.BadLiteral;
                try u.unit(try fits(try digits(body, &i, 8, 0), u.size));
            },
            'u' => try u.code(try digits(body, &i, 16, 4)),
            'U' => try u.code(try digits(body, &i, 16, 8)),
            // `\d`: only the character itself. The rest of a longer one follows as it is.
            else => {
                u.odd = true;
                if (e < 0x80) try u.unit(e) else i -= 1;
            },
        }
    }
}

fn fits(x: u32, size: u32) Error!u32 {
    if (size < 4 and (x >> @intCast(8 * size)) != 0) return error.TooLarge;
    return x;
}

/// Digits at `i`: `count` of them (0: as many as there are), or any number in braces.
fn digits(body: []const u8, i: *usize, base: u8, count: usize) Error!u32 {
    var x: u32 = 0;
    var n: usize = 0;
    const braces = i.* < body.len and body[i.*] == '{';
    if (braces) i.* += 1;
    while (i.* < body.len and (braces or count == 0 or n < count)) : (i.* += 1) {
        const d = std.fmt.charToDigit(body[i.*], base) catch break;
        if (x >= 1 << 28) return error.TooLarge;
        x = x * base + d;
        n += 1;
    }
    if (n == 0) return error.BadLiteral;
    if (braces) {
        if (i.* == body.len or body[i.*] != '}') return error.BadLiteral;
        i.* += 1;
    } else if (count != 0 and n != count) return error.BadLiteral;
    return x;
}

/// The value of a character literal's body; `multi` says that it has more than one character
/// (then an int, for plain literals only).
/// `odd`: see `Units`.
pub fn character(t: Text, wchar: u32, multi: *bool, odd: *bool) Error!u32 {
    var buf: [32]u8 = undefined;
    var u: Units = .{ .out = &buf, .size = unitSize(t.encoding, wchar) };
    try decode(t.body, false, &u);
    odd.* = u.odd;
    multi.* = false;
    if (u.len == u.size) {
        var x: u32 = 0;
        for (buf[0..u.len], 0..) |c, k| x |= @as(u32, c) << @intCast(8 * k);
        return x;
    }
    if (t.encoding != .char or u.len == 0 or u.len > 4) return error.BadLiteral;
    multi.* = true;
    var x: u32 = 0;
    for (buf[0..u.len]) |c| x = (x << 8) | c;
    return x;
}

test "numbers" {
    const n = try number("0x1'FFull", 80);
    try std.testing.expect(n.int == 0x1ff and n.unsigned and n.rank == .ll and !n.decimal);
    try std.testing.expectEqual(@as(u128, 8), (try number("010", 80)).int);
    try std.testing.expectEqual(@as(u128, 0), (try number("0", 80)).int);
    try std.testing.expectEqual(@as(u128, 5), (try number("0b101", 80)).int);
    try std.testing.expectError(error.BadLiteral, number("08", 80));
    try std.testing.expectError(error.BadLiteral, number("0x", 80));
    try std.testing.expectError(error.BadLiteral, number("1lL", 80));
    try std.testing.expectEqual(@as(f128, 1.5), (try number("1.5", 80)).real);
    try std.testing.expectEqual(@as(f128, 0.5), (try number(".5f", 80)).real);
    try std.testing.expectEqual(@as(f128, 0.25), (try number("0x1p-2", 80)).real);
    try std.testing.expectEqual(@as(f128, 3), (try number("3.", 80)).real);
    try std.testing.expectEqual(@as(f128, 9.5), (try number("09.5", 80)).real);
    try std.testing.expectEqual(@as(f128, @as(f32, 0.1)), (try number("0.1f", 80)).real);
    const u = try number("12_km", 80);
    try std.testing.expect(u.int == 12 and !u.float);
    try std.testing.expectEqualStrings("_km", u.suffix);
    try std.testing.expectEqualStrings("min", (try number("5min", 80)).suffix);
    try std.testing.expectEqual(~@as(u128, 0) >> 64, (try number("18446744073709551615", 80)).int);
}

test "strings" {
    var buf: [64]u8 = undefined;
    var u: Units = .{ .out = &buf, .size = 1 };
    var t = try split("u8R\"ab(x\\n)ab\"_s");
    try std.testing.expectEqualStrings("x\\n", t.body);
    try std.testing.expectEqualStrings("_s", t.suffix);
    try std.testing.expect(t.raw and t.encoding == .utf8);
    t = try split("\"a\\x41\\101\\0\\u00e9\\n\"");
    try decode(t.body, t.raw, &u);
    try std.testing.expectEqualStrings("aAA\x00\xc3\xa9\n", buf[0..u.len]);
    u = .{ .out = &buf, .size = 2 };
    try decode("\\U0001F600", false, &u);
    try std.testing.expectEqualSlices(u8, &.{ 0x3d, 0xd8, 0x00, 0xde }, buf[0..u.len]);
    try std.testing.expect(!u.odd);
    u = .{ .out = &buf, .size = 1 };
    try decode("\\q", false, &u);
    try std.testing.expect(u.odd);
    try std.testing.expectEqualStrings("q", buf[0..u.len]);
    try std.testing.expectError(error.BadLiteral, decode("\\x", false, &u));
    var multi = false;
    var odd = false;
    try std.testing.expectEqual(@as(u32, 'a'), try character(try split("'a'"), 4, &multi, &odd));
    try std.testing.expectEqual(@as(u32, '\''), try character(try split("'\\''"), 4, &multi, &odd));
    try std.testing.expectEqual(@as(u32, 0x6162), try character(try split("'ab'"), 4, &multi, &odd));
    try std.testing.expect(multi);
    try std.testing.expectEqual(@as(u32, 0x20ac), try character(try split("L'\u{20ac}'"), 4, &multi, &odd));
    try std.testing.expectError(error.TooLarge, character(try split("'\\x100'"), 4, &multi, &odd));
}
