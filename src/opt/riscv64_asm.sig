//! RISC-V instructions: a readable form (`M`) and its machine words, 32 bits wide or, where
//! the C extension has one, 16. The names of `Op` are the assembler's with `_` for `.`. What the
//! 32-bit processors have is `narrow`.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const none = ir.none;

/// Register numbers: 0-31 general (x0 is zero), 32-63 floating.
pub const vec = 32;
pub const zero = 0;
pub const ra = 1;
pub const sp = 2;

/// What has to be there for an instruction. `z` is Zicsr and Zifencei.
pub const Ext = enum(u8) { i, m, a, f, d, zba, zbb, zbs, z };

pub const Op = enum(u8) {
    lui, // imm: the upper 20 bits
    auipc,
    jal, // a jump: see `M.aux`
    jalr,
    beq,
    bne,
    blt,
    bge,
    bltu,
    bgeu,
    lb,
    lh,
    lw,
    ld,
    lbu,
    lhu,
    lwu,
    sb, // b to [a + imm]
    sh,
    sw,
    sd,
    addi,
    slti,
    sltiu,
    xori,
    ori,
    andi,
    slli,
    srli,
    srai,
    addiw,
    slliw,
    srliw,
    sraiw,
    add,
    sub,
    sll,
    slt,
    sltu,
    xor,
    srl,
    sra,
    @"or",
    @"and",
    addw,
    subw,
    sllw,
    srlw,
    sraw,
    fence, // imm: before << 4 | after, each of i 8, o 4, r 2, w 1
    fence_tso,
    pause,
    ecall,
    ebreak,
    unimp,
    // M
    mul,
    mulh,
    mulhsu,
    mulhu,
    div,
    divu,
    rem,
    remu,
    mulw,
    divw,
    divuw,
    remw,
    remuw,
    // A: [a], b goes in, d comes out
    lr_w,
    sc_w,
    amoswap_w,
    amoadd_w,
    amoxor_w,
    amoand_w,
    amoor_w,
    amomin_w,
    amomax_w,
    amominu_w,
    amomaxu_w,
    lr_d,
    sc_d,
    amoswap_d,
    amoadd_d,
    amoxor_d,
    amoand_d,
    amoor_d,
    amomin_d,
    amomax_d,
    amominu_d,
    amomaxu_d,
    // Zicsr, Zifencei: imm is the register's number
    csrrw,
    csrrs,
    csrrc,
    csrrwi, // a: the 5-bit constant
    csrrsi,
    csrrci,
    fence_i,
    // F
    flw,
    fsw,
    fmadd_s, // a * b + c
    fmsub_s,
    fnmsub_s,
    fnmadd_s,
    fadd_s,
    fsub_s,
    fmul_s,
    fdiv_s,
    fsqrt_s,
    fsgnj_s,
    fsgnjn_s,
    fsgnjx_s,
    fmin_s,
    fmax_s,
    fcvt_w_s,
    fcvt_wu_s,
    fcvt_l_s,
    fcvt_lu_s,
    fmv_x_w,
    feq_s,
    flt_s,
    fle_s,
    fclass_s,
    fcvt_s_w,
    fcvt_s_wu,
    fcvt_s_l,
    fcvt_s_lu,
    fmv_w_x,
    // D
    fld,
    fsd,
    fmadd_d,
    fmsub_d,
    fnmsub_d,
    fnmadd_d,
    fadd_d,
    fsub_d,
    fmul_d,
    fdiv_d,
    fsqrt_d,
    fsgnj_d,
    fsgnjn_d,
    fsgnjx_d,
    fmin_d,
    fmax_d,
    fcvt_s_d,
    fcvt_d_s,
    feq_d,
    flt_d,
    fle_d,
    fclass_d,
    fcvt_w_d,
    fcvt_wu_d,
    fcvt_l_d,
    fcvt_lu_d,
    fmv_x_d,
    fcvt_d_w,
    fcvt_d_wu,
    fcvt_d_l,
    fcvt_d_lu,
    fmv_d_x,
    // Zba
    add_uw, // the low half of a, plus b
    sh1add, // (a << 1) + b
    sh2add,
    sh3add,
    sh1add_uw,
    sh2add_uw,
    sh3add_uw,
    slli_uw,
    // Zbb
    andn, // a & ~b
    orn,
    xnor,
    clz,
    ctz,
    cpop,
    clzw,
    ctzw,
    cpopw,
    max,
    maxu,
    min,
    minu,
    sext_b,
    sext_h,
    zext_h,
    rol,
    ror,
    rori,
    rolw,
    rorw,
    roriw,
    orc_b,
    rev8,
    // Zbs
    bclr,
    bext,
    binv,
    bset,
    bclri,
    bexti,
    binvi,
    bseti,
    // As a processor of 32 bits has them
    zext_h32,
    rev8_32,
    // Not instructions: the sink fills in what the caller's symbol needs.
    sym, // d <- the address of `aux` + imm
    call, // aux
    tail, // aux: a call that does not come back here, by way of t1
};

/// Rounding, as instructions encode it.
pub const Rm = enum(u3) { rne = 0, rtz = 1, rdn = 2, rup = 3, rmm = 4, dyn = 7 };

pub const M = struct {
    op: Op,
    d: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
    rm: Rm = .dyn,
    /// Atomics: everything after it stays after, everything before it before.
    aq: bool = false,
    rl: bool = false,
    /// Never two bytes.
    wide: bool = false,
    /// The result of a computation of this type that a branch here leaves as it is (for testing.sig).
    from: Ty = .void,
    imm: i64 = 0,
    /// Jumps: the block; `none`: imm is how many instructions of the list to go.
    aux: u32 = none,
    loc: u32 = 0,
};

