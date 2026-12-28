//! Runs a model's own chat template: the part of the Jinja language that
//! chat templates use, with the settings Hugging Face gives it (blocks take
//! their line with them). What it does not know is an error that names it,
//! never a guess.
//!
//! Every byte of text carries a mark: 0 for the template's own, or the mark
//! its message was given with. Marks follow through slices, strips and joins,
//! so the caller knows which part of the result is whose words.
//!
//! No allocator: a `Room` is the caller's. The only thing asked of the system
//! is what day it is, and only by a template that wants to know.
//!
//! Followed: the documentation of Jinja and, for what it leaves open, how
//! Jinja 3.1 behaves (BSD, by the Pallets projects). Filters, tests and the
//! methods of texts, lists and maps are in jinja_tools.sig.
const std = @import("std");
const builtin = @import("builtin");
const tools = @import("jinja_tools.sig");

pub const Error = error{ TemplateTooLong, TemplateBroken, TemplateUnsupported, TemplateRefused, TextTooLong };

pub const Text = struct { at: u32 = 0, len: u32 = 0 };
pub const Span = struct { at: u32 = 0, len: u32 = 0 };
pub const Function = enum { raise_exception, namespace, range, dict, strftime_now, cycler, joiner, method };
pub const Value = union(enum) {
    undefined,
    none,
    yes: bool,
    int: i64,
    real: f64,
    text: Text,
    /// These four are the numbers of heads.
    list: u32,
    map: u32,
    space: u32,
    wheel: u32,
    macro: Macro,
    loop: u32,
    function: Function,
};
/// Where the values of a list or the pairs of a map lie. They may move when
/// it grows, so a list is known by its head.
pub const Head = struct {
    at: u32 = 0,
    len: u32 = 0,
    cap: u32 = 0,
    sort: Sort = .list,
    pub const Sort = enum { list, tuple, group, cycler, joiner };
};
/// `scope` is how many names it sees besides its own, or `everywhere`.
pub const Macro = struct { node: u32, scope: u32 };
const everywhere = std.math.maxInt(u32);
pub const Pair = struct { key: Value, value: Value };
pub const Var = struct { name: []const u8, value: Value };
pub const Loop = struct { i: u32, items: Span, node: u32, depth: u32, before: ?u32 = null };
/// What a call gives: values one after the other, and names.
pub const Args = struct {
    at: u32 = 0,
    n: u32 = 0,
    named_at: u32 = 0,
    named_n: u32 = 0,
};

const Kind = enum {
    // Statements.
    words,
    say,
    branch,
    each,
    set,
    set_block,
    macro,
    call_block,
    filter_block,
    with,
    run,
    leave,
    again,
    group,
    // Expressions.
    held,
    spread,
    spread_map,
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
    power,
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
    tuple,
    map,
    named,
};
pub const Node = struct {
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
    /// For templates that put the date in; null asks the system.
    now: ?Now = null,
};
/// SYSTEMTIME of minwinbase.h.
pub const Now = extern struct { year: u16, month: u16, weekday: u16, day: u16, hour: u16, minute: u16, second: u16, thousandths: u16 = 0 };

