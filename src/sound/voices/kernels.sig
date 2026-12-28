//! What changing a voice and taking a recording apart (../stems) need of the
//! card beside the kernels of src/sound
//! and src/image_gen: curves, convolutions along time laid out as products,
//! heads of 64 lanes, attention that knows distances. In Sig; the same source
//! runs on the processor for the tests.
//!
//! As there, a kernel makes one thing for one item and never waits for
//! another. Rows are [time][channel].
//!
//! kernels.ptx is this file as PTX. After a change, make it again:
//!
//!   sig build-obj kernels.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=kernels.ptx
//!
//! Instructions: NVIDIA's PTX ISA. `ex2.approx.f32` is an approximation;
//! voices_check compares what comes of it with exact numbers.
const builtin = @import("builtin");
const card = builtin.cpu.arch == .nvptx64;

pub const block = 256;

pub const Args = extern struct {
    p: [6]u64 = @splat(0),
    n: [10]u32 = @splat(0),
    f: [2]f32 = @splat(0),
};

/// As in image_gen's `Type`.
const Kind = enum(u32) { f32, f16, bf16 };
/// The attention of image_gen takes heads of so many lanes.
pub const wide = 128;

fn Ptr(comptime T: type) type {
    return if (card) [*]addrspace(.global) T else [*]T;
}
inline fn at(comptime T: type, address: u64) Ptr(T) {
    return @ptrFromInt(address);
}
inline fn load(kind: u32, address: u64, i: u32) f32 {
    if (kind == @intFromEnum(Kind.f32)) return at(f32, address)[i];
    const x = at(u16, address)[i];
    return if (kind == @intFromEnum(Kind.bf16)) @bitCast(@as(u32, x) << 16) else @as(f16, @bitCast(x));
}
inline fn store(kind: u32, address: u64, i: u32, x: f32) void {
    if (kind == @intFromEnum(Kind.f32)) {
        at(f32, address)[i] = x;
    } else if (kind == @intFromEnum(Kind.bf16)) {
        const b: u32 = @bitCast(x);
        at(u16, address)[i] = @truncate((b +% 0x7fff +% ((b >> 16) & 1)) >> 16);
    } else at(u16, address)[i] = @bitCast(@as(f16, @floatCast(x)));
}
inline fn exp(x: f32) f32 {
    if (!card) return @exp(x);
    const y = x * 1.4426950408889634;
    return asm ("ex2.approx.f32 %[r], %[x];"
        : [r] "=r" (-> f32),
        : [x] "r" (y),
    );
}
inline fn plus(comptime T: type, a: T, b: T, c: T) T {
    return if (card) @mulAdd(T, a, b, c) else a * b + c;
}
const Four = @Vector(4, f32);

pub const Curve = enum(u32) {
    none,
    relu,
    /// f0 times what is below zero.
    leaky,
    elu,
    mish,
    /// With the true normal distribution, not the tanh one.
    gelu,
    silu,
    tanh,
};
pub inline fn bent(curve: u32, x: f32, slope: f32) f32 {
    if (curve == @intFromEnum(Curve.relu)) return @max(x, 0);
    if (curve == @intFromEnum(Curve.leaky)) return if (x < 0) x * slope else x;
    if (curve == @intFromEnum(Curve.elu)) return if (x < 0) exp(x) - 1 else x;
    if (curve == @intFromEnum(Curve.silu)) return x / (1 + exp(-x));
    // (beyond 20 it is 1 in 32 bits)
    if (curve == @intFromEnum(Curve.tanh)) return 1 - 2 / (exp(2 * @max(-20, @min(x, 20))) + 1);
    if (curve == @intFromEnum(Curve.mish)) {
        // x tanh(ln(1 + e)), and tanh(ln u) = (uu - 1) / (uu + 1)
        const e = exp(@min(x, 20));
        const y = plus(f32, e, e, 2 * e);
        return x * (y / (y + 2));
    }
    if (curve == @intFromEnum(Curve.gelu)) {
        // The error function, formula 7.1.26 of Abramowitz and Stegun's
        // Handbook of Mathematical Functions: at most 1.5e-7 off.
        const z = @abs(x) * 0.7071067811865476;
        const t = 1 / plus(f32, 0.3275911, z, 1);
        var y: f32 = 1.061405429;
        y = plus(f32, y, t, -1.453152027);
        y = plus(f32, y, t, 1.421413741);
        y = plus(f32, y, t, -0.284496736);
        y = plus(f32, y, t, 0.254829592);
        // half of what lies beyond |x|
        const beyond = 0.5 * y * t * exp(-z * z);
        return if (x < 0) x * beyond else x * (1 - beyond);
    }
    return x;
}

