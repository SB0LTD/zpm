//! ARM64 instructions: a readable form (`M`) and its machine words.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
pub const vector = @import("arm64_vector.sig");
const none = ir.none;

/// Register numbers: 0-30 general, 31 the stack pointer or zero (as the instruction has it),
/// 32-63 vector.
pub const vec = 32;
pub const zr = 31;
pub const sp = 31;

/// Numbers of `.hint`.
pub const Hint = struct {
    /// The return address (x30), signed with the stack pointer; also a target of indirect calls.
    pub const paciasp = 25;
    pub const pacibsp = 27;
    /// Undoes them; a changed address becomes one that faults.
    pub const autiasp = 29;
    pub const autibsp = 31;
    /// A target of indirect calls, or of indirect jumps.
    pub const bti_c = 34;
    pub const bti_j = 36;
};

pub const Op = enum(u8) {
    // ty: .i64 for the 64-bit form, otherwise 32 bits
    movz, // imm << shift
    movn,
    movk,
    add_imm, // d and a may be sp; shift 0 or 12
    sub_imm,
    cmp_imm,
    cmn_imm,
    and_imm,
    orr_imm,
    eor_imm,
    tst_imm,
    add, // d <- a op (b sh shift)
    sub,
    @"and",
    orr,
    orn, // a | ~b
    eor,
    cmp,
    tst,
    add_ext, // d <- a + (b << shift), b as `ext` says and shift at most 4; a may be sp
    madd, // d <- c + a * b
    msub, // d <- c - a * b
    smull, // 32 x 32 -> 64
    umull,
    smulh,
    umulh,
    udiv,
    sdiv,
    lslv,
    lsrv,
    asrv,
    rorv,
    ubfm, // imm: immr, shift: imms
    sbfm,
    extr, // (a:b) >> imm
    clz,
    rbit,
    rev,
    csel, // cc ? a : b
    csinc, // cc ? a : b + 1
    // memory: [a + (b << shift) + imm], b as `ext` says; ty: what is there, from: the register
    // for signed loads
    ldr,
    ldrs,
    str,
    ldp, // d, c
    stp,
    stp_pre, // a += imm first
    ldp_post, // a += imm afterwards
    ldr_pre, // a += imm first; d is not a
    str_pre,
    ldr_post, // a += imm afterwards; d is not a
    str_post,
    ldar,
    stlr,
    // Of the next five, imm 1 is the relaxed form, which orders nothing else.
    ldaxr,
    stlxr, // b <- 0 when d was written
    swpal, // d <- [a] <- c
    ldaddal,
    casal, // d: expected, then what was there; c: new
    dmb, // imm 1: everything, 2: later accesses wait for earlier reads
    // control; aux: block or symbol
    b,
    bcond,
    cbz,
    cbnz,
    tbz, // bit imm
    tbnz,
    bl,
    blr,
    ret,
    /// A jump to the symbol aux, which the caller writes as it writes `bl`.
    tail,
    br,
    adr, // d <- the address of this instruction, plus imm
    brk,
    /// Nothing on processors that do not know number imm (`Hint`).
    hint,
    /// d <- the address of symbol aux, plus imm. The caller of this library writes it.
    sym,
    // vector registers; ty is the shape
    fmov,
    fmov_imm, // imm: the 8-bit form
    fmov_to, // general -> vector
    fmov_from,
    fadd,
    fsub,
    fmul,
    fdiv,
    fneg,
    fabs,
    fsqrt,
    frint, // imm: 1 down, 2 up, 3 to zero
    fmadd, // d <- a * b + c; imm 1: -(a * b) + c, 2: a * b - c, 3: -(a * b) - c
    fmla, // d <- d + a * b; imm 1: d - a * b
    fcmp,
    fcmp_zero,
    fcsel,
    fcmgt,
    bsl, // d <- d ? a : b
    scvtf, // from: general type
    fcvtzs, // from: float type
    fcvt, // from: float type
    vadd,
    vsub,
    vmul,
    vand,
    vorr,
    veor,
    vshl,
    vshr,
    vsar,
    vushll, // the lower lanes twice as long, with zeros above; ty: the result's type
    vsshll, // with the sign
    vsmin,
    vsmax,
    vumin,
    vumax,
    vcmeq, // all bits of each lane where a op b, else none
    vcmgt,
    xtn, // the lower half of each lane of a; ty: a's type, whose upper half of d becomes 0
    vaddp, // the sums of the pairs of lanes of a, then those of b
    shrn4, // 8 bytes: bits 4 to 11 of each lane of 16 bits of a
    fcmeq,
    fcmge,
    dup, // from a general register
    dup_lane, // lane imm of a, everywhere
    lane, // lane imm of a, alone
    umov, // lane imm of a to a general register
    zero,
    cnt, // bits set in each of 8 bytes
    addv, // the sum of 8 bytes
    machine, // imm: an index of arm64_vector.sig, shift: its number, a, b, c: its operands
};

