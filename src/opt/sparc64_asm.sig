//! SPARC V9 instructions: a readable form (`M`) and its four bytes. The names of `Op` are the
//! assembler's where it has one. `Ext` names what came after the first 64-bit processors.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const none = ir.none;

/// Register numbers: 0-7 global, 8-15 out, 16-23 local, 24-31 in, 32-47 floating: a double in
/// %d(2n), a single in its second half, %f(2n+1). 48-63 are the first halves, %f(2n): arguments
/// and results that the ABI has there, and nothing else.
pub const vec = 32;
pub const regs = 64;
pub const g0 = 0;
pub const o0 = 8;
pub const sp = 14;
/// Where this function's own calls leave their address; a leaf's way back.
pub const o7 = 15;
pub const l0_ = 16;
pub const i0_ = 24;
pub const fp = 30;
/// The way back of a function with a window of its own.
pub const i7_ = 31;
/// The stack pointer is this much below the stack.
pub const bias = 2047;

pub const Ext = enum(u8) { v9, popc, fmaf, vis3 };

/// d is the result, a the first operand, the second one `b` or, where `b` is `constant`, `imm`.
pub const Op = enum(u8) {
    add,
    sub,
    @"and",
    andn,
    @"or",
    orn,
    xor,
    xnor,
    addcc,
    subcc,
    andcc,
    orcc,
    mulx,
    udivx,
    sdivx,
    sll, // d <- a << ..., the upper half goes along
    srl, // of the lower half, zeros above
    sra, // of the lower half, its sign above
    sllx,
    srlx,
    srax,
    popc, // d <- of a
    sethi, // d <- imm << 10
    save,
    restore,
    jmpl,
    // Memory: [a + b] or [a + imm]
    ldub,
    lduh,
    lduw,
    ldsb,
    ldsh,
    ldsw,
    ldx,
    stb, // of d
    sth,
    stw,
    stx,
    ld, // floats
    ldd,
    st,
    std,
    // The least byte first; only [a + b]
    lduha_le,
    lduwa_le,
    ldxa_le,
    stha_le,
    stwa_le,
    stxa_le,
    cas, // [a] == b ? d into it; what was there goes to d
    casx,
    // Floats: one operand is `a`
    fmovs,
    fmovd,
    fnegs,
    fnegd,
    fabss,
    fabsd,
    fsqrts,
    fsqrtd,
    fadds,
    faddd,
    fsubs,
    fsubd,
    fmuls,
    fmuld,
    fdivs,
    fdivd,
    fstox,
    fdtox,
    fxtos,
    fxtod,
    fitos,
    fdtos,
    fitod,
    fstod,
    fstoi,
    fdtoi,
    fcmps, // a with b
    fcmpd,
    fmadds, // d <- a * b + c
    fmaddd,
    umulxhi,
    lzcnt,
    movdtox,
    movstouw,
    movxtod,
    movwtos,
    // On a condition `c` of `cc`: d <- b or imm
    movcc,
    fmovscc, // d <- a
    fmovdcc,
    // Jumps, see `M.aux`. Every one but `ba_a` does what stands behind it first.
    bpcc,
    fbcc,
    bpr, // on a against 0
    ba,
    ba_a,
    // Those of V8, which the later ones still have: on the codes of 32 bits and of floats. With `_a`
    // what stands behind it is done only if it jumps.
    bicc,
    bicc_a,
    fbfcc,
    fbfcc_a,
    // Of V8 and later. The upper half of a product and of what is divided is in %y, which has a new
    // value only after three more instructions.
    umul,
    smul,
    udiv,
    sdiv,
    rdy,
    wry, // %y <- a xor b
    addx, // d <- a + b + 1 if the last comparison borrowed
    subx,
    ldstub, // d <- the byte at [a + b], which is all ones then
    swapw, // d <-> the word at [a + b]
    casa_leon, // `cas` of LEON processors
    unimp, // imm: 22 bits
    ta, // a trap: imm
    membar, // imm
    flushw,
    rdpc,
    nop,
    /// No instruction: what was here stands behind the jump that follows.
    gone,
    // Not instructions: the sink fills in what the caller's symbol needs.
    sym, // d <- the address of `aux` + imm; g5 and nothing else is lost, conditions stay
    call, // aux; o7 is lost, what stands behind it comes first
    tail, // the same, for good
};

pub const constant = 0xff;
pub const Cc = enum(u8) { icc, xcc, fcc };

