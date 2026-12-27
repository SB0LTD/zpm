//! A prompt as the text encoders of SDXL take it: tokens with a weight each,
//! in pieces of 75 between a beginning and an end, and numbers from files in
//! place of tokens where the prompt has a file's name (textual inversion:
//! Gal et al., "An Image is Worth One Word", 2022).
//!
//! Weights are written as in most programs for these models: (more), which is
//! 1.1 times, ((yet more)), [less], (as much as this:1.4), and \( for a plain
//! bracket.
const std = @import("std");
const safetensors = @import("safetensors");
const weights = @import("../weights.sig");
const clip = @import("../clip_words.sig");

pub const length = clip.max_tokens;
const inner = length - 2;
pub const max_pieces = 4;
pub const max_text = 8192;
pub const max_files = 16;
pub const small_wide = 768;
pub const large_wide = 1280;

pub const Token = struct {
    /// Of the dictionary, or a line of `file`.
    id: u32,
    file: u8 = none,
    weight: f32 = 1,

    pub const none = 255;
    /// Behind the end: the two encoders fill up with different tokens.
    pub const nothing: Token = .{ .id = std.math.maxInt(u32) };
    fn is(a: Token, b: Token) bool {
        return a.id == b.id and a.file == b.file and a.weight == b.weight;
    }
};
pub const Piece = [length]Token;

/// A file of textual inversion for this model.
pub const Taught = struct {
    /// The word that stands for it: the file's name.
    word: []const u8 = "",
    small: weights.Tensor = .{},
    large: weights.Tensor = .{},
    lines: u32 = 0,

    pub const Error = error{ Damaged, NotForThis };

    /// The bytes and the word stay as long as this is used.
    pub fn open(self: *Taught, bytes: []const u8, word: []const u8) Taught.Error!void {
        var storage: [16]safetensors.TensorInfo = undefined;
        const index = safetensors.Index.parse(bytes, &storage) catch |err| return if (err == error.CapacityExceeded) error.NotForThis else error.Damaged;
        self.* = .{ .word = word };
        inline for (.{ .{ "clip_l", "small", small_wide }, .{ "clip_g", "large", large_wide } }) |x| {
            const t = index.view(x[0]) orelse return error.NotForThis;
            if (t.info.n_dims != 2 or t.info.shape[1] != x[2] or t.info.shape[0] == 0 or t.info.shape[0] > inner) return error.NotForThis;
            if (self.lines != 0 and self.lines != t.info.shape[0]) return error.NotForThis;
            self.lines = @intCast(t.info.shape[0]);
            if (@intFromPtr(t.data.ptr) % t.info.dtype.bytes() != 0) return error.Damaged;
            @field(self, x[1]) = .{ .bytes = t.data, .values = t.info.size, .kind = switch (t.info.dtype) {
                .f32 => .f32,
                .f16 => .f16,
                .bf16 => .bf16,
                else => return error.NotForThis,
            } };
        }
    }
};

pub const Prompt = struct {
    pieces: [max_pieces]Piece,
    count: usize,
    /// Its end was left out.
    cut: bool,
    /// Which files it uses.
    used: [max_files]bool,

    fn empty() Prompt {
        return .{ .pieces = @splat(blank), .count = 1, .cut = false, .used = @splat(false) };
    }
    pub fn weighted(p: *const Prompt) bool {
        for (p.pieces[0..p.count]) |*piece| for (piece) |t| if (t.weight != 1) return true;
        return false;
    }
};
/// A piece without words.
pub const blank: Piece = blk: {
    var p: Piece = @splat(.nothing);
    p[0] = .{ .id = clip.begin };
    p[1] = .{ .id = clip.end };
    break :blk p;
};

/// The text without brackets, and what each byte of it weighs.
const Weighed = struct {
    text: [max_text]u8,
    weight: [max_text]f32,
    len: usize,

    const step = 1.1;
    const Open = struct { at: usize, round: bool };

    fn times(w: *Weighed, from: usize, by: f32) void {
        for (w.weight[from..w.len]) |*x| x.* *= by;
    }
    fn put(w: *Weighed, c: u8) void {
        w.text[w.len] = c;
        w.weight[w.len] = 1;
        w.len += 1;
    }
    fn read(w: *Weighed, raw: []const u8) void {
        w.len = 0;
        var stack: [64]Open = undefined;
        var depth: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            const c = raw[i];
            switch (c) {
                '\\' => if (i + 1 < raw.len and std.mem.indexOfScalar(u8, "()[]\\", raw[i + 1]) != null) {
                    i += 1;
                    w.put(raw[i]);
                } else w.put(c),
                '(', '[' => if (depth < stack.len) {
                    stack[depth] = .{ .at = w.len, .round = c == '(' };
                    depth += 1;
                } else w.put(c),
                ')', ']' => if (depth != 0 and stack[depth - 1].round == (c == ')')) {
                    depth -= 1;
                    const from = stack[depth].at;
                    w.times(from, if (c == ']') 1 / @as(f32, step) else w.own(from) orelse step);
                } else w.put(c),
                else => w.put(c),
            }
        }
        // One that was never closed counts to the end.
        while (depth != 0) {
            depth -= 1;
            w.times(stack[depth].at, if (stack[depth].round) step else 1 / @as(f32, step));
        }
    }
    /// The number after the last colon since `from`, which goes away.
    fn own(w: *Weighed, from: usize) ?f32 {
        const colon = from + (std.mem.lastIndexOfScalar(u8, w.text[from..w.len], ':') orelse return null);
        const x = std.fmt.parseFloat(f32, std.mem.trim(u8, w.text[colon + 1 .. w.len], " ")) catch return null;
        if (!(x >= 0 and x <= 10)) return null;
        w.len = colon;
        return x;
    }
};
/// (one prompt at a time)
var weighed: Weighed = undefined;

