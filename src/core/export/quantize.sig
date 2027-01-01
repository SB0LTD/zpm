//! Weight encoders and decoders for the GGUF tensor types: rows of f32 in,
//! packed blocks out, and back. No allocation, no threads, no files: the
//! caller splits a matrix into rows and gives each worker its own rows.
//!
//! The encoders follow the arithmetic of ggml's CPU encoders step by step
//! (ggml/src/ggml-quants.c), so a file has the same bytes either way. That
//! code is used under its licence:
//!
//! MIT License
//!
//! Copyright (c) 2023-2026 The ggml authors
//!
//! Permission is hereby granted, free of charge, to any person obtaining a copy
//! of this software and associated documentation files (the "Software"), to deal
//! in the Software without restriction, including without limitation the rights
//! to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//! copies of the Software, and to permit persons to whom the Software is
//! furnished to do so, subject to the following conditions:
//!
//! The above copyright notice and this permission notice shall be included in all
//! copies or substantial portions of the Software.
//!
//! THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//! IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//! FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//! AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//! LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//! OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//! SOFTWARE.
const std = @import("std");
const grids = @import("iq_grids.sig");

pub const Type = enum(u32) {
    f32 = 0,
    f16 = 1,
    q4_0 = 2,
    q4_1 = 3,
    q5_0 = 6,
    q5_1 = 7,
    q8_0 = 8,
    q2_k = 10,
    q3_k = 11,
    q4_k = 12,
    q5_k = 13,
    q6_k = 14,
    iq2_xxs = 16,
    iq2_xs = 17,
    iq3_xxs = 18,
    iq4_nl = 20,
    iq3_s = 21,
    iq2_s = 22,
    iq4_xs = 23,
    i8 = 24,
    i16 = 25,
    i32 = 26,
    i64 = 27,
    f64 = 28,
    bf16 = 30,
    /// Numbers of 4-bit floating point (e2m1) with an e4m3 scale for every 16,
    /// and one for the matrix that stands beside it in the file. Of every 256
    /// first the numbers, the lower bits first, then the scales. No number of
    /// GGUF's own: only files for our servers have it.
    nvfp4 = 1004,

    pub fn fromRaw(raw: u32) ?Type {
        return std.enums.fromInt(Type, raw);
    }
    pub fn label(t: Type) []const u8 {
        return switch (t) {
            .f32 => "F32",
            .f16 => "F16",
            .bf16 => "BF16",
            .q4_0 => "Q4_0",
            .q4_1 => "Q4_1",
            .q5_0 => "Q5_0",
            .q5_1 => "Q5_1",
            .q8_0 => "Q8_0",
            .q2_k => "Q2_K",
            .q3_k => "Q3_K",
            .q4_k => "Q4_K",
            .q5_k => "Q5_K",
            .q6_k => "Q6_K",
            .iq2_xxs => "IQ2_XXS",
            .iq2_xs => "IQ2_XS",
            .iq2_s => "IQ2_S",
            .iq3_xxs => "IQ3_XXS",
            .iq3_s => "IQ3_S",
            .iq4_nl => "IQ4_NL",
            .iq4_xs => "IQ4_XS",
            .nvfp4 => "NVFP4",
            .i8 => "I8",
            .i16 => "I16",
            .i32 => "I32",
            .i64 => "I64",
            .f64 => "F64",
        };
    }
    /// Weights in one block; a row must hold whole blocks.
    pub fn blockLen(t: Type) usize {
        return switch (t) {
            .f32, .f16, .bf16, .i8, .i16, .i32, .i64, .f64 => 1,
            .q4_0, .q4_1, .q5_0, .q5_1, .q8_0, .iq4_nl => 32,
            else => 256,
        };
    }
    pub fn blockBytes(t: Type) usize {
        return switch (t) {
            .i8 => 1,
            .f16, .bf16, .i16 => 2,
            .f32, .i32 => 4,
            .i64, .f64 => 8,
            .q4_0, .iq4_nl => 18,
            .q4_1 => 20,
            .q5_0 => 22,
            .q5_1 => 24,
            .q8_0 => 34,
            .q2_k => 84,
            .q3_k, .iq3_s => 110,
            .q4_k, .nvfp4 => 144,
            .q5_k => 176,
            .q6_k => 210,
            .iq2_xxs => 66,
            .iq2_xs => 74,
            .iq2_s => 82,
            .iq3_xxs => 98,
            .iq4_xs => 136,
        };
    }
    pub fn quantized(t: Type) bool {
        return t.blockLen() > 1;
    }
    pub fn rowBytes(t: Type, n: u64) Error!u64 {
        if (n % t.blockLen() != 0) return error.RowNotWholeBlocks;
        return n / t.blockLen() * t.blockBytes();
    }
    /// The 2 bit types keep only what an importance matrix says matters.
    pub fn needsImportance(t: Type) bool {
        return switch (t) {
            .iq2_xxs, .iq2_xs, .iq2_s, .iq3_xxs => true,
            else => false,
        };
    }
    pub fn needsTables(t: Type) bool {
        return switch (t) {
            .iq2_xxs, .iq2_xs, .iq2_s, .iq3_xxs, .iq3_s => true,
            else => false,
        };
    }
};

pub const Error = error{
    RowNotWholeBlocks,
    BufferTooSmall,
    /// A weight is NaN or infinite, or too large for the block's half float scale.
    NonFiniteWeight,
    ImportanceNeeded,
    TablesNeeded,
    NotAnEncoder,
};

const K = 256;
const tiny: f32 = 1e-15;

// ---- small number helpers ------------------------------------------------

pub inline fn toHalf(v: f32) u16 {
    if (v != v) return 0x7e00 | @as(u16, @truncate((@as(u32, @bitCast(v)) >> 31) << 15));
    return @bitCast(@as(f16, @floatCast(v)));
}
pub inline fn fromHalf(v: u16) f32 {
    return @floatCast(@as(f16, @bitCast(v)));
}
pub inline fn toBrain(v: f32) u16 {
    const bits: u32 = @bitCast(v);
    if (bits & 0x7fffffff > 0x7f800000) return @truncate((bits >> 16) | 64);
    return @truncate((bits +% (0x7fff + ((bits >> 16) & 1))) >> 16);
}
pub inline fn fromBrain(v: u16) f32 {
    return @bitCast(@as(u32, v) << 16);
}
inline fn putU16(out: []u8, v: u16) void {
    std.mem.writeInt(u16, out[0..2], v, .little);
}
inline fn getHalf(in: []const u8) f32 {
    return fromHalf(std.mem.readInt(u16, in[0..2], .little));
}
/// Round to nearest, ties to even, by adding 1.5 * 2^23.
inline fn nearest(v: f32) i32 {
    const moved: u32 = @bitCast(v + 12582912.0);
    return @as(i32, @intCast(moved & 0x007fffff)) - 0x00400000;
}
inline fn clampI(v: i32, lo: i32, hi: i32) i32 {
    return @max(lo, @min(hi, v));
}
inline fn f(v: anytype) f32 {
    return @floatFromInt(v);
}
/// Truncates like a C cast; numbers no byte holds become 0.
inline fn cut(v: f32) i32 {
    if (!(@abs(v) < 128)) return 0;
    return @intFromFloat(v);
}

// ---- scale searches --------------------------------------------------------

/// Best scale for symmetric levels -max..max-1, weighted squared error.
/// Without `weights` each value weighs its own square.
fn fitSymmetric(comptime n: usize, max: i32, x: *const [n]f32, levels: *[n]u8, weights: ?*const [n]f32) f32 {
    var peak: f32 = 0;
    var size: f32 = 0;
    for (x) |v| if (@abs(v) > size) {
        size = @abs(v);
        peak = v;
    };
    if (size < tiny) {
        @memset(levels, 0);
        return 0;
    }
    const maxf = f(max);
    var inverse = -maxf / peak;
    var sum_lx: f32 = 0;
    var sum_l2: f32 = 0;
    for (x, 0..) |v, i| {
        const l = clampI(nearest(inverse * v), -max, max - 1);
        levels[i] = @intCast(l + max);
        const w = if (weights) |q| q[i] else v * v;
        sum_lx += w * v * f(l);
        sum_l2 += w * f(l) * f(l);
    }
    var scale = if (sum_l2 != 0) sum_lx / sum_l2 else 0;
    var best = scale * sum_lx;
    var step: i32 = -9;
    while (step <= 9) : (step += 1) {
        if (step == 0) continue;
        inverse = -(maxf + 0.1 * f(step)) / peak;
        sum_lx = 0;
        sum_l2 = 0;
        for (x, 0..) |v, i| {
            const l = clampI(nearest(inverse * v), -max, max - 1);
            const w = if (weights) |q| q[i] else v * v;
            sum_lx += w * v * f(l);
            sum_l2 += w * f(l) * f(l);
        }
        if (sum_l2 > 0 and sum_lx * sum_lx > best * sum_l2) {
            for (x, 0..) |v, i| levels[i] = @intCast(clampI(nearest(inverse * v), -max, max - 1) + max);
            scale = sum_lx / sum_l2;
            best = scale * sum_lx;
        }
    }
    return scale;
}

