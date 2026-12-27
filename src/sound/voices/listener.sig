//! What is said, without who says it: sound to 25 numbers a second, each one
//! of 6561. This is the "S3 tokenizer" of CosyVoice 2 (paper 2412.10117).
//!
//! Layers and names after S3Tokenizer (Apache-2.0, "Copyright (c) (Mddct:
//! Dinghao Zhou)", s3tokenizer/model_v2.py) and Chatterbox's use of it (MIT
//! License, Copyright (c) 2025 Resemble AI, models/s3tokenizer), written
//! anew here.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("hand.sig");
const ears = @import("ears.sig");
const Hand = hand.Hand;
const Filter = hand.Filter;
pub const Error = hand.Error;

pub const wide = 1280;
pub const heads = 20;
const layers = 6;
const hidden = 4 * wide;
pub const per_second = 25;
/// Rows of ears.listenerRows for each number.
pub const rows_each = 4;
/// Rows read together at most: half a minute, as the network learned.
pub const most_rows = 3000;
pub const most = most_rows / rows_each;
pub const words = 6561;
const epsilon = 1e-5;

pub const Listener = struct {
    open: [2]Filter = undefined,
    blocks: [layers]Block = undefined,
    down: Filter = .{},

    const Block = struct { first: u64, attention: hand.Attention, second: u64, up: Filter, down: Filter };

    pub fn load(self: *Listener, l: *hand.Loader) Error!void {
        const e = "tokenizer.encoder.";
        self.open = .{ try l.filter(e, "conv1", true, wide, ears.listener_pitches, 3), try l.filter(e, "conv2", true, wide, wide, 3) };
        for (&self.blocks, 0..) |*b, i| {
            var name: gen.weights.Name = .{};
            const own = try name.of(e ++ "blocks.{d}.", .{i});
            b.* = .{
                .first = try l.affine(own, "attn_ln", wide, 1),
                .attention = .{
                    .qkv = try l.stack(own, &.{ "attn.query", "attn.key", "attn.value" }, &.{ true, false, true }, wide, wide),
                    .out = try l.matrix(own, "attn.out", true, wide, wide),
                    .heads = heads,
                    .memory = try l.vector(own, "attn.fsmn_block.weight", &.{ wide, 1, 31 }),
                    .memory_places = 31,
                },
                .second = try l.affine(own, "mlp_ln", wide, 1),
                .up = try l.matrix(own, "mlp.0", true, hidden, wide),
                .down = try l.matrix(own, "mlp.2", true, wide, hidden),
            };
        }
        self.down = try l.matrix("tokenizer.quantizer._codebook.", "project_down", true, 8, wide);
    }

    pub fn count(rows: usize) usize {
        // Two convolutions that take every second row, silence around.
        return (rows + rows_each - 1) / rows_each;
    }
    /// Rows of ears.listenerScale to numbers; the values before they are
    /// rounded go to `raw`, eight for each.
    pub fn hear(self: *const Listener, h: *const Hand, x: []const f32, raw: []f32, out: []u16) Error![]u16 {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const rows: u64 = x.len / ears.listener_pitches;
        std.debug.assert(rows != 0 and rows <= most_rows);
        const middle = (rows + 1) / 2;
        const n = (middle + 1) / 2;
        const y = try d.take(middle * wide * 4);
        const z = try d.take(n * wide * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(x.len * 4);
            try h.s.send(in, x);
            try h.slide(&self.open[0], in, rows, middle, .{ .before = 1, .stride = 2 }, y);
        }
        try h.bendHere(y, .gelu, 0, middle * wide);
        try h.slide(&self.open[1], y, middle, n, .{ .before = 1, .stride = 2 }, z);
        try h.bendHere(z, .gelu, 0, n * wide);

        const S = struct {
            var turns: [most * hand.lanes]f32 = undefined;
        };
        const half = hand.lanes / 2;
        for (0..@intCast(n)) |t| for (0..half) |k| {
            const angle = @as(f64, @floatFromInt(t)) * std.math.pow(f64, 10_000, -@as(f64, @floatFromInt(k)) / half);
            S.turns[(t * half + k) * 2] = @floatCast(@cos(angle));
            S.turns[(t * half + k) * 2 + 1] = @floatCast(@sin(angle));
        };
        const turns = try d.take(n * hand.lanes * 4);
        try h.s.send(turns, S.turns[0..@intCast(n * hand.lanes)]);
        const kind = h.kind();
        const read = try d.take(n * wide * hand.width(kind));
        const made = try d.take(n * wide * 4);
        const up = try d.take(n * hidden * 4);
        const bent = try d.take(n * hidden * hand.width(kind));
        for (&self.blocks) |*b| {
            try h.norm(z, n, wide, epsilon, b.first, kind, read);
            try b.attention.run(h, read, n, turns, made);
            try h.s.add(z, made, n * wide);
            try h.norm(z, n, wide, epsilon, b.second, kind, read);
            try h.apply(&b.up, read, n, 0, up, 0);
            try h.bend(up, .gelu, 0, 1, n * hidden, kind, bent);
            try h.apply(&b.down, bent, n, 0, made, 0);
            try h.s.add(z, made, n * wide);
            try d.breathe();
        }
        try h.narrow(z, n * wide, read);
        try h.apply(&self.down, read, n, 0, made, 0);
        const values = raw[0..@intCast(n * 8)];
        try d.get(std.mem.sliceAsBytes(values), made);
        for (out[0..@intCast(n)], 0..) |*o, i| o.* = number(values[i * 8 ..][0..8]);
        return out[0..@intCast(n)];
    }
};

/// Eight values, each to one of three steps ("Finite scalar quantization",
/// 2309.15505).
fn number(x: *const [8]f32) u16 {
    var sum: u16 = 0;
    var by: u16 = 1;
    for (x) |v| {
        const y = std.math.tanh(v) * 0.9990000128746033;
        sum += by * @as(u16, if (y > 0.5) 2 else if (y < -0.5) 0 else 1);
        by *%= 3;
    }
    return sum;
}

test "voices: three steps for each of eight values" {
    const t = std.testing;
    try t.expectEqual(@as(u16, 0), number(&@as([8]f32, @splat(-3))));
    try t.expectEqual(@as(u16, words - 1), number(&@as([8]f32, @splat(3))));
    try t.expectEqual(@as(u16, (words - 1) / 2), number(&@as([8]f32, @splat(0))));
    // tanh(0.55) lies above a half, tanh(0.54) below it
    try t.expectEqual(@as(u16, (words - 1) / 2 + 9), number(&.{ 0.54, -0.54, 0.551, 0, 0, 0, 0, 0 }));
    for ([_]usize{ 1, 4, 5, 3000 }, [_]usize{ 1, 1, 2, 750 }) |rows, n| try t.expectEqual(n, Listener.count(rows));
}
