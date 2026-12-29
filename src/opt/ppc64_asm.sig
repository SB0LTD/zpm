//! PowerPC instructions: a readable form (`M`) and its machine words, the same for processors of
//! 64 and of 32 bits and for either order of bytes. The names of `Op` are the assembler's, with `_`
//! at the end for its `.` (the form that also writes cr0).
//!
//! Comparisons write cr0 only, the one condition field code of the optimizer uses. Of its bits 0
//! says less, 1 greater, 2 equal and, for floats, 3 that one of the two is not a number.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const none = ir.none;

/// Register numbers: 0-31 general, 32-63 floating. Where an instruction adds a register to
/// something, 0 there means nothing, not r0.
pub const vec = 32;
pub const sp = 1;
/// The base of the table of contents (64 bits), or the thread (32 bits).
pub const toc = 2;
/// The thread, on processors of 64 bits.
pub const tp = 13;

pub const lt = 0;
pub const gt = 1;
pub const eq = 2;
pub const un = 3;

/// What has to be there for an instruction.
pub const Ext = enum(u8) {
    /// Always.
    i,
    /// Registers of 64 bits.
    x64,
    /// Floats of 32 and 64 bits.
    f,
    fsqrt,
    /// Rounding to an integer that stays a float.
    fprnd,
    /// Conversions between integers without a sign, or of f32, and floats.
    fpcvt,
    /// Moves between general and floating-point registers.
    direct,
    isel,
    popcnt,
    /// `lbarx`, `lharx` and their stores.
    part,
    /// Loads and stores of eight bytes the other way around.
    ldbrx,
    /// ISA 3.0.
    p9,
};

pub const Op = enum(u8) {
    // With a constant
    addi, // d <- (a or 0) + imm
    addis, // the same with imm << 16
    addic, // a + imm, and the carry
    mulli,
    subfic, // imm - a
    ori, // 16 bits without a sign, for the next seven as well
    oris, // << 16, here and below
    xori,
    xoris,
    andi_,
    andis_,
    // Registers
    add,
    subf, // b - a
    neg,
    mullw, // the lower halves; the whole product
    mulhw,
    mulhwu,
    mulld,
    mulhd,
    mulhdu,
    divw,
    divwu,
    divd,
    divdu,
    addc, // these five with the carry
    adde,
    subfc,
    subfe,
    addze,
    subfze,
    @"and",
    @"or",
    xor,
    nand,
    nor,
    eqv,
    andc, // a & ~b
    orc, // a | ~b
    extsb,
    extsh,
    extsw,
    cntlzw,
    cntlzd,
    cnttzw,
    cnttzd,
    popcntw,
    popcntd,
    modsw,
    moduw,
    modsd,
    modud,
    // Shifts by b look at one bit more than the width: what they shift out is gone
    slw,
    srw,
    sraw,
    srawi,
    sld,
    srd,
    srad,
    sradi,
    rlwinm, // imm: `mask32`
    rlwimi, // the same bits into d
    rldicl, // imm: `mask64`
    rldicr,
    rldimi,
    isel, // d <- bit c of the conditions ? (a or 0) : b
    // Comparisons
    cmpw,
    cmplw,
    cmpd,
    cmpld,
    cmpwi,
    cmplwi,
    cmpdi,
    cmpldi,
    cror, // d <- a | b, bits of the conditions
    crnor,
    crxor, // the bit is 0 when a is b
    creqv, // the bit is 1 when a is b
    mfocrf, // cr0 into its place in d
    mfcr,
    mtcrf, // all of them from a
    // Special registers
    mflr,
    mtlr,
    mfctr,
    mtctr,
    // Memory: [(a or 0) + imm], or [(a or 0) + c]; stores of b
    lbz,
    lhz,
    lha,
    lwz,
    lwa,
    ld,
    stb,
    sth,
    stw,
    std,
    stwu, // and a <- the address
    stdu,
    lbzx,
    lhzx,
    lhax,
    lwzx,
    lwax,
    ldx,
    stbx,
    sthx,
    stwx,
    stdx,
    stwux,
    stdux,
    lhbrx, // the bytes the other way around
    lwbrx,
    ldbrx,
    sthbrx,
    stwbrx,
    stdbrx,
    // In one step: [a]
    lbarx,
    lharx,
    lwarx,
    ldarx,
    stbcx_, // of b; equal: it was stored
    sthcx_,
    stwcx_,
    stdcx_,
    sync,
    lwsync,
    isync,
    trap,
    sc,
    nop,
    // Jumps, see `M.aux`
    b,
    bl,
    bt, // if bit a of the conditions is set
    bf, // if it is not
    blr,
    bctr,
    bctrl,
    // Floats. One in a register always has the form of an f64.
    lfs,
    lfd,
    stfs,
    stfd,
    lfsx,
    lfdx,
    stfsx,
    stfdx,
    fadd,
    fadds,
    fsub,
    fsubs,
    fmul,
    fmuls,
    fdiv,
    fdivs,
    fmadd, // a * b + c
    fmadds,
    fsqrt,
    fsqrts,
    fmr,
    fneg,
    fabs,
    fcpsgn, // b with the sign of a
    frsp,
    frim, // down
    frip, // up
    friz, // towards zero
    // The integer has the whole register.
    fctidz,
    fctiwz,
    fctiduz,
    fctiwuz,
    fcfid,
    fcfids,
    fcfidu,
    fcfidus,
    fcmpu,
    mtvsrd,
    mfvsrd,
    xscvdpspn, // an f32 as memory has it, in the upper half
    xscvspdpn,
    // Not instructions: the sink fills in what the caller's symbol needs.
    sym, // d <- the address of `aux` + imm; r0 is lost
    call, // aux
    tail, // a jump to aux for good; r12 is lost
};

