//! Products of a batch of rows with a stored matrix, on the processor. The
//! common types are multiplied as whole numbers; every other type is opened
//! row by row and multiplied as f32.
const std = @import("std");
const quantized = @import("quantized_linear");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const Matrix = @import("model.sig").Matrix;

pub const V = @Vector(8, f32);
/// Numbers in the longest row.
pub const most_in = 1 << 15;

/// How a type is multiplied.
const Way = enum { q4k, q5k, q6k, bytes, open };

pub const Engine = struct {
    pool: *Pool,
    /// Room for one batch in whole numbers.
    room: []Room,
    /// Everything as f32, to prove the rest against.
    exact: bool = false,

    pub const Room = extern struct { bytes: [64]u8 align(64) };
    /// How much `room` for `count` rows of `in` numbers.
    pub fn roomFor(count: usize, in: usize) usize {
        return 1 + count * @max(in / 256 * @sizeOf(quantized.Q8KBlock), in / 32 * @sizeOf(quantized.Q80Block)) / @sizeOf(Room);
    }

    /// A packed type that is opened number by number, which is slow.
    pub fn slow(m: *const Matrix) bool {
        const e: Engine = .{ .pool = undefined, .room = undefined };
        return e.wayOf(m) == .open and switch (m.type) {
            .f32, .f16, .bf16 => false,
            else => true,
        };
    }
    fn wayOf(e: *const Engine, m: *const Matrix) Way {
        if (e.exact) return .open;
        return switch (m.type) {
            .q4_k => .q4k,
            .q5_k => if (@hasDecl(quantized, "dotQ5KQ8KTile")) .q5k else .open,
            .q6_k => .q6k,
            .q8_0, .q4_0 => .bytes,
            else => .open,
        };
    }

    /// out = x m' + bias; `x` holds `count` rows of `m.in` numbers.
    pub fn product(e: *const Engine, m: *const Matrix, count: usize, x: []const f32, bias: []const f32, out: []f32) void {
        const job: Product = .{ .e = e, .m = m, .count = count, .x = x, .bias = bias, .out = out, .way = e.wayOf(m) };
        if (job.way != .open) {
            const step: Prepare = .{ .p = &job };
            if (count < 4) {
                for (0..count) |i| step.run(i);
            } else e.pool.each(count, &step);
        }
        const threads = e.pool.helpers + 1;
        const work = m.out * m.in * count;
        const parts = if (threads == 1 or work < 1 << 15) 1 else @min(threads * 4, (m.out + 7) / 8);
        const share: Share = .{ .p = &job, .parts = parts };
        e.pool.each(parts, &share);
    }

    const Product = struct {
        e: *const Engine,
        m: *const Matrix,
        count: usize,
        x: []const f32,
        bias: []const f32,
        out: []f32,
        way: Way,

        fn q8k(p: *const Product, i: usize) [*]quantized.Q8KBlock {
            const all: [*]quantized.Q8KBlock = @ptrCast(@alignCast(p.e.room.ptr));
            return all + i * (p.m.in / 256);
        }
        fn q80(p: *const Product, i: usize) [*]quantized.Q80Block {
            const all: [*]quantized.Q80Block = @ptrCast(@alignCast(p.e.room.ptr));
            return all + i * (p.m.in / 32);
        }

        fn range(p: *const Product, from: usize, to: usize) void {
            if (p.way == .bytes and quantized.matrixProducts()) return p.twoByTwo(from, to);
            var open: [most_in]f32 align(64) = undefined;
            for (from..to) |r| {
                const row = p.m.row(r);
                const line = switch (p.way) {
                    .open => blk: {
                        widen(p.m.type, row, open[0..p.m.in]);
                        break :blk open[0..p.m.in];
                    },
                    .bytes => if (p.m.type == .q4_0) blk: {
                        nibbles(row, std.mem.sliceAsBytes(&open));
                        break :blk open[0..0];
                    } else open[0..0],
                    else => open[0..0],
                };
                const add = if (p.bias.len > 0) p.bias[r] else 0;
                var i: usize = 0;
                while (i + 4 <= p.count) : (i += 4) p.tile(4, r, i, row, line, std.mem.sliceAsBytes(&open), add);
                while (i < p.count) : (i += 1) p.tile(1, r, i, row, line, std.mem.sliceAsBytes(&open), add);
            }
        }
        /// Two rows of the matrix with up to four of `x` at a time.
        fn twoByTwo(p: *const Product, from: usize, to: usize) void {
            var wide: [2][most_in / 32 * 34]u8 align(64) = undefined;
            const blocks = p.m.in / 32;
            var r = from;
            while (r < to) : (r += 2) {
                // An odd one at the end stands beside itself.
                const both = [2]usize{ r, @min(r + 1, to - 1) };
                var w: [2][*]const u8 = undefined;
                for (&w, both, &wide) |*q, at, *room| {
                    const row = p.m.row(at);
                    q.* = row.ptr;
                    if (p.m.type != .q4_0) continue;
                    nibbles(row, room);
                    q.* = room;
                }
                var i: usize = 0;
                while (i < p.count) {
                    const left = p.count - i;
                    if (left > 2) p.four(2, w, both, i, blocks) else p.four(1, w, both, i, blocks);
                    i += if (left > 2) 4 else 2;
                }
            }
        }
        inline fn four(p: *const Product, comptime pairs: usize, w: [2][*]const u8, both: [2]usize, first: usize, blocks: usize) void {
            var a: [2 * pairs][*]const quantized.Q80Block = undefined;
            for (&a, 0..) |*q, k| q.* = p.q80(@min(first + k, p.count - 1));
            for (quantized.dotQ80Q80Pair(pairs, w, a, blocks), both) |got, r| {
                const add = if (p.bias.len > 0) p.bias[r] else 0;
                for (got, 0..) |g, k| if (first + k < p.count) {
                    p.out[(first + k) * p.m.out + r] = g + add;
                };
            }
        }
        inline fn tile(p: *const Product, comptime n: usize, r: usize, first: usize, row: []const u8, line: []const f32, wide: []const u8, add: f32) void {
            const in = p.m.in;
            const got: [n]f32 = switch (p.way) {
                inline .q4k, .q5k, .q6k => |way| blk: {
                    var a: [n][*]const quantized.Q8KBlock = undefined;
                    for (&a, 0..) |*q, k| q.* = p.q8k(first + k);
                    break :blk switch (way) {
                        .q4k => quantized.dotQ4KQ8KTile(n, row, a, in / 256),
                        .q5k => if (@hasDecl(quantized, "dotQ5KQ8KTile")) quantized.dotQ5KQ8KTile(n, row, a, in / 256) else unreachable,
                        else => quantized.dotQ6KQ8KTile(n, row, a, in / 256),
                    };
                },
                .bytes => blk: {
                    var a: [n][*]const quantized.Q80Block = undefined;
                    for (&a, 0..) |*q, k| q.* = p.q80(first + k);
                    break :blk quantized.dotQ80Q80Tile(n, if (p.m.type == .q4_0) wide else row, a, in / 32);
                },
                .open => blk: {
                    var a: [n][*]const f32 = undefined;
                    for (&a, 0..) |*q, k| q.* = p.x[(first + k) * in ..].ptr;
                    break :blk dots(n, line, a);
                },
            };
            for (got, 0..) |g, k| p.out[(first + k) * p.m.out + r] = g + add;
        }
    };
    const Prepare = struct {
        p: *const Product,
        pub fn run(s: *const Prepare, i: usize) void {
            const p = s.p;
            const x = p.x[i * p.m.in ..][0..p.m.in];
            // The lengths fit: the file's own rows are of whole blocks.
            if (p.way == .bytes) quantized.quantizeQ80(x, p.q80(i)[0 .. x.len / 32]) catch unreachable else quantized.quantizeQ8K(x, p.q8k(i)[0 .. x.len / 256]) catch unreachable;
        }
    };
    const Share = struct {
        p: *const Product,
        parts: usize,
        pub fn run(s: *const Share, i: usize) void {
            const rows = s.p.m.out;
            s.p.range(i * rows / s.parts, (i + 1) * rows / s.parts);
        }
    };
};

