//! What Qwen4's layers have beside those of Qwen3.5: several rows side by side
//! between the layers ("streams"), which are mixed into one before each part
//! of a layer and get what the part gave by their own shares; a table of word
//! pairs and triples that one of the first layers looks into; and an index
//! that tells attention which few of the earlier places are worth reading.
//!
//! Mixing n rows x[s] with streams s, where low and high are two matrices:
//!
//!   y[s] = norm(x[s]),  l = low y,  a = silu(l / streams),  g = high a
//!   out = sum over s of y[s] sigmoid(g[s]) / streams
//!
//! and afterwards x[s] += 2 sigmoid(l[rank + s] / streams) * what the part gave.
const std = @import("std");
const matrix = @import("train").matrix.Matrix(f32);
const rows = @import("rows.sig");
const V = rows.V;

/// The index of a layer that looks back. Places are taken in pools of a few;
/// a query sees the best pools of those that are complete and every place
/// behind them.
pub const Index = struct {
    /// Heads that ask, and numbers of each, of a key as well. 0: none.
    heads: usize = 0,
    size: usize = 0,
    /// Places of a pool, and how many pools a query sees.
    pool: usize = 0,
    top: usize = 0,

    /// Numbers of the last keys of a conversation, which belong to its state:
    /// the one of place p lies at p % pool.
    pub fn ring(x: Index) usize {
        return x.pool * x.size;
    }
    pub fn poolsOf(x: Index, places: usize) usize {
        return if (x.pool == 0) 0 else places / x.pool;
    }
    /// Whether a query at this place does not see all before it.
    pub fn few(x: Index, place: usize) bool {
        return x.heads > 0 and (place + 1) / x.pool > x.top;
    }
};

pub const most_tables = 32;
/// The last two tokens before one: the last first.
pub const Before = [2]u32;

/// The table of word pairs and triples. Each token has a row in every one of
/// its parts, found by what the token and those before it make together.
pub const Grams = struct {
    /// The layer that looks into it; none when there is no table.
    layer: usize = std.math.maxInt(usize),
    /// Parts for pairs, and as many for triples; numbers of a row.
    each: usize = 0,
    size: usize = 0,
    /// The short sum behind it: how many tokens it takes, and how far they
    /// lie apart.
    kernel: usize = 0,
    apart: usize = 0,
    /// What is before a text, and hides what is before itself.
    eos: u32 = 0,
    times: [3]u64 = @splat(0),
    first: [most_tables]u64 = @splat(0),
    count: [most_tables]u64 = @splat(0),

    pub fn has(g: *const Grams) bool {
        return g.each > 0;
    }
    /// Numbers that a token takes out of the table.
    pub fn in(g: *const Grams) usize {
        return 2 * g.each * g.size;
    }
    /// Earlier tokens that the short sum reaches.
    pub fn reach(g: *const Grams) usize {
        return if (g.kernel == 0) 0 else (g.kernel - 1) * g.apart;
    }
    pub fn start(g: *const Grams) Before {
        return @splat(g.eos);
    }
    pub fn rowsOf(g: *const Grams, token: u32, before: Before, to: []u64) void {
        const older = if (before[0] == g.eos) g.eos else before[1];
        var hash = (@as(u64, token) *% g.times[0]) ^ (@as(u64, before[0]) *% g.times[1]);
        for (to[0 .. 2 * g.each], 0..) |*row, i| {
            if (i == g.each) hash ^= @as(u64, older) *% g.times[2];
            row.* = g.first[i] + hash % g.count[i];
        }
    }
    /// What stands before the next token.
    pub fn after(before: Before, token: u32) Before {
        return .{ token, before[0] };
    }
};

fn splat(x: f32) V {
    return @splat(x);
}
/// e^x, right to a few units in the last place.
fn expOf(x: V) V {
    const v = @min(@max(x, splat(-87)), splat(88));
    const k = @round(v * splat(1.4426950408889634));
    // (ln 2 in two parts, so that what is left of v keeps its last places)
    const r = @mulAdd(V, k, splat(2.12194440e-4), @mulAdd(V, k, splat(-0.693359375), v));
    var y = splat(1.0 / 5040.0);
    inline for (.{ 1.0 / 720.0, 1.0 / 120.0, 1.0 / 24.0, 1.0 / 6.0, 0.5, 1.0, 1.0 }) |c| y = @mulAdd(V, y, r, splat(c));
    const whole: @Vector(8, i32) = @intFromFloat(k);
    const power: V = @bitCast((whole + @as(@Vector(8, i32), @splat(127))) << @as(@Vector(8, u5), @splat(23)));
    return y * power;
}
fn sigmoids(x: V) V {
    return splat(1) / (splat(1) + expOf(-x));
}
pub fn sigmoid(x: f32) f32 {
    return 1 / (1 + @exp(-x));
}
fn silu(x: f32) f32 {
    return x * sigmoid(x);
}

