//! Text with fields in it: {{ name }}, {{ person.city | upper }},
//! {% if age >= 18 %}...{% elif ... %}...{% else %}...{% endif %},
//! {% for x in list %}{{ loop.index }} {{ x }}{% endfor %}, {# a remark #}.
//! A dash inside a tag ("{%-", "-%}") removes blanks on that side.
//!
//! The same reader renders, checks, and finds the fields a text uses, so
//! the three can never disagree. Work is bounded: a text cannot loop for
//! ever or grow without limit.
const std = @import("std");
const json = @import("json_pull");
const rows = @import("rows.sig");

pub const Error = error{
    /// `Problem` says what and where.
    Bad,
    /// The result is longer than the memory for it.
    TextFull,
    TooMuchWork,
};

pub const Problem = struct { at: usize = 0, text: []const u8 = "" };

pub const Value = union(enum) {
    nothing,
    boolean: bool,
    int: i64,
    float: f64,
    text: []const u8,
    /// A JSON list or object.
    raw: rows.Value,

    pub fn truth(v: Value) bool {
        return switch (v) {
            .nothing => false,
            .boolean => |b| b,
            .int => |i| i != 0,
            .float => |f| f != 0,
            .text => |t| t.len > 0,
            .raw => |r| blk: {
                var it = r.items();
                var m = r.members();
                break :blk if (r.kind() == .list) it.next() != null else m.next() != null;
            },
        };
    }
    fn number(v: Value) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            else => null,
        };
    }
    /// As one JSON value.
    pub fn write(v: Value, w: *json.Writer) void {
        var b: [420]u8 = undefined;
        switch (v) {
            .nothing => w.null_(),
            .boolean => |x| w.boolean(x),
            .int => |x| w.int(x),
            .float => |x| w.raw(rows.float(&b, x)),
            .text => |x| w.string(x),
            .raw => |x| w.raw(x.raw),
        }
    }
};

/// Finds the value of a field; null when there is none of that name.
pub const Lookup = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque, name: []const u8) ?rows.Value,
};

/// A field a text uses.
pub const Ref = struct {
    name: []const u8,
    /// Where the name stands in the text.
    at: usize,
    /// "city" of person.city.
    member: []const u8 = "",
};

const max_steps = 200_000;
const Loop = struct { name: []const u8, item: Value = .nothing, index: usize = 0, last: bool = true };

