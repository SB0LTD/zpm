//! Guesses at the next tokens of an answer. The model reads them together
//! with the token before them, which takes little longer than reading that
//! one alone, and those that it would have written itself are won. An answer
//! is the same with and without guesses.
const std = @import("std");

/// Tokens that a small model guesses at once.
pub const most = 16;
/// And that are taken from the conversation itself, where a long passage is
/// written once more.
pub const reach = 63;

/// The tokens that came after the last place in the conversation where it
/// went as it goes now. Returns how many tokens were the same before it; 0:
/// there is no such place, and else `to` is full.
pub fn lookUp(tokens: []const u32, to: []u32) usize {
    const least = 3;
    const longest = 32;
    const n = tokens.len;
    if (n <= least or to.len == 0) return 0;
    var best: usize = 0;
    var from: usize = 0;
    var end = n - 1;
    while (end >= least) : (end -= 1) {
        var same: usize = 0;
        while (same < longest and same < end and tokens[end - 1 - same] == tokens[n - 1 - same]) same += 1;
        if (same < least or same <= best) continue;
        best = same;
        from = end;
        if (same == longest) break;
    }
    if (best == 0) return 0;
    // What repeats is guessed to go on repeating.
    for (to, 0..) |*t, i| t.* = if (from + i < n) tokens[from + i] else to[from + i - n];
    return best;
}

/// The likeliest token and its probability.
pub fn likeliest(scores: []const f32) struct { token: u32, share: f32 } {
    const best = std.mem.findMax(f32, scores);
    const most_score = scores[best];
    var sum: f32 = 0;
    // The rest adds next to nothing.
    for (scores) |x| if (x > most_score - 12) {
        sum += @exp(x - most_score);
    };
    return .{ .token = @intCast(best), .share = 1 / sum };
}

/// The likeliest tokens, the likeliest first, with their shares.
pub fn likely(scores: []const f32, tokens: []u32, shares: []f32) void {
    var n: usize = 0;
    var least = -std.math.inf(f32);
    for (scores, 0..) |x, i| if (x > least or n < tokens.len) {
        var k = @min(n, tokens.len - 1);
        while (k > 0 and x > shares[k - 1]) : (k -= 1) {
            shares[k] = shares[k - 1];
            tokens[k] = tokens[k - 1];
        }
        shares[k] = x;
        tokens[k] = @intCast(i);
        n = @min(n + 1, tokens.len);
        if (n == tokens.len) least = shares[n - 1];
    };
    const most_score = shares[0];
    var sum: f32 = 0;
    for (scores) |x| if (x > most_score - 12) {
        sum += @exp(x - most_score);
    };
    for (shares[0..n]) |*x| x.* = @exp(x.* - most_score) / sum;
}
test "the likeliest tokens in their order" {
    var tokens: [3]u32 = undefined;
    var shares: [3]f32 = undefined;
    likely(&.{ 0, @log(4.0), -20, @log(2.0), 0, @log(8.0) }, &tokens, &shares);
    try std.testing.expectEqualSlices(u32, &.{ 5, 1, 3 }, &tokens);
    try std.testing.expectApproxEqAbs(0.5, shares[0], 1e-5);
    try std.testing.expectApproxEqAbs(0.125, shares[2], 1e-5);
}

/// Kinds of guesses that come true about equally often: six of the look-up,
/// by how many tokens before the place were the same, and four of the small
/// model, by the share it gives its token.
const kinds = 10;
const looked_kinds = 6;
pub fn kindOfMatch(same: usize) u8 {
    return if (same < 4) 0 else if (same < 6) 1 else if (same < 9) 2 else if (same < 16) 3 else if (same < 32) 4 else 5;
}
pub fn kindOfShare(share: f32) u8 {
    return looked_kinds + @as(u8, if (share < 0.6) 0 else if (share < 0.8) 1 else if (share < 0.95) 2 else 3);
}

