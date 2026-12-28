//! What sound needs of the card beside the kernels of src/image_gen: products
//! of a few rows with matrices of 32, 16 or 8 bits, attention of one token to
//! a store of earlier ones, and convolutions along time. In Sig; the same
//! source runs on the processor for the tests.
//!
//! As there, a kernel makes one thing for one item and never waits for
//! another. Rows are [time or token][channel].
//!
//! kernels.ptx is this file as PTX. After a change, make it again:
//!
//!   sig build-obj kernels.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=kernels.ptx
//!
//! Instructions: NVIDIA's PTX ISA. `ex2.approx.f32` is an approximation;
//! sound_check compares what comes of it with exact numbers. Sine squared is
//! worked out here, as the card's own `sin.approx` is made for small angles.
const builtin = @import("builtin");
const card = builtin.cpu.arch == .nvptx64;

pub const block = 256;

pub const Args = extern struct {
    p: [6]u64 = @splat(0),
    n: [10]u32 = @splat(0),
    f: [2]f32 = @splat(0),
};

/// The first three as in image_gen's `Type`. `eight`: whole numbers of 8
/// bits, and for each 32 of a row one factor in bf16 that lies elsewhere.
pub const Kind = enum(u32) { f32, f16, bf16, eight };
pub const group = 32;

fn Ptr(comptime T: type) type {
    return if (card) [*]addrspace(.global) T else [*]T;
}
inline fn at(comptime T: type, address: u64) Ptr(T) {
    return @ptrFromInt(address);
}
inline fn f(x: u32) f32 {
    return @floatFromInt(x);
}
pub inline fn fromBrain(x: u16) f32 {
    return @bitCast(@as(u32, x) << 16);
}
/// To the nearest, ties to even.
pub inline fn toBrain(x: f32) u16 {
    const b: u32 = @bitCast(x);
    return @truncate((b +% 0x7fff +% ((b >> 16) & 1)) >> 16);
}
inline fn load(kind: u32, address: u64, i: u32) f32 {
    if (kind == @intFromEnum(Kind.f32)) return at(f32, address)[i];
    const x = at(u16, address)[i];
    return if (kind == @intFromEnum(Kind.bf16)) fromBrain(x) else @as(f16, @bitCast(x));
}
inline fn store(kind: u32, address: u64, i: u32, x: f32) void {
    if (kind == @intFromEnum(Kind.f32)) {
        at(f32, address)[i] = x;
    } else at(u16, address)[i] = if (kind == @intFromEnum(Kind.bf16)) toBrain(x) else @bitCast(@as(f16, @floatCast(x)));
}
inline fn exp(x: f32) f32 {
    if (!card) return @exp(x);
    const y = x * 1.4426950408889634;
    return asm ("ex2.approx.f32 %[r], %[x];"
        : [r] "=r" (-> f32),
        : [x] "r" (y),
    );
}
inline fn silu(x: f32) f32 {
    return x / (1 + exp(-x));
}
/// a * b + c, in one step where that costs nothing.
inline fn plus(comptime T: type, a: T, b: T, c: T) T {
    return if (card) @mulAdd(T, a, b, c) else a * b + c;
}

const Four = @Vector(4, f32);
const Eight = @Vector(4, u32);
inline fn low(x: Eight) Four {
    return @bitCast(x << @splat(16));
}
inline fn high(x: Eight) Four {
    return @bitCast(x & @as(Eight, @splat(0xffff0000)));
}

/// The square of the sine. It repeats at every pi, so x is brought near
/// zero first; pi is taken off in two parts to lose nothing.
inline fn sineSquared(x: f32) f32 {
    const k = @floor(x * 0.3183098861837907 + 0.5);
    const z = plus(f32, k, -9.67653589793e-4, plus(f32, k, -3.140625, x));
    const s = z * z;
    // Taylor's series up to z^11: below 6e-8 off at pi / 2.
    var y: f32 = -2.505210838544172e-8;
    y = plus(f32, y, s, 2.7557319223985893e-6);
    y = plus(f32, y, s, -1.984126984126984e-4);
    y = plus(f32, y, s, 8.333333333333333e-3);
    y = plus(f32, y, s, -0.16666666666666666);
    y = plus(f32, y * s, z, z);
    return y * y;
}

