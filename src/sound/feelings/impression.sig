//! What a recording's voice is like, as the 192 numbers that ZONOS3-Mini
//! reads: who speaks, and also in which mood. On the processor.
//!
//! The network is MECT-B2 (speaker recognition): eleven blocks, each of a few
//! small convolutions over pitch and time and one layer of a transformer
//! over the rows, then a weighted mean and spread over all rows.
//!
//! Written anew after transformers' modeling_zonos3_mini.py and
//! feature_extraction_zonos3_mini.py (Apache-2.0, The HuggingFace Team) and
//! AntSpeaker's backbones/mect.py (Apache-2.0, Copyright (c) 2026 Ant Group
//! Co., Ltd.); names as in Zyphra/ZONOS3-Mini's model.safetensors.
//!
//! A map lies [row][pitch][channel]: 2560 numbers a row however many of each
//! there are.
const std = @import("std");
const gen = @import("image_gen");
const numbers = @import("numbers.sig");
const thinker = @import("thinker.sig");
const ears = @import("../voices/ears.sig");
const Pool = @import("task_pool").Pool;
const Device = gen.device.Device;
const Dense = numbers.Dense;
const weights = gen.weights;

/// Samples a second that it hears.
pub const rate = 16_000;
/// Longer recordings are cut: a voice does not change after that.
pub const max_seconds = 20;
const rows = max_seconds * 100;
const likeness = thinker.likeness;
const pitches = 80;
const across = 2560;
const first_channels = 32;
/// The most numbers of a row between two convolutions.
const widest = 128 * pitches;
const inside = 64;
const heads = 4;
const lanes = inside / heads;
const taps = 113;
const experts = 4;
const narrow = 128;
const stages = 4;

const Shape = struct { stage: usize, block: usize, convolutions: usize, channels: usize, pitch_step: usize, time_step: usize, wider: usize };
const shapes = [_]Shape{
    .{ .stage = 0, .block = 0, .convolutions = 3, .channels = 32, .pitch_step = 1, .time_step = 1, .wider = 4 },
    .{ .stage = 0, .block = 1, .convolutions = 3, .channels = 32, .pitch_step = 1, .time_step = 1, .wider = 4 },
    .{ .stage = 1, .block = 0, .convolutions = 3, .channels = 64, .pitch_step = 2, .time_step = 1, .wider = 2 },
    .{ .stage = 1, .block = 1, .convolutions = 3, .channels = 64, .pitch_step = 1, .time_step = 2, .wider = 2 },
    .{ .stage = 1, .block = 2, .convolutions = 3, .channels = 64, .pitch_step = 1, .time_step = 2, .wider = 2 },
    .{ .stage = 1, .block = 3, .convolutions = 3, .channels = 64, .pitch_step = 1, .time_step = 2, .wider = 2 },
    .{ .stage = 2, .block = 0, .convolutions = 3, .channels = 128, .pitch_step = 2, .time_step = 1, .wider = 2 },
    .{ .stage = 2, .block = 1, .convolutions = 3, .channels = 128, .pitch_step = 1, .time_step = 2, .wider = 2 },
    .{ .stage = 2, .block = 2, .convolutions = 3, .channels = 128, .pitch_step = 1, .time_step = 2, .wider = 2 },
    .{ .stage = 2, .block = 3, .convolutions = 3, .channels = 128, .pitch_step = 1, .time_step = 2, .wider = 2 },
    .{ .stage = 2, .block = 4, .convolutions = 3, .channels = 128, .pitch_step = 1, .time_step = 2, .wider = 2 },
    .{ .stage = 3, .block = 0, .convolutions = 3, .channels = 256, .pitch_step = 2, .time_step = 1, .wider = 1 },
    .{ .stage = 3, .block = 1, .convolutions = 2, .channels = 256, .pitch_step = 1, .time_step = 2, .wider = 1 },
    .{ .stage = 3, .block = 2, .convolutions = 2, .channels = 256, .pitch_step = 1, .time_step = 2, .wider = 1 },
};

