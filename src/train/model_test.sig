//! The backward pass against central differences, in f64: every operator of
//! every shape the engine takes, by nudging each kind of weight.
const std = @import("std");
const model = @import("model.sig");
const matrix = @import("matrix.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;
const eyes = @import("eyes.sig");
const experts = @import("experts.sig");
const quantize = @import("model_export").quantize;
const practise = @import("practise.sig");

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
    /// And gets both in one pass, from somebody who reads the vectors.
    read: bool = false,
    /// Frozen weights in 4 bits.
    small: bool = false,
    /// Or in 8.
    eight: bool = false,
    /// Longest line.
    most: usize = 24,
    fn frozenAs(c: *const Case) ?quantize.Type {
        return if (c.eight) .q8_0 else if (c.small) .q4_0 else null;
    }
    /// The layers' matrices are rounded like this in the passes.
    practise: ?practise.Format = null,
    /// So much of the loss is the distance from another model.
    follow: f64 = 0,
    /// Pictures in the line, with adapters on the eyes or without.
    eyes: ?Sight = null,
    /// 75 tokens instead of the short line.
    long: bool = false,
    /// Its rows are given, and not looked up in the table.
    given: bool = false,
    /// Three texts lie side by side, and each sees all of itself.
    beside: bool = false,
    /// The adapter of the layers; and several beside each other, of which it
    /// is the first.
    mate: Mate = .{},
    /// The adapters on experts have another rank.
    expert_rank: usize = 2,
    /// q, k and v are one matrix, and so are gate and up.
    joined: bool = false,
    /// A norm behind each half of a layer.
    after: bool = false,
    turn_gain: f64 = 1,
    crew: []const Mate = &.{},
};
/// `key`: its numbers are others than those of the next.
pub const Mate = struct { rank: usize = 3, scale: f64 = 0.7, key: u64 = 100 };
pub const Sight = enum { frozen, adapter, dora };
const eyes_shape: eyes.Shape = .{ .patch = 2, .width = 16, .layers = 2, .heads = 2, .inner = 24, .side = 5, .out = base.width };
pub const base: model.Shape = .{ .vocab = 40, .width = 32, .layers = 3, .heads = 4, .groups = 2, .head = 8, .inner = 64, .eps = 1e-6 };

