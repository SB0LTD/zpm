//! SentencePiece unigram tokenizer over a mapped `sentencepiece.bpe.model`:
//! the model's own character map (NFKC and more), then the most likely cut
//! into pieces. Text and pieces stay in the file; this keeps a hash of them.
const std = @import("std");
const protobuf = @import("protobuf");

pub const Error = error{ BadModel, TooManyPieces };

const max_pieces = 1 << 18;
const table_size = 1 << 20;
/// Longest piece in bytes that is ever tried.
const max_piece = 128;
/// Added to the worst score for a character no piece has.
const unknown_penalty = 10;

const Kind = enum(u8) { normal = 1, unknown = 2, control = 3, user = 4, unused = 5, byte = 6, _ };

/// Bytes of normalized text one `encode` works on.
pub const max_text = 16 << 10;

/// One text at a time; a thread has its own.
pub const Workspace = struct {
    text: [max_text]u8,
    /// Per byte position: best score of the text up to there, where its last
    /// piece starts, and that piece.
    score: [max_text + 1]f32,
    from: [max_text + 1]u32,
    piece: [max_text + 1]u32,
};

pub const Encoded = struct {
    /// Pieces, as numbers of the model file.
    count: usize,
    /// Text was left out: `out` or the workspace was too small.
    truncated: bool,
};