/// Times and plus, for each channel.
const Even = struct {
    times: []const f32 = &.{},
    plus: []const f32 = &.{},

    fn apply(e: *const Even, pool: *Pool, x: []f32, positive: bool) void {
        const Job = struct {
            e: *const Even,
            x: []f32,
            positive: bool,
            const each = 64;
            pub fn run(j: *const @This(), part: usize) void {
                const n = j.e.times.len;
                var at = part * each * n;
                const end: usize = @min(j.x.len, at + each * n);
                while (at < end) : (at += n) {
                    for (j.x[at..][0..n], j.e.times, j.e.plus) |*v, t, p| v.* = v.* * t + p;
                    if (j.positive) for (j.x[at..][0..n]) |*v| {
                        v.* = @max(v.*, 0);
                    };
                }
            }
        };
        const lines = x.len / e.times.len;
        pool.each((lines + Job.each - 1) / Job.each, &Job{ .e = e, .x = x, .positive = positive });
    }
};
/// Three pitches by three rows; each channel hears `per` of those before.
const Conv = struct {
    /// [pitch and time][which of `per`][channel]
    w: []const f32 = &.{},
    out: usize = 0,
    per: usize = 0,
    /// Channels that hear the same ones.
    share: usize = 0,
};
const Residual = struct {
    in: usize,
    out: usize,
    pitch_step: usize,
    time_step: usize,
    conv: [2]Conv,
    point: [2]Dense,
    even: [2]Even,
    way: ?Dense,
    way_even: Even,
};
const Block = struct {
    shape: Shape,
    residual: [3]Residual,
    reduce: Dense,
    reduce_even: Even,
    into: Dense,
    into_gain: []const f32,
    into_shift: []const f32,
    near: []const f32,
    near_shift: []const f32,
    near_even: Even,
    near_out: Dense,
    query: Dense,
    key: Dense,
    value: Dense,
    out: Dense,
    gain: [2][]const f32,
    shift: [2][]const f32,
    experts: Dense,
    gate: Dense,
    after: Dense,
    back: Dense,
};

const Room = struct {
    map: [rows * across]f32,
    a: [rows * widest]f32,
    b: [rows * widest]f32,
    c: [rows * widest]f32,
    d: [rows * widest]f32,
    mixed: [rows * across]f32,
    spare: [rows * across]f32,
};
/// Bytes that `open` wants, about 390 MB; only what a recording needs is
/// touched, and nothing stays in them.
pub const room_bytes = std.mem.alignForward(usize, @sizeOf(Room), 4096);

const Binder = struct {
    file: *const thinker.File,
    left: []f32,
    name: weights.Name = .{},

    fn line(b: *Binder, comptime name: []const u8, x: anytype, shape: []const u64) weights.Error![]const f32 {
        return numbers.plain(try b.file.tensor(try b.name.of("speaker_encoder." ++ name, x), shape));
    }
    fn take(b: *Binder, n: usize) weights.Error![]f32 {
        if (n > b.left.len) return weights.wrong("the voice's network is larger than it should be", .{});
        defer b.left = b.left[n..];
        return b.left[0..n];
    }
    fn dense(b: *Binder, comptime name: []const u8, x: anytype, outputs: usize, inputs: usize, comptime ones: usize, shifted: bool) weights.Error!Dense {
        const shape = [_]u64{ outputs, inputs, 1, 1 };
        return .{
            .w = try b.line(name ++ ".weight", x, shape[0 .. 2 + ones]),
            .shift = if (shifted) try b.line(name ++ ".bias", x, &.{outputs}) else &.{},
            .outputs = outputs,
            .inputs = inputs,
        };
    }
    /// A batch norm as it is used once all is learned.
    fn even(b: *Binder, comptime name: []const u8, x: anytype, n: usize) weights.Error!Even {
        const size = [_]u64{n};
        const gain = try b.line(name ++ ".weight", x, &size);
        const shift = try b.line(name ++ ".bias", x, &size);
        const mean = try b.line(name ++ ".running_mean", x, &size);
        const spread = try b.line(name ++ ".running_var", x, &size);
        const times = try b.take(n);
        const plus = try b.take(n);
        for (times, plus, gain, shift, mean, spread) |*t, *p, g, s, m, v| {
            t.* = g / @sqrt(v + 1e-5);
            p.* = s - m * t.*;
        }
        return .{ .times = times, .plus = plus };
    }
    fn conv(b: *Binder, comptime name: []const u8, x: anytype, out: usize, per: usize, share: usize) weights.Error!Conv {
        const w = try b.line(name ++ ".weight", x, &.{ out, per, 3, 3 });
        const to = try b.take(w.len);
        for (0..out) |o| for (0..per) |i| for (0..9) |k| {
            to[(k * per + i) * out + o] = w[(o * per + i) * 9 + k];
        };
        return .{ .w = to, .out = out, .per = per, .share = share };
    }
};

