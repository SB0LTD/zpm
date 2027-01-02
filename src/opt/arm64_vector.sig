//! The vector instructions of ARM64 (Advanced SIMD, cryptography, CRC) that `op.machine` names:
//! what they take and give, and their machine words.
//!
//! A row is a mnemonic of the Arm manual with all its arrangements. `Inst.imm` holds
//! `index(row, shape)`, `Inst.scale` the number the instruction carries (a shift, a lane, a
//! rotation), `Inst.a`, `b`, `c` its registers in the order of the manual. Where the manual reads
//! the destination too, that is `a`, and the backend puts both into one register.
//!
//! The shape is that of the narrow side: `saddl.8b` makes eight sums of 16 bits out of the lower
//! halves, `saddl.16b` (the manual's `saddl2`) out of the upper ones; `xtn.8b` narrows, `xtn.16b`
//! (`xtn2`) does so into the upper half of its first operand.
//!
//! The words follow from the manual's tables of instruction classes: a base, the bits U and
//! opcode, and where Q and the element's size go.

const std = @import("std");
const machine = @import("machine.sig");
pub const Kind = machine.Kind;

pub const Error = error{Unsupported};

pub const Shape = enum(u5) {
    // 8 and 16 bytes
    b8,
    b16,
    h4,
    h8,
    s2,
    s4,
    d1,
    d2,
    // one element of a register
    b,
    h,
    s,
    d,
    // general registers
    w,
    x,

    pub const texts = [_][]const u8{ "8b", "16b", "4h", "8h", "2s", "4s", "1d", "2d", "b", "h", "s", "d", "w", "x" };

    /// log2 of the element's size.
    pub fn log(s: Shape) u32 {
        return switch (s) {
            .b8, .b16, .b => 0,
            .h4, .h8, .h => 1,
            .s2, .s4, .s, .w => 2,
            .d1, .d2, .d, .x => 3,
        };
    }
    pub fn bits(s: Shape) u32 {
        return @as(u32, 8) << @intCast(s.log());
    }
    /// All 16 bytes.
    pub fn isQ(s: Shape) bool {
        return switch (s) {
            .b16, .h8, .s4, .d2 => true,
            else => false,
        };
    }
    pub fn isScalar(s: Shape) bool {
        return switch (s) {
            .b, .h, .s, .d => true,
            else => false,
        };
    }
    fn full(s: Shape) Kind {
        return switch (s) {
            .b8, .h4, .s2, .d1, .d => .d,
            .b16, .h8, .s4, .d2 => .q,
            .b, .h, .s => .s,
            .w => .w,
            .x => .x,
        };
    }
    /// The register of elements twice as wide.
    fn long(s: Shape) Kind {
        return switch (s) {
            .b, .h => .s,
            .s => .d,
            else => .q,
        };
    }
};

/// What the instruction takes and gives, in terms of its shape.
const Sig = enum {
    /// r <- a
    one,
    /// r <- a, b
    two,
    /// r <- a, b, c
    three,
    /// a <- a, b
    into1,
    /// a <- a, b, c
    into2,
    /// Twice as wide results.
    long1,
    long2,
    /// a, twice as wide, <- a, b, c
    long_into2,
    /// a is wide, b is not.
    wide,
    /// Half as wide results: of one operand, of two.
    narrow1,
    narrow2,
    /// One element out of a vector; one twice as wide.
    across,
    across_long,
    /// Two elements, one result.
    pair,
    /// From or to general registers.
    from_gp,
    to_gp,
    from_w,
    from_x,
    to_w,
    to_x,
    /// a <- a, general register
    into_gp,
    /// r <- any vector
    of_any,
    /// a <- a, any vector
    into_any,
    /// q <- d, d
    halves,
    /// Table, indexes; what stays where an index has no entry, table, indexes.
    table,
    table_into,
    // q unless said otherwise
    q1,
    q2,
    q3,
    q_into1,
    q_into2,
    /// a <- a (q), b (s), c (q)
    qsq,
    s1,
    /// By the shape's register, then general ones: r (w) <- a (w), b
    crc,
};

/// How Q, size and the number go into the word.
const Form = enum {
    /// size in bits 22 and 23
    sized,
    /// Floats: bit 22 tells double from single; half has another base.
    float3,
    float2,
    /// Between two sizes of floats, by the narrow one.
    resize,
    /// Only Q.
    plain,
    /// Nothing.
    fixed,
    /// shift: element size + number, or twice that - number
    left,
    right,
    dup_lane,
    /// General registers and lanes.
    place,
    /// umov and smov
    move_out,
    ins_lane,
    /// By one lane of the last register.
    lane,
    ext,
    /// Across lanes, floats: half has another U.
    float_across,
    float_pair,
    /// Bits 22 and 23: single, double, half; the digits in bits 10 to 15, from 64 downwards.
    float_type,
    /// Rotations in bits 11 and 12, and in bit 12.
    rotate4,
    rotate2,
    /// A number in bits 10 to 15, in bits 12 and 13.
    six,
    two_bits,
};

/// Which numbers an instruction may carry.
pub const Imm = enum { none, left, right, lane, lanes, elements, rotate4, rotate2, six, two_bits, whole32, whole64 };

const Set = u16;
const Row = struct {
    name: []const u8,
    base: u32,
    form: Form,
    sig: Sig,
    shapes: Set,
    imm: Imm = .none,
};

fn set(comptime list: []const Shape) Set {
    var x: Set = 0;
    for (list) |s| x |= @as(Set, 1) << @intCast(@backingInt(s));
    return x;
}
const bytes = set(&.{ .b8, .b16 });
const hs = set(&.{ .h4, .h8, .s2, .s4 });
const bhs = bytes | hs;
const d2 = set(&.{.d2});
const all = bhs | d2;
const scalars = set(&.{ .b, .h, .s, .d });
const one_d = set(&.{.d});
const floats = set(&.{ .h4, .h8, .s2, .s4, .d2 });
const float_scalars = set(&.{ .h, .s, .d });
const any_float = floats | float_scalars;
const ss = set(&.{ .s2, .s4 });
const sd = set(&.{ .s2, .s4, .d2 });
const q_only = set(&.{.b16});

// The classes of the manual.
fn same(u: u32, op: u32) u32 {
    return 0x0e200400 | (u << 29) | (op << 11);
}
fn extra(u: u32, op: u32) u32 {
    return 0x0e008400 | (u << 29) | (op << 11);
}
fn differ(u: u32, op: u32) u32 {
    return 0x0e200000 | (u << 29) | (op << 12);
}
fn misc(u: u32, op: u32) u32 {
    return 0x0e200800 | (u << 29) | (op << 12);
}
fn across(u: u32, op: u32) u32 {
    return 0x0e300800 | (u << 29) | (op << 12);
}
fn shift(u: u32, op: u32) u32 {
    return 0x0f000400 | (u << 29) | (op << 11);
}
fn permute(op: u32) u32 {
    return 0x0e000800 | (op << 12);
}
fn element(u: u32, op: u32) u32 {
    return 0x0f000000 | (u << 29) | (op << 12);
}
const high: u32 = 1 << 23;

fn s3(name: []const u8, u: u32, op: u32, shapes: Set) Row {
    return .{ .name = name, .base = same(u, op), .form = .sized, .sig = .two, .shapes = shapes };
}
fn f3(name: []const u8, u: u32, a: u32, op: u32, shapes: Set) Row {
    return .{ .name = name, .base = same(u, op) | (a << 23), .form = .float3, .sig = .two, .shapes = shapes };
}
fn f2(name: []const u8, u: u32, a: u32, op: u32, shapes: Set) Row {
    return .{ .name = name, .base = misc(u, op) | (a << 23), .form = .float2, .sig = .one, .shapes = shapes };
}
fn m1(name: []const u8, u: u32, op: u32, shapes: Set) Row {
    return .{ .name = name, .base = misc(u, op), .form = .sized, .sig = .one, .shapes = shapes };
}
fn row(name: []const u8, base: u32, form: Form, sig: Sig, shapes: Set, imm: Imm) Row {
    return .{ .name = name, .base = base, .form = form, .sig = sig, .shapes = shapes, .imm = imm };
}

