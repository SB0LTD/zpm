//! ARM with registers of 32 bits: its instructions, what their constants can hold, and their
//! bytes, in the ARM encoding (A32) and in Thumb-2 (T32). Little-endian.
//!
//! Registers: 0-15 general (r11 or r7 frame, r12 scratch, r13 stack, r14 return address, r15
//! the program itself), 32-47 the floating-point registers d0-d15. A 32-bit float lives in the
//! lower half of one, so `s2n` and `dn` have the same number here. With NEON (Advanced SIMD)
//! 48-55 are q8-q15, which are d16-d31 and belong to vectors of 16 bytes alone.

const std = @import("std");
const ir = @import("ir.sig");
const floatImm64 = @import("arm64_asm.sig").floatImm;
const vectors = @import("arm32_vector.sig");
const Error = ir.Error;
const Ty = ir.Ty;
const none = ir.none;

pub const sp = 13;
pub const lr = 14;
pub const pc = 15;
pub const vec = 32;
/// The first register for vectors.
pub const quad = vec + 16;
/// No register: the operand is `imm`, or there is none.
pub const no: u8 = 0xff;

/// Which of the two instruction sets, and what every one of its processors has.
pub const Isa = struct {
    thumb: bool = false,
    /// Only what ARMv6-M has (Cortex-M0, M0+ and M1): instructions of 16 bits, and a few others.
    /// Wants `thumb`.
    thumb1: bool = false,
    /// With `thumb1`: also what ARMv8-M baseline has added (Cortex-M23).
    base8: bool = false,
};

pub const Op = enum(u8) {
    // d <- a op b, where b may be shifted by a constant, or be `imm`
    @"and",
    eor,
    sub,
    rsb, // b - a
    add,
    adc,
    sbc,
    tst,
    teq,
    cmp,
    cmn,
    orr,
    mov,
    bic,
    mvn,
    orn, // Thumb only
    addw, // Thumb only: imm -4095..4095, never sets flags
    movw,
    movt,
    shift, // d <- a sh b
    mul,
    mla, // a * b + c
    mls, // c - a * b
    umull, // d, c <- a * b, lower and upper half
    smull,
    udiv,
    sdiv,
    clz,
    rbit,
    rev,
    sxtb,
    sxth,
    uxtb,
    uxth,
    // memory at a + imm, or a + (b << shift); ty: what is there
    ldr,
    ldrs, // with its sign
    str,
    push, // imm: the set of registers
    pop,
    vpush, // imm registers from d on
    vpop,
    ldrex, // ty; at a
    strex, // b <- 0 if d went to [a]
    dmb,
    mcr_dmb, // the same before ARMv7: a is 0
    mrc_tp, // the thread pointer
    b,
    bl, // aux: symbol
    tail, // jump to symbol aux
    blx,
    bx,
    udf,
    sym, // the address of symbol aux + imm
    tpoff, // the offset of thread-local aux + imm from the thread pointer
    lit, // d <- imm, which stands behind the code; Thumb-1
    // floats; ty: f32 or f64, or (NEON) a vector type for vadd, vsub, vmul, vfma, vneg and vabs,
    // of integers as well for the first three
    vadd,
    vsub,
    vmul,
    vdiv,
    vfma, // d + a * b
    vneg,
    vabs,
    vsqrt,
    vmov,
    vmov_imm, // imm: the 8 bits
    vcmp,
    vcmp_zero,
    vmrs, // the comparison's flags
    vrint, // imm: 1 down, 2 up, 3 to zero
    vcvt_from_int, // a: a 32-bit integer in a float register
    vcvt_to_int, // from: float type
    vcvt, // from: the other float type
    vmov_to, // from a general register
    vmov_from,
    vmov2_to, // d <- a, b
    vmov2_from, // d, c <- a
    /// Half of a register to half of another: imm bit 0 the upper one of d, bit 1 of a.
    vhalf,
    // NEON; ty: the vector type. Memory is ldr and str, at a and nothing added.
    vand,
    vorr,
    veor,
    vbsl, // d <- a where d is set, else b
    vshl, // by imm
    vshr,
    vsar,
    vsmin,
    vsmax,
    vumin,
    vumax,
    vceq, // all bits of each lane where it holds
    vcgt, // signed
    vcge,
    vzero,
    vdup, // each lane of d <- a, a general register
    /// Each lane of d, a vector or a float register, <- the 32-bit lane imm of a, either as well.
    vdup_lane,
    vget, // general d <- lane imm of a; from: its vector type
    /// 8 bytes of a register to 8 bytes of another, of either file: imm bit 0 the upper ones of d,
    /// bit 1 of a.
    vword,
    /// imm: an index of arm32_vector.sig, shift: its number, a, b, c: its operands
    machine,
};

pub const Cond = enum(u4) { eq, ne, cs, cc, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al };
pub const Shift = enum(u2) { lsl, lsr, asr, ror };

pub const M = struct {
    op: Op,
    ty: Ty = .i32,
    from: Ty = .void,
    /// Does nothing unless this holds.
    cc: Cond = .al,
    /// Sets the flags.
    s: bool = false,
    sh: Shift = .lsl,
    shift: u8 = 0,
    d: u8 = no,
    a: u8 = no,
    b: u8 = no,
    c: u8 = no,
    imm: i64 = 0,
    /// b: a block, or none: then imm counts instructions from here.
    aux: u32 = none,
    loc: u32 = 0,
};

pub fn invert(c: Cond) Cond {
    return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
}
pub fn cond(cc: ir.Cc, ordered: bool) Cond {
    // Unordered floats set carry and overflow: `lt` and `le` are "not (greater or equal)" then.
    return switch (cc) {
        .eq => .eq,
        .ne => .ne,
        .slt => .lt,
        .sle => .le,
        .sgt => .gt,
        .sge => .ge,
        .ult => if (ordered) .lt else .cc,
        .ule => if (ordered) .le else .ls,
        .ugt => if (ordered) .gt else .hi,
        .uge => if (ordered) .ge else .cs,
    };
}

/// The constant as an operand holds it, its 12 bits; null: it cannot.
pub fn operand(x0: i64, thumb: bool) ?u32 {
    const x: u32 = @truncate(@as(u64, @bitCast(x0)));
    if (x < 256) return x;
    if (thumb) {
        const lo = x & 0xff;
        const hi = (x >> 8) & 0xff;
        if (x == lo | (lo << 16)) return 0x100 | lo;
        if (x == (hi << 8) | (hi << 24)) return 0x200 | hi;
        if (x == lo *% 0x0101_0101) return 0x300 | lo;
        // 1bcdefgh, turned right by 8 to 31.
        const z: u5 = @intCast(@clz(x));
        if (z > 23) return null;
        const at: u5 = 24 - z;
        if (x & ((@as(u32, 1) << at) - 1) != 0) return null;
        const turn: u32 = 8 + @as(u32, z);
        return (turn << 7) | ((x >> at) & 0x7f);
    }
    for (1..16) |k| {
        const y = std.math.rotl(u32, x, 2 * k);
        if (y < 256) return (@as(u32, @intCast(k)) << 8) | y;
    }
    return null;
}
pub fn fits(x: i64, thumb: bool) bool {
    return operand(x, thumb) != null;
}
/// The same number with the other sign fits.
pub fn negFits(x: i64, thumb: bool) bool {
    return fits(-%x, thumb);
}
/// What `operand`'s 12 bits stand for.
pub fn value(bits: u32, thumb: bool) u32 {
    const y = bits & 0xff;
    if (!thumb) return std.math.rotr(u32, y, 2 * ((bits >> 8) & 15));
    return switch (bits >> 8) {
        0 => y,
        1 => y | (y << 16),
        2 => (y << 8) | (y << 24),
        3 => y *% 0x0101_0101,
        else => std.math.rotr(u32, 0x80 | (bits & 0x7f), (bits >> 7) & 31),
    };
}
/// An addition's constant.
pub fn addFits(x: i64, thumb: bool) bool {
    return fits(x, thumb) or negFits(x, thumb) or (thumb and x > -4096 and x < 4096);
}
/// The distance a load or store of `ty` can hold.
pub fn offsetFits(x: i64, ty: Ty, signed: bool, thumb: bool) bool {
    if (ty.isVec()) return x == 0;
    if (ty.isSse()) return x >= -1020 and x <= 1020 and x & 3 == 0;
    if (thumb) return x > -256 and x < 4096;
    if (ty == .i16 or (ty == .i8 and signed)) return x > -256 and x < 256;
    return x > -4096 and x < 4096;
}
/// Whether [base + (index << scale)] is an address for `ty`.
pub fn indexFits(scale: u8, ty: Ty, signed: bool, thumb: bool) bool {
    if (ty.isSse()) return false;
    if (thumb) return scale <= 3;
    if (ty == .i16 or (ty == .i8 and signed)) return scale == 0;
    return scale <= 31;
}
/// The float as a `vmov` can hold it (VFPv3).
pub fn floatImm(bits: u64, ty: Ty) ?u8 {
    return floatImm64(bits, ty);
}

/// The bytes of one instruction; a conditional one in Thumb has an IT in front.
pub const Code = struct {
    n: u8 = 0,
    b: [6]u8 = @splat(0),

    fn half(c: *Code, x: u32) void {
        c.b[c.n] = @truncate(x);
        c.b[c.n + 1] = @truncate(x >> 8);
        c.n += 2;
    }
};

fn reg(g: u8) Error!u32 {
    return if (g < 16) g else error.Unsupported;
}
/// The number in a float register's field.
fn fl(g: u8) Error!u32 {
    return if (g >= vec and g < vec + 16) g - vec else error.Unsupported;
}
/// The number, of 32, of the lower or upper d register of `g`.
fn dreg(g: u8, upper: bool) Error!u32 {
    if (g >= quad and g < quad + 8) return 16 + 2 * @as(u32, g - quad) + @intFromBool(upper);
    return if (upper) error.Unsupported else fl(g);
}
/// It in the three fields for registers.
fn atD(n: u32) u32 {
    return ((n & 15) << 12) | ((n >> 4) << 22);
}
fn atN(n: u32) u32 {
    return ((n & 15) << 16) | ((n >> 4) << 7);
}
fn atM(n: u32) u32 {
    return (n & 15) | ((n >> 4) << 5);
}
fn quadOf(g: u8) Error!u32 {
    return if (g < quad) error.Unsupported else dreg(g, false);
}
fn pick(comptime T: type, x: ?T) Error!T {
    return x orelse error.Unsupported;
}