/// Scale for eight signed levels, improved one level at a time.
fn fitThreeBit(x: *const [16]f32, out: *[16]u8) f32 {
    var peak: f32 = 0;
    var size: f32 = 0;
    for (x) |v| if (@abs(v) > size) {
        size = @abs(v);
        peak = v;
    };
    if (size < tiny) {
        @memset(out, 0);
        return 0;
    }
    const inverse = -4.0 / peak;
    var levels: [16]i32 = undefined;
    var sum_lx: f32 = 0;
    var sum_l2: f32 = 0;
    for (x, 0..) |v, i| {
        const l = clampI(nearest(inverse * v), -4, 3);
        levels[i] = l;
        const w = v * v;
        sum_lx += w * v * f(l);
        sum_l2 += w * f(l) * f(l);
    }
    for (0..5) |_| {
        var changed = false;
        for (x, 0..) |v, i| {
            const w = v * v;
            var lx = sum_lx - w * v * f(levels[i]);
            if (!(lx > 0)) continue;
            var l2 = sum_l2 - w * f(levels[i]) * f(levels[i]);
            const l = clampI(nearest(v * l2 / lx), -4, 3);
            if (l == levels[i]) continue;
            lx += w * v * f(l);
            l2 += w * f(l) * f(l);
            if (l2 > 0 and lx * lx * sum_l2 > sum_lx * sum_lx * l2) {
                levels[i] = l;
                sum_lx = lx;
                sum_l2 = l2;
                changed = true;
            }
        }
        if (!changed) break;
    }
    for (out, levels) |*o, l| o.* = @intCast(l + 4);
    return if (sum_l2 > 0) sum_lx / sum_l2 else 0;
}

const Fit = struct { scale: f32, floor: f32 };

/// Best scale and floor for levels 0..max. `floor` is returned negated (>= 0).
/// `careful` keeps values below the running floor at level 0 (the importance
/// matrix path); `absolute` weighs plain instead of squared differences.
fn fitRange(comptime n: usize, max: i32, x: *const [n]f32, weights: *const [n]f32, levels: ?*[n]u8, first: f32, delta: f32, steps: u32, absolute: bool, careful: bool) Fit {
    const maxf = f(max);
    var low = x[0];
    var high = x[0];
    var sum_w = weights[0];
    var sum_x = sum_w * x[0];
    for (x[1..], weights[1..]) |v, w| {
        if (v < low) low = v;
        if (v > high) high = v;
        sum_w += w;
        sum_x += w * v;
    }
    if (low > 0) low = 0;
    if (high == low or (careful and high <= low)) {
        if (levels) |out| @memset(out, 0);
        return .{ .scale = 0, .floor = -low };
    }
    var inverse = maxf / (high - low);
    var scale = 1 / inverse;
    var best: f32 = 0;
    for (x, weights, 0..) |v, w, i| {
        const l = clampI(nearest(inverse * (v - low)), 0, max);
        if (levels) |out| out[i] = @intCast(l);
        var diff = scale * f(l) + low - v;
        diff = if (absolute) @abs(diff) else diff * diff;
        best += w * diff;
    }
    var trial: [n]f32 = undefined;
    var step: u32 = 0;
    while (step <= steps) : (step += 1) {
        inverse = (first + delta * f(step) + maxf) / (high - low);
        var sum_l: f32 = 0;
        var sum_l2: f32 = 0;
        var sum_xl: f32 = 0;
        for (x, weights, &trial) |v, w, *t| {
            const at = inverse * (v - low);
            const l = f(if (careful)
                (if (at > 0) nearest(@min(at, maxf)) else 0)
            else
                clampI(nearest(at), 0, max));
            t.* = l;
            sum_l += w * l;
            sum_l2 += w * l * l;
            sum_xl += w * l * v;
        }
        const det = sum_w * sum_l2 - sum_l * sum_l;
        if (!(det > 0)) continue;
        var this_scale = (sum_w * sum_xl - sum_x * sum_l) / det;
        var this_low = (sum_l2 * sum_x - sum_l * sum_xl) / det;
        if (this_low > 0) {
            this_low = 0;
            this_scale = sum_xl / sum_l2;
        }
        var err: f32 = 0;
        for (x, weights, trial) |v, w, l| {
            var diff = this_scale * l + this_low - v;
            diff = if (absolute) @abs(diff) else diff * diff;
            err += w * diff;
        }
        if (err < best) {
            if (levels) |out| for (out, trial) |*o, l| {
                o.* = @intFromFloat(l);
            };
            best = err;
            scale = this_scale;
            low = this_low;
        }
    }
    return .{ .scale = scale, .floor = -low };
}

/// Scale for non-negative numbers onto levels 0..max.
/// ggml keeps these levels in bytes, so the one negative number a group with
/// paired signs may hold wraps around to 255 and spoils the start of the
/// IQ2_XXS search. Here levels keep their sign: other bytes, smaller error.
fn fitPositive(comptime n: usize, max: i32, x: *const [n]f32, levels: *[n]u8, weights: *const [n]f32) f32 {
    var high: f32 = 0;
    for (x) |v| high = @max(high, v);
    if (high < tiny) {
        @memset(levels, 0);
        return 0;
    }
    const maxf = f(max);
    var inverse = maxf / high;
    const scale = 1 / inverse;
    var best: f32 = 0;
    for (x, weights) |v, w| {
        const diff = v - scale * f(nearest(inverse * v) & 0xff);
        best += w * diff * diff;
    }
    var step: i32 = -4;
    while (step <= 4) : (step += 1) {
        if (step == 0) continue;
        const try_inverse = (0.1 * f(step) + maxf) / high;
        const try_scale = 1 / try_inverse;
        var err: f32 = 0;
        for (x, weights) |v, w| {
            const diff = v - try_scale * f(@min(max, nearest(try_inverse * v)));
            err += w * diff * diff;
        }
        if (err < best) {
            best = err;
            inverse = try_inverse;
        }
    }
    var sum_lx: f32 = 0;
    var sum_l2: f32 = 0;
    var got: [n]i32 = undefined;
    for (x, weights, &got) |v, w, *g| {
        const l = @min(max, nearest(inverse * v));
        g.* = l;
        sum_lx += w * v * f(l);
        sum_l2 += w * f(l) * f(l);
    }
    for (0..5) |_| {
        var changed = false;
        for (x, weights, &got) |v, w, *g| {
            var lx = sum_lx - w * v * f(g.*);
            var l2 = sum_l2 - w * f(g.*) * f(g.*);
            if (!(lx > 0 and l2 > 0)) continue;
            const l = @min(max, nearest(v * l2 / lx));
            if (l == g.*) continue;
            lx += w * v * f(l);
            l2 += w * f(l) * f(l);
            if (lx * lx * sum_l2 > sum_lx * sum_lx * l2) {
                g.* = l;
                sum_lx = lx;
                sum_l2 = l2;
                changed = true;
            }
        }
        if (!changed) break;
    }
    for (got, levels) |g, *l| l.* = @truncate(@as(u32, @bitCast(g)));
    return if (sum_l2 > 0) sum_lx / sum_l2 else 0;
}

fn energy(x: []const f32) f32 {
    var sum: f32 = 0;
    for (x) |v| sum += v * v;
    return sum;
}
inline fn weigh(out: []f32, importance: []const f32, spread: f32, x: []const f32) void {
    for (out, importance, x) |*w, q, v| w.* = q * @sqrt(spread + v * v);
}
fn total(x: []const f32) f32 {
    var sum: f32 = 0;
    for (x) |v| sum += v;
    return sum;
}

// ---- blocks of 32 ------------------------------------------------------------

fn packFour(out: *[16]u8, levels: *const [32]u8) void {
    for (out, 0..) |*b, j| b.* = levels[j] | (levels[j + 16] << 4);
}
fn packFive(high: *[4]u8, out: *[16]u8, levels: *const [32]u8) void {
    var top: u32 = 0;
    for (out, 0..) |*b, j| {
        const a = levels[j];
        const c = levels[j + 16];
        b.* = (a & 15) | ((c & 15) << 4);
        top |= @as(u32, (a >> 4) & 1) << @intCast(j);
        top |= @as(u32, (c >> 4) & 1) << @intCast(j + 16);
    }
    std.mem.writeInt(u32, high, top, .little);
}