pub const Cond = enum(u4) { eq, ne, cs, cc, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al, nv };
pub const Shift = enum(u2) { lsl, lsr, asr, ror };
/// Of an index: all 64 bits, or the lower 32 without or with their sign.
pub const Ext = enum { none, uxtw, sxtw };

pub const M = struct {
    op: Op,
    ty: Ty = .i64,
    from: Ty = .void,
    cc: Cond = .al,
    sh: Shift = .lsl,
    shift: u8 = 0,
    ext: Ext = .none,
    d: u8 = zr,
    a: u8 = zr,
    b: u8 = zr,
    c: u8 = zr,
    imm: i64 = 0,
    aux: u32 = none,
    loc: u32 = 0,
    /// Must stay exactly one access.
    fixed: bool = false,
};

pub fn invert(c: Cond) Cond {
    return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
}
pub fn cond(cc: ir.Cc, float: bool) Cond {
    // Unordered floats set carry and overflow: `lt` and `le` are "not (greater or equal)" then.
    return switch (cc) {
        .eq => .eq,
        .ne => .ne,
        .slt => .lt,
        .sle => .le,
        .sgt => .gt,
        .sge => .ge,
        .ult => if (float) .lt else .cc,
        .ule => if (float) .le else .ls,
        .ugt => if (float) .gt else .hi,
        .uge => if (float) .ge else .cs,
    };
}

pub const Mask = struct { n: u1, immr: u6, imms: u6 };
/// The constant as `and`, `orr` and `eor` can hold it.
pub fn bitmask(x0: i64, wide: bool) ?Mask {
    var x: u64 = @bitCast(x0);
    if (!wide) {
        x &= 0xffff_ffff;
        x |= x << 32;
    }
    if (x == 0 or x == ~@as(u64, 0)) return null;
    // The shortest repeating element.
    var size: u7 = 64;
    while (size > 2) {
        const h: u6 = @intCast(size / 2);
        const m = (@as(u64, 1) << h) - 1;
        if ((x & m) != ((x >> h) & m)) break;
        size = h;
    }
    const m: u64 = if (size == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(size)) - 1;
    const e = x & m;
    const ones: u32 = @popCount(e);
    // Rotate until it is 0..01..1.
    const want: u64 = (@as(u64, 1) << @intCast(ones)) - 1;
    for (0..size) |r| {
        const y = if (r == 0) want else ((want >> @intCast(r)) | (want << @intCast(size - r))) & m;
        if (y == e) return .{
            .n = @intFromBool(size == 64),
            .immr = @intCast(r),
            .imms = @truncate((~(@as(u32, size) * 2 - 1) & 0x3f) | (ones - 1)),
        };
    }
    return null;
}
/// The value `m` stands for.
pub fn unmask(m: Mask) u64 {
    const len: u32 = 31 - @clz((@as(u32, m.n) << 6) | (~@as(u32, m.imms) & 0x3f));
    const size: u7 = @intCast(@as(u32, 1) << @intCast(len));
    const ones: u6 = @intCast((m.imms & (size - 1)) + 1);
    const r: u6 = @intCast(m.immr & (size - 1));
    const all: u64 = if (size == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(size)) - 1;
    const w = (@as(u64, 1) << ones) - 1;
    var x = if (r == 0) w else ((w >> r) | (w << @intCast(size - r))) & all;
    var k = size;
    while (k < 64) : (k *= 2) x |= x << @intCast(k);
    return x;
}
/// The float as `fmov` can hold it.
pub fn floatImm(bits: u64, ty: Ty) ?u8 {
    const exp: u32 = if (ty == .f64) 11 else 8;
    const frac: u6 = if (ty == .f64) 52 else 23;
    const low = bits & ((@as(u64, 1) << frac) - 1);
    if (low & ((@as(u64, 1) << (frac - 4)) - 1) != 0) return null;
    const e = (bits >> frac) & ((@as(u64, 1) << @intCast(exp)) - 1);
    const mid = (e >> 2) & ((@as(u64, 1) << @intCast(exp - 3)) - 1);
    const top = e >> @intCast(exp - 1);
    const all = (@as(u64, 1) << @intCast(exp - 3)) - 1;
    if (!((top == 0 and mid == all) or (top == 1 and mid == 0))) return null;
    const sign = (bits >> @intCast(if (ty == .f64) @as(u32, 63) else 31)) & 1;
    return @intCast((sign << 7) | ((top ^ 1) << 6) | ((e & 3) << 4) | (low >> (frac - 4)));
}
/// `ldr` and `str` with this offset.
pub fn offsetFits(x: i64, size: u32) bool {
    return (x >= -256 and x < 256) or (x >= 0 and @rem(x, size) == 0 and @divExact(x, size) < 4096);
}
/// `add` and `sub` with this constant.
pub fn addFits(x: i64) bool {
    const y = @abs(x);
    return y < 4096 or (y & 0xfff == 0 and y < 1 << 24);
}

