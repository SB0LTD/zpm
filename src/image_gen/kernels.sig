//! The small programs that run on the graphics card between the matrix
//! products, in Sig. The same source runs on the processor: the tests, and
//! the comparison with the reference numbers, go through exactly this code.
//!
//! Each kernel makes one thing for one item (one value, or one row) and never
//! waits for another item, so there is nothing shared and no barrier; tiles.sig
//! has the two in which threads work together. All have
//! the same parameters (`Args`); the comment above each says what they mean.
//!
//! kernels.ptx is this file as PTX. After a change, make it again:
//!
//!   sig build-obj kernels.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=kernels.ptx
const builtin = @import("builtin");
const card = builtin.cpu.arch == .nvptx64;
const tiles = @import("tiles.sig");

pub const block = 256;

pub const Args = extern struct {
    p: [6]u64 = @splat(0),
    n: [10]u32 = @splat(0),
    f: [2]f32 = @splat(0),
};

/// How numbers lie in memory.
pub const Type = enum(u32) { f32, f16, bf16, q8_0, q6_k };

fn Ptr(comptime T: type) type {
    return if (card) [*]addrspace(.global) T else [*]T;
}
pub inline fn at(comptime T: type, address: u64) Ptr(T) {
    return @ptrFromInt(address);
}
inline fn f(x: u32) f32 {
    return @floatFromInt(x);
}
inline fn fromHalf(x: u16) f32 {
    return @as(f16, @bitCast(x));
}
inline fn fromBrain(x: u16) f32 {
    return @bitCast(@as(u32, x) << 16);
}
/// To the nearest, ties to even.
inline fn toBrain(x: f32) u16 {
    const b: u32 = @bitCast(x);
    return @truncate((b +% 0x7fff +% ((b >> 16) & 1)) >> 16);
}
pub inline fn narrowed(comptime brain: bool, x: f32) u16 {
    return if (brain) toBrain(x) else @bitCast(@as(f16, @floatCast(x)));
}
inline fn load(kind: u32, address: u64, i: u32) f32 {
    if (kind == @intFromEnum(Type.f32)) return at(f32, address)[i];
    const x = at(u16, address)[i];
    return if (kind == @intFromEnum(Type.bf16)) fromBrain(x) else fromHalf(x);
}
pub inline fn store(kind: u32, address: u64, i: u32, x: f32) void {
    if (kind == @intFromEnum(Type.f32)) {
        at(f32, address)[i] = x;
    } else at(u16, address)[i] = if (kind == @intFromEnum(Type.bf16)) toBrain(x) else @bitCast(@as(f16, @floatCast(x)));
}
pub inline fn exp(x: f32) f32 {
    if (!card) return @exp(x);
    // 2^x is the card's own instruction, within 2 units in the last places.
    const y = x * 1.4426950408889634;
    return asm ("ex2.approx.f32 %[r], %[x];"
        : [r] "=r" (-> f32),
        : [x] "r" (y),
    );
}
inline fn silu(x: f32) f32 {
    return x / (1 + exp(-x));
}

/// One value of a stored matrix.
pub inline fn value(kind: u32, data: u64, i: u32) f32 {
    if (kind == @intFromEnum(Type.q8_0)) {
        const b = at(u8, data + @as(u64, i / 32) * 34);
        const d = @as(u16, b[0]) | @as(u16, b[1]) << 8;
        return @as(f32, @floatFromInt(@as(i8, @bitCast(b[2 + i % 32])))) * fromHalf(d);
    }
    if (kind == @intFromEnum(Type.q6_k)) {
        // 256 values: 128 bytes of low halves, 64 of high bits, 16 scales, one f16.
        const b = at(u8, data + @as(u64, i / 256) * 210);
        const k = i % 256;
        const half = k / 128;
        const j = k % 128;
        const quarter: u3 = @intCast(j / 32);
        const lane = j % 32;
        const low = @as(u32, b[half * 64 + (quarter & 1) * @as(u32, 32) + lane]) >> (if (quarter >= 2) 4 else 0) & 15;
        const high = @as(u32, b[128 + half * 32 + lane]) >> (quarter * 2) & 3;
        const q = @as(i32, @intCast(low | high << 4)) - 32;
        const scale: i32 = @as(i8, @bitCast(b[192 + k / 16]));
        const d = @as(u16, b[208]) | @as(u16, b[209]) << 8;
        return fromHalf(d) * f32From(scale * q);
    }
    return load(kind, data, i);
}
inline fn f32From(x: i32) f32 {
    return @floatFromInt(x);
}

