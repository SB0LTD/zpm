//! Rows of loudness by pitch to sound at 24 kHz: the vocoder of SoulX-Singer
//! (Apache-2.0, Soul-AILab), a Vocos (paper 2306.00814; MIT License,
//! Copyright (c) 2023 Charactr Inc.) of thirty blocks. Written after its
//! makers' vocoder.py and convnext.py.
//!
//! The network gives for each 20 ms how loud each wave is and where it
//! begins; waves become sound on this processor. ../scene/sounder.sig is the
//! same kind of network with other measures.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const rows = @import("rows.sig");
const Hand = hand.Hand;
const Filter = hand.Filter;
const bytesOf = hand.width;
pub const Error = hand.Error;

pub const rate = 24_000;
const bands = rows.paint_bands;
/// Samples for each row, and those that a row reaches over.
pub const step = rows.paint_hop;
pub const size = 1920;
pub const bins = size / 2 + 1;
/// Half of what a row reaches further than its step.
const beyond = (size - step) / 2;
const wide = 1024;
const hidden = 4 * wide;
const count_blocks = 30;
const epsilon = 1e-6;
const loudest = 100;

const Block = struct {
    along: u64,
    along_bias: u64,
    norm: u64,
    up: Filter,
    down: Filter,
    gate: u64,
};

