//! Lets the model answer: several answers to each prompt, side by side, on
//! the processor's Model or the card's Engine. Which words are drawn hangs on
//! the key alone, not on how many answers are written at once.
const std = @import("std");
const model = @import("model.sig");
const random = @import("random.sig");
const rows = @import("rows.sig");
const Memory = @import("memory.sig").Memory;

pub const Ask = struct {
    prompts: []const []const u32,
    /// Answers to each.
    each: usize,
    /// One over the temperature.
    sharp: f64,
    key: u64,
    /// Words that can be drawn, from the first.
    words: usize,
    /// An answer is over after one of these.
    ends: []const u32,
};
pub const Answers = struct {
    /// Tokens of an answer at most.
    longest: usize = 0,
    /// At once.
    side: usize = 0,
    /// Of a line that is read.
    most: usize = 0,
    tokens: []u32 = &.{},
    counts: []u32 = &.{},
    room: rows.Room = undefined,
    begins: []u32 = &.{},
    places: []u32 = &.{},
    live: []u32 = &.{},
    runs: [][4]u32 = &.{},
    picks: []u32 = &.{},
    keys: []u64 = &.{},
    drawn: []u32 = &.{},

    pub fn init(memory: *Memory, all: usize, longest: usize, side: usize, most: usize) error{NotEnoughMemory}!Answers {
        return .{
            .longest = longest,
            .side = side,
            .most = most,
            .tokens = try memory.take(u32, all * longest),
            .counts = try memory.take(u32, all),
            .room = try .init(memory, most),
            .begins = try memory.take(u32, all),
            .places = try memory.take(u32, most),
            .live = try memory.take(u32, side),
            .runs = try memory.take([4]u32, side),
            .picks = try memory.take(u32, side),
            .keys = try memory.take(u64, side),
            .drawn = try memory.take(u32, side),
        };
    }
    pub fn of(a: *const Answers, i: usize) []const u32 {
        return a.tokens[i * a.longest ..][0..a.counts[i]];
    }
    /// Answers `i * each` on belong to prompt `i`.
    pub fn write(a: *Answers, engine: anytype, ask: *const Ask) !void {
        var first: usize = 0;
        while (first < ask.prompts.len) {
            // As many prompts as can be remembered with their answers.
            var end = first;
            var used: usize = 0;
            while (end < ask.prompts.len) : (end += 1) {
                const need = ask.prompts[end].len + ask.each * a.longest;
                if (end > first and (used + need > engine.places or (end + 1 - first) * ask.each > a.side)) break;
                a.begins[end] = @intCast(used);
                used += need;
            }
            std.debug.assert(used <= engine.places);
            try a.some(engine, ask, first, end);
            first = end;
        }
    }
    fn some(a: *Answers, engine: anytype, ask: *const Ask, first: usize, end: usize) !void {
        const line = &a.room;
        var live: usize = 0;
        var at = first;
        while (at < end) {
            const from = at;
            var n: usize = 0;
            var parts: usize = 0;
            while (at < end and parts < rows.most_joined and (parts == 0 or n + ask.prompts[at].len <= a.most)) : (at += 1) {
                const p = ask.prompts[at];
                line.segments[parts] = .{ .start = @intCast(n), .end = @intCast(n + p.len) };
                for (p, 0..) |t, k| {
                    line.tokens[n + k] = t;
                    a.places[n + k] = a.begins[at] + @as(u32, @intCast(k));
                }
                n += p.len;
                parts += 1;
            }
            try engine.read(&.{ .tokens = line.tokens[0..n], .segments = line.segments[0..parts], .targets = &.{} }, &.{ .places = a.places[0..n] });
            var count: usize = 0;
            for (from..at, line.segments[0..parts]) |p, g| for (0..ask.each) |i| {
                a.live[live + count] = @intCast(p * ask.each + i);
                a.picks[count] = g.end - 1;
                count += 1;
            };
            live = try a.draw(engine, ask, live, count, 0);
        }
        var n: usize = 1;
        while (live > 0) : (n += 1) {
            for (0..live) |i| {
                const which: usize = a.live[i];
                const prompt = which / ask.each;
                const size: u32 = @intCast(ask.prompts[prompt].len);
                const own = a.begins[prompt] + size + @as(u32, @intCast((which % ask.each) * a.longest));
                line.tokens[i] = a.tokens[which * a.longest + n - 1];
                line.segments[i] = .{ .start = @intCast(i), .end = @intCast(i + 1) };
                a.places[i] = own + @as(u32, @intCast(n - 1));
                a.runs[i] = .{ a.begins[prompt], size, own, @intCast(n) };
                a.picks[i] = @intCast(i);
            }
            try engine.read(&.{ .tokens = line.tokens[0..live], .segments = line.segments[0..live], .targets = &.{} }, &.{ .places = a.places[0..live], .runs = a.runs[0..live] });
            live = try a.draw(engine, ask, 0, live, n);
        }
    }
    /// The next word of `count` of the live answers, from `from` on; gives
    /// how many are live then.
    fn draw(a: *Answers, engine: anytype, ask: *const Ask, from: usize, count: usize, n: usize) !usize {
        for (a.live[from..][0..count], a.keys[0..count]) |which, *k| k.* = random.mix(random.mix(ask.key, which), n);
        try engine.draw(a.picks[0..count], a.keys[0..count], ask.sharp, ask.words, a.drawn[0..count]);
        var live = from;
        for (a.drawn[0..count], from..) |t, i| {
            const which = a.live[i];
            a.tokens[which * a.longest + n] = t;
            a.counts[which] = @intCast(n + 1);
            if (n + 1 == a.longest or std.mem.indexOfScalar(u32, ask.ends, t) != null) continue;
            a.live[live] = which;
            live += 1;
        }
        return live;
    }
};

