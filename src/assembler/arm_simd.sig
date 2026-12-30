//! Instructions of 32-bit ARM's Advanced SIMD (NEON) in unified syntax, with those of ARMv8 for
//! AES and SHA. arm.sig asks here first for each name that begins as one of these do; what works
//! on s registers, or on doubles as numbers, stays there. The numbers are those of the Arm
//! Architecture Reference Manual (ARMv8-A, AArch32), as A32 has them: Thumb moves a few bits.
//!
//! None of these instructions can have a condition here, `vdup` and `vmov` from general registers
//! included.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const arm = @import("arm.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Inst = arm.Inst;
const eql = std.mem.eql;

/// The type after the first dot; `letter` 0: only a size.
const Type = struct {
    letter: u8 = 0,
    /// 0 to 3 for 8 to 64 bits.
    log: u32 = 0,

    fn of(w: []const u8) ?Type {
        if (w.len == 0) return null;
        const has = w[0] < '0' or w[0] > '9';
        const n = if (has) w[1..] else w;
        const sizes = [_][]const u8{ "8", "16", "32", "64" };
        for (sizes, 0..) |x, k| if (eql(u8, x, n)) {
            if (has and std.mem.indexOfScalar(u8, "isupf", w[0]) == null) return null;
            return .{ .letter = if (has) w[0] else 0, .log = @intCast(k) };
        };
        return null;
    }
    fn bits(t: Type) u32 {
        return @as(u32, 8) << @intCast(t.log);
    }
};

/// Which types a row is for.
const Class = enum {
    /// i, s or u: the operation is the same.
    i,
    /// s or u, which bit 24 tells.
    su,
    s,
    u,
    /// The size counts.
    n,
    f32,
    p8,
    p64,
    /// Anything, or no type.
    bits,

    fn takes(c: Class, sizes: u32, type_: ?Type) bool {
        if (c == .bits) return true;
        const t = type_ orelse return false;
        if (c != .f32 and c != .p8 and c != .p64 and (sizes >> @intCast(t.log)) & 1 == 0) return false;
        return switch (c) {
            .i => t.letter == 'i' or t.letter == 's' or t.letter == 'u',
            .su => t.letter == 's' or t.letter == 'u',
            .s => t.letter == 's',
            .u => t.letter == 'u',
            .n => t.letter != 'f',
            .f32 => t.letter == 'f' and t.log == 2,
            .p8 => t.letter == 'p' and t.log == 0,
            .p64 => t.letter == 'p' and t.log == 3,
            .bits => unreachable,
        };
    }
};

/// The operands, and where they and the size go.
const Shape = enum {
    /// d, n, m, all of one kind.
    same,
    /// Only d registers.
    same_d,
    /// d, m, n: a shift by registers.
    turned,
    /// `a < b` as `b > a`.
    swapped,
    /// Only q registers, whatever the type says; three or two of them.
    three_q,
    two_q,
    two,
    /// vuzp and vzip: for halves of a d register they are vtrn.
    zip,
    /// A comparison with #0.
    zero,
    /// d from q.
    narrow,
    /// q from d.
    widen,
    long,
    wide,
    high,
    /// The last one a lane.
    lane,
    lane_long,
    right,
    left,
    right_narrow,
    left_long,
    /// Read below: their operands or types are not like the others'.
    convert,
    move,
    not,
    orr,
    dup,
    ext,
    table,
    memory,
};
const Row = struct { []const u8, Shape, Class, u32, u32 };

// Sizes: one bit for each of 8, 16, 32 and 64.
const small = 0b0111;
const all = 0b1111;
const middle = 0b0110;
const large = 0b1110;

