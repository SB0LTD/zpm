//! How the noise goes down over the steps, for the full model (UniPC, as
//! diffusers' UniPCMultistepScheduler with flow sigmas) and for the few
//! large steps a model like FastWan is trained for.
const std = @import("std");

pub const max_steps = 100;

/// Noise left before each step, from 1 down, and 0 after the last.
pub const Levels = struct {
    at: [max_steps + 1]f32 = undefined,
    /// The same as the time the model is told.
    times: [max_steps]f32 = undefined,
    steps: usize = 0,

    /// As the model was made for with many steps.
    pub fn even(steps: usize, shift: f64) Levels {
        var l: Levels = .{ .steps = steps };
        for (l.at[0..steps], l.times[0..steps], 0..) |*x, *t, i| {
            const s = 1 - (1 - 1.0 / 1000.0) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
            const y = shift * s / (1 + (shift - 1) * s);
            // One in full has no logarithm.
            const z = if (@abs(y - 1) < 1e-6) y - 1e-6 else y;
            x.* = @floatCast(z);
            // The reference cuts it to a whole number.
            t.* = @floatCast(@trunc(z * 1000));
        }
        l.at[steps] = 0;
        return l;
    }
    /// As Wan's own code does it (fm_solvers_unipc.py), when the shift is told
    /// to the scheduler as it is made: the first level is shifted twice, and
    /// the steps go down to nothing.
    pub fn twice(steps: usize, shift: f64) Levels {
        var l: Levels = .{ .steps = steps };
        const first = shift * 0.999 / (1 + (shift - 1) * 0.999);
        for (l.at[0..steps], l.times[0..steps], 0..) |*x, *t, i| {
            const s = first * (1 - @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps)));
            const y = shift * s / (1 + (shift - 1) * s);
            x.* = @floatCast(@min(y, 1 - 1e-6));
            t.* = @floatCast(@trunc(y * 1000));
        }
        l.at[steps] = 0;
        return l;
    }
    /// The three steps FastWan was trained with, and others between them.
    pub fn few(steps: usize) Levels {
        const known = [_]f64{ 1, 0.757, 0.522, 0 };
        var l: Levels = .{ .steps = steps };
        for (l.at[0..steps], l.times[0..steps], 0..) |*x, *t, i| {
            const p = @as(f64, @floatFromInt(i)) * 3 / @as(f64, @floatFromInt(steps));
            const k: usize = @intFromFloat(p);
            const z = known[k] + (known[k + 1] - known[k]) * (p - @floor(p));
            x.* = @floatCast(z);
            t.* = @floatCast(@round(z * 1000));
        }
        l.at[steps] = 0;
        return l;
    }
};

fn sum(out: []f32, a: f64, x: []const f32, b: f64, y: []const f32) void {
    const p: f32 = @floatCast(a);
    const q: f32 = @floatCast(b);
    for (out, x, y) |*o, u, v| o.* = p * u + q * v;
}

