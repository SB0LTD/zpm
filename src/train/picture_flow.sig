//! What the picture model learns from: a picture mixed with noise, and the
//! straight way from that noise to the picture (flow matching, Lipman et al.
//! 2022; Liu et al. 2022). The loss is the mean square of how far the model's
//! answer is from it.
//!
//!     x = (1 - level) picture + level noise        level 1: only noise
//!     answer wanted = picture - noise              time the model is told: 1 - level
const std = @import("std");
const picture_model = @import("picture_model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

pub const channels = 16;
/// Numbers of a token: 2 by 2 places.
pub const patch = 4 * channels;

/// How much noise the pictures get, over a run.
pub const Levels = struct {
    pub const Spread = enum {
        /// All as often.
        even,
        /// Those in the middle more often: the side of a level, log(l / (1 -
        /// l)), is a normal number (Esser et al. 2024).
        middle,
    };
    spread: Spread = .even,
    /// Above 1 there is more noise; as `Plan.shift` when pictures are made.
    shift: f64 = 3,

    /// `u` lies between 0 and 1.
    pub fn at(l: Levels, u: f64) f64 {
        const s = switch (l.spread) {
            .even => u,
            .middle => 1 / (1 + @exp(-bell(u))),
        };
        // Neither end: only noise says nothing of the picture, and without
        // any there is nothing to find.
        return std.math.clamp(l.shift * s / (1 + (l.shift - 1) * s), 1e-3, 1 - 1e-3);
    }
    /// For picture `i` of the `n` of a step. They stand evenly apart, so that
    /// no step sees only much or only little noise.
    pub fn draw(l: Levels, key: u64, i: usize, n: usize) f64 {
        const u = random.unit(key, 0) + @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        return l.at(u - @floor(u));
    }
    /// The middles of `n` equal parts, to measure at the same levels always.
    pub fn fixed(l: Levels, i: usize, n: usize) f64 {
        return l.at((@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(n)));
    }
};
/// The normal number below which a share `u` of all lies, by halving.
fn bell(u: f64) f64 {
    var low: f64 = -6;
    var high: f64 = 6;
    for (0..50) |_| {
        const x = (low + high) / 2;
        if (below(x) < u) low = x else high = x;
    }
    return (low + high) / 2;
}
/// Abramowitz and Stegun 7.1.26: right to 2e-7.
fn below(x: f64) f64 {
    const z = @abs(x) / @sqrt(2.0);
    const t = 1 / (1 + 0.3275911 * z);
    const rest = t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429)))) * @exp(-z * z) / 2;
    return if (x > 0) 1 - rest else rest;
}

/// Normal numbers that depend on key and place alone.
pub fn noise(key: u64, out: []f32) void {
    var i: usize = 0;
    while (i < out.len) : (i += 2) {
        const r = @sqrt(-2 * @log(1 - random.unit(key, i)));
        const angle = random.unit(key, i + 1) * 2 * std.math.pi;
        out[i] = @floatCast(r * @cos(angle));
        if (i + 1 < out.len) out[i + 1] = @floatCast(r * @sin(angle));
    }
}
/// Latents [high][wide][channel] to tokens [high/2 * wide/2][2][2][channel].
pub fn toTokens(places: []const f32, high: usize, wide: usize, out: []f32) void {
    for (0..high) |y| for (0..wide) |x| {
        const at = (y / 2 * (wide / 2) + x / 2) * 4 + (y % 2) * 2 + x % 2;
        out[at * channels ..][0..channels].* = places[(y * wide + x) * channels ..][0..channels].*;
    };
}

/// The way back from `toTokens`.
pub fn toPlaces(tokens: []const f32, high: usize, wide: usize, out: []f32) void {
    for (0..high) |y| for (0..wide) |x| {
        const at = (y / 2 * (wide / 2) + x / 2) * 4 + (y % 2) * 2 + x % 2;
        out[(y * wide + x) * channels ..][0..channels].* = tokens[at * channels ..][0..channels].*;
    };
}

/// One picture or clip, its caption, and the noise it gets.
pub const Look = struct {
    /// Of a clip.
    frames: usize = 1,
    /// In tokens.
    high: usize,
    wide: usize,
    /// [high * wide][patch]
    picture: []const f32,
    /// [any][word_width]
    words: []const f32,
    level: f64,
    /// Decides the noise.
    key: u64,
};