/// A template taken apart, once; it may be run by several threads, each
/// with a Room of its own.
pub const Template = struct {
    nodes: [32000]Node = undefined,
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
                made = try p.node(.{ .kind = .say, .a = try p.several(true) });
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
            const items = try p.several(false);
            const filter = if (p.takeWord("if")) try p.expression() else 0;
            const again = p.takeWord("recursive");
            try p.close("%}");
            const inside = try p.body(&.{ "endfor", "else" });
            var other: u32 = 0;
            if (is(p.ended, "else")) {
                try p.close("%}");
                other = try p.body(&.{"endfor"});
            }
            try p.close("%}");
            const more = try p.node(.{ .kind = .group, .a = other, .b = names, .c = @intFromBool(again) });
            return p.node(.{ .kind = .each, .a = items, .b = inside, .c = filter, .d = more });
        }
        if (is(w, "set")) {
            const target = try p.targets();
            if (p.take("=")) {
                const all = try p.several(true);
                try p.close("%}");
                return p.node(.{ .kind = .set, .a = target, .b = all });
            }
            const through = try p.filters(try p.node(.{ .kind = .held }));
            try p.close("%}");
            const inside = try p.body(&.{"endset"});
            try p.close("%}");
            return p.node(.{ .kind = .set_block, .a = target, .b = inside, .c = through });
        }
        if (is(w, "macro")) {
            const name = p.word() orelse return p.bad("a macro without a name");
            if (!p.take("(")) return p.bad("a macro without brackets");
            const first = try p.parameters();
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
        if (is(w, "raw")) return p.raw();
        if (is(w, "do")) {
            const v = try p.several(true);
            try p.close("%}");
            return p.node(.{ .kind = .run, .a = v });
        }
        if (is(w, "with")) {
            var first: u32 = 0;
            var last: u32 = 0;
            while (p.peekWord() != null) {
                const name = p.word().?;
                if (!p.take("=")) return p.bad("a name without a value");
                try p.append(&first, &last, try p.node(.{ .kind = .named, .text = name, .a = try p.expression() }));
                if (!p.take(",")) break;
            }
            try p.close("%}");
            const inside = try p.body(&.{"endwith"});
            try p.close("%}");
            return p.node(.{ .kind = .with, .a = first, .b = inside });
        }
        if (is(w, "filter")) {
            const name = p.word() orelse return p.bad("a filter without a name");
            const args = if (p.take("(")) try p.arguments() else 0;
            const start = try p.node(.{ .kind = .filter, .text = name, .a = try p.node(.{ .kind = .held }), .b = args });
            const through = try p.filters(start);
            try p.close("%}");
            const inside = try p.body(&.{"endfilter"});
            try p.close("%}");
            return p.node(.{ .kind = .filter_block, .a = through, .b = inside });
        }
        if (is(w, "call")) {
            const names = if (p.take("(")) try p.parameters() else 0;
            const what = try p.expression();
            if (p.t.nodes[what].kind != .call) return p.bad("a call block without a call");
            try p.close("%}");
            const inside = try p.body(&.{"endcall"});
            try p.close("%}");
            const macro = try p.node(.{ .kind = .macro, .text = "caller", .a = names, .b = inside });
            return p.node(.{ .kind = .call_block, .a = what, .b = macro });
        }
        if (is(w, "autoescape") or is(w, "block")) {
            // Nothing is a web page here, and no other template fills a block.
            if (is(w, "block")) {
                _ = p.word() orelse return p.bad("a block without a name");
                if (!p.takeWord("scoped")) _ = p.takeWord("required");
            } else if (p.t.nodes[try p.expression()].kind != .no) return p.unknown("text made safe for web pages");
            try p.close("%}");
            const inside = try p.body(&.{if (is(w, "block")) "endblock" else "endautoescape"});
            _ = p.word();
            try p.close("%}");
            return p.node(.{ .kind = .with, .b = inside });
        }
        for ([_][]const u8{ "include", "import", "from", "extends" }) |x| if (is(w, x)) return p.unknown("another file, which a chat template does not have,");
        return p.unknown("a block of an unknown kind");
    }
    /// The names a macro takes, after its bracket.
    fn parameters(p: *Parser) Error!u32 {
        var first: u32 = 0;
        var last: u32 = 0;
        while (!p.take(")")) {
            const param = p.word() orelse return p.bad("a macro's names");
            const usual = if (p.take("=")) try p.expression() else 0;
            try p.append(&first, &last, try p.node(.{ .kind = .named, .text = param, .a = usual }));
            _ = p.take(",");
        }
        return first;
    }
    /// Text up to `endraw`, as it stands.
    fn raw(p: *Parser) Error!u32 {
        p.space();
        const open = p.src[p.at..];
        const strip = std.mem.startsWith(u8, open, "-%}");
        if (!strip and !std.mem.startsWith(u8, open, "%}")) return p.bad("the end of a tag");
        p.at += if (strip) 3 else 2;
        const start = p.at;
        var from = start;
        while (std.mem.indexOfPos(u8, p.src, from, "{%")) |k| : (from = k + 2) {
            p.at = k + 2;
            const mark: u8 = if (p.at < p.src.len) p.src[p.at] else 0;
            if (mark == '-' or mark == '+') p.at += 1;
            if (!p.takeWord("endraw")) continue;
            var words = p.src[start..k];
            if (strip) words = std.mem.trimStart(u8, words, " \t\r\n");
            const bare = std.mem.trimEnd(u8, words, " \t");
            if (mark == '-') {
                words = std.mem.trimEnd(u8, words, " \t\r\n");
            } else if (mark != '+' and std.mem.endsWith(u8, bare, "\n")) words = bare;
            try p.close("%}");
            return p.node(.{ .kind = .words, .text = words });
        }
        return p.bad("a block without an end");
    }
    fn tagEnds(p: *Parser) bool {
        p.space();
        for ([_][]const u8{ "%}", "-%}", "+%}", "}}", "-}}" }) |x| if (std.mem.startsWith(u8, p.src[p.at..], x)) return true;
        return p.at >= p.src.len;
    }
    /// An expression, or some with commas between, which are one list.
    fn several(p: *Parser, choices: bool) Error!u32 {
        const v = if (choices) try p.expression() else try p.either();
        if (!p.take(",")) return v;
        var first: u32 = 0;
        var last: u32 = 0;
        try p.append(&first, &last, try p.node(.{ .kind = .group, .a = v }));
        while (!p.tagEnds()) {
            try p.append(&first, &last, try p.node(.{ .kind = .group, .a = if (choices) try p.expression() else try p.either() }));
            if (!p.take(",")) break;
        }
        return p.node(.{ .kind = .tuple, .a = first });
    }
    fn filters(p: *Parser, start: u32) Error!u32 {
        var v = start;
        while (p.sign("|")) {
            const name = p.word() orelse return p.bad("a filter without a name");
            const args = if (p.take("(")) try p.arguments() else 0;
            v = try p.node(.{ .kind = .filter, .text = name, .a = v, .b = args });
        }
        return v;
    }
    /// Names on the left side: "a", "a, b", "a, (b, c)" or "a.b".
    fn targets(p: *Parser) Error!u32 {
        var first: u32 = 0;
        var last: u32 = 0;
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 60) return p.unknown("names this deep");
        while (true) {
            if (p.take("(") or p.take("[")) {
                const inner = try p.targets();
                if (!p.take(")") and !p.take("]")) return p.bad("a bracket");
                try p.append(&first, &last, try p.node(.{ .kind = .tuple, .a = inner }));
                if (!p.take(",")) break;
                continue;
            }
            // (a comma may stand at the end)
            const next = p.peekWord();
            if (first != 0 and (next == null or std.mem.eql(u8, next.?, "in"))) {
                // One name and a comma is still a list of one.
                if (p.t.nodes[first].next == 0) first = try p.node(.{ .kind = .tuple, .a = first });
                break;
            }
            const name = p.word() orelse return p.bad("a name");
            var n = try p.node(.{ .kind = .name, .text = name });
            if (p.take(".")) n = try p.node(.{ .kind = .attribute, .a = n, .text = p.word() orelse return p.bad("a name") });
            try p.append(&first, &last, n);
            if (!p.take(",")) break;
        }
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
        // "a < b < c" is "a < b and b < c".
        var left = v;
        var many = false;
        while (true) {
            const kind: Kind = if (p.sign("==")) .equal else if (p.sign("!=")) .unequal else if (p.sign("<=")) .most else if (p.sign(">=")) .least else if (p.sign("<")) .below else if (p.sign(">")) .above else if (p.takeWord("in")) .in else blk: {
                const mark = p.at;
                if (p.takeWord("not") and p.takeWord("in")) break :blk .not_in;
                p.at = mark;
                return v;
            };
            const right = try p.added();
            const one = try p.node(.{ .kind = kind, .a = left, .b = right });
            v = if (many) try p.node(.{ .kind = .@"and", .a = v, .b = one }) else one;
            many = true;
            left = right;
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
        var v = try p.raised();
        while (true) {
            const kind: Kind = if (p.sign("//")) .whole_over else if (p.sign("*")) .times else if (p.sign("/")) .over else if (p.sign("%")) .rest else return v;
            v = try p.node(.{ .kind = kind, .a = v, .b = try p.raised() });
        }
    }
    fn raised(p: *Parser) Error!u32 {
        var v = try p.single(true);
        while (p.sign("**")) v = try p.node(.{ .kind = .power, .a = v, .b = try p.single(true) });
        return v;
    }
    /// A sign before a value is taken before a filter behind it.
    fn single(p: *Parser, behind: bool) Error!u32 {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 60) return p.unknown("an expression this deep");
        var v = if (p.sign("-")) try p.node(.{ .kind = .minus, .a = try p.single(false) }) else if (p.sign("+")) try p.single(false) else try p.primary();
        v = try p.after(v);
        while (behind) {
            const before = v;
            v = try p.filters(v);
            if (v != before) {
                // The result of a filter can be called.
                v = if (p.at < p.src.len and p.src[p.at] == '(') try p.after(v) else v;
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
        return v;
    }
    /// Whether a value begins here, for a test's argument without brackets.
    fn starts(p: *Parser) bool {
        if (p.peekWord()) |w| {
            for ([_][]const u8{ "else", "or", "and", "is", "if", "in", "not" }) |x| if (std.mem.eql(u8, w, x)) return false;
            return true;
        }
        return p.at < p.src.len and (std.ascii.isDigit(p.src[p.at]) or std.mem.indexOfScalar(u8, "'\"[{(", p.src[p.at]) != null);
    }
    fn after(p: *Parser, start: u32) Error!u32 {
        var v = start;
        while (true) {
            if (p.take(".")) {
                p.space();
                const digits = std.mem.indexOfNonePos(u8, p.src, p.at, "0123456789") orelse p.src.len;
                if (digits > p.at) {
                    v = try p.node(.{ .kind = .index, .a = v, .b = try p.node(.{ .kind = .int, .text = p.src[p.at..digits] }) });
                    p.at = digits;
                } else v = try p.node(.{ .kind = .attribute, .a = v, .text = p.word() orelse return p.bad("a name") });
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
            if (n == 0 and p.take("**")) n = try p.node(.{ .kind = .spread_map, .a = try p.expression() });
            if (n == 0 and p.take("*")) n = try p.node(.{ .kind = .spread, .a = try p.expression() });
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
            if (c == '0' and p.at + 1 < p.src.len and std.mem.indexOfScalar(u8, "xXoObB", p.src[p.at + 1]) != null) {
                p.at += 2;
                while (p.at < p.src.len and (std.ascii.isHex(p.src[p.at]) or p.src[p.at] == '_')) p.at += 1;
                return p.node(.{ .kind = .int, .text = p.src[start..p.at] });
            }
            const digits = "0123456789_";
            p.at = std.mem.indexOfNonePos(u8, p.src, p.at, digits) orelse p.src.len;
            var parts = false;
            if (p.at + 1 < p.src.len and p.src[p.at] == '.' and std.ascii.isDigit(p.src[p.at + 1])) {
                p.at = std.mem.indexOfNonePos(u8, p.src, p.at + 1, digits) orelse p.src.len;
                parts = true;
            }
            if (p.at + 1 < p.src.len and (p.src[p.at] | 32) == 'e') {
                const from = p.at + 1 + @as(usize, @intFromBool(p.src[p.at + 1] == '-' or p.src[p.at + 1] == '+'));
                if (from < p.src.len and std.ascii.isDigit(p.src[from])) {
                    p.at = std.mem.indexOfNonePos(u8, p.src, from, digits) orelse p.src.len;
                    parts = true;
                }
            }
            return p.node(.{ .kind = if (parts) .real else .int, .text = p.src[start..p.at] });
        }
        if (p.take("(")) {
            if (p.take(")")) return p.node(.{ .kind = .tuple });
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
                return p.node(.{ .kind = .tuple, .a = v });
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
        const escaped = p.src[start..end];
        if (plain) return escaped;
        const t = p.t;
        if (escaped.len > t.strings.len - t.strings_len) return error.TemplateTooLong;
        const to = t.strings[t.strings_len..];
        var n: usize = 0;
        var i: usize = 0;
        while (i < escaped.len) : (i += 1) {
            if (escaped[i] != '\\') {
                to[n] = escaped[i];
                n += 1;
                continue;
            }
            i += 1;
            switch (escaped[i]) {
                'n' => to[n] = '\n',
                't' => to[n] = '\t',
                'r' => to[n] = '\r',
                '\\', '\'', '"' => to[n] = escaped[i],
                'x', 'u', 'U' => {
                    const digits: usize = if (escaped[i] == 'x') 2 else if (escaped[i] == 'u') 4 else 8;
                    if (i + digits >= escaped.len) return p.bad("an escape");
                    const cp = std.fmt.parseInt(u32, escaped[i + 1 ..][0..digits], 16) catch return p.bad("an escape");
                    var b: [4]u8 = undefined;
                    const k = std.unicode.utf8Encode(std.math.cast(u21, cp) orelse return p.bad("an escape"), &b) catch return p.bad("an escape");
                    @memcpy(to[n..][0..k], b[0..k]);
                    n += k;
                    i += digits;
                    continue;
                },
                'a', 'b', 'f', 'v' => to[n] = switch (escaped[i]) {
                    'a' => 7,
                    'b' => 8,
                    'f' => 12,
                    else => 11,
                },
                '0'...'7' => {
                    var code: u32 = 0;
                    var k: usize = 0;
                    while (k < 3 and i + k < escaped.len and escaped[i + k] >= '0' and escaped[i + k] <= '7') : (k += 1) code = code * 8 + escaped[i + k] - '0';
                    var b: [4]u8 = undefined;
                    const size = std.unicode.utf8Encode(@intCast(code), &b) catch unreachable;
                    @memcpy(to[n..][0..size], b[0..size]);
                    n += size;
                    i += k - 1;
                    continue;
                },
                // A line end after the sign is no part of the text.
                '\n' => continue,
                else => {
                    to[n] = '\\';
                    to[n + 1] = escaped[i];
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
    values: [32768]Value = undefined,
    values_n: u32 = 0,
    pairs: [16384]Pair = undefined,
    pairs_n: u32 = 0,
    heads: [16384]Head = undefined,
    heads_n: u32 = 0,
    vars: [512]Var = undefined,
    vars_n: u32 = 0,
    /// The names that calls being made now give.
    names: [256]Var = undefined,
    names_n: u32 = 0,
    /// Where this loop's or macro's own names begin.
    frame: u32 = 0,
    /// A macro sees its own names, from `base` on, and the first `outer`.
    base: u32 = 0,
    outer: u32 = 0,
    /// How many names are the template's own.
    top: u32 = 0,
    loops: [32]Loop = undefined,
    loops_n: u32 = 0,
    /// What a block with a filter has said.
    held: Value = .undefined,
    now: ?Now = null,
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
        r.now = input.now;
        r.used = 0;
        r.out_len = 0;
        r.values_n = 0;
        r.pairs_n = 0;
        r.heads_n = 0;
        r.vars_n = 0;
        r.names_n = 0;
        r.frame = 0;
        r.base = 0;
        r.outer = 0;
        r.top = 0;
        r.loops_n = 0;
        r.held = .undefined;
        r.depth = 0;
        r.steps = 0;
        r.trouble_len = 0;
        const all = try r.take(input.messages.len);
        const role: Value = .{ .text = try r.put("role", 0) };
        const content: Value = .{ .text = try r.put("content", 0) };
        for (input.messages, 0..) |m, i| {
            const one = try r.newMap(2);
            try r.keep(one, role, .{ .text = try r.put(m.role, 0) });
            try r.keep(one, content, .{ .text = try r.put(m.content, m.mark) });
            r.values[all.at + i] = .{ .map = one };
        }
        try r.let("messages", try r.listOf(all, .list));
        try r.let("add_generation_prompt", .{ .yes = input.ask });
        try r.let("bos_token", .{ .text = try r.put(input.bos, 0) });
        try r.let("eos_token", .{ .text = try r.put(input.eos, 0) });
        try r.let("tools", .none);
        for ([_]Function{ .raise_exception, .namespace, .range, .dict, .strftime_now, .cycler, .joiner }) |f| try r.let(@tagName(f), .{ .function = f });
        _ = try r.statements(t.first);
        return .{ .text = r.out[0..r.out_len], .marks = r.out_marks[0..r.out_len] };
    }
    pub fn problem(r: *const Room) []const u8 {
        return r.trouble[0..r.trouble_len];
    }

    pub fn fail(r: *Room, err: Error, what: []const u8, name: []const u8) Error {
        const s = std.fmt.bufPrint(&r.trouble, "{s} {s}", .{ what[0..@min(120, what.len)], name[0..@min(60, name.len)] }) catch "";
        r.trouble_len = s.len;
        return err;
    }
    pub fn unknown(r: *Room, what: []const u8, name: []const u8) Error {
        return r.fail(error.TemplateUnsupported, what, name);
    }

    // ── Texts ───────────────────────────────────────────────────────────

    pub fn put(r: *Room, s: []const u8, mark: u8) Error!Text {
        if (s.len > r.bytes.len - r.used) return error.TextTooLong;
        @memcpy(r.bytes[r.used..][0..s.len], s);
        @memset(r.marks[r.used..][0..s.len], mark);
        r.used += s.len;
        return .{ .at = @intCast(r.used - s.len), .len = @intCast(s.len) };
    }
    pub fn str(r: *const Room, t: Text) []const u8 {
        return r.bytes[t.at..][0..t.len];
    }
    /// Adds to the text made last.
    pub fn grow(r: *Room, to: *Text, t: Text) Error!void {
        if (t.len > r.bytes.len - r.used) return error.TextTooLong;
        std.mem.copyForwards(u8, r.bytes[r.used..][0..t.len], r.bytes[t.at..][0..t.len]);
        std.mem.copyForwards(u8, r.marks[r.used..][0..t.len], r.marks[t.at..][0..t.len]);
        r.used += t.len;
        to.len += t.len;
    }
    /// The same for the template's own words, or a letter with a mark.
    pub fn add(r: *Room, to: *Text, s: []const u8, mark: u8) Error!void {
        to.len += (try r.put(s, mark)).len;
    }
    pub fn fresh(r: *const Room) Text {
        return .{ .at = @intCast(r.used) };
    }
    pub fn glue(r: *Room, a: Text, b: Text) Error!Value {
        var t = r.fresh();
        if (a.at + a.len == r.used) t = a else try r.grow(&t, a);
        try r.grow(&t, b);
        return .{ .text = t };
    }

    // ── Lists and maps ──────────────────────────────────────────────────

    pub fn take(r: *Room, n: usize) Error!Span {
        if (n > r.values.len - r.values_n) return error.TextTooLong;
        defer r.values_n += @intCast(n);
        return .{ .at = r.values_n, .len = @intCast(n) };
    }
    fn head(r: *Room, h: Head) Error!u32 {
        if (r.heads_n == r.heads.len) return error.TextTooLong;
        r.heads[r.heads_n] = h;
        r.heads_n += 1;
        return r.heads_n - 1;
    }
    /// These values as a list; no other list may lie in the same place.
    pub fn listOf(r: *Room, s: Span, sort: Head.Sort) Error!Value {
        return .{ .list = try r.head(.{ .at = s.at, .len = s.len, .cap = s.len, .sort = sort }) };
    }
    pub fn span(r: *const Room, list: u32) Span {
        return .{ .at = r.heads[list].at, .len = r.heads[list].len };
    }
    pub fn push(r: *Room, list: u32, v: Value) Error!void {
        const h = &r.heads[list];
        if (h.len == h.cap) {
            if (h.at + h.cap == r.values_n and r.values_n < r.values.len) {
                r.values_n += 1;
                h.cap += 1;
            } else {
                const to = try r.take(2 * @as(usize, h.cap) + 4);
                std.mem.copyForwards(Value, r.values[to.at..][0..h.len], r.values[h.at..][0..h.len]);
                h.at = to.at;
                h.cap = to.len;
            }
        }
        r.values[h.at + h.len] = v;
        h.len += 1;
    }
    pub fn newMap(r: *Room, expected: usize) Error!u32 {
        if (expected > r.pairs.len - r.pairs_n) return error.TextTooLong;
        const h = try r.head(.{ .at = r.pairs_n, .cap = @intCast(expected) });
        r.pairs_n += @intCast(expected);
        return h;
    }
    pub fn pairsOf(r: *Room, map: u32) []Pair {
        const h = r.heads[map];
        return r.pairs[h.at..][0..h.len];
    }
    pub fn lookUp(r: *Room, map: u32, key: Value) ?*Pair {
        for (r.pairsOf(map)) |*p| if (r.same(p.key, key)) return p;
        return null;
    }
    pub fn keep(r: *Room, map: u32, key: Value, v: Value) Error!void {
        if (r.lookUp(map, key)) |p| {
            p.value = v;
            return;
        }
        switch (key) {
            .text, .int, .real, .yes, .none => {},
            .list => |l| if (r.heads[l].sort == .list) return r.unknown("a key that is a", "list"),
            else => return r.unknown("a key that is", @tagName(key)),
        }
        const h = &r.heads[map];
        if (h.len == h.cap) {
            if (h.at + h.cap == r.pairs_n and r.pairs_n < r.pairs.len) {
                r.pairs_n += 1;
                h.cap += 1;
            } else {
                const more = 2 * h.cap + 4;
                if (more > r.pairs.len - r.pairs_n) return error.TextTooLong;
                std.mem.copyForwards(Pair, r.pairs[r.pairs_n..][0..h.len], r.pairs[h.at..][0..h.len]);
                h.at = r.pairs_n;
                h.cap = more;
                r.pairs_n += more;
            }
        }
        r.pairs[h.at + h.len] = .{ .key = key, .value = v };
        h.len += 1;
    }

    // ── Names ───────────────────────────────────────────────────────────

    pub fn let(r: *Room, name: []const u8, v: Value) Error!void {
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
        if (r.frame == 0) r.top = r.vars_n;
    }
    fn find(r: *Room, name: []const u8) Error!Value {
        var i = r.vars_n;
        while (i > r.base) {
            i -= 1;
            if (std.mem.eql(u8, r.vars[i].name, name)) return r.vars[i].value;
        }
        if (r.base > 0) {
            // What a macro got beyond what it asked for.
            if (std.mem.eql(u8, name, "varargs")) return r.listOf(.{}, .tuple);
            if (std.mem.eql(u8, name, "kwargs")) return .{ .map = try r.newMap(0) };
        }
        i = r.outer;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, r.vars[i].name, name)) return r.vars[i].value;
        }
        return .undefined;
    }

    // ── Statements ──────────────────────────────────────────────────────

    fn say(r: *Room, v: Value) Error!void {
        const t = try tools.textOf(r, v);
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
                .run => _ = try r.eval(n.a),
                .group => {
                    const f = try r.statements(n.a);
                    if (f != .on) return f;
                },
                .branch => {
                    const f = try r.statements(if (r.truth(try r.eval(n.a))) n.b else n.c);
                    if (f != .on) return f;
                },
                .each => try r.loop(at, try r.items(try r.eval(n.a)), 0),
                .set => {
                    const v = try r.eval(n.b);
                    if (r.t.nodes[n.a].next == 0) try r.assign(n.a, v) else try r.spread(n.a, v);
                },
                .set_block => {
                    const v = try r.through(n.b, n.c);
                    try r.assign(n.a, v);
                },
                .filter_block => try r.say(try r.through(n.b, n.a)),
                .with => {
                    // The values know nothing of each other.
                    const values_at = r.names_n;
                    defer r.names_n = values_at;
                    var i = n.a;
                    while (i != 0) : (i = r.t.nodes[i].next) try r.called(r.t.nodes[i].text, try r.eval(r.t.nodes[i].a));
                    const frame = r.frame;
                    const vars = r.vars_n;
                    defer {
                        r.frame = frame;
                        r.vars_n = vars;
                    }
                    r.frame = vars;
                    for (r.names[values_at..r.names_n]) |x| try r.let(x.name, x.value);
                    const f = try r.statements(n.b);
                    if (f != .on) return f;
                },
                .macro => {
                    try r.let(n.text, .{ .macro = .{ .node = at, .scope = everywhere } });
                    // Inside of something it sees what stands there now, and
                    // itself.
                    if (r.frame != 0) try r.let(n.text, .{ .macro = .{ .node = at, .scope = r.vars_n } });
                },
                .call_block => try r.say(try r.call(&r.t.nodes[n.a], .{ .macro = .{ .node = n.b, .scope = r.vars_n } })),
                .leave => return .leave,
                .again => return .again,
                else => unreachable,
            }
        }
        return .on;
    }
    /// What the statements say, put through filters.
    fn through(r: *Room, first: u32, how: u32) Error!Value {
        const mark = r.out_len;
        const frame = r.frame;
        const vars = r.vars_n;
        r.frame = vars;
        _ = try r.statements(first);
        r.frame = frame;
        r.vars_n = vars;
        const before = r.held;
        r.held = try r.catchUp(mark);
        const v = try r.eval(how);
        r.held = before;
        return v;
    }
    fn assign(r: *Room, target: u32, v: Value) Error!void {
        const n = &r.t.nodes[target];
        if (n.kind == .name) return r.let(n.text, v);
        if (n.kind == .tuple) return r.spread(n.a, v);
        const of = try r.eval(n.a);
        if (of != .space) return r.unknown("setting a part of", r.t.nodes[n.a].text);
        try r.keep(of.space, .{ .text = try r.put(n.text, 0) }, v);
    }
    fn spread(r: *Room, targets: u32, v: Value) Error!void {
        const all = try r.items(v);
        var at = targets;
        for (0..all.len) |i| {
            if (at == 0) return r.unknown("too many values for the names", "");
            try r.assign(at, r.values[all.at + i]);
            at = r.t.nodes[at].next;
        }
        if (at != 0) return r.unknown("too few values for the names", "");
    }
    fn loop(r: *Room, node: u32, given: Span, deep: u32) Error!void {
        const n = &r.t.nodes[node];
        const more = &r.t.nodes[n.d];
        const one = r.t.nodes[more.b].next == 0;
        var all = given;
        const frame = r.frame;
        const vars = r.vars_n;
        defer {
            r.frame = frame;
            r.vars_n = vars;
        }
        r.frame = vars;
        if (n.c != 0) {
            const kept = try r.take(all.len);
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
        r.loops[me] = .{ .i = 0, .items = all, .node = node, .depth = deep };
        for (0..all.len) |i| {
            r.vars_n = vars;
            r.loops[me].i = @intCast(i);
            const v = r.values[all.at + i];
            if (one) try r.assign(more.b, v) else try r.spread(more.b, v);
            try r.let("loop", .{ .loop = me });
            if (try r.statements(n.b) == .leave) break;
        }
    }
    /// What a loop goes over. (A list may change meanwhile; not its place.)
    pub fn items(r: *Room, v: Value) Error!Span {
        switch (v) {
            .list => |l| return r.span(l),
            .map => |m| {
                const s = try r.take(r.pairsOf(m).len);
                for (r.pairsOf(m), 0..) |p, i| r.values[s.at + i] = p.key;
                return s;
            },
            .text => |t| {
                const s = try r.take(points(r.str(t)));
                var at = t.at;
                for (0..s.len) |i| {
                    const len = signLen(r.bytes[at .. t.at + t.len]);
                    r.values[s.at + i] = .{ .text = .{ .at = at, .len = len } };
                    at += len;
                }
                return s;
            },
            .undefined => return .{},
            else => return r.unknown("a loop over", @tagName(v)),
        }
    }

    // ── Expressions ─────────────────────────────────────────────────────

    pub fn truth(r: *const Room, v: Value) bool {
        return switch (v) {
            .undefined, .none => false,
            .yes => |x| x,
            .int => |x| x != 0,
            .real => |x| x != 0,
            .text => |t| t.len != 0,
            .list, .map => |s| r.heads[s].len != 0,
            else => true,
        };
    }
    fn plain(v: Value) ?f64 {
        return switch (v) {
            .yes => |x| @floatFromInt(@intFromBool(x)),
            .int => |x| @floatFromInt(x),
            .real => |x| x,
            else => null,
        };
    }
    pub fn same(r: *const Room, a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) {
            const x = plain(a) orelse return false;
            return x == (plain(b) orelse return false);
        }
        return switch (a) {
            .undefined, .none => true,
            .yes => |x| x == b.yes,
            .int => |x| x == b.int,
            .real => |x| x == b.real,
            .text => |t| std.mem.eql(u8, r.str(t), r.str(b.text)),
            .list => |l| {
                if (l == b.list) return true;
                const x = r.heads[l];
                const y = r.heads[b.list];
                if (x.len != y.len or (x.sort == .list) != (y.sort == .list)) return false;
                for (0..x.len) |i| if (!r.same(r.values[x.at + i], r.values[y.at + i])) return false;
                return true;
            },
            .map => |m| {
                if (m == b.map) return true;
                const x = r.heads[m];
                const y = r.heads[b.map];
                if (x.len != y.len) return false;
                for (r.pairs[x.at..][0..x.len]) |p| {
                    for (r.pairs[y.at..][0..y.len]) |q| {
                        if (r.same(p.key, q.key)) {
                            if (!r.same(p.value, q.value)) return false;
                            break;
                        }
                    } else return false;
                }
                return true;
            },
            .space => |s| s == b.space,
            .wheel => |w| w == b.wheel,
            .loop => |l| l == b.loop,
            .macro => |m| m.node == b.macro.node,
            .function => |f| f == b.function,
        };
    }
    /// Which comes first.
    pub fn order(r: *Room, a: Value, b: Value) Error!std.math.Order {
        if (a == .int and b == .int) return std.math.order(a.int, b.int);
        if (plain(a)) |x| if (plain(b)) |y| return std.math.order(x, y);
        if (a == .text and b == .text) return std.mem.order(u8, r.str(a.text), r.str(b.text));
        if (a == .list and b == .list) {
            const x = r.span(a.list);
            const y = r.span(b.list);
            for (0..@min(x.len, y.len)) |i| {
                const o = try r.order(r.values[x.at + i], r.values[y.at + i]);
                if (o != .eq) return o;
            }
            return std.math.order(x.len, y.len);
        }
        return r.unknown("which is less of", @tagName(if (plain(a) == null) a else b));
    }
    pub fn number(r: *Room, v: Value) Error!i64 {
        return switch (v) {
            .int => |x| x,
            .yes => |x| @intFromBool(x),
            else => r.unknown("a number out of", @tagName(v)),
        };
    }

    pub fn eval(r: *Room, at: u32) Error!Value {
        r.depth += 1;
        defer r.depth -= 1;
        r.steps += 1;
        if (r.depth > 200 or r.steps > 2_000_000) return error.TextTooLong;
        const n = &r.t.nodes[at];
        switch (n.kind) {
            .group, .named => return r.eval(n.a),
            .held => return r.held,
            .text => return .{ .text = try r.put(n.text, 0) },
            .int => return .{ .int = std.fmt.parseInt(i64, n.text, 0) catch std.fmt.parseInt(i64, n.text, 10) catch return r.unknown("the number", n.text) },
            .real => return .{ .real = std.fmt.parseFloat(f64, n.text) catch return r.unknown("the number", n.text) },
            .yes => return .{ .yes = true },
            .no => return .{ .yes = false },
            .none => return .none,
            .name => return r.find(n.text),
            .attribute => return tools.attribute(r, try r.eval(n.a), n.text),
            .index => {
                const of = try r.eval(n.a);
                return tools.part(r, of, try r.eval(n.b));
            },
            .slice => return r.slice(n),
            .call => return r.call(n, null),
            .filter => {
                const names_at = r.names_n;
                defer r.names_n = names_at;
                const v = try r.eval(n.a);
                return tools.filter(r, n.text, v, try r.arguments(n.b, null));
            },
            .@"test" => {
                const names_at = r.names_n;
                defer r.names_n = names_at;
                const v = try r.eval(n.a);
                return .{ .yes = try tools.checks(r, n.text, v, try r.arguments(n.b, null)) };
            },
            .not => return .{ .yes = !r.truth(try r.eval(n.a)) },
            .minus => {
                const v = try r.eval(n.a);
                return if (v == .real) .{ .real = -v.real } else .{ .int = 0 -| try r.number(v) };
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
            .list, .tuple => {
                const s = try r.take(r.count(n.a));
                var i = n.a;
                for (0..s.len) |k| {
                    r.values[s.at + k] = try r.eval(i);
                    i = r.t.nodes[i].next;
                }
                return r.listOf(s, if (n.kind == .list) .list else .tuple);
            },
            .map => {
                const m = try r.newMap(r.count(n.a));
                var i = n.a;
                while (i != 0) : (i = r.t.nodes[i].next) {
                    const key = try r.eval(r.t.nodes[i].a);
                    try r.keep(m, key, try r.eval(r.t.nodes[i].b));
                }
                return .{ .map = m };
            },
            else => {
                const a = try r.eval(n.a);
                return r.both(n.kind, a, try r.eval(n.b));
            },
        }
    }
    /// How many nodes hang one behind the other.
    fn count(r: *const Room, first: u32) usize {
        var n: usize = 0;
        var i = first;
        while (i != 0) : (i = r.t.nodes[i].next) n += 1;
        return n;
    }
    fn both(r: *Room, kind: Kind, a: Value, b: Value) Error!Value {
        switch (kind) {
            .equal => return .{ .yes = r.same(a, b) },
            .unequal => return .{ .yes = !r.same(a, b) },
            .join => {
                // (the first text may be made here, and the second after it)
                const x = try tools.textOf(r, a);
                return r.glue(x, try tools.textOf(r, b));
            },
            .in, .not_in => return .{ .yes = try r.holds(b, a) == (kind == .in) },
            .plus => {
                if (a == .text and b == .text) return r.glue(a.text, b.text);
                if (a == .list and b == .list) {
                    const x = r.span(a.list);
                    const y = r.span(b.list);
                    const s = try r.take(x.len + y.len);
                    @memcpy(r.values[s.at..][0..x.len], r.values[x.at..][0..x.len]);
                    @memcpy(r.values[s.at + x.len ..][0..y.len], r.values[y.at..][0..y.len]);
                    return r.listOf(s, r.heads[a.list].sort);
                }
            },
            .times => {
                if (a == .text or a == .list) return r.times(a, try r.number(b));
                if (b == .text or b == .list) return r.times(b, try r.number(a));
            },
            .rest => if (a == .text) return tools.percent(r, a.text, b),
            .below, .above, .most, .least => {
                if (plain(a)) |x| if (plain(b)) |y| if (std.math.isNan(x) or std.math.isNan(y)) return .{ .yes = false };
                const o = try r.order(a, b);
                return .{ .yes = switch (kind) {
                    .below => o == .lt,
                    .above => o == .gt,
                    .most => o != .gt,
                    else => o != .lt,
                } };
            },
            else => {},
        }
        if (a == .real or b == .real or kind == .over or (kind == .power and b == .int and b.int < 0)) {
            const x: f64 = if (a == .real) a.real else @floatFromInt(try r.number(a));
            const y: f64 = if (b == .real) b.real else @floatFromInt(try r.number(b));
            if (y == 0 and (kind == .over or kind == .whole_over or kind == .rest)) return r.unknown("dividing by", "0");
            return .{ .real = switch (kind) {
                .plus => x + y,
                .less => x - y,
                .times => x * y,
                .over => x / y,
                .whole_over => @floor(x / y),
                .rest => x - y * @floor(x / y),
                .power => std.math.pow(f64, x, y),
                else => unreachable,
            } };
        }
        const x = try r.number(a);
        const y = try r.number(b);
        return .{ .int = switch (kind) {
            .plus => x +| y,
            .less => x -| y,
            .times => x *| y,
            .whole_over => if (y == 0) return r.unknown("dividing by", "0") else if (y == -1) 0 -| x else @divFloor(x, y),
            .rest => if (y == 0) return r.unknown("the rest by", "0") else if (y == -1) 0 else blk: {
                const m = @rem(x, y);
                break :blk if (m != 0 and (m < 0) != (y < 0)) m + y else m;
            },
            .power => std.math.powi(i64, x, y) catch return r.unknown("a power that is", "too large"),
            else => unreachable,
        } };
    }
    pub fn holds(r: *Room, where: Value, a: Value) Error!bool {
        return switch (where) {
            .text => |t| a == .text and std.mem.indexOf(u8, r.str(t), r.str(a.text)) != null,
            .list => |l| {
                const s = r.span(l);
                for (0..s.len) |i| if (r.same(a, r.values[s.at + i])) return true;
                return false;
            },
            .map => |m| r.lookUp(m, a) != null,
            .undefined => false,
            else => r.unknown("looking into", @tagName(where)),
        };
    }
    fn times(r: *Room, v: Value, n: i64) Error!Value {
        const size: usize = if (v == .text) v.text.len else r.span(v.list).len;
        const many: usize = if (n <= 0 or size == 0) 0 else @intCast(@min(n, 1 << 30));
        if (v == .text) {
            if (many * size > r.bytes.len) return error.TextTooLong;
            var t = r.fresh();
            for (0..many) |_| try r.grow(&t, v.text);
            return .{ .text = t };
        }
        const s = try r.take(many * size);
        const from = r.span(v.list);
        for (0..many) |i| @memcpy(r.values[s.at + i * size ..][0..size], r.values[from.at..][0..size]);
        return r.listOf(s, r.heads[v.list].sort);
    }

    /// The signs `from` to `to` of a text that has as many.
    pub fn signs(r: *const Room, t: Text, from: i64, to: i64) Text {
        var at = t.at;
        var start = at;
        for (0..@intCast(to)) |i| {
            if (i == from) start = at;
            at += signLen(r.bytes[at .. t.at + t.len]);
        }
        return .{ .at = start, .len = at - start };
    }
    fn slice(r: *Room, n: *const Node) Error!Value {
        const of = try r.eval(n.a);
        if (of != .text and of != .list) return r.unknown("a slice of", @tagName(of));
        const from: Value = if (n.b == 0) .none else try r.eval(n.b);
        const to: Value = if (n.c == 0) .none else try r.eval(n.c);
        const by: Value = if (n.d == 0) .none else try r.eval(n.d);
        return r.cut(of, from, to, if (by == .none) 1 else try r.number(by));
    }
    /// A text may be long: its signs are counted, not listed.
    pub fn cut(r: *Room, of: Value, from: Value, to: Value, step: i64) Error!Value {
        const size: i64 = if (of == .text) @intCast(points(r.str(of.text))) else r.span(of.list).len;
        if (step == 0 or step == std.math.minInt(i64)) return r.unknown("a slice with step", "0");
        const ends = struct {
            fn f(v: i64, len: i64, low: i64, high: i64) i64 {
                return std.math.clamp(if (v < 0) v + len else v, low, high);
            }
        }.f;
        const low: i64 = if (step > 0) 0 else -1;
        const high = if (step > 0) size else size - 1;
        const start = if (from == .none) (if (step > 0) low else high) else ends(try r.number(from), size, low, high);
        const end = if (to == .none) (if (step > 0) high else low) else ends(try r.number(to), size, low, high);
        if (of == .text and step == 1) return .{ .text = if (start >= end) .{} else r.signs(of.text, start, end) };
        const s = try r.items(of);
        const far = if (step > 0) end - start else start - end;
        const stride: i64 = if (step > 0) step else -step;
        const many: usize = if (far <= 0) 0 else @intCast(@divFloor(far - 1, stride) + 1);
        const out = try r.take(many);
        for (0..many) |i| r.values[out.at + i] = r.values[s.at + @as(u32, @intCast(start + step * @as(i64, @intCast(i))))];
        if (of == .list) return r.listOf(out, if (r.heads[of.list].sort == .list) .list else .tuple);
        return tools.joined(r, out, .{});
    }

    // ── Calls ───────────────────────────────────────────────────────────

    fn called(r: *Room, what: []const u8, v: Value) Error!void {
        if (r.names_n == r.names.len) return error.TextTooLong;
        r.names[r.names_n] = .{ .name = what, .value = v };
        r.names_n += 1;
    }
    /// The caller sets `names_n` back when they were used.
    fn arguments(r: *Room, first: u32, caller: ?Value) Error!Args {
        var many: usize = 0;
        var more: Span = .{};
        var i = first;
        while (i != 0) : (i = r.t.nodes[i].next) switch (r.t.nodes[i].kind) {
            .named, .spread_map => {},
            .spread => more = try r.items(try r.eval(r.t.nodes[i].a)),
            else => many += 1,
        };
        const s = try r.take(many + more.len);
        var k: u32 = 0;
        i = first;
        while (i != 0) : (i = r.t.nodes[i].next) switch (r.t.nodes[i].kind) {
            .named, .spread_map, .spread => {},
            else => {
                r.values[s.at + k] = try r.eval(i);
                k += 1;
            },
        };
        @memcpy(r.values[s.at + k ..][0..more.len], r.values[more.at..][0..more.len]);
        // The names that are given lie together: those of the calls inside of
        // a value are gone when it is there.
        const at = r.names_n;
        i = first;
        while (i != 0) : (i = r.t.nodes[i].next) {
            const n = &r.t.nodes[i];
            if (n.kind == .named) try r.called(n.text, try r.eval(n.a));
            if (n.kind == .spread_map) {
                const v = try r.eval(n.a);
                if (v != .map) return r.unknown("names out of", @tagName(v));
                for (r.pairsOf(v.map)) |p| {
                    if (p.key != .text) return r.unknown("a name that is", @tagName(p.key));
                    try r.called(r.str(p.key.text), p.value);
                }
            }
        }
        if (caller) |c| try r.called("caller", c);
        return .{ .at = s.at, .n = s.len, .named_at = at, .named_n = r.names_n - at };
    }

    fn call(r: *Room, n: *const Node, caller: ?Value) Error!Value {
        const names_at = r.names_n;
        defer r.names_n = names_at;
        const what = &r.t.nodes[n.a];
        if (what.kind == .attribute or what.kind == .index) {
            const of = try r.eval(what.a);
            var word = what.text;
            if (what.kind == .index) {
                const by = try r.eval(what.b);
                word = if (by == .text) r.str(by.text) else "";
            }
            if (tools.isMethod(r, of, word)) return tools.method(r, of, word, try r.arguments(n.b, null));
            if (of == .loop) {
                const args = try r.arguments(n.b, null);
                const l = &r.loops[of.loop];
                if (std.mem.eql(u8, word, "cycle") and args.n > 0) return r.values[args.at + l.i % args.n];
                if (std.mem.eql(u8, word, "changed")) {
                    const now = (try r.listOf(.{ .at = args.at, .len = args.n }, .tuple)).list;
                    defer l.before = now;
                    return .{ .yes = l.before == null or !r.same(.{ .list = l.before.? }, .{ .list = now }) };
                }
                return r.unknown("a loop's", word);
            }
        }
        const f = try r.eval(n.a);
        const args = try r.arguments(n.b, caller);
        switch (f) {
            .function => |k| return tools.function(r, k, args),
            .macro => |m| return r.macro(m, args),
            .wheel => |w| {
                if (r.heads[w].sort != .joiner) return r.unknown("calling", what.text);
                // Nothing the first time.
                defer r.heads[w].cap = 1;
                return if (r.heads[w].cap == 0) .{ .text = .{} } else r.values[r.heads[w].at];
            },
            .loop => |k| {
                const l = r.loops[k];
                if (r.t.nodes[r.t.nodes[l.node].d].c == 0) return r.unknown("calling a loop that is not", "recursive");
                if (args.n != 1) return r.unknown("calling a loop with", "no list");
                const mark = r.out_len;
                try r.loop(l.node, try r.items(r.values[args.at]), l.depth + 1);
                return r.catchUp(mark);
            },
            else => return r.unknown("calling", what.text),
        }
    }
    fn macro(r: *Room, m: Macro, args: Args) Error!Value {
        const n = &r.t.nodes[m.node];
        const frame = r.frame;
        const base = r.base;
        const outer = r.outer;
        const vars = r.vars_n;
        defer {
            r.frame = frame;
            r.base = base;
            r.outer = outer;
            r.vars_n = vars;
        }
        r.frame = vars;
        r.base = vars;
        r.outer = if (m.scope == everywhere) r.top else m.scope;
        var known: u32 = 0;
        var param = n.a;
        while (param != 0) : (param = r.t.nodes[param].next) {
            const p = &r.t.nodes[param];
            const given: ?Value = if (known < args.n) r.values[args.at + known] else for (r.names[args.named_at..][0..args.named_n]) |x| {
                if (std.mem.eql(u8, x.name, p.text)) break x.value;
            } else null;
            // (what it is without one may ask for the names before it)
            try r.let(p.text, given orelse if (p.a == 0) .undefined else try r.eval(p.a));
            known += 1;
        }
        const own = r.vars_n;
        if (args.n > known) try r.let("varargs", try r.listOf(.{ .at = args.at + known, .len = args.n - known }, .tuple));
        var rest: ?u32 = null;
        for (args.named_at..args.named_at + args.named_n) |i| {
            const x = r.names[i];
            const taken = for (r.vars[vars..own]) |v| {
                if (std.mem.eql(u8, v.name, x.name)) break true;
            } else false;
            if (taken) continue;
            if (std.mem.eql(u8, x.name, "caller")) {
                try r.let("caller", x.value);
                continue;
            }
            if (rest == null) rest = try r.newMap(0);
            try r.keep(rest.?, .{ .text = try r.put(x.name, 0) }, x.value);
        }
        if (rest) |k| try r.let("kwargs", .{ .map = k });
        const mark = r.out_len;
        _ = try r.statements(n.b);
        return r.catchUp(mark);
    }
};

/// The bytes of the first sign of `s`, which is not empty. What is not UTF-8
/// counts as one with whatever follows it: marks of the caller may be such.
pub fn signLen(s: []const u8) u32 {
    var n: u32 = 1;
    while (n < s.len and s[n] & 0xc0 == 0x80) n += 1;
    return n;
}
pub fn points(s: []const u8) usize {
    var n: usize = 0;
    for (s, 0..) |c, i| n += @intFromBool(i == 0 or c & 0xc0 != 0x80);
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
    try std.testing.expectError(error.TemplateUnsupported, S.t.read("{% import 'x' as y %}"));
    for ([_][]const u8{ "{{ 'a'|shout }}", "{{ 'a' is loud }}", "{{ 'a'.shout() }}", "{{ 'a'|upper(1) }}", "{{ nope.x }}", "{{ [1, 'a']|sort }}", "{{ '%d' % 'a' }}", "{{ 1 // 0 }}", "{{ strftime_now('%Q') }}" }) |source| {
        try S.t.read(source);
        try std.testing.expectError(error.TemplateUnsupported, S.room.render(&S.t, &in));
    }
    try S.t.read("{{ 'a'|shout }}");
    try std.testing.expectError(error.TemplateUnsupported, S.room.render(&S.t, &in));
    try S.t.read("{% for i in range(400) %}{{ i }}{% endfor %}");
    try std.testing.expectError(error.TextTooLong, S.room.render(&S.t, &in));
}
/// What Jinja itself makes of many templates: docs/ui/templates.py of the
/// studio writes the file.
const Cases = struct {
    rest: []const u8 = @embedFile("jinja_cases.txt"),
    const Case = struct { source: []const u8, want: []const u8 };
    fn next(c: *Cases) ?Case {
        const text = c.cut("\n===\n") orelse return null;
        const middle = std.mem.indexOf(u8, text, "\n---\n") orelse return c.next();
        return .{ .source = text[0..middle], .want = text[middle + 5 ..] };
    }
    fn cut(c: *Cases, end: []const u8) ?[]const u8 {
        const i = std.mem.indexOf(u8, c.rest, end) orelse return null;
        defer c.rest = c.rest[i + end.len ..];
        return c.rest[0..i];
    }
};
const Trial = struct {
    const messages = [_]Message{
        .{ .role = "system", .content = " Be kind.\n" },
        .{ .role = "user", .content = "Hi, it's \"me\" \u{e4}\u{d6} \u{4f60}", .mark = 2 },
        .{ .role = "assistant", .content = "a-b c\n\nd" },
    };
    const input: Input = .{ .messages = &messages, .ask = true, .bos = "<s>", .eos = "</s>", .now = .{ .year = 2026, .month = 2, .weekday = 1, .day = 9, .hour = 13, .minute = 5, .second = 0 } };
    var t: Template = .{};
    var bytes: [64 << 10]u8 = undefined;
    var marks: [64 << 10]u8 = undefined;
    var out: [16 << 10]u8 = undefined;
    var out_marks: [16 << 10]u8 = undefined;
    var room: Room = .{ .bytes = &bytes, .marks = &marks, .out = &out, .out_marks = &out_marks };
};
test "jinja: as Jinja does it" {
    var all: Cases = .{};
    var n: usize = 0;
    var wrong: usize = 0;
    while (all.next()) |c| {
        n += 1;
        Trial.t.read(c.source) catch |err| {
            std.debug.print("{s}\n  {t}: {s}\n", .{ c.source, err, Trial.t.problem() });
            wrong += 1;
            continue;
        };
        const got = Trial.room.render(&Trial.t, &Trial.input) catch |err| {
            std.debug.print("{s}\n  {t}: {s}\n", .{ c.source, err, Trial.room.problem() });
            wrong += 1;
            continue;
        };
        if (std.mem.eql(u8, c.want, got.text)) continue;
        std.debug.print("{s}\n  gives {s}\n  and not {s}\n", .{ c.source, got.text, c.want });
        wrong += 1;
    }
    try std.testing.expect(n > 50);
    try std.testing.expectEqual(0, wrong);
}
test "jinja: damaged templates are errors, or do something else" {
    var random: std.Random.DefaultPrng = .init(7);
    const dice = random.random();
    var all: Cases = .{};
    var text: [2 << 10]u8 = undefined;
    const signs = "{%}()[]|,.:-+*/~='\"\\0 19e_\xff\x80";
    while (all.next()) |c| {
        const s = c.source[0..@min(c.source.len, text.len)];
        for (0..60) |i| {
            @memcpy(text[0..s.len], s);
            var len = s.len;
            if (i < 20) len = dice.uintLessThan(usize, s.len + 1) else for (0..1 + i / 20) |_| {
                text[dice.uintLessThan(usize, s.len)] = if (i % 2 == 0) s[dice.uintLessThan(usize, s.len)] else signs[dice.uintLessThan(usize, signs.len)];
            }
            Trial.t.read(text[0..len]) catch continue;
            const got = Trial.room.render(&Trial.t, &Trial.input) catch continue;
            try std.testing.expectEqual(got.text.len, got.marks.len);
        }
    }
}
test "jinja: whose words they are stays known through the filters" {
    const one = [_]Message{.{ .role = "user", .content = "\u{e4}b, C", .mark = 3 }};
    for ([_][]const u8{
        "{{ messages[0].content | upper | replace(',', ';') | indent }}",
        "{{ '%5s|' % messages[0].content }}{{ '{:>3}'.format(messages[0].content.title()) }}",
        "{{ messages[0].content.split() | join('-') | center(20) }}{{ [messages[0].content] }}{{ messages | tojson(indent=1) }}",
        "{% filter lower %}x{{ messages[0].content[::-1] }}{% endfilter %}{{ messages | map(attribute='content') | sort | first }}",
        "{% macro f(x) %}<{{ x }}{{ caller() }}>{% endmacro %}{% call f(messages[0].content) %}{{ messages[0].content | e }}{% endcall %}",
    }) |source| {
        try Trial.t.read(source);
        const got = try Trial.room.render(&Trial.t, &.{ .messages = &one });
        var theirs: usize = 0;
        for (got.text, got.marks) |c, m| {
            // Letters of the message carry its mark; ours are none of them.
            if (std.mem.indexOfScalar(u8, "\xc3\xa4\x84bBcC", c) != null and m == 3) theirs += 1;
            if (std.mem.indexOfScalar(u8, "<>|-{}[]:x", c) != null) try std.testing.expectEqual(0, m);
        }
        try std.testing.expect(theirs >= 4);
    }
}
test "jinja: a list that grows and dates" {
    const in: Input = .{ .messages = &.{}, .now = .{ .year = 2024, .month = 12, .weekday = 2, .day = 31, .hour = 0, .minute = 0, .second = 9 } };
    try expect("{% set l = [] %}{% for i in range(300) %}{% do l.append(i) %}{% set k = [i] %}{% endfor %}{{ l | sum }} {{ l | length }}", in, "44850 300");
    try expect("{{ strftime_now('%B %-d, %y %j %I %p %a %c') }}", in, "December 31, 24 366 12 AM Tue Tue Dec 31 00:00:09 2024");
}
