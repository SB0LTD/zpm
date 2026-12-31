//! Forms with random numbers in place of a model: whatever it "wants" to
//! say, each answer must be valid by a second reading of the schema that
//! shares nothing with the first.
const std = @import("std");
const protocol = @import("engine_protocol");
const Value = @import("train").json.Value;
const Storage = @import("model_export").Storage;
const page_region = @import("page_region");
const form = @import("form.sig");
const expect = std.testing.expect;

const end = 0;
const mark = 1;
const Vocabulary = struct {
    texts: []const []const u8,
    pub fn of(v: Vocabulary, id: u32, _: []u8) []const u8 {
        return if (id <= mark or id == close) "" else v.texts[id];
    }
};
const pieces = [_][]const u8{
    "{\"", "\":", "\": \"", "\",", "\", \"", "\"}", "\"]", "\"],", "}]", "}}", "},", "[{", "[\"", "[]", "{}", ": ", ", ", ",\n", "{\n", "\n  ", "\n    ", "\n\n", "  ", "    ", "\"\"", "\\\"", "\\n", "\\u",
    "\\ud83d", "\\ude00", "subject", "message", "urgency", "next", "_steps", "low", "normal", "high", "\"low", "\"high\"", "user", "assistant", "true", "false", "null", "tru", "name", "city", "kind", "children",
    "cat", " cat", "the", " the", "AB", "AB-", "12", "100", "0.", ".5", "e1", "-1", "00", "ab", "bb", "\u{e9}", "\u{4f60}", "\u{1f600}", "\xe4\xbd", "\xa0", "\xf0\x9f", "a\"", "a\\", ".\"}", "value", "nodes",
};
const close = 2 + 256 + pieces.len;
const small = close + 1;
const S = struct {
    var texts: [small][]const u8 = undefined;
    var one: [256]u8 = undefined;
    var room: [4 << 20]u8 align(16) = undefined;
    var table: form.Table = .{};
    var f: form.Form = .{};
    var held: form.Held = undefined;
    var scores: [small]f32 = undefined;
    var out: [64 << 10]u8 = undefined;
};
fn prepare() !void {
    S.texts[end] = "<end>";
    S.texts[mark] = "<tool_call>";
    for (&S.one, 0..) |*c, i| {
        c.* = @intCast(i);
        S.texts[2 + i] = S.one[i..][0..1];
    }
    @memcpy(S.texts[258..close], &pieces);
    S.texts[close] = "</tool_call>";
    try expect(form.Table.bytesFor(&S.texts) <= S.room.len);
    var space: Storage = .init(&S.room);
    try S.table.init(&S.texts, &space);
    S.table.build(Vocabulary{ .texts = &S.texts });
    S.table.marks[0] = mark;
    S.table.ways[0] = .one;
    S.table.mark_count = 1;
    S.held = .{ .table = &S.table, .form = &S.f };
}
fn open(schema: []const u8) !void {
    S.f.reset();
    S.f.open(schema) catch |err| {
        std.debug.print("{s}\n  {s}\n", .{ schema, S.f.problem() });
        return err;
    };
}

// ── The second reading ──────────────────────────────────────────────────────

