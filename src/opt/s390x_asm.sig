//! z/Architecture instructions: a readable form (`M`) and its bytes. The names of `Op` are the
//! assembler's. An instruction for memory exists once here, with 20 signed bits of distance;
//! `encode` takes the shorter one with 12 bits where there is one and it does. 64-bit
//! processors from the z10 on; `Ext` names what came later.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const none = ir.none;

/// Register numbers: 0-15 general, 16-31 floating. As a base or an index 0 is no register.
pub const vec = 16;
/// The return address, in a function and in what it calls.
pub const ra = 14;
pub const sp = 15;

/// What has to be there for an instruction: always, distinct operands, loads on a condition,
/// the third set of miscellaneous extensions.
pub const Ext = enum(u8) { z, distinct_ops, load_store_on_cond, miscellaneous_extensions_3 };

/// Two operands: d is the first one and the result, `a` the second. The compare instructions
/// have `a` and `b`. Memory is [a + b + imm].
pub const Op = enum(u8) {
    // Two registers
    lgr,
    lr,
    agr,
    ar,
    sgr,
    sr,
    ngr,
    nr,
    ogr,
    @"or",
    xgr,
    xr,
    msgr,
    msr,
    lcgr, // d <- -a
    lcr,
    lgfr, // the lower half of a, its sign above
    llgfr,
    lghr,
    llghr,
    lgbr,
    llgcr,
    lrvgr, // bytes the other way around
    lrvr,
    flogr, // d <- zeros above the highest bit of a, d + 1 <- a without that bit
    mlgr, // d:d+1 <- (d+1) * a
    dlgr, // d:d+1 / a: d is the rest, d+1 the quotient
    dlr,
    dsgr, // d+1 / a, the same
    dsgfr,
    popcnt, // c: 8, of the whole register
    ear, // d <- access register a, its lower half
    cgr, // a with b
    cr,
    clgr,
    clr,
    ipm, // d <- the condition code in bits 28 and 29, zeros in 30 and 31
    // Three
    agrk, // d <- a + b
    ark,
    sgrk,
    srk,
    ngrk,
    nrk,
    ogrk,
    ork,
    xgrk,
    xrk,
    locgr, // d <- a if the condition is in c
    // With a constant
    lghi,
    lgfi,
    llilf,
    llihf, // the upper half, zeros below
    iihf, // the upper half, the lower one stays
    iilf,
    aghi, // d <- d + imm
    ahi,
    agfi,
    afi,
    mghi,
    mhi,
    msgfi,
    msfi,
    nill, // the lowest 16 bits
    nihf,
    nilf,
    oihf,
    oilf,
    xihf,
    xilf,
    cgfi, // a with imm
    cfi,
    clgfi,
    clfi,
    tmll, // 16 bits of a that imm asks for: 0 none, 3 all, else 1 and 2
    tmlh,
    tmhl,
    tmhh,
    risbg, // see `bits`
    // Shifts by imm + a register b
    sllg, // d <- a << ...
    srlg,
    srag,
    rllg,
    rll,
    sll, // d <- d << ...
    srl,
    sra,
    // Memory
    lg,
    l,
    lgf,
    llgf,
    lgh,
    llgh,
    lgb,
    llgc,
    stg, // of d
    st,
    sth,
    stc,
    la, // the address itself
    ld,
    le,
    std,
    ste,
    stmg, // d to c
    lmg,
    cs, // [a + imm] == d ? c into it : it into d
    csg,
    // Jumps, see `M.aux`; c is the mask of condition codes: 8 is code 0, 1 is code 3
    brc,
    cgrj, // a with b
    crj,
    clgrj,
    clrj,
    cgij, // a with imm
    cij,
    clgij,
    clij,
    bcr, // to register a; with 0 not at all, but memory is in order
    basr, // to a, d <- behind it
    // Floats: an f32 is the upper half of its register
    ldr,
    ler,
    lzdr, // d <- 0
    lzer,
    ldgr, // the bits of a general register
    lgdr,
    adbr,
    aebr,
    sdbr,
    sebr,
    mdbr,
    meebr,
    ddbr,
    debr,
    madbr, // d <- d + a * b
    maebr,
    sqdbr,
    sqebr,
    lcdfr, // the other sign, of either size
    lpdfr,
    cdbr, // a with b: 3 is not a number
    cebr,
    fidbr, // to an integer, c says how: 5 to zero, 6 up, 7 down
    fiebr,
    ldebr,
    ledbr,
    cefbr,
    cdfbr,
    cegbr,
    cdgbr,
    cfebr, // c as above
    cfdbr,
    cgebr,
    cgdbr,
    trap, // jumps into its own middle, which is no instruction
    // Not instructions: the sink fills in what the caller's symbol needs.
    sym, // d <- the address of `aux` + imm; r1 and nothing else is lost, conditions stay
    call, // aux; r14 is lost
    tail, // a jump to aux for good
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
    /// Jumps: the block; `none`: `to` is how many instructions of the list to go.
    aux: u32 = none,
    to: i32 = 0,
    loc: u32 = 0,
};

