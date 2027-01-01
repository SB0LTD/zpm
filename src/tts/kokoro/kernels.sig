//! CPU kernels of the Kokoro speech network: one matrix kernel (a tile of rows
//! times a 16-column panel) that every convolution, linear layer, LSTM and
//! attention head runs on, and the elementwise functions beside it.
//!
//! The matrix kernel has three forms: AVX2 with FMA, picked at run time so a
//! program built for baseline x86-64 still uses it; NEON; and plain four-lane
//! vectors. Nothing here allocates or fails; callers check shapes.
const std = @import("std");
const builtin = @import("builtin");

pub const F8 = @Vector(8, f32);
const F4 = @Vector(4, f32);
const U8 = @Vector(8, u32);
const I8 = @Vector(8, i32);

/// Columns of a packed panel.
pub const PANEL = 16;

const x86 = builtin.cpu.arch == .x86_64;
const arm = builtin.cpu.arch == .aarch64;
// The self-hosted x86 backend does not take these AVX forms.
const llvm = builtin.zig_backend == .stage2_llvm;

pub const Isa = enum {
    portable,
    avx2,

    /// AVX2 and FMA, when the CPU has them and the OS saves their registers.
    pub fn detect() Isa {
        if (!x86 or !llvm) return .portable;
        if (cpuid(0, 0)[0] < 7) return .portable;
        const one = cpuid(1, 0)[2];
        const need = (1 << 12) | (1 << 27) | (1 << 28); // FMA, OSXSAVE, AVX
        if (one & need != need) return .portable;
        if (xcr0() & 6 != 6) return .portable;
        return if (cpuid(7, 0)[1] & (1 << 5) != 0) .avx2 else .portable;
    }
};

fn cpuid(leaf: u32, sub: u32) [4]u32 {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [leaf] "{eax}" (leaf),
          [sub] "{ecx}" (sub),
    );
    return .{ a, b, c, d };
}