fn member(v: Value, key: []const u8) ?Value {
    var it = v.members();
    while (it.next()) |m| {
        var b: [1000]u8 = undefined;
        if (std.mem.eql(u8, m.key.text(&b) catch return null, key)) return m.value;
    }
    return null;
}
fn same(a: Value, b: Value) bool {
    if (!a.isString() or !b.isString()) {
        // (there are no blanks in the texts inside of them)
        var i: usize = 0;
        for (a.raw) |c| if (c != ' ') {
            if (i == b.raw.len or b.raw[i] != c) return false;
            i += 1;
        };
        return i == b.raw.len;
    }
    var x: [1000]u8 = undefined;
    var y: [1000]u8 = undefined;
    return std.mem.eql(u8, a.text(&x) catch return false, b.text(&y) catch return false);
}
fn isA(kind: []const u8, v: Value) bool {
    const c = v.raw[0];
    const numeric = c == '-' or std.ascii.isDigit(c);
    if (std.mem.eql(u8, kind, "integer")) return numeric and std.mem.findAny(u8, v.raw, ".eE") == null;
    return std.mem.eql(u8, kind, if (numeric) "number" else switch (c) {
        '"' => "string",
        '{' => "object",
        '[' => "array",
        'n' => "null",
        else => "boolean",
    });
}
/// Patterns by trying one way after the other.
const Ways = struct {
    s: []const u8,

    /// What comes after a part of the pattern: that part again, or `rest`.
    const After = struct { part: []const u8 = "", least: usize = 0, most: usize = 0, rest: []const u8, next: ?*const After, from: usize = 0 };

    fn cut(p: []const u8, sign: u8) usize {
        var deep: usize = 0;
        var class = false;
        var i: usize = 0;
        while (i < p.len) : (i += 1) switch (p[i]) {
            '\\' => i += 1,
            '[' => class = true,
            ']' => class = false,
            '(', ')', '|' => |c| if (!class) {
                if (c == ')') deep -= 1;
                if (c == sign and deep == 0) return i;
                if (c == '(') deep += 1;
            },
            else => {},
        };
        return p.len;
    }
    fn any(w: *const Ways, inner: []const u8, i: usize, after: ?*const After) bool {
        var p = inner;
        while (true) {
            const n = cut(p, '|');
            if (w.row(p[0..n], i, after)) return true;
            if (n == p.len) return false;
            p = p[n + 1 ..];
        }
    }
    fn row(w: *const Ways, p: []const u8, i: usize, after: ?*const After) bool {
        if (p.len == 0) {
            const a = after orelse return true;
            if (a.part.len == 0) return w.row(a.rest, i, a.next);
            return w.again(a.part, a.least, if (a.from == i) 0 else a.most, a.rest, i, a.next);
        }
        if (p[0] == '^') return i == 0 and w.row(p[1..], i, after);
        if (p[0] == '$') return i == w.s.len and w.row(p[1..], i, after);
        if (std.mem.startsWith(u8, p, "(?=") or std.mem.startsWith(u8, p, "(?!")) {
            const n = cut(p, ')');
            return w.any(p[3..n], i, null) == (p[2] == '=') and w.row(p[n + 1 ..], i, after);
        }
        var n: usize = switch (p[0]) {
            '(' => cut(p, ')') + 1,
            '[' => blk: {
                var k: usize = 1;
                while (p[k] != ']') k += if (p[k] == '\\') 2 else 1;
                break :blk k + 1;
            },
            '\\' => if (p[1] == 'u') 6 else 2,
            else => |c| std.unicode.utf8ByteSequenceLength(c) catch 1,
        };
        const part = p[0..n];
        var least: usize = 1;
        var most: usize = 1;
        if (n < p.len) switch (p[n]) {
            '*' => {
                least = 0;
                most = 9999;
                n += 1;
            },
            '+' => {
                most = 9999;
                n += 1;
            },
            '?' => {
                least = 0;
                n += 1;
            },
            '{' => {
                const close_at = std.mem.findScalarPos(u8, p, n, '}').?;
                var both = std.mem.splitScalar(u8, p[n + 1 .. close_at], ',');
                least = std.fmt.parseInt(usize, both.next().?, 10) catch 0;
                most = if (both.next()) |x| (std.fmt.parseInt(usize, x, 10) catch 9999) else least;
                n = close_at + 1;
            },
            else => {},
        };
        return w.again(part, least, most, p[n..], i, after);
    }
    fn again(w: *const Ways, part: []const u8, least: usize, most: usize, rest: []const u8, i: usize, after: ?*const After) bool {
        if (most > 0) {
            const next: After = .{ .part = part, .least = least -| 1, .most = most - 1, .rest = rest, .next = after, .from = i };
            if (part[0] == '(') {
                var inner = part[1 .. part.len - 1];
                if (std.mem.startsWith(u8, inner, "?:")) inner = inner[2..];
                if (w.any(inner, i, &next)) return true;
            } else if (i < w.s.len) {
                const n = std.unicode.utf8ByteSequenceLength(w.s[i]) catch return false;
                if (takes(part, std.unicode.utf8Decode(w.s[i..][0..n]) catch return false) and w.row("", i + n, &next)) return true;
            }
        }
        return least == 0 and w.row(rest, i, after);
    }
    fn takes(part: []const u8, c: u21) bool {
        if (part[0] == '.') return c != '\n' and c != '\r' and c != 0x2028 and c != 0x2029;
        if (part[0] != '[') {
            var at: usize = 0;
            return one(part, &at, c, null);
        }
        const not = part[1] == '^';
        var at: usize = if (not) 2 else 1;
        var in = false;
        while (part[at] != ']') {
            var low: u21 = 0;
            const same_sign = one(part, &at, c, &low);
            if (part[at] == '-' and part[at + 1] != ']') {
                at += 1;
                var high: u21 = 0;
                _ = one(part, &at, c, &high);
                in = in or (c >= low and c <= high);
            } else in = in or same_sign;
        }
        return in != not;
    }
    fn one(p: []const u8, at: *usize, c: u21, value: ?*u21) bool {
        var x: u21 = undefined;
        if (p[at.*] == '\\') {
            const e = p[at.* + 1];
            at.* += 2;
            const small_c: u8 = if (c < 0x80) @intCast(c) else 0;
            switch (e) {
                'd' => return std.ascii.isDigit(small_c),
                'w' => return std.ascii.isAlphanumeric(small_c) or small_c == '_',
                's' => return std.ascii.isWhitespace(small_c),
                'S' => return c < 0x80 and !std.ascii.isWhitespace(small_c),
                'u' => {
                    x = std.fmt.parseInt(u21, p[at.*..][0..4], 16) catch 0;
                    at.* += 4;
                },
                else => x = if (e == 'n') '\n' else e,
            }
        } else {
            const n = std.unicode.utf8ByteSequenceLength(p[at.*]) catch 1;
            x = std.unicode.utf8Decode(p[at.*..][0..n]) catch 0;
            at.* += n;
        }
        if (value) |to| to.* = x;
        return x == c;
    }
};
fn matches(pattern: Value, s: []const u8) bool {
    var b: [600]u8 = undefined;
    const p = pattern.text(&b) catch return false;
    const w: Ways = .{ .s = s };
    var i: usize = 0;
    while (i <= s.len) : (i += 1) {
        if (i < s.len and s[i] & 0xc0 == 0x80) continue;
        if (w.any(p, i, null)) return true;
    }
    return false;
}
fn number(v: ?Value, usual: f64) f64 {
    return (v orelse return usual).float() orelse usual;
}
fn amount(v: Value) f64 {
    var n: usize = 0;
    var it = v.items();
    while (it.next()) |_| n += 1;
    // (a name that is there twice is one property)
    var of = v.members();
    while (of.next()) |m| {
        var b: [1000]u8 = undefined;
        const name = m.key.text(&b) catch "";
        n += @intFromBool(member(v, name).?.raw.ptr == m.value.raw.ptr);
    }
    return @floatFromInt(n);
}
fn whither(top: Value, name: []const u8) Value {
    if (name.len == 1) return top;
    if (name[1] != '/') {
        var it = top.get("$defs").members();
        while (it.next()) |m| if (m.value.get("$anchor").is(name[1..])) return m.value;
        return .{};
    }
    var to = top;
    var parts = std.mem.splitScalar(u8, name[2..], '/');
    while (parts.next()) |part| to = if (std.mem.eql(u8, part, "a~1b%20c")) member(to, "a/b c").? else member(to, part).?;
    return to;
}
fn valid(top: Value, s: Value, v: Value) bool {
    if (std.mem.eql(u8, s.raw, "true")) return true;
    if (std.mem.eql(u8, s.raw, "false")) return false;
    if (member(s, "$ref")) |to| if (!valid(top, whither(top, to.word()), v)) return false;
    inline for (.{ "allOf", "anyOf", "oneOf" }, 0..) |key, i| if (member(s, key)) |all| {
        var n: usize = 0;
        var good: usize = 0;
        var it = all.items();
        while (it.next()) |x| : (n += 1) good += @intFromBool(valid(top, x, v));
        if (!switch (i) {
            0 => good == n,
            1 => good > 0,
            else => good == 1,
        }) return false;
    };
    if (member(s, "not")) |x| if (valid(top, x, v)) return false;
    if (member(s, "if")) |x| if (member(s, if (valid(top, x, v)) "then" else "else")) |y| if (!valid(top, y, v)) return false;
    if (member(s, "const")) |x| if (!same(x, v)) return false;
    if (member(s, "enum")) |all| {
        var it = all.items();
        while (it.next()) |x| {
            if (same(x, v)) break;
        } else return false;
    }
    if (member(s, "type")) |t| {
        if (t.isArray()) {
            var it = t.items();
            while (it.next()) |x| {
                if (isA(x.word(), v)) break;
            } else return false;
        } else if (!isA(t.word(), v)) if (v.raw[0] != 'n' or !s.get("nullable").yes(false)) return false;
    }
    switch (v.raw[0]) {
        '"' => {
            var b: [16 << 10]u8 = undefined;
            const text = v.text(&b) catch return false;
            const signs: f64 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch return false);
            if (signs < number(member(s, "minLength"), 0) or signs > number(member(s, "maxLength"), 1e9)) return false;
            if (member(s, "pattern")) |p| return matches(p, text);
        },
        '-', '0'...'9' => {
            const x = v.float() orelse return false;
            const far = std.math.inf(f64);
            if (member(s, "multipleOf")) |m| if (@abs(@round(x / m.float().?) * m.float().? - x) > 1e-9 * @max(1, @abs(x))) return false;
            return x >= number(member(s, "minimum"), -far) and x <= number(member(s, "maximum"), far) and
                (x > number(member(s, "exclusiveMinimum"), -far)) and x < number(member(s, "exclusiveMaximum"), far);
        },
        '[' => {
            var it = v.items();
            var first = (member(s, "prefixItems") orelse Value{}).items();
            var wished: f64 = 0;
            var i: usize = 0;
            while (it.next()) |x| : (i += 1) {
                if (first.next()) |own| {
                    if (!valid(top, own, x)) return false;
                } else if (member(s, "items")) |all| if (!valid(top, all, x)) return false;
                if (member(s, "contains")) |w| wished += @floatFromInt(@intFromBool(valid(top, w, x)));
                if (s.get("uniqueItems").yes(false)) {
                    var before = v.items();
                    for (0..i) |_| if (same(before.next().?, x)) return false;
                }
            }
            if (member(s, "contains") != null and (wished < number(member(s, "minContains"), 1) or wished > number(member(s, "maxContains"), 1e9))) return false;
            return amount(v) >= number(member(s, "minItems"), 0) and amount(v) <= number(member(s, "maxItems"), 1e9);
        },
        '{' => {
            if (amount(v) < number(member(s, "minProperties"), 0) or amount(v) > number(member(s, "maxProperties"), 1e9)) return false;
            const known = member(s, "properties") orelse Value{};
            var it = v.members();
            while (it.next()) |m| {
                var b: [1000]u8 = undefined;
                const name = m.key.text(&b) catch return false;
                var free = true;
                if (member(known, name)) |own| {
                    free = false;
                    if (!valid(top, own, m.value) or member(v, name).?.raw.ptr != m.value.raw.ptr) return false;
                }
                var rules = (member(s, "patternProperties") orelse Value{}).members();
                while (rules.next()) |rule| if (matches(rule.key, name)) {
                    free = false;
                    if (!valid(top, rule.value, m.value)) return false;
                };
                if (free) if (member(s, "additionalProperties")) |more| if (!valid(top, more, m.value)) return false;
                if (member(s, "propertyNames")) |rule| if (!valid(top, rule, m.key)) return false;
                inline for (.{ "dependentRequired", "dependentSchemas" }) |key| if (member(member(s, key) orelse Value{}, name)) |asks| {
                    if (asks.isArray()) {
                        var each = asks.items();
                        while (each.next()) |x| if (member(v, x.word()) == null) return false;
                    } else if (!valid(top, asks, v)) return false;
                };
            }
            var must = (member(s, "required") orelse Value{}).items();
            while (must.next()) |x| {
                var b: [1000]u8 = undefined;
                if (member(v, x.text(&b) catch return false) == null) return false;
            }
        },
        else => {},
    }
    return true;
}