/// Q4_0 (half = 8) and Q5_0 (half = 16).
fn encodeSymmetric32(comptime half: i32, x: *const [32]f32, out: []u8, importance: ?*const [32]f32, spread: f32) void {
    var levels: [32]u8 = undefined;
    var d: f32 = undefined;
    if (importance) |q| {
        var w: [32]f32 = undefined;
        weigh(&w, q, spread, x);
        d = fitSymmetric(32, half, x, &levels, &w);
    } else {
        var peak: f32 = 0;
        var size: f32 = 0;
        for (x) |v| if (size < @abs(v)) {
            size = @abs(v);
            peak = v;
        };
        d = peak / @as(f32, @floatFromInt(-half));
        const inverse = if (d != 0) 1.0 / d else 0;
        const middle = @as(f32, @floatFromInt(half)) + 0.5;
        for (x, &levels) |v, *l| l.* = @intCast(clampI(cut(v * inverse + middle), 0, 2 * half - 1));
    }
    putU16(out, toHalf(d));
    if (half == 8) packFour(out[2..18], &levels) else packFive(out[2..6], out[6..22], &levels);
}

/// Q4_1 (max = 15) and Q5_1 (max = 31).
fn encodeRange32(comptime max: i32, x: *const [32]f32, out: []u8, importance: ?*const [32]f32, spread: f32) void {
    var levels: [32]u8 = undefined;
    var d: f32 = undefined;
    var low: f32 = undefined;
    if (importance) |q| {
        var w: [32]f32 = undefined;
        weigh(&w, q, spread, x);
        const fit = fitRange(32, max, x, &w, &levels, -0.9, 0.05, 36, false, true);
        d = fit.scale;
        low = -fit.floor;
    } else {
        low = x[0];
        var high = x[0];
        for (x) |v| {
            if (v < low) low = v;
            if (v > high) high = v;
        }
        d = (high - low) / f(max);
        const inverse = if (d != 0) 1.0 / d else 0;
        for (x, &levels) |v, *l| l.* = @intCast(clampI(cut((v - low) * inverse + 0.5), 0, max));
    }
    putU16(out, toHalf(d));
    putU16(out[2..], toHalf(low));
    if (max == 15) packFour(out[4..20], &levels) else packFive(out[4..8], out[8..24], &levels);
}

fn encodeEight(x: *const [32]f32, out: []u8) void {
    var size: f32 = 0;
    for (x) |v| size = @max(size, @abs(v));
    const d = size / 127.0;
    const inverse = if (d != 0) 1.0 / d else 0;
    putU16(out, toHalf(d));
    for (x, out[2..34]) |v, *b| b.* = @bitCast(@as(i8, @intCast(clampI(cut(@round(v * inverse)), -128, 127))));
}

// ---- blocks of 256 -----------------------------------------------------------

fn packTwo(out: *[64]u8, levels: *const [K]u8) void {
    var j: usize = 0;
    while (j < K) : (j += 128) for (0..32) |l| {
        out[j / 4 + l] = levels[j + l] | (levels[j + l + 32] << 2) | (levels[j + l + 64] << 4) | (levels[j + l + 96] << 6);
    };
}

/// Levels again from the scale and floor that the block really stores.
inline fn relevel(comptime n: usize, x: *const [n]f32, levels: *[n]u8, d: f32, floor: f32, lo: i32, hi: i32) void {
    if (d == 0) return;
    for (x, levels) |v, *l| l.* = @intCast(clampI(nearest((v + floor) / d), lo, hi) - lo);
}

fn encodeQ2K(x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    var levels: [K]u8 = undefined;
    var scales: [16]f32 = undefined;
    var floors: [16]f32 = undefined;
    const packed_scales = out[0..16];
    if (importance) |q| {
        const spread = energy(x) / K;
        var sums: [16]f32 = undefined;
        for (0..16) |j| {
            var w: [16]f32 = undefined;
            weigh(&w, q[16 * j ..][0..16], spread, x[16 * j ..][0..16]);
            sums[j] = total(&w);
            const fit = fitRange(16, 3, x[16 * j ..][0..16], &w, levels[16 * j ..][0..16], -0.9, 0.05, 36, false, true);
            scales[j] = fit.scale;
            floors[j] = fit.floor;
        }
        var ls: [16]u8 = undefined;
        var lm: [16]u8 = undefined;
        putU16(out[80..], toHalf(fitPositive(16, 15, &scales, &ls, &sums)));
        putU16(out[82..], toHalf(fitPositive(16, 15, &floors, &lm, &sums)));
        for (packed_scales, ls, lm) |*b, s, m| b.* = s | (m << 4);
    } else {
        var max_scale: f32 = 0;
        var max_floor: f32 = 0;
        for (0..16) |j| {
            var w: [16]f32 = undefined;
            for (&w, x[16 * j ..][0..16]) |*o, v| o.* = @abs(v);
            const fit = fitRange(16, 3, x[16 * j ..][0..16], &w, levels[16 * j ..][0..16], -0.5, 0.1, 15, true, false);
            scales[j] = fit.scale;
            floors[j] = fit.floor;
            max_scale = @max(max_scale, fit.scale);
            max_floor = @max(max_floor, fit.floor);
        }
        @memset(packed_scales, 0);
        if (max_scale > 0) {
            const inverse = 15.0 / max_scale;
            for (packed_scales, scales) |*b, s| b.* = @intCast(clampI(nearest(inverse * s), 0, 15));
        }
        if (max_floor > 0) {
            const inverse = 15.0 / max_floor;
            for (packed_scales, floors) |*b, s| b.* |= @as(u8, @intCast(clampI(nearest(inverse * s), 0, 15))) << 4;
        }
        putU16(out[80..], toHalf(if (max_scale > 0) max_scale / 15.0 else 0));
        putU16(out[82..], toHalf(if (max_floor > 0) max_floor / 15.0 else 0));
    }
    const d = getHalf(out[80..]);
    const m = getHalf(out[82..]);
    for (0..16) |j| relevel(16, x[16 * j ..][0..16], levels[16 * j ..][0..16], d * f(packed_scales[j] & 15), m * f(packed_scales[j] >> 4), 0, 3);
    packTwo(out[16..80], &levels);
}

fn scaleQ3K(scales: *const [12]u8, j: usize) i32 {
    const low: i32 = if (j < 8) scales[j] & 15 else scales[j - 8] >> 4;
    const high: i32 = (scales[8 + j % 4] >> @intCast(2 * (j / 4))) & 3;
    return (low | (high << 4)) - 32;
}

fn encodeQ3K(x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    var levels: [K]u8 = undefined;
    var scales: [16]f32 = undefined;
    const packed_scales = out[96..108];
    @memset(packed_scales, 0);
    var codes: [16]u8 = @splat(0);
    var empty = false;
    if (importance) |q| {
        const spread = 2 * energy(x) / K;
        var sums: [16]f32 = undefined;
        for (0..16) |j| {
            var w: [16]f32 = undefined;
            weigh(&w, q[16 * j ..][0..16], spread, x[16 * j ..][0..16]);
            sums[j] = total(&w);
            scales[j] = fitSymmetric(16, 4, x[16 * j ..][0..16], levels[16 * j ..][0..16], &w);
        }
        putU16(out[108..], toHalf(fitSymmetric(16, 32, &scales, &codes, &sums)));
    } else {
        var peak: f32 = 0;
        var size: f32 = 0;
        for (0..16) |j| {
            scales[j] = fitThreeBit(x[16 * j ..][0..16], levels[16 * j ..][0..16]);
            if (@abs(scales[j]) > size) {
                size = @abs(scales[j]);
                peak = scales[j];
            }
        }
        if (peak != 0) {
            const inverse = -32.0 / peak;
            for (&codes, scales) |*c, s| c.* = @intCast(clampI(nearest(inverse * s), -32, 31) + 32);
            putU16(out[108..], toHalf(1 / inverse));
        } else {
            empty = true;
            putU16(out[108..], 0);
        }
    }
    if (!empty) for (codes, 0..) |c, j| {
        if (j < 8) packed_scales[j] = c & 15 else packed_scales[j - 8] |= (c & 15) << 4;
        packed_scales[j % 4 + 8] |= (c >> 4) << @intCast(2 * (j / 4));
    };
    const d = getHalf(out[108..]);
    for (0..16) |j| relevel(16, x[16 * j ..][0..16], levels[16 * j ..][0..16], d * f(scaleQ3K(packed_scales, j)), 0, -4, 3);
    const high = out[0..32];
    @memset(high, 0);
    for (&levels, 0..) |*l, j| if (l.* > 3) {
        high[j % 32] |= @as(u8, 1) << @intCast(j / 32);
        l.* -= 4;
    };
    packTwo(out[32..96], &levels);
}

