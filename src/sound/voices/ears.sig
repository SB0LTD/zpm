//! Sound to rows of loudness by pitch, on this processor: the pictures
//! of a sound that the networks were trained with, and the short transforms
//! at the end of the vocoder.
//!
//! What each is made of follows librosa's `filters.mel` (ISC License),
//! Kaldi's `fbank` as in torchaudio.compliance.kaldi (BSD-2-Clause) and the
//! settings in Chatterbox (MIT License, Copyright (c) 2025 Resemble AI);
//! written anew here.
const std = @import("std");
const Pool = @import("task_pool").Pool;

const tau = std.math.tau;
const Complex = [2]f32;

/// The discrete Fourier transform of `n` numbers, by factors of n one after
/// the other (Cooley and Tukey 1965).
pub fn Fourier(comptime n: usize) type {
    return struct {
        var turns: [n]Complex = undefined;
        /// Hann's window, of which the end is the next one's beginning.
        pub var hann: [n]f32 = undefined;
        var ready = false;

        pub fn init() void {
            if (ready) return;
            for (&turns, &hann, 0..) |*t, *w, k| {
                const angle = tau * @as(f64, @floatFromInt(k)) / n;
                w.* = @floatCast(0.5 - 0.5 * @cos(angle));
                t.* = .{ @floatCast(@cos(angle)), @floatCast(-@sin(angle)) };
            }
            ready = true;
        }
        /// power[k] = |sum of x[i] e^(-2 pi i k / n)|^2 for k up to n / 2.
        pub fn power(x: *const [n]f32, out: []f32) void {
            var y: [n]Complex = undefined;
            go(n, x, 1, &y);
            for (out, y[0..out.len]) |*p, c| p.* = c[0] * c[0] + c[1] * c[1];
        }
        fn go(comptime m: usize, x: [*]const f32, step: usize, out: *[m]Complex) void {
            if (m != 1) {
                const r = comptime blk: {
                    var f: usize = 2;
                    while (m % f != 0) f += 1;
                    break :blk f;
                };
                const part = m / r;
                for (0..r) |i| go(part, x + i * step, step * r, out[i * part ..][0..part]);
                for (0..part) |k| {
                    var t: [r]Complex = undefined;
                    for (&t, 0..) |*v, i| v.* = times(out[i * part + k], turns[i * k * step]);
                    for (0..r) |j| {
                        var sum = t[0];
                        for (1..r) |i| {
                            const v = times(t[i], turns[((i * j) % r) * (n / r)]);
                            sum[0] += v[0];
                            sum[1] += v[1];
                        }
                        out[j * part + k] = sum;
                    }
                }
            } else out[0] = .{ x[0], 0 };
        }
        inline fn times(a: Complex, b: Complex) Complex {
            return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
        }
    };
}

/// Index of the sample that a place outside lies on when the sound is folded
/// back at its ends, which are not doubled.
pub fn folded(i: i64, n: usize) usize {
    const last: i64 = @intCast(n - 1);
    if (last == 0) return 0;
    const k = @mod(i, 2 * last);
    return @intCast(if (k > last) 2 * last - k else k);
}

// ── For the listener: 128 pitches, 100 rows a second, of 16 kHz ─────────────

pub const listener_pitches = 128;
pub const listener_hop = 160;
const listener_size = 400;

