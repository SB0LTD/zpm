//! Instructions of RISC-V beyond the base: those of riscv_table.sig, the compressed ones (C, Zcb, Zcmp,
//! Zcmt) when they are written as such, and `.insn`. Nothing is made shorter without being asked.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const riscv = @import("riscv.sig");
const table = @import("riscv_table.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Inst = riscv.Inst;
const eql = std.mem.eql;

/// The first form of `name`; the others follow it.
fn find(name: []const u8) ?usize {
    var lo: usize = 0;
    var hi: usize = table.rows.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (std.mem.order(u8, table.rows[mid].name, name) == .lt) lo = mid + 1 else hi = mid;
    }
    return if (lo < table.rows.len and eql(u8, table.rows[lo].name, name)) lo else null;
}

/// The address of a control and status register.
pub fn csr(name: []const u8, wide: bool) ?u32 {
    for (&table.csrs) |*c| if (eql(u8, c.name, name)) return if (c.only32 and wide) null else c.number;
    return null;
}

/// False when there is no such instruction here.
pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (std.mem.startsWith(u8, w, "c.") or std.mem.startsWith(u8, w, "cm.")) return short(a, w, l);
    var k = find(w) orelse return false;
    const width: u8 = if (a.arch() == .riscv64) 64 else 32;
    const start = l.i;
    var failed: ?Error = null;
    while (k < table.rows.len and eql(u8, table.rows[k].name, w)) : (k += 1) {
        const r = &table.rows[k];
        if (r.only != 0 and r.only != width) continue;
        l.i = start;
        one(a, l, r) catch |err| {
            if (err != error.Invalid) return err;
            failed = err;
            continue;
        };
        return true;
    }
    if (failed) |err| return err;
    return a.fail("'{s}' exists for {d} bits only", .{ w, 96 - width });
}

/// v0 to v31
pub fn vector(w: []const u8) ?u32 {
    if (w.len < 2 or w[0] != 'v') return null;
    return riscv.small(w[1..]);
}
fn vreg(i: *Inst) Error!u32 {
    try i.comma();
    const w = i.l.word();
    return vector(w) orelse return i.a.fail("not a vector register: '{s}'", .{w});
}
/// (rs1), also with a 0 before it
fn plainAddress(i: *Inst) Error!u32 {
    const m = try i.address();
    const v = try i.a.eval(m.e);
    if (!v.isConst() or v.off != 0) return i.a.fail("this address has no offset", .{});
    return m.base;
}

