//! BPF instructions: eBPF as the Linux kernel runs it (versions 1 to 4), and Solana's sBPF
//! (versions 0 to 3), which has the same encoding with a smaller set, except for version 2: it
//! has opcodes of its own. Each is 8 bytes (`lddw`: 16), kept here as the number those bytes are
//! on a little-endian machine; `bytes` puts them in the order of the other ones.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const none = ir.none;

/// The frame's upper end; only read.
pub const fp = 10;
/// As `b`: the second operand is `imm`.
pub const no_reg: u8 = 0xff;

/// What a processor of this name has.
pub const Isa = struct {
    /// Branches that compare 32 bits.
    jmp32: bool = true,
    /// Branches on less, and less or equal.
    less: bool = true,
    /// 32-bit add, sub and mul extend their result by its sign; all else fills up with zeros.
    signed32: bool = false,
    /// Atomic operations: the one that adds and says nothing, all of them, or none.
    atomics: enum { none, add, all } = .all,
    /// eBPF 4: moves and loads that extend by the sign, signed division, far jumps.
    v4: bool = false,
    /// sBPF 2: products and quotients of its own, other opcodes for memory, no `neg`, no `lddw`.
    pqr: bool = false,
    /// `add r10, imm` makes the frame.
    bump: bool = false,
    /// A function of the system is called by its number, in the program as it is loaded.
    numbers: bool = true,
    /// Where `call_reg` has its register.
    callx: enum { dst, src, imm } = .dst,
    big: bool = false,

    pub const ebpf1: Isa = .{ .jmp32 = false, .less = false, .atomics = .add };
    pub const ebpf2: Isa = .{ .jmp32 = false, .atomics = .add };
    pub const ebpf3: Isa = .{};
    pub const ebpf4: Isa = .{ .v4 = true };
    pub const sbpf0: Isa = .{ .jmp32 = false, .signed32 = true, .atomics = .none, .numbers = false, .callx = .imm };
    pub const sbpf1: Isa = .{ .jmp32 = false, .signed32 = true, .atomics = .none, .numbers = false, .callx = .imm, .bump = true };
    pub const sbpf2: Isa = .{ .jmp32 = false, .atomics = .none, .numbers = false, .callx = .src, .bump = true, .pqr = true };
    pub const sbpf3: Isa = .{ .signed32 = true, .atomics = .none };
};

pub const Op = enum(u8) {
    // d <- d op (b or imm), in 64 or 32 bits
    add,
    sub,
    mul,
    div, // unsigned
    @"or",
    @"and",
    shl,
    shr,
    neg, // d <- -d
    mod, // unsigned
    xor,
    mov,
    sar,
    /// Signed, and the upper half of a product. eBPF 4 has the first two, sBPF 2 all.
    sdiv,
    smod,
    mulhu,
    mulhs,
    /// d <- imm - d (sBPF 2)
    rsub,
    /// d <- d | imm << 32 (sBPF 2)
    hor,
    /// d <- the low `off` bits of b, extended by their sign to `ty` (eBPF 4)
    movsx,
    /// d <- the low `ty` of d with its bytes the other way around, zeros above.
    swap,
    /// d <- the low `ty` of d, zeros above.
    keep,
    /// d <- a 64-bit number, or symbol `aux` + imm. Two places long.
    lddw,
    load, // d <- [b + off], zeros above
    loadsx, // the same, extended by the sign (eBPF 4)
    store, // [d + off] <- b or imm
    // [d + off] and b in one step; b gets what was there (cmpxchg: r0 does, and is compared)
    fetchadd,
    fetchor,
    fetchand,
    fetchxor,
    xchg,
    cmpxchg,
    // the same without what was there
    addmem,
    ormem,
    andmem,
    xormem,
    // jumps to block `aux`, or `off` places past the next instruction: if d <cc> (b or imm)
    ja,
    jeq,
    jgt,
    jge,
    jset, // d & b != 0
    jne,
    jsgt,
    jsge,
    jlt,
    jle,
    jslt,
    jsle,
    /// As `ja`, `imm` places (eBPF 4).
    jal,
    /// A function of the system, by its number `imm`.
    syscall,
    /// Symbol `aux`; without one, `imm` places past the next instruction.
    call,
    call_reg, // d
    exit,

    pub fn isJump(op: Op) bool {
        return op == .jal or jumpCode(op) != null;
    }
    pub fn isAtomic(op: Op) bool {
        return atomicCode(op) != null;
    }
};

