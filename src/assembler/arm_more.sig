//! Instructions of 32-bit ARM from the table in arm_table.sig: MVE with its blocks of conditions, loops,
//! choices and long shifts of ARMv8.1-M, and what ARMv8-A got after its first version. arm.sig asks here
//! first; a name can stand there or in arm_simd.sig too, with other operands. What the letters of a form
//! mean stands in tools/gen_arm_table.py and in `Match.operand`.

const std = @import("std");
const core = @import("core.sig");
const types = @import("types.sig");
const arm = @import("arm.sig");
const table = @import("arm_table.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const none = types.none;
const eql = std.mem.eql;

/// The rows of a name, or nothing.
pub fn find(w: []const u8) []const table.Row {
    var low: usize = 0;
    var high: usize = table.rows.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (std.mem.lessThan(u8, table.rows[middle].name, w)) low = middle + 1 else high = middle;
    }
    var end = low;
    while (end < table.rows.len and eql(u8, table.rows[end].name, w)) end += 1;
    return table.rows[low..end];
}

/// `vpst`, `vptte`: whether each instruction after the first has the condition or its opposite.
fn blockOf(head: []const u8) ?[]const u8 {
    if (head.len < 4 or !std.mem.startsWith(u8, head, "vp")) return null;
    const rest = if (std.mem.startsWith(u8, head, "vpst")) head[4..] else if (head[2] == 't' and head[3] != 'r') head[3..] else return null;
    if (rest.len > 3) return null;
    for (rest) |c| if (c != 't' and c != 'e') return null;
    return rest;
}

/// The name without the `t` or `e` it has in a block of vpst or vpt; null when it began one itself.
pub fn begin(a: *Asm, w: []const u8, l: *Lex, room: *[40]u8) Error!?[]const u8 {
    const s = &a.arm;
    if (!s.thumb) return w;
    const dot = std.mem.indexOfScalar(u8, w, '.') orelse w.len;
    if (s.vpt_left != 0) {
        const want: u8 = if ((s.vpt >> @as(u5, @intCast(s.vpt_left - 1))) & 1 != 0) 'e' else 't';
        if (dot < 2 or w[0] != 'v' or w[dot - 1] != want) return a.fail("'{s}' in a block of vpt needs the ending '{c}'", .{ w, want });
        s.vpt_left -= 1;
        @memcpy(room[0 .. dot - 1], w[0 .. dot - 1]);
        @memcpy(room[dot - 1 ..][0 .. w.len - dot], w[dot..]);
        return room[0 .. w.len - 1];
    }
    // vpt itself, with no more than its first instruction.
    const rest = if (eql(u8, w[0..dot], "vpt")) "" else blockOf(w[0..dot]) orelse return w;
    if (s.it_left != 0) return a.fail("'{s}' inside of an it block", .{w});
    // A bit for each further instruction: whether it differs from the one before; and one behind them.
    var mask: u32 = 0;
    var before: u8 = 't';
    var all: u3 = 0;
    for (rest, 0..) |c, k| {
        if (c != before) mask |= @as(u32, 8) >> @intCast(k);
        before = c;
        all = (all << 1) | @intFromBool(c == 'e');
    }
    mask |= @as(u32, 8) >> @intCast(rest.len);
    const bits = ((mask >> 3) << 22) | ((mask & 7) << 13);
    var word: u32 = 0xfe31_0f4d;
    if (w[2] == 't') {
        // The comparison with a mask.
        @memcpy(room[0..4], "vcmp");
        @memcpy(room[4..][0 .. w.len - dot], w[dot..]);
        const start = l.i;
        word = for (find(room[0 .. 4 + w.len - dot])) |*r| {
            l.i = start;
            if (r.form[0] == 'S') continue;
            if (try match(a, l, r)) |m| break m.word;
        } else return a.fail("'{s}' does not exist with these operands", .{w});
    } else if (dot != w.len or !l.done()) return a.fail("'{s}' has no operands", .{w});
    try write(a, w, word | bits);
    s.vpt = all;
    s.vpt_left = @intCast(rest.len + 1);
    return null;
}

fn write(a: *Asm, w: []const u8, word: u32) Error!void {
    if (!a.arm.thumb) return a.word32(word);
    if (word < 0x1_0000) return a.int(word, 2);
    var i: arm.Inst = .{ .a = a, .l = undefined, .thumb = true, .name = w };
    return i.t32(word);
}

