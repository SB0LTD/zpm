//! Runs a model's own chat template: the part of the Jinja language that
//! chat templates use, with the settings Hugging Face gives it (blocks take
//! their line with them). What it does not know is an error that names it,
//! never a guess.
//!
//! Every byte of text carries a mark: 0 for the template's own, or the mark
//! its message was given with. Marks follow through slices, strips and joins,
//! so the caller knows which part of the result is whose words.
//!
//! No I/O, no allocator: a `Room` is the caller's.
const std = @import("std");

pub const Error = error{ TemplateTooLong, TemplateBroken, TemplateUnsupported, TemplateRefused, TextTooLong };

pub const Text = struct { at: u32 = 0, len: u32 = 0 };
const Span = struct { at: u32 = 0, len: u32 = 0 };
const Function = enum { raise_exception, namespace, range, dict, method };
pub const Value = union(enum) {
    undefined,
    none,
    yes: bool,
    int: i64,
    real: f64,
    text: Text,
    list: Span,
    map: Span,
    space: u32,
    macro: u32,
    loop: u32,
    function: Function,
};
const Pair = struct { key: Text, value: Value };
const Var = struct { name: []const u8, value: Value };
const Loop = struct { i: u32, items: Span };

const Kind = enum {
    // Statements.
    words,
    say,
    branch,
    each,
    set,
    set_block,
    macro,
    leave,
    again,
    group,
    // Expressions.
    text,
    int,
    real,
    yes,
    no,
    none,
    name,
    attribute,
    index,
    slice,
    call,
    filter,
    @"test",
    not,
    minus,
    plus,
    less,
    times,
    over,
    whole_over,
    rest,
    join,
    @"and",
    @"or",
    equal,
    unequal,
    below,
    above,
    most,
    least,
    in,
    not_in,
    choose,
    list,
    map,
    named,
};
const Node = struct {
    kind: Kind,
    text: []const u8 = "",
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
    d: u32 = 0,
    next: u32 = 0,
};

pub const Message = struct {
    role: []const u8,
    content: []const u8,
    /// Not 0; put on every byte of the content.
    mark: u8 = 1,
};
pub const Input = struct {
    messages: []const Message,
    /// Ends with the words that start an answer.
    ask: bool = false,
    bos: []const u8 = "",
    eos: []const u8 = "",
};

/// A template taken apart, once; it may be run by several threads, each
/// with a Room of its own.
pub const Template = struct {
    nodes: [12000]Node = undefined,
    count: u32 = 1,
    first: u32 = 0,
    /// Texts with escapes resolved.
    strings: [32 << 10]u8 = undefined,
    strings_len: usize = 0,
    /// What stopped it, for the message.
    trouble: [160]u8 = undefined,
    trouble_len: usize = 0,

    /// `source` stays in place as long as the template.
    pub fn read(t: *Template, source: []const u8) Error!void {
        t.count = 1;
        t.strings_len = 0;
        t.trouble_len = 0;
        var src = source;
        if (std.mem.endsWith(u8, src, "\n")) src = src[0 .. src.len - 1];
        var p = Parser{ .t = t, .src = src };
        t.first = try p.body(&.{});
        if (p.ended.len > 0) return p.bad("a block that was not opened");
    }
    pub fn problem(t: *const Template) []const u8 {
        return t.trouble[0..t.trouble_len];
    }
    fn say(t: *Template, what: []const u8, around: []const u8) void {
        const out = std.fmt.bufPrint(&t.trouble, "{s} near \"{s}\"", .{ what[0..@min(what.len, 80)], around[0..@min(around.len, 40)] }) catch return;
        for (out) |*c| if (c.* < 32 or c.* >= 127) {
            c.* = ' ';
        };
        t.trouble_len = out.len;
    }
};

// ── Taking it apart ─────────────────────────────────────────────────────────

