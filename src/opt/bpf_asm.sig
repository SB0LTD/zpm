//! BPF instructions: eBPF as the Linux kernel runs it, and Solana's sBPF version 3, which is
//! the same encoding with a smaller set. Each is 8 bytes (`lddw`: 16), kept here as the
//! little-endian number of those bytes.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const none = ir.none;

/// The frame's upper end; only read.
pub const fp = 10;
/// As `b`: the second operand is `imm`.
pub const no_reg: u8 = 0xff;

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
    /// d <- the low `ty` of d with its bytes the other way around, zeros above.
    swap,
    /// d <- a 64-bit number, or symbol `aux` + imm. Two places long.
    lddw,
    load, // d <- [b + off], zeros above
    store, // [d + off] <- b or imm
    // [d + off] and b in one step; b gets what was there (cmpxchg: r0 does, and is compared)
    fetchadd,
    xchg,
    cmpxchg,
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
    /// A function of the system, by its number `imm`.
    syscall,
    /// Symbol `aux`; without one, `imm` places past the next instruction.
    call,
    call_reg, // d
    exit,

    pub fn isJump(op: Op) bool {
        return jumpCode(op) != null;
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
pub fn encode(m: M) ir.Error!u64 {
    const reg = m.b != no_reg;
    const b: u8 = if (reg) m.b else 0;
    const imm: i32 = if (reg or m.op == .lddw or m.op == .syscall) 0 else blk: {
        // 32-bit operations look at 32 bits only.
        const x = if (m.ty == .i64) m.imm else ir.signExtend(m.imm, 32);
        if (!fits(x)) return error.Unsupported;
        break :blk @intCast(x);
    };
    const from: u8 = if (reg) 0x08 else 0;
    if (arithCode(m.op)) |c| {
        if (m.ty != .i64 and m.ty != .i32) return error.Unsupported;
        if (m.d == fp) return error.Unsupported;
        if (!reg) switch (m.op) {
            .div, .mod => if (imm == 0) return error.Unsupported,
            .shl, .shr, .sar => if (imm < 0 or imm >= m.ty.bits()) return error.Unsupported,
            else => {},
        };
        return pack(c | from | @as(u8, if (m.ty == .i64) 7 else 4), m.d, b, 0, imm);
    }
    if (jumpCode(m.op)) |c| {
        if (m.op == .ja) return pack(0x05, 0, 0, m.off, 0);
        if (m.ty != .i64 and m.ty != .i32) return error.Unsupported;
        return pack(c | from | @as(u8, if (m.ty == .i64) 5 else 6), m.d, b, m.off, imm);
    }
    switch (m.op) {
        .swap => {
            if (m.ty.size() < 2 or m.d == fp) return error.Unsupported;
            _ = try sizeCode(m.ty);
            return pack(0xdc, m.d, 0, 0, @intCast(m.ty.bits()));
        },
        .lddw => {
            if (m.d == fp) return error.Unsupported;
            return pack(0x18, m.d, 0, 0, @truncate(m.imm));
        },
        .load => {
            if (!reg or m.d == fp) return error.Unsupported;
            return pack(0x61 | try sizeCode(m.ty), m.d, b, m.off, 0);
        },
        .store => return pack(@as(u8, if (reg) 0x63 else 0x62) | try sizeCode(m.ty), m.d, b, m.off, imm),
        .fetchadd, .xchg, .cmpxchg => {
            if (!reg or m.ty.size() < 4) return error.Unsupported;
            const what: i32 = switch (m.op) {
                .fetchadd => 0x01,
                .xchg => 0xe1,
                else => 0xf1,
            };
            return pack(0xc3 | try sizeCode(m.ty), m.d, b, m.off, what);
        },
        .syscall => return pack(0x85, 0, 0, 0, @truncate(m.imm)),
        // The 1 says that the number is a distance.
        .call => return pack(0x85, 0, 1, 0, @intCast(if (fits(m.imm)) m.imm else return error.Unsupported)),
        .call_reg => return pack(0x8d, m.d, 0, 0, 0),
        .exit => return 0x95,
        else => return error.Unsupported,
    }
}
/// The second half of `lddw`.
pub fn rest(m: M) u64 {
    return @as(u64, @bitCast(m.imm)) & 0xffff_ffff_0000_0000;
}

/// What the bytes say, or an error if a loader would refuse them. `next`: the 8 bytes behind,
/// for `lddw`.
pub fn decode(w: u64, next: u64) error{Invalid}!M {
    const code: u8 = @truncate(w);
    const d: u8 = @intCast((w >> 8) & 15);
    const b: u8 = @intCast((w >> 12) & 15);
    const off: i32 = @as(i16, @bitCast(@as(u16, @truncate(w >> 16))));
    const imm: i64 = @as(i32, @bitCast(@as(u32, @truncate(w >> 32))));
    if (d > fp or b > fp) return error.Invalid;
    const reg = code & 0x08 != 0;
    switch (code & 7) {
        4, 7 => {
            if (code == 0xdc) {
                const ty = Ty.int(switch (imm) {
                    16 => 2,
                    32 => 4,
                    64 => 8,
                    else => return error.Invalid,
                });
                if (d == fp or b != 0 or off != 0) return error.Invalid;
                return .{ .op = .swap, .ty = ty, .d = d };
            }
            const op = for (std.enums.values(Op)) |o| {
                if (arithCode(o)) |c| if (c == code & 0xf0) break o;
            } else return error.Invalid;
            const ty: Ty = if (code & 7 == 7) .i64 else .i32;
            if (d == fp or off != 0) return error.Invalid;
            if (op == .neg and (reg or b != 0 or imm != 0)) return error.Invalid;
            if (reg) {
                if (imm != 0) return error.Invalid;
                return .{ .op = op, .ty = ty, .d = d, .b = b };
            }
            if (b != 0) return error.Invalid;
            switch (op) {
                .div, .mod => if (imm == 0) return error.Invalid,
                .shl, .shr, .sar => if (imm < 0 or imm >= ty.bits()) return error.Invalid,
                else => {},
            }
            return .{ .op = op, .ty = ty, .d = d, .imm = imm };
        },
        5, 6 => {
            const ty: Ty = if (code & 7 == 5) .i64 else .i32;
            if (code == 0x95) return if (w == 0x95) .{ .op = .exit } else error.Invalid;
            if (code == 0x8d) return if (b == 0 and off == 0 and imm == 0 and d != fp) .{ .op = .call_reg, .d = d } else error.Invalid;
            if (code == 0x85) {
                if (d != 0 or off != 0 or b > 1) return error.Invalid;
                return .{ .op = if (b == 1) .call else .syscall, .imm = imm };
            }
            const op = for (std.enums.values(Op)) |o| {
                if (jumpCode(o)) |c| if (c == code & 0xf0) break o;
            } else return error.Invalid;
            if (op == .ja) return if (code == 0x05 and d == 0 and b == 0 and imm == 0) .{ .op = .ja, .off = off } else error.Invalid;
            if (reg) return if (imm == 0) .{ .op = op, .ty = ty, .d = d, .b = b, .off = off } else error.Invalid;
            return if (b == 0) .{ .op = op, .ty = ty, .d = d, .off = off, .imm = imm } else error.Invalid;
        },
        else => {},
    }
    if (code == 0x18) {
        if (d == fp or b != 0 or off != 0 or next & 0xffff_ffff != 0) return error.Invalid;
        return .{ .op = .lddw, .d = d, .imm = @bitCast((next & 0xffff_ffff_0000_0000) | (w >> 32)) };
    }
    const ty: Ty = switch (code & 0x18) {
        0x10 => .i8,
        0x08 => .i16,
        0x00 => .i32,
        else => .i64,
    };
    switch (code & 0xe7) {
        0x61 => return if (d != fp and imm == 0) .{ .op = .load, .ty = ty, .d = d, .b = b, .off = off } else error.Invalid,
        0x62 => return if (b == 0) .{ .op = .store, .ty = ty, .d = d, .off = off, .imm = imm } else error.Invalid,
        0x63 => return if (imm == 0) .{ .op = .store, .ty = ty, .d = d, .b = b, .off = off } else error.Invalid,
        0xc3 => {
            if (ty.size() < 4) return error.Invalid;
            return .{ .op = switch (imm) {
                0x01 => .fetchadd,
                0xe1 => .xchg,
                0xf1 => .cmpxchg,
                else => return error.Invalid,
            }, .ty = ty, .d = d, .b = b, .off = off };
        },
        else => return error.Invalid,
    }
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
    }) |t| try std.testing.expectEqual(std.mem.readInt(u64, &t.bytes, .little), try encode(t.m));
}
test "every instruction reads back as it was written" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..20000) |_| {
        const op = r.enumValue(Op);
        var m: M = .{ .op = op };
        const imm: i64 = if (r.boolean()) r.int(i32) else r.intRangeAtMost(i32, -4, 40);
        switch (op) {
            .exit => {},
            .syscall, .call => m.imm = imm,
            .call_reg => m.d = r.uintLessThan(u8, 10),
            .lddw => {
                m.d = r.uintLessThan(u8, 10);
                m.imm = r.int(i64);
            },
            .swap => {
                m.d = r.uintLessThan(u8, 10);
                m.ty = ([_]Ty{ .i16, .i32, .i64 })[r.uintLessThan(usize, 3)];
            },
            .load, .store, .fetchadd, .xchg, .cmpxchg => {
                m.d = r.uintLessThan(u8, 10);
                m.off = r.int(i16);
                m.ty = if (op == .load or op == .store) ([_]Ty{ .i8, .i16, .i32, .i64 })[r.uintLessThan(usize, 4)] else if (r.boolean()) .i32 else .i64;
                if (op == .store and r.boolean()) m.imm = imm else m.b = r.uintLessThan(u8, 11);
            },
            .ja => m.off = r.int(i16),
            else => {
                m.d = r.uintLessThan(u8, 10);
                m.ty = if (r.boolean()) .i64 else .i32;
                if (op.isJump()) m.off = r.int(i16);
                if (op == .neg) {} else if (r.boolean()) m.b = r.uintLessThan(u8, 11) else m.imm = switch (op) {
                    .shl, .shr, .sar => r.uintLessThan(u32, m.ty.bits()),
                    .div, .mod => if (imm == 0) 1 else imm,
                    else => imm,
                };
            },
        }
        const w = try encode(m);
        try std.testing.expectEqual(m, try decode(w, if (op == .lddw) rest(m) else r.int(u64)));
    }
}
test "what no instruction can hold is refused" {
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .add, .d = 1, .imm = 1 << 31 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .shl, .ty = .i32, .d = 1, .imm = 32 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .div, .d = 1, .imm = 0 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .mov, .d = fp, .imm = 0 }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .ja, .off = 40000 }));
    try std.testing.expectError(error.Invalid, decode(0, 0));
}