/// What it was taught: 5 MB, keep it static.
pub const Impression = struct {
    device: Device,
    room: *Room,
    stem: Conv,
    stem_shift: []const f32,
    stem_even: Even,
    block: [shapes.len]Block,
    stage_share: [stages][across]f32,
    pool_in: Dense,
    pool_out: Dense,
    even: Even,
    out: Dense,
    made: [1 << 20]f32,
    high: [rows * pitches]f32,

    /// `memory` may be used by others between two calls of `listen`.
    pub fn open(self: *Impression, file: *const thinker.File, pool: *Pool, memory: []align(4096) u8) weights.Error!void {
        std.debug.assert(memory.len >= room_bytes);
        self.device = Device.onProcessor(pool, &.{});
        self.room = @ptrCast(memory.ptr);
        var b: Binder = .{ .file = file, .left = &self.made };
        self.stem = try b.conv("stem_conv", .{}, first_channels, 1, first_channels);
        self.stem_shift = try b.line("stem_conv.bias", .{}, &.{first_channels});
        self.stem_even = try b.even("stem_norm", .{}, first_channels);
        var channels: usize = first_channels;
        for (&self.block, shapes) |*block, shape| {
            try bindBlock(&b, block, shape, channels);
            channels = shape.channels;
        }
        const share = try b.line("stage_weights", .{}, &.{ 1, stages, across, 1 });
        for (0..across) |i| {
            var four: [stages]f32 = undefined;
            for (&four, 0..) |*x, s| x.* = share[s * across + i];
            numbers.softmax(&four);
            for (four, 0..) |x, s| self.stage_share[s][i] = x;
        }
        self.pool_in = try b.dense("pooling.conv1", .{}, narrow, across, 1, true);
        self.pool_out = try b.dense("pooling.conv2", .{}, across, narrow, 1, true);
        self.even = try b.even("norm", .{}, 2 * across);
        self.out = try b.dense("proj", .{}, likeness, 2 * across, 0, false);
    }
    fn bindBlock(b: *Binder, block: *Block, shape: Shape, channels: usize) weights.Error!void {
        const at = .{ shape.stage, shape.block };
        const p = "stages.{d}.{d}.";
        const wide = shape.channels * shape.wider;
        block.shape = shape;
        for (block.residual[0..shape.convolutions], 0..) |*r, i| {
            const x = .{ shape.stage, shape.block, i };
            const q = p ++ "res_blocks.{d}.";
            const in = if (i == 0) channels else wide;
            const pitch_step = if (i == 0) shape.pitch_step else 1;
            const time_step = if (i == 0) shape.time_step else 1;
            const same = in == wide and pitch_step == 1 and time_step == 1;
            r.* = .{
                .in = in,
                .out = wide,
                .pitch_step = pitch_step,
                .time_step = time_step,
                .conv = .{ try b.conv(q ++ "conv1", x, wide, 1, wide / in), try b.conv(q ++ "conv2", x, wide, wide / in, wide / in) },
                .point = .{ try b.dense(q ++ "pointwise_conv1", x, wide, wide, 2, true), try b.dense(q ++ "pointwise_conv2", x, wide, wide, 2, true) },
                .even = .{ try b.even(q ++ "norm1", x, wide), try b.even(q ++ "norm2", x, wide) },
                .way = if (same) null else try b.dense(q ++ "shortcut.convolution", x, wide, in, 2, false),
                .way_even = if (same) .{} else try b.even(q ++ "shortcut.normalization", x, wide),
            };
        }
        if (shape.wider > 1) {
            block.reduce = try b.dense(p ++ "reduce_conv", at, shape.channels, wide, 2, true);
            block.reduce_even = try b.even(p ++ "reduce_norm", at, shape.channels);
        }
        const size = [_]u64{inside};
        block.into = try b.dense(p ++ "reduce_proj", at, inside, across, 1, true);
        block.into_gain = try b.line(p ++ "reduce_layer_norm.weight", at, &size);
        block.into_shift = try b.line(p ++ "reduce_layer_norm.bias", at, &size);
        block.near = try b.line(p ++ "pos_conv.conv.weight", at, &.{ inside, 1, taps });
        block.near_shift = try b.line(p ++ "pos_conv.conv.bias", at, &size);
        block.near_even = try b.even(p ++ "pos_conv.norm", at, inside);
        block.near_out = try b.dense(p ++ "pos_conv.proj", at, inside, inside, 1, true);
        block.query = try b.dense(p ++ "layer.attention.q_proj", at, inside, inside, 0, true);
        block.key = try b.dense(p ++ "layer.attention.k_proj", at, inside, inside, 0, true);
        block.value = try b.dense(p ++ "layer.attention.v_proj", at, inside, inside, 0, true);
        block.out = try b.dense(p ++ "layer.attention.out_proj", at, inside, inside, 0, true);
        block.gain = .{ try b.line(p ++ "layer.layer_norm.weight", at, &size), try b.line(p ++ "layer.final_layer_norm.weight", at, &size) };
        block.shift = .{ try b.line(p ++ "layer.layer_norm.bias", at, &size), try b.line(p ++ "layer.final_layer_norm.bias", at, &size) };
        block.experts = try b.dense(p ++ "layer.feed_forward.intermediate_dense.experts", at, experts * inside, inside, 0, false);
        block.gate = try b.dense(p ++ "layer.feed_forward.intermediate_dense.gate", at, experts, inside, 0, false);
        block.after = try b.dense(p ++ "layer.feed_forward.output_dense", at, inside, inside, 0, true);
        block.back = try b.dense(p ++ "expansion_proj", at, across, inside, 1, true);
    }

    /// A voice of 16,000 samples a second, a quarter of a second at least,
    /// to its numbers. The samples lie between -1 and 1.
    pub fn listen(self: *Impression, x: []const f32, out: *[likeness]f32) gen.device.Error!void {
        const heard = x[0..@min(x.len, max_seconds * rate)];
        const n = ears.likenessCount(heard.len);
        std.debug.assert(n > 2);
        const high = self.high[0 .. n * pitches];
        // (its rows were made from samples of 16 bits as they are)
        const loud = self.room.spare[0..heard.len];
        for (loud, heard) |*y, v| y.* = v * 32768;
        ears.kaldiRows(self.device.pool, loud, .hamming, high);
        return self.know(high, out);
    }
    /// Rows of 80 pitches to the voice's numbers.
    pub fn know(self: *Impression, high: []const f32, out: *[likeness]f32) gen.device.Error!void {
        const n = high.len / pitches;
        const pool = self.device.pool;
        const map = self.room.map[0 .. n * across];
        convolve(pool, &self.stem, high, n, pitches, 1, 1, 1, map);
        for (0..n * pitches) |i| for (map[i * first_channels ..][0..first_channels], self.stem_shift) |*y, s| {
            y.* += s;
        };
        self.stem_even.apply(pool, map, false);
        const mixed = self.room.mixed[0 .. n * across];
        @memset(mixed, 0);
        var channels: usize = first_channels;
        for (&self.block, 0..) |*b, i| {
            try self.go(b, n, channels);
            channels = b.shape.channels;
            if (i + 1 < shapes.len and shapes[i + 1].stage == b.shape.stage) continue;
            const share = &self.stage_share[b.shape.stage];
            for (0..n) |t| for (mixed[t * across ..][0..across], map[t * across ..][0..across], share) |*y, v, s| {
                y.* += v * s;
            };
        }
        // How much each row counts, for each number.
        const small = self.room.a[0 .. n * narrow];
        try self.pool_in.apply(&self.device, mixed, small);
        for (small) |*v| v.* = std.math.tanh(v.*);
        const counts = self.room.b[0 .. n * across];
        try self.pool_out.apply(&self.device, small, counts);
        var both: [2 * across]f32 = undefined;
        const Job = struct {
            x: []const f32,
            counts: []const f32,
            both: *[2 * across]f32,
            const each = 64;
            pub fn run(j: *const @This(), part: usize) void {
                const lines = j.x.len / across;
                for (part * each..(part + 1) * each) |i| {
                    var most = -std.math.inf(f32);
                    for (0..lines) |t| most = @max(most, j.counts[t * across + i]);
                    var sum: f64 = 0;
                    var mean: f64 = 0;
                    var square: f64 = 0;
                    for (0..lines) |t| {
                        const s: f64 = @exp(j.counts[t * across + i] - most);
                        const v: f64 = j.x[t * across + i];
                        sum += s;
                        mean += s * v;
                        square += s * v * v;
                    }
                    mean /= sum;
                    j.both[i] = @floatCast(mean);
                    j.both[across + i] = @floatCast(@sqrt(@max(1e-7, square / sum - mean * mean)));
                }
            }
        };
        pool.each(across / Job.each, &Job{ .x = mixed, .counts = counts, .both = &both });
        self.even.apply(pool, &both, false);
        try self.out.apply(&self.device, &both, out);
    }

    fn go(self: *Impression, b: *const Block, n: usize, channels: usize) gen.device.Error!void {
        const d = &self.device;
        const pool = d.pool;
        const room = self.room;
        var x: []f32 = room.map[0 .. n * across];
        var lines = n;
        var high = across / channels;
        for (b.residual[0..b.shape.convolutions]) |*r| {
            const more = (lines - 1) / r.time_step + 1;
            const up = (high - 1) / r.pitch_step + 1;
            const size = more * up * r.out;
            // The way around.
            const around = room.d[0..size];
            if (r.way) |*way| {
                const picked = room.b[0 .. more * up * r.in];
                for (0..more) |t| for (0..up) |f| @memcpy(picked[(t * up + f) * r.in ..][0..r.in], x[(t * r.time_step * high + f * r.pitch_step) * r.in ..][0..r.in]);
                try way.apply(d, picked, around);
                r.way_even.apply(pool, around, false);
            } else @memcpy(around, x);
            convolve(pool, &r.conv[0], x, lines, high, r.in, r.time_step, r.pitch_step, room.b[0..size]);
            try r.point[0].apply(d, room.b[0..size], room.c[0..size]);
            r.even[0].apply(pool, room.c[0..size], true);
            convolve(pool, &r.conv[1], room.c[0..size], more, up, r.out, 1, 1, room.b[0..size]);
            try r.point[1].apply(d, room.b[0..size], room.a[0..size]);
            r.even[1].apply(pool, room.a[0..size], true);
            x = room.a[0..size];
            for (x, around) |*y, v| y.* += v;
            lines = more;
            high = up;
        }
        const seen = room.c[0 .. lines * across];
        if (b.shape.wider > 1) {
            try b.reduce.apply(d, x, seen);
            b.reduce_even.apply(pool, seen, false);
        } else @memcpy(seen, x);

        const h = room.a[0 .. lines * inside];
        const w = room.b[0 .. lines * inside];
        try b.into.apply(d, seen, h);
        numbers.layerNorm(pool, h, inside, b.into_gain, b.into_shift, 1e-6);
        nearby(pool, b, h, w);
        b.near_even.apply(pool, w, false);
        numbers.bend(pool, w, numbers.gelu);
        const v = room.d[0 .. lines * inside];
        try b.near_out.apply(d, w, v);
        for (h, v) |*y, z| y.* += z;
        try self.attend(b, h, lines);
        numbers.layerNorm(pool, h, inside, b.gain[0], b.shift[0], 1e-6);
        try self.forward(b, h, lines);
        numbers.layerNorm(pool, h, inside, b.gain[1], b.shift[1], 1e-6);

        const back = room.b[0 .. lines * across];
        try b.back.apply(d, h, back);
        for (back, seen) |*y, z| y.* += z;
        for (0..n) |t| for (room.map[t * across ..][0..across], back[t / b.shape.time_step * across ..][0..across]) |*y, z| {
            y.* += z;
        };
    }
    fn attend(self: *Impression, b: *const Block, h: []f32, lines: usize) gen.device.Error!void {
        const d = &self.device;
        const room = self.room;
        const size = lines * inside;
        const q = room.b[0..size];
        const k = room.b[size..][0..size];
        const v = room.b[2 * size ..][0..size];
        const heard = room.d[0..size];
        try b.query.apply(d, h, q);
        try b.key.apply(d, h, k);
        try b.value.apply(d, h, v);
        const Job = struct {
            q: []const f32,
            k: []const f32,
            v: []const f32,
            out: []f32,
            lines: usize,
            pub fn run(j: *const @This(), t: usize) void {
                var share: [rows]f32 = undefined;
                const some = share[0..j.lines];
                for (0..heads) |i| {
                    const at = i * lanes;
                    const ask = j.q[t * inside + at ..][0..lanes];
                    for (some, 0..) |*s, o| s.* = numbers.dot(ask, j.k[o * inside + at ..][0..lanes]) * (1 / @sqrt(@as(f32, lanes)));
                    numbers.softmax(some);
                    const to = j.out[t * inside + at ..][0..lanes];
                    @memset(to, 0);
                    for (some, 0..) |s, o| numbers.addTimes(to, s, j.v[o * inside + at ..][0..lanes]);
                }
            }
        };
        d.pool.each(lines, &Job{ .q = q, .k = k, .v = v, .out = heard, .lines = lines });
        try b.out.apply(d, heard, q);
        for (h, q) |*y, z| y.* += z;
    }
    fn forward(self: *Impression, b: *const Block, h: []f32, lines: usize) gen.device.Error!void {
        const d = &self.device;
        const many = self.room.b[0 .. lines * experts * inside];
        const gate = self.room.d[0 .. lines * experts];
        try b.experts.apply(d, h, many);
        try b.gate.apply(d, h, gate);
        numbers.bend(d.pool, many, numbers.geluTanh);
        const one = self.room.spare[0 .. lines * inside];
        @memset(one, 0);
        for (0..lines) |t| {
            const share = gate[t * experts ..][0..experts];
            numbers.softmax(share);
            for (share, 0..) |s, e| numbers.addTimes(one[t * inside ..][0..inside], s, many[(t * experts + e) * inside ..][0..inside]);
        }
        // (bent twice, as it was taught)
        numbers.bend(d.pool, one, numbers.geluTanh);
        const more = self.room.b[0 .. lines * inside];
        try b.after.apply(d, one, more);
        for (h, more) |*y, z| y.* += z;
    }
};

