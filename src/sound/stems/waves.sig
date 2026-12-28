//! Sound to a picture of its waves and back, on this processor: left and
//! right at once, in windows of 2048 samples, as torch.stft and torch.istft
//! make them (centred, folded back at the ends, not normalized); and the
//! bands that the two networks cut such a picture into.
const std = @import("std");
const Pool = @import("task_pool").Pool;

pub const size = 2048;
pub const bins = size / 2 + 1;
const steps = std.math.log2_int(usize, size);
const Complex = [2]f32;
/// A row of the picture: for each of its waves left and right, each as a
/// real and an imaginary part. The networks read it in this order.
pub const Row = [bins][4]f32;

var turns: [size / 2]Complex = undefined;
/// Hann's window, of which the end is the next one's beginning.
var hann: [size]f32 = undefined;
var places: [size]u16 = undefined;
var made = false;

/// Before anything else here.
pub fn init() void {
    if (made) return;
    for (&turns, 0..) |*t, k| {
        const angle = std.math.tau * @as(f64, @floatFromInt(k)) / size;
        t.* = .{ @floatCast(@cos(angle)), @floatCast(-@sin(angle)) };
    }
    for (&hann, &places, 0..) |*w, *p, k| {
        w.* = @floatCast(0.5 - 0.5 * @cos(std.math.tau * @as(f64, @floatFromInt(k)) / size));
        p.* = @intCast(@bitReverse(@as(u32, @intCast(k))) >> (32 - steps));
    }
    made = true;
}

/// The discrete Fourier transform by halves (Cooley and Tukey 1965). `y`
/// comes with its values at `places`. `back`: the inverse, times `size`.
fn transform(y: *[size]Complex, comptime back: bool) void {
    var half: usize = 1;
    while (half < size) : (half *= 2) {
        const step = size / 2 / half;
        var from: usize = 0;
        while (from < size) : (from += 2 * half) {
            for (0..half) |k| {
                const t = turns[k * step];
                const im = if (back) -t[1] else t[1];
                const a = y[from + k];
                const b = y[from + half + k];
                const v: Complex = .{ b[0] * t[0] - b[1] * im, b[0] * im + b[1] * t[0] };
                y[from + k] = .{ a[0] + v[0], a[1] + v[1] };
                y[from + half + k] = .{ a[0] - v[0], a[1] - v[1] };
            }
        }
    }
}
/// Left as the real part, right as the imaginary one: with x real, the
/// transform at -k is the conjugate of that at k, which tells them apart.
fn there(y: *[size]Complex, out: *Row) void {
    transform(y, false);
    for (out, 0..) |*o, k| {
        const a = y[k];
        const b = y[(size - k) % size];
        o.* = .{ (a[0] + b[0]) / 2, (a[1] - b[1]) / 2, (a[1] + b[1]) / 2, (b[0] - a[0]) / 2 };
    }
}
fn andBack(row: *const Row, y: *[size]Complex) void {
    for (row, 0..) |v, k| {
        // (a real sound has no imaginary part at both ends)
        const end = k == 0 or k == size / 2;
        const l: Complex = .{ v[0], if (end) 0 else v[1] };
        const r: Complex = .{ v[2], if (end) 0 else v[3] };
        y[places[k]] = .{ l[0] - r[1], l[1] + r[0] };
        if (!end) y[places[size - k]] = .{ l[0] + r[1], r[0] - l[1] };
    }
    transform(y, true);
}

/// Index of the sample that a place outside lies on when the sound is folded
/// back at its ends, which are not doubled.
pub fn folded(i: i64, n: usize) usize {
    const last: i64 = @intCast(n - 1);
    if (last == 0) return 0;
    const k = @mod(i, 2 * last);
    return @intCast(if (k > last) 2 * last - k else k);
}

pub fn rowsOf(samples: usize, hop: usize) usize {
    return 1 + samples / hop;
}
/// Row t lies around sample t * hop.
pub fn forward(pool: *Pool, sound: [2][]const f32, hop: usize, out: []Row) void {
    const Job = struct {
        sound: [2][]const f32,
        hop: usize,
        out: []Row,
        pub fn run(j: *const @This(), t: usize) void {
            var y: [size]Complex = undefined;
            const from = @as(i64, @intCast(t * j.hop)) - size / 2;
            for (hann, places, 0..) |w, p, i| {
                const at = folded(from + @as(i64, @intCast(i)), j.sound[0].len);
                y[p] = .{ w * j.sound[0][at], w * j.sound[1][at] };
            }
            there(&y, &j.out[t]);
        }
    };
    std.debug.assert(sound[0].len == sound[1].len and out.len == rowsOf(sound[0].len, hop));
    pool.each(out.len, &Job{ .sound = sound, .hop = hop, .out = out });
}