const ScaleFloor = struct { scale: u8, floor: u8 };
fn unpackScale(s: *const [12]u8, j: usize) ScaleFloor {
    if (j < 4) return .{ .scale = s[j] & 63, .floor = s[j + 4] & 63 };
    return .{ .scale = (s[j + 4] & 15) | ((s[j - 4] >> 6) << 4), .floor = (s[j + 4] >> 4) | ((s[j] >> 6) << 4) };
}

/// Q4_K (max = 15) and Q5_K (max = 31).
fn encodeRange256(comptime max: i32, x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    var levels: [K]u8 = undefined;
    var scales: [8]f32 = undefined;
    var floors: [8]f32 = undefined;
    var ls: [8]u8 = undefined;
    var lm: [8]u8 = undefined;
    if (importance) |q| {
        const spread = 2 * energy(x) / K;
        var sums: [8]f32 = undefined;
        for (0..8) |j| {
            var w: [32]f32 = undefined;
            weigh(&w, q[32 * j ..][0..32], spread, x[32 * j ..][0..32]);
            sums[j] = total(&w);
            const fit = fitRange(32, max, x[32 * j ..][0..32], &w, levels[32 * j ..][0..32], -0.9, 0.05, 36, false, true);
            scales[j] = fit.scale;
            floors[j] = fit.floor;
        }
        putU16(out, toHalf(fitPositive(8, 63, &scales, &ls, &sums)));
        putU16(out[2..], toHalf(fitPositive(8, 63, &floors, &lm, &sums)));
    } else {
        var max_scale: f32 = 0;
        var max_floor: f32 = 0;
        for (0..8) |j| {
            const part = x[32 * j ..][0..32];
            const average = @sqrt(energy(part) / 32);
            var w: [32]f32 = undefined;
            for (&w, part) |*o, v| o.* = average + @abs(v);
            const fit = if (max == 15)
                fitRange(32, max, part, &w, levels[32 * j ..][0..32], -1.0, 0.1, 20, false, false)
            else
                fitRange(32, max, part, &w, levels[32 * j ..][0..32], -0.5, 0.1, 15, false, false);
            scales[j] = fit.scale;
            floors[j] = fit.floor;
            max_scale = @max(max_scale, fit.scale);
            max_floor = @max(max_floor, fit.floor);
        }
        const up_scale = if (max_scale > 0) 63.0 / max_scale else 0;
        const up_floor = if (max_floor > 0) 63.0 / max_floor else 0;
        for (0..8) |j| {
            ls[j] = @min(63, @as(u8, @truncate(@as(u32, @bitCast(nearest(up_scale * scales[j]))))));
            lm[j] = @min(63, @as(u8, @truncate(@as(u32, @bitCast(nearest(up_floor * floors[j]))))));
        }
        putU16(out, toHalf(max_scale / 63.0));
        putU16(out[2..], toHalf(max_floor / 63.0));
    }
    const packed_scales = out[4..16];
    for (0..4) |j| {
        packed_scales[j] = ls[j];
        packed_scales[j + 4] = lm[j];
    }
    for (4..8) |j| {
        packed_scales[j + 4] = (ls[j] & 15) | ((lm[j] & 15) << 4);
        packed_scales[j - 4] |= (ls[j] >> 4) << 6;
        packed_scales[j] |= (lm[j] >> 4) << 6;
    }
    const d = getHalf(out);
    const m = getHalf(out[2..]);
    for (0..8) |j| {
        const s = unpackScale(packed_scales, j);
        relevel(32, x[32 * j ..][0..32], levels[32 * j ..][0..32], d * f(s.scale), m * f(s.floor), 0, max);
    }
    if (max == 15) {
        const low = out[16..144];
        for (0..4) |g| for (0..32) |l| {
            low[32 * g + l] = levels[64 * g + l] | (levels[64 * g + l + 32] << 4);
        };
    } else {
        const high = out[16..48];
        const low = out[48..176];
        @memset(high, 0);
        for (0..4) |g| for (0..32) |l| {
            const a = levels[64 * g + l];
            const b = levels[64 * g + l + 32];
            low[32 * g + l] = (a & 15) | ((b & 15) << 4);
            high[l] |= ((a >> 4) | ((b >> 4) << 1)) << @intCast(2 * g);
        };
    }
}

fn encodeQ6K(x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    var levels: [K]u8 = undefined;
    var scales: [16]f32 = undefined;
    var peak: f32 = 0;
    var size: f32 = 0;
    for (0..16) |j| {
        scales[j] = fitSymmetric(16, 32, x[16 * j ..][0..16], levels[16 * j ..][0..16], if (importance) |q| q[16 * j ..][0..16] else null);
        if (@abs(scales[j]) > size) {
            size = @abs(scales[j]);
            peak = scales[j];
        }
    }
    if (size < tiny) {
        @memset(out[0..210], 0);
        return;
    }
    const inverse = -128.0 / peak;
    putU16(out[208..], toHalf(1 / inverse));
    const d = getHalf(out[208..]);
    for (0..16) |j| {
        const code: i8 = @truncate(@min(127, nearest(inverse * scales[j])));
        out[192 + j] = @bitCast(code);
        relevel(16, x[16 * j ..][0..16], levels[16 * j ..][0..16], d * f(code), 0, -32, 31);
    }
    for (0..2) |g| for (0..32) |l| {
        const a = levels[128 * g + l];
        const b = levels[128 * g + l + 32];
        const c = levels[128 * g + l + 64];
        const e = levels[128 * g + l + 96];
        out[64 * g + l] = (a & 15) | ((c & 15) << 4);
        out[64 * g + l + 32] = (b & 15) | ((e & 15) << 4);
        out[128 + 32 * g + l] = (a >> 4) | ((b >> 4) << 2) | ((c >> 4) << 4) | ((e >> 4) << 6);
    };
}

// ---- IQ4: sixteen uneven levels ----------------------------------------------

const uneven = [16]i8{ -127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113 };
const uneven_f = blk: {
    var out: [16]f32 = undefined;
    for (&out, uneven) |*o, v| o.* = v;
    break :blk out;
};
const uneven_mid = blk: {
    var out: [15]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = 0.5 * (uneven_f[i] + uneven_f[i + 1]);
    break :blk out;
};
inline fn nearestUneven(v: f32) u8 {
    var l: u8 = 15;
    for (uneven_mid) |m| l -= @intFromBool(v < m);
    return l;
}

/// Best scale for one group of 32 onto the uneven levels.
fn fitUneven(x: *const [32]f32, importance: ?*const [32]f32, spread: f32) f32 {
    var w: [32]f32 = undefined;
    if (importance) |q| weigh(&w, q, spread, x) else for (&w, x) |*o, v| {
        o.* = v * v;
    }
    var peak: f32 = 0;
    var size: f32 = 0;
    for (x) |v| if (@abs(v) > size) {
        size = @abs(v);
        peak = v;
    };
    if (size < tiny) return 0;
    var d = -peak / uneven_f[0];
    var best: f32 = 0;
    for (0..16) |t| {
        const inverse = if (t == 0) 1 / d else (f(t) - 1 - 7 + uneven_f[0]) / peak;
        var sum_qx: f32 = 0;
        var sum_q2: f32 = 0;
        for (x, w) |v, wi| {
            const q = uneven_f[nearestUneven(inverse * v)];
            sum_qx += wi * q * v;
            sum_q2 += wi * q * q;
        }
        if (t == 0) {
            d = if (sum_q2 > 0) sum_qx / sum_q2 else 0;
            best = d * sum_qx;
        } else if (sum_q2 > 0 and sum_qx * sum_qx > best * sum_q2) {
            d = sum_qx / sum_q2;
            best = d * sum_qx;
        }
    }
    return d;
}

fn encodeIq4Nl(x: *const [32]f32, out: []u8, importance: ?*const [32]f32) void {
    var spread = energy(x);
    spread *= 2.0 / 32.0;
    const scale = fitUneven(x, importance, spread);
    putU16(out, toHalf(scale));
    const inverse = if (scale != 0) 1 / scale else 0;
    var levels: [32]u8 = undefined;
    for (x, &levels) |v, *l| l.* = nearestUneven(inverse * v);
    packFour(out[2..18], &levels);
}