pub const M = struct {
    op: Op,
    /// Memory: what is moved. Otherwise i64 or i32.
    ty: Ty = .i64,
    d: u8 = 0,
    b: u8 = no_reg,
    off: i32 = 0,
    imm: i64 = 0,
    aux: u32 = none,
    loc: u32 = 0,
};

pub fn jump(cc: ir.Cc) Op {
    return switch (cc) {
        .eq => .jeq,
        .ne => .jne,
        .slt => .jslt,
        .sle => .jsle,
        .sgt => .jsgt,
        .sge => .jsge,
        .ult => .jlt,
        .ule => .jle,
        .ugt => .jgt,
        .uge => .jge,
    };
}
/// Fits the immediate of a 64-bit operation, which is sign-extended from 32 bits.
pub fn fits(x: i64) bool {
    return x >= std.math.minInt(i32) and x <= std.math.maxInt(i32);
}
/// Places the instruction takes.
pub fn size(op: Op) u32 {
    return if (op == .lddw) 2 else 1;
}
/// The 8 bytes in memory of what `encode` and `rest` give.
pub fn bytes(w: u64, big: bool) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, w, .little);
    if (big) {
        b[1] = (b[1] << 4) | (b[1] >> 4);
        std.mem.swap(u8, &b[2], &b[3]);
        std.mem.writeInt(u32, b[4..8], @truncate(w >> 32), .big);
    }
    return b;
}
/// The other way.
pub fn word(b0: [8]u8, big: bool) u64 {
    var b = b0;
    if (big) {
        b[1] = (b[1] << 4) | (b[1] >> 4);
        std.mem.swap(u8, &b[2], &b[3]);
        std.mem.writeInt(u32, b[4..8], std.mem.readInt(u32, b0[4..8], .big), .little);
    }
    return std.mem.readInt(u64, &b, .little);
}

fn arithCode(op: Op) ?u8 {
    return switch (op) {
        .add => 0x00,
        .sub => 0x10,
        .mul => 0x20,
        .div => 0x30,
        .@"or" => 0x40,
        .@"and" => 0x50,
        .shl => 0x60,
        .shr => 0x70,
        .neg => 0x80,
        .mod => 0x90,
        .xor => 0xa0,
        .mov => 0xb0,
        .sar => 0xc0,
        else => null,
    };
}
fn jumpCode(op: Op) ?u8 {
    return switch (op) {
        .ja => 0x00,
        .jeq => 0x10,
        .jgt => 0x20,
        .jge => 0x30,
        .jset => 0x40,
        .jne => 0x50,
        .jsgt => 0x60,
        .jsge => 0x70,
        .jlt => 0xa0,
        .jle => 0xb0,
        .jslt => 0xc0,
        .jsle => 0xd0,
        else => null,
    };
}
/// sBPF 2; 64 bits: 0x10 more.
fn productCode(op: Op) ?u8 {
    return switch (op) {
        .mulhu => 0x26,
        .div => 0x46,
        .mod => 0x66,
        .mul => 0x86,
        .mulhs => 0xa6,
        .sdiv => 0xc6,
        .smod => 0xe6,
        else => null,
    };
}
fn atomicCode(op: Op) ?i32 {
    return switch (op) {
        .addmem => 0x00,
        .ormem => 0x40,
        .andmem => 0x50,
        .xormem => 0xa0,
        .fetchadd => 0x01,
        .fetchor => 0x41,
        .fetchand => 0x51,
        .fetchxor => 0xa1,
        .xchg => 0xe1,
        .cmpxchg => 0xf1,
        else => null,
    };
}
/// Memory in sBPF 2: a register is loaded or stored; an immediate: 8 less.
fn movedCode(ty: Ty) ir.Error!u8 {
    return switch (ty) {
        .i8 => 0x28,
        .i16 => 0x38,
        .i32 => 0x88,
        .i64 => 0x98,
        else => error.Unsupported,
    };
}
fn sizeCode(ty: Ty) ir.Error!u8 {
    return switch (ty) {
        .i8 => 0x10,
        .i16 => 0x08,
        .i32 => 0x00,
        .i64 => 0x18,
        else => error.Unsupported,
    };
}

