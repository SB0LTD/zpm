//! What a chat template can do with its values: the filters and tests of
//! Jinja, the methods Python gives to texts, lists and maps, and the few
//! functions that Hugging Face adds. What is not here is an error that names
//! it.
//!
//! Followed: Jinja 3.1 (BSD, the Pallets projects) and the documentation of
//! Python's texts, `%` and `format`.
const std = @import("std");
const builtin = @import("builtin");
const unicode = @import("unicode");
const jinja = @import("jinja.sig");
const Room = jinja.Room;
const Value = jinja.Value;
const Text = jinja.Text;
const Span = jinja.Span;
const Args = jinja.Args;
const Error = jinja.Error;

/// What is given for these names, by place or by name.
fn bind(r: *Room, args: Args, comptime names: []const []const u8) Error![names.len]?Value {
    var got: [names.len]?Value = @splat(null);
    if (args.n > names.len) return r.unknown("more values than", if (names.len == 0) "none" else names[names.len - 1]);
    if (names.len > 0) for (0..args.n) |i| {
        got[i] = r.values[args.at + i];
    };
    each: for (r.names[args.named_at..][0..args.named_n]) |x| {
        inline for (names, 0..) |word, i| if (std.mem.eql(u8, word, x.name)) {
            got[i] = x.value;
            continue :each;
        };
        return r.unknown("a value called", x.name);
    }
    return got;
}
fn given(v: ?Value) bool {
    return v != null and v.? != .none;
}
fn yes(r: *const Room, v: ?Value) bool {
    return v != null and r.truth(v.?);
}
fn wordOf(r: *Room, v: ?Value, what: []const u8) Error!Text {
    const x = v orelse return r.unknown("nothing given for", what);
    return if (x == .text) x.text else r.unknown(what, @tagName(x));
}
fn whole(r: *Room, v: ?Value, usual: i64) Error!i64 {
    return if (given(v)) r.number(v.?) else usual;
}
/// A count of signs or values that something is made of.
fn size(r: *Room, v: ?Value, usual: usize) Error!usize {
    const n = try whole(r, v, @intCast(usual));
    if (n > 1 << 24) return error.TextTooLong;
    return @intCast(@max(0, n));
}

// ── Signs ───────────────────────────────────────────────────────────────────

/// The first sign of a text that is not empty, or null for what is no UTF-8.
fn letter(s: []const u8) ?u21 {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    return if (n != jinja.signLen(s)) null else std.unicode.utf8Decode(s[0..n]) catch null;
}
fn blank(c: ?u21) bool {
    const cp = c orelse return false;
    return (cp >= 0x1c and cp <= 0x1f) or unicode.isWhiteSpace(cp);
}
const Letters = struct {
    s: []const u8,
    at: usize = 0,
    fn next(l: *Letters) ?struct { from: usize, cp: ?u21 } {
        if (l.at >= l.s.len) return null;
        const from = l.at;
        l.at += jinja.signLen(l.s[from..]);
        return .{ .from = from, .cp = letter(l.s[from..]) };
    }
};
fn piece(t: Text, from: usize, to: usize) Text {
    return .{ .at = t.at + @as(u32, @intCast(from)), .len = @intCast(to - from) };
}
fn textValue(t: Text, from: usize, to: usize) Value {
    return .{ .text = piece(t, from, to) };
}
fn strip(r: *const Room, t: Text, chars: ?[]const u8, front: bool, back: bool) Text {
    const s = r.str(t);
    const within = struct {
        fn f(set: ?[]const u8, one: []const u8) bool {
            const some = set orelse return blank(letter(one));
            var l: Letters = .{ .s = some };
            while (l.next()) |x| if (std.mem.eql(u8, some[x.from..l.at], one)) return true;
            return false;
        }
    }.f;
    var a: usize = 0;
    var b = s.len;
    if (front) while (a < b) {
        const n = jinja.signLen(s[a..]);
        if (!within(chars, s[a..][0..n])) break;
        a += n;
    };
    if (back) while (b > a) {
        var n = b - 1;
        while (n > a and s[n] & 0xc0 == 0x80) n -= 1;
        if (!within(chars, s[n..b])) break;
        b = n;
    };
    return piece(t, a, b);
}
const How = enum { lower, upper, title, words, swap };
fn cased(r: *Room, t: Text, how: How) Error!Text {
    var to = r.fresh();
    var l: Letters = .{ .s = r.str(t) };
    var inside = false;
    while (l.next()) |x| {
        const old: Text = piece(t, x.from, l.at);
        const cp = x.cp orelse {
            try r.grow(&to, old);
            continue;
        };
        const big = unicode.hasProperty(cp, .cased);
        const kind: unicode.Case = switch (how) {
            .lower => .lower,
            .upper => .upper,
            .title => if (x.from == 0) .title else .lower,
            .words => if (inside) .lower else .title,
            .swap => if (unicode.hasProperty(cp, .uppercase)) .lower else .upper,
        };
        inside = big;
        var made: [unicode.longest_case_mapping]u21 = undefined;
        const mark = r.marks[old.at];
        const new = unicode.caseMapping(cp, kind, &made);
        for (new) |c| {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &b) catch continue;
            try r.add(&to, b[0..n], mark);
        }
    }
    return to;
}
const Of = enum { digit, alpha, alnum, space, upper, lower, decimal, numeric, ascii, printable, identifier };
fn all(s: []const u8, of: Of) bool {
    if (s.len == 0) return of == .ascii or of == .printable;
    var l: Letters = .{ .s = s };
    var one = false;
    while (l.next()) |x| {
        const cp = x.cp orelse return false;
        const g = unicode.generalCategory(cp);
        const letters = switch (g) {
            .Lu, .Ll, .Lt, .Lm, .Lo => true,
            else => false,
        };
        const n = unicode.numeric(cp);
        switch (of) {
            .digit => if (n == null or n.?.type == .numeric) return false,
            .decimal => if (g != .Nd) return false,
            .numeric => if (n == null) return false,
            .alpha => if (!letters) return false,
            .alnum => if (!letters and n == null) return false,
            .space => if (!blank(cp)) return false,
            .ascii => if (cp >= 0x80) return false,
            .printable => if (!shown(cp)) return false,
            .identifier => if (cp != '_' and !unicode.hasProperty(cp, if (x.from == 0) .xid_start else .xid_continue)) return false,
            .upper => {
                if (unicode.hasProperty(cp, .lowercase) or g == .Lt) return false;
                one = one or unicode.hasProperty(cp, .uppercase);
            },
            .lower => {
                if (unicode.hasProperty(cp, .uppercase) or g == .Lt) return false;
                one = one or unicode.hasProperty(cp, .lowercase);
            },
        }
    }
    return one or (of != .upper and of != .lower);
}
/// Whether Python shows a letter as it is.
fn shown(cp: u21) bool {
    return switch (unicode.generalCategory(cp)) {
        .Cc, .Cf, .Cs, .Co, .Cn, .Zl, .Zp => false,
        .Zs => cp == ' ',
        else => true,
    };
}

// ── Values as text ──────────────────────────────────────────────────────────

pub fn textOf(r: *Room, v: Value) Error!Text {
    var b: [64]u8 = undefined;
    return switch (v) {
        .undefined => .{},
        .none => r.put("None", 0),
        .yes => |x| r.put(if (x) "True" else "False", 0),
        .int => |x| r.put(std.fmt.bufPrint(&b, "{d}", .{x}) catch unreachable, 0),
        .real => |x| r.put(realText(x, &b), 0),
        .text => |t| t,
        .list, .map, .space => {
            var t = r.fresh();
            try repr(r, &t, v, 0);
            return t;
        },
        else => r.unknown("the text of", @tagName(v)),
    };
}
/// The shortest that reads back as the same, with an exponent where Python
/// writes one.
fn realText(x: f64, out: *[64]u8) []const u8 {
    if (std.math.isNan(x)) return "nan";
    if (std.math.isInf(x)) return if (x < 0) "-inf" else "inf";
    if (x == 0) return if (std.math.signbit(x)) "-0.0" else "0.0";
    var b: [64]u8 = undefined;
    const short = std.fmt.bufPrint(&b, "{e}", .{x}) catch unreachable;
    const e = std.mem.indexOfScalar(u8, short, 'e').?;
    const power = std.fmt.parseInt(i32, short[e + 1 ..], 10) catch 0;
    if (power < -4 or power >= 16)
        return std.fmt.bufPrint(out, "{s}e{s}{d:0>2}", .{ short[0..e], if (power < 0) "-" else "+", @abs(power) }) catch unreachable;
    const s = std.fmt.bufPrint(out[0..60], "{d}", .{x}) catch unreachable;
    if (std.mem.indexOfScalar(u8, s, '.') != null) return s;
    out[s.len] = '.';
    out[s.len + 1] = '0';
    return out[0 .. s.len + 2];
}
/// A value as Python shows it inside of a list.
fn repr(r: *Room, t: *Text, v: Value, deep: u32) Error!void {
    if (deep > 40) return error.TextTooLong;
    switch (v) {
        .undefined => try r.add(t, "Undefined", 0),
        .text => |s| {
            const whose = r.str(s);
            const quote: []const u8 = if (std.mem.indexOfScalar(u8, whose, '\'') != null and std.mem.indexOfScalar(u8, whose, '"') == null) "\"" else "'";
            try r.add(t, quote, 0);
            var l: Letters = .{ .s = whose };
            while (l.next()) |x| {
                const mark = r.marks[s.at + x.from];
                const one = whose[x.from..l.at];
                var b: [12]u8 = undefined;
                const cp = x.cp orelse {
                    try r.add(t, one, mark);
                    continue;
                };
                try r.add(t, switch (cp) {
                    '\\' => "\\\\",
                    '\n' => "\\n",
                    '\r' => "\\r",
                    '\t' => "\\t",
                    else => if (cp == quote[0]) std.fmt.bufPrint(&b, "\\{s}", .{quote}) catch unreachable else if (shown(cp)) one else if (cp < 0x100)
                        std.fmt.bufPrint(&b, "\\x{x:0>2}", .{cp}) catch unreachable
                    else if (cp < 0x10000)
                        std.fmt.bufPrint(&b, "\\u{x:0>4}", .{cp}) catch unreachable
                    else
                        std.fmt.bufPrint(&b, "\\U{x:0>8}", .{cp}) catch unreachable,
                }, mark);
            }
            try r.add(t, quote, 0);
        },
        .list => |l| {
            const h = r.heads[l];
            const round = h.sort != .list;
            try r.add(t, if (round) "(" else "[", 0);
            for (0..h.len) |i| {
                if (i > 0) try r.add(t, ", ", 0);
                try repr(r, t, r.values[h.at + i], deep + 1);
            }
            try r.add(t, if (!round) "]" else if (h.len == 1) ",)" else ")", 0);
        },
        .map, .space => |m| {
            try r.add(t, if (v == .space) "<Namespace {" else "{", 0);
            for (0..r.pairsOf(m).len) |i| {
                if (i > 0) try r.add(t, ", ", 0);
                const p = r.pairsOf(m)[i];
                try repr(r, t, p.key, deep + 1);
                try r.add(t, ": ", 0);
                try repr(r, t, p.value, deep + 1);
            }
            try r.add(t, if (v == .space) "}>" else "}", 0);
        },
        // (made at the end of the texts, so it stands in its place)
        .none, .yes, .int, .real => t.len += (try textOf(r, v)).len,
        else => return r.unknown("the text of", @tagName(v)),
    }
}

