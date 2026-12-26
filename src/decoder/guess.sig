//! Guesses at the next tokens of an answer. The model reads them together
//! with the token before them, which takes little longer than reading that
//! one alone, and those that it would have written itself are won. An answer
//! is the same with and without guesses.
const std = @import("std");

/// Tokens guessed at once.
pub const most = 16;

/// The tokens that came after the last place in the conversation where it
/// went as it goes now, or nothing.
pub fn lookUp(tokens: []const u32, to: []u32) usize {
    const least = 3;
    const longest = 16;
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
    return to.len;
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

/// How many guesses are worth it, from how the last ones went.
pub const Trust = struct {
    most: usize = 0,
    now: usize = 0,
    /// Times in a row that all were wrong, and tokens to go without guesses.
    wrong: u3 = 0,
    rest: usize = 0,

    pub fn init(count: usize) Trust {
        return .{ .most = count, .now = @min(count, 4) };
    }
    pub fn wanted(t: *Trust) usize {
        if (t.rest == 0) return t.now;
        t.rest -= 1;
        return 0;
    }
    pub fn learn(t: *Trust, made: usize, right: usize) void {
        if (made == 0) return;
        t.now = if (right == made) @min(t.most, 2 * @max(t.now, 1)) else @min(t.most, right + 1);
        t.wrong = if (right > 0) 0 else t.wrong +| 1;
        t.rest = if (right > 0) 0 else (@as(usize, 1) << t.wrong) - 1;
    }
};

test "guesses come from the last place that went the same way" {
    var out: [4]u32 = undefined;
    const said = [_]u32{ 1, 2, 3, 4, 5, 6, 9, 2, 3, 4, 7, 8, 1, 2, 3, 4 };
    // The longer match wins over the later one.
    try std.testing.expectEqual(4, lookUp(&said, &out));
    try std.testing.expectEqualSlices(u32, &.{ 5, 6, 9, 2 }, &out);
    try std.testing.expectEqual(4, lookUp(said[1..], &out));
    try std.testing.expectEqualSlices(u32, &.{ 7, 8, 1, 2 }, &out);
    try std.testing.expectEqual(0, lookUp(said[0..6], &out));
    try std.testing.expectEqual(0, lookUp(said[0..2], &out));
    const same: [6]u32 = @splat(3);
    try std.testing.expectEqual(4, lookUp(&same, &out));
    try std.testing.expectEqualSlices(u32, &.{ 3, 3, 3, 3 }, &out);
}
test "trust grows with right guesses and rests after wrong ones" {
    var t: Trust = .init(8);
    try std.testing.expectEqual(4, t.wanted());
    t.learn(4, 4);
    try std.testing.expectEqual(8, t.wanted());
    t.learn(8, 2);
    try std.testing.expectEqual(3, t.wanted());
    t.learn(3, 0);
    try std.testing.expectEqual(0, t.wanted());
    try std.testing.expectEqual(1, t.wanted());
    const got = likeliest(&.{ 0, 1, 1, -50 });
    try std.testing.expectEqual(1, got.token);
    try std.testing.expectApproxEqAbs(0.4223, got.share, 1e-3);
}
