//! Words of any script for keyword search, folded so that what a person
//! types finds what is written: case, accents, Hebrew vowel points and final
//! letters, Arabic marks and alef forms, width and ligature forms.
//!
//! Hebrew abbreviations keep together (the mark inside is dropped). Codes
//! such as ERR_NV-5512 give their parts and the whole. A word split by a
//! hyphen at a line's end gives the whole word too. Chinese, Japanese and
//! Thai have no spaces: they give single characters and pairs.
const std = @import("std");
const unicode = @import("unicode");

pub const max_term = 96;

pub const Token = struct {
    /// Valid until the next call.
    term: []const u8,
    /// Where it stands in the text.
    start: usize,
    end: usize,
    /// One more form of words already given.
    derived: bool = false,
};

const Class = enum { letter, solo, mark, hebrew, other };

fn classOf(cp: u21) Class {
    switch (cp) {
        '0'...'9', 'a'...'z', 'A'...'Z' => return .letter,
        0...0x2F, 0x3A...0x40, 0x5B...0x60, 0x7B...0x9F => return .other,
        // Joins words in Hebrew, though it is no letter.
        0x5BE => return .other,
        0x5D0...0x5F2, 0xFB1D, 0xFB1F...0xFB28, 0xFB2A...0xFB4F => return .hebrew,
        0xE00...0xEFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF => return .solo,
        else => {},
    }
    const c = @tagName(unicode.generalCategory(cp));
    return switch (c[0]) {
        'L', 'l', 'N', 'n' => .letter,
        'M', 'm' => .mark,
        else => .other,
    };
}

fn joins(c: u8) bool {
    return switch (c) {
        '_', '-', '.', '/', ':', '@', '+', '#', '\\' => true,
        else => false,
    };
}

/// One character's folded form added to `out`; false when it is full.
fn fold(cp: u21, out: *Buffer) void {
    if (cp < 0x80) return out.byte(std.ascii.toLower(@intCast(cp)));
    var bytes: [4]u8 = undefined;
    const n = unicode.encode(cp, &bytes);
    var parts = unicode.Normalizer.init(bytes[0..n], .nfkd);
    while (parts.next()) |p| {
        // Accents and points; not the vowel signs of India's scripts.
        if (unicode.combiningClass(p) >= 10) continue;
        var low: [unicode.longest_case_mapping]u21 = undefined;
        for (unicode.caseMapping(p, .lower, &low)) |x| {
            if (unicode.combiningClass(x) >= 10) continue;
            const y: u21 = switch (x) {
                0x5DA => 0x5DB, // final kaf, mem, nun, pe, tsadi
                0x5DD => 0x5DE,
                0x5DF => 0x5E0,
                0x5E3 => 0x5E4,
                0x5E5 => 0x5E6,
                0x3C2 => 0x3C3, // final sigma
                0x649 => 0x64A, // alef maksura
                0x629 => 0x647, // ta marbuta
                0x640 => continue, // stretching
                0xDF => {
                    out.byte('s');
                    out.byte('s');
                    continue;
                },
                else => x,
            };
            var one: [4]u8 = undefined;
            for (one[0..unicode.encode(y, &one)]) |b| out.byte(b);
        }
    }
}

const Buffer = struct {
    b: [max_term + 1]u8 = undefined,
    n: usize = 0,

    fn byte(self: *Buffer, c: u8) void {
        if (self.n < self.b.len) {
            self.b[self.n] = c;
            self.n += 1;
        }
    }
    fn full(self: *const Buffer) bool {
        return self.n == self.b.len;
    }
    /// Long words are cut at a whole character: they still match themselves.
    fn text(self: *const Buffer) []const u8 {
        var n = @min(self.n, max_term);
        if (self.full()) while (n > 0 and self.b[n] & 0xC0 == 0x80) {
            n -= 1;
        };
        return self.b[0..n];
    }
};