pub const M = struct {
    op: Op,
    d: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
    imm: i64 = 0,
    /// Jumps: the block; `none`: imm is how many instructions of the list to go.
    aux: u32 = none,
    loc: u32 = 0,
};

pub const Fmt = enum {
    di, // d, a, imm with a sign
    du, // d, a, imm without one; the fields of d and a are the other way around
    x, // d, a, b
    x1, // d, a
    l, // d, a, b, as `du`
    l1, // d, a
    sh5, // d, a, imm
    sh6,
    rw, // d, a, imm: `mask32`
    rd, // d, a, imm: `mask64`
    sel, // d, a, b, c
    cmp, // a, b
    cmpi, // a, imm
    cmpli,
    cr, // d, a, b: bits
    to, // d
    from, // a
    lo, // d, a, imm
    lo4, // imm is a multiple of 4
    st, // b, a, imm
    st4,
    lx, // d, a, c
    sx, // b, a, c
    rr, // d, a: the address
    rc, // b, a: the address
    alone,
    j24, // imm
    j14, // a, imm
    f3, // d, a, b
    fm, // d, a, b, where a multiplication has its second factor
    f4, // d, a, b, c
    f1, // d, a
    fc, // a, b
    gf, // d floating, a general
    fg, // d general, a floating
    xx, // d, a
    pseudo,
};
const Enc = struct { f: Fmt, x: Ext, w: u32 };

fn e(f: Fmt, x: Ext, w: u32) Enc {
    return .{ .f = f, .x = x, .w = w };
}
/// The first six bits, and an extended opcode that ends before the last bit.
fn p(first: u32, more: u32) u32 {
    return (first << 26) | (more << 1);
}