fn encodeIq4Xs(x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    var spread = energy(x);
    spread *= 2.0 / 256.0;
    var scales: [8]f32 = undefined;
    var peak: f32 = 0;
    var size: f32 = 0;
    for (0..8) |j| {
        scales[j] = fitUneven(x[32 * j ..][0..32], if (importance) |q| q[32 * j ..][0..32] else null, spread);
        if (@abs(scales[j]) > size) {
            size = @abs(scales[j]);
            peak = scales[j];
        }
    }
    @memset(out[2..8], 0);
    const d = -peak / 32;
    putU16(out, toHalf(d));
    const inverse = if (d != 0) 1 / d else 0;
    var high: u16 = 0;
    for (0..8) |j| {
        const code = clampI(nearest(inverse * scales[j]), -32, 31);
        const part = d * f(code);
        const part_inverse = if (part != 0) 1 / part else 0;
        var levels: [32]u8 = undefined;
        for (x[32 * j ..][0..32], &levels) |v, *l| l.* = nearestUneven(part_inverse * v);
        packFour(out[8 + 16 * j ..][0..16], &levels);
        const stored: u16 = @intCast(code + 32);
        out[4 + j / 2] |= @as(u8, @intCast(stored & 15)) << @intCast(4 * (j % 2));
        high |= (stored >> 4) << @intCast(2 * j);
    }
    putU16(out[2..], high);
}

// ---- IQ2 and IQ3: points of a lattice ------------------------------------------

/// The points a format can store and, for every other combination of levels,
/// the closest points to try (`shells` distances of them).
fn Lattice(comptime dims: usize, comptime bits: u4, comptime codes: []const u16, comptime levels: u16, comptime shells: usize, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const mask = (1 << bits) - 1;
        points: [codes.len][dims]u8,
        /// Index of the point, or -(start in `near`) - 1.
        map: [1 << (dims * bits)]i32,
        near: [capacity]u16,
        used: usize,

        fn build(self: *Self) error{TableFull}!void {
            @memset(&self.map, std.math.minInt(i32));
            for (codes, 0..) |c, i| {
                for (&self.points[i], 0..) |*p, k| p.* = @intCast((c >> @intCast(k * bits)) & mask);
                self.map[c] = @intCast(i);
            }
            self.used = 0;
            next: for (0..self.map.len) |code| {
                if (self.map[code] >= 0) continue;
                var at: [dims]i32 = undefined;
                for (&at, 0..) |*p, k| {
                    p.* = @intCast((code >> @intCast(k * bits)) & mask);
                    if (p.* >= levels) continue :next;
                }
                var distance: [codes.len]u16 = undefined;
                for (&distance, self.points) |*d, p| {
                    var sum: i32 = 0;
                    for (p, at) |a, b| sum += (@as(i32, a) - b) * (@as(i32, a) - b);
                    d.* = @intCast(sum);
                }
                const start = self.used;
                if (start >= capacity) return error.TableFull;
                self.used += 1;
                var after: i32 = -1;
                for (0..shells) |_| {
                    var shell: i32 = std.math.maxInt(i32);
                    for (distance) |d| if (d > after and d < shell) {
                        shell = d;
                    };
                    if (shell == std.math.maxInt(i32)) break;
                    for (distance, 0..) |d, i| if (d == shell) {
                        if (self.used >= capacity) return error.TableFull;
                        self.near[self.used] = @intCast(i);
                        self.used += 1;
                    };
                    after = shell;
                }
                self.near[start] = @intCast(self.used - start - 1);
                self.map[code] = -@as(i32, @intCast(start)) - 1;
            }
        }
        inline fn codeOf(l: *const [dims]u8) usize {
            var code: usize = 0;
            for (l, 0..) |v, k| code |= @as(usize, v) << @intCast(k * bits);
            return code;
        }
        /// Point for these levels; moves `l` to the best nearby point if they are none.
        fn snap(self: *const Self, l: *[dims]u8, x: *const [dims]f32, w: *const [dims]f32, scale: f32) bool {
            const at = self.map[codeOf(l)];
            if (at >= 0) return true;
            const start: usize = @intCast(-(at + 1));
            var best: f32 = std.math.floatMax(f32);
            var pick: usize = self.near[start + 1];
            for (self.near[start + 1 ..][0..self.near[start]]) |i| {
                var sum: f32 = 0;
                for (self.points[i], x, w) |p, v, wi| {
                    const diff = scale * f(2 * @as(i32, p) + 1) - v;
                    sum += wi * diff * diff;
                }
                if (sum < best) {
                    best = sum;
                    pick = i;
                }
            }
            l.* = self.points[pick];
            return false;
        }
        fn index(self: *const Self, l: *const [dims]u8) u32 {
            return @intCast(@max(0, self.map[codeOf(l)]));
        }
    };
}

/// Lookup tables of the 2 and 3 bit lattice types, about 2 MB. Build once,
/// then share between threads.
pub const Tables = struct {
    ready: bool = false,
    two_xxs: Lattice(8, 2, &grids.two_bit_256, 3, 2, 119462) = undefined,
    two_xs: Lattice(8, 2, &grids.two_bit_512, 3, 2, 187770) = undefined,
    two_s: Lattice(8, 2, &grids.two_bit_1024, 3, 1, 50253) = undefined,
    three_xxs: Lattice(4, 3, &grids.three_bit_256, 8, 2, 22825) = undefined,
    three_s: Lattice(4, 3, &grids.three_bit_512, 8, 3, 28317) = undefined,

    pub fn build(self: *Tables) void {
        if (self.ready) return;
        // The capacities are the exact sizes for these fixed point sets.
        inline for (.{ "two_xxs", "two_xs", "two_s", "three_xxs", "three_s" }) |name| @field(self, name).build() catch unreachable;
        self.ready = true;
    }
};

inline fn levelOf(v: f32, inverse: f32, max: i32) u8 {
    return @intCast(clampI(nearest(0.5 * (inverse * v - 1)), 0, max));
}

const Group = struct { scale: f32, negative: bool };

/// Best scale for one group on a lattice. `x` holds magnitudes (one per eight
/// may be negative when signs come in pairs).
fn fitLattice(
    comptime n: usize,
    comptime dims: usize,
    lattice: anytype,
    x: *const [n]f32,
    weights: *const [n]f32,
    levels: *[n]u8,
    max: i32,
    tries: i32,
    step: f32,
    start: f32,
    reach: f32,
    /// Which parts get a second look with the final scale.
    comptime again: enum { off_grid, off_grid_all, always },
) Group {
    const parts = n / dims;
    const maxf = f(2 * max + 1);
    var roots: [n]f32 = undefined;
    for (&roots, weights) |*r, w| r.* = @sqrt(w);
    var on_grid: [parts]bool = @splat(true);
    var trial: [n]u8 = undefined;
    var trial_on: [parts]bool = undefined;
    var scale = start;
    var best: f32 = 0;
    var is: i32 = -tries;
    if (again == .off_grid_all) @memset(&on_grid, false);
    while (is <= tries) : (is += 1) {
        const inverse = (maxf + f(is) * step) / reach;
        const this_scale = 1 / inverse;
        for (0..parts) |p| {
            const l = trial[p * dims ..][0..dims];
            for (l, x[p * dims ..][0..dims]) |*o, v| o.* = levelOf(v, inverse, max);
            trial_on[p] = lattice.snap(l, x[p * dims ..][0..dims], roots[p * dims ..][0..dims], this_scale);
        }
        var sum_qx: f32 = 0;
        var sum_q2: f32 = 0;
        for (trial, x, weights) |l, v, w| {
            const q = f(2 * @as(i32, l) + 1);
            sum_qx += w * v * q;
            sum_q2 += w * q * q;
        }
        if (sum_q2 > 0 and sum_qx * sum_qx > best * sum_q2) {
            scale = sum_qx / sum_q2;
            best = scale * sum_qx;
            levels.* = trial;
            on_grid = trial_on;
        }
    }
    var off = again == .always;
    for (on_grid) |g| off = off or !g;
    if (off and scale > 0) {
        const inverse = 1 / scale;
        for (0..parts) |p| {
            if (again == .off_grid and on_grid[p]) continue;
            const l = levels[p * dims ..][0..dims];
            for (l, x[p * dims ..][0..dims]) |*o, v| o.* = levelOf(v, inverse, max);
            _ = lattice.snap(l, x[p * dims ..][0..dims], roots[p * dims ..][0..dims], scale);
        }
        var sum_qx: f32 = 0;
        var sum_q2: f32 = 0;
        for (levels, x, weights) |l, v, w| {
            const q = f(2 * @as(i32, l) + 1);
            sum_qx += w * v * q;
            sum_q2 += w * q * q;
        }
        if (sum_q2 > 0) scale = sum_qx / sum_q2;
    }
    return if (scale < 0) .{ .scale = -scale, .negative = true } else .{ .scale = scale, .negative = false };
}

