//! Instructions of MIPS from the table in mips_table.sig: MSA, DSP, compact branches and the rest of
//! release 6, addresses of the user, threads, guests, Octeon. What the letters of a form mean stands in
//! tools/gen_mips_table.py and in `operand`.

const std = @import("std");
const core = @import("core.sig");
const types = @import("types.sig");
const mips = @import("mips.sig");
const table = @import("mips_table.sig");

const Error = types.Error;
const Inst = mips.Inst;

pub fn find(w: []const u8) ?*const table.Row {
    var low: usize = 0;
    var high: usize = table.rows.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const r = &table.rows[middle];
        switch (std.mem.order(u8, r.name, w)) {
            .eq => return r,
            .lt => low = middle + 1,
            .gt => high = middle,
        }
    }
    return null;
}

/// `madd $ac1, $4, $5`: another instruction than `madd $4, $5`.
pub fn withAccumulator(w: []const u8, operands: []const u8) ?*const table.Row {
    if (w.len > 5 or std.mem.indexOf(u8, operands, "$ac") == null) return null;
    var room: [9]u8 = undefined;
    @memcpy(room[0..w.len], w);
    @memcpy(room[w.len..][0..4], " $ac");
    return find(room[0 .. w.len + 4]);
}

/// `$w3`, `$ac1`: what stands behind `prefix`, less than `n`.
pub fn numbered(w: []const u8, prefix: []const u8, n: u32) ?u32 {
    if (!std.mem.startsWith(u8, w, prefix)) return null;
    const v = mips.small(w[prefix.len..]) orelse return null;
    return if (v < n) v else null;
}
const controls = [_][]const u8{ "$msair", "$msacsr", "$msaaccess", "$msasave", "$msamodify", "$msarequest", "$msamap", "$msaunmap" };

fn named(i: *Inst, prefix: []const u8, n: u32) Error!u32 {
    try i.comma();
    const w = i.l.word();
    return numbered(w, prefix, n) orelse return i.a.fail("not a register '{s}': '{s}'", .{ prefix, w });
}
fn control(i: *Inst) Error!u32 {
    try i.comma();
    const w = i.l.word();
    for (controls, 0..) |c, k| if (std.mem.eql(u8, c, w)) return @intCast(k);
    return numbered(w, "$", 8) orelse return i.a.fail("not a control register: '{s}'", .{w});
}
fn close(i: *Inst, c: u8) Error!void {
    if (!i.l.eat(c)) return i.a.fail("missing '{c}'", .{c});
}
/// An address without a symbol: the distance and the register.
fn plain(i: *Inst, bits: u5, unit: u5) Error![2]u32 {
    const a = i.a;
    const m = try i.address();
    const v = try a.eval(m.e);
    const base = m.base orelse return a.fail("a register in parentheses is missing", .{});
    if (!v.isConst()) return a.fail("the distance must be a number", .{});
    const half = @as(i64, 1) << (bits - 1 + unit);
    if (v.off < -half or v.off >= half) return a.fail("the distance {d} is too large", .{v.off});
    if (v.off & ((@as(i64, 1) << unit) - 1) != 0) return a.fail("the distance {d} is no multiple of the element", .{v.off});
    return .{ @as(u32, @truncate(@as(u64, @bitCast(v.off >> unit)))) & ((@as(u32, 1) << bits) - 1), base };
}
/// Writes the instruction with a target of `bits` bits, in units of 4 bytes, `back` bytes behind it.
fn near(i: *Inst, bits: u5, kind: core.Fix, back: i32) Error!void {
    const a = i.a;
    const e = try i.expr();
    const v = try a.eval(e);
    if (!v.isConst()) {
        try i.emit(i.word);
        return a.fixup(kind, 4, e, back, 0);
    }
    const half = @as(i64, 1) << (bits + 1);
    if (v.off < -half or v.off >= half or v.off & 3 != 0) return a.fail("this cannot reach {d} bytes", .{v.off});
    return i.emit(i.word | (@as(u32, @truncate(@as(u64, @bitCast(v.off >> 2)))) & ((@as(u32, 1) << bits) - 1)));
}

