//! Calls of a model that addresses its messages, held to the tools: which
//! texts go through, that the mask says what the reading says, and that
//! random numbers in place of a model give calls that are whole.
const std = @import("std");
const protocol = @import("engine_protocol");
const Value = @import("train").json.Value;
const Storage = @import("model_export").Storage;
const form = @import("form.sig");
const talk = @import("talk.sig");
const Reader = @import("messages.sig").Reader;
const expect = std.testing.expect;

const pieces = [_][]const u8{
    " to", "=self", "=user", "=edit", "=no", "assistant", "<atem", ":function_calls", ">\n", "<atem:invoke name=\"", "\">\n", "\">", "parameter", " name=\"", "path", "pat", "line", "all", "</", "</atem:parameter>\n", "</atem:parameter>", ">\n</atem:invoke>\n", "atem:", "{\"", "[\"", "\"]", "[1, ", "2]", "true", "null", "low", "high", "low</", "-1", "12", "\n\n", "\\", "\"x", "\u{e9}", "a < b", "};",
};
const value_ends = 256 + 19;
const list_ends = 256 + 25;
const base = 256 + pieces.len;
const start = base;
const message = base + 1;
const over = base + 2;
const end = base + 3;
const all = base + 4;
const Vocabulary = struct {
    pub fn of(_: Vocabulary, id: u32, _: []u8) []const u8 {
        return if (id < base) S.texts[id] else "";
    }
};
const S = struct {
    var texts: [all][]const u8 = undefined;
    var one: [256]u8 = undefined;
    var room: [16 << 20]u8 align(16) = undefined;
    var table: form.Table = .{};
    var f: form.Form = .{};
    var t: talk.Talk = .{};
    var scores: [all]f32 = undefined;
    var reader: Reader = .{};
    var said: [16 << 10]u8 = undefined;
    var text: [1000]u8 = undefined;
};
const tools =
    \\[{"type":"function","function":{"name":"edit","parameters":{"type":"object","properties":{
    \\"path":{"type":"string","maxLength":12},"line":{"type":"integer","minimum":1,"maximum":99},"all":{"type":"boolean"},
    \\"level":{"type":["string","null"],"enum":["low","high",null]},"parts":{"type":"array","items":{"type":"string"},"minItems":1}},
    \\"required":["path","line"],"additionalProperties":false}}},
    \\{"type":"function","function":{"name":"now"}},{"type":"function","function":{"name":"note","parameters":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}}}]
;
fn prepare(only: []const u8, held: bool) !void {
    for (&S.one, 0..) |*c, i| {
        c.* = @intCast(i);
        S.texts[i] = S.one[i..][0..1];
    }
    @memcpy(S.texts[256..base], &pieces);
    for (S.texts[base..]) |*x| x.* = "";
    try expect(form.Table.bytesFor(&S.texts) <= S.room.len);
    var space: Storage = .init(&S.room);
    try S.table.init(&S.texts, &space);
    S.table.build(Vocabulary{});
    S.f.reset();
    try S.f.openToolsBut(tools, held, only);
    try expect(talk.wrong(&S.f) == null);
    S.t = .{ .table = &S.table, .form = &S.f, .marks = .{ .start = start, .message = message, .over = over, .ends = &.{end} } };
}
/// `|` begins a message, `~` ends its head, `$` ends it and `!` the answer.
fn tokenOf(c: u8) u32 {
    return switch (c) {
        '|' => start,
        '~' => message,
        '$' => over,
        '!' => end,
        else => c,
    };
}
/// How much of it goes through, a byte at a time.
fn through(said: []const u8) usize {
    return for (said, 0..) |c, i| {
        if (!S.t.take(tokenOf(c))) break i;
    } else said.len;
}
fn sameAsMask() !void {
    if (S.t.grip() == .free) return;
    @memset(&S.scores, 0);
    S.t.apply(&S.scores);
    for (S.scores, 0..) |x, id| try expect((x == 0) == S.t.fits(@intCast(id)));
}

