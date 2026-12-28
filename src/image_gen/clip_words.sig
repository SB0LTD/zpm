//! Words to the tokens of CLIP (Radford et al., 2021), as in
//! openai/CLIP/clip/simple_tokenizer.py and transformers' CLIPTokenizer:
//! small letters, one space for many, pieces by kind of letter, and pairs
//! put together in the order of merges.txt. Which number a piece has follows
//! from that order, so vocab.json is not needed.
const std = @import("std");
const unicode = @import("unicode");
const plain = @import("plain.sig");
const weights = @import("weights.sig");

pub const begin = 49406;
pub const end = 49407;
pub const max_tokens = 77;
/// Bytes of one text.
pub const max_text = 512;
const merges = end - 1 - 512;

const Table = struct {
    const slots = 1 << 17;
    keys: []u64,
    values: []u32,

    fn make(w: *plain.Worker) plain.Error!Table {
        const t: Table = .{ .keys = try w.takeOf(u64, slots), .values = try w.takeOf(u32, slots) };
        @memset(t.keys, 0);
        return t;
    }
    /// The place of `key`, or the free one where it belongs.
    fn slot(t: *const Table, key: u64) usize {
        var i: usize = @intCast((key *% 0x9e3779b97f4a7c15) >> 47);
        while (t.keys[i] != 0 and t.keys[i] != key) i = (i + 1) % slots;
        return i;
    }
    fn set(t: *const Table, key: u64, value: u32) void {
        const i = t.slot(key);
        t.keys[i] = key;
        t.values[i] = value;
    }
    fn get(t: *const Table, key: u64) ?u32 {
        const i = t.slot(key);
        return if (t.keys[i] == 0) null else t.values[i];
    }
};
/// Never 0, which marks a free slot.
fn keyOf(parts: []const []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (parts) |p| h.update(p);
    return h.final() | 1;
}
fn pairOf(a: u32, b: u32) u64 {
    return ((@as(u64, a) << 32) | b) + 1;
}

/// Bytes have their numbers in this order: those with a visible letter in
/// Latin-1 first.
fn seen(byte: u8) bool {
    return switch (byte) {
        33...126, 161...172, 174...255 => true,
        else => false,
    };
}
/// The number of each byte's piece; and the letter that stands for it in
/// merges.txt.
const of_bytes: struct { number: [256]u16, letter: [256]u21 } = blk: {
    @setEvalBranchQuota(10_000);
    var number: [256]u16 = undefined;
    var letter: [256]u21 = undefined;
    var n: u16 = 0;
    for (0..256) |b| if (seen(b)) {
        number[b] = n;
        letter[b] = b;
        n += 1;
    };
    var other: u21 = 256;
    for (0..256) |b| if (!seen(b)) {
        number[b] = n;
        letter[b] = other;
        n += 1;
        other += 1;
    };
    break :blk .{ .number = number, .letter = letter };
};

