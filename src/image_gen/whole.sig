//! Products of rows with a matrix as its file stores it, in whole numbers on
//! the processor: Q6_K and Q8_0. What goes in is rounded to 8 bits, block by
//! block, as GGML's own backend for processors does it, so a matrix is never
//! unfolded: that saves the memory and most of the time of f32.
const std = @import("std");
const builtin = @import("builtin");
const quantized = @import("quantized_linear");
const kernels = @import("kernels.sig");
const Pool = @import("task_pool").Pool;

/// Rows of x that a part goes through together: they stay near the core.
const together = 128;
/// Outputs of a part; packed eight at a time.
const outputs_each = 64;
const eight = quantized.PACKED_ROWS;
const longest = 10240;

/// Whether this program was built with the instructions that make it worth it.
const quick = switch (builtin.cpu.arch) {
    .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .avx2),
    .aarch64 => true,
    else => false,
};

pub const Way = enum { six, eight };
/// null: such a matrix is multiplied in f32.
pub fn wayOf(kind: kernels.Type, inputs: u64) ?Way {
    if (!quick or inputs > longest) return null;
    return switch (kind) {
        .q6_k => if (inputs % 256 == 0) .six else null,
        .q8_0 => if (inputs % 32 == 0) .eight else null,
        else => null,
    };
}

/// Bytes for a rounded row.
fn rounded(way: Way, inputs: usize) usize {
    return switch (way) {
        .six => inputs / 256 * @sizeOf(quantized.Q8KBlock),
        .eight => inputs / 32 * @sizeOf(quantized.Q80Block),
    };
}
/// Memory that a product needs.
pub fn room(way: Way, rows: u64, inputs: u64) u64 {
    return rows * rounded(way, @intCast(inputs));
}

pub const Product = struct {
    way: Way,
    rows: usize,
    inputs: usize,
    outputs: usize,
    /// [rows][inputs]
    x: [*]const f32,
    /// [outputs][inputs], as stored.
    w: [*]const u8,
    /// [rows][line]
    out: [*]f32,
    line: usize,
    /// `room` bytes.
    scratch: u64,

    /// out[row][output] = sum over k of x[row][k] * w[output][k].
    pub fn run(p: *const Product, pool: *Pool) void {
        pool.each(p.rows, &Round{ .p = p });
        const share: Share = .{ .p = p, .down = (p.rows + together - 1) / together };
        pool.each(share.down * ((p.outputs + outputs_each - 1) / outputs_each), &share);
    }
    fn six(p: *const Product, row: usize) [*]quantized.Q8KBlock {
        return @as([*]quantized.Q8KBlock, @ptrFromInt(p.scratch)) + row * (p.inputs / 256);
    }
    fn small(p: *const Product, row: usize) [*]quantized.Q80Block {
        return @as([*]quantized.Q80Block, @ptrFromInt(p.scratch)) + row * (p.inputs / 32);
    }

    const Round = struct {
        p: *const Product,
        pub fn run(r: *const Round, row: usize) void {
            const p = r.p;
            const from = p.x[row * p.inputs ..][0..p.inputs];
            // The lengths were looked at in `wayOf`.
            switch (p.way) {
                .six => quantized.quantizeQ8K(from, p.six(row)[0 .. p.inputs / 256]) catch unreachable,
                .eight => quantized.quantizeQ80(from, p.small(row)[0 .. p.inputs / 32]) catch unreachable,
            }
        }
    };
    const Share = struct {
        p: *const Product,
        /// Parts one below the other.
        down: usize,

        pub fn run(s: *const Share, part: usize) void {
            const p = s.p;
            const first = (part % s.down) * together;
            const rows: usize = @min(@as(usize, together), p.rows - first);
            const from = part / s.down * outputs_each;
            const until = @min(from + outputs_each, p.outputs);
            switch (p.way) {
                .six => p.sixes(first, rows, from, until),
                .eight => p.eights(first, rows, from, until),
            }
        }
    };

    fn sixes(p: *const Product, first: usize, rows: usize, from: usize, until: usize) void {
        const blocks = p.inputs / 256;
        const bytes = blocks * quantized.Q6_K_BLOCK_BYTES;
        var folded: [longest / 256 * quantized.Q6_K_X8_BLOCK_BYTES]u8 align(64) = undefined;
        var o = from;
        while (o + eight <= until) : (o += eight) {
            quantized.packQ6KX8(&folded, p.w[o * bytes ..][0 .. eight * bytes], blocks) catch unreachable;
            var r: usize = 0;
            while (r + 4 <= rows) : (r += 4) p.eightOf(4, &folded, blocks, first + r, o);
            while (r < rows) : (r += 1) p.eightOf(1, &folded, blocks, first + r, o);
        }
        while (o < until) : (o += 1) {
            const w = p.w[o * bytes ..][0..bytes];
            for (first..first + rows) |r| p.out[r * p.line + o] = quantized.dotQ6KQ8KTile(1, w, .{p.six(r)}, blocks)[0];
        }
    }
    inline fn eightOf(p: *const Product, comptime n: usize, folded: []const u8, blocks: usize, row: usize, o: usize) void {
        var x: [n][*]const quantized.Q8KBlock = undefined;
        for (&x, 0..) |*q, i| q.* = p.six(row + i);
        const got = quantized.dotQ6KX8Q8KTile(n, folded, x, blocks);
        for (got, 0..) |g, i| p.out[(row + i) * p.line + o ..][0..eight].* = g;
    }
    fn eights(p: *const Product, first: usize, rows: usize, from: usize, until: usize) void {
        const blocks = p.inputs / 32;
        const bytes = blocks * quantized.Q8_0_BLOCK_BYTES;
        if (quantized.matrixProducts()) {
            var o = from;
            while (o < until) : (o += 2) {
                // An odd one at the end stands beside itself.
                const both = [2]usize{ o, @min(o + 1, until - 1) };
                const w = [2][*]const u8{ p.w + both[0] * bytes, p.w + both[1] * bytes };
                var r: usize = 0;
                while (r + 4 <= rows) : (r += 4) {
                    const x: [4][*]const quantized.Q80Block = .{ p.small(first + r), p.small(first + r + 1), p.small(first + r + 2), p.small(first + r + 3) };
                    for (quantized.dotQ80Q80Pair(2, w, x, blocks), both) |got, to| for (got, 0..) |g, i| {
                        p.out[(first + r + i) * p.line + to] = g;
                    };
                }
                while (r < rows) : (r += 1) {
                    const x = p.small(first + r);
                    for (quantized.dotQ80Q80Pair(1, w, .{ x, x }, blocks), both) |got, to| p.out[(first + r) * p.line + to] = got[0];
                }
            }
            return;
        }
        for (from..until) |o| {
            const w = p.w[o * bytes ..][0..bytes];
            var r: usize = 0;
            while (r + 4 <= rows) : (r += 4) {
                const x: [4][*]const quantized.Q80Block = .{ p.small(first + r), p.small(first + r + 1), p.small(first + r + 2), p.small(first + r + 3) };
                for (quantized.dotQ80Q80Tile(4, w, x, blocks), 0..) |g, i| p.out[(first + r + i) * p.line + o] = g;
            }
            while (r < rows) : (r += 1) p.out[(first + r) * p.line + o] = quantized.dotQ80Q80Tile(1, w, .{p.small(first + r)}, blocks)[0];
        }
    }
};