const call = " to=edit~<atem:function_calls>\n<atem:invoke name=\"edit\">\n";
const tail = "</atem:invoke>\n</atem:function_calls>";
fn given(comptime name: []const u8, comptime value: []const u8) []const u8 {
    return "<atem:parameter name=\"" ++ name ++ "\">" ++ value ++ "</atem:parameter>\n";
}

test "talk: whole calls go through, and the mask says the same at every sign" {
    try prepare("", true);
    const whole = comptime " to=self~Hm <b> to=edit$|assistant" ++ call ++ given("line", "12") ++ given("level", "null") ++ given("path", "a \"<b>\"\n</") ++ given("parts", "[\"</b>\", \"x\"]") ++ given("all", "true") ++ tail ++
        "$|assistant to=now~<atem:function_calls>\n<atem:invoke name=\"now\">\n" ++ given("any", "{\"a\": 1}") ++ given("else", "free") ++ tail;
    S.t.must = true;
    S.t.begin();
    for (whole) |c| {
        try sameAsMask();
        try expect(!S.t.fits(end) or S.t.called or S.t.place.now.step == .done);
        try expect(S.t.take(tokenOf(c)));
    }
    try sameAsMask();
    try expect(S.t.fits(end) and S.t.fits(over) and !S.t.finished());
    // Another call may follow one, and nothing for the user.
    try expect(through("$") == 1 and S.t.fits(end) and through("|assistant to=u") == 14);
}

/// How much of each goes through; null: not all of it.
const cases = .{
    .{ " to=put", 4 },
    .{ " to=edi~", 7 },
    .{ " to=edit~\n", 9 },
    .{ " to=edit~<atem:function_calls>\n<atem:invoke name=\"now", 50 },
    .{ call ++ tail, call.len + 1 },
    .{ call ++ "<atem:parameter name=\"town\">", call.len + 22 },
    .{ call ++ "<atem:parameter name=\"pat\">", call.len + 25 },
    .{ call ++ given("line", "0"), null },
    .{ call ++ given("line", "100"), null },
    .{ call ++ given("line", "\"1\""), call.len + 28 },
    .{ call ++ given("line", ""), call.len + 28 },
    .{ call ++ given("path", "0123456789abc"), null },
    .{ call ++ given("level", "mid"), call.len + 29 },
    .{ call ++ given("level", "\"low\""), call.len + 29 },
    .{ call ++ given("level", "lo"), call.len + 31 },
    .{ call ++ given("parts", "[]"), call.len + 30 },
    .{ call ++ given("parts", "[1]"), call.len + 30 },
    .{ call ++ given("path", "a") ++ "<atem:parameter name=\"path", call.len + given("path", "a").len + 24 },
    .{ call ++ given("path", "a") ++ tail, call.len + given("path", "a").len + 1 },
    .{ call ++ given("path", "a") ++ given("line", "1") ++ tail ++ "\n", call.len + given("path", "a").len + given("line", "1").len + tail.len },
    .{ " to=self~a!", 10 },
    .{ " to=self~a|", 10 },
};
test "talk: what does not fit ends where it stops to fit" {
    try prepare("", true);
    inline for (cases) |c| {
        S.t.begin();
        errdefer std.debug.print("{s}\n", .{c[0]});
        const went = through(c[0]);
        if (@TypeOf(c[1]) == @TypeOf(null)) try expect(went < c[0].len - "</atem:parameter>\n".len + 1) else try expect(went == c[1]);
    }
}

test "talk: who may be written to" {
    try prepare("", true);
    // Free to answer.
    S.t.begin();
    try expect(through(" to=user~Hi {!") == 14);
    S.t.begin();
    try expect(through(" to=commentary~I look.$|assistant to=user~Hi!") == 45);
    // An answer in a form is no matter of this, but its place is.
    S.t.formed = true;
    S.t.begin();
    try expect(through(" to=commentary~a") == 16 and !S.t.fits(end) and through("$|assistant to=user~") == 20 and S.t.answering());
    S.t.formed = false;
    // A call must come, and no more thinking.
    S.t.must = true;
    S.t.thinks = false;
    inline for (.{ " to=u", " to=s", " to=c" }) |bad| {
        S.t.begin();
        try expect(through(bad) == 4);
    }
    // Of one tool, once.
    try prepare("note", true);
    S.t.must = true;
    S.t.once = true;
    S.t.begin();
    try expect(through(" to=now") == 6);
    S.t.begin();
    const note = comptime " to=note~<atem:function_calls>\n<atem:invoke name=\"note\">\n" ++ given("text", "x") ++ tail;
    try expect(through(note) == note.len and S.t.finished() and S.t.fits(end) and !S.t.fits(over));
    try std.testing.expectError(error.Refused, prepare("put", true));
}

