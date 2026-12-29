//! MIPS machine code, releases 1 to 6, 32 and 64 bits: one instruction at a time.
//!
//! Written after "MIPS Architecture For Programmers, Volume II-A: The MIPS32/MIPS64 Instruction
//! Set". A word is 32 bits, in the byte order of the processor's data.
//!
//! The operands of every operation have the same names here, whatever field they are in: `d` is
//! written, `a` and `b` are read; a store writes `b` to [a + imm]; a shift moves `a`.

const std = @import("std");
const ir = @import("ir.sig");
const Error = ir.Error;

/// Registers from here on are the ones for floats.
pub const vec = 32;
pub const zero = 0;
pub const at = 1;
pub const t9 = 25;
pub const gp = 28;
pub const sp = 29;
pub const fp = 30;
pub const ra = 31;

pub const Op = enum(u8) {
    nop,
    addu,
    subu,
    daddu,
    dsubu,
    @"and",
    @"or",
    xor,
    nor,
    slt,
    sltu,
    addiu,
    daddiu,
    slti,
    sltiu,
    andi,
    ori,
    xori,
    lui,
    sll,
    srl,
    sra,
    rotr,
    dsll,
    dsrl,
    dsra,
    drotr,
    sllv,
    srlv,
    srav,
    dsllv,
    dsrlv,
    dsrav,
    // through HI and LO, up to release 5
    mult,
    multu,
    dmult,
    dmultu,
    div,
    divu,
    ddiv,
    ddivu,
    mfhi,
    mflo,
    mul,
    // release 6
    mul6,
    muh,
    muhu,
    div6,
    mod,
    divu6,
    modu,
    dmul,
    dmuh,
    dmuhu,
    ddiv6,
    dmod,
    ddivu6,
    dmodu,
    clz,
    dclz,
    clz6,
    dclz6,
    seb,
    seh,
    wsbh,
    dsbh,
    dshd,
    /// d <- `c` bits of a from bit imm up.
    ext,
    dext,
    movn,
    movz,
    movf,
    movt,
    seleqz,
    selnez,
    lsa,
    dlsa,
    lb,
    lbu,
    lh,
    lhu,
    lw,
    lwu,
    ld,
    sb,
    sh,
    sw,
    sd,
    lwl,
    lwr,
    swl,
    swr,
    ll,
    sc,
    lld,
    scd,
    ll6,
    sc6,
    lld6,
    scd6,
    lwc1,
    ldc1,
    swc1,
    sdc1,
    // floats
    add_s,
    add_d,
    sub_s,
    sub_d,
    mul_s,
    mul_d,
    div_s,
    div_d,
    sqrt_s,
    sqrt_d,
    mov_s,
    mov_d,
    neg_s,
    neg_d,
    abs_s,
    abs_d,
    trunc_w_s,
    trunc_w_d,
    trunc_l_s,
    trunc_l_d,
    cvt_s_d,
    cvt_d_s,
    cvt_s_w,
    cvt_d_w,
    cvt_s_l,
    cvt_d_l,
    movn_s,
    movn_d,
    movz_s,
    movz_d,
    movf_s,
    movf_d,
    movt_s,
    movt_d,
    c_eq_s,
    c_eq_d,
    c_olt_s,
    c_olt_d,
    c_ole_s,
    c_ole_d,
    c_un_s,
    c_un_d,
    // release 6: all bits of d, or none
    cmp_eq_s,
    cmp_eq_d,
    cmp_lt_s,
    cmp_lt_d,
    cmp_le_s,
    cmp_le_d,
    cmp_un_s,
    cmp_un_d,
    mfc1,
    mtc1,
    mfhc1,
    mthc1,
    dmfc1,
    dmtc1,
    // jumps; `imm` is from the jump itself, in bytes
    beq,
    bne,
    blez,
    bgtz,
    bltz,
    bgez,
    bc1f,
    bc1t,
    bc1eqz,
    bc1nez,
    b,
    bal,
    jr,
    jalr,
    /// `jr` where release 6 has only `jalr $0`.
    jr6,
    sync,
    @"break",
    teq,
    syscall,
    rdhwr,
    // the caller's
    sym,
    call,
    tail,
    /// $gp gets its value, from the address of the function in $t9 or without it.
    gp,
};

pub const M = struct {
    op: Op,
    d: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    /// ext: how many bits; lsa: the shift, 1 to 4.
    c: u8 = 0,
    imm: i64 = 0,
    /// A block, or a symbol.
    aux: u32 = ir.none,
    loc: u32 = 0,
};

