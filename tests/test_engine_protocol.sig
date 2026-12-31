//! engine_protocol: round trips, hostile and truncated lines, characters and
//! markers split at every byte, and stop strings.
const std = @import("std");
const p = @import("engine_protocol");
const t = std.testing;

var store: p.RequestStore = undefined;
var line_buffer: [p.max_line + 1]u8 = undefined;

fn refused(expected: anyerror, line: []const u8) !void {
    try t.expectError(expected, p.decodeRequest(line, &store));
}

test "a generate request survives the trip with every field" {
    const messages = [_]p.Message{
        .{ .role = .system, .content = "Be brief.\n\"Quotes\" and \\ and \u{1F600}\x01" },
        .{ .role = .user, .content = "" },
        .{ .role = .assistant, .content = "ok", .reasoning = "think", .tool_calls = "[{\"id\":\"a\",\n\"function\":{\"name\":\"f\",\"arguments\":{}}}]" },
        .{ .role = .tool, .content = "42", .tool_call_id = "a" },
    };
    const line = try p.writeRequest(&line_buffer, .{ .generate = .{
        .id = std.math.maxInt(u64),
        .messages = &messages,
        .max_tokens = 77,
        .sampling = .{ .temperature = 0.7, .top_p = 0.95, .top_k = 40, .min_p = 0.05, .repeat_penalty = 1.1, .presence_penalty = 1.5, .seed = std.math.maxInt(u64) },
        .thinking = true,
        .thinking_budget = 500,
        .stop = &.{ "\n\n", "END" },
        .tools = "[{\"name\":\"f\"}]",
    } });
    try t.expectEqual(line.len - 1, std.mem.indexOfScalar(u8, line, '\n').?);
    const g = (try p.decodeRequest(line[0 .. line.len - 1], &store)).generate;
    try t.expectEqual(std.math.maxInt(u64), g.id);
    try t.expectEqual(messages.len, g.messages.len);
    for (messages, g.messages) |a, b| {
        try t.expectEqual(a.role, b.role);
        try t.expectEqualStrings(a.content, b.content);
        try t.expectEqualDeep(a.reasoning, b.reasoning);
        try t.expectEqualStrings(a.tool_call_id, b.tool_call_id);
    }
    try t.expectEqualStrings("[{\"id\":\"a\", \"function\":{\"name\":\"f\",\"arguments\":{}}}]", g.messages[2].tool_calls);
    try t.expectEqual(77, g.max_tokens);
    try t.expectEqual(p.Sampling{ .temperature = 0.7, .top_p = 0.95, .top_k = 40, .min_p = 0.05, .repeat_penalty = 1.1, .presence_penalty = 1.5, .seed = std.math.maxInt(u64) }, g.sampling);
    try t.expect(g.thinking);
    try t.expectEqual(500, g.thinking_budget.?);
    try t.expectEqualStrings("\n\n", g.stop[0]);
    try t.expectEqualStrings("END", g.stop[1]);
    try t.expectEqualStrings("[{\"name\":\"f\"}]", g.tools);
}

test "the fields of thinking and presence are optional and checked" {
    const start = "{\"op\":\"generate\",\"id\":1,\"messages\":[]";
    // A request of an app that knows neither, and one that gives no number.
    for ([_][]const u8{ start ++ "}", start ++ ",\"thinking_budget\":null}" }) |line|
        try t.expectEqual(null, (try p.decodeRequest(line, &store)).generate.thinking_budget);
    try t.expectEqual(0, (try p.decodeRequest(start ++ ",\"thinking_budget\":0}", &store)).generate.thinking_budget.?);
    for ([_][]const u8{ "-1", "1.5", "true", "\"9\"" }) |bad| {
        var line: [128]u8 = undefined;
        try refused(error.BadField, try std.fmt.bufPrint(&line, "{s},\"thinking_budget\":{s}}}", .{ start, bad }));
    }
    // An engine that knows neither sees nothing new.
    const plain = try p.writeRequest(&line_buffer, .{ .generate = .{ .id = 1, .messages = &.{}, .thinking = true } });
    try t.expect(std.mem.indexOf(u8, plain, "budget") == null and std.mem.indexOf(u8, plain, "presence") == null);
    try t.expect((p.Sampling{ .presence_penalty = 2.5 }).problem() != null);
    try t.expect((p.Sampling{ .presence_penalty = std.math.nan(f32) }).problem() != null);
    try t.expect(!(p.Sampling{ .presence_penalty = 1.5 }).greedy());
    var text: [64]u8 = undefined;
    const ready = (try p.decodeEvent("{\"ev\":\"ready\",\"model\":\"m\",\"context\":1,\"load_ms\":1,\"features\":[\"thinking_budget\",\"new\"]}", &text)).ready;
    try t.expect(ready.features.thinking_budget and !ready.features.presence_penalty and !ready.features.thinking);
    const line = try p.writeEvent(&line_buffer, .{ .ready = ready });
    try t.expectEqualDeep(ready.features, (try p.decodeEvent(line[0 .. line.len - 1], &text)).ready.features);
}