/// `to`: for `b`, the distance in bytes from this instruction's first byte.
pub fn encode(m: M, to: i64, isa: Isa) Error!Code {
    var c: Code = .{};
    if (isa.thumb1) {
        if (m.cc != .al and m.op != .b) return error.Unsupported;
        const x: u32 = switch (m.op) {
            .bl, .dmb => try thumb32(m, to),
            .udiv, .sdiv, .ldrex, .strex => if (isa.base8) try thumb32(m, to) else return error.Unsupported,
            else => {
                c.half(try thumb16(m, to));
                return c;
            },
        };
        c.half(x >> 16);
        c.half(x & 0xffff);
        return c;
    }
    if (isa.thumb) {
        const branch = m.op == .b;
        if (m.cc != .al and !branch) c.half(0xbf08 | (@as(u32, @backingInt(m.cc)) << 4));
        if (!branch) if (try narrow(m)) |x| {
            c.half(x);
            return c;
        };
        const x = try thumb32(m, to);
        c.half(x >> 16);
        c.half(x & 0xffff);
        return c;
    }
    const x = try arm(m, to);
    c.half(x & 0xffff);
    c.half(x >> 16);
    return c;
}

/// Vectors, as the ARM encoding has them; null: not one of these.
fn neon(m: M) Error!?u32 {
    const all = 1 << 6; // 16 bytes, not 8
    const x: u32 = switch (m.op) {
        .vadd, .vsub, .vmul, .vfma, .vneg, .vabs, .ldr, .str => if (m.ty.isVec()) try vector(m) else return null,
        .vand, .vorr, .veor, .vbsl, .vshl, .vshr, .vsar, .vsmin, .vsmax, .vumin, .vumax, .vceq, .vcgt, .vcge => try vector(m),
        .vzero => 0xf2800010 | all | atD(try quadOf(m.d)),
        .machine => try vectors.encode(m.imm, m.d, m.a, m.b, m.c, m.shift),
        .vdup_lane => blk: {
            const q: u32 = if (m.d >= quad) all else 0;
            const lane: u32 = @intCast(m.imm & 3);
            break :blk 0xf3b40c00 | q | ((lane & 1) << 19) | atD(try dreg(m.d, false)) | atM(try dreg(m.a, lane >= 2));
        },
        .vword => blk: {
            const a = try dreg(m.a, m.imm & 2 != 0);
            break :blk 0xf2200110 | atD(try dreg(m.d, m.imm & 1 != 0)) | atN(a) | atM(a);
        },
        else => return null,
    };
    // None of these knows a condition.
    return if (m.cc == .al) x else error.Unsupported;
}
fn vector(m: M) Error!u32 {
    if (m.ty.size() != 16) return error.Unsupported;
    const d = atD(try quadOf(m.d));
    if (m.op == .ldr or m.op == .str) {
        if (m.b != no or m.imm != 0) return error.Unsupported;
        // vld1.8, vst1.8: the bytes in their order, wherever they are.
        return @as(u32, if (m.op == .ldr) 0xf4200a0f else 0xf4000a0f) | d | (try reg(m.a) << 16);
    }
    const all = 1 << 6;
    const e = m.ty.elem();
    const real = m.ty.isFloat();
    const log: u32 = @ctz(e.size());
    const size = log << 20;
    // Bits have no type; everything else has, and f64 is none of them.
    switch (m.op) {
        .vand, .vorr, .veor, .vbsl => {
            const x: u32 = switch (m.op) {
                .vand => 0xf2000110,
                .vorr => 0xf2200110,
                .veor => 0xf3000110,
                else => 0xf3100110,
            };
            return x | all | d | atN(try quadOf(m.a)) | atM(try quadOf(m.b));
        },
        .vshl, .vshr, .vsar => {
            if (real or m.imm < 0 or m.imm >= e.bits()) return error.Unsupported;
            const left = m.op == .vshl;
            if (!left and m.imm == 0) return error.Unsupported;
            const n: u32 = @intCast(m.imm);
            // The element's size is the highest bit set.
            const field = if (left) e.bits() + n else 2 * e.bits() - n;
            const x: u32 = if (left) 0xf2800510 else if (m.op == .vshr) 0xf3800010 else 0xf2800010;
            return x | all | d | ((field & 63) << 16) | ((field >> 6) << 7) | atM(try quadOf(m.a));
        },
        .vneg, .vabs => {
            if (e != .f32) return error.Unsupported;
            return @as(u32, if (m.op == .vneg) 0xf3b90780 else 0xf3b90700) | all | d | atM(try quadOf(m.a));
        },
        else => {},
    }
    const x: u32 = if (real) switch (m.op) {
        .vadd => 0xf2000d00,
        .vsub => 0xf2200d00,
        .vmul => 0xf3000d10,
        .vfma => 0xf2000c10,
        .vceq => 0xf2000e00,
        .vcgt => 0xf3200e00,
        .vcge => 0xf3000e00,
        else => return error.Unsupported,
    } else switch (m.op) {
        .vadd => 0xf2000800 | size,
        .vsub => 0xf3000800 | size,
        .vmul => 0xf2000910 | size,
        .vceq => 0xf3000810 | size,
        .vcgt => 0xf2000300 | size,
        .vcge => 0xf2000310 | size,
        .vsmax => 0xf2000600 | size,
        .vumax => 0xf3000600 | size,
        .vsmin => 0xf2000610 | size,
        .vumin => 0xf3000610 | size,
        else => return error.Unsupported,
    };
    if (e == .f64 or (e == .i64 and m.op != .vadd and m.op != .vsub)) return error.Unsupported;
    return x | all | d | atN(try quadOf(m.a)) | atM(try quadOf(m.b));
}
/// The same instruction in Thumb.
fn neonThumb(x: u32) u32 {
    if (x >> 24 == 0xf4) return 0xf9000000 | (x & 0xffffff);
    // Moves from and to general registers, and what came later, are the same in both.
    if (x >> 25 != 0xf2 >> 1) return x;
    return 0xef000000 | (((x >> 24) & 1) << 28) | (x & 0xffffff);
}

/// The coprocessor's instructions are the same words in both; the condition is not in them.
fn float(m: M) Error!?u32 {
    const f64_: u32 = if (m.ty == .f64) 0x100 else 0;
    const three: ?u32 = switch (m.op) {
        .vadd => 0x0e300a00,
        .vsub => 0x0e300a40,
        .vmul => 0x0e200a00,
        .vdiv => 0x0e800a00,
        .vfma => 0x0ea00a00,
        else => null,
    };
    if (three) |x| return x | f64_ | (try fl(m.a) << 16) | (try fl(m.d) << 12) | try fl(m.b);
    const two: ?u32 = switch (m.op) {
        .vneg => 0x0eb10a40,
        .vabs => 0x0eb00ac0,
        .vsqrt => 0x0eb10ac0,
        .vmov => 0x0eb00a40,
        .vcvt_from_int => 0x0eb80ac0,
        else => null,
    };
    if (two) |x| return x | f64_ | (try fl(m.d) << 12) | try fl(m.a);
    const from: u32 = if (m.from == .f64) 0x100 else 0;
    return switch (m.op) {
        .vmov_imm => 0x0eb00a00 | f64_ | (try fl(m.d) << 12) | (@as(u32, @intCast(m.imm & 0xf0)) << 12) | @as(u32, @intCast(m.imm & 0xf)),
        .vcmp => 0x0eb40a40 | f64_ | (try fl(m.a) << 12) | try fl(m.b),
        .vcmp_zero => 0x0eb50a40 | f64_ | (try fl(m.a) << 12),
        .vmrs => 0x0ef1fa10,
        .vcvt_to_int => 0x0ebd0ac0 | from | (try fl(m.d) << 12) | try fl(m.a),
        .vcvt => 0x0eb70ac0 | from | (try fl(m.d) << 12) | try fl(m.a),
        .vrint => if (m.imm == 3) 0x0eb60ac0 | f64_ | (try fl(m.d) << 12) | try fl(m.a) else error.Unsupported,
        .vmov_to => 0x0e000a10 | (try fl(m.d) << 16) | (try reg(m.a) << 12),
        .vmov_from => 0x0e100a10 | (try fl(m.a) << 16) | (try reg(m.d) << 12),
        .vmov2_to => 0x0c400b10 | (try reg(m.b) << 16) | (try reg(m.a) << 12) | try fl(m.d),
        .vmov2_from => 0x0c500b10 | (try reg(m.c) << 16) | (try reg(m.d) << 12) | try fl(m.a),
        .vhalf => 0x0eb00a40 | (try fl(m.d) << 12) | try fl(m.a) | (@as(u32, @intCast(m.imm & 1)) << 22) | (@as(u32, @intCast((m.imm >> 1) & 1)) << 5),
        .vdup => blk: {
            const size: u32 = switch (m.ty) {
                .v16i8 => 1 << 22,
                .v8i16 => 1 << 5,
                .v4i32 => 0,
                else => return error.Unsupported,
            };
            break :blk 0x0ea00b10 | size | atN(try quadOf(m.d)) | (try reg(m.a) << 12);
        },
        .vget => blk: {
            if (m.imm < 0 or m.imm >= m.from.lanes() or m.from.size() != 16) return error.Unsupported;
            const half = m.from.lanes() / 2;
            const n: u32 = @intCast(m.imm);
            const k = n % half;
            // Bits 21, 6 and 5: the lane, and under it the size.
            const lane: u32 = switch (m.from) {
                .v16i8 => (1 << 23) | (1 << 22) | ((k >> 2) << 21) | ((k & 3) << 5),
                .v8i16 => (1 << 23) | ((k >> 1) << 21) | ((k & 1) << 6) | (1 << 5),
                .v4i32 => k << 21,
                else => return error.Unsupported,
            };
            break :blk 0x0e100b10 | lane | atN(try quadOf(m.a) + @intFromBool(n >= half)) | (try reg(m.d) << 12);
        },
        .vpush => 0x0d2d0b00 | (try fl(m.d) << 12) | @as(u32, @intCast(2 * m.imm)),
        .vpop => 0x0cbd0b00 | (try fl(m.d) << 12) | @as(u32, @intCast(2 * m.imm)),
        .mrc_tp => 0x0e1d0f70 | (try reg(m.d) << 12),
        .mcr_dmb => 0x0e070fba | (try reg(m.a) << 12),
        .ldr, .str => {
            if (!m.ty.isSse()) return null;
            if (m.b != no or !offsetFits(m.imm, m.ty, false, true)) return error.Unsupported;
            const up: u32 = if (m.imm >= 0) 1 << 23 else 0;
            const load: u32 = if (m.op == .ldr) 1 << 20 else 0;
            return 0x0d000a00 | f64_ | up | load | (try reg(m.a) << 16) | (try fl(m.d) << 12) | @as(u32, @intCast(@abs(m.imm) >> 2));
        },
        else => null,
    };
}

