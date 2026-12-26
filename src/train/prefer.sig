//! Learning from preferences: how much each word of an answer pulls, worked
//! out from how likely the model finds whole answers, now and before.
//!
//! DPO: Rafailov et al. 2023; its other losses: IPO, Azar et al. 2023, on the
//! mean of an answer's words, and the hinge of SLiC, Zhao et al. 2023.
//! ORPO: Hong et al. 2024. KTO: Ethayarajh et al. 2024; its loss without a
//! point of reference: D'Oosterlinck et al. 2024.
const std = @import("std");
const model = @import("model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

pub const Method = enum { dpo, orpo, kto };
pub const Way = struct {
    method: Method = .dpo,
    beta: f64 = 0.1,
    dpo: enum { sigmoid, ipo, hinge } = .sigmoid,
    kto: enum { kto, apo_zero_unpaired } = .kto,
    /// Weights of good and bad answers in KTO.
    good: f64 = 1,
    bad: f64 = 1,

    /// Compares with the model as it was.
    pub fn looksBack(w: *const Way) bool {
        return w.method != .orpo;
    }
    /// Needs to know how far the model has moved on answers to other prompts.
    pub fn measures(w: *const Way) bool {
        return w.method == .kto and w.kto == .kto;
    }
};
/// Sums over a step or an evaluation.
pub const Totals = struct {
    loss: f64 = 0,
    /// Pairs, or answers in KTO.
    count: u64 = 0,
    reward_good: f64 = 0,
    reward_bad: f64 = 0,
    good: u64 = 0,
    bad: u64 = 0,
    /// Pairs whose good answer has the higher reward.
    right: u64 = 0,
};

pub const Judge = struct {
    way: Way,
    /// Of each answer of the line: is it a good one?
    good: []bool,
    /// The sum of the losses of each answer's words, before.
    before: []f64,
    now: []f64,
    words: []f64,
    /// Room for the losses of a line.
    losses: []f64,
    /// KTO's point of reference.
    moved: f64 = 0,
    totals: Totals = .{},

    pub fn init(memory: *Memory, way: Way, answers: usize, most: usize) !Judge {
        return .{ .way = way, .good = try memory.take(bool, answers), .before = try memory.take(f64, answers), .now = try memory.take(f64, answers), .words = try memory.take(f64, answers), .losses = try memory.take(f64, most) };
    }
    pub fn learns(j: *Judge) model.Judge {
        return .{ .context = j, .weigh = weigh };
    }
    /// The sum of the losses of each answer, and how many words it has.
    pub fn sums(line: *const model.Line, losses: []const f64, out: []f64, words: ?[]f64) void {
        var at: usize = 0;
        for (line.segments, 0..) |g, i| {
            out[i] = 0;
            const from = at;
            for (line.targets[g.start..g.end]) |t| if (t >= 0) {
                out[i] += losses[at];
                at += 1;
            };
            if (words) |w| w[i] = @floatFromInt(at - from);
        }
    }
    pub fn weigh(raw: *anyopaque, line: *const model.Line, losses: []const f64, pulls: []f64) void {
        const j: *Judge = @ptrCast(@alignCast(raw));
        const n = line.segments.len;
        sums(line, losses, j.now, j.words);
        // From here `now` holds the pull on the sum of each answer.
        if (j.way.method == .kto) {
            for (0..n) |i| j.alone(i);
        } else for (0..n / 2) |i| j.pair(2 * i);
        var at: usize = 0;
        for (line.segments, j.now[0..n]) |g, x| for (line.targets[g.start..g.end]) |t| if (t >= 0) {
            pulls[at] = x;
            at += 1;
        };
    }
    fn pair(j: *Judge, i: usize) void {
        const now = j.now[i..][0..2];
        const before = j.before[i..][0..2];
        const words = j.words[i..][0..2];
        const beta = j.way.beta;
        const t = &j.totals;
        var reward: [2]f64 = undefined;
        if (j.way.method == .orpo) {
            // Of the mean probability of a word and the rest to 1.
            const mean = [2]f64{ @max(1e-6, now[0] / words[0]), @max(1e-6, now[1] / words[1]) };
            const rest = [2]f64{ -std.math.expm1(-mean[0]), -std.math.expm1(-mean[1]) };
            const odds = mean[1] - mean[0] + @log(rest[1]) - @log(rest[0]);
            t.loss += mean[0] + beta * soft(-odds);
            const pull = beta * half(-odds);
            now.* = .{ (1 + pull / rest[0]) / words[0], -pull / rest[1] / words[1] };
            for (&reward, mean) |*r, m| r.* = -beta * m;
        } else {
            for (&reward, now, before) |*r, x, y| r.* = beta * (y - x);
            const ahead = reward[0] - reward[1];
            switch (j.way.dpo) {
                .sigmoid => {
                    t.loss += soft(-ahead);
                    const pull = beta * half(-ahead);
                    now.* = .{ pull, -pull };
                },
                .hinge => {
                    t.loss += @max(0, 1 - ahead);
                    const pull = if (ahead < 1) beta else 0;
                    now.* = .{ pull, -pull };
                },
                .ipo => {
                    const off = (before[0] - now[0]) / words[0] - (before[1] - now[1]) / words[1] - 1 / (2 * beta);
                    t.loss += off * off;
                    now.* = .{ -2 * off / words[0], 2 * off / words[1] };
                },
            }
        }
        t.count += 1;
        t.good += 1;
        t.bad += 1;
        t.reward_good += reward[0];
        t.reward_bad += reward[1];
        t.right += @intFromBool(reward[0] > reward[1]);
    }
    fn alone(j: *Judge, i: usize) void {
        const good = j.good[i];
        const way: f64 = if (good) 1 else -1;
        const weight = if (good) j.way.good else j.way.bad;
        const beta = j.way.beta;
        const reward = j.before[i] - j.now[i];
        const t = &j.totals;
        if (j.way.kto == .kto) {
            const x = way * beta * (reward - j.moved);
            t.loss += weight * (1 - half(x));
            j.now[i] = weight * beta * way * half(x) * half(-x);
        } else {
            const x = way * beta * reward;
            t.loss += weight * soft(-x);
            j.now[i] = weight * beta * way * half(-x);
        }
        t.count += 1;
        if (good) {
            t.good += 1;
            t.reward_good += beta * reward;
        } else {
            t.bad += 1;
            t.reward_bad += beta * reward;
        }
    }
};
fn half(x: f64) f64 {
    return 1 / (1 + @exp(-x));
}
/// log(1 + e^x)
fn soft(x: f64) f64 {
    return @max(x, 0) + std.math.log1p(@exp(-@abs(x)));
}

test "preferences: every pull is the slope of its loss" {
    const S = struct {
        var memory: Memory = .{};
    };
    defer S.memory.close();
    const targets = [_]i32{ -1, 1, 2, -1, -1, 4, 5, 6, -1, 3, -1, 2, 2, -1 };
    const line: model.Line = .{ .tokens = &.{}, .targets = &targets, .segments = &.{ .{ .start = 0, .end = 4 }, .{ .start = 4, .end = 9 }, .{ .start = 9, .end = 11 }, .{ .start = 11, .end = 14 } } };
    const ways = [_]Way{ .{}, .{ .dpo = .ipo, .beta = 0.4 }, .{ .dpo = .hinge, .beta = 0.5 }, .{ .method = .orpo, .beta = 0.6 }, .{ .method = .kto, .beta = 0.7, .good = 2, .bad = 0.5 }, .{ .method = .kto, .kto = .apo_zero_unpaired, .beta = 0.7, .good = 2 } };
    for (ways) |way| {
        var j = try Judge.init(&S.memory, way, 4, 20);
        var losses: [8]f64 = undefined;
        for (&losses, 0..) |*x, i| x.* = random.unit(3, i) * 2;
        for (j.before, j.good, 0..) |*b, *g, i| {
            b.* = random.unit(4, i) * 4;
            g.* = i % 2 == 0;
        }
        j.moved = 0.2;
        var pulls: [8]f64 = undefined;
        var room: [8]f64 = undefined;
        Judge.weigh(&j, &line, &losses, &pulls);
        for (&losses, pulls) |*x, pull| {
            const was = x.*;
            var both: [2]f64 = undefined;
            for (&both, [_]f64{ 1e-5, -1e-5 }) |*o, h| {
                x.* = was + h;
                j.totals = .{};
                Judge.weigh(&j, &line, &losses, &room);
                o.* = j.totals.loss;
            }
            x.* = was;
            try std.testing.expectApproxEqAbs((both[0] - both[1]) / 2e-5, pull, 1e-7);
        }
        // Good answers become likelier.
        try std.testing.expect(pulls[0] > 0);
    }
}