/// Reads all operands before anything is written, so that another form can be tried.
fn one(a: *Asm, l: *Lex, r: *const table.Row) Error!void {
    var i: Inst = .{ .a = a, .l = l };
    var w = r.word;
    var offset: ?u32 = null;
    const long = i.is64();
    for (r.form) |c| switch (c) {
        'd' => w |= try i.reg() << 7,
        's' => w |= try i.reg() << 15,
        't' => w |= try i.reg() << 20,
        'r' => w |= try i.reg() << 27,
        'D' => w |= try i.freg() << 7,
        'S' => w |= try i.freg() << 15,
        'T' => w |= try i.freg() << 20,
        'R' => w |= try i.freg() << 27,
        '*' => {
            const n = try i.freg();
            w |= (n << 15) | (n << 20);
        },
        'V' => w |= try vreg(&i) << 7,
        'U' => w |= try vreg(&i) << 20,
        'W' => w |= try vreg(&i) << 15,
        '#' => {
            const n = try vreg(&i);
            w |= (n << 15) | (n << 20);
        },
        '&' => {
            const n = try vreg(&i);
            w |= (n << 7) | (n << 15) | (n << 20);
        },
        'm' => w |= try i.rounding(),
        // Nothing is rounded, but one may be said.
        '0' => if (i.more()) {
            w |= try i.rounding();
        },
        '1' => {
            if (i.more() and try i.rounding() != 1 << 12) return a.fail("only rtz is possible here", .{});
            w |= 1 << 12;
        },
        'v' => if (i.more()) {
            try i.comma();
            const m = l.word();
            if (!eql(u8, m, "v0.t")) return a.fail("not a mask: '{s}'", .{m});
            w &= ~@as(u32, 0x0200_0000);
        },
        'z' => if (try vreg(&i) != 0) return a.fail("the mask is always in v0", .{}),
        'i' => w |= (try i.number(-16, 15) & 31) << 15,
        'u' => w |= try i.number(0, 31) << 15,
        'h' => {
            const n = try i.number(0, 63);
            w |= ((n & 31) << 15) | ((n >> 5) << 26);
        },
        // Less than n is no more than n - 1.
        'I' => w |= ((try i.number(-15, 16) -% 1) & 31) << 15,
        'J' => {
            const n = try i.number(-15, 16);
            if (n == 0) return a.fail("no number is below 0", .{});
            w |= ((n -% 1) & 31) << 15;
        },
        'a' => w |= try plainAddress(&i) << 15,
        'o' => {
            const m = try i.address();
            w |= m.base << 15;
            offset = m.e;
        },
        'p' => {
            const m = try i.address();
            const v = try a.eval(m.e);
            if (!v.isConst() or v.off < -2048 or v.off > 2047 or v.off & 31 != 0) return a.fail("the offset must be a multiple of 32 between -2048 and 2016", .{});
            w |= (m.base << 15) | riscv.twelve(@truncate(@as(u64, @bitCast(v.off))), true);
        },
        'x' => w |= try i.number(0, if (long) 63 else 31) << 20,
        'y' => w |= try i.number(0, 31) << 20,
        'k' => w |= try i.number(0, 10) << 20,
        'b' => w |= try i.number(0, 3) << 30,
        'l' => w |= try i.number(0, 0xf_ffff) << 12,
        'e' => w |= try vtype(&i, 0x7ff) << 20,
        'E' => w |= try vtype(&i, 0x3ff) << 20,
        'f' => w |= try constant(&i) << 15,
        'H' => {
            const n = (try i.reg() << 7) | (try i.reg() << 15);
            if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
            const by = (@as(u32, if (long) 64 else 32) - (r.word & 0xff)) << 20;
            const d = n & 0xf80;
            try a.word32(0x1013 | n | by);
            return a.word32((if (r.word & 0x100 != 0) @as(u32, 0x4000_5013) else 0x5013) | d | (d << 8) | by);
        },
        'G' => return notLess(&i, r.word),
        else => return a.unsupported("'{s}' is not supported", .{r.name}),
    };
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
    try check(a, r, w);
    if (offset) |e| return i.low(w, e, w & 0x7f == 0x27);
    try a.word32(w);
}

/// What the manual reserves: groups that do not begin at a multiple of their size, a mask that is
/// written over while it is needed.
fn check(a: *Asm, r: *const table.Row, w: u32) Error!void {
    if ((r.word == 0xce00_4073 and r.form[0] != 'd' and (w >> 20) & 31 != 1 and (w >> 20) & 31 != 5) or (r.word == 0xcdc0_4073 and r.form[0] == 's' and (w >> 15) & 31 != 1 and (w >> 15) & 31 != 5)) return a.fail("only ra and t0 can go there", .{});
    const code = w & 0x7f;
    const d = (w >> 7) & 31;
    const f3 = (w >> 12) & 7;
    const f6 = w >> 26;
    if (r.form.len == 0 or r.form[0] != 'V') return;
    if (code == 0x57 and f3 == 3 and f6 == 39) {
        if ((d | (w >> 20)) & ((w >> 15) & 7) != 0) return a.fail("this group of registers begins at a multiple of its size", .{});
        return;
    }
    if ((code == 7 or code == 0x27) and (w >> 20) & 31 == 8 and (w >> 26) & 3 == 0) {
        if (d & (w >> 29) != 0) return a.fail("this group of registers begins at a multiple of its size", .{});
        return;
    }
    // Without a mask, or with one that the result may replace: comparisons, carries, sums, stores.
    if (w & 0x0200_0000 != 0 or d != 0 or code == 0x27) return;
    if (std.mem.endsWith(u8, r.name, ".vs") or std.mem.startsWith(u8, r.name, "vmadc") or std.mem.startsWith(u8, r.name, "vmsbc")) return;
    if (code == 0x57 and f6 >= 24 and f6 < 32 and f3 != 2 and f3 != 6) return;
    return a.fail("v0 cannot be the result and the mask", .{});
}

