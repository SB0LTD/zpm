//! A conversation in the form its model was taught, made by the chat
//! template that lies in the model's own file. This stands in the place of
//! chat_encode for the engine server: same names, another way.
//!
//! What comes from outside, a message or the description of a tool, never
//! turns into one of the model's special tokens: only the template's own
//! text does.
const std = @import("std");
const protocol = @import("engine_protocol");
const train = @import("train");
const jinja = train.jinja;
const Value = train.json.Value;

pub const max_token_bytes = 512;
/// The model's template and all that running it needs.
pub const Dialect = *State;

pub const State = struct {
    /// As it stands in the model's file.
    source: []const u8 = "",
    bos: []const u8 = "",
    eos: []const u8 = "",
    /// A conversation begins with `bos`, whether the template says so or not.
    begins: bool = false,
    template: jinja.Template = undefined,
    room: jinja.Room = undefined,
    /// The template with what a request adds in front.
    whole: []u8 = &.{},
    whole_len: usize = 0,
    slots: [protocol.max_messages]jinja.Message = undefined,
    slot_count: usize = 0,
    /// Texts whose escapes were taken out.
    texts: []u8 = &.{},
    text_len: usize = 0,
    /// Why the last request could not be put into words.
    why: [260]u8 = undefined,
    why_len: usize = 0,

    /// The template is another model's, which can think, and this one never
    /// learned it: SDAR has Qwen3's, and an opened thought ends its answer.
    borrowed: bool = false,

    /// `memory` is cut into six rooms and stays.
    pub fn open(s: *State, source: []const u8, memory: []u8) void {
        s.source = source;
        const part = memory.len / 6;
        s.whole = memory[0..part];
        s.texts = memory[part..][0..part];
        s.room = .{ .bytes = memory[2 * part ..][0..part], .marks = memory[3 * part ..][0..part], .out = memory[4 * part ..][0..part], .out_marks = memory[5 * part ..][0..part] };
    }
    /// The memory for requests of so many megabytes. What a template makes on
    /// its way needs the most.
    pub fn roomFor(mb: usize) usize {
        return (4 * (mb + 3) + 2 * (4 * mb)) << 20;
    }
    /// `open` with a memory of `roomFor(mb)`; for 1 it is the same.
    pub fn openFor(s: *State, source: []const u8, memory: []u8, mb: usize) void {
        s.source = source;
        const part = (mb + 3) << 20;
        const large = (4 * mb) << 20;
        s.whole = memory[0..part];
        s.texts = memory[part..][0..part];
        const rest = memory[2 * part ..];
        s.room = .{ .bytes = rest[0..large], .marks = rest[large..][0..large], .out = rest[2 * large ..][0..part], .out_marks = rest[2 * large + part ..][0..part] };
    }
    /// What is wrong with the template, or null: it is taken apart, and a
    /// question is put through it.
    pub fn wrong(s: *State, out: []u8) ?[]const u8 {
        const broken = "the chat template does not work";
        s.template.read(s.source) catch |err| {
            if (err == error.TemplateTooLong) return "the chat template is too long";
            const what = s.template.problem();
            const word = if (err == error.TemplateBroken) "is broken" else "uses something that is not known here";
            // The message ends with the text around the place, which begins a
            // little before it.
            const mark = " near \"";
            const at = std.mem.lastIndexOf(u8, what, mark) orelse what.len;
            const near = what[@min(what.len, at + mark.len)..what.len -| 1];
            var place: usize = 0;
            for (0..s.source.len -| near.len + 1) |i| {
                const same = for (near, s.source[i..][0..near.len]) |a, b| {
                    if (a != b and !(a == ' ' and (b < 32 or b >= 127))) break false;
                } else true;
                if (!same) continue;
                place = @min(s.source.len, i + @min(10, i));
                break;
            }
            const line = 1 + std.mem.count(u8, s.source[0..place], "\n");
            return std.fmt.bufPrint(out, "line {d} of the chat template {s}: {s}", .{ line, word, what }) catch broken;
        };
        s.whole_len = 0;
        s.put(s.source) catch return "the chat template is too long";
        s.template.read(s.whole[0..s.whole_len]) catch return broken;
        const ask = [_]jinja.Message{.{ .role = "user", .content = "Hello", .mark = 1 }};
        const got = s.room.render(&s.template, &.{ .messages = &ask, .ask = true, .bos = s.bos, .eos = s.eos }) catch
            return std.fmt.bufPrint(out, broken ++ ": {s}", .{s.room.problem()}) catch broken;
        if (std.mem.indexOf(u8, got.text, "Hello") == null) return "the chat template leaves out what the user says";
        return null;
    }
    fn says(s: *const State, word: []const u8) bool {
        return std.mem.indexOf(u8, s.source, word) != null;
    }
    /// Its answers are a row of messages, each with the one it is for in
    /// front; see messages.sig.
    pub fn addresses(s: *const State) bool {
        return s.says("to=self") and s.says("<atem:function_calls>");
    }
    pub fn thinks(s: *const State) bool {
        if (s.addresses()) return true;
        // Those that also put marks around the answer are not known here.
        return !s.borrowed and s.says("<think>") and !s.says("<response>");
    }
    pub fn usesTools(s: *const State) bool {
        // GLM writes its calls in a way that is not known here.
        return s.says("tools") and !s.observes();
    }
    /// The template has a word for how much to think.
    pub fn knowsEffort(s: *const State) bool {
        return s.says("reasoning_effort");
    }
    /// What a tool gives comes from a speaker of another name.
    fn observes(s: *const State) bool {
        return s.says("'observation'") or s.says("<|observation|>");
    }
    fn speaker(s: *const State, role: protocol.Role) []const u8 {
        return if (role == .tool and s.observes()) "observation" else @tagName(role);
    }

    // ── What goes in front of the template ──────────────────────────────

    fn put(s: *State, text: []const u8) !void {
        if (text.len > s.whole.len - s.whole_len) return error.TextTooLong;
        @memcpy(s.whole[s.whole_len..][0..text.len], text);
        s.whole_len += text.len;
    }
    fn print(s: *State, comptime format: []const u8, args: anytype) !void {
        s.whole_len += (std.fmt.bufPrint(s.whole[s.whole_len..], format, args) catch return error.TextTooLong).len;
    }
    /// A text from outside, by its place in the list the template is given.
    fn quote(s: *State, text: []const u8) !void {
        const simple = text.len <= 32 and for (text) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') break false;
        } else true;
        if (simple) return s.print("'{s}'", .{text});
        if (s.slot_count == s.slots.len) return error.TextTooLong;
        s.slots[s.slot_count] = .{ .role = "", .content = text, .mark = 1 };
        try s.print("sent[{d}].content", .{s.slot_count});
        s.slot_count += 1;
    }
    fn unescape(s: *State, v: Value) ![]const u8 {
        const t = v.text(s.texts[s.text_len..]) catch |err| return if (err == error.BadJson) error.BadTools else error.TextTooLong;
        if (t.ptr == s.texts[s.text_len..].ptr) s.text_len += t.len;
        return t;
    }
    fn json(s: *State, v: Value, depth: usize) !void {
        if (depth > 40) return error.TextTooLong;
        if (v.isObject()) {
            try s.put("{");
            var it = v.members();
            while (it.next()) |m| {
                try s.quote(try s.unescape(m.key));
                try s.put(": ");
                try s.json(m.value, depth + 1);
                try s.put(", ");
            }
            return s.put("}");
        }
        if (v.isArray()) {
            try s.put("[");
            var it = v.items();
            while (it.next()) |x| {
                try s.json(x, depth + 1);
                try s.put(", ");
            }
            return s.put("]");
        }
        if (v.isString()) return s.quote(try s.unescape(v));
        if (!v.there() or std.mem.eql(u8, v.raw, "null")) return s.put("none");
        const whole = v.int();
        if (whole) |x| return s.print("{d}", .{x});
        try s.put(v.raw);
    }
    fn calls(s: *State, raw: []const u8) !void {
        const all = Value.parse(raw);
        if (!all.isArray()) return error.BadCall;
        try s.put(", 'tool_calls': [");
        var it = all.items();
        while (it.next()) |c| {
            const f = c.get("function");
            if (!f.isObject()) return error.BadCall;
            try s.put("{'type': 'function', 'id': ");
            try s.quote(if (c.get("id").isString()) try s.unescape(c.get("id")) else "");
            try s.put(", 'function': {'name': ");
            try s.quote(try s.unescape(f.get("name")));
            try s.put(", 'arguments': ");
            // Often they come as a text that holds the JSON.
            var given = f.get("arguments");
            if (given.isString()) {
                const inner = try s.unescape(given);
                const parsed = Value.parse(inner);
                if (parsed.isObject()) {
                    given = parsed;
                } else {
                    try s.quote(inner);
                    try s.put("}}, ");
                    continue;
                }
            }
            if (given.there()) try s.json(given, 0) else try s.put("{}");
            try s.put("}}, ");
        }
        try s.put("]");
    }

    /// For a template that has no place for earlier calls: they go into the
    /// answer they were in, as the model wrote them.
    fn callText(s: *State, raw: []const u8, first: bool) !void {
        const all = Value.parse(raw);
        if (!all.isArray()) return error.BadCall;
        const single = s.says("<tool_call>");
        var it = all.items();
        var n: usize = 0;
        while (it.next()) |c| : (n += 1) {
            const f = c.get("function");
            const name = f.get("name");
            if (!name.isString()) return error.BadCall;
            const given = f.get("arguments");
            const arguments = if (given.isString()) try s.unescape(given) else if (given.there()) given.raw else "{}";
            var rest = it;
            const before = if (single) "\n" else if (n == 0) "[" else ", ";
            const behind = if (single) "\n" else if (rest.next() == null) "]" else "";
            const text = std.fmt.bufPrint(s.texts[s.text_len..], "{s}{{\"name\": {s}, \"arguments\": {s}}}{s}", .{ before, name.raw, arguments, behind }) catch return error.TextTooLong;
            s.text_len += text.len;
            if (single and !(first and n == 0)) try s.put(" ~ '\\n'");
            if (single) try s.put(" ~ '<tool_call>'") else if (n == 0) try s.put(" ~ '<|tool_call|>'");
            try s.put(" ~ ");
            try s.quote(text);
            if (single) try s.put(" ~ '</tool_call>'");
        }
    }

    fn run(s: *State, chat: Chat, fold: bool) !jinja.Room.Result {
        s.whole_len = 0;
        s.slot_count = 0;
        s.text_len = 0;
        if (s.says("enable_thinking")) try s.print("{{%- set enable_thinking = {} -%}}", .{chat.thinking or s.borrowed});
        // The least that the template knows, when there is to be none.
        const effort = if (!chat.thinking and s.addresses()) "low" else chat.effort;
        if (effort.len > 0) try s.print("{{%- set reasoning_effort = '{s}' -%}}", .{effort});
        // Phi reads its tools, as a text, from the system message.
        const inside = chat.tools.len > 0 and (s.says("message['tools']") or s.says("message.tools"));
        const plain = !fold and !inside and for (chat.messages) |m| {
            if (m.tool_calls.len > 0 or m.tool_call_id.len > 0 or m.reasoning != null) break false;
        } else true;
        if (plain) {
            for (chat.messages) |m| {
                if (s.slot_count == s.slots.len) return error.TextTooLong;
                s.slots[s.slot_count] = .{ .role = s.speaker(m.role), .content = m.content, .mark = 1 };
                s.slot_count += 1;
            }
            if (chat.tools.len > 0) try s.put("{%- set sent = messages -%}{%- set messages = messages[:");
            if (chat.tools.len > 0) try s.print("{d}] -%}}", .{chat.messages.len});
        } else {
            try s.put("{%- set sent = messages -%}{%- set messages = [");
            if (inside and chat.messages[0].role != .system) {
                try s.put("{'role': 'system', 'content': '', 'tools': ");
                try s.quote(chat.tools);
                try s.put("}, ");
            }
            for (chat.messages, 0..) |m, i| {
                if (fold and i == 0) continue;
                try s.print("{{'role': '{s}', 'content': ", .{s.speaker(m.role)});
                if (fold and i == 1) {
                    if (s.text_len + chat.messages[0].content.len + m.content.len + 2 > s.texts.len) return error.TextTooLong;
                    const both = std.fmt.bufPrint(s.texts[s.text_len..], "{s}\n\n{s}", .{ chat.messages[0].content, m.content }) catch return error.TextTooLong;
                    s.text_len += both.len;
                    try s.quote(both);
                } else try s.quote(m.content);
                const lost = m.tool_calls.len > 0 and !s.says("tool_calls") and (s.says("<tool_call>") or s.says("<|tool_call|>"));
                if (lost) try s.callText(m.tool_calls, m.content.len == 0);
                if (inside and i == 0 and m.role == .system) {
                    try s.put(", 'tools': ");
                    try s.quote(chat.tools);
                }
                if (m.reasoning) |r| {
                    try s.put(", 'reasoning_content': ");
                    try s.quote(r);
                }
                if (m.tool_call_id.len > 0) {
                    try s.put(", 'tool_call_id': ");
                    try s.quote(m.tool_call_id);
                }
                if (m.tool_calls.len > 0 and !lost) try s.calls(m.tool_calls);
                try s.put("}, ");
            }
            try s.put("] -%}");
        }
        if (chat.tools.len > 0) {
            const tools = Value.parse(chat.tools);
            if (!tools.isArray()) return error.BadTools;
            try s.put("{%- set tools = ");
            try s.json(tools, 0);
            try s.put(" -%}");
            // SmolLM3 takes each as a text of its own.
            if (s.says("xml_tools")) {
                try s.put("{%- set xml_tools = [");
                var it = tools.items();
                while (it.next()) |x| {
                    try s.quote(x.raw);
                    try s.put(", ");
                }
                try s.put("] -%}");
            }
        }
        try s.put(s.source);
        s.template.read(s.whole[0..s.whole_len]) catch |err| return s.failed(err, s.template.problem());
        return s.room.render(&s.template, &.{ .messages = s.slots[0..s.slot_count], .ask = true, .bos = s.bos, .eos = s.eos }) catch |err| return s.failed(err, s.room.problem());
    }
    fn failed(s: *State, err: jinja.Error, detail: []const u8) jinja.Error {
        const why = switch (err) {
            error.TemplateRefused => std.fmt.bufPrint(&s.why, "the model's chat template refuses this conversation: {s}", .{detail}),
            error.TextTooLong => std.fmt.bufPrint(&s.why, "the conversation or its tools are too large for the chat template", .{}),
            else => std.fmt.bufPrint(&s.why, "the model's chat template uses something that is not known here: {s}", .{detail}),
        } catch "the model's chat template does not work";
        s.why_len = why.len;
        return err;
    }
};
const Seen = struct {
    var state: State = .{};
    var memory: [6 << 16]u8 = undefined;
    text: [512]u8 = undefined,
    len: usize = 0,

    fn add(s: *@This(), text: []const u8) void {
        @memcpy(s.text[s.len..][0..text.len], text);
        s.len += text.len;
    }
    pub fn literal(s: *@This(), text: []const u8) !void {
        s.add(text);
    }
    /// What must not become a special token.
    pub fn data(s: *@This(), text: []const u8) !void {
        s.add("[");
        s.add(text);
        s.add("]");
    }
};

