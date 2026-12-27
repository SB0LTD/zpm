//! Program text (UTF-8) into tokens, one at a time. The parser says when a
//! slash starts a regular expression and when a brace ends a template hole.
const std = @import("std");
const val = @import("value.sig");
const heap = @import("heap.sig");
const strings = @import("strings.sig");
const Vm = @import("vm.sig").Vm;
const Value = val.Value;

pub const Error = error{ Syntax, OutOfMemory, Throw, Stop };

pub const T = enum(u8) {
    eof, ident, private, number, bigint, string, template, regex,
    // marks
    lbrace, rbrace, lparen, rparen, lbracket, rbracket, dot, ellipsis, semi, comma, question, qdot, colon, arrow, at,
    // operators; the assignments follow in the order of what they do
    lt, gt, le, ge, eq, ne, seq, sne, not, tilde, inc, dec,
    add, sub, mul, div, mod, pow, shl, shr, ushr, band, bor, bxor, land, lor, nullish,
    assign, add_as, sub_as, mul_as, div_as, mod_as, pow_as, shl_as, shr_as, ushr_as, band_as, bor_as, bxor_as, land_as, lor_as, nullish_as,
};

pub const Kw = enum(u8) {
    none,
    // reserved
    @"break", case, @"catch", class, @"const", @"continue", debugger, default, delete, do, @"else", @"export", extends, false,
    finally, @"for", function, @"if", import, in, instanceof, new, null, @"return", super, @"switch", this, throw, true, @"try",
    typeof, @"var", void, @"while", with, @"enum",
    // names in some places
    let, static, yield, await, async, of, get, set, as, from, target, meta, eval, arguments, constructor,

    pub fn reserved(k: Kw) bool {
        return k != .none and @intFromEnum(k) <= @intFromEnum(Kw.@"enum");
    }
};
const keywords = blk: {
    const names = @typeInfo(Kw).@"enum".field_names;
    var kv: [names.len - 1]struct { []const u8, Kw } = undefined;
    for (names[1..], 0..) |n, i| kv[i] = .{ n, @enumFromInt(i + 1) };
    const done = kv;
    break :blk std.StaticStringMap(Kw).initComptime(done);
};

pub const Token = struct {
    t: T = .eof,
    kw: Kw = .none,
    /// A line ended before it.
    nl: bool = false,
    /// The name or string was written with escapes.
    escaped: bool = false,
    start: u32 = 0,
    end: u32 = 0,
    num: f64 = 0,
    /// Name, string, template text (`hole`: bad escape), regex source.
    v: Value = Value.undef,
    /// Template: the raw text; regex: the flags.
    v2: Value = Value.undef,
    /// Template: it ends here, no hole follows.
    tail: bool = false,
    /// A number or an escape of the old kind (010, "\1"): not in strict code.
    old: bool = false,
};