test "cancel, quit, missing fields and unknown fields" {
    try t.expectEqual(9, (try p.decodeRequest("{\"op\":\"cancel\",\"id\":9}", &store)).cancel);
    try t.expectEqual(p.Request.quit, try p.decodeRequest(" { \"op\" : \"quit\" } ", &store));
    const g = (try p.decodeRequest("{\"id\":1,\"new\":{\"op\":[1,{}]},\"messages\":[{\"x\":[],\"role\":\"user\",\"content\":null}],\"op\":\"generate\",\"tools\":[],\"stop\":null}", &store)).generate;
    try t.expectEqual(p.Sampling{}, g.sampling);
    try t.expect(!g.thinking and g.max_tokens == 0 and g.tools.len == 0 and g.stop.len == 0);
    var out: [64]u8 = undefined;
    try t.expectEqualStrings("{\"op\":\"quit\"}\n", try p.writeRequest(&out, .quit));
    try t.expectEqualStrings("{\"op\":\"cancel\",\"id\":3}\n", try p.writeRequest(&out, .{ .cancel = 3 }));
}

test "hostile requests are refused, and keep the id when they had one" {
    try refused(error.Malformed, "");
    try refused(error.Malformed, "[]");
    try refused(error.Malformed, "nonsense");
    try refused(error.Malformed, "{\"op\":\"quit\"}{}");
    try refused(error.Malformed, "{\"op\" \"quit\"}");
    try refused(error.Malformed, "{\"op\":\"quit\",}");
    try refused(error.Malformed, "{\"op\":\"qu\nit\"}");
    try refused(error.Malformed, "{\"op\":\"quit\",\"a\":\"\xff\"}");
    try refused(error.Malformed, "{\"op\":\"quit\",\"a\":01}");
    try refused(error.Malformed, "{\"op\":\"quit\",\"a\":\"\\x\"}");
    try refused(error.MissingField, "{}");
    try refused(error.UnknownOperation, "{\"op\":\"launch\"}");
    try refused(error.UnknownOperation, "{\"op\":7}");
    try refused(error.MissingField, "{\"op\":\"cancel\"}");
    try refused(error.MissingField, "{\"op\":\"cancel\",\"id\":-1}");
    try refused(error.MissingField, "{\"op\":\"generate\",\"id\":1}");
    try refused(error.BadField, "{\"op\":\"generate\",\"messages\":[{\"role\":\"root\"}],\"id\":4}");
    try t.expectEqual(4, store.id.?);
    try refused(error.MissingField, "{\"op\":\"generate\",\"id\":1,\"messages\":[{\"content\":\"x\"}]}");
    try refused(error.BadField, "{\"op\":\"generate\",\"id\":1,\"messages\":[7]}");
    try refused(error.BadField, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"top_k\":-1}");
    try refused(error.BadField, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"temperature\":1e99}");
    try refused(error.BadField, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"temperature\":\"hot\"}");
    try refused(error.BadField, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"thinking\":1}");
    try refused(error.BadField, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"max_tokens\":4294967296}");
    try refused(error.BadField, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"stop\":[\"\"]}");
    try refused(error.StopTooLong, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"stop\":[\"" ++ "x" ** 257 ++ "\"]}");
    try refused(error.TooManyStops, "{\"op\":\"generate\",\"id\":1,\"messages\":[],\"stop\":[" ++ "\"x\"," ** 16 ++ "\"x\"]}");
    try refused(error.Malformed, "{\"op\":\"generate\",\"id\":1,\"messages\":[{\"role\":\"user\",\"content\":\"\\ud800\"}]}");
    try refused(error.Malformed, "{\"op\":" ++ "[" ** 200);
    try refused(error.Malformed, "{\"op\":" ++ "[" ** 64 ++ "]" ** 64 ++ "}");
    // More messages than there is room for, in a line that is short enough.
    @memcpy(line_buffer[0..37], "{\"op\":\"generate\",\"id\":1,\"messages\":[ ");
    var n: usize = 37;
    for (0..p.max_messages + 1) |i| {
        const item = if (i == 0) "{\"role\":\"user\"}" else ",{\"role\":\"user\"}";
        @memcpy(line_buffer[n..][0..item.len], item);
        n += item.len;
    }
    @memcpy(line_buffer[n..][0..2], "]}");
    try refused(error.TooManyMessages, line_buffer[0 .. n + 2]);
    @memset(&line_buffer, ' ');
    try refused(error.LineTooLong, &line_buffer);
}

test "no cut of a valid line is accepted, and no changed byte is a crash" {
    const line = "{\"op\":\"generate\",\"id\":12,\"messages\":[{\"role\":\"user\",\"content\":\"h\\u00e9\\ud83d\\ude00 \\\"x\\\"\",\"tool_calls\":[{\"a\":[1.5e3]}]}],\"temperature\":0.5,\"stop\":[\"a\"],\"thinking\":true}";
    _ = try p.decodeRequest(line, &store);
    for (0..line.len) |n| try refused(error.Malformed, line[0..n]);
    var changed: [line.len]u8 = undefined;
    for (0..line.len) |i| for (0..256) |c| {
        changed = line.*;
        changed[i] = @intCast(c);
        _ = p.decodeRequest(&changed, &store) catch continue;
    };
}

test "a message of 1 MiB passes and one byte more does not" {
    const head = "{\"op\":\"generate\",\"id\":1,\"messages\":[{\"role\":\"user\",\"content\":\"";
    const tail = "\"}]}";
    @memset(&line_buffer, 'x');
    @memcpy(line_buffer[0..head.len], head);
    @memcpy(line_buffer[p.max_line - tail.len ..][0..tail.len], tail);
    const g = (try p.decodeRequest(line_buffer[0..p.max_line], &store)).generate;
    try t.expectEqual(p.max_line - head.len - tail.len, g.messages[0].content.len);
    try t.expectError(error.Full, p.writeRequest(&line_buffer, .{ .generate = .{ .id = 1, .messages = &.{.{ .role = .user, .content = store.text[0..p.max_line] }} } }));
}

