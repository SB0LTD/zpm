//! Tool arguments as one canonical JSON text. What the user is shown, what
//! is checked, what is hashed for a remembered approval and what is executed
//! are the same bytes, so no two readers can understand them differently:
//! repeated keys are refused, escapes are resolved, blanks removed, and
//! characters that hide or reorder text on a screen are written as \u....
const std = @import("std");
const pull = @import("json_pull");
const protocol = @import("engine_protocol");

pub const Error = error{ BadJson, RepeatedKey, TooDeep, TooManyKeys, Full };
pub const max_depth = 32;
const max_keys = 256;

pub const Writer = pull.Writer;

/// One strict JSON value, rewritten canonically.
pub fn canonical(source: []const u8, out: []u8) Error![]const u8 {
    if (!protocol.validValue(source)) return error.BadJson;
    var c: Canon = .{ .source = source, .out = out };
    try c.value(0);
    return out[0..c.len];
}

/// The same for an object only.
pub fn canonicalObject(source: []const u8, out: []u8) Error![]const u8 {
    const start = std.mem.findNone(u8, source, " \t\r\n") orelse return error.BadJson;
    if (source[start] != '{') return error.BadJson;
    return canonical(source, out);
}

const Canon = struct {
    source: []const u8,
    out: []u8,
    at: usize = 0,
    len: usize = 0,

    fn blank(c: *Canon) void {
        while (c.at < c.source.len and std.mem.findScalar(u8, " \t\r\n", c.source[c.at]) != null) c.at += 1;
    }
    fn put(c: *Canon, bytes: []const u8) Error!void {
        if (bytes.len > c.out.len - c.len) return error.Full;
        @memcpy(c.out[c.len..][0..bytes.len], bytes);
        c.len += bytes.len;
    }
    fn value(c: *Canon, depth: usize) Error!void {
        if (depth > max_depth) return error.TooDeep;
        c.blank();
        switch (c.source[c.at]) {
            '{' => {
                var keys: [max_keys][2]usize = undefined;
                var n: usize = 0;
                c.at += 1;
                try c.put("{");
                while (true) {
                    c.blank();
                    if (c.source[c.at] == '}') break;
                    if (c.source[c.at] == ',') {
                        c.at += 1;
                        continue;
                    }
                    if (n > 0) try c.put(",");
                    if (n == max_keys) return error.TooManyKeys;
                    const from = c.len;
                    try c.string();
                    const key = c.out[from..c.len];
                    for (keys[0..n]) |k| if (std.mem.eql(u8, c.out[k[0]..k[1]], key)) return error.RepeatedKey;
                    keys[n] = .{ from, c.len };
                    n += 1;
                    c.blank();
                    c.at += 1; // the colon
                    try c.put(":");
                    try c.value(depth + 1);
                }
                c.at += 1;
                try c.put("}");
            },
            '[' => {
                c.at += 1;
                try c.put("[");
                var first = true;
                while (true) {
                    c.blank();
                    if (c.source[c.at] == ']') break;
                    if (c.source[c.at] == ',') {
                        c.at += 1;
                        continue;
                    }
                    if (!first) try c.put(",");
                    first = false;
                    try c.value(depth + 1);
                }
                c.at += 1;
                try c.put("]");
            },
            '"' => try c.string(),
            else => {
                const start = c.at;
                while (c.at < c.source.len and std.mem.findScalar(u8, " \t\r\n,]}", c.source[c.at]) == null) c.at += 1;
                try c.put(c.source[start..c.at]);
            },
        }
    }
    fn string(c: *Canon) Error!void {
        c.at += 1;
        try c.put("\"");
        while (c.source[c.at] != '"') {
            var cp: u21 = undefined;
            if (c.source[c.at] == '\\') {
                const e = c.source[c.at + 1];
                c.at += 2;
                cp = switch (e) {
                    'b' => 8,
                    'f' => 12,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'u' => unit: {
                        const high = try c.hex();
                        if (high < 0xD800 or high > 0xDFFF) break :unit high;
                        if (high > 0xDBFF or c.at + 6 > c.source.len or c.source[c.at] != '\\' or c.source[c.at + 1] != 'u') return error.BadJson;
                        c.at += 2;
                        const low = try c.hex();
                        if (low < 0xDC00 or low > 0xDFFF) return error.BadJson;
                        break :unit 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
                    },
                    else => e,
                };
            } else {
                const n = std.unicode.utf8ByteSequenceLength(c.source[c.at]) catch return error.BadJson;
                if (c.at + n > c.source.len) return error.BadJson;
                cp = std.unicode.utf8Decode(c.source[c.at..][0..n]) catch return error.BadJson;
                c.at += n;
            }
            try c.char(cp);
        }
        c.at += 1;
        try c.put("\"");
    }
    fn hex(c: *Canon) Error!u21 {
        if (c.at + 4 > c.source.len) return error.BadJson;
        const v = std.fmt.parseInt(u16, c.source[c.at..][0..4], 16) catch return error.BadJson;
        c.at += 4;
        return v;
    }
    fn char(c: *Canon, cp: u21) Error!void {
        switch (cp) {
            '"' => return c.put("\\\""),
            '\\' => return c.put("\\\\"),
            '\n' => return c.put("\\n"),
            '\r' => return c.put("\\r"),
            '\t' => return c.put("\\t"),
            else => {},
        }
        var buf: [12]u8 = undefined;
        if (cp < 0x20 or invisible(cp)) {
            if (cp < 0x10000) return c.put(std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{cp}) catch unreachable);
            const v = cp - 0x10000;
            return c.put(std.fmt.bufPrint(&buf, "\\u{x:0>4}\\u{x:0>4}", .{ 0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF) }) catch unreachable);
        }
        return c.put(buf[0 .. std.unicode.utf8Encode(cp, &buf) catch return error.BadJson]);
    }
};

