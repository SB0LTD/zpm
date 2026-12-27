//! Chats out of the studio. The backup is lossless: every branch, every
//! field, byte for byte. The other forms write the chosen branch for people
//! or for training. The page for browsers is one file that loads nothing and
//! runs nothing: all text is escaped and a policy in it forbids the rest.
//!
//! Writes to any `std.Io.Writer`; the memory is the caller's.
const std = @import("std");
const services = @import("studio_services");
const values = @import("json_value.sig");
const parts = @import("chat_parts.sig");

const Chat = services.store.Chat;
const Message = services.store.Message;
const Writer = std.Io.Writer;

pub const Format = enum {
    /// Everything, to be imported again.
    backup,
    markdown,
    text,
    html,
    /// A row a message; several chats get a number and a title.
    csv,
    /// One message a line.
    messages_jsonl,
    /// For training, one chat a line: {"messages": [...]} ...
    chat_jsonl,
    /// ... {"conversations": [{"from", "value"}]} ...
    sharegpt_jsonl,
    /// ... {"instruction", "input", "output", "system", "history"}.
    alpaca_jsonl,

    pub fn extension(f: Format) []const u8 {
        return switch (f) {
            .backup => ".json",
            .markdown => ".md",
            .text => ".txt",
            .html => ".html",
            .csv => ".csv",
            else => ".jsonl",
        };
    }

    pub fn training(f: Format) bool {
        return f == .chat_jsonl or f == .sharegpt_jsonl or f == .alpaca_jsonl;
    }
};

pub const Images = struct {
    ctx: *anyopaque,
    /// The bytes of the picture at `path`, or null when it is gone.
    read: *const fn (ctx: *anyopaque, path: []const u8) ?[]const u8,
};

pub const Options = struct {
    /// What the model thought before it answered.
    reasoning: bool = false,
    /// Tool calls and their results.
    tools: bool = true,
    /// Pictures in the page for browsers; up to 4 MB each.
    images: ?Images = null,
    /// Several chats in one file.
    combined: bool = false,
};

pub const Error = error{ WriteFailed, TooManyMessages, BrokenBranch };

pub const max_image = 4 << 20;

/// The line of messages that ends in `leaf` (0: the newest message), oldest
/// first, as indexes. A chain with a loop or a missing link is an error.
pub fn branch(messages: []const Message, leaf: u64, out: []u32) Error![]const u32 {
    if (messages.len == 0) return out[0..0];
    var at: usize = if (leaf == 0) messages.len - 1 else indexOf(messages, leaf) orelse return error.BrokenBranch;
    var n: usize = 0;
    while (true) {
        if (n == messages.len) return error.BrokenBranch;
        if (n == out.len) return error.TooManyMessages;
        out[n] = @intCast(at);
        n += 1;
        const up = messages[at].parent;
        if (up == 0) break;
        at = indexOf(messages, up) orelse return error.BrokenBranch;
    }
    std.mem.reverse(u32, out[0..n]);
    return out[0..n];
}

/// Ids mostly ascend.
fn indexOf(messages: []const Message, id: u64) ?usize {
    var low: usize = 0;
    var high: usize = messages.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (messages[mid].id < id) low = mid + 1 else high = mid;
    }
    if (low < messages.len and messages[low].id == id) return low;
    for (messages, 0..) |m, i| if (m.id == id) return i;
    return null;
}