const Parser = struct {
    t: *Template,
    src: []const u8,
    at: usize = 0,
    depth: u32 = 0,
    /// The word that ended the last body.
    ended: []const u8 = "",
    /// The last tag asked to strip what follows.
    strip: bool = false,

    fn bad(p: *Parser, what: []const u8) Error {
        p.t.say(what, p.src[@min(p.at -| 10, p.src.len)..]);
        return error.TemplateBroken;
    }
    fn unknown(p: *Parser, what: []const u8) Error {
        p.t.say(what, p.src[@min(p.at -| 10, p.src.len)..]);
        return error.TemplateUnsupported;
    }
    fn node(p: *Parser, n: Node) Error!u32 {
        if (p.t.count == p.t.nodes.len) return error.TemplateTooLong;
        p.t.nodes[p.t.count] = n;
        p.t.count += 1;
        return p.t.count - 1;
    }

    /// Statements up to one of `ends`, whose tag is left open after its word.
    fn body(p: *Parser, ends: []const []const u8) Error!u32 {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 60) return p.unknown("blocks this deep");
        var first: u32 = 0;
        var last: u32 = 0;
        while (true) {
            var made: u32 = 0;
            const start = p.at;
            const open = p.nextTag() orelse p.src.len;
            var words = p.src[start..open];
            if (p.strip) words = std.mem.trimStart(u8, words, " \t\r\n");
            p.strip = false;
            const kind: u8 = if (open < p.src.len) p.src[open + 1] else 0;
            const mark: u8 = if (open + 2 < p.src.len) p.src[open + 2] else 0;
            if (mark == '-') {
                words = std.mem.trimEnd(u8, words, " \t\r\n");
            } else if ((kind == '%' or kind == '#') and mark != '+') {
                // A block alone on its line takes the spaces before it.
                const bare = std.mem.trimEnd(u8, words, " \t");
                if ((bare.len == 0 and (start == 0 or p.src[start - 1] == '\n')) or std.mem.endsWith(u8, bare, "\n")) words = bare;
            }
            if (words.len > 0) try p.append(&first, &last, try p.node(.{ .kind = .words, .text = words }));
            if (open == p.src.len) {
                p.at = open;
                p.ended = "";
                if (ends.len > 0) return p.bad("a block without an end");
                return first;
            }
            p.at = open + 2 + @as(usize, @intFromBool(mark == '-' or mark == '+'));
            if (kind == '#') {
                const end = std.mem.indexOfPos(u8, p.src, p.at, "#}") orelse return p.bad("a comment without an end");
                p.at = end + 2;
                p.strip = end > open + 2 and p.src[end - 1] == '-';
                if (!p.strip) p.line();
                continue;
            }
            if (kind == '{') {
                made = try p.node(.{ .kind = .say, .a = try p.expression() });
                try p.close("}}");
                try p.append(&first, &last, made);
                continue;
            }
            const verb = p.word() orelse return p.bad("a block without a name");
            for (ends) |e| if (std.mem.eql(u8, verb, e)) {
                p.ended = verb;
                return first;
            };
            made = try p.statement(verb);
            if (made != 0) try p.append(&first, &last, made);
        }
    }
    fn append(p: *Parser, first: *u32, last: *u32, n: u32) Error!void {
        if (first.* == 0) first.* = n else p.t.nodes[last.*].next = n;
        last.* = n;
    }
    fn nextTag(p: *Parser) ?usize {
        var i = p.at;
        while (std.mem.indexOfScalarPos(u8, p.src, i, '{')) |k| : (i = k + 1) {
            if (k + 1 < p.src.len) switch (p.src[k + 1]) {
                '{', '%', '#' => return k,
                else => {},
            };
        }
        return null;
    }
    /// A block takes the line end after it.
    fn line(p: *Parser) void {
        if (std.mem.startsWith(u8, p.src[p.at..], "\r\n")) p.at += 2 else if (std.mem.startsWith(u8, p.src[p.at..], "\n")) p.at += 1;
    }
    fn close(p: *Parser, comptime end: []const u8) Error!void {
        p.space();
        const rest = p.src[p.at..];
        if (std.mem.startsWith(u8, rest, "-" ++ end)) {
            p.at += 3;
            p.strip = true;
        } else if (std.mem.startsWith(u8, rest, end)) {
            p.at += 2;
            if (end[0] == '%') p.line();
        } else if (std.mem.startsWith(u8, rest, "+" ++ end)) {
            p.at += 3;
        } else return p.unknown("something the reader does not know");
    }

    fn statement(p: *Parser, w: []const u8) Error!u32 {
        const is = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        if (is(w, "if")) {
            const cond = try p.expression();
            try p.close("%}");
            const yes = try p.body(&.{ "elif", "else", "endif" });
            const me = try p.node(.{ .kind = .branch, .a = cond, .b = yes });
            if (is(p.ended, "elif")) {
                p.t.nodes[me].c = try p.statement("if");
                return me;
            }
            if (is(p.ended, "else")) {
                try p.close("%}");
                p.t.nodes[me].c = try p.body(&.{"endif"});
            }
            try p.close("%}");
            return me;
        }
        if (is(w, "for")) {
            const names = try p.targets();
            if (!p.takeWord("in")) return p.bad("a loop without \"in\"");
            const items = try p.either();
            const filter = if (p.takeWord("if")) try p.expression() else 0;
            if (p.takeWord("recursive")) return p.unknown("a loop that calls itself");
            try p.close("%}");
            const inside = try p.body(&.{ "endfor", "else" });
            var other: u32 = 0;
            if (is(p.ended, "else")) {
                try p.close("%}");
                other = try p.body(&.{"endfor"});
            }
            try p.close("%}");
            const more = try p.node(.{ .kind = .group, .a = other, .b = names });
            return p.node(.{ .kind = .each, .a = items, .b = inside, .c = filter, .d = more });
        }
        if (is(w, "set")) {
            const target = try p.targets();
            if (p.take("=")) {
                const v = try p.expression();
                var all = v;
                if (p.take(",")) {
                    all = try p.node(.{ .kind = .list, .a = v });
                    p.t.nodes[v].next = try p.expression();
                }
                try p.close("%}");
                return p.node(.{ .kind = .set, .a = target, .b = all });
            }
            try p.close("%}");
            const inside = try p.body(&.{"endset"});
            try p.close("%}");
            return p.node(.{ .kind = .set_block, .a = target, .b = inside });
        }
        if (is(w, "macro")) {
            const name = p.word() orelse return p.bad("a macro without a name");
            if (!p.take("(")) return p.bad("a macro without brackets");
            var first: u32 = 0;
            var last: u32 = 0;
            while (!p.take(")")) {
                const param = p.word() orelse return p.bad("a macro's names");
                const usual = if (p.take("=")) try p.expression() else 0;
                try p.append(&first, &last, try p.node(.{ .kind = .named, .text = param, .a = usual }));
                _ = p.take(",");
            }
            try p.close("%}");
            const inside = try p.body(&.{"endmacro"});
            _ = p.word();
            try p.close("%}");
            return p.node(.{ .kind = .macro, .text = name, .a = first, .b = inside });
        }
        if (is(w, "break") or is(w, "continue")) {
            try p.close("%}");
            return p.node(.{ .kind = if (is(w, "break")) .leave else .again });
        }
        if (is(w, "generation")) {
            // Only marks the answer, which we know by its bytes.
            try p.close("%}");
            const inside = try p.body(&.{"endgeneration"});
            try p.close("%}");
            return p.node(.{ .kind = .group, .a = inside });
        }
        return p.unknown("a block of an unknown kind");
    }
    /// Names on the left side: "a", "a, b" or "a.b".
    fn targets(p: *Parser) Error!u32 {
        var first: u32 = 0;
        var last: u32 = 0;
        const round = p.take("(");
        while (true) {
            const name = p.word() orelse return p.bad("a name");
            var n = try p.node(.{ .kind = .name, .text = name });
            if (p.take(".")) n = try p.node(.{ .kind = .attribute, .a = n, .text = p.word() orelse return p.bad("a name") });
            try p.append(&first, &last, n);
            if (!p.take(",")) break;
        }
        if (round and !p.take(")")) return p.bad("a bracket");
        return first;
    }

    // Words and signs.
    fn space(p: *Parser) void {
        while (p.at < p.src.len and std.ascii.isWhitespace(p.src[p.at])) p.at += 1;
    }
    fn peekWord(p: *Parser) ?[]const u8 {
        p.space();
        var end = p.at;
        while (end < p.src.len and (std.ascii.isAlphanumeric(p.src[end]) or p.src[end] == '_')) end += 1;
        if (end == p.at or std.ascii.isDigit(p.src[p.at])) return null;
        return p.src[p.at..end];
    }
    fn word(p: *Parser) ?[]const u8 {
        const w = p.peekWord() orelse return null;
        p.at += w.len;
        return w;
    }
    fn takeWord(p: *Parser, w: []const u8) bool {
        const have = p.peekWord() orelse return false;
        if (!std.mem.eql(u8, have, w)) return false;
        p.at += w.len;
        return true;
    }
    fn take(p: *Parser, s: []const u8) bool {
        p.space();
        if (!std.mem.startsWith(u8, p.src[p.at..], s)) return false;
        p.at += s.len;
        return true;
    }
    /// A sign that is not the start of a tag's end.
    fn sign(p: *Parser, s: []const u8) bool {
        p.space();
        const rest = p.src[p.at..];
        if (!std.mem.startsWith(u8, rest, s)) return false;
        const behind = rest[s.len..];
        if (std.mem.startsWith(u8, rest, "%}") or std.mem.startsWith(u8, rest, "-%}") or std.mem.startsWith(u8, rest, "-}}") or std.mem.startsWith(u8, rest, "+%}")) return false;
        if (s.len == 1 and (s[0] == '<' or s[0] == '>') and std.mem.startsWith(u8, behind, "=")) return false;
        p.at += s.len;
        return true;
    }

    fn expression(p: *Parser) Error!u32 {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 60) return p.unknown("an expression this deep");
        var v = try p.either();
        while (p.takeWord("if")) {
            const cond = try p.either();
            const other = if (p.takeWord("else")) try p.expression() else 0;
            v = try p.node(.{ .kind = .choose, .a = cond, .b = v, .c = other });
        }
        return v;
    }
    fn either(p: *Parser) Error!u32 {
        var v = try p.both();
        while (p.takeWord("or")) v = try p.node(.{ .kind = .@"or", .a = v, .b = try p.both() });
        return v;
    }
    fn both(p: *Parser) Error!u32 {
        var v = try p.negated();
        while (p.takeWord("and")) v = try p.node(.{ .kind = .@"and", .a = v, .b = try p.negated() });
        return v;
    }
    fn negated(p: *Parser) Error!u32 {
        if (p.takeWord("not")) return p.node(.{ .kind = .not, .a = try p.negated() });
        return p.compared();
    }
    fn compared(p: *Parser) Error!u32 {
        var v = try p.added();
        while (true) {
            const kind: Kind = if (p.sign("==")) .equal else if (p.sign("!=")) .unequal else if (p.sign("<=")) .most else if (p.sign(">=")) .least else if (p.sign("<")) .below else if (p.sign(">")) .above else if (p.takeWord("in")) .in else blk: {
                const mark = p.at;
                if (p.takeWord("not") and p.takeWord("in")) break :blk .not_in;
                p.at = mark;
                return v;
            };
            v = try p.node(.{ .kind = kind, .a = v, .b = try p.added() });
        }
    }
    fn added(p: *Parser) Error!u32 {
        var v = try p.joined();
        while (true) {
            const kind: Kind = if (p.sign("+")) .plus else if (p.sign("-")) .less else return v;
            v = try p.node(.{ .kind = kind, .a = v, .b = try p.joined() });
        }
    }
    fn joined(p: *Parser) Error!u32 {
        var v = try p.multiplied();
        while (p.sign("~")) v = try p.node(.{ .kind = .join, .a = v, .b = try p.multiplied() });
        return v;
    }
    fn multiplied(p: *Parser) Error!u32 {
        var v = try p.single();
        while (true) {
            if (p.sign("**")) return p.unknown("a power");
            const kind: Kind = if (p.sign("//")) .whole_over else if (p.sign("*")) .times else if (p.sign("/")) .over else if (p.sign("%")) .rest else return v;
            v = try p.node(.{ .kind = kind, .a = v, .b = try p.single() });
        }
    }
    fn single(p: *Parser) Error!u32 {
        if (p.sign("-")) return p.node(.{ .kind = .minus, .a = try p.single() });
        if (p.sign("+")) return p.single();
        var v = try p.after(try p.primary());
        while (true) {
            if (p.sign("|")) {
                const name = p.word() orelse return p.bad("a filter without a name");
                const args = if (p.take("(")) try p.arguments() else 0;
                v = try p.node(.{ .kind = .filter, .text = name, .a = v, .b = args });
            } else if (p.takeWord("is")) {
                const no = p.takeWord("not");
                const name = p.word() orelse return p.bad("a test without a name");
                var args: u32 = 0;
                if (p.take("(")) {
                    args = try p.arguments();
                } else if (p.starts()) args = try p.after(try p.primary());
                v = try p.node(.{ .kind = .@"test", .text = name, .a = v, .b = args });
                if (no) v = try p.node(.{ .kind = .not, .a = v });
            } else return v;
        }
    }
    /// Whether a value begins here, for a test's argument without brackets.
    fn starts(p: *Parser) bool {
        if (p.peekWord()) |w| {
            for ([_][]const u8{ "else", "or", "and", "is", "if", "in", "not" }) |x| if (std.mem.eql(u8, w, x)) return false;
            return true;
        }
        return p.at < p.src.len and (std.ascii.isDigit(p.src[p.at]) or std.mem.indexOfScalar(u8, "'\"[{", p.src[p.at]) != null);
    }
    fn after(p: *Parser, start: u32) Error!u32 {
        var v = start;
        while (true) {
            if (p.take(".")) {
                v = try p.node(.{ .kind = .attribute, .a = v, .text = p.word() orelse return p.bad("a name") });
            } else if (p.take("[")) {
                var parts: [3]u32 = @splat(0);
                var n: usize = 0;
                while (true) {
                    p.space();
                    if (p.at < p.src.len and p.src[p.at] != ':' and p.src[p.at] != ']') parts[n] = try p.expression();
                    if (!p.take(":")) break;
                    n += 1;
                    if (n == 3) return p.bad("a slice");
                }
                if (!p.take("]")) return p.bad("a bracket");
                v = if (n == 0) try p.node(.{ .kind = .index, .a = v, .b = parts[0] }) else try p.node(.{ .kind = .slice, .a = v, .b = parts[0], .c = parts[1], .d = parts[2] });
            } else if (p.take("(")) {
                v = try p.node(.{ .kind = .call, .a = v, .b = try p.arguments() });
            } else return v;
        }
    }
    fn arguments(p: *Parser) Error!u32 {
        var first: u32 = 0;
        var last: u32 = 0;
        while (!p.take(")")) {
            const mark = p.at;
            var n: u32 = 0;
            if (p.word()) |name| {
                p.space();
                if (std.mem.startsWith(u8, p.src[p.at..], "=") and !std.mem.startsWith(u8, p.src[p.at..], "==")) {
                    p.at += 1;
                    n = try p.node(.{ .kind = .named, .text = name, .a = try p.expression() });
                } else p.at = mark;
            }
            if (n == 0) n = try p.wrapped();
            try p.append(&first, &last, n);
            if (!p.take(",")) {
                if (!p.take(")")) return p.bad("a bracket");
                break;
            }
        }
        return first;
    }
    /// An expression as an item of a list: its `next` is free.
    fn wrapped(p: *Parser) Error!u32 {
        return p.node(.{ .kind = .group, .a = try p.expression() });
    }
    fn primary(p: *Parser) Error!u32 {
        p.space();
        if (p.at == p.src.len) return p.bad("a value");
        const c = p.src[p.at];
        if (c == '"' or c == '\'') {
            var s = try p.string();
            // Neighbours are one text.
            while (true) {
                p.space();
                if (p.at == p.src.len or (p.src[p.at] != '"' and p.src[p.at] != '\'')) return p.node(.{ .kind = .text, .text = s });
                const more = try p.string();
                // Both lie in `strings`, or are joined there.
                const t = p.t;
                if (s.len + more.len > t.strings.len - t.strings_len) return error.TemplateTooLong;
                const to = t.strings[t.strings_len..][0 .. s.len + more.len];
                @memcpy(to[0..s.len], s);
                @memcpy(to[s.len..], more);
                t.strings_len += to.len;
                s = to;
            }
        }
        if (std.ascii.isDigit(c)) {
            const start = p.at;
            while (p.at < p.src.len and (std.ascii.isDigit(p.src[p.at]) or p.src[p.at] == '_')) p.at += 1;
            if (p.at + 1 < p.src.len and p.src[p.at] == '.' and std.ascii.isDigit(p.src[p.at + 1])) {
                p.at += 1;
                while (p.at < p.src.len and std.ascii.isDigit(p.src[p.at])) p.at += 1;
                return p.node(.{ .kind = .real, .text = p.src[start..p.at] });
            }
            return p.node(.{ .kind = .int, .text = p.src[start..p.at] });
        }
        if (p.take("(")) {
            const v = try p.wrapped();
            if (p.take(",")) {
                var last = v;
                while (!p.take(")")) {
                    const n = try p.wrapped();
                    p.t.nodes[last].next = n;
                    last = n;
                    if (!p.take(",")) {
                        if (!p.take(")")) return p.bad("a bracket");
                        break;
                    }
                }
                return p.node(.{ .kind = .list, .a = v });
            }
            if (!p.take(")")) return p.bad("a bracket");
            return p.t.nodes[v].a;
        }
        if (p.take("[")) {
            var first: u32 = 0;
            var last: u32 = 0;
            while (!p.take("]")) {
                try p.append(&first, &last, try p.wrapped());
                if (!p.take(",")) {
                    if (!p.take("]")) return p.bad("a bracket");
                    break;
                }
            }
            return p.node(.{ .kind = .list, .a = first });
        }
        if (p.take("{")) {
            var first: u32 = 0;
            var last: u32 = 0;
            while (!p.take("}")) {
                const key = try p.expression();
                if (!p.take(":")) return p.bad("a pair");
                try p.append(&first, &last, try p.node(.{ .kind = .group, .a = key, .b = try p.expression() }));
                if (!p.take(",")) {
                    if (!p.take("}")) return p.bad("a bracket");
                    break;
                }
            }
            return p.node(.{ .kind = .map, .a = first });
        }
        const w = p.word() orelse return p.bad("a value");
        const known = [_]struct { []const u8, Kind }{ .{ "true", .yes }, .{ "True", .yes }, .{ "false", .no }, .{ "False", .no }, .{ "none", .none }, .{ "None", .none } };
        for (known) |k| if (std.mem.eql(u8, w, k[0])) return p.node(.{ .kind = k[1] });
        return p.node(.{ .kind = .name, .text = w });
    }
    fn string(p: *Parser) Error![]const u8 {
        const quote = p.src[p.at];
        const start = p.at + 1;
        var end = start;
        var plain = true;
        while (end < p.src.len and p.src[end] != quote) : (end += 1) if (p.src[end] == '\\') {
            plain = false;
            end += 1;
        };
        if (end >= p.src.len) return p.bad("a text without an end");
        p.at = end + 1;
        const raw = p.src[start..end];
        if (plain) return raw;
        const t = p.t;
        if (raw.len > t.strings.len - t.strings_len) return error.TemplateTooLong;
        const to = t.strings[t.strings_len..];
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] != '\\') {
                to[n] = raw[i];
                n += 1;
                continue;
            }
            i += 1;
            switch (raw[i]) {
                'n' => to[n] = '\n',
                't' => to[n] = '\t',
                'r' => to[n] = '\r',
                '\\', '\'', '"' => to[n] = raw[i],
                'x', 'u' => {
                    const digits: usize = if (raw[i] == 'x') 2 else 4;
                    if (i + digits >= raw.len) return p.bad("an escape");
                    const cp = std.fmt.parseInt(u21, raw[i + 1 ..][0..digits], 16) catch return p.bad("an escape");
                    n += std.unicode.utf8Encode(cp, to[n..][0..4]) catch return p.bad("an escape");
                    i += digits;
                    continue;
                },
                else => {
                    to[n] = '\\';
                    to[n + 1] = raw[i];
                    n += 1;
                },
            }
            n += 1;
        }
        t.strings_len += n;
        return to[0..n];
    }
};

