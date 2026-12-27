//! Patterns for lorebook keys, in the common notation. A card can hold any
//! pattern, so the time is bounded whatever it says: all possible places in
//! the pattern move along the text together, never back, and every step is
//! paid for from `fuel`.
//!
//! Known: characters, `.`, classes, \d \w \s \b and their opposites, groups,
//! alternatives, ^ $, * + ? {n,m} and their lazy forms (which match the same
//! texts), flags i m s u. Not known: looking ahead or behind, and references
//! back to groups; such a pattern is refused, not half understood.
const std = @import("std");
const unicode = @import("unicode");

pub const Error = error{ BadPattern, Unsupported, PatternTooLong };

pub const max_code = 1024;
const max_ranges = 512;

const Op = union(enum) {
    char: u21,
    any,
    class: struct { from: u16, to: u16, not: bool },
    split: [2]u16,
    jump: u16,
    line_start,
    line_end,
    word_edge: bool,
    match,
};

pub const Flags = packed struct { fold: bool = false, lines: bool = false, dot_all: bool = false };

pub const Pattern = struct {
    code: [max_code]Op = undefined,
    len: usize = 0,
    ranges: [max_ranges][2]u21 = undefined,
    ranges_len: usize = 0,
    flags: Flags = .{},

    /// `/pattern/flags` as cards write it, or a bare pattern.
    pub fn compile(p: *Pattern, text: []const u8, fold: bool) Error!void {
        p.len = 0;
        p.ranges_len = 0;
        p.flags = .{ .fold = fold };
        var body = text;
        if (delimited(text)) |d| {
            body = d.body;
            p.flags.fold = false;
            for (d.flags) |f| switch (f) {
                'i' => p.flags.fold = true,
                'm' => p.flags.lines = true,
                's' => p.flags.dot_all = true,
                else => {},
            };
        }
        if (body.len == 0 or !std.unicode.utf8ValidateSlice(body)) return error.BadPattern;
        var c: Compiler = .{ .p = p, .s = body };
        try c.alternatives(0);
        if (c.i != body.len) return error.BadPattern;
        try c.emit(.match);
    }

    /// Does it match anywhere in `text`? Null when the fuel ran out.
    pub fn find(p: *const Pattern, text: []const u8, fuel: *u64) ?bool {
        var now: Set = .{};
        var then: Set = .{};
        var i: usize = 0;
        var before: ?u21 = null;
        while (true) {
            var j = i;
            const cp: ?u21 = if (i < text.len) unicode.decode(text, &j) else null;
            const edge = isWord(before) != isWord(cp);
            const at: Place = .{
                .start = before == null or (p.flags.lines and before.? == '\n'),
                .end = cp == null or (p.flags.lines and cp.? == '\n'),
                .edge = edge,
            };
            // A match may begin at every place.
            if (p.add(&now, 0, at, fuel)) return true;
            for (now.waiting[0..now.waiting_len]) |w| if (p.add(&now, w, at, fuel)) return true;
            const c = cp orelse return false;
            if (fuel.* < now.n + 1) return null;
            fuel.* -= now.n + 1;
            const low = if (p.flags.fold) lower(c) else c;
            then.clear();
            for (now.list[0..now.n]) |pc| if (p.step(pc, c, low)) then.put(pc + 1);
            // What follows is taken up when the next character is known.
            now.clear();
            @memcpy(now.waiting[0..then.n], then.list[0..then.n]);
            now.waiting_len = then.n;
            before = c;
            i = j;
            if (fuel.* == 0) return null;
        }
    }

    const Place = struct { start: bool, end: bool, edge: bool };

    const Set = struct {
        list: [max_code]u16 = undefined,
        n: usize = 0,
        in: std.StaticBitSet(max_code) = .empty,
        /// Reached by the last character, not yet followed.
        waiting: [max_code]u16 = undefined,
        waiting_len: usize = 0,

        fn clear(s: *Set) void {
            s.n = 0;
            s.in = .empty;
        }
        fn put(s: *Set, pc: usize) void {
            if (s.in.isSet(pc)) return;
            s.in.set(pc);
            s.list[s.n] = @intCast(pc);
            s.n += 1;
        }
    };

    /// Everything reachable from `from` without a character; true at the end.
    fn add(p: *const Pattern, set: *Set, from: u16, at: Place, fuel: *u64) bool {
        var stack: [2 * max_code + 2]u16 = undefined;
        var n: usize = 1;
        stack[0] = from;
        while (n > 0) {
            n -= 1;
            const pc = stack[n];
            if (set.in.isSet(pc)) continue;
            fuel.* -|= 1;
            switch (p.code[pc]) {
                .match => return true,
                .jump => |to| {
                    set.in.set(pc);
                    stack[n] = to;
                    n += 1;
                },
                .split => |to| {
                    set.in.set(pc);
                    for (to) |t| if (!set.in.isSet(t)) {
                        stack[n] = t;
                        n += 1;
                    };
                },
                .line_start, .line_end, .word_edge => {
                    set.in.set(pc);
                    const ok = switch (p.code[pc]) {
                        .line_start => at.start,
                        .line_end => at.end,
                        .word_edge => |want| at.edge == want,
                        else => unreachable,
                    };
                    if (ok) {
                        stack[n] = pc + 1;
                        n += 1;
                    }
                },
                else => set.put(pc),
            }
        }
        return false;
    }

    fn step(p: *const Pattern, pc: u16, c: u21, low: u21) bool {
        switch (p.code[pc]) {
            .char => |x| return x == low,
            .any => return p.flags.dot_all or c != '\n',
            .class => |k| {
                var in = false;
                for (p.ranges[k.from..k.to]) |r| if ((c >= r[0] and c <= r[1]) or (low >= r[0] and low <= r[1]) or (p.flags.fold and upperIn(low, r))) {
                    in = true;
                    break;
                };
                return in != k.not;
            },
            else => unreachable,
        }
    }
};

