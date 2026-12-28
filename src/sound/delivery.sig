//! Work on finished sound without a network: speed at the same pitch, pitch
//! at the same speed, joins that do not click. One channel, f32.
//!
//! Speed: pieces of 40 ms are laid over each other by 10 ms, each taken where
//! it goes on best from the one before ("Waveform similarity overlap-add",
//! Verhelst and Hermans 1993). Pitch: the speed is changed the other way and
//! the result read faster or slower.
const std = @import("std");

pub const max_rate = 48_000;

/// Samples `alter` gives.
pub fn length(samples: usize, speed: f64) usize {
    return @intFromFloat(@round(@as(f64, @floatFromInt(samples)) / speed));
}

/// `speed` 2: twice as fast. `pitch` 2: an octave higher. Returns
/// out[0..length(in.len, speed)].
pub fn alter(in: []const f32, rate: u32, speed: f64, pitch: f64, out: []f32) []f32 {
    const n = length(in.len, speed);
    if (speed == 1 and pitch == 1) {
        @memcpy(out[0..n], in);
        return out[0..n];
    }
    var s: Stretch = .init(in, rate, speed / pitch);
    // Read between two samples, which come one after the other.
    var a = s.next();
    var b = s.next();
    var at: f64 = 0;
    for (out[0..n]) |*x| {
        while (at >= 1) : (at -= 1) {
            a = b;
            b = s.next();
        }
        x.* = a + (b - a) * @as(f32, @floatCast(at));
        at += pitch;
    }
    return out[0..n];
}

const Stretch = struct {
    in: []const f32,
    factor: f64,
    step: usize,
    lap: usize,
    reach: usize,
    /// Where the next piece is from, ideally.
    ideal: f64 = 0,
    /// Where the piece that is read now is from.
    from: usize = 0,
    /// Where the one before would go on.
    tail: ?usize = null,
    i: usize = 0,

    fn init(in: []const f32, rate: u32, factor: f64) Stretch {
        const r: usize = @min(rate, max_rate);
        var s: Stretch = .{ .in = in, .factor = factor, .step = r * 3 / 100, .lap = r / 100, .reach = r / 66 };
        s.ideal = @as(f64, @floatFromInt(s.step)) * factor;
        return s;
    }
    fn at(s: *const Stretch, i: usize) f32 {
        return if (i < s.in.len) s.in[i] else 0;
    }
    fn next(s: *Stretch) f32 {
        if (s.i == s.step) {
            s.tail = s.from + s.step;
            s.from = s.best(s.tail.?);
            s.ideal += @as(f64, @floatFromInt(s.step)) * s.factor;
            s.i = 0;
        }
        defer s.i += 1;
        const x = s.at(s.from + s.i);
        const tail = s.tail orelse return x;
        if (s.i >= s.lap) return x;
        const k = (@as(f32, @floatFromInt(s.i)) + 0.5) / @as(f32, @floatFromInt(s.lap));
        return s.at(tail + s.i) * (1 - k) + x * k;
    }
    /// The place near the ideal one that is most like what would follow.
    fn best(s: *const Stretch, tail: usize) usize {
        const middle: usize = @intFromFloat(@round(@max(0, s.ideal)));
        const first = middle -| s.reach;
        var place = middle;
        var most: f32 = -std.math.floatMax(f32);
        // Every fourth place first, then the ones beside the best.
        for ([_]struct { usize, usize, usize }{ .{ first, middle + s.reach, 4 }, .{ 0, 0, 1 } }, 0..) |way, round| {
            var p = if (round == 0) way[0] else place -| 3;
            const last = if (round == 0) way[1] else place + 3;
            while (p <= last) : (p += way[2]) {
                var both: f32 = 0;
                var own: f32 = 1e-6;
                var i: usize = 0;
                while (i < s.lap) : (i += 2) {
                    const y = s.at(p + i);
                    both += y * s.at(tail + i);
                    own += y * y;
                }
                const like = both / @sqrt(own);
                if (like > most) {
                    most = like;
                    place = p;
                }
            }
        }
        return place;
    }
};

/// Puts `next` behind out[0..n], over its last `lap` samples. Returns the
/// new length.
pub fn join(out: []f32, n: usize, next: []const f32, lap_wanted: usize) usize {
    const lap = @min(lap_wanted, n, next.len);
    for (out[n - lap .. n], next[0..lap], 0..) |*x, y, i| {
        const k = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(lap));
        // As loud in the middle, for sounds that have nothing in common.
        x.* = x.* * @sqrt(1 - k) + y * @sqrt(k);
    }
    @memcpy(out[n..][0 .. next.len - lap], next[lap..]);
    return n + next.len - lap;
}