/// The kernels. An item is a value unless said otherwise.
pub const list = struct {
    /// out = curve(x * f1). p: x (f32), out. n: curve, kind of out. f0: slope.
    pub fn bend(i: u32, a: Args) void {
        store(a.n[1], a.p[1], i, bent(a.n[0], at(f32, a.p[0])[i] * a.f[1], a.f[0]));
    }

    /// What a convolution along time reads, laid out as rows of a matrix:
    /// out[row][place][channel] =
    ///   x[((first + row) * stride + place * apart - before) / zoom][channel]
    /// and zeros outside. p: x (f32), out.
    /// n: channels, places, apart, before, rows of x, stride, kind of out,
    ///    length of a row of x, first, zoom.
    pub fn unfold(i: u32, a: Args) void {
        const c = i % a.n[0];
        const place = (i / a.n[0]) % a.n[1];
        const row = a.n[8] + i / a.n[0] / a.n[1];
        const to = row * a.n[5] + place * a.n[2];
        const from = (to -% a.n[3]) / a.n[9];
        const y = if (to < a.n[3] or from >= a.n[4]) 0 else at(f32, a.p[0])[@as(u64, from) * a.n[7] + c];
        store(a.n[6], a.p[1], i, y);
    }

    /// Queries, keys or values out of lines of heads, sorted by head and made
    /// `wide` with zeros: out[head][token][wide], times f0. Lane k turns with
    /// lane k + lanes / 2.
    /// p: x (f32), turns[token][lane / 2] = cosine, sine (0: none), out.
    /// n: lanes, heads, tokens, kind of out, first lane, length of a line.
    pub fn part(i: u32, a: Args) void {
        const lanes = a.n[0];
        const half = lanes / 2;
        const lane = i % wide;
        if (lane >= lanes) return store(a.n[3], a.p[2], i, 0);
        const token = (i / wide) % a.n[2];
        const head = i / wide / a.n[2];
        const x = at(f32, a.p[0] + 4 * (@as(u64, token) * a.n[5] + a.n[4] + head * lanes));
        var y = x[lane];
        if (a.p[1] != 0) {
            const turn = at(f32, a.p[1] + 8 * (@as(u64, token) * half + lane % half));
            y = if (lane < half) y * turn[0] - x[lane + half] * turn[1] else y * turn[0] + x[lane - half] * turn[1];
        }
        store(a.n[3], a.p[2], i, y * a.f[0]);
    }
    /// And back: out[token][head * lanes + lane] = x[token][head][lane] of
    /// heads that are `wide`. p: x (f32), out. n: lanes, heads, kind of out.
    pub fn gather(i: u32, a: Args) void {
        const lane = i % a.n[0];
        store(a.n[2], a.p[1], i, at(f32, a.p[0])[@as(u64, i / a.n[0]) * wide + lane]);
    }

    /// Scores of attention that knows how far apart two tokens are (paper
    /// "Transformer-XL", 1901.02860, 3.3):
    ///   out[head][query][key] = f0 * ((q + u) . k + (q + v) . r[query - key])
    /// p: x[token][line] with q first, then k (f32),
    ///    r[tokens - 1 - (query - key)][head][lane], u and v
    ///    [2][head][lane], out.
    /// n: tokens, keys of a row (those behind the last token get no share),
    ///    lanes (a multiple of 4), heads, line.
    pub fn far(i: u32, a: Args) void {
        const tokens = a.n[0];
        const key = i % a.n[1];
        const query = (i / a.n[1]) % tokens;
        const head = i / a.n[1] / tokens;
        if (key >= tokens) {
            at(f32, a.p[3])[i] = -3.0e38;
            return;
        }
        const lanes = a.n[2];
        const all = lanes * a.n[3];
        const q = at(Four, a.p[0] + 4 * (@as(u64, query) * a.n[4] + head * lanes));
        const k = at(Four, a.p[0] + 4 * (@as(u64, key) * a.n[4] + all + head * lanes));
        const r = at(Four, a.p[1] + 4 * (@as(u64, tokens - 1 - query + key) * all + head * lanes));
        const u = at(Four, a.p[2] + 4 * @as(u64, head * lanes));
        const v = at(Four, a.p[2] + 4 * @as(u64, all + head * lanes));
        var sums: Four = @splat(0);
        for (0..lanes / 4) |l| {
            sums = plus(Four, q[l] + u[l], k[l], sums);
            sums = plus(Four, q[l] + v[l], r[l], sums);
        }
        at(f32, a.p[3])[i] = @reduce(.Add, sums) * a.f[0];
    }
    /// Rows to columns: out[lane][token], zeros behind the last token.
    /// p: x[token][line] (f32), out. n: tokens, length of an out row, line,
    /// first lane, kind of out.
    pub fn columns(i: u32, a: Args) void {
        const token = i % a.n[1];
        const lane = i / a.n[1];
        store(a.n[4], a.p[1], i, if (token < a.n[0]) at(f32, a.p[0])[@as(u64, token) * a.n[2] + a.n[3] + lane] else 0);
    }

    /// out += v + each channel of v on its own along time.
    /// p: x[token][line] (f32), w [channel][place], out [token][channel].
    /// n: channels, tokens, line, first channel in a line, places (odd).
    pub fn memory(i: u32, a: Args) void {
        const c = i % a.n[0];
        const token = i / a.n[0];
        const x = at(f32, a.p[0] + 4 * @as(u64, a.n[3] + c));
        const w = at(f32, a.p[1] + 4 * @as(u64, c) * a.n[4]);
        const half = a.n[4] / 2;
        var y = x[@as(u64, token) * a.n[2]];
        for (0..a.n[4]) |j| {
            const from = token + @as(u32, @intCast(j));
            if (from >= half and from - half < a.n[1]) y = plus(f32, w[j], x[@as(u64, from - half) * a.n[2]], y);
        }
        at(f32, a.p[2])[i] += y;
    }

    /// x *= 1 / (1 + e^-m), a row of m for each `each` rows.
    /// p: x[row][line], m[part][channel]. n: channels, line, each.
    pub fn dim(i: u32, a: Args) void {
        const c = i % a.n[0];
        const row = i / a.n[0];
        at(f32, a.p[0])[@as(u64, row) * a.n[1] + c] *= 1 / (1 + exp(-at(f32, a.p[1])[row / a.n[2] * a.n[0] + c]));
    }

    /// Two rows side by side. p: x, y, out (f32). n: width of x, of y.
    pub fn beside(i: u32, a: Args) void {
        const both = a.n[0] + a.n[1];
        const c = i % both;
        const row = @as(u64, i / both);
        at(f32, a.p[2])[i] = if (c < a.n[0]) at(f32, a.p[0])[row * a.n[0] + c] else at(f32, a.p[1])[row * a.n[1] + c - a.n[0]];
    }

    // For taking a recording apart: many short rows of tokens at once,
    // x[line][token][channel], where each line looks only at itself.

    /// As `part`, for many lines: out[line * heads + head][token][wide].
    /// p: x (f32), turns (0: none), out.
    /// n: lanes, heads, tokens, kind of out, first lane, length of a row,
    ///    1: a lane turns with its neighbour, not with the one half a head
    ///    further. f0: factor.
    pub fn heads(i: u32, a: Args) void {
        const lanes = a.n[0];
        const half = lanes / 2;
        const lane = i % wide;
        if (lane >= lanes) return store(a.n[3], a.p[2], i, 0);
        const token = (i / wide) % a.n[2];
        const own = i / wide / a.n[2];
        const row = @as(u64, own / a.n[1]) * a.n[2] + token;
        const x = at(f32, a.p[0] + 4 * (row * a.n[5] + a.n[4] + (own % a.n[1]) * lanes));
        var y = x[lane];
        if (a.p[1] != 0) {
            const near = a.n[6] == 1;
            const second = if (near) lane % 2 == 1 else lane >= half;
            const turn = at(f32, a.p[1] + 8 * (@as(u64, token) * half + (if (near) lane / 2 else lane % half)));
            const other = x[if (near) lane ^ 1 else (lane + half) % lanes];
            y = if (second) y * turn[0] + other * turn[1] else y * turn[0] - other * turn[1];
        }
        store(a.n[3], a.p[2], i, y * a.f[0]);
    }
    /// And back: out[line][token][head * lanes + lane] of
    /// x[token][line * heads + head][wide], each head times
    /// 1 / (1 + e^-gate). p: x (f32), rows with the gates (0: none), out.
    /// n: lanes, heads, tokens, lines, kind of out, first gate, length of a
    ///    row with gates.
    pub fn merged(i: u32, a: Args) void {
        const all = a.n[0] * a.n[1];
        const c = i % all;
        const row = i / all;
        const head = c / a.n[0];
        const from = @as(u64, row % a.n[2]) * a.n[3] * a.n[1] + row / a.n[2] * a.n[1] + head;
        var y = at(f32, a.p[0])[from * wide + c % a.n[0]];
        if (a.p[1] != 0) y *= 1 / (1 + exp(-at(f32, a.p[1])[@as(u64, row) * a.n[6] + a.n[5] + head]));
        store(a.n[4], a.p[2], i, y);
    }
    /// out[b][a][channel] = x[a][b][channel]. p: x, out (f32).
    /// n: channels, how many a, how many b.
    pub fn swapped(i: u32, a: Args) void {
        const c = i % a.n[0];
        const first = (i / a.n[0]) % a.n[1];
        const second = i / a.n[0] / a.n[1];
        at(f32, a.p[1])[i] = at(f32, a.p[0])[(@as(u64, first) * a.n[2] + second) * a.n[0] + c];
    }
    /// Two halves of a row to one: u / (1 + e^-v), or with n[2] = 1
    /// gelu(u) * v. p: x[row][2 * width] (f32), out.
    /// n: width, kind of out, which.
    pub fn joined(i: u32, a: Args) void {
        const c = i % a.n[0];
        const x = at(f32, a.p[0] + 8 * @as(u64, i / a.n[0]) * a.n[0]);
        const u = x[c];
        const v = x[a.n[0] + c];
        store(a.n[1], a.p[1], i, if (a.n[2] == 1) bent(@intFromEnum(Curve.gelu), u, 0) * v else u / (1 + exp(-v)));
    }
    /// Rows with room behind them: out[line][token][channel] = x[line][token]
    /// for the first ones, corner[token - tokens][line - lines] where both
    /// are past the end, else 0. p: x, corner, out (f32).
    /// n: channels, lines, tokens, how many more of both.
    pub fn placed(i: u32, a: Args) void {
        const c = i % a.n[0];
        const token = (i / a.n[0]) % (a.n[2] + a.n[3]);
        const line = i / a.n[0] / (a.n[2] + a.n[3]);
        at(f32, a.p[2])[i] = if (token < a.n[2] and line < a.n[1])
            at(f32, a.p[0])[(@as(u64, line) * a.n[2] + token) * a.n[0] + c]
        else if (token >= a.n[2] and line >= a.n[1])
            at(f32, a.p[1])[((token - a.n[2]) * a.n[3] + line - a.n[1]) * a.n[0] + c]
        else
            0;
    }
};

pub const Kernel = enum { bend, unfold, part, gather, far, columns, memory, dim, beside, heads, merged, swapped, joined, placed };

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
        @export(&Entry(k).start, .{ .name = "sbai_voices_" ++ @tagName(k) });
    };
}
