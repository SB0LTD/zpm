//! How much noise is left before each step, and the noise itself.
const std = @import("std");

pub const max_steps = 50;
pub const max_shift = 100;

/// How the noise goes down over the steps.
pub const Plan = struct {
    steps: u32 = 8,
    /// Above 1 more of the steps are spent where there is much noise.
    shift: f32 = 3,
    /// 0: `shift` for every size. Otherwise `shift` is for a picture of 256
    /// tokens and this for one of 4096; see `sized`.
    shift_large: f32 = 0,
    spread: Spread = .even,

    pub const Spread = enum {
        /// As the model was made for.
        even,
        /// Closer together at both ends.
        ends,
        /// From the first to the last level of `even`, closer together the
        /// less noise there is: Karras et al., "Elucidating the Design Space
        /// of Diffusion-Based Generative Models", equation 5 with rho = 7.
        karras,
        /// The same, each level the same part of the one before.
        exponential,
    };

    /// The plan for a picture of so many tokens, with one shift. Between and
    /// beyond the two sizes the shift's logarithm goes straight on, as in
    /// FLUX's calculate_shift, whose 0.5 and 1.15 are the logarithms of
    /// shifts of 1.65 and 3.16.
    pub fn sized(p: Plan, tokens: usize) Plan {
        if (p.shift_large == 0) return p;
        const low = @log(@as(f64, p.shift));
        const high = @log(@as(f64, p.shift_large));
        const part = (@as(f64, @floatFromInt(tokens)) - 256) / (4096 - 256);
        var one = p;
        one.shift_large = 0;
        one.shift = @floatCast(std.math.clamp(@exp(low + (high - low) * part), 1, max_shift));
        return one;
    }

    /// Level `n` of those that lie between the first and the last of `even`.
    fn shaped(p: Plan, n: usize) f32 {
        if (n == p.steps) return 0;
        if (n == 0) return 1;
        const least: f64 = (Plan{ .steps = p.steps, .shift = p.shift }).shifted(1 / @as(f64, @floatFromInt(p.steps)));
        const part = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(p.steps - 1));
        if (p.spread == .exponential) return @floatCast(@exp(@log(least) * part));
        const rho: f64 = 7;
        const low = std.math.pow(f64, least, 1 / rho);
        return @floatCast(std.math.pow(f64, 1 + part * (low - 1), rho));
    }

    /// Where step `n` starts on a way from 1 to 0, before the shift.
    fn at(p: Plan, n: usize) f64 {
        const t = 1 - @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(p.steps));
        return switch (p.spread) {
            .even => t,
            .ends => std.math.pow(f64, @sin(t * std.math.pi / 2), 2),
            .karras, .exponential => unreachable,
        };
    }
    fn shifted(p: Plan, s: f64) f32 {
        return @floatCast(p.shift * s / (1 + (p.shift - 1) * s));
    }

    /// Noise left before each step, from 1 down, and 0 after the last: as
    /// the reference's flow-matching Euler scheduler.
    pub fn levels(p: Plan, out: *[max_steps + 1]f32) []f32 {
        return p.from(1, out);
    }
    /// The same from `start` on: the steps are as dense, there are fewer.
    pub fn from(p: Plan, start: f32, out: *[max_steps + 1]f32) []f32 {
        if (p.spread == .karras or p.spread == .exponential) {
            out[0] = start;
            var n: usize = 1;
            for (1..p.steps) |i| {
                const here = p.shaped(i);
                if (start < 1 and n == 1 and here > start - (here - p.shaped(i + 1)) / 2) continue;
                out[n] = here;
                n += 1;
            }
            out[n] = 0;
            return out[0 .. n + 1];
        }
        const s = start / (p.shift - (p.shift - 1) * @as(f64, start));
        out[0] = start;
        var n: usize = 1;
        for (1..p.steps) |i| {
            const here = p.at(i);
            // One that is hardly lower than the first is left out.
            if (n == 1 and here > s - (here - p.at(i + 1)) / 2) continue;
            out[n] = p.shifted(here);
            n += 1;
        }
        out[n] = 0;
        return out[0 .. n + 1];
    }
};

