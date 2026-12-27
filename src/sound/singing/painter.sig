//! From noise to rows of loudness by pitch, 50 for a second, sung as in the
//! recording and by the voice of another one: the network of SoulX-Singer
//! (paper 2602.07803), "DiffLlama" with 22 layers.
//!
//! Layers, names and the way of the steps after its makers' llama.py,
//! flow_matching.py and decoder.py (Apache-2.0, Soul-AILab), parts of which
//! come from Amphion (MIT License, Copyright (c) 2023 Amphion); written anew
//! here.
//!
//!   the voice's rows, then noise + what is sung and how high -> 22 layers
//!   -> the way to go
//!
//! The rows of the voice are given as they are; only those behind them are
//! painted. With guidance each step is asked for a second time, without the
//! voice and without what is sung.
//!
//! There is a second file, "model-svc-mf.pt", with one matrix more, which
//! tells the network how far a step goes, so that four to eight are enough.
//! Its makers say nowhere how it is used. What is done for it here follows
//! an open request to their program by somebody else
//! (github.com/Soul-AILab/SoulX-Singer/pull/52).
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const rows = @import("rows.sig");
const nn = gen.nn;
const Hand = hand.Hand;
const Filter = hand.Filter;
const Name = gen.weights.Name;
const bytesOf = hand.width;
pub const Error = hand.Error || error{
    /// Numbers grew beyond what 16 bits hold.
    NotSound,
};

pub const bands = rows.paint_bands;
/// Numbers for each row that say what is sung.
pub const heard = 512;
/// Half a minute of the voice, and as much that is painted at a time.
pub const max_voice = 1500;
pub const max_rows = 1500;
const max_both = max_voice + max_rows;
pub const max_steps = 100;

const wide = 1024;
const hidden = 4 * wide;
const heads = wide / hand.lanes;
const layers = 22;
const norms = 2 * layers + 1;
const epsilon = 1e-6;
/// How much of what guidance adds in loudness is taken back.
const rescale = 0.75;

const Block = struct {
    attention: hand.Attention,
    /// What goes through the curve, and what it is multiplied with.
    gate: Filter,
    down: Filter,
};
/// Two matrices with a curve between them.
const Pair = struct {
    first: Filter = .{},
    second: Filter = .{},

    fn load(l: *hand.Loader, comptime name: []const u8, out: u64, in: u64) Error!Pair {
        return .{
            .first = try l.matrix(top, name ++ ".0", true, hidden, in),
            .second = try l.matrix(top, name ++ ".2", true, out, hidden),
        };
    }
    /// x[n][in] f32 to out[n][out] f32.
    fn run(p: *const Pair, h: *const Hand, x: u64, n: u64, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = h.kind();
        const in = try d.take(n * @max(p.first.in, hidden) * bytesOf(kind));
        const y = try d.take(n * hidden * 4);
        try h.narrow(x, n * p.first.in, in);
        try h.apply(&p.first, in, n, 0, y, 0);
        try h.bend(y, .silu, 0, 1, n * hidden, kind, in);
        try h.apply(&p.second, in, n, 0, out, 0);
    }
};
const top = "cfm_decoder.model.diff_estimator.";

/// What the network reads of a time: sines, then cosines.
pub fn waveRow(time: f64, out: *[wide]f32) void {
    const half = wide / 2;
    for (0..half) |i| {
        const angle = time * @exp(-@log(@as(f64, 10000)) * @as(f64, @floatFromInt(i)) / (half - 1));
        out[i] = @floatCast(@sin(angle));
        out[half + i] = @floatCast(@cos(angle));
    }
}

