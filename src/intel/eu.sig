//! Intel execution unit (EU) instructions: the encoder, the decoder and a
//! disassembler for Gen8 (Broadwell), Gen9 and 9.5 (Skylake and after),
//! Gen11 (Ice Lake) and Gen12 Xe-LP (Tiger Lake, Rocket, Alder, Raptor).
//!
//! One instruction is 16 bytes (the compacted 8-byte forms are neither made
//! nor read). `Inst` is the same for every generation; `encode` and
//! `decode` are one function, `layout`, run in two directions, so a field
//! cannot be written in one place and read from another.
//!
//! Sources: Intel's PRMs ("EU Instruction Set", Broadwell to Tiger Lake)
//! and Mesa's brw_inst.h/brw_reg_type.c (MIT) for the field positions. The
//! check is independent of both: eu_vectors.txt holds instructions made by
//! Intel's own compiler and assembler (IGC 1.0.17537, iga64), and the tests
//! need the same bytes and the same text (tools and versions are named
//! there).
//!
//! The text is iga64's, single spaced, floats as their bits.

const std = @import("std");

pub const Gen = enum(u8) { gen8, gen9, gen11, gen12 };

/// Operand types; the numbers are Gen12's: size (log2 of the bytes) in
/// bits 0..1, signed 4, float 8. The last three are packed immediates.
pub const Type = enum(u4) {
    ub = 0,
    uw = 1,
    ud = 2,
    uq = 3,
    b = 4,
    w = 5,
    d = 6,
    q = 7,
    hf = 9,
    f = 10,
    df = 11,
    /// eight 4-bit unsigned, eight 4-bit signed, four 8-bit float immediates
    uv = 12,
    v = 13,
    vf = 14,

    pub fn bytes(t: Type) u8 {
        return switch (t) {
            .ub, .b => 1,
            .uw, .w, .hf => 2,
            .ud, .d, .f, .uv, .v, .vf => 4,
            .uq, .q, .df => 8,
        };
    }
    pub fn isFloat(t: Type) bool {
        return switch (t) {
            .hf, .f, .df, .vf => true,
            else => false,
        };
    }
    pub fn isSigned(t: Type) bool {
        return switch (t) {
            .b, .w, .d, .q, .v => true,
            else => false,
        };
    }
};

/// The numbers are Gen8's to Gen11's opcodes; Gen12 moved those below 32 up
/// by 96 and put `sync` at 1.
pub const Op = enum(u8) {
    illegal = 0,
    mov = 1,
    sel = 2,
    not = 4,
    @"and" = 5,
    @"or" = 6,
    xor = 7,
    shr = 8,
    shl = 9,
    asr = 12,
    ror = 14,
    rol = 15,
    cmp = 16,
    csel = 18,
    bfrev = 23,
    bfe = 24,
    jmpi = 32,
    @"if" = 34,
    @"else" = 36,
    endif = 37,
    @"while" = 39,
    @"break" = 40,
    cont = 41,
    halt = 42,
    goto = 46,
    join = 47,
    wait = 48,
    send = 49,
    sends = 51,
    math = 56,
    add = 64,
    mul = 65,
    avg = 66,
    frc = 67,
    rndu = 68,
    rndd = 69,
    rnde = 70,
    rndz = 71,
    mac = 72,
    mach = 73,
    lzd = 74,
    fbh = 75,
    fbl = 76,
    cbit = 77,
    addc = 78,
    subb = 79,
    dp4a = 88,
    mad = 91,
    nop = 126,
    sync = 129,
};

const Form = enum { none, one, two, three, branch1, branch2, jump, send, sends, sync, wait };

pub fn form(op: Op) Form {
    return switch (op) {
        .illegal, .nop => .none,
        .mov, .not, .bfrev, .frc, .rndu, .rndd, .rnde, .rndz, .lzd, .fbh, .fbl, .cbit => .one,
        .sel, .@"and", .@"or", .xor, .shr, .shl, .asr, .ror, .rol, .cmp, .add, .mul, .avg, .mac, .mach, .addc, .subb, .math => .two,
        .csel, .bfe, .dp4a, .mad => .three,
        .endif, .@"while", .join => .branch1,
        .@"if", .@"else", .@"break", .cont, .halt, .goto => .branch2,
        .jmpi => .jump,
        .send => .send,
        .sends => .sends,
        .sync => .sync,
        .wait => .wait,
    };
}

/// Conditional modifiers (compares, and sel's min and max).
pub const Cond = struct {
    pub const none: u4 = 0;
    pub const eq: u4 = 1;
    pub const ne: u4 = 2;
    pub const gt: u4 = 3;
    pub const ge: u4 = 4;
    pub const lt: u4 = 5;
    pub const le: u4 = 6;
};

/// math's functions (the condition modifier's field).
pub const Math = struct {
    pub const inv: u4 = 1;
    pub const log: u4 = 2;
    pub const exp: u4 = 3;
    pub const sqt: u4 = 4;
    pub const rsqt: u4 = 5;
    pub const sin: u4 = 6;
    pub const cos: u4 = 7;
};

/// sync's functions (the same field).
pub const Sync = struct {
    pub const nop: u4 = 0;
    pub const allrd: u4 = 2;
    pub const allwr: u4 = 3;
    pub const bar: u4 = 14;
};

/// Predicate controls: normal, and the group ones (any8h: a channel runs
/// when any of its group of 8 has the flag).
pub const Pred = struct {
    pub const none: u4 = 0;
    pub const normal: u4 = 1;
    pub const any8h: u4 = 8;
    pub const all8h: u4 = 9;
    pub const any16h: u4 = 10;
    pub const all16h: u4 = 11;
};

/// Shared functions a send talks to.
pub const Sfid = struct {
    pub const gateway: u4 = 3;
    pub const spawner: u4 = 7;
    pub const dc0: u4 = 10;
    pub const dc1: u4 = 12;
};

pub const File = enum(u2) { arf = 0, grf = 1, imm = 3 };

/// Architecture registers' numbers.
pub const Arf = struct {
    pub const null_: u8 = 0x00;
    pub const a0: u8 = 0x10;
    pub const acc0: u8 = 0x20;
    pub const f0: u8 = 0x30;
    pub const ce0: u8 = 0x40;
    pub const sr0: u8 = 0x70;
    pub const cr0: u8 = 0x80;
    pub const n0: u8 = 0x90;
    pub const ip: u8 = 0xa0;
};

/// A source's region, as encoded: vertical stride (0: 0, 1..6: 1..32,
/// 15: VxH), width (log2), horizontal stride (0: 0, 1..3: 1, 2, 4).
pub const Region = struct {
    vs: u4,
    w: u3,
    hs: u2,

    /// <0;1,0>: one element for every channel
    pub const scalar = Region{ .vs = 0, .w = 0, .hs = 0 };
    /// <8;8,1>
    pub const v8 = Region{ .vs = 4, .w = 3, .hs = 1 };
    /// <16;8,2>, <32;8,4>: every second or fourth element
    pub const v8s2 = Region{ .vs = 5, .w = 3, .hs = 2 };
    pub const v8s4 = Region{ .vs = 6, .w = 3, .hs = 3 };
    /// <1,0>: each channel its own address register
    pub const vxh = Region{ .vs = 15, .w = 0, .hs = 0 };

    pub fn isScalar(g: Region) bool {
        return g.vs == 0 and g.w == 0 and g.hs == 0;
    }
};