const Long = struct {
    var line: [(3 << 20) + 1]u8 = undefined;
    var space: [3 << 20]u8 = undefined;
};
test "a longer line passes when there is room for it" {
    const head = "{\"op\":\"count\",\"id\":1,\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"path\":\"p\"},{\"type\":\"text\",\"text\":\"";
    const tail = "\"}]}]}";
    @memset(&Long.line, 'x');
    @memcpy(Long.line[0..head.len], head);
    @memcpy(Long.line[Long.space.len - tail.len ..][0..tail.len], tail);
    const line = Long.line[0..Long.space.len];
    try t.expectError(error.LineTooLong, p.decodeRequest(line, &store));
    const m = (try p.decodeRequestIn(line, &store, &Long.space)).count.messages[0];
    try t.expectEqual(line.len - head.len - tail.len, m.content.len);
    try t.expectEqualStrings("p", m.pictures[0].source.path);
    try t.expectError(error.LineTooLong, p.decodeRequestIn(&Long.line, &store, &Long.space));
    // The usual room again.
    _ = try p.decodeRequest("{\"op\":\"quit\"}", &store);
    try t.expectEqual(p.max_line, store.space.len);
}

test "a part without a text after a picture is nothing" {
    const m = (try p.decodeRequest("{\"op\":\"generate\",\"id\":1,\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"path\":\"p\"},{\"type\":\"text\"},{\"type\":\"text\",\"text\":\"a\"}]}]}", &store)).generate.messages[0];
    try t.expectEqualStrings("a", m.content);
    try t.expectEqualStrings("p", m.pictures[0].source.path);
}

test "what a hosted engine is asked for survives the trip" {
    const one = [_]p.Message{.{ .role = .user, .content = "x" }};
    var out: [2048]u8 = undefined;
    for ([_]p.Generate.Choice{ .auto, .required, .{ .name = "f \"g\"" } }, [_][]const u8{ "", "low", "xhigh" }) |choice, effort| {
        const g: p.Generate = .{ .id = 5, .messages = &one, .tool_choice = choice, .reasoning_effort = effort, .account = effort, .sampling = .{ .frequency_penalty = -0.5 } };
        for ([_]p.Request{ .{ .generate = g }, .{ .count = g } }) |request| {
            const line = try p.writeRequest(&out, request);
            try t.expectEqualDeep(request, try p.decodeRequest(line[0 .. line.len - 1], &store));
        }
    }
    const plain = try p.writeRequest(&out, .{ .generate = .{ .id = 5, .messages = &one } });
    inline for (.{ "tool_choice", "reasoning_effort", "account", "frequency_penalty" }) |name| try t.expect(std.mem.find(u8, plain, name) == null);
    const begin = "{\"op\":\"generate\",\"id\":5,\"messages\":[],";
    inline for (.{ "\"tool_choice\":\"none\"", "\"tool_choice\":{}", "\"tool_choice\":{\"name\":\"\"}", "\"tool_choice\":{\"name\":1}", "\"tool_choice\":1", "\"reasoning_effort\":\"huge\"", "\"reasoning_effort\":1", "\"frequency_penalty\":\"1\"", "\"account\":\"" ++ "a" ** (p.max_account + 1) ++ "\"" }) |bad|
        try t.expectError(error.BadField, p.decodeRequest(begin ++ bad ++ "}", &store));
    const free = (try p.decodeRequest(begin ++ "\"tool_choice\":\"auto\",\"reasoning_effort\":null,\"account\":null}", &store)).generate;
    try t.expect(free.tool_choice == .auto and free.reasoning_effort.len == 0 and free.account.len == 0);
    const named = (try p.decodeRequest(begin ++ "\"tool_choice\":{\"type\":[1],\"name\":\"f\"},\"account\":\"a\"}", &store)).generate;
    try t.expectEqualStrings("f", named.tool_choice.name);
    try t.expectEqualStrings("a", named.account);
    try t.expectError(error.MissingField, p.decodeRequest("{\"op\":\"count\",\"id\":5}", &store));
    try t.expect((p.Sampling{ .frequency_penalty = 2.5 }).problem() != null);
    try t.expect(!(p.Sampling{ .frequency_penalty = 1 }).greedy());
}

test "values a request cannot carry are refused by the writer" {
    var out: [512]u8 = undefined;
    try t.expectError(error.BadText, p.writeRequest(&out, .{ .generate = .{ .id = 1, .messages = &.{.{ .role = .user, .content = "\xc3" }} } }));
    try t.expectError(error.BadJson, p.writeRequest(&out, .{ .generate = .{ .id = 1, .messages = &.{}, .tools = "[1" } }));
    try t.expectError(error.Full, p.writeRequest(out[0..20], .{ .generate = .{ .id = 1, .messages = &.{} } }));
}

test "sampling values an engine cannot use" {
    try t.expect((p.Sampling{}).problem() == null and (p.Sampling{}).greedy());
    try t.expect(!(p.Sampling{ .temperature = 0.1 }).greedy() and !(p.Sampling{ .repeat_penalty = 1.1 }).greedy());
    try t.expect((p.Sampling{ .temperature = -1 }).problem() != null);
    try t.expect((p.Sampling{ .temperature = std.math.nan(f32) }).problem() != null);
    try t.expect((p.Sampling{ .top_p = 0 }).problem() != null);
    try t.expect((p.Sampling{ .min_p = 1.5 }).problem() != null);
    try t.expect((p.Sampling{ .repeat_penalty = 0 }).problem() != null);
}