const Machine = struct {
    s: []const u8,
    at: usize = 0,
    live: bool,
    lookup: ?Lookup = null,
    arena: *rows.Arena,
    out: ?*std.Io.Writer = null,
    refs: ?[]Ref = null,
    n_refs: usize = 0,
    loops: [4]Loop = undefined,
    n_loops: usize = 0,
    work: usize = 0,
    depth: usize = 0,
    problem: *Problem,
    trim: bool = false,
    /// Length of a list being joined at the end of the arena.
    joined: usize = 0,

    fn bad(m: *Machine, text: []const u8) Error {
        m.problem.* = .{ .at = @min(m.at, m.s.len), .text = text };
        return error.Bad;
    }
    fn tick(m: *Machine) Error!void {
        m.work += 1;
        if (m.work > max_steps) return error.TooMuchWork;
    }
    fn emit(m: *Machine, text: []const u8) Error!void {
        if (!m.live) return;
        if (m.out) |o| o.writeAll(text) catch return error.TextFull;
    }

    const Stop = enum { end, elif, else_, endif, endfor };

    /// Text and tags up to one that ends this part.
    fn body(m: *Machine) Error!Stop {
        m.depth += 1;
        defer m.depth -= 1;
        if (m.depth > 12) return m.bad("Conditions are nested too deep.");
        while (true) {
            try m.tick();
            const rest = m.s[m.at..];
            var open = rest.len;
            var i: usize = 0;
            while (std.mem.findScalarPos(u8, rest, i, '{')) |k| {
                if (k + 1 < rest.len and (rest[k + 1] == '{' or rest[k + 1] == '%' or rest[k + 1] == '#')) {
                    open = k;
                    break;
                }
                i = k + 1;
            }
            var text = rest[0..open];
            if (m.trim) text = std.mem.trimStart(u8, text, blanks);
            m.trim = false;
            const dash = open + 2 < rest.len and rest[open + 2] == '-';
            if (dash) text = std.mem.trimEnd(u8, text, blanks);
            try m.emit(text);
            m.at += open;
            if (open == rest.len) return .end;
            const kind = rest[open + 1];
            m.at += if (dash) 3 else 2;
            switch (kind) {
                '#' => {
                    const e = std.mem.findPos(u8, m.s, m.at, "#}") orelse return m.bad("A remark is not closed with #}.");
                    m.trim = e > m.at and m.s[e - 1] == '-';
                    m.at = e + 2;
                },
                '{' => {
                    // What it took is free again once it is written.
                    const mark = m.arena.len;
                    const v = try m.expression();
                    try m.close("}}");
                    if (m.live) try m.emit(try m.show(v));
                    m.arena.len = mark;
                },
                else => if (try m.tag()) |stop| return stop,
            }
        }
    }

    fn close(m: *Machine, comptime end: []const u8) Error!void {
        m.space();
        if (std.mem.startsWith(u8, m.s[m.at..], "-" ++ end)) {
            m.trim = true;
            m.at += 1;
        }
        if (!std.mem.startsWith(u8, m.s[m.at..], end)) return m.bad(if (end[0] == '}') "Something here is not understood; }} was expected." else "Something here is not understood; %} was expected.");
        m.at += 2;
    }

    fn tag(m: *Machine) Error!?Stop {
        m.space();
        const w = m.word();
        if (w.len == 0) return m.bad("A tag needs a word such as if or for.");
        if (is(w, "if")) {
            const was = m.live;
            var done = false;
            var cond = try m.expression();
            while (true) {
                try m.close("%}");
                m.live = was and !done and cond.truth();
                done = done or m.live;
                const stop = try m.body();
                m.live = was;
                switch (stop) {
                    .elif => {
                        m.live = was and !done;
                        cond = try m.expression();
                        m.live = was;
                    },
                    .else_ => {
                        try m.close("%}");
                        m.live = was and !done;
                        const last = try m.body();
                        m.live = was;
                        if (last != .endif) return m.bad("An if is not closed with {% endif %}.");
                        try m.close("%}");
                        return null;
                    },
                    .endif => {
                        try m.close("%}");
                        return null;
                    },
                    else => return m.bad("An if is not closed with {% endif %}."),
                }
            }
        }
        if (is(w, "for")) {
            m.space();
            const name = m.word();
            if (name.len == 0) return m.bad("for needs a name.");
            m.space();
            if (!is(m.word(), "in")) return m.bad("for needs the word in.");
            const over = try m.expression();
            try m.close("%}");
            const was = m.live;
            const trim = m.trim;
            const start = m.at;
            if (m.n_loops == m.loops.len) return m.bad("Loops are nested too deep.");
            const l = &m.loops[m.n_loops];
            l.* = .{ .name = name };
            m.n_loops += 1;
            defer m.n_loops -= 1;
            var rounds: usize = 0;
            if (was) {
                const list = switch (over) {
                    .raw => |r| r,
                    .nothing => rows.Value{},
                    else => return m.bad("for needs a list."),
                };
                var it = list.items();
                var next = it.next();
                while (next) |x| : (rounds += 1) {
                    next = it.next();
                    l.item = try m.of(x);
                    l.index = rounds;
                    l.last = next == null;
                    m.at = start;
                    m.trim = trim;
                    if (try m.body() != .endfor) return m.bad("A for is not closed with {% endfor %}.");
                }
            }
            if (rounds == 0) {
                m.live = false;
                m.at = start;
                m.trim = trim;
                const stop = try m.body();
                m.live = was;
                if (stop != .endfor) return m.bad("A for is not closed with {% endfor %}.");
            }
            try m.close("%}");
            return null;
        }
        if (is(w, "elif")) return .elif;
        if (is(w, "else")) return .else_;
        if (is(w, "endif")) return .endif;
        if (is(w, "endfor")) return .endfor;
        return m.bad("This tag is not known. There are if, elif, else, endif, for and endfor.");
    }

    // ── Expressions ─────────────────────────────────────────────────────────

    fn expression(m: *Machine) Error!Value {
        m.depth += 1;
        defer m.depth -= 1;
        if (m.depth > 24) return m.bad("Brackets are nested too deep.");
        const start = m.at;
        const was = m.live;
        // "a if c else b": which side counts is known only after a.
        const refs = m.n_refs;
        m.live = false;
        const kept = m.refs;
        m.refs = null;
        _ = m.either() catch |err| {
            m.live = was;
            return err;
        };
        m.space();
        const choice = m.peekWord("if");
        m.refs = kept;
        m.n_refs = refs;
        m.live = was;
        if (!choice) {
            m.at = start;
            return m.either();
        }
        _ = m.word();
        const cond = try m.either();
        const yes = cond.truth();
        const after = m.at;
        m.at = start;
        m.live = was and yes;
        const a = try m.either();
        m.at = after;
        m.space();
        var b: Value = .nothing;
        if (m.peekWord("else")) {
            _ = m.word();
            m.live = was and !yes;
            b = try m.expression();
        }
        m.live = was;
        return if (yes) a else b;
    }

    fn either(m: *Machine) Error!Value {
        var a = try m.both();
        while (m.takeWord("or")) {
            const b = try m.both();
            if (!a.truth()) a = b;
        }
        return a;
    }
    fn both(m: *Machine) Error!Value {
        var a = try m.not();
        while (m.takeWord("and")) {
            const b = try m.not();
            if (a.truth()) a = b;
        }
        return a;
    }
    fn not(m: *Machine) Error!Value {
        try m.tick();
        if (m.takeWord("not")) {
            m.depth += 1;
            defer m.depth -= 1;
            if (m.depth > 24) return m.bad("Brackets are nested too deep.");
            return .{ .boolean = !(try m.not()).truth() };
        }
        return m.compare();
    }
    fn compare(m: *Machine) Error!Value {
        const a = try m.sum();
        m.space();
        const rest = m.s[m.at..];
        inline for (.{ "==", "!=", "<=", ">=", "<", ">" }) |op| if (std.mem.startsWith(u8, rest, op)) {
            m.at += op.len;
            const b = try m.sum();
            if (!m.live) return .nothing;
            if (op[0] == '=') return .{ .boolean = same(a, b) };
            if (op[0] == '!') return .{ .boolean = !same(a, b) };
            const o = order(a, b) orelse return m.bad("These two cannot be compared.");
            return .{ .boolean = if (comptime is(op, "<")) o == .lt else if (comptime is(op, ">")) o == .gt else if (comptime is(op, "<=")) o != .gt else o != .lt };
        };
        const from = m.at;
        const negate = m.takeWord("not");
        if (m.takeWord("in")) {
            const b = try m.sum();
            if (!m.live) return .nothing;
            const found = switch (b) {
                .text => |t| std.mem.find(u8, t, try m.show(a)) != null,
                .raw => |r| blk: {
                    var it = r.items();
                    while (it.next()) |x| if (same(a, try m.of(x))) break :blk true;
                    if (a == .text and r.kind() == .object) break :blk rows.get(r.raw, a.text).kind() != .missing;
                    break :blk false;
                },
                .nothing => false,
                else => return m.bad("in needs a list or a text."),
            };
            return .{ .boolean = found != negate };
        }
        if (negate) {
            m.at = from;
            return a;
        }
        if (m.takeWord("is")) {
            const no = m.takeWord("not");
            m.space();
            const w = m.word();
            const yes = if (is(w, "none")) a == .nothing else if (is(w, "defined")) a != .nothing else return m.bad("After is there can be none or defined.");
            return .{ .boolean = yes != no };
        }
        return a;
    }
    fn sum(m: *Machine) Error!Value {
        var a = try m.product();
        while (true) {
            m.space();
            const c = m.peek();
            if (c != '+' and c != '~' and !(c == '-' and !m.closing())) return a;
            m.at += 1;
            const b = try m.product();
            if (!m.live) continue;
            if (c == '~' or (c == '+' and a == .text and b == .text)) {
                a = .{ .text = try m.join(try m.show(a), try m.show(b)) };
            } else a = try m.arithmetic(c, a, b);
        }
    }
    /// "-}}" and "-%}" end a tag.
    fn closing(m: *Machine) bool {
        const r = m.s[m.at..];
        return std.mem.startsWith(u8, r, "-}}") or std.mem.startsWith(u8, r, "-%}");
    }
    fn product(m: *Machine) Error!Value {
        var a = try m.unary();
        while (true) {
            m.space();
            var c = m.peek();
            if (c != '*' and c != '/' and !(c == '%' and !std.mem.startsWith(u8, m.s[m.at..], "%}"))) return a;
            m.at += 1;
            if (c == '/' and m.peek() == '/') {
                m.at += 1;
                c = 'd';
            }
            const b = try m.unary();
            if (m.live) a = try m.arithmetic(c, a, b);
        }
    }
    fn arithmetic(m: *Machine, op: u8, a: Value, b: Value) Error!Value {
        const x = a.number() orelse return m.bad("This is not a number. Use ~ to join texts.");
        const y = b.number() orelse return m.bad("This is not a number. Use ~ to join texts.");
        if ((op == '/' or op == 'd' or op == '%') and y == 0) return m.bad("Division by zero.");
        if (a != .float and b != .float and op != '/') {
            const i: i64 = if (a == .int) a.int else @intFromBool(a.boolean);
            const k: i64 = if (b == .int) b.int else @intFromBool(b.boolean);
            const r: struct { i64, u1 } = switch (op) {
                '+' => @addWithOverflow(i, k),
                '-' => @subWithOverflow(i, k),
                '*' => @mulWithOverflow(i, k),
                else => blk: {
                    const over: struct { i64, u1 } = @subWithOverflow(0, i);
                    if (k == -1) break :blk if (op == 'd') over else .{ 0, 0 };
                    const whole = @divFloor(i, k);
                    break :blk if (op == 'd') .{ whole, 0 } else .{ i -% whole *% k, 0 };
                },
            };
            if (r[1] != 0) return m.bad("The number is too large.");
            return .{ .int = r[0] };
        }
        return .{ .float = switch (op) {
            '+' => x + y,
            '-' => x - y,
            '*' => x * y,
            '/' => x / y,
            'd' => @floor(x / y),
            else => x - y * @floor(x / y),
        } };
    }
    fn unary(m: *Machine) Error!Value {
        m.space();
        if (m.peek() == '-' and !m.closing()) {
            m.at += 1;
            m.depth += 1;
            defer m.depth -= 1;
            if (m.depth > 24) return m.bad("Brackets are nested too deep.");
            const v = try m.unary();
            if (!m.live) return .nothing;
            return switch (v) {
                .int => |i| .{ .int = -%i },
                .float => |f| .{ .float = -f },
                else => m.bad("This is not a number."),
            };
        }
        var v = try m.primary();
        while (true) {
            m.space();
            switch (m.peek()) {
                '.' => {
                    m.at += 1;
                    const w = m.word();
                    if (w.len == 0) return m.bad("A field name is missing.");
                    v = try m.member(v, w);
                },
                '[' => {
                    m.at += 1;
                    const k = try m.expression();
                    try m.expect(']');
                    if (m.live) v = switch (k) {
                        .text => |t| try m.member(v, t),
                        .int => |i| try m.item(v, i),
                        else => return m.bad("In [ ] there must be a name or a number."),
                    };
                },
                '|' => {
                    m.at += 1;
                    m.space();
                    v = try m.filter(v, m.word());
                },
                else => return v,
            }
        }
    }
    fn member(m: *Machine, v: Value, name: []const u8) Error!Value {
        if (!m.live) return .nothing;
        return switch (v) {
            .raw => |r| m.of(rows.get(r.raw, name)),
            .nothing => .nothing,
            else => m.bad("This has no fields."),
        };
    }
    fn item(m: *Machine, v: Value, index: i64) Error!Value {
        const list = switch (v) {
            .raw => |r| r,
            .nothing => return .nothing,
            else => return m.bad("This is not a list."),
        };
        var n: i64 = 0;
        var it = list.items();
        while (it.next()) |_| n += 1;
        const want = if (index < 0) index + n else index;
        it = list.items();
        n = 0;
        while (it.next()) |x| : (n += 1) if (n == want) return m.of(x);
        return .nothing;
    }

    fn primary(m: *Machine) Error!Value {
        try m.tick();
        m.space();
        const c = m.peek();
        const from = m.at;
        if (c == '(') {
            m.at += 1;
            const v = try m.expression();
            try m.expect(')');
            return v;
        }
        if (c == '\'' or c == '"') return .{ .text = try m.quoted() };
        if (std.ascii.isDigit(c)) {
            while (std.ascii.isDigit(m.peek())) m.at += 1;
            if (m.peek() == '.' and m.at + 1 < m.s.len and std.ascii.isDigit(m.s[m.at + 1])) {
                m.at += 1;
                while (std.ascii.isDigit(m.peek())) m.at += 1;
                return .{ .float = std.fmt.parseFloat(f64, m.s[from..m.at]) catch return m.bad("This is not a number.") };
            }
            return .{ .int = std.fmt.parseInt(i64, m.s[from..m.at], 10) catch return m.bad("The number is too large.") };
        }
        const w = m.word();
        if (w.len == 0) return m.bad(if (m.at >= m.s.len) "The text ends inside {{ or {%." else "A field name or a value is missing here.");
        if (is(w, "true") or is(w, "True")) return .{ .boolean = true };
        if (is(w, "false") or is(w, "False")) return .{ .boolean = false };
        if (is(w, "none") or is(w, "None") or is(w, "null")) return .nothing;
        // Of loops, from the inside out.
        var k = m.n_loops;
        while (k > 0) : (k -= 1) {
            const l = &m.loops[k - 1];
            if (is(w, l.name)) return l.item;
            if (is(w, "loop")) {
                m.space();
                if (m.peek() != '.') return m.bad("loop has index, index0, first and last.");
                m.at += 1;
                const f = m.word();
                if (is(f, "index")) return .{ .int = @intCast(l.index + 1) };
                if (is(f, "index0")) return .{ .int = @intCast(l.index) };
                if (is(f, "first")) return .{ .boolean = l.index == 0 };
                if (is(f, "last")) return .{ .boolean = l.last };
                return m.bad("loop has index, index0, first and last.");
            }
        }
        // row["a name with blanks"] reaches every column.
        var name = w;
        var at = from;
        if (is(w, "row") and m.peek() == '[') {
            m.at += 1;
            m.space();
            at = m.at + 1;
            if (m.peek() != '"' and m.peek() != '\'') return m.bad("row[ ] needs a column name in quotes.");
            name = try m.quoted();
            try m.expect(']');
        }
        if (m.refs) |r| {
            if (m.n_refs == r.len) return error.TooMuchWork;
            r[m.n_refs] = .{ .name = name, .at = at };
            if (m.peek() == '.') {
                const keep = m.at;
                m.at += 1;
                r[m.n_refs].member = m.word();
                m.at = keep;
            }
            m.n_refs += 1;
        }
        if (!m.live) return .nothing;
        const l = m.lookup orelse return .nothing;
        return m.of(l.get(l.ctx, name) orelse {
            m.at = from;
            return m.bad("There is no field of this name.");
        });
    }

    fn filter(m: *Machine, v: Value, name: []const u8) Error!Value {
        var args: [2]Value = undefined;
        var n: usize = 0;
        if (m.peek() == '(') {
            m.at += 1;
            m.space();
            while (m.peek() != ')') {
                if (n == args.len) return m.bad("Too many values in ( ).");
                args[n] = try m.expression();
                n += 1;
                m.space();
                if (m.peek() == ',') m.at += 1 else if (m.peek() != ')') return m.bad("A ) is missing.");
                m.space();
            }
            m.at += 1;
        }
        const f = std.meta.stringToEnum(enum { upper, lower, title, capitalize, trim, length, default, join, first, last, round, int, float, string, tojson, replace, truncate, abs }, name) orelse return m.bad("This filter is not known. There are upper, lower, title, capitalize, trim, length, default, join, first, last, round, int, float, string, tojson, replace, truncate and abs.");
        const need: [2]usize = switch (f) {
            .default => .{ 1, 1 },
            .replace => .{ 2, 2 },
            .join, .round => .{ 0, 1 },
            .truncate => .{ 1, 1 },
            else => .{ 0, 0 },
        };
        if (n < need[0] or n > need[1]) return m.bad("This filter takes another number of values.");
        if (!m.live) return .nothing;
        switch (f) {
            .default => return if (v == .nothing or (v == .text and v.text.len == 0)) args[0] else v,
            .upper, .lower, .title, .capitalize => {
                const s = try m.copy(try m.show(v));
                var start = true;
                for (s) |*c| {
                    c.* = switch (f) {
                        .upper => std.ascii.toUpper(c.*),
                        .lower => std.ascii.toLower(c.*),
                        else => if (start) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*),
                    };
                    start = f == .title and (c.* == ' ' or c.* == '-' or c.* == '\n');
                }
                return .{ .text = s };
            },
            .trim => return .{ .text = std.mem.trim(u8, try m.show(v), blanks) },
            .length => return .{ .int = switch (v) {
                .raw => |r| blk: {
                    var c: i64 = 0;
                    var it = r.items();
                    while (it.next()) |_| c += 1;
                    var mem = r.members();
                    while (mem.next()) |_| c += 1;
                    break :blk c;
                },
                .nothing => 0,
                else => @intCast(std.unicode.utf8CountCodepoints(try m.show(v)) catch 0),
            } },
            .first, .last => return switch (v) {
                .raw => m.item(v, if (f == .first) 0 else -1),
                .nothing => .nothing,
                else => m.bad("first and last need a list."),
            },
            .join => {
                if (v != .raw) return m.bad("join needs a list.");
                const sep = if (n == 1) try m.show(args[0]) else "";
                var it = v.raw.items();
                const from = m.arena.len;
                var first = true;
                while (it.next()) |x| {
                    // Built in place: the pieces are moved down as they come.
                    var end = from + m.joined;
                    if (!first) end = try m.place(end, sep);
                    m.arena.len = end;
                    end = try m.place(end, try m.show(try m.of(x)));
                    m.joined = end - from;
                    m.arena.len = end;
                    first = false;
                }
                defer m.joined = 0;
                return .{ .text = m.arena.buf[from..][0..m.joined] };
            },
            .round => {
                const x = v.number() orelse return m.bad("round needs a number.");
                const digits: f64 = if (n == 1) std.math.clamp(args[0].number() orelse 0, 0, 15) else 0;
                const p = std.math.pow(f64, 10, @trunc(digits));
                const r = @round(x * p) / p;
                return if (digits == 0 and @abs(r) < 9e15) .{ .int = @trunc(r) } else .{ .float = r };
            },
            .abs => return switch (v) {
                .int => |i| .{ .int = if (i < 0) -%i else i },
                .float => |x| .{ .float = @abs(x) },
                else => m.bad("abs needs a number."),
            },
            .int, .float => {
                const x = (v.number() orelse std.fmt.parseFloat(f64, std.mem.trim(u8, try m.show(v), blanks))) catch return m.bad("This text is not a number.");
                if (f == .float) return .{ .float = x };
                if (!(@abs(x) < 9e18)) return m.bad("The number is too large.");
                return .{ .int = @trunc(x) };
            },
            .string => return .{ .text = try m.show(v) },
            .tojson => {
                var w = json.Writer.init(m.arena.buf[m.arena.len..]);
                v.write(&w);
                if (w.overflow) return error.TextFull;
                defer m.arena.len += w.len;
                return .{ .text = w.bytes() };
            },
            .replace => {
                const s = try m.show(v);
                const a = try m.show(args[0]);
                const b = try m.show(args[1]);
                if (a.len == 0) return .{ .text = s };
                const size = std.mem.replacementSize(u8, s, a, b);
                if (size > m.arena.buf.len - m.arena.len) return error.TextFull;
                const o = m.arena.buf[m.arena.len..][0..size];
                _ = std.mem.replace(u8, s, a, b, o);
                m.arena.len += size;
                return .{ .text = o };
            },
            .truncate => {
                const s = try m.show(v);
                const max = args[0].number() orelse return m.bad("truncate needs a number.");
                var i: usize = 0;
                var c: f64 = 0;
                while (i < s.len and c < max) : (c += 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
                return .{ .text = s[0..@min(i, s.len)] };
            },
        }
    }
    fn place(m: *Machine, at: usize, s: []const u8) Error!usize {
        if (s.len > m.arena.buf.len - at) return error.TextFull;
        @memmove(m.arena.buf[at..][0..s.len], s);
        return at + s.len;
    }

    // ── Small things ────────────────────────────────────────────────────────

    fn of(m: *Machine, v: rows.Value) Error!Value {
        return valueOf(v, m.arena) catch return error.TextFull;
    }
    fn show(m: *Machine, v: Value) Error![]const u8 {
        var b: [420]u8 = undefined;
        return switch (v) {
            .nothing => "",
            .boolean => |x| if (x) "true" else "false",
            .int => |x| m.copy(std.fmt.bufPrint(&b, "{d}", .{x}) catch unreachable),
            .float => |x| m.copy(rows.float(&b, x)),
            .text => |x| x,
            .raw => |x| x.raw,
        };
    }
    fn copy(m: *Machine, s: []const u8) Error![]u8 {
        if (s.len > m.arena.buf.len - m.arena.len) return error.TextFull;
        const o = m.arena.buf[m.arena.len..][0..s.len];
        @memcpy(o, s);
        m.arena.len += s.len;
        return o;
    }
    fn join(m: *Machine, a: []const u8, b: []const u8) Error![]const u8 {
        const x = try m.copy(a);
        const y = try m.copy(b);
        return x.ptr[0 .. x.len + y.len];
    }
    fn quoted(m: *Machine) Error![]const u8 {
        const q = m.s[m.at];
        m.at += 1;
        const from = m.at;
        while (m.at < m.s.len and m.s[m.at] != q) m.at += if (m.s[m.at] == '\\') 2 else 1;
        if (m.at >= m.s.len) return m.bad("A quote is not closed.");
        const raw = m.s[from..m.at];
        m.at += 1;
        if (std.mem.findScalar(u8, raw, '\\') == null) return raw;
        const o = try m.copy(raw);
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            var c = raw[i];
            if (c == '\\') {
                i += 1;
                c = switch (raw[i]) {
                    'n' => '\n',
                    't' => '\t',
                    else => raw[i],
                };
            }
            o[n] = c;
            n += 1;
        }
        return o[0..n];
    }
    fn expect(m: *Machine, c: u8) Error!void {
        m.space();
        if (m.peek() != c) return m.bad(if (c == ')') "A ) is missing." else "A ] is missing.");
        m.at += 1;
    }
    fn space(m: *Machine) void {
        while (m.at < m.s.len and std.mem.findScalar(u8, blanks, m.s[m.at]) != null) m.at += 1;
    }
    fn peek(m: *const Machine) u8 {
        return if (m.at < m.s.len) m.s[m.at] else 0;
    }
    fn word(m: *Machine) []const u8 {
        const from = m.at;
        while (m.at < m.s.len and (std.ascii.isAlphanumeric(m.s[m.at]) or m.s[m.at] == '_') and !(m.at == from and std.ascii.isDigit(m.s[m.at]))) m.at += 1;
        return m.s[from..m.at];
    }
    fn peekWord(m: *Machine, w: []const u8) bool {
        const from = m.at;
        defer m.at = from;
        return is(m.word(), w);
    }
    fn takeWord(m: *Machine, w: []const u8) bool {
        const from = m.at;
        m.space();
        if (is(m.word(), w)) return true;
        m.at = from;
        return false;
    }
};