/// Log10 of each pitch's power, before the rows are set against the loudest.
/// Row k lies around sample `first + k * 160` of a sound of `all` samples;
/// `at.at(i)` gives those of 0..all.
pub fn listenerRows(pool: *Pool, at: anytype, all: usize, first: usize, filters: *const [listener_pitches * (listener_size / 2 + 1)]f32, out: []f32) void {
    const F = Fourier(listener_size);
    F.init();
    const Job = struct {
        at: @TypeOf(at),
        all: usize,
        first: usize,
        filters: *const [listener_pitches * (listener_size / 2 + 1)]f32,
        out: []f32,
        pub fn run(j: *const @This(), k: usize) void {
            var x: [listener_size]f32 = undefined;
            const from = @as(i64, @intCast(j.first + k * listener_hop)) - listener_size / 2;
            for (&x, F.hann, 0..) |*v, w, i| {
                v.* = w * j.at.at(folded(from + @as(i64, @intCast(i)), j.all));
            }
            var p: [listener_size / 2 + 1]f32 = undefined;
            F.power(&x, &p);
            for (j.out[k * listener_pitches ..][0..listener_pitches], 0..) |*y, m| {
                var sum: f32 = 0;
                for (p, j.filters[m * p.len ..][0..p.len]) |a, b| sum += a * b;
                y.* = std.math.log10(@max(sum, 1e-10));
            }
        }
    };
    pool.each(out.len / listener_pitches, &Job{ .at = at, .all = all, .first = first, .filters = filters, .out = out });
}
/// What the listener reads, when the loudest of all rows is known.
pub fn listenerScale(x: []f32, loudest: f32) void {
    for (x) |*v| v.* = (@max(v.*, loudest - 8) + 4) / 4;
}

// ── For the painter: 80 pitches, 50 rows a second, of 24 kHz ────────────────

pub const pitches = 80;
pub const hop = 480;
const size = 1920;
const bins = size / 2 + 1;

/// Slaney's scale: even up to 1000 Hz, then by equal parts of an octave.
pub fn slaney(hz: f64) f64 {
    return if (hz < 1000) hz * 3 / 200 else 15 + @log(hz / 1000) * 27 / @log(6.4);
}
pub fn slaneyHz(mel: f64) f64 {
    return if (mel < 15) mel * 200 / 3 else 1000 * @exp((mel - 15) * @log(6.4) / 27);
}
var painter_filters: [pitches * bins]f32 = undefined;
var painter_ready = false;
fn makePainter() void {
    if (painter_ready) return;
    const top = slaney(8000);
    var edges: [pitches + 2]f64 = undefined;
    for (&edges, 0..) |*e, i| e.* = slaneyHz(top * @as(f64, @floatFromInt(i)) / (pitches + 1));
    for (0..pitches) |m| for (0..bins) |k| {
        const hz = @as(f64, @floatFromInt(k)) * 24_000 / size;
        const up = (hz - edges[m]) / (edges[m + 1] - edges[m]);
        const down = (edges[m + 2] - hz) / (edges[m + 2] - edges[m + 1]);
        painter_filters[m * bins + k] = @floatCast(@max(0, @min(up, down)) * 2 / (edges[m + 2] - edges[m]));
    };
    painter_ready = true;
}
/// x at 24 kHz to a row of 80 for each 480 samples.
pub fn painterRows(pool: *Pool, x: []const f32, out: []f32) void {
    const F = Fourier(size);
    F.init();
    makePainter();
    std.debug.assert(out.len == x.len / hop * pitches);
    const Job = struct {
        x: []const f32,
        out: []f32,
        pub fn run(j: *const @This(), row: usize) void {
            var y: [size]f32 = undefined;
            const from = @as(i64, @intCast(row * hop)) - (size - hop) / 2;
            for (&y, F.hann, 0..) |*v, w, i| {
                v.* = w * j.x[folded(from + @as(i64, @intCast(i)), j.x.len)];
            }
            var p: [bins]f32 = undefined;
            F.power(&y, &p);
            for (&p) |*v| v.* = @sqrt(v.* + 1e-9);
            for (j.out[row * pitches ..][0..pitches], 0..) |*o, m| {
                var sum: f32 = 0;
                for (p, painter_filters[m * bins ..][0..bins]) |a, b| sum += a * b;
                o.* = @log(@max(sum, 1e-5));
            }
        }
    };
    pool.each(x.len / hop, &Job{ .x = x, .out = out });
}

// ── For the impression: 40 pitches, 100 rows a second, of 16 kHz ────────────