pub fn info(op: Op) Enc {
    return switch (op) {
        .addi => e(.di, .i, p(14, 0)),
        .addis => e(.di, .i, p(15, 0)),
        .addic => e(.di, .i, p(12, 0)),
        .mulli => e(.di, .i, p(7, 0)),
        .subfic => e(.di, .i, p(8, 0)),
        .ori => e(.du, .i, p(24, 0)),
        .oris => e(.du, .i, p(25, 0)),
        .xori => e(.du, .i, p(26, 0)),
        .xoris => e(.du, .i, p(27, 0)),
        .andi_ => e(.du, .i, p(28, 0)),
        .andis_ => e(.du, .i, p(29, 0)),
        .add => e(.x, .i, p(31, 266)),
        .subf => e(.x, .i, p(31, 40)),
        .neg => e(.x1, .i, p(31, 104)),
        .mullw => e(.x, .i, p(31, 235)),
        .mulhw => e(.x, .i, p(31, 75)),
        .mulhwu => e(.x, .i, p(31, 11)),
        .mulld => e(.x, .x64, p(31, 233)),
        .mulhd => e(.x, .x64, p(31, 73)),
        .mulhdu => e(.x, .x64, p(31, 9)),
        .divw => e(.x, .i, p(31, 491)),
        .divwu => e(.x, .i, p(31, 459)),
        .divd => e(.x, .x64, p(31, 489)),
        .divdu => e(.x, .x64, p(31, 457)),
        .addc => e(.x, .i, p(31, 10)),
        .adde => e(.x, .i, p(31, 138)),
        .subfc => e(.x, .i, p(31, 8)),
        .subfe => e(.x, .i, p(31, 136)),
        .addze => e(.x1, .i, p(31, 202)),
        .subfze => e(.x1, .i, p(31, 200)),
        .@"and" => e(.l, .i, p(31, 28)),
        .@"or" => e(.l, .i, p(31, 444)),
        .xor => e(.l, .i, p(31, 316)),
        .nand => e(.l, .i, p(31, 476)),
        .nor => e(.l, .i, p(31, 124)),
        .eqv => e(.l, .i, p(31, 284)),
        .andc => e(.l, .i, p(31, 60)),
        .orc => e(.l, .i, p(31, 412)),
        .extsb => e(.l1, .i, p(31, 954)),
        .extsh => e(.l1, .i, p(31, 922)),
        .extsw => e(.l1, .x64, p(31, 986)),
        .cntlzw => e(.l1, .i, p(31, 26)),
        .cntlzd => e(.l1, .x64, p(31, 58)),
        .cnttzw => e(.l1, .p9, p(31, 538)),
        .cnttzd => e(.l1, .p9, p(31, 570)),
        .popcntw => e(.l1, .popcnt, p(31, 378)),
        .popcntd => e(.l1, .popcnt, p(31, 506)),
        .modsw => e(.x, .p9, p(31, 779)),
        .moduw => e(.x, .p9, p(31, 267)),
        .modsd => e(.x, .p9, p(31, 777)),
        .modud => e(.x, .p9, p(31, 265)),
        .slw => e(.l, .i, p(31, 24)),
        .srw => e(.l, .i, p(31, 536)),
        .sraw => e(.l, .i, p(31, 792)),
        .srawi => e(.sh5, .i, p(31, 824)),
        .sld => e(.l, .x64, p(31, 27)),
        .srd => e(.l, .x64, p(31, 539)),
        .srad => e(.l, .x64, p(31, 794)),
        .sradi => e(.sh6, .x64, p(31, 826)),
        .rlwinm => e(.rw, .i, p(21, 0)),
        .rlwimi => e(.rw, .i, p(20, 0)),
        .rldicl => e(.rd, .x64, p(30, 0)),
        .rldicr => e(.rd, .x64, p(30, 2)),
        .rldimi => e(.rd, .x64, p(30, 6)),
        .isel => e(.sel, .isel, p(31, 15)),
        .cmpw => e(.cmp, .i, p(31, 0)),
        .cmplw => e(.cmp, .i, p(31, 32)),
        .cmpd => e(.cmp, .x64, p(31, 0) | (1 << 21)),
        .cmpld => e(.cmp, .x64, p(31, 32) | (1 << 21)),
        .cmpwi => e(.cmpi, .i, p(11, 0)),
        .cmplwi => e(.cmpli, .i, p(10, 0)),
        .cmpdi => e(.cmpi, .x64, p(11, 0) | (1 << 21)),
        .cmpldi => e(.cmpli, .x64, p(10, 0) | (1 << 21)),
        .cror => e(.cr, .i, p(19, 449)),
        .crnor => e(.cr, .i, p(19, 33)),
        .crxor => e(.cr, .i, p(19, 193)),
        .creqv => e(.cr, .i, p(19, 289)),
        // Older processors read the bit that says "one field" as nothing and give all of them.
        .mfocrf => e(.to, .i, p(31, 19) | (1 << 20) | (0x80 << 12)),
        .mfcr => e(.to, .i, p(31, 19)),
        .mtcrf => e(.from, .i, p(31, 144) | (0xff << 12)),
        .mflr => e(.to, .i, p(31, 339) | (8 << 16)),
        .mtlr => e(.from, .i, p(31, 467) | (8 << 16)),
        .mfctr => e(.to, .i, p(31, 339) | (9 << 16)),
        .mtctr => e(.from, .i, p(31, 467) | (9 << 16)),
        .lbz => e(.lo, .i, p(34, 0)),
        .lhz => e(.lo, .i, p(40, 0)),
        .lha => e(.lo, .i, p(42, 0)),
        .lwz => e(.lo, .i, p(32, 0)),
        .lwa => e(.lo4, .x64, p(58, 1)),
        .ld => e(.lo4, .x64, p(58, 0)),
        .stb => e(.st, .i, p(38, 0)),
        .sth => e(.st, .i, p(44, 0)),
        .stw => e(.st, .i, p(36, 0)),
        .std => e(.st4, .x64, p(62, 0)),
        .stwu => e(.st, .i, p(37, 0)),
        .stdu => e(.st4, .x64, p(62, 0) | 1),
        .lbzx => e(.lx, .i, p(31, 87)),
        .lhzx => e(.lx, .i, p(31, 279)),
        .lhax => e(.lx, .i, p(31, 343)),
        .lwzx => e(.lx, .i, p(31, 23)),
        .lwax => e(.lx, .x64, p(31, 341)),
        .ldx => e(.lx, .x64, p(31, 21)),
        .stbx => e(.sx, .i, p(31, 215)),
        .sthx => e(.sx, .i, p(31, 407)),
        .stwx => e(.sx, .i, p(31, 151)),
        .stdx => e(.sx, .x64, p(31, 149)),
        .stwux => e(.sx, .i, p(31, 183)),
        .stdux => e(.sx, .x64, p(31, 181)),
        .lhbrx => e(.lx, .i, p(31, 790)),
        .lwbrx => e(.lx, .i, p(31, 534)),
        .ldbrx => e(.lx, .ldbrx, p(31, 532)),
        .sthbrx => e(.sx, .i, p(31, 918)),
        .stwbrx => e(.sx, .i, p(31, 662)),
        .stdbrx => e(.sx, .ldbrx, p(31, 660)),
        .lbarx => e(.rr, .part, p(31, 52)),
        .lharx => e(.rr, .part, p(31, 116)),
        .lwarx => e(.rr, .i, p(31, 20)),
        .ldarx => e(.rr, .x64, p(31, 84)),
        .stbcx_ => e(.rc, .part, p(31, 694) | 1),
        .sthcx_ => e(.rc, .part, p(31, 726) | 1),
        .stwcx_ => e(.rc, .i, p(31, 150) | 1),
        .stdcx_ => e(.rc, .x64, p(31, 214) | 1),
        .sync => e(.alone, .i, p(31, 598)),
        .lwsync => e(.alone, .i, p(31, 598) | (1 << 21)),
        .isync => e(.alone, .i, p(19, 150)),
        .trap => e(.alone, .i, p(31, 4) | (31 << 21)),
        .sc => e(.alone, .i, 0x44000002),
        .nop => e(.alone, .i, p(24, 0)),
        .b => e(.j24, .i, p(18, 0)),
        .bl => e(.j24, .i, p(18, 0) | 1),
        .bt => e(.j14, .i, p(16, 0) | (12 << 21)),
        .bf => e(.j14, .i, p(16, 0) | (4 << 21)),
        .blr => e(.alone, .i, p(19, 16) | (20 << 21)),
        .bctr => e(.alone, .i, p(19, 528) | (20 << 21)),
        .bctrl => e(.alone, .i, p(19, 528) | (20 << 21) | 1),
        .lfs => e(.lo, .f, p(48, 0)),
        .lfd => e(.lo, .f, p(50, 0)),
        .stfs => e(.st, .f, p(52, 0)),
        .stfd => e(.st, .f, p(54, 0)),
        .lfsx => e(.lx, .f, p(31, 535)),
        .lfdx => e(.lx, .f, p(31, 599)),
        .stfsx => e(.sx, .f, p(31, 663)),
        .stfdx => e(.sx, .f, p(31, 727)),
        .fadd => e(.f3, .f, p(63, 21)),
        .fadds => e(.f3, .f, p(59, 21)),
        .fsub => e(.f3, .f, p(63, 20)),
        .fsubs => e(.f3, .f, p(59, 20)),
        .fmul => e(.fm, .f, p(63, 25)),
        .fmuls => e(.fm, .f, p(59, 25)),
        .fdiv => e(.f3, .f, p(63, 18)),
        .fdivs => e(.f3, .f, p(59, 18)),
        .fmadd => e(.f4, .f, p(63, 29)),
        .fmadds => e(.f4, .f, p(59, 29)),
        .fsqrt => e(.f1, .fsqrt, p(63, 22)),
        .fsqrts => e(.f1, .fsqrt, p(59, 22)),
        .fmr => e(.f1, .f, p(63, 72)),
        .fneg => e(.f1, .f, p(63, 40)),
        .fabs => e(.f1, .f, p(63, 264)),
        .fcpsgn => e(.f3, .fprnd, p(63, 8)),
        .frsp => e(.f1, .f, p(63, 12)),
        .frim => e(.f1, .fprnd, p(63, 488)),
        .frip => e(.f1, .fprnd, p(63, 456)),
        .friz => e(.f1, .fprnd, p(63, 424)),
        .fctidz => e(.f1, .f, p(63, 815)),
        .fctiwz => e(.f1, .f, p(63, 15)),
        .fctiduz => e(.f1, .fpcvt, p(63, 943)),
        .fctiwuz => e(.f1, .fpcvt, p(63, 143)),
        .fcfid => e(.f1, .f, p(63, 846)),
        .fcfids => e(.f1, .fpcvt, p(59, 846)),
        .fcfidu => e(.f1, .fpcvt, p(63, 974)),
        .fcfidus => e(.f1, .fpcvt, p(59, 974)),
        .fcmpu => e(.fc, .f, p(63, 0)),
        .mtvsrd => e(.gf, .direct, p(31, 179)),
        .mfvsrd => e(.fg, .direct, p(31, 51)),
        .xscvdpspn => e(.xx, .direct, p(60, 0) | (267 << 2)),
        .xscvspdpn => e(.xx, .direct, p(60, 0) | (331 << 2)),
        .sym, .call, .tail => e(.pseudo, .i, 0),
    };
}

