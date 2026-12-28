//! Learning to find: a text and what belongs to it get vectors that lie close
//! together, all other texts of the step lie further away.
//!
//! The loss is InfoNCE (van den Oord et al. 2018) over the cosines, one way:
//! each question picks its own text among those of all questions and among all
//! wrong texts. The vectors of a step are worked out first, then the pulls on
//! them, then each part of the step goes back alone (the gradient cache of
//! Gao et al. 2021), so that a large step needs no more of the card.
const std = @import("std");
const kernels = @import("tts_kokoro").kernels;
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const rows = @import("rows.sig");
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;

/// Texts put together to lines, in their order. The last token of each has a
/// target, so that the model gives its vector there.
pub const Lines = struct {
    texts: []const []const u32,
    /// Tokens in a line at most; 0: each text alone.
    joined: usize,
    at: usize = 0,

    pub fn next(l: *Lines, room: *const rows.Room) ?model.Line {
        var n: usize = 0;
        var parts: usize = 0;
        while (l.at < l.texts.len) : (l.at += 1) {
            const text = l.texts[l.at];
            if (parts > 0 and (n + text.len > l.joined or parts == rows.most_joined)) break;
            @memcpy(room.tokens[n..][0..text.len], text);
            @memset(room.targets[n..][0..text.len], -1);
            room.targets[n + text.len - 1] = 0;
            room.segments[parts] = .{ .start = @intCast(n), .end = @intCast(n + text.len) };
            n += text.len;
            parts += 1;
        }
        return if (parts == 0) null else .{ .tokens = room.tokens[0..n], .segments = room.segments[0..parts], .targets = room.targets[0..n] };
    }
};

/// Sums over the questions of a step or an evaluation.
pub const Totals = struct {
    loss: f64 = 0,
    count: u64 = 0,
    /// Questions that find their own text first; one over its place.
    first: u64 = 0,
    place: f64 = 0,
    /// The cosine with it.
    near: f64 = 0,
};

pub fn Judge(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        const Self = @This();
        pool: *Pool,
        isa: kernels.Isa = .portable,
        width: usize,
        /// What the cosines are multiplied with.
        scale: f64,
        /// Of the questions, then of the text of each, then of wrong texts.
        vectors: []F,
        pulls: []F,
        lengths: []F,
        /// Two texts with the same key are the same.
        keys: []u64,
        scores: []F,
        totals: Totals = .{},

        /// For steps of up to `most` questions.
        pub fn init(memory: *Memory, pool: *Pool, width: usize, scale: f64, most: usize) !Self {
            return .{
                .pool = pool,
                .isa = .detect(),
                .width = width,
                .scale = scale,
                .vectors = try memory.take(F, 3 * most * width),
                .pulls = try memory.take(F, 3 * most * width),
                .lengths = try memory.take(F, 3 * most),
                .keys = try memory.take(u64, 3 * most),
                .scores = try memory.take(F, most * 2 * most),
            };
        }
        /// Adds `n` questions with `all` texts, themselves among them, to the
        /// totals. The vectors get the length 1; with `learns` the pulls on
        /// what they were before are worked out.
        pub fn weigh(j: *Self, n: usize, all: usize, learns: bool) void {
            const w = j.width;
            const count = all - n;
            for (j.lengths[0..all], 0..) |*l, i| {
                const x = j.vectors[i * w ..][0..w];
                l.* = @floatCast(@max(1e-12, @sqrt(M.sumProduct(x, x))));
                for (x) |*v| v.* /= l.*;
            }
            const texts = j.vectors[n * w ..].ptr;
            const scores = j.scores[0 .. n * count];
            const scale: F = @floatCast(j.scale);
            @memset(scores, 0);
            (M.Product{ .rows = n, .cols = count, .depth = w, .scale = scale, .a = j.vectors.ptr, .a_stride = w, .b = .of(texts, w), .b_turned = true, .c = scores.ptr, .c_stride = count }).run(j.isa, j.pool);
            for (0..n) |i| {
                const row = scores[i * count ..][0..count];
                const own = row[i];
                var before: usize = 0;
                for (row, 0..) |*x, k| {
                    if (k == i) continue;
                    // Its own text once more, or the text of the same question,
                    // is not wrong.
                    if (j.keys[n + k] == j.keys[n + i] or (k < n and j.keys[k] == j.keys[i])) x.* = -1000;
                    before += @intFromBool(x.* > own);
                }
                j.totals.count += 1;
                j.totals.first += @intFromBool(before == 0);
                j.totals.place += 1 / @as(f64, @floatFromInt(before + 1));
                j.totals.near += own / j.scale;
                j.totals.loss += M.softmax(row) - own;
                row[i] -= 1;
            }
            if (!learns) return;
            const pulls = j.pulls[0 .. all * w];
            @memset(pulls, 0);
            (M.Product{ .rows = n, .cols = w, .depth = count, .scale = scale, .a = scores.ptr, .a_stride = count, .b = .of(texts, w), .c = pulls.ptr, .c_stride = w }).run(j.isa, j.pool);
            (M.Product{ .rows = count, .cols = w, .depth = n, .scale = scale, .a = scores.ptr, .a_stride = count, .a_turned = true, .b = .of(j.vectors.ptr, w), .c = pulls[n * w ..].ptr, .c_stride = w }).run(j.isa, j.pool);
            // Back through the length: what points along the vector is lost.
            for (j.lengths[0..all], 0..) |l, i| {
                const x = j.vectors[i * w ..][0..w];
                const p = pulls[i * w ..][0..w];
                const along: F = @floatCast(M.sumProduct(x, p));
                for (p, x) |*v, u| v.* = (v.* - along * u) / l;
            }
        }
    };
}

