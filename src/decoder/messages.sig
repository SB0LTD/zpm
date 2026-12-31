//! Models whose answer is a row of messages, each with the one it is for in
//! front (Muse):
//!
//!    to=self<|message|>..<|eom|><|start|>assistant to=user<|message|>..<|eot|>
//!
//! What is for itself is thinking, and what is for the user or "commentary"
//! is text. A message for anyone else is a call of the tool of that name,
//!
//!   <atem:function_calls>
//!   <atem:invoke name="..">
//!   <atem:parameter name="..">..</atem:parameter>
//!   </atem:invoke>
//!   </atem:function_calls>
//!
//! and becomes the form that calls.sig has for all models, as it comes. A
//! parameter's text says nothing of its type, so that is looked up in what the
//! request said of the tool.
const std = @import("std");
const protocol = @import("engine_protocol");
const Value = @import("train").json.Value;

const Parts = protocol.ReasoningSplitter.Parts;
const open = "<tool_call>";
const close = "</tool_call>";
const value_end = "</atem:parameter>";

/// What a parameter may be.
pub const Type = packed struct(u8) {
    text: bool = false,
    number: bool = false,
    truth: bool = false,
    nothing: bool = false,
    /// An object or a list.
    whole: bool = false,
    _: u3 = 0,

    const any: Type = .{ .text = true, .number = true, .truth = true, .nothing = true, .whole = true };
    fn join(a: Type, b: Type) Type {
        return @bitCast(@as(u8, @bitCast(a)) | @as(u8, @bitCast(b)));
    }
    fn named(v: Value) Type {
        if (v.is("string")) return .{ .text = true };
        if (v.is("number") or v.is("integer")) return .{ .number = true };
        if (v.is("boolean")) return .{ .truth = true };
        if (v.is("null")) return .{ .nothing = true };
        if (v.is("object") or v.is("array")) return .{ .whole = true };
        return any;
    }
    /// Of a JSON schema.
    fn of(schema: Value, depth: usize) Type {
        if (depth > 4) return any;
        const word = schema.get("type");
        var all: Type = .{};
        if (word.isString()) return named(word);
        if (word.isArray()) {
            var it = word.items();
            while (it.next()) |x| all = all.join(named(x));
            return all;
        }
        for ([_][]const u8{ "anyOf", "oneOf" }) |name| {
            const list = schema.get(name);
            if (!list.isArray()) continue;
            var it = list.items();
            while (it.next()) |x| all = all.join(of(x, depth + 1));
            return all;
        }
        const list = schema.get("enum");
        if (!list.isArray()) return any;
        var it = list.items();
        while (it.next()) |x| all = all.join(if (x.isString()) .{ .text = true } else if (x.float() != null) .{ .number = true } else any);
        return all;
    }
};

/// The parameters of a request's tools.
pub const Types = struct {
    prints: [768]u64 = undefined,
    types: [768]Type = undefined,
    count: usize = 0,

    fn print(tool: []const u8, name: []const u8) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, tool), name);
    }
    /// `tools`: as the request has them. Those that find no room are taken as
    /// unknown.
    pub fn read(t: *Types, tools: []const u8) void {
        t.count = 0;
        var it = Value.parse(tools).items();
        while (it.next()) |tool| {
            const f = if (tool.get("function").isObject()) tool.get("function") else tool;
            var a: [256]u8 = undefined;
            const name = f.get("name").text(&a) catch continue;
            var all = f.get("parameters").get("properties").members();
            while (all.next()) |m| {
                var b: [256]u8 = undefined;
                const key = m.key.text(&b) catch continue;
                if (t.count == t.prints.len) return;
                t.prints[t.count] = print(name, key);
                t.types[t.count] = .of(m.value, 0);
                t.count += 1;
            }
        }
    }
    fn of(t: *const Types, tool: []const u8, name: []const u8) Type {
        const at = std.mem.findScalar(u64, t.prints[0..t.count], print(tool, name)) orelse return .any;
        return t.types[at];
    }
};