pub const Fmt = enum {
    r, // d, a, b
    r1, // d, a
    rm, // d, a, b, rounding
    r1m, // d, a, rounding
    r4, // d, a, b, c, rounding
    i, // d, a, imm
    load, // d, imm(a)
    s, // b, imm(a)
    b, // a, b, imm
    u, // d, imm
    j, // d, imm
    sh6, // d, a, imm
    sh5,
    amo, // d, b, (a)
    lr, // d, (a)
    fence,
    csr, // d, csr, a
    csri,
    fixed,
    pseudo,
};
const Enc = struct { f: Fmt, w: u32, x: Ext };

fn e(f: Fmt, x: Ext, op: u32, f3: u32, f7: u32, rs2: u32) Enc {
    return .{ .f = f, .w = op | (f3 << 12) | (f7 << 25) | (rs2 << 20), .x = x };
}

pub fn info(op: Op) Enc {
    return switch (op) {
        .lui => e(.u, .i, 0x37, 0, 0, 0),
        .auipc => e(.u, .i, 0x17, 0, 0, 0),
        .jal => e(.j, .i, 0x6f, 0, 0, 0),
        .jalr => e(.load, .i, 0x67, 0, 0, 0),
        .beq => e(.b, .i, 0x63, 0, 0, 0),
        .bne => e(.b, .i, 0x63, 1, 0, 0),
        .blt => e(.b, .i, 0x63, 4, 0, 0),
        .bge => e(.b, .i, 0x63, 5, 0, 0),
        .bltu => e(.b, .i, 0x63, 6, 0, 0),
        .bgeu => e(.b, .i, 0x63, 7, 0, 0),
        .lb => e(.load, .i, 0x03, 0, 0, 0),
        .lh => e(.load, .i, 0x03, 1, 0, 0),
        .lw => e(.load, .i, 0x03, 2, 0, 0),
        .ld => e(.load, .i, 0x03, 3, 0, 0),
        .lbu => e(.load, .i, 0x03, 4, 0, 0),
        .lhu => e(.load, .i, 0x03, 5, 0, 0),
        .lwu => e(.load, .i, 0x03, 6, 0, 0),
        .sb => e(.s, .i, 0x23, 0, 0, 0),
        .sh => e(.s, .i, 0x23, 1, 0, 0),
        .sw => e(.s, .i, 0x23, 2, 0, 0),
        .sd => e(.s, .i, 0x23, 3, 0, 0),
        .addi => e(.i, .i, 0x13, 0, 0, 0),
        .slti => e(.i, .i, 0x13, 2, 0, 0),
        .sltiu => e(.i, .i, 0x13, 3, 0, 0),
        .xori => e(.i, .i, 0x13, 4, 0, 0),
        .ori => e(.i, .i, 0x13, 6, 0, 0),
        .andi => e(.i, .i, 0x13, 7, 0, 0),
        .slli => e(.sh6, .i, 0x13, 1, 0, 0),
        .srli => e(.sh6, .i, 0x13, 5, 0, 0),
        .srai => e(.sh6, .i, 0x13, 5, 0x20, 0),
        .addiw => e(.i, .i, 0x1b, 0, 0, 0),
        .slliw => e(.sh5, .i, 0x1b, 1, 0, 0),
        .srliw => e(.sh5, .i, 0x1b, 5, 0, 0),
        .sraiw => e(.sh5, .i, 0x1b, 5, 0x20, 0),
        .add => e(.r, .i, 0x33, 0, 0, 0),
        .sub => e(.r, .i, 0x33, 0, 0x20, 0),
        .sll => e(.r, .i, 0x33, 1, 0, 0),
        .slt => e(.r, .i, 0x33, 2, 0, 0),
        .sltu => e(.r, .i, 0x33, 3, 0, 0),
        .xor => e(.r, .i, 0x33, 4, 0, 0),
        .srl => e(.r, .i, 0x33, 5, 0, 0),
        .sra => e(.r, .i, 0x33, 5, 0x20, 0),
        .@"or" => e(.r, .i, 0x33, 6, 0, 0),
        .@"and" => e(.r, .i, 0x33, 7, 0, 0),
        .addw => e(.r, .i, 0x3b, 0, 0, 0),
        .subw => e(.r, .i, 0x3b, 0, 0x20, 0),
        .sllw => e(.r, .i, 0x3b, 1, 0, 0),
        .srlw => e(.r, .i, 0x3b, 5, 0, 0),
        .sraw => e(.r, .i, 0x3b, 5, 0x20, 0),
        .fence => e(.fence, .i, 0x0f, 0, 0, 0),
        .fence_tso => .{ .f = .fixed, .w = 0x8330000f, .x = .i },
        .pause => .{ .f = .fixed, .w = 0x0100000f, .x = .i },
        .ecall => .{ .f = .fixed, .w = 0x00000073, .x = .i },
        .ebreak => .{ .f = .fixed, .w = 0x00100073, .x = .i },
        // csrrw x0, cycle, x0: a write to a register that can only be read.
        .unimp => .{ .f = .fixed, .w = 0xc0001073, .x = .i },
        .mul => e(.r, .m, 0x33, 0, 1, 0),
        .mulh => e(.r, .m, 0x33, 1, 1, 0),
        .mulhsu => e(.r, .m, 0x33, 2, 1, 0),
        .mulhu => e(.r, .m, 0x33, 3, 1, 0),
        .div => e(.r, .m, 0x33, 4, 1, 0),
        .divu => e(.r, .m, 0x33, 5, 1, 0),
        .rem => e(.r, .m, 0x33, 6, 1, 0),
        .remu => e(.r, .m, 0x33, 7, 1, 0),
        .mulw => e(.r, .m, 0x3b, 0, 1, 0),
        .divw => e(.r, .m, 0x3b, 4, 1, 0),
        .divuw => e(.r, .m, 0x3b, 5, 1, 0),
        .remw => e(.r, .m, 0x3b, 6, 1, 0),
        .remuw => e(.r, .m, 0x3b, 7, 1, 0),
        .lr_w => e(.lr, .a, 0x2f, 2, 0x08, 0),
        .sc_w => e(.amo, .a, 0x2f, 2, 0x0c, 0),
        .amoswap_w => e(.amo, .a, 0x2f, 2, 0x04, 0),
        .amoadd_w => e(.amo, .a, 0x2f, 2, 0x00, 0),
        .amoxor_w => e(.amo, .a, 0x2f, 2, 0x10, 0),
        .amoand_w => e(.amo, .a, 0x2f, 2, 0x30, 0),
        .amoor_w => e(.amo, .a, 0x2f, 2, 0x20, 0),
        .amomin_w => e(.amo, .a, 0x2f, 2, 0x40, 0),
        .amomax_w => e(.amo, .a, 0x2f, 2, 0x50, 0),
        .amominu_w => e(.amo, .a, 0x2f, 2, 0x60, 0),
        .amomaxu_w => e(.amo, .a, 0x2f, 2, 0x70, 0),
        .lr_d => e(.lr, .a, 0x2f, 3, 0x08, 0),
        .sc_d => e(.amo, .a, 0x2f, 3, 0x0c, 0),
        .amoswap_d => e(.amo, .a, 0x2f, 3, 0x04, 0),
        .amoadd_d => e(.amo, .a, 0x2f, 3, 0x00, 0),
        .amoxor_d => e(.amo, .a, 0x2f, 3, 0x10, 0),
        .amoand_d => e(.amo, .a, 0x2f, 3, 0x30, 0),
        .amoor_d => e(.amo, .a, 0x2f, 3, 0x20, 0),
        .amomin_d => e(.amo, .a, 0x2f, 3, 0x40, 0),
        .amomax_d => e(.amo, .a, 0x2f, 3, 0x50, 0),
        .amominu_d => e(.amo, .a, 0x2f, 3, 0x60, 0),
        .amomaxu_d => e(.amo, .a, 0x2f, 3, 0x70, 0),
        .csrrw => e(.csr, .z, 0x73, 1, 0, 0),
        .csrrs => e(.csr, .z, 0x73, 2, 0, 0),
        .csrrc => e(.csr, .z, 0x73, 3, 0, 0),
        .csrrwi => e(.csri, .z, 0x73, 5, 0, 0),
        .csrrsi => e(.csri, .z, 0x73, 6, 0, 0),
        .csrrci => e(.csri, .z, 0x73, 7, 0, 0),
        .fence_i => .{ .f = .fixed, .w = 0x0000100f, .x = .z },
        .flw => e(.load, .f, 0x07, 2, 0, 0),
        .fsw => e(.s, .f, 0x27, 2, 0, 0),
        .fmadd_s => e(.r4, .f, 0x43, 0, 0, 0),
        .fmsub_s => e(.r4, .f, 0x47, 0, 0, 0),
        .fnmsub_s => e(.r4, .f, 0x4b, 0, 0, 0),
        .fnmadd_s => e(.r4, .f, 0x4f, 0, 0, 0),
        .fadd_s => e(.rm, .f, 0x53, 0, 0x00, 0),
        .fsub_s => e(.rm, .f, 0x53, 0, 0x04, 0),
        .fmul_s => e(.rm, .f, 0x53, 0, 0x08, 0),
        .fdiv_s => e(.rm, .f, 0x53, 0, 0x0c, 0),
        .fsqrt_s => e(.r1m, .f, 0x53, 0, 0x2c, 0),
        .fsgnj_s => e(.r, .f, 0x53, 0, 0x10, 0),
        .fsgnjn_s => e(.r, .f, 0x53, 1, 0x10, 0),
        .fsgnjx_s => e(.r, .f, 0x53, 2, 0x10, 0),
        .fmin_s => e(.r, .f, 0x53, 0, 0x14, 0),
        .fmax_s => e(.r, .f, 0x53, 1, 0x14, 0),
        .fcvt_w_s => e(.r1m, .f, 0x53, 0, 0x60, 0),
        .fcvt_wu_s => e(.r1m, .f, 0x53, 0, 0x60, 1),
        .fcvt_l_s => e(.r1m, .f, 0x53, 0, 0x60, 2),
        .fcvt_lu_s => e(.r1m, .f, 0x53, 0, 0x60, 3),
        .fmv_x_w => e(.r1, .f, 0x53, 0, 0x70, 0),
        .feq_s => e(.r, .f, 0x53, 2, 0x50, 0),
        .flt_s => e(.r, .f, 0x53, 1, 0x50, 0),
        .fle_s => e(.r, .f, 0x53, 0, 0x50, 0),
        .fclass_s => e(.r1, .f, 0x53, 1, 0x70, 0),
        .fcvt_s_w => e(.r1m, .f, 0x53, 0, 0x68, 0),
        .fcvt_s_wu => e(.r1m, .f, 0x53, 0, 0x68, 1),
        .fcvt_s_l => e(.r1m, .f, 0x53, 0, 0x68, 2),
        .fcvt_s_lu => e(.r1m, .f, 0x53, 0, 0x68, 3),
        .fmv_w_x => e(.r1, .f, 0x53, 0, 0x78, 0),
        .fld => e(.load, .d, 0x07, 3, 0, 0),
        .fsd => e(.s, .d, 0x27, 3, 0, 0),
        .fmadd_d => e(.r4, .d, 0x43, 0, 1, 0),
        .fmsub_d => e(.r4, .d, 0x47, 0, 1, 0),
        .fnmsub_d => e(.r4, .d, 0x4b, 0, 1, 0),
        .fnmadd_d => e(.r4, .d, 0x4f, 0, 1, 0),
        .fadd_d => e(.rm, .d, 0x53, 0, 0x01, 0),
        .fsub_d => e(.rm, .d, 0x53, 0, 0x05, 0),
        .fmul_d => e(.rm, .d, 0x53, 0, 0x09, 0),
        .fdiv_d => e(.rm, .d, 0x53, 0, 0x0d, 0),
        .fsqrt_d => e(.r1m, .d, 0x53, 0, 0x2d, 0),
        .fsgnj_d => e(.r, .d, 0x53, 0, 0x11, 0),
        .fsgnjn_d => e(.r, .d, 0x53, 1, 0x11, 0),
        .fsgnjx_d => e(.r, .d, 0x53, 2, 0x11, 0),
        .fmin_d => e(.r, .d, 0x53, 0, 0x15, 0),
        .fmax_d => e(.r, .d, 0x53, 1, 0x15, 0),
        .fcvt_s_d => e(.r1m, .d, 0x53, 0, 0x20, 1),
        .fcvt_d_s => e(.r1m, .d, 0x53, 0, 0x21, 0),
        .feq_d => e(.r, .d, 0x53, 2, 0x51, 0),
        .flt_d => e(.r, .d, 0x53, 1, 0x51, 0),
        .fle_d => e(.r, .d, 0x53, 0, 0x51, 0),
        .fclass_d => e(.r1, .d, 0x53, 1, 0x71, 0),
        .fcvt_w_d => e(.r1m, .d, 0x53, 0, 0x61, 0),
        .fcvt_wu_d => e(.r1m, .d, 0x53, 0, 0x61, 1),
        .fcvt_l_d => e(.r1m, .d, 0x53, 0, 0x61, 2),
        .fcvt_lu_d => e(.r1m, .d, 0x53, 0, 0x61, 3),
        .fmv_x_d => e(.r1, .d, 0x53, 0, 0x71, 0),
        .fcvt_d_w => e(.r1m, .d, 0x53, 0, 0x69, 0),
        .fcvt_d_wu => e(.r1m, .d, 0x53, 0, 0x69, 1),
        .fcvt_d_l => e(.r1m, .d, 0x53, 0, 0x69, 2),
        .fcvt_d_lu => e(.r1m, .d, 0x53, 0, 0x69, 3),
        .fmv_d_x => e(.r1, .d, 0x53, 0, 0x79, 0),
        .add_uw => e(.r, .zba, 0x3b, 0, 0x04, 0),
        .sh1add => e(.r, .zba, 0x33, 2, 0x10, 0),
        .sh2add => e(.r, .zba, 0x33, 4, 0x10, 0),
        .sh3add => e(.r, .zba, 0x33, 6, 0x10, 0),
        .sh1add_uw => e(.r, .zba, 0x3b, 2, 0x10, 0),
        .sh2add_uw => e(.r, .zba, 0x3b, 4, 0x10, 0),
        .sh3add_uw => e(.r, .zba, 0x3b, 6, 0x10, 0),
        .slli_uw => e(.sh6, .zba, 0x1b, 1, 0x04, 0),
        .andn => e(.r, .zbb, 0x33, 7, 0x20, 0),
        .orn => e(.r, .zbb, 0x33, 6, 0x20, 0),
        .xnor => e(.r, .zbb, 0x33, 4, 0x20, 0),
        .clz => e(.r1, .zbb, 0x13, 1, 0x30, 0),
        .ctz => e(.r1, .zbb, 0x13, 1, 0x30, 1),
        .cpop => e(.r1, .zbb, 0x13, 1, 0x30, 2),
        .clzw => e(.r1, .zbb, 0x1b, 1, 0x30, 0),
        .ctzw => e(.r1, .zbb, 0x1b, 1, 0x30, 1),
        .cpopw => e(.r1, .zbb, 0x1b, 1, 0x30, 2),
        .max => e(.r, .zbb, 0x33, 6, 0x05, 0),
        .maxu => e(.r, .zbb, 0x33, 7, 0x05, 0),
        .min => e(.r, .zbb, 0x33, 4, 0x05, 0),
        .minu => e(.r, .zbb, 0x33, 5, 0x05, 0),
        .sext_b => e(.r1, .zbb, 0x13, 1, 0x30, 4),
        .sext_h => e(.r1, .zbb, 0x13, 1, 0x30, 5),
        .zext_h => e(.r1, .zbb, 0x3b, 4, 0x04, 0),
        .rol => e(.r, .zbb, 0x33, 1, 0x30, 0),
        .ror => e(.r, .zbb, 0x33, 5, 0x30, 0),
        .rori => e(.sh6, .zbb, 0x13, 5, 0x30, 0),
        .rolw => e(.r, .zbb, 0x3b, 1, 0x30, 0),
        .rorw => e(.r, .zbb, 0x3b, 5, 0x30, 0),
        .roriw => e(.sh5, .zbb, 0x1b, 5, 0x30, 0),
        .orc_b => e(.r1, .zbb, 0x13, 5, 0x14, 7),
        .rev8 => e(.r1, .zbb, 0x13, 5, 0x35, 0x18),
        .bclr => e(.r, .zbs, 0x33, 1, 0x24, 0),
        .bext => e(.r, .zbs, 0x33, 5, 0x24, 0),
        .binv => e(.r, .zbs, 0x33, 1, 0x34, 0),
        .bset => e(.r, .zbs, 0x33, 1, 0x14, 0),
        .bclri => e(.sh6, .zbs, 0x13, 1, 0x24, 0),
        .bexti => e(.sh6, .zbs, 0x13, 5, 0x24, 0),
        .binvi => e(.sh6, .zbs, 0x13, 1, 0x34, 0),
        .bseti => e(.sh6, .zbs, 0x13, 1, 0x14, 0),
        .zext_h32 => e(.r1, .zbb, 0x33, 4, 0x04, 0),
        .rev8_32 => e(.r1, .zbb, 0x13, 5, 0x34, 0x18),
        .sym, .call, .tail => .{ .f = .pseudo, .w = 0, .x = .i },
    };
}

