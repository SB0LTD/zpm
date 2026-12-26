//! How much noise is left before each step, and the noise itself.
const std = @import("std");

pub const max_steps = 50;

/// How the noise goes down over the steps.
pub const Plan = struct {
    steps: u32 = 8,
    /// Above 1 more of the steps are spent where there is much noise.
    shift: f32 = 3,
    spread: Spread = .even,

    pub const Spread = enum {
        /// As the model was made for.
        even,
        /// Closer together at both ends.
        ends,
    };

    /// Where step `n` starts on a way from 1 to 0, before the shift.
    fn at(p: Plan, n: usize) f64 {
        const t = 1 - @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(p.steps));
        return switch (p.spread) {
            .even => t,
            .ends => std.math.pow(f64, @sin(t * std.math.pi / 2), 2),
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
    for ([_]u32{ 1, 2, 8, 20 }) |steps| for ([_]f32{ 1, 0.985, 0.5, 0.01 }) |start| for (std.enums.values(Plan.Spread)) |spread| for ([_]f32{ 1, 3, 12 }) |shift| {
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
