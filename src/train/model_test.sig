//! The backward pass against central differences, in f64: every operator of
//! every shape the engine takes, by nudging each kind of weight.
const std = @import("std");
const model = @import("model.sig");
const matrix = @import("matrix.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;
const quantize = @import("model_export").quantize;

pub const Case = struct {
    shape: model.Shape,
    bias: bool = false,
    full: bool = true,
    adapter: bool = false,
    /// With the lengths of DoRA.
    dora: bool = false,
    learn: model.Learn = .{ .scale = 1.0 / 7.0 },
    recompute: model.Recompute = .on,
    /// For the card: layers whose work it keeps.
    kept: usize = 1,
    /// And whose frozen matrices wait in RAM.
    away: usize = 0,
    /// The inputs of the layers wait there too.
    inputs_away: bool = false,
    /// Learns the sum of the squares of the words' losses.
    judged: bool = false,
    /// For the card: gives vectors, and learns from pulls on them.
    vectors: bool = false,
    /// Frozen weights in 4 bits.
    small: bool = false,
    /// Longest line.
    most: usize = 24,
};
pub const base: model.Shape = .{ .vocab = 40, .width = 32, .layers = 3, .heads = 4, .groups = 2, .head = 8, .inner = 64, .eps = 1e-6 };

pub fn Build(comptime F: type) type {
    return struct {
        memory: Memory = .{},
        pool: Pool = .{},
        m: model.Model(F) = undefined,
        params: []model.Param(F) = undefined,
        n: usize = 0,

        fn fill(b: *@This(), key: u64, n: usize, size: f64) ![]F {
            const out = try b.memory.take(F, n);
            for (out, 0..) |*x, i| x.* = @floatCast((random.unit(key, i) - 0.5) * size);
            return out;
        }
        fn param(b: *@This(), name: []const u8, rows: usize, cols: usize, size: f64, around: f64) !u32 {
            const p = &b.params[b.n];
            p.* = .{ .name = name, .rows = rows, .cols = cols, .w = try b.fill(100 + b.n, rows * cols, size), .g = try b.memory.take(F, rows * cols) };
            for (p.w) |*x| x.* += @floatCast(around);
            b.n += 1;
            return @intCast(b.n - 1);
        }
        pub fn make(b: *@This(), c: Case) !void {
            b.params = try b.memory.take(model.Param(F), 200);
            const s = c.shape;
            b.m = .{ .shape = s, .pool = &b.pool, .scale = 0.7, .rank = if (c.adapter) 3 else 0 };
            const turns = try b.memory.take(f64, s.head / 2);
            for (turns, 0..) |*t, i| t.* = std.math.pow(f64, 100, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(s.head)));
            b.m.turns = turns;
            if (c.full) {
                b.m.table = .{ .param = try b.param("table", s.vocab, s.width, 1, 0) };
                b.m.out = if (s.tied) undefined else .{ .param = try b.param("out", s.vocab, s.width, 1, 0) };
                b.m.last = .{ .param = try b.param("last", 1, s.width, 0.5, 1) };
            } else {
                b.m.table = .{ .plain = .of((try b.fill(1, s.vocab * s.width, 1)).ptr, s.width) };
                b.m.out = .{ .plain = .of((try b.fill(2, s.vocab * s.width, 1)).ptr, s.width) };
                b.m.last = .{ .gain = try b.fill(3, s.width, 1) };
            }
            b.m.layers = try b.memory.take(model.Layer(F), s.layers);
            for (b.m.layers, 0..) |*l, i| {
                l.* = .{};
                const wide = s.heads * s.head;
                const narrow = s.groups * s.head;
                const sizes = [_][2]usize{ .{ wide, s.width }, .{ narrow, s.width }, .{ narrow, s.width }, .{ s.width, wide }, .{ s.inner, s.width }, .{ s.inner, s.width }, .{ s.width, s.inner } };
                for (&l.linear, sizes, 0..) |*x, size, k| {
                    x.* = .{ .out = size[0], .in = size[1] };
                    const name = @tagName(@as(model.Module, @fromBackingInt(@intCast(k))));
                    if (c.full) {
                        x.weight = .{ .param = try b.param(name, size[0], size[1], 0.6, 0) };
                    } else if (c.small) {
                        const bytes = try b.memory.take(u8, size[0] * size[1] / 32 * 18);
                        for (0..size[0]) |r| {
                            var row: [256]f32 = undefined;
                            for (row[0..size[1]], 0..) |*v, j| v.* = @floatCast((random.unit(50 + i * 8 + k, r * size[1] + j) - 0.5) * 0.6);
                            try quantize.encodeRow(.q4_0, row[0..size[1]], bytes[r * size[1] / 32 * 18 ..][0 .. size[1] / 32 * 18], null, null);
                        }
                        x.weight = .{ .packed_rows = .{ .type = .q4_0, .bytes = bytes } };
                    } else x.weight = .{ .plain = .of((try b.fill(50 + i * 8 + k, size[0] * size[1], 0.6)).ptr, size[1]) };
                    if (c.bias and k < 3) x.bias_param = try b.param("bias", 1, size[0], 0.2, 0);
                    if (c.adapter and !(i == 1 and k == 4)) {
                        x.a = try b.param("a", 3, size[1], 0.5, 0);
                        x.b = try b.param("b", size[0], 3, 0.5, 0);
                        if (c.dora) {
                            x.length = try b.param("length", 1, size[0], 0.4, 0.9);
                            x.now = try b.memory.take(F, size[0]);
                        }
                    }
                }
                inline for (.{ "first", "second", "q", "k" }, .{ s.width, s.width, s.head, s.head }) |name, n| {
                    if (n == s.width or s.qk_norm) @field(l, name) = if (c.full) .{ .param = try b.param(name, 1, n, 0.5, 1) } else .{ .gain = try b.fill(7, n, 1) };
                }
            }
            b.m.params = b.params[0..b.n];
            try b.m.prepare(&b.memory, c.most, c.recompute, true, c.learn.dropout > 0);
            b.m.renew();
        }
    };
}
pub const tokens = [_]u32{ 3, 7, 7, 1, 30, 22, 9, 4, 11, 2, 39, 0, 5, 6, 8, 3, 17, 21 };
const targets = [_]i32{ -1, 7, 1, -1, 22, 9, -1, 11, 2, -1, 0, 5, -1, 8, 3, 17, 21, -1 };
pub const line: model.Line = .{ .tokens = &tokens, .targets = &targets, .segments = &.{ .{ .start = 0, .end = 11 }, .{ .start = 11, .end = 18 } } };