const rows = [_]Row{
    .{ "vadd", .same, .i, all, 0xf200_0800 },
    .{ "vadd", .same, .f32, 0, 0xf200_0d00 },
    .{ "vsub", .same, .i, all, 0xf300_0800 },
    .{ "vsub", .same, .f32, 0, 0xf220_0d00 },
    .{ "vmul", .same, .i, small, 0xf200_0910 },
    .{ "vmul", .same, .f32, 0, 0xf300_0d10 },
    .{ "vmul", .same, .p8, 0, 0xf300_0910 },
    .{ "vmul", .lane, .i, middle, 0xf280_0840 },
    .{ "vmul", .lane, .f32, 0, 0xf2a0_0940 },
    .{ "vmla", .same, .i, small, 0xf200_0900 },
    .{ "vmla", .same, .f32, 0, 0xf200_0d10 },
    .{ "vmla", .lane, .i, middle, 0xf280_0040 },
    .{ "vmla", .lane, .f32, 0, 0xf2a0_0140 },
    .{ "vmls", .same, .i, small, 0xf300_0900 },
    .{ "vmls", .same, .f32, 0, 0xf220_0d10 },
    .{ "vmls", .lane, .i, middle, 0xf280_0440 },
    .{ "vmls", .lane, .f32, 0, 0xf2a0_0540 },
    .{ "vfma", .same, .f32, 0, 0xf200_0c10 },
    .{ "vfms", .same, .f32, 0, 0xf220_0c10 },
    .{ "vhadd", .same, .su, small, 0xf200_0000 },
    .{ "vrhadd", .same, .su, small, 0xf200_0100 },
    .{ "vhsub", .same, .su, small, 0xf200_0200 },
    .{ "vqadd", .same, .su, all, 0xf200_0010 },
    .{ "vqsub", .same, .su, all, 0xf200_0210 },
    .{ "vand", .same, .bits, 0, 0xf200_0110 },
    .{ "vbic", .same, .bits, 0, 0xf210_0110 },
    .{ "vbic", .orr, .i, 0b0110, 0x0100_0020 },
    .{ "vorr", .same, .bits, 0, 0xf220_0110 },
    .{ "vorr", .orr, .i, 0b0110, 0x0100_0000 },
    .{ "vorn", .same, .bits, 0, 0xf230_0110 },
    .{ "veor", .same, .bits, 0, 0xf300_0110 },
    .{ "vbsl", .same, .bits, 0, 0xf310_0110 },
    .{ "vbit", .same, .bits, 0, 0xf320_0110 },
    .{ "vbif", .same, .bits, 0, 0xf330_0110 },
    .{ "vceq", .same, .i, small, 0xf300_0810 },
    .{ "vceq", .same, .f32, 0, 0xf200_0e00 },
    .{ "vceq", .zero, .i, small, 0xf3b1_0100 },
    .{ "vceq", .zero, .f32, 0, 0xf3b9_0500 },
    .{ "vcgt", .same, .su, small, 0xf200_0300 },
    .{ "vcgt", .same, .f32, 0, 0xf320_0e00 },
    .{ "vcgt", .zero, .s, small, 0xf3b1_0000 },
    .{ "vcgt", .zero, .f32, 0, 0xf3b9_0400 },
    .{ "vcge", .same, .su, small, 0xf200_0310 },
    .{ "vcge", .same, .f32, 0, 0xf300_0e00 },
    .{ "vcge", .zero, .s, small, 0xf3b1_0080 },
    .{ "vcge", .zero, .f32, 0, 0xf3b9_0480 },
    .{ "vclt", .swapped, .su, small, 0xf200_0300 },
    .{ "vclt", .swapped, .f32, 0, 0xf320_0e00 },
    .{ "vclt", .zero, .s, small, 0xf3b1_0200 },
    .{ "vclt", .zero, .f32, 0, 0xf3b9_0600 },
    .{ "vcle", .swapped, .su, small, 0xf200_0310 },
    .{ "vcle", .swapped, .f32, 0, 0xf300_0e00 },
    .{ "vcle", .zero, .s, small, 0xf3b1_0180 },
    .{ "vcle", .zero, .f32, 0, 0xf3b9_0580 },
    .{ "vacge", .same, .f32, 0, 0xf300_0e10 },
    .{ "vacgt", .same, .f32, 0, 0xf320_0e10 },
    .{ "vacle", .swapped, .f32, 0, 0xf300_0e10 },
    .{ "vaclt", .swapped, .f32, 0, 0xf320_0e10 },
    .{ "vtst", .same, .n, small, 0xf200_0810 },
    .{ "vmax", .same, .su, small, 0xf200_0600 },
    .{ "vmax", .same, .f32, 0, 0xf200_0f00 },
    .{ "vmin", .same, .su, small, 0xf200_0610 },
    .{ "vmin", .same, .f32, 0, 0xf220_0f00 },
    .{ "vmaxnm", .same, .f32, 0, 0xf300_0f10 },
    .{ "vminnm", .same, .f32, 0, 0xf320_0f10 },
    .{ "vabd", .same, .su, small, 0xf200_0700 },
    .{ "vabd", .same, .f32, 0, 0xf320_0d00 },
    .{ "vaba", .same, .su, small, 0xf200_0710 },
    .{ "vrecps", .same, .f32, 0, 0xf200_0f10 },
    .{ "vrsqrts", .same, .f32, 0, 0xf220_0f10 },
    .{ "vqdmulh", .same, .s, middle, 0xf200_0b00 },
    .{ "vqdmulh", .lane, .s, middle, 0xf280_0c40 },
    .{ "vqrdmulh", .same, .s, middle, 0xf300_0b00 },
    .{ "vqrdmulh", .lane, .s, middle, 0xf280_0d40 },
    .{ "vpadd", .same_d, .i, small, 0xf200_0b10 },
    .{ "vpadd", .same_d, .f32, 0, 0xf300_0d00 },
    .{ "vpmax", .same_d, .su, small, 0xf200_0a00 },
    .{ "vpmax", .same_d, .f32, 0, 0xf300_0f00 },
    .{ "vpmin", .same_d, .su, small, 0xf200_0a10 },
    .{ "vpmin", .same_d, .f32, 0, 0xf320_0f00 },
    .{ "vshl", .turned, .su, all, 0xf200_0400 },
    .{ "vqshl", .turned, .su, all, 0xf200_0410 },
    .{ "vrshl", .turned, .su, all, 0xf200_0500 },
    .{ "vqrshl", .turned, .su, all, 0xf200_0510 },
    // by a number
    .{ "vshr", .right, .su, all, 0xf280_0010 },
    .{ "vsra", .right, .su, all, 0xf280_0110 },
    .{ "vrshr", .right, .su, all, 0xf280_0210 },
    .{ "vrsra", .right, .su, all, 0xf280_0310 },
    .{ "vsri", .right, .n, all, 0xf380_0410 },
    .{ "vshl", .left, .i, all, 0xf280_0510 },
    .{ "vsli", .left, .n, all, 0xf380_0510 },
    .{ "vqshlu", .left, .s, all, 0xf380_0610 },
    .{ "vqshl", .left, .su, all, 0xf280_0710 },
    .{ "vshrn", .right_narrow, .i, large, 0xf280_0810 },
    .{ "vrshrn", .right_narrow, .i, large, 0xf280_0850 },
    .{ "vqshrun", .right_narrow, .s, large, 0xf380_0810 },
    .{ "vqrshrun", .right_narrow, .s, large, 0xf380_0850 },
    .{ "vqshrn", .right_narrow, .su, large, 0xf280_0910 },
    .{ "vqrshrn", .right_narrow, .su, large, 0xf280_0950 },
    .{ "vshll", .left_long, .su, small, 0xf280_0a10 },
    .{ "vshll", .left_long, .i, small, 0 },
    .{ "vmovl", .widen, .su, small, 0xf280_0a10 },
    // of two sizes
    .{ "vaddl", .long, .su, small, 0xf280_0000 },
    .{ "vsubl", .long, .su, small, 0xf280_0200 },
    .{ "vabal", .long, .su, small, 0xf280_0500 },
    .{ "vabdl", .long, .su, small, 0xf280_0700 },
    .{ "vmlal", .long, .su, small, 0xf280_0800 },
    .{ "vmlal", .lane_long, .su, middle, 0xf280_0240 },
    .{ "vmlsl", .long, .su, small, 0xf280_0a00 },
    .{ "vmlsl", .lane_long, .su, middle, 0xf280_0640 },
    .{ "vmull", .long, .su, small, 0xf280_0c00 },
    .{ "vmull", .long, .p8, 0, 0xf280_0e00 },
    .{ "vmull", .long, .p64, 0, 0xf2a0_0e00 },
    .{ "vmull", .lane_long, .su, middle, 0xf280_0a40 },
    .{ "vqdmlal", .long, .s, middle, 0xf280_0900 },
    .{ "vqdmlal", .lane_long, .s, middle, 0xf280_0340 },
    .{ "vqdmlsl", .long, .s, middle, 0xf280_0b00 },
    .{ "vqdmlsl", .lane_long, .s, middle, 0xf280_0740 },
    .{ "vqdmull", .long, .s, middle, 0xf280_0d00 },
    .{ "vqdmull", .lane_long, .s, middle, 0xf280_0b40 },
    .{ "vaddw", .wide, .su, small, 0xf280_0100 },
    .{ "vsubw", .wide, .su, small, 0xf280_0300 },
    .{ "vaddhn", .high, .i, large, 0xf280_0400 },
    .{ "vraddhn", .high, .i, large, 0xf380_0400 },
    .{ "vsubhn", .high, .i, large, 0xf280_0600 },
    .{ "vrsubhn", .high, .i, large, 0xf380_0600 },
    // of two registers
    .{ "vrev64", .two, .n, small, 0xf3b0_0000 },
    .{ "vrev32", .two, .n, 0b0011, 0xf3b0_0080 },
    .{ "vrev16", .two, .n, 0b0001, 0xf3b0_0100 },
    .{ "vpaddl", .two, .s, small, 0xf3b0_0200 },
    .{ "vpaddl", .two, .u, small, 0xf3b0_0280 },
    .{ "vpadal", .two, .s, small, 0xf3b0_0600 },
    .{ "vpadal", .two, .u, small, 0xf3b0_0680 },
    .{ "vcls", .two, .s, small, 0xf3b0_0400 },
    .{ "vclz", .two, .i, small, 0xf3b0_0480 },
    .{ "vcnt", .two, .n, 0b0001, 0xf3b0_0500 },
    .{ "vqabs", .two, .s, small, 0xf3b0_0700 },
    .{ "vqneg", .two, .s, small, 0xf3b0_0780 },
    .{ "vabs", .two, .s, small, 0xf3b1_0300 },
    .{ "vabs", .two, .f32, 0, 0xf3b9_0700 },
    .{ "vneg", .two, .s, small, 0xf3b1_0380 },
    .{ "vneg", .two, .f32, 0, 0xf3b9_0780 },
    .{ "vswp", .two, .bits, 0, 0xf3b2_0000 },
    .{ "vtrn", .two, .n, small, 0xf3b2_0080 },
    .{ "vuzp", .zip, .n, small, 0xf3b2_0100 },
    .{ "vzip", .zip, .n, small, 0xf3b2_0180 },
    .{ "vrecpe", .two, .u, 0b0100, 0xf3b3_0400 },
    .{ "vrecpe", .two, .f32, 0, 0xf3bb_0500 },
    .{ "vrsqrte", .two, .u, 0b0100, 0xf3b3_0480 },
    .{ "vrsqrte", .two, .f32, 0, 0xf3bb_0580 },
    .{ "vrintn", .two, .f32, 0, 0xf3ba_0400 },
    .{ "vrintx", .two, .f32, 0, 0xf3ba_0480 },
    .{ "vrinta", .two, .f32, 0, 0xf3ba_0500 },
    .{ "vrintz", .two, .f32, 0, 0xf3ba_0580 },
    .{ "vrintm", .two, .f32, 0, 0xf3ba_0680 },
    .{ "vrintp", .two, .f32, 0, 0xf3ba_0780 },
    .{ "vmovn", .narrow, .i, large, 0xf3b2_0200 },
    .{ "vqmovun", .narrow, .s, large, 0xf3b2_0240 },
    .{ "vqmovn", .narrow, .s, large, 0xf3b2_0280 },
    .{ "vqmovn", .narrow, .u, large, 0xf3b2_02c0 },
    .{ "vcvt", .convert, .bits, 0, 0 },
    .{ "vcvta", .convert, .bits, 0, 0xf3bb_0000 },
    .{ "vcvtn", .convert, .bits, 0, 0xf3bb_0100 },
    .{ "vcvtp", .convert, .bits, 0, 0xf3bb_0200 },
    .{ "vcvtm", .convert, .bits, 0, 0xf3bb_0300 },
    .{ "vmov", .move, .bits, 0, 0 },
    .{ "vmvn", .two, .bits, 0, 0xf3b0_0580 },
    .{ "vmvn", .not, .i, 0b0110, 0 },
    .{ "vdup", .dup, .n, small, 0 },
    .{ "vext", .ext, .n, all, 0xf2b0_0000 },
    .{ "vtbl", .table, .n, 0b0001, 0xf3b0_0800 },
    .{ "vtbx", .table, .n, 0b0001, 0xf3b0_0840 },
    .{ "vld1", .memory, .n, all, 1 },
    .{ "vld2", .memory, .n, small, 2 },
    .{ "vld3", .memory, .n, small, 3 },
    .{ "vld4", .memory, .n, small, 4 },
    .{ "vst1", .memory, .n, all, 1 },
    .{ "vst2", .memory, .n, small, 2 },
    .{ "vst3", .memory, .n, small, 3 },
    .{ "vst4", .memory, .n, small, 4 },
    // ARMv8
    .{ "aese", .two_q, .n, 0b0001, 0xf3b0_0300 },
    .{ "aesd", .two_q, .n, 0b0001, 0xf3b0_0340 },
    .{ "aesmc", .two_q, .n, 0b0001, 0xf3b0_0380 },
    .{ "aesimc", .two_q, .n, 0b0001, 0xf3b0_03c0 },
    .{ "sha1h", .two_q, .n, 0b0100, 0xf3b9_02c0 },
    .{ "sha1su1", .two_q, .n, 0b0100, 0xf3ba_0380 },
    .{ "sha256su0", .two_q, .n, 0b0100, 0xf3ba_03c0 },
    .{ "sha1c", .three_q, .n, 0b0100, 0xf200_0c40 },
    .{ "sha1p", .three_q, .n, 0b0100, 0xf210_0c40 },
    .{ "sha1m", .three_q, .n, 0b0100, 0xf220_0c40 },
    .{ "sha1su0", .three_q, .n, 0b0100, 0xf230_0c40 },
    .{ "sha256h", .three_q, .n, 0b0100, 0xf300_0c40 },
    .{ "sha256h2", .three_q, .n, 0b0100, 0xf310_0c40 },
    .{ "sha256su1", .three_q, .n, 0b0100, 0xf320_0c40 },
};

