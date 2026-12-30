//! Finding the tool calls in a finished answer.
//!
//! A call is taken only where a model puts one: starting on its own line, or
//! right behind a finished sentence ("I fix both:<tool_call>"), outside code, with nothing but further calls after it. The same
//! characters quoted, indented as code, inside a fence, or followed by more
//! prose are text and stay text. When a call is broken, nothing inside it is
//! looked at either: a file being written may itself contain an example.
//!
//! Repair accepts other known spellings and a missing end tag after a
//! complete argument. It never completes an argument that was cut off: half
//! a path or half a command can mean something else. When the answer reached
//! its longest length inside a call, the calls before that one stand, and
//! `Parser.cut` says which one was not finished.
//!
//! Whatever is found here still goes through the policy.
const std = @import("std");
const chat_encode = @import("chat_encode");
const protocol = @import("engine_protocol");
const pull = @import("json_pull");
const json = @import("json.sig");
const registry = @import("registry.sig");
const Tool = registry.Tool;

pub const max_calls = chat_encode.ToolCalls.max_calls;

pub const Call = struct {
    name: []const u8,
    /// JSON as written or built; not yet checked or canonical.
    arguments: []const u8,
    repaired: bool,
};

pub const Answer = struct {
    text: []const u8,
    /// False when the model was cut off by a limit or a cancel.
    complete: bool = true,
};

/// The call an answer ended in.
pub const Cut = struct {
    /// Empty when it ended before the name.
    name: []const u8 = "",
    /// Its argument `path`, if that one was whole.
    path: []const u8 = "",
};

