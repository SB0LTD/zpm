//! The vector instructions of 32-bit ARM (NEON, and those of ARMv8 for AES, SHA and products of
//! bytes) that `op.machine` names, and their machine words.
//!
//! An instruction that does what one of ARM64 does has that one's name, shape and operands
//! (arm64_vector.sig): `sqadd.4s` is the manual's `vqadd.s32 q`. What only this processor has is
//! described here. 8 bytes are in d0 to d15, 16 bytes in q8 to q15: no value of one kind is ever a
//! part of the other, and `join` and `dup` move halves between them.
//!
//! `Inst.imm` counts from `first`, so that nobody takes an instruction of ARM64 for one of these.
//! The words are those of A32; Thumb moves a few bits (arm32_asm.sig).

const std = @import("std");
const machine = @import("machine.sig");
const v64 = @import("arm64_vector.sig");
pub const Kind = machine.Kind;
pub const Shape = v64.Shape;
pub const Desc = v64.Desc;
pub const Error = v64.Error;

/// How size, Q and the number go into the word, and which registers there are.
pub const Form = enum {
    /// Three registers, the size in bits 20 and 21.
    three,
    /// The same, and the last operand where the others have the first: shifts by registers.
    turned,
    /// Three registers and nothing more than Q.
    plain3,
    /// Not even that.
    raw3,
    /// Two registers, the size in bits 18 and 19.
    two,
    plain2,
    raw2,
    /// Shifts by a number.
    left,
    right,
    /// Digits behind the point.
    digits,
    /// One lane everywhere; a general register everywhere, into a lane, out of a lane.
    dup_lane,
    dup_gp,
    put_lane,
    get_lane,
    ext,
    rotate4,
    rotate2,
    /// Two general registers into 8 bytes.
    pair,
    /// Several steps, that arm32.sig takes: 8 bytes from here to there (`vword`).
    halves,
    copy_d,
    copy_q,
    put_d,
    /// As `halves`, and the two mixed in place: the word has only the result.
    zip,
};

const Set = u16;
/// What it takes and gives, where ARM64 has nothing like it.
const Own = struct { result: Kind, args: [3]Kind, tied: bool = false };
const Row = struct { name: []const u8, word: u32, form: Form, shapes: Set, own: ?Own = null };

fn set(comptime list: []const Shape) Set {
    var x: Set = 0;
    for (list) |s| x |= @as(Set, 1) << @intCast(@backingInt(s));
    return x;
}
const bytes = set(&.{ .b8, .b16 });
const hs = set(&.{ .h4, .h8, .s2, .s4 });
const bhs = bytes | hs;
/// 8 bytes of 8 to 32 bits: those of pairs, and the narrow side of two sizes.
const small = set(&.{ .b8, .h4, .s2 });
const wide = set(&.{ .h4, .s2 });
const all = bhs | set(&.{ .d2, .d });
const ss = set(&.{ .s2, .s4 });
const s2 = set(&.{.s2});
const s4 = set(&.{.s4});
const b8 = set(&.{.b8});
const b16 = set(&.{.b16});
const unsigned: u32 = 1 << 24;

fn r(name: []const u8, word: u32, form: Form, shapes: Set) Row {
    return .{ .name = name, .word = word, .form = form, .shapes = shapes };
}
fn own(name: []const u8, word: u32, form: Form, shapes: Set, result: Kind, args: [3]Kind, tied: bool) Row {
    return .{ .name = name, .word = word, .form = form, .shapes = shapes, .own = .{ .result = result, .args = args, .tied = tied } };
}

