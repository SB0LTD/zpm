//! Instructions of PowerPC from the table in powerpc_table.sig: AltiVec, VSX, the matrix unit, those with
//! a prefix, decimal numbers, and what is for the system. What the letters of a form mean stands in
//! tools/gen_powerpc_table.py and in `operand`.

const std = @import("std");
const core = @import("core.sig");
const types = @import("types.sig");
const powerpc = @import("powerpc.sig");
const table = @import("powerpc_table.sig");

const Error = types.Error;
const Inst = powerpc.Inst;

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

fn pairName(w: []const u8) ?u32 {
    return powerpc.numbered(w, "vsp", 64) orelse powerpc.scalar(w);
}
fn accumulator(w: []const u8) ?u32 {
    return powerpc.numbered(w, "acc", 8);
}

/// A register of 64: 5 bits at `at`, the highest at `top`.
fn wide(i: *Inst, at: u5, top: u5) Error!u32 {
    const n = try i.named(powerpc.scalar, 63, "vector register");
    return ((n & 31) << at) | ((n >> 5) << top);
}
fn pair(i: *Inst, at: u5, top: u5) Error!u32 {
    const n = try i.named(pairName, 63, "pair of vector registers");
    if (n & 1 != 0) return i.a.fail("a pair begins with an even register", .{});
    return ((n & 31) << at) | ((n >> 5) << top);
}
fn evenFloat(i: *Inst, at: u5) Error!u32 {
    const n = try i.named(powerpc.float, 31, "floating-point register");
    if (n & 1 != 0) return i.a.fail("a pair begins with an even register", .{});
    return n << at;
}

/// The two parts of a number of 34 bits.
fn long(i: *Inst, v: i64) Error!u32 {
    if (v < -(1 << 33) or v >= (1 << 33)) return i.a.fail("{d} does not fit in 34 bits", .{v});
    const u: u64 = @bitCast(v);
    i.prefix |= @truncate((u >> 16) & 0x3ffff);
    return @truncate(u & 0xffff);
}
const relative = 1 << 20;

/// 8(3), 0   x@pcrel(0), 1   and for pla without the last number.
fn longAddress(i: *Inst, says: bool) Error!u32 {
    const a = i.a;
    const l = i.l;
    const e = try powerpc.suffix(a, l, try a.expr(l));
    const v = try a.eval(e);
    var base: ?u32 = null;
    if (l.eat('(')) {
        base = try i.named(powerpc.general, 31, "register");
        if (!l.eat(')')) return a.fail("missing ')'", .{});
    }
    const near = v.mod == .p_pcrel or v.mod == .p_got_pcrel;
    var from_here = near or base == null;
    if (says and l.eat(',')) {
        const how = try i.number(0, 1);
        if (near and how == 0) return a.fail("this address is relative to the instruction", .{});
        from_here = how == 1;
    }
    if (from_here) {
        if ((base orelse 0) != 0) return a.fail("an address relative to the instruction has no register", .{});
        i.prefix |= relative;
    }
    const bits = (base orelse 0) << 16;
    if (v.isConst()) return bits | try long(i, v.off);
    if (!near) return a.unsupported("an address of 34 bits needs @pcrel or @got@pcrel", .{});
    i.fix = .{ .kind = .p_r34, .e = e };
    return bits;
}

fn digits(form: []const u8, k: *usize) u32 {
    var n: u32 = 0;
    while (k.* < form.len and form[k.*] >= '0' and form[k.*] <= '9') : (k.* += 1) n = 10 * n + (form[k.*] - '0');
    return n;
}

pub fn instruction(i: *Inst, r: *const table.Row) Error!void {
    i.word = @truncate(r.word);
    i.prefix = @truncate(r.word >> 32);
    var k: usize = 0;
    while (k < r.form.len) {
        var c = r.form[k];
        k += 1;
        if (c == '?') {
            if (!i.more()) return;
            c = r.form[k];
            k += 1;
        }
        const n = digits(r.form, &k);
        var bits: u5 = 0;
        if (k < r.form.len and r.form[k] == '.') {
            k += 1;
            bits = @intCast(digits(r.form, &k));
        }
        if (c == 'o' and !i.more()) return;
        try i.comma();
        if (bits != 0) {
            const end = @as(i64, 1) << bits;
            const half = @divExact(end, 2);
            const v = (if (c == 's') try i.number(-half, half - 1) else try i.number(0, end - 1)) & @as(u32, @intCast(end - 1));
            if (n < 32) i.word |= v << @intCast(n) else i.prefix |= v << @intCast(n - 32);
            continue;
        }
        // First the operand: it sets bits of the word too.
        const x = try operand(i, c, n);
        i.word |= x;
    }
}

