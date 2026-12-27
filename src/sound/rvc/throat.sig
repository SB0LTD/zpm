//! What one voice speaks with: HiFi-GAN (paper 2010.05646), told how high as
//! a tone (NSF-HiFiGAN, github.com/openvpi/vocoders), or without.
//!
//!   192 numbers a row -> 4 or 5 stages, each finer than the one before,
//!   with the tone added and the mean of three blocks taken -> sound
//!
//! Layers and names after RVC's infer/module (MIT License, Copyright (c)
//! 2023 liujing04, 源文雨, Ftps), which come from VITS (MIT License,
//! Copyright (c) 2021 Jaehyeon Kim) and HiFi-GAN (MIT License, Copyright (c)
//! 2020 Jungil Kong), written anew here.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const files = @import("files.sig");
const way = @import("way.sig");
const Hand = hand.Hand;
const Filter = hand.Filter;
const Name = gen.weights.Name;
pub const Error = hand.Error;

const in_wide = way.wide;
const wide = 512;
const sizes = [_]u64{ 3, 7, 11 };
const spans = [_]u64{ 1, 3, 5 };
const max_stages = files.max_stages;
/// Samples of a row at the highest rate.
pub const max_hop = 480;
/// Rows made at a time, and rows around them that are made as well and left
/// out: what a sample depends on lies within 13 rows.
const piece = 400;
const around = 16;
const most = piece + 2 * around;

const Block = struct {
    turns: [spans.len][2]Filter,

    fn load(l: *hand.Loader, i: usize, channels: u64, size: u64) Error!Block {
        var b: Block = undefined;
        for (&b.turns, 0..) |*pair, k| for (pair, 1..) |*f, half| {
            var name: Name = .{};
            f.* = try l.wound(try name.of("dec.resblocks.{d}.convs{d}.{d}", .{ i, half, k }), channels, channels, size, l.h.kind());
        };
        return b;
    }
    /// x[rows][channels] f32, in place.
    fn run(b: *const Block, h: *const Hand, x: u64, rows: u64) Error!void {
        const n = rows * b.turns[0][0].in;
        const mark = h.d.used;
        defer h.d.used = mark;
        const y = try h.d.take(n * 4);
        const z = try h.d.take(n * 4);
        for (&b.turns, spans) |*pair, span| {
            var from = x;
            for (pair, [_]u64{ span, 1 }) |*f, apart| {
                try h.bend(from, .leaky, 0.1, 1, n, .f32, y);
                try h.slide(f, y, rows, rows, .{ .before = f.places / 2 * apart, .apart = apart }, z);
                from = z;
            }
            try h.s.add(x, z, n);
        }
    }
};
const Stage = struct {
    up: Filter,
    tone: Filter,
    blocks: [sizes.len]Block,
};

/// How a row's tone goes: Hz, 0 for a hiss, and the turns it has made before.
pub const Tone = struct { hz: f32 = 0, turns: f64 = 0 };