/// Goes towards `most` and never past it; 0: as it is.
pub fn capped(x: f32, most: f32) f32 {
    return if (most == 0) x else most * (2 / (1 + @exp(-2 * x / most)) - 1);
}
pub inline fn halves(from: [*]const f16) V {
    return @floatCast(@as(@Vector(8, f16), from[0..8].*));
}
fn widen(t: exported.quantize.Type, row: []const u8, out: []f32) void {
    var i: usize = 0;
    switch (t) {
        .f32 => return @memcpy(std.mem.sliceAsBytes(out), row),
        .f16 => while (i + 8 <= out.len) : (i += 8) {
            const h: @Vector(8, f16) = @bitCast(row[2 * i ..][0..16].*);
            out[i..][0..8].* = @as(V, @floatCast(h));
        },
        .bf16 => while (i + 8 <= out.len) : (i += 8) {
            const h: @Vector(8, u16) = @bitCast(row[2 * i ..][0..16].*);
            out[i..][0..8].* = @as(V, @bitCast(@as(@Vector(8, u32), h) << @splat(16)));
        },
        else => {},
    }
    const done = if (i > 0) 2 * i else 0;
    // The type and the length were checked when the file was opened.
    if (i < out.len) exported.quantize.decodeRow(t, row[done..], out[i..]) catch unreachable;
}
/// Q4_0 as the same numbers in Q8_0.
fn nibbles(row: []const u8, out: []u8) void {
    var from: usize = 0;
    var to: usize = 0;
    while (from < row.len) : ({
        from += 18;
        to += 34;
    }) {
        out[to..][0..2].* = row[from..][0..2].*;
        const pairs: @Vector(16, u8) = row[from + 2 ..][0..16].*;
        const eight: @Vector(16, u8) = @splat(8);
        out[to + 2 ..][0..16].* = (pairs & @as(@Vector(16, u8), @splat(15))) -% eight;
        out[to + 18 ..][0..16].* = (pairs >> @splat(4)) -% eight;
    }
}
/// `x` against `n` rows as long.
pub fn dots(comptime n: usize, x: []const f32, y: [n][*]const f32) [n]f32 {
    var sums: [n][2]V = @splat(@splat(@splat(0)));
    var i: usize = 0;
    while (i + 16 <= x.len) : (i += 16) {
        const a: V = x[i..][0..8].*;
        const b: V = x[i + 8 ..][0..8].*;
        inline for (0..n) |k| {
            sums[k][0] = @mulAdd(V, a, y[k][i..][0..8].*, sums[k][0]);
            sums[k][1] = @mulAdd(V, b, y[k][i + 8 ..][0..8].*, sums[k][1]);
        }
    }
    var out: [n]f32 = undefined;
    inline for (0..n) |k| out[k] = @reduce(.Add, sums[k][0] + sums[k][1]);
    while (i < x.len) : (i += 1) for (0..n) |k| {
        out[k] += x[i] * y[k][i];
    };
    return out;
}
/// Of a remembered row, held in half the bits, with a whole one.
pub fn dotHalf(x: []const f16, y: [*]const f32) f32 {
    var sums: [2]V = @splat(@splat(0));
    var i: usize = 0;
    while (i + 16 <= x.len) : (i += 16) {
        sums[0] = @mulAdd(V, halves(x[i..].ptr), y[i..][0..8].*, sums[0]);
        sums[1] = @mulAdd(V, halves(x[i + 8 ..].ptr), y[i + 8 ..][0..8].*, sums[1]);
    }
    var out = @reduce(.Add, sums[0] + sums[1]);
    while (i < x.len) : (i += 1) out += @as(f32, x[i]) * y[i];
    return out;
}
/// to += scale * x
pub fn addHalf(to: []f32, x: [*]const f16, scale: f32) void {
    var i: usize = 0;
    while (i + 8 <= to.len) : (i += 8) to[i..][0..8].* = @mulAdd(V, halves(x + i), @splat(scale), to[i..][0..8].*);
    while (i < to.len) : (i += 1) to[i] += @as(f32, x[i]) * scale;
}
/// As its models were trained: through a tanh.
pub fn gelu(x: f32) f32 {
    const y = 0.7978845608028654 * (x + 0.044715 * x * x * x);
    return 0.5 * x * (1 + std.math.tanh(y));
}
pub fn toHalves(x: []const f32, to: [*]f16) void {
    var i: usize = 0;
    while (i + 8 <= x.len) : (i += 8) to[i..][0..8].* = @as(@Vector(8, f16), @floatCast(@as(V, x[i..][0..8].*)));
    while (i < x.len) : (i += 1) to[i] = @floatCast(x[i]);
}
