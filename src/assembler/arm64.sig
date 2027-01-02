//! Instructions of ARM64: Armv8.0 to 8.6 with floating point, vectors, atomics, cryptography,
//! pointer authentication, memory tagging, and the guarded control stack. Both ways to write
//! vectors are read: `add v0.4s, v1.4s, v2.4s` and `add.4s v0, v1, v2`. The vector
//! instructions are in arm64_simd.sig, and SVE, SME and what came with them in arm64_sve.sig.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const simd = @import("arm64_simd.sig");
const sve = @import("arm64_sve.sig");
const sysregs = @import("arm64_sysregs.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

// -------------------------------------------------------------------- operands

pub const Class = enum { w, x, b, h, s, d, q };
/// How a vector is divided. The last ones say only the element, or a part of a register.
pub const Arr = enum { none, b8, b16, h4, h8, s2, s4, d1, d2, q1, b, h, s, d, b4, h2 };

/// log2 of the bytes of an element.
pub fn elementOf(r: Arr) u5 {
    return switch (r) {
        .none, .b8, .b16, .b, .b4 => 0,
        .h4, .h8, .h, .h2 => 1,
        .s2, .s4, .s => 2,
        .d1, .d2, .d => 3,
        .q1 => 4,
    };
}
/// Whether it fills all 16 bytes.
pub fn whole(r: Arr) bool {
    return switch (r) {
        .b16, .h8, .s4, .d2, .q1 => true,
        else => false,
    };
}

pub const Kind = enum { reg, vec, list, imm, float, shift, extend, mem, word, literal };
pub const Operand = struct {
    kind: Kind,
    /// reg
    class: Class = .x,
    /// Also the base of `mem` and the first of `list`.
    num: u8 = 0,
    sp: bool = false,
    /// vec and list
    arr: Arr = .none,
    index: u8 = no_index,
    count: u8 = 0,
    /// imm, literal and the offset of `mem`
    expr: u32 = none,
    val: ?i64 = null,
    mod: Mod = .none,
    float: f64 = 0,
    /// shift: lsl, lsr, asr, ror, msl. extend: uxtb ... sxtx.
    op: u8 = 0,
    amount: ?u8 = null,
    /// mem
    offset: enum { none, imm, reg } = .none,
    pre: bool = false,
    rm: u8 = 0,
    rm_x: bool = true,
    word: []const u8 = "",
};
pub const no_index: u8 = 0xff;

const shifts = [_][]const u8{ "lsl", "lsr", "asr", "ror", "msl" };
const extends = [_][]const u8{ "uxtb", "uxth", "uxtw", "uxtx", "sxtb", "sxth", "sxtw", "sxtx" };

fn small(w: []const u8) ?u8 {
    if (w.len == 0 or w.len > 2 or (w.len == 2 and w[0] == '0')) return null;
    for (w) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u8, w, 10) catch null;
}
fn lower(w: []const u8, buf: *[32]u8) []const u8 {
    const n = @min(w.len, buf.len);
    for (w[0..n], buf[0..n]) |c, *b| b.* = std.ascii.toLower(c);
    return buf[0..n];
}
fn arrangement(w: []const u8) ?Arr {
    const names = [_]struct { []const u8, Arr }{
        .{ "8b", .b8 }, .{ "16b", .b16 }, .{ "4h", .h4 }, .{ "8h", .h8 }, .{ "2s", .s2 },
        .{ "4s", .s4 }, .{ "1d", .d1 },   .{ "2d", .d2 }, .{ "1q", .q1 }, .{ "b", .b },
        .{ "h", .h },   .{ "s", .s },     .{ "d", .d },   .{ "4b", .b4 }, .{ "2h", .h2 },
    };
    for (names) |n| if (eql(u8, n[0], w)) return n[1];
    return null;
}

fn general(num: u8, class: Class, sp: bool) Operand {
    return .{ .kind = .reg, .class = class, .num = num, .sp = sp };
}
/// `w` in small letters: a register, or null.
fn byName(w: []const u8) ?Operand {
    if (w.len < 2) return null;
    const special = [_]struct { []const u8, Operand }{
        .{ "sp", general(31, .x, true) },  .{ "wsp", general(31, .w, true) }, .{ "xzr", general(31, .x, false) },
        .{ "wzr", general(31, .w, false) }, .{ "lr", general(30, .x, false) }, .{ "fp", general(29, .x, false) },
        .{ "ip0", general(16, .x, false) }, .{ "ip1", general(17, .x, false) },
    };
    for (special) |s| if (eql(u8, s[0], w)) return s[1];
    if (w[0] == 'v') {
        const dot = std.mem.indexOfScalar(u8, w, '.') orelse w.len;
        const n = small(w[1..dot]) orelse return null;
        if (n > 31) return null;
        const r: Arr = if (dot == w.len) .none else arrangement(w[dot + 1 ..]) orelse return null;
        return .{ .kind = .vec, .num = n, .arr = r };
    }
    const class: Class = switch (w[0]) {
        'w' => .w,
        'x' => .x,
        'b' => .b,
        'h' => .h,
        's' => .s,
        'd' => .d,
        'q' => .q,
        else => return null,
    };
    const n = small(w[1..]) orelse return null;
    if (n > 31 or (n == 31 and (class == .w or class == .x))) return null;
    return general(n, class, false);
}

/// The register of a `.req`, or the one of this name.
pub fn register(a: *Asm, word: []const u8) ?Operand {
    var buf: [32]u8 = undefined;
    if (word.len > buf.len) return null;
    if (byName(lower(word, &buf))) |r| return r;
    if (a.aliases.len == 0) return null;
    // name, or name.4s
    const dot = std.mem.indexOfScalar(u8, word, '.') orelse word.len;
    var i = a.aliases.len;
    while (i > 0) {
        i -= 1;
        const x = a.aliases.at(i);
        if (x.gone) continue;
        const all = std.ascii.eqlIgnoreCase(x.name, word);
        if (!all and !std.ascii.eqlIgnoreCase(x.name, word[0..dot])) continue;
        var r = byName(lower(x.text, &buf)) orelse {
            // A name for another name.
            if (std.ascii.eqlIgnoreCase(x.text, x.name)) return null;
            for (0..i) |k| {
                const y = a.aliases.at(@intCast(k));
                if (!y.gone and std.ascii.eqlIgnoreCase(y.name, x.text)) return byName(lower(y.text, &buf));
            }
            return null;
        };
        if (!all) {
            var b2: [32]u8 = undefined;
            r.arr = arrangement(lower(word[dot + 1 ..], &b2)) orelse return null;
            if (r.kind != .vec) return null;
        }
        return r;
    }
    return null;
}

const mods = std.StaticStringMap(Mod).initComptime(.{
    .{ "lo12", .lo12 },
    .{ "abs_g0", .abs_g0 },
    .{ "abs_g0_nc", .abs_g0_nc },
    .{ "abs_g0_s", .abs_g0_s },
    .{ "abs_g1", .abs_g1 },
    .{ "abs_g1_nc", .abs_g1_nc },
    .{ "abs_g1_s", .abs_g1_s },
    .{ "abs_g2", .abs_g2 },
    .{ "abs_g2_nc", .abs_g2_nc },
    .{ "abs_g2_s", .abs_g2_s },
    .{ "abs_g3", .abs_g3 },
    .{ "prel_g0", .prel_g0 },
    .{ "prel_g0_nc", .prel_g0_nc },
    .{ "prel_g1", .prel_g1 },
    .{ "prel_g1_nc", .prel_g1_nc },
    .{ "prel_g2", .prel_g2 },
    .{ "prel_g2_nc", .prel_g2_nc },
    .{ "prel_g3", .prel_g3 },
    .{ "pg_hi21", .pg_hi21 },
    .{ "pg_hi21_nc", .pg_hi21_nc },
    .{ "got", .got_page },
    .{ "got_lo12", .got_lo12 },
    .{ "gotpage_lo15", .gotpage_lo15 },
    .{ "dtprel_g2", .dtprel_g2 },
    .{ "dtprel_g1", .dtprel_g1 },
    .{ "dtprel_g1_nc", .dtprel_g1_nc },
    .{ "dtprel_g0", .dtprel_g0 },
    .{ "dtprel_g0_nc", .dtprel_g0_nc },
    .{ "dtprel_hi12", .dtprel_hi12 },
    .{ "dtprel_lo12", .dtprel_lo12 },
    .{ "dtprel_lo12_nc", .dtprel_lo12_nc },
    .{ "tprel_g2", .tprel_g2 },
    .{ "tprel_g1", .tprel_g1 },
    .{ "tprel_g1_nc", .tprel_g1_nc },
    .{ "tprel_g0", .tprel_g0 },
    .{ "tprel_g0_nc", .tprel_g0_nc },
    .{ "tprel_hi12", .tprel_hi12 },
    .{ "tprel_lo12", .tprel_lo12 },
    .{ "tprel_lo12_nc", .tprel_lo12_nc },
    .{ "gottprel", .gottprel },
    .{ "gottprel_lo12", .gottprel_lo12 },
    .{ "gottprel_g1", .gottprel_g1 },
    .{ "gottprel_g0_nc", .gottprel_g0_nc },
    .{ "tlsdesc", .tlsdesc_page },
    .{ "tlsdesc_lo12", .tlsdesc_lo12 },
    .{ "tlsgd", .tlsgd_page },
    .{ "tlsgd_lo12", .tlsgd_lo12 },
    .{ "tlsldm", .tlsldm_page },
    .{ "tlsldm_lo12_nc", .tlsldm_lo12 },
    .{ "secrel_lo12", .secrel_lo12 },
    .{ "secrel_hi12", .secrel_hi12 },
});

/// An expression, with `:operator:` before it if there is one.
fn expression(a: *Asm, l: *Lex) Error!u32 {
    if (!l.eat(':')) return a.expr(l);
    var buf: [32]u8 = undefined;
    const w = lower(l.word(), &buf);
    const m = mods.get(w) orelse return a.unsupported("unknown operator ':{s}:'", .{w});
    if (!l.eat(':')) return a.fail("missing ':' after '{s}'", .{w});
    const e = try a.expr(l);
    return a.node(.{ .op = .wrap, .a = e, .mod = m });
}
fn value(a: *Asm, o: *Operand, e: u32) Error!void {
    const v = try a.eval(e);
    o.expr = e;
    o.val = if (v.isConst()) v.off else null;
    o.mod = v.mod;
}
fn immediate(a: *Asm, e: u32) Error!Operand {
    var o: Operand = .{ .kind = .imm };
    try value(a, &o, e);
    return o;
}

/// The text of a number with a point or an exponent, and how long it is.
pub fn floatText(l: *Lex) ?[]const u8 {
    l.skip();
    var i = l.i;
    if (i < l.s.len and (l.s[i] == '-' or l.s[i] == '+')) i += 1;
    const digits = i;
    if (i + 1 < l.s.len and l.s[i] == '0' and (l.s[i + 1] == 'x' or l.s[i + 1] == 'X')) return null;
    var real = false;
    while (i < l.s.len) : (i += 1) switch (l.s[i]) {
        '0'...'9' => {},
        '.' => real = true,
        'e', 'E' => {
            if (i == digits) return null;
            real = true;
            if (i + 1 < l.s.len and (l.s[i + 1] == '-' or l.s[i + 1] == '+')) i += 1;
        },
        else => break,
    };
    return if (real and i > digits) l.s[l.i..i] else null;
}

fn number(a: *Asm, l: *Lex) Error!Operand {
    if (floatText(l)) |t| {
        l.i += t.len;
        const f = std.fmt.parseFloat(f64, t) catch return a.fail("not a number: '{s}'", .{t});
        return .{ .kind = .float, .float = f };
    }
    return immediate(a, try expression(a, l));
}

fn operand(a: *Asm, l: *Lex) Error!Operand {
    switch (l.peek()) {
        '#' => {
            l.i += 1;
            return number(a, l);
        },
        '[' => {
            l.i += 1;
            return memory(a, l);
        },
        '{' => {
            l.i += 1;
            return list(a, l);
        },
        '=' => {
            l.i += 1;
            _ = l.eat('#');
            var o = try immediate(a, try a.expr(l));
            o.kind = .literal;
            return o;
        },
        '0'...'9', '-', '+', '(', '~', '\'', ':', '"' => return number(a, l),
        else => {},
    }
    const save = l.i;
    const w = l.word();
    if (w.len == 0) return a.fail("not an operand: '{s}'", .{l.rest()});
    if (register(a, w)) |r| {
        var o = r;
        if (o.kind == .vec and l.peek() == '[') o.index = try element(a, l);
        return o;
    }
    var buf: [32]u8 = undefined;
    if (try modifier(a, lower(w, &buf), l)) |o| return o;
    if (scalable(w)) return a.unsupported("no known instruction of SVE or SME has this form ('{s}')", .{w});
    switch (l.peek()) {
        '@', '+', '-', '*', '/' => {
            l.i = save;
            return immediate(a, try a.expr(l));
        },
        else => return .{ .kind = .word, .word = w },
    }
}
fn scalable(w: []const u8) bool {
    if (w[0] != 'z' and w[0] != 'p' and w[0] != 'Z' and w[0] != 'P') return false;
    const dot = std.mem.indexOfScalar(u8, w, '.') orelse w.len;
    return small(w[1..dot]) != null;
}
fn element(a: *Asm, l: *Lex) Error!u8 {
    if (!l.eat('[')) return a.fail("missing '['", .{});
    _ = l.eat('#');
    const n = try a.absolute(l);
    if (!l.eat(']')) return a.fail("missing ']'", .{});
    if (n < 0 or n > 15) return a.fail("{d} is no element of a vector", .{n});
    return @intCast(n);
}
/// lsl #3, sxtw
fn modifier(a: *Asm, w: []const u8, l: *Lex) Error!?Operand {
    var o: Operand = .{ .kind = .shift };
    o.op = for (shifts, 0..) |x, i| {
        if (eql(u8, x, w)) break @intCast(i);
    } else for (extends, 0..) |x, i| {
        if (!eql(u8, x, w)) continue;
        o.kind = .extend;
        break @intCast(i);
    } else return null;
    const c = l.peek();
    if (c == '#' or (c >= '0' and c <= '9')) {
        _ = l.eat('#');
        const n = try a.absolute(l);
        if (n < 0 or n > 63) return a.fail("{d} is no amount for '{s}'", .{ n, w });
        o.amount = @intCast(n);
    } else if (o.kind == .shift) return a.fail("'{s}' needs an amount", .{w});
    return o;
}
fn memory(a: *Asm, l: *Lex) Error!Operand {
    const w = l.word();
    const r = register(a, w) orelse return a.fail("not a register: '{s}'", .{w});
    if (r.kind != .reg or r.class != .x or (r.num == 31 and !r.sp)) return a.fail("'{s}' cannot hold an address", .{w});
    var o: Operand = .{ .kind = .mem, .num = r.num };
    if (l.eat(',')) blk: {
        const save = l.i;
        const t = l.word();
        if (t.len > 0) if (register(a, t)) |x| {
            if (x.kind != .reg or (x.class != .x and x.class != .w) or x.sp) return a.fail("'{s}' cannot be an offset", .{t});
            o.offset = .reg;
            o.rm = x.num;
            o.rm_x = x.class == .x;
            o.op = 3;
            if (l.eat(',')) {
                var buf: [32]u8 = undefined;
                const y = l.word();
                const m = try modifier(a, lower(y, &buf), l) orelse return a.fail("unknown '{s}' in the address", .{y});
                if (m.kind == .shift and m.op != 0) return a.fail("an offset can only be shifted with lsl", .{});
                o.op = if (m.kind == .shift) 3 else m.op;
                o.amount = m.amount;
                if (o.op & 2 == 0) return a.fail("this extension cannot be used in an address", .{});
            }
            if ((o.op & 1 != 0) != o.rm_x) return a.fail("an offset in a 32-bit register needs uxtw or sxtw", .{});
            break :blk;
        };
        l.i = save;
        _ = l.eat('#');
        o.offset = .imm;
        try value(a, &o, try expression(a, l));
    }
    if (!l.eat(']')) return a.fail("missing ']' in the address", .{});
    o.pre = l.eat('!');
    if (o.pre and o.offset == .none) {
        o.offset = .imm;
        o.val = 0;
    }
    return o;
}
fn list(a: *Asm, l: *Lex) Error!Operand {
    var o: Operand = .{ .kind = .list };
    while (true) {
        const w = l.word();
        if (scalable(if (w.len == 0) " " else w)) return a.unsupported("no known instruction of SVE or SME has this form ('{s}')", .{w});
        const r = register(a, w) orelse return a.fail("not a register: '{s}'", .{w});
        if (r.kind != .vec) return a.fail("a list has only vector registers", .{});
        if (o.count == 0) {
            o.num = r.num;
            o.arr = r.arr;
        } else if (r.num != (o.num + o.count) % 32 or r.arr != o.arr) return a.fail("the registers of a list must follow each other", .{});
        o.count += 1;
        if (l.eat('-')) {
            const x = l.word();
            const e = register(a, x) orelse return a.fail("not a register: '{s}'", .{x});
            if (e.kind != .vec or e.arr != r.arr) return a.fail("the registers of a list must follow each other", .{});
            o.count += (e.num + 32 - r.num) % 32;
        }
        if (o.count > 4) return a.fail("a list has at most 4 registers", .{});
        if (!l.eat(',')) break;
    }
    if (!l.eat('}')) return a.fail("missing '}}' after the list", .{});
    if (l.peek() == '[') o.index = try element(a, l);
    return o;
}