/// Quieter towards an end.
pub fn fadeIn(x: []f32) void {
    for (x, 0..) |*v, i| v.* *= (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(x.len));
}
pub fn fadeOut(x: []f32) void {
    for (x, 0..) |*v, i| v.* *= (@as(f32, @floatFromInt(x.len - i)) - 0.5) / @as(f32, @floatFromInt(x.len));
}

/// Without the silence at both ends, but for `keep` samples of it. Silence is
/// what stays 45 dB below the loudest place.
pub fn trim(x: []const f32, keep: usize) []const f32 {
    var most: f32 = 0;
    for (x) |v| most = @max(most, @abs(v));
    if (most < 1e-4) return x[0..0];
    const quiet = most * 0.0056;
    var from: usize = 0;
    while (@abs(x[from]) <= quiet) from += 1;
    var to = x.len;
    while (@abs(x[to - 1]) <= quiet) to -= 1;
    return x[from -| keep..@min(x.len, to + keep)];
}
/// The mean loudness of the parts that are not silent.
pub fn loudness(x: []const f32) f32 {
    var most: f32 = 0;
    for (x) |v| most = @max(most, @abs(v));
    var sum: f64 = 0;
    var n: f64 = 0;
    for (x) |v| if (@abs(v) > most * 0.02) {
        sum += @as(f64, v) * v;
        n += 1;
    };
    return if (n == 0) 0 else @floatCast(@sqrt(sum / n));
}

const reach = 16;
const max_phases = 512;
const max_taps = 256;
pub fn raisedLength(frames: usize, from: u32, to: u32) usize {
    return @intCast((@as(u64, frames) * to + from - 1) / from);
}
/// A sound with another number of samples a second, by a windowed sinc.
/// `source.at(i)` gives a sample for any i, silence outside. Rates between
/// 4,000 and 384,000; out[0..raisedLength(frames, from, to)] is filled.
pub fn atRate(source: anytype, frames: usize, from: u32, to: u32, out: []f32) []f32 {
    const Static = struct {
        var change: Change = undefined;
    };
    const all = out[0..raisedLength(frames, from, to)];
    Static.change.init(from, to);
    Static.change.fill(source, 0, all);
    return all;
}
/// The same for any part of the result, so that a long sound never has to be
/// in memory as a whole. Keep it static: half a megabyte.
pub const Change = struct {
    table: [max_phases * max_taps]f32,
    taps: usize,
    /// Rows of the table.
    kept: u64,
    phases: u64,
    step: u64,

    pub fn init(self: *Change, from: u32, to: u32) void {
        const common = std.math.gcd(from, to);
        self.phases = to / common;
        self.step = from / common;
        if (from == to) return;
        // Going down, the filter is wider by the same factor.
        const stretch = @max(1, @as(f64, @floatFromInt(from)) / @as(f64, @floatFromInt(to)));
        const taps: usize = @min(max_taps, 2 * @as(usize, @intFromFloat(@ceil(reach * stretch))));
        const kept: usize = @intCast(@min(self.phases, max_phases));
        self.taps = taps;
        self.kept = kept;
        const half: f64 = @floatFromInt(taps / 2);
        const cut = 0.95 / stretch;
        for (0..kept) |p| {
            const row = self.table[p * taps ..][0..taps];
            var sum: f64 = 0;
            for (row, 0..) |*w, i| {
                const x = @as(f64, @floatFromInt(i)) - (half - 1) - @as(f64, @floatFromInt(p)) / @as(f64, @floatFromInt(kept));
                const angle = std.math.pi * x / half;
                // A Blackman window.
                const bend = if (@abs(x) >= half) 0 else 0.42 + 0.5 * @cos(angle) + 0.08 * @cos(2 * angle);
                const y = std.math.pi * cut * x;
                const v = bend * (if (@abs(y) < 1e-9) 1 else @sin(y) / y);
                w.* = @floatCast(v);
                sum += v;
            }
            for (row) |*w| w.* = @floatCast(w.* / sum);
        }
    }
    /// Samples `start` on of the result.
    pub fn fill(self: *const Change, source: anytype, start: u64, out: []f32) void {
        if (self.phases == self.step) {
            for (out, 0..) |*x, i| x.* = source.at(@intCast(start + i));
            return;
        }
        for (out, 0..) |*x, i| {
            const place = (start + i) * self.step;
            const first = @as(i64, @intCast(place / self.phases)) - @as(i64, @intCast(self.taps / 2)) + 1;
            const phase: usize = @intCast((place % self.phases) * self.kept / self.phases);
            var sum: f32 = 0;
            for (self.table[phase * self.taps ..][0..self.taps], 0..) |w, k| sum += w * source.at(first + @as(i64, @intCast(k)));
            x.* = sum;
        }
    }
};

