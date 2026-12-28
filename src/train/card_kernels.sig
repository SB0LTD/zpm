//! What the graphics card runs when a model learns, in Sig. The same source
//! runs on the processor for the tests: card_play.sig plays the threads.
//!
//! The kernels here make one thing for each item and wait for nobody;
//! card_teams.sig has those in which 128 threads work together.
//!
//! Matrices that the products read are bf16, with lines of a multiple of 16
//! numbers and zeros past the end; sums and all that is added up are f32.
//!
//! card_kernels.ptx is this file as PTX. After a change, make it again:
//!
//!   sig build-obj card_kernels.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=card_kernels.ptx
//!
//! and put the line in front that the test in card_test.sig then asks for.
const builtin = @import("builtin");
pub const card = builtin.cpu.arch == .nvptx64;
const teams = @import("card_teams.sig");
const random = @import("random.sig");

pub const block = 256;
pub const none = 0xffffffff;

pub const Args = extern struct {
    p: [8]u64 = @splat(0),
    n: [12]u32 = @splat(0),
    f: [9]f32 = @splat(0),
};
/// Args from tuples of numbers; the rest is 0.
pub fn args(p: anytype, n: anytype, f: anytype) Args {
    var a: Args = .{};
    inline for (0..p.len) |i| a.p[i] = p[i];
    inline for (0..n.len) |i| a.n[i] = @intCast(n[i]);
    inline for (0..f.len) |i| a.f[i] = @floatCast(f[i]);
    return a;
}
/// The halves of a number of 64 bits.
pub fn lower(x: u64) u32 {
    return @truncate(x);
}
pub fn upper(x: u64) u32 {
    return @truncate(x >> 32);
}
/// How numbers lie in memory.
pub const Type = enum(u32) { f32, bf16, f16, q4_0 };
/// The length of a line of a matrix for the products.
pub inline fn lineOf(cols: usize) usize {
    return (cols + 15) / 16 * 16;
}