test "talk: without forms only the names of the tools are held" {
    try prepare("", false);
    S.t.begin();
    const loose = comptime call ++ given("town", "5") ++ given("x-1", "{\"a\": [1]}") ++ tail;
    try expect(through(loose) == loose.len and S.t.fits(end));
    S.t.begin();
    const broken = comptime call ++ given("town", "{a");
    try expect(through(broken) == call.len + 29);
}

test "talk: guesses go as far as they fit" {
    try prepare("", true);
    S.t.begin();
    const tokens = [_]u32{ 256, 256 + 3, message, '<', 'a', 'x' };
    try expect(S.t.fitting(&tokens) == 5 and S.t.fitting(tokens[0..2]) == 2);
    S.t.formed = true;
    try expect(S.t.fitting(&.{ 256, 256 + 2, message, 'x' }) == 3);
}

test "talk: tools that can not be held to" {
    inline for (.{
        "[{\"name\":\"user\"}]",
        "[{\"name\":\"a b\"}]",
        "[{\"name\":\"a\",\"parameters\":{\"type\":\"object\",\"properties\":{\"x<y\":{}}}}]",
        "[{\"name\":\"a\",\"parameters\":{\"anyOf\":[{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}},{\"type\":\"object\",\"properties\":{\"y\":{\"type\":\"string\"}}}]}}]",
    }) |list| {
        S.f.reset();
        try S.f.openTools(list, true);
        try expect(talk.wrong(&S.f) != null);
    }
}

test "talk: random scores give whole calls with all that they must have" {
    try prepare("edit", true);
    S.t.must = true;
    S.t.once = true;
    S.t.thinks = false;
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..200) |_| {
        S.t.begin();
        S.reader.begin(true, .head, tools);
        var len: usize = 0;
        var out: [Reader.roomFor(64)]u8 = undefined;
        var count: usize = 0;
        while (!S.t.finished()) : (count += 1) {
            try expect(count < 3000);
            for (&S.scores) |*x| x.* = r.float(f32);
            // Values that go on for long are ended where they can be.
            if (count % 2 == 1) {
                S.scores[value_ends] = 3;
                S.scores[list_ends] = 2;
            }
            if (S.t.grip() != .free) S.t.apply(&S.scores);
            const token: u32 = @intCast(std.mem.findMax(f32, &S.scores));
            try expect(S.scores[token] != form.never and S.t.take(token));
            const kind: Reader.Token = if (token == message) .message else .text;
            const parts = try S.reader.push(kind, if (token < base) S.texts[token] else "", &out);
            try expect(parts.reasoning.len == 0);
            @memcpy(S.said[len..][0..parts.text.len], parts.text);
            len += parts.text.len;
        }
        const rest = (try S.reader.finish(&out)).text;
        try expect(rest.len == 0);
        const open = "<tool_call>{\"name\":\"edit\",\"arguments\":";
        const said = S.said[0..len];
        errdefer std.debug.print("{s}\n", .{said});
        try expect(std.mem.startsWith(u8, said, open) and std.mem.endsWith(u8, said, "}</tool_call>"));
        const raw = said[open.len .. len - "}</tool_call>".len];
        try expect(protocol.validObject(raw));
        const v = Value.parse(raw);
        const line = v.get("line").int().?;
        try expect(line >= 1 and line <= 99);
        const path = try v.get("path").text(&S.text);
        try expect(try std.unicode.utf8CountCodepoints(path) <= 12);
        const level = v.get("level");
        if (level.there()) try expect(level.is("low") or level.is("high") or std.mem.eql(u8, level.raw, "null"));
        const parts = v.get("parts");
        if (parts.there()) try expect(parts.isArray() and parts.raw.len > 2);
    }
}