pub const Exporter = struct {
    w: *Writer,
    format: Format,
    options: Options = .{},
    /// Chats written.
    chats: u32 = 0,
    /// Chats without a question and an answer: nothing to train on.
    skipped: u32 = 0,

    pub fn begin(e: *Exporter) Error!void {
        switch (e.format) {
            .backup => try e.w.writeAll("{\"format\":\"sb0-studio-chats\",\"version\":1,\"chats\":["),
            .csv => try e.w.writeAll(if (e.options.combined) "chat,title,role,content\r\n" else "role,content\r\n"),
            .html => try e.w.writeAll(page_head),
            else => {},
        }
    }

    pub fn end(e: *Exporter) Error!void {
        switch (e.format) {
            .backup => try e.w.writeAll("\n]}\n"),
            .html => try e.w.writeAll("</body></html>\n"),
            else => {},
        }
        try e.w.flush();
    }

    /// `line` is what `branch` gave; `leaf` the message it ends in.
    /// False when the chat was skipped.
    pub fn chat(e: *Exporter, c: *const Chat, messages: []const Message, line: []const u32) Error!bool {
        if (e.format.training() and !hasExchange(messages, line)) {
            e.skipped += 1;
            return false;
        }
        const w = e.w;
        switch (e.format) {
            .backup => try e.backup(c, messages, if (line.len > 0) messages[line[line.len - 1]].id else 0),
            .markdown, .text => {
                if (e.chats > 0) try w.writeAll(if (e.format == .markdown) "\n---\n\n" else "\n" ++ "=" ** 40 ++ "\n\n");
                if (e.format == .markdown) try w.writeAll("# ");
                try oneLine(w, if (c.title.len > 0) c.title else "Chat");
                try w.writeAll("\n");
                for (line) |i| try e.readable(&messages[i]);
            },
            .html => {
                try w.writeAll("<article><h1 dir=\"auto\">");
                try escape(w, if (c.title.len > 0) c.title else "Chat");
                try w.writeAll("</h1>\n");
                for (line) |i| try e.browser(&messages[i]);
                try w.writeAll("</article>\n");
            },
            .csv => for (line) |i| {
                if (e.options.combined) {
                    try w.print("{d},", .{e.chats + 1});
                    try cell(w, &.{c.title});
                    try w.writeAll(",");
                }
                try w.writeAll(@tagName(known(messages[i].role)));
                try w.writeAll(",\"");
                try e.plain(&messages[i], .quotes);
                try w.writeAll("\"\r\n");
            },
            .messages_jsonl => for (line) |i| {
                var out: Row = .{ .w = w };
                try e.openai(&messages[i], &out, "\n");
                try out.close();
                if (out.any) try w.writeAll("\n");
            },
            .chat_jsonl => {
                try w.writeAll("{\"messages\":[");
                var first = true;
                for (line) |i| {
                    var out: Row = .{ .w = w, .before = if (first) "" else "," };
                    try e.openai(&messages[i], &out, ",");
                    try out.close();
                    if (out.any) first = false;
                }
                try w.writeAll("]}\n");
            },
            .sharegpt_jsonl => try e.sharegpt(messages, line),
            .alpaca_jsonl => try e.alpaca(messages, line),
        }
        e.chats += 1;
        return true;
    }

    // ── Lossless ──

    fn backup(e: *Exporter, c: *const Chat, messages: []const Message, leaf: u64) Error!void {
        const w = e.w;
        try w.print("{s}\n{{\"id\":\"{x}\",\"forked_from\":\"{x}\",\"leaf\":{d},\"created_ms\":{d},\"updated_ms\":{d}", .{ if (e.chats > 0) "," else "", c.id, c.forked_from, leaf, c.created_ms, c.updated_ms });
        inline for (.{ "title", "model", "project", "section", "extra" }) |f| {
            try w.writeAll(",\"" ++ f ++ "\":");
            try string(w, @field(c, f));
        }
        inline for (.{ "pinned", "archived", "unread", "favourite" }) |f| if (@field(c, f)) try w.writeAll(",\"" ++ f ++ "\":true");
        try w.writeAll(",\"messages\":[");
        for (messages, 0..) |m, i| {
            try w.print("{s}\n{{\"id\":{d},\"parent\":{d},\"role\":{d},\"created_ms\":{d}", .{ if (i > 0) "," else "", m.id, m.parent, @backingInt(m.role), m.created_ms });
            inline for (.{ "model", "meta", "content" }) |f| {
                const s = @field(m, f);
                if (std.unicode.utf8ValidateSlice(s)) {
                    try w.writeAll(",\"" ++ f ++ "\":");
                    try string(w, s);
                } else {
                    // Bytes that are no text cannot stand in JSON.
                    try w.writeAll(",\"" ++ f ++ "_base64\":\"");
                    try base64(w, s);
                    try w.writeAll("\"");
                }
            }
            try w.writeAll("}");
        }
        try w.writeAll("]}");
    }

    // ── For people ──

    fn shown(e: *const Exporter, p: parts.Part) bool {
        return switch (p.kind) {
            .reasoning => e.options.reasoning,
            .tool_call, .tool_result => e.options.tools,
            .notice => false,
            else => true,
        };
    }

    fn readable(e: *Exporter, m: *const Message) Error!void {
        const w = e.w;
        const md = e.format == .markdown;
        var any = false;
        var it = parts.Parts.init(m.meta, m.content);
        while (it.next()) |p| {
            if (!e.shown(p)) continue;
            if (!any) try w.print("{s}{s}{s}\n\n", .{ if (md) "\n## " else "\n", speaker(m.role), if (md) "" else ":" });
            if (any and p.kind != .citation) try w.writeAll("\n");
            any = true;
            switch (p.kind) {
                .text, .citation => {
                    try w.writeAll(p.text);
                    if (!std.mem.endsWith(u8, p.text, "\n")) try w.writeAll("\n");
                },
                .image, .file => {
                    try w.writeAll(if (p.kind == .image) "[Image: " else "[File: ");
                    try unescaped(w, p.attrs.get("name"));
                    try w.writeAll("]\n");
                    if (p.text.len > 0) try fenced(w, p.text, md, "");
                },
                .reasoning => {
                    try w.writeAll(if (md) "**Thinking**\n\n" else "Thinking:\n");
                    try fenced(w, p.text, md, "");
                },
                .tool_call => {
                    try w.writeAll(if (md) "**Tool: " else "Tool: ");
                    try unescaped(w, p.attrs.get("name"));
                    try w.writeAll(if (md) "**\n\n" else "\n");
                    try fenced(w, p.text, md, "json");
                },
                .tool_result => {
                    try w.writeAll(if (md) "**Result**\n\n" else "Result:\n");
                    try fenced(w, p.text, md, "");
                },
                .notice => {},
            }
        }
    }

    fn browser(e: *Exporter, m: *const Message) Error!void {
        const w = e.w;
        var any = false;
        var it = parts.Parts.init(m.meta, m.content);
        while (it.next()) |p| {
            if (!e.shown(p)) continue;
            if (!any) try w.print("<section class=\"{s}\"><h2>{s}</h2>\n", .{ @tagName(known(m.role)), speaker(m.role) });
            any = true;
            switch (p.kind) {
                .text, .citation => try prose(w, p.text),
                .image, .file => {
                    if (p.kind == .image) if (e.options.images) |source| {
                        var pb: [2048]u8 = undefined;
                        var a: values.Arena = .{ .buf = &pb };
                        const path = a.string(p.attrs.get("path")) catch "";
                        if (path.len > 0) if (source.read(source.ctx, path)) |bytes| if (bytes.len <= max_image) if (pictureType(bytes)) |mime| {
                            try w.print("<img alt=\"\" src=\"data:{s};base64,", .{mime});
                            try base64(w, bytes);
                            try w.writeAll("\">\n");
                            continue;
                        };
                    };
                    try w.writeAll(if (p.kind == .image) "<p class=\"file\">Image: " else "<p class=\"file\">File: ");
                    try unescapedHtml(w, p.attrs.get("name"));
                    try w.writeAll("</p>\n");
                },
                .reasoning, .tool_call, .tool_result => {
                    try w.writeAll("<details><summary>");
                    if (p.kind == .tool_call) {
                        try w.writeAll("Tool: ");
                        try unescapedHtml(w, p.attrs.get("name"));
                    } else try w.writeAll(if (p.kind == .reasoning) "Thinking" else "Result");
                    try w.writeAll("</summary><pre dir=\"auto\">");
                    try escape(w, p.text);
                    try w.writeAll("</pre></details>\n");
                },
                .notice => {},
            }
        }
        if (any) try w.writeAll("</section>\n");
    }

    // ── For programs ──

    /// The text of a message with its files, as the model saw it.
    fn plain(e: *Exporter, m: *const Message, how: How) Error!void {
        var it = parts.Parts.init(m.meta, m.content);
        while (it.next()) |p| switch (p.kind) {
            .text, .citation, .tool_result => try put(e.w, p.text, how),
            .file => {
                try put(e.w, "\n\n[File: ", how);
                var nb: [1024]u8 = undefined;
                var a: values.Arena = .{ .buf = &nb };
                try put(e.w, a.string(p.attrs.get("name")) catch "", how);
                try put(e.w, "]\n", how);
                try put(e.w, p.text, how);
                try put(e.w, "\n", how);
            },
            .reasoning => if (e.options.reasoning and how != .quotes) {
                try put(e.w, "<think>\n", how);
                try put(e.w, p.text, how);
                try put(e.w, "\n</think>\n\n", how);
            },
            else => {},
        };
    }

    const Row = struct {
        w: *Writer,
        before: []const u8 = "",
        any: bool = false,
        open: bool = false,

        fn start(r: *Row, between: []const u8, role: []const u8) Error!void {
            try r.w.writeAll(if (r.any) between else r.before);
            r.any = true;
            r.open = true;
            try r.w.print("{{\"role\":\"{s}\"", .{role});
        }
        fn close(r: *Row) Error!void {
            if (r.open) try r.w.writeAll("}");
            r.open = false;
        }
    };

    fn openai(e: *Exporter, m: *const Message, out: *Row, between: []const u8) Error!void {
        const w = e.w;
        var calls: usize = 0;
        var said = false;
        var id: []const u8 = "";
        var it = parts.Parts.init(m.meta, m.content);
        while (it.next()) |p| switch (p.kind) {
            .tool_call => calls += 1,
            .tool_result => id = p.attrs.get("id").escaped() orelse "",
            .text, .file, .citation => said = said or p.text.len > 0 or p.kind == .file,
            else => {},
        };
        const role = known(m.role);
        if (role == .tool and !e.options.tools) return;
        if (!e.options.tools) calls = 0;
        if (!said and calls == 0 and role != .tool) return;
        try out.start(between, @tagName(role));
        if (role == .tool and id.len > 0) try w.print(",\"tool_call_id\":\"{s}\"", .{id});
        if (e.options.reasoning) {
            it = parts.Parts.init(m.meta, m.content);
            var first = true;
            while (it.next()) |p| if (p.kind == .reasoning) {
                if (first) try w.writeAll(",\"reasoning_content\":\"");
                first = false;
                try put(w, p.text, .json);
            };
            if (!first) try w.writeAll("\"");
        }
        try w.writeAll(",\"content\":\"");
        const had = e.options.reasoning;
        e.options.reasoning = false;
        try e.plain(m, .json);
        e.options.reasoning = had;
        try w.writeAll("\"");
        if (calls > 0) {
            try w.writeAll(",\"tool_calls\":[");
            it = parts.Parts.init(m.meta, m.content);
            var first = true;
            while (it.next()) |p| if (p.kind == .tool_call) {
                try w.print("{s}{{\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"{s}\",\"arguments\":", .{ if (first) "" else ",", p.attrs.get("id").escaped() orelse "", p.attrs.get("name").escaped() orelse "" });
                first = false;
                try string(w, p.text);
                try w.writeAll("}}");
            };
            try w.writeAll("]");
        }
    }

    fn sharegpt(e: *Exporter, messages: []const Message, line: []const u32) Error!void {
        const w = e.w;
        try w.writeAll("{\"conversations\":[");
        var first = true;
        for (line) |i| {
            const m = &messages[i];
            if (m.role == .tool and !e.options.tools) continue;
            if (hasText(m)) {
                try w.print("{s}{{\"from\":\"{s}\",\"value\":\"", .{ if (first) "" else ",", switch (known(m.role)) {
                    .system => "system",
                    .user => "human",
                    .assistant => "gpt",
                    else => "observation",
                } });
                first = false;
                try e.plain(m, .json);
                try w.writeAll("\"}");
            }
            if (!e.options.tools) continue;
            var it = parts.Parts.init(m.meta, m.content);
            while (it.next()) |p| if (p.kind == .tool_call) {
                try w.print("{s}{{\"from\":\"function_call\",\"value\":\"", .{if (first) "" else ","});
                first = false;
                try put(w, "{\"name\":\"", .json);
                try put(w, p.attrs.get("name").escaped() orelse "", .json);
                try put(w, "\",\"arguments\":", .json);
                try put(w, if (values.valid(p.text)) p.text else "null", .json);
                try put(w, "}", .json);
                try w.writeAll("\"}");
            };
        }
        try w.writeAll("]}\n");
    }

    /// The last question and answer, with those before as history.
    fn alpaca(e: *Exporter, messages: []const Message, line: []const u32) Error!void {
        const w = e.w;
        var system: ?*const Message = null;
        var pairs = Pairs{ .messages = messages, .line = line };
        var last: ?[2]*const Message = null;
        while (pairs.next()) |p| last = p;
        for (line) |i| if (messages[i].role == .system) {
            system = &messages[i];
            break;
        };
        const p = last orelse unreachable;
        try w.writeAll("{\"instruction\":\"");
        try e.plain(p[0], .json);
        try w.writeAll("\",\"input\":\"\",\"output\":\"");
        try e.plain(p[1], .json);
        try w.writeAll("\"");
        if (system) |s| {
            try w.writeAll(",\"system\":\"");
            try e.plain(s, .json);
            try w.writeAll("\"");
        }
        try w.writeAll(",\"history\":[");
        pairs.at = 0;
        var first = true;
        while (pairs.next()) |q| {
            if (q[0] == p[0]) break;
            try w.writeAll(if (first) "[\"" else ",[\"");
            first = false;
            try e.plain(q[0], .json);
            try w.writeAll("\",\"");
            try e.plain(q[1], .json);
            try w.writeAll("\"]");
        }
        try w.writeAll("]}\n");
    }
};

