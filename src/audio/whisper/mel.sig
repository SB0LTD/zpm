//! Whisper's view of sound: log energies in 80 or 128 bands, a hundred times
//! a second, from 16 kHz samples. The bands come with the model file.
const std = @import("std");

pub const WINDOW = 400;
pub const HOP = 160;
pub const BINS = WINDOW / 2 + 1;

const C = struct { re: f32 = 0, im: f32 = 0 };

const hann = table: {
    @setEvalBranchQuota(10_000);
    var t: [WINDOW]f32 = undefined;
    for (&t, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / WINDOW));
    break :table t;
};
const roots = table: {
    @setEvalBranchQuota(10_000);
    var t: [WINDOW]C = undefined;
    for (&t, 0..) |*w, i| {
        const a = -2 * std.math.pi * @as(f64, @floatFromInt(i)) / WINDOW;
        w.* = .{ .re = @floatCast(@cos(a)), .im = @floatCast(@sin(a)) };
    }
    break :table t;
};

/// Radices 5, 5, 2, 2, 2, 2.
fn transform(comptime n: usize, out: *[n]C, in: [*]const f32, stride: usize) void {
    if (n == 1) {
        out[0] = .{ .re = in[0] };
        return;
    }
    const radix = if (n % 5 == 0) 5 else 2;
    const part = n / radix;
    for (0..radix) |j| transform(part, out[j * part ..][0..part], in + j * stride, stride * radix);
    for (0..part) |k| {
        var v: [radix]C = undefined;
        for (&v, 0..) |*x, j| x.* = out[j * part + k];
        for (0..radix) |p| {
            var sum: C = .{};
            for (v, 0..) |x, j| {
                const w = roots[(j * (k + p * part) * (WINDOW / n)) % WINDOW];
                sum.re += x.re * w.re - x.im * w.im;
                sum.im += x.re * w.im + x.im * w.re;
            }
            out[k + p * part] = sum;
        }
    }
}

/// log10 energies of the window around the middle of `samples`, not below
/// -10. `filters` holds BINS weights a band.
pub fn frame(samples: *const [WINDOW]f32, filters: []const f32, out: []f32) void {
    var bent: [WINDOW]f32 = undefined;
    for (&bent, samples, hann) |*b, x, w| b.* = x * w;
    var spectrum: [WINDOW]C = undefined;
    transform(WINDOW, &spectrum, &bent, 1);
    var power: [BINS]f32 = undefined;
    for (&power, spectrum[0..BINS]) |*p, x| p.* = x.re * x.re + x.im * x.im;
    for (out, 0..) |*o, m| {
        var sum: f64 = 0;
        for (power, filters[m * BINS ..][0..BINS]) |p, w| sum += p * w;
        o.* = @floatCast(@log10(@max(sum, 1e-10)));
    }
}

/// Whisper's scale: at most 8 below the loudest, then around zero.
pub fn normalize(all: []f32) void {
    var most: f32 = -10;
    for (all) |x| most = @max(most, x);
    for (all) |*x| x.* = (@max(x.*, most - 8) + 4) / 4;
}

test "a tone's energy is where it belongs, and the transform is one" {
    var samples: [WINDOW]f32 = undefined;
    for (&samples, 0..) |*x, i| x.* = @floatCast(@sin(2 * std.math.pi * @as(f64, @floatFromInt(i)) * 25 / WINDOW + 0.3));
    var out: [WINDOW]C = undefined;
    transform(WINDOW, &out, &samples, 1);
    for (out[0..BINS], 0..) |x, k| {
        const want: f32 = if (k == 25) 200 else 0;
        try std.testing.expectApproxEqAbs(want, @sqrt(x.re * x.re + x.im * x.im), 2e-3);
    }
}