const F = enum {
    none,
    /// rd, rs, rt
    r,
    /// rd, rt, sa
    sh,
    /// rd, rt, rs
    shv,
    /// rt, rs, a signed number
    i,
    /// rt, rs, 16 bits as they are
    u,
    /// rt, 16 bits
    lui,
    load,
    store,
    /// as those, but the number has 9 bits
    load9,
    store9,
    /// rs, rt
    md,
    /// rd
    mf,
    /// rd and rt, rs
    count,
    /// rd, rs
    count6,
    /// rd, rt
    swab,
    ext,
    lsa,
    /// fd, fs, ft
    f3,
    /// fd, fs
    f2,
    /// fd, fs, rt
    fr,
    /// fs, ft
    fc,
    /// rt, fs
    from,
    to,
    /// rs, rt, how far
    b2,
    /// rs, how far
    b1,
    /// ft, how far
    bf,
    /// how far
    b0,
    /// rs
    jr,
    /// rd, rs
    jalr,
    code,
    trap,
    hwr,
    pseudo,
};

pub const Info = struct {
    f: F,
    e: u32 = 0,
    /// Only with registers of 64 bits.
    wide: bool = false,
    /// The first release that has it, and the last.
    first: u8 = 1,
    last: u8 = 6,
};

const special2: u32 = 0x1c << 26;
const special3: u32 = 0x1f << 26;
const cop1: u32 = 0x11 << 26;
const S: u32 = cop1 | (0x10 << 21);
const D: u32 = cop1 | (0x11 << 21);
const W: u32 = cop1 | (0x14 << 21);
const L: u32 = cop1 | (0x15 << 21);

