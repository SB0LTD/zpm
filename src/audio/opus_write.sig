//! Samples at 48 kHz to Opus, in a file of the Ogg form (".opus"): the part of
//! Opus that is made for sound of all kinds (CELT), in frames of 20 ms, for one
//! channel or two. The part for speech at very low rates (SILK) is not here.
//!
//! Written after RFC 6716 and its reference (github.com/xiph/opus v1.5.2, celt/,
//! BSD licence, (c) Xiph.Org Foundation and others), from which the tables and
//! the whole-number arithmetic are: a decoder must count every bit in the same
//! way. RFC 7845 for the file. Left out, as every decoder can do without: the
//! pitch filter, more time or frequency for single bands, extra bits for a band.
//! No allocator, no platform.
const std = @import("std");

/// Of a channel in a frame, 20 ms.
pub const frame_samples = 960;
pub const rate = 48000;
/// What `add` and `end` give at most.
pub const max_out = 27 + 255 + 255 * 255 + 1024;
/// Samples that a decoder leaves out at the beginning.
pub const early = overlap;
const overlap = 120;
const bands = 21;
const max_packet = 1275;
const lm = 3;

const edges = [22]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 34, 40, 48, 60, 78, 100 };
const log_n = [21]i32{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 8, 8, 8, 16, 16, 16, 21, 21, 24, 29, 34, 36 };
const means = [21]f32{ 6.4375, 6.25, 5.75, 5.3125, 5.0625, 4.8125, 4.5, 4.375, 4.875, 4.6875, 4.5625, 4.4375, 4.875, 4.625, 4.3125, 4.5, 4.375, 4.625, 4.75, 4.4375, 3.75 };
/// Which row of `cache` a band has when it was halved: 5 rows of 21.
const cache_at = [105]i32{
    -1, -1, -1, -1, -1, -1, -1, -1, 0, 0, 0, 0, 41, 41, 41, 82, 82, 123, 164, 200, 222,
    0, 0, 0, 0, 0, 0, 0, 0, 41, 41, 41, 41, 123, 123, 123, 164, 164, 240, 266, 283, 295,
    41, 41, 41, 41, 41, 41, 41, 41, 123, 123, 123, 123, 240, 240, 240, 266, 266, 305, 318, 328, 336,
    123, 123, 123, 123, 123, 123, 123, 123, 240, 240, 240, 240, 305, 305, 305, 318, 318, 343, 351, 358, 364,
    240, 240, 240, 240, 240, 240, 240, 240, 305, 305, 305, 305, 343, 343, 343, 351, 351, 370, 376, 382, 387,
};
/// Bits (in eighths, less one) for a number of pulses.
const cache = [392]u8{
    40, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    7, 40, 15, 23, 28, 31, 34, 36, 38, 39, 41, 42, 43, 44, 45, 46, 47, 47, 49, 50,
    51, 52, 53, 54, 55, 55, 57, 58, 59, 60, 61, 62, 63, 63, 65, 66, 67, 68, 69, 70,
    71, 71, 40, 20, 33, 41, 48, 53, 57, 61, 64, 66, 69, 71, 73, 75, 76, 78, 80, 82,
    85, 87, 89, 91, 92, 94, 96, 98, 101, 103, 105, 107, 108, 110, 112, 114, 117, 119, 121, 123,
    124, 126, 128, 40, 23, 39, 51, 60, 67, 73, 79, 83, 87, 91, 94, 97, 100, 102, 105, 107,
    111, 115, 118, 121, 124, 126, 129, 131, 135, 139, 142, 145, 148, 150, 153, 155, 159, 163, 166, 169,
    172, 174, 177, 179, 35, 28, 49, 65, 78, 89, 99, 107, 114, 120, 126, 132, 136, 141, 145, 149,
    153, 159, 165, 171, 176, 180, 185, 189, 192, 199, 205, 211, 216, 220, 225, 229, 232, 239, 245, 251,
    21, 33, 58, 79, 97, 112, 125, 137, 148, 157, 166, 174, 182, 189, 195, 201, 207, 217, 227, 235,
    243, 251, 17, 35, 63, 86, 106, 123, 139, 152, 165, 177, 187, 197, 206, 214, 222, 230, 237, 250,
    25, 31, 55, 75, 91, 105, 117, 128, 138, 146, 154, 161, 168, 174, 180, 185, 190, 200, 208, 215,
    222, 229, 235, 240, 245, 255, 16, 36, 65, 89, 110, 128, 144, 159, 173, 185, 196, 207, 217, 226,
    234, 242, 250, 11, 41, 74, 103, 128, 151, 172, 191, 209, 225, 241, 255, 9, 43, 79, 110, 138,
    163, 186, 207, 227, 246, 12, 39, 71, 99, 123, 144, 164, 182, 198, 214, 228, 241, 253, 9, 44,
    81, 113, 142, 168, 192, 214, 235, 255, 7, 49, 90, 127, 160, 191, 220, 247, 6, 51, 95, 134,
    170, 203, 234, 7, 47, 87, 123, 155, 184, 212, 237, 6, 52, 97, 137, 174, 208, 240, 5, 57,
    106, 151, 192, 231, 5, 59, 111, 158, 202, 243, 5, 55, 103, 147, 187, 224, 5, 60, 113, 161,
    206, 248, 4, 65, 122, 175, 224, 4, 67, 127, 182, 234,
};
/// The most a band makes use of, for one channel and for two.
const caps = [2][21]i32{
    .{
        193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 194, 194, 194, 184, 184, 173, 139, 65, 39,
    },
    .{
        204, 204, 204, 204, 204, 204, 204, 204, 201, 201, 201, 201, 198, 198, 198, 187, 187, 175, 140, 66, 40,
    },
};
const spend = [11][21]i32{
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 90, 80, 75, 69, 63, 56, 49, 40, 34, 29, 20, 18, 10, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 110, 100, 90, 84, 78, 71, 65, 58, 51, 45, 39, 32, 26, 20, 12, 0, 0, 0, 0, 0, 0 },
    .{ 118, 110, 103, 93, 86, 80, 75, 70, 65, 59, 53, 47, 40, 31, 23, 15, 4, 0, 0, 0, 0 },
    .{ 126, 119, 112, 104, 95, 89, 83, 78, 72, 66, 60, 54, 47, 39, 32, 25, 17, 12, 1, 0, 0 },
    .{ 134, 127, 120, 114, 103, 97, 91, 85, 78, 72, 66, 60, 54, 47, 41, 35, 29, 23, 16, 10, 1 },
    .{ 144, 137, 130, 124, 113, 107, 101, 95, 88, 82, 76, 70, 64, 57, 51, 45, 39, 33, 26, 15, 1 },
    .{ 152, 145, 138, 132, 123, 117, 111, 105, 98, 92, 86, 80, 74, 67, 61, 55, 49, 43, 36, 20, 1 },
    .{ 162, 155, 148, 142, 133, 127, 121, 115, 108, 102, 96, 90, 84, 77, 71, 65, 59, 53, 46, 30, 1 },
    .{ 172, 165, 158, 152, 143, 137, 131, 125, 118, 112, 106, 100, 94, 87, 81, 75, 69, 63, 56, 45, 20 },
    .{ 200, 200, 200, 200, 200, 200, 200, 200, 198, 193, 188, 183, 178, 173, 168, 163, 158, 153, 148, 129, 104 },
};
/// How likely 0 is and how fast the rest falls, for a band as it was before
/// and for one that stands alone.
const coarse = [2][42]u32{
    .{
        42, 121, 96, 66, 108, 43, 111, 40, 117, 44, 123, 32, 120, 36, 119, 33, 127, 33, 134, 34, 139,
        21, 147, 23, 152, 20, 158, 25, 154, 26, 166, 21, 173, 16, 184, 13, 184, 10, 150, 13, 139, 15,
    },
    .{
        22, 178, 63, 114, 74, 82, 84, 83, 92, 82, 103, 62, 96, 72, 96, 67, 101, 73, 107, 72, 113,
        55, 118, 52, 125, 52, 118, 52, 117, 55, 135, 49, 137, 39, 157, 32, 145, 29, 97, 33, 77, 40,
    },
};
const log2_frac = [24]i32{ 0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37 };

