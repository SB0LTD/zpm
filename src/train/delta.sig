//! The layers of Qwen3.5 that keep a state in the place of attention (gated
//! delta rule), there and back. Every value head has a matrix S of key x
//! value numbers. For each token, with q and k of length one:
//!
//!   P = g S,  r = P'k,  e = beta (v - r),  S = P + k e',  y = S'q
//!
//! Follows "Gated Delta Networks: Improving Mamba2 with Delta Rule" and the
//! published model; the way back is worked out from these lines.
const std = @import("std");
const matrix = @import("matrix.sig");

pub const Shape = struct {
    /// Heads of keys and of values: a key serves `values / keys` of them, one
    /// after the other. 0: the model has no such layers.
    keys: usize = 0,
    key: usize = 0,
    values: usize = 0,
    value: usize = 0,
    /// Tokens that the short sum before the rule looks at.
    kernel: usize = 0,

    /// Queries, keys and values of a token, side by side.
    pub fn mixed(s: *const Shape) usize {
        return 2 * s.keys * s.key + s.values * s.value;
    }
    pub fn out(s: *const Shape) usize {
        return s.values * s.value;
    }
};
/// What does not learn.
pub fn Still(comptime F: type) type {
    return struct {
        /// [channel][kernel], the last one for the token itself.
        sums: []const F,
        /// For each value head.
        rate: []const F,
        step: []const F,
        gain: []const F,
    };
}
pub const most_side = 256;
/// Tokens between two states that are kept for the way back.
const some = 32;
const small = 1e-6;