/// How often the guesses for one answer come true.
pub const Trust = struct {
    /// Taken for true until there is something to go by. Low for the look-up:
    /// what it would have said is held against each token anyway, so that it
    /// earns its trust without costing time.
    const first = [kinds]f32{ 0.15, 0.25, 0.4, 0.6, 0.8, 0.95, 0.4, 0.6, 0.8, 0.9 };
    const longest_rest = 256;
    /// When many answers share a pass: one more costs the drafter little, and
    /// what it says of a text changes from one paragraph to the next.
    const longest_shared_rest = 16;

    most: usize = 0,
    right: [kinds]f32 = @splat(0),
    tries: [kinds]f32 = @splat(0),
    /// What asking the small model has won of late, in passes of one token;
    /// how many tokens it rests when that is less than nothing.
    won: f32 = 0.2,
    pause: usize = 8,
    rest: usize = 0,
    /// How many of a drafter's guesses came true of late.
    drawn: f32 = 3,

    /// `before`: of another answer, to know the small model by.
    pub fn init(count: usize, before: *const Trust) Trust {
        var t: Trust = .{ .most = count, .won = before.won, .pause = before.pause, .drawn = before.drawn };
        t.rest = if (t.won < 0) t.pause else 0;
        for (looked_kinds..kinds) |k| {
            t.right[k] = before.right[k];
            t.tries[k] = before.tries[k];
        }
        return t;
    }
    /// The same where answers share their passes: the one before says how good
    /// the drafter is, not whether this text is one for it.
    pub fn initShared(count: usize, before: *const Trust) Trust {
        var t = init(count, before);
        const fresh: Trust = .{};
        t.won = fresh.won;
        t.pause = fresh.pause;
        t.rest = 0;
        return t;
    }
    pub fn chance(t: *const Trust, kind: u8) f32 {
        return (t.right[kind] + 2 * first[kind]) / (t.tries[kind] + 2);
    }
    pub fn learn(t: *Trust, kind: u8, right: bool) void {
        t.right[kind] = 0.95 * t.right[kind] + @as(f32, if (right) 1 else 0);
        t.tries[kind] = 0.95 * t.tries[kind] + 1;
    }
    /// Whether the small model is asked for the next token.
    pub fn asks(t: *Trust) bool {
        if (t.rest == 0) return true;
        t.rest -= 1;
        return false;
    }
    /// Asking it won so much, or lost it. `slow`: a pass is shared by many
    /// answers, so that a few losses are cheap, and a long rest is not.
    pub fn asked(t: *Trust, gain: f32, slow: bool) void {
        t.won += (gain - t.won) / @as(f32, if (slow) 24 else 4);
        if (gain > 0) t.pause = @max(8, t.pause / 2) else if (t.won < 0) {
            t.rest = t.pause;
            t.pause = @min(@as(usize, if (slow) longest_shared_rest else longest_rest), 2 * t.pause);
        }
    }
};