pub const Reader = struct {
    on: bool = false,
    where: Where = .head,
    /// Who a message is from and for, or a tag of a call that is not whole.
    held: [600]u8 = undefined,
    held_len: usize = 0,
    /// The tool that is called.
    tool: [256]u8 = undefined,
    tool_len: usize = 0,
    /// A call was begun and not ended; its parameters so far.
    calling: bool = false,
    given: usize = 0,
    /// Inside a parameter: its type, how it is written down, and how much of
    /// its end has been seen.
    type: Type = .any,
    how: enum { none, unsure, text, whole } = .none,
    seen: usize = 0,
    /// What was shown to the user last; 0: nothing, or a call.
    last: u8 = 0,
    types: Types = .{},

    pub const Where = enum { head, self, user, aside, call, lost };
    /// What a token is: a mark that begins a message, one that ends its head,
    /// one that ends it, or text.
    pub const Token = enum { start, message, end, text };

    /// Most bytes that `push` makes of `n`, and `finish` of 0.
    pub fn roomFor(n: usize) usize {
        return 6 * (n + 700) + 64;
    }

    /// `where`: the prompt may have begun a message for the user already.
    pub fn begin(r: *Reader, on: bool, where: Where, tools: []const u8) void {
        r.on = on;
        r.where = where;
        r.held_len = 0;
        r.calling = false;
        r.how = .none;
        r.last = 0;
        r.types.count = 0;
        if (on and tools.len > 0) r.types.read(tools);
    }
    /// It is not writing for the user.
    pub fn thinking(r: *const Reader) bool {
        return r.where != .user;
    }

    /// `text`: what came before the token when it is a mark, or its own.
    pub fn push(r: *Reader, token: Token, text: []const u8, out: []u8) error{Full}!Parts {
        if (out.len < roomFor(text.len)) return error.Full;
        var w: Out = .{ .to = out };
        const from = r.where;
        for (text) |c| r.feed(c, &w);
        switch (token) {
            .text => {},
            .start => {
                r.leave(&w);
                r.where = .head;
            },
            .message => if (r.where == .head) {
                r.where = r.addressed();
                r.held_len = 0;
            },
            .end => {
                r.leave(&w);
                r.where = .lost;
            },
        }
        const all = w.to[0..w.n];
        if (from == .self) return .{ .reasoning = all, .text = "" };
        if (all.len > 0) r.last = if (from == .call) 0 else all[all.len - 1];
        return .{ .reasoning = "", .text = all };
    }
    /// Nothing follows.
    pub fn finish(r: *Reader, out: []u8) error{Full}!Parts {
        return r.push(.end, "", out);
    }

    fn addressed(r: *const Reader) Where {
        const head = std.mem.trim(u8, r.held[0..r.held_len], " \r\n");
        const mark = "to=";
        const at = std.mem.lastIndexOf(u8, head, mark) orelse return if (head.len == 0 or std.mem.eql(u8, head, "assistant")) .user else .lost;
        const name = head[at + mark.len ..];
        if (std.mem.eql(u8, name, "self")) return .self;
        if (std.mem.eql(u8, name, "user")) return .user;
        if (std.mem.eql(u8, name, "commentary")) return .aside;
        return .call;
    }
    /// A message ends, also in the middle of a call: then its JSON is broken,
    /// and stays so inside its marks.
    fn leave(r: *Reader, w: *Out) void {
        if (r.where == .call and r.calling) {
            if (r.how == .none) w.put("}}");
            if (r.how == .unsure) w.quoted(r.held[0..r.held_len]);
            w.put(close);
        }
        r.calling = false;
        r.how = .none;
        r.held_len = 0;
        r.seen = 0;
    }

    fn feed(r: *Reader, c: u8, w: *Out) void {
        switch (r.where) {
            .self, .user, .aside => w.put(&.{c}),
            .lost => {},
            .head => if (r.held_len < r.held.len) {
                r.held[r.held_len] = c;
                r.held_len += 1;
            },
            .call => if (r.how == .none) r.tagged(c, w) else r.valued(c, w),
        }
    }

    // ── A call ──────────────────────────────────────────────────────────

    /// Between the parameters only tags count.
    fn tagged(r: *Reader, c: u8, w: *Out) void {
        if (c == '<') r.held_len = 0 else if (r.held_len == 0) return;
        if (r.held_len == r.held.len) {
            r.held_len = 0;
            return;
        }
        r.held[r.held_len] = c;
        r.held_len += 1;
        if (c != '>') return;
        const tag = r.held[0..r.held_len];
        r.held_len = 0;
        if (std.mem.eql(u8, tag, "</atem:invoke>")) {
            if (r.calling) w.put("}}" ++ close);
            r.calling = false;
            return;
        }
        var b: [600]u8 = undefined;
        if (nameIn(tag, "<atem:invoke ", &b)) |name| {
            if (r.calling) w.put("}}" ++ close);
            r.tool_len = @min(name.len, r.tool.len);
            @memcpy(r.tool[0..r.tool_len], name[0..r.tool_len]);
            r.calling = true;
            r.given = 0;
            // On a line of its own.
            if (r.last != 0 and r.last != '\n') w.put("\n");
            r.last = 0;
            w.put(open ++ "{\"name\":\"");
            w.quoted(name);
            w.put("\",\"arguments\":{");
        } else if (nameIn(tag, "<atem:parameter ", &b)) |name| if (r.calling) {
            if (r.given > 0) w.put(",");
            r.given += 1;
            w.put("\"");
            w.quoted(name);
            w.put("\":");
            r.type = r.types.of(r.tool[0..r.tool_len], name);
            r.seen = 0;
            r.how = .unsure;
            if (r.type == Type{ .text = true }) r.asText(w);
        };
    }
    /// The name of a tag that begins so, in `b`.
    fn nameIn(tag: []const u8, begins: []const u8, b: []u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, tag, begins)) return null;
        const mark = "name=\"";
        const from = (std.mem.find(u8, tag, mark) orelse return null) + mark.len;
        const end = std.mem.findScalarPos(u8, tag, from, '"') orelse return null;
        var n: usize = 0;
        var at = from;
        next: while (at < end) : (n += 1) {
            for ([_]struct { []const u8, u8 }{ .{ "&amp;", '&' }, .{ "&quot;", '"' }, .{ "&#39;", '\'' }, .{ "&lt;", '<' }, .{ "&gt;", '>' } }) |x| if (std.mem.startsWith(u8, tag[at..end], x[0])) {
                b[n] = x[1];
                at += x[0].len;
                continue :next;
            };
            b[n] = tag[at];
            at += 1;
        }
        return b[0..n];
    }

    /// Everything up to the tag that ends it is the value.
    fn valued(r: *Reader, c: u8, w: *Out) void {
        if (c == value_end[r.seen]) {
            r.seen += 1;
            if (r.seen < value_end.len) return;
            r.seen = 0;
            return r.whole(w);
        }
        // Its first sign comes nowhere else in it.
        for (value_end[0..r.seen]) |x| r.valueByte(x, w);
        r.seen = @intFromBool(c == value_end[0]);
        if (r.seen == 0) r.valueByte(c, w);
    }
    fn asText(r: *Reader, w: *Out) void {
        w.put("\"");
        w.quoted(r.held[0..r.held_len]);
        r.held_len = 0;
        r.how = .text;
    }
    fn valueByte(r: *Reader, c: u8, w: *Out) void {
        switch (r.how) {
            .none => unreachable,
            .text => w.quoted(&.{c}),
            .whole => w.put(&.{c}),
            .unsure => {
                const blank = std.ascii.isWhitespace(c);
                const first = std.mem.trim(u8, r.held[0..r.held_len], " \t\r\n").len == 0 and !blank;
                if (first and r.type.whole and (c == '{' or c == '[')) {
                    r.held_len = 0;
                    r.how = .whole;
                    return w.put(&.{c});
                }
                r.held[r.held_len] = c;
                r.held_len += 1;
                // No number is so long.
                if (r.held_len == 64) r.asText(w);
            },
        }
    }
    fn whole(r: *Reader, w: *Out) void {
        if (r.how == .unsure) {
            const word = std.mem.trim(u8, r.held[0..r.held_len], " \t\r\n");
            if (plain(r.type, word)) |x| {
                w.put(x);
                r.how = .whole;
            } else r.asText(w);
        }
        if (r.how == .text) w.put("\"");
        r.how = .none;
        r.held_len = 0;
    }
    /// The JSON of a value that is no text, when it may be one of these.
    fn plain(as: Type, word: []const u8) ?[]const u8 {
        const eql = std.ascii.eqlIgnoreCase;
        if (as.truth and eql(word, "true")) return "true";
        if (as.truth and eql(word, "false")) return "false";
        if (as.nothing and (eql(word, "null") or eql(word, "none"))) return "null";
        return if (as.number and isNumber(word)) word else null;
    }
    fn isNumber(s: []const u8) bool {
        var at: usize = @intFromBool(s.len > 0 and s[0] == '-');
        const digits = struct {
            fn f(all: []const u8, from: *usize) bool {
                const start = from.*;
                while (from.* < all.len and std.ascii.isDigit(all[from.*])) from.* += 1;
                return from.* > start;
            }
        }.f;
        const start = at;
        if (!digits(s, &at) or (s[start] == '0' and at > start + 1)) return false;
        if (at < s.len and s[at] == '.') {
            at += 1;
            if (!digits(s, &at)) return false;
        }
        if (at < s.len and s[at] | 32 == 'e') {
            at += 1;
            if (at < s.len and (s[at] == '-' or s[at] == '+')) at += 1;
            if (!digits(s, &at)) return false;
        }
        return at == s.len;
    }

    const Out = struct {
        to: []u8,
        n: usize = 0,
        fn put(w: *Out, bytes: []const u8) void {
            @memcpy(w.to[w.n..][0..bytes.len], bytes);
            w.n += bytes.len;
        }
        /// Inside the quotes of JSON. Nothing in it can look like a mark.
        fn quoted(w: *Out, bytes: []const u8) void {
            for (bytes) |c| switch (c) {
                '"' => w.put("\\\""),
                '\\' => w.put("\\\\"),
                '\n' => w.put("\\n"),
                '\r' => w.put("\\r"),
                '\t' => w.put("\\t"),
                0...8, 11, 12, 14...31, '<' => {
                    const digits = "0123456789abcdef";
                    w.put(&.{ '\\', 'u', '0', '0', digits[c >> 4], digits[c & 15] });
                },
                else => w.put(&.{c}),
            };
        }
    };
};