const Json = struct {
    /// Letters beyond ASCII as `\u`.
    ascii: bool = false,
    indent: ?Text = null,
    comma: Text,
    colon: Text,
    sorted: bool = false,
};
fn json(r: *Room, t: *Text, v: Value, how: *const Json, deep: u32) Error!void {
    if (deep > 60) return error.TextTooLong;
    const line = struct {
        fn f(room: *Room, to: *Text, h: *const Json, n: u32) Error!void {
            const by = h.indent orelse return;
            try room.add(to, "\n", 0);
            for (0..n) |_| try room.grow(to, by);
        }
    }.f;
    switch (v) {
        .none => try r.add(t, "null", 0),
        .yes => |x| try r.add(t, if (x) "true" else "false", 0),
        .int => t.len += (try textOf(r, v)).len,
        .real => |x| if (std.math.isFinite(x)) {
            t.len += (try textOf(r, v)).len;
        } else try r.add(t, if (std.math.isNan(x)) "NaN" else if (x > 0) "Infinity" else "-Infinity", 0),
        .text => |s| {
            const whose = r.str(s);
            try r.add(t, "\"", 0);
            var l: Letters = .{ .s = whose };
            while (l.next()) |x| {
                const one = whose[x.from..l.at];
                var b: [12]u8 = undefined;
                const cp: u21 = x.cp orelse ' ';
                try r.add(t, switch (cp) {
                    '"' => "\\\"",
                    '\\' => "\\\\",
                    '\n' => "\\n",
                    '\r' => "\\r",
                    '\t' => "\\t",
                    8 => "\\b",
                    12 => "\\f",
                    0...7, 11, 14...31 => std.fmt.bufPrint(&b, "\\u{x:0>4}", .{cp}) catch unreachable,
                    else => if (!how.ascii or cp < 0x7f) one else if (cp < 0x10000)
                        std.fmt.bufPrint(&b, "\\u{x:0>4}", .{cp}) catch unreachable
                    else
                        std.fmt.bufPrint(&b, "\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + ((cp - 0x10000) >> 10), 0xdc00 + ((cp - 0x10000) & 0x3ff) }) catch unreachable,
                }, r.marks[s.at + x.from]);
            }
            try r.add(t, "\"", 0);
        },
        .list => |l| {
            const s = r.span(l);
            if (s.len == 0) return r.add(t, "[]", 0);
            try r.add(t, "[", 0);
            for (0..s.len) |i| {
                if (i > 0) try r.grow(t, how.comma);
                try line(r, t, how, deep + 1);
                try json(r, t, r.values[s.at + i], how, deep + 1);
            }
            try line(r, t, how, deep);
            try r.add(t, "]", 0);
        },
        .map => |m| {
            const n = r.pairsOf(m).len;
            if (n == 0) return r.add(t, "{}", 0);
            const which = try r.take(n);
            for (0..n) |i| r.values[which.at + i] = .{ .int = @intCast(i) };
            if (how.sorted) {
                const keys = try r.take(n);
                for (0..n) |i| r.values[keys.at + i] = r.pairsOf(m)[i].key;
                try arrange(r, which, keys, false);
            }
            try r.add(t, "{", 0);
            for (0..n) |i| {
                const p = r.pairsOf(m)[@intCast(r.values[which.at + i].int)];
                if (i > 0) try r.grow(t, how.comma);
                try line(r, t, how, deep + 1);
                if (p.key != .text) try r.add(t, "\"", 0);
                try json(r, t, p.key, how, deep + 1);
                if (p.key != .text) try r.add(t, "\"", 0);
                try r.grow(t, how.colon);
                try json(r, t, p.value, how, deep + 1);
            }
            try line(r, t, how, deep);
            try r.add(t, "}", 0);
        },
        else => return r.unknown("JSON of", @tagName(v)),
    }
}

/// The values as texts, with a text between them.
pub fn joined(r: *Room, s: Span, between: Text) Error!Value {
    // Texts of numbers are made first, so that the whole is one piece.
    const made = try r.take(s.len);
    for (0..s.len) |i| r.values[made.at + i] = .{ .text = try textOf(r, r.values[s.at + i]) };
    if (s.len == 1) return r.values[made.at];
    var new = r.fresh();
    for (0..s.len) |i| {
        if (i > 0) try r.grow(&new, between);
        try r.grow(&new, r.values[made.at + i].text);
    }
    return .{ .text = new };
}

// ── Parts of values ─────────────────────────────────────────────────────────

const text_methods = [_][]const u8{ "capitalize", "casefold", "center", "count", "endswith", "expandtabs", "find", "format", "index", "isalnum", "isalpha", "isascii", "isdecimal", "isdigit", "isidentifier", "islower", "isnumeric", "isprintable", "isspace", "isupper", "join", "ljust", "lower", "lstrip", "partition", "removeprefix", "removesuffix", "replace", "rfind", "rindex", "rjust", "rpartition", "rsplit", "rstrip", "split", "splitlines", "startswith", "strip", "swapcase", "title", "upper", "zfill" };
const list_methods = [_][]const u8{ "append", "clear", "copy", "count", "extend", "index", "insert", "pop", "remove", "reverse", "sort" };
const map_methods = [_][]const u8{ "clear", "copy", "get", "items", "keys", "pop", "popitem", "setdefault", "update", "values" };

pub fn isMethod(r: *const Room, of: Value, word: []const u8) bool {
    const names: []const []const u8 = switch (of) {
        .text => &text_methods,
        .list => |l| if (r.heads[l].sort == .list) &list_methods else &.{ "count", "index" },
        .map => &map_methods,
        .wheel => |w| if (r.heads[w].sort == .cycler) &.{ "next", "reset" } else &.{},
        else => return false,
    };
    for (names) |x| if (std.mem.eql(u8, x, word)) return true;
    return false;
}
/// "of.word": what belongs to every value of its kind comes before what a
/// map holds.
pub fn attribute(r: *Room, of: Value, word: []const u8) Error!Value {
    if (isMethod(r, of, word)) return .{ .function = .method };
    return own(r, of, word);
}
fn own(r: *Room, of: Value, word: []const u8) Error!Value {
    switch (of) {
        .map, .space => |m| for (r.pairsOf(m)) |p| {
            if (p.key == .text and std.mem.eql(u8, r.str(p.key.text), word)) return p.value;
        },
        .list => |l| {
            const h = r.heads[l];
            if (h.sort == .group) {
                if (std.mem.eql(u8, word, "grouper")) return r.values[h.at];
                if (std.mem.eql(u8, word, "list")) return r.values[h.at + 1];
            }
        },
        .wheel => |w| if (r.heads[w].sort == .cycler and std.mem.eql(u8, word, "current")) return r.values[r.heads[w].at + r.heads[w].cap],
        .loop => |k| {
            const l = r.loops[k];
            const n = l.items.len;
            const Part = enum { index, index0, first, last, length, revindex, revindex0, previtem, nextitem, depth, depth0, cycle, changed, other };
            return switch (std.meta.stringToEnum(Part, word) orelse .other) {
                .index => .{ .int = l.i + 1 },
                .index0 => .{ .int = l.i },
                .first => .{ .yes = l.i == 0 },
                .last => .{ .yes = l.i + 1 == n },
                .length => .{ .int = n },
                .revindex => .{ .int = n - l.i },
                .revindex0 => .{ .int = n - l.i - 1 },
                .previtem => if (l.i == 0) .undefined else r.values[l.items.at + l.i - 1],
                .nextitem => if (l.i + 1 == n) .undefined else r.values[l.items.at + l.i + 1],
                .depth => .{ .int = l.depth + 1 },
                .depth0 => .{ .int = l.depth },
                .cycle, .changed => .{ .function = .method },
                .other => r.unknown("a loop's", word),
            };
        },
        .undefined => return r.unknown("a part of something that is not there:", word),
        else => {},
    }
    return .undefined;
}
/// "of[by]".
pub fn part(r: *Room, of: Value, by: Value) Error!Value {
    if (of == .map) if (r.lookUp(of.map, by)) |p| return p.value;
    if (by == .text) {
        const word = r.str(by.text);
        return if (isMethod(r, of, word)) .{ .function = .method } else own(r, of, word);
    }
    switch (of) {
        .undefined => return r.unknown("a part of something that is not there:", if (by == .int) "a number" else @tagName(by)),
        .text, .list => {},
        else => return .undefined,
    }
    if (by != .int and by != .yes) return .undefined;
    const n: i64 = if (of == .text) @intCast(jinja.points(r.str(of.text))) else r.span(of.list).len;
    const i = try r.number(by);
    const k = if (i < 0) i + n else i;
    if (k < 0 or k >= n) return .undefined;
    if (of == .text) return .{ .text = r.signs(of.text, k, k + 1) };
    return r.values[r.span(of.list).at + @as(u32, @intCast(k))];
}
/// "a.b.0" in a filter's `attribute`.
fn path(r: *Room, v: Value, by: Value, usual: ?Value) Error!Value {
    if (by != .text) return part(r, v, by);
    var x = v;
    var it = std.mem.splitScalar(u8, r.str(by.text), '.');
    var from: usize = 0;
    while (it.next()) |word| {
        const at = from;
        from += word.len + 1;
        const n = std.fmt.parseInt(i64, word, 10) catch null;
        x = try part(r, x, if (n != null and all(word, .digit)) .{ .int = n.? } else textValue(by.text, at, at + word.len));
        if (x == .undefined and given(usual)) x = usual.?;
    }
    return x;
}

// ── Filters ─────────────────────────────────────────────────────────────────

/// The `which` as their `keys` say; what is equal stays as it stands.
fn arrange(r: *Room, which: Span, keys: Span, down: bool) Error!void {
    // What can not be compared is said before anything moves.
    for (1..@max(1, keys.len)) |i| _ = try r.order(r.values[keys.at + i - 1], r.values[keys.at + i]);
    const Way = struct {
        r: *Room,
        keys: u32,
        down: bool,
        fn less(w: @This(), a: Value, b: Value) bool {
            const o = w.r.order(w.r.values[w.keys + @as(usize, @intCast(a.int))], w.r.values[w.keys + @as(usize, @intCast(b.int))]) catch return false;
            return o == @as(std.math.Order, if (w.down) .gt else .lt);
        }
    };
    std.mem.sort(Value, r.values[which.at..][0..which.len], Way{ .r = r, .keys = keys.at, .down = down }, Way.less);
}
/// A key to compare by: without its case, unless that counts.
fn keyOf(r: *Room, v: Value, by: ?Value, exact: bool, usual: ?Value) Error!Value {
    const x = if (given(by)) try path(r, v, by.?, usual) else v;
    return if (exact or x != .text) x else .{ .text = try cased(r, x.text, .lower) };
}
fn sorted(r: *Room, s: Span, by: ?Value, exact: bool, down: bool, usual: ?Value) Error!struct { Span, Span } {
    const keys = try r.take(s.len);
    const many = given(by) and by.? == .text and std.mem.indexOfScalar(u8, r.str(by.?.text), ',') != null;
    for (0..s.len) |i| {
        const v = r.values[s.at + i];
        if (!many) {
            r.values[keys.at + i] = try keyOf(r, v, by, exact, usual);
            continue;
        }
        const list = (try r.listOf(.{}, .list)).list;
        var it = std.mem.splitScalar(u8, r.str(by.?.text), ',');
        var from: usize = 0;
        while (it.next()) |word| {
            try r.push(list, try keyOf(r, v, textValue(by.?.text, from, from + word.len), exact, usual));
            from += word.len + 1;
        }
        r.values[keys.at + i] = .{ .list = list };
    }
    const which = try r.take(s.len);
    for (0..s.len) |i| r.values[which.at + i] = .{ .int = @intCast(i) };
    try arrange(r, which, keys, down);
    const out = try r.take(s.len);
    for (0..s.len) |i| {
        const k: usize = @intCast(r.values[which.at + i].int);
        r.values[out.at + i] = r.values[s.at + k];
        // Its key goes with it.
        r.values[which.at + i] = r.values[keys.at + k];
    }
    return .{ out, which };
}

const Filter = enum { abs, attr, batch, capitalize, center, count, d, default, dictsort, e, escape, filesizeformat, first, float, forceescape, format, groupby, indent, int, items, join, last, length, list, lower, map, max, min, pprint, reject, rejectattr, replace, reverse, round, safe, select, selectattr, slice, sort, string, sum, title, tojson, trim, truncate, unique, upper, urlencode, wordcount };

/// Each of the values of a list, put through another filter or test.
fn rest(args: Args, off: u32) Args {
    var x = args;
    x.at += off;
    x.n -= off;
    return x;
}

pub fn filter(r: *Room, name: []const u8, v: Value, args: Args) Error!Value {
    const what = std.meta.stringToEnum(Filter, name) orelse return r.unknown("the filter", name);
    r.depth += 1;
    defer r.depth -= 1;
    if (r.depth > 200) return error.TextTooLong;
    switch (what) {
        .d, .default => {
            const a = try bind(r, args, &.{ "default_value", "boolean" });
            return if (v == .undefined or (yes(r, a[1]) and !r.truth(v))) a[0] orelse .{ .text = .{} } else v;
        },
        .safe, .string => return .{ .text = try textOf(r, v) },
        .tojson => {
            const a = try bind(r, args, &.{ "ensure_ascii", "indent", "separators", "sort_keys" });
            var how: Json = .{ .ascii = yes(r, a[0]), .sorted = yes(r, a[3]), .comma = undefined, .colon = undefined };
            if (given(a[1])) how.indent = if (a[1].? == .text) a[1].?.text else try spaces(r, try size(r, a[1], 0));
            if (given(a[2])) {
                const two = try r.items(a[2].?);
                if (two.len != 2) return r.unknown("separators that are not", "two");
                how.comma = try wordOf(r, r.values[two.at], "a separator");
                how.colon = try wordOf(r, r.values[two.at + 1], "a separator");
            } else {
                how.comma = try r.put(if (how.indent == null) ", " else ",", 0);
                how.colon = try r.put(": ", 0);
            }
            var t = r.fresh();
            try json(r, &t, v, &how, 0);
            return .{ .text = t };
        },
        .int => {
            const a = try bind(r, args, &.{ "default", "base" });
            const usual = a[0] orelse Value{ .int = 0 };
            switch (v) {
                .int => return v,
                .yes => |x| return .{ .int = @intFromBool(x) },
                .real => |x| return if (std.math.isFinite(x)) .{ .int = @intFromFloat(std.math.clamp(x, -9.2e18, 9.2e18)) } else usual,
                .undefined => return r.unknown("a number out of", "something that is not there"),
                .text => |t| {
                    const s = r.str(strip(r, t, null, true, true));
                    const base = std.math.cast(u8, try whole(r, a[1], 10)) orelse 99;
                    if (base != 0 and (base < 2 or base > 36)) return usual;
                    // Before a number of base 16 "0x" may stand.
                    const sign: usize = @intFromBool(s.len > 0 and (s[0] == '-' or s[0] == '+'));
                    const fits = s.len > sign + 1 and s[sign] == '0' and s[sign + 1] | 32 == @as(u8, switch (base) {
                        16 => 'x',
                        8 => 'o',
                        2 => 'b',
                        else => 0,
                    });
                    if (std.fmt.parseInt(i64, s, if (fits) 0 else base) catch null) |x| return .{ .int = x };
                    const x = real(s) orelse return usual;
                    return if (std.math.isFinite(x)) .{ .int = @intFromFloat(std.math.clamp(x, -9.2e18, 9.2e18)) } else usual;
                },
                else => return usual,
            }
        },
        .float => {
            const a = try bind(r, args, &.{"default"});
            return switch (v) {
                .int => |x| .{ .real = @floatFromInt(x) },
                .yes => |x| .{ .real = @floatFromInt(@intFromBool(x)) },
                .real => v,
                .text => |t| if (real(r.str(strip(r, t, null, true, true)))) |x| .{ .real = x } else a[0] orelse .{ .real = 0 },
                .undefined => r.unknown("a number out of", "something that is not there"),
                else => a[0] orelse .{ .real = 0 },
            };
        },
        .abs => {
            _ = try bind(r, args, &.{});
            return if (v == .real) .{ .real = @abs(v.real) } else .{ .int = @intCast(@min(@abs(try r.number(v)), std.math.maxInt(i64))) };
        },
        .round => {
            const a = try bind(r, args, &.{ "precision", "method" });
            const x: f64 = if (v == .real) v.real else @floatFromInt(try r.number(v));
            const how = if (a[1]) |m| r.str(try wordOf(r, m, "a method")) else "common";
            const places = std.math.clamp(try whole(r, a[0], 0), -300, 300);
            const by = std.math.pow(f64, 10, @floatFromInt(places));
            // A whole number stays one, as in Python.
            if (v != .real and std.mem.eql(u8, how, "common") and by == 1) return v;
            const big = x * by;
            if (!std.math.isFinite(big)) return .{ .real = x };
            if (std.mem.eql(u8, how, "ceil")) return .{ .real = @ceil(big) / by };
            if (std.mem.eql(u8, how, "floor")) return .{ .real = @floor(big) / by };
            if (!std.mem.eql(u8, how, "common")) return r.unknown("rounding by", how);
            // As it is written with so many places, which "big" may miss.
            var b: [400]u8 = undefined;
            const near = (if (places < 0) null else fixed(@abs(x), @intCast(places), &b)) orelse return .{ .real = even(big) / by };
            return .{ .real = std.math.copysign(std.fmt.parseFloat(f64, near) catch return .{ .real = x }, x) };
        },
        .length, .count => {
            _ = try bind(r, args, &.{});
            return .{ .int = switch (v) {
                .text => |t| @intCast(jinja.points(r.str(t))),
                .list, .map => |s| r.heads[s].len,
                .loop => |l| r.loops[l].items.len,
                .undefined => 0,
                else => return r.unknown("the length of", @tagName(v)),
            } };
        },
        .items => {
            _ = try bind(r, args, &.{});
            if (v == .undefined) return r.listOf(.{}, .list);
            return if (v == .map) pairs(r, v.map) else r.unknown("the pairs of", @tagName(v));
        },
        .list => {
            _ = try bind(r, args, &.{});
            return copy(r, try r.items(v));
        },
        .join => {
            const a = try bind(r, args, &.{ "d", "attribute" });
            var s = try r.items(v);
            if (given(a[1])) {
                const got = try r.take(s.len);
                for (0..s.len) |i| r.values[got.at + i] = try path(r, r.values[s.at + i], a[1].?, null);
                s = got;
            }
            return joined(r, s, if (a[0]) |x| try textOf(r, x) else .{});
        },
        .first, .last => {
            _ = try bind(r, args, &.{});
            const s = try r.items(v);
            return if (s.len == 0) .undefined else r.values[s.at + if (what == .first) 0 else s.len - 1];
        },
        .reverse => {
            _ = try bind(r, args, &.{});
            if (v == .text) return r.cut(v, .none, .none, -1);
            const s = try r.items(v);
            const out = try r.take(s.len);
            for (0..s.len) |i| r.values[out.at + i] = r.values[s.at + s.len - 1 - i];
            return r.listOf(out, .list);
        },
        .attr => {
            const a = try bind(r, args, &.{"name"});
            const word = r.str(try wordOf(r, a[0], "a name"));
            return if (v == .map and !isMethod(r, v, word)) .undefined else attribute(r, v, word);
        },
        .map => {
            const s = try r.items(v);
            const out = try r.take(s.len);
            if (args.n == 0) {
                const a = try bind(r, args, &.{ "attribute", "default" });
                const by = a[0] orelse return r.unknown("the filter map by", "nothing");
                for (0..s.len) |i| r.values[out.at + i] = try path(r, r.values[s.at + i], by, a[1]);
                return r.listOf(out, .list);
            }
            const other = r.str(try wordOf(r, r.values[args.at], "a filter's name"));
            for (0..s.len) |i| r.values[out.at + i] = try filter(r, other, r.values[s.at + i], rest(args, 1));
            return r.listOf(out, .list);
        },
        .select, .reject, .selectattr, .rejectattr => {
            const deep = what == .selectattr or what == .rejectattr;
            const want = what == .select or what == .selectattr;
            const s = try r.items(v);
            if (deep and args.n == 0) return r.unknown("nothing given for", name);
            const from: u32 = @intFromBool(deep);
            const out = try r.take(s.len);
            var k: u32 = 0;
            for (0..s.len) |i| {
                const x = r.values[s.at + i];
                const y = if (deep) try path(r, x, r.values[args.at], null) else x;
                const good = if (args.n > from) try checks(r, r.str(try wordOf(r, r.values[args.at + from], "a test's name")), y, rest(args, from + 1)) else r.truth(y);
                if (good != want) continue;
                r.values[out.at + k] = x;
                k += 1;
            }
            return r.listOf(.{ .at = out.at, .len = k }, .list);
        },
        .sort => {
            const a = try bind(r, args, &.{ "reverse", "case_sensitive", "attribute" });
            return r.listOf((try sorted(r, try r.items(v), a[2], yes(r, a[1]), yes(r, a[0]), null))[0], .list);
        },
        .dictsort => {
            const a = try bind(r, args, &.{ "case_sensitive", "by", "reverse" });
            if (v != .map) return r.unknown("the pairs of", @tagName(v));
            const by = if (a[1]) |x| r.str(try wordOf(r, x, "what to sort by")) else "key";
            const second = std.mem.eql(u8, by, "value");
            if (!second and !std.mem.eql(u8, by, "key")) return r.unknown("sorting by", by);
            const s = r.span((try pairs(r, v.map)).list);
            return r.listOf((try sorted(r, s, .{ .int = @intFromBool(second) }, yes(r, a[0]), yes(r, a[2]), null))[0], .list);
        },
        .groupby => {
            const a = try bind(r, args, &.{ "attribute", "default", "case_sensitive" });
            const by = a[0] orelse return r.unknown("nothing given for", name);
            const s, const keys = try sorted(r, try r.items(v), by, yes(r, a[2]), false, a[1]);
            const out = (try r.listOf(.{}, .list)).list;
            var i: u32 = 0;
            while (i < s.len) {
                var end = i + 1;
                while (end < s.len and r.same(r.values[keys.at + i], r.values[keys.at + end])) end += 1;
                const two = try r.take(2);
                r.values[two.at] = try path(r, r.values[s.at + i], by, a[1]);
                r.values[two.at + 1] = try copy(r, .{ .at = s.at + i, .len = end - i });
                try r.push(out, try r.listOf(two, .group));
                i = end;
            }
            return .{ .list = out };
        },
        .unique => {
            const a = try bind(r, args, &.{ "case_sensitive", "attribute" });
            const s = try r.items(v);
            const keys = try r.take(s.len);
            const out = try r.take(s.len);
            var k: u32 = 0;
            for (0..s.len) |i| {
                const key = try keyOf(r, r.values[s.at + i], a[1], yes(r, a[0]), null);
                const known = for (0..k) |j| {
                    if (r.same(key, r.values[keys.at + j])) break true;
                } else false;
                if (known) continue;
                r.values[keys.at + k] = key;
                r.values[out.at + k] = r.values[s.at + i];
                k += 1;
            }
            return r.listOf(.{ .at = out.at, .len = k }, .list);
        },
        .min, .max => {
            const a = try bind(r, args, &.{ "case_sensitive", "attribute" });
            const s = try r.items(v);
            if (s.len == 0) return .undefined;
            var best: usize = 0;
            var key = try keyOf(r, r.values[s.at], a[1], yes(r, a[0]), null);
            for (1..s.len) |i| {
                const x = try keyOf(r, r.values[s.at + i], a[1], yes(r, a[0]), null);
                if (try r.order(x, key) != @as(std.math.Order, if (what == .min) .lt else .gt)) continue;
                best = i;
                key = x;
            }
            return r.values[s.at + best];
        },
        .sum => {
            const a = try bind(r, args, &.{ "attribute", "start" });
            const s = try r.items(v);
            var part_sum: f64 = 0;
            var n: i64 = 0;
            var parts = false;
            for (0..s.len + 1) |i| {
                const x = if (i == s.len) a[1] orelse Value{ .int = 0 } else if (given(a[0])) try path(r, r.values[s.at + i], a[0].?, null) else r.values[s.at + i];
                if (x == .real) {
                    parts = true;
                    part_sum += x.real;
                } else n +|= try r.number(x);
            }
            return if (parts) .{ .real = part_sum + @as(f64, @floatFromInt(n)) } else .{ .int = n };
        },
        .batch => {
            const a = try bind(r, args, &.{ "linecount", "fill_with" });
            const n: u32 = @intCast(try size(r, a[0], 0));
            if (n == 0) return r.unknown("rows of", "nothing");
            const s = try r.items(v);
            const out = (try r.listOf(.{}, .list)).list;
            var i: u32 = 0;
            while (i < s.len) : (i += n) {
                const row = try copy(r, .{ .at = s.at + i, .len = @min(n, s.len - i) });
                if (given(a[1])) while (r.heads[row.list].len < n) try r.push(row.list, a[1].?);
                try r.push(out, row);
            }
            return .{ .list = out };
        },
        .slice => {
            const a = try bind(r, args, &.{ "slices", "fill_with" });
            const n = try size(r, a[0], 0);
            if (n == 0) return r.unknown("rows of", "nothing");
            const s = try r.items(v);
            const each = s.len / n;
            const longer = s.len % n;
            const out = (try r.listOf(.{}, .list)).list;
            var at: u32 = s.at;
            for (0..n) |i| {
                const len: u32 = @intCast(each + @intFromBool(i < longer));
                const row = try copy(r, .{ .at = at, .len = len });
                if (given(a[1]) and i >= longer) try r.push(row.list, a[1].?);
                try r.push(out, row);
                at += len;
            }
            return .{ .list = out };
        },
        .trim => {
            const a = try bind(r, args, &.{"chars"});
            return .{ .text = strip(r, try textOf(r, v), if (given(a[0])) r.str(try wordOf(r, a[0], "signs")) else null, true, true) };
        },
        .upper, .lower, .capitalize => {
            _ = try bind(r, args, &.{});
            return .{ .text = try cased(r, try textOf(r, v), if (what == .upper) .upper else if (what == .lower) .lower else .title) };
        },
        .title => {
            _ = try bind(r, args, &.{});
            const t = try textOf(r, v);
            // A word begins behind a space, a bracket or a "-" here.
            var to = r.fresh();
            var first = true;
            var l: Letters = .{ .s = r.str(t) };
            while (l.next()) |x| {
                const old = piece(t, x.from, l.at);
                const between = blank(x.cp) or (x.cp != null and x.cp.? < 0x80 and std.mem.indexOfScalar(u8, "-({[<", @intCast(x.cp.?)) != null);
                to.len += (try cased(r, old, if (first) .upper else .lower)).len;
                first = between;
            }
            return .{ .text = to };
        },
        .replace => {
            const a = try bind(r, args, &.{ "old", "new", "count" });
            return replaced(r, try textOf(r, v), try textOf(r, a[0] orelse return r.unknown("half of", name)), try textOf(r, a[1] orelse return r.unknown("half of", name)), try whole(r, a[2], -1));
        },
        .center => {
            const a = try bind(r, args, &.{"width"});
            return laid(r, try textOf(r, v), try size(r, a[0], 80), .middle, try r.put(" ", 0));
        },
        .indent => {
            const a = try bind(r, args, &.{ "width", "first", "blank" });
            const by = if (a[0] != null and a[0].? == .text) a[0].?.text else try spaces(r, try size(r, a[0], 4));
            const t = try textOf(r, v);
            const list = try lines(r, t, false);
            // A text that ends with a line end keeps it, as an empty line.
            const s = r.str(t);
            if (s.len == 0 or lineEnd(s, true)) try r.push(list.list, .{ .text = .{} });
            const end = try r.put("\n", 0);
            var to = r.fresh();
            const rows = r.span(list.list);
            for (0..rows.len) |i| {
                const row = r.values[rows.at + i].text;
                if (i > 0) try r.grow(&to, end);
                if (if (i == 0) yes(r, a[1]) else row.len > 0 or yes(r, a[2])) try r.grow(&to, by);
                try r.grow(&to, row);
            }
            return .{ .text = to };
        },
        .truncate => {
            const a = try bind(r, args, &.{ "length", "killwords", "end", "leeway" });
            const t = try textOf(r, v);
            const most = try size(r, a[0], 255);
            const end = if (given(a[2])) try wordOf(r, a[2], "an end") else try r.put("...", 0);
            const tail = jinja.points(r.str(end));
            if (most < tail) return r.unknown("a length below that of", "the end");
            if (jinja.points(r.str(t)) <= most + try size(r, a[3], 5)) return .{ .text = t };
            var head = r.signs(t, 0, @intCast(most - tail));
            if (!yes(r, a[1])) if (std.mem.lastIndexOfScalar(u8, r.str(head), ' ')) |i| {
                head.len = @intCast(i);
            };
            return r.glue(head, end);
        },
        .wordcount => {
            _ = try bind(r, args, &.{});
            const t = try textOf(r, v);
            var n: i64 = 0;
            var inside = false;
            var l: Letters = .{ .s = r.str(t) };
            while (l.next()) |x| {
                const good = x.cp != null and (x.cp.? == '_' or all(r.str(t)[x.from..l.at], .alnum));
                n += @intFromBool(good and !inside);
                inside = good;
            }
            return .{ .int = n };
        },
        .e, .escape, .forceescape => {
            _ = try bind(r, args, &.{});
            const t = try textOf(r, v);
            var to = r.fresh();
            for (t.at..t.at + t.len) |i| try r.add(&to, switch (r.bytes[i]) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&#34;",
                '\'' => "&#39;",
                else => r.bytes[i..][0..1],
            }, r.marks[i]);
            return .{ .text = to };
        },
        .urlencode => {
            _ = try bind(r, args, &.{});
            if (v != .map and v != .list) return .{ .text = try quoted(r, try textOf(r, v), false) };
            const s = r.span(if (v == .map) (try pairs(r, v.map)).list else v.list);
            const out = (try r.listOf(.{}, .list)).list;
            for (0..s.len) |i| {
                const two = try r.items(r.values[s.at + i]);
                if (two.len != 2) return r.unknown("an address out of", "values that are no pairs");
                const key = try quoted(r, try textOf(r, r.values[two.at]), true);
                const word = try quoted(r, try textOf(r, r.values[two.at + 1]), true);
                const both = try r.glue(key, try r.put("=", 0));
                try r.push(out, try r.glue(both.text, word));
            }
            return joined(r, r.span(out), try r.put("&", 0));
        },
        .filesizeformat => {
            const a = try bind(r, args, &.{"binary"});
            const x: f64 = if (v == .real) v.real else @floatFromInt(try r.number(v));
            const base: f64 = if (yes(r, a[0])) 1024 else 1000;
            var b: [64]u8 = undefined;
            if (x == 1) return .{ .text = try r.put("1 Byte", 0) };
            if (x < base) return .{ .text = try r.put(std.fmt.bufPrint(&b, "{d} Bytes", .{@trunc(x)}) catch return error.TextTooLong, 0) };
            var n = x;
            var i: usize = 0;
            while (n >= base and i < 8) : (i += 1) n /= base;
            return .{ .text = try r.put(std.fmt.bufPrint(&b, "{d:.1} {c}{s}B", .{ n, @as(u8, if (base == 1000 and i == 1) 'k' else "KMGTPEZY"[i - 1]), if (base == 1024) "i" else "" }) catch return error.TextTooLong, 0) };
        },
        .pprint => {
            _ = try bind(r, args, &.{});
            var t = r.fresh();
            try repr(r, &t, v, 0);
            // Longer ones are cut into lines, in a way of their own.
            return if (jinja.points(r.str(t)) > 80) r.unknown("showing so long a value with", name) else .{ .text = t };
        },
        .format => return if (args.named_n == 0) percent(r, try textOf(r, v), try r.listOf(.{ .at = args.at, .len = args.n }, .tuple)) else blk: {
            const m = try r.newMap(args.named_n);
            for (args.named_at..args.named_at + args.named_n) |i| try r.keep(m, .{ .text = try r.put(r.names[i].name, 0) }, r.names[i].value);
            break :blk percent(r, try textOf(r, v), .{ .map = m });
        },
    }
}
fn even(x: f64) f64 {
    const down = @floor(x);
    const over = x - down;
    if (over != 0.5) return @round(x);
    return if (@mod(down, 2) == 0) down else down + 1;
}
/// A number that is not negative, with so many places behind the point: the
/// nearest to what it is exactly, of two the even one. Null where that takes
/// more than 256 bits.
fn fixed(x: f64, places: usize, to: []u8) ?[]const u8 {
    const bits: u64 = @bitCast(x);
    const high: i32 = @intCast((bits >> 52) & 0x7ff);
    const low = bits & ((1 << 52) - 1);
    const e = @as(i32, @max(high, 1)) - 1075;
    if (places > 60) return null;
    var n: u256 = if (high == 0) low else low | (1 << 52);
    for (0..places) |_| n *= 10;
    if (e >= 0) {
        if (@clz(n) <= e) return null;
        n <<= @intCast(e);
    } else if (e <= -256) {
        n = 0;
    } else {
        const by: u8 = @intCast(-e);
        const over = n - ((n >> by) << by);
        const half = @as(u256, 1) << (by - 1);
        n >>= by;
        if (over > half or (over == half and n & 1 == 1)) n += 1;
    }
    var b: [80]u8 = undefined;
    const digits = std.fmt.bufPrint(&b, "{d}", .{n}) catch return null;
    const front = digits.len -| places;
    var w: std.Io.Writer = .fixed(to);
    w.writeAll(if (front == 0) "0" else digits[0..front]) catch return null;
    if (places > 0) w.writeByte('.') catch return null;
    for (digits.len..@max(places, digits.len)) |_| w.writeByte('0') catch return null;
    w.writeAll(digits[front..]) catch return null;
    return w.buffered();
}
fn real(s: []const u8) ?f64 {
    // (hexadecimal ones are not read by Python)
    if (std.mem.indexOfAny(u8, s, "xXpP") != null) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}
