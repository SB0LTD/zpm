//! Tool calls in one form, whatever a model writes:
//!
//!   <tool_call>{"name":"..","arguments":{..}}</tool_call>
//!
//! for each call, on a line of its own when text is before it. Turned into it, as the text comes, are
//!   Mistral's  [TOOL_CALLS][{..},{..}]
//!   Phi's      <|tool_call|>[{..},{..}]<|/tool_call|>
//!   Llama's    {"name":..,"parameters":..} as the answer, or after
//!              <|python_tag|>; several stand apart by ; or a new line,
//!   and a list of such calls without any mark.
//! JSON that is broken goes through as it is, inside the marks. Nothing is
//! held back but what may still become a mark or the start of a call.
const std = @import("std");

const open = "<tool_call>";
const close = "</tool_call>";

pub const Calls = struct {
    /// The request offered tools; else all text stays as it is.
    on: bool,
    state: State = .start,
    /// What may still become a mark.
    mark: [16]u8 = undefined,
    mark_len: usize = 0,
    /// The start of an answer that may be a bare call.
    held: [256]u8 = undefined,
    held_len: usize = 0,
    /// A call was written, and nothing after it.
    after: bool = false,
    /// What was written last; 0: nothing, or a call.
    last: u8 = 0,
    /// Where to go when the call ends.
    back: State = .start,
    // Inside a call.
    depth: usize = 0,
    string: bool = false,
    escaped: bool = false,
    key_next: bool = false,
    key: ?usize = null,
    key_room: [16]u8 = undefined,

    const State = enum { start, text, list, object, broken, native };
    const Mark = enum { mistral, phi, llama, qwen, phi_end, qwen_end };
    const marks = [_]struct { []const u8, Mark }{
        .{ "[TOOL_CALLS]", .mistral },
        .{ "<|tool_call|>", .phi },
        .{ "<|python_tag|>", .llama },
        .{ open, .qwen },
        .{ "<|/tool_call|>", .phi_end },
        .{ close, .qwen_end },
    };
    /// Room that `push` needs for `n` bytes, and `finish` for 0.
    pub fn roomFor(n: usize) usize {
        return 13 * n + 400;
    }

    fn counts(c: *const Calls, m: Mark) bool {
        return switch (c.state) {
            .start, .text => m != .qwen_end and (m != .phi_end or c.after),
            .native => m == .qwen_end,
            .list, .object, .broken => m == .phi_end,
        };
    }
    pub fn push(c: *Calls, bytes: []const u8, out: []u8) error{Full}![]const u8 {
        if (out.len < roomFor(bytes.len)) return error.Full;
        if (!c.on) {
            @memcpy(out[0..bytes.len], bytes);
            return out[0..bytes.len];
        }
        var w: Out = .{ .out = out, .last = c.last };
        defer c.last = w.last;
        for (bytes) |byte| {
            c.mark[c.mark_len] = byte;
            c.mark_len += 1;
            c.settle(&w);
        }
        return out[0..w.n];
    }
    /// Nothing follows.
    pub fn finish(c: *Calls, out: []u8) error{Full}![]const u8 {
        if (out.len < roomFor(0)) return error.Full;
        var w: Out = .{ .out = out, .last = c.last };
        defer c.last = w.last;
        while (c.mark_len > 0) c.first(&w);
        if (c.state == .start) c.release(&w);
        if (c.state == .object or c.state == .broken) c.end(&w);
        return out[0..w.n];
    }

    fn settle(c: *Calls, w: *Out) void {
        next: while (c.mark_len > 0) {
            const seen = c.mark[0..c.mark_len];
            for (marks) |m| if (c.counts(m[1]) and std.mem.startsWith(u8, m[0], seen)) {
                if (seen.len < m[0].len) return;
                c.mark_len = 0;
                c.found(m[1], w);
                continue :next;
            };
            c.first(w);
        }
    }
    /// The first byte can not begin a mark.
    fn first(c: *Calls, w: *Out) void {
        const byte = c.mark[0];
        c.mark_len -= 1;
        std.mem.copyForwards(u8, c.mark[0..c.mark_len], c.mark[1..][0..c.mark_len]);
        c.feed(byte, w);
    }
    fn found(c: *Calls, m: Mark, w: *Out) void {
        switch (m) {
            .phi_end => {
                if (c.state == .object or c.state == .broken) c.end(w);
                c.state = .text;
            },
            .qwen_end => {
                w.put(close);
                c.state = .text;
            },
            .qwen => {
                c.release(w);
                w.put(open);
                c.state = .native;
            },
            .mistral, .phi, .llama => {
                c.release(w);
                c.back = .list;
                c.state = .list;
            },
        }
    }

    fn feed(c: *Calls, byte: u8, w: *Out) void {
        switch (c.state) {
            .text, .native, .broken => w.put(&.{byte}),
            .start => {
                c.held[c.held_len] = byte;
                c.held_len += 1;
                switch (looks(c.held[0..c.held_len], c.after)) {
                    .maybe => if (c.held_len == c.held.len) c.release(w),
                    .no => c.release(w),
                    .yes => {
                        const all = c.held;
                        const n = c.held_len;
                        c.held_len = 0;
                        c.back = if (std.mem.indexOfScalar(u8, all[0..n], '[') != null) .list else .start;
                        c.state = .list;
                        for (all[0..n]) |b| c.feed(b, w);
                    },
                }
            },
            .list => switch (byte) {
                ' ', '\n', '\r', '\t', ',', ';', '[', '}' => {},
                ']' => c.state = .text,
                else => {
                    if (w.last != 0 and w.last != '\n') w.put("\n");
                    w.put(open);
                    c.depth = 0;
                    c.string = false;
                    c.escaped = false;
                    c.key = null;
                    c.state = if (byte == '{') .object else .broken;
                    c.feed(byte, w);
                },
            },
            .object => c.inside(byte, w),
        }
    }
    fn inside(c: *Calls, byte: u8, w: *Out) void {
        if (c.string) {
            const ends = byte == '"' and !c.escaped;
            c.escaped = byte == '\\' and !c.escaped;
            if (ends) c.string = false;
            if (c.key) |n| {
                if (ends) {
                    w.put(if (std.mem.eql(u8, c.key_room[0..n], "parameters")) "arguments" else c.key_room[0..n]);
                    c.key = null;
                } else if (n < c.key_room.len) {
                    c.key_room[n] = byte;
                    c.key = n + 1;
                    return;
                } else {
                    w.put(&c.key_room);
                    c.key = null;
                }
            }
            return w.put(&.{byte});
        }
        w.put(&.{byte});
        switch (byte) {
            '"' => {
                c.string = true;
                if (c.key_next) c.key = 0;
                c.key_next = false;
            },
            '{', '[' => {
                c.depth += 1;
                c.key_next = c.depth == 1;
            },
            ',' => c.key_next = c.depth == 1,
            '}', ']' => {
                c.depth -= 1;
                if (c.depth == 0) c.end(w);
            },
            else => {},
        }
    }
    fn end(c: *Calls, w: *Out) void {
        if (c.key) |n| w.put(c.key_room[0..n]);
        c.key = null;
        w.put(close);
        w.last = 0;
        c.state = c.back;
        c.after = true;
    }
    /// What was held back is text after all.
    fn release(c: *Calls, w: *Out) void {
        if (c.state == .start and !(c.after and std.mem.indexOfNone(u8, c.held[0..c.held_len], " \r\n\t;") == null)) w.put(c.held[0..c.held_len]);
        c.held_len = 0;
        c.state = .text;
    }

    /// Whether an answer that begins so is a call: its name, perhaps after
    /// its type, and then what it is given.
    fn looks(s: []const u8, after: bool) enum { no, maybe, yes } {
        var at: usize = 0;
        while (at < s.len and (std.ascii.isWhitespace(s[at]) or (after and s[at] == ';'))) at += 1;
        // Some leave out the mark before their list.
        if (at < s.len and s[at] == '[') {
            at += 1;
            space(s, &at);
        }
        if (at == s.len) return .maybe;
        if (s[at] != '{') return .no;
        var named = false;
        while (true) {
            at += 1;
            const key = switch (text(s, &at)) {
                .no => return .no,
                .maybe => return .maybe,
                .is => |k| k,
            };
            if (named and (std.mem.eql(u8, key, "parameters") or std.mem.eql(u8, key, "arguments"))) return .yes;
            const name = std.mem.eql(u8, key, "name");
            if (!name and !std.mem.eql(u8, key, "type")) return .no;
            space(s, &at);
            if (at == s.len) return .maybe;
            if (s[at] != ':') return .no;
            at += 1;
            const value = switch (text(s, &at)) {
                .no => return .no,
                .maybe => return .maybe,
                .is => |v| v,
            };
            if (name) named = true else if (!std.mem.eql(u8, value, "function")) return .no;
            space(s, &at);
            if (at == s.len) return .maybe;
            if (s[at] != ',') return .no;
        }
    }
    fn space(s: []const u8, at: *usize) void {
        while (at.* < s.len and std.ascii.isWhitespace(s[at.*])) at.* += 1;
    }
    fn text(s: []const u8, at: *usize) union(enum) { no, maybe, is: []const u8 } {
        space(s, at);
        if (at.* == s.len) return .maybe;
        if (s[at.*] != '"') return .no;
        const from = at.* + 1;
        const ends = std.mem.indexOfScalarPos(u8, s, from, '"') orelse return .maybe;
        at.* = ends + 1;
        return .{ .is = s[from..ends] };
    }

    const Out = struct {
        out: []u8,
        n: usize = 0,
        last: u8,
        fn put(w: *Out, bytes: []const u8) void {
            @memcpy(w.out[w.n..][0..bytes.len], bytes);
            w.n += bytes.len;
            if (bytes.len > 0) w.last = bytes[bytes.len - 1];
        }
    };
};