/// UniPC with B2, second order, for the finished picture as the model sees it:
/// Zhao et al., "UniPC: A Unified Predictor-Corrector Framework for Fast
/// Sampling of Diffusion Models", as diffusers' UniPCMultistepScheduler works
/// it out. Each result is a sum, so these are the amounts.
pub const UniPc = struct {
    /// ln(picture / noise)
    fn side(level: f64) f64 {
        return @log(1 - level) - @log(level);
    }
    pub const Next = struct { x: f32, now: f32, before: f32 = 0 };
    /// From `level` to `next`. `last` is the level before; 0: there is none.
    pub fn predict(last: f32, level: f32, next: f32) Next {
        const keep = @as(f64, next) / level;
        // alpha B(h) of the paper comes to just this for a straight way.
        const take = 1 - keep;
        if (last == 0 or next == 0) return .{ .x = @floatCast(keep), .now = @floatCast(take) };
        const r = (side(last) - side(level)) / (side(next) - side(level));
        const bend = take * 0.5 / r;
        return .{ .x = @floatCast(keep), .now = @floatCast(take - bend), .before = @floatCast(bend) };
    }
    pub const Again = struct { last: f32, now: f32, before: f32, older: f32 = 0 };
    /// The step from `last` to `level` once more, now that it is known what
    /// the model sees at `level`: sums of the picture before that step and of
    /// what was seen now, then and a step earlier, at `older` (0: that step
    /// was made without it).
    pub fn correct(older: f32, last: f32, level: f32) Again {
        const keep = @as(f64, level) / last;
        const take = 1 - keep;
        const h = side(level) - side(last);
        const all = std.math.expm1(-h);
        const one = all / -h - 1;
        const b1 = one / all;
        if (older == 0) return .{ .last = @floatCast(keep), .now = @floatCast(take / 2), .before = @floatCast(take / 2) };
        const b2 = (one / -h - 0.5) * 2 / all;
        const r = (side(older) - side(last)) / h;
        // [1 1; r 1] (then, now) = (b1, b2)
        const then = (b1 - b2) / (1 - r);
        const now = take * (b1 - then);
        const early = take * then / r;
        return .{ .last = @floatCast(keep), .now = @floatCast(now), .before = @floatCast(take - now - early), .older = @floatCast(early) };
    }
};

/// Guidance: away from what the model makes of the words to leave out. 0 is
/// none, as Z-Image counts it; others call the same amount 1 more. `rescale`
/// is how far the result's spread goes back to that without guidance: Lin et
/// al., "Common Diffusion Noise Schedules and Sample Steps are Flawed", 3.4.
pub fn guide(way: []f32, left: []const f32, amount: f32, rescale: f32) void {
    const before = if (rescale != 0) spreadOf(way) else 0;
    for (way, left) |*w, l| w.* += amount * (w.* - l);
    if (rescale == 0) return;
    const after = spreadOf(way);
    if (after == 0) return;
    const by: f32 = @floatCast(rescale * before / after + 1 - rescale);
    for (way) |*w| w.* *= by;
}
fn spreadOf(x: []const f32) f64 {
    const n: f64 = @floatFromInt(x.len);
    var sum: f64 = 0;
    for (x) |v| sum += v;
    const middle = sum / n;
    var squares: f64 = 0;
    for (x) |v| squares += (v - middle) * (v - middle);
    return @sqrt(squares / n);
}

test "a shift for each size" {
    const p: Plan = .{ .shift = 1.6487213, .shift_large = 3.1581929 };
    // exp(calculate_shift(...)) with FLUX's 0.5 and 1.15
    try std.testing.expectApproxEqAbs(1.6487213, p.sized(256).shift, 1e-5);
    try std.testing.expectApproxEqAbs(2.6555895, p.sized(3072).shift, 1e-4);
    try std.testing.expectApproxEqAbs(3.1581929, p.sized(4096).shift, 1e-5);
    try std.testing.expectEqual(max_shift, (Plan{ .shift = 1, .shift_large = 100 }).sized(16384).shift);
    try std.testing.expectEqual(3, (Plan{}).sized(4096).shift);
}

test "guidance" {
    var way = [_]f32{ 1, 2, 3, 6 };
    guide(&way, &.{ 0, 2, 4, 5 }, 2, 0);
    try std.testing.expectEqual([4]f32{ 3, 2, 1, 8 }, way);
    way = .{ 1, 2, 3, 6 };
    guide(&way, &.{ 0, 2, 4, 5 }, 2, 1);
    try std.testing.expectApproxEqAbs(spreadOf(&.{ 1, 2, 3, 6 }), spreadOf(&way), 1e-6);
}

/// How much noise makes of a picture what `strength` says. A large picture
/// shows the same through more noise than a small one, as more places tell of
/// each thing in it: the ratio of noise to picture grows with the side.
pub fn first(strength: f32, pixels: u64) f32 {
    if (strength >= 1) return 1;
    const side = @sqrt(@as(f32, @floatFromInt(pixels))) / 256;
    const ratio = 3 * strength / (1 - strength) * side;
    return ratio / (1 + ratio);
}

