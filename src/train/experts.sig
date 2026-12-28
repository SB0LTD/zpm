//! The half of a layer that is made of experts, there and back: a router
//! scores all experts for each token, the best few answer (SwiGLU, as the
//! usual half of a layer) and their answers are added up, each by its share.
//! The shares are a softmax over the scores of the chosen, which is the same
//! as a softmax over all that is brought back to one. So do Mixtral,
//! Granite-MoE and Qwen3-MoE with `norm_topk_prob` (transformers, Apache-2.0:
//! models/mixtral, models/granitemoe, models/qwen3_moe).
//!
//! The loss that keeps the experts evenly busy (`router_aux_loss_coef`) is
//! not added, as transformers does not add it unless `output_router_logits`
//! is set: the router of a model that is taught further is balanced already.
const std = @import("std");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const Memory = @import("memory.sig").Memory;

pub const Part = enum(u8) { gate, up, down };
pub const most_used = 32;
/// Names the matrices of experts for the dropout, apart from those of the
/// layers (below) and of the eyes (above).
pub fn placeOf(shape: *const model.Shape, layer: usize, expert: usize, part: Part) usize {
    return (1 << 20) + (layer * shape.experts + expert) * 4 + @backingInt(part);
}

/// Which experts answer which tokens. The answers of all stand in one line,
/// expert after expert, and there by token.
pub const Choice = struct {
    /// Of each answer: its token.
    tokens: []u32 = &.{},
    /// Of each token, `used` times: the answer that is for it.
    answers: []u32 = &.{},
    /// Of each token, `used` times: the expert, best score first.
    chosen: []u32 = &.{},
    /// Where the answers of an expert begin, and the end.
    begins: []u32 = &.{},

    pub fn prepare(c: *Choice, memory: *Memory, s: *const model.Shape, most: usize) error{NotEnoughMemory}!void {
        c.* = .{
            .tokens = try memory.take(u32, most * s.used),
            .answers = try memory.take(u32, most * s.used),
            .chosen = try memory.take(u32, most * s.used),
            .begins = try memory.take(u32, s.experts + 1),
        };
    }
    /// The best `used` of a token's scores; of equal ones the first.
    pub fn best(comptime F: type, scores: []const F, chosen: []u32) void {
        var n: usize = 0;
        for (scores, 0..) |x, i| {
            var at = n;
            while (at > 0 and scores[chosen[at - 1]] < x) at -= 1;
            if (at == chosen.len) continue;
            const last: usize = @min(n, chosen.len - 1);
            var k = last;
            while (k > at) : (k -= 1) chosen[k] = chosen[k - 1];
            chosen[at] = @intCast(i);
            n = @min(n + 1, chosen.len);
        }
    }
    /// From `chosen` of `n` tokens to the rest.
    pub fn settle(c: *Choice, used: usize, n: usize) void {
        @memset(c.begins, 0);
        for (c.chosen[0 .. n * used]) |e| c.begins[e + 1] += 1;
        for (1..c.begins.len) |i| c.begins[i] += c.begins[i - 1];
        // `begins` counts on while the places are given, and is then moved
        // back by one expert.
        for (c.chosen[0 .. n * used], 0..) |e, i| {
            const at = c.begins[e];
            c.begins[e] += 1;
            c.tokens[at] = @intCast(i / used);
            c.answers[i] = at;
        }
        var i = c.begins.len - 1;
        while (i > 0) : (i -= 1) c.begins[i] = c.begins[i - 1];
        c.begins[0] = 0;
    }
};

pub fn Expert(comptime F: type) type {
    return struct { linear: [3]model.Linear(F) = @splat(.{}) };
}
/// What a layer keeps for its way back.
pub fn Work(comptime F: type) type {
    return struct {
        choice: Choice = .{},
        /// Of each answer: how much it counts.
        shares: []F = &.{},
        g: []F = &.{},
        u: []F = &.{},
        z: []F = &.{},
        ranks: [3][]F = @splat(&.{}),
    };
}
/// Used by one layer after the other.
pub fn Room(comptime F: type) type {
    return struct {
        scores: []F = &.{},
        /// What one expert reads and gives, and the pulls on that.
        x: []F = &.{},
        y: []F = &.{},
        dx: []F = &.{},
        d: [3][]F = @splat(&.{}),
        /// Of each answer: how much the loss would grow with its share, times
        /// that share.
        worth: []F = &.{},
    };
}