fn field(x: u32, at: u5) u32 {
    return x << at;
}
fn signed(x: i64, bits: u6) error{Unsupported}!u32 {
    const lim = @as(i64, 1) << (bits - 1);
    if (x < -lim or x >= lim) return error.Unsupported;
    return @truncate(@as(u64, @bitCast(x)) & ((@as(u64, 1) << bits) - 1));
}

/// The machine word. `to`: for jumps, how many instructions ahead the target is.
pub fn encode(m: M, to: i64) error{Unsupported}!u32 {
    const d: u32 = m.d & 31;
    const a = field(m.a & 31, 5);
    const b = field(m.b & 31, 16);
    const c = field(m.c & 31, 10);
    const dab = d | a | b;
    const x = m.ty == .i64;
    const sf: u32 = if (x) 1 << 31 else 0;
    const cc = field(@backingInt(m.cc), 12);
    const sh = field(@backingInt(m.sh), 22) | field(m.shift, 10);
    const ext: u32 = switch (m.ext) {
        .none => 0x6000,
        .uxtw => 0x4000,
        .sxtw => 0xc000,
    };
    const dbl: u32 = if (m.ty.elem() == .f64) 1 << 22 else 0;
    const imm: u32 = @truncate(@as(u64, @bitCast(m.imm)));
    const v = m.ty.isVec();
    const lg: u32 = if (m.ty == .void) 0 else @ctz(m.ty.elem().size());
    return switch (m.op) {
        .movz, .movn, .movk => sf | @as(u32, switch (m.op) {
            .movz => 0x52800000,
            .movn => 0x12800000,
            else => 0x72800000,
        }) | field(m.shift / 16, 21) | field(imm & 0xffff, 5) | d,
        .add_imm, .sub_imm, .cmp_imm, .cmn_imm => blk: {
            if (m.imm < 0 or m.imm > 0xfff) return error.Unsupported;
            break :blk sf | @as(u32, switch (m.op) {
                .add_imm => 0x11000000,
                .sub_imm => 0x51000000,
                .cmp_imm => 0x71000000,
                else => 0x31000000,
            }) | field(m.shift / 12, 22) | field(imm, 10) | a | d;
        },
        .and_imm, .orr_imm, .eor_imm, .tst_imm => blk: {
            const k = bitmask(m.imm, x) orelse return error.Unsupported;
            break :blk sf | @as(u32, switch (m.op) {
                .and_imm => 0x12000000,
                .orr_imm => 0x32000000,
                .eor_imm => 0x52000000,
                else => 0x72000000,
            }) | field(k.n, 22) | field(k.immr, 16) | field(k.imms, 10) | a | d;
        },
        .add => sf | 0x0b000000 | sh | dab,
        .sub => sf | 0x4b000000 | sh | dab,
        .cmp => sf | 0x6b000000 | sh | dab,
        .@"and" => sf | 0x0a000000 | sh | dab,
        .orr => sf | 0x2a000000 | sh | dab,
        .orn => sf | 0x2a200000 | sh | dab,
        .eor => sf | 0x4a000000 | sh | dab,
        .tst => sf | 0x6a000000 | sh | dab,
        .add_ext => if (m.shift > 4) return error.Unsupported else 0x8b200000 | ext | field(m.shift, 10) | dab,
        .madd => sf | 0x1b000000 | c | dab,
        .msub => sf | 0x1b008000 | c | dab,
        .smull => 0x9b207c00 | dab,
        .umull => 0x9ba07c00 | dab,
        .smulh => 0x9b407c00 | dab,
        .umulh => 0x9bc07c00 | dab,
        .udiv => sf | 0x1ac00800 | dab,
        .sdiv => sf | 0x1ac00c00 | dab,
        .lslv => sf | 0x1ac02000 | dab,
        .lsrv => sf | 0x1ac02400 | dab,
        .asrv => sf | 0x1ac02800 | dab,
        .rorv => sf | 0x1ac02c00 | dab,
        .ubfm, .sbfm => @as(u32, if (m.op == .ubfm) 0x53000000 else 0x13000000) | (if (x) sf | (1 << 22) else 0) | field(imm, 16) | field(m.shift, 10) | a | d,
        .extr => 0x13800000 | (if (x) sf | (1 << 22) else 0) | field(imm, 10) | dab,
        .clz => sf | 0x5ac01000 | a | d,
        .rbit => sf | 0x5ac00000 | a | d,
        .rev => (if (x) @as(u32, 0xdac00c00) else 0x5ac00800) | a | d,
        .csel => sf | 0x1a800000 | cc | dab,
        .csinc => sf | 0x1a800400 | cc | dab,
        .ldr, .ldrs, .str, .ldr_pre, .str_pre, .ldr_post, .str_post => blk: {
            const fp = m.ty.isSse();
            const size = m.ty.size();
            const l2: u32 = @ctz(size);
            const save = m.op == .str or m.op == .str_pre or m.op == .str_post;
            const opc: u32 = if (size == 16) (if (save) 2 else 3) else if (save) 0 else if (m.op != .ldrs) 1 else if (m.from == .i64) 2 else 3;
            const top = field(l2 & 3, 30) | (if (fp) @as(u32, 1 << 26) else 0) | field(opc, 22) | a | d;
            switch (m.op) {
                .ldr, .ldrs, .str => {},
                else => |op| {
                    if (m.d == m.a) return error.Unsupported;
                    const pre = op == .ldr_pre or op == .str_pre;
                    break :blk top | @as(u32, if (pre) 0x38000c00 else 0x38000400) | field(try signed(m.imm, 9), 12);
                },
            }
            if (m.b != zr) {
                if (m.imm != 0 or (m.shift != 0 and m.shift != l2)) return error.Unsupported;
                break :blk top | 0x38200800 | ext | (if (m.shift != 0) @as(u32, 1 << 12) else 0) | b;
            }
            if (m.imm >= 0 and @rem(m.imm, size) == 0 and @divExact(m.imm, size) < 4096) break :blk top | 0x39000000 | field(imm / size, 10);
            break :blk top | 0x38000000 | field(try signed(m.imm, 9), 12);
        },
        .ldp, .stp, .stp_pre, .ldp_post => blk: {
            const fp = m.ty.isSse();
            const size = m.ty.size();
            if (size < 4 or @rem(m.imm, size) != 0) return error.Unsupported;
            const opc: u32 = if (fp) @ctz(size / 4) else if (size == 8) 2 else 0;
            const way: u32 = switch (m.op) {
                .stp_pre => 3,
                .ldp_post => 1,
                else => 2,
            };
            const load: u32 = if (m.op == .ldp or m.op == .ldp_post) 1 << 22 else 0;
            break :blk field(opc, 30) | 0x28000000 | (if (fp) @as(u32, 1 << 26) else 0) | field(way, 23) | load | field(try signed(@divExact(m.imm, size), 7), 15) | c | a | d;
        },
        .ldar => field(lg, 30) | 0x08dffc00 | a | d,
        .stlr => field(lg, 30) | 0x089ffc00 | a | d,
        .ldaxr => field(lg, 30) | (if (m.imm == 1) @as(u32, 0x085f7c00) else 0x085ffc00) | a | d,
        .stlxr => field(lg, 30) | (if (m.imm == 1) @as(u32, 0x08007c00) else 0x0800fc00) | dab,
        .swpal => field(lg, 30) | (if (m.imm == 1) @as(u32, 0x38208000) else 0x38e08000) | field(m.c & 31, 16) | a | d,
        .ldaddal => field(lg, 30) | (if (m.imm == 1) @as(u32, 0x38200000) else 0x38e00000) | field(m.c & 31, 16) | a | d,
        .casal => field(lg, 30) | (if (m.imm == 1) @as(u32, 0x08a07c00) else 0x08e0fc00) | field(d, 16) | a | (m.c & 31),
        .dmb => if (m.imm == 1) 0xd5033bbf else 0xd50339bf,
        .b => 0x14000000 | try signed(to, 26),
        .bcond => 0x54000000 | field(try signed(to, 19), 5) | @backingInt(m.cc),
        .cbz => sf | 0x34000000 | field(try signed(to, 19), 5) | field(m.a & 31, 0),
        .cbnz => sf | 0x35000000 | field(try signed(to, 19), 5) | field(m.a & 31, 0),
        .tbz, .tbnz => @as(u32, if (m.op == .tbz) 0x36000000 else 0x37000000) | field(imm >> 5, 31) | field(imm & 31, 19) | field(try signed(to, 14), 5) | (m.a & 31),
        .bl => 0x94000000,
        .tail => 0x14000000,
        .br => 0xd61f0000 | a,
        .adr => blk: {
            const far = try signed(m.imm, 21);
            break :blk 0x10000000 | field(far & 3, 29) | field(far >> 2, 5) | d;
        },
        .blr => 0xd63f0000 | a,
        .ret => 0xd65f03c0,
        .brk => 0xd4200000 | field(imm & 0xffff, 5),
        .hint => 0xd503201f | field(imm & 0x7f, 5),
        .sym => error.Unsupported,
        .fmov => if (v) 0x4ea01c00 | a | field(m.a & 31, 16) | d else 0x1e204000 | dbl | a | d,
        .fmov_imm => 0x1e201000 | dbl | field(imm & 0xff, 13) | d,
        .fmov_to => (if (x) @as(u32, 0x9e670000) else 0x1e270000) | a | d,
        .fmov_from => (if (x) @as(u32, 0x9e660000) else 0x1e260000) | a | d,
        .fadd => (if (v) @as(u32, 0x4e20d400) else 0x1e202800) | dbl | dab,
        .fsub => (if (v) @as(u32, 0x4ea0d400) else 0x1e203800) | dbl | dab,
        .fmul => (if (v) @as(u32, 0x6e20dc00) else 0x1e200800) | dbl | dab,
        .fdiv => (if (v) @as(u32, 0x6e20fc00) else 0x1e201800) | dbl | dab,
        .fneg => (if (v) @as(u32, 0x6ea0f800) else 0x1e214000) | dbl | a | d,
        .fabs => (if (v) @as(u32, 0x4ea0f800) else 0x1e20c000) | dbl | a | d,
        .fsqrt => (if (v) @as(u32, 0x6ea1f800) else 0x1e21c000) | dbl | a | d,
        .frint => switch (m.imm) {
            1 => @as(u32, if (v) 0x4e219800 else 0x1e254000),
            2 => @as(u32, if (v) 0x4ea18800 else 0x1e24c000),
            3 => @as(u32, if (v) 0x4ea19800 else 0x1e25c000),
            else => return error.Unsupported,
        } | dbl | a | d,
        .fmadd => @as(u32, switch (m.imm) {
            0 => 0x1f000000,
            1 => 0x1f008000,
            2 => 0x1f208000,
            3 => 0x1f200000,
            else => return error.Unsupported,
        }) | dbl | c | dab,
        .fmla => @as(u32, if (m.imm != 0) 0x4ea0cc00 else 0x4e20cc00) | dbl | dab,
        .fcmp => 0x1e202000 | dbl | a | b,
        .fcmp_zero => 0x1e202008 | dbl | a,
        .fcsel => 0x1e200c00 | dbl | cc | dab,
        .fcmgt => 0x6ea0e400 | dbl | dab,
        .bsl => 0x6e601c00 | dab,
        .scvtf => (if (m.from == .i64) @as(u32, 1 << 31) else 0) | 0x1e220000 | dbl | a | d,
        .fcvtzs => sf | 0x1e380000 | (if (m.from == .f64) @as(u32, 1 << 22) else 0) | a | d,
        // An f16 is an integer elsewhere: `.i16`.
        .fcvt => @as(u32, if (m.from == .i16)
            if (m.ty == .f64) 0x1ee2c000 else 0x1ee24000
        else if (m.ty == .i16)
            if (m.from == .f64) 0x1e63c000 else 0x1e23c000
        else if (m.ty == .f64) 0x1e22c000 else 0x1e624000) | a | d,
        .vadd => 0x4e208400 | field(lg, 22) | dab,
        .vsub => 0x6e208400 | field(lg, 22) | dab,
        .vmul => if (lg == 3) error.Unsupported else 0x4e209c00 | field(lg, 22) | dab,
        .vand => 0x4e201c00 | dab,
        .vorr => 0x4ea01c00 | dab,
        .veor => 0x6e201c00 | dab,
        .vsmin, .vsmax, .vumin, .vumax => if (lg == 3) error.Unsupported else @as(u32, switch (m.op) {
            .vsmin => 0x4e206c00,
            .vsmax => 0x4e206400,
            .vumin => 0x6e206c00,
            else => 0x6e206400,
        }) | field(lg, 22) | dab,
        .vushll, .vsshll => if (lg == 0) error.Unsupported else @as(u32, if (m.op == .vushll) 0x2f00a400 else 0x0f00a400) | (@as(u32, 1) << @intCast(18 + lg)) | a | d,
        .vcmeq => 0x6e208c00 | field(lg, 22) | dab,
        .vcmgt => 0x4e203400 | field(lg, 22) | dab,
        .xtn => if (lg == 0 or m.ty.size() != 16) error.Unsupported else 0x0e212800 | field(lg - 1, 22) | a | d,
        .vaddp => 0x4e20bc00 | field(lg, 22) | dab,
        .shrn4 => 0x0f0c8400 | a | d,
        .fcmeq => 0x4e20e400 | dbl | dab,
        .fcmge => 0x6e20e400 | dbl | dab,
        .vshl => 0x4f005400 | field(m.ty.elem().bits() + imm, 16) | a | d,
        .vshr => 0x6f000400 | field(2 * m.ty.elem().bits() - imm, 16) | a | d,
        .vsar => 0x4f000400 | field(2 * m.ty.elem().bits() - imm, 16) | a | d,
        .dup => 0x4e000c00 | field(@as(u32, 1) << @intCast(lg), 16) | a | d,
        .dup_lane, .lane, .umov => blk: {
            const at = field(((imm << 1) | 1) << @intCast(lg), 16);
            break :blk (if (m.op == .dup_lane) @as(u32, 0x4e000400) else if (m.op == .lane) @as(u32, 0x5e000400) else if (lg == 3) @as(u32, 0x4e003c00) else 0x0e003c00) | at | a | d;
        },
        .zero => 0x6f00e400 | d,
        .cnt => 0x0e205800 | a | d,
        .addv => 0x0e31b800 | a | d,
        .machine => vector.encode(m.imm, d, m.a & 31, m.b & 31, m.c & 31, m.shift),
    };
}