pub fn Build(comptime F: type) type {
    return struct {
        memory: Memory = .{},
        pool: Pool = .{},
        m: model.Model(F) = undefined,
        params: []model.Param(F) = undefined,
        crew: model.Crew = undefined,
        n: usize = 0,
        /// Of the adapter that is made now: its first parameter, its key.
        first: usize = 0,
        key: u64 = 100,

        fn fill(b: *@This(), key: u64, n: usize, size: f64) ![]F {
            const out = try b.memory.take(F, n);
            for (out, 0..) |*x, i| x.* = @floatCast((random.unit(key, i) - 0.5) * size);
            return out;
        }
        fn param(b: *@This(), name: []const u8, rows: usize, cols: usize, size: f64, around: f64) !u32 {
            const p = &b.params[b.n];
            p.* = .{ .name = name, .rows = rows, .cols = cols, .w = try b.fill(b.key + b.n - b.first, rows * cols, size), .g = try b.memory.take(F, rows * cols) };
            for (p.w) |*x| x.* += @floatCast(around);
            b.n += 1;
            return @intCast(b.n - 1);
        }
        fn dense(b: *@This(), at: *model.Linear(F), key: u64, out: usize, in: usize, way: Sight) !void {
            at.* = .{ .out = out, .in = in, .weight = .{ .plain = .of((try b.fill(key, out * in, 0.6)).ptr, in) }, .bias = try b.fill(key + 1, out, 0.3) };
            if (way == .frozen) return;
            at.a = try b.param("eyes a", b.m.rank, in, 0.5, 0);
            at.b = try b.param("eyes b", out, b.m.rank, 0.5, 0);
            if (way == .dora) {
                at.length = try b.param("eyes length", 1, out, 0.4, 0.9);
                at.now = try b.memory.take(F, out);
            }
        }
        fn see(b: *@This(), way: Sight) !void {
            const s = &eyes_shape;
            const e = &(try b.memory.take(eyes.Eyes(F), 1))[0];
            b.m.rank = 3;
            e.* = .{ .shape = s.*, .most = 32 };
            const w = s.width;
            e.patch = .{ .out = w, .in = s.dots(), .weight = .{ .plain = .of((try b.fill(400, w * s.dots(), 0.6)).ptr, s.dots()) }, .bias = try b.fill(401, w, 0.3) };
            e.places = .of((try b.fill(402, s.side * s.side * w, 1)).ptr, w);
            e.blocks = try b.memory.take(eyes.Block(F), s.layers);
            for (e.blocks, 0..) |*x, i| {
                x.* = .{};
                for (&x.linear, std.enums.values(eyes.Part), 0..) |*o, part, k| {
                    const size = s.sizeOf(part);
                    try b.dense(o, 410 + i * 20 + k * 2, size[0], size[1], way);
                }
                x.first = .{ .gain = try b.fill(420 + i * 20, w, 2), .bias = try b.fill(421 + i * 20, w, 1) };
                x.second = .{ .gain = try b.fill(422 + i * 20, w, 2), .bias = try b.fill(423 + i * 20, w, 1) };
            }
            e.last = .{ .gain = try b.fill(460, w, 2), .bias = try b.fill(461, w, 1) };
            try b.dense(&e.join, 470, 4 * w, 4 * w, .frozen);
            try b.dense(&e.give, 472, s.out, 4 * w, .frozen);
            b.m.eyes = e;
        }
        fn frozen(b: *@This(), key: u64, out: usize, in: usize, small: ?quantize.Type) !model.Weight(F) {
            const kind = small orelse return .{ .plain = .of((try b.fill(key, out * in, 0.6)).ptr, in) };
            const block = kind.blockBytes();
            const bytes = try b.memory.take(u8, out * in / 32 * block);
            for (0..out) |r| {
                var row: [256]f32 = undefined;
                for (row[0..in], 0..) |*v, j| v.* = @floatCast((random.unit(key, r * in + j) - 0.5) * 0.6);
                try quantize.encodeRow(kind, row[0..in], bytes[r * in / 32 * block ..][0 .. in / 32 * block], null, null);
            }
            return .{ .packed_rows = .{ .type = kind, .bytes = bytes } };
        }
        /// Several modules of a layer as one matrix.
        fn together(b: *@This(), l: *model.Layer(F), modules: []const u8, c: Case, key: u64) !void {
            const s = &b.m.shape;
            var all: model.Linear(F) = .{ .in = s.width };
            for (modules) |k| all.out += s.sizeOf(@fromBackingInt(k), false)[0];
            if (c.full) all.weight = .{ .param = try b.param("joined", all.out, all.in, 0.6, 0) };
            if (c.adapter) {
                all.a = try b.param("joined a", c.mate.rank, all.in, 0.5, 0);
                all.b = try b.param("joined b", all.out, c.mate.rank, 0.5, 0);
                if (c.dora) {
                    all.length = try b.param("joined length", 1, all.out, 0.4, 0.9);
                    all.now = try b.memory.take(F, all.out);
                }
            }
            for (modules) |k| {
                const x = &l.linear[k];
                const first = all.first;
                x.* = all;
                x.out = s.sizeOf(@fromBackingInt(k), false)[0];
                x.like = @fromBackingInt(modules[0]);
                if (!c.full) x.weight = try b.frozen(key + k, x.out, x.in, c.frozenAs());
                if (all.now.len > 0) x.now = all.now[first..][0..x.out];
                all.first += x.out;
            }
        }
        /// Vectors of a model that is followed, for `n` words.
        pub fn others(b: *@This(), n: usize) ![]const f32 {
            const out = try b.memory.take(f32, n * b.m.shape.width);
            for (out, 0..) |*x, i| x.* = @floatCast(random.unit(33, i) * 2 - 1);
            return out;
        }
        pub fn make(b: *@This(), c: Case) !void {
            b.params = try b.memory.take(model.Param(F), 600);
            const s = c.shape;
            b.m = .{ .shape = s, .pool = &b.pool, .scale = @floatCast(c.mate.scale), .rank = if (c.adapter) c.mate.rank else 0, .turn_gain = c.turn_gain };
            if (c.adapter and s.experts > 0) {
                b.m.expert_rank = c.expert_rank;
                b.m.expert_scale = @floatCast(c.mate.scale);
            }
            b.key = c.mate.key;
            const turns = try b.memory.take(f64, s.head / 2);
            for (turns, 0..) |*t, i| t.* = std.math.pow(f64, 100, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(s.head)));
            // Then only half of each head is turned.
            b.m.turns = if (s.gated) turns[0 .. s.head / 4] else turns;
            if (s.window > 0) {
                const near = try b.memory.take(f64, b.m.turns.len);
                for (near, 0..) |*t, i| t.* = std.math.pow(f64, 37, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(s.head)));
                b.m.near_turns = near;
            }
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
                const state = s.delta.keys > 0 and i % 2 == 0;
                for (&l.linear, 0..) |*x, k| {
                    const size = s.sizeOf(@fromBackingInt(@intCast(k)), state);
                    if (size[0] == 0) continue;
                    // Those that are one matrix come after this.
                    if (c.joined and (k < 3 or k == 4 or k == 5)) continue;
                    x.* = .{ .out = size[0], .in = size[1] };
                    const name = @tagName(@as(model.Module, @fromBackingInt(@intCast(k))));
                    if (c.full) {
                        x.weight = .{ .param = try b.param(name, size[0], size[1], 0.6, 0) };
                    } else x.weight = try b.frozen(50 + i * 16 + k, size[0], size[1], c.frozenAs());
                    if (c.bias and k < 3) x.bias_param = try b.param("bias", 1, size[0], 0.2, 0);
                    if (c.adapter and !(i == 1 and k == 4)) {
                        x.a = try b.param("a", c.mate.rank, size[1], 0.5, 0);
                        x.b = try b.param("b", size[0], c.mate.rank, 0.5, 0);
                        if (c.dora) {
                            x.length = try b.param("length", 1, size[0], 0.4, 0.9);
                            x.now = try b.memory.take(F, size[0]);
                        }
                    }
                }
                l.near = s.window > 0 and i % 2 == 0;
                if (c.joined) {
                    try b.together(l, &.{ 0, 1, 2 }, c, 50 + i * 16);
                    if (s.experts == 0) try b.together(l, &.{ 4, 5 }, c, 54 + i * 16);
                }
                if (s.experts > 0) {
                    l.router = .{ .out = s.experts, .in = s.width, .exact = true };
                    l.router.weight = if (c.full) .{ .param = try b.param("router", s.experts, s.width, 0.6, 0) } else .{ .plain = .of((try b.fill(500 + i, s.experts * s.width, 0.6)).ptr, s.width) };
                    l.experts = try b.memory.take(experts.Expert(F), s.experts);
                    for (l.experts, 0..) |*e, n| for (&e.linear, 0..) |*x, k| {
                        const out = if (k == 2) s.width else s.inner;
                        const in = if (k == 2) s.inner else s.width;
                        x.* = .{ .out = out, .in = in, .expert = true };
                        x.weight = if (c.full) .{ .param = try b.param("expert", out, in, 0.6, 0) } else try b.frozen(1000 + (i * s.experts + n) * 4 + k, out, in, c.frozenAs());
                        if (!c.adapter) continue;
                        x.a = try b.param("expert a", c.expert_rank, in, 0.5, 0);
                        x.b = try b.param("expert b", out, c.expert_rank, 0.5, 0);
                        if (!c.dora) continue;
                        x.length = try b.param("expert length", 1, out, 0.4, 0.9);
                        x.now = try b.memory.take(F, out);
                    };
                }
                if (c.after) for (&l.after, 0..) |*x, k| {
                    x.* = if (c.full) .{ .param = try b.param("after", 1, s.width, 0.5, 1) } else .{ .gain = try b.fill(8 + k, s.width, 1) };
                };
                if (state) {
                    const e = &s.delta;
                    l.still = .{
                        .sums = try b.fill(300 + i, e.mixed() * e.kernel, 1.5),
                        .rate = try b.fill(320 + i, e.values, 2),
                        .step = try b.fill(340 + i, e.values, 2),
                        .gain = try b.fill(360 + i, e.value, 2),
                    };
                }
                inline for (.{ "first", "second", "q", "k" }, .{ s.width, s.width, s.head, s.head }) |name, n| {
                    if (n == s.width or (s.qk_norm and !state)) @field(l, name) = if (c.full) .{ .param = try b.param(name, 1, n, 0.5, 1) } else .{ .gain = try b.fill(7, n, 1) };
                }
            }
            if (c.eyes) |way| try b.see(way);
            if (c.crew.len > 0) {
                const each = b.n;
                const ones = try b.memory.take(model.Crew.One, c.crew.len);
                for (c.crew, ones, 0..) |*mate, *o, i| {
                    o.* = .{ .rank = mate.rank, .scale = mate.scale };
                    if (i == 0) continue;
                    b.first = b.n;
                    b.key = mate.key;
                    for (b.m.layers) |*l| for (&l.linear) |*x| if (x.a != model.no_param) {
                        _ = try b.param("a", mate.rank, x.in, 0.5, 0);
                        _ = try b.param("b", x.out, mate.rank, 0.5, 0);
                    };
                }
                b.m.rank = model.Crew.settle(ones);
                b.crew = .{ .ones = ones, .each = @intCast(each), .losses = try b.memory.take(f64, ones.len) };
                b.m.crew = &b.crew;
            }
            b.m.params = b.params[0..b.n];
            b.m.practise = c.practise;
            b.m.follows = c.follow > 0;
            try b.m.prepare(&b.memory, c.most, c.recompute, true, c.learn.dropout > 0);
            b.m.renew();
        }
    };
}
pub const tokens = [_]u32{ 3, 7, 7, 1, 30, 22, 9, 4, 11, 2, 39, 0, 5, 6, 8, 3, 17, 21 };
const targets = [_]i32{ -1, 7, 1, -1, 22, 9, -1, 11, 2, -1, 0, 5, -1, 8, 3, 17, 21, -1 };
pub const line: model.Line = .{ .tokens = &tokens, .targets = &targets, .segments = &.{ .{ .start = 0, .end = 11 }, .{ .start = 11, .end = 18 } } };