/// Rows made at a time on the way back.
const together = 64;
var frames: [together][size]Complex = undefined;

/// 1 / the sum of the squared windows that lie over each sample.
pub fn evener(rows: usize, hop: usize, out: []f32) void {
    @memset(out, 0);
    for (0..rows) |t| for (hann, 0..) |w, i| {
        const at = t * hop + i;
        if (at >= size / 2 and at - size / 2 < out.len) out[at - size / 2] += w * w;
    };
    for (out) |*x| x.* = if (x.* > 1e-11) 1 / x.* else 0;
}
/// `source.row(t, *Row)` gives the rows, from several threads at once;
/// `even` is what `evener` made.
pub fn backward(pool: *Pool, source: anytype, rows: usize, hop: usize, even: []const f32, out: [2][]f32) void {
    const Job = struct {
        source: @TypeOf(source),
        first: usize,
        pub fn run(j: *const @This(), i: usize) void {
            var row: Row = undefined;
            j.source.row(j.first + i, &row);
            andBack(&row, &frames[i]);
        }
    };
    for (out) |x| {
        std.debug.assert(x.len == even.len);
        @memset(x, 0);
    }
    var first: usize = 0;
    while (first < rows) : (first += together) {
        const n: usize = @min(@as(usize, together), rows - first);
        pool.each(n, &Job{ .source = source, .first = first });
        for (frames[0..n], first..) |*y, t| {
            const start = t * hop;
            const skip = (size / 2) -| start;
            const to: usize = @min(@as(usize, size), even.len + size / 2 -| start);
            if (skip >= to) continue;
            for (y[skip..to], hann[skip..to], start + skip - size / 2..) |v, w, at| {
                out[0][at] += v[0] * w;
                out[1][at] += v[1] * w;
            }
        }
    }
    for (even, 0..) |e, i| {
        out[0][i] *= e / size;
        out[1][i] *= e / size;
    }
}

// ── Bands ───────────────────────────────────────────────────────────────────

pub const max_bands = 64;
pub const Band = struct {
    /// Its first wave, and how many.
    first: usize = 0,
    count: usize = 0,
    /// Values of the bands before it in a row; and with each band's values
    /// made a multiple of `even_to`, which the card's products want.
    at: usize = 0,
    wide_at: usize = 0,

    pub const even_to = 16;
    pub fn values(b: Band) usize {
        return 4 * b.count;
    }
    pub fn wide(b: Band) usize {
        return std.mem.alignForward(usize, 4 * b.count, even_to);
    }
};
pub const Bands = struct {
    list: [max_bands]Band = undefined,
    n: usize = 0,

    fn add(b: *Bands, first: usize, count: usize) void {
        b.list[b.n] = .{ .first = first, .count = count, .at = b.values(), .wide_at = b.wide() };
        b.n += 1;
    }
    pub fn slice(b: *const Bands) []const Band {
        return b.list[0..b.n];
    }
    pub fn values(b: *const Bands) usize {
        return if (b.n == 0) 0 else b.list[b.n - 1].at + b.list[b.n - 1].values();
    }
    pub fn wide(b: *const Bands) usize {
        return if (b.n == 0) 0 else b.list[b.n - 1].wide_at + b.list[b.n - 1].wide();
    }
};

