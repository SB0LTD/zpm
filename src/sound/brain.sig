//! The times of the diffusion as the speech model's own code works them out:
//! with every single result rounded to bf16 (8 bits of a number). The model
//! was run and judged that way, and the rounding is not small: at 10 steps a
//! time is off by up to half a percent, which its sine sees a thousand times
//! larger. So it is done here the same way, one operation at a time.
//!
//! After VoxCPM (Apache-2.0), modules/locdit/unified_cfm.py (forward,
//! solve_euler) and local_dit_v2.py (SinusoidalPosEmb).
const std = @import("std");
const kernels = @import("kernels.sig");

pub const max_steps = 50;
pub const wide = 1024;

/// Rounded to bf16.
pub fn r(x: f32) f32 {
    return kernels.fromBrain(kernels.toBrain(x));
}

pub const Steps = struct {
    n: usize,
    /// Of the first ones the model says nothing: they change nothing.
    silent: usize,
    /// The time the model is asked for, and how far the step goes.
    time: [max_steps]f32 = undefined,
    far: [max_steps]f32 = undefined,

    pub fn of(n: usize) Steps {
        std.debug.assert(n >= 1 and n <= max_steps);
        var span: [max_steps + 1]f32 = undefined;
        for (span[0 .. n + 1], 0..) |*x, i| {
            const t = line(i, n);
            // t + (cos(pi / 2 t) - 1 + t)
            const c = r(@cos(r(std.math.pi / 2.0 * t)));
            x.* = r(t + r(r(c - 1) + t));
        }
        var s: Steps = .{ .n = n, .silent = @max(1, (n + 1) * 4 / 100) };
        var t = span[0];
        var dt = r(span[0] - span[1]);
        for (0..n) |i| {
            s.time[i] = t;
            s.far[i] = dt;
            t = r(t - dt);
            if (i + 2 <= n) dt = r(t - span[i + 2]);
        }
        return s;
    }
    /// torch.linspace(1, 0, n + 1): from both ends to the middle.
    fn line(i: usize, n: usize) f32 {
        const step = -1 / @as(f32, @floatFromInt(n));
        return r(if (i < (n + 1) / 2) 1 + step * @as(f32, @floatFromInt(i)) else 0 - step * @as(f32, @floatFromInt(n - i)));
    }
};

/// A time as sines and cosines.
pub fn waves(t: f32, out: *[wide]f32) void {
    const half = wide / 2;
    const fall: f32 = -(@log(10000.0) / @as(f32, half - 1));
    const scaled = r(1000 * t);
    for (0..half) |i| {
        const x = r(scaled * r(@exp(r(r(@floatFromInt(i)) * fall))));
        out[i] = r(@sin(x));
        out[half + i] = r(@cos(x));
    }
}

test "brain: ten steps end where they should" {
    const t = std.testing;
    const s = Steps.of(10);
    try t.expectEqual(@as(usize, 1), s.silent);
    try t.expectEqual(@as(f32, 1), s.time[0]);
    // By hand: 0.9 is 0.8984375 in bf16; pi / 2 of it 1.4140625 (1.4113);
    // the cosine 0.15600586 -> 0.15625; less 1 is -0.84375; and 0.8984375 is
    // 0.0546875; and 0.8984375 is 0.953125. The first step goes the rest.
    try t.expectEqual(@as(f32, 1 - 0.953125), s.far[0]);
    try t.expectEqual(@as(f32, 0.953125), s.time[1]);
    var sum: f32 = 0;
    for (s.far[0..10]) |x| {
        try t.expect(x > 0);
        sum += x;
    }
    try t.expectApproxEqAbs(@as(f32, 1), sum, 0.01);
    var w: [wide]f32 = undefined;
    waves(0, &w);
    try t.expect(w[0] == 0 and w[511] == 0 and w[512] == 1 and w[1023] == 1);
}