fn xcr0() u32 {
    return asm volatile ("xgetbv"
        : [low] "={eax}" (-> u32),
        : [index] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
}

/// c[r][0..16] += sum over i of a[r][i] * panel[i][0..16], for `rows` rows.
/// Strides are in floats; the panel is 32-byte aligned.
pub fn addProduct(isa: Isa, rows: usize, depth: usize, a: [*]const f32, a_stride: usize, panel: [*]const f32, c: [*]f32, c_stride: usize) void {
    if (depth == 0) return;
    if (x86 and llvm) {
        if (isa == .avx2) return tiles(6, avxTile, rows, depth, a, a_stride, panel, c, c_stride);
    }
    // Sixteen registers hold three rows of accumulators, thirty-two hold six.
    tiles(if (arm) 6 else 3, plainTile, rows, depth, a, a_stride, panel, c, c_stride);
}

inline fn tiles(comptime most: usize, comptime tile: anytype, rows: usize, depth: usize, a: [*]const f32, a_stride: usize, panel: [*]const f32, c: [*]f32, c_stride: usize) void {
    var row: usize = 0;
    while (row + most <= rows) : (row += most) tile(most, depth, a + row * a_stride, a_stride, panel, c + row * c_stride, c_stride);
    inline for (1..most) |left| {
        if (rows - row == left) tile(left, depth, a + row * a_stride, a_stride, panel, c + row * c_stride, c_stride);
    }
}

fn plainTile(comptime rows: usize, depth: usize, a: [*]const f32, a_stride: usize, panel: [*]const f32, c: [*]f32, c_stride: usize) void {
    var sums: [rows][4]F4 = undefined;
    inline for (0..rows) |r| inline for (0..4) |v| {
        sums[r][v] = c[r * c_stride + v * 4 ..][0..4].*;
    };
    for (0..depth) |i| {
        const weights: [4]F4 = @bitCast(panel[i * PANEL ..][0..PANEL].*);
        inline for (0..rows) |r| {
            const x: F4 = @splat(a[r * a_stride + i]);
            inline for (0..4) |v| {
                sums[r][v] = if (arm) @mulAdd(F4, x, weights[v], sums[r][v]) else sums[r][v] + x * weights[v];
            }
        }
    }
    inline for (0..rows) |r| inline for (0..4) |v| {
        c[r * c_stride + v * 4 ..][0..4].* = sums[r][v];
    };
}

fn avxTile(comptime rows: usize, depth: usize, a: [*]const f32, a_stride: usize, panel: [*]const f32, c: [*]f32, c_stride: usize) void {
    const body = comptime text: {
        // Rows 0-2 off one pointer, rows 3-5 off another, so x86 addressing reaches all six.
        const a_at = [6][]const u8{ "(%[a])", "(%[a],%[as])", "(%[a],%[as],2)", "(%[a3])", "(%[a3],%[as])", "(%[a3],%[as],2)" };
        const c_at = [6][]const u8{ "(%[c])", "(%[c],%[cs])", "(%[c],%[cs],2)", "(%[c3])", "(%[c3],%[cs])", "(%[c3],%[cs],2)" };
        var out: []const u8 = "";
        for (0..rows) |r| {
            out = out ++ std.fmt.comptimePrint("vmovups {s}, %%ymm{d}\nvmovups 32{s}, %%ymm{d}\n", .{ c_at[r], 4 + 2 * r, c_at[r], 5 + 2 * r });
        }
        out = out ++ "1:\nvmovaps (%[b]), %%ymm0\nvmovaps 32(%[b]), %%ymm1\n";
        for (0..rows) |r| {
            out = out ++ std.fmt.comptimePrint("vbroadcastss {s}, %%ymm2\nvfmadd231ps %%ymm0, %%ymm2, %%ymm{d}\nvfmadd231ps %%ymm1, %%ymm2, %%ymm{d}\n", .{ a_at[r], 4 + 2 * r, 5 + 2 * r });
        }
        out = out ++ "add $4, %[a]\nadd $4, %[a3]\nadd $64, %[b]\ndec %[n]\njnz 1b\n";
        for (0..rows) |r| {
            out = out ++ std.fmt.comptimePrint("vmovups %%ymm{d}, {s}\nvmovups %%ymm{d}, 32{s}\n", .{ 4 + 2 * r, c_at[r], 5 + 2 * r, c_at[r] });
        }
        break :text out ++ "vzeroupper";
    };
    var a_low = a;
    var a_high = a + if (rows > 3) 3 * a_stride else 0;
    var b = panel;
    var n = depth;
    asm volatile (body
        : [a] "+&r" (a_low),
          [a3] "+&r" (a_high),
          [b] "+&r" (b),
          [n] "+&r" (n),
        : [c] "r" (c),
          [c3] "r" (c + if (rows > 3) 3 * c_stride else 0),
          [as] "r" (a_stride * 4),
          [cs] "r" (c_stride * 4),
        : avx_clobbers);
}

/// c[0..64] += sum over i of a[i] * the four panels' row i: one row against
/// 64 columns, wide enough to keep the multipliers busy between additions.
/// The panels follow each other, `depth` rows each.
pub fn addProductRow(isa: Isa, depth: usize, a: [*]const f32, panels: [*]const f32, c: [*]f32) void {
    if (depth == 0) return;
    if (x86 and llvm and isa == .avx2) {
        const body = comptime text: {
            const at = [4][]const u8{ "(%[b])", "(%[b],%[ps])", "(%[b],%[ps],2)", "(%[b3])" };
            const half = [4][]const u8{ "32(%[b])", "32(%[b],%[ps])", "32(%[b],%[ps],2)", "32(%[b3])" };
            var out: []const u8 = "";
            for (0..8) |v| out = out ++ std.fmt.comptimePrint("vmovups {d}(%[c]), %%ymm{d}\n", .{ v * 32, v });
            out = out ++ "1:\nvbroadcastss (%[a]), %%ymm8\n";
            for (0..4) |p| out = out ++ std.fmt.comptimePrint("vfmadd231ps {s}, %%ymm8, %%ymm{d}\nvfmadd231ps {s}, %%ymm8, %%ymm{d}\n", .{ at[p], 2 * p, half[p], 2 * p + 1 });
            out = out ++ "add $4, %[a]\nadd $64, %[b]\nadd $64, %[b3]\ndec %[n]\njnz 1b\n";
            for (0..8) |v| out = out ++ std.fmt.comptimePrint("vmovups %%ymm{d}, {d}(%[c])\n", .{ v, v * 32 });
            break :text out ++ "vzeroupper";
        };
        var from = a;
        var b = panels;
        var b3 = panels + 3 * depth * PANEL;
        var n = depth;
        asm volatile (body
            : [a] "+&r" (from),
              [b] "+&r" (b),
              [b3] "+&r" (b3),
              [n] "+&r" (n),
            : [c] "r" (c),
              [ps] "r" (depth * PANEL * 4),
            : avx_clobbers);
        return;
    }
    if (arm) {
        // Four additions in flight for each of the four units.
        var sums: [16]F4 = undefined;
        inline for (0..16) |v| sums[v] = c[v * 4 ..][0..4].*;
        for (0..depth) |i| {
            const x: F4 = @splat(a[i]);
            inline for (0..4) |p| {
                const from = panels + (p * depth + i) * PANEL;
                inline for (0..4) |v| {
                    const w: F4 = from[v * 4 ..][0..4].*;
                    sums[p * 4 + v] = @mulAdd(F4, x, w, sums[p * 4 + v]);
                }
            }
        }
        inline for (0..16) |v| c[v * 4 ..][0..4].* = sums[v];
        return;
    }
    for (0..4) |p| addProduct(isa, 1, depth, a, 0, panels + p * depth * PANEL, c + p * PANEL, 0);
}

/// Everything vzeroupper touches. Named as xmm: a build for baseline x86-64
/// has no ymm registers and silently ignores their names.
const avx_clobbers: std.builtin.assembly.Clobbers = clobbers: {
    var all: std.builtin.assembly.Clobbers = .{ .memory = true, .cc = true };
    for (0..16) |i| @field(all, std.fmt.comptimePrint("xmm{d}", .{i})) = true;
    break :clobbers all;
};

inline fn splat(value: f32) F8 {
    return @splat(value);
}

/// Nearest whole number for |x| < 2^22, without the call baseline x86-64
/// needs for @round.
inline fn nearest(x: F8) F8 {
    const magic = splat(12582912.0);
    return (x + magic) - magic;
}

/// sin(x)^2, within 2e-7 for |x| up to a few thousand.
pub inline fn sinSquared(x: F8) F8 {
    const s = sinHalfTurn(x)[0];
    return s * s;
}

/// sin(x), same range.
pub inline fn sin(x: F8) F8 {
    const s, const turns = sinHalfTurn(x);
    // Odd multiples of pi flip the sign.
    const odd = @as(U8, @bitCast(turns)) << @splat(31);
    return @bitCast(@as(U8, @bitCast(s)) ^ odd);
}

pub inline fn cos(x: F8) F8 {
    return sin(x + splat(std.math.pi / 2.0));
}

inline fn sinHalfTurn(x: F8) struct { F8, I8 } {
    const n = nearest(x * splat(1.0 / std.math.pi));
    // pi in three parts so n * part is exact for the first two.
    var r = x - n * splat(3.140625);
    r = r - n * splat(9.67502593994140625e-4);
    r = r - n * splat(1.50995799e-7);
    const z = r * r;
    var p = z * splat(2.6083159809786593541503e-06) + splat(-0.0001981069071916863322258);
    p = p * z + splat(0.00833307858556509017944336);
    p = p * z + splat(-0.166666597127914428710938);
    return .{ r + r * z * p, @intFromFloat(n) };
}

/// e^x, 2e-7 relative; clamped so it never leaves the finite range.
pub inline fn exp(value: F8) F8 {
    const x = @min(@max(value, splat(-87.0)), splat(88.0));
    const n = nearest(x * splat(1.44269504088896341));
    var r = x - n * splat(0.693359375);
    r = r + n * splat(2.12194440e-4);
    var p = r * splat(1.9875691500e-4) + splat(1.3981999507e-3);
    p = p * r + splat(8.3334519073e-3);
    p = p * r + splat(4.1665795894e-2);
    p = p * r + splat(1.6666665459e-1);
    p = p * r + splat(5.0000001201e-1);
    const e = r * r * p + r + splat(1.0);
    const bits: I8 = (@as(I8, @intFromFloat(n)) + @as(I8, @splat(127))) << @splat(23);
    return e * @as(F8, @bitCast(bits));
}

pub inline fn sigmoid(x: F8) F8 {
    return splat(1.0) / (splat(1.0) + exp(-x));
}

pub inline fn tanh(x: F8) F8 {
    const near = @abs(x) < splat(0.625);
    const z = x * x;
    // Near zero 1 - e would lose digits: Cephes' polynomial there.
    var p = z * splat(-5.70498872745e-3) + splat(2.06390887954e-2);
    p = p * z + splat(-5.37397155531e-2);
    p = p * z + splat(1.33314422036e-1);
    p = p * z + splat(-3.33332819422e-1);
    const small = x + x * z * p;
    const e = exp(x + x);
    const large = splat(1.0) - splat(2.0) / (e + splat(1.0));
    return @select(f32, near, small, large);
}

/// ALBERT's "gelu_new".
pub inline fn geluTanh(x: F8) F8 {
    return splat(0.5) * x * (splat(1.0) + tanh(splat(0.7978845608028654) * (x + splat(0.044715) * x * x * x)));
}

pub inline fn leaky(x: F8, slope: f32) F8 {
    return @select(f32, x < splat(0), x * splat(slope), x);
}

/// Apply `function` to every value; `values.len` is a multiple of 8.
pub inline fn map(values: []f32, comptime function: fn (F8) callconv(.@"inline") F8) void {
    var i: usize = 0;
    while (i + 8 <= values.len) : (i += 8) values[i..][0..8].* = function(values[i..][0..8].*);
}

/// Softmax over `count` values; the rest of the last group of eight is scratch.
pub fn softmax(values: []f32, count: usize) void {
    var top: f32 = -std.math.inf(f32);
    for (values[0..count]) |v| top = @max(top, v);
    var total: f64 = 0;
    var i: usize = 0;
    while (i < count) : (i += 8) values[i..][0..8].* = exp(@as(F8, values[i..][0..8].*) - splat(top));
    for (values[0..count]) |v| total += v;
    const scale: F8 = @splat(@floatCast(1.0 / total));
    i = 0;
    while (i < count) : (i += 8) values[i..][0..8].* = @as(F8, values[i..][0..8].*) * scale;
}

/// Read `count` f32 or bf16 values from unaligned little-endian bytes.
pub inline fn load8(comptime half: bool, bytes: [*]const u8) F8 {
    if (half) {
        const raw: @Vector(8, u16) = @bitCast(bytes[0..16].*);
        return @bitCast(@as(U8, @intCast(raw)) << @splat(16));
    }
    return @bitCast(bytes[0..32].*);
}

test "sine, exponential, tanh against libm" {
    var worst_sin: f64 = 0;
    var worst_cos: f64 = 0;
    var worst_exp: f64 = 0;
    var worst_tanh: f64 = 0;
    var i: i32 = -20000;
    while (i <= 20000) : (i += 1) {
        const x: f32 = @as(f32, @floatFromInt(i)) * 0.0071;
        worst_sin = @max(worst_sin, @abs(@as(f64, sin(@splat(x))[3]) - @sin(@as(f64, x))));
        worst_cos = @max(worst_cos, @abs(@as(f64, cos(@splat(x))[3]) - @cos(@as(f64, x))));
        const y = x * 0.5;
        worst_exp = @max(worst_exp, @abs(@as(f64, exp(@splat(y))[0]) / @exp(@as(f64, y)) - 1));
        worst_tanh = @max(worst_tanh, @abs(@as(f64, tanh(@splat(y))[0]) - std.math.tanh(@as(f64, y))));
    }
    try std.testing.expect(worst_sin < 4e-7);
    try std.testing.expect(worst_cos < 9e-6); // x + pi/2 rounds in f32
    try std.testing.expect(worst_exp < 4e-7);
    try std.testing.expect(worst_tanh < 3e-7);
}

test "matrix tiles agree with a plain sum on every row count and both forms" {
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    var a: [13 * 40]f32 = undefined;
    var panel: [37 * PANEL]f32 align(64) = undefined;
    for (&a) |*v| v.* = r.float(f32) - 0.5;
    for (&panel) |*v| v.* = r.float(f32) - 0.5;
    for ([_]Isa{ .portable, Isa.detect() }) |isa| for (0..14) |rows| for ([_]usize{ 1, 2, 37 }) |depth| {
        var c: [14 * 20]f32 = @splat(0.25);
        addProduct(isa, rows, depth, &a, 40, &panel, &c, 20);
        for (0..14) |row| for (0..20) |column| {
            var want: f64 = 0.25;
            if (row < rows and column < PANEL) for (0..depth) |i| {
                want += @as(f64, a[row * 40 + i]) * panel[i * PANEL + column];
            };
            try std.testing.expect(@abs(want - c[row * 20 + column]) < 2e-6);
        };
    };
    var panels: [4 * 37 * PANEL]f32 align(64) = undefined;
    for (&panels) |*v| v.* = r.float(f32) - 0.5;
    for ([_]Isa{ .portable, Isa.detect() }) |isa| {
        var c: [64]f32 = @splat(-1);
        addProductRow(isa, 37, &a, &panels, &c);
        for (c, 0..) |got, column| {
            var want: f64 = -1;
            for (0..37) |i| want += @as(f64, a[i]) * panels[(column / PANEL * 37 + i) * PANEL + column % PANEL];
            try std.testing.expect(@abs(want - got) < 2e-6);
        }
    }
}