test "a template without a place for calls shows them in the answer" {
    const messages = [_]protocol.Message{
        .{ .role = .assistant, .tool_calls = "[{\"function\":{\"name\":\"f\",\"arguments\":\"{\\\"a\\\": 1}\"}},{\"function\":{\"name\":\"g\",\"arguments\":{}}}]" },
        .{ .role = .tool, .content = "x y" },
    };
    const loop = "{% for m in messages %}{{ '<' + m.role + '>' + m.content.lstrip('\\n') }}{% endfor %}";
    for ([_][2][]const u8{
        .{ "{# <tool_call> #}" ++ loop, "<assistant><tool_call>[\n{\"name\": \"f\", \"arguments\": {\"a\": 1}}\n]</tool_call>\n<tool_call>[\n{\"name\": \"g\", \"arguments\": {}}\n]</tool_call><tool>[x y]" },
        .{ "{# <|tool_call|> #}" ++ loop, "<assistant><|tool_call|>[[{\"name\": \"f\", \"arguments\": {\"a\": 1}}, {\"name\": \"g\", \"arguments\": {}}]]<tool>[x y]" },
    }) |pair| {
        Seen.state.open(pair[0], &Seen.memory);
        var seen: Seen = .{};
        var scratch: [16]u8 = undefined;
        try render(.{ .dialect = &Seen.state, .messages = &messages, .thinking = false, .scratch = &scratch }, &seen);
        try std.testing.expectEqualStrings(pair[1], seen.text[0..seen.len]);
    }
}