test "products in whole numbers are those of f32 but for the rounding" {
    const t = std.testing;
    const S = struct {
        const rows = 131;
        const inputs = 512;
        const outputs = 75;
        var x: [rows * inputs]f32 = undefined;
        var w: [outputs * inputs / 32 * 34]u8 = undefined;
        var got: [rows * 80]f32 = undefined;
        var scratch: [rows * inputs * 2]u8 align(64) = undefined;
    };
    if (!quick) return error.SkipZigTest;
    var pool: Pool = .{};
    var random: std.Random.DefaultPrng = .init(4);
    const r = random.random();
    for (&S.x) |*v| v.* = r.floatNorm(f32);
    for ([_]Way{ .six, .eight }) |way| {
        const kind: kernels.Type = if (way == .six) .q6_k else .q8_0;
        const block: usize = if (way == .six) 210 else 34;
        const bytes = S.outputs * S.inputs / @as(usize, if (way == .six) 256 else 32) * block;
        r.bytes(S.w[0..bytes]);
        for (0..bytes / block) |i| {
            const b = S.w[i * block ..][0..block];
            const at: usize = if (way == .six) 208 else 0;
            std.mem.writeInt(u16, b[at..][0..2], @bitCast(@as(f16, 0.002)), .little);
            // It never holds -128.
            if (way == .eight) for (b[2..]) |*v| {
                if (v.* == 0x80) v.* = 0;
            };
        }
        try t.expect(wayOf(kind, S.inputs) == way and room(way, S.rows, S.inputs) <= S.scratch.len);
        @memset(&S.got, 7);
        const p: Product = .{ .way = way, .rows = S.rows, .inputs = S.inputs, .outputs = S.outputs, .x = &S.x, .w = &S.w, .out = &S.got, .line = 80, .scratch = @intFromPtr(&S.scratch) };
        p.run(&pool);
        for (0..S.rows) |row| {
            for (0..S.outputs) |o| {
                var want: f64 = 0;
                var size: f64 = 0;
                for (0..S.inputs) |k| {
                    const one: f64 = @as(f64, S.x[row * S.inputs + k]) * kernels.value(@intFromEnum(kind), @intFromPtr(&S.w), @intCast(o * S.inputs + k));
                    want += one;
                    size += one * one;
                }
                try t.expect(@abs(S.got[row * 80 + o] - want) <= 0.06 * @sqrt(size) + 1e-6);
            }
            // Nothing beside it was touched.
            try t.expect(S.got[row * 80 + S.outputs] == 7 and S.got[row * 80 + 79] == 7);
        }
    }
    try t.expect(wayOf(.f16, 512) == null and wayOf(.q6_k, 100) == null);
}