/// e32, m1, ta, ma
fn vtype(i: *Inst, max: i64) Error!u32 {
    const a = i.a;
    const l = i.l;
    try i.comma();
    const save = l.i;
    var w = l.word();
    if (w.len == 0 or w[0] != 'e') {
        l.i = save;
        i.first = true;
        return i.number(0, max);
    }
    const widths = [_][]const u8{ "e8", "e16", "e32", "e64" };
    const groups = [_][]const u8{ "m1", "m2", "m4", "m8", "", "mf8", "mf4", "mf2" };
    var v: u32 = for (widths, 0..) |x, k| {
        if (eql(u8, x, w)) break @as(u32, @intCast(k)) << 3;
    } else return a.fail("not a width of elements: '{s}'", .{w});
    var step: u32 = 0;
    while (l.eat(',')) {
        w = l.word();
        if (step == 0) {
            step = 1;
            const g: ?usize = for (groups, 0..) |x, k| {
                if (x.len > 0 and eql(u8, x, w)) break k;
            } else null;
            if (g) |k| {
                v |= @intCast(k);
                continue;
            }
        }
        if (step == 1 and (eql(u8, w, "ta") or eql(u8, w, "tu"))) {
            step = 2;
            if (w[1] == 'a') v |= 0x40;
        } else if (step == 2 and (eql(u8, w, "ma") or eql(u8, w, "mu"))) {
            step = 3;
            if (w[1] == 'a') v |= 0x80;
        } else return a.fail("unexpected '{s}' in the type of a vector", .{w});
    }
    return v;
}

/// The constants of fli; 1 is the smallest number of the type.
const constants = [32]f64{
    -1.0, 0.0,   1.0 / 65536.0, 1.0 / 32768.0, 1.0 / 256.0, 1.0 / 128.0, 0.0625, 0.125,
    0.25, 0.3125, 0.375,        0.4375,        0.5,         0.625,       0.75,   0.875,
    1.0,  1.25,  1.5,           1.75,          2.0,         2.5,         3.0,    4.0,
    8.0,  16.0,  128.0,         256.0,         32768.0,     65536.0,     0.0,    0.0,
};
fn constant(i: *Inst) Error!u32 {
    try i.comma();
    const l = i.l;
    l.skip();
    const start = l.i;
    while (l.i < l.s.len) : (l.i += 1) switch (l.s[l.i]) {
        '0'...'9', 'a'...'z', 'A'...'Z', '.', '+', '-' => {},
        else => break,
    };
    const t = l.s[start..l.i];
    if (eql(u8, t, "min")) return 1;
    if (eql(u8, t, "inf")) return 30;
    if (eql(u8, t, "nan")) return 31;
    const v = std.fmt.parseFloat(f64, t) catch return i.a.fail("not a number: '{s}'", .{t});
    for (constants, 0..) |x, k| if (k != 1 and k < 30 and x == v) return @intCast(k);
    return i.a.fail("fli has no constant {s}", .{t});
}