/// The rule for the tokens of one segment; a part is a value head.
pub fn Rule(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        const Self = @This();
        s: *const Shape,
        still: *const Still(F),
        n: usize,
        /// Of the segment's tokens, [token][...].
        mixed: []const F,
        a: []const F,
        b: []const F,
        y: []F,
        back: ?Back = null,
        /// `roomFor` numbers for each head.
        room: []F,

        pub const Back = struct {
            dy: []const F,
            /// Values and the two gates get their pulls here; what goes to
            /// queries and keys comes in `own` and is added up by `fold`.
            mixed: []F,
            a: []F,
            b: []F,
            /// [head][token][queries, keys]
            own: []F,
        };
        pub fn roomFor(s: *const Shape, most: usize) usize {
            return ((most + some - 1) / some + some + 2) * s.key * s.value;
        }

        const Now = struct {
            q: [most_side]F,
            k: [most_side]F,
            r: [most_side]F,
            e: [most_side]F,
            /// One over the lengths.
            q_by: F,
            k_by: F,
            g: F,
            beta: F,
        };
        fn queries(r: *const Self, head: usize) usize {
            return head * r.s.keys / r.s.values * r.s.key;
        }
        /// All that a token does, up to what it adds.
        fn look(r: *const Self, head: usize, t: usize, before: []const F, now: *Now) void {
            const s = r.s;
            const kd = s.key;
            const vd = s.value;
            const row = r.mixed[t * s.mixed()..][0..s.mixed()];
            const q = row[r.queries(head)..][0..kd];
            const k = row[s.keys * kd + r.queries(head) ..][0..kd];
            const v = row[2 * s.keys * kd + head * vd ..][0..vd];
            now.q_by = @floatCast(1 / @sqrt(M.sumProduct(q, q) + small));
            now.k_by = @floatCast(1 / @sqrt(M.sumProduct(k, k) + small));
            const root: F = @floatCast(1 / @sqrt(@as(f64, @floatFromInt(kd))));
            for (now.q[0..kd], q) |*o, x| o.* = x * now.q_by * root;
            for (now.k[0..kd], k) |*o, x| o.* = x * now.k_by;
            const a: F = r.a[t * s.values + head] + r.still.step[head];
            now.g = @exp(-@exp(r.still.rate[head]) * soft(a));
            now.beta = sigmoid(r.b[t * s.values + head]);
            @memset(now.r[0..vd], 0);
            for (now.k[0..kd], 0..) |x, i| M.add(now.r[0..vd], before[i * vd ..][0..vd], x * now.g);
            for (now.e[0..vd], v, now.r[0..vd]) |*o, x, was| o.* = now.beta * (x - was);
        }
        fn keep(r: *const Self, before: []const F, after: []F, now: *const Now) void {
            const vd = r.s.value;
            for (now.k[0..r.s.key], 0..) |x, i| {
                for (after[i * vd ..][0..vd], before[i * vd ..][0..vd], now.e[0..vd]) |*o, was, e| o.* = was * now.g + x * e;
            }
        }

        pub fn run(r: *const Self, head: usize) void {
            const s = r.s;
            const size = s.key * s.value;
            const each = r.room.len / s.values;
            const room = r.room[head * each ..][0..each];
            var now: Now = undefined;
            if (r.back != null) return r.goBack(head, room);
            const state = room[0..size];
            @memset(state, 0);
            for (0..r.n) |t| {
                r.look(head, t, state, &now);
                r.keep(state, state, &now);
                const y = r.y[t * s.out() + head * s.value ..][0..s.value];
                @memset(y, 0);
                for (now.q[0..s.key], 0..) |x, i| M.add(y, state[i * s.value ..][0..s.value], x);
            }
        }
        fn goBack(r: *const Self, head: usize, room: []F) void {
            const s = r.s;
            const to = &r.back.?;
            const kd = s.key;
            const vd = s.value;
            const size = kd * vd;
            const blocks = (r.n + some - 1) / some;
            const pull = room[0..size];
            const inside = room[size..][0 .. (some + 1) * size];
            const marks = room[(some + 2) * size ..][0 .. blocks * size];
            var now: Now = undefined;
            const state = inside[0..size];
            @memset(state, 0);
            for (0..r.n) |t| {
                if (t % some == 0) @memcpy(marks[t / some * size ..][0..size], state);
                r.look(head, t, state, &now);
                r.keep(state, state, &now);
            }
            @memset(pull, 0);
            var block = blocks;
            while (block > 0) {
                block -= 1;
                const first = block * some;
                const count: usize = @min(some, r.n - first);
                @memcpy(inside[0..size], marks[block * size ..][0..size]);
                for (0..count) |i| {
                    r.look(head, first + i, inside[i * size ..][0..size], &now);
                    r.keep(inside[i * size ..][0..size], inside[(i + 1) * size ..][0..size], &now);
                }
                var i = count;
                while (i > 0) {
                    i -= 1;
                    r.token(to, head, first + i, inside[i * size ..][0..size], inside[(i + 1) * size ..][0..size], pull, &now);
                }
            }
        }
        /// `pull` is that on the state after the token, then on the one before.
        fn token(r: *const Self, to: *const Back, head: usize, t: usize, before: []const F, after: []const F, pull: []F, now: *Now) void {
            const s = r.s;
            const kd = s.key;
            const vd = s.value;
            r.look(head, t, before, now);
            const dy = to.dy[t * s.out() + head * vd ..][0..vd];
            var dq: [most_side]F = undefined;
            var dk: [most_side]F = undefined;
            var de: [most_side]F = undefined;
            var dr: [most_side]F = undefined;
            @memset(de[0..vd], 0);
            for (0..kd) |i| {
                const line = pull[i * vd ..][0..vd];
                dq[i] = @floatCast(M.sumProduct(after[i * vd ..][0..vd], dy));
                M.add(line, dy, now.q[i]);
                M.add(de[0..vd], line, now.k[i]);
            }
            for (dr[0..vd], de[0..vd]) |*o, x| o.* = -now.beta * x;
            var dg: f64 = 0;
            for (0..kd) |i| {
                const line = pull[i * vd ..][0..vd];
                const was = before[i * vd ..][0..vd];
                dk[i] = @floatCast(M.sumProduct(line, now.e[0..vd]) + M.sumProduct(was, dr[0..vd]) * now.g);
                M.add(line, dr[0..vd], now.k[i]);
                dg += M.sumProduct(line, was);
                for (line) |*x| x.* *= now.g;
            }
            const at = t * s.mixed();
            const v = r.mixed[at + 2 * s.keys * kd + head * vd ..][0..vd];
            var dbeta: f64 = 0;
            for (de[0..vd], v, now.r[0..vd]) |d, x, was| dbeta += @as(f64, d) * (x - was);
            M.add(to.mixed[at + 2 * s.keys * kd + head * vd ..][0..vd], de[0..vd], now.beta);
            to.b[t * s.values + head] += @as(F, @floatCast(dbeta)) * now.beta * (1 - now.beta);
            const a: F = r.a[t * s.values + head] + r.still.step[head];
            to.a[t * s.values + head] -= @as(F, @floatCast(dg)) * now.g * @exp(r.still.rate[head]) * sigmoid(a);
            const own = to.own[(head * r.n + t) * 2 * kd ..][0 .. 2 * kd];
            const root: F = @floatCast(1 / @sqrt(@as(f64, @floatFromInt(kd))));
            whole(own[0..kd], dq[0..kd], r.mixed[at + r.queries(head) ..][0..kd], now.q_by, root);
            whole(own[kd..], dk[0..kd], r.mixed[at + s.keys * kd + r.queries(head) ..][0..kd], now.k_by, 1);
        }
        /// The way back through x / length(x) times `root`.
        fn whole(out: []F, d: []const F, x: []const F, by: F, root: F) void {
            const along: F = @floatCast(M.sumProduct(x, d) * by * by);
            for (out, d, x) |*o, y, v| o.* = by * root * (y - v * along);
        }
        /// After the way back of all heads: `part` is a token.
        pub fn fold(r: *const Self, t: usize) void {
            const s = r.s;
            const kd = s.key;
            const to = &r.back.?;
            const row = to.mixed[t * s.mixed() ..][0..s.mixed()];
            for (0..s.values) |head| {
                const own = to.own[(head * r.n + t) * 2 * kd ..][0 .. 2 * kd];
                M.add(row[r.queries(head)..][0..kd], own[0..kd], 1);
                M.add(row[s.keys * kd + r.queries(head) ..][0..kd], own[kd..], 1);
            }
        }
    };
}

