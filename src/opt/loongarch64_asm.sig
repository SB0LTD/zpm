//! LoongArch instructions: a readable form (`M`) and its machine words. The names of `Op` are
//! the assembler's with `_` for `.`; `sext_b` and `sext_h` are its ext.w.b and ext.w.h, `sladd`
//! its alsl. Base integer and floating-point instructions of 64-bit processors, no vectors, and
//! the few that only processors of 32 bits need: `narrow` and `inReduced` say which those have.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const none = ir.none;

/// Register numbers: 0-31 general (r0 is zero), 32-63 floating. Flags are numbers 0-7 of their own.
pub const vec = 32;
pub const zero = 0;
pub const ra = 1;
pub const tp = 2;
pub const sp = 3;

/// What has to be there for an instruction: always, single precision, double precision.
pub const Ext = enum(u8) { i, f, d };

pub const Op = enum(u8) {
    // Constants and addresses
    lu12i_w, // d <- imm << 12, sign-extended
    lu32i_d, // imm into bits 32-51 of d, its sign above; the lower half stays
    lu52i_d, // d <- the lower 52 bits of a, imm above
    pcalau12i,
    pcaddu12i,
    pcaddu18i,
    // With a constant
    addi_w,
    addi_d,
    slti,
    sltui,
    andi, // 12 bits without a sign, for the next two as well
    ori,
    xori,
    slli_w,
    srli_w,
    srai_w,
    rotri_w,
    slli_d,
    srli_d,
    srai_d,
    rotri_d,
    bstrins_d, // the lowest bits of a into d: imm is where, see `field`
    bstrpick_d, // these bits of a, zeros above
    bstrins_w,
    bstrpick_w,
    // Registers
    add_w,
    add_d,
    sub_w,
    sub_d,
    slt,
    sltu,
    maskeqz, // b == 0 ? 0 : a
    masknez, // b != 0 ? 0 : a
    nor,
    @"and",
    @"or",
    xor,
    orn, // a | ~b
    andn, // a & ~b
    sll_w,
    srl_w,
    sra_w,
    sll_d,
    srl_d,
    sra_d,
    rotr_w,
    rotr_d,
    mul_w,
    mulh_w,
    mulh_wu,
    mul_d,
    mulh_d,
    mulh_du,
    div_w,
    mod_w,
    div_wu,
    mod_wu,
    div_d,
    mod_d,
    div_du,
    mod_du,
    sladd_w, // (a << imm) + b, imm 1 to 4
    sladd_wu, // the lower half of a << n plus b, zeros above: no address of 64 bits
    sladd_d,
    clz_w,
    ctz_w,
    clz_d,
    ctz_d,
    revb_2h,
    revb_2w,
    revb_d,
    sext_h,
    sext_b,
    // Memory: [a + imm], or [a + c]
    ld_b,
    ld_h,
    ld_w,
    ld_d,
    ld_bu,
    ld_hu,
    ld_wu,
    st_b, // of b
    st_h,
    st_w,
    st_d,
    ldx_b,
    ldx_h,
    ldx_w,
    ldx_d,
    ldx_bu,
    ldx_hu,
    ldx_wu,
    stx_b,
    stx_h,
    stx_w,
    stx_d,
    // In one step: [a], b goes in, d comes out
    ll_w,
    sc_w, // d goes in; then d is 1 if it was stored, else 0
    ll_d,
    sc_d,
    amswap_w,
    amswap_d,
    amadd_w,
    amadd_d,
    amswap_db_w, // nothing moves across these
    amswap_db_d,
    amadd_db_w,
    amadd_db_d,
    dbar,
    @"break",
    syscall,
    // Jumps, see `M.aux`
    b,
    bl,
    jirl,
    beq, // a, b
    bne,
    blt,
    bge,
    bltu,
    bgeu,
    beqz,
    bnez,
    bceqz, // a is a flag
    bcnez,
    // Floats
    fld_s,
    fst_s,
    fld_d,
    fst_d,
    fldx_s,
    fldx_d,
    fstx_s,
    fstx_d,
    fmadd_s, // a * b + c
    fmadd_d,
    fadd_s,
    fadd_d,
    fsub_s,
    fsub_d,
    fmul_s,
    fmul_d,
    fdiv_s,
    fdiv_d,
    fcopysign_s, // a with the sign of b
    fcopysign_d,
    fabs_s,
    fabs_d,
    fneg_s,
    fneg_d,
    fsqrt_s,
    fsqrt_d,
    fmov_s,
    fmov_d,
    movgr2fr_w,
    movgr2fr_d,
    movfr2gr_s,
    movfr2gr_d,
    movgr2frh_w, // into the upper half of d, whose lower one stays
    movfrh2gr_s, // the upper half of a
    movgr2fcc, // d is a flag: the lowest bit of a
    movfcc2gr,
    fcvt_s_d,
    fcvt_d_s,
    ftintrm_w_s, // down, up, towards zero; the integer lands in a float's register
    ftintrm_l_d,
    ftintrp_w_s,
    ftintrp_l_d,
    ftintrz_w_s,
    ftintrz_w_d,
    ftintrz_l_s,
    ftintrz_l_d,
    ffint_s_w,
    ffint_s_l,
    ffint_d_w,
    ffint_d_l,
    fcmp_clt_s, // d is a flag
    fcmp_ceq_s,
    fcmp_cle_s,
    fcmp_cune_s,
    fcmp_clt_d,
    fcmp_ceq_d,
    fcmp_cle_d,
    fcmp_cune_d,
    fsel, // c is a flag: b if it is set, else a
    // Not instructions: the sink fills in what the caller's symbol needs.
    sym, // d <- the address of `aux` + imm
    call, // aux; r1 is lost
    tail, // a jump to aux for good; r20 is lost
};