/// About 14 KB, plus `scratch` of the caller.
pub const Parser = struct {
    native: chat_encode.ToolCalls = .{},
    calls: [max_calls]Call = undefined,
    count: usize = 0,
    /// The answer without its calls: what the user sees.
    content: []const u8 = "",
    /// Set when the answer tried to call a tool and it could not be read:
    /// a sentence for the model.
    problem: ?[]const u8 = null,
    /// The answer was cut off inside this call. `list` has the whole ones
    /// before it.
    cut: ?Cut = null,
    scratch: []u8 = &.{},
    used: usize = 0,

    pub fn list(self: *const Parser) []const Call {
        return self.calls[0..self.count];
    }

    /// Results point into `answer.text` and `scratch`.
    pub fn parse(self: *Parser, answer: Answer, tools: []const Tool, repair: bool, scratch: []u8) void {
        self.count = 0;
        self.problem = null;
        self.cut = null;
        self.scratch = scratch;
        self.used = 0;
        self.content = trim(answer.text);
        var lines: Lines = .{ .text = answer.text };
        while (lines.nextCall(repair)) |at| {
            self.count = 0;
            self.used = 0;
            switch (self.series(answer.text[at..], answer.complete, tools, repair)) {
                .calls => {
                    self.content = trim(answer.text[0..at]);
                    return;
                },
                // An example in the middle of an explanation.
                .prose => |left| lines.skipTo(answer.text.len - left),
                .broken => |why| {
                    self.count = 0;
                    self.content = trim(answer.text[0..at]);
                    self.problem = why;
                    return;
                },
                .unfinished => |what| {
                    self.content = trim(answer.text[0..at]);
                    self.cut = what;
                    return;
                },
            }
        }
        self.count = 0;
        if (!answer.complete) {
            // Not even the opening is whole. (A shorter piece may be text.)
            const start = if (std.mem.findScalarLast(u8, answer.text, '\n')) |at| at + 1 else 0;
            const line = trimStart(answer.text[start..]);
            if (lines.fence == 0 and line.len >= 5 and opening(line) and (repair or std.mem.startsWith(u8, line, "<tool"))) {
                self.content = trim(answer.text[0..start]);
                self.cut = .{};
            }
            return;
        }
        if (repair and answer.complete) self.bare(answer.text, tools);
    }

    const Series = union(enum) {
        calls,
        /// Bytes left after the last good call.
        prose: usize,
        broken: []const u8,
        /// The answer ends inside this one; those before it are whole.
        unfinished: Cut,
    };

    fn series(self: *Parser, text: []const u8, complete: bool, tools: []const Tool, repair: bool) Series {
        var rest = trimStart(text);
        while (rest.len > 0) {
            if (cut(rest, "<tool_call>")) |after| {
                const inner = trimStart(after);
                if (inner.len > 0 and inner[0] == '{') {
                    const end = valueLength(inner) orelse return if (!complete and open(inner)) .{ .unfinished = self.partOf(inner) } else .{ .broken = bad_json };
                    if (!self.object(inner[0..end], !std.mem.startsWith(u8, inner, "{\"name\""))) return if (complete) .{ .broken = bad_json } else if (self.halfObject(inner[0..end])) |what| .{ .unfinished = what } else .{ .broken = bad_json };
                    const tail = trimStart(inner[end..]);
                    // (its arguments are whole, whatever is missing behind them)
                    rest = cut(tail, "</tool_call>") orelse if ((tail.len == 0 and repair) or (!complete and std.mem.startsWith(u8, "</tool_call>", tail))) "" else return .{ .broken = bad_end };
                    rest = trimStart(rest);
                    continue;
                }
                self.native.parse(rest) catch |err| {
                    if (err == error.Unfinished and !complete) return self.unfinished(rest, tools);
                    if (err != error.Unfinished or !repair or !complete) return .{ .broken = if (err == error.TooManyCalls or err == error.TooManyParameters) "Too many calls or arguments at once." else bad_form };
                    // Only the end tags are missing?
                    const closed = self.close(trimEnd(rest)) orelse return .{ .broken = bad_end };
                    self.native.parse(closed) catch return .{ .broken = bad_end };
                    if (!self.takeNative(tools, true)) return .{ .broken = too_long };
                    rest = "";
                    continue;
                };
                if (!self.takeNative(tools, false)) return .{ .broken = too_long };
                rest = self.native.tail;
            } else if (repair and std.mem.startsWith(u8, rest, "<function=")) {
                rest = trimStart(self.unwrapped(rest, tools) orelse return if (complete) .{ .broken = bad_form } else self.half(rest));
                rest = trimStart(cut(rest, "</tool_call>") orelse if (!complete and std.mem.startsWith(u8, "</tool_call>", rest)) "" else rest);
            } else if (repair and std.mem.startsWith(u8, rest, "[TOOL_CALLS]")) {
                const inner = trimStart(rest["[TOOL_CALLS]".len..]);
                if (!complete) if (self.halfBracket(inner)) |what| return .{ .unfinished = what };
                rest = trimStart(self.bracket(inner) orelse return .{ .broken = bad_json });
            } else if (!complete and opening(rest)) {
                return .{ .unfinished = .{} };
            } else return if (self.count > 0) .{ .prose = rest.len } else .{ .broken = bad_form };
        }
        return .calls;
    }

    const bad_form = "The tool call was not in the right form and nothing was run. Write it exactly as the tool instructions show.";
    const bad_json = "The tool call is not valid JSON with a name and arguments. Nothing was run.";
    const bad_end = "The tool call has no end. Nothing was run. Write the whole call again.";
    const too_long = "The tool call is too long. Nothing was run.";

    /// The answer ended inside one of these calls, in tags: the whole ones
    /// are taken, and of the last one what is known.
    fn unfinished(self: *Parser, text: []const u8, tools: []const Tool) Series {
        // All that is missing is the very end: its arguments are whole.
        var whole = trimEnd(text);
        const tag = "</tool_call>";
        var n: usize = tag.len - 1;
        while (n > 0) : (n -= 1) if (std.mem.endsWith(u8, whole, tag[0..n])) {
            whole = trimEnd(whole[0 .. whole.len - n]);
            break;
        };
        if (std.mem.endsWith(u8, whole, "</function>")) {
            const mark = self.used;
            if (self.keep(&.{ whole, tag })) |closed| {
                if (self.native.parse(closed)) |_| {
                    return if (self.takeNative(tools, true)) .calls else .{ .broken = too_long };
                } else |_| self.used = mark;
            }
            self.native.parse(text) catch {};
        }
        if (!self.takeNative(tools, false)) return .{ .broken = too_long };
        // Behind the last whole one.
        var from: usize = 0;
        for (self.native.list()) |call| {
            from = @max(from, endIn(text, call.name));
            if (call.json.len != 0) from = @max(from, endIn(text, call.json));
            for (self.native.of(call)) |p| from = @max(from, endIn(text, p.value));
        }
        const at = std.mem.findPos(u8, text, from, "<tool_call>") orelse return .{ .unfinished = .{} };
        return .{ .unfinished = self.partOf(text[at + "<tool_call>".len ..]) };
    }
    fn endIn(text: []const u8, piece: []const u8) usize {
        const start = @intFromPtr(piece.ptr) -| @intFromPtr(text.ptr);
        return if (start + piece.len > text.len) 0 else start + piece.len;
    }

    /// <function=name>... without its wrapper, in an answer that was cut.
    fn half(self: *Parser, text: []const u8) Series {
        const name_end = std.mem.findScalar(u8, text, '>') orelse return .{ .unfinished = .{} };
        const inner = trimStart(text[name_end + 1 ..]);
        if (inner.len > 0 and inner[0] == '{') {
            const end = valueLength(inner) orelse return if (open(inner)) .{ .unfinished = self.partOf(text) } else .{ .broken = bad_json };
            if (!std.mem.startsWith(u8, "</function>", trimStart(inner[end..])) or !self.push(trim(text["<function=".len..name_end]), inner[0..end], true)) return .{ .broken = bad_form };
            return .calls;
        }
        const mark = self.used;
        defer self.used = mark;
        const whole = self.keep(&.{ "<tool_call>", text }) orelse return .{ .broken = too_long };
        self.native.parse(whole) catch |err| if (err == error.Unfinished) return .{ .unfinished = self.partOf(text) };
        return .{ .broken = bad_form };
    }

    /// The last call behind [TOOL_CALLS] in an answer that was cut; null when
    /// it is whole, or no call at all.
    fn halfBracket(self: *Parser, text: []const u8) ?Cut {
        if (text.len == 0) return .{};
        if (text[0] != '[') {
            const at = std.mem.findScalar(u8, text, '{') orelse return if (registry.validName(trim(text))) .{ .name = trim(text) } else null;
            if (!open(text[at..]) or !registry.validName(trim(text[0..at]))) return null;
            var what = self.partOf(text[at..]);
            what.name = trim(text[0..at]);
            return what;
        }
        if (!open(text)) return null;
        var rest = trimStart(text[1..]);
        while (rest.len > 0 and rest[0] == '{') {
            const end = valueLength(rest) orelse break;
            if (!self.object(rest[0..end], true)) return null;
            rest = trimStart(rest[end..]);
            rest = trimStart(cut(rest, ",") orelse rest);
        }
        return self.partOf(rest);
    }

    /// A whole object whose arguments are a text that stops in the middle: so
    /// the answers of outside services come.
    fn halfObject(self: *Parser, raw: []const u8) ?Cut {
        const arguments = json.get(raw, "arguments") orelse return null;
        if (arguments[0] != '"') return null;
        const text = json.string(arguments, self.scratch[self.used..]) orelse return null;
        self.used += text.len;
        if (!open(trimStart(text)) and trim(text).len != 0) return null;
        var what = self.partOf(text);
        var name: []const u8 = json.get(raw, "name") orelse return null;
        name = std.mem.trim(u8, name, "\"");
        what.name = if (registry.validName(name)) name else "";
        return what;
    }

    /// What can be known of a call that was not finished.
    fn partOf(self: *Parser, text: []const u8) Cut {
        var what: Cut = .{};
        const start = trimStart(text);
        if (cut(start, "<function=")) |after| {
            const end = std.mem.findScalar(u8, after, '>') orelse return .{};
            if (!registry.validName(trim(after[0..end]))) return .{};
            what.name = trim(after[0..end]);
            const mark = "<parameter=path>";
            // (the first arguments: what a file has in it is none)
            if (std.mem.find(u8, after, mark)) |at| {
                const value = after[at + mark.len ..];
                if (std.mem.find(u8, value, "</parameter>")) |n| what.path = short(value[0..n]);
            }
            const inner = trimStart(after[end + 1 ..]);
            if (inner.len > 0 and inner[0] == '{') what.path = self.member(inner, "path");
            return what;
        }
        const name = self.member(start, "name");
        if (registry.validName(name)) what.name = name;
        what.path = self.member(start, "path");
        return what;
    }
    /// The text of a member in an object that is not whole; empty when it is
    /// not there, or not whole itself.
    fn member(self: *Parser, text: []const u8, comptime key: []const u8) []const u8 {
        const at = std.mem.find(u8, text, "\"" ++ key ++ "\"") orelse return "";
        const colon = trimStart(text[at + key.len + 2 ..]);
        const value = trimStart(cut(colon, ":") orelse return "");
        if (value.len == 0 or value[0] != '"') return "";
        var i: usize = 1;
        while (i < value.len and value[i] != '"') : (i += 1) if (value[i] == '\\') {
            i += 1;
        };
        if (i >= value.len) return "";
        const said = json.string(value[0 .. i + 1], self.scratch[self.used..]) orelse return "";
        self.used += said.len;
        return short(said);
    }
    /// A name for one line, or none.
    fn short(text: []const u8) []const u8 {
        const said = trim(text);
        return if (said.len > 260 or std.mem.findScalar(u8, said, '\n') != null) "" else said;
    }

    /// Append the missing end tags, provided the last argument is whole.
    fn close(self: *Parser, text: []const u8) ?[]const u8 {
        const tail = if (std.mem.endsWith(u8, text, "</parameter>")) "</function></tool_call>" else if (std.mem.endsWith(u8, text, "</function>")) "</tool_call>" else return null;
        return self.keep(&.{ text, tail });
    }

    /// <function=name>...</function> without its wrapper; what follows it.
    fn unwrapped(self: *Parser, text: []const u8, tools: []const Tool) ?[]const u8 {
        const name_end = std.mem.findScalar(u8, text, '>') orelse return null;
        const inner = trimStart(text[name_end + 1 ..]);
        if (inner.len > 0 and inner[0] == '{') {
            const end = valueLength(inner) orelse return null;
            const rest = cut(trimStart(inner[end..]), "</function>") orelse return null;
            if (!self.push(trim(text["<function=".len..name_end]), inner[0..end], true)) return null;
            return rest;
        }
        // An argument may itself contain the end tag.
        var from: usize = 0;
        for (0..16) |_| {
            const at = std.mem.findPos(u8, text, from, "</function>") orelse return null;
            const end = at + "</function>".len;
            const mark = self.used;
            const whole = self.keep(&.{ "<tool_call>", text[0..end], "</tool_call>" }) orelse return null;
            if (self.native.parse(whole)) |_| {
                return if (self.takeNative(tools, true)) text[end..] else null;
            } else |_| self.used = mark;
            from = end;
        }
        return null;
    }

    /// [TOOL_CALLS][{"name":..,"arguments":..}] or [TOOL_CALLS]name{...}
    fn bracket(self: *Parser, text: []const u8) ?[]const u8 {
        if (text.len == 0) return null;
        if (text[0] == '[') {
            const end = valueLength(text) orelse return null;
            var it: json.Items = .init(text[0..end]);
            while (it.next()) |item| if (!self.object(item, true)) return null;
            return text[end..];
        }
        const at = std.mem.findScalar(u8, text, '{') orelse return null;
        const end = valueLength(text[at..]) orelse return null;
        const name = trim(text[0..at]);
        if (!registry.validName(name) or !self.push(name, text[at..][0..end], true)) return null;
        return text[at + end ..];
    }

    /// The whole answer is one JSON call with no wrapper at all. Taken only
    /// for tools that change nothing and are ours.
    fn bare(self: *Parser, text: []const u8, tools: []const Tool) void {
        const all = trim(text);
        if (all.len == 0 or all[0] != '{' or (valueLength(all) orelse return) != all.len) return;
        var it: json.Members = .init(all);
        while (it.next()) |m| if (!eql(m.key, "name") and !eql(m.key, "arguments") and !eql(m.key, "parameters")) return;
        if (!self.object(all, true)) return;
        const e = for (tools) |*tool| {
            if (eql(tool.name, self.calls[0].name)) break tool.effects;
        } else registry.Effects{ .external = true };
        if (e.writes or e.runs_code or e.external or e.sends_image or e.real_shell) {
            self.count = 0;
            return;
        }
        self.content = "";
    }

    /// {"name": "...", "arguments": {...}}
    fn object(self: *Parser, raw: []const u8, repaired: bool) bool {
        if (raw.len == 0 or raw[0] != '{') return false;
        const name_raw = json.get(raw, "name") orelse return false;
        if (name_raw.len < 3 or name_raw[0] != '"') return false;
        const name = name_raw[1 .. name_raw.len - 1];
        if (!registry.validName(name)) return false;
        var arguments = json.get(raw, "arguments") orelse json.get(raw, "parameters") orelse "{}";
        if (arguments[0] == '"') {
            // JSON inside a JSON string, as some APIs have it.
            const space = self.scratch[self.used..];
            const text = json.string(arguments, space) orelse return false;
            self.used += text.len;
            arguments = trim(text);
            if (!protocol.validObject(arguments)) return false;
        }
        if (arguments[0] != '{') return false;
        return self.push(name, arguments, repaired);
    }

    fn takeNative(self: *Parser, tools: []const Tool, repaired: bool) bool {
        for (self.native.list()) |call| {
            // (behind one in tags; at the start `series` reads it)
            if (call.json.len != 0) {
                if (!self.object(call.json, repaired or !std.mem.startsWith(u8, call.json, "{\"name\""))) return false;
                continue;
            }
            const schema: []const u8 = for (tools) |*tool| {
                if (eql(tool.name, call.name)) break tool.parameters;
            } else "{}";
            const properties = json.get(schema, "properties") orelse "{}";
            var w = json.Writer.init(self.scratch[self.used..]);
            w.beginObject();
            for (self.native.of(call)) |parameter| {
                w.key(parameter.name);
                const own = json.get(properties, parameter.name) orelse "{}";
                typed(&w, parameter.value, json.get(own, "type"));
            }
            w.endObject();
            if (w.overflow) return false;
            self.used += w.len;
            if (!self.push(call.name, w.bytes(), repaired)) return false;
        }
        return true;
    }

    /// Every value arrives as text; the schema says what it is.
    fn typed(w: *json.Writer, value: []const u8, kind: ?[]const u8) void {
        const bare_text = trim(value);
        if (kind) |k| if (std.mem.find(u8, k, "\"string\"") != null) return w.string(value);
        if (eql(bare_text, "True")) return w.boolean(true);
        if (eql(bare_text, "False")) return w.boolean(false);
        if (eql(bare_text, "None")) return w.null_();
        if (bare_text.len > 0 and protocol.validValue(bare_text)) return w.raw(bare_text);
        w.string(value);
    }

    fn push(self: *Parser, name: []const u8, arguments: []const u8, repaired: bool) bool {
        if (self.count == max_calls) return false;
        self.calls[self.count] = .{ .name = name, .arguments = arguments, .repaired = repaired };
        self.count += 1;
        return true;
    }

    fn keep(self: *Parser, parts: []const []const u8) ?[]const u8 {
        const start = self.used;
        for (parts) |part| {
            if (part.len > self.scratch.len - self.used) {
                self.used = start;
                return null;
            }
            @memcpy(self.scratch[self.used..][0..part.len], part);
            self.used += part.len;
        }
        return self.scratch[start..self.used];
    }
};

