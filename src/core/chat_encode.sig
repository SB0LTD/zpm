//! Conversations for the Qwen chat models: a message list to the text and
//! tokens the model's own template gives, and the tool calls it writes back
//! to JSON.
//!
//! The template is the one stored in the GGUF as `tokenizer.chat_template`.
//! It is Jinja, which is not run here: the two templates known are written
//! out below, `detect` tells which one a model carries, and any other is
//! refused rather than guessed at.
//!
//!   qwen35  The first system message is the system block, with the tools
//!           before it. Tool results are user turns in <tool_response>.
//!           Reasoning is kept only after the last real user message.
//!   qwen4   A system block with the reasoning effort and the tools comes
//!           first, always. Tool results are tool turns, put in the order
//!           of their calls. Reasoning is kept in every turn.
//!
//! Only the template's own text becomes marker tokens. The same characters
//! inside a message stay text, so a message cannot end its turn or forge
//! another one.
//!
//! Layer 0: no I/O, no allocator. Text and token storage are the caller's.
const std = @import("std");
const json = @import("json_pull");
const protocol = @import("engine_protocol");
const gguf = @import("gguf");
const bpe = @import("tokenizer");
const unicode = @import("unicode");

pub const Message = protocol.Message;
pub const max_messages = protocol.max_messages;

pub const Dialect = enum { qwen35, qwen4 };

/// Which template this is, or null for one not written out here.
pub fn detect(template: []const u8) ?Dialect {
    const has = struct {
        fn in(text: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, text, part) != null;
        }
    }.in;
    if (!has(template, "<|im_start|>") or !has(template, "<parameter=")) return null;
    if (has(template, "'Reasoning effort is set to '") and has(template, "'<think>' + reasoning + '</think>' + content") and
        has(template, "'<|im_start|>tool\\n'")) return .qwen4;
    if (has(template, "'<think>\\n\\n</think>\\n\\n'") and has(template, "'\\n<tool_response>\\n'") and
        has(template, "last_query_index") and has(template, "<function=example_function_name>")) return .qwen35;
    return null;
}

/// The model's own template, copied from the GGUF's metadata into `out`.
pub fn readTemplate(source: gguf.Source, out: []u8) error{ NotGguf, NoTemplate, TemplateTooLong }![]const u8 {
    var cursor: Cursor = .{ .source = source };
    if ((cursor.int(u32) orelse return error.NotGguf) != 0x46554747) return error.NotGguf;
    if ((cursor.int(u32) orelse return error.NotGguf) != 3) return error.NotGguf;
    _ = cursor.int(u64) orelse return error.NotGguf;
    const count = cursor.int(u64) orelse return error.NotGguf;
    if (count > 1 << 16) return error.NotGguf;
    const wanted = "tokenizer.chat_template";
    for (0..@intCast(count)) |_| {
        const len = cursor.int(u64) orelse return error.NotGguf;
        var name: [wanted.len]u8 = undefined;
        const match = len == wanted.len and source.read(cursor.at, &name) and std.mem.eql(u8, &name, wanted);
        cursor.skip(len) orelse return error.NotGguf;
        const kind = cursor.int(u32) orelse return error.NotGguf;
        if (match) {
            if (kind != Cursor.string) return error.NoTemplate;
            const bytes = cursor.int(u64) orelse return error.NotGguf;
            if (bytes > out.len) return error.TemplateTooLong;
            if (!source.read(cursor.at, out[0..@intCast(bytes)])) return error.NotGguf;
            return out[0..@intCast(bytes)];
        }
        cursor.value(kind) orelse return error.NotGguf;
    }
    return error.NoTemplate;
}

const Cursor = struct {
    source: gguf.Source,
    at: u64 = 0,
    const string = 8;
    const array = 9;

    fn int(self: *Cursor, comptime T: type) ?T {
        var bytes: [@sizeOf(T)]u8 = undefined;
        if (!self.source.read(self.at, &bytes)) return null;
        self.at += bytes.len;
        return std.mem.readInt(T, &bytes, .little);
    }
    fn skip(self: *Cursor, bytes: u64) ?void {
        if (self.at > self.source.size or bytes > self.source.size - self.at) return null;
        self.at += bytes;
    }
    fn width(kind: u32) ?u64 {
        return switch (kind) {
            0, 1, 7 => 1,
            2, 3 => 2,
            4, 5, 6 => 4,
            10, 11, 12 => 8,
            else => null,
        };
    }
    fn value(self: *Cursor, kind: u32) ?void {
        if (kind == string) return self.skip(self.int(u64) orelse return null);
        if (kind != array) return self.skip(width(kind) orelse return null);
        const element = self.int(u32) orelse return null;
        const count = self.int(u64) orelse return null;
        if (element == string) {
            // Each string takes eight bytes at least, so a false count ends.
            for (0..std.math.cast(usize, count) orelse return null) |_| self.skip(self.int(u64) orelse return null) orelse return null;
            return;
        }
        return self.skip(std.math.mul(u64, count, width(element) orelse return null) catch return null);
    }
};

// ── Rendering ───────────────────────────────────────────────────────────────

pub const Chat = struct {
    dialect: Dialect,
    messages: []const Message,
    /// Raw JSON array of tool definitions, or empty.
    tools: []const u8 = "",
    thinking: bool = false,
    /// This one answer begins without thinking; the rest is as `thinking` says.
    direct: bool = false,
    /// Room for one tool call's arguments when they came as a JSON string.
    scratch: []u8 = &.{},
};

pub const RenderError = error{
    NoMessages,
    TooManyMessages,
    /// qwen35 takes one system message, at the beginning.
    SystemNotFirst,
    /// qwen35 needs a user message that is not a tool result.
    NoUserMessage,
    BadTools,
    BadToolCalls,
    ScratchFull,
};