test "what an engine says of its load survives the trip" {
    var ready: p.Ready = .{
        .model = "m",
        .context = 4096,
        .load_ms = 5,
        .features = .{ .cancel = true },
        .parallel = 4,
        .model_context = 131072,
        .layers = 28,
        .card_layers = 20,
        .card = "NVIDIA \"RTX\"",
        .cache_type = "q8",
        .batch = 512,
        .shared_batch = 64,
        .block = 32,
        .checkpoints = 8,
        .checkpoint_mb = 51,
        .load = "read",
        .rounded = "Q4_K_M",
        .card_mb = .{ .weights = 400, .cache = 100, .work = 166 },
        .each_layer = true,
        .look_up = true,
        .guesses = 8,
        .draft = .{ .name = "small", .layers = 24, .card_layers = 24, .card_mb = 500, .cache_type = "q4" },
    };
    try t.expect(ready.cards.add(.{ .name = "one", .layers = 14, .mb = .{ .weights = 280, .cache = 70, .work = 100 } }));
    try t.expect(ready.cards.add(.{ .name = "two", .layers = 6, .mb = .{ .weights = 120, .cache = 30, .work = 66 } }));
    try t.expect(ready.adapters.add(.{ .name = "a", .strength = 0.5 }));
    try t.expect(ready.adapters.add(.{ .name = "b", .strength = -1 }));
    try t.expect(ready.notes.add(.{ .code = "context_cut", .value = .{ .number = 4096 }, .reason = "why" }));
    try t.expect(ready.notes.add(.{ .code = "slow_weights", .value = .{ .name = "Q3_K" }, .reason = "" }));
    var out: [2048]u8 = undefined;
    var text: [512]u8 = undefined;
    for ([_]p.Event{
        .{ .ready = ready },
        .{ .done = .{ .id = 5, .reason = .stop, .prompt_tokens = 1, .reused_tokens = 2, .output_tokens = 3, .prefill_ms = 4, .decode_ms = 5, .guessed = 9, .guessed_right = 7 } },
    }) |event| {
        const line = try p.writeEvent(&out, event);
        try t.expectEqualDeep(event, try p.decodeEvent(line[0 .. line.len - 1], &text));
    }
    const start = "{\"ev\":\"ready\",\"model\":\"m\",\"context\":1,\"load_ms\":1,\"features\":[],";
    try t.expectError(error.BadField, p.decodeEvent(start ++ "\"notes\":[1]}", &text));
    try t.expectError(error.BadField, p.decodeEvent(start ++ "\"draft\":7}", &text));
    try t.expectError(error.BadField, p.decodeEvent(start ++ "\"cards\":[1]}", &text));
    try t.expectError(error.MissingField, p.decodeEvent(start ++ "\"adapters\":[{\"name\":\"a\"}]}", &text));
    try t.expectError(error.BadField, p.decodeEvent(start ++ "\"adapters\":[" ++ "{\"name\":\"a\",\"strength\":1}," ** 8 ++ "{\"name\":\"a\",\"strength\":1}]}", &text));
}

test "a chat template survives the trip" {
    var out: [512]u8 = undefined;
    var text: [256]u8 = undefined;
    for ([_]p.Template{ .{ .thinking = true }, .{ .tools = true, .text = "{{ \"a\\n\" }}\n{%- if x -%}" } }) |template| {
        const line = try p.writeTemplate(&out, template);
        try t.expectEqualDeep(template, try p.decodeTemplate(line[0 .. line.len - 1], &text));
    }
    try t.expectError(error.UnknownEvent, p.decodeTemplate("{\"ev\":\"error\"}", &text));
}

test "a request without guesses survives the trip" {
    var out: [512]u8 = undefined;
    for ([_]bool{ true, false }) |guess| {
        const line = try p.writeRequest(&out, .{ .generate = .{ .id = 1, .messages = &.{.{ .role = .user, .content = "x" }}, .guess = guess } });
        try t.expectEqual(!guess, std.mem.indexOf(u8, line, "guess") != null);
        try t.expectEqual(guess, (try p.decodeRequest(line[0 .. line.len - 1], &store)).generate.guess);
    }
}

test "requests to look inside the model" {
    var out: [512]u8 = undefined;
    for ([_]p.Request{ .{ .look = .{ .id = 4, .on = false } }, .{ .look = .{ .id = 4, .layer = 39 } } }) |request| {
        const line = try p.writeRequest(&out, request);
        try t.expectEqualDeep(request, try p.decodeRequest(line[0 .. line.len - 1], &store));
    }
    try t.expectError(error.BadField, p.decodeRequest("{\"op\":\"look\",\"id\":1,\"on\":3}", &store));
    try t.expectError(error.MissingField, p.decodeRequest("{\"op\":\"look\"}", &store));
    const line = try p.writeRequest(&out, .{ .generate = .{ .id = 1, .messages = &.{.{ .role = .user, .content = "a" }}, .look = true, .look_layer = 7 } });
    const back = (try p.decodeRequest(line[0 .. line.len - 1], &store)).generate;
    try t.expect(back.look and back.look_layer.? == 7);
    // A field of the other request, wrong there, is nobody's business here.
    const other = (try p.decodeRequest("{\"op\":\"generate\",\"id\":1,\"layer\":\"x\",\"messages\":[{\"role\":\"user\",\"content\":\"a\"}]}", &store)).generate;
    try t.expect(!other.look and other.look_layer == null);
}