/// The instruction of a 32-bit processor that does to its registers what `op` does to the lower
/// half of 64-bit ones; null: there is none.
pub fn narrow(op: Op) ?Op {
    return switch (op) {
        .addiw => .addi,
        .slliw => .slli,
        .srliw => .srli,
        .sraiw => .srai,
        .addw => .add,
        .subw => .sub,
        .sllw => .sll,
        .srlw => .srl,
        .sraw => .sra,
        .mulw => .mul,
        .divw => .div,
        .divuw => .divu,
        .remw => .rem,
        .remuw => .remu,
        .clzw => .clz,
        .ctzw => .ctz,
        .cpopw => .cpop,
        .rolw => .rol,
        .rorw => .ror,
        .roriw => .rori,
        .lwu => .lw,
        .zext_h => .zext_h32,
        .rev8 => .rev8_32,
        else => if (only64(op)) null else op,
    };
}
/// Not an instruction of a 32-bit processor (`zext_h` and `rev8` are, in other words).
pub fn only64(op: Op) bool {
    return switch (op) {
        .addiw, .slliw, .srliw, .sraiw, .addw, .subw, .sllw, .srlw, .sraw => true,
        .mulw, .divw, .divuw, .remw, .remuw => true,
        .clzw, .ctzw, .cpopw, .rolw, .rorw, .roriw, .lwu, .ld, .sd => true,
        .lr_d, .sc_d, .amoswap_d, .amoadd_d, .amoxor_d, .amoand_d, .amoor_d, .amomin_d, .amomax_d, .amominu_d, .amomaxu_d => true,
        .fcvt_l_s, .fcvt_lu_s, .fcvt_s_l, .fcvt_s_lu, .fcvt_l_d, .fcvt_lu_d, .fcvt_d_l, .fcvt_d_lu, .fmv_x_d, .fmv_d_x => true,
        .add_uw, .sh1add_uw, .sh2add_uw, .sh3add_uw, .slli_uw => true,
        else => false,
    };
}