/// A number written with how likely it was: the least that a range needs.
/// Single bits go to the end of the packet, backwards.
const Range = struct {
    buf: []u8,
    off: usize = 0,
    end_off: usize = 0,
    window: u64 = 0,
    window_n: u6 = 0,
    total: i32 = 33,
    rng: u32 = 1 << 31,
    val: u32 = 0,
    rem: i32 = -1,
    ext: u32 = 0,

    fn byte(r: *Range, v: u32) void {
        if (r.off + r.end_off >= r.buf.len) return;
        r.buf[r.off] = @truncate(v);
        r.off += 1;
    }
    fn last(r: *Range, v: u64) void {
        if (r.off + r.end_off >= r.buf.len) return;
        r.end_off += 1;
        r.buf[r.buf.len - r.end_off] = @truncate(v);
    }
    fn carry(r: *Range, c: u32) void {
        if (c == 255) {
            r.ext += 1;
            return;
        }
        const over = c >> 8;
        if (r.rem >= 0) r.byte(@as(u32, @intCast(r.rem)) + over);
        while (r.ext > 0) : (r.ext -= 1) r.byte(255 +% over);
        r.rem = @intCast(c & 255);
    }
    fn normal(r: *Range) void {
        while (r.rng <= 1 << 23) {
            r.carry(r.val >> 23);
            r.val = (r.val << 8) & 0x7FFF_FFFF;
            r.rng <<= 8;
            r.total += 8;
        }
    }
    /// From `lo` to `hi` out of `all`.
    fn part(r: *Range, lo: u32, hi: u32, all: u32) void {
        r.take(r.rng / all, lo, hi, all);
    }
    fn partOfBits(r: *Range, lo: u32, hi: u32, bits: u5) void {
        r.take(r.rng >> bits, lo, hi, @as(u32, 1) << bits);
    }
    fn take(r: *Range, each: u32, lo: u32, hi: u32, all: u32) void {
        if (lo > 0) {
            r.val += r.rng - each * (all - lo);
            r.rng = each * (hi - lo);
        } else r.rng -= each * (all - hi);
        r.normal();
    }
    /// A yes has the chance of one in two to the power of `rare`.
    fn flag(r: *Range, yes: bool, rare: u5) void {
        const s = r.rng >> rare;
        const rest = r.rng - s;
        if (yes) r.val += rest;
        r.rng = if (yes) s else rest;
        r.normal();
    }
    fn listed(r: *Range, s: usize, list: []const u8, bits: u5) void {
        const each = r.rng >> bits;
        if (s > 0) {
            r.val += r.rng - each * list[s - 1];
            r.rng = each * (@as(u32, list[s - 1]) - list[s]);
        } else r.rng -= each * list[s];
        r.normal();
    }
    /// Any of `all` numbers, each as likely as the others.
    fn even(r: *Range, v: u32, all: u32) void {
        const top = all - 1;
        const bits = 32 - @as(u32, @clz(top));
        if (bits > 8) {
            const low: u5 = @intCast(bits - 8);
            r.part(v >> low, (v >> low) + 1, (top >> low) + 1);
            r.plain(v & ((@as(u32, 1) << low) - 1), low);
        } else r.part(v, v + 1, all);
    }
    fn plain(r: *Range, v: u32, bits: u6) void {
        while (r.window_n >= 8) {
            r.last(r.window & 255);
            r.window >>= 8;
            r.window_n -= 8;
        }
        r.window |= @as(u64, v) << r.window_n;
        r.window_n += bits;
        r.total += bits;
    }
    /// Bits that are used, rounded up.
    fn used(r: *const Range) i32 {
        return r.total - (32 - @as(i32, @clz(r.rng)));
    }
    /// The same in eighths of a bit.
    fn eighths(r: *const Range) i32 {
        var l: i32 = 32 - @as(i32, @clz(r.rng));
        var x: u32 = r.rng >> @as(u5, @intCast(l - 16));
        for (0..3) |_| {
            x = (x * x) >> 15;
            const b = x >> 16;
            l = (l << 1) | @as(i32, @intCast(b));
            x >>= @intCast(b);
        }
        return (r.total << 3) - l;
    }
    fn finish(r: *Range) void {
        var l: i32 = @clz(r.rng);
        var mask = @as(u32, 0x7FFF_FFFF) >> @as(u5, @intCast(l));
        var v = (r.val +% mask) & ~mask;
        if ((v | mask) >= r.val + r.rng) {
            l += 1;
            mask >>= 1;
            v = (r.val +% mask) & ~mask;
        }
        while (l > 0) {
            r.carry(v >> 23);
            v = (v << 8) & 0x7FFF_FFFF;
            l -= 8;
        }
        if (r.rem >= 0 or r.ext > 0) r.carry(0);
        while (r.window_n >= 8) {
            r.last(r.window & 255);
            r.window >>= 8;
            r.window_n -= 8;
        }
        @memset(r.buf[r.off .. r.buf.len - r.end_off], 0);
        if (r.window_n > 0 and r.end_off < r.buf.len) {
            var w: u32 = @truncate(r.window);
            const free: u5 = @intCast(-l);
            if (r.off + r.end_off >= r.buf.len and free < r.window_n) w &= (@as(u32, 1) << free) - 1;
            r.buf[r.buf.len - r.end_off - 1] |= @truncate(w);
        }
    }
};