pub fn info(op: Op) Info {
    return switch (op) {
        .nop => .{ .f = .none },
        .addu => .{ .f = .r, .e = 0x21 },
        .subu => .{ .f = .r, .e = 0x23 },
        .daddu => .{ .f = .r, .e = 0x2d, .wide = true },
        .dsubu => .{ .f = .r, .e = 0x2f, .wide = true },
        .@"and" => .{ .f = .r, .e = 0x24 },
        .@"or" => .{ .f = .r, .e = 0x25 },
        .xor => .{ .f = .r, .e = 0x26 },
        .nor => .{ .f = .r, .e = 0x27 },
        .slt => .{ .f = .r, .e = 0x2a },
        .sltu => .{ .f = .r, .e = 0x2b },
        .addiu => .{ .f = .i, .e = 0x09 << 26 },
        .daddiu => .{ .f = .i, .e = 0x19 << 26, .wide = true },
        .slti => .{ .f = .i, .e = 0x0a << 26 },
        .sltiu => .{ .f = .i, .e = 0x0b << 26 },
        .andi => .{ .f = .u, .e = 0x0c << 26 },
        .ori => .{ .f = .u, .e = 0x0d << 26 },
        .xori => .{ .f = .u, .e = 0x0e << 26 },
        .lui => .{ .f = .lui, .e = 0x0f << 26 },
        .sll => .{ .f = .sh, .e = 0x00 },
        .srl => .{ .f = .sh, .e = 0x02 },
        .sra => .{ .f = .sh, .e = 0x03 },
        .rotr => .{ .f = .sh, .e = 0x02 | (1 << 21), .first = 2 },
        .dsll => .{ .f = .sh, .e = 0x38, .wide = true },
        .dsrl => .{ .f = .sh, .e = 0x3a, .wide = true },
        .dsra => .{ .f = .sh, .e = 0x3b, .wide = true },
        .drotr => .{ .f = .sh, .e = 0x3a | (1 << 21), .wide = true, .first = 2 },
        .sllv => .{ .f = .shv, .e = 0x04 },
        .srlv => .{ .f = .shv, .e = 0x06 },
        .srav => .{ .f = .shv, .e = 0x07 },
        .dsllv => .{ .f = .shv, .e = 0x14, .wide = true },
        .dsrlv => .{ .f = .shv, .e = 0x16, .wide = true },
        .dsrav => .{ .f = .shv, .e = 0x17, .wide = true },
        .mult => .{ .f = .md, .e = 0x18, .last = 5 },
        .multu => .{ .f = .md, .e = 0x19, .last = 5 },
        .dmult => .{ .f = .md, .e = 0x1c, .wide = true, .last = 5 },
        .dmultu => .{ .f = .md, .e = 0x1d, .wide = true, .last = 5 },
        .div => .{ .f = .md, .e = 0x1a, .last = 5 },
        .divu => .{ .f = .md, .e = 0x1b, .last = 5 },
        .ddiv => .{ .f = .md, .e = 0x1e, .wide = true, .last = 5 },
        .ddivu => .{ .f = .md, .e = 0x1f, .wide = true, .last = 5 },
        .mfhi => .{ .f = .mf, .e = 0x10, .last = 5 },
        .mflo => .{ .f = .mf, .e = 0x12, .last = 5 },
        .mul => .{ .f = .r, .e = special2 | 0x02, .last = 5 },
        .mul6 => .{ .f = .r, .e = 0x98, .first = 6 },
        .muh => .{ .f = .r, .e = 0xd8, .first = 6 },
        .muhu => .{ .f = .r, .e = 0xd9, .first = 6 },
        .div6 => .{ .f = .r, .e = 0x9a, .first = 6 },
        .mod => .{ .f = .r, .e = 0xda, .first = 6 },
        .divu6 => .{ .f = .r, .e = 0x9b, .first = 6 },
        .modu => .{ .f = .r, .e = 0xdb, .first = 6 },
        .dmul => .{ .f = .r, .e = 0x9c, .wide = true, .first = 6 },
        .dmuh => .{ .f = .r, .e = 0xdc, .wide = true, .first = 6 },
        .dmuhu => .{ .f = .r, .e = 0xdd, .wide = true, .first = 6 },
        .ddiv6 => .{ .f = .r, .e = 0x9e, .wide = true, .first = 6 },
        .dmod => .{ .f = .r, .e = 0xde, .wide = true, .first = 6 },
        .ddivu6 => .{ .f = .r, .e = 0x9f, .wide = true, .first = 6 },
        .dmodu => .{ .f = .r, .e = 0xdf, .wide = true, .first = 6 },
        .clz => .{ .f = .count, .e = special2 | 0x20, .last = 5 },
        .dclz => .{ .f = .count, .e = special2 | 0x24, .wide = true, .last = 5 },
        .clz6 => .{ .f = .count6, .e = 0x50, .first = 6 },
        .dclz6 => .{ .f = .count6, .e = 0x52, .wide = true, .first = 6 },
        .seb => .{ .f = .swab, .e = special3 | (0x10 << 6) | 0x20, .first = 2 },
        .seh => .{ .f = .swab, .e = special3 | (0x18 << 6) | 0x20, .first = 2 },
        .wsbh => .{ .f = .swab, .e = special3 | (0x02 << 6) | 0x20, .first = 2 },
        .dsbh => .{ .f = .swab, .e = special3 | (0x02 << 6) | 0x24, .wide = true, .first = 2 },
        .dshd => .{ .f = .swab, .e = special3 | (0x05 << 6) | 0x24, .wide = true, .first = 2 },
        .ext => .{ .f = .ext, .e = special3, .first = 2 },
        .dext => .{ .f = .ext, .e = special3 | 0x03, .wide = true, .first = 2 },
        .movn => .{ .f = .r, .e = 0x0b, .last = 5 },
        .movz => .{ .f = .r, .e = 0x0a, .last = 5 },
        .movf => .{ .f = .r, .e = 0x01, .last = 5 },
        .movt => .{ .f = .r, .e = 0x01 | (1 << 16), .last = 5 },
        .seleqz => .{ .f = .r, .e = 0x35, .first = 6 },
        .selnez => .{ .f = .r, .e = 0x37, .first = 6 },
        .lsa => .{ .f = .lsa, .e = 0x05, .first = 6 },
        .dlsa => .{ .f = .lsa, .e = 0x15, .wide = true, .first = 6 },
        .lb => .{ .f = .load, .e = 0x20 << 26 },
        .lbu => .{ .f = .load, .e = 0x24 << 26 },
        .lh => .{ .f = .load, .e = 0x21 << 26 },
        .lhu => .{ .f = .load, .e = 0x25 << 26 },
        .lw => .{ .f = .load, .e = 0x23 << 26 },
        .lwu => .{ .f = .load, .e = 0x27 << 26, .wide = true },
        .ld => .{ .f = .load, .e = 0x37 << 26, .wide = true },
        .sb => .{ .f = .store, .e = 0x28 << 26 },
        .sh => .{ .f = .store, .e = 0x29 << 26 },
        .sw => .{ .f = .store, .e = 0x2b << 26 },
        .sd => .{ .f = .store, .e = 0x3f << 26, .wide = true },
        .lwl => .{ .f = .load, .e = 0x22 << 26, .last = 5 },
        .lwr => .{ .f = .load, .e = 0x26 << 26, .last = 5 },
        .swl => .{ .f = .store, .e = 0x2a << 26, .last = 5 },
        .swr => .{ .f = .store, .e = 0x2e << 26, .last = 5 },
        .ll => .{ .f = .load, .e = 0x30 << 26, .last = 5 },
        .sc => .{ .f = .store, .e = 0x38 << 26, .last = 5 },
        .lld => .{ .f = .load, .e = 0x34 << 26, .wide = true, .last = 5 },
        .scd => .{ .f = .store, .e = 0x3c << 26, .wide = true, .last = 5 },
        .ll6 => .{ .f = .load9, .e = special3 | 0x36, .first = 6 },
        .sc6 => .{ .f = .store9, .e = special3 | 0x26, .first = 6 },
        .lld6 => .{ .f = .load9, .e = special3 | 0x37, .wide = true, .first = 6 },
        .scd6 => .{ .f = .store9, .e = special3 | 0x27, .wide = true, .first = 6 },
        .lwc1 => .{ .f = .load, .e = 0x31 << 26 },
        .ldc1 => .{ .f = .load, .e = 0x35 << 26 },
        .swc1 => .{ .f = .store, .e = 0x39 << 26 },
        .sdc1 => .{ .f = .store, .e = 0x3d << 26 },
        .add_s => .{ .f = .f3, .e = S | 0 },
        .add_d => .{ .f = .f3, .e = D | 0 },
        .sub_s => .{ .f = .f3, .e = S | 1 },
        .sub_d => .{ .f = .f3, .e = D | 1 },
        .mul_s => .{ .f = .f3, .e = S | 2 },
        .mul_d => .{ .f = .f3, .e = D | 2 },
        .div_s => .{ .f = .f3, .e = S | 3 },
        .div_d => .{ .f = .f3, .e = D | 3 },
        .sqrt_s => .{ .f = .f2, .e = S | 4 },
        .sqrt_d => .{ .f = .f2, .e = D | 4 },
        .abs_s => .{ .f = .f2, .e = S | 5 },
        .abs_d => .{ .f = .f2, .e = D | 5 },
        .mov_s => .{ .f = .f2, .e = S | 6 },
        .mov_d => .{ .f = .f2, .e = D | 6 },
        .neg_s => .{ .f = .f2, .e = S | 7 },
        .neg_d => .{ .f = .f2, .e = D | 7 },
        .trunc_l_s => .{ .f = .f2, .e = S | 0x09, .wide = true },
        .trunc_l_d => .{ .f = .f2, .e = D | 0x09, .wide = true },
        .trunc_w_s => .{ .f = .f2, .e = S | 0x0d },
        .trunc_w_d => .{ .f = .f2, .e = D | 0x0d },
        .cvt_s_d => .{ .f = .f2, .e = D | 0x20 },
        .cvt_s_w => .{ .f = .f2, .e = W | 0x20 },
        .cvt_s_l => .{ .f = .f2, .e = L | 0x20, .wide = true },
        .cvt_d_s => .{ .f = .f2, .e = S | 0x21 },
        .cvt_d_w => .{ .f = .f2, .e = W | 0x21 },
        .cvt_d_l => .{ .f = .f2, .e = L | 0x21, .wide = true },
        .movf_s => .{ .f = .f2, .e = S | 0x11, .last = 5 },
        .movf_d => .{ .f = .f2, .e = D | 0x11, .last = 5 },
        .movt_s => .{ .f = .f2, .e = S | 0x11 | (1 << 16), .last = 5 },
        .movt_d => .{ .f = .f2, .e = D | 0x11 | (1 << 16), .last = 5 },
        .movz_s => .{ .f = .fr, .e = S | 0x12, .last = 5 },
        .movz_d => .{ .f = .fr, .e = D | 0x12, .last = 5 },
        .movn_s => .{ .f = .fr, .e = S | 0x13, .last = 5 },
        .movn_d => .{ .f = .fr, .e = D | 0x13, .last = 5 },
        .c_un_s => .{ .f = .fc, .e = S | 0x31, .last = 5 },
        .c_un_d => .{ .f = .fc, .e = D | 0x31, .last = 5 },
        .c_eq_s => .{ .f = .fc, .e = S | 0x32, .last = 5 },
        .c_eq_d => .{ .f = .fc, .e = D | 0x32, .last = 5 },
        .c_olt_s => .{ .f = .fc, .e = S | 0x34, .last = 5 },
        .c_olt_d => .{ .f = .fc, .e = D | 0x34, .last = 5 },
        .c_ole_s => .{ .f = .fc, .e = S | 0x36, .last = 5 },
        .c_ole_d => .{ .f = .fc, .e = D | 0x36, .last = 5 },
        .cmp_un_s => .{ .f = .f3, .e = W | 1, .first = 6 },
        .cmp_un_d => .{ .f = .f3, .e = L | 1, .first = 6 },
        .cmp_eq_s => .{ .f = .f3, .e = W | 2, .first = 6 },
        .cmp_eq_d => .{ .f = .f3, .e = L | 2, .first = 6 },
        .cmp_lt_s => .{ .f = .f3, .e = W | 4, .first = 6 },
        .cmp_lt_d => .{ .f = .f3, .e = L | 4, .first = 6 },
        .cmp_le_s => .{ .f = .f3, .e = W | 6, .first = 6 },
        .cmp_le_d => .{ .f = .f3, .e = L | 6, .first = 6 },
        .mfc1 => .{ .f = .from, .e = cop1 },
        .dmfc1 => .{ .f = .from, .e = cop1 | (1 << 21), .wide = true },
        .mfhc1 => .{ .f = .from, .e = cop1 | (3 << 21), .first = 2 },
        .mtc1 => .{ .f = .to, .e = cop1 | (4 << 21) },
        .dmtc1 => .{ .f = .to, .e = cop1 | (5 << 21), .wide = true },
        .mthc1 => .{ .f = .to, .e = cop1 | (7 << 21), .first = 2 },
        .beq => .{ .f = .b2, .e = 0x04 << 26 },
        .bne => .{ .f = .b2, .e = 0x05 << 26 },
        .blez => .{ .f = .b1, .e = 0x06 << 26 },
        .bgtz => .{ .f = .b1, .e = 0x07 << 26 },
        .bltz => .{ .f = .b1, .e = 0x01 << 26 },
        .bgez => .{ .f = .b1, .e = (0x01 << 26) | (1 << 16) },
        .bc1f => .{ .f = .b0, .e = cop1 | (8 << 21), .last = 5 },
        .bc1t => .{ .f = .b0, .e = cop1 | (8 << 21) | (1 << 16), .last = 5 },
        .bc1eqz => .{ .f = .bf, .e = cop1 | (9 << 21), .first = 6 },
        .bc1nez => .{ .f = .bf, .e = cop1 | (13 << 21), .first = 6 },
        .b => .{ .f = .b0, .e = 0x04 << 26 },
        .bal => .{ .f = .b0, .e = (0x01 << 26) | (0x11 << 16) },
        .jr => .{ .f = .jr, .e = 0x08, .last = 5 },
        .jr6 => .{ .f = .jr, .e = 0x09, .first = 6 },
        .jalr => .{ .f = .jalr, .e = 0x09 },
        .sync => .{ .f = .none, .e = 0x0f },
        .syscall => .{ .f = .none, .e = 0x0c },
        .@"break" => .{ .f = .code, .e = 0x0d },
        .teq => .{ .f = .trap, .e = 0x34 },
        .rdhwr => .{ .f = .hwr, .e = special3 | 0x3b, .first = 2 },
        .sym, .call, .tail, .gp => .{ .f = .pseudo },
    };
}