pub fn fits12(x: i64) bool {
    return x >= -2048 and x < 2048;
}
fn within(x: i64, n: u6) bool {
    const h = @as(i64, 1) << (n - 1);
    return x >= -h and x < h;
}

/// The 32-bit form. Of jumps `m.imm` is the distance in bytes.
pub fn encode(m: M) ir.Error!u32 {
    const t = info(m.op);
    const d = @as(u32, m.d & 31) << 7;
    const a = @as(u32, m.a & 31) << 15;
    const b = @as(u32, m.b & 31) << 20;
    const c = @as(u32, m.c & 31) << 27;
    const rm = @as(u32, @backingInt(m.rm)) << 12;
    const order = (@as(u32, @intFromBool(m.aq)) << 26) | (@as(u32, @intFromBool(m.rl)) << 25);
    const x: u32 = @truncate(@as(u64, @bitCast(m.imm)));
    switch (t.f) {
        .r => return t.w | d | a | b,
        .r1 => return t.w | d | a,
        .rm => return t.w | d | a | b | rm,
        .r1m => return t.w | d | a | rm,
        .r4 => return t.w | d | a | b | c | rm,
        .i, .load => {
            if (!fits12(m.imm)) return error.Unsupported;
            return t.w | d | a | (x << 20);
        },
        .s => {
            if (!fits12(m.imm)) return error.Unsupported;
            return t.w | a | b | ((x & 0x1f) << 7) | (((x >> 5) & 0x7f) << 25);
        },
        .b => {
            if (!within(m.imm, 13) or x & 1 != 0) return error.Unsupported;
            return t.w | a | b | (((x >> 11) & 1) << 7) | (((x >> 1) & 0xf) << 8) | (((x >> 5) & 0x3f) << 25) | (((x >> 12) & 1) << 31);
        },
        .u => {
            if (m.imm < -0x8_0000 or m.imm > 0xf_ffff) return error.Unsupported;
            return t.w | d | (x << 12);
        },
        .j => {
            if (!within(m.imm, 21) or x & 1 != 0) return error.Unsupported;
            return t.w | d | (((x >> 12) & 0xff) << 12) | (((x >> 11) & 1) << 20) | (((x >> 1) & 0x3ff) << 21) | (((x >> 20) & 1) << 31);
        },
        .sh6, .sh5 => {
            if (m.imm < 0 or m.imm >= @as(i64, if (t.f == .sh6) 64 else 32)) return error.Unsupported;
            return t.w | d | a | (x << 20);
        },
        .amo => return t.w | d | a | b | order,
        .lr => return t.w | d | a | order,
        .fence => {
            if (m.imm < 0 or m.imm > 0xff) return error.Unsupported;
            return t.w | (x << 20);
        },
        .csr, .csri => {
            if (m.imm < 0 or m.imm > 0xfff) return error.Unsupported;
            return t.w | d | a | (x << 20);
        },
        .fixed => return t.w,
        .pseudo => return error.Unsupported,
    }
}