pub const Throat = struct {
    form: files.Form = undefined,
    open: Filter = .{},
    stages: [max_stages]Stage = undefined,
    close: Filter = .{},
    /// The tone times one, plus the other.
    source: [2]f32 = .{ 1, 0 },
    plain: [wide]f32 = undefined,

    pub fn load(self: *Throat, l: *hand.Loader, form: *const files.Form) Error!void {
        self.form = form.*;
        self.open = try l.filter("dec.", "conv_pre", true, wide, in_wide, 7);
        if (!l.count) (try l.file.tensor("dec.conv_pre.bias", &.{wide})).read(0, &self.plain);
        var rest = form.hop();
        for (self.stages[0..form.stages], 0..) |*s, i| {
            const channels = @as(u64, wide) >> @intCast(i + 1);
            var name: Name = .{};
            s.up = try l.spread(try name.of("dec.ups.{d}", .{i}), 2 * channels, channels, form.reaches[i], form.steps[i]);
            rest /= form.steps[i];
            s.tone = if (form.pitched) try l.filter(try name.of("dec.noise_convs.{d}", .{i}), "", true, channels, 1, if (rest == 1) 1 else 2 * rest) else .{};
            for (&s.blocks, sizes, 0..) |*b, size, k| b.* = try Block.load(l, sizes.len * i + k, channels, size);
        }
        self.close = try l.filter("dec.", "conv_post", false, 1, @as(u64, wide) >> @intCast(form.stages), 7);
        if (l.count or !form.pitched) return;
        (try l.file.tensor("dec.m_source.l_linear.weight", &.{ 1, 1 })).read(0, self.source[0..1]);
        (try l.file.tensor("dec.m_source.l_linear.bias", &.{1})).read(0, self.source[1..2]);
    }
    /// Who speaks from now on.
    pub fn speaker(self: *const Throat, h: *const Hand, file: *const hand.File, who: *const [way.own]f32) Error!void {
        const S = struct {
            var w: [wide * way.own]f32 = undefined;
            var shift: [wide]f32 = undefined;
        };
        (try file.tensor("dec.cond.weight", &.{ wide, way.own, 1 })).read(0, &S.w);
        (try file.tensor("dec.cond.bias", &.{wide})).read(0, &S.shift);
        for (&S.shift, self.plain, 0..) |*y, p, o| {
            var sum: f64 = p;
            for (S.w[o * way.own ..][0..way.own], who) |w, g| sum += @as(f64, w) * g;
            y.* += @floatCast(sum);
        }
        try h.s.send(self.open.bias, &S.shift);
        try h.d.breathe();
    }

    /// Memory for the largest piece beside what stays: the rows of the last
    /// stages, five times, and what a filter reads at a time.
    pub fn need() u64 {
        return 5 * roomOf(most, 120 * 128) + most * max_hop * 4 + (32 << 20) + (2 << 20);
    }
    fn roomOf(rows: u64, values: u64) u64 {
        return (rows + 1) * values * 4 + 4096;
    }
    /// Numbers for a row in the widest stage.
    fn widest(f: *const files.Form) u64 {
        var n: u64 = 1;
        var top: u64 = 0;
        for (f.steps[0..f.stages], 1..) |s, i| {
            n *= s;
            top = @max(top, n * (@as(u64, wide) >> @intCast(i)));
        }
        return top;
    }

    /// The rows `first` to `end` of x[row][192] to hop samples each. The
    /// first of them is the row `number` of the whole recording, which
    /// chooses its hiss.
    pub fn speak(self: *const Throat, h: *const Hand, x: []const f32, tones: []const Tone, seed: u64, number: i64, first: usize, end: usize, out: []f32) Error!void {
        const S = struct {
            var source: [most * max_hop]f32 = undefined;
            var sound: [most * max_hop]f32 = undefined;
        };
        const hop: usize = @intCast(self.form.hop());
        const rows = tones.len;
        std.debug.assert(x.len == rows * in_wide and first < end and end <= rows and out.len == (end - first) * hop);
        var done = first;
        while (done < end) {
            const n: usize = @min(piece, end - done);
            const from = done -| around;
            const to: usize = @min(rows, done + n + around);
            const source = S.source[0 .. (to - from) * hop];
            if (self.form.pitched) for (from..to) |r| {
                const own_number = number + @as(i64, @intCast(r)) - @as(i64, @intCast(first));
                hum(tones[r], self.source, self.form.rate(), seed, own_number, source[(r - from) * hop ..][0..hop]);
            };
            const sound = S.sound[0..source.len];
            try self.make(h, x[from * in_wide .. to * in_wide], source, sound);
            @memcpy(out[(done - first) * hop ..][0 .. n * hop], sound[(done - from) * hop ..][0 .. n * hop]);
            done += n;
        }
    }
    /// At most `most` rows and the tone below them to sound.
    pub fn make(self: *const Throat, h: *const Hand, x: []const f32, source: []const f32, out: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const form = &self.form;
        const rows: u64 = x.len / in_wide;
        const samples = rows * form.hop();
        std.debug.assert(rows >= 1 and rows <= most and out.len == samples and source.len == samples);
        const tone = try d.take(samples * 4);
        if (form.pitched) try h.s.send(tone, source);
        const whole = roomOf(rows, widest(form));
        const room = try d.take(whole);
        const one = try d.take(whole);
        const two = try d.take(whole);
        {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(x.len * 4);
            try h.s.send(in, x);
            try h.slide(&self.open, in, rows, rows, .{ .before = 3 }, one);
            try d.breathe();
        }
        var n = rows;
        var now = one;
        var rest = form.hop();
        for (self.stages[0..form.stages], form.steps[0..form.stages], form.reaches[0..form.stages]) |*s, step, reach| {
            const channels = s.up.out / step;
            try h.bendHere(now, .leaky, 0.1, n * s.up.in);
            try h.slide(&s.up, now, n, n + 1, .{ .before = s.up.places - 1 }, room);
            n *= step;
            rest /= step;
            const made = room + (reach - step) / 2 * channels * 4;
            const values = n * channels;
            if (form.pitched) {
                try h.slide(&s.tone, tone, samples, n, .{ .before = rest / 2, .stride = rest }, one);
                try h.s.add(made, one, values);
            }
            // The mean of three blocks beside each other.
            for (&s.blocks, 0..) |*b, k| {
                const to = if (k == 0) one else two;
                try h.s.copy(made, to, values);
                try b.run(h, to, n);
                if (k != 0) try h.s.add(one, two, values);
            }
            try h.bend(one, .none, 0, 1.0 / @as(f32, sizes.len), values, .f32, one);
            now = one;
            try d.breathe();
        }
        try h.bendHere(now, .leaky, 0.01, n * self.close.in);
        try h.slide(&self.close, now, n, n, .{ .before = 3 }, two);
        try h.bendHere(two, .tanh, 0, n);
        try d.get(std.mem.sliceAsBytes(out), two);
    }
};