fn copy(r: *Room, s: Span) Error!Value {
    const to = try r.take(s.len);
    std.mem.copyForwards(Value, r.values[to.at..][0..s.len], r.values[s.at..][0..s.len]);
    return r.listOf(to, .list);
}
fn pairs(r: *Room, m: u32) Error!Value {
    const n = r.pairsOf(m).len;
    const s = try r.take(n);
    for (0..n) |i| {
        const two = try r.take(2);
        const p = r.pairsOf(m)[i];
        r.values[two.at] = p.key;
        r.values[two.at + 1] = p.value;
        r.values[s.at + i] = try r.listOf(two, .tuple);
    }
    return r.listOf(s, .list);
}
fn spaces(r: *Room, n: usize) Error!Text {
    var t = r.fresh();
    for (0..n) |_| try r.add(&t, " ", 0);
    return t;
}
fn quoted(r: *Room, t: Text, inside: bool) Error!Text {
    var to = r.fresh();
    for (t.at..t.at + t.len) |i| {
        const c = r.bytes[i];
        var b: [3]u8 = undefined;
        const plain = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_.-~", c) != null or (c == '/' and !inside);
        const s: []const u8 = if (plain) r.bytes[i..][0..1] else if (c == ' ' and inside) "+" else std.fmt.bufPrint(&b, "%{X:0>2}", .{c}) catch unreachable;
        try r.add(&to, s, r.marks[i]);
    }
    return to;
}
fn replaced(r: *Room, t: Text, from: Text, to: Text, most: i64) Error!Value {
    var new = r.fresh();
    var at: usize = 0;
    var n: i64 = 0;
    while (n != most) : (n += 1) {
        const s = r.str(t);
        if (from.len == 0) {
            // Between all signs, and at both ends.
            try r.grow(&new, to);
            if (at == s.len) return .{ .text = new };
            const len = jinja.signLen(s[at..]);
            try r.grow(&new, piece(t, at, at + len));
            at += len;
            continue;
        }
        const i = std.mem.indexOfPos(u8, s, at, r.str(from)) orelse break;
        try r.grow(&new, piece(t, at, i));
        try r.grow(&new, to);
        at = i + from.len;
    }
    try r.grow(&new, piece(t, at, t.len));
    return .{ .text = new };
}
/// `middle` is as `center` has it, `halves` as `format` has it.
const Side = enum { left, right, middle, halves, behind_sign };
/// A text in a field: `side` is where it stands.
fn laid(r: *Room, t: Text, width: usize, side: Side, with: Text) Error!Value {
    const n = jinja.points(r.str(t));
    if (width <= n) return .{ .text = t };
    const free = width - n;
    const before = switch (side) {
        .left => 0,
        .right => free,
        // Python puts an odd one in front when the field is odd too.
        .middle => free / 2 + (free & width & 1),
        .halves => free / 2,
        .behind_sign => 0,
    };
    var to = r.fresh();
    const s = r.str(t);
    const sign: usize = @intFromBool(side == .behind_sign and s.len > 0 and (s[0] == '-' or s[0] == '+'));
    if (sign > 0) try r.grow(&to, piece(t, 0, 1));
    if (side == .behind_sign) for (0..free) |_| try r.grow(&to, with);
    for (0..before) |_| try r.grow(&to, with);
    try r.grow(&to, piece(t, sign, t.len));
    if (side != .behind_sign) for (0..free - before) |_| try r.grow(&to, with);
    return .{ .text = to };
}
fn lineEnd(s: []const u8, last: bool) bool {
    const at = if (last) blk: {
        var i = s.len - 1;
        while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
        break :blk i;
    } else 0;
    return switch (letter(s[at..]) orelse return false) {
        '\n', '\r', 0x0b, 0x0c, 0x1c, 0x1d, 0x1e, 0x85, 0x2028, 0x2029 => true,
        else => false,
    };
}
fn lines(r: *Room, t: Text, ends: bool) Error!Value {
    const out = (try r.listOf(.{}, .list)).list;
    const s = r.str(t);
    var start: usize = 0;
    var at: usize = 0;
    while (at < s.len) {
        const len = jinja.signLen(s[at..]);
        if (!lineEnd(s[at..], false)) {
            at += len;
            continue;
        }
        const next = at + if (s[at] == '\r' and at + 1 < s.len and s[at + 1] == '\n') 2 else len;
        try r.push(out, textValue(t, start, if (ends) next else at));
        start = next;
        at = next;
    }
    if (start < s.len) try r.push(out, textValue(t, start, s.len));
    return .{ .list = out };
}