pub fn pack(code: u8, d: u8, b: u8, off: i32, imm: i32) ir.Error!u64 {
    if (off < std.math.minInt(i16) or off > std.math.maxInt(i16)) return error.Unsupported;
    if (d > fp or b > fp) return error.Unsupported;
    const o: u16 = @bitCast(@as(i16, @intCast(off)));
    return @as(u64, code) | (@as(u64, d) << 8) | (@as(u64, b) << 12) | (@as(u64, o) << 16) | (@as(u64, @as(u32, @bitCast(imm))) << 32);
}

/// The first 8 bytes; `rest` has the others. Jumps go to `off`, whatever `aux` says; a symbol
/// is left as its offset.
pub fn encode(m: M, isa: Isa) ir.Error!u64 {
    const reg = m.b != no_reg;
    const b: u8 = if (reg) m.b else 0;
    const imm: i32 = if (reg or m.op == .lddw or m.op == .syscall) 0 else blk: {
        // 32-bit operations look at 32 bits only.
        const x = if (m.ty == .i64) m.imm else ir.signExtend(m.imm, 32);
        if (!fits(x)) return error.Unsupported;
        break :blk @intCast(x);
    };
    const from: u8 = if (reg) 0x08 else 0;
    const wide = m.ty == .i64;
    // Nothing is written to the end of the frame, except for its place.
    if (writes(m.op) and m.d == fp) {
        if (!isa.bump or m.op != .add or !wide or reg or @mod(imm, 64) != 0) return error.Unsupported;
    }
    if (arithCode(m.op) != null or productCode(m.op) != null) {
        if (!wide and m.ty != .i32) return error.Unsupported;
        if (m.op == .neg and (reg or imm != 0)) return error.Unsupported;
        if (!reg) switch (m.op) {
            .div, .mod, .sdiv, .smod => if (imm == 0) return error.Unsupported,
            .shl, .shr, .sar => if (imm < 0 or imm >= m.ty.bits()) return error.Unsupported,
            else => {},
        };
        if (isa.pqr) {
            if (productCode(m.op)) |c| {
                if (!wide and (m.op == .mulhu or m.op == .mulhs)) return error.Unsupported;
                return pack(c | from | @as(u8, if (wide) 0x10 else 0), m.d, b, 0, imm);
            }
            // Its `sub` of an immediate is `rsub`.
            if (m.op == .sub and !reg) return error.Unsupported;
            if (m.op == .neg) return encode(.{ .op = .rsub, .ty = m.ty, .d = m.d }, isa);
        }
        const signed = m.op == .sdiv or m.op == .smod;
        if (signed and !isa.v4) return error.Unsupported;
        const c = arithCode(if (m.op == .sdiv) .div else if (m.op == .smod) .mod else m.op) orelse return error.Unsupported;
        return pack(c | from | @as(u8, if (wide) 7 else 4), m.d, b, @intFromBool(signed), imm);
    }
    if (jumpCode(m.op)) |c| {
        if (m.op == .ja) return pack(0x05, 0, 0, m.off, 0);
        if (!wide and (m.ty != .i32 or !isa.jmp32)) return error.Unsupported;
        if (!isa.less) switch (m.op) {
            .jlt, .jle, .jslt, .jsle => return error.Unsupported,
            else => {},
        };
        return pack(c | from | @as(u8, if (wide) 5 else 6), m.d, b, m.off, imm);
    }
    if (atomicCode(m.op)) |what| {
        if (!reg or m.ty.size() < 4) return error.Unsupported;
        switch (isa.atomics) {
            .none => return error.Unsupported,
            .add => if (m.op != .addmem) return error.Unsupported,
            .all => {},
        }
        return pack(0xc3 | try sizeCode(m.ty), m.d, b, m.off, what);
    }
    switch (m.op) {
        .rsub => {
            if (!isa.pqr or reg or (!wide and m.ty != .i32)) return error.Unsupported;
            return pack(if (wide) 0x17 else 0x14, m.d, 0, 0, imm);
        },
        .hor => {
            if (!isa.pqr or reg) return error.Unsupported;
            return pack(0xf7, m.d, 0, 0, imm);
        },
        .movsx => {
            if (!isa.v4 or !reg or (!wide and m.ty != .i32)) return error.Unsupported;
            if (m.off != 8 and m.off != 16 and (m.off != 32 or !wide)) return error.Unsupported;
            return pack(if (wide) 0xbf else 0xbc, m.d, b, m.off, 0);
        },
        .swap, .keep => {
            if (m.ty.size() < 2) return error.Unsupported;
            _ = try sizeCode(m.ty);
            const to_big = (m.op == .swap) != isa.big;
            if (!to_big and isa.pqr) return error.Unsupported;
            return pack(if (to_big) 0xdc else 0xd4, m.d, 0, 0, @intCast(m.ty.bits()));
        },
        .lddw => return pack(if (isa.pqr) 0xb4 else 0x18, m.d, 0, 0, @truncate(m.imm)),
        .load => {
            if (!reg) return error.Unsupported;
            return pack(if (isa.pqr) 0x04 | try movedCode(m.ty) else 0x61 | try sizeCode(m.ty), m.d, b, m.off, 0);
        },
        .loadsx => {
            if (!reg or !isa.v4 or m.ty == .i64) return error.Unsupported;
            return pack(0x81 | try sizeCode(m.ty), m.d, b, m.off, 0);
        },
        .store => {
            if (isa.pqr) return pack((0x07 | try movedCode(m.ty)) - @as(u8, if (reg) 0 else 8), m.d, b, m.off, imm);
            return pack(@as(u8, if (reg) 0x63 else 0x62) | try sizeCode(m.ty), m.d, b, m.off, imm);
        },
        .jal => return if (isa.v4) pack(0x06, 0, 0, 0, imm) else error.Unsupported,
        .syscall => return pack(0x85, 0, 0, 0, @truncate(m.imm)),
        // The 1 says that the number is a distance.
        .call => return pack(0x85, 0, 1, 0, @intCast(if (fits(m.imm)) m.imm else return error.Unsupported)),
        .call_reg => {
            if (m.d == fp) return error.Unsupported;
            return switch (isa.callx) {
                .dst => pack(0x8d, m.d, 0, 0, 0),
                .src => pack(0x8d, 0, m.d, 0, 0),
                .imm => pack(0x8d, 0, 0, 0, m.d),
            };
        },
        .exit => return 0x95,
        else => return error.Unsupported,
    }
}
/// Whether `d` is a register that gets a value.
fn writes(op: Op) bool {
    return switch (op) {
        .rsub, .hor, .movsx, .swap, .keep, .lddw, .load, .loadsx => true,
        else => arithCode(op) != null or productCode(op) != null,
    };
}
/// The second half of `lddw`.
pub fn rest(m: M, isa: Isa) u64 {
    const x = @as(u64, @bitCast(m.imm)) & 0xffff_ffff_0000_0000;
    return if (isa.pqr) x | 0xf7 | (@as(u64, m.d) << 8) else x;
}

