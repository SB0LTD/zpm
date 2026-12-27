//! Who speaks: a recording to 192 numbers that are alike for one voice
//! whatever it says. This is CAM++ (paper 2303.00332).
//!
//! Layers and names after 3D-Speaker's CAM++ in FunASR's version ("Copyright
//! FunASR", MIT License) as Chatterbox has it (MIT License, Copyright (c)
//! 2025 Resemble AI, models/s3gen/xvector.py), written anew here.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("hand.sig");
const ears = @import("ears.sig");
const nn = gen.nn;
const Hand = hand.Hand;
const Filter = hand.Filter;
pub const Error = hand.Error;

pub const values = 192;
/// Rows of ears.likenessRows: ten seconds.
pub const most_rows = 1000;
const channels = 32;
/// Channels of the widest layer, and the length of a row there.
const line = 1024;
const grown = 32;
const narrow = 128;
/// Rows whose mean a layer looks at beside the mean of all.
const each = 100;
const counts = [_]usize{ 12, 24, 16 };
const apart = [_]u64{ 1, 2, 2 };

const Norm = u64;
/// w and its norm.
const Look = struct { w: Filter, norm: Norm };
const Pair = struct { first: Look, second: Look, step: u64, short: ?Look };
const Layer = struct { first: Norm, narrow: Filter, second: Norm, near: Filter, ask: Filter, tell: Filter };

