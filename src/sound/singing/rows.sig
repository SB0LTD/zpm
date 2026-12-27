//! Sound to rows of loudness by pitch, for the three that read a singer: the
//! one that finds the pitch, the one that hears the words, and the painter.
//!
//! Settings after SoulX-Singer (Apache-2.0, Soul-AILab: mel_transform.py,
//! f0_extraction.py), RMVPE (Apache-2.0, github.com/Dream-High/RMVPE) and
//! transformers' WhisperFeatureExtractor (Apache-2.0); the filters after
//! librosa's `filters.mel` (ISC License). Written anew here.
const std = @import("std");
const ears = @import("../voices/ears.sig");
const Pool = @import("task_pool").Pool;

/// A row of samples `size` long for each `hop`, which begins `lead` samples
/// before its place; how its waves become `bands` numbers.
const Lay = struct {
    size: usize,
    hop: usize,
    lead: usize,
    bands: usize,
    curve: enum { power_ten, length, soft_length },

    fn bins(l: Lay) usize {
        return l.size / 2 + 1;
    }
};
/// 100 rows a second of 16 kHz.
const tone: Lay = .{ .size = 1024, .hop = 160, .lead = 512, .bands = 128, .curve = .length };
const word: Lay = .{ .size = 400, .hop = 160, .lead = 200, .bands = 80, .curve = .power_ten };
/// 50 rows a second of 24 kHz.
const paint: Lay = .{ .size = 1920, .hop = 480, .lead = 720, .bands = 128, .curve = .soft_length };

pub const tone_bands = tone.bands;
pub const word_bands = word.bands;
pub const paint_bands = paint.bands;
pub const paint_hop = paint.hop;
pub const paint_filters = paint.bands * paint.bins();

fn make(comptime l: Lay, pool: *Pool, x: []const f32, first: usize, filters: *const [l.bands * l.bins()]f32, out: []f32) void {
    const F = ears.Fourier(l.size);
    F.init();
    std.debug.assert(x.len != 0 and out.len % l.bands == 0);
    const Job = struct {
        x: []const f32,
        first: usize,
        filters: *const [l.bands * l.bins()]f32,
        out: []f32,
        pub fn run(j: *const @This(), row: usize) void {
            var y: [l.size]f32 = undefined;
            const from = @as(i64, @intCast((j.first + row) * l.hop)) - @as(i64, l.lead);
            for (&y, F.hann, 0..) |*v, w, i| v.* = w * j.x[ears.folded(from + @as(i64, @intCast(i)), j.x.len)];
            var p: [l.bins()]f32 = undefined;
            F.power(&y, &p);
            if (l.curve != .power_ten) for (&p) |*v| {
                v.* = @sqrt(v.* + if (l.curve == .soft_length) 1e-9 else 0);
            };
            for (j.out[row * l.bands ..][0..l.bands], 0..) |*o, m| {
                var sum: f32 = 0;
                for (p, j.filters[m * p.len ..][0..p.len]) |a, b| sum += a * b;
                o.* = if (l.curve == .power_ten) std.math.log10(@max(sum, 1e-10)) else @log(@max(sum, 1e-5));
            }
        }
    };
    pool.each(out.len / l.bands, &Job{ .x = x, .first = first, .filters = filters, .out = out });
}

/// Triangles between places that are evenly spread on a scale of pitch, each
/// with the same area.
fn fill(comptime l: Lay, rate: f64, edges: *const [l.bands + 2]f64, out: *[l.bands * l.bins()]f32) void {
    for (0..l.bands) |m| for (0..l.bins()) |k| {
        const hz = @as(f64, @floatFromInt(k)) * rate / @as(f64, @floatFromInt(l.size));
        const up = (hz - edges[m]) / (edges[m + 1] - edges[m]);
        const down = (edges[m + 2] - hz) / (edges[m + 2] - edges[m + 1]);
        out[m * l.bins() + k] = @floatCast(@max(0, @min(up, down)) * 2 / (edges[m + 2] - edges[m]));
    };
}

