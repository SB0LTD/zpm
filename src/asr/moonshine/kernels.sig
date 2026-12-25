//! Vector kernels of the Moonshine runner: matrix products in f32 and int8,
//! layer norm and the activation functions. AVX2, baseline x86-64 and NEON are
//! chosen at comptime from the build's CPU. Nothing here allocates or fails;
//! callers check shapes.
//!
//! A product gives the same bits whatever the tile size, the thread count or
//! the way a stream was cut, because each row and input pair is summed alone.
const builtin = @import("builtin");
const std_target = @import("std").Target;

pub const F8 = @Vector(8, f32);
const I8 = @Vector(8, i32);
const x86 = builtin.cpu.arch == .x86_64;
const arm = builtin.cpu.arch == .aarch64;
const avx2 = x86 and std_target.x86.featureSetHas(builtin.cpu.features, .avx2);
const fma = arm or (x86 and std_target.x86.featureSetHas(builtin.cpu.features, .fma));
// The self-hosted x86 backend (Debug builds) does not take every AVX form.
const llvm = builtin.zig_backend == .stage2_llvm;
const dotprod = arm and llvm and std_target.aarch64.featureSetHas(builtin.cpu.features, .dotprod);

/// One range of independent work, and a host's way to spread it over threads:
/// the same shape as zpm's lfm3_executor. `dispatch` runs every index once and
/// returns when all are done.
pub const Task = struct {
    context: *const anyopaque,
    count: usize,
    execute: *const fn (context: *const anyopaque, first: usize, end: usize) void,
};
pub const Parallel = struct {
    context: ?*anyopaque = null,
    dispatch: ?*const fn (context: *anyopaque, task: *const Task) void = null,

    /// `cost` in multiply-adds: small work stays here, waking threads costs more.
    pub fn each(self: Parallel, count: usize, cost: usize, context: anytype) void {
        const Shared = struct {
            work: @TypeOf(context),
            count: usize,
            size: usize,
            fn execute(raw: *const anyopaque, first: usize, end: usize) void {
                const shared: *const @This() = @ptrCast(@alignCast(raw));
                shared.work.run(first * shared.size, @min(end * shared.size, shared.count));
            }
        };
        if (count == 0) return;
        if (cost >= least_shared) if (self.dispatch) |dispatch| if (self.context) |host| {
            // At most 64 parts: some hosts claim every index on its own.
            const size = (count + most_parts - 1) / most_parts;
            const shared = Shared{ .work = context, .count = count, .size = size };
            return dispatch(host, &.{ .context = &shared, .count = (count + size - 1) / size, .execute = &Shared.execute });
        };
        context.run(0, count);
    }
};
const most_parts = 64;
const least_shared = 200_000;

inline fn mulAdd(a: F8, b: F8, c: F8) F8 {
    return if (fma) @mulAdd(F8, a, b, c) else a * b + c;
}
inline fn load(p: [*]const f32) F8 {
    return p[0..8].*;
}
inline fn splat(x: f32) F8 {
    return @splat(x);
}

/// Dot product; `n` is a multiple of 8.
pub inline fn dot(a: [*]const f32, b: [*]const f32, n: usize) f32 {
    var sum: F8 = @splat(0);
    var i: usize = 0;
    while (i < n) : (i += 8) sum = mulAdd(load(a + i), load(b + i), sum);
    return @reduce(.Add, sum);
}
/// y += a * x; `n` is a multiple of 8.
pub inline fn axpy(y: [*]f32, a: f32, x: [*]const f32, n: usize) void {
    var i: usize = 0;
    while (i < n) : (i += 8) y[i..][0..8].* = mulAdd(splat(a), load(x + i), load(y + i));
}

// ---- matrices ----