pub const Operand = struct {
    file: File = .arf,
    ty: Type = .ud,
    nr: u8 = 0,
    /// in bytes
    sub: u8 = 0,
    /// a destination uses only hs
    region: Region = Region.scalar,
    neg: bool = false,
    abs: bool = false,
    /// r[a0.sub/2, off]: the address register's subregister in `sub`
    indirect: bool = false,
    off: i16 = 0,
    imm: u64 = 0,

    pub fn isNull(o: Operand) bool {
        return o.file == .arf and o.nr == 0;
    }
};

pub fn grf(nr: anytype, ty: Type, region: Region) Operand {
    return .{ .file = .grf, .nr = @intCast(nr), .ty = ty, .region = region };
}
/// A destination in whole registers (stride 1).
pub fn dstGrf(nr: anytype, ty: Type) Operand {
    return .{ .file = .grf, .nr = @intCast(nr), .ty = ty, .region = .{ .vs = 0, .w = 0, .hs = 1 } };
}
pub fn nullReg(ty: Type) Operand {
    return .{ .file = .arf, .nr = 0, .ty = ty, .region = .{ .vs = 0, .w = 0, .hs = 1 } };
}
pub fn arf(nr: u8, sub: u8, ty: Type, region: Region) Operand {
    return .{ .file = .arf, .nr = nr, .sub = sub, .ty = ty, .region = region };
}
pub fn immUd(x: u32) Operand {
    return .{ .file = .imm, .ty = .ud, .imm = x };
}
pub fn immD(x: i32) Operand {
    return .{ .file = .imm, .ty = .d, .imm = @as(u32, @bitCast(x)) };
}
/// A 16-bit immediate, which the hardware wants in both halves.
pub fn immUw(x: u16) Operand {
    return .{ .file = .imm, .ty = .uw, .imm = (@as(u32, x) << 16) | x };
}
pub fn immF(bits: u32) Operand {
    return .{ .file = .imm, .ty = .f, .imm = bits };
}

pub const Inst = struct {
    op: Op,
    /// log2 of the channels
    exec: u3 = 0,
    /// the first channel, in fours (M0, M4, M8, ...)
    group: u3 = 0,
    /// (W): every channel runs whatever the execution mask says
    nomask: bool = false,
    pred: u4 = 0,
    pred_inv: bool = false,
    /// the condition modifier; math's and sync's function
    cond: u4 = 0,
    sat: bool = false,
    /// f0.0, f0.1, f1.0, f1.1
    flag: u2 = 0,
    /// {AccWrEn}; on a branch, its branch control bit
    ctrl28: bool = false,
    /// before Gen12: 1 atomic, 2 switch, 3 no preemption
    thread: u2 = 0,
    /// before Gen12: NoDDClr (1), NoDDChk (2)
    dep: u2 = 0,
    /// Gen12's software scoreboard byte (Swsb)
    swsb: u8 = 0,
    dst: Operand = .{},
    src: [3]Operand = .{ .{}, .{}, .{} },
    /// branch distances in bytes, from this instruction
    jip: i32 = 0,
    uip: i32 = 0,
    // sends
    sfid: u4 = 0,
    desc: u32 = 0,
    /// the extended descriptor without the function and EOT (a split
    /// send's second payload's length at 6..9)
    ex_desc: u32 = 0,
    eot: bool = false,
};

/// Gen12's software scoreboard: how an instruction names what it waits for.
pub const Swsb = struct {
    /// wait for the in-order instruction `n` before this one (1..7)
    pub fn dist(n: u3) u8 {
        return n;
    }
    /// an out-of-order instruction (send, math) takes token `id`
    pub fn set(id: u4) u8 {
        return 0x40 | @as(u8, id);
    }
    /// wait until token `id`'s destination is written
    pub fn dst(id: u4) u8 {
        return 0x20 | @as(u8, id);
    }
    /// wait until token `id`'s sources are read
    pub fn src(id: u4) u8 {
        return 0x30 | @as(u8, id);
    }
    /// a distance with a token: on an out-of-order instruction the token is
    /// taken, on any other its destination is waited for
    pub fn both(n: u3, id: u4) u8 {
        return 0x80 | (@as(u8, n) << 4) | id;
    }

    pub const Mode = enum { none, set, dst, src };
    pub const Parts = struct { dist: u3 = 0, mode: Mode = .none, id: u4 = 0 };
    pub fn parts(x: u8, out_of_order: bool) Parts {
        const id: u4 = @truncate(x);
        if (x & 0x80 != 0) return .{ .dist = @truncate(x >> 4), .mode = if (out_of_order) .set else .dst, .id = id };
        return switch (x >> 4) {
            2 => .{ .mode = .dst, .id = id },
            3 => .{ .mode = .src, .id = id },
            4 => .{ .mode = .set, .id = id },
            else => .{ .dist = @truncate(x) },
        };
    }
};

/// Whether Gen12 runs `op` out of order (its results need a token).
pub fn outOfOrder(op: Op) bool {
    return op == .send or op == .sends or op == .math;
}

pub const Error = error{ Compacted, UnknownOpcode, BadField };

// ── The layout, in both directions ──────────────────────────────────────────

