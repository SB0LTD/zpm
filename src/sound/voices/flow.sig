//! What is said, and who says it, to rows of loudness by pitch: CosyVoice 2's
//! flow (paper 2412.10117), as Chatterbox trained it.
//!
//! Layers and names after CosyVoice ("Copyright (c) 2024 Alibaba Inc
//! (authors: Xiang Lyu, Zhihao Du)", Apache-2.0: flow.py, flow_matching.py,
//! decoder.py, transformer/upsample_encoder.py), which builds on Matcha-TTS
//! (MIT License, Copyright (c) 2023 Shivam Mehta) and ESPnet (Apache-2.0),
//! in Chatterbox (MIT License, Copyright (c) 2025 Resemble AI,
//! models/s3gen); written anew here.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("hand.sig");
const ears = @import("ears.sig");
const likeness = @import("likeness.sig");
const listener = @import("listener.sig");
const nn = gen.nn;
const Hand = hand.Hand;
const Filter = hand.Filter;
const Tensor = gen.weights.Tensor;
pub const Error = hand.Error;

pub const pitches = ears.pitches;
/// Rows for each number of the listener.
pub const rows_each = 2;
/// Numbers read together at most, those of the voice's recording and a look
/// ahead included.
pub const most = 768;
pub const most_rows = most * rows_each;
/// Numbers a row depends on that come after it.
pub const ahead = 3;
pub const max_steps = 100;

const wide = 512;
const heads = 8;
const hidden = 2048;
const line = heads * hand.lanes;

