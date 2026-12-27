//! The way back through the picture model against central differences, in f64,
//! on a model so small that every kind of number can be nudged.
const std = @import("std");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const picture_model = @import("picture_model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;

pub const tiny: picture_model.Shape = .{ .width = 32, .heads = 2, .inner = 48, .axes = .{ 4, 6, 6 }, .refiners = 2, .main = 2, .patch = 8, .word_width = 10, .time_width = 8, .time_middle = 12, .group = 4, .theta = 50 };
const rank = 3;
const tokens = 6;
const count = 3;

pub const Which = enum { all, main, last_main, caption };

pub fn Build(comptime F: type) type {
    const Model = picture_model.Model(F);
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
        pub fn make(b: *Self, shape: picture_model.Shape, which: Which, dropout: bool) !void {
            const s = &shape;
            b.m = .{ .shape = shape, .pool = &b.pool, .rank = rank, .scale = 0.7 };
            const m = &b.m;
            m.picture_in = try b.plain(s.width, s.patch, 1);
            m.picture_pad = try b.fill(s.width, 1, 0);
            m.word_gain = try b.fill(s.word_width, 0.5, 1);
            m.words_in = try b.plain(s.width, s.word_width, 1);
            m.word_pad = try b.fill(s.width, 1, 0);
            m.time_in = .{ try b.plain(s.time_middle, s.time_width, 1), try b.plain(s.time_width, s.time_middle, 1) };
            m.last_turn = try b.plain(s.width, s.time_width, 0.5);
            m.last = try b.plain(s.patch, s.width, 1);
            m.blocks = try b.memory.take(Model.Block, s.blocks());
            const params = try b.memory.take(model.Param(F), 2 * 7 * s.blocks());
            var n: usize = 0;
            const sizes = [_][2]usize{ .{ s.width, s.width }, .{ s.width, s.width }, .{ s.width, s.width }, .{ s.width, s.width }, .{ s.inner, s.width }, .{ s.width, s.inner }, .{ s.inner, s.width } };
            for (m.blocks, 0..) |*block, l| {
                block.* = .{ .q = try b.fill(s.head(), 0.5, 1), .k = try b.fill(s.head(), 0.5, 1) };
                for (&block.norms) |*g| g.* = try b.fill(s.width, 0.5, 1);
                if (l < s.refiners or l >= 2 * s.refiners) block.turn = try b.plain(4 * s.width, s.time_width, 0.5);
                // Queries, keys and values lie in one matrix, as in the files.
                const joint = try b.fill(3 * s.width * s.width, 0.6, 0);
                for (&block.linear, sizes, 0..) |*x, size, k| {
                    x.* = .{ .out = size[0], .in = size[1], .weight = undefined };
                    if (k < 3) {
                        x.weight = .of(joint.ptr, s.width);
                        x.weight.above = k * s.width;
                    } else x.weight = .of((try b.fill(size[0] * size[1], 0.6, 0)).ptr, size[1]);
                    const learns = switch (which) {
                        .all => true,
                        .main => l >= 2 * s.refiners and k != 5,
                        .last_main => l + 1 == s.blocks() and k == 2,
                        .caption => l >= s.refiners and l < 2 * s.refiners and k < 4,
                    };
                    if (!learns) continue;
                    x.a = @intCast(n);
                    x.b = @intCast(n + 1);
                    for (params[n..][0..2], [_][2]usize{ .{ rank, size[1] }, .{ size[0], rank } }) |*p, is| p.* = .{
                        .name = @tagName(@as(picture_model.Module, @fromBackingInt(@intCast(k)))),
                        .rows = is[0],
                        .cols = is[1],
                        .w = try b.fill(is[0] * is[1], 0.5, 0),
                        .g = try b.memory.take(F, is[0] * is[1]),
                    };
                    n += 2;
                }
            }
            m.params = params[0..n];
            try m.prepare(&b.memory, tokens, count + 1, true, dropout);
            b.x = try b.fill(tokens * s.patch, 2, 0);
            b.words = try b.fill(count * s.word_width, 3, 0);
        }
        pub fn item(b: *const Self) Model.Item {
            return .{ .high = 2, .wide = 3, .x = b.x, .words = b.words, .time = 0.3 };
        }
        /// How far what the model says lies along `pull`.
        fn along(b: *Self, pull: []const F, how: *const picture_model.How) !f64 {
            return matrix.Matrix(F).sumProduct(try b.m.see(&b.item(), how), pull);
        }
    };
}