test "tool calls of every family come out in one form" {
    const one = open ++ "{\"name\":\"a\",\"arguments\":{\"parameters\":\"]}<|\\\"\"}}" ++ close;
    const two = open ++ "{\"name\": \"b\", \"arguments\": {}}" ++ close;
    const a = "{\"name\":\"a\",\"arguments\":{\"parameters\":\"]}<|\\\"\"}}";
    const pa = "{\"name\":\"a\",\"parameters\":{\"parameters\":\"]}<|\\\"\"}}";
    const b = "{\"name\": \"b\", \"parameters\": {}}";
    const cases = [_][2][]const u8{
        .{ "[TOOL_CALLS][" ++ a ++ ", " ++ b ++ "]", one ++ two },
        .{ "Let me see. [TOOL_CALLS] [" ++ a ++ "] Done", "Let me see. \n" ++ one ++ " Done" },
        .{ "I look.\n[TOOL_CALLS][" ++ a ++ "]", "I look.\n" ++ one },
        .{ "<|tool_call|>[" ++ a ++ "," ++ b ++ "]<|/tool_call|>", one ++ two },
        .{ "<|tool_call|>" ++ a ++ "<|/tool_call|>.", one ++ "." },
        .{ pa, one },
        .{ "\n" ++ pa ++ "; " ++ b ++ "\n", one ++ two },
        .{ "<|python_tag|>" ++ pa ++ ";" ++ b, one ++ two },
        .{ "{\"type\": \"function\", \"name\": \"b\", \"parameters\": {}}", open ++ "{\"type\": \"function\", \"name\": \"b\", \"arguments\": {}}" ++ close },
        .{ "[" ++ a ++ ", " ++ b ++ "]", one ++ two },
        .{ "[{\"name\": 1}]", "[{\"name\": 1}]" },
        // Broken.
        .{ "[TOOL_CALLS][{\"name\":\"a\",\"arguments\":{\"x\":1}", open ++ "{\"name\":\"a\",\"arguments\":{\"x\":1}" ++ close },
        .{ "<|tool_call|>[{\"name\":\"a\",\"argu<|/tool_call|>", open ++ "{\"name\":\"a\",\"argu" ++ close },
        .{ "<|python_tag|>search.call(q=\"x\")", open ++ "search.call(q=\"x\")" ++ close },
        // No calls.
        .{ "{\"name\": \"Anna\", \"age\": 3}", "{\"name\": \"Anna\", \"age\": 3}" },
        .{ "{\"name\": \"An", "{\"name\": \"An" },
        .{ "[TOOL_BOX] <|tool", "[TOOL_BOX] <|tool" },
        .{ "I use " ++ b, "I use " ++ b },
        .{ " two\n", " two\n" },
        .{ open ++ "\n[TOOL_CALLS]\n" ++ close ++ "x", open ++ "\n[TOOL_CALLS]\n" ++ close ++ "x" },
    };
    for (cases) |case| for ([_]usize{ 1, 3, 1000 }) |step| {
        var c: Calls = .{ .on = true };
        var got: [600]u8 = undefined;
        var n: usize = 0;
        var room: [Calls.roomFor(200)]u8 = undefined;
        var at: usize = 0;
        while (at < case[0].len) : (at += step) {
            const said = try c.push(case[0][at..@min(case[0].len, at + step)], &room);
            @memcpy(got[n..][0..said.len], said);
            n += said.len;
        }
        const said = try c.finish(&room);
        @memcpy(got[n..][0..said.len], said);
        try std.testing.expectEqualStrings(case[1], got[0 .. n + said.len]);
        var off: Calls = .{ .on = false };
        try std.testing.expectEqualStrings(case[0], try off.push(case[0], &room));
    };
}