// -------------------------------------------------------------------- one instruction

pub const Inst = struct {
    a: *Asm,
    name: []const u8,
    /// What stands behind the name in Apple's syntax.
    arr: Arr = .none,
    ops: [7]Operand = undefined,
    n: usize = 0,

    pub fn bad(i: *const Inst) Error {
        return i.a.fail("'{s}' has no form for these operands", .{i.name});
    }
    fn count(i: *const Inst, least: usize, most: usize) Error!void {
        if (i.n < least or i.n > most) return i.a.fail("'{s}' cannot have {d} operands", .{ i.name, i.n });
    }
    fn isReg(i: *const Inst, k: usize) bool {
        return k < i.n and i.ops[k].kind == .reg;
    }
    fn isGeneral(i: *const Inst, k: usize) bool {
        return i.isReg(k) and (i.ops[k].class == .w or i.ops[k].class == .x);
    }
    fn isFloat(i: *const Inst, k: usize) bool {
        return i.isReg(k) and !i.isGeneral(k);
    }
    /// A general register of this width; 31 is the zero register.
    fn reg(i: *const Inst, k: usize, class: Class) Error!u32 {
        if (!i.isReg(k) or i.ops[k].class != class or i.ops[k].sp) return i.bad();
        return i.ops[k].num;
    }
    /// The same, where 31 is the stack pointer.
    fn regSp(i: *const Inst, k: usize, class: Class) Error!u32 {
        if (!i.isReg(k) or i.ops[k].class != class or (i.ops[k].num == 31 and !i.ops[k].sp)) return i.bad();
        return i.ops[k].num;
    }
    /// Of the general register at `k`: 0x80000000 for x.
    fn wide(i: *const Inst, k: usize) Error!u32 {
        if (!i.isGeneral(k)) return i.bad();
        return if (i.ops[k].class == .x) 0x8000_0000 else 0;
    }
    /// The number at `k`, which must be known and in range.
    pub fn num(i: *const Inst, k: usize, min: i64, max: i64) Error!u32 {
        const v = try i.constant(k);
        if (v < min or v > max) return i.a.fail("{d} is not between {d} and {d}", .{ v, min, max });
        return @truncate(@as(u64, @bitCast(v)));
    }
    pub fn constant(i: *const Inst, k: usize) Error!i64 {
        if (k >= i.n) return i.bad();
        const o = &i.ops[k];
        switch (o.kind) {
            .imm => return o.val orelse return i.a.fail("'{s}' needs a number that is known here", .{i.name}),
            .word => {
                const s = i.a.lookup(o.word) orelse return i.bad();
                const v = try i.a.eval(try i.a.refer(s));
                return if (v.isConst()) v.off else i.a.fail("'{s}' needs a number that is known here", .{i.name});
            },
            else => return i.bad(),
        }
    }
    /// A name that was read as a word is a symbol after all.
    fn symbolic(i: *Inst, k: usize) Error!void {
        const o = &i.ops[k];
        if (o.kind != .word) return;
        var l: Lex = .{ .s = "" };
        o.* = try immediate(i.a, try i.a.named(&l, o.word));
    }
    fn emit(i: *const Inst, w: u32) Error!void {
        try i.a.word32(w);
    }
    fn emitFix(i: *const Inst, w: u32, kind: Fix, e: u32, aux: u8) Error!void {
        try i.a.word32(w);
        try i.a.fixup(kind, 4, e, 0, aux);
    }
};

pub const conditions = [_]struct { []const u8, u4 }{
    .{ "eq", 0 }, .{ "ne", 1 },  .{ "cs", 2 },  .{ "hs", 2 },  .{ "cc", 3 },  .{ "lo", 3 },
    .{ "mi", 4 }, .{ "pl", 5 },  .{ "vs", 6 },  .{ "vc", 7 },  .{ "hi", 8 },  .{ "ls", 9 },
    .{ "ge", 10 }, .{ "lt", 11 }, .{ "gt", 12 }, .{ "le", 13 }, .{ "al", 14 }, .{ "nv", 15 },
};
fn condition(w: []const u8) ?u32 {
    for (conditions) |c| if (std.ascii.eqlIgnoreCase(c[0], w)) return c[1];
    return null;
}
fn conditionAt(i: *const Inst, k: usize) Error!u32 {
    if (k >= i.n or i.ops[k].kind != .word) return i.bad();
    return condition(i.ops[k].word) orelse return i.bad();
}

const F = enum {
    add_sub,
    cmp,
    neg,
    logic,
    tst,
    mvn,
    mov,
    mov_wide,
    carry,
    ngc,
    mul_add,
    mul,
    mul_long,
    mul_long3,
    mul_high,
    two,
    shift,
    crc,
    crc_x,
    pacga,
    subp,
    irg,
    gmi,
    cmpp,
    one,
    one_x,
    pac,
    pac_z,
    bitfield,
    sbfiz,
    sbfx,
    bfc,
    sxt,
    extr,
    csel,
    cset,
    cinc,
    ccmp,
    adr,
    adrp,
    b,
    cbz,
    tbz,
    br,
    ret,
    braa,
    braaz,
    fixed,
    hint,
    bti,
    word_hint,
    clrex,
    dsb,
    isb,
    exception,
    dcps,
    udf,
    mrs,
    msr,
    sys,
    sysl,
    sys_alias,
    gcs,
    gcs_optional,
    gcs_store,
    chkfeat,
    wait_time,
    setf,
    rmif,
    // memory
    ldr,
    ldr_part,
    ldrs,
    ldrsw,
    ldur,
    ldtr,
    prfm,
    ldraa,
    ldp,
    ldpsw,
    stgp,
    exclusive,
    store_exclusive,
    exclusive_pair,
    store_exclusive_pair,
    ordered,
    ldapur,
    ls64,
    tag,
    ldg,
    addg,
    tag_multiple,
    // floating point
    fp1,
    fp2,
    fp3,
    fcvt,
    fcmp,
    fccmp,
    fcsel,
    fmov,
    fp_int,
    int_fp,
    fjcvtzs,
    bfcvt,
};
/// `b`: the bits that never change; `c`: whatever the form needs besides.
const E = struct { f: F, b: u32 = 0, c: u32 = 0 };
fn en(f: F, b: u32, c: u32) E {
    return .{ .f = f, .b = b, .c = c };
}