/// The norm of each stream by its own part of `gain`. A part is a row.
pub const Norms = struct {
    streams: usize,
    width: usize,
    x: []const f32,
    gain: []const f32,
    eps: f32,
    out: []f32,

    pub fn run(j: *const Norms, i: usize) void {
        for (0..j.streams) |s| {
            const at = (i * j.streams + s) * j.width;
            matrix.norm(j.x[at..][0..j.width], j.gain[s * j.width ..][0..j.width], j.eps, j.out[at..][0..j.width]);
        }
    }
};
/// What goes into the second matrix, and the shares of the streams when the
/// first has rows for them. A part is a row.
pub const Narrow = struct {
    streams: usize,
    rank: usize,
    /// Numbers of a row of `low`.
    line: usize,
    low: []const f32,
    out: []f32,
    shares: []f32,

    pub fn run(j: *const Narrow, i: usize) void {
        const by = 1 / @as(f32, @floatFromInt(j.streams));
        const low = j.low[i * j.line ..][0..j.line];
        for (j.out[i * j.rank ..][0..j.rank], low[0..j.rank]) |*to, x| to.* = silu(x * by);
        for (j.shares[i * j.streams ..][0 .. j.line - j.rank], low[j.rank..]) |*to, x| to.* = 2 * sigmoid(x * by);
    }
};
/// The streams become one. A part is some of the numbers of a row.
pub const Blend = struct {
    pub const step = 256;
    streams: usize,
    width: usize,
    x: []const f32,
    gate: []const f32,
    out: []f32,

    pub fn parts(j: *const Blend, count: usize) usize {
        return count * ((j.width + step - 1) / step);
    }
    pub fn run(j: *const Blend, part: usize) void {
        const pieces = (j.width + step - 1) / step;
        const row = part / pieces;
        const from = (part % pieces) * step;
        const n = @min(step, j.width - from);
        const by = 1 / @as(f32, @floatFromInt(j.streams));
        const out = j.out[row * j.width + from ..][0..n];
        @memset(out, 0);
        for (0..j.streams) |s| {
            const at = (row * j.streams + s) * j.width + from;
            const x = j.x[at..][0..n];
            const gate = j.gate[at..][0..n];
            var i: usize = 0;
            while (i + 8 <= n) : (i += 8) out[i..][0..8].* = @mulAdd(V, x[i..][0..8].*, sigmoids(gate[i..][0..8].*) * splat(by), out[i..][0..8].*);
            while (i < n) : (i += 1) out[i] += x[i] * sigmoid(gate[i]) * by;
        }
    }
};
/// What a part of a layer gave goes to every stream. A part is a row.
pub const Spread = struct {
    streams: usize,
    width: usize,
    x: []f32,
    given: []const f32,
    shares: []const f32,

    pub fn run(j: *const Spread, i: usize) void {
        for (0..j.streams) |s| matrix.add(j.x[(i * j.streams + s) * j.width ..][0..j.width], j.given[i * j.width ..][0..j.width], j.shares[i * j.streams + s]);
    }
};

/// How much of its value each stream takes out of the table: `keys` and
/// `asks` are normed. What it takes goes to `keys`. A part is a row.
pub const Weigh = struct {
    streams: usize,
    width: usize,
    keys: []f32,
    asks: []const f32,
    values: []const f32,

    pub fn run(j: *const Weigh, i: usize) void {
        const root = 1 / @sqrt(@as(f32, @floatFromInt(j.width)));
        for (0..j.streams) |s| {
            const at = (i * j.streams + s) * j.width;
            const keys = j.keys[at..][0..j.width];
            const dot: f32 = @floatCast(matrix.sumProduct(keys, j.asks[at..][0..j.width]));
            const share = gateOf(dot * root);
            for (keys, j.values[i * j.width ..][0..j.width]) |*to, v| to.* = share * v;
        }
    }
};
pub fn gateOf(x: f32) f32 {
    const much = @sqrt(@max(@abs(x), 1e-6));
    return sigmoid(if (x < 0) -much else if (x > 0) much else 0);
}
/// The short sum over tokens that lie apart, bent, and what was taken, go to
/// the streams. Then the last rows of the run are the earlier ones. A part is
/// some of the channels.
pub const Far = struct {
    pub const step = 256;
    g: *const Grams,
    /// Channels: the numbers of all streams.
    line: usize,
    /// [token][channel] of the run: the normed rows, and those as taken.
    x: []const f32,
    taken: []const f32,
    /// [tap][channel], the last tap for the token itself.
    filter: []const f32,
    /// The earlier rows, the oldest first.
    held: []f32,
    out: []f32,
    count: usize,

    pub fn parts(j: *const Far) usize {
        return (j.line + step - 1) / step;
    }
    pub fn run(j: *const Far, part: usize) void {
        const from = part * step;
        const n = @min(step, j.line - from);
        const before = j.g.reach();
        for (0..j.count) |t| {
            var sum: [step]f32 = @splat(0);
            for (0..j.g.kernel) |tap| {
                // Counted from the oldest row that is held.
                const at = t + tap * j.g.apart;
                const row = if (at < before) j.held[at * j.line + from ..] else j.x[(at - before) * j.line + from ..];
                for (sum[0..n], row[0..n], j.filter[tap * j.line + from ..][0..n]) |*to, x, w| to.* += x * w;
            }
            for (j.out[t * j.line + from ..][0..n], j.taken[t * j.line + from ..][0..n], sum[0..n]) |*to, x, y| to.* += x + silu(y);
        }
        for (0..before) |h| {
            const at = j.count + h;
            const row = if (at < before) j.held[at * j.line + from ..] else j.x[(at - before) * j.line + from ..];
            @memcpy(j.held[h * j.line + from ..][0..n], row[0..n]);
        }
    }
};

