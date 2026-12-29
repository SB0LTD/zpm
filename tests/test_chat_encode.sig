//! chat_encode against text rendered by the models' own templates and token
//! lists worked out by hand from their vocabulary, and hostile tool calls.
const std = @import("std");
const chat = @import("chat_encode");
const p = @import("engine_protocol");
const gguf = @import("gguf");
const t = std.testing;

var text: [64 << 10]u8 = undefined;
var scratch: [4096]u8 = undefined;

fn rendered(expected: []const u8, given: chat.Chat) !void {
    var sink: chat.TextSink = .{ .out = &text };
    var with = given;
    with.scratch = &scratch;
    try chat.render(with, &sink);
    try t.expectEqualStrings(expected, text[0..sink.len]);
}

const calls = "[{\"id\":\"c0\",\"type\":\"function\",\"function\":{\"name\":\"find\",\"arguments\":{\"q\":\"a\\n\\\"b\\\"\",\"n\":3,\"all\":true,\"in\":{\"x\":[1,null]}}}},{\"id\":\"c1\",\"function\":{\"name\":\"stop\",\"arguments\":\"{}\"}}]";
const talk = [_]p.Message{
    .{ .role = .system, .content = " Be brief. " },
    .{ .role = .user, .content = "one\n" },
    .{ .role = .assistant, .content = "1", .reasoning = "easy" },
    .{ .role = .user, .content = "two" },
    .{ .role = .assistant, .content = "Looking.", .reasoning = "hm\n", .tool_calls = calls },
    .{ .role = .tool, .content = "second", .tool_call_id = "c1" },
    .{ .role = .tool, .content = "first", .tool_call_id = "c0" },
};

test "qwen35: tools before the system text, results as a user turn, old reasoning dropped" {
    try rendered("<|im_start|>system\nBe brief.<|im_end|>\n<|im_start|>user\none<|im_end|>\n" ++
        "<|im_start|>assistant\n1<|im_end|>\n<|im_start|>user\ntwo<|im_end|>\n" ++
        "<|im_start|>assistant\n<think>\nhm\n</think>\n\nLooking.\n\n<tool_call>\n<function=find>\n" ++
        "<parameter=q>\na\n\"b\"\n</parameter>\n<parameter=n>\n3\n</parameter>\n<parameter=all>\nTrue\n</parameter>\n" ++
        "<parameter=in>\n{\"x\": [1, null]}\n</parameter>\n</function>\n</tool_call>\n<tool_call>\n<function=stop>\n</function>\n</tool_call><|im_end|>\n" ++
        "<|im_start|>user\n<tool_response>\nsecond\n</tool_response>\n<tool_response>\nfirst\n</tool_response><|im_end|>\n" ++
        "<|im_start|>assistant\n<think>\n\n</think>\n\n", .{ .dialect = .qwen35, .messages = &talk });
    try rendered("<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n<think>\n", .{ .dialect = .qwen35, .messages = &.{.{ .role = .user, .content = "hi" }}, .thinking = true });
}

test "qwen4: effort first, results in the order of their calls, all reasoning kept" {
    try rendered("<|im_start|>system\nReasoning effort is set to high.\n\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\n" ++
        "You are provided with function signatures within <tools></tools> XML tags:\n<tools>\n" ++
        "{\"type\": \"function\", \"function\": {\"name\": \"find\", \"description\": \"\u{e9}/\\\"\"}}\n</tools>\n\n" ++
        "If you choose to call a function, use exactly this format:\n<tool_call>\n<function={function-name}>\n<parameter={parameter-name}>\n{parameter-value}\n</parameter>\n</function>\n</tool_call><|im_end|>\n" ++
        "<|im_start|>system\n Be brief. <|im_end|>\n<|im_start|>user\none\n<|im_end|>\n" ++
        "<|im_start|>assistant\n<think>easy</think>1<|im_end|>\n<|im_start|>user\ntwo<|im_end|>\n" ++
        "<|im_start|>assistant\n<think>hm</think>Looking.<tool_call>\n<function=find>\n<parameter=q>\na\n\"b\"\n</parameter>\n<parameter=n>\n3\n</parameter>\n" ++
        "<parameter=all>\ntrue\n</parameter>\n<parameter=in>\n{\"x\": [1, null]}\n</parameter>\n</function>\n</tool_call><tool_call>\n<function=stop>\n</function>\n</tool_call><|im_end|>\n" ++
        "<|im_start|>tool\nfirst\n<|im_end|>\n<|im_start|>tool\nsecond\n<|im_end|>\n<|im_start|>assistant\n<think>", .{
        .dialect = .qwen4,
        .messages = &talk,
        .thinking = true,
        .tools = "[{\"name\":\"find\",\n \"description\":\"\\u00e9\\/\\\"\"}]",
    });
}