/// Characters that show nothing or change the order of what is around them:
/// they can make a shown text differ from the real one.
pub fn invisible(cp: u21) bool {
    return switch (cp) {
        0x7F...0x9F, 0xAD, 0x34F, 0x61C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF9...0xFFFB, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF => true,
        else => false,
    };
}

/// Text written by somebody else, for a screen or a prompt: control and
/// invisible characters dropped, blanks kept, cut at `max` bytes with "...".
pub fn plain(text: []const u8, max: usize, out: []u8) []const u8 {
    const limit = @min(max, out.len);
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[at]) catch {
            at += 1;
            continue;
        };
        if (at + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[at..][0..len]) catch {
            at += 1;
            continue;
        };
        defer at += len;
        if (invisible(cp) or (cp < 0x20 and cp != '\n' and cp != '\t')) continue;
        if (n + len + 3 > limit) {
            const dots = @min(3, limit - n);
            @memcpy(out[n..][0..dots], "..."[0..dots]);
            return out[0 .. n + dots];
        }
        @memcpy(out[n..][0..len], text[at..][0..len]);
        n += len;
    }
    return out[0..n];
}

// ── Reading (of canonical or at least valid text) ──

/// The raw value of a member of an object; null when absent.
pub fn get(object: []const u8, key: []const u8) ?[]const u8 {
    var r = pull.Reader.init(object);
    if (r.next().kind != .begin_object) return null;
    const token = r.findKey(key) orelse return null;
    return r.raw(token);
}

/// A string value's text; `out` must hold it.
pub fn string(raw: []const u8, out: []u8) ?[]const u8 {
    if (raw.len < 2 or raw[0] != '"') return null;
    return pull.unescape(raw[1 .. raw.len - 1], out);
}

pub fn getString(object: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    return string(get(object, key) orelse return null, out);
}

pub fn getInt(object: []const u8, key: []const u8) ?i64 {
    return integer(get(object, key) orelse return null);
}

