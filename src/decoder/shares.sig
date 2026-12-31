//! How an engine that serves many shares its passes: which prompts are read
//! on in the next one, how much of each, and how much in all so that the
//! answers which are written meanwhile do not falter. Nothing but numbers.
const std = @import("std");

/// Tokens given at a time: what a block of attention takes at once.
pub const step = 64;
/// Prompts that wait, at most.
pub const most = 64;

/// A prompt with tokens left to read. Of one account the lowest `turn` goes
/// first.
pub const Want = struct { account: u64, turn: u64, left: usize };

/// What was read for each account that has something waiting.
pub const Ledger = struct {
    all: [most]Account = undefined,
    count: usize = 0,

    const Account = struct { key: u64, read: u64 };

    /// Divides `tokens` among the prompts, the parts to `given`: in turn to
    /// the account that got least so far. No more than `pieces` prompts get
    /// a part.
    pub fn give(l: *Ledger, wants: []const Want, tokens: usize, pieces: usize, given: []usize) void {
        std.debug.assert(wants.len <= most and wants.len == given.len);
        @memset(given, 0);
        l.meet(wants);
        var left = tokens;
        var used: usize = 0;
        while (left > 0) {
            var best: ?usize = null;
            for (wants, given, 0..) |want, so_far, i| {
                if (so_far == want.left or (so_far == 0 and used == pieces)) continue;
                const b = best orelse {
                    best = i;
                    continue;
                };
                const mine = l.of(want.account).read;
                const theirs = l.of(wants[b].account).read;
                if (if (mine != theirs and want.account != wants[b].account) mine < theirs else want.turn < wants[b].turn) best = i;
            }
            const i = best orelse return;
            const now = @min(@min(step, left), wants[i].left - given[i]);
            if (given[i] == 0) used += 1;
            given[i] += now;
            left -= now;
            l.of(wants[i].account).read += now;
        }
    }
    fn of(l: *Ledger, key: u64) *Account {
        return for (l.all[0..l.count]) |*x| {
            if (x.key == key) break x;
        } else unreachable;
    }
    /// Those with nothing left are forgotten, and a new one begins like the
    /// one that has got least: nobody saves up time by waiting.
    fn meet(l: *Ledger, wants: []const Want) void {
        var kept: usize = 0;
        for (l.all[0..l.count]) |x| {
            for (wants) |want| {
                if (want.account == x.key) break;
            } else continue;
            l.all[kept] = x;
            kept += 1;
        }
        l.count = kept;
        var least: u64 = std.math.maxInt(u64);
        for (l.all[0..kept]) |x| least = @min(least, x.read);
        if (kept == 0) least = 0;
        for (wants) |want| {
            for (l.all[0..l.count]) |x| {
                if (x.key == want.account) break;
            } else {
                l.all[l.count] = .{ .key = want.account, .read = least };
                l.count += 1;
            }
        }
    }
};

/// How many tokens of prompts a pass may have beside those of answers, so
/// that it takes no longer than was asked for. It follows what passes took.
pub const Pace = struct {
    /// Nanoseconds between two tokens of an answer.
    goal: f32,
    tokens: f32 = 4 * step,
    /// What a pass holds.
    most: usize,

    /// Without answers there is nobody to wait for a pass.
    pub fn now(p: *const Pace, writing: bool) usize {
        if (!writing) return p.most;
        const whole: usize = @intFromFloat(p.tokens);
        return @min(p.most, @max(step, whole / step * step));
    }
    /// A pass with answers and so many tokens of prompts took so long.
    pub fn saw(p: *Pace, read: usize, ns: f32) void {
        if (read == 0) return;
        const by = std.math.clamp(p.goal / @max(1, ns), 0.5, 1.25);
        // A pass that had less than it might says nothing about more.
        if (by > 1 and read + step <= p.now(true)) return;
        p.tokens = std.math.clamp(p.tokens * by, step, @as(f32, @floatFromInt(@max(step, p.most))));
    }
};

/// The rows from which on a pass is faster the second way, `points[i]` being
/// what `rows[i]` rows took each way: from there on it always was.
pub fn turning(rows: []const usize, points: []const [2]f32) usize {
    var from: usize = std.math.maxInt(usize);
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (points[i][1] >= points[i][0]) break;
        from = rows[i];
    }
    return from;
}