pub const Tokens = struct {
    s: []const u8,
    i: usize = 0,
    word: Buffer = .{},
    /// The whole of a word with joints in it.
    whole: Buffer = .{},
    parts: usize = 0,
    whole_start: usize = 0,
    last_end: usize = 0,
    /// The word before ended in a hyphen at the end of a line.
    split: Buffer = .{},
    split_start: usize = 0,
    /// The character before, in scripts without spaces.
    before: ?struct { cp: u21, start: usize } = null,
    pending_pair: bool = false,
    pair: [2]u21 = undefined,
    pair_start: usize = 0,

    pub fn init(text: []const u8) Tokens {
        return .{ .s = text };
    }

    pub fn next(t: *Tokens) ?Token {
        if (t.pending_pair) {
            t.pending_pair = false;
            t.word.n = 0;
            fold(t.pair[0], &t.word);
            fold(t.pair[1], &t.word);
            return .{ .term = t.word.text(), .start = t.pair_start, .end = t.i, .derived = true };
        }
        if (t.split.n > 0 and t.parts == 1) {
            // Join the two halves of a divided word, once.
            for (t.word.text()) |c| t.split.byte(c);
            defer t.split.n = 0;
            if (!t.split.full()) return .{ .term = t.split.text(), .start = t.split_start, .end = t.last_end, .derived = true };
        }
        while (t.i < t.s.len) {
            const at = t.i;
            var next_at = at;
            const cp = unicode.decode(t.s, &next_at);
            const class = classOf(cp);
            switch (class) {
                .letter, .hebrew => {
                    t.before = null;
                    // A joint directly before makes this a further part.
                    const joined = (t.parts > 0 and at == t.last_end + 1 and joins(t.s[at - 1])) or
                        ((((t.parts > 0 and at == t.last_end + 1) and t.s[at - 1] == ',') and std.ascii.isDigit(t.s[at])) and std.ascii.isDigit(t.s[at - 2]));
                    if (!joined) {
                        if (t.finishWhole()) |w| return w;
                        t.whole.n = 0;
                        t.parts = 0;
                        t.whole_start = at;
                    } else t.whole.byte(t.s[at - 1]);
                    t.readWord();
                    t.parts += 1;
                    for (t.word.text()) |c| t.whole.byte(c);
                    t.last_end = t.i;
                    if (t.word.n == 0) continue;
                    // Divided at the end of a line?
                    if (t.parts == 1 and t.i + 1 < t.s.len and t.s[t.i] == '-' and (t.s[t.i + 1] == '\n' or t.s[t.i + 1] == '\r')) {
                        t.split = t.word;
                        t.split_start = at;
                        t.parts = 0;
                        // Give this half now, the whole with the other half.
                        return .{ .term = t.word.text(), .start = at, .end = t.i };
                    }
                    return .{ .term = t.word.text(), .start = at, .end = t.i };
                },
                .solo => {
                    if (t.finishWhole()) |w| return w;
                    t.parts = 0;
                    t.split.n = 0;
                    t.i = next_at;
                    if (t.before) |b| {
                        t.pair = .{ b.cp, cp };
                        t.pair_start = b.start;
                        t.pending_pair = true;
                    }
                    t.before = .{ .cp = cp, .start = at };
                    t.word.n = 0;
                    fold(cp, &t.word);
                    if (t.word.n == 0) {
                        t.pending_pair = false;
                        continue;
                    }
                    return .{ .term = t.word.text(), .start = at, .end = next_at };
                },
                .mark => t.i = next_at,
                .other => {
                    if (cp != '\n' and cp != '\r' and cp != '-' and cp != ' ') t.split.n = 0;
                    t.before = null;
                    t.i = next_at;
                },
            }
        }
        return t.finishWhole();
    }

    fn finishWhole(t: *Tokens) ?Token {
        defer t.parts = 0;
        if (t.parts < 2 or t.whole.full()) return null;
        return .{ .term = t.whole.text(), .start = t.whole_start, .end = t.last_end, .derived = true };
    }

    /// Letters and marks from `i` on, with the marks of abbreviation inside.
    fn readWord(t: *Tokens) void {
        t.word.n = 0;
        var hebrew = false;
        while (t.i < t.s.len) {
            var j = t.i;
            const cp = unicode.decode(t.s, &j);
            switch (classOf(cp)) {
                .letter, .hebrew => |c| {
                    hebrew = c == .hebrew;
                    fold(cp, &t.word);
                    t.i = j;
                },
                .mark => {
                    if (unicode.combiningClass(cp) < 10) fold(cp, &t.word);
                    t.i = j;
                },
                else => {
                    const quote = switch (cp) {
                        '\'', 0x2019, 0x5F3, 0x2BC => true,
                        '"', 0x201D, 0x5F4 => hebrew,
                        else => false,
                    };
                    if (!quote or j >= t.s.len) return;
                    var k = j;
                    const after = unicode.decode(t.s, &k);
                    const c = classOf(after);
                    if ((c == .hebrew) != hebrew or (c != .letter and c != .hebrew)) return;
                    if (!hebrew and (after == 's' or after == 'S')) {
                        // "Dana's" is about Dana.
                        var m = k;
                        const ends = k >= t.s.len or switch (classOf(unicode.decode(t.s, &m))) {
                            .letter, .hebrew, .mark => false,
                            else => true,
                        };
                        if (ends) {
                            t.i = k;
                            return;
                        }
                    }
                    t.i = j;
                },
            }
        }
    }
};