/// Whole numbers, "3.0" included.
pub fn integer(raw: []const u8) ?i64 {
    if (raw.len == 0 or !(raw[0] == '-' or std.ascii.isDigit(raw[0]))) return null;
    if (std.fmt.parseInt(i64, raw, 10)) |v| return v else |_| {}
    const f = std.fmt.parseFloat(f64, raw) catch return null;
    if (@floor(f) != f or @abs(f) > 9007199254740991) return null;
    return @intFromFloat(f);
}

pub fn getBool(object: []const u8, key: []const u8) ?bool {
    const raw = get(object, key) orelse return null;
    if (std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "false")) return false;
    return null;
}

/// Walks the elements of an array.
pub const Items = struct {
    reader: pull.Reader,
    ok: bool,

    pub fn init(array: []const u8) Items {
        var r = pull.Reader.init(array);
        return .{ .ok = r.next().kind == .begin_array, .reader = r };
    }
    pub fn next(self: *Items) ?[]const u8 {
        if (!self.ok) return null;
        const token = self.reader.next();
        if (token.kind == .end_array or token.kind == .end or token.kind == .err) {
            self.ok = false;
            return null;
        }
        return self.reader.raw(token);
    }
};

/// Walks the members of an object.
pub const Members = struct {
    reader: pull.Reader,
    ok: bool,
    pub const Member = struct { key: []const u8, value: []const u8 };

    pub fn init(object: []const u8) Members {
        var r = pull.Reader.init(object);
        return .{ .ok = r.next().kind == .begin_object, .reader = r };
    }
    /// The key is as written, still escaped.
    pub fn next(self: *Members) ?Member {
        if (!self.ok) return null;
        const key = self.reader.next();
        if (key.kind != .string) {
            self.ok = false;
            return null;
        }
        const name = self.reader.str(key);
        const token = self.reader.next();
        return .{ .key = name, .value = self.reader.raw(token) orelse return null };
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "json: one text for every reader" {
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("{\"a\":[1,true,null],\"b\":\"x/\\ny\"}", try canonical(" { \"a\" : [ 1 , true, null ] ,\n \"\\u0062\":\"x\\/\\u000ay\" } ", &out));
    try testing.expectError(error.RepeatedKey, canonical("{\"path\":\"ok\",\"p\\u0061th\":\"evil\"}", &out));
    try testing.expectError(error.BadJson, canonical("{\"a\":1} {\"a\":2}", &out));
    try testing.expectError(error.BadJson, canonicalObject("[1]", &out));
    try testing.expectError(error.BadJson, canonical("{\"a\":\"\\ud800\"}", &out));
    try testing.expectError(error.Full, canonical("{\"a\":\"0123456789\"}", out[0..8]));
    const deep: [80]u8 = @splat('[');
    const end: [80]u8 = @splat(']');
    try testing.expect(std.meta.isError(canonical(&(deep ++ end), &out)));
}

test "json: characters that hide text are visible" {
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("\"rm \\u202e x\\u200b \\udb40\\udc41\"", try canonical("\"rm \u{202e} x\u{200b} \u{e0041}\"", &out));
    try testing.expectEqualStrings("\"\u{5e9}\u{5dc}\"", try canonical("\"\u{5e9}\u{5dc}\"", &out));
    try testing.expectEqualStrings("ab c", plain("a\u{200b}b\x1b \u{202e}c", 100, &out));
    try testing.expectEqualStrings("abcd...", plain("abcdefghij", 7, &out));
}

test "json: reading" {
    const o = "{\"s\":\"a\\nb\",\"n\":3.0,\"b\":false,\"l\":[1,{\"x\":2},\"y\"]}";
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("a\nb", getString(o, "s", &buf).?);
    try testing.expectEqual(@as(?i64, 3), getInt(o, "n"));
    try testing.expectEqual(@as(?bool, false), getBool(o, "b"));
    try testing.expectEqual(@as(?i64, null), getInt(o, "s"));
    var it: Items = .init(get(o, "l").?);
    try testing.expectEqualStrings("1", it.next().?);
    try testing.expectEqualStrings("{\"x\":2}", it.next().?);
    try testing.expectEqualStrings("\"y\"", it.next().?);
    try testing.expect(it.next() == null);
}