const map = std.StaticStringMap(E).initComptime(.{
    .{ "add", en(.add_sub, 0x00000000, 0) },
    .{ "adds", en(.add_sub, 0x20000000, 0) },
    .{ "sub", en(.add_sub, 0x40000000, 0) },
    .{ "subs", en(.add_sub, 0x60000000, 0) },
    .{ "cmn", en(.cmp, 0x20000000, 0) },
    .{ "cmp", en(.cmp, 0x60000000, 0) },
    .{ "neg", en(.neg, 0x4b0003e0, 0) },
    .{ "negs", en(.neg, 0x6b0003e0, 0) },
    .{ "and", en(.logic, 0x00000000, 0) },
    .{ "orr", en(.logic, 0x20000000, 0) },
    .{ "eor", en(.logic, 0x40000000, 0) },
    .{ "ands", en(.logic, 0x60000000, 0) },
    .{ "bic", en(.logic, 0x00200000, 0) },
    .{ "orn", en(.logic, 0x20200000, 0) },
    .{ "eon", en(.logic, 0x40200000, 0) },
    .{ "bics", en(.logic, 0x60200000, 0) },
    .{ "tst", en(.tst, 0x60000000, 0) },
    .{ "mvn", en(.mvn, 0x20200000, 0) },
    .{ "mov", en(.mov, 0, 0) },
    .{ "movn", en(.mov_wide, 0x12800000, 0) },
    .{ "movz", en(.mov_wide, 0x52800000, 0) },
    .{ "movk", en(.mov_wide, 0x72800000, 0) },
    .{ "adc", en(.carry, 0x1a000000, 0) },
    .{ "adcs", en(.carry, 0x3a000000, 0) },
    .{ "sbc", en(.carry, 0x5a000000, 0) },
    .{ "sbcs", en(.carry, 0x7a000000, 0) },
    .{ "ngc", en(.ngc, 0x5a0003e0, 0) },
    .{ "ngcs", en(.ngc, 0x7a0003e0, 0) },
    .{ "madd", en(.mul_add, 0x1b000000, 0) },
    .{ "msub", en(.mul_add, 0x1b008000, 0) },
    .{ "mul", en(.mul, 0x1b007c00, 0) },
    .{ "mneg", en(.mul, 0x1b00fc00, 0) },
    .{ "smull", en(.mul_long, 0x9b207c00, 0) },
    .{ "smnegl", en(.mul_long, 0x9b20fc00, 0) },
    .{ "umull", en(.mul_long, 0x9ba07c00, 0) },
    .{ "umnegl", en(.mul_long, 0x9ba0fc00, 0) },
    .{ "smaddl", en(.mul_long3, 0x9b200000, 0) },
    .{ "smsubl", en(.mul_long3, 0x9b208000, 0) },
    .{ "umaddl", en(.mul_long3, 0x9ba00000, 0) },
    .{ "umsubl", en(.mul_long3, 0x9ba08000, 0) },
    .{ "smulh", en(.mul_high, 0x9b407c00, 0) },
    .{ "umulh", en(.mul_high, 0x9bc07c00, 0) },
    .{ "udiv", en(.two, 0x1ac00800, 0) },
    .{ "sdiv", en(.two, 0x1ac00c00, 0) },
    .{ "lslv", en(.two, 0x1ac02000, 0) },
    .{ "lsrv", en(.two, 0x1ac02400, 0) },
    .{ "asrv", en(.two, 0x1ac02800, 0) },
    .{ "rorv", en(.two, 0x1ac02c00, 0) },
    .{ "smax", en(.two, 0x1ac06000, 0) },
    .{ "umax", en(.two, 0x1ac06400, 0) },
    .{ "smin", en(.two, 0x1ac06800, 0) },
    .{ "umin", en(.two, 0x1ac06c00, 0) },
    .{ "lsl", en(.shift, 0x1ac02000, 0) },
    .{ "lsr", en(.shift, 0x1ac02400, 1) },
    .{ "asr", en(.shift, 0x1ac02800, 2) },
    .{ "ror", en(.shift, 0x1ac02c00, 3) },
    .{ "crc32b", en(.crc, 0x1ac04000, 0) },
    .{ "crc32h", en(.crc, 0x1ac04400, 0) },
    .{ "crc32w", en(.crc, 0x1ac04800, 0) },
    .{ "crc32x", en(.crc_x, 0x9ac04c00, 0) },
    .{ "crc32cb", en(.crc, 0x1ac05000, 0) },
    .{ "crc32ch", en(.crc, 0x1ac05400, 0) },
    .{ "crc32cw", en(.crc, 0x1ac05800, 0) },
    .{ "crc32cx", en(.crc_x, 0x9ac05c00, 0) },
    .{ "pacga", en(.pacga, 0x9ac03000, 0) },
    .{ "subp", en(.subp, 0x9ac00000, 0) },
    .{ "subps", en(.subp, 0xbac00000, 0) },
    .{ "cmpp", en(.cmpp, 0xbac0001f, 0) },
    .{ "irg", en(.irg, 0x9ac01000, 0) },
    .{ "gmi", en(.gmi, 0x9ac01400, 0) },
    .{ "rbit", en(.one, 0x5ac00000, 0) },
    .{ "rev16", en(.one, 0x5ac00400, 0) },
    .{ "rev", en(.one, 0x5ac00800, 0x400) },
    .{ "clz", en(.one, 0x5ac01000, 0) },
    .{ "cls", en(.one, 0x5ac01400, 0) },
    .{ "ctz", en(.one, 0x5ac01800, 0) },
    .{ "cnt", en(.one, 0x5ac01c00, 0) },
    .{ "abs", en(.one, 0x5ac02000, 0) },
    .{ "rev32", en(.one_x, 0xdac00800, 0) },
    .{ "rev64", en(.one_x, 0xdac00c00, 0) },
    .{ "pacia", en(.pac, 0xdac10000, 0) },
    .{ "pacib", en(.pac, 0xdac10400, 0) },
    .{ "pacda", en(.pac, 0xdac10800, 0) },
    .{ "pacdb", en(.pac, 0xdac10c00, 0) },
    .{ "autia", en(.pac, 0xdac11000, 0) },
    .{ "autib", en(.pac, 0xdac11400, 0) },
    .{ "autda", en(.pac, 0xdac11800, 0) },
    .{ "autdb", en(.pac, 0xdac11c00, 0) },
    .{ "paciza", en(.pac_z, 0xdac123e0, 0) },
    .{ "pacizb", en(.pac_z, 0xdac127e0, 0) },
    .{ "pacdza", en(.pac_z, 0xdac12be0, 0) },
    .{ "pacdzb", en(.pac_z, 0xdac12fe0, 0) },
    .{ "autiza", en(.pac_z, 0xdac133e0, 0) },
    .{ "autizb", en(.pac_z, 0xdac137e0, 0) },
    .{ "autdza", en(.pac_z, 0xdac13be0, 0) },
    .{ "autdzb", en(.pac_z, 0xdac13fe0, 0) },
    .{ "xpaci", en(.pac_z, 0xdac143e0, 0) },
    .{ "xpacd", en(.pac_z, 0xdac147e0, 0) },
    .{ "sbfm", en(.bitfield, 0x13000000, 0) },
    .{ "bfm", en(.bitfield, 0x33000000, 0) },
    .{ "ubfm", en(.bitfield, 0x53000000, 0) },
    .{ "sbfiz", en(.sbfiz, 0x13000000, 0) },
    .{ "bfi", en(.sbfiz, 0x33000000, 0) },
    .{ "ubfiz", en(.sbfiz, 0x53000000, 0) },
    .{ "sbfx", en(.sbfx, 0x13000000, 0) },
    .{ "bfxil", en(.sbfx, 0x33000000, 0) },
    .{ "ubfx", en(.sbfx, 0x53000000, 0) },
    .{ "bfc", en(.bfc, 0x330003e0, 0) },
    .{ "sxtb", en(.sxt, 0x13000000, 7) },
    .{ "sxth", en(.sxt, 0x13000000, 15) },
    .{ "sxtw", en(.sxt, 0x13000000, 31) },
    .{ "uxtb", en(.sxt, 0x53000000, 7) },
    .{ "uxth", en(.sxt, 0x53000000, 15) },
    .{ "uxtw", en(.sxt, 0x53000000, 31) },
    .{ "extr", en(.extr, 0x13800000, 0) },
    .{ "csel", en(.csel, 0x1a800000, 0) },
    .{ "csinc", en(.csel, 0x1a800400, 0) },
    .{ "csinv", en(.csel, 0x5a800000, 0) },
    .{ "csneg", en(.csel, 0x5a800400, 0) },
    .{ "cset", en(.cset, 0x1a9f07e0, 0) },
    .{ "csetm", en(.cset, 0x5a9f03e0, 0) },
    .{ "cinc", en(.cinc, 0x1a800400, 0) },
    .{ "cinv", en(.cinc, 0x5a800000, 0) },
    .{ "cneg", en(.cinc, 0x5a800400, 0) },
    .{ "ccmn", en(.ccmp, 0x3a400000, 0) },
    .{ "ccmp", en(.ccmp, 0x7a400000, 0) },
    .{ "adr", en(.adr, 0x10000000, 0) },
    .{ "adrp", en(.adrp, 0x90000000, 0) },
    .{ "b", en(.b, 0x14000000, 0) },
    .{ "bl", en(.b, 0x94000000, 1) },
    .{ "cbz", en(.cbz, 0x34000000, 0) },
    .{ "cbnz", en(.cbz, 0x35000000, 0) },
    .{ "tbz", en(.tbz, 0x36000000, 0) },
    .{ "tbnz", en(.tbz, 0x37000000, 0) },
    .{ "br", en(.br, 0xd61f0000, 0) },
    .{ "blr", en(.br, 0xd63f0000, 0) },
    .{ "ret", en(.ret, 0xd65f0000, 0) },
    .{ "braa", en(.braa, 0xd71f0800, 0) },
    .{ "brab", en(.braa, 0xd71f0c00, 0) },
    .{ "blraa", en(.braa, 0xd73f0800, 0) },
    .{ "blrab", en(.braa, 0xd73f0c00, 0) },
    .{ "braaz", en(.braaz, 0xd61f081f, 0) },
    .{ "brabz", en(.braaz, 0xd61f0c1f, 0) },
    .{ "blraaz", en(.braaz, 0xd63f081f, 0) },
    .{ "blrabz", en(.braaz, 0xd63f0c1f, 0) },
    .{ "retaa", en(.fixed, 0xd65f0bff, 0) },
    .{ "retab", en(.fixed, 0xd65f0fff, 0) },
    .{ "eret", en(.fixed, 0xd69f03e0, 0) },
    .{ "eretaa", en(.fixed, 0xd69f0bff, 0) },
    .{ "eretab", en(.fixed, 0xd69f0fff, 0) },
    .{ "drps", en(.fixed, 0xd6bf03e0, 0) },
    .{ "nop", en(.fixed, 0xd503201f, 0) },
    .{ "yield", en(.fixed, 0xd503203f, 0) },
    .{ "wfe", en(.fixed, 0xd503205f, 0) },
    .{ "wfi", en(.fixed, 0xd503207f, 0) },
    .{ "sev", en(.fixed, 0xd503209f, 0) },
    .{ "sevl", en(.fixed, 0xd50320bf, 0) },
    .{ "dgh", en(.fixed, 0xd50320df, 0) },
    .{ "xpaclri", en(.fixed, 0xd50320ff, 0) },
    .{ "pacia1716", en(.fixed, 0xd503211f, 0) },
    .{ "pacib1716", en(.fixed, 0xd503215f, 0) },
    .{ "autia1716", en(.fixed, 0xd503219f, 0) },
    .{ "autib1716", en(.fixed, 0xd50321df, 0) },
    .{ "esb", en(.fixed, 0xd503221f, 0) },
    .{ "csdb", en(.fixed, 0xd503229f, 0) },
    .{ "clrbhb", en(.fixed, 0xd50322df, 0) },
    .{ "paciaz", en(.fixed, 0xd503231f, 0) },
    .{ "paciasp", en(.fixed, 0xd503233f, 0) },
    .{ "pacibz", en(.fixed, 0xd503235f, 0) },
    .{ "pacibsp", en(.fixed, 0xd503237f, 0) },
    .{ "autiaz", en(.fixed, 0xd503239f, 0) },
    .{ "autiasp", en(.fixed, 0xd50323bf, 0) },
    .{ "autibz", en(.fixed, 0xd50323df, 0) },
    .{ "autibsp", en(.fixed, 0xd50323ff, 0) },
    .{ "cfinv", en(.fixed, 0xd500401f, 0) },
    .{ "xaflag", en(.fixed, 0xd500403f, 0) },
    .{ "axflag", en(.fixed, 0xd500405f, 0) },
    .{ "sb", en(.fixed, 0xd50330ff, 0) },
    .{ "ssbb", en(.fixed, 0xd503309f, 0) },
    .{ "pssbb", en(.fixed, 0xd503349f, 0) },
    .{ "hint", en(.hint, 0xd503201f, 0) },
    .{ "bti", en(.bti, 0xd503241f, 0) },
    .{ "psb", en(.word_hint, 0xd503223f, 0) },
    .{ "tsb", en(.word_hint, 0xd503225f, 0) },
    .{ "gcsb", en(.word_hint, 0xd503227f, 1) },
    .{ "clrex", en(.clrex, 0xd503305f, 0) },
    .{ "dsb", en(.dsb, 0xd503309f, 0) },
    .{ "dmb", en(.dsb, 0xd50330bf, 0) },
    .{ "isb", en(.isb, 0xd50330df, 0) },
    .{ "svc", en(.exception, 0xd4000001, 0) },
    .{ "hvc", en(.exception, 0xd4000002, 0) },
    .{ "smc", en(.exception, 0xd4000003, 0) },
    .{ "brk", en(.exception, 0xd4200000, 0) },
    .{ "hlt", en(.exception, 0xd4400000, 0) },
    .{ "dcps1", en(.dcps, 0xd4a00001, 0) },
    .{ "dcps2", en(.dcps, 0xd4a00002, 0) },
    .{ "dcps3", en(.dcps, 0xd4a00003, 0) },
    .{ "udf", en(.udf, 0, 0) },
    .{ "mrs", en(.mrs, 0xd5200000, 0) },
    .{ "msr", en(.msr, 0xd5000000, 0) },
    .{ "sys", en(.sys, 0xd5080000, 0) },
    .{ "sysl", en(.sysl, 0xd5280000, 0) },
    .{ "dc", en(.sys_alias, 0, 0) },
    .{ "ic", en(.sys_alias, 1, 0) },
    .{ "at", en(.sys_alias, 2, 0) },
    .{ "tlbi", en(.sys_alias, 3, 0) },
    .{ "gcspushm", en(.gcs, 0xd50b7700, 0) },
    .{ "gcspopm", en(.gcs_optional, 0xd52b7720, 0) },
    .{ "gcsss1", en(.gcs, 0xd50b7740, 0) },
    .{ "gcsss2", en(.gcs, 0xd52b7760, 0) },
    .{ "gcspushx", en(.fixed, 0xd508779f, 0) },
    .{ "gcspopcx", en(.fixed, 0xd50877bf, 0) },
    .{ "gcspopx", en(.fixed, 0xd50877df, 0) },
    .{ "gcsstr", en(.gcs_store, 0xd91f0c00, 0) },
    .{ "gcssttr", en(.gcs_store, 0xd91f1c00, 0) },
    .{ "chkfeat", en(.chkfeat, 0xd503251f, 0) },
    .{ "wfet", en(.wait_time, 0xd5031000, 0) },
    .{ "wfit", en(.wait_time, 0xd5031020, 0) },
    .{ "setf8", en(.setf, 0x3a00080d, 0) },
    .{ "setf16", en(.setf, 0x3a00480d, 0) },
    .{ "rmif", en(.rmif, 0xba000400, 0) },

    .{ "ldr", en(.ldr, 1, 0) },
    .{ "str", en(.ldr, 0, 0) },
    .{ "ldrb", en(.ldr_part, 1, 0) },
    .{ "strb", en(.ldr_part, 0, 0) },
    .{ "ldrh", en(.ldr_part, 1, 1) },
    .{ "strh", en(.ldr_part, 0, 1) },
    .{ "ldrsb", en(.ldrs, 0, 0) },
    .{ "ldrsh", en(.ldrs, 0, 1) },
    .{ "ldrsw", en(.ldrsw, 0, 0) },
    .{ "ldur", en(.ldur, 1, 9) },
    .{ "stur", en(.ldur, 0, 9) },
    .{ "ldurb", en(.ldur, 1, 0) },
    .{ "sturb", en(.ldur, 0, 0) },
    .{ "ldurh", en(.ldur, 1, 1) },
    .{ "sturh", en(.ldur, 0, 1) },
    .{ "ldursb", en(.ldur, 2, 0) },
    .{ "ldursh", en(.ldur, 2, 1) },
    .{ "ldursw", en(.ldur, 2, 2) },
    .{ "ldtr", en(.ldtr, 1, 9) },
    .{ "sttr", en(.ldtr, 0, 9) },
    .{ "ldtrb", en(.ldtr, 1, 0) },
    .{ "sttrb", en(.ldtr, 0, 0) },
    .{ "ldtrh", en(.ldtr, 1, 1) },
    .{ "sttrh", en(.ldtr, 0, 1) },
    .{ "ldtrsb", en(.ldtr, 2, 0) },
    .{ "ldtrsh", en(.ldtr, 2, 1) },
    .{ "ldtrsw", en(.ldtr, 2, 2) },
    .{ "ldapur", en(.ldapur, 1, 9) },
    .{ "stlur", en(.ldapur, 0, 9) },
    .{ "ldapurb", en(.ldapur, 1, 0) },
    .{ "stlurb", en(.ldapur, 0, 0) },
    .{ "ldapurh", en(.ldapur, 1, 1) },
    .{ "stlurh", en(.ldapur, 0, 1) },
    .{ "ldapursb", en(.ldapur, 2, 0) },
    .{ "ldapursh", en(.ldapur, 2, 1) },
    .{ "ldapursw", en(.ldapur, 2, 2) },
    .{ "prfm", en(.prfm, 0, 0) },
    .{ "prfum", en(.prfm, 1, 0) },
    .{ "ldraa", en(.ldraa, 0xf8200400, 0) },
    .{ "ldrab", en(.ldraa, 0xf8a00400, 0) },
    .{ "stp", en(.ldp, 0x28000000, 0) },
    .{ "ldp", en(.ldp, 0x28400000, 0) },
    .{ "stnp", en(.ldp, 0x28000000, 1) },
    .{ "ldnp", en(.ldp, 0x28400000, 1) },
    .{ "ldpsw", en(.ldpsw, 0x68400000, 0) },
    .{ "stgp", en(.stgp, 0x68000000, 0) },
    .{ "ldxr", en(.exclusive, 0x885f7c00, 0) },
    .{ "ldaxr", en(.exclusive, 0x885ffc00, 0) },
    .{ "ldxrb", en(.exclusive, 0x085f7c00, 1) },
    .{ "ldaxrb", en(.exclusive, 0x085ffc00, 1) },
    .{ "ldxrh", en(.exclusive, 0x485f7c00, 1) },
    .{ "ldaxrh", en(.exclusive, 0x485ffc00, 1) },
    .{ "stxr", en(.store_exclusive, 0x88007c00, 0) },
    .{ "stlxr", en(.store_exclusive, 0x8800fc00, 0) },
    .{ "stxrb", en(.store_exclusive, 0x08007c00, 1) },
    .{ "stlxrb", en(.store_exclusive, 0x0800fc00, 1) },
    .{ "stxrh", en(.store_exclusive, 0x48007c00, 1) },
    .{ "stlxrh", en(.store_exclusive, 0x4800fc00, 1) },
    .{ "ldxp", en(.exclusive_pair, 0x887f0000, 0) },
    .{ "ldaxp", en(.exclusive_pair, 0x887f8000, 0) },
    .{ "stxp", en(.store_exclusive_pair, 0x88200000, 0) },
    .{ "stlxp", en(.store_exclusive_pair, 0x88208000, 0) },
    .{ "ldar", en(.ordered, 0x88dffc00, 0) },
    .{ "stlr", en(.ordered, 0x889ffc00, 0) },
    .{ "ldarb", en(.ordered, 0x08dffc00, 1) },
    .{ "stlrb", en(.ordered, 0x089ffc00, 1) },
    .{ "ldarh", en(.ordered, 0x48dffc00, 1) },
    .{ "stlrh", en(.ordered, 0x489ffc00, 1) },
    .{ "ldlar", en(.ordered, 0x88df7c00, 0) },
    .{ "stllr", en(.ordered, 0x889f7c00, 0) },
    .{ "ldlarb", en(.ordered, 0x08df7c00, 1) },
    .{ "stllrb", en(.ordered, 0x089f7c00, 1) },
    .{ "ldlarh", en(.ordered, 0x48df7c00, 1) },
    .{ "stllrh", en(.ordered, 0x489f7c00, 1) },
    .{ "ldapr", en(.ordered, 0xb8bfc000, 0) },
    .{ "ldaprb", en(.ordered, 0x38bfc000, 1) },
    .{ "ldaprh", en(.ordered, 0x78bfc000, 1) },
    .{ "ld64b", en(.ls64, 0xf83fd000, 0) },
    .{ "st64b", en(.ls64, 0xf83f9000, 0) },
    .{ "stg", en(.tag, 0xd9200000, 0) },
    .{ "stzg", en(.tag, 0xd9600000, 0) },
    .{ "st2g", en(.tag, 0xd9a00000, 0) },
    .{ "stz2g", en(.tag, 0xd9e00000, 0) },
    .{ "ldg", en(.ldg, 0xd9600000, 0) },
    .{ "addg", en(.addg, 0x91800000, 0) },
    .{ "subg", en(.addg, 0xd1800000, 0) },
    .{ "stzgm", en(.tag_multiple, 0xd9200000, 0) },
    .{ "stgm", en(.tag_multiple, 0xd9a00000, 0) },
    .{ "ldgm", en(.tag_multiple, 0xd9e00000, 0) },

    .{ "fabs", en(.fp1, 0x1e20c000, 0) },
    .{ "fneg", en(.fp1, 0x1e214000, 0) },
    .{ "fsqrt", en(.fp1, 0x1e21c000, 0) },
    .{ "frintn", en(.fp1, 0x1e244000, 0) },
    .{ "frintp", en(.fp1, 0x1e24c000, 0) },
    .{ "frintm", en(.fp1, 0x1e254000, 0) },
    .{ "frintz", en(.fp1, 0x1e25c000, 0) },
    .{ "frinta", en(.fp1, 0x1e264000, 0) },
    .{ "frintx", en(.fp1, 0x1e274000, 0) },
    .{ "frinti", en(.fp1, 0x1e27c000, 0) },
    .{ "frint32z", en(.fp1, 0x1e284000, 1) },
    .{ "frint32x", en(.fp1, 0x1e28c000, 1) },
    .{ "frint64z", en(.fp1, 0x1e294000, 1) },
    .{ "frint64x", en(.fp1, 0x1e29c000, 1) },
    .{ "fmul", en(.fp2, 0x1e200800, 0) },
    .{ "fdiv", en(.fp2, 0x1e201800, 0) },
    .{ "fadd", en(.fp2, 0x1e202800, 0) },
    .{ "fsub", en(.fp2, 0x1e203800, 0) },
    .{ "fmax", en(.fp2, 0x1e204800, 0) },
    .{ "fmin", en(.fp2, 0x1e205800, 0) },
    .{ "fmaxnm", en(.fp2, 0x1e206800, 0) },
    .{ "fminnm", en(.fp2, 0x1e207800, 0) },
    .{ "fnmul", en(.fp2, 0x1e208800, 0) },
    .{ "fmadd", en(.fp3, 0x1f000000, 0) },
    .{ "fmsub", en(.fp3, 0x1f008000, 0) },
    .{ "fnmadd", en(.fp3, 0x1f200000, 0) },
    .{ "fnmsub", en(.fp3, 0x1f208000, 0) },
    .{ "fcvt", en(.fcvt, 0x1e224000, 0) },
    .{ "fcmp", en(.fcmp, 0x1e202000, 0) },
    .{ "fcmpe", en(.fcmp, 0x1e202010, 0) },
    .{ "fccmp", en(.fccmp, 0x1e200400, 0) },
    .{ "fccmpe", en(.fccmp, 0x1e200410, 0) },
    .{ "fcsel", en(.fcsel, 0x1e200c00, 0) },
    .{ "fmov", en(.fmov, 0, 0) },
    .{ "fcvtns", en(.fp_int, 0x1e200000, 0) },
    .{ "fcvtnu", en(.fp_int, 0x1e210000, 0) },
    .{ "fcvtas", en(.fp_int, 0x1e240000, 0) },
    .{ "fcvtau", en(.fp_int, 0x1e250000, 0) },
    .{ "fcvtps", en(.fp_int, 0x1e280000, 0) },
    .{ "fcvtpu", en(.fp_int, 0x1e290000, 0) },
    .{ "fcvtms", en(.fp_int, 0x1e300000, 0) },
    .{ "fcvtmu", en(.fp_int, 0x1e310000, 0) },
    .{ "fcvtzs", en(.fp_int, 0x1e380000, 1) },
    .{ "fcvtzu", en(.fp_int, 0x1e390000, 1) },
    .{ "scvtf", en(.int_fp, 0x1e220000, 0) },
    .{ "ucvtf", en(.int_fp, 0x1e230000, 0) },
    .{ "fjcvtzs", en(.fjcvtzs, 0x1e7e0000, 0) },
    .{ "bfcvt", en(.bfcvt, 0x1e634000, 0) },
});