pub const table = [_]Row{
    // Three registers of the same size.
    r("shadd", 0xf2000000, .three, bhs),
    r("uhadd", 0xf2000000 | unsigned, .three, bhs),
    r("srhadd", 0xf2000100, .three, bhs),
    r("urhadd", 0xf2000100 | unsigned, .three, bhs),
    r("shsub", 0xf2000200, .three, bhs),
    r("uhsub", 0xf2000200 | unsigned, .three, bhs),
    r("sqadd", 0xf2000010, .three, all),
    r("uqadd", 0xf2000010 | unsigned, .three, all),
    r("sqsub", 0xf2000210, .three, all),
    r("uqsub", 0xf2000210 | unsigned, .three, all),
    r("cmgt", 0xf2000300, .three, bhs),
    r("cmhi", 0xf2000300 | unsigned, .three, bhs),
    r("cmge", 0xf2000310, .three, bhs),
    r("cmhs", 0xf2000310 | unsigned, .three, bhs),
    r("sshl", 0xf2000400, .turned, all),
    r("ushl", 0xf2000400 | unsigned, .turned, all),
    r("sqshl", 0xf2000410, .turned, all),
    r("uqshl", 0xf2000410 | unsigned, .turned, all),
    r("srshl", 0xf2000500, .turned, all),
    r("urshl", 0xf2000500 | unsigned, .turned, all),
    r("sqrshl", 0xf2000510, .turned, all),
    r("uqrshl", 0xf2000510 | unsigned, .turned, all),
    r("smax", 0xf2000600, .three, bhs),
    r("umax", 0xf2000600 | unsigned, .three, bhs),
    r("smin", 0xf2000610, .three, bhs),
    r("umin", 0xf2000610 | unsigned, .three, bhs),
    r("sabd", 0xf2000700, .three, bhs),
    r("uabd", 0xf2000700 | unsigned, .three, bhs),
    r("saba", 0xf2000710, .three, bhs),
    r("uaba", 0xf2000710 | unsigned, .three, bhs),
    r("add", 0xf2000800, .three, all),
    r("sub", 0xf3000800, .three, all),
    r("cmtst", 0xf2000810, .three, bhs),
    r("cmeq", 0xf3000810, .three, bhs),
    r("mla", 0xf2000900, .three, bhs),
    r("mls", 0xf3000900, .three, bhs),
    r("mul", 0xf2000910, .three, bhs),
    r("pmul", 0xf3000910, .three, bytes),
    r("smaxp", 0xf2000a00, .three, small),
    r("umaxp", 0xf2000a00 | unsigned, .three, small),
    r("sminp", 0xf2000a10, .three, small),
    r("uminp", 0xf2000a10 | unsigned, .three, small),
    r("sqdmulh", 0xf2000b00, .three, hs),
    r("sqrdmulh", 0xf3000b00, .three, hs),
    r("addp", 0xf2000b10, .three, small),
    r("sqrdmlah", 0xf3000b10, .three, hs),
    r("sqrdmlsh", 0xf3000c10, .three, hs),
    r("and", 0xf2000110, .plain3, bytes),
    r("bic", 0xf2100110, .plain3, bytes),
    r("orr", 0xf2200110, .plain3, bytes),
    r("orn", 0xf2300110, .plain3, bytes),
    r("eor", 0xf3000110, .plain3, bytes),
    r("bsl", 0xf3100110, .plain3, bytes),
    r("bit", 0xf3200110, .plain3, bytes),
    r("bif", 0xf3300110, .plain3, bytes),
    // Floats.
    r("fadd", 0xf2000d00, .plain3, ss),
    r("fsub", 0xf2200d00, .plain3, ss),
    r("faddp", 0xf3000d00, .plain3, s2),
    r("fabd", 0xf3200d00, .plain3, ss),
    r("fmla", 0xf2000c10, .plain3, ss),
    r("fmls", 0xf2200c10, .plain3, ss),
    r("fmul", 0xf3000d10, .plain3, ss),
    r("fcmeq", 0xf2000e00, .plain3, ss),
    r("fcmge", 0xf3000e00, .plain3, ss),
    r("fcmgt", 0xf3200e00, .plain3, ss),
    r("facge", 0xf3000e10, .plain3, ss),
    r("facgt", 0xf3200e10, .plain3, ss),
    r("fmax", 0xf2000f00, .plain3, ss),
    r("fmin", 0xf2200f00, .plain3, ss),
    r("fmaxp", 0xf3000f00, .plain3, s2),
    r("fminp", 0xf3200f00, .plain3, s2),
    r("frecps", 0xf2000f10, .plain3, ss),
    r("frsqrts", 0xf2200f10, .plain3, ss),
    r("fmaxnm", 0xf3000f10, .plain3, ss),
    r("fminnm", 0xf3200f10, .plain3, ss),
    r("fcmla", 0xfc300800, .rotate4, ss),
    r("fcadd", 0xfc900800, .rotate2, ss),
    // Products of bytes.
    r("sdot", 0xfc200d00, .plain3, ss),
    r("udot", 0xfc200d10, .plain3, ss),
    r("usdot", 0xfca00d00, .plain3, ss),
    r("smmla", 0xfc200c40, .raw3, s4),
    r("ummla", 0xfc200c50, .raw3, s4),
    r("usmmla", 0xfca00c40, .raw3, s4),
    // Of two sizes.
    r("saddl", 0xf2800000, .three, small),
    r("uaddl", 0xf2800000 | unsigned, .three, small),
    r("saddw", 0xf2800100, .three, small),
    r("uaddw", 0xf2800100 | unsigned, .three, small),
    r("ssubl", 0xf2800200, .three, small),
    r("usubl", 0xf2800200 | unsigned, .three, small),
    r("ssubw", 0xf2800300, .three, small),
    r("usubw", 0xf2800300 | unsigned, .three, small),
    r("addhn", 0xf2800400, .three, small),
    r("raddhn", 0xf3800400, .three, small),
    r("sabal", 0xf2800500, .three, small),
    r("uabal", 0xf2800500 | unsigned, .three, small),
    r("subhn", 0xf2800600, .three, small),
    r("rsubhn", 0xf3800600, .three, small),
    r("sabdl", 0xf2800700, .three, small),
    r("uabdl", 0xf2800700 | unsigned, .three, small),
    r("smlal", 0xf2800800, .three, small),
    r("umlal", 0xf2800800 | unsigned, .three, small),
    r("sqdmlal", 0xf2800900, .three, wide),
    r("smlsl", 0xf2800a00, .three, small),
    r("umlsl", 0xf2800a00 | unsigned, .three, small),
    r("sqdmlsl", 0xf2800b00, .three, wide),
    r("smull", 0xf2800c00, .three, small),
    r("umull", 0xf2800c00 | unsigned, .three, small),
    r("sqdmull", 0xf2800d00, .three, wide),
    r("pmull", 0xf2800e00, .three, b8),
    // Of two registers.
    r("rev64", 0xf3b00000, .two, bhs),
    r("rev32", 0xf3b00080, .two, set(&.{ .b8, .b16, .h4, .h8 })),
    r("rev16", 0xf3b00100, .two, bytes),
    r("saddlp", 0xf3b00200, .two, bhs),
    r("uaddlp", 0xf3b00280, .two, bhs),
    r("cls", 0xf3b00400, .two, bhs),
    r("clz", 0xf3b00480, .two, bhs),
    r("cnt", 0xf3b00500, .two, bytes),
    r("not", 0xf3b00580, .plain2, bytes),
    r("sadalp", 0xf3b00600, .two, bhs),
    r("uadalp", 0xf3b00680, .two, bhs),
    r("sqabs", 0xf3b00700, .two, bhs),
    r("sqneg", 0xf3b00780, .two, bhs),
    r("cmgtz", 0xf3b10000, .two, bhs),
    r("cmgez", 0xf3b10080, .two, bhs),
    r("cmeqz", 0xf3b10100, .two, bhs),
    r("cmlez", 0xf3b10180, .two, bhs),
    r("cmltz", 0xf3b10200, .two, bhs),
    r("abs", 0xf3b10300, .two, bhs),
    r("neg", 0xf3b10380, .two, bhs),
    r("fcmgtz", 0xf3b90400, .plain2, ss),
    r("fcmgez", 0xf3b90480, .plain2, ss),
    r("fcmeqz", 0xf3b90500, .plain2, ss),
    r("fcmlez", 0xf3b90580, .plain2, ss),
    r("fcmltz", 0xf3b90600, .plain2, ss),
    r("fabs", 0xf3b90700, .plain2, ss),
    r("fneg", 0xf3b90780, .plain2, ss),
    r("xtn", 0xf3b20200, .two, small),
    r("sqxtun", 0xf3b20240, .two, small),
    r("sqxtn", 0xf3b20280, .two, small),
    r("uqxtn", 0xf3b202c0, .two, small),
    r("urecpe", 0xf3bb0400, .plain2, ss),
    r("ursqrte", 0xf3bb0480, .plain2, ss),
    r("frecpe", 0xf3bb0500, .plain2, ss),
    r("frsqrte", 0xf3bb0580, .plain2, ss),
    r("scvtf", 0xf3bb0600, .plain2, ss),
    r("ucvtf", 0xf3bb0680, .plain2, ss),
    r("fcvtzs", 0xf3bb0700, .plain2, ss),
    r("fcvtzu", 0xf3bb0780, .plain2, ss),
    // Rounding: ARMv8.
    r("frintn", 0xf3ba0400, .plain2, ss),
    r("frintx", 0xf3ba0480, .plain2, ss),
    r("frinta", 0xf3ba0500, .plain2, ss),
    r("frintz", 0xf3ba0580, .plain2, ss),
    r("frintm", 0xf3ba0680, .plain2, ss),
    r("frintp", 0xf3ba0780, .plain2, ss),
    r("fcvtas", 0xf3bb0000, .plain2, ss),
    r("fcvtau", 0xf3bb0080, .plain2, ss),
    r("fcvtns", 0xf3bb0100, .plain2, ss),
    r("fcvtnu", 0xf3bb0180, .plain2, ss),
    r("fcvtps", 0xf3bb0200, .plain2, ss),
    r("fcvtpu", 0xf3bb0280, .plain2, ss),
    r("fcvtms", 0xf3bb0300, .plain2, ss),
    r("fcvtmu", 0xf3bb0380, .plain2, ss),
    // Shifts by a number.
    r("sshr", 0xf2800010, .right, all),
    r("ushr", 0xf2800010 | unsigned, .right, all),
    r("ssra", 0xf2800110, .right, all),
    r("usra", 0xf2800110 | unsigned, .right, all),
    r("srshr", 0xf2800210, .right, all),
    r("urshr", 0xf2800210 | unsigned, .right, all),
    r("srsra", 0xf2800310, .right, all),
    r("ursra", 0xf2800310 | unsigned, .right, all),
    r("sri", 0xf3800410, .right, all),
    r("shl", 0xf2800510, .left, all),
    r("sli", 0xf3800510, .left, all),
    r("sqshlu", 0xf3800610, .left, all),
    r("sqshl_n", 0xf2800710, .left, all),
    r("uqshl_n", 0xf2800710 | unsigned, .left, all),
    r("shrn", 0xf2800810, .right, small),
    r("rshrn", 0xf2800850, .right, small),
    r("sqshrun", 0xf3800810, .right, small),
    r("sqrshrun", 0xf3800850, .right, small),
    r("sqshrn", 0xf2800910, .right, small),
    r("uqshrn", 0xf2800910 | unsigned, .right, small),
    r("sqrshrn", 0xf2800950, .right, small),
    r("uqrshrn", 0xf2800950 | unsigned, .right, small),
    r("sshll", 0xf2800a10, .left, small),
    r("ushll", 0xf2800a10 | unsigned, .left, small),
    r("scvtf_n", 0xf2800e10, .digits, ss),
    r("ucvtf_n", 0xf3800e10, .digits, ss),
    r("fcvtzs_n", 0xf2800f10, .digits, ss),
    r("fcvtzu_n", 0xf3800f10, .digits, ss),
    // Lanes.
    r("dup", 0xf3b00c00, .dup_lane, bhs | set(&.{ .b, .h, .s })),
    r("dup", 0, .copy_d, set(&.{.d})),
    r("dup", 0, .copy_q, set(&.{.d2})),
    r("dupr", 0xee800b10, .dup_gp, bhs),
    r("insr", 0xee000b10, .put_lane, bhs),
    r("ins", 0, .put_d, set(&.{.d2})),
    r("umov", 0xee100b10, .get_lane, bhs),
    r("smov", 0xee100b10, .get_lane, set(&.{ .b8, .b16, .h4, .h8 })),
    r("ext", 0xf2b00000, .ext, bhs | set(&.{ .d1, .d2 })),
    r("join", 0, .halves, set(&.{.d2})),
    own("pair", 0xec400b10, .pair, set(&.{.d1}), .d, .{ .w, .w, .none }, false),
    // Both results of `zip1` and `zip2` of 8 bytes, as the halves of 16.
    own("zip", 0xf3b20180, .zip, set(&.{ .b8, .h4 }), .q, .{ .d, .d, .none }, false),
    // Tables of 8 and of 16 bytes.
    own("tbl1", 0xf3b00800, .raw3, b8, .d, .{ .d, .d, .none }, false),
    own("tbl2", 0xf3b00900, .raw3, b8, .d, .{ .q, .d, .none }, false),
    own("tbx1", 0xf3b00840, .raw3, b8, .d, .{ .d, .d, .d }, true),
    own("tbx2", 0xf3b00940, .raw3, b8, .d, .{ .d, .q, .d }, true),
    // ARMv8. What ARM64 has in general registers is here the lowest lane.
    r("aese", 0xf3b00300, .raw2, b16),
    r("aesd", 0xf3b00340, .raw2, b16),
    r("aesmc", 0xf3b00380, .raw2, b16),
    r("aesimc", 0xf3b003c0, .raw2, b16),
    own("sha1h", 0xf3b902c0, .raw2, s4, .q, .{ .q, .none, .none }, false),
    r("sha1su1", 0xf3ba0380, .raw2, s4),
    r("sha256su0", 0xf3ba03c0, .raw2, s4),
    own("sha1c", 0xf2000c40, .raw3, s4, .q, .{ .q, .q, .q }, true),
    own("sha1p", 0xf2100c40, .raw3, s4, .q, .{ .q, .q, .q }, true),
    own("sha1m", 0xf2200c40, .raw3, s4, .q, .{ .q, .q, .q }, true),
    r("sha1su0", 0xf2300c40, .raw3, s4),
    r("sha256h", 0xf3000c40, .raw3, s4),
    r("sha256h2", 0xf3100c40, .raw3, s4),
    r("sha256su1", 0xf3200c40, .raw3, s4),
};