/// Questions with the last text that answered each.
const Pairs = struct {
    messages: []const Message,
    line: []const u32,
    at: usize = 0,

    fn next(p: *Pairs) ?[2]*const Message {
        var question: ?*const Message = null;
        var answer: ?*const Message = null;
        while (p.at < p.line.len) : (p.at += 1) {
            const m = &p.messages[p.line[p.at]];
            if (!hasText(m)) continue;
            if (m.role == .user) {
                if (answer != null) break;
                question = m;
            } else if (m.role == .assistant and question != null) answer = m;
        }
        return .{ question orelse return null, answer orelse return null };
    }
};

fn hasExchange(messages: []const Message, line: []const u32) bool {
    var p: Pairs = .{ .messages = messages, .line = line };
    return p.next() != null;
}

fn hasText(m: *const Message) bool {
    var it = parts.Parts.init(m.meta, m.content);
    while (it.next()) |p| switch (p.kind) {
        .text, .citation, .file, .tool_result => if (std.mem.trim(u8, p.text, " \t\r\n").len > 0) return true,
        else => {},
    };
    return false;
}

fn known(role: services.store.Role) services.store.Role {
    return switch (role) {
        .system, .user, .assistant, .tool => role,
        else => .user,
    };
}

fn speaker(role: services.store.Role) []const u8 {
    return switch (role) {
        .system => "System",
        .assistant => "Assistant",
        .tool => "Tool",
        else => "User",
    };
}