// ── Numbers and texts in a form ─────────────────────────────────────────────

const Field = struct {
    fill: ?Text = null,
    side: ?Side = null,
    sign: u8 = '-',
    zeros: bool = false,
    marked: bool = false,
    commas: u8 = 0,
    width: usize = 0,
    parts: ?usize = null,
    kind: u8 = 0,
};
fn shaped(r: *Room, v: Value, f: *const Field) Error!Text {
    var b: [600]u8 = undefined;
    var made: []const u8 = undefined;
    var minus = false;
    switch (f.kind) {
        0, 's', 'r' => {
            if (v == .text or f.kind != 0 or (v != .int and v != .real)) {
                var t = if (f.kind == 'r') blk: {
                    var x = r.fresh();
                    try repr(r, &x, v, 0);
                    break :blk x;
                } else try textOf(r, v);
                if (f.parts) |n| t = r.signs(t, 0, @intCast(@min(n, jinja.points(r.str(t)))));
                return (try laid(r, t, f.width, if (f.side == null or f.side.? == .behind_sign) .left else f.side.?, f.fill orelse try r.put(" ", 0))).text;
            }
            if (v == .real and f.parts != null) return r.unknown("a number in the form", "g");
            const s = r.str(try textOf(r, v));
            minus = s[0] == '-';
            made = s[@intFromBool(minus)..];
        },
        'd', 'i', 'u', 'x', 'X', 'o', 'b' => {
            const x: i64 = if (v == .real and std.math.isFinite(v.real)) @intFromFloat(std.math.clamp(@trunc(v.real), -9.2e18, 9.2e18)) else try r.number(v);
            minus = x < 0;
            const n = @abs(x);
            const front: []const u8 = if (!f.marked) "" else switch (f.kind) {
                'x' => "0x",
                'X' => "0X",
                'o' => "0o",
                'b' => "0b",
                else => "",
            };
            made = switch (f.kind) {
                'x' => std.fmt.bufPrint(&b, "{s}{x}", .{ front, n }),
                'X' => std.fmt.bufPrint(&b, "{s}{X}", .{ front, n }),
                'o' => std.fmt.bufPrint(&b, "{s}{o}", .{ front, n }),
                'b' => std.fmt.bufPrint(&b, "{s}{b}", .{ front, n }),
                else => std.fmt.bufPrint(&b, "{d}", .{n}),
            } catch return error.TextTooLong;
        },
        'f', 'F', '%' => {
            const given_real: f64 = if (v == .real) v.real else @floatFromInt(try r.number(v));
            const x = if (f.kind == '%') given_real * 100 else given_real;
            const parts: usize = @min(f.parts orelse 6, 100);
            minus = std.math.signbit(x) and !std.math.isNan(x);
            const exact = if (std.math.isFinite(x)) fixed(@abs(x), parts, b[0..400]) else realText(@abs(x), b[0..64]);
            made = (exact orelse std.fmt.bufPrint(b[0..590], "{d:.[1]}", .{ @abs(x), parts })) catch return error.TextTooLong;
        },
        'c' => {
            if (v == .text) return shaped(r, v, &.{ .width = f.width, .side = f.side });
            const cp = std.math.cast(u21, try r.number(v)) orelse return r.unknown("a sign with", "that number");
            const n = std.unicode.utf8Encode(cp, b[0..4]) catch return r.unknown("a sign with", "that number");
            made = b[0..n];
        },
        else => return r.unknown("a number in the form", &.{f.kind}),
    }
    const t = r.fresh();
    var to = t;
    if (minus) try r.add(&to, "-", 0) else if (f.sign != '-') try r.add(&to, &.{f.sign}, 0);
    const digits = std.mem.indexOfNone(u8, made, "0123456789") orelse made.len;
    if (f.commas != 0) {
        for (made[0..digits], 0..) |c, i| {
            if (i > 0 and (digits - i) % 3 == 0) try r.add(&to, &.{f.commas}, 0);
            try r.add(&to, &.{c}, 0);
        }
        try r.add(&to, made[digits..], 0);
    } else try r.add(&to, made, 0);
    if (f.kind == '%') try r.add(&to, "%", 0);
    const side = f.side orelse if (f.zeros) Side.behind_sign else .right;
    return (try laid(r, to, f.width, side, f.fill orelse try r.put(if (f.zeros) "0" else " ", 0))).text;
}
/// "text % values".
pub fn percent(r: *Room, form: Text, v: Value) Error!Value {
    const out = (try r.listOf(.{}, .list)).list;
    const s = r.str(form);
    const many = v == .list and r.heads[v.list].sort != .list;
    var used: u32 = 0;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, at, '%')) |i| {
        try r.push(out, textValue(form, at, i));
        at = i + 1;
        const start = at;
        var f: Field = .{};
        var x: ?Value = null;
        if (at < s.len and s[at] == '(') {
            const end = std.mem.indexOfScalarPos(u8, s, at, ')') orelse return r.unknown("a form without an end:", s[i..]);
            if (v != .map) return r.unknown("names out of", @tagName(v));
            x = (r.lookUp(v.map, textValue(form, at + 1, end)) orelse return r.unknown("nothing given for", s[at + 1 .. end])).value;
            at = end + 1;
        }
        while (at < s.len) : (at += 1) switch (s[at]) {
            '-' => f.side = .left,
            '+', ' ' => f.sign = if (f.sign == '+') '+' else s[at],
            '0' => f.zeros = true,
            '#' => f.marked = true,
            else => break,
        };
        const wide = std.mem.indexOfNonePos(u8, s, at, "0123456789") orelse s.len;
        if (wide > at) f.width = std.fmt.parseInt(u16, s[at..wide], 10) catch return error.TextTooLong;
        at = wide;
        if (at < s.len and s[at] == '.') {
            const end = std.mem.indexOfNonePos(u8, s, at + 1, "0123456789") orelse s.len;
            f.parts = if (end == at + 1) 0 else std.fmt.parseInt(u16, s[at + 1 .. end], 10) catch return error.TextTooLong;
            at = end;
        }
        if (at == s.len) return r.unknown("a form without an end:", s[i..]);
        f.kind = s[at];
        at += 1;
        if (f.kind == '%') {
            if (at != start + 1) return r.unknown("the form", s[i..at]);
            try r.push(out, textValue(form, i, i + 1));
            continue;
        }
        if (f.side != null) f.zeros = false;
        if (f.kind == 's' or f.kind == 'r') f.side = f.side orelse .right;
        if (f.kind == 'b') return r.unknown("the form", s[i..at]);
        if (f.parts != null and std.mem.indexOfScalar(u8, "diuxXoc", f.kind) != null) return r.unknown("the form", s[i..at]);
        if (x == null) {
            const n: u32 = if (many) r.heads[v.list].len else 1;
            if (used >= n) return r.unknown("too few values for", s);
            x = if (many) r.values[r.heads[v.list].at + used] else v;
            used += 1;
        }
        try r.push(out, .{ .text = try shaped(r, x.?, &f) });
    }
    if (if (many) used < r.heads[v.list].len else used == 0 and v != .map and v != .list) return r.unknown("too many values for", s);
    try r.push(out, textValue(form, at, s.len));
    return joined(r, r.span(out), .{});
}
/// "text.format(values)".
fn formatted(r: *Room, form: Text, args: Args) Error!Value {
    const out = (try r.listOf(.{}, .list)).list;
    const s = r.str(form);
    var used: u32 = 0;
    var at: usize = 0;
    while (std.mem.indexOfAnyPos(u8, s, at, "{}")) |i| {
        try r.push(out, textValue(form, at, i));
        if (i + 1 < s.len and s[i + 1] == s[i]) {
            try r.push(out, textValue(form, i, i + 1));
            at = i + 2;
            continue;
        }
        const end = std.mem.indexOfAnyPos(u8, s, i + 1, "{}") orelse s.len;
        if (s[i] == '}' or end == s.len or s[end] == '{') return r.unknown("a form that is not closed or that is nested:", s[i..]);
        const field = s[i + 1 .. end];
        at = end + 1;
        const colon = std.mem.indexOfScalar(u8, field, ':') orelse field.len;
        const bang = std.mem.indexOfScalar(u8, field[0..colon], '!') orelse colon;
        // The name, then "[c]".
        var k = std.mem.indexOfAny(u8, field[0..bang], ".[") orelse bang;
        const word = field[0..k];
        var x: Value = if (word.len == 0 or std.ascii.isDigit(word[0])) blk: {
            const n = if (word.len == 0) used else std.fmt.parseInt(u32, word, 10) catch return r.unknown("the form", field);
            used += 1;
            if (n >= args.n) return r.unknown("too few values for", s);
            break :blk r.values[args.at + n];
        } else for (r.names[args.named_at..][0..args.named_n]) |y| {
            if (std.mem.eql(u8, y.name, word)) break y.value;
        } else return r.unknown("nothing given for", word);
        while (k < bang) {
            // (".b" is an attribute of Python's, which none of these has)
            if (field[k] != '[') return r.unknown("the form", field);
            const stop = std.mem.indexOfScalarPos(u8, field[0..bang], k, ']') orelse return r.unknown("the form", field);
            const inner = field[k + 1 .. stop];
            const from = i + 1 + k + 1;
            const n = std.fmt.parseInt(i64, inner, 10) catch null;
            x = try part(r, x, if (n != null) .{ .int = n.? } else textValue(form, from, from + inner.len));
            k = stop + 1;
        }
        if (bang < colon) {
            const how = field[bang + 1 .. colon];
            if (std.mem.eql(u8, how, "r")) {
                var t = r.fresh();
                try repr(r, &t, x, 0);
                x = .{ .text = t };
            } else if (std.mem.eql(u8, how, "s")) x = .{ .text = try textOf(r, x) } else return r.unknown("the form", field);
        }
        var f: Field = .{};
        var rule = field[@min(colon + 1, field.len)..];
        const first: usize = if (rule.len == 0) 0 else jinja.signLen(rule);
        const sides = "<>^=";
        const which = [_]Side{ .left, .right, .halves, .behind_sign };
        if (rule.len > first) if (std.mem.indexOfScalar(u8, sides, rule[first])) |n| {
            f.fill = try r.put(rule[0..first], 0);
            f.side = which[n];
            rule = rule[first + 1 ..];
        };
        if (f.side == null and rule.len > 0) if (std.mem.indexOfScalar(u8, sides, rule[0])) |n| {
            f.side = which[n];
            rule = rule[1..];
        };
        if (rule.len > 0 and std.mem.indexOfScalar(u8, "+- ", rule[0]) != null) {
            f.sign = rule[0];
            rule = rule[1..];
        }
        if (rule.len > 0 and rule[0] == '#') {
            f.marked = true;
            rule = rule[1..];
        }
        if (rule.len > 0 and rule[0] == '0') f.zeros = f.side == null;
        var n = std.mem.indexOfNone(u8, rule, "0123456789") orelse rule.len;
        if (n > 0) f.width = std.fmt.parseInt(u16, rule[0..n], 10) catch return error.TextTooLong;
        rule = rule[n..];
        if (rule.len > 0 and (rule[0] == ',' or rule[0] == '_')) {
            f.commas = rule[0];
            rule = rule[1..];
        }
        if (rule.len > 1 and rule[0] == '.') {
            n = std.mem.indexOfNonePos(u8, rule, 1, "0123456789") orelse rule.len;
            f.parts = std.fmt.parseInt(u16, rule[1..n], 10) catch return r.unknown("the form", field);
            rule = rule[n..];
        }
        if (rule.len > 1) return r.unknown("the form", field);
        if (rule.len == 1) f.kind = rule[0];
        if (f.kind == 'r' or f.kind == 'i' or f.kind == 'u') return r.unknown("the form", field);
        if (f.commas != 0 and f.zeros) return r.unknown("the form", field);
        if (f.kind == 's' and x != .text) return r.unknown("the form", field);
        if (f.parts != null and f.kind != 0 and std.mem.indexOfScalar(u8, "dxXobc", f.kind) != null) return r.unknown("the form", field);
        try r.push(out, .{ .text = try shaped(r, x, &f) });
    }
    try r.push(out, textValue(form, at, s.len));
    return joined(r, r.span(out), .{});
}