pub const Fmt = enum {
    rr, // d, a
    rr_c, // a, b
    rre, // d, a
    rre_c, // a, b
    rre_d, // d
    rre_e, // d, access register a
    rrf_a, // d, a, b
    rrf_c, // d, a, mask c
    rrf_e, // the same, for floats
    rrd, // d, a, b
    ri, // d, imm
    ri_c, // a, imm
    ri_u, // without a sign
    ri_cu,
    ril, // d, imm
    ril_c, // a, imm
    ril_u,
    ril_cu,
    bits, // d, a, imm
    rsy, // d, a, b, imm
    rs, // d, b, imm
    mem, // d, a, b, imm
    multi, // d, c, a, imm
    j, // c, to
    j_rr, // a, b, c, to
    j_ri, // a, imm, c, to
    j_ru,
    bcr, // c, a
    basr, // d, a
    fixed, // nothing
    pseudo,
};
/// `w`: the first byte and the last, or the first two, or the first and four bits.
/// `s`: the instruction with a distance of 12 bits.
const Enc = struct { f: Fmt, w: u16, s: u8 = 0, x: Ext = .z };

fn e(f: Fmt, w: u16) Enc {
    return .{ .f = f, .w = w };
}
fn s2(f: Fmt, w: u16, s: u8) Enc {
    return .{ .f = f, .w = w, .s = s };
}
fn ex(f: Fmt, x: Ext, w: u16) Enc {
    return .{ .f = f, .w = w, .x = x };
}