/// Side by side, narrow ones below ("Music Source Separation with Band-Split
/// RoPE Transformer", 2309.02612; the widths are those of the second model's
/// own configuration).
pub fn sideBySide() Bands {
    var b: Bands = .{};
    var first: usize = 0;
    for ([_][2]usize{ .{ 24, 2 }, .{ 12, 4 }, .{ 8, 12 }, .{ 8, 24 }, .{ 8, 48 }, .{ 1, 128 }, .{ 1, 129 } }) |x| for (0..x[0]) |_| {
        b.add(first, x[1]);
        first += x[1];
    };
    std.debug.assert(first == bins);
    return b;
}
/// Sixty that overlap, even on Slaney's scale of pitch, as librosa's
/// `filters.mel` lays them ("Mel-Band RoFormer", 2310.01809). Each has the
/// waves strictly between the middles of its neighbours; the lowest wave and
/// the highest belong to the first and the last band.
pub fn overlapping() Bands {
    const n = 60;
    const rate = 44_100;
    var edges: [n + 2]f64 = undefined;
    const top = 15 + @log(@as(f64, rate / 2) / 1000) * 27 / @log(6.4);
    for (&edges, 0..) |*e, i| {
        const mel = top * @as(f64, @floatFromInt(i)) / (n + 1);
        e.* = if (mel < 15) mel * 200 / 3 else 1000 * @exp((mel - 15) * @log(6.4) / 27);
    }
    var b: Bands = .{};
    for (0..n) |i| {
        var first: usize = bins;
        var end: usize = 0;
        for (0..bins) |k| {
            const hz = @as(f64, @floatFromInt(k)) * rate / size;
            if (!((hz > edges[i] and hz < edges[i + 2]) or (i == 0 and k == 0) or (i == n - 1 and k == bins - 1))) continue;
            first = @min(first, k);
            end = k + 1;
        }
        b.add(first, end - first);
    }
    return b;
}

// ── Tests ───────────────────────────────────────────────────────────────────

const t_ = std.testing;
const Test = struct {
    var pool: Pool = .{};
    const n = 6000;
    var sound: [2][n]f32 = undefined;
    var again: [2][n]f32 = undefined;
    var even: [n]f32 = undefined;
    var rows: [n / 441 + 1]Row = undefined;
    const Rows = struct {
        pub fn row(_: @This(), t: usize, out: *Row) void {
            out.* = rows[t];
        }
    };
    fn fill() void {
        init();
        var random: std.Random.DefaultPrng = .init(3);
        for (&sound) |*x| for (x) |*v| {
            v.* = random.random().float(f32) * 2 - 1;
        };
    }
};

test "stems: the waves of a window, by hand" {
    Test.fill();
    forward(&Test.pool, .{ &Test.sound[0], &Test.sound[1] }, 441, &Test.rows);
    for ([_]usize{ 0, 5, 13 }) |t| for ([_]usize{ 0, 1, 77, 1024 }) |k| for (0..2) |ear| {
        var sum: [2]f64 = .{ 0, 0 };
        for (0..size) |i| {
            const at = folded(@as(i64, @intCast(t * 441 + i)) - size / 2, Test.n);
            const angle = std.math.tau * @as(f64, @floatFromInt((i * k) % size)) / size;
            const v = @as(f64, hann[i]) * Test.sound[ear][at];
            sum[0] += v * @cos(angle);
            sum[1] -= v * @sin(angle);
        }
        for (sum, 0..) |x, part| try t_.expectApproxEqAbs(@as(f32, @floatCast(x)), Test.rows[t][k][2 * ear + part], 1e-3);
    };
}

test "stems: a sound comes back from its waves" {
    Test.fill();
    for ([_]usize{ 441, 512 }) |hop| {
        const n = rowsOf(Test.n, hop);
        forward(&Test.pool, .{ &Test.sound[0], &Test.sound[1] }, hop, Test.rows[0..n]);
        evener(n, hop, &Test.even);
        backward(&Test.pool, Test.Rows{}, n, hop, &Test.even, .{ &Test.again[0], &Test.again[1] });
        for (Test.sound, Test.again) |x, y| for (x, y) |a, b| try t_.expectApproxEqAbs(a, b, 1e-3);
    }
}

test "stems: the bands are those of the models' files" {
    const a = overlapping();
    // The sizes of band_split.to_features.N.0.gamma in the first model, by 4.
    const want = [_]usize{ 7, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 7, 7, 7, 9, 9, 9, 10, 10, 11, 13, 13, 13, 15, 16, 17, 19, 20, 20, 22, 24, 26, 28, 29, 31, 33, 36, 39, 41, 44, 47, 50, 54, 57, 61, 66, 71, 76, 80, 86, 93, 99, 105, 113, 122, 130 };
    try t_.expectEqual(want.len, a.n);
    for (want, a.slice()) |x, b| try t_.expectEqual(x, b.count);
    try t_.expectEqual(@as(usize, 4 * 1979), a.values());
    try t_.expectEqual(@as(usize, 895), a.list[59].first);
    const b = sideBySide();
    try t_.expectEqual(@as(usize, 62), b.n);
    try t_.expectEqual(@as(usize, 4 * bins), b.values());
}