/// vmsge.vx d, a, x [, v0.t [, help]]: there is no such instruction, only less than, and the opposite.
fn notLess(i: *Inst, less: u32) Error!void {
    const a = i.a;
    const d = try vreg(i);
    const w = less | (try vreg(i) << 20) | (try i.reg() << 15);
    var masked = false;
    var help: ?u32 = null;
    if (i.more()) {
        try i.comma();
        if (!eql(u8, i.l.word(), "v0.t")) return a.fail("only v0.t can be the mask", .{});
        masked = true;
        if (i.more()) help = try vreg(i);
    }
    if (!i.l.done()) return a.fail("unexpected '{s}' after the operands", .{i.l.rest()});
    if (!masked) {
        try a.word32(w | (d << 7));
        return a.word32(mm(29, d, d, d));
    }
    const part = w & ~@as(u32, 0x0200_0000);
    if (help) |t| {
        if (t == 0) return a.fail("v0 cannot help here", .{});
        try a.word32(w | (t << 7));
        if (d == 0) return a.word32(mm(24, d, d, t));
        try a.word32(mm(24, t, 0, t));
        try a.word32(mm(24, d, d, 0));
        return a.word32(mm(26, d, t, d));
    }
    if (d == 0) return a.fail("with v0 as the result, one more register is needed", .{});
    try a.word32(part | (d << 7));
    return a.word32(mm(27, d, d, 0));
}
/// An operation between masks: d = x op y
fn mm(f6: u32, d: u32, x: u32, y: u32) u32 {
    return 0x0200_2057 | (f6 << 26) | (x << 20) | (y << 15) | (d << 7);
}

// -------------------------------------------------------------------- compressed

/// Where the bits of a number go, from the lowest; no: it must be 0.
const no: u8 = 0xff;
const Scatter = struct { bits: []const u8, signed: bool = false, zero: bool = true };
const Spread = enum { none, six, six_not_zero, shift, sp16, sp4, word, double, word_sp, double_sp, store_word_sp, store_double_sp, byte, half, index };
fn spread(s: Spread) Scatter {
    return switch (s) {
        .none => .{ .bits = "" },
        .six => .{ .bits = &.{ 2, 3, 4, 5, 6, 12 }, .signed = true },
        .six_not_zero => .{ .bits = &.{ 2, 3, 4, 5, 6, 12 }, .signed = true, .zero = false },
        .shift => .{ .bits = &.{ 2, 3, 4, 5, 6, 12 }, .zero = false },
        .sp16 => .{ .bits = &.{ no, no, no, no, 6, 2, 5, 3, 4, 12 }, .signed = true, .zero = false },
        .sp4 => .{ .bits = &.{ no, no, 6, 5, 11, 12, 7, 8, 9, 10 }, .zero = false },
        .word => .{ .bits = &.{ no, no, 6, 10, 11, 12, 5 } },
        .double => .{ .bits = &.{ no, no, no, 10, 11, 12, 5, 6 } },
        .word_sp => .{ .bits = &.{ no, no, 4, 5, 6, 12, 2, 3 } },
        .double_sp => .{ .bits = &.{ no, no, no, 5, 6, 12, 2, 3, 4 } },
        .store_word_sp => .{ .bits = &.{ no, no, 9, 10, 11, 12, 7, 8 } },
        .store_double_sp => .{ .bits = &.{ no, no, no, 10, 11, 12, 7, 8, 9 } },
        .byte => .{ .bits = &.{ 6, 5 } },
        .half => .{ .bits = &.{ no, 5 } },
        .index => .{ .bits = &.{ 2, 3, 4, 5, 6, 7, 8, 9 } },
    };
}

