//! The small programs that run on the graphics card between the matrix
//! products, in Sig. The same source runs on the processor: the tests, and
//! the comparison with the reference numbers, go through exactly this code.
//!
//! Each kernel makes one thing for one item (one value, or one row) and never
//! waits for another item, so there is nothing shared and no barrier; tiles.sig
//! has those in which threads work together. All have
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
/// `i8`, `f8` (four bits of exponent, three of mantissa: E4M3) and `f8_wide`
/// (five and two: E5M2) have scales beside them, and so have those of 4 bits;
/// see `unpack`. `f4` is a sign, two bits of exponent and one of mantissa, two
/// to a byte and the first one high; `nf4` lies the same way and counts in
/// `normal_steps`. `u4_halves` are whole numbers from 0 on: the first half of
/// them in the low parts of the bytes, the second half in the high parts.
pub const Type = enum(u32) { f32, f16, bf16, q8_0, q6_k, i8, f8, f8_wide, f4, nf4, u4_halves };

/// What stands beside the numbers.
pub const Beside = enum(u32) {
    /// Scales in f32, one for so many values; and what is taken off after
    /// them, if there is a second row.
    plain,
    /// Scales in E4M3 for 16 values of a row each, in the order of cuBLAS'
    /// tiles; see `tiled`.
    small,
    /// Powers of two for 32 values of a row each, as f32 has its exponent, in
    /// the same order.
    powers,
    /// Scales that are themselves whole numbers of 8 bits, with a scale in f32
    /// for 256 of them. p: numbers, map[256 or fewer], those scales.
    nested,
};

/// The steps of bitsandbytes' NF4 (functional.py `create_normal_map`, as its
/// files hold them, "weight.quant_map").
pub const normal_steps = [16]f32{ -1.0, -0.6961928, -0.52507305, -0.39491749, -0.28444138, -0.18477343, -0.09105004, 0, 0.0795803, 0.1609302, 0.2461123, 0.33791524, 0.44070983, 0.562617, 0.72295684, 1.0 };
const small_steps = [8]f32{ 0, 0.5, 1, 1.5, 2, 3, 4, 6 };