/// What the bytes say, or an error if a loader would refuse them. `next`: the 8 bytes behind,
/// for `lddw`. (sBPF 2 has two instructions for that one.)
pub fn decode(w: u64, next: u64, isa: Isa) error{Invalid}!M {
    const code: u8 = @truncate(w);
    const d: u8 = @intCast((w >> 8) & 15);
    const b: u8 = @intCast((w >> 12) & 15);
    const off: i32 = @as(i16, @bitCast(@as(u16, @truncate(w >> 16))));
    const imm: i64 = @as(i32, @bitCast(@as(u32, @truncate(w >> 32))));
    if (d > fp or b > fp) return error.Invalid;
    const m = try parts(code, d, b, off, imm, next, isa);
    // One way only to write each, and none that `encode` would not.
    const back = encode(m, isa) catch return error.Invalid;
    return if (back == w) m else error.Invalid;
}
fn parts(code: u8, d: u8, b: u8, off: i32, imm: i64, next: u64, isa: Isa) error{Invalid}!M {
    const reg = code & 0x08 != 0;
    const from: u8 = if (reg) b else no_reg;
    const k: i64 = if (reg) 0 else imm;
    switch (code) {
        0x05 => return .{ .op = .ja, .off = off },
        0x06 => if (isa.v4) return .{ .op = .jal, .imm = imm },
        0x85 => return .{ .op = if (b == 1) .call else .syscall, .imm = imm },
        0x8d => return .{ .op = .call_reg, .d = switch (isa.callx) {
            .dst => d,
            .src => b,
            .imm => if (imm >= 0 and imm < fp) @intCast(imm) else return error.Invalid,
        } },
        0x95 => return .{ .op = .exit },
        0xd4, 0xdc => {
            const ty = Ty.int(switch (imm) {
                16 => 2,
                32 => 4,
                64 => 8,
                else => return error.Invalid,
            });
            return .{ .op = if ((code == 0xdc) != isa.big) .swap else .keep, .ty = ty, .d = d };
        },
        0x18 => {
            if (isa.pqr or next & 0xffff_ffff != 0) return error.Invalid;
            return .{ .op = .lddw, .d = d, .imm = @bitCast((next & 0xffff_ffff_0000_0000) | @as(u32, @bitCast(@as(i32, @intCast(imm))))) };
        },
        else => {},
    }
    if (isa.pqr) {
        for ([_]Ty{ .i8, .i16, .i32, .i64 }) |ty| {
            const c = movedCode(ty) catch unreachable;
            if (code == c | 0x04) return .{ .op = .load, .ty = ty, .d = d, .b = b, .off = off };
            if (code == c | 0x07) return .{ .op = .store, .ty = ty, .d = d, .b = b, .off = off };
            if (code == (c | 0x07) - 8) return .{ .op = .store, .ty = ty, .d = d, .off = off, .imm = imm };
        }
        if (code & 7 == 6) {
            for (std.enums.values(Op)) |o| if (productCode(o)) |c| {
                if (c == code & 0xe7) return .{ .op = o, .ty = if (code & 0x10 != 0) .i64 else .i32, .d = d, .b = from, .imm = k };
            };
            return error.Invalid;
        }
        switch (code) {
            0x14, 0x17 => return .{ .op = .rsub, .ty = if (code == 0x17) .i64 else .i32, .d = d, .imm = imm },
            0xf7 => return .{ .op = .hor, .d = d, .imm = imm },
            else => {},
        }
    }
    switch (code & 7) {
        4, 7 => {
            const ty: Ty = if (code & 7 == 7) .i64 else .i32;
            if (isa.v4 and off != 0) {
                if (code & 0xf0 == 0xb0) return .{ .op = .movsx, .ty = ty, .d = d, .b = from, .off = off };
                return .{ .op = switch (code & 0xf0) {
                    0x30 => .sdiv,
                    0x90 => .smod,
                    else => return error.Invalid,
                }, .ty = ty, .d = d, .b = from, .imm = k };
            }
            for (std.enums.values(Op)) |o| if (arithCode(o)) |c| {
                if (c == code & 0xf0) return .{ .op = o, .ty = ty, .d = d, .b = from, .imm = k };
            };
        },
        5, 6 => {
            const ty: Ty = if (code & 7 == 5) .i64 else .i32;
            for (std.enums.values(Op)) |o| if (jumpCode(o)) |c| {
                if (o != .ja and c == code & 0xf0) return .{ .op = o, .ty = ty, .d = d, .b = from, .off = off, .imm = k };
            };
        },
        else => {
            const ty: Ty = switch (code & 0x18) {
                0x10 => .i8,
                0x08 => .i16,
                0x00 => .i32,
                else => .i64,
            };
            switch (code & 0xe7) {
                0x61 => return .{ .op = .load, .ty = ty, .d = d, .b = b, .off = off },
                0x81 => return .{ .op = .loadsx, .ty = ty, .d = d, .b = b, .off = off },
                0x62 => return .{ .op = .store, .ty = ty, .d = d, .off = off, .imm = imm },
                0x63 => return .{ .op = .store, .ty = ty, .d = d, .b = b, .off = off },
                0xc3 => for (std.enums.values(Op)) |o| if (atomicCode(o)) |c| {
                    if (c == imm) return .{ .op = o, .ty = ty, .d = d, .b = b, .off = off };
                },
                else => {},
            }
        },
    }
    return error.Invalid;
}