/// Letters that Hebrew writes onto the front of a word: and, the, in, as,
/// to, from, that. The usual combinations.
pub const hebrew_prefixes = [_][]const u8{
    "\u{5d5}",               "\u{5d4}",        "\u{5d1}",        "\u{5db}",        "\u{5dc}",        "\u{5de}",               "\u{5e9}",
    "\u{5d5}\u{5d4}",        "\u{5d5}\u{5d1}", "\u{5d5}\u{5db}", "\u{5d5}\u{5dc}", "\u{5d5}\u{5de}", "\u{5d5}\u{5e9}",        "\u{5e9}\u{5d4}",
    "\u{5e9}\u{5d1}",        "\u{5e9}\u{5dc}", "\u{5e9}\u{5de}", "\u{5de}\u{5d4}", "\u{5db}\u{5e9}", "\u{5dc}\u{5db}\u{5e9}", "\u{5d5}\u{5e9}\u{5d4}",
    "\u{5d5}\u{5db}\u{5e9}",
};

pub fn isHebrew(term: []const u8) bool {
    return term.len >= 2 and term[0] == 0xD7 and term[1] >= 0x90 and term[1] <= 0xAA;
}

test "words: scripts, codes, abbreviations, divided words" {
    const testing = std.testing;
    const S = struct {
        fn expect(text: []const u8, want: []const u8) !void {
            var buf: [1024]u8 = undefined;
            var n: usize = 0;
            var t = Tokens.init(text);
            while (t.next()) |x| {
                if (n > 0) {
                    buf[n] = ' ';
                    n += 1;
                }
                @memcpy(buf[n..][0..x.term.len], x.term);
                n += x.term.len;
                try testing.expect(x.start < x.end and x.end <= text.len);
            }
            try testing.expectEqualStrings(want, buf[0..n]);
        }
    };
    try S.expect("The Caf\u{e9}'s na\u{ef}ve STRASSE stra\u{df}e don't", "the cafe naive strasse strasse dont");
    try S.expect("see ERR_NV-5512, v1.2.3!", "see err nv 5512 err_nv-5512 v1 2 3 v1.2.3");
    try S.expect("1,234.50 a,b", "1 234 50 1,234.50 a b");
    // Points and final letters; an abbreviation; a hyphen.
    try S.expect("\u{5e9}\u{5b8}\u{5dc}\u{5d5}\u{5b9}\u{5dd}", "\u{5e9}\u{5dc}\u{5d5}\u{5de}");
    try S.expect("\u{5e6}\u{5d4}\"\u{5dc} \"\u{5d0}\u{5d1}\"", "\u{5e6}\u{5d4}\u{5dc} \u{5d0}\u{5d1}");
    try S.expect("inter-\nnational law", "inter national international law");
    try S.expect("\u{4e2d}\u{6587}\u{5b57} x", "\u{4e2d} \u{6587} \u{4e2d}\u{6587} \u{5b57} \u{6587}\u{5b57} x");
    try S.expect("\u{ff21}\u{ff22}\u{fb01}", "abfi");
    try S.expect("\u{623}\u{64e}\u{62d}\u{652}\u{645}\u{64e}\u{62f}", "\u{627}\u{62d}\u{645}\u{62f}");
    try S.expect("- ' \" .", "");
}
