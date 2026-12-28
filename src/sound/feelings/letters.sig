//! Text to token numbers for ZONOS3-Mini by its "tokenizer.json" (Apache-2.0,
//! Zyphra): byte pairs as GPT-2 joins them, but the pieces may hold several
//! words, so that a token can reach over a blank. Only numbers (three digits
//! at a time), rows of signs, and blanks that no word follows stand alone.
//!
//! The file's own cut, where all between two matches is one piece:
//!   \p{N}{1,3}| ?[^\s\p{L}\p{N}]{2,}[\r\n/]*| +(?!\S)
//! and before it every stretch of blanks with something else than " " in it,
//! such as a line end, becomes one " ".
const std = @import("std");
const unicode = @import("unicode");
const Words = @import("../music/words.sig").Words;

pub const count = 8196;
/// Before and behind each text.
pub const start = 2;
pub const end = 3;
/// Bytes of a text that is spoken at once.
pub const max_text = 1024;

pub const Letters = struct {
    words: Words,
    plain: [2 * max_text]u8,
    clean: [2 * max_text]u8,

    pub fn open(self: *Letters, file: []const u8) @import("../music/words.sig").Error!void {
        try self.words.read(file, count);
        for (self.words.bytes) |id| if (id >= count) return error.BadTokenizer;
    }
    /// With the marks before and behind.
    pub fn encode(self: *Letters, text: []const u8, out: []u32) error{ TooLong, NotText }![]u32 {
        if (!std.unicode.utf8ValidateSlice(text)) return error.NotText;
        if (text.len > max_text or out.len < 2) return error.TooLong;
        const long = unicode.normalize(text, .nfc, &self.plain) orelse return error.TooLong;
        const all = blanks(self.plain[0..long], &self.clean);
        out[0] = start;
        var n: usize = 1;
        var from: usize = 0;
        while (from < all.len) {
            const to = from + pieceLength(all[from..]);
            var at = from;
            while (at < to) {
                const some = all[at..@min(to, at + max_text)];
                n += try self.words.piece(some, out[n .. out.len - 1]);
                at += some.len;
            }
            from = to;
        }
        out[n] = end;
        return out[0 .. n + 1];
    }
};

const Sort = enum { letter, number, space, other };
fn sortAt(text: []const u8, at: usize) struct { Sort, usize } {
    var next = at;
    const c = unicode.decode(text, &next);
    return .{ switch (unicode.generalCategory(c)) {
        .Lu, .Ll, .Lt, .Lm, .Lo => .letter,
        .Nd, .Nl, .No => .number,
        else => if (unicode.isWhiteSpace(c)) .space else .other,
    }, next };
}

/// Stretches of blanks with a line end or another blank than " " in them
/// become one " ".
fn blanks(text: []const u8, out: []u8) []u8 {
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        var to = at;
        var others = false;
        while (to < text.len) {
            const sort, const next = sortAt(text, to);
            if (sort != .space) break;
            others = others or text[to] != ' ';
            to = next;
        }
        if (to == at) {
            to = sortAt(text, at)[1];
            @memcpy(out[n..][0 .. to - at], text[at..to]);
            n += to - at;
        } else if (others) {
            out[n] = ' ';
            n += 1;
        } else {
            @memcpy(out[n..][0 .. to - at], text[at..to]);
            n += to - at;
        }
        at = to;
    }
    return out[0..n];
}

/// The first piece of a text: a match of the pattern if one begins it, else
/// all before the next match.
fn pieceLength(text: []const u8) usize {
    const first = match(text);
    if (first != 0) return first;
    var at: usize = 0;
    while (at < text.len) {
        at = sortAt(text, at)[1];
        if (at < text.len and match(text[at..]) != 0) break;
    }
    return at;
}
/// How long the pattern's match at the beginning is; 0: none.
fn match(text: []const u8) usize {
    const sort, const after = sortAt(text, 0);
    if (sort == .number) {
        var at = after;
        for (0..2) |_| {
            if (at == text.len) break;
            const more, const next = sortAt(text, at);
            if (more != .number) break;
            at = next;
        }
        return at;
    }
    const blank = text[0] == ' ';
    if (blank or sort == .other) {
        var at: usize = if (blank) 1 else 0;
        var signs: usize = 0;
        while (at < text.len) : (signs += 1) {
            const more, const next = sortAt(text, at);
            if (more != .other) break;
            at = next;
        }
        if (signs >= 2) {
            while (at < text.len and (text[at] == '\r' or text[at] == '\n' or text[at] == '/')) at += 1;
            return at;
        }
    }
    if (!blank) return 0;
    var to: usize = 1;
    while (to < text.len and text[to] == ' ') to += 1;
    if (to == text.len or sortAt(text, to)[0] == .space) return to;
    // The last one belongs to what follows.
    return to - 1;
}

test "feelings letters: pieces reach over blanks" {
    const t = std.testing;
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "one word, and more", &.{"one word, and more"} },
        .{ "in 2026 it", &.{ "in ", "202", "6", " it" } },
        .{ "what?! yes", &.{ "what", "?!", " yes" } },
        .{ "a ...b", &.{ "a", " ...", "b" } },
        .{ "a   b  ", &.{ "a", "  ", " b", "  " } },
        .{ "\u{5e9}\u{5dc}\u{5d5}\u{5dd} 12", &.{ "\u{5e9}\u{5dc}\u{5d5}\u{5dd} ", "12" } },
        .{ "x//y", &.{ "x", "//", "y" } },
    };
    for (cases) |c| {
        var at: usize = 0;
        for (c[1]) |piece| {
            const n = pieceLength(c[0][at..]);
            try t.expectEqualStrings(piece, c[0][at..][0..n]);
            at += n;
        }
        try t.expectEqual(c[0].len, at);
    }
    var room: [64]u8 = undefined;
    try t.expectEqualStrings("a b  c d", blanks("a\nb  c \t d", &room));
}