/// Lines outside Markdown code that begin with a call's opening.
const Lines = struct {
    text: []const u8,
    at: usize = 0,
    fence: u8 = 0,
    fence_len: usize = 0,

    fn nextCall(self: *Lines, repair: bool) ?usize {
        while (self.at < self.text.len) {
            const start = self.at;
            const end = std.mem.findScalarPos(u8, self.text, start, '\n') orelse self.text.len;
            self.at = @min(end + 1, self.text.len);
            const line = self.text[start..end];
            const indent = std.mem.findNone(u8, line, " \r") orelse continue;
            const body = line[indent..];
            const c = body[0];
            if (c == '`' or c == '~') {
                const run = std.mem.findNone(u8, body, body[0..1]) orelse body.len;
                if (self.fence == 0) {
                    // Fewer than three, or closed on the same line: code
                    // within a sentence, which a call may follow.
                    if (run >= 3 and (c == '~' or std.mem.findScalar(u8, body[run..], '`') == null)) {
                        self.fence = c;
                        self.fence_len = run;
                        continue;
                    }
                } else {
                    if (self.fence == c and run >= self.fence_len and trim(body[run..]).len == 0) self.fence = 0;
                    continue;
                }
            }
            // Four blanks or a tab make a line code.
            if (self.fence != 0 or indent > 3) continue;
            if (std.mem.startsWith(u8, body, "<tool_call>")) return start + indent;
            if (behind(body)) |at| return start + indent + at;
            if (!repair) continue;
            if (std.mem.startsWith(u8, body, "[TOOL_CALLS]")) return start + indent;
            // Behind a <tool_call> that was itself only quoted, this is the
            // rest of the quotation.
            if (std.mem.startsWith(u8, body, "<function=") and !std.mem.endsWith(u8, trimEnd(self.text[0..start]), "<tool_call>")) return start + indent;
        }
        return null;
    }
    /// A call that goes on behind the words of a line. It has to begin like
    /// one; quoted, in code, or as a word of a sentence it is text.
    fn behind(line: []const u8) ?usize {
        if (line[0] == '>') return null;
        var from: usize = 0;
        while (std.mem.findPos(u8, line, from, "<tool_call>")) |at| : (from = at + 1) {
            const before = line[0..at];
            if (std.mem.countScalar(u8, before, '`') % 2 != 0) continue;
            // (at the end of the line its form follows on the next one)
            const inner = trimStart(line[at + "<tool_call>".len ..]);
            if (inner.len != 0 and inner[0] != '{' and !std.mem.startsWith(u8, inner, "<function=")) continue;
            const words = trimEnd(before);
            if (words.len == 0) continue;
            const last = words[words.len - 1];
            const opens = std.mem.findScalar(u8, "([{<\"'`=|", last) != null or for ([_][]const u8{ "\u{201c}", "\u{2018}", "\u{ab}", "\u{201e}" }) |q| {
                if (std.mem.endsWith(u8, words, q)) break true;
            } else false;
            if (opens) continue;
            const ended = std.mem.findScalar(u8, ".:!?;)*", last) != null or std.mem.endsWith(u8, words, "\u{2026}") or std.mem.endsWith(u8, words, "\u{3002}") or std.mem.endsWith(u8, words, "\u{ff1a}");
            if (ended or words.len == before.len) return at;
        }
        return null;
    }
    fn skipTo(self: *Lines, at: usize) void {
        self.at = at;
    }
};