// ── Methods ─────────────────────────────────────────────────────────────────

pub fn method(r: *Room, of: Value, name: []const u8, args: Args) Error!Value {
    return switch (of) {
        .text => |t| textMethod(r, t, name, args),
        .list => |l| listMethod(r, l, name, args),
        .map => |m| mapMethod(r, m, name, args),
        .wheel => |w| {
            const h = &r.heads[w];
            _ = try bind(r, args, &.{});
            const now = r.values[h.at + h.cap];
            h.cap = if (name[0] == 'r') 0 else (h.cap + 1) % h.len;
            return if (name[0] == 'r') .none else now;
        },
        else => r.unknown("the method", name),
    };
}
fn textMethod(r: *Room, t: Text, name: []const u8, args: Args) Error!Value {
    const Name = enum { capitalize, casefold, center, count, endswith, expandtabs, find, format, index, isalnum, isalpha, isascii, isdecimal, isdigit, isidentifier, islower, isnumeric, isprintable, isspace, isupper, join, ljust, lower, lstrip, partition, removeprefix, removesuffix, replace, rfind, rindex, rjust, rpartition, rsplit, rstrip, split, splitlines, startswith, strip, swapcase, title, upper, zfill };
    const what = std.meta.stringToEnum(Name, name) orelse return r.unknown("the method", name);
    const s = r.str(t);
    switch (what) {
        .strip, .lstrip, .rstrip => {
            const a = try bind(r, args, &.{"chars"});
            return .{ .text = strip(r, t, if (given(a[0])) r.str(try wordOf(r, a[0], "signs")) else null, what != .rstrip, what != .lstrip) };
        },
        .upper, .lower, .capitalize, .title, .swapcase => {
            _ = try bind(r, args, &.{});
            return .{ .text = try cased(r, t, switch (what) {
                .upper => .upper,
                .lower => .lower,
                .capitalize => .title,
                .title => .words,
                else => .swap,
            }) };
        },
        .casefold, .expandtabs => return r.unknown("the method", name),
        .isalnum, .isalpha, .isascii, .isdecimal, .isdigit, .isidentifier, .islower, .isnumeric, .isprintable, .isspace, .isupper => {
            _ = try bind(r, args, &.{});
            return .{ .yes = all(s, std.meta.stringToEnum(Of, name[2..]).?) };
        },
        .startswith, .endswith, .find, .rfind, .index, .rindex, .count => {
            const a = try bind(r, args, &.{ "sub", "start", "end" });
            const v = a[0] orelse return r.unknown("an empty", name);
            const within = if (a[1] == null) t else (try r.cut(.{ .text = t }, a[1].?, a[2] orelse .none, 1)).text;
            const some = r.str(within);
            if (what == .startswith or what == .endswith) {
                if (v != .list) {
                    const x = r.str(try wordOf(r, v, name));
                    return .{ .yes = if (what == .startswith) std.mem.startsWith(u8, some, x) else std.mem.endsWith(u8, some, x) };
                }
                const list = r.span(v.list);
                for (0..list.len) |i| {
                    const x = r.str(try wordOf(r, r.values[list.at + i], name));
                    if (if (what == .startswith) std.mem.startsWith(u8, some, x) else std.mem.endsWith(u8, some, x)) return .{ .yes = true };
                }
                return .{ .yes = false };
            }
            const x = r.str(try wordOf(r, v, name));
            if (what == .count) return .{ .int = @intCast(if (x.len == 0) jinja.points(some) + 1 else std.mem.count(u8, some, x)) };
            const i = (if (what == .find or what == .index) std.mem.indexOf(u8, some, x) else std.mem.lastIndexOf(u8, some, x)) orelse
                return if (what == .find or what == .rfind) .{ .int = -1 } else r.unknown("the place of something that is not there:", x);
            const before = if (within.len == 0) 0 else within.at - t.at;
            return .{ .int = @intCast(jinja.points(s[0 .. before + i])) };
        },
        .replace => {
            const a = try bind(r, args, &.{ "old", "new", "count" });
            return replaced(r, t, try wordOf(r, a[0], name), try wordOf(r, a[1], name), try whole(r, a[2], -1));
        },
        .split, .rsplit => {
            const a = try bind(r, args, &.{ "sep", "maxsplit" });
            return split(r, t, if (given(a[0])) try wordOf(r, a[0], name) else null, try whole(r, a[1], -1), what == .rsplit);
        },
        .splitlines => {
            const a = try bind(r, args, &.{"keepends"});
            return lines(r, t, yes(r, a[0]));
        },
        .partition, .rpartition => {
            const a = try bind(r, args, &.{"sep"});
            const by = try wordOf(r, a[0], name);
            if (by.len == 0) return r.unknown("splitting by", "nothing");
            const i = if (what == .partition) std.mem.indexOf(u8, s, r.str(by)) else std.mem.lastIndexOf(u8, s, r.str(by));
            const three = try r.take(3);
            const empty: Value = .{ .text = .{} };
            const parts: [3]Value = if (i) |k| .{ textValue(t, 0, k), .{ .text = by }, textValue(t, k + by.len, s.len) } else if (what == .partition) .{ .{ .text = t }, empty, empty } else .{ empty, empty, .{ .text = t } };
            r.values[three.at..][0..3].* = parts;
            return r.listOf(three, .tuple);
        },
        .removeprefix, .removesuffix => {
            const a = try bind(r, args, &.{"text"});
            const x = r.str(try wordOf(r, a[0], name));
            if (what == .removeprefix) return if (std.mem.startsWith(u8, s, x)) textValue(t, x.len, s.len) else .{ .text = t };
            return if (std.mem.endsWith(u8, s, x)) textValue(t, 0, s.len - x.len) else .{ .text = t };
        },
        .center, .ljust, .rjust => {
            const a = try bind(r, args, &.{ "width", "fillchar" });
            const with = if (a[1]) |x| try wordOf(r, x, name) else try r.put(" ", 0);
            return laid(r, t, try size(r, a[0], 0), if (what == .center) .middle else if (what == .ljust) .left else .right, with);
        },
        .zfill => {
            const a = try bind(r, args, &.{"width"});
            return laid(r, t, try size(r, a[0], 0), .behind_sign, try r.put("0", 0));
        },
        .join => {
            const a = try bind(r, args, &.{"iterable"});
            const list = try r.items(a[0] orelse .undefined);
            for (0..list.len) |i| if (r.values[list.at + i] != .text) return r.unknown("joining", @tagName(r.values[list.at + i]));
            return joined(r, list, t);
        },
        .format => return formatted(r, t, args),
    }
}
fn split(r: *Room, t: Text, by: ?Text, most: i64, back: bool) Error!Value {
    const s = r.str(t);
    const out = (try r.listOf(.{}, .list)).list;
    var n: i64 = 0;
    var a: usize = 0;
    var b: usize = s.len;
    if (by) |word| {
        const w = r.str(word);
        if (w.len == 0) return r.unknown("splitting by", "nothing");
        while (n != most) : (n += 1) {
            const i = (if (back) std.mem.lastIndexOf(u8, s[0..b], w) else std.mem.indexOfPos(u8, s, a, w)) orelse break;
            try r.push(out, if (back) textValue(t, i + w.len, b) else textValue(t, a, i));
            if (back) b = i else a = i + w.len;
        }
        try r.push(out, textValue(t, a, b));
    } else {
        // By spaces of any number; none are left at the ends.
        while (true) : (n += 1) {
            const left = strip(r, piece(t, a, b), null, !back, back);
            a = left.at - t.at;
            b = a + left.len;
            if (left.len == 0) break;
            if (n == most) {
                try r.push(out, .{ .text = left });
                break;
            }
            var end = if (back) b else a;
            while (if (back) end > a else end < b) {
                if (back) {
                    var one = end - 1;
                    while (one > a and s[one] & 0xc0 == 0x80) one -= 1;
                    if (blank(letter(s[one..end]))) break;
                    end = one;
                } else {
                    const len = jinja.signLen(s[end..b]);
                    if (blank(letter(s[end..][0..len]))) break;
                    end += len;
                }
            }
            try r.push(out, if (back) textValue(t, end, b) else textValue(t, a, end));
            if (back) b = end else a = end;
        }
    }
    if (back) std.mem.reverse(Value, r.values[r.span(out).at..][0..r.span(out).len]);
    return .{ .list = out };
}
fn listMethod(r: *Room, l: u32, name: []const u8, args: Args) Error!Value {
    const Name = enum { append, clear, copy, count, extend, index, insert, pop, remove, reverse, sort };
    const what = std.meta.stringToEnum(Name, name) orelse return r.unknown("the method", name);
    const s = r.span(l);
    switch (what) {
        .append => {
            const a = try bind(r, args, &.{"object"});
            try r.push(l, a[0] orelse return r.unknown("nothing given for", name));
        },
        .extend => {
            const a = try bind(r, args, &.{"iterable"});
            const more = try r.items(a[0] orelse return r.unknown("nothing given for", name));
            for (0..more.len) |i| try r.push(l, r.values[more.at + i]);
        },
        .insert => {
            const a = try bind(r, args, &.{ "index", "object" });
            const v = a[1] orelse return r.unknown("nothing given for", name);
            const i = try whole(r, a[0], 0);
            const at: usize = @intCast(std.math.clamp(if (i < 0) i + s.len else i, 0, @as(i64, s.len)));
            try r.push(l, v);
            const now = r.span(l);
            std.mem.copyBackwards(Value, r.values[now.at + at + 1 ..][0 .. s.len - at], r.values[now.at + at ..][0 .. s.len - at]);
            r.values[now.at + at] = v;
        },
        .pop => {
            const a = try bind(r, args, &.{"index"});
            const i = try whole(r, a[0], -1);
            const k = if (i < 0) i + s.len else i;
            if (k < 0 or k >= s.len) return r.unknown("taking out of a list what is", "not there");
            return removeAt(r, l, @intCast(k));
        },
        .remove, .index, .count => {
            const a = try bind(r, args, &.{"value"});
            const v = a[0] orelse return r.unknown("nothing given for", name);
            var n: i64 = 0;
            for (0..s.len) |i| {
                if (!r.same(r.values[s.at + i], v)) continue;
                n += 1;
                if (what == .index) return .{ .int = @intCast(i) };
                if (what == .remove) {
                    _ = removeAt(r, l, i);
                    return .none;
                }
            }
            return if (what == .count) .{ .int = n } else r.unknown("the place of something that is", "not there");
        },
        .clear => {
            _ = try bind(r, args, &.{});
            r.heads[l].len = 0;
        },
        .copy => {
            _ = try bind(r, args, &.{});
            return copy(r, s);
        },
        .reverse => {
            _ = try bind(r, args, &.{});
            std.mem.reverse(Value, r.values[s.at..][0..s.len]);
        },
        .sort => {
            const a = try bind(r, args, &.{"reverse"});
            const new = (try sorted(r, s, null, true, yes(r, a[0]), null))[0];
            @memcpy(r.values[s.at..][0..s.len], r.values[new.at..][0..s.len]);
        },
    }
    return .none;
}
/// Takes one value out of a list.
fn removeAt(r: *Room, l: u32, i: usize) Value {
    const s = r.span(l);
    const v = r.values[s.at + i];
    std.mem.copyForwards(Value, r.values[s.at + i ..][0 .. s.len - i - 1], r.values[s.at + i + 1 ..][0 .. s.len - i - 1]);
    r.heads[l].len -= 1;
    return v;
}
fn mapMethod(r: *Room, m: u32, name: []const u8, args: Args) Error!Value {
    const Name = enum { clear, copy, get, items, keys, pop, popitem, setdefault, update, values };
    const what = std.meta.stringToEnum(Name, name) orelse return r.unknown("the method", name);
    switch (what) {
        .items => {
            _ = try bind(r, args, &.{});
            return pairs(r, m);
        },
        .keys, .values => {
            _ = try bind(r, args, &.{});
            const n = r.pairsOf(m).len;
            const s = try r.take(n);
            for (r.pairsOf(m), 0..) |p, i| r.values[s.at + i] = if (what == .keys) p.key else p.value;
            return r.listOf(s, .list);
        },
        .get, .setdefault, .pop => {
            const a = try bind(r, args, &.{ "key", "default" });
            const key = a[0] orelse return r.unknown("nothing given for", name);
            if (r.lookUp(m, key)) |p| {
                const v = p.value;
                if (what == .pop) drop(r, m, p);
                return v;
            }
            if (what == .pop and a[1] == null) return r.unknown("taking out of a map what is", "not there");
            const v = a[1] orelse .none;
            if (what == .setdefault) try r.keep(m, key, v);
            return v;
        },
        .popitem => {
            _ = try bind(r, args, &.{});
            const n = r.pairsOf(m).len;
            if (n == 0) return r.unknown("taking out of a map what is", "not there");
            const p = r.pairsOf(m)[n - 1];
            r.heads[m].len -= 1;
            const two = try r.take(2);
            r.values[two.at] = p.key;
            r.values[two.at + 1] = p.value;
            return r.listOf(two, .tuple);
        },
        .update => {
            try mix(r, m, args);
            return .none;
        },
        .clear => {
            _ = try bind(r, args, &.{});
            r.heads[m].len = 0;
            return .none;
        },
        .copy => {
            _ = try bind(r, args, &.{});
            const new = try r.newMap(r.pairsOf(m).len);
            for (0..r.pairsOf(m).len) |i| try r.keep(new, r.pairsOf(m)[i].key, r.pairsOf(m)[i].value);
            return .{ .map = new };
        },
    }
}
fn drop(r: *Room, m: u32, p: *jinja.Pair) void {
    const held = r.pairsOf(m);
    const i = (@intFromPtr(p) - @intFromPtr(held.ptr)) / @sizeOf(jinja.Pair);
    std.mem.copyForwards(jinja.Pair, held[i .. held.len - 1], held[i + 1 ..]);
    r.heads[m].len -= 1;
}
/// What `dict` and `update` take: a map or pairs, and names.
fn mix(r: *Room, m: u32, args: Args) Error!void {
    if (args.n > 1) return r.unknown("more values than", "one map");
    if (args.n == 1) {
        const v = r.values[args.at];
        if (v == .map or v == .space) {
            const from = if (v == .map) v.map else v.space;
            for (0..r.pairsOf(from).len) |i| try r.keep(m, r.pairsOf(from)[i].key, r.pairsOf(from)[i].value);
        } else {
            const s = try r.items(v);
            for (0..s.len) |i| {
                const two = try r.items(r.values[s.at + i]);
                if (two.len != 2) return r.unknown("a map out of", "values that are no pairs");
                try r.keep(m, r.values[two.at], r.values[two.at + 1]);
            }
        }
    }
    for (args.named_at..args.named_at + args.named_n) |i| try r.keep(m, .{ .text = try r.put(r.names[i].name, 0) }, r.names[i].value);
}