const Codec = struct {
    w: u128,
    gen: Gen,
    reading: bool,
    bad: bool = false,

    fn raw(c: *Codec, x: *u64, hi: u7, lo: u7) void {
        const n: u8 = @as(u8, hi - lo) + 1;
        const mask: u128 = (@as(u128, 1) << @intCast(n)) - 1;
        if (c.reading) {
            x.* = @intCast((c.w >> lo) & mask);
        } else {
            if (x.* > mask) c.bad = true;
            c.w |= (@as(u128, x.*) & mask) << lo;
        }
    }
    /// An unsigned integer or enum field.
    fn int(c: *Codec, comptime T: type, x: *T, hi: u7, lo: u7) void {
        var v: u64 = if (c.reading) 0 else x.*;
        c.raw(&v, hi, lo);
        if (c.reading) {
            if (v > std.math.maxInt(T)) c.bad = true else x.* = @intCast(v);
        }
    }
    fn flag(c: *Codec, x: *bool, at: u7) void {
        var v: u64 = @intFromBool(x.*);
        c.raw(&v, at, at);
        if (c.reading) x.* = v != 0;
    }
    /// A constant the hardware wants there (checked when reading only
    /// where `must`).
    fn put(c: *Codec, v: u64, hi: u7, lo: u7) void {
        if (c.reading) return;
        var x = v;
        c.raw(&x, hi, lo);
    }
    fn branch(c: *Codec, x: *i32, hi: u7, lo: u7) void {
        var v: u64 = @as(u32, @bitCast(x.*));
        c.raw(&v, hi, lo);
        if (c.reading) x.* = @bitCast(@as(u32, @intCast(v)));
    }
    fn is12(c: *const Codec) bool {
        return c.gen == .gen12;
    }

    fn typeNumber(c: *Codec, t: Type, is_imm: bool) u64 {
        switch (c.gen) {
            .gen12 => return switch (t) {
                .uv => 0,
                .v => 4,
                .vf => 8,
                .uq, .q, .df, .ub, .b => if (is_imm) c.wrong() else @backingInt(t),
                else => @backingInt(t),
            },
            .gen11 => return switch (t) {
                .ud => 0,
                .d => 1,
                .uw => 2,
                .w => 3,
                .ub => if (is_imm) c.wrong() else 4,
                .b => if (is_imm) c.wrong() else 5,
                .uv => 4,
                .v => 5,
                .uq => 6,
                .q => 7,
                .hf => 8,
                .f => 9,
                .vf => 8,
                .df => c.wrong(),
            },
            else => return switch (t) {
                .ud => 0,
                .d => 1,
                .uw => 2,
                .w => 3,
                .ub => if (is_imm) c.wrong() else 4,
                .b => if (is_imm) c.wrong() else 5,
                .uv => 4,
                .vf => 5,
                .v => 6,
                .f => 7,
                .uq => 8,
                .q => 9,
                .df => if (is_imm) 10 else 6,
                .hf => if (is_imm) 11 else 10,
            },
        }
    }
    fn wrong(c: *Codec) u64 {
        c.bad = true;
        return 0;
    }
    fn typ(c: *Codec, t: *Type, is_imm: bool, hi: u7, lo: u7) void {
        var v: u64 = if (c.reading) 0 else c.typeNumber(t.*, is_imm);
        c.raw(&v, hi, lo);
        if (!c.reading) return;
        for (std.enums.values(Type)) |x| {
            // (packed immediates only as immediates, bytes never)
            if ((x == .uv or x == .v or x == .vf) != (is_imm and x.bytes() == 4 and @backingInt(x) >= 12)) continue;
            const was = c.bad;
            const n = c.typeNumber(x, is_imm);
            const ok = !c.bad or was;
            c.bad = was;
            if (ok and n == v) {
                t.* = x;
                return;
            }
        }
        c.bad = true;
    }

    /// The register file of a source or destination: two bits before
    /// Gen12; on Gen12 one bit, and another that says "immediate".
    /// (With an indirect operand, `ia` its mode bit, that one bit belongs
    /// to the offset.)
    fn file(c: *Codec, x: *File, hi: u7, lo: u7, imm12: ?u7, bit12: u7, ia: ?u7, indirect: bool) void {
        if (c.is12()) {
            var im = x.* == .imm;
            if (imm12) |at| c.flag(&im, at) else im = false;
            if (im) {
                x.* = .imm;
                return;
            }
            if (if (c.reading) ia != null and (c.w >> ia.?) & 1 != 0 else indirect) {
                x.* = .grf;
                return;
            }
            var g = x.* == .grf;
            c.flag(&g, bit12);
            if (c.reading) x.* = if (g) .grf else .arf;
            return;
        }
        var v: u64 = @backingInt(x.*);
        c.raw(&v, hi, lo);
        if (c.reading) switch (v) {
            0 => x.* = .arf,
            1 => x.* = .grf,
            3 => x.* = .imm,
            else => c.bad = true,
        };
    }
};

fn opcodeNumber(gen: Gen, op: Op) u8 {
    const n = @backingInt(op);
    if (gen != .gen12) return n;
    if (op == .sync) return 1;
    if (op == .nop) return 96;
    return if (n > 0 and n < 32) n + 96 else n;
}

/// Whether the generation has the operation.
pub fn has(gen: Gen, op: Op) bool {
    return switch (op) {
        .sync, .dp4a => gen == .gen12,
        .wait => gen != .gen12,
        .sends => gen == .gen9 or gen == .gen11,
        .ror, .rol => gen == .gen11 or gen == .gen12,
        else => true,
    };
}

pub fn encode(gen: Gen, in: *const Inst) Error![4]u32 {
    if (!has(gen, in.op)) return error.UnknownOpcode;
    var c = Codec{ .w = 0, .gen = gen, .reading = false };
    var copy = in.*;
    layout(&c, &copy);
    if (c.bad) return error.BadField;
    return @bitCast(c.w);
}

pub fn decode(gen: Gen, words: [4]u32) Error!Inst {
    const n: u8 = @truncate(words[0] & 0x7f);
    if ((words[0] >> 29) & 1 != 0) return error.Compacted;
    const op = for (std.enums.values(Op)) |o| {
        if (has(gen, o) and opcodeNumber(gen, o) == n) break o;
    } else return error.UnknownOpcode;
    var in = Inst{ .op = op };
    var c = Codec{ .w = @bitCast(words), .gen = gen, .reading = true };
    layout(&c, &in);
    if (c.bad) return error.BadField;
    return in;
}

fn layout(c: *Codec, in: *Inst) void {
    c.put(opcodeNumber(c.gen, in.op), 6, 0);
    const f = form(in.op);
    if (f == .none) {
        if (c.is12()) c.int(u8, &in.swsb, 15, 8);
        return;
    }
    controls(c, in, f);
    switch (f) {
        .none => {},
        .one => {
            dest(c, &in.dst);
            source0(c, &in.src[0]);
        },
        .two => {
            dest(c, &in.dst);
            source0(c, &in.src[0]);
            // (math of one operand leaves src1 the null register)
            source1(c, &in.src[1]);
        },
        .three => if (c.gen == .gen8 or c.gen == .gen9) ternary16(c, in) else ternary1(c, in),
        .branch1, .branch2, .jump => flow(c, in, f),
        .send => if (c.is12()) send12(c, in) else send8(c, in),
        .sends => sends9(c, in),
        .sync => {
            // the null register, or a mask of tokens
            if (!c.reading and in.src[0].file != .imm) in.src[0] = .{};
            if (!c.reading and in.src[0].file == .imm) in.src[0].ty = .ud;
            var im = in.src[0].file == .imm;
            c.flag(&im, 46);
            if (im) {
                in.src[0].file = .imm;
                c.put(2, 43, 40);
                c.put(1, 48, 48);
                c.int(u64, &in.src[0].imm, 127, 96);
            } else c.put(1, 48, 48);
        },
        .wait => {
            if (!c.reading) {
                in.src[0] = arf(Arf.n0, 0, .ud, Region.scalar);
                in.dst = .{ .file = .arf, .nr = Arf.n0, .ty = .ud, .region = .{ .vs = 0, .w = 0, .hs = 1 } };
            }
            dest(c, &in.dst);
            source0(c, &in.src[0]);
        },
    }
}

