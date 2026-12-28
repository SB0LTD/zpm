//! Sums for networks that run on the processor straight from their file:
//! products with matrices of bf16 as they lie there, norms, bends.
const std = @import("std");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
const Tensor = gen.weights.Tensor;

pub const Lane = @Vector(16, f32);

/// Rows of bf16 as they lie in the file: [outputs][inputs].
pub const Brain = struct {
    w: [*]const u16 = undefined,
    outputs: usize = 0,
    inputs: usize = 0,

    pub fn of(t: Tensor, outputs: usize, inputs: usize) gen.weights.Error!Brain {
        if (t.kind != .bf16) return gen.weights.wrong("a matrix of the network is of kind {t}", .{t.kind});
        std.debug.assert(t.values == outputs * inputs);
        return .{ .w = @ptrCast(@alignCast(t.bytes.ptr)), .outputs = outputs, .inputs = inputs };
    }
    pub fn row(m: *const Brain, i: usize) []const u16 {
        return m.w[i * m.inputs ..][0..m.inputs];
    }
    /// `count` rows of it from `first` on.
    pub fn some(m: *const Brain, first: usize, count: usize) Brain {
        return .{ .w = m.w + first * m.inputs, .outputs = count, .inputs = m.inputs };
    }
};

inline fn wide(p: [*]const u16) Lane {
    const x: @Vector(16, u16) = p[0..16].*;
    const y: @Vector(16, u32) = @intCast(x);
    return @bitCast(y << @as(@Vector(16, u5), @splat(16)));
}
pub inline fn one(x: u16) f32 {
    return @bitCast(@as(u32, x) << 16);
}

/// The sum of w[i] x[i].
pub fn dotBrain(w: []const u16, x: []const f32) f32 {
    var sums: [4]Lane = @splat(@splat(0));
    var i: usize = 0;
    while (i + 64 <= x.len) : (i += 64) {
        inline for (0..4) |k| sums[k] += wide(w.ptr + i + 16 * k) * @as(Lane, x[i + 16 * k ..][0..16].*);
    }
    var sum = @reduce(.Add, sums[0] + sums[1] + sums[2] + sums[3]);
    while (i < x.len) : (i += 1) sum += one(w[i]) * x[i];
    return sum;
}
pub fn dot(a: []const f32, b: []const f32) f32 {
    var sums: [2]Lane = @splat(@splat(0));
    var i: usize = 0;
    while (i + 32 <= a.len) : (i += 32) {
        inline for (0..2) |k| sums[k] += @as(Lane, a[i + 16 * k ..][0..16].*) * @as(Lane, b[i + 16 * k ..][0..16].*);
    }
    var sum = @reduce(.Add, sums[0] + sums[1]);
    while (i < a.len) : (i += 1) sum += a[i] * b[i];
    return sum;
}
/// to += by * from
pub fn addTimes(to: []f32, by: f32, from: []const f32) void {
    const times: Lane = @splat(by);
    var i: usize = 0;
    while (i + 16 <= to.len) : (i += 16) to[i..][0..16].* = @as(Lane, to[i..][0..16].*) + times * @as(Lane, from[i..][0..16].*);
    while (i < to.len) : (i += 1) to[i] += by * from[i];
}
pub fn addBrain(to: []f32, from: []const u16) void {
    for (to, from) |*y, x| y.* += one(x);
}

/// out[o] = the sum of w[o][i] x[i], shared out among the threads.
pub fn product(pool: *Pool, m: *const Brain, x: []const f32, out: []f32) void {
    std.debug.assert(x.len == m.inputs and out.len == m.outputs);
    const Job = struct {
        m: *const Brain,
        x: []const f32,
        out: []f32,
        each: usize,
        pub fn run(j: *const @This(), part: usize) void {
            const from = part * j.each;
            for (from..@min(j.out.len, from + j.each)) |o| j.out[o] = dotBrain(j.m.row(o), j.x);
        }
    };
    // Parts of about 100,000 products: less is not worth waking others for.
    const each = @max(16, (100_000 + m.inputs - 1) / m.inputs);
    const job: Job = .{ .m = m, .x = x, .out = out, .each = each };
    const parts = (m.outputs + each - 1) / each;
    if (parts == 1) return job.run(0);
    pool.each(parts, &job);
}