/// Row-major weights: f32 read in place from the model file, or int8 with one
/// scale per row. Column counts are multiples of 16 (f32) and 32 (int8).
pub const Matrix = struct {
    rows: usize = 0,
    cols: usize = 0,
    float: ?[*]const f32 = null,
    bytes: [*]const i8 = undefined,
    scales: [*]const f32 = undefined,

    /// One row as f32: the embedding tables.
    pub fn row(self: *const Matrix, index: usize, output: []f32) void {
        if (self.float) |f| {
            @memcpy(output[0..self.cols], f[index * self.cols ..][0..self.cols]);
        } else {
            const scale = self.scales[index];
            for (output[0..self.cols], self.bytes[index * self.cols ..][0..self.cols]) |*to, from|
                to.* = @as(f32, @floatFromInt(from)) * scale;
        }
    }
};

/// Input vectors of one or more products, quantized once.
pub const Inputs = struct {
    count: usize,
    cols: usize,
    float: [*]const f32,
    bytes: [*]i8,
    scales: [*]f32,

    /// `bytes` holds count * cols, `scales` count.
    pub fn init(float: []const f32, count: usize, cols: usize, bytes: []i8, scales: []f32, matrix: *const Matrix) Inputs {
        const self = Inputs{ .count = count, .cols = cols, .float = float[0 .. count * cols].ptr, .bytes = bytes.ptr, .scales = scales[0..count].ptr };
        if (matrix.float != null) return self;
        _ = bytes[0 .. count * cols];
        for (0..count) |i| scales[i] = quantize(float.ptr + i * cols, bytes.ptr + i * cols, cols);
        return self;
    }
};

/// Symmetric int8 in [-127, 127]; returns the scale. `n` is a multiple of 8.
pub fn quantize(input: [*]const f32, output: [*]i8, n: usize) f32 {
    var most: F8 = @splat(0);
    var i: usize = 0;
    while (i < n) : (i += 8) most = @max(most, @abs(load(input + i)));
    const peak = @reduce(.Max, most);
    if (peak == 0) {
        @memset(output[0..n], 0);
        return 0;
    }
    const scale = peak / 127;
    // Tiny peaks would overflow the reciprocal: clamp keeps the cast defined.
    const inverse = splat(@min(127 / peak, 1e30));
    i = 0;
    while (i < n) : (i += 8) {
        const x = load(input + i) * inverse;
        const half = @select(f32, x < splat(0), splat(-0.5), splat(0.5));
        const whole: I8 = @intFromFloat(@max(@min(x + half, splat(127)), splat(-127)));
        output[i..][0..8].* = @as(@Vector(8, i8), @intCast(whole));
    }
    return scale;
}

/// output[i * rows + r] = weights[r] . input[i] + bias[r]
pub fn product(parallel: Parallel, matrix: *const Matrix, bias: ?[*]const f32, inputs: Inputs, output: []f32) void {
    const Work = struct {
        matrix: *const Matrix,
        bias: ?[*]const f32,
        inputs: *const Inputs,
        output: [*]f32,
        pub fn run(self: *const @This(), first: usize, end: usize) void {
            const m = self.matrix;
            for (first..end) |r| {
                var i: usize = 0;
                while (i < self.inputs.count) {
                    const left = self.inputs.count - i;
                    if (left >= 4) {
                        self.tile(4, m, r, i);
                        i += 4;
                    } else if (left >= 2) {
                        self.tile(2, m, r, i);
                        i += 2;
                    } else {
                        self.tile(1, m, r, i);
                        i += 1;
                    }
                }
            }
        }
        inline fn tile(self: *const @This(), comptime n: usize, m: *const Matrix, r: usize, i: usize) void {
            const shift: f32 = if (self.bias) |b| b[r] else 0;
            if (m.float) |f| {
                const sums = dotsF32(n, f + r * m.cols, self.inputs.float + i * m.cols, m.cols);
                inline for (0..n) |k| self.output[(i + k) * m.rows + r] = sums[k] + shift;
            } else {
                const sums = dotsI8(n, m.bytes + r * m.cols, self.inputs.bytes + i * m.cols, m.cols);
                inline for (0..n) |k| self.output[(i + k) * m.rows + r] =
                    @as(f32, @floatFromInt(sums[k])) * (m.scales[r] * self.inputs.scales[i + k]) + shift;
            }
        }
    };
    _ = output[0 .. inputs.count * matrix.rows];
    const work = Work{ .matrix = matrix, .bias = bias, .inputs = &inputs, .output = output.ptr };
    parallel.each(matrix.rows, matrix.rows * matrix.cols * inputs.count, &work);
}

