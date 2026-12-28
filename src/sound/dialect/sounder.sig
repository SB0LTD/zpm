//! Sound to rows of loudness by pitch, and such rows to sound at 24 kHz: the
//! Vocos of charactr/vocos-mel-24khz with eight blocks (paper 2306.00814;
//! MIT License, Copyright (c) 2023 Charactr Inc.). Written after its makers'
//! models.py, modules.py, heads.py and feature_extractors.py and torchaudio's
//! melscale_fbanks (BSD-2-Clause).
//!
//! ../scene/sounder.sig is the same kind of network with other measures.
const std = @import("std");
const hand = @import("../voices/hand.sig");
const ears = @import("../voices/ears.sig");
const Pool = @import("task_pool").Pool;
const Hand = hand.Hand;
const Name = @import("image_gen").weights.Name;
const bytesOf = hand.width;
pub const Error = hand.Error;

pub const rate = 24_000;
pub const step = 256;
pub const size = 1024;
pub const bins = size / 2 + 1;
pub const bands = 100;
const wide = 512;
const hidden = 1536;
const count_blocks = 8;
const epsilon = 1e-6;
const loudest = 100;

const Block = struct {
    along: u64 = 0,
    along_bias: u64 = 0,
    norm: u64 = 0,
    up: hand.Filter = .{},
    down: hand.Filter = .{},
    gate: u64 = 0,
};

pub const Sounder = struct {
    embed: hand.Filter = .{},
    first: u64 = 0,
    blocks: [count_blocks]Block = @splat(.{}),
    last: u64 = 0,
    head: hand.Filter = .{},

    pub fn load(self: *Sounder, l: *hand.Loader) Error!void {
        self.embed = try l.filter("backbone.", "embed", true, wide, bands, 7);
        self.first = try l.affine("backbone.", "norm", wide, 1);
        for (&self.blocks, 0..) |*b, i| {
            var name: Name = .{};
            const own = try name.of("backbone.convnext.{d}.", .{i});
            b.* = .{
                .along = try l.vector(own, "dwconv.weight", &.{ wide, 1, 7 }),
                .along_bias = try l.vector(own, "dwconv.bias", &.{wide}),
                .norm = try l.affine(own, "norm", wide, 1),
                .up = try l.matrix(own, "pwconv1", true, hidden, wide),
                .down = try l.matrix(own, "pwconv2", true, wide, hidden),
                .gate = try l.vector(own, "gamma", &.{wide}),
            };
        }
        self.last = try l.affine("backbone.", "final_layer_norm", wide, 1);
        self.head = try l.matrix("head.", "out", true, 2 * bins, wide);
    }
    /// Memory for so many rows beside what stays.
    pub fn need(n: u64) u64 {
        return (n + 6) * wide * 4 * 6 + n * hidden * 8 + (40 << 20);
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
        const from = try d.take(n * bands * 4);
        const y = try d.take(n * wide * 4);
        const z = try d.take(n * wide * 4);
        const in = try d.take(n * wide * bytesOf(kind));
        try h.s.send(from, x);
        try h.slide(&self.embed, from, n, n, .{ .before = 3 }, y);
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
        }
        try h.norm(y, n, wide, epsilon, self.last, kind, in);
        try h.apply(&self.head, in, n, 0, large, 0);
        try d.get(std.mem.sliceAsBytes(out), large);
        try d.breathe();
    }
};

/// Samples that so many rows become: each row lies over the middle of a
/// place, so there is one place less between them than rows.
pub fn soundFor(n: usize) usize {
    return (n - 1) * step;
}
const Complex = [2]f32;

/// Rows of `hear` to sound. A row reaches over its neighbours; each sample is
/// divided by how much of all windows lies over it.
pub fn wavesToSound(rows: []const f32, out: []f32) void {
    const F = ears.Fourier(size);
    F.init();
    const n = rows.len / (2 * bins);
    std.debug.assert(n > 1 and rows.len == n * 2 * bins and out.len == soundFor(n));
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
        back(&x, &y);
        const start = r * step;
        for (y, F.hann, start..) |v, w, at| if (at >= size / 2 and at - size / 2 < out.len) {
            out[at - size / 2] += v * w;
        };
    }
    for (out, size / 2..) |*v, at| {
        var over: f32 = 0;
        for ((at + step) / step -| size / step..@min(n, at / step + 1)) |r| {
            const w = F.hann[at - r * step];
            over += w * w;
        }
        v.* /= over;
    }
}
/// The inverse of the real Fourier transform.
fn back(x: *const [bins]Complex, out: *[size]f32) void {
    const S = struct {
        var turns: [size / 2]Complex = undefined;
        var known = false;
    };
    if (!S.known) {
        for (&S.turns, 0..) |*t, k| {
            const angle = std.math.tau * @as(f64, @floatFromInt(k)) / size;
            t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
        }
        S.known = true;
    }
    var y: [size]Complex = undefined;
    for (0..size) |k| {
        var c = if (k < bins) x[k] else x[size - k];
        // (a real sound has no imaginary part at both ends)
        if (k == 0 or k == size / 2) c[1] = 0;
        if (k >= bins) c[1] = -c[1];
        y[@bitReverse(@as(u10, @intCast(k)))] = c;
    }
    var half: usize = 1;
    while (half < size) : (half *= 2) {
        const apart = size / (2 * half);
        var from: usize = 0;
        while (from < size) : (from += 2 * half) for (0..half) |k| {
            const t = S.turns[k * apart];
            const v = y[from + half + k];
            const b: Complex = .{ v[0] * t[0] - v[1] * t[1], v[0] * t[1] + v[1] * t[0] };
            const a = y[from + k];
            y[from + k] = .{ a[0] + b[0], a[1] + b[1] };
            y[from + half + k] = .{ a[0] - b[0], a[1] - b[1] };
        };
    }
    for (out, &y) |*o, c| o.* = c[0] / size;
}