// ── Functions ───────────────────────────────────────────────────────────────

pub fn function(r: *Room, k: jinja.Function, args: Args) Error!Value {
    switch (k) {
        .raise_exception => {
            const a = try bind(r, args, &.{"message"});
            const said = try textOf(r, a[0] orelse .undefined);
            return r.fail(error.TemplateRefused, r.str(said), "");
        },
        .namespace, .dict => {
            const m = try r.newMap(args.named_n);
            try mix(r, m, args);
            return if (k == .dict) .{ .map = m } else .{ .space = m };
        },
        .range => {
            const a = try bind(r, args, &.{ "start", "stop", "step" });
            const one = try r.number(a[0] orelse .undefined);
            const step = try whole(r, a[2], 1);
            const start = if (a[1] == null) 0 else one;
            const end = if (a[1]) |v| try r.number(v) else one;
            if (step == 0 or step == std.math.minInt(i64)) return r.unknown("a range with step", "0");
            const far = if (step > 0) end -| start else start -| end;
            const stride: i64 = if (step > 0) step else -step;
            const n: usize = if (far <= 0) 0 else @intCast(@divFloor(far - 1, stride) + 1);
            const s = try r.take(n);
            for (0..s.len) |i| r.values[s.at + i] = .{ .int = start + step * @as(i64, @intCast(i)) };
            return r.listOf(s, .list);
        },
        .strftime_now => {
            const a = try bind(r, args, &.{"format"});
            const form = r.str(try wordOf(r, a[0], "a form for the date"));
            const now = r.now orelse today() orelse return r.unknown("the date", "on this system");
            var b: [512]u8 = undefined;
            return .{ .text = try r.put(dateAs(form, &now, &b) orelse return r.unknown("the date in the form", form), 0) };
        },
        .cycler => {
            if (args.n == 0 or args.named_n > 0) return r.unknown("nothing given for", "cycler");
            return wheel(r, .{ .at = args.at, .len = args.n }, .cycler);
        },
        .joiner => {
            const a = try bind(r, args, &.{"sep"});
            const s = try r.take(1);
            r.values[s.at] = a[0] orelse .{ .text = try r.put(", ", 0) };
            return wheel(r, s, .joiner);
        },
        .method => return r.unknown("calling a method that was", "kept"),
    }
}
/// `cap` of such a head is where it stands: nothing is added to it.
fn wheel(r: *Room, s: Span, sort: jinja.Head.Sort) Error!Value {
    const made = (try r.listOf(s, sort)).list;
    r.heads[made].cap = 0;
    return .{ .wheel = made };
}
/// What day and hour it is here.
fn today() ?jinja.Now {
    if (comptime builtin.os.tag == .macos) {
        // struct tm of time.h
        const Parts = extern struct { second: c_int, minute: c_int, hour: c_int, day: c_int, month: c_int, year: c_int, weekday: c_int, day_of_year: c_int, summer: c_int, offset: c_long, zone: ?[*:0]const u8 };
        const C = struct {
            extern "c" fn localtime_r(*const std.c.time_t, *Parts) ?*Parts;
        };
        var s: std.c.timespec = undefined;
        var p: Parts = undefined;
        if (std.c.clock_gettime(.REALTIME, &s) != 0 or C.localtime_r(&s.sec, &p) == null) return null;
        return .{
            .year = @intCast(p.year + 1900),
            .month = @intCast(p.month + 1),
            .weekday = @intCast(p.weekday),
            .day = @intCast(p.day),
            .hour = @intCast(p.hour),
            .minute = @intCast(p.minute),
            .second = @intCast(p.second),
            .thousandths = @intCast(@divTrunc(s.nsec, std.time.ns_per_ms)),
        };
    }
    if (builtin.os.tag != .windows) return null;
    var now: jinja.Now = undefined;
    GetLocalTime(&now);
    return now;
}
extern "kernel32" fn GetLocalTime(*jinja.Now) callconv(.winapi) void;