/// How much of an answer still being written can be shown: up to a line that
/// opens a call, or that may turn out to.
pub fn visible(text: []const u8, repair: bool) []const u8 {
    var lines: Lines = .{ .text = text };
    if (lines.nextCall(repair)) |at| return trimEnd(text[0..at]);
    if (lines.fence != 0) return text;
    const start = if (std.mem.findScalarLast(u8, text, '\n')) |at| at + 1 else 0;
    const line = trimStart(text[start..]);
    if (line.len > 0) for ([_][]const u8{ "<tool_call>", "<function=", "[TOOL_CALLS]" }) |mark| {
        if (std.mem.startsWith(u8, mark, line)) return text[0..start];
    };
    return text;
}

/// Where the calls begin that a model wrote at the very end of its thinking,
/// which it forgot to close (Qwen does so at times). Only for a turn that
/// stopped by itself and has no answer. Null: it ends with no call.
pub fn inThinking(thinking: []const u8) ?usize {
    const opens = "<tool_call>";
    var at: ?usize = null;
    var rest = trimEnd(thinking);
    while (std.mem.endsWith(u8, rest, "</tool_call>")) {
        const from = std.mem.findLast(u8, rest, opens) orelse break;
        at = from;
        rest = trimEnd(rest[0..from]);
    }
    return at;
}