pub fn Experts(comptime F: type) type {
    const M = matrix.Matrix(F);
    const Model = model.Model(F);
    return struct {
        pub fn prepareWork(m: *Model, w: *Work(F), memory: *Memory, most: usize) error{NotEnoughMemory}!void {
            const s = &m.shape;
            const n = most * s.used;
            try w.choice.prepare(memory, s, most);
            w.shares = try memory.take(F, n);
            for ([_]*[]F{ &w.g, &w.u, &w.z }) |x| x.* = try memory.take(F, n * s.inner);
            if (m.expert_rank > 0) for (&w.ranks) |*r| {
                r.* = try memory.take(F, n * m.expert_rank);
            };
        }
        pub fn prepareRoom(m: *Model, r: *Room(F), memory: *Memory, most: usize, learns: bool) error{NotEnoughMemory}!void {
            const s = &m.shape;
            r.scores = try memory.take(F, most * s.experts);
            r.x = try memory.take(F, most * s.width);
            r.y = try memory.take(F, most * s.width);
            r.worth = try memory.take(F, most * s.used);
            if (!learns) return;
            r.dx = try memory.take(F, most * s.width);
            for (&r.d) |*d| d.* = try memory.take(F, most * s.inner);
        }

        const Choose = struct {
            scores: []F,
            chosen: []u32,
            shares: []F,
            experts: usize,
            used: usize,
            pub fn run(c: *const Choose, t: usize) void {
                const scores = c.scores[t * c.experts ..][0..c.experts];
                const chosen = c.chosen[t * c.used ..][0..c.used];
                Choice.best(F, scores, chosen);
                var p: [most_used]F = undefined;
                for (p[0..c.used], chosen) |*o, e| o.* = scores[e];
                _ = M.softmax(p[0..c.used]);
                @memcpy(c.shares[t * c.used ..][0..c.used], p[0..c.used]);
            }
        };
        const Gather = struct {
            from: []const F,
            to: []F,
            tokens: []const u32,
            width: usize,
            pub fn run(g: *const Gather, i: usize) void {
                @memcpy(g.to[i * g.width ..][0..g.width], g.from[g.tokens[i] * g.width ..][0..g.width]);
            }
        };
        const Bend = struct {
            g: []const F,
            u: []const F,
            z: []F,
            inner: usize,
            back: ?struct { dz: []const F, dg: []F, du: []F } = null,
            pub fn run(b: *const Bend, i: usize) void {
                const n = b.inner;
                const at = i * n;
                if (b.back) |d| return M.gateBack(b.g[at..][0..n], b.u[at..][0..n], d.dz[at..][0..n], d.dg[at..][0..n], d.du[at..][0..n]);
                M.gate(b.g[at..][0..n], b.u[at..][0..n], b.z[at..][0..n]);
            }
        };

        /// From the scores of `n` tokens to who answers which of them, and by
        /// what share. `room`: a number for every answer.
        pub fn choose(m: *Model, scores: []F, choice: *Choice, room: []F, shares: []F, n: usize) void {
            const s = &m.shape;
            m.each(n, &Choose{ .scores = scores, .chosen = choice.chosen, .shares = room, .experts = s.experts, .used = s.used });
            choice.settle(s.used, n);
            for (choice.answers[0 .. n * s.used], room[0 .. n * s.used]) |a, p| shares[a] = p;
        }

        /// y = what the experts of layer `l` answer to the rows of x.
        pub fn forward(m: *Model, l: usize, w: *Work(F), x: []const F, y: []F, n: usize, learn: ?*const model.Learn) void {
            const s = &m.shape;
            const r = &m.expert_room;
            const at = &m.layers[l];
            m.passLinear(&at.router, 0, x, r.scores, &.{}, n, null);
            choose(m, r.scores, &w.choice, r.worth, w.shares, n);
            @memset(y[0 .. n * s.width], 0);
            for (at.experts, 0..) |*e, i| {
                const from: usize = w.choice.begins[i];
                const count = w.choice.begins[i + 1] - from;
                if (count == 0) continue;
                const tokens = w.choice.tokens[from..][0..count];
                m.each(count, &Gather{ .from = x, .to = r.x, .tokens = tokens, .width = s.width });
                const g = w.g[from * s.inner ..];
                const u = w.u[from * s.inner ..];
                const z = w.z[from * s.inner ..];
                m.passLinear(&e.linear[0], placeOf(s, l, i, .gate), r.x, g, ranksOf(m, w, 0, from), count, learn);
                m.passLinear(&e.linear[1], placeOf(s, l, i, .up), r.x, u, ranksOf(m, w, 1, from), count, learn);
                m.each(count, &Bend{ .g = g, .u = u, .z = z, .inner = s.inner });
                m.passLinear(&e.linear[2], placeOf(s, l, i, .down), z, r.y, ranksOf(m, w, 2, from), count, learn);
                for (tokens, w.shares[from..][0..count], 0..) |t, p, k| M.add(y[t * s.width ..][0..s.width], r.y[k * s.width ..][0..s.width], p);
            }
        }
        fn ranksOf(m: *const Model, w: *const Work(F), part: usize, from: usize) []F {
            return if (w.ranks[part].len == 0) &.{} else w.ranks[part][from * m.expert_rank ..];
        }
        /// dx += the pull through the experts and the router, from dy.
        pub fn back(m: *Model, l: usize, w: *Work(F), x: []const F, dy: []const F, dx: []F, n: usize, learn: *const model.Learn) void {
            const s = &m.shape;
            const r = &m.expert_room;
            const at = &m.layers[l];
            for (at.experts, 0..) |*e, i| {
                const from: usize = w.choice.begins[i];
                const count = w.choice.begins[i + 1] - from;
                if (count == 0) continue;
                const tokens = w.choice.tokens[from..][0..count];
                m.each(count, &Gather{ .from = dy, .to = r.y, .tokens = tokens, .width = s.width });
                for (w.shares[from..][0..count], 0..) |p, k| for (r.y[k * s.width ..][0..s.width]) |*v| {
                    v.* *= p;
                };
                const dz = r.d[2][0 .. count * s.inner];
                const z = w.z[from * s.inner ..];
                @memset(dz, 0);
                m.pullLinear(&e.linear[2], placeOf(s, l, i, .down), z, r.y, dz, ranksOf(m, w, 2, from), count, learn);
                // The answer is linear in z: this is the share times the
                // pull along the answer, which need not be kept.
                for (r.worth[from..][0..count], 0..) |*o, k| o.* = @floatCast(M.sumProduct(dz[k * s.inner ..][0..s.inner], z[k * s.inner ..][0..s.inner]));
                m.each(count, &Bend{ .g = w.g[from * s.inner ..], .u = w.u[from * s.inner ..], .z = &.{}, .inner = s.inner, .back = .{ .dz = dz, .dg = r.d[0], .du = r.d[1] } });
                m.each(count, &Gather{ .from = x, .to = r.x, .tokens = tokens, .width = s.width });
                @memset(r.dx[0 .. count * s.width], 0);
                m.pullLinear(&e.linear[0], placeOf(s, l, i, .gate), r.x, r.d[0], r.dx, ranksOf(m, w, 0, from), count, learn);
                m.pullLinear(&e.linear[1], placeOf(s, l, i, .up), r.x, r.d[1], r.dx, ranksOf(m, w, 1, from), count, learn);
                for (tokens, 0..) |t, k| M.add(dx[t * s.width ..][0..s.width], r.dx[k * s.width ..][0..s.width], 1);
            }
            routerPulls(F, s, &w.choice, w.shares, r.worth, r.scores, n);
            var plain = learn.*;
            plain.dropout = 0;
            m.pullLinear(&at.router, 0, x, r.scores, dx, &.{}, n, &plain);
        }
    };
}
/// The pull on every score: of a chosen one its worth, less its share of the
/// worth of all that were chosen; of the others none.
pub fn routerPulls(comptime F: type, s: *const model.Shape, choice: *const Choice, shares: []const F, worth: []const F, out: []F, n: usize) void {
    @memset(out[0 .. n * s.experts], 0);
    for (0..n) |t| {
        const answers = choice.answers[t * s.used ..][0..s.used];
        var all: f64 = 0;
        for (answers) |a| all += worth[a];
        for (answers, choice.chosen[t * s.used ..][0..s.used]) |a, e| out[t * s.experts + e] = @floatCast(worth[a] - shares[a] * all);
    }
}

test "the best scores, and every answer in its place" {
    const t = std.testing;
    var chosen: [3]u32 = undefined;
    Choice.best(f32, &.{ 1, 5, 2, 5, 4 }, &chosen);
    try t.expectEqualSlices(u32, &.{ 1, 3, 4 }, &chosen);
    Choice.best(f32, &.{ 1, 2, 3 }, &chosen);
    try t.expectEqualSlices(u32, &.{ 2, 1, 0 }, &chosen);
    var tokens: [6]u32 = undefined;
    var answers: [6]u32 = undefined;
    var all = [_]u32{ 3, 0, 0, 1, 3, 1 };
    var begins: [5]u32 = undefined;
    var c: Choice = .{ .tokens = &tokens, .answers = &answers, .chosen = &all, .begins = &begins };
    c.settle(2, 3);
    try t.expectEqualSlices(u32, &.{ 0, 2, 4, 4, 6 }, &begins);
    try t.expectEqualSlices(u32, &.{ 0, 1, 1, 2, 0, 2 }, &tokens);
    try t.expectEqualSlices(u32, &.{ 4, 0, 1, 2, 5, 3 }, &answers);
}
