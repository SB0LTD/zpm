//! Words to the numbers that the teller reads: the marks of a text made
//! plain, letters taken apart into a letter and its signs, and pairs joined
//! as the model's tokenizer file says.
//!
//! What is done to a text follows Chatterbox (MIT License, Copyright (c)
//! 2025 Resemble AI: tts.py and mtl_tts.py, punc_norm; models/tokenizers/
//! tokenizer.py), written anew here. Four of its steps need programs of
//! other people and are not here: vowel signs put into Hebrew, stress put
//! into Russian, Chinese characters of Japanese read aloud, and blanks put
//! between Chinese words. Its own program also goes on without them.
//!
//! The file's words and joins are read by the rules of the `tokenizers`
//! package (Apache-2.0): special names first, then runs of letters, joined
//! in the order of the list.
//!
//! No heap: about 9 MB, keep it static.
const std = @import("std");
const json = @import("json_pull");
const unicode = @import("unicode");

pub const Error = error{ BadTokenizer, TooLong, NotText };

pub const start = 255;
pub const stop = 0;
const unknown = 1;
const blank = 2;
/// "[UH]" to "[gibberish]": sounds a text may ask for by name.
const first_sound = 604;
const last_sound = 633;
const max_ids = 4096;
const max_joins = 1024;
const none = std.math.maxInt(u16);
/// Bytes of a text while it is changed.
const room = 16 << 10;

pub const Language = struct { code: []const u8, name: []const u8 };
/// What the makers of the 23-language model name.
pub const languages = [_]Language{
    .{ .code = "ar", .name = "Arabic" },   .{ .code = "da", .name = "Danish" },    .{ .code = "de", .name = "German" },
    .{ .code = "el", .name = "Greek" },    .{ .code = "en", .name = "English" },   .{ .code = "es", .name = "Spanish" },
    .{ .code = "fi", .name = "Finnish" },  .{ .code = "fr", .name = "French" },    .{ .code = "he", .name = "Hebrew" },
    .{ .code = "hi", .name = "Hindi" },    .{ .code = "it", .name = "Italian" },   .{ .code = "ja", .name = "Japanese" },
    .{ .code = "ko", .name = "Korean" },   .{ .code = "ms", .name = "Malay" },     .{ .code = "nl", .name = "Dutch" },
    .{ .code = "no", .name = "Norwegian" }, .{ .code = "pl", .name = "Polish" },   .{ .code = "pt", .name = "Portuguese" },
    .{ .code = "ru", .name = "Russian" },  .{ .code = "sv", .name = "Swedish" },   .{ .code = "sw", .name = "Swahili" },
    .{ .code = "tr", .name = "Turkish" },  .{ .code = "zh", .name = "Chinese" },
};
pub fn known(code: []const u8) bool {
    for (languages) |l| if (std.mem.eql(u8, l.code, code)) return true;
    return false;
}

/// The language that a text's writing speaks for; English for Latin letters,
/// which many languages share.
pub fn guess(text: []const u8) []const u8 {
    var chinese = false;
    var at: usize = 0;
    while (at < text.len) switch (unicode.decode(text, &at)) {
        0x0370...0x03ff => return "el",
        0x0400...0x04ff => return "ru",
        0x0590...0x05ff => return "he",
        0x0600...0x06ff, 0x0750...0x077f => return "ar",
        0x0900...0x097f => return "hi",
        0x3040...0x30ff => return "ja",
        0x1100...0x11ff, 0xac00...0xd7af => return "ko",
        0x3400...0x9fff => chinese = true,
        else => {},
    };
    return if (chinese) "zh" else "en";
}