/// The name, the operands, the word, where the number goes, and the only size of registers that has it.
/// d and t: any register but x0, at bit 7 and 2; T: also x0; p and q: x8 to x15 there; F G Q: the same as
/// d, t and q with floating point; i: the number; S: sp; a: number(sp); A: number(p); j b: a label.
const Short = struct { []const u8, []const u8, u32, Spread, u8 };
const shorts = [_]Short{
    .{ "c.nop", "", 0x0001, .none, 0 }, .{ "c.ebreak", "", 0x9002, .none, 0 }, .{ "c.unimp", "", 0x0000, .none, 0 },
    .{ "c.addi", "di", 0x0001, .six_not_zero, 0 }, .{ "c.addiw", "di", 0x2001, .six, 64 }, .{ "c.li", "di", 0x4001, .six, 0 },
    .{ "c.lui", "dU", 0x6001, .six_not_zero, 0 }, .{ "c.addi16sp", "Si", 0x6101, .sp16, 0 },
    .{ "c.addi4spn", "qSi", 0x0000, .sp4, 0 }, .{ "c.slli", "di", 0x0002, .shift, 0 }, .{ "c.srli", "pi", 0x8001, .shift, 0 },
    .{ "c.srai", "pi", 0x8401, .shift, 0 }, .{ "c.andi", "pi", 0x8801, .six, 0 }, .{ "c.sub", "pq", 0x8c01, .none, 0 },
    .{ "c.xor", "pq", 0x8c21, .none, 0 }, .{ "c.or", "pq", 0x8c41, .none, 0 }, .{ "c.and", "pq", 0x8c61, .none, 0 },
    .{ "c.subw", "pq", 0x9c01, .none, 64 }, .{ "c.addw", "pq", 0x9c21, .none, 64 }, .{ "c.jr", "d", 0x8002, .none, 0 },
    .{ "c.jalr", "d", 0x9002, .none, 0 }, .{ "c.mv", "dt", 0x8002, .none, 0 }, .{ "c.add", "dt", 0x9002, .none, 0 },
    .{ "c.j", "j", 0xa001, .none, 0 }, .{ "c.jal", "j", 0x2001, .none, 32 }, .{ "c.beqz", "pb", 0xc001, .none, 0 },
    .{ "c.bnez", "pb", 0xe001, .none, 0 }, .{ "c.lw", "qA", 0x4000, .word, 0 }, .{ "c.sw", "qA", 0xc000, .word, 0 },
    .{ "c.ld", "qA", 0x6000, .double, 64 }, .{ "c.sd", "qA", 0xe000, .double, 64 }, .{ "c.fld", "QA", 0x2000, .double, 0 },
    .{ "c.fsd", "QA", 0xa000, .double, 0 }, .{ "c.flw", "QA", 0x6000, .word, 32 }, .{ "c.fsw", "QA", 0xe000, .word, 32 },
    .{ "c.lwsp", "da", 0x4002, .word_sp, 0 }, .{ "c.ldsp", "da", 0x6002, .double_sp, 64 },
    .{ "c.fldsp", "Fa", 0x2002, .double_sp, 0 }, .{ "c.flwsp", "Fa", 0x6002, .word_sp, 32 },
    .{ "c.swsp", "Ta", 0xc002, .store_word_sp, 0 }, .{ "c.sdsp", "Ta", 0xe002, .store_double_sp, 64 },
    .{ "c.fsdsp", "Ga", 0xa002, .store_double_sp, 0 }, .{ "c.fswsp", "Ga", 0xe002, .store_word_sp, 32 },
    // Zcb
    .{ "c.lbu", "qA", 0x8000, .byte, 0 }, .{ "c.lhu", "qA", 0x8400, .half, 0 }, .{ "c.lh", "qA", 0x8440, .half, 0 },
    .{ "c.sb", "qA", 0x8800, .byte, 0 }, .{ "c.sh", "qA", 0x8c00, .half, 0 }, .{ "c.zext.b", "p", 0x9c61, .none, 0 },
    .{ "c.sext.b", "p", 0x9c65, .none, 0 }, .{ "c.zext.h", "p", 0x9c69, .none, 0 }, .{ "c.sext.h", "p", 0x9c6d, .none, 0 },
    .{ "c.zext.w", "p", 0x9c71, .none, 64 }, .{ "c.not", "p", 0x9c75, .none, 0 }, .{ "c.mul", "pq", 0x9c41, .none, 0 },
    // Zcmt and Zcmp
    .{ "cm.jt", "i", 0xa002, .index, 0 }, .{ "cm.jalt", "i", 0xa002, .index, 0 }, .{ "cm.push", "L", 0xb802, .none, 0 },
    .{ "cm.pop", "L", 0xba02, .none, 0 }, .{ "cm.popretz", "L", 0xbc02, .none, 0 }, .{ "cm.popret", "L", 0xbe02, .none, 0 },
    .{ "cm.mva01s", "xy", 0xac62, .none, 0 }, .{ "cm.mvsa01", "xy", 0xac22, .none, 0 },
};

