//! Adapters that do not begin with nothing. PiSSA (Meng and others, 2024)
//! begins with the strongest directions of the weight itself, which the frozen
//! part then lacks. LoftQ (Li and others, 2023) begins with the best small
//! repair of what 4 bits lost.
//!
//! The directions come from a singular value decomposition by random
//! projections with power steps (Halko, Martinsson and Tropp, 2011).
const std = @import("std");
const matrix = @import("matrix.sig");
const random = @import("random.sig");
const kernels = @import("tts_kokoro").kernels;
const Pool = @import("task_pool").Pool;
const Memory = @import("memory.sig").Memory;

const M = matrix.Matrix(f32);
/// Directions followed beside those that are kept.
const beside = 8;
const steps = 4;

pub const Finder = struct {
    pool: *Pool,
    isa: kernels.Isa,
    most: usize,
    /// Rows of the output's and of the input's length.
    q: []f32,
    z: []f32,
    g: []f64,
    u: []f64,

    /// For matrices of up to `out` x `in` and ranks up to `rank`.
    pub fn init(memory: *Memory, pool: *Pool, out: usize, in: usize, rank: usize) !Finder {
        const l = rank + beside;
        return .{ .pool = pool, .isa = .detect(), .most = l, .q = try memory.take(f32, l * out), .z = try memory.take(f32, l * in), .g = try memory.take(f64, l * l), .u = try memory.take(f64, l * l) };
    }
    /// b a is the best that rank `rank` can do for x: a is rank x in, b is
    /// out x rank, both with the root of the strength. Directions that x does
    /// not have are 0.
    pub fn find(f: *Finder, x: []const f32, out: usize, in: usize, rank: usize, key: u64, a: []f32, b: []f32) void {
        const l: usize = @min(rank + beside, @min(out, in));
        const q = f.q[0 .. l * out];
        const z = f.z[0 .. l * in];
        for (z, 0..) |*v, i| v.* = @floatCast(random.unit(key, i) * 2 - 1);
        f.across(x, z, q, l, out, in);
        for (0..steps) |_| {
            square(q, l, out);
            f.down(x, q, z, l, out, in);
            square(z, l, in);
            f.across(x, z, q, l, out, in);
        }
        square(q, l, out);
        f.down(x, q, z, l, out, in);
        // z z' = u s^2 u'; q'u and u'z are then the directions.
        const g = f.g[0 .. l * l];
        const u = f.u[0 .. l * l];
        for (0..l) |i| for (0..l) |k| {
            g[i * l + k] = M.sumProduct(z[i * in ..][0..in], z[k * in ..][0..in]);
        };
        turn(g, u, l);
        var order: [side]usize = undefined;
        for (order[0..l], 0..) |*o, i| o.* = i;
        const By = struct {
            fn more(s: struct { []const f64, usize }, i: usize, k: usize) bool {
                return s[0][i * s[1] + i] > s[0][k * s[1] + k];
            }
        };
        std.mem.sort(usize, order[0..l], .{ @as([]const f64, g), l }, By.more);
        @memset(a, 0);
        @memset(b, 0);
        const least = 1e-12 * g[order[0] * l + order[0]];
        for (order[0..@min(l, rank)], 0..) |o, k| {
            const s2 = g[o * l + o];
            if (!(s2 > least)) break;
            const root = std.math.pow(f64, s2, 0.25);
            for (0..l) |i| {
                const share = u[i * l + o];
                M.add(a[k * in ..][0..in], z[i * in ..][0..in], @floatCast(share / root));
                for (0..out) |row| b[row * rank + k] += @floatCast(q[i * out + row] * share * root);
            }
        }
    }
    /// q = z x'
    fn across(f: *const Finder, x: []const f32, z: []const f32, q: []f32, l: usize, out: usize, in: usize) void {
        @memset(q, 0);
        (M.Product{ .rows = l, .cols = out, .depth = in, .a = z.ptr, .a_stride = in, .b = .of(x.ptr, in), .b_turned = true, .c = q.ptr, .c_stride = out }).run(f.isa, f.pool);
    }
    /// z = q x
    fn down(f: *const Finder, x: []const f32, q: []const f32, z: []f32, l: usize, out: usize, in: usize) void {
        @memset(z, 0);
        (M.Product{ .rows = l, .cols = in, .depth = out, .a = q.ptr, .a_stride = out, .b = .of(x.ptr, in), .c = z.ptr, .c_stride = in }).run(f.isa, f.pool);
    }
};
pub const most_rank = 512;
const side = most_rank + beside;

