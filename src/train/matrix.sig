//! Matrices for training on the CPU: products of rows against stored weights
//! (32 or 16 bit), and the row functions beside them. Generic over the number
//! type: f32 trains, on the matrix kernel the speech and embedding engines
//! run on; f64 proves the gradients.
//!
//! Every output number is made by the same sums in the same order whatever
//! the number of threads, so a run gives the same bits on any of them.
const std = @import("std");
const kernels = @import("tts_kokoro").kernels;
const Pool = @import("task_pool").Pool;
const quantize = @import("model_export").quantize;

const panel = kernels.PANEL;
/// Inner length taken at once: a panel's part stays in the first cache.
const depth_most = 256;
/// Rows taken at once; a multiple of the heights of all kernels.
const rows_most = 96;
/// Columns one part packs.
const cols_most = 256;

/// The curve that gates the inner numbers of a layer; `gelu` by its tanh form.
pub const Bend = enum { silu, gelu };
pub const Kind = enum { real, bf16, f16, boxed };

/// scale b a: a has `rank` rows of `cols`, b rows of `rank`.
pub fn Low(comptime F: type) type {
    return struct { a: []const F, b: []const F, rank: usize, cols: usize, scale: F };
}
/// Rows of numbers in memory, `stride` numbers apart.
pub fn Rows(comptime F: type) type {
    return struct {
        const Self = @This();
        ptr: [*]align(1) const u8,
        stride: usize,
        kind: Kind = .real,
        /// Of `boxed`: then parts begin at a multiple of 256.
        type: quantize.Type = .q4_0,
        /// Not 0: rows of heads of this size whose pairs lie side by side, as
        /// in the GGUF files of Llama.
        pairs: usize = 0,
        /// Row 0 is this one.
        above: usize = 0,
        /// Something of low rank that is added to what is stored.
        more: ?*const Low(F) = null,

        pub fn of(ptr: [*]const F, stride: usize) Self {
            return .{ .ptr = @ptrCast(ptr), .stride = stride };
        }
        /// `out.len` numbers of a row; stored as F they are not copied.
        pub inline fn part(self: *const Self, row: usize, first: usize, out: []F) []align(1) const F {
            const got = self.stored(row, first, out);
            const low = self.more orelse return got;
            if (got.ptr != @as([*]align(1) const F, @ptrCast(out.ptr))) for (out, got) |*o, x| {
                o.* = x;
            };
            const r = low.rank;
            for (0..r) |k| Matrix(F).add(out, low.a[k * low.cols + first ..][0..out.len], low.b[(self.above + row) * r + k] * low.scale);
            return out;
        }
        pub fn lineOf(self: *const Self, row: usize) usize {
            const line = self.above + row;
            if (self.pairs == 0) return line;
            const i = line % self.pairs;
            const half = self.pairs / 2;
            return line - i + (i % half) * 2 + i / half;
        }
        /// What cannot be read becomes no number, which the packing and the
        /// losses then find.
        fn unbox(self: *const Self, line: usize, first: usize, out: []F) void {
            std.debug.assert(first % self.type.blockLen() == 0);
            const size: usize = @intCast(self.type.rowBytes(self.stride) catch return @memset(out, std.math.nan(F)));
            const from = self.ptr + line * size + first / self.type.blockLen() * self.type.blockBytes();
            var at: usize = 0;
            while (at < out.len) : (at += 256) {
                var bytes: [2048]u8 = undefined;
                var x: [256]f32 = undefined;
                const n: usize = @min(256, out.len - at);
                const some = std.mem.alignForward(usize, n, self.type.blockLen());
                const len = some / self.type.blockLen() * self.type.blockBytes();
                @memcpy(bytes[0..len], from[at / self.type.blockLen() * self.type.blockBytes() ..][0..len]);
                quantize.decodeRow(self.type, bytes[0..len], x[0..some]) catch @memset(&x, std.math.nan(f32));
                for (out[at..][0..n], x[0..n]) |*o, v| o.* = @floatCast(v);
            }
        }
        inline fn stored(self: *const Self, row: usize, first: usize, out: []F) []align(1) const F {
            const line = self.lineOf(row);
            const at = line * self.stride + first;
            switch (self.kind) {
                .real => {
                    const from: [*]align(1) const F = @ptrCast(self.ptr + at * @sizeOf(F));
                    return from[0..out.len];
                },
                .bf16 => {
                    const from: [*]align(1) const u16 = @ptrCast(self.ptr + at * 2);
                    widenBrain(F, from[0..out.len], out);
                },
                .f16 => {
                    const from: [*]align(1) const f16 = @ptrCast(self.ptr + at * 2);
                    for (out, from[0..out.len]) |*o, x| o.* = x;
                },
                .boxed => self.unbox(line, first, out),
            }
            return out;
        }
    };
}
fn widenBrain(comptime F: type, from: []align(1) const u16, out: []F) void {
    var i: usize = 0;
    if (F == f32) while (i + 8 <= out.len) : (i += 8) {
        const half: @Vector(8, u16) = from[i..][0..8].*;
        const bits = @as(@Vector(8, u32), half) << @splat(16);
        out[i..][0..8].* = @as(@Vector(8, f32), @bitCast(bits));
    };
    while (i < out.len) : (i += 1) out[i] = @as(f32, @bitCast(@as(u32, from[i]) << 16));
}