/// Where a place to jump to or to load from stands.
fn labelAt(name: []const u8) ?usize {
    const known = [_]struct { []const u8, usize }{
        .{ "b", 0 },     .{ "bl", 0 },   .{ "cbz", 1 }, .{ "cbnz", 1 }, .{ "tbz", 2 }, .{ "tbnz", 2 },
        .{ "adr", 1 },   .{ "adrp", 1 }, .{ "ldr", 1 }, .{ "ldrsw", 1 }, .{ "prfm", 1 },
    };
    for (known) |k| if (eql(u8, k[0], name)) return k[1];
    if (startsWith(u8, name, "b.") or startsWith(u8, name, "bc.")) return 0;
    // beq
    return if (name.len == 3 and name[0] == 'b' and condition(name[1..]) != null) 0 else null;
}

pub fn instruction(a: *Asm, word: []const u8, l: *Lex) Error!void {
    var buf: [32]u8 = undefined;
    if (word.len > buf.len) return a.unsupported("unknown instruction '{s}'", .{word});
    const full = lower(word, &buf);
    if (try sve.instruction(a, full, l)) return;
    var i: Inst = .{ .a = a, .name = full };
    const label = labelAt(full);
    while (!l.done()) {
        if (i.n == i.ops.len) return a.fail("too many operands", .{});
        const c = l.peek();
        i.ops[i.n] = if (label == i.n and c != '[' and c != '=') blk: {
            _ = l.eat('#');
            break :blk try immediate(a, try expression(a, l));
        } else try operand(a, l);
        i.n += 1;
        if (!l.eat(',')) break;
    }
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});

    // b.eq and beq
    if (full[0] == 'b' and full.len >= 3) {
        const t = if (startsWith(u8, full, "b.")) full[2..] else if (startsWith(u8, full, "bc.")) full[3..] else full[1..];
        if (t.len == 2) if (condition(t)) |c| {
            try i.count(1, 1);
            return jump(&i, 0x5400_0000 | c | (if (full[1] == 'c' and full[2] == '.') @as(u32, 0x10) else 0), .a_b19, 0);
        };
    }
    // Apple's add.4s v0, v1, v2
    if (std.mem.indexOfScalar(u8, full, '.')) |p| {
        i.arr = arrangement(full[p + 1 ..]) orelse return a.unsupported("unknown instruction '{s}'", .{full});
        i.name = full[0..p];
    }
    const has_vector = for (i.ops[0..i.n]) |*o| {
        if (o.kind == .vec or o.kind == .list) break true;
    } else false;
    const x = map.get(i.name);
    if (x == null) if (try atomic(&i)) |w| return i.emit(w);
    const convert = i.isFloat(0) and i.isFloat(1) and x != null and switch (x.?.f) {
        .fp_int, .int_fp, .add_sub, .neg, .one => true,
        else => false,
    };
    if (has_vector or i.arr != .none or x == null or convert) {
        if (try simd.encode(&i)) |w| return i.emit(w);
        if (x == null and !simd.known(i.name)) return a.unsupported("unknown instruction '{s}'", .{i.name});
        return i.bad();
    }
    return encode(&i, x.?);
}