const Operand = union(enum) {
    d: u32,
    /// Half its first d register's number.
    q: u32,
    lane: struct { d: u32, x: u32 },
    general: u32,
    number: i64,
    real: f64,

    /// The number of its first d register.
    fn at(o: Operand) ?u32 {
        return switch (o) {
            .d => |n| n,
            .q => |n| 2 * n,
            else => null,
        };
    }
};

fn inD(n: u32) u32 {
    return Inst.inD(n, true);
}
fn inN(n: u32) u32 {
    return Inst.inN(n, true);
}
fn inM(n: u32) u32 {
    return Inst.inM(n, true);
}

/// Whether it was one of these.
pub fn instruction(a: *Asm, word: []const u8, l: *Lex) Error!bool {
    const dot = std.mem.indexOfScalar(u8, word, '.') orelse word.len;
    const name = word[0..dot];
    const shape: Shape = for (rows) |r| {
        if (eql(u8, r[0], name)) break r[1];
    } else return false;
    const text = if (dot < word.len) word[dot + 1 ..] else "";
    var i: Inst = .{ .a = a, .l = l, .thumb = a.arm.thumb, .name = name, .types = text };
    if (!isVector(&i, shape)) return false;
    if (i.thumb and a.arm.it_left != 0) return a.unsupported("'{s}' inside of an it block is not supported", .{word});

    const t = Type.of(text);
    switch (shape) {
        .table => try tables(&i, t),
        .memory => try memory(&i, t),
        else => {
            var ops: [4]Operand = undefined;
            var n: usize = 0;
            while (true) {
                if (n == ops.len) return a.fail("'{s}' has too many operands", .{word});
                ops[n] = try operand(&i, n);
                n += 1;
                if (!i.more()) break;
                try i.comma();
            }
            const w = try choose(&i, t, ops[0..n]) orelse blk: {
                // The first source is the destination where only one is written.
                if (n >= 2 and n < 4) {
                    var longer: [4]Operand = undefined;
                    longer[0] = ops[0];
                    @memcpy(longer[1..][0..n], ops[0..n]);
                    if (try choose(&i, t, longer[0 .. n + 1])) |x| break :blk x;
                }
                return a.fail("'{s}' does not exist with these operands", .{word});
            };
            if (w >> 28 != 0xf) {
                // From and to general registers: the same in both sets, like a coprocessor's.
                try i.co(w, false);
            } else try put(&i, w);
        },
    }
    return true;
}
fn put(i: *Inst, w: u32) Error!void {
    if (!i.thumb) return i.a.word32(w);
    if (w >> 24 == 0xf4) return i.t32(0xf900_0000 | (w & 0xff_ffff));
    return i.t32(0xef00_0000 | (((w >> 24) & 1) << 28) | (w & 0xff_ffff));
}

