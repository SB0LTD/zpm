//! The products of products.metal on this Mac's chip, against plain sums on the
//! processor, and how fast they are:
//!   metal_products DECODER.ptx IMAGE.ptx
const std = @import("std");
const metal = @import("metal_card");
const decoder = @import("decoder_kernels");
const pictures = @import("image_kernels");

const print = std.debug.print;
var text_a: [8 << 20]u8 = undefined;
var text_b: [8 << 20]u8 = undefined;

fn good(code: c_int) !void {
    if (code == 0) return;
    print("{s}\n", .{metal.trouble()});
    return error.Card;
}
/// Memory of the chip that the processor sees as well.
const Place = struct {
    at: u64,
    fn of(bytes: usize) !Place {
        var at: u64 = 0;
        try good(metal.calls.cuMemAlloc_v2(&at, bytes));
        return .{ .at = at };
    }
    fn put(p: Place, x: []const u8) !void {
        try good(metal.calls.cuMemcpyHtoD_v2(p.at, x.ptr, x.len));
    }
    fn take(p: Place, x: []u8) !void {
        try good(metal.calls.cuMemcpyDtoH_v2(x.ptr, p.at, x.len));
    }
    fn free(p: Place) void {
        _ = metal.calls.cuMemFree_v2(p.at);
    }
};
fn launch(module: ?*anyopaque, name: [:0]const u8, blocks: u32, args: anytype, times: usize) !f64 {
    var f: ?*anyopaque = null;
    try good(metal.calls.cuModuleGetFunction(&f, module, name));
    var list: [32]?*const anyopaque = @splat(null);
    var n: usize = 0;
    inline for (.{ &args.p, &args.n, &args.f }) |all| for (all) |*x| {
        list[n] = x;
        n += 1;
    };
    const last: u32 = 0;
    list[n] = &last;
    // The first makes the kernel ready.
    try good(metal.calls.cuLaunchKernel(f, blocks, 1, 1, 128, 1, 1, 0, null, &list, null));
    try good(metal.calls.cuCtxSynchronize());
    const from = now();
    for (0..times) |_| try good(metal.calls.cuLaunchKernel(f, blocks, 1, 1, 128, 1, 1, 0, null, &list, null));
    try good(metal.calls.cuCtxSynchronize());
    return @as(f64, @floatFromInt(now() - from)) / 1e9 / @as(f64, @floatFromInt(@max(1, times)));
}
fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.UPTIME_RAW, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}
fn load(io: std.Io, path: []const u8, room: []u8) !?*anyopaque {
    const text = try std.Io.Dir.cwd().readFile(io, path, room[0 .. room.len - 1]);
    room[text.len] = 0;
    var m: ?*anyopaque = null;
    try good(metal.calls.cuModuleLoadDataEx(&m, text.ptr, 0, &.{}, &.{}));
    return m;
}

const most_in = 1024;
const most_out = 400;
const most_rows = 300;
const B = struct {
    var w: [most_out * most_in * 2 + 4096]u8 align(64) = undefined;
    var open: [most_out * most_in]f32 = undefined;
    var x: [most_rows * most_in]f32 = undefined;
    var short: [most_rows * most_in]u16 = undefined;
    var got: [most_rows * most_out + 64]f32 = undefined;
    var bias: [most_out]f32 = undefined;
};
var bad: usize = 0;
fn judge(what: []const u8, worst: f64, at_most: f64) void {
    const fine = worst <= at_most; // (not a number: not fine)
    if (!fine) bad += 1;
    print("{s}: farthest {e:.2}{s}\n", .{ what, worst, if (fine) "" else "  FAIL" });
}