fn encode(i: *Inst, x: E) Error!void {
    const o = &i.ops;
    switch (x.f) {
        .add_sub => {
            try i.count(3, 4);
            return addSub(i, x.b, 0, 1, 2);
        },
        .cmp => {
            try i.count(2, 3);
            return addSub(i, x.b, null, 0, 1);
        },
        .neg => {
            try i.count(2, 3);
            const sf = try i.wide(0);
            const c = o[0].class;
            return i.emit(x.b | sf | try i.reg(0, c) | (try i.reg(1, c) << 16) | try shifted(i, 2, c, false));
        },
        .logic => {
            try i.count(3, 4);
            return logic(i, x.b, 0, 1, 2);
        },
        .tst => {
            try i.count(2, 3);
            return logic(i, x.b, null, 0, 1);
        },
        .mvn => {
            try i.count(2, 3);
            const c = o[0].class;
            return i.emit(0x2a2003e0 | try i.wide(0) | try i.reg(0, c) | (try i.reg(1, c) << 16) | try shifted(i, 2, c, true));
        },
        .mov => return move(i),
        .mov_wide => return moveWide(i, x.b),
        .carry => {
            try i.count(3, 3);
            return i.emit(x.b | try i.wide(0) | try three(i, 0, 1, 2, o[0].class));
        },
        .ngc => {
            try i.count(2, 2);
            const c = o[0].class;
            return i.emit(x.b | try i.wide(0) | try i.reg(0, c) | (try i.reg(1, c) << 16));
        },
        .mul_add => {
            try i.count(4, 4);
            const c = o[0].class;
            return i.emit(x.b | try i.wide(0) | try three(i, 0, 1, 2, c) | (try i.reg(3, c) << 10));
        },
        .mul, .two => {
            try i.count(3, 3);
            if (x.f == .two and x.b & 0x4000 != 0 and o[2].kind != .reg) return minMax(i, x.b);
            return i.emit(x.b | try i.wide(0) | try three(i, 0, 1, 2, o[0].class));
        },
        .mul_long, .mul_long3 => {
            const four = x.f == .mul_long3;
            try i.count(if (four) 4 else 3, if (four) 4 else 3);
            var w = x.b | try i.reg(0, .x) | (try i.reg(1, .w) << 5) | (try i.reg(2, .w) << 16);
            if (four) w |= try i.reg(3, .x) << 10;
            return i.emit(w);
        },
        .mul_high => {
            try i.count(3, 3);
            return i.emit(x.b | try three(i, 0, 1, 2, .x));
        },
        .shift => {
            try i.count(3, 3);
            const sf = try i.wide(0);
            const c = o[0].class;
            if (o[2].kind == .reg) return i.emit(x.b | sf | try three(i, 0, 1, 2, c));
            const bits: u32 = if (sf != 0) 64 else 32;
            const s = try i.num(2, 0, bits - 1);
            const d = try i.reg(0, c);
            const n = try i.reg(1, c);
            const nn: u32 = if (sf != 0) 0x40_0000 else 0;
            return i.emit(switch (x.c) {
                0 => 0x5300_0000 | sf | nn | (((bits - s) % bits) << 16) | ((bits - 1 - s) << 10) | (n << 5) | d,
                1, 2 => (if (x.c == 1) @as(u32, 0x5300_0000) else 0x1300_0000) | sf | nn | (s << 16) | ((bits - 1) << 10) | (n << 5) | d,
                else => 0x1380_0000 | sf | nn | (n << 16) | (s << 10) | (n << 5) | d,
            });
        },
        .crc, .crc_x => {
            try i.count(3, 3);
            return i.emit(x.b | try i.reg(0, .w) | (try i.reg(1, .w) << 5) | (try i.reg(2, if (x.f == .crc) .w else .x) << 16));
        },
        .pacga => {
            try i.count(3, 3);
            return i.emit(x.b | try i.reg(0, .x) | (try i.reg(1, .x) << 5) | (try i.regSp(2, .x) << 16));
        },
        .subp => {
            try i.count(3, 3);
            return i.emit(x.b | try i.reg(0, .x) | (try i.regSp(1, .x) << 5) | (try i.regSp(2, .x) << 16));
        },
        .cmpp => {
            try i.count(2, 2);
            return i.emit(x.b | (try i.regSp(0, .x) << 5) | (try i.regSp(1, .x) << 16));
        },
        .irg => {
            try i.count(2, 3);
            return i.emit(x.b | try i.regSp(0, .x) | (try i.regSp(1, .x) << 5) | ((if (i.n == 3) try i.reg(2, .x) else 31) << 16));
        },
        .gmi => {
            try i.count(3, 3);
            return i.emit(x.b | try i.reg(0, .x) | (try i.regSp(1, .x) << 5) | (try i.reg(2, .x) << 16));
        },
        .one => {
            try i.count(2, 2);
            const sf = try i.wide(0);
            const c = o[0].class;
            return i.emit(x.b | sf | (if (sf != 0) x.c else 0) | try i.reg(0, c) | (try i.reg(1, c) << 5));
        },
        .one_x => {
            try i.count(2, 2);
            return i.emit(x.b | try i.reg(0, .x) | (try i.reg(1, .x) << 5));
        },
        .pac => {
            try i.count(2, 2);
            return i.emit(x.b | try i.reg(0, .x) | (try i.regSp(1, .x) << 5));
        },
        .pac_z => {
            try i.count(1, 1);
            return i.emit(x.b | try i.reg(0, .x));
        },
        .bitfield, .sbfiz, .sbfx, .bfc => {
            const clear = x.f == .bfc;
            const k: usize = if (clear) 1 else 2;
            try i.count(k + 2, k + 2);
            const sf = try i.wide(0);
            const c = o[0].class;
            const bits: u32 = if (sf != 0) 64 else 32;
            var w = x.b | sf | (if (sf != 0) @as(u32, 0x40_0000) else 0) | try i.reg(0, c);
            if (!clear) w |= try i.reg(1, c) << 5;
            const p = try i.num(k, 0, bits - 1);
            if (x.f == .bitfield) return i.emit(w | (p << 16) | (try i.num(3, 0, bits - 1) << 10));
            const width = try i.num(k + 1, 1, bits - p);
            return i.emit(if (x.f == .sbfx) w | (p << 16) | ((p + width - 1) << 10) else w | (((bits - p) % bits) << 16) | ((width - 1) << 10));
        },
        .sxt => {
            try i.count(2, 2);
            const sf = try i.wide(0);
            // The upper half is zero either way.
            const signed = x.b == 0x1300_0000;
            if (x.c == 31 and signed and sf == 0) return i.bad();
            const n = if (i.isGeneral(1) and o[1].class == .x and sf != 0) try i.reg(1, .x) else try i.reg(1, .w);
            const wide = sf != 0 and (signed or x.c == 31);
            return i.emit(x.b | (if (wide) @as(u32, 0x8040_0000) else 0) | (x.c << 10) | (n << 5) | try i.reg(0, o[0].class));
        },
        .extr => {
            try i.count(4, 4);
            const sf = try i.wide(0);
            return i.emit(x.b | sf | (if (sf != 0) @as(u32, 0x40_0000) else 0) | try three(i, 0, 1, 2, o[0].class) | (try i.num(3, 0, if (sf != 0) 63 else 31) << 10));
        },
        .csel => {
            try i.count(4, 4);
            return i.emit(x.b | try i.wide(0) | try three(i, 0, 1, 2, o[0].class) | (try conditionAt(i, 3) << 12));
        },
        .cset => {
            try i.count(2, 2);
            const cc = try conditionAt(i, 1);
            if (cc >= 14) return i.bad();
            return i.emit(x.b | try i.wide(0) | try i.reg(0, o[0].class) | ((cc ^ 1) << 12));
        },
        .cinc => {
            try i.count(3, 3);
            const cc = try conditionAt(i, 2);
            if (cc >= 14) return i.bad();
            const n = try i.reg(1, o[0].class);
            return i.emit(x.b | try i.wide(0) | try i.reg(0, o[0].class) | (n << 5) | (n << 16) | ((cc ^ 1) << 12));
        },
        .ccmp => {
            try i.count(4, 4);
            const c = o[0].class;
            var w = x.b | try i.wide(0) | (try i.reg(0, c) << 5) | try i.num(2, 0, 15) | (try conditionAt(i, 3) << 12);
            if (o[1].kind == .reg) w |= try i.reg(1, c) << 16 else w |= 0x800 | (try i.num(1, 0, 31) << 16);
            return i.emit(w);
        },
        .adr, .adrp => {
            try i.count(2, 2);
            const page = x.f == .adrp;
            const w = x.b | try i.reg(0, .x);
            if (o[1].kind != .imm) return i.bad();
            if (o[1].val) |v| {
                // A number is the distance itself.
                if (page and v & 0xfff != 0) return i.a.fail("{d} is no distance between pages", .{v});
                const d = if (page) v >> 12 else v;
                if (d < -(1 << 20) or d >= (1 << 20)) return i.a.fail("{d} is too far away", .{v});
                return i.emit(w | split21(d));
            }
            return i.emitFix(w, if (page) .a_adrp else .a_adr, o[1].expr, 0);
        },
        .b => {
            try i.count(1, 1);
            return jump(i, x.b, if (x.c != 0) .a_bl26 else .a_b26, 0);
        },
        .cbz => {
            try i.count(2, 2);
            return jump(i, x.b | try i.wide(0) | try i.reg(0, o[0].class), .a_b19, 1);
        },
        .tbz => {
            try i.count(3, 3);
            const c = o[0].class;
            const sf = try i.wide(0);
            const bit = try i.num(1, 0, if (sf != 0) 63 else 31);
            return jump(i, x.b | try i.reg(0, c) | ((bit & 31) << 19) | ((bit >> 5) << 31), .a_b14, 2);
        },
        .br, .braaz => {
            try i.count(1, 1);
            return i.emit(x.b | (try i.reg(0, .x) << 5));
        },
        .ret => {
            try i.count(0, 1);
            return i.emit(x.b | ((if (i.n == 1) try i.reg(0, .x) else 30) << 5));
        },
        .braa => {
            try i.count(2, 2);
            return i.emit(x.b | (try i.reg(0, .x) << 5) | try i.regSp(1, .x));
        },
        .fixed => {
            try i.count(0, 0);
            return i.emit(x.b);
        },
        .hint => {
            try i.count(1, 1);
            return i.emit(x.b | (try i.num(0, 0, 127) << 5));
        },
        .bti => {
            try i.count(0, 1);
            if (i.n == 0) return i.emit(x.b);
            const names = [_][]const u8{ "", "c", "j", "jc" };
            for (names[1..], 1..) |t, k| if (o[0].kind == .word and std.ascii.eqlIgnoreCase(t, o[0].word)) return i.emit(x.b | (@as(u32, @intCast(k)) << 6));
            return i.bad();
        },
        .word_hint => {
            try i.count(1, 1);
            if (o[0].kind != .word or !std.ascii.eqlIgnoreCase(o[0].word, if (x.c != 0) "dsync" else "csync")) return i.bad();
            return i.emit(x.b);
        },
        .clrex => {
            try i.count(0, 1);
            return i.emit(x.b | ((if (i.n == 1) try i.num(0, 0, 15) else 15) << 8));
        },
        .dsb, .isb => {
            try i.count(if (x.f == .isb) 0 else 1, 1);
            const names = [_][]const u8{ "", "oshld", "oshst", "osh", "", "nshld", "nshst", "nsh", "", "ishld", "ishst", "ish", "", "ld", "st", "sy" };
            var c: u32 = 15;
            if (i.n == 1) c = if (o[0].kind != .word) try i.num(0, 0, 15) else for (names, 0..) |t, k| {
                if (t.len > 0 and std.ascii.eqlIgnoreCase(t, o[0].word)) break @intCast(k);
            } else return i.bad();
            return i.emit(x.b | (c << 8));
        },
        .exception => {
            try i.count(1, 1);
            return i.emit(x.b | (try i.num(0, 0, 0xffff) << 5));
        },
        .dcps => {
            try i.count(0, 1);
            return i.emit(x.b | ((if (i.n == 1) try i.num(0, 0, 0xffff) else 0) << 5));
        },
        .udf => {
            try i.count(1, 1);
            return i.emit(try i.num(0, 0, 0xffff));
        },
        .mrs => {
            try i.count(2, 2);
            return i.emit(0xd530_0000 | (try systemRegister(i, 1) << 5) | try i.reg(0, .x));
        },
        .msr => {
            try i.count(2, 2);
            if (o[1].kind == .reg) return i.emit(0xd510_0000 | (try systemRegister(i, 0) << 5) | try i.reg(1, .x));
            const states = [_]struct { []const u8, u32, u32 }{
                .{ "spsel", 0, 5 },   .{ "daifset", 3, 6 }, .{ "daifclr", 3, 7 }, .{ "uao", 0, 3 },
                .{ "pan", 0, 4 },     .{ "dit", 3, 2 },     .{ "ssbs", 3, 1 },    .{ "tco", 3, 4 },
            };
            if (o[0].kind != .word) return i.bad();
            for (states) |s| if (std.ascii.eqlIgnoreCase(s[0], o[0].word))
                return i.emit(0xd500_401f | (s[1] << 16) | (try i.num(1, 0, 15) << 8) | (s[2] << 5));
            return i.bad();
        },
        .sys => {
            try i.count(4, 5);
            return i.emit(x.b | (try i.num(0, 0, 7) << 16) | (try crossed(i, 1) << 12) | (try crossed(i, 2) << 8) | (try i.num(3, 0, 7) << 5) |
                (if (i.n == 5) try i.reg(4, .x) else 31));
        },
        .sysl => {
            try i.count(5, 5);
            return i.emit(x.b | (try i.num(1, 0, 7) << 16) | (try crossed(i, 2) << 12) | (try crossed(i, 3) << 8) | (try i.num(4, 0, 7) << 5) | try i.reg(0, .x));
        },
        .sys_alias => {
            try i.count(1, 2);
            if (o[0].kind != .word) return i.bad();
            const table: []const SysOp = switch (x.b) {
                0 => &dc_ops,
                1 => &ic_ops,
                2 => &at_ops,
                else => &tlbi_ops,
            };
            for (table) |t| if (std.ascii.eqlIgnoreCase(t[0], o[0].word))
                return i.emit(0xd508_0000 | (@as(u32, t[1]) << 5) | (if (i.n == 2) try i.reg(1, .x) else 31));
            return i.a.unsupported("unknown operation '{s} {s}'", .{ i.name, o[0].word });
        },
        .gcs => {
            try i.count(1, 1);
            return i.emit(x.b | try i.reg(0, .x));
        },
        .gcs_optional => {
            try i.count(0, 1);
            return i.emit(x.b | (if (i.n == 1) try i.reg(0, .x) else 31));
        },
        .gcs_store => {
            try i.count(2, 2);
            return i.emit(x.b | try i.reg(0, .x) | (try base(i, 1) << 5));
        },
        .chkfeat => {
            try i.count(1, 1);
            if (try i.reg(0, .x) != 16) return i.a.fail("chkfeat works only with x16", .{});
            return i.emit(x.b);
        },
        .wait_time => {
            try i.count(1, 1);
            return i.emit(x.b | try i.reg(0, .x));
        },
        .setf => {
            try i.count(1, 1);
            return i.emit(x.b | (try i.reg(0, .w) << 5));
        },
        .rmif => {
            try i.count(3, 3);
            return i.emit(x.b | (try i.reg(0, .x) << 5) | (try i.num(1, 0, 63) << 15) | try i.num(2, 0, 15));
        },
        .ldr, .ldr_part, .ldrs, .ldrsw, .ldur, .ldtr, .prfm, .ldapur => return loadStore(i, x),
        .ldraa => {
            try i.count(2, 2);
            const m = &o[1];
            if (m.kind != .mem or m.offset == .reg) return i.bad();
            const v = if (m.offset == .none) 0 else m.val orelse return i.bad();
            if (v < -4096 or v > 4088 or @rem(v, 8) != 0) return i.a.fail("the offset {d} cannot be used here", .{v});
            const s: u32 = @as(u32, @truncate(@as(u64, @bitCast(@divTrunc(v, 8))))) & 0x3ff;
            return i.emit(x.b | ((s >> 9) << 22) | ((s & 0x1ff) << 12) | (@as(u32, @intFromBool(m.pre)) << 11) | (@as(u32, m.num) << 5) | try i.reg(0, .x));
        },
        .ldp, .ldpsw, .stgp => return pair(i, x),
        .exclusive, .ordered => {
            try i.count(2, 2);
            return i.emit(x.b | try sized(i, 0, x.c != 0) | try i.reg(0, o[0].class) | (try base(i, 1) << 5));
        },
        .store_exclusive => {
            try i.count(3, 3);
            return i.emit(x.b | try sized(i, 1, x.c != 0) | (try i.reg(0, .w) << 16) | try i.reg(1, o[1].class) | (try base(i, 2) << 5));
        },
        .exclusive_pair => {
            try i.count(3, 3);
            const c = o[0].class;
            return i.emit(x.b | try sized(i, 0, false) | try i.reg(0, c) | (try i.reg(1, c) << 10) | (try base(i, 2) << 5));
        },
        .store_exclusive_pair => {
            try i.count(4, 4);
            const c = o[1].class;
            return i.emit(x.b | try sized(i, 1, false) | (try i.reg(0, .w) << 16) | try i.reg(1, c) | (try i.reg(2, c) << 10) | (try base(i, 3) << 5));
        },
        .ls64 => {
            try i.count(2, 2);
            const t = try i.reg(0, .x);
            if (t % 2 != 0 or t > 22) return i.bad();
            return i.emit(x.b | t | (try base(i, 1) << 5));
        },
        .tag => {
            try i.count(2, 3);
            const m = &o[1];
            if (m.kind != .mem or m.offset == .reg or (i.n == 3 and m.offset != .none)) return i.bad();
            const v = if (i.n == 3) try i.constant(2) else if (m.offset == .none) 0 else m.val orelse return i.bad();
            if (v < -4096 or v > 4080 or @rem(v, 16) != 0) return i.a.fail("the offset {d} cannot be used here", .{v});
            const s = @as(u32, @truncate(@as(u64, @bitCast(@divTrunc(v, 16))))) & 0x1ff;
            const how: u32 = if (i.n == 3) 1 else if (m.pre) 3 else 2;
            return i.emit(x.b | (s << 12) | (how << 10) | (@as(u32, m.num) << 5) | try i.regSp(0, .x));
        },
        .ldg => {
            try i.count(2, 2);
            const m = &o[1];
            if (m.kind != .mem or m.offset == .reg or m.pre) return i.bad();
            const v = if (m.offset == .none) 0 else m.val orelse return i.bad();
            if (v < -4096 or v > 4080 or @rem(v, 16) != 0) return i.a.fail("the offset {d} cannot be used here", .{v});
            return i.emit(x.b | ((@as(u32, @truncate(@as(u64, @bitCast(@divTrunc(v, 16))))) & 0x1ff) << 12) | (@as(u32, m.num) << 5) | try i.reg(0, .x));
        },
        .addg => {
            try i.count(4, 4);
            const v = try i.num(2, 0, 1008);
            if (v % 16 != 0) return i.bad();
            return i.emit(x.b | ((v / 16) << 16) | (try i.num(3, 0, 15) << 10) | (try i.regSp(1, .x) << 5) | try i.regSp(0, .x));
        },
        .tag_multiple => {
            try i.count(2, 2);
            return i.emit(x.b | try i.reg(0, .x) | (try base(i, 1) << 5));
        },
        .fp1 => {
            try i.count(2, 2);
            const c = o[0].class;
            const t = try precision(i, 0);
            // The ones of 8.5 have no form for halves.
            if (x.c != 0 and c == .h) return i.bad();
            return i.emit(x.b | t | try i.reg(0, c) | (try i.reg(1, c) << 5));
        },
        .fp2 => {
            try i.count(3, 3);
            return i.emit(x.b | try precision(i, 0) | try three(i, 0, 1, 2, o[0].class));
        },
        .fp3 => {
            try i.count(4, 4);
            const c = o[0].class;
            return i.emit(x.b | try precision(i, 0) | try three(i, 0, 1, 2, c) | (try i.reg(3, c) << 10));
        },
        .fcvt => {
            try i.count(2, 2);
            const from = try precision(i, 1);
            const to = try precision(i, 0);
            if (from == to) return i.bad();
            const n: u32 = switch (o[0].class) {
                .s => 0,
                .d => 1,
                else => 3,
            };
            return i.emit(x.b | from | (n << 15) | try i.reg(0, o[0].class) | (try i.reg(1, o[1].class) << 5));
        },
        .fcmp => {
            try i.count(2, 2);
            const w = x.b | try precision(i, 0) | (try i.reg(0, o[0].class) << 5);
            if (o[1].kind == .reg) return i.emit(w | (try i.reg(1, o[0].class) << 16));
            if (!isZero(&o[1])) return i.bad();
            return i.emit(w | 8);
        },
        .fccmp => {
            try i.count(4, 4);
            const c = o[0].class;
            return i.emit(x.b | try precision(i, 0) | (try i.reg(0, c) << 5) | (try i.reg(1, c) << 16) | try i.num(2, 0, 15) | (try conditionAt(i, 3) << 12));
        },
        .fcsel => {
            try i.count(4, 4);
            return i.emit(x.b | try precision(i, 0) | try three(i, 0, 1, 2, o[0].class) | (try conditionAt(i, 3) << 12));
        },
        .fmov => {
            try i.count(2, 2);
            if (i.isFloat(0) and i.isFloat(1)) {
                const c = o[0].class;
                return i.emit(0x1e20_4000 | try precision(i, 0) | try i.reg(0, c) | (try i.reg(1, c) << 5));
            }
            if (i.isFloat(0) and i.isGeneral(1)) return i.emit(0x1e27_0000 | try cross(i, 0, 1) | try i.reg(0, o[0].class) | (try i.reg(1, o[1].class) << 5));
            if (i.isGeneral(0) and i.isFloat(1)) return i.emit(0x1e26_0000 | try cross(i, 1, 0) | try i.reg(0, o[0].class) | (try i.reg(1, o[1].class) << 5));
            const t = try precision(i, 0);
            const f = try floatAt(i, 1);
            // Zero is no such number; the zero register has it.
            const zero: u32 = switch (o[0].class) {
                .s => 0x1e27_03e0,
                .d => 0x9e67_03e0,
                else => 0x1ee7_03e0,
            };
            if (f == 0 and !std.math.signbit(f)) return i.emit(zero | try i.reg(0, o[0].class));
            const v = floatImm(f) orelse return i.a.fail("fmov cannot hold this number", .{});
            return i.emit(0x1e20_1000 | t | (@as(u32, v) << 13) | try i.reg(0, o[0].class));
        },
        .fp_int => {
            try i.count(2, if (x.c != 0) 3 else 2);
            const sf = try i.wide(0);
            const w = sf | try precision(i, 1) | try i.reg(0, o[0].class) | (try i.reg(1, o[1].class) << 5);
            if (i.n == 2) return i.emit(x.b | w);
            // With a point: another row of the table.
            return i.emit((x.b & ~@as(u32, 0x20_0000)) | w | ((64 - try i.num(2, 1, if (sf != 0) 64 else 32)) << 10));
        },
        .int_fp => {
            try i.count(2, 3);
            const sf = try i.wide(1);
            const w = sf | try precision(i, 0) | try i.reg(0, o[0].class) | (try i.reg(1, o[1].class) << 5);
            if (i.n == 2) return i.emit(x.b | w);
            return i.emit((x.b & ~@as(u32, 0x20_0000)) | w | ((64 - try i.num(2, 1, if (sf != 0) 64 else 32)) << 10));
        },
        .fjcvtzs => {
            try i.count(2, 2);
            return i.emit(x.b | try i.reg(0, .w) | (try i.reg(1, .d) << 5));
        },
        .bfcvt => {
            try i.count(2, 2);
            return i.emit(x.b | try i.reg(0, .h) | (try i.reg(1, .s) << 5));
        },
    }
}