fn operand(i: *Inst, c: u8, n: u32) Error!u32 {
    const a = i.a;
    switch (c) {
        'D' => return try i.named(powerpc.general, 31, "register") << 21,
        'A' => return try i.named(powerpc.general, 31, "register") << 16,
        'B' => return try i.named(powerpc.general, 31, "register") << 11,
        'C' => return try i.named(powerpc.general, 31, "register") << 6,
        'd' => return try i.named(powerpc.float, 31, "floating-point register") << 21,
        'a' => return try i.named(powerpc.float, 31, "floating-point register") << 16,
        'b' => return try i.named(powerpc.float, 31, "floating-point register") << 11,
        'c' => {
            if (n == 0) return try i.named(powerpc.float, 31, "floating-point register") << 6;
            const v = try i.number(0, 127);
            return ((v & 31) << 16) | (((v >> 5) & 1) << 2) | (v & 64);
        },
        'E' => return evenFloat(i, 21),
        'F' => return evenFloat(i, 16),
        'H' => return evenFloat(i, 11),
        'v' => return try i.named(powerpc.vector, 31, "vector register") << 21,
        'w' => return try i.named(powerpc.vector, 31, "vector register") << 16,
        'x' => return try i.named(powerpc.vector, 31, "vector register") << 11,
        'y' => return try i.named(powerpc.vector, 31, "vector register") << 6,
        'j' => return (try i.named(powerpc.vector, 31, "vector register")) * ((1 << 16) | (1 << 11)),
        'X' => return wide(i, 21, 0),
        'Y' => return wide(i, 16, 2),
        'W' => return wide(i, 11, 1),
        'Z' => return wide(i, 6, 3),
        'S' => return wide(i, 21, 16),
        'T' => return wide(i, 21, 3),
        't' => return wide(i, 21, 26),
        'V' => {
            const v = try i.named(powerpc.scalar, 63, "vector register");
            return ((v & 31) * ((1 << 16) | (1 << 11))) | ((v >> 5) * 6);
        },
        'P' => return pair(i, 21, 21),
        'Q' => return pair(i, 16, 2),
        'G' => return try i.named(accumulator, 7, "accumulator") << 23,
        'R' => return try i.named(powerpc.conditions, 7, "field of conditions") << 23,
        'r' => return try i.named(powerpc.conditions, 7, "field of conditions") << 18,
        'q' => return try i.condition() << 16,
        // The doubleword of a register, twice.
        'I' => return (try i.number(0, 1)) * (3 << 8),
        'z' => {
            const v = try i.number(0, 63);
            return ((v & 31) << 11) | ((v >> 5) << 1);
        },
        'k', 'K' => {
            const v = (if (c == 'k') try i.number(-0x8000, 0x7fff) else try i.number(0, 0xffff)) & 0xffff;
            return ((v >> 6) << 6) | (((v >> 1) & 31) << 16) | (v & 1);
        },
        'O' => {
            const v = try i.number(0, 1023);
            return ((v & 31) << 16) | ((v >> 5) << 11);
        },
        'i' => {
            const v = try i.number(-0x8000_0000, 0xffff_ffff);
            i.prefix |= v >> 16;
            return v & 0xffff;
        },
        'm' => {
            // The address alone first, to see whether its lower bits are free.
            const before = i.word;
            i.word = 0;
            try i.address(.p_ds16);
            const v = i.word;
            i.word = before;
            if (i.fix == null and v & (n - 1) != 0) return a.fail("the distance must be a multiple of {d}", .{n});
            return v;
        },
        'h' => {
            const v = try i.number(-512, -8);
            if (v & 7 != 0) return a.fail("the distance must be a multiple of 8", .{});
            if (!i.l.eat('(')) return a.fail("a register in parentheses is missing", .{});
            const base = try i.named(powerpc.general, 31, "register");
            if (!i.l.eat(')')) return a.fail("missing ')'", .{});
            return (((v >> 3) & 31) << 21) | ((v >> 8) & 1) | (base << 16);
        },
        'M' => return longAddress(i, true),
        'L' => return longAddress(i, false),
        'N', 'n' => {
            const v = try a.absolute(i.l);
            return long(i, if (c == 'n') 0 -% v else v);
        },
        'o' => {
            if (try i.number(0, 1) == 0) return 0;
            if ((i.word >> 16) & 31 != 0) return a.fail("an address relative to the instruction has no register", .{});
            i.prefix |= relative;
            return 0;
        },
        else => return a.fail("this instruction is not supported", .{}),
    }
}

test "the table is sorted" {
    for (table.rows[1..], table.rows[0 .. table.rows.len - 1]) |*r, *before| try std.testing.expect(std.mem.lessThan(u8, before.name, r.name));
}