test "accounts get alike, and of one account the oldest goes first" {
    const t = std.testing;
    var l: Ledger = .{};
    var given: [4]usize = undefined;
    // One account with three prompts gets no more than one with a single.
    const wants = [_]Want{ .{ .account = 1, .turn = 3, .left = 10_000 }, .{ .account = 1, .turn = 1, .left = 10_000 }, .{ .account = 1, .turn = 2, .left = 10_000 }, .{ .account = 2, .turn = 4, .left = 10_000 } };
    l.give(&wants, 512, 16, &given);
    try t.expectEqualSlices(usize, &.{ 0, 256, 0, 256 }, &given);
    // What was left over in one pass is made good in the next.
    l = .{};
    var sums: [2]usize = .{ 0, 0 };
    for (0..7) |_| {
        l.give(&wants, 64, 16, &given);
        sums[0] += given[0] + given[1] + given[2];
        sums[1] += given[3];
    }
    try t.expectEqual(7 * 64, sums[0] + sums[1]);
    try t.expect(@max(sums[0], sums[1]) - @min(sums[0], sums[1]) <= step);
    // All of it is given while somebody can take it, and never too much.
    const few = [_]Want{ .{ .account = 1, .turn = 1, .left = 10 }, .{ .account = 2, .turn = 2, .left = 100 }, .{ .account = 3, .turn = 3, .left = 1000 } };
    l = .{};
    l.give(&few, 512, 16, given[0..3]);
    try t.expectEqualSlices(usize, &.{ 10, 100, 402 }, given[0..3]);
    l.give(&few, 5000, 16, given[0..3]);
    try t.expectEqualSlices(usize, &.{ 10, 100, 1000 }, given[0..3]);
    l = .{};
    l.give(&few, 512, 2, given[0..3]);
    try t.expectEqualSlices(usize, &.{ 10, 100, 0 }, given[0..3]);
}
test "who comes later does not make good for the time before" {
    const t = std.testing;
    var l: Ledger = .{};
    var given: [2]usize = undefined;
    const first = [_]Want{.{ .account = 1, .turn = 1, .left = 1 << 20 }};
    for (0..100) |_| l.give(&first, 512, 16, given[0..1]);
    const both = [_]Want{ first[0], .{ .account = 2, .turn = 2, .left = 1 << 20 } };
    l.give(&both, 512, 16, &given);
    try t.expectEqualSlices(usize, &.{ 256, 256 }, &given);
}
test "the share of prompts follows what passes take" {
    const t = std.testing;
    var p: Pace = .{ .goal = 40e6, .most = 512 };
    try t.expectEqual(512, p.now(false));
    // 10 ms for the answers and 0.2 ms for each token of a prompt: 150 fit.
    for (0..60) |_| {
        const read = p.now(true);
        p.saw(read, 10e6 + 0.2e6 * @as(f32, @floatFromInt(read)));
    }
    try t.expect(p.now(true) >= 64 and p.now(true) <= 192);
    // Prompts go on, however slow the card is.
    for (0..20) |_| p.saw(p.now(true), 1e9);
    try t.expectEqual(step, p.now(true));
    for (0..60) |_| p.saw(p.now(true), 1e6);
    try t.expectEqual(512, p.now(true));
    // Small pieces were fast because they were small.
    p.tokens = 128;
    for (0..60) |_| p.saw(10, 1e6);
    try t.expectEqual(128, p.now(true));
}
test "the faster way is taken from where it stays faster" {
    const t = std.testing;
    const rows = [_]usize{ 1, 2, 4, 8 };
    try t.expectEqual(4, turning(&rows, &.{ .{ 10, 15 }, .{ 12, 15 }, .{ 20, 16 }, .{ 40, 17 } }));
    try t.expectEqual(8, turning(&rows, &.{ .{ 10, 9 }, .{ 12, 9 }, .{ 15, 16 }, .{ 40, 17 } }));
    try t.expectEqual(1, turning(&rows, &.{ .{ 10, 9 }, .{ 12, 9 }, .{ 17, 16 }, .{ 40, 17 } }));
    try t.expectEqual(std.math.maxInt(usize), turning(&rows, &.{ .{ 1, 2 }, .{ 1, 2 }, .{ 1, 2 }, .{ 1, 2 } }));
}