pub const Encoder = struct {
    channels: usize,
    /// Bytes of a packet, its first one counted in.
    size: usize,
    /// Bands that are written, and what the first byte of a packet says.
    end: usize,
    kind: u8,
    intensity: usize,

    window: [overlap]f32,
    roots: [480][2]f32,
    turn_long: [480][2]f32,
    turn_short: [60][2]f32,
    /// In how many ways K pulses lie on N places, in halves (RFC 6716, 4.3.4.2).
    ways: [15][178]u32,

    past: [2][overlap]f32,
    lift: [2]f32,
    /// What the decoder knows of each band's loudness, in steps of 6 dB.
    known: [2][bands]f32,
    last_bands: usize,
    alone: bool,

    in: [2][overlap + frame_samples]f32,
    x: [2][frame_samples]f32,
    loud: [2][bands]f32,
    off: [2][bands]f32,

    /// `kbps` of all channels together: 24 to 256.
    pub fn init(e: *Encoder, channels: usize, kbps: u32) void {
        std.debug.assert(channels == 1 or channels == 2);
        e.channels = channels;
        const k: u32 = std.math.clamp(kbps, 24, 256);
        e.size = k * 1000 / 50 / 8;
        const each = k / @as(u32, @intCast(channels));
        const wide: struct { usize, u8 } = if (each >= 28) .{ 21, 31 } else if (each >= 20) .{ 19, 27 } else .{ 17, 23 };
        e.end = wide[0];
        e.kind = (wide[1] << 3) | (if (channels == 2) @as(u8, 4) else 0);
        // From where on both channels share one shape.
        e.intensity = for ([_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 16, 24, 36, 44, 50, 56, 62, 67, 72, 79, 88, 106, 134 }, 0..) |t, i| {
            if (k < t) break i;
        } else 21;
        e.intensity = @min(e.intensity, e.end);
        const pi = std.math.pi;
        for (&e.window, 0..) |*w, i| {
            const s = @sin(0.5 * pi * (float(i) + 0.5) / overlap);
            w.* = @floatCast(@sin(0.5 * pi * s * s));
        }
        for (&e.roots, 0..) |*r, i| r.* = turned(2 * pi * float(i) / 480);
        for (&e.turn_long, 0..) |*r, i| r.* = turned(pi * (float(i) + 0.125) / 960);
        for (&e.turn_short, 0..) |*r, i| r.* = turned(pi * (float(i) + 0.125) / 120);
        e.ways[0] = @splat(0);
        e.ways[0][0] = 1;
        for (1..15) |n| {
            e.ways[n][0] = 0;
            for (1..178) |j| e.ways[n][j] = e.ways[n - 1][j] +| e.ways[n][j - 1] +| e.ways[n - 1][j - 1];
        }
        e.past = @splat(@splat(0));
        e.lift = @splat(0);
        e.known = @splat(@splat(0));
        e.off = @splat(@splat(0));
        e.last_bands = 0;
        e.alone = true;
    }
    fn float(i: usize) f64 {
        return @floatFromInt(i);
    }
    fn turned(a: f64) [2]f32 {
        return .{ @floatCast(@cos(a)), @floatCast(-@sin(a)) };
    }

    /// One packet from `frame_samples` of each channel, in turn. `out` has
    /// `max_packet` bytes.
    pub fn packet(e: *Encoder, pcm: []const i16, out: []u8) []const u8 {
        std.debug.assert(pcm.len == frame_samples * e.channels);
        var silent = true;
        for (0..e.channels) |c| {
            const in = &e.in[c];
            in[0..overlap].* = e.past[c];
            for (in[overlap..], 0..) |*v, i| {
                const s: f32 = @floatFromInt(pcm[i * e.channels + c]);
                v.* = s - e.lift[c];
                e.lift[c] = 0.85000610 * s;
            }
            for (in) |v| if (@abs(v) > 1e-6) {
                silent = false;
            };
            e.past[c] = in[frame_samples..].*;
        }
        out[0] = e.kind;
        if (silent) {
            var r: Range = .{ .buf = out[1..3] };
            r.flag(true, 15);
            r.finish();
            e.known = @splat(@splat(-28));
            e.off = @splat(@splat(0));
            return out[0..3];
        }
        const blow = e.sudden();
        // What begins suddenly needs more.
        const size: usize = @min(max_packet, if (blow) e.size * 3 / 2 else e.size);
        var r: Range = .{ .buf = out[1..size] };
        e.write(&r, blow);
        r.finish();
        return out[0..size];
    }

    fn write(e: *Encoder, r: *Range, blow: bool) void {
        const all: i32 = @intCast(r.buf.len * 8);
        r.flag(false, 15);
        // (no pitch filter)
        r.flag(false, 1);
        r.flag(blow, 3);
        for (0..e.channels) |c| {
            e.transform(c, blow);
            for (0..e.end) |i| {
                var sum: f32 = 1e-27;
                const part = e.band(c, i);
                for (part) |v| sum += v * v;
                const loud = @sqrt(sum);
                e.loud[c][i] = loud;
                for (part) |*v| v.* /= loud;
            }
        }
        var err: [2][bands]f32 = undefined;
        e.coarseLoudness(r, all, &err);
        // Time and frequency as they are.
        r.flag(blow, if (blow) 2 else 4);
        for (1..e.end) |_| r.flag(false, if (blow) 4 else 5);
        if (blow) r.flag(false, 1);
        r.listed(2, &.{ 25, 23, 2, 0 }, 5);
        for (0..e.end) |_| {
            if (r.eighths() + (6 << 3) >= all << 3) break;
            r.flag(false, 6);
        }
        var plan: Plan = .{ .dual = e.channels == 2 and e.apart(), .intensity = e.intensity };
        const trim = 5;
        if (r.eighths() + (6 << 3) <= all << 3) r.listed(trim, &.{ 126, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0 }, 7);
        var left = (all << 3) - r.eighths() - 1;
        const keep: i32 = if (blow and left >= (lm + 2) << 3) 8 else 0;
        left -= keep;
        e.allocate(r, left, &plan);
        e.last_bands = if (e.last_bands != 0) @min(e.last_bands + 1, @max(e.last_bands - 1, plan.coded)) else plan.coded;

        for (0..e.end) |i| {
            const bits = plan.fine[i];
            if (bits <= 0) continue;
            const steps: f32 = @floatFromInt(@as(u32, 1) << @as(u5, @intCast(bits)));
            for (0..e.channels) |c| {
                const q: f32 = std.math.clamp(@floor((err[c][i] + 0.5) * steps), 0, steps - 1);
                r.plain(@intFromFloat(q), @intCast(bits));
                const more = (q + 0.5) / steps - 0.5;
                e.known[c][i] += more;
                err[c][i] -= more;
            }
        }
        e.shapes(r, &plan, (all << 3) - keep, blow);
        // Holes in the short windows are to be filled.
        if (keep > 0) r.plain(1, 1);
        const n: i32 = @intCast(e.channels);
        var rest = all - r.used();
        for (0..2) |turn| for (0..e.end) |i| {
            if (rest < n) break;
            if (plan.fine[i] >= 8 or @intFromBool(plan.later[i]) != turn) continue;
            const step = 1 / @as(f32, @floatFromInt(@as(u32, 2) << @as(u5, @intCast(plan.fine[i]))));
            for (0..e.channels) |c| {
                const up = err[c][i] >= 0;
                r.plain(@intFromBool(up), 1);
                const more = if (up) step / 2 else -step / 2;
                e.known[c][i] += more;
                err[c][i] -= more;
                rest -= 1;
            }
        };
        for (0..e.channels) |c| for (0..e.end) |i| {
            e.off[c][i] = std.math.clamp(err[c][i], -0.5, 0.5);
        };
        for (0..e.channels) |c| for (e.end..bands) |i| {
            e.known[c][i] = 0;
        };
    }
    fn band(e: *Encoder, c: usize, i: usize) []f32 {
        return e.x[c][@intCast(edges[i] << lm)..@intCast(edges[i + 1] << lm)];
    }

    // ── Time to frequency ──

    fn transform(e: *Encoder, c: usize, short: bool) void {
        const in = &e.in[c];
        if (!short) {
            var u: [960]f32 = undefined;
            var x: [960]f32 = undefined;
            e.fold(in, 960, &u);
            e.turnedFour(u[0..], &e.turn_long, x[0..]);
            e.x[c] = x;
            return;
        }
        for (0..8) |b| {
            var u: [120]f32 = undefined;
            var x: [120]f32 = undefined;
            e.fold(in[b * 120 ..][0..240], 120, &u);
            e.turnedFour(u[0..], &e.turn_short, x[0..]);
            for (x, 0..) |v, k| e.x[c][k * 8 + b] = v;
        }
    }
    /// 2n samples under the window as n: only the `overlap` at both ends is
    /// under it, before and behind it is nothing, and that is not in `in`.
    fn fold(e: *const Encoder, in: []const f32, n: usize, u: []f32) void {
        const none = (n - overlap) / 2;
        const S = struct {
            in: []const f32,
            w: *const [overlap]f32,
            n: usize,
            none: usize,
            fn at(s: @This(), i: usize) f32 {
                if (i < s.none) return 0;
                const k = i - s.none;
                if (k >= s.n + overlap) return 0;
                if (k < overlap) return s.in[k] * s.w[k];
                if (k >= s.n) return s.in[k] * s.w[s.n + overlap - 1 - k];
                return s.in[k];
            }
        };
        const s: S = .{ .in = in, .w = &e.window, .n = n, .none = none };
        for (0..n / 2) |i| {
            u[i] = -s.at(3 * n / 2 - 1 - i) - s.at(3 * n / 2 + i);
            u[n / 2 + i] = s.at(i) - s.at(n - 1 - i);
        }
    }
    /// The cosine transform of the fourth kind through a complex one of half
    /// the length, times 2 / n.
    fn turnedFour(e: *const Encoder, u: []const f32, turn: []const [2]f32, x: []f32) void {
        const n = u.len;
        var z: [480][2]f32 = undefined;
        var y: [480][2]f32 = undefined;
        for (turn, 0..) |w, j| z[j] = times(.{ u[2 * j], u[n - 1 - 2 * j] }, w);
        e.fourier(z[0..n / 2], 1, y[0..n / 2]);
        const scale = 2 / @as(f32, @floatFromInt(n));
        for (turn, 0..) |w, k| {
            const v = times(y[k], w);
            x[2 * k] = v[0] * scale;
            x[n - 1 - 2 * k] = -v[1] * scale;
        }
    }
    fn times(a: [2]f32, b: [2]f32) [2]f32 {
        return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
    }
    /// Of every `step`th of `in`; `out.len` is made of 2, 3 and 5 only.
    fn fourier(e: *const Encoder, in: []const [2]f32, step: usize, out: [][2]f32) void {
        const n = out.len;
        if (n == 1) {
            out[0] = in[0];
            return;
        }
        const p: usize = if (n % 2 == 0) 2 else if (n % 3 == 0) 3 else 5;
        const m = n / p;
        for (0..p) |r| e.fourier(in[r * step ..], step * p, out[r * m ..][0..m]);
        const each = 480 / n;
        for (0..m) |k| {
            var a: [5][2]f32 = undefined;
            for (0..p) |r| a[r] = times(out[r * m + k], e.roots[r * k * each]);
            for (0..p) |q| {
                var sum = a[0];
                for (1..p) |r| {
                    const v = times(a[r], e.roots[((r * q * m) % n) * each]);
                    sum[0] += v[0];
                    sum[1] += v[1];
                }
                out[q * m + k] = sum;
            }
        }
    }
    /// Whether something begins suddenly, so that short windows are better.
    fn sudden(e: *const Encoder) bool {
        var most: i32 = 0;
        const len = overlap + frame_samples;
        for (e.in[0..e.channels]) |*in| {
            var t: [len]f32 = undefined;
            var m0: f32 = 0;
            var m1: f32 = 0;
            for (in, &t) |x, *o| {
                const y = m0 + x;
                const was = m0;
                m0 = m0 - x + 0.5 * m1;
                m1 = x - was;
                o.* = y;
            }
            @memset(t[0..12], 0);
            const half = len / 2;
            var mean: f32 = 0;
            var m: f32 = 0;
            for (0..half) |i| {
                const v = t[2 * i] * t[2 * i] + t[2 * i + 1] * t[2 * i + 1];
                mean += v;
                m = v + 0.9375 * m;
                t[i] = 0.0625 * m;
            }
            m = 0;
            var top: f32 = 0;
            var i: usize = half;
            while (i > 0) {
                i -= 1;
                m = t[i] + 0.875 * m;
                t[i] = 0.125 * m;
                top = @max(top, t[i]);
            }
            mean = @sqrt(mean * top * 0.5 * half);
            const norm = half / (1e-15 + 0.5 * mean);
            var sum: i32 = 0;
            i = 12;
            while (i < half - 5) : (i += 4) {
                const k: usize = @intFromFloat(std.math.clamp(@floor(64 * norm * (t[i] + 1e-15)), 0, 127));
                sum += inverse[k];
            }
            most = @max(most, @divTrunc(64 * sum * 4, 6 * (half - 17)));
        }
        return most > 200;
    }
    const inverse = [128]u8{
        255, 255, 156, 110, 86, 70, 59, 51, 45, 40, 37, 33, 31, 28, 26, 25,
        23,  22,  21,  20,  19, 18, 17, 16, 16, 15, 15, 14, 13, 13, 12, 12,
        12,  12,  11,  11,  11, 10, 10, 10, 9,  9,  9,  9,  9,  9,  8,  8,
        8,   8,   8,   7,   7,  7,  7,  7,  7,  6,  6,  6,  6,  6,  6,  6,
        6,   6,   6,   6,   6,  6,  6,  6,  6,  5,  5,  5,  5,  5,  5,  5,
        5,   5,   5,   5,   5,  4,  4,  4,  4,  4,  4,  4,  4,  4,  4,  4,
        4,   4,   4,   4,   4,  4,  4,  4,  4,  4,  4,  4,  4,  4,  3,  3,
        3,   3,   3,   3,   3,  3,  3,  3,  3,  3,  3,  3,  3,  3,  3,  2,
    };

    // ── Loudness of the bands ──

    fn coarseLoudness(e: *Encoder, r: *Range, all: i32, err: *[2][bands]f32) void {
        const alone = e.alone;
        e.alone = false;
        r.flag(alone, 3);
        const chances = &coarse[@intFromBool(alone)];
        const keep: f32 = if (alone) 0 else 0.5;
        const fall: f32 = if (alone) 4915.0 / 32768.0 else 6554.0 / 32768.0;
        const most_fall = @min(16, 0.125 * @as(f32, @floatFromInt(r.buf.len)));
        var prev: [2]f32 = @splat(0);
        const n: i32 = @intCast(e.channels);
        for (0..e.end) |i| for (0..e.channels) |c| {
            var x = @log2(e.loud[c][i]) - means[i];
            // A band that stays as it is keeps its error too.
            if (@abs(x - e.known[c][i]) < 2) x -= 0.25 * e.off[c][i];
            const old = @max(-9, e.known[c][i]);
            const f = x - keep * old - prev[c];
            var q: i32 = @intFromFloat(@floor(0.5 + std.math.clamp(f, -100, 100)));
            const least = @max(-28, e.known[c][i]) - most_fall;
            if (q < 0 and x < least) q = @min(0, q + @as(i32, @intFromFloat(@trunc(least - x))));
            const left = all - r.used();
            const spare = left - 3 * n * @as(i32, @intCast(e.end - i));
            if (i != 0 and spare < 30) {
                if (spare < 24) q = @min(1, q);
                if (spare < 16) q = @max(-1, q);
            }
            if (left >= 15) {
                const k = 2 * @as(usize, @min(i, 20));
                laplace(r, &q, chances[k] << 7, chances[k + 1] << 6);
            } else if (left >= 2) {
                q = std.math.clamp(q, -1, 1);
                r.listed(@intCast((2 * q) ^ -@as(i32, @intFromBool(q < 0))), &.{ 2, 1, 0 }, 2);
            } else if (left >= 1) {
                q = @min(0, q);
                r.flag(q != 0, 1);
            } else q = -1;
            const got: f32 = @floatFromInt(q);
            err[c][i] = f - got;
            e.known[c][i] = keep * old + prev[c] + got;
            prev[c] += got - fall * got;
        };
    }
    /// Zero is likely, others less and less; `q` is changed when it is too rare.
    fn laplace(r: *Range, q: *i32, zero: u32, decay: u32) void {
        var lo: u32 = 0;
        var f = zero;
        if (q.* != 0) {
            const minus: u32 = @intFromBool(q.* < 0);
            const v: u32 = @abs(q.*);
            lo = f;
            f = ((32768 - 32 - f) * (16384 - decay)) >> 15;
            var i: u32 = 1;
            while (f > 0 and i < v) : (i += 1) {
                f *= 2;
                lo += f + 2;
                f = (f * decay) >> 15;
            }
            if (f == 0) {
                const most = (32768 - lo + minus) >> 1;
                const d = @min(v - i, most - 1);
                lo += 2 * d + 1 - minus;
                f = @min(1, 32768 - lo);
                q.* = @intCast(i + d);
                if (minus == 1) q.* = -q.*;
            } else {
                f += 1;
                if (minus == 0) lo += f;
            }
        }
        r.partOfBits(lo, lo + f, 15);
    }
    /// Whether left and right are better on their own than as middle and side.
    fn apart(e: *const Encoder) bool {
        var own: f32 = 1e-15;
        var pair: f32 = 1e-15;
        const n: usize = @intCast(edges[13] << lm);
        for (e.x[0][0..n], e.x[1][0..n]) |a, b| {
            own += @abs(a) + @abs(b);
            pair += @abs(a + b) + @abs(a - b);
        }
        const two: f32 = @floatFromInt(2 * n);
        return (two + 13) * 0.707107 * pair > two * own;
    }

    // ── Who gets how many bits ──

    const Plan = struct {
        dual: bool,
        intensity: usize,
        coded: usize = 0,
        balance: i32 = 0,
        pulses: [bands]i32 = @splat(0),
        fine: [bands]i32 = @splat(0),
        later: [bands]bool = @splat(false),
    };
    fn width(i: usize) i32 {
        return edges[i + 1] - edges[i];
    }
    /// In eighths of a bit. What a decoder counts too, but for the bands that
    /// are left out at the end.
    fn allocate(e: *const Encoder, r: *Range, given: i32, p: *Plan) void {
        const ch: i32 = @intCast(e.channels);
        const end = e.end;
        const stereo: u5 = @intCast(ch - 1);
        var total: i32 = @max(given, 0);
        const skip_keep: i32 = if (total >= 8) 8 else 0;
        total -= skip_keep;
        var intensity_keep: i32 = 0;
        var dual_keep: i32 = 0;
        if (ch == 2) {
            intensity_keep = log2_frac[end];
            if (intensity_keep > total) intensity_keep = 0 else {
                total -= intensity_keep;
                dual_keep = if (total >= 8) 8 else 0;
                total -= dual_keep;
            }
        }
        var cap: [bands]i32 = undefined;
        var floor: [bands]i32 = undefined;
        var tilt: [bands]i32 = undefined;
        for (0..end) |j| {
            cap[j] = ((caps[@intCast(ch - 1)][j] + 64) * ch * (width(j) << lm)) >> 2;
            floor[j] = @max(ch << 3, ((3 * width(j)) << (lm + 3)) >> 4);
            // (the trim is 5, so only the length of the frame tilts it)
            tilt[j] = (ch * width(j) * -lm * @as(i32, @intCast(end - j - 1)) * (1 << (lm + 3))) >> 6;
        }
        var lo: usize = 1;
        var hi: usize = spend.len - 1;
        while (lo <= hi) {
            const mid = (lo + hi) / 2;
            var sum: i32 = 0;
            var done = false;
            var j = end;
            while (j > 0) {
                j -= 1;
                const b = level(ch, mid, j, tilt[j]);
                if (b >= floor[j] or done) {
                    done = true;
                    sum += @min(b, cap[j]);
                } else if (b >= ch << 3) sum += ch << 3;
            }
            if (sum > total) hi = mid - 1 else lo = mid + 1;
        }
        hi = lo;
        lo -= 1;
        var one: [bands]i32 = undefined;
        var two: [bands]i32 = undefined;
        for (0..end) |j| {
            one[j] = level(ch, lo, j, tilt[j]);
            var b: i32 = if (hi >= spend.len) cap[j] else ((ch * width(j) * spend[hi][j]) << lm) >> 2;
            if (b > 0) b = @max(0, b + tilt[j]);
            two[j] = @max(0, b - one[j]);
        }

        // Between two rows of the table
        const least = ch << 3;
        var a: i32 = 0;
        var z: i32 = 64;
        for (0..6) |_| {
            const mid = (a + z) >> 1;
            var sum: i32 = 0;
            var done = false;
            var j = end;
            while (j > 0) {
                j -= 1;
                const b = one[j] + ((mid * two[j]) >> 6);
                if (b >= floor[j] or done) {
                    done = true;
                    sum += @min(b, cap[j]);
                } else if (b >= least) sum += least;
            }
            if (sum > total) z = mid else a = mid;
        }
        const bits = &p.pulses;
        var sum: i32 = 0;
        var done = false;
        var at = end;
        while (at > 0) {
            at -= 1;
            var b: i32 = one[at] + ((a * two[at]) >> 6);
            if (b < floor[at] and !done) {
                b = if (b >= least) least else 0;
            } else done = true;
            bits[at] = @min(b, cap[at]);
            sum += bits[at];
        }
        // Bands at the end that get too little are left out.
        var coded = end;
        while (true) : (coded -= 1) {
            const j = coded - 1;
            if (j == 0) {
                total += skip_keep;
                break;
            }
            const left = total - sum;
            const each = share(left, edges[coded]);
            const rest = left - edges[coded] * each;
            const wide = width(j);
            var have: i32 = bits[j] + each * wide + @max(rest - edges[j], 0);
            if (have >= @max(floor[j], least + 8)) {
                const deep: i32 = if (coded > 17) (if (j < e.last_bands) @as(i32, 7) else 9) else 0;
                if (coded <= 2 or have > ((deep * wide) << (lm + 3)) >> 4) {
                    r.flag(true, 1);
                    break;
                }
                r.flag(false, 1);
                sum += 8;
                have -= 8;
            }
            sum -= bits[j] + intensity_keep;
            if (intensity_keep > 0) intensity_keep = log2_frac[j];
            sum += intensity_keep;
            if (have >= least) {
                sum += least;
                bits[j] = least;
            } else bits[j] = 0;
        }
        p.coded = coded;
        if (intensity_keep > 0) {
            p.intensity = @min(p.intensity, coded);
            r.even(@intCast(p.intensity), @intCast(coded + 1));
        } else p.intensity = 0;
        if (p.intensity == 0) {
            total += dual_keep;
            dual_keep = 0;
        }
        if (dual_keep > 0) r.flag(p.dual, 1) else p.dual = false;

        var left = total - sum;
        const each = share(left, edges[coded]);
        left -= edges[coded] * each;
        for (0..coded) |j| bits[j] += each * width(j);
        for (0..coded) |j| {
            const b: i32 = @min(left, width(j));
            bits[j] += b;
            left -= b;
        }
        var balance: i32 = 0;
        for (0..coded) |j| {
            const n = width(j) << lm;
            const b = bits[j] + balance;
            // (no band has only one line in frames of 20 ms)
            var more: i32 = @max(b - cap[j], 0);
            bits[j] = b - more;
            const den = ch * n + @intFromBool(ch == 2 and !p.dual and j < p.intensity);
            const logs = den * (log_n[j] + (lm << 3));
            var offset = (logs >> 1) - den * 21;
            if (bits[j] + offset < (den * 2) << 3) offset += logs >> 2 else if (bits[j] + offset < (den * 3) << 3) offset += logs >> 3;
            var f: i32 = @max(0, bits[j] + offset + (den << 2));
            f = @divTrunc(f, den) >> 3;
            if (ch * f > bits[j] >> 3) f = (bits[j] >> stereo) >> 3;
            f = @min(f, 8);
            p.later[j] = f * (den << 3) >= bits[j] + offset;
            bits[j] -= (ch * f) << 3;
            if (more > 0) {
                const x: i32 = @min(more >> (stereo + 3), 8 - f);
                f += x;
                const cost = (x * ch) << 3;
                p.later[j] = cost >= more - balance;
                more -= cost;
            }
            p.fine[j] = f;
            balance = more;
        }
        p.balance = balance;
        for (coded..end) |j| {
            p.fine[j] = (bits[j] >> stereo) >> 3;
            bits[j] = 0;
            p.later[j] = p.fine[j] < 1;
        }
    }
    fn level(ch: i32, row: usize, j: usize, tilt: i32) i32 {
        const b = ((ch * width(j) * spend[row][j]) << lm) >> 2;
        return if (b > 0) @max(0, b + tilt) else b;
    }
    /// As the reference divides: as numbers without a sign.
    fn share(left: i32, parts: i32) i32 {
        return @bitCast(@as(u32, @bitCast(left)) / @as(u32, @intCast(parts)));
    }

    // ── The shape of the bands ──

    const Now = struct {
        r: *Range,
        i: usize,
        intensity: usize,
        left: i32,
        /// Nothing may be spread over a split of the first band.
        clean: bool,
    };
    fn shapes(e: *Encoder, r: *Range, p: *const Plan, total: i32, short: bool) void {
        const blocks: usize = if (short) 8 else 1;
        var dual = p.dual;
        var balance = p.balance;
        var now: Now = .{ .r = r, .i = 0, .intensity = p.intensity, .left = 0, .clean = short };
        for (0..e.end) |i| {
            now.i = i;
            const used = r.eighths();
            if (i != 0) balance -= used;
            const left = total - used - 1;
            now.left = left;
            var b: i32 = 0;
            if (i < p.coded) {
                const more = @divTrunc(balance, @as(i32, @intCast(@min(3, p.coded - i))));
                b = @max(0, @min(16383, @min(left + 1, p.pulses[i] + more)));
            }
            if (dual and i == p.intensity) dual = false;
            const x = e.band(0, i);
            if (e.channels == 1) {
                e.single(&now, x, b, blocks);
            } else {
                const y = e.band(1, i);
                if (dual) {
                    e.single(&now, x, @divTrunc(b, 2), blocks);
                    e.single(&now, y, @divTrunc(b, 2), blocks);
                } else e.both(&now, x, y, b, blocks);
            }
            balance += p.pulses[i] + used;
            now.clean = false;
        }
    }
    fn single(e: *Encoder, now: *Now, x: []f32, b: i32, blocks: usize) void {
        if (blocks > 1) {
            // Window by window instead of line by line.
            var t: [176]f32 = undefined;
            const n = x.len / blocks;
            for (0..blocks) |k| for (0..n) |j| {
                t[k * n + j] = x[j * blocks + k];
            };
            @memcpy(x, t[0..x.len]);
        }
        e.piece(now, x, b, blocks, lm);
    }
    fn both(e: *Encoder, now: *Now, x: []f32, y: []f32, given: i32, blocks: usize) void {
        var b = given;
        const s = e.angle(now, x, y, &b, blocks, lm, true);
        now.left -= s.cost;
        var mid: i32 = @max(0, @min(b, @divTrunc(b - s.delta, 2)));
        var side = b - mid;
        const before = now.left;
        if (mid >= side) {
            e.single(now, x, mid, blocks);
            const spare = mid - (before - now.left);
            if (spare > 24 and s.theta != 0) side += spare - 24;
            e.single(now, y, side, blocks);
        } else {
            e.single(now, y, side, blocks);
            const spare = side - (before - now.left);
            if (spare > 24 and s.theta != 16384) mid += spare - 24;
            e.single(now, x, mid, blocks);
        }
    }
    /// `size`: 3 for a whole band, one less for each time it was halved.
    fn piece(e: *Encoder, now: *Now, x: []f32, given: i32, blocks: usize, size: i32) void {
        const list = cache[@intCast(cache_at[@as(usize, @intCast(size + 1)) * bands + now.i])..];
        var b = given;
        if (size != -1 and b > @as(i32, list[list[0]]) + 12 and x.len > 2) {
            const n = x.len / 2;
            const y = x[n..];
            const s = e.angle(now, x[0..n], y, &b, blocks, size - 1, false);
            const half = (blocks + 1) / 2;
            var delta = s.delta;
            if (blocks > 1 and s.theta & 0x3FFF != 0) {
                if (s.theta > 8192) {
                    delta -= delta >> @as(u5, @intCast(4 - (size - 1)));
                } else delta = @min(0, delta + (@as(i32, @intCast(n << 3)) >> @as(u5, @intCast(5 - (size - 1)))));
            }
            var mid: i32 = @max(0, @min(b, @divTrunc(b - delta, 2)));
            var side = b - mid;
            now.left -= s.cost;
            const before = now.left;
            if (mid >= side) {
                e.piece(now, x[0..n], mid, half, size - 1);
                const spare = mid - (before - now.left);
                if (spare > 24 and s.theta != 0) side += spare - 24;
                e.piece(now, y, side, half, size - 1);
            } else {
                e.piece(now, y, side, half, size - 1);
                const spare = side - (before - now.left);
                if (spare > 24 and s.theta != 16384) mid += spare - 24;
                e.piece(now, x[0..n], mid, half, size - 1);
            }
            return;
        }
        // The number of pulses whose cost is nearest.
        var lo: usize = 0;
        var hi: usize = list[0];
        const want = b - 1;
        for (0..6) |_| {
            const mid = (lo + hi + 1) / 2;
            if (list[mid] >= want) hi = mid else lo = mid;
        }
        const under: i32 = if (lo == 0) -1 else list[lo];
        var q = if (want - under <= @as(i32, list[hi]) - want) lo else hi;
        while (true) {
            const cost: i32 = if (q == 0) 0 else @as(i32, list[q]) + 1;
            if (now.left - cost >= 0 or q == 0) {
                now.left -= cost;
                break;
            }
            q -= 1;
        }
        if (q == 0) return;
        const pulses = if (q < 8) q else (8 + (q & 7)) << @as(u6, @intCast((q >> 3) - 1));
        e.lay(now.r, x, pulses, blocks);
    }

    const Split = struct { theta: i32, delta: i32, cost: i32 };
    /// How loud the second half is beside the first, as an angle: 0 to 16384.
    fn angle(e: *Encoder, now: *Now, x: []f32, y: []f32, b: *i32, blocks: usize, size: i32, stereo: bool) Split {
        const r = now.r;
        const n: i32 = @intCast(x.len);
        const pulse_cap = log_n[now.i] + size * 8;
        const offset = (pulse_cap >> 1) - (if (stereo and n == 2) @as(i32, 16) else 4);
        var steps = stepsFor(n, b.*, offset, pulse_cap, stereo);
        if (stereo and now.i >= now.intensity) steps = 1;
        var one: f32 = 1e-15;
        var two: f32 = 1e-15;
        for (x, y) |p, q| {
            if (stereo) {
                one += (p + q) * (p + q) / 4;
                two += (p - q) * (p - q) / 4;
            } else {
                one += p * p;
                two += q * q;
            }
        }
        var theta: i32 = @intFromFloat(@floor(0.5 + 16384 * 0.63662 * std.math.atan2(@sqrt(two), @sqrt(one))));
        const before = r.eighths();
        if (steps != 1) {
            theta = (theta * steps + 8192) >> 14;
            if (!stereo and now.clean and theta > 0 and theta < steps) {
                const d = deltaOf(n, @divTrunc(theta * 16384, steps));
                if (d > b.*) theta = steps else if (d < -b.*) theta = 0;
            }
            const half = steps >> 1;
            if (stereo and n > 2) {
                // Three times as likely up to the middle.
                const all = 3 * (half + 1) + half;
                const lo = if (theta <= half) 3 * theta else theta - 1 - half + 3 * (half + 1);
                r.part(@intCast(lo), @intCast(lo + @as(i32, if (theta <= half) 3 else 1)), @intCast(all));
            } else if (blocks > 1 or stereo) {
                r.even(@intCast(theta), @intCast(steps + 1));
            } else {
                const all = (half + 1) * (half + 1);
                const wide = if (theta <= half) theta + 1 else steps + 1 - theta;
                const lo = if (theta <= half) (theta * (theta + 1)) >> 1 else all - (((steps + 1 - theta) * (steps + 2 - theta)) >> 1);
                r.part(@intCast(lo), @intCast(lo + wide), @intCast(all));
            }
            theta = @divTrunc(theta * 16384, steps);
            if (stereo) {
                if (theta == 0) e.together(now.i, x, y) else for (x, y) |*p, *q| {
                    const left = p.* * std.math.sqrt1_2;
                    const right = q.* * std.math.sqrt1_2;
                    p.* = left + right;
                    q.* = right - left;
                }
            }
        } else if (stereo) {
            const against = theta > 8192;
            if (against) for (y) |*q| {
                q.* = -q.*;
            };
            e.together(now.i, x, y);
            if (b.* > 16 and now.left > 16) r.flag(against, 2);
            theta = 0;
        }
        const cost = r.eighths() - before;
        b.* -= cost;
        return .{
            .theta = theta,
            .cost = cost,
            .delta = if (theta == 0) -16384 else if (theta == 16384) 16384 else deltaOf(n, theta),
        };
    }
    /// Both channels in one shape, by their loudness.
    fn together(e: *const Encoder, i: usize, x: []f32, y: []const f32) void {
        const l = e.loud[0][i];
        const r = e.loud[1][i];
        const norm = 1e-15 + @sqrt(1e-15 + l * l + r * r);
        for (x, y) |*p, q| p.* = (l * p.* + r * q) / norm;
    }
    fn stepsFor(n: i32, b: i32, offset: i32, pulse_cap: i32, stereo: bool) i32 {
        const n2 = 2 * n - 1 - @intFromBool(stereo and n == 2);
        const q = @min(64, b - pulse_cap - 32, @divTrunc(b + n2 * offset, n2));
        if (q < 4) return 1;
        const table = [8]i32{ 16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048 };
        const v = table[@intCast(q & 7)] >> @as(u5, @intCast(14 - (q >> 3)));
        return ((v + 1) >> 1) << 1;
    }
    fn mul(a: i32, b: i32) i32 {
        const x: i32 = @as(i16, @truncate(a));
        const y: i32 = @as(i16, @truncate(b));
        return (16384 + x * y) >> 15;
    }
    fn cosine(x: i32) i32 {
        const s = (4096 + x * x) >> 13;
        return 1 + (32767 - s) + mul(s, -7651 + mul(s, 8277 + mul(-626, s)));
    }
    fn deltaOf(n: i32, theta: i32) i32 {
        const mid = cosine(theta);
        const side = cosine(16384 - theta);
        const lc = 32 - @as(i32, @clz(@as(u32, @intCast(mid))));
        const ls = 32 - @as(i32, @clz(@as(u32, @intCast(side))));
        const c = mid << @as(u5, @intCast(15 - lc));
        const s = side << @as(u5, @intCast(15 - ls));
        const tan = (ls - lc) * (1 << 11) + mul(s, mul(s, -2597) + 7932) - mul(c, mul(c, -2597) + 7932);
        return mul((n - 1) << 7, tan);
    }

    /// `k` pulses where they fit best, and which of all the ways that is.
    fn lay(e: *const Encoder, r: *Range, x: []f32, k: usize, blocks: usize) void {
        const n = x.len;
        spread(x, blocks, k);
        var where: [176]i32 = @splat(0);
        var y: [176]f32 = @splat(0);
        var minus: [176]bool = undefined;
        for (x, minus[0..n]) |*v, *m| {
            m.* = v.* < 0;
            v.* = @abs(v.*);
        }
        var xy: f32 = 0;
        var yy: f32 = 0;
        var left = k;
        if (k > n / 2) {
            var sum: f32 = 0;
            for (x) |v| sum += v;
            if (!(sum > 1e-15 and sum < 64)) {
                @memset(x, 0);
                x[0] = 1;
                sum = 1;
            }
            const scale = (@as(f32, @floatFromInt(k)) + 0.8) / sum;
            for (x, 0..) |v, j| {
                const c = @floor(scale * v);
                where[j] = @intFromFloat(c);
                yy += c * c;
                xy += v * c;
                y[j] = 2 * c;
                left -|= @intCast(where[j]);
            }
        }
        if (left > n + 3) {
            const all: f32 = @floatFromInt(left);
            yy += all * all + all * y[0];
            where[0] += @intCast(left);
            left = 0;
        }
        for (0..left) |_| {
            yy += 1;
            var best: usize = 0;
            var num: f32 = -1;
            var den: f32 = 1;
            for (x, y[0..n], 0..) |v, w, j| {
                const a = (xy + v) * (xy + v);
                if (den * a > (yy + w) * num) {
                    num = a;
                    den = yy + w;
                    best = j;
                }
            }
            xy += x[best];
            yy += y[best];
            y[best] += 2;
            where[best] += 1;
        }
        // Its number among all ways
        var j = n - 1;
        var have: usize = @intCast(where[j]);
        var i: u32 = @intFromBool(minus[j] and have != 0);
        while (j > 0) {
            j -= 1;
            i += e.way(n - j, have);
            have += @intCast(where[j]);
            if (minus[j] and where[j] != 0) i += e.way(n - j, have + 1);
        }
        std.debug.assert(have == k);
        r.even(i, e.way(n, k) + e.way(n, k + 1));
    }
    fn way(e: *const Encoder, n: usize, k: usize) u32 {
        return e.ways[@min(n, k)][@max(n, k)];
    }
    /// Turns the lines among each other, so that few pulses do not sound hollow.
    fn spread(x: []f32, blocks: usize, k: usize) void {
        if (2 * k >= x.len) return;
        const len: f32 = @floatFromInt(x.len);
        const gain = len / (len + 10 * @as(f32, @floatFromInt(k)));
        const theta = gain * gain / 2;
        const c = @cos(0.5 * std.math.pi * theta);
        const s = @cos(0.5 * std.math.pi * (1 - theta));
        var far: usize = 0;
        if (x.len >= 8 * blocks) {
            far = 1;
            while ((far * far + far) * blocks + blocks / 4 < x.len) far += 1;
        }
        const n = x.len / blocks;
        for (0..blocks) |b| {
            twist(x[b * n ..][0..n], 1, c, -s);
            if (far != 0) twist(x[b * n ..][0..n], far, s, -c);
        }
    }
    fn twist(x: []f32, step: usize, c: f32, s: f32) void {
        for (0..x.len - step) |i| pairOf(x, i, step, c, s);
        var i = x.len -| 2 * step;
        while (i > 0) {
            i -= 1;
            pairOf(x, i, step, c, s);
        }
    }
    fn pairOf(x: []f32, i: usize, step: usize, c: f32, s: f32) void {
        const a = x[i];
        const b = x[i + step];
        x[i + step] = c * b + s * a;
        x[i] = c * a - s * b;
    }
};