pub fn toneCount(samples: usize) usize {
    return samples / tone.hop + 1;
}
/// Rows `first` and on, as many as `out` holds; those behind the last are
/// not asked for.
pub fn tones(pool: *Pool, x: []const f32, first: usize, out: []f32) void {
    const S = struct {
        var filters: [tone.bands * tone.bins()]f32 = undefined;
        var known = false;
        fn mel(hz: f64) f64 {
            return 2595 * std.math.log10(1 + hz / 700);
        }
    };
    if (!S.known) {
        const low = S.mel(30);
        const high = S.mel(8000);
        var edges: [tone.bands + 2]f64 = undefined;
        for (&edges, 0..) |*e, i| e.* = 700 * (std.math.pow(f64, 10, (low + (high - low) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(tone.bands + 1))) / 2595) - 1);
        fill(tone, 16_000, &edges, &S.filters);
        S.known = true;
    }
    make(tone, pool, x, first, &S.filters, out);
}

pub fn wordCount(samples: usize) usize {
    return samples / word.hop;
}
/// All rows, set against the loudest place of them.
pub fn words(pool: *Pool, x: []const f32, out: []f32) void {
    const S = struct {
        var filters: [word.bands * word.bins()]f32 = undefined;
        var known = false;
    };
    if (!S.known) {
        const high = ears.slaney(8000);
        var edges: [word.bands + 2]f64 = undefined;
        for (&edges, 0..) |*e, i| e.* = ears.slaneyHz(high * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(word.bands + 1)));
        fill(word, 16_000, &edges, &S.filters);
        S.known = true;
    }
    make(word, pool, x, 0, &S.filters, out);
    var most: f32 = -10;
    for (out) |v| most = @max(most, v);
    ears.listenerScale(out, most);
}

pub fn paintCount(samples: usize) usize {
    return samples / paint.hop;
}
/// All rows, as the painter was taught to read them. The filters stand in
/// its file.
pub fn paints(pool: *Pool, x: []const f32, filters: *const [paint_filters]f32, out: []f32) void {
    make(paint, pool, x, 0, filters, out);
    const by: f32 = 1.0 / @sqrt(8.14);
    for (out) |*v| v.* = (v.* + 4.92) * by;
}

test "singing: a tone is loudest in the band that holds it, and rows can be asked for apart" {
    const t = std.testing;
    const S = struct {
        var pool: Pool = .{};
        var x: [16_000]f32 = undefined;
        var all: [101 * tone.bands]f32 = undefined;
        var some: [3 * tone.bands]f32 = undefined;
        var said: [100 * word.bands]f32 = undefined;
    };
    for (&S.x, 0..) |*v, i| v.* = 0.5 * @sin(std.math.tau * 1000 * @as(f32, @floatFromInt(i % 16)) / 16_000);
    try t.expectEqual(@as(usize, 101), toneCount(S.x.len));
    tones(&S.pool, &S.x, 0, &S.all);
    tones(&S.pool, &S.x, 50, &S.some);
    try t.expectEqualSlices(f32, S.all[50 * tone.bands ..][0..S.some.len], &S.some);
    // 1000 Hz are 999.99 of this scale, 30 Hz 47.3 and 8000 Hz 2840.0: the
    // bands lie 21.65 apart, the first in the middle of the second edge.
    try t.expectEqual(@as(usize, 43), std.mem.findMax(f32, S.some[0..tone.bands]));
    words(&S.pool, &S.x, &S.said);
    var most: f32 = -9;
    for (S.said) |v| most = @max(most, v);
    // Slaney's scale: 1000 Hz are 15 of 45.25, 0.5587 apart: edge 26.85.
    const middle = S.said[50 * word.bands ..][0..word.bands];
    const band = std.mem.findMax(f32, middle);
    try t.expect(band == 25 or band == 26);
    for (S.said) |v| try t.expect(v >= most - 2 - 1e-6);
}