/// The kernels. An item is a value unless said otherwise.
pub const list = struct {
    /// Weights to numbers. p: from, to. n: kind, kind of `to`.
    pub fn unpack(i: u32, a: Args) void {
        store(a.n[1], a.p[1], i, value(a.n[0], a.p[0], i));
    }

    /// Per row: 1 / sqrt(mean of squares + f0). p: x, out.
    /// n: width (a multiple of 4), rows that lie side by side, length of such
    /// a line.
    pub fn row_rms(i: u32, a: Args) void {
        const x = at(@Vector(4, f32), a.p[0] + 4 * (@as(u64, i / a.n[1]) * a.n[2] + i % a.n[1] * a.n[0]));
        var sums: @Vector(4, f32) = @splat(0);
        for (0..a.n[0] / 4) |k| {
            const four = x[k];
            sums += four * four;
        }
        at(f32, a.p[1])[i] = 1 / @sqrt(@reduce(.Add, sums) / f(a.n[0]) + a.f[0]);
    }

    /// Per row of `width` f32: mean, then 1 / sqrt(variance + f0), two values.
    /// p: x, out. n: width.
    pub fn row_moments(i: u32, a: Args) void {
        const x = at(f32, a.p[0] + 4 * @as(u64, i) * a.n[0]);
        var sum: f32 = 0;
        for (0..a.n[0]) |k| sum += x[k];
        const mean = sum / f(a.n[0]);
        var squares: f32 = 0;
        for (0..a.n[0]) |k| squares += (x[k] - mean) * (x[k] - mean);
        at(f32, a.p[1])[2 * i] = mean;
        at(f32, a.p[1])[2 * i + 1] = 1 / @sqrt(squares / f(a.n[0]) + a.f[0]);
    }

    /// out = x * rms[row] * gain[column] * scale[column].
    /// p: x, rms, gain, scale (0: none), out. n: width, kind of out.
    pub fn scaled(i: u32, a: Args) void {
        const c = i % a.n[0];
        var y = at(f32, a.p[0])[i] * at(f32, a.p[1])[i / a.n[0]] * at(f32, a.p[2])[c];
        if (a.p[3] != 0) y *= at(f32, a.p[3])[c];
        store(a.n[1], a.p[4], i, y);
    }

    /// out = (x - mean[row]) * inverse[row] * scale[column].
    /// p: x, moments, scale, out. n: width, kind of out.
    pub fn centred(i: u32, a: Args) void {
        const row = i / a.n[0];
        const m = at(f32, a.p[1]);
        store(a.n[1], a.p[3], i, (at(f32, a.p[0])[i] - m[2 * row]) * m[2 * row + 1] * at(f32, a.p[2])[i % a.n[0]]);
    }

    /// x += y * rms[row] * gain[column] * gate[column].
    /// p: x, y, rms, gain, gate (0: none). n: width.
    pub fn add_scaled(i: u32, a: Args) void {
        const c = i % a.n[0];
        var y = at(f32, a.p[1])[i] * at(f32, a.p[2])[i / a.n[0]] * at(f32, a.p[3])[c];
        if (a.p[4] != 0) y *= at(f32, a.p[4])[c];
        at(f32, a.p[0])[i] += y;
    }

    /// x += y. p: x, y.
    pub fn add(i: u32, a: Args) void {
        at(f32, a.p[0])[i] += at(f32, a.p[1])[i];
    }

    /// Adds a row to every row. p: x, bias. n: width.
    pub fn bias(i: u32, a: Args) void {
        at(f32, a.p[0])[i] += at(f32, a.p[1])[i % a.n[0]];
    }

    /// From one kind to another. p: from, to. n: kind, kind of `to`.
    pub fn convert(i: u32, a: Args) void {
        store(a.n[1], a.p[1], i, load(a.n[0], a.p[0], i));
    }

    /// Queries or keys, normed and turned, sorted by head.
    /// out[head][token][lane]. p: x, rms (0: none), gain, turns, out.
    /// n: lanes, heads, first lane in a line, length of a line, tokens, kind.
    /// turns[token][lane / 2] = cosine, sine; 0: values, only sorted.
    pub fn sort_heads(i: u32, a: Args) void {
        const lanes = a.n[0];
        const lane = i % lanes;
        const token = i / lanes % a.n[4];
        const head = i / lanes / a.n[4];
        const x = at(f32, a.p[0] + 4 * (@as(u64, token) * a.n[3] + a.n[2] + head * lanes));
        if (a.p[3] == 0) return store(a.n[5], a.p[4], i, x[lane]);
        var here = x[lane];
        var there = x[lane ^ 1];
        if (a.p[1] != 0) {
            const s = at(f32, a.p[1])[token * a.n[1] + head];
            here *= s * at(f32, a.p[2])[lane];
            there *= s * at(f32, a.p[2])[lane ^ 1];
        }
        const turn = at(f32, a.p[3] + 8 * (@as(u64, token) * (lanes / 2) + lane / 2));
        // (even + i odd) * (cosine + i sine)
        const y = if (lane & 1 == 0) here * turn[0] - there * turn[1] else here * turn[0] + there * turn[1];
        store(a.n[5], a.p[4], i, y);
    }

    /// The same as sort_heads with the turn of a language model, where lane k
    /// pairs with lane k + lanes / 2.
    pub fn sort_heads_split(i: u32, a: Args) void {
        const lanes = a.n[0];
        const half = lanes / 2;
        const lane = i % lanes;
        const token = i / lanes % a.n[4];
        const head = i / lanes / a.n[4];
        const x = at(f32, a.p[0] + 4 * (@as(u64, token) * a.n[3] + a.n[2] + head * lanes));
        const other = if (lane < half) lane + half else lane - half;
        const s = at(f32, a.p[1])[token * a.n[1] + head];
        const here = x[lane] * s * at(f32, a.p[2])[lane];
        const there = x[other] * s * at(f32, a.p[2])[other];
        const turn = at(f32, a.p[3] + 8 * (@as(u64, token) * half + lane % half));
        store(a.n[5], a.p[4], i, if (lane < half) here * turn[0] - there * turn[1] else here * turn[0] + there * turn[1]);
    }

    /// Per query: scores to weights that sum to one. scores[key][query].
    /// p: scores (f32), out. n: keys, queries, kind of out, keys seen by
    /// query 0 (0: all; otherwise each next query sees one more). f0: scale.
    /// Several heads lie one after the other: an item is a query of a head.
    pub fn softmax(i: u32, a: Args) void {
        const queries = a.n[1];
        const q = i % queries;
        const from = @as(u64, i / queries) * a.n[0] * queries;
        const s = at(f32, a.p[0] + 4 * from);
        const to = a.p[1] + (if (a.n[2] == 0) @as(u64, 4) else 2) * from;
        const seen = if (a.n[3] == 0) a.n[0] else @min(a.n[0], a.n[3] + q);
        var most: f32 = -3.0e38;
        var at_: u32 = q;
        for (0..seen) |_| {
            most = @max(most, s[at_]);
            at_ += queries;
        }
        var sum: f32 = 0;
        at_ = q;
        for (0..seen) |_| {
            sum += exp((s[at_] - most) * a.f[0]);
            at_ += queries;
        }
        const inverse = 1 / sum;
        at_ = q;
        for (0..a.n[0]) |k| {
            store(a.n[2], to, at_, if (k < seen) exp((s[at_] - most) * a.f[0]) * inverse else 0);
            at_ += queries;
        }
    }

    /// out = silu(x) * y. p: x, y, out. n: kind of out.
    pub fn gated(i: u32, a: Args) void {
        store(a.n[0], a.p[2], i, silu(at(f32, a.p[0])[i]) * at(f32, a.p[1])[i]);
    }

    // Pictures: [y][x][channel].

    /// Sums for a group norm, for one line of the picture and one group: two
    /// values. p: x, out. n: width, channels, groups, kind of x, first line.
    /// An item is line * groups + group. f0 is taken off each value first.
    pub fn group_sums(i: u32, a: Args) void {
        const groups = a.n[2];
        const channels = a.n[1];
        const size = channels / groups;
        const first = (a.n[4] + i / groups) * a.n[0] * channels + i % groups * size;
        var sum: f32 = 0;
        var squares: f32 = 0;
        for (0..a.n[0]) |x| {
            const here = first + @as(u32, @intCast(x)) * channels;
            for (0..size) |c| {
                const v = load(a.n[3], a.p[0], here + @as(u32, @intCast(c)));
                sum += v;
                squares += v * v;
            }
        }
        at(f32, a.p[1])[2 * i] = sum;
        at(f32, a.p[1])[2 * i + 1] = squares;
    }

    /// What a 3x3 convolution reads, laid out as rows of a matrix:
    /// out[pixel][9][channel], zeros outside. With `norm` each value is
    /// normed by its group and goes through silu.
    /// p: x, norm (0: none), out.
    ///   norm[channel] = factor, shift: value * factor + shift, then silu
    /// n: width and height of x, channels, kind of x, first line of the
    ///    result, step (2: every second pixel, padded right and below only),
    ///    zoom (2: every pixel of x counts four times), width of the result,
    ///    kind of out.
    pub fn around(i: u32, a: Args) void {
        const channels = a.n[2];
        const c = i % channels;
        const place = i / channels % 9;
        const pixel = i / channels / 9;
        const step = a.n[5];
        const pad: u32 = if (step == 1) 1 else 0;
        const zoom: u32 = a.n[6];
        // One more than the place, so that it stays above zero.
        const y = (a.n[4] + pixel / a.n[7]) * step + place / 3 + 1 - pad;
        const x = pixel % a.n[7] * step + place % 3 + 1 - pad;
        var v: f32 = 0;
        if (y >= 1 and x >= 1 and y <= a.n[1] * zoom and x <= a.n[0] * zoom) {
            v = load(a.n[3], a.p[0], (((y - 1) / zoom) * a.n[0] + (x - 1) / zoom) * channels + c);
            if (a.p[1] != 0) {
                const norm = at(f32, a.p[1]);
                v = silu(v * norm[2 * c] + norm[2 * c + 1]);
            }
        }
        store(a.n[8], a.p[2], i, v);
    }

    /// The weights of a convolution as `around` lays out what they meet:
    /// out[output][place][input]. p: from[output][input][place], to.
    /// n: inputs, places, kind, kind of to.
    pub fn filter(i: u32, a: Args) void {
        const inputs = a.n[0];
        const places = a.n[1];
        const c = i % inputs;
        const place = i / inputs % places;
        const o = i / inputs / places;
        store(a.n[3], a.p[1], i, load(a.n[2], a.p[0], (o * inputs + c) * places + place));
    }

    /// out = value * factor + shift by channel. p: x, norm, out.
    /// n: channels, kind of x, kind of out.
    pub fn normed(i: u32, a: Args) void {
        const norm = at(f32, a.p[1]);
        const c = i % a.n[0];
        store(a.n[2], a.p[2], i, load(a.n[1], a.p[0], i) * norm[2 * c] + norm[2 * c + 1]);
    }

    /// to = from + bias[channel] (+ other). p: from (f32), bias, other (0:
    /// none), to. n: channels, kind of other, kind of to.
    pub fn finish(i: u32, a: Args) void {
        var y = at(f32, a.p[0])[i] + at(f32, a.p[1])[i % a.n[0]];
        if (a.p[2] != 0) y += load(a.n[1], a.p[2], i);
        store(a.n[2], a.p[3], i, y);
    }

    /// Products of matrices whose sides do not fit tiles.sig, slowly:
    /// out[row][column] = sum of x[row][k] * w[column][k] (f32).
    /// p: x, w, out. n: inner size, columns, kind of x and w, length of an
    /// x row, w column, out row.
    pub fn product(i: u32, a: Args) void {
        const row = i / a.n[1];
        const column = i % a.n[1];
        var sum: f32 = 0;
        const x = row * a.n[3];
        const w = column * a.n[4];
        for (0..a.n[0]) |k| sum += load(a.n[2], a.p[0], x + @as(u32, @intCast(k))) * load(a.n[2], a.p[1], w + @as(u32, @intCast(k)));
        at(f32, a.p[2])[row * a.n[5] + column] = sum;
    }
};