pub inline fn at(comptime T: type, address: u64) if (card) [*]addrspace(.global) T else [*]T {
    return @ptrFromInt(address);
}
inline fn real(x: u32) f32 {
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
/// As bf16, up or down by a chance that keeps the mean right, the same for
/// each place at all times. Weights that learn move by less than a step of
/// bf16; rounded to the nearest, most of them would seem to stand still. A
/// number that bf16 holds stays what it is.
pub inline fn spread(x: f32, i: u32) u16 {
    var r = (i +% 1) *% 0x9e3779b9;
    r = (r ^ (r >> 15)) *% 0x85ebca6b;
    return @truncate((@as(u32, @bitCast(x)) +% (r >> 16)) >> 16);
}
inline fn load(kind: u32, address: u64, i: u64) f32 {
    if (kind == @backingInt(Type.f32)) return at(f32, address)[i];
    const x = at(u16, address)[i];
    return if (kind == @backingInt(Type.bf16)) fromBrain(x) else @as(f16, @bitCast(x));
}
inline fn store(kind: u32, address: u64, i: u64, x: f32) void {
    if (kind == @backingInt(Type.f32)) at(f32, address)[i] = x else at(u16, address)[i] = toBrain(x);
}
pub inline fn exp(x: f32) f32 {
    if (!card) return @exp(x);
    // 2^x is the card's own instruction, right to about 2 in the last place.
    const y = x * 1.4426950408889634;
    return asm ("ex2.approx.f32 %[r], %[x];"
        : [r] "=r" (-> f32),
        : [x] "r" (y),
    );
}
pub inline fn sigmoid(x: f32) f32 {
    return 1 / (1 + exp(-x));
}
/// 2 sqrt(2 / pi), and the share of the cube: GELU by tanh is x sigmoid(steep
/// (x + cube x^3)).
const steep = 1.5957691216057308;
const cube = 0.044715;
pub inline fn log(x: f32) f32 {
    if (!card) return @log(x);
    return 0.6931471805599453 * asm ("lg2.approx.f32 %[r], %[x];"
        : [r] "=r" (-> f32),
        : [x] "r" (x),
    );
}
/// What is added to the scores of a row so that the largest sum is a word
/// drawn by its chance: -log(-log(u)), after Gumbel. As `random.unit`, in 24 bits.
pub inline fn luck(key: u64, i: u32) f32 {
    const u = (real(@truncate(random.mix(key, i) >> 40)) + 0.5) * 0x1p-24;
    return -log(-log(u));
}
pub inline fn whole(low: u32, high: u32) u64 {
    return low | (@as(u64, high) << 32);
}

/// The kernels. An item is a value unless said otherwise.
pub const list = struct {
    /// A stored matrix as the products read it. p: from, to. n: kind,
    /// columns, length of a line of `from` and of `to`, 1 to `spread`.
    pub fn convert(i: u32, a: Args) void {
        const c = i % a.n[3];
        const row: u64 = i / a.n[3];
        var x: f32 = 0;
        if (c < a.n[1]) {
            x = load(a.n[0], a.p[0], row * a.n[2] + c);
        }
        at(u16, a.p[1])[i] = if (a.n[4] != 0) spread(x, i) else toBrain(x);
    }
    /// Eight weights of 4 bits (q4_0: blocks of 32 numbers) as the products
    /// read them. p: from, to.
    pub fn widen(i: u32, a: Args) void {
        const b = at(u16, a.p[0] + 18 * @as(u64, i / 4));
        const scale: f32 = @as(f16, @bitCast(b[0]));
        const part = b + 1 + (i % 2) * 4;
        const shift: u5 = @intCast((i % 4) / 2 * 4);
        var out: @Vector(4, u32) = undefined;
        inline for (0..4) |k| {
            const two = @as(u32, part[k]) >> shift;
            const x = @as(f32, @floatFromInt(@as(i32, @intCast(two & 15)) - 8)) * scale;
            const y = @as(f32, @floatFromInt(@as(i32, @intCast((two >> 8) & 15)) - 8)) * scale;
            out[k] = @as(u32, toBrain(x)) | (@as(u32, toBrain(y)) << 16);
        }
        at(@Vector(4, u32), a.p[1])[i] = out;
    }
    /// The same for weights of 8 bits: blocks of a scale (f16) and 32 numbers.
    pub fn widen_8(i: u32, a: Args) void {
        const b = at(u16, a.p[0] + 34 * @as(u64, i / 4));
        const scale: f32 = @as(f16, @bitCast(b[0]));
        const part = b + 1 + (i % 4) * 4;
        var out: @Vector(4, u32) = undefined;
        inline for (0..4) |k| {
            const two = @as(u32, part[k]);
            const x = @as(f32, @floatFromInt(@as(i32, @bitCast(two << 24)) >> 24)) * scale;
            const y = @as(f32, @floatFromInt(@as(i32, @bitCast(two << 16)) >> 24)) * scale;
            out[k] = @as(u32, toBrain(x)) | (@as(u32, toBrain(y)) << 16);
        }
        at(@Vector(4, u32), a.p[1])[i] = out;
    }
    /// The same for q6_k: blocks of 256 numbers in 210 bytes, that is 128 of
    /// low halves, 64 of high quarters, 16 scales and an f16. The eight share
    /// their scale and lie side by side.
    pub fn widen_6(i: u32, a: Args) void {
        const b = at(u16, a.p[0] + 210 * @as(u64, i / 32));
        const place = i % 32;
        const half = place / 16;
        const quarter = (place % 16) / 4;
        const lane = (place % 4) * 4;
        const low = b + half * 32 + (quarter % 2) * 16 + lane;
        const high = b + 64 + half * 16 + lane;
        const low_shift: u5 = @intCast(quarter / 2 * 4);
        const high_shift: u5 = @intCast(quarter * 2);
        const own = @as(u32, b[96 + place / 4]) >> @as(u5, @intCast(((place / 2) % 2) * 8));
        const scale = @as(f32, @floatFromInt(@as(i32, @bitCast(own << 24)) >> 24)) * @as(f32, @as(f16, @bitCast(b[104])));
        var out: @Vector(4, u32) = undefined;
        inline for (0..4) |k| {
            const l = @as(u32, low[k]) >> low_shift;
            const h = @as(u32, high[k]) >> high_shift;
            const x = @as(f32, @floatFromInt(@as(i32, @intCast((l & 15) | ((h & 3) << 4))) - 32)) * scale;
            const y = @as(f32, @floatFromInt(@as(i32, @intCast(((l >> 8) & 15) | (((h >> 8) & 3) << 4))) - 32)) * scale;
            out[k] = @as(u32, toBrain(x)) | (@as(u32, toBrain(y)) << 16);
        }
        at(@Vector(4, u32), a.p[1])[i] = out;
    }
    /// 32 numbers of a matrix that lie side by side, with what an adapter adds
    /// to them, as they are after an export: rounded to q4_0 or q8_0, with a
    /// scale for all 32. p: weight, what is added (f32; 0: nothing), out
    /// (bf16), all without gaps. n: kind of the weight, 4 or 8 bits.
    pub fn practise(i: u32, a: Args) void {
        const first = @as(u64, i) * 32;
        var peak: f32 = 0;
        inline for (0..32) |k| {
            const x = withMore(&a, first + k);
            if (@abs(x) > @abs(peak)) peak = x;
        }
        const four = a.n[1] == 4;
        const d: f32 = if (four) peak / -8 else @abs(peak) / 127;
        const over: f32 = if (d != 0) 1 / d else 0;
        const scale: f32 = @as(f16, @floatCast(d));
        inline for (0..32) |k| {
            const y = withMore(&a, first + k) * over;
            const level: f32 = if (four) @trunc(@min(15, @max(0, y + 8.5))) - 8 else @round(y);
            at(u16, a.p[2])[first + k] = toBrain(level * scale);
        }
    }
    /// 16 numbers side by side as `practise` has them: their largest. p:
    /// weight, what is added, out (f32). n: kind of the weight.
    pub fn peaks(i: u32, a: Args) void {
        const first = @as(u64, i) * 16;
        var peak: f32 = 0;
        inline for (0..16) |k| {
            const x = @abs(withMore(&a, first + k));
            // (what is no number stays)
            if (!(x <= peak)) peak = x;
        }
        at(f32, a.p[2])[i] = peak;
    }
    /// The scale of a group from the peaks of its parts, as a file holds it
    /// (export/small_formats.sig `Row.stored` and `real`). p: peaks, out, the
    /// largest number of all (0: not needed). n: parts of a group, what it
    /// becomes: 0 the peak itself, 1 a number in bf16, 2 FP8 with the scale
    /// of the whole matrix, 3 a power of two. f: the largest code.
    pub fn spans(i: u32, a: Args) void {
        const from = at(f32, a.p[0]) + @as(u64, i) * a.n[0];
        var peak: f32 = 0;
        for (0..a.n[0]) |k| {
            const x = from[k];
            if (!(x <= peak)) peak = x;
        }
        at(f32, a.p[1])[i] = switch (a.n[1]) {
            1 => blk: {
                const x = fromBrain(toBrain(peak / a.f[0]));
                break :blk if (x == 0) 0.0078125 else x;
            },
            2 => blk: {
                const all = 448.0 * 6.0 / @max(at(f32, a.p[2])[0], 1.17549435e-38);
                const global: f32 = if (all <= 3.4028234e38) all else 1;
                const x = small(global * (peak / 6), 3, 121, 448);
                break :blk (if (x == 0) 0.125 else x) / global;
            },
            3 => blk: {
                const below: u32 = if (a.f[0] == 6) 2 else 8;
                const power = ((@as(u32, @bitCast(peak)) +% (1 << 21)) >> 23) & 0xff;
                const kept: u32 = if (peak == 0 or power <= below) 1 else @min(power - below, 254);
                break :blk @bitCast(kept << 23);
            },
            else => peak,
        };
    }
    /// 16 numbers rounded with the scale of their group. p: weight, what is
    /// added, scales, out (bf16). n: kind of the weight, parts of 16 in a
    /// group, codes: 0 FP8, 1 whole numbers of 8 bits, 2 of 4, 3 FP4.
    pub fn squeeze(i: u32, a: Args) void {
        const first = @as(u64, i) * 16;
        const scale = at(f32, a.p[2])[i / a.n[1]];
        inline for (0..16) |k| {
            const y = withMore(&a, first + k) / scale;
            const level: f32 = switch (a.n[2]) {
                0 => small(y, 3, 121, 448),
                1 => @floatFromInt(even(@min(127, @max(-128, y)))),
                2 => @floatFromInt(even(@min(7, @max(-8, y)))),
                else => small(y, 1, 127, 6),
            };
            at(u16, a.p[3])[first + k] = toBrain(if (scale == scale) level * scale else scale);
        }
    }
    /// To the nearest whole number, of two the even one.
    inline fn even(x: f32) i32 {
        const moved: i32 = @bitCast(@as(f32, x + 12582912.0));
        return (moved & 0x007fffff) - 0x00400000;
    }
    /// The nearest number with so many bits after the point, of two the even
    /// one. `first`: the power of the smallest normal numbers, plus 127.
    inline fn small(x: f32, comptime bits: u32, comptime first: u32, comptime most: f32) f32 {
        const a: @TypeOf(@abs(x)) = @min(@abs(x), most);
        // Below them the steps are all alike.
        const lowest: f32 = @bitCast(@as(u32, first << 23));
        const fine: f32 = @bitCast(@as(u32, (first - bits) << 23));
        const down = 23 - bits;
        const b: u32 = @bitCast(a);
        const y: f32 = if (a < lowest) real(@intCast(even(a / fine))) * fine else @bitCast(((b +% ((1 << (down - 1)) - 1) +% ((b >> down) & 1)) >> down) << down);
        return if (x < 0) -y else y;
    }
    inline fn withMore(a: *const Args, i: u64) f32 {
        const x = load(a.n[0], a.p[0], i);
        return if (a.p[1] != 0) x + at(f32, a.p[1])[i] else x;
    }
    /// Per row: 1 / sqrt(mean of squares + f0). p: x, out. n: width, a
    /// multiple of 4.
    pub fn rms(i: u32, a: Args) void {
        const x = at(@Vector(4, f32), a.p[0] + 4 * @as(u64, i) * a.n[0]);
        var sums: @Vector(4, f32) = @splat(0);
        for (0..a.n[0] / 4) |k| {
            const four = x[k];
            sums += four * four;
        }
        at(f32, a.p[1])[i] = 1 / @sqrt(@reduce(.Add, sums) / real(a.n[0]) + a.f[0]);
    }
    /// out = x * rms[row] * gain[column]. p: x, rms, gain, out. n: width,
    /// kind of out, length of its line.
    pub fn scaled(i: u32, a: Args) void {
        const c = i % a.n[2];
        const row = i / a.n[2];
        store(a.n[1], a.p[3], i, if (c < a.n[0]) at(f32, a.p[0])[@as(u64, row) * a.n[0] + c] * at(f32, a.p[1])[row] * at(f32, a.p[2])[c] else 0);
    }
    /// Per row, for the way back of a norm: sum of x gain dy, times rms^3 /
    /// width. p: x, rms, gain, dy, out. n: width.
    pub fn along(i: u32, a: Args) void {
        const from = 4 * @as(u64, i) * a.n[0];
        const x = at(@Vector(4, f32), a.p[0] + from);
        const gain = at(@Vector(4, f32), a.p[2]);
        const dy = at(@Vector(4, f32), a.p[3] + from);
        var sums: @Vector(4, f32) = @splat(0);
        for (0..a.n[0] / 4) |k| sums += x[k] * gain[k] * dy[k];
        const r = at(f32, a.p[1])[i];
        at(f32, a.p[4])[i] = @reduce(.Add, sums) * r * r * r / real(a.n[0]);
    }
    /// dx = (dx +) dy gain rms - x along. p: x, rms, gain, dy, along, dx.
    /// n: width, 1 to add.
    pub fn norm_back(i: u32, a: Args) void {
        const row = i / a.n[0];
        const d = at(f32, a.p[3])[i] * at(f32, a.p[2])[i % a.n[0]] * at(f32, a.p[1])[row] - at(f32, a.p[0])[i] * at(f32, a.p[4])[row];
        const to = at(f32, a.p[5]);
        to[i] = if (a.n[1] != 0) to[i] + d else d;
    }
    /// Per column: gain's pull += sum of dy x rms. p: x, rms, dy, out.
    /// n: width, rows.
    pub fn gain_sum(i: u32, a: Args) void {
        var sum: f32 = 0;
        var k: u64 = i;
        for (0..a.n[1]) |row| {
            sum += at(f32, a.p[2])[k] * at(f32, a.p[0])[k] * at(f32, a.p[1])[row];
            k += a.n[0];
        }
        at(f32, a.p[3])[i] += sum;
    }
    /// Per row its mean, and 1 / sqrt(mean of squares around it + f0). p: x,
    /// out. n: width, a multiple of 4.
    pub fn middle(i: u32, a: Args) void {
        const x = at(@Vector(4, f32), a.p[0] + 4 * @as(u64, i) * a.n[0]);
        var sums: @Vector(4, f32) = @splat(0);
        for (0..a.n[0] / 4) |k| sums += x[k];
        const mean = @reduce(.Add, sums) / real(a.n[0]);
        sums = @splat(0);
        for (0..a.n[0] / 4) |k| {
            const four = x[k] - @as(@Vector(4, f32), @splat(mean));
            sums += four * four;
        }
        const out = at(f32, a.p[1] + 8 * @as(u64, i));
        out[0] = mean;
        out[1] = 1 / @sqrt(@reduce(.Add, sums) / real(a.n[0]) + a.f[0]);
    }
    /// out = (x - mean) by gain, bf16. p: x, what `middle` made, gain, out,
    /// what is added to each row (0: nothing). n: width, line of out.
    pub fn centred(i: u32, a: Args) void {
        const c = i % a.n[1];
        const row: u64 = i / a.n[1];
        const m = at(f32, a.p[1] + 8 * row);
        at(u16, a.p[3])[i] = if (c < a.n[0]) toBrain((at(f32, a.p[0])[row * a.n[0] + c] - m[0]) * m[1] * at(f32, a.p[2])[c] + if (a.p[4] != 0) at(f32, a.p[4])[c] else 0) else 0;
    }
    /// Per row, for the way back of `centred`: the mean of dy gain, and that
    /// of dy gain (x - mean) by^2. p: x, what `middle` made, gain, dy, out.
    /// n: width.
    pub fn middle_back(i: u32, a: Args) void {
        const from = 4 * @as(u64, i) * a.n[0];
        const x = at(@Vector(4, f32), a.p[0] + from);
        const gain = at(@Vector(4, f32), a.p[2]);
        const dy = at(@Vector(4, f32), a.p[3] + from);
        const m = at(f32, a.p[1] + 8 * @as(u64, i));
        var sums: [2]@Vector(4, f32) = @splat(@splat(0));
        for (0..a.n[0] / 4) |k| {
            const d = dy[k] * gain[k];
            sums[0] += d;
            sums[1] += d * (x[k] - @as(@Vector(4, f32), @splat(m[0])));
        }
        const out = at(f32, a.p[4] + 8 * @as(u64, i));
        out[0] = @reduce(.Add, sums[0]) / real(a.n[0]);
        out[1] = @reduce(.Add, sums[1]) / real(a.n[0]) * m[1] * m[1];
    }
    /// dx = the pull through `centred`. p: x, what `middle` made, gain, dy,
    /// what `middle_back` made, dx. n: width.
    pub fn centred_back(i: u32, a: Args) void {
        const row: u64 = i / a.n[0];
        const m = at(f32, a.p[1] + 8 * row);
        const s = at(f32, a.p[4] + 8 * row);
        at(f32, a.p[5])[i] = m[1] * (at(f32, a.p[3])[i] * at(f32, a.p[2])[i % a.n[0]] - s[0] - (at(f32, a.p[0])[i] - m[0]) * s[1]);
    }
    /// Per column: out += sum of the rows. p: x (bf16), out. n: line, rows.
    pub fn column_sums(i: u32, a: Args) void {
        var sum: f32 = 0;
        for (0..a.n[1]) |row| sum += fromBrain(at(u16, a.p[0])[row * a.n[0] + i]);
        at(f32, a.p[1])[i] += sum;
    }
    /// out = x + y. p: x (0: nothing), y, out. n0: 1 when y is taken f0 times.
    pub fn plus(i: u32, a: Args) void {
        var y = at(f32, a.p[1])[i];
        if (a.n[0] != 0) y *= a.f[0];
        at(f32, a.p[2])[i] = if (a.p[0] != 0) at(f32, a.p[0])[i] + y else y;
    }
    /// x f0 is kept between -f1 and f1 by a tanh, and divided by f0 again.
    /// p: x.
    pub fn bound(i: u32, a: Args) void {
        const x = &at(f32, a.p[0])[i];
        x.* = a.f[1] * tanh(x.* * a.f[0] / a.f[1]) / a.f[0];
    }
    /// The way back, from what `bound` made with f0 = 1. p: that, the pull on
    /// it and then on x (bf16). f0: the bound.
    pub fn bound_back(i: u32, a: Args) void {
        const y = at(f32, a.p[0])[i] / a.f[0];
        const d = &at(u16, a.p[1])[i];
        d.* = toBrain(fromBrain(d.*) * (1 - y * y));
    }
    inline fn tanh(x: f32) f32 {
        return 1 - 2 / (exp(2 * x) + 1);
    }
    /// The tanh in gelu, and what is in it: `gelu_pytorch_tanh`.
    inline fn geluTanh(x: f32) f32 {
        return tanh(0.7978845608028654 * (x + 0.044715 * x * x * x));
    }
    /// out = silu(g) u, bf16 with zeros past the width; with n0 1 gelu(g) u;
    /// without a u it is GELU (by tanh) of g.
    /// p: g, u, out.
    pub fn gate(i: u32, a: Args) void {
        const g = fromBrain(at(u16, a.p[0])[i]);
        if (a.p[1] == 0) {
            at(u16, a.p[2])[i] = toBrain(g * sigmoid(steep * (g + cube * g * g * g)));
            return;
        }
        const bent = if (a.n[0] != 0) 0.5 * g * (1 + geluTanh(g)) else g / (1 + exp(-g));
        at(u16, a.p[2])[i] = toBrain(bent * fromBrain(at(u16, a.p[1])[i]));
    }
    /// p: g, u (0: of GELU alone, and there is no du), dz (f32), dg, du.
    /// n: width, line of what is bf16, 1 for du as f32 without gaps, 1 for gelu.
    pub fn gate_back(i: u32, a: Args) void {
        const c = i % a.n[1];
        const from = @as(u64, i / a.n[1]) * a.n[0] + c;
        var dg: f32 = 0;
        var du: f32 = 0;
        if (c < a.n[0]) {
            const g = fromBrain(at(u16, a.p[0])[i]);
            const d = at(f32, a.p[2])[from];
            if (a.p[1] == 0) {
                const share = sigmoid(steep * (g + cube * g * g * g));
                at(u16, a.p[3])[i] = toBrain(d * (share + g * share * (1 - share) * steep * (1 + 3 * cube * g * g)));
                return;
            }
            const u = fromBrain(at(u16, a.p[1])[i]);
            if (a.n[3] != 0) {
                const t = geluTanh(g);
                du = d * 0.5 * g * (1 + t);
                dg = d * u * 0.5 * (1 + t + g * (1 - t * t) * 0.7978845608028654 * (1 + 0.134145 * g * g));
            } else {
                const s = 1 / (1 + exp(-g));
                du = d * g * s;
                dg = d * u * s * (1 + g * (1 - s));
            }
        }
        at(u16, a.p[3])[i] = toBrain(dg);
        if (a.p[1] == 0) return;
        if (a.n[2] == 0) {
            at(u16, a.p[4])[i] = toBrain(du);
        } else if (c < a.n[0]) at(f32, a.p[4])[from] = du;
    }
    /// Leaves numbers out by chance. p: from, to. n: columns, line of `from`,
    /// line of `to`, kind of both, 1 to add, key (low, high), limit (low,
    /// high). f0: factor of those that stay.
    pub fn drop(i: u32, a: Args) void {
        const c = i % a.n[2];
        const row: u64 = i / a.n[2];
        if (c >= a.n[0]) return store(a.n[3], a.p[1], i, 0);
        const gone = random.mix(whole(a.n[5], a.n[6]), row * a.n[0] + c) < whole(a.n[7], a.n[8]);
        var v = if (gone) 0 else load(a.n[3], a.p[0], row * a.n[1] + c) * a.f[0];
        if (a.n[4] != 0) v += load(a.n[3], a.p[1], i);
        store(a.n[3], a.p[1], i, v);
    }
    /// Sorted by head, and turned by the place in the segment:
    /// out[head][token][lane], bf16. p: x[token][head][size], turns (0: none)
    /// [place][pair]{cos, sin}, segments, out. n: size, heads, tokens, lanes,
    /// 1 to put what bf16 leaves of each number behind them all, as bf16; how
    /// many of a head's numbers are turned, from the first on (0: all), 1 when
    /// every token has its own turns.
    /// Without segments every token has its own turns, and the two of a pair
    /// lie side by side; else half a head apart.
    pub fn sort(i: u32, a: Args) void {
        const size = a.n[0];
        const lane = i % a.n[3];
        const token = (i / a.n[3]) % a.n[2];
        const head = i / a.n[3] / a.n[2];
        var y: f32 = 0;
        if (lane < size) y = turned(at(f32, a.p[0] + 4 * (@as(u64, token) * a.n[1] + head) * size), lane, size, token, a.p[1], a.p[2], 1, a.n[5], a.n[6] != 0);
        at(u16, a.p[3])[i] = toBrain(y);
        if (a.n[4] != 0) at(u16, a.p[3])[@as(u64, a.n[1]) * a.n[2] * a.n[3] + i] = toBrain(y - fromBrain(toBrain(y)));
    }
    /// Keys or values of new tokens go to their places among those that are
    /// remembered. p: from [head][token][lane], to [head][place][lane] (bf16),
    /// place of each token. n: lanes, tokens, places.
    pub fn remember(i: u32, a: Args) void {
        const token = (i / a.n[0]) % a.n[1];
        const head: u64 = i / a.n[0] / a.n[1];
        const place = at(u32, a.p[2])[token];
        at(u16, a.p[1])[(head * a.n[2] + place) * a.n[0] + i % a.n[0]] = at(u16, a.p[0])[i];
    }
    /// The way back of the turns. p: x, turns (0: none), segments, out.
    /// n: size, heads, kind of out, its line, how many are turned (0: all), 1
    /// when every token has its own turns.
    pub fn turn_back(i: u32, a: Args) void {
        const size = a.n[0];
        const c = i % a.n[3];
        const token = i / a.n[3];
        const line = size * a.n[1];
        store(a.n[2], a.p[3], i, if (c < line) turned(at(f32, a.p[0] + 4 * (@as(u64, token) * line + c / size * size)), c % size, size, token, a.p[1], a.p[2], -1, a.n[4], a.n[5] != 0) else 0);
    }
    inline fn turned(x: anytype, lane: u32, size: u32, token: u32, turns: u64, segments: u64, way: f32, some: u32, own: bool) f32 {
        if (turns == 0 or (some != 0 and lane >= some)) return x[lane];
        const half = (if (some != 0) some else size) / 2;
        if (segments == 0) {
            const t = at(f32, turns + 8 * (@as(u64, token) * half + lane / 2));
            return if (lane % 2 == 0) x[lane] * t[0] - x[lane + 1] * t[1] * way else x[lane] * t[0] + x[lane - 1] * t[1] * way;
        }
        const place = if (own) token else token -% at(u32, segments)[2 * @as(u64, token)];
        const t = at(f32, turns + 8 * (@as(u64, place) * half + lane % half));
        return if (lane < half) x[lane] * t[0] - x[lane + half] * t[1] * way else x[lane] * t[0] + x[lane - half] * t[1] * way;
    }
    /// For each head and token what the way back of attention needs: the log
    /// of the sum, and the mean pull. p: dy, y (bf16), log, out. n: size,
    /// heads, tokens, line of y.
    pub fn means(i: u32, a: Args) void {
        const token = i % a.n[2];
        const first = i / a.n[2] * a.n[0];
        const from = @as(u64, token) * a.n[1] * a.n[0] + first;
        const y = at(u16, a.p[1]) + @as(u64, token) * a.n[3] + first;
        var s: f32 = 0;
        for (0..a.n[0]) |k| s += at(f32, a.p[0])[from + k] * fromBrain(y[k]);
        const out = at(f32, a.p[3] + 8 * @as(u64, i));
        out[0] = at(f32, a.p[2])[i];
        out[1] = s;
    }
    // Gated attention.
    /// Some columns of a matrix. p: x (f32), out. n: columns, line of x, the
    /// first of them, kind of out.
    pub fn columns(i: u32, a: Args) void {
        store(a.n[3], a.p[1], i, at(f32, a.p[0])[@as(u64, i / a.n[0]) * a.n[1] + a.n[2] + i % a.n[0]]);
    }
    /// out = x sigmoid(g), all bf16. p: x, g, out.
    pub fn shut(i: u32, a: Args) void {
        at(u16, a.p[2])[i] = toBrain(fromBrain(at(u16, a.p[0])[i]) * sigmoid(fromBrain(at(u16, a.p[1])[i])));
    }
    /// p: x, g, the pull on `out` and then on x (f32), dg (f32).
    pub fn shut_back(i: u32, a: Args) void {
        const open = sigmoid(fromBrain(at(u16, a.p[1])[i]));
        const d = &at(f32, a.p[2])[i];
        at(f32, a.p[3])[i] = d.* * fromBrain(at(u16, a.p[0])[i]) * open * (1 - open);
        d.* *= open;
    }
    /// Two matrices as one, `size` columns of each in turn. p: x, y (f32),
    /// out (bf16). n: size.
    pub fn join(i: u32, a: Args) void {
        const c = i % (2 * a.n[0]);
        const from = @as(u64, i / (2 * a.n[0])) * a.n[0];
        at(u16, a.p[2])[i] = toBrain(if (c < a.n[0]) at(f32, a.p[0])[from + c] else at(f32, a.p[1])[from + c - a.n[0]]);
    }

    // Attention by the matrix of all scores, a head at a time, for heads that
    // are too wide for the threads of a block.
    inline fn seenBy(segments: u64, row: u64, column: u32) bool {
        return column >= at(u32, segments)[2 * row] and column <= row;
    }
    /// Per token the log of the sum of its scores' powers. p: scores [token]
    /// [token] (f32), segments, out. n: tokens. f0: factor of the scores.
    pub fn tops(i: u32, a: Args) void {
        const row = at(f32, a.p[0] + 4 * @as(u64, i) * a.n[0]);
        const first = at(u32, a.p[1])[2 * @as(u64, i)];
        var most: f32 = -3.0e38;
        for (first..i + 1) |k| most = @max(most, row[k]);
        var sum: f32 = 0;
        for (first..i + 1) |k| sum += exp((row[k] - most) * a.f[0]);
        at(f32, a.p[2])[i] = most * a.f[0] + log(sum);
    }
    /// p: scores, segments, what `tops` made, out (bf16). n: tokens, line of
    /// out. f0: factor.
    pub fn shares(i: u32, a: Args) void {
        const c = i % a.n[1];
        const row: u64 = i / a.n[1];
        at(u16, a.p[3])[i] = if (c < a.n[0] and seenBy(a.p[1], row, c)) toBrain(exp(at(f32, a.p[0])[row * a.n[0] + c] * a.f[0] - at(f32, a.p[2])[row])) else 0;
    }
    /// Per token the mean pull. p: scores, segments, what `tops` made, pulls
    /// [token][token] (f32), out. n: tokens. f0: factor.
    pub fn pull_means(i: u32, a: Args) void {
        const from = 4 * @as(u64, i) * a.n[0];
        const row = at(f32, a.p[0] + from);
        const pull = at(f32, a.p[3] + from);
        const top = at(f32, a.p[2])[i];
        var sum: f32 = 0;
        for (at(u32, a.p[1])[2 * @as(u64, i)]..i + 1) |k| sum += exp(row[k] * a.f[0] - top) * pull[k];
        at(f32, a.p[4])[i] = sum;
    }
    /// The pull on each score, times the factor. p: scores, segments, what
    /// `tops` made, pulls, their means, out (bf16). n: tokens, line of out.
    /// f0: factor; f1: what `bound` kept the scores within, or 0.
    pub fn score_pulls(i: u32, a: Args) void {
        const c = i % a.n[1];
        const row: u64 = i / a.n[1];
        var y: f32 = 0;
        if (c < a.n[0] and seenBy(a.p[1], row, c)) {
            const from = row * a.n[0] + c;
            y = exp(at(f32, a.p[0])[from] * a.f[0] - at(f32, a.p[2])[row]) * (at(f32, a.p[3])[from] - at(f32, a.p[4])[row]) * a.f[0];
            if (a.f[1] != 0) {
                const near = at(f32, a.p[0])[from] * a.f[0] / a.f[1];
                y *= 1 - near * near;
            }
        }
        at(u16, a.p[5])[i] = toBrain(y);
    }

    // Layers with a state: delta.sig's, around the teams `still`.
    /// The short sum of a channel. p: x (bf16), sums [channel][kernel],
    /// segments. n: channels, kernel, line of x.
    inline fn shortSum(a: *const Args, token: u32, channel: u32) f32 {
        const w = at(f32, a.p[1] + 4 * @as(u64, channel) * a.n[1]);
        const reach = @min(a.n[1], token - at(u32, a.p[2])[2 * @as(u64, token)] + 1);
        var c: f32 = 0;
        for (0..reach) |ago| c += fromBrain(at(u16, a.p[0])[(token - ago) * a.n[2] + channel]) * w[a.n[1] - 1 - ago];
        return c;
    }
    /// silu of it. p3: out (f32).
    pub fn short(i: u32, a: Args) void {
        const c = shortSum(&a, i / a.n[0], i % a.n[0]);
        at(f32, a.p[3])[i] = c * sigmoid(c);
    }
    /// p3: the pull on what `short` gave, and then on the sum.
    pub fn short_pull(i: u32, a: Args) void {
        const c = shortSum(&a, i / a.n[0], i % a.n[0]);
        const s = sigmoid(c);
        at(f32, a.p[3])[i] *= s * (1 + c * (1 - s));
    }
    /// p: the pull on the sums, sums, segments, out (bf16). n: channels,
    /// kernel, line of out.
    pub fn short_back(i: u32, a: Args) void {
        const channel = i % a.n[2];
        const token = i / a.n[2];
        if (channel >= a.n[0]) {
            at(u16, a.p[3])[i] = 0;
            return;
        }
        const w = at(f32, a.p[1] + 4 * @as(u64, channel) * a.n[1]);
        const reach = @min(a.n[1], at(u32, a.p[2])[2 * @as(u64, token) + 1] - token);
        var d: f32 = 0;
        for (0..reach) |ahead| d += at(f32, a.p[0])[(token + ahead) * a.n[0] + channel] * w[a.n[1] - 1 - ahead];
        at(u16, a.p[3])[i] = toBrain(d);
    }
    /// One over the length of each query and key of a token. p: x [token]
    /// [line], out [token][row]. n: size, rows, line.
    pub fn unit_lengths(i: u32, a: Args) void {
        const x = at(f32, a.p[0] + 4 * (@as(u64, i / a.n[1]) * a.n[2] + (i % a.n[1]) * a.n[0]));
        var s: f32 = 0;
        for (0..a.n[0]) |k| s += x[k] * x[k];
        at(f32, a.p[1])[i] = 1 / @sqrt(s + 1e-6);
    }
    /// They, of length one. p: x, what `unit_lengths` made, out [row][token]
    /// [teams.still_keys]. n: size, rows, line, tokens. f0: factor of the
    /// queries, which are the first half of the rows.
    pub fn units(i: u32, a: Args) void {
        const lane = i % teams.still_keys;
        const token: u64 = (i / teams.still_keys) % a.n[3];
        const row = i / teams.still_keys / a.n[3];
        const by = at(f32, a.p[1])[token * a.n[1] + row] * if (row < a.n[1] / 2) a.f[0] else 1;
        at(f32, a.p[2])[i] = if (lane < a.n[0]) at(f32, a.p[0])[token * a.n[2] + row * a.n[0] + lane] * by else 0;
    }
    /// The pulls on `units`, over all blocks of `still_back` that used them.
    /// p: what those left, out as `units`. n: rows, value heads, blocks of a
    /// head, tokens.
    pub fn unit_sums(i: u32, a: Args) void {
        const lane = i % teams.still_keys;
        const token = (i / teams.still_keys) % a.n[3];
        const row = i / teams.still_keys / a.n[3];
        const keys = a.n[0] / 2;
        const each = a.n[1] / keys * a.n[2];
        var s: f32 = 0;
        for ((row % keys) * each..(row % keys + 1) * each) |b| s += at(f32, a.p[0])[((b * a.n[3] + token) * 2 + row / keys) * teams.still_keys + lane];
        at(f32, a.p[1])[i] = s;
    }
    /// For the way back through the length. p: x, what `unit_lengths` made,
    /// what `unit_sums` made, out [token][row]. n: as `units`.
    pub fn unit_along(i: u32, a: Args) void {
        const token: u64 = i / a.n[1];
        const row = i % a.n[1];
        const x = at(f32, a.p[0] + 4 * (token * a.n[2] + row * a.n[0]));
        const d = at(f32, a.p[2] + 4 * (@as(u64, row) * a.n[3] + token) * teams.still_keys);
        var s: f32 = 0;
        for (0..a.n[0]) |k| s += x[k] * d[k];
        const by = at(f32, a.p[1])[i];
        at(f32, a.p[3])[i] = s * by * by;
    }
    /// The first n4 columns of dx. p: x, what `unit_lengths`, `unit_sums` and
    /// `unit_along` made, dx [token][line]. n, f0: as `units`; n4: size x rows.
    pub fn unit_back(i: u32, a: Args) void {
        const c = i % a.n[4];
        const token: u64 = i / a.n[4];
        const row = c / a.n[0];
        const own = token * a.n[1] + row;
        const d = at(f32, a.p[2])[(@as(u64, row) * a.n[3] + token) * teams.still_keys + c % a.n[0]];
        const to = token * a.n[2] + c;
        const by = at(f32, a.p[1])[own] * if (row < a.n[1] / 2) a.f[0] else 1;
        at(f32, a.p[4])[to] = by * (d - at(f32, a.p[0])[to] * at(f32, a.p[3])[own]);
    }
    /// log(1 + exp(x)), also for large and very small x.
    inline fn soft(x: f32) f32 {
        if (x > 30) return x;
        const y = exp(x);
        return if (y < 0.01) y * (1 - y * (0.5 - y * 0.33333334)) else log(1 + y);
    }
    /// {g, beta} of each head and token. p: a, b [token][head] (f32), rate,
    /// step, out [head][token]. n: heads, tokens.
    pub fn rates(i: u32, a: Args) void {
        const head = i / a.n[1];
        const from = @as(u64, i % a.n[1]) * a.n[0] + head;
        const out = at(f32, a.p[4] + 8 * @as(u64, i));
        out[0] = exp(-exp(at(f32, a.p[2])[head]) * soft(at(f32, a.p[0])[from] + at(f32, a.p[3])[head]));
        out[1] = sigmoid(at(f32, a.p[1])[from]);
    }
    /// The pulls on a and b. p: a, rate, step, what `rates` made, the sums that
    /// `still_back` left, da, db (bf16). n: heads, tokens, blocks of a head,
    /// line of da and db.
    pub fn rates_back(i: u32, a: Args) void {
        const head = i % a.n[3];
        const token: u64 = i / a.n[3];
        var da: f32 = 0;
        var db: f32 = 0;
        if (head < a.n[0]) {
            const now = at(f32, a.p[3] + 8 * (@as(u64, head) * a.n[1] + token));
            for (0..a.n[2]) |b| {
                const s = at(f32, a.p[4] + 32 * ((@as(u64, head) * a.n[2] + b) * a.n[1] + token));
                for (0..4) |w| {
                    da += s[2 * w];
                    db += s[2 * w + 1];
                }
            }
            da *= -now[0] * exp(at(f32, a.p[1])[head]) * sigmoid(at(f32, a.p[0])[token * a.n[0] + head] + at(f32, a.p[2])[head]);
            db *= now[1] * (1 - now[1]);
        }
        at(u16, a.p[5])[i] = toBrain(da);
        at(u16, a.p[6])[i] = toBrain(db);
    }
    /// DoRA: how long a row of a weight is with its adapter, which is the
    /// item. p: weight, a, b (bf16), out. n: columns, rank, line of the weight
    /// and of a, line of b. f0: strength.
    pub fn lengths(i: u32, a: Args) void {
        const w = at(u16, a.p[0]) + @as(u64, i) * a.n[2];
        const b = at(u16, a.p[2]) + @as(u64, i) * a.n[3];
        var sum: f32 = 0;
        for (0..a.n[0]) |k| {
            var x: f32 = 0;
            for (0..a.n[1]) |r| x += fromBrain(b[r]) * fromBrain(at(u16, a.p[1])[r * a.n[2] + k]);
            x = fromBrain(w[k]) + x * a.f[0];
            sum += x * x;
        }
        at(f32, a.p[3])[i] = @max(@sqrt(sum), 1e-12);
    }
    /// out = x length / now + bias, per column. p: x, lengths, now, bias (0:
    /// none), out. n: columns, line of both, kind of both.
    pub fn sized(i: u32, a: Args) void {
        const c = i % a.n[1];
        if (c >= a.n[0]) return store(a.n[2], a.p[4], i, 0);
        const x = load(a.n[2], a.p[0], i) * at(f32, a.p[1])[c] / at(f32, a.p[2])[c];
        store(a.n[2], a.p[4], i, if (a.p[3] != 0) x + at(f32, a.p[3])[c] else x);
    }
    /// Per column: out += sum of x y / now. p: x, y (bf16), now, out.
    /// n: line, rows.
    pub fn column_products(i: u32, a: Args) void {
        var sum: f32 = 0;
        for (0..a.n[1]) |row| sum += fromBrain(at(u16, a.p[0])[row * a.n[0] + i]) * fromBrain(at(u16, a.p[1])[row * a.n[0] + i]);
        at(f32, a.p[3])[i] += sum / at(f32, a.p[2])[i];
    }
    /// out[row] = x[index[row]], or zeros. p: x, index, out. n: width.
    pub fn take(i: u32, a: Args) void {
        const from = at(u32, a.p[1])[i / a.n[0]];
        at(f32, a.p[2])[i] = if (from == none) 0 else at(f32, a.p[0])[@as(u64, from) * a.n[0] + i % a.n[0]];
    }
    /// out[to] += the sum of x[rows], for each group {to, first, end} of the
    /// list. p: x, rows, groups, out. n: width.
    pub fn give(i: u32, a: Args) void {
        const g = at(u32, a.p[2] + 12 * @as(u64, i / a.n[0]));
        const c = i % a.n[0];
        var s: f32 = 0;
        for (g[1]..g[2]) |k| s += at(f32, a.p[0])[@as(u64, at(u32, a.p[1])[k]) * a.n[0] + c];
        at(f32, a.p[3])[@as(u64, g[0]) * a.n[0] + c] += s;
    }
    /// Noise on words, smaller in long segments. p: x, segments. n: width,
    /// key. f0: strength.
    pub fn noise(i: u32, a: Args) void {
        const seg = at(u32, a.p[1] + 8 * @as(u64, i / a.n[0]));
        const size = @as(f64, a.f[0]) / @sqrt(@as(f64, @floatFromInt((seg[1] - seg[0]) * a.n[0])));
        at(f32, a.p[0])[i] += @floatCast((random.unit(whole(a.n[1], a.n[2]), i) * 2 - 1) * size);
    }
    /// The sum of the squares of 4096 numbers, f64. p: x, out. n: all.
    pub fn squares(i: u32, a: Args) void {
        const x = at(f32, a.p[0] + 4096 * 4 * @as(u64, i));
        var s: f64 = 0;
        for (0..@min(4096, a.n[0] - i * 4096)) |k| s += @as(f64, x[k]) * x[k];
        at(f64, a.p[1])[i] = s;
    }
    /// A step of AdamW. p: w, g, m, v. f: b1, b2, n1, n2, size, root, keep,
    /// eps, scale.
    pub fn adam(i: u32, a: Args) void {
        const m = at(f32, a.p[2]);
        const v = at(f32, a.p[3]);
        adamOne(&at(f32, a.p[0])[i], at(f32, a.p[1])[i], &a, &m[i], &v[i]);
    }
    // Muon: optimizer.sig's, with bf16 for the products.
    /// The gradient becomes what is turned. p: -, g, m. f0: memory, f8: scale.
    pub fn moment(i: u32, a: Args) void {
        momentOne(&at(f32, a.p[1])[i], &a, &at(f32, a.p[2])[i]);
    }
    /// One item: 1 / sqrt of the sum of n0 numbers, or 0. p: them (f64), out.
    pub fn inverse(_: u32, a: Args) void {
        var s: f64 = 0;
        for (0..a.n[0]) |k| s += at(f64, a.p[0])[k];
        at(f32, a.p[1])[0] = if (s > 0) @floatCast(1 / @sqrt(s)) else 0;
    }
    /// out = x times a number, bf16. p: x, the number, out. n: columns, line
    /// of out.
    pub fn times(i: u32, a: Args) void {
        const c = i % a.n[1];
        at(u16, a.p[2])[i] = if (c < a.n[0]) toBrain(at(f32, a.p[0])[@as(u64, i / a.n[1]) * a.n[0] + c] * at(f32, a.p[1])[0]) else 0;
    }
    /// out = f0 + f1 g + f2 h for square matrices, f0 on the diagonal, bf16.
    /// p: g (bf16), h, out. n: side, line of g and out.
    pub fn polynomial(i: u32, a: Args) void {
        const c = i % a.n[1];
        const row = i / a.n[1];
        const own: f32 = if (c == row) a.f[0] else 0;
        at(u16, a.p[2])[i] = if (c < a.n[0]) toBrain(own + a.f[1] * fromBrain(at(u16, a.p[0])[i]) + a.f[2] * at(f32, a.p[1])[row * a.n[0] + c]) else 0;
    }
    /// w = f0 w - f1 x. p: w, x (bf16). n: columns, line of x.
    pub fn against(i: u32, a: Args) void {
        const w = &at(f32, a.p[0])[i];
        w.* = w.* * a.f[0] - a.f[1] * fromBrain(at(u16, a.p[1])[@as(u64, i / a.n[0]) * a.n[1] + i % a.n[0]]);
    }
};
pub inline fn adamOne(w: anytype, raw: f32, a: *const Args, m: anytype, v: anytype) void {
    const g = raw * a.f[8];
    m.* = a.f[0] * m.* + a.f[2] * g;
    v.* = a.f[1] * v.* + a.f[3] * g * g;
    w.* = w.* * a.f[6] - a.f[4] * m.* / (@sqrt(v.*) * a.f[5] + a.f[7]);
}
/// What Muon remembers, and the gradient a step ahead of it.
pub inline fn momentOne(g: anytype, a: *const Args, m: anytype) void {
    const x = g.* * a.f[8];
    m.* = a.f[0] * m.* + x;
    g.* = x + a.f[0] * m.*;
}
/// A step of Lion: as far for each number, on the side that the memory and
/// the gradient say together.
pub inline fn lionOne(w: anytype, raw: f32, a: *const Args, m: anytype) void {
    const g = raw * a.f[8];
    const both = a.f[0] * m.* + a.f[2] * g;
    m.* = a.f[1] * m.* + a.f[3] * g;
    w.* = w.* * a.f[6] - a.f[4] * @as(f32, if (both > 0) 1 else if (both < 0) -1 else 0);
}

pub const Kernel = @import("std").meta.DeclEnum(list);

fn Entry(comptime k: Kernel) type {
    return struct {
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, p6: u64, p7: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, n10: u32, n11: u32, f0: f32, f1: f32, f2: f32, f3: f32, f4: f32, f5: f32, f6: f32, f7: f32, f8: f32, items: u32) callconv(.kernel) void {
            const i = group() * block + thread();
            if (i >= items) return;
            @call(.always_inline, @field(list, @tagName(k)), .{ i, Args{ .p = .{ p0, p1, p2, p3, p4, p5, p6, p7 }, .n = .{ n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11 }, .f = .{ f0, f1, f2, f3, f4, f5, f6, f7, f8 } } });
        }
    };
}
inline fn thread() u32 {
    return asm ("mov.u32 %[r], %%tid.x;"
        : [r] "=r" (-> u32),
    );
}
inline fn group() u32 {
    return asm ("mov.u32 %[r], %%ctaid.x;"
        : [r] "=r" (-> u32),
    );
}
/// The last parameter is the first block: long work comes in parts.
fn TeamEntry(comptime k: teams.Team) type {
    return struct {
        var shared: [teams.words(k)]u16 align(16) addrspace(.shared) = undefined;
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, p6: u64, p7: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, n10: u32, n11: u32, f0: f32, f1: f32, f2: f32, f3: f32, f4: f32, f5: f32, f6: f32, f7: f32, f8: f32, first: u32) callconv(.kernel) void {
            const a: Args = .{ .p = .{ p0, p1, p2, p3, p4, p5, p6, p7 }, .n = .{ n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11 }, .f = .{ f0, f1, f2, f3, f4, f5, f6, f7, f8 } };
            teams.body(k, thread(), first + group(), a, &shared);
        }
    };
}
comptime {
    if (card) {
        for (@import("std").enums.values(Kernel)) |k| @export(&Entry(k).start, .{ .name = "train_" ++ @tagName(k) });
        for (@import("std").enums.values(teams.Team)) |k| @export(&TeamEntry(k).start, .{ .name = "train_" ++ @tagName(k) });
    }
}
