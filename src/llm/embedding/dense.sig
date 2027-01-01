//! What a transformer needs from the CPU, over caller-owned memory: packed
//! weight matrices (f32 or f16) times rows of f32, layer norm, exact GELU and
//! attention for one head. The matrix kernel is the one Kokoro speech runs on
//! (AVX2 picked at run time, NEON, or plain vectors).
//!
//! No heap, no threads: callers give ranges of panels or heads to theirs.
const std = @import("std");
const builtin = @import("builtin");
const kernels = @import("tts_kokoro").kernels;

pub const Isa = kernels.Isa;
pub const PANEL = kernels.PANEL;
pub const F8 = kernels.F8;
pub const softmax = kernels.softmax;
pub const exp = kernels.exp;
pub const sinSquared = kernels.sinSquared;
const x86 = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;

/// Weight rows taken at once, so that a panel's part stays in the first cache.
const block = 512;
/// Input rows taken at once; a multiple of the heights of both kernels.
const tile = 24;

pub const Kind = enum { f32, f16 };

/// Weights as they lie in a model file: [outputs][inputs], little endian.
pub const Source = struct {
    bytes: []const u8,
    kind: Kind,

    pub fn copy(self: Source, first: usize, out: []f32) void {
        switch (self.kind) {
            .f32 => @memcpy(std.mem.sliceAsBytes(out), self.bytes[first * 4 ..][0 .. out.len * 4]),
            .f16 => for (out, 0..) |*x, i| {
                x.* = @as(f16, @bitCast(std.mem.readInt(u16, self.bytes[(first + i) * 2 ..][0..2], .little)));
            },
        }
    }
};

/// Stored by panels of 16 outputs: panel[input][16].
pub const Matrix = struct {
    data: [*]align(64) const u8 = undefined,
    kind: Kind = .f32,
    outputs: usize = 0,
    inputs: usize = 0,
    /// `stride(outputs)` values, zero past `outputs`.
    bias: ?[*]const f32 = null,

    pub fn stride(outputs: usize) usize {
        return std.mem.alignForward(usize, outputs, PANEL);
    }
    pub fn panels(self: *const Matrix) usize {
        return stride(self.outputs) / PANEL;
    }
    pub fn bytes(outputs: usize, inputs: usize, kind: Kind) usize {
        return std.mem.alignForward(usize, stride(outputs) * inputs * @as(usize, if (kind == .f32) 4 else 2), 64);
    }

    /// Packs `source` into `memory`, `bytes()` long.
    pub fn pack(memory: []align(64) u8, source: Source, outputs: usize, inputs: usize, kind: Kind) Matrix {
        std.debug.assert(memory.len >= bytes(outputs, inputs, kind));
        std.debug.assert(source.bytes.len == outputs * inputs * @as(usize, if (source.kind == .f32) 4 else 2));
        @memset(memory[0..bytes(outputs, inputs, kind)], 0);
        var row: [block]f32 = undefined;
        for (0..outputs) |o| {
            const base = (o / PANEL) * inputs * PANEL + o % PANEL;
            var i: usize = 0;
            while (i < inputs) {
                const some = @min(block, inputs - i);
                source.copy(o * inputs + i, row[0..some]);
                switch (kind) {
                    .f32 => {
                        const to: [*]f32 = @ptrCast(memory.ptr);
                        for (row[0..some], i..) |x, k| to[base + k * PANEL] = x;
                    },
                    .f16 => {
                        const to: [*]f16 = @ptrCast(memory.ptr);
                        for (row[0..some], i..) |x, k| to[base + k * PANEL] = @floatCast(x);
                    },
                }
                i += some;
            }
        }
        return .{ .data = memory.ptr, .kind = kind, .outputs = outputs, .inputs = inputs };
    }

    /// out[row][output] = weights . in[row] + bias, for the outputs of panels
    /// `first..end`. Strides are in floats; an output row holds
    /// `stride(outputs)`.
    pub fn multiply(self: *const Matrix, isa: Isa, in: [*]const f32, in_stride: usize, rows: usize, out: [*]f32, out_stride: usize, first: usize, end: usize) void {
        var unpacked: [block * PANEL]f32 align(64) = undefined;
        for (first..end) |p| {
            const to = out + p * PANEL;
            const biases: [PANEL]f32 = if (self.bias) |b| b[p * PANEL ..][0..PANEL].* else @splat(0);
            for (0..rows) |r| (to + r * out_stride)[0..PANEL].* = biases;
            var i: usize = 0;
            while (i < self.inputs) {
                const depth = @min(block, self.inputs - i);
                const at = (p * self.inputs + i) * PANEL;
                const panel: [*]const f32 = switch (self.kind) {
                    .f32 => @as([*]align(64) const f32, @ptrCast(self.data)) + at,
                    .f16 => half: {
                        widen(isa, @as([*]align(64) const u16, @ptrCast(self.data)) + at, &unpacked, depth);
                        break :half &unpacked;
                    },
                };
                var r: usize = 0;
                while (r < rows) : (r += tile) {
                    kernels.addProduct(isa, @min(tile, rows - r), depth, in + r * in_stride + i, in_stride, panel, to + r * out_stride, out_stride);
                }
                i += depth;
            }
        }
    }
};