/// What a pass with so many tokens takes, measured at the start and on the
/// way, and with it which guesses pay.
pub const Cost = struct {
    pub const most_rows = 192;
    /// What guesses must bring for what they take: times are not exact.
    const margin = 1.15;

    /// Nanoseconds of a pass with one token, and of one of the small model.
    unit: f32 = 1,
    small: f32 = 0,
    /// Of a pass with so many tokens, in units: now, and at the start.
    of: [most_rows + 1]f32 = @splat(1),
    start: [most_rows + 1]f32 = @splat(1),
    /// For tests: every guess is made.
    always: bool = false,

    pub const Point = struct { rows: usize, ns: f32 };
    /// From some measurements, the first of them with one token.
    pub fn set(c: *Cost, points: []const Point) void {
        c.unit = @max(1, points[0].ns);
        c.start = @splat(points[points.len - 1].ns / c.unit);
        for (points[0 .. points.len - 1], points[1..]) |a, b| for (a.rows..b.rows) |n| {
            const part = @as(f32, @floatFromInt(n - a.rows)) / @as(f32, @floatFromInt(b.rows - a.rows));
            c.start[n] = (a.ns + (b.ns - a.ns) * part) / c.unit;
        };
        c.of = c.start;
    }
    /// A pass took so long. Those without guesses tell how fast the machine
    /// is now, the others what guesses cost. One that was held up by something
    /// else must not count for much.
    pub fn saw(c: *Cost, rows: usize, guesses: usize, ns: f32) void {
        if (guesses == 0) {
            c.unit += (std.math.clamp(ns / c.of[rows], c.unit / 1.5, c.unit * 1.5) - c.unit) / 8;
            // A count that is not used any more gets another chance.
            for (&c.of, c.start) |*now, then| now.* += (then - now.*) / 64;
        } else {
            const now = &c.of[rows];
            now.* += (std.math.clamp(ns / c.unit, now.* / 1.5, now.* * 1.5) - now.*) / 8;
        }
    }
    pub fn sawSmall(c: *Cost, ns: f32) void {
        c.small += (@min(ns, 1.5 * c.small) - c.small) / 8;
    }
    /// What `count` tokens more take.
    pub fn more(c: *const Cost, rows: usize, count: usize) f32 {
        return @max(0, c.of[@min(most_rows, rows + count)] - c.of[@min(most_rows, rows)]);
    }
    /// What one token won is worth when so many answers are written at once.
    pub fn worth(c: *const Cost, answers: usize) f32 {
        return c.of[answers] / @as(f32, @floatFromInt(answers));
    }
    /// How many of these guesses pay, each with its chance if those before it
    /// are right, in a pass that has `rows` tokens already.
    pub fn best(c: *const Cost, answers: usize, rows: usize, chances: []const f32) usize {
        if (c.always) return chances.len;
        var count: usize = 0;
        var most_won: f32 = 0.01;
        var all: f32 = 1;
        var right: f32 = 0;
        for (chances, 1..) |x, n| {
            all *= x;
            right += all;
            const won = right * c.worth(answers) / margin - c.more(rows, n);
            if (won > most_won) {
                most_won = won;
                count = n;
            }
        }
        return count;
    }
    /// Whether these guesses, which cost nothing to come by, win more for an
    /// answer than asking a drafter of whose guesses `drawn` come true. `asked`:
    /// what the drafter takes for one answer, in units.
    pub fn instead(c: *const Cost, answers: usize, chances: []const f32, drawn: f32, asked: f32) bool {
        const tried = @min(most, 2 * drawn + 1);
        const part = 1 / @as(f32, @floatFromInt(answers));
        const all_tried: usize = @intFromFloat(tried * @as(f32, @floatFromInt(answers)));
        const takes = c.more(answers, all_tried) * part + asked;
        // What time is worth where the drafter is asked.
        const worth_of = (1 + drawn) / (c.of[@min(most_rows, answers)] * part + takes);
        var won: f32 = 0;
        var chance: f32 = 1;
        var right: f32 = 0;
        for (chances, 1..) |x, n| {
            chance *= x;
            right += chance;
            won = @max(won, right - worth_of * c.more(answers, n * answers) * part);
        }
        return won > drawn - worth_of * takes;
    }
    /// How many guesses of each answer go into a pass, so that all answers
    /// together win the most tokens in its time: always the one that is most
    /// likely to be reached and right goes first, whoever it belongs to.
    /// `counts`: what there is of each, and then what is taken. `beside`: what
    /// the round takes besides, in units: prompts, and the drafter.
    pub fn choose(c: *const Cost, answers: usize, beside: f32, counts: []usize, chances: []const []const f32, room: usize) void {
        if (c.always) return fit(counts, chances, room);
        const most_answers = 64;
        var taken: [most_answers]usize = @splat(0);
        var next: [most_answers]f32 = undefined;
        for (counts, chances, next[0..counts.len]) |n, its, *x| x.* = if (n > 0) its[0] else 0;
        var won: f32 = @floatFromInt(answers);
        // (a longer pass is never taken for the shorter one)
        var time = c.of[@min(most_rows, answers)];
        var most_won = won / (time + beside);
        var kept = taken;
        for (1..@min(room, most_rows - @min(most_rows, answers)) + 1) |n| {
            const i = std.mem.findMax(f32, next[0..counts.len]);
            if (!(next[i] > 0)) break;
            won += next[i];
            taken[i] += 1;
            next[i] = if (taken[i] < counts[i]) next[i] * chances[i][taken[i]] else 0;
            time = @max(time, c.of[answers + n]);
            const rate = won / (time + beside);
            if (rate > most_won) {
                most_won = rate;
                kept = taken;
            }
        }
        @memcpy(counts, kept[0..counts.len]);
    }
    /// Takes guesses back until no more than `room` are left, always the one
    /// that is least likely to be reached and right.
    pub fn fit(counts: []usize, chances: []const []const f32, room: usize) void {
        var all: usize = 0;
        for (counts) |n| all += n;
        while (all > room) : (all -= 1) {
            var worst: ?usize = null;
            var least = std.math.inf(f32);
            for (counts, chances, 0..) |n, its, i| if (n > 0) {
                var chance: f32 = 1;
                for (its[0..n]) |x| chance *= x;
                if (chance < least) {
                    least = chance;
                    worst = i;
                }
            };
            counts[worst.?] -= 1;
        }
    }
    /// Whether it can pay to have the small model say one more, when those
    /// before it are right with this chance.
    pub fn another(c: *const Cost, answers: usize, rows: usize, count: usize, chance: f32) bool {
        return c.always or chance * c.worth(answers) / margin > c.small / c.unit + c.more(rows, count) / @as(f32, @floatFromInt(count));
    }
};