/// `brackets`: whether they are weights; otherwise they are words like all
/// others. Null: it is no text, or too long.
pub fn read(dictionary: *const clip.Words, taught: []const Taught, raw: []const u8, brackets: bool) ?Prompt {
    if (raw.len > max_text) return null;
    const w = &weighed;
    if (brackets) w.read(raw) else {
        @memcpy(w.text[0..raw.len], raw);
        @memset(w.weight[0..raw.len], 1);
        w.len = raw.len;
    }
    var p: Prompt = .empty();
    var to: Writer = .{ .p = &p };
    var from: usize = 0;
    while (from < w.len) {
        var end = from + 1;
        while (end < w.len and w.weight[end] == w.weight[from]) end += 1;
        if (!to.some(dictionary, taught, w.text[from..end], w.weight[from])) return null;
        from = end;
    }
    to.close();
    return p;
}

const Writer = struct {
    p: *Prompt,
    /// Tokens in the last piece, without its beginning.
    n: usize = 0,

    fn some(self: *Writer, dictionary: *const clip.Words, taught: []const Taught, all: []const u8, weight: f32) bool {
        var text = all;
        while (true) {
            // The first name of a file there is; of two in one place the longer.
            var at = text.len;
            var which: usize = 0;
            for (taught, 0..) |t, i| {
                const here = find(text, t.word) orelse continue;
                if (here > at or (here == at and t.word.len <= taught[which].word.len)) continue;
                at = here;
                which = i;
            }
            var ids: [max_pieces * inner]u32 = undefined;
            const got = dictionary.bare(text[0..at], &ids) orelse return false;
            for (ids[0..got.count]) |id| self.put(.{ .id = id, .weight = weight });
            if (got.cut) self.p.cut = true;
            if (at == text.len) return true;
            const lines = taught[which].lines;
            // Its lines belong together.
            if (self.n + lines > inner) self.next();
            for (0..lines) |k| self.put(.{ .id = @intCast(k), .file = @intCast(which), .weight = weight });
            self.p.used[which] = true;
            text = text[at + taught[which].word.len ..];
        }
    }
    fn put(self: *Writer, t: Token) void {
        if (self.n == inner) self.next();
        if (self.p.cut) return;
        self.p.pieces[self.p.count - 1][1 + self.n] = t;
        self.n += 1;
    }
    /// Another piece, unless there are too many.
    fn next(self: *Writer) void {
        if (self.p.count == max_pieces) {
            self.p.cut = true;
            return;
        }
        self.close();
        self.p.count += 1;
        self.n = 0;
    }
    fn close(self: *Writer) void {
        self.p.pieces[self.p.count - 1][1 + self.n] = .{ .id = clip.end };
    }
};

/// Where `word` stands in the text by itself, in small or large letters.
pub fn find(text: []const u8, word: []const u8) ?usize {
    if (word.len == 0) return null;
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, word)) |at| : (from = at + 1) {
        const end = at + word.len;
        if ((at == 0 or !joins(text[at - 1])) and (end == text.len or !joins(text[end]))) return at;
    }
    return null;
}
fn joins(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

test "brackets are weights" {
    const t = std.testing;
    const w = &weighed;
    const Case = struct { []const u8, []const u8, []const f32 };
    for ([_]Case{
        .{ "a (b) c", "a b c", &.{ 1, 1, 1.1, 1, 1 } },
        .{ "((b))[c]", "bc", &.{ 1.21, 1.0 / 1.1 } },
        .{ "(b:1.4)(c: 0.5)", "bc", &.{ 1.4, 0.5 } },
        .{ "\\(b\\)", "(b)", &.{ 1, 1, 1 } },
        .{ "(b:x)", "b:x", &.{ 1.1, 1.1, 1.1 } },
        .{ "a)(b", "a)b", &.{ 1, 1, 1.1 } },
        .{ "([b]:2)", "b", &.{2.0 / 1.1} },
    }) |c| {
        w.read(c[0]);
        try t.expectEqualStrings(c[1], w.text[0..w.len]);
        for (c[2], w.weight[0..w.len]) |a, b| try t.expectApproxEqAbs(a, b, 1e-5);
    }
}
test "a taught word stands by itself" {
    try std.testing.expectEqual(2, find("a Prtkl cat", "prtkl"));
    try std.testing.expectEqual(null, find("aprtkl prtkls", "prtkl"));
    try std.testing.expectEqual(9, find("prtkl_x, prtkl", "prtkl"));
}
test "pieces of a long prompt" {
    var p: Prompt = .empty();
    var to: Writer = .{ .p = &p };
    for (0..inner + 3) |i| to.put(.{ .id = @intCast(i) });
    to.close();
    try std.testing.expectEqual(2, p.count);
    try std.testing.expect(p.pieces[0][length - 1].is(.{ .id = clip.end }) and p.pieces[1][0].is(.{ .id = clip.begin }));
    try std.testing.expect(p.pieces[1][3].is(.{ .id = inner + 2 }) and p.pieces[1][4].is(.{ .id = clip.end }) and p.pieces[1][5].is(.nothing));
    for (0..max_pieces * inner) |i| to.put(.{ .id = @intCast(i) });
    to.close();
    try std.testing.expect(p.cut and p.count == max_pieces);
}