/// 113 rows around each, every number for itself.
fn nearby(pool: *Pool, b: *const Block, x: []const f32, out: []f32) void {
    const Job = struct {
        b: *const Block,
        x: []const f32,
        out: []f32,
        pub fn run(j: *const @This(), t: usize) void {
            const lines = j.x.len / inside;
            const to = j.out[t * inside ..][0..inside];
            @memcpy(to, j.b.near_shift);
            const half = taps / 2;
            for (half -| t..@min(taps, lines + half - t)) |k| {
                const from = j.x[(t + k - half) * inside ..][0..inside];
                for (to, from, 0..) |*y, v, c| y.* += v * j.b.near[c * taps + k];
            }
        }
    };
    pool.each(x.len / inside, &Job{ .b = b, .x = x, .out = out });
}

/// x: [lines][high][in], out: [..][..][c.out], one row and one pitch of
/// nothing around.
fn convolve(pool: *Pool, c: *const Conv, x: []const f32, lines: usize, high: usize, in: usize, time_step: usize, pitch_step: usize, out: []f32) void {
    const Job = struct {
        c: *const Conv,
        x: []const f32,
        lines: usize,
        high: usize,
        in: usize,
        time_step: usize,
        pitch_step: usize,
        up: usize,
        out: []f32,
        pub fn run(j: *const @This(), t: usize) void {
            const n = j.c.out;
            // One channel hears one, both of the same number.
            const straight = j.c.per == 1 and j.in == n;
            for (0..j.up) |f| {
                const to = j.out[(t * j.up + f) * n ..][0..n];
                @memset(to, 0);
                for (0..3) |a| for (0..3) |b| {
                    const pitch = f * j.pitch_step + a;
                    const line = t * j.time_step + b;
                    if (pitch == 0 or pitch > j.high or line == 0 or line > j.lines) continue;
                    const from = j.x[((line - 1) * j.high + pitch - 1) * j.in ..][0..j.in];
                    for (0..j.c.per) |i| {
                        const w = j.c.w[((a * 3 + b) * j.c.per + i) * n ..][0..n];
                        if (straight) {
                            for (to, w, from) |*y, m, v| y.* += m * v;
                        } else for (to, w, 0..) |*y, m, o| {
                            y.* += m * from[o / j.c.share * j.c.per + i];
                        }
                    }
                };
            }
        }
    };
    const up = (high - 1) / pitch_step + 1;
    const more = (lines - 1) / time_step + 1;
    std.debug.assert(out.len == more * up * c.out);
    pool.each(more, &Job{ .c = c, .x = x, .lines = lines, .high = high, .in = in, .time_step = time_step, .pitch_step = pitch_step, .up = up, .out = out });
}

test "feelings impression: small convolutions with groups and steps" {
    const t = std.testing;
    var pool: Pool = .{};
    try pool.start(1);
    defer pool.stop();
    // Two channels of 3 rows by 2 pitches; four come out, two for each.
    var x: [3 * 2 * 2]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @floatFromInt(i);
    var w: [9 * 4]f32 = @splat(0);
    // The middle, times the channel's number, and the row before for the last.
    for (0..4) |o| w[4 * 4 + o] = @floatFromInt(o);
    w[3 * 4 + 3] = 1;
    const c: Conv = .{ .w = &w, .out = 4, .per = 1, .share = 2 };
    var out: [2 * 2 * 4]f32 = undefined;
    convolve(&pool, &c, &x, 3, 2, 2, 2, 1, &out);
    // Row 0, pitch 1: channels 2 and 3. Row 2, pitch 0: 8 and 9, before it 4 and 5.
    try t.expectEqualSlices(f32, &.{ 0, 2, 6, 9 }, out[4..8]);
    try t.expectEqualSlices(f32, &.{ 0, 8, 18, 27 + 5 }, out[8..12]);
}