/// The row of ARM64 with the same name.
const twins = made: {
    @setEvalBranchQuota(10_000_000);
    var x: [table.len]u16 = undefined;
    for (table, &x) |y, *t| {
        t.* = 0xffff;
        if (y.own != null) continue;
        for (v64.table, 0..) |z, i| if (std.mem.eql(u8, y.name, z.name)) {
            t.* = @intCast(i);
            break;
        };
        if (t.* == 0xffff) @compileError("no instruction of ARM64: " ++ y.name);
    }
    break :made x;
};

/// Above every index of arm64_vector.sig.
pub const first: i64 = 1 << 20;

pub fn index(row: usize, shape: Shape) i64 {
    return first + @as(i64, @intCast(row * 32 + @backingInt(shape)));
}
pub fn known(i: i64) bool {
    if (i < first or i >= first + table.len * 32) return false;
    const s = i & 31;
    return s < Shape.texts.len and (rowOf(i).shapes >> @intCast(s)) & 1 != 0;
}
pub fn rowOf(i: i64) *const Row {
    return &table[@intCast((i - first) >> 5)];
}
pub fn shapeOf(i: i64) Shape {
    return v64.shapeOf(i);
}
/// The instruction of ARM64 that does the same, if there is one.
pub fn twin(i: i64) ?i64 {
    const row: usize = @intCast((i - first) >> 5);
    return if (table[row].own == null) v64.index(twins[row], shapeOf(i)) else null;
}
/// `name.shape` as recipes write it.
pub fn find(text: []const u8) ?i64 {
    const dot = std.mem.findScalarLast(u8, text, '.') orelse return null;
    const shape: Shape = for (Shape.texts, 0..) |t, i| {
        if (std.mem.eql(u8, t, text[dot + 1 ..])) break @fromBackingInt(@as(u5, @intCast(i)));
    } else return null;
    for (&table, 0..) |*row, i| {
        if (!std.mem.eql(u8, row.name, text[0..dot])) continue;
        const x = index(i, shape);
        // `dup` has a row for each way to do it.
        if (known(x)) return x;
    }
    return null;
}