/// What a pass takes in which a drafter guesses for so many answers at once,
/// measured at the start and on the way.
pub const Passes = struct {
    const most_answers = Cost.most_rows;
    /// Nanoseconds.
    of: [most_answers + 1]f32 = @splat(0),

    /// From some measurements, the first of them for one answer. More answers
    /// than in the last take as many times longer.
    pub fn set(p: *Passes, points: []const Cost.Point) void {
        const last = points[points.len - 1];
        for (&p.of, 0..) |*to, n| to.* = last.ns * @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(last.rows));
        for (points[0 .. points.len - 1], points[1..]) |a, b| for (a.rows..b.rows) |n| {
            const part = @as(f32, @floatFromInt(n - a.rows)) / @as(f32, @floatFromInt(b.rows - a.rows));
            p.of[n] = a.ns + (b.ns - a.ns) * part;
        };
    }
    /// One that was held up by something else must not count for much.
    pub fn saw(p: *Passes, answers: usize, ns: f32) void {
        const now = &p.of[answers];
        now.* += (std.math.clamp(ns, now.* / 1.5, now.* * 1.5) - now.*) / 8;
    }
    /// The part of one answer.
    pub fn each(p: *const Passes, answers: usize) f32 {
        return p.of[answers] / @as(f32, @floatFromInt(@max(1, answers)));
    }
};
test "a pass for several answers costs each of them less" {
    const t = std.testing;
    var p: Passes = .{};
    p.set(&.{ .{ .rows = 1, .ns = 1000 }, .{ .rows = 2, .ns = 1200 }, .{ .rows = 8, .ns = 2400 } });
    try t.expectApproxEqAbs(1000, p.each(1), 1e-3);
    try t.expectApproxEqAbs(400, p.each(4), 1e-3);
    try t.expectApproxEqAbs(300, p.each(8), 1e-3);
    try t.expectApproxEqAbs(300, p.each(64), 1e-3);
    // One slow pass moves it little, many do.
    p.saw(8, 100_000);
    try t.expectApproxEqAbs(2550, p.of[8], 1e-2);
    for (0..100) |_| p.saw(8, 4000);
    try t.expectApproxEqAbs(4000, p.of[8], 1);
    // One answer finds it too dear where four together do not.
    var c: Cost = .{};
    c.set(&.{ .{ .rows = 1, .ns = 1000 }, .{ .rows = 64, .ns = 1010 } });
    p.set(&.{ .{ .rows = 1, .ns = 8000 }, .{ .rows = 4, .ns = 8000 } });
    c.small = p.each(1) / 8;
    try t.expect(!c.another(1, 1, 8, 0.95));
    c.small = p.each(4) / 32;
    try t.expect(c.another(1, 1, 8, 0.95));
}

test "guesses are chosen for all answers together" {
    const t = std.testing;
    var c: Cost = .{};
    // Up to 8 rows take alike, 9 to 64 a little longer.
    c.set(&.{ .{ .rows = 1, .ns = 1000 }, .{ .rows = 8, .ns = 1000 }, .{ .rows = 9, .ns = 1200 }, .{ .rows = 64, .ns = 1400 } });
    const sure: [7]f32 = @splat(0.8);
    const poor: [7]f32 = @splat(0.01);
    const all = [_][]const f32{ &sure, &sure, &sure, &sure, &sure, &sure, &sure, &poor };
    // One answer alone would not find the step to 9 rows worth it: they do.
    try t.expectEqual(0, c.best(8, 8, sure[0..1]));
    var counts: [8]usize = @splat(7);
    c.choose(8, 0, &counts, &all, 100);
    for (counts[0..7]) |n| try t.expect(n >= 4);
    try t.expect(counts[7] == 0);
    // No more than there is room for, and shared alike.
    counts = @splat(7);
    c.choose(8, 0, &counts, &all, 14);
    try t.expectEqualSlices(usize, &.{ 2, 2, 2, 2, 2, 2, 2, 0 }, &counts);
    // A pass that is long anyway has more of them.
    var few = [_]usize{7};
    c.set(&.{ .{ .rows = 1, .ns = 1000 }, .{ .rows = 8, .ns = 5000 } });
    c.choose(1, 0, &few, &.{&sure}, 100);
    const before = few[0];
    few = .{7};
    c.choose(1, 20, &few, &.{&sure}, 100);
    try t.expect(few[0] > before);
}