/// Magnitudes and sign bits of eight weights. With `paired`, an odd number of
/// signs is made even by keeping the least important weight's sign in `x`.
fn splitSigns(x: *const [8]f32, w: *const [8]f32, out: *[8]f32, comptime paired: bool) u8 {
    var signs: u8 = 0;
    for (x, out, 0..) |v, *o, i| {
        if (v >= 0) o.* = v else {
            o.* = -v;
            signs |= @as(u8, 1) << @intCast(i);
        }
    }
    if (!paired) return signs;
    if (@popCount(signs) % 2 == 1) {
        var least: usize = 0;
        var low = w[0] * x[0] * x[0];
        for (1..8) |i| {
            const v = w[i] * x[i] * x[i];
            if (v < low) {
                low = v;
                least = i;
            }
        }
        out[least] = -out[least];
        signs ^= @as(u8, 1) << @intCast(least);
    }
    return signs & 127;
}
/// The eighth sign makes the count even.
inline fn fullSigns(seven: u8) u8 {
    return seven | (@as(u8, @popCount(seven) & 1) << 7);
}
inline fn highest(x: []const f32) f32 {
    var m = x[0];
    for (x[1..]) |v| m = @max(m, v);
    return m;
}
inline fn scaleCode(scale: f32, inverse: f32) u8 {
    return @intCast(clampI(nearest(0.5 * (inverse * scale - 1)), 0, 15));
}

fn encodeIq2Xxs(t: *const Tables, x: *const [K]f32, out: []u8, importance: *const [K]f32) void {
    const spread = energy(x) / K;
    var scales: [8]f32 = @splat(0);
    var words: [16]u32 = @splat(0);
    var top: f32 = 0;
    for (0..8) |b| {
        const part = x[32 * b ..][0..32];
        var w: [32]f32 = undefined;
        weigh(&w, importance[32 * b ..][0..32], spread, part);
        var xv: [32]f32 = undefined;
        var signs: [4]u8 = undefined;
        for (0..4) |k| signs[k] = splitSigns(part[8 * k ..][0..8], w[8 * k ..][0..8], xv[8 * k ..][0..8], true);
        if (highest(&xv) < tiny) continue;
        var levels: [32]u8 = undefined;
        const first = fitPositive(32, 4, &xv, &levels, &w);
        const reach = first * 3;
        if (reach <= 0) continue;
        @memset(&levels, 0);
        const g = fitLattice(32, 8, &t.two_xxs, &xv, &w, &levels, 2, 6, 0.1, first, reach, .always);
        for (0..4) |k| {
            if (g.negative) signs[k] = ~signs[k] & 127;
            words[2 * b] |= t.two_xxs.index(levels[8 * k ..][0..8]) << @intCast(8 * k);
            words[2 * b + 1] |= @as(u32, signs[k]) << @intCast(7 * k);
        }
        scales[b] = g.scale;
        top = @max(top, g.scale);
    }
    @memset(out[0..66], 0);
    if (top == 0) return;
    const d = top / 31;
    putU16(out, toHalf(d));
    const inverse = 1 / d;
    for (scales, 0..) |s, b| words[2 * b + 1] |= @as(u32, scaleCode(s, inverse)) << 28;
    for (words, 0..) |v, i| std.mem.writeInt(u32, out[2 + 4 * i ..][0..4], v, .little);
}

/// IQ2_XS (signs in pairs, 512 points) and IQ2_S (all signs, 1024 points).
fn encodeIq2Fine(comptime small: bool, t: *const Tables, x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    const lattice = if (small) &t.two_xs else &t.two_s;
    const size: usize = if (small) 74 else 82;
    const spread = (if (small) 1.0 else 2.0) * energy(x) / K;
    @memset(out[0..size], 0);
    var scales: [16]f32 = @splat(0);
    var top: f32 = 0;
    for (0..16) |b| {
        const part = x[16 * b ..][0..16];
        var w: [16]f32 = undefined;
        if (importance) |q| weigh(&w, q[16 * b ..][0..16], spread, part) else for (&w, part) |*o, v| {
            o.* = 0.25 * spread + v * v;
        }
        var xv: [16]f32 = undefined;
        var signs: [2]u8 = undefined;
        for (0..2) |k| signs[k] = splitSigns(part[8 * k ..][0..8], w[8 * k ..][0..8], xv[8 * k ..][0..8], small);
        const reach = highest(&xv);
        var levels: [16]u8 = @splat(0);
        if (reach < if (small) tiny else 1e-8) {
            // An empty group still carries its first point; its scale is 0.
            continue;
        }
        const g = fitLattice(16, 8, lattice, &xv, &w, &levels, 2, 9, 0.1, reach / 5, reach, .off_grid);
        for (0..2) |k| {
            const point = lattice.index(levels[8 * k ..][0..8]);
            const at = 2 * b + k;
            if (small) {
                if (g.negative) signs[k] = ~signs[k] & 127;
                putU16(out[2 + 2 * at ..], @intCast(point | (@as(u32, signs[k]) << 9)));
            } else {
                if (g.negative) signs[k] = ~signs[k];
                out[2 + at] = @truncate(point);
                out[66 + at / 4] |= @as(u8, @intCast(point >> 8)) << @intCast(2 * (at % 4));
                out[34 + at] = signs[k];
            }
        }
        scales[b] = g.scale;
        top = @max(top, g.scale);
    }
    if (top == 0) {
        if (small) @memset(out[2..66], 0);
        return;
    }
    const d = top / 31;
    putU16(out, toHalf(if (small) d else d * 0.9875));
    const inverse = 1 / d;
    const codes = out[if (small) 66 else 74..][0..8];
    for (scales, 0..) |s, b| codes[b / 2] |= scaleCode(s, inverse) << @intCast(4 * (b % 2));
}

fn encodeIq3Xxs(t: *const Tables, x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    const spread = 2 * energy(x) / K;
    @memset(out[0..98], 0);
    var scales: [8]f32 = @splat(0);
    var words: [8]u32 = @splat(0);
    var top: f32 = 0;
    for (0..8) |b| {
        const part = x[32 * b ..][0..32];
        var w: [32]f32 = undefined;
        if (importance) |q| weigh(&w, q[32 * b ..][0..32], spread, part) else for (&w, part) |*o, v| {
            o.* = v * v;
        }
        var xv: [32]f32 = undefined;
        var signs: [4]u8 = undefined;
        for (0..4) |k| signs[k] = splitSigns(part[8 * k ..][0..8], w[8 * k ..][0..8], xv[8 * k ..][0..8], true);
        const reach = highest(&xv);
        if (reach < 1e-8) continue;
        var levels: [32]u8 = @splat(0);
        const g = fitLattice(32, 4, &t.three_xxs, &xv, &w, &levels, 7, 15, 0.2, reach / 15, reach, .off_grid);
        for (0..8) |k| out[2 + 8 * b + k] = @intCast(t.three_xxs.index(levels[4 * k ..][0..4]));
        for (0..4) |k| {
            if (g.negative) signs[k] = ~signs[k] & 127;
            words[b] |= @as(u32, signs[k]) << @intCast(7 * k);
        }
        scales[b] = g.scale;
        top = @max(top, g.scale);
    }
    if (top == 0) {
        @memset(out[0..98], 0);
        return;
    }
    const d = top / 31;
    putU16(out, toHalf(d * 1.0125));
    const inverse = 1 / d;
    for (scales, 0..) |s, b| std.mem.writeInt(u32, out[66 + 4 * b ..][0..4], words[b] | (@as(u32, scaleCode(s, inverse)) << 28), .little);
}

fn encodeIq3S(t: *const Tables, x: *const [K]f32, out: []u8, importance: ?*const [K]f32) void {
    const spread = 2 * energy(x) / K;
    @memset(out[0..110], 0);
    var scales: [8]f32 = @splat(0);
    var top: f32 = 0;
    for (0..8) |b| {
        const part = x[32 * b ..][0..32];
        var w: [32]f32 = undefined;
        if (importance) |q| weigh(&w, q[32 * b ..][0..32], spread, part) else for (&w, part) |*o, v| {
            o.* = v * v;
        }
        var xv: [32]f32 = undefined;
        var signs: [4]u8 = undefined;
        for (0..4) |k| signs[k] = splitSigns(part[8 * k ..][0..8], w[8 * k ..][0..8], xv[8 * k ..][0..8], false);
        const reach = highest(&xv);
        if (reach == 0) continue;
        var levels: [32]u8 = @splat(0);
        const g = fitLattice(32, 4, &t.three_s, &xv, &w, &levels, 7, 9, 0.2, reach / 15, reach, .off_grid_all);
        for (0..8) |k| {
            const point = t.three_s.index(levels[4 * k ..][0..4]);
            out[2 + 8 * b + k] = @truncate(point);
            out[66 + b] |= @as(u8, @intCast(point >> 8)) << @intCast(k);
        }
        for (0..4) |k| out[74 + 4 * b + k] = if (g.negative) ~signs[k] else signs[k];
        scales[b] = g.scale;
        top = @max(top, g.scale);
    }
    if (top == 0) return;
    const d = top / 31;
    putU16(out, toHalf(d * 1.033));
    const inverse = 1 / d;
    for (scales, 0..) |s, b| out[106 + b / 2] |= scaleCode(s, inverse) << @intCast(4 * (b % 2));
}