/// What the prompt ends with: the model writes on from here.
pub fn answerStart(dialect: Dialect, thinking: bool) []const u8 {
    return switch (dialect) {
        .qwen35 => if (thinking) "<think>\n" else "<think>\n\n</think>\n\n",
        .qwen4 => if (thinking) "<think>" else "<think></think>",
    };
}

/// What an engine writes when the thinking has used its budget. The sentence
/// is Qwen's own for this (Qwen3, docs/source/getting_started/quickstart.md,
/// "Thinking Budget"); how the marker stands is the template's.
pub fn thinkingEnd(dialect: Dialect) []const u8 {
    const sentence = "\n\nConsidering the limited time by the user, I have to give the solution based on the thinking directly now.";
    return switch (dialect) {
        .qwen35 => sentence ++ "\n</think>\n\n",
        .qwen4 => sentence ++ "</think>",
    };
}

/// Walk the conversation as the model's template does, prompt for the next
/// answer included. The sink gets
///   literal(text)  the template's own text: markers in it are tokens
///   data(text)     text from a message: never markers
///   picture(i, k)  picture k of message i, its markers included
///   body(index)    may write a whole assistant body itself and answer true
pub fn render(chat: Chat, sink: anytype) !void {
    if (chat.messages.len == 0) return error.NoMessages;
    if (chat.messages.len > max_messages) return error.TooManyMessages;
    if (chat.tools.len != 0 and (chat.tools[0] != '[' or !protocol.validValue(chat.tools))) return error.BadTools;
    for (chat.messages) |message| {
        if (message.tool_calls.len != 0 and (message.tool_calls[0] != '[' or !protocol.validValue(message.tool_calls))) return error.BadToolCalls;
    }
    switch (chat.dialect) {
        .qwen35 => try renderQwen35(chat, sink),
        .qwen4 => try renderQwen4(chat, sink),
    }
    try sink.literal("<|im_start|>assistant\n");
    try sink.literal(answerStart(chat.dialect, chat.thinking and !chat.direct));
}

/// A message's text with its pictures in their places. The templates join
/// the parts first and then trim the whole, so that only what comes before
/// the first picture and after the last loses its outer spaces.
fn writeContent(message: Message, index: usize, trimmed: bool, sink: anytype) !void {
    if (message.pictures.len == 0) return sink.data(if (trimmed) trim(message.content) else message.content);
    var from: usize = 0;
    for (message.pictures, 0..) |picture, k| {
        const text = message.content[from..picture.at];
        try sink.data(if (trimmed and k == 0) trimStart(text) else text);
        from = picture.at;
        try sink.picture(index, k);
    }
    const last = message.content[from..];
    try sink.data(if (trimmed) trimEnd(last) else last);
}

fn renderQwen35(chat: Chat, sink: anytype) !void {
    const messages = chat.messages;
    const has_system = messages[0].role == .system;
    if (chat.tools.len != 0) {
        try sink.literal("<|im_start|>system\n# Tools\n\nYou have access to the following functions:\n\n<tools>");
        var tools = json.Reader.init(chat.tools);
        _ = tools.next();
        while (true) {
            const tool = tools.next();
            if (tool.kind == .end_array) break;
            if (tool.kind != .begin_object) return error.BadTools;
            try sink.literal("\n");
            try writeJson(tools.raw(tool) orelse return error.BadTools, sink);
        }
        try sink.literal("\n</tools>" ++ qwen35_tool_rules);
        const system = if (has_system) trim(messages[0].content) else "";
        if (system.len != 0) {
            try sink.literal("\n\n");
            try sink.data(system);
        }
        try sink.literal("<|im_end|>\n");
    } else if (has_system) {
        try sink.literal("<|im_start|>system\n");
        try sink.data(trim(messages[0].content));
        try sink.literal("<|im_end|>\n");
    }
    const last_query = lastQuery(messages) orelse return error.NoUserMessage;
    for (messages, 0..) |message, i| {
        switch (message.role) {
            .system => if (i != 0) return error.SystemNotFirst,
            .user => {
                try sink.literal("<|im_start|>user\n");
                try writeContent(message, i, true, sink);
                try sink.literal("<|im_end|>\n");
            },
            .assistant => {
                try sink.literal("<|im_start|>assistant\n");
                const body = splitQwen35(message);
                if (i <= last_query or !try sink.body(i)) {
                    if (i > last_query) {
                        try sink.literal("<think>\n");
                        try sink.data(body.reasoning);
                        try sink.literal("\n</think>\n\n");
                    }
                    try sink.data(body.content);
                    try renderCalls(chat, message.tool_calls, if (trim(body.content).len != 0) "\n\n" else "", "\n", sink);
                }
                try sink.literal("<|im_end|>\n");
            },
            .tool => {
                if (i != 0 and messages[i - 1].role != .tool) try sink.literal("<|im_start|>user");
                try sink.literal("\n<tool_response>\n");
                try writeContent(message, i, true, sink);
                try sink.literal("\n</tool_response>");
                if (i + 1 == messages.len or messages[i + 1].role != .tool) try sink.literal("<|im_end|>\n");
            },
        }
    }
}

const qwen35_tool_rules = "\n\nIf you choose to call a function ONLY reply in the following format with NO suffix:\n\n<tool_call>\n<function=example_function_name>\n<parameter=example_parameter_1>\nvalue_1\n</parameter>\n<parameter=example_parameter_2>\nThis is the value for the second parameter\nthat can span\nmultiple lines\n</parameter>\n</function>\n</tool_call>\n\n<IMPORTANT>\nReminder:\n- Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags\n- Required parameters MUST be specified\n- You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after\n- If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls\n</IMPORTANT>";