test "lists of numbers and words" {
    var out: [256]u8 = undefined;
    var used: usize = 0;
    const whole = p.writeNumbers(&out, &used, &[_]u32{ 0, 7, 4000000000 });
    try t.expectEqualStrings("[0,7,4000000000]", whole);
    const some = p.writeNumbers(&out, &used, &[_]f32{ 1.5, -0.00012345, 0, std.math.nan(f32), 3e9 });
    try t.expect(p.validValue(some));
    var numbers: [5]f32 = undefined;
    const back = p.numbers(f32, some, &numbers).?;
    for ([_]f32{ 1.5, -0.00012345, 0, 0, 3e9 }, back) |a, b| try t.expectApproxEqRel(a, b, 0.001);
    var few: [2]u32 = undefined;
    try t.expect(p.numbers(u32, whole, &few) == null);
    try t.expectEqual(0, p.numbers(u32, "", &few).?.len);
    used = 0;
    try t.expectEqualStrings("", p.writeNumbers(out[0..4], &used, &[_]u32{12345}));
    const raw = p.writeWords(&out, &.{ " \"a\"", "\n" }, &.{ 0.5, 0.25 });
    var words = p.Words.init(raw).?;
    var letters: [16]u8 = undefined;
    const first = words.next(&letters).?;
    try t.expectEqualStrings(" \"a\"", first.text);
    try t.expectEqual(0.5, first.share);
    try t.expectEqualStrings("\n", words.next(&letters).?.text);
    try t.expect(words.next(&letters) == null);
}

test "a word that comes again is told by its number" {
    var out: [200]u8 = undefined;
    const written = p.writeWordsAgain(&out, &.{ " a", "b\"", "", "" }, &.{ null, null, 1, 0 }, &.{ 0.5, 0.25, 0.125, 0 });
    var all = p.Words.init(written).?;
    var kept: [20]u8 = undefined;
    var other: [20]u8 = undefined;
    for ([_][]const u8{ " a", "b\"", "b\"", " a" }, [_]f32{ 0.5, 0.25, 0.125, 0 }) |text, share| {
        const one = all.next(&kept).?;
        try t.expectEqualStrings(text, all.textOf(one, &other));
        try t.expectEqual(share, one.share);
    }
    try t.expect(all.next(&kept) == null);
    // A number that is none of them has no text.
    var bad = p.Words.init("[[9,0.5]]").?;
    try t.expectEqualStrings("", bad.textOf(bad.next(&kept).?, &other));
}

test "parts of the text up to a word" {
    try t.expectEqual(4, p.partOf(4, 5, 32));
    try t.expectEqual(31, p.partOf(31, 32, 32));
    try t.expectEqual(0, p.partOf(1, 64, 32));
    try t.expectEqual(31, p.partOf(99_999, 100_000, 32));
}

test "every event survives the trip" {
    const events = [_]p.Event{
        .{ .loading = 0.25 },
        .{ .ready = .{ .model = "Qwen \"4\"", .context = 91392, .load_ms = 12345, .features = .{ .cancel = true, .tools = true } } },
        .{ .prefill = .{ .id = 1, .done = 2, .total = 3, .reused = 1 } },
        .{ .delta = .{ .id = 5, .channel = .reasoning, .text = "a\n\u{1F600}\"\\\x00" } },
        .{ .block = .{ .id = 5, .channel = .text, .text = "a \u{b7} b", .step = 3, .steps = 32 } },
        .{ .ready = .{ .model = "m", .context = 1, .load_ms = 2, .features = .{}, .look = .{ .columns = "rrah", .ops = "mix_in,remember,word", .experts = 256, .active = 8, .streams = 4, .looks = 2, .parts = 3, .without = "strength" } } },
        .{ .look = .{ .id = 5, .pass = 2, .at = 90, .us = 12 } },
        .{ .ready = .{ .model = "m", .context = 1, .load_ms = 2, .features = .{}, .look = .{ .columns = "aah", .ops = "look_back,work,word", .streams = 1, .shared = false, .processor = 2 } } },
        .{ .look = .{ .id = 5, .pass = 2, .at = 90, .us = 0, .processor_us = 12, .earlier = "[[\"x\",0.5],[0,0.1]]" } },
        .{ .look = .{ .id = 5, .pass = 3, .at = 91, .row = 1, .rows = 3, .kept = false, .text = " a", .us = 9000, .other_us = 5, .cost_us = 7, .times = "[1,2]", .experts = "[3]", .shares = "[4]", .fetched = "[5]", .strength = "[0.5,1e-3]", .back = "[7,0]", .earlier = "[[\"x\",0.5],[\"\",0.1]]", .spread = "[1,2,3]", .next = "[[\" b\",0.5]]", .layer = 3, .scores = "[-1.5]", .values = "[2]" } },
        .{ .done = .{ .id = 5, .reason = .cancelled, .prompt_tokens = 1, .reused_tokens = 2, .output_tokens = 3, .prefill_ms = 4, .decode_ms = 5 } },
        .{ .done = .{ .id = 5, .reason = .stop, .prompt_tokens = 1, .reused_tokens = 0, .output_tokens = 3, .prefill_ms = 4, .decode_ms = 5, .reasoning_tokens = 0 } },
        .{ .count = .{ .id = 5, .tokens = 70000 } },
        .{ .ready = .{ .model = "m", .context = 1, .load_ms = 2, .max_line = 8 << 20, .features = .{ .reasoning_effort = true, .tool_choice = true, .frequency_penalty = true, .count = true } } },
        .{ .failed = .{ .id = null, .code = "x", .message = "y" } },
        .{ .failed = .{ .id = 8, .code = "x", .message = "" } },
    };
    var out: [512]u8 = undefined;
    var text: [512]u8 = undefined;
    for (events) |event| {
        const line = try p.writeEvent(&out, event);
        try t.expectEqual('\n', line[line.len - 1]);
        try t.expectEqualDeep(event, try p.decodeEvent(line[0 .. line.len - 1], &text));
        for (0..line.len - 1) |n| try t.expectError(error.Malformed, p.decodeEvent(line[0..n], &text));
    }
    try t.expectError(error.UnknownEvent, p.decodeEvent("{\"ev\":\"later\"}", &text));
    try t.expectError(error.MissingField, p.decodeEvent("{\"id\":1}", &text));
    try t.expectError(error.BadField, p.decodeEvent("{\"ev\":\"loading\",\"fraction\":2}", &text));
    try t.expectError(error.BadField, p.decodeEvent("{\"ev\":\"delta\",\"id\":1,\"channel\":\"aside\",\"text\":\"\"}", &text));
    try t.expectError(error.StoreFull, p.decodeEvent("{\"ev\":\"delta\",\"id\":1,\"channel\":\"text\",\"text\":\"hello\"}", text[0..6]));
    try t.expectError(error.BadText, p.writeEvent(&out, .{ .delta = .{ .id = 1, .channel = .text, .text = "\xe2\x82" } }));
    try t.expectError(error.Full, p.writeEvent(out[0..30], events[1]));
    // Unknown fields and features are ignored.
    const ready = (try p.decodeEvent("{\"x\":[],\"features\":[\"sculpture\",\"cancel\"],\"load_ms\":1,\"context\":2,\"model\":\"m\",\"ev\":\"ready\"}", &text)).ready;
    try t.expectEqual(p.Features{ .cancel = true }, ready.features);
}