pub fn describe(i: i64) Desc {
    if (twin(i)) |t| return v64.describe(t);
    const x = rowOf(i).own.?;
    return .{ .result = x.result, .args = x.args, .tied = x.tied, .imm = .none, .bits = shapeOf(i).bits(), .numbers = 0 };
}
pub fn isTied(i: i64) bool {
    return describe(i).tied;
}
/// `Inst.scale` for the numbers of a recipe; null: they do not fit.
pub fn number(i: i64, x: [2]i64, sizes: [3]u32) ?u8 {
    return if (twin(i)) |t| v64.number(t, x, sizes) else 0;
}

/// Two halves, the lower one first, become one register.
pub const join_halves = made: {
    @setEvalBranchQuota(400_000);
    break :made find("join.2d").?;
};

/// vldr and vstr want an address that is a multiple of 4, which vld1 of the C functions does not ask
/// for: `ldr.d` and the like of recipes are made of loads of general registers and these two.
pub const floats_aligned = true;
/// 8 bytes out of two general registers, and one of its two words.
pub const join_words = made: {
    @setEvalBranchQuota(400_000);
    break :made find("pair.1d").?;
};
pub const get_word = made: {
    @setEvalBranchQuota(400_000);
    break :made find("umov.2s").?;
};

/// The number, of 32, of a d register: d0 to d15 are 32 to 47 in `arm32_asm.M`, q8 to q15 are 48 to
/// 55 and have two of them.
fn half(g: u8, upper: bool) Error!u32 {
    if (g >= 48 and g < 56) return 16 + 2 * @as(u32, g - 48) + @intFromBool(upper);
    return if (g >= 32 and g < 48 and !upper) g - 32 else error.Unsupported;
}
fn atD(n: u32) u32 {
    return ((n & 15) << 12) | ((n >> 4) << 22);
}
fn atN(n: u32) u32 {
    return ((n & 15) << 16) | ((n >> 4) << 7);
}
fn atM(n: u32) u32 {
    return (n & 15) | ((n >> 4) << 5);
}
fn general(g: u8) Error!u32 {
    return if (g < 15 and g != 13) g else error.Unsupported;
}
fn regOf(g: u8, k: Kind) Error!u32 {
    const q = g >= 48;
    switch (k) {
        .q => if (!q) return error.Unsupported,
        .d, .s => if (q) return error.Unsupported,
        else => {},
    }
    return half(g, false);
}