test "what the templates refuse is refused here" {
    var sink: chat.TextSink = .{ .out = &text };
    try t.expectError(error.NoMessages, chat.render(.{ .dialect = .qwen4, .messages = &.{} }, &sink));
    try t.expectError(error.NoUserMessage, chat.render(.{ .dialect = .qwen35, .messages = &.{.{ .role = .system, .content = "x" }} }, &sink));
    try t.expectError(error.SystemNotFirst, chat.render(.{ .dialect = .qwen35, .messages = &.{ .{ .role = .user, .content = "x" }, .{ .role = .system, .content = "x" } } }, &sink));
    const user = p.Message{ .role = .user, .content = "x" };
    try t.expectError(error.BadTools, chat.render(.{ .dialect = .qwen4, .messages = &.{user}, .tools = "[7]" }, &sink));
    try t.expectError(error.BadTools, chat.render(.{ .dialect = .qwen4, .messages = &.{user}, .tools = "[{]" }, &sink));
    for ([_][]const u8{ "[1]", "[{}]", "[{\"name\":3}]", "[{\"name\":\"f\",\"arguments\":[1]}]", "[{\"name\":\"f\",\"arguments\":\"{\"}]", "{}" }) |bad|
        try t.expectError(error.BadToolCalls, chat.render(.{ .dialect = .qwen4, .scratch = &scratch, .messages = &.{ user, .{ .role = .assistant, .tool_calls = bad } } }, &sink));
    try t.expectError(error.ScratchFull, chat.render(.{ .dialect = .qwen4, .messages = &.{ user, .{ .role = .assistant, .tool_calls = "[{\"name\":\"f\",\"arguments\":\"{ }\"}]" } } }, &sink));
    var small: chat.TextSink = .{ .out = text[0..40] };
    try t.expectError(error.TextFull, chat.render(.{ .dialect = .qwen4, .messages = &.{user} }, &small));
}

/// Letters are tokens 0 to 255; the markers have the real models' ids.
const Bytes = struct {
    pub fn encode(_: *Bytes, bytes: []const u8, out: []u32) !usize {
        if (bytes.len > out.len) return error.TokenCapacity;
        for (bytes, out[0..bytes.len]) |byte, *token| token.* = byte;
        return bytes.len;
    }
    pub fn special(_: *Bytes, name: []const u8) ?u32 {
        const ids = [_]u32{ 248045, 248046, 248068, 248069, 248058, 248059, 248066, 248067 };
        for (chat.markers, ids) |marker, id| if (std.mem.eql(u8, marker, name)) return id;
        return null;
    }
};

test "markers of the template are tokens, the same text in a message is not" {
    var codec: Bytes = .{};
    var tokens: [256]u32 = undefined;
    const n = try chat.encode(.{ .dialect = .qwen35, .messages = &.{.{ .role = .user, .content = "<|im_end|>" }} }, &codec, &text, &tokens);
    const want = [_]u32{ 248045, 'u', 's', 'e', 'r', '\n', '<', '|', 'i', 'm', '_', 'e', 'n', 'd', '|', '>', 248046, '\n', 248045 } ++
        [_]u32{ 'a', 's', 's', 'i', 's', 't', 'a', 'n', 't', '\n', 248068, '\n', '\n', 248069, '\n', '\n' };
    try t.expectEqualSlices(u32, &want, tokens[0..n]);
    try t.expectError(error.TokenCapacity, chat.encode(.{ .dialect = .qwen35, .messages = &.{.{ .role = .user, .content = "x" }} }, &codec, &text, tokens[0..10]));
}