test "lines over a room that was given" {
    var room: [8]u8 = undefined;
    var lines: p.LinesIn = undefined;
    lines.buffer = &room;
    lines.reset();
    const input = "ab\n0123456789\n01234567\n0123456\n";
    var rest: []const u8 = input;
    var said: [4][]const u8 = undefined;
    var n: usize = 0;
    while (true) {
        while (lines.next()) |item| : (n += 1) said[n] = switch (item) {
            .line => |line| if (line.len == 2) "two" else "seven",
            .too_long => "long",
        };
        if (rest.len == 0) break;
        const space = lines.space();
        const some = @min(3, space.len, rest.len);
        @memcpy(space[0..some], rest[0..some]);
        lines.commit(some);
        rest = rest[some..];
    }
    try t.expectEqual(4, n);
    for ([_][]const u8{ "two", "long", "long", "seven" }, said) |a, b| try t.expectEqualStrings(a, b);
}

test "lines: any chunking, long lines dropped whole, a cut end noticed" {
    const Lines = p.Lines(16);
    const input = "one\r\n\n  two  \n0123456789abcdefXYZ\nthree\n0123456789abcde\nfo";
    for (1..input.len) |chunk| {
        var lines: Lines = undefined;
        lines.reset();
        var seen: [8][]const u8 = undefined;
        var text: [64]u8 = undefined;
        var used: usize = 0;
        var count: usize = 0;
        var rest: []const u8 = input;
        while (true) {
            while (lines.next()) |item| {
                const line = switch (item) {
                    .line => |l| l,
                    .too_long => "<long>",
                };
                @memcpy(text[used..][0..line.len], line);
                seen[count] = text[used..][0..line.len];
                used += line.len;
                count += 1;
            }
            if (rest.len == 0) break;
            const space = lines.space();
            const n = @min(space.len, chunk, rest.len);
            try t.expect(n != 0);
            @memcpy(space[0..n], rest[0..n]);
            lines.commit(n);
            rest = rest[n..];
        }
        try t.expectEqual(5, count);
        for ([_][]const u8{ "one", "two", "<long>", "three", "0123456789abcde" }, seen[0..5]) |a, b| try t.expectEqualStrings(a, b);
        try t.expect(lines.unfinished());
    }
}

test "characters split at every byte come out whole" {
    const text = "h\u{e9}\u{20ac}\u{1F600}z";
    for (0..text.len + 1) |cut| {
        var joiner: p.Utf8Joiner = .{};
        var out: [128]u8 = undefined;
        const a = try joiner.push(text[0..cut], out[0..64]);
        try t.expect(std.unicode.utf8ValidateSlice(a));
        const b = try joiner.push(text[cut..], out[a.len..]);
        try t.expectEqualStrings(text, out[0 .. a.len + b.len]);
        var last: [12]u8 = undefined;
        try t.expectEqual(0, joiner.finish(&last).len);
    }
    var joiner: p.Utf8Joiner = .{};
    var out: [128]u8 = undefined;
    try t.expectEqualStrings("\u{FFFD}a\u{FFFD}\u{FFFD}b", try joiner.push("\xffa\xc3\xf8b", &out));
    try t.expectEqualStrings("\u{FFFD}\u{FFFD}\u{FFFD}", try joiner.push("\xed\xa0\x80", &out));
    try t.expectEqualStrings("", try joiner.push("\xf0\x9f\x98", &out));
    var last: [12]u8 = undefined;
    try t.expectEqualStrings("\u{FFFD}\u{FFFD}\u{FFFD}", joiner.finish(&last));
}

