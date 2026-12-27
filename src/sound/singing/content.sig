//! What is sung, as rows of numbers without the singer: the reading half of
//! Whisper "base" (paper 2212.04356), 50 rows a second.
//!
//! Layers and names after transformers' modeling_whisper.py (Apache-2.0),
//! written anew here; how SoulX-Singer uses it after its whisper_encoder.py
//! (Apache-2.0, Soul-AILab). ../whisper.sig is a program of its own for
//! whole words, with another kind of file, so it is not used here.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const rows = @import("rows.sig");
const Hand = hand.Hand;
const Filter = hand.Filter;
const Name = gen.weights.Name;
pub const Error = hand.Error;

pub const wide = 512;
const heads = wide / hand.lanes;
const layers = 6;
const hidden = 4 * wide;
/// It reads half a minute, always; behind the sound come zeros.
const read_rows = 3000;
pub const most = read_rows / 2;
/// Samples at 16 kHz for each row.
pub const frame = 320;
const epsilon = 1e-5;

const Block = struct {
    first: u64,
    attention: hand.Attention,
    second: u64,
    up: Filter,
    down: Filter,
};

pub const Content = struct {
    open: [2]Filter = undefined,
    places: u64 = 0,
    blocks: [layers]Block = undefined,
    last: u64 = 0,

    pub fn load(self: *Content, l: *hand.Loader) Error!void {
        const top = "model.encoder.";
        self.open = .{ try l.filter(top, "conv1", true, wide, rows.word_bands, 3), try l.filter(top, "conv2", true, wide, wide, 3) };
        self.places = try l.vector(top, "embed_positions.weight", &.{ most, wide });
        for (&self.blocks, 0..) |*b, i| {
            var name: Name = .{};
            const own = try name.of(top ++ "layers.{d}.", .{i});
            b.* = .{
                .first = try l.affine(own, "self_attn_layer_norm", wide, 1),
                .attention = .{
                    .qkv = try l.stack(own, &.{ "self_attn.q_proj", "self_attn.k_proj", "self_attn.v_proj" }, &.{ true, false, true }, wide, wide),
                    .out = try l.matrix(own, "self_attn.out_proj", true, wide, wide),
                    .heads = heads,
                },
                .second = try l.affine(own, "final_layer_norm", wide, 1),
                .up = try l.matrix(own, "fc1", true, hidden, wide),
                .down = try l.matrix(own, "fc2", true, wide, hidden),
            };
        }
        self.last = try l.affine(top, "layer_norm", wide, 1);
    }

    /// Rows that hold something for so many samples.
    pub fn count(samples: usize) usize {
        return @min(most, (rows.wordCount(samples) + 1) / 2);
    }
    /// x at 16 kHz, of which 30 seconds are read, to out[row][wide]; zeros
    /// where the sound has ended.
    pub fn hear(self: *const Content, h: *const Hand, x: []const f32, out: []f32) Error!void {
        const S = struct {
            var picture: [read_rows * rows.word_bands]f32 = undefined;
            var made: [most * wide]f32 = undefined;
        };
        @memset(out, 0);
        const there: usize = @min(read_rows, rows.wordCount(x.len));
        if (there == 0) return;
        @memset(&S.picture, 0);
        rows.words(h.d.pool, x, S.picture[0 .. there * rows.word_bands]);
        try self.read(h, &S.picture, &S.made);
        const some = @min(out.len, count(x.len) * wide);
        @memcpy(out[0..some], S.made[0..some]);
    }
    /// The whole picture of half a minute.
    pub fn read(self: *const Content, h: *const Hand, picture: *const [read_rows * rows.word_bands]f32, out: *[most * wide]f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n = most;
        const kind = h.kind();
        const y = try d.take(read_rows * wide * 4);
        const z = try d.take(n * wide * 4);
        const made = try d.take(n * wide * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(picture.len * 4);
            try h.s.send(in, picture);
            try h.slide(&self.open[0], in, read_rows, read_rows, .{ .before = 1 }, y);
        }
        try h.bendHere(y, .gelu, 0, read_rows * wide);
        try h.slide(&self.open[1], y, read_rows, n, .{ .before = 1, .stride = 2 }, z);
        try h.bendHere(z, .gelu, 0, n * wide);
        try h.s.add(z, self.places, n * wide);
        const in = try d.take(n * wide * hand.width(kind));
        const up = try d.take(n * hidden * 4);
        const bent = try d.take(n * hidden * hand.width(kind));
        for (&self.blocks) |*b| {
            try h.norm(z, n, wide, epsilon, b.first, kind, in);
            try b.attention.run(h, in, n, 0, made);
            try h.s.add(z, made, n * wide);
            try h.norm(z, n, wide, epsilon, b.second, kind, in);
            try h.apply(&b.up, in, n, 0, up, 0);
            try h.bend(up, .gelu, 0, 1, n * hidden, kind, bent);
            try h.apply(&b.down, bent, n, 0, made, 0);
            try h.s.add(z, made, n * wide);
            try d.breathe();
        }
        try h.norm(z, n, wide, epsilon, self.last, .f32, z);
        try d.get(std.mem.sliceAsBytes(out), z);
    }
};

test "singing: rows of words for so much sound" {
    const t = std.testing;
    // One second: 100 rows of the picture, 50 of words.
    try t.expectEqual(@as(usize, 50), Content.count(16_000));
    try t.expectEqual(@as(usize, 1), Content.count(frame));
    try t.expectEqual(@as(usize, 0), Content.count(100));
    try t.expectEqual(@as(usize, most), Content.count(60 * 16_000));
}