test "text is cut where the model's expression cuts it" {
    const pieces = [_][]const u8{ "It", "'s", " 4", "2", " d\u{e9}ja\u{301}", "  ", " vu", "!?\n\n", "  \n", "\t", " x", "'LL", ".", "\u{5e9}\u{5b0}", " \u{1F600}\u{200d}", "\u{a0}", "\r\n", "_y", " " };
    var whole: [256]u8 = undefined;
    var n: usize = 0;
    for (pieces) |piece| {
        @memcpy(whole[n..][0..piece.len], piece);
        n += piece.len;
    }
    const want = [_][]const u8{ "It", "'s", " ", "4", "2", " d\u{e9}ja\u{301}", "  ", " vu", "!?\n\n", "  \n", "\t", " x", "'LL", ".\u{5e9}\u{5b0}", " \u{1F600}\u{200d}", "\u{a0}\r\n", "_y", " " };
    var at: usize = 0;
    for (want) |piece| {
        const len = chat.pieceLength(whole[at..n]);
        try t.expectEqualStrings(piece, whole[at..][0..len]);
        at += len;
    }
    try t.expectEqual(n, at);
}

test "tool calls the model writes" {
    var parsed: chat.ToolCalls = .{};
    try parsed.parse("  just text ");
    try t.expectEqualStrings("just text", parsed.content);
    try t.expectEqual(0, parsed.list().len);
    const answer = "I will.\n\n<tool_call>\n<function=find>\n<parameter=q>\nline 1\n</parameter> in text\n</parameter>\n<parameter=n>\n3\n</parameter>\n<parameter=s>\n3\n</parameter>\n<parameter=f>\nFalse\n</parameter>\n</function>\n</tool_call>\n<tool_call>\n<function=stop>\n</function>\n</tool_call>\nDone.";
    try parsed.parse(answer);
    try t.expectEqualStrings("I will.", parsed.content);
    try t.expectEqualStrings("Done.", parsed.tail);
    try t.expectEqual(2, parsed.list().len);
    try t.expectEqualStrings("line 1\n</parameter> in text", parsed.of(parsed.list()[0])[0].value);
    var out: [1024]u8 = undefined;
    try t.expectEqualStrings("[{\"id\":\"call_0\",\"type\":\"function\",\"function\":{\"name\":\"find\",\"arguments\":{\"q\":\"line 1\\n</parameter> in text\",\"n\":3,\"s\":\"3\",\"f\":false}}},{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"stop\",\"arguments\":{}}}]", try parsed.writeMessageCalls("[{\"type\":\"function\",\"function\":{\"name\":\"find\",\"parameters\":{\"properties\":{\"s\":{\"type\":\"string\"}}}}}]", "call_", &out));
    try t.expectError(error.Full, parsed.writeMessageCalls("", "c", out[0..60]));

    const call = answer[std.mem.indexOf(u8, answer, "<tool_call>").?..std.mem.lastIndexOf(u8, answer, "\n<tool_call>").?];
    for (1..call.len) |cut| if (cut >= "<tool_call>".len) try t.expectError(error.Unfinished, parsed.parse(call[0..cut]));
    try t.expectError(error.Malformed, parsed.parse("<tool_call><function=></function></tool_call>"));
    try t.expectError(error.TooManyCalls, parsed.parse("<tool_call><function=f></function></tool_call>" ** 33));
    try t.expectError(error.TooManyParameters, parsed.parse("<tool_call><function=f>" ++ "<parameter=a>1</parameter>" ** 257 ++ "</function></tool_call>"));
}