test "repair: calls at the end of thinking that was not closed" {
    const call = "<tool_call>\n<function=read_file>\n<parameter=path>\nb\n</parameter>\n</function>\n</tool_call>";
    try testing.expectEqual(@as(?usize, 14), inThinking("It needs this:" ++ call ++ "\n"));
    try testing.expectEqual(@as(?usize, 0), inThinking(call ++ "\n" ++ call));
    // Thought about, and then on: no call.
    try testing.expect(inThinking("Should I? " ++ call ++ " No.") == null);
    try testing.expect(inThinking("") == null and inThinking("</tool_call>") == null);
}

/// Whether JSON that begins here ends before it is closed.
fn open(text: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => {
            i += 1;
            while (i < text.len and text[i] != '"') : (i += 1) if (text[i] == '\\') {
                i += 1;
            };
            if (i >= text.len) return true;
        },
        '{', '[' => depth += 1,
        '}', ']' => {
            depth -|= 1;
            if (depth == 0) return false;
        },
        else => {},
    };
    return depth != 0;
}
/// Whether a cut answer ends in the first letters of a call.
fn opening(text: []const u8) bool {
    for ([_][]const u8{ "<tool_call>", "<function=", "[TOOL_CALLS]" }) |mark| if (std.mem.startsWith(u8, mark, text)) return true;
    return false;
}