fn shiftBits(m: M) Error!u32 {
    // 32 is written as 0, except to the left.
    if (m.shift > 32 or (m.shift == 32 and (m.sh == .lsl or m.sh == .ror))) return error.Unsupported;
    if (m.shift == 0 and m.sh != .lsl) return error.Unsupported;
    return m.shift & 31;
}
/// The numbers of the arithmetic in the two encodings, whether it only compares, and whether
/// it has one operand.
const Kind = struct { arm: ?u32, thumb: ?u32, test_: bool = false, one: bool = false };
fn kind(op: Op) ?Kind {
    return switch (op) {
        .@"and" => .{ .arm = 0, .thumb = 0 },
        .eor => .{ .arm = 1, .thumb = 4 },
        .sub => .{ .arm = 2, .thumb = 13 },
        .rsb => .{ .arm = 3, .thumb = 14 },
        .add => .{ .arm = 4, .thumb = 8 },
        .adc => .{ .arm = 5, .thumb = 10 },
        .sbc => .{ .arm = 6, .thumb = 11 },
        .tst => .{ .arm = 8, .thumb = 0, .test_ = true },
        .teq => .{ .arm = 9, .thumb = 4, .test_ = true },
        .cmp => .{ .arm = 10, .thumb = 13, .test_ = true },
        .cmn => .{ .arm = 11, .thumb = 8, .test_ = true },
        .orr => .{ .arm = 12, .thumb = 2 },
        .mov => .{ .arm = 13, .thumb = 2, .one = true },
        .bic => .{ .arm = 14, .thumb = 1 },
        .mvn => .{ .arm = 15, .thumb = 3, .one = true },
        .orn => .{ .arm = null, .thumb = 3 },
        else => null,
    };
}

fn arm(m: M, to: i64) Error!u32 {
    const c = @as(u32, @backingInt(m.cc)) << 28;
    if (m.op == .dmb) return if (m.cc == .al) 0xf57ff05b else error.Unsupported;
    if (m.op == .vrint and m.imm != 3) return rounding(m);
    if (try neon(m)) |x| return x;
    if (try float(m)) |x| return c | x;
    const s: u32 = if (m.s) 1 << 20 else 0;
    if (kind(m.op)) |k| {
        const n = try pick(u32, k.arm) << 21;
        const d = if (k.test_) 0 else try reg(m.d) << 12;
        const a = if (k.one) 0 else try reg(m.a) << 16;
        const set: u32 = if (k.test_) 1 << 20 else s;
        if (m.b == no) return c | 0x02000000 | n | set | a | d | try pick(u32, operand(m.imm, false));
        return c | n | set | a | d | (try shiftBits(m) << 7) | (@as(u32, @backingInt(m.sh)) << 5) | try reg(m.b);
    }
    switch (m.op) {
        .movw, .movt => {
            const x: u32 = @intCast(m.imm & 0xffff);
            return c | @as(u32, if (m.op == .movw) 0x03000000 else 0x03400000) | ((x >> 12) << 16) | (try reg(m.d) << 12) | (x & 0xfff);
        },
        .shift => return c | 0x01a00010 | s | (try reg(m.d) << 12) | (try reg(m.b) << 8) | (@as(u32, @backingInt(m.sh)) << 5) | try reg(m.a),
        .mul => return c | 0x00000090 | s | (try reg(m.d) << 16) | (try reg(m.b) << 8) | try reg(m.a),
        .mla => return c | 0x00200090 | s | (try reg(m.d) << 16) | (try reg(m.c) << 12) | (try reg(m.b) << 8) | try reg(m.a),
        .mls => return c | 0x00600090 | (try reg(m.d) << 16) | (try reg(m.c) << 12) | (try reg(m.b) << 8) | try reg(m.a),
        .umull, .smull => return c | @as(u32, if (m.op == .umull) 0x00800090 else 0x00c00090) | (try reg(m.c) << 16) | (try reg(m.d) << 12) | (try reg(m.b) << 8) | try reg(m.a),
        .udiv, .sdiv => return c | @as(u32, if (m.op == .udiv) 0x0730f010 else 0x0710f010) | (try reg(m.d) << 16) | (try reg(m.b) << 8) | try reg(m.a),
        .clz, .rbit, .rev, .sxtb, .sxth, .uxtb, .uxth => {
            const x: u32 = switch (m.op) {
                .clz => 0x016f0f10,
                .rbit => 0x06ff0f30,
                .rev => 0x06bf0f30,
                .sxtb => 0x06af0070,
                .sxth => 0x06bf0070,
                .uxtb => 0x06ef0070,
                else => 0x06ff0070,
            };
            return c | x | (try reg(m.d) << 12) | try reg(m.a);
        },
        .ldr, .ldrs, .str => {
            const load: u32 = if (m.op == .str) 0 else 1 << 20;
            const signed = m.op == .ldrs and m.ty != .i32;
            const at = (try reg(m.a) << 16) | (try reg(m.d) << 12);
            const up: u32 = if (m.b != no or m.imm >= 0) 1 << 23 else 0;
            if (m.b == no and !offsetFits(m.imm, m.ty, signed, false)) return error.Unsupported;
            if (m.b != no and (!indexFits(m.shift, m.ty, signed, false) or m.sh != .lsl)) return error.Unsupported;
            const x: u32 = @intCast(@abs(m.imm));
            if (m.ty == .i16 or signed) {
                const what: u32 = if (!signed) 0xb0 else if (m.ty == .i8) 0xd0 else 0xf0;
                if (m.b != no) return c | 0x01000000 | up | load | at | what | try reg(m.b);
                return c | 0x01400000 | up | load | at | what | ((x >> 4) << 8) | (x & 15);
            }
            const byte: u32 = switch (m.ty) {
                .i8 => 1 << 22,
                .i32 => 0,
                else => return error.Unsupported,
            };
            if (m.b != no) return c | 0x07000000 | up | byte | load | at | (@as(u32, m.shift) << 7) | try reg(m.b);
            return c | 0x05000000 | up | byte | load | at | x;
        },
        .push, .pop => return c | @as(u32, if (m.op == .push) 0x092d0000 else 0x08bd0000) | @as(u32, @intCast(m.imm & 0xffff)),
        .ldrex, .strex => {
            const size: u32 = switch (m.ty) {
                .i8 => 0x00400000,
                .i16 => 0x00600000,
                .i32 => 0,
                else => return error.Unsupported,
            };
            if (m.op == .ldrex) return c | 0x01900f9f | size | (try reg(m.a) << 16) | (try reg(m.d) << 12);
            return c | 0x01800f90 | size | (try reg(m.a) << 16) | (try reg(m.b) << 12) | try reg(m.d);
        },
        .b => {
            const x = to - 8;
            if (x & 3 != 0 or x < -(1 << 25) or x >= 1 << 25) return error.Unsupported;
            return c | 0x0a000000 | (@as(u32, @truncate(@as(u64, @bitCast(x >> 2)))) & 0xff_ffff);
        },
        .bl => return c | 0x0b000000 | 0xfffffe,
        .tail => return c | 0x0a000000 | 0xfffffe,
        .blx => return c | 0x012fff30 | try reg(m.a),
        .bx => return c | 0x012fff10 | try reg(m.a),
        .udf => return if (m.cc == .al) 0xe7f000f0 else error.Unsupported,
        else => return error.Unsupported,
    }
}
/// Down and up, which ARMv8 has added and which know no condition.
fn rounding(m: M) Error!u32 {
    if (m.cc != .al) return error.Unsupported;
    const x: u32 = switch (m.imm) {
        1 => 0xfebb0a40,
        2 => 0xfeba0a40,
        else => return error.Unsupported,
    };
    return x | @as(u32, if (m.ty == .f64) 0x100 else 0) | (try fl(m.d) << 12) | try fl(m.a);
}

/// Half as long, where nothing is lost: these set no flags, or are there to do so.
fn narrow(m: M) Error!?u32 {
    const low = struct {
        fn is(g: u8) bool {
            return g < 8;
        }
    }.is;
    const d: u32 = m.d;
    const a: u32 = m.a;
    const b: u32 = m.b;
    const x = m.imm;
    switch (m.op) {
        .mov => if (m.b < 16 and !m.s and m.shift == 0) return 0x4600 | ((try reg(m.d) & 8) << 4) | (b << 3) | (d & 7),
        .add => {
            if (m.b == no and m.d == sp and m.a == sp and !m.s and x >= 0 and x < 512 and x & 3 == 0) return 0xb000 | @as(u32, @intCast(x >> 2));
            if (m.b < 16 and !m.s and m.shift == 0 and m.d < 13 and m.b != sp) {
                if (m.d == m.a) return 0x4400 | ((d & 8) << 4) | (b << 3) | (d & 7);
            }
        },
        .sub => if (m.b == no and m.d == sp and m.a == sp and !m.s and x >= 0 and x < 512 and x & 3 == 0) return 0xb080 | @as(u32, @intCast(x >> 2)),
        .cmp => {
            if (m.b == no and low(m.a) and x >= 0 and x < 256) return 0x2800 | (a << 8) | @as(u32, @intCast(x));
            if (m.b != no and low(m.a) and low(m.b) and m.shift == 0) return 0x4280 | (b << 3) | a;
        },
        .uxtb, .uxth, .sxtb, .sxth => if (low(m.d) and low(m.a)) return @as(u32, switch (m.op) {
            .uxtb => 0xb2c0,
            .uxth => 0xb280,
            .sxtb => 0xb240,
            else => 0xb200,
        }) | (a << 3) | d,
        .ldr, .str => {
            if (m.b != no or m.ty.isSse() or !low(m.d) or x < 0) return null;
            const load: u32 = if (m.op == .ldr) 0x800 else 0;
            if (m.ty == .i32 and m.a == sp and x & 3 == 0 and x < 1024) return 0x9000 | load | (d << 8) | @as(u32, @intCast(x >> 2));
            const size: i64 = m.ty.size();
            if (!low(m.a) or @rem(x, size) != 0 or @divTrunc(x, size) > 31) return null;
            const n: u32 = @intCast(@divTrunc(x, size));
            return @as(u32, switch (m.ty) {
                .i8 => 0x7000,
                .i16 => 0x8000,
                .i32 => 0x6000,
                else => return null,
            }) | load | (n << 6) | (a << 3) | d;
        },
        .push => if (x & ~@as(i64, 0x40ff) == 0) return 0xb400 | @as(u32, @intCast(x & 0xff)) | (@as(u32, @intCast((x >> 14) & 1)) << 8),
        .pop => if (x & ~@as(i64, 0x80ff) == 0) return 0xbc00 | @as(u32, @intCast(x & 0xff)) | (@as(u32, @intCast((x >> 15) & 1)) << 8),
        .blx => return 0x4780 | (try reg(m.a) << 3),
        .bx => return 0x4700 | (try reg(m.a) << 3),
        .udf => return if (m.cc == .al) 0xde00 else error.Unsupported,
        else => {},
    }
    return null;
}