/// The last user message that is not a tool result written as one.
fn lastQuery(messages: []const Message) ?usize {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role != .user) continue;
        const content = trim(messages[i].content);
        // With a picture at either end the text is not all there is.
        for (messages[i].pictures) |picture| {
            const start = @intFromPtr(content.ptr) - @intFromPtr(messages[i].content.ptr);
            if (picture.at <= start or picture.at >= start + content.len) return i;
        }
        if (!(std.mem.startsWith(u8, content, "<tool_response>") and std.mem.endsWith(u8, content, "</tool_response>"))) return i;
    }
    return null;
}

const Body = struct { reasoning: []const u8, content: []const u8 };

/// Without a reasoning field, reasoning may be inside the content.
fn splitQwen35(message: Message) Body {
    const content = trim(message.content);
    if (message.reasoning == null) if (std.mem.indexOf(u8, content, "</think>")) |first| {
        const before = std.mem.trimEnd(u8, content[0..first], "\n");
        const from = if (std.mem.lastIndexOf(u8, before, "<think>")) |at| at + "<think>".len else 0;
        const last = std.mem.lastIndexOf(u8, content, "</think>").?;
        return .{ .reasoning = trim(before[from..]), .content = std.mem.trimStart(u8, content[last + "</think>".len ..], "\n") };
    };
    return .{ .reasoning = trim(message.reasoning orelse ""), .content = content };
}

fn renderQwen4(chat: Chat, sink: anytype) !void {
    try sink.literal("<|im_start|>system\nReasoning effort is set to ");
    try sink.literal(if (chat.thinking) "high." else "off.");
    if (chat.tools.len != 0) {
        try sink.literal("\n\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\nYou are provided with function signatures within <tools></tools> XML tags:\n<tools>\n");
        var tools = json.Reader.init(chat.tools);
        _ = tools.next();
        while (true) {
            const tool = tools.next();
            if (tool.kind == .end_array) break;
            if (tool.kind != .begin_object) return error.BadTools;
            const raw = tools.raw(tool) orelse return error.BadTools;
            const function = member(raw, "function");
            const typed = if (member(raw, "type")) |kind| std.mem.eql(u8, kind, "\"function\"") else false;
            if (typed and function != null) {
                try writeJson(raw, sink);
            } else {
                try sink.data("{\"type\": \"function\", \"function\": ");
                try writeJson(function orelse raw, sink);
                try sink.data("}");
            }
            try sink.literal("\n");
        }
        try sink.literal("</tools>\n\nIf you choose to call a function, use exactly this format:\n<tool_call>\n<function={function-name}>\n<parameter={parameter-name}>\n{parameter-value}\n</parameter>\n</function>\n</tool_call>");
    }
    try sink.literal("<|im_end|>\n");
    var order: [max_messages]u16 = undefined;
    orderResults(chat.messages, &order);
    for (order[0..chat.messages.len]) |i| {
        const message = chat.messages[i];
        switch (message.role) {
            .system, .user => {
                try sink.literal(if (message.role == .system) "<|im_start|>system\n" else "<|im_start|>user\n");
                try writeContent(message, i, false, sink);
                try sink.literal("<|im_end|>\n");
            },
            .assistant => {
                try sink.literal("<|im_start|>assistant\n");
                if (!try sink.body(i)) {
                    try sink.literal("<think>");
                    try sink.data(trim(message.reasoning orelse ""));
                    try sink.literal("</think>");
                    try sink.data(trim(message.content));
                    try renderCalls(chat, message.tool_calls, "", "", sink);
                }
                try sink.literal("<|im_end|>\n");
            },
            .tool => {
                try sink.literal("<|im_start|>tool\n");
                try writeContent(message, i, false, sink);
                try sink.literal("\n<|im_end|>\n");
            },
        }
    }
}

/// qwen4 puts a run of tool results in the order of the calls they answer,
/// when every one of them names a call of the last assistant message.
fn orderResults(messages: []const Message, order: *[max_messages]u16) void {
    for (order[0..messages.len], 0..) |*slot, i| slot.* = @intCast(i);
    var calls: []const u8 = "";
    var i: usize = 0;
    while (i < messages.len) {
        if (messages[i].role != .tool) {
            if (messages[i].role == .assistant) calls = messages[i].tool_calls;
            i += 1;
            continue;
        }
        const first = i;
        while (i < messages.len and messages[i].role == .tool) i += 1;
        const run = order[first..i];
        const resolved = for (run) |index| {
            if (callPosition(calls, messages[index].tool_call_id) == null) break false;
        } else true;
        if (!resolved) continue;
        // Insertion keeps the order of results for one call.
        for (1..run.len) |n| {
            const moving = run[n];
            const key = callPosition(calls, messages[moving].tool_call_id).?;
            var at = n;
            while (at > 0 and callPosition(calls, messages[run[at - 1]].tool_call_id).? > key) : (at -= 1) run[at] = run[at - 1];
            run[at] = moving;
        }
    }
}

fn callPosition(calls: []const u8, id: []const u8) ?usize {
    if (calls.len == 0 or id.len == 0) return null;
    var reader = json.Reader.init(calls);
    _ = reader.next();
    var position: usize = 0;
    while (true) {
        const call = reader.next();
        if (call.kind != .begin_object) return null;
        const own = member(reader.raw(call) orelse return null, "id") orelse continue;
        if (own[0] == '"') {
            if (sameString(own[1 .. own.len - 1], id)) return position;
        } else if (std.mem.eql(u8, own, id)) return position;
        position += 1;
    }
}

fn sameString(escaped: []const u8, plain: []const u8) bool {
    if (std.mem.indexOfScalar(u8, escaped, '\\') == null) return std.mem.eql(u8, escaped, plain);
    var out: [256]u8 = undefined;
    return std.mem.eql(u8, json.unescape(escaped, &out) orelse return false, plain);
}

/// The raw value of an object's member.
fn member(object: []const u8, name: []const u8) ?[]const u8 {
    var reader = json.Reader.init(object);
    if (reader.next().kind != .begin_object) return null;
    const value = reader.findKey(name) orelse return null;
    return reader.raw(value);
}