/// The short sum over the last tokens of each channel, and its silu; a part
/// is some channels. Back: `out` holds the pull on what came out, and `x`'s
/// pull is added to `back`.
pub fn Sums(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        const Self = @This();
        const wide = 256;
        sums: []const F,
        kernel: usize,
        channels: usize,
        segments: []const @import("model.sig").Segment,
        x: []const F,
        out: []F,
        back: ?[]F = null,

        pub fn parts(channels: usize) usize {
            return (channels + wide - 1) / wide;
        }
        pub fn run(s: *const Self, part: usize) void {
            const first = part * wide;
            const n: usize = @min(wide, s.channels - first);
            const ones: [wide]F = @splat(1);
            var one: [wide]F = undefined;
            const c = one[0..n];
            for (s.segments) |seg| for (seg.start..seg.end) |t| {
                @memset(c, 0);
                const reach: usize = @min(s.kernel, t - seg.start + 1);
                for (0..reach) |ago| {
                    const x = s.x[(t - ago) * s.channels + first ..][0..n];
                    for (c, x, 0..) |*o, v, i| o.* += v * s.sums[(first + i) * s.kernel + s.kernel - 1 - ago];
                }
                const y = s.out[t * s.channels + first ..][0..n];
                const back = s.back orelse {
                    M.gate(c, ones[0..n], y);
                    continue;
                };
                var d: [wide]F = undefined;
                var unused: [wide]F = undefined;
                M.gateBack(c, ones[0..n], y, d[0..n], unused[0..n]);
                for (0..reach) |ago| {
                    const to = back[(t - ago) * s.channels + first ..][0..n];
                    for (to, d[0..n], 0..) |*o, v, i| o.* += v * s.sums[(first + i) * s.kernel + s.kernel - 1 - ago];
                }
            };
        }
    };
}

/// What the rule gave, normed for each head and gated by silu(z); a part is a
/// token.
pub fn Gated(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        s: *const Shape,
        gain: []const F,
        eps: F,
        y: []const F,
        z: []const F,
        out: []F,
        /// `out` then holds the pull; dy and dz are written.
        back: ?struct { dy: []F, dz: []F } = null,

        pub fn run(g: *const @This(), t: usize) void {
            const vd = g.s.value;
            for (0..g.s.values) |head| {
                const at = t * g.s.out() + head * vd;
                var room: [most_side]F = undefined;
                const m = room[0..vd];
                M.norm(g.y[at..][0..vd], g.gain, g.eps, m);
                const back = g.back orelse {
                    M.gate(g.z[at..][0..vd], m, g.out[at..][0..vd]);
                    continue;
                };
                var d: [most_side]F = undefined;
                M.gateBack(g.z[at..][0..vd], m, g.out[at..][0..vd], back.dz[at..][0..vd], d[0..vd]);
                @memset(back.dy[at..][0..vd], 0);
                M.normBack(g.y[at..][0..vd], g.gain, g.eps, d[0..vd], back.dy[at..][0..vd], null);
            }
        }
    };
}

pub fn sigmoid(x: anytype) @TypeOf(x) {
    return 1 / (1 + @exp(-x));
}
/// log(1 + exp(x)), also for large x.
fn soft(x: anytype) @TypeOf(x) {
    return if (x > 30) x else @log(1 + @exp(x));
}
