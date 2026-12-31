//! SVE, SVE2 and SME of ARM64, and what else stands in the table of arm64_sve_table.sig (copying of
//! memory, compare and jump, atomics with two registers, ...).
//!
//! An instruction there is its assembly, part after part, with the places of the operands in the word.
//! `instruction` tries the forms of a name one after another. The forms of SME2 for several registers
//! and the array are not there.

const std = @import("std");
const core = @import("core.sig");
const types = @import("types.sig");
const arm64 = @import("arm64.sig");
const table = @import("arm64_sve_table.sig");

const eql = std.mem.eql;
const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;

/// The first row of a name.
fn find(name: []const u8) ?usize {
    var low: usize = 0;
    var high: usize = table.rows.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (std.mem.lessThan(u8, table.rows[middle].name, name)) low = middle + 1 else high = middle;
    }
    return if (low < table.rows.len and eql(u8, table.rows[low].name, name)) low else null;
}

/// Whether the table has a form for this text; then its word is written. `name` is in small letters.
pub fn instruction(a: *Asm, name: []const u8, l: *Lex) Error!bool {
    var k = find(name) orelse return false;
    const start = l.i;
    while (k < table.rows.len and eql(u8, table.rows[k].name, name)) : (k += 1) {
        const r = &table.rows[k];
        l.i = start;
        var m: Match = .{ .a = a, .l = l, .w = r.word };
        if (!try m.all(table.forms[r.form]) or !l.done()) continue;
        try a.word32(m.w);
        if (m.target) |e| try a.fixup(.a_b9, 4, e, 0, 0);
        return true;
    }
    l.i = start;
    return false;
}

const letters = "bhsdq";