/// What of a text the model was not taught to read as it stands.
pub const Doubt = struct {
    /// Hebrew letters without a single vowel sign.
    bare_hebrew: bool = false,
    /// Chinese characters in Japanese.
    kanji: bool = false,

    pub fn of(text: []const u8, language: []const u8) Doubt {
        const he = std.mem.eql(u8, language, "he");
        const ja = std.mem.eql(u8, language, "ja");
        var d: Doubt = .{};
        if (!he and !ja) return d;
        var signs = false;
        var at: usize = 0;
        while (at < text.len) switch (unicode.decode(text, &at)) {
            0x05d0...0x05ea => d.bare_hebrew = he,
            0x05b0...0x05bc, 0x05c1, 0x05c2, 0x05c7 => signs = true,
            0x4e00...0x9fff => d.kanji = ja,
            else => {},
        };
        if (signs) d.bare_hebrew = false;
        return d;
    }
};

pub const Letters = struct {
    text: [64 << 10]u8,
    used: usize,
    from: [max_ids]u32,
    len: [max_ids]u8,
    /// By a letter's number in Unicode, for those below 2^16.
    by_letter: [1 << 16]u16,
    joins: [max_joins]Join,
    joins_n: usize,
    /// The table of Chinese characters was read.
    chinese: bool,
    glyphs: [glyph_end]Glyph,
    counts: [1 << 18]Count,
    a: [room]u8,
    b: [room]u8,

    const Join = struct { left: u16, right: u16, into: u16 };
    /// `code` has a letter in each byte, 0 behind the last.
    const Glyph = struct { code: u64, number: u16 };
    const Count = struct { code: u64, n: u32 };
    const glyph_end = 0x33000;

    pub fn open(self: *Letters, file: []const u8) Error!void {
        self.used = 0;
        self.joins_n = 0;
        self.chinese = false;
        @memset(&self.len, 0);
        @memset(&self.by_letter, none);
        var r = json.Reader.init(file);
        if (r.next().kind != .begin_object) return error.BadTokenizer;
        const model = r.findKey("model") orelse return error.BadTokenizer;
        if (model.kind != .begin_object) return error.BadTokenizer;
        const inside = r;
        // The joins speak of words, so these come first wherever they stand.
        if ((r.findKey("vocab") orelse return error.BadTokenizer).kind != .begin_object) return error.BadTokenizer;
        while (true) {
            const k = r.next();
            if (k.kind == .end_object) break;
            const v = r.next();
            if (k.kind != .string or v.kind != .number) return error.BadTokenizer;
            const id = std.fmt.parseInt(u16, r.str(v), 10) catch return error.BadTokenizer;
            if (id >= max_ids or self.len[id] != 0) return error.BadTokenizer;
            const word = json.unescape(r.str(k), self.text[self.used..]) orelse return error.BadTokenizer;
            if (word.len == 0 or word.len > 255) return error.BadTokenizer;
            self.from[id] = @intCast(self.used);
            self.len[id] = @intCast(word.len);
            self.used += word.len;
            var end: usize = 0;
            const only = unicode.decode(word, &end);
            if (end == word.len and only < self.by_letter.len) self.by_letter[only] = id;
        }
        r = inside;
        if ((r.findKey("merges") orelse return error.BadTokenizer).kind != .begin_array) return error.BadTokenizer;
        while (true) {
            const v = r.next();
            if (v.kind == .end_array) break;
            if (v.kind != .string or self.joins_n == max_joins) return error.BadTokenizer;
            var buf: [256]u8 = undefined;
            const both = json.unescape(r.str(v), &buf) orelse return error.BadTokenizer;
            const cut = std.mem.indexOfScalar(u8, both, ' ') orelse return error.BadTokenizer;
            const left = self.find(both[0..cut]) orelse return error.BadTokenizer;
            const right = self.find(both[cut + 1 ..]) orelse return error.BadTokenizer;
            var whole: [256]u8 = undefined;
            @memcpy(whole[0..cut], both[0..cut]);
            @memcpy(whole[cut .. both.len - 1], both[cut + 1 ..]);
            self.joins[self.joins_n] = .{ .left = left, .right = right, .into = self.find(whole[0 .. both.len - 1]) orelse return error.BadTokenizer };
            self.joins_n += 1;
        }
        for ([_][]const u8{ "[STOP]", "[UNK]", "[SPACE]" }, 0..) |name, id| if (!std.mem.eql(u8, self.wordOf(id), name)) return error.BadTokenizer;
        if (!std.mem.eql(u8, self.wordOf(start), "[START]")) return error.BadTokenizer;
    }
    fn wordOf(self: *const Letters, id: usize) []const u8 {
        return if (self.len[id] == 0) "" else self.text[self.from[id]..][0..self.len[id]];
    }
    fn find(self: *const Letters, word: []const u8) ?u16 {
        for (0..max_ids) |id| if (self.len[id] == word.len and std.mem.eql(u8, self.wordOf(id), word)) return @intCast(id);
        return null;
    }

    /// Cangjie5_TC.json: a list of "CHARACTER\tKEYS", the keys with which it
    /// is typed. Characters with the same keys are counted.
    pub fn openChinese(self: *Letters, file: []const u8) Error!void {
        @memset(&self.glyphs, .{ .code = 0, .number = 0 });
        @memset(&self.counts, .{ .code = 0, .n = 0 });
        var r = json.Reader.init(file);
        if (r.next().kind != .begin_array) return error.BadTokenizer;
        var filled: usize = 0;
        while (true) {
            const v = r.next();
            if (v.kind == .end_array) break;
            if (v.kind != .string) return error.BadTokenizer;
            var buf: [256]u8 = undefined;
            const both = json.unescape(r.str(v), &buf) orelse return error.BadTokenizer;
            var end: usize = 0;
            if (both.len == 0) return error.BadTokenizer;
            const glyph = unicode.decode(both, &end);
            if (end >= both.len or both[end] != '\t' or glyph >= glyph_end) return error.BadTokenizer;
            var keys = both[end + 1 ..];
            keys = keys[0 .. std.mem.indexOfScalar(u8, keys, '\t') orelse keys.len];
            if (keys.len == 0 or keys.len > 8) return error.BadTokenizer;
            var code: u64 = 0;
            for (keys, 0..) |k, i| {
                if (k < 'a' or k > 'z') return error.BadTokenizer;
                code |= @as(u64, k) << @intCast(8 * i);
            }
            var at = std.hash.Wyhash.hash(0, std.mem.asBytes(&code)) % self.counts.len;
            while (self.counts[at].code != 0 and self.counts[at].code != code) at = (at + 1) % self.counts.len;
            if (self.counts[at].code == 0) {
                filled += 1;
                if (filled > self.counts.len / 4 * 3) return error.BadTokenizer;
                self.counts[at].code = code;
            }
            // (named twice with the same keys: the first place counts)
            if (self.glyphs[glyph].code != code) self.glyphs[glyph] = .{ .code = code, .number = @intCast(@min(999, self.counts[at].n)) };
            self.counts[at].n += 1;
        }
        self.chinese = true;
    }

    // ── A text made plain ───────────────────────────────────────────────

    /// Of the two places where a text is changed, the one it is not in.
    fn other(self: *Letters, x: []const u8) []u8 {
        return if (@intFromPtr(x.ptr) == @intFromPtr(&self.a)) &self.b else &self.a;
    }
    /// As the model was taught to see marks. The result lies in `a` or `b`.
    fn plain(self: *Letters, text: []const u8) Error![]u8 {
        if (!std.unicode.utf8ValidateSlice(text)) return error.NotText;
        if (text.len > room / 4) return error.TooLong;
        // Blanks of any kind to one each, none at the ends, and a large
        // letter first.
        var n: usize = 0;
        var at: usize = 0;
        var gap = false;
        while (at < text.len) {
            const from = at;
            const c = unicode.decode(text, &at);
            if (unicode.isWhiteSpace(c)) {
                gap = n != 0;
                continue;
            }
            if (gap) {
                self.a[n] = ' ';
                n += 1;
                gap = false;
            }
            if (n == 0) {
                n = unicode.mapCase(text[from..at], .upper, &self.a) orelse return error.TooLong;
            } else {
                @memcpy(self.a[n..][0 .. at - from], text[from..at]);
                n += at - from;
            }
        }
        var x: []u8 = self.a[0..n];
        const marks = [_][2][]const u8{
            .{ "...", ", " }, .{ "\u{2026}", ", " }, .{ ":", "," },         .{ " - ", ", " },     .{ ";", ", " },      .{ "\u{2014}", "-" }, .{ "\u{2013}", "-" },
            .{ " ,", "," },   .{ "\u{201c}", "\"" }, .{ "\u{201d}", "\"" }, .{ "\u{2018}", "'" }, .{ "\u{2019}", "'" },
        };
        for (marks) |m| {
            const to = self.other(x);
            const size = std.mem.replacementSize(u8, x, m[0], m[1]);
            if (size > to.len) return error.TooLong;
            _ = std.mem.replace(u8, x, m[0], m[1], to);
            x = to[0..size];
        }
        while (x.len != 0 and x[x.len - 1] == ' ') x.len -= 1;
        for ([_][]const u8{ ".", "!", "?", "-", ",", "\u{3001}", "\u{ff0c}", "\u{3002}", "\u{ff1f}", "\u{ff01}" }) |end| {
            if (std.mem.endsWith(u8, x, end)) break;
        } else {
            const whole = self.other(self.other(x));
            if (x.len == whole.len) return error.TooLong;
            whole[x.len] = '.';
            x = whole[0 .. x.len + 1];
        }
        return x;
    }
    /// Small letters, each taken apart into its base and its signs.
    fn apart(self: *Letters, x: []const u8) Error![]u8 {
        const to = self.other(x);
        const back = self.other(to);
        const small = to[0 .. unicode.mapCase(x, .lower, to) orelse return error.TooLong];
        lastSigma(small);
        return back[0 .. unicode.normalize(small, .nfkd, back) orelse return error.TooLong];
    }
    /// A small sigma has another shape at the end of a word. (Both have two
    /// bytes.)
    fn lastSigma(x: []u8) void {
        var at: usize = 0;
        var inside = false;
        while (at < x.len) {
            const from = at;
            const c = unicode.decode(x, &at);
            if (c == 0x3c3 and inside) {
                var after = at;
                if (at == x.len or !letter(unicode.decode(x, &after))) @memcpy(x[from..at], "\u{3c2}");
            }
            inside = letter(c);
        }
    }
    /// The signs behind a Hebrew letter as the makers' program for them
    /// writes them, from which the model was taught: the dot of shin or sin,
    /// the dot inside, the vowel, and then others. Unicode's order of signs,
    /// which taking letters apart gives, is the other way round. (All of
    /// them have two bytes.)
    fn hebrewSigns(x: []u8) void {
        var i: usize = 0;
        while (i + 1 < x.len) : (i += 1) {
            if (signRank(x[i..]) == null) continue;
            // Each goes back past those that stand after it.
            var end = i;
            while (signRank(x[end..])) |rank| : (end += 2) {
                var at = end;
                while (at > i and signRank(x[at - 2 ..]).? > rank) : (at -= 2) std.mem.swap([2]u8, x[at - 2 ..][0..2], x[at..][0..2]);
            }
            i = end - 1;
        }
    }
    /// Null: no Hebrew sign begins here.
    fn signRank(x: []const u8) ?u8 {
        // U+0591 to U+05BF, and U+05C0 to U+05C7.
        if (x.len < 2 or !((x[0] == 0xd6 and x[1] >= 0x91) or (x[0] == 0xd7 and x[1] <= 0x87))) return null;
        const c = (@as(u16, x[0] & 0x1f) << 6) | (x[1] & 0x3f);
        return switch (c) {
            0x5c1, 0x5c2 => 0,
            0x5bc => 1,
            0x5b0...0x5bb, 0x5c7 => 2,
            // Marks of writing, which are no signs.
            0x5be, 0x5c0, 0x5c3, 0x5c6 => null,
            else => 3,
        };
    }
    fn letter(c: u21) bool {
        return switch (unicode.generalCategory(c)) {
            .Lu, .Ll, .Lt, .Lm, .Lo, .Mn => true,
            else => false,
        };
    }

    // ── And to numbers ──────────────────────────────────────────────────

    /// `language` "": the English model, which reads letters as they are.
    /// The marks for the start and the end are put around it.
    pub fn encode(self: *Letters, text: []const u8, language: []const u8, out: []u16) Error![]u16 {
        var w: Row = .{ .l = self, .out = out };
        var x = try self.plain(text);
        try w.put(start);
        if (language.len != 0) {
            x = try self.apart(x);
            if (std.mem.eql(u8, language, "he")) hebrewSigns(x);
            // (blanks can come from taking a lone sign apart)
            if (std.mem.eql(u8, language, "ko")) {
                while (x.len != 0 and x[0] == ' ') x = x[1..];
                while (x.len != 0 and x[x.len - 1] == ' ') x.len -= 1;
            }
            var name: [8]u8 = undefined;
            try w.put(self.find(std.fmt.bufPrint(&name, "[{s}]", .{language}) catch return error.NotText) orelse return error.BadTokenizer);
        }
        const by_keys = self.chinese and std.mem.eql(u8, language, "zh");
        w.word = w.n;
        var at: usize = 0;
        while (at < x.len) {
            if (x[at] == '[') if (self.sound(x[at..])) |id| {
                w.join();
                try w.put(id);
                w.word = w.n;
                at += self.len[id];
                continue;
            };
            const c = unicode.decode(x, &at);
            if (c == ' ') {
                w.join();
                try w.put(blank);
                w.word = w.n;
                continue;
            }
            if (unicode.isWhiteSpace(c)) {
                w.join();
                continue;
            }
            // (the table has marks as well, which stay as they are)
            if (by_keys and c < glyph_end and self.glyphs[c].code != 0 and unicode.generalCategory(c) == .Lo) {
                w.join();
                try w.keys(self.glyphs[c]);
                w.word = w.n;
                continue;
            }
            try w.put(if (c < self.by_letter.len and self.by_letter[c] != none) self.by_letter[c] else unknown);
        }
        w.join();
        try w.put(stop);
        return out[0..w.n];
    }
    /// "[sigh]" and its like at the beginning of `x`.
    fn sound(self: *const Letters, x: []const u8) ?u16 {
        for (first_sound..last_sound + 1) |id| if (self.len[id] != 0 and std.mem.startsWith(u8, x, self.wordOf(id))) return @intCast(id);
        return null;
    }

    const Row = struct {
        l: *const Letters,
        out: []u16,
        n: usize = 0,
        /// Where the word began whose letters are being put.
        word: usize = 0,

        fn put(w: *Row, id: u16) Error!void {
            if (w.n == w.out.len) return error.TooLong;
            w.out[w.n] = id;
            w.n += 1;
        }
        /// Joins the word's letters: always the pair that stands first in
        /// the list, of several the leftmost.
        fn join(w: *Row) void {
            defer w.word = w.n;
            const list = w.l.joins[0..w.l.joins_n];
            while (w.n - w.word > 1) {
                const x = w.out[w.word..w.n];
                var best: usize = list.len;
                var place: usize = 0;
                for (x[0 .. x.len - 1], x[1..], 0..) |p, q, i| for (list[0..best], 0..) |j, rank| {
                    if (j.left == p and j.right == q) {
                        best = rank;
                        place = i;
                        break;
                    }
                };
                if (best == list.len) return;
                x[place] = list[best].into;
                std.mem.copyForwards(u16, x[place + 1 .. x.len - 1], x[place + 2 ..]);
                w.n -= 1;
            }
        }
        /// The keys of a Chinese character, its number among those with the
        /// same ones if it is not the first, and an end.
        fn keys(w: *Row, g: Glyph) Error!void {
            var code = g.code;
            while (code != 0) : (code >>= 8) try w.key(@truncate(code));
            if (g.number != 0) {
                var digits: [4]u8 = undefined;
                for (std.fmt.bufPrint(&digits, "{d}", .{g.number}) catch unreachable) |d| try w.key(d);
            }
            try w.key('.');
        }
        fn key(w: *Row, c: u8) Error!void {
            try w.put(w.l.find(&[_]u8{ '[', 'c', 'j', '_', c, ']' }) orelse return error.BadTokenizer);
        }
    };
};

