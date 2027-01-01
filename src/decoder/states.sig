//! Layers that carry a state from token to token in the place of keys and
//! values (gated delta rule, as Qwen3.5 has them). Every value head has a
//! matrix S of key x value numbers. For each token, with q and k made short:
//!
//!   P = g S,  r = P'k,  e = beta (v - r),  S = P + k e',  y = S'q
//!
//! Before the rule q, k and v go through a short sum over the last tokens, so
//! those tokens belong to the state too.
//!
//! A state can not be cut back to an earlier place as keys and values can.
//! So it is known at which place each one stands, and a few copies of earlier
//! places are kept (`Marks`): going back means to take the nearest copy and
//! to read on from there.
const std = @import("std");
const matrix = @import("train").matrix.Matrix(f32);
const rows = @import("rows.sig");
const V = rows.V;

/// What the lengths of q and k get added under the root.
pub const small = 1e-6;
/// Numbers of a key at most.
pub const most_key = 512;

pub const Shape = struct {
    /// Heads of queries and keys, and of values: value head h asks with key
    /// head h % keys. 0: the model has no such layers.
    keys: usize = 0,
    key: usize = 0,
    values: usize = 0,
    value: usize = 0,
    /// Tokens that the short sum sees, the newest included.
    kernel: usize = 0,

    /// Queries, keys and values of a token side by side.
    pub fn mixed(s: Shape) usize {
        return 2 * s.keys * s.key + s.values * s.value;
    }
    pub fn out(s: Shape) usize {
        return s.values * s.value;
    }
    /// Numbers of the earlier tokens: a row for each, the oldest first.
    pub fn history(s: Shape) usize {
        return if (s.kernel == 0) 0 else (s.kernel - 1) * s.mixed();
    }
    /// Numbers of the state of one layer in one conversation: the earlier
    /// tokens, then S by value head, number of the value, number of the key.
    pub fn size(s: Shape) usize {
        return s.history() + s.values * s.value * s.key;
    }
};

/// Tokens of a pass that follow each other in one conversation.
pub const Run = struct { first: usize, count: usize, slot: usize, place: usize };
/// The run that begins at row `first`; null behind the last.
pub fn runAt(all: anytype, first: usize) ?Run {
    if (first >= all.len) return null;
    var n: usize = 1;
    while (first + n < all.len and all[first + n].slot == all[first].slot and all[first + n].place == all[first].place + n) n += 1;
    return .{ .first = first, .count = n, .slot = all[first].slot, .place = all[first].place };
}

/// Copies of a conversation's state at most.
pub const most_marks = 3;
/// At which places there are copies, and in which room each lies.
pub const Marks = struct {
    places: [most_marks]usize = undefined,
    rooms: [most_marks]usize = .{ 0, 1, 2 },
    count: usize = 0,

    /// The room for a copy at `place`, which no other copy lies behind. When
    /// all are taken, the one goes whose neighbours lie nearest together;
    /// never the newest.
    pub fn add(m: *Marks, place: usize) usize {
        if (m.count > 0 and m.places[m.count - 1] == place) return m.rooms[m.count - 1];
        if (m.count == most_marks) {
            var which: usize = 0;
            var least: usize = std.math.maxInt(usize);
            for (0..most_marks - 1) |i| {
                const gap = m.places[i + 1] - if (i == 0) 0 else m.places[i - 1];
                if (gap < least) {
                    least = gap;
                    which = i;
                }
            }
            const room = m.rooms[which];
            for (which..most_marks - 1) |i| {
                m.places[i] = m.places[i + 1];
                m.rooms[i] = m.rooms[i + 1];
            }
            m.rooms[most_marks - 1] = room;
            m.count -= 1;
        }
        m.places[m.count] = place;
        m.count += 1;
        return m.rooms[m.count - 1];
    }
    /// Forgets the copies behind `place`.
    pub fn cut(m: *Marks, place: usize) void {
        while (m.count > 0 and m.places[m.count - 1] > place) m.count -= 1;
    }
    pub const Mark = struct { place: usize, room: usize };
    /// The last one that is left.
    pub fn last(m: *const Marks) ?Mark {
        return if (m.count == 0) null else .{ .place = m.places[m.count - 1], .room = m.rooms[m.count - 1] };
    }
};
/// Where a conversation's states stand.
pub const Stand = struct {
    /// So many tokens are in them.
    at: usize = 0,
    /// A pass changed some of the layers and not all.
    broken: bool = false,
    marks: Marks = .{},
    /// The last two tokens, for models with a table of word pairs
    /// (streams.sig); and those before each copy, by its room.
    before: [2]u32 = @splat(0),
    kept: [most_marks][2]u32 = @splat(@splat(0)),
};