// ---- rows ------------------------------------------------------------------

/// Encodes one row. `importance` has one non-negative number per column.
/// Bytes past the row's size in `out` stay as they are.
pub fn encodeRow(t: Type, x: []const f32, out: []u8, importance: ?[]const f32, tables: ?*const Tables) Error!void {
    const bytes: usize = @intCast(try t.rowBytes(x.len));
    if (out.len < bytes) return error.BufferTooSmall;
    if (importance) |q| if (q.len != x.len) return error.BufferTooSmall;
    if (t.needsTables() and (tables == null or !tables.?.ready)) return error.TablesNeeded;
    // No block scale reaches past 1e9; larger numbers would also overflow the searches.
    const limit: f32 = if (t.quantized()) 1e9 else std.math.floatMax(f32);
    for (x) |v| if (!(@abs(v) <= limit)) return error.NonFiniteWeight;
    switch (t) {
        .f32 => for (x, 0..) |v, i| std.mem.writeInt(u32, out[4 * i ..][0..4], @bitCast(v), .little),
        .f16 => for (x, 0..) |v, i| {
            const h = toHalf(v);
            if (h & 0x7c00 == 0x7c00) return error.NonFiniteWeight;
            putU16(out[2 * i ..], h);
        },
        .bf16 => for (x, 0..) |v, i| {
            const h = toBrain(v);
            if (h & 0x7f80 == 0x7f80) return error.NonFiniteWeight;
            putU16(out[2 * i ..], h);
        },
        .q4_0, .q4_1, .q5_0, .q5_1, .q8_0, .iq4_nl => {
            // These weigh by the whole row's spread.
            const spread = if (importance != null) energy(x) / f(x.len) else 0;
            var i: usize = 0;
            while (i * 32 < x.len) : (i += 1) {
                const part = x[32 * i ..][0..32];
                const q = if (importance) |v| v[32 * i ..][0..32] else null;
                const block = out[i * t.blockBytes() ..][0..t.blockBytes()];
                switch (t) {
                    .q4_0 => encodeSymmetric32(8, part, block, q, spread),
                    .q5_0 => encodeSymmetric32(16, part, block, q, spread),
                    .q4_1 => encodeRange32(15, part, block, q, spread),
                    .q5_1 => encodeRange32(31, part, block, q, spread),
                    .q8_0 => encodeEight(part, block),
                    else => encodeIq4Nl(part, block, q),
                }
                try checkBlock(t, block);
            }
        },
        .q2_k, .q3_k, .q4_k, .q5_k, .q6_k, .iq2_xxs, .iq2_xs, .iq2_s, .iq3_xxs, .iq3_s, .iq4_xs => {
            var i: usize = 0;
            while (i * K < x.len) : (i += 1) {
                const part = x[K * i ..][0..K];
                const q = if (importance) |v| v[K * i ..][0..K] else null;
                const block = out[i * t.blockBytes() ..][0..t.blockBytes()];
                switch (t) {
                    .q2_k => encodeQ2K(part, block, q),
                    .q3_k => encodeQ3K(part, block, q),
                    .q4_k => encodeRange256(15, part, block, q),
                    .q5_k => encodeRange256(31, part, block, q),
                    .q6_k => encodeQ6K(part, block, q),
                    .iq4_xs => encodeIq4Xs(part, block, q),
                    .iq2_xxs => encodeIq2Xxs(tables.?, part, block, q orelse return error.ImportanceNeeded),
                    .iq2_xs => encodeIq2Fine(true, tables.?, part, block, q orelse return error.ImportanceNeeded),
                    .iq2_s => encodeIq2Fine(false, tables.?, part, block, q),
                    .iq3_xxs => encodeIq3Xxs(tables.?, part, block, q),
                    else => encodeIq3S(tables.?, part, block, q),
                }
                try checkBlock(t, block);
            }
        },
        else => return error.NotAnEncoder,
    }
}

/// A stored block is sound when its half float scales are finite.
pub fn checkBlock(t: Type, block: []const u8) Error!void {
    const at: []const usize = switch (t) {
        .q4_0, .q5_0, .q8_0, .iq4_nl, .iq4_xs, .iq2_xxs, .iq2_xs, .iq2_s, .iq3_xxs, .iq3_s => &.{0},
        .q4_1, .q5_1, .q4_k, .q5_k => &.{ 0, 2 },
        .q2_k => &.{ 80, 82 },
        .q3_k => &.{108},
        .q6_k => &.{208},
        else => &.{},
    };
    for (at) |i| if (block[i + 1] & 0x7c == 0x7c) return error.NonFiniteWeight;
}

/// Checks every block or value of a tensor's bytes, as a reader of the file would.
pub fn checkBytes(t: Type, bytes: []const u8) Error!void {
    if (bytes.len % t.blockBytes() != 0) return error.RowNotWholeBlocks;
    switch (t) {
        .f32 => {
            var i: usize = 0;
            while (i < bytes.len) : (i += 4) if (std.mem.readInt(u32, bytes[i..][0..4], .little) & 0x7f800000 == 0x7f800000) return error.NonFiniteWeight;
        },
        .f16, .bf16 => {
            const mask: u16 = if (t == .f16) 0x7c00 else 0x7f80;
            var i: usize = 0;
            while (i < bytes.len) : (i += 2) if (std.mem.readInt(u16, bytes[i..][0..2], .little) & mask == mask) return error.NonFiniteWeight;
        },
        else => {
            var i: usize = 0;
            while (i < bytes.len) : (i += t.blockBytes()) try checkBlock(t, bytes[i..][0..t.blockBytes()]);
        },
    }
}

const two_levels = [3]f32{ 8, 25, 43 };
const three_levels = [8]f32{ 4, 12, 20, 28, 36, 44, 52, 62 };
inline fn latticeLevel(code: u16, comptime bits: u4, i: usize) usize {
    return (code >> @intCast(i * bits)) & ((1 << bits) - 1);
}
inline fn signed(v: f32, signs: u8, i: usize) f32 {
    return if ((signs >> @intCast(i)) & 1 != 0) -v else v;
}

/// Decodes one row of `out.len` weights.
pub fn decodeRow(t: Type, in: []const u8, out: []f32) Error!void {
    const bytes: usize = @intCast(try t.rowBytes(out.len));
    if (in.len < bytes) return error.BufferTooSmall;
    const step = t.blockBytes();
    switch (t) {
        .f32 => for (out, 0..) |*o, i| {
            o.* = @bitCast(std.mem.readInt(u32, in[4 * i ..][0..4], .little));
        },
        .f64 => for (out, 0..) |*o, i| {
            o.* = @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, in[8 * i ..][0..8], .little))));
        },
        .f16 => for (out, 0..) |*o, i| {
            o.* = getHalf(in[2 * i ..]);
        },
        .bf16 => for (out, 0..) |*o, i| {
            o.* = fromBrain(std.mem.readInt(u16, in[2 * i ..][0..2], .little));
        },
        .i8 => for (out, 0..) |*o, i| {
            o.* = f(@as(i8, @bitCast(in[i])));
        },
        .nvfp4 => for (out, 0..) |*o, i| {
            const b = in[i / 256 * step ..][0..step];
            const number = (b[(i % 256) / 2] >> @intCast((i % 2) * 4)) & 15;
            const scale = b[128 + (i % 256) / 16] & 127;
            const size = ([8]f32{ 0, 0.5, 1, 1.5, 2, 3, 4, 6 })[number & 7];
            const part = f(@as(i32, scale & 7));
            const by = if (scale < 8) part / 512 else std.math.ldexp(1 + part / 8, @as(i32, scale >> 3) - 7);
            o.* = (if (number & 8 != 0) -size else size) * by;
        },
        .i16 => for (out, 0..) |*o, i| {
            o.* = f(std.mem.readInt(i16, in[2 * i ..][0..2], .little));
        },
        .i32 => for (out, 0..) |*o, i| {
            o.* = f(std.mem.readInt(i32, in[4 * i ..][0..4], .little));
        },
        .i64 => for (out, 0..) |*o, i| {
            o.* = f(std.mem.readInt(i64, in[8 * i ..][0..8], .little));
        },
        .q4_0, .q4_1, .q5_0, .q5_1, .q8_0, .iq4_nl => {
            var i: usize = 0;
            while (i * 32 < out.len) : (i += 1) decode32(t, in[i * step ..][0..step], out[32 * i ..][0..32]);
        },
        else => {
            var i: usize = 0;
            while (i * K < out.len) : (i += 1) decode256(t, in[i * step ..][0..step], out[K * i ..][0..K]);
        },
    }
}