pub const Sounder = struct {
    embed: Filter = .{},
    first: u64 = 0,
    blocks: [count_blocks]Block = undefined,
    last: u64 = 0,
    head: Filter = .{},

    pub fn load(self: *Sounder, l: *hand.Loader) Error!void {
        const top = "vocoder.model.backbone.";
        self.embed = try l.filter(top, "embed", true, wide, bands, 7);
        self.first = try l.affine(top, "norm", wide, 1);
        for (&self.blocks, 0..) |*b, i| {
            var name: gen.weights.Name = .{};
            const own = try name.of(top ++ "convnext.{d}.", .{i});
            b.* = .{
                .along = try l.vector(own, "dwconv.weight", &.{ wide, 1, 7 }),
                .along_bias = try l.vector(own, "dwconv.bias", &.{wide}),
                .norm = try l.affine(own, "norm", wide, 1),
                .up = try l.matrix(own, "pwconv1", true, hidden, wide),
                .down = try l.matrix(own, "pwconv2", true, wide, hidden),
                .gate = try l.vector(own, "gamma", &.{wide}),
            };
        }
        self.last = try l.affine(top, "final_layer_norm", wide, 1);
        self.head = try l.matrix("vocoder.model.head.", "out", true, 2 * bins, wide);
    }
    /// Memory for so many rows beside what stays.
    pub fn need(n: u64) u64 {
        return n * wide * 4 * 5 + n * hidden * 8 + (32 << 20) + (4 << 20);
    }

    /// For each row how loud its waves are, as a logarithm, then where they
    /// begin: out[row][2][bins].
    pub fn hear(self: *const Sounder, h: *const Hand, x: []const f32, out: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = h.kind();
        const n: u64 = x.len / bands;
        std.debug.assert(n != 0 and x.len == n * bands and out.len == n * 2 * bins);
        const y = try d.take(n * wide * 4);
        const z = try d.take(n * wide * 4);
        const in = try d.take(n * wide * bytesOf(kind));
        try h.s.send(z, x);
        try h.slide(&self.embed, z, n, n, .{ .before = 3 }, y);
        try h.norm(y, n, wide, epsilon, self.first, .f32, y);
        // Three rows of nothing on both sides.
        const around = try d.take((n + 6) * wide * 4);
        try h.s.run(.clear, (n + 6) * wide, .{ .p = .{ around, 0, 0, 0, 0, 0 } });
        const large = try d.take(n * hidden * 4);
        const both = try d.take(n * hidden * bytesOf(kind));
        for (&self.blocks) |*b| {
            try h.s.copy(y, around + 3 * wide * 4, n * wide);
            try h.s.run(.along, n * wide, .{ .p = .{ around, b.along, b.along_bias, z, 0, 0 }, .n = .{ wide, 1, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try h.norm(z, n, wide, epsilon, b.norm, kind, in);
            try h.apply(&b.up, in, n, 0, large, 0);
            try h.bend(large, .gelu, 0, 1, n * hidden, kind, both);
            try h.apply(&b.down, both, n, 0, z, 0);
            try d.run(.add_gated, n * wide, .{ .p = .{ y, z, b.gate, 0, 0, 0 }, .n = .{ wide, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.breathe();
        }
        try h.norm(y, n, wide, epsilon, self.last, kind, in);
        try h.apply(&self.head, in, n, 0, large, 0);
        try d.get(std.mem.sliceAsBytes(out), large);
    }
};

// ── Waves to sound ──────────────────────────────────────────────────────────

const Complex = [2]f32;
/// 1920 = 15 * 128: fifteen transforms by halves, put together by hand.
const quarter = 128;
const parts = size / quarter;

/// Rows of `hear` to `step` samples each. A row reaches over its neighbours;
/// each sample is divided by how much of all windows lies over it.
pub fn wavesToSound(waves: []const f32, out: []f32) void {
    const S = struct {
        var turns: [size]Complex = undefined;
        var hann: [size]f32 = undefined;
        var known = false;
    };
    if (!S.known) {
        for (&S.turns, &S.hann, 0..) |*t, *w, i| {
            const angle = std.math.tau * @as(f64, @floatFromInt(i)) / size;
            t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
            w.* = @floatCast(0.5 - 0.5 * @cos(angle));
        }
        S.known = true;
    }
    const n = waves.len / (2 * bins);
    std.debug.assert(waves.len == n * 2 * bins and out.len == n * step);
    @memset(out, 0);
    for (0..n) |r| {
        const row = waves[r * 2 * bins ..][0 .. 2 * bins];
        var x: [bins]Complex = undefined;
        for (&x, row[0..bins], row[bins..]) |*c, m, p| {
            const loud = @min(loudest, @exp(m));
            c.* = .{ loud * @cos(p), loud * @sin(p) };
        }
        var y: [size]f32 = undefined;
        back(&x, &S.turns, &y);
        const start = r * step;
        for (y, S.hann, start..) |v, w, at| if (at >= beyond and at - beyond < out.len) {
            out[at - beyond] += v * w;
        };
    }
    for (out, beyond..) |*v, at| {
        var over: f32 = 0;
        const first = (at + step) -| size;
        for (first / step..@min(n, at / step + 1)) |r| {
            const i = at - r * step;
            if (i < size) over += S.hann[i] * S.hann[i];
        }
        v.* /= over;
    }
}
/// The inverse of the real Fourier transform: out[i] = 1 / size * the sum
/// over all k of x[k] e^(2 pi i k / size), where x[size - k] is x[k]
/// mirrored.
fn back(x: *const [bins]Complex, turns: *const [size]Complex, out: *[size]f32) void {
    var some: [parts][quarter]Complex = undefined;
    for (&some, 0..) |*y, r| {
        for (0..quarter) |q| {
            const k = q * parts + r;
            var c = if (k < bins) x[k] else x[size - k];
            // (a real sound has no imaginary part at both ends)
            if (k == 0 or k == size / 2) c[1] = 0;
            if (k >= bins) c[1] = -c[1];
            y[@bitReverse(@as(u7, @intCast(q)))] = c;
        }
        var half: usize = 1;
        while (half < quarter) : (half *= 2) {
            const apart = size / (2 * half);
            var from: usize = 0;
            while (from < quarter) : (from += 2 * half) for (0..half) |k| {
                const b = times(y[from + half + k], turns[k * apart]);
                const a = y[from + k];
                y[from + k] = .{ a[0] + b[0], a[1] + b[1] };
                y[from + half + k] = .{ a[0] - b[0], a[1] - b[1] };
            };
        }
    }
    for (out, 0..) |*o, i| {
        var sum: f32 = 0;
        for (&some, 0..) |*y, r| sum += times(y[i % quarter], turns[(r * i) % size])[0];
        o.* = sum / size;
    }
}
inline fn times(a: Complex, b: Complex) Complex {
    return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
}

test "singing: waves to sound as the sum says, and windows that cancel out" {
    const t = std.testing;
    const S = struct {
        var waves: [6 * 2 * bins]f32 = undefined;
        var got: [6 * step]f32 = undefined;
        var frames: [6][size]f64 = undefined;
    };
    gen.schedule.noise(3, &S.waves);
    // A few waves are loud; the rest nearly silent.
    for (0..6) |r| for (0..bins) |k| {
        if (k != 0 and k != 7 and k != 100 + r and k != bins - 1) S.waves[(r * 2) * bins + k] = -40;
    };
    wavesToSound(&S.waves, &S.got);
    for (&S.frames, 0..) |*y, r| for (y, 0..) |*o, i| {
        o.* = 0;
        for ([_]usize{ 0, 7, 100 + r, bins - 1 }) |k| {
            const loud: f64 = @exp(@as(f64, S.waves[r * 2 * bins + k]));
            const from: f64 = S.waves[(r * 2 + 1) * bins + k];
            const angle = std.math.tau * @as(f64, @floatFromInt((k * i) % size)) / size;
            o.* += if (k == 0 or k == bins - 1) loud * @cos(from) * @cos(angle) else 2 * loud * @cos(from + angle);
        }
        o.* /= size;
    };
    for ([_]usize{ 0, 1, 479, 480, 777, 1500, 6 * step - 1 }) |at| {
        var sum: f64 = 0;
        var over: f64 = 0;
        for (&S.frames, 0..) |*y, r| {
            const place = at + beyond;
            if (place < r * step or place - r * step >= size) continue;
            const w = 0.5 - 0.5 * @cos(std.math.tau * @as(f64, @floatFromInt(place - r * step)) / size);
            sum += y[place - r * step] * w;
            over += w * w;
        }
        try t.expectApproxEqAbs(@as(f32, @floatCast(sum / over)), S.got[at], 2e-6);
    }
}