pub fn Matrix(comptime F: type) type {
    return struct {
        pub const Source = Rows(F);
        const width = if (F == f32) 8 else 4;
        const V = @Vector(width, F);

        /// c += scale * a * b, where a is rows x depth, b is depth x cols.
        /// A turned factor is given as the rows of its transpose.
        pub const Product = struct {
            rows: usize,
            cols: usize,
            depth: usize,
            scale: F = 1,
            a: [*]const F,
            a_stride: usize,
            a_turned: bool = false,
            b: Source,
            b_turned: bool = false,
            c: [*]F,
            c_stride: usize,

            /// The part of `c` in the given ranges, on this thread. `first_col`
            /// is a multiple of 16.
            pub fn range(p: *const Product, isa: kernels.Isa, first_row: usize, end_row: usize, first_col: usize, end_col: usize) void {
                if (first_row >= end_row) return;
                var packed_b: [depth_most * cols_most]F align(64) = undefined;
                var packed_a: [rows_most * depth_most]F align(64) = undefined;
                var col = first_col;
                while (col < end_col) : (col += cols_most) {
                    const cols: usize = @min(cols_most, end_col - col);
                    var at: usize = 0;
                    while (at < p.depth) : (at += depth_most) {
                        const depth: usize = @min(depth_most, p.depth - at);
                        p.packB(&packed_b, at, depth, col, cols);
                        var row = first_row;
                        while (row < end_row) : (row += rows_most) {
                            const rows: usize = @min(rows_most, end_row - row);
                            var from = p.a + row * p.a_stride + at;
                            var stride = p.a_stride;
                            if (p.a_turned or p.scale != 1) {
                                p.packA(&packed_a, row, rows, at, depth);
                                from = &packed_a;
                                stride = depth_most;
                            }
                            var k: usize = 0;
                            while (k < cols) : (k += panel) {
                                const to = p.c + row * p.c_stride + col + k;
                                const strip: [*]const F = packed_b[k * depth ..].ptr;
                                if (cols - k >= panel) {
                                    tile(isa, rows, depth, from, stride, strip, to, p.c_stride);
                                } else {
                                    // The last columns go through a full tile.
                                    var edge: [rows_most * panel]F align(64) = undefined;
                                    const left = cols - k;
                                    for (0..rows) |r| @memcpy(edge[r * panel ..][0..left], (to + r * p.c_stride)[0..left]);
                                    for (0..rows) |r| @memset(edge[r * panel + left ..][0 .. panel - left], 0);
                                    tile(isa, rows, depth, from, stride, strip, &edge, panel);
                                    for (0..rows) |r| @memcpy((to + r * p.c_stride)[0..left], edge[r * panel ..][0..left]);
                                }
                            }
                        }
                    }
                }
            }
            /// Strips of 16 columns: strip[depth][16], zero past `cols`.
            fn packB(p: *const Product, out: []align(64) F, at: usize, depth: usize, col: usize, cols: usize) void {
                var line: [@max(cols_most, depth_most)]F = undefined;
                if (cols % panel != 0) {
                    const last = cols / panel * panel;
                    @memset(out[last * depth ..][0 .. panel * depth], 0);
                }
                if (p.b_turned) {
                    for (0..cols) |j| {
                        const from = p.b.part(col + j, at, line[0..depth]);
                        const to = out[j / panel * panel * depth + j % panel ..].ptr;
                        for (from, 0..) |x, i| to[i * panel] = x;
                    }
                    return;
                }
                for (0..depth) |i| {
                    const from = p.b.part(at + i, col, line[0..cols]);
                    var j: usize = 0;
                    while (j + panel <= cols) : (j += panel) out[j * depth + i * panel ..][0..panel].* = from[j..][0..panel].*;
                    if (j < cols) @memcpy(out[j * depth + i * panel ..][0 .. cols - j], from[j..cols]);
                }
            }
            fn packA(p: *const Product, out: []align(64) F, row: usize, rows: usize, at: usize, depth: usize) void {
                if (p.a_turned) {
                    for (0..depth) |i| {
                        const from = p.a + (at + i) * p.a_stride + row;
                        for (0..rows) |r| out[r * depth_most + i] = from[r] * p.scale;
                    }
                } else for (0..rows) |r| {
                    const from = p.a + (row + r) * p.a_stride + at;
                    for (out[r * depth_most ..][0..depth], from[0..depth]) |*o, x| o.* = x * p.scale;
                }
            }

            /// All of it, shared out.
            pub fn run(p: *const Product, isa: kernels.Isa, pool: *Pool) void {
                if (p.rows == 0 or p.cols == 0 or p.depth == 0) return;
                const threads = pool.helpers + 1;
                const work = p.rows * p.cols * p.depth;
                if (threads == 1 or work < 1 << 15) return p.range(isa, 0, p.rows, 0, p.cols);
                const want = threads * 2;
                // Boxed numbers can only be opened at whole boxes.
                const step = if (p.b.kind == .boxed and !p.b_turned) cols_most else std.math.clamp(std.mem.alignForward(usize, p.cols / want, panel), panel * 2, cols_most);
                const across = (p.cols + step - 1) / step;
                const down = if (across >= want) 1 else @min((want + across - 1) / across, (p.rows + 23) / 24);
                const part = Part{ .p = p, .isa = isa, .step = step, .across = across, .down = down };
                pool.each(across * down, &part);
            }
            const Part = struct {
                p: *const Product,
                isa: kernels.Isa,
                step: usize,
                across: usize,
                down: usize,
                pub fn run(s: *const Part, i: usize) void {
                    const col = (i % s.across) * s.step;
                    const y = i / s.across;
                    const high = ((s.p.rows + s.down - 1) / s.down + 5) / 6 * 6;
                    s.p.range(s.isa, @min(s.p.rows, y * high), @min(s.p.rows, (y + 1) * high), col, @min(s.p.cols, col + s.step));
                }
            };
        };

        inline fn tile(isa: kernels.Isa, rows: usize, depth: usize, a: [*]const F, a_stride: usize, b: [*]const F, c: [*]F, c_stride: usize) void {
            if (F == f32) return kernels.addProduct(isa, rows, depth, a, a_stride, b, c, c_stride);
            for (0..rows) |r| {
                var sums: @Vector(panel, F) = (c + r * c_stride)[0..panel].*;
                for (0..depth) |i| sums += @as(@Vector(panel, F), b[i * panel ..][0..panel].*) * @as(@Vector(panel, F), @splat(a[r * a_stride + i]));
                (c + r * c_stride)[0..panel].* = sums;
            }
        }

        // ── Rows ────────────────────────────────────────────────────────────

        inline fn vec(x: []const F, i: usize) V {
            return x[i..][0..width].*;
        }
        inline fn splat(x: F) V {
            return @splat(x);
        }
        inline fn expV(x: V) V {
            return if (F == f32) kernels.exp(x) else @exp(x);
        }
        /// Summed in f64, so that long rows keep their small parts.
        pub fn sumProduct(x: []const F, y: []const F) f64 {
            const D = @Vector(width, f64);
            var s: D = @splat(0);
            var i: usize = 0;
            while (i + width <= x.len) : (i += width) s += @as(D, vec(x, i)) * @as(D, vec(y, i));
            var total: f64 = @reduce(.Add, s);
            while (i < x.len) : (i += 1) total += @as(f64, x[i]) * y[i];
            return total;
        }
        /// to += scale * x
        pub fn add(to: []F, x: []const F, scale: F) void {
            var i: usize = 0;
            while (i + width <= to.len) : (i += width) to[i..][0..width].* = vec(to, i) + vec(x, i) * splat(scale);
            while (i < to.len) : (i += 1) to[i] += x[i] * scale;
        }
        pub fn largest(x: []const F) F {
            var top: V = @splat(-std.math.inf(F));
            var i: usize = 0;
            while (i + width <= x.len) : (i += width) top = @max(top, vec(x, i));
            var m: F = @reduce(.Max, top);
            while (i < x.len) : (i += 1) m = @max(m, x[i]);
            return m;
        }
        /// In place. Returns log of the sum before, so that -log p of any
        /// entry is the result minus its old value.
        pub fn softmax(x: []F) F {
            const top = largest(x);
            var i: usize = 0;
            while (i + width <= x.len) : (i += width) x[i..][0..width].* = expV(vec(x, i) - splat(top));
            if (i < x.len) {
                var tail: [width]F = @splat(-1000);
                for (x[i..], tail[0 .. x.len - i]) |v, *t| t.* = v - top;
                tail = expV(tail);
                @memcpy(x[i..], tail[0 .. x.len - i]);
            }
            const D = @Vector(width, f64);
            var s: D = @splat(0);
            i = 0;
            while (i + width <= x.len) : (i += width) s += @as(D, vec(x, i));
            var total: f64 = @reduce(.Add, s);
            while (i < x.len) : (i += 1) total += x[i];
            const scale: F = @floatCast(1 / total);
            for (x) |*v| v.* *= scale;
            return @floatCast(@as(f64, top) + @log(total));
        }

        /// y = x / rms(x) * gain
        pub fn norm(x: []const F, gain: []const F, eps: F, y: []F) void {
            const r: F = @floatCast(1 / @sqrt(sumProduct(x, x) / @as(f64, @floatFromInt(x.len)) + eps));
            for (y, x, gain) |*o, v, g| o.* = v * r * g;
        }
        /// dx += the pull through `norm`; `dgain` as well when it is there.
        pub fn normBack(x: []const F, gain: []const F, eps: F, dy: []const F, dx: []F, dgain: ?[]F) void {
            const n: f64 = @floatFromInt(x.len);
            const r: f64 = 1 / @sqrt(sumProduct(x, x) / n + eps);
            var along: f64 = 0;
            for (x, gain, dy) |v, g, d| along += @as(f64, v) * g * d;
            const back: F = @floatCast(along * r * r * r / n);
            const rf: F = @floatCast(r);
            for (dx, x, gain, dy) |*o, v, g, d| o.* += d * g * rf - v * back;
            if (dgain) |to| for (to, x, dy) |*o, v, d| {
                o.* += d * v * rf;
            };
        }
        /// z = silu(g) * u
        pub fn gate(g: []const F, u: []const F, z: []F) void {
            var i: usize = 0;
            while (i + width <= z.len) : (i += width) {
                const x = vec(g, i);
                z[i..][0..width].* = x / (splat(1) + expV(-x)) * vec(u, i);
            }
            while (i < z.len) : (i += 1) z[i] = g[i] / (1 + @exp(-g[i])) * u[i];
        }
        const root = @sqrt(2.0 / std.math.pi);
        /// z = the shape's curve of g, times u. (gelu: x/2 times 1 + tanh of
        /// sqrt(2/pi) (x + 0.044715 x^3), as `gelu_pytorch_tanh`.)
        pub fn gateBy(bend: Bend, g: []const F, u: []const F, z: []F) void {
            if (bend == .silu) return gate(g, u, z);
            for (z, g, u) |*o, x, v| o.* = 0.5 * x * (1 + std.math.tanh(root * (x + 0.044715 * x * x * x))) * v;
        }
        pub fn gateBackBy(bend: Bend, g: []const F, u: []const F, dz: []const F, dg: []F, du: []F) void {
            if (bend == .silu) return gateBack(g, u, dz, dg, du);
            for (dg, du, dz, g, u) |*ig, *iu, d, x, v| {
                const t = std.math.tanh(root * (x + 0.044715 * x * x * x));
                iu.* = d * 0.5 * x * (1 + t);
                ig.* = d * v * 0.5 * (1 + t + x * (1 - t * t) * root * (1 + 3 * 0.044715 * x * x));
            }
        }
        /// Writes dg and du from dz.
        pub fn gateBack(g: []const F, u: []const F, dz: []const F, dg: []F, du: []F) void {
            var i: usize = 0;
            while (i + width <= dz.len) : (i += width) {
                const x = vec(g, i);
                const s = splat(1) / (splat(1) + expV(-x));
                du[i..][0..width].* = vec(dz, i) * x * s;
                dg[i..][0..width].* = vec(dz, i) * vec(u, i) * s * (splat(1) + x * (splat(1) - s));
            }
            while (i < dz.len) : (i += 1) {
                const s = 1 / (1 + @exp(-g[i]));
                du[i] = dz[i] * g[i] * s;
                dg[i] = dz[i] * u[i] * s * (1 + g[i] * (1 - s));
            }
        }
    };
}