fn controls(c: *Codec, in: *Inst, f: Form) void {
    const g12 = c.is12();
    var quarter: u64 = in.group >> 1;
    var nibble: u64 = in.group & 1;
    if (g12) {
        c.int(u8, &in.swsb, 15, 8);
        c.int(u3, &in.exec, 18, 16);
        c.raw(&nibble, 19, 19);
        c.raw(&quarter, 21, 20);
        c.int(u2, &in.flag, 23, 22);
        c.int(u4, &in.pred, 27, 24);
        c.flag(&in.pred_inv, 28);
        c.flag(&in.nomask, 31);
        if (f == .send) c.flag(&in.eot, 34) else c.flag(&in.sat, 34);
        if (f != .send) c.flag(&in.ctrl28, 33);
        if (f == .send) c.int(u4, &in.sfid, 95, 92) else if (f == .one or f == .two or f == .three or f == .sync) c.int(u4, &in.cond, 95, 92);
    } else {
        c.int(u2, &in.dep, 10, 9);
        c.raw(&nibble, 11, 11);
        c.raw(&quarter, 13, 12);
        c.int(u2, &in.thread, 15, 14);
        c.int(u4, &in.pred, 19, 16);
        c.flag(&in.pred_inv, 20);
        c.int(u3, &in.exec, 23, 21);
        if (f == .send or f == .sends) c.int(u4, &in.sfid, 27, 24) else c.int(u4, &in.cond, 27, 24);
        c.flag(&in.ctrl28, 28);
        c.flag(&in.sat, 31);
        c.int(u2, &in.flag, 33, 32);
        c.flag(&in.nomask, 34);
        if (f == .send or f == .sends) c.flag(&in.eot, 127);
    }
    if (c.reading) in.group = @intCast((quarter << 1) | nibble);
}

/// Bits of a register's number and byte, or of an address register and
/// its offset.
fn place(c: *Codec, o: *Operand, mode: u7, nr: [2]u7, sub: [2]u7, ia: [2]u7, off: [2]u7, off9: ?u7) void {
    c.flag(&o.indirect, mode);
    if (!o.indirect) {
        c.int(u8, &o.nr, nr[0], nr[1]);
        c.int(u8, &o.sub, sub[0], sub[1]);
        return;
    }
    // a0's subregister in words
    var s: u64 = o.sub >> 1;
    c.raw(&s, ia[0], ia[1]);
    var x: u64 = @as(u10, @bitCast(@as(i10, @truncate(o.off))));
    if (off9) |top| {
        var low = x & 0x1ff;
        var high = x >> 9;
        c.raw(&low, off[0], off[1]);
        c.raw(&high, top, top);
        x = (high << 9) | low;
    } else c.raw(&x, off[0], off[1]);
    if (c.reading) {
        o.sub = @intCast(s << 1);
        o.file = .grf;
        o.off = @as(i10, @bitCast(@as(u10, @intCast(x))));
    }
}

fn dest(c: *Codec, d: *Operand) void {
    if (c.is12()) {
        c.typ(&d.ty, false, 39, 36);
        c.file(&d.file, 0, 0, null, 50, 35, d.indirect);
        c.int(u2, &d.region.hs, 49, 48);
        place(c, d, 35, .{ 63, 56 }, .{ 55, 51 }, .{ 63, 60 }, .{ 59, 50 }, null);
    } else {
        c.file(&d.file, 36, 35, null, 0, null, false);
        c.typ(&d.ty, false, 40, 37);
        c.int(u2, &d.region.hs, 62, 61);
        place(c, d, 63, .{ 60, 53 }, .{ 52, 48 }, .{ 60, 57 }, .{ 56, 48 }, 47);
    }
}

fn immediate(c: *Codec, o: *Operand) void {
    if (o.ty.bytes() == 8) {
        if (c.is12()) {
            var hi = o.imm >> 32;
            var lo = o.imm & 0xffff_ffff;
            c.raw(&hi, 95, 64);
            c.raw(&lo, 127, 96);
            if (c.reading) o.imm = (hi << 32) | lo;
        } else c.raw(&o.imm, 127, 64);
    } else c.raw(&o.imm, 127, 96);
}

fn source0(c: *Codec, o: *Operand) void {
    if (c.is12()) {
        c.file(&o.file, 0, 0, 46, 66, 80, o.indirect);
        c.typ(&o.ty, o.file == .imm, 43, 40);
        if (o.file == .imm) return immediate(c, o);
        c.flag(&o.neg, 45);
        c.flag(&o.abs, 44);
        c.int(u4, &o.region.vs, 87, 84);
        c.int(u3, &o.region.w, 83, 81);
        c.int(u2, &o.region.hs, 65, 64);
        place(c, o, 80, .{ 79, 72 }, .{ 71, 67 }, .{ 79, 76 }, .{ 75, 66 }, null);
    } else {
        c.file(&o.file, 42, 41, null, 0, null, false);
        c.typ(&o.ty, o.file == .imm, 46, 43);
        if (o.file == .imm) return immediate(c, o);
        c.flag(&o.neg, 78);
        c.flag(&o.abs, 77);
        c.int(u4, &o.region.vs, 88, 85);
        c.int(u3, &o.region.w, 84, 82);
        c.int(u2, &o.region.hs, 81, 80);
        place(c, o, 79, .{ 76, 69 }, .{ 68, 64 }, .{ 76, 73 }, .{ 72, 64 }, 95);
    }
}

fn source1(c: *Codec, o: *Operand) void {
    if (c.is12()) {
        c.file(&o.file, 0, 0, 47, 98, 112, o.indirect);
        c.typ(&o.ty, o.file == .imm, 91, 88);
        if (o.file == .imm) return immediate(c, o);
        c.flag(&o.neg, 121);
        c.flag(&o.abs, 120);
        c.int(u4, &o.region.vs, 119, 116);
        c.int(u3, &o.region.w, 115, 113);
        c.int(u2, &o.region.hs, 97, 96);
        place(c, o, 112, .{ 111, 104 }, .{ 103, 99 }, .{ 111, 108 }, .{ 107, 98 }, null);
    } else {
        c.file(&o.file, 90, 89, null, 0, null, false);
        c.typ(&o.ty, o.file == .imm, 94, 91);
        if (o.file == .imm) return immediate(c, o);
        c.flag(&o.neg, 110);
        c.flag(&o.abs, 109);
        c.int(u4, &o.region.vs, 120, 117);
        c.int(u3, &o.region.w, 116, 114);
        c.int(u2, &o.region.hs, 113, 112);
        place(c, o, 111, .{ 108, 101 }, .{ 100, 96 }, .{ 108, 105 }, .{ 104, 96 }, 121);
    }
}