/// One of the eight registers most short forms can name.
fn near(r: u8) bool {
    return r & 0x18 == 8;
}
/// Bits `hi`..`lo` of `x`, moved to bit `to`.
fn bits(x: u32, hi: u5, lo: u5, to: u5) u32 {
    return ((x >> lo) & ((@as(u32, 2) << (hi - lo)) - 1)) << to;
}

/// The 16-bit form of `m`, if it has one. Not for jumps.
pub fn compress(m: M) ?u16 {
    if (m.wide) return null;
    const x: u32 = @truncate(@as(u64, @bitCast(m.imm)));
    const small = m.imm >= -32 and m.imm < 32;
    const d5 = @as(u32, m.d & 31) << 7;
    const b5 = @as(u32, m.b & 31) << 2;
    const d3 = @as(u32, m.d & 7);
    const a3 = @as(u32, m.a & 7) << 7;
    const b3 = @as(u32, m.b & 7) << 2;
    const imm6 = bits(x, 5, 5, 12) | bits(x, 4, 0, 2);
    const w: u32 = switch (m.op) {
        .addi => w: {
            if (m.d == 0) return null;
            if (m.imm == 0) {
                if (m.a == 0) break :w 0x4001 | d5; // li d, 0
                break :w 0x8002 | d5 | (@as(u32, m.a) << 2); // mv
            }
            if (m.a == 0 and small) break :w 0x4001 | d5 | imm6;
            if (m.a == m.d and small) break :w 0x0001 | d5 | imm6;
            if (m.a == sp and m.d == sp and m.imm & 15 == 0 and m.imm >= -512 and m.imm < 512)
                break :w 0x6101 | bits(x, 9, 9, 12) | bits(x, 4, 4, 6) | bits(x, 6, 6, 5) | bits(x, 8, 7, 3) | bits(x, 5, 5, 2);
            if (m.a == sp and near(m.d) and m.d < 32 and m.imm & 3 == 0 and m.imm > 0 and m.imm < 1024)
                break :w 0x0000 | bits(x, 5, 4, 11) | bits(x, 9, 6, 7) | bits(x, 2, 2, 6) | bits(x, 3, 3, 5) | (d3 << 2);
            return null;
        },
        .addiw => if (m.a == m.d and m.d != 0 and small) 0x2001 | d5 | imm6 else return null,
        .lui => w: {
            const y = ir.signExtend(m.imm, 20);
            if (m.d == 0 or m.d == sp or y == 0 or y < -32 or y >= 32) return null;
            break :w 0x6001 | d5 | imm6;
        },
        .slli => if (m.a == m.d and m.d != 0 and x != 0) 0x0002 | d5 | imm6 else return null,
        .srli => if (m.a == m.d and near(m.d) and x != 0) 0x8001 | (d3 << 7) | imm6 else return null,
        .srai => if (m.a == m.d and near(m.d) and x != 0) 0x8401 | (d3 << 7) | imm6 else return null,
        .andi => if (m.a == m.d and near(m.d) and small) 0x8801 | (d3 << 7) | imm6 else return null,
        .add => w: {
            if (m.d == 0) return null;
            if (m.a == 0 and m.b != 0) break :w 0x8002 | d5 | b5;
            if (m.b == 0 and m.a != 0) break :w 0x8002 | d5 | (@as(u32, m.a) << 2);
            if (m.a == m.d and m.b != 0) break :w 0x9002 | d5 | b5;
            if (m.b == m.d and m.a != 0) break :w 0x9002 | d5 | (@as(u32, m.a) << 2);
            return null;
        },
        .sub, .xor, .@"or", .@"and", .subw, .addw => w: {
            const base: u32 = switch (m.op) {
                .sub => 0x8c01,
                .xor => 0x8c21,
                .@"or" => 0x8c41,
                .@"and" => 0x8c61,
                .subw => 0x9c01,
                else => 0x9c21,
            };
            if (!near(m.a) or !near(m.b)) return null;
            if (m.a == m.d) break :w base | (d3 << 7) | b3;
            if (m.b == m.d and m.op != .sub and m.op != .subw) break :w base | (d3 << 7) | (@as(u32, m.a & 7) << 2);
            return null;
        },
        .lw => w: {
            if (m.imm & 3 != 0 or m.imm < 0) return null;
            if (m.a == sp and m.d != 0 and m.imm < 256) break :w 0x4002 | d5 | bits(x, 5, 5, 12) | bits(x, 4, 2, 4) | bits(x, 7, 6, 2);
            if (near(m.a) and near(m.d) and m.imm < 128) break :w 0x4000 | a3 | (d3 << 2) | bits(x, 5, 3, 10) | bits(x, 2, 2, 6) | bits(x, 6, 6, 5);
            return null;
        },
        .sw => w: {
            if (m.imm & 3 != 0 or m.imm < 0) return null;
            if (m.a == sp and m.imm < 256) break :w 0xc002 | b5 | bits(x, 5, 2, 9) | bits(x, 7, 6, 7);
            if (near(m.a) and near(m.b) and m.imm < 128) break :w 0xc000 | a3 | b3 | bits(x, 5, 3, 10) | bits(x, 2, 2, 6) | bits(x, 6, 6, 5);
            return null;
        },
        .ld, .fld => w: {
            if (m.imm & 7 != 0 or m.imm < 0) return null;
            const fl: u32 = if (m.op == .fld) 0x4000 else 0;
            if (m.a == sp and m.d != 0 and m.imm < 512) break :w (0x6002 - fl) | d5 | bits(x, 5, 5, 12) | bits(x, 4, 3, 5) | bits(x, 8, 6, 2);
            if (near(m.a) and near(m.d) and m.imm < 256) break :w (0x6000 - fl) | a3 | (d3 << 2) | bits(x, 5, 3, 10) | bits(x, 7, 6, 5);
            return null;
        },
        .sd, .fsd => w: {
            if (m.imm & 7 != 0 or m.imm < 0) return null;
            const fl: u32 = if (m.op == .fsd) 0x4000 else 0;
            if (m.a == sp and m.imm < 512) break :w (0xe002 - fl) | b5 | bits(x, 5, 3, 10) | bits(x, 8, 6, 7);
            if (near(m.a) and near(m.b) and m.imm < 256) break :w (0xe000 - fl) | a3 | b3 | bits(x, 5, 3, 10) | bits(x, 7, 6, 5);
            return null;
        },
        .jalr => w: {
            if (m.imm != 0 or m.a == 0 or m.d > 1) return null;
            break :w (if (m.d == 0) @as(u32, 0x8002) else 0x9002) | (@as(u32, m.a) << 7);
        },
        .ebreak => 0x9002,
        else => return null,
    };
    return @intCast(w);
}