fn mix(x: u64) u64 {
    var z = x +% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// Normal numbers that depend on the seed and the place alone, so that the
/// same seed gives the same picture on every computer and in every version.
pub fn noise(seed: u64, out: []f32) void {
    const start = mix(seed);
    var i: usize = 0;
    while (i < out.len) : (i += 2) {
        var two: [2]f32 = undefined;
        pair(start, i, &two);
        out[i] = two[0];
        if (i + 1 < out.len) out[i + 1] = two[1];
    }
}
fn pair(start: u64, i: usize, two: *[2]f32) void {
    const a = mix(start +% i);
    const b = mix(start +% i +% 1);
    const u = (@as(f64, @floatFromInt(a >> 11)) + 1) * 0x1p-53;
    const angle = @as(f64, @floatFromInt(b >> 11)) * 0x1p-53 * 2 * std.math.pi;
    const r = @sqrt(-2 * @log(u));
    two.* = .{ @floatCast(r * @cos(angle)), @floatCast(r * @sin(angle)) };
}

/// Between two noises on a round way, so that it stays noise as strong.
pub fn blend(a: []f32, other_seed: u64, share: f32) void {
    const angle = share * std.math.pi / 2;
    // Two different noises of this size are at a right angle.
    const start = mix(other_seed);
    var i: usize = 0;
    while (i < a.len) : (i += 2) {
        var two: [2]f32 = undefined;
        pair(start, i, &two);
        for (a[i..@min(a.len, i + 2)], two[0..@min(2, a.len - i)]) |*x, y| x.* = @cos(angle) * x.* + @sin(angle) * y;
    }
}

test "noise is normal, and the seed decides it" {
    var a: [20001]f32 = undefined;
    var b: [20001]f32 = undefined;
    noise(7, &a);
    noise(7, &b);
    try std.testing.expectEqualSlices(f32, &a, &b);
    noise(8, &b);
    var sum: f64 = 0;
    var squares: f64 = 0;
    var together: f64 = 0;
    for (a, b) |x, y| {
        sum += x;
        squares += x * x;
        together += x * y;
    }
    const n: f64 = a.len;
    try std.testing.expect(@abs(sum / n) < 0.03 and @abs(squares / n - 1) < 0.05 and @abs(together / n) < 0.03);
    // A variation: as strong, and like the first by what is said.
    var c = a;
    blend(&c, 8, 0.25);
    squares = 0;
    together = 0;
    for (a, c) |x, y| {
        squares += y * y;
        together += x * y;
    }
    try std.testing.expect(@abs(squares / n - 1) < 0.05 and @abs(together / n - @cos(0.125 * std.math.pi)) < 0.05);
    blend(&a, 8, 1);
    for (a, b) |x, y| try std.testing.expectApproxEqAbs(y, x, 1e-5);
}

test "levels from some noise down" {
    var buf: [max_steps + 1]f32 = undefined;
    const got = (Plan{}).from(0.947, &buf);
    const want = [_]f32{ 0.947, 0.9, 0.8333333, 0.75, 0.6428571, 0.5, 0.3, 0 };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-6);
    // Always down to nothing, however little noise and however many steps.
    for ([_]u32{ 1, 2, 8, 20, 50 }) |steps| for ([_]f32{ 1, 0.985, 0.5, 0.01 }) |start| for (std.enums.values(Plan.Spread)) |spread| for ([_]f32{ 1, 3, 12, 100 }) |shift| {
        const l = (Plan{ .steps = steps, .shift = shift, .spread = spread }).from(start, &buf);
        try std.testing.expect(l.len >= 2 and l.len <= steps + 1 and l[0] == start and l[l.len - 1] == 0);
        for (l[1..], l[0 .. l.len - 1]) |low, high| try std.testing.expect(low < high);
    };
}

test "strength" {
    // A small picture starts as the reference's scheduler would, a large one with more noise.
    try std.testing.expectApproxEqAbs(0.8181818, first(0.6, 256 * 256), 1e-6);
    try std.testing.expectApproxEqAbs(0.9473684, first(0.6, 1024 * 1024), 1e-6);
    try std.testing.expectEqual(1, first(1, 1024 * 1024));
}

test "the levels are the reference's" {
    var buf: [max_steps + 1]f32 = undefined;
    // FlowMatchEulerDiscreteScheduler(shift=3) with sigmas linspace(1, 1/8, 8)
    const want = [_]f32{ 1, 0.95454544, 0.9, 0.8333333, 0.75, 0.6428571, 0.5, 0.3, 0 };
    const got = (Plan{}).levels(&buf);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-6);
    // Without a shift they are as far from each other all the way.
    for ((Plan{ .steps = 4, .shift = 1 }).levels(&buf), [_]f32{ 1, 0.75, 0.5, 0.25, 0 }) |a, b| try std.testing.expectApproxEqAbs(b, a, 1e-6);
    try std.testing.expectEqual(2, (Plan{ .steps = 1 }).levels(&buf).len);
}