// ── The file ────────────────────────────────────────────────────────────────

/// About 80 KB: keep it static.
pub const File = struct {
    e: Encoder,
    /// The packets of the page that is being filled.
    page: [255 * 255]u8,
    page_n: usize,
    lengths: [255]u8,
    lengths_n: usize,
    packets: usize,
    number: u32,
    /// Samples of all packets so far.
    time: u64,

    /// The beginning of the file.
    pub fn begin(f: *File, channels: usize, kbps: u32, out: []u8) []const u8 {
        f.e.init(channels, kbps);
        f.page_n = 0;
        f.lengths_n = 0;
        f.packets = 0;
        f.number = 0;
        f.time = 0;
        var h: [19]u8 = @splat(0);
        h[0..8].* = "OpusHead".*;
        h[8] = 1;
        h[9] = @intCast(channels);
        std.mem.writeInt(u16, h[10..12], early, .little);
        std.mem.writeInt(u32, h[12..16], rate, .little);
        f.hold(&h);
        const n = f.flush(out, 0, 2).len;
        var c: [20]u8 = @splat(0);
        c[0..8].* = "OpusTags".*;
        c[8] = 4;
        c[12..16].* = "sbai".*;
        f.hold(&c);
        return out[0 .. n + f.flush(out[n..], 0, 0).len];
    }
    /// `frame_samples` of each channel; the bytes of the file that are known
    /// by now, often none.
    pub fn add(f: *File, pcm: []const i16, out: []u8) []const u8 {
        var b: [max_packet]u8 = undefined;
        const p = f.e.packet(pcm, &b);
        var n: usize = 0;
        // (one second a page; the last packet waits for the end of the sound)
        if (f.packets == 50 or f.lengths_n + p.len / 255 + 1 > 255) n = f.flush(out, f.time, 0).len;
        f.hold(p);
        f.packets += 1;
        f.time += frame_samples;
        return out[0..n];
    }
    /// `sound`: samples of a channel that are not filling. So many packets
    /// must have been given that `sound + early` lie in them.
    pub fn end(f: *File, sound: u64, out: []u8) []const u8 {
        return f.flush(out, @min(f.time, sound + early), 4);
    }
    fn hold(f: *File, p: []const u8) void {
        @memcpy(f.page[f.page_n..][0..p.len], p);
        f.page_n += p.len;
        var left = p.len;
        while (true) {
            f.lengths[f.lengths_n] = @intCast(@min(left, 255));
            f.lengths_n += 1;
            if (left < 255) break;
            left -= 255;
        }
    }
    fn flush(f: *File, out: []u8, time: u64, kind: u8) []const u8 {
        const n = 27 + f.lengths_n;
        out[0..4].* = "OggS".*;
        out[4] = 0;
        out[5] = kind;
        std.mem.writeInt(u64, out[6..14], time, .little);
        std.mem.writeInt(u32, out[14..18], 0x73626169, .little);
        std.mem.writeInt(u32, out[18..22], f.number, .little);
        @memset(out[22..26], 0);
        out[26] = @intCast(f.lengths_n);
        @memcpy(out[27..n], f.lengths[0..f.lengths_n]);
        @memcpy(out[n..][0..f.page_n], f.page[0..f.page_n]);
        const all = out[0 .. n + f.page_n];
        std.mem.writeInt(u32, out[22..26], checkOf(all), .little);
        f.number += 1;
        f.page_n = 0;
        f.lengths_n = 0;
        f.packets = 0;
        return all;
    }
};
const sums = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*x, i| {
        var c: u32 = @as(u32, @intCast(i)) << 24;
        for (0..8) |_| c = (c << 1) ^ (if (c & 0x8000_0000 != 0) @as(u32, 0x04C1_1DB7) else 0);
        x.* = c;
    }
    break :blk t;
};
fn checkOf(b: []const u8) u32 {
    var c: u32 = 0;
    for (b) |x| c = (c << 8) ^ sums[(c >> 24) ^ x];
    return c;
}