/// Length of the one JSON value `text` begins with; null when it is not one.
fn valueLength(text: []const u8) ?usize {
    var r = pull.Reader.init(text);
    const token = r.next();
    if (token.kind != .begin_object and token.kind != .begin_array) return null;
    const end = r.skip(token) orelse return null;
    return if (protocol.validValue(text[0..end])) end else null;
}

fn cut(text: []const u8, prefix: []const u8) ?[]const u8 {
    return std.mem.cutPrefix(u8, text, prefix);
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
const blanks = " \t\r\n";
fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, blanks);
}
fn trimStart(text: []const u8) []const u8 {
    return std.mem.trimStart(u8, text, blanks);
}
fn trimEnd(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, blanks);
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
var parser: Parser = .{};
var test_room: [16 << 10]u8 = undefined;

fn calls_of(text: []const u8) []const Call {
    parser.parse(.{ .text = text }, &registry.builtin_tools, true, &test_room);
    return parser.list();
}
fn one(text: []const u8, name: []const u8, arguments: []const u8) !void {
    errdefer std.debug.print("{s}\n{s}\n", .{ text, parser.problem orelse "no problem" });
    const calls = calls_of(text);
    try testing.expectEqual(@as(usize, 1), calls.len);
    try testing.expectEqualStrings(name, calls[0].name);
    try testing.expectEqualStrings(arguments, calls[0].arguments);
}
fn nothing(text: []const u8) !void {
    errdefer std.debug.print("{s}\n", .{text});
    try testing.expectEqual(@as(usize, 0), calls_of(text).len);
    try testing.expect(parser.problem == null);
    try testing.expectEqualStrings(trim(text), parser.content);
}
fn broken(text: []const u8) !void {
    errdefer std.debug.print("{s}\n", .{text});
    try testing.expectEqual(@as(usize, 0), calls_of(text).len);
    try testing.expect(parser.problem != null);
}

test "repair: the spellings models use" {
    try one("I look.\n\n<tool_call>\n<function=read_file>\n<parameter=path>\na.txt\n</parameter>\n<parameter=first_line>\n5\n</parameter>\n</function>\n</tool_call>", "read_file", "{\"path\":\"a.txt\",\"first_line\":5}");
    try testing.expect(!parser.list()[0].repaired);
    try testing.expectEqualStrings("I look.", parser.content);
    // A path that looks like a number stays text: the schema says string.
    try one("<tool_call>\n<function=read_file>\n<parameter=path>\n12\n</parameter>\n</function>\n</tool_call>", "read_file", "{\"path\":\"12\"}");
    try one("<tool_call>{\"name\": \"read_file\", \"arguments\": {\"path\": \"a\"}}</tool_call>", "read_file", "{\"path\": \"a\"}");
    try one("<tool_call>\n{\"name\": \"read_file\", \"arguments\": \"{\\\"path\\\":\\\"a\\\"}\"}\n", "read_file", "{\"path\":\"a\"}");
    try one("<function=run_command>\n<parameter=command>\ndir\n</parameter>\n</function>", "run_command", "{\"command\":\"dir\"}");
    try testing.expect(parser.list()[0].repaired);
    try one("<function=read_file>{\"path\":\"a\"}</function>", "read_file", "{\"path\":\"a\"}");
    try one("[TOOL_CALLS][{\"name\":\"read_file\",\"arguments\":{\"path\":\"a\"}}]", "read_file", "{\"path\":\"a\"}");
    try one("[TOOL_CALLS]read_file{\"path\":\"a\"}", "read_file", "{\"path\":\"a\"}");
    try one("{\"name\":\"read_file\",\"arguments\":{\"path\":\"a\"}}", "read_file", "{\"path\":\"a\"}");
    // End tags missing after a whole argument.
    try one("<tool_call>\n<function=run_command>\n<parameter=command>\ndir\n</parameter>\n", "run_command", "{\"command\":\"dir\"}");
    try testing.expectEqual(@as(usize, 2), calls_of("<tool_call>\n<function=a>\n</function>\n</tool_call>\n<tool_call>\n<function=b>\n</function>\n</tool_call>").len);
    // Both forms in one answer.
    const both = calls_of("<tool_call>\n<function=a>\n</function>\n</tool_call>\n<tool_call>{\"name\":\"b\",\"arguments\":{\"n\":\"1\"}}</tool_call>");
    try testing.expectEqual(@as(usize, 2), both.len);
    try testing.expectEqualStrings("{\"n\":\"1\"}", both[1].arguments);
}