/// The short sum of a run and what bends it. A part is some of the channels.
pub const Short = struct {
    pub const step = 256;
    const ones: [step]f32 = @splat(1);
    s: Shape,
    /// [token][channel], of the run.
    x: []const f32,
    out: []f32,
    /// [tap][channel], the last tap for the token itself.
    filter: []const f32,
    /// The earlier tokens, which then are those of the run's end.
    held: []f32,
    count: usize,

    pub fn parts(s: Shape) usize {
        return (s.mixed() + step - 1) / step;
    }
    pub fn run(j: *const Short, part: usize) void {
        const line = j.s.mixed();
        const from = part * step;
        const n = @min(step, line - from);
        const before = j.s.kernel - 1;
        for (0..j.count) |t| {
            const to = j.out[t * line + from ..][0..n];
            @memset(to, 0);
            for (0..j.s.kernel) |tap| {
                const row = if (t + tap < before) j.held[(t + tap) * line + from ..] else j.x[(t + tap - before) * line + from ..];
                sumOf(to, row[0..n], j.filter[tap * line + from ..][0..n]);
            }
            matrix.gate(to, ones[0..n], to);
        }
        for (0..before) |h| {
            const at = j.count + h;
            const row = if (at < before) j.held[at * line + from ..] else j.x[(at - before) * line + from ..];
            @memcpy(j.held[h * line + from ..][0..n], row[0..n]);
        }
    }
    /// to += x * y, number by number.
    fn sumOf(to: []f32, x: []const f32, y: []const f32) void {
        var i: usize = 0;
        while (i + 8 <= to.len) : (i += 8) to[i..][0..8].* = @mulAdd(V, x[i..][0..8].*, y[i..][0..8].*, to[i..][0..8].*);
        while (i < to.len) : (i += 1) to[i] += x[i] * y[i];
    }
};

/// log(1 + e^x)
pub fn softplus(x: f32) f32 {
    return @max(x, 0) + std.math.log1p(@exp(-@abs(x)));
}
pub fn sigmoid(x: f32) f32 {
    return 1 / (1 + @exp(-x));
}

/// The rule for the tokens of a run. A part is a value head.
pub const Rule = struct {
    s: Shape,
    /// [token][...]: after the short sum, and what `alpha` and `beta` gave.
    mixed: []const f32,
    alpha: []const f32,
    beta: []const f32,
    /// What the output is gated with, before it is bent.
    z: []const f32,
    rate: []const f32,
    step: []const f32,
    gain: []const f32,
    eps: f32,
    /// S of all value heads.
    sums: []f32,
    out: []f32,
    count: usize,
    /// What gates the output is z / (1 + e^-z) or, here, 1 / (1 + e^-z).
    plain: bool = false,

    pub fn run(j: *const Rule, head: usize) void {
        const s = j.s;
        const line = s.mixed();
        const own = j.sums[head * s.value * s.key ..][0 .. s.value * s.key];
        const from = (head % s.keys) * s.key;
        const root = 1 / @sqrt(@as(f32, @floatFromInt(s.key)));
        var q: [most_key]f32 = undefined;
        var k: [most_key]f32 = undefined;
        for (0..j.count) |t| {
            const row = j.mixed[t * line ..][0..line];
            short(row[from..][0..s.key], root, &q);
            short(row[s.keys * s.key + from ..][0..s.key], 1, &k);
            const v = row[2 * s.keys * s.key + head * s.value ..][0..s.value];
            const g = @exp(j.rate[head] * softplus(j.alpha[t * s.values + head] + j.step[head]));
            const beta = sigmoid(j.beta[t * s.values + head]);
            const y = j.out[t * s.out() + head * s.value ..][0..s.value];
            for (y, v, 0..) |*to, x, i| to.* = column(own[i * s.key ..][0..s.key], q[0..s.key], k[0..s.key], g, beta, x);
            matrix.norm(y, j.gain, j.eps, y);
            const z = j.z[t * s.out() + head * s.value ..][0..s.value];
            if (j.plain) {
                for (y, z) |*to, x| to.* *= sigmoid(x);
            } else matrix.gate(z, y, y);
        }
    }
    fn short(x: []const f32, by: f32, to: []f32) void {
        const scale: f32 = @floatCast(by / @sqrt(matrix.sumProduct(x, x) + small));
        for (to[0..x.len], x) |*o, v| o.* = v * scale;
    }
    /// The rule for one number of a value.
    fn column(s: []f32, q: []const f32, k: []const f32, g: f32, beta: f32, v: f32) f32 {
        const delta = beta * (v - g * rows.dots(1, k, .{s.ptr})[0]);
        const gs: V = @splat(g);
        const ds: V = @splat(delta);
        var sum: V = @splat(0);
        var i: usize = 0;
        while (i + 8 <= s.len) : (i += 8) {
            const now = @mulAdd(V, k[i..][0..8].*, ds, @as(V, s[i..][0..8].*) * gs);
            s[i..][0..8].* = now;
            sum = @mulAdd(V, q[i..][0..8].*, now, sum);
        }
        var out = @reduce(.Add, sum);
        while (i < s.len) : (i += 1) {
            s[i] = g * s[i] + k[i] * delta;
            out += q[i] * s[i];
        }
        return out;
    }
};