/// The tone of a row, or a hiss where it has none: what a row sounds like
/// depends on nothing but itself, so pieces fit together.
pub fn hum(tone: Tone, by: [2]f32, rate: u32, seed: u64, number: i64, out: []f32) void {
    const loud: f32 = if (tone.hz > 0) 0.003 else 0.1 / 3.0;
    gen.schedule.noise(seed ^ (0x9e3779b97f4a7c15 *% @as(u64, @bitCast(number +% 1))), out);
    const step = @as(f64, tone.hz) / @as(f64, @floatFromInt(rate));
    for (out, 1..) |*x, i| {
        var sum = loud * x.*;
        if (tone.hz > 0) sum += 0.1 * @as(f32, @floatCast(@sin(std.math.tau * @mod(tone.turns + step * @as(f64, @floatFromInt(i)), 1))));
        x.* = std.math.tanh(by[0] * sum + by[1]);
    }
}

test "rvc: a piece takes in all that its middle depends on" {
    for (files.known) |k| {
        var far: f64 = 3;
        var each: f64 = 1;
        for (k.steps, 0..) |step, i| {
            const reach: u64 = if (i == 0) k.reach else if (step > 2) 20 else 4;
            far += @as(f64, @floatFromInt((reach + step - 1) / step)) / each;
            each *= @floatFromInt(step);
            var most_of: u64 = 0;
            for (spans) |s| most_of += (sizes[sizes.len - 1] - 1) / 2 * (s + 1);
            far += @as(f64, @floatFromInt(most_of)) / each;
        }
        far += 3 / each;
        try std.testing.expect(far <= around);
        var n: u64 = 1;
        for (k.steps, 1..) |s, i| {
            n *= s;
            try std.testing.expect(n * (@as(u64, wide) >> @intCast(i)) <= 120 * 128);
        }
        try std.testing.expect(n <= max_hop);
    }
}
test "rvc: a tone goes on from row to row" {
    const t = std.testing;
    const S = struct {
        var x: [4][480]f32 = undefined;
    };
    for (&S.x, 0..) |*x, i| hum(.{ .hz = 210, .turns = 2.1 * @as(f64, @floatFromInt(i)) }, .{ 1, 0 }, 48_000, 1, @intCast(i), x);
    // (the hiss beside a tone is 0.003 loud, five times that at most)
    for (0..4 * 480) |i| {
        const want = 0.1 * @sin(std.math.tau * 210 * @as(f64, @floatFromInt(i + 1)) / 48_000);
        try t.expectApproxEqAbs(want, @as(f64, S.x[i / 480][i % 480]), 0.017);
    }
}