fn three(i: *const Inst, d: usize, n: usize, m: usize, c: Class) Error!u32 {
    return try i.reg(d, c) | (try i.reg(n, c) << 5) | (try i.reg(m, c) << 16);
}
/// smax w0, w1, #3
fn minMax(i: *const Inst, b: u32) Error!void {
    const c = i.ops[0].class;
    const unsigned = b & 0x400 != 0;
    const v = if (unsigned) try i.num(2, 0, 255) else try i.num(2, -128, 127);
    // smax 0, umax 1, smin 2, umin 3
    return i.emit(0x11c0_0000 | try i.wide(0) | (((b >> 10) & 3) << 18) | ((v & 0xff) << 10) | try i.reg(0, c) | (try i.reg(1, c) << 5));
}
fn shifted(i: *const Inst, k: usize, c: Class, ror: bool) Error!u32 {
    if (k >= i.n) return 0;
    const o = &i.ops[k];
    if (o.kind != .shift or o.op > @as(u8, if (ror) 3 else 2)) return i.bad();
    const n = o.amount.?;
    if (n > @as(u8, if (c == .x) 63 else 31)) return i.a.fail("a register cannot be shifted by {d}", .{n});
    return (@as(u32, o.op) << 22) | (@as(u32, n) << 10);
}
/// Bits 5 to 23 and 29, 30 of adr and adrp.
fn split21(d: i64) u32 {
    const u: u32 = @truncate(@as(u64, @bitCast(d)));
    return ((u & 3) << 29) | (((u >> 2) & 0x7_ffff) << 5);
}

fn addSub(i: *Inst, bits: u32, d: ?usize, n: usize, m: usize) Error!void {
    const o = &i.ops;
    const first = d orelse n;
    const sf = try i.wide(first);
    const c = o[first].class;
    const flags = bits & 0x2000_0000 != 0;
    const tail: ?*const Operand = if (i.n > m + 1) &o[m + 1] else null;
    if (o[m].kind == .word or o[m].kind == .imm) {
        try i.symbolic(m);
        const rd = if (d) |k| (if (flags) try i.reg(k, c) else try i.regSp(k, c)) else 31;
        const rn = try i.regSp(n, c);
        var w = 0x1100_0000 | bits | sf | (rn << 5) | rd;
        var high = false;
        if (tail) |t| {
            if (t.kind != .shift or t.op != 0 or (t.amount.? != 0 and t.amount.? != 12)) return i.bad();
            high = t.amount.? == 12;
        }
        if (o[m].val) |v0| {
            var v = v0;
            if (v < 0) {
                v = 0 -% v;
                w ^= 0x4000_0000;
            }
            if (!high and v > 0xfff and v & 0xfff == 0 and v <= 0xfff000) {
                v >>= 12;
                high = true;
            }
            if (v < 0 or v > 0xfff) return i.a.fail("'{s}' cannot hold the number {d}", .{ i.name, v0 });
            return i.emit(w | (@as(u32, @intCast(v)) << 10) | (if (high) @as(u32, 0x40_0000) else 0));
        }
        switch (o[m].mod) {
            .tprel_hi12, .dtprel_hi12, .secrel_hi12 => high = true,
            else => {},
        }
        return i.emitFix(w | (if (high) @as(u32, 0x40_0000) else 0), .a_add, o[m].expr, 0);
    }
    if (!i.isGeneral(m)) return i.bad();
    const stack = (d != null and o[d.?].sp) or o[n].sp;
    if (stack or (tail != null and tail.?.kind == .extend) or o[m].class != c) {
        // The extended form, where 31 is the stack pointer.
        const rd = if (d) |k| (if (flags) try i.reg(k, c) else try i.regSp(k, c)) else 31;
        const rn = try i.regSp(n, c);
        var option: u32 = if (c == .x) 3 else 2;
        var by: u32 = 0;
        if (tail) |t| {
            if (t.kind == .extend) option = t.op else if (t.kind != .shift or t.op != 0) return i.bad();
            by = t.amount orelse 0;
        } else if (o[m].class != c) return i.bad();
        if (by > 4) return i.a.fail("a register can only be shifted by 0 to 4 here", .{});
        const mc: Class = if (c == .x and option & 3 == 3) .x else .w;
        // The size of the register says no more than the extension.
        const rm = if (o[m].class != mc and (c == .w or option & 3 == 3)) return i.bad() else try i.reg(m, o[m].class);
        return i.emit(0x0b20_0000 | bits | sf | (rm << 16) | (option << 13) | (by << 10) | (rn << 5) | rd);
    }
    const rd = if (d) |k| try i.reg(k, c) else 31;
    return i.emit(0x0b00_0000 | bits | sf | (try i.reg(m, c) << 16) | try shifted(i, m + 1, c, false) | (try i.reg(n, c) << 5) | rd);
}

fn logic(i: *Inst, bits: u32, d: ?usize, n: usize, m: usize) Error!void {
    const o = &i.ops;
    const first = d orelse n;
    const sf = try i.wide(first);
    const c = o[first].class;
    const rn = try i.reg(n, c) << 5;
    if (o[m].kind == .word or o[m].kind == .imm) {
        if (i.n != m + 1) return i.bad();
        const rd = if (d) |k| (if (bits & 0x6000_0000 == 0x6000_0000) try i.reg(k, c) else try i.regSp(k, c)) else 31;
        var v = try i.constant(m);
        // bic, orn, eon: the complement
        if (bits & 0x20_0000 != 0) v = ~v;
        if (sf == 0 and (v < -0x8000_0000 or v > 0xffff_ffff)) return i.a.fail("the number does not fit in 32 bits", .{});
        const k = bitmask(@bitCast(v), sf != 0) orelse return i.a.fail("'{s}' cannot hold the number {d}", .{ i.name, v });
        return i.emit(0x1200_0000 | (bits & 0x6000_0000) | sf | k | rn | rd);
    }
    const rd = if (d) |k| try i.reg(k, c) else 31;
    return i.emit(0x0a00_0000 | bits | sf | (try i.reg(m, c) << 16) | try shifted(i, m + 1, c, true) | rn | rd);
}

/// N, immr and imms in their places, or null when the number has no such form: a run of ones,
/// turned around, repeated in pieces of 2, 4, 8, 16, 32 or 64 bits.
pub fn bitmask(v0: u64, wide: bool) ?u32 {
    var v = v0;
    if (!wide) {
        v &= 0xffff_ffff;
        v |= v << 32;
    }
    if (v == 0 or v == ~@as(u64, 0)) return null;
    var size: u32 = 64;
    while (size > 2) : (size /= 2) {
        const half: u6 = @intCast(size / 2);
        const m = (@as(u64, 1) << half) - 1;
        if ((v & m) != ((v >> half) & m)) break;
    }
    const m: u64 = if (size == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(size)) - 1;
    const piece = v & m;
    const ones: u32 = @popCount(piece);
    const run = (@as(u64, 1) << @intCast(ones)) - 1;
    for (0..size) |r| {
        const turned = if (r == 0) run else ((run >> @intCast(r)) | (run << @intCast(size - r))) & m;
        if (turned != piece) continue;
        const imms = ((~(size * 2 - 1)) & 0x3f) | (ones - 1);
        return (@as(u32, @intFromBool(size == 64)) << 22) | (@as(u32, @intCast(r)) << 16) | (imms << 10);
    }
    return null;
}

fn move(i: *Inst) Error!void {
    try i.count(2, 2);
    const o = &i.ops;
    const sf = try i.wide(0);
    const c = o[0].class;
    if (o[1].kind == .reg) {
        if (!i.isGeneral(1)) return i.bad();
        if (o[0].sp or o[1].sp) return i.emit(0x1100_0000 | sf | (try i.regSp(1, c) << 5) | try i.regSp(0, c));
        return i.emit(0x2a00_03e0 | sf | (try i.reg(1, c) << 16) | try i.reg(0, c));
    }
    var v = try i.constant(1);
    if (sf == 0) {
        if (v < -0x8000_0000 or v > 0xffff_ffff) return i.a.fail("the number does not fit in 32 bits", .{});
        v &= 0xffff_ffff;
    }
    if (!o[0].sp) {
        const rd = try i.reg(0, c);
        if (wideNumber(@bitCast(v), sf != 0)) |w| return i.emit(0x5280_0000 | sf | w | rd);
        const inverted = if (sf != 0) ~v else ~v & 0xffff_ffff;
        if (wideNumber(@bitCast(inverted), sf != 0)) |w| return i.emit(0x1280_0000 | sf | w | rd);
    }
    const k = bitmask(@bitCast(v), sf != 0) orelse return i.a.fail("one mov cannot hold the number {d}", .{v});
    return i.emit(0x3200_03e0 | sf | k | o[0].num);
}
/// 16 bits with their place, when that is all there is.
fn wideNumber(v: u64, wide: bool) ?u32 {
    for (0..@as(usize, if (wide) 4 else 2)) |k| {
        const at: u6 = @intCast(k * 16);
        if (v & ~(@as(u64, 0xffff) << at) == 0) return (@as(u32, @intCast(k)) << 21) | (@as(u32, @intCast((v >> at) & 0xffff)) << 5);
    }
    return null;
}
fn moveWide(i: *Inst, b: u32) Error!void {
    try i.count(2, 3);
    const o = &i.ops;
    const sf = try i.wide(0);
    var w = b | sf | try i.reg(0, o[0].class);
    try i.symbolic(1);
    if (o[1].kind != .imm) return i.bad();
    if (i.n == 3) {
        if (o[2].kind != .shift or o[2].op != 0 or o[2].amount.? % 16 != 0 or o[2].amount.? > @as(u8, if (sf != 0) 48 else 16)) return i.bad();
        w |= @as(u32, o[2].amount.? / 16) << 21;
    }
    if (o[1].val != null) return i.emit(w | (try i.num(1, 0, 0xffff) << 5));
    const group: ?u32 = switch (o[1].mod) {
        .none => null,
        .abs_g0, .abs_g0_nc, .abs_g0_s, .prel_g0, .prel_g0_nc, .tprel_g0, .tprel_g0_nc, .dtprel_g0, .dtprel_g0_nc, .gottprel_g0_nc => 0,
        .abs_g1, .abs_g1_nc, .abs_g1_s, .prel_g1, .prel_g1_nc, .tprel_g1, .tprel_g1_nc, .dtprel_g1, .dtprel_g1_nc, .gottprel_g1 => 1,
        .abs_g2, .abs_g2_nc, .abs_g2_s, .prel_g2, .prel_g2_nc, .tprel_g2, .dtprel_g2 => 2,
        .abs_g3, .prel_g3 => 3,
        else => return i.bad(),
    };
    if (group) |g| {
        if (i.n == 3 or (g > 1 and sf == 0)) return i.bad();
        w |= g << 21;
    }
    return i.emitFix(w, .a_movw, o[1].expr, 0);
}

fn jump(i: *Inst, w: u32, kind: Fix, k: usize) Error!void {
    if (i.ops[k].kind != .imm) return i.bad();
    if (i.ops[k].val) |v| {
        // A number is the distance itself.
        return i.emit(w | try distance(i.a, kind, v));
    }
    return i.emitFix(w, kind, i.ops[k].expr, 0);
}
fn distance(a: *Asm, kind: Fix, v: i64) Error!u32 {
    if (@rem(v, 4) != 0) return a.fail("a jump over {d} bytes does not end at an instruction", .{v});
    const bits: u6 = switch (kind) {
        .a_b26, .a_bl26 => 26,
        .a_b14 => 14,
        .a_b9 => 9,
        else => 19,
    };
    const at: u5 = if (bits == 26) 0 else 5;
    const d = @divExact(v, 4);
    const lim = @as(i64, 1) << (bits - 1);
    if (d < -lim or d >= lim) return a.fail("the target is too far away", .{});
    const mask = (@as(u32, 1) << @intCast(bits)) - 1;
    return (@as(u32, @truncate(@as(u64, @bitCast(d)))) & mask) << at;
}