/// Turns the first `2 * turns.len` numbers, halves together.
pub fn turn(x: []f32, turns: []const [2]f32) void {
    for (turns, x[0..turns.len], x[turns.len..][0..turns.len]) |cs, *a, *b| {
        const old = a.*;
        a.* = old * cs[0] - b.* * cs[1];
        b.* = old * cs[1] + b.* * cs[0];
    }
}
/// The keys of a run go into the ring, and each pool that they complete to
/// the others: the mean of its keys, normed and turned at its first place.
pub fn keepPools(x: Index, keys: []const f32, place: usize, gain: []const f32, eps: f32, speeds: []const f64, ring: []f32, pools: []f32) void {
    for (0..keys.len / x.size) |i| {
        const p = place + i;
        @memcpy(ring[(p % x.pool) * x.size ..][0..x.size], keys[i * x.size ..][0..x.size]);
        if ((p + 1) % x.pool != 0) continue;
        const to = pools[p / x.pool * x.size ..][0..x.size];
        for (to, 0..) |*o, c| {
            var sum: f32 = 0;
            for (0..x.pool) |k| sum += ring[k * x.size + c];
            o.* = sum / @as(f32, @floatFromInt(x.pool));
        }
        matrix.norm(to, gain, eps, to);
        for (speeds, 0..) |speed, pair| {
            const a = @as(f64, @floatFromInt(p + 1 - x.pool)) * speed;
            const cs = [1][2]f32{.{ @floatCast(@cos(a)), @floatCast(@sin(a)) }};
            var two = [2]f32{ to[pair], to[speeds.len + pair] };
            turn(&two, &cs);
            to[pair] = two[0];
            to[speeds.len + pair] = two[1];
        }
    }
}
/// The pools that a query sees, in the order of their places. `asks`: its
/// heads, normed and turned. `scores`: room for one of each pool.
pub fn choose(x: Index, asks: []const f32, pools: []const f32, scores: []f32, to: []u32) void {
    const root = 1 / @sqrt(@as(f32, @floatFromInt(x.size)));
    for (scores, 0..) |*score, p| {
        score.* = 0;
        for (0..x.heads) |h| {
            const dot = rows.dots(1, pools[p * x.size ..][0..x.size], .{asks[h * x.size ..].ptr})[0];
            score.* += @max(0, dot) * root;
        }
    }
    best(scores, to);
}
/// The places of the `to.len` largest, in order; of equal ones the first.
/// None is below zero, and there are more than are wanted.
pub fn best(scores: []const f32, to: []u32) void {
    // For numbers from zero on the bits are in the same order. The largest
    // ones that at least so many reach:
    var least: u32 = 0;
    var bit: u32 = 1 << 30;
    while (bit > 0) : (bit >>= 1) {
        var n: usize = 0;
        for (scores) |s| n += @intFromBool(@as(u32, @bitCast(s)) >= (least | bit));
        if (n >= to.len) least |= bit;
    }
    var above: usize = 0;
    for (scores) |s| above += @intFromBool(@as(u32, @bitCast(s)) > least);
    var equal = to.len - above;
    var n: usize = 0;
    for (scores, 0..) |s, p| {
        const bits: u32 = @bitCast(s);
        if (bits < least) continue;
        if (bits == least) {
            if (equal == 0) continue;
            equal -= 1;
        }
        to[n] = @intCast(p);
        n += 1;
    }
}

test "the best of many, and of equal ones the first" {
    const scores = [_]f32{ 0, 3, 1, 3, 0, 2.5, 3, 0 };
    var to: [5]u32 = undefined;
    best(&scores, to[0..1]);
    try std.testing.expectEqual(1, to[0]);
    best(&scores, to[0..2]);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, to[0..2]);
    best(&scores, to[0..4]);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3, 5, 6 }, to[0..4]);
    best(&@as([9]f32, @splat(0)), &to);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, &to);
}
test "powers of e, eight at once" {
    var x: f32 = -80;
    while (x < 80) : (x += 0.37) {
        const want = @exp(@as(f64, x));
        try std.testing.expectApproxEqRel(want, @as(f64, expOf(@splat(x))[3]), 1e-6);
    }
}