pub fn fits16(x: i64) bool {
    return x >= -0x8000 and x < 0x8000;
}
/// What `ori` and its like, and comparisons without a sign take.
pub fn fitsU16(x: i64) bool {
    return x >= 0 and x < 0x1_0000;
}
/// What `addis` adds when `addi` adds the lower 16 bits, as a number with a sign.
pub fn upper(x: i64) i64 {
    return (x -% ir.signExtend(x, 16)) >> 16;
}
/// `imm` of `rlwinm` and `rlwimi`: turned to the left by `sh`, the bits from `mb` to `me` stay,
/// counted from the upper end. With `mb` past `me` they are those outside.
pub fn mask32(sh: u32, mb: u32, me: u32) i64 {
    return sh | (mb << 6) | (me << 12);
}
/// `imm` of `rldicl` (bits from `m` on stay), `rldicr` (bits up to `m`) and `rldimi` (bits from
/// `m` to 63 - sh).
pub fn mask64(sh: u32, m: u32) i64 {
    return sh | (m << 6);
}
fn within(x: i64, n: u6) bool {
    const h = @as(i64, 1) << (n - 1);
    return x >= -h and x < h;
}

pub fn isJump(op: Op) bool {
    return switch (info(op).f) {
        .j14, .j24 => true,
        else => false,
    };
}
/// The branch that is taken when `op` is not.
pub fn invert(op: Op) Op {
    return switch (op) {
        .bt => .bf,
        .bf => .bt,
        else => op,
    };
}
/// The jump `op` goes `x` bytes far.
pub fn reaches(op: Op, x: i64) bool {
    return within(x, if (info(op).f == .j14) 16 else 26);
}