const SysOp = struct { []const u8, u14 };
fn sysOp(op1: u14, n: u14, m: u14, op2: u14) u14 {
    return (op1 << 11) | (n << 7) | (m << 3) | op2;
}
const dc_ops = [_]SysOp{
    .{ "ivac", sysOp(0, 7, 6, 1) },    .{ "isw", sysOp(0, 7, 6, 2) },      .{ "csw", sysOp(0, 7, 10, 2) },
    .{ "cisw", sysOp(0, 7, 14, 2) },   .{ "zva", sysOp(3, 7, 4, 1) },      .{ "cvac", sysOp(3, 7, 10, 1) },
    .{ "cvau", sysOp(3, 7, 11, 1) },   .{ "civac", sysOp(3, 7, 14, 1) },   .{ "cvap", sysOp(3, 7, 12, 1) },
    .{ "cvadp", sysOp(3, 7, 13, 1) },  .{ "gva", sysOp(3, 7, 4, 3) },      .{ "gzva", sysOp(3, 7, 4, 4) },
    .{ "igvac", sysOp(0, 7, 6, 3) },   .{ "igsw", sysOp(0, 7, 6, 4) },     .{ "cgvac", sysOp(3, 7, 10, 3) },
    .{ "cigvac", sysOp(3, 7, 14, 3) }, .{ "igdvac", sysOp(0, 7, 6, 5) },   .{ "cgdvac", sysOp(3, 7, 10, 5) },
    .{ "cigdvac", sysOp(3, 7, 14, 5) },
};
const ic_ops = [_]SysOp{
    .{ "ialluis", sysOp(0, 7, 1, 0) }, .{ "iallu", sysOp(0, 7, 5, 0) }, .{ "ivau", sysOp(3, 7, 5, 1) },
};
const at_ops = [_]SysOp{
    .{ "s1e1r", sysOp(0, 7, 8, 0) },  .{ "s1e1w", sysOp(0, 7, 8, 1) },  .{ "s1e0r", sysOp(0, 7, 8, 2) },
    .{ "s1e0w", sysOp(0, 7, 8, 3) },  .{ "s1e2r", sysOp(4, 7, 8, 0) },  .{ "s1e2w", sysOp(4, 7, 8, 1) },
    .{ "s1e3r", sysOp(6, 7, 8, 0) },  .{ "s1e3w", sysOp(6, 7, 8, 1) },  .{ "s12e1r", sysOp(4, 7, 8, 4) },
    .{ "s12e1w", sysOp(4, 7, 8, 5) }, .{ "s12e0r", sysOp(4, 7, 8, 6) }, .{ "s12e0w", sysOp(4, 7, 8, 7) },
    .{ "s1e1rp", sysOp(0, 7, 9, 0) }, .{ "s1e1wp", sysOp(0, 7, 9, 1) },
};
const tlbi_ops = [_]SysOp{
    .{ "vmalle1is", sysOp(0, 8, 3, 0) },    .{ "vae1is", sysOp(0, 8, 3, 1) },      .{ "aside1is", sysOp(0, 8, 3, 2) },
    .{ "vaae1is", sysOp(0, 8, 3, 3) },      .{ "vale1is", sysOp(0, 8, 3, 5) },     .{ "vaale1is", sysOp(0, 8, 3, 7) },
    .{ "vmalle1", sysOp(0, 8, 7, 0) },      .{ "vae1", sysOp(0, 8, 7, 1) },        .{ "aside1", sysOp(0, 8, 7, 2) },
    .{ "vaae1", sysOp(0, 8, 7, 3) },        .{ "vale1", sysOp(0, 8, 7, 5) },       .{ "vaale1", sysOp(0, 8, 7, 7) },
    .{ "vmalle1os", sysOp(0, 8, 1, 0) },    .{ "vae1os", sysOp(0, 8, 1, 1) },      .{ "aside1os", sysOp(0, 8, 1, 2) },
    .{ "vaae1os", sysOp(0, 8, 1, 3) },      .{ "vale1os", sysOp(0, 8, 1, 5) },     .{ "vaale1os", sysOp(0, 8, 1, 7) },
    .{ "alle2is", sysOp(4, 8, 3, 0) },      .{ "vae2is", sysOp(4, 8, 3, 1) },      .{ "alle1is", sysOp(4, 8, 3, 4) },
    .{ "vale2is", sysOp(4, 8, 3, 5) },      .{ "vmalls12e1is", sysOp(4, 8, 3, 6) }, .{ "alle2", sysOp(4, 8, 7, 0) },
    .{ "vae2", sysOp(4, 8, 7, 1) },         .{ "alle1", sysOp(4, 8, 7, 4) },       .{ "vale2", sysOp(4, 8, 7, 5) },
    .{ "vmalls12e1", sysOp(4, 8, 7, 6) },   .{ "alle3is", sysOp(6, 8, 3, 0) },     .{ "vae3is", sysOp(6, 8, 3, 1) },
    .{ "vale3is", sysOp(6, 8, 3, 5) },      .{ "alle3", sysOp(6, 8, 7, 0) },       .{ "vae3", sysOp(6, 8, 7, 1) },
    .{ "vale3", sysOp(6, 8, 7, 5) },        .{ "ipas2e1is", sysOp(4, 8, 0, 1) },   .{ "ipas2le1is", sysOp(4, 8, 0, 5) },
    .{ "ipas2e1", sysOp(4, 8, 4, 1) },      .{ "ipas2le1", sysOp(4, 8, 4, 5) },    .{ "rvae1is", sysOp(0, 8, 2, 1) },
    .{ "rvaae1is", sysOp(0, 8, 2, 3) },     .{ "rvale1is", sysOp(0, 8, 2, 5) },    .{ "rvaale1is", sysOp(0, 8, 2, 7) },
    .{ "rvae1", sysOp(0, 8, 6, 1) },        .{ "rvaae1", sysOp(0, 8, 6, 3) },      .{ "rvale1", sysOp(0, 8, 6, 5) },
    .{ "rvaale1", sysOp(0, 8, 6, 7) },
};

/// c7
fn crossed(i: *const Inst, k: usize) Error!u32 {
    if (k >= i.n or i.ops[k].kind != .word) return i.bad();
    const w = i.ops[k].word;
    if (w.len < 2 or (w[0] != 'c' and w[0] != 'C')) return i.bad();
    const n = small(w[1..]) orelse return i.bad();
    return if (n < 16) n else i.bad();
}
/// The 15 bits from op0's lower bit down to op2.
fn systemRegister(i: *const Inst, k: usize) Error!u32 {
    if (i.ops[k].kind != .word) return i.bad();
    var buf: [32]u8 = undefined;
    const w = lower(i.ops[k].word, &buf);
    var lo: usize = 0;
    var hi: usize = sysregs.list.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, sysregs.list[mid].name, w)) {
            .eq => return sysregs.list[mid].bits & 0x7fff,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    // s3_3_c13_c0_2
    if (w[0] == 's') {
        var it = std.mem.splitScalar(u8, w[1..], '_');
        var v: u32 = 0;
        const bits = [5]u5{ 2, 3, 4, 4, 3 };
        for (bits, 0..) |b, n| {
            var t = it.next() orelse break;
            if (n == 2 or n == 3) {
                if (t.len == 0 or t[0] != 'c') break;
                t = t[1..];
            }
            const x = small(t) orelse break;
            if (x >= @as(u32, 1) << b) break;
            v = (v << b) | x;
        } else if (it.next() == null and v >= 0x8000) return v & 0x7fff;
    }
    return i.a.unsupported("unknown system register '{s}'", .{i.ops[k].word});
}

/// `[x0]` alone.
fn base(i: *const Inst, k: usize) Error!u32 {
    if (k >= i.n or i.ops[k].kind != .mem) return i.bad();
    const m = &i.ops[k];
    if (m.pre or m.offset == .reg or (m.offset == .imm and (m.val orelse 1) != 0)) return i.bad();
    return m.num;
}
/// Bit 30 for an x register; `part`: a byte or a half, always in a w register.
fn sized(i: *const Inst, k: usize, part: bool) Error!u32 {
    const w = try i.wide(k);
    if (part) return if (w == 0) 0 else i.bad();
    return w >> 1;
}

fn loadStore(i: *Inst, x: E) Error!void {
    const o = &i.ops;
    try i.count(2, 3);
    // Bits 30 and 31, bit 26, bits 22 and 23, and log2 of the bytes.
    var size: u32 = 0;
    var v: u32 = 0;
    var opc: u32 = x.b;
    var log: u32 = 0;
    var t: u32 = 0;
    switch (x.f) {
        .ldr, .ldur, .ldtr, .ldapur => if (x.c == 9 or x.f == .ldr) {
            if (!i.isReg(0) or o[0].sp) return i.bad();
            t = o[0].num;
            switch (o[0].class) {
                .w => size = 2,
                .x => size = 3,
                .b, .h, .s, .d => |c| {
                    v = 1;
                    size = @backingInt(c) - @backingInt(Class.b);
                },
                .q => {
                    v = 1;
                    opc |= 2;
                },
            }
            log = if (o[0].class == .q) 4 else size;
            if (v != 0 and x.f != .ldr and x.f != .ldur) return i.bad();
        } else {
            size = x.c;
            log = size;
            if (x.b == 2) {
                // ldursb and its like
                t = try i.reg(0, if (x.c == 2 or (i.isGeneral(0) and o[0].class == .x)) .x else .w);
                if (o[0].class == .w) opc = 3;
            } else t = try i.reg(0, .w);
        },
        .ldr_part => {
            size = x.c;
            log = size;
            t = try i.reg(0, .w);
        },
        .ldrs => {
            size = x.c;
            log = size;
            opc = if (try i.wide(0) != 0) 2 else 3;
            t = try i.reg(0, o[0].class);
        },
        .ldrsw => {
            size = 2;
            log = 2;
            opc = 2;
            t = try i.reg(0, .x);
        },
        else => {
            size = 3;
            log = 3;
            opc = 2;
            t = try prefetch(i);
        },
    }
    const bits = (size << 30) | (v << 26) | (opc << 22) | t;
    const m = &o[1];
    if (m.kind == .literal) {
        if (x.f != .ldr or x.b == 0 or i.n != 2) return i.bad();
        return literal(i, bits, log);
    }
    if (m.kind == .imm) {
        if (i.n != 2 or (x.f != .ldrsw and x.f != .prfm and !(x.f == .ldr and x.b != 0)) or (x.f == .prfm and x.b != 0)) return i.bad();
        const w = try literalForm(i, x);
        return jump(i, w | t, .a_ldr19, 1);
    }
    if (m.kind != .mem) return i.bad();
    const rn = @as(u32, m.num) << 5;
    const unscaled: u32 = switch (x.f) {
        .ldur => 0x3800_0000,
        .ldtr => 0x3800_0800,
        .ldapur => 0x1900_0000,
        .prfm => if (x.b != 0) 0x3800_0000 else 0,
        else => 0,
    };
    if (i.n == 3 or m.pre) {
        if (unscaled != 0 or x.f == .prfm) return i.bad();
        if (i.n == 3 and m.offset != .none) return i.bad();
        const off = if (i.n == 3) try i.constant(2) else m.val orelse return i.a.unsupported("an address that changes needs an offset that is known here", .{});
        return i.emit(0x3800_0000 | bits | try nine(i, off) | (if (i.n == 3) @as(u32, 0x400) else 0xc00) | rn);
    }
    if (m.offset == .reg) {
        if (unscaled != 0) return i.bad();
        var s: u32 = 0;
        if (m.amount) |n| {
            if (n != 0 and n != log) return i.a.fail("the offset can be shifted by 0 or {d}, not by {d}", .{ log, n });
            // `lsl #0` of a byte counts as a shift.
            s = @intFromBool(n != 0 or (log == 0 and m.amount != null));
        }
        return i.emit(0x3820_0800 | bits | (@as(u32, m.rm) << 16) | (@as(u32, m.op) << 13) | (s << 12) | rn);
    }
    const off: i64 = if (m.offset == .none) 0 else m.val orelse {
        if (unscaled != 0) return i.bad();
        return i.emitFix(0x3900_0000 | bits | rn, .a_ldst, m.expr, @intCast(log));
    };
    if (unscaled != 0) return i.emit(unscaled | bits | try nine(i, off) | rn);
    const step = @as(i64, 1) << @intCast(log);
    if (off >= 0 and @rem(off, step) == 0 and @divExact(off, step) < 4096)
        return i.emit(0x3900_0000 | bits | (@as(u32, @intCast(@divExact(off, step))) << 10) | rn);
    return i.emit(0x3800_0000 | bits | try nine(i, off) | rn);
}
fn nine(i: *const Inst, off: i64) Error!u32 {
    if (off < -256 or off > 255) return i.a.fail("the offset {d} cannot be used here", .{off});
    return (@as(u32, @truncate(@as(u64, @bitCast(off)))) & 0x1ff) << 12;
}
fn literalForm(i: *const Inst, x: E) Error!u32 {
    if (x.f == .ldrsw) return 0x9800_0000;
    if (x.f == .prfm) return 0xd800_0000;
    return switch (i.ops[0].class) {
        .w => 0x1800_0000,
        .x => 0x5800_0000,
        .s => 0x1c00_0000,
        .d => 0x5c00_0000,
        .q => 0x9c00_0000,
        else => i.bad(),
    };
}
/// ldr x0, =value
fn literal(i: *Inst, bits: u32, log: u32) Error!void {
    const m = &i.ops[1];
    const t = bits & 31;
    if (m.val) |v0| if (i.isGeneral(0)) {
        const wide = i.ops[0].class == .x;
        const sf: u32 = if (wide) 0x8000_0000 else 0;
        const v: u64 = if (wide) @bitCast(v0) else @as(u64, @bitCast(v0)) & 0xffff_ffff;
        if (wideNumber(v, wide)) |w| return i.emit(0x5280_0000 | sf | w | t);
        if (wideNumber(if (wide) ~v else ~v & 0xffff_ffff, wide)) |w| return i.emit(0x1280_0000 | sf | w | t);
    };
    if (log < 2) return i.bad();
    const label = try i.a.literal(m.expr, @as(u8, 1) << @intCast(log));
    return i.emitFix(try literalForm(i, .{ .f = .ldr }) | t, .a_ldr19, try i.a.refer(label), 0);
}
fn prefetch(i: *const Inst) Error!u32 {
    if (i.ops[0].kind != .word) return i.num(0, 0, 31);
    var buf: [32]u8 = undefined;
    const w = lower(i.ops[0].word, &buf);
    // pld, pli or pst; l1 to l3; keep or strm
    if (w.len != 9 or w[3] != 'l') return i.bad();
    const kind: u32 = if (startsWith(u8, w, "pld")) 0 else if (startsWith(u8, w, "pli")) 8 else if (startsWith(u8, w, "pst")) 16 else return i.bad();
    if (w[4] < '1' or w[4] > '3') return i.bad();
    const stream: u32 = if (eql(u8, w[5..], "keep")) 0 else if (eql(u8, w[5..], "strm")) 1 else return i.bad();
    return kind | (@as(u32, w[4] - '1') << 1) | stream;
}

fn pair(i: *Inst, x: E) Error!void {
    try i.count(3, 4);
    const o = &i.ops;
    if (!i.isReg(0) or !i.isReg(1)) return i.bad();
    const c = o[0].class;
    var w = x.b;
    var log: u6 = 3;
    if (x.f == .ldp) switch (c) {
        .w => log = 2,
        .x => w |= 0x8000_0000,
        .s => {
            w |= 0x0400_0000;
            log = 2;
        },
        .d => w |= 0x4400_0000,
        .q => {
            w |= 0x8400_0000;
            log = 4;
        },
        else => return i.bad(),
    } else {
        if (c != .x) return i.bad();
        log = if (x.f == .stgp) 4 else 2;
    }
    w |= try i.reg(0, c) | (try i.reg(1, c) << 10);
    const m = &o[2];
    if (m.kind != .mem or m.offset == .reg) return i.bad();
    if (i.n == 4 and (m.offset != .none or m.pre)) return i.bad();
    if (x.c != 0 and (i.n == 4 or m.pre)) return i.bad();
    const off = if (i.n == 4) try i.constant(3) else if (m.offset == .none) 0 else m.val orelse return i.a.unsupported("'{s}' needs an offset that is known here", .{i.name});
    const mode: u32 = if (x.c != 0) 0 else if (i.n == 4) 1 else if (m.pre) 3 else 2;
    const step = @as(i64, 1) << log;
    if (@rem(off, step) != 0 or @divTrunc(off, step) < -64 or @divTrunc(off, step) > 63) return i.a.fail("the offset {d} cannot be used here", .{off});
    const seven = @as(u32, @truncate(@as(u64, @bitCast(@divExact(off, step))))) & 0x7f;
    return i.emit(w | (mode << 23) | (seven << 15) | (@as(u32, m.num) << 5));
}

// -------------------------------------------------------------------- floating point

