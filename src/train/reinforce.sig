//! Learning from rewards: GRPO, Shao et al. 2024 (DeepSeekMath). The answers
//! to a prompt are compared with each other; words of better ones become
//! likelier. The model learns once from its answers, so its chances are still
//! those with which they were written, and nothing has to be cut off.
//!
//! Its losses differ in how much a word counts: `grpo` takes the mean of an
//! answer's words, `bnpo` that of the words of a batch, `dapo` (Yu et al. 2025)
//! that of all words of a step, `dr_grpo` (Liu et al. 2025) divides by the
//! longest answer there can be, and rewards by nothing.
const std = @import("std");
const model = @import("model.sig");
const random = @import("random.sig");
const rewards = @import("rewards.sig");
const Memory = @import("memory.sig").Memory;

/// What a word does that went further from the start than `kl_cap`: its pull
/// back grows no more, or it is not pulled at all.
pub const CapStyle = enum { bend, cut };
pub const Loss = enum { default, dapo, grpo, bnpo, dr_grpo };
pub const Way = struct {
    /// Answers to each prompt, and their tokens at most.
    each: usize = 4,
    longest: usize = 256,
    temperature: f64 = 1,
    /// Of DeepSeekMath, when nothing is chosen.
    kl: f64 = 0.04,
    /// The strongest pull of one word, before `kl`; 0: any.
    kl_cap: f64 = 0,
    kl_cap_style: CapStyle = .bend,
    /// Tokens of a prompt at most; 0: what the answer leaves of the context.
    prompt: usize = 0,
    loss: Loss = .default,
    from: rewards.From = .automatic,
    rules: []rewards.Rule = &.{},
    /// Share of the card's memory for what is remembered; 0: what is free.
    share: f64 = 0,
};
pub const Judge = struct {
    way: Way,
    /// Of each answer of the step: how much better than the others it is, and
    /// how much a word of it counts.
    better: []f64,
    counts: []f64,
    /// The answer of each segment of the line.
    rows: []const u32 = &.{},
    /// The losses of the line's words at the start.
    before: []f64,
    loss: f64 = 0,
    kl: f64 = 0,
    words: u64 = 0,

    pub fn init(memory: *Memory, way: Way, answers: usize, most: usize) error{NotEnoughMemory}!Judge {
        return .{ .way = way, .better = try memory.take(f64, answers), .counts = try memory.take(f64, answers), .before = try memory.take(f64, most) };
    }
    pub fn learns(j: *Judge) model.Judge {
        return .{ .context = j, .weigh = weigh };
    }
    /// Begins a step. `worth`: the reward of each answer, `words` its length;
    /// `batch` answers belong together.
    pub fn begin(j: *Judge, worth: []const f64, words: []const u32, batch: usize) void {
        j.loss = 0;
        j.kl = 0;
        j.words = 0;
        const each = j.way.each;
        const all: f64 = @floatFromInt(worth.len);
        for (0..worth.len / each) |g| {
            const own = worth[g * each ..][0..each];
            const count: f64 = @floatFromInt(each);
            var mean: f64 = 0;
            for (own) |x| mean += x / count;
            var spread: f64 = 0;
            for (own) |x| spread += (x - mean) * (x - mean);
            const by: f64 = if (j.way.loss == .dr_grpo) 1 else 1 / (@sqrt(spread / (count - 1)) + 1e-4);
            for (own, j.better[g * each ..][0..each]) |x, *o| o.* = (x - mean) * by;
        }
        const some = switch (j.way.loss) {
            .bnpo => @max(1, batch),
            else => worth.len,
        };
        const batches: f64 = @floatFromInt((worth.len + some - 1) / some);
        var first: usize = 0;
        while (first < worth.len) : (first += some) {
            const own = words[first..@min(worth.len, first + some)];
            var total: f64 = 0;
            for (own) |n| total += @floatFromInt(n);
            for (own, j.counts[first..][0..own.len]) |n, *o| o.* = switch (j.way.loss) {
                .default, .dapo, .bnpo => 1 / (batches * @max(1, total)),
                .grpo => 1 / (all * @as(f64, @floatFromInt(@max(1, n)))),
                .dr_grpo => 1 / (all * @as(f64, @floatFromInt(j.way.longest))),
            };
        }
    }
    fn weigh(raw: *anyopaque, line: *const model.Line, losses: []const f64, pulls: []f64) void {
        const j: *Judge = @ptrCast(@alignCast(raw));
        var at: usize = 0;
        for (line.segments, 0..) |g, i| {
            const better = j.better[j.rows[i]];
            const counts = j.counts[j.rows[i]];
            for (line.targets[g.start..g.end]) |t| if (t >= 0) {
                // The distance to the model at the start, guessed from this
                // word: r - log r - 1, r the start's chance over today's.
                const log = @min(20, losses[at] - j.before[at]);
                var far = std.math.expm1(log);
                var away = far - log;
                const cap = j.way.kl_cap;
                if (cap > 0 and far > cap) {
                    // From here on a straight line, or no slope at all.
                    const edge = std.math.log1p(cap);
                    away = cap - edge;
                    if (j.way.kl_cap_style == .bend) away += cap * (log - edge);
                    far = if (j.way.kl_cap_style == .bend) cap else 0;
                }
                pulls[at] = counts * (better + j.way.kl * far);
                j.loss += counts * (j.way.kl * away - better);
                j.kl += away;
                j.words += 1;
                at += 1;
            };
        }
    }
};