pub fn info(op: Op) Enc {
    return switch (op) {
        .lgr => e(.rre, 0xb904),
        .lr => e(.rr, 0x18),
        .agr => e(.rre, 0xb908),
        .ar => e(.rr, 0x1a),
        .sgr => e(.rre, 0xb909),
        .sr => e(.rr, 0x1b),
        .ngr => e(.rre, 0xb980),
        .nr => e(.rr, 0x14),
        .ogr => e(.rre, 0xb981),
        .@"or" => e(.rr, 0x16),
        .xgr => e(.rre, 0xb982),
        .xr => e(.rr, 0x17),
        .msgr => e(.rre, 0xb90c),
        .msr => e(.rre, 0xb252),
        .lcgr => e(.rre, 0xb903),
        .lcr => e(.rr, 0x13),
        .lgfr => e(.rre, 0xb914),
        .llgfr => e(.rre, 0xb916),
        .lghr => e(.rre, 0xb907),
        .llghr => e(.rre, 0xb985),
        .lgbr => e(.rre, 0xb906),
        .llgcr => e(.rre, 0xb984),
        .lrvgr => e(.rre, 0xb90f),
        .lrvr => e(.rre, 0xb91f),
        .flogr => e(.rre, 0xb983),
        .mlgr => e(.rre, 0xb986),
        .dlgr => e(.rre, 0xb987),
        .dlr => e(.rre, 0xb997),
        .dsgr => e(.rre, 0xb90d),
        .dsgfr => e(.rre, 0xb91d),
        .popcnt => ex(.rrf_c, .miscellaneous_extensions_3, 0xb9e1),
        .ear => e(.rre_e, 0xb24f),
        .cgr => e(.rre_c, 0xb920),
        .cr => e(.rr_c, 0x19),
        .clgr => e(.rre_c, 0xb921),
        .clr => e(.rr_c, 0x15),
        .ipm => e(.rre_d, 0xb222),
        .agrk => ex(.rrf_a, .distinct_ops, 0xb9e8),
        .ark => ex(.rrf_a, .distinct_ops, 0xb9f8),
        .sgrk => ex(.rrf_a, .distinct_ops, 0xb9e9),
        .srk => ex(.rrf_a, .distinct_ops, 0xb9f9),
        .ngrk => ex(.rrf_a, .distinct_ops, 0xb9e4),
        .nrk => ex(.rrf_a, .distinct_ops, 0xb9f4),
        .ogrk => ex(.rrf_a, .distinct_ops, 0xb9e6),
        .ork => ex(.rrf_a, .distinct_ops, 0xb9f6),
        .xgrk => ex(.rrf_a, .distinct_ops, 0xb9e7),
        .xrk => ex(.rrf_a, .distinct_ops, 0xb9f7),
        .locgr => ex(.rrf_c, .load_store_on_cond, 0xb9e2),
        .lghi => e(.ri, 0xa79),
        .lgfi => e(.ril, 0xc01),
        .llilf => e(.ril_u, 0xc0f),
        .llihf => e(.ril_u, 0xc0e),
        .iihf => e(.ril_u, 0xc08),
        .iilf => e(.ril_u, 0xc09),
        .aghi => e(.ri, 0xa7b),
        .ahi => e(.ri, 0xa7a),
        .agfi => e(.ril, 0xc28),
        .afi => e(.ril, 0xc29),
        .mghi => e(.ri, 0xa7d),
        .mhi => e(.ri, 0xa7c),
        .msgfi => e(.ril, 0xc20),
        .msfi => e(.ril, 0xc21),
        .nill => e(.ri_u, 0xa57),
        .nihf => e(.ril_u, 0xc0a),
        .nilf => e(.ril_u, 0xc0b),
        .oihf => e(.ril_u, 0xc0c),
        .oilf => e(.ril_u, 0xc0d),
        .xihf => e(.ril_u, 0xc06),
        .xilf => e(.ril_u, 0xc07),
        .cgfi => e(.ril_c, 0xc2c),
        .cfi => e(.ril_c, 0xc2d),
        .clgfi => e(.ril_cu, 0xc2e),
        .clfi => e(.ril_cu, 0xc2f),
        .tmll => e(.ri_cu, 0xa71),
        .tmlh => e(.ri_cu, 0xa70),
        .tmhl => e(.ri_cu, 0xa73),
        .tmhh => e(.ri_cu, 0xa72),
        .risbg => e(.bits, 0xec55),
        .sllg => e(.rsy, 0xeb0d),
        .srlg => e(.rsy, 0xeb0c),
        .srag => e(.rsy, 0xeb0a),
        .rllg => e(.rsy, 0xeb1c),
        .rll => e(.rsy, 0xeb1d),
        .sll => e(.rs, 0x89),
        .srl => e(.rs, 0x88),
        .sra => e(.rs, 0x8a),
        .lg => e(.mem, 0xe304),
        .l => s2(.mem, 0xe358, 0x58),
        .lgf => e(.mem, 0xe314),
        .llgf => e(.mem, 0xe316),
        .lgh => e(.mem, 0xe315),
        .llgh => e(.mem, 0xe391),
        .lgb => e(.mem, 0xe377),
        .llgc => e(.mem, 0xe390),
        .stg => e(.mem, 0xe324),
        .st => s2(.mem, 0xe350, 0x50),
        .sth => s2(.mem, 0xe370, 0x40),
        .stc => s2(.mem, 0xe372, 0x42),
        .la => s2(.mem, 0xe371, 0x41),
        .ld => s2(.mem, 0xed65, 0x68),
        .le => s2(.mem, 0xed64, 0x78),
        .std => s2(.mem, 0xed67, 0x60),
        .ste => s2(.mem, 0xed66, 0x70),
        .stmg => e(.multi, 0xeb24),
        .lmg => e(.multi, 0xeb04),
        .cs => s2(.multi, 0xeb14, 0xba),
        .csg => e(.multi, 0xeb30),
        .brc => e(.j, 0xa74),
        .cgrj => e(.j_rr, 0xec64),
        .crj => e(.j_rr, 0xec76),
        .clgrj => e(.j_rr, 0xec65),
        .clrj => e(.j_rr, 0xec77),
        .cgij => e(.j_ri, 0xec7c),
        .cij => e(.j_ri, 0xec7e),
        .clgij => e(.j_ru, 0xec7d),
        .clij => e(.j_ru, 0xec7f),
        .bcr => e(.bcr, 0x07),
        .basr => e(.basr, 0x0d),
        .ldr => e(.rr, 0x28),
        .ler => e(.rr, 0x38),
        .lzdr => e(.rre_d, 0xb375),
        .lzer => e(.rre_d, 0xb374),
        .ldgr => e(.rre, 0xb3c1),
        .lgdr => e(.rre, 0xb3cd),
        .adbr => e(.rre, 0xb31a),
        .aebr => e(.rre, 0xb30a),
        .sdbr => e(.rre, 0xb31b),
        .sebr => e(.rre, 0xb30b),
        .mdbr => e(.rre, 0xb31c),
        .meebr => e(.rre, 0xb317),
        .ddbr => e(.rre, 0xb31d),
        .debr => e(.rre, 0xb30d),
        .madbr => e(.rrd, 0xb31e),
        .maebr => e(.rrd, 0xb30e),
        .sqdbr => e(.rre, 0xb315),
        .sqebr => e(.rre, 0xb314),
        .lcdfr => e(.rre, 0xb373),
        .lpdfr => e(.rre, 0xb370),
        .cdbr => e(.rre_c, 0xb319),
        .cebr => e(.rre_c, 0xb309),
        .fidbr => e(.rrf_e, 0xb35f),
        .fiebr => e(.rrf_e, 0xb357),
        .ldebr => e(.rre, 0xb304),
        .ledbr => e(.rre, 0xb344),
        .cefbr => e(.rre, 0xb394),
        .cdfbr => e(.rre, 0xb395),
        .cegbr => e(.rre, 0xb3a4),
        .cdgbr => e(.rre, 0xb3a5),
        .cfebr => e(.rrf_e, 0xb398),
        .cfdbr => e(.rrf_e, 0xb399),
        .cgebr => e(.rrf_e, 0xb3a8),
        .cgdbr => e(.rrf_e, 0xb3a9),
        .trap => e(.fixed, 0xa7f4),
        .sym, .call, .tail => e(.pseudo, 0),
    };
}