const blanks = " \t\r\n";

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn valueOf(v: rows.Value, arena: *rows.Arena) error{TextFull}!Value {
    return switch (v.kind()) {
        .missing, .null_ => .nothing,
        .boolean => .{ .boolean = v.boolean().? },
        .number => if (std.mem.findAny(u8, v.raw, ".eE") == null) blk: {
            break :blk .{ .int = std.fmt.parseInt(i64, v.raw, 10) catch break :blk .{ .float = v.float() orelse 0 } };
        } else .{ .float = v.float() orelse 0 },
        .string => .{ .text = try arena.string(v) },
        .list, .object => .{ .raw = v },
    };
}

fn same(a: Value, b: Value) bool {
    if (a.number()) |x| if (b.number()) |y| return x == y;
    return switch (a) {
        .nothing => b == .nothing,
        .text => |s| b == .text and is(s, b.text),
        .raw => |r| b == .raw and is(r.raw, b.raw.raw),
        else => false,
    };
}
fn order(a: Value, b: Value) ?std.math.Order {
    if (a.number()) |x| if (b.number()) |y| return std.math.order(x, y);
    if (a == .text and b == .text) return std.mem.order(u8, a.text, b.text);
    return null;
}

/// Fill in `text`. The arena holds values on the way.
pub fn render(text: []const u8, lookup: Lookup, arena: *rows.Arena, out: []u8, problem: *Problem) Error![]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var m: Machine = .{ .s = text, .live = true, .lookup = lookup, .arena = arena, .out = &w, .problem = problem };
    if (try m.body() != .end) return m.bad("This ends something that was not begun.");
    return w.buffered();
}