const model_test = @import("model_test.sig");
/// Answers of a small model on `engine`. `m`, the processor's, reads the whole
/// text anew for each word; so many words may differ, where 16 bits decide.
pub fn check(memory: *Memory, engine: anytype, m: *model.Model(f32), out: *[42]u32, may_differ: usize) !void {
    const prompts = [_][]const u32{ model_test.tokens[0..5], model_test.tokens[5..6], model_test.tokens[6..13] };
    var a = try Answers.init(memory, 6, 6, 4, 24);
    const ask: Ask = .{ .prompts = &prompts, .each = 2, .sharp = 1.5, .key = 11, .words = m.shape.vocab - 3, .ends = &.{ 4, 9, 12, 20 } };
    try a.write(engine, &ask);
    var differ: usize = 0;
    out.* = @splat(0);
    for (0..6) |i| {
        const answer = a.of(i);
        out[i * 7] = @intCast(answer.len);
        @memcpy(out[i * 7 + 1 ..][0..answer.len], answer);
        const p = prompts[i / 2];
        var text: [24]u32 = undefined;
        @memcpy(text[0..p.len], p);
        @memcpy(text[p.len..][0..answer.len], answer);
        var places: [24]u32 = undefined;
        for (&places, 0..) |*x, k| x.* = @intCast(k);
        for (answer, 0..) |t, n| {
            const size = p.len + n;
            const segments = [1]model.Segment{.{ .start = 0, .end = @intCast(size) }};
            try m.read(&.{ .tokens = text[0..size], .segments = &segments, .targets = &.{} }, &.{ .places = places[0..size] });
            const pick = [1]u32{@intCast(size - 1)};
            const key = [1]u64{random.mix(random.mix(ask.key, i), n)};
            var one: [1]u32 = undefined;
            try m.draw(&pick, &key, ask.sharp, ask.words, &one);
            differ += @intFromBool(one[0] != t);
            try std.testing.expect(t < ask.words);
        }
        // It is over at its longest or with the sign for it.
        try std.testing.expect(answer.len == 6 or std.mem.indexOfScalar(u32, ask.ends, answer[answer.len - 1]) != null);
    }
    if (differ <= may_differ) return;
    std.debug.print("{d} words differ from those of the whole text\n", .{differ});
    return error.OtherWords;
}

test "answers: the same words as when the whole text is read anew, however many at once" {
    const S = struct {
        var b: model_test.Build(f32) = undefined;
    };
    var shape = model_test.base;
    shape.qk_norm = true;
    S.b = .{};
    try S.b.pool.start(3);
    defer S.b.pool.stop();
    defer S.b.memory.close();
    try S.b.make(.{ .shape = shape, .full = false, .adapter = true, .small = true });
    var first: [42]u32 = undefined;
    var second: [42]u32 = undefined;
    try S.b.m.remember(&S.b.memory, 19);
    try check(&S.b.memory, &S.b.m, &S.b.m, &first, 0);
    try S.b.m.remember(&S.b.memory, 100);
    try check(&S.b.memory, &S.b.m, &S.b.m, &second, 0);
    try std.testing.expectEqualSlices(u32, &first, &second);
}