/// Numbers to a rough picture of the sound.
pub const Reader = struct {
    /// Read where it lies in the file.
    words: Tensor = .{},
    open: Door = undefined,
    look: [2]Filter = undefined,
    first: [6]Layer = undefined,
    double: Filter = .{},
    second_open: Door = undefined,
    second: [4]Layer = undefined,
    last: u64 = 0,
    close: Filter = .{},
    /// Waves of the distances most_rows - 1 down to 1 - most_rows.
    distances: u64 = 0,

    const Door = struct { w: Filter, norm: u64 };
    const Layer = struct { first: u64, qkv: Filter, place: Filter, bias: u64, out: Filter, second: u64, up: Filter, down: Filter };

    fn door(l: *hand.Loader, prefix: []const u8) Error!Door {
        // (times the root of the width, which the network puts behind it)
        return .{ .w = try l.matrix(prefix, "0", true, wide, wide), .norm = try l.affine(prefix, "1", wide, @sqrt(@as(f32, wide))) };
    }
    fn layer(l: *hand.Loader, comptime group: []const u8, i: usize) Error!Layer {
        var name: gen.weights.Name = .{};
        const own = try name.of("flow.encoder." ++ group ++ ".{d}.", .{i});
        const first = try l.affine(own, "norm_mha", wide, 1);
        const qkv = try l.stack(own, &.{ "self_attn.linear_q", "self_attn.linear_k", "self_attn.linear_v" }, &.{ true, true, true }, line, wide);
        const place = try l.matrix(own, "self_attn.linear_pos", false, line, wide);
        // One block, the second behind the first.
        const bias = try l.vector(own, "self_attn.pos_bias_u", &.{ heads, hand.lanes });
        const other = try l.vector(own, "self_attn.pos_bias_v", &.{ heads, hand.lanes });
        std.debug.assert(other == bias + line * 4);
        return .{
            .first = first,
            .qkv = qkv,
            .place = place,
            .bias = bias,
            .out = try l.matrix(own, "self_attn.linear_out", true, wide, line),
            .second = try l.affine(own, "norm_ff", wide, 1),
            .up = try l.matrix(own, "feed_forward.w_1", true, hidden, wide),
            .down = try l.matrix(own, "feed_forward.w_2", true, wide, hidden),
        };
    }

    pub fn load(self: *Reader, l: *hand.Loader) Error!void {
        const e = "flow.encoder.";
        self.words = if (l.count) .{} else try l.file.tensor("flow.input_embedding.weight", &.{ listener.words, wide });
        self.open = try door(l, e ++ "embed.out.");
        self.look = .{ try l.filter(e, "pre_lookahead_layer.conv1", true, wide, wide, ahead + 1), try l.filter(e, "pre_lookahead_layer.conv2", true, wide, wide, 3) };
        for (&self.first, 0..) |*x, i| x.* = try layer(l, "encoders", i);
        self.double = try l.filter(e, "up_layer.conv", true, wide, wide, 5);
        self.second_open = try door(l, e ++ "up_embed.out.");
        for (&self.second, 0..) |*x, i| x.* = try layer(l, "up_encoders", i);
        self.last = try l.affine(e, "after_norm", wide, 1);
        self.close = try l.matrix("flow.", "encoder_proj", true, pitches, wide);
        const h = l.h;
        const kind = h.kind();
        self.distances = try h.d.take((2 * most_rows - 1) * wide * hand.width(kind));
        if (l.count) return;
        const S = struct {
            var row: [wide]f32 = undefined;
        };
        const mark = h.d.used;
        defer h.d.used = mark;
        const raw = try h.d.take((2 * most_rows - 1) * wide * 4);
        for (0..2 * most_rows - 1) |i| {
            const far = @as(f64, @floatFromInt(most_rows - 1)) - @as(f64, @floatFromInt(i));
            waves(far, &S.row);
            try h.s.send(raw + i * wide * 4, &S.row);
        }
        try h.narrow(raw, (2 * most_rows - 1) * wide, self.distances);
        try h.d.breathe();
    }

    /// Rows for the painter, [rows][80] f32, from numbers. The last `after`
    /// numbers only lead to it.
    pub fn read(self: *const Reader, h: *const Hand, numbers: []const u16, after: usize, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        std.debug.assert(numbers.len <= most and after < numbers.len);
        const S = struct {
            var rows: [most * wide]f32 = undefined;
        };
        for (numbers, 0..) |x, i| self.words.read(@as(u64, x) * wide, S.rows[i * wide ..][0..wide]);
        const n: u64 = numbers.len;
        const kind = h.kind();
        const x = try d.take(n * wide * 4);
        const y = try d.take(rows_each * n * wide * 4);
        const z = try d.take(n * wide * 4);
        const bent = try d.take(rows_each * n * wide * hand.width(kind));
        try h.s.send(y, S.rows[0..@intCast(n * wide)]);
        try enter(h, &self.open, y, n, bent, x);
        try h.slide(&self.look[0], x, n, n, .{}, y);
        try h.bendHere(y, .leaky, 0.01, n * wide);
        try h.slide(&self.look[1], y, n, n, .{ .before = 2 }, z);
        try h.s.add(x, z, n * wide);
        for (&self.first) |*l| try self.think(h, l, x, n);
        // Each row twice, then a convolution that sees only what came before.
        const twice = rows_each * n;
        const w = try d.take(twice * wide * 4);
        try h.slide(&self.double, x, n, twice, .{ .before = 4, .zoom = rows_each }, y);
        try enter(h, &self.second_open, y, twice, bent, w);
        for (&self.second) |*l| try self.think(h, l, w, twice);
        const kept = twice - rows_each * after;
        try h.norm(w, kept, wide, 1e-5, self.last, kind, bent);
        try h.apply(&self.close, bent, kept, 0, out, 0);
    }
    fn enter(h: *const Hand, a: *const Door, x: u64, rows: u64, room: u64, out: u64) Error!void {
        try h.narrow(x, rows * wide, room);
        try h.apply(&a.w, room, rows, 0, out, 0);
        try h.norm(out, rows, wide, 1e-5, a.norm, .f32, out);
    }

    /// x[rows][wide] f32, in place.
    fn think(self: *const Reader, h: *const Hand, l: *const Layer, x: u64, rows: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = h.kind();
        const bytes = hand.width(kind);
        const read_ = try d.take(rows * wide * bytes);
        const made = try d.take(rows * wide * 4);
        try h.norm(x, rows, wide, 1e-12, l.first, kind, read_);
        {
            const inside = d.used;
            defer d.used = inside;
            const y = try d.take(rows * 3 * line * 4);
            try h.apply(&l.qkv, read_, rows, 0, y, 0);
            const far = try d.take((2 * rows - 1) * line * 4);
            try h.apply(&l.place, self.distances + (most_rows - rows) * wide * bytes, 2 * rows - 1, 0, far, 0);
            // (the products want a multiple of 16)
            const keys = (rows + 15) / 16 * 16;
            const scores = try d.take(heads * rows * keys * 4);
            try h.run(.far, heads * rows * keys, .{
                .p = .{ y, far, l.bias, scores, 0, 0 },
                .n = .{ @intCast(rows), @intCast(keys), hand.lanes, heads, 3 * line, 0, 0, 0, 0, 0 },
                .f = .{ 1 / @sqrt(@as(f32, hand.lanes)), 0 },
            });
            try h.s.run(.shares, heads * rows, .{ .p = .{ scores, 0, 0, 0, 0, 0 }, .n = .{ @intCast(keys), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            const shares = try d.take(heads * rows * keys * bytes);
            try h.narrow(scores, heads * rows * keys, shares);
            const values = try d.take(line * keys * bytes);
            try h.run(.columns, line * keys, .{ .p = .{ y, values, 0, 0, 0, 0 }, .n = .{ @intCast(rows), @intCast(keys), 3 * line, 2 * line, nn.number(kind), 0, 0, 0, 0, 0 } });
            for (0..heads) |head| try d.multiply(.{
                .rows = rows,
                .inner = keys,
                .columns = hand.lanes,
                .x = shares + head * rows * keys * bytes,
                .w = values + head * hand.lanes * keys * bytes,
                .out = made + head * hand.lanes * 4,
                .out_line = line,
                .kind = kind,
            });
            try h.narrow(made, rows * line, read_);
            try h.apply(&l.out, read_, rows, 0, made, 0);
            try h.s.add(x, made, rows * wide);
        }
        try h.norm(x, rows, wide, 1e-12, l.second, kind, read_);
        const up = try d.take(rows * hidden * 4);
        const bent = try d.take(rows * hidden * bytes);
        try h.apply(&l.up, read_, rows, 0, up, 0);
        try h.bend(up, .silu, 0, 1, rows * hidden, kind, bent);
        try h.apply(&l.down, bent, rows, 0, made, 0);
        try h.s.add(x, made, rows * wide);
        try d.breathe();
    }
};

/// Sine and cosine in turn of a distance, 256 waves of falling speed.
fn waves(far: f64, out: *[wide]f32) void {
    for (0..wide / 2) |k| {
        const angle = far * @exp(-@as(f64, @floatFromInt(2 * k)) * @log(10_000.0) / wide);
        out[2 * k] = @floatCast(@sin(angle));
        out[2 * k + 1] = @floatCast(@cos(angle));
    }
}

/// Noise to rows of loudness by pitch, in steps.
pub const Painter = struct {
    time: [2]Filter = undefined,
    down: Stage = undefined,
    down_close: Filter = .{},
    middle: [12]Stage = undefined,
    up: Stage = undefined,
    up_close: Filter = .{},
    last: Turn = undefined,
    close: Filter = .{},

    const inner = 256;
    const read_width = 4 * pitches;
    const time_width = 1024;
    const stages = 14;
    /// A convolution that sees only what came before, a norm, a curve.
    const Turn = struct { w: Filter, norm: u64 };
    const Block = struct { first: u64, attention: hand.Attention, second: u64, up: Filter, down: Filter };
    const Stage = struct { one: Turn, two: Turn, time: Filter, around: Filter, blocks: [4]Block };

    fn turn(l: *hand.Loader, prefix: []const u8, comptime name: []const u8, in: u64) Error!Turn {
        return .{ .w = try l.filter(prefix, name ++ "0", true, inner, in, 3), .norm = try l.affine(prefix, name ++ "2", inner, 1) };
    }
    fn stage(l: *hand.Loader, group: []const u8, in: u64) Error!Stage {
        var name: gen.weights.Name = .{};
        const own = try name.of("flow.decoder.estimator.{s}.0.", .{group});
        var x: Stage = .{
            .one = try turn(l, own, "block1.block.", in),
            .two = try turn(l, own, "block2.block.", inner),
            .time = try l.matrix(own, "mlp.1", true, inner, time_width),
            .around = try l.matrix(own, "res_conv", true, inner, in),
            .blocks = undefined,
        };
        for (&x.blocks, 0..) |*b, i| {
            var other: gen.weights.Name = .{};
            const its = try other.of("flow.decoder.estimator.{s}.1.{d}.", .{ group, i });
            b.* = .{
                .first = try l.affine(its, "norm1", inner, 1),
                .attention = .{
                    .qkv = try l.stack(its, &.{ "attn1.to_q", "attn1.to_k", "attn1.to_v" }, &.{ false, false, false }, line, inner),
                    .out = try l.matrix(its, "attn1.to_out.0", true, inner, line),
                    .heads = heads,
                },
                .second = try l.affine(its, "norm3", inner, 1),
                .up = try l.matrix(its, "ff.net.0.proj", true, 4 * inner, inner),
                .down = try l.matrix(its, "ff.net.2", true, inner, 4 * inner),
            };
        }
        return x;
    }

    pub fn load(self: *Painter, l: *hand.Loader) Error!void {
        const e = "flow.decoder.estimator.";
        self.time = .{ try l.matrix(e, "time_mlp.linear_1", true, time_width, read_width), try l.matrix(e, "time_mlp.linear_2", true, time_width, time_width) };
        self.down = try stage(l, "down_blocks.0", read_width);
        self.down_close = try l.filter(e, "down_blocks.0.2", true, inner, inner, 3);
        for (&self.middle, 0..) |*x, i| {
            var name: gen.weights.Name = .{};
            x.* = try stage(l, try name.of("mid_blocks.{d}", .{i}), inner);
        }
        self.up = try stage(l, "up_blocks.0", 2 * inner);
        self.up_close = try l.filter(e, "up_blocks.0.2", true, inner, inner, 3);
        self.last = try turn(l, e, "final_block.block.", inner);
        self.close = try l.matrix(e, "final_proj", true, pitches, inner);
    }

    pub const Ask = struct {
        /// Rows of `Reader.read`, on this processor.
        rough: []const f32,
        /// The voice's 80 numbers.
        voice: *const [pitches]f32,
        /// The rows that are there already, first of all of them.
        there: []const f32,
        /// How far it goes on from what the network says without the voice and
        /// the words towards what it says with them; 0: as it says at once.
        guidance: f32,
        /// The two halves of that way: from everybody's voice to this one, and
        /// from no words to these. 1 and 1 are the whole way in one.
        similarity: f32 = 1,
        clarity: f32 = 1,
        /// The numbers of a voice that is nobody's in particular
        /// (`Voice.middle`); needed where the halves differ.
        plain: ?*const [pitches]f32 = null,
        steps: usize,
        /// Told after each step.
        context: ?*anyopaque = null,
        say: ?*const fn (*anyopaque, usize) error{Cancelled}!void = null,
    };
    /// How much of each answer goes into a step: of the one with everything
    /// that is known, of the one with the words but everybody's voice, of the
    /// one with nothing. Together 1. With the answers a, p and n this is
    /// a + guidance * (similarity * (a - p) + clarity * (p - n)), and with
    /// equal halves p falls out: the usual guidance.
    pub fn weigh(guidance: f32, similarity: f32, clarity: f32) [3]f32 {
        return .{ 1 + guidance * similarity, guidance * (clarity - similarity), -guidance * clarity };
    }
    /// x: noise that becomes the rows, [rows][80].
    pub fn paint(self: *const Painter, h: *const Hand, a: *const Ask, x: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const S = struct {
            var in: [most_rows * read_width]f32 = undefined;
            var said: [most_rows * pitches]f32 = undefined;
            var way: [most_rows * pitches]f32 = undefined;
        };
        const rows = x.len / pitches;
        std.debug.assert(rows <= most_rows and a.rough.len == x.len and a.there.len <= x.len and a.steps >= 1 and a.steps <= max_steps);
        var when: [max_steps + 1]f64 = undefined;
        for (when[0 .. a.steps + 1], 0..) |*t, i| t.* = moment(i, a.steps);
        const times = try d.take(stages * a.steps * inner * 4);
        try self.clock(h, when[0..a.steps], times);
        const in = try d.take(rows * read_width * 4);
        const out = try d.take(rows * pitches * 4);
        const weights = weigh(a.guidance, a.similarity, a.clarity);
        std.debug.assert(weights[1] == 0 or a.plain != null);
        const way = S.way[0..x.len];
        for (0..a.steps) |step| {
            @memset(way, 0);
            for ([_]enum { all, plain, none }{ .all, .plain, .none }, weights) |known, weight| {
                if (weight == 0) continue;
                for (0..rows) |r| {
                    const to = S.in[r * read_width ..][0..read_width];
                    @memcpy(to[0..pitches], x[r * pitches ..][0..pitches]);
                    @memset(to[pitches..], 0);
                    if (known == .none) continue;
                    @memcpy(to[pitches..][0..pitches], a.rough[r * pitches ..][0..pitches]);
                    @memcpy(to[2 * pitches ..][0..pitches], if (known == .plain) a.plain.? else a.voice);
                    if (known == .all and r * pitches < a.there.len) @memcpy(to[3 * pitches ..][0..pitches], a.there[r * pitches ..][0..pitches]);
                }
                try h.s.send(in, S.in[0 .. rows * read_width]);
                try self.ask(h, in, rows, times + step * inner * 4, a.steps, out);
                try d.get(std.mem.sliceAsBytes(S.said[0..x.len]), out);
                for (way, S.said[0..x.len]) |*v, some| v.* += weight * some;
                try d.breathe();
            }
            const dt: f32 = @floatCast(when[step + 1] - when[step]);
            for (x, way) |*v, some| v.* += dt * some;
            if (a.say) |f| try f(a.context.?, step + 1);
        }
    }
    /// When a step begins: slowly at first.
    pub fn moment(i: usize, steps: usize) f64 {
        return 1 - @cos(@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps)) * std.math.pi / 2);
    }
    /// What each stage adds at each step: out[stage][step][inner].
    fn clock(self: *const Painter, h: *const Hand, when: []const f64, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const S = struct {
            var x: [max_steps * read_width]f32 = undefined;
        };
        const half = read_width / 2;
        for (when, 0..) |t, i| for (0..half) |k| {
            const angle = 1000 * t * @exp(-@as(f64, @floatFromInt(k)) * @log(10_000.0) / (half - 1));
            S.x[i * read_width + k] = @floatCast(@sin(angle));
            S.x[i * read_width + half + k] = @floatCast(@cos(angle));
        };
        const n = when.len;
        const kind = h.kind();
        const a = try d.take(n * time_width * 4);
        const b = try d.take(n * time_width * hand.width(kind));
        try h.s.send(a, S.x[0 .. n * read_width]);
        try h.narrow(a, n * read_width, b);
        try h.apply(&self.time[0], b, n, 0, a, 0);
        try h.bend(a, .silu, 0, 1, n * time_width, kind, b);
        try h.apply(&self.time[1], b, n, 0, a, 0);
        try h.bend(a, .mish, 0, 1, n * time_width, kind, b);
        const each = n * inner * 4;
        try h.apply(&self.down.time, b, n, 0, out, 0);
        for (&self.middle, 1..) |*x, i| try h.apply(&x.time, b, n, 0, out + i * each, 0);
        try h.apply(&self.up.time, b, n, 0, out + (stages - 1) * each, 0);
    }

    /// The network once: in[rows][320] to out[rows][80]. What stage k adds
    /// lies at times + k * steps * inner numbers.
    fn ask(self: *const Painter, h: *const Hand, in: u64, rows: u64, times: u64, steps: usize, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n = rows * inner;
        const each = steps * inner * 4;
        const early = try d.take(n * 4);
        const x = try d.take(n * 4);
        const y = try d.take(n * 4);
        const both = try d.take(2 * n * 4);
        try pass(h, &self.down, in, rows, times, early);
        try h.slide(&self.down_close, early, rows, rows, .{ .before = 2 }, x);
        for (&self.middle, 1..) |*s, i| {
            try pass(h, s, if (i % 2 == 1) x else y, rows, times + i * each, if (i % 2 == 1) y else x);
        }
        comptime std.debug.assert(@as(usize, @typeInfo(@FieldType(Painter, "middle")).array.len) % 2 == 0);
        try h.run(.beside, 2 * n, .{ .p = .{ x, early, both, 0, 0, 0 }, .n = .{ inner, inner, 0, 0, 0, 0, 0, 0, 0, 0 } });
        try pass(h, &self.up, both, rows, times + (stages - 1) * each, y);
        try h.slide(&self.up_close, y, rows, rows, .{ .before = 2 }, x);
        try bend(h, &self.last, x, rows, y);
        const read_ = try d.take(n * hand.width(h.kind()));
        try h.narrow(y, n, read_);
        try h.apply(&self.close, read_, rows, 0, out, 0);
    }
    fn bend(h: *const Hand, t: *const Turn, x: u64, rows: u64, out: u64) Error!void {
        try h.slide(&t.w, x, rows, rows, .{ .before = 2 }, out);
        try h.norm(out, rows, inner, 1e-5, t.norm, .f32, out);
        try h.bendHere(out, .mish, 0, rows * inner);
    }
    /// in[rows][stage's width] to x[rows][inner]
    fn pass(h: *const Hand, s: *const Stage, in: u64, rows: u64, time: u64, x: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n = rows * inner;
        const kind = h.kind();
        const made = try d.take(n * 4);
        try bend(h, &s.one, in, rows, made);
        try h.s.bias(made, time, rows, inner);
        try bend(h, &s.two, made, rows, x);
        const read_ = try d.take(rows * @max(inner, s.around.in) * hand.width(kind));
        try h.narrow(in, rows * s.around.in, read_);
        try h.apply(&s.around, read_, rows, 0, made, 0);
        try h.s.add(x, made, n);
        const up = try d.take(4 * n * 4);
        const bent = try d.take(4 * n * hand.width(kind));
        for (&s.blocks) |*b| {
            try h.norm(x, rows, inner, 1e-5, b.first, kind, read_);
            try b.attention.run(h, read_, rows, 0, made);
            try h.s.add(x, made, n);
            try h.norm(x, rows, inner, 1e-5, b.second, kind, read_);
            try h.apply(&b.up, read_, rows, 0, up, 0);
            try h.bend(up, .gelu, 0, 1, 4 * n, kind, bent);
            try h.apply(&b.down, bent, rows, 0, made, 0);
            try h.s.add(x, made, n);
        }
    }
};

/// What the painter takes of a likeness: its direction through a matrix.
pub const Voice = struct {
    w: [pitches * likeness.values]f32 = undefined,
    bias: [pitches]f32 = undefined,

    pub fn load(self: *Voice, l: *hand.Loader) Error!void {
        if (l.count) return;
        (try l.file.tensor("flow.spk_embed_affine_layer.weight", &.{ pitches, likeness.values })).read(0, &self.w);
        (try l.file.tensor("flow.spk_embed_affine_layer.bias", &.{pitches})).read(0, &self.bias);
    }
    pub fn of(self: *const Voice, x: *const [likeness.values]f32, out: *[pitches]f32) void {
        var sum: f64 = 0;
        for (x) |v| sum += @as(f64, v) * v;
        const by: f32 = @floatCast(1 / @max(1e-12, @sqrt(sum)));
        for (out, self.bias, 0..) |*y, b, i| {
            y.* = b;
            for (x, self.w[i * likeness.values ..][0..likeness.values]) |v, w| y.* += v * by * w;
        }
    }
    /// The same for the mean of many people's directions, which is shorter
    /// than any of them.
    pub fn middle(self: *const Voice, mean: *const [likeness.values]f32, out: *[pitches]f32) void {
        for (out, self.bias, 0..) |*y, b, i| {
            y.* = b;
            for (mean, self.w[i * likeness.values ..][0..likeness.values]) |v, w| y.* += v * w;
        }
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "voices: steps begin slowly and end at one" {
    try testing.expectEqual(@as(f64, 0), Painter.moment(0, 10));
    try testing.expectApproxEqAbs(@as(f64, 1), Painter.moment(10, 10), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.2928932), Painter.moment(5, 10), 1e-7);
}

test "voices: the halves of the guidance make the whole" {
    // What each of three networks' answers counts, worked out by hand.
    for ([_][3]f32{ .{ 0.7, 1, 1 }, .{ 0.7, 1.5, 0.5 }, .{ 1, 0, 2 }, .{ 0, 2, 0 } }, [_][3]f32{ .{ 1.7, 0, -0.7 }, .{ 2.05, -0.7, -0.35 }, .{ 1, 2, -2 }, .{ 1, 0, 0 } }) |a, want| {
        const got = Painter.weigh(a[0], a[1], a[2]);
        for (got, want) |x, y| try testing.expectApproxEqAbs(y, x, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 1), got[0] + got[1] + got[2], 1e-6);
    }
    // Exactly nothing, so that the third way is not walked for nothing.
    try testing.expectEqual(@as(f32, 0), Painter.weigh(0.7, 1, 1)[1]);
}

test "voices: attention with distances, by hand" {
    const kernels = @import("kernels.sig");
    const n = 5;
    const keys = 16;
    const S = struct {
        var x: [n * 3 * line]f32 = undefined;
        var r: [(2 * n - 1) * line]f32 = undefined;
        var uv: [2 * line]f32 = undefined;
        var got: [heads * n * keys]f32 = undefined;
    };
    const h = try hand.Bench.hand();
    gen.schedule.noise(1, &S.x);
    gen.schedule.noise(2, &S.r);
    gen.schedule.noise(3, &S.uv);
    const out = try h.d.take(S.got.len * 4);
    try h.run(.far, S.got.len, kernels.Args{
        .p = .{ try hand.Bench.send(&S.x), try hand.Bench.send(&S.r), try hand.Bench.send(&S.uv), out, 0, 0 },
        .n = .{ n, keys, hand.lanes, heads, 3 * line, 0, 0, 0, 0, 0 },
        .f = .{ 0.125, 0 },
    });
    try hand.Bench.get(&S.got, out);
    for ([_][3]usize{ .{ 0, 0, 0 }, .{ 3, 1, 4 }, .{ 7, 4, 0 }, .{ 5, 2, 2 } }) |c| {
        const head, const q, const k = c;
        var sum: f64 = 0;
        for (0..hand.lanes) |l| {
            const at = head * hand.lanes + l;
            const own: f64 = S.x[q * 3 * line + at];
            sum += (own + S.uv[at]) * S.x[k * 3 * line + line + at];
            // Distance q - k lies at row n - 1 - (q - k).
            sum += (own + S.uv[line + at]) * S.r[(n - 1 + k - q) * line + at];
        }
        try testing.expectApproxEqAbs(@as(f32, @floatCast(sum / 8)), S.got[(head * n + q) * keys + k], 1e-4);
    }
    try testing.expect(S.got[n] < -1e38);
}
