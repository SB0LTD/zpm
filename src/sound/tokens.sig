//! Text to token numbers by a "tokenizer.json" of the byte-pair kind that
//! VoxCPM2 has: a blank becomes "\u{2581}" (one more goes in front), the
//! whole text is one word, letters without a token become their bytes, and
//! pairs are joined in the order of the file's list.
//!
//! The model was taught Chinese letter by letter: a token of several Chinese
//! letters is taken apart again, and a blank joined to it falls away
//! (VoxCPM, Apache-2.0, model/utils.py, mask_multichar_chinese_tokens).
//!
//! Words such as "<s>" in a text stay text: nothing a user writes can stand
//! for a mark of the model.
//!
//! No heap: about 9 MB, keep it static.
const std = @import("std");
const json = @import("json_pull");

pub const Error = error{ BadTokenizer, TooMany };
const blank = "\u{2581}";
const max_tokens = 1 << 17;
const max_letters = 4 << 20;
const table = 1 << 18;
const none = std.math.maxInt(u32);

pub const Tokenizer = struct {
    letters: [max_letters]u8,
    used: usize,
    /// By number: where its text is.
    from: [max_tokens]u32,
    len: [max_tokens]u16,
    count: usize,
    by_text: [table]u32,
    /// Two tokens that join.
    pairs: [table]Pair,
    unknown: u32,

    const Pair = struct { left: u32, right: u32, rank: u32, into: u32 };

    pub fn open(self: *Tokenizer, file: []const u8) Error!void {
        self.used = 0;
        self.count = 0;
        self.unknown = none;
        @memset(&self.len, 0);
        @memset(&self.by_text, none);
        @memset(&self.pairs, .{ .left = none, .right = none, .rank = none, .into = none });
        var r = json.Reader.init(file);
        if (r.next().kind != .begin_object) return error.BadTokenizer;
        const model = r.findKey("model") orelse return error.BadTokenizer;
        if (model.kind != .begin_object) return error.BadTokenizer;
        const inside = r;
        // The joins speak of tokens, so these come first wherever they stand.
        if ((r.findKey("vocab") orelse return error.BadTokenizer).kind != .begin_object) return error.BadTokenizer;
        while (true) {
            const k = r.next();
            if (k.kind == .end_object) break;
            const v = r.next();
            if (k.kind != .string or v.kind != .number) return error.BadTokenizer;
            const id = std.fmt.parseInt(u32, r.str(v), 10) catch return error.BadTokenizer;
            try self.add(r.str(k), id);
        }
        r = inside;
        if ((r.findKey("merges") orelse return error.BadTokenizer).kind != .begin_array) return error.BadTokenizer;
        var rank: u32 = 0;
        while (true) : (rank += 1) {
            const v = r.next();
            if (v.kind == .end_array) break;
            var buf: [2][512]u8 = undefined;
            if (v.kind == .string) {
                const both = json.unescape(r.str(v), &buf[0]) orelse return error.BadTokenizer;
                const cut = std.mem.indexOfScalar(u8, both, ' ') orelse return error.BadTokenizer;
                try self.join(both[0..cut], both[cut + 1 ..], rank);
            } else if (v.kind == .begin_array) {
                const a = r.next();
                const b = r.next();
                if (a.kind != .string or b.kind != .string or r.next().kind != .end_array) return error.BadTokenizer;
                try self.join(json.unescape(r.str(a), &buf[0]) orelse return error.BadTokenizer, json.unescape(r.str(b), &buf[1]) orelse return error.BadTokenizer, rank);
            } else return error.BadTokenizer;
        }
        self.unknown = self.find("<unk>") orelse return error.BadTokenizer;
    }

    fn add(self: *Tokenizer, raw: []const u8, id: u32) Error!void {
        if (id >= max_tokens or self.count >= table / 2) return error.TooMany;
        const text = json.unescape(raw, self.letters[self.used..]) orelse return if (raw.len > max_letters - self.used) error.TooMany else error.BadTokenizer;
        if (text.len == 0 or text.len > std.math.maxInt(u16) or self.len[id] != 0) return error.BadTokenizer;
        self.from[id] = @intCast(self.used);
        self.len[id] = @intCast(text.len);
        self.used += text.len;
        self.count += 1;
        var at = std.hash.Wyhash.hash(0, text) % table;
        while (self.by_text[at] != none) : (at = (at + 1) % table) if (std.mem.eql(u8, self.textOf(self.by_text[at]), text)) return error.BadTokenizer;
        self.by_text[at] = id;
    }
    fn join(self: *Tokenizer, left: []const u8, right: []const u8, rank: u32) Error!void {
        if (rank >= table / 2) return error.TooMany;
        const a = self.find(left) orelse return error.BadTokenizer;
        const b = self.find(right) orelse return error.BadTokenizer;
        var buf: [1024]u8 = undefined;
        @memcpy(buf[0..left.len], left);
        @memcpy(buf[left.len..][0..right.len], right);
        const into = self.find(buf[0 .. left.len + right.len]) orelse return error.BadTokenizer;
        const p = &self.pairs[self.place(a, b)];
        // Said twice: the later one counts, as in a dictionary.
        p.* = .{ .left = a, .right = b, .rank = rank, .into = into };
    }
    /// Where the pair is, or the empty place where it would be.
    fn place(self: *const Tokenizer, a: u32, b: u32) usize {
        var at = std.hash.Wyhash.hash(1, std.mem.asBytes(&[2]u32{ a, b })) % table;
        while (self.pairs[at].left != none and (self.pairs[at].left != a or self.pairs[at].right != b)) at = (at + 1) % table;
        return at;
    }

    pub fn textOf(self: *const Tokenizer, id: u32) []const u8 {
        return self.letters[self.from[id]..][0..self.len[id]];
    }
    pub fn find(self: *const Tokenizer, text: []const u8) ?u32 {
        var at = std.hash.Wyhash.hash(0, text) % table;
        while (self.by_text[at] != none) : (at = (at + 1) % table) {
            if (std.mem.eql(u8, self.textOf(self.by_text[at]), text)) return self.by_text[at];
        }
        return null;
    }

    /// `room` is for work and as long as `out`: a number for each byte of
    /// the text and one more is enough. No mark is put before or behind.
    pub fn encode(self: *const Tokenizer, text: []const u8, out: []u32, room: []u32) error{ TooLong, NotText }![]u32 {
        if (text.len == 0) return out[0..0];
        if (!std.unicode.utf8ValidateSlice(text)) return error.NotText;
        const ids = room[0..@min(room.len, out.len)];
        var n: usize = 0;
        try self.letter(blank, ids, &n);
        var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
        while (it.nextCodepointSlice()) |c| try self.letter(if (c.len == 1 and c[0] == ' ') blank else c, ids, &n);
        n = self.joined(ids[0..n], out);
        // Into the room, as taking Chinese apart makes the list longer.
        @memcpy(ids[0..n], out[0..n]);
        var k: usize = 0;
        for (ids[0..n]) |id| {
            var clean: [256]u8 = undefined;
            const piece = self.textOf(id);
            const word = without(piece, &clean);
            if (!chinese(word) or self.find(word) == null) {
                if (k == out.len) return error.TooLong;
                out[k] = id;
                k += 1;
                continue;
            }
            var one: std.unicode.Utf8Iterator = .{ .bytes = word, .i = 0 };
            while (one.nextCodepointSlice()) |c| {
                if (k == out.len) return error.TooLong;
                out[k] = self.find(c) orelse self.unknown;
                k += 1;
            }
        }
        return out[0..k];
    }

    fn letter(self: *const Tokenizer, c: []const u8, ids: []u32, n: *usize) error{TooLong}!void {
        if (self.find(c)) |id| {
            if (n.* == ids.len) return error.TooLong;
            ids[n.*] = id;
            n.* += 1;
            return;
        }
        var bytes: [4]u32 = undefined;
        for (c, 0..) |b, i| {
            var name: [6]u8 = undefined;
            bytes[i] = self.find(std.fmt.bufPrint(&name, "<0x{X:0>2}>", .{b}) catch unreachable) orelse {
                // Several unknown letters in a row are one unknown.
                if (n.* != 0 and ids[n.* - 1] == self.unknown) return;
                if (n.* == ids.len) return error.TooLong;
                ids[n.*] = self.unknown;
                n.* += 1;
                return;
            };
        }
        if (c.len > ids.len - n.*) return error.TooLong;
        @memcpy(ids[n.*..][0..c.len], bytes[0..c.len]);
        n.* += c.len;
    }

    /// Always the pair that stands first in the list, and of several the
    /// leftmost. `spare` keeps each pair's place in the list.
    fn joined(self: *const Tokenizer, ids: []u32, spare: []u32) usize {
        var n = ids.len;
        const ranks = spare[0..n];
        for (0..n) |i| ranks[i] = self.rankAt(ids, i);
        while (n > 1) {
            var best: usize = 0;
            for (ranks[0 .. n - 1], 0..) |r, i| if (r < ranks[best]) {
                best = i;
            };
            if (ranks[best] == none) break;
            ids[best] = self.pairs[self.place(ids[best], ids[best + 1])].into;
            std.mem.copyForwards(u32, ids[best + 1 .. n - 1], ids[best + 2 .. n]);
            std.mem.copyForwards(u32, ranks[best + 1 .. n - 1], ranks[best + 2 .. n]);
            n -= 1;
            ranks[best] = self.rankAt(ids[0..n], best);
            if (best != 0) ranks[best - 1] = self.rankAt(ids[0..n], best - 1);
        }
        @memcpy(spare[0..n], ids[0..n]);
        return n;
    }
    fn rankAt(self: *const Tokenizer, ids: []const u32, i: usize) u32 {
        if (i + 1 >= ids.len) return none;
        return self.pairs[self.place(ids[i], ids[i + 1])].rank;
    }
};