/// The machine word. Of jumps `m.imm` is the distance in bytes.
pub fn encode(m: M) ir.Error!u32 {
    const t = info(m.op);
    const d = @as(u32, m.d & 31);
    const a = @as(u32, m.a & 31);
    const b = @as(u32, m.b & 31);
    const c = @as(u32, m.c & 31);
    const x: u32 = @truncate(@as(u64, @bitCast(m.imm)));
    switch (t.f) {
        .di, .lo => {
            if (!fits16(m.imm)) return error.Unsupported;
            return t.w | (d << 21) | (a << 16) | (x & 0xffff);
        },
        .st => {
            if (!fits16(m.imm)) return error.Unsupported;
            return t.w | (b << 21) | (a << 16) | (x & 0xffff);
        },
        .lo4, .st4 => {
            if (!fits16(m.imm) or x & 3 != 0) return error.Unsupported;
            return t.w | ((if (t.f == .lo4) d else b) << 21) | (a << 16) | (x & 0xffff);
        },
        .du => {
            if (!fitsU16(m.imm)) return error.Unsupported;
            return t.w | (a << 21) | (d << 16) | x;
        },
        .x, .f3, .cr => return t.w | (d << 21) | (a << 16) | (b << 11),
        .x1 => return t.w | (d << 21) | (a << 16),
        .l => return t.w | (a << 21) | (d << 16) | (b << 11),
        .l1 => return t.w | (a << 21) | (d << 16),
        .sh5 => {
            if (m.imm < 0 or m.imm > 31) return error.Unsupported;
            return t.w | (a << 21) | (d << 16) | (x << 11);
        },
        .sh6 => {
            if (m.imm < 0 or m.imm > 63) return error.Unsupported;
            return t.w | (a << 21) | (d << 16) | ((x & 31) << 11) | ((x >> 5) << 1);
        },
        .rw => {
            if (m.imm < 0 or m.imm >> 17 != 0 or x & 0x820 != 0) return error.Unsupported;
            return t.w | (a << 21) | (d << 16) | ((x & 31) << 11) | (((x >> 6) & 31) << 6) | (((x >> 12) & 31) << 1);
        },
        .rd => {
            if (m.imm < 0 or m.imm > 0xfff) return error.Unsupported;
            const mb = x >> 6;
            return t.w | (a << 21) | (d << 16) | ((x & 31) << 11) | ((mb & 31) << 6) | ((mb >> 5) << 5) | (((x >> 5) & 1) << 1);
        },
        .sel => return t.w | (d << 21) | (a << 16) | (b << 11) | (c << 6),
        .cmp, .fc => return t.w | (a << 16) | (b << 11),
        .cmpi => {
            if (!fits16(m.imm)) return error.Unsupported;
            return t.w | (a << 16) | (x & 0xffff);
        },
        .cmpli => {
            if (!fitsU16(m.imm)) return error.Unsupported;
            return t.w | (a << 16) | x;
        },
        .to => return t.w | (d << 21),
        .from => return t.w | (a << 21),
        .lx => return t.w | (d << 21) | (a << 16) | (c << 11),
        .sx => return t.w | (b << 21) | (a << 16) | (c << 11),
        .rr => return t.w | (d << 21) | (a << 11),
        .rc => return t.w | (b << 21) | (a << 11),
        .alone => return t.w,
        .j24 => {
            if (!within(m.imm, 26) or x & 3 != 0) return error.Unsupported;
            return t.w | (x & 0x03ff_fffc);
        },
        .j14 => {
            if (!within(m.imm, 16) or x & 3 != 0) return error.Unsupported;
            return t.w | (a << 16) | (x & 0xfffc);
        },
        .fm => return t.w | (d << 21) | (a << 16) | (b << 6),
        .f4 => return t.w | (d << 21) | (a << 16) | (c << 11) | (b << 6),
        .f1, .xx => return t.w | (d << 21) | (a << 11),
        .gf => return t.w | (d << 21) | (a << 16),
        .fg => return t.w | (a << 21) | (d << 16),
        .pseudo => return error.Unsupported,
    }
}