/// Whether it was one of these.
pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    const s = &a.arm;
    var cc: u32 = 14;
    var room: [40]u8 = undefined;
    var list = find(w);
    if (list.len == 0) {
        // With a condition in front of the type.
        const dot = std.mem.indexOfScalar(u8, w, '.') orelse w.len;
        if (dot < 4) return false;
        cc = arm.condition(w[dot - 2 .. dot]) orelse return false;
        @memcpy(room[0 .. dot - 2], w[0 .. dot - 2]);
        @memcpy(room[dot - 2 ..][0 .. w.len - dot], w[dot..]);
        list = find(room[0 .. w.len - 2]);
    }
    const start = l.i;
    for (list) |*r| {
        if (r.sets & (if (s.thumb) @as(u8, 1) else 2) == 0 or (cc != 14 and r.sets & 4 == 0)) continue;
        l.i = start;
        const m = try match(a, l, r) orelse continue;
        var word = m.word;
        if (!s.thumb) {
            if (r.sets & 4 != 0) word = (word & 0x0fff_ffff) | (cc << 28);
        } else if (s.it_left != 0) {
            const want = s.it[s.it_at];
            s.it_at += 1;
            s.it_left -= 1;
            if (r.sets & 4 == 0) return a.fail("'{s}' inside of an it block", .{w});
            if (cc != want) return a.fail("'{s}' has another condition than its it block", .{w});
        } else if (cc != 14) {
            if (s.thumb1) return a.fail("this processor has no '{s}'", .{w});
            try a.int(0xbf08 | (cc << 4), 2);
        }
        try write(a, w, word);
        if (m.label != none) try a.fixup(.t_loop, 4, m.label, -4, @intFromBool(m.back));
        return true;
    }
    l.i = start;
    return false;
}

fn match(a: *Asm, l: *Lex, r: *const table.Row) Error!?Match {
    var m: Match = .{ .a = a, .l = l, .word = r.word, .name = r.name };
    const form = r.form;
    var first = true;
    while (m.at < form.len) {
        const c = form[m.at];
        m.at += 1;
        var n: [2]u32 = .{ 0, 0 };
        var j: usize = 0;
        if (c != '\'') while (m.at < form.len) : (m.at += 1) {
            const d = form[m.at];
            if (d == '.') {
                j = 1;
            } else if (d >= '0' and d <= '9') {
                n[j] = n[j] * 10 + (d - '0');
            } else break;
        };
        switch (c) {
            'x', '!', 'N', 'M', '~' => {},
            else => {
                if (!first and !l.eat(',')) return null;
                first = false;
            },
        }
        if (!try m.operand(form, c, n[0], n[1])) return null;
    }
    return if (l.done()) m else null;
}

/// The bits of a register with elements: which register and which element.
fn lane(k: u32, v: u32, e: u32) ?u32 {
    return switch (k) {
        0 => if (e == 0) (v & 15) | ((v >> 4) << 5) else null,
        1, 4, 8 => if (v < 16 and e < 2) v | (e << 5) else null,
        5, 7, 9 => if (v < 8 and e < 4) v | ((e & 1) << 3) | ((e >> 1) << 5) else null,
        6 => if (v < 16 and e < 2) (v >> 1) | ((v & 1) << 5) | (e << 3) else null,
        else => null,
    };
}

const Address = struct {
    base: u32,
    /// The base is a vector.
    vector: bool,
    imm: u32 = 0,
    minus: bool = false,
    index: ?u32 = null,
    shift: u32 = 0,
    /// The offset is added before the access; the base changes.
    pre: bool = true,
    back: bool = false,
};