// ── Running it ──────────────────────────────────────────────────────────────

pub const Room = struct {
    /// Text made while it runs, and its marks beside it.
    bytes: []u8,
    marks: []u8,
    /// The result.
    out: []u8,
    out_marks: []u8,
    used: usize = 0,
    out_len: usize = 0,
    values: [8192]Value = undefined,
    values_n: u32 = 0,
    pairs: [4096]Pair = undefined,
    pairs_n: u32 = 0,
    vars: [512]Var = undefined,
    vars_n: u32 = 0,
    /// Where this loop's or macro's own names begin.
    frame: u32 = 0,
    spaces: [16]struct { from: [24]Var, n: usize } = undefined,
    spaces_n: u32 = 0,
    loops: [32]Loop = undefined,
    loops_n: u32 = 0,
    depth: u32 = 0,
    steps: u32 = 0,
    t: *const Template = undefined,
    trouble: [200]u8 = undefined,
    trouble_len: usize = 0,

    const Flow = enum { on, leave, again };

    pub const Result = struct { text: []const u8, marks: []const u8 };

    /// The result stays until the next call.
    pub fn render(r: *Room, t: *const Template, input: *const Input) Error!Result {
        r.t = t;
        r.used = 0;
        r.out_len = 0;
        r.values_n = 0;
        r.pairs_n = 0;
        r.vars_n = 0;
        r.frame = 0;
        r.spaces_n = 0;
        r.loops_n = 0;
        r.depth = 0;
        r.steps = 0;
        r.trouble_len = 0;
        const all = try r.list(input.messages.len);
        const role = try r.put("role", 0);
        const content = try r.put("content", 0);
        for (input.messages, 0..) |m, i| {
            const at = r.pairs_n;
            try r.pair(role, .{ .text = try r.put(m.role, 0) });
            try r.pair(content, .{ .text = try r.put(m.content, m.mark) });
            r.values[all.at + i] = .{ .map = .{ .at = at, .len = 2 } };
        }
        try r.let("messages", .{ .list = all });
        try r.let("add_generation_prompt", .{ .yes = input.ask });
        try r.let("bos_token", .{ .text = try r.put(input.bos, 0) });
        try r.let("eos_token", .{ .text = try r.put(input.eos, 0) });
        try r.let("tools", .none);
        for ([_]Function{ .raise_exception, .namespace, .range, .dict }) |f| try r.let(@tagName(f), .{ .function = f });
        _ = try r.statements(t.first);
        return .{ .text = r.out[0..r.out_len], .marks = r.out_marks[0..r.out_len] };
    }
    pub fn problem(r: *const Room) []const u8 {
        return r.trouble[0..r.trouble_len];
    }

    fn fail(r: *Room, err: Error, what: []const u8, name: []const u8) Error {
        const s = std.fmt.bufPrint(&r.trouble, "{s} {s}", .{ what[0..@min(120, what.len)], name[0..@min(60, name.len)] }) catch "";
        r.trouble_len = s.len;
        return err;
    }
    fn unknown(r: *Room, what: []const u8, name: []const u8) Error {
        return r.fail(error.TemplateUnsupported, what, name);
    }
    fn put(r: *Room, s: []const u8, mark: u8) Error!Text {
        if (s.len > r.bytes.len - r.used) return error.TextTooLong;
        @memcpy(r.bytes[r.used..][0..s.len], s);
        @memset(r.marks[r.used..][0..s.len], mark);
        r.used += s.len;
        return .{ .at = @intCast(r.used - s.len), .len = @intCast(s.len) };
    }
    fn str(r: *const Room, t: Text) []const u8 {
        return r.bytes[t.at..][0..t.len];
    }
    /// Adds to the text made last.
    fn grow(r: *Room, to: *Text, t: Text) Error!void {
        if (t.len > r.bytes.len - r.used) return error.TextTooLong;
        std.mem.copyForwards(u8, r.bytes[r.used..][0..t.len], r.bytes[t.at..][0..t.len]);
        std.mem.copyForwards(u8, r.marks[r.used..][0..t.len], r.marks[t.at..][0..t.len]);
        r.used += t.len;
        to.len += t.len;
    }
    fn fresh(r: *const Room) Text {
        return .{ .at = @intCast(r.used) };
    }
    fn list(r: *Room, n: usize) Error!Span {
        if (n > r.values.len - r.values_n) return error.TextTooLong;
        defer r.values_n += @intCast(n);
        return .{ .at = r.values_n, .len = @intCast(n) };
    }
    fn pair(r: *Room, key: Text, v: Value) Error!void {
        if (r.pairs_n == r.pairs.len) return error.TextTooLong;
        r.pairs[r.pairs_n] = .{ .key = key, .value = v };
        r.pairs_n += 1;
    }
    fn let(r: *Room, name: []const u8, v: Value) Error!void {
        var i = r.vars_n;
        while (i > r.frame) {
            i -= 1;
            if (std.mem.eql(u8, r.vars[i].name, name)) {
                r.vars[i].value = v;
                return;
            }
        }
        if (r.vars_n == r.vars.len) return error.TextTooLong;
        r.vars[r.vars_n] = .{ .name = name, .value = v };
        r.vars_n += 1;
    }
    fn say(r: *Room, v: Value) Error!void {
        const t = try r.textOf(v);
        if (t.len > r.out.len - r.out_len) return error.TextTooLong;
        @memcpy(r.out[r.out_len..][0..t.len], r.bytes[t.at..][0..t.len]);
        @memcpy(r.out_marks[r.out_len..][0..t.len], r.marks[t.at..][0..t.len]);
        r.out_len += t.len;
    }
    /// What was said since `mark` becomes a value instead.
    fn catchUp(r: *Room, mark: usize) Error!Value {
        const n = r.out_len - mark;
        if (n > r.bytes.len - r.used) return error.TextTooLong;
        @memcpy(r.bytes[r.used..][0..n], r.out[mark..r.out_len]);
        @memcpy(r.marks[r.used..][0..n], r.out_marks[mark..r.out_len]);
        r.used += n;
        r.out_len = mark;
        return .{ .text = .{ .at = @intCast(r.used - n), .len = @intCast(n) } };
    }

    fn statements(r: *Room, first: u32) Error!Flow {
        var at = first;
        while (at != 0) : (at = r.t.nodes[at].next) {
            r.steps += 1;
            if (r.steps > 2_000_000) return error.TextTooLong;
            const n = &r.t.nodes[at];
            switch (n.kind) {
                .words => {
                    if (n.text.len > r.out.len - r.out_len) return error.TextTooLong;
                    @memcpy(r.out[r.out_len..][0..n.text.len], n.text);
                    @memset(r.out_marks[r.out_len..][0..n.text.len], 0);
                    r.out_len += n.text.len;
                },
                .say => try r.say(try r.eval(n.a)),
                .group => {
                    const f = try r.statements(n.a);
                    if (f != .on) return f;
                },
                .branch => {
                    const f = try r.statements(if (r.truth(try r.eval(n.a))) n.b else n.c);
                    if (f != .on) return f;
                },
                .each => try r.loop(n),
                .set => {
                    const v = try r.eval(n.b);
                    if (r.t.nodes[n.a].next == 0) try r.assign(n.a, v) else try r.spread(n.a, v);
                },
                .set_block => {
                    const mark = r.out_len;
                    _ = try r.statements(n.b);
                    try r.assign(n.a, try r.catchUp(mark));
                },
                .macro => try r.let(n.text, .{ .macro = at }),
                .leave => return .leave,
                .again => return .again,
                else => unreachable,
            }
        }
        return .on;
    }
    fn assign(r: *Room, target: u32, v: Value) Error!void {
        const n = &r.t.nodes[target];
        if (n.kind == .name) return r.let(n.text, v);
        const of = try r.eval(n.a);
        if (of != .space) return r.unknown("setting a part of", r.t.nodes[n.a].text);
        const s = &r.spaces[of.space];
        for (s.from[0..s.n]) |*x| if (std.mem.eql(u8, x.name, n.text)) {
            x.value = v;
            return;
        };
        if (s.n == s.from.len) return error.TextTooLong;
        s.from[s.n] = .{ .name = n.text, .value = v };
        s.n += 1;
    }
    fn spread(r: *Room, targets: u32, v: Value) Error!void {
        if (v != .list) return r.unknown("several names for one value", "");
        var at = targets;
        for (0..v.list.len) |i| {
            if (at == 0) return r.unknown("too many values for the names", "");
            try r.assign(at, r.values[v.list.at + i]);
            at = r.t.nodes[at].next;
        }
        if (at != 0) return r.unknown("too few values for the names", "");
    }
    fn loop(r: *Room, n: *const Node) Error!void {
        const more = &r.t.nodes[n.d];
        const one = r.t.nodes[more.b].next == 0;
        var all = try r.items(try r.eval(n.a));
        const frame = r.frame;
        const vars = r.vars_n;
        defer {
            r.frame = frame;
            r.vars_n = vars;
        }
        r.frame = vars;
        if (n.c != 0) {
            const kept = try r.list(all.len);
            var k: u32 = 0;
            for (0..all.len) |i| {
                r.vars_n = vars;
                const v = r.values[all.at + i];
                if (one) try r.assign(more.b, v) else try r.spread(more.b, v);
                if (!r.truth(try r.eval(n.c))) continue;
                r.values[kept.at + k] = v;
                k += 1;
            }
            all = .{ .at = kept.at, .len = k };
        }
        if (all.len == 0) {
            r.vars_n = vars;
            _ = try r.statements(more.a);
            return;
        }
        if (r.loops_n == r.loops.len) return error.TextTooLong;
        const me = r.loops_n;
        r.loops_n += 1;
        defer r.loops_n = me;
        for (0..all.len) |i| {
            r.vars_n = vars;
            r.loops[me] = .{ .i = @intCast(i), .items = all };
            const v = r.values[all.at + i];
            if (one) try r.assign(more.b, v) else try r.spread(more.b, v);
            try r.let("loop", .{ .loop = me });
            if (try r.statements(n.b) == .leave) break;
        }
    }
    fn items(r: *Room, v: Value) Error!Span {
        switch (v) {
            .list => |s| return s,
            .map => |m| {
                const s = try r.list(m.len);
                for (0..m.len) |i| r.values[s.at + i] = .{ .text = r.pairs[m.at + i].key };
                return s;
            },
            .text => |t| {
                const s = try r.list(points(r.str(t)));
                var at = t.at;
                for (0..s.len) |i| {
                    const len = std.unicode.utf8ByteSequenceLength(r.bytes[at]) catch 1;
                    r.values[s.at + i] = .{ .text = .{ .at = at, .len = len } };
                    at += len;
                }
                return s;
            },
            .undefined => return .{},
            else => return r.unknown("a loop over", @tagName(v)),
        }
    }

    fn truth(_: *const Room, v: Value) bool {
        return switch (v) {
            .undefined, .none => false,
            .yes => |x| x,
            .int => |x| x != 0,
            .real => |x| x != 0,
            .text => |t| t.len != 0,
            .list, .map => |s| s.len != 0,
            else => true,
        };
    }
    fn same(r: *const Room, a: Value, b: Value) bool {
        if (a == .int and b == .real) return @as(f64, @floatFromInt(a.int)) == b.real;
        if (a == .real and b == .int) return r.same(b, a);
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .undefined, .none => true,
            .yes => |x| x == b.yes,
            .int => |x| x == b.int,
            .real => |x| x == b.real,
            .text => |t| std.mem.eql(u8, r.str(t), r.str(b.text)),
            .list => |s| s.len == b.list.len and for (0..s.len) |i| {
                if (!r.same(r.values[s.at + i], r.values[b.list.at + i])) break false;
            } else true,
            else => false,
        };
    }
    fn textOf(r: *Room, v: Value) Error!Text {
        var b: [64]u8 = undefined;
        return switch (v) {
            .undefined => .{},
            .none => r.put("None", 0),
            .yes => |x| r.put(if (x) "True" else "False", 0),
            .int => |x| r.put(std.fmt.bufPrint(&b, "{d}", .{x}) catch unreachable, 0),
            .real => |x| r.put((if (x == @trunc(x)) std.fmt.bufPrint(&b, "{d:.1}", .{x}) else std.fmt.bufPrint(&b, "{d}", .{x})) catch return error.TextTooLong, 0),
            .text => |t| t,
            else => r.unknown("the text of", @tagName(v)),
        };
    }
    fn number(r: *Room, v: Value) Error!i64 {
        return switch (v) {
            .int => |x| x,
            .yes => |x| @intFromBool(x),
            else => r.unknown("a number out of", @tagName(v)),
        };
    }

    fn eval(r: *Room, at: u32) Error!Value {
        r.depth += 1;
        defer r.depth -= 1;
        r.steps += 1;
        if (r.depth > 200 or r.steps > 2_000_000) return error.TextTooLong;
        const n = &r.t.nodes[at];
        switch (n.kind) {
            .group, .named => return r.eval(n.a),
            .text => return .{ .text = try r.put(n.text, 0) },
            .int => return .{ .int = std.fmt.parseInt(i64, n.text, 10) catch return r.unknown("the number", n.text) },
            .real => return .{ .real = std.fmt.parseFloat(f64, n.text) catch return r.unknown("the number", n.text) },
            .yes => return .{ .yes = true },
            .no => return .{ .yes = false },
            .none => return .none,
            .name => {
                var i = r.vars_n;
                while (i > 0) {
                    i -= 1;
                    if (std.mem.eql(u8, r.vars[i].name, n.text)) return r.vars[i].value;
                }
                return .undefined;
            },
            .attribute => return r.member(try r.eval(n.a), n.text),
            .index => {
                const of = try r.eval(n.a);
                const by = try r.eval(n.b);
                if (by == .text) return r.member(of, r.str(by.text));
                const i = try r.number(by);
                if (of != .list and of != .text) return if (of == .undefined) .undefined else r.unknown("a part of", @tagName(of));
                if (of == .text) {
                    const n_points: i64 = @intCast(points(r.str(of.text)));
                    const k = if (i < 0) i + n_points else i;
                    return if (k < 0 or k >= n_points) .undefined else .{ .text = r.signs(of.text, k, k + 1) };
                }
                const s = of.list;
                const k = if (i < 0) i + s.len else i;
                return if (k < 0 or k >= s.len) .undefined else r.values[s.at + @as(u32, @intCast(k))];
            },
            .slice => return r.slice(n),
            .call => return r.call(n),
            .filter => return r.filter(n),
            .@"test" => return .{ .yes = try r.checks(n.text, try r.eval(n.a), if (n.b == 0) .undefined else try r.eval(n.b)) },
            .not => return .{ .yes = !r.truth(try r.eval(n.a)) },
            .minus => {
                const v = try r.eval(n.a);
                return if (v == .real) .{ .real = -v.real } else .{ .int = -try r.number(v) };
            },
            .@"and" => {
                const a = try r.eval(n.a);
                return if (r.truth(a)) r.eval(n.b) else a;
            },
            .@"or" => {
                const a = try r.eval(n.a);
                return if (r.truth(a)) a else r.eval(n.b);
            },
            .choose => return if (r.truth(try r.eval(n.a))) r.eval(n.b) else if (n.c == 0) .undefined else r.eval(n.c),
            .list => {
                var count: usize = 0;
                var i = n.a;
                while (i != 0) : (i = r.t.nodes[i].next) count += 1;
                const s = try r.list(count);
                i = n.a;
                for (0..count) |k| {
                    r.values[s.at + k] = try r.eval(i);
                    i = r.t.nodes[i].next;
                }
                return .{ .list = s };
            },
            .map => {
                var made: [32]Pair = undefined;
                var count: usize = 0;
                var i = n.a;
                while (i != 0) : (i = r.t.nodes[i].next) {
                    if (count == made.len) return error.TextTooLong;
                    const key = try r.eval(r.t.nodes[i].a);
                    if (key != .text) return r.unknown("a key that is", @tagName(key));
                    made[count] = .{ .key = key.text, .value = try r.eval(r.t.nodes[i].b) };
                    count += 1;
                }
                const start = r.pairs_n;
                for (made[0..count]) |p| try r.pair(p.key, p.value);
                return .{ .map = .{ .at = start, .len = @intCast(count) } };
            },
            else => return r.both(n.kind, try r.eval(n.a), try r.eval(n.b)),
        }
    }
    fn both(r: *Room, kind: Kind, a: Value, b: Value) Error!Value {
        switch (kind) {
            .equal => return .{ .yes = r.same(a, b) },
            .unequal => return .{ .yes = !r.same(a, b) },
            .join => return r.glue(try r.textOf(a), try r.textOf(b)),
            .in, .not_in => {
                const found = switch (b) {
                    .text => |t| a == .text and std.mem.indexOf(u8, r.str(t), r.str(a.text)) != null,
                    .list => |s| for (0..s.len) |i| {
                        if (r.same(a, r.values[s.at + i])) break true;
                    } else false,
                    .map => a == .text and try r.member(b, r.str(a.text)) != .undefined,
                    .undefined => return r.unknown("looking into", "something that is not there"),
                    else => return r.unknown("looking into", @tagName(b)),
                };
                return .{ .yes = found == (kind == .in) };
            },
            .plus => {
                if (a == .text and b == .text) return r.glue(a.text, b.text);
                if (a == .list and b == .list) {
                    const s = try r.list(a.list.len + b.list.len);
                    for (0..a.list.len) |i| r.values[s.at + i] = r.values[a.list.at + i];
                    for (0..b.list.len) |i| r.values[s.at + a.list.len + i] = r.values[b.list.at + i];
                    return .{ .list = s };
                }
            },
            .below, .above, .most, .least => if (a == .text and b == .text) {
                const o = std.mem.order(u8, r.str(a.text), r.str(b.text));
                return .{ .yes = switch (kind) {
                    .below => o == .lt,
                    .above => o == .gt,
                    .most => o != .gt,
                    else => o != .lt,
                } };
            },
            else => {},
        }
        if (a == .real or b == .real or kind == .over) {
            const x: f64 = if (a == .real) a.real else @floatFromInt(try r.number(a));
            const y: f64 = if (b == .real) b.real else @floatFromInt(try r.number(b));
            return switch (kind) {
                .plus => .{ .real = x + y },
                .less => .{ .real = x - y },
                .times => .{ .real = x * y },
                .over => if (y == 0) r.unknown("dividing by", "0") else .{ .real = x / y },
                .below => .{ .yes = x < y },
                .above => .{ .yes = x > y },
                .most => .{ .yes = x <= y },
                .least => .{ .yes = x >= y },
                else => r.unknown("sums with parts and", @tagName(kind)),
            };
        }
        const x = try r.number(a);
        const y = try r.number(b);
        return switch (kind) {
            .plus => .{ .int = x +| y },
            .less => .{ .int = x -| y },
            .times => .{ .int = x *| y },
            .whole_over => if (y == 0) r.unknown("dividing by", "0") else .{ .int = @divFloor(x, y) },
            .rest => if (y <= 0) r.unknown("the rest by", "0") else .{ .int = @mod(x, y) },
            .below => .{ .yes = x < y },
            .above => .{ .yes = x > y },
            .most => .{ .yes = x <= y },
            .least => .{ .yes = x >= y },
            else => unreachable,
        };
    }
    fn glue(r: *Room, a: Text, b: Text) Error!Value {
        var t = r.fresh();
        if (a.at + a.len == r.used) t = a else try r.grow(&t, a);
        try r.grow(&t, b);
        return .{ .text = t };
    }
    fn member(r: *Room, of: Value, name: []const u8) Error!Value {
        switch (of) {
            .map => |m| for (0..m.len) |i| {
                const p = &r.pairs[m.at + i];
                if (std.mem.eql(u8, r.str(p.key), name)) return p.value;
            },
            .space => |s| for (r.spaces[s].from[0..r.spaces[s].n]) |x| {
                if (std.mem.eql(u8, x.name, name)) return x.value;
            },
            .loop => |k| {
                const l = r.loops[k];
                const n = l.items.len;
                const Part = enum { index, index0, first, last, length, revindex, revindex0, previtem, nextitem, other };
                return switch (std.meta.stringToEnum(Part, name) orelse .other) {
                    .index => .{ .int = l.i + 1 },
                    .index0 => .{ .int = l.i },
                    .first => .{ .yes = l.i == 0 },
                    .last => .{ .yes = l.i + 1 == n },
                    .length => .{ .int = n },
                    .revindex => .{ .int = n - l.i },
                    .revindex0 => .{ .int = n - l.i - 1 },
                    .previtem => if (l.i == 0) .undefined else r.values[l.items.at + l.i - 1],
                    .nextitem => if (l.i + 1 == n) .undefined else r.values[l.items.at + l.i + 1],
                    .other => r.unknown("a loop's", name),
                };
            },
            .undefined => return r.unknown("a part of something that is not there:", name),
            else => {},
        }
        return .undefined;
    }

    /// The signs `from` to `to` of a text that has as many.
    fn signs(r: *const Room, t: Text, from: i64, to: i64) Text {
        var at = t.at;
        var start = at;
        for (0..@intCast(to)) |i| {
            if (i == from) start = at;
            at += std.unicode.utf8ByteSequenceLength(r.bytes[at]) catch 1;
        }
        return .{ .at = start, .len = at - start };
    }
    fn slice(r: *Room, n: *const Node) Error!Value {
        const of = try r.eval(n.a);
        // A text may be long: its signs are counted, not listed.
        const s: Span = if (of == .text) .{ .len = @intCast(points(r.str(of.text))) } else try r.items(of);
        const count: i64 = s.len;
        const step = if (n.d == 0) 1 else try r.number(try r.eval(n.d));
        if (step == 0) return r.unknown("a slice with step", "0");
        const ends = struct {
            fn f(v: i64, len: i64, low: i64, high: i64) i64 {
                return std.math.clamp(if (v < 0) v + len else v, low, high);
            }
        }.f;
        const from: Value = if (n.b == 0) .none else try r.eval(n.b);
        const to: Value = if (n.c == 0) .none else try r.eval(n.c);
        const start = if (from == .none) (if (step > 0) 0 else count - 1) else ends(try r.number(from), count, if (step > 0) 0 else -1, if (step > 0) count else count - 1);
        const end = if (to == .none) (if (step > 0) count else -1) else ends(try r.number(to), count, if (step > 0) 0 else -1, if (step > 0) count else count - 1);
        if (of == .text and step == 1) {
            return .{ .text = if (start >= end) .{} else r.signs(of.text, start, end) };
        }
        if (of == .text) return r.unknown("a text slice with a step", "");
        const out = r.values_n;
        var i = start;
        while (if (step > 0) i < end else i > end) : (i += step) {
            const at = try r.list(1);
            r.values[at.at] = r.values[s.at + @as(u32, @intCast(i))];
        }
        return .{ .list = .{ .at = out, .len = r.values_n - out } };
    }

    fn argument(r: *Room, first: u32, which: usize, name: []const u8) Error!?Value {
        var at = first;
        var i: usize = 0;
        while (at != 0) : (at = r.t.nodes[at].next) {
            const n = &r.t.nodes[at];
            if (n.kind == .named) {
                if (std.mem.eql(u8, n.text, name)) return try r.eval(n.a);
                continue;
            }
            if (i == which) return try r.eval(at);
            i += 1;
        }
        return null;
    }

    fn call(r: *Room, n: *const Node) Error!Value {
        const what = &r.t.nodes[n.a];
        if (what.kind == .attribute) {
            const of = try r.eval(what.a);
            if (of == .text or of == .map or of == .list) {
                if (of != .map or try r.member(of, what.text) == .undefined) return r.method(of, what.text, n.b);
            }
        }
        const f = try r.eval(n.a);
        switch (f) {
            .function => |k| switch (k) {
                .raise_exception => {
                    const said = try r.textOf(try r.argument(n.b, 0, "message") orelse .undefined);
                    return r.fail(error.TemplateRefused, r.str(said), "");
                },
                .namespace, .dict => {
                    if (r.spaces_n == r.spaces.len) return error.TextTooLong;
                    const s = &r.spaces[r.spaces_n];
                    s.n = 0;
                    var at = n.b;
                    while (at != 0) : (at = r.t.nodes[at].next) {
                        const x = &r.t.nodes[at];
                        if (x.kind != .named or s.n == s.from.len) return r.unknown("a namespace of", "values without names");
                        s.from[s.n] = .{ .name = x.text, .value = try r.eval(x.a) };
                        s.n += 1;
                    }
                    r.spaces_n += 1;
                    return .{ .space = r.spaces_n - 1 };
                },
                .range => {
                    const a = try r.number(try r.argument(n.b, 0, "") orelse .undefined);
                    const second = try r.argument(n.b, 1, "");
                    const step = if (try r.argument(n.b, 2, "")) |v| try r.number(v) else 1;
                    const start = if (second == null) 0 else a;
                    const end = if (second) |v| try r.number(v) else a;
                    if (step == 0) return r.unknown("a range with step", "0");
                    const count = @max(0, @divFloor(end - start + (if (step > 0) step - 1 else step + 1), step));
                    const s = try r.list(@intCast(count));
                    for (0..s.len) |i| r.values[s.at + i] = .{ .int = start + step * @as(i64, @intCast(i)) };
                    return .{ .list = s };
                },
                .method => unreachable,
            },
            .macro => |at| {
                const m = &r.t.nodes[at];
                const frame = r.frame;
                const vars = r.vars_n;
                var given: [16]Var = undefined;
                var count: usize = 0;
                var param = m.a;
                while (param != 0) : (param = r.t.nodes[param].next) {
                    const p = &r.t.nodes[param];
                    if (count == given.len) return error.TextTooLong;
                    given[count] = .{ .name = p.text, .value = try r.argument(n.b, count, p.text) orelse if (p.a == 0) .undefined else try r.eval(p.a) };
                    count += 1;
                }
                r.frame = vars;
                defer {
                    r.frame = frame;
                    r.vars_n = vars;
                }
                for (given[0..count]) |x| try r.let(x.name, x.value);
                const mark = r.out_len;
                _ = try r.statements(m.b);
                return r.catchUp(mark);
            },
            else => return r.unknown("calling", what.text),
        }
    }

    fn cut(r: *Room, t: Text, chars: ?[]const u8, front: bool, back: bool) Value {
        const s = r.str(t);
        const set = chars orelse " \t\r\n\x0b\x0c\x1c\x1d\x1e\x1f";
        var a: usize = 0;
        var b = s.len;
        if (front) a = s.len - std.mem.trimStart(u8, s, set).len;
        if (back) b = @max(a, std.mem.trimEnd(u8, s, set).len);
        return .{ .text = .{ .at = t.at + @as(u32, @intCast(a)), .len = @intCast(b - a) } };
    }
    fn cased(r: *Room, t: Text, comptime f: fn (u8) u8) Error!Value {
        var new = r.fresh();
        try r.grow(&new, t);
        for (r.bytes[new.at..][0..new.len]) |*c| {
            if (c.* >= 0x80) return r.unknown("changing the case of", "letters outside of ASCII");
            c.* = f(c.*);
        }
        return .{ .text = new };
    }
    fn replaced(r: *Room, t: Text, from: Text, to: Text) Error!Value {
        if (from.len == 0) return r.unknown("replacing", "nothing");
        var new = r.fresh();
        var at = t.at;
        const end = t.at + t.len;
        while (std.mem.indexOf(u8, r.bytes[at..end], r.str(from))) |i| {
            try r.grow(&new, .{ .at = at, .len = @intCast(i) });
            try r.grow(&new, to);
            at += @as(u32, @intCast(i)) + from.len;
        }
        try r.grow(&new, .{ .at = at, .len = end - at });
        return .{ .text = new };
    }

    fn method(r: *Room, of: Value, name: []const u8, args: u32) Error!Value {
        const Name = enum { strip, lstrip, rstrip, split, startswith, endswith, upper, lower, replace, items, keys, values, get, find, count, join, title, capitalize };
        const what = std.meta.stringToEnum(Name, name) orelse return r.unknown("the method", name);
        const one = try r.argument(args, 0, "");
        const word: ?[]const u8 = if (one != null and one.? == .text) r.str(one.?.text) else null;
        switch (of) {
            .text => |t| {
                const s = r.str(t);
                switch (what) {
                    .strip => return r.cut(t, word, true, true),
                    .lstrip => return r.cut(t, word, true, false),
                    .rstrip => return r.cut(t, word, false, true),
                    .startswith, .endswith => {
                        const v = one orelse return r.unknown("an empty", name);
                        const s2 = if (v == .list) v.list else blk: {
                            const l = try r.list(1);
                            r.values[l.at] = v;
                            break :blk l;
                        };
                        for (0..s2.len) |i| {
                            const x = r.values[s2.at + i];
                            if (x != .text) return r.unknown(name, @tagName(x));
                            if (if (what == .startswith) std.mem.startsWith(u8, s, r.str(x.text)) else std.mem.endsWith(u8, s, r.str(x.text))) return .{ .yes = true };
                        }
                        return .{ .yes = false };
                    },
                    .upper => return r.cased(t, std.ascii.toUpper),
                    .lower => return r.cased(t, std.ascii.toLower),
                    .replace => {
                        const to = try r.argument(args, 1, "") orelse return r.unknown("half of", name);
                        if (word == null or to != .text) return r.unknown("half of", name);
                        return r.replaced(t, one.?.text, to.text);
                    },
                    .find, .count => {
                        const w = word orelse return r.unknown("an empty", name);
                        if (what == .count) return .{ .int = @intCast(std.mem.count(u8, s, w)) };
                        const i = std.mem.indexOf(u8, s, w) orelse return .{ .int = -1 };
                        return .{ .int = @intCast(points(s[0..i])) };
                    },
                    .split => {
                        const most = if (try r.argument(args, 1, "maxsplit")) |v| try r.number(v) else -1;
                        const out = r.values_n;
                        if (word) |w| {
                            if (w.len == 0) return r.unknown("splitting by", "nothing");
                            var at: usize = 0;
                            var n: i64 = 0;
                            while (true) : (n += 1) {
                                const i = if (n == most) null else std.mem.indexOfPos(u8, s, at, w);
                                const end = i orelse s.len;
                                const slot = try r.list(1);
                                r.values[slot.at] = .{ .text = .{ .at = t.at + @as(u32, @intCast(at)), .len = @intCast(end - at) } };
                                if (i == null) break;
                                at = end + w.len;
                            }
                        } else {
                            if (most >= 0) return r.unknown("splitting by spaces", "a number of times");
                            var it = std.mem.tokenizeAny(u8, s, " \t\r\n\x0b\x0c");
                            while (it.next()) |x| {
                                const slot = try r.list(1);
                                r.values[slot.at] = .{ .text = .{ .at = t.at + @as(u32, @intCast(@intFromPtr(x.ptr) - @intFromPtr(s.ptr))), .len = @intCast(x.len) } };
                            }
                        }
                        return .{ .list = .{ .at = out, .len = r.values_n - out } };
                    },
                    .join => return r.joinAll(one orelse .undefined, t),
                    else => {},
                }
            },
            .map => |m| switch (what) {
                .items, .keys, .values => return r.pairsOf(m, name),
                .get => {
                    const v = try r.member(of, word orelse return r.unknown("an empty", name));
                    return if (v == .undefined) try r.argument(args, 1, "") orelse .none else v;
                },
                else => {},
            },
            else => {},
        }
        return r.unknown("the method", name);
    }
    fn pairsOf(r: *Room, m: Span, name: []const u8) Error!Value {
        const s = try r.list(m.len);
        for (0..m.len) |i| {
            const p = r.pairs[m.at + i];
            if (name[0] == 'k') {
                r.values[s.at + i] = .{ .text = p.key };
            } else if (name[0] == 'v') {
                r.values[s.at + i] = p.value;
            } else {
                const two = try r.list(2);
                r.values[two.at] = .{ .text = p.key };
                r.values[two.at + 1] = p.value;
                r.values[s.at + i] = .{ .list = two };
            }
        }
        return .{ .list = s };
    }
    fn joinAll(r: *Room, v: Value, between: Text) Error!Value {
        const s = try r.items(v);
        // Texts of numbers are made first, so that the whole is one piece.
        for (0..s.len) |i| r.values[s.at + i] = .{ .text = try r.textOf(r.values[s.at + i]) };
        var new = r.fresh();
        for (0..s.len) |i| {
            if (i > 0) try r.grow(&new, between);
            try r.grow(&new, r.values[s.at + i].text);
        }
        return .{ .text = new };
    }

    fn filter(r: *Room, n: *const Node) Error!Value {
        const Name = enum { trim, length, count, upper, lower, first, last, join, default, d, string, int, replace, list, items, safe, reverse, selectattr, rejectattr, map, tojson, unique };
        const what = std.meta.stringToEnum(Name, n.text) orelse return r.unknown("the filter", n.text);
        const v = try r.eval(n.a);
        const one = try r.argument(n.b, 0, switch (what) {
            .default, .d => "default_value",
            .map => "attribute",
            else => "",
        });
        switch (what) {
            .safe => return v,
            .default, .d => {
                const also = try r.argument(n.b, 1, "boolean");
                return if (v == .undefined or ((also != null and r.truth(also.?)) and !r.truth(v))) one orelse .{ .text = .{} } else v;
            },
            .string => return .{ .text = try r.textOf(v) },
            .tojson => {
                var t = r.fresh();
                try r.json(&t, v);
                return .{ .text = t };
            },
            .int => return if (v == .text) .{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, r.str(v.text), " \n"), 10) catch 0 } else if (v == .real) .{ .int = @intFromFloat(std.math.clamp(v.real, -9e15, 9e15)) } else .{ .int = try r.number(v) },
            .trim, .upper, .lower, .replace => {
                const t = try r.textOf(v);
                return switch (what) {
                    .trim => r.cut(t, if (one != null and one.? == .text) r.str(one.?.text) else null, true, true),
                    .replace => r.method(.{ .text = t }, "replace", n.b),
                    else => r.method(.{ .text = t }, n.text, 0),
                };
            },
            .length, .count => return .{ .int = switch (v) {
                .text => |t| @intCast(points(r.str(t))),
                .list, .map => |s| s.len,
                .undefined => 0,
                else => return r.unknown("the length of", @tagName(v)),
            } },
            .items => return if (v == .map) r.pairsOf(v.map, "items") else r.unknown("the pairs of", @tagName(v)),
            .join => return r.joinAll(v, if (one != null and one.? == .text) one.?.text else .{}),
            .list => return .{ .list = try r.items(v) },
            .first, .last => {
                const s = try r.items(v);
                return if (s.len == 0) .undefined else r.values[s.at + if (what == .first) 0 else s.len - 1];
            },
            .reverse => {
                const s = try r.items(v);
                const out = try r.list(s.len);
                for (0..s.len) |i| r.values[out.at + i] = r.values[s.at + s.len - 1 - i];
                return .{ .list = out };
            },
            .unique => return r.unknown("the filter", n.text),
            .map => {
                if (one == null or one.? != .text or r.t.nodes[n.b].kind != .named) return r.unknown("the filter map by", "name");
                const s = try r.items(v);
                const out = try r.list(s.len);
                for (0..s.len) |i| r.values[out.at + i] = try r.member(r.values[s.at + i], r.str(one.?.text));
                return .{ .list = out };
            },
            .selectattr, .rejectattr => {
                if (one == null or one.? != .text) return r.unknown("an empty", n.text);
                const by = try r.argument(n.b, 1, "");
                const with = try r.argument(n.b, 2, "") orelse .undefined;
                const s = try r.items(v);
                const out = try r.list(s.len);
                var k: u32 = 0;
                for (0..s.len) |i| {
                    const x = r.values[s.at + i];
                    const y = try r.member(x, r.str(one.?.text));
                    const good = if (by) |b| (if (b == .text) try r.checks(r.str(b.text), y, with) else return r.unknown("a test that is", @tagName(b))) else r.truth(y);
                    if (good != (what == .selectattr)) continue;
                    r.values[out.at + k] = x;
                    k += 1;
                }
                return .{ .list = .{ .at = out.at, .len = k } };
            },
        }
    }
    fn json(r: *Room, t: *Text, v: Value) Error!void {
        switch (v) {
            .none => try r.add(t, "null", 0),
            .yes => |x| try r.add(t, if (x) "true" else "false", 0),
            .text => |s| {
                var b: [8]u8 = undefined;
                try r.add(t, "\"", 0);
                for (0..s.len) |i| {
                    const c = r.bytes[s.at + i];
                    const e: []const u8 = switch (c) {
                        '"' => "\\\"",
                        '\\' => "\\\\",
                        '\n' => "\\n",
                        '\r' => "\\r",
                        '\t' => "\\t",
                        0...8, 11, 12, 14...31 => std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch unreachable,
                        else => &.{c},
                    };
                    try r.add(t, e, r.marks[s.at + i]);
                }
                try r.add(t, "\"", 0);
            },
            .int, .real => t.len += (try r.textOf(v)).len,
            .list => |s| {
                try r.add(t, "[", 0);
                for (0..s.len) |i| {
                    if (i > 0) try r.add(t, ", ", 0);
                    try r.json(t, r.values[s.at + i]);
                }
                try r.add(t, "]", 0);
            },
            .map => |m| {
                try r.add(t, "{", 0);
                for (0..m.len) |i| {
                    if (i > 0) try r.add(t, ", ", 0);
                    try r.json(t, .{ .text = r.pairs[m.at + i].key });
                    try r.add(t, ": ", 0);
                    try r.json(t, r.pairs[m.at + i].value);
                }
                try r.add(t, "}", 0);
            },
            else => return r.unknown("JSON of", @tagName(v)),
        }
    }
    fn add(r: *Room, t: *Text, s: []const u8, mark: u8) Error!void {
        t.len += (try r.put(s, mark)).len;
    }

    fn checks(r: *Room, name: []const u8, v: Value, with: Value) Error!bool {
        const Name = enum { defined, undefined, none, string, mapping, iterable, sequence, number, integer, float, boolean, true, false, equalto, eq, sameas, ne, in, callable, odd, even };
        return switch (std.meta.stringToEnum(Name, name) orelse return r.unknown("the test", name)) {
            .defined => v != .undefined,
            .undefined => v == .undefined,
            .none => v == .none,
            .string => v == .text,
            .mapping => v == .map,
            .iterable, .sequence => v == .text or v == .list or v == .map,
            .number => v == .int or v == .real or v == .yes,
            .integer => v == .int,
            .float => v == .real,
            .boolean => v == .yes,
            .true => v == .yes and v.yes,
            .false => v == .yes and !v.yes,
            .equalto, .eq, .sameas => r.same(v, with),
            .ne => !r.same(v, with),
            .in => r.truth(try r.both(.in, v, with)),
            .callable => v == .macro or v == .function,
            .odd => @mod(try r.number(v), 2) == 1,
            .even => @mod(try r.number(v), 2) == 0,
        };
    }
};