/// Bits of the word that say which instruction it is, and those that are always 0.
fn fixed(op: Op) u32 {
    return switch (info(op).f) {
        .di, .lo, .st, .du, .rw => if (info(op).f == .rw) 0xfc00_0001 else 0xfc00_0000,
        .lo4, .st4 => 0xfc00_0003,
        .x, .l, .lx, .sx, .f3, .cr, .sh5 => 0xfc00_07ff,
        .x1, .l1, .gf, .fg => 0xfc00_ffff,
        .sh6 => 0xfc00_07fd,
        .rd => 0xfc00_001d,
        .sel => 0xfc00_003f,
        .cmp, .fc => 0xffe0_07ff,
        .cmpi, .cmpli => 0xffe0_0000,
        .to, .from => 0xfc1f_ffff,
        .rr, .rc, .f1, .xx => 0xfc1f_07ff,
        .alone => 0xffff_ffff,
        .j24 => 0xfc00_0003,
        .j14 => 0xffe0_0003,
        .fm => 0xfc00_f83f,
        .f4 => 0xfc00_003f,
        .pseudo => 0,
    };
}
/// The instruction of a machine word, as `encode` takes it, except that registers are numbers
/// from 0 to 31 of whichever kind. For tests.
pub fn decode(w: u32) ?M {
    // `nop` is an `ori` too.
    if (w == info(.nop).w) return .{ .op = .nop };
    for (std.enums.values(Op)) |op| {
        const t = info(op);
        if (t.f == .pseudo or w & fixed(op) != t.w) continue;
        const r0: u8 = @intCast((w >> 21) & 31);
        const r1: u8 = @intCast((w >> 16) & 31);
        const r2: u8 = @intCast((w >> 11) & 31);
        const r3: u8 = @intCast((w >> 6) & 31);
        const lo: i64 = w & 0xffff;
        return switch (t.f) {
            .di, .lo => .{ .op = op, .d = r0, .a = r1, .imm = ir.signExtend(lo, 16) },
            .st => .{ .op = op, .b = r0, .a = r1, .imm = ir.signExtend(lo, 16) },
            .lo4 => .{ .op = op, .d = r0, .a = r1, .imm = ir.signExtend(lo & ~@as(i64, 3), 16) },
            .st4 => .{ .op = op, .b = r0, .a = r1, .imm = ir.signExtend(lo & ~@as(i64, 3), 16) },
            .du => .{ .op = op, .d = r1, .a = r0, .imm = lo },
            .x, .f3, .cr => .{ .op = op, .d = r0, .a = r1, .b = r2 },
            .x1, .gf => .{ .op = op, .d = r0, .a = r1 },
            .l => .{ .op = op, .d = r1, .a = r0, .b = r2 },
            .l1, .fg => .{ .op = op, .d = r1, .a = r0 },
            .sh5 => .{ .op = op, .d = r1, .a = r0, .imm = r2 },
            .sh6 => .{ .op = op, .d = r1, .a = r0, .imm = r2 | (@as(i64, (w >> 1) & 1) << 5) },
            .rw => .{ .op = op, .d = r1, .a = r0, .imm = mask32(r2, r3, (w >> 1) & 31) },
            .rd => .{ .op = op, .d = r1, .a = r0, .imm = mask64(r2 | (((w >> 1) & 1) << 5), r3 | (((w >> 5) & 1) << 5)) },
            .sel => .{ .op = op, .d = r0, .a = r1, .b = r2, .c = r3 },
            .cmp, .fc => .{ .op = op, .a = r1, .b = r2 },
            .cmpi => .{ .op = op, .a = r1, .imm = ir.signExtend(lo, 16) },
            .cmpli => .{ .op = op, .a = r1, .imm = lo },
            .to => .{ .op = op, .d = r0 },
            .from => .{ .op = op, .a = r0 },
            .lx => .{ .op = op, .d = r0, .a = r1, .c = r2 },
            .sx => .{ .op = op, .b = r0, .a = r1, .c = r2 },
            .rr => .{ .op = op, .d = r0, .a = r2 },
            .rc => .{ .op = op, .b = r0, .a = r2 },
            .alone => .{ .op = op },
            .j24 => .{ .op = op, .imm = ir.signExtend(w & 0x03ff_fffc, 26) },
            .j14 => .{ .op = op, .a = r1, .imm = ir.signExtend(lo & 0xfffc, 16) },
            .fm => .{ .op = op, .d = r0, .a = r1, .b = r3 },
            .f4 => .{ .op = op, .d = r0, .a = r1, .b = r3, .c = r2 },
            .f1, .xx => .{ .op = op, .d = r0, .a = r2 },
            .pseudo => null,
        };
    }
    return null;
}

