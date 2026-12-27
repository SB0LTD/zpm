//! Enlarges lines of numbers with any count of channels, by Pillow's rules
//! (Resample.c) without rounding: a place's middle lies at a half, weights
//! beyond the border are left out and the others make up for them.
const std = @import("std");

pub const Filter = enum {
    /// a = -0.5, over 4 places.
    bicubic,
    /// Over 6: sharper, with a faint seam beside hard edges.
    lanczos,

    fn reach(f: Filter) f64 {
        return if (f == .bicubic) 2 else 3;
    }
    fn at(f: Filter, distance: f64) f64 {
        const x = @abs(distance);
        if (f == .lanczos) return if (x < 3) sinc(x) * sinc(x / 3) else 0;
        if (x < 1) return (1.5 * x - 2.5) * x * x + 1;
        return if (x < 2) ((-0.5 * x + 2.5) * x - 4) * x + 2 else 0;
    }
};
fn sinc(x: f64) f64 {
    return if (x == 0) 1 else @sin(std.math.pi * x) / (std.math.pi * x);
}

const Taps = struct {
    first: usize,
    n: usize,
    w: [7]f32,

    fn of(f: Filter, i: usize, in: usize, out: usize) Taps {
        const scale = @as(f64, @floatFromInt(in)) / @as(f64, @floatFromInt(out));
        const middle = (@as(f64, @floatFromInt(i)) + 0.5) * scale;
        const first: usize = @intFromFloat(@max(0, @trunc(middle - f.reach() + 0.5)));
        const end = @min(in, @as(usize, @intFromFloat(@trunc(middle + f.reach() + 0.5))));
        var t: Taps = .{ .first = first, .n = end - first, .w = undefined };
        var sum: f64 = 0;
        for (first..end) |x| sum += f.at(@as(f64, @floatFromInt(x)) + 0.5 - middle);
        for (t.w[0..t.n], first..) |*w, x| w.* = @floatCast(f.at(@as(f64, @floatFromInt(x)) + 0.5 - middle) / sum);
        return t;
    }
};

/// `in` [high][wide][channels] to `out` [to_high][to_wide][channels], no side
/// smaller. `work` holds high * to_wide * channels.
pub fn resize(f: Filter, comptime channels: usize, in: []const f32, high: usize, wide: usize, out: []f32, to_high: usize, to_wide: usize, work: []f32) void {
    std.debug.assert(to_high >= high and to_wide >= wide);
    const V = @Vector(channels, f32);
    for (0..to_wide) |x| {
        const t: Taps = .of(f, x, wide, to_wide);
        for (0..high) |y| {
            var sum: V = @splat(0);
            for (t.w[0..t.n], t.first..) |w, u| sum += @as(V, @splat(w)) * @as(V, in[(y * wide + u) * channels ..][0..channels].*);
            work[(y * to_wide + x) * channels ..][0..channels].* = sum;
        }
    }
    for (0..to_high) |y| {
        const t: Taps = .of(f, y, high, to_high);
        const line = out[y * to_wide * channels ..][0 .. to_wide * channels];
        @memset(line, 0);
        for (t.w[0..t.n], t.first..) |w, v| for (line, work[v * to_wide * channels ..][0..line.len]) |*o, x| {
            o.* += w * x;
        };
    }
}

test "enlarging keeps what is flat and what rises evenly" {
    const t = std.testing;
    var in: [9 * 8 * 3]f32 = undefined;
    for (0..9) |y| for (0..8) |x| {
        in[(y * 8 + x) * 3 ..][0..3].* = .{ 0.75, @floatFromInt(x), @floatFromInt(y) };
    };
    var out: [18 * 24 * 3]f32 = undefined;
    var work: [9 * 24 * 3]f32 = undefined;
    for ([_]Filter{ .bicubic, .lanczos }) |f| {
        resize(f, 3, &in, 9, 8, &out, 18, 24, &work);
        for (0..18) |y| for (0..24) |x| try t.expectApproxEqAbs(0.75, out[(y * 24 + x) * 3], 1e-5);
    }
    // Away from the border bicubic follows a slope: Lanczos nearly.
    resize(.bicubic, 3, &in, 9, 8, &out, 18, 24, &work);
    for (6..12) |y| for (9..15) |x| {
        const p = out[(y * 24 + x) * 3 ..][0..3];
        try t.expectApproxEqAbs((@as(f32, @floatFromInt(x)) + 0.5) / 3 - 0.5, p[1], 0.05);
        try t.expectApproxEqAbs((@as(f32, @floatFromInt(y)) + 0.5) / 2 - 0.5, p[2], 0.05);
    };
    // The same size changes nothing.
    var same: [9 * 8 * 3]f32 = undefined;
    resize(.lanczos, 3, &in, 9, 8, &same, 9, 8, &work);
    for (in, same) |a, b| try t.expectApproxEqAbs(a, b, 1e-6);
}