const CallView = struct {
    /// Escaped, without its quotes.
    name: []const u8,
    /// A raw JSON object, or empty.
    arguments: []const u8,
};

/// The next call in a raw array whose opening bracket has been read.
fn nextCall(calls: *json.Reader, scratch: []u8) RenderError!?CallView {
    const token = calls.next();
    if (token.kind == .end_array) return null;
    if (token.kind != .begin_object) return error.BadToolCalls;
    const raw = calls.raw(token) orelse return error.BadToolCalls;
    return try callView(if (member(raw, "function")) |function| (if (function[0] == '{') function else raw) else raw, scratch);
}

/// A checked object with a name and arguments.
fn callView(inner: []const u8, scratch: []u8) RenderError!CallView {
    const name = member(inner, "name") orelse return error.BadToolCalls;
    if (name[0] != '"') return error.BadToolCalls;
    var arguments = member(inner, "arguments") orelse member(inner, "parameters") orelse "";
    if (std.mem.eql(u8, arguments, "null")) arguments = "";
    if (arguments.len != 0 and arguments[0] == '"') {
        // The common form elsewhere: the object, written out in a string.
        const text = json.unescape(arguments[1 .. arguments.len - 1], scratch) orelse
            return if (arguments.len > scratch.len) error.ScratchFull else error.BadToolCalls;
        arguments = trim(text);
        if (arguments.len != 0 and !protocol.validObject(arguments)) return error.BadToolCalls;
    }
    if (arguments.len != 0 and arguments[0] != '{') return error.BadToolCalls;
    return .{ .name = name[1 .. name.len - 1], .arguments = arguments };
}

fn renderCalls(chat: Chat, raw: []const u8, first: []const u8, between: []const u8, sink: anytype) !void {
    if (raw.len == 0) return;
    var calls = json.Reader.init(raw);
    _ = calls.next();
    var lead = first;
    while (try nextCall(&calls, chat.scratch)) |call| {
        try sink.literal(lead);
        lead = between;
        try sink.literal("<tool_call>\n<function=");
        try writeUnescaped(call.name, sink);
        try sink.literal(">\n");
        var arguments = json.Reader.init(call.arguments);
        _ = arguments.next();
        while (true) {
            const key = arguments.next();
            if (key.kind != .string) break;
            try sink.literal("<parameter=");
            try writeUnescaped(arguments.str(key), sink);
            try sink.literal(">\n");
            try writeArgument(chat.dialect, &arguments, arguments.next(), sink);
            try sink.literal("\n</parameter>\n");
        }
        try sink.literal("</function>\n</tool_call>");
    }
}

/// An argument as its template writes it: strings as they are, the rest as
/// JSON, but qwen35's bare values go through Python's str().
fn writeArgument(dialect: Dialect, reader: *json.Reader, value: json.Token, sink: anytype) !void {
    switch (value.kind) {
        .string => return writeUnescaped(reader.str(value), sink),
        .true_ => return sink.data(if (dialect == .qwen35) "True" else "true"),
        .false_ => return sink.data(if (dialect == .qwen35) "False" else "false"),
        .null_ => return sink.data(if (dialect == .qwen35) "None" else "null"),
        else => return writeJson(reader.raw(value) orelse return error.BadToolCalls, sink),
    }
}

/// The text of an escaped JSON string.
fn writeUnescaped(raw: []const u8, sink: anytype) !void {
    var i: usize = 0;
    while (i < raw.len) {
        const run = std.mem.indexOfScalarPos(u8, raw, i, '\\') orelse raw.len;
        if (run != i) try sink.data(raw[i..run]);
        if (run == raw.len) return;
        var out: [4]u8 = undefined;
        const end = escapeEnd(raw, run);
        // Half a surrogate pair names no character.
        try sink.data(json.unescape(raw[run..end], &out) orelse "\u{FFFD}");
        i = end;
    }
}

fn escapeEnd(raw: []const u8, at: usize) usize {
    if (raw[at + 1] != 'u') return at + 2;
    const pair = raw.len - at >= 12 and (raw[at + 2] | 32) == 'd' and (raw[at + 3] == '8' or raw[at + 3] == '9' or (raw[at + 3] | 32) == 'a' or (raw[at + 3] | 32) == 'b') and
        raw[at + 6] == '\\' and raw[at + 7] == 'u' and (raw[at + 8] | 32) == 'd' and ((raw[at + 9] | 32) >= 'c' and (raw[at + 9] | 32) <= 'f');
    return at + @as(usize, if (pair) 12 else 6);
}

/// Checked JSON as Python's json.dumps(ensure_ascii=False) spaces and
/// escapes it, which is what the templates' tojson is.
pub fn writeJson(raw: []const u8, sink: anytype) !void {
    var i: usize = 0;
    while (i < raw.len) {
        switch (raw[i]) {
            ' ', '\t', '\r', '\n' => i += 1,
            ',' => {
                try sink.data(", ");
                i += 1;
            },
            ':' => {
                try sink.data(": ");
                i += 1;
            },
            '"' => {
                try sink.data("\"");
                i += 1;
                while (raw[i] != '"') {
                    const run = std.mem.indexOfAnyPos(u8, raw, i, "\\\"").?;
                    if (run != i) {
                        try sink.data(raw[i..run]);
                        i = run;
                        continue;
                    }
                    const end = escapeEnd(raw, i);
                    var out: [4]u8 = undefined;
                    try writeEscaped(json.unescape(raw[i..end], &out) orelse "\u{FFFD}", sink);
                    i = end;
                }
                try sink.data("\"");
                i += 1;
            },
            else => {
                const end = std.mem.indexOfAnyPos(u8, raw, i + 1, " \t\r\n,:\"{}[]") orelse raw.len;
                try sink.data(raw[i..end]);
                i = end;
            },
        }
    }
}

