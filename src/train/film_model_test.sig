//! The way back through the film model against central differences, in f64,
//! on a model so small that every kind of number can be nudged.
const std = @import("std");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const film_model = @import("film_model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;

pub const tiny: film_model.Shape = .{ .width = 32, .heads = 2, .inner = 48, .layers = 2, .axes = .{ 8, 4, 4 }, .deep = 2, .words = 4, .word_width = 10, .time_width = 8, .theta = 50 };
const rank = 3;
/// Two frames of 3 by 1 tokens, and a caption that leaves a place free.
pub const tokens = 6;
const count = 3;

pub const Which = enum { all, look, caption_of_last };

pub fn Build(comptime F: type) type {
    const Model = film_model.Model(F);
    return struct {
        const Self = @This();
        memory: Memory = .{},
        pool: Pool = .{},
        m: Model = undefined,
        key: u64 = 0,
        x: []F = &.{},
        words: []F = &.{},

        fn fill(b: *Self, n: usize, size: f64, around: f64) ![]F {
            const out = try b.memory.take(F, n);
            b.key += 1;
            for (out, 0..) |*x, i| x.* = @floatCast((random.unit(b.key, i) - 0.5) * size + around);
            return out;
        }
        fn plain(b: *Self, out: usize, in: usize, size: f64) !Model.Plain {
            return .{ .weight = .of((try b.fill(out * in, size, 0)).ptr, in), .bias = try b.fill(out, 0.3, 0) };
        }
        pub fn make(b: *Self, shape: film_model.Shape, which: Which, dropout: bool) !void {
            const s = &shape;
            b.m = .{ .shape = shape, .pool = &b.pool, .rank = rank, .scale = 0.7 };
            const m = &b.m;
            m.clip_in = try b.plain(s.width, s.patch(), 1);
            m.text_in = .{ try b.plain(s.width, s.word_width, 1), try b.plain(s.width, s.width, 0.6) };
            m.time_in = .{ try b.plain(s.width, s.time_width, 1), try b.plain(s.width, s.width, 0.4) };
            m.time_six = try b.plain(6 * s.width, s.width, 0.3);
            m.last_table = try b.fill(2 * s.width, 0.5, 0);
            m.last = try b.plain(s.patch(), s.width, 1);
            m.blocks = try b.memory.take(Model.Block, s.layers);
            const params = try b.memory.take(model.Param(F), 2 * film_model.module_count * s.layers);
            var n: usize = 0;
            for (m.blocks, 0..) |*block, l| {
                block.* = .{};
                for (&block.gains) |*g| g.* = try b.fill(s.width, 0.5, 1);
                block.scale = try b.fill(s.width, 0.5, 1);
                block.shift = try b.fill(s.width, 0.5, 0);
                block.table = try b.fill(6 * s.width, 0.6, 0.2);
                for (&block.linear, &block.bias, std.enums.values(film_model.Module)) |*x, *bias, module| {
                    const size = s.size(module);
                    x.* = .{ .out = size.out, .in = size.in, .weight = .of((try b.fill(size.out * size.in, 0.6, 0)).ptr, size.in) };
                    bias.* = try b.fill(size.out, 0.3, 0);
                    const learns = switch (which) {
                        .all => true,
                        .look => @backingInt(module) < 8,
                        .caption_of_last => l + 1 == s.layers and (module == .cross_k or module == .cross_v),
                    };
                    if (!learns) continue;
                    x.a = @intCast(n);
                    x.b = @intCast(n + 1);
                    for (params[n..][0..2], [_][2]usize{ .{ rank, size.in }, .{ size.out, rank } }) |*p, is| p.* = .{
                        .name = @tagName(module),
                        .rows = is[0],
                        .cols = is[1],
                        .w = try b.fill(is[0] * is[1], 0.5, 0),
                        .g = try b.memory.take(F, is[0] * is[1]),
                    };
                    n += 2;
                }
            }
            m.params = params[0..n];
            try m.prepare(&b.memory, tokens, true, dropout);
            b.x = try b.fill(tokens * s.patch(), 2, 0);
            b.words = try b.fill(count * s.word_width, 3, 0);
        }
        pub fn item(b: *const Self) Model.Item {
            return .{ .frames = 2, .high = 3, .wide = 1, .x = b.x, .words = b.words, .time = 0.3 };
        }
        /// How far what the model says lies along `pull`.
        fn along(b: *Self, pull: []const F, how: *const film_model.How) !f64 {
            return matrix.Matrix(F).sumProduct(try b.m.see(&b.item(), how), pull);
        }
    };
}

fn check(which: Which, how: film_model.How) !void {
    const S = struct {
        var b: Build(f64) = undefined;
    };
    S.b = .{};
    const b = &S.b;
    try b.pool.start(3);
    defer b.pool.stop();
    defer b.memory.close();
    try b.make(tiny, which, how.dropout > 0);
    const m = &b.m;
    const pull = try b.fill(tokens * tiny.patch(), 1, 0);
    _ = try m.see(&b.item(), &how);
    try m.learn(pull, &how);
    try std.testing.expect(m.params.len > 0);
    for (m.params, 0..) |*p, i| {
        var total: f64 = 0;
        for (p.g) |x| total += @abs(x);
        try std.testing.expect(total > 1e-9);
        for (0..6) |k| {
            const at: usize = @intCast(random.mix(i, k) % p.w.len);
            const old = p.w[at];
            const h = 1e-5;
            p.w[at] = old + h;
            const up = try b.along(pull, &how);
            p.w[at] = old - h;
            const down = try b.along(pull, &how);
            p.w[at] = old;
            const want = (up - down) / (2 * h);
            if (@abs(want - p.g[at]) > 1e-8 + 1e-6 * @abs(want)) {
                std.debug.print("{s} {d} [{d}]: {d} by differences, {d} by hand\n", .{ p.name, i, at, want, p.g[at] });
                return error.WrongGradient;
            }
        }
    }
}
test "film model: the gradients of all adapters" {
    try check(.all, .{});
}
test "film model: only the looks, with dropout" {
    try check(.look, .{ .dropout = 0.3, .key = 5 });
}
test "film model: only what the last block asks of the caption" {
    try check(.caption_of_last, .{});
}
test "film model: a caption that is filled up says the same as one with nothing after it" {
    const S = struct {
        var b: Build(f64) = undefined;
    };
    S.b = .{};
    const b = &S.b;
    try b.pool.start(3);
    defer b.pool.stop();
    defer b.memory.close();
    try b.make(tiny, .all, false);
    const short = b.item();
    var got: [tokens * 8]f64 = undefined;
    @memcpy(&got, try b.m.see(&short, &.{}));
    var long = short;
    const filled = try b.memory.take(f64, tiny.words * tiny.word_width);
    @memcpy(filled[0..short.words.len], short.words);
    long.words = filled;
    for (got, try b.m.see(&long, &.{})) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-9);
}