/// The 16-bit form of a jump by `m.imm` bytes, if it has one and reaches.
pub fn compressJump(m: M) ?u16 {
    if (m.wide) return null;
    const x: u32 = @truncate(@as(u64, @bitCast(m.imm)));
    switch (m.op) {
        .jal => {
            if (m.d != 0 or !within(m.imm, 12)) return null;
            return @intCast(0xa001 | bits(x, 11, 11, 12) | bits(x, 4, 4, 11) | bits(x, 9, 8, 9) | bits(x, 10, 10, 8) |
                bits(x, 6, 6, 7) | bits(x, 7, 7, 6) | bits(x, 3, 1, 3) | bits(x, 5, 5, 2));
        },
        .beq, .bne => {
            const r = if (m.b == 0) m.a else if (m.a == 0) m.b else return null;
            if (!near(r) or !within(m.imm, 9)) return null;
            return @intCast((if (m.op == .beq) @as(u32, 0xc001) else 0xe001) | (@as(u32, r & 7) << 7) |
                bits(x, 8, 8, 12) | bits(x, 4, 3, 10) | bits(x, 7, 6, 5) | bits(x, 2, 1, 3) | bits(x, 5, 5, 2));
        },
        else => return null,
    }
}

/// The branch taken when `op` is not.
pub fn invert(op: Op) Op {
    return switch (op) {
        .beq => .bne,
        .bne => .beq,
        .blt => .bge,
        .bge => .blt,
        .bltu => .bgeu,
        .bgeu => .bltu,
        else => unreachable,
    };
}
pub fn isBranch(op: Op) bool {
    return switch (op) {
        .beq, .bne, .blt, .bge, .bltu, .bgeu => true,
        else => false,
    };
}