pub const Kernel = enum {
    unpack,
    row_rms,
    row_moments,
    scaled,
    centred,
    add_scaled,
    add,
    bias,
    convert,
    sort_heads,
    sort_heads_split,
    softmax,
    gated,
    group_sums,
    around,
    filter,
    normed,
    finish,
    product,
};

fn Entry(comptime k: Kernel) type {
    return struct {
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, f0: f32, f1: f32, items: u32) callconv(.kernel) void {
            const thread = asm ("mov.u32 %[r], %%tid.x;"
                : [r] "=r" (-> u32),
            );
            const group = asm ("mov.u32 %[r], %%ctaid.x;"
                : [r] "=r" (-> u32),
            );
            const i = group * block + thread;
            if (i >= items) return;
            @call(.always_inline, @field(list, @tagName(k)), .{ i, Args{ .p = .{ p0, p1, p2, p3, p4, p5 }, .n = .{ n0, n1, n2, n3, n4, n5, n6, n7, n8, n9 }, .f = .{ f0, f1 } } });
        }
    };
}

/// The kernels of tiles.sig; the last parameter is not used.
pub const Tile = enum { multiply_brain, multiply_half, attend_brain, attend_half };

fn TileEntry(comptime k: Tile) type {
    return struct {
        const words = switch (k) {
            .multiply_brain, .multiply_half => tiles.Product.words,
            else => tiles.Attention.words,
        };
        var shared: [words]u16 align(16) addrspace(.shared) = undefined;
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, f0: f32, f1: f32, _: u32) callconv(.kernel) void {
            const thread = asm ("mov.u32 %[r], %%tid.x;"
                : [r] "=r" (-> u32),
            );
            const group = asm ("mov.u32 %[r], %%ctaid.x;"
                : [r] "=r" (-> u32),
            );
            const a: Args = .{ .p = .{ p0, p1, p2, p3, p4, p5 }, .n = .{ n0, n1, n2, n3, n4, n5, n6, n7, n8, n9 }, .f = .{ f0, f1 } };
            @setEvalBranchQuota(100_000);
            switch (k) {
                .multiply_brain => tiles.product(true, thread, group, a, &shared),
                .multiply_half => tiles.product(false, thread, group, a, &shared),
                .attend_brain => tiles.attention(true, thread, group, a, &shared),
                .attend_half => tiles.attention(false, thread, group, a, &shared),
            }
        }
    };
}

comptime {
    if (card) for (@import("std").enums.values(Kernel)) |k| {
        @export(&Entry(k).start, .{ .name = "sbai_" ++ @tagName(k) });
    };
    if (card) for (@import("std").enums.values(Tile)) |k| {
        @export(&TileEntry(k).start, .{ .name = "sbai_" ++ @tagName(k) });
    };
}
