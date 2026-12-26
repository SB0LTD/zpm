//! Regular expressions: a pattern becomes a small program, a matcher that
//! goes back on a stack of its own runs it.
const std = @import("std");
const uni = @import("unicode");
const val = @import("value.sig");
const heap = @import("heap.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const Chars = val.Chars;

pub const Flags = struct {
    pub const d = 1;
    pub const g = 2;
    pub const i = 4;
    pub const m = 8;
    pub const s = 16;
    pub const u = 32;
    pub const v = 64;
    pub const y = 128;
    pub const letters = "dgimsuvy";
};

// Program words. Jumps are counted from the word that holds them.
const O = enum(u32) {
    match,
    char, // c
    any,
    all, // also ends of lines
    set, // length, set
    split, // first, second
    jmp,
    save, // register
    start,
    end,
    word,
    not_word,
    back, // group
    look, // kind (1: not), length
    look_end,
    zero, // register
    count, // register min max greedy, back to the body
    clear, // from, to
    mark, // register: the place
    moved, // register: fails when the place is still the same
    run, // min max length one-character-program
    _,
};
const back_bit = 0x100; // reads towards the start (lookbehind)
const INF = 0xFFFF_FFFF;

const Set = struct { from: u32, to: u32 };

const Compiler = struct {
    vm: *Vm,
    a: *heap.Arena,
    p: Chars,
    flags: u32,
    i: usize = 0,
    out: heap.List(u32) = .{},
    names: heap.List(u32) = .{},
    n_names: u32 = 0,
    groups: u32 = 1,
    /// All groups of the pattern, counted before.
    total: u32 = 1,
    has_names: bool = false,
    regs: u32 = 0,
    back: bool = false,
    depth: u32 = 0,
    why: []const u8 = "",
    source: *val.String,

    const C = @This();
    const Fail = Error || error{OutOfMemory};

    fn bad(c: *C, why: []const u8) Fail {
        var b: [200]u8 = undefined;
        return c.vm.throw(.SyntaxError, "Invalid regular expression: /{s}/: {s}", .{ strings.toUtf8(c.p, &b), why });
    }
    fn unicode(c: *const C) bool {
        return c.flags & (Flags.u | Flags.v) != 0;
    }
    fn more(c: *const C) bool {
        return c.i < c.p.len();
    }
    fn peek(c: *const C) u16 {
        return if (c.more()) c.p.at(c.i) else 0;
    }
    fn eat(c: *C, u: u16) bool {
        if (c.more() and c.p.at(c.i) == u) {
            c.i += 1;
            return true;
        }
        return false;
    }
    fn is(c: *const C, s: []const u8) bool {
        if (c.i + s.len > c.p.len()) return false;
        for (s, 0..) |x, k| if (c.p.at(c.i + k) != x) return false;
        return true;
    }
    fn emit(c: *C, w: u32) Fail!void {
        _ = try c.out.add(c.a, w);
    }
    fn op(c: *C, o: O) Fail!void {
        const reads = switch (o) {
            .char, .any, .all, .set, .back => c.back,
            else => false,
        };
        try c.emit(@intFromEnum(o) | if (reads) @as(u32, back_bit) else 0);
    }
    /// Words put in at `at`.
    fn insert(c: *C, at: u32, words_: []const u32) Fail!void {
        for (words_) |w| try c.emit(w);
        const s = c.out.slice();
        std.mem.copyBackwards(u32, s[at + words_.len ..], s[at .. s.len - words_.len]);
        @memcpy(s[at..][0..words_.len], words_);
    }
    fn here(c: *const C) u32 {
        return c.out.n;
    }

    fn countGroups(c: *C) void {
        var i: usize = 0;
        var in_class = false;
        while (i < c.p.len()) : (i += 1) {
            switch (c.p.at(i)) {
                '\\' => i += 1,
                '[' => in_class = true,
                ']' => in_class = false,
                '(' => if (!in_class) {
                    if (i + 1 < c.p.len() and c.p.at(i + 1) == '?') {
                        if (i + 3 < c.p.len() and c.p.at(i + 2) == '<' and c.p.at(i + 3) != '=' and c.p.at(i + 3) != '!') {
                            c.total += 1;
                            c.has_names = true;
                        }
                    } else c.total += 1;
                },
                else => {},
            }
        }
    }

    fn alternatives(c: *C) Fail!void {
        c.depth += 1;
        defer c.depth -= 1;
        if (c.depth > 200) return c.bad("Too many groups in each other");
        const from = c.here();
        try c.sequence();
        while (c.eat('|')) {
            // split first second … jmp end; second: …
            const n = c.here() - from;
            try c.insert(from, &.{ @intFromEnum(O.split), 2, n + 3 });
            try c.op(.jmp);
            const j = c.here();
            try c.emit(0);
            const second = c.here();
            try c.alternatives1();
            c.out.items[j] = c.here() - j;
            std.debug.assert(second == j + 1);
            return;
        }
    }
    fn alternatives1(c: *C) Fail!void {
        return c.alternatives();
    }
    fn sequence(c: *C) Fail!void {
        const from = c.here();
        while (c.more() and c.peek() != '|' and c.peek() != ')') {
            const at = c.here();
            try c.term();
            if (c.back and at > from) {
                // Read the other way: the last term comes first.
                const s = c.out.slice()[from..];
                std.mem.rotate(u32, s, at - from);
            }
        }
    }

    fn term(c: *C) Fail!void {
        const from = c.here();
        const groups_before = c.groups;
        const u = c.peek();
        var may_repeat = true;
        switch (u) {
            '^' => {
                c.i += 1;
                try c.op(.start);
                may_repeat = false;
            },
            '$' => {
                c.i += 1;
                try c.op(.end);
                may_repeat = false;
            },
            '(' => may_repeat = try c.group(),
            '.' => {
                c.i += 1;
                try c.op(if (c.flags & Flags.s != 0) .all else .any);
            },
            '[' => {
                c.i += 1;
                try c.class();
            },
            '\\' => {
                const n = if (c.i + 1 < c.p.len()) c.p.at(c.i + 1) else return c.bad("\\ at end of pattern");
                if (n == 'b' or n == 'B') {
                    c.i += 2;
                    try c.op(if (n == 'b') .word else .not_word);
                    may_repeat = false;
                } else try c.escape();
            },
            '*', '+', '?' => return c.bad("Nothing to repeat"),
            '{' => {
                if (c.unicode()) return c.bad("Nothing to repeat");
                const at = c.i;
                if (try c.braces() != null) return c.bad("Nothing to repeat");
                c.i = at + 1;
                try c.char('{');
            },
            '}', ']' => {
                if (c.unicode()) return c.bad("Lone quantifier brackets");
                c.i += 1;
                try c.char(u);
            },
            else => {
                const p = if (c.unicode()) c.p.point(c.i) else @TypeOf(c.p.point(0)){ .cp = u, .n = 1 };
                c.i += p.n;
                try c.char(p.cp);
            },
        }
        // How often
        var min: u32 = 1;
        var max: u32 = 1;
        switch (c.peek()) {
            '*' => {
                min = 0;
                max = INF;
                c.i += 1;
            },
            '+' => {
                max = INF;
                c.i += 1;
            },
            '?' => {
                min = 0;
                c.i += 1;
            },
            '{' => {
                const q = try c.braces() orelse {
                    if (c.unicode()) return c.bad("Incomplete quantifier");
                    return;
                };
                min = q[0];
                max = q[1];
            },
            else => return,
        }
        if (!may_repeat) return c.bad("Nothing to repeat");
        if (min > max) return c.bad("numbers out of order in {} quantifier");
        const lazy = c.eat('?');
        const n = c.here() - from;
        const first: O = @enumFromInt(c.out.items[from] & 0xFF);
        const single = !c.back and switch (first) {
            .char => n == 2,
            .any, .all => n == 1,
            .set => n == 2 + c.out.items[from + 1],
            else => false,
        };
        if (single and !lazy) return c.insert(from, &.{ @intFromEnum(O.run), min, max, n });
        if (c.groups > groups_before) {
            // Groups start anew with each round.
            try c.insert(from, &.{ @intFromEnum(O.clear), groups_before * 2, c.groups * 2 });
        }
        const body = c.here() - from;
        if (min == 0 and max == 1) {
            if (lazy) try c.insert(from, &.{ @intFromEnum(O.split), body + 2, 1 }) else try c.insert(from, &.{ @intFromEnum(O.split), 2, body + 1 });
            return;
        }
        const r = c.regs;
        c.regs += 2;
        // zero r; [split]; L: mark r+1; body; moved r+1; count r min max greedy L
        try c.insert(from, &.{ @intFromEnum(O.mark), r + 1 });
        try c.op(.moved);
        try c.emit(r + 1);
        try c.emit(min);
        try c.emit(r);
        try c.op(.count);
        try c.emit(r);
        try c.emit(min);
        try c.emit(max);
        try c.emit(@intFromBool(!lazy));
        const len = c.here() - from;
        try c.emit(len); // back over so many words
        const whole = c.here() - from;
        if (min == 0) {
            if (lazy) try c.insert(from, &.{ @intFromEnum(O.split), whole + 2, 1 }) else try c.insert(from, &.{ @intFromEnum(O.split), 2, whole + 1 });
        }
        try c.insert(from, &.{ @intFromEnum(O.zero), r });
    }
    fn braces(c: *C) Fail!?[2]u32 {
        const at = c.i;
        c.i += 1;
        const a = c.number() orelse {
            c.i = at;
            return null;
        };
        var b = a;
        if (c.eat(',')) b = c.number() orelse INF;
        if (!c.eat('}')) {
            c.i = at;
            return null;
        }
        return .{ a, b };
    }
    fn number(c: *C) ?u32 {
        var x: u64 = 0;
        const at = c.i;
        while (c.more() and c.peek() >= '0' and c.peek() <= '9') : (c.i += 1) x = @min(x * 10 + c.peek() - '0', INF - 1);
        return if (c.i == at) null else @intCast(x);
    }

    fn group(c: *C) Fail!bool {
        c.i += 1;
        if (c.eat('?')) {
            if (c.eat(':')) {
                try c.alternatives();
                if (!c.eat(')')) return c.bad("Unterminated group");
                return true;
            }
            const behind = c.is("<=") or c.is("<!");
            if (behind or c.peek() == '=' or c.peek() == '!') {
                if (behind) c.i += 1;
                const not = c.peek() == '!';
                c.i += 1;
                try c.op(.look);
                try c.emit(@intFromBool(not));
                const l = c.here();
                try c.emit(0);
                const was = c.back;
                c.back = behind;
                try c.alternatives();
                c.back = was;
                try c.op(.look_end);
                c.out.items[l] = c.here() - l;
                if (!c.eat(')')) return c.bad("Unterminated group");
                return !behind and !c.unicode();
            }
            if (!c.eat('<')) {
                // (?i:…) and the like
                const old = c.flags;
                var on = true;
                while (c.more()) {
                    const u = c.peek();
                    c.i += 1;
                    const f: u32 = switch (u) {
                        'i' => Flags.i,
                        'm' => Flags.m,
                        's' => Flags.s,
                        '-' => {
                            on = false;
                            continue;
                        },
                        ':' => break,
                        else => return c.bad("Invalid group"),
                    };
                    if (f == Flags.i) return c.bad("(?i:) is not supported");
                    if (on) c.flags |= f else c.flags &= ~f;
                }
                try c.alternatives();
                c.flags = old;
                if (!c.eat(')')) return c.bad("Unterminated group");
                return true;
            }
            const at = c.i;
            while (c.more() and c.peek() != '>') c.i += 1;
            if (c.i == at or !c.more()) return c.bad("Invalid capture group name");
            const name = c.p.sub(at, c.i);
            c.i += 1;
            _ = try c.names.add(c.a, c.groups);
            _ = try c.names.add(c.a, @intCast(name.len()));
            for (0..name.len()) |k| _ = try c.names.add(c.a, name.at(k));
            c.n_names += 1;
        }
        const g = c.groups;
        c.groups += 1;
        try c.op(.save);
        try c.emit(g * 2 + @intFromBool(c.back));
        try c.alternatives();
        try c.op(.save);
        try c.emit(g * 2 + 1 - @intFromBool(c.back));
        if (!c.eat(')')) return c.bad("Unterminated group");
        return true;
    }

    fn char(c: *C, cp: u32) Fail!void {
        try c.op(.char);
        try c.emit(if (c.flags & Flags.i != 0) fold(cp) else cp);
    }

    fn escape(c: *C) Fail!void {
        c.i += 1;
        const u = c.peek();
        if (u >= '1' and u <= '9') {
            const at = c.i;
            const n = c.number().?;
            if (n < c.total) {
                try c.op(.back);
                return c.emit(n);
            }
            if (c.unicode()) return c.bad("Invalid escape");
            c.i = at;
        }
        if (u == 'k' and (c.has_names or c.unicode())) {
            c.i += 1;
            if (!c.eat('<')) return c.bad("Invalid named reference");
            const at = c.i;
            while (c.more() and c.peek() != '>') c.i += 1;
            if (!c.more()) return c.bad("Invalid named reference");
            const name = c.p.sub(at, c.i);
            c.i += 1;
            const g = c.groupNamed(name) orelse return c.bad("Invalid named capture referenced");
            try c.op(.back);
            return c.emit(g);
        }
        // d D w W s S p P
        const save = c.i;
        const mark = c.out.n;
        try c.op(.set);
        try c.emit(0);
        const l = c.here();
        try c.emit(0); // leaf
        const h = c.here();
        for (0..3) |_| try c.emit(0);
        if (try c.classEscape(h)) {
            c.out.items[l - 1] = c.here() - l;
            return;
        }
        c.out.n = mark;
        c.i = save;
        try c.char(try c.charEscape(false));
    }
    fn groupNamed(c: *C, name: Chars) ?u32 {
        // The group may come later: go through the pattern.
        var i: usize = 0;
        var g: u32 = 0;
        var in_class = false;
        while (i < c.p.len()) : (i += 1) switch (c.p.at(i)) {
            '\\' => i += 1,
            '[' => in_class = true,
            ']' => in_class = false,
            '(' => if (!in_class) {
                if (i + 1 < c.p.len() and c.p.at(i + 1) == '?') {
                    if (i + 3 >= c.p.len() or c.p.at(i + 2) != '<' or c.p.at(i + 3) == '=' or c.p.at(i + 3) == '!') continue;
                    g += 1;
                    const e = i + 3 + name.len();
                    if (e < c.p.len() and c.p.at(e) == '>' and c.p.sub(i + 3, e).eql(name)) return g;
                } else g += 1;
            },
            else => {},
        };
        return null;
    }

    /// The value of an escape that stands for one character.
    fn charEscape(c: *C, in_class: bool) Fail!u32 {
        const p = if (c.unicode()) c.p.point(c.i) else @TypeOf(c.p.point(0)){ .cp = c.peek(), .n = 1 };
        if (!c.more()) return c.bad("\\ at end of pattern");
        c.i += p.n;
        switch (p.cp) {
            't' => return '\t',
            'n' => return '\n',
            'v' => return 11,
            'f' => return 12,
            'r' => return '\r',
            'b' => if (in_class) return 8,
            '0'...'7' => {
                if (p.cp == '0' and !(c.peek() >= '0' and c.peek() <= '9')) return 0;
                if (c.unicode()) return c.bad("Invalid decimal escape");
                var x = p.cp - '0';
                while (c.more() and c.peek() >= '0' and c.peek() <= '7' and x * 8 + c.peek() - '0' < 256) : (c.i += 1) x = x * 8 + c.peek() - '0';
                return x;
            },
            'c' => {
                const l = c.peek() | 0x20;
                if (l >= 'a' and l <= 'z') {
                    c.i += 1;
                    return l & 31;
                }
                if (c.unicode()) return c.bad("Invalid unicode escape");
                c.i -= 1;
                return '\\';
            },
            'x' => {
                if (c.hex(2)) |x| return x;
                if (c.unicode()) return c.bad("Invalid escape");
                return 'x';
            },
            'u' => {
                if (c.unicode() and c.eat('{')) {
                    var x: u32 = 0;
                    var n: usize = 0;
                    while (c.more() and c.peek() != '}') : (n += 1) x = x * 16 + (c.hex(1) orelse return c.bad("Invalid Unicode escape"));
                    if (!c.eat('}') or n == 0 or x > 0x10FFFF) return c.bad("Invalid Unicode escape");
                    return x;
                }
                if (c.hex(4)) |x| {
                    if (c.unicode() and x & 0xFC00 == 0xD800 and c.is("\\u")) {
                        const at = c.i;
                        c.i += 2;
                        if (c.hex(4)) |y| if (y & 0xFC00 == 0xDC00) return 0x10000 + ((x & 0x3FF) << 10 | (y & 0x3FF));
                        c.i = at;
                    }
                    return x;
                }
                if (c.unicode()) return c.bad("Invalid Unicode escape");
                return 'u';
            },
            else => {},
        }
        if (c.unicode() and !(p.cp < 128 and std.mem.indexOfScalar(u8, "^$\\.*+?()[]{}|/-&!#%,:;<=>@`~", @intCast(p.cp)) != null)) return c.bad("Invalid escape");
        return p.cp;
    }
    fn hex(c: *C, n: usize) ?u32 {
        if (c.i + n > c.p.len()) return null;
        var x: u32 = 0;
        for (0..n) |k| {
            const u = c.p.at(c.i + k);
            if (u > 127) return null;
            x = x * 16 + (std.fmt.charToDigit(@intCast(u), 16) catch return null);
        }
        c.i += n;
        return x;
    }

    // A set: kind 0: [inverted, ranges, properties, ranges…, properties…];
    // 1 and 2: [length of the first, first, second], both or the first alone.

    fn range(c: *C, h: u32, a: u32, b: u32) Fail!void {
        // Ranges come before the properties.
        const at = h + 3 + c.out.items[h + 1] * 2;
        try c.insert(at, &.{ a, b });
        c.out.items[h + 1] += 1;
    }
    fn property(c: *C, h: u32, kind: u32, x: u32) Fail!void {
        try c.emit(kind);
        try c.emit(x);
        c.out.items[h + 2] += 1;
    }
    const digits = [_]u32{ '0', '9' };
    const words = [_]u32{ '0', '9', 'A', 'Z', '_', '_', 'a', 'z' };
    const spaces = [_]u32{ 9, 13, 32, 32, 160, 160, 0x1680, 0x1680, 0x2000, 0x200A, 0x2028, 0x2029, 0x202F, 0x202F, 0x205F, 0x205F, 0x3000, 0x3000, 0xFEFF, 0xFEFF };
    /// \d and the like, into the set at h.
    fn classEscape(c: *C, h: u32) Fail!bool {
        const u = c.peek();
        const list: []const u32 = switch (u) {
            'd', 'D' => &digits,
            'w', 'W' => &words,
            's', 'S' => &spaces,
            'p', 'P' => {
                if (!c.unicode()) return false;
                c.i += 1;
                if (!c.eat('{')) return c.bad("Invalid property name");
                var buf: [64]u8 = undefined;
                var n: usize = 0;
                while (c.more() and c.peek() != '}') : (c.i += 1) {
                    if (n == buf.len or c.peek() > 127) return c.bad("Invalid property name");
                    buf[n] = @intCast(c.peek());
                    n += 1;
                }
                if (!c.eat('}')) return c.bad("Invalid property name");
                const q = propertyNamed(buf[0..n]) orelse return c.bad("Invalid property name");
                try c.property(h, q[0] | (if (u == 'P') @as(u32, 0x100) else 0), q[1]);
                return true;
            },
            else => return false,
        };
        c.i += 1;
        if (u >= 'a') {
            var k: usize = 0;
            while (k < list.len) : (k += 2) try c.range(h, list[k], list[k + 1]);
        } else {
            var from: u32 = 0;
            var k: usize = 0;
            while (k < list.len) : (k += 2) {
                if (list[k] > from) try c.range(h, from, list[k] - 1);
                from = list[k + 1] + 1;
            }
            try c.range(h, from, 0x10FFFF);
        }
        return true;
    }
    fn class(c: *C) Fail!void {
        try c.op(.set);
        const l = c.here();
        try c.emit(0);
        try c.setBody();
        c.out.items[l] = c.here() - l - 1;
    }
    /// Behind the "[".
    fn setBody(c: *C) Fail!void {
        const from = c.here();
        try c.emit(0);
        const h = c.here();
        for (0..3) |_| try c.emit(0);
        const inverted = c.eat('^');
        if (inverted) c.out.items[h] = 1;
        const v = c.flags & Flags.v != 0;
        while (true) {
            if (!c.more()) return c.bad("Unterminated character class");
            if (c.eat(']')) return;
            if (v and (c.is("--") or c.is("&&"))) {
                const kind: u32 = if (c.peek() == '-') 2 else 1;
                c.i += 2;
                c.out.items[h] = 0;
                const n = c.here() - from;
                try c.insert(from, &.{ kind, n });
                if (c.eat('[')) try c.setBody() else {
                    try c.emit(0);
                    const q = c.here();
                    for (0..3) |_| try c.emit(0);
                    try c.item(q);
                }
                if (c.is("--") or c.is("&&")) return c.bad("Only one set operation in a class is supported");
                if (!c.eat(']')) return c.bad("Invalid set operation in character class");
                if (inverted) return c.bad("Inverted set operations are not supported");
                return;
            }
            if (v and c.peek() == '[') return c.bad("Classes in classes are only supported behind -- and &&");
            try c.item(h);
        }
    }
    fn item(c: *C, h: u32) Fail!void {
        const a = try c.setChar(h);
        if (c.peek() == '-' and c.i + 1 < c.p.len() and c.p.at(c.i + 1) != ']' and !(c.flags & Flags.v != 0 and c.p.at(c.i + 1) == '-')) {
            c.i += 1;
            const b = try c.setChar(h);
            if (a == null or b == null) {
                if (c.unicode()) return c.bad("Invalid character class");
                if (a) |x| try c.range(h, x, x);
                if (b) |x| try c.range(h, x, x);
                return c.range(h, '-', '-');
            }
            if (a.? > b.?) return c.bad("Range out of order in character class");
            return c.range(h, a.?, b.?);
        }
        if (a) |x| try c.range(h, x, x);
    }
    fn setChar(c: *C, h: u32) Fail!?u32 {
        if (c.eat('\\')) {
            if (try c.classEscape(h)) return null;
            return try c.charEscape(true);
        }
        if (!c.more()) return c.bad("Unterminated character class");
        const p = if (c.unicode()) c.p.point(c.i) else @TypeOf(c.p.point(0)){ .cp = c.peek(), .n = 1 };
        c.i += p.n;
        return p.cp;
    }
};

const categories = [_]struct { n: []const u8, long: []const u8 }{
    .{ .n = "L", .long = "Letter" },         .{ .n = "Lu", .long = "Uppercase_Letter" },      .{ .n = "Ll", .long = "Lowercase_Letter" },
    .{ .n = "Lt", .long = "Titlecase_Letter" }, .{ .n = "Lm", .long = "Modifier_Letter" },    .{ .n = "Lo", .long = "Other_Letter" },
    .{ .n = "M", .long = "Mark" },           .{ .n = "Mn", .long = "Nonspacing_Mark" },       .{ .n = "Mc", .long = "Spacing_Mark" },
    .{ .n = "Me", .long = "Enclosing_Mark" }, .{ .n = "N", .long = "Number" },                .{ .n = "Nd", .long = "Decimal_Number" },
    .{ .n = "Nl", .long = "Letter_Number" }, .{ .n = "No", .long = "Other_Number" },          .{ .n = "P", .long = "Punctuation" },
    .{ .n = "Pc", .long = "Connector_Punctuation" }, .{ .n = "Pd", .long = "Dash_Punctuation" }, .{ .n = "Ps", .long = "Open_Punctuation" },
    .{ .n = "Pe", .long = "Close_Punctuation" }, .{ .n = "Pi", .long = "Initial_Punctuation" }, .{ .n = "Pf", .long = "Final_Punctuation" },
    .{ .n = "Po", .long = "Other_Punctuation" }, .{ .n = "S", .long = "Symbol" },             .{ .n = "Sm", .long = "Math_Symbol" },
    .{ .n = "Sc", .long = "Currency_Symbol" }, .{ .n = "Sk", .long = "Modifier_Symbol" },     .{ .n = "So", .long = "Other_Symbol" },
    .{ .n = "Z", .long = "Separator" },      .{ .n = "Zs", .long = "Space_Separator" },       .{ .n = "Zl", .long = "Line_Separator" },
    .{ .n = "Zp", .long = "Paragraph_Separator" }, .{ .n = "C", .long = "Other" },            .{ .n = "Cc", .long = "Control" },
    .{ .n = "Cf", .long = "Format" },
};
/// Kind (1 category, 2 script, 3 binary) and number.
fn propertyNamed(name: []const u8) ?[2]u32 {
    var key = name;
    var is_script = false;
    if (std.mem.indexOfScalar(u8, name, '=')) |e| {
        key = name[e + 1 ..];
        const k = name[0..e];
        if (std.mem.eql(u8, k, "Script") or std.mem.eql(u8, k, "sc") or std.mem.eql(u8, k, "Script_Extensions") or std.mem.eql(u8, k, "scx")) is_script = true else if (!std.mem.eql(u8, k, "General_Category") and !std.mem.eql(u8, k, "gc")) return null;
    }
    if (is_script) {
        const s = std.meta.stringToEnum(uni.Script, key) orelse return null;
        return .{ 2, @intFromEnum(s) };
    }
    for (categories, 0..) |c, i| if (std.mem.eql(u8, c.n, key) or std.mem.eql(u8, c.long, key)) return .{ 1, @intCast(i) };
    if (std.mem.eql(u8, key, "Any")) return .{ 3, 255 };
    if (std.mem.eql(u8, key, "ASCII")) return .{ 3, 254 };
    var low: [64]u8 = undefined;
    const b = std.meta.stringToEnum(uni.Binary, std.ascii.lowerString(&low, key)) orelse return null;
    return .{ 3, @intFromEnum(b) };
}
fn hasProperty(kind: u32, x: u32, cp: u32) bool {
    const c: u21 = @intCast(cp);
    return switch (kind) {
        1 => blk: {
            var low: [4]u8 = undefined;
            const n = @tagName(uni.generalCategory(c));
            for (n, 0..) |ch, i| low[i] = std.ascii.toLower(ch);
            var want: [4]u8 = undefined;
            const w = std.ascii.lowerString(&want, categories[x].n);
            break :blk std.mem.startsWith(u8, low[0..n.len], w);
        },
        2 => @intFromEnum(uni.enumerated(c, .script)) == x,
        else => if (x == 255) true else if (x == 254) cp < 128 else uni.hasProperty(c, @enumFromInt(x)),
    };
}
fn inSet(s: []const u32, cp: u32, no_case: bool) bool {
    if (s[0] != 0) {
        const a = inSet(s[2..], cp, no_case);
        const b = inSet(s[2 + s[1] ..], cp, no_case);
        return a and (if (s[0] == 1) b else !b);
    }
    const n = s[2];
    const ranges = s[4..][0 .. n * 2];
    const props = s[4 + n * 2 ..][0 .. s[3] * 2];
    const hit = listed(ranges, props, cp) or no_case and blk: {
        const f = fold(cp);
        break :blk listed(ranges, props, f) or listed(ranges, props, lower(f));
    };
    return hit != (s[1] == 1);
}
fn listed(r: []const u32, p: []const u32, cp: u32) bool {
    var i: usize = 0;
    while (i < r.len) : (i += 2) if (cp >= r[i] and cp <= r[i + 1]) return true;
    i = 0;
    while (i < p.len) : (i += 2) if (hasProperty(p[i] & 0xFF, p[i + 1], cp) != (p[i] & 0x100 != 0)) return true;
    return false;
}
fn fold(cp: u32) u32 {
    if (cp < 128) return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
    var b: [uni.longest_case_mapping]u21 = undefined;
    const m = uni.caseMapping(@intCast(cp), .upper, &b);
    return if (m.len == 1 and m[0] >= 128) m[0] else cp;
}
fn lower(cp: u32) u32 {
    if (cp < 128) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    var b: [uni.longest_case_mapping]u21 = undefined;
    const m = uni.caseMapping(@intCast(cp), .lower, &b);
    return if (m.len == 1) m[0] else cp;
}

// The cell of a program: the head, then [words, groups, registers, names],
// the names, the words.
pub fn create(vm: *Vm, source: *val.String, flags: *val.String, proto: *Object) Error!*Object {
    const src = try strings.flat(vm, source);
    const fl = (try strings.flat(vm, flags)).chars();
    var f: u32 = 0;
    for (0..fl.len()) |i| {
        const u = fl.at(i);
        const k = if (u < 128) std.mem.indexOfScalar(u8, Flags.letters, @intCast(u)) else null;
        const bit = @as(u32, 1) << @intCast(k orelse 31);
        if (k == null or f & bit != 0 or (bit | f) & (Flags.u | Flags.v) == Flags.u | Flags.v) {
            var b: [40]u8 = undefined;
            return vm.throw(.SyntaxError, "Invalid flags supplied to RegExp constructor '{s}'", .{strings.toUtf8(fl, &b)});
        }
        f |= bit;
    }
    const mark = vm.scratch.used;
    defer vm.scratch.used = mark;
    var c = Compiler{ .vm = vm, .a = &vm.scratch, .p = src.chars(), .flags = f, .source = src };
    c.countGroups();
    c.regs = c.total * 2;
    build(&c) catch |e| return switch (e) {
        error.OutOfMemory => vm.outOfMemory(),
        else => |x| x,
    };
    const n = 4 + c.names.n + c.out.n;
    const cell = try vm.alloc(.raw, 8 + 4 * @as(usize, n));
    const w: [*]u32 = @ptrFromInt(@intFromPtr(cell) + 8);
    w[0] = c.out.n;
    w[1] = c.total;
    w[2] = c.regs;
    w[3] = c.names.n;
    @memcpy(w[4..][0..c.names.n], c.names.slice());
    @memcpy(w[4 + c.names.n ..][0..c.out.n], c.out.slice());
    const o = try vm.newOf(.regexp, proto);
    o.d = .{ .regexp = .{ .source = src, .program = cell, .flags = f, ._ = 0 } };
    try object.add(vm, o, Value.str(vm.a.lastIndex), Value.int(0), .{ .enumerable = false, .configurable = false });
    return o;
}
fn build(c: *Compiler) Compiler.Fail!void {
    try c.op(.save);
    try c.emit(0);
    try c.alternatives();
    if (c.more()) return c.bad(if (c.peek() == ')') "Unmatched ')'" else "Unexpected character");
    try c.op(.save);
    try c.emit(1);
    try c.op(.match);
}

pub const Program = struct {
    words: []const u32,
    groups: u32,
    regs: u32,
    names: []const u32,
};
pub fn program(o: *Object) Program {
    const w: [*]const u32 = @ptrFromInt(@intFromPtr(o.d.regexp.program.?) + 8);
    return .{ .names = w[4..][0..w[3]], .words = w[4 + w[3] ..][0..w[0]], .groups = w[1], .regs = w[2] };
}

// ── The matcher ─────────────────────────────────────────────────────────────

const none = 0xFFFF_FFFF;
/// kind 0: go on at a with place b; 1: register a was b; 2: a run that may
/// give back: a the program behind it, b its place, c the least place.
const Back = struct { kind: u32, a: u32, b: u32, c: u32 = 0 };

const Matcher = struct {
    vm: *Vm,
    p: []const u32,
    s: Chars,
    flags: u32,
    r: []u32,
    st: heap.List(Back) = .{},

    const M = @This();
    fn push(m: *M, b: Back) Error!void {
        if (m.st.n > 8 << 20) return m.vm.throw(.RangeError, "The regular expression needs too much memory", .{});
        _ = m.st.add(&m.vm.scratch, b) catch return m.vm.outOfMemory();
    }
    fn set(m: *M, r: u32, v: u32) Error!void {
        if (m.r[r] == v) return;
        try m.push(.{ .kind = 1, .a = r, .b = m.r[r] });
        m.r[r] = v;
    }
    fn unicode(m: *const M) bool {
        return m.flags & (Flags.u | Flags.v) != 0;
    }
    fn after(m: *const M, i: u32) struct { cp: u32, n: u8 } {
        if (m.unicode()) {
            const p = m.s.point(i);
            return .{ .cp = p.cp, .n = p.n };
        }
        return .{ .cp = m.s.at(i), .n = 1 };
    }
    fn before(m: *const M, i: u32) struct { cp: u32, n: u8 } {
        const u = m.s.at(i - 1);
        if (m.unicode() and i > 1 and u & 0xFC00 == 0xDC00 and m.s.at(i - 2) & 0xFC00 == 0xD800) return .{ .cp = m.s.point(i - 2).cp, .n = 2 };
        return .{ .cp = u, .n = 1 };
    }
    fn isWord(m: *const M, i: u32) bool {
        if (i >= m.s.len()) return false;
        const u = m.s.at(i);
        return u < 128 and (std.ascii.isAlphanumeric(@intCast(u)) or u == '_');
    }
    /// Whether the character fits the one-character instruction at pc.
    inline fn fits(m: *const M, pc: u32, cp: u32) bool {
        return switch (@as(O, @enumFromInt(m.p[pc] & 0xFF))) {
            .char => cp == m.p[pc + 1] or m.flags & Flags.i != 0 and fold(cp) == m.p[pc + 1],
            .any => !(cp == '\n' or cp == '\r' or cp == 0x2028 or cp == 0x2029),
            .all => true,
            else => inSet(m.p[pc + 2 ..], cp, m.flags & Flags.i != 0),
        };
    }
    fn lineEnd(u: u16) bool {
        return u == '\n' or u == '\r' or u == 0x2028 or u == 0x2029;
    }

    fn run(m: *M, pc0: u32, at0: u32) Error!?u32 {
        var pc = pc0;
        var i = at0;
        const floor = m.st.n;
        const n: u32 = @intCast(m.s.len());
        const p = m.p;
        while (true) {
            const w = p[pc];
            const ok = switch (@as(O, @enumFromInt(w & 0xFF))) {
                .match, .look_end => return i,
                .char, .any, .all, .set => |o| blk: {
                    const size: u32 = switch (o) {
                        .char => 2,
                        .set => 2 + p[pc + 1],
                        else => 1,
                    };
                    if (w & back_bit != 0) {
                        if (i == 0) break :blk false;
                        const c = m.before(i);
                        if (!m.fits(pc, c.cp)) break :blk false;
                        i -= c.n;
                    } else {
                        if (i >= n) break :blk false;
                        const c = m.after(i);
                        if (!m.fits(pc, c.cp)) break :blk false;
                        i += c.n;
                    }
                    pc += size;
                    break :blk true;
                },
                .run => blk: {
                    const min = p[pc + 1];
                    const max = p[pc + 2];
                    const body = pc + 4;
                    var k: u32 = 0;
                    var least = i;
                    while (k < max and i < n) {
                        const c = m.after(i);
                        if (!m.fits(body, c.cp)) break;
                        i += c.n;
                        k += 1;
                        if (k == min) least = i;
                    }
                    if (k < min) break :blk false;
                    pc = body + p[pc + 3];
                    if (i > least) try m.push(.{ .kind = 2, .a = pc, .b = i, .c = least });
                    break :blk true;
                },
                .split => blk: {
                    try m.push(.{ .kind = 0, .a = pc + 2 + p[pc + 2], .b = i });
                    pc = pc + 1 + p[pc + 1];
                    break :blk true;
                },
                .jmp => blk: {
                    pc = pc + 1 + p[pc + 1];
                    break :blk true;
                },
                .save, .mark => blk: {
                    try m.set(p[pc + 1], i);
                    pc += 2;
                    break :blk true;
                },
                .zero => blk: {
                    try m.set(p[pc + 1], 0);
                    pc += 2;
                    break :blk true;
                },
                .clear => blk: {
                    for (p[pc + 1]..p[pc + 2]) |r| try m.set(@intCast(r), none);
                    pc += 3;
                    break :blk true;
                },
                .moved => blk: {
                    // A round that read nothing counts only up to the least number.
                    if (m.r[p[pc + 1]] == i and m.r[p[pc + 3]] >= p[pc + 2]) break :blk false;
                    pc += 4;
                    break :blk true;
                },
                .count => blk: {
                    m.vm.ticks -= 1;
                    if (m.vm.ticks < 0) try m.vm.tick();
                    const r = p[pc + 1];
                    const k = m.r[r] +| 1;
                    try m.set(r, k);
                    const body = pc + 5 - p[pc + 5];
                    const on = pc + 6;
                    if (k < p[pc + 2]) pc = body else if (k >= p[pc + 3]) pc = on else if (p[pc + 4] == 1) {
                        try m.push(.{ .kind = 0, .a = on, .b = i });
                        pc = body;
                    } else {
                        try m.push(.{ .kind = 0, .a = body, .b = i });
                        pc = on;
                    }
                    break :blk true;
                },
                .start => blk: {
                    pc += 1;
                    break :blk i == 0 or m.flags & Flags.m != 0 and lineEnd(m.s.at(i - 1));
                },
                .end => blk: {
                    pc += 1;
                    break :blk i == n or m.flags & Flags.m != 0 and lineEnd(m.s.at(i));
                },
                .word, .not_word => |o| blk: {
                    pc += 1;
                    const at = (i > 0 and m.isWord(i - 1)) != m.isWord(i);
                    break :blk at == (o == .word);
                },
                .back => blk: {
                    const a = m.r[p[pc + 1] * 2];
                    const b = m.r[p[pc + 1] * 2 + 1];
                    pc += 2;
                    if (a == none or b == none) break :blk true;
                    const len = b - a;
                    const at = if (w & back_bit != 0) (if (i >= len) i - len else break :blk false) else i;
                    if (at + len > n) break :blk false;
                    for (0..len) |k| {
                        const x = m.s.at(a + k);
                        const y = m.s.at(at + k);
                        if (x != y and !(m.flags & Flags.i != 0 and fold(x) == fold(y))) break :blk false;
                    }
                    i = if (w & back_bit != 0) at else at + len;
                    break :blk true;
                },
                .look => blk: {
                    const base = m.st.n;
                    const hit = try m.run(pc + 3, i) != null;
                    if (hit and p[pc + 1] == 0) {
                        // Its groups stay; other ways through it do not.
                        var k = base;
                        for (m.st.items[base..m.st.n]) |b| if (b.kind == 1) {
                            m.st.items[k] = b;
                            k += 1;
                        };
                        m.st.n = k;
                    } else m.undo(base);
                    const good = hit == (p[pc + 1] == 0);
                    pc = pc + 2 + p[pc + 2];
                    break :blk good;
                },
                _ => unreachable,
            };
            if (ok) continue;
            m.vm.ticks -= 1;
            if (m.vm.ticks < 0) try m.vm.tick();
            while (true) {
                if (m.st.n == floor) return null;
                const b = &m.st.items[m.st.n - 1];
                switch (b.kind) {
                    0 => {
                        pc = b.a;
                        i = b.b;
                        m.st.n -= 1;
                        break;
                    },
                    1 => {
                        m.r[b.a] = b.b;
                        m.st.n -= 1;
                    },
                    else => {
                        pc = b.a;
                        b.b -= m.before(b.b).n;
                        i = b.b;
                        if (b.b <= b.c) m.st.n -= 1;
                        break;
                    },
                }
            }
        }
    }
    fn undo(m: *M, base: u32) void {
        while (m.st.n > base) {
            m.st.n -= 1;
            const b = m.st.items[m.st.n];
            if (b.kind == 1) m.r[b.a] = b.b;
        }
    }
};

/// Places of the groups: start and end, or `none`. They lie in the scratch
/// memory; the caller puts `vm.scratch.used` back.
pub fn find(vm: *Vm, o: *Object, s: Chars, from: usize, sticky: bool) Error!?[]const u32 {
    const p = program(o);
    const regs = vm.scratch.alloc(u32, p.regs + 1) catch return vm.outOfMemory();
    var m = Matcher{ .vm = vm, .p = p.words, .s = s, .flags = o.d.regexp.flags, .r = regs };
    // A pattern that starts with a plain character needs a look only there.
    const first: ?u16 = if (p.words[2] == @intFromEnum(O.char) and p.words[3] < 0x10000 and o.d.regexp.flags & (Flags.i | Flags.u | Flags.v) == 0) @intCast(p.words[3]) else null;
    var i = from;
    while (i <= s.len()) {
        if (first) |c| if (!sticky) {
            while (i < s.len() and s.at(i) != c) i += 1;
            if (i == s.len()) return null;
        };
        @memset(regs, none);
        m.st.n = 0;
        if (try m.run(0, @intCast(i)) != null) return regs[0 .. p.groups * 2];
        if (sticky) return null;
        i += if (m.unicode() and i < s.len()) s.point(i).n else 1;
        vm.ticks -= 1;
        if (vm.ticks < 0) try vm.tick();
    }
    return null;
}

// ── What scripts see ────────────────────────────────────────────────────────

fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else Value.undef;
}
fn of(vm: *Vm, this: Value) Error!*Object {
    return this.as(.regexp) orelse vm.throw(.TypeError, "Receiver is not a RegExp", .{});
}
fn lastIndex(vm: *Vm, o: *Object) Error!usize {
    const v = try object.get(vm, o, Value.str(vm.a.lastIndex), Value.obj(o));
    const n = try vm.toInteger(v);
    return if (n <= 0) 0 else @intFromFloat(@min(n, 4e9));
}
pub fn setLast(vm: *Vm, o: *Object, n: usize) Error!void {
    try object.put(vm, o, Value.str(vm.a.lastIndex), Value.count(n), Value.obj(o), true);
}
fn piece(vm: *Vm, s: *val.String, a: u32, b: u32) Error!Value {
    if (a == none or b == none) return Value.undef;
    return Value.str(try strings.sub(vm, s, a, b));
}
/// { name: … } over the named groups.
fn named(vm: *Vm, o: *Object, m: []const u32, s: *val.String, places: bool) Error!Value {
    const names = program(o).names;
    if (names.len == 0) return Value.undef;
    const g = try vm.bare(null);
    var i: usize = 0;
    while (i < names.len) {
        const k = names[i];
        const n = names[i + 1];
        var b = strings.Builder{ .vm = vm };
        for (names[i + 2 ..][0..n]) |u| try b.unit(@intCast(u));
        const key = try strings.key(vm, try b.done());
        if (m[k * 2] != none or object.find(g, key) == null)
            try object.set(vm, g, key, if (places) try pairOf(vm, m[k * 2], m[k * 2 + 1]) else try piece(vm, s, m[k * 2], m[k * 2 + 1]), .{});
        i += 2 + n;
    }
    return Value.obj(g);
}
fn pairOf(vm: *Vm, a: u32, b: u32) Error!Value {
    if (a == none) return Value.undef;
    return Value.obj(try vm.arrayOf(&.{ Value.count(a), Value.count(b) }));
}
pub fn result(vm: *Vm, o: *Object, m: []const u32, s: *val.String) Error!Value {
    const a = try vm.newArray(m.len / 2);
    var i: usize = 0;
    while (i < m.len) : (i += 2) try object.append(vm, a, try piece(vm, s, m[i], m[i + 1]));
    try object.add(vm, a, Value.str(vm.a.index), Value.count(m[0]), .{});
    try object.add(vm, a, Value.str(vm.a.input), Value.str(s), .{});
    try object.add(vm, a, Value.str(vm.a.groups), try named(vm, o, m, s, false), .{});
    if (o.d.regexp.flags & Flags.d != 0) {
        const x = try vm.newArray(m.len / 2);
        i = 0;
        while (i < m.len) : (i += 2) try object.append(vm, x, try pairOf(vm, m[i], m[i + 1]));
        try object.add(vm, x, Value.str(vm.a.groups), try named(vm, o, m, s, true), .{});
        try object.add(vm, a, Value.str(vm.a.indices), Value.obj(x), .{});
    }
    return Value.obj(a);
}
/// The next match as exec() finds it, with lastIndex kept.
pub fn step(vm: *Vm, o: *Object, s: *val.String) Error!?[]const u32 {
    const f = o.d.regexp.flags;
    const moving = f & (Flags.g | Flags.y) != 0;
    const from = if (moving) try lastIndex(vm, o) else 0;
    if (from > s.len) {
        try setLast(vm, o, 0);
        return null;
    }
    const m = try find(vm, o, s.chars(), from, f & Flags.y != 0) orelse {
        if (moving) try setLast(vm, o, 0);
        return null;
    };
    if (moving) try setLast(vm, o, m[1]);
    return m;
}
/// Behind an empty match the search goes on one character later.
pub fn past(o: *Object, s: *val.String, m: []const u32) usize {
    if (m[1] > m[0]) return m[1];
    if (m[1] >= s.len) return m[1] + 1;
    return m[1] + if (o.d.regexp.flags & (Flags.u | Flags.v) != 0) s.chars().point(m[1]).n else 1;
}
fn exec(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    const s = try vm.text(arg(args, 0));
    const mark = vm.scratch.used;
    defer vm.scratch.used = mark;
    return result(vm, o, try step(vm, o, s) orelse return Value.nil, s);
}
fn testIt(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = this.as(.regexp) orelse return Value.boolean(!(try vm.invoke(this, "exec", args)).isNil());
    const s = try vm.text(arg(args, 0));
    const mark = vm.scratch.used;
    defer vm.scratch.used = mark;
    return Value.boolean(try step(vm, o, s) != null);
}
fn newRegexp(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = vm.nt;
    const src = arg(args, 0);
    const fl = arg(args, 1);
    const old = src.as(.regexp);
    if (nt.isUndef() and old != null and fl.isUndef()) return src;
    const proto = try vm.protoFor(nt, vm.proto.regexp);
    const p = if (old) |o| o.d.regexp.source else if (src.isUndef()) vm.empty else try vm.text(src);
    const f = if (!fl.isUndef()) try vm.text(fl) else if (old) |o| try flagText(vm, o) else vm.empty;
    return Value.obj(try create(vm, p, f, proto));
}
fn flagText(vm: *Vm, o: *Object) Error!*val.String {
    var b: [8]u8 = undefined;
    var n: usize = 0;
    for (Flags.letters, 0..) |c, i| if (o.d.regexp.flags >> @intCast(i) & 1 == 1) {
        b[n] = c;
        n += 1;
    };
    return strings.latin(vm, b[0..n]);
}
fn getFlags(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.str(try flagText(vm, try of(vm, this)));
}
fn getFlag(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const magic = vm.callee.d.native.magic;
    if (this.isObject() and this.asObj() == vm.proto.regexp) return Value.undef;
    return Value.boolean((try of(vm, this)).d.regexp.flags & magic != 0);
}
fn getSource(vm: *Vm, this: Value, _: []const Value) Error!Value {
    if (this.isObject() and this.asObj() == vm.proto.regexp) return vm.str("(?:)");
    const c = (try of(vm, this)).d.regexp.source.chars();
    if (c.len() == 0) return vm.str("(?:)");
    var b = strings.Builder{ .vm = vm };
    var i: usize = 0;
    var in_class = false;
    while (i < c.len()) : (i += 1) {
        const u = c.at(i);
        switch (u) {
            '\\' => {
                try b.unit(u);
                i += 1;
                if (i < c.len()) try b.unit(c.at(i));
                continue;
            },
            '[' => in_class = true,
            ']' => in_class = false,
            '/' => if (!in_class) try b.unit('\\'),
            '\n' => {
                try b.ascii("\\n");
                continue;
            },
            else => {},
        }
        try b.unit(u);
    }
    return Value.str(try b.done());
}
fn toString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    var b = strings.Builder{ .vm = vm };
    try b.unit('/');
    try b.str(try vm.toString(try vm.getName(this, "source")));
    try b.unit('/');
    try b.str(try vm.toString(try vm.getName(this, "flags")));
    return Value.str(try b.done());
}