// ── Random answers ──────────────────────────────────────────────────────────

const ticket = "{\"type\":\"object\",\"properties\":{\"subject\":{\"type\":\"string\"},\"message\":{\"type\":\"string\"},\"urgency\":{\"type\":\"string\",\"enum\":[\"low\",\"normal\",\"high\"]}},\"required\":[\"subject\",\"message\",\"urgency\"],\"additionalProperties\":false}";
const reply = "{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\"},\"next_steps\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"message\",\"next_steps\"],\"additionalProperties\":false}";
const schemas = [_][]const u8{
    // Those of the recipe "Structured support tickets", and of a chat.
    ticket,
    reply,
    "{\"type\":\"object\",\"properties\":{\"user\":{\"type\":\"string\"},\"assistant\":{\"type\":\"string\"}},\"required\":[\"user\",\"assistant\"],\"additionalProperties\":false}",
    // Any JSON at all.
    "{}",
    "{\"type\":\"object\"}",
    // Names that begin alike, that have escapes, that others may add to.
    "{\"properties\":{\"a\":{\"type\":\"integer\"},\"ab\":{\"type\":\"boolean\"},\"abc\":{\"type\":\"null\"}},\"required\":[\"ab\"],\"additionalProperties\":false}",
    "{\"properties\":{\"a\":{\"type\":\"integer\"},\"ab\":{\"type\":\"boolean\"}},\"required\":[\"a\",\"z\"],\"additionalProperties\":{\"type\":\"number\"}}",
    "{\"properties\":{\"say \\\"hi\\\"\":{\"const\":\"a\\\\b\"},\"say \":{\"enum\":[\"\\u00e9\",\"\\u000a\",\"e\"]},\"\\u4f60\":{\"type\":\"null\"}},\"required\":[\"say \\\"hi\\\"\",\"say \"],\"additionalProperties\":false}",
    // Values written out, some the beginning of others.
    "{\"enum\":[1,12,123,\"1\",null,true,-1.5,{\"a\":[1,2]},[ ],[1]]}",
    "{\"type\":\"array\",\"items\":{\"enum\":[1,12,1.25,\"a\",\"ab\"]},\"minItems\":2,\"maxItems\":4}",
    "{\"type\":[\"integer\",\"null\"],\"enum\":[1,\"x\",null,2.5]}",
    // Numbers with limits.
    "{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"integer\",\"minimum\":-12,\"maximum\":205}}",
    "{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"integer\",\"minimum\":95,\"maximum\":1003}}",
    "{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"number\",\"exclusiveMinimum\":0,\"exclusiveMaximum\":1}}",
    "{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"number\",\"minimum\":-0.35,\"maximum\":-0.3}}",
    "{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"number\",\"minimum\":9.99,\"exclusiveMaximum\":10.01}}",
    "{\"type\":\"integer\",\"exclusiveMinimum\":7,\"exclusiveMaximum\":9}",
    // Lengths and patterns.
    "{\"type\":\"array\",\"items\":{\"type\":\"string\",\"minLength\":2,\"maxLength\":3},\"minItems\":1}",
    "{\"type\":\"array\",\"items\":{\"type\":\"string\",\"pattern\":\"^[A-Z]{2}-\\\\d{4}$\"},\"minItems\":2}",
    "{\"type\":\"array\",\"items\":{\"type\":\"string\",\"pattern\":\"^\\\\+?[0-9 ]{3,8}$\"},\"minItems\":2}",
    "{\"type\":\"string\",\"pattern\":\"cat\",\"maxLength\":7}",
    "{\"type\":\"string\",\"pattern\":\"^[^ab]*$\",\"minLength\":3}",
    "{\"type\":\"array\",\"items\":{\"type\":\"string\",\"pattern\":\"^a.?b+$\",\"minLength\":4,\"maxLength\":6},\"minItems\":2}",
    "{\"type\":\"array\",\"items\":{\"type\":\"string\",\"pattern\":\"^[a-z ]{2,30}$\"},\"minItems\":2}",
    "{\"type\":\"array\",\"items\":{\"type\":\"string\",\"pattern\":\"^[a-z]{1,9}[a-z0-9_]*$\",\"maxLength\":20},\"minItems\":2}",
    // Lists with places of their own.
    "{\"type\":\"array\",\"prefixItems\":[{\"type\":\"string\"},{\"type\":\"integer\"}],\"items\":false,\"minItems\":1}",
    "{\"type\":\"array\",\"prefixItems\":[{\"type\":\"string\"}],\"items\":{\"type\":\"boolean\"},\"minItems\":3,\"maxItems\":5}",
    "{\"type\":\"array\",\"maxItems\":0}",
    // Choices that begin alike.
    "{\"anyOf\":[{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"cat\"},\"name\":{\"type\":\"string\"}},\"required\":[\"kind\",\"name\"],\"additionalProperties\":false},{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"city\"},\"name\":{\"type\":\"integer\"}},\"required\":[\"kind\",\"name\"],\"additionalProperties\":false},{\"type\":\"null\"}]}",
    "{\"oneOf\":[{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"cat\"}},\"required\":[\"kind\"]},{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"city\"}},\"required\":[\"kind\"]},{\"type\":\"string\",\"maxLength\":4}]}",
    "{\"type\":\"array\",\"minItems\":3,\"items\":{\"anyOf\":[{\"type\":\"integer\"},{\"type\":\"number\"},{\"type\":\"string\",\"maxLength\":2},{\"type\":\"string\",\"minLength\":5},{\"const\":\"cat\"}]}}",
    // Rules that meet.
    "{\"allOf\":[{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"}},\"required\":[\"a\"]},{\"properties\":{\"a\":{\"minimum\":5,\"maximum\":300},\"b\":{\"type\":\"boolean\"}},\"required\":[\"b\"]}],\"maxProperties\":2}",
    "{\"$defs\":{\"name\":{\"type\":\"string\",\"maxLength\":6}},\"type\":\"object\",\"properties\":{\"n\":{\"$ref\":\"#/$defs/name\",\"minLength\":3,\"description\":\"short\"}},\"required\":[\"n\"],\"additionalProperties\":false}",
    "{\"$defs\":{\"a/b c\":{\"type\":\"integer\"},\"x\":{\"$anchor\":\"here\",\"type\":\"null\"}},\"type\":\"array\",\"minItems\":2,\"items\":{\"anyOf\":[{\"$ref\":\"#/$defs/a~1b%20c\"},{\"$ref\":\"#here\"}]}}",
    "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"},\"b\":{\"type\":\"integer\"}},\"additionalProperties\":false,\"anyOf\":[{\"required\":[\"a\"]},{\"required\":[\"b\"]}]}",
    "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"},\"b\":{\"type\":\"integer\"}},\"additionalProperties\":false,\"oneOf\":[{\"required\":[\"a\"]},{\"required\":[\"b\"]}]}",
    "{\"oneOf\":[{\"type\":\"integer\",\"minimum\":3},{\"type\":\"integer\",\"maximum\":50}]}",
    "{\"oneOf\":[{\"type\":\"string\",\"pattern\":\"^a\"},{\"type\":\"string\",\"pattern\":\"b$\",\"maxLength\":5}]}",
    "{\"type\":\"string\",\"enum\":[\"cat\",\"catalogue\",\"dog\",5],\"maxLength\":4,\"not\":{\"const\":\"dog\"}}",
    "{\"type\":[\"string\",\"integer\",\"boolean\",\"null\"],\"not\":{\"enum\":[\"a\",1,true,null,7]},\"maxLength\":2,\"minimum\":0,\"maximum\":9}",
    "{\"type\":\"object\",\"properties\":{\"kind\":{\"enum\":[\"cat\",\"city\"]},\"name\":{\"type\":[\"string\",\"integer\"]}},\"required\":[\"kind\",\"name\"],\"if\":{\"properties\":{\"kind\":{\"const\":\"cat\"}}},\"then\":{\"properties\":{\"name\":{\"type\":\"string\"}}},\"else\":{\"properties\":{\"name\":{\"type\":\"integer\"}}},\"additionalProperties\":false}",
    "{\"type\":\"string\",\"nullable\":true,\"minLength\":2,\"maxLength\":3}",
    "{\"not\":{\"anyOf\":[{\"type\":\"object\"},{\"type\":\"array\"},{\"type\":\"string\",\"minLength\":4},{\"type\":\"number\"},{\"type\":\"null\"}]}}",
    // How many properties, which names, and what they ask for.
    "{\"type\":\"object\",\"minProperties\":2,\"maxProperties\":3,\"properties\":{\"a\":{\"type\":\"integer\"},\"b\":{\"type\":\"integer\"},\"c\":{\"type\":\"null\"},\"d\":{\"type\":\"boolean\"}},\"required\":[\"b\"],\"additionalProperties\":false}",
    "{\"type\":\"object\",\"minProperties\":1,\"maxProperties\":2,\"additionalProperties\":{\"type\":\"integer\"}}",
    "{\"type\":\"object\",\"patternProperties\":{\"^x-\":{\"type\":\"integer\"},\"[0-9]$\":{\"maximum\":9}},\"additionalProperties\":{\"type\":\"boolean\"},\"minProperties\":1}",
    "{\"type\":\"object\",\"properties\":{\"x-a\":{\"type\":\"null\"}},\"patternProperties\":{\"^x-[a-c]$\":{\"enum\":[null,1]}},\"additionalProperties\":false}",
    "{\"type\":\"object\",\"propertyNames\":{\"pattern\":\"^[a-z_]{3,8}$\"},\"additionalProperties\":{\"type\":\"integer\"},\"minProperties\":1}",
    "{\"type\":\"object\",\"propertyNames\":{\"enum\":[\"name\",\"city\",\"kind\"]},\"additionalProperties\":{\"type\":\"string\",\"maxLength\":5},\"minProperties\":2}",
    "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"},\"b\":{\"type\":\"integer\"},\"c\":{\"type\":\"integer\"}},\"dependentRequired\":{\"a\":[\"b\"],\"b\":[\"c\"]},\"additionalProperties\":false}",
    "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"},\"b\":{\"type\":[\"integer\",\"null\"]}},\"dependentSchemas\":{\"a\":{\"properties\":{\"b\":{\"type\":\"null\"}},\"required\":[\"b\"]}},\"additionalProperties\":false}",
    // Numbers in steps, lists with something in them, nothing twice.
    "{\"type\":\"array\",\"minItems\":2,\"items\":{\"type\":\"integer\",\"multipleOf\":7,\"minimum\":-30,\"maximum\":4000}}",
    "{\"type\":\"array\",\"minItems\":2,\"items\":{\"type\":\"number\",\"multipleOf\":0.25,\"exclusiveMinimum\":0}}",
    "{\"type\":\"array\",\"minItems\":1,\"items\":{\"allOf\":[{\"type\":\"number\",\"multipleOf\":0.5},{\"type\":\"integer\",\"multipleOf\":3}]}}",
    "{\"type\":\"array\",\"items\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":99},\"contains\":{\"minimum\":90},\"minContains\":2,\"maxItems\":4}",
    "{\"type\":\"array\",\"items\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":99},\"contains\":{\"minimum\":90},\"maxContains\":1}",
    "{\"type\":\"array\",\"items\":{\"enum\":[\"low\",\"lower\",\"high\",1,12]},\"uniqueItems\":true,\"minItems\":3}",
    // Patterns with groups, choices and a look ahead.
    "{\"type\":\"array\",\"minItems\":2,\"items\":{\"type\":\"string\",\"pattern\":\"^(cat|dog|(the )+end)s?$\"}}",
    "{\"type\":\"array\",\"minItems\":2,\"items\":{\"type\":\"string\",\"pattern\":\"^(?=.*[A-Z])(?!.*\\\\s)[^x]{2,6}$\"}}",
    "{\"type\":\"array\",\"minItems\":2,\"items\":{\"type\":\"string\",\"pattern\":\"^(ab)*$\",\"minLength\":3,\"maxLength\":9}}",
    "{\"type\":\"array\",\"minItems\":2,\"items\":{\"type\":\"string\",\"pattern\":\"^[\\\\u00e9你a-c]+$\",\"maxLength\":9}}",
    "{\"type\":\"string\",\"pattern\":\"^a|b$\",\"maxLength\":5}",
    "{\"type\":\"string\",\"pattern\":\"^[a-z]{2,900}$\",\"minLength\":4}",
    // Parts that lead back to themselves.
    "{\"$ref\":\"#/$defs/node\",\"$defs\":{\"node\":{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"},\"children\":{\"type\":\"array\",\"items\":{\"$ref\":\"#/$defs/node\"}}},\"required\":[\"value\",\"children\"],\"additionalProperties\":false}}}",
    "{\"type\":\"object\",\"properties\":{\"next\":{\"anyOf\":[{\"$ref\":\"#\"},{\"type\":\"null\"}]}},\"required\":[\"next\"],\"additionalProperties\":false}",
    "{\"$defs\":{\"a\":{\"anyOf\":[{\"type\":\"array\",\"items\":{\"$ref\":\"#/$defs/a\"},\"minItems\":1},{\"$ref\":\"#/$defs/b\"}]},\"b\":{\"allOf\":[{\"$ref\":\"#/$defs/c\"}]},\"c\":{\"type\":\"integer\",\"minimum\":0}},\"$ref\":\"#/$defs/a\"}",
};