pub const M = struct {
    op: Op,
    d: u8 = 0,
    a: u8 = 0,
    b: u8 = constant,
    c: u8 = 0,
    cc: Cc = .xcc,
    /// Neither this nor what stands around it may change places.
    keep: bool = false,
    /// The result is a computation of this type, though the instruction only moves it (for the
    /// simulated processor: every "not a number" is the same one there).
    from: Ty = .void,
    imm: i64 = 0,
    /// Jumps: the block; `none`: `to` is how many instructions of the list to go.
    aux: u32 = none,
    to: i32 = 0,
    loc: u32 = 0,
};

/// Conditions of whole numbers and of floats; the opposite has the highest bit turned.
pub const cond = struct {
    pub const e = 1;
    pub const le = 2;
    pub const l = 3;
    pub const leu = 4;
    pub const lu = 5;
    pub const ne = 9;
    pub const g = 10;
    pub const ge = 11;
    pub const gu = 12;
    pub const geu = 13;
    pub const always = 8;

    pub const fne = 1; // or not a number
    pub const flt = 4;
    pub const fgt = 6;
    pub const feq = 9;
    pub const fge = 11;
    pub const fle = 13;

    // Of `bpr`; the opposite has bit 2 turned.
    pub const rz = 1;
    pub const rlez = 2;
    pub const rlz = 3;
    pub const rnz = 5;
    pub const rgz = 6;
    pub const rgez = 7;
};

pub const Fmt = enum {
    three, // d, a, b or 13 bits
    unary, // d, b: a goes there
    shift, // d, a, b or 6 bits
    sethi,
    mem, // d, a, b or 13 bits
    alt, // d, a, b and the address space in `x`
    fun, // floats: d, a
    fbin, // d, a, b
    fcmp, // a, b
    fma, // d, a, b, c
    movcc,
    fmovcc,
    bpcc,
    fbcc,
    bpr,
    ba,
    bicc,
    unimp,
    ta,
    fixed,
    pseudo,
};
const Kind = enum { g, s, d };
/// `w`: op3 where there is one; `x`: opf, address space, the bit of 64-bit shifts.
const Enc = struct { f: Fmt, w: u32 = 0, x: u32 = 0, d: Kind = .g, a: Kind = .g, e: Ext = .v9 };

fn r(w: u32) Enc {
    return .{ .f = .three, .w = w };
}
fn sh(w: u32, x: u32) Enc {
    return .{ .f = .shift, .w = w, .x = x };
}
fn mem(w: u32, d: Kind) Enc {
    return .{ .f = .mem, .w = w, .d = d };
}
fn alt(w: u32, space: u32) Enc {
    return .{ .f = .alt, .w = w, .x = space };
}
fn fun(x: u32, d: Kind, a: Kind) Enc {
    return .{ .f = .fun, .w = 0x34, .x = x, .d = d, .a = a };
}
fn fbin(x: u32, k: Kind) Enc {
    return .{ .f = .fbin, .w = 0x34, .x = x, .d = k, .a = k };
}
fn vis(x: u32, d: Kind, a: Kind) Enc {
    return .{ .f = .fun, .w = 0x36, .x = x, .d = d, .a = a, .e = .vis3 };
}