/// About 11 MB: keep it static.
pub const Tokenizer = struct {
    file: []const u8,
    count: u32,
    start: [max_pieces]u32,
    len: [max_pieces]u8,
    score: [max_pieces]f32,
    /// Piece + 1, by hash; 0 is free.
    table: [table_size]u32,
    unknown: u32,
    unknown_score: f32,
    /// The character map: a double-array trie and the texts it points to.
    trie: []align(1) const u32,
    replacements: []const u8,
    /// Every space counts: runs of them and those at the ends stay.
    spaces_kept: bool,
    /// Pieces for the bytes of characters the list lacks, if it has them all.
    bytes: [256]u32,
    by_bytes: bool,

    pub fn init(self: *Tokenizer, file: []const u8) Error!void {
        self.file = file;
        self.count = 0;
        self.trie = &.{};
        self.replacements = "";
        self.spaces_kept = false;
        var bytes_seen: u32 = 0;
        @memset(&self.table, 0);
        var unknown: ?u32 = null;
        var least: f32 = std.math.floatMax(f32);
        var r = protobuf.Reader.init(file);
        while (!r.atEnd()) {
            const tag = r.readTag() catch return error.BadModel;
            if (tag.wire != .len or (tag.field != 1 and tag.field != 3)) {
                r.skipField(tag.wire) catch return error.BadModel;
                continue;
            }
            const message = r.readLenDelim() catch return error.BadModel;
            if (tag.field == 3) {
                try self.normalizer(message);
                continue;
            }
            const id = self.count;
            if (id == max_pieces) return error.TooManyPieces;
            var text: []const u8 = "";
            var score: f32 = 0;
            var kind: Kind = .normal;
            var m = protobuf.Reader.init(message);
            while (!m.atEnd()) {
                const t = m.readTag() catch return error.BadModel;
                if (t.field == 1 and t.wire == .len) {
                    text = m.readLenDelim() catch return error.BadModel;
                } else if (t.field == 2 and t.wire == .fixed32) {
                    score = @bitCast(m.readFixed32() catch return error.BadModel);
                } else if (t.field == 3 and t.wire == .varint) {
                    kind = @fromBackingInt(@intCast(std.math.cast(u8, m.readVarint() catch return error.BadModel) orelse 0));
                } else m.skipField(t.wire) catch return error.BadModel;
            }
            self.count += 1;
            self.start[id] = @intCast(@intFromPtr(text.ptr) - @intFromPtr(file.ptr));
            self.len[id] = 0;
            self.score[id] = score;
            if (kind == .unknown) unknown = id;
            // Written as <0x41>.
            if (kind == .byte and text.len == 6) {
                self.bytes[std.fmt.parseInt(u8, text[3..5], 16) catch return error.BadModel] = id;
                bytes_seen += 1;
            }
            if (kind != .normal and kind != .user) continue;
            if (!std.math.isFinite(score)) return error.BadModel;
            least = @min(least, score);
            // Longer ones cannot be written; none of the known models has any.
            if (text.len == 0 or text.len > max_piece) continue;
            self.len[id] = @intCast(text.len);
            var at = hash(text) % table_size;
            while (self.table[at] != 0) at = (at + 1) % table_size;
            self.table[at] = id + 1;
        }
        self.unknown = unknown orelse return error.BadModel;
        if (self.count < 2) return error.BadModel;
        self.by_bytes = bytes_seen == 256;
        self.unknown_score = least - unknown_penalty;
    }

    fn normalizer(self: *Tokenizer, message: []const u8) Error!void {
        var m = protobuf.Reader.init(message);
        while (!m.atEnd()) {
            const t = m.readTag() catch return error.BadModel;
            if (t.field != 2 or t.wire != .len) {
                // A space before the text and written spaces are what
                // `encode` does; a model that wants otherwise is refused.
                if (t.wire == .varint) {
                    const on = m.readVarint() catch return error.BadModel;
                    if ((t.field == 3 or t.field == 5) and on == 0) return error.BadModel;
                    if (t.field == 4) self.spaces_kept = on == 0;
                } else m.skipField(t.wire) catch return error.BadModel;
                continue;
            }
            const map = m.readLenDelim() catch return error.BadModel;
            if (map.len == 0) continue;
            if (map.len < 4) return error.BadModel;
            const size = std.mem.readInt(u32, map[0..4], .little);
            if (size == 0 or size % 4 != 0 or size > map.len - 4) return error.BadModel;
            self.trie = @as([*]align(1) const u32, @ptrCast(map.ptr + 4))[0 .. size / 4];
            self.replacements = map[4 + size ..];
        }
    }

    pub fn pieceText(self: *const Tokenizer, id: u32) []const u8 {
        return self.file[self.start[id]..][0..self.len[id]];
    }

    fn hash(text: []const u8) u32 {
        var h: u32 = 0x811c9dc5;
        for (text) |c| h = step(h, c);
        return finish(h);
    }
    inline fn step(h: u32, c: u8) u32 {
        return (h ^ c) *% 0x01000193;
    }
    inline fn finish(h: u32) u32 {
        return h ^ (h >> 15);
    }
    fn find(self: *const Tokenizer, h: u32, text: []const u8) ?u32 {
        var at = h % table_size;
        while (self.table[at] != 0) : (at = (at + 1) % table_size) {
            const id = self.table[at] - 1;
            if (std.mem.eql(u8, self.pieceText(id), text)) return id;
        }
        return null;
    }

    /// The longest start of `text` in the character map: its length and what
    /// stands for it.
    fn mapped(self: *const Tokenizer, text: []const u8) ?struct { usize, []const u8 } {
        const units = self.trie;
        if (units.len == 0) return null;
        var node: usize = offset(units[0]);
        var best: ?struct { usize, usize } = null;
        for (text, 1..) |c, n| {
            node ^= c;
            if (node >= units.len) break;
            const unit = units[node];
            if (unit & 0x800000ff != c) break;
            node ^= offset(unit);
            if (node >= units.len) break;
            if ((unit >> 8) & 1 == 1) best = .{ n, units[node] & 0x7fffffff };
        }
        const found = best orelse return null;
        if (found[1] > self.replacements.len) return null;
        const rest = self.replacements[found[1]..];
        return .{ found[0], rest[0 .. std.mem.findScalar(u8, rest, 0) orelse rest.len] };
    }
    inline fn offset(unit: u32) usize {
        return (unit >> 10) << @intCast((unit & (1 << 9)) >> 6);
    }

    const space = "\u{2581}";

    /// Normalized text in `w`, and whether all of it fits. Spaces at the ends
    /// go, runs of them become one, and one is written before the text; or
    /// all stay, and that one is written as well.
    fn normalize(self: *const Tokenizer, w: *Workspace, text: []const u8) struct { usize, bool } {
        var n: usize = 0;
        var pending = true;
        var at: usize = 0;
        while (at < text.len) {
            var with: []const u8 = undefined;
            if (self.mapped(text[at..])) |hit| {
                at += hit[0];
                with = hit[1];
            } else {
                const size = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
                const whole = at + size <= text.len and std.unicode.utf8ValidateSlice(text[at..][0..size]);
                with = if (whole) text[at..][0..size] else "\u{fffd}";
                at += if (whole) size else 1;
            }
            for (with) |c| {
                if (c == ' ' and !self.spaces_kept) {
                    pending = true;
                    continue;
                }
                if (n + 2 * space.len + 4 > w.text.len) {
                    // Only whole characters.
                    while (n > 0 and w.text[n - 1] & 0xc0 == 0x80) n -= 1;
                    return .{ n -| 1, false };
                }
                if (pending) {
                    @memcpy(w.text[n..][0..space.len], space);
                    n += space.len;
                    pending = false;
                }
                if (c == ' ') {
                    @memcpy(w.text[n..][0..space.len], space);
                    n += space.len;
                    continue;
                }
                w.text[n] = c;
                n += 1;
            }
        }
        return .{ n, true };
    }

    /// Cuts `text` into pieces, the first that fit `out`.
    pub fn encode(self: *const Tokenizer, w: *Workspace, text: []const u8, out: []u32) Encoded {
        const n, const whole = self.normalize(w, text);
        if (n == 0) return .{ .count = 0, .truncated = !whole };
        const t = w.text[0..n];
        const none = -std.math.floatMax(f32);
        @memset(w.score[0 .. n + 1], none);
        w.score[0] = 0;
        var at: usize = 0;
        while (at < n) {
            const size = std.unicode.utf8ByteSequenceLength(t[at]) catch 1;
            const here = w.score[at];
            var single = false;
            var h: u32 = 0x811c9dc5;
            var end = at;
            const last = @min(n, at + max_piece);
            while (end < last) {
                h = step(h, t[end]);
                end += 1;
                if (end < n and t[end] & 0xc0 == 0x80) continue;
                const id = self.find(finish(h), t[at..end]) orelse continue;
                if (end == at + size) single = true;
                self.offer(w, at, end, id, here + self.score[id]);
            }
            if (!single) self.offer(w, at, @min(n, at + size), self.unknown, here + self.unknown_score);
            at += size;
        }
        // Back to front, unknown neighbours as one, or each as its bytes.
        var count: usize = 0;
        var end = n;
        while (end > 0) : (end = w.from[end]) {
            const start = w.from[end];
            if (self.by_bytes and w.piece[end] == self.unknown) {
                count += end - start;
                continue;
            }
            const joined = w.piece[end] == self.unknown and start > 0 and w.piece[start] == self.unknown;
            if (!joined) count += 1;
        }
        var i = count;
        end = n;
        while (end > 0) : (end = w.from[end]) {
            const start = w.from[end];
            if (self.by_bytes and w.piece[end] == self.unknown) {
                i -= end - start;
                for (t[start..end], i..) |c, k| if (k < out.len) {
                    out[k] = self.bytes[c];
                };
                continue;
            }
            if (w.piece[end] == self.unknown and start > 0 and w.piece[start] == self.unknown) continue;
            i -= 1;
            if (i < out.len) out[i] = w.piece[end];
        }
        return .{ .count = @min(count, out.len), .truncated = !whole or count > out.len };
    }

    inline fn offer(_: *const Tokenizer, w: *Workspace, at: usize, end: usize, id: u32, score: f32) void {
        if (score <= w.score[end]) return;
        w.score[end] = score;
        w.from[end] = @intCast(at);
        w.piece[end] = id;
    }
};