fn writeEscaped(char: []const u8, sink: anytype) !void {
    const c = char[0];
    const short: []const u8 = switch (c) {
        '"' => "\\\"",
        '\\' => "\\\\",
        '\n' => "\\n",
        '\r' => "\\r",
        '\t' => "\\t",
        0x08 => "\\b",
        0x0c => "\\f",
        else => {
            if (c >= 0x20) return sink.data(char);
            const digits = "0123456789abcdef";
            return sink.data(&.{ '\\', 'u', '0', '0', digits[c >> 4], digits[c & 15] });
        },
    };
    try sink.data(short);
}

/// Spaces off both ends as Python's strip() takes them, Unicode's included.
fn trim(text: []const u8) []const u8 {
    return trimEnd(trimStart(text));
}

fn trimEnd(text: []const u8) []const u8 {
    var out = text;
    while (out.len != 0) {
        var at = out.len - 1;
        while (at > 0 and out[at] & 0xc0 == 0x80) at -= 1;
        var end = at;
        if (!isSpace(unicode.decode(out, &end)) or end != out.len) break;
        out = out[0..at];
    }
    return out;
}

fn trimStart(text: []const u8) []const u8 {
    var at: usize = 0;
    while (at < text.len) {
        var end = at;
        if (!isSpace(unicode.decode(text, &end))) break;
        at = end;
    }
    return text[at..];
}

fn isSpace(cp: u21) bool {
    return if (cp < 0x80) cp == ' ' or (cp >= 9 and cp <= 13) or (cp >= 0x1c and cp <= 0x1f) else unicode.isWhiteSpace(cp);
}

/// The rendered conversation as one string, for people and for tests.
pub const TextSink = struct {
    out: []u8,
    len: usize = 0,

    pub fn literal(self: *TextSink, text: []const u8) error{TextFull}!void {
        if (text.len > self.out.len - self.len) return error.TextFull;
        @memcpy(self.out[self.len..][0..text.len], text);
        self.len += text.len;
    }
    pub fn data(self: *TextSink, text: []const u8) error{TextFull}!void {
        return self.literal(text);
    }
    /// As the template has it, before the marker is spread over the tokens.
    pub fn picture(self: *TextSink, _: usize, _: usize) error{TextFull}!void {
        return self.literal(vision_start ++ "<|image_pad|>" ++ vision_end);
    }
    pub fn body(_: *TextSink, _: usize) error{TextFull}!bool {
        return false;
    }
};

// ── Tokens ──────────────────────────────────────────────────────────────────

/// Every marker in the two templates that is one token.
pub const markers = [_][]const u8{ "<|im_start|>", "<|im_end|>", "<think>", "</think>", "<tool_call>", "</tool_call>", "<tool_response>", "</tool_response>" };

/// Around a picture's tokens. Not among `markers`, for the templates' own
/// text never holds them.
pub const vision_start = "<|vision_start|>";
pub const vision_end = "<|vision_end|>";

/// Renders into tokens. `Codec` has
///   encode(text, out: []u32) !usize
///   special(text) ?u32
/// `text` holds the longest text between two markers. An earlier answer can
/// be given as the very tokens the model wrote: `own` is asked for each. It
/// also gives a picture's tokens, where it can: picture(index, k) ![2]u32,
/// the first and how many, counting up.
pub fn TokenSink(comptime Codec: type, comptime Own: type) type {
    return struct {
        const Self = @This();
        codec: *Codec,
        own: Own,
        out: []u32,
        count: usize = 0,
        text: []u8,
        text_len: usize = 0,

        pub fn data(self: *Self, bytes: []const u8) !void {
            if (bytes.len > self.text.len - self.text_len) return error.TextFull;
            @memcpy(self.text[self.text_len..][0..bytes.len], bytes);
            self.text_len += bytes.len;
        }

        pub fn literal(self: *Self, bytes: []const u8) !void {
            var rest = bytes;
            while (std.mem.indexOfScalar(u8, rest, '<')) |at| {
                const marker = for (markers) |marker| {
                    if (std.mem.startsWith(u8, rest[at..], marker)) break marker;
                } else {
                    try self.data(rest[0 .. at + 1]);
                    rest = rest[at + 1 ..];
                    continue;
                };
                try self.data(rest[0..at]);
                rest = rest[at + marker.len ..];
                // A model without the token reads the marker as plain text.
                if (self.codec.special(marker)) |id| {
                    try self.tokens(&.{id});
                } else if (marker[1] == '|') {
                    return error.MissingSpecialToken;
                } else try self.data(marker);
            }
            try self.data(rest);
        }

        pub fn tokens(self: *Self, ids: []const u32) !void {
            try self.flush();
            if (ids.len > self.out.len - self.count) return error.TokenCapacity;
            @memcpy(self.out[self.count..][0..ids.len], ids);
            self.count += ids.len;
        }

        pub fn picture(self: *Self, index: usize, k: usize) !void {
            if (!@hasDecl(Own, "picture")) return error.NoVision;
            const run: [2]u32 = try self.own.picture(index, k);
            try self.tokens(&.{self.codec.special(vision_start) orelse return error.MissingSpecialToken});
            if (run[1] > self.out.len - self.count) return error.TokenCapacity;
            for (self.out[self.count..][0..run[1]], run[0]..) |*token, id| token.* = @intCast(id);
            self.count += run[1];
            try self.tokens(&.{self.codec.special(vision_end) orelse return error.MissingSpecialToken});
        }

        pub fn body(self: *Self, index: usize) !bool {
            return self.own.body(self, index);
        }

        pub fn flush(self: *Self) !void {
            if (self.text_len == 0) return;
            self.count += try self.codec.encode(self.text[0..self.text_len], self.out[self.count..]);
            self.text_len = 0;
        }
    };
}