pub fn info(op: Op) Enc {
    return switch (op) {
        .add => r(0x00),
        .@"and" => r(0x01),
        .@"or" => r(0x02),
        .xor => r(0x03),
        .sub => r(0x04),
        .andn => r(0x05),
        .orn => r(0x06),
        .xnor => r(0x07),
        .mulx => r(0x09),
        .udivx => r(0x0d),
        .sdivx => r(0x2d),
        .addcc => r(0x10),
        .andcc => r(0x11),
        .orcc => r(0x12),
        .subcc => r(0x14),
        .sll => sh(0x25, 0),
        .srl => sh(0x26, 0),
        .sra => sh(0x27, 0),
        .sllx => sh(0x25, 1),
        .srlx => sh(0x26, 1),
        .srax => sh(0x27, 1),
        .popc => .{ .f = .unary, .w = 0x2e, .e = .popc },
        .sethi => .{ .f = .sethi },
        .jmpl => r(0x38),
        .save => r(0x3c),
        .restore => r(0x3d),
        .lduw => mem(0x00, .g),
        .ldub => mem(0x01, .g),
        .lduh => mem(0x02, .g),
        .stw => mem(0x04, .g),
        .stb => mem(0x05, .g),
        .sth => mem(0x06, .g),
        .ldsw => mem(0x08, .g),
        .ldsb => mem(0x09, .g),
        .ldsh => mem(0x0a, .g),
        .ldx => mem(0x0b, .g),
        .stx => mem(0x0e, .g),
        .ld => mem(0x20, .s),
        .ldd => mem(0x23, .d),
        .st => mem(0x24, .s),
        .std => mem(0x27, .d),
        .lduwa_le => alt(0x10, 0x88),
        .lduha_le => alt(0x12, 0x88),
        .ldxa_le => alt(0x1b, 0x88),
        .stwa_le => alt(0x14, 0x88),
        .stha_le => alt(0x16, 0x88),
        .stxa_le => alt(0x1e, 0x88),
        .cas => alt(0x3c, 0x80),
        .casx => alt(0x3e, 0x80),
        .fmovs => fun(0x01, .s, .s),
        .fmovd => fun(0x02, .d, .d),
        .fnegs => fun(0x05, .s, .s),
        .fnegd => fun(0x06, .d, .d),
        .fabss => fun(0x09, .s, .s),
        .fabsd => fun(0x0a, .d, .d),
        .fsqrts => fun(0x29, .s, .s),
        .fsqrtd => fun(0x2a, .d, .d),
        .fadds => fbin(0x41, .s),
        .faddd => fbin(0x42, .d),
        .fsubs => fbin(0x45, .s),
        .fsubd => fbin(0x46, .d),
        .fmuls => fbin(0x49, .s),
        .fmuld => fbin(0x4a, .d),
        .fdivs => fbin(0x4d, .s),
        .fdivd => fbin(0x4e, .d),
        .fstox => fun(0x81, .d, .s),
        .fdtox => fun(0x82, .d, .d),
        .fxtos => fun(0x84, .s, .d),
        .fxtod => fun(0x88, .d, .d),
        .fitos => fun(0xc4, .s, .s),
        .fdtos => fun(0xc6, .s, .d),
        .fitod => fun(0xc8, .d, .s),
        .fstod => fun(0xc9, .d, .s),
        .fstoi => fun(0xd1, .s, .s),
        .fdtoi => fun(0xd2, .s, .d),
        .fcmps => .{ .f = .fcmp, .w = 0x35, .x = 0x51, .a = .s },
        .fcmpd => .{ .f = .fcmp, .w = 0x35, .x = 0x52, .a = .d },
        .fmadds => .{ .f = .fma, .w = 0x37, .x = 1, .d = .s, .a = .s, .e = .fmaf },
        .fmaddd => .{ .f = .fma, .w = 0x37, .x = 2, .d = .d, .a = .d, .e = .fmaf },
        .umulxhi => .{ .f = .fbin, .w = 0x36, .x = 0x16, .e = .vis3 },
        .lzcnt => vis(0x17, .g, .g),
        .movdtox => vis(0x110, .g, .d),
        .movstouw => vis(0x111, .g, .s),
        .movxtod => vis(0x118, .d, .g),
        .movwtos => vis(0x119, .s, .g),
        .movcc => .{ .f = .movcc, .w = 0x2c },
        .fmovscc => .{ .f = .fmovcc, .w = 0x35, .x = 1, .d = .s, .a = .s },
        .fmovdcc => .{ .f = .fmovcc, .w = 0x35, .x = 2, .d = .d, .a = .d },
        .bpcc => .{ .f = .bpcc },
        .fbcc => .{ .f = .fbcc },
        .bpr => .{ .f = .bpr },
        .ba => .{ .f = .ba, .x = 0 },
        .ba_a => .{ .f = .ba, .x = 1 },
        .bicc => .{ .f = .bicc, .w = 2, .x = 0 },
        .bicc_a => .{ .f = .bicc, .w = 2, .x = 1 },
        .fbfcc => .{ .f = .bicc, .w = 6, .x = 0 },
        .fbfcc_a => .{ .f = .bicc, .w = 6, .x = 1 },
        .umul => r(0x0a),
        .smul => r(0x0b),
        .udiv => r(0x0e),
        .sdiv => r(0x0f),
        .rdy => .{ .f = .fixed, .w = 0x8140_0000 },
        .wry => r(0x30),
        .addx => r(0x08),
        .subx => r(0x0c),
        .ldstub => mem(0x0d, .g),
        .swapw => mem(0x0f, .g),
        .casa_leon => alt(0x3c, 0x0a),
        .unimp => .{ .f = .unimp },
        .ta => .{ .f = .ta },
        .membar => .{ .f = .fixed, .w = 0x8143_e000, .x = 0x7f },
        .flushw => .{ .f = .fixed, .w = 0x8158_0000 },
        .rdpc => .{ .f = .fixed, .w = 0x8141_4000 },
        .nop => .{ .f = .fixed, .w = 0x0100_0000 },
        .gone, .sym, .call, .tail => .{ .f = .pseudo },
    };
}