pub const Lexer = struct {
    vm: *Vm,
    src: []const u8,
    i: usize = 0,
    buf: heap.List(u16) = .{},
    fail_at: u32 = 0,
    message: [200]u8 = undefined,
    message_len: usize = 0,
    /// Modules have no comments like those of HTML.
    module: bool = false,

    pub fn fail(l: *Lexer, at: usize, comptime fmt: []const u8, args: anytype) Error {
        l.fail_at = @intCast(@min(at, l.src.len));
        const m = std.fmt.bufPrint(&l.message, fmt, args) catch l.message[0..];
        l.message_len = m.len;
        return error.Syntax;
    }

    inline fn peek(l: *const Lexer, k: usize) u8 {
        return if (l.i + k < l.src.len) l.src[l.i + k] else 0;
    }

    fn blanks(l: *Lexer) Error!bool {
        var nl = false;
        while (l.i < l.src.len) {
            const c = l.src[l.i];
            switch (c) {
                ' ', '\t', 11, 12 => l.i += 1,
                '\n', '\r' => {
                    nl = true;
                    l.i += 1;
                },
                '/' => {
                    if (l.peek(1) == '/') {
                        l.lineEnd();
                    } else if (l.peek(1) == '*') {
                        const from = l.i;
                        const end = std.mem.indexOfPos(u8, l.src, l.i + 2, "*/") orelse return l.fail(from, "Invalid or unexpected token", .{});
                        if (std.mem.indexOfAny(u8, l.src[from..end], "\r\n") != null or std.mem.indexOf(u8, l.src[from..end], "\u{2028}") != null or std.mem.indexOf(u8, l.src[from..end], "\u{2029}") != null) nl = true;
                        l.i = end + 2;
                    } else return nl;
                },
                '<' => if (!l.module and std.mem.startsWith(u8, l.src[l.i..], "<!--")) l.lineEnd() else return nl,
                '-' => if (!l.module and (nl or l.i == 0) and std.mem.startsWith(u8, l.src[l.i..], "-->")) l.lineEnd() else return nl,
                '#' => if (l.i == 0 and l.peek(1) == '!') l.lineEnd() else return nl,
                else => {
                    if (c < 0x80) return nl;
                    var j = l.i;
                    const cp = strings.decode(l.src, &j);
                    if (cp > 0xFFFF or !strings.isSpace(@intCast(cp))) return nl;
                    if (cp == 0x2028 or cp == 0x2029) nl = true;
                    l.i = j;
                },
            }
        }
        return nl;
    }
    fn lineEnd(l: *Lexer) void {
        while (l.i < l.src.len and l.src[l.i] != '\n' and l.src[l.i] != '\r') {
            if (l.src[l.i] == 0xE2 and (std.mem.startsWith(u8, l.src[l.i..], "\u{2028}") or std.mem.startsWith(u8, l.src[l.i..], "\u{2029}"))) return;
            l.i += 1;
        }
    }

    fn isStart(cp: u32) bool {
        if (cp < 0x80) return std.ascii.isAlphabetic(@intCast(cp)) or cp == '_' or cp == '$';
        return isLetter(cp);
    }
    fn isPart(cp: u32) bool {
        if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_' or cp == '$';
        return isLetter(cp) or cp == 0x200C or cp == 0x200D or cp == 0xFF65 or (cp >= 0x1FBF0 and cp <= 0x1FBF9);
    }
    /// Letters and marks, roughly: whatever is not known to be a sign.
    pub fn isLetter(cp: u32) bool {
        return switch (cp) {
            0xAA, 0xB5, 0xB7, 0xBA, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2010 - 0x41 => true,
            0x2010 - 0x40...0x206F => false,
            0x2070...0x209C, 0x2102...0x2188 => true,
            0x209D...0x2101, 0x2189...0x2BFF => false,
            0x2C00...0x2DFF, 0x3005...0x3007, 0x3021...0x302F, 0x3031...0x3035, 0x3038...0x303C, 0x3041...0xD7FF, 0xF900...0xFD3D, 0xFD50...0xFDFB, 0xFE20...0xFE2F, 0xFE70...0xFEFC, 0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A, 0xFF66...0xFFDC => true,
            0x10000...0x1F000 - 1, 0x20000...0xE01EF => true,
            else => false,
        };
    }

    pub fn next(l: *Lexer) Error!Token {
        const nl = try l.blanks();
        var t = Token{ .nl = nl, .start = @intCast(l.i) };
        if (l.i >= l.src.len) {
            t.end = t.start;
            return t;
        }
        const c = l.src[l.i];
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c == '\\' or c >= 0x80) {
            try l.name(&t);
        } else if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(l.peek(1)))) {
            try l.number(&t);
        } else switch (c) {
            '"', '\'' => try l.string(&t),
            '`' => {
                l.i += 1;
                try l.template(&t);
            },
            '#' => {
                l.i += 1;
                try l.name(&t);
                t.t = .private;
                t.kw = .none;
                // (as written, or with what its escapes stand for)
                t.v = Value.str(if (t.escaped) try strings.intern(l.vm, try strings.concat(l.vm, try strings.atom(l.vm, "#"), t.v.asStr())) else try strings.atom(l.vm, l.src[t.start..l.i]));
            },
            else => try l.mark(&t),
        }
        t.end = @intCast(l.i);
        return t;
    }

    fn name(l: *Lexer, t: *Token) Error!void {
        const from = l.i;
        t.t = .ident;
        while (l.i < l.src.len and l.src[l.i] < 0x80 and (std.ascii.isAlphanumeric(l.src[l.i]) or l.src[l.i] == '_' or l.src[l.i] == '$')) l.i += 1;
        const c = l.peek(0);
        if (c != '\\' and c < 0x80) {
            const s = l.src[from..l.i];
            if (s.len == 0) return l.fail(from, "Invalid or unexpected token", .{});
            if (s.len >= 2 and s.len <= 11 and std.ascii.isLower(s[0])) t.kw = keywords.get(s) orelse .none;
            t.v = Value.str(try strings.atom(l.vm, s));
            return;
        }
        l.buf.n = 0;
        var i = from;
        while (i < l.src.len) {
            var cp: u32 = undefined;
            var j = i;
            if (l.src[i] == '\\') {
                if (i + 1 >= l.src.len or l.src[i + 1] != 'u') return l.fail(i, "Invalid Unicode escape sequence", .{});
                j = i + 2;
                cp = l.unicodeEscape(&j) orelse return l.fail(i, "Invalid Unicode escape sequence", .{});
                t.escaped = true;
            } else cp = strings.decode(l.src, &j);
            if (!(if (i == from) isStart(cp) else isPart(cp))) {
                if (i == from) return l.fail(i, "Invalid or unexpected token", .{});
                break;
            }
            try l.putPoint(cp);
            i = j;
        }
        l.i = i;
        t.v = Value.str(try strings.intern(l.vm, try strings.wide(l.vm, l.buf.slice())));
        // A word of the language stays one, however it is written and
        // whatever follows it.
        if (l.buf.n >= 2 and l.buf.n <= 11) {
            var w: [11]u8 = undefined;
            for (l.buf.slice(), 0..) |u, k| w[k] = if (u < 128) @intCast(u) else 0;
            t.kw = keywords.get(w[0..l.buf.n]) orelse .none;
        }
    }
    fn put(l: *Lexer, u: u16) Error!void {
        _ = l.buf.add(&l.vm.scratch, u) catch return error.OutOfMemory;
    }
    fn putPoint(l: *Lexer, cp: u32) Error!void {
        if (cp > 0xFFFF) {
            try l.put(@intCast(0xD800 + ((cp - 0x10000) >> 10)));
            try l.put(@intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)));
        } else try l.put(@intCast(cp));
    }
    /// After `\u`.
    fn unicodeEscape(l: *Lexer, j: *usize) ?u32 {
        var cp: u32 = 0;
        if (j.* < l.src.len and l.src[j.*] == '{') {
            j.* += 1;
            var n: usize = 0;
            while (j.* < l.src.len and l.src[j.*] != '}') : (j.* += 1) {
                cp = cp * 16 + (std.fmt.charToDigit(l.src[j.*], 16) catch return null);
                if (cp > 0x10FFFF) return null;
                n += 1;
            }
            if (j.* >= l.src.len or n == 0) return null;
            j.* += 1;
            return cp;
        }
        for (0..4) |_| {
            if (j.* >= l.src.len) return null;
            cp = cp * 16 + (std.fmt.charToDigit(l.src[j.*], 16) catch return null);
            j.* += 1;
        }
        return cp;
    }

    fn digits(l: *Lexer, base: u8, out: *[1100]u8, n: *usize) Error!void {
        while (l.i < l.src.len) : (l.i += 1) {
            const c = l.src[l.i];
            if (c == '_') {
                if (n.* == 0 or !std.ascii.isAlphanumeric(l.peek(1)) or l.src[l.i - 1] == '_') return l.fail(l.i, "Numeric separators are not allowed here", .{});
                continue;
            }
            _ = std.fmt.charToDigit(c, base) catch return;
            if (n.* == out.len) return l.fail(l.i, "Number too long", .{});
            out[n.*] = c;
            n.* += 1;
        }
    }
    fn number(l: *Lexer, t: *Token) Error!void {
        t.t = .number;
        var b: [1100]u8 = undefined;
        var n: usize = 0;
        const base: u8 = if (l.src[l.i] == '0') switch (l.peek(1)) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 10,
        } else 10;
        if (base != 10) {
            l.i += 2;
            try l.digits(base, &b, &n);
            t.num = strings.radix(b[0..n], base) orelse return l.fail(l.i, "Invalid or unexpected token", .{});
            if (l.peek(0) == 'n') {
                l.i += 1;
                t.t = .bigint;
                var all: [1102]u8 = undefined;
                @memcpy(all[0..2], l.src[t.start..][0..2]);
                @memcpy(all[2..][0..n], b[0..n]);
                t.v = Value.str(try strings.latin(l.vm, all[0 .. n + 2]));
            }
        } else {
            try l.digits(10, &b, &n);
            const zero = n > 1 and b[0] == '0';
            t.old = zero;
            if (zero and std.mem.indexOfScalar(u8, l.src[t.start..l.i], '_') != null) return l.fail(l.i, "Numeric separator can not be used after leading 0", .{});
            if (l.peek(0) == 'n') {
                if (zero) return l.fail(l.i, "Invalid BigInt syntax", .{});
                l.i += 1;
                t.t = .bigint;
                t.v = Value.str(try strings.latin(l.vm, b[0..n]));
            } else if (zero and strings.radix(b[1..n], 8) != null) {
                // An old octal number, unless it has an 8 or a 9.
                t.num = strings.radix(b[1..n], 8).?;
            } else {
                if (l.peek(0) == '.') {
                    b[n] = '.';
                    n += 1;
                    l.i += 1;
                    try l.digits(10, &b, &n);
                }
                if (l.peek(0) | 32 == 'e') {
                    var k: usize = 1;
                    if (l.peek(1) == '+' or l.peek(1) == '-') k = 2;
                    if (!std.ascii.isDigit(l.peek(k))) return l.fail(l.i, "Invalid or unexpected token", .{});
                    if (n + 3 > b.len) return l.fail(l.i, "Number too long", .{});
                    @memcpy(b[n..][0..k], l.src[l.i..][0..k]);
                    n += k;
                    l.i += k;
                    try l.digits(10, &b, &n);
                }
                t.num = if (strings.decimalPrefix(b[0..n])) |p| p.x else 0;
            }
        }
        const c = l.peek(0);
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c == '\\') return l.fail(l.i, "Invalid or unexpected token", .{});
    }

    /// An escape at `\`: puts its units; false when it is not valid.
    fn escape(l: *Lexer, t: *Token, in_template: bool) Error!bool {
        l.i += 1;
        const c = l.peek(0);
        l.i += 1;
        switch (c) {
            'n' => try l.put('\n'),
            't' => try l.put('\t'),
            'r' => try l.put('\r'),
            'b' => try l.put(8),
            'f' => try l.put(12),
            'v' => try l.put(11),
            '\r' => if (l.peek(0) == '\n') {
                l.i += 1;
            },
            '\n' => {},
            'x' => {
                const a = std.fmt.charToDigit(l.peek(0), 16) catch return false;
                const b = std.fmt.charToDigit(l.peek(1), 16) catch return false;
                l.i += 2;
                try l.put(@as(u16, a) * 16 + b);
            },
            'u' => {
                var j = l.i;
                const cp = l.unicodeEscape(&j) orelse return false;
                l.i = j;
                try l.putPoint(cp);
            },
            '0'...'7' => {
                if (in_template) {
                    if (c != '0' or std.ascii.isDigit(l.peek(0))) return false;
                    try l.put(0);
                    return true;
                }
                if (c != '0' or std.ascii.isDigit(l.peek(0))) t.old = true;
                var x: u16 = c - '0';
                var k: usize = 1;
                while (k < 3 and l.peek(0) >= '0' and l.peek(0) <= '7' and x * 8 + (l.peek(0) - '0') < 256) : (k += 1) {
                    x = x * 8 + (l.peek(0) - '0');
                    l.i += 1;
                }
                try l.put(x);
            },
            '8', '9' => {
                if (in_template) return false;
                t.old = true;
                try l.put(c);
            },
            else => {
                l.i -= 1;
                if (l.i >= l.src.len) return false;
                const cp = strings.decode(l.src, &l.i);
                if (cp != 0x2028 and cp != 0x2029) try l.putPoint(cp);
            },
        }
        return true;
    }

    fn string(l: *Lexer, t: *Token) Error!void {
        t.t = .string;
        const q = l.src[l.i];
        l.i += 1;
        const from = l.i;
        while (l.i < l.src.len and l.src[l.i] != q and l.src[l.i] != '\\' and l.src[l.i] >= 32 and l.src[l.i] < 0x80) l.i += 1;
        if (l.peek(0) == q) {
            const s = l.src[from..l.i];
            l.i += 1;
            t.v = Value.str(if (s.len <= 40) try strings.atom(l.vm, s) else try strings.latin(l.vm, s));
            return;
        }
        l.i = from;
        l.buf.n = 0;
        while (true) {
            if (l.i >= l.src.len or l.src[l.i] == '\n' or l.src[l.i] == '\r') return l.fail(t.start, "Invalid or unexpected token", .{});
            const c = l.src[l.i];
            if (c == q) break;
            if (c == '\\') {
                t.escaped = true;
                if (!try l.escape(t, false)) return l.fail(l.i, "Invalid escape sequence", .{});
            } else if (c < 0x80) {
                try l.put(c);
                l.i += 1;
            } else try l.putPoint(strings.decode(l.src, &l.i));
        }
        l.i += 1;
        const s = try strings.wide(l.vm, l.buf.slice());
        t.v = Value.str(if (s.len <= 40) try strings.intern(l.vm, s) else s);
    }

    /// Text of a template up to a hole or its end; `l.i` is behind the
    /// backtick or the brace.
    pub fn template(l: *Lexer, t: *Token) Error!void {
        t.t = .template;
        const from = l.i;
        l.buf.n = 0;
        var good = true;
        var returns = false;
        while (true) {
            if (l.i >= l.src.len) return l.fail(t.start, "Unterminated template literal", .{});
            const c = l.src[l.i];
            if (c == '`') break;
            if (c == '$' and l.peek(1) == '{') break;
            if (c == '\\') {
                if (!try l.escape(t, true)) good = false;
            } else if (c == '\r') {
                returns = true;
                try l.put('\n');
                l.i += if (l.peek(1) == '\n') 2 else 1;
            } else if (c < 0x80) {
                try l.put(c);
                l.i += 1;
            } else try l.putPoint(strings.decode(l.src, &l.i));
        }
        t.v = if (good) Value.str(try strings.wide(l.vm, l.buf.slice())) else Value.hole;
        var raw = try strings.utf8(l.vm, l.src[from..l.i]);
        if (returns) {
            var b = strings.Builder{ .vm = l.vm };
            const cs = raw.chars();
            var i: usize = 0;
            while (i < cs.len()) : (i += 1) {
                if (cs.at(i) == '\r') {
                    try b.unit('\n');
                    if (i + 1 < cs.len() and cs.at(i + 1) == '\n') i += 1;
                } else try b.unit(cs.at(i));
            }
            raw = try b.done();
        }
        t.v2 = Value.str(raw);
        t.tail = l.src[l.i] == '`';
        l.i += if (t.tail) 1 else 2;
        t.end = @intCast(l.i);
    }

    fn lineEnds(l: *const Lexer) bool {
        if (l.i >= l.src.len) return true;
        const c = l.src[l.i];
        return c == '\n' or c == '\r' or (c == 0xE2 and (std.mem.startsWith(u8, l.src[l.i..], "\u{2028}") or std.mem.startsWith(u8, l.src[l.i..], "\u{2029}")));
    }

    /// A slash was read where a value is expected: the regular expression.
    pub fn regex(l: *Lexer, t: *Token) Error!void {
        l.i = t.start + 1;
        var in_class = false;
        while (true) : (l.i += 1) {
            if (l.lineEnds()) return l.fail(t.start, "Invalid regular expression: missing /", .{});
            switch (l.src[l.i]) {
                '\\' => {
                    l.i += 1;
                    if (l.lineEnds()) return l.fail(t.start, "Invalid regular expression: missing /", .{});
                },
                '[' => in_class = true,
                ']' => in_class = false,
                '/' => if (!in_class) break,
                else => {},
            }
        }
        t.t = .regex;
        t.v = Value.str(try strings.utf8(l.vm, l.src[t.start + 1 .. l.i]));
        l.i += 1;
        const f = l.i;
        while (std.ascii.isAlphanumeric(l.peek(0))) l.i += 1;
        if (l.peek(0) == '\\' or l.peek(0) == '_' or l.peek(0) == '$') return l.fail(t.start, "Invalid regular expression flags", .{});
        t.v2 = Value.str(try strings.atom(l.vm, l.src[f..l.i]));
        t.end = @intCast(l.i);
    }

    fn mark(l: *Lexer, t: *Token) Error!void {
        const c = l.src[l.i];
        const d = l.peek(1);
        const e = l.peek(2);
        const r: struct { T, u8 } = switch (c) {
            '{' => .{ .lbrace, 1 },
            '}' => .{ .rbrace, 1 },
            '(' => .{ .lparen, 1 },
            ')' => .{ .rparen, 1 },
            '[' => .{ .lbracket, 1 },
            ']' => .{ .rbracket, 1 },
            ';' => .{ .semi, 1 },
            ',' => .{ .comma, 1 },
            ':' => .{ .colon, 1 },
            '~' => .{ .tilde, 1 },
            '@' => .{ .at, 1 },
            '.' => if (d == '.' and e == '.') .{ .ellipsis, 3 } else .{ .dot, 1 },
            '?' => if (d == '?') (if (e == '=') .{ .nullish_as, 3 } else .{ .nullish, 2 }) else if (d == '.' and !std.ascii.isDigit(e)) .{ .qdot, 2 } else .{ .question, 1 },
            '<' => if (d == '<') (if (e == '=') .{ .shl_as, 3 } else .{ .shl, 2 }) else if (d == '=') .{ .le, 2 } else .{ .lt, 1 },
            '>' => blk: {
                if (d == '>' and e == '>') break :blk if (l.peek(3) == '=') .{ .ushr_as, 4 } else .{ .ushr, 3 };
                if (d == '>') break :blk if (e == '=') .{ .shr_as, 3 } else .{ .shr, 2 };
                break :blk if (d == '=') .{ .ge, 2 } else .{ .gt, 1 };
            },
            '=' => if (d == '=') (if (e == '=') .{ .seq, 3 } else .{ .eq, 2 }) else if (d == '>') .{ .arrow, 2 } else .{ .assign, 1 },
            '!' => if (d == '=') (if (e == '=') .{ .sne, 3 } else .{ .ne, 2 }) else .{ .not, 1 },
            '+' => if (d == '+') .{ .inc, 2 } else if (d == '=') .{ .add_as, 2 } else .{ .add, 1 },
            '-' => if (d == '-') .{ .dec, 2 } else if (d == '=') .{ .sub_as, 2 } else .{ .sub, 1 },
            '*' => if (d == '*') (if (e == '=') .{ .pow_as, 3 } else .{ .pow, 2 }) else if (d == '=') .{ .mul_as, 2 } else .{ .mul, 1 },
            '/' => if (d == '=') .{ .div_as, 2 } else .{ .div, 1 },
            '%' => if (d == '=') .{ .mod_as, 2 } else .{ .mod, 1 },
            '&' => if (d == '&') (if (e == '=') .{ .land_as, 3 } else .{ .land, 2 }) else if (d == '=') .{ .band_as, 2 } else .{ .band, 1 },
            '|' => if (d == '|') (if (e == '=') .{ .lor_as, 3 } else .{ .lor, 2 }) else if (d == '=') .{ .bor_as, 2 } else .{ .bor, 1 },
            '^' => if (d == '=') .{ .bxor_as, 2 } else .{ .bxor, 1 },
            else => return l.fail(l.i, "Invalid or unexpected token", .{}),
        };
        t.t = r[0];
        l.i += r[1];
    }
};
