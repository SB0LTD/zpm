//! Bytes to UTF-8. Byte order marks and valid UTF-8 are certain; UTF-16
//! without a mark is recognised by its zero bytes; after that a set named by
//! the file or the user counts, and last a guess between the common Windows
//! sets, which the result says is a guess.
//!
//! Not supported: the multi-byte sets of China, Japan, Taiwan and Korea.
//! Text that looks like one of them is refused rather than misread.
const std = @import("std");
const t = @import("charset_tables.sig");

pub const Charset = enum {
    utf8,
    utf16le,
    utf16be,
    windows_1250,
    windows_1251,
    windows_1252,
    windows_1253,
    windows_1254,
    windows_1255,
    windows_1256,
    windows_1257,
    windows_1258,
    iso_8859_2,
    iso_8859_5,
    iso_8859_7,
    iso_8859_8,
    iso_8859_9,
    iso_8859_15,
    koi8_r,
    koi8_u,
    ibm437,
    ibm850,
    ibm862,
    ibm866,
    macintosh,

    fn table(c: Charset) *const [128]u16 {
        return switch (c) {
            .utf8, .utf16le, .utf16be => unreachable,
            .windows_1250 => &t.cp1250,
            .windows_1251 => &t.cp1251,
            .windows_1252 => &t.cp1252,
            .windows_1253 => &t.cp1253,
            .windows_1254 => &t.cp1254,
            .windows_1255 => &t.cp1255,
            .windows_1256 => &t.cp1256,
            .windows_1257 => &t.cp1257,
            .windows_1258 => &t.cp1258,
            .iso_8859_2 => &t.iso8859_2,
            .iso_8859_5 => &t.iso8859_5,
            .iso_8859_7 => &t.iso8859_7,
            .iso_8859_8 => &t.iso8859_8,
            .iso_8859_9 => &t.iso8859_9,
            .iso_8859_15 => &t.iso8859_15,
            .koi8_r => &t.koi8_r,
            .koi8_u => &t.koi8_u,
            .ibm437 => &t.cp437,
            .ibm850 => &t.cp850,
            .ibm862 => &t.cp862,
            .ibm866 => &t.cp866,
            .macintosh => &t.mac_roman,
        };
    }
};

pub const Error = error{
    /// Pictures, programs, databases.
    NotText,
    UnsupportedEncoding,
    TextFull,
};

pub const Result = struct {
    text: []const u8,
    charset: Charset,
    guessed: bool = false,
    /// Bytes that were no character; each is U+FFFD in the text.
    replaced: usize = 0,
};

/// The set with this name in HTML, XML or MIME; null when it is not known.
pub fn byName(name: []const u8) ?Charset {
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c)) continue;
        if (n == buf.len) return null;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    const names = .{
        .{ "utf8", Charset.utf8 },                .{ "utf16", Charset.utf16le },            .{ "utf16le", Charset.utf16le },
        .{ "utf16be", Charset.utf16be },          .{ "windows1250", Charset.windows_1250 }, .{ "cp1250", Charset.windows_1250 },
        .{ "windows1251", Charset.windows_1251 }, .{ "cp1251", Charset.windows_1251 },      .{ "windows1252", Charset.windows_1252 },
        .{ "cp1252", Charset.windows_1252 },      .{ "iso88591", Charset.windows_1252 },    .{ "latin1", Charset.windows_1252 },
        .{ "usascii", Charset.windows_1252 },     .{ "ascii", Charset.windows_1252 },       .{ "windows1253", Charset.windows_1253 },
        .{ "windows1254", Charset.windows_1254 }, .{ "windows1255", Charset.windows_1255 }, .{ "cp1255", Charset.windows_1255 },
        .{ "windows1256", Charset.windows_1256 }, .{ "windows1257", Charset.windows_1257 }, .{ "windows1258", Charset.windows_1258 },
        .{ "iso88592", Charset.iso_8859_2 },      .{ "latin2", Charset.iso_8859_2 },        .{ "iso88595", Charset.iso_8859_5 },
        .{ "iso88597", Charset.iso_8859_7 },      .{ "iso88598", Charset.iso_8859_8 },      .{ "iso88598i", Charset.iso_8859_8 },
        .{ "iso88599", Charset.iso_8859_9 },      .{ "iso885915", Charset.iso_8859_15 },    .{ "koi8r", Charset.koi8_r },
        .{ "koi8u", Charset.koi8_u },             .{ "ibm437", Charset.ibm437 },            .{ "cp437", Charset.ibm437 },
        .{ "ibm850", Charset.ibm850 },            .{ "cp850", Charset.ibm850 },             .{ "ibm862", Charset.ibm862 },
        .{ "cp862", Charset.ibm862 },             .{ "dos862", Charset.ibm862 },            .{ "ibm866", Charset.ibm866 },
        .{ "cp866", Charset.ibm866 },             .{ "macintosh", Charset.macintosh },
    };
    inline for (names) |x| if (std.mem.eql(u8, buf[0..n], x[0])) return x[1];
    return null;
}