/// `depth` groups of 16 f16 values to f32.
fn widen(isa: Isa, from: [*]const u16, to: [*]align(64) f32, depth: usize) void {
    // Every CPU with AVX2 has the f16 conversions.
    if (x86 and isa == .avx2) {
        var a = from;
        var b = to;
        var n = depth;
        asm volatile (
            \\1:
            \\vcvtph2ps (%[a]), %%ymm0
            \\vcvtph2ps 16(%[a]), %%ymm1
            \\vmovaps %%ymm0, (%[b])
            \\vmovaps %%ymm1, 32(%[b])
            \\add $32, %[a]
            \\add $64, %[b]
            \\dec %[n]
            \\jnz 1b
            \\vzeroupper
            : [a] "+r" (a),
              [b] "+r" (b),
              [n] "+r" (n),
            :
            : clobbers);
        return;
    }
    if (comptime builtin.cpu.arch == .aarch64) {
        // Two instructions for eight; every one of these processors has them.
        for (0..depth * PANEL / 8) |i| {
            const half: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), from[i * 8 ..][0..8].*));
            to[i * 8 ..][0..8].* = @as(F8, @floatCast(half));
        }
        return;
    }
    for (0..depth * PANEL) |i| to[i] = @as(f16, @bitCast(from[i]));
}

/// vzeroupper touches all sixteen.
const clobbers: std.builtin.assembly.Clobbers = all: {
    var c: std.builtin.assembly.Clobbers = .{ .memory = true, .cc = true };
    for (0..16) |i| @field(c, std.fmt.comptimePrint("xmm{d}", .{i})) = true;
    break :all c;
};

inline fn load(p: [*]const f32) F8 {
    return p[0..8].*;
}
inline fn splat(x: f32) F8 {
    return @splat(x);
}

/// Layer norm in place; the length and both parameters are multiples of 8.
pub fn layerNorm(x: []f32, gain: [*]const f32, shift: [*]const f32, epsilon: f32) void {
    const count: f32 = @floatFromInt(x.len);
    var sum: F8 = @splat(0);
    var i: usize = 0;
    while (i < x.len) : (i += 8) sum += load(x.ptr + i);
    const mean = splat(@reduce(.Add, sum) / count);
    var squares: F8 = @splat(0);
    i = 0;
    while (i < x.len) : (i += 8) {
        const d = load(x.ptr + i) - mean;
        squares += d * d;
    }
    const inverse = splat(1 / @sqrt(@reduce(.Add, squares) / count + epsilon));
    i = 0;
    while (i < x.len) : (i += 8) x[i..][0..8].* = (load(x.ptr + i) - mean) * inverse * load(gain + i) + load(shift + i);
}

pub fn add(to: []f32, from: []const f32) void {
    for (to, from) |*a, b| a.* += b;
}