// ── Tests (docs/ui/sound_forms_check.py has the sound judged by a decoder) ──

const testing = std.testing;
test "opus: numbers written by their likeliness are read again" {
    // The decoder of RFC 6716, 4.1, as far as this test needs it.
    const Read = struct {
        b: []const u8,
        at: usize = 0,
        rng: u32 = 128,
        val: u32 = 0,
        rem: u32 = 0,
        fn next(d: *@This()) u32 {
            d.at += 1;
            return if (d.at <= d.b.len) d.b[d.at - 1] else 0;
        }
        fn begin(b: []const u8) @This() {
            var d: @This() = .{ .b = b };
            d.rem = d.next();
            d.val = d.rng - 1 - (d.rem >> 1);
            d.normal();
            return d;
        }
        fn normal(d: *@This()) void {
            while (d.rng <= 1 << 23) {
                d.rng <<= 8;
                const was = d.rem;
                d.rem = d.next();
                const s = ((was << 8) | d.rem) >> 1;
                d.val = ((d.val << 8) +% (255 & ~s)) & 0x7FFF_FFFF;
            }
        }
        fn even(d: *@This(), all: u32) u32 {
            const each = d.rng / all;
            const s = d.val / each;
            const v = all - @min(s + 1, all);
            const low = each * (all - v - 1);
            d.val -= low;
            d.rng = if (v > 0) each else d.rng - low;
            d.normal();
            return v;
        }
    };
    var b: [400]u8 = undefined;
    var r: Range = .{ .buf = &b };
    var random = std.Random.DefaultPrng.init(4);
    var want: [300]u32 = undefined;
    for (&want, 0..) |*v, i| {
        v.* = random.random().uintLessThan(u32, 2 + @as(u32, @intCast(i % 200)));
        r.even(v.*, 2 + @as(u32, @intCast(i % 200)));
    }
    try testing.expect(r.used() < 400 * 8);
    r.finish();
    var d: Read = .begin(&b);
    for (want, 0..) |v, i| try testing.expectEqual(v, d.even(2 + @as(u32, @intCast(i % 200))));
}
test "opus: the transform is that of the standard, and packets fill their size" {
    const S = struct {
        var f: File = undefined;
        var pcm: [2 * frame_samples]i16 = undefined;
        var out: [max_out]u8 = undefined;
    };
    const e = &S.f.e;
    e.init(1, 64);
    for (&e.in[0], 0..) |*v, i| v.* = @floatFromInt(@as(i32, @intCast((i * 37) % 101)) - 50);
    e.transform(0, false);
    for ([_]usize{ 0, 1, 77, 500, 959 }) |k| {
        var want: f64 = 0;
        for (e.in[0], 0..) |v, i| {
            const w: f64 = if (i < overlap) e.window[i] else if (i >= 960) e.window[1079 - i] else 1;
            const x: f64 = @floatFromInt(i + 420);
            want += w * v * @cos(std.math.pi / 960.0 * (x + 0.5 + 480) * (@as(f64, @floatFromInt(k)) + 0.5)) / 480;
        }
        try testing.expectApproxEqAbs(want, e.x[0][k], 1e-3);
    }
    // One place has one way, two places have four for each pulse.
    try testing.expectEqual(@as(u32, 2), e.way(1, 5) + e.way(1, 6));
    try testing.expectEqual(@as(u32, 20), e.way(2, 5) + e.way(2, 6));
    try testing.expectEqual(@as(u32, 4 * 9 + 2), e.way(3, 3) + e.way(3, 4));

    for ([_]usize{ 1, 2 }) |ch| for ([_]u32{ 24, 48, 96, 160, 256 }) |kbps| {
        var n = S.f.begin(ch, kbps, &S.out).len;
        try testing.expect(std.mem.startsWith(u8, &S.out, "OggS") and n == 47 + 48);
        var time: usize = 0;
        for (0..60) |k| {
            for (0..frame_samples) |i| for (0..ch) |c| {
                const t = @as(f64, @floatFromInt(time + i)) / rate;
                var v = 8000 * @sin(2 * std.math.pi * 440 * t * @as(f64, @floatFromInt(c + 1)));
                if (k == 20) v = if (i > 500) 30000 * @sin(@as(f64, @floatFromInt(i * i))) else 0;
                if (k >= 40 and k < 45) v = 0;
                S.pcm[i * ch + c] = @intFromFloat(v);
            };
            time += frame_samples;
            n += S.f.add(S.pcm[0 .. ch * frame_samples], &S.out).len;
        }
        n += S.f.end(time - early, &S.out).len;
        const want = 60 * kbps * 1000 / 400;
        try testing.expect(n < want * 12 / 10 + 400 and n > want * 7 / 10);
        // The last page says that it is the last one.
        try testing.expectEqual(@as(u8, 4), S.out[5]);
    };
}