/// Its operands say that it is not one of arm.sig's instructions of the same name.
fn isVector(i: *Inst, shape: Shape) bool {
    switch (shape) {
        .memory, .table, .dup, .two_q, .three_q => return true,
        else => {},
    }
    const l = i.l;
    const save = l.i;
    defer l.i = save;
    const x = i.tryAny() orelse return false;
    if (x.kind == .q) return true;
    if (std.mem.indexOf(u8, i.types, "f64") != null) return false;
    if (shape != .move) return x.kind == .d;
    const t = Type.of(i.types) orelse {
        // Between doubles without a type.
        if (i.types.len != 0 or x.kind != .d or !l.eat(',')) return false;
        const y = i.tryAny() orelse return false;
        return y.kind == .d;
    };
    if (x.kind == .d) return t.letter != 0 or t.log != 2;
    return x.kind == .r and t.log < 2;
}

fn operand(i: *Inst, k: usize) Error!Operand {
    const l = i.l;
    const c = l.peek();
    if (k > 0 and (c == '#' or c == '-' or c == '(' or c == '~' or (c >= '0' and c <= '9'))) {
        i.hash();
        l.skip();
        // One with a dot is no integer.
        var at = l.i;
        while (at < l.s.len and l.s[at] != ',') : (at += 1) if (l.s[at] == '.') return .{ .real = try i.floatNumber() };
        return .{ .number = try i.a.absolute(l) };
    }
    const r = i.tryAny() orelse return i.a.fail("not a register: '{s}'", .{l.rest()});
    switch (r.kind) {
        .r => return .{ .general = r.n },
        .q => return .{ .q = r.n },
        .d => {
            if (!l.eat('[')) return .{ .d = r.n };
            const x = try i.number(0, 7);
            if (!l.eat(']')) return i.a.fail("missing ']'", .{});
            return .{ .lane = .{ .d = r.n, .x = x } };
        },
        else => return i.a.fail("'{s}' does not work with such a register", .{i.name}),
    }
}