inline fn dotsF32(comptime n: usize, w: [*]const f32, x: [*]const f32, cols: usize) [n]f32 {
    var low: [n]F8 = @splat(@splat(0));
    var high: [n]F8 = @splat(@splat(0));
    var c: usize = 0;
    while (c < cols) : (c += 16) {
        const a = load(w + c);
        const b = load(w + c + 8);
        inline for (0..n) |k| {
            low[k] = mulAdd(a, load(x + k * cols + c), low[k]);
            high[k] = mulAdd(b, load(x + k * cols + c + 8), high[k]);
        }
    }
    var result: [n]f32 = undefined;
    inline for (0..n) |k| result[k] = @reduce(.Add, low[k] + high[k]);
    return result;
}

const B32 = @Vector(32, i8);
const B16 = @Vector(16, i8);
const W16 = @Vector(16, i16);

inline fn dotsI8(comptime n: usize, w: [*]const i8, x: [*]const i8, cols: usize) [n]i32 {
    var sums: [n]I8 = @splat(@splat(0));
    var c: usize = 0;
    while (c < cols) : (c += 32) {
        const weight: B32 = w[c..][0..32].*;
        if (avx2 and llvm) {
            // vpmaddubsw wants unsigned x signed: the weight's sign moves onto
            // the input. 2 * 127 * 127 fits i16, so nothing saturates.
            const size = asm ("vpabsb %[w], %[out]"
                : [out] "=x" (-> B32),
                : [w] "x" (weight),
            );
            inline for (0..n) |k| {
                const input: B32 = x[k * cols + c ..][0..32].*;
                const signed = asm ("vpsignb %[w], %[x], %[out]"
                    : [out] "=x" (-> B32),
                    : [x] "x" (input),
                      [w] "x" (weight),
                );
                const pairs = asm ("vpmaddubsw %[s], %[u], %[out]"
                    : [out] "=x" (-> W16),
                    : [u] "x" (size),
                      [s] "x" (signed),
                );
                sums[k] +%= asm ("vpmaddwd %[one], %[p], %[out]"
                    : [out] "=x" (-> I8),
                    : [p] "x" (pairs),
                      [one] "x" (@as(W16, @splat(1))),
                );
            }
        } else if (dotprod) {
            const halves: [2]B16 = @bitCast(weight);
            inline for (0..n) |k| {
                var parts: [2]@Vector(4, i32) = @bitCast(sums[k]);
                inline for (0..2) |h| {
                    const input: B16 = x[k * cols + c + h * 16 ..][0..16].*;
                    parts[h] = asm ("sdot %[sum].4s, %[a].16b, %[b].16b"
                        : [sum] "=w" (-> @Vector(4, i32)),
                        : [a] "w" (halves[h]),
                          [b] "w" (input),
                          [old] "0" (parts[h]),
                    );
                }
                sums[k] = @bitCast(parts);
            }
        } else {
            inline for (0..n) |k| {
                const input: B32 = x[k * cols + c ..][0..32].*;
                sums[k] +%= pairSums(low16(weight), low16(input)) +% pairSums(high16(weight), high16(input));
            }
        }
    }
    var result: [n]i32 = undefined;
    inline for (0..n) |k| result[k] = @reduce(.Add, sums[k]);
    return result;
}
inline fn low16(v: B32) W16 {
    return @as([2]B16, @bitCast(v))[0];
}
inline fn high16(v: B32) W16 {
    return @as([2]B16, @bitCast(v))[1];
}
/// Word products added in neighbouring pairs: pmaddwd, or smull and saddlp.
inline fn pairSums(a: W16, b: W16) I8 {
    const p = @as(@Vector(16, i32), a) * @as(@Vector(16, i32), b);
    return @as(I8, @shuffle(i32, p, undefined, [8]i32{ 0, 2, 4, 6, 8, 10, 12, 14 })) +%
        @as(I8, @shuffle(i32, p, undefined, [8]i32{ 1, 3, 5, 7, 9, 11, 13, 15 }));
}