pub fn instruction(i: *Inst, r: *const table.Row) Error!void {
    const a = i.a;
    const six = i.mode().six;
    if ((r.only & 1 != 0 and !six) or (r.only & 2 != 0 and six)) return a.unsupported("this release of the processor has no '{s}'", .{r.name});
    if (r.only & 4 != 0 and !i.wide()) return a.fail("'{s}' needs a 64-bit processor", .{r.name});
    i.word = r.word;
    var k: usize = 0;
    var first: u32 = 0;
    var lsb: u32 = 0;
    while (k < r.form.len) {
        var c = r.form[k];
        k += 1;
        if (c == '?') {
            if (!i.more()) break;
            c = r.form[k];
            k += 1;
        }
        var n: [2]u5 = .{ 0, 0 };
        var j: usize = 0;
        while (k < r.form.len) : (k += 1) {
            const d = r.form[k];
            if (d == '.') {
                j = 1;
            } else if (d >= '0' and d <= '9') {
                n[j] = n[j] * 10 + @as(u5, @intCast(d - '0'));
            } else break;
        }
        switch (c) {
            'W' => i.word |= try named(i, "$w", 32) << 6,
            'X' => i.word |= try named(i, "$w", 32) << 11,
            'Y' => i.word |= try named(i, "$w", 32) << 16,
            'S' => i.word |= try i.reg() << 21,
            'T' => {
                first = try i.reg();
                i.word |= first << 16;
            },
            'D' => i.word |= try i.reg() << 11,
            'G' => i.word |= try i.reg() << 6,
            'Q' => {
                const x = try i.reg();
                if (x == 0) return a.fail("this needs another register than $0", .{});
                i.word |= (x << 21) | (x << 16);
            },
            'R' => {
                const x = try i.reg();
                if (try i.tryReg()) |again| if (again != x) return a.fail("both registers must be the same", .{});
                i.word |= x << 21;
            },
            'd' => i.word |= try i.freg() << 6,
            't' => i.word |= try i.freg() << 16,
            'a' => i.word |= try named(i, "$ac", 4) << 11,
            'A' => i.word |= try named(i, "$ac", 4) << 21,
            'K' => i.word |= try control(i) << 6,
            'k' => i.word |= try control(i) << 11,
            'e', 'r' => {
                try close(i, '[');
                // No comma in front.
                i.first = true;
                i.word |= (if (c == 'r') try i.reg() else try i.number(0, (@as(i64, 1) << n[0]) - 1)) << 16;
                i.first = false;
                try close(i, ']');
            },
            's', 'u' => {
                if (n[1] == 0) {
                    i.word |= try i.freg() << 11;
                    continue;
                }
                // The last operand; it may be half of an address.
                if (c == 's' and n[1] == 16) return i.low(i.word, try i.expr(), false);
                const end = @as(i64, 1) << n[1];
                const v = if (c == 's') try i.number(-@divExact(end, 2), @divExact(end, 2) - 1) else try i.number(0, end - 1);
                i.word |= (v & @as(u32, @intCast(end - 1))) << n[0];
            },
            'I', 'P' => {
                if (c == 'I') i.word |= try i.reg() << 16 else try i.comma();
                try close(i, '(');
                i.first = true;
                i.word |= try i.reg() << 21;
                i.first = false;
                try close(i, ')');
            },
            'o' => {
                const m = try plain(i, 10, n[0]);
                i.word |= (m[0] << 16) | (m[1] << 11);
            },
            'E' => {
                const m = try plain(i, 9, 0);
                i.word |= (m[0] << 7) | (m[1] << 21);
            },
            'O' => {
                const m = try plain(i, 16, 0);
                i.word |= m[0] | (m[1] << 21);
            },
            'x' => {
                // dextu, dinsu: the field begins in the upper half.
                const upper = r.word & 3 == 2;
                lsb = if (upper) try i.number(32, 63) else try i.number(0, 31);
                i.word |= (lsb & 31) << 6;
            },
            'y' => {
                const insert = r.word & 4 != 0;
                const upper = r.word & 3 == 2;
                const size = if (insert or upper) try i.number(1, 64) else try i.number(33, 64);
                const end = lsb + size;
                if (end > 64 or (insert and !upper and end < 33)) return a.fail("a field of {d} bits cannot begin at bit {d} here", .{ size, lsb });
                i.word |= (if (insert) end - 33 else (size - 1) & 31) << 11;
            },
            'z' => if (std.mem.startsWith(u8, r.name, "crc32")) {
                if (try i.reg() != first) return a.fail("the first and the third register must be the same", .{});
            } else {
                try close(i, '[');
                i.first = true;
                _ = try i.number(0, 0);
                i.first = false;
                try close(i, ']');
            },
            '%' => {
                const x = try i.reg();
                i.word |= if (try i.tryReg()) |y| (x << 11) | (y << 21) else x << 21;
            },
            'n' => {
                try i.emit(i.word);
                return i.slot();
            },
            'B' => return i.target(i.word),
            'b' => {
                if (try pair(i, r)) |w| i.word = w else return a.fail("'{s}' cannot have these registers in this order", .{r.name});
                return near(i, 16, .m_pc16, -4);
            },
            'c' => {
                if (i.word & (31 << 21) == 0) return a.fail("this needs another register than $0", .{});
                return near(i, 21, .m_pc21, -4);
            },
            'l' => {
                if (n[0] == 19) return near(i, 19, .m_pc19, 0);
                const v = try i.number(-(1 << 20), (1 << 20) - 1);
                if (v & 7 != 0) return a.fail("the distance must be a multiple of 8", .{});
                i.word |= (v >> 3) & 0x3ffff;
            },
            else => return a.fail("this instruction is not supported", .{}),
        }
    }
    return i.emit(i.word);
}

/// Compact branches share their numbers: which registers they have says which one it is.
fn pair(i: *Inst, r: *const table.Row) Error!?u32 {
    const s = (i.word >> 21) & 31;
    const t = (i.word >> 16) & 31;
    if (t == 0 and r.form[0] == 'T') return null;
    if (r.form[0] != 'S') return i.word;
    const turned = (i.word & ~@as(u32, 0x03ff_0000)) | (t << 21) | (s << 16);
    const name = r.name;
    if (std.mem.eql(u8, name, "beqc") or std.mem.eql(u8, name, "bnec")) {
        if (s == t or s == 0 or t == 0) return null;
        return if (s < t) i.word else turned;
    }
    if (std.mem.eql(u8, name, "bovc") or std.mem.eql(u8, name, "bnvc")) return if (s >= t) i.word else turned;
    return if (s == t or s == 0 or t == 0) null else i.word;
}

test "the table is sorted" {
    for (table.rows[1..], table.rows[0 .. table.rows.len - 1]) |*r, *before| try std.testing.expect(std.mem.lessThan(u8, before.name, r.name));
}