/// The instruction, if a row is for this type and these operands.
fn choose(i: *Inst, t: ?Type, ops: []const Operand) Error!?u32 {
    for (rows) |r| {
        if (!eql(u8, r[0], i.name) or !r[2].takes(r[3], t)) continue;
        if (try encode(i, r, t orelse .{}, ops)) |w| return w;
    }
    return null;
}
fn encode(i: *Inst, r: Row, t: Type, ops: []const Operand) Error!?u32 {
    const is_float = r[2] == .f32 or r[2] == .p8 or r[2] == .p64 or r[2] == .bits;
    // Where nothing else says it, the row has the size already.
    const log: u32 = if (is_float) 0 else t.log;
    const u: u32 = if (r[2] == .su and t.letter == 'u') 1 << 24 else 0;
    const w = r[4] | u;
    const d = ops[0].at() orelse {
        if (r[1] == .move) return move(i, t, ops);
        return null;
    };
    const is_q = ops[0] == .q;
    const q: u32 = if (is_q) 1 << 6 else 0;
    switch (r[1]) {
        .same, .same_d, .turned, .swapped, .three_q => {
            if (ops.len != 3) return null;
            const n = ops[1].at() orelse return null;
            const m = ops[2].at() orelse return null;
            if ((ops[1] == .q) != is_q or (ops[2] == .q) != is_q) return null;
            if (r[1] == .same_d and is_q) return null;
            if (r[1] == .three_q) return if (is_q) w | inD(d) | inN(n) | inM(m) else null;
            const other = r[1] == .turned or r[1] == .swapped;
            return w | (log << 20) | q | inD(d) | inN(if (other) m else n) | inM(if (other) n else m);
        },
        .two, .zip, .two_q => {
            if (ops.len != 2) return null;
            const m = ops[1].at() orelse return null;
            if ((ops[1] == .q) != is_q) return null;
            if (r[1] == .two_q) return if (is_q) w | inD(d) | inM(m) else null;
            const x: u32 = if (r[1] == .zip and !is_q and log == 2) 0xf3b2_0080 else w;
            return x | (log << 18) | q | inD(d) | inM(m);
        },
        .zero => {
            if (ops.len != 3) return null;
            const m = ops[1].at() orelse return null;
            const none = switch (ops[2]) {
                .number => |x| x == 0,
                .real => |x| x == 0,
                else => false,
            };
            if ((ops[1] == .q) != is_q or !none) return null;
            return w | (log << 18) | q | inD(d) | inM(m);
        },
        .narrow => {
            if (ops.len != 2 or is_q or ops[1] != .q) return null;
            return w | ((log - 1) << 18) | inD(d) | inM(ops[1].at().?);
        },
        .widen => {
            if (ops.len != 2 or !is_q or ops[1] != .d) return null;
            return w | (t.bits() << 16) | inD(d) | inM(ops[1].d);
        },
        .long, .wide, .high => {
            if (ops.len != 3) return null;
            const n = ops[1].at() orelse return null;
            const m = ops[2].at() orelse return null;
            // Which of the three are q registers.
            const want: [3]bool = switch (r[1]) {
                .long => .{ true, false, false },
                .wide => .{ true, true, false },
                else => .{ false, true, true },
            };
            for (ops, want) |x, y| if ((x == .q) != y) return null;
            return w | ((if (r[1] == .high) log - 1 else log) << 20) | inD(d) | inN(n) | inM(m);
        },
        .lane, .lane_long => {
            if (ops.len != 3 or ops[2] != .lane) return null;
            const n = ops[1].at() orelse return null;
            const x = ops[2].lane;
            const long = r[1] == .lane_long;
            if (if (long) !is_q or ops[1] == .q else (ops[1] == .q) != is_q) return null;
            const half = t.log == 1;
            if (x.d >= @as(u32, if (half) 8 else 16) or x.x >= @as(u32, if (half) 4 else 2)) return null;
            const m = if (half) x.d | ((x.x & 1) << 3) | ((x.x >> 1) << 5) else x.d | (x.x << 5);
            return w | (log << 20) | (if (!long and is_q) @as(u32, 1 << 24) else 0) | inD(d) | inN(n) | m;
        },
        .right, .left, .right_narrow, .left_long => {
            if (ops.len != 3 or ops[2] != .number) return null;
            const m = ops[1].at() orelse return null;
            const from_q = ops[1] == .q;
            const size: i64 = t.bits();
            const n = ops[2].number;
            var field: i64 = undefined;
            switch (r[1]) {
                .right => {
                    if (from_q != is_q or n < 1 or n > size) return null;
                    field = 2 * size - n;
                },
                .left => {
                    if (from_q != is_q or n < 0 or n >= size) return null;
                    field = size + n;
                },
                .right_narrow => {
                    if (is_q or !from_q or n < 1 or n > @divExact(size, 2)) return null;
                    return w | (@as(u32, @intCast(size - n)) << 16) | inD(d) | inM(m);
                },
                else => {
                    if (!is_q or from_q) return null;
                    // By all of its bits: another instruction, and the sign does not matter.
                    if (n == size) return 0xf3b2_0300 | (log << 18) | inD(d) | inM(m);
                    if (r[4] == 0 or n < 0 or n > size) return null;
                    return w | (@as(u32, @intCast(size + n)) << 16) | inD(d) | inM(m);
                },
            }
            const f: u32 = @intCast(field);
            return w | ((f & 63) << 16) | ((f >> 6) << 7) | q | inD(d) | inM(m);
        },
        .convert => return convert(i, r, ops, d, q),
        .move => return move(i, t, ops),
        .not, .orr => {
            if (ops.len != 2 and !(ops.len == 3 and std.meta.eql(ops[0], ops[1]))) return null;
            const value = ops[ops.len - 1];
            if (value != .number) return null;
            const x = pattern(t, value.number, r[1] == .orr) orelse return null;
            const flags: u32 = if (r[1] == .not) 0x20 else (r[4] & 0x20) | 0x100;
            return 0xf280_0010 | x | flags | q | inD(d);
        },
        .dup => {
            if (ops.len != 2) return null;
            switch (ops[1]) {
                .general => |n| {
                    const size: u32 = switch (log) {
                        0 => 1 << 22,
                        1 => 1 << 5,
                        else => 0,
                    };
                    return 0x0e80_0b10 | size | (if (is_q) @as(u32, 1 << 21) else 0) | inN(d) | (n << 12);
                },
                .lane => |x| {
                    if (x.x >= @as(u32, 8) >> @intCast(log)) return null;
                    const which = ((2 * x.x + 1) << @intCast(log)) << 16;
                    return 0xf3b0_0c00 | which | q | inD(d) | inM(x.d);
                },
                else => return null,
            }
        },
        .ext => {
            if (ops.len != 4 or ops[3] != .number) return null;
            const n = ops[1].at() orelse return null;
            const m = ops[2].at() orelse return null;
            if ((ops[1] == .q) != is_q or (ops[2] == .q) != is_q) return null;
            const lanes: i64 = @as(i64, if (is_q) 16 else 8) >> @intCast(log);
            const x = ops[3].number;
            if (x < 0 or x >= lanes) return null;
            return w | ((@as(u32, @intCast(x)) << @intCast(log)) << 8) | q | inD(d) | inN(n) | inM(m);
        },
        .table, .memory => return null,
    }
}

fn convert(i: *Inst, r: Row, ops: []const Operand, d: u32, q: u32) ?u32 {
    const m = if (ops.len >= 2) ops[1].at() orelse return null else return null;
    const same = (ops[1] == .q) == (q != 0);
    const w = i.types;
    if (r[4] != 0) {
        // With a rounding of its own (ARMv8).
        const u: u32 = if (eql(u8, w, "u32.f32")) 0x80 else if (eql(u8, w, "s32.f32")) 0 else return null;
        return if (same and ops.len == 2) r[4] | u | q | inD(d) | inM(m) else null;
    }
    if (eql(u8, w, "f16.f32")) return if (ops.len == 2 and q == 0 and ops[1] == .q) 0xf3b6_0600 | inD(d) | inM(m) else null;
    if (eql(u8, w, "f32.f16")) return if (ops.len == 2 and q != 0 and ops[1] == .d) 0xf3b6_0700 | inD(d) | inM(m) else null;
    const kinds = [_]struct { []const u8, u32, u32 }{
        .{ "f32.s32", 0xf3bb_0600, 0xf280_0e10 }, .{ "f32.u32", 0xf3bb_0680, 0xf380_0e10 },
        .{ "s32.f32", 0xf3bb_0700, 0xf280_0f10 }, .{ "u32.f32", 0xf3bb_0780, 0xf380_0f10 },
    };
    if (!same) return null;
    for (kinds) |x| if (eql(u8, x[0], w)) {
        if (ops.len == 2) return x[1] | q | inD(d) | inM(m);
        // Of numbers with so many bits behind the point.
        if (ops.len != 3 or ops[2] != .number or ops[2].number < 1 or ops[2].number > 32) return null;
        return x[2] | (@as(u32, @intCast(64 - ops[2].number)) << 16) | q | inD(d) | inM(m);
    };
    return null;
}