/// x over the root of its mean square, times a gain if there is one.
pub fn evened(x: []const f32, gain: []const u16, epsilon: f32, out: []f32) void {
    const by = 1 / @sqrt(dot(x, x) / @as(f32, @floatFromInt(x.len)) + epsilon);
    if (gain.len == 0) {
        for (out, x) |*y, v| y.* = v * by;
    } else for (out, x, gain) |*y, v, g| {
        y.* = v * by * one(g);
    }
}
pub fn silu(x: f32) f32 {
    return x / (1 + @exp(-x));
}
pub fn sigmoid(x: f32) f32 {
    return 1 / (1 + @exp(-x));
}
/// In place; the sum becomes 1.
pub fn softmax(x: []f32) void {
    var most = -std.math.inf(f32);
    for (x) |v| most = @max(most, v);
    var sum: f32 = 0;
    for (x) |*v| {
        v.* = @exp(v.* - most);
        sum += v.*;
    }
    for (x) |*v| v.* /= sum;
}
/// x times the share of the normal curve below x. The error function is
/// Abramowitz and Stegun 7.1.26, within 1.5e-7.
pub fn gelu(x: f32) f32 {
    const z = @abs(x) * 0.70710678118654752;
    const t = 1 / (1 + 0.3275911 * z);
    const tail = 0.5 * t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429)))) * @exp(-z * z);
    return if (x < 0) x * tail else x * (1 - tail);
}
/// The same bend as it was first written down, with tanh.
pub fn geluTanh(x: f32) f32 {
    return 0.5 * x * (1 + std.math.tanh(0.7978845608028654 * (x + 0.044715 * x * x * x)));
}
/// Rows of `width` with mean 0 and square 1, times a gain and plus a shift.
pub fn layerNorm(pool: *Pool, x: []f32, width: usize, gain: []const f32, shift: []const f32, epsilon: f32) void {
    const Job = struct {
        x: []f32,
        gain: []const f32,
        shift: []const f32,
        epsilon: f32,
        pub fn run(j: *const @This(), i: usize) void {
            const n = j.gain.len;
            const line = j.x[i * n ..][0..n];
            var sum: f32 = 0;
            for (line) |v| sum += v;
            const mean = sum / @as(f32, @floatFromInt(n));
            var square: f32 = 0;
            for (line) |v| square += (v - mean) * (v - mean);
            const by = 1 / @sqrt(square / @as(f32, @floatFromInt(n)) + j.epsilon);
            for (line, j.gain, j.shift) |*v, g, s| v.* = (v.* - mean) * by * g + s;
        }
    };
    std.debug.assert(gain.len == width and shift.len == width);
    pool.each(x.len / width, &Job{ .x = x, .gain = gain, .shift = shift, .epsilon = epsilon });
}
pub fn bend(pool: *Pool, x: []f32, comptime how: fn (f32) f32) void {
    const each = 16 << 10;
    const Job = struct {
        x: []f32,
        pub fn run(j: *const @This(), part: usize) void {
            for (j.x[part * each ..@min(j.x.len, (part + 1) * each)]) |*v| v.* = how(v.*);
        }
    };
    pool.each((x.len + each - 1) / each, &Job{ .x = x });
}

/// Rows times a matrix of f32 [outputs][inputs], with a shift for each
/// output or none.
pub const Dense = struct {
    w: []const f32 = &.{},
    shift: []const f32 = &.{},
    outputs: usize = 0,
    inputs: usize = 0,

    pub fn apply(m: *const Dense, d: *gen.device.Device, x: []const f32, out: []f32) gen.device.Error!void {
        const rows = x.len / m.inputs;
        std.debug.assert(out.len == rows * m.outputs and m.w.len == m.inputs * m.outputs);
        try d.multiply(.{ .rows = rows, .inner = m.inputs, .columns = m.outputs, .x = @intFromPtr(x.ptr), .w = @intFromPtr(m.w.ptr), .out = @intFromPtr(out.ptr), .kind = .f32 });
        if (m.shift.len == 0) return;
        const Job = struct {
            out: []f32,
            shift: []const f32,
            pub fn run(j: *const @This(), i: usize) void {
                for (j.out[i * j.shift.len ..][0..j.shift.len], j.shift) |*y, s| y.* += s;
            }
        };
        d.pool.each(rows, &Job{ .out = out, .shift = m.shift });
    }
};

/// The numbers of a tensor of f32, where they lie.
pub fn plain(t: Tensor) gen.weights.Error![]const f32 {
    if (t.kind != .f32) return gen.weights.wrong("a part of the network is of kind {t}", .{t.kind});
    const p: [*]const f32 = @ptrCast(@alignCast(t.bytes.ptr));
    return p[0..@intCast(t.values)];
}

test "numbers: products with bf16 are the plain sums" {
    const t = std.testing;
    var pool: Pool = .{};
    try pool.start(3);
    defer pool.stop();
    const S = struct {
        var w: [300 * 130]u16 = undefined;
        var x: [130]f32 = undefined;
        var out: [300]f32 = undefined;
    };
    for (&S.x, 0..) |*x, i| x.* = @as(f32, @floatFromInt((i * 37) % 11)) - 5;
    for (&S.w, 0..) |*w, i| w.* = @truncate(@as(u32, @bitCast((@as(f32, @floatFromInt((i * 53) % 17)) - 8) / 4)) >> 16);
    const m: Brain = .{ .w = &S.w, .outputs = 300, .inputs = 130 };
    product(&pool, &m, &S.x, &S.out);
    for (S.out, 0..) |y, o| {
        var sum: f32 = 0;
        for (S.x, 0..) |x, i| sum += x * one(S.w[o * 130 + i]);
        try t.expectApproxEqAbs(sum, y, 1e-3);
    }
}
test "numbers: bends and norms" {
    const t = std.testing;
    try t.expectApproxEqAbs(@as(f32, 0.8413447), gelu(1), 1e-6);
    try t.expectApproxEqAbs(@as(f32, -0.1586553), gelu(-1), 1e-6);
    try t.expectApproxEqAbs(@as(f32, 0.841192), geluTanh(1), 1e-5);
    try t.expectApproxEqAbs(@as(f32, 0.7310586), silu(1), 1e-6);
    var x = [_]f32{ 1, 2, 3 };
    softmax(&x);
    try t.expectApproxEqAbs(@as(f32, 0.09003057), x[0], 1e-6);
    try t.expectApproxEqAbs(@as(f32, 0.66524096), x[2], 1e-6);
    var y: [2]f32 = undefined;
    evened(&.{ 3, 4 }, &.{}, 0, &y);
    try t.expectApproxEqAbs(@as(f32, 3) / @sqrt(12.5), y[0], 1e-6);
}