/// x * Phi(x), the exact form; the error function is Abramowitz and Stegun
/// 7.1.26, within 1.5e-7. The length is a multiple of 8.
pub fn gelu(values: []f32) void {
    var i: usize = 0;
    while (i < values.len) : (i += 8) {
        const x = load(values.ptr + i);
        const z = @abs(x) * splat(0.70710678118654752);
        const t = splat(1) / (splat(1) + splat(0.3275911) * z);
        var p = splat(1.061405429);
        inline for (.{ -1.453152027, 1.421413741, -0.284496736, 0.254829592 }) |k| p = p * t + splat(k);
        const tail = splat(0.5) * p * t * kernels.exp(-z * z);
        values[i..][0..8].* = x * @select(f32, x < splat(0), tail, splat(1) - tail);
    }
}

/// Keys or values of one head as panels of 16 columns.
///   values: panel[row][16 of the head's lanes], panels `capacity` rows apart
///   keys:   panel[lane][16 of the rows]
/// Rows `first..first + rows` are written, so that a cache can grow; room is
/// `stride(capacity) * width` floats for keys, `capacity * width` for values.
pub fn packValues(from: [*]const f32, from_stride: usize, first: usize, rows: usize, capacity: usize, width: usize, to: [*]align(64) f32) void {
    for (0..width / PANEL) |p| for (0..rows) |r| {
        to[(p * capacity + first + r) * PANEL ..][0..PANEL].* = (from + r * from_stride + p * PANEL)[0..PANEL].*;
    };
}
pub fn packKeys(from: [*]const f32, from_stride: usize, first: usize, rows: usize, width: usize, to: [*]align(64) f32) void {
    for (first..Matrix.stride(first + rows)) |r| {
        const lane = to + (r / PANEL) * width * PANEL + r % PANEL;
        if (r < first + rows) {
            const row = from + (r - first) * from_stride;
            for (0..width) |c| lane[c * PANEL] = row[c];
        } else for (0..width) |c| {
            lane[c * PANEL] = 0;
        }
    }
}

/// Floats `attend` needs besides the packed keys and values.
pub fn scoreFloats(keys: usize) usize {
    return tile * Matrix.stride(keys);
}

/// One head: out[q] = softmax(query[q] . keys * scale) . values. `width` is a
/// multiple of 16. With `causal_from` set, query q sees the keys up to
/// `causal_from + q` only. Values were packed for `capacity` rows.
pub fn attend(isa: Isa, query: [*]const f32, query_stride: usize, queries: usize, keys: [*]align(64) const f32, values: [*]align(64) const f32, count: usize, capacity: usize, width: usize, scale: f32, causal_from: ?usize, scores: []f32, out: [*]f32, out_stride: usize) void {
    const row = Matrix.stride(count);
    var q: usize = 0;
    while (q < queries) : (q += tile) {
        const some = @min(tile, queries - q);
        const part = scores[0 .. some * row];
        @memset(part, 0);
        for (0..row / PANEL) |p| kernels.addProduct(isa, some, width, query + q * query_stride, query_stride, keys + p * width * PANEL, part.ptr + p * PANEL, row);
        for (0..some) |r| {
            const line = part[r * row ..][0..row];
            const seen = if (causal_from) |from| @min(count, from + q + r + 1) else count;
            for (line[0..seen]) |*s| s.* *= scale;
            softmax(line, seen);
            @memset(line[seen..], 0);
        }
        for (0..width / PANEL) |p| {
            const to = out + q * out_stride + p * PANEL;
            for (0..some) |r| (to + r * out_stride)[0..PANEL].* = @splat(0);
            var k: usize = 0;
            while (k < count) {
                const depth = @min(block, count - k);
                kernels.addProduct(isa, some, depth, part.ptr + k, row, values + (p * capacity + k) * PANEL, to, out_stride);
                k += depth;
            }
        }
    }
}