pub fn fits(x: i64, comptime n: u7) bool {
    return x >= -(@as(i64, 1) << (n - 1)) and x < (@as(i64, 1) << (n - 1));
}
pub fn fitsU(x: i64, comptime n: u7) bool {
    return x >= 0 and x < (@as(i64, 1) << n);
}

/// The constant of `risbg`: bits `lo` to `lo + n - 1` of a after turning it left by `turn`;
/// the others of d become 0 (`zero`) or stay. Bit 0 is the lowest; more than bit 63 goes on at 0.
pub fn bits(lo: u32, n: u32, turn: u32, zero: bool) i64 {
    const first = 63 - ((lo + n - 1) & 63);
    const last = 63 - (lo & 63);
    return first | ((last | @as(u32, if (zero) 0x80 else 0)) << 8) | ((turn & 63) << 16);
}

pub fn isJump(op: Op) bool {
    return switch (info(op).f) {
        .j, .j_rr, .j_ri, .j_ru => true,
        else => false,
    };
}
/// The jump that is taken when `m` is not.
pub fn invert(m: M) M {
    var x = m;
    // The comparisons of `cgrj` and the like never give the code 3.
    x.c = m.c ^ @as(u8, if (m.op == .brc) 15 else 14);
    return x;
}

/// The bytes of an instruction, the first one at the top of the lowest `8 * len` bits.
pub const Word = struct { w: u64, len: u8 };

/// How long `m` is, with a jump that is not far.
pub fn size(m: M) u8 {
    const t = info(m.op);
    return switch (t.f) {
        .rr, .rr_c, .bcr, .basr => 2,
        .rre, .rre_c, .rre_d, .rre_e, .rrf_a, .rrf_c, .rrf_e, .rrd, .ri, .ri_c, .ri_u, .ri_cu, .rs, .j, .fixed => 4,
        .mem, .multi => if (t.s != 0 and m.imm >= 0 and m.imm < 4096) 4 else 6,
        else => 6,
    };
}