pub const impression_pitches = 40;
var impression_filters: [impression_pitches * (listener_size / 2 + 1)]f32 = undefined;
var impression_ready = false;
fn makeImpression() void {
    if (impression_ready) return;
    const n = listener_size / 2 + 1;
    const top = slaney(8000);
    var edges: [impression_pitches + 2]f64 = undefined;
    for (&edges, 0..) |*e, i| e.* = slaneyHz(top * @as(f64, @floatFromInt(i)) / (impression_pitches + 1));
    for (0..impression_pitches) |m| for (0..n) |k| {
        const hz = @as(f64, @floatFromInt(k)) * 16_000 / listener_size;
        const up = (hz - edges[m]) / (edges[m + 1] - edges[m]);
        const down = (edges[m + 2] - hz) / (edges[m + 2] - edges[m + 1]);
        impression_filters[m * n + k] = @floatCast(@max(0, @min(up, down)) * 2 / (edges[m + 2] - edges[m]));
    };
    impression_ready = true;
}
pub fn impressionCount(samples: usize) usize {
    return samples / listener_hop + 1;
}
/// x at 16 kHz to rows of the power of each pitch, as it is.
pub fn impressionRows(pool: *Pool, x: []const f32, out: []f32) void {
    const F = Fourier(listener_size);
    F.init();
    makeImpression();
    std.debug.assert(out.len == impressionCount(x.len) * impression_pitches);
    const Job = struct {
        x: []const f32,
        out: []f32,
        pub fn run(j: *const @This(), row: usize) void {
            var y: [listener_size]f32 = undefined;
            const from = @as(i64, @intCast(row * listener_hop)) - listener_size / 2;
            for (&y, F.hann, 0..) |*v, w, i| v.* = w * j.x[folded(from + @as(i64, @intCast(i)), j.x.len)];
            var p: [listener_size / 2 + 1]f32 = undefined;
            F.power(&y, &p);
            for (j.out[row * impression_pitches ..][0..impression_pitches], 0..) |*o, m| {
                var sum: f32 = 0;
                for (p, impression_filters[m * p.len ..][0..p.len]) |a, b| sum += a * b;
                o.* = sum;
            }
        }
    };
    pool.each(impressionCount(x.len), &Job{ .x = x, .out = out });
}

// ── For the likeness: Kaldi's 80 pitches, 100 rows a second, of 16 kHz ──────