/// Signs that the pattern still needs at least.
fn missing(s: *const form.State) usize {
    const now = &s.threads[0].now;
    if (now.mode != .text) return 1000;
    const x = &S.f.nodes[now.node].text;
    const more = x.least -| now.count;
    return if (now.left > 0) 1000 else @max(more, S.f.store.tables[x.table].mark(&S.f.store, now.state).least);
}
/// What would close the object or list, or a comma while something is
/// missing in it. `more`: items that end just now.
fn closing(s: *const form.State, more: u32) u8 {
    const t = &s.threads[leading(s)[0]];
    if (t.now.depth == 0) return ' ';
    const frame = &t.frames[t.now.depth - 1];
    return switch (S.f.nodes[frame.node]) {
        .list => |*l| if (frame.count + more >= l.least and (l.wish == 65535 or frame.seen >= l.wish_least)) ']' else ',',
        .object => |*o| if (S.f.complete(o, frame)) '}' else ',',
        else => unreachable,
    };
}
fn beginning(node: u16) u8 {
    const f = &S.f;
    return switch (f.nodes[node]) {
        .row => |r| beginning(f.links[r.parts.at]),
        .choice => |c| {
            var best = f.links[c.at];
            for (f.links[c.at..][0..c.len]) |i| if (f.levels[i] < f.levels[best]) {
                best = i;
            };
            return beginning(best);
        },
        .words => |w| f.bytes[f.spans[w.at].at],
        .text => '"',
        .number => '0',
        .list => '[',
        .object => '{',
    };
}
/// Of the places it is in at once the one whose list has the most of what
/// it must contain; and how much that is.
fn leading(s: *const form.State) struct { usize, u64 } {
    var at: usize = 0;
    var most: u64 = 0;
    for (s.threads[0..s.n], 0..) |*t, i| {
        if (t.now.depth == 0) continue;
        const l = switch (S.f.nodes[t.frames[0].node]) {
            .list => |*l| l,
            else => continue,
        };
        if (l.wish == 65535 or t.frames[0].seen <= most) continue;
        most = t.frames[0].seen;
        at = i;
    }
    return .{ at, most };
}
/// The next byte on a short way to the end; `to` is the state after it.
fn onward(s: *const form.State, to: *form.State) !u8 {
    const f = &S.f;
    const at, const have = leading(s);
    const t = &s.threads[at];
    if (t.now.mode == .value and t.now.depth == 1) switch (f.nodes[t.frames[0].node]) {
        .list => |*l| if (l.wish != 65535 and have < l.wish_least) for (0..256) |c| {
            if (s.step(f, @intCast(c), to) and leading(to)[1] > have) return @intCast(c);
        },
        else => {},
    };
    const now = &t.now;
    var b: [3]u8 = @splat(0);
    var wish: []const u8 = &b;
    switch (now.mode) {
        .end => {},
        .value => b[0] = beginning(now.node),
        .first_item => b[0] = if (closing(s, 0) == ']') ']' else beginning(now.node),
        .first_key => b[0] = if (closing(s, 0) == '}') '}' else '"',
        .next_key => b[0] = '"',
        .colon => b[0] = ':',
        .after => b[0] = closing(s, 0),
        .name => {
            const frame = &t.frames[now.depth - 1];
            const o = &f.nodes[frame.node].object;
            b = .{ '"', 'x', 0 };
            // A name that has rules of its own: the nearest end of one.
            if (now.own and o.table != 65535) {
                const table = &f.store.tables[o.table];
                var least: usize = if (now.left > 0) 1000 else table.mark(&f.store, now.state).least;
                if (least > 0) for (0x20..0x7f) |c| if (s.step(f, @intCast(c), to)) {
                    const then = &to.threads[0].now;
                    if (then.mode != .name or !then.own or table.mark(&f.store, then.state).least >= least) continue;
                    least = table.mark(&f.store, then.state).least;
                    b[0] = @intCast(c);
                };
            }
            for ([_]bool{ false, true }) |must| for (now.lo..now.hi) |i| {
                const bit = @as(u64, 1) << @intCast(i - o.names.at);
                if (!f.mayName(o, frame, i - o.names.at, now.depth) or (must and f.asked(o, frame.seen) & bit == 0)) continue;
                const p = f.props[i].text;
                b[0] = if (p.len == now.at) '"' else f.bytes[p.at + now.at];
            };
        },
        .word => {
            const w = f.spans[now.lo];
            b[0] = if (w.len == now.at) closing(s, 1) else f.bytes[w.at + now.at];
        },
        .escape, .text => if (now.left == 0) {
            const x = &f.nodes[now.node].text;
            if (x.table == 65535) b = .{ if (now.mode == .escape) 'n' else '"', 'x', 0 } else if (now.mode == .text and missing(s) == 0) b[0] = '"' else {
                var least: usize = 1000;
                for (0x20..0x7f) |c| if (s.step(f, @intCast(c), to) and missing(to) < least) {
                    least = missing(to);
                    b[0] = @intCast(c);
                };
                if (now.mode == .text and least >= missing(s)) b[0] = '\\';
            }
        },
        .hex => wish = "0dc",
        .pair => b[0] = '\\',
        .pair_u => b[0] = 'u',
        .minus, .zero, .whole, .dot, .part, .e, .sign, .power => {
            if (f.numbered(t)) b[0] = closing(s, 1);
            b[1] = '.';
        },
    }
    for (wish) |c| if (s.step(f, c, to)) return c;
    // Anything that fits; digits first, as a number may need them.
    for ("0123456789") |c| if (s.step(f, c, to)) return c;
    for (0..256) |c| if (s.step(f, @intCast(c), to)) return @intCast(c);
    return error.DeadEnd;
}
/// Bytes to the end on that way.
fn wayOut(s: *const form.State) !usize {
    var states: [2]form.State = undefined;
    states[0].copy(s);
    for (0..5000) |n| {
        const from = &states[n % 2];
        if (from.whole(&S.f)) return n;
        _ = try onward(from, &states[(n + 1) % 2]);
    }
    return error.NoEnd;
}