pub const Likeness = struct {
    open: Look = undefined,
    pairs: [4]Pair = undefined,
    close: Look = undefined,
    begin: Look = undefined,
    layers: [counts[0] + counts[1] + counts[2]]Layer = undefined,
    transits: [3]Look = undefined,
    last: Norm = 0,
    dense: Filter = .{},
    mean: [values]f32 = undefined,
    deviation: [values]f32 = undefined,

    fn look(l: *hand.Loader, prefix: []const u8, comptime w: []const u8, comptime norm: []const u8, out: u64, in: u64) Error!Look {
        return .{ .w = try picture(l, prefix, w, out, in), .norm = try l.batch(prefix, norm, out, out) };
    }
    /// The file's [out][in][3][3], or [out][in][1][1].
    fn picture(l: *hand.Loader, prefix: []const u8, comptime name: []const u8, out: u64, in: u64) Error!Filter {
        const kind = l.h.kind();
        const single = comptime std.mem.eql(u8, name, "shortcut.0");
        const places: u64 = if (single) 1 else 9;
        const n = out * in * places;
        const f: Filter = .{ .w = try l.h.d.take(n * hand.width(kind)), .in = in, .out = out, .places = places, .kind = kind };
        if (l.count) return f;
        var buf: gen.weights.Name = .{};
        const side: u64 = if (single) 1 else 3;
        const t = try l.file.tensor(try buf.of("{s}{s}.weight", .{ prefix, name }), &.{ out, in, side, side });
        const d = l.h.d;
        const mark = d.used;
        defer d.used = mark;
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        try d.run(.filter, n, .{ .p = .{ raw, f.w, 0, 0, 0, 0 }, .n = .{ @intCast(in), @intCast(places), nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0 } });
        try d.breathe();
        try l.tell(n);
        return f;
    }

    pub fn load(self: *Likeness, l: *hand.Loader) Error!void {
        const h = "speaker_encoder.head.";
        const x = "speaker_encoder.xvector.";
        self.open = try look(l, h, "conv1", "bn1", channels, 1);
        self.close = try look(l, h, "conv2", "bn2", channels, channels);
        for (&self.pairs, 0..) |*p, i| {
            var name: gen.weights.Name = .{};
            const own = try name.of(h ++ "layer{d}.{d}.", .{ i / 2 + 1, i % 2 });
            p.* = .{
                .first = try look(l, own, "conv1", "bn1", channels, channels),
                .second = try look(l, own, "conv2", "bn2", channels, channels),
                .step = if (i % 2 == 0) 2 else 1,
                .short = if (i % 2 == 0) try look(l, own, "shortcut.0", "shortcut.1", channels, channels) else null,
            };
        }
        self.begin = .{ .w = try l.filter(x, "tdnn.linear", false, narrow, channels * 10, 5), .norm = try l.batch(x, "tdnn.nonlinear.batchnorm", narrow, line) };
        var wide: u64 = narrow;
        var number: usize = 0;
        for (counts, 0..) |n, b| {
            for (0..n) |i| {
                var name: gen.weights.Name = .{};
                const own = try name.of(x ++ "block{d}.tdnnd{d}.", .{ b + 1, i + 1 });
                self.layers[number] = .{
                    .first = try l.batch(own, "nonlinear1.batchnorm", wide, line),
                    .narrow = try l.matrix(own, "linear1", false, narrow, wide),
                    .second = try l.batch(own, "nonlinear2.batchnorm", narrow, narrow),
                    .near = try l.filter(own, "cam_layer.linear_local", false, grown, narrow, 3),
                    .ask = try l.matrix(own, "cam_layer.linear1", true, narrow / 2, narrow),
                    .tell = try l.matrix(own, "cam_layer.linear2", true, grown, narrow / 2),
                };
                number += 1;
                wide += grown;
            }
            var name: gen.weights.Name = .{};
            const own = try name.of(x ++ "transit{d}.", .{b + 1});
            self.transits[b] = .{ .w = try l.matrix(own, "linear", false, wide / 2, wide), .norm = try l.batch(own, "nonlinear.batchnorm", wide, line) };
            wide /= 2;
        }
        self.last = try l.batch(x, "out_nonlinear.batchnorm", wide, line);
        self.dense = try l.matrix(x, "dense.linear", false, values, 2 * wide);
        if (l.count) return;
        (try l.file.tensor(x ++ "dense.nonlinear.batchnorm.running_mean", &.{values})).read(0, &self.mean);
        (try l.file.tensor(x ++ "dense.nonlinear.batchnorm.running_var", &.{values})).read(0, &self.deviation);
        for (&self.deviation) |*v| v.* = @sqrt(v.* + 1e-5);
    }

    /// A picture [high][rows][in] to [high / step][rows][32]: what each
    /// place has around it, normed.
    fn see(h: *const Hand, k: *const Look, x: u64, high: u64, rows: u64, step: u64, out: u64) Error!void {
        const d = h.d;
        const f = &k.w;
        const kind = nn.number(f.kind);
        const mark = d.used;
        defer d.used = mark;
        const read = try d.take(rows * f.places * f.in * hand.width(f.kind));
        const made = high / step;
        for (0..@intCast(made)) |y| {
            if (f.places == 9) {
                try d.run(.around, rows * 9 * f.in, .{
                    .p = .{ x, 0, read, 0, 0, 0 },
                    .n = .{ @intCast(rows), @intCast(high), @intCast(f.in), 0, @intCast(y * step), 1, 1, @intCast(rows), kind, 0 },
                });
            } else try h.narrow(x + y * step * rows * f.in * 4, rows * f.in, read);
            try h.apply(f, read, rows, 0, out + y * rows * channels * 4, 0);
        }
        try h.batch(out, made * rows, channels, k.norm, out);
    }

    /// Rows of ears.likenessRows, at least 8 of them.
    pub fn know(self: *const Likeness, h: *const Hand, x: []const f32, out: *[values]f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const S = struct {
            var turned: [most_rows * ears.pitches]f32 = undefined;
            var seen: [10 * most_rows * channels]f32 = undefined;
            var flat: [most_rows * channels * 10]f32 = undefined;
            var some: [most_rows / 2 * line]f32 = undefined;
            var parts: [(most_rows / 2 + each - 1) / each * narrow]f32 = undefined;
        };
        const rows = x.len / ears.pitches;
        std.debug.assert(rows >= 8 and rows <= most_rows);
        for (0..ears.pitches) |p| for (0..rows) |t| {
            S.turned[p * rows + t] = x[t * ears.pitches + p];
        };
        const all = ears.pitches * rows * channels;
        var a = try d.take(all * 4);
        const b = try d.take(all * 4);
        var c = try d.take(all * 4);
        try h.s.send(b, S.turned[0 .. ears.pitches * rows]);
        try see(h, &self.open, b, ears.pitches, rows, 1, a);
        try h.bendHere(a, .relu, 0, all);
        var high: u64 = ears.pitches;
        for (&self.pairs) |*p| {
            const n = high / p.step * rows * channels;
            try see(h, &p.first, a, high, rows, p.step, b);
            try h.bendHere(b, .relu, 0, n);
            try see(h, &p.second, b, high / p.step, rows, 1, c);
            if (p.short) |*s| {
                try see(h, s, a, high, rows, p.step, b);
                try h.s.add(c, b, n);
            } else try h.s.add(c, a, n);
            try h.bendHere(c, .relu, 0, n);
            std.mem.swap(u64, &a, &c);
            high /= p.step;
        }
        try see(h, &self.close, a, high, rows, 2, b);
        high /= 2;
        std.debug.assert(high == 10);
        try h.bendHere(b, .relu, 0, high * rows * channels);
        const seen = S.seen[0 .. 10 * rows * channels];
        try d.get(std.mem.sliceAsBytes(seen), b);
        for (0..rows) |t| for (0..channels) |k| for (0..10) |p| {
            S.flat[(t * channels + k) * 10 + p] = seen[(p * rows + t) * channels + k];
        };
        try h.s.send(a, S.flat[0..seen.len]);

        // Along time now, every second row; each layer adds 32 channels.
        const n: usize = (rows + 1) / 2;
        const kind = h.kind();
        var y = try d.take(n * line * 4);
        var z = try d.take(n * line * 4);
        const bent = try d.take(n * line * 4);
        const read = try d.take(n * line * hand.width(kind));
        try h.slide(&self.begin.w, a, rows, n, .{ .before = 2, .stride = 2, .out_line = line }, y);
        try h.batch(y, n, line, self.begin.norm, y);
        try h.bendHere(y, .relu, 0, n * line);
        const small = try d.take(n * narrow * 4);
        const pieces = (n + each - 1) / each;
        const context = try d.take(pieces * narrow * 4);
        const asked = try d.take(pieces * narrow * 4);
        var wide: u64 = narrow;
        var number: usize = 0;
        for (counts, apart, &self.transits) |layers, far, *transit| {
            for (self.layers[number..][0..layers]) |*l| {
                try h.batch(y, n, line, l.first, bent);
                try h.bend(bent, .relu, 0, 1, n * line, kind, read);
                try h.apply(&l.narrow, read, n, line, small, 0);
                try h.batch(small, n, narrow, l.second, small);
                try h.bendHere(small, .relu, 0, n * narrow);
                const new = y + wide * 4;
                try h.slide(&l.near, small, n, n, .{ .before = far, .apart = far, .out_line = line }, new);
                // How much each new channel counts follows from the mean of
                // all rows and of the hundred around.
                const got = S.some[0 .. n * narrow];
                try d.get(std.mem.sliceAsBytes(got), small);
                means(got, n, S.parts[0 .. pieces * narrow]);
                try h.s.send(context, S.parts[0 .. pieces * narrow]);
                try h.narrow(context, pieces * narrow, read);
                try h.apply(&l.ask, read, pieces, 0, asked, 0);
                try h.bend(asked, .relu, 0, 1, pieces * narrow / 2, kind, read);
                try h.apply(&l.tell, read, pieces, 0, asked, 0);
                try h.run(.dim, n * grown, .{ .p = .{ new, asked, 0, 0, 0, 0 }, .n = .{ grown, line, each, 0, 0, 0, 0, 0, 0, 0 } });
                wide += grown;
            }
            number += layers;
            try h.batch(y, n, line, transit.norm, bent);
            try h.bend(bent, .relu, 0, 1, n * line, kind, read);
            try h.apply(&transit.w, read, n, line, z, line);
            std.mem.swap(u64, &y, &z);
            wide /= 2;
            try d.breathe();
        }
        try h.batch(y, n, line, self.last, bent);
        try h.bendHere(bent, .relu, 0, n * line);
        const got = S.some[0 .. n * line];
        try d.get(std.mem.sliceAsBytes(got), bent);
        // The mean and the deviation of each channel over all rows.
        const channels_now: usize = @intCast(wide);
        var both: [line]f32 = undefined;
        for (0..channels_now) |k| {
            var sum: f64 = 0;
            for (0..n) |t| sum += got[t * line + k];
            const mean = sum / @as(f64, @floatFromInt(n));
            var squares: f64 = 0;
            for (0..n) |t| squares += (got[t * line + k] - mean) * (got[t * line + k] - mean);
            both[k] = @floatCast(mean);
            both[channels_now + k] = @floatCast(@sqrt(squares / @as(f64, @floatFromInt(n - 1))));
        }
        try h.s.send(bent, &both);
        try h.narrow(bent, line, read);
        try h.apply(&self.dense, read, 1, 0, small, 0);
        try d.get(std.mem.sliceAsBytes(out), small);
        for (out, self.mean, self.deviation) |*v, m, s| v.* = (v.* - m) / s;
    }
};

/// For each hundred rows their mean plus that of all.
fn means(x: []const f32, rows: usize, out: []f32) void {
    for (0..narrow) |c| {
        var all: f64 = 0;
        for (0..out.len / narrow) |p| {
            const from = p * each;
            const to = @min(rows, from + each);
            var sum: f64 = 0;
            for (from..to) |t| sum += x[t * narrow + c];
            all += sum;
            out[p * narrow + c] = @floatCast(sum / @as(f64, @floatFromInt(to - from)));
        }
        const mean: f32 = @floatCast(all / @as(f64, @floatFromInt(rows)));
        for (0..out.len / narrow) |p| out[p * narrow + c] += mean;
    }
}

test "voices: means of each hundred rows and of all" {
    const S = struct {
        var x: [150 * narrow]f32 = undefined;
        var out: [2 * narrow]f32 = undefined;
    };
    for (&S.x, 0..) |*v, i| v.* = if (i / narrow < 100) 1 else 4;
    means(&S.x, 150, &S.out);
    try std.testing.expectApproxEqAbs(@as(f32, 3), S.out[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 6), S.out[narrow], 1e-5);
}