fn without(piece: []const u8, out: *[256]u8) []const u8 {
    if (piece.len > out.len) return "";
    var n: usize = 0;
    var i: usize = 0;
    while (i < piece.len) {
        if (std.mem.startsWith(u8, piece[i..], blank)) {
            i += blank.len;
            continue;
        }
        out[n] = piece[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}
/// Two or more letters, all between U+4E00 and U+9FFF.
fn chinese(word: []const u8) bool {
    var n: usize = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = word, .i = 0 };
    while (it.nextCodepointSlice()) |c| : (n += 1) {
        if (c.len != 3) return false;
        const x = std.unicode.utf8Decode(c) catch return false;
        if (x < 0x4e00 or x > 0x9fff) return false;
    }
    return n >= 2;
}

test "tokens: pairs are joined in the list's order" {
    const S = struct {
        var t: Tokenizer = undefined;
        var out: [64]u32 = undefined;
        var room: [64]u32 = undefined;
    };
    const file =
        \\{"version":"1.0","model":{"type":"BPE","vocab":{"<unk>":0,"\u2581":1,"a":2,"b":3,"ab":4,"\u2581a":5,"bb":6,"abb":7,
        \\"\"":8,"你":9,"好":10,"你好":11,"\u2581你好":12,"<0xC3>":13,"<0xA9>":14,"\u2581你":15},
        \\"merges":["b b","a bb","\u2581 a","a b",["你","好"],["\u2581","你好"]]}}
    ;
    try S.t.open(file);
    const cases = [_]struct { []const u8, []const u32 }{
        // "bb" first, then "abb"; the blank finds no "a" any more.
        .{ "abb", &.{ 1, 7 } },
        .{ "ab a", &.{ 5, 3, 5 } },
        .{ "bbb\"", &.{ 1, 6, 3, 8 } },
        // Chinese one by one, and the blank gone.
        .{ "你好", &.{ 9, 10 } },
        .{ "a 你", &.{ 5, 1, 9 } },
        .{ "\u{e9}", &.{ 1, 13, 14 } },
        .{ "xyz", &.{ 1, 0 } },
        .{ "", &.{} },
    };
    for (cases) |c| try std.testing.expectEqualSlices(u32, c[1], try S.t.encode(c[0], &S.out, &S.room));
    try std.testing.expectError(error.NotText, S.t.encode("\xff", &S.out, &S.room));
    try std.testing.expectError(error.TooLong, S.t.encode("ababababab", S.out[0..4], &S.room));
    try std.testing.expectError(error.BadTokenizer, S.t.open("{\"model\":{\"vocab\":{\"a\":1},\"merges\":[\"a b\"]}}"));
}