/// The machine word, as A32 has it. `d`, `a`, `b`, `c`: registers as in `arm32_asm.M`; of an
/// instruction that writes into its first operand, `a` is `d`. `n`: `Inst.scale`.
pub fn encode(i: i64, d: u8, a: u8, b: u8, c: u8, n: u32) Error!u32 {
    if (!known(i)) return error.Unsupported;
    const row = rowOf(i);
    const s = shapeOf(i);
    const x = describe(i);
    const lg: u5 = @intCast(s.log());
    if (x.tied and a != d) return error.Unsupported;
    const q: u32 = if (s.isQ()) 1 << 6 else 0;
    // Lanes in 8 bytes.
    const per = @as(u32, 8) >> @intCast(@min(lg, 3));
    switch (row.form) {
        .halves, .copy_d, .copy_q, .put_d => return error.Unsupported,
        .zip => return row.word | (@as(u32, lg) << 18) | atD(try half(d, false)) | atM(try half(d, true)),
        .pair => return row.word | (try general(b) << 16) | (try general(a) << 12) | atM(try regOf(d, .d)),
        .dup_gp => {
            const size: u32 = switch (lg) {
                0 => 1 << 22,
                1 => 1 << 5,
                else => 0,
            };
            return row.word | size | (if (s.isQ()) @as(u32, 1 << 21) else 0) | atN(try regOf(d, x.result)) | (try general(a) << 12);
        },
        .put_lane => return row.word | laneBits(lg, n % per) | atN(try half(d, n >= per)) | (try general(b) << 12),
        .get_lane => {
            // Without a sign, which 32 bits do not have.
            const zero: u32 = if (lg < 2 and row.name[0] == 'u') 1 << 23 else 0;
            return row.word | zero | laneBits(lg, n % per) | atN(try half(a, n >= per)) | (try general(d) << 12);
        },
        .dup_lane => return row.word | ((((2 * (n % per)) + 1) << lg) << 16) | q | atD(try regOf(d, x.result)) | atM(try half(a, n >= per)),
        else => {},
    }
    // The registers that are read besides the result's.
    const rest: [2]u8 = if (x.tied) .{ b, c } else .{ a, b };
    const kinds: [2]Kind = if (x.tied) .{ x.args[1], x.args[2] } else .{ x.args[0], x.args[1] };
    const to = atD(try regOf(d, x.result));
    switch (row.form) {
        .two, .plain2, .raw2, .left, .right, .digits => {
            const w = row.word | to | atM(try regOf(rest[0], kinds[0]));
            const bits = s.bits();
            return switch (row.form) {
                .two => w | (@as(u32, lg) << 18) | q,
                .plain2 => w | q,
                .raw2 => w,
                .digits => w | q | ((64 - n) << 16),
                else => blk: {
                    const field = if (row.form == .left) bits + n else 2 * bits - n;
                    break :blk w | q | ((field & 63) << 16) | ((field >> 6) << 7);
                },
            };
        },
        else => {},
    }
    const one = try regOf(rest[0], kinds[0]);
    const two = try regOf(rest[1], kinds[1]);
    const w = row.word | to | if (row.form == .turned) atN(two) | atM(one) else atN(one) | atM(two);
    return switch (row.form) {
        .three, .turned => w | (@as(u32, lg) << 20) | q,
        .plain3 => w | q,
        .raw3 => w,
        .ext => w | q | ((n << lg) << 8),
        .rotate4 => w | q | (n << 23),
        .rotate2 => w | q | ((n >> 1) << 24),
        else => error.Unsupported,
    };
}
/// A lane of 8 bytes, and what tells its size, in moves from and to general registers.
fn laneBits(lg: u32, k: u32) u32 {
    return switch (lg) {
        0 => (1 << 22) | ((k >> 2) << 21) | ((k & 3) << 5),
        1 => ((k >> 1) << 21) | ((k & 1) << 6) | (1 << 5),
        else => k << 21,
    };
}

