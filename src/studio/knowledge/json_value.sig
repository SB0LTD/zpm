//! Looking things up in JSON text that comes from strangers. Values are
//! slices of the text; `valid` checks the grammar once (nesting at most
//! 128 deep), after which lookups cannot run astray.
const std = @import("std");
const json = @import("json_pull");

pub const max_depth = 128;

/// Strict grammar of one value with nothing after it.
pub fn valid(s: []const u8) bool {
    var i: usize = 0;
    var stack: [max_depth]u8 = undefined;
    var depth: usize = 0;
    // What may come: a value, a value or the end of a list, a key or the end
    // of an object, a key, or what follows a value.
    var want: enum { value, value_or_end, key_or_end, key, after } = .value;
    while (true) {
        while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r')) i += 1;
        if (i == s.len) return want == .after and depth == 0;
        const c = s[i];
        switch (want) {
            .key, .key_or_end => {
                if (c == '}' and want == .key_or_end) {
                    depth -= 1;
                    i += 1;
                    want = .after;
                    continue;
                }
                i = string(s, i) orelse return false;
                while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r')) i += 1;
                if (i == s.len or s[i] != ':') return false;
                i += 1;
                want = .value;
            },
            .after => {
                if (depth == 0) return false;
                i += 1;
                const in = stack[depth - 1];
                if (c == ',') {
                    want = if (in == '{') .key else .value;
                } else if ((c == '}' and in == '{') or (c == ']' and in == '[')) {
                    depth -= 1;
                } else return false;
            },
            .value, .value_or_end => {
                if (c == ']' and want == .value_or_end) {
                    depth -= 1;
                    i += 1;
                    want = .after;
                    continue;
                }
                want = .after;
                switch (c) {
                    '{', '[' => {
                        if (depth == max_depth) return false;
                        stack[depth] = c;
                        depth += 1;
                        i += 1;
                        want = if (c == '{') .key_or_end else .value_or_end;
                    },
                    '"' => i = string(s, i) orelse return false,
                    't' => i = word(s, i, "true") orelse return false,
                    'f' => i = word(s, i, "false") orelse return false,
                    'n' => i = word(s, i, "null") orelse return false,
                    else => i = number(s, i) orelse return false,
                }
            },
        }
    }
}

fn word(s: []const u8, i: usize, w: []const u8) ?usize {
    return if (std.mem.startsWith(u8, s[i..], w)) i + w.len else null;
}

fn string(s: []const u8, at: usize) ?usize {
    if (s[at] != '"') return null;
    var i = at + 1;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => return i + 1,
        '\\' => {
            i += 1;
            if (i == s.len) return null;
            switch (s[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    if (s.len - i < 5) return null;
                    for (s[i + 1 ..][0..4]) |c| if (!std.ascii.isHex(c)) return null;
                    i += 4;
                },
                else => return null,
            }
        },
        0...31 => return null,
        else => {},
    };
    return null;
}

fn number(s: []const u8, at: usize) ?usize {
    var i = at;
    if (i < s.len and s[i] == '-') i += 1;
    const int = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == int or (s[int] == '0' and i > int + 1)) return null;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == frac) return null;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == exp) return null;
    }
    return i;
}

pub const Kind = enum { missing, null_, boolean, number, string, list, object };

