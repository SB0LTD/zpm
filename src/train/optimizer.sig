//! AdamW with its two memories in 32 bits or in 8, the learning rate over
//! time, and the limit on the gradient's length.
//!
//! The 8-bit kind holds each number of a block of 256 as a code whose steps
//! are fine near zero: (code / 127)^4 of the block's scale for the direction,
//! (code / 255)^8 for the size. The scale is a power of two, so that numbers
//! already on the grid stay there from step to step, and a number between two
//! codes takes one of them by a chance that keeps the mean right: small
//! changes add up instead of being lost.
const std = @import("std");
const Pool = @import("task_pool").Pool;
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

pub const Schedule = enum { linear, cosine, constant_with_warmup, constant };

/// The factor on the learning rate for `step`, counted from 1, of `total`.
/// The first step after the warm-up has the whole rate; the last one is
/// still above 0.
pub fn rate(schedule: Schedule, step: u64, total: u64, warmup: u64) f64 {
    if (schedule == .constant) return 1;
    if (step <= warmup) return @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(warmup));
    if (schedule == .constant_with_warmup) return 1;
    const past = @as(f64, @floatFromInt(step - warmup - 1)) / @as(f64, @floatFromInt(@max(1, total -| warmup)));
    return switch (schedule) {
        .linear => @max(0, 1 - past),
        .cosine => 0.5 * (1 + @cos(std.math.pi * @min(1, past))),
        else => unreachable,
    };
}

pub const Kind = enum { full, eight };
const block = 256;
const part = 64 * block;

pub const How = struct {
    /// Counted from 1.
    step: u64,
    rate: f64,
    decay: f64,
    beta1: f64,
    beta2: f64,
    eps: f64 = 1e-8,
    /// The gradients are multiplied by this first.
    scale: f64 = 1,
    seed: u64 = 0,
};

/// The two memories of one parameter.
pub const State = struct {
    m: []f32 = &.{},
    v: []f32 = &.{},
    m8: []i8 = &.{},
    v8: []u8 = &.{},
    /// Powers of two of each block, for m and v.
    m_scale: []f32 = &.{},
    v_scale: []f32 = &.{},

    pub fn init(kind: Kind, memory: *Memory, n: usize) !State {
        const blocks = (n + block - 1) / block;
        return switch (kind) {
            .full => .{ .m = try memory.take(f32, n), .v = try memory.take(f32, n) },
            .eight => .{ .m8 = try memory.take(i8, n), .v8 = try memory.take(u8, n), .m_scale = try memory.take(f32, blocks), .v_scale = try memory.take(f32, blocks) },
        };
    }

    pub fn update(s: *State, pool: *Pool, w: []f32, g: []const f32, how: *const How, key: u64) void {
        const by = By{ .s = s, .w = w, .g = g, .how = how, .key = random.keyOf(how.seed, &.{ key, how.step }) };
        pool.each((w.len + part - 1) / part, &by);
    }
    const By = struct {
        s: *State,
        w: []f32,
        g: []const f32,
        how: *const How,
        key: u64,
        pub fn run(b: *const By, i: usize) void {
            var at = i * part;
            const end = @min(b.w.len, at + part);
            while (at < end) : (at += block) b.one(at, @min(end, at + block));
        }
        fn one(b: *const By, from: usize, end: usize) void {
            const h = b.how;
            const n = end - from;
            const s = b.s;
            const eight = s.m8.len > 0;
            var m_room: [block]f32 = undefined;
            var v_room: [block]f32 = undefined;
            const m = if (eight) m_room[0..n] else s.m[from..end];
            const v = if (eight) v_room[0..n] else s.v[from..end];
            const k = from / block;
            if (eight) {
                for (m, s.m8[from..end]) |*x, c| x.* = m_grid[@as(u8, @bitCast(c))] * s.m_scale[k];
                for (v, s.v8[from..end]) |*x, c| x.* = v_grid[c] * s.v_scale[k];
            }
            const b1: f32 = @floatCast(h.beta1);
            const b2: f32 = @floatCast(h.beta2);
            const n1: f32 = @floatCast(1 - h.beta1);
            const n2: f32 = @floatCast(1 - h.beta2);
            const t: f64 = @floatFromInt(h.step);
            const size: f32 = @floatCast(h.rate / (1 - std.math.pow(f64, h.beta1, t)));
            const root: f32 = @floatCast(1 / @sqrt(1 - std.math.pow(f64, h.beta2, t)));
            const keep: f32 = @floatCast(1 - h.rate * h.decay);
            const eps: f32 = @floatCast(h.eps);
            const scale: f32 = @floatCast(h.scale);
            for (b.w[from..end], b.g[from..end], m, v) |*w, raw, *mm, *vv| {
                const g = raw * scale;
                mm.* = b1 * mm.* + n1 * g;
                vv.* = b2 * vv.* + n2 * g * g;
                w.* = w.* * keep - size * mm.* / (@sqrt(vv.*) * root + eps);
            }
            if (!eight) return;
            var top_m: f32 = 0;
            var top_v: f32 = 0;
            for (m, v) |x, y| {
                top_m = @max(top_m, @abs(x));
                top_v = @max(top_v, y);
            }
            const sm = above(top_m);
            const sv = above(top_v);
            s.m_scale[k] = sm;
            s.v_scale[k] = sv;
            for (m, v, s.m8[from..end], s.v8[from..end], from..) |x, y, *cm, *cv, at| {
                const chance = random.mix(b.key, at);
                const a = toCode(@abs(x) / sm, 127, m_grid[0..128], @truncate(chance));
                cm.* = if (x < 0) -@as(i8, @intCast(a)) else @intCast(a);
                cv.* = toCode(y / sv, 255, &v_grid, @truncate(chance >> 32));
            }
        }
    };
};
fn above(x: f32) f32 {
    if (!(x > 0)) return 1;
    return @floatCast(std.math.scalbn(@as(f64, 1), @intFromFloat(@ceil(@log2(@as(f64, x))))));
}
/// One of the two codes around `x`, of 0 to 1.
inline fn toCode(x: f32, comptime top: comptime_int, grid: []const f32, chance: u32) u8 {
    var root = @sqrt(@sqrt(x));
    if (top == 255) root = @sqrt(root);
    var c: u32 = @intFromFloat(@min(top, root * top));
    // The root is rounded: find the true neighbour.
    if (c < top and grid[c + 1] <= x) c += 1;
    if (c > 0 and grid[c] > x) c -= 1;
    if (c == top) return top;
    const share = (x - grid[c]) / (grid[c + 1] - grid[c]);
    return @intCast(c + @intFromBool(@as(f64, @floatFromInt(chance)) * 0x1p-32 < share));
}
const m_grid: [256]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var out: [256]f32 = undefined;
    for (&out, 0..) |*o, i| {
        const c: i8 = @bitCast(@as(u8, i));
        const x = @as(f64, @floatFromInt(c)) / 127;
        o.* = @floatCast(x * x * x * if (c < 0) -x else x);
    }
    break :blk out;
};
const v_grid: [256]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var out: [256]f32 = undefined;
    for (&out, 0..) |*o, i| {
        const x = @as(f64, @floatFromInt(i)) / 255;
        const y = x * x;
        o.* = @floatCast(y * y * y * y);
    }
    break :blk out;
};