const How = enum { json, quotes };

fn put(w: *Writer, s: []const u8, how: How) Error!void {
    switch (how) {
        .json => try jsonText(w, s),
        .quotes => {
            var it = std.mem.splitScalar(u8, s, '"');
            var first = true;
            while (it.next()) |x| {
                if (!first) try w.writeAll("\"\"");
                first = false;
                try w.writeAll(x);
            }
        },
    }
}

fn cell(w: *Writer, all: []const []const u8) Error!void {
    try w.writeAll("\"");
    for (all) |s| try put(w, s, .quotes);
    try w.writeAll("\"");
}

pub fn string(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeAll("\"");
    try jsonText(w, s);
    try w.writeAll("\"");
}

/// Escaped for a JSON string; bytes that are no UTF-8 become U+FFFD.
pub fn jsonText(w: *Writer, s: []const u8) Writer.Error!void {
    const ok = std.unicode.utf8ValidateSlice(s);
    var from: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        var len: usize = 1;
        const e: []const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11, 12, 14...31, 127 => "",
            128...255 => blk: {
                if (ok) {
                    i += 1;
                    continue;
                }
                len = std.unicode.utf8ByteSequenceLength(c) catch 1;
                if (len > 1 and i + len <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..len])) {
                    i += len;
                    continue;
                }
                len = 1;
                break :blk "\u{FFFD}";
            },
            else => {
                i += 1;
                continue;
            },
        };
        try w.writeAll(s[from..i]);
        if (e.len > 0) try w.writeAll(e) else try w.print("\\u{x:0>4}", .{c});
        i += len;
        from = i;
    }
    try w.writeAll(s[from..]);
}