test "what the conversation says comes before the drafter when it wins more" {
    var c: Cost = .{};
    c.set(&.{ .{ .rows = 1, .ns = 1000 }, .{ .rows = 16, .ns = 1080 }, .{ .rows = 32, .ns = 1200 }, .{ .rows = 64, .ns = 1420 } });
    const copied: [63]f32 = @splat(0.98);
    const vague: [63]f32 = @splat(0.5);
    for ([_]usize{ 1, 4 }) |answers| {
        try std.testing.expect(c.instead(answers, &copied, 3, 0.17));
        try std.testing.expect(!c.instead(answers, &vague, 3, 0.17));
        // (a drafter that is hardly ever right)
        try std.testing.expect(c.instead(answers, &vague, 0.1, 0.17));
    }
}
test "guesses that have no room go, the least likely first" {
    const t = std.testing;
    var counts = [_]usize{ 3, 0, 2, 4 };
    const chances = [_][]const f32{ &.{ 0.9, 0.9, 0.2 }, &.{}, &.{ 0.5, 0.5 }, &.{ 1, 1, 1, 0.9 } };
    Cost.fit(&counts, &chances, 9);
    try t.expectEqualSlices(usize, &.{ 3, 0, 2, 4 }, &counts);
    Cost.fit(&counts, &chances, 6);
    try t.expectEqualSlices(usize, &.{ 2, 0, 0, 4 }, &counts);
    Cost.fit(&counts, &chances, 0);
    try t.expectEqualSlices(usize, &.{ 0, 0, 0, 0 }, &counts);
}

test "guesses come from the last place that went the same way" {
    var out: [4]u32 = undefined;
    const said = [_]u32{ 1, 2, 3, 4, 5, 6, 9, 2, 3, 4, 7, 8, 1, 2, 3, 4 };
    // The longer match wins over the later one.
    try std.testing.expectEqual(4, lookUp(&said, &out));
    try std.testing.expectEqualSlices(u32, &.{ 5, 6, 9, 2 }, &out);
    try std.testing.expectEqual(3, lookUp(said[1..], &out));
    try std.testing.expectEqualSlices(u32, &.{ 7, 8, 1, 2 }, &out);
    try std.testing.expectEqual(0, lookUp(said[0..6], &out));
    try std.testing.expectEqual(0, lookUp(said[0..2], &out));
    const same: [6]u32 = @splat(3);
    try std.testing.expectEqual(5, lookUp(&same, &out));
    try std.testing.expectEqualSlices(u32, &.{ 3, 3, 3, 3 }, &out);
}
test "trust follows what came true, and the small model rests when it loses" {
    var t: Trust = .init(8, &.{});
    const before = t.chance(1);
    for (0..10) |_| t.learn(1, true);
    try std.testing.expect(before < 0.3 and t.chance(1) > 0.8);
    for (0..40) |_| t.learn(1, false);
    try std.testing.expect(t.chance(1) < 0.2);
    try std.testing.expect(t.asks());
    for (0..4) |_| t.asked(-0.5, false);
    try std.testing.expect(!t.asks());
    // The next answer begins with the rest.
    var next: Trust = .init(8, &t);
    try std.testing.expect(!next.asks() and next.chance(1) == before);
    const got = likeliest(&.{ 0, 1, 1, -50 });
    try std.testing.expectEqual(1, got.token);
    try std.testing.expectApproxEqAbs(0.4223, got.share, 1e-3);
}
test "only guesses that pay are made" {
    var c: Cost = .{};
    c.set(&.{ .{ .rows = 1, .ns = 1000 }, .{ .rows = 2, .ns = 1400 }, .{ .rows = 9, .ns = 2100 } });
    try std.testing.expectApproxEqAbs(1.5, c.of[3], 1e-4);
    const sure: [8]f32 = @splat(0.9);
    const half: [8]f32 = @splat(0.4);
    try std.testing.expectEqual(8, c.best(1, 1, &sure));
    // One right in three passes does not pay for the first one's 0.4.
    try std.testing.expectEqual(0, c.best(1, 1, half[0..1]));
    try std.testing.expectEqual(0, c.best(1, 1, &.{ 0.3, 0.3, 0.3 }));
    // Guesses turn out to be dear: none is made until time has passed.
    for (0..40) |_| for (2..10) |n| c.saw(n, n - 1, 6000);
    try std.testing.expectEqual(0, c.best(1, 1, &sure));
    for (0..400) |_| c.saw(1, 0, 1000);
    try std.testing.expectEqual(8, c.best(1, 1, &sure));
    c.small = 200;
    try std.testing.expect(c.another(1, 1, 8, 0.9) and !c.another(1, 1, 8, 0.3));
}