pub fn isJump(op: Op) bool {
    return switch (op) {
        .bpcc, .fbcc, .bpr, .ba, .ba_a, .bicc, .bicc_a, .fbfcc, .fbfcc_a => true,
        else => false,
    };
}
/// What stands behind it comes first.
pub fn waits(op: Op) bool {
    return switch (op) {
        .bpcc, .fbcc, .bpr, .ba, .bicc, .fbfcc, .jmpl, .call, .tail => true,
        else => false,
    };
}
/// Whether a processor before V9 has it.
pub fn isV8(op: Op) bool {
    return switch (op) {
        .mulx, .udivx, .sdivx, .sllx, .srlx, .srax, .popc => false,
        .ldsw, .ldx, .stx => false,
        .lduha_le, .lduwa_le, .ldxa_le, .stha_le, .stwa_le, .stxa_le, .cas, .casx => false,
        .fmovd, .fnegd, .fabsd, .fstox, .fdtox, .fxtos, .fxtod, .fmadds, .fmaddd => false,
        .umulxhi, .lzcnt, .movdtox, .movstouw, .movxtod, .movwtos => false,
        .movcc, .fmovscc, .fmovdcc, .bpcc, .fbcc, .bpr => false,
        .membar, .flushw, .rdpc => false,
        else => true,
    };
}
pub fn invert(m: M) M {
    var n = m;
    n.c ^= if (m.op == .bpr) 4 else 8;
    return n;
}
pub fn fits(x: i64, comptime bits: u6) bool {
    return x >= -(@as(i64, 1) << (bits - 1)) and x < @as(i64, 1) << (bits - 1);
}
pub fn fitsU(x: i64, comptime bits: u6) bool {
    return x >= 0 and x < @as(i64, 1) << bits;
}

fn field(k: Kind, n: u8) error{Unsupported}!u32 {
    return switch (k) {
        .g => if (n < vec) n else error.Unsupported,
        .d => if (n >= vec and n < vec + 16) @as(u32, n - vec) * 2 else error.Unsupported,
        .s => if (n >= vec + 16 and n < regs) @as(u32, n - vec - 16) * 2 else if (n >= vec and n < vec + 16) (@as(u32, n - vec) * 2) + 1 else error.Unsupported,
    };
}
fn low(x: i64, comptime bits: u6) u32 {
    return @intCast(x & ((@as(i64, 1) << bits) - 1));
}
/// Bits 13 to 0: a register or a constant.
fn second(m: M) error{Unsupported}!u32 {
    if (m.b != constant) return field(.g, m.b);
    if (!fits(m.imm, 13)) return error.Unsupported;
    return 0x2000 | low(m.imm, 13);
}
/// Words to go, in as many bits.
fn away(to: i32, comptime bits: u6) error{Unsupported}!u32 {
    if (to & 3 != 0 or !fits(@as(i64, to) >> 2, bits)) return error.Unsupported;
    return low(@as(i64, to) >> 2, bits);
}