/// The value of an expression, without braces: a condition, or the inside
/// of a single {{ }}.
pub fn evaluate(text: []const u8, lookup: Lookup, arena: *rows.Arena, problem: *Problem) Error!Value {
    var m: Machine = .{ .s = text, .live = true, .lookup = lookup, .arena = arena, .problem = problem };
    const v = try m.expression();
    m.space();
    if (m.at < text.len) return m.bad("Something here is not understood.");
    return v;
}

/// The inside when `text` is nothing but one {{ }}: its value keeps its
/// type instead of becoming text.
pub fn single(text: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, text, blanks);
    if (!std.mem.startsWith(u8, t, "{{") or !std.mem.endsWith(u8, t, "}}") or t.len < 5) return null;
    const in = std.mem.trim(u8, t[2 .. t.len - 2], "-");
    return if (std.mem.find(u8, in, "{{") == null and std.mem.find(u8, in, "}}") == null and std.mem.find(u8, in, "{%") == null) in else null;
}

/// Check the grammar and list the fields used, in order. `expression`: the
/// text is a condition without braces.
pub fn references(text: []const u8, expression: bool, out: []Ref, problem: *Problem) Error![]Ref {
    var none: [4096]u8 = undefined;
    var arena: rows.Arena = .{ .buf = &none };
    var m: Machine = .{ .s = text, .live = false, .arena = &arena, .refs = out, .problem = problem };
    if (expression) {
        _ = try m.expression();
        m.space();
        if (m.at < text.len) return m.bad("Something here is not understood.");
    } else if (try m.body() != .end) return m.bad("This ends something that was not begun.");
    return out[0..m.n_refs];
}