/// A picture of 4 by 6 patches, one of 2 by 4 and words, in two texts.
const first_dots = dots(4 * 6 * 4 * 3, 71);
const second_dots = dots(2 * 4 * 4 * 3, 72);
fn dots(comptime n: usize, key: u64) [n]u8 {
    @setEvalBranchQuota(100_000);
    var out: [n]u8 = undefined;
    for (&out, 0..) |*o, i| o.* = @truncate(random.mix(key, i));
    return out;
}
const pictures = [_]model.Picture{ .{ .at = 2, .high = 4, .wide = 6, .dots = &first_dots }, .{ .at = 13, .high = 2, .wide = 4, .dots = &second_dots } };
/// 0 to 1, then 2 by 3 from 2 on, then from 5 on; 0 and 1, 1 by 2, from 4 on.
const seen_axes = [_][3]u32{
    .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 2, 2, 3 }, .{ 2, 2, 4 }, .{ 2, 3, 2 }, .{ 2, 3, 3 }, .{ 2, 3, 4 }, .{ 5, 5, 5 }, .{ 6, 6, 6 }, .{ 7, 7, 7 },
    .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 2, 2, 3 }, .{ 4, 4, 4 }, .{ 5, 5, 5 }, .{ 6, 6, 6 },
};
const seen_targets = [_]i32{ -1, -1, -1, -1, -1, -1, -1, 11, 2, 9, -1, -1, -1, -1, 17, 21, 3, -1 };
pub const seen_line: model.Line = .{ .tokens = &tokens, .targets = &seen_targets, .segments = line.segments, .axes = &seen_axes, .pictures = &pictures };