const Match = struct {
    a: *Asm,
    l: *Lex,
    word: u32,
    name: []const u8,
    at: usize = 0,
    /// The registers read, for those that stand twice.
    vector: ?u32 = null,
    general: [2]u32 = .{ 0, 0 },
    count: usize = 0,
    element: u32 = 0,
    label: u32 = none,
    back: bool = false,

    fn number(m: *Match, min: i64, max: i64) Error!?u32 {
        const v = try m.signedNumber() orelse return null;
        return if (v < min or v > max) null else @intCast(v);
    }
    fn signedNumber(m: *Match) Error!?i64 {
        const l = m.l;
        const c = l.peek();
        if (c == '#') {
            while (l.eat('#')) {}
        } else if ((c < '0' or c > '9') and c != '-' and c != '(') return null;
        return try m.a.absolute(l);
    }
    fn float(m: *Match) Error!?f64 {
        const c = m.l.peek();
        if (c != '#' and c != '-' and (c < '0' or c > '9')) return null;
        var i: arm.Inst = .{ .a = m.a, .l = m.l, .thumb = m.a.arm.thumb, .name = m.name };
        return try i.floatNumber();
    }
    fn register(m: *Match, kind: arm.RegKind) ?u32 {
        const r = arm.register(m.a, m.l.word()) orelse return null;
        return if (r.kind == kind) r.n else null;
    }
    fn low(m: *Match) ?u32 {
        const n = m.register(.r) orelse return null;
        if (n == 15) return null;
        if (m.count < 2) m.general[m.count] = n;
        m.count += 1;
        return n;
    }
    fn orZero(m: *Match) ?u32 {
        const save = m.l.i;
        if (m.l.eatWord("zr")) return 15;
        m.l.i = save;
        const n = m.low() orelse return null;
        return if (n == 13) null else n;
    }
    fn index(m: *Match, max: u32) Error!?u32 {
        if (!m.l.eat('[')) return null;
        const e = try m.number(0, max) orelse return null;
        return if (m.l.eat(']')) e else null;
    }

    fn condition(m: *Match) ?u32 {
        var b: [2]u8 = undefined;
        const w = m.l.word();
        if (w.len != 2) return null;
        _ = std.ascii.lowerString(&b, w);
        return arm.condition(&b);
    }

    fn address(m: *Match, post: bool) Error!?Address {
        const l = m.l;
        if (!l.eat('[')) return null;
        const r = arm.register(m.a, l.word()) orelse return null;
        if (r.kind != .q and r.kind != .r) return null;
        var x: Address = .{ .base = r.n, .vector = r.kind == .q };
        if (l.eat(']')) {
            if (post and l.eat(',')) {
                x.pre = false;
                x.back = true;
                return if (try m.offset(&x)) x else null;
            }
            x.back = l.eat('!');
            return x;
        }
        if (!l.eat(',')) return null;
        const save = l.i;
        if (arm.register(m.a, l.word())) |q| {
            if (q.kind != .q) return null;
            x.index = q.n;
            if (l.eat(',')) {
                if (!l.eatWord("uxtw")) return null;
                x.shift = try m.number(0, 3) orelse return null;
            }
        } else {
            l.i = save;
            if (!try m.offset(&x)) return null;
        }
        if (!l.eat(']')) return null;
        x.back = l.eat('!');
        return x;
    }
    fn offset(m: *Match, x: *Address) Error!bool {
        while (m.l.eat('#')) {}
        const negative = m.l.peek() == '-';
        const v = try m.signedNumber() orelse return false;
        if (v < -4096 or v > 4096) return false;
        x.minus = v < 0 or (v == 0 and negative);
        x.imm = @intCast(@abs(v));
        return true;
    }
    fn bits(x: *const Address) u32 {
        return (@as(u32, @intFromBool(!x.minus)) << 23) | (@as(u32, @intFromBool(x.back)) << 21);
    }

    /// {r0-r3, lr, apsr} or {s0-s3, vpr}.
    fn registers(m: *Match, general: bool) ?u32 {
        const l = m.l;
        if (!l.eat('{')) return null;
        var all: u32 = 0;
        var first: u32 = 0;
        var count: u32 = 0;
        var double = false;
        var last = false;
        while (!last) {
            const save = l.i;
            if (l.eatWord(if (general) "apsr" else "vpr")) {
                if (general) all |= 1 << 15;
                last = true;
                break;
            }
            l.i = save;
            const r = arm.register(m.a, l.word()) orelse return null;
            if (general != (r.kind == .r) or (!general and r.kind != .s and r.kind != .d)) return null;
            const end = if (l.eat('-')) m.register(r.kind) orelse return null else r.n;
            if (end < r.n) return null;
            if (general) {
                for (r.n..end + 1) |k| {
                    if (k == 13 or k == 15) return null;
                    all |= @as(u32, 1) << @intCast(k);
                }
            } else {
                if (count == 0) {
                    first = r.n;
                    double = r.kind == .d;
                } else if (r.n != first + count or double != (r.kind == .d)) return null;
                count = end + 1 - first;
            }
            if (!l.eat(',')) break;
        }
        if (!l.eat('}')) return null;
        if (general) return if (all != 0) all else null;
        if (!last or count == 0) return null;
        return arm.Inst.inD(first, double) | (if (double) 0x100 | (2 * count) else count);
    }

    fn operand(m: *Match, form: []const u8, c: u8, at: u32, n: u32) Error!bool {
        const l = m.l;
        const place: u5 = @intCast(if (c == '=' or c == '}' or c == '{') 0 else at & 31);
        switch (c) {
            'q' => {
                const v = m.register(.q) orelse return false;
                if (v > 7) return false;
                if (place == 13) {
                    if (m.vector) |x| if (x != v) return false;
                    m.vector = v;
                }
                m.word |= v << place;
            },
            'D', 'S', 'Q' => {
                const v = m.register(switch (c) {
                    'D' => .d,
                    'S' => .s,
                    else => .q,
                }) orelse return false;
                if (at == 3 and m.at < form.len and form[m.at] == 'x') {
                    const k = form[m.at + 1] - '0';
                    m.at += 2;
                    const e = try m.index(3) orelse return false;
                    m.word |= lane(k, v, e) orelse return false;
                    return true;
                }
                const double = c != 'S';
                const x = if (c == 'Q') 2 * v else v;
                m.word |= switch (at) {
                    1 => arm.Inst.inD(x, double),
                    2 => arm.Inst.inN(x, double),
                    else => arm.Inst.inM(x, double),
                };
            },
            'x' => {
                // vmov between two general registers and two elements that are 2 apart.
                const e = try m.index(3) orelse return false;
                if (at == 2) {
                    if (e < 2) return false;
                    m.element = e - 2;
                    m.word |= m.element << 4;
                } else if (e != m.element) return false;
            },
            'r', 'n' => m.word |= (m.low() orelse return false) << (if (c == 'n') 3 else place),
            'o' => m.word |= m.register(.r) orelse return false,
            'z' => m.word |= (m.orZero() orelse return false) << place,
            'U' => m.word |= (m.orZero() orelse return false) * ((1 << 16) | 1),
            '#' => {
                // The lowest bit of the condition has another place where a register is compared with.
                m.word = (m.word & ~@as(u32, 1)) | ((m.word & 1) << 5) | (m.orZero() orelse return false);
            },
            'e', 'h' => {
                const v = m.low() orelse return false;
                if ((v & 1 != 0) != (c == 'h') or v == 13) return false;
                m.word |= (v >> 1) << place;
            },
            'u' => m.word |= (try m.number(0, (@as(i64, 1) << @intCast(n)) - 1) orelse return false) << place,
            'b' => m.word |= ((try m.number(1, @as(i64, 1) << @intCast(n)) orelse return false) - 1) << place,
            '*' => m.word |= ((try m.number(1, 32) orelse return false) & 31) << place,
            '=' => return (try m.number(at, at)) != null,
            '}' => m.word |= (at - (try m.number(1, n) orelse return false)) << 16,
            '{' => m.word |= (try m.number(0, n - 1) orelse return false) << 16,
            ']' => {
                const v = try m.number(1, 32) orelse return false;
                m.word |= (((v >> 2) & 7) << 12) | ((v & 3) << 6);
            },
            'K' => {
                const v = try m.number(0, 0xffff) orelse return false;
                m.word |= ((v >> 4) << 8) | (v & 15);
            },
            'V' => {
                const v = arm.floatBits(try m.float() orelse return false) orelse return false;
                m.word |= ((v >> 4) << 16) | (v & 15);
            },
            '&' => {
                const v = try m.float() orelse return false;
                return v == 0 and !std.math.signbit(v);
            },
            'k' => {
                const v = try m.number(1, 8) orelse return false;
                if (!std.math.isPowerOfTwo(v)) return false;
                const x: u32 = @ctz(v);
                m.word |= ((x >> 1) << 7) | (x & 1);
            },
            'w' => {
                const v = try m.number(48, 64) orelse return false;
                if (v != 48 and v != 64) return false;
                m.word |= @as(u32, @intFromBool(v == 48)) << 7;
            },
            'R', 'T', 't' => {
                const v = try m.number(0, 270) orelse return false;
                if (v % 90 != 0) return false;
                const x = v / 90;
                m.word |= switch (c) {
                    'R' => ((x >> 1) << 12) | (x & 1),
                    'T' => x << 23,
                    else => x << 20,
                };
            },
            'c', 'C' => {
                const x = m.condition() orelse return false;
                if (x >= 14) return false;
                m.word |= (x ^ @intFromBool(c == 'C')) << place;
            },
            'Y', 'y', 'W', 'j' => {
                const x = m.condition() orelse return false;
                // eq ne, cs hi, ge lt gt le
                const v: u32 = switch (x) {
                    0 => 0,
                    1 => 0x80,
                    2 => 1,
                    8 => 0x81,
                    10 => 0x1000,
                    11 => 0x1080,
                    12 => 0x1001,
                    13 => 0x1081,
                    else => return false,
                };
                const fits = switch (c) {
                    'Y' => x < 2,
                    'W' => x == 2 or x == 8,
                    'y' => x >= 10,
                    else => x < 2 or x >= 10,
                };
                if (!fits) return false;
                m.word |= v;
            },
            'N', 'M' => return (m.word >> 13) & 7 != (m.word >> (if (c == 'N') @as(u5, 17) else 1)) & 7,
            '~' => return m.general[0] != m.general[1],
            'l' => return (m.register(.r) orelse return false) == 14,
            'B', 'J' => {
                m.back = c == 'J';
                while (l.eat('#')) {}
                if (l.done()) return false;
                const e = try m.a.expr(l);
                const v = try m.a.eval(e);
                if (!v.isConst()) {
                    m.label = e;
                    return true;
                }
                m.word |= loop(v.off, m.back) orelse return false;
            },
            'a', 'A' => {
                const x = try m.address(true) orelse return false;
                if (x.vector or x.index != null or x.base == 15 or (c == 'A' and x.base > 7) or (x.base == 13 and x.back)) return false;
                const v = x.imm >> place;
                if (v << place != x.imm or v > 127) return false;
                m.word |= (x.base << 16) | (@as(u32, @intFromBool(x.pre)) << 24) | bits(&x) | v;
            },
            'v' => {
                const x = try m.address(false) orelse return false;
                const v = x.imm >> place;
                if (!x.vector or x.base > 7 or x.index != null or v << place != x.imm or v > 127) return false;
                m.word |= (x.base << 17) | bits(&x) | v;
            },
            'i' => {
                const x = try m.address(false) orelse return false;
                const q = x.index orelse return false;
                if (x.vector or x.base == 15 or x.back or q > 7 or (x.shift != 0 and x.shift != at)) return false;
                m.word |= (x.base << 16) | (q << 1) | @intFromBool(x.shift != 0);
            },
            'p', 'P' => {
                const x = try m.address(false) orelse return false;
                if (x.vector or x.base == 15 or x.index != null or x.imm != 0 or x.minus or (x.back and c == 'P')) return false;
                m.word |= (x.base << 16) | (@as(u32, @intFromBool(x.back)) << 21);
            },
            'H' => {
                const x = try m.address(false) orelse return false;
                if (x.vector or x.index != null or x.back or x.imm & 1 != 0 or x.imm > 510) return false;
                m.word |= (x.base << 16) | (@as(u32, @intFromBool(!x.minus)) << 23) | (x.imm >> 1);
            },
            'L' => {
                if (!l.eat('{')) return false;
                const v = m.register(.q) orelse return false;
                var next = v;
                while (l.eat(',') or l.eat('-')) {
                    const range = l.s[l.i - 1] == '-';
                    const q = m.register(.q) orelse return false;
                    if (if (range) q <= next else q != next + 1) return false;
                    next = q;
                }
                if (!l.eat('}') or next > 7 or next + 1 - v != at) return false;
                m.word |= v << 13;
            },
            'G' => m.word |= m.registers(true) orelse return false,
            'F' => m.word |= m.registers(false) orelse return false,
            '!' => m.word |= @as(u32, @intFromBool(l.eat('!'))) << 21,
            '\'' => {
                for ([_][]const u8{ "r12", "lr", "sp!", "sp", "csync" }) |x| {
                    if (!std.mem.startsWith(u8, form[m.at..], x)) continue;
                    m.at += x.len;
                    const back = x[x.len - 1] == '!';
                    if (!l.eatWord(if (back) "sp" else x)) return false;
                    return l.eat('!') == back;
                }
                return false;
            },
            else => return false,
        }
        return true;
    }
};

/// The bits of the distance of a loop, forward or back.
pub fn loop(x: i64, back: bool) ?u32 {
    const v = if (back) 0 -% x else x;
    if (v < 0 or v > 4094 or v & 1 != 0) return null;
    const u: u32 = @intCast(v);
    return (((u >> 1) & 1) << 11) | ((u >> 2) << 1);
}

test "the table is sorted" {
    for (table.rows[1..], table.rows[0 .. table.rows.len - 1]) |*r, *before| try std.testing.expect(std.mem.order(u8, before.name, r.name) != .gt);
}