test "NEON of 32 bits: words of the manual" {
    // Mnemonic, registers, number, word. The manual's spelling is behind it.
    const t = [_]struct { []const u8, u8, u8, u8, u8, u32, u32 }{
        .{ "add.4s", 48, 48, 49, 0, 0, 0xf26008e2 }, // vadd.i32 q8, q8, q9
        .{ "add.2s", 32, 33, 34, 0, 0, 0xf2210802 }, // vadd.i32 d0, d1, d2
        .{ "add.d", 32, 33, 34, 0, 0, 0xf2310802 }, // vadd.i64 d0, d1, d2
        .{ "sub.16b", 48, 48, 49, 0, 0, 0xf34008e2 }, // vsub.i8 q8, q8, q9
        .{ "mul.8h", 48, 48, 49, 0, 0, 0xf25009f2 }, // vmul.i16 q8, q8, q9
        .{ "fmla.4s", 48, 48, 49, 50, 0, 0xf2420cf4 }, // vfma.f32 q8, q9, q10
        .{ "eor.16b", 48, 48, 49, 0, 0, 0xf34001f2 }, // veor q8, q8, q9
        .{ "bsl.8b", 32, 32, 33, 34, 0, 0xf3110112 }, // vbsl d0, d1, d2
        .{ "cmeqz.8b", 32, 33, 0, 0, 0, 0xf3b10101 }, // vceq.i8 d0, d1, #0
        .{ "fcmge.4s", 48, 48, 49, 0, 0, 0xf3400ee2 }, // vcge.f32 q8, q8, q9
        .{ "addp.2s", 32, 33, 34, 0, 0, 0xf2210b12 }, // vpadd.i32 d0, d1, d2
        .{ "sshl.2s", 32, 33, 34, 0, 0, 0xf2220401 }, // vshl.s32 d0, d1, d2
        .{ "shl.4s", 48, 48, 0, 0, 3, 0xf2e30570 }, // vshl.i32 q8, q8, #3
        .{ "ushr.2d", 48, 48, 0, 0, 1, 0xf3ff00f0 }, // vshr.u64 q8, q8, #1
        .{ "sri.8b", 32, 32, 33, 0, 8, 0xf3880411 }, // vsri.8 d0, d1, #8
        .{ "shrn.8b", 32, 48, 0, 0, 8, 0xf2880830 }, // vshrn.i16 d0, q8, #8
        .{ "ushll.8b", 48, 34, 0, 0, 1, 0xf3c90a12 }, // vshll.u8 q8, d2, #1
        .{ "xtn.4h", 32, 48, 0, 0, 0, 0xf3b60220 }, // vmovn.i32 d0, q8
        .{ "smull.4h", 48, 34, 35, 0, 0, 0xf2d20c03 }, // vmull.s16 q8, d2, d3
        .{ "uaddw.8b", 48, 48, 36, 0, 0, 0xf3c00184 }, // vaddw.u8 q8, q8, d4
        .{ "addhn.8b", 32, 48, 49, 0, 0, 0xf28004a2 }, // vaddhn.i16 d0, q8, q9
        .{ "rev64.8b", 32, 33, 0, 0, 0, 0xf3b00001 }, // vrev64.8 d0, d1
        .{ "cnt.8b", 32, 33, 0, 0, 0, 0xf3b00501 }, // vcnt.8 d0, d1
        .{ "scvtf.2s", 32, 33, 0, 0, 0, 0xf3bb0601 }, // vcvt.f32.s32 d0, d1
        .{ "fcvtzs_n.2s", 32, 33, 0, 0, 16, 0xf2b00f11 }, // vcvt.s32.f32 d0, d1, #16
        .{ "dup.2s", 32, 48, 0, 0, 3, 0xf3bc0c21 }, // vdup.32 d0, d17[1]
        .{ "dup.b", 32, 33, 0, 0, 3, 0xf3b70c01 }, // vdup.8 d0, d1[3]
        .{ "ext.16b", 48, 48, 49, 0, 8, 0xf2f008e2 }, // vext.8 q8, q8, q9, #8
        .{ "tbl2.8b", 32, 48, 35, 0, 0, 0xf3b00983 }, // vtbl.8 d0, {d16, d17}, d3
        .{ "dupr.4s", 48, 0, 0, 0, 0, 0xeea00b90 }, // vdup.32 q8, r0
        .{ "dupr.8b", 32, 1, 0, 0, 0, 0xeec01b10 }, // vdup.8 d0, r1
        .{ "umov.8b", 0, 48, 0, 0, 3, 0xeed00bf0 }, // vmov.u8 r0, d16[3]
        .{ "smov.4h", 0, 32, 0, 0, 3, 0xee300b70 }, // vmov.s16 r0, d0[3]
        .{ "insr.8b", 32, 32, 1, 0, 5, 0xee601b30 }, // vmov.8 d0[5], r1
        .{ "umov.2s", 0, 33, 0, 0, 1, 0xee310b10 }, // vmov.32 r0, d1[1]
        .{ "pair.1d", 33, 2, 3, 0, 0, 0xec432b11 }, // vmov d1, r2, r3
        .{ "zip.8b", 48, 0, 0, 0, 0, 0xf3f201a1 }, // vzip.8 d16, d17
        .{ "aese.16b", 48, 48, 49, 0, 0, 0xf3f00322 }, // aese.8 q8, q9
        .{ "sha256h.4s", 48, 48, 49, 50, 0, 0xf3420ce4 }, // sha256h.32 q8, q9, q10
        .{ "fcmla.2s", 32, 32, 33, 34, 1, 0xfcb10802 }, // vcmla.f32 d0, d1, d2, #90
        .{ "fcadd.2s", 32, 33, 34, 0, 3, 0xfd910802 }, // vcadd.f32 d0, d1, d2, #270
        .{ "udot.2s", 32, 32, 33, 34, 0, 0xfc210d12 }, // vudot.u8 d0, d1, d2
        .{ "smmla.4s", 48, 48, 49, 50, 0, 0xfc620ce4 }, // vsmmla.s8 q8, q9, q10
    };
    for (t) |x| {
        const i = find(x[0]) orelse {
            std.debug.print("{s}\n", .{x[0]});
            return error.TestUnexpectedResult;
        };
        std.testing.expectEqual(x[6], try encode(i, x[1], x[2], x[3], x[4], x[5])) catch |e| {
            std.debug.print("{s}\n", .{x[0]});
            return e;
        };
    }
    try std.testing.expect(find("mul.2d") == null);
    try std.testing.expect(find("addp.16b") == null);
    try std.testing.expect(find("fadd.2d") == null);
    // 16 bytes are no 8 bytes, and a register that is written in place is one.
    try std.testing.expectError(error.Unsupported, encode(find("add.4s").?, 48, 32, 49, 0, 0));
    try std.testing.expectError(error.Unsupported, encode(find("mla.4s").?, 48, 49, 50, 51, 0));
}