/// Render every answer from its text.
pub const NoOwnTokens = struct {
    pub fn body(_: NoOwnTokens, _: anytype, _: usize) !bool {
        return false;
    }
};

pub fn encode(chat: Chat, codec: anytype, text: []u8, out: []u32) !usize {
    var sink: TokenSink(@TypeOf(codec.*), NoOwnTokens) = .{ .codec = codec, .own = .{}, .out = out, .text = text };
    try render(chat, &sink);
    try sink.flush();
    return sink.count;
}

/// The byte-level BPE codec of a Qwen GGUF, over indexes the caller built.
/// Text is cut where the model's own expression cuts it, Unicode letters and
/// marks included, then handed to zpm's tokenizer piece by piece.
pub fn QwenCodec(comptime Vocabulary: type, comptime Merges: type) type {
    return struct {
        const Self = @This();
        source: gguf.Source,
        vocabulary: *const Vocabulary,
        merges: *const Merges,

        pub fn encode(self: *const Self, text: []const u8, out: []u32) !usize {
            var count: usize = 0;
            var at: usize = 0;
            while (at < text.len) {
                const len = pieceLength(text[at..]);
                count = try bpe.encodePiece(self.source, self.vocabulary, self.merges, text[at..][0..len], out, count);
                at += len;
            }
            return count;
        }
        pub fn special(self: *const Self, text: []const u8) ?u32 {
            return self.vocabulary.lookup(self.source, text);
        }
        /// The bytes of one token; none for a control token.
        pub fn decode(self: *const Self, id: u32, out: []u8) ![]const u8 {
            var scratch: [max_token_bytes]u8 = undefined;
            const decoded = try bpe.decodeToken(self.source, self.vocabulary, id, &scratch, out);
            return out[0..decoded.bytes_written];
        }
        pub fn size(self: *const Self) usize {
            return self.vocabulary.count;
        }
    };
}
pub const max_token_bytes = 512;

/// BPE takes the square of a piece's length. No word is this long; a run
/// that is gets cut, where the model's own tokenizer would not.
const max_piece = 1024;

/// (?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}|
///  ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
pub fn pieceLength(text: []const u8) usize {
    if (text[0] == '\'' and text.len >= 2) {
        const second = std.ascii.toLower(text[1]);
        if (second == 's' or second == 't' or second == 'm' or second == 'd') return 2;
        if (text.len >= 3) {
            const third = std.ascii.toLower(text[2]);
            if ((second == 'l' and third == 'l') or (second == 'v' and third == 'e') or (second == 'r' and third == 'e')) return 3;
        }
    }
    const first = classAt(text, 0);
    const second: Scalar = if (first.end < text.len) classAt(text, first.end) else .{ .class = .none, .end = first.end };
    if (first.class == .letter or first.class == .mark) return runOf(text, first.end, letterOrMark);
    if (first.class == .number) return first.end;
    if (first.class != .newline and (second.class == .letter or second.class == .mark)) return runOf(text, second.end, letterOrMark);
    if (first.class == .other or (text[0] == ' ' and second.class == .other)) {
        const end = runOf(text, first.end, isOther);
        return if (end >= max_piece) end else runOf(text, end, isNewline);
    }
    var end = first.end;
    var last_newline: usize = if (first.class == .newline) end else 0;
    var last_start: usize = 0;
    while (end < text.len and end < max_piece) {
        const next = classAt(text, end);
        if (next.class != .space and next.class != .newline) break;
        last_start = end;
        end = next.end;
        if (next.class == .newline) last_newline = end;
    }
    if (last_newline != 0) return last_newline;
    // The last space belongs to the word after it.
    return if (end == text.len or last_start == 0) end else last_start;
}

const Class = enum { none, letter, mark, number, space, newline, other };
const Scalar = struct { class: Class, end: usize };

fn letterOrMark(class: Class) bool {
    return class == .letter or class == .mark;
}
fn isOther(class: Class) bool {
    return class == .other;
}
fn isNewline(class: Class) bool {
    return class == .newline;
}

fn runOf(text: []const u8, from: usize, comptime belongs: fn (Class) bool) usize {
    var end = from;
    while (end < text.len and end < max_piece) {
        const next = classAt(text, end);
        if (!belongs(next.class)) break;
        end = next.end;
    }
    return end;
}

fn classAt(text: []const u8, at: usize) Scalar {
    const c = text[at];
    if (c < 0x80) return .{ .end = at + 1, .class = switch (c) {
        'a'...'z', 'A'...'Z' => .letter,
        '0'...'9' => .number,
        '\r', '\n' => .newline,
        ' ', '\t', 0x0b, 0x0c => .space,
        else => .other,
    } };
    var end = at;
    const cp = unicode.decode(text, &end);
    return .{ .end = end, .class = switch (unicode.generalCategory(cp)) {
        .Lu, .Ll, .Lt, .Lm, .Lo => .letter,
        .Mn, .Mc, .Me => .mark,
        .Nd, .Nl, .No => .number,
        else => if (unicode.isWhiteSpace(cp)) .space else .other,
    } };
}

// ── Tool calls the model wrote ──────────────────────────────────────────────