/// Bits 22 and 23 for the register at `k`.
fn precision(i: *const Inst, k: usize) Error!u32 {
    if (!i.isFloat(k)) return i.bad();
    return switch (i.ops[k].class) {
        .s => 0,
        .d => 0x40_0000,
        .h => 0xc0_0000,
        else => i.bad(),
    };
}
/// fmov between the two kinds of registers.
fn cross(i: *const Inst, f: usize, g: usize) Error!u32 {
    const t = try precision(i, f);
    const sf = try i.wide(g);
    switch (i.ops[f].class) {
        .s => if (sf != 0) return i.bad(),
        .d => if (sf == 0) return i.bad(),
        else => {},
    }
    return t | sf;
}
pub fn isZero(o: *const Operand) bool {
    return switch (o.kind) {
        .imm => (o.val orelse 1) == 0,
        .float => o.float == 0 and !std.math.signbit(o.float),
        else => false,
    };
}
pub fn floatAt(i: *const Inst, k: usize) Error!f64 {
    if (k >= i.n) return i.bad();
    return switch (i.ops[k].kind) {
        .float => i.ops[k].float,
        .imm => @floatFromInt(try i.constant(k)),
        else => i.bad(),
    };
}
/// The 8 bits `fmov` has for a number: a sign, 3 bits of exponent and 4 of fraction.
pub fn floatImm(f: f64) ?u8 {
    const v: u64 = @bitCast(f);
    if (v & 0xffff_ffff_ffff != 0) return null;
    const exponent = (v >> 52) & 0x7ff;
    // -3 to 4
    if (exponent < 1023 - 3 or exponent > 1023 + 4) return null;
    const x: u8 = @intCast(exponent - (1023 - 3));
    // The top bit of the three is stored inverted.
    return @as(u8, @intCast((v >> 63) << 7)) | ((x ^ 4) << 4) | @as(u8, @intCast((v >> 48) & 15));
}

// -------------------------------------------------------------------- atomics

/// ldaddal, swpb, casah and the rest are built from their parts; null when `name` is none.
fn atomicName(name: []const u8) ?struct { base: []const u8, order: u32, size: ?u32 } {
    const bases = [_][]const u8{ "ldadd", "ldclr", "ldeor", "ldset", "ldsmax", "ldsmin", "ldumax", "ldumin", "swp", "casp", "cas", "stadd", "stclr", "steor", "stset", "stsmax", "stsmin", "stumax", "stumin" };
    for (bases) |b| {
        if (!startsWith(u8, name, b)) continue;
        var t = name[b.len..];
        var order: u32 = 0;
        if (startsWith(u8, t, "a")) {
            order |= 2;
            t = t[1..];
        }
        if (startsWith(u8, t, "l")) {
            order |= 1;
            t = t[1..];
        }
        const size: ?u32 = if (t.len == 0) null else if (eql(u8, t, "b")) 0 else if (eql(u8, t, "h")) 1 else continue;
        return .{ .base = b, .order = order, .size = size };
    }
    return null;
}
/// Null when it is no atomic instruction.
pub fn atomic(i: *const Inst) Error!?u32 {
    const p = atomicName(i.name) orelse return null;
    const o = &i.ops;
    const store = startsWith(u8, p.base, "st");
    const acquire = p.order >> 1;
    const release = p.order & 1;
    if (eql(u8, p.base, "casp")) {
        if (p.size != null) return null;
        try i.count(5, 5);
        const sf = try i.wide(0);
        const c = o[0].class;
        const s = try i.reg(0, c);
        const t = try i.reg(2, c);
        if (s % 2 != 0 or t % 2 != 0 or try i.reg(1, c) != s + 1 or try i.reg(3, c) != t + 1) return i.a.fail("casp needs two pairs that begin with an even register", .{});
        return 0x0820_7c00 | (sf >> 1) | (acquire << 22) | (release << 15) | (s << 16) | t | (try base(i, 4) << 5);
    }
    try i.count(if (store) 2 else 3, if (store) 2 else 3);
    if (store and acquire != 0) return null;
    const c = o[0].class;
    const size = p.size orelse if (try i.wide(0) != 0) 3 else @as(u32, 2);
    if (p.size != null and try i.wide(0) != 0) return i.bad();
    const s = try i.reg(0, c);
    const t = if (store) 31 else try i.reg(1, c);
    const n = try base(i, if (store) 1 else 2);
    if (eql(u8, p.base, "cas")) return 0x08a0_7c00 | (size << 30) | (acquire << 22) | (release << 15) | (s << 16) | (n << 5) | t;
    const w = 0x3820_0000 | (size << 30) | (acquire << 23) | (release << 22) | (s << 16) | (n << 5) | t;
    if (eql(u8, p.base, "swp")) return w | 0x8000;
    const kinds = [_][]const u8{ "add", "clr", "eor", "set", "smax", "smin", "umax", "umin" };
    for (kinds, 0..) |k, x| if (eql(u8, p.base[2..], k)) return w | (@as(u32, @intCast(x)) << 12);
    return null;
}

// -------------------------------------------------------------------- directives

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (eql(u8, w, ".inst")) {
        while (true) {
            const v = try a.absolute(l);
            if (v < 0 or v > 0xffff_ffff) return a.fail("{d} is no instruction", .{v});
            try a.word32(@intCast(v));
            if (!l.eat(',')) break;
        }
    } else if (eql(u8, w, ".arch") or eql(u8, w, ".cpu") or eql(u8, w, ".arch_extension")) {
        // Everything known is allowed.
        _ = l.rest();
    } else if (eql(u8, w, ".unreq")) {
        const nm = l.word();
        var i = a.aliases.len;
        while (i > 0) {
            i -= 1;
            const x = a.aliases.at(i);
            if (!x.gone and std.ascii.eqlIgnoreCase(x.name, nm)) {
                x.gone = true;
                break;
            }
        } else return a.fail("no register is called '{s}'", .{nm});
    } else if (eql(u8, w, ".variant_pcs")) {
        const y = a.symbols.at(try a.symbol(try a.name(l)));
        y.other |= 0x80;
        y.needed = true;
    } else if (eql(u8, w, ".tlsdesccall")) {
        // The relocation is for the instruction that follows.
        const e_ = try a.expr(l);
        _ = try a.room(4);
        try a.fixup(.a_tlsdesc_call, 0, e_, 0, 0);
    } else return false;
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
    return true;
}

pub fn dwarf(a: *Asm, w: []const u8) ?u32 {
    const r = register(a, w) orelse return if (std.ascii.eqlIgnoreCase(w, "pc")) 32 else if (std.ascii.eqlIgnoreCase(w, "ra_sign_state")) 34 else null;
    return switch (r.kind) {
        .reg => switch (r.class) {
            .w, .x => if (r.num == 31 and !r.sp) null else r.num,
            else => @as(u32, 64) + r.num,
        },
        .vec => @as(u32, 64) + r.num,
        else => null,
    };
}

// -------------------------------------------------------------------- for the core

pub fn nops(b: []u8) void {
    const lead = b.len % 4;
    @memset(b[0..lead], 0);
    var k = lead;
    while (k < b.len) : (k += 4) @memcpy(b[k..][0..4], &[4]u8{ 0x1f, 0x20, 0x03, 0xd5 });
}

fn unknown(a: *Asm, mod: Mod) Error {
    return a.unsupported("the operator '{s}' cannot be used here", .{@tagName(mod)});
}

pub fn relocation(a: *Asm, kind: Fix, mod: Mod, aux: u8) Error!Asm.Relocation {
    const log: u32 = @min(aux, 4);
    switch (mod) {
        .secrel_lo12 => if (kind == .a_add or kind == .a_ldst) return .{ .kind = 0, .special = if (kind == .a_add) .secrel_lo12 else .secrel_ldst },
        .secrel_hi12 => if (kind == .a_add) return .{ .kind = 0, .special = .secrel_hi12 },
        .tlvppage => if (kind == .a_adrp) return .{ .kind = 275, .special = .tlv_page, .by_symbol = true },
        .tlvppageoff => if (kind == .a_ldst or kind == .a_add) return .{ .kind = if (kind == .a_add) 277 else 286, .special = .tlv_pageoff, .by_symbol = true },
        else => {},
    }
    const plain = switch (mod) {
        .none, .page, .pageoff, .lo12, .pg_hi21, .pg_hi21_nc => true,
        .abs_g0, .abs_g0_nc, .abs_g0_s, .abs_g1, .abs_g1_nc, .abs_g1_s, .abs_g2, .abs_g2_nc, .abs_g2_s, .abs_g3 => true,
        .prel_g0, .prel_g0_nc, .prel_g1, .prel_g1_nc, .prel_g2, .prel_g2_nc, .prel_g3 => true,
        else => false,
    };
    const k: ?u32 = switch (kind) {
        .a_adrp => switch (mod) {
            .none, .page, .pg_hi21 => 275,
            .pg_hi21_nc => 276,
            .got_page, .gotpage => 311,
            .gottprel => 541,
            .tlsdesc_page => 562,
            .tlsgd_page => 513,
            .tlsldm_page => 518,
            else => null,
        },
        .a_adr => switch (mod) {
            .none => 274,
            .tlsgd_page => 512,
            .tlsldm_page => 517,
            .tlsdesc_page => 561,
            else => null,
        },
        .a_add => switch (mod) {
            .lo12, .pageoff => 277,
            .tprel_hi12 => 549,
            .tprel_lo12 => 550,
            .tprel_lo12_nc => 551,
            .dtprel_hi12 => 528,
            .dtprel_lo12 => 529,
            .dtprel_lo12_nc => 530,
            .tlsdesc_lo12 => 564,
            .tlsgd_lo12 => 514,
            .tlsldm_lo12 => 519,
            else => null,
        },
        .a_ldst => switch (mod) {
            .lo12, .pageoff => ([_]u32{ 278, 284, 285, 286, 299 })[log],
            .tprel_lo12 => ([_]u32{ 552, 554, 556, 558, 570 })[log],
            .tprel_lo12_nc => ([_]u32{ 553, 555, 557, 559, 571 })[log],
            .dtprel_lo12 => ([_]u32{ 531, 533, 535, 537, 572 })[log],
            .dtprel_lo12_nc => ([_]u32{ 532, 534, 536, 538, 573 })[log],
            .got_lo12, .gotpageoff => if (log == 3) 312 else null,
            .gotpage_lo15 => if (log == 3) 313 else null,
            .gottprel_lo12 => if (log == 3) 542 else null,
            .tlsdesc_lo12 => if (log == 3) 563 else null,
            else => null,
        },
        .a_movw => switch (mod) {
            .abs_g0 => 263,
            .abs_g0_nc => 264,
            .abs_g1 => 265,
            .abs_g1_nc => 266,
            .abs_g2 => 267,
            .abs_g2_nc => 268,
            .abs_g3 => 269,
            .abs_g0_s => 270,
            .abs_g1_s => 271,
            .abs_g2_s => 272,
            .prel_g0 => 287,
            .prel_g0_nc => 288,
            .prel_g1 => 289,
            .prel_g1_nc => 290,
            .prel_g2 => 291,
            .prel_g2_nc => 292,
            .prel_g3 => 293,
            .dtprel_g2 => 523,
            .dtprel_g1 => 524,
            .dtprel_g1_nc => 525,
            .dtprel_g0 => 526,
            .dtprel_g0_nc => 527,
            .gottprel_g1 => 539,
            .gottprel_g0_nc => 540,
            .tprel_g2 => 544,
            .tprel_g1 => 545,
            .tprel_g1_nc => 546,
            .tprel_g0 => 547,
            .tprel_g0_nc => 548,
            else => null,
        },
        .a_b26 => if (mod == .none) 282 else null,
        .a_bl26 => if (mod == .none) 283 else null,
        .a_b19 => if (mod == .none) 280 else null,
        .a_b14 => if (mod == .none) 279 else null,
        .a_ldr19 => switch (mod) {
            .none => 273,
            .got_page => 309,
            .gottprel => 543,
            .tlsdesc_page => 560,
            else => null,
        },
        .a_tlsdesc_call => 569,
        else => null,
    };
    if (k == null and mod == .none) return a.fail("this instruction needs a number that is known when it is assembled", .{});
    return .{ .kind = k orelse return unknown(a, mod), .by_symbol = !plain or kind == .a_tlsdesc_call };
}

pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const k: ?u32 = switch (mod) {
        .none => switch (kind) {
            .d64 => 257,
            .d32 => 258,
            .d16 => 259,
            .p64 => 260,
            .p32 => 261,
            .p16 => 262,
            else => return a.fail("one byte cannot hold an address", .{}),
        },
        .plt => if (kind == .p32) 314 else null,
        .got, .gotpcrel => if (kind == .p32 or (kind == .d32 and a.macho())) 315 else null,
        else => null,
    };
    return k orelse return unknown(a, mod);
}

/// Puts a number that became known into the instruction.
pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, mod: Mod) Error!void {
    if (f.kind == .a_tlsdesc_call) return a.fail(".tlsdesccall needs a symbol", .{});
    const p = b[0..4];
    var w = std.mem.readInt(u32, p, .little);
    const u: u64 = @bitCast(x);
    switch (f.kind) {
        .a_b26, .a_bl26, .a_b19, .a_b14, .a_b9, .a_ldr19 => w |= try distance(a, f.kind, x),
        .a_adr => {
            if (x < -(1 << 20) or x >= (1 << 20)) return a.fail("the target is too far away", .{});
            w |= split21(x);
        },
        .a_add => {
            const v: u64 = switch (mod) {
                .none => u,
                .lo12, .pageoff => u & 0xfff,
                else => return unknown(a, mod),
            };
            if (v <= 0xfff) w |= @as(u32, @intCast(v)) << 10 else if (v & 0xfff == 0 and v <= 0xfff000 and w & 0x40_0000 == 0) {
                w |= 0x40_0000 | (@as(u32, @intCast(v >> 12)) << 10);
            } else return a.fail("the number {d} does not fit here", .{x});
        },
        .a_ldst => {
            const v: u64 = switch (mod) {
                .none => u,
                .lo12, .pageoff => u & 0xfff,
                else => return unknown(a, mod),
            };
            const step = @as(u64, 1) << @intCast(f.aux);
            if (v % step != 0 or v / step > 0xfff) return a.fail("the offset {d} cannot be used here", .{x});
            w |= @as(u32, @intCast(v / step)) << 10;
        },
        .a_movw => {
            const group: u6 = switch (mod) {
                .none, .abs_g0, .abs_g0_nc => 0,
                .abs_g1, .abs_g1_nc => 1,
                .abs_g2, .abs_g2_nc => 2,
                .abs_g3 => 3,
                else => return unknown(a, mod),
            };
            const check = switch (mod) {
                .none, .abs_g0, .abs_g1, .abs_g2 => true,
                else => false,
            };
            const v = u >> (group * 16);
            if (check and v > 0xffff) return a.fail("the number {d} does not fit here", .{x});
            w |= @as(u32, @intCast(v & 0xffff)) << 5;
        },
        else => return a.fail("the value cannot be put here", .{}),
    }
    std.mem.writeInt(u32, p, w, .little);
}