/// A JSON string value as plain text, on one line.
fn unescaped(w: *Writer, v: values.Value) Error!void {
    var buf: [1024]u8 = undefined;
    var a: values.Arena = .{ .buf = &buf };
    try oneLine(w, a.string(v) catch "");
}

fn unescapedHtml(w: *Writer, v: values.Value) Error!void {
    var buf: [1024]u8 = undefined;
    var a: values.Arena = .{ .buf = &buf };
    try escape(w, a.string(v) catch "");
}

fn oneLine(w: *Writer, s: []const u8) Error!void {
    var it = std.mem.tokenizeAny(u8, s, "\r\n");
    var first = true;
    while (it.next()) |x| {
        if (!first) try w.writeAll(" ");
        first = false;
        try w.writeAll(x);
    }
}

/// In a fence longer than any inside.
fn fenced(w: *Writer, s: []const u8, md: bool, language: []const u8) Error!void {
    if (!md) {
        try w.writeAll(s);
        if (!std.mem.endsWith(u8, s, "\n")) try w.writeAll("\n");
        return;
    }
    var longest: usize = 2;
    var run: usize = 0;
    for (s) |c| {
        run = if (c == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    try w.splatByteAll('`', longest + 1);
    try w.print("{s}\n", .{language});
    try w.writeAll(s);
    if (!std.mem.endsWith(u8, s, "\n")) try w.writeAll("\n");
    try w.splatByteAll('`', longest + 1);
    try w.writeAll("\n");
}

const page_head =
    \\<!doctype html>
    \\<html><head><meta charset="utf-8">
    \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:">
    \\<meta name="viewport" content="width=device-width"><meta name="referrer" content="no-referrer"><title>Chats</title>
    \\<style>
    \\:root{color-scheme:light dark}body{font:16px/1.55 system-ui,sans-serif;max-width:46rem;margin:2rem auto;padding:0 1rem}
    \\h1{font-size:1.5rem}h2{font-size:.8rem;opacity:.65;margin:0 0 .3rem}section{margin:1.2rem 0}
    \\.user{background:#8882;border-radius:.8rem;padding:.8rem 1rem}p{white-space:pre-wrap;overflow-wrap:anywhere;margin:.5rem 0}
    \\pre{background:#8881;border-radius:.5rem;padding:.7rem;overflow:auto}details pre{white-space:pre-wrap}.file{opacity:.7}
    \\img{max-width:100%}article+article{border-top:1px solid #8886;margin-top:2.5rem}
    \\</style></head><body>
    \\
;

/// Fenced code as code, the rest as paragraphs. Marks stay as typed.
fn prose(w: *Writer, s: []const u8) Error!void {
    var rest = s;
    while (rest.len > 0) {
        const at = fenceAt(rest) orelse {
            try paragraph(w, rest);
            return;
        };
        try paragraph(w, rest[0..at]);
        const line = std.mem.findScalarPos(u8, rest, at, '\n') orelse rest.len;
        const body = rest[@min(line + 1, rest.len)..];
        const stop = fenceAt(body) orelse body.len;
        try w.writeAll("<pre><code>");
        try escape(w, body[0..stop]);
        try w.writeAll("</code></pre>\n");
        const after = std.mem.findScalarPos(u8, body, stop, '\n') orelse body.len;
        rest = body[@min(after + 1, body.len)..];
    }
}

fn fenceAt(s: []const u8) ?usize {
    var i: usize = 0;
    while (std.mem.findPos(u8, s, i, "```")) |at| {
        const line = if (std.mem.findScalarLast(u8, s[0..at], '\n')) |n| n + 1 else 0;
        if (std.mem.trim(u8, s[line..at], " \t").len == 0) return line;
        i = std.mem.findScalarPos(u8, s, at, '\n') orelse return null;
    }
    return null;
}

fn paragraph(w: *Writer, s: []const u8) Error!void {
    const t = std.mem.trim(u8, s, "\r\n");
    if (t.len == 0) return;
    try w.writeAll("<p dir=\"auto\">");
    try escape(w, t);
    try w.writeAll("</p>\n");
}

fn escape(w: *Writer, s: []const u8) Error!void {
    var from: usize = 0;
    for (s, 0..) |c, i| {
        const e = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            0...8, 11, 12, 14...31 => "\u{FFFD}",
            else => continue,
        };
        try w.writeAll(s[from..i]);
        try w.writeAll(e);
        from = i + 1;
    }
    try w.writeAll(s[from..]);
}

/// Only pictures that cannot hold scripts.
fn pictureType(b: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, b, "\xFF\xD8\xFF")) return "image/jpeg";
    if (std.mem.startsWith(u8, b, "GIF8")) return "image/gif";
    if (b.len > 12 and std.mem.startsWith(u8, b, "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) return "image/webp";
    return null;
}

pub fn base64(w: *Writer, s: []const u8) Writer.Error!void {
    var buf: [1024]u8 = undefined;
    var rest = s;
    while (rest.len > 0) {
        const n = @min(rest.len, 3 * 256);
        try w.writeAll(std.base64.standard.Encoder.encode(&buf, rest[0..n]));
        rest = rest[n..];
    }
}
