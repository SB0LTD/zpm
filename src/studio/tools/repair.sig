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
//! a path or half a command can mean something else.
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
    scratch: []u8 = &.{},
    used: usize = 0,

    pub fn list(self: *const Parser) []const Call {
        return self.calls[0..self.count];
    }

    /// Results point into `answer.text` and `scratch`.
    pub fn parse(self: *Parser, answer: Answer, tools: []const Tool, repair: bool, scratch: []u8) void {
        self.count = 0;
        self.problem = null;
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
                    self.problem = if (answer.complete) why else "The call was cut off before its end. Nothing was run. Write it again, shorter.";
                    return;
                },
            }
        }
        self.count = 0;
        if (repair and answer.complete) self.bare(answer.text, tools);
    }

    const Series = union(enum) {
        calls,
        /// Bytes left after the last good call.
        prose: usize,
        broken: []const u8,
    };

    fn series(self: *Parser, text: []const u8, complete: bool, tools: []const Tool, repair: bool) Series {
        var rest = trimStart(text);
        while (rest.len > 0) {
            if (cut(rest, "<tool_call>")) |after| {
                const inner = trimStart(after);
                if (inner.len > 0 and inner[0] == '{') {
                    const end = valueLength(inner) orelse return .{ .broken = bad_json };
                    if (!self.object(inner[0..end], !std.mem.startsWith(u8, inner, "{\"name\""))) return .{ .broken = bad_json };
                    const tail = trimStart(inner[end..]);
                    rest = cut(tail, "</tool_call>") orelse if (tail.len == 0 and complete and repair) tail else return .{ .broken = bad_end };
                    rest = trimStart(rest);
                    continue;
                }
                self.native.parse(rest) catch |err| {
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
                rest = trimStart(self.unwrapped(rest, tools) orelse return .{ .broken = bad_form });
                rest = trimStart(cut(rest, "</tool_call>") orelse rest);
            } else if (repair and std.mem.startsWith(u8, rest, "[TOOL_CALLS]")) {
                rest = trimStart(self.bracket(trimStart(rest["[TOOL_CALLS]".len..])) orelse return .{ .broken = bad_json });
            } else return if (self.count > 0) .{ .prose = rest.len } else .{ .broken = bad_form };
        }
        return .calls;
    }

    const bad_form = "The tool call was not in the right form and nothing was run. Write it exactly as the tool instructions show.";
    const bad_json = "The tool call is not valid JSON with a name and arguments. Nothing was run.";
    const bad_end = "The tool call has no end. Nothing was run. Write the whole call again.";
    const too_long = "The tool call is too long. Nothing was run.";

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
        const open = std.mem.findScalar(u8, text, '{') orelse return null;
        const end = valueLength(text[open..]) orelse return null;
        const name = trim(text[0..open]);
        if (!registry.validName(name) or !self.push(name, text[open..][0..end], true)) return null;
        return text[open + end ..];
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
                if (self.fence == 0 and run >= 3) {
                    self.fence = c;
                    self.fence_len = run;
                } else if (self.fence == c and run >= self.fence_len and trim(body[run..]).len == 0) self.fence = 0;
                continue;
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
    try testing.expect(parser.count == 0 and parser.problem != null);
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