/// A low register, the only ones that most instructions of 16 bits know.
fn low3(g: u8) Error!u32 {
    return if (g < 8) g else error.Unsupported;
}
/// `x` divided by `unit`, in `bits` bits.
fn scaled(x: i64, unit: i64, bits: u5) Error!u32 {
    if (x < 0 or @rem(x, unit) != 0 or @divTrunc(x, unit) >> bits != 0) return error.Unsupported;
    return @intCast(@divTrunc(x, unit));
}
/// Whether [low register + x] is an address for `ty`.
pub fn shortFits(x: i64, ty: Ty) bool {
    const n: i64 = ty.size();
    return n <= 4 and x >= 0 and @rem(x, n) == 0 and @divTrunc(x, n) < 32;
}
/// The same for a word at [sp + x].
pub fn stackFits(x: i64) bool {
    return x >= 0 and x < 1024 and x & 3 == 0;
}

/// Whether a jump over `to` bytes from its own start fits into one instruction of 16 bits.
pub fn jumpFits(cc: Cond, to: i64) bool {
    const x = to - 4;
    const far: i64 = if (cc == .al) 2048 else 256;
    return x & 1 == 0 and x >= -far and x < far;
}

/// ARMv6-M. Most of these set the flags, whether somebody wants them or not: `s` has to say so.
fn thumb16(m: M, to: i64) Error!u16 {
    const x = m.imm;
    if (m.shift != 0 and m.op != .mov) return error.Unsupported;
    // An operation of two registers, whose first is also the result.
    const two: ?u32 = switch (m.op) {
        .@"and" => 0,
        .eor => 1,
        .shift => switch (m.sh) {
            .lsl => 2,
            .lsr => 3,
            .asr => 4,
            .ror => 7,
        },
        .adc => 5,
        .sbc => 6,
        .orr => 12,
        .mul => 13,
        .bic => 14,
        else => null,
    };
    if (two) |k| {
        if (!m.s or m.b == no or m.d != m.a) return error.Unsupported;
        return @intCast(0x4000 | (k << 6) | (try low3(m.b) << 3) | try low3(m.d));
    }
    const r: u32 = switch (m.op) {
        .mov => blk: {
            if (m.b == no) break :blk if (m.s and x >= 0 and x < 256) 0x2000 | (try low3(m.d) << 8) | @as(u32, @intCast(x)) else return error.Unsupported;
            if (m.shift == 0) {
                if (m.s) return error.Unsupported;
                break :blk 0x4600 | ((try reg(m.d) & 8) << 4) | (try reg(m.b) << 3) | (m.d & 7);
            }
            if (!m.s or m.shift > 31 or m.sh == .ror) return error.Unsupported;
            break :blk (@as(u32, @backingInt(m.sh)) << 11) | (@as(u32, m.shift) << 6) | (try low3(m.b) << 3) | try low3(m.d);
        },
        .mvn => if (m.s and m.b != no) 0x43c0 | (try low3(m.b) << 3) | try low3(m.d) else return error.Unsupported,
        .rsb => if (m.s and m.b == no and x == 0) 0x4240 | (try low3(m.a) << 3) | try low3(m.d) else return error.Unsupported,
        .add, .sub => blk: {
            const sub: u32 = @intFromBool(m.op == .sub);
            if (m.b != no) {
                if (m.s) break :blk 0x1800 | (sub << 9) | (try low3(m.b) << 6) | (try low3(m.a) << 3) | try low3(m.d);
                // Any registers, and the flags stay.
                if (sub != 0 or m.d != m.a or (m.d == pc and m.b == pc)) return error.Unsupported;
                break :blk 0x4400 | ((try reg(m.d) & 8) << 4) | (try reg(m.b) << 3) | (m.d & 7);
            }
            if (m.a == sp) {
                if (m.s) return error.Unsupported;
                if (m.d == sp) break :blk 0xb000 | (sub << 7) | try scaled(x, 4, 7);
                if (sub != 0) return error.Unsupported;
                break :blk 0xa800 | (try low3(m.d) << 8) | try scaled(x, 4, 8);
            }
            if (!m.s or x < 0) return error.Unsupported;
            if (x < 8) break :blk 0x1c00 | (sub << 9) | (@as(u32, @intCast(x)) << 6) | (try low3(m.a) << 3) | try low3(m.d);
            if (x > 255 or m.d != m.a) return error.Unsupported;
            break :blk 0x3000 | (sub << 11) | (try low3(m.d) << 8) | @as(u32, @intCast(x));
        },
        .cmp => blk: {
            if (m.b == no) break :blk if (x >= 0 and x < 256) 0x2800 | (try low3(m.a) << 8) | @as(u32, @intCast(x)) else return error.Unsupported;
            if (m.a < 8 and m.b < 8) break :blk 0x4280 | (@as(u32, m.b) << 3) | m.a;
            if (m.a == pc or m.b == pc) return error.Unsupported;
            break :blk 0x4500 | ((try reg(m.a) & 8) << 4) | (try reg(m.b) << 3) | (m.a & 7);
        },
        .cmn => if (m.b != no) 0x42c0 | (try low3(m.b) << 3) | try low3(m.a) else return error.Unsupported,
        .tst => if (m.b != no) 0x4200 | (try low3(m.b) << 3) | try low3(m.a) else return error.Unsupported,
        .sxth => 0xb200 | (try low3(m.a) << 3) | try low3(m.d),
        .sxtb => 0xb240 | (try low3(m.a) << 3) | try low3(m.d),
        .uxth => 0xb280 | (try low3(m.a) << 3) | try low3(m.d),
        .uxtb => 0xb2c0 | (try low3(m.a) << 3) | try low3(m.d),
        .rev => 0xba00 | (try low3(m.a) << 3) | try low3(m.d),
        .ldr, .ldrs, .str => blk: {
            const load = m.op != .str;
            const d = try low3(m.d);
            if (m.b != no) {
                if (x != 0) return error.Unsupported;
                const k: u32 = if (m.op == .ldrs) switch (m.ty) {
                    .i8 => 3,
                    .i16 => 7,
                    else => return error.Unsupported,
                } else @as(u32, if (load) 4 else 0) + @as(u32, switch (m.ty) {
                    .i32 => 0,
                    .i16 => 1,
                    .i8 => 2,
                    else => return error.Unsupported,
                });
                break :blk 0x5000 | (k << 9) | (try low3(m.b) << 6) | (try low3(m.a) << 3) | d;
            }
            if (m.op == .ldrs) return error.Unsupported;
            const l: u32 = if (load) 0x800 else 0;
            if (m.a == sp) break :blk if (m.ty == .i32) 0x9000 | l | (d << 8) | try scaled(x, 4, 8) else return error.Unsupported;
            const what: u32 = switch (m.ty) {
                .i32 => 0x6000,
                .i8 => 0x7000,
                .i16 => 0x8000,
                else => return error.Unsupported,
            };
            break :blk what | l | (try scaled(x, m.ty.size(), 5) << 6) | (try low3(m.a) << 3) | d;
        },
        // `to`: from the multiple of 4 at or before the next instruction but one.
        .lit => 0x4800 | (try low3(m.d) << 8) | try scaled(to, 4, 8),
        .push => if (x & ~@as(i64, 0x40ff) == 0 and x != 0) 0xb400 | @as(u32, @intCast((x & 0xff) | ((x >> 14) << 8))) else return error.Unsupported,
        .pop => if (x & ~@as(i64, 0x80ff) == 0 and x != 0) 0xbc00 | @as(u32, @intCast((x & 0xff) | ((x >> 15) << 8))) else return error.Unsupported,
        .blx => 0x4780 | (try reg(m.a) << 3),
        .bx => 0x4700 | (try reg(m.a) << 3),
        .udf => 0xde00,
        .b => blk: {
            if (!jumpFits(m.cc, to)) return error.Unsupported;
            const n: u32 = @truncate(@as(u64, @bitCast((to - 4) >> 1)));
            break :blk if (m.cc == .al) 0xe000 | (n & 0x7ff) else 0xd000 | (@as(u32, @backingInt(m.cc)) << 8) | (n & 0xff);
        },
        else => return error.Unsupported,
    };
    return @intCast(r);
}