fn move(i: *Inst, t: Type, ops: []const Operand) Error!?u32 {
    if (ops.len != 2) return null;
    switch (ops[0]) {
        // A lane from or to a general register. 32 bits are arm.sig's.
        .lane => |x| {
            if (ops[1] != .general or t.letter == 'f') return null;
            return 0x0e00_0b10 | (laneBits(t, x.x) orelse return null) | inN(x.d) | (ops[1].general << 12);
        },
        .general => |n| {
            if (ops[1] != .lane) return null;
            const u: u32 = switch (t.letter) {
                's' => 0,
                'u' => 1 << 23,
                else => return null,
            };
            const x = ops[1].lane;
            return 0x0e10_0b10 | u | (laneBits(t, x.x) orelse return null) | inN(x.d) | (n << 12);
        },
        else => {},
    }
    const d = ops[0].at() orelse return null;
    const q: u32 = if (ops[0] == .q) 1 << 6 else 0;
    if (ops[1].at()) |m| {
        // vorr with the same register twice.
        if ((ops[1] == .q) != (q != 0)) return null;
        return 0xf220_0110 | q | inD(d) | inN(m) | inM(m);
    }
    if (i.types.len == 0) return null;
    const top = 0xf280_0010 | q | inD(d);
    if (t.letter == 'f') {
        const v: f64 = switch (ops[1]) {
            .real => |x| x,
            .number => |x| @floatFromInt(x),
            else => return null,
        };
        if (t.log != 2) return null;
        // 0 has no such form, but its bits do.
        if (v == 0 and !std.math.signbit(v)) return top;
        return top | 0xf00 | eight(arm.floatBits(v) orelse return null);
    }
    if (t.letter != 'i' or ops[1] != .number) return null;
    const v = ops[1].number;
    if (t.log == 0) return if (v >= -128 and v <= 255) top | 0xe00 | eight(@intCast(v & 0xff)) else null;
    if (t.log == 3) {
        // Each byte all bits or none.
        var x: u32 = 0;
        const whole: u64 = @bitCast(v);
        for (0..8) |k| {
            const b: u8 = @truncate(whole >> @intCast(8 * k));
            if (b == 0xff) x |= @as(u32, 1) << @intCast(k) else if (b != 0) return null;
        }
        return top | 0xe20 | eight(x);
    }
    if (pattern(t, v, false)) |x| return top | x;
    // All other bits: vmvn.
    const lim = @as(i64, 1) << @intCast(t.bits());
    if (v < -@divExact(lim, 2) or v >= lim) return null;
    if (pattern(t, ~v & (lim - 1), false)) |x| return top | x | 0x20;
    return null;
}
/// The lane, and what tells its size, in moves of 8 and 16 bits.
fn laneBits(t: Type, x: u32) ?u32 {
    if (t.log == 0 and x < 8) return (1 << 22) | ((x >> 2) << 21) | ((x & 3) << 5);
    if (t.log == 1 and x < 4) return ((x >> 1) << 21) | ((x & 1) << 6) | (1 << 5);
    // With a letter arm.sig does not know it.
    if (t.log == 2 and x < 2) return x << 21;
    return null;
}
/// Eight bits as these instructions divide them.
fn eight(x: u32) u32 {
    return ((x >> 7) << 24) | (((x >> 4) & 7) << 16) | (x & 15);
}
/// The bits and the form of a number that all lanes of 16 or 32 bits get. `plain`: only eight
/// bits and zeros.
fn pattern(t: Type, v0: i64, plain: bool) ?u32 {
    if (t.log != 1 and t.log != 2) return null;
    const lim = @as(i64, 1) << @intCast(t.bits());
    if (v0 < -@divExact(lim, 2) or v0 >= lim) return null;
    const v: u32 = @intCast(v0 & (lim - 1));
    for (0..t.bits() / 8) |k| {
        const by: u5 = @intCast(8 * k);
        if (v & ~(@as(u32, 0xff) << by) != 0) continue;
        const form = @as(u32, if (t.log == 1) 8 else 0) + 2 * @as(u32, @intCast(k));
        return (form << 8) | eight(v >> by);
    }
    if (plain or t.log == 1) return null;
    if (v & 0xffff_00ff == 0xff) return 0xc00 | eight(v >> 8);
    if (v & 0xff00_ffff == 0xffff) return 0xd00 | eight(v >> 16);
    return null;
}

/// vtbl.8 d0, {d1, d2}, d3
fn tables(i: *Inst, t: ?Type) Error!void {
    const w: u32 = for (rows) |r| {
        if (eql(u8, r[0], i.name) and r[2].takes(r[3], t)) break r[4];
    } else return i.a.fail("'{s}' needs the type 8", .{i.name});
    const d = try i.kind(.d);
    try i.comma();
    const x = try list(i);
    if (x.count > 4 or x.step != 1 or x.lane != .whole) return i.a.fail("'{s}' takes one to four registers next to each other", .{i.name});
    try i.comma();
    return put(i, w | ((x.count - 1) << 8) | inD(d) | inN(x.first) | inM(try i.kind(.d)));
}

const List = struct {
    first: u32,
    count: u32 = 0,
    step: u32 = 1,
    lane: union(enum) { whole, every, one: u32 } = .whole,
};
/// {d0, d1}, {d0-d3}, {q0, q1}, {d0, d2}, {d0[1], d1[1]}, {d0[], d1[]}
fn list(i: *Inst) Error!List {
    const l = i.l;
    const a = i.a;
    // One alone may stand without the braces.
    const braces = l.eat('{');
    var x: List = .{ .first = 0 };
    var last: u32 = 0;
    while (true) {
        const r = i.tryAny() orelse return a.fail("not a register: '{s}'", .{l.rest()});
        if (r.kind != .d and r.kind != .q) return a.fail("the list needs registers of 8 or 16 bytes", .{});
        const each: u32 = if (r.kind == .q) 2 else 1;
        var n = each * r.n;
        var end = n + each - 1;
        var lane: @FieldType(List, "lane") = .whole;
        if (r.kind == .d and l.eat('[')) {
            if (l.eat(']')) lane = .every else {
                lane = .{ .one = try i.number(0, 7) };
                if (!l.eat(']')) return a.fail("missing ']'", .{});
            }
        } else if (l.eat('-')) {
            const e = try i.kind(r.kind);
            if (e < r.n) return a.fail("the registers of a list go up", .{});
            end = each * e + each - 1;
        }
        if (x.count == 0) {
            x.first = n;
            x.lane = lane;
            last = n;
            x.count = 1;
            n += 1;
        } else {
            if (!std.meta.eql(lane, x.lane)) return a.fail("all registers of the list need the same lane", .{});
            if (x.count == 1 and n == last + 2) x.step = 2;
        }
        while (n <= end) : (n += 1) {
            if (n != last + x.step) return a.fail("the registers of this list follow each other", .{});
            last = n;
            x.count += 1;
        }
        if (!braces or !l.eat(',')) break;
    }
    if (braces and !l.eat('}')) return a.fail("missing '}}'", .{});
    return x;
}