/// The instructions that put `x` into `d`; at most `li_max`.
pub const li_max = 9;
pub fn li(d: u8, x: i64, buf: *[li_max]M) []M {
    const n = make(d, x, buf, 0);
    if (n > 2 and x > 0) {
        // Ones on top come cheaper than zeros: make them and shift them out.
        const z: u6 = @intCast(@clz(x));
        var other: [li_max]M = undefined;
        const y = (x << z) | ((@as(i64, 1) << z) - 1);
        const k = make(d, y, &other, 0);
        if (k + 1 < n) {
            other[k] = .{ .op = .srli, .d = d, .a = d, .imm = z };
            buf.* = other;
            return buf[0 .. k + 1];
        }
    }
    return buf[0..n];
}
fn make(d: u8, x: i64, buf: *[li_max]M, at: usize) usize {
    if (fits12(x)) {
        buf[at] = .{ .op = .addi, .d = d, .imm = x };
        return at + 1;
    }
    const lo = ir.signExtend(x, 12);
    if (x >= std.math.minInt(i32) and x <= std.math.maxInt(i32)) {
        buf[at] = .{ .op = .lui, .d = d, .imm = ((x - lo) >> 12) & 0xf_ffff };
        if (lo == 0) return at + 1;
        buf[at + 1] = .{ .op = .addiw, .d = d, .a = d, .imm = lo };
        return at + 2;
    }
    const hi = (x -% lo) >> 12;
    const z: u6 = @intCast(@ctz(hi));
    // What the shift pushes out above bit 63 does not matter: the shorter sign-extended form.
    var n = make(d, ir.signExtend(hi >> z, 64 - 12 - @as(u32, z)), buf, at);
    buf[n] = .{ .op = .slli, .d = d, .a = d, .imm = 12 + @as(i64, z) };
    n += 1;
    if (lo != 0) {
        buf[n] = .{ .op = .addi, .d = d, .a = d, .imm = lo };
        n += 1;
    }
    return n;
}