/// The first half in the upper 16 bits.
fn thumb32(m: M, to: i64) Error!u32 {
    if (m.op == .dmb) return if (m.cc == .al) 0xf3bf8f5b else error.Unsupported;
    if (m.op == .vrint and m.imm != 3) return rounding(m);
    if (try neon(m)) |x| return neonThumb(x);
    if (try float(m)) |x| return 0xe0000000 | x;
    const s: u32 = if (m.s) 1 << 20 else 0;
    if (kind(m.op)) |k| {
        const n = try pick(u32, k.thumb) << 21;
        const d: u32 = if (k.test_) 15 << 8 else try reg(m.d) << 8;
        const a: u32 = if (k.one) 15 << 16 else try reg(m.a) << 16;
        const set: u32 = if (k.test_) 1 << 20 else s;
        if (m.b == no) {
            const x = try pick(u32, operand(m.imm, true));
            return 0xf0000000 | n | set | a | d | spread(x);
        }
        const x = try shiftBits(m);
        return 0xea000000 | n | set | a | d | ((x >> 2) << 12) | ((x & 3) << 6) | (@as(u32, @backingInt(m.sh)) << 4) | try reg(m.b);
    }
    switch (m.op) {
        .addw => {
            if (m.imm <= -4096 or m.imm >= 4096 or m.s) return error.Unsupported;
            return @as(u32, if (m.imm < 0) 0xf2a00000 else 0xf2000000) | (try reg(m.a) << 16) | (try reg(m.d) << 8) | spread(@intCast(@abs(m.imm)));
        },
        .movw, .movt => {
            const x: u32 = @intCast(m.imm & 0xffff);
            return @as(u32, if (m.op == .movw) 0xf2400000 else 0xf2c00000) | ((x >> 12) << 16) | (try reg(m.d) << 8) | spread(x & 0xfff);
        },
        .shift => return 0xfa00f000 | (@as(u32, @backingInt(m.sh)) << 21) | s | (try reg(m.a) << 16) | (try reg(m.d) << 8) | try reg(m.b),
        .mul => return if (m.s) error.Unsupported else 0xfb00f000 | (try reg(m.a) << 16) | (try reg(m.d) << 8) | try reg(m.b),
        .mla, .mls => return if (m.s) error.Unsupported else @as(u32, if (m.op == .mla) 0xfb000000 else 0xfb000010) | (try reg(m.a) << 16) | (try reg(m.c) << 12) | (try reg(m.d) << 8) | try reg(m.b),
        .umull, .smull => return @as(u32, if (m.op == .umull) 0xfba00000 else 0xfb800000) | (try reg(m.a) << 16) | (try reg(m.d) << 12) | (try reg(m.c) << 8) | try reg(m.b),
        .udiv, .sdiv => return @as(u32, if (m.op == .udiv) 0xfbb0f0f0 else 0xfb90f0f0) | (try reg(m.a) << 16) | (try reg(m.d) << 8) | try reg(m.b),
        .clz, .rbit, .rev => return @as(u32, switch (m.op) {
            .clz => 0xfab0f080,
            .rbit => 0xfa90f0a0,
            else => 0xfa90f080,
        }) | (try reg(m.a) << 16) | (try reg(m.d) << 8) | try reg(m.a),
        .sxtb, .sxth, .uxtb, .uxth => return @as(u32, switch (m.op) {
            .sxtb => 0xfa4ff080,
            .uxtb => 0xfa5ff080,
            .sxth => 0xfa0ff080,
            else => 0xfa1ff080,
        }) | (try reg(m.d) << 8) | try reg(m.a),
        .ldr, .ldrs, .str => {
            const signed = m.op == .ldrs and m.ty != .i32;
            const what: u32 = @as(u32, switch (m.ty) {
                .i8 => 0x00000000,
                .i16 => 0x00200000,
                .i32 => 0x00400000,
                else => return error.Unsupported,
            }) | @as(u32, if (m.op == .str) 0 else 0x00100000) | @as(u32, if (signed) 0x01000000 else 0);
            const at = 0xf8000000 | what | (try reg(m.a) << 16) | (try reg(m.d) << 12);
            if (m.b != no) {
                if (m.shift > 3 or m.sh != .lsl) return error.Unsupported;
                return at | (@as(u32, m.shift) << 4) | try reg(m.b);
            }
            if (!offsetFits(m.imm, m.ty, signed, true)) return error.Unsupported;
            if (m.imm < 0) return at | 0xc00 | @as(u32, @intCast(-m.imm));
            return at | 0x00800000 | @as(u32, @intCast(m.imm));
        },
        .push, .pop => {
            const list: u32 = @intCast(m.imm & 0xffff);
            const push = m.op == .push;
            if (@popCount(list) == 1) return @as(u32, if (push) 0xf84d0d04 else 0xf85d0b04) | (@as(u32, @ctz(list)) << 12);
            return @as(u32, if (push) 0xe92d0000 else 0xe8bd0000) | list;
        },
        .ldrex, .strex => {
            const load = m.op == .ldrex;
            const at = (try reg(m.a) << 16) | (try reg(m.d) << 12);
            if (m.ty == .i32) return at | (if (load) @as(u32, 0xe8500f00) else 0xe8400000 | (try reg(m.b) << 8));
            const size: u32 = switch (m.ty) {
                .i8 => 0x40,
                .i16 => 0x50,
                else => return error.Unsupported,
            };
            return at | size | (if (load) @as(u32, 0xe8d00f0f) else 0xe8c00f00 | try reg(m.b));
        },
        .b => {
            const x = to - 4;
            if (x & 1 != 0) return error.Unsupported;
            const y: u32 = @truncate(@as(u64, @bitCast(x >> 1)));
            const sign = (y >> 31) << 26;
            if (m.cc == .al) {
                if (x < -(1 << 24) or x >= 1 << 24) return error.Unsupported;
                return 0xf0009000 | sign | (((y >> 11) & 0x3ff) << 16) | (y & 0x7ff) | jump(y);
            }
            if (x < -(1 << 20) or x >= 1 << 20) return error.Unsupported;
            return 0xf0008000 | sign | (@as(u32, @backingInt(m.cc)) << 22) | (((y >> 11) & 0x3f) << 16) | (y & 0x7ff) |
                (((y >> 17) & 1) << 13) | (((y >> 18) & 1) << 11);
        },
        .bl => return 0xf7fffffe,
        .tail => return if (m.cc == .al) 0xf7ffbffe else error.Unsupported,
        else => return error.Unsupported,
    }
}
/// i:imm3:imm8 of a 12-bit constant.
fn spread(x: u32) u32 {
    return (((x >> 11) & 1) << 26) | (((x >> 8) & 7) << 12) | (x & 0xff);
}
/// J1 and J2 of a jump by y halves: the two bits under the sign, which they are when equal to it.
fn jump(y: u32) u32 {
    const top = y >> 31;
    return ((((y >> 22) & 1) ^ top ^ 1) << 13) | ((((y >> 21) & 1) ^ top ^ 1) << 11);
}

fn expect(m: M, isa: Isa, want: []const u8) !void {
    return expectTo(m, 0, isa, want);
}
fn expectTo(m: M, to: i64, isa: Isa, want: []const u8) !void {
    const c = try encode(m, to, isa);
    try std.testing.expectEqualSlices(u8, want, c.b[0..c.n]);
}
fn word(x: u32) [4]u8 {
    return .{ @truncate(x), @truncate(x >> 8), @truncate(x >> 16), @truncate(x >> 24) };
}
/// As the manual prints a long Thumb instruction: the first half on the left.
fn halves(x: u32) [4]u8 {
    return .{ @truncate(x >> 16), @truncate(x >> 24), @truncate(x), @truncate(x >> 8) };
}

test "constants in instructions" {
    for ([_]bool{ false, true }) |t| {
        // Every pattern comes back as its value.
        for (0..4096) |k| {
            const bits: u32 = @intCast(k);
            // Not patterns: a zero turned about.
            if (t and bits >> 8 != 0 and bits >> 8 < 4 and bits & 0xff == 0) continue;
            const x = value(bits, t);
            const back = operand(@as(i64, x), t).?;
            try std.testing.expectEqual(x, value(back, t));
            try std.testing.expect(fits(@as(i32, @bitCast(x)), t));
        }
        try std.testing.expect(!fits(0x101, t));
        try std.testing.expect(!fits(0x1234, t));
        try std.testing.expect(fits(0xff00, t));
        try std.testing.expect(negFits(-1, t));
    }
    try std.testing.expect(fits(0xf000_000f, false) and !fits(0xf000_000f, true));
    try std.testing.expect(fits(0x00ab_00ab, true) and !fits(0x00ab_00ab, false));
    try std.testing.expect(fits(0x1fe0_0000, true) and !fits((0x1fe0_0000 >> 1) | 1, true));
    try std.testing.expect(addFits(4095, true) and !addFits(4095, false));
}