/// Of jumps `m.to` is the distance in bytes.
pub fn encode(m: M) ir.Error!Word {
    const t = info(m.op);
    const w: u64 = t.w;
    const d: u64 = m.d & 15;
    const a: u64 = m.a & 15;
    const b: u64 = m.b & 15;
    const c: u64 = m.c & 15;
    const x: u64 = @bitCast(m.imm);
    const hi = (w >> 8) << 40;
    const lo = w & 0xff;
    const n = size(m);
    const far: u64 = @as(u16, @bitCast(std.math.cast(i16, @divFloor(m.to, 2)) orelse return error.Unsupported));
    if (m.to & 1 != 0) return error.Unsupported;
    const r: u64 = switch (t.f) {
        .rr, .basr => (w << 8) | (d << 4) | a,
        .rr_c => (w << 8) | (a << 4) | b,
        .bcr => (w << 8) | (c << 4) | a,
        .rre, .rre_e => (w << 16) | (d << 4) | a,
        .rre_c => (w << 16) | (a << 4) | b,
        .rre_d => (w << 16) | (d << 4),
        .rrf_a => (w << 16) | (b << 12) | (d << 4) | a,
        .rrf_c, .rrf_e => (w << 16) | (c << 12) | (d << 4) | a,
        .rrd => (w << 16) | (d << 12) | (a << 4) | b,
        .ri, .ri_c, .ri_u, .ri_cu => blk: {
            const u = t.f == .ri_u or t.f == .ri_cu;
            if (if (u) !fitsU(m.imm, 16) else !fits(m.imm, 16)) return error.Unsupported;
            const g = if (t.f == .ri_c or t.f == .ri_cu) a else d;
            break :blk ((w >> 4) << 24) | (g << 20) | ((w & 15) << 16) | (x & 0xffff);
        },
        .ril, .ril_c, .ril_u, .ril_cu => blk: {
            const u = t.f == .ril_u or t.f == .ril_cu;
            if (if (u) !fitsU(m.imm, 32) else !fits(m.imm, 32)) return error.Unsupported;
            const g = if (t.f == .ril_c or t.f == .ril_cu) a else d;
            break :blk ((w >> 4) << 40) | (g << 36) | ((w & 15) << 32) | (x & 0xffff_ffff);
        },
        .bits => blk: {
            if (!fitsU(m.imm, 24)) return error.Unsupported;
            break :blk hi | (d << 36) | (a << 32) | ((x & 0xff) << 24) | (((x >> 8) & 0xff) << 16) | (((x >> 16) & 0xff) << 8) | lo;
        },
        .rsy => blk: {
            if (!fits(m.imm, 20)) return error.Unsupported;
            break :blk hi | (d << 36) | (a << 32) | (b << 28) | ((x & 0xfff) << 16) | (((x >> 12) & 0xff) << 8) | lo;
        },
        .rs => blk: {
            if (!fitsU(m.imm, 12)) return error.Unsupported;
            break :blk (w << 24) | (d << 20) | (b << 12) | x;
        },
        .mem, .multi => blk: {
            const y = if (t.f == .mem) b else c;
            if (n == 4) break :blk (@as(u64, t.s) << 24) | (d << 20) | (y << 16) | (a << 12) | x;
            if (!fits(m.imm, 20)) return error.Unsupported;
            break :blk hi | (d << 36) | (y << 32) | (a << 28) | ((x & 0xfff) << 16) | (((x >> 12) & 0xff) << 8) | lo;
        },
        .j => ((w >> 4) << 24) | (c << 20) | ((w & 15) << 16) | far,
        .j_rr => hi | (a << 36) | (b << 32) | (far << 16) | (c << 12) | lo,
        .j_ri, .j_ru => blk: {
            if (if (t.f == .j_ru) !fitsU(m.imm, 8) else !fits(m.imm, 8)) return error.Unsupported;
            break :blk hi | (a << 36) | (c << 32) | (far << 16) | ((x & 0xff) << 8) | lo;
        },
        .fixed => 0xa7f4_0001,
        .pseudo => return error.Unsupported,
    };
    return .{ .w = r, .len = n };
}
/// A jump to `far` bytes from here under condition `mask`, 6 bytes.
pub fn long(mask: u8, far: i64) ir.Error!Word {
    if (far & 1 != 0) return error.Unsupported;
    const x: u32 = @bitCast(std.math.cast(i32, @divExact(far, 2)) orelse return error.Unsupported);
    return .{ .w = 0xc004_0000_0000 | (@as(u64, mask & 15) << 36) | x, .len = 6 };
}
pub fn put(w: Word, out: []u8) ir.Error!void {
    if (out.len < w.len) return error.NoSpace;
    for (out[0..w.len], 0..) |*x, k| x.* = @truncate(w.w >> @intCast(8 * (w.len - 1 - k)));
}