/// `text` with the field `from` called `to`. Text that cannot be read
/// stays as it is.
pub fn rename(text: []const u8, expression: bool, from: []const u8, to: []const u8, out: []u8) error{TextFull}![]const u8 {
    var refs: [256]Ref = undefined;
    var p: Problem = .{};
    const found = references(text, expression, &refs, &p) catch refs[0..0];
    var w: std.Io.Writer = .fixed(out);
    var at: usize = 0;
    // (the arms of "a if c else b" are not found in order)
    std.mem.sort(Ref, found, {}, struct {
        fn less(_: void, a: Ref, b: Ref) bool {
            return a.at < b.at;
        }
    }.less);
    for (found) |r| {
        if (!is(r.name, from) or r.at < at) continue;
        w.writeAll(text[at..r.at]) catch return error.TextFull;
        w.writeAll(to) catch return error.TextFull;
        at = r.at + from.len;
    }
    w.writeAll(text[at..]) catch return error.TextFull;
    return w.buffered();
}

const testing = std.testing;
const T = struct {
    const row = "{\"name\":\"Ada\",\"age\":36,\"p\":{\"city\":\"Bonn\",\"n\":null},\"list\":[\"a\",\"b\",3],\"x y\":\"odd\",\"f\":2.5,\"empty\":\"\"}";
    fn get(_: *anyopaque, name: []const u8) ?rows.Value {
        const v = rows.get(row, name);
        return if (v.kind() == .missing) null else v;
    }
    var nothing: u8 = 0;
    const lookup: Lookup = .{ .ctx = &nothing, .get = get };
    var mem: [2048]u8 = undefined;
    var out: [512]u8 = undefined;
    fn expect(want: []const u8, text: []const u8) !void {
        var a: rows.Arena = .{ .buf = &mem };
        var p: Problem = .{};
        const got = render(text, lookup, &a, &out, &p) catch |err| {
            std.debug.print("{s}: {s} at {d}\n", .{ text, p.text, p.at });
            return err;
        };
        try testing.expectEqualStrings(want, got);
    }
    fn fails(text: []const u8, at: usize) !void {
        var a: rows.Arena = .{ .buf = &mem };
        var p: Problem = .{};
        try testing.expectError(error.Bad, render(text, lookup, &a, &out, &p));
        try testing.expectEqual(at, p.at);
        try testing.expect(p.text.len > 5);
    }
};