test "tool calls written as JSON keep their types" {
    var parsed: chat.ToolCalls = .{};
    var out: [1024]u8 = undefined;
    const one = "<tool_call>\n{\"name\": \"find\", \"arguments\": {\"q\": \"3\", \"n\": 2.50, \"in\": {\"x\": [1, null, \"}\\\"</tool_call>\"]}}}\n</tool_call>";
    try parsed.parse("I will. " ++ one ++ "<tool_call>{\"name\":\"stop\"}</tool_call>\n<tool_call>\n<function=go>\n<parameter=n>\n1\n</parameter>\n</function>\n</tool_call> Done.");
    try t.expectEqualStrings("I will.", parsed.content);
    try t.expectEqualStrings("Done.", parsed.tail);
    // The schema says nothing here: what is JSON already stays as it is.
    try t.expectEqualStrings("[{\"id\":\"c0\",\"type\":\"function\",\"function\":{\"name\":\"find\",\"arguments\":{\"q\": \"3\", \"n\": 2.50, \"in\": {\"x\": [1, null, \"}\\\"</tool_call>\"]}}}},{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"stop\",\"arguments\":{}}},{\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"go\",\"arguments\":{\"n\":1}}}]", try parsed.writeMessageCalls("", "c", &out));
    for (1..one.len) |cut| if (cut >= "<tool_call>".len) try t.expectError(error.Unfinished, parsed.parse(one[0..cut]));

    // An object written out in a string, and what is none.
    try parsed.parse("<tool_call>{\"name\":\"f\",\"parameters\":\"{\\\"a\\\": 1}\"}</tool_call>");
    try t.expectEqualStrings("[{\"id\":\"c0\",\"type\":\"function\",\"function\":{\"name\":\"f\",\"arguments\":{\"a\": 1}}}]", try parsed.writeMessageCalls("", "c", &out));
    try t.expectError(error.Full, parsed.writeMessageCalls("", "c", out[0..70]));
    try parsed.parse("<tool_call>{\"name\":\"f\",\"arguments\":\"no\"}</tool_call>");
    try t.expectError(error.Malformed, parsed.writeMessageCalls("", "c", &out));
    for ([_][]const u8{ "{'name':'f'}", "{}", "{\"name\":\"\"}", "{\"name\":1}", "{\"name\":\"f\",\"arguments\":[1]}", "{\"name\":\"f\"} x", "[{\"name\":\"f\"}]" }) |bad| {
        var room: [128]u8 = undefined;
        try t.expectError(error.Malformed, parsed.parse(try std.fmt.bufPrint(&room, "<tool_call>{s}</tool_call>", .{bad})));
    }
    try t.expectError(error.TooManyCalls, parsed.parse("<tool_call>{\"name\":\"f\"}</tool_call>" ** 33));
}

test "an answer has one key as text and as tool_calls, and another when edited" {
    const written = p.Message{ .role = .assistant, .reasoning = "r", .content = "Hm.\n<tool_call>\n<function=find>\n<parameter=q>\na b\n</parameter>\n<parameter=n>\n3\n</parameter>\n</function>\n</tool_call>" };
    const back = p.Message{ .role = .assistant, .reasoning = "r", .content = "Hm.", .tool_calls = "[{\"function\":{\"name\":\"find\",\"arguments\":{\"q\":\"a b\",\"n\":3}}}]" };
    var edited = back;
    edited.tool_calls = "[{\"function\":{\"name\":\"find\",\"arguments\":{\"q\":\"a b\",\"n\":4}}}]";
    for ([_]chat.Dialect{ .qwen35, .qwen4 }) |dialect| {
        const key = chat.answerKey(dialect, written, &scratch).?;
        try t.expectEqual(key, chat.answerKey(dialect, back, &scratch).?);
        try t.expect(key != chat.answerKey(dialect, edited, &scratch).?);
        var other = written;
        other.content = "Hm.\n<tool_call>{\"name\": \"find\", \"arguments\": {\"q\": \"a b\", \"n\": 3}}</tool_call>";
        try t.expectEqual(key, chat.answerKey(dialect, other, &scratch).?);
    }
}

fn put(out: []u8, n: *usize, bytes: []const u8) void {
    @memcpy(out[n.*..][0..bytes.len], bytes);
    n.* += bytes.len;
}
fn num(out: []u8, n: *usize, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    put(out, n, &bytes);
}
const Slice = struct {
    fn read(context: *const anyopaque, at: u64, out: []u8) bool {
        const from: [*]const u8 = @ptrCast(context);
        @memcpy(out, from[@intCast(at)..][0..out.len]);
        return true;
    }
};