/// Makes the rows stand at right angles, of length 1. Twice, as once leaves
/// too much when they are nearly alike.
fn square(x: []f32, rows: usize, n: usize) void {
    for (0..rows) |i| {
        const row = x[i * n ..][0..n];
        const before = @sqrt(M.sumProduct(row, row));
        for (0..2) |_| for (0..i) |k| {
            const other = x[k * n ..][0..n];
            M.add(row, other, @floatCast(-M.sumProduct(row, other)));
        };
        const left = @sqrt(M.sumProduct(row, row));
        const by: f32 = if (left > 1e-6 * before) @floatCast(1 / left) else 0;
        for (row) |*v| v.* *= by;
    }
}
/// Jacobi's turns: g becomes diagonal, u holds the directions as columns.
fn turn(g: []f64, u: []f64, n: usize) void {
    @memset(u, 0);
    for (0..n) |i| u[i * n + i] = 1;
    for (0..30) |_| {
        var off: f64 = 0;
        var all: f64 = 0;
        for (0..n) |i| for (0..n) |k| {
            const v = g[i * n + k] * g[i * n + k];
            all += v;
            if (i != k) off += v;
        };
        if (!(off > 1e-24 * all)) return;
        for (0..n) |p| for (p + 1..n) |r| {
            const x = g[p * n + r];
            if (x == 0) continue;
            const t0 = (g[r * n + r] - g[p * n + p]) / (2 * x);
            const t = (if (t0 < 0) @as(f64, -1) else 1) / (@abs(t0) + @sqrt(t0 * t0 + 1));
            const c = 1 / @sqrt(t * t + 1);
            const s = t * c;
            for (0..n) |k| {
                const a = g[k * n + p];
                const b = g[k * n + r];
                g[k * n + p] = c * a - s * b;
                g[k * n + r] = s * a + c * b;
            }
            for (0..n) |k| {
                const a = g[p * n + k];
                const b = g[r * n + k];
                g[p * n + k] = c * a - s * b;
                g[r * n + k] = s * a + c * b;
                const v = u[k * n + p];
                const w = u[k * n + r];
                u[k * n + p] = c * v - s * w;
                u[k * n + r] = s * v + c * w;
            }
        };
    }
}

test "starts: the strongest directions of a matrix" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
    };
    try S.pool.start(3);
    defer S.pool.stop();
    defer S.memory.close();
    const out = 90;
    const in = 130;
    const x = try S.memory.take(f32, out * in);
    // Three strong directions at right angles, and noise.
    const strength = [_]f64{ 9, 5, 2 };
    for (0..out) |i| for (0..in) |k| {
        var v: f64 = (random.unit(1, i * in + k) - 0.5) * 0.002;
        for (strength, 1..) |s, d| v += s * 2 / @sqrt(@as(f64, out * in)) * @sin(2 * std.math.pi * @as(f64, @floatFromInt(d * i)) / out) * @cos(2 * std.math.pi * @as(f64, @floatFromInt(d * k)) / in);
        x[i * in + k] = @floatCast(v);
    };
    var f = try Finder.init(&S.memory, &S.pool, out, in, 4);
    const a = try S.memory.take(f32, 4 * in);
    const b = try S.memory.take(f32, out * 4);
    f.find(x, out, in, 4, 7, a, b);
    for (strength, 0..) |s, k| {
        var sum: f64 = 0;
        for (0..out) |i| sum += @as(f64, b[i * 4 + k]) * b[i * 4 + k];
        try t.expectApproxEqAbs(s, M.sumProduct(a[k * in ..][0..in], a[k * in ..][0..in]), 0.01);
        try t.expectApproxEqAbs(s, sum, 0.01);
    }
    var left: f64 = 0;
    for (0..out) |i| for (0..in) |k| {
        var v: f64 = x[i * in + k];
        for (0..4) |d| v -= @as(f64, b[i * 4 + d]) * a[d * in + k];
        left += v * v;
    };
    // What is left is the noise.
    try t.expect(@sqrt(left) < 0.002 * 0.3 * @sqrt(@as(f64, out * in)));
    // A matrix with fewer directions than asked for: nothing made up.
    for (x, 0..) |*v, i| v.* = if (i % in == 3) 1 else 0;
    f.find(x, out, in, 4, 7, a, b);
    try t.expectApproxEqAbs(1, a[3] * b[0], 1e-4);
    for (a[in..]) |v| try t.expectApproxEqAbs(0, v, 1e-3);
}
