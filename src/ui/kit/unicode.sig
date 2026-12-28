//! What the kit's text needs to know about characters: UTF-8 decoding that
//! never loses a byte, user-perceived characters (UAX #29, simplified),
//! emoji presentation, where a line may break (UAX #14, simplified) and how
//! Arabic letters join. Pure functions, no state.

const std = @import("std");
const tables = @import("unicode_tables.sig");

pub const REPLACEMENT: u32 = 0xFFFD;

pub const Decoded = struct { cp: u32, len: u8 };

/// The character at `i` (i < s.len). A byte that is not valid UTF-8 is one
/// U+FFFD, so broken text still shows, and every byte belongs to something.
pub fn decode(s: []const u8, i: usize) Decoded {
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const bad = Decoded{ .cp = REPLACEMENT, .len = 1 };
    const len: u8 = if (b0 >= 0xC2 and b0 <= 0xDF) 2 else if (b0 & 0xF0 == 0xE0) 3 else if (b0 >= 0xF0 and b0 <= 0xF4) 4 else return bad;
    if (s.len - i < len) return bad;
    var cp: u32 = b0 & (@as(u8, 0x7F) >> @intCast(len));
    for (s[i + 1 ..][0 .. len - 1]) |b| {
        if (b & 0xC0 != 0x80) return bad;
        cp = (cp << 6) | (b & 0x3F);
    }
    const least: u32 = switch (len) {
        2 => 0x80,
        3 => 0x800,
        else => 0x10000,
    };
    if (cp < least or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return bad;
    return .{ .cp = cp, .len = len };
}

/// Encode `cp` into `out`; returns its length.
pub fn encode(cp: u32, out: *[4]u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return encode(REPLACEMENT, out);
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

// ── Classes ─────────────────────────────────────────────────────────────────

pub const Combining = enum { none, mark, spacing };

/// Whether `cp` sits on the character before it.
pub fn combining(cp: u32) Combining {
    if (cp < 0x300) return .none;
    var lo: usize = 0;
    var hi: usize = tables.combining.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = tables.combining[mid];
        if (cp < r.a) hi = mid else if (cp > r.b) lo = mid + 1 else return if (r.spacing) .spacing else .mark;
    }
    return .none;
}

pub const ZWJ: u32 = 0x200D;
pub const VS_TEXT: u32 = 0xFE0E;
pub const VS_EMOJI: u32 = 0xFE0F;

pub fn isRegional(cp: u32) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

pub fn isSkinTone(cp: u32) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

/// Characters that only steer the text around them and are never drawn:
/// joiners, direction marks, variation selectors, soft hyphen, tags.
pub fn isInvisible(cp: u32) bool {
    return switch (cp) {
        0x00AD, 0x034F, 0x061C, 0x180B...0x180F, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F, 0xFE00...0xFE0F, 0xFEFF, 0xE0001, 0xE0020...0xE007F, 0xE0100...0xE01EF => true,
        '\n', '\r', 0x0B, 0x0C, 0x85 => true,
        else => false,
    };
}

/// Blank characters, and their width in ems (0: as the font says).
pub fn blankWidth(cp: u32) ?f32 {
    return switch (cp) {
        ' ', 0xA0 => 0,
        0x2000, 0x2002 => 0.5,
        0x2001, 0x2003, 0x3000 => 1,
        0x2004 => 0.333,
        0x2005, 0x205F => 0.25,
        0x2006, 0x202F => 0.17,
        0x2007 => 0.56,
        0x2008, 0x2009 => 0.2,
        0x200A => 0.1,
        0x1680 => 0.5,
        else => null,
    };
}

/// Shown as a colour emoji without being asked (Emoji_Presentation).
pub fn isEmoji(cp: u32) bool {
    if (cp < 0x231A) return false;
    return switch (cp) {
        0x231A, 0x231B, 0x23E9...0x23EC, 0x23F0, 0x23F3, 0x25FD, 0x25FE, 0x2614, 0x2615, 0x2648...0x2653 => true,
        0x267F, 0x2693, 0x26A1, 0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26D4, 0x26EA => true,
        0x26F2, 0x26F3, 0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A, 0x270B, 0x2728, 0x274C, 0x274E, 0x2753...0x2755 => true,
        0x2757, 0x2795...0x2797, 0x27B0, 0x27BF, 0x2B1B, 0x2B1C, 0x2B50, 0x2B55 => true,
        0x1F004, 0x1F0CF, 0x1F18E, 0x1F191...0x1F19A, 0x1F1E6...0x1F1FF, 0x1F201, 0x1F21A, 0x1F22F => true,
        0x1F232...0x1F236, 0x1F238...0x1F23A, 0x1F250, 0x1F251, 0x1F300...0x1F320, 0x1F32D...0x1F335 => true,
        0x1F337...0x1F37C, 0x1F37E...0x1F393, 0x1F3A0...0x1F3CA, 0x1F3CF...0x1F3D3, 0x1F3E0...0x1F3F0 => true,
        0x1F3F4, 0x1F3F8...0x1F43E, 0x1F440, 0x1F442...0x1F4FC, 0x1F4FF...0x1F53D, 0x1F54B...0x1F54E => true,
        0x1F550...0x1F567, 0x1F57A, 0x1F595, 0x1F596, 0x1F5A4, 0x1F5FB...0x1F64F, 0x1F680...0x1F6C5 => true,
        0x1F6CC, 0x1F6D0...0x1F6D2, 0x1F6D5...0x1F6D7, 0x1F6DC...0x1F6DF, 0x1F6EB, 0x1F6EC, 0x1F6F4...0x1F6FC => true,
        0x1F7E0...0x1F7EB, 0x1F7F0, 0x1F90C...0x1F93A, 0x1F93C...0x1F945, 0x1F947...0x1F9FF, 0x1FA70...0x1FAFF => true,
        else => false,
    };
}

/// Could be part of a joined emoji (Extended_Pictographic, roughly).
pub fn isPictographic(cp: u32) bool {
    return (cp >= 0x1F000 and cp <= 0x1FAFF and !isRegional(cp)) or (cp >= 0x2190 and cp <= 0x2BFF) or
        cp == 0xA9 or cp == 0xAE or cp == 0x203C or cp == 0x2049 or cp == 0x2122 or cp == 0x2139 or
        cp == 0x3030 or cp == 0x303D or cp == 0x3297 or cp == 0x3299;
}

// ── User-perceived characters ───────────────────────────────────────────────

/// Whether nothing may come between `a` and `b`. `regionals` counts the
/// regional indicators up to and including `a`.
fn joined(a: u32, b: u32, regionals: usize) bool {
    if (a == '\r' and b == '\n') return true;
    if (a < 0x20 or a == 0x7F or b < 0x20) return false;
    if (b < 0x300) return false;
    if (b == ZWJ or b == 0x200C or (isSkinTone(b) and isPictographic(a))) return true;
    if (combining(b) != .none) return true;
    if (b >= 0xE0020 and b <= 0xE007F) return true;
    if (a == ZWJ and isPictographic(b)) return true;
    if (isRegional(a) and isRegional(b)) return regionals % 2 == 1;
    return hangulJoined(a, b);
}

fn hangulJoined(a: u32, b: u32) bool {
    if (b < 0x1100 or b > 0x11FF) return false;
    const vowel = b >= 0x1160 and b <= 0x11A7;
    const tail = b >= 0x11A8;
    if (a >= 0x1100 and a <= 0x115F) return !tail;
    if (a >= 0x1160 and a <= 0x11A7) return vowel or tail;
    if (a >= 0x11A8 and a <= 0x11FF) return tail;
    if (a >= 0xAC00 and a <= 0xD7A3) return tail or (vowel and (a - 0xAC00) % 28 == 0);
    return false;
}

/// The end of the character that starts at `i` (a byte offset; s.len at the end).
pub fn next(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    var d = decode(s, i);
    var at = i + d.len;
    var regionals: usize = @intFromBool(isRegional(d.cp));
    while (at < s.len) {
        const n = decode(s, at);
        if (!joined(d.cp, n.cp, regionals)) break;
        regionals += @intFromBool(isRegional(n.cp));
        d = n;
        at += n.len;
    }
    return at;
}

/// The start of the character that ends at (or holds) byte `i`.
pub fn prev(s: []const u8, i: usize) usize {
    if (i == 0) return 0;
    const to = @min(i, s.len);
    // Go back to a place where a character surely starts, then forward.
    var from = to;
    var steps: usize = 0;
    while (from > 0) {
        from -= 1;
        while (from > 0 and s[from] & 0xC0 == 0x80) from -= 1;
        steps += 1;
        const cp = decode(s, from).cp;
        if (from == 0) break;
        const plain = cp < 0x300 or (combining(cp) == .none and !isPictographic(cp) and !isRegional(cp) and cp != ZWJ and cp != 0x200C and !(cp >= 0xE0020 and cp <= 0xE007F) and !(cp >= 0x1100 and cp <= 0x11FF));
        if (plain and cp != '\n') break;
        if (steps > 64 and cp != ZWJ and combining(cp) == .none) break;
    }
    var at = from;
    while (true) {
        const e = next(s, at);
        if (e >= to) return at;
        at = e;
    }
}

const WordClass = enum { blank, word, other };

fn wordClass(cp: u32) WordClass {
    if (cp <= ' ' or cp == 0xA0 or cp == 0x3000 or (cp >= 0x2000 and cp <= 0x200A)) return .blank;
    if (cp < 0x80) return if (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_') .word else .other;
    if (cp < 0xC0) return if (cp == 0xAA or cp == 0xB5 or cp == 0xBA) .word else .other;
    if (cp == 0xD7 or cp == 0xF7 or (cp >= 0x2010 and cp <= 0x2BFF) or (cp >= 0x3001 and cp <= 0x3020) or (cp >= 0x1F000 and cp <= 0x1FAFF)) return .other;
    if (cp >= 0xFF01 and cp <= 0xFF0F) return .other;
    return .word;
}

/// The word (or run of blanks, or of punctuation) around byte `i`: what a
/// double click selects.
pub fn wordAt(s: []const u8, i: usize) [2]usize {
    if (s.len == 0) return .{ 0, 0 };
    var a = if (i >= s.len) prev(s, s.len) else i;
    while (a > 0 and s[a] & 0xC0 == 0x80) a -= 1;
    const class = wordClass(decode(s, a).cp);
    var b = next(s, a);
    while (b < s.len and wordClass(decode(s, b).cp) == class and s[b] != '\n') b = next(s, b);
    while (a > 0) {
        const p = prev(s, a);
        if (wordClass(decode(s, p).cp) != class or s[p] == '\n') break;
        a = p;
    }
    return .{ a, b };
}

/// Ctrl+Right: past the word at `i` and the blanks after it.
pub fn wordRight(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    var at = wordAt(s, i)[1];
    while (at < s.len and s[at] != '\n' and wordClass(decode(s, at).cp) == .blank) at = next(s, at);
    return at;
}

/// Ctrl+Left: to the start of the word before `i`.
pub fn wordLeft(s: []const u8, i: usize) usize {
    var at = @min(i, s.len);
    while (at > 0) {
        const p = prev(s, at);
        if (wordClass(decode(s, p).cp) != .blank) return wordAt(s, p)[0];
        at = p;
    }
    return 0;
}

// ── Line breaks ─────────────────────────────────────────────────────────────

fn ideographic(cp: u32) bool {
    return (cp >= 0x2E80 and cp <= 0xA4CF) or (cp >= 0xAC00 and cp <= 0xD7A3) or (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFF01 and cp <= 0xFF9F) or (cp >= 0x20000 and cp <= 0x3FFFF) or isEmoji(cp);
}

/// Never at the start of a line.
fn closes(cp: u32) bool {
    return switch (cp) {
        ')', ']', '}', '!', '?', ',', '.', ';', ':', '%', 0xBB, 0x2019, 0x201D, 0x2026, 0x203A => true,
        0x3001, 0x3002, 0x3005, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0x3015, 0x3017, 0x301C, 0x30FB...0x30FE => true,
        0x3041, 0x3043, 0x3045, 0x3047, 0x3049, 0x3063, 0x3083, 0x3085, 0x3087, 0x308E, 0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, 0x30C3, 0x30E3, 0x30E5, 0x30E7, 0x30EE => true,
        0xFF01, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF3D, 0xFF5D, 0xFF61, 0xFF63, 0xFF64 => true,
        else => false,
    };
}

/// Never at the end of a line.
fn opens(cp: u32) bool {
    return switch (cp) {
        '(', '[', '{', 0xAB, 0x2018, 0x201C, 0x2039, 0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0xFF08, 0xFF3B, 0xFF5B, 0xFF62 => true,
        else => false,
    };
}

/// Whether a line may break between `a` (the last code point of a
/// character) and `b` (the first of the next one). Spaces stay with the
/// line they end.
pub fn breakable(a: u32, b: u32) bool {
    if (b == ' ' or b == '\t' or b == 0xA0 or a == 0xA0 or a == 0x202F or b == 0x202F or a == 0x2060 or b == 0x2060) return false;
    if (a == ' ' or a == '\t' or a == 0x200B or a == 0xAD or (a >= 0x2000 and a <= 0x200A and a != 0x2007) or a == 0x3000) return true;
    if (closes(b)) return false;
    if (opens(a)) return false;
    if (a == '-' or a == 0x2010 or a == 0x2013) return !(b >= '0' and b <= '9') and b != '-' and b != '>';
    if (a == 0x2014 or b == 0x2014) return true;
    if (a == '/' or a == '\\' or a == '&' or a == '|') return std.ascii.isAlphabetic(if (b < 0x80) @intCast(b) else 'a');
    return ideographic(a) or ideographic(b);
}

// ── Arabic joining ──────────────────────────────────────────────────────────

/// Joining_Type: not at all, to the letter before (right) only, to both
/// sides, joins without a shape of its own, or looked through.
pub const Joining = enum { none, right, dual, cause, transparent };

pub fn joining(cp: u32) Joining {
    if (cp == ZWJ) return .cause;
    if (cp < 0x0600 or cp > 0x08FF) return .none;
    if (combining(cp) != .none) return .transparent;
    return switch (cp) {
        0x0640, 0x07FA => .cause,
        0x0622...0x0625, 0x0627, 0x0629, 0x062F...0x0632, 0x0648, 0x0671...0x0673, 0x0675...0x0677, 0x0688...0x0699 => .right,
        0x06C0, 0x06C3...0x06CB, 0x06CD, 0x06CF, 0x06D2, 0x06D3, 0x06D5, 0x06EE, 0x06EF => .right,
        0x0759...0x075B, 0x076B, 0x076C, 0x0771, 0x0773, 0x0774, 0x0778, 0x0779 => .right,
        0x0620, 0x0626, 0x0628, 0x062A...0x062E, 0x0633...0x063F, 0x0641...0x0647, 0x0649, 0x064A, 0x066E, 0x066F => .dual,
        0x0678...0x0687, 0x069A...0x06BF, 0x06C1, 0x06C2, 0x06CC, 0x06CE, 0x06D0, 0x06D1, 0x06FA...0x06FC, 0x06FF => .dual,
        0x0750...0x0758, 0x075C...0x076A, 0x076D...0x0770, 0x0772, 0x0775...0x0777, 0x077A...0x077F => .dual,
        else => .none,
    };
}

/// Whether a run needs joining: Arabic letters.
pub fn isArabic(cp: u32) bool {
    return (cp >= 0x0600 and cp <= 0x06FF and !(cp >= 0x0660 and cp <= 0x0669) and !(cp >= 0x06F0 and cp <= 0x06F9) and cp != 0x060C and cp != 0x061B and cp != 0x061F) or (cp >= 0x0750 and cp <= 0x077F) or (cp >= 0x08A0 and cp <= 0x08FF);
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "decode: every byte belongs to something, broken UTF-8 is U+FFFD" {
    try testing.expectEqual(Decoded{ .cp = 0x20AC, .len = 3 }, decode("€", 0));
    try testing.expectEqual(Decoded{ .cp = 0x1F600, .len = 4 }, decode("😀", 0));
    for ([_][]const u8{ "\xFF", "\xC0\x80", "\xED\xA0\x80", "\xE2\x82", "\x80", "\xF5\x80\x80\x80", "\xC3(" }) |bad| {
        try testing.expectEqual(Decoded{ .cp = REPLACEMENT, .len = 1 }, decode(bad, 0));
    }
    var buf: [4]u8 = undefined;
    for ([_]u32{ 'a', 0x5D0, 0x20AC, 0x1F600, 0x10FFFF }) |cp| {
        const n = encode(cp, &buf);
        try testing.expectEqual(Decoded{ .cp = cp, .len = @intCast(n) }, decode(buf[0..n], 0));
    }
}

fn expectParts(s: []const u8, parts: []const []const u8) !void {
    var at: usize = 0;
    for (parts) |p| {
        const e = next(s, at);
        try testing.expectEqualStrings(p, s[at..e]);
        try testing.expectEqual(at, prev(s, e));
        at = e;
    }
    try testing.expectEqual(s.len, at);
}

test "characters: marks, emoji sequences, flags, keycaps, Hangul" {
    try expectParts("ab", &.{ "a", "b" });
    try expectParts("e\u{301}x", &.{ "e\u{301}", "x" });
    try expectParts("\u{05E9}\u{05C1}\u{05B8}\u{05DC}", &.{ "\u{05E9}\u{05C1}\u{05B8}", "\u{05DC}" });
    try expectParts("a👩‍👩‍👧‍👦b", &.{ "a", "👩‍👩‍👧‍👦", "b" });
    try expectParts("👍🏽👍", &.{ "👍🏽", "👍" });
    try expectParts("🇮🇱🇫🇷", &.{ "🇮🇱", "🇫🇷" });
    try expectParts("1️⃣2", &.{ "1️⃣", "2" });
    try expectParts("❤️ok", &.{ "❤️", "o", "k" });
    try expectParts("\u{1112}\u{1161}\u{11AB}\u{1100}", &.{ "\u{1112}\u{1161}\u{11AB}", "\u{1100}" });
    try expectParts("a\r\nb", &.{ "a", "\r\n", "b" });
    try expectParts("🏴\u{E0067}\u{E0062}\u{E007F}.", &.{ "🏴\u{E0067}\u{E0062}\u{E007F}", "." });
}

test "words" {
    const s = "hello, שלום_1 world";
    try testing.expectEqualStrings("hello", s[wordAt(s, 2)[0]..wordAt(s, 2)[1]]);
    const he = std.mem.indexOf(u8, s, "ו").?;
    try testing.expectEqualStrings("שלום_1", s[wordAt(s, he)[0]..wordAt(s, he)[1]]);
    try testing.expectEqual(@as(usize, 5), wordRight(s, 0));
    try testing.expectEqual(@as(usize, 7), wordRight(s, 5));
    try testing.expectEqual(s.len - 5, wordLeft(s, s.len));
    try testing.expectEqual(@as(usize, 7), wordLeft(s, s.len - 5));
    try testing.expectEqual([2]usize{ 0, 0 }, wordAt("", 0));
}

test "line breaks" {
    try testing.expect(breakable(' ', 'a') and !breakable('a', ' ') and !breakable('a', 'b'));
    try testing.expect(breakable('-', 'b') and !breakable('-', '5'));
    try testing.expect(breakable(0x4E2D, 0x6587) and !breakable(0x4E2D, 0x3002) and !breakable(0x300C, 0x4E2D));
    try testing.expect(!breakable('a', 0xA0) and !breakable(0xA0, 'a'));
}

test "joining types" {
    try testing.expectEqual(Joining.dual, joining(0x0628));
    try testing.expectEqual(Joining.right, joining(0x0627));
    try testing.expectEqual(Joining.none, joining(0x0621));
    try testing.expectEqual(Joining.transparent, joining(0x064E));
    try testing.expectEqual(Joining.cause, joining(0x0640));
}