test "ARM words" {
    const t = [_]struct { M, u32 }{
        .{ .{ .op = .push, .imm = 0x4010 }, 0xe92d4010 }, // push {r4, lr}
        .{ .{ .op = .pop, .imm = 0x8010 }, 0xe8bd8010 }, // pop {r4, pc}
        .{ .{ .op = .mov, .d = 0, .imm = 0 }, 0xe3a00000 },
        .{ .{ .op = .mov, .d = 0, .b = 1 }, 0xe1a00001 },
        .{ .{ .op = .mvn, .d = 0, .imm = 0 }, 0xe3e00000 },
        .{ .{ .op = .add, .d = 0, .a = 0, .b = 1 }, 0xe0800001 },
        .{ .{ .op = .add, .d = 0, .a = 1, .b = 2, .shift = 2 }, 0xe0810102 },
        .{ .{ .op = .add, .s = true, .d = 0, .a = 0, .b = 2 }, 0xe0900002 },
        .{ .{ .op = .adc, .d = 1, .a = 1, .b = 3 }, 0xe0a11003 },
        .{ .{ .op = .sub, .d = sp, .a = sp, .imm = 16 }, 0xe24dd010 },
        .{ .{ .op = .sbc, .s = true, .d = 12, .a = 1, .b = 3 }, 0xe0d1c003 },
        .{ .{ .op = .rsb, .d = 0, .a = 0, .imm = 0 }, 0xe2600000 },
        .{ .{ .op = .cmp, .a = 0, .imm = 10 }, 0xe350000a },
        .{ .{ .op = .cmp, .a = 0, .b = 1 }, 0xe1500001 },
        .{ .{ .op = .tst, .a = 0, .imm = 1 }, 0xe3100001 },
        .{ .{ .op = .bic, .d = 0, .a = 0, .imm = 0xff }, 0xe3c000ff },
        .{ .{ .op = .mov, .cc = .ne, .d = 0, .imm = 1 }, 0x13a00001 },
        .{ .{ .op = .movw, .d = 0, .imm = 0x1234 }, 0xe3010234 },
        .{ .{ .op = .movt, .d = 0, .imm = 0x5678 }, 0xe3450678 },
        .{ .{ .op = .shift, .sh = .lsl, .d = 0, .a = 0, .b = 1 }, 0xe1a00110 },
        .{ .{ .op = .mov, .sh = .asr, .shift = 31, .d = 1, .b = 0 }, 0xe1a01fc0 },
        .{ .{ .op = .mov, .sh = .ror, .shift = 8, .d = 0, .b = 0 }, 0xe1a00460 },
        .{ .{ .op = .mul, .d = 0, .a = 1, .b = 0 }, 0xe0000091 },
        .{ .{ .op = .mla, .d = 0, .a = 1, .b = 2, .c = 3 }, 0xe0203291 },
        .{ .{ .op = .mls, .d = 0, .a = 1, .b = 2, .c = 3 }, 0xe0603291 },
        .{ .{ .op = .umull, .d = 0, .c = 1, .a = 2, .b = 3 }, 0xe0810392 },
        .{ .{ .op = .smull, .d = 0, .c = 1, .a = 2, .b = 3 }, 0xe0c10392 },
        .{ .{ .op = .udiv, .d = 0, .a = 0, .b = 1 }, 0xe730f110 },
        .{ .{ .op = .sdiv, .d = 0, .a = 0, .b = 1 }, 0xe710f110 },
        .{ .{ .op = .clz, .d = 0, .a = 0 }, 0xe16f0f10 },
        .{ .{ .op = .rbit, .d = 0, .a = 0 }, 0xe6ff0f30 },
        .{ .{ .op = .rev, .d = 0, .a = 0 }, 0xe6bf0f30 },
        .{ .{ .op = .uxtb, .d = 0, .a = 0 }, 0xe6ef0070 },
        .{ .{ .op = .sxth, .d = 0, .a = 0 }, 0xe6bf0070 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .imm = 4 }, 0xe5910004 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .imm = -4 }, 0xe5110004 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .b = 2, .shift = 2 }, 0xe7910102 },
        .{ .{ .op = .ldr, .ty = .i8, .d = 0, .a = 1 }, 0xe5d10000 },
        .{ .{ .op = .ldr, .ty = .i16, .d = 0, .a = 1, .imm = 18 }, 0xe1d101b2 },
        .{ .{ .op = .ldrs, .ty = .i8, .d = 0, .a = 1 }, 0xe1d100d0 },
        .{ .{ .op = .ldrs, .ty = .i16, .d = 0, .a = 1, .b = 2 }, 0xe19100f2 },
        .{ .{ .op = .str, .d = 0, .a = 1 }, 0xe5810000 },
        .{ .{ .op = .str, .ty = .i16, .d = 0, .a = 1 }, 0xe1c100b0 },
        .{ .{ .op = .ldrex, .d = 0, .a = 1 }, 0xe1910f9f },
        .{ .{ .op = .strex, .b = 2, .d = 0, .a = 1 }, 0xe1812f90 },
        .{ .{ .op = .ldrex, .ty = .i8, .d = 0, .a = 1 }, 0xe1d10f9f },
        .{ .{ .op = .dmb }, 0xf57ff05b },
        .{ .{ .op = .mrc_tp, .d = 0 }, 0xee1d0f70 },
        .{ .{ .op = .mcr_dmb, .a = 0 }, 0xee070fba },
        .{ .{ .op = .blx, .a = 3 }, 0xe12fff33 },
        .{ .{ .op = .bx, .a = lr }, 0xe12fff1e },
        .{ .{ .op = .bl }, 0xebfffffe },
        .{ .{ .op = .tail }, 0xeafffffe },
        .{ .{ .op = .vadd, .ty = .f64, .d = vec, .a = vec, .b = vec + 1 }, 0xee300b01 },
        .{ .{ .op = .vadd, .ty = .f32, .d = vec, .a = vec, .b = vec + 1 }, 0xee300a01 }, // s0, s0, s2
        .{ .{ .op = .vsub, .ty = .f64, .d = vec, .a = vec, .b = vec + 1 }, 0xee300b41 },
        .{ .{ .op = .vmul, .ty = .f64, .d = vec, .a = vec, .b = vec + 1 }, 0xee200b01 },
        .{ .{ .op = .vdiv, .ty = .f64, .d = vec, .a = vec, .b = vec + 1 }, 0xee800b01 },
        .{ .{ .op = .vfma, .ty = .f64, .d = vec + 2, .a = vec, .b = vec + 1 }, 0xeea02b01 },
        .{ .{ .op = .vneg, .ty = .f64, .d = vec, .a = vec }, 0xeeb10b40 },
        .{ .{ .op = .vabs, .ty = .f64, .d = vec, .a = vec }, 0xeeb00bc0 },
        .{ .{ .op = .vsqrt, .ty = .f64, .d = vec, .a = vec }, 0xeeb10bc0 },
        .{ .{ .op = .vmov, .ty = .f64, .d = vec, .a = vec + 1 }, 0xeeb00b41 },
        .{ .{ .op = .vmov_imm, .ty = .f64, .d = vec, .imm = 0x70 }, 0xeeb70b00 }, // 1.0
        .{ .{ .op = .vcmp, .ty = .f64, .a = vec, .b = vec + 1 }, 0xeeb40b41 },
        .{ .{ .op = .vcmp_zero, .ty = .f64, .a = vec }, 0xeeb50b40 },
        .{ .{ .op = .vmrs }, 0xeef1fa10 },
        .{ .{ .op = .vcvt_from_int, .ty = .f64, .d = vec, .a = vec }, 0xeeb80bc0 },
        .{ .{ .op = .vcvt_to_int, .ty = .f32, .from = .f64, .d = vec, .a = vec }, 0xeebd0bc0 },
        .{ .{ .op = .vcvt, .ty = .f64, .from = .f32, .d = vec, .a = vec }, 0xeeb70ac0 },
        .{ .{ .op = .vcvt, .ty = .f32, .from = .f64, .d = vec, .a = vec }, 0xeeb70bc0 },
        .{ .{ .op = .vmov_to, .d = vec, .a = 0 }, 0xee000a10 },
        .{ .{ .op = .vmov_from, .d = 0, .a = vec }, 0xee100a10 },
        .{ .{ .op = .vmov2_to, .d = vec, .a = 0, .b = 1 }, 0xec410b10 },
        .{ .{ .op = .vmov2_from, .d = 0, .c = 1, .a = vec }, 0xec510b10 },
        .{ .{ .op = .vhalf, .d = vec, .a = vec + 1, .imm = 1 }, 0xeef00a41 }, // s1, s2
        .{ .{ .op = .vhalf, .d = vec, .a = vec, .imm = 2 }, 0xeeb00a60 }, // s0, s1
        .{ .{ .op = .ldr, .ty = .f64, .d = vec, .a = 0, .imm = 8 }, 0xed900b02 },
        .{ .{ .op = .str, .ty = .f32, .d = vec, .a = sp, .imm = 4 }, 0xed8d0a01 },
        .{ .{ .op = .vpush, .d = vec + 8, .imm = 2 }, 0xed2d8b04 },
        .{ .{ .op = .vpop, .d = vec + 8, .imm = 2 }, 0xecbd8b04 },
        .{ .{ .op = .vrint, .ty = .f64, .d = vec, .a = vec, .imm = 1 }, 0xfebb0b40 },
    };
    for (t) |x| try expect(x[0], .{}, &word(x[1]));
    try expectTo(.{ .op = .b }, 0, .{}, &word(0xeafffffe));
    try expectTo(.{ .op = .b, .cc = .ne }, -8, .{}, &word(0x1afffffc));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .add, .d = 0, .a = 0, .imm = 0x101 }, 0, .{}));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .ldr, .ty = .i16, .d = 0, .a = 0, .imm = 256 }, 0, .{}));
}

