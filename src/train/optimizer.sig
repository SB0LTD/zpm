//! AdamW with its two memories in 32 bits or in 8, Lion (arXiv 2302.06675)
//! with its one memory in 8, Muon for the matrices (Jordan et al. 2024, with
//! the size and the decay of arXiv 2502.16982), the learning rate over time,
//! and the limit on the gradient's length.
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
const codes = @import("codes.sig");
const Isa = @import("tts_kokoro").kernels.Isa;
const M = @import("matrix.sig").Matrix(f32);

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

/// AdamW, AdamW in 8 bits, Lion in 8 bits, Muon, Muon in 8 bits.
pub const Kind = enum {
    full,
    eight,
    lion,
    muon,
    muon8,
    /// Muon is for matrices between layers; the rest learns with AdamW.
    pub fn of(k: Kind, matrix: bool) Kind {
        return if (matrix) k else switch (k) {
            .muon => .full,
            .muon8 => .eight,
            else => k,
        };
    }
    pub fn turns(k: Kind) bool {
        return k == .muon or k == .muon8;
    }
    fn wide(k: Kind) bool {
        return k == .full or k == .muon;
    }
    /// Remembers the size as well.
    fn sizes(k: Kind) bool {
        return k == .full or k == .eight;
    }
};
/// Where the memories of `n` numbers lie in one piece, on the card as here.
pub const Places = struct { m: usize = 0, v: usize, m_scale: usize, v_scale: usize, bytes: usize };
pub fn places(kind: Kind, n: usize) Places {
    const one = std.mem.alignForward(usize, if (kind.wide()) n * 4 else n, 256);
    const scales = if (kind.wide()) 0 else std.mem.alignForward(usize, (n + block - 1) / block * 4, 256);
    const both: usize = if (kind.sizes()) 2 else 1;
    return .{ .v = one, .m_scale = both * one, .v_scale = both * one + scales, .bytes = both * (one + scales) };
}
pub const block = codes.block;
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

    pub const Numbers = struct { b1: f32, b2: f32, n1: f32, n2: f32, size: f32, root: f32, keep: f32, eps: f32, scale: f32 };
    pub fn numbers(h: *const How, kind: Kind) Numbers {
        const t: f64 = @floatFromInt(h.step);
        return .{
            .b1 = @floatCast(if (kind.turns()) muon_memory else h.beta1),
            .b2 = @floatCast(h.beta2),
            .n1 = @floatCast(1 - h.beta1),
            .n2 = @floatCast(1 - h.beta2),
            .size = @floatCast(if (!kind.sizes()) h.rate else h.rate / (1 - std.math.pow(f64, h.beta1, t))),
            .root = @floatCast(1 / @sqrt(1 - std.math.pow(f64, h.beta2, t))),
            .keep = @floatCast(1 - h.rate * h.decay),
            .eps = @floatCast(h.eps),
            .scale = @floatCast(h.scale),
        };
    }
    /// How far Muon goes: as far as AdamW does as a rule, whatever the shape.
    pub fn reach(h: *const How, rows: usize, cols: usize) f32 {
        return @floatCast(h.rate * 0.2 * @sqrt(@as(f64, @floatFromInt(@max(rows, cols)))));
    }
    /// Of the random numbers of one parameter in this step.
    pub fn keyFor(h: *const How, key: u64) u64 {
        return random.keyOf(h.seed, &.{ key, h.step });
    }
};

