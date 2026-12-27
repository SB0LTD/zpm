//! Text to Whisper's tokens: byte pairs joined in the order in which the
//! vocabulary learnt them (paper "Neural Machine Translation of Rare Words
//! with Subword Units", 1508.07909). A token's number is its place in that
//! order, so the texts of the model file are all that is needed.
const std = @import("std");

const slots = 1 << 17;
const none = std.math.maxInt(u32);

/// About 512 KB: keep it static.
pub const Words = struct {
    texts: []const []const u8,
    /// Numbers of texts, by the text's hash.
    table: [slots]u32,

    pub fn init(self: *Words, texts: []const []const u8) void {
        std.debug.assert(texts.len <= slots / 2);
        self.texts = texts;
        @memset(&self.table, none);
        for (texts, 0..) |text, i| {
            if (text.len == 0) continue;
            const at = self.slot(text);
            if (self.table[at] == none) self.table[at] = @intCast(i);
        }
    }
    /// Where the text is, or would be.
    fn slot(self: *const Words, text: []const u8) usize {
        var at: usize = @intCast(std.hash.Wyhash.hash(0, text) % slots);
        while (self.table[at] != none and !std.mem.eql(u8, self.texts[self.table[at]], text)) at = (at + 1) % slots;
        return at;
    }
    fn number(self: *const Words, text: []const u8) u32 {
        return self.table[self.slot(text)];
    }

    /// The tokens of a text; what has no room is left out, and `cut` says so.
    pub fn encode(self: *const Words, text: []const u8, out: []u32) struct { tokens: []u32, cut: bool } {
        var n: usize = 0;
        var from: usize = 0;
        while (from < text.len) {
            const word = text[from..][0..wordLength(text[from..])];
            from += word.len;
            var some: [longest]u32 = undefined;
            const got = self.join(word, &some);
            if (n + got.len > out.len) return .{ .tokens = out[0..n], .cut = true };
            @memcpy(out[n..][0..got.len], got);
            n += got.len;
        }
        return .{ .tokens = out[0..n], .cut = false };
    }

    /// Bytes of a word at most; longer ones are taken in parts.
    const longest = 64;

    fn join(self: *const Words, word: []const u8, out: *[longest]u32) []const u32 {
        // Part i is word[ends[i]..ends[i + 1]].
        var ends: [longest + 1]usize = undefined;
        for (0..word.len + 1) |i| ends[i] = i;
        var n = word.len;
        while (n > 1) {
            var best: u32 = none;
            var at: usize = 0;
            for (0..n - 1) |i| {
                const x = self.number(word[ends[i]..ends[i + 2]]);
                if (x < best) {
                    best = x;
                    at = i;
                }
            }
            if (best == none) break;
            std.mem.copyForwards(usize, ends[at + 1 .. n], ends[at + 2 .. n + 1]);
            n -= 1;
        }
        var count: usize = 0;
        for (0..n) |i| {
            const x = self.number(word[ends[i]..ends[i + 1]]);
            // (every byte is a token in the real files)
            if (x == none) continue;
            out[count] = x;
            count += 1;
        }
        return out[0..count];
    }
};

const Kind = enum { space, letter, digit, other };
fn kindOf(c: u8) Kind {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c => .space,
        '0'...'9' => .digit,
        // Beyond ASCII all counts as letters: marks there may be joined to a
        // word that they would be split from, which costs a token or two.
        'a'...'z', 'A'...'Z', 0x80...0xff => .letter,
        else => .other,
    };
}

/// Bytes of the first word: letters, digits or marks, each with the space
/// before it; endings as 's by themselves; the rest is spaces, of which the
/// last one belongs to the next word.
fn wordLength(text: []const u8) usize {
    if (text[0] == '\'') for ([_][]const u8{ "'re", "'ve", "'ll", "'s", "'t", "'m", "'d" }) |end| {
        if (std.mem.startsWith(u8, text, end)) return end.len;
    };
    var n: usize = 0;
    if (kindOf(text[0]) == .space) {
        if (text[0] != ' ' or text.len == 1 or kindOf(text[1]) == .space) {
            while (n < text.len and kindOf(text[n]) == .space) n += 1;
            if (n < text.len and n > 1) n -= 1;
            return @min(n, Words.longest);
        }
        n = 1;
    }
    const kind = kindOf(text[n]);
    while (n < text.len and kindOf(text[n]) == kind) n += 1;
    return @min(n, Words.longest);
}

test "whisper: words to tokens, joined in the order they were learnt" {
    const S = struct {
        var words: Words = undefined;
        var single: [128][1]u8 = undefined;
        var texts: [140][]const u8 = undefined;
    };
    for (&S.single, S.texts[0..128], 0..) |*one, *to, i| {
        one[0] = @intCast(i);
        to.* = one;
    }
    // "ab" was learnt before "bc", so a b c is ab + c, and x b c is x + bc.
    for ([_][]const u8{ "ab", "bc", " a", " ab", "12", "'s", "  ", " x", "", "ab", "bcd", "  a" }, S.texts[128..]) |x, *to| to.* = x;
    S.words.init(&S.texts);
    var out: [8]u32 = undefined;
    const t = std.testing;
    try t.expectEqualSlices(u32, &.{ 128, 'c' }, S.words.encode("abc", &out).tokens);
    try t.expectEqualSlices(u32, &.{ 'x', 129 }, S.words.encode("xbc", &out).tokens);
    // " a" is number 130, "ab" 128: ab first, then " ab".
    try t.expectEqualSlices(u32, &.{ 131, 133 }, S.words.encode(" ab's", &out).tokens);
    try t.expectEqualSlices(u32, &.{ 'a', 132, '.' }, S.words.encode("a12.", &out).tokens);
    // Of three spaces the last belongs to the word.
    try t.expectEqualSlices(u32, &.{ 134, 135 }, S.words.encode("   x", &out).tokens);
    const cut = S.words.encode("a.b.c.d.e.", out[0..3]);
    try t.expect(cut.cut and cut.tokens.len == 3);
    try t.expectEqual(@as(usize, 0), S.words.encode("", &out).tokens.len);
}