/// As `strftime` writes it in the "C" locale; null for what is not known.
pub fn dateAs(form: []const u8, now: *const jinja.Now, to: []u8) ?[]const u8 {
    const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
    const days = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    if (now.month < 1 or now.month > 12 or now.weekday > 6 or now.day < 1) return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < form.len) : (i += 1) {
        var b: [40]u8 = undefined;
        const some: []const u8 = if (form[i] != '%') form[i..][0..1] else blk: {
            i += 1;
            // "%-d" leaves out the zero in front.
            const bare = i < form.len and form[i] == '-';
            i += @intFromBool(bare);
            if (i >= form.len) return null;
            const whole_form: []const u8 = switch (form[i]) {
                'c' => "%a %b %e %H:%M:%S %Y",
                'x', 'D' => "%m/%d/%y",
                'X', 'T' => "%H:%M:%S",
                'R' => "%H:%M",
                'F' => "%Y-%m-%d",
                else => "",
            };
            if (whole_form.len > 0) break :blk dateAs(whole_form, now, &b) orelse return null;
            const number: u32 = switch (form[i]) {
                'B' => break :blk months[now.month - 1],
                'b', 'h' => break :blk months[now.month - 1][0..3],
                'A' => break :blk days[now.weekday],
                'a' => break :blk days[now.weekday][0..3],
                'Y' => break :blk std.fmt.bufPrint(&b, "{d}", .{now.year}) catch return null,
                'p' => break :blk if (now.hour < 12) "AM" else "PM",
                'n' => break :blk "\n",
                't' => break :blk "\t",
                '%' => break :blk "%",
                'e' => break :blk std.fmt.bufPrint(&b, "{d: >2}", .{now.day}) catch return null,
                'w' => break :blk std.fmt.bufPrint(&b, "{d}", .{now.weekday}) catch return null,
                'j' => break :blk (if (bare) std.fmt.bufPrint(&b, "{d}", .{dayOfYear(now)}) else std.fmt.bufPrint(&b, "{d:0>3}", .{dayOfYear(now)})) catch return null,
                'd' => now.day,
                'm' => now.month,
                'y' => now.year % 100,
                'H' => now.hour,
                'I' => (@as(u32, now.hour) + 11) % 12 + 1,
                'M' => now.minute,
                'S' => now.second,
                else => return null,
            };
            break :blk (if (bare) std.fmt.bufPrint(&b, "{d}", .{number}) else std.fmt.bufPrint(&b, "{d:0>2}", .{number})) catch return null;
        };
        if (some.len > to.len - n) return null;
        @memcpy(to[n..][0..some.len], some);
        n += some.len;
    }
    return to[0..n];
}
fn dayOfYear(now: *const jinja.Now) u32 {
    const before = [_]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    const leap = now.year % 4 == 0 and (now.year % 100 != 0 or now.year % 400 == 0);
    return before[now.month - 1] + now.day + @intFromBool(leap and now.month > 2);
}