pub fn fits16(x: i64) bool {
    return x >= -0x8000 and x < 0x8000;
}
pub fn fitsU16(x: i64) bool {
    return x >= 0 and x < 0x10000;
}

pub fn isBranch(op: Op) bool {
    return switch (info(op).f) {
        .b2, .b1, .bf => true,
        .b0 => op != .b and op != .bal,
        else => false,
    };
}
/// It has a delay slot: the instruction behind it runs before the jump is taken.
pub fn isJump(op: Op) bool {
    return switch (info(op).f) {
        .b2, .b1, .bf, .b0, .jr, .jalr => true,
        else => false,
    };
}
pub fn invert(op: Op) Op {
    return switch (op) {
        .beq => .bne,
        .bne => .beq,
        .blez => .bgtz,
        .bgtz => .blez,
        .bltz => .bgez,
        .bgez => .bltz,
        .bc1f => .bc1t,
        .bc1t => .bc1f,
        .bc1eqz => .bc1nez,
        .bc1nez => .bc1eqz,
        else => op,
    };
}

fn half(x: i64) Error!u32 {
    if (!fits16(x)) return error.Unsupported;
    return @as(u16, @bitCast(@as(i16, @intCast(x))));
}
fn far(x: i64) Error!u32 {
    if (x & 3 != 0) return error.Unsupported;
    return half((x - 4) >> 2);
}