/// `to` of a jump is in bytes here.
pub fn encode(m: M) error{Unsupported}!u32 {
    const e = info(m.op);
    const two: u32 = 0x8000_0000 | (e.w << 19);
    return switch (e.f) {
        .three => two | ((try field(.g, m.d)) << 25) | ((try field(.g, m.a)) << 14) | (try second(m)),
        .unary => two | ((try field(.g, m.d)) << 25) | (try field(.g, m.a)),
        .shift => {
            const w = two | ((try field(.g, m.d)) << 25) | ((try field(.g, m.a)) << 14) | (e.x << 12);
            if (m.b != constant) return w | (try field(.g, m.b));
            if (m.imm < 0 or m.imm >= @as(i64, 32) << @intCast(e.x)) return error.Unsupported;
            return w | 0x2000 | low(m.imm, 6);
        },
        .sethi => if (fitsU(m.imm, 22)) 0x0100_0000 | ((try field(.g, m.d)) << 25) | low(m.imm, 22) else error.Unsupported,
        .mem => 0xc000_0000 | (e.w << 19) | ((try field(e.d, m.d)) << 25) | ((try field(.g, m.a)) << 14) | (try second(m)),
        .alt => 0xc000_0000 | (e.w << 19) | ((try field(.g, m.d)) << 25) | ((try field(.g, m.a)) << 14) | (e.x << 5) | (try field(.g, m.b)),
        .fun => two | ((try field(e.d, m.d)) << 25) | (e.x << 5) | (try field(e.a, m.a)),
        .fbin => two | ((try field(e.d, m.d)) << 25) | ((try field(e.a, m.a)) << 14) | (e.x << 5) | (try field(e.a, m.b)),
        .fcmp => two | ((try field(e.a, m.a)) << 14) | (e.x << 5) | (try field(e.a, m.b)),
        .fma => two | ((try field(e.d, m.d)) << 25) | ((try field(e.a, m.a)) << 14) | ((try field(e.a, m.c)) << 9) | (e.x << 5) | (try field(e.a, m.b)),
        .movcc => {
            if (m.c > 15) return error.Unsupported;
            const w = two | ((try field(.g, m.d)) << 25) | (@as(u32, m.c) << 14) | @as(u32, switch (m.cc) {
                .icc => 1 << 18,
                .xcc => (1 << 18) | (1 << 12),
                .fcc => 0,
            });
            if (m.b != constant) return w | (try field(.g, m.b));
            if (!fits(m.imm, 11)) return error.Unsupported;
            return w | 0x2000 | low(m.imm, 11);
        },
        .fmovcc => {
            if (m.c > 15) return error.Unsupported;
            const which: u32 = switch (m.cc) {
                .icc => 4,
                .xcc => 6,
                .fcc => 0,
            };
            return two | ((try field(e.d, m.d)) << 25) | (@as(u32, m.c) << 14) | (which << 11) | (e.x << 5) | (try field(e.a, m.a));
        },
        // All as "likely", which is what a plain jump says.
        .bpcc => {
            if (m.c > 15 or m.cc == .fcc) return error.Unsupported;
            return 0x0048_0000 | (@as(u32, m.c) << 25) | @as(u32, if (m.cc == .xcc) 2 << 20 else 0) | (try away(m.to, 19));
        },
        .fbcc => if (m.c > 15) error.Unsupported else 0x0148_0000 | (@as(u32, m.c) << 25) | (try away(m.to, 19)),
        .bpr => {
            if (m.c & 3 == 0 or m.c > 7) return error.Unsupported;
            const w = try away(m.to, 16);
            return 0x00c8_0000 | (@as(u32, m.c) << 25) | ((try field(.g, m.a)) << 14) | ((w >> 14) << 20) | (w & 0x3fff);
        },
        .ba => 0x1080_0000 | (e.x << 29) | (try away(m.to, 22)),
        .bicc => {
            if (m.c > 15 or m.c == 0) return error.Unsupported;
            return (e.x << 29) | (@as(u32, m.c) << 25) | (e.w << 22) | (try away(m.to, 22));
        },
        .unimp => if (fitsU(m.imm, 22)) low(m.imm, 22) else error.Unsupported,
        .ta => if (fitsU(m.imm, 7)) 0x91d0_2000 | low(m.imm, 7) else error.Unsupported,
        .fixed => {
            if (m.imm < 0 or m.imm > e.x) return error.Unsupported;
            return e.w | low(m.imm, 7) | (@as(u32, if (m.op == .rdpc or m.op == .rdy) try field(.g, m.d) else 0) << 25);
        },
        .pseudo => error.Unsupported,
    };
}

/// Which of its bits say that a word is this instruction.
fn mask(op: Op) u32 {
    const e = info(op);
    return switch (e.f) {
        .three, .mem => 0xc1f8_0000,
        .unary => 0xc1ff_ffe0,
        .shift => 0xc1f8_1000,
        .sethi => 0xc1c0_0000,
        .alt => 0xc1f8_3fe0,
        .fun => 0xc1ff_ffe0,
        .fbin => 0xc1f8_3fe0,
        .fcmp => 0xfff8_3fe0,
        .fma => 0xc1f8_01e0,
        .movcc => 0xc1f8_0000,
        .fmovcc => 0xc1fc_07e0,
        .bpcc, .fbcc => 0xe1d8_0000,
        .bpr => 0xf1c8_0000,
        .ba => 0xffc0_0000,
        .bicc => 0xe1c0_0000,
        .unimp => 0xffc0_0000,
        .ta => 0xffff_ff80,
        .fixed => ~(e.x | @as(u32, if (op == .rdpc or op == .rdy) 31 << 25 else 0)),
        .pseudo => 0,
    };
}
fn number(k: Kind, x: u32) ?u8 {
    const n: u8 = @intCast(x & 31);
    return switch (k) {
        .g => n,
        .d => if (n & 1 != 0) null else vec + (n / 2),
        .s => if (n & 1 != 0) vec + (n / 2) else vec + 16 + (n / 2),
    };
}
fn signed(x: u32, comptime bits: u6) i64 {
    return ir.signExtend(x, bits);
}

