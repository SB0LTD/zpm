//! How high somebody sings, 100 times a second: RMVPE (paper 2306.15412).
//!
//!   rows of loudness -> a U-Net that looks at them as a picture ->
//!   a recurrent layer along time, both ways -> 360 pitches, 20 cents apart
//!
//! Layers and names after SoulX-Singer's f0_extraction.py (Apache-2.0,
//! Soul-AILab) and https://github.com/Dream-High/RMVPE (Apache-2.0), written
//! anew here.
//!
//! The makers read a song in one go. Here the picture is read in pieces of
//! 20 seconds with 2.5 seconds around them, so that a long song needs no
//! more of the card; up to 25 seconds are one piece. The recurrent layer
//! goes over all of it, on this processor.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const rows = @import("rows.sig");
const Hand = hand.Hand;
const Loader = hand.Loader;
const Filter = hand.Filter;
const Name = gen.weights.Name;
const Pool = @import("task_pool").Pool;
const number = gen.nn.number;
const bytesOf = hand.width;
pub const Error = hand.Error;

pub const per_second = 100;
const bands = rows.tone_bands;
const levels = 5;
const deep = 4;
const first_channels = 16;
/// The picture is halved five times.
const whole = 1 << levels;
const piece = 2048;
const around = 256;
const most = piece + 2 * around;
/// Memory for what a convolution reads at a time.
const reading = 32 << 20;

const features = 3 * bands;
const state = 256;
const heights = 360;

const Size = struct { high: u64, wide: u64 };

/// Two convolutions, and what goes around them.
const Block = struct {
    first: Filter,
    first_norm: u64,
    second: Filter,
    second_norm: u64,
    /// Where the number of channels changes.
    past: Filter = .{},

    fn load(l: *Loader, own: []const u8, in: u64, out: u64) Error!Block {
        return .{
            .first = try l.filter(own, "conv.0", false, out, in, 9),
            .first_norm = try l.batch(own, "conv.1", out, out),
            .second = try l.filter(own, "conv.3", false, out, out, 9),
            .second_norm = try l.batch(own, "conv.4", out, out),
            .past = if (in == out) .{} else try l.filter(own, "shortcut", true, out, in, 1),
        };
    }
    /// x[high][wide][in] to out, which is x itself where `in` is `out`.
    fn run(b: *const Block, h: *const Hand, x: u64, size: Size, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const pixels = size.high * size.wide;
        const channels = b.first.out;
        const values = pixels * channels;
        const y = try d.take(values * 4);
        const z = try d.take(values * 4);
        try look(h, &b.first, x, size, 1, y);
        try h.batch(y, pixels, channels, b.first_norm, y);
        try h.bendHere(y, .relu, 0, values);
        try look(h, &b.second, y, size, 1, z);
        try h.batch(z, pixels, channels, b.second_norm, z);
        try h.bendHere(z, .relu, 0, values);
        if (b.past.w == 0) {
            std.debug.assert(out == x);
        } else {
            const in = b.past.in;
            const read = try d.take(pixels * in * bytesOf(h.kind()));
            try h.narrow(x, pixels * in, read);
            try h.apply(&b.past, read, pixels, 0, out, 0);
        }
        try h.s.add(out, z, values);
    }
};

/// A convolution of 3x3 places over x[high][wide][in], f32. `step` 2: for
/// every second pixel, which is then the first of its nine places.
fn look(h: *const Hand, f: *const Filter, x: u64, size: Size, step: u64, out: u64) Error!void {
    const d = h.d;
    const mark = d.used;
    defer d.used = mark;
    std.debug.assert(f.places == 9);
    const high = size.high / step;
    const wide = size.wide / step;
    const line = wide * 9 * f.in;
    const some: u64 = @min(high, @max(1, reading / (line * bytesOf(f.kind))));
    const read = try d.take(some * line * bytesOf(f.kind));
    var first: u64 = 0;
    while (first < high) : (first += some) {
        const n: u64 = @min(some, high - first);
        try d.run(.around, n * line, .{
            .p = .{ x, 0, read, 0, 0, 0 },
            .n = .{ @intCast(size.wide), @intCast(size.high), @intCast(f.in), 0, @intCast(first), @intCast(step), 1, @intCast(wide), number(f.kind), 0 },
        });
        try h.apply(f, read, n * wide, 0, out + first * wide * f.out * 4, 0);
    }
}