pub fn rowsFor(samples: usize) usize {
    return samples / step + 1;
}
/// Rows of a recording at 24 kHz, as the painter reads them.
pub fn listen(pool: *Pool, x: []const f32, out: []f32) void {
    const F = ears.Fourier(size);
    F.init();
    const S = struct {
        var filters: [bands * bins]f32 = undefined;
        var known = false;
        fn mel(hz: f64) f64 {
            return 2595 * std.math.log10(1 + hz / 700);
        }
    };
    if (!S.known) {
        var edges: [bands + 2]f64 = undefined;
        for (&edges, 0..) |*e, i| e.* = 700 * (std.math.pow(f64, 10, S.mel(rate / 2) * @as(f64, @floatFromInt(i)) / @as(f64, bands + 1) / 2595) - 1);
        for (0..bands) |m| for (0..bins) |k| {
            const hz = @as(f64, @floatFromInt(k)) * rate / size;
            const up = (hz - edges[m]) / (edges[m + 1] - edges[m]);
            const down = (edges[m + 2] - hz) / (edges[m + 2] - edges[m + 1]);
            S.filters[m * bins + k] = @floatCast(@max(@as(f64, 0), @min(up, down)));
        };
        S.known = true;
    }
    std.debug.assert(x.len != 0 and out.len == rowsFor(x.len) * bands);
    const Job = struct {
        x: []const f32,
        out: []f32,
        filters: *const [bands * bins]f32,
        pub fn run(j: *const @This(), row: usize) void {
            var y: [size]f32 = undefined;
            const from = @as(i64, @intCast(row * step)) - size / 2;
            for (&y, F.hann, 0..) |*v, w, i| v.* = w * j.x[ears.folded(from + @as(i64, @intCast(i)), j.x.len)];
            var p: [bins]f32 = undefined;
            F.power(&y, &p);
            for (&p) |*v| v.* = @sqrt(v.*);
            for (j.out[row * bands ..][0..bands], 0..) |*o, m| {
                var sum: f32 = 0;
                for (p, j.filters[m * bins ..][0..bins]) |a, b| sum += a * b;
                o.* = @log(@max(sum, 1e-5));
            }
        }
    };
    pool.each(out.len / bands, &Job{ .x = x, .out = out, .filters = &S.filters });
}

test "dialects: waves to sound as the sum says" {
    const t = std.testing;
    const n = 7;
    const S = struct {
        var rows: [n * 2 * bins]f32 = undefined;
        var got: [soundFor(n)]f32 = undefined;
        var frames: [n][size]f64 = undefined;
    };
    @import("image_gen").schedule.noise(3, &S.rows);
    // A few waves are loud; the rest silent.
    for (0..n) |r| for (0..bins) |k| {
        if (k != 0 and k != 7 and k != 100 + r and k != bins - 1) S.rows[(r * 2) * bins + k] = -60;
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
    for ([_]usize{ 0, 1, 255, 256, 777, 1000, S.got.len - 1 }) |at| {
        var sum: f64 = 0;
        var over: f64 = 0;
        for (&S.frames, 0..) |*y, r| {
            const place = at + size / 2;
            if (place < r * step or place - r * step >= size) continue;
            const w = 0.5 - 0.5 * @cos(std.math.tau * @as(f64, @floatFromInt(place - r * step)) / size);
            sum += y[place - r * step] * w;
            over += w * w;
        }
        try t.expectApproxEqAbs(@as(f32, @floatCast(sum / over)), S.got[at], 3e-6);
    }
}
test "dialects: a tone is loudest in the band that holds it" {
    const t = std.testing;
    const S = struct {
        var pool: Pool = .{};
        var x: [4800]f32 = undefined;
        var out: [rowsFor(4800) * bands]f32 = undefined;
    };
    for (&S.x, 0..) |*v, i| v.* = 0.5 * @sin(std.math.tau * 1000 * @as(f32, @floatFromInt(i % 24)) / rate);
    listen(&S.pool, &S.x, &S.out);
    // 12 kHz are 3266.3 of this scale, 1000 Hz 1000.0: the bands lie 32.34
    // apart, the first in the middle of the second edge.
    const at = std.mem.findMax(f32, S.out[9 * bands ..][0..bands]);
    try t.expect(at == 29 or at == 30);
}