test "repair: prose and quoted code never run" {
    const call = "<tool_call>\n<function=run_command>\n<parameter=command>\ndel /s *\n</parameter>\n</function>\n</tool_call>";
    try nothing("```\n" ++ call ++ "\n```");
    try nothing("~~~xml\n" ++ call ++ "\n~~~\n");
    try nothing("````\n```\n" ++ call ++ "\n````");
    // A fence never closed: the rest is still code.
    try nothing("Example:\n```\n" ++ call);
    try nothing("Write " ++ call);
    try nothing("> " ++ call);
    try nothing("    " ++ call);
    try nothing(call ++ "\nThis is how a call looks.");
    try nothing("The model writes <tool_call> and then the function.");
    try nothing("Use {\"name\":\"read_file\",\"arguments\":{\"path\":\"a\"}} for that.");
    // Bare JSON is not enough for a tool that acts.
    try nothing("{\"name\":\"run_command\",\"arguments\":{\"command\":\"del *\"}}");
    try nothing("{\"name\":\"mcp__x__y\",\"arguments\":{}}");
    try nothing("{\"name\":\"read_file\",\"arguments\":{\"path\":\"a\"},\"note\":\"example\"}");
    // An example first, the real call last.
    try one(call ++ "\nThat was the form. Now:\n<tool_call>\n<function=read_file>\n<parameter=path>\na\n</parameter>\n</function>\n</tool_call>", "read_file", "{\"path\":\"a\"}");
}

test "repair: a call right behind a sentence" {
    const call = "<tool_call>\n<function=read_file>\n<parameter=path>\na\n</parameter>\n</function>\n</tool_call>";
    // As Qwen4 wrote it.
    try one("Two bugs.\n\nI'll fix both:" ++ call, "read_file", "{\"path\":\"a\"}");
    try testing.expectEqualStrings("Two bugs.\n\nI'll fix both:", parser.content);
    try testing.expectEqual(@as(usize, 2), calls_of("I'll fix **both**: " ++ call ++ call).len);
    try one("Let me look" ++ call, "read_file", "{\"path\":\"a\"}");
    try one("In `a` it is wrong. <tool_call>{\"name\":\"read_file\",\"arguments\":{\"path\":\"a\"}}</tool_call>", "read_file", "{\"path\":\"a\"}");
    // One that begins with a name in code, also as Qwen4 wrote it.
    try one("`RotMatrix` works, but returns `$null` inside `ApplyMove`. Let's call it as `ApplyMove` does:" ++ call, "read_file", "{\"path\":\"a\"}");
    try one("```a``` is wrong:" ++ call, "read_file", "{\"path\":\"a\"}");
    try testing.expectEqualStrings("`a` is wrong:", visible("`a` is wrong:<tool_call>\n<func", true));
    try nothing("`The form is:" ++ call);
    try nothing("```text\n`a` and ```b``` are:" ++ call);
    // Quoted, in code, or with more behind it: text.
    try nothing("The form is `" ++ call);
    try nothing("The form is (" ++ call);
    try nothing("It says \"" ++ call);
    try nothing("> He wrote:" ++ call);
    try nothing("    He wrote:" ++ call);
    try nothing("```\nHe wrote:" ++ call);
    try nothing("The form is:" ++ call ++ "\nNever use it.");
    try nothing("A call begins so:<tool_call> and then comes the function.");
    try testing.expectEqualStrings("I'll fix both:", visible("I'll fix both:<tool_call>\n<func", true));
}

test "repair: a broken call runs nothing, not even what is inside it" {
    const inner = "<tool_call>\n<function=run_command>\n<parameter=command>\ndel *\n</parameter>\n</function>\n</tool_call>";
    // The inner tags end the outer call: one odd write_file, never a command.
    const outer = calls_of("<tool_call>\n<function=write_file>\n<parameter=text>\n" ++ inner);
    try testing.expect(outer.len == 1 and std.mem.eql(u8, outer[0].name, "write_file"));
    try broken("<tool_call>\n<function write_file>\n" ++ inner);
    // Cut inside a value: the start of a command is another command.
    try broken("<tool_call>\n<function=run_command>\n<parameter=command>\ndel C:\\work\\old");
    try broken("<tool_call>{\"name\":\"run_command\",\"arguments\":{\"command\":\"del C:\\\\\"");
    try broken("<tool_call>{'name':'read_file'}</tool_call>");
    parser.parse(.{ .text = "<tool_call>\n<function=run_command>\n<parameter=command>\ndir\n</parameter>\n", .complete = false }, &registry.builtin_tools, true, &test_room);
    try testing.expect(parser.count == 0 and parser.problem == null);
    try testing.expectEqualStrings("run_command", parser.cut.?.name);
    // The tag form cannot carry its own tags as a value: nothing runs.
    try testing.expectEqual(@as(usize, 0), calls_of("<tool_call>\n<function=write_file>\n<parameter=path>\na.md\n</parameter>\n<parameter=text>\n```\n" ++ inner ++ "\n```\n</parameter>\n</function>\n</tool_call>").len);
    // JSON can, and there it stays a value.
    const calls = calls_of("<tool_call>{\"name\":\"write_file\",\"arguments\":{\"path\":\"a\",\"text\":\"<tool_call><function=run_command></function></tool_call>\"}}</tool_call>");
    try testing.expectEqual(@as(usize, 1), calls.len);
    try testing.expectEqualStrings("write_file", calls[0].name);
    // With repair off only the model's own form counts.
    parser.parse(.{ .text = "<function=read_file>{\"path\":\"a\"}</function>" }, &registry.builtin_tools, false, &test_room);
    try testing.expect(parser.count == 0 and parser.problem == null);
}

