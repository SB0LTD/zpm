//! How the studio stores a message: `content` holds the pieces one after
//! another, each its attributes (a JSON object or nothing) and then its text;
//! `meta` says how long each is. The form is the one of the studio's chat
//! model; this file reads and writes it for export and import.
const std = @import("std");
const json = @import("json_pull");
const values = @import("json_value.sig");
const Value = values.Value;

pub const Kind = enum(u8) { text, reasoning, tool_call, tool_result, image, file, citation, notice };

pub const Part = struct {
    kind: Kind,
    /// A JSON object: tool calls carry id and name, files name, type, path.
    attrs: Value = .{},
    text: []const u8 = "",
};

pub const max_parts = 512;

/// The pieces of a stored message. When the lengths do not add up, the whole
/// content is one text, as in the chat model.
pub const Parts = struct {
    items: Value.Items = .{ .r = json.Reader.init("") },
    rest: []const u8,
    whole: bool,

    pub fn init(meta: []const u8, content: []const u8) Parts {
        var p: Parts = .{ .rest = content, .whole = true };
        if (meta.len == 0 or !values.valid(meta)) return p;
        const list = Value.of(meta).get("parts");
        if (list.kind() != .list) return p;
        var total: usize = 0;
        var n: usize = 0;
        var it = list.items();
        while (it.next()) |row| {
            const h = head(row) orelse return p;
            total += @as(usize, h[1]) + h[2];
            n += 1;
        }
        if (total != content.len or n > max_parts or (n == 0 and content.len > 0)) return p;
        p.whole = false;
        p.items = list.items();
        return p;
    }

    fn head(row: Value) ?struct { Kind, u32, u32 } {
        var it = row.items();
        const name = (it.next() orelse return null).escaped() orelse return null;
        const kind = std.meta.stringToEnum(Kind, name) orelse return null;
        const attrs = (it.next() orelse return null).int(u32) orelse return null;
        const len = (it.next() orelse return null).int(u32) orelse return null;
        return .{ kind, attrs, len };
    }

    pub fn next(p: *Parts) ?Part {
        if (p.whole) {
            if (p.rest.len == 0) return null;
            defer p.rest = "";
            return .{ .kind = .text, .text = p.rest };
        }
        const kind, const attrs, const len = head(p.items.next() orelse return null) orelse return null;
        defer p.rest = p.rest[attrs + len ..];
        const a = p.rest[0..attrs];
        return .{ .kind = kind, .attrs = if (values.valid(a)) Value.of(a) else .{}, .text = p.rest[attrs..][0..len] };
    }
};

pub const Error = error{ TextFull, TooManyParts };

/// Puts a message together in the caller's memory.
pub const Builder = struct {
    text: values.Arena,
    heads: [max_parts]struct { kind: Kind, attrs: u32, len: u32 } = undefined,
    n: usize = 0,

    pub fn init(buf: []u8) Builder {
        return .{ .text = .{ .buf = buf } };
    }

    pub fn clear(b: *Builder) void {
        b.text.len = 0;
        b.n = 0;
    }

    pub const Attr = struct { []const u8, Value };

    /// Begin a piece; its text is what is added to `text` until `end`.
    pub fn begin(b: *Builder, kind: Kind, attrs: []const Attr) Error!void {
        if (b.n == max_parts) return error.TooManyParts;
        const start = b.text.len;
        var any = false;
        for (attrs) |a| {
            const raw = a[1].escaped() orelse continue;
            if (raw.len == 0 or raw.len > 1024) continue;
            for ([_][]const u8{ if (any) "," else "{", "\"", a[0], "\":\"", raw, "\"" }) |s| _ = try b.text.add(s);
            any = true;
        }
        if (any) _ = try b.text.add("}");
        b.heads[b.n] = .{ .kind = kind, .attrs = @intCast(b.text.len - start), .len = @intCast(b.text.len) };
    }

    pub fn end(b: *Builder) void {
        const h = &b.heads[b.n];
        h.len = @intCast(b.text.len - h.len);
        b.n += 1;
    }

    /// Without a text and without attributes the piece never was.
    pub fn endOrDrop(b: *Builder) void {
        b.end();
        const h = b.heads[b.n - 1];
        if (h.len == 0 and h.attrs == 0) b.n -= 1;
    }

    pub fn add(b: *Builder, kind: Kind, attrs: []const Attr, text: []const u8) Error!void {
        try b.begin(kind, attrs);
        _ = try b.text.add(text);
        b.endOrDrop();
    }

    pub const Done = struct { content: []const u8, meta: []const u8 };

    pub fn finish(b: *Builder) Error!Done {
        const content = b.text.buf[0..b.text.len];
        // Plain text needs no description.
        if (b.n == 0 or (b.n == 1 and b.heads[0].kind == .text and b.heads[0].attrs == 0)) return .{ .content = content, .meta = "" };
        var w = json.Writer.init(b.text.buf[b.text.len..]);
        w.beginObject();
        w.key("parts");
        w.beginArray();
        for (b.heads[0..b.n]) |h| {
            w.beginArray();
            w.string(@tagName(h.kind));
            w.int(h.attrs);
            w.int(h.len);
            w.endArray();
        }
        w.endArray();
        w.endObject();
        if (w.overflow) return error.TextFull;
        return .{ .content = content, .meta = w.bytes() };
    }
};

test "chat parts: written and read back" {
    const testing = std.testing;
    var buf: [512]u8 = undefined;
    var b = Builder.init(&buf);
    try b.add(.text, &.{}, "see");
    try b.add(.tool_call, &.{ .{ "id", Value.of("\"c1\"") }, .{ "name", Value.of("\"a \\\"b\\\"\"") } }, "{}");
    try b.add(.text, &.{}, "");
    const d = try b.finish();
    var p = Parts.init(d.meta, d.content);
    try testing.expectEqualStrings("see", p.next().?.text);
    const c = p.next().?;
    try testing.expectEqualStrings("a \\\"b\\\"", c.attrs.get("name").escaped().?);
    try testing.expectEqualStrings("{}", c.text);
    try testing.expect(p.next() == null);
    p = Parts.init("{\"parts\":[[\"text\",0,99]]}", "whole");
    try testing.expectEqualStrings("whole", p.next().?.text);
    try testing.expect(p.next() == null);
}