pub const M = struct {
    op: Op,
    d: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
    /// The result is a computation of this type, though the instruction only moves it (for the
    /// simulated processor: every "not a number" is the same one there).
    from: Ty = .void,
    imm: i64 = 0,
    /// Jumps: the block; `none`: imm is how many instructions of the list to go.
    aux: u32 = none,
    loc: u32 = 0,
};

pub const Fmt = enum {
    r, // d, a, b
    r1, // d, a
    r4, // d, a, b, c
    sa, // d, a, b, imm
    fc, // flag d, a, b
    sel, // d, a, b, flag c
    i12, // d, a, imm
    u12,
    i14, // d, a, imm: a multiple of 4
    s, // b, a, imm
    sh5, // d, a, imm
    sh6,
    bits, // d, a, imm: `field`
    bits5, // likewise, below bit 32
    u20, // d, imm
    rx, // d, a, c
    sx, // b, a, c
    code, // imm
    j16, // a, b, imm
    jr, // d, a, imm
    j21, // a, imm
    j26, // imm
    pseudo,
};
const Enc = struct { f: Fmt, x: Ext, w: u32 };

fn e(f: Fmt, x: Ext, w: u32) Enc {
    return .{ .f = f, .x = x, .w = w };
}

pub fn info(op: Op) Enc {
    return switch (op) {
        .lu12i_w => e(.u20, .i, 0x14000000),
        .lu32i_d => e(.u20, .i, 0x16000000),
        .lu52i_d => e(.i12, .i, 0x03000000),
        .pcalau12i => e(.u20, .i, 0x1a000000),
        .pcaddu12i => e(.u20, .i, 0x1c000000),
        .pcaddu18i => e(.u20, .i, 0x1e000000),
        .addi_w => e(.i12, .i, 0x02800000),
        .addi_d => e(.i12, .i, 0x02c00000),
        .slti => e(.i12, .i, 0x02000000),
        .sltui => e(.i12, .i, 0x02400000),
        .andi => e(.u12, .i, 0x03400000),
        .ori => e(.u12, .i, 0x03800000),
        .xori => e(.u12, .i, 0x03c00000),
        .slli_w => e(.sh5, .i, 0x00408000),
        .srli_w => e(.sh5, .i, 0x00448000),
        .srai_w => e(.sh5, .i, 0x00488000),
        .rotri_w => e(.sh5, .i, 0x004c8000),
        .slli_d => e(.sh6, .i, 0x00410000),
        .srli_d => e(.sh6, .i, 0x00450000),
        .srai_d => e(.sh6, .i, 0x00490000),
        .rotri_d => e(.sh6, .i, 0x004d0000),
        .bstrins_d => e(.bits, .i, 0x00800000),
        .bstrpick_d => e(.bits, .i, 0x00c00000),
        .bstrins_w => e(.bits5, .i, 0x00600000),
        .bstrpick_w => e(.bits5, .i, 0x00608000),
        .add_w => e(.r, .i, 0x00100000),
        .add_d => e(.r, .i, 0x00108000),
        .sub_w => e(.r, .i, 0x00110000),
        .sub_d => e(.r, .i, 0x00118000),
        .slt => e(.r, .i, 0x00120000),
        .sltu => e(.r, .i, 0x00128000),
        .maskeqz => e(.r, .i, 0x00130000),
        .masknez => e(.r, .i, 0x00138000),
        .nor => e(.r, .i, 0x00140000),
        .@"and" => e(.r, .i, 0x00148000),
        .@"or" => e(.r, .i, 0x00150000),
        .xor => e(.r, .i, 0x00158000),
        .orn => e(.r, .i, 0x00160000),
        .andn => e(.r, .i, 0x00168000),
        .sll_w => e(.r, .i, 0x00170000),
        .srl_w => e(.r, .i, 0x00178000),
        .sra_w => e(.r, .i, 0x00180000),
        .sll_d => e(.r, .i, 0x00188000),
        .srl_d => e(.r, .i, 0x00190000),
        .sra_d => e(.r, .i, 0x00198000),
        .rotr_w => e(.r, .i, 0x001b0000),
        .rotr_d => e(.r, .i, 0x001b8000),
        .mul_w => e(.r, .i, 0x001c0000),
        .mulh_w => e(.r, .i, 0x001c8000),
        .mulh_wu => e(.r, .i, 0x001d0000),
        .mul_d => e(.r, .i, 0x001d8000),
        .mulh_d => e(.r, .i, 0x001e0000),
        .mulh_du => e(.r, .i, 0x001e8000),
        .div_w => e(.r, .i, 0x00200000),
        .mod_w => e(.r, .i, 0x00208000),
        .div_wu => e(.r, .i, 0x00210000),
        .mod_wu => e(.r, .i, 0x00218000),
        .div_d => e(.r, .i, 0x00220000),
        .mod_d => e(.r, .i, 0x00228000),
        .div_du => e(.r, .i, 0x00230000),
        .mod_du => e(.r, .i, 0x00238000),
        .sladd_w => e(.sa, .i, 0x00040000),
        .sladd_wu => e(.sa, .i, 0x00060000),
        .sladd_d => e(.sa, .i, 0x002c0000),
        .clz_w => e(.r1, .i, 0x00001400),
        .ctz_w => e(.r1, .i, 0x00001c00),
        .clz_d => e(.r1, .i, 0x00002400),
        .ctz_d => e(.r1, .i, 0x00002c00),
        .revb_2h => e(.r1, .i, 0x00003000),
        .revb_2w => e(.r1, .i, 0x00003800),
        .revb_d => e(.r1, .i, 0x00003c00),
        .sext_h => e(.r1, .i, 0x00005800),
        .sext_b => e(.r1, .i, 0x00005c00),
        .ld_b => e(.i12, .i, 0x28000000),
        .ld_h => e(.i12, .i, 0x28400000),
        .ld_w => e(.i12, .i, 0x28800000),
        .ld_d => e(.i12, .i, 0x28c00000),
        .ld_bu => e(.i12, .i, 0x2a000000),
        .ld_hu => e(.i12, .i, 0x2a400000),
        .ld_wu => e(.i12, .i, 0x2a800000),
        .st_b => e(.s, .i, 0x29000000),
        .st_h => e(.s, .i, 0x29400000),
        .st_w => e(.s, .i, 0x29800000),
        .st_d => e(.s, .i, 0x29c00000),
        .ldx_b => e(.rx, .i, 0x38000000),
        .ldx_h => e(.rx, .i, 0x38040000),
        .ldx_w => e(.rx, .i, 0x38080000),
        .ldx_d => e(.rx, .i, 0x380c0000),
        .ldx_bu => e(.rx, .i, 0x38200000),
        .ldx_hu => e(.rx, .i, 0x38240000),
        .ldx_wu => e(.rx, .i, 0x38280000),
        .stx_b => e(.sx, .i, 0x38100000),
        .stx_h => e(.sx, .i, 0x38140000),
        .stx_w => e(.sx, .i, 0x38180000),
        .stx_d => e(.sx, .i, 0x381c0000),
        .ll_w => e(.i14, .i, 0x20000000),
        .sc_w => e(.i14, .i, 0x21000000),
        .ll_d => e(.i14, .i, 0x22000000),
        .sc_d => e(.i14, .i, 0x23000000),
        .amswap_w => e(.r, .i, 0x38600000),
        .amswap_d => e(.r, .i, 0x38608000),
        .amadd_w => e(.r, .i, 0x38610000),
        .amadd_d => e(.r, .i, 0x38618000),
        .amswap_db_w => e(.r, .i, 0x38690000),
        .amswap_db_d => e(.r, .i, 0x38698000),
        .amadd_db_w => e(.r, .i, 0x386a0000),
        .amadd_db_d => e(.r, .i, 0x386a8000),
        .dbar => e(.code, .i, 0x38720000),
        .@"break" => e(.code, .i, 0x002a0000),
        .syscall => e(.code, .i, 0x002b0000),
        .b => e(.j26, .i, 0x50000000),
        .bl => e(.j26, .i, 0x54000000),
        .jirl => e(.jr, .i, 0x4c000000),
        .beq => e(.j16, .i, 0x58000000),
        .bne => e(.j16, .i, 0x5c000000),
        .blt => e(.j16, .i, 0x60000000),
        .bge => e(.j16, .i, 0x64000000),
        .bltu => e(.j16, .i, 0x68000000),
        .bgeu => e(.j16, .i, 0x6c000000),
        .beqz => e(.j21, .i, 0x40000000),
        .bnez => e(.j21, .i, 0x44000000),
        .bceqz => e(.j21, .f, 0x48000000),
        .bcnez => e(.j21, .f, 0x48000100),
        .fld_s => e(.i12, .f, 0x2b000000),
        .fst_s => e(.s, .f, 0x2b400000),
        .fld_d => e(.i12, .d, 0x2b800000),
        .fst_d => e(.s, .d, 0x2bc00000),
        .fldx_s => e(.rx, .f, 0x38300000),
        .fldx_d => e(.rx, .d, 0x38340000),
        .fstx_s => e(.sx, .f, 0x38380000),
        .fstx_d => e(.sx, .d, 0x383c0000),
        .fmadd_s => e(.r4, .f, 0x08100000),
        .fmadd_d => e(.r4, .d, 0x08200000),
        .fadd_s => e(.r, .f, 0x01008000),
        .fadd_d => e(.r, .d, 0x01010000),
        .fsub_s => e(.r, .f, 0x01028000),
        .fsub_d => e(.r, .d, 0x01030000),
        .fmul_s => e(.r, .f, 0x01048000),
        .fmul_d => e(.r, .d, 0x01050000),
        .fdiv_s => e(.r, .f, 0x01068000),
        .fdiv_d => e(.r, .d, 0x01070000),
        .fcopysign_s => e(.r, .f, 0x01128000),
        .fcopysign_d => e(.r, .d, 0x01130000),
        .fabs_s => e(.r1, .f, 0x01140400),
        .fabs_d => e(.r1, .d, 0x01140800),
        .fneg_s => e(.r1, .f, 0x01141400),
        .fneg_d => e(.r1, .d, 0x01141800),
        .fsqrt_s => e(.r1, .f, 0x01144400),
        .fsqrt_d => e(.r1, .d, 0x01144800),
        .fmov_s => e(.r1, .f, 0x01149400),
        .fmov_d => e(.r1, .d, 0x01149800),
        .movgr2fr_w => e(.r1, .f, 0x0114a400),
        .movgr2fr_d => e(.r1, .d, 0x0114a800),
        .movfr2gr_s => e(.r1, .f, 0x0114b400),
        .movfr2gr_d => e(.r1, .d, 0x0114b800),
        .movgr2frh_w => e(.r1, .d, 0x0114ac00),
        .movfrh2gr_s => e(.r1, .d, 0x0114bc00),
        .movgr2fcc => e(.r1, .f, 0x0114d800),
        .movfcc2gr => e(.r1, .f, 0x0114dc00),
        .fcvt_s_d => e(.r1, .d, 0x01191800),
        .fcvt_d_s => e(.r1, .d, 0x01192400),
        .ftintrm_w_s => e(.r1, .f, 0x011a0400),
        .ftintrm_l_d => e(.r1, .d, 0x011a2800),
        .ftintrp_w_s => e(.r1, .f, 0x011a4400),
        .ftintrp_l_d => e(.r1, .d, 0x011a6800),
        .ftintrz_w_s => e(.r1, .f, 0x011a8400),
        .ftintrz_w_d => e(.r1, .d, 0x011a8800),
        .ftintrz_l_s => e(.r1, .f, 0x011aa400),
        .ftintrz_l_d => e(.r1, .d, 0x011aa800),
        .ffint_s_w => e(.r1, .f, 0x011d1000),
        .ffint_s_l => e(.r1, .f, 0x011d1800),
        .ffint_d_w => e(.r1, .d, 0x011d2000),
        .ffint_d_l => e(.r1, .d, 0x011d2800),
        .fcmp_clt_s => e(.fc, .f, 0x0c110000),
        .fcmp_ceq_s => e(.fc, .f, 0x0c120000),
        .fcmp_cle_s => e(.fc, .f, 0x0c130000),
        .fcmp_cune_s => e(.fc, .f, 0x0c1c0000),
        .fcmp_clt_d => e(.fc, .d, 0x0c210000),
        .fcmp_ceq_d => e(.fc, .d, 0x0c220000),
        .fcmp_cle_d => e(.fc, .d, 0x0c230000),
        .fcmp_cune_d => e(.fc, .d, 0x0c2c0000),
        .fsel => e(.sel, .f, 0x0d000000),
        .sym, .call, .tail => e(.pseudo, .i, 0),
    };
}