/// The instruction that begins at `x`, as `encode` takes it, except that registers are numbers
/// from 0 to 15 of whichever kind. For tests.
pub fn decode(x: []const u8) ?M {
    if (x.len < 2) return null;
    const len: usize = switch (x[0] >> 6) {
        0 => 2,
        1, 2 => 4,
        else => 6,
    };
    if (x.len < len) return null;
    var w: u64 = 0;
    for (x[0..len]) |y| w = (w << 8) | y;
    for (std.enums.values(Op)) |op| {
        const t = info(op);
        if (t.f == .pseudo) continue;
        var m: M = .{ .op = op };
        const short = t.s != 0 and len == 4 and x[0] == t.s;
        const n4 = struct {
            fn at(v: u64, k: u6) u8 {
                return @truncate((v >> k) & 15);
            }
        }.at;
        const same = short or switch (t.f) {
            .rr, .rr_c, .bcr, .basr => len == 2 and x[0] == t.w,
            .rs => len == 4 and x[0] == t.w,
            .rre, .rre_c, .rre_d, .rre_e, .rrf_a, .rrf_c, .rrf_e, .rrd => len == 4 and w >> 16 == t.w,
            .fixed => w == 0xa7f4_0001,
            .ri, .ri_c, .ri_u, .ri_cu, .j => len == 4 and ((@as(u16, x[0]) << 4) | (x[1] & 15)) == t.w and w != 0xa7f4_0001,
            .ril, .ril_c, .ril_u, .ril_cu => len == 6 and ((@as(u16, x[0]) << 4) | (x[1] & 15)) == t.w,
            else => len == 6 and ((@as(u16, x[0]) << 8) | x[5]) == t.w,
        };
        if (!same) continue;
        const i16v: i64 = @as(i16, @bitCast(@as(u16, @truncate(w))));
        const i32v: i64 = @as(i32, @bitCast(@as(u32, @truncate(w))));
        const disp: i64 = ir.signExtend(@bitCast(((w >> 16) & 0xfff) | (((w >> 8) & 0xff) << 12)), 20);
        switch (t.f) {
            .rr, .basr => {
                m.d = n4(w, 4);
                m.a = n4(w, 0);
            },
            .rr_c, .rre_c => {
                m.a = n4(w, 4);
                m.b = n4(w, 0);
            },
            .bcr => {
                m.c = n4(w, 4);
                m.a = n4(w, 0);
            },
            .rre, .rre_e, .rre_d, .rrf_a, .rrf_c, .rrf_e => {
                m.d = n4(w, 4);
                m.a = n4(w, 0);
                if (t.f == .rrf_a) m.b = n4(w, 12) else m.c = n4(w, 12);
            },
            .rrd => {
                m.d = n4(w, 12);
                m.a = n4(w, 4);
                m.b = n4(w, 0);
            },
            .ri, .ri_u => {
                m.d = n4(w, 20);
                m.imm = if (t.f == .ri) i16v else i16v & 0xffff;
            },
            .ri_c, .ri_cu => {
                m.a = n4(w, 20);
                m.imm = if (t.f == .ri_c) i16v else i16v & 0xffff;
            },
            .ril, .ril_u => {
                m.d = n4(w, 36);
                m.imm = if (t.f == .ril) i32v else i32v & 0xffff_ffff;
            },
            .ril_c, .ril_cu => {
                m.a = n4(w, 36);
                m.imm = if (t.f == .ril_c) i32v else i32v & 0xffff_ffff;
            },
            .bits => {
                m.d = n4(w, 36);
                m.a = n4(w, 32);
                m.imm = @intCast(@as(u32, x[2]) | (@as(u32, x[3]) << 8) | (@as(u32, x[4]) << 16));
            },
            .rsy => {
                m.d = n4(w, 36);
                m.a = n4(w, 32);
                m.b = n4(w, 28);
                m.imm = disp;
            },
            .rs => {
                m.d = n4(w, 20);
                m.b = n4(w, 12);
                m.imm = @intCast(w & 0xfff);
            },
            .mem, .multi => {
                const k: u6 = if (short) 16 else 0;
                m.d = n4(w, 36 - k);
                (if (t.f == .mem) &m.b else &m.c).* = n4(w, 32 - k);
                m.a = n4(w, 28 - k);
                m.imm = if (short) @intCast(w & 0xfff) else disp;
            },
            .j => {
                m.c = n4(w, 20);
                m.to = @intCast(2 * i16v);
            },
            .j_rr, .j_ri, .j_ru => {
                m.a = n4(w, 36);
                m.to = 2 * @as(i32, @as(i16, @bitCast(@as(u16, @truncate(w >> 16)))));
                if (t.f == .j_rr) {
                    m.b = n4(w, 32);
                    m.c = n4(w, 12);
                } else {
                    m.c = n4(w, 32);
                    m.imm = if (t.f == .j_ri) @as(i64, @as(i8, @bitCast(x[4]))) else x[4];
                }
            },
            .fixed => {},
            .pseudo => unreachable,
        }
        return m;
    }
    return null;
}