test "pieces, spaces, unknown characters and cut output" {
    const Static = struct {
        var tokenizer: Tokenizer = undefined;
        var w: Workspace = undefined;
    };
    // unknown, two controls, then words with their scores.
    var buffer: [512]u8 = undefined;
    var file = protobuf.Writer.init(&buffer);
    const pieces = [_]struct { []const u8, f32, u8 }{
        .{ "<unk>", 0, 2 },       .{ "<s>", 0, 3 },          .{ "</s>", 0, 3 },
        .{ "\u{2581}", -3, 1 },   .{ "a", -4, 1 },           .{ "b", -4, 1 },
        .{ "\u{2581}ab", -5, 1 }, .{ "\u{2581}a", -5.5, 1 },
        .{ "ש", -4, 1 },
        .{ "ab", -9, 1 },
    };
    for (pieces) |p| {
        var inner: [64]u8 = undefined;
        var m = protobuf.Writer.init(&inner);
        try m.writeLenDelim(1, p[0]);
        try m.writeTag(2, .fixed32);
        try m.writeFixed32(@bitCast(p[1]));
        try m.writeVarintField(3, p[2]);
        try file.writeLenDelim(1, m.bytes());
    }
    try Static.tokenizer.init(file.bytes());
    var out: [16]u32 = undefined;
    const Case = struct { []const u8, []const u32 };
    for ([_]Case{
        .{ "", &.{} },
        .{ "   ", &.{} },
        .{ "ab", &.{6} },
        .{ "  ab  a ", &.{ 6, 7 } },
        .{ "aab", &.{ 7, 4, 5 } },
        .{ "aשb", &.{ 7, 8, 5 } },
        .{ "abxyzb", &.{ 6, 0, 5 } },
        .{ "\xffa", &.{ 3, 0, 4 } },
    }) |case| {
        const got = Static.tokenizer.encode(&Static.w, case[0], &out);
        try std.testing.expectEqualSlices(u32, case[1], out[0..got.count]);
        try std.testing.expect(!got.truncated);
    }
    const cut = Static.tokenizer.encode(&Static.w, "ab ab ab", out[0..2]);
    try std.testing.expect(cut.truncated and cut.count == 2);
    // Longer than the workspace: cut at a character, said so.
    const Long = struct {
        var text: [3 * max_text]u8 = undefined;
        var ids: [max_text]u32 = undefined;
    };
    @memset(&Long.text, 'a');
    for (0..Long.text.len / 3) |i| Long.text[i * 3 ..][0..3].* = "a\u{5e9}".*;
    const long = Static.tokenizer.encode(&Static.w, &Long.text, &Long.ids);
    try std.testing.expect(long.truncated and long.count > max_text / 2);
    for (Long.ids[1..long.count]) |id| try std.testing.expect(id != 0);
    var broken = file.bytes()[0 .. file.bytes().len - 3];
    broken.len -= 0;
    try std.testing.expectError(error.BadModel, Static.tokenizer.init(broken));
}