fn points(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| n += @intFromBool(c & 0xc0 != 0x80);
    return n;
}

fn expect(source: []const u8, input: Input, want: []const u8) !void {
    const S = struct {
        var t: Template = .{};
        var bytes: [32 << 10]u8 = undefined;
        var marks: [32 << 10]u8 = undefined;
        var out: [8 << 10]u8 = undefined;
        var out_marks: [8 << 10]u8 = undefined;
        var room: Room = .{ .bytes = &bytes, .marks = &marks, .out = &out, .out_marks = &out_marks };
    };
    S.t.read(source) catch |err| {
        std.debug.print("{s}\n", .{S.t.problem()});
        return err;
    };
    const got = S.room.render(&S.t, &input) catch |err| {
        std.debug.print("{s}\n", .{S.room.problem()});
        return err;
    };
    try std.testing.expectEqualStrings(want, got.text);
    // Marked bytes are the words of the messages.
    for (got.text, got.marks) |c, m| if (m != 0) try std.testing.expect(std.mem.indexOfScalar(u8, "Hi yo.ok", c) != null);
}
test "jinja: blocks, lines, loops, scopes, marks" {
    const two = [_]Message{ .{ .role = "user", .content = " Hi " }, .{ .role = "assistant", .content = "yo.ok", .mark = 2 } };
    const in: Input = .{ .messages = &two, .bos = "<s>", .eos = "</s>", .ask = true };
    try expect(
        \\{%- set ns = namespace(last=-1) %}
        \\{% for m in messages %}
        \\    {%- if m.role == 'assistant' %}{% set ns.last = loop.index0 %}{% endif %}
        \\  {% set x = 5 %}
        \\{% endfor %}
        \\{{ bos_token }}{{ x is defined }}|{{ ns.last }}
        \\{# gone #}
        \\{% if ns.last > 0 and not tools %}
        \\yes
        \\{% else %}
        \\no
        \\{% endif %}
        \\end
        \\
    , in, "<s>False|1\nyes\nend");
    try expect("{{ messages[0]['content'] | trim }}{{ messages[-1].content.split('.')[-1] }}{{ messages[1:][0].content[1:3] ~ 7 // 2 }}", in, "Hiok" ++ "o.3");
    try expect("{% macro f(a, b='-') %}{{ a }}{{ b }}{% endmacro %}{{ f('x') + f('y', b='!') }}{{ [1,2]|length }}{{ messages|map(attribute='role')|join(',') }}", in, "x-y!2user,assistant");
    try expect("{% for m in messages[::-1] if m.role != 'user' %}{{ loop.length }}{{ m.role }}{% else %}none{% endfor %}{{ 'a' if tools else 'b' }}{{ {'k': [1, true, none]}|tojson }}", in, "1assistantb{\"k\": [1, true, null]}");
    try expect("{% for i in range(3) %}{% if i == 1 %}{% continue %}{% endif %}{{ i }}{{ '\\n' if not loop.last }}{% endfor %}", in, "0\n2");
    try expect("{{ [0.5, -2]|tojson }}{{ messages[1].content[-2:] }}{{ messages[1].content[0] }}{{ messages[1].content[9] is defined }}", in, "[0.5, -2]okyFalse");
}
test "jinja: what it cannot do is an error with a name" {
    const S = struct {
        var t: Template = .{};
        var bytes: [1024]u8 = undefined;
        var room: Room = .{ .bytes = bytes[0..256], .marks = bytes[256..512], .out = bytes[512..768], .out_marks = bytes[768..] };
    };
    const in: Input = .{ .messages = &.{} };
    try std.testing.expectError(error.TemplateBroken, S.t.read("{% if x %}"));
    try std.testing.expectError(error.TemplateUnsupported, S.t.read("{% include 'x' %}"));
    try S.t.read("{{ raise_exception('Roles must take turns') }}");
    try std.testing.expectError(error.TemplateRefused, S.room.render(&S.t, &in));
    try std.testing.expect(std.mem.startsWith(u8, S.room.problem(), "Roles must take turns"));
    try S.t.read("{{ 'a'|shout }}");
    try std.testing.expectError(error.TemplateUnsupported, S.room.render(&S.t, &in));
    try S.t.read("{% for i in range(400) %}{{ i }}{% endfor %}");
    try std.testing.expectError(error.TextTooLong, S.room.render(&S.t, &in));
}