/// How Solana numbers its functions: the 32-bit MurmurHash3 of the name.
pub fn syscallNumber(name: []const u8) u32 {
    var h: u32 = 0;
    var k: usize = 0;
    while (k + 4 <= name.len) : (k += 4) {
        h = std.math.rotl(u32, h ^ scramble(std.mem.readInt(u32, name[k..][0..4], .little)), 13) *% 5 +% 0xe6546b64;
    }
    var last: u32 = 0;
    for (name[k..], 0..) |c, i| last |= @as(u32, c) << @intCast(8 * i);
    if (k < name.len) h ^= scramble(last);
    h ^= @as(u32, @truncate(name.len));
    h = (h ^ (h >> 16)) *% 0x85ebca6b;
    h = (h ^ (h >> 13)) *% 0xc2b2ae35;
    return h ^ (h >> 16);
}
fn scramble(x: u32) u32 {
    return std.math.rotl(u32, x *% 0xcc9e2d51, 15) *% 0x1b873593;
}

test "numbers of Solana's functions" {
    try std.testing.expectEqual(@as(u32, 0x207559bd), syscallNumber("sol_log_"));
    try std.testing.expectEqual(@as(u32, 0xb6fc1a11), syscallNumber("abort"));
}
test "known bytes" {
    const T = struct { m: M, bytes: [8]u8 };
    for ([_]T{
        .{ .m = .{ .op = .exit }, .bytes = .{ 0x95, 0, 0, 0, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .syscall, .imm = 0x207559bd }, .bytes = .{ 0x85, 0, 0, 0, 0xbd, 0x59, 0x75, 0x20 } },
        .{ .m = .{ .op = .mov, .d = 1, .imm = 7 }, .bytes = .{ 0xb7, 1, 0, 0, 7, 0, 0, 0 } },
        .{ .m = .{ .op = .mov, .d = 6, .b = 1 }, .bytes = .{ 0xbf, 0x16, 0, 0, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .mov, .ty = .i32, .d = 0, .imm = -1 }, .bytes = .{ 0xb4, 0, 0, 0, 0xff, 0xff, 0xff, 0xff } },
        .{ .m = .{ .op = .load, .ty = .i64, .d = 2, .b = 1, .off = 8 }, .bytes = .{ 0x79, 0x12, 8, 0, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .load, .ty = .i8, .d = 2, .b = 1 }, .bytes = .{ 0x71, 0x12, 0, 0, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .store, .ty = .i64, .d = 10, .b = 1, .off = -8 }, .bytes = .{ 0x7b, 0x1a, 0xf8, 0xff, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .store, .ty = .i32, .d = 10, .off = -4, .imm = 1 }, .bytes = .{ 0x62, 0x0a, 0xfc, 0xff, 1, 0, 0, 0 } },
        .{ .m = .{ .op = .jne, .d = 1, .imm = 0, .off = 3 }, .bytes = .{ 0x55, 1, 3, 0, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .jlt, .ty = .i32, .d = 1, .b = 2, .off = -1 }, .bytes = .{ 0xae, 0x21, 0xff, 0xff, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .call, .imm = -2 }, .bytes = .{ 0x85, 0x10, 0, 0, 0xfe, 0xff, 0xff, 0xff } },
        .{ .m = .{ .op = .call_reg, .d = 3 }, .bytes = .{ 0x8d, 3, 0, 0, 0, 0, 0, 0 } },
        .{ .m = .{ .op = .swap, .ty = .i32, .d = 4 }, .bytes = .{ 0xdc, 4, 0, 0, 32, 0, 0, 0 } },
    }) |t| try std.testing.expectEqual(t.bytes, bytes(try encode(t.m, .sbpf3), false));
}
test "known bytes of the other versions" {
    const T = struct { m: M, isa: Isa, bytes: [8]u8 };
    for ([_]T{
        // sBPF 2, as SIMD-0173 and SIMD-0174 have them.
        .{ .isa = .sbpf2, .m = .{ .op = .load, .ty = .i8, .d = 2, .b = 1 }, .bytes = .{ 0x2c, 0x12, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .load, .ty = .i16, .d = 2, .b = 1 }, .bytes = .{ 0x3c, 0x12, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .load, .ty = .i32, .d = 2, .b = 1 }, .bytes = .{ 0x8c, 0x12, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .load, .ty = .i64, .d = 2, .b = 1, .off = 8 }, .bytes = .{ 0x9c, 0x12, 8, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .store, .ty = .i8, .d = 10, .imm = 1 }, .bytes = .{ 0x27, 0x0a, 0, 0, 1, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .store, .ty = .i64, .d = 10, .imm = 1 }, .bytes = .{ 0x97, 0x0a, 0, 0, 1, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .store, .ty = .i16, .d = 10, .b = 1 }, .bytes = .{ 0x3f, 0x1a, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .store, .ty = .i64, .d = 10, .b = 1 }, .bytes = .{ 0x9f, 0x1a, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .mul, .ty = .i32, .d = 1, .imm = 3 }, .bytes = .{ 0x86, 1, 0, 0, 3, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .mul, .d = 1, .b = 2 }, .bytes = .{ 0x9e, 0x21, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .mulhu, .d = 1, .b = 2 }, .bytes = .{ 0x3e, 0x21, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .mulhs, .d = 1, .b = 2 }, .bytes = .{ 0xbe, 0x21, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .div, .ty = .i32, .d = 1, .b = 2 }, .bytes = .{ 0x4e, 0x21, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .smod, .d = 1, .imm = 5 }, .bytes = .{ 0xf6, 1, 0, 0, 5, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .neg, .d = 1 }, .bytes = .{ 0x17, 1, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .hor, .d = 1, .imm = 1 }, .bytes = .{ 0xf7, 1, 0, 0, 1, 0, 0, 0 } },
        .{ .isa = .sbpf2, .m = .{ .op = .call_reg, .d = 3 }, .bytes = .{ 0x8d, 0x30, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .sbpf0, .m = .{ .op = .call_reg, .d = 3 }, .bytes = .{ 0x8d, 0, 0, 0, 3, 0, 0, 0 } },
        .{ .isa = .sbpf1, .m = .{ .op = .add, .d = 10, .imm = -64 }, .bytes = .{ 0x07, 0x0a, 0, 0, 0xc0, 0xff, 0xff, 0xff } },
        // eBPF, as the kernel's instruction-set.rst has them.
        .{ .isa = .ebpf4, .m = .{ .op = .movsx, .d = 1, .b = 2, .off = 8 }, .bytes = .{ 0xbf, 0x21, 8, 0, 0, 0, 0, 0 } },
        .{ .isa = .ebpf4, .m = .{ .op = .loadsx, .ty = .i16, .d = 1, .b = 2, .off = 4 }, .bytes = .{ 0x89, 0x21, 4, 0, 0, 0, 0, 0 } },
        .{ .isa = .ebpf4, .m = .{ .op = .sdiv, .d = 1, .b = 2 }, .bytes = .{ 0x3f, 0x21, 1, 0, 0, 0, 0, 0 } },
        .{ .isa = .ebpf4, .m = .{ .op = .jal, .imm = 70000 }, .bytes = .{ 0x06, 0, 0, 0, 0x70, 0x11, 1, 0 } },
        .{ .isa = .ebpf1, .m = .{ .op = .addmem, .d = 1, .b = 2 }, .bytes = .{ 0xdb, 0x21, 0, 0, 0, 0, 0, 0 } },
        .{ .isa = .ebpf3, .m = .{ .op = .cmpxchg, .ty = .i32, .d = 1, .b = 2, .off = 4 }, .bytes = .{ 0xc3, 0x21, 4, 0, 0xf1, 0, 0, 0 } },
    }) |t| try std.testing.expectEqual(t.bytes, bytes(try encode(t.m, t.isa), false));
}
test "the other order of bytes" {
    var isa: Isa = .ebpf3;
    isa.big = true;
    const w = try encode(.{ .op = .store, .ty = .i64, .d = 10, .b = 1, .off = -8 }, isa);
    try std.testing.expectEqual([8]u8{ 0x7b, 0xa1, 0xff, 0xf8, 0, 0, 0, 0 }, bytes(w, true));
    try std.testing.expectEqual(w, word(bytes(w, true), true));
    const x = try encode(.{ .op = .mov, .d = 1, .imm = 0x01020304 }, isa);
    try std.testing.expectEqual([8]u8{ 0xb7, 0x10, 0, 0, 1, 2, 3, 4 }, bytes(x, true));
    // There a number has to be turned around to be little-endian.
    try std.testing.expectEqual([8]u8{ 0xd4, 0x40, 0, 0, 0, 0, 0, 32 }, bytes(try encode(.{ .op = .swap, .ty = .i32, .d = 4 }, isa), true));
}
/// The versions, for tests.
pub const versions = [_]Isa{ .ebpf1, .ebpf2, .ebpf3, .ebpf4, .sbpf0, .sbpf1, .sbpf2, .sbpf3 };
test "every instruction reads back as it was written" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..40000) |round| {
        var isa = versions[round % versions.len];
        isa.big = r.boolean() and !isa.pqr;
        const op = r.enumValue(Op);
        var m: M = .{ .op = op };
        const imm: i64 = if (r.boolean()) r.int(i32) else r.intRangeAtMost(i32, -4, 40);
        switch (op) {
            .exit => {},
            .syscall, .call, .jal => m.imm = imm,
            .call_reg => m.d = r.uintLessThan(u8, 10),
            .lddw => {
                m.d = r.uintLessThan(u8, 10);
                m.imm = r.int(i64);
            },
            .hor => {
                m.d = r.uintLessThan(u8, 10);
                m.imm = imm;
            },
            .movsx => {
                m.d = r.uintLessThan(u8, 10);
                m.b = r.uintLessThan(u8, 11);
                m.off = ([_]i32{ 8, 16, 32 })[r.uintLessThan(usize, 3)];
                if (m.off != 32 and r.boolean()) m.ty = .i32;
            },
            .swap, .keep => {
                m.d = r.uintLessThan(u8, 10);
                m.ty = ([_]Ty{ .i16, .i32, .i64 })[r.uintLessThan(usize, 3)];
            },
            .load, .loadsx, .store, .fetchadd, .fetchor, .fetchand, .fetchxor, .xchg, .cmpxchg, .addmem, .ormem, .andmem, .xormem => {
                m.d = r.uintLessThan(u8, 10);
                m.off = r.int(i16);
                m.ty = if (!op.isAtomic()) ([_]Ty{ .i8, .i16, .i32, .i64 })[r.uintLessThan(usize, 4)] else if (r.boolean()) .i32 else .i64;
                if (op == .store and r.boolean()) m.imm = imm else m.b = r.uintLessThan(u8, 11);
            },
            .ja => m.off = r.int(i16),
            else => {
                m.d = r.uintLessThan(u8, 10);
                m.ty = if (r.boolean()) .i64 else .i32;
                if (op.isJump()) m.off = r.int(i16);
                if (op == .neg) {} else if (op != .rsub and r.boolean()) m.b = r.uintLessThan(u8, 11) else m.imm = switch (op) {
                    .shl, .shr, .sar => r.uintLessThan(u32, m.ty.bits()),
                    .div, .mod, .sdiv, .smod => if (imm == 0) 1 else imm,
                    else => imm,
                };
            },
        }
        // Not every version has all of them.
        const w = encode(m, isa) catch continue;
        if (isa.pqr) switch (op) {
            // Two instructions there, and another one's name.
            .lddw => {
                try std.testing.expectEqual(M{ .op = .mov, .ty = .i32, .d = m.d, .imm = ir.signExtend(m.imm, 32) }, try decode(w, 0, isa));
                try std.testing.expectEqual(M{ .op = .hor, .d = m.d, .imm = m.imm >> 32 }, try decode(rest(m, isa), 0, isa));
                continue;
            },
            .neg => m = .{ .op = .rsub, .ty = m.ty, .d = m.d },
            else => {},
        };
        try std.testing.expectEqual(m, try decode(w, if (op == .lddw) rest(m, isa) else r.int(u64), isa));
    }
}
test "what no instruction can hold is refused" {
    const v3: Isa = .sbpf3;
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .add, .d = 1, .imm = 1 << 31 }, v3));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .shl, .ty = .i32, .d = 1, .imm = 32 }, v3));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .div, .d = 1, .imm = 0 }, v3));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .mov, .d = fp, .imm = 0 }, v3));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .add, .d = fp, .imm = -64 }, v3));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .add, .d = fp, .imm = -8 }, .sbpf1));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .ja, .off = 40000 }, v3));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .jlt, .d = 1, .imm = 0 }, .ebpf1));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .jeq, .ty = .i32, .d = 1, .imm = 0 }, .ebpf2));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .fetchadd, .d = 1, .b = 2 }, .ebpf2));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .sub, .d = 1, .imm = 2 }, .sbpf2));
    try std.testing.expectError(error.Invalid, decode(0, 0, v3));
}