/// The gradient's length over parts that are added up in order, so that it
/// does not hang on the threads.
pub fn square(pool: *Pool, g: []const f32) f64 {
    const most = 4096;
    const S = struct {
        g: []const f32,
        size: usize,
        out: *[most]f64,
        pub fn run(s: *const @This(), i: usize) void {
            const x = s.g[i * s.size .. @min(s.g.len, (i + 1) * s.size)];
            s.out[i] = @import("matrix.sig").Matrix(f32).sumProduct(x, x);
        }
    };
    var sums: [most]f64 = undefined;
    const size = @max(1 << 14, (g.len + most - 1) / most);
    const parts = (g.len + size - 1) / size;
    pool.each(parts, &S{ .g = g, .size = size, .out = &sums });
    var total: f64 = 0;
    for (sums[0..parts]) |x| total += x;
    return total;
}

test "rates over time" {
    const t = std.testing;
    try t.expectApproxEqAbs(0.2, rate(.linear, 1, 60, 5), 1e-12);
    try t.expectEqual(1, rate(.linear, 5, 60, 5));
    try t.expectEqual(1, rate(.linear, 6, 60, 5));
    try t.expectApproxEqAbs(1.0 / 55.0, rate(.linear, 60, 60, 5), 1e-12);
    try t.expectApproxEqAbs(0.5, rate(.cosine, 11, 20, 0), 1e-12);
    try t.expectEqual(1, rate(.constant, 1, 10, 5));
    try t.expectEqual(1, rate(.constant_with_warmup, 9, 10, 5));
    try t.expectEqual(1, rate(.linear, 1, 1, 0));
}
test "AdamW: a step by hand, and 8 bits beside 32" {
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
    };
    try S.pool.start(2);
    defer S.pool.stop();
    defer S.memory.close();
    var w = [_]f32{ 1, -2 };
    var one = try State.init(.full, &S.memory, 2);
    one.update(&S.pool, &w, &.{ 0.5, -0.1 }, &.{ .step = 1, .rate = 0.1, .decay = 0.01, .beta1 = 0.9, .beta2 = 0.999 }, 0);
    // The first step is the rate times the sign, after the decay.
    try std.testing.expectApproxEqAbs(1 * 0.999 - 0.1, w[0], 1e-6);
    try std.testing.expectApproxEqAbs(-2 * 0.999 + 0.1, w[1], 1e-6);

    // A bowl with noise: both kinds end in the same place, at the same pace.
    const n = 4096;
    const x = try S.memory.take([n]f32, 2);
    const g = try S.memory.take(f32, n);
    var states = [_]State{ try State.init(.full, &S.memory, n), try State.init(.eight, &S.memory, n) };
    for (1..801) |step| for (x, &states) |*at, *s| {
        for (g, at, 0..) |*o, v, i| {
            const slope = std.math.pow(f64, 10, -4 * random.unit(1, i));
            o.* = @floatCast(slope * (v - 1 + (random.unit(step, i) - 0.5)));
        }
        s.update(&S.pool, at, g, &.{ .step = step, .rate = 0.01, .decay = 0, .beta1 = 0.9, .beta2 = 0.999, .seed = 5 }, 1);
        if (step == 100 or step == 800) {
            var mean: f64 = 0;
            for (at) |v| mean += v;
            mean /= n;
            if (s == &states[0]) g[0] = 0;
            const want: f64 = if (step == 100) 0.79 else 1;
            try std.testing.expectApproxEqAbs(want, mean, 0.06);
        }
    };
    var apart: f64 = 0;
    for (x[0], x[1]) |a, b| apart += @abs(a - b);
    try std.testing.expect(apart / n < 0.02);
}