fn packed_(module: ?*anyopaque, comptime kind: decoder.Kind, r: std.Random) !void {
    const name = @tagName(kind);
    const in = 512 + 256;
    const out = 333;
    const rows = 139;
    const line = decoder.lineBytes(kind, in);
    const bytes = B.w[0 .. out * line];
    r.bytes(bytes);
    // Anything may stand in the numbers; the scales must be some.
    const half = struct {
        fn some(q: std.Random, scale: f32) [2]u8 {
            return @bitCast(@as(f16, @floatCast(q.floatNorm(f32) * scale)));
        }
    }.some;
    for (0..out) |o| {
        const l = bytes[o * line ..][0..line];
        switch (kind) {
            .f16 => for (0..in) |i| {
                l[i * 2 ..][0..2].* = half(r, 0.1);
            },
            .bf16 => for (0..in) |i| {
                l[i * 2 ..][0..2].* = @as([4]u8, @bitCast(r.floatNorm(f32) * 0.1))[2..4].*;
            },
            .q4_0 => for (0..in / 32) |i| {
                l[in / 2 + i * 2 ..][0..2].* = half(r, 0.01);
            },
            .q8_0 => for (0..in / 32) |i| {
                l[in + i * 2 ..][0..2].* = half(r, 0.001);
            },
            .q4_k, .q5_k => for (0..in / 256) |i| {
                const b = i * if (kind == .q4_k) 144 else 176;
                l[b..][0..2].* = half(r, 0.0005);
                l[b + 2 ..][0..2].* = half(r, 0.005);
            },
            .q6_k => for (0..in / 256) |i| {
                l[in / 4 * 3 + in / 16 + i * 2 ..][0..2].* = half(r, 0.0001);
            },
        }
        for (0..in / 64) |u| {
            const raw = decoder.fetch(kind, @intFromPtr(l.ptr), in, @intCast(u * 64));
            B.open[o * in + u * 64 ..][0..64].* = decoder.open(kind, &raw, @intCast(u * 64));
        }
    }
    for (B.x[0 .. rows * in], B.short[0 .. rows * in]) |*x, *s| {
        s.* = @truncate(@as(u32, @bitCast(r.floatNorm(f32) * 3)) >> 16);
        x.* = @bitCast(@as(u32, s.*) << 16);
    }
    for (B.bias[0..out]) |*b| b.* = r.floatNorm(f32);
    const w = try Place.of(bytes.len);
    defer w.free();
    const x = try Place.of(rows * in * 4);
    defer x.free();
    const y = try Place.of(rows * out * 4);
    defer y.free();
    const b = try Place.of(out * 4);
    defer b.free();
    try w.put(bytes);
    try b.put(std.mem.sliceAsBytes(B.bias[0..out]));

    // Many rows.
    try x.put(std.mem.sliceAsBytes(B.short[0 .. rows * in]));
    var a: decoder.Args = .{};
    a.p[0..4].* = .{ w.at, x.at, b.at, y.at };
    a.n[0..7].* = .{ in, out, rows, @intCast(line), in, out, 1 };
    _ = try launch(module, "decoder_product_" ++ name, decoder.teams.product_f16.blocks(a), a, 0);
    try y.take(std.mem.sliceAsBytes(B.got[0 .. rows * out]));
    judge("decoder_product_" ++ name, farthest(rows, out, in, true), 2e-5);

    // Few rows, two matrices: the second is the last 100 rows of the first.
    try x.put(std.mem.sliceAsBytes(B.x[0 .. rows * in]));
    inline for (.{ .{ "decoder_vector_", 1 }, .{ "decoder_vectors_", 3 } }) |one| {
        a = .{};
        a.p[0..7].* = .{ x.at, w.at, b.at, y.at, w.at + 233 * line, b.at + 233 * 4, y.at + 3 * 233 * 4 };
        a.n = .{ in, @intCast(line), 233, 100, 0, in, 233, 100, 0, one[1], 0, 0 };
        _ = try launch(module, one[0] ++ name, decoder.teams.vector_f16.blocks(a), a, 0);
        try y.take(std.mem.sliceAsBytes(B.got[0 .. rows * out]));
        var worst: f64 = 0;
        for (0..one[1]) |q| for (0..out) |o| {
            const g = if (o < 233) B.got[q * 233 + o] else B.got[3 * 233 + q * 100 + o - 233];
            worst = @max(worst, far(g, q, o, in, true));
        };
        judge(one[0] ++ name, worst, 2e-5);
    }
    // Experts: two of 100 rows for each of two x.
    a = .{};
    const who = [4]u32{ 2, 0, 1, 2 };
    try b.put(std.mem.asBytes(&who));
    a.p[0..4].* = .{ x.at, w.at, 0, y.at };
    a.p[7] = b.at;
    a.n = .{ in, @intCast(line), 100, 0, 0, in, 100, 0, 0, 1, 4, 2 };
    _ = try launch(module, "decoder_expert_" ++ name, decoder.teams.expert_f16.blocks(a), a, 0);
    try y.take(std.mem.sliceAsBytes(B.got[0 .. rows * out]));
    var worst: f64 = 0;
    for (who, 0..) |e, pair| for (0..100) |o| {
        worst = @max(worst, far(B.got[pair * 100 + o], pair / 2, e * 100 + o, in, false));
    };
    judge("decoder_expert_" ++ name, worst, 2e-5);
}
/// How far a result is from the plain sum, as a part of what was added up.
fn far(got: f32, row: usize, o: usize, in: usize, biased: bool) f64 {
    var sum: f64 = if (biased) B.bias[o] else 0;
    var all: f64 = @abs(sum);
    for (B.open[o * in ..][0..in], B.x[row * in ..][0..in]) |u, v| {
        sum += @as(f64, u) * v;
        all += @abs(@as(f64, u) * v);
    }
    const d = @abs(got - sum) / all;
    return if (d == d) d else std.math.inf(f64);
}
fn farthest(rows: usize, out: usize, in: usize, biased: bool) f64 {
    var worst: f64 = 0;
    for (0..rows) |row| for (0..out) |o| {
        worst = @max(worst, far(B.got[row * out + o], row, o, in, biased));
    };
    return worst;
}