const Tried = struct { tokens: usize = 0, longest: usize = 0 };
/// An answer to random scores. From every place the end must be in reach,
/// and after some tokens the answer goes there: left alone, an open object
/// may well grow for ever. Every so often each token's place in the mask is
/// held against the machine itself.
fn answer(r: std.Random, len: *usize, tried: *Tried) !void {
    const h = &S.held;
    h.begin(false);
    len.* = 0;
    const patience = r.uintLessThan(usize, 120);
    for (0..6000) |n| {
        if (h.state.closed()) return;
        const way = wayOut(&h.state) catch |err| {
            std.debug.print("no way out after {s}\n", .{S.out[0..len.*]});
            return err;
        };
        tried.longest = @max(tried.longest, way);
        for (&S.scores) |*x| x.* = r.float(f32);
        // The end is wanted now and then where it may come.
        S.scores[end] += 0.9;
        h.apply(&S.scores, end);
        if (r.uintLessThan(usize, 40) == 0) for (S.scores[2..], 2..) |x, id| {
            if (h.fits(@intCast(id)) != (x != form.never)) {
                std.debug.print("token {d}, bytes {x}, after {s}\n", .{ id, S.texts[id], S.out[0..len.*] });
                return error.MaskWrong;
            }
        };
        var token = std.mem.findMax(f32, &S.scores);
        if (n > patience) {
            if (way == 0) return;
            var next: form.State = undefined;
            token = 2 + @as(usize, try onward(&h.state, &next));
        }
        try expect(S.scores[token] != form.never);
        if (token == end) return;
        tried.tokens += 1;
        try expect(h.take(@intCast(token)));
        const s = S.texts[token];
        @memcpy(S.out[len.*..][0..s.len], s);
        len.* += s.len;
    }
    return error.NoEnd;
}