/// vld1.8 {d0, d1}, [r0:64]!
fn memory(i: *Inst, type_: ?Type) Error!void {
    const a = i.a;
    const l = i.l;
    const n: u32 = i.name[3] - '0';
    const loads = i.name[1] == 'l';
    const t = type_ orelse return a.fail("'{s}' needs a type", .{i.name});
    if (t.log == 3 and n != 1) return a.fail("'{s}' has no elements of 64 bits", .{i.name});
    const x = try list(i);
    try i.comma();
    if (!l.eat('[')) return a.fail("not an address: '{s}'", .{l.rest()});
    const base = try i.reg();
    if (base == 15) return a.fail("'{s}' cannot use pc", .{i.name});
    // The alignment it promises, in bits.
    var promise: u32 = 0;
    _ = l.eat(',');
    if (l.eat(':')) promise = try i.number(8, 256);
    if (!l.eat(']')) return a.fail("missing ']'", .{});
    var after: u32 = 15;
    if (l.eat('!')) after = 13 else if (i.more()) {
        try i.comma();
        after = try i.reg();
        if (after == 13 or after == 15) return a.fail("'{s}' cannot add this register", .{i.name});
    }
    const w = (base << 16) | after | inD(x.first) | (if (loads) @as(u32, 1 << 21) else 0);
    const wrong = "'{s}' does not exist with this list";
    if (x.first + (x.count - 1) * x.step > 31) return a.fail(wrong, .{i.name});
    const size = t.log;
    switch (x.lane) {
        .whole => {
            const form: u32 = switch (n) {
                1 => if (x.step != 1) return a.fail(wrong, .{i.name}) else switch (x.count) {
                    1 => 7,
                    2 => 10,
                    3 => 6,
                    4 => 2,
                    else => return a.fail(wrong, .{i.name}),
                },
                2 => if (x.count == 2) (if (x.step == 1) @as(u32, 8) else 9) else if (x.count == 4 and x.step == 1) 3 else return a.fail(wrong, .{i.name}),
                3 => if (x.count == 3) (if (x.step == 1) @as(u32, 4) else 5) else return a.fail(wrong, .{i.name}),
                else => if (x.count == 4) (if (x.step == 1) @as(u32, 0) else 1) else return a.fail(wrong, .{i.name}),
            };
            // 128 bits need two registers, or four; 256 need four.
            const how: u32 = switch (promise) {
                0 => 0,
                64 => 1,
                128 => if (x.count == 2 or x.count == 4) 2 else return a.fail("this alignment is not possible here", .{}),
                256 => if (x.count == 4) 3 else return a.fail("this alignment is not possible here", .{}),
                else => return a.fail("this alignment is not possible here", .{}),
            };
            return put(i, 0xf400_0000 | w | (form << 8) | (size << 6) | (how << 4));
        },
        .every => {
            if (!loads or t.log > 2) return a.fail(wrong, .{i.name});
            const many = n == 1 and x.count == 2;
            if ((x.count != n and !many) or (n == 1 and x.step != 1)) return a.fail(wrong, .{i.name});
            const bit: u32 = if (many or x.step == 2) 1 << 5 else 0;
            var kind = size;
            var how: u32 = 0;
            if (promise != 0) {
                const unit = t.bits();
                const good = switch (n) {
                    1 => unit > 8 and promise == unit,
                    2 => promise == 2 * unit,
                    3 => false,
                    else => promise == @min(64, 4 * unit) or (unit == 32 and promise == 128),
                };
                if (!good) return a.fail("this alignment is not possible here", .{});
                how = 1 << 4;
                if (promise == 128) kind = 3;
            }
            return put(i, 0xf480_0c00 | w | ((n - 1) << 8) | (kind << 6) | bit | how);
        },
        .one => |k| {
            if (x.count != n or t.log > 2 or k >= @as(u32, 8) >> @intCast(size)) return a.fail(wrong, .{i.name});
            if (x.step == 2 and size == 0) return a.fail(wrong, .{i.name});
            var bits = k << @intCast(5 + size);
            if (x.step == 2) bits |= @as(u32, 1) << @intCast(4 + size);
            if (promise != 0) {
                const unit = t.bits();
                bits |= switch (n) {
                    1 => if (unit > 8 and promise == unit) @as(u32, if (unit == 32) 3 else 1) << 4 else 0,
                    2 => if (promise == 2 * unit) 1 << 4 else 0,
                    3 => 0,
                    else => if (unit == 32 and promise == 128) 2 << 4 else if (promise == @min(64, 4 * unit)) 1 << 4 else 0,
                };
                if (bits & (@as(u32, if (size == 2) 3 else 1) << 4) == 0) return a.fail("this alignment is not possible here", .{});
            }
            return put(i, 0xf480_0000 | w | (size << 10) | ((n - 1) << 8) | bits);
        },
    }
}