test "voices: a text's marks and letters to numbers" {
    const t = std.testing;
    const S = struct {
        var l: Letters = undefined;
        var out: [64]u16 = undefined;
    };
    const file =
        \\{"model":{"type":"BPE","vocab":{"[STOP]":0,"[UNK]":1,"[SPACE]":2,"!":3,".":9,",":7,"-":8,"a":14,"e":18,"h":21,"n":27,"t":33,
        \\"th":40,"the":42,"an":43,"T":296,"[START]":255,"[sigh]":611,"[el]":711,"[zh]":725,"[cj_a]":733,"[cj_b]":734,"[cj_1]":760,"[cj_.]":2064,
        \\"\u0301":764,"\u03b1":900,"\u03c3":901,"\u03c2":902},"merges":["t h","th e","a n"]}}
    ;
    try S.l.open(file);
    const cases = [_]struct { []const u8, []const u8, []const u16 }{
        .{ "the  ant", "", &.{ 255, 296, 21, 18, 2, 43, 33, 9, 0 } },
        .{ "a the...", "", &.{ 255, 1, 2, 42, 7, 0 } },
        .{ "a \u{2014} the [sigh] !", "en", &.{} },
        .{ "The\u{e1} [sigh]an!", "el", &.{ 255, 711, 42, 14, 764, 2, 611, 43, 3, 0 } },
        // A sigma inside a word and one at its end.
        .{ "\u{3a3}\u{391}\u{3a3} x", "el", &.{ 255, 711, 901, 900, 902, 2, 1, 9, 0 } },
        .{ "\u{4e00}", "zh", &.{ 255, 725, 1, 9, 0 } },
    };
    for (cases) |c| {
        if (c[2].len == 0) {
            // A language that this file does not have.
            try t.expectError(error.BadTokenizer, S.l.encode(c[0], c[1], &S.out));
        } else try t.expectEqualSlices(u16, c[2], try S.l.encode(c[0], c[1], &S.out));
    }
    try S.l.openChinese("[\".\\tzxad\",\"\u{4e01}\\tab\",\"\u{4e00}\\tab\",\"\u{4e02}\\tb\"]");
    try t.expectEqualSlices(u16, &.{ 255, 725, 733, 734, 760, 2064, 733, 734, 2064, 9, 0 }, try S.l.encode("\u{4e00}\u{4e01}", "zh", &S.out));
    try t.expectError(error.NotText, S.l.encode("\xff", "", &S.out));
    try t.expectError(error.TooLong, S.l.encode("ttttttt", "", S.out[0..5]));
    // Shin with its dot, a dot inside and a vowel; then a mark of writing, and
    // a letter with two signs that already stand as they should.
    var signs = "\u{5e9}\u{5b8}\u{5bc}\u{5c1}\u{5be}\u{5d1}\u{5bc}\u{5b0} a".*;
    Letters.hebrewSigns(&signs);
    try t.expectEqualStrings("\u{5e9}\u{5c1}\u{5bc}\u{5b8}\u{5be}\u{5d1}\u{5bc}\u{5b0} a", &signs);
    try t.expectEqualStrings("he", guess("abc \u{5d0}"));
    try t.expectEqualStrings("ja", guess("\u{4e00}\u{3042}"));
    try t.expectEqualStrings("zh", guess("\u{4e00}"));
    try t.expect(Doubt.of("\u{5d0}", "he").bare_hebrew and !Doubt.of("\u{5d0}\u{5b8}", "he").bare_hebrew);
    try t.expect(Doubt.of("\u{4e00}\u{3042}", "ja").kanji and !Doubt.of("\u{4e00}", "zh").kanji);
}