/// `named` is what the file says about itself, `chosen` what the user said.
/// The text is a part of `bytes` when it is UTF-8 already, else in `out`.
pub fn decode(bytes: []const u8, named: ?Charset, chosen: ?Charset, out: []u8) Error!Result {
    if (chosen) |c| return convert(stripMark(bytes), c, out);
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) return convert(bytes[3..], .utf8, out);
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE\x00\x00") or std.mem.startsWith(u8, bytes, "\x00\x00\xFE\xFF")) return error.UnsupportedEncoding;
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) return convert(bytes[2..], .utf16le, out);
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) return convert(bytes[2..], .utf16be, out);
    const sample = bytes[0..@min(bytes.len, 64 * 1024)];
    var zero: [2]usize = .{ 0, 0 };
    var control: usize = 0;
    for (sample, 0..) |c, i| {
        if (c == 0) zero[i & 1] += 1;
        if (c < 32 and c != '\n' and c != '\r' and c != '\t' and c != 12 and c != 27) control += 1;
    }
    const zeros = zero[0] + zero[1];
    if ((control - zeros) * 50 > sample.len) return error.NotText;
    if (zeros > 0) {
        // Latin text in UTF-16 has a zero in most pairs, always on one side.
        if (zero[1] > sample.len / 8 and zero[0] * 20 < zero[1]) return convert(bytes, .utf16le, out);
        if (zero[0] > sample.len / 8 and zero[1] * 20 < zero[0]) return convert(bytes, .utf16be, out);
        return error.NotText;
    }
    if (std.unicode.utf8ValidateSlice(bytes)) return .{ .text = bytes, .charset = .utf8 };
    if (named) |c| if (c != .utf16le and c != .utf16be) return convert(bytes, c, out);
    const g = try guess(bytes);
    var r = try convert(bytes, g, out);
    r.guessed = true;
    return r;
}

fn stripMark(b: []const u8) []const u8 {
    for ([_][]const u8{ "\xEF\xBB\xBF", "\xFF\xFE", "\xFE\xFF" }) |m| if (std.mem.startsWith(u8, b, m)) return b[m.len..];
    return b;
}

fn guess(bytes: []const u8) error{UnsupportedEncoding}!Charset {
    var high: usize = 0;
    // High byte beside high byte, and beside an ASCII letter.
    var together: usize = 0;
    var alone: usize = 0;
    var class: [8]usize = @splat(0);
    var hebrew: usize = 0;
    var last: usize = 0;
    for (bytes, 0..) |c, i| {
        if (c < 0x80) continue;
        high += 1;
        class[(c >> 4) & 7] += 1;
        if (c >= 0xE0 and c <= 0xFA) hebrew += 1;
        if (c > 0xFA) last += 1;
        const before = if (i > 0) bytes[i - 1] else ' ';
        if (before >= 0x80) together += 1 else if (std.ascii.isAlphabetic(before)) alone += 1;
    }
    // Nearly all UTF-8 with a few bad bytes is damaged UTF-8.
    var i: usize = 0;
    var good: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (n > 1 and i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i..][0..n])) {
            good += n;
            i += n;
        } else i += 1;
    }
    if (good * 10 > high * 9) return .utf8;
    if (together <= alone) return .windows_1252;
    if ((hebrew + class[1] + class[2]) * 100 >= high * 97 and last * 50 < high and hebrew * 10 > high * 8) return .windows_1255;
    // Punctuation rows hold few bytes of an alphabet but many of a
    // multi-byte set.
    if ((class[0] + class[1] + class[2] + class[3]) * 6 > high) {
        // Hebrew of DOS: letters 0x80 to 0x9A and little else.
        if ((class[0] + class[1]) * 10 > high * 9) return .ibm862;
        return error.UnsupportedEncoding;
    }
    // Small letters are the more frequent ones: 0xE0 up in the Windows set,
    // 0xC0 up in KOI8.
    return if (class[4] + class[5] > class[6] + class[7]) .koi8_r else .windows_1251;
}