pub fn Flow(comptime F: type) type {
    return struct {
        const Self = @This();
        x: []F,
        noise: []f32,
        words: []F,
        pull: []F,

        /// For pictures of so many tokens with so many words' numbers.
        pub fn init(memory: *Memory, tokens: usize, size: usize, word_numbers: usize) error{NotEnoughMemory}!Self {
            return .{
                .x = try memory.take(F, tokens * size),
                .noise = try memory.take(f32, tokens * size),
                .words = try memory.take(F, if (F == f32) 0 else word_numbers),
                .pull = try memory.take(F, tokens * size),
            };
        }
        /// The loss of a picture, the mean over its numbers. With `how` it is
        /// learned: `share` of its gradients is added to the model's.
        /// `m` is a pointer to a model with `see` and `learn`.
        pub fn pass(f: *Self, m: anytype, look: *const Look, share: f64, how: ?*const picture_model.How) !f64 {
            const n = look.picture.len;
            const level = look.level;
            noise(look.key, f.noise[0..n]);
            for (f.x[0..n], look.picture, f.noise[0..n]) |*x, p, z| x.* = @floatCast((1 - level) * p + level * z);
            const words = if (F == f32) look.words else blk: {
                for (f.words[0..look.words.len], look.words) |*o, v| o.* = v;
                break :blk f.words[0..look.words.len];
            };
            const got = try m.see(&.{ .frames = look.frames, .high = look.high, .wide = look.wide, .x = f.x[0..n], .words = words, .time = 1 - level }, how orelse &.{});
            const by = 2 * share / @as(f64, @floatFromInt(n));
            var total: f64 = 0;
            for (got, f.pull[0..n], look.picture, f.noise[0..n]) |y, *d, p, z| {
                const off = @as(f64, y) - (@as(f64, p) - z);
                total += off * off;
                d.* = @floatCast(off * by);
            }
            if (how) |h| try m.learn(f.pull[0..n], h);
            return total / @as(f64, @floatFromInt(n));
        }
    };
}
/// The loss of an answer that is always nothing: what any model must beat.
pub fn nothing(look: *const Look, room: []f32) f64 {
    const z = room[0..look.picture.len];
    noise(look.key, z);
    var total: f64 = 0;
    for (look.picture, z) |p, v| total += (@as(f64, p) - v) * (@as(f64, p) - v);
    return total / @as(f64, @floatFromInt(z.len));
}