/// Three sources before Gen11: "align16", whose sources are a whole vector
/// (swizzle xyzw) or one dword for every channel (rep_ctrl). As a region a
/// vector is <2;1> in iga's words, here v8.
fn ternary16(c: *Codec, in: *Inst) void {
    c.put(1, 8, 8);
    const types = [_]Type{ .f, .d, .ud, .df, .hf };
    const one = struct {
        fn ty(cc: *Codec, t: *Type, hi: u7, lo: u7) void {
            var v: u64 = 0;
            if (!cc.reading) {
                v = for (types, 0..) |x, ix| {
                    if (x == t.*) break ix;
                } else cc.wrong();
            }
            cc.raw(&v, hi, lo);
            if (cc.reading) {
                if (v < types.len) t.* = types[@intCast(v)] else cc.bad = true;
            }
        }
        fn src(cc: *Codec, o: *Operand, base: u7, nr: u7, neg: u7) void {
            if (!cc.reading and o.file != .grf) cc.bad = true;
            o.file = .grf;
            var rep = o.region.isScalar();
            cc.flag(&rep, base);
            cc.put(0xe4, base + 8, base + 1);
            var dw: u64 = o.sub >> 2;
            cc.raw(&dw, base + 11, base + 9);
            if (cc.reading) {
                o.region = if (rep) Region.scalar else Region.v8;
                o.sub = @intCast(dw << 2);
            }
            cc.int(u8, &o.nr, nr + 7, nr);
            cc.flag(&o.neg, neg);
            cc.flag(&o.abs, neg - 1);
        }
    };
    one.ty(c, &in.dst.ty, 48, 46);
    one.ty(c, &in.src[0].ty, 45, 43);
    in.src[1].ty = in.src[0].ty;
    in.src[2].ty = in.src[0].ty;
    in.dst.file = .grf;
    in.dst.region = .{ .vs = 0, .w = 0, .hs = 1 };
    c.int(u8, &in.dst.nr, 63, 56);
    var dw: u64 = in.dst.sub >> 2;
    c.raw(&dw, 55, 53);
    in.dst.sub = @intCast(dw << 2);
    c.put(0xf, 52, 49); // every component written
    one.src(c, &in.src[0], 64, 76, 38);
    one.src(c, &in.src[1], 85, 97, 40);
    one.src(c, &in.src[2], 106, 118, 42);
}

/// Three sources from Gen11 on: "align1".
fn ternary1(c: *Codec, in: *Inst) void {
    const g12 = c.is12();
    const Fn = struct {
        fn ty(cc: *Codec, t: *Type, float: bool, hi: u7, lo: u7) void {
            const list12 = [_]Type{ .ub, .uw, .ud, .uq, .b, .w, .d, .q };
            const list12f = [_]?Type{ null, .hf, .f, .df };
            const list11 = [_]Type{ .ud, .d, .uw, .w, .ub, .b };
            const list11f = [_]?Type{ .hf, .f };
            var v: u64 = 0;
            if (!cc.reading) {
                v = 99;
                if (cc.gen == .gen12) {
                    if (float) {
                        for (list12f, 0..) |x, ix| if (x) |y| if (y == t.*) {
                            v = ix;
                        };
                    } else for (list12, 0..) |x, ix| if (x == t.*) {
                        v = ix;
                    };
                } else if (float) {
                    for (list11f, 0..) |x, ix| if (x.? == t.*) {
                        v = ix;
                    };
                } else for (list11, 0..) |x, ix| if (x == t.*) {
                    v = ix;
                };
                if (v == 99) v = cc.wrong();
            }
            cc.raw(&v, hi, lo);
            if (!cc.reading) return;
            const got: ?Type = if (cc.gen == .gen12)
                (if (float) (if (v < 4) list12f[@intCast(v)] else null) else list12[@intCast(v)])
            else if (float) (if (v < 2) list11f[@intCast(v)] else null) else (if (v < 6) list11[@intCast(v)] else null);
            if (got) |x| t.* = x else cc.bad = true;
        }
        /// strides: the vertical one's two bits as Region's number
        fn vs(cc: *Codec, o: *Operand) u64 {
            return switch (o.region.vs) {
                0 => 0,
                1 => if (cc.gen == .gen12) 1 else cc.wrong(),
                2 => if (cc.gen == .gen12) cc.wrong() else 1,
                3 => 2,
                4 => 3,
                else => cc.wrong(),
            };
        }
        fn fromVs(cc: *Codec, o: *Operand, v: u64) void {
            o.region.vs = switch (v) {
                0 => 0,
                1 => if (cc.gen == .gen12) 1 else 2,
                2 => 3,
                else => 4,
            };
            // the width follows from the two strides
            const h: u4 = if (o.region.hs == 0) 0 else o.region.hs - 1;
            o.region.w = if (o.region.vs > h) @intCast(o.region.vs - 1 - h) else 0;
            if (o.region.hs == 0) o.region.w = 0;
        }
    };
    var float = in.dst.ty.isFloat();
    if (g12) c.flag(&float, 39) else c.flag(&float, 35);
    Fn.ty(c, &in.dst.ty, float, if (g12) 38 else 48, if (g12) 36 else 46);
    c.int(u8, &in.dst.nr, 63, 56);
    // (the destination's byte in eights, its stride 1 or 2 in one bit)
    var dsub: u64 = in.dst.sub >> 3;
    if (!c.reading and in.dst.sub & 7 != 0) c.bad = true;
    c.raw(&dsub, 55, 54);
    var acc_or_grf = if (g12) in.dst.file == .grf else in.dst.file == .arf;
    c.flag(&acc_or_grf, if (g12) 50 else 36);
    var hs: u64 = if (in.dst.region.hs == 2) 1 else 0;
    c.raw(&hs, if (g12) 48 else 49, if (g12) 48 else 49);
    if (c.reading) {
        in.dst.sub = @intCast(dsub << 3);
        in.dst.file = if (acc_or_grf == g12) .grf else .arf;
        in.dst.region = .{ .vs = 0, .w = 0, .hs = if (hs == 1) 2 else 1 };
    }
    // source 0: a register or a 16-bit immediate
    const s0 = &in.src[0];
    Fn.ty(c, &s0.ty, float, if (g12) 42 else 66, if (g12) 40 else 64);
    if (g12) c.file(&s0.file, 0, 0, 46, 66, null, false) else {
        var im = s0.file == .imm;
        c.flag(&im, 43);
        s0.file = if (im) .imm else .grf;
    }
    if (s0.file == .imm) {
        s0.imm &= 0xffff;
        if (g12) c.raw(&s0.imm, 79, 64) else c.raw(&s0.imm, 82, 67);
        if (c.reading) s0.imm |= s0.imm << 16;
    } else {
        c.int(u8, &s0.nr, if (g12) 79 else 83, if (g12) 72 else 76);
        c.int(u8, &s0.sub, if (g12) 71 else 75, if (g12) 67 else 71);
        c.int(u2, &s0.region.hs, if (g12) 65 else 70, if (g12) 64 else 69);
        var v = if (c.reading) 0 else Fn.vs(c, s0);
        if (g12) {
            var hi = v >> 1;
            var lo = v & 1;
            c.raw(&hi, 43, 43);
            c.raw(&lo, 35, 35);
            v = (hi << 1) | lo;
        } else c.raw(&v, 68, 67);
        if (c.reading) Fn.fromVs(c, s0, v);
        c.flag(&s0.neg, if (g12) 45 else 38);
        c.flag(&s0.abs, if (g12) 44 else 37);
    }
    // source 1: a register
    const s1 = &in.src[1];
    Fn.ty(c, &s1.ty, float, if (g12) 90 else 87, if (g12) 88 else 85);
    var one = if (g12) s1.file == .grf else s1.file == .arf;
    c.flag(&one, if (g12) 98 else 44);
    if (c.reading) s1.file = if (one == g12) .grf else .arf;
    c.int(u8, &s1.nr, if (g12) 111 else 104, if (g12) 104 else 97);
    c.int(u8, &s1.sub, if (g12) 103 else 96, if (g12) 99 else 92);
    c.int(u2, &s1.region.hs, if (g12) 97 else 91, if (g12) 96 else 90);
    {
        var v = if (c.reading) 0 else Fn.vs(c, s1);
        if (g12) {
            var hi = v >> 1;
            var lo = v & 1;
            c.raw(&hi, 91, 91);
            c.raw(&lo, 83, 83);
            v = (hi << 1) | lo;
        } else c.raw(&v, 89, 88);
        if (c.reading) Fn.fromVs(c, s1, v);
    }
    c.flag(&s1.neg, if (g12) 87 else 40);
    c.flag(&s1.abs, if (g12) 86 else 39);
    // source 2: a register (its vertical stride is implied) or an immediate
    const s2 = &in.src[2];
    Fn.ty(c, &s2.ty, float, if (g12) 82 else 108, if (g12) 80 else 106);
    if (g12) c.file(&s2.file, 0, 0, 47, 114, null, false) else {
        var im = s2.file == .imm;
        c.flag(&im, 45);
        s2.file = if (im) .imm else .grf;
    }
    if (s2.file == .imm) {
        s2.imm &= 0xffff;
        if (g12) c.raw(&s2.imm, 127, 112) else c.raw(&s2.imm, 124, 109);
        if (c.reading) s2.imm |= s2.imm << 16;
    } else {
        c.int(u8, &s2.nr, if (g12) 127 else 125, if (g12) 120 else 118);
        c.int(u8, &s2.sub, if (g12) 119 else 117, if (g12) 115 else 113);
        c.int(u2, &s2.region.hs, if (g12) 113 else 112, if (g12) 112 else 111);
        if (c.reading) s2.region = switch (s2.region.hs) {
            0 => Region.scalar,
            1 => Region.v8,
            2 => Region.v8s2,
            3 => Region.v8s4,
        };
        c.flag(&s2.neg, if (g12) 85 else 42);
        c.flag(&s2.abs, if (g12) 84 else 41);
    }
}