// ---- functions of a vector ----

/// e^x to about 2 units in the last place (range reduction by ln 2, then a
/// degree 6 polynomial). Inputs past the f32 range are held at its edge.
pub inline fn exp(value: F8) F8 {
    const x = @max(@min(value, splat(88)), splat(-87));
    const turns = x * splat(1.44269504088896341);
    const half = @select(f32, x < splat(0), splat(-0.5), splat(0.5));
    const n: I8 = @intFromFloat(turns + half);
    const whole: F8 = @floatFromInt(n);
    const r = (x - whole * splat(0.693359375)) + whole * splat(2.12194440e-4);
    var p = splat(1.9875691500e-4);
    inline for (.{ 1.3981999507e-3, 8.3334519073e-3, 4.1665795894e-2, 1.6666665459e-1, 5.0000001201e-1, 1.0, 1.0 }) |k|
        p = mulAdd(p, r, splat(k));
    const bits: @Vector(8, u32) = @bitCast((n + @as(I8, @splat(127))) << @as(@Vector(8, u5), @splat(23)));
    return p * @as(F8, @bitCast(bits));
}

/// x / (1 + e^-x), in place; the length is a multiple of 8.
pub fn silu(values: []f32) void {
    var i: usize = 0;
    while (i < values.len) : (i += 8) {
        const x = load(values.ptr + i);
        values[i..][0..8].* = x / (splat(1) + exp(-x));
    }
}

/// x * (1 + erf(x / sqrt 2)) / 2, in place. erf is Abramowitz and Stegun
/// 7.1.26, absolute error below 1.5e-7; the length is a multiple of 8.
pub fn gelu(values: []f32) void {
    var i: usize = 0;
    while (i < values.len) : (i += 8) {
        const x = load(values.ptr + i);
        const z = @abs(x) * splat(0.70710678118654752);
        const t = splat(1) / (splat(1) + splat(0.3275911) * z);
        var p = splat(1.061405429);
        inline for (.{ -1.453152027, 1.421413741, -0.284496736, 0.254829592 }) |k| p = mulAdd(p, t, splat(k));
        // Half the upper tail, 1 - Phi(|x|).
        const tail = splat(0.5) * p * t * exp(-z * z);
        values[i..][0..8].* = x * @select(f32, x < splat(0), tail, splat(1) - tail);
    }
}

/// In-place softmax of any length.
pub fn softmax(values: []f32) void {
    var most: f32 = values[0];
    for (values[1..]) |x| most = @max(most, x);
    var sum: f32 = 0;
    var i: usize = 0;
    while (i < values.len) : (i += 8) {
        var block: [8]f32 = @splat(most - 1000);
        const n = @min(8, values.len - i);
        @memcpy(block[0..n], values[i..][0..n]);
        const e: [8]f32 = exp(@as(F8, block) - splat(most));
        for (values[i..][0..n], e[0..n]) |*to, from| {
            to.* = from;
            sum += from;
        }
    }
    const inverse = 1 / sum;
    for (values) |*x| x.* *= inverse;
}

/// Layer norm with a gain and no bias. The encoder stores its gain minus one.
pub fn layerNorm(input: []const f32, gain: [*]const f32, offset: f32, output: []f32) void {
    const n = input.len;
    const count: f32 = @floatFromInt(n);
    var sum: F8 = @splat(0);
    var i: usize = 0;
    while (i < n) : (i += 8) sum += load(input.ptr + i);
    const mean = splat(@reduce(.Add, sum) / count);
    var squares: F8 = @splat(0);
    i = 0;
    while (i < n) : (i += 8) {
        const d = load(input.ptr + i) - mean;
        squares = mulAdd(d, d, squares);
    }
    const inverse = splat(1 / @sqrt(@reduce(.Add, squares) / count + 1e-5));
    i = 0;
    while (i < n) : (i += 8)
        output[i..][0..8].* = (load(input.ptr + i) - mean) * inverse * (load(gain + i) + splat(offset));
}

pub fn add(to: []f32, from: []const f32) void {
    for (to, from) |*a, b| a.* += b;
}