fn convert(bytes: []const u8, set: Charset, out: []u8) Error!Result {
    var w: Out = .{ .buf = out };
    var replaced: usize = 0;
    switch (set) {
        .utf8 => {
            if (std.unicode.utf8ValidateSlice(bytes)) return .{ .text = bytes, .charset = set };
            var i: usize = 0;
            while (i < bytes.len) {
                const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
                if (n > 0 and i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i..][0..n])) {
                    try w.bytes(bytes[i..][0..n]);
                    i += n;
                } else {
                    try w.cp(0xFFFD);
                    replaced += 1;
                    i += 1;
                }
            }
        },
        .utf16le, .utf16be => {
            const order: std.lang.Endian = if (set == .utf16le) .little else .big;
            var i: usize = 0;
            while (i + 1 < bytes.len) : (i += 2) {
                var u: u32 = std.mem.readInt(u16, bytes[i..][0..2], order);
                if (u >= 0xD800 and u < 0xE000) {
                    const lo: u32 = if (i + 3 < bytes.len) std.mem.readInt(u16, bytes[i + 2 ..][0..2], order) else 0;
                    if (u < 0xDC00 and lo >= 0xDC00 and lo < 0xE000) {
                        u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00);
                        i += 2;
                    } else {
                        u = 0xFFFD;
                        replaced += 1;
                    }
                }
                try w.cp(u);
            }
        },
        else => {
            const table = set.table();
            for (bytes) |c| {
                const cp = if (c < 0x80) c else table[c - 0x80];
                if (cp == 0 and c != 0) replaced += 1;
                try w.cp(if (cp == 0) 0xFFFD else cp);
            }
        },
    }
    return .{ .text = out[0..w.n], .charset = set, .replaced = replaced };
}

const Out = struct {
    buf: []u8,
    n: usize = 0,

    fn bytes(w: *Out, s: []const u8) error{TextFull}!void {
        if (s.len > w.buf.len - w.n) return error.TextFull;
        @memcpy(w.buf[w.n..][0..s.len], s);
        w.n += s.len;
    }
    fn cp(w: *Out, c: u32) error{TextFull}!void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(c), &b) catch unreachable;
        try w.bytes(b[0..n]);
    }
};

test "charset: marks, zero bytes, names and guesses" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("a\u{5d0}", (try decode("\xEF\xBB\xBFa\u{5d0}", null, null, &buf)).text);
    try testing.expectEqualStrings("a\u{5d0}\u{1F600}", (try decode("\xFF\xFEa\x00\xD0\x05\x3D\xD8\x00\xDE", null, null, &buf)).text);
    try testing.expectEqualStrings("hello", (try decode("\x00h\x00e\x00l\x00l\x00o", null, null, &buf)).text);
    // "shalom olam" in Hebrew, windows-1255.
    const he = try decode("\xF9\xEC\xE5\xED \xF2\xE5\xEC\xED!", null, null, &buf);
    try testing.expectEqual(Charset.windows_1255, he.charset);
    try testing.expect(he.guessed);
    try testing.expectEqualStrings("\u{5e9}\u{5dc}\u{5d5}\u{5dd} \u{5e2}\u{5d5}\u{5dc}\u{5dd}!", he.text);
    try testing.expectEqualStrings("caf\u{e9} na\u{ef}ve", (try decode("caf\xE9 na\xEFve", null, null, &buf)).text);
    try testing.expectEqual(Charset.windows_1251, (try decode("\xCF\xF0\xE8\xE2\xE5\xF2, \xEC\xE8\xF0", null, null, &buf)).charset);
    try testing.expectEqual(Charset.koi8_r, (try decode("\xF0\xD2\xC9\xD7\xC5\xD4, \xCD\xC9\xD2", null, null, &buf)).charset);
    const greek = try decode("\xE1\xE2\xE3", byName("Windows-1253"), null, &buf);
    try testing.expectEqualStrings("\u{3b1}\u{3b2}\u{3b3}", greek.text);
    try testing.expect(!greek.guessed);
    // GBK.
    try testing.expectError(error.UnsupportedEncoding, decode("\xC4\xE3\xBA\xC3\xA3\xAC\xCA\xC0\xBD\xE7\xB2\xBB\xB4\xED", null, null, &buf));
    try testing.expectError(error.NotText, decode("MZ\x90\x00\x03\x00\x00\x00\x04\x01\x02", null, null, &buf));
    const bad = try decode("\u{5d0}\u{5d1}\u{5d2}\u{5d3}\u{5d4}\u{5d5} ok \xFF", null, null, &buf);
    try testing.expectEqual(Charset.utf8, bad.charset);
    try testing.expectEqual(@as(usize, 1), bad.replaced);
    try testing.expectError(error.TextFull, decode("\xE9\xE9\xE9", null, .windows_1252, buf[0..4]));
}