fn flow(c: *Codec, in: *Inst, f: Form) void {
    if (c.is12()) {
        c.put(1, 46, 46);
        c.branch(&in.jip, 127, 96);
        if (f == .branch2) {
            c.put(1, 47, 47);
            c.branch(&in.uip, 95, 64);
        }
        return;
    }
    if (f == .jump) {
        // ip = ip + src1: both register operands are the instruction pointer
        c.put(Arf.ip, 60, 53);
        c.put(1, 62, 61);
        c.put(Arf.ip, 76, 69);
    } else c.put(1, 62, 61);
    if (f == .branch2) {
        // both distances: the immediate is "source 0"
        c.put(3, 42, 41);
        c.put(1, 46, 43);
        c.branch(&in.uip, 95, 64);
    } else {
        c.put(3, 90, 89);
        c.put(1, 94, 91);
    }
    // (jmpi counts from the instruction after it here, the others and
    // Gen12's from themselves)
    const from: i32 = if (f == .jump) 16 else 0;
    var jip = in.jip -% from;
    c.branch(&jip, 127, 96);
    in.jip = jip +% from;
}

/// A send with one payload, before Gen12.
fn send8(c: *Codec, in: *Inst) void {
    dest(c, &in.dst);
    c.file(&in.src[0].file, 42, 41, null, 0, null, false);
    c.typ(&in.src[0].ty, false, 46, 43);
    c.int(u8, &in.src[0].nr, 76, 69);
    if (c.reading) in.src[0].region = Region.v8;
    c.put(3, 90, 89);
    var d: u64 = in.desc;
    c.raw(&d, 126, 96);
    in.desc = @intCast(d);
}

/// Gen9's and Gen11's split send: address and data in two places.
fn sends9(c: *Codec, in: *Inst) void {
    var g = in.dst.file == .grf;
    c.flag(&g, 35);
    if (c.reading) in.dst.file = if (g) .grf else .arf;
    c.typ(&in.dst.ty, false, 40, 37);
    c.int(u8, &in.dst.nr, 60, 53);
    if (c.reading) in.dst.region.hs = 1;
    g = in.src[1].file == .grf;
    c.flag(&g, 36);
    if (c.reading) in.src[1].file = if (g) .grf else .arf;
    c.int(u8, &in.src[1].nr, 51, 44);
    in.src[0].file = .grf;
    c.int(u8, &in.src[0].nr, 76, 69);
    var hi: u64 = in.ex_desc >> 16;
    var len: u64 = (in.ex_desc >> 6) & 0xf;
    c.raw(&hi, 95, 80);
    c.raw(&len, 67, 64);
    var d: u64 = in.desc;
    c.raw(&d, 126, 96);
    if (c.reading) {
        in.ex_desc = @intCast((hi << 16) | (len << 6));
        in.desc = @intCast(d);
    }
}

/// Gen12's send: always split, the descriptors scattered.
fn send12(c: *Codec, in: *Inst) void {
    var g = in.dst.file == .grf;
    c.flag(&g, 50);
    if (c.reading) in.dst.file = if (g) .grf else .arf;
    c.int(u8, &in.dst.nr, 63, 56);
    if (c.reading) in.dst.region.hs = 1;
    g = in.src[0].file == .grf;
    c.flag(&g, 66);
    if (c.reading) in.src[0].file = if (g) .grf else .arf;
    c.int(u8, &in.src[0].nr, 79, 72);
    g = in.src[1].file == .grf;
    c.flag(&g, 98);
    if (c.reading) in.src[1].file = if (g) .grf else .arf;
    c.int(u8, &in.src[1].nr, 111, 104);
    const Part = struct { hi: u7, lo: u7, at: u5 };
    const desc = [_]Part{
        .{ .hi = 123, .lo = 122, .at = 30 }, .{ .hi = 71, .lo = 67, .at = 25 }, .{ .hi = 55, .lo = 51, .at = 20 },
        .{ .hi = 121, .lo = 113, .at = 11 }, .{ .hi = 91, .lo = 81, .at = 0 },
    };
    const ex = [_]Part{
        .{ .hi = 127, .lo = 124, .at = 28 }, .{ .hi = 97, .lo = 96, .at = 26 }, .{ .hi = 65, .lo = 64, .at = 24 },
        .{ .hi = 47, .lo = 35, .at = 11 },   .{ .hi = 103, .lo = 99, .at = 6 },
    };
    inline for (.{ .{ desc, &in.desc }, .{ ex, &in.ex_desc } }) |pair| {
        const was = pair[1].*;
        var got: u32 = 0;
        for (pair[0]) |p| {
            const mask = (@as(u32, 1) << @intCast(p.hi - p.lo + 1)) - 1;
            var v: u64 = (was >> p.at) & mask;
            c.raw(&v, p.hi, p.lo);
            got |= @as(u32, @intCast(v)) << p.at;
        }
        if (c.reading) pair[1].* = got;
    }
}