const Match = struct {
    a: *Asm,
    l: *Lex,
    w: u32,
    /// The bits that an operand has set. A second operand with the same bits must be equal.
    set: u32 = 0,
    /// The size of the elements, 0 for b to 4 for q, when it is known.
    t: ?u3 = null,
    /// Whether a register that goes by that size was an x.
    wide: ?bool = null,
    target: ?u32 = null,

    fn put(m: *Match, at: u32, bits: u32, v: u32) bool {
        const place: u5 = @intCast(at);
        const mask = ((@as(u32, 1) << @intCast(bits)) - 1) << place;
        const x = (v << place) & mask;
        const before = m.set & mask;
        if ((m.w ^ x) & before != 0) return false;
        m.w |= x;
        m.set |= mask;
        return true;
    }
    fn at5(m: *const Match, at: u32) u32 {
        return (m.w >> @intCast(at)) & 31;
    }
    /// What stands behind the point of a register is what `s` asks for: nothing (0), a size, or T, w, N
    /// and Q, which are the size of the elements, twice it, its half and its quarter.
    fn size(m: *Match, s: u8, text: []const u8) bool {
        if (s == 0) return text.len == 0;
        if (text.len != 1) return false;
        const is: i32 = @intCast(std.mem.indexOfScalar(u8, letters, std.ascii.toLower(text[0])) orelse return false);
        const less: i32 = switch (s) {
            'T' => 0,
            'w' => 1,
            'N' => -1,
            'Q' => -2,
            else => return letters[@intCast(is)] == s,
        };
        const t = is - less;
        if (t < 0 or t > 4) return false;
        if (m.t) |known| return known == t;
        m.t = @intCast(t);
        return true;
    }
    /// `z12.s` in two parts, when the word begins with `lead` and a number below `end` follows.
    fn numbered(w: []const u8, lead: []const u8, end: u32) ?struct { u32, []const u8 } {
        if (!std.ascii.startsWithIgnoreCase(w, lead)) return null;
        const dot = std.mem.indexOfScalar(u8, w, '.') orelse w.len;
        const n = decimal(w[lead.len..dot]) orelse return null;
        if (n >= end) return null;
        return .{ n, if (dot < w.len) w[dot + 1 ..] else "" };
    }
    fn decimal(s: []const u8) ?u32 {
        if (s.len == 0 or s.len > 2 or (s.len == 2 and s[0] == '0')) return null;
        var n: u32 = 0;
        for (s) |c| {
            if (c < '0' or c > '9') return null;
            n = 10 * n + (c - '0');
        }
        return n;
    }
    fn number(m: *Match) Error!?i64 {
        _ = m.l.eat('#');
        switch (m.l.peek()) {
            '0'...'9', '-', '+', '(', '~', '\'' => {},
            else => return null,
        }
        if (arm64.floatText(m.l) != null) return null;
        return try m.a.absolute(m.l);
    }
    fn float(m: *Match) Error!?f64 {
        _ = m.l.eat('#');
        if (arm64.floatText(m.l)) |t| {
            m.l.i += t.len;
            return std.fmt.parseFloat(f64, t) catch null;
        }
        return if (try m.number()) |n| @floatFromInt(n) else null;
    }
    /// A number that an element holds, with its sign or without: with it.
    fn signedNumber(m: *Match, t: u3) Error!?i64 {
        const v = try m.number() orelse return null;
        if (t >= 3) return v;
        const bits: u6 = @as(u6, 8) << t;
        const end = @as(i64, 1) << bits;
        if (v < -@divExact(end, 2) or v >= end) return null;
        return if (v >= @divExact(end, 2)) v - end else v;
    }

    fn all(m: *Match, form: []const table.Item) Error!bool {
        for (form) |*it| if (!try m.item(it)) return false;
        if (m.wide) |x| return m.t != null and x == (m.t.? >= 3);
        return true;
    }

    fn item(m: *Match, it: *const table.Item) Error!bool {
        const at: u32 = it[1];
        const s = it[2];
        const arg: u32 = it[3];
        const l = m.l;
        switch (it[0]) {
            .sign => return l.eat(it[3]),
            .word => return l.eatWord(table.words[arg]),
            .z => {
                const r = numbered(l.word(), "z", @as(u32, 1) << @intCast(arg & 7)) orelse return false;
                if (!m.size(s, r[1]) or !m.put(at, arg & 7, r[0])) return false;
                return (arg >> 3) == 0 or m.put(arg >> 3, 5, r[0]);
            },
            .p, .pn => {
                const bits = arg & 7;
                const counts = it[0] == .pn;
                const first: u32 = if (counts and bits == 3) 8 else 0;
                const r = numbered(l.word(), if (counts) "pn" else "p", first + (@as(u32, 1) << @intCast(bits))) orelse return false;
                if (r[0] < first or !m.size(s, r[1]) or !m.put(at, bits, r[0] - first)) return false;
                return switch (arg >> 3) {
                    1 => l.eat('/') and l.eatWord("z"),
                    2 => l.eat('/') and l.eatWord("m"),
                    else => true,
                };
            },
            .x, .w, .r, .xs, .xn, .rs => {
                const o = arm64.register(m.a, l.word()) orelse return false;
                if (o.kind != .reg or (o.class != .x and o.class != .w)) return false;
                const x = o.class == .x;
                switch (it[0]) {
                    .w => if (x) return false,
                    .r, .rs => {
                        if (m.wide) |before| if (before != x) return false;
                        m.wide = x;
                    },
                    else => if (!x) return false,
                }
                if (o.num == 31) switch (it[0]) {
                    .xn => return false,
                    .xs, .rs => if (!o.sp) return false,
                    else => if (o.sp) return false,
                };
                return m.put(at, 5, o.num);
            },
            .v => {
                const w = l.word();
                if (w.len < 2) return false;
                const n = decimal(w[1..]) orelse return false;
                return n < 32 and m.size(s, w[0..1]) and m.put(at, 5, n);
            },
            .neon => {
                const r = numbered(l.word(), "v", 32) orelse return false;
                for ([_][]const u8{ "16b", "8h", "4s", "2d" }) |x| {
                    if (std.ascii.eqlIgnoreCase(r[1], x)) return m.size(s, x[x.len - 1 ..]) and m.put(at, 5, r[0]);
                }
                return false;
            },
            .lane => {
                const r = numbered(l.word(), "v", 32) orelse return false;
                return std.ascii.eqlIgnoreCase(r[1], "d") and m.put(at, 5, r[0]);
            },
            .list, .p_list, .far_list => return m.list(it),
            .imm => {
                const n = &table.numbers[arg];
                const v = try m.number() orelse return false;
                if (v < n.low or v > n.high or @rem(v, n.scale) != 0) return false;
                const part = @divExact(v, n.scale);
                const x: u32 = @bitCast(@as(i32, @intCast(if (n.minus) n.bias - part else n.bias + part)));
                var left: u32 = 0;
                for (n.parts) |p| left += p[1];
                for (n.parts) |p| {
                    left -= p[1];
                    if (!m.put(p[0], p[1], x >> @intCast(left))) return false;
                }
                return true;
            },
            .is => {
                const v = try m.number() orelse return false;
                return v == arg;
            },
            .copy => return m.put(arg, if (arg == 10) 4 else 5, m.at5(at) & 15),
            .even => return m.at5(at) & 1 == 0,
            .next => {
                const o = arm64.register(m.a, l.word()) orelse return false;
                return o.kind == .reg and o.class == .x and !o.sp and o.num == m.at5(at) + 1;
            },
            .distinct => {
                const d = m.at5(0);
                const n = m.at5(5);
                const x = m.at5(16);
                if (d == n) return false;
                // 31 is no register here, but may stand for "none" or the value 0.
                return x == 31 or (x != d and x != n);
            },
            .size => {
                const t = m.t orelse return false;
                if ((arg >> @intCast(t)) & 1 == 0) return false;
                return at >= 32 or m.put(at, 2, @as(u32, t) - (arg >> 5));
            },
            .right, .left => {
                const e = @as(i64, 8) << (m.t orelse return false);
                const v = try m.number() orelse return false;
                const right = it[0] == .right;
                if (v < @intFromBool(right) or v > e - @intFromBool(!right)) return false;
                const x: u32 = @intCast(if (right) 2 * e - v else e + v);
                return m.put(22, 2, x >> 5) and m.put(at + 3, 2, x >> 3) and m.put(at, 3, x);
            },
            .element => {
                const t = m.t orelse return false;
                const v = try m.number() orelse return false;
                const bits: u32 = if (at == 22) 7 else 5;
                if (bits < @as(u32, t) + 1) return false;
                if (v < 0 or (v >> @intCast(bits - 1 - t)) != 0) return false;
                const x = (@as(u32, @intCast(v)) << (@as(u5, t) + 1)) | (@as(u32, 1) << t);
                return m.put(16, 5, x) and (at != 22 or m.put(22, 2, x >> 5));
            },
            .pattern => {
                if (l.peek() == '#') {
                    const v = try m.number() orelse return false;
                    return v >= 0 and v < 32 and m.put(at, 5, @intCast(v));
                }
                const w = l.word();
                for (patterns) |p| if (std.ascii.eqlIgnoreCase(w, p[0])) return m.put(at, 5, p[1]);
                return false;
            },
            .prefetch => {
                if (l.peek() == '#') {
                    const v = try m.number() orelse return false;
                    return v >= 0 and v < 16 and m.put(at, 4, @intCast(v));
                }
                var b: [9]u8 = undefined;
                const text = l.word();
                if (text.len != b.len) return false;
                _ = std.ascii.lowerString(&b, text);
                const w: []const u8 = &b;
                const store: u32 = if (eql(u8, w[0..3], "pld")) 0 else if (eql(u8, w[0..3], "pst")) 1 else return false;
                const stream: u32 = if (eql(u8, w[5..], "keep")) 0 else if (eql(u8, w[5..], "strm")) 1 else return false;
                if (w[3] != 'l' or w[4] < '1' or w[4] > '3') return false;
                return m.put(at, 4, (store << 3) | (@as(u32, w[4] - '1') << 1) | stream);
            },
            .extend => {
                const w = l.word();
                const sign = std.ascii.eqlIgnoreCase(w, "sxtw");
                return (sign or std.ascii.eqlIgnoreCase(w, "uxtw")) and m.put(at, 1, @intFromBool(sign));
            },
            .mask, .unmask => {
                const t = m.t orelse return false;
                const v = try m.signedNumber(t) orelse return false;
                var x: u64 = @bitCast(v);
                if (it[0] == .unmask) x = ~x;
                var bits: u32 = @as(u32, 8) << t;
                if (bits < 64) x &= (@as(u64, 1) << @intCast(bits)) - 1;
                while (bits < 64) : (bits *= 2) x |= x << @intCast(bits);
                const word = arm64.bitmask(x, true) orelse return false;
                return m.put(at, 13, word >> 10);
            },
            .signed, .unsigned => {
                const t = m.t orelse return false;
                const sign = it[0] == .signed;
                const low: i64 = if (sign) -128 else 0;
                const high: i64 = if (sign) 127 else 255;
                var v = (if (sign) try m.signedNumber(t) else try m.number()) orelse return false;
                var up = false;
                if (l.eat(',')) {
                    if (!l.eatWord("lsl")) return false;
                    const by = try m.number() orelse return false;
                    if (by != 0 and by != 8) return false;
                    up = by == 8;
                } else if ((v < low or v > high) and v & 255 == 0) {
                    v = v >> 8;
                    up = true;
                }
                if (v < low or v > high or (up and t == 0)) return false;
                return m.put(at, 8, @truncate(@as(u64, @bitCast(v)))) and m.put(13, 1, @intFromBool(up));
            },
            .float => {
                const v = try m.float() orelse return false;
                return m.put(at, 8, arm64.floatImm(v) orelse return false);
            },
            .zero => {
                const v = try m.float() orelse return false;
                return v == 0 and !std.math.signbit(v);
            },
            .half, .two, .one => {
                const v = try m.float() orelse return false;
                const low: f64 = if (it[0] == .one) 0 else 0.5;
                const high: f64 = if (it[0] == .two) 2 else 1;
                if ((v != low and v != high) or std.math.signbit(v)) return false;
                return m.put(at, 1, @intFromBool(v == high));
            },
            .turn, .quarter => {
                const v = try m.number() orelse return false;
                if (v < 0 or v > 270 or @rem(v, 90) != 0) return false;
                const k: u32 = @intCast(@divExact(v, 90));
                if (it[0] == .turn) return m.put(at, 2, k);
                return k & 1 == 1 and m.put(at, 1, k >> 1);
            },
            .select => {
                const o = arm64.register(m.a, l.word()) orelse return false;
                return o.kind == .reg and o.class == .w and o.num >= arg and o.num < arg + 4 and m.put(at, 2, o.num - arg);
            },
            .tile, .slice => {
                const w = l.word();
                const dot = std.mem.indexOfScalar(u8, w, '.') orelse return false;
                if (dot < 3 or !std.ascii.startsWithIgnoreCase(w, "za")) return false;
                var end = dot;
                if (it[0] == .slice) {
                    end -= 1;
                    const down = std.ascii.toLower(w[end]) == 'v';
                    if ((!down and std.ascii.toLower(w[end]) != 'h') or !m.put(15, 1, @intFromBool(down))) return false;
                }
                const n = decimal(w[2..end]) orelse return false;
                return (n >> @intCast(arg)) == 0 and m.size(s, w[dot + 1 ..]) and (arg == 0 or m.put(at, arg, n));
            },
            .tiles => {
                var set: u32 = 0;
                while (l.peek() != '}') {
                    const w = l.word();
                    if (std.ascii.eqlIgnoreCase(w, "za")) {
                        set = 255;
                    } else {
                        const r = numbered(w, "za", 8) orelse return false;
                        if (r[1].len != 1) return false;
                        const k: u5 = @intCast(std.mem.indexOfScalar(u8, "bhsd", std.ascii.toLower(r[1][0])) orelse return false);
                        if ((r[0] >> k) != 0) return false;
                        const one = ([4]u32{ 0xff, 0x55, 0x11, 1 })[k];
                        set |= one << @intCast(r[0]);
                    }
                    if (!l.eat(',')) break;
                }
                return m.put(at, 8, set);
            },
            .label => {
                if (l.eat('#')) {
                    const v = try m.a.absolute(l);
                    if (v & 3 != 0 or v < -1024 or v >= 1024) return m.a.fail("the target is too far away", .{});
                    return m.put(at, 9, @truncate(@as(u64, @bitCast(v >> 2))));
                }
                m.target = try m.a.expr(l);
                return true;
            },
        }
    }

    /// {z0.s, z1.s} or {z0.s - z3.s}; one register may stand without the braces.
    fn list(m: *Match, it: *const table.Item) Error!bool {
        const l = m.l;
        const at: u32 = it[1];
        const count: u32 = it[3] & 7;
        const p = it[0] == .p_list;
        const end: u32 = if (p) 16 else 32;
        const far = it[0] == .far_list;
        const step: u32 = if (far) 16 / count else 1;
        const lead: []const u8 = if (p) "p" else "z";
        const braces = l.eat('{');
        if (!braces and count > 1) return false;
        const first = numbered(l.word(), lead, end) orelse return false;
        if (!m.size(it[2], first[1])) return false;
        if (count > 1 and l.eat('-')) {
            if (far) return false;
            const last = numbered(l.word(), lead, end) orelse return false;
            if (last[0] != (first[0] + count - 1) % end or !eql(u8, last[1], first[1])) return false;
        } else for (1..count) |k| {
            if (!l.eat(',')) return false;
            const next = numbered(l.word(), lead, end) orelse return false;
            if (next[0] != (first[0] + step * @as(u32, @intCast(k))) % end or !eql(u8, next[1], first[1])) return false;
        }
        if (braces and !l.eat('}')) return false;
        if (far) {
            const low = first[0] & 15;
            return low < step and m.put(at, std.math.log2_int(u32, step), low) and m.put(at + 4, 1, first[0] >> 4);
        }
        // With fewer bits only every second or fourth register can be the first.
        const bits: u32 = it[3] >> 3;
        const unit = end >> @intCast(bits);
        return first[0] % unit == 0 and m.put(at, bits, first[0] / unit);
    }
};

const patterns = [_]struct { []const u8, u5 }{
    .{ "all", 31 }, .{ "pow2", 0 }, .{ "vl1", 1 },   .{ "vl2", 2 },   .{ "vl3", 3 },    .{ "vl4", 4 },    .{ "vl5", 5 },   .{ "vl6", 6 },   .{ "vl7", 7 },
    .{ "vl8", 8 },  .{ "vl16", 9 }, .{ "vl32", 10 }, .{ "vl64", 11 }, .{ "vl128", 12 }, .{ "vl256", 13 }, .{ "mul4", 29 }, .{ "mul3", 30 },
};

test "the table is sorted" {
    for (table.rows[1..], table.rows[0 .. table.rows.len - 1]) |*r, *before| try std.testing.expect(!std.mem.lessThan(u8, r.name, before.name));
}