test "answers to random scores are valid" {
    try prepare();
    var random = std.Random.DefaultPrng.init(11);
    var tried: Tried = .{};
    var answers: usize = 0;
    for (schemas) |schema| {
        try open(schema);
        const top = Value.parse(schema);
        for (0..120) |_| {
            var len: usize = 0;
            answer(random.random(), &len, &tried) catch |err| {
                std.debug.print("  by {s}\n", .{schema});
                return err;
            };
            answers += 1;
            const said = S.out[0..len];
            var whole: [70 << 10]u8 = undefined;
            if (!protocol.validObject(try std.fmt.bufPrint(&whole, "{{\"v\":{s}}}", .{said})) or !valid(top, top, Value.parse(std.mem.trim(u8, said, " \n")))) {
                std.debug.print("{s}\n  is not kept by {s}\n", .{ schema, said });
                return error.NotValid;
            }
        }
    }
    std.debug.print("forms: {d} answers of {d} tokens, all valid; the end in reach before each, {d} bytes away at most\n", .{ answers, tried.tokens, tried.longest });
}

fn reads(text: []const u8) bool {
    S.held.begin(false);
    return S.held.prefix(text).len == text.len and S.held.mayEnd();
}
test "what a form reads and what not" {
    try prepare();
    const cases = .{
        .{ ticket, .{
            "{\"subject\":\"a\",\"message\":\"\\u00e9 \\ud83d\\ude00\",\"urgency\":\"low\"}",
            "{\n  \"urgency\": \"high\",\n  \"message\": \"\u{1f600}\",\n  \"subject\": \"\"\n}",
        }, .{
            "{\"subject\":\"a\"}",                             "{\"subject\":\"a\",\"subject\"",      "{\"subject\":\"a\n",  "{\"urgency\":\"lo\"",
            "{  \"subject\"",                                  "{\n\n",                               "{\"subject\":\"\\x",  "{\"subject\":\"\\ud83d\"",
            "{\"subject\":\"\\ude00",                          "{\"subject\":\"\xff",                 "{\"subject\":\"\xc0", "[",
            "{\"subject\":\"\",\"message\":\"\",\"urgency\":\"low\",", "{\"subject\":\"\",}", "{\"Subject\"",        "{,",
        } },
        .{ "{\"type\":\"json_object\"}", .{ "{}", "{\"a\":[1,-0.5e-3,{\"b\":null}]}", " {\"a\": true}" }, .{ "[]", "1", "{\"a\":01", "{\"a\":1.}", "{\"a\":.5", "{\"a\":+1", "{\"\":", "{} ", "{\"a\":tru}" } },
        .{ "{\"type\":\"integer\",\"minimum\":10,\"maximum\":25}", .{ "10", "25", "17" }, .{ "1", "26", "3", "-", "0", "100", "10.", "1e" } },
        .{ "{\"type\":\"string\",\"format\":\"date\"}", .{"\"2026-12-28\""}, .{ "\"2026-02-30", "\"2026-1\"", "\"26" } },
        .{ "{\"type\":\"string\",\"format\":\"colour\"}", .{"\"red\""}, .{"5"} },
        .{ "{\"type\":\"array\",\"items\":{\"enum\":[1,12,2]},\"uniqueItems\":true}", .{ "[1,12,2]", "[]", "[12, 1]" }, .{ "[1,1", "[1,2,1", "[12,1,2,", "[2,2" } },
        .{ "{\"type\":\"number\",\"multipleOf\":0.05}", .{ "0", "1.5", "0.15", "20" }, .{ "0.01", "0.051", "1.", "1e" } },
        .{ "{\"properties\":{\"a\":{}},\"required\":[\"a\"],\"unevaluatedProperties\":false,\"allOf\":[{\"properties\":{\"b\":{}}}]}", .{ "{\"a\":1}", "{\"b\":1,\"a\":[]}" }, .{ "{\"c\"", "{\"b\":1}" } },
        .{ "{\"type\":\"object\",\"patternProperties\":{\"^\\u00e9[a\u{4f60}]$\":{\"type\":\"integer\"}},\"additionalProperties\":false}", .{ "{}", "{\"\u{e9}a\":1,\"\u{e9}\u{4f60}\":2}" }, .{ "{\"\u{e8}", "{\"\u{e9}\"", "{\"\u{e9}\u{4f61}", "{\"\u{e9}a\":true" } },
        .{ "{\"type\":\"string\",\"format\":\"uuid\"}", .{"\"01234567-89ab-cdef-0123-456789abcdef\""}, .{ "\"01234567-89AB", "\"0123456789", "\"\"" } },
        .{ "{\"type\":\"string\",\"pattern\":\"^[\\\\w.-]+@\\\\w+\\\\.[a-z]{2,3}$\"}", .{ "\"a.b-c@d.org\"", "\"x@y.de\"" }, .{ "\"@", "\"a@b.c\"", "\"a@b.orgs", "\"a b" } },
        .{ "{\"type\":\"string\",\"pattern\":\"^\\\"\\n?$\"}", .{ "\"\\\"\"", "\"\\\"\\n\"" }, .{ "\"\"", "\"a", "\"\\n" } },
    };
    inline for (cases) |c| {
        try open(c[0]);
        inline for (c[1]) |good| if (!reads(good)) {
            std.debug.print("should be read: {s}\n", .{good});
            return error.NotRead;
        };
        inline for (c[2]) |bad| if (reads(bad)) {
            std.debug.print("should not be read: {s}\n", .{bad});
            return error.Read;
        };
    }
}

test "patterns read as they do when each way is tried" {
    const sign = @import("pattern.sig");
    const P = struct {
        var maker: sign.Maker = .{};
    };
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    var fits: usize = 0;
    for ([_][]const u8{
        "^(a|b)$",                       "^(ab|a)(bc|c)?$",     "a|^b$",         "^(a*b|c)+$", "^(?=.*b)(?!.*cc)[abc]{2,5}$", "(ab){2}",
        "^[^a\\\\-c]+$",                   "^\\\\w+(-\\\\d{1,2})?$", "^(a|(b|c)a)*$", "^a?a?a?aa$", "^.b.$",                       "^$|^ab",
        "^(a{1,3}|b{2})(c|)$",           "\\\\u00e9$",
    }) |rule| {
        var b: [100]u8 = undefined;
        const quoted: Value = .{ .raw = try std.fmt.bufPrint(&b, "\"{s}\"", .{rule}) };
        var plain: [100]u8 = undefined;
        P.maker.reset();
        try P.maker.add(try quoted.text(&plain), false);
        try P.maker.build(true);
        for (0..600) |_| {
            var text: [16]u8 = undefined;
            var n: usize = 0;
            for (0..r.uintLessThan(usize, 7)) |_| {
                const s = ([_][]const u8{ "a", "b", "c", "a", "b", "c", "-", "1", "\u{e9}" })[r.uintLessThan(usize, 9)];
                @memcpy(text[n..][0..s.len], s);
                n += s.len;
            }
            const good = P.maker.takes(text[0..n]);
            fits += @intFromBool(good);
            if (good != matches(quoted, text[0..n])) {
                std.debug.print("{s} with \"{s}\": {}\n", .{ rule, text[0..n], good });
                return error.NotTheSame;
            }
        }
    }
    try expect(fits > 500);
}