/// What does to a register of 32 bits what `op` does to one of 64; null: such a processor has nothing
/// of the kind. An i32 is the whole register there, so the instructions for it stay.
pub fn narrow(op: Op) ?Op {
    return switch (op) {
        .addi_d => .addi_w,
        .slli_d => .slli_w,
        .srli_d => .srli_w,
        .srai_d => .srai_w,
        .rotri_d => .rotri_w,
        .bstrins_d => .bstrins_w,
        .bstrpick_d => .bstrpick_w,
        .add_d => .add_w,
        .sub_d => .sub_w,
        .sll_d => .sll_w,
        .srl_d => .srl_w,
        .sra_d => .sra_w,
        .rotr_d => .rotr_w,
        .mul_d => .mul_w,
        .mulh_d => .mulh_w,
        .mulh_du => .mulh_wu,
        .div_d => .div_w,
        .mod_d => .mod_w,
        .div_du => .div_wu,
        .mod_du => .mod_wu,
        .sladd_d => .sladd_w,
        .clz_d => .clz_w,
        .ctz_d => .ctz_w,
        .ld_wu => .ld_w,
        .lu32i_d,
        .lu52i_d,
        .pcaddu18i,
        .sladd_wu,
        .revb_2w,
        .revb_d,
        .ld_d,
        .st_d,
        .ldx_b,
        .ldx_h,
        .ldx_w,
        .ldx_d,
        .ldx_bu,
        .ldx_hu,
        .ldx_wu,
        .stx_b,
        .stx_h,
        .stx_w,
        .stx_d,
        .ll_d,
        .sc_d,
        .amswap_w,
        .amswap_d,
        .amadd_w,
        .amadd_d,
        .amswap_db_w,
        .amswap_db_d,
        .amadd_db_w,
        .amadd_db_d,
        .fldx_s,
        .fldx_d,
        .fstx_s,
        .fstx_d,
        .movgr2fr_d,
        .movfr2gr_d,
        .ftintrm_l_d,
        .ftintrp_l_d,
        .ftintrz_l_s,
        .ftintrz_l_d,
        .ffint_s_l,
        .ffint_d_l,
        => null,
        else => op,
    };
}
/// LA32R, the smallest processors of 32 bits, have this one too, if processors of 32 bits do at all.
pub fn inReduced(op: Op) bool {
    return switch (op) {
        .pcalau12i,
        .rotri_w,
        .bstrins_w,
        .bstrpick_w,
        .maskeqz,
        .masknez,
        .orn,
        .andn,
        .rotr_w,
        .sladd_w,
        .clz_w,
        .ctz_w,
        .revb_2h,
        .sext_h,
        .sext_b,
        .beqz,
        .bnez,
        .movgr2fcc,
        .movfcc2gr,
        => false,
        else => true,
    };
}

