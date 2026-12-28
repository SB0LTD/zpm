//! Latents of a scene to sound: the decoder of the Dasheng tokenizer, a
//! Vocos (paper 2306.00814) of twelve blocks. Written after its makers'
//! modeling_dasheng_tokenizer.py and vocos.py (Apache-2.0, Xiaomi's mispeech;
//! vocos.py after Vocos, MIT License, Copyright (c) 2023 Charactr Inc.).
//!
//! The network gives for each 20 ms how loud each wave is and where it
//! begins; waves become sound on this processor.
const std = @import("std");
const files = @import("files.sig");
const hand = @import("../voices/hand.sig");
const Hand = hand.Hand;
const Loader = files.Loader;
const Kept = files.Kept;
const bytesOf = hand.width;
pub const Error = files.Error;

pub const rate = 16_000;
pub const latent = 1280;
/// Rows of waves for each latent, and samples for each row.
const zoom = 2;
pub const step = 320;
/// Samples for each latent.
pub const frame = zoom * step;
/// Samples that a row reaches over.
pub const size = 1280;
pub const bins = size / 2 + 1;
/// Half of what a row reaches further than its step.
const beyond = (size - step) / 2;
const wide = 1280;
const hidden = 4 * wide;
const count_blocks = 12;
const epsilon = 1e-6;
const loudest = 100;

const Block = struct {
    along: u64 = 0,
    along_bias: u64 = 0,
    norm: u64 = 0,
    up: Kept = .{},
    down: Kept = .{},
    gate: u64 = 0,
};

pub const Sounder = struct {
    spread: hand.Filter = .{},
    embed: hand.Filter = .{},
    first: u64 = 0,
    blocks: [count_blocks]Block = @splat(.{}),
    last: u64 = 0,
    head: Kept = .{},

    pub fn load(self: *Sounder, l: *Loader) Error!void {
        const top = "decoder.backbone.";
        self.spread = try l.spread("upsampler", latent, latent, zoom);
        self.embed = try l.filter(top, "embed", wide, latent, 7);
        self.first = try l.affine(top, "norm", wide);
        for (&self.blocks, 0..) |*b, i| {
            var name: files.Name = .{};
            const own = try name.of(top ++ "convnext.{d}.", .{i});
            b.* = .{
                .along = try l.vector(own, "dwconv.weight", &.{ wide, 1, 7 }),
                .along_bias = try l.vector(own, "dwconv.bias", &.{wide}),
                .norm = try l.affine(own, "norm", wide),
                .up = try l.matrix(own, "pwconv1", true, hidden, wide),
                .down = try l.matrix(own, "pwconv2", true, wide, hidden),
                .gate = try l.vector(own, "gamma", &.{wide}),
            };
        }
        self.last = try l.affine(top, "final_layer_norm", wide);
        self.head = try l.matrix("decoder.head.", "out", true, 2 * bins, wide);
    }
    /// Memory for so many latents beside what stays.
    pub fn need(latents: u64) u64 {
        const n = latents * zoom;
        return n * wide * 4 * 5 + n * hidden * 8 + hidden * wide * 4 + (32 << 20) + 7 * wide * 8 + (8 << 20);
    }

    /// For each row how loud its waves are, as a logarithm, then where they
    /// begin: out[zoom * latents][2][bins].
    pub fn hear(self: *const Sounder, h: *const Hand, x: []const f32, out: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = d.operand;
        const latents: u64 = x.len / latent;
        const n = latents * zoom;
        std.debug.assert(n != 0 and x.len == latents * latent and out.len == n * 2 * bins);
        const y = try d.take(n * wide * 4);
        const z = try d.take(n * wide * 4);
        const in = try d.take(n * wide * bytesOf(kind));
        try h.s.send(y, x);
        try h.narrow(y, x.len, in);
        try h.apply(&self.spread, in, latents, 0, z, 0);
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
            try b.up.apply(h, in, n, large);
            try h.bend(large, .gelu, 0, 1, n * hidden, kind, both);
            try b.down.apply(h, both, n, z);
            try d.run(.add_gated, n * wide, .{ .p = .{ y, z, b.gate, 0, 0, 0 }, .n = .{ wide, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        try h.norm(y, n, wide, epsilon, self.last, kind, in);
        try self.head.apply(h, in, n, large);
        try d.get(std.mem.sliceAsBytes(out), large);
        try d.breathe();
    }
};

// ── Waves to sound ──────────────────────────────────────────────────────────

const Complex = [2]f32;
/// 1280 = 5 * 256: five transforms by halves, put together by hand.
const fifths = size / 256;

/// Rows of `hear` to `step` samples each. A row reaches over its neighbours;
/// each sample is divided by how much of all windows lies over it.
pub fn wavesToSound(rows: []const f32, out: []f32) void {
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
    const n = rows.len / (2 * bins);
    std.debug.assert(rows.len == n * 2 * bins and out.len == n * step);
    @memset(out, 0);
    for (0..n) |r| {
        const row = rows[r * 2 * bins ..][0 .. 2 * bins];
        var x: [bins]Complex = undefined;
        for (&x, row[0..bins], row[bins..]) |*c, m, p| {
            // (what is no number is left silent)
            const loud = if (std.math.isNan(m)) 0 else @min(loudest, @exp(m));
            const turn = if (std.math.isFinite(p)) p else 0;
            c.* = .{ loud * @cos(turn), loud * @sin(turn) };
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
    const quarter = size / fifths;
    var parts: [fifths][quarter]Complex = undefined;
    for (&parts, 0..) |*y, r| {
        for (0..quarter) |q| {
            const k = q * fifths + r;
            var c = if (k < bins) x[k] else x[size - k];
            // (a real sound has no imaginary part at both ends)
            if (k == 0 or k == size / 2) c[1] = 0;
            if (k >= bins) c[1] = -c[1];
            y[@bitReverse(@as(u8, @intCast(q)))] = c;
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
        for (&parts, 0..) |*y, r| sum += times(y[i % quarter], turns[(r * i) % size])[0];
        o.* = sum / size;
    }
}
inline fn times(a: Complex, b: Complex) Complex {
    return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
}

test "scenes: waves to sound as the sum says, and windows that cancel out" {
    const t = std.testing;
    const S = struct {
        var rows: [6 * 2 * bins]f32 = undefined;
        var got: [6 * step]f32 = undefined;
        var frames: [6][size]f64 = undefined;
    };
    @import("image_gen").schedule.noise(3, &S.rows);
    // A few waves are loud; the rest nearly silent.
    for (0..6) |r| for (0..bins) |k| {
        if (k != 0 and k != 7 and k != 100 + r and k != bins - 1) S.rows[(r * 2) * bins + k] = -40;
    };
    wavesToSound(&S.rows, &S.got);
    for (&S.frames, 0..) |*y, r| for (y, 0..) |*o, i| {
        o.* = 0;
        for ([_]usize{ 0, 7, 100 + r, bins - 1 }) |k| {
            const loud: f64 = @exp(@as(f64, S.rows[r * 2 * bins + k]));
            const turn: f64 = S.rows[(r * 2 + 1) * bins + k];
            const angle = std.math.tau * @as(f64, @floatFromInt((k * i) % size)) / size;
            o.* += if (k == 0 or k == bins - 1) loud * @cos(turn) * @cos(angle) else 2 * loud * @cos(turn + angle);
        }
        o.* /= size;
    };
    for ([_]usize{ 0, 1, 319, 320, 777, 1000, 6 * step - 1 }) |at| {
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