test "constants in instructions" {
    // Every pattern the machine knows comes back as itself, and nothing else is taken.
    var n: u32 = 0;
    for (1..7) |lg| for (1..@as(usize, 1) << @intCast(lg)) |ones| for (0..@as(usize, 1) << @intCast(lg)) |r| {
        const size = @as(u32, 1) << @intCast(lg);
        const m: Mask = .{ .n = @intFromBool(size == 64), .immr = @intCast(r), .imms = @truncate((~(size * 2 - 1) & 0x3f) | @as(u32, @intCast(ones - 1))) };
        const x = unmask(m);
        const back = bitmask(@bitCast(x), true).?;
        try std.testing.expectEqual(x, unmask(back));
        n += 1;
    };
    try std.testing.expectEqual(5334, n);
    for ([_]i64{ 0, -1, 5, 0x1234, 0xf1 }) |x| try std.testing.expect(bitmask(x, true) == null);
    try std.testing.expect(bitmask(0xffff_ffff, false) == null);
    try std.testing.expectEqual(0x70, floatImm(@as(u32, @bitCast(@as(f32, 1.0))), .f32).?);
    try std.testing.expectEqual(0x00, floatImm(@bitCast(@as(f64, 2.0)), .f64).?);
    try std.testing.expectEqual(0xe0, floatImm(@bitCast(@as(f64, -0.5)), .f64).?);
    try std.testing.expect(floatImm(@bitCast(@as(f64, 0.1)), .f64) == null);
    try std.testing.expect(floatImm(0, .f64) == null);
}
test "words" {
    const t = [_]struct { M, u32 }{
        .{ .{ .op = .add_imm, .d = sp, .a = sp, .imm = 16 }, 0x910043ff },
        .{ .{ .op = .stp_pre, .d = 29, .c = 30, .a = sp, .imm = -16 }, 0xa9bf7bfd },
        .{ .{ .op = .ldp_post, .d = 29, .c = 30, .a = sp, .imm = 16 }, 0xa8c17bfd },
        .{ .{ .op = .ldr, .ty = .i32, .d = 0, .a = 1, .imm = 4 }, 0xb9400420 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .b = 2, .shift = 3 }, 0xf8627820 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .b = 2, .shift = 3, .ext = .uxtw }, 0xf8625820 },
        .{ .{ .op = .str, .ty = .i32, .d = 0, .a = 1, .b = 2, .ext = .sxtw }, 0xb822c820 },
        .{ .{ .op = .add_ext, .d = 0, .a = 1, .b = 2, .shift = 3, .ext = .uxtw }, 0x8b224c20 },
        .{ .{ .op = .ldr_post, .d = 0, .a = 1, .imm = 8 }, 0xf8408420 },
        .{ .{ .op = .str_pre, .ty = .i32, .d = 0, .a = 1, .imm = -4 }, 0xb81fcc20 },
        .{ .{ .op = .madd, .ty = .i32, .d = 0, .a = 0, .b = 1 }, 0x1b017c00 },
        .{ .{ .op = .and_imm, .ty = .i32, .d = 0, .a = 0, .imm = 0xff }, 0x12001c00 },
        .{ .{ .op = .ret }, 0xd65f03c0 },
        .{ .{ .op = .vsmax, .ty = .v4i32, .d = 32, .a = 33, .b = 34 }, 0x4ea26420 },
        .{ .{ .op = .vumin, .ty = .v16i8, .d = 32, .a = 33, .b = 34 }, 0x6e226c20 },
        .{ .{ .op = .vushll, .ty = .v8i16, .d = 32, .a = 33 }, 0x2f08a420 },
        .{ .{ .op = .vsshll, .ty = .v2i64, .d = 32, .a = 33 }, 0x0f20a420 },
        .{ .{ .op = .vcmeq, .ty = .v2i64, .d = 32, .a = 33, .b = 34 }, 0x6ee28c20 },
        .{ .{ .op = .vcmgt, .ty = .v8i16, .d = 32, .a = 33, .b = 34 }, 0x4e623420 },
        .{ .{ .op = .xtn, .ty = .v8i16, .d = 32, .a = 33 }, 0x0e212820 },
        .{ .{ .op = .xtn, .ty = .v2i64, .d = 32, .a = 33 }, 0x0ea12820 },
        .{ .{ .op = .vaddp, .ty = .v16i8, .d = 32, .a = 33, .b = 34 }, 0x4e22bc20 },
        .{ .{ .op = .shrn4, .ty = .v8i16, .d = 32, .a = 33 }, 0x0f0c8420 },
        .{ .{ .op = .fcmeq, .ty = .v4f32, .d = 32, .a = 33, .b = 34 }, 0x4e22e420 },
        .{ .{ .op = .fcmge, .ty = .v2f64, .d = 32, .a = 33, .b = 34 }, 0x6e62e420 },
        .{ .{ .op = .br, .a = 16 }, 0xd61f0200 },
        .{ .{ .op = .tail }, 0x14000000 },
        .{ .{ .op = .hint, .imm = Hint.bti_c }, 0xd503245f },
        .{ .{ .op = .hint, .imm = Hint.bti_j }, 0xd503249f },
        .{ .{ .op = .hint, .imm = Hint.paciasp }, 0xd503233f },
        .{ .{ .op = .hint, .imm = Hint.pacibsp }, 0xd503237f },
        .{ .{ .op = .hint, .imm = Hint.autiasp }, 0xd50323bf },
        .{ .{ .op = .hint, .imm = Hint.autibsp }, 0xd50323ff },
        .{ .{ .op = .adr, .d = 16, .imm = 12 }, 0x10000070 },
    };
    for (t) |x| try std.testing.expectEqual(x[1], try encode(x[0], 0));
}