test "NEON of 32 bits: every row has an instruction, and no two the same" {
    var words: [table.len * 11]u32 = undefined;
    var n: usize = 0;
    for (0..table.len) |k| for (0..Shape.texts.len) |s| {
        const i = index(k, @fromBackingInt(@as(u5, @intCast(s))));
        if (!known(i)) continue;
        if (twin(i)) |x| try std.testing.expect(v64.known(x));
        switch (table[k].form) {
            .halves, .copy_d, .copy_q, .put_d => continue,
            // `ext` moves bytes; the scalars of `dup` are the shapes of 8 bytes.
            .ext => if (shapeOf(i).log() != 0) continue,
            .dup_lane => if (shapeOf(i).isScalar()) continue,
            else => {},
        }
        const x = describe(i);
        const g = struct {
            fn of(kind: Kind, j: u8, q: bool) u8 {
                return switch (kind) {
                    .q => 48 + j,
                    .w, .x => j,
                    .v => if (q) 48 + j else 32 + j,
                    else => 32 + j,
                };
            }
        }.of;
        const q = shapeOf(i).isQ();
        const d = g(x.result, 4, q);
        const w = try encode(i, d, if (x.tied) d else g(x.args[0], 5, q), g(x.args[1], 6, q), g(x.args[2], 7, q), switch (x.imm) {
            .right, .rotate2 => 1,
            else => 0,
        });
        for (words[0..n]) |y| if (y == w) {
            std.debug.print("{s}.{s}: {x}\n", .{ table[k].name, Shape.texts[s], w });
            return error.TestUnexpectedResult;
        };
        words[n] = w;
        n += 1;
    };
    try std.testing.expect(n > 400);
}