test "a template of a model that can think, for one that can not" {
    Seen.state.open("{{ messages[0].content }}{% if enable_thinking is defined and enable_thinking is false %}<think></think>{% endif %}", &Seen.memory);
    defer Seen.state.borrowed = false;
    var scratch: [16]u8 = undefined;
    var chat: Chat = .{ .dialect = &Seen.state, .messages = &.{.{ .role = .user, .content = "Hi" }}, .thinking = false, .scratch = &scratch };
    var seen: Seen = .{};
    try render(chat, &seen);
    try std.testing.expectEqualStrings("[Hi]<think></think>", seen.text[0..seen.len]);
    // Neither an opened thought nor an empty one.
    Seen.state.borrowed = true;
    try std.testing.expect(!Seen.state.thinks());
    seen = .{};
    try render(chat, &seen);
    try std.testing.expectEqualStrings("[Hi]", seen.text[0..seen.len]);
    chat.thinking = true;
    try std.testing.expectError(error.CannotThink, render(chat, &seen));
}

test "a template that addresses its messages" {
    const source = "{# to=self <atem:function_calls> #}{{ '<|start|>user<|message|>' + messages[0].content + '<|eot|>' }}{% if tools %}+{% endif %}{{ reasoning_effort | default('xhigh', true) }}{% if add_generation_prompt %}<|start|>assistant{% endif %}";
    Seen.state.open(source, &Seen.memory);
    var scratch: [16]u8 = undefined;
    const Case = struct { bool, []const u8, []const u8 };
    for ([_]Case{
        .{ true, "", "xhigh<|start|>assistant" },
        .{ false, "", "low<|start|>assistant to=user<|message|>" },
        .{ false, "[{\"name\":\"f\"}]", "+low<|start|>assistant" },
    }) |case| {
        var seen: Seen = .{};
        try render(.{ .dialect = &Seen.state, .messages = &.{.{ .role = .user, .content = "Hi" }}, .tools = case[1], .thinking = case[0], .scratch = &scratch }, &seen);
        const front = "<|start|>user<|message|>[Hi]<|eot|>";
        try std.testing.expect(std.mem.startsWith(u8, seen.text[0..seen.len], front));
        try std.testing.expectEqualStrings(case[2], seen.text[front.len..seen.len]);
    }
    try std.testing.expect(std.mem.startsWith(u8, thinkingEnd(&Seen.state), thought_end));
}