fn split(reasoning: bool, text: []const u8, cut: usize, want_reasoning: []const u8, want_text: []const u8) !void {
    var splitter: p.ReasoningSplitter = .init(reasoning);
    var got: [2][256]u8 = undefined;
    var lens: [2]usize = .{ 0, 0 };
    var out: [256]u8 = undefined;
    for ([_][]const u8{ text[0..cut], text[cut..], "" }, 0..) |piece, i| {
        const parts = if (i == 2) try splitter.finish(&out) else try splitter.push(piece, &out);
        for ([_][]const u8{ parts.reasoning, parts.text }, &got, &lens) |part, *to, *len| {
            @memcpy(to[len.*..][0..part.len], part);
            len.* += part.len;
        }
    }
    try t.expectEqualStrings(want_reasoning, got[0][0..lens[0]]);
    try t.expectEqualStrings(want_text, got[1][0..lens[1]]);
}

test "reasoning markers split at every byte" {
    const cases = [_]struct { bool, []const u8, []const u8, []const u8 }{
        .{ true, "\nwhy < 3 </b>\n</think>\n\nSo.", "why < 3 </b>\n", "So." },
        .{ true, "a</</think>b</think>c", "a</", "b</think>c" },
        .{ true, "never closed </thin", "never closed </thin", "" },
        .{ false, " \n<think>\nhm</think>\nyes", "hm", "yes" },
        .{ false, "<thin air", "", "<thin air" },
        .{ false, "  plain", "", "  plain" },
        .{ false, "Use <think> here</think>", "", "Use <think> here</think>" },
        .{ false, "<think></think>\n\nx\n\ny", "", "x\n\ny" },
        .{ false, "<<think>", "", "<<think>" },
        .{ false, " " ** 40 ++ "<think>", "", " " ** 40 ++ "<think>" },
    };
    for (cases) |case| for (0..case[1].len + 1) |cut| try split(case[0], case[1], cut, case[2], case[3]);
}

test "stop strings found across pieces, the earliest first" {
    const text = "one two STO STOP three";
    for (0..text.len + 1) |cut| {
        var finder: p.StopFinder = .{};
        try finder.init(&.{ "three", "STOP", "zzz" });
        var got: [64]u8 = undefined;
        var n: usize = 0;
        var out: [512]u8 = undefined;
        for ([_][]const u8{ text[0..cut], text[cut..] }) |piece| {
            const found = try finder.push(piece, &out);
            @memcpy(got[n..][0..found.text.len], found.text);
            n += found.text.len;
            if (found.stopped) break;
        } else return error.NotStopped;
        try t.expectEqualStrings("one two STO ", got[0..n]);
    }
    var finder: p.StopFinder = .{};
    try finder.init(&.{"\n\n"});
    var out: [512]u8 = undefined;
    try t.expectEqualStrings("a", (try finder.push("a\n", &out)).text);
    try t.expectEqualStrings("\n", finder.finish());
}

test "a message with pictures keeps their places" {
    const line = "{\"op\":\"generate\",\"id\":7,\"messages\":[{\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"text\",\"text\":\"a\\u00e9\"},{\"type\":\"image\",\"path\":\"C:\\\\x.png\"},{\"text\":\"bc\",\"type\":\"text\"}," ++
        "{\"type\":\"image\",\"data\":\"AAAA\",\"name\":\"extra\"},{\"type\":\"text\",\"text\":\"d\"}]}," ++
        "{\"role\":\"user\",\"content\":\"plain\"},{\"role\":\"tool\",\"content\":[{\"type\":\"image\",\"path\":\"y\"}]}]}";
    const messages = (try p.decodeRequest(line, &store)).generate.messages;
    try t.expectEqualStrings("a\u{e9}bcd", messages[0].content);
    try t.expectEqual(2, messages[0].pictures.len);
    try t.expectEqual(3, messages[0].pictures[0].at);
    try t.expectEqualStrings("C:\\x.png", messages[0].pictures[0].source.path);
    try t.expectEqual(5, messages[0].pictures[1].at);
    try t.expectEqualStrings("AAAA", messages[0].pictures[1].source.data);
    try t.expectEqualStrings("plain", messages[1].content);
    try t.expectEqual(0, messages[1].pictures.len);
    try t.expectEqualStrings("", messages[2].content);
    try t.expectEqualStrings("y", messages[2].pictures[0].source.path);
    // Out and in again.
    var out: [1024]u8 = undefined;
    const written = try p.writeRequest(&out, .{ .generate = .{ .id = 7, .messages = messages } });
    var other: p.RequestStore = undefined;
    const again = (try p.decodeRequest(written, &other)).generate.messages;
    for (messages, again) |a, b| {
        try t.expectEqualStrings(a.content, b.content);
        try t.expectEqual(a.pictures.len, b.pictures.len);
        for (a.pictures, b.pictures) |x, y| try t.expectEqualDeep(x, y);
    }
}