const given_rows = blk: {
    @setEvalBranchQuota(100_000);
    var out: [tokens.len * base.width]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = @as(f32, @floatFromInt(random.mix(74, i) % 1000)) / 1000 - 0.5;
    break :blk out;
};
/// Its tokens say nothing, as those of a line of sound.
pub const given_line: model.Line = .{ .tokens = &@as([tokens.len]u32, @splat(0)), .targets = &targets, .segments = line.segments, .vectors = &given_rows };
/// Three texts of six tokens, side by side.
pub const beside_line: model.Line = .{ .tokens = given_line.tokens, .targets = &targets, .segments = &.{.{ .start = 0, .end = tokens.len }}, .vectors = &given_rows, .beside = 3 };

const long_tokens = blk: {
    @setEvalBranchQuota(100_000);
    var out: [75]u32 = undefined;
    for (&out, 0..) |*o, i| o.* = @intCast(random.mix(73, i) % 40);
    break :blk out;
};
const long_targets = blk: {
    var out: [75]i32 = @splat(-1);
    for (&out, 0..) |*o, i| if (i % 3 == 1) {
        o.* = @intCast(long_tokens[74 - i]);
    };
    break :blk out;
};
const long_line: model.Line = .{ .tokens = &long_tokens, .targets = &long_targets, .segments = &.{ .{ .start = 0, .end = 70 }, .{ .start = 70, .end = 75 } } };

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
    if (c.follow > 0) c.learn.follow = .{ .share = c.follow, .vectors = try S.b.others(tokens.len) };
    const m = &S.b.m;
    const text = if (c.long) &long_line else if (c.beside) &beside_line else if (c.given) &given_line else if (c.eyes == null) &line else &seen_line;
    _ = try m.train(text, &c.learn);
    const keep = try S.b.memory.take([]f64, m.params.len);
    for (keep, m.params) |*k, *p| {
        k.* = try S.b.memory.take(f64, p.g.len);
        @memcpy(k.*, p.g);
    }
    for (m.params, keep, 0..) |*p, g, i| {
        // The last matrix makes the scores of the other model as well, which
        // count as fixed: differences would move them.
        if (c.follow > 0 and m.out == .param and i == m.out.param) continue;
        var total: f64 = 0;
        for (g) |x| total += @abs(x);
        // An expert that nobody asked has nothing to learn.
        try std.testing.expect(total > 1e-9 or std.mem.startsWith(u8, p.name, "expert"));
        for (0..8) |k| {
            const at: usize = @intCast(random.mix(i, k) % p.w.len);
            const old = p.w[at];
            const h = 1e-5;
            p.w[at] = old + h;
            var up = try m.train(text, &c.learn);
            if (c.judged) up = squares;
            p.w[at] = old - h;
            var down = try m.train(text, &c.learn);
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
/// Made of experts: with the factors of Granite, one of the wide ones, and
/// the least of Mixtral.
pub const crowd = blk: {
    var s = base;
    s.inner = 32;
    s.experts = 4;
    s.used = 2;
    break :blk s;
};
pub const granite = blk: {
    var s = crowd;
    s.experts = 5;
    s.used = 3;
    s.word_gain = 3;
    s.half_gain = 0.4;
    s.look_gain = 0.2;
    s.score_gain = 0.5;
    break :blk s;
};
/// Bent as Gemma 2, which has all that Gemma 3 has but the norms of q and k.
pub const bent = blk: {
    var s = base;
    s.tied = true;
    s.bend = .gelu;
    s.word_gain = 5.7;
    s.look_gain = 0.3;
    s.look_cap = 1.5;
    s.score_cap = 4;
    s.window = 5;
    break :blk s;
};
test "gradients: experts and their router" {
    try check(.{ .shape = crowd });
    try check(.{ .shape = crowd, .recompute = .off, .learn = .{ .scale = 0.2, .smoothing = 0.1 } });
    try check(.{ .shape = granite });
}
test "gradients: adapters on experts, with a rank of their own" {
    try check(.{ .shape = crowd, .full = false, .adapter = true, .small = true, .learn = .{ .scale = 0.2, .dropout = 0.3, .key = 9 } });
    try check(.{ .shape = granite, .full = false, .adapter = true, .dora = true, .expert_rank = 1 });
    // Beside weights that learn, so also through a router that does.
    try check(.{ .shape = crowd, .adapter = true, .recompute = .off });
}
test "gradients: Granite without experts" {
    var s = granite;
    s.experts = 0;
    s.used = 0;
    try check(.{ .shape = s });
}
test "gradients: Gemma, norms behind each half, windows and bounds" {
    try check(.{ .shape = bent, .after = true });
    var s = bent;
    s.qk_norm = true;
    s.look_cap = 0;
    s.score_cap = 0;
    try check(.{ .shape = s, .after = true, .recompute = .off });
    try check(.{ .shape = bent, .after = true, .full = false, .adapter = true, .small = true, .learn = .{ .scale = 0.2, .dropout = 0.2, .smoothing = 0.1, .key = 8 } });
    try check(.{ .shape = bent, .after = true, .full = false, .adapter = true, .follow = 0.3 });
    try check(.{ .shape = bent, .after = true, .full = false, .adapter = true, .long = true, .most = 80 });
}
test "gradients: Phi-3, matrices that the file keeps as one" {
    try check(.{ .shape = base, .joined = true, .turn_gain = 1.19 });
    try check(.{ .shape = base, .joined = true, .full = false, .adapter = true, .learn = .{ .scale = 0.2, .dropout = 0.3, .key = 4 } });
    try check(.{ .shape = base, .joined = true, .full = false, .adapter = true, .dora = true, .small = true });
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
const mixed: model.Shape = .{ .vocab = 40, .width = 32, .layers = 3, .heads = 4, .groups = 2, .head = 16, .inner = 64, .eps = 1e-6, .qk_norm = true, .gated = true, .delta = .{ .keys = 2, .key = 4, .values = 4, .value = 6, .kernel = 4 } };
test "gradients: Qwen3.5, layers with a state and gated attention" {
    try check(.{ .shape = mixed });
    try check(.{ .shape = mixed, .full = false, .adapter = true, .dora = true, .recompute = .off });
    try check(.{ .shape = mixed, .full = false, .adapter = true, .learn = .{ .scale = 0.2, .dropout = 0.3, .key = 5 } });
}
test "gradients: eyes, their adapters alone and with those of the layers" {
    try check(.{ .shape = mixed, .full = false, .eyes = .adapter });
    try check(.{ .shape = mixed, .full = false, .adapter = true, .eyes = .frozen });
    try check(.{ .shape = mixed, .full = false, .adapter = true, .dora = true, .eyes = .dora, .learn = .{ .scale = 0.2, .dropout = 0.2, .noise = 3, .key = 6 } });
}
test "gradients: a state over more tokens than are kept at once" {
    var s = mixed;
    s.layers = 1;
    try check(.{ .shape = s, .full = false, .adapter = true, .long = true, .most = 80 });
}
test "gradients: words weighed by their losses" {
    try check(.{ .shape = base, .judged = true, .learn = .{ .scale = 1 } });
}
test "gradients: rows that are given instead of words" {
    try check(.{ .shape = base, .full = false, .adapter = true, .given = true, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 7 } });
}
test "gradients: texts side by side that see all of themselves" {
    try check(.{ .shape = base, .full = false, .adapter = true, .beside = true });
    try check(.{ .shape = base, .full = false, .adapter = true, .beside = true, .recompute = .off, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 7 } });
}
test "a text beside others gives what it gives alone, when it sees all" {
    const t = std.testing;
    const S = struct {
        var b: Build(f64) = undefined;
        var rows: [6 * base.width]f32 = undefined;
        var both: [tokens.len * base.width]f64 = undefined;
        var alone: [6 * base.width]f64 = undefined;
    };
    S.b = .{};
    try S.b.pool.start(3);
    defer S.b.pool.stop();
    defer S.b.memory.close();
    try S.b.make(.{ .shape = base, .full = false, .adapter = true });
    const all: [tokens.len]i32 = @splat(0);
    var many = beside_line;
    many.targets = &all;
    try S.b.m.vectors(&many, null, &S.both);
    const w = base.width;
    for (0..3) |k| {
        for (0..6) |i| @memcpy(S.rows[i * w ..][0..w], given_rows[(i * 3 + k) * w ..][0..w]);
        try S.b.m.vectors(&.{ .tokens = tokens[0..6], .targets = all[0..6], .segments = &.{.{ .start = 0, .end = 6 }}, .vectors = &S.rows, .beside = 1 }, null, &S.alone);
        for (0..6) |i| for (S.alone[i * w ..][0..w], S.both[(i * 3 + k) * w ..][0..w]) |x, y| try t.expectApproxEqAbs(x, y, 1e-12);
    }
}
test "gradients: the pull on rows that are given" {
    const t = std.testing;
    const S = struct {
        var b: Build(f64) = undefined;
        var rows = given_rows;
        var pull: [given_rows.len]f64 = undefined;
    };
    S.b = .{};
    try S.b.pool.start(3);
    defer S.b.pool.stop();
    defer S.b.memory.close();
    try S.b.make(.{ .shape = base, .full = false, .adapter = true });
    const m = &S.b.m;
    for ([_]usize{ 0, 3 }) |beside| {
        S.rows = given_rows;
        var text = if (beside == 0) given_line else beside_line;
        text.vectors = &S.rows;
        _ = try m.train(&text, &.{ .scale = 1 });
        try m.pullIn(&text, &S.pull);
        for (0..12) |k| {
            const at: usize = @intCast(random.mix(91, k) % S.rows.len);
            const old = S.rows[at];
            // (the rows are f32: what the nudges really are)
            S.rows[at] = old + 1e-3;
            const top = S.rows[at];
            const up = try m.loss(&text);
            S.rows[at] = old - 1e-3;
            const low = S.rows[at];
            const down = try m.loss(&text);
            S.rows[at] = old;
            const want = (up - down) / (@as(f64, top) - low);
            try t.expectApproxEqAbs(want, S.pull[at], 1e-5 + 1e-4 * @abs(want));
        }
    }
}
test "gradients: adapters beside trained weights" {
    try check(.{ .shape = base, .adapter = true });
}
test "gradients: following another model, with smoothing" {
    try check(.{ .shape = base, .follow = 0.3, .learn = .{ .scale = 0.2, .smoothing = 0.1 } });
}
test "gradients: a model that follows itself stays where it is" {
    const S = struct {
        var b: Build(f64) = undefined;
    };
    S.b = .{};
    try S.b.pool.start(3);
    defer S.b.pool.stop();
    defer S.b.memory.close();
    try S.b.make(.{ .shape = base, .follow = 1 });
    const m = &S.b.m;
    const own = try S.b.memory.take(f64, tokens.len * base.width);
    const same = try S.b.memory.take(f32, own.len);
    try m.vectors(&line, null, own);
    for (same, own) |*o, x| o.* = @floatCast(x);
    const loss = try m.train(&line, &.{ .scale = 1, .follow = .{ .share = 1, .vectors = same } });
    try std.testing.expectApproxEqAbs(0, loss, 1e-6);
    for (m.params) |*p| for (p.g) |x| try std.testing.expectApproxEqAbs(0, x, 1e-4);
}
/// Practising a format gives the loss and the gradients of a model whose
/// matrices are the rounded ones.
fn straight(c: Case) !void {
    const S = struct {
        var b: Build(f64) = undefined;
    };
    S.b = .{};
    try S.b.pool.start(3);
    defer S.b.pool.stop();
    defer S.b.memory.close();
    try S.b.make(c);
    const m = &S.b.m;
    const memory = &S.b.memory;
    m.plainly = true;
    const plain = try m.loss(&line);
    m.plainly = false;
    try std.testing.expect(@abs(try m.loss(&line) - plain) > 1e-6);
    const loss = try m.train(&line, &c.learn);
    const keep = try memory.take([]f64, m.params.len);
    for (keep, m.params) |*k, *p| {
        k.* = try memory.take(f64, p.g.len);
        @memcpy(k.*, p.g);
        @memset(p.g, 0);
    }
    const put = try memory.take([]f64, m.layers.len * model.module_count);
    for (put, 0..) |*w, i| {
        const x = &m.layers[i / model.module_count].linear[i % model.module_count];
        w.* = try memory.take(f64, x.out * x.in);
        const now = m.rounded(x);
        for (0..x.out) |row| for (0..x.in) |col| {
            var one: [1]f64 = undefined;
            var v = now.part(row, col, &one)[0];
            // The adapter comes on top again.
            if (x.a != model.no_param) for (0..m.rank) |k| {
                v -= m.scale * m.params[x.b].w[row * m.rank + k] * m.params[x.a].w[k * x.in + col];
            };
            w.*[row * x.in + col] = v;
        };
    }
    for (put, 0..) |w, i| {
        const x = &m.layers[i / model.module_count].linear[i % model.module_count];
        if (x.weight == .param) @memcpy(m.params[x.weight.param].w, w) else x.weight = .{ .plain = .of(w.ptr, x.in) };
    }
    m.practise = null;
    try std.testing.expectApproxEqRel(loss, try m.train(&line, &c.learn), 1e-10);
    for (m.params, keep) |*p, old| {
        var off: f64 = 0;
        var all: f64 = 0;
        for (p.g, old) |x, y| {
            off = @max(off, @abs(x - y));
            all = @max(all, @abs(x));
        }
        if (off <= 1e-9 * all) continue;
        std.debug.print("{s}: {d} of {d}\n", .{ p.name, off, all });
        return error.WrongGradient;
    }
}
fn fits(kind: practise.Format, shape: *const model.Shape) bool {
    for ([_]usize{ shape.width, shape.inner, shape.heads * shape.head }) |n| if (n % kind.group() != 0) return false;
    return true;
}
test "practising a format: the gradient goes straight through the rounding" {
    for (std.enums.values(practise.Format)) |kind| {
        if (!fits(kind, &base)) continue;
        try straight(.{ .shape = base, .practise = kind });
        try straight(.{ .shape = base, .full = false, .adapter = true, .practise = kind });
        try straight(.{ .shape = base, .full = false, .adapter = true, .dora = true, .practise = kind });
        try straight(.{ .shape = base, .adapter = true, .practise = kind, .recompute = .off });
    }
}
test "a format that was practised loses less when it is exported" {
    const S = struct {
        var b: Build(f32) = undefined;
        var text: [96]u32 = undefined;
        var next: [96]i32 = undefined;
    };
    S.b = .{};
    try S.b.pool.start(3);
    defer S.b.pool.stop();
    defer S.b.memory.close();
    try S.b.make(.{ .shape = base, .most = 96, .practise = .q4_0 });
    const m = &S.b.m;
    // Four texts by chance, to be learned by heart.
    for (&S.text, 0..) |*t, i| t.* = @intCast(random.mix(91, i) % base.vocab);
    for (&S.next, 0..) |*t, i| t.* = if (i % 24 == 23) -1 else @intCast(S.text[i + 1]);
    var parts: [4]model.Segment = undefined;
    for (&parts, 0..) |*p, i| p.* = .{ .start = @intCast(i * 24), .end = @intCast(i * 24 + 24) };
    const all: model.Line = .{ .tokens = &S.text, .targets = &S.next, .segments = &parts };
    const states = try S.b.memory.take(optimizer.State, m.params.len);
    const start = try S.b.memory.take([]f32, m.params.len);
    for (states, start, m.params) |*s, *w, *p| {
        s.* = try .init(.full, &S.b.memory, p.w.len);
        w.* = try S.b.memory.take(f32, p.w.len);
    }
    const Teach = struct {
        fn go(x: *model.Model(f32), at: *const model.Line, with: []optimizer.State, steps: usize, first: f64) !void {
            for (with) |*s| @memset(s.room, 0);
            for (1..steps + 1) |step| {
                for (x.params) |*p| @memset(p.g, 0);
                _ = try x.train(at, &.{ .scale = 1.0 / 92.0 });
                const left = 1 - @as(f64, @floatFromInt(step - 1)) / @as(f64, @floatFromInt(steps));
                for (x.params, with, 0..) |*p, *s, i| s.update(x.pool, p.w, p.g, &.{ .step = step, .rate = first * left, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 }, i);
            }
        }
    };
    m.plainly = true;
    try Teach.go(m, &all, states, 250, 5e-3);
    for (start, m.params) |w, *p| @memcpy(w, p.w);
    var after: [2]f64 = undefined;
    var before: [2]f64 = undefined;
    for (&after, &before, [_]bool{ true, false }) |*rounded, *unrounded, plainly| {
        for (start, m.params) |w, *p| @memcpy(p.w, w);
        m.plainly = plainly;
        try Teach.go(m, &all, states, 150, 1e-3);
        m.plainly = true;
        unrounded.* = try m.loss(&all) / 92;
        m.plainly = false;
        rounded.* = try m.loss(&all) / 92;
    }
    if (after[1] < after[0]) return;
    std.debug.print("learned plainly: loss {d:.4}, exported {d:.4}; practised: {d:.4}, exported {d:.4}\n", .{ before[0], after[0], before[1], after[1] });
    return error.NothingGained;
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

/// Lines behind each other, as several adapters learn them at once.
pub const Joined = struct {
    pub const most = 256;
    tokens: [most]u32 = undefined,
    targets: [most]i32 = undefined,
    segments: [16]model.Segment = undefined,
    shares: [4]model.Share = undefined,

    /// The line number i is for the adapter `who[i]`.
    pub fn join(j: *Joined, crew: *model.Crew, lines: []const model.Line, who: []const u32) model.Line {
        var n: usize = 0;
        var parts: usize = 0;
        for (lines, who, j.shares[0..who.len]) |*l, w, *s| {
            const from = std.mem.alignForward(usize, n, model.Crew.step);
            if (from > n) {
                @memset(j.tokens[n..from], 0);
                @memset(j.targets[n..from], -1);
                j.segments[parts] = .{ .start = @intCast(n), .end = @intCast(from) };
                parts += 1;
            }
            n = from + l.tokens.len;
            @memcpy(j.tokens[from..n], l.tokens);
            @memcpy(j.targets[from..n], l.targets);
            for (l.segments) |seg| {
                j.segments[parts] = .{ .start = @intCast(from + seg.start), .end = @intCast(from + seg.end) };
                parts += 1;
            }
            s.* = .{ .start = @intCast(from), .end = @intCast(n), .who = w };
        }
        crew.shares = j.shares[0..who.len];
        return .{ .tokens = j.tokens[0..n], .segments = j.segments[0..parts], .targets = j.targets[0..n] };
    }
};
pub const mates = [_]Mate{ .{ .key = 100 }, .{ .rank = 17, .scale = 0.4, .key = 1100 }, .{ .rank = 8, .scale = 1.5, .key = 2100 } };
/// By the adapter; then who learns in a pass.
pub const mate_lines = [_]model.Line{ line, long_line, line };
pub const mate_passes = [_][]const u32{ &.{ 0, 1, 2 }, &.{ 0, 2 }, &.{1} };

test "several adapters at once learn, to the bit, what each learns alone" {
    const S = struct {
        var all: Build(f32) = undefined;
        var one: Build(f32) = undefined;
        var joined: Joined = .{};
    };
    const learn: model.Learn = .{ .scale = 0.1 };
    for ([_]model.Shape{ base, mixed }, [_]bool{ true, false }) |shape, small| {
        const c: Case = .{ .shape = shape, .full = false, .adapter = true, .small = small, .most = Joined.most, .crew = &mates };
        S.all = .{};
        try S.all.pool.start(3);
        defer S.all.pool.stop();
        defer S.all.memory.close();
        try S.all.make(c);
        const m = &S.all.m;
        const each = S.all.crew.each;
        var compared: usize = 0;
        for (mate_passes) |who| {
            for (m.params) |*p| @memset(p.g, 0);
            var lines: [mates.len]model.Line = undefined;
            for (who, lines[0..who.len]) |w, *l| l.* = mate_lines[w];
            const text = S.joined.join(&S.all.crew, lines[0..who.len], who);
            _ = try m.train(&text, &learn);
            for (who) |w| {
                var alone = c;
                alone.crew = &.{};
                alone.mate = mates[w];
                S.one = .{};
                try S.one.pool.start(3);
                defer S.one.pool.stop();
                defer S.one.memory.close();
                try S.one.make(alone);
                try std.testing.expectEqual(try S.one.m.train(&mate_lines[w], &learn), S.all.crew.losses[w]);
                try std.testing.expectEqual(@as(usize, each), S.one.m.params.len);
                for (S.one.m.params, m.params[w * each ..][0..each]) |*x, *y| {
                    try std.testing.expectEqualSlices(f32, x.w, y.w);
                    try std.testing.expectEqualSlices(f32, x.g, y.g);
                    var sum: f64 = 0;
                    for (x.g) |v| sum += @abs(v);
                    try std.testing.expect(sum > 0);
                    compared += x.g.len;
                }
            }
        }
        try std.testing.expect(compared > 0);
    }
}