test "forms that can not be kept to are refused" {
    inline for (.{
        .{ "[]", "in an object" },
        .{ "{\"type\":\"number\",\"multipleOf\":0}", "\"multipleOf\"" },
        .{ "{\"type\":\"array\",\"uniqueItems\":true}", "\"uniqueItems\"" },
        .{ "{\"not\":{}}", "\"not\"" },
        .{ "{\"allOf\":[{\"type\":\"object\"},{\"type\":\"array\"}]}", "exclude" },
        .{ "{\"type\":\"object\",\"anyOf\":[{\"type\":\"array\"},{\"type\":\"null\"}]}", "exclude" },
        .{ "{\"type\":\"object\",\"minProperties\":3}", "\"minProperties\"" },
        .{ "{\"type\":\"number\",\"not\":{\"type\":\"integer\"}}", "whole" },
        .{ "{\"$dynamicRef\":\"#x\"}", "\"$dynamicRef\"" },
        .{ "{\"properties\":{\"a\":false},\"required\":[\"a\"]}", "\"a\"" },
        .{ "{\"type\":\"string\",\"pattern\":\"^[a-f]$\",\"not\":{\"pattern\":\"[a-f]\"}}", "patterns" },
        .{ "{\"oneOf\":[{\"type\":\"integer\"},{\"type\":\"number\",\"minimum\":3}]}", "\"oneOf\"" },
        .{ "{\"oneOf\":[{\"type\":\"object\",\"properties\":{\"a\":{}}},{\"type\":\"object\"}]}", "\"oneOf\"" },
        .{ "{\"type\":\"thing\"}", "thing" },
        .{ "{\"enum\":[]}", "values" },
        .{ "{\"type\":\"string\",\"enum\":[1]}", "values" },
        .{ "{\"type\":\"string\",\"pattern\":\"^(a|b)\\\\1$\"}", "same text" },
        .{ "{\"type\":\"string\",\"pattern\":\"a\\\\b\"}", "pattern" },
        .{ "{\"type\":\"string\",\"pattern\":\"^abc$\",\"maxLength\":2}", "lengths" },
        .{ "{\"type\":\"integer\",\"minimum\":3,\"maximum\":2}", "limits" },
        .{ "{\"type\":\"integer\",\"exclusiveMinimum\":3,\"exclusiveMaximum\":4}", "limits" },
        .{ "{\"$ref\":\"#/$defs/x\"}", "nowhere" },
        .{ "{\"$ref\":\"https://x.org/s\"}", "same schema" },
        .{ "{\"$ref\":\"#/$defs/a\",\"$defs\":{\"a\":{\"anyOf\":[{\"$ref\":\"#/$defs/a\"},{\"type\":\"null\"}]}}}", "itself" },
        .{ "{\"type\":\"object\",\"properties\":{\"a\":{\"$ref\":\"#\"}},\"required\":[\"a\"]}", "never end" },
        .{ "{\"type\":\"object\",\"required\":[\"a\"],\"additionalProperties\":false}", "\"a\"" },
        .{ "{\"type\":\"array\",\"minItems\":3,\"maxItems\":2}", "items" },
    }) |c| {
        S.f.reset();
        if (S.f.open(c[0])) {
            std.debug.print("not refused: {s}\n", .{c[0]});
            return error.NotRefused;
        } else |_| if (std.mem.find(u8, S.f.problem(), c[1]) == null) {
            std.debug.print("{s}: {s}\n", .{ c[0], S.f.problem() });
            return error.WrongReason;
        }
    }
}

/// The mask says of each token what the machine says.
fn sameAsMask() !void {
    for (&S.scores) |*x| x.* = 0;
    S.held.apply(&S.scores, end);
    for (S.scores, 0..) |x, id| {
        const fits = if (id == end) S.held.mayEnd() else S.held.fits(@intCast(id));
        try expect(fits == (x == 0));
    }
}
test "tool calls held to the tool's own form" {
    try prepare();
    const tools = "[{\"type\":\"function\",\"function\":{\"name\":\"get\",\"parameters\":{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"],\"additionalProperties\":false}}},{\"type\":\"function\",\"function\":{\"name\":\"now\"}}]";
    const h = &S.held;
    S.f.reset();
    try S.f.openTools(tools, true);
    // By its mark; free around the arguments.
    h.begin(false);
    const said = "I ask {\"name\": \"get\", \"arguments\": 5";
    try expect(h.prefix(said).len == said.len);
    try expect(h.take(mark));
    const call = "\n{\"name\": \"get\", \"arguments\": ";
    try expect(h.prefix(call).len == call.len and h.narrow() and !h.mayEnd());
    var before = h.*;
    try expect(h.prefix("{\"town\"").len == 2);
    h.* = before;
    // After the call only its mark, whole; then it is free again.
    const rest = "{\"city\": \"Bern\"}}";
    try expect(h.prefix(rest).len == rest.len and !h.mayEnd() and h.narrow());
    const after = h.*;
    for ([_][]const u8{ "}", ">Add</button>", "\n\n", "\n}", "</tool>", "</tool_call\n", "\n<tool_call>", "," }) |bad| {
        h.* = after;
        try expect(h.prefix(bad).len < bad.len);
    }
    for ([_][]const u8{ "</tool_call>", "\n</tool_call>\nfree }again", " </tool_call>}" }) |good| {
        h.* = after;
        try expect(h.prefix(good).len == good.len and h.mayEnd() and !h.narrow());
    }
    // The mark as one token, only in its place, and another call after it.
    S.table.closers[0] = close;
    for ([_]usize{ 0, 1 }) |blanks| {
        h.* = after;
        try expect(h.prefix("\n"[0..blanks]).len == blanks and h.fits(close));
        try expect(!h.fits(end));
        try sameAsMask();
        try expect(h.take(close) and h.mayEnd() and h.take(mark) and !h.fits(close));
        try sameAsMask();
    }
    h.* = after;
    try expect(h.prefix("</to").len == 4 and !h.fits(close) and !h.mayEnd());
    try sameAsMask();
    // Only a call, of a tool that is there, its name first.
    inline for (.{ .{ "{\"subject\"", 2 }, .{ "{\"name\":\"put\"", 9 }, .{ "{\"name\":\"get\"}", 13 }, .{ "{\"arguments\"", 2 }, .{ "[{", 0 }, .{ "{\"name\":\"now\",\"parameters\"", 15 } }) |c| {
        h.begin(false);
        try expect(h.take(mark) and h.prefix(c[0]).len == c[1]);
        try sameAsMask();
    }
    S.table.ways[0] = .parameters;
    h.begin(false);
    const llama = "{\"name\": \"get\", \"parameters\": {\"city\": \"Bern\"}}";
    try expect(h.take(mark) and h.prefix(llama).len == llama.len and h.mayEnd() and h.prefix("}").len == 0);
    try expect(h.prefix("; ").len == 2 and !h.mayEnd() and h.prefix("x").len == 0 and h.prefix(llama).len == llama.len and h.mayEnd());
    S.table.ways[0] = .list;
    h.begin(false);
    const two = "[{\"name\": \"get\", \"arguments\": {\"city\": \"Bern\"}}, {\"name\": \"now\", \"arguments\": {}}";
    try expect(h.take(mark) and h.prefix(two).len == two.len and !h.mayEnd() and h.prefix("]").len == 1 and h.mayEnd() and h.prefix("}").len == 0);
    try expect(!h.fits(close));
    S.table.closers[1] = close;
    try sameAsMask();
    try expect(h.take(close) and h.prefix("free").len == 4);
    S.table.ways[0] = .one;
    // Bare, several in a list, one without parameters.
    h.begin(false);
    const list = "[{\"name\":\"now\",\"parameters\":{\"any\":1}},{\"name\":\"get\",\"parameters\":{\"city\":\"";
    try expect(h.prefix(list).len == list.len and h.mode == .arguments);
    // Its end is held too, and the list goes on.
    try expect(h.prefix("Bern\"}").len == 6 and h.prefix(">").len == 0 and !h.mayEnd() and h.prefix("}, {\"name\":\"now\",\"parameters\":").len == 30 and h.mode == .arguments);
    // A tool that is not there is no matter of ours.
    h.begin(false);
    const other = "{\"name\":\"put\",\"arguments\":[1]}";
    try expect(h.prefix(other).len == other.len);
    // An answer in a form, or a call instead of it.
    S.f.reset();
    try S.f.open(ticket);
    try S.f.openTools(tools, true);
    h.begin(true);
    before = h.*;
    try expect(h.fits(mark) and h.prefix("{\"sub").len == 5 and !h.fits(mark));
    h.* = before;
    try expect(h.take(mark) and h.prefix(call).len == call.len and h.prefix("[").len == 0);
    // What the tool is given is only looked at when that was asked for.
    S.f.reset();
    try S.f.open(ticket);
    try S.f.openTools(tools, false);
    h.begin(true);
    const loose = "{\"name\": \"get\", \"arguments\": {\"town\": 5}}\n</tool_call>";
    try expect(h.take(mark) and h.prefix(loose).len == loose.len and h.mayEnd());
    h.begin(true);
    before = h.*;
    // Guesses go as far as they fit.
    h.* = before;
    try expect(h.fitting(&.{ 2 + '{', 2 + '"', 2 + 's', 2 + 'x', 2 + 'u' }) == 3);

    S.f.reset();
    try expect(S.f.openTools("[{\"name\":\"a\",\"parameters\":{\"type\":\"object\",\"properties\":{\"d\":{\"type\":\"string\",\"pattern\":\"(a)\\\\1\"}}}}]", true) == error.Refused);
    try expect(std.mem.find(u8, S.f.problem(), "tool \"a\"") != null);
}