/// In the two forms that reach an app: the tags of Qwen3.5 and its relatives,
/// <function=..> with a <parameter=..> each, and the JSON object of the other
/// families, {"name":..,"arguments":{..}}; each in <tool_call>..</tool_call>.
pub const ToolCalls = struct {
    pub const max_calls = 32;
    pub const max_parameters = 256;
    pub const Parameter = struct { name: []const u8, value: []const u8 };
    pub const Call = struct {
        name: []const u8,
        first: usize,
        count: usize,
        /// The whole object of a call in JSON, which has no parameters here:
        /// its values have types of their own. Else empty.
        json: []const u8 = "",
    };
    pub const Error = error{
        /// The answer ends inside a call: it is still being written, or cut.
        Unfinished,
        Malformed,
        TooManyCalls,
        TooManyParameters,
    };

    /// The answer before its first call.
    content: []const u8 = "",
    /// What follows the last call. The templates ask for nothing there.
    tail: []const u8 = "",
    calls: [max_calls]Call = undefined,
    call_count: usize = 0,
    parameters: [max_parameters]Parameter = undefined,
    parameter_count: usize = 0,

    pub fn list(self: *const ToolCalls) []const Call {
        return self.calls[0..self.call_count];
    }
    pub fn of(self: *const ToolCalls, call: Call) []const Parameter {
        return self.parameters[call.first..][0..call.count];
    }

    /// Slices point into `answer`. No call at all is not an error.
    pub fn parse(self: *ToolCalls, answer: []const u8) Error!void {
        self.call_count = 0;
        self.parameter_count = 0;
        self.tail = "";
        const start = std.mem.indexOf(u8, answer, "<tool_call>") orelse {
            self.content = trim(answer);
            return;
        };
        self.content = trim(answer[0..start]);
        var rest = answer[start..];
        while (true) {
            rest = trimStart(rest);
            if (self.call_count != 0 and !std.mem.startsWith(u8, rest, "<tool_call>")) {
                if (rest.len != 0 and startOf(rest, "<tool_call>")) return error.Unfinished;
                self.tail = trim(rest);
                return;
            }
            rest = trimStart(try expect(rest, "<tool_call>"));
            if (std.mem.startsWith(u8, rest, "{")) {
                if (self.call_count == max_calls) return error.TooManyCalls;
                const end = try objectEnd(rest);
                const name = nameOf(rest[0..end]) orelse return error.Malformed;
                self.calls[self.call_count] = .{ .name = name, .first = self.parameter_count, .count = 0, .json = rest[0..end] };
                rest = try expect(trimStart(rest[end..]), "</tool_call>");
                self.call_count += 1;
                continue;
            }
            rest = try expect(rest, "<function=");
            const name_end = std.mem.indexOfAny(u8, rest, ">\n") orelse return error.Unfinished;
            if (rest[name_end] != '>' or name_end == 0) return error.Malformed;
            if (self.call_count == max_calls) return error.TooManyCalls;
            const call = &self.calls[self.call_count];
            call.* = .{ .name = trim(rest[0..name_end]), .first = self.parameter_count, .count = 0 };
            rest = trimStart(rest[name_end + 1 ..]);
            while (!std.mem.startsWith(u8, rest, "</function>")) {
                rest = try expectOr(rest, "<parameter=", "</function>");
                const key_end = std.mem.indexOfAny(u8, rest, ">\n") orelse return error.Unfinished;
                if (rest[key_end] != '>' or key_end == 0) return error.Malformed;
                const key = trim(rest[0..key_end]);
                rest = rest[key_end + 1 ..];
                const value_end = try valueEnd(rest);
                if (self.parameter_count == max_parameters) return error.TooManyParameters;
                self.parameters[self.parameter_count] = .{ .name = key, .value = oneNewlineOff(rest[0..value_end]) };
                self.parameter_count += 1;
                call.count += 1;
                rest = trimStart(rest[value_end + "</parameter>".len ..]);
            }
            rest = trimStart(rest["</function>".len..]);
            rest = try expect(rest, "</tool_call>");
            self.call_count += 1;
        }
    }

    /// Where the object that `rest` begins with is closed.
    fn objectEnd(rest: []const u8) Error!usize {
        var depth: usize = 0;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) switch (rest[i]) {
            '"' => {
                i += 1;
                while (i < rest.len and rest[i] != '"') : (i += 1) if (rest[i] == '\\') {
                    i += 1;
                };
            },
            '{', '[' => depth += 1,
            '}', ']' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        };
        return error.Unfinished;
    }
    /// The name in the object of a call; null when it is no call.
    fn nameOf(object: []const u8) ?[]const u8 {
        if (!protocol.validObject(object)) return null;
        const name = member(object, "name") orelse return null;
        if (name.len < 3 or name[0] != '"' or std.mem.indexOfScalar(u8, name, '\\') != null) return null;
        const arguments = rawArguments(object);
        if (arguments[0] != '{' and arguments[0] != '"') return null;
        return name[1 .. name.len - 1];
    }
    /// An object, or a string that should hold one.
    fn rawArguments(object: []const u8) []const u8 {
        const own = member(object, "arguments") orelse member(object, "parameters") orelse return "{}";
        return if (std.mem.eql(u8, own, "null") or std.mem.eql(u8, own, "\"\"")) "{}" else own;
    }

    /// A value may hold the closing tag itself. The one that counts is
    /// followed by another parameter or the function's end.
    fn valueEnd(rest: []const u8) Error!usize {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, rest, from, "</parameter>")) |at| {
            const after = trimStart(rest[at + "</parameter>".len ..]);
            if (std.mem.startsWith(u8, after, "<parameter=") or std.mem.startsWith(u8, after, "</function>")) return at;
            if (startOf(after, "<parameter=") or startOf(after, "</function>")) return error.Unfinished;
            from = at + 1;
        }
        return error.Unfinished;
    }

    fn oneNewlineOff(value: []const u8) []const u8 {
        var out = value;
        if (std.mem.startsWith(u8, out, "\n")) out = out[1..];
        if (std.mem.endsWith(u8, out, "\n")) out = out[0 .. out.len - 1];
        return out;
    }

    fn startOf(part: []const u8, whole: []const u8) bool {
        return part.len < whole.len and std.mem.startsWith(u8, whole, part);
    }
    fn expect(rest: []const u8, tag: []const u8) Error![]const u8 {
        if (std.mem.startsWith(u8, rest, tag)) return rest[tag.len..];
        return if (startOf(rest, tag)) error.Unfinished else error.Malformed;
    }
    fn expectOr(rest: []const u8, tag: []const u8, other: []const u8) Error![]const u8 {
        return expect(rest, tag) catch |err| if (startOf(rest, other)) error.Unfinished else err;
    }

    /// The calls as the `tool_calls` of an assistant message. In tags the
    /// model writes every value as text: one becomes JSON of another type
    /// where `tools`, the definitions the request had, does not say string.
    /// Arguments in JSON go out as they are. Malformed: they are a string
    /// that holds no object.
    pub fn writeMessageCalls(self: *const ToolCalls, tools: []const u8, id_prefix: []const u8, out: []u8) error{ Full, Malformed }![]const u8 {
        var w = json.Writer.init(out);
        w.beginArray();
        for (self.list(), 0..) |call, i| {
            w.beginObject();
            var id: [96]u8 = undefined;
            w.field("id", std.fmt.bufPrint(&id, "{s}{d}", .{ id_prefix, i }) catch return error.Full);
            w.field("type", "function");
            w.key("function");
            w.beginObject();
            w.field("name", call.name);
            w.key("arguments");
            if (call.json.len != 0) {
                var arguments = rawArguments(call.json);
                if (arguments[0] == '"') {
                    // Written out behind everything else, then put in place.
                    if (out.len - w.len < 2 * arguments.len) return error.Full;
                    arguments = trim(json.unescape(arguments[1 .. arguments.len - 1], out[out.len - arguments.len ..]) orelse return error.Malformed);
                    if (!protocol.validObject(arguments)) return error.Malformed;
                }
                w.raw(arguments);
            } else {
                w.beginObject();
                const schema = parameterSchema(tools, call.name);
                for (self.of(call)) |parameter| {
                    w.key(parameter.name);
                    const kind = if (schema) |object| (if (member(object, parameter.name)) |own| (if (own[0] == '{') member(own, "type") else null) else null) else null;
                    writeValue(&w, parameter.value, kind);
                }
                w.endObject();
            }
            w.endObject();
            w.endObject();
        }
        w.endArray();
        return if (w.overflow) error.Full else w.bytes();
    }

    fn writeValue(w: *json.Writer, value: []const u8, kind: ?[]const u8) void {
        const bare = trim(value);
        if (kind != null and std.mem.eql(u8, kind.?, "\"string\"")) return w.string(value);
        if (std.mem.eql(u8, bare, "True")) return w.boolean(true);
        if (std.mem.eql(u8, bare, "False")) return w.boolean(false);
        if (std.mem.eql(u8, bare, "None")) return w.null_();
        if (bare.len != 0 and bare[0] != '"' and protocol.validValue(bare)) return w.raw(bare);
        w.string(value);
    }

    fn parameterSchema(tools: []const u8, name: []const u8) ?[]const u8 {
        if (tools.len == 0 or !protocol.validValue(tools)) return null;
        var reader = json.Reader.init(tools);
        if (reader.next().kind != .begin_array) return null;
        while (true) {
            const token = reader.next();
            if (token.kind != .begin_object) return null;
            const raw = reader.raw(token) orelse return null;
            const function = member(raw, "function") orelse raw;
            const own = member(function, "name") orelse continue;
            if (own[0] != '"' or !sameString(own[1 .. own.len - 1], name)) continue;
            const properties = member(member(function, "parameters") orelse return null, "properties") orelse return null;
            return if (properties[0] == '{') properties else null;
        }
    }
};