fn put(a: *Asm, s: Scatter, v: i64) Error!u32 {
    const top = @as(i64, 1) << @as(u6, @intCast(s.bits.len));
    const low: i64 = if (s.signed) -(top >> 1) else 0;
    const high: i64 = if (s.signed) top >> 1 else top;
    if (v < low or v >= high) return a.fail("{d} is not between {d} and {d}", .{ v, low, high - 1 });
    if (v == 0 and !s.zero) return a.fail("the number cannot be 0", .{});
    var w: u32 = 0;
    for (s.bits, 0..) |b, k| if ((v >> @as(u6, @intCast(k))) & 1 != 0) {
        if (b == no) return a.fail("{d} is not a multiple of what the instruction counts in", .{v});
        w |= @as(u32, 1) << @as(u5, @intCast(b));
    };
    return w;
}
/// x8 to x15
fn eight(i: *Inst, n: u32) Error!u32 {
    if (n < 8 or n > 15) return i.a.fail("only the registers 8 to 15 can go there", .{});
    return n - 8;
}
fn some(i: *Inst) Error!u32 {
    const n = try i.reg();
    if (n == 0) return i.a.fail("zero cannot go there", .{});
    return n;
}
/// s0 to s7
fn saved(i: *Inst) Error!u32 {
    const n = place(try i.reg());
    if (n > 7) return i.a.fail("only s0 to s7 can go there", .{});
    return n;
}

fn short(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    const s = for (&shorts) |*s| {
        if (eql(u8, s[0], w)) break s;
    } else return false;
    const width: u8 = if (a.arch() == .riscv64) 64 else 32;
    if (s[4] != 0 and s[4] != width) return a.fail("'{s}' exists for {d} bits only", .{ w, s[4] });
    var i: Inst = .{ .a = a, .l = l };
    var v = s[2];
    const sc = spread(s[3]);
    var label: ?u32 = null;
    for (s[1]) |c| switch (c) {
        'd' => v |= try some(&i) << 7,
        't' => v |= try some(&i) << 2,
        'T' => v |= try i.reg() << 2,
        'p' => v |= try eight(&i, try i.reg()) << 7,
        'q' => v |= try eight(&i, try i.reg()) << 2,
        'F' => v |= try i.freg() << 7,
        'G' => v |= try i.freg() << 2,
        'Q' => v |= try eight(&i, try i.freg()) << 2,
        'S' => if (try i.reg() != 2) return a.fail("only sp can go there", .{}),
        'i' => {
            try i.comma();
            const n = try a.absolute(l);
            if (width == 32 and s[3] == .shift and n > 31) return a.fail("{d} is not between 1 and 31", .{n});
            if (s[3] == .index and (n < 32) != eql(u8, w, "cm.jt")) return a.fail("'{s}' has {s}", .{ w, if (n < 32) "32 and more" else "less than 32" });
            v |= try put(a, sc, n);
        },
        // lui: 20 bits, of which the upper ones are the sign.
        'U' => {
            if ((v >> 7) & 31 == 2) return a.fail("sp cannot go there", .{});
            try i.comma();
            const n = try a.absolute(l);
            v |= try put(a, sc, if (n >= 0xf_ffe0 and n <= 0xf_ffff) n - 0x10_0000 else n);
        },
        'a', 'A' => {
            const m = try i.address();
            const e = try a.eval(m.e);
            if (!e.isConst()) return a.fail("the offset must be a number", .{});
            if (c == 'a') {
                if (m.base != 2) return a.fail("only sp can go there", .{});
            } else v |= try eight(&i, m.base) << 7;
            v |= try put(a, sc, e.off);
        },
        'j', 'b' => {
            const e = try i.expr();
            if ((try a.eval(e)).isConst()) return a.fail("a jump needs a label", .{});
            label = e;
        },
        'x' => v |= try saved(&i) << 7,
        'y' => {
            const n = try saved(&i);
            if (w[3] == 'm' and w[5] == 's' and n == (v >> 7) & 7) return a.fail("two different registers are needed", .{});
            v |= n << 2;
        },
        'L' => v |= try list(&i, w[4] == 'u'),
        else => return a.unsupported("'{s}' is not supported", .{w}),
    };
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
    a.rv_compressed = true;
    // EF_RISCV_RVC
    a.flags |= 1;
    try a.code(v, 2);
    if (label) |e| try a.fixup(if (s[1][0] == 'j') .r_short_jump else .r_short_branch, 2, e, 0, 0);
    return true;
}