/// A picture twice as high and wide: for each pixel four new ones, made of
/// it and its neighbours to the right and below.
const Rise = struct {
    filter: Filter,
    norm: u64,

    /// The transposed convolution of the file, [in][out][3][3], stride 2,
    /// one place cut at the left and top: the new pixel 2m + s gets from the
    /// old pixel m + j the weight at place s + 1 - 2j, if there is one.
    fn load(l: *Loader, own: []const u8, in: u64, out: u64) Error!Rise {
        const S = struct {
            var line: [9 * 512]f32 = undefined;
            var half: [9 * 512]f16 = undefined;
        };
        const d = l.h.d;
        const kind = l.h.kind();
        const each = 9 * in;
        const r: Rise = .{
            .filter = .{ .w = try d.take(4 * out * each * bytesOf(kind)), .in = in, .out = 4 * out, .places = 9, .kind = kind },
            .norm = try l.batch(own, "conv1.1", out, out),
        };
        if (l.count) return r;
        var name: Name = .{};
        const t = try l.file.tensor(try name.of("{s}conv1.0.weight", .{own}), &.{ in, out, 9 });
        const line = S.line[0..@intCast(each)];
        for (0..4) |s| for (0..@intCast(out)) |o| {
            @memset(line, 0);
            for (0..@intCast(in)) |c| {
                var w: [9]f32 = undefined;
                t.read((c * out + o) * 9, &w);
                for (0..2) |down| for (0..2) |across| {
                    const y = s / 2 + 1;
                    const x = s % 2 + 1;
                    if (y < 2 * down or x < 2 * across) continue;
                    line[((down + 1) * 3 + across + 1) * @as(usize, @intCast(in)) + c] = w[(y - 2 * down) * 3 + x - 2 * across];
                };
            }
            const to = r.filter.w + (s * out + o) * each * bytesOf(kind);
            if (kind == .f32) {
                try l.h.s.send(to, line);
            } else {
                const half = S.half[0..line.len];
                for (line, half) |v, *y| y.* = @floatCast(v);
                try d.put(to, std.mem.sliceAsBytes(half));
            }
        };
        try l.tell(t.values);
        return r;
    }
    /// x[high][wide][in] to out[2 high][2 wide][out].
    fn run(r: *const Rise, h: *const Hand, x: u64, size: Size, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const pixels = size.high * size.wide;
        const channels = r.filter.out / 4;
        const values = pixels * 4 * channels;
        const y = try d.take(values * 4);
        // [high][wide][2 down][2 across, channels], by way of
        // [2 down][high][wide]..., to [high][2 down][wide]...
        try look(h, &r.filter, x, size, 1, y);
        try h.s.run(.crossed, values, .{ .p = .{ y, out, 0, 0, 0, 0 }, .n = .{ @intCast(pixels), 2, @intCast(2 * channels), 0, 0, 0, 0, 0, 0, 0 } });
        try h.s.run(.crossed, values, .{ .p = .{ out, y, 0, 0, 0, 0 }, .n = .{ 2, @intCast(size.high), @intCast(size.wide * 2 * channels), 0, 0, 0, 0, 0, 0, 0 } });
        try h.batch(y, pixels * 4, channels, r.norm, out);
        try h.bendHere(out, .relu, 0, values);
    }
};

/// One way along time (paper 1406.1078, in the order PyTorch keeps it:
/// how much is forgotten, how much stays, what is new).
const Way = struct {
    in: [3 * state * features]f32,
    own: [3 * state * state]f32,
    /// Of both products; they are added before anything else is done with
    /// them, but for the third part.
    bias: [2][3 * state]f32,
};

/// From the start, and from the end. They stay on this side.
var ways: [2]Way = undefined;