/// The memories of one parameter; Lion and Muon have no v.
pub const State = struct {
    kind: Kind = .full,
    m: []f32 = &.{},
    v: []f32 = &.{},
    m8: []i8 = &.{},
    v8: []u8 = &.{},
    /// Powers of two of each block, for m and v.
    m_scale: []f32 = &.{},
    v_scale: []f32 = &.{},
    /// All of it in one piece, after `places`.
    room: []u8 = &.{},

    pub fn init(kind: Kind, memory: *Memory, n: usize) !State {
        return over(kind, try memory.take(u8, places(kind, n).bytes), n);
    }
    /// In `room`, which is aligned to 64 bytes and stays as it is.
    pub fn over(kind: Kind, room: []u8, n: usize) State {
        const p = places(kind, n);
        const blocks = (n + block - 1) / block;
        var s: State = .{ .kind = kind, .room = room[0..p.bytes] };
        if (kind.wide()) {
            s.m = numbersAt(room, 0, n);
            if (kind.sizes()) s.v = numbersAt(room, p.v, n);
            return s;
        }
        s.m8 = @ptrCast(room[0..n]);
        s.m_scale = numbersAt(room, p.m_scale, blocks);
        if (!kind.sizes()) return s;
        s.v8 = room[p.v..][0..n];
        s.v_scale = numbersAt(room, p.v_scale, blocks);
        return s;
    }
    fn numbersAt(room: []u8, at: usize, n: usize) []f32 {
        return @as([*]f32, @ptrCast(@alignCast(room[at..].ptr)))[0..n];
    }

    pub fn update(s: *State, pool: *Pool, w: []f32, g: []const f32, how: *const How, key: u64) void {
        const by = By{ .s = s, .w = w, .g = g, .how = how, .key = how.keyFor(key) };
        pool.each((w.len + part - 1) / part, &by);
    }
    /// The same for a kind that `turns`. Afterwards `g` is something else.
    pub fn updateMatrix(s: *State, muon: *Muon, pool: *Pool, w: []f32, g: []f32, rows: usize, cols: usize, how: *const How, key: u64) void {
        const by = By{ .s = s, .w = w, .g = g, .ahead = g, .how = how, .key = how.keyFor(key) };
        pool.each((w.len + part - 1) / part, &by);
        const Move = struct {
            w: []f32,
            x: []const f32,
            keep: f32,
            reach: f32,
            pub fn run(m: *const @This(), i: usize) void {
                const end = @min(m.w.len, (i + 1) * part);
                for (m.w[i * part .. end], m.x[i * part .. end]) |*o, x| o.* = o.* * m.keep - m.reach * x;
            }
        };
        pool.each((w.len + part - 1) / part, &Move{ .w = w, .x = muon.turned(pool, g, rows, cols), .keep = how.numbers(s.kind).keep, .reach = how.reach(rows, cols) });
    }
    const By = struct {
        s: *State,
        w: []f32,
        g: []const f32,
        /// Of Muon: the gradient with what is remembered, for the matrix.
        ahead: []f32 = &.{},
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
            const two = s.kind.sizes();
            var m_room: [block]f32 = undefined;
            var v_room: [block]f32 = undefined;
            const m = if (eight) m_room[0..n] else s.m[from..end];
            const v = if (eight) v_room[0..n] else if (two) s.v[from..end] else v_room[0..n];
            const k = from / block;
            if (!two) @memset(v, 0);
            if (eight) {
                for (m, s.m8[from..end]) |*x, c| x.* = m_grid[@as(u8, @bitCast(c))] * s.m_scale[k];
                if (two) {
                    for (v, s.v8[from..end]) |*x, c| x.* = v_grid[c] * s.v_scale[k];
                }
            }
            const c = h.numbers(s.kind);
            if (s.kind.turns()) {
                for (b.ahead[from..end], m) |*g, *mm| {
                    const x = g.* * c.scale;
                    mm.* = c.b1 * mm.* + x;
                    g.* = x + c.b1 * mm.*;
                }
            } else if (s.kind == .lion) {
                for (b.w[from..end], b.g[from..end], m) |*w, raw, *mm| {
                    const g = raw * c.scale;
                    const way = std.math.sign(c.b1 * mm.* + c.n1 * g);
                    mm.* = c.b2 * mm.* + c.n2 * g;
                    w.* = w.* * c.keep - c.size * way;
                }
            } else for (b.w[from..end], b.g[from..end], m, v) |*w, raw, *mm, *vv| {
                const g = raw * c.scale;
                mm.* = c.b1 * mm.* + c.n1 * g;
                vv.* = c.b2 * vv.* + c.n2 * g * g;
                w.* = w.* * c.keep - c.size * mm.* / (@sqrt(vv.*) * c.root + c.eps);
            }
            if (!eight) return;
            var top_m: f32 = 0;
            var top_v: f32 = 0;
            for (m, v) |x, y| {
                top_m = @max(top_m, @abs(x));
                top_v = @max(top_v, y);
            }
            const sm = codes.above(top_m);
            const sv = codes.above(top_v);
            s.m_scale[k] = sm;
            if (two) s.v_scale[k] = sv;
            for (m, v, s.m8[from..end], from..) |x, y, *cm, at| {
                const chance = random.mix(b.key, at);
                const a = codes.pick(@abs(x) / sm, 127, ofDirection, @truncate(chance));
                cm.* = if (x < 0) -@as(i8, @intCast(a)) else @intCast(a);
                if (two) s.v8[at] = @intCast(codes.pick(y / sv, 255, ofSize, @truncate(chance >> 32)));
            }
        }
    };
};
/// Muon's memory of the direction; its authors' choice.
const muon_memory = 0.95;
/// a X + b X X' X + c X X' X X' X brings all sizes in X towards 1; so often.
pub const muon_steps = 5;
pub const muon_turn = [3]f32{ 3.4445, -4.7750, 2.0315 };
/// Rooms to make a matrix orthogonal on the processor.
pub const Muon = struct {
    x: [2][]f32 = .{ &.{}, &.{} },
    small: [3][]f32 = @splat(&.{}),
    isa: Isa = .portable,

    /// For matrices of up to `most` numbers whose shorter side is up to `side`.
    pub fn init(memory: *Memory, most: usize, side: usize) !Muon {
        var m: Muon = .{ .isa = .detect() };
        for (&m.x) |*x| x.* = try memory.take(f32, most);
        for (&m.small) |*x| x.* = try memory.take(f32, side * side);
        return m;
    }
    /// About the orthogonal matrix that is nearest to `u`, up to its length.
    fn turned(m: *Muon, pool: *Pool, u: []const f32, rows: usize, cols: usize) []const f32 {
        const total = square(pool, u);
        const one: f32 = if (total > 0) @floatCast(1 / @sqrt(total)) else 0;
        var x = m.x[0][0..u.len];
        var y = m.x[1][0..u.len];
        for (x, u) |*o, v| o.* = v * one;
        const k = @min(rows, cols);
        const gram, const twice, const poly = .{ m.small[0][0 .. k * k], m.small[1][0 .. k * k], m.small[2][0 .. k * k] };
        const wide = rows <= cols;
        for (0..muon_steps) |_| {
            @memset(gram, 0);
            @memset(twice, 0);
            @memset(y, 0);
            (M.Product{ .rows = k, .cols = k, .depth = @max(rows, cols), .a = x.ptr, .a_stride = cols, .a_turned = !wide, .b = .of(x.ptr, cols), .b_turned = wide, .c = gram.ptr, .c_stride = k }).run(m.isa, pool);
            (M.Product{ .rows = k, .cols = k, .depth = k, .a = gram.ptr, .a_stride = k, .b = .of(gram.ptr, k), .c = twice.ptr, .c_stride = k }).run(m.isa, pool);
            for (poly, gram, twice, 0..) |*o, g, h, i| o.* = muon_turn[1] * g + muon_turn[2] * h + if (i % (k + 1) == 0) muon_turn[0] else 0;
            if (wide) {
                (M.Product{ .rows = rows, .cols = cols, .depth = k, .a = poly.ptr, .a_stride = k, .b = .of(x.ptr, cols), .c = y.ptr, .c_stride = cols }).run(m.isa, pool);
            } else (M.Product{ .rows = rows, .cols = cols, .depth = k, .a = x.ptr, .a_stride = cols, .b = .of(poly.ptr, k), .c = y.ptr, .c_stride = cols }).run(m.isa, pool);
            std.mem.swap([]f32, &x, &y);
        }
        return x;
    }
};
const m_grid: [256]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var out: [256]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = codes.direction(@bitCast(@as(u8, i)));
    break :blk out;
};
const v_grid: [256]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var out: [256]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = codes.size(i);
    break :blk out;
};
inline fn ofDirection(c: u32) f32 {
    return m_grid[c];
}
inline fn ofSize(c: u32) f32 {
    return v_grid[c];
}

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
test "Muon: a step is nearly orthogonal, high or wide" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
    };
    try S.pool.start(2);
    defer S.pool.stop();
    defer S.memory.close();
    for ([_][2]usize{ .{ 24, 60 }, .{ 60, 24 } }) |size| for ([_]Kind{ .muon, .muon8 }) |kind| {
        const n = size[0] * size[1];
        var muon = try Muon.init(&S.memory, n, 24);
        const w = try S.memory.take(f32, n);
        const g = try S.memory.take(f32, n);
        for (g, 0..) |*x, i| x.* = @floatCast(random.unit(9, i) - 0.5);
        const first = try S.memory.take(f32, n);
        @memcpy(first, g);
        var s = try State.init(kind, &S.memory, n);
        try t.expect(s.v.len == 0 and s.v8.len == 0);
        const how: How = .{ .step = 1, .rate = 0.1, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 };
        s.updateMatrix(&muon, &S.pool, w, g, size[0], size[1], &how, 3);
        const far = how.reach(size[0], size[1]);
        // Each row (or column) of the shorter side is about 1 long, and the
        // step goes against the gradient.
        var along: f64 = 0;
        for (w, first) |x, y| along += @as(f64, x) * y;
        try t.expect(along < 0);
        for (0..24) |a| for (0..24) |b| {
            var sum: f64 = 0;
            for (0..60) |k| sum += if (size[0] == 24) @as(f64, w[a * 60 + k]) * w[b * 60 + k] else @as(f64, w[k * 24 + a]) * w[k * 24 + b];
            sum /= @as(f64, far) * far;
            try t.expect(if (a == b) sum > 0.4 and sum < 1.6 else @abs(sum) < 0.4);
        };
    };
    try t.expect(Kind.of(.muon8, false) == .eight and Kind.of(.muon, true) == .muon and Kind.of(.lion, false) == .lion);
}
test "Lion: steps by hand" {
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
    };
    try S.pool.start(2);
    defer S.pool.stop();
    defer S.memory.close();
    var w = [_]f32{ 1, -2, 3 };
    var s = try State.init(.lion, &S.memory, 3);
    // Its memory (0.005 and -0.001 after the first step) outweighs the second
    // gradient of the first number, not that of the second one.
    for ([_][3]f32{ .{ 0.5, -0.1, 0 }, .{ -0.03, 0.2, 0 } }, 1..) |g, step| s.update(&S.pool, &w, &g, &.{ .step = step, .rate = 0.1, .decay = 0.01, .beta1 = 0.9, .beta2 = 0.99 }, 0);
    try std.testing.expectApproxEqAbs((1 * 0.999 - 0.1) * 0.999 - 0.1, w[0], 1e-6);
    try std.testing.expectApproxEqAbs((-2 * 0.999 + 0.1) * 0.999 - 0.1, w[1], 1e-6);
    try std.testing.expectApproxEqAbs(3 * 0.999 * 0.999, w[2], 1e-6);
    try std.testing.expect(s.v8.len == 0 and s.v_scale.len == 0 and s.m8[2] == 0);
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