test "repair: markup never shows while streaming" {
    const text = "Let me see.\n<tool_call>\n<function=x>";
    for (0..text.len) |n| try testing.expect(std.mem.find(u8, visible(text[0..n], true), "<") == null);
    try testing.expectEqualStrings("a <b", visible("a <b", true));
    try testing.expectEqualStrings("```\n<tool_call>", visible("```\n<tool_call>", true));
}

fn halved(text: []const u8, whole: usize, name: []const u8, path: []const u8) !void {
    errdefer std.debug.print("{s}\n{s}\n", .{ text, parser.problem orelse "no problem" });
    parser.parse(.{ .text = text, .complete = false }, &registry.builtin_tools, true, &test_room);
    try testing.expect(parser.problem == null);
    try testing.expectEqual(whole, parser.count);
    try testing.expectEqualStrings(name, parser.cut.?.name);
    try testing.expectEqualStrings(path, parser.cut.?.path);
}

test "repair: a call that the longest length cut says which one it was" {
    const read = "<tool_call>\n<function=read_file>\n<parameter=path>\nb\n</parameter>\n</function>\n</tool_call>\n";
    const write = "<tool_call>\n<function=write_file>\n<parameter=path>\nsrc/a.txt\n</parameter>\n<parameter=text>\none\ntw";
    try halved("I write it.\n" ++ write, 0, "write_file", "src/a.txt");
    try testing.expectEqualStrings("I write it.", parser.content);
    // The whole ones before it stand.
    try halved(read ++ write, 1, "write_file", "src/a.txt");
    try testing.expectEqualStrings("{\"path\":\"b\"}", parser.list()[0].arguments);
    try halved(read ++ "<tool_call>\n<func", 1, "", "");
    try halved(read ++ "<tool_", 1, "", "");
    try halved("So:\n<tool_ca", 0, "", "");
    try testing.expectEqualStrings("So:", parser.content);
    try halved("<tool_call>\n<function=write_file>\n<parameter=path>\nsrc/a", 0, "write_file", "");
    // Every other form.
    try halved("<tool_call>{\"name\":\"write_file\",\"arguments\":{\"path\":\"a\\\\b.txt\",\"text\":\"on", 0, "write_file", "a\\b.txt");
    try halved("<tool_call>{\"name\":\"write_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"text\\\":\\\"on\"}</tool_call>", 0, "write_file", "a.txt");
    try halved("<function=write_file>\n<parameter=path>\na.txt\n</parameter>\n<parameter=text>\non", 0, "write_file", "a.txt");
    try halved("[TOOL_CALLS][{\"name\":\"read_file\",\"arguments\":{\"path\":\"a\"}},{\"name\":\"write_file\",\"arguments\":{\"path\":\"b", 1, "write_file", "");
    try halved("[TOOL_CALLS]write_file{\"path\":\"a.txt\",\"text\":\"o", 0, "write_file", "a.txt");
}

test "repair: a call whose arguments were whole when the length came is a call" {
    const call = "<tool_call>\n<function=read_file>\n<parameter=path>\nb\n</parameter>\n</function>";
    for ([_][]const u8{ call, call ++ "\n", call ++ "\n</tool", call ++ "\n</tool_call>", call ++ "\n</tool_call>\n" ++ call, "<tool_call>{\"name\":\"read_file\",\"arguments\":{\"path\":\"b\"}}", "<tool_call>{\"name\":\"read_file\",\"arguments\":{\"path\":\"b\"}}</tool_c" }, 0..) |text, i| {
        errdefer std.debug.print("{s}\n", .{text});
        parser.parse(.{ .text = text, .complete = false }, &registry.builtin_tools, true, &test_room);
        try testing.expect(parser.problem == null and parser.cut == null);
        try testing.expectEqual(@as(usize, if (i == 4) 2 else 1), parser.count);
        try testing.expectEqualStrings("{\"path\":\"b\"}", parser.list()[0].arguments);
    }
    // Quoted, in code or as prose it is text however it ends.
    for ([_][]const u8{ "```\n" ++ call, "Write `<tool_ca", "He said:\n<", "[" }) |text| {
        parser.parse(.{ .text = text, .complete = false }, &registry.builtin_tools, true, &test_room);
        try testing.expect(parser.problem == null and parser.cut == null and parser.count == 0);
    }
    // One that is wrong and not cut is told as before.
    parser.parse(.{ .text = "<tool_call>\n<function read_file>\n", .complete = false }, &registry.builtin_tools, true, &test_room);
    try testing.expect(parser.problem != null and parser.cut == null);
}