/// Of one file at a time.
pub const Pitch = struct {
    start: u64 = 0,
    down: [levels][deep]Block = undefined,
    mean: [levels]Filter = undefined,
    middle: [deep][deep]Block = undefined,
    rise: [levels]Rise = undefined,
    up: [levels][deep]Block = undefined,
    last: Filter = .{},
    out: Filter = .{},

    pub fn load(self: *Pitch, l: *Loader) Error!void {
        var name: Name = .{};
        self.start = try l.batch("unet.encoder.", "bn", 1, 1);
        for (&self.down, &self.mean, 0..) |*blocks, *mean, i| {
            const out = @as(u64, first_channels) << @intCast(i);
            for (blocks, 0..) |*b, j| b.* = try Block.load(l, try name.of("unet.encoder.layers.{d}.conv.{d}.", .{ i, j }), if (j != 0) out else if (i == 0) 1 else out / 2, out);
            mean.* = try meanOfFour(l, out);
        }
        const wide = @as(u64, first_channels) << levels;
        for (&self.middle, 0..) |*blocks, i| for (blocks, 0..) |*b, j| {
            b.* = try Block.load(l, try name.of("unet.intermediate.layers.{d}.conv.{d}.", .{ i, j }), if (i + j == 0) wide / 2 else wide, wide);
        };
        for (&self.rise, &self.up, 0..) |*r, *blocks, i| {
            const in = wide >> @intCast(i);
            r.* = try Rise.load(l, try name.of("unet.decoder.layers.{d}.", .{i}), in, in / 2);
            for (blocks, 0..) |*b, j| b.* = try Block.load(l, try name.of("unet.decoder.layers.{d}.conv2.{d}.", .{ i, j }), if (j == 0) in else in / 2, in / 2);
        }
        self.last = try l.filter("", "cnn", true, 3, first_channels, 9);
        self.out = try l.matrix("fc.", "1", true, heights, 2 * state);
        if (l.count) return;
        inline for (.{ "", "_reverse" }, 0..) |end, i| {
            const w = &ways[i];
            const own = "fc.0.gru.";
            (try l.file.tensor(own ++ "weight_ih_l0" ++ end, &.{ 3 * state, features })).read(0, &w.in);
            (try l.file.tensor(own ++ "weight_hh_l0" ++ end, &.{ 3 * state, state })).read(0, &w.own);
            (try l.file.tensor(own ++ "bias_ih_l0" ++ end, &.{3 * state})).read(0, &w.bias[0]);
            (try l.file.tensor(own ++ "bias_hh_l0" ++ end, &.{3 * state})).read(0, &w.bias[1]);
        }
    }
    /// The mean of a pixel and its neighbours to the right and below, each
    /// channel on its own, as a convolution.
    fn meanOfFour(l: *Loader, channels: u64) Error!Filter {
        const S = struct {
            var line: [9 * 256]f32 = undefined;
            var half: [9 * 256]f16 = undefined;
        };
        const kind = l.h.kind();
        const each = 9 * channels;
        const f: Filter = .{ .w = try l.h.d.take(channels * each * bytesOf(kind)), .in = channels, .out = channels, .places = 9, .kind = kind };
        if (l.count) return f;
        const n: usize = @intCast(channels);
        for (0..n) |o| {
            const line = S.line[0 .. 9 * n];
            @memset(line, 0);
            for ([_]usize{ 0, 1, 3, 4 }) |place| line[place * n + o] = 0.25;
            for (line, S.half[0..line.len]) |v, *y| y.* = @floatCast(v);
            const to = f.w + o * each * bytesOf(kind);
            if (kind == .f32) try l.h.s.send(to, line) else try l.h.d.put(to, std.mem.sliceAsBytes(S.half[0..line.len]));
        }
        return f;
    }

    /// Memory for the largest piece beside what stays. The most is in use at
    /// the end, with the full picture and twice 16 channels: the five that
    /// are kept (2 of its size), the picture before and after, both side by
    /// side, and three more in a block.
    pub fn need() u64 {
        const picture = most * bands * first_channels * 4;
        return 12 * picture + reading + (8 << 20);
    }
    pub fn count(samples: usize) usize {
        return rows.toneCount(samples);
    }
    /// Numbers of room that `hear` needs for so many samples.
    pub fn roomFor(samples: usize) usize {
        return padded(samples) * (features + 2 * state);
    }
    fn padded(samples: usize) usize {
        return (count(samples) + whole - 1) / whole * whole;
    }

    /// x at 16 kHz to a height in Hz for each 10 ms, 0 where nobody sings:
    /// out[0..count(x.len)]. `tell` gets the seconds that are done.
    pub fn hear(self: *const Pitch, h: *const Hand, x: []const f32, room: []f32, tell: Tell, out: []f32) Error!void {
        const S = struct {
            var picture: [most * bands]f32 = undefined;
            var made: [most * features]f32 = undefined;
        };
        const d = h.d;
        const n = count(x.len);
        const all = padded(x.len);
        std.debug.assert(out.len == n and room.len >= roomFor(x.len));
        const seen = room[0 .. all * features];
        const states = room[all * features ..][0 .. all * 2 * state];
        var done: usize = 0;
        while (done < all) {
            const one = all <= most;
            const some: usize = if (one) all else @min(piece, all - done);
            const from = if (one) 0 else done -| around;
            const to: usize = @min(all, done + some + around);
            const picture = S.picture[0 .. (to - from) * bands];
            // (rows behind the end are nothing at all)
            const there: usize = @min(n, to) - from;
            @memset(picture[there * bands ..], 0);
            rows.tones(d.pool, x, from, picture[0 .. there * bands]);
            const made = S.made[0 .. (to - from) * features];
            try self.see(h, picture, made);
            @memcpy(seen[done * features ..][0 .. some * features], made[(done - from) * features ..][0 .. some * features]);
            done += some;
            if (tell.say) |f| try f(tell.context.?, @min(n, done) / per_second, n / per_second);
        }
        remember(d.pool, seen, states);
        try self.decide(h, states[0 .. n * 2 * state], out);
    }

    /// picture[row][band] to made[row][3][band].
    pub fn see(self: *const Pitch, h: *const Hand, picture: []const f32, made: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const high: u64 = picture.len / bands;
        std.debug.assert(high != 0 and high % whole == 0 and high <= most and made.len == high * features);
        var kept: [levels]u64 = undefined;
        for (&kept, 0..) |*k, i| {
            const values = (high >> @intCast(i)) * (@as(u64, bands) >> @intCast(i)) * (@as(u64, first_channels) << @intCast(i));
            k.* = try d.take(values * 4);
        }
        const now = try d.take(high * bands * first_channels * 4);
        const next = try d.take(high * bands * first_channels * 4);
        try h.s.send(next, picture);
        try h.batch(next, picture.len, 1, self.start, now);
        var size: Size = .{ .high = high, .wide = bands };
        for (&self.down, &self.mean, kept) |*blocks, *mean, k| {
            try blocks[0].run(h, now, size, k);
            for (blocks[1..]) |*b| try b.run(h, k, size, k);
            try look(h, mean, k, size, 2, now);
            size = .{ .high = size.high / 2, .wide = size.wide / 2 };
            try d.breathe();
        }
        // The first of these makes 512 channels out of 256.
        for (&self.middle, 0..) |*blocks, i| {
            for (blocks, 0..) |*b, j| try b.run(h, if (i + j == 0) now else next, size, next);
            try d.breathe();
        }
        for (&self.rise, &self.up, 0..) |*r, *blocks, i| {
            const channels = r.filter.out / 4;
            const inside = d.used;
            defer d.used = inside;
            try r.run(h, next, size, now);
            size = .{ .high = size.high * 2, .wide = size.wide * 2 };
            const pixels = size.high * size.wide;
            const both = try d.take(pixels * 2 * channels * 4);
            try h.run(.beside, pixels * 2 * channels, .{ .p = .{ now, kept[levels - 1 - i], both, 0, 0, 0 }, .n = .{ @intCast(channels), @intCast(channels), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try blocks[0].run(h, both, size, next);
            for (blocks[1..]) |*b| try b.run(h, next, size, next);
            try d.breathe();
        }
        try look(h, &self.last, next, size, 1, now);
        const S = struct {
            var there: [most * features]f32 = undefined;
        };
        const there = S.there[0..made.len];
        try d.get(std.mem.sliceAsBytes(there), now);
        for (0..@intCast(high)) |row| for (0..3) |c| for (0..bands) |m| {
            made[(row * 3 + c) * bands + m] = there[(row * bands + m) * 3 + c];
        };
    }

    /// seen[row][features] to out[row][2][state]: from the start, and from
    /// the end.
    pub fn remember(pool: *Pool, seen: []const f32, out: []f32) void {
        const Job = struct {
            seen: []const f32,
            out: []f32,
            pub fn run(j: *const @This(), way: usize) void {
                const n = j.seen.len / features;
                var last: [state]f32 = @splat(0);
                for (0..n) |k| {
                    const row = if (way == 0) k else n - 1 - k;
                    turn(&ways[way], j.seen[row * features ..][0..features], &last);
                    j.out[(row * 2 + way) * state ..][0..state].* = last;
                }
            }
        };
        pool.each(2, &Job{ .seen = seen, .out = out });
    }

    /// states[row][2][state] to heights in Hz.
    pub fn decide(self: *const Pitch, h: *const Hand, states: []const f32, out: []f32) Error!void {
        const S = struct {
            var scores: [most * heights]f32 = undefined;
        };
        const d = h.d;
        const wide = 2 * state;
        var done: usize = 0;
        while (done < out.len) {
            const mark = d.used;
            defer d.used = mark;
            const n: usize = @min(most, out.len - done);
            const x = try d.take(n * wide * 4);
            const in = try d.take(n * wide * bytesOf(h.kind()));
            const y = try d.take(n * heights * 4);
            try h.s.send(x, states[done * wide ..][0 .. n * wide]);
            try h.narrow(x, n * wide, in);
            try h.apply(&self.out, in, n, 0, y, 0);
            const scores = S.scores[0 .. n * heights];
            try d.get(std.mem.sliceAsBytes(scores), y);
            for (out[done..][0..n], 0..) |*o, i| o.* = heightOf(scores[i * heights ..][0..heights]);
            done += n;
        }
    }
};

/// Who wants to know how far it is.
pub const Tell = struct {
    context: ?*anyopaque = null,
    say: ?*const fn (*anyopaque, u64, u64) error{Cancelled}!void = null,
};

inline fn soft(x: f32) f32 {
    return 1 / (1 + @exp(-x));
}
fn turn(w: *const Way, x: *const [features]f32, last: *[state]f32) void {
    var in: [3 * state]f32 = undefined;
    var own: [3 * state]f32 = undefined;
    for (&in, &own, w.bias[0], w.bias[1], 0..) |*a, *b, p, q, i| {
        a.* = p + dot(features, w.in[i * features ..][0..features], x);
        b.* = q + dot(state, w.own[i * state ..][0..state], last);
    }
    for (last, 0..) |*v, i| {
        const kept = soft(in[i] + own[i]);
        const stays = soft(in[state + i] + own[state + i]);
        const new = std.math.tanh(in[2 * state + i] + kept * own[2 * state + i]);
        v.* = (1 - stays) * new + stays * v.*;
    }
}
fn dot(comptime n: usize, a: *const [n]f32, b: *const [n]f32) f32 {
    const V = @Vector(8, f32);
    var sums: [4]V = @splat(@splat(0));
    comptime std.debug.assert(n % 32 == 0);
    var i: usize = 0;
    while (i < n) : (i += 32) inline for (0..4) |k| {
        sums[k] += @as(V, a[i + 8 * k ..][0..8].*) * @as(V, b[i + 8 * k ..][0..8].*);
    };
    return @reduce(.Add, sums[0] + sums[1] + sums[2] + sums[3]);
}

/// The likeliest of 360 heights and four on each side of it, weighed; 0 if
/// none is likely at all.
fn heightOf(scores: *const [heights]f32) f32 {
    const best = std.mem.findMax(f32, scores);
    if (!(soft(scores[best]) > 0.03)) return 0;
    var sum: f64 = 0;
    var weight: f64 = 0;
    for (best -| 4..@min(heights, best + 5)) |k| {
        const w: f64 = soft(scores[k]);
        sum += w * (20 * @as(f64, @floatFromInt(k)) + 1997.3794084376191);
        weight += w;
    }
    return @floatCast(10 * std.math.pow(f64, 2, sum / weight / 1200));
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "singing: heights between two of the 360, and none" {
    var x: [heights]f32 = @splat(-20);
    try testing.expectEqual(@as(f32, 0), heightOf(&x));
    x[227] = 2;
    x[228] = 2;
    const want = 10 * std.math.pow(f64, 2, (1997.3794084376191 + 20 * 227.5) / 1200.0);
    try testing.expectApproxEqRel(@as(f32, @floatCast(want)), heightOf(&x), 1e-5);
    // The lowest lies 1997.38 cents above 10 Hz.
    x[0] = 9;
    try testing.expectApproxEqRel(@as(f32, 31.7), heightOf(&x), 1e-3);
}

test "singing: the mean of four, and a picture made twice as large" {
    const h = try hand.Bench.hand();
    const size: Size = .{ .high = 4, .wide = 6 };
    const channels = 2;
    var x: [4 * 6 * channels]f32 = undefined;
    gen.schedule.noise(1, &x);
    const from = try hand.Bench.send(&x);
    var none: hand.File = undefined;
    var l: Loader = .{ .h = h, .file = &none };
    const mean = try Pitch.meanOfFour(&l, channels);
    const to = try h.d.take(4 * x.len * 4 * 4);
    try look(h, &mean, from, size, 2, to);
    var got: [2 * 3 * channels]f32 = undefined;
    try hand.Bench.get(&got, to);
    for (0..2) |y| for (0..3) |z| for (0..channels) |c| {
        var sum: f32 = 0;
        for (0..2) |a| for (0..2) |b| {
            sum += x[((2 * y + a) * 6 + 2 * z + b) * channels + c];
        };
        try testing.expectApproxEqAbs(sum / 4, got[(y * 3 + z) * channels + c], 1e-6);
    };

    // A file with one transposed convolution, 2 channels to 3.
    const out = 3;
    var w: [channels * out * 9]f32 = undefined;
    gen.schedule.noise(2, &w);
    const norm = [4][out]f32{ .{ 1, 1, 1 }, .{ 50, 50, 50 }, .{ 0, 0, 0 }, .{ 1, 1, 1 } };
    none.storage[0] = .{ .name = "conv1.0.weight", .dtype = .f32, .offset = 0, .size = w.len, .byte_size = @sizeOf(@TypeOf(w)), .shape = .{ channels, out, 9, 0, 0, 0, 0, 0 }, .n_dims = 3 };
    var bytes: [@sizeOf(@TypeOf(w)) + @sizeOf(@TypeOf(norm))]u8 align(4) = undefined;
    @memcpy(bytes[0..@sizeOf(@TypeOf(w))], std.mem.sliceAsBytes(&w));
    @memcpy(bytes[@sizeOf(@TypeOf(w))..], std.mem.sliceAsBytes(&norm));
    for ([_][]const u8{ "conv1.1.weight", "conv1.1.bias", "conv1.1.running_mean", "conv1.1.running_var" }, 1..) |name, i| {
        none.storage[i] = .{ .name = name, .dtype = .f32, .offset = @sizeOf(@TypeOf(w)) + (i - 1) * out * 4, .size = out, .byte_size = out * 4, .shape = .{ out, 0, 0, 0, 0, 0, 0, 0 }, .n_dims = 1 };
    }
    none.index = .{ .file = .{ .base = &bytes, .file_size = bytes.len, .header_size = 0, .data_offset = 0 }, .tensors = none.storage[0..5] };
    const r = try Rise.load(&l, "", channels, out);
    try r.run(h, from, size, to);
    var large: [8 * 12 * out]f32 = undefined;
    try hand.Bench.get(&large, to);
    // As PyTorch says it: each old pixel spreads its weights over the new
    // ones from twice its place on, one place cut; the shift keeps all above
    // zero.
    var want: [8 * 12 * out]f32 = @splat(50);
    for (0..4) |y| for (0..6) |z| for (0..channels) |c| for (0..out) |o| for (0..9) |k| {
        const a = 2 * y + k / 3;
        const b = 2 * z + k % 3;
        if (a < 1 or b < 1 or a > 8 or b > 12) continue;
        want[((a - 1) * 12 + b - 1) * out + o] += x[(y * 6 + z) * channels + c] * w[(c * out + o) * 9 + k];
    };
    for (want, large) |p, q| try testing.expectApproxEqAbs(p, q, 1e-3);
}

test "singing: a turn of the recurrent layer, by its formula" {
    const S = struct {
        var w: Way = undefined;
    };
    gen.schedule.noise(5, &S.w.in);
    gen.schedule.noise(6, &S.w.own);
    gen.schedule.noise(7, &S.w.bias[0]);
    gen.schedule.noise(8, &S.w.bias[1]);
    for (&S.w.in) |*v| v.* *= 0.05;
    for (&S.w.own) |*v| v.* *= 0.05;
    var x: [features]f32 = undefined;
    gen.schedule.noise(9, &x);
    var last: [state]f32 = undefined;
    gen.schedule.noise(10, &last);
    const before = last;
    turn(&S.w, &x, &last);
    for ([_]usize{ 0, 17, state - 1 }) |i| {
        var a: [3][2]f64 = undefined;
        for (&a, 0..) |*v, part| {
            v.* = .{ S.w.bias[0][part * state + i], S.w.bias[1][part * state + i] };
            for (x, 0..) |y, k| v[0] += @as(f64, S.w.in[(part * state + i) * features + k]) * y;
            for (before, 0..) |y, k| v[1] += @as(f64, S.w.own[(part * state + i) * state + k]) * y;
        }
        const r = 1 / (1 + @exp(-a[0][0] - a[0][1]));
        const z = 1 / (1 + @exp(-a[1][0] - a[1][1]));
        const n = std.math.tanh(a[2][0] + r * a[2][1]);
        try testing.expectApproxEqAbs(@as(f32, @floatCast((1 - z) * n + z * before[i])), last[i], 1e-5);
    }
}