/// A value as it stands in the text.
pub const Value = struct {
    raw: []const u8 = "",

    pub fn of(text: []const u8) Value {
        var r = json.Reader.init(text);
        const t = r.next();
        return .{ .raw = r.raw(t) orelse "" };
    }

    pub fn kind(v: Value) Kind {
        if (v.raw.len == 0) return .missing;
        return switch (v.raw[0]) {
            '{' => .object,
            '[' => .list,
            '"' => .string,
            't', 'f' => .boolean,
            'n' => .null_,
            else => .number,
        };
    }

    pub fn get(v: Value, key: []const u8) Value {
        if (v.kind() != .object) return .{};
        var it = v.members();
        while (it.next()) |m| if (std.mem.eql(u8, m.key, key)) return m.value;
        return .{};
    }

    pub const Member = struct {
        /// As written, with escapes.
        key: []const u8,
        value: Value,
    };
    pub const Members = struct {
        r: json.Reader,

        pub fn next(it: *Members) ?Member {
            const k = it.r.next();
            if (k.kind != .string) return null;
            return .{ .key = it.r.str(k), .value = .{ .raw = it.r.raw(it.r.next()) orelse return null } };
        }
    };
    /// Of an object; nothing for other values.
    pub fn members(v: Value) Members {
        return .{ .r = .{ .src = if (v.kind() == .object) v.raw else "", .pos = @min(1, v.raw.len) } };
    }

    pub const Items = struct {
        r: json.Reader,

        pub fn next(it: *Items) ?Value {
            const t = it.r.next();
            switch (t.kind) {
                .end, .err, .end_array, .end_object => return null,
                else => return .{ .raw = it.r.raw(t) orelse return null },
            }
        }
    };
    pub fn items(v: Value) Items {
        return .{ .r = .{ .src = if (v.kind() == .list) v.raw else "", .pos = @min(1, v.raw.len) } };
    }

    /// The contents of a string, still escaped; null for other values.
    pub fn escaped(v: Value) ?[]const u8 {
        return if (v.kind() == .string and v.raw.len >= 2) v.raw[1 .. v.raw.len - 1] else null;
    }

    /// Compare a string that has no escapes.
    pub fn is(v: Value, s: []const u8) bool {
        return std.mem.eql(u8, v.escaped() orelse return false, s);
    }

    pub fn float(v: Value) ?f64 {
        if (v.kind() != .number) return null;
        const x = std.fmt.parseFloat(f64, v.raw) catch return null;
        return if (std.math.isFinite(x)) x else null;
    }

    pub fn int(v: Value, comptime T: type) ?T {
        const x = v.float() orelse return null;
        if (x != @trunc(x) or @abs(x) > 9e15) {
            return if (v.kind() == .number) std.fmt.parseInt(T, v.raw, 10) catch null else null;
        }
        return std.math.cast(T, @as(i64, @trunc(x)));
    }

    pub fn boolean(v: Value) ?bool {
        return if (v.kind() == .boolean) v.raw[0] == 't' else null;
    }
};

pub const TextError = error{TextFull};

/// Text store in the caller's memory: full is an error.
pub const Arena = struct {
    buf: []u8,
    len: usize = 0,

    pub fn add(a: *Arena, s: []const u8) TextError![]const u8 {
        if (s.len > a.buf.len - a.len) return error.TextFull;
        const out = a.buf[a.len..][0..s.len];
        @memcpy(out, s);
        a.len += s.len;
        return out;
    }

    /// A string value with its escapes resolved; empty for other values.
    /// Half surrogate pairs, which some programs write, become U+FFFD.
    pub fn string(a: *Arena, v: Value) TextError![]const u8 {
        return a.unescaped(v.escaped() orelse return "");
    }

    pub fn unescaped(a: *Arena, raw: []const u8) TextError![]const u8 {
        const room = a.buf[a.len..];
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) {
            const plain_end = std.mem.findScalarPos(u8, raw, i, '\\') orelse raw.len;
            var one: [4]u8 = undefined;
            var piece: []const u8 = raw[i..plain_end];
            if (plain_end == i) {
                var len: usize = @min(2, raw.len - i);
                if (len == 2 and raw[i + 1] == 'u') len = @min(6, raw.len - i);
                // A pair of two is one character.
                if (len == 6 and i + 12 <= raw.len and json.unescape(raw[i..][0..12], &one) != null and json.unescape(raw[i..][0..6], &one) == null) len = 12;
                piece = json.unescape(raw[i..][0..len], &one) orelse "\u{FFFD}";
                i += len;
            } else i = plain_end;
            if (piece.len > room.len - n) return error.TextFull;
            @memcpy(room[n..][0..piece.len], piece);
            n += piece.len;
        }
        a.len += n;
        return room[0..n];
    }
};

test "json value: grammar, lookup, broken pairs" {
    const testing = std.testing;
    for ([_][]const u8{ "{}", "[1,-2.5e+3,\"a\\u00e9\",{\"k\":[null,true]}]", " 0 ", "\"\"" }) |s| try testing.expect(valid(s));
    for ([_][]const u8{ "", "{", "[1,]", "{\"a\"}", "{\"a\":1,}", "01", "[1 2]", "\"\\x\"", "tru", "{}x", "\"a\nb\"", "[" ** 129 ++ "]" ** 129 }) |s| try testing.expect(!valid(s));
    const v = Value.of("{\"a\":{\"b\":[1,\"x\\ud83d\\ude00\\ud83d.\"]},\"c\":12345678901}");
    try testing.expectEqual(@as(?i64, 12345678901), v.get("c").int(i64));
    var it = v.get("a").get("b").items();
    try testing.expectEqual(@as(?u8, 1), it.next().?.int(u8));
    var buf: [32]u8 = undefined;
    var a: Arena = .{ .buf = &buf };
    try testing.expectEqualStrings("x\u{1F600}\u{FFFD}.", try a.string(it.next().?));
    try testing.expect(it.next() == null);
    try testing.expectEqual(Kind.missing, v.get("zz").kind());
    a.buf = buf[0..3];
    a.len = 0;
    try testing.expectError(error.TextFull, a.string(Value.of("\"abcd\"")));
}