/// Why a request was refused, in plain words.
pub fn reason(s: Dialect, err: anyerror) []const u8 {
    if (s.why_len > 0) return s.why[0..s.why_len];
    return switch (err) {
        error.TextTooLong => "the conversation or its tools are too large for the chat template",
        error.CannotThink => "this model was not taught to think before it answers",
        error.NoEffort => "this model's chat template has no word for how much to think",
        error.NoTools => "this model's chat template has no place for tools, or one that is not known here",
        error.BadTools => "the tools are not a valid JSON list",
        error.BadCall => "an earlier tool call is not valid JSON",
        else => @errorName(err),
    };
}

pub const Chat = struct {
    dialect: Dialect,
    messages: []const protocol.Message,
    tools: []const u8 = "",
    thinking: bool = true,
    /// One of `protocol.efforts`, or empty.
    effort: []const u8 = "",
    scratch: []u8,
};

pub fn render(chat: Chat, sink: anytype) !void {
    const s = chat.dialect;
    s.why_len = 0;
    if (chat.thinking and !s.thinks()) return error.CannotThink;
    if (chat.tools.len > 0 and !s.usesTools()) return error.NoTools;
    if (chat.effort.len > 0 and !s.knowsEffort()) return error.NoEffort;
    const got = s.run(chat, false) catch |err| again: {
        // Many models know no system message; its text then goes in front of
        // the first question.
        const m = chat.messages;
        if (err != error.TemplateRefused or m.len < 2 or m[0].role != .system or m[1].role != .user) return err;
        const why = s.why_len;
        break :again s.run(chat, true) catch {
            s.why_len = why;
            return err;
        };
    };
    if (s.begins and s.bos.len > 0 and !std.mem.startsWith(u8, got.text, s.bos)) try sink.literal(s.bos);
    var at: usize = 0;
    while (at < got.text.len) {
        const mark = got.marks[at];
        const end = std.mem.indexOfNonePos(u8, got.marks, at, &.{mark}) orelse got.text.len;
        if (mark == 0) try sink.literal(got.text[at..end]) else try sink.data(got.text[at..end]);
        at = end;
    }
    if (s.addresses()) {
        // It says itself whom it writes to first, unless that can only be the
        // user.
        if (forUser(chat.thinking, chat.tools)) try sink.literal(" to=user<|message|>");
        return;
    }
    const open = std.mem.endsWith(u8, std.mem.trimEnd(u8, got.text, " \r\n"), "<think>");
    if (chat.thinking and !open) try sink.literal("<think>\n");
    if (!chat.thinking and open) try sink.literal("\n</think>\n\n");
}