const Try = struct {
    var r: Reader = .{};
    var thought: [2000]u8 = undefined;
    var said: [2000]u8 = undefined;
    var n: [2]usize = .{ 0, 0 };

    fn keep(p: Parts) void {
        @memcpy(thought[n[0]..][0..p.reasoning.len], p.reasoning);
        @memcpy(said[n[1]..][0..p.text.len], p.text);
        n[0] += p.reasoning.len;
        n[1] += p.text.len;
    }
    /// `|` begins a message, `~` ends its head, `$` ends it; the rest comes
    /// `step` bytes at a time.
    fn all(text: []const u8, tools: []const u8, step: usize) !void {
        var out: [Reader.roomFor(64)]u8 = undefined;
        n = .{ 0, 0 };
        r.begin(true, .head, tools);
        var at: usize = 0;
        while (at < text.len) {
            const token: Reader.Token = switch (text[at]) {
                '|' => .start,
                '~' => .message,
                '$' => .end,
                else => .text,
            };
            var end = at + 1;
            if (token == .text) while (end < text.len and end < at + step and std.mem.findScalar(u8, "|~$", text[end]) == null) {
                end += 1;
            };
            keep(try r.push(token, if (token == .text) text[at..end] else "", &out));
            at = end;
        }
        keep(try r.finish(&out));
    }
};