fn upperIn(low: u21, r: [2]u21) bool {
    var b: [unicode.longest_case_mapping]u21 = undefined;
    const u = unicode.caseMapping(low, .upper, &b);
    return u.len == 1 and u[0] >= r[0] and u[0] <= r[1];
}

pub fn lower(c: u21) u21 {
    if (c < 128) return std.ascii.toLower(@intCast(c));
    var b: [unicode.longest_case_mapping]u21 = undefined;
    const l = unicode.caseMapping(c, .lower, &b);
    return if (l.len == 1) l[0] else c;
}

pub fn isWord(c_: ?u21) bool {
    const c = c_ orelse return false;
    if (c < 128) return std.ascii.isAlphanumeric(@intCast(c)) or c == '_';
    // Letters of all scripts: \b is of use in Hebrew too.
    return switch (@tagName(unicode.generalCategory(c))[0]) {
        'L', 'l', 'N', 'n', 'M', 'm' => true,
        else => false,
    };
}

/// "/body/flags"; null for anything else.
pub fn delimited(text: []const u8) ?struct { body: []const u8, flags: []const u8 } {
    if (text.len < 3 or text[0] != '/') return null;
    const end = std.mem.findScalarLast(u8, text, '/').?;
    if (end < 2) return null;
    for (text[end + 1 ..]) |c| if (std.mem.findScalar(u8, "dgimsuvy", c) == null) return null;
    return .{ .body = text[1..end], .flags = text[end + 1 ..] };
}