test "NEON words" {
    // Each in both sets, except where the words are the same: then the second is 0.
    const a = quad; // q8
    const b = quad + 1;
    const c = quad + 2;
    const t = [_]struct { M, u32, u32 }{
        .{ .{ .op = .vadd, .ty = .v4i32, .d = a, .a = a, .b = b }, 0xf26008e2, 0xef6008e2 },
        .{ .{ .op = .vadd, .ty = .v2i64, .d = a, .a = a, .b = b }, 0xf27008e2, 0xef7008e2 },
        .{ .{ .op = .vsub, .ty = .v16i8, .d = a, .a = a, .b = b }, 0xf34008e2, 0xff4008e2 },
        .{ .{ .op = .vmul, .ty = .v8i16, .d = a, .a = a, .b = b }, 0xf25009f2, 0xef5009f2 },
        .{ .{ .op = .vadd, .ty = .v4f32, .d = a, .a = a, .b = b }, 0xf2400de2, 0xef400de2 },
        .{ .{ .op = .vsub, .ty = .v4f32, .d = a, .a = a, .b = b }, 0xf2600de2, 0xef600de2 },
        .{ .{ .op = .vmul, .ty = .v4f32, .d = a, .a = a, .b = b }, 0xf3400df2, 0xff400df2 },
        .{ .{ .op = .vfma, .ty = .v4f32, .d = a, .a = b, .b = c }, 0xf2420cf4, 0xef420cf4 },
        .{ .{ .op = .vneg, .ty = .v4f32, .d = a, .a = b }, 0xf3f907e2, 0xfff907e2 },
        .{ .{ .op = .vabs, .ty = .v4f32, .d = a, .a = b }, 0xf3f90762, 0xfff90762 },
        .{ .{ .op = .veor, .ty = .v4i32, .d = a, .a = a, .b = b }, 0xf34001f2, 0xff4001f2 },
        .{ .{ .op = .vand, .ty = .v4i32, .d = a, .a = a, .b = b }, 0xf24001f2, 0xef4001f2 },
        .{ .{ .op = .vorr, .ty = .v2f64, .d = a, .a = b, .b = b }, 0xf26201f2, 0xef6201f2 },
        .{ .{ .op = .vbsl, .ty = .v4i32, .d = a, .a = b, .b = c }, 0xf35201f4, 0xff5201f4 },
        .{ .{ .op = .vshl, .ty = .v4i32, .d = a, .a = a, .imm = 3 }, 0xf2e30570, 0xefe30570 },
        .{ .{ .op = .vshl, .ty = .v2i64, .d = a, .a = a, .imm = 1 }, 0xf2c105f0, 0xefc105f0 },
        .{ .{ .op = .vshr, .ty = .v4i32, .d = a, .a = a, .imm = 3 }, 0xf3fd0070, 0xfffd0070 },
        .{ .{ .op = .vshr, .ty = .v2i64, .d = a, .a = a, .imm = 1 }, 0xf3ff00f0, 0xffff00f0 },
        .{ .{ .op = .vsar, .ty = .v8i16, .d = a, .a = a, .imm = 1 }, 0xf2df0070, 0xefdf0070 },
        .{ .{ .op = .vceq, .ty = .v4i32, .d = a, .a = a, .b = b }, 0xf36008f2, 0xff6008f2 },
        .{ .{ .op = .vcgt, .ty = .v4i32, .d = a, .a = a, .b = b }, 0xf26003e2, 0xef6003e2 },
        .{ .{ .op = .vceq, .ty = .v4f32, .d = a, .a = a, .b = b }, 0xf2400ee2, 0xef400ee2 },
        .{ .{ .op = .vcgt, .ty = .v4f32, .d = a, .a = a, .b = b }, 0xf3600ee2, 0xff600ee2 },
        .{ .{ .op = .vcge, .ty = .v4f32, .d = a, .a = a, .b = b }, 0xf3400ee2, 0xff400ee2 },
        .{ .{ .op = .vsmax, .ty = .v4i32, .d = a, .a = a, .b = b }, 0xf26006e2, 0xef6006e2 },
        .{ .{ .op = .vumin, .ty = .v16i8, .d = a, .a = a, .b = b }, 0xf34006f2, 0xff4006f2 },
        .{ .{ .op = .vzero, .ty = .v4i32, .d = a }, 0xf2c00050, 0xefc00050 },
        .{ .{ .op = .vdup_lane, .ty = .v4f32, .d = a, .a = vec }, 0xf3f40c40, 0xfff40c40 },
        .{ .{ .op = .vdup_lane, .ty = .f32, .d = vec, .a = a, .imm = 3 }, 0xf3bc0c21, 0xffbc0c21 }, // vdup.32 d0, d17[1]
        .{ .{ .op = .vword, .d = vec, .a = a, .imm = 2 }, 0xf22101b1, 0xef2101b1 }, // vorr d0, d17, d17
        .{ .{ .op = .ldr, .ty = .v4i32, .d = a, .a = 0 }, 0xf4600a0f, 0xf9600a0f },
        .{ .{ .op = .str, .ty = .v4i32, .d = a, .a = 1 }, 0xf4410a0f, 0xf9410a0f },
        .{ .{ .op = .vdup, .ty = .v4i32, .d = a, .a = 0 }, 0xeea00b90, 0 },
        .{ .{ .op = .vdup, .ty = .v16i8, .d = a, .a = 1 }, 0xeee01b90, 0 },
        .{ .{ .op = .vdup, .ty = .v8i16, .d = b, .a = 2 }, 0xeea22bb0, 0 },
        .{ .{ .op = .vget, .from = .v4i32, .d = 0, .a = a }, 0xee100b90, 0 },
        .{ .{ .op = .vget, .from = .v4i32, .d = 1, .a = a, .imm = 3 }, 0xee311b90, 0 },
        .{ .{ .op = .vget, .from = .v16i8, .d = 0, .a = a, .imm = 3 }, 0xeed00bf0, 0 },
        .{ .{ .op = .vget, .from = .v8i16, .d = 0, .a = a, .imm = 1 }, 0xee900bf0, 0 },
    };
    for (t) |x| {
        try expect(x[0], .{}, &word(x[1]));
        try expect(x[0], .{ .thumb = true }, &halves(if (x[2] == 0) x[1] else x[2]));
    }
    // What there is not.
    for ([_]M{
        .{ .op = .vadd, .ty = .v2f64, .d = a, .a = a, .b = b },
        .{ .op = .vmul, .ty = .v2i64, .d = a, .a = a, .b = b },
        .{ .op = .vcgt, .ty = .v2i64, .d = a, .a = a, .b = b },
        .{ .op = .vadd, .ty = .v4i32, .d = vec, .a = a, .b = b },
        .{ .op = .vadd, .ty = .v4i32, .cc = .eq, .d = a, .a = a, .b = b },
        .{ .op = .vadd, .ty = .f64, .d = a, .a = a, .b = b },
        .{ .op = .ldr, .ty = .v4i32, .d = a, .a = 0, .imm = 16 },
    }) |m| for ([_]bool{ false, true }) |thumb| try std.testing.expectError(error.Unsupported, encode(m, 0, .{ .thumb = thumb }));
}

test "Thumb halves" {
    const thumb: Isa = .{ .thumb = true };
    const wide = [_]struct { M, u32 }{
        .{ .{ .op = .push, .imm = 0x4ff0 }, 0xe92d4ff0 },
        .{ .{ .op = .pop, .imm = 0x0f00 }, 0xe8bd0f00 },
        .{ .{ .op = .push, .imm = 0x0100 }, 0xf84d8d04 }, // str r8, [sp, #-4]!
        .{ .{ .op = .mov, .d = 0, .imm = 1 }, 0xf04f0001 },
        .{ .{ .op = .mov, .d = 0, .imm = 0x00ab_00ab }, 0xf04f10ab },
        .{ .{ .op = .mvn, .d = 0, .imm = 0 }, 0xf06f0000 },
        .{ .{ .op = .mvn, .d = 0, .b = 1 }, 0xea6f0001 },
        .{ .{ .op = .add, .d = 0, .a = 1, .b = 2, .shift = 2 }, 0xeb010082 },
        .{ .{ .op = .add, .d = 0, .a = 1, .imm = 1 }, 0xf1010001 },
        .{ .{ .op = .addw, .d = 0, .a = 1, .imm = 4095 }, 0xf60170ff },
        .{ .{ .op = .addw, .d = 0, .a = 1, .imm = -4095 }, 0xf6a170ff },
        .{ .{ .op = .sub, .s = true, .d = 0, .a = 0, .b = 2 }, 0xebb00002 },
        .{ .{ .op = .sbc, .d = 1, .a = 1, .b = 3 }, 0xeb610103 },
        .{ .{ .op = .adc, .d = 1, .a = 1, .b = 3 }, 0xeb410103 },
        .{ .{ .op = .rsb, .d = 0, .a = 0, .imm = 0 }, 0xf1c00000 },
        .{ .{ .op = .tst, .a = 0, .imm = 1 }, 0xf0100f01 },
        .{ .{ .op = .cmp, .a = 8, .imm = 1 }, 0xf1b80f01 },
        .{ .{ .op = .orn, .d = 0, .a = 1, .b = 2 }, 0xea610002 },
        .{ .{ .op = .movw, .d = 0, .imm = 0x1234 }, 0xf2412034 },
        .{ .{ .op = .movt, .d = 0, .imm = 0x5678 }, 0xf2c56078 },
        .{ .{ .op = .shift, .sh = .lsr, .d = 0, .a = 1, .b = 2 }, 0xfa21f002 },
        .{ .{ .op = .mov, .sh = .asr, .shift = 31, .d = 1, .b = 0 }, 0xea4f71e0 },
        .{ .{ .op = .mul, .d = 0, .a = 1, .b = 2 }, 0xfb01f002 },
        .{ .{ .op = .mla, .d = 0, .a = 1, .b = 2, .c = 3 }, 0xfb013002 },
        .{ .{ .op = .mls, .d = 0, .a = 1, .b = 2, .c = 3 }, 0xfb013012 },
        .{ .{ .op = .umull, .d = 0, .c = 1, .a = 2, .b = 3 }, 0xfba20103 },
        .{ .{ .op = .udiv, .d = 0, .a = 0, .b = 1 }, 0xfbb0f0f1 },
        .{ .{ .op = .sdiv, .d = 0, .a = 0, .b = 1 }, 0xfb90f0f1 },
        .{ .{ .op = .clz, .d = 0, .a = 0 }, 0xfab0f080 },
        .{ .{ .op = .rbit, .d = 0, .a = 0 }, 0xfa90f0a0 },
        .{ .{ .op = .rev, .d = 0, .a = 8 }, 0xfa98f088 },
        .{ .{ .op = .uxtb, .d = 8, .a = 0 }, 0xfa5ff880 },
        .{ .{ .op = .ldr, .d = 8, .a = 1, .imm = 4 }, 0xf8d18004 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .imm = -4 }, 0xf8510c04 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .b = 2, .shift = 2 }, 0xf8510022 },
        .{ .{ .op = .ldrs, .ty = .i16, .d = 0, .a = 1, .imm = 2 }, 0xf9b10002 },
        .{ .{ .op = .str, .ty = .i8, .d = 8, .a = 1 }, 0xf8818000 },
        .{ .{ .op = .ldrex, .d = 0, .a = 1 }, 0xe8510f00 },
        .{ .{ .op = .strex, .b = 2, .d = 0, .a = 1 }, 0xe8410200 },
        .{ .{ .op = .ldrex, .ty = .i8, .d = 0, .a = 1 }, 0xe8d10f4f },
        .{ .{ .op = .strex, .ty = .i16, .b = 2, .d = 0, .a = 1 }, 0xe8c10f52 },
        .{ .{ .op = .dmb }, 0xf3bf8f5b },
        .{ .{ .op = .bl }, 0xf7fffffe },
        .{ .{ .op = .tail }, 0xf7ffbffe },
        .{ .{ .op = .vadd, .ty = .f32, .d = vec, .a = vec, .b = vec + 1 }, 0xee300a01 },
        .{ .{ .op = .mrc_tp, .d = 0 }, 0xee1d0f70 },
    };
    for (wide) |x| try expect(x[0], thumb, &halves(x[1]));
    const short = [_]struct { M, u16 }{
        .{ .{ .op = .mov, .d = 0, .b = 1 }, 0x4608 },
        .{ .{ .op = .mov, .d = sp, .b = 7 }, 0x46bd },
        .{ .{ .op = .add, .d = 0, .a = 0, .b = 8 }, 0x4440 },
        .{ .{ .op = .sub, .d = sp, .a = sp, .imm = 16 }, 0xb084 },
        .{ .{ .op = .cmp, .a = 0, .imm = 10 }, 0x280a },
        .{ .{ .op = .cmp, .a = 0, .b = 1 }, 0x4288 },
        .{ .{ .op = .uxtb, .d = 0, .a = 1 }, 0xb2c8 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .imm = 4 }, 0x6848 },
        .{ .{ .op = .ldr, .d = 0, .a = sp, .imm = 4 }, 0x9801 },
        .{ .{ .op = .str, .ty = .i8, .d = 0, .a = 1 }, 0x7008 },
        .{ .{ .op = .ldr, .ty = .i16, .d = 0, .a = 1, .imm = 2 }, 0x8848 },
        .{ .{ .op = .push, .imm = 0x4080 }, 0xb580 },
        .{ .{ .op = .pop, .imm = 0x8080 }, 0xbd80 },
        .{ .{ .op = .bx, .a = lr }, 0x4770 },
        .{ .{ .op = .blx, .a = 3 }, 0x4798 },
    };
    for (short) |x| try expect(x[0], thumb, &.{ @truncate(x[1]), @truncate(x[1] >> 8) });
    // it ne; mov.w r0, #1
    try expect(.{ .op = .mov, .cc = .ne, .d = 0, .imm = 1 }, thumb, &.{ 0x18, 0xbf, 0x4f, 0xf0, 0x01, 0x00 });
    try expectTo(.{ .op = .b }, 0, thumb, &halves(0xf7ffbffe));
    try expectTo(.{ .op = .b }, 4, thumb, &halves(0xf000b800));
    try expectTo(.{ .op = .b, .cc = .ne }, 0, thumb, &halves(0xf47faffe));
    try expectTo(.{ .op = .b, .cc = .eq }, 0x104, thumb, &halves(0xf0008080));
}