pub fn fits12(x: i64) bool {
    return x >= -2048 and x < 2048;
}
/// What `andi`, `ori` and `xori` take.
pub fn fitsU12(x: i64) bool {
    return x >= 0 and x < 4096;
}
/// `imm` of `bstrins` and `bstrpick`: `n` bits from bit `lo` on.
pub fn field(lo: u32, n: u32) i64 {
    return lo | ((lo + n - 1) << 6);
}
fn within(x: i64, n: u6) bool {
    const h = @as(i64, 1) << (n - 1);
    return x >= -h and x < h;
}

pub fn isJump(op: Op) bool {
    return switch (info(op).f) {
        .j16, .j21, .j26 => true,
        else => false,
    };
}
/// The branch that is taken when `op` is not.
pub fn invert(op: Op) Op {
    return switch (op) {
        .beq => .bne,
        .bne => .beq,
        .blt => .bge,
        .bge => .blt,
        .bltu => .bgeu,
        .bgeu => .bltu,
        .beqz => .bnez,
        .bnez => .beqz,
        .bceqz => .bcnez,
        .bcnez => .bceqz,
        else => op,
    };
}
/// The jump `op` goes `x` bytes far.
pub fn reaches(op: Op, x: i64) bool {
    return within(x, switch (info(op).f) {
        .j16 => 18,
        .j21 => 23,
        else => 28,
    });
}