fn check(shape: picture_model.Shape, which: Which, how: picture_model.How) !void {
    const S = struct {
        var b: Build(f64) = undefined;
    };
    S.b = .{};
    const b = &S.b;
    try b.pool.start(3);
    defer b.pool.stop();
    defer b.memory.close();
    try b.make(shape, which, how.dropout > 0);
    const m = &b.m;
    const pull = try b.fill(tokens * shape.patch, 1, 0);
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

test "picture model: gradients of all blocks' adapters" {
    try check(tiny, .all, .{});
}
test "picture model: gradients with dropout" {
    try check(tiny, .all, .{ .dropout = 0.3, .key = 8 });
}
test "picture model: gradients of some blocks only, and without refiners" {
    try check(tiny, .main, .{});
    try check(tiny, .last_main, .{});
    try check(tiny, .caption, .{});
    var s = tiny;
    s.refiners = 0;
    try check(s, .all, .{});
}
test "picture model: the time, the caption and places count; an adapter can be left out" {
    const t = std.testing;
    const S = struct {
        var b: Build(f64) = undefined;
        var first: [tokens * 8]f64 = undefined;
        fn apart(item: anytype) !f64 {
            var most: f64 = 0;
            for (try b.m.see(item, &.{}), first) |x, y| most = @max(most, @abs(x - y));
            return most;
        }
    };
    S.b = .{};
    const b = &S.b;
    try b.pool.start(2);
    defer b.pool.stop();
    defer b.memory.close();
    try b.make(tiny, .all, false);
    const item = b.item();
    @memcpy(&S.first, try b.m.see(&item, &.{}));
    try t.expectEqual(0, try S.apart(&item));
    var other = item;
    other.time = 0.31;
    try t.expect(try S.apart(&other) > 1e-6);
    other = item;
    other.words = item.words[0 .. 2 * tiny.word_width];
    try t.expect(try S.apart(&other) > 1e-6);
    // The same tokens in another shape.
    other = item;
    other.high = 3;
    other.wide = 2;
    try t.expect(try S.apart(&other) > 1e-6);
    b.m.adapted = false;
    try t.expect(try S.apart(&item) > 1e-6);
    @memcpy(&S.first, try b.m.see(&item, &.{}));
    b.m.adapted = true;
    for (b.m.params, 0..) |*p, i| if (i % 2 == 1) @memset(p.w, 0);
    try t.expect(try S.apart(&item) < 1e-12);
}
test "picture model: the same bits on any number of threads, in f32" {
    const S = struct {
        var b: Build(f32) = undefined;
    };
    var first: u64 = 0;
    for ([_]usize{ 1, 2, 5, 8 }) |threads| {
        S.b = .{};
        const b = &S.b;
        try b.pool.start(threads);
        defer b.pool.stop();
        defer b.memory.close();
        try b.make(tiny, .all, true);
        const how: picture_model.How = .{ .dropout = 0.1, .key = 4 };
        const got = try b.m.see(&b.item(), &how);
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.sliceAsBytes(got));
        const pull = try b.fill(got.len, 1, 0);
        try b.m.learn(pull, &how);
        for (b.m.params) |*p| h.update(std.mem.sliceAsBytes(p.g));
        const sum = h.final();
        if (first == 0) first = sum;
        try std.testing.expectEqual(first, sum);
    }
}