/// The instruction in `w`, for tests and listings; null: none of these.
pub fn decode(w: u32) ?M {
    for (std.enums.values(Op)) |op| {
        const e = info(op);
        if (e.f == .pseudo or (op != .nop and w == 0x0100_0000)) continue;
        var m: M = .{ .op = op };
        // The register numbers may be any that fit, the rest has to be as `encode` makes it.
        const sample: M = switch (e.f) {
            .alt => .{ .op = op, .b = 0 },
            .fun, .fmovcc => .{ .op = op, .d = if (e.d == .g) 0 else if (e.d == .d) vec else vec + 16, .a = if (e.a == .g) 0 else if (e.a == .d) vec else vec + 16 },
            .fbin, .fcmp, .fma => blk: {
                const z: u8 = if (e.a == .g) 0 else if (e.a == .d) vec else vec + 16;
                break :blk .{ .op = op, .d = z, .a = z, .b = z, .c = z };
            },
            .mem => .{ .op = op, .d = if (e.d == .g) 0 else if (e.d == .d) vec else vec + 16 },
            .bpr, .bicc => .{ .op = op, .c = 1 },
            else => .{ .op = op },
        };
        const k = mask(op);
        if (w & k != (encode(sample) catch continue) & k) continue;
        const rd = w >> 25;
        const rs1 = w >> 14;
        const has_imm = w & 0x2000 != 0;
        switch (e.f) {
            .three, .shift, .mem => {
                m.d = number(e.d, rd) orelse continue;
                m.a = number(.g, rs1).?;
                if (has_imm) m.imm = if (e.f == .shift) w & 63 else signed(w & 0x1fff, 13) else m.b = number(.g, w).?;
            },
            .unary, .fun => {
                m.d = number(e.d, rd) orelse continue;
                m.a = number(e.a, w) orelse continue;
            },
            .sethi => {
                m.d = number(.g, rd).?;
                m.imm = w & 0x3f_ffff;
            },
            .alt, .fbin, .fma, .fcmp => {
                if (e.f != .fcmp) m.d = number(e.d, rd) orelse continue;
                m.a = number(e.a, rs1) orelse continue;
                m.b = number(e.a, w) orelse continue;
                if (e.f == .fma) m.c = number(e.a, w >> 9) orelse continue;
            },
            .movcc => {
                m.d = number(.g, rd).?;
                m.c = @intCast((w >> 14) & 15);
                m.cc = switch (((w >> 16) & 4) | ((w >> 11) & 3)) {
                    0 => .fcc,
                    4 => .icc,
                    6 => .xcc,
                    else => continue,
                };
                if (has_imm) m.imm = signed(w & 0x7ff, 11) else m.b = number(.g, w).?;
            },
            .fmovcc => {
                m.d = number(e.d, rd) orelse continue;
                m.a = number(e.a, w) orelse continue;
                m.c = @intCast((w >> 14) & 15);
                m.cc = switch ((w >> 11) & 7) {
                    0 => .fcc,
                    4 => .icc,
                    6 => .xcc,
                    else => continue,
                };
            },
            .bpcc, .fbcc => {
                m.c = @intCast((w >> 25) & 15);
                if (e.f == .bpcc) m.cc = switch ((w >> 20) & 3) {
                    0 => .icc,
                    2 => .xcc,
                    else => continue,
                } else if ((w >> 20) & 3 != 0) continue;
                m.to = @intCast(signed(w & 0x7_ffff, 19) * 4);
            },
            .bpr => {
                m.c = @intCast((w >> 25) & 7);
                m.a = number(.g, rs1).?;
                m.to = @intCast(signed(((w >> 6) & 0xc000) | (w & 0x3fff), 16) * 4);
            },
            .ba => m.to = @intCast(signed(w & 0x3f_ffff, 22) * 4),
            .bicc => {
                m.c = @intCast((w >> 25) & 15);
                if (m.c == 0) continue;
                m.to = @intCast(signed(w & 0x3f_ffff, 22) * 4);
            },
            .unimp => m.imm = w & 0x3f_ffff,
            .ta => m.imm = w & 0x7f,
            .fixed => if (op == .rdpc or op == .rdy) {
                m.d = number(.g, rd).?;
            } else {
                m.imm = w & e.x;
            },
            .pseudo => unreachable,
        }
        return m;
    }
    return null;
}

pub const li_max = 8;
/// d <- x, with nothing but d.
pub fn li(d: u8, x: i64, buf: *[li_max]M) []M {
    var n: usize = 0;
    // A few bits far up: the others are what comes in from the right.
    const zeros: u6 = @intCast(@min(63, @ctz(x)));
    const top = x >> zeros;
    if (fits(x, 13)) {
        buf[0] = .{ .op = .@"or", .d = d, .imm = x };
        return buf[0..1];
    }
    if (fitsU(x, 32)) {
        buf[0] = .{ .op = .sethi, .d = d, .imm = x >> 10 };
        if (x & 0x3ff == 0) return buf[0..1];
        buf[1] = .{ .op = .@"or", .d = d, .a = d, .imm = x & 0x3ff };
        return buf[0..2];
    }
    if (fits(x, 32)) {
        buf[0] = .{ .op = .sethi, .d = d, .imm = (~x >> 10) & 0x3f_ffff };
        buf[1] = .{ .op = .xor, .d = d, .a = d, .imm = (x & 0x3ff) - 0x400 };
        return buf[0..2];
    }
    if (fits(top, 13) or fits(top, 32)) {
        n = li(d, top, buf).len;
        buf[n] = .{ .op = .sllx, .d = d, .a = d, .imm = zeros };
        return buf[0 .. n + 1];
    }
    // The upper half, then 12, 12 and 8 bits, of which zeros cost nothing.
    n = li(d, x >> 32, buf).len;
    var by: i64 = 0;
    for ([_][2]u6{ .{ 12, 20 }, .{ 12, 8 }, .{ 8, 0 } }) |p| {
        by += p[0];
        const part = (x >> p[1]) & ((@as(i64, 1) << p[0]) - 1);
        if (part == 0 and p[1] != 0) continue;
        buf[n] = .{ .op = .sllx, .d = d, .a = d, .imm = by };
        n += 1;
        by = 0;
        if (part == 0) continue;
        buf[n] = .{ .op = .@"or", .d = d, .a = d, .imm = part };
        n += 1;
    }
    return buf[0..n];
}