/// The machine word. Of jumps `m.imm` is the distance in bytes.
pub fn encode(m: M) ir.Error!u32 {
    const t = info(m.op);
    const d = @as(u32, m.d & 31);
    const a = @as(u32, m.a & 31) << 5;
    const b = @as(u32, m.b & 31);
    const c = @as(u32, m.c & 31);
    const x: u32 = @truncate(@as(u64, @bitCast(m.imm)));
    switch (t.f) {
        .r => return t.w | d | a | (b << 10),
        .r1 => return t.w | d | a,
        .r4 => return t.w | d | a | (b << 10) | (c << 15),
        .sa => {
            if (m.imm < 1 or m.imm > 4) return error.Unsupported;
            return t.w | d | a | (b << 10) | ((x - 1) << 15);
        },
        .fc => {
            if (m.d > 7) return error.Unsupported;
            return t.w | d | a | (b << 10);
        },
        .sel => {
            if (m.c > 7) return error.Unsupported;
            return t.w | d | a | (b << 10) | (c << 15);
        },
        .i12, .s => {
            if (!fits12(m.imm)) return error.Unsupported;
            return t.w | (if (t.f == .s) b else d) | a | ((x & 0xfff) << 10);
        },
        .u12 => {
            if (!fitsU12(m.imm)) return error.Unsupported;
            return t.w | d | a | (x << 10);
        },
        .i14 => {
            if (!within(m.imm, 16) or x & 3 != 0) return error.Unsupported;
            return t.w | d | a | (((x >> 2) & 0x3fff) << 10);
        },
        .sh5, .sh6 => {
            if (m.imm < 0 or m.imm >= @as(i64, if (t.f == .sh6) 64 else 32)) return error.Unsupported;
            return t.w | d | a | (x << 10);
        },
        .bits => {
            if (m.imm < 0 or m.imm > 0xfff or (x >> 6) < (x & 63)) return error.Unsupported;
            return t.w | d | a | (x << 10);
        },
        .bits5 => {
            const lo = x & 63;
            if (m.imm < 0 or m.imm > 0x7ff or lo > 31 or (x >> 6) < lo) return error.Unsupported;
            return t.w | d | a | (x << 10);
        },
        .u20 => {
            if (m.imm < -0x8_0000 or m.imm > 0xf_ffff) return error.Unsupported;
            return t.w | d | ((x & 0xf_ffff) << 5);
        },
        .rx => return t.w | d | a | (c << 10),
        .sx => return t.w | b | a | (c << 10),
        .code => {
            if (m.imm < 0 or m.imm > 0x7fff) return error.Unsupported;
            return t.w | x;
        },
        .j16, .jr => {
            if (!within(m.imm, 18) or x & 3 != 0) return error.Unsupported;
            return t.w | (if (t.f == .j16) b else d) | a | (((x >> 2) & 0xffff) << 10);
        },
        .j21 => {
            if (!within(m.imm, 23) or x & 3 != 0) return error.Unsupported;
            return t.w | a | (((x >> 2) & 0xffff) << 10) | ((x >> 18) & 0x1f);
        },
        .j26 => {
            if (!within(m.imm, 28) or x & 3 != 0) return error.Unsupported;
            return t.w | (((x >> 2) & 0xffff) << 10) | ((x >> 18) & 0x3ff);
        },
        .pseudo => return error.Unsupported,
    }
}