pub fn encode(m: M) Error!u32 {
    const i = info(m.op);
    const d: u32 = m.d & 31;
    const a: u32 = m.a & 31;
    const b: u32 = m.b & 31;
    return i.e | switch (i.f) {
        .none => @as(u32, 0),
        .r => (a << 21) | (b << 16) | (d << 11),
        .sh => blk: {
            if (m.imm < 0 or m.imm > 63 or (m.imm > 31 and !i.wide)) return error.Unsupported;
            const n: u32 = @intCast(m.imm);
            // 32 more: another operation, 4 further on.
            break :blk (a << 16) | (d << 11) | ((n & 31) << 6) | (if (n > 31) @as(u32, 4) else 0);
        },
        .shv => (b << 21) | (a << 16) | (d << 11),
        .i, .load => (a << 21) | (d << 16) | try half(m.imm),
        .u => blk: {
            if (!fitsU16(m.imm)) return error.Unsupported;
            break :blk (a << 21) | (d << 16) | @as(u32, @intCast(m.imm));
        },
        .lui => blk: {
            if (!fitsU16(m.imm)) return error.Unsupported;
            break :blk (d << 16) | @as(u32, @intCast(m.imm));
        },
        .store => (a << 21) | (b << 16) | try half(m.imm),
        .load9, .store9 => blk: {
            if (m.imm < -256 or m.imm > 255) return error.Unsupported;
            const n: u32 = @as(u9, @bitCast(@as(i9, @intCast(m.imm))));
            break :blk (a << 21) | ((if (i.f == .load9) d else b) << 16) | (n << 7);
        },
        .md => (a << 21) | (b << 16),
        .mf => d << 11,
        .count => (a << 21) | (d << 16) | (d << 11),
        .count6 => (a << 21) | (d << 11),
        .swab => (a << 16) | (d << 11),
        .ext => blk: {
            if (m.imm < 0 or m.imm > 31 or m.c == 0 or m.c > 32 or (!i.wide and m.imm + m.c > 32)) return error.Unsupported;
            break :blk (a << 21) | (d << 16) | (@as(u32, m.c - 1) << 11) | (@as(u32, @intCast(m.imm)) << 6);
        },
        .lsa => blk: {
            if (m.c < 1 or m.c > 4) return error.Unsupported;
            break :blk (a << 21) | (b << 16) | (d << 11) | (@as(u32, m.c - 1) << 6);
        },
        .f3, .fr => (b << 16) | (a << 11) | (d << 6),
        .f2 => (a << 11) | (d << 6),
        .fc => (b << 16) | (a << 11),
        .from => (d << 16) | (a << 11),
        .to => (a << 16) | (d << 11),
        .b2 => (a << 21) | (b << 16) | try far(m.imm),
        .b1 => (a << 21) | try far(m.imm),
        .bf => (a << 16) | try far(m.imm),
        .b0 => try far(m.imm),
        .jr => a << 21,
        .jalr => (a << 21) | (d << 11),
        .code => (@as(u32, @truncate(@as(u64, @bitCast(m.imm)))) & 0x3ff) << 16,
        .trap => (a << 21) | (b << 16) | ((@as(u32, @truncate(@as(u64, @bitCast(m.imm)))) & 0x3ff) << 6),
        .hwr => (d << 16) | ((@as(u32, @truncate(@as(u64, @bitCast(m.imm)))) & 31) << 11),
        .pseudo => return error.Unsupported,
    };
}