/// {ra, s0-s3}, -48
fn list(i: *Inst, push: bool) Error!u32 {
    const a = i.a;
    const l = i.l;
    if (!l.eat('{')) return a.fail("a list of registers is missing", .{});
    if (riscv.general(l.word()) != 1) return a.fail("the list begins with ra", .{});
    // How many of s0 to s11.
    var n: u32 = 0;
    while (l.eat(',')) {
        const from = place(riscv.general(l.word()));
        var to = from;
        if (l.eat('-')) to = place(riscv.general(l.word()));
        if (from != n or to < from or to > 11) return a.fail("the list is ra, s0 to s1, s2, ...", .{});
        n = to + 1;
    }
    if (!l.eat('}')) return a.fail("missing '}}'", .{});
    if (n == 11) return a.fail("s10 is saved only together with s11", .{});
    const code: u32 = if (n == 12) 15 else 4 + n;
    i.first = false;
    try i.comma();
    var by = try a.absolute(l);
    if (push) by = 0 -% by;
    const bytes = (n + 1) * @as(u32, if (i.is64()) 8 else 4);
    const least: i64 = (bytes + 15) & ~@as(u32, 15);
    if (by < least or by > least + 48 or by & 15 != 0) return a.fail("the stack moves by {d} to {d} bytes here", .{ least, least + 48 });
    return (code << 4) | (@as(u32, @intCast(@divExact(by - least, 16))) << 2);
}
/// Which of s0 to s11 it is; 99: none.
fn place(r: ?u32) u32 {
    const n = r orelse return 99;
    return switch (n) {
        8, 9 => n - 8,
        18...27 => n - 16,
        else => 99,
    };
}

// -------------------------------------------------------------------- .insn

const majors = [_]struct { []const u8, u32 }{
    .{ "LOAD", 0x03 },     .{ "LOAD_FP", 0x07 },  .{ "CUSTOM_0", 0x0b }, .{ "MISC_MEM", 0x0f }, .{ "OP_IMM", 0x13 },   .{ "AUIPC", 0x17 },
    .{ "OP_IMM_32", 0x1b }, .{ "STORE", 0x23 },   .{ "STORE_FP", 0x27 }, .{ "CUSTOM_1", 0x2b }, .{ "AMO", 0x2f },      .{ "OP", 0x33 },
    .{ "LUI", 0x37 },      .{ "OP_32", 0x3b },    .{ "MADD", 0x43 },     .{ "MSUB", 0x47 },     .{ "NMSUB", 0x4b },    .{ "NMADD", 0x4f },
    .{ "OP_FP", 0x53 },    .{ "OP_V", 0x57 },     .{ "CUSTOM_2", 0x5b }, .{ "BRANCH", 0x63 },   .{ "JALR", 0x67 },     .{ "JAL", 0x6f },
    .{ "SYSTEM", 0x73 },   .{ "OP_VE", 0x77 },    .{ "CUSTOM_3", 0x7b },
};
fn major(i: *Inst) Error!u32 {
    try i.comma();
    const save = i.l.i;
    const w = i.l.word();
    for (majors) |m| if (eql(u8, m[0], w)) return m[1];
    i.l.i = save;
    i.first = true;
    const n = try i.number(0, 127);
    if (n & 3 != 3) return i.a.fail("the opcode of 4 bytes ends with 3", .{});
    return n;
}
/// A register of any kind.
fn anyReg(i: *Inst) Error!u32 {
    try i.comma();
    const w = i.l.word();
    return riscv.general(w) orelse riscv.float(w) orelse vector(w) orelse return i.a.fail("not a register: '{s}'", .{w});
}