// The words are worked out by hand from the encodings in the manual.
test "vectors in both sets" {
    const t = [_]struct { []const u8, u32, u32 }{
        .{ "vadd.i32 q8, q8, q9", 0xf26008e2, 0xef6008e2 },
        .{ "vadd.i32 d0, d1, d2", 0xf2210802, 0xef210802 },
        .{ "vadd.f32 q0, q1, q2", 0xf2020d44, 0xef020d44 },
        .{ "vsub.i8 q8, q8, q9", 0xf34008e2, 0xff4008e2 },
        .{ "vmul.i16 q8, q9", 0xf25009f2, 0xef5009f2 },
        .{ "vmul.i16 q0, q1, d2[3]", 0xf392086a, 0xff92086a },
        .{ "vmla.f32 d0, d1, d2[1]", 0xf2a10162, 0xefa10162 },
        .{ "vfma.f32 q8, q9, q10", 0xf2420cf4, 0xef420cf4 },
        .{ "vqadd.u8 q0, q0, q1", 0xf3000052, 0xff000052 },
        .{ "veor q8, q8, q9", 0xf34001f2, 0xff4001f2 },
        .{ "vbsl d0, d1, d2", 0xf3110112, 0xff110112 },
        .{ "vceq.i8 d0, d1, #0", 0xf3b10101, 0xffb10101 },
        .{ "vclt.s16 q0, q1, q2", 0xf2140342, 0xef140342 },
        .{ "vcge.f32 q8, q8, q9", 0xf3400ee2, 0xff400ee2 },
        .{ "vpadd.i32 d0, d1, d2", 0xf2210b12, 0xef210b12 },
        .{ "vshl.s32 q0, q1, q2", 0xf2240442, 0xef240442 },
        .{ "vshl.i32 q8, q8, #3", 0xf2e30570, 0xefe30570 },
        .{ "vshr.u64 q8, q8, #1", 0xf3ff00f0, 0xffff00f0 },
        .{ "vsri.8 d0, d1, #8", 0xf3880411, 0xff880411 },
        .{ "vshrn.i16 d0, q1, #8", 0xf2880812, 0xef880812 },
        .{ "vshll.u8 q0, d2, #1", 0xf3890a12, 0xff890a12 },
        .{ "vshll.i8 q0, d2, #8", 0xf3b20302, 0xffb20302 },
        .{ "vmovl.u8 q0, d2", 0xf3880a12, 0xff880a12 },
        .{ "vmovn.i32 d0, q1", 0xf3b60202, 0xffb60202 },
        .{ "vmull.s16 q0, d2, d3", 0xf2920c03, 0xef920c03 },
        .{ "vmull.p64 q0, d2, d3", 0xf2a20e03, 0xefa20e03 },
        .{ "vaddw.u8 q0, q1, d4", 0xf3820104, 0xff820104 },
        .{ "vaddhn.i16 d0, q1, q2", 0xf2820404, 0xef820404 },
        .{ "vrev64.8 q0, q1", 0xf3b00042, 0xffb00042 },
        .{ "vpaddl.u8 q0, q1", 0xf3b002c2, 0xffb002c2 },
        .{ "vcnt.8 d0, d1", 0xf3b00501, 0xffb00501 },
        .{ "vneg.s32 q0, q0", 0xf3b903c0, 0xffb903c0 },
        .{ "vswp d0, d1", 0xf3b20001, 0xffb20001 },
        .{ "vzip.32 d0, d1", 0xf3ba0081, 0xffba0081 },
        .{ "vzip.32 q0, q1", 0xf3ba01c2, 0xffba01c2 },
        .{ "vcvt.f32.s32 q0, q1", 0xf3bb0642, 0xffbb0642 },
        .{ "vcvt.s32.f32 d0, d1, #16", 0xf2b00f11, 0xefb00f11 },
        .{ "vmov q8, q9", 0xf26201f2, 0xef6201f2 },
        .{ "vmov d0, d17", 0xf22101b1, 0xef2101b1 },
        .{ "vmov.i32 q8, #0", 0xf2c00050, 0xefc00050 },
        .{ "vmov.i32 d0, #0xff00", 0xf387021f, 0xff87021f },
        .{ "vmov.i32 d0, #0xffffff00", 0xf387003f, 0xff87003f },
        .{ "vmov.i16 q0, #0x100", 0xf2800a51, 0xef800a51 },
        .{ "vmov.i8 q0, #0xe1", 0xf3860e51, 0xff860e51 },
        .{ "vmov.i64 d0, #0xff", 0xf2800e31, 0xef800e31 },
        .{ "vmov.f32 q0, #1.0", 0xf2870f50, 0xef870f50 },
        .{ "vmvn q0, q1", 0xf3b005c2, 0xffb005c2 },
        .{ "vorr.i32 q0, #1", 0xf2800151, 0xef800151 },
        .{ "vbic.i16 d0, #1", 0xf2800931, 0xef800931 },
        .{ "vdup.32 d0, d17[1]", 0xf3bc0c21, 0xffbc0c21 },
        .{ "vdup.8 q0, d1[3]", 0xf3b70c41, 0xffb70c41 },
        .{ "vext.8 q0, q1, q2, #8", 0xf2b20844, 0xefb20844 },
        .{ "vtbl.8 d0, {d1, d2}, d3", 0xf3b10903, 0xffb10903 },
        .{ "vld1.8 {d16, d17}, [r0]", 0xf4600a0f, 0xf9600a0f },
        .{ "vld1.32 {q0, q1}, [r1:128]!", 0xf42102ad, 0xf92102ad },
        .{ "vst1.64 {d0}, [r1], r2", 0xf40107c2, 0xf90107c2 },
        .{ "vld2.16 {d0, d2}, [r0]", 0xf420094f, 0xf920094f },
        .{ "vld4.8 {d0-d3}, [r0]", 0xf420000f, 0xf920000f },
        .{ "vld1.32 {d0[1]}, [r0:32]", 0xf4a008bf, 0xf9a008bf },
        .{ "vst3.16 {d0[1], d2[1], d4[1]}, [r0]", 0xf480066f, 0xf980066f },
        .{ "vld1.8 {d0[], d1[]}, [r0]", 0xf4a00c2f, 0xf9a00c2f },
        .{ "aese.8 q0, q1", 0xf3b00302, 0xffb00302 },
        .{ "sha256h.32 q0, q1, q2", 0xf3020c44, 0xff020c44 },
    };
    for (t) |x| {
        try arm.expectCode(x[0], arm.a32_elf, &.{x[1]}, 4);
        try arm.expectCode(x[0], arm.t32_elf, &.{ x[2] >> 16, x[2] & 0xffff }, 2);
    }
    // The same in both.
    for ([_]struct { []const u8, u32 }{
        .{ "vdup.32 q8, r0", 0xeea00b90 },
        .{ "vdup.8 d0, r1", 0xeec01b10 },
        .{ "vmov.u8 r0, d16[3]", 0xeed00bf0 },
        .{ "vmov.s16 r0, d0[3]", 0xee300b70 },
        .{ "vmov.8 d0[5], r1", 0xee601b30 },
        // Not vectors.
        .{ "vadd.f32 s0, s1, s2", 0xee300a81 },
        .{ "vadd.f64 d0, d1, d2", 0xee310b02 },
        .{ "vmov.32 r0, d1[1]", 0xee310b10 },
    }) |x| {
        try arm.expectCode(x[0], arm.a32_elf, &.{x[1]}, 4);
        try arm.expectCode(x[0], arm.t32_elf, &.{ x[1] >> 16, x[1] & 0xffff }, 2);
    }
    for ([_][]const u8{
        "vadd.i32 q0, d1, d2",  "vmul.i64 q0, q1, q2",    "vshl.i8 d0, d1, #8",   "vshr.s8 d0, d1, #0",   "vmov.i32 d0, #0x101",
        "vld1.8 {d0, d2}, [r0]", "vld3.8 {d0, d1}, [r0]", "vld1.8 {d0}, [r0:128]", "vadd q0, q1, q2",     "vpadd.i8 q0, q1, q2",
        "vext.8 d0, d1, d2, #8", "vmul.i16 q0, q1, d9[0]", "vdup.16 d0, d1[4]",   "vld2.64 {d0, d1}, [r0]",
    }) |x| {
        try arm.expectRefused(x, arm.a32_elf);
        try arm.expectRefused(x, arm.t32_elf);
    }
}