pub const li_max = 6;
/// d <- x. Of `wide` registers the upper half is written too; else `x` is sign-extended already.
pub fn li(d: u8, x: i64, buf: *[li_max]M) []M {
    var n: usize = 0;
    constant(d, x, buf, &n);
    return buf[0..n];
}
fn constant(d: u8, x: i64, buf: *[li_max]M, n: *usize) void {
    const Put = struct {
        fn one(b: *[li_max]M, k: *usize, m: M) void {
            b[k.*] = m;
            k.* += 1;
        }
    };
    if (fits16(x)) return Put.one(buf, n, .{ .op = .addiu, .d = d, .imm = x });
    if (fitsU16(x)) return Put.one(buf, n, .{ .op = .ori, .d = d, .imm = x });
    if (x == ir.signExtend(x, 32)) {
        Put.one(buf, n, .{ .op = .lui, .d = d, .imm = (x >> 16) & 0xffff });
        if (x & 0xffff != 0) Put.one(buf, n, .{ .op = .ori, .d = d, .a = d, .imm = x & 0xffff });
        return;
    }
    const k: u6 = @intCast(@ctz(x));
    if (k >= 16 or fits16(x >> k)) {
        constant(d, x >> k, buf, n);
        return Put.one(buf, n, .{ .op = .dsll, .d = d, .a = d, .imm = k });
    }
    constant(d, x >> 16, buf, n);
    Put.one(buf, n, .{ .op = .dsll, .d = d, .a = d, .imm = 16 });
    Put.one(buf, n, .{ .op = .ori, .d = d, .a = d, .imm = x & 0xffff });
}

