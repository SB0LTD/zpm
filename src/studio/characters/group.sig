//! Who answers in a group. The choice depends only on what is given, so the
//! same message tried again brings the same speakers.
const std = @import("std");
const know = @import("studio_knowledge");

pub const max_members = 16;

pub const Order = enum {
    /// Those who are named; else each by how talkative it is.
    natural,
    everyone,
    /// The next after the last speaker.
    one_at_a_time,
};

pub const Member = struct {
    name: []const u8,
    talkativeness: f32 = 0.5,
    muted: bool = false,
};

pub const Options = struct {
    order: Order = .natural,
    /// The last speaker may speak again at once.
    back_to_back: bool = false,
    seed: u64 = 0,
};

/// The members to answer `message`, in order. `last`: who spoke last.
/// Empty only when all are muted.
pub fn choose(members: []const Member, message: []const u8, last: ?usize, o: Options, out: *[max_members]u8) []const u8 {
    std.debug.assert(members.len <= max_members);
    var n: usize = 0;
    var can: usize = 0;
    for (members) |m| can += @intFromBool(!m.muted);
    if (can == 0) return out[0..0];
    // Alone it may always answer.
    const barred: ?usize = if (o.back_to_back or can == 1) null else last;
    switch (o.order) {
        .everyone => for (members, 0..) |m, i| if (!m.muted) {
            out[n] = @intCast(i);
            n += 1;
        },
        .one_at_a_time => {
            const from = if (last) |l| l + 1 else 0;
            for (0..members.len) |k| {
                const i = (from + k) % members.len;
                if (members[i].muted) continue;
                out[0] = @intCast(i);
                return out[0..1];
            }
        },
        .natural => {
            // In the order in which they are named. A name said aloud
            // counts even for the one who spoke last.
            var it = know.words.Tokens.init(message);
            while (it.next()) |t| for (members, 0..) |m, i| {
                if (m.muted or std.mem.findScalar(u8, out[0..n], @intCast(i)) != null) continue;
                if (isCalled(m.name, t.term)) {
                    out[n] = @intCast(i);
                    n += 1;
                }
            };
            const named = n;
            var r = std.Random.DefaultPrng.init(o.seed);
            const random = r.random();
            // A fair order for the draw.
            var order: [max_members]u8 = undefined;
            for (0..members.len) |i| order[i] = @intCast(i);
            random.shuffle(u8, order[0..members.len]);
            for (order[0..members.len]) |i| {
                const draw = random.float(f32);
                if (members[i].muted or i == barred or std.mem.findScalar(u8, out[0..n], i) != null) continue;
                if (draw >= members[i].talkativeness) continue;
                out[n] = i;
                n += 1;
                // After those who were named, one more at most.
                if (named > 0) break;
            }
            if (n == 0) {
                // Nobody felt like it: one is picked all the same.
                var sum: f32 = 0;
                for (members, 0..) |m, i| if (!m.muted and i != barred) {
                    sum += @max(m.talkativeness, 0.01);
                };
                var at = random.float(f32) * sum;
                for (members, 0..) |m, i| if (!m.muted and i != barred) {
                    out[0] = @intCast(i);
                    n = 1;
                    at -= @max(m.talkativeness, 0.01);
                    if (at < 0) break;
                };
            }
        },
    }
    return out[0..n];
}

/// Any word of a name calls it; words of one letter do not.
fn isCalled(name: []const u8, word: []const u8) bool {
    if (word.len < 2) return false;
    var it = know.words.Tokens.init(name);
    while (it.next()) |t| {
        if (t.derived) continue;
        const common = for ([_][]const u8{ "the", "of", "and", "von", "van", "de", "la" }) |c| {
            if (std.mem.eql(u8, c, t.term)) break true;
        } else false;
        if (!common and std.mem.eql(u8, t.term, word)) return true;
        // "to Dana" and "and Dana" are one word in Hebrew.
        if (know.words.isHebrew(t.term) and t.term.len >= 4) for (know.words.hebrew_prefixes) |p| {
            if (std.mem.startsWith(u8, word, p) and std.mem.eql(u8, word[p.len..], t.term)) return true;
        };
    }
    return false;
}

test "group: who answers" {
    const testing = std.testing;
    var out: [max_members]u8 = undefined;
    var m = [_]Member{ .{ .name = "Anna the Bold", .talkativeness = 0 }, .{ .name = "\u{5d3}\u{5e0}\u{5d4}", .talkativeness = 0 }, .{ .name = "Carl", .talkativeness = 0 } };
    try testing.expectEqualSlices(u8, &.{ 2, 0 }, choose(&m, "carl and ANNA, the answer?", null, .{}, &out));
    try testing.expectEqualSlices(u8, &.{1}, choose(&m, "\u{5d5}\u{5dc}\u{5d3}\u{5e0}\u{5d4}", null, .{}, &out));
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, choose(&m, "", null, .{ .order = .everyone }, &out));
    try testing.expectEqualSlices(u8, &.{0}, choose(&m, "", 2, .{ .order = .one_at_a_time }, &out));
    m[0].muted = true;
    try testing.expectEqualSlices(u8, &.{1}, choose(&m, "Anna", 2, .{ .order = .one_at_a_time }, &out));
    var counts: [3]u32 = @splat(0);
    m = .{ .{ .name = "A", .talkativeness = 1 }, .{ .name = "B", .talkativeness = 0.2 }, .{ .name = "C", .talkativeness = 0.2 } };
    for (0..2000) |seed| {
        var again: [max_members]u8 = undefined;
        const got = choose(&m, "hello", 1, .{ .seed = seed }, &out);
        try testing.expectEqualSlices(u8, got, choose(&m, "hello", 1, .{ .seed = seed }, &again));
        for (got) |i| counts[i] += 1;
    }
    try testing.expect(counts[0] == 2000 and counts[1] == 0 and counts[2] > 300 and counts[2] < 500);
    for (&m) |*x| x.muted = true;
    try testing.expectEqual(@as(usize, 0), choose(&m, "A", null, .{}, &out).len);
}