/// Bits of the word that say which instruction it is.
fn fixed(op: Op) u32 {
    return switch (info(op).f) {
        .r, .sh5, .rx, .sx, .code => 0xffff_8000,
        .r1 => 0xffff_fc00,
        .r4 => 0xfff0_0000,
        .sa => 0xfffe_0000,
        .fc => 0xffff_8018,
        .sel => 0xfffc_0000,
        .i12, .u12, .s, .bits => 0xffc0_0000,
        .bits5 => 0xffe0_8000,
        .i14 => 0xff00_0000,
        .sh6 => 0xffff_0000,
        .u20 => 0xfe00_0000,
        .j16, .jr, .j26 => 0xfc00_0000,
        .j21 => if (op == .bceqz or op == .bcnez) 0xfc00_0300 else 0xfc00_0000,
        .pseudo => 0,
    };
}
/// The instruction of a machine word, as `encode` takes it, except that registers are numbers
/// from 0 to 31 of whichever kind. For tests.
pub fn decode(w: u32) ?M {
    for (std.enums.values(Op)) |op| {
        const t = info(op);
        if (t.f == .pseudo or w & fixed(op) != t.w) continue;
        const r0: u8 = @intCast(w & 31);
        const r1: u8 = @intCast((w >> 5) & 31);
        const r2: u8 = @intCast((w >> 10) & 31);
        const r3: u8 = @intCast((w >> 15) & 31);
        const lo: i64 = (w >> 10) & 0xffff;
        return switch (t.f) {
            .r, .fc => .{ .op = op, .d = r0, .a = r1, .b = r2 },
            .r1 => .{ .op = op, .d = r0, .a = r1 },
            .r4 => .{ .op = op, .d = r0, .a = r1, .b = r2, .c = r3 },
            .sel => .{ .op = op, .d = r0, .a = r1, .b = r2, .c = r3 & 7 },
            .sa => .{ .op = op, .d = r0, .a = r1, .b = r2, .imm = @as(i64, r3 & 3) + 1 },
            .i12 => .{ .op = op, .d = r0, .a = r1, .imm = ir.signExtend(lo, 12) },
            .s => .{ .op = op, .b = r0, .a = r1, .imm = ir.signExtend(lo, 12) },
            .u12, .bits => .{ .op = op, .d = r0, .a = r1, .imm = lo & 0xfff },
            .bits5 => .{ .op = op, .d = r0, .a = r1, .imm = lo & 0x7df },
            .i14 => .{ .op = op, .d = r0, .a = r1, .imm = ir.signExtend(lo, 14) * 4 },
            .sh5 => .{ .op = op, .d = r0, .a = r1, .imm = lo & 31 },
            .sh6 => .{ .op = op, .d = r0, .a = r1, .imm = lo & 63 },
            .u20 => .{ .op = op, .d = r0, .imm = ir.signExtend(w >> 5, 20) },
            .rx => .{ .op = op, .d = r0, .a = r1, .c = r2 },
            .sx => .{ .op = op, .b = r0, .a = r1, .c = r2 },
            .code => .{ .op = op, .imm = w & 0x7fff },
            .j16 => .{ .op = op, .b = r0, .a = r1, .imm = ir.signExtend(lo, 16) * 4 },
            .jr => .{ .op = op, .d = r0, .a = r1, .imm = ir.signExtend(lo, 16) * 4 },
            .j21 => .{ .op = op, .a = if (op == .bceqz or op == .bcnez) r1 & 7 else r1, .imm = ir.signExtend(lo | (@as(i64, r0) << 16), 21) * 4 },
            .j26 => .{ .op = op, .imm = ir.signExtend(lo | (@as(i64, w & 0x3ff) << 16), 26) * 4 },
            .pseudo => null,
        };
    }
    return null;
}