pub fn match(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    if (o.d.regexp.flags & Flags.g == 0) return exec(vm, this, args);
    const s = try vm.text(arg(args, 0));
    const mark = vm.scratch.used;
    defer vm.scratch.used = mark;
    const out = try vm.newArray(0);
    try setLast(vm, o, 0);
    var at: usize = 0;
    while (at <= s.len) {
        vm.scratch.used = mark;
        const m = try find(vm, o, s.chars(), at, o.d.regexp.flags & Flags.y != 0) orelse break;
        try object.append(vm, out, try piece(vm, s, m[0], m[1]));
        at = past(o, s, m);
    }
    return if (out.d.array.used == 0) Value.nil else Value.obj(out);
}
fn search(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    const s = try vm.text(arg(args, 0));
    const mark = vm.scratch.used;
    defer vm.scratch.used = mark;
    const m = try find(vm, o, s.chars(), 0, o.d.regexp.flags & Flags.y != 0) orelse return Value.int(-1);
    return Value.count(m[0]);
}
/// $1, $&, $<name> and the rest in the text of a replacement.
pub fn fill(vm: *Vm, b: *strings.Builder, t: Chars, s: *val.String, m: []const u32, groups: Value) Error!void {
    var i: usize = 0;
    while (i < t.len()) {
        const u = t.at(i);
        if (u != '$' or i + 1 >= t.len()) {
            try b.unit(u);
            i += 1;
            continue;
        }
        const n = t.at(i + 1);
        i += 2;
        switch (n) {
            '$' => try b.unit('$'),
            '&' => try b.chars(s.chars().sub(m[0], m[1])),
            '`' => try b.chars(s.chars().sub(0, m[0])),
            '\'' => try b.chars(s.chars().sub(@min(m[1], s.len), s.len)),
            '0'...'9' => {
                var g: usize = n - '0';
                if (i < t.len() and t.at(i) >= '0' and t.at(i) <= '9' and (g * 10 + t.at(i) - '0') * 2 < m.len and g * 10 + t.at(i) - '0' > 0) {
                    g = g * 10 + t.at(i) - '0';
                    i += 1;
                }
                if (g == 0 or g * 2 >= m.len) {
                    try b.unit('$');
                    try b.unit(n);
                } else if (m[g * 2] != none) try b.chars(s.chars().sub(m[g * 2], m[g * 2 + 1]));
            },
            '<' => {
                const e = if (groups.isUndef()) null else t.indexOf(.{ .a = ">" }, i);
                if (e) |x| {
                    const v = try vm.get(groups, try strings.key(vm, try strings.make(vm, t.sub(i, x))));
                    if (!v.isUndef()) try b.str(try vm.toString(v));
                    i = x + 1;
                } else try b.ascii("$<");
            },
            else => {
                try b.unit('$');
                i -= 1;
            },
        }
    }
}
/// What stands for a match: from a function or a text.
pub fn answer(vm: *Vm, b: *strings.Builder, with: Value, s: *val.String, m: []const u32, groups: Value) Error!void {
    if (!with.isCallable()) return fill(vm, b, with.asStr().chars(), s, m, groups);
    const list = try vm.newArray(m.len / 2 + 3);
    var i: usize = 0;
    while (i < m.len) : (i += 2) try object.append(vm, list, try piece(vm, s, m[i], m[i + 1]));
    try object.append(vm, list, Value.count(m[0]));
    try object.append(vm, list, Value.str(s));
    if (!groups.isUndef()) try object.append(vm, list, groups);
    try b.str(try vm.toString(try vm.call(with, Value.undef, object.itemsOf(list))));
}
pub fn replace(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    const s = try vm.text(arg(args, 0));
    const with = if (arg(args, 1).isCallable()) args[1] else Value.str(try vm.text(arg(args, 1)));
    const f = o.d.regexp.flags;
    const all = f & Flags.g != 0;
    if (all) try setLast(vm, o, 0);
    var b = strings.Builder{ .vm = vm };
    var done: usize = 0;
    var at: usize = 0;
    while (at <= s.len) {
        const mark = vm.scratch.used;
        defer vm.scratch.used = mark;
        const m = (if (all) try find(vm, o, s.chars(), at, f & Flags.y != 0) else try step(vm, o, s)) orelse break;
        if (done == 0 and at == 0 and m[0] == 0) {} // (nothing stands before it)
        try b.chars(s.chars().sub(done, m[0]));
        try answer(vm, &b, with, s, m, try named(vm, o, m, s, false));
        done = m[1];
        at = past(o, s, m);
        if (!all) break;
    }
    if (done == 0 and b.n == 0 and at == 0) return Value.str(s);
    try b.chars(s.chars().sub(done, s.len));
    return Value.str(try b.done());
}
pub fn split(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    const s = try vm.text(arg(args, 0));
    const limit: u32 = if (arg(args, 1).isUndef()) none else vm_mod.toU32(try vm.toNumber(args[1]));
    const out = try vm.newArray(0);
    const mark = vm.scratch.used;
    defer vm.scratch.used = mark;
    if (limit == 0) return Value.obj(out);
    if (s.len == 0) {
        if (try find(vm, o, s.chars(), 0, true) == null) try object.append(vm, out, Value.str(s));
        return Value.obj(out);
    }
    var done: usize = 0;
    var at: usize = 0;
    while (at < s.len) {
        vm.scratch.used = mark;
        const m = try find(vm, o, s.chars(), at, false) orelse break;
        if (m[1] == done or m[0] >= s.len) {
            // (an empty match right behind the last one does not split)
            if (m[0] >= s.len) break;
            at = @max(at, m[0]) + 1;
            continue;
        }
        try object.append(vm, out, Value.str(try strings.sub(vm, s, done, m[0])));
        if (out.d.array.used == limit) return Value.obj(out);
        var g: usize = 2;
        while (g < m.len) : (g += 2) {
            try object.append(vm, out, try piece(vm, s, m[g], m[g + 1]));
            if (out.d.array.used == limit) return Value.obj(out);
        }
        done = m[1];
        at = if (m[1] == m[0]) m[1] + 1 else m[1];
    }
    try object.append(vm, out, Value.str(try strings.sub(vm, s, done, s.len)));
    return Value.obj(out);
}
fn matchAll(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    const s = try vm.text(arg(args, 0));
    const list = try vm.newArray(0);
    const mark = vm.scratch.used;
    defer vm.scratch.used = mark;
    var at = try lastIndex(vm, o);
    while (at <= s.len) {
        vm.scratch.used = mark;
        const m = try find(vm, o, s.chars(), at, o.d.regexp.flags & Flags.y != 0) orelse break;
        try object.append(vm, list, try result(vm, o, m, s));
        at = past(o, s, m);
        if (o.d.regexp.flags & Flags.g == 0) break;
    }
    return Value.obj(try @import("iterate.sig").new(vm, Value.obj(list), .values));
}
fn escapeText(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const s = (try vm.text(arg(args, 0))).chars();
    var b = strings.Builder{ .vm = vm };
    for (0..s.len()) |i| {
        const u = s.at(i);
        if (u < 128 and std.mem.indexOfScalar(u8, "^$\\.*+?()[]{}|/", @intCast(u)) != null) try b.unit('\\');
        try b.unit(u);
    }
    return Value.str(try b.done());
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.proto.regexp;
    const c = try @import("builtins.sig").constructor(vm, "RegExp", newRegexp, 2, p);
    try vm.method(c, "escape", escapeText, 1);
    try vm.method(p, "exec", exec, 1);
    try vm.method(p, "test", testIt, 1);
    try vm.method(p, "toString", toString, 0);
    try vm.getter(p, try vm.key("flags"), "get flags", getFlags, null);
    try vm.getter(p, try vm.key("source"), "get source", getSource, null);
    for ([_][]const u8{ "hasIndices", "global", "ignoreCase", "multiline", "dotAll", "unicode", "unicodeSets", "sticky" }, 0..) |n, i| {
        const k = try vm.key(n);
        try vm.getter(p, k, n, getFlag, null);
        const pr: *val.Pair = @ptrCast(object.find(p, k).?.v.asCell());
        pr.get.asObj().d.native.magic = @as(u32, 1) << @intCast(i);
    }
    const S = struct { s: *val.Symbol, n: []const u8, f: vm_mod.NativeFn, l: u16 };
    for ([_]S{
        .{ .s = vm.sym.match, .n = "[Symbol.match]", .f = match, .l = 1 },
        .{ .s = vm.sym.matchAll, .n = "[Symbol.matchAll]", .f = matchAll, .l = 1 },
        .{ .s = vm.sym.replace, .n = "[Symbol.replace]", .f = replace, .l = 2 },
        .{ .s = vm.sym.search, .n = "[Symbol.search]", .f = search, .l = 1 },
        .{ .s = vm.sym.split, .n = "[Symbol.split]", .f = split, .l = 2 },
    }) |x| try object.set(vm, p, Value.sym(x.s), Value.obj(try vm.native(x.n, x.f, x.l)), val.PropFlags.hidden);
}