/// Whether the prompt of a model that addresses its messages ends in one that
/// is for the user.
pub fn forUser(thinking: bool, tools: []const u8) bool {
    return !thinking and tools.len == 0;
}
/// What ends a thought of such a model and leaves to it whom it writes to
/// next, which may be a tool.
pub const thought_end = "<|eom|><|start|>assistant";

/// What ends the thinking of a request that used its budget.
pub fn thinkingEnd(dialect: Dialect) []const u8 {
    if (dialect.addresses()) return thought_end ++ " to=user<|message|>";
    return if (dialect.thinks()) "\n\nConsidering the limited time by the user, I have to give the solution based on the thinking directly now.\n</think>\n\n" else "";
}
/// Earlier answers go through the template again, so none is kept as tokens.
pub fn answerKey(_: Dialect, _: protocol.Message, _: []u8) ?u64 {
    return null;
}
pub fn answerStart(_: Dialect, _: bool) []const u8 {
    return "";
}

pub const NoOwnTokens = struct {};
/// Stands in a message's text for its recording: this byte and the number of
/// the recording. Neither can come from outside, where text is UTF-8.
pub const sound_mark = 0xff;
pub fn soundMark(n: usize) [2]u8 {
    return .{ sound_mark, @intCast(0x80 + n) };
}

