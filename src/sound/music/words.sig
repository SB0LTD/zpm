//! Text to token numbers for Qwen3's models, by their "tokenizer.json": the
//! text is brought to one form (NFC) and cut into pieces, the pieces into
//! bytes, and pairs are joined in the order of the file's list. A byte is
//! written in the file as a letter that can be seen (GPT-2's table).
//!
//! The planner and the reader of descriptions share the same words; the
//! planner's sounds follow behind them, code after code.
//!
//! Words such as "<|im_end|>" in a text stay text: nothing a user writes can
//! stand for a mark of the model. The marks are put in by number.
//!
//! No heap: about 20 MB, keep it static.
const std = @import("std");
const json = @import("json_pull");
const unicode = @import("unicode");
const pieceLength = @import("image_gen").text.pieceLength;

pub const Error = error{ BadTokenizer, TooMany };
/// Words of the file; the marks have the numbers behind them.
pub const count = 151_643;
pub const text_end = 151_643;
pub const turn_start = 151_644;
pub const turn_end = 151_645;
pub const think = 151_667;
pub const thought = 151_668;
/// "<|audio_code_0|>", and the others in order.
pub const first_sound = 151_669;

pub const max_text = 64 << 10;
const max_letters = 2 << 20;
const table = 1 << 19;
const none = std.math.maxInt(u32);
/// Work grows with the square of a piece. No word is this long.
const max_piece = 1024;

pub const Words = struct {
    letters: [max_letters]u8,
    used: usize,
    from: [count]u32,
    len: [count]u16,
    bytes: [256]u32,
    by_text: [table]u32,
    pairs: [table]Pair,
    text: [max_text]u8,

    const Pair = struct { left: u32, right: u32, rank: u32, into: u32 };

    pub fn open(self: *Words, file: []const u8) Error!void {
        return self.read(file, count);
    }
    /// A file of the same kind with `wanted` words.
    pub fn read(self: *Words, file: []const u8, wanted: usize) Error!void {
        self.used = 0;
        @memset(&self.len, 0);
        @memset(&self.by_text, none);
        @memset(&self.pairs, .{ .left = none, .right = none, .rank = none, .into = none });
        var r = json.Reader.init(file);
        if (r.next().kind != .begin_object) return error.BadTokenizer;
        if ((r.findKey("model") orelse return error.BadTokenizer).kind != .begin_object) return error.BadTokenizer;
        const inside = r;
        if ((r.findKey("vocab") orelse return error.BadTokenizer).kind != .begin_object) return error.BadTokenizer;
        var there: usize = 0;
        while (true) : (there += 1) {
            const k = r.next();
            if (k.kind == .end_object) break;
            const v = r.next();
            if (k.kind != .string or v.kind != .number) return error.BadTokenizer;
            try self.add(r.str(k), std.fmt.parseInt(u32, r.str(v), 10) catch return error.BadTokenizer);
        }
        if (there != wanted) return error.BadTokenizer;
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
        for (&self.bytes, 0..) |*id, b| id.* = self.find(&.{@intCast(b)}) orelse none;
        if (wanted == count) for (self.bytes) |id| if (id == none) return error.BadTokenizer;
    }

    /// The bytes that the letters stand for.
    fn plain(seen: []const u8, out: []u8) ?[]u8 {
        var it: std.unicode.Utf8Iterator = .{ .bytes = seen, .i = 0 };
        var n: usize = 0;
        while (it.nextCodepoint()) |c| {
            if (n == out.len) return null;
            out[n] = byteOf(c) orelse return null;
            n += 1;
        }
        return out[0..n];
    }
    /// GPT-2's table: letters that can be seen are themselves, all others
    /// follow each other from 256 on.
    fn byteOf(c: u21) ?u8 {
        if (seenAsIs(c)) return @intCast(c);
        if (c < 256 or c >= 256 + 68) return null;
        var left = c - 256;
        for (0..256) |b| {
            if (seenAsIs(@intCast(b))) continue;
            if (left == 0) return @intCast(b);
            left -= 1;
        }
        return null;
    }
    fn seenAsIs(c: u21) bool {
        return (c >= 33 and c <= 126) or (c >= 161 and c <= 172) or (c >= 174 and c <= 255);
    }

    fn add(self: *Words, raw: []const u8, id: u32) Error!void {
        if (id >= count) return error.TooMany;
        var seen: [1024]u8 = undefined;
        const letters = json.unescape(raw, &seen) orelse return error.BadTokenizer;
        if (!std.unicode.utf8ValidateSlice(letters)) return error.BadTokenizer;
        const own = plain(letters, self.letters[self.used..]) orelse return error.BadTokenizer;
        if (own.len == 0 or self.len[id] != 0) return error.BadTokenizer;
        self.from[id] = @intCast(self.used);
        self.len[id] = @intCast(own.len);
        self.used += own.len;
        var at = std.hash.Wyhash.hash(0, own) % table;
        while (self.by_text[at] != none) : (at = (at + 1) % table) if (std.mem.eql(u8, self.textOf(self.by_text[at]), own)) return error.BadTokenizer;
        self.by_text[at] = id;
    }
    fn join(self: *Words, left: []const u8, right: []const u8, rank: u32) Error!void {
        if (rank >= table / 2) return error.TooMany;
        if (!std.unicode.utf8ValidateSlice(left) or !std.unicode.utf8ValidateSlice(right)) return error.BadTokenizer;
        var buf: [1024]u8 = undefined;
        const a = plain(left, &buf) orelse return error.BadTokenizer;
        const b = plain(right, buf[a.len..]) orelse return error.BadTokenizer;
        const x = self.find(a) orelse return error.BadTokenizer;
        const y = self.find(b) orelse return error.BadTokenizer;
        const into = self.find(buf[0 .. a.len + b.len]) orelse return error.BadTokenizer;
        self.pairs[self.place(x, y)] = .{ .left = x, .right = y, .rank = rank, .into = into };
    }
    /// Where the pair is, or the empty place where it would be.
    fn place(self: *const Words, a: u32, b: u32) usize {
        var at = std.hash.Wyhash.hash(1, std.mem.asBytes(&[2]u32{ a, b })) % table;
        while (self.pairs[at].left != none and (self.pairs[at].left != a or self.pairs[at].right != b)) at = (at + 1) % table;
        return at;
    }

    /// The bytes of a word; a letter may be cut in two. A mark has none.
    pub fn textOf(self: *const Words, id: u32) []const u8 {
        if (id >= count) return "";
        return self.letters[self.from[id]..][0..self.len[id]];
    }
    pub fn find(self: *const Words, text: []const u8) ?u32 {
        var at = std.hash.Wyhash.hash(0, text) % table;
        while (self.by_text[at] != none) : (at = (at + 1) % table) {
            if (std.mem.eql(u8, self.textOf(self.by_text[at]), text)) return self.by_text[at];
        }
        return null;
    }

    pub const EncodeError = error{ TooLong, NotText };
    /// Behind out[0..from]; returns the new length.
    pub fn encode(self: *Words, text: []const u8, out: []u32, from: usize) EncodeError!usize {
        if (!std.unicode.utf8ValidateSlice(text)) return error.NotText;
        const len = unicode.normalize(text, .nfc, &self.text) orelse return error.TooLong;
        var n = from;
        var at: usize = 0;
        while (at < len) {
            const end = at + pieceLength(self.text[at..len]);
            while (at < end) {
                const some = self.text[at..@min(end, at + max_piece)];
                n += try self.piece(some, out[n..]);
                at += some.len;
            }
        }
        return n;
    }
    /// The words of one piece of at most 1024 bytes, joined as far as they go.
    pub fn piece(self: *const Words, some: []const u8, out: []u32) error{TooLong}!usize {
        if (some.len > out.len or some.len > max_piece) return error.TooLong;
        for (some, out[0..some.len]) |b, *id| id.* = self.bytes[b];
        return self.joined(out[0..some.len]);
    }
    /// Always the pair that stands first in the list, and of several the
    /// leftmost.
    fn joined(self: *const Words, ids: []u32) usize {
        var ranks: [max_piece]u32 = undefined;
        var n = ids.len;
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
        return n;
    }
    fn rankAt(self: *const Words, ids: []const u32, i: usize) u32 {
        if (i + 1 >= ids.len) return none;
        return self.pairs[self.place(ids[i], ids[i + 1])].rank;
    }
};