test "template: fields, filters, sums and conditions" {
    try T.expect("Hi Ada, 37 { } {x}", "Hi {{ name }}, {{age+1}} { } {x}");
    try T.expect("BONN - a, b, 3 3", "{{ p.city | upper }} - {{ list|join(', ') }} {{ list | length }}");
    try T.expect("odd none", "{{ row['x y'] }} {{ p.n | default(\"none\") }}");
    try T.expect("adult", "{% if age < 13 %}child{% elif age >= 18 and name != 'Bob' %}adult{% else %}teen{% endif %}");
    try T.expect("1:a 2:b 3:3.", "{% for x in list %}{{ loop.index }}:{{ x }}{% if loop.last %}.{% else %} {% endif %}{% endfor %}");
    try T.expect("old|36.0|3|1|2.5|18.0", "{{ 'old' if age > 30 else 'young' }}|{{ age | float }}|{{ f | round }}|{{ age % 5 }}|{{ 5 / 2 }}|{{ age / 2 }}");
    try T.expect("ab", "a  {#- remark -#}  b");
    try T.expect("true true false", "{{ 'da' in name }} {{ 3 in list }} {{ 'city' not in p }}");
    try T.expect("[\"a\",\"b\",3] {\"city\":\"Bonn\",\"n\":null} \"Ada\"", "{{ list }} {{ p }} {{ name | tojson }}");
    try T.expect("b 3 -7 Ada36", "{{ list[1] }} {{ list[-1] }} {{ -(3 + 4) }} {{ name ~ age }}");
    try T.expect("The Big Cat|The-cat", "{{ 'the BIG cat' | title }}|{{ 'The cat' | replace(' ', '-') }}");
    try T.expect("\xD7\xA2", "{{ '\xD7\xA2\xD7\x93' | truncate(1) }}");
}