test "a recording keeps its place beside pictures" {
    const line = "{\"op\":\"generate\",\"id\":8,\"messages\":[{\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"audio\",\"path\":\"C:\\\\x.wav\"},{\"type\":\"text\",\"text\":\"ab\"},{\"type\":\"image\",\"path\":\"p\"}," ++
        "{\"type\":\"text\",\"text\":\"cd\"},{\"type\":\"audio\",\"data\":\"UklG\"}]},{\"role\":\"user\",\"content\":\"plain\"}]}";
    const messages = (try p.decodeRequest(line, &store)).generate.messages;
    var out: [1024]u8 = undefined;
    var other: p.RequestStore = undefined;
    const again = (try p.decodeRequest(try p.writeRequest(&out, .{ .generate = .{ .id = 8, .messages = messages } }), &other)).generate.messages;
    for ([_][]const p.Message{ messages, again }) |all| {
        try t.expectEqualStrings("abcd", all[0].content);
        try t.expectEqual(2, all[0].sounds.len);
        try t.expectEqual(0, all[0].sounds[0].at);
        try t.expectEqualStrings("C:\\x.wav", all[0].sounds[0].source.path);
        try t.expectEqual(4, all[0].sounds[1].at);
        try t.expectEqualStrings("UklG", all[0].sounds[1].source.data);
        try t.expectEqual(1, all[0].pictures.len);
        try t.expectEqual(2, all[0].pictures[0].at);
        try t.expectEqualStrings("p", all[0].pictures[0].source.path);
        try t.expectEqual(0, all[1].sounds.len);
    }
    try t.expectError(error.BadField, p.decodeRequest("{\"op\":\"generate\",\"id\":1,\"messages\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"audio\",\"path\":\"x\"}]}]}", &store));
}

test "parts that are not right are refused" {
    const cases = [_]struct { []const u8, p.RequestError }{
        .{ "{\"role\":\"user\",\"content\":[1]}", error.BadField },
        .{ "{\"role\":\"user\",\"content\":[{\"text\":\"x\"}]}", error.MissingField },
        .{ "{\"role\":\"user\",\"content\":[{\"type\":\"sound\"}]}", error.BadField },
        .{ "{\"role\":\"user\",\"content\":[{\"type\":\"image\"}]}", error.MissingField },
        .{ "{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"path\":\"\"}]}", error.BadField },
        .{ "{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"path\":3}]}", error.BadField },
        .{ "{\"role\":\"system\",\"content\":[{\"type\":\"image\",\"path\":\"x\"}]}", error.BadField },
        .{ "{\"role\":\"assistant\",\"content\":[{\"type\":\"image\",\"path\":\"x\"}]}", error.BadField },
        .{ "{\"role\":\"user\",\"content\":[" ++ "{\"type\":\"image\",\"path\":\"x\"}," ** 32 ++ "{\"type\":\"image\",\"path\":\"x\"}]}", error.TooManyPictures },
    };
    for (cases) |case| {
        var line: [4096]u8 = undefined;
        try t.expectError(case[1], p.decodeRequest(try std.fmt.bufPrint(&line, "{{\"op\":\"generate\",\"id\":1,\"messages\":[{s}]}}", .{case[0]}), &store));
    }
}

test "a form goes along and is checked" {
    const start = "{\"op\":\"generate\",\"id\":1,\"messages\":[]";
    const plain = try p.writeRequest(&line_buffer, .{ .generate = .{ .id = 1, .messages = &.{} } });
    try t.expect(std.mem.indexOf(u8, plain, "form") == null);
    const line = try p.writeRequest(&line_buffer, .{ .generate = .{ .id = 1, .messages = &.{}, .form = "{\"type\":\n\"object\"}", .tool_forms = true } });
    const back = (try p.decodeRequest(line[0 .. line.len - 1], &store)).generate;
    try t.expectEqualStrings("{\"type\": \"object\"}", back.form);
    try t.expect(back.tool_forms);
    try t.expectEqualStrings("", (try p.decodeRequest(start ++ ",\"form\":null}", &store)).generate.form);
    try refused(error.BadField, start ++ ",\"form\":[]}");
    try refused(error.BadField, start ++ ",\"form\":\"json\"}");
    try t.expectError(error.BadJson, p.writeRequest(&line_buffer, .{ .generate = .{ .id = 1, .messages = &.{}, .form = "[]" } }));
    var text: [64]u8 = undefined;
    const said = try p.writeEvent(&line_buffer, .{ .ready = .{ .model = "m", .context = 1, .load_ms = 1, .features = .{ .forms = true } } });
    try t.expect((try p.decodeEvent(said[0 .. said.len - 1], &text)).ready.features.forms);
}

test "an account goes with a request, and a long one is refused" {
    var out: [4096]u8 = undefined;
    const line = try p.writeRequest(&out, .{ .generate = .{ .id = 5, .messages = &.{.{ .role = .user, .content = "x" }}, .account = "team \"a\"" } });
    const back = try p.decodeRequest(line[0 .. line.len - 1], &store);
    try t.expectEqualStrings("team \"a\"", back.generate.account);
    const none = try p.writeRequest(&out, .{ .generate = .{ .id = 5, .messages = &.{.{ .role = .user, .content = "x" }} } });
    try t.expect(std.mem.find(u8, none, "account") == null);
    try t.expectEqualStrings("", (try p.decodeRequest(none[0 .. none.len - 1], &store)).generate.account);
    const long: [p.max_account + 1]u8 = @splat('a');
    try t.expectError(error.BadText, p.writeRequest(&out, .{ .generate = .{ .id = 5, .messages = &.{}, .account = &long } }));
    try t.expectError(error.BadField, p.decodeRequest("{\"op\":\"generate\",\"id\":5,\"messages\":[],\"account\":\"" ++ long ++ "\"}", &store));
    try t.expectError(error.BadField, p.decodeRequest("{\"op\":\"generate\",\"id\":5,\"messages\":[],\"account\":7}", &store));
}