test "music words: bytes, pairs and pieces" {
    const S = struct {
        var w: Words = undefined;
        var out: [64]u32 = undefined;
    };
    const t = std.testing;
    try t.expectEqual(@as(?u8, ' '), Words.byteOf(0x120));
    try t.expectEqual(@as(?u8, '\n'), Words.byteOf(0x10a));
    try t.expectEqual(@as(?u8, 0xad), Words.byteOf(0x143));
    try t.expectEqual(@as(?u8, 'a'), Words.byteOf('a'));
    // "\u0120" is a blank, "\u00c3\u00a9" the two bytes of an e with an acute.
    const file =
        \\{"added_tokens":[{"id":9,"content":"x"}],"model":{"type":"BPE","vocab":{"a":0,"b":1,"\u0120":2,"ab":3,"\u0120ab":4,
        \\"\u00c3":5,"\u00a9":6,"\u00c3\u00a9":7,"\u010a":8,".":9,".\u010a":10,"1":11},
        \\"merges":[["a","b"],["\u0120","ab"],"\u00c3 \u00a9",[".","\u010a"]]}}
    ;
    try S.w.read(file, 12);
    const cases = [_]struct { []const u8, []const u32 }{
        .{ "ab ab", &.{ 3, 4 } },
        .{ "ba  ab", &.{ 1, 0, 2, 4 } },
        // The same letter in two ways of writing.
        .{ "\u{e9}", &.{7} },
        .{ "e\u{301}", &.{7} },
        .{ "ab.\nab", &.{ 3, 10, 3 } },
        .{ "11", &.{ 11, 11 } },
        .{ "", &.{} },
    };
    for (cases) |c| try t.expectEqualSlices(u32, c[1], S.out[0..try S.w.encode(c[0], &S.out, 0)]);
    try t.expectError(error.NotText, S.w.encode("\xff", &S.out, 0));
    try t.expectError(error.TooLong, S.w.encode("ab", S.out[0..1], 0));
    try t.expectError(error.BadTokenizer, S.w.read("{\"model\":{\"vocab\":{\"a\":1},\"merges\":[\"a b\"]}}", 1));
}