test "messages: thinking, words and calls of a Muse answer" {
    const t = std.testing;
    const tools =
        \\[{"type":"function","function":{"name":"edit","parameters":{"type":"object","properties":{
        \\"path":{"type":"string"},"line":{"type":"integer"},"all":{"type":"boolean"},
        \\"parts":{"type":"array"},"note":{"anyOf":[{"type":"string"},{"type":"null"}]}}}}}]
    ;
    const text = " to=self~Let me see.$|assistant to=commentary~I look.$|assistant to=edit~<atem:function_calls>\n<atem:invoke name=\"edit\">\n" ++
        "<atem:parameter name=\"path\">5</atem:parameter>\n<atem:parameter name=\"line\">12</atem:parameter>\n<atem:parameter name=\"all\">true</atem:parameter>\n" ++
        "<atem:parameter name=\"parts\">[1, {\"a\": \"</b>\"}]</atem:parameter>\n<atem:parameter name=\"note\">7</atem:parameter>\n<atem:parameter name=\"a&quot;b\"> if (a < b) \"x\"\n</atem:parameter>\n" ++
        "</atem:invoke>\n</atem:function_calls>$|assistant to=self~Good.$|assistant to=user~Done <b>.";
    for ([_]usize{ 1, 3, 64 }) |step| {
        try Try.all(text, tools, step);
        try t.expectEqualStrings("Let me see.Good.", Try.thought[0..Try.n[0]]);
        try t.expectEqualStrings("I look.\n<tool_call>{\"name\":\"edit\",\"arguments\":{\"path\":\"5\",\"line\":12,\"all\":true,\"parts\":[1, {\"a\": \"</b>\"}],\"note\":\"7\",\"a\\\"b\":\" if (a \\u003c b) \\\"x\\\"\\n\"}}</tool_call>Done <b>.", Try.said[0..Try.n[1]]);
    }
    // One that is cut stays broken inside its marks.
    try Try.all(" to=f~<atem:invoke name=\"f\"><atem:parameter name=\"x\">ab", "", 2);
    try t.expectEqualStrings("<tool_call>{\"name\":\"f\",\"arguments\":{\"x\":ab</tool_call>", Try.said[0..Try.n[1]]);
    try Try.all(" to=f~<atem:invoke name=\"f\">\n</atem:invoke>", "", 5);
    try t.expectEqualStrings("<tool_call>{\"name\":\"f\",\"arguments\":{}}</tool_call>", Try.said[0..Try.n[1]]);
}
test "messages: what may be a number" {
    const t = std.testing;
    for ([_][]const u8{ "0", "-1", "12.5", "1e9", "-0.1E-2" }) |x| try t.expect(Reader.isNumber(x));
    for ([_][]const u8{ "", "-", "01", "1.", ".5", "1e", "0x1", "1 2", "nan" }) |x| try t.expect(!Reader.isNumber(x));
}