fn short(brain: bool, x: f32) u16 {
    return if (brain) @truncate(@as(u32, @bitCast(x)) >> 16) else @bitCast(@as(f16, @floatCast(x)));
}
fn long(brain: bool, x: u16) f32 {
    return if (brain) @bitCast(@as(u32, x) << 16) else @as(f16, @bitCast(x));
}
fn halves(module: ?*anyopaque, r: std.Random) !void {
    const w = try Place.of(most_out * most_in * 2);
    defer w.free();
    const x = try Place.of(most_rows * most_in * 2);
    defer x.free();
    const y = try Place.of(most_rows * most_out * 4);
    defer y.free();
    const many: *align(64) [most_out * most_in]u16 = @ptrCast(&B.w);
    inline for (.{ true, false }) |brain| {
        const in = 336;
        const out = 200;
        const rows = 300;
        for (many[0 .. out * in], B.open[0 .. out * in]) |*s, *o| {
            s.* = short(brain, r.floatNorm(f32));
            o.* = long(brain, s.*);
        }
        for (B.short[0 .. rows * in], B.x[0 .. rows * in]) |*s, *o| {
            s.* = short(brain, r.floatNorm(f32));
            o.* = long(brain, s.*);
        }
        try w.put(std.mem.sliceAsBytes(many[0 .. out * in]));
        try x.put(std.mem.sliceAsBytes(B.short[0 .. rows * in]));
        for ([_]u32{ 1, 2, 8 }) |tall| {
            var a: pictures.Args = .{};
            a.p[0..3].* = .{ x.at, w.at, y.at };
            a.n[0..7].* = .{ in, out, rows, in, in, out, tall };
            _ = try launch(module, if (brain) "sbai_multiply_brain" else "sbai_multiply_half", 2 * 3, a, 0);
            try y.take(std.mem.sliceAsBytes(B.got[0 .. rows * out]));
            judge(if (brain) "sbai_multiply_brain" else "sbai_multiply_half", farthest(rows, out, in, false), 2e-5);
        }
    }
    // Convolutions: side, pictures, step, zoom, padded evenly.
    for ([_][5]u32{ .{ 3, 1, 1, 1, 0 }, .{ 1, 1, 1, 1, 0 }, .{ 3, 1, 2, 1, 0 }, .{ 3, 1, 2, 1, 1 }, .{ 3, 1, 1, 2, 0 }, .{ 3, 3, 1, 1, 0 } }) |c| {
        const wide = 14;
        const high = 10;
        const channels = 24;
        const out = 72;
        const one = wide * high * channels;
        const inner = c[1] * c[0] * c[0] * channels;
        for (B.short[0 .. 3 * one], B.x[0 .. 3 * one]) |*s, *o| {
            s.* = short(false, r.floatNorm(f32));
            o.* = long(false, s.*);
        }
        for (many[0 .. out * inner], B.open[0 .. out * inner]) |*s, *o| {
            s.* = short(false, r.floatNorm(f32));
            o.* = long(false, s.*);
        }
        try x.put(std.mem.sliceAsBytes(B.short[0 .. 3 * one]));
        try w.put(std.mem.sliceAsBytes(many[0 .. out * inner]));
        const pad: i32 = if (c[2] == 1 or c[4] == 1) @intCast(c[0] / 2) else 0;
        const to_wide = wide * c[3] / c[2];
        const to_high = @min(high * c[3] / c[2], 12);
        const rows: u32 = to_wide * (to_high - 1);
        var a: pictures.Args = .{};
        // The first of three pictures is missing.
        a.p[0..5].* = if (c[1] == 1) .{ x.at, x.at, x.at, w.at, y.at } else .{ 0, x.at + 2 * one, x.at + 4 * one, w.at, y.at };
        a.n[0..9].* = .{ wide, high, channels, 1, c[0] | (c[1] << 8) | (c[2] << 16) | (c[3] << 24) | (c[4] << 23), out, 2, rows, to_wide };
        _ = try launch(module, "sbai_convolve_half", (rows + 127) / 128, a, 0);
        try y.take(std.mem.sliceAsBytes(B.got[0 .. rows * out]));
        var worst: f64 = 0;
        for (0..rows) |row| for (0..out) |o| {
            var sum: f64 = 0;
            var all: f64 = 1e-9;
            for (0..c[1]) |picture| {
                if (c[1] == 3 and picture == 0) continue;
                for (0..c[0]) |v| for (0..c[0]) |h| {
                    const py = @as(i32, @intCast((1 + row / to_wide) * c[2] + v)) - pad;
                    const px = @as(i32, @intCast((row % to_wide) * c[2] + h)) - pad;
                    if (py < 0 or px < 0 or py >= high * c[3] or px >= wide * c[3]) continue;
                    const pixel = ((@as(usize, @intCast(py)) / c[3]) * wide + (@as(usize, @intCast(px)) / c[3])) * channels;
                    for (0..channels) |n| {
                        const p = @as(f64, B.x[picture * one + pixel + n]) * B.open[o * inner + ((picture * c[0] + v) * c[0] + h) * channels + n];
                        sum += p;
                        all += @abs(p);
                    }
                };
            }
            const d = @abs(B.got[row * out + o] - sum) / all;
            worst = @max(worst, if (d == d) d else std.math.inf(f64));
        };
        judge("sbai_convolve_half", worst, 2e-5);
    }
}
/// As a model of 4 billion numbers asks for it.
fn speed(module: ?*anyopaque) !void {
    const in = 2560;
    const out = 10240;
    inline for (.{ .q4_k, .q8_0, .bf16 }) |kind| {
        const line = decoder.lineBytes(kind, in);
        const w = try Place.of(out * line);
        defer w.free();
        const x = try Place.of(512 * in * 4);
        defer x.free();
        const y = try Place.of(512 * out * 4);
        defer y.free();
        try good(metal.calls.cuMemsetD8_v2(w.at, 1, out * line));
        try good(metal.calls.cuMemsetD8_v2(x.at, 0, 512 * in * 4));
        var a: decoder.Args = .{};
        a.p[0..4].* = .{ w.at, x.at, 0, y.at };
        a.n[0..7].* = .{ in, out, 512, @intCast(line), in, out, 1 };
        const many = try launch(module, "decoder_product_" ++ @tagName(kind), decoder.teams.product_f16.blocks(a), a, 2);
        a = .{};
        a.p[0..4].* = .{ x.at, w.at, 0, y.at };
        a.n = .{ in, @intCast(line), out, 0, 0, in, out, 0, 0, 1, 0, 0 };
        const few = try launch(module, "decoder_vector_" ++ @tagName(kind), decoder.teams.vector_f16.blocks(a), a, 10);
        print("{s}: many rows {d:.0} GFLOPS, one row {d:.1} GB/s\n", .{ @tagName(kind), 2.0 * in * out * 512 / many / 1e9, @as(f64, @floatFromInt(out * line)) / few / 1e9 });
    }
}
pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    var args = try init.minimal.args.iterateAllocator(fixed.allocator());
    _ = args.next();
    _ = metal.loadLibrary("nvcuda.dll", null, 0) orelse return error.NoChip;
    const a = try load(init.io, args.next() orelse return error.NoFile, &text_a);
    const b = try load(init.io, args.next() orelse return error.NoFile, &text_b);
    var random: std.Random.DefaultPrng = .init(11);
    inline for (comptime std.enums.values(decoder.Kind)) |kind| try packed_(a, kind, random.random());
    try halves(b, random.random());
    try speed(a);
    if (bad > 0) return error.NotTheSame;
}