/// The kernels. An item is a value unless said otherwise.
pub const list = struct {
    /// out[row][column] = sum over k of x[row][k] * w[column][k], f32, plus
    /// bias[column]. For few rows, or numbers of 32 bits; rows of x may
    /// overlap, which makes a convolution.
    /// p: x, w, out, factors (`eight` only), bias (0: none).
    /// n: rows, columns, inner size (a multiple of 4, of 8 for bf16, of 32
    ///    for `eight`), kind of w, length of an x row, a w row, an out row.
    /// x is f32 if w is, otherwise bf16. An item is column * rows + row.
    pub fn dot(i: u32, a: Args) void {
        const row = i % a.n[0];
        const column = i / a.n[0];
        const inner = a.n[2];
        const x_from = @as(u64, row) * a.n[4];
        const w_from = @as(u64, column) * a.n[5];
        var y: f32 = 0;
        if (a.n[3] == @intFromEnum(Kind.f32)) {
            const x = at(f32, a.p[0] + 4 * x_from);
            const w = at(f32, a.p[1] + 4 * w_from);
            // The rows of a convolution need not begin at a multiple of 16
            // bytes, so its numbers come one by one there.
            if (a.n[4] % 4 != 0 or a.n[5] % 4 != 0) {
                for (0..inner) |k| y = plus(f32, x[k], w[k], y);
            } else {
                const xs = at(Four, a.p[0] + 4 * x_from);
                const ws = at(Four, a.p[1] + 4 * w_from);
                var sums: Four = @splat(0);
                for (0..inner / 4) |k| sums = plus(Four, xs[k], ws[k], sums);
                y = @reduce(.Add, sums);
            }
        } else if (a.n[3] == @intFromEnum(Kind.bf16)) {
            const xs = at(Eight, a.p[0] + 2 * x_from);
            const ws = at(Eight, a.p[1] + 2 * w_from);
            var sums: Four = @splat(0);
            for (0..inner / 8) |k| {
                const u = xs[k];
                const v = ws[k];
                sums = plus(Four, low(u), low(v), sums);
                sums = plus(Four, high(u), high(v), sums);
            }
            y = @reduce(.Add, sums);
        } else {
            const xs = at(Eight, a.p[0] + 2 * x_from);
            const ws = at(Eight, a.p[1] + w_from);
            const factors = at(u16, a.p[3] + 2 * (w_from / group));
            for (0..inner / group) |g| {
                var sum: f32 = 0;
                inline for (0..2) |part| {
                    const four = ws[2 * g + part];
                    const x = [2]Eight{ xs[4 * g + 2 * part], xs[4 * g + 2 * part + 1] };
                    inline for (0..16) |k| {
                        const pair = x[k / 8][(k % 8) / 2];
                        const value: f32 = @bitCast(if (k % 2 == 0) pair << 16 else pair & 0xffff0000);
                        const whole = @as(i32, @bitCast(four[k / 4] << (24 - 8 * (k % 4)))) >> 24;
                        sum = plus(f32, value, @floatFromInt(whole), sum);
                    }
                }
                y = plus(f32, sum, fromBrain(factors[g]), y);
            }
        }
        if (a.p[4] != 0) y += at(f32, a.p[4])[column];
        at(f32, a.p[2])[@as(u64, row) * a.n[6] + column] = y;
    }

    /// A matrix to 8 bits. p: from, whole numbers, factors. n: kind of
    /// `from`. An item is a group of 32.
    pub fn squeeze(i: u32, a: Args) void {
        const from = i * group;
        var most: f32 = 0;
        for (0..group) |k| most = @max(most, @abs(load(a.n[0], a.p[0], from + @as(u32, @intCast(k)))));
        // Not below what is needed, so that the largest fits.
        const factor = fromBrain(toBrain(most / 127));
        at(u16, a.p[2])[i] = toBrain(factor);
        const by = if (factor > 0) 1 / factor else 0;
        for (0..group) |k| {
            const x = load(a.n[0], a.p[0], from + @as(u32, @intCast(k))) * by;
            at(i8, a.p[1])[from + k] = @intFromFloat(@max(-127, @min(127, @floor(x + 0.5))));
        }
    }
    /// And back. p: whole numbers, factors, to. n: kind of `to`.
    pub fn widen(i: u32, a: Args) void {
        store(a.n[0], a.p[2], i, @as(f32, @floatFromInt(at(i8, a.p[0])[i])) * fromBrain(at(u16, a.p[1])[i / group]));
    }

    /// Queries, keys or values out of lines of heads, sorted by head:
    /// out[head][token][lane], turned by place as a language model does it,
    /// where lane k pairs with lane k + lanes / 2.
    /// p: x (f32), turns[token][lane / 2] = cosine, sine (0: only sorted), out,
    ///    rms[token][head] and gain[lane] to norm them with before (0: none).
    /// n: lanes, heads, first lane in a line, length of a line, tokens, kind
    ///    of out, tokens a head has room for in out, first of them, heads of
    ///    one line (lines of a token follow each other).
    pub fn sorted(i: u32, a: Args) void {
        const lanes = a.n[0];
        const half = lanes / 2;
        const lane = i % lanes;
        const token = (i / lanes) % a.n[4];
        const head = i / lanes / a.n[4];
        const lines = a.n[1] / a.n[8];
        const x = at(f32, a.p[0] + 4 * ((@as(u64, token) * lines + head / a.n[8]) * a.n[3] + a.n[2] + (head % a.n[8]) * lanes));
        const to = (head * a.n[6] + a.n[7] + token) * lanes + lane;
        const other = if (lane < half) lane + half else lane - half;
        var here = x[lane];
        var there = if (a.p[1] == 0) 0 else x[other];
        if (a.p[3] != 0) {
            const s = at(f32, a.p[3])[token * a.n[1] + head];
            here *= s * at(f32, a.p[4])[lane];
            there *= s * at(f32, a.p[4])[other];
        }
        if (a.p[1] == 0) return store(a.n[5], a.p[2], to, here);
        const turn = at(f32, a.p[1] + 8 * (@as(u64, token) * half + lane % half));
        store(a.n[5], a.p[2], to, if (lane < half) here * turn[0] - there * turn[1] else here * turn[0] + there * turn[1]);
    }

    // One query to a store of keys and values, [head][room][lanes].

    /// p: queries [head][lanes], keys, out [head][key] (f32). n: keys, lanes
    /// (a multiple of 8), query heads that share keys, room, kind; for two
    /// lines of unlike length also heads of a line, keys of the first and of
    /// the second one. f0: factor. An item is head * keys + key.
    pub fn scores(i: u32, a: Args) void {
        const key = i % a.n[0];
        const head = i / a.n[0];
        if (a.n[5] != 0 and key >= (if (head < a.n[5]) a.n[6] else a.n[7])) {
            at(f32, a.p[2])[i] = -3.0e38;
            return;
        }
        const lanes = a.n[1];
        const q_from = head * lanes;
        const k_from = (head / a.n[2] * a.n[3] + key) * lanes;
        var y: f32 = 0;
        if (a.n[4] == @intFromEnum(Kind.bf16)) {
            const q = at(Eight, a.p[0] + 2 * @as(u64, q_from));
            const k = at(Eight, a.p[1] + 2 * @as(u64, k_from));
            var sums: Four = @splat(0);
            for (0..lanes / 8) |l| {
                const u = q[l];
                const v = k[l];
                sums = plus(Four, low(u), low(v), sums);
                sums = plus(Four, high(u), high(v), sums);
            }
            y = @reduce(.Add, sums);
        } else for (0..lanes) |l| {
            y += load(a.n[4], a.p[0], q_from + @as(u32, @intCast(l))) * load(a.n[4], a.p[1], k_from + @as(u32, @intCast(l)));
        }
        at(f32, a.p[2])[i] = y * a.f[0];
    }
    /// Scores to shares that sum to one, in place. An item is a head.
    /// p: scores. n: keys.
    pub fn shares(i: u32, a: Args) void {
        const s = at(f32, a.p[0] + 4 * @as(u64, i) * a.n[0]);
        var most: f32 = -3.0e38;
        for (0..a.n[0]) |k| most = @max(most, s[k]);
        var sum: f32 = 0;
        for (0..a.n[0]) |k| {
            const x = exp(s[k] - most);
            s[k] = x;
            sum += x;
        }
        const by = 1 / sum;
        for (0..a.n[0]) |k| s[k] *= by;
    }
    /// out[head * lanes + lane] = sum over keys of share * value.
    /// p: shares, values, out (f32). n: keys, lanes, heads that share, room,
    /// kind.
    pub fn mixed(i: u32, a: Args) void {
        const lane = i % a.n[1];
        const head = i / a.n[1];
        const s = at(f32, a.p[0] + 4 * @as(u64, head) * a.n[0]);
        const from = head / a.n[2] * a.n[3];
        var y: f32 = 0;
        for (0..a.n[0]) |k| y = plus(f32, s[k], load(a.n[4], a.p[1], (from + @as(u32, @intCast(k))) * a.n[1] + lane), y);
        at(f32, a.p[2])[i] = y;
    }

    // Attention in which a query sees the keys near its own place only.

    /// p: queries [head][token][lanes], keys, out [head][token][2 reach + 1].
    /// n: tokens, lanes (a multiple of 8), query heads that share keys,
    ///    reach, kind. f0: factor. Key j of a row lies j - reach further.
    pub fn near_scores(i: u32, a: Args) void {
        const span = 2 * a.n[3] + 1;
        const j = i % span;
        const query = (i / span) % a.n[0];
        const head = i / span / a.n[0];
        if (query + j < a.n[3] or query + j >= a.n[0] + a.n[3]) {
            at(f32, a.p[2])[i] = -3.0e38;
            return;
        }
        const lanes = a.n[1];
        const q_from = @as(u64, head * a.n[0] + query) * lanes;
        const k_from = @as(u64, head / a.n[2] * a.n[0] + query + j - a.n[3]) * lanes;
        var y: f32 = 0;
        if (a.n[4] == @intFromEnum(Kind.bf16)) {
            const q = at(Eight, a.p[0] + 2 * q_from);
            const k = at(Eight, a.p[1] + 2 * k_from);
            var sums: Four = @splat(0);
            for (0..lanes / 8) |l| {
                const u = q[l];
                const v = k[l];
                sums = plus(Four, low(u), low(v), sums);
                sums = plus(Four, high(u), high(v), sums);
            }
            y = @reduce(.Add, sums);
        } else for (0..lanes) |l| {
            y += load(a.n[4], a.p[0] + bytesOf(a.n[4]) * q_from, @intCast(l)) * load(a.n[4], a.p[1] + bytesOf(a.n[4]) * k_from, @intCast(l));
        }
        at(f32, a.p[2])[i] = y * a.f[0];
    }
    /// out[token][head][lane] = sum over near keys of share * value.
    /// p: shares, values, out (f32). n: as near_scores, then query heads.
    pub fn near_mixed(i: u32, a: Args) void {
        const lanes = a.n[1];
        const reach = a.n[3];
        const lane = i % lanes;
        const head = (i / lanes) % a.n[5];
        const query = i / lanes / a.n[5];
        const s = at(f32, a.p[0] + 4 * @as(u64, head * a.n[0] + query) * (2 * reach + 1));
        const first = if (query < reach) reach - query else 0;
        const end = @min(2 * reach + 1, a.n[0] + reach - query);
        // Of the key that lies `reach` before the query, were it there.
        const own = head / a.n[2] * a.n[0] + query;
        var y: f32 = 0;
        var j = first;
        while (j < end) : (j += 1) y = plus(f32, s[j], load(a.n[4], a.p[1], (own + j - reach) * lanes + lane), y);
        at(f32, a.p[2])[i] = y;
    }

    /// out = x * rms[row] * gain[column] * (1 + scale[column]) + shift[column].
    /// p: x, rms, gain, shift, scale, out. n: width, kind of out.
    pub fn moved(i: u32, a: Args) void {
        const c = i % a.n[0];
        const y = at(f32, a.p[0])[i] * at(f32, a.p[1])[i / a.n[0]] * at(f32, a.p[2])[c];
        store(a.n[1], a.p[5], i, y * (1 + at(f32, a.p[4])[c]) + at(f32, a.p[3])[c]);
    }

    /// out[row][c] = silu(x[row][c]) * x[row][width + c], x a line of both.
    /// p: x, out. n: width, kind of out.
    pub fn gate(i: u32, a: Args) void {
        const x = at(f32, a.p[0] + 8 * @as(u64, i / a.n[0]) * a.n[0]);
        const c = i % a.n[0];
        store(a.n[1], a.p[1], i, silu(x[c]) * x[a.n[0] + c]);
    }
    /// p: x (f32), out. n: kind of out.
    pub fn soft(i: u32, a: Args) void {
        store(a.n[0], a.p[1], i, silu(at(f32, a.p[0])[i]));
    }
    /// out = round(tanh(x) * f0) / f0. p: x (f32), out. n: kind of out.
    pub fn steps(i: u32, a: Args) void {
        const x = at(f32, a.p[0])[i];
        const y = 1 - 2 / (1 + exp(2 * @max(-20, @min(20, x))));
        store(a.n[0], a.p[1], i, @floor(y * a.f[0] + 0.5) / a.f[0]);
    }

    /// Zeros. p: out (f32).
    pub fn clear(i: u32, a: Args) void {
        at(f32, a.p[0])[i] = 0;
    }
    /// The same row again and again. p: row, out. n: width.
    pub fn repeat(i: u32, a: Args) void {
        at(f32, a.p[1])[i] = at(f32, a.p[0])[i % a.n[0]];
    }
    /// [a][b][width] to [b][a][width]. p: x, out. n: a, b, width.
    pub fn crossed(i: u32, a: Args) void {
        const c = i % a.n[2];
        const first = (i / a.n[2]) % a.n[0];
        const second = i / a.n[2] / a.n[0];
        at(f32, a.p[1])[i] = at(f32, a.p[0])[(first * a.n[1] + second) * a.n[2] + c];
    }
    /// Each token for a pair of lines: [token][2][width].
    /// p: x [token][width], out. n: width, 1 if the second line is zeros.
    pub fn pairs(i: u32, a: Args) void {
        const c = i % a.n[0];
        const line = i / a.n[0];
        at(f32, a.p[1])[i] = if (line % 2 == 1 and a.n[1] == 1) 0 else at(f32, a.p[0])[line / 2 * a.n[0] + c];
    }
    /// A step of the diffusion: x -= f1 * v, where v is made of what the
    /// network says with and without the text (paper "CFG-Zero*", 2503.18886):
    ///   st = with . without / (|without|^2 + 1e-8)
    ///   v = without * st + f0 * (with - without * st)
    /// p: said [token][2][width], x [token][width]. n: values of x, width.
    pub fn guided(i: u32, a: Args) void {
        const said = at(f32, a.p[0]);
        const w = a.n[1];
        var both: f32 = 0;
        var own: f32 = 1e-8;
        for (0..a.n[0] / w) |t| for (0..w) |c| {
            const yes = said[2 * t * w + c];
            const no = said[(2 * t + 1) * w + c];
            both = plus(f32, yes, no, both);
            own = plus(f32, no, no, own);
        };
        const token = i / w;
        const with = said[2 * token * w + i % w];
        const without = said[(2 * token + 1) * w + i % w] * (both / own);
        at(f32, a.p[1])[i] -= a.f[1] * (without + a.f[0] * (with - without));
    }

    // Sound: [time][channel], f32.

    /// x + sin(alpha x)^2 / alpha, the "snake". p: x, alpha, out.
    /// n: channels.
    pub fn snake(i: u32, a: Args) void {
        const alpha = at(f32, a.p[1])[i % a.n[0]];
        const x = at(f32, a.p[0])[i];
        at(f32, a.p[2])[i] = x + sineSquared(alpha * x) / (alpha + 1e-9);
    }
    /// Each channel on its own along time, seven places `apart` from each
    /// other. x begins 6 * apart rows before the first row of out.
    /// p: x, w [channel][7], bias, out. n: channels, apart.
    pub fn along(i: u32, a: Args) void {
        const c = i % a.n[0];
        const x = at(f32, a.p[0]);
        const w = at(f32, a.p[1] + 28 * @as(u64, c));
        var y = at(f32, a.p[2])[c];
        inline for (0..7) |j| y = plus(f32, w[j], x[i + j * a.n[1] * a.n[0]], y);
        at(f32, a.p[3])[i] = y;
    }
    /// What a convolution reads: x + sin(alpha x)^2 * beta, with silence
    /// around, laid out so that places that lie `apart` follow each other:
    /// out[phase][row][channel] is the place row * apart + phase - before.
    /// p: x, alpha (0: x as it is), beta, out.
    /// n: channels, kind of out, apart, rows of a phase, before, places of x;
    ///    for an x that is itself in such an order its apart and rows of a
    ///    phase.
    pub fn wave(i: u32, a: Args) void {
        const channels = a.n[0];
        const c = i % channels;
        const line = i / channels;
        const place = (line % a.n[3]) * a.n[2] + line / a.n[3];
        if (place < a.n[4] or place - a.n[4] >= a.n[5]) return store(a.n[1], a.p[3], i, 0);
        const from = place - a.n[4];
        const row = if (a.n[6] == 0) from else (from % a.n[6]) * a.n[7] + from / a.n[6];
        var x = at(f32, a.p[0])[row * channels + c];
        if (a.p[1] != 0) x += sineSquared(at(f32, a.p[1])[c] * x) * at(f32, a.p[2])[c];
        store(a.n[1], a.p[3], i, x);
    }
};
fn bytesOf(kind: u32) u64 {
    return if (kind == @intFromEnum(Kind.f32)) 4 else 2;
}