/// Predictor and corrector of second order. Each step looks once at the
/// model, and what it says also corrects the step before.
pub const UniPc = struct {
    levels: Levels,
    /// The clip before the last step.
    last: []f32,
    /// What the last steps took for the finished clip, the newest first.
    seen: [2][]f32,
    order: usize = 0,

    /// ln(clip / noise)
    fn lambda(l: *const UniPc, i: usize) f64 {
        const s: f64 = l.levels.at[i];
        return @log(1 - s) - @log(s);
    }
    const Way = struct { h: f64, keep: f64, take: f64, r: f64 };
    /// From level `i - 1`, or `i` for the predictor, to the next.
    fn way(l: *const UniPc, from: usize, order: usize) Way {
        const to: f64 = l.levels.at[from + 1];
        const s: f64 = l.levels.at[from];
        const h = if (to == 0) std.math.inf(f64) else l.lambda(from + 1) - l.lambda(from);
        // -(1 - e^-h) (1 - to) is what the reference calls alpha B(h).
        return .{ .h = h, .keep = to / s, .take = -std.math.expm1(-h) * (1 - to), .r = if (order == 2) (l.lambda(from - 1) - l.lambda(from)) / h else 1 };
    }

    /// `x` is the clip before step `n`, `flow` the way from the clip to the
    /// noise the model saw there; `x` becomes the clip after it, and `flow`
    /// what the step takes for the finished clip.
    pub fn step(self: *UniPc, n: usize, x: []f32, flow: []f32) void {
        const s: f64 = self.levels.at[n];
        sum(flow, 1, x, -s, flow);
        const now = flow;
        if (n > 0) {
            // What the last step would have done, had it known this.
            const w = self.way(n - 1, self.order);
            const m0 = self.seen[0];
            const hh = -w.h;
            const phi1 = std.math.expm1(hh) / hh - 1;
            const b1 = phi1 / std.math.expm1(hh);
            var before: f64 = 0;
            var newest: f64 = 0.5;
            if (self.order == 2) {
                const phi2 = phi1 / hh - 0.5;
                const b2 = phi2 * 2 / std.math.expm1(hh);
                // [1 1; r 1] rho = b
                before = (b1 - b2) / (1 - w.r);
                newest = b1 - before;
            }
            for (x, self.last, m0, self.seen[1], now) |*o, l, m, older, m1| {
                var v = w.keep * l + w.take * m + w.take * newest * (m1 - m);
                if (self.order == 2) v += w.take * before * (older - m) / w.r;
                o.* = @floatCast(v);
            }
        }
        std.mem.swap([]f32, &self.seen[0], &self.seen[1]);
        @memcpy(self.seen[0], now);
        self.order = @min(@min(2, self.levels.steps - n), if (n == 0) @as(usize, 1) else 2);
        @memcpy(self.last, x);
        const w = self.way(n, self.order);
        for (x, self.seen[0], self.seen[1]) |*o, m, older| {
            var v = w.keep * o.* + w.take * m;
            if (self.order == 2) v += w.take * 0.5 * (older - m) / w.r;
            o.* = @floatCast(v);
        }
    }
};

/// One large step: what the model takes for the finished clip, with new
/// noise for the next level. `flow` becomes that finished clip.
pub fn leap(levels: *const Levels, n: usize, x: []f32, flow: []f32, noise: []const f32) void {
    sum(flow, 1, x, -@as(f64, levels.at[n]), flow);
    const next: f64 = levels.at[n + 1];
    sum(x, 1 - next, flow, next, noise);
}

test "levels" {
    // UniPCMultistepScheduler(use_flow_sigmas, flow_shift=5).set_timesteps(4)
    const l: Levels = .even(4, 5);
    for ([_]f32{ 0.999999, 0.93758, 0.833611, 0.625936, 0 }, l.at[0..5]) |want, got| try std.testing.expectApproxEqAbs(want, got, 2e-4);
    try std.testing.expectEqual(999, l.times[0]);
    // FlowUniPCMultistepScheduler(shift=15).set_timesteps(4)
    const w: Levels = .twice(4, 15);
    for ([_]f32{ 0.999996, 0.978255, 0.937492, 0.833321, 0 }, w.at[0..5]) |want, got| try std.testing.expectApproxEqAbs(want, got, 2e-5);
    try std.testing.expectEqual(978, w.times[1]);
    const f: Levels = .few(3);
    try std.testing.expectEqual([4]f32{ 1, 0.757, 0.522, 0 }, f.at[0..4].*);
    try std.testing.expectEqual(757, f.times[1]);
    try std.testing.expectEqual(1000, f.times[0]);
    for (1..9) |n| {
        const g: Levels = .few(n);
        try std.testing.expect(g.at[0] == 1 and g.at[n] == 0);
        for (g.at[1 .. n + 1], g.at[0..n]) |low, high| try std.testing.expect(low < high);
    }
}