test "a call that must come" {
    try prepare();
    const tools = "[{\"name\":\"get\"},{\"name\":\"now\"}]";
    const h = &S.held;
    S.f.reset();
    try S.f.openToolsBut(tools, false, "now");
    try expect(S.f.tool_count == 1);
    S.table.ways[0] = .one;
    h.begin(true);
    h.demand();
    try expect(h.narrow() and !h.mayEnd() and h.fits(2 + '\n') and !h.fits(2 + 'I'));
    for (&S.scores) |*x| x.* = 1;
    h.apply(&S.scores, end);
    for (S.scores, 0..) |x, id| try expect((x == 1) == (id == mark));
    try expect(h.take(2 + '\n') and h.take(2 + '\n') and !h.fits(2 + '\n') and h.take(mark));
    try expect(h.prefix("{\"name\": \"g").len == 10);
    h.begin(true);
    h.demand();
    const call = "{\"name\": \"now\", \"arguments\": {}}</tool_call>";
    try expect(h.take(mark) and h.prefix(call).len == call.len and h.mode == .watch and h.mayEnd());
    S.f.reset();
    try expect(S.f.openToolsBut(tools, false, "put") == error.Refused);
}
test "how long a mask takes" {
    const count = 150_000;
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    const io = std.testing.io;
    var words = try page_region.reserve(count * (16 + 24));
    defer words.close();
    var space: Storage = .init(words.bytes);
    const texts = try space.take([]const u8, count);
    // As in a real vocabulary: words, most with a blank before them, numbers,
    // signs in a row, and other scripts.
    for (texts, 0..) |*to, i| {
        var b: [24]u8 = undefined;
        var n: usize = 0;
        const what = r.uintLessThan(usize, 100);
        if (i < 258) {
            b[0] = @truncate(i -% 2);
            n = 1;
        } else if (what < 75) {
            if (what < 50) {
                b[0] = ' ';
                n = 1;
            }
            for (0..2 + r.uintLessThan(usize, 9)) |_| {
                b[n] = "eeeeetttaaaooiinnsshrrdlluccmmfwypgbvkxjqzETAOIN"[r.uintLessThan(usize, 48)];
                n += 1;
            }
        } else if (what < 78) {
            n = (try std.fmt.bufPrint(&b, "{d}", .{r.uintLessThan(usize, 1000)})).len;
        } else if (what < 84) {
            for (0..1 + r.uintLessThan(usize, 5)) |_| {
                b[n] = "\"{}[]:,.\\ \n()-;"[r.uintLessThan(usize, 15)];
                n += 1;
            }
        } else for (0..1 + r.uintLessThan(usize, 4)) |_| {
            n += try std.unicode.utf8Encode(0x400 + r.uintLessThan(u21, 0x5000), b[n..]);
        }
        to.* = try space.copy(b[0..n]);
    }
    var region = try page_region.reserve(form.Table.bytesFor(texts));
    defer region.close();
    var rooms: Storage = .init(region.bytes);
    var table: form.Table = .{};
    try table.init(texts, &rooms);
    var from = std.Io.Timestamp.now(io, .awake).nanoseconds;
    table.build(Vocabulary{ .texts = texts });
    std.debug.print("a table of {d} tokens: {d} ms once\n", .{ count, @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - from, std.time.ns_per_ms) });
    const h = &S.held;
    h.* = .{ .table = &table, .form = &S.f };
    inline for (.{
        .{ "the start", ticket, "" },
        .{ "a name", ticket, "{\"" },
        .{ "a free text", ticket, "{\"subject\": \"The" },
        .{ "after a text", ticket, "{\"subject\": \"The\"" },
        .{ "a value of three", ticket, "{\"urgency\": " },
        .{ "a text of 40 signs", "{\"type\":\"string\",\"maxLength\":40}", "\"The" },
        .{ "a free name", "{\"type\":\"json_object\"}", "{\"The" },
        .{ "any value", "{\"type\":\"json_object\"}", "{\"The\":" },
        .{ "a number to 1000", "{\"type\":\"number\",\"minimum\":0,\"maximum\":1000}", "1" },
        .{ "a short pattern", "{\"type\":\"string\",\"pattern\":\"^[A-Z]{2}-\\\\d{4}$\"}", "\"A" },
        .{ "a wide pattern", "{\"type\":\"string\",\"pattern\":\"^[a-zA-Z ]*$\"}", "\"The" },
        .{ "two kinds of signs", "{\"type\":\"string\",\"pattern\":\"^[a-z]{1,9}[a-z0-9_]*$\"}", "\"the" },
        .{ "a word somewhere", "{\"type\":\"string\",\"pattern\":\"cat\"}", "\"The" },
        .{ "it with 40 signs", "{\"type\":\"string\",\"pattern\":\"^[a-zA-Z ]{1,40}$\"}", "\"The" },
        .{ "a day", "{\"type\":\"string\",\"format\":\"date-time\"}", "\"2026-" },
        .{ "groups", "{\"type\":\"string\",\"pattern\":\"^([A-Z][a-z]+ ?)+$\"}", "\"The" },
    }) |c| {
        try open(c[1]);
        h.begin(false);
        try expect(h.prefix(c[2]).len == c[2].len);
        var best: i96 = std.math.maxInt(i96);
        for (0..5) |_| {
            for (&table.masks) |*m| m.key = 0;
            from = std.Io.Timestamp.now(io, .awake).nanoseconds;
            std.mem.doNotOptimizeAway(table.mask(&S.f, &h.state));
            best = @min(best, std.Io.Timestamp.now(io, .awake).nanoseconds - from);
        }
        var fit: usize = 0;
        for (table.mask(&S.f, &h.state)) |word| fit += @popCount(word);
        std.debug.print("{s:<20} {d:>6} us, {d} tokens fit\n", .{ c[0], @as(u64, @intCast(@divTrunc(best, 1000))), fit });
    }
}