const Compiler = struct {
    p: *Pattern,
    s: []const u8,
    i: usize = 0,
    /// Repeats of repeats of nothing cost time but no code.
    atoms: usize = 0,

    fn emit(c: *Compiler, op: Op) Error!void {
        if (c.p.len == max_code) return error.PatternTooLong;
        c.p.code[c.p.len] = op;
        c.p.len += 1;
    }

    fn at(c: *const Compiler) u8 {
        return if (c.i < c.s.len) c.s[c.i] else 0;
    }

    /// Put a hole at `where`, moving what follows and its targets.
    fn insert(c: *Compiler, where: usize, op: Op) Error!void {
        try c.emit(.match);
        const code = c.p.code[0..c.p.len];
        std.mem.copyBackwards(Op, code[where + 1 ..], code[where .. code.len - 1]);
        for (code[where + 1 ..]) |*o| switch (o.*) {
            .jump => |*t| if (t.* >= where) {
                t.* += 1;
            },
            .split => |*t| for (t) |*x| if (x.* >= where) {
                x.* += 1;
            },
            else => {},
        };
        code[where] = op;
    }

    fn alternatives(c: *Compiler, depth: usize) Error!void {
        if (depth > 32) return error.PatternTooLong;
        const start = c.p.len;
        try c.sequence(depth);
        if (c.at() != '|' or c.i >= c.s.len) return;
        c.i += 1;
        // split first, second; first; jump end; second.
        try c.insert(start, .{ .split = .{ @intCast(start + 1), 0 } });
        const jump = c.p.len;
        try c.emit(.{ .jump = 0 });
        c.p.code[start].split[1] = @intCast(c.p.len);
        try c.alternatives(depth + 1);
        c.p.code[jump] = .{ .jump = @intCast(c.p.len) };
    }

    fn sequence(c: *Compiler, depth: usize) Error!void {
        while (c.i < c.s.len and c.at() != '|' and c.at() != ')') {
            const start = c.p.len;
            const from = c.i;
            try c.atom(depth);
            const upto = c.i;
            try c.repeat(start, from, upto, depth);
        }
    }

    fn repeat(c: *Compiler, start: usize, from: usize, upto: usize, depth: usize) Error!void {
        var low: usize = 1;
        var high: ?usize = 1;
        switch (c.at()) {
            '*' => {
                low = 0;
                high = null;
                c.i += 1;
            },
            '+' => {
                high = null;
                c.i += 1;
            },
            '?' => {
                low = 0;
                c.i += 1;
            },
            '{' => {
                const end = std.mem.findScalarPos(u8, c.s, c.i, '}') orelse return;
                const body = c.s[c.i + 1 .. end];
                const comma = std.mem.findScalar(u8, body, ',');
                low = std.fmt.parseInt(usize, body[0 .. comma orelse body.len], 10) catch return;
                high = if (comma) |k| (if (k + 1 == body.len) null else std.fmt.parseInt(usize, body[k + 1 ..], 10) catch return) else low;
                if (high) |h| if (h < low) return error.BadPattern;
                if (low > 256 or (high orelse 0) > 256) return error.PatternTooLong;
                c.i = end + 1;
            },
            else => return,
        }
        // Lazy: the same texts match.
        if (c.at() == '?') c.i += 1;
        if (c.at() == '+') return error.Unsupported;
        const after = c.i;
        if (low == 0 and high != null and high.? == 0) {
            c.p.len = start;
            return;
        }
        // Copies are compiled anew from the same characters.
        if (low == 0) {
            try c.insert(start, .{ .split = .{ @intCast(start + 1), 0 } });
            if (high == null) try c.emit(.{ .jump = @intCast(start) });
            c.p.code[start].split[1] = @intCast(c.p.len);
        }
        var last = start;
        var n: usize = 1;
        while (n < low) : (n += 1) {
            last = c.p.len;
            try c.again(from, upto, depth);
        }
        if (high) |h| {
            while (n < h) : (n += 1) {
                const s = c.p.len;
                try c.emit(.{ .split = .{ @intCast(s + 1), 0 } });
                try c.again(from, upto, depth);
                c.p.code[s].split[1] = @intCast(c.p.len);
            }
        } else if (low > 0) try c.emit(.{ .split = .{ @intCast(last), @intCast(c.p.len + 1) } });
        c.i = after;
    }

    fn again(c: *Compiler, from: usize, upto: usize, depth: usize) Error!void {
        c.i = from;
        try c.atom(depth);
        std.debug.assert(c.i == upto);
    }

    fn atom(c: *Compiler, depth: usize) Error!void {
        c.atoms += 1;
        if (c.atoms > 4 * max_code) return error.PatternTooLong;
        var j = c.i;
        const cp = unicode.decode(c.s, &j);
        c.i = j;
        switch (cp) {
            '(' => {
                if (c.at() == '?') {
                    const rest = c.s[c.i..];
                    if (std.mem.startsWith(u8, rest, "?:")) {
                        c.i += 2;
                    } else if (std.mem.startsWith(u8, rest, "?<") and rest.len > 2 and rest[2] != '=' and rest[2] != '!') {
                        c.i += (std.mem.findScalar(u8, rest, '>') orelse return error.BadPattern) + 1;
                    } else return error.Unsupported;
                }
                try c.alternatives(depth + 1);
                if (c.at() != ')' or c.i >= c.s.len) return error.BadPattern;
                c.i += 1;
            },
            '.' => try c.emit(.any),
            '^' => try c.emit(.line_start),
            '$' => try c.emit(.line_end),
            '[' => try c.class(),
            '*', '+', '?' => return error.BadPattern,
            '\\' => {
                if (c.i >= c.s.len) return error.BadPattern;
                const k = c.at();
                if (k == 'b' or k == 'B') {
                    c.i += 1;
                    return c.emit(.{ .word_edge = k == 'b' });
                }
                const from: u16 = @intCast(c.p.ranges_len);
                if (try c.shorthand(k)) |not| {
                    c.i += 1;
                    return c.emit(.{ .class = .{ .from = from, .to = @intCast(c.p.ranges_len), .not = not } });
                }
                try c.char(try c.escaped());
            },
            else => try c.char(cp),
        }
    }

    fn char(c: *Compiler, cp: u21) Error!void {
        try c.emit(.{ .char = if (c.p.flags.fold) lower(cp) else cp });
    }

    fn range(c: *Compiler, a: u21, b: u21) Error!void {
        if (b < a) return error.BadPattern;
        if (c.p.ranges_len == max_ranges) return error.PatternTooLong;
        c.p.ranges[c.p.ranges_len] = .{ a, b };
        c.p.ranges_len += 1;
    }

    /// \d and the like: puts its ranges, says whether it is the opposite.
    fn shorthand(c: *Compiler, k: u8) Error!?bool {
        switch (std.ascii.toLower(k)) {
            'd' => try c.range('0', '9'),
            'w' => {
                try c.range('0', '9');
                try c.range('A', 'Z');
                try c.range('a', 'z');
                try c.range('_', '_');
            },
            's' => {
                try c.range(9, 13);
                try c.range(' ', ' ');
                try c.range(0xA0, 0xA0);
                try c.range(0x2000, 0x200A);
                try c.range(0x2028, 0x2029);
            },
            else => return null,
        }
        return std.ascii.isUpper(k);
    }

    fn escaped(c: *Compiler) Error!u21 {
        const k = c.at();
        var j = c.i;
        const cp = unicode.decode(c.s, &j);
        c.i = j;
        switch (k) {
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'f' => return 12,
            'v' => return 11,
            '0' => return 0,
            '1'...'9', 'k', 'p', 'P' => return error.Unsupported,
            'x', 'u' => {
                const braces = k == 'u' and c.at() == '{';
                const from = c.i + @intFromBool(braces);
                const to = if (braces) std.mem.findScalarPos(u8, c.s, from, '}') orelse return error.BadPattern else from + @as(usize, if (k == 'x') 2 else 4);
                if (to > c.s.len) return error.BadPattern;
                c.i = to + @intFromBool(braces);
                return std.fmt.parseInt(u21, c.s[from..to], 16) catch error.BadPattern;
            },
            else => return if (std.ascii.isAlphanumeric(k)) error.BadPattern else cp,
        }
    }

    fn class(c: *Compiler) Error!void {
        const from: u16 = @intCast(c.p.ranges_len);
        const not = c.at() == '^';
        if (not) c.i += 1;
        while (true) {
            if (c.i >= c.s.len) return error.BadPattern;
            if (c.at() == ']') break;
            const a = (try c.member()) orelse continue;
            if (c.at() == '-' and c.i + 1 < c.s.len and c.s[c.i + 1] != ']') {
                c.i += 1;
                try c.range(a, (try c.member()) orelse return error.BadPattern);
            } else try c.range(a, a);
        }
        c.i += 1;
        try c.emit(.{ .class = .{ .from = from, .to = @intCast(c.p.ranges_len), .not = not } });
    }

    /// One character of a class; null when a shorthand was put instead.
    fn member(c: *Compiler) Error!?u21 {
        var j = c.i;
        const cp = unicode.decode(c.s, &j);
        c.i = j;
        if (cp != '\\') return cp;
        if (c.i >= c.s.len) return error.BadPattern;
        if (c.at() == 'b') {
            c.i += 1;
            return 8;
        }
        if (try c.shorthand(c.at())) |not| {
            // An opposite within a class would need sets.
            if (not) return error.Unsupported;
            c.i += 1;
            return null;
        }
        return try c.escaped();
    }
};