test "learning from rewards: advantages, what a word counts, the slope of the distance" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
    };
    defer S.memory.close();
    const targets = [_]i32{ -1, 1, 2, -1, -1, 4, 5, 6, -1, 3, -1, 2, 2, -1 };
    const line: model.Line = .{ .tokens = &.{}, .targets = &targets, .segments = &.{ .{ .start = 0, .end = 4 }, .{ .start = 4, .end = 9 }, .{ .start = 9, .end = 11 }, .{ .start = 11, .end = 14 } } };
    // In the line stand answers 2, 0, 3, 1, of 3, 2, 2 and 1 words.
    const words = [_]u32{ 3, 2, 2, 1 };
    const worth = [_]f64{ 1, 0, 2, 2 };
    for ([_]Loss{ .default, .grpo, .bnpo, .dr_grpo }, [_][4]f64{ @splat(1.0 / 8.0), .{ 1.0 / 12.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 4.0 }, .{ 0.1, 0.1, 1.0 / 6.0, 1.0 / 6.0 }, @splat(1.0 / 40.0) }) |loss, counts| {
        var j = try Judge.init(&S.memory, .{ .each = 2, .longest = 10, .kl = 0.3, .loss = loss }, 4, 20);
        j.begin(&worth, &words, 2);
        j.rows = &.{ 2, 0, 3, 1 };
        for (counts, j.counts) |x, y| try t.expectApproxEqAbs(x, y, 1e-12);
        // 1 and 0 lie half a point from their mean; two equal ones not at all.
        const best: f64 = if (loss == .dr_grpo) 0.5 else 0.5 / (@sqrt(0.5) + 1e-4);
        for ([_]f64{ best, -best, 0, 0 }, j.better) |x, y| try t.expectApproxEqAbs(x, y, 1e-12);

        var losses: [8]f64 = undefined;
        for (&losses, 0..) |*x, i| x.* = random.unit(3, i) * 2;
        @memcpy(j.before[0..8], &losses);
        var pulls: [8]f64 = undefined;
        Judge.weigh(&j, &line, &losses, &pulls);
        // Nothing has moved: only the rewards pull. Less loss for the good.
        try t.expect(j.kl == 0 and j.words == 8 and pulls[0] == 0);
        try t.expectApproxEqAbs(counts[0] * best, pulls[2], 1e-12);
        for (j.before[0..8], 0..) |*x, i| x.* = random.unit(4, i) * 2;
        Judge.weigh(&j, &line, &losses, &pulls);
        var room: [8]f64 = undefined;
        for (&losses, pulls, [_]f64{ 0, 0, best, best, best, 0, -best, -best }, [_]usize{ 2, 2, 0, 0, 0, 3, 1, 1 }) |*x, pull, better, row| {
            const was = x.*;
            var both: [2]f64 = undefined;
            for (&both, [_]f64{ 1e-5, -1e-5 }) |*o, h| {
                x.* = was + h;
                j.loss = 0;
                Judge.weigh(&j, &line, &losses, &room);
                o.* = j.loss;
            }
            x.* = was;
            try t.expectApproxEqAbs((both[0] - both[1]) / 2e-5 + better * counts[row], pull, 1e-8);
        }
        // With a limit the slope is still that of the loss, and no word pulls
        // more than it may.
        for ([_]CapStyle{ .bend, .cut }) |style| {
            j.way.kl_cap = 0.5;
            j.way.kl_cap_style = style;
            Judge.weigh(&j, &line, &losses, &pulls);
            for (&losses, pulls, j.before[0..8], [_]f64{ 0, 0, best, best, best, 0, -best, -best }, [_]usize{ 2, 2, 0, 0, 0, 3, 1, 1 }) |*x, pull, start, better, row| {
                const was = x.*;
                const own = pull / counts[row] - better;
                try t.expect(own <= 0.3 * 0.5 + 1e-12);
                if (was - start > @log(1.5) + 1e-4) try t.expectApproxEqAbs(@as(f64, if (style == .bend) 0.15 else 0), own, 1e-12);
                if (@abs(was - start - @log(1.5)) < 1e-4) continue;
                var both: [2]f64 = undefined;
                for (&both, [_]f64{ 1e-5, -1e-5 }) |*o, h| {
                    x.* = was + h;
                    j.loss = 0;
                    Judge.weigh(&j, &line, &losses, &room);
                    o.* = j.loss;
                }
                x.* = was;
                try t.expectApproxEqAbs((both[0] - both[1]) / 2e-5 + better * counts[row], pull, 1e-8);
            }
        }
    }
}