/// The instructions that put `x` into `d`; at most `li_max`.
pub const li_max = 4;
pub fn li(d: u8, x: i64, buf: *[li_max]M) []M {
    buf[0] = if (fits12(x))
        .{ .op = .addi_d, .d = d, .imm = x }
    else if (fitsU12(x))
        .{ .op = .ori, .d = d, .imm = x }
    else if (x & 0xf_ffff_ffff_ffff == 0)
        .{ .op = .lu52i_d, .d = d, .imm = x >> 52 }
    else {
        // From the bottom up; each step leaves the sign of what it made above it.
        var n: usize = 1;
        const low = ir.signExtend(x, 32);
        if (fits12(low)) {
            buf[0] = .{ .op = .addi_d, .d = d, .imm = low };
        } else if (fitsU12(low)) {
            buf[0] = .{ .op = .ori, .d = d, .imm = low };
        } else {
            buf[0] = .{ .op = .lu12i_w, .d = d, .imm = low >> 12 };
            if (low & 0xfff != 0) {
                buf[1] = .{ .op = .ori, .d = d, .a = d, .imm = low & 0xfff };
                n = 2;
            }
        }
        const middle = ir.signExtend(x, 52);
        if (middle != low) {
            buf[n] = .{ .op = .lu32i_d, .d = d, .imm = middle >> 32 };
            n += 1;
        }
        if (middle != x) {
            buf[n] = .{ .op = .lu52i_d, .d = d, .a = d, .imm = x >> 52 };
            n += 1;
        }
        return buf[0..n];
    };
    return buf[0..1];
}