const f0 = vec;
test "words" {
    // Put together by hand from the tables of the unprivileged manual.
    const t = [_]struct { M, u32 }{
        .{ .{ .op = .addi, .d = sp, .a = sp, .imm = -16 }, 0xff010113 },
        .{ .{ .op = .sd, .b = ra, .a = sp, .imm = 8 }, 0x00113423 },
        .{ .{ .op = .jalr, .a = ra }, 0x00008067 },
        .{ .{ .op = .lui, .d = 10, .imm = 0x12345 }, 0x12345537 },
        .{ .{ .op = .auipc, .d = 10 }, 0x00000517 },
        .{ .{ .op = .jal, .imm = 8 }, 0x0080006f },
        .{ .{ .op = .jal, .d = ra, .imm = -8 }, 0xff9ff0ef },
        .{ .{ .op = .beq, .a = 10, .b = 11, .imm = 8 }, 0x00b50463 },
        .{ .{ .op = .bne, .a = 10, .imm = -4 }, 0xfe051ee3 },
        .{ .{ .op = .add, .d = 10, .a = 10, .b = 11 }, 0x00b50533 },
        .{ .{ .op = .mul, .d = 10, .a = 10, .b = 11 }, 0x02b50533 },
        .{ .{ .op = .ld, .d = 10, .a = 11 }, 0x0005b503 },
        .{ .{ .op = .addiw, .d = 10, .a = 10, .imm = 1 }, 0x0015051b },
        .{ .{ .op = .srai, .d = 10, .a = 10, .imm = 3 }, 0x40355513 },
        .{ .{ .op = .lr_d, .d = 10, .a = 11, .aq = true, .rl = true }, 0x1605b52f },
        .{ .{ .op = .sc_d, .d = 12, .b = 13, .a = 11, .rl = true }, 0x1ad5b62f },
        .{ .{ .op = .amoadd_w, .d = 10, .b = 11, .a = 12, .aq = true, .rl = true }, 0x06b6252f },
        .{ .{ .op = .fadd_d, .d = f0 + 10, .a = f0 + 10, .b = f0 + 11 }, 0x02b57553 },
        .{ .{ .op = .fcvt_l_d, .d = 10, .a = f0 + 10, .rm = .rtz }, 0xc2251553 },
        .{ .{ .op = .fmadd_d, .d = f0 + 10, .a = f0 + 10, .b = f0 + 11, .c = f0 + 12 }, 0x62b57543 },
        .{ .{ .op = .sh2add, .d = 10, .a = 11, .b = 12 }, 0x20c5c533 },
        .{ .{ .op = .rev8, .d = 10, .a = 10 }, 0x6b855513 },
        .{ .{ .op = .rori, .d = 10, .a = 10, .imm = 8 }, 0x60855513 },
        // As a processor of 32 bits has them.
        .{ .{ .op = .zext_h32, .d = 10, .a = 10 }, 0x08054533 },
        .{ .{ .op = .rev8_32, .d = 10, .a = 10 }, 0x69855513 },
        .{ .{ .op = .bseti, .d = 10, .a = 10, .imm = 40 }, 0x2a851513 },
        .{ .{ .op = .fence, .imm = 0x33 }, 0x0330000f },
        .{ .{ .op = .fence, .imm = 0x23 }, 0x0230000f },
        .{ .{ .op = .ecall }, 0x00000073 },
    };
    for (t) |x| try std.testing.expectEqual(x[1], try encode(x[0]));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .addi, .imm = 2048 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .beq, .imm = 4096 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .jal, .imm = 1 << 20 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .slliw, .imm = 32 }));
}
test "short words" {
    const t = [_]struct { M, ?u16 }{
        .{ .{ .op = .addi, .d = 10, .a = 11 }, 0x852e },
        .{ .{ .op = .addi, .d = 10 }, 0x4501 },
        .{ .{ .op = .addi, .d = sp, .a = sp, .imm = -16 }, 0x1141 },
        .{ .{ .op = .addi, .d = sp, .a = sp, .imm = -64 }, 0x7139 },
        .{ .{ .op = .addi, .d = 8, .a = sp, .imm = 16 }, 0x0800 },
        .{ .{ .op = .sd, .b = ra, .a = sp, .imm = 8 }, 0xe406 },
        .{ .{ .op = .ld, .d = ra, .a = sp, .imm = 8 }, 0x60a2 },
        .{ .{ .op = .sd, .b = 8, .a = sp }, 0xe022 },
        .{ .{ .op = .ld, .d = 8, .a = sp }, 0x6402 },
        .{ .{ .op = .jalr, .a = ra }, 0x8082 },
        .{ .{ .op = .jalr, .d = ra, .a = 10 }, 0x9502 },
        .{ .{ .op = .ld, .d = 15, .a = 10 }, 0x611c },
        .{ .{ .op = .add, .d = 10, .a = 10, .b = 11 }, 0x952e },
        .{ .{ .op = .sub, .d = 10, .a = 10, .b = 11 }, 0x8d0d },
        .{ .{ .op = .@"and", .d = 10, .a = 11, .b = 10 }, 0x8d6d },
        .{ .{ .op = .addiw, .d = 10, .a = 10, .imm = 1 }, 0x2505 },
        .{ .{ .op = .slli, .d = 10, .a = 10, .imm = 1 }, 0x0506 },
        .{ .{ .op = .srli, .d = 10, .a = 10, .imm = 32 }, 0x9101 },
        .{ .{ .op = .andi, .d = 10, .a = 10, .imm = 1 }, 0x8905 },
        .{ .{ .op = .lui, .d = 15, .imm = 1 }, 0x6785 },
        .{ .{ .op = .fsd, .b = f0 + 8, .a = sp, .imm = 8 }, 0xa422 },
        .{ .{ .op = .sub, .d = 10, .a = 11, .b = 10 }, null },
        .{ .{ .op = .lui, .d = sp, .imm = 1 }, null },
        .{ .{ .op = .ld, .d = 15, .a = 10, .imm = -8 }, null },
        .{ .{ .op = .addi, .d = 10, .a = 11, .wide = true }, null },
    };
    for (t) |x| try std.testing.expectEqual(x[1], compress(x[0]));
    try std.testing.expectEqual(0xa011, compressJump(.{ .op = .jal, .imm = 4 }).?);
    try std.testing.expectEqual(0xc501, compressJump(.{ .op = .beq, .a = 10, .imm = 8 }).?);
    try std.testing.expect(compressJump(.{ .op = .jal, .imm = 2048 }) == null);
    try std.testing.expect(compressJump(.{ .op = .bne, .a = 10, .imm = 256 }) == null);
    try std.testing.expect(compressJump(.{ .op = .bne, .a = 10, .b = 11, .imm = 8 }) == null);
}
test "constants" {
    var seed: u64 = 0x9e3779b97f4a7c15;
    for (0..20000) |k| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const x: i64 = if (k < 13)
            ([_]i64{ 0, 1, -1, 2047, 2048, -2048, -2049, 0x7fff_ffff, 0x7fff_f800, 0xffff_ffff, std.math.minInt(i64), std.math.maxInt(i64), 0x1_0000_0000 })[k]
        else
            @as(i64, @bitCast(seed)) >> @intCast((seed >> 7) & 63);
        var buf: [li_max]M = undefined;
        var r: i64 = 0;
        for (li(10, x, &buf)) |m| {
            const a = if (m.a == 0) 0 else r;
            _ = try encode(m);
            r = switch (m.op) {
                .addi => a +% m.imm,
                .addiw => ir.signExtend(a +% m.imm, 32),
                .lui => ir.signExtend(m.imm << 12, 32),
                .slli => a << @intCast(m.imm),
                .srli => @bitCast(@as(u64, @bitCast(a)) >> @intCast(m.imm)),
                else => return error.Unsupported,
            };
        }
        try std.testing.expectEqual(x, r);
    }
}