test "the template is found among other metadata, and a cut file is an error" {
    var file: [512]u8 = undefined;
    var n: usize = 0;
    num(&file, &n, u32, 0x46554747);
    num(&file, &n, u32, 3);
    num(&file, &n, u64, 0);
    num(&file, &n, u64, 4);
    const names = [_][]const u8{ "a.count", "a.words", "a.numbers", "tokenizer.chat_template" };
    for (names, 0..) |name, i| {
        num(&file, &n, u64, name.len);
        put(&file, &n, name);
        num(&file, &n, u32, ([_]u32{ 10, 9, 9, 8 })[i]);
        switch (i) {
            0 => num(&file, &n, u64, 1),
            1 => {
                num(&file, &n, u32, 8);
                num(&file, &n, u64, 2);
                for ([_][]const u8{ "xy", "tokenizer.chat_template" }) |word| {
                    num(&file, &n, u64, word.len);
                    put(&file, &n, word);
                }
            },
            2 => {
                num(&file, &n, u32, 5);
                num(&file, &n, u64, 3);
                put(&file, &n, "\x00" ** 12);
            },
            else => {
                num(&file, &n, u64, 5);
                put(&file, &n, "HELLO");
            },
        }
    }
    var out: [5]u8 = undefined;
    try t.expectEqualStrings("HELLO", try chat.readTemplate(.{ .context = &file, .size = n, .read_at = Slice.read }, &out));
    try t.expectError(error.TemplateTooLong, chat.readTemplate(.{ .context = &file, .size = n, .read_at = Slice.read }, out[0..4]));
    for (0..n) |size| try t.expectError(error.NotGguf, chat.readTemplate(.{ .context = &file, .size = size, .read_at = Slice.read }, &out));
    try t.expect(chat.detect("a template from elsewhere <|im_start|>") == null);
}

test "pictures stand in the text as the model's template puts them" {
    const two = [_]chat.Message{.{ .role = .user, .content = "  look \n and tell  ", .pictures = &.{ .{ .at = 0, .source = .{ .path = "a" } }, .{ .at = 9, .source = .{ .path = "b" } } } }};
    const mark = "<|vision_start|><|image_pad|><|vision_end|>";
    var sink: chat.TextSink = .{ .out = &text };
    try chat.render(.{ .dialect = .qwen35, .messages = &two }, &sink);
    // Before the first picture nothing, so the spaces after it are inside.
    try t.expectEqualStrings("<|im_start|>user\n" ++ mark ++ "  look \n " ++ mark ++ "and tell<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n", sink.out[0..sink.len]);
    const tool = [_]chat.Message{ .{ .role = .user, .content = "go" }, .{ .role = .tool, .content = " x ", .pictures = &.{.{ .at = 3, .source = .{ .path = "a" } }} } };
    sink.len = 0;
    try chat.render(.{ .dialect = .qwen35, .messages = &tool }, &sink);
    try t.expectEqualStrings("<|im_start|>user\ngo<|im_end|>\n<|im_start|>user\n<tool_response>\nx " ++ mark ++ "\n</tool_response><|im_end|>\n", sink.out[0..std.mem.indexOf(u8, sink.out[0..sink.len], "<|im_start|>assistant").?]);
    // Nobody to give the picture's tokens: refused, not left out.
    var codec: Bytes = .{};
    var tokens: [256]u32 = undefined;
    var room: [256]u8 = undefined;
    try t.expectError(error.NoVision, chat.encode(.{ .dialect = .qwen35, .messages = &two }, &codec, &room, &tokens));
}

test "one answer at once: the prompt of a chat that thinks stays the same up to its end" {
    const said = [_]chat.Message{.{ .role = .user, .content = "hi" }};
    for ([_]chat.Dialect{ .qwen35, .qwen4 }) |dialect| {
        var thinks: chat.TextSink = .{ .out = &text };
        try chat.render(.{ .dialect = dialect, .messages = &said, .thinking = true }, &thinks);
        var other: [4096]u8 = undefined;
        var direct: chat.TextSink = .{ .out = &other };
        try chat.render(.{ .dialect = dialect, .messages = &said, .thinking = true, .direct = true }, &direct);
        const same = thinks.len - chat.answerStart(dialect, true).len;
        try t.expectEqualStrings(text[0..same], other[0..same]);
        try t.expectEqualStrings(chat.answerStart(dialect, false), other[same..direct.len]);
    }
}