fn decode32(t: Type, b: []const u8, out: *[32]f32) void {
    const d = getHalf(b);
    switch (t) {
        .q8_0 => for (out, b[2..34]) |*o, q| {
            o.* = d * f(@as(i8, @bitCast(q)));
        },
        .iq4_nl => for (0..16) |j| {
            out[j] = d * uneven_f[b[2 + j] & 15];
            out[j + 16] = d * uneven_f[b[2 + j] >> 4];
        },
        .q4_0 => for (0..16) |j| {
            out[j] = f(@as(i32, b[2 + j] & 15) - 8) * d;
            out[j + 16] = f(@as(i32, b[2 + j] >> 4) - 8) * d;
        },
        .q4_1 => for (0..16) |j| {
            out[j] = f(b[4 + j] & 15) * d + getHalf(b[2..]);
            out[j + 16] = f(b[4 + j] >> 4) * d + getHalf(b[2..]);
        },
        else => {
            const range = t == .q5_1;
            const high = std.mem.readInt(u32, b[if (range) 4 else 2..][0..4], .little);
            const low = b[if (range) 8 else 6..][0..16];
            for (0..16) |j| {
                const a: i32 = (low[j] & 15) | @as(u8, @intCast(((high >> @intCast(j)) & 1) << 4));
                const c: i32 = (low[j] >> 4) | @as(u8, @intCast(((high >> @intCast(j + 16)) & 1) << 4));
                out[j] = if (range) f(a) * d + getHalf(b[2..]) else f(a - 16) * d;
                out[j + 16] = if (range) f(c) * d + getHalf(b[2..]) else f(c - 16) * d;
            }
        },
    }
}

fn decode256(t: Type, b: []const u8, out: *[K]f32) void {
    switch (t) {
        .q2_k => {
            const d = getHalf(b[80..]);
            const m = getHalf(b[82..]);
            for (out, 0..) |*o, i| {
                const s = b[i / 16];
                const q = (b[16 + 32 * (i / 128) + i % 32] >> @intCast(2 * ((i % 128) / 32))) & 3;
                o.* = d * f(s & 15) * f(q) - m * f(s >> 4);
            }
        },
        .q3_k => {
            const d = getHalf(b[108..]);
            for (out, 0..) |*o, i| {
                const low: i32 = (b[32 + 32 * (i / 128) + i % 32] >> @intCast(2 * ((i % 128) / 32))) & 3;
                const high: i32 = if ((b[i % 32] >> @intCast(i / 32)) & 1 != 0) 0 else 4;
                o.* = d * f(scaleQ3K(b[96..108], i / 16)) * f(low - high);
            }
        },
        .q4_k, .q5_k => {
            const d = getHalf(b);
            const m = getHalf(b[2..]);
            const five = t == .q5_k;
            const low = b[if (five) 48 else 16..];
            if (!five) {
                // (the words of every token that is written come through here)
                const Bytes = @Vector(32, u8);
                const Numbers = @Vector(32, f32);
                for (0..4) |pair| {
                    const both: Bytes = low[32 * pair ..][0..32].*;
                    for ([2]Bytes{ both & @as(Bytes, @splat(15)), both >> @as(@Vector(32, u3), @splat(4)) }, 2 * pair..) |q, group| {
                        const s = unpackScale(b[4..16], group);
                        const numbers: Numbers = @floatFromInt(q);
                        out[32 * group ..][0..32].* = @as(Numbers, @splat(d * f(s.scale))) * numbers - @as(Numbers, @splat(m * f(s.floor)));
                    }
                }
                return;
            }
            for (out, 0..) |*o, i| {
                const s = unpackScale(b[4..16], i / 32);
                const byte = low[32 * (i / 64) + i % 32];
                var q: u8 = if ((i / 32) % 2 == 0) byte & 15 else byte >> 4;
                if (five) q |= ((b[16 + i % 32] >> @intCast(i / 32)) & 1) << 4;
                o.* = d * f(s.scale) * f(q) - m * f(s.floor);
            }
        },
        .q6_k => {
            const d = getHalf(b[208..]);
            for (out, 0..) |*o, i| {
                const g = i / 128;
                const lane = (i % 128) / 32;
                const at = i % 32;
                const byte = b[64 * g + at + 32 * (lane % 2)];
                const low = if (lane < 2) byte & 15 else byte >> 4;
                const high = (b[128 + 32 * g + at] >> @intCast(2 * lane)) & 3;
                o.* = d * f(@as(i8, @bitCast(b[192 + i / 16]))) * f(@as(i32, low | (high << 4)) - 32);
            }
        },
        .iq4_xs => {
            const d = getHalf(b);
            const high = std.mem.readInt(u16, b[2..4], .little);
            for (0..8) |j| {
                const low = (b[4 + j / 2] >> @intCast(4 * (j % 2))) & 15;
                const s = d * f(@as(i32, low | @as(u8, @intCast(((high >> @intCast(2 * j)) & 3) << 4))) - 32);
                for (0..16) |k| {
                    out[32 * j + k] = s * uneven_f[b[8 + 16 * j + k] & 15];
                    out[32 * j + k + 16] = s * uneven_f[b[8 + 16 * j + k] >> 4];
                }
            }
        },
        .iq2_xxs => {
            const d = getHalf(b);
            for (0..32) |g| {
                const word = std.mem.readInt(u32, b[2 + 8 * (g / 4) + 4 ..][0..4], .little);
                const s = d * (0.5 + f(word >> 28)) * 0.25;
                const code = grids.two_bit_256[b[2 + 8 * (g / 4) + g % 4]];
                const signs = fullSigns(@intCast((word >> @intCast(7 * (g % 4))) & 127));
                for (0..8) |j| out[8 * g + j] = signed(s * two_levels[latticeLevel(code, 2, j)], signs, j);
            }
        },
        .iq2_xs, .iq2_s => {
            const d = getHalf(b);
            const small = t == .iq2_xs;
            for (0..32) |g| {
                const sb = b[if (small) 66 else 74..][g / 4];
                const s = d * (0.5 + f((sb >> @intCast(4 * ((g / 2) % 2))) & 15)) * 0.25;
                var code: u16 = undefined;
                var signs: u8 = undefined;
                if (small) {
                    const v = std.mem.readInt(u16, b[2 + 2 * g ..][0..2], .little);
                    code = grids.two_bit_512[v & 511];
                    signs = fullSigns(@intCast(v >> 9));
                } else {
                    code = grids.two_bit_1024[b[2 + g] | (@as(u16, (b[66 + g / 4] >> @intCast(2 * (g % 4))) & 3) << 8)];
                    signs = b[34 + g];
                }
                for (0..8) |j| out[8 * g + j] = signed(s * two_levels[latticeLevel(code, 2, j)], signs, j);
            }
        },
        .iq3_xxs => {
            const d = getHalf(b);
            for (0..64) |g| {
                const word = std.mem.readInt(u32, b[66 + 4 * (g / 8) ..][0..4], .little);
                const s = d * (0.5 + f(word >> 28)) * 0.5;
                const code = grids.three_bit_256[b[2 + g]];
                const signs = fullSigns(@intCast((word >> @intCast(7 * ((g / 2) % 4))) & 127));
                for (0..4) |j| out[4 * g + j] = signed(s * three_levels[latticeLevel(code, 3, j)], signs, 4 * (g % 2) + j);
            }
        },
        .iq3_s => {
            const d = getHalf(b);
            for (0..64) |g| {
                const s = d * f(1 + 2 * @as(i32, (b[106 + g / 16] >> @intCast(4 * ((g / 8) % 2))) & 15));
                const code = grids.three_bit_512[b[2 + g] | (@as(u16, (b[66 + g / 8] >> @intCast(g % 8)) & 1) << 8)];
                for (0..4) |j| out[4 * g + j] = signed(s * f(1 + 2 * latticeLevel(code, 3, j)), b[74 + g / 2], 4 * (g % 2) + j);
            }
        },
        else => unreachable,
    }
}