test "packed products in both kinds agree with a plain sum" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    const inputs = 600; // more than one block
    const outputs = 21;
    const rows = 26;
    const Room = struct {
        var weights: [outputs * inputs]f32 = undefined;
        var in: [rows * inputs]f32 = undefined;
        var out: [rows * 32]f32 = undefined;
        var memory: [Matrix.bytes(outputs, inputs, .f32)]u8 align(64) = undefined;
    };
    // Whole 256ths are exact in f16.
    for (&Room.weights) |*w| w.* = @round((r.float(f32) - 0.5) * 256) / 256;
    for (&Room.in) |*x| x.* = r.float(f32) - 0.5;
    var bias: [32]f32 = @splat(0);
    for (bias[0..outputs]) |*b| b.* = r.float(f32);
    for ([_]Kind{ .f32, .f16 }) |kind| for ([_]Isa{ .portable, Isa.detect() }) |isa| {
        var m = Matrix.pack(&Room.memory, .{ .bytes = std.mem.sliceAsBytes(&Room.weights), .kind = .f32 }, outputs, inputs, kind);
        m.bias = &bias;
        m.multiply(isa, &Room.in, inputs, rows, &Room.out, 32, 0, m.panels());
        for (0..rows) |row| for (0..outputs) |o| {
            var want: f64 = bias[o];
            for (0..inputs) |i| want += @as(f64, Room.weights[o * inputs + i]) * Room.in[row * inputs + i];
            try std.testing.expect(@abs(want - Room.out[row * 32 + o]) < 2e-5);
        };
    };
}

test "attention agrees with its definition, masked and not" {
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    const count = 37;
    const queries = 30;
    const width = 32;
    var q: [queries * width]f32 = undefined;
    var k: [count * width]f32 = undefined;
    var v: [count * width]f32 = undefined;
    for (&q) |*x| x.* = r.float(f32) * 2 - 1;
    for (&k) |*x| x.* = r.float(f32) * 2 - 1;
    for (&v) |*x| x.* = r.float(f32) * 2 - 1;
    var pk: [48 * width]f32 align(64) = undefined;
    var pv: [40 * width]f32 align(64) = undefined;
    // In two parts, as a cache grows.
    packKeys(&k, width, 0, 20, width, &pk);
    packKeys(k[20 * width ..].ptr, width, 20, count - 20, width, &pk);
    packValues(&v, width, 0, 20, 40, width, &pv);
    packValues(v[20 * width ..].ptr, width, 20, count - 20, 40, width, &pv);
    var scores: [scoreFloats(count)]f32 = undefined;
    var out: [queries * width]f32 = undefined;
    for ([_]?usize{ null, 5 }) |from| {
        attend(Isa.detect(), &q, width, queries, &pk, &pv, count, 40, width, 0.7, from, &scores, &out, width);
        for (0..queries) |row| {
            const seen = if (from) |f| @min(count, f + row + 1) else count;
            var weights: [count]f64 = undefined;
            var total: f64 = 0;
            for (0..seen) |j| {
                var dot: f64 = 0;
                for (0..width) |c| dot += @as(f64, q[row * width + c]) * k[j * width + c];
                weights[j] = @exp(dot * 0.7);
                total += weights[j];
            }
            for (0..width) |c| {
                var want: f64 = 0;
                for (0..seen) |j| want += weights[j] / total * v[j * width + c];
                try std.testing.expect(@abs(want - out[row * width + c]) < 1e-5);
            }
        }
    }
}

test "layer norm and gelu" {
    var x: [16]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @floatFromInt(i);
    const gain: [16]f32 = @splat(2);
    const shift: [16]f32 = @splat(1);
    layerNorm(&x, &gain, &shift, 0);
    // Mean 7.5, variance 21.25.
    try std.testing.expectApproxEqAbs(@as(f32, 1 - 2 * 7.5 / 4.6097722), x[0], 1e-5);
    var g = [8]f32{ -3, -1, -0.5, 0, 0.5, 1, 3, 10 };
    gelu(&g);
    for (g, [8]f32{ -0.00404969, -0.15865525, -0.15426877, 0, 0.34573123, 0.84134475, 2.9959503, 10 }) |got, want| try std.testing.expectApproxEqAbs(want, got, 1e-6);
}