/// The instructions that put `x` into `d`; at most `li_max`. Only a constant past 32 bits takes a
/// processor of 64.
pub const li_max = 5;
pub fn li(d: u8, x: i64, buf: *[li_max]M) []M {
    if (fits16(x)) {
        buf[0] = .{ .op = .addi, .d = d, .imm = x };
        return buf[0..1];
    }
    if (ir.signExtend(x, 32) == x) {
        buf[0] = .{ .op = .addis, .d = d, .imm = x >> 16 };
        if (x & 0xffff == 0) return buf[0..1];
        buf[1] = .{ .op = .ori, .d = d, .a = d, .imm = x & 0xffff };
        return buf[0..2];
    }
    // A short one further up.
    const n = @ctz(x);
    if (fits16(x >> @intCast(n))) {
        buf[0] = .{ .op = .addi, .d = d, .imm = x >> @intCast(n) };
        buf[1] = .{ .op = .rldicr, .d = d, .a = d, .imm = mask64(n, 63 - @as(u32, n)) };
        return buf[0..2];
    }
    // 32 bits without a sign.
    var len: usize = undefined;
    const hi = x >> 32;
    if (hi == 0) {
        const low = ir.signExtend(x, 32);
        buf[0] = .{ .op = .addis, .d = d, .imm = low >> 16 };
        len = 1;
        if (x & 0xffff != 0) {
            buf[len] = .{ .op = .ori, .d = d, .a = d, .imm = x & 0xffff };
            len += 1;
        }
        buf[len] = .{ .op = .rldicl, .d = d, .a = d, .imm = mask64(0, 32) };
        return buf[0 .. len + 1];
    }
    if (fits16(hi)) {
        buf[0] = .{ .op = .addi, .d = d, .imm = hi };
        len = 1;
    } else {
        buf[0] = .{ .op = .addis, .d = d, .imm = hi >> 16 };
        len = 1;
        if (hi & 0xffff != 0) {
            buf[len] = .{ .op = .ori, .d = d, .a = d, .imm = hi & 0xffff };
            len += 1;
        }
    }
    buf[len] = .{ .op = .rldicr, .d = d, .a = d, .imm = mask64(32, 31) };
    len += 1;
    if ((x >> 16) & 0xffff != 0) {
        buf[len] = .{ .op = .oris, .d = d, .a = d, .imm = (x >> 16) & 0xffff };
        len += 1;
    }
    if (x & 0xffff != 0) {
        buf[len] = .{ .op = .ori, .d = d, .a = d, .imm = x & 0xffff };
        len += 1;
    }
    return buf[0..len];
}