fn tone(out: []f32, hz: f32, rate: f32) void {
    for (out, 0..) |*x, i| x.* = @sin(@as(f32, @floatFromInt(i)) * hz * std.math.tau / rate);
}
/// How often the sound goes up through zero in a second.
fn pitchOf(x: []const f32, rate: f32) f32 {
    var n: f32 = 0;
    for (x[1..], x[0 .. x.len - 1]) |b, a| n += @floatFromInt(@intFromBool(a < 0 and b >= 0));
    return n * rate / @as(f32, @floatFromInt(x.len));
}

test "delivery: speed leaves the pitch, pitch the speed" {
    const t = std.testing;
    const S = struct {
        var in: [48_000]f32 = undefined;
        var out: [96_000]f32 = undefined;
    };
    tone(&S.in, 200, 48_000);
    const slow = alter(&S.in, 48_000, 0.5, 1, &S.out);
    try t.expectEqual(@as(usize, 96_000), slow.len);
    try t.expectApproxEqAbs(@as(f32, 200), pitchOf(slow[0..90_000], 48_000), 4);
    // No jumps: a tone of 200 Hz moves at most 0.027 a sample.
    for (slow[1..90_000], slow[0..89_999]) |b, a| try t.expect(@abs(b - a) < 0.05);
    const high = alter(&S.in, 48_000, 1, 1.5, &S.out);
    try t.expectEqual(@as(usize, 48_000), high.len);
    try t.expectApproxEqAbs(@as(f32, 300), pitchOf(high[0..44_000], 48_000), 6);
}

test "delivery: a join is as long as both less the lap" {
    const t = std.testing;
    var out: [20]f32 = @splat(1);
    const next: [8]f32 = @splat(0);
    try t.expectEqual(@as(usize, 14), join(&out, 10, &next, 4));
    try t.expectEqual(@as(f32, 1), out[5]);
    try t.expectApproxEqAbs(@sqrt(@as(f32, 0.875)), out[6], 1e-6);
    try t.expectEqual(@as(f32, 0), out[10]);
}

test "delivery: another rate keeps a tone where it was" {
    const t = std.testing;
    const Tone = struct {
        rate: f64,
        pub fn at(x: @This(), i: i64) f32 {
            return if (i < 0) 0 else @floatCast(@sin(@as(f64, @floatFromInt(i)) * 440 * std.math.tau / x.rate));
        }
    };
    const S = struct {
        var out: [5000]f32 = undefined;
    };
    for ([_]u32{ 16_000, 44_100, 48_000, 96_000 }) |rate| {
        const n = raisedLength(rate / 10, rate, 48_000);
        try t.expectEqual(@as(usize, 4800), n);
        const got = atRate(Tone{ .rate = @floatFromInt(rate) }, rate / 10, rate, 48_000, &S.out);
        for (got[200..4000], 200..) |x, i| try t.expectApproxEqAbs(@as(f32, @floatCast(@sin(@as(f64, @floatFromInt(i)) * 440 * std.math.tau / 48_000))), x, 2e-3);
    }
}

test "delivery: another rate part by part is the same as at once" {
    const t = std.testing;
    const Saw = struct {
        pub fn at(_: @This(), i: i64) f32 {
            return if (i < 0 or i >= 3000) 0 else @as(f32, @floatFromInt(@mod(i * 37, 101))) / 101;
        }
    };
    const S = struct {
        var whole: [4000]f32 = undefined;
        var part: [4000]f32 = undefined;
        var change: Change = undefined;
    };
    for ([_]u32{ 44_100, 48_000, 96_000 }) |from| {
        const all = atRate(Saw{}, 3000, from, 44_100, &S.whole);
        S.change.init(from, 44_100);
        var at: usize = 0;
        while (at < all.len) : (at += 701) {
            const n = @min(@as(usize, 701), all.len - at);
            S.change.fill(Saw{}, at, S.part[at..][0..n]);
        }
        try t.expectEqualSlices(f32, all, S.part[0..all.len]);
    }
}

test "delivery: silence at the ends goes" {
    const t = std.testing;
    var x: [100]f32 = @splat(0.0001);
    x[40] = 0.5;
    x[59] = -0.4;
    try t.expectEqual(@as(usize, 24), trim(&x, 2).len);
    try t.expectEqual(@as(f32, 0.5), trim(&x, 0)[0]);
    const none: [8]f32 = @splat(0);
    try t.expectEqual(@as(usize, 0), trim(&none, 2).len);
    try t.expectApproxEqAbs(@as(f32, 0.4527693), loudness(&x), 1e-6);
}