pub const Painter = struct {
    heard_in: Filter = .{},
    given_in: Pair = .{},
    rows_in: Pair = .{},
    time_in: Pair = .{},
    rows_out: Pair = .{},
    blocks: [layers]Block = undefined,
    /// From a time to how loud each channel is behind a norm.
    gains: [norms]Filter = undefined,
    /// Only in the file for few steps.
    span: Filter = .{},
    turns: u64 = 0,

    // Of the work at hand, on the device as long as its mark holds.
    steps: usize = 0,
    /// [norm][step][wide]
    gain: u64 = 0,
    /// A row for each of the voice's and of those that are painted, and one
    /// for nothing.
    given: u64 = 0,
    nothing: u64 = 0,

    pub fn load(self: *Painter, l: *hand.Loader) Error!void {
        self.heard_in = try l.matrix("cfm_decoder.model.", "cond_emb", true, wide, heard);
        self.given_in = try Pair.load(l, "cond_mlp", wide, wide);
        self.rows_in = try Pair.load(l, "mel_mlp", wide, bands);
        self.time_in = try Pair.load(l, "diff_step_mlp", wide, wide);
        self.rows_out = try Pair.load(l, "mel_out_mlp", bands, wide);
        for (&self.blocks, 0..) |*b, i| {
            var name: Name = .{};
            const own = try name.of(top ++ "layers.{d}.", .{i});
            b.* = .{
                .attention = .{
                    .qkv = try l.stack(own, &.{ "self_attn.q_proj", "self_attn.k_proj", "self_attn.v_proj" }, &.{ false, false, false }, wide, wide),
                    .out = try l.matrix(own, "self_attn.o_proj", false, wide, wide),
                    .heads = heads,
                },
                .gate = try l.stack(own, &.{ "mlp.gate_proj", "mlp.up_proj" }, &.{ false, false }, hidden, wide),
                .down = try l.matrix(own, "mlp.down_proj", false, wide, hidden),
            };
            self.gains[2 * i] = try l.matrix(own, "input_layernorm.to_weight", true, wide, wide);
            self.gains[2 * i + 1] = try l.matrix(own, "post_attention_layernorm.to_weight", true, wide, wide);
        }
        self.gains[2 * layers] = try l.matrix(top, "norm.to_weight", true, wide, wide);
        // (the file is read already when the memory is only counted)
        self.span = if (l.file.index.find(top ++ "interval.weight") == null) .{} else try l.matrix(top, "interval", false, wide, wide);
        self.turns = try l.h.d.take(max_both * hand.lanes * 4);
        if (l.count) return;
        const S = struct {
            var turns: [max_both * hand.lanes]f32 = undefined;
        };
        const half = hand.lanes / 2;
        for (0..max_both) |t| for (0..half) |k| {
            const angle = @as(f64, @floatFromInt(t)) * std.math.pow(f64, 10000, -@as(f64, @floatFromInt(k)) / half);
            S.turns[(t * half + k) * 2] = @floatCast(@cos(angle));
            S.turns[(t * half + k) * 2 + 1] = @floatCast(@sin(angle));
        };
        try l.h.s.send(self.turns, &S.turns);
    }
    /// Whether this is the file for few steps.
    pub fn quick(self: *const Painter) bool {
        return self.span.w != 0;
    }
    /// Memory for the largest work beside what stays.
    pub fn need(on_card: bool) u64 {
        const kind: u64 = if (on_card) 2 else 4;
        const n = max_both;
        const stays = norms * max_steps * wide * 4 + (n + 1) * wide * 4;
        const way = n * (3 * wide * 4 + hidden * kind + 2 * hidden * 4);
        // Queries, keys and values, sorted and made twice as wide.
        const attention = n * (3 * wide * 4 + 3 * 2 * wide * kind + 2 * wide * 4);
        // On the processor all scores are written down, 256 MB at a time.
        const scores: u64 = if (on_card) 0 else 2 * (257 << 20);
        return stays + way + attention + scores + (16 << 20);
    }

    /// What is the same for all steps. `heard_rows`: [row][heard] for the
    /// voice's rows and then for those that shall be painted. It lies on the
    /// device until the caller sets `used` back.
    pub fn begin(self: *Painter, h: *const Hand, heard_rows: []const f32, steps: usize) Error!void {
        const d = h.d;
        const n: u64 = heard_rows.len / heard;
        std.debug.assert(n != 0 and n <= max_both and steps != 0 and steps <= max_steps);
        self.steps = steps;
        self.gain = try d.take(norms * steps * wide * 4);
        self.given = try d.take(n * wide * 4);
        self.nothing = try d.take(wide * 4);
        {
            const mark = d.used;
            defer d.used = mark;
            const x = try d.take(n * wide * 4);
            const in = try d.take(n * heard * bytesOf(h.kind()));
            try h.s.send(x, heard_rows);
            try h.narrow(x, n * heard, in);
            try h.apply(&self.heard_in, in, n, 0, x, 0);
            try self.given_in.run(h, x, n, self.given);
            try h.s.run(.clear, wide, .{ .p = .{ x, 0, 0, 0, 0, 0 } });
            try self.given_in.run(h, x, 1, self.nothing);
        }
        try self.times(h);
    }
    /// The time in the middle of a step, or for few steps its start.
    pub fn timeOf(step: usize, steps: usize, few: bool) f64 {
        return (@as(f64, @floatFromInt(step)) + @as(f64, if (few) 0 else 0.5)) / @as(f64, @floatFromInt(steps));
    }
    fn times(self: *const Painter, h: *const Hand) Error!void {
        const S = struct {
            var waves: [max_steps * wide]f32 = undefined;
        };
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = self.steps;
        const x = try d.take(n * wide * 4);
        const y = try d.take(n * wide * 4);
        const in = try d.take(n * wide * bytesOf(h.kind()));
        for (0..self.steps) |i| waveRow(timeOf(i, self.steps, self.quick()), S.waves[i * wide ..][0..wide]);
        try h.s.send(x, S.waves[0..@intCast(n * wide)]);
        try self.time_in.run(h, x, n, y);
        if (self.quick()) {
            // How long a step is, less what it would be for none.
            var long: [wide]f32 = undefined;
            var none: [wide]f32 = undefined;
            waveRow(1 / @as(f64, @floatFromInt(self.steps)), &long);
            waveRow(0, &none);
            for (&long, none) |*v, z| v.* -= z;
            const one = try d.take(wide * 4);
            try h.s.send(one, &long);
            try h.narrow(one, wide, in);
            const row = try d.take(wide * 4);
            try h.apply(&self.span, in, 1, 0, row, 0);
            try h.s.bias(y, row, n, wide);
        }
        try h.narrow(y, n * wide, in);
        for (&self.gains, 0..) |*g, i| try h.apply(g, in, n, 0, self.gain + i * n * wide * 4, 0);
        try d.breathe();
    }

    /// x[row][bands] at a step to the way to go for its rows from `skip` on.
    /// With `given` the rows are the voice's and then those that are
    /// painted, else the painted ones alone.
    pub fn ask(self: *const Painter, h: *const Hand, x: []const f32, step: usize, given: bool, skip: usize, out: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = x.len / bands;
        std.debug.assert(n > skip and n <= max_both and step < self.steps and out.len == x.len - skip * bands);
        const kind = h.kind();
        const y = try d.take(n * wide * 4);
        const z = try d.take(n * wide * 4);
        try h.s.send(z, x);
        try self.rows_in.run(h, z, n, y);
        if (given) try h.s.add(y, self.given, n * wide) else try h.s.bias(y, self.nothing, n, wide);
        {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(n * hidden * bytesOf(kind));
            const large = try d.take(n * 2 * hidden * 4);
            for (&self.blocks, 0..) |*b, i| {
                try nn.normed(d, y, n, wide, epsilon, self.gainOf(2 * i, step), 0, in);
                try b.attention.run(h, in, n, self.turns, z);
                try h.s.add(y, z, n * wide);
                try nn.normed(d, y, n, wide, epsilon, self.gainOf(2 * i + 1, step), 0, in);
                try h.apply(&b.gate, in, n, 0, large, 0);
                try h.s.run(.gate, n * hidden, .{ .p = .{ large, in, 0, 0, 0, 0 }, .n = .{ hidden, nn.number(kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
                try h.apply(&b.down, in, n, 0, z, 0);
                try h.s.add(y, z, n * wide);
                try d.breathe();
            }
        }
        // (a norm to f32: rows_out makes it narrow itself)
        const rms = try d.take(n * 4);
        try d.run(.row_rms, n, .{ .p = .{ y, rms, 0, 0, 0, 0 }, .n = .{ wide, 1, wide, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
        try d.run(.scaled, n * wide, .{ .p = .{ y, rms, self.gainOf(2 * layers, step), 0, y, 0 }, .n = .{ wide, nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.rows_out.run(h, y, n, z);
        try d.get(std.mem.sliceAsBytes(out), z + skip * bands * 4);
    }
    fn gainOf(self: *const Painter, which: usize, step: usize) u64 {
        return self.gain + (which * self.steps + step) * wide * 4;
    }

    /// Goes one step. `x`: what is painted; `voice`: the rows before it.
    pub fn advance(self: *const Painter, h: *const Hand, voice: []const f32, x: []f32, step: usize, guidance: f32) Error!void {
        const S = struct {
            var both: [max_both * bands]f32 = undefined;
            var with: [max_rows * bands]f32 = undefined;
            var without: [max_rows * bands]f32 = undefined;
        };
        std.debug.assert(voice.len <= max_voice * bands and x.len <= max_rows * bands);
        const both = S.both[0 .. voice.len + x.len];
        @memcpy(both[0..voice.len], voice);
        @memcpy(both[voice.len..], x);
        const with = S.with[0..x.len];
        try self.ask(h, both, step, true, voice.len / bands, with);
        // (few steps have the guidance in their file already)
        if (guidance > 0 and !self.quick()) {
            const without = S.without[0..x.len];
            try self.ask(h, x, step, false, 0, without);
            guide(with, without, guidance);
        }
        const by = 1 / @as(f32, @floatFromInt(self.steps));
        for (x, with) |*v, w| {
            if (!std.math.isFinite(w)) return error.NotSound;
            v.* += by * w;
        }
    }
};

/// Further away from what comes without voice and song, and then mostly as
/// loud as before (paper 2305.08891, 3.4).
fn guide(with: []f32, without: []const f32, guidance: f32) void {
    const before = deviation(with);
    for (with, without) |*w, o| w.* += guidance * (w.* - o);
    const after = deviation(with);
    const by: f32 = @floatCast(if (after > 0) rescale * before / after + (1 - rescale) else 1);
    for (with) |*w| w.* *= by;
}
fn deviation(x: []const f32) f64 {
    var sum: f64 = 0;
    for (x) |v| sum += v;
    const mean = sum / @as(f64, @floatFromInt(x.len));
    var squares: f64 = 0;
    for (x) |v| squares += (v - mean) * (v - mean);
    return @sqrt(squares / @as(f64, @floatFromInt(x.len - 1)));
}

test "singing: guidance keeps a quarter of what it adds in loudness" {
    const t = std.testing;
    var x = [_]f32{ 1, -1, 2, -2 };
    // Away from nothing by 1: twice as much, of which 0.75 / 2 + 0.25 stay.
    guide(&x, &.{ 0, 0, 0, 0 }, 1);
    for (x, [_]f32{ 1.25, -1.25, 2.5, -2.5 }) |a, b| try t.expectApproxEqAbs(b, a, 1e-6);
}
test "singing: times of the steps, and their waves" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 0.5 / 32.0), Painter.timeOf(0, 32, false));
    try t.expectEqual(@as(f64, 0.75), Painter.timeOf(3, 4, true));
    var x: [wide]f32 = undefined;
    waveRow(0.5, &x);
    try t.expectApproxEqAbs(@as(f32, 0.47942554), x[0], 1e-7);
    try t.expectApproxEqAbs(@as(f32, 0.5 / 10000.0), x[wide / 2 - 1], 1e-9);
    try t.expectApproxEqAbs(@as(f32, 0.87758256), x[wide / 2], 1e-7);
}