const kaldi_window = 400;
const kaldi_size = 512;
const kaldi_bins = kaldi_size / 2;
var kaldi_filters: [pitches * kaldi_bins]f32 = undefined;
var kaldi_ready = false;
fn kaldiMel(hz: f64) f64 {
    return 1127 * @log(1 + hz / 700);
}
fn makeKaldi() void {
    if (kaldi_ready) return;
    const low = kaldiMel(20);
    const step = (kaldiMel(8000) - low) / (pitches + 1);
    for (0..pitches) |m| for (0..kaldi_bins) |k| {
        const mel = kaldiMel(@as(f64, @floatFromInt(k)) * 16_000 / kaldi_size);
        const left = low + @as(f64, @floatFromInt(m)) * step;
        kaldi_filters[m * kaldi_bins + k] = @floatCast(@max(0, @min((mel - left) / step, (left + 2 * step - mel) / step)));
    };
    kaldi_ready = true;
}
pub fn likenessCount(samples: usize) usize {
    return if (samples < kaldi_window) 0 else 1 + (samples - kaldi_window) / 160;
}
/// x at 16 kHz to rows of 80, less each pitch's mean over all of them.
pub fn likenessRows(pool: *Pool, x: []const f32, out: []f32) void {
    return kaldiRows(pool, x, .povey, out);
}
/// Kaldi's two ways to take a piece out of a sound.
pub const Window = enum { povey, hamming };
pub fn kaldiRows(pool: *Pool, x: []const f32, window: Window, out: []f32) void {
    const F = Fourier(kaldi_size);
    F.init();
    makeKaldi();
    const rows = out.len / pitches;
    std.debug.assert(rows == likenessCount(x.len));
    const Job = struct {
        x: []const f32,
        window: Window,
        out: []f32,
        pub fn run(j: *const @This(), row: usize) void {
            var y: [kaldi_size]f32 = @splat(0);
            const now = y[0..kaldi_window];
            @memcpy(now, j.x[row * 160 ..][0..kaldi_window]);
            var mean: f32 = 0;
            for (now) |v| mean += v;
            mean /= kaldi_window;
            for (now) |*v| v.* -= mean;
            // High ones louder; the first sample counts as its own forerunner.
            var i: usize = kaldi_window - 1;
            while (i > 0) : (i -= 1) now[i] -= 0.97 * now[i - 1];
            now[0] -= 0.97 * now[0];
            for (now, 0..) |*v, k| {
                const wave = @cos(tau * @as(f64, @floatFromInt(k)) / (kaldi_window - 1));
                v.* *= @floatCast(switch (j.window) {
                    .povey => std.math.pow(f64, 0.5 - 0.5 * wave, 0.85),
                    .hamming => 0.54 - 0.46 * wave,
                });
            }
            var p: [kaldi_bins]f32 = undefined;
            F.power(&y, &p);
            for (j.out[row * pitches ..][0..pitches], 0..) |*o, m| {
                var sum: f32 = 0;
                for (p, kaldi_filters[m * kaldi_bins ..][0..kaldi_bins]) |a, b| sum += a * b;
                o.* = @log(@max(sum, std.math.floatEps(f32)));
            }
        }
    };
    pool.each(rows, &Job{ .x = x, .window = window, .out = out });
    for (0..pitches) |m| {
        var sum: f64 = 0;
        for (0..rows) |r| sum += out[r * pitches + m];
        const mean: f32 = @floatCast(sum / @as(f64, @floatFromInt(rows)));
        for (0..rows) |r| out[r * pitches + m] -= mean;
    }
}

// ── For the vocoder: 16 samples, 4 apart ────────────────────────────────────