pub const Kernel = enum {
    dot,
    squeeze,
    widen,
    sorted,
    scores,
    shares,
    mixed,
    near_scores,
    near_mixed,
    moved,
    gate,
    soft,
    steps,
    clear,
    repeat,
    crossed,
    pairs,
    guided,
    snake,
    along,
    wave,
};

fn Entry(comptime k: Kernel) type {
    return struct {
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, f0: f32, f1: f32, items: u32) callconv(.kernel) void {
            const thread = asm ("mov.u32 %[r], %%tid.x;"
                : [r] "=r" (-> u32),
            );
            const own = asm ("mov.u32 %[r], %%ctaid.x;"
                : [r] "=r" (-> u32),
            );
            const i = own * block + thread;
            if (i >= items) return;
            @setEvalBranchQuota(10_000);
            @call(.always_inline, @field(list, @tagName(k)), .{ i, Args{ .p = .{ p0, p1, p2, p3, p4, p5 }, .n = .{ n0, n1, n2, n3, n4, n5, n6, n7, n8, n9 }, .f = .{ f0, f1 } } });
        }
    };
}

comptime {
    if (card) for (@import("std").enums.values(Kernel)) |k| {
        @export(&Entry(k).start, .{ .name = "sbai_sound_" ++ @tagName(k) });
    };
}