/// Where the scale of a group of a row is: cuBLAS keeps them as a matrix whose
/// tiles of 32 rows and 4 groups are the memory of the card's 32_4_4 blocks.
/// Rows are filled up to 128, groups to 4. The rule was read from
/// Comfy-Org/comfy-kitchen, float_utils.py (Apache-2.0), and holds for the
/// numbers of Comfy-Org/z_image_turbo's NVFP4 file.
pub inline fn tiled(row: u32, group: u32, groups: u32) u32 {
    const line = (groups + 3) / 4 * 4;
    return (row / 128) * 128 * line + (group / 4) * 512 + (row % 32) * 16 + ((row % 128) / 32) * 4 + group % 4;
}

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
/// Micikevicius et al., "FP8 Formats for Deep Learning", 2022: E4M3 counts its
/// exponent from -7, has no infinity, and one pattern that is no number.
inline fn fromSmall(x: u8) f32 {
    const e: u32 = (x >> 3) & 15;
    const m: u32 = x & 7;
    const size: f32 = if (e == 0) @as(f32, @floatFromInt(m)) / 512 else if ((x & 0x7f) == 0x7f) @bitCast(@as(u32, 0x7fc00000)) else @bitCast(((e + 120) << 23) | (m << 20));
    return if ((x & 0x80) != 0) -size else size;
}
/// E5M2 is the upper half of an f16.
inline fn fromWide(x: u8) f32 {
    return fromHalf(@as(u16, x) << 8);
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

/// One value of a stored matrix, without the scale beside it if it has one.
pub inline fn value(kind: u32, data: u64, i: u32) f32 {
    if (kind == @intFromEnum(Type.q8_0)) {
        const b = at(u8, data + @as(u64, i / 32) * 34);
        const d = @as(u16, b[0]) | (@as(u16, b[1]) << 8);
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
        const low = (@as(u32, b[half * 64 + (quarter & 1) * @as(u32, 32) + lane]) >> (if (quarter >= 2) 4 else 0)) & 15;
        const high = (@as(u32, b[128 + half * 32 + lane]) >> (quarter * 2)) & 3;
        const q = @as(i32, @intCast(low | (high << 4))) - 32;
        const scale: i32 = @as(i8, @bitCast(b[192 + k / 16]));
        const d = @as(u16, b[208]) | (@as(u16, b[209]) << 8);
        return fromHalf(d) * f32From(scale * q);
    }
    if (kind == @intFromEnum(Type.i8)) return f32From(at(i8, data)[i]);
    if (kind == @intFromEnum(Type.f8)) return fromSmall(at(u8, data)[i]);
    if (kind == @intFromEnum(Type.f8_wide)) return fromWide(at(u8, data)[i]);
    if (kind == @intFromEnum(Type.f4) or kind == @intFromEnum(Type.nf4)) {
        const both = at(u8, data)[i / 2];
        const four: u32 = if (i % 2 == 0) both >> 4 else both & 15;
        if (kind == @intFromEnum(Type.nf4)) return normal_steps[four];
        const size = small_steps[four & 7];
        return if (four >= 8) -size else size;
    }
    return load(kind, data, i);
}
/// The same with what stands beside it: scales, and what is taken off. The
/// arguments are those of `unpack`.
pub inline fn scaledValue(a: Args, item: u32) f32 {
    const i = item + a.n[5];
    const whole: f32 = if (a.f[0] == 0) 1 else a.f[0];
    if (a.n[0] == @intFromEnum(Type.u4_halves)) {
        const half = a.n[6];
        const x: u32 = if (i < half) at(u8, a.p[0])[i] & 15 else at(u8, a.p[0])[i - half] >> 4;
        const group = i / a.n[2];
        const y = f(x) * at(f32, a.p[2])[group];
        return if (a.p[3] == 0) y else y - at(f32, a.p[3])[group];
    }
    const x = value(a.n[0], a.p[0], i);
    if (a.p[2] == 0) return x * whole;
    if (a.n[3] == @intFromEnum(Beside.plain)) return x * at(f32, a.p[2])[i / a.n[2]] * whole;
    if (a.n[3] == @intFromEnum(Beside.nested)) {
        const group = i / a.n[2];
        return x * (at(f32, a.p[3])[at(u8, a.p[2])[group]] * at(f32, a.p[4])[group / 256] + a.f[1]);
    }
    const width = a.n[4];
    const s = at(u8, a.p[2])[tiled(i / width, (i % width) / a.n[2], width / a.n[2])];
    if (a.n[3] == @intFromEnum(Beside.small)) return x * fromSmall(s) * whole;
    return if (s == 0) 0 else x * @as(f32, @bitCast(@as(u32, s) << 23));
}
inline fn f32From(x: i32) f32 {
    return @floatFromInt(x);
}

/// What takes numbers with this sum of squares to `length`, or `by` of the way.
pub inline fn lengthened(sum: f32, length: f32, by: f32) f32 {
    return if (sum == 0) 1 else by * (length / @sqrt(sum) - 1) + 1;
}

/// The kernels. An item is a value unless said otherwise.
pub const list = struct {
    /// Weights to numbers. p: from, to, scales or 0, a second and a third row
    /// beside them. n: kind, kind of `to`, values for each scale, `Beside`,
    /// width of a row (for `small` and `powers`), first value, half of all
    /// values (for `u4_halves`). f: a factor for all (0: none), what is added
    /// to a nested scale.
    pub fn unpack(i: u32, a: Args) void {
        store(a.n[1], a.p[1], i, scaledValue(a, i));
    }

    /// Per row: 1 / sqrt(mean of squares + f0). p: x, out.
    /// n: width (a multiple of 4), rows that lie side by side, length of such
    /// a line.
    pub fn row_rms(i: u32, a: Args) void {
        const x = at(@Vector(4, f32), a.p[0] + 4 * (@as(u64, i / a.n[1]) * a.n[2] + (i % a.n[1]) * a.n[0]));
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

    /// x += y * z. p: x, y, z.
    pub fn add_times(i: u32, a: Args) void {
        at(f32, a.p[0])[i] += at(f32, a.p[1])[i] * at(f32, a.p[2])[i];
    }

    /// x += f0 * (the Kronecker product of v and w), from row n4 of it on.
    /// p: x, v (f32), w. n: width of x, rows of w, columns of w, columns of v,
    /// first row, kind of w.
    pub fn add_kron(i: u32, a: Args) void {
        const row = i / a.n[0] + a.n[4];
        const column = i % a.n[0];
        const v = at(f32, a.p[1])[row / a.n[1] * a.n[3] + column / a.n[2]];
        at(f32, a.p[0])[i] += a.f[0] * v * load(a.n[5], a.p[2], (row % a.n[1]) * a.n[2] + column % a.n[2]);
    }

    /// Per row: its length moved to lengths[row], by f0 of the way.
    /// p: x, lengths. n: width, row of the first item.
    pub fn lengthen_rows(i: u32, a: Args) void {
        const x = at(f32, a.p[0] + 4 * @as(u64, i) * a.n[0]);
        var sum: f32 = 0;
        for (0..a.n[0]) |k| sum += x[k] * x[k];
        const by = lengthened(sum, at(f32, a.p[1])[i + a.n[1]], a.f[0]);
        for (0..a.n[0]) |k| x[k] *= by;
    }

    /// Per group of columns: the sum of its squares over some rows, added to
    /// out. p: x, out. n: width, rows, columns in a group, 1: out begins here.
    pub fn column_squares(i: u32, a: Args) void {
        const x = at(f32, a.p[0]);
        var sum: f32 = 0;
        for (0..a.n[1]) |r| for (0..a.n[2]) |c| {
            const v = x[@as(u32, @intCast(r)) * a.n[0] + i * a.n[2] + @as(u32, @intCast(c))];
            sum += v * v;
        };
        const out = at(f32, a.p[1]);
        out[i] = if (a.n[3] != 0) sum else out[i] + sum;
    }

    /// The lengths of groups of columns moved to `lengths`, by f0 of the way.
    /// p: x, the sums of column_squares, lengths. n: width, columns in a group.
    pub fn lengthen_columns(i: u32, a: Args) void {
        const c = (i % a.n[0]) / a.n[1];
        at(f32, a.p[0])[i] *= lengthened(at(f32, a.p[1])[c], at(f32, a.p[2])[c], a.f[0]);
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
        const token = (i / lanes) % a.n[4];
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
        const token = (i / lanes) % a.n[4];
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
        const first = (a.n[4] + i / groups) * a.n[0] * channels + (i % groups) * size;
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
    ///    kind of out, 1: padded on all sides whatever the step.
    pub fn around(i: u32, a: Args) void {
        const channels = a.n[2];
        const c = i % channels;
        const place = (i / channels) % 9;
        const pixel = i / channels / 9;
        const step = a.n[5];
        const pad: u32 = if (step == 1 or a.n[9] != 0) 1 else 0;
        const zoom: u32 = a.n[6];
        // One more than the place, so that it stays above zero.
        const y = (a.n[4] + pixel / a.n[7]) * step + place / 3 + 1 - pad;
        const x = (pixel % a.n[7]) * step + place % 3 + 1 - pad;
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
        const place = (i / inputs) % places;
        const o = i / inputs / places;
        store(a.n[3], a.p[1], i, load(a.n[2], a.p[0], (o * inputs + c) * places + place));
    }

    /// out = value * factor + shift by channel, then silu if wanted.
    /// p: x, norm, out. n: channels, kind of x, kind of out, silu.
    pub fn normed(i: u32, a: Args) void {
        const norm = at(f32, a.p[1]);
        const c = i % a.n[0];
        const v = load(a.n[1], a.p[0], i) * norm[2 * c] + norm[2 * c + 1];
        store(a.n[2], a.p[2], i, if (a.n[3] != 0) silu(v) else v);
    }

    /// to = (from + bias[channel] (+ other * f1)) * f0; a factor of 0 is 1.
    /// p: from (f32), bias, other (0: none), to. n: channels, kind of other,
    /// kind of to, 1: nothing below 0.
    pub fn finish(i: u32, a: Args) void {
        var y = at(f32, a.p[0])[i] + at(f32, a.p[1])[i % a.n[0]];
        if (a.p[2] != 0) y += load(a.n[1], a.p[2], i) * orOne(a.f[1]);
        if (a.n[3] != 0) y = @max(y, 0);
        store(a.n[2], a.p[3], i, y * orOne(a.f[0]));
    }
    inline fn orOne(x: f32) f32 {
        return if (x == 0) 1 else x;
    }

    /// Two pictures of one size as one: the channels of the second behind
    /// those of the first. p: first, second, out. n: channels of the first,
    /// of the second, kind of all.
    pub fn join(i: u32, a: Args) void {
        const deep = a.n[0] + a.n[1];
        const c = i % deep;
        const pixel = i / deep;
        store(a.n[2], a.p[2], i, if (c < a.n[0]) load(a.n[2], a.p[0], pixel * a.n[0] + c) else load(a.n[2], a.p[1], pixel * a.n[1] + c - a.n[0]));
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
    // For video (src/video_gen): what its models do otherwise.

    /// out = (x - mean[row]) * inverse[row] * scale[column] + shift[column].
    /// The first rows can have a scale and shift of their own.
    /// p: x, moments, shift and scale (one after the other), out, the same
    /// two for the first rows. n: width, kind of out, first rows.
    pub fn shifted(i: u32, a: Args) void {
        const w = a.n[0];
        const row = i / w;
        const c = i % w;
        const m = at(f32, a.p[1]);
        const s = at(f32, if (row < a.n[2]) a.p[4] else a.p[2]);
        store(a.n[1], a.p[3], i, (at(f32, a.p[0])[i] - m[2 * row]) * m[2 * row + 1] * s[w + c] + s[c]);
    }

    /// x += y * gate[column]. p: x, y, gate, gate of the first rows.
    /// n: width, first rows.
    pub fn add_gated(i: u32, a: Args) void {
        const g = at(f32, if (i / a.n[0] < a.n[1]) a.p[3] else a.p[2]);
        at(f32, a.p[0])[i] += at(f32, a.p[1])[i] * g[i % a.n[0]];
    }

    /// out = gelu(x + bias[column]) * y, gelu as with tanh.
    /// p: x, bias (0: none), y (0: none), out. n: width, kind of out.
    pub fn gelu(i: u32, a: Args) void {
        var x = at(f32, a.p[0])[i];
        if (a.p[1] != 0) x += at(f32, a.p[1])[i % a.n[0]];
        // x / 2 * (1 + tanh z) = x / (1 + e^(-2z))
        const z = 0.7978845608028654 * (x + 0.044715 * x * x * x);
        var y = x / (1 + exp(-2 * z));
        if (a.p[2] != 0) y *= at(f32, a.p[2])[i];
        store(a.n[1], a.p[3], i, y);
    }

    /// The same with the exact gelu, x times the share of a normal
    /// distribution below x. The error function by Abramowitz and Stegun,
    /// "Handbook of Mathematical Functions", 7.1.26, to 1.5e-7.
    /// p: x, bias (0: none), y (0: none), out. n: width, kind of out.
    pub fn gelu_exact(i: u32, a: Args) void {
        var x = at(f32, a.p[0])[i];
        if (a.p[1] != 0) x += at(f32, a.p[1])[i % a.n[0]];
        const z = @abs(x) * 0.7071067811865476;
        const t = 1 / (1 + 0.3275911 * z);
        // Half of what lies outside -z..z.
        const tail = 0.5 * t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429)))) * exp(-z * z);
        var y = x * (if (x < 0) tail else 1 - tail);
        if (a.p[2] != 0) y *= at(f32, a.p[2])[i];
        store(a.n[1], a.p[3], i, y);
    }

    /// Per query of a head: scores and what the distance adds to them, to
    /// weights that sum to one. Behind the last key come zeros.
    /// p: scores[head][query][key], by distance[head][key - query + queries - 1],
    /// out[head][query][line]. n: keys, queries, line, kind of out.
    pub fn soften(i: u32, a: Args) void {
        const keys = a.n[0];
        const head = i / a.n[1];
        const query = i % a.n[1];
        const s = at(f32, a.p[0] + 4 * @as(u64, i) * keys);
        const near = at(f32, a.p[1] + 4 * (@as(u64, head) * (keys + a.n[1] - 1) + a.n[1] - 1 - query));
        var most: f32 = -3.0e38;
        for (0..keys) |k| most = @max(most, s[k] + near[k]);
        var sum: f32 = 0;
        for (0..keys) |k| sum += exp(s[k] + near[k] - most);
        const inverse = 1 / sum;
        const to = a.p[2] + (if (a.n[3] == 0) @as(u64, 4) else 2) * @as(u64, i) * a.n[2];
        for (0..a.n[2]) |k| store(a.n[3], to, @intCast(k), if (k < keys) exp(s[k] + near[k] - most) * inverse else 0);
    }

    /// Rows to columns: out[column][row], zeros behind the last row.
    /// p: x, out. n: rows, columns, length of an out line, kind, kind of out.
    pub fn turned(i: u32, a: Args) void {
        const row = i % a.n[2];
        store(a.n[4], a.p[1], i, if (row < a.n[0]) load(a.n[3], a.p[0], row * a.n[1] + i / a.n[2]) else 0);
    }

    /// Per pixel: its channels made one length times gain[channel], then silu
    /// if wanted. p: x, gain, out. n: channels, kind of x, kind of out, silu.
    pub fn pixel_norm(i: u32, a: Args) void {
        const channels = a.n[0];
        const from = i * channels;
        const gain = at(f32, a.p[1]);
        var squares: f32 = 0;
        for (0..channels) |c| {
            const v = load(a.n[1], a.p[0], from + @as(u32, @intCast(c)));
            squares += v * v;
        }
        const by = 1 / @sqrt(squares / f(channels) + 1e-20);
        for (0..channels) |c| {
            const k = from + @as(u32, @intCast(c));
            const v = load(a.n[1], a.p[0], k) * by * gain[c];
            store(a.n[2], a.p[2], k, if (a.n[3] != 0) silu(v) else v);
        }
    }

    /// `around` for a convolution over three pictures, the last the newest:
    /// out[pixel][picture][place][channel]. p: the pictures (0: nothing but
    /// zeros), out. n: width and height, channels, kind of the pictures,
    /// first line, side (3 or 1), kind of out.
    pub fn around_time(i: u32, a: Args) void {
        const channels = a.n[2];
        const side = a.n[5];
        const places = side * side;
        const c = i % channels;
        const place = (i / channels) % places;
        const picture = (i / channels / places) % 3;
        const pixel = i / channels / places / 3;
        // One more than the place, so that it stays above zero.
        const y = a.n[4] + pixel / a.n[0] + place / side + 1 - side / 2;
        const x = pixel % a.n[0] + place % side + 1 - side / 2;
        const from = a.p[picture];
        var v: f32 = 0;
        if (from != 0 and y >= 1 and x >= 1 and y <= a.n[1] and x <= a.n[0]) v = load(a.n[3], from, ((y - 1) * a.n[0] + x - 1) * channels + c);
        store(a.n[6], a.p[3], i, v);
    }

    /// Adds a picture to a larger one, whose channels become places and times.
    /// p: x, the smaller picture. n: width and channels of x, channels of the
    /// smaller one, side factor, time factor, which of the times, kind.
    pub fn add_spread(i: u32, a: Args) void {
        const wide = a.n[0];
        const deep = a.n[1];
        const side = a.n[3];
        const o = i % deep;
        const x = (i / deep) % wide;
        const y = i / deep / wide;
        const k = ((o * a.n[4] + a.n[5]) * side + y % side) * side + x % side;
        const again = deep * a.n[4] * side * side / a.n[2];
        const v = load(a.n[6], a.p[1], (y / side * (wide / side) + x / side) * a.n[2] + k / again);
        store(a.n[6], a.p[0], i, load(a.n[6], a.p[0], i) + v);
    }

    /// The other way: adds the means of places and times of a larger picture.
    /// p: x, the larger pictures (0: nothing but zeros). n: width and
    /// channels of x, channels of the larger ones, side factor, time factor
    /// (1 or 2), kind.
    pub fn add_mean(i: u32, a: Args) void {
        const wide = a.n[0];
        const deep = a.n[1];
        const side = a.n[3];
        const factor = a.n[4] * side * side;
        const size = a.n[2] * factor / deep;
        const o = i % deep;
        const x = (i / deep) % wide;
        const y = i / deep / wide;
        var sum: f32 = 0;
        for (0..size) |g| {
            const k = o * size + @as(u32, @intCast(g));
            const within = k % factor;
            const from = a.p[1 + within / (side * side)];
            if (from == 0) continue;
            const v = y * side + (within / side) % side;
            const u = x * side + within % side;
            sum += load(a.n[5], from, (v * wide * side + u) * a.n[2] + k / factor);
        }
        store(a.n[5], a.p[0], i, load(a.n[5], a.p[0], i) + sum / f(size));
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
    shifted,
    add_gated,
    gelu,
    soften,
    turned,
    pixel_norm,
    around_time,
    add_spread,
    add_mean,
    join,
    gelu_exact,
    add_times,
    add_kron,
    lengthen_rows,
    column_squares,
    lengthen_columns,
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
pub const Tile = enum { multiply_brain, multiply_half, attend_brain, attend_half, convolve_half, attend_half_64 };

fn TileEntry(comptime k: Tile) type {
    return struct {
        const words = switch (k) {
            .multiply_brain, .multiply_half => tiles.Product.words,
            .attend_brain, .attend_half => tiles.Attention.words,
            .convolve_half => tiles.Convolution.words,
            .attend_half_64 => tiles.AttentionOf(64).words,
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
                .multiply_brain => tiles.product(true, tiles.Product, thread, group, a, &shared),
                .multiply_half => tiles.product(false, tiles.Product, thread, group, a, &shared),
                .attend_brain => tiles.attention(true, tiles.Attention, thread, group, a, &shared),
                .attend_half => tiles.attention(false, tiles.Attention, thread, group, a, &shared),
                .attend_half_64 => tiles.attention(false, tiles.AttentionOf(64), thread, group, a, &shared),
                .convolve_half => tiles.product(false, tiles.Convolution, thread, group, a, &shared),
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