pub const table = made: {
    @setEvalBranchQuota(20000);
    break :made [_]Row{
        // Three registers of the same shape.
        s3("shadd", 0, 0b00000, bhs),
        s3("uhadd", 1, 0b00000, bhs),
        s3("sqadd", 0, 0b00001, all | scalars),
        s3("uqadd", 1, 0b00001, all | scalars),
        s3("srhadd", 0, 0b00010, bhs),
        s3("urhadd", 1, 0b00010, bhs),
        s3("shsub", 0, 0b00100, bhs),
        s3("uhsub", 1, 0b00100, bhs),
        s3("sqsub", 0, 0b00101, all | scalars),
        s3("uqsub", 1, 0b00101, all | scalars),
        s3("cmgt", 0, 0b00110, all | one_d),
        s3("cmhi", 1, 0b00110, all | one_d),
        s3("cmge", 0, 0b00111, all | one_d),
        s3("cmhs", 1, 0b00111, all | one_d),
        s3("sshl", 0, 0b01000, all | one_d),
        s3("ushl", 1, 0b01000, all | one_d),
        s3("sqshl", 0, 0b01001, all | scalars),
        s3("uqshl", 1, 0b01001, all | scalars),
        s3("srshl", 0, 0b01010, all | one_d),
        s3("urshl", 1, 0b01010, all | one_d),
        s3("sqrshl", 0, 0b01011, all | scalars),
        s3("uqrshl", 1, 0b01011, all | scalars),
        s3("smax", 0, 0b01100, bhs),
        s3("umax", 1, 0b01100, bhs),
        s3("smin", 0, 0b01101, bhs),
        s3("umin", 1, 0b01101, bhs),
        s3("sabd", 0, 0b01110, bhs),
        s3("uabd", 1, 0b01110, bhs),
        row("saba", same(0, 0b01111), .sized, .into2, bhs, .none),
        row("uaba", same(1, 0b01111), .sized, .into2, bhs, .none),
        s3("add", 0, 0b10000, all | one_d),
        s3("sub", 1, 0b10000, all | one_d),
        s3("cmtst", 0, 0b10001, all | one_d),
        s3("cmeq", 1, 0b10001, all | one_d),
        row("mla", same(0, 0b10010), .sized, .into2, bhs, .none),
        row("mls", same(1, 0b10010), .sized, .into2, bhs, .none),
        s3("mul", 0, 0b10011, bhs),
        s3("pmul", 1, 0b10011, bytes),
        s3("smaxp", 0, 0b10100, bhs),
        s3("umaxp", 1, 0b10100, bhs),
        s3("sminp", 0, 0b10101, bhs),
        s3("uminp", 1, 0b10101, bhs),
        s3("sqdmulh", 0, 0b10110, hs | set(&.{ .h, .s })),
        s3("sqrdmulh", 1, 0b10110, hs | set(&.{ .h, .s })),
        s3("addp", 0, 0b10111, all),
        // Bit by bit: the size says which.
        row("and", same(0, 0b00011), .plain, .two, bytes, .none),
        row("bic", same(0, 0b00011) | (1 << 22), .plain, .two, bytes, .none),
        row("orr", same(0, 0b00011) | (2 << 22), .plain, .two, bytes, .none),
        row("orn", same(0, 0b00011) | (3 << 22), .plain, .two, bytes, .none),
        row("eor", same(1, 0b00011), .plain, .two, bytes, .none),
        row("bsl", same(1, 0b00011) | (1 << 22), .plain, .into2, bytes, .none),
        row("bit", same(1, 0b00011) | (2 << 22), .plain, .into2, bytes, .none),
        row("bif", same(1, 0b00011) | (3 << 22), .plain, .into2, bytes, .none),
        // Floats.
        f3("fmaxnm", 0, 0, 0b11000, floats),
        f3("fminnm", 0, 1, 0b11000, floats),
        f3("fmaxnmp", 1, 0, 0b11000, floats),
        f3("fminnmp", 1, 1, 0b11000, floats),
        row("fmla", same(0, 0b11001), .float3, .into2, floats, .none),
        row("fmls", same(0, 0b11001) | high, .float3, .into2, floats, .none),
        f3("fadd", 0, 0, 0b11010, floats),
        f3("fsub", 0, 1, 0b11010, floats),
        f3("faddp", 1, 0, 0b11010, floats),
        f3("fabd", 1, 1, 0b11010, any_float),
        f3("fmulx", 0, 0, 0b11011, any_float),
        f3("fmul", 1, 0, 0b11011, floats),
        f3("fcmeq", 0, 0, 0b11100, any_float),
        f3("fcmge", 1, 0, 0b11100, any_float),
        f3("fcmgt", 1, 1, 0b11100, any_float),
        f3("facge", 1, 0, 0b11101, any_float),
        f3("facgt", 1, 1, 0b11101, any_float),
        f3("fmax", 0, 0, 0b11110, floats),
        f3("fmin", 0, 1, 0b11110, floats),
        f3("fmaxp", 1, 0, 0b11110, floats),
        f3("fminp", 1, 1, 0b11110, floats),
        f3("frecps", 0, 0, 0b11111, any_float),
        f3("frsqrts", 0, 1, 0b11111, any_float),
        f3("fdiv", 1, 0, 0b11111, floats),
        // Halves multiplied, singles added.
        row("fmlal", 0x0e20ec00, .plain, .into2, ss, .none),
        row("fmlal2", 0x2e20cc00, .plain, .into2, ss, .none),
        row("fmlsl", 0x0ea0ec00, .plain, .into2, ss, .none),
        row("fmlsl2", 0x2ea0cc00, .plain, .into2, ss, .none),
        // Later additions.
        row("sqrdmlah", extra(1, 0b0000), .sized, .into2, hs | set(&.{ .h, .s }), .none),
        row("sqrdmlsh", extra(1, 0b0001), .sized, .into2, hs | set(&.{ .h, .s }), .none),
        row("sdot", extra(0, 0b0010), .sized, .into2, ss, .none),
        row("udot", extra(1, 0b0010), .sized, .into2, ss, .none),
        row("usdot", extra(0, 0b0011), .sized, .into2, ss, .none),
        row("smmla", extra(0, 0b0100), .sized, .into2, set(&.{.s4}), .none),
        row("ummla", extra(1, 0b0100), .sized, .into2, set(&.{.s4}), .none),
        row("usmmla", extra(0, 0b0101), .sized, .into2, set(&.{.s4}), .none),
        row("fcmla", extra(1, 0b1000), .rotate4, .into2, floats, .rotate4),
        row("fcadd", extra(1, 0b1100), .rotate2, .two, floats, .rotate2),
        row("bfdot", 0x2e40fc00, .plain, .into2, ss, .none),
        row("bfmmla", 0x6e40ec00, .fixed, .q_into2, set(&.{.s4}), .none),
        row("bfmlalb", 0x2ec0fc00, .fixed, .q_into2, set(&.{.s4}), .none),
        row("bfmlalt", 0x6ec0fc00, .fixed, .q_into2, set(&.{.s4}), .none),
        // Three registers of different shapes.
        row("saddl", differ(0, 0b0000), .sized, .long2, bhs, .none),
        row("uaddl", differ(1, 0b0000), .sized, .long2, bhs, .none),
        row("saddw", differ(0, 0b0001), .sized, .wide, bhs, .none),
        row("uaddw", differ(1, 0b0001), .sized, .wide, bhs, .none),
        row("ssubl", differ(0, 0b0010), .sized, .long2, bhs, .none),
        row("usubl", differ(1, 0b0010), .sized, .long2, bhs, .none),
        row("ssubw", differ(0, 0b0011), .sized, .wide, bhs, .none),
        row("usubw", differ(1, 0b0011), .sized, .wide, bhs, .none),
        row("addhn", differ(0, 0b0100), .sized, .narrow2, bhs, .none),
        row("raddhn", differ(1, 0b0100), .sized, .narrow2, bhs, .none),
        row("sabal", differ(0, 0b0101), .sized, .long_into2, bhs, .none),
        row("uabal", differ(1, 0b0101), .sized, .long_into2, bhs, .none),
        row("subhn", differ(0, 0b0110), .sized, .narrow2, bhs, .none),
        row("rsubhn", differ(1, 0b0110), .sized, .narrow2, bhs, .none),
        row("sabdl", differ(0, 0b0111), .sized, .long2, bhs, .none),
        row("uabdl", differ(1, 0b0111), .sized, .long2, bhs, .none),
        row("smlal", differ(0, 0b1000), .sized, .long_into2, bhs, .none),
        row("umlal", differ(1, 0b1000), .sized, .long_into2, bhs, .none),
        row("sqdmlal", differ(0, 0b1001), .sized, .long_into2, hs | set(&.{ .h, .s }), .none),
        row("smlsl", differ(0, 0b1010), .sized, .long_into2, bhs, .none),
        row("umlsl", differ(1, 0b1010), .sized, .long_into2, bhs, .none),
        row("sqdmlsl", differ(0, 0b1011), .sized, .long_into2, hs | set(&.{ .h, .s }), .none),
        row("smull", differ(0, 0b1100), .sized, .long2, bhs, .none),
        row("umull", differ(1, 0b1100), .sized, .long2, bhs, .none),
        row("sqdmull", differ(0, 0b1101), .sized, .long2, hs | set(&.{ .h, .s }), .none),
        row("pmull", differ(0, 0b1110), .sized, .long2, bytes | set(&.{ .d1, .d2 }), .none),
        // Two registers.
        m1("rev64", 0, 0b00000, bhs),
        m1("rev32", 1, 0b00000, set(&.{ .b8, .b16, .h4, .h8 })),
        m1("rev16", 0, 0b00001, bytes),
        m1("saddlp", 0, 0b00010, bhs),
        m1("uaddlp", 1, 0b00010, bhs),
        row("suqadd", misc(0, 0b00011), .sized, .into1, all | scalars, .none),
        row("usqadd", misc(1, 0b00011), .sized, .into1, all | scalars, .none),
        m1("cls", 0, 0b00100, bhs),
        m1("clz", 1, 0b00100, bhs),
        m1("cnt", 0, 0b00101, bytes),
        m1("not", 1, 0b00101, bytes),
        row("rbit", misc(1, 0b00101) | (1 << 22), .plain, .one, bytes, .none),
        row("sadalp", misc(0, 0b00110), .sized, .into1, bhs, .none),
        row("uadalp", misc(1, 0b00110), .sized, .into1, bhs, .none),
        m1("sqabs", 0, 0b00111, all | scalars),
        m1("sqneg", 1, 0b00111, all | scalars),
        m1("cmgtz", 0, 0b01000, all | one_d),
        m1("cmgez", 1, 0b01000, all | one_d),
        m1("cmeqz", 0, 0b01001, all | one_d),
        m1("cmlez", 1, 0b01001, all | one_d),
        m1("cmltz", 0, 0b01010, all | one_d),
        m1("abs", 0, 0b01011, all | one_d),
        m1("neg", 1, 0b01011, all | one_d),
        row("xtn", misc(0, 0b10010), .sized, .narrow1, bhs, .none),
        row("sqxtun", misc(1, 0b10010), .sized, .narrow1, bhs | set(&.{ .b, .h, .s }), .none),
        row("shll", misc(1, 0b10011), .sized, .long1, bhs, .none),
        row("sqxtn", misc(0, 0b10100), .sized, .narrow1, bhs | set(&.{ .b, .h, .s }), .none),
        row("uqxtn", misc(1, 0b10100), .sized, .narrow1, bhs | set(&.{ .b, .h, .s }), .none),
        row("fcvtn", misc(0, 0b10110), .resize, .narrow1, hs, .none),
        row("fcvtxn", misc(1, 0b10110), .resize, .narrow1, ss | set(&.{.s}), .none),
        row("fcvtl", misc(0, 0b10111), .resize, .long1, hs, .none),
        row("bfcvtn", 0x0ea16800, .plain, .narrow1, set(&.{ .h4, .h8 }), .none),
        f2("frintn", 0, 0, 0b11000, floats),
        f2("frinta", 1, 0, 0b11000, floats),
        f2("frintp", 0, 1, 0b11000, floats),
        f2("frintm", 0, 0, 0b11001, floats),
        f2("frintx", 1, 0, 0b11001, floats),
        f2("frintz", 0, 1, 0b11001, floats),
        f2("frinti", 1, 1, 0b11001, floats),
        f2("frint32z", 0, 0, 0b11110, sd),
        f2("frint32x", 1, 0, 0b11110, sd),
        f2("frint64z", 0, 0, 0b11111, sd),
        f2("frint64x", 1, 0, 0b11111, sd),
        f2("fcvtns", 0, 0, 0b11010, any_float),
        f2("fcvtnu", 1, 0, 0b11010, any_float),
        f2("fcvtps", 0, 1, 0b11010, any_float),
        f2("fcvtpu", 1, 1, 0b11010, any_float),
        f2("fcvtms", 0, 0, 0b11011, any_float),
        f2("fcvtmu", 1, 0, 0b11011, any_float),
        f2("fcvtzs", 0, 1, 0b11011, any_float),
        f2("fcvtzu", 1, 1, 0b11011, any_float),
        f2("fcvtas", 0, 0, 0b11100, any_float),
        f2("fcvtau", 1, 0, 0b11100, any_float),
        f2("scvtf", 0, 0, 0b11101, any_float),
        f2("ucvtf", 1, 0, 0b11101, any_float),
        f2("urecpe", 0, 1, 0b11100, ss),
        f2("ursqrte", 1, 1, 0b11100, ss),
        f2("frecpe", 0, 1, 0b11101, any_float),
        f2("frsqrte", 1, 1, 0b11101, any_float),
        f2("frecpx", 0, 1, 0b11111, float_scalars),
        f2("fsqrt", 1, 1, 0b11111, floats),
        f2("fcmgtz", 0, 1, 0b01100, any_float),
        f2("fcmgez", 1, 1, 0b01100, any_float),
        f2("fcmeqz", 0, 1, 0b01101, any_float),
        f2("fcmlez", 1, 1, 0b01101, any_float),
        f2("fcmltz", 0, 1, 0b01110, any_float),
        f2("fabs", 0, 1, 0b01111, floats),
        f2("fneg", 1, 1, 0b01111, floats),
        // Across the lanes. There are none for two singles or doubles but the pairs below.
        row("saddlv", across(0, 0b00011), .sized, .across_long, bytes | set(&.{ .h4, .h8, .s4 }), .none),
        row("uaddlv", across(1, 0b00011), .sized, .across_long, bytes | set(&.{ .h4, .h8, .s4 }), .none),
        row("smaxv", across(0, 0b01010), .sized, .across, bytes | set(&.{ .h4, .h8, .s4 }), .none),
        row("umaxv", across(1, 0b01010), .sized, .across, bytes | set(&.{ .h4, .h8, .s4 }), .none),
        row("sminv", across(0, 0b11010), .sized, .across, bytes | set(&.{ .h4, .h8, .s4 }), .none),
        row("uminv", across(1, 0b11010), .sized, .across, bytes | set(&.{ .h4, .h8, .s4 }), .none),
        row("addv", across(0, 0b11011), .sized, .across, bytes | set(&.{ .h4, .h8, .s4 }), .none),
        row("fmaxnmv", across(0, 0b01100), .float_across, .across, set(&.{ .h4, .h8, .s4 }), .none),
        row("fminnmv", across(0, 0b01100) | high, .float_across, .across, set(&.{ .h4, .h8, .s4 }), .none),
        row("fmaxv", across(0, 0b01111), .float_across, .across, set(&.{ .h4, .h8, .s4 }), .none),
        row("fminv", across(0, 0b01111) | high, .float_across, .across, set(&.{ .h4, .h8, .s4 }), .none),
        // The manual's scalar addp, faddp and so on.
        row("pair_add", 0x5ef1b800, .fixed, .pair, d2, .none),
        row("pair_fadd", 0x7e30d800, .float_pair, .pair, set(&.{ .s2, .d2 }), .none),
        row("pair_fmaxnm", 0x7e30c800, .float_pair, .pair, set(&.{ .s2, .d2 }), .none),
        row("pair_fminnm", 0x7eb0c800, .float_pair, .pair, set(&.{ .s2, .d2 }), .none),
        row("pair_fmax", 0x7e30f800, .float_pair, .pair, set(&.{ .s2, .d2 }), .none),
        row("pair_fmin", 0x7eb0f800, .float_pair, .pair, set(&.{ .s2, .d2 }), .none),
        // Shifts by a number.
        row("sshr", shift(0, 0b00000), .right, .one, all | one_d, .right),
        row("ushr", shift(1, 0b00000), .right, .one, all | one_d, .right),
        row("ssra", shift(0, 0b00010), .right, .into1, all | one_d, .right),
        row("usra", shift(1, 0b00010), .right, .into1, all | one_d, .right),
        row("srshr", shift(0, 0b00100), .right, .one, all | one_d, .right),
        row("urshr", shift(1, 0b00100), .right, .one, all | one_d, .right),
        row("srsra", shift(0, 0b00110), .right, .into1, all | one_d, .right),
        row("ursra", shift(1, 0b00110), .right, .into1, all | one_d, .right),
        row("sri", shift(1, 0b01000), .right, .into1, all | one_d, .right),
        row("shl", shift(0, 0b01010), .left, .one, all | one_d, .left),
        row("sli", shift(1, 0b01010), .left, .into1, all | one_d, .left),
        row("sqshlu", shift(1, 0b01100), .left, .one, all | scalars, .left),
        row("sqshl_n", shift(0, 0b01110), .left, .one, all | scalars, .left),
        row("uqshl_n", shift(1, 0b01110), .left, .one, all | scalars, .left),
        row("shrn", shift(0, 0b10000), .right, .narrow1, bhs, .right),
        row("sqshrun", shift(1, 0b10000), .right, .narrow1, bhs | set(&.{ .b, .h, .s }), .right),
        row("rshrn", shift(0, 0b10001), .right, .narrow1, bhs, .right),
        row("sqrshrun", shift(1, 0b10001), .right, .narrow1, bhs | set(&.{ .b, .h, .s }), .right),
        row("sqshrn", shift(0, 0b10010), .right, .narrow1, bhs | set(&.{ .b, .h, .s }), .right),
        row("uqshrn", shift(1, 0b10010), .right, .narrow1, bhs | set(&.{ .b, .h, .s }), .right),
        row("sqrshrn", shift(0, 0b10011), .right, .narrow1, bhs | set(&.{ .b, .h, .s }), .right),
        row("uqrshrn", shift(1, 0b10011), .right, .narrow1, bhs | set(&.{ .b, .h, .s }), .right),
        row("sshll", shift(0, 0b10100), .left, .long1, bhs, .left),
        row("ushll", shift(1, 0b10100), .left, .long1, bhs, .left),
        row("scvtf_n", shift(0, 0b11100), .right, .one, any_float, .right),
        row("ucvtf_n", shift(1, 0b11100), .right, .one, any_float, .right),
        row("fcvtzs_n", shift(0, 0b11111), .right, .one, any_float, .right),
        row("fcvtzu_n", shift(1, 0b11111), .right, .one, any_float, .right),
        // Lanes.
        row("dup", 0x0e000400, .dup_lane, .of_any, all | scalars, .lane),
        row("dupr", 0x0e000c00, .place, .from_gp, all, .none),
        row("insr", 0x4e001c00, .place, .into_gp, all | set(&.{.d1}), .lane),
        row("ins", 0x6e000400, .ins_lane, .into_any, all | set(&.{.d1}), .lanes),
        row("umov", 0x0e003c00, .move_out, .to_gp, all | set(&.{.d1}), .lane),
        row("smov", 0x0e002c00, .move_out, .to_gp, set(&.{ .b8, .b16, .h4, .h8 }), .lane),
        row("ext", 0x2e000000, .ext, .two, all | set(&.{.d1}), .elements),
        row("uzp1", permute(0b001), .sized, .two, all, .none),
        row("trn1", permute(0b010), .sized, .two, all, .none),
        row("zip1", permute(0b011), .sized, .two, all, .none),
        row("uzp2", permute(0b101), .sized, .two, all, .none),
        row("trn2", permute(0b110), .sized, .two, all, .none),
        row("zip2", permute(0b111), .sized, .two, all, .none),
        // The lower halves of two registers, whatever is above them.
        row("join", permute(0b011), .sized, .halves, d2, .none),
        row("tbl", 0x0e000000, .plain, .table, bytes, .none),
        row("tbx", 0x0e001000, .plain, .table_into, bytes, .none),
        // The low bytes of a general register, and back.
        row("fmov_to", 0x1e270000, .fixed, .from_gp, set(&.{.s}), .none),
        // By one lane of the last register. Those of 16 bits reach only half of the registers: `dup`
        // and the instruction without a lane do the same.
        row("mla_e", element(1, 0b0000), .lane, .into2, ss, .lane),
        row("mls_e", element(1, 0b0100), .lane, .into2, ss, .lane),
        row("mul_e", element(0, 0b1000), .lane, .two, ss, .lane),
        row("smlal_e", element(0, 0b0010), .lane, .long_into2, ss, .lane),
        row("umlal_e", element(1, 0b0010), .lane, .long_into2, ss, .lane),
        row("smlsl_e", element(0, 0b0110), .lane, .long_into2, ss, .lane),
        row("umlsl_e", element(1, 0b0110), .lane, .long_into2, ss, .lane),
        row("smull_e", element(0, 0b1010), .lane, .long2, ss, .lane),
        row("umull_e", element(1, 0b1010), .lane, .long2, ss, .lane),
        row("sqdmlal_e", element(0, 0b0011), .lane, .long_into2, ss | set(&.{.s}), .lane),
        row("sqdmlsl_e", element(0, 0b0111), .lane, .long_into2, ss | set(&.{.s}), .lane),
        row("sqdmull_e", element(0, 0b1011), .lane, .long2, ss | set(&.{.s}), .lane),
        row("sqdmulh_e", element(0, 0b1100), .lane, .two, ss | set(&.{.s}), .lane),
        row("sqrdmulh_e", element(0, 0b1101), .lane, .two, ss | set(&.{.s}), .lane),
        row("sqrdmlah_e", element(1, 0b1101), .lane, .into2, ss | set(&.{.s}), .lane),
        row("sqrdmlsh_e", element(1, 0b1111), .lane, .into2, ss | set(&.{.s}), .lane),
        row("sdot_e", element(0, 0b1110), .lane, .into2, ss, .lane),
        row("udot_e", element(1, 0b1110), .lane, .into2, ss, .lane),
        row("fmla_e", element(0, 0b0001), .lane, .into2, sd | set(&.{ .s, .d }), .lane),
        row("fmls_e", element(0, 0b0101), .lane, .into2, sd | set(&.{ .s, .d }), .lane),
        row("fmul_e", element(0, 0b1001), .lane, .two, sd | set(&.{ .s, .d }), .lane),
        row("fmulx_e", element(1, 0b1001), .lane, .two, sd | set(&.{ .s, .d }), .lane),
        // Cryptography.
        row("aese", 0x4e284800, .fixed, .q_into1, q_only, .none),
        row("aesd", 0x4e285800, .fixed, .q_into1, q_only, .none),
        row("aesmc", 0x4e286800, .fixed, .q1, q_only, .none),
        row("aesimc", 0x4e287800, .fixed, .q1, q_only, .none),
        row("sha1c", 0x5e000000, .fixed, .qsq, set(&.{.s4}), .none),
        row("sha1p", 0x5e001000, .fixed, .qsq, set(&.{.s4}), .none),
        row("sha1m", 0x5e002000, .fixed, .qsq, set(&.{.s4}), .none),
        row("sha1su0", 0x5e003000, .fixed, .q_into2, set(&.{.s4}), .none),
        row("sha256h", 0x5e004000, .fixed, .q_into2, set(&.{.s4}), .none),
        row("sha256h2", 0x5e005000, .fixed, .q_into2, set(&.{.s4}), .none),
        row("sha256su1", 0x5e006000, .fixed, .q_into2, set(&.{.s4}), .none),
        row("sha1h", 0x5e280800, .fixed, .s1, set(&.{.s}), .none),
        row("sha1su1", 0x5e281800, .fixed, .q_into1, set(&.{.s4}), .none),
        row("sha256su0", 0x5e282800, .fixed, .q_into1, set(&.{.s4}), .none),
        row("sha512h", 0xce608000, .fixed, .q_into2, d2, .none),
        row("sha512h2", 0xce608400, .fixed, .q_into2, d2, .none),
        row("sha512su1", 0xce608800, .fixed, .q_into2, d2, .none),
        row("rax1", 0xce608c00, .fixed, .q2, d2, .none),
        row("sha512su0", 0xcec08000, .fixed, .q_into1, d2, .none),
        row("eor3", 0xce000000, .fixed, .q3, q_only, .none),
        row("bcax", 0xce200000, .fixed, .q3, q_only, .none),
        row("xar", 0xce800000, .six, .q2, d2, .six),
        row("sm3ss1", 0xce400000, .fixed, .q3, set(&.{.s4}), .none),
        row("sm3tt1a", 0xce408000, .two_bits, .q_into2, set(&.{.s4}), .two_bits),
        row("sm3tt1b", 0xce408400, .two_bits, .q_into2, set(&.{.s4}), .two_bits),
        row("sm3tt2a", 0xce408800, .two_bits, .q_into2, set(&.{.s4}), .two_bits),
        row("sm3tt2b", 0xce408c00, .two_bits, .q_into2, set(&.{.s4}), .two_bits),
        row("sm3partw1", 0xce60c000, .fixed, .q_into2, set(&.{.s4}), .none),
        row("sm3partw2", 0xce60c400, .fixed, .q_into2, set(&.{.s4}), .none),
        row("sm4e", 0xcec08400, .fixed, .q_into1, set(&.{.s4}), .none),
        row("sm4ekey", 0xce60c800, .fixed, .q2, set(&.{.s4}), .none),
        // Checksums, in general registers.
        row("crc32b", 0x1ac04000, .fixed, .crc, set(&.{.w}), .none),
        row("crc32h", 0x1ac04400, .fixed, .crc, set(&.{.w}), .none),
        row("crc32w", 0x1ac04800, .fixed, .crc, set(&.{.w}), .none),
        row("crc32x", 0x9ac04c00, .fixed, .crc, set(&.{.x}), .none),
        row("crc32cb", 0x1ac05000, .fixed, .crc, set(&.{.w}), .none),
        row("crc32ch", 0x1ac05400, .fixed, .crc, set(&.{.w}), .none),
        row("crc32cw", 0x1ac05800, .fixed, .crc, set(&.{.w}), .none),
        row("crc32cx", 0x9ac05c00, .fixed, .crc, set(&.{.x}), .none),
        // Floats that are no vectors: those of `op.fadd` and the like, for recipes.
        row("fadd_s", 0x1e202800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fsub_s", 0x1e203800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fmul_s", 0x1e200800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fdiv_s", 0x1e201800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fmax_s", 0x1e204800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fmin_s", 0x1e205800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fmaxnm_s", 0x1e206800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fminnm_s", 0x1e207800, .float_pair, .two, set(&.{ .s, .d }), .none),
        row("fmadd_s", 0x1f000000, .float_pair, .three, set(&.{ .s, .d }), .none),
        row("fmsub_s", 0x1f008000, .float_pair, .three, set(&.{ .s, .d }), .none),
        row("fabs_s", 0x1e20c000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("fneg_s", 0x1e214000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("fsqrt_s", 0x1e21c000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frintn_s", 0x1e244000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frintp_s", 0x1e24c000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frintm_s", 0x1e254000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frintz_s", 0x1e25c000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frinta_s", 0x1e264000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frintx_s", 0x1e274000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frinti_s", 0x1e27c000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frint32z_s", 0x1e284000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frint32x_s", 0x1e28c000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frint64z_s", 0x1e294000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("frint64x_s", 0x1e29c000, .float_pair, .one, set(&.{ .s, .d }), .none),
        row("bfcvt", 0x1e634000, .fixed, .s1, set(&.{.h}), .none),
        // f16: `h` in vector registers. Only with the extension of ARMv8.2 but the four conversions.
        row("fadd_h", 0x1ee02800, .fixed, .two, set(&.{.h}), .none),
        row("fsub_h", 0x1ee03800, .fixed, .two, set(&.{.h}), .none),
        row("fmul_h", 0x1ee00800, .fixed, .two, set(&.{.h}), .none),
        row("fdiv_h", 0x1ee01800, .fixed, .two, set(&.{.h}), .none),
        row("fmax_h", 0x1ee04800, .fixed, .two, set(&.{.h}), .none),
        row("fmin_h", 0x1ee05800, .fixed, .two, set(&.{.h}), .none),
        row("fmaxnm_h", 0x1ee06800, .fixed, .two, set(&.{.h}), .none),
        row("fminnm_h", 0x1ee07800, .fixed, .two, set(&.{.h}), .none),
        row("fmadd_h", 0x1fc00000, .fixed, .three, set(&.{.h}), .none),
        row("fmsub_h", 0x1fc08000, .fixed, .three, set(&.{.h}), .none),
        row("fabs_h", 0x1ee0c000, .fixed, .one, set(&.{.h}), .none),
        row("fneg_h", 0x1ee14000, .fixed, .one, set(&.{.h}), .none),
        row("fsqrt_h", 0x1ee1c000, .fixed, .one, set(&.{.h}), .none),
        row("frintn_h", 0x1ee44000, .fixed, .one, set(&.{.h}), .none),
        row("frintp_h", 0x1ee4c000, .fixed, .one, set(&.{.h}), .none),
        row("frintm_h", 0x1ee54000, .fixed, .one, set(&.{.h}), .none),
        row("frintz_h", 0x1ee5c000, .fixed, .one, set(&.{.h}), .none),
        row("frinta_h", 0x1ee64000, .fixed, .one, set(&.{.h}), .none),
        row("frintx_h", 0x1ee74000, .fixed, .one, set(&.{.h}), .none),
        row("frinti_h", 0x1ee7c000, .fixed, .one, set(&.{.h}), .none),
        row("cvt_hs", 0x1ee24000, .fixed, .one, set(&.{.h}), .none), // half -> single
        row("cvt_sh", 0x1e23c000, .fixed, .one, set(&.{.h}), .none), // single -> half
        // Between floats of any size and general registers of 4 and 8 bytes; `_n`: with digits behind
        // the point.
        row("fcvtns_w", 0x1e200000, .float_type, .to_w, float_scalars, .none),
        row("fcvtns_x", 0x9e200000, .float_type, .to_x, float_scalars, .none),
        row("fcvtnu_w", 0x1e210000, .float_type, .to_w, float_scalars, .none),
        row("fcvtnu_x", 0x9e210000, .float_type, .to_x, float_scalars, .none),
        row("fcvtps_w", 0x1e280000, .float_type, .to_w, float_scalars, .none),
        row("fcvtps_x", 0x9e280000, .float_type, .to_x, float_scalars, .none),
        row("fcvtpu_w", 0x1e290000, .float_type, .to_w, float_scalars, .none),
        row("fcvtpu_x", 0x9e290000, .float_type, .to_x, float_scalars, .none),
        row("fcvtms_w", 0x1e300000, .float_type, .to_w, float_scalars, .none),
        row("fcvtms_x", 0x9e300000, .float_type, .to_x, float_scalars, .none),
        row("fcvtmu_w", 0x1e310000, .float_type, .to_w, float_scalars, .none),
        row("fcvtmu_x", 0x9e310000, .float_type, .to_x, float_scalars, .none),
        row("fcvtzs_w", 0x1e380000, .float_type, .to_w, float_scalars, .none),
        row("fcvtzs_x", 0x9e380000, .float_type, .to_x, float_scalars, .none),
        row("fcvtzu_w", 0x1e390000, .float_type, .to_w, float_scalars, .none),
        row("fcvtzu_x", 0x9e390000, .float_type, .to_x, float_scalars, .none),
        row("fcvtas_w", 0x1e240000, .float_type, .to_w, float_scalars, .none),
        row("fcvtas_x", 0x9e240000, .float_type, .to_x, float_scalars, .none),
        row("fcvtau_w", 0x1e250000, .float_type, .to_w, float_scalars, .none),
        row("fcvtau_x", 0x9e250000, .float_type, .to_x, float_scalars, .none),
        row("scvtf_w", 0x1e220000, .float_type, .from_w, float_scalars, .none),
        row("fcvtzs_wn", 0x1e180000, .float_type, .to_w, float_scalars, .whole32),
        row("scvtf_wn", 0x1e020000, .float_type, .from_w, float_scalars, .whole32),
        row("scvtf_x", 0x9e220000, .float_type, .from_x, float_scalars, .none),
        row("fcvtzs_xn", 0x9e180000, .float_type, .to_x, float_scalars, .whole64),
        row("scvtf_xn", 0x9e020000, .float_type, .from_x, float_scalars, .whole64),
        row("ucvtf_w", 0x1e230000, .float_type, .from_w, float_scalars, .none),
        row("fcvtzu_wn", 0x1e190000, .float_type, .to_w, float_scalars, .whole32),
        row("ucvtf_wn", 0x1e030000, .float_type, .from_w, float_scalars, .whole32),
        row("ucvtf_x", 0x9e230000, .float_type, .from_x, float_scalars, .none),
        row("fcvtzu_xn", 0x9e190000, .float_type, .to_x, float_scalars, .whole64),
        row("ucvtf_xn", 0x9e030000, .float_type, .from_x, float_scalars, .whole64),
    };
};

pub fn index(r: usize, shape: Shape) i64 {
    return @intCast(r * 32 + @backingInt(shape));
}
pub fn known(i: i64) bool {
    if (i < 0 or i >= table.len * 32) return false;
    const s = i & 31;
    return s < Shape.texts.len and (table[@intCast(i >> 5)].shapes >> @intCast(s)) & 1 != 0;
}
pub fn rowOf(i: i64) *const Row {
    return &table[@intCast(i >> 5)];
}
pub fn shapeOf(i: i64) Shape {
    return @fromBackingInt(@as(u5, @intCast(i & 31)));
}
/// `name.shape` as recipes write it.
pub fn find(text: []const u8) ?i64 {
    const dot = std.mem.findScalarLast(u8, text, '.') orelse return null;
    const shape: Shape = for (Shape.texts, 0..) |t, i| {
        if (std.mem.eql(u8, t, text[dot + 1 ..])) break @fromBackingInt(@as(u5, @intCast(i)));
    } else return null;
    for (&table, 0..) |*r, i| {
        if (!std.mem.eql(u8, r.name, text[0..dot])) continue;
        const x = index(i, shape);
        return if (known(x)) x else null;
    }
    return null;
}

pub const Desc = struct {
    result: Kind,
    args: [3]Kind,
    /// The result is in the register of the first operand.
    tied: bool,
    imm: Imm,
    /// Bits of an element.
    bits: u32,
    /// How many numbers a recipe gives.
    numbers: usize,
};

pub fn describe(i: i64) Desc {
    const r = rowOf(i);
    const s = shapeOf(i);
    const f = s.full();
    const l = s.long();
    const n: Kind = .none;
    var tied = false;
    const k: [4]Kind = switch (r.sig) {
        .one => .{ f, f, n, n },
        .two => .{ f, f, f, n },
        .into1 => .{ f, f, f, n },
        .into2 => .{ f, f, f, f },
        .long1 => .{ l, f, n, n },
        .long2 => .{ l, f, f, n },
        .long_into2 => .{ l, l, f, f },
        .wide => .{ l, l, f, n },
        .narrow1 => if (s.isQ()) .{ .q, .d, .q, n } else .{ f, l, n, n },
        .narrow2 => if (s.isQ()) .{ .q, .d, .q, .q } else .{ f, l, l, n },
        .across => .{ if (s.log() == 3) .d else .s, f, n, n },
        .across_long => .{ if (s.log() == 2) .d else .s, f, n, n },
        .pair => .{ if (s.log() == 3) .d else .s, f, n, n },
        .from_gp => .{ switch (s) {
            .h, .s => .s,
            else => f,
        }, if (s.log() == 3) .x else .w, n, n },
        .to_gp => .{ if (s.log() == 3) .x else .w, if (s.isScalar()) f else .v, n, n },
        .from_w => .{ f, .w, n, n },
        .from_x => .{ f, .x, n, n },
        .to_w => .{ .w, f, n, n },
        .to_x => .{ .x, f, n, n },
        .into_gp => .{ f, f, if (s.log() == 3) .x else .w, n },
        .of_any => .{ f, .v, n, n },
        .into_any => .{ f, f, .v, n },
        .halves => .{ .q, .d, .d, n },
        .table => .{ f, .q, f, n },
        .table_into => .{ f, f, .q, f },
        .q1 => .{ .q, .q, n, n },
        .q2 => .{ .q, .q, .q, n },
        .q3 => .{ .q, .q, .q, .q },
        .three => .{ f, f, f, f },
        .q_into1 => .{ .q, .q, .q, n },
        .q_into2 => .{ .q, .q, .q, .q },
        .qsq => .{ .q, .q, .s, .q },
        .s1 => .{ .s, .s, n, n },
        .crc => .{ .w, .w, f, n },
    };
    switch (r.sig) {
        .into1, .into2, .long_into2, .into_gp, .into_any, .table_into, .q_into1, .q_into2, .qsq => tied = true,
        .narrow1, .narrow2 => tied = s.isQ(),
        else => {},
    }
    // The last register of these gives one lane and may be of either size.
    var a: [3]Kind = .{ k[1], k[2], k[3] };
    if (r.form == .lane) a[if (tied) 2 else 1] = .v;
    return .{ .result = k[0], .args = a, .tied = tied, .imm = r.imm, .bits = s.bits(), .numbers = switch (r.imm) {
        .none => 0,
        .lanes => 2,
        else => 1,
    } };
}
pub fn isTied(i: i64) bool {
    return describe(i).tied;
}

/// Two halves, the lower one first, become one register.
pub const join_halves = made: {
    @setEvalBranchQuota(400_000);
    break :made find("join.2d").?;
};

/// `Inst.scale` for the numbers of a recipe, the lane it writes first; null: they do not fit.
/// `sizes`: how many bytes each operand has, which says how many lanes it has.
pub fn number(i: i64, x: [2]i64, sizes: [3]u32) ?u8 {
    const y = describe(i);
    const n = x[0];
    const size = y.bits / 8;
    // Where a lane is read: in the last operand, or for `insr` written: in the first.
    const from = if (rowOf(i).sig == .into_gp) sizes[0] else if (sizes[2] != 0) sizes[2] else if (sizes[1] != 0) sizes[1] else sizes[0];
    const fine = switch (y.imm) {
        .none => true,
        .left => n >= 0 and n < y.bits,
        .right => n >= 1 and n <= y.bits,
        .lane => n >= 0 and n < from / size,
        .lanes => n >= 0 and n < sizes[0] / size and x[1] >= 0 and x[1] < sizes[1] / size,
        .elements => n >= 0 and n < sizes[0] / size,
        .rotate4 => n == 0 or n == 90 or n == 180 or n == 270,
        .rotate2 => n == 90 or n == 270,
        .six => n >= 0 and n < 64,
        .two_bits => n >= 0 and n < 4,
        .whole32 => n >= 1 and n <= 32,
        .whole64 => n >= 1 and n <= 64,
    };
    if (!fine) return null;
    return switch (y.imm) {
        // In quarters, so that it fits.
        .rotate4, .rotate2 => @intCast(@divTrunc(n, 90)),
        .lanes => @intCast(n | (x[1] << 4)),
        else => @intCast(n),
    };
}

/// The machine word. Registers are numbers below 32; `a`, `b`, `c` are the operands, and of an
/// instruction that writes into its first one, `a` is `d`.
pub fn encode(i: i64, d: u32, a: u32, b: u32, c: u32, n: u32) Error!u32 {
    if (!known(i)) return error.Unsupported;
    const r = rowOf(i);
    const s = shapeOf(i);
    const x = describe(i);
    if (x.tied and a != d) return error.Unsupported;
    const rn = if (x.tied) b else a;
    const rm = if (x.tied) c else b;
    const count: u32 = (if (x.args[0] != .none) @as(u32, 1) else 0) + @intFromBool(x.args[1] != .none) + @intFromBool(x.args[2] != .none);
    const regs = d | field(rn, 5) | field(if (count - @intFromBool(x.tied) >= 2) rm else 0, 16) | field(if (count == 3 and !x.tied) c else 0, 10);
    const lg = s.log();
    const size = field(lg, 22);
    const dbl: u32 = if (lg == 3) 1 << 22 else 0;
    // Among scalars the bit of Q is set, and one more.
    const q: u32 = if (s.isScalar()) 0x5000_0000 else if (s.isQ()) 1 << 30 else 0;
    const at_lane = field(field((n << 1) | 1, lg), 16);
    const how: u32 = switch (r.form) {
        .sized => q | size,
        .plain => q,
        .fixed => 0,
        .float3 => switch (lg) {
            // Half: 10 instead of 01 before Rm, and two bits of the opcode less.
            1 => return regs | q | (r.base & ~@as(u32, 0x0020_c000)) | (1 << 22),
            2, 3 => q | dbl,
            else => return error.Unsupported,
        },
        .float2 => switch (lg) {
            1 => q | 0x0058_0000,
            2, 3 => q | dbl,
            else => return error.Unsupported,
        },
        .resize => q | field(lg - 1, 22),
        .left => q | field(s.bits() + n, 16),
        .right => q | field(2 * s.bits() - n, 16),
        .dup_lane => q | at_lane,
        .place => at_lane | (if (r.sig == .from_gp) q else 0),
        .move_out => at_lane | (if (lg == 3) @as(u32, 1 << 30) else 0),
        .ins_lane => field(field(((n & 15) << 1) | 1, lg), 16) | field(field(n >> 4, lg), 11),
        .lane => q | size | (if (lg == 3) field(n, 11) else field(n & 1, 21) | field(n >> 1, 11)),
        .ext => q | field(field(n, lg), 11),
        .float_across => q | (if (lg == 2) @as(u32, 1 << 29) else 0),
        .float_pair => dbl,
        .float_type => field(switch (lg) {
            1 => 3,
            2 => 0,
            else => 1,
        }, 22) | (if (r.imm == .none) 0 else field(64 - n, 10)),
        .rotate4 => q | size | field(n, 11),
        .rotate2 => q | size | field(n >> 1, 12),
        .six => field(n, 10),
        .two_bits => field(n, 12),
    };
    return regs | r.base | how;
}
fn field(x: u32, at: u32) u32 {
    return x << @intCast(at);
}

test "vector instructions: words of the manual" {
    // Mnemonic, number, word: registers d = 0, then 1, 2, 3 for the others.
    const t = [_]struct { []const u8, u32, u32 }{
        .{ "add.16b", 0, 0x4e228420 },
        .{ "add.2s", 0, 0x0ea28420 },
        .{ "add.d", 0, 0x5ee28420 },
        .{ "sub.4s", 0, 0x6ea28420 },
        .{ "sqadd.b", 0, 0x5e220c20 },
        .{ "uqsub.8h", 0, 0x6e622c20 },
        .{ "cmhi.8b", 0, 0x2e223420 },
        .{ "cmeq.4s", 0, 0x6ea28c20 },
        .{ "mul.8h", 0, 0x4e629c20 },
        .{ "smax.4s", 0, 0x4ea26420 },
        .{ "and.16b", 0, 0x4e221c20 },
        .{ "bic.8b", 0, 0x0e621c20 },
        .{ "orr.16b", 0, 0x4ea21c20 },
        .{ "eor.16b", 0, 0x6e221c20 },
        .{ "fadd.4s", 0, 0x4e22d420 },
        .{ "fadd.2d", 0, 0x4e62d420 },
        .{ "fadd.4h", 0, 0x0e421420 },
        .{ "fsub.8h", 0, 0x4ec21420 },
        .{ "fmul.2s", 0, 0x2e22dc20 },
        .{ "fcmgt.4s", 0, 0x6ea2e420 },
        .{ "fabd.s", 0, 0x7ea2d420 },
        .{ "fabd.h", 0, 0x7ec21420 },
        .{ "saddl.8b", 0, 0x0e220020 },
        .{ "saddl.16b", 0, 0x4e220020 },
        .{ "umull.2s", 0, 0x2ea2c020 },
        .{ "pmull.8b", 0, 0x0e22e020 },
        .{ "pmull.1d", 0, 0x0ee2e020 },
        .{ "pmull.2d", 0, 0x4ee2e020 },
        .{ "addhn.8b", 0, 0x0e224020 },
        .{ "rev64.16b", 0, 0x4e200820 },
        .{ "rev32.8h", 0, 0x6e600820 },
        .{ "cnt.8b", 0, 0x0e205820 },
        .{ "not.16b", 0, 0x6e205820 },
        .{ "rbit.16b", 0, 0x6e605820 },
        .{ "abs.4s", 0, 0x4ea0b820 },
        .{ "neg.2d", 0, 0x6ee0b820 },
        .{ "xtn.8b", 0, 0x0e212820 },
        .{ "sqxtun.4h", 0, 0x2e612820 },
        .{ "fcvtl.4h", 0, 0x0e217820 },
        .{ "fcvtl.4s", 0, 0x4e617820 },
        .{ "fcvtn.2s", 0, 0x0e616820 },
        .{ "fcvtzs.4s", 0, 0x4ea1b820 },
        .{ "scvtf.2d", 0, 0x4e61d820 },
        .{ "scvtf.8h", 0, 0x4e79d820 },
        .{ "frinta.4s", 0, 0x6e218820 },
        .{ "fneg.4s", 0, 0x6ea0f820 },
        .{ "fabs.4h", 0, 0x0ef8f820 },
        .{ "fsqrt.2d", 0, 0x6ee1f820 },
        .{ "frecpe.2s", 0, 0x0ea1d820 },
        .{ "addv.16b", 0, 0x4e31b820 },
        .{ "umaxv.8h", 0, 0x6e70a820 },
        .{ "uaddlv.8b", 0, 0x2e303820 },
        .{ "fmaxv.4s", 0, 0x6e30f820 },
        .{ "pair_add.2d", 0, 0x5ef1b820 },
        .{ "pair_fadd.2d", 0, 0x7e70d820 },
        .{ "sshr.16b", 1, 0x4f0f0420 },
        .{ "ushr.4s", 31, 0x6f210420 },
        .{ "ushr.d", 64, 0x7f400420 },
        .{ "shl.8h", 3, 0x4f135420 },
        .{ "shrn.8b", 4, 0x0f0c8420 },
        .{ "sshll.8b", 0, 0x0f08a420 },
        .{ "ushll.4s", 2, 0x6f22a420 },
        .{ "dup.4s", 1, 0x4e0c0420 },
        .{ "dup.d", 1, 0x5e180420 },
        .{ "dupr.8h", 0, 0x4e020c20 },
        .{ "dupr.2d", 0, 0x4e080c20 },
        .{ "umov.4s", 3, 0x0e1c3c20 },
        .{ "umov.2d", 1, 0x4e183c20 },
        .{ "smov.16b", 5, 0x0e0b2c20 },
        .{ "ext.16b", 8, 0x6e024020 },
        .{ "ext.8h", 4, 0x6e024020 },
        .{ "fmsub_s.d", 0, 0x1f428c20 },
        .{ "fadd_s.d", 0, 0x1e622820 },
        .{ "uzp1.16b", 0, 0x4e021820 },
        .{ "zip2.4s", 0, 0x4e827820 },
        .{ "trn1.2d", 0, 0x4ec22820 },
        .{ "tbl.16b", 0, 0x4e020020 },
        .{ "fmul_e.4s", 1, 0x4fa29020 },
        .{ "fmul_e.2d", 1, 0x4fc29820 },
        .{ "mul_e.4s", 3, 0x4fa28820 },
        .{ "aesmc.16b", 0, 0x4e286820 },
        .{ "sha1h.s", 0, 0x5e280820 },
        .{ "rax1.2d", 0, 0xce628c20 },
        .{ "eor3.16b", 0, 0xce020c20 },
        .{ "xar.2d", 63, 0xce82fc20 },
        .{ "crc32b.w", 0, 0x1ac24020 },
        .{ "crc32cx.x", 0, 0x9ac25c20 },
        .{ "fcadd.4s", 1, 0x6e82e420 },
        .{ "fcadd.4s", 3, 0x6e82f420 },
        .{ "cvt_hs.h", 0, 0x1ee24020 },
    };
    for (t) |x| {
        const i = find(x[0]) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!isTied(i));
        try std.testing.expectEqual(x[2], try encode(i, 0, 1, 2, 3, x[1]));
    }
    // Those that write into their first operand: 0, then 1 and 2.
    const u = [_]struct { []const u8, u32, u32 }{
        .{ "mla.4s", 0, 0x4ea29420 },
        .{ "fmla.4s", 0, 0x4e22cc20 },
        .{ "fmla.8h", 0, 0x4e420c20 },
        .{ "bsl.16b", 0, 0x6e621c20 },
        .{ "bit.16b", 0, 0x6ea21c20 },
        .{ "smlal.16b", 0, 0x4e228020 },
        .{ "sqdmlal.s", 0, 0x5ea29020 },
        .{ "sadalp.8h", 0, 0x4e606820 },
        .{ "xtn.16b", 0, 0x4e212820 },
        .{ "addhn.16b", 0, 0x4e224020 },
        .{ "ssra.2d", 1, 0x4f7f1420 },
        .{ "sri.8b", 8, 0x2f084420 },
        .{ "sli.8b", 7, 0x2f0f5420 },
        .{ "insr.4s", 2, 0x4e141c20 },
        .{ "ins.4s", 0x21, 0x6e0c4420 },
        .{ "ins.2d", 1, 0x6e180420 },
        .{ "tbx.8b", 0, 0x0e021020 },
        .{ "sdot.4s", 0, 0x4e829420 },
        .{ "udot.2s", 0, 0x2e829420 },
        .{ "usdot.4s", 0, 0x4e829c20 },
        .{ "smmla.4s", 0, 0x4e82a420 },
        .{ "ummla.4s", 0, 0x6e82a420 },
        .{ "usmmla.4s", 0, 0x4e82ac20 },
        .{ "sqrdmlah.4h", 0, 0x2e428420 },
        .{ "sqrdmlsh.4s", 0, 0x6e828c20 },
        .{ "fmla_e.4s", 2, 0x4f821820 },
        .{ "udot_e.4s", 1, 0x6fa2e020 },
        .{ "fcmla.4s", 1, 0x6e82cc20 },
        .{ "aese.16b", 0, 0x4e284820 },
        .{ "sha1c.4s", 0, 0x5e020020 },
        .{ "sha256h2.4s", 0, 0x5e025020 },
        .{ "sha256su0.4s", 0, 0x5e282820 },
        .{ "sha512h.2d", 0, 0xce628020 },
        .{ "sha512su0.2d", 0, 0xcec08020 },
        .{ "sm3tt2b.4s", 3, 0xce42bc20 },
        .{ "sm4e.4s", 0, 0xcec08420 },
        .{ "fmlal.4s", 0, 0x4e22ec20 },
        .{ "fmlal2.2s", 0, 0x2e22cc20 },
    };
    for (u) |x| {
        const i = find(x[0]) orelse return error.TestUnexpectedResult;
        try std.testing.expect(isTied(i));
        try std.testing.expectEqual(x[2], try encode(i, 0, 0, 1, 2, x[1]));
        try std.testing.expectError(error.Unsupported, encode(i, 3, 0, 1, 2, x[1]));
    }
    try std.testing.expect(find("add.4x") == null);
    try std.testing.expect(find("mul.2d") == null);
    try std.testing.expect(find("nothing.4s") == null);
}

test "vector instructions: no two have the same word" {
    // Of all rows and shapes with the same registers and the smallest number they may carry.
    var words: [table.len * 14]u32 = undefined;
    var n: usize = 0;
    for (0..table.len) |r| for (0..Shape.texts.len) |s| {
        const i = index(r, @fromBackingInt(@as(u5, @intCast(s))));
        if (!known(i)) continue;
        const x = describe(i);
        const k: u32 = switch (x.imm) {
            .right => x.bits,
            .whole32, .whole64 => 1,
            .rotate2 => 1,
            else => 0,
        };
        const w = try encode(i, 4, if (x.tied) 4 else 5, 6, 7, k);
        // The same bits, where only the lower halves are known.
        if (i == join_halves) continue;
        // `ext` moves bytes, whatever they are elements of.
        if (table[r].form == .ext and shapeOf(i).log() != 0) continue;
        // One lane that is written or read is the same in 8 and in 16 bytes.
        if (shapeOf(i).isQ() and (table[r].form == .ins_lane or table[r].form == .move_out or table[r].sig == .into_gp)) continue;
        for (words[0..n]) |y| if (y == w) {
            std.debug.print("{s}.{s}: {x}\n", .{ table[r].name, Shape.texts[s], w });
            return error.TestUnexpectedResult;
        };
        words[n] = w;
        n += 1;
    };
    try std.testing.expect(n > 500);
}