/// Turns what `render` writes into tokens.
pub fn TokenSink(comptime Codec: type, comptime Own: type) type {
    return struct {
        const Self = @This();
        codec: *Codec,
        own: Own,
        out: []u32,
        count: usize = 0,
        text: []u8,
        text_len: usize = 0,

        /// A message's text, or what else came from outside.
        pub fn data(self: *Self, bytes: []const u8) !void {
            if (bytes.len > self.text.len - self.text_len) return error.TextTooLong;
            @memcpy(self.text[self.text_len..][0..bytes.len], bytes);
            self.text_len += bytes.len;
        }
        /// The template's own words, where the added tokens stand for themselves.
        pub fn literal(self: *Self, bytes: []const u8) !void {
            var from: usize = 0;
            var at: usize = 0;
            while (at < bytes.len) {
                const found = self.codec.addedAt(bytes[at..]) orelse {
                    at += 1;
                    continue;
                };
                try self.data(bytes[from..at]);
                try self.tokens(&.{found.id});
                at += found.text.len;
                from = at;
            }
            try self.data(bytes[from..]);
        }
        pub fn tokens(self: *Self, ids: []const u32) !void {
            try self.flush();
            if (ids.len > self.out.len - self.count) return error.TokenCapacity;
            @memcpy(self.out[self.count..][0..ids.len], ids);
            self.count += ids.len;
        }
        pub fn flush(self: *Self) !void {
            if (self.text_len == 0) return;
            var rest: []const u8 = self.text[0..self.text_len];
            self.text_len = 0;
            // A sink that knows no recordings gets no marks.
            if (@hasDecl(Own, "sound")) while (std.mem.findScalar(u8, rest, sound_mark)) |at| {
                // Only a template that cuts texts into pieces could break one.
                if (at + 1 == rest.len or rest[at + 1] < 0x80) return error.TextTooLong;
                self.count += try self.codec.encode(rest[0..at], self.out[self.count..]);
                self.count += try self.own.sound(rest[at + 1] - 0x80, self.count, self.out[self.count..]);
                rest = rest[at + 2 ..];
            };
            self.count += try self.codec.encode(rest, self.out[self.count..]);
        }
    };
}