// ── Tests ("x is y") ────────────────────────────────────────────────────────

const Check = enum { boolean, callable, defined, divisibleby, eq, equalto, @"==", escaped, even, false, filter, float, ge, @">=", gt, greaterthan, @">", in, integer, iterable, le, @"<=", lower, lt, lessthan, @"<", mapping, ne, @"!=", none, number, odd, sameas, sequence, string, @"test", true, undefined, upper };

pub fn checks(r: *Room, name: []const u8, v: Value, args: Args) Error!bool {
    const what = std.meta.stringToEnum(Check, name) orelse return r.unknown("the test", name);
    switch (what) {
        .divisibleby, .eq, .equalto, .@"==", .ge, .@">=", .gt, .greaterthan, .@">", .in, .le, .@"<=", .lt, .lessthan, .@"<", .ne, .@"!=", .sameas => {
            const a = if (what == .divisibleby) try bind(r, args, &.{"num"}) else try bind(r, args, &.{"other"});
            const with = a[0] orelse return r.unknown("nothing given for", name);
            return switch (what) {
                .divisibleby => blk: {
                    const n = try r.number(with);
                    if (n == 0) return r.unknown("dividing by", "0");
                    break :blk n == -1 or @rem(try r.number(v), n) == 0;
                },
                .eq, .equalto, .@"==" => r.same(v, with),
                .ne, .@"!=" => !r.same(v, with),
                .sameas => std.meta.activeTag(v) == std.meta.activeTag(with) and switch (v) {
                    .list => |l| l == with.list,
                    .map => |m| m == with.map,
                    else => r.same(v, with),
                },
                .in => try r.holds(with, v),
                .ge, .@">=" => try r.order(v, with) != .lt,
                .gt, .greaterthan, .@">" => try r.order(v, with) == .gt,
                .le, .@"<=" => try r.order(v, with) != .gt,
                else => try r.order(v, with) == .lt,
            };
        },
        else => {},
    }
    _ = try bind(r, args, &.{});
    return switch (what) {
        .defined => v != .undefined,
        .undefined => v == .undefined,
        .none => v == .none,
        .string => v == .text,
        .mapping => v == .map,
        // (Jinja counts what is not there as an empty row)
        .iterable, .sequence => v == .text or v == .list or v == .map or v == .undefined,
        .number => v == .int or v == .real or v == .yes,
        .integer => v == .int,
        .float => v == .real,
        .boolean => v == .yes,
        .true => v == .yes and v.yes,
        .false => v == .yes and !v.yes,
        .callable => v == .undefined or v == .macro or v == .function or (v == .wheel and r.heads[v.wheel].sort == .joiner) or v == .loop,
        .odd => @mod(try r.number(v), 2) == 1,
        .even => @mod(try r.number(v), 2) == 0,
        .escaped => false,
        .lower, .upper => all(r.str(try textOf(r, v)), if (what == .lower) .lower else .upper),
        .filter => v == .text and std.meta.stringToEnum(Filter, r.str(v.text)) != null,
        .@"test" => v == .text and std.meta.stringToEnum(Check, r.str(v.text)) != null,
        else => unreachable,
    };
}