test "products: every shape, turned and scaled, against plain sums" {
    const S = struct {
        var pool: Pool = .{};
    };
    try S.pool.start(4);
    defer S.pool.stop();
    inline for (.{ f32, f64 }) |F| {
        const M = Matrix(F);
        const m = 61;
        const n = 83;
        const k = 270;
        const Big = struct {
            var a: [m * k]F = undefined;
            var at: [m * k]F = undefined;
            var b: [k * n]F = undefined;
            var bt: [k * n]F = undefined;
            var half: [k * n]u16 = undefined;
            var c: [m * n]F = undefined;
            var want: [m * n]F = undefined;
        };
        var r = std.Random.DefaultPrng.init(1);
        for (0..m) |i| for (0..k) |j| {
            Big.a[i * k + j] = r.random().float(F) - 0.5;
            Big.at[j * m + i] = Big.a[i * k + j];
        };
        for (0..k) |i| for (0..n) |j| {
            Big.half[i * n + j] = @truncate(@as(u32, @bitCast(r.random().float(f32) - 0.5)) >> 16);
            Big.b[i * n + j] = @as(f32, @bitCast(@as(u32, Big.half[i * n + j]) << 16));
            Big.bt[j * k + i] = Big.b[i * n + j];
        };
        for (0..m) |i| for (0..n) |j| {
            var s: f64 = 1;
            for (0..k) |q| s += -0.5 * @as(f64, Big.a[i * k + q]) * Big.b[q * n + j];
            Big.want[i * n + j] = @floatCast(s);
        };
        for (0..6) |way| {
            @memset(&Big.c, 1);
            const p = M.Product{
                .rows = m,
                .cols = n,
                .depth = k,
                .scale = -0.5,
                .a = if (way & 1 == 0) &Big.a else &Big.at,
                .a_stride = if (way & 1 == 0) k else m,
                .a_turned = way & 1 != 0,
                .b = if (way >= 4) .{ .ptr = @ptrCast(&Big.half), .stride = n, .kind = .bf16 } else if (way & 2 == 0) .of(&Big.b, n) else .of(&Big.bt, k),
                .b_turned = way < 4 and way & 2 != 0,
                .c = &Big.c,
                .c_stride = n,
            };
            p.run(kernels.Isa.detect(), &S.pool);
            for (Big.c, Big.want) |x, y| try std.testing.expectApproxEqAbs(y, x, 2e-5);
        }
    }
}
test "products with boxed numbers: on many threads as with opened ones" {
    const t = std.testing;
    const S = struct {
        const m = 7;
        const k = 40;
        const n = 1280;
        var pool: Pool = .{};
        var a: [m * n]f32 = undefined;
        var stored: [k * n * 2]u8 = undefined;
        var open: [k * n]f32 = undefined;
        var got: [m * n]f32 = undefined;
        var want: [m * n]f32 = undefined;
    };
    try S.pool.start(12);
    defer S.pool.stop();
    var r = std.Random.DefaultPrng.init(3);
    for (&S.a) |*x| x.* = r.random().float(f32) - 0.5;
    for ([_]quantize.Type{ .q4_0, .q8_0, .q6_k }) |kind| {
        const size: usize = @intCast(try kind.rowBytes(S.n));
        for (0..S.k) |i| {
            var line: [S.n]f32 = undefined;
            for (&line) |*x| x.* = r.random().float(f32) - 0.5;
            try quantize.encodeRow(kind, &line, S.stored[i * size ..][0..size], null, null);
            try quantize.decodeRow(kind, S.stored[i * size ..][0..size], S.open[i * S.n ..][0..S.n]);
        }
        const boxed: Rows(f32) = .{ .ptr = &S.stored, .stride = S.n, .kind = .boxed, .type = kind };
        // The way back through a weight, and the way there.
        for ([_]bool{ false, true }) |turned| {
            for ([_]*[S.m * S.n]f32{ &S.got, &S.want }, [_]Rows(f32){ boxed, .of(&S.open, S.n) }) |out, b| {
                @memset(out, 0);
                const p: Matrix(f32).Product = .{ .rows = S.m, .cols = if (turned) S.k else S.n, .depth = if (turned) S.n else S.k, .a = &S.a, .a_stride = S.n, .b = b, .b_turned = turned, .c = out, .c_stride = S.n };
                p.run(kernels.Isa.detect(), &S.pool);
            }
            for (S.got, S.want) |x, y| try t.expectApproxEqAbs(y, x, 1e-5);
        }
    }
}
