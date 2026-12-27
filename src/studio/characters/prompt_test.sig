const std = @import("std");
const testing = std.testing;
const card = @import("card.sig");
const lorebook = @import("lorebook.sig");
const prompt = @import("prompt.sig");
const macros = @import("macros.sig");

const S = struct {
    var mem: prompt.Storage(256 * 1024, 512, 64) = undefined;
    var out: [16 * 1024]u8 = undefined;
};

fn render(p: *const prompt.Prompt) []const u8 {
    var w: std.Io.Writer = .fixed(&S.out);
    for (p.messages) |m| w.print("[{s}] {s}\n", .{ @tagName(m.role), m.text }) catch unreachable;
    return w.buffered();
}

fn make(name: []const u8) !card.Card {
    var c: card.Card = .{};
    try c.set(.name, name);
    return c;
}

test "prompt: one character, everything in its place" {
    var noa = try make("Noa");
    try noa.set(.description, "{{char}} likes {{user}}.");
    try noa.set(.personality, "calm");
    try noa.set(.scenario, "A cafe.");
    try noa.set(.system_prompt, "{{original}} Be brief.");
    try noa.set(.post_history_instructions, "{{original}}Stay kind.");
    try noa.set(.mes_example, "<START>\n{{user}}: hi\n{{char}}: yo\n<START>");
    noa.setExtras(0.5, .{ .text = "Remember tea.", .depth = 1 });
    var entries = [_]lorebook.Entry{
        .{ .keys = &.{"tea"}, .content = "Tea is green.", .place = .before },
        .{ .keys = &.{"tea"}, .content = "Deep lore of {{char}}.", .place = .at_depth, .depth = 50, .role = .user },
        .{ .keys = &.{"rum"}, .content = "Not said." },
        .{ .constant = true, .content = "After.", .place = .after },
    };
    const history = [_]prompt.Turn{
        .{ .role = .assistant, .text = "Welcome." },
        .{ .role = .user, .text = "Some tea, {{char}}?" },
    };
    const in: prompt.Input = .{
        .cards = &.{&noa},
        .persona = .{ .name = "Dan", .about = "tall" },
        .history = &history,
        .books = &.{.{ .entries = &entries }},
        .author_note = .{ .text = "Slow scene.", .depth = 0 },
    };
    const p = try prompt.build(&in, S.mem.memory());
    try testing.expectEqualStrings(
        \\[system] Write Noa's next reply in a chat between Noa and Dan. Stay in character. Be brief.
        \\
        \\Tea is green.
        \\
        \\Dan: tall
        \\
        \\Noa: Noa likes Dan.
        \\
        \\Personality: calm
        \\
        \\Scenario: A cafe.
        \\
        \\After.
        \\
        \\Example of how to talk:
        \\Dan: hi
        \\Noa: yo
        \\[user] Deep lore of Noa.
        \\[assistant] Welcome.
        \\[system] Remember tea.
        \\[user] Some tea, {{char}}?
        \\[system] Slow scene.
        \\[system] Stay kind.
        \\
    , render(&p));
    try testing.expectEqual(@as(usize, 1), p.stopWords().len);
    try testing.expectEqualStrings("\nDan:", p.stopWords()[0]);
    try testing.expect(p.tokens > 50 and p.tokens < in.context - in.reply);
    var parts: std.EnumSet(prompt.Part) = .empty;
    for (p.pieces) |x| parts.insert(x.part);
    try testing.expectEqual(@typeInfo(prompt.Part).@"enum".field_names.len, parts.count());
}

test "prompt: a group, and too little room" {
    var a = try make("Anna");
    var b = try make("Bo");
    try a.set(.system_prompt, "Only when alone.");
    try b.set(.description, "Bo is here.");
    try a.set(.mes_example, "Example words " ** 20);
    var history: [40]prompt.Turn = undefined;
    for (&history, 0..) |*t, i| t.* = switch (i % 3) {
        0 => .{ .role = .user, .name = "Dan", .text = "A question of some length here" },
        1 => .{ .role = .assistant, .name = "Anna", .text = "Anna says a thing or two" },
        else => .{ .role = .assistant, .name = "Bo", .text = "Bo says a thing or two" },
    };
    var in: prompt.Input = .{ .cards = &.{ &a, &b }, .persona = .{ .name = "Dan" }, .history = &history, .context = 400, .reply = 100 };
    const p = try prompt.build(&in, S.mem.memory());
    try testing.expect(p.dropped_turns > 0 and p.dropped_examples and p.tokens <= 300);
    try testing.expect(std.mem.startsWith(u8, p.messages[0].text, "Write Anna's next reply in a group chat between Anna, Bo and Dan."));
    try testing.expect(std.mem.find(u8, p.messages[0].text, "Bo is here") == null);
    try testing.expectEqualStrings("Dan: A question of some length here", p.messages[p.messages.len - 1].text);
    for (p.messages[1..]) |m| try testing.expectEqual(std.mem.startsWith(u8, m.text, "Anna"), m.role == .assistant);
    try testing.expectEqual(@as(usize, 2), p.stopWords().len);
    in.context = 140;
    in.reply = 100;
    try testing.expectError(error.TooLong, prompt.build(&in, S.mem.memory()));
    in.speaker = 2;
    try testing.expectError(error.NoSpeaker, prompt.build(&in, S.mem.memory()));
}

test "prompt: greetings and cleaning" {
    var c = try make("Noa");
    try c.set(.first_mes, "Hello {{user}}");
    try c.setList(.alternate_greetings, &.{"Two"});
    try c.setList(.group_only_greetings, &.{"All"});
    const ctx: macros.Context = .{ .user = "Dan" };
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Hello Dan", (try prompt.greeting(&c, 0, false, &ctx, &buf)).?);
    try testing.expectEqualStrings("Two", (try prompt.greeting(&c, 1, false, &ctx, &buf)).?);
    try testing.expectEqualStrings("All", (try prompt.greeting(&c, 0, true, &ctx, &buf)).?);
    try testing.expect(try prompt.greeting(&c, 2, false, &ctx, &buf) == null);

    const T = struct { []const u8, prompt.Cleanup, []const u8 };
    for ([_]T{
        .{ " Noa: Noa: Hi.\nDan: me", .{}, "Hi." },
        .{ "One. Two *waves* and th", .{ .whole_sentences = true }, "One. Two *waves*" },
        .{ "One. \"Two", .{ .whole_sentences = true }, "One." },
        .{ "no stop", .{ .whole_sentences = true }, "no stop" },
        .{ "3.5 is it. And", .{ .whole_sentences = true }, "3.5 is it." },
        .{ "a\n\n\n\nb", .{ .blank_lines = true }, "a\n\nb" },
    }) |t| try testing.expectEqualStrings(t[2], try prompt.clean(t[0], "Noa", &.{"\nDan:"}, t[1], &buf));
}