test "words" {
    // Put together by hand from the tables of the architecture manual.
    const t = [_]struct { M, u32 }{
        .{ .{ .op = .save, .d = sp, .a = sp, .imm = -176 }, 0x9de3_bf50 },
        .{ .{ .op = .jmpl, .a = i7_, .imm = 8 }, 0x81c7_e008 },
        .{ .{ .op = .jmpl, .a = o7, .imm = 8 }, 0x81c3_e008 },
        .{ .{ .op = .restore, .b = 0 }, 0x81e8_0000 },
        .{ .{ .op = .nop }, 0x0100_0000 },
        .{ .{ .op = .@"or", .d = o0, .b = i0_ }, 0x9010_0018 },
        .{ .{ .op = .add, .d = o0, .a = o0, .b = 9 }, 0x9002_0009 },
        .{ .{ .op = .sethi, .d = 1, .imm = 0x12345400 >> 10 }, 0x0304_8d15 },
        .{ .{ .op = .@"or", .d = o0, .a = 1, .imm = 0x278 }, 0x9010_6278 },
        .{ .{ .op = .subcc, .a = o0, .imm = 0 }, 0x80a2_2000 },
        .{ .{ .op = .bpcc, .c = cond.ne, .to = 8 }, 0x1268_0002 },
        .{ .{ .op = .bpr, .c = cond.rz, .a = o0, .to = 8 }, 0x02ca_0002 },
        .{ .{ .op = .ba, .to = 8 }, 0x1080_0002 },
        .{ .{ .op = .ba_a, .to = -4 }, 0x30bf_ffff },
        .{ .{ .op = .cas, .d = 10, .a = 8, .b = 9 }, 0xd5e2_1009 },
        .{ .{ .op = .ldd, .d = vec, .a = sp, .imm = 2175 }, 0xc11b_a87f },
        .{ .{ .op = .faddd, .d = vec + 2, .a = vec, .b = vec + 1 }, 0x89a0_0842 },
        .{ .{ .op = .ta, .imm = 5 }, 0x91d0_2005 },
        .{ .{ .op = .membar, .imm = 2 }, 0x8143_e002 },
        .{ .{ .op = .rdpc, .d = 5 }, 0x8b41_4000 },
        .{ .{ .op = .movcc, .d = o0, .cc = .icc, .c = cond.e, .imm = 1 }, 0x9164_6001 },
        .{ .{ .op = .fmovdcc, .d = vec, .a = vec + 1, .cc = .fcc, .c = cond.flt }, 0x81a9_0042 },
        .{ .{ .op = .srax, .d = o0, .a = o0, .imm = 63 }, 0x913a_303f },
        .{ .{ .op = .sra, .d = o0, .a = o0, .imm = 0 }, 0x913a_2000 },
        .{ .{ .op = .flushw }, 0x8158_0000 },
        .{ .{ .op = .bicc, .c = cond.ne, .to = 8 }, 0x1280_0002 },
        .{ .{ .op = .bicc_a, .c = cond.e, .to = -8 }, 0x22bf_fffe },
        .{ .{ .op = .fbfcc, .c = cond.flt, .to = 8 }, 0x0980_0002 },
        .{ .{ .op = .umul, .d = o0, .a = o0, .b = 9 }, 0x9052_0009 },
        .{ .{ .op = .udiv, .d = o0, .a = o0, .b = 9 }, 0x9072_0009 },
        .{ .{ .op = .rdy, .d = 9 }, 0x9340_0000 },
        .{ .{ .op = .wry, .a = 1, .b = 0 }, 0x8180_4000 },
        .{ .{ .op = .addx, .d = o0, .a = 0, .imm = 0 }, 0x9040_2000 },
        .{ .{ .op = .ldstub, .d = 0, .a = sp, .imm = -1 }, 0xc06b_bfff },
        .{ .{ .op = .swapw, .d = 9, .a = o0, .imm = 0 }, 0xd27a_2000 },
        .{ .{ .op = .casa_leon, .d = 10, .a = 8, .b = 9 }, 0xd5e2_0149 },
        .{ .{ .op = .unimp, .imm = 12 }, 12 },
    };
    for (t) |x| {
        try std.testing.expectEqual(x[1], try encode(x[0]));
        try std.testing.expectEqual(x[0], decode(x[1]).?);
    }
    // The halves of a double.
    try std.testing.expectEqual(0x81a0_0021, try encode(.{ .op = .fmovs, .d = vec + 16, .a = vec }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .add, .imm = 4096 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .sll, .imm = 32 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .faddd, .d = vec + 16, .a = vec, .b = vec }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .bpcc, .c = 9, .to = 1 << 20 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .bpcc, .c = 9, .to = 2 }));
}
test "every instruction is read back" {
    for (std.enums.values(Op)) |op| {
        const e = info(op);
        const Of = struct {
            fn of(k: Kind, n: u8) u8 {
                return if (k == .g) n else vec + (n & 15);
            }
        };
        for ([_]i64{ 0, 1, 4, 31, 63, 1000, 4095, -4, -1024, -4096, 0x3f_ffff }) |imm| for ([_]bool{ false, true }) |reg| {
            var m: M = .{ .op = op };
            const d = Of.of(e.d, 13);
            const a = Of.of(e.a, 22);
            const b = Of.of(e.a, 27);
            switch (e.f) {
                .three, .shift, .mem => m = .{ .op = op, .d = d, .a = a, .b = if (reg) b else constant, .imm = if (reg) 0 else imm },
                .unary, .fun => m = .{ .op = op, .d = d, .a = a },
                .sethi => m = .{ .op = op, .d = d, .imm = imm },
                .alt, .fbin => m = .{ .op = op, .d = d, .a = a, .b = b },
                .fcmp => m = .{ .op = op, .a = a, .b = b },
                .fma => m = .{ .op = op, .d = d, .a = a, .b = b, .c = Of.of(e.a, 3) },
                .movcc => m = .{ .op = op, .d = d, .b = if (reg) b else constant, .c = 5, .cc = .icc, .imm = if (reg) 0 else imm },
                .fmovcc => m = .{ .op = op, .d = d, .a = a, .c = 5, .cc = .xcc },
                .bpcc => m = .{ .op = op, .c = 5, .cc = .icc, .to = std.math.cast(i32, imm * 4) orelse continue },
                .fbcc => m = .{ .op = op, .c = 5, .to = std.math.cast(i32, imm * 4) orelse continue },
                .bpr => m = .{ .op = op, .c = 5, .a = a, .to = std.math.cast(i32, imm * 4) orelse continue },
                .ba => m = .{ .op = op, .to = std.math.cast(i32, imm * 4) orelse continue },
                .bicc => m = .{ .op = op, .c = 5, .to = std.math.cast(i32, imm * 4) orelse continue },
                .ta, .unimp => m = .{ .op = op, .imm = imm },
                .fixed => if (op == .rdpc or op == .rdy) {
                    m.d = d;
                } else {
                    m.imm = imm;
                },
                .pseudo => continue,
            }
            // Out of its reach.
            const w = encode(m) catch continue;
            if (w == 0x0100_0000 and op != .nop) continue;
            try std.testing.expectEqual(m, decode(w).?);
        };
    }
}
test "constants" {
    var seed: u64 = 0x9e3779b97f4a7c15;
    for (0..20000) |k| {
        seed = (seed *% 6364136223846793005) +% 1442695040888963407;
        const x: i64 = if (k < 14)
            ([_]i64{ 0, 1, -1, 4095, 4096, -4096, -4097, 0x7fff_ffff, 0xffff_ffff, std.math.minInt(i64), std.math.maxInt(i64), 0x1_0000_0000, 0x1234_5678_0000_0fff, 0x1234_5678_0000_0000 })[k]
        else
            @as(i64, @bitCast(seed)) >> @intCast((seed >> 7) & 63);
        var buf: [li_max]M = undefined;
        var v: i64 = 0x5555_5555_5555_5555;
        for (li(10, x, &buf)) |m| {
            _ = try encode(m);
            const a: i64 = if (m.a == 0) 0 else v;
            v = switch (m.op) {
                .sethi => m.imm << 10,
                .@"or" => a | m.imm,
                .xor => a ^ m.imm,
                .sllx => a << @intCast(m.imm),
                else => return error.Unsupported,
            };
        }
        try std.testing.expectEqual(x, v);
    }
}