pub const Words = struct {
    /// Text of a piece to its number, and two numbers to the place of their
    /// pair in merges.txt.
    pieces: Table,
    pairs: Table,

    /// `file`: merges.txt.
    pub fn open(w: *plain.Worker, file: []const u8) plain.Error!Words {
        const self: Words = .{ .pieces = try .make(w), .pairs = try .make(w) };
        for (of_bytes.number, of_bytes.letter) |n, letter| {
            var room: [4]u8 = undefined;
            const text = room[0..unicode.encode(letter, &room)];
            self.pieces.set(keyOf(&.{text}), n);
            self.pieces.set(keyOf(&.{ text, "</w>" }), n + 256);
        }
        var count: u32 = 0;
        var lines = std.mem.splitScalar(u8, file, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 or (count == 0 and std.mem.startsWith(u8, line, "#version"))) continue;
            const at = std.mem.indexOfScalar(u8, line, ' ') orelse return weights.wrong("a line of merges.txt has no two parts", .{});
            if (count == merges) return weights.wrong("merges.txt has too many lines", .{});
            const a = self.pieces.get(keyOf(&.{line[0..at]}));
            const b = self.pieces.get(keyOf(&.{line[at + 1 ..]}));
            if (a == null or b == null) return weights.wrong("line {d} of merges.txt has an unknown part", .{count + 2});
            self.pairs.set(pairOf(a.?, b.?), count);
            self.pieces.set(keyOf(&.{ line[0..at], line[at + 1 ..] }), 512 + count);
            count += 1;
        }
        if (count != merges) return weights.wrong("merges.txt has {d} pairs, wanted {d}", .{ count, merges });
        return self;
    }

    pub const Result = struct { count: usize, cut: bool };
    /// Between `begin` and `end`. Null: the text is too long or no text.
    pub fn tokens(self: *const Words, text: []const u8, ids: *[max_tokens]u32) ?Result {
        if (text.len > max_text or !std.unicode.utf8ValidateSlice(text)) return null;
        var one: [3 * max_text]u8 = undefined;
        var two: [9 * max_text]u8 = undefined;
        const joined = one[0 .. unicode.normalize(text, .nfc, &one) orelse return null];
        const small = two[0 .. unicode.mapCase(joined, .lower, &two) orelse return null];
        ids[0] = begin;
        var r: Result = .{ .count = 1, .cut = false };
        var at: usize = 0;
        // One stays free for `end`.
        while (next(small, &at)) |piece| self.word(piece, ids[0 .. max_tokens - 1], &r);
        ids[r.count] = end;
        r.count += 1;
        return r;
    }
    /// The bare tokens of a text of any length, as many as `out` holds. Null:
    /// it is no text, or one word of it is longer than `max_text`.
    pub fn bare(self: *const Words, text: []const u8, out: []u32) ?Result {
        var r: Result = .{ .count = 0, .cut = false };
        var each = std.mem.tokenizeAny(u8, text, " \t\r\n");
        while (each.next()) |run| {
            if (run.len > max_text or !std.unicode.utf8ValidateSlice(run)) return null;
            var one: [3 * max_text]u8 = undefined;
            var two: [9 * max_text]u8 = undefined;
            const joined = one[0 .. unicode.normalize(run, .nfc, &one) orelse return null];
            const small = two[0 .. unicode.mapCase(joined, .lower, &two) orelse return null];
            var at: usize = 0;
            while (next(small, &at)) |piece| self.word(piece, out, &r);
        }
        return r;
    }
    fn word(self: *const Words, text: []const u8, ids: []u32, r: *Result) void {
        var list: [9 * max_text]u32 = undefined;
        var n = text.len;
        for (text, list[0..n]) |b, *x| x.* = of_bytes.number[b];
        list[n - 1] += 256;
        while (n > 1) {
            var best: u32 = std.math.maxInt(u32);
            for (list[0 .. n - 1], list[1..n]) |a, b| best = @min(best, self.pairs.get(pairOf(a, b)) orelse continue);
            if (best == std.math.maxInt(u32)) break;
            // All pairs of this kind, from the left.
            var to: usize = 0;
            var from: usize = 0;
            while (from < n) : (to += 1) {
                const both = from + 1 < n and (self.pairs.get(pairOf(list[from], list[from + 1])) orelse (best + 1)) == best;
                list[to] = if (both) 512 + best else list[from];
                from += if (both) 2 else 1;
            }
            n = to;
        }
        for (list[0..n]) |x| {
            if (r.count == ids.len) {
                r.cut = true;
                return;
            }
            ids[r.count] = x;
            r.count += 1;
        }
    }
};

const Kind = enum { space, letter, number, other };
fn kindOf(cp: u21) Kind {
    if (unicode.isWhiteSpace(cp)) return .space;
    return switch (unicode.generalCategory(cp)) {
        .Lu, .Ll, .Lt, .Lm, .Lo => .letter,
        .Nd, .Nl, .No => .number,
        else => .other,
    };
}
/// 's 't 're 've 'm 'll 'd, or letters, or one number, or other signs.
fn next(text: []const u8, at: *usize) ?[]const u8 {
    while (at.* < text.len) {
        const from = at.*;
        for ([_][]const u8{ "'s", "'t", "'re", "'ve", "'m", "'ll", "'d" }) |x| if (std.mem.startsWith(u8, text[from..], x)) {
            at.* += x.len;
            return x;
        };
        const kind = kindOf(unicode.decode(text, at));
        if (kind == .space) continue;
        if (kind != .number) while (at.* < text.len) {
            var after = at.*;
            if (kindOf(unicode.decode(text, &after)) != kind) break;
            at.* = after;
        };
        return text[from..at.*];
    }
    return null;
}

test "pieces of a text" {
    const text = "a cat's 2nd  hat, isn't it?!";
    var at: usize = 0;
    for ([_][]const u8{ "a", "cat", "'s", "2", "nd", "hat", ",", "isn", "'t", "it", "?!" }) |want| try std.testing.expectEqualStrings(want, next(text, &at).?);
    try std.testing.expectEqual(null, next(text, &at));
}
test "bytes in their order" {
    try std.testing.expectEqual(0, of_bytes.number['!']);
    try std.testing.expectEqual(64, of_bytes.number['a']);
    try std.testing.expectEqual(188, of_bytes.number[0]);
    try std.testing.expectEqual(255, of_bytes.number[173]);
    try std.testing.expectEqual(256 + 32, of_bytes.letter[' ']);
}