test "template: mistakes are found with their place" {
    try T.fails("{{ nome }}", 3);
    try T.fails("ab {{ name ", 11);
    try T.fails("{% if age %}x", 13);
    try T.fails("{% endif %}", 8);
    try T.fails("{{ name | shout }}", 15);
    try T.fails("{{ age / 0 }}", 11);
    try T.fails("{{ name + 1 }}", 12);
    try T.fails("{% while x %}", 8);
    var a: rows.Arena = .{ .buf = &T.mem };
    var p: Problem = .{};
    try testing.expectError(error.TextFull, render("{{ name }}{{ name }}", T.lookup, &a, T.out[0..4], &p));
    // A text cannot run away.
    a.len = 0;
    try testing.expectError(error.TooMuchWork, render("{{ name }}" ** 100_001, T.lookup, &a, S.big[0..], &p));
    var random = std.Random.DefaultPrng.init(5);
    const bits = [_][]const u8{ "{{", "}}", "{%", "%}", " if ", "name", "(", ")", "|", "[", "]", " for x in list ", "endfor", "endif", "else", "-", "'", "1", ".", "\\" };
    for (0..20_000) |_| {
        var text: [120]u8 = undefined;
        var n: usize = 0;
        for (0..random.random().uintLessThan(usize, 14)) |_| {
            const s = bits[random.random().uintLessThan(usize, bits.len)];
            @memcpy(text[n..][0..s.len], s);
            n += s.len;
        }
        a.len = 0;
        _ = render(text[0..n], T.lookup, &a, &T.out, &p) catch {};
        var refs: [32]Ref = undefined;
        _ = references(text[0..n], false, &refs, &p) catch {};
    }
}
const S = struct {
    var big: [1 << 20]u8 = undefined;
};

test "template: fields used, and renaming them" {
    var refs: [16]Ref = undefined;
    var p: Problem = .{};
    const t = "{{ a.city }} {% if b > 1 %}{{ a }}{% endif %}{% for x in c %}{{ x }}{{ row['d e'] }}{% endfor %}{{ a if b else e }}";
    const r = try references(t, false, &refs, &p);
    try testing.expectEqual(@as(usize, 8), r.len);
    try testing.expectEqualStrings("city", r[0].member);
    try testing.expectEqualStrings("d e", r[4].name);
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("{{ topic.city }} {% if b > 1 %}{{ topic }}{% endif %}{% for x in c %}{{ x }}{{ row['d e'] }}{% endfor %}{{ topic if b else e }}", try rename(t, false, "a", "topic", &out));
    try testing.expectEqualStrings("size == 'a' and z", try rename("a == 'a' and z", true, "a", "size", &out));
    try testing.expectEqualStrings("{{ a", try rename("{{ a", false, "a", "b", &out));
    try testing.expectEqualStrings(" a ", single("{{ a }}").?);
    try testing.expectEqual(null, single("{{ a }}{{ b }}"));
    try testing.expectEqual(null, single("x {{ a }}"));
}