test "Thumb halves of ARMv6-M" {
    const t1: Isa = .{ .thumb = true, .thumb1 = true };
    const t = [_]struct { M, u16 }{
        .{ .{ .op = .mov, .s = true, .d = 3, .imm = 255 }, 0x23ff },
        .{ .{ .op = .mov, .d = 12, .b = 3 }, 0x469c },
        .{ .{ .op = .mov, .d = 0, .b = 1 }, 0x4608 },
        .{ .{ .op = .mov, .d = sp, .b = 7 }, 0x46bd },
        .{ .{ .op = .mov, .s = true, .sh = .lsl, .shift = 4, .d = 0, .b = 1 }, 0x0108 },
        .{ .{ .op = .mov, .s = true, .sh = .lsr, .shift = 31, .d = 2, .b = 3 }, 0x0fda },
        .{ .{ .op = .mov, .s = true, .sh = .asr, .shift = 1, .d = 2, .b = 3 }, 0x105a },
        .{ .{ .op = .mvn, .s = true, .d = 0, .b = 1 }, 0x43c8 },
        .{ .{ .op = .rsb, .s = true, .d = 0, .a = 1, .imm = 0 }, 0x4248 },
        .{ .{ .op = .add, .s = true, .d = 0, .a = 1, .b = 2 }, 0x1888 },
        .{ .{ .op = .sub, .s = true, .d = 0, .a = 1, .b = 2 }, 0x1a88 },
        .{ .{ .op = .add, .s = true, .d = 0, .a = 1, .imm = 7 }, 0x1dc8 },
        .{ .{ .op = .sub, .s = true, .d = 0, .a = 1, .imm = 1 }, 0x1e48 },
        .{ .{ .op = .add, .s = true, .d = 4, .a = 4, .imm = 200 }, 0x34c8 },
        .{ .{ .op = .sub, .s = true, .d = 4, .a = 4, .imm = 200 }, 0x3cc8 },
        .{ .{ .op = .add, .d = 0, .a = 0, .b = sp }, 0x4468 },
        .{ .{ .op = .add, .d = sp, .a = sp, .b = 3 }, 0x449d },
        .{ .{ .op = .add, .d = 1, .a = 1, .b = pc }, 0x4479 },
        .{ .{ .op = .add, .d = 7, .a = sp, .imm = 8 }, 0xaf02 },
        .{ .{ .op = .add, .d = sp, .a = sp, .imm = 508 }, 0xb07f },
        .{ .{ .op = .sub, .d = sp, .a = sp, .imm = 16 }, 0xb084 },
        .{ .{ .op = .@"and", .s = true, .d = 0, .a = 0, .b = 1 }, 0x4008 },
        .{ .{ .op = .eor, .s = true, .d = 0, .a = 0, .b = 1 }, 0x4048 },
        .{ .{ .op = .shift, .sh = .lsl, .s = true, .d = 0, .a = 0, .b = 1 }, 0x4088 },
        .{ .{ .op = .shift, .sh = .lsr, .s = true, .d = 0, .a = 0, .b = 1 }, 0x40c8 },
        .{ .{ .op = .shift, .sh = .asr, .s = true, .d = 0, .a = 0, .b = 1 }, 0x4108 },
        .{ .{ .op = .adc, .s = true, .d = 1, .a = 1, .b = 3 }, 0x4159 },
        .{ .{ .op = .sbc, .s = true, .d = 1, .a = 1, .b = 3 }, 0x4199 },
        .{ .{ .op = .orr, .s = true, .d = 1, .a = 1, .b = 3 }, 0x4319 },
        .{ .{ .op = .mul, .s = true, .d = 0, .a = 0, .b = 1 }, 0x4348 },
        .{ .{ .op = .bic, .s = true, .d = 0, .a = 0, .b = 1 }, 0x4388 },
        .{ .{ .op = .tst, .a = 0, .b = 1 }, 0x4208 },
        .{ .{ .op = .cmn, .a = 0, .b = 1 }, 0x42c8 },
        .{ .{ .op = .cmp, .a = 0, .b = 1 }, 0x4288 },
        .{ .{ .op = .cmp, .a = sp, .b = 1 }, 0x458d },
        .{ .{ .op = .cmp, .a = 5, .imm = 255 }, 0x2dff },
        .{ .{ .op = .sxth, .d = 0, .a = 1 }, 0xb208 },
        .{ .{ .op = .sxtb, .d = 0, .a = 1 }, 0xb248 },
        .{ .{ .op = .uxth, .d = 0, .a = 1 }, 0xb288 },
        .{ .{ .op = .uxtb, .d = 0, .a = 1 }, 0xb2c8 },
        .{ .{ .op = .rev, .d = 0, .a = 1 }, 0xba08 },
        .{ .{ .op = .str, .d = 0, .a = 1, .b = 2 }, 0x5088 },
        .{ .{ .op = .str, .ty = .i16, .d = 0, .a = 1, .b = 2 }, 0x5288 },
        .{ .{ .op = .str, .ty = .i8, .d = 0, .a = 1, .b = 2 }, 0x5488 },
        .{ .{ .op = .ldrs, .ty = .i8, .d = 0, .a = 1, .b = 2 }, 0x5688 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .b = 2 }, 0x5888 },
        .{ .{ .op = .ldr, .ty = .i16, .d = 0, .a = 1, .b = 2 }, 0x5a88 },
        .{ .{ .op = .ldr, .ty = .i8, .d = 0, .a = 1, .b = 2 }, 0x5c88 },
        .{ .{ .op = .ldrs, .ty = .i16, .d = 0, .a = 1, .b = 2 }, 0x5e88 },
        .{ .{ .op = .ldr, .d = 0, .a = 1, .imm = 124 }, 0x6fc8 },
        .{ .{ .op = .str, .d = 0, .a = 1, .imm = 4 }, 0x6048 },
        .{ .{ .op = .ldr, .ty = .i8, .d = 0, .a = 1, .imm = 31 }, 0x7fc8 },
        .{ .{ .op = .str, .ty = .i16, .d = 0, .a = 1, .imm = 2 }, 0x8048 },
        .{ .{ .op = .ldr, .d = 2, .a = sp, .imm = 1020 }, 0x9aff },
        .{ .{ .op = .str, .d = 2, .a = sp, .imm = 4 }, 0x9201 },
        .{ .{ .op = .push, .imm = 0x40f0 }, 0xb5f0 },
        .{ .{ .op = .pop, .imm = 0x80f0 }, 0xbdf0 },
        .{ .{ .op = .bx, .a = lr }, 0x4770 },
        .{ .{ .op = .blx, .a = 3 }, 0x4798 },
        .{ .{ .op = .udf }, 0xde00 },
    };
    for (t) |x| try expect(x[0], t1, &.{ @truncate(x[1]), @truncate(x[1] >> 8) });
    try expectTo(.{ .op = .lit, .d = 1 }, 8, t1, &.{ 0x02, 0x49 }); // ldr r1, [pc, #8]
    try expectTo(.{ .op = .b }, 0, t1, &.{ 0xfe, 0xe7 });
    try expectTo(.{ .op = .b, .cc = .ne }, 0, t1, &.{ 0xfe, 0xd1 });
    try expectTo(.{ .op = .b, .cc = .eq }, 258, t1, &.{ 0x7f, 0xd0 });
    try expect(.{ .op = .bl }, t1, &halves(0xf7fffffe));
    try expect(.{ .op = .dmb }, t1, &halves(0xf3bf8f5b));
    try expect(.{ .op = .udiv, .d = 0, .a = 0, .b = 1 }, .{ .thumb = true, .thumb1 = true, .base8 = true }, &halves(0xfbb0f0f1));
    // What there is not.
    for ([_]M{
        .{ .op = .mov, .d = 0, .imm = 1 }, // it sets the flags
        .{ .op = .mov, .s = true, .d = 0, .imm = 256 },
        .{ .op = .mov, .s = true, .d = 8, .imm = 1 },
        .{ .op = .add, .s = true, .d = 0, .a = 1, .imm = 8 },
        .{ .op = .@"and", .s = true, .d = 0, .a = 1, .b = 2 },
        .{ .op = .add, .s = true, .d = 0, .a = 1, .b = 8 },
        .{ .op = .ldr, .d = 0, .a = 1, .imm = 128 },
        .{ .op = .ldr, .d = 0, .a = 1, .imm = 2 },
        .{ .op = .ldr, .ty = .i8, .d = 0, .a = sp },
        .{ .op = .ldrs, .ty = .i8, .d = 0, .a = 1 },
        .{ .op = .udiv, .d = 0, .a = 0, .b = 1 },
        .{ .op = .clz, .d = 0, .a = 0 },
        .{ .op = .mov, .cc = .ne, .d = 0, .b = 1 },
        .{ .op = .pop, .imm = 0x4010 },
    }) |m| try std.testing.expectError(error.Unsupported, encode(m, 0, t1));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .b, .cc = .eq }, 260, t1));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .b }, 2052, t1));
}