test "pattern: what matches" {
    const testing = std.testing;
    const T = struct { []const u8, []const u8, bool };
    for ([_]T{
        .{ "abc", "xabcx", true },               .{ "abc", "xaBcx", false },
        .{ "/abc/i", "xaBcx", true },            .{ "a.c", "a\nc", false },
        .{ "/a.c/s", "a\nc", true },             .{ "^ab|cd$", "xxcd", true },
        .{ "^ab|cd$", "xab", false },            .{ "/^b$/m", "a\nb\nc", true },
        .{ "a{2,3}b", "ab", false },             .{ "a{2,3}b", "aaaab", true },
        .{ "^a{2,3}b", "aaaab", false },         .{ "^a{2}$", "aa", true },
        .{ "^a{2,}$", "aaaaa", true },           .{ "^a{2,}$", "a", false },
        .{ "^(ab?c)+$", "acabcac", true },       .{ "^(ab?c)+$", "acab", false },
        .{ "\\bcat\\b", "a cat.", true },        .{ "\\bcat\\b", "concat", false },
        .{ "\\Bcat", "concat", true },           .{ "[a-c\\d]x", "7x", true },
        .{ "[^a-c]x", "bx", false },             .{ "/[A-C]+z/i", "abz", true },
        .{ "\\u05d0+", "\u{5d0}\u{5d0}", true }, .{ "/\u{c9}t/i", "\u{e9}T", true },
        .{ "(?:a|b|)c$", "c", true },            .{ "^(a*)*$", "aaab", false },
        .{ "x*?y", "xxy", true },                .{ "^a{0}b$", "b", true },
        .{ "a{,2}", "a{,2}", true },
        .{ "\\bשלום\\b", "אמר שלום.", true },
        .{ "^(a|b(c|d)*){2}$", "bcda", true },   .{ "a$b", "ab", false },
    }) |t| {
        errdefer std.debug.print("{s} on {s}\n", .{ t[0], t[1] });
        var p: Pattern = .{};
        try p.compile(t[0], false);
        var fuel: u64 = 100_000;
        try testing.expectEqual(@as(?bool, t[2]), p.find(t[1], &fuel));
    }
    var p: Pattern = .{};
    for ([_][]const u8{ "(a", "a)", "[a", "*a", "a{3,2}", "\\" }) |s| try testing.expectError(error.BadPattern, p.compile(s, false));
    for ([_][]const u8{ "(?=a)", "(a)\\1", "(?<!a)b" }) |s| try testing.expectError(error.Unsupported, p.compile(s, false));
    try testing.expectError(error.PatternTooLong, p.compile("((a{200}){200}){200}", false));
}

test "pattern: patterns made to take forever do not" {
    const testing = std.testing;
    var p: Pattern = .{};
    const text = "a" ** 20_000;
    for ([_][]const u8{ "(a+)+$b", "(a|aa)+$b", "(a*)*b", "([a-zA-Z]+)*1", "a{100}a{100}a{100}b" }) |s| {
        try p.compile(s, false);
        var fuel: u64 = 20_000_000;
        try testing.expectEqual(@as(?bool, false), p.find(text, &fuel));
        fuel = 1000;
        try testing.expectEqual(@as(?bool, null), p.find(text, &fuel));
    }
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    for (0..30_000) |_| {
        var b: [24]u8 = undefined;
        for (&b) |*c| c.* = "ab()[]{}|*+?\\^$.-,1d"[r.uintLessThan(usize, 20)];
        p.compile(b[0 .. 1 + r.uintLessThan(usize, 24)], r.boolean()) catch continue;
        var fuel: u64 = 100_000;
        _ = p.find("abaab1a-b", &fuel);
    }
}