/// Names an assistant answer by what a later message list shows of it, so
/// an engine can tell its own answer from an edited one: reasoning, content
/// and calls, spaces around them aside. A call reads the same from the
/// model's text as from a message's `tool_calls`.
pub fn answerKey(dialect: Dialect, message: Message, scratch: []u8) ?u64 {
    var sink: HashSink = .{};
    const body = if (dialect == .qwen35) splitQwen35(message) else Body{ .reasoning = trim(message.reasoning orelse ""), .content = trim(message.content) };
    sink.part(1, body.reasoning);
    if (message.tool_calls.len == 0) {
        var calls: ToolCalls = .{};
        calls.parse(body.content) catch {
            sink.part(2, body.content);
            return sink.hash.final();
        };
        sink.part(2, calls.content);
        for (calls.list()) |call| {
            if (call.json.len != 0) {
                keyOfCall(dialect, callView(call.json, scratch) catch return null, &sink) catch return null;
                continue;
            }
            sink.part(3, call.name);
            for (calls.of(call)) |parameter| {
                sink.part(4, parameter.name);
                sink.part(5, parameter.value);
            }
        }
        if (calls.tail.len != 0) sink.part(6, calls.tail);
        return sink.hash.final();
    }
    if (!protocol.validValue(message.tool_calls)) return null;
    sink.part(2, body.content);
    var calls = json.Reader.init(message.tool_calls);
    if (calls.next().kind != .begin_array) return null;
    while (nextCall(&calls, scratch) catch return null) |call| keyOfCall(dialect, call, &sink) catch return null;
    return sink.hash.final();
}

fn keyOfCall(dialect: Dialect, call: CallView, sink: *HashSink) !void {
    sink.part(3, "");
    try writeUnescaped(call.name, sink);
    var arguments = json.Reader.init(call.arguments);
    _ = arguments.next();
    while (true) {
        const key = arguments.next();
        if (key.kind != .string) break;
        sink.part(4, "");
        try writeUnescaped(arguments.str(key), sink);
        sink.part(5, "");
        try writeArgument(dialect, &arguments, arguments.next(), sink);
    }
}

const HashSink = struct {
    hash: std.hash.Wyhash = .init(0x51),
    fn part(self: *HashSink, kind: u8, text: []const u8) void {
        // 0xff never occurs in UTF-8, so parts cannot run into each other.
        self.hash.update(&.{ 0xff, kind });
        self.hash.update(text);
    }
    fn data(self: *HashSink, text: []const u8) error{}!void {
        self.hash.update(text);
    }
};
