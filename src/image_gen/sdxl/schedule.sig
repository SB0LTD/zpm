//! How noise goes down for Stable Diffusion XL. It was trained with a
//! thousand times, at each of which the picture has noise of a known strength
//! sigma added to it (scheduler/scheduler_config.json: "scaled_linear" from
//! 0.00085 to 0.012). Samplers work on the way from noise to picture as they
//! do for the other models here, where noise of a level l is mixed with 1 - l
//! of the picture: l is sigma / (1 + sigma).
const std = @import("std");
const common = @import("../schedule.sig");
pub const Plan = common.Plan;
pub const max_steps = common.max_steps;

const times = 1000;
var table: [times]f64 = @splat(0);

fn sigmas() *const [times]f64 {
    if (table[0] != 0) return &table;
    const low = @sqrt(0.00085);
    const high = @sqrt(0.012);
    var kept: f64 = 1;
    var i: usize = times;
    var one: [times]f64 = undefined;
    for (&one, 0..) |*s, n| {
        const root = low + (high - low) * @as(f64, @floatFromInt(n)) / (times - 1);
        kept *= 1 - root * root;
        s.* = @sqrt((1 - kept) / kept);
    }
    // The first, which says that all are there, comes last.
    while (i != 0) {
        i -= 1;
        table[i] = one[i];
    }
    return &table;
}

pub fn sigmaOf(level: f32) f64 {
    return @as(f64, level) / (1 - @as(f64, level));
}
fn levelOf(sigma: f64) f32 {
    return @floatCast(sigma / (1 + sigma));
}
/// The level at a part of the way from the picture, 0, to noise alone, 1.
pub fn levelAt(part: f32) f32 {
    return levelOf(sigmaAt((times - 1) * @as(f64, part)));
}
/// Between two times the noise goes on straight.
fn sigmaAt(time: f64) f64 {
    const s = sigmas();
    const t = std.math.clamp(time, 0, times - 1);
    const low: usize = @intFromFloat(@min(t, times - 2));
    const part = t - @as(f64, @floatFromInt(low));
    return s[low] * (1 - part) + s[low + 1] * part;
}
/// The time the model is told for a level; between two trained ones by the
/// logarithm of sigma, as diffusers' `_sigma_to_t`.
pub fn timeOf(level: f32) f64 {
    const s = sigmas();
    const x = @log(@max(1e-10, sigmaOf(level)));
    var low: usize = 0;
    while (low < times - 2 and @log(s[low + 1]) <= x) low += 1;
    const a = @log(s[low]);
    const b = @log(s[low + 1]);
    return @as(f64, @floatFromInt(low)) + std.math.clamp((x - a) / (b - a), 0, 1);
}

/// Noise before each step, and 0 after the last. `strength` under 1: only so
/// many of the last steps, for a picture to start from. `first`: from this
/// level on instead.
pub fn levels(plan: Plan, strength: f32, first: ?f32, out: *[max_steps + 1]f32) []f32 {
    const n: usize = plan.steps;
    var all: [max_steps]f32 = undefined;
    const s = sigmas();
    const most = s[times - 1];
    const least = s[0];
    for (all[0..n], 0..) |*level, i| {
        const part = if (n == 1) 0 else @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1));
        level.* = levelOf(switch (plan.spread) {
            // The model's own way: whole numbers of times apart, and one on.
            .even => if (n == 1) most else sigmaAt(@floatFromInt((n - 1 - i) * (times / n) + 1)),
            .ends => sigmaAt((times - 1) * std.math.pow(f64, @sin((1 - @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n))) * std.math.pi / 2), 2)),
            // Karras et al., "Elucidating the Design Space of Diffusion-Based
            // Generative Models", equation 5 with rho = 7.
            .karras => blk: {
                const a = std.math.pow(f64, most, 1.0 / 7.0);
                const b = std.math.pow(f64, least, 1.0 / 7.0);
                break :blk std.math.pow(f64, a + part * (b - a), 7);
            },
            .exponential => @exp(@log(most) + part * (@log(least) - @log(most))),
        });
    }
    var from: usize = 0;
    var count: usize = 0;
    if (first) |start| {
        if (start < all[0]) {
            out[0] = start;
            count = 1;
            // One that is hardly lower than the first is left out.
            while (from < n) : (from += 1) {
                const next = if (from + 1 < n) all[from + 1] else 0;
                if (all[from] <= start - (all[from] - next) / 2) break;
            }
        }
    } else if (strength < 1) {
        const kept: usize = @intFromFloat(@as(f32, @floatFromInt(n)) * @max(0, strength) + 1e-4);
        from = n - std.math.clamp(kept, 1, n);
    }
    @memcpy(out[count..][0 .. n - from], all[from..n]);
    count += n - from;
    out[count] = 0;
    return out[0 .. count + 1];
}

test "the model's noise" {
    const t = std.testing;
    // As every program for this model has them.
    try t.expectApproxEqAbs(14.6146, sigmas()[times - 1], 1e-3);
    try t.expectApproxEqAbs(0.0292, sigmas()[0], 1e-4);
    for ([_]f64{ 1, 250.5, 981 }) |time| try t.expectApproxEqAbs(time, timeOf(levelOf(sigmaAt(time))), 0.05);
}
test "levels go down to nothing" {
    const t = std.testing;
    var room: [max_steps + 1]f32 = undefined;
    for (std.enums.values(Plan.Spread)) |spread| for ([_]u32{ 1, 2, 7, 30, max_steps }) |steps| for ([_]?f32{ null, 0.99, 0.6, 0.02 }) |first| for ([_]f32{ 0, 0.3, 1 }) |strength| {
        const l = levels(.{ .steps = steps, .spread = spread }, strength, first, &room);
        try t.expect(l.len >= 2 and l.len <= steps + 1 and l[l.len - 1] == 0 and l[0] < 1);
        for (l[1..], l[0 .. l.len - 1]) |low, high| try t.expect(low < high);
    };
    try t.expectEqual(10, levels(.{ .steps = 30 }, 0.3, null, &room).len);
}