// ── The disassembler ────────────────────────────────────────────────────────

const Text = struct {
    out: []u8,
    n: usize = 0,

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(t.out[t.n..], fmt, args) catch return;
        t.n += s.len;
    }
};

const cond_names = [16][]const u8{ "", "eq", "ne", "gt", "ge", "lt", "le", "?", "ov", "un", "?", "?", "?", "?", "?", "?" };
const math_names = [16][]const u8{ "?", "inv", "log", "exp", "sqt", "rsqt", "sin", "cos", "?", "fdiv", "pow", "idiv", "iqot", "irem", "invm", "rsqtm" };
const pred_names = [16][]const u8{ "", "", ".anyv", ".allv", ".any2h", ".all2h", ".any4h", ".all4h", ".any8h", ".all8h", ".any16h", ".all16h", ".any32h", ".all32h", "?", "?" };
const vs_names = [16]u8{ 0, 1, 2, 4, 8, 16, 32, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
const hs_names = [4]u8{ 0, 1, 2, 4 };

fn regName(t: *Text, o: *const Operand, with_sub: bool) void {
    if (o.indirect) {
        t.p("r[a0.{d}", .{o.sub >> 1});
        if (o.off != 0) t.p(",{d}", .{o.off});
        t.p("]", .{});
        return;
    }
    if (o.file == .grf) {
        t.p("r{d}", .{o.nr});
    } else {
        const n = o.nr & 0xf;
        switch (o.nr >> 4) {
            0 => {
                t.p("null", .{});
                return;
            },
            1 => t.p("a{d}", .{n}),
            2 => t.p("acc{d}", .{n}),
            3 => t.p("f{d}", .{n}),
            4 => t.p("ce{d}", .{n}),
            7 => t.p("sr{d}", .{n}),
            8 => t.p("cr{d}", .{n}),
            9 => t.p("n{d}", .{n}),
            10 => t.p("ip", .{}),
            else => t.p("arf{x}", .{o.nr}),
        }
    }
    if (with_sub) t.p(".{d}", .{o.sub / o.ty.bytes()});
}

fn dstText(t: *Text, in: *const Inst) void {
    if (in.sat) t.p("(sat)", .{});
    regName(t, &in.dst, true);
    t.p("<{d}>:{s}", .{ hs_names[in.dst.region.hs], @tagName(in.dst.ty) });
}

fn immText(t: *Text, o: *const Operand) void {
    switch (o.ty) {
        .w => t.p("{d}", .{@as(i16, @bitCast(@as(u16, @truncate(o.imm))))}),
        .d => t.p("{d}", .{@as(i32, @bitCast(@as(u32, @truncate(o.imm))))}),
        .q => t.p("{d}", .{@as(i64, @bitCast(o.imm))}),
        .uw, .hf => t.p("0x{X}", .{@as(u16, @truncate(o.imm))}),
        else => t.p("0x{X}", .{o.imm}),
    }
    t.p(":{s}", .{@tagName(o.ty)});
}

const Style = enum { basic, tern01, tern2, tern16 };

fn srcText(t: *Text, in: *const Inst, ix: usize, style: Style) void {
    const o = &in.src[ix];
    if (o.file == .imm) return immText(t, o);
    const logic = switch (in.op) {
        .@"and", .@"or", .xor, .not => true,
        else => false,
    };
    if (o.neg) t.p("{s}", .{if (logic) "~" else "-"});
    if (o.abs) t.p("(abs)", .{});
    regName(t, o, true);
    const g = o.region;
    switch (style) {
        .basic => if (g.vs == 15) t.p("<{d},{d}>", .{ @as(u8, 1) << g.w, hs_names[g.hs] }) else t.p("<{d};{d},{d}>", .{ vs_names[g.vs], @as(u8, 1) << g.w, hs_names[g.hs] }),
        .tern01 => t.p("<{d};{d}>", .{ vs_names[g.vs], hs_names[g.hs] }),
        .tern16 => t.p("{s}", .{if (g.isScalar()) "<0;0>" else "<2;1>"}),
        .tern2 => t.p("<{d}>", .{hs_names[g.hs]}),
    }
    t.p(":{s}", .{@tagName(o.ty)});
}

/// The instruction as text into `out`.
pub fn disassemble(gen: Gen, in: *const Inst, out: []u8) []const u8 {
    var t = Text{ .out = out };
    const f = form(in.op);
    if (in.nomask and in.pred != 0) {
        t.p("(W&{s}f{d}.{d}{s}) ", .{ if (in.pred_inv) "~" else "", in.flag >> 1, in.flag & 1, pred_names[in.pred] });
    } else if (in.nomask) {
        t.p("(W) ", .{});
    } else if (in.pred != 0) {
        t.p("({s}f{d}.{d}{s}) ", .{ if (in.pred_inv) "~" else "", in.flag >> 1, in.flag & 1, pred_names[in.pred] });
    }
    t.p("{s}", .{@tagName(in.op)});
    switch (in.op) {
        .math => t.p(".{s}", .{math_names[in.cond]}),
        .sync => t.p(".{s}", .{switch (in.cond) {
            Sync.nop => "nop",
            Sync.allrd => "allrd",
            Sync.allwr => "allwr",
            Sync.bar => "bar",
            else => "?",
        }}),
        .goto => if (in.ctrl28) t.p(".b", .{}),
        .send => if (gen == .gen12) t.p(".{s}", .{switch (in.sfid) {
            Sfid.dc0 => "dc0",
            Sfid.dc1 => "dc1",
            Sfid.gateway => "gtwy",
            Sfid.spawner => "ts",
            else => "?",
        }}),
        else => {},
    }
    if (f != .none and f != .jump and f != .sync and f != .wait) {
        t.p(" ({d}|M{d})", .{ @as(u8, 1) << in.exec, @as(u8, in.group) * 4 });
    }
    if ((f == .one or f == .two or f == .three) and in.op != .math and in.cond != 0) {
        t.p(" ({s})f{d}.{d}", .{ cond_names[in.cond], in.flag >> 1, in.flag & 1 });
    }
    switch (f) {
        .none => {},
        .one, .two, .three => {
            t.p(" ", .{});
            dstText(&t, in);
            const n: usize = if (in.op == .math and in.src[1].isNull()) 1 else if (f == .one) 1 else if (f == .two) 2 else 3;
            for (0..n) |ix| {
                t.p(" ", .{});
                const old = gen == .gen8 or gen == .gen9;
                srcText(&t, in, ix, if (f != .three) .basic else if (ix == 2) .tern2 else if (old) .tern16 else .tern01);
            }
        },
        .branch1, .jump => t.p(" {d}", .{in.jip}),
        .branch2 => t.p(" {d} {d}", .{ in.jip, in.uip }),
        .sync => if (in.src[0].file == .imm) {
            t.p(" 0x{X}:ud", .{in.src[0].imm});
        } else t.p(" null", .{}),
        .wait => {
            t.p(" ", .{});
            srcText(&t, in, 0, .basic);
        },
        .send, .sends => {
            t.p(" ", .{});
            regName(&t, &in.dst, false);
            if (gen != .gen12 and (f == .sends or in.dst.ty != .ud)) t.p(":{s}", .{@tagName(in.dst.ty)});
            t.p(" ", .{});
            regName(&t, &in.src[0], false);
            if (gen != .gen12 and f == .send and in.src[0].ty != .ud) t.p(":{s}", .{@tagName(in.src[0].ty)});
            var ex = in.ex_desc;
            if (gen != .gen12) ex |= in.sfid | (if (in.eot) @as(u32, 0x20) else 0);
            if (gen == .gen12 or f == .sends) {
                t.p(" ", .{});
                regName(&t, &in.src[1], false);
            }
            t.p(" 0x{X} 0x{X:0>8}", .{ ex, in.desc });
        },
    }
    var n: u32 = 0;
    const Opt = struct {
        fn sep(tt: *Text, k: *u32) void {
            tt.p("{s}", .{if (k.* == 0) " {" else ","});
            k.* += 1;
        }
    };
    if (in.ctrl28 and (f == .one or f == .two or f == .three)) {
        Opt.sep(&t, &n);
        t.p("AccWrEn", .{});
    }
    if (in.thread != 0) {
        Opt.sep(&t, &n);
        t.p("{s}", .{switch (in.thread) {
            1 => "Atomic",
            2 => "Switch",
            else => "NoPreempt",
        }});
    }
    if (in.eot) {
        Opt.sep(&t, &n);
        t.p("EOT", .{});
    }
    if (in.swsb != 0) {
        const s = Swsb.parts(in.swsb, outOfOrder(in.op));
        if (s.dist != 0) {
            Opt.sep(&t, &n);
            t.p("@{d}", .{s.dist});
        }
        if (s.mode != .none) {
            Opt.sep(&t, &n);
            t.p("${d}{s}", .{ s.id, switch (s.mode) {
                .dst => ".dst",
                .src => ".src",
                else => "",
            } });
        }
    }
    if (in.dep & 1 != 0) {
        Opt.sep(&t, &n);
        t.p("NoDDClr", .{});
    }
    if (in.dep & 2 != 0) {
        Opt.sep(&t, &n);
        t.p("NoDDChk", .{});
    }
    if (n != 0) t.p("}}", .{});
    return t.out[0..t.n];
}

// ── Tests ───────────────────────────────────────────────────────────────────

const vectors = @embedFile("eu_vectors.txt");

test "eu: every instruction of Intel's assembler decodes to its text and encodes to its bytes" {
    var lines = std.mem.tokenizeScalar(u8, vectors, '\n');
    var count = [_]u32{0} ** 4;
    var wrong: u32 = 0;
    while (lines.next()) |line_| {
        const line = std.mem.trim(u8, line_, "\r ");
        if (line.len == 0 or line[0] == '#') continue;
        var it = std.mem.splitScalar(u8, line, ' ');
        const gen = std.meta.stringToEnum(Gen, it.next().?).?;
        const hex = it.next().?;
        const text = it.rest();
        var bytes: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&bytes, hex);
        const words: [4]u32 = @bitCast(bytes);
        count[@backingInt(gen)] += 1;
        const in = decode(gen, words) catch |e| {
            wrong += 1;
            if (wrong < 40) std.debug.print("{s} {s}: {s}: {s}\n", .{ @tagName(gen), hex, @errorName(e), text });
            continue;
        };
        var buf: [256]u8 = undefined;
        const got = disassemble(gen, &in, &buf);
        if (!std.mem.eql(u8, got, text)) {
            wrong += 1;
            if (wrong < 40) std.debug.print("{s} {s}:\n  want {s}\n  got  {s}\n", .{ @tagName(gen), hex, text, got });
            continue;
        }
        const back = encode(gen, &in) catch |e| {
            wrong += 1;
            if (wrong < 40) std.debug.print("{s} {s}: encode {s}: {s}\n", .{ @tagName(gen), hex, @errorName(e), text });
            continue;
        };
        if (!std.mem.eql(u32, &back, &words)) {
            wrong += 1;
            if (wrong < 40) std.debug.print("{s} {s}: {s}\n  bytes got {x:0>8} {x:0>8} {x:0>8} {x:0>8}\n       want {x:0>8} {x:0>8} {x:0>8} {x:0>8}\n", .{ @tagName(gen), hex, text, back[0], back[1], back[2], back[3], words[0], words[1], words[2], words[3] });
        }
    }
    try std.testing.expectEqual(@as(u32, 0), wrong);
    // (the file is the corpus, whole)
    for (count) |n| try std.testing.expect(n > 400);
}