const f0 = vec;
test "words" {
    const t = [_]struct { M, u32 }{
        .{ .{ .op = .mflr, .d = 0 }, 0x7c0802a6 },
        .{ .{ .op = .crxor, .d = 6, .a = 6, .b = 6 }, 0x4cc63182 },
        .{ .{ .op = .creqv, .d = 6, .a = 6, .b = 6 }, 0x4cc63242 },
        .{ .{ .op = .mtlr, .a = 0 }, 0x7c0803a6 },
        .{ .{ .op = .mtctr, .a = 12 }, 0x7d8903a6 },
        .{ .{ .op = .blr }, 0x4e800020 },
        .{ .{ .op = .bctr }, 0x4e800420 },
        .{ .{ .op = .bctrl }, 0x4e800421 },
        .{ .{ .op = .stdu, .b = sp, .a = sp, .imm = -32 }, 0xf821ffe1 },
        .{ .{ .op = .stwu, .b = sp, .a = sp, .imm = -16 }, 0x9421fff0 },
        .{ .{ .op = .std, .b = 0, .a = sp, .imm = 16 }, 0xf8010010 },
        .{ .{ .op = .ld, .d = toc, .a = sp, .imm = 24 }, 0xe8410018 },
        .{ .{ .op = .@"or", .d = 31, .a = 1, .b = 1 }, 0x7c3f0b78 }, // mr
        .{ .{ .op = .nop }, 0x60000000 },
        .{ .{ .op = .addi, .d = sp, .a = sp, .imm = 32 }, 0x38210020 },
        .{ .{ .op = .addi, .d = 3 }, 0x38600000 }, // li
        .{ .{ .op = .add, .d = 3, .a = 3, .b = 4 }, 0x7c632214 },
        .{ .{ .op = .lwsync }, 0x7c2004ac },
        .{ .{ .op = .sync }, 0x7c0004ac },
        .{ .{ .op = .isync }, 0x4c00012c },
        .{ .{ .op = .trap }, 0x7fe00008 },
        .{ .{ .op = .rldicl, .d = 3, .a = 3, .imm = mask64(0, 32) }, 0x78630020 }, // clrldi
        .{ .{ .op = .rldicr, .d = 3, .a = 3, .imm = mask64(32, 31) }, 0x786307c6 }, // sldi
        .{ .{ .op = .rlwinm, .d = 3, .a = 3, .imm = mask32(2, 0, 29) }, 0x5463103a }, // slwi
        .{ .{ .op = .mfvsrd, .d = 3, .a = f0 + 1 }, 0x7c230066 },
        .{ .{ .op = .fcfid, .d = f0 + 1, .a = f0 + 1 }, 0xfc200e9c },
        .{ .{ .op = .fmul, .d = f0 + 1, .a = f0 + 1, .b = f0 + 2 }, 0xfc2100b2 },
        .{ .{ .op = .fmr, .d = f0 + 1, .a = f0 + 2 }, 0xfc201090 },
        .{ .{ .op = .bt, .a = eq, .imm = 8 }, 0x41820008 }, // beq
        .{ .{ .op = .bf, .a = eq, .imm = -8 }, 0x4082fff8 }, // bne
        .{ .{ .op = .b, .imm = -4 }, 0x4bfffffc },
        .{ .{ .op = .cmpdi, .a = 3 }, 0x2c230000 },
        .{ .{ .op = .cmpwi, .a = 3 }, 0x2c030000 },
        .{ .{ .op = .lwarx, .d = 5, .a = 3 }, 0x7ca01828 },
        .{ .{ .op = .stwcx_, .b = 6, .a = 3 }, 0x7cc0192d },
    };
    for (t) |x| try std.testing.expectEqual(x[1], try encode(x[0]));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .addi, .imm = 0x8000 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .ori, .imm = -1 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .ld, .imm = 6 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .bt, .imm = 1 << 15 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .b, .imm = 1 << 25 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .srawi, .imm = 32 }));
}
test "every word is read back" {
    for (std.enums.values(Op)) |op| {
        const f = info(op).f;
        if (f == .pseudo) continue;
        for ([_]i64{ 0, 1, 2, 4, 20, 31, 63, 0x7fff, 0xffff, -4, -0x8000, mask32(3, 7, 30), mask64(33, 62), 0x7ffc, -0x2000000, 0x1fffffc }) |imm| {
            const m: M = switch (f) {
                .di, .du, .sh5, .sh6, .rw, .rd, .lo, .lo4 => .{ .op = op, .d = 21, .a = 10, .imm = imm },
                .x, .l, .cr, .f3, .fm => .{ .op = op, .d = 21, .a = 10, .b = 31 },
                .x1, .l1, .rr, .f1, .xx, .gf, .fg => .{ .op = op, .d = 21, .a = 10 },
                .sel, .f4 => .{ .op = op, .d = 21, .a = 10, .b = 31, .c = 9 },
                .cmp, .fc => .{ .op = op, .a = 10, .b = 31 },
                .cmpi, .cmpli, .j14 => .{ .op = op, .a = 10, .imm = imm },
                .to => .{ .op = op, .d = 21 },
                .from => .{ .op = op, .a = 21 },
                .st, .st4 => .{ .op = op, .b = 21, .a = 10, .imm = imm },
                .lx => .{ .op = op, .d = 21, .a = 10, .c = 30 },
                .sx => .{ .op = op, .b = 21, .a = 10, .c = 30 },
                .rc => .{ .op = op, .b = 21, .a = 10 },
                .alone => .{ .op = op },
                .j24 => .{ .op = op, .imm = imm },
                .pseudo => unreachable,
            };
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
            ([_]i64{ 0, 1, -1, 0x7fff, 0x8000, 0xffff, 0x1_0000, -0x8000, -0x8001, 0x7fff_ffff, 0x7fff_8000, 0xffff_ffff, std.math.minInt(i64), std.math.maxInt(i64), 0x1_0000_0000, 0x4330_0000_0000_0000 })[k]
        else
            @as(i64, @bitCast(seed)) >> @intCast((seed >> 7) & 63);
        var buf: [li_max]M = undefined;
        var r: i64 = 0x5555_5555_5555_5555;
        for (li(10, x, &buf)) |m| {
            const a = if (m.a == 0) 0 else r;
            _ = try encode(m);
            r = switch (m.op) {
                .addi => a +% m.imm,
                .addis => a +% (m.imm << 16),
                .ori => a | m.imm,
                .oris => a | (m.imm << 16),
                .rldicr => a << @intCast(m.imm & 63),
                .rldicl => a & 0xffff_ffff,
                else => return error.Unsupported,
            };
        }
        try std.testing.expectEqual(x, r);
        if (x >= -0x8000_0000 and x < 0x8000_0000) try std.testing.expect(li(10, x, &buf).len <= 2);
    }
    try std.testing.expectEqual(@as(i64, 0x1235), upper(0x1234_8000));
}