test "pairs: gradients of a whole step, in one part and in several" {
    const model_test = @import("model_test.sig");
    const random = @import("random.sig");
    const t = std.testing;
    const S = struct {
        var b: model_test.Build(f64) = undefined;
        var judge: Judge(f64) = undefined;
        var room: rows.Room = undefined;
        /// Three questions, their texts, and one that is wrong for one of them.
        const texts = [_][]const u32{ &.{ 3, 7, 9 }, &.{ 8, 1 }, &.{ 5, 30, 22, 2 }, &.{ 4, 11, 2 }, &.{ 39, 0, 5, 6 }, &.{17}, &.{ 21, 8, 3 } };
        fn step(learn: *const model.Learn, joined: usize, learns: bool) !f64 {
            const w = judge.width;
            for (0..2) |pass| {
                var lines: Lines = .{ .texts = &texts, .joined = joined };
                while (true) {
                    const from = lines.at;
                    const line = lines.next(&room) orelse break;
                    var how = learn.*;
                    how.key = from;
                    if (pass == 0) try b.m.vectors(&line, &how, judge.vectors[from * w .. lines.at * w]) else try b.m.trainVectors(&line, &how, judge.pulls[from * w .. lines.at * w]);
                }
                if (pass == 1) break;
                judge.totals = .{};
                for (judge.keys[0..texts.len], 0..) |*k, i| k.* = i;
                judge.weigh(3, texts.len, learns);
                if (!learns) break;
            }
            return judge.totals.loss;
        }
    };
    var shape = model_test.base;
    shape.qk_norm = true;
    for ([_]model_test.Case{ .{ .shape = shape }, .{ .shape = shape, .full = false, .adapter = true, .learn = .{ .scale = 1, .dropout = 0.2, .noise = 5 } } }) |c| {
        S.b = .{};
        try S.b.pool.start(3);
        defer S.b.pool.stop();
        defer S.b.memory.close();
        try S.b.make(c);
        const m = &S.b.m;
        S.judge = try .init(&S.b.memory, &S.b.pool, shape.width, 5, 3);
        S.room = try .init(&S.b.memory, c.most);
        const loss = try S.step(&c.learn, 9, true);
        const kept = try S.b.memory.take([]f64, m.params.len);
        for (kept, m.params) |*k, *p| {
            k.* = try S.b.memory.take(f64, p.g.len);
            @memcpy(k.*, p.g);
            @memset(p.g, 0);
        }
        for (m.params, kept, 0..) |*p, g, i| {
            // The last layer has no part in it.
            if (c.full and i == m.out.param) continue;
            var total: f64 = 0;
            for (g) |x| total += @abs(x);
            try t.expect(total > 1e-9);
            for (0..4) |k| {
                const at: usize = @intCast(random.mix(i, k) % p.w.len);
                const old = p.w[at];
                const h = 1e-5;
                p.w[at] = old + h;
                const up = try S.step(&c.learn, 9, false);
                p.w[at] = old - h;
                const down = try S.step(&c.learn, 9, false);
                p.w[at] = old;
                const want = (up - down) / (2 * h);
                if (@abs(want - g[at]) > 1e-7 + 1e-5 * @abs(want)) {
                    std.debug.print("{s} {d} [{d}]: {d} by differences, {d} by hand\n", .{ p.name, i, at, want, g[at] });
                    return error.WrongGradient;
                }
            }
        }
        if (!c.full) continue;
        // All in one line, and each alone.
        for ([_]usize{ 24, 0 }) |joined| {
            for (m.params) |*p| @memset(p.g, 0);
            try t.expectApproxEqAbs(loss, try S.step(&c.learn, joined, true), 1e-9);
            for (m.params, kept) |*p, g| for (p.g, g) |x, y| try t.expectApproxEqAbs(y, x, 1e-9);
        }
    }
}
test "pairs: the same text twice is not wrong, and places are counted" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
    };
    try S.pool.start(1);
    defer S.pool.stop();
    defer S.memory.close();
    var j = try Judge(f64).init(&S.memory, &S.pool, 2, 2, 2);
    // Two questions; the text of the first is nearer to the second one's own.
    @memcpy(j.vectors[0..8], &[_]f64{ 1, 0, 0, 3, 0, 2, 1, 0 });
    @memcpy(j.keys[0..4], &[_]u64{ 1, 2, 3, 4 });
    j.weigh(2, 4, false);
    // Each finds the other's text at the cosine 1 and its own at 0.
    try t.expectApproxEqAbs(2 * @log(1 + @exp(2.0)), j.totals.loss, 1e-12);
    try t.expect(j.totals.count == 2 and j.totals.first == 0 and j.totals.place == 1 and j.totals.near == 0);
    j.totals = .{};
    j.keys[3] = 3;
    j.weigh(2, 4, true);
    try t.expectApproxEqAbs(0, j.totals.loss, 1e-12);
    try t.expect(j.totals.first == 2);
    for (j.pulls[0..8]) |x| try t.expectApproxEqAbs(0, x, 1e-12);
}