/// .insn r OP, 0, 0, a0, a1, a2; .insn 0x00000013; .insn 4, 0x13
pub fn insn(a: *Asm, l: *Lex) Error!void {
    var i: Inst = .{ .a = a, .l = l };
    if (l.peek() >= '0' and l.peek() <= '9') {
        var v = try a.absolute(l);
        var size: u32 = 0;
        if (l.eat(',')) {
            if (v != 2 and v != 4) return a.unsupported("instructions of {d} bytes are not supported", .{v});
            size = @intCast(v);
            v = try a.absolute(l);
        }
        if (v < 0 or v > 0xffff_ffff) return a.fail("{d} does not fit in 4 bytes", .{v});
        const natural: u32 = if (v & 3 == 3) 4 else 2;
        if (size == 0) size = natural;
        if (size != natural or (size == 2 and v > 0xffff)) return a.fail("the lowest bits of an instruction say its size, and here it is another", .{});
        if (size == 2) {
            a.rv_compressed = true;
            a.flags |= 1;
        }
        return a.code(@intCast(v), size);
    }
    const form = l.word();
    var w = try major(&i);
    if (eql(u8, form, "r") or eql(u8, form, "r4")) {
        w |= try i.number(0, 7) << 12;
        const f = try i.number(0, 127);
        w |= (try anyReg(&i) << 7) | (try anyReg(&i) << 15) | (try anyReg(&i) << 20);
        if (i.more()) {
            if (f > 3) return a.fail("{d} is not between 0 and 3", .{f});
            w |= try anyReg(&i) << 27;
        } else if (form.len == 2) return a.fail("an operand is missing", .{});
        return a.word32(w | (f << 25));
    }
    if (eql(u8, form, "i")) {
        w |= (try i.number(0, 7) << 12) | (try anyReg(&i) << 7);
        const save = l.i;
        try i.comma();
        const n = riscv.general(l.word());
        if (n != null and l.peek() == ',') return i.low(w | (n.? << 15), try i.expr(), false);
        l.i = save;
        const m = try i.address();
        return i.low(w | (m.base << 15), m.e, false);
    }
    if (eql(u8, form, "s")) {
        w |= (try i.number(0, 7) << 12) | (try anyReg(&i) << 20);
        const m = try i.address();
        return i.low(w | (m.base << 15), m.e, true);
    }
    if (eql(u8, form, "b") or eql(u8, form, "sb")) {
        w |= (try i.number(0, 7) << 12) | (try anyReg(&i) << 15) | (try anyReg(&i) << 20);
        return i.target(w, .r_branch);
    }
    if (eql(u8, form, "u")) {
        w |= try anyReg(&i) << 7;
        return a.word32(w | (try i.number(0, 0xf_ffff) << 12));
    }
    if (eql(u8, form, "j") or eql(u8, form, "uj")) {
        w |= try anyReg(&i) << 7;
        return i.target(w, .r_jal);
    }
    return a.unsupported(".insn {s} is not supported", .{form});
}