/// The instructions that put `x` into `d`; at most `li_max`. The condition code stays.
pub const li_max = 2;
pub fn li(d: u8, x: i64, buf: *[li_max]M) []M {
    if (!fits(x, 32) and !fitsU(x, 32) and x & 0xffff_ffff != 0) {
        buf[0] = .{ .op = .llihf, .d = d, .imm = (x >> 32) & 0xffff_ffff };
        buf[1] = .{ .op = .iilf, .d = d, .imm = x & 0xffff_ffff };
        return buf;
    }
    buf[0] = if (fits(x, 16))
        .{ .op = .lghi, .d = d, .imm = x }
    else if (fits(x, 32))
        .{ .op = .lgfi, .d = d, .imm = x }
    else if (fitsU(x, 32))
        .{ .op = .llilf, .d = d, .imm = x }
    else
        .{ .op = .llihf, .d = d, .imm = (x >> 32) & 0xffff_ffff };
    return buf[0..1];
}

test "bytes" {
    // Put together by hand from the tables of the Principles of Operation.
    const t = [_]struct { M, u64 }{
        .{ .{ .op = .stmg, .d = 11, .c = 15, .a = 15, .imm = 88 }, 0xebbf_f058_0024 },
        .{ .{ .op = .lmg, .d = 11, .c = 15, .a = 15, .imm = 248 }, 0xebbf_f0f8_0004 },
        .{ .{ .op = .aghi, .d = 15, .imm = -160 }, 0xa7fb_ff60 },
        .{ .{ .op = .bcr, .c = 15, .a = 14 }, 0x07fe },
        .{ .{ .op = .basr, .d = 14, .a = 1 }, 0x0de1 },
        .{ .{ .op = .lgr, .d = 2, .a = 11 }, 0xb904_002b },
        .{ .{ .op = .lghi, .d = 2, .imm = 0 }, 0xa729_0000 },
        .{ .{ .op = .lg, .d = 1, .a = 15, .imm = -8 }, 0xe310_fff8_ff04 },
        .{ .{ .op = .l, .d = 1, .a = 2, .b = 3, .imm = 4 }, 0x5813_2004 },
        .{ .{ .op = .l, .d = 1, .a = 2, .imm = 4096 }, 0xe310_2000_0158 },
        .{ .{ .op = .la, .d = 2, .a = 3, .b = 4 }, 0x4124_3000 },
        .{ .{ .op = .sllg, .d = 1, .a = 2, .imm = 3 }, 0xeb12_0003_000d },
        .{ .{ .op = .risbg, .d = 2, .a = 3, .imm = bits(0, 8, 0, true) }, 0xec23_38bf_0055 },
        .{ .{ .op = .cgrj, .a = 2, .b = 3, .c = 8, .to = 8 }, 0xec23_0004_8064 },
        .{ .{ .op = .cgij, .a = 2, .imm = -1, .c = 6, .to = -8 }, 0xec26_fffc_ff7c },
        .{ .{ .op = .brc, .c = 15, .to = -4 }, 0xa7f4_fffe },
        .{ .{ .op = .cs, .d = 1, .c = 2, .a = 3 }, 0xba12_3000 },
        .{ .{ .op = .csg, .d = 1, .c = 2, .a = 3 }, 0xeb12_3000_0030 },
        .{ .{ .op = .adbr, .d = vec, .a = vec + 2 }, 0xb31a_0002 },
        .{ .{ .op = .madbr, .d = vec, .a = vec + 2, .b = vec + 4 }, 0xb31e_0024 },
        .{ .{ .op = .cgdbr, .d = 2, .a = vec, .c = 5 }, 0xb3a9_5020 },
        .{ .{ .op = .agrk, .d = 2, .a = 3, .b = 4 }, 0xb9e8_4023 },
        .{ .{ .op = .locgr, .d = 2, .a = 3, .c = 8 }, 0xb9e2_8023 },
        .{ .{ .op = .nilf, .d = 2, .imm = 0xff00 }, 0xc02b_0000_ff00 },
        .{ .{ .op = .ear, .d = 1, .a = 0 }, 0xb24f_0010 },
        .{ .{ .op = .trap }, 0xa7f4_0001 },
    };
    for (t) |x| {
        const w = try encode(x[0]);
        try std.testing.expectEqual(x[1], w.w);
        try std.testing.expectEqual(size(x[0]), w.len);
    }
    try std.testing.expectEqual(0xc0f4_0000_0010, (try long(15, 32)).w);
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .aghi, .imm = 0x8000 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .lg, .imm = 1 << 19 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .brc, .to = 1 << 16 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .brc, .to = 3 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .cgij, .imm = 128 }));
}
test "every instruction is read back" {
    for (std.enums.values(Op)) |op| {
        const f = info(op).f;
        if (f == .pseudo) continue;
        for ([_]i64{ 0, 1, 4, 127, 200, 4095, 4096, -4, -128, -0x8000, 0x7fff, 0xffff, 0x7ffff, -0x80000, 0x7fff_ffff, 0xffff_ffff, -0x8000_0000 }) |imm| {
            var m: M = .{ .op = op };
            switch (f) {
                .rr, .rre, .rre_e, .basr => m = .{ .op = op, .d = 5, .a = 10 },
                .rr_c, .rre_c => m = .{ .op = op, .a = 5, .b = 10 },
                .bcr => m = .{ .op = op, .c = 15, .a = 10 },
                .rre_d => m.d = 9,
                .rrf_a, .rrd => m = .{ .op = op, .d = 5, .a = 10, .b = 3 },
                .rrf_c, .rrf_e => m = .{ .op = op, .d = 5, .a = 10, .c = 7 },
                .ri, .ri_u, .ril, .ril_u => m = .{ .op = op, .d = 5, .imm = imm },
                .ri_c, .ri_cu, .ril_c, .ril_cu => m = .{ .op = op, .a = 5, .imm = imm },
                .bits => m = .{ .op = op, .d = 5, .a = 10, .imm = bits(3, 9, 17, true) },
                .rsy, .mem => m = .{ .op = op, .d = 5, .a = 10, .b = 3, .imm = imm },
                .rs => m = .{ .op = op, .d = 5, .b = 3, .imm = imm },
                .multi => m = .{ .op = op, .d = 5, .c = 10, .a = 3, .imm = imm },
                .j => m = .{ .op = op, .c = 7, .to = std.math.cast(i32, imm) orelse continue },
                .j_rr => m = .{ .op = op, .a = 5, .b = 10, .c = 4, .to = std.math.cast(i32, imm) orelse continue },
                .j_ri, .j_ru => m = .{ .op = op, .a = 5, .imm = imm, .c = 4, .to = -200 },
                .fixed, .pseudo => {},
            }
            const w = encode(m) catch continue; // out of its reach
            var buf: [6]u8 = undefined;
            try put(w, &buf);
            try std.testing.expectEqual(m, decode(&buf).?);
        }
    }
}
test "constants" {
    var seed: u64 = 0x9e3779b97f4a7c15;
    for (0..20000) |k| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const x: i64 = if (k < 12)
            ([_]i64{ 0, 1, -1, 0x7fff, 0x8000, -0x8000, -0x8001, 0x7fff_ffff, 0xffff_ffff, std.math.minInt(i64), std.math.maxInt(i64), 0x1_0000_0000 })[k]
        else
            @as(i64, @bitCast(seed)) >> @intCast((seed >> 7) & 63);
        var buf: [li_max]M = undefined;
        var r: i64 = 0x5555_5555_5555_5555;
        for (li(10, x, &buf)) |m| {
            _ = try encode(m);
            r = switch (m.op) {
                .lghi, .lgfi, .llilf => m.imm,
                .llihf => m.imm << 32,
                .iilf => (r & ~@as(i64, 0xffff_ffff)) | m.imm,
                else => return error.Unsupported,
            };
        }
        try std.testing.expectEqual(x, r);
    }
}