/// What an instruction reads and writes, a bit for each register (0 is never in it). Null: it may
/// not change places with a jump.
pub const Effect = struct { reads: u64 = 0, writes: u64 = 0 };
pub fn effect(m: *const M) ?Effect {
    const Bit = struct {
        fn of(g: u8) u64 {
            return if (g == 0) 0 else @as(u64, 1) << @as(u6, @intCast(g & 63));
        }
        /// Of a register for floats: with its neighbour, which may be its other half.
        fn two(g: u8) u64 {
            return @as(u64, 3) << @as(u6, @intCast(g & 62));
        }
    };
    const d = Bit.of(m.d);
    const a = Bit.of(m.a);
    const b = Bit.of(m.b);
    return switch (info(m.op).f) {
        .r => switch (m.op) {
            .movf, .movt => .{ .reads = a | d, .writes = d },
            .movn, .movz => .{ .reads = a | b | d, .writes = d },
            else => .{ .reads = a | b, .writes = d },
        },
        .sh, .i, .u, .count6, .swab, .ext, .count => .{ .reads = a, .writes = d },
        .shv, .lsa => .{ .reads = a | b, .writes = d },
        .lui => .{ .writes = d },
        .load => switch (m.op) {
            .ll, .lld => null,
            .lwl, .lwr => .{ .reads = a | d, .writes = d },
            else => .{ .reads = a, .writes = if (m.d >= vec) Bit.two(m.d) else d },
        },
        .store => switch (m.op) {
            .sc, .scd => null,
            else => .{ .reads = a | (if (m.b >= vec) Bit.two(m.b) else b) },
        },
        .f3 => .{ .reads = Bit.two(m.a) | Bit.two(m.b), .writes = Bit.two(m.d) },
        .f2 => .{ .reads = Bit.two(m.a) | Bit.two(m.d), .writes = Bit.two(m.d) },
        .fr => .{ .reads = Bit.two(m.a) | Bit.two(m.d) | b, .writes = Bit.two(m.d) },
        .from => .{ .reads = Bit.two(m.a), .writes = d },
        .to => .{ .reads = a | Bit.two(m.d), .writes = Bit.two(m.d) },
        else => null,
    };
}

