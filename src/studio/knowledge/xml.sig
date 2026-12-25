//! Reading XML piece by piece, for the files inside office documents. No
//! document type, no entities but the five of XML and character numbers:
//! the ways an XML file can grow or reach outside do not exist here.
const std = @import("std");

pub const Event = union(enum) {
    /// `closed`: written as <x/>; no `end` follows.
    start: struct { name: []const u8, attrs: []const u8, closed: bool },
    end: []const u8,
    /// Characters as written; see `Text`.
    text: struct { raw: []const u8, literal: bool },
};

pub const Reader = struct {
    s: []const u8,
    i: usize = 0,

    pub fn next(r: *Reader) ?Event {
        while (r.i < r.s.len) {
            if (r.s[r.i] != '<') {
                const start = r.i;
                r.i = std.mem.findScalarPos(u8, r.s, r.i, '<') orelse r.s.len;
                return .{ .text = .{ .raw = r.s[start..r.i], .literal = false } };
            }
            const rest = r.s[r.i..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                r.i = after(r.s, r.i + 4, "-->");
            } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                const start = r.i + 9;
                r.i = after(r.s, start, "]]>");
                const end = if (r.i >= start + 3 and std.mem.endsWith(u8, r.s[start..r.i], "]]>")) r.i - 3 else r.i;
                return .{ .text = .{ .raw = r.s[start..end], .literal = true } };
            } else if (rest.len > 1 and (rest[1] == '?' or rest[1] == '!')) {
                r.i = after(r.s, r.i, ">");
            } else {
                // Up to the closing bracket, which may stand in quotes.
                var j = r.i + 1;
                var quote: u8 = 0;
                while (j < r.s.len) : (j += 1) {
                    const c = r.s[j];
                    if (quote != 0) {
                        if (c == quote) quote = 0;
                    } else if (c == '"' or c == '\'') quote = c else if (c == '>') break;
                }
                const inner = r.s[r.i + 1 .. j];
                r.i = @min(j + 1, r.s.len);
                if (inner.len == 0) continue;
                if (inner[0] == '/') return .{ .end = local(std.mem.trim(u8, inner[1..], " \t\r\n")) };
                const closed = inner[inner.len - 1] == '/';
                const body = if (closed) inner[0 .. inner.len - 1] else inner;
                const n = std.mem.findAny(u8, body, " \t\r\n") orelse body.len;
                return .{ .start = .{ .name = local(body[0..n]), .attrs = body[n..], .closed = closed } };
            }
        }
        return null;
    }

    /// Pass over everything up to the end of the element just started.
    pub fn skip(r: *Reader, name: []const u8) void {
        var depth: usize = 1;
        while (depth > 0) switch (r.next() orelse return) {
            .start => |e| if (!e.closed and std.mem.eql(u8, e.name, name)) {
                depth += 1;
            },
            .end => |n| if (std.mem.eql(u8, n, name)) {
                depth -= 1;
            },
            .text => {},
        };
    }
};

fn after(s: []const u8, from: usize, mark: []const u8) usize {
    const at = std.mem.findPos(u8, s, @min(from, s.len), mark) orelse return s.len;
    return at + mark.len;
}

fn local(name: []const u8) []const u8 {
    const colon = std.mem.findScalarLast(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

/// The raw value of an attribute, by its name without a prefix.
pub fn attr(attrs: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, attrs, i, '=')) |eq| {
        const key = std.mem.trim(u8, attrs[i..eq], " \t\r\n");
        var j = eq + 1;
        while (j < attrs.len and (attrs[j] == ' ' or attrs[j] == '\t' or attrs[j] == '\r' or attrs[j] == '\n')) j += 1;
        if (j >= attrs.len or (attrs[j] != '"' and attrs[j] != '\'')) return null;
        const end = std.mem.findScalarPos(u8, attrs, j + 1, attrs[j]) orelse return null;
        if (std.mem.eql(u8, local(key), name)) return attrs[j + 1 .. end];
        i = end + 1;
    }
    return null;
}

/// The characters of raw text, references resolved.
pub const Text = struct {
    s: []const u8,
    literal: bool = false,
    i: usize = 0,

    pub const Piece = union(enum) { bytes: []const u8, cp: u32 };

    pub fn next(t: *Text) ?Piece {
        if (t.i >= t.s.len) return null;
        if (t.literal) {
            defer t.i = t.s.len;
            return .{ .bytes = t.s[t.i..] };
        }
        if (t.s[t.i] != '&') {
            const start = t.i;
            t.i = std.mem.findScalarPos(u8, t.s, t.i, '&') orelse t.s.len;
            return .{ .bytes = t.s[start..t.i] };
        }
        const window = t.s[t.i + 1 .. @min(t.s.len, t.i + 13)];
        const end = std.mem.findScalar(u8, window, ';') orelse {
            t.i += 1;
            return .{ .cp = '&' };
        };
        const name = window[0..end];
        if (reference(name)) |cp| {
            t.i += end + 2;
            return .{ .cp = cp };
        }
        t.i += 1;
        return .{ .cp = '&' };
    }

    fn reference(name: []const u8) ?u32 {
        const named = .{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' } };
        inline for (named) |n| if (std.mem.eql(u8, name, n[0])) return n[1];
        return number(name);
    }

    pub fn number(name: []const u8) ?u32 {
        if (name.len < 2 or name[0] != '#') return null;
        const hex = name[1] == 'x' or name[1] == 'X';
        const v = std.fmt.parseInt(u32, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return null;
        return if (v == 0 or v > 0x10FFFF or (v >= 0xD800 and v < 0xE000)) 0xFFFD else v;
    }
};

/// Raw text into a buffer; null when it does not fit.
pub fn plain(raw: []const u8, out: []u8) ?[]const u8 {
    var t: Text = .{ .s = raw };
    var n: usize = 0;
    while (t.next()) |p| {
        var buf: [4]u8 = undefined;
        const b: []const u8 = switch (p) {
            .bytes => |b| b,
            .cp => |cp| buf[0 .. std.unicode.utf8Encode(@intCast(cp), &buf) catch unreachable],
        };
        if (b.len > out.len - n) return null;
        @memcpy(out[n..][0..b.len], b);
        n += b.len;
    }
    return out[0..n];
}

test "xml: events, attributes, references" {
    const testing = std.testing;
    var r: Reader = .{ .s = "<?xml version='1'?><!DOCTYPE x [<!ENTITY a 'b'>]><w:p w:id=\"1>2\" b = 'x'>a&amp;b<br/><![CDATA[<&]]></w:p><!-- <x> -->" };
    // The declaration's inner bracket ends at its first '>': its rest is text.
    while (r.next()) |e| if (e == .start) {
        try testing.expectEqualStrings("p", e.start.name);
        try testing.expectEqualStrings("1>2", attr(e.start.attrs, "id").?);
        try testing.expectEqualStrings("x", attr(e.start.attrs, "b").?);
        break;
    };
    try testing.expectEqualStrings("a&amp;b", r.next().?.text.raw);
    try testing.expect(r.next().?.start.closed);
    try testing.expectEqualStrings("<&", r.next().?.text.raw);
    try testing.expectEqualStrings("p", r.next().?.end);
    try testing.expect(r.next() == null);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("a&b\u{5d0}&nope;&", plain("a&amp;b&#x5D0;&nope;&", &buf).?);
}
