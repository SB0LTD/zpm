//! How much noise is left before each step, and the noise itself.
const std = @import("std");

pub const max_steps = 50;

/// Noise left before each step, from 1 (or what `strength` makes of it) down,
/// and 0 after the last: as the reference's flow-matching Euler scheduler
/// with a shift of 3. `strength` 1 starts from nothing but noise; with less
/// the steps are as dense and there are fewer of them.
pub fn levels(steps: u32, strength: f32, out: *[max_steps + 1]f32) []f32 {
    const step = 1 / @as(f64, @floatFromInt(steps));
    var n: usize = 0;
    // A last step under half of a whole one is left to the step before it.
    while (n < steps) : (n += 1) {
        const s = @as(f64, strength) - @as(f64, @floatFromInt(n)) * step;
        if (s < step / 2 and n != 0) break;
        out[n] = @floatCast(3 * s / (1 + 2 * s));
    }
    out[n] = 0;
    return out[0 .. n + 1];
}

/// The levels of `steps` steps from `start` down.
pub fn from(steps: u32, start: f32, out: *[max_steps + 1]f32) []f32 {
    const all = levels(steps, 1, out);
    const s = start / (3 - 2 * start);
    var n: usize = 1;
    // One that is hardly lower than the first is left out.
    const least = 0.5 / @as(f32, @floatFromInt(steps));
    for (all[0..steps], 0..) |level, i| {
        const at = 1 - @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        if (at > s - least) continue;
        out[n] = level;
        n += 1;
    }
    out[0] = start;
    out[n] = 0;
    return out[0 .. n + 1];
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
        const a = mix(start +% i);
        const b = mix(start +% i +% 1);
        const u = (@as(f64, @floatFromInt(a >> 11)) + 1) * 0x1p-53;
        const angle = @as(f64, @floatFromInt(b >> 11)) * 0x1p-53 * 2 * std.math.pi;
        const r = @sqrt(-2 * @log(u));
        out[i] = @floatCast(r * @cos(angle));
        if (i + 1 < out.len) out[i + 1] = @floatCast(r * @sin(angle));
    }
}

test "the levels are the reference's" {
    var buf: [max_steps + 1]f32 = undefined;
    // FlowMatchEulerDiscreteScheduler(shift=3) with sigmas linspace(1, 1/8, 8)
    const want = [_]f32{ 1, 0.95454544, 0.9, 0.8333333, 0.75, 0.6428571, 0.5, 0.3, 0 };
    const got = levels(8, 1, &buf);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-6);
    // Its picture-to-picture pipeline at 5/8 starts at the fourth of them.
    const part = levels(8, 0.625, &buf);
    try std.testing.expectEqual(6, part.len);
    for (want[3..], part) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-6);
    try std.testing.expectEqual(2, levels(8, 0.01, &buf).len);
    try std.testing.expectEqual(2, levels(1, 1, &buf).len);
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
}

test "levels from some noise down" {
    var buf: [max_steps + 1]f32 = undefined;
    const got = from(8, 0.947, &buf);
    const want = [_]f32{ 0.947, 0.9, 0.8333333, 0.75, 0.6428571, 0.5, 0.3, 0 };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-6);
    // Always down to nothing, however little noise and however many steps.
    for ([_]u32{ 1, 2, 8, 20 }) |steps| for ([_]f32{ 1, 0.985, 0.5, 0.01 }) |start| {
        const l = from(steps, start, &buf);
        try std.testing.expect(l.len >= 2 and l.len <= steps + 2 and l[0] == start and l[l.len - 1] == 0);
        for (l[1..], l[0 .. l.len - 1]) |low, high| try std.testing.expect(low < high);
    };
}

test "strength" {
    // A small picture starts as the reference's scheduler would, a large one with more noise.
    try std.testing.expectApproxEqAbs(0.8181818, first(0.6, 256 * 256), 1e-6);
    try std.testing.expectApproxEqAbs(0.9473684, first(0.6, 1024 * 1024), 1e-6);
    try std.testing.expectEqual(1, first(1, 1024 * 1024));
}