pub const short = 16;
pub const short_hop = 4;
pub const short_bins = short / 2 + 1;
/// cos and sin of 2 pi i / 16, and Hann's window.
const wheel = blk: {
    @setEvalBranchQuota(10_000);
    var t: [short][3]f32 = undefined;
    for (&t, 0..) |*x, i| {
        const angle = tau * @as(f64, @floatFromInt(i)) / short;
        x.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)), @floatCast(0.5 - 0.5 * @cos(angle)) };
    }
    break :blk t;
};
pub fn shortCount(samples: usize) usize {
    return samples / short_hop + 1;
}
/// Real parts, then imaginary ones, for each place 4 samples apart; the
/// sound is folded back at its ends.
pub fn shortRows(x: []const f32, out: []f32) void {
    for (0..shortCount(x.len)) |row| {
        var y: [short]f32 = undefined;
        for (&y, 0..) |*v, i| v.* = wheel[i][2] * x[folded(@as(i64, @intCast(row * short_hop + i)) - short / 2, x.len)];
        const to = out[row * 2 * short_bins ..][0 .. 2 * short_bins];
        for (0..short_bins) |k| {
            var re: f32 = 0;
            var im: f32 = 0;
            for (y, 0..) |v, i| {
                re += v * wheel[(i * k) % short][0];
                im -= v * wheel[(i * k) % short][1];
            }
            to[k] = re;
            to[short_bins + k] = im;
        }
    }
}
/// And back, from rows of the logarithm of the size and of the phase as the
/// vocoder gives them; sample 0 lies in the middle of the first row.
pub fn shortSound(rows: []const f32, out: []f32) void {
    const n = rows.len / (2 * short_bins);
    @memset(out, 0);
    for (0..n) |row| {
        const from = rows[row * 2 * short_bins ..][0 .. 2 * short_bins];
        var re: [short_bins]f32 = undefined;
        var im: [short_bins]f32 = undefined;
        for (&re, &im, from[0..short_bins], from[short_bins..]) |*a, *b, m, p| {
            const loud = @min(@exp(m), 100);
            const angle = @sin(p);
            a.* = loud * @cos(angle);
            b.* = loud * @sin(angle);
        }
        for (0..short) |i| {
            const to = row * short_hop + i;
            if (to < short / 2 or to - short / 2 >= out.len) continue;
            var y = re[0] + (if (i % 2 == 0) re[short / 2] else -re[short / 2]);
            for (1..short / 2) |k| y += 2 * (re[k] * wheel[(i * k) % short][0] - im[k] * wheel[(i * k) % short][1]);
            out[to - short / 2] += y / short * wheel[i][2];
        }
    }
    // The windows' squares over a place, fewer of them at the ends.
    for (out, short / 2..) |*x, place| {
        var sum: f32 = 0;
        const row = place / short_hop;
        for (0..short / short_hop) |back| {
            if (back > row or row - back >= n) continue;
            const w = wheel[place - (row - back) * short_hop][2];
            sum += w * w;
        }
        x.* = std.math.clamp(x.* / sum, -0.99, 0.99);
    }
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const noise = @import("image_gen").schedule.noise;

test "voices: the transform is the plain sum, for each size used" {
    inline for (.{ listener_size, kaldi_size, size }) |n| {
        const F = Fourier(n);
        F.init();
        const S = struct {
            var x: [n]f32 = undefined;
            var got: [n / 2 + 1]f32 = undefined;
        };
        noise(n, &S.x);
        F.power(&S.x, &S.got);
        for ([_]usize{ 0, 1, 7, n / 3, n / 2 }) |k| {
            var re: f64 = 0;
            var im: f64 = 0;
            for (S.x, 0..) |v, i| {
                const angle = tau * @as(f64, @floatFromInt((i * k) % n)) / n;
                re += v * @cos(angle);
                im += v * @sin(angle);
            }
            try testing.expectApproxEqRel(re * re + im * im, S.got[k], 1e-3);
        }
    }
}

test "voices: short transforms there and back" {
    const n = 480;
    var x: [n]f32 = undefined;
    noise(9, &x);
    for (&x) |*v| v.* *= 0.1;
    var rows: [(n / short_hop + 1) * 2 * short_bins]f32 = undefined;
    shortRows(&x, &rows);
    // The way back reads a logarithm and a phase whose sine is the angle, so
    // only angles up to 1 can be said: a cosine in the middle of the window.
    var tone: [n]f32 = undefined;
    for (0..n / short_hop + 1) |r| {
        const to = rows[r * 2 * short_bins ..][0 .. 2 * short_bins];
        @memset(to[0..short_bins], -30);
        @memset(to[short_bins..], 0);
        // 8 / (its share of a window's sum) of the constant part
        to[0] = @log(@as(f32, 4));
    }
    shortSound(&rows, &tone);
    // Sum over the windows w * 4 / 16, over the sum of w^2 = 1.5, sum of w = 2.
    for (tone[16 .. n - 16]) |v| try testing.expectApproxEqAbs(@as(f32, 4.0 / 16.0 * 2.0 / 1.5), v, 1e-4);
    // And a constant sound has only the first two bins.
    @memset(&x, 1);
    shortRows(&x, &rows);
    const middle = rows[20 * 2 * short_bins ..][0..short_bins];
    try testing.expectApproxEqAbs(@as(f32, 8), middle[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 4), @abs(middle[1]), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), middle[3], 1e-4);
}

test "voices: places outside fold back" {
    const t = testing;
    try t.expectEqual(@as(usize, 3), folded(-3, 10));
    try t.expectEqual(@as(usize, 0), folded(0, 10));
    try t.expectEqual(@as(usize, 8), folded(10, 10));
    try t.expectEqual(@as(usize, 9), folded(9, 10));
    // The scale is even below 1000 Hz and goes back.
    try t.expectApproxEqAbs(@as(f64, 15), slaney(1000), 1e-9);
    try t.expectApproxEqAbs(@as(f64, 4321), slaneyHz(slaney(4321)), 1e-6);
}