var squares: f64 = 0;
fn weigh(_: *anyopaque, _: *const model.Line, losses: []const f64, pulls: []f64) void {
    squares = 0;
    for (losses, pulls) |x, *p| {
        squares += x * x;
        p.* = 2 * x;
    }
}
pub const judge: model.Judge = .{ .context = @ptrCast(&squares), .weigh = weigh };

fn check(what: Case) !void {
    var c = what;
    if (c.judged) c.learn.judge = judge;
    const S = struct {
        var b: Build(f64) = undefined;
    };
    S.b = .{};
    try S.b.pool.start(3);
    defer S.b.pool.stop();
    defer S.b.memory.close();
    try S.b.make(c);
    const m = &S.b.m;
    _ = try m.train(&line, &c.learn);
    const keep = try S.b.memory.take([]f64, m.params.len);
    for (keep, m.params) |*k, *p| {
        k.* = try S.b.memory.take(f64, p.g.len);
        @memcpy(k.*, p.g);
    }
    for (m.params, keep, 0..) |*p, g, i| {
        var total: f64 = 0;
        for (g) |x| total += @abs(x);
        try std.testing.expect(total > 1e-9);
        for (0..8) |k| {
            const at: usize = @intCast(random.mix(i, k) % p.w.len);
            const old = p.w[at];
            const h = 1e-5;
            p.w[at] = old + h;
            var up = try m.train(&line, &c.learn);
            if (c.judged) up = squares;
            p.w[at] = old - h;
            var down = try m.train(&line, &c.learn);
            if (c.judged) down = squares;
            p.w[at] = old;
            const want = (up - down) / (2 * h) * c.learn.scale;
            if (@abs(want - g[at]) > 1e-8 + 1e-6 * @abs(want)) {
                std.debug.print("{s} {d} [{d}]: {d} by differences, {d} by hand\n", .{ p.name, i, at, want, g[at] });
                return error.WrongGradient;
            }
        }
    }
}

test "gradients: Llama, all weights" {
    try check(.{ .shape = base });
}
test "gradients: Qwen2, biases, one table, nothing recomputed" {
    var s = base;
    s.tied = true;
    try check(.{ .shape = s, .bias = true, .recompute = .off });
}
test "gradients: Qwen3, norms of q and k, smoothing" {
    var s = base;
    s.qk_norm = true;
    s.groups = 1;
    try check(.{ .shape = s, .learn = .{ .scale = 0.2, .smoothing = 0.1 } });
}
test "gradients: adapters with dropout and noise, frozen weights in 4 bits" {
    var s = base;
    s.qk_norm = true;
    for ([_]model.Recompute{ .on, .off }) |r| try check(.{ .shape = s, .full = false, .adapter = true, .small = true, .recompute = r, .learn = .{ .scale = 0.2, .dropout = 0.3, .noise = 5, .key = 9 } });
}
test "gradients: DoRA with dropout, in 4 bits" {
    try check(.{ .shape = base, .full = false, .adapter = true, .dora = true, .small = true, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 4 } });
}
test "gradients: words weighed by their losses" {
    try check(.{ .shape = base, .judged = true, .learn = .{ .scale = 1 } });
}
test "gradients: adapters beside trained weights" {
    try check(.{ .shape = base, .adapter = true });
}
test "the same bits on any number of threads, in f32" {
    const S = struct {
        var b: Build(f32) = undefined;
    };
    var first: [4]u64 = undefined;
    for ([_]usize{ 1, 2, 5, 8 }, 0..) |threads, i| {
        S.b = .{};
        try S.b.pool.start(threads);
        defer S.b.pool.stop();
        defer S.b.memory.close();
        const c: Case = .{ .shape = base, .adapter = true, .learn = .{ .scale = 0.1, .dropout = 0.1, .key = 4 } };
        try S.b.make(c);
        const loss = try S.b.m.train(&line, &c.learn);
        var h = std.hash.Wyhash.init(@bitCast(loss));
        for (S.b.m.params) |*p| h.update(std.mem.sliceAsBytes(p.g));
        first[i] = h.final();
        try std.testing.expectEqual(first[0], first[i]);
    }
}