test "levels: where they lie, and that a step has all kinds" {
    const t = std.testing;
    const even: Levels = .{ .shift = 1 };
    try t.expectApproxEqAbs(0.25, even.at(0.25), 1e-12);
    try t.expectApproxEqAbs(0.75, (Levels{ .shift = 3 }).at(0.5), 1e-12);
    const middle: Levels = .{ .spread = .middle, .shift = 1 };
    // One and two sides of the bell.
    try t.expectApproxEqAbs(0.5, middle.at(0.5), 1e-6);
    try t.expectApproxEqAbs(1 / (1 + @exp(@as(f64, -1.0))), middle.at(0.841344746), 1e-5);
    try t.expectApproxEqAbs(1 / (1 + @exp(@as(f64, 2.0))), middle.at(0.022750132), 1e-5);
    for ([_]Levels{ even, middle, .{ .shift = 6 } }) |l| {
        try t.expect(l.at(0) > 0 and l.at(1) < 1);
        var last: f64 = 0;
        for (0..100) |i| {
            const x = l.at(@as(f64, @floatFromInt(i)) / 100);
            try t.expect(x >= last);
            last = x;
        }
    }
    for (0..20) |key| {
        var parts: u32 = 0;
        for (0..4) |i| parts |= @as(u32, 1) << @intFromFloat(even.draw(key, i, 4) * 4);
        try t.expectEqual(15, parts);
    }
}
test "noise is normal, tokens are 2 by 2 places" {
    const t = std.testing;
    const S = struct {
        var z: [100_001]f32 = undefined;
    };
    noise(3, &S.z);
    var sums: [3]f64 = @splat(0);
    for (S.z) |x| {
        sums[0] += x;
        sums[1] += @as(f64, x) * x;
        sums[2] += @floatFromInt(@intFromBool(@abs(x) < 1));
    }
    try t.expectApproxEqAbs(0, sums[0] / S.z.len, 0.02);
    try t.expectApproxEqAbs(1, sums[1] / S.z.len, 0.03);
    try t.expectApproxEqAbs(0.6827, sums[2] / S.z.len, 0.01);
    var a: [4 * 6 * channels]f32 = undefined;
    for (&a, 0..) |*x, i| x.* = @floatFromInt(i);
    var b: [a.len]f32 = undefined;
    toTokens(&a, 4, 6, &b);
    // Second token, its third place: line 1, column 2.
    try t.expectEqual(a[(1 * 6 + 2) * channels], b[(1 * 4 + 2) * channels]);
    var c: [a.len]f32 = undefined;
    toPlaces(&b, 4, 6, &c);
    try t.expectEqualSlices(f32, &a, &c);
}
test "flow: a right answer costs nothing, and the pull is the loss's slope" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        /// Answers with what lies in `says`.
        const Fake = struct {
            says: [2 * patch]f64 = undefined,
            pull: [2 * patch]f64 = undefined,
            time: f64 = 0,
            x: [2 * patch]f64 = undefined,
            const Item = picture_model.Model(f64).Item;
            fn see(f: *@This(), item: *const Item, _: *const picture_model.How) error{Stopped}![]const f64 {
                f.time = item.time;
                @memcpy(&f.x, item.x);
                return &f.says;
            }
            fn learn(f: *@This(), pull: []const f64, _: *const picture_model.How) error{Stopped}!void {
                @memcpy(&f.pull, pull);
            }
        };
        var fake: Fake = .{};
    };
    defer S.memory.close();
    var flow = try Flow(f64).init(&S.memory, 2, patch, 5);
    var picture: [2 * patch]f32 = undefined;
    for (&picture, 0..) |*x, i| x.* = @floatCast(random.unit(1, i) * 3 - 1);
    const look: Look = .{ .high = 1, .wide = 2, .picture = &picture, .words = &.{ 1, 2, 3, 4, 5 }, .level = 0.8, .key = 9 };
    var z: [2 * patch]f32 = undefined;
    noise(9, &z);
    for (&S.fake.says, picture, z) |*o, p, v| o.* = @as(f64, p) - v;
    try t.expectApproxEqAbs(0, try flow.pass(&S.fake, &look, 1, null), 1e-20);
    try t.expectApproxEqAbs(0.2, S.fake.time, 1e-12);
    // Following the right answer from x leads to the picture.
    for (S.fake.x, S.fake.says, picture) |x, w, p| try t.expectApproxEqAbs(p, x + 0.8 * w, 1e-6);
    @memset(&S.fake.says, 0);
    try t.expectApproxEqAbs(nothing(&look, &z), try flow.pass(&S.fake, &look, 1, null), 1e-12);
    for (&S.fake.says, 0..) |*o, i| o.* = random.unit(2, i);
    _ = try flow.pass(&S.fake, &look, 0.25, &.{});
    const pull = S.fake.pull;
    for ([_]usize{ 0, 17, 100 }) |i| {
        const old = S.fake.says[i];
        S.fake.says[i] = old + 1e-4;
        const up = try flow.pass(&S.fake, &look, 1, null);
        S.fake.says[i] = old - 1e-4;
        const down = try flow.pass(&S.fake, &look, 1, null);
        S.fake.says[i] = old;
        try t.expectApproxEqAbs((up - down) / 2e-4 * 0.25, pull[i], 1e-9);
    }
}
test "flow: a small picture model learns a picture by heart" {
    const picture_model_test = @import("picture_model_test.sig");
    const S = struct {
        var b: picture_model_test.Build(f32) = undefined;
    };
    S.b = .{};
    const b = &S.b;
    try b.pool.start(3);
    defer b.pool.stop();
    defer b.memory.close();
    try b.make(picture_model_test.tiny, .all, false);
    const m = &b.m;
    const item = b.item();
    var flow = try Flow(f32).init(&b.memory, item.high * item.wide, m.shape.patch, 0);
    const look: Look = .{ .high = item.high, .wide = item.wide, .picture = item.x, .words = item.words, .level = 0.5, .key = 3 };
    // Adam, as simple as it can be.
    const first = try b.memory.take([]f32, m.params.len);
    const second = try b.memory.take([]f32, m.params.len);
    for (first, second, m.params) |*x, *y, *p| {
        x.* = try b.memory.take(f32, p.w.len);
        y.* = try b.memory.take(f32, p.w.len);
    }
    const before = try flow.pass(m, &look, 1, null);
    for (1..301) |step| {
        for (m.params) |*p| @memset(p.g, 0);
        _ = try flow.pass(m, &look, 1, &.{});
        const n: f64 = @floatFromInt(step);
        const by: f32 = @floatCast(0.01 * @sqrt(1 - std.math.pow(f64, 0.999, n)) / (1 - std.math.pow(f64, 0.9, n)));
        for (first, second, m.params) |x, y, *p| for (x, y, p.w, p.g) |*u, *v, *w, g| {
            u.* = 0.9 * u.* + 0.1 * g;
            v.* = 0.999 * v.* + 0.001 * g * g;
            w.* -= by * u.* / (@sqrt(v.*) + 1e-8);
        };
    }
    const after = try flow.pass(m, &look, 1, null);
    if (!(after < before / 3)) {
        std.debug.print("the loss was {d} and is {d}\n", .{ before, after });
        return error.NothingLearned;
    }
}
