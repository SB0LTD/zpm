//! Answers of diffusion models such as SDAR. They write a block of tokens at
//! once: every token of it is blank at first, each round gives a token for
//! every blank, and those the model is sure of stay. A block sees all that is
//! before it and all of itself. What stays is never changed again.
const std = @import("std");

/// Tokens of the largest block.
pub const most = 64;

pub const Way = struct {
    /// Tokens of a block, a power of two. The model's file does not say it;
    /// 0: what its name ends in, as "-b32", and else 4.
    length: usize = 0,
    /// At most this many rounds fill a block; 0: as many as it has tokens.
    rounds: usize = 0,
    /// Tokens with a larger probability than this stay, however many.
    sure: f32 = 0.85,

    /// How many tokens stay in a round at least.
    pub fn due(way: Way, round: usize) usize {
        return way.length / way.rounds + @intFromBool(round < way.length % way.rounds);
    }
};

/// The token for a blank of the models that are run here.
pub fn known(blank: []const u8) bool {
    return std.mem.eql(u8, blank, "<|MASK|>") or std.mem.eql(u8, blank, "<MASK>");
}
pub fn possible(length: usize) bool {
    return length >= 2 and length <= most and std.math.isPowerOfTwo(length);
}

/// The length that a model's name or path tells.
pub fn lengthIn(name: []const u8) ?usize {
    var at = name.len;
    while (at > 1) {
        at -= 1;
        if (name[at] != 'b' and name[at] != 'B' or std.ascii.isAlphanumeric(name[at - 1])) continue;
        const from = at + 1;
        var end = from;
        while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
        if (end < name.len and std.ascii.isAlphanumeric(name[end])) continue;
        const length = std.fmt.parseInt(usize, name[from..end], 10) catch continue;
        if (possible(length)) return length;
    }
    return null;
}

pub const Found = struct { token: u32 = 0, share: f32 = 0 };
/// The likeliest token and its probability; not a number when a score is none.
pub fn likeliest(scores: []const f32) Found {
    const best = std.mem.findMax(f32, scores);
    const top = scores[best];
    var sum: f32 = 0;
    // All that is left out is less than a thousandth, even of many tokens.
    for (scores) |x| if (!(x <= top - 20)) {
        sum += @exp(x - top);
    };
    return .{ .token = @intCast(best), .share = 1 / sum };
}

pub const Block = struct {
    cells: [most]u32 = undefined,
    filled: std.StaticBitSet(most) = .empty,
    /// Rounds done.
    round: usize = 0,

    /// Its first tokens may stand already.
    pub fn begin(b: *Block, given: []const u32) void {
        b.* = .{};
        for (given, 0..) |token, i| b.put(i, token);
    }
    fn put(b: *Block, i: usize, token: u32) void {
        b.cells[i] = token;
        b.filled.set(i);
    }
    pub fn has(b: *const Block, i: usize) bool {
        return b.filled.isSet(i);
    }
    /// The surest of what was found for the blanks stay.
    pub fn keep(b: *Block, found: []const Found, way: Way) void {
        const due = way.due(b.round);
        b.round += 1;
        var sure: usize = 0;
        for (found, 0..) |x, i| sure += @intFromBool(!b.has(i) and x.share > way.sure);
        if (sure >= due) {
            for (found, 0..) |x, i| if (!b.has(i) and x.share > way.sure) b.put(i, x.token);
            return;
        }
        for (0..due) |_| {
            var best: ?usize = null;
            for (found, 0..) |x, i| if (!b.has(i) and (best == null or x.share > found[best.?].share)) {
                best = i;
            };
            b.put(best orelse return, found[best.?].token);
        }
    }
};

/// `bytes` without those that are no whole character.
pub fn whole(bytes: []u8) []u8 {
    var n: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[at]) catch {
            at += 1;
            continue;
        };
        if (at + len > bytes.len or !std.unicode.utf8ValidateSlice(bytes[at..][0..len])) {
            at += 1;
            continue;
        }
        std.mem.copyForwards(u8, bytes[n..][0..len], bytes[at..][0..len]);
        n += len;
        at += len;
    }
    return bytes[0..n];
}

test "the length of a block in a name" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 32), lengthIn("SDAR-1.7B-Chat-b32"));
    try t.expectEqual(@as(?usize, 16), lengthIn("C:\\models\\SDAR-4B-Chat-b16-Q4_K_M.gguf"));
    try t.expectEqual(@as(?usize, 8), lengthIn("SDAR 1.7B Chat B8"));
    for ([_][]const u8{ "", "b", "SDAR-4B-Chat", "a-b3", "a-b128", "a-b32x", "ab32", "b16" }) |name| try t.expectEqual(@as(?usize, null), lengthIn(name));
}

test "the surest tokens of a block stay" {
    const t = std.testing;
    const way: Way = .{ .length = 4, .rounds = 3, .sure = 0.8 };
    var b: Block = .{};
    b.begin(&.{9});
    // Two are due and only one is sure: the best two stay.
    b.keep(&.{ .{}, .{ .token = 1, .share = 0.1 }, .{ .token = 2, .share = 0.9 }, .{ .token = 3, .share = 0.3 } }, way);
    try t.expect(b.has(0) and !b.has(1) and b.has(2) and b.has(3));
    try t.expectEqualSlices(u32, &.{ 9, 2, 3 }, &.{ b.cells[0], b.cells[2], b.cells[3] });
    b.keep(&.{ .{ .token = 7, .share = 1 }, .{ .token = 5, .share = 0.1 }, .{ .token = 7, .share = 1 }, .{ .token = 7, .share = 1 } }, way);
    try t.expectEqualSlices(u32, &.{ 9, 5, 2, 3 }, b.cells[0..4]);
    // All that are sure stay, also when fewer are due.
    b.begin(&.{});
    b.keep(&.{ .{ .token = 1, .share = 0.9 }, .{ .token = 2, .share = 0.9 }, .{ .token = 3, .share = 0.9 }, .{ .token = 4, .share = 0.5 } }, way);
    try t.expect(b.has(0) and b.has(1) and b.has(2) and !b.has(3) and b.round == 1);
}

test "the likeliest token" {
    const t = std.testing;
    const got = likeliest(&.{ 1, 2, 2 - @log(@as(f32, 3)), -1e30 });
    try t.expectEqual(@as(u32, 1), got.token);
    try t.expectApproxEqAbs(1 / (1 + @exp(@as(f32, -1)) + 1.0 / 3.0), got.share, 1e-6);
    try t.expect(!(likeliest(&.{ 1, std.math.nan(f32) }).share > 0));
}

test "only whole characters" {
    var bytes = "a\xffb\u{e9}\xc3 \xf0\x9f\x98c\xe2\x82".*;
    try std.testing.expectEqualStrings("ab\u{e9} c", whole(&bytes));
}