const f0 = vec;
test "words" {
    // Put together by hand from the tables of the reference manual, volume 1.
    const t = [_]struct { M, u32 }{
        .{ .{ .op = .addi_d, .d = sp, .a = sp, .imm = -16 }, 0x02ffc063 },
        .{ .{ .op = .st_d, .b = ra, .a = sp, .imm = 8 }, 0x29c02061 },
        .{ .{ .op = .ld_d, .d = ra, .a = sp, .imm = 8 }, 0x28c02061 },
        .{ .{ .op = .jirl, .a = ra }, 0x4c000020 },
        .{ .{ .op = .andi }, 0x03400000 }, // nop
        .{ .{ .op = .@"or", .d = 4, .a = 5 }, 0x001500a4 }, // move $a0, $a1
        .{ .{ .op = .lu12i_w, .d = 4, .imm = 0x12345 }, 0x142468a4 },
        .{ .{ .op = .beq, .a = 4, .b = 5, .imm = 8 }, 0x58000885 },
        .{ .{ .op = .bnez, .a = 4, .imm = -4 }, 0x47fffc9f },
        .{ .{ .op = .bceqz, .a = 0, .imm = 8 }, 0x48000800 },
        .{ .{ .op = .b, .imm = -8 }, 0x53fffbff },
        .{ .{ .op = .add_d, .d = 4, .a = 4, .b = 5 }, 0x00109484 },
        .{ .{ .op = .sladd_d, .d = 4, .a = 5, .b = 6, .imm = 3 }, 0x002d18a4 },
        .{ .{ .op = .bstrpick_d, .d = 4, .a = 4, .imm = field(0, 32) }, 0x00df0084 },
        .{ .{ .op = .bstrpick_w, .d = 4, .a = 4, .imm = field(0, 16) }, 0x006f8084 },
        .{ .{ .op = .bstrins_w, .d = 4, .a = 0, .imm = field(8, 24) }, 0x007f2004 },
        .{ .{ .op = .movgr2frh_w, .d = f0, .a = 4 }, 0x0114ac80 },
        .{ .{ .op = .movfrh2gr_s, .d = 4, .a = f0 + 1 }, 0x0114bc24 },
        .{ .{ .op = .amadd_db_d, .d = 4, .b = 5, .a = 6 }, 0x386a94c4 },
        .{ .{ .op = .ll_d, .d = 4, .a = 5 }, 0x220000a4 },
        .{ .{ .op = .fadd_d, .d = f0, .a = f0 + 1, .b = f0 + 2 }, 0x01010820 },
        .{ .{ .op = .dbar }, 0x38720000 },
        .{ .{ .op = .@"break" }, 0x002a0000 },
    };
    for (t) |x| try std.testing.expectEqual(x[1], try encode(x[0]));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .addi_d, .imm = 2048 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .ori, .imm = -1 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .beq, .imm = 1 << 17 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .beqz, .imm = 1 << 22 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .b, .imm = 1 << 27 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .slli_w, .imm = 32 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .ll_w, .imm = 2 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .bstrpick_w, .imm = field(8, 25) }));
}
test "what processors of 32 bits have" {
    for (std.enums.values(Op)) |op| {
        const x = narrow(op) orelse {
            // Words can be loaded and stored.
            try std.testing.expect(op != .ld_w and op != .st_w and op != .ll_w and op != .sc_w);
            continue;
        };
        try std.testing.expectEqual(x, narrow(x).?);
        // The same operands, apart from where bits may lie.
        const a = info(op).f;
        const b = info(x).f;
        try std.testing.expect(a == b or (a == .sh6 and b == .sh5) or (a == .bits and b == .bits5));
        try std.testing.expectEqual(info(op).x, info(x).x);
    }
}
test "every word is read back" {
    for (std.enums.values(Op)) |op| {
        const f = info(op).f;
        if (f == .pseudo) continue;
        for ([_]i64{ 0, 1, 2, 4, 20, 63, 2047, -4, -2048, 0x7ffc, -0x8000, 0x1fffc, -0x20000, 0x3ffffc, -0x7fffffc }) |imm| {
            var m: M = .{ .op = op, .imm = imm };
            switch (f) {
                .r, .sa => m = .{ .op = op, .d = 21, .a = 10, .b = 31, .imm = if (f == .sa) imm else 0 },
                .r1 => m = .{ .op = op, .d = 21, .a = 10 },
                .r4 => m = .{ .op = op, .d = 21, .a = 10, .b = 31, .c = 9 },
                .fc => m = .{ .op = op, .d = 5, .a = 10, .b = 31 },
                .sel => m = .{ .op = op, .d = 21, .a = 10, .b = 31, .c = 6 },
                .rx => m = .{ .op = op, .d = 21, .a = 10, .c = 30 },
                .sx => m = .{ .op = op, .b = 21, .a = 10, .c = 30 },
                .s, .j16 => m = .{ .op = op, .b = 21, .a = 10, .imm = imm },
                .j21 => m.a = 3,
                .u20 => m.d = 21,
                .code, .j26 => {},
                else => m = .{ .op = op, .d = 21, .a = 10, .imm = imm },
            }
            const w = encode(m) catch continue; // out of its reach
            try std.testing.expectEqual(m, decode(w).?);
        }
    }
}
test "constants" {
    var seed: u64 = 0x9e3779b97f4a7c15;
    for (0..20000) |k| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const x: i64 = if (k < 16)
            ([_]i64{ 0, 1, -1, 2047, 2048, 4095, 4096, -2048, -2049, 0x7fff_ffff, 0x7fff_f800, 0xffff_ffff, std.math.minInt(i64), std.math.maxInt(i64), 0x1_0000_0000, 0x4330_0000_0000_0000 })[k]
        else
            @as(i64, @bitCast(seed)) >> @intCast((seed >> 7) & 63);
        var buf: [li_max]M = undefined;
        var r: i64 = 0x5555_5555_5555_5555;
        for (li(10, x, &buf)) |m| {
            const a = if (m.a == 0) 0 else r;
            _ = try encode(m);
            r = switch (m.op) {
                .addi_d => a +% m.imm,
                .ori => a | m.imm,
                .lu12i_w => ir.signExtend(m.imm << 12, 32),
                .lu32i_d => (ir.signExtend(m.imm, 20) << 32) | ir.zeroExtend(r, 32),
                .lu52i_d => (m.imm << 52) | ir.zeroExtend(a, 52),
                else => return error.Unsupported,
            };
        }
        try std.testing.expectEqual(x, r);
    }
}