test "eu: what a generation does not have is refused" {
    try std.testing.expectError(error.UnknownOpcode, encode(.gen9, &.{ .op = .dp4a }));
    try std.testing.expectError(error.UnknownOpcode, encode(.gen8, &.{ .op = .sends }));
    try std.testing.expectError(error.UnknownOpcode, encode(.gen12, &.{ .op = .wait }));
    try std.testing.expectError(error.Compacted, decode(.gen9, .{ (1 << 29) | 1, 0, 0, 0 }));
    // no byte immediates, no immediate in an align16 ternary
    try std.testing.expectError(error.BadField, encode(.gen9, &.{ .op = .mov, .dst = dstGrf(1, .ud), .src = .{ .{ .file = .imm, .ty = .ub, .imm = 1 }, .{}, .{} } }));
    try std.testing.expectError(error.BadField, encode(.gen9, &.{ .op = .mad, .dst = dstGrf(1, .f), .src = .{ grf(2, .f, Region.v8), immF(0), grf(4, .f, Region.v8) } }));
}

test "eu: the scoreboard's byte" {
    try std.testing.expectEqual(Swsb.Parts{ .dist = 3 }, Swsb.parts(Swsb.dist(3), false));
    try std.testing.expectEqual(Swsb.Parts{ .mode = .set, .id = 9 }, Swsb.parts(Swsb.set(9), true));
    try std.testing.expectEqual(Swsb.Parts{ .mode = .src, .id = 15 }, Swsb.parts(Swsb.src(15), false));
    try std.testing.expectEqual(Swsb.Parts{ .dist = 2, .mode = .dst, .id = 4 }, Swsb.parts(Swsb.both(2, 4), false));
    try std.testing.expectEqual(Swsb.Parts{ .dist = 2, .mode = .set, .id = 4 }, Swsb.parts(Swsb.both(2, 4), true));
}