test "how much to think is the template's own word" {
    const source = "{{ messages[0].content }}{% if reasoning_effort is defined %} {{ reasoning_effort }}{% endif %}";
    Seen.state.open(source, &Seen.memory);
    var scratch: [16]u8 = undefined;
    var chat: Chat = .{ .dialect = &Seen.state, .messages = &.{.{ .role = .user, .content = "Hi" }}, .thinking = false, .scratch = &scratch };
    for ([_][2][]const u8{ .{ "", "[Hi]" }, .{ "high", "[Hi] high" } }) |pair| {
        chat.effort = pair[0];
        var seen: Seen = .{};
        try render(chat, &seen);
        try std.testing.expectEqualStrings(pair[1], seen.text[0..seen.len]);
    }
    Seen.state.open("{{ messages[0].content }}", &Seen.memory);
    var seen: Seen = .{};
    try std.testing.expectError(error.NoEffort, render(chat, &seen));
}
test "the memory for requests is all given out" {
    try std.testing.expectEqual(6 * (4 << 20), State.roomFor(1));
    // Only the sizes are looked at.
    const none: [*]u8 = @ptrFromInt(1 << 30);
    for ([_]usize{ 1, 8, 32 }) |mb| {
        const state = &Seen.state;
        state.openFor("", none[0..State.roomFor(mb)], mb);
        try std.testing.expectEqual(@intFromPtr(none) + State.roomFor(mb), @intFromPtr(state.room.out_marks.ptr) + state.room.out_marks.len);
        try std.testing.expect(state.texts.len > mb << 20 and state.room.bytes.len >= 4 * (mb << 20));
    }
}