test "words from the manual" {
    const Case = struct { M, u32 };
    for ([_]Case{
        .{ .{ .op = .nop }, 0x00000000 },
        .{ .{ .op = .addiu, .d = sp, .a = sp, .imm = -32 }, 0x27bdffe0 },
        .{ .{ .op = .daddiu, .d = sp, .a = sp, .imm = -16 }, 0x67bdfff0 },
        .{ .{ .op = .lw, .d = ra, .a = sp, .imm = 28 }, 0x8fbf001c },
        .{ .{ .op = .sw, .b = ra, .a = sp, .imm = 28 }, 0xafbf001c },
        .{ .{ .op = .ld, .d = ra, .a = sp, .imm = 8 }, 0xdfbf0008 },
        .{ .{ .op = .sd, .b = gp, .a = sp, .imm = 0 }, 0xffbc0000 },
        .{ .{ .op = .jr, .a = ra }, 0x03e00008 },
        .{ .{ .op = .jr6, .a = ra }, 0x03e00009 },
        .{ .{ .op = .jalr, .d = ra, .a = t9 }, 0x0320f809 },
        .{ .{ .op = .addu, .d = 2, .a = 4, .b = 5 }, 0x00851021 },
        .{ .{ .op = .addu, .d = gp, .a = gp, .b = t9 }, 0x0399e021 },
        .{ .{ .op = .daddu, .d = gp, .a = gp, .b = t9 }, 0x0399e02d },
        .{ .{ .op = .@"or", .d = 2, .a = 4 }, 0x00801025 },
        .{ .{ .op = .nor, .d = 2, .a = 4 }, 0x00801027 },
        .{ .{ .op = .lui, .d = gp, .imm = 2 }, 0x3c1c0002 },
        .{ .{ .op = .ori, .d = 2, .a = 2, .imm = 0xffff }, 0x3442ffff },
        .{ .{ .op = .sll, .d = 2, .a = 4, .imm = 3 }, 0x000410c0 },
        .{ .{ .op = .sllv, .d = 2, .a = 4, .b = 5 }, 0x00a41004 },
        .{ .{ .op = .rotr, .d = 2, .a = 2, .imm = 16 }, 0x00221402 },
        .{ .{ .op = .dsll, .d = 2, .a = 4, .imm = 32 }, 0x0004103c },
        .{ .{ .op = .dsrl, .d = 2, .a = 2, .imm = 63 }, 0x000217fe },
        .{ .{ .op = .dsra, .d = 2, .a = 2, .imm = 1 }, 0x0002107b },
        .{ .{ .op = .mult, .a = 4, .b = 5 }, 0x00850018 },
        .{ .{ .op = .mflo, .d = 2 }, 0x00001012 },
        .{ .{ .op = .mfhi, .d = 2 }, 0x00001010 },
        .{ .{ .op = .mul, .d = 2, .a = 4, .b = 5 }, 0x70851002 },
        .{ .{ .op = .mul6, .d = 2, .a = 4, .b = 5 }, 0x00851098 },
        .{ .{ .op = .modu, .d = 2, .a = 4, .b = 5 }, 0x008510db },
        .{ .{ .op = .clz, .d = 2, .a = 4 }, 0x70821020 },
        .{ .{ .op = .clz6, .d = 2, .a = 4 }, 0x00801050 },
        .{ .{ .op = .seb, .d = 2, .a = 4 }, 0x7c041420 },
        .{ .{ .op = .seh, .d = 2, .a = 4 }, 0x7c041620 },
        .{ .{ .op = .wsbh, .d = 2, .a = 4 }, 0x7c0410a0 },
        .{ .{ .op = .dsbh, .d = 2, .a = 4 }, 0x7c0410a4 },
        .{ .{ .op = .dshd, .d = 2, .a = 2 }, 0x7c021164 },
        .{ .{ .op = .ext, .d = 2, .a = 4, .imm = 8, .c = 8 }, 0x7c823a00 },
        .{ .{ .op = .dext, .d = 2, .a = 4, .c = 32 }, 0x7c82f803 },
        .{ .{ .op = .movn, .d = 2, .a = 5, .b = 4 }, 0x00a4100b },
        .{ .{ .op = .movt, .d = 2 }, 0x00011001 },
        .{ .{ .op = .ll, .d = 2, .a = 4 }, 0xc0820000 },
        .{ .{ .op = .sc, .b = 15, .a = 4 }, 0xe08f0000 },
        .{ .{ .op = .ll6, .d = 2, .a = 4 }, 0x7c820036 },
        .{ .{ .op = .ldc1, .d = vec + 12, .a = sp, .imm = 16 }, 0xd7ac0010 },
        .{ .{ .op = .mtc1, .d = vec + 12, .a = 4 }, 0x44846000 },
        .{ .{ .op = .mfc1, .d = 2, .a = vec }, 0x44020000 },
        .{ .{ .op = .mthc1, .d = vec + 12, .a = 5 }, 0x44e56000 },
        .{ .{ .op = .dmfc1, .d = 2, .a = vec + 12 }, 0x44226000 },
        .{ .{ .op = .add_s, .d = vec, .a = vec + 12, .b = vec + 14 }, 0x460e6000 },
        .{ .{ .op = .add_d, .d = vec, .a = vec + 12, .b = vec + 14 }, 0x462e6000 },
        .{ .{ .op = .mov_d, .d = vec + 2, .a = vec }, 0x46200086 },
        .{ .{ .op = .cvt_d_w, .d = vec, .a = vec }, 0x46800021 },
        .{ .{ .op = .trunc_w_d, .d = vec, .a = vec + 12 }, 0x4620600d },
        .{ .{ .op = .c_olt_d, .a = vec + 12, .b = vec + 14 }, 0x462e6034 },
        .{ .{ .op = .cmp_lt_d, .d = vec, .a = vec + 12, .b = vec + 14 }, 0x46ae6004 },
        .{ .{ .op = .bc1t, .imm = 12 }, 0x45010002 },
        .{ .{ .op = .bc1nez, .a = vec + 1, .imm = 12 }, 0x45a10002 },
        .{ .{ .op = .beq, .a = 4, .b = 5, .imm = 4 }, 0x10850000 },
        .{ .{ .op = .bne, .a = 4, .imm = -4 }, 0x1480fffe },
        .{ .{ .op = .bgez, .a = 4, .imm = 8 }, 0x04810001 },
        .{ .{ .op = .b, .imm = 0 }, 0x1000ffff },
        .{ .{ .op = .bal, .imm = 8 }, 0x04110001 },
        .{ .{ .op = .sync }, 0x0000000f },
        .{ .{ .op = .syscall }, 0x0000000c },
        .{ .{ .op = .@"break" }, 0x0000000d },
        .{ .{ .op = .teq, .a = 4, .b = 0, .imm = 7 }, 0x008001f4 },
        .{ .{ .op = .rdhwr, .d = 3, .imm = 29 }, 0x7c03e83b },
    }) |c| try std.testing.expectEqual(c[1], try encode(c[0]));
}

test "a constant is what its instructions make" {
    var buf: [li_max]M = undefined;
    var r = std.Random.DefaultPrng.init(1);
    const random = r.random();
    for (0..4000) |k| {
        var x: i64 = random.int(i64);
        x = @as(i64, @bitCast(@as(u64, @bitCast(x)) >> random.int(u6)));
        if (k % 3 == 0) x &= ~@as(i64, 0xffff0000);
        if (k % 5 == 0) x <<= random.int(u6);
        if (k % 2 == 0) x = -%x;
        var v: i64 = 0x5555;
        for (li(2, x, &buf)) |m| {
            const a = if (m.a == 0) 0 else v;
            v = switch (m.op) {
                .addiu => a + m.imm,
                .ori => a | m.imm,
                .lui => ir.signExtend(m.imm << 16, 32),
                .dsll => a << @intCast(m.imm),
                else => return error.TestUnexpectedResult,
            };
            _ = try encode(m);
        }
        try std.testing.expectEqual(x, v);
    }
}
