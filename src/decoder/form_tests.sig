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
fn matches(pattern: []const u8, s: []const u8) bool {
    if (std.mem.eql(u8, pattern, "^[A-Z]{2}-\\\\d{4}$")) {
        if (s.len != 7 or s[2] != '-') return false;
        for (s, 0..) |c, i| if (i != 2 and !(if (i < 2) std.ascii.isUpper(c) else std.ascii.isDigit(c))) return false;
        return true;
    }
    if (std.mem.eql(u8, pattern, "^\\\\+?[0-9 ]{3,8}$")) {
        const rest = if (s.len > 0 and s[0] == '+') s[1..] else s;
        return rest.len >= 3 and rest.len <= 8 and std.mem.findNone(u8, rest, "0123456789 ") == null;
    }
    if (std.mem.eql(u8, pattern, "cat")) return std.mem.find(u8, s, "cat") != null;
    if (std.mem.eql(u8, pattern, "^[^ab]*$")) return std.mem.findAny(u8, s, "ab") == null;
    if (std.mem.eql(u8, pattern, "^[a-z ]{2,30}$")) return s.len >= 2 and s.len <= 30 and std.mem.findNone(u8, s, "abcdefghijklmnopqrstuvwxyz ") == null;
    if (std.mem.eql(u8, pattern, "^[a-z]{1,9}[a-z0-9_]*$")) return s.len > 0 and std.ascii.isLower(s[0]) and std.mem.findNone(u8, s, "abcdefghijklmnopqrstuvwxyz0123456789_") == null;
    if (std.mem.eql(u8, pattern, "^a.?b+$")) {
        if (s.len < 2 or s[0] != 'a') return false;
        const tail = std.mem.trimEnd(u8, s, "b");
        const middle = s[@min(1, tail.len)..tail.len];
        return tail.len < s.len and (std.unicode.utf8CountCodepoints(middle) catch return false) <= 1 and std.mem.findAny(u8, middle, "\r\n") == null;
    }
    return false;
}
fn number(v: ?Value, usual: f64) f64 {
    return (v orelse return usual).float() orelse usual;
}
fn valid(top: Value, s: Value, v: Value) bool {
    if (std.mem.eql(u8, s.raw, "true")) return true;
    if (member(s, "$ref")) |to| {
        const name = to.word();
        return valid(top, if (name.len == 1) top else top.get("$defs").get(name["#/$defs/".len..]), v);
    }
    inline for (.{ "allOf", "anyOf", "oneOf" }, 0..) |key, i| if (member(s, key)) |all| {
        var n: usize = 0;
        var good: usize = 0;
        var it = all.items();
        while (it.next()) |x| : (n += 1) good += @intFromBool(valid(top, x, v));
        return switch (i) {
            0 => good == n,
            1 => good > 0,
            else => good == 1,
        };
    };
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
        } else if (!isA(t.word(), v)) return false;
    }
    switch (v.raw[0]) {
        '"' => {
            var b: [16 << 10]u8 = undefined;
            const text = v.text(&b) catch return false;
            const signs: f64 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch return false);
            if (signs < number(member(s, "minLength"), 0) or signs > number(member(s, "maxLength"), 1e9)) return false;
            if (member(s, "pattern")) |p| return matches(p.word(), text);
        },
        '-', '0'...'9' => {
            const x = v.float() orelse return false;
            const far = std.math.inf(f64);
            return x >= number(member(s, "minimum"), -far) and x <= number(member(s, "maximum"), far) and
                (x > number(member(s, "exclusiveMinimum"), -far)) and x < number(member(s, "exclusiveMaximum"), far);
        },
        '[' => {
            var n: usize = 0;
            var it = v.items();
            var first = (member(s, "prefixItems") orelse Value{}).items();
            while (it.next()) |x| : (n += 1) {
                if (first.next()) |own| {
                    if (!valid(top, own, x)) return false;
                } else if (member(s, "items")) |all| if (std.mem.eql(u8, all.raw, "false") or !valid(top, all, x)) return false;
            }
            const count: f64 = @floatFromInt(n);
            return count >= number(member(s, "minItems"), 0) and count <= number(member(s, "maxItems"), 1e9);
        },
        '{' => {
            const known = member(s, "properties") orelse Value{};
            var it = v.members();
            while (it.next()) |m| {
                var b: [1000]u8 = undefined;
                const name = m.key.text(&b) catch return false;
                if (member(known, name)) |own| {
                    if (!valid(top, own, m.value) or member(v, name).?.raw.ptr != m.value.raw.ptr) return false;
                } else if (member(s, "additionalProperties")) |more| if (std.mem.eql(u8, more.raw, "false") or !valid(top, more, m.value)) return false;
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
    var least: usize = if ((now.set >> @intCast(x.pattern.len)) & 1 != 0) 0 else 1000;
    for (S.f.atoms[x.pattern.at..][0..x.pattern.len], 0..) |*a, i| {
        if ((now.set >> @intCast(i)) & 1 != 0) least = @min(least, a.least);
    }
    return least;
}
/// What would close the object or list, or a comma while something is
/// missing in it. `more`: items that end just now.
fn closing(s: *const form.State, more: u32) u8 {
    const t = &s.threads[0];
    if (t.now.depth == 0) return ' ';
    const frame = &t.frames[t.now.depth - 1];
    return switch (S.f.nodes[frame.node]) {
        .list => |*l| if (frame.count + more >= l.least) ']' else ',',
        .object => |*o| if (o.must & ~frame.seen == 0) '}' else ',',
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
/// The next byte on a short way to the end; `to` is the state after it.
fn onward(s: *const form.State, to: *form.State) !u8 {
    const f = &S.f;
    const t = &s.threads[0];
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
            for ([_]bool{ false, true }) |must| for (now.lo..now.hi) |i| {
                const bit = @as(u64, 1) << @intCast(i - o.names.at);
                if (frame.seen & bit != 0 or (must and o.must & bit == 0)) continue;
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
            if (x.pattern.len == 0) b = .{ if (now.mode == .escape) 'n' else '"', 'x', 0 } else if (now.mode == .text and missing(s) == 0) b[0] = '"' else {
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
            b[0] = closing(s, 1);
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

test "forms that can not be kept to are refused" {
    inline for (.{
        .{ "[]", "in an object" },
        .{ "{\"type\":\"string\",\"format\":\"date\"}", "\"date\"" },
        .{ "{\"type\":\"number\",\"multipleOf\":3}", "\"multipleOf\"" },
        .{ "{\"type\":\"array\",\"uniqueItems\":true}", "\"uniqueItems\"" },
        .{ "{\"not\":{}}", "\"not\"" },
        .{ "{\"allOf\":[{},{}]}", "\"allOf\"" },
        .{ "{\"type\":\"object\",\"anyOf\":[{}]}", "\"anyOf\"" },
        .{ "{\"oneOf\":[{\"type\":\"integer\"},{\"type\":\"number\",\"minimum\":3}]}", "\"oneOf\"" },
        .{ "{\"oneOf\":[{\"type\":\"object\",\"properties\":{\"a\":{}}},{\"type\":\"object\"}]}", "\"oneOf\"" },
        .{ "{\"type\":\"thing\"}", "thing" },
        .{ "{\"enum\":[]}", "values" },
        .{ "{\"type\":\"string\",\"enum\":[1]}", "values" },
        .{ "{\"type\":\"string\",\"pattern\":\"^(a|b)$\"}", "groups" },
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
    try expect(S.f.openTools("[{\"name\":\"a\",\"parameters\":{\"type\":\"object\",\"properties\":{\"d\":{\"type\":\"string\",\"format\":\"date\"}}}}]", true) == error.Refused);
    try expect(std.mem.find(u8, S.f.problem(), "tool \"a\"") != null);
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
