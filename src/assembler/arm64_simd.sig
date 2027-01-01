//! The vector instructions of ARM64 (Advanced SIMD, with the parts of 8.1 to 8.6 and the
//! cryptography), and the scalar instructions that share their names. One name can have several
//! rows, one for each kind of operands.

const std = @import("std");
const types = @import("types.sig");
const arm64 = @import("arm64.sig");

const Error = types.Error;
const Inst = arm64.Inst;
const Arr = arm64.Arr;
const eql = std.mem.eql;

const F = enum {
    /// Vd, Vn, Vm of one arrangement; `m`: which sizes, `s`: which sizes as scalars.
    same,
    /// The same with 8b and 16b only.
    bytes,
    /// The same with floats: h, s, d.
    floats,
    /// Vd, Vn
    two,
    two_bytes,
    two_floats,
    /// Vd, Vn, #0
    zero,
    zero_float,
    /// Vd, Vn: elements twice as large in Vd.
    pairs_long,
    /// Vd, Vn: half as large in Vd.
    narrow,
    shll,
    fcvtl,
    fcvtn,
    /// Rd, Vn
    across,
    across_long,
    across_float,
    pair,
    pair_float,
    /// Vd, Vn, Vm
    long,
    wide,
    half,
    /// Vd, Vn, Vm.t[i]
    element,
    element_long,
    element_float,
    element_dot,
    element_fmlal,
    element_fcmla,
    dot,
    fcmla,
    fcadd,
    fmlal,
    /// Vd, Vn, #n
    shift_right,
    shift_left,
    shift_narrow,
    shift_long,
    extend_long,
    fixed_point,
    dup,
    smov,
    umov,
    ins,
    mov,
    movi,
    mvni,
    logic_imm,
    fmov,
    permute,
    ext,
    tbl,
    /// ld1 to ld4; m: registers, s: 1 for a load
    many,
    one,
    all,
    /// Exactly the operands in `p`.
    exact,
    sm3tt,
    xar,
};
const T = enum { none, b8, b16, h4, h8, s2, s4, d1, d2, q1, sb, sh, ss, sd, sq, i6, h2, b4 };
/// Name, form, bits, two parameters of the form, and the operands of `.exact`.
const Row = struct { []const u8, F, u32, u8, u8, [4]T };
const no_operands = [4]T{ .none, .none, .none, .none };

const B = 1;
const H = 2;
const S = 4;
const D = 8;

const rows = [_]Row{
    // three of one kind
    .{ "shadd", .same, 0x0e200400, B | H | S, 0, no_operands },
    .{ "sqadd", .same, 0x0e200c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "srhadd", .same, 0x0e201400, B | H | S, 0, no_operands },
    .{ "shsub", .same, 0x0e202400, B | H | S, 0, no_operands },
    .{ "sqsub", .same, 0x0e202c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "cmgt", .same, 0x0e203400, B | H | S | D, D, no_operands },
    .{ "cmge", .same, 0x0e203c00, B | H | S | D, D, no_operands },
    .{ "sshl", .same, 0x0e204400, B | H | S | D, D, no_operands },
    .{ "sqshl", .same, 0x0e204c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "srshl", .same, 0x0e205400, B | H | S | D, D, no_operands },
    .{ "sqrshl", .same, 0x0e205c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "smax", .same, 0x0e206400, B | H | S, 0, no_operands },
    .{ "smin", .same, 0x0e206c00, B | H | S, 0, no_operands },
    .{ "sabd", .same, 0x0e207400, B | H | S, 0, no_operands },
    .{ "saba", .same, 0x0e207c00, B | H | S, 0, no_operands },
    .{ "add", .same, 0x0e208400, B | H | S | D, D, no_operands },
    .{ "cmtst", .same, 0x0e208c00, B | H | S | D, D, no_operands },
    .{ "mla", .same, 0x0e209400, B | H | S, 0, no_operands },
    .{ "mul", .same, 0x0e209c00, B | H | S, 0, no_operands },
    .{ "smaxp", .same, 0x0e20a400, B | H | S, 0, no_operands },
    .{ "sminp", .same, 0x0e20ac00, B | H | S, 0, no_operands },
    .{ "sqdmulh", .same, 0x0e20b400, H | S, H | S, no_operands },
    .{ "addp", .same, 0x0e20bc00, B | H | S | D, 0, no_operands },
    .{ "uhadd", .same, 0x2e200400, B | H | S, 0, no_operands },
    .{ "uqadd", .same, 0x2e200c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "urhadd", .same, 0x2e201400, B | H | S, 0, no_operands },
    .{ "uhsub", .same, 0x2e202400, B | H | S, 0, no_operands },
    .{ "uqsub", .same, 0x2e202c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "cmhi", .same, 0x2e203400, B | H | S | D, D, no_operands },
    .{ "cmhs", .same, 0x2e203c00, B | H | S | D, D, no_operands },
    .{ "ushl", .same, 0x2e204400, B | H | S | D, D, no_operands },
    .{ "uqshl", .same, 0x2e204c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "urshl", .same, 0x2e205400, B | H | S | D, D, no_operands },
    .{ "uqrshl", .same, 0x2e205c00, B | H | S | D, B | H | S | D, no_operands },
    .{ "umax", .same, 0x2e206400, B | H | S, 0, no_operands },
    .{ "umin", .same, 0x2e206c00, B | H | S, 0, no_operands },
    .{ "uabd", .same, 0x2e207400, B | H | S, 0, no_operands },
    .{ "uaba", .same, 0x2e207c00, B | H | S, 0, no_operands },
    .{ "sub", .same, 0x2e208400, B | H | S | D, D, no_operands },
    .{ "cmeq", .same, 0x2e208c00, B | H | S | D, D, no_operands },
    .{ "mls", .same, 0x2e209400, B | H | S, 0, no_operands },
    .{ "pmul", .same, 0x2e209c00, B, 0, no_operands },
    .{ "umaxp", .same, 0x2e20a400, B | H | S, 0, no_operands },
    .{ "uminp", .same, 0x2e20ac00, B | H | S, 0, no_operands },
    .{ "sqrdmulh", .same, 0x2e20b400, H | S, H | S, no_operands },
    .{ "sqrdmlah", .same, 0x2e008400, H | S, H | S, no_operands },
    .{ "sqrdmlsh", .same, 0x2e008c00, H | S, H | S, no_operands },
    .{ "and", .bytes, 0x0e201c00, 0, 0, no_operands },
    .{ "bic", .bytes, 0x0e601c00, 0, 0, no_operands },
    .{ "orr", .bytes, 0x0ea01c00, 0, 0, no_operands },
    .{ "orn", .bytes, 0x0ee01c00, 0, 0, no_operands },
    .{ "eor", .bytes, 0x2e201c00, 0, 0, no_operands },
    .{ "bsl", .bytes, 0x2e601c00, 0, 0, no_operands },
    .{ "bit", .bytes, 0x2ea01c00, 0, 0, no_operands },
    .{ "bif", .bytes, 0x2ee01c00, 0, 0, no_operands },
    .{ "fmaxnm", .floats, 0x0e20c400, 0, 0, no_operands },
    .{ "fmla", .floats, 0x0e20cc00, 0, 0, no_operands },
    .{ "fadd", .floats, 0x0e20d400, 0, 0, no_operands },
    .{ "fmulx", .floats, 0x0e20dc00, 0, 1, no_operands },
    .{ "fcmeq", .floats, 0x0e20e400, 0, 1, no_operands },
    .{ "fmax", .floats, 0x0e20f400, 0, 0, no_operands },
    .{ "frecps", .floats, 0x0e20fc00, 0, 1, no_operands },
    .{ "fminnm", .floats, 0x0ea0c400, 0, 0, no_operands },
    .{ "fmls", .floats, 0x0ea0cc00, 0, 0, no_operands },
    .{ "fsub", .floats, 0x0ea0d400, 0, 0, no_operands },
    .{ "fmin", .floats, 0x0ea0f400, 0, 0, no_operands },
    .{ "frsqrts", .floats, 0x0ea0fc00, 0, 1, no_operands },
    .{ "fmaxnmp", .floats, 0x2e20c400, 0, 0, no_operands },
    .{ "faddp", .floats, 0x2e20d400, 0, 0, no_operands },
    .{ "fmul", .floats, 0x2e20dc00, 0, 0, no_operands },
    .{ "fcmge", .floats, 0x2e20e400, 0, 1, no_operands },
    .{ "facge", .floats, 0x2e20ec00, 0, 1, no_operands },
    .{ "fmaxp", .floats, 0x2e20f400, 0, 0, no_operands },
    .{ "fdiv", .floats, 0x2e20fc00, 0, 0, no_operands },
    .{ "fminnmp", .floats, 0x2ea0c400, 0, 0, no_operands },
    .{ "fabd", .floats, 0x2ea0d400, 0, 1, no_operands },
    .{ "fcmgt", .floats, 0x2ea0e400, 0, 1, no_operands },
    .{ "facgt", .floats, 0x2ea0ec00, 0, 1, no_operands },
    .{ "fminp", .floats, 0x2ea0f400, 0, 0, no_operands },
    // two of one kind
    .{ "rev64", .two, 0x0e200800, B | H | S, 0, no_operands },
    .{ "rev16", .two, 0x0e201800, B, 0, no_operands },
    .{ "rev32", .two, 0x2e200800, B | H, 0, no_operands },
    .{ "suqadd", .two, 0x0e203800, B | H | S | D, B | H | S | D, no_operands },
    .{ "usqadd", .two, 0x2e203800, B | H | S | D, B | H | S | D, no_operands },
    .{ "cls", .two, 0x0e204800, B | H | S, 0, no_operands },
    .{ "clz", .two, 0x2e204800, B | H | S, 0, no_operands },
    .{ "cnt", .two, 0x0e205800, B, 0, no_operands },
    .{ "not", .two_bytes, 0x2e205800, 0, 0, no_operands },
    .{ "mvn", .two_bytes, 0x2e205800, 0, 0, no_operands },
    .{ "rbit", .two_bytes, 0x2e605800, 0, 0, no_operands },
    .{ "sqabs", .two, 0x0e207800, B | H | S | D, B | H | S | D, no_operands },
    .{ "sqneg", .two, 0x2e207800, B | H | S | D, B | H | S | D, no_operands },
    .{ "abs", .two, 0x0e20b800, B | H | S | D, D, no_operands },
    .{ "neg", .two, 0x2e20b800, B | H | S | D, D, no_operands },
    .{ "urecpe", .two, 0x0e21c800, S, 0, no_operands },
    .{ "ursqrte", .two, 0x2e21c800, S, 0, no_operands },
    .{ "cmgt", .zero, 0x0e208800, B | H | S | D, D, no_operands },
    .{ "cmeq", .zero, 0x0e209800, B | H | S | D, D, no_operands },
    .{ "cmlt", .zero, 0x0e20a800, B | H | S | D, D, no_operands },
    .{ "cmge", .zero, 0x2e208800, B | H | S | D, D, no_operands },
    .{ "cmle", .zero, 0x2e209800, B | H | S | D, D, no_operands },
    .{ "fcmgt", .zero_float, 0x0ea0c800, 0, 1, no_operands },
    .{ "fcmeq", .zero_float, 0x0ea0d800, 0, 1, no_operands },
    .{ "fcmlt", .zero_float, 0x0ea0e800, 0, 1, no_operands },
    .{ "fcmge", .zero_float, 0x2ea0c800, 0, 1, no_operands },
    .{ "fcmle", .zero_float, 0x2ea0d800, 0, 1, no_operands },
    .{ "fabs", .two_floats, 0x0ea0f800, 0, 0, no_operands },
    .{ "fneg", .two_floats, 0x2ea0f800, 0, 0, no_operands },
    .{ "frintn", .two_floats, 0x0e218800, 0, 0, no_operands },
    .{ "frintm", .two_floats, 0x0e219800, 0, 0, no_operands },
    .{ "fcvtns", .two_floats, 0x0e21a800, 0, 1, no_operands },
    .{ "fcvtms", .two_floats, 0x0e21b800, 0, 1, no_operands },
    .{ "fcvtas", .two_floats, 0x0e21c800, 0, 1, no_operands },
    .{ "scvtf", .two_floats, 0x0e21d800, 0, 1, no_operands },
    .{ "frintp", .two_floats, 0x0ea18800, 0, 0, no_operands },
    .{ "frintz", .two_floats, 0x0ea19800, 0, 0, no_operands },
    .{ "fcvtps", .two_floats, 0x0ea1a800, 0, 1, no_operands },
    .{ "fcvtzs", .two_floats, 0x0ea1b800, 0, 1, no_operands },
    .{ "frecpe", .two_floats, 0x0ea1d800, 0, 1, no_operands },
    .{ "frinta", .two_floats, 0x2e218800, 0, 0, no_operands },
    .{ "frintx", .two_floats, 0x2e219800, 0, 0, no_operands },
    .{ "fcvtnu", .two_floats, 0x2e21a800, 0, 1, no_operands },
    .{ "fcvtmu", .two_floats, 0x2e21b800, 0, 1, no_operands },
    .{ "fcvtau", .two_floats, 0x2e21c800, 0, 1, no_operands },
    .{ "ucvtf", .two_floats, 0x2e21d800, 0, 1, no_operands },
    .{ "frinti", .two_floats, 0x2ea19800, 0, 0, no_operands },
    .{ "fcvtpu", .two_floats, 0x2ea1a800, 0, 1, no_operands },
    .{ "fcvtzu", .two_floats, 0x2ea1b800, 0, 1, no_operands },
    .{ "frsqrte", .two_floats, 0x2ea1d800, 0, 1, no_operands },
    .{ "fsqrt", .two_floats, 0x2ea1f800, 0, 0, no_operands },
    // Of scalars only.
    .{ "frecpx", .two_floats, 0x0ea1f800, 2, 1, no_operands },
    // Not for halves; those have no bit pattern here.
    .{ "frint32z", .two_floats, 0x0e21e800, 1, 0, no_operands },
    .{ "frint64z", .two_floats, 0x0e21f800, 1, 0, no_operands },
    .{ "frint32x", .two_floats, 0x2e21e800, 1, 0, no_operands },
    .{ "frint64x", .two_floats, 0x2e21f800, 1, 0, no_operands },
    .{ "saddlp", .pairs_long, 0x0e202800, B | H | S, 0, no_operands },
    .{ "sadalp", .pairs_long, 0x0e206800, B | H | S, 0, no_operands },
    .{ "uaddlp", .pairs_long, 0x2e202800, B | H | S, 0, no_operands },
    .{ "uadalp", .pairs_long, 0x2e206800, B | H | S, 0, no_operands },
    .{ "xtn", .narrow, 0x0e212800, 0, 0, no_operands },
    .{ "xtn2", .narrow, 0x4e212800, 0, 0, no_operands },
    .{ "sqxtn", .narrow, 0x0e214800, 0, 1, no_operands },
    .{ "sqxtn2", .narrow, 0x4e214800, 0, 0, no_operands },
    .{ "sqxtun", .narrow, 0x2e212800, 0, 1, no_operands },
    .{ "sqxtun2", .narrow, 0x6e212800, 0, 0, no_operands },
    .{ "uqxtn", .narrow, 0x2e214800, 0, 1, no_operands },
    .{ "uqxtn2", .narrow, 0x6e214800, 0, 0, no_operands },
    .{ "shll", .shll, 0x2e213800, 0, 0, no_operands },
    .{ "shll2", .shll, 0x6e213800, 0, 0, no_operands },
    .{ "fcvtl", .fcvtl, 0x0e217800, 0, 0, no_operands },
    .{ "fcvtl2", .fcvtl, 0x4e217800, 0, 0, no_operands },
    .{ "fcvtn", .fcvtn, 0x0e216800, 0, 0, no_operands },
    .{ "fcvtn2", .fcvtn, 0x4e216800, 0, 0, no_operands },
    .{ "fcvtxn", .exact, 0x2e616800, 0, 0, .{ .s2, .d2, .none, .none } },
    .{ "fcvtxn2", .exact, 0x6e616800, 0, 0, .{ .s4, .d2, .none, .none } },
    .{ "fcvtxn", .exact, 0x7e616800, 0, 0, .{ .ss, .sd, .none, .none } },
    .{ "bfcvtn", .exact, 0x0ea16800, 0, 0, .{ .h4, .s4, .none, .none } },
    .{ "bfcvtn2", .exact, 0x4ea16800, 0, 0, .{ .h8, .s4, .none, .none } },
    // over all elements
    .{ "saddlv", .across_long, 0x0e303800, 0, 0, no_operands },
    .{ "uaddlv", .across_long, 0x2e303800, 0, 0, no_operands },
    .{ "smaxv", .across, 0x0e30a800, 0, 0, no_operands },
    .{ "sminv", .across, 0x0e31a800, 0, 0, no_operands },
    .{ "addv", .across, 0x0e31b800, 0, 0, no_operands },
    .{ "umaxv", .across, 0x2e30a800, 0, 0, no_operands },
    .{ "uminv", .across, 0x2e31a800, 0, 0, no_operands },
    .{ "fmaxnmv", .across_float, 0x2e30c800, 0, 0, no_operands },
    .{ "fmaxv", .across_float, 0x2e30f800, 0, 0, no_operands },
    .{ "fminnmv", .across_float, 0x2eb0c800, 0, 0, no_operands },
    .{ "fminv", .across_float, 0x2eb0f800, 0, 0, no_operands },
    .{ "addp", .pair, 0x5ef1b800, 0, 0, no_operands },
    .{ "fmaxnmp", .pair_float, 0x7e30c800, 0, 0, no_operands },
    .{ "faddp", .pair_float, 0x7e30d800, 0, 0, no_operands },
    .{ "fmaxp", .pair_float, 0x7e30f800, 0, 0, no_operands },
    .{ "fminnmp", .pair_float, 0x7eb0c800, 0, 0, no_operands },
    .{ "fminp", .pair_float, 0x7eb0f800, 0, 0, no_operands },
    // of different sizes
    .{ "saddl", .long, 0x0e200000, B | H | S, 0, no_operands },
    .{ "ssubl", .long, 0x0e202000, B | H | S, 0, no_operands },
    .{ "sabal", .long, 0x0e205000, B | H | S, 0, no_operands },
    .{ "sabdl", .long, 0x0e207000, B | H | S, 0, no_operands },
    .{ "smlal", .long, 0x0e208000, B | H | S, 0, no_operands },
    .{ "smlsl", .long, 0x0e20a000, B | H | S, 0, no_operands },
    .{ "smull", .long, 0x0e20c000, B | H | S, 0, no_operands },
    .{ "uaddl", .long, 0x2e200000, B | H | S, 0, no_operands },
    .{ "usubl", .long, 0x2e202000, B | H | S, 0, no_operands },
    .{ "uabal", .long, 0x2e205000, B | H | S, 0, no_operands },
    .{ "uabdl", .long, 0x2e207000, B | H | S, 0, no_operands },
    .{ "umlal", .long, 0x2e208000, B | H | S, 0, no_operands },
    .{ "umlsl", .long, 0x2e20a000, B | H | S, 0, no_operands },
    .{ "umull", .long, 0x2e20c000, B | H | S, 0, no_operands },
    .{ "sqdmlal", .long, 0x0e209000, H | S, H | S, no_operands },
    .{ "sqdmlsl", .long, 0x0e20b000, H | S, H | S, no_operands },
    .{ "sqdmull", .long, 0x0e20d000, H | S, H | S, no_operands },
    .{ "pmull", .long, 0x0e20e000, B, 0, no_operands },
    .{ "saddl2", .long, 0x4e200000, B | H | S, 0, no_operands },
    .{ "ssubl2", .long, 0x4e202000, B | H | S, 0, no_operands },
    .{ "sabal2", .long, 0x4e205000, B | H | S, 0, no_operands },
    .{ "sabdl2", .long, 0x4e207000, B | H | S, 0, no_operands },
    .{ "smlal2", .long, 0x4e208000, B | H | S, 0, no_operands },
    .{ "smlsl2", .long, 0x4e20a000, B | H | S, 0, no_operands },
    .{ "smull2", .long, 0x4e20c000, B | H | S, 0, no_operands },
    .{ "uaddl2", .long, 0x6e200000, B | H | S, 0, no_operands },
    .{ "usubl2", .long, 0x6e202000, B | H | S, 0, no_operands },
    .{ "uabal2", .long, 0x6e205000, B | H | S, 0, no_operands },
    .{ "uabdl2", .long, 0x6e207000, B | H | S, 0, no_operands },
    .{ "umlal2", .long, 0x6e208000, B | H | S, 0, no_operands },
    .{ "umlsl2", .long, 0x6e20a000, B | H | S, 0, no_operands },
    .{ "umull2", .long, 0x6e20c000, B | H | S, 0, no_operands },
    .{ "sqdmlal2", .long, 0x4e209000, H | S, 0, no_operands },
    .{ "sqdmlsl2", .long, 0x4e20b000, H | S, 0, no_operands },
    .{ "sqdmull2", .long, 0x4e20d000, H | S, 0, no_operands },
    .{ "pmull2", .long, 0x4e20e000, B, 0, no_operands },
    .{ "pmull", .exact, 0x0ee0e000, 0, 0, .{ .q1, .d1, .d1, .none } },
    .{ "pmull2", .exact, 0x4ee0e000, 0, 0, .{ .q1, .d2, .d2, .none } },
    .{ "saddw", .wide, 0x0e201000, 0, 0, no_operands },
    .{ "ssubw", .wide, 0x0e203000, 0, 0, no_operands },
    .{ "uaddw", .wide, 0x2e201000, 0, 0, no_operands },
    .{ "usubw", .wide, 0x2e203000, 0, 0, no_operands },
    .{ "saddw2", .wide, 0x4e201000, 0, 0, no_operands },
    .{ "ssubw2", .wide, 0x4e203000, 0, 0, no_operands },
    .{ "uaddw2", .wide, 0x6e201000, 0, 0, no_operands },
    .{ "usubw2", .wide, 0x6e203000, 0, 0, no_operands },
    .{ "addhn", .half, 0x0e204000, 0, 0, no_operands },
    .{ "subhn", .half, 0x0e206000, 0, 0, no_operands },
    .{ "raddhn", .half, 0x2e204000, 0, 0, no_operands },
    .{ "rsubhn", .half, 0x2e206000, 0, 0, no_operands },
    .{ "addhn2", .half, 0x4e204000, 0, 0, no_operands },
    .{ "subhn2", .half, 0x4e206000, 0, 0, no_operands },
    .{ "raddhn2", .half, 0x6e204000, 0, 0, no_operands },
    .{ "rsubhn2", .half, 0x6e206000, 0, 0, no_operands },
    // with one element
    .{ "mla", .element, 0x2f000000, H | S, 0, no_operands },
    .{ "mls", .element, 0x2f004000, H | S, 0, no_operands },
    .{ "mul", .element, 0x0f008000, H | S, 0, no_operands },
    .{ "sqdmulh", .element, 0x0f00c000, H | S, H | S, no_operands },
    .{ "sqrdmulh", .element, 0x0f00d000, H | S, H | S, no_operands },
    .{ "sqrdmlah", .element, 0x2f00d000, H | S, H | S, no_operands },
    .{ "sqrdmlsh", .element, 0x2f00f000, H | S, H | S, no_operands },
    .{ "smlal", .element_long, 0x0f002000, 0, 0, no_operands },
    .{ "smlsl", .element_long, 0x0f006000, 0, 0, no_operands },
    .{ "smull", .element_long, 0x0f00a000, 0, 0, no_operands },
    .{ "umlal", .element_long, 0x2f002000, 0, 0, no_operands },
    .{ "umlsl", .element_long, 0x2f006000, 0, 0, no_operands },
    .{ "umull", .element_long, 0x2f00a000, 0, 0, no_operands },
    .{ "sqdmlal", .element_long, 0x0f003000, 0, 1, no_operands },
    .{ "sqdmlsl", .element_long, 0x0f007000, 0, 1, no_operands },
    .{ "sqdmull", .element_long, 0x0f00b000, 0, 1, no_operands },
    .{ "smlal2", .element_long, 0x4f002000, 0, 0, no_operands },
    .{ "smlsl2", .element_long, 0x4f006000, 0, 0, no_operands },
    .{ "smull2", .element_long, 0x4f00a000, 0, 0, no_operands },
    .{ "umlal2", .element_long, 0x6f002000, 0, 0, no_operands },
    .{ "umlsl2", .element_long, 0x6f006000, 0, 0, no_operands },
    .{ "umull2", .element_long, 0x6f00a000, 0, 0, no_operands },
    .{ "sqdmlal2", .element_long, 0x4f003000, 0, 0, no_operands },
    .{ "sqdmlsl2", .element_long, 0x4f007000, 0, 0, no_operands },
    .{ "sqdmull2", .element_long, 0x4f00b000, 0, 0, no_operands },
    .{ "fmla", .element_float, 0x0f001000, 0, 0, no_operands },
    .{ "fmls", .element_float, 0x0f005000, 0, 0, no_operands },
    .{ "fmul", .element_float, 0x0f009000, 0, 0, no_operands },
    .{ "fmulx", .element_float, 0x2f009000, 0, 0, no_operands },
    .{ "sdot", .element_dot, 0x0f80e000, 0, 0, no_operands },
    .{ "udot", .element_dot, 0x2f80e000, 0, 0, no_operands },
    .{ "usdot", .element_dot, 0x0f80f000, 0, 0, no_operands },
    .{ "sudot", .element_dot, 0x0f00f000, 0, 0, no_operands },
    .{ "bfdot", .element_dot, 0x0f40f000, 1, 0, no_operands },
    .{ "sdot", .dot, 0x0e809400, 0, 0, no_operands },
    .{ "udot", .dot, 0x2e809400, 0, 0, no_operands },
    .{ "usdot", .dot, 0x0e809c00, 0, 0, no_operands },
    .{ "bfdot", .dot, 0x2e40fc00, 1, 0, no_operands },
    .{ "smmla", .exact, 0x4e80a400, 0, 0, .{ .s4, .b16, .b16, .none } },
    .{ "ummla", .exact, 0x6e80a400, 0, 0, .{ .s4, .b16, .b16, .none } },
    .{ "usmmla", .exact, 0x4e80ac00, 0, 0, .{ .s4, .b16, .b16, .none } },
    .{ "bfmmla", .exact, 0x6e40ec00, 0, 0, .{ .s4, .h8, .h8, .none } },
    .{ "bfmlalb", .exact, 0x2ec0fc00, 0, 0, .{ .s4, .h8, .h8, .none } },
    .{ "bfmlalt", .exact, 0x6ec0fc00, 0, 0, .{ .s4, .h8, .h8, .none } },
    .{ "fcmla", .fcmla, 0x2e00c400, 0, 0, no_operands },
    .{ "fcmla", .element_fcmla, 0x2f001000, 0, 0, no_operands },
    .{ "fcadd", .fcadd, 0x2e00e400, 0, 0, no_operands },
    .{ "fmlal", .fmlal, 0x0e20ec00, 0, 0, no_operands },
    .{ "fmlsl", .fmlal, 0x0ea0ec00, 0, 0, no_operands },
    .{ "fmlal2", .fmlal, 0x2e20cc00, 0, 0, no_operands },
    .{ "fmlsl2", .fmlal, 0x2ea0cc00, 0, 0, no_operands },
    .{ "fmlal", .element_fmlal, 0x0f800000, 0, 0, no_operands },
    .{ "fmlsl", .element_fmlal, 0x0f804000, 0, 0, no_operands },
    .{ "fmlal2", .element_fmlal, 0x2f808000, 0, 0, no_operands },
    .{ "fmlsl2", .element_fmlal, 0x2f80c000, 0, 0, no_operands },
    // by a number
    .{ "sshr", .shift_right, 0x0f000400, B | H | S | D, D, no_operands },
    .{ "ssra", .shift_right, 0x0f001400, B | H | S | D, D, no_operands },
    .{ "srshr", .shift_right, 0x0f002400, B | H | S | D, D, no_operands },
    .{ "srsra", .shift_right, 0x0f003400, B | H | S | D, D, no_operands },
    .{ "ushr", .shift_right, 0x2f000400, B | H | S | D, D, no_operands },
    .{ "usra", .shift_right, 0x2f001400, B | H | S | D, D, no_operands },
    .{ "urshr", .shift_right, 0x2f002400, B | H | S | D, D, no_operands },
    .{ "ursra", .shift_right, 0x2f003400, B | H | S | D, D, no_operands },
    .{ "sri", .shift_right, 0x2f004400, B | H | S | D, D, no_operands },
    .{ "shl", .shift_left, 0x0f005400, B | H | S | D, D, no_operands },
    .{ "sli", .shift_left, 0x2f005400, B | H | S | D, D, no_operands },
    .{ "sqshl", .shift_left, 0x0f007400, B | H | S | D, B | H | S | D, no_operands },
    .{ "sqshlu", .shift_left, 0x2f006400, B | H | S | D, B | H | S | D, no_operands },
    .{ "uqshl", .shift_left, 0x2f007400, B | H | S | D, B | H | S | D, no_operands },
    .{ "shrn", .shift_narrow, 0x0f008400, 0, 0, no_operands },
    .{ "rshrn", .shift_narrow, 0x0f008c00, 0, 0, no_operands },
    .{ "sqshrn", .shift_narrow, 0x0f009400, 0, 1, no_operands },
    .{ "sqrshrn", .shift_narrow, 0x0f009c00, 0, 1, no_operands },
    .{ "sqshrun", .shift_narrow, 0x2f008400, 0, 1, no_operands },
    .{ "sqrshrun", .shift_narrow, 0x2f008c00, 0, 1, no_operands },
    .{ "uqshrn", .shift_narrow, 0x2f009400, 0, 1, no_operands },
    .{ "uqrshrn", .shift_narrow, 0x2f009c00, 0, 1, no_operands },
    .{ "shrn2", .shift_narrow, 0x4f008400, 0, 0, no_operands },
    .{ "rshrn2", .shift_narrow, 0x4f008c00, 0, 0, no_operands },
    .{ "sqshrn2", .shift_narrow, 0x4f009400, 0, 0, no_operands },
    .{ "sqrshrn2", .shift_narrow, 0x4f009c00, 0, 0, no_operands },
    .{ "sqshrun2", .shift_narrow, 0x6f008400, 0, 0, no_operands },
    .{ "sqrshrun2", .shift_narrow, 0x6f008c00, 0, 0, no_operands },
    .{ "uqshrn2", .shift_narrow, 0x6f009400, 0, 0, no_operands },
    .{ "uqrshrn2", .shift_narrow, 0x6f009c00, 0, 0, no_operands },
    .{ "sshll", .shift_long, 0x0f00a400, 0, 0, no_operands },
    .{ "ushll", .shift_long, 0x2f00a400, 0, 0, no_operands },
    .{ "sshll2", .shift_long, 0x4f00a400, 0, 0, no_operands },
    .{ "ushll2", .shift_long, 0x6f00a400, 0, 0, no_operands },
    .{ "sxtl", .extend_long, 0x0f00a400, 0, 0, no_operands },
    .{ "uxtl", .extend_long, 0x2f00a400, 0, 0, no_operands },
    .{ "sxtl2", .extend_long, 0x4f00a400, 0, 0, no_operands },
    .{ "uxtl2", .extend_long, 0x6f00a400, 0, 0, no_operands },
    .{ "scvtf", .fixed_point, 0x0f00e400, 0, 0, no_operands },
    .{ "fcvtzs", .fixed_point, 0x0f00fc00, 0, 0, no_operands },
    .{ "ucvtf", .fixed_point, 0x2f00e400, 0, 0, no_operands },
    .{ "fcvtzu", .fixed_point, 0x2f00fc00, 0, 0, no_operands },
    // moves
    .{ "dup", .dup, 0, 0, 0, no_operands },
    .{ "smov", .smov, 0x0e002c00, 0, 0, no_operands },
    .{ "umov", .umov, 0x0e003c00, 0, 0, no_operands },
    .{ "ins", .ins, 0, 0, 0, no_operands },
    .{ "mov", .mov, 0, 0, 0, no_operands },
    .{ "movi", .movi, 0x0f000400, 0, 0, no_operands },
    .{ "mvni", .mvni, 0x2f000400, 0, 0, no_operands },
    .{ "orr", .logic_imm, 0x0f001400, 0, 0, no_operands },
    .{ "bic", .logic_imm, 0x2f001400, 0, 0, no_operands },
    .{ "fmov", .fmov, 0, 0, 0, no_operands },
    .{ "uzp1", .permute, 0x0e001800, 0, 0, no_operands },
    .{ "trn1", .permute, 0x0e002800, 0, 0, no_operands },
    .{ "zip1", .permute, 0x0e003800, 0, 0, no_operands },
    .{ "uzp2", .permute, 0x0e005800, 0, 0, no_operands },
    .{ "trn2", .permute, 0x0e006800, 0, 0, no_operands },
    .{ "zip2", .permute, 0x0e007800, 0, 0, no_operands },
    .{ "ext", .ext, 0x2e000000, 0, 0, no_operands },
    .{ "tbl", .tbl, 0x0e000000, 0, 0, no_operands },
    .{ "tbx", .tbl, 0x0e001000, 0, 0, no_operands },
    // memory
    .{ "st1", .many, 0x0c000000, 1, 0, no_operands },
    .{ "ld1", .many, 0x0c400000, 1, 0, no_operands },
    .{ "st2", .many, 0x0c008000, 2, 0, no_operands },
    .{ "ld2", .many, 0x0c408000, 2, 0, no_operands },
    .{ "st3", .many, 0x0c004000, 3, 0, no_operands },
    .{ "ld3", .many, 0x0c404000, 3, 0, no_operands },
    .{ "st4", .many, 0x0c000000, 4, 0, no_operands },
    .{ "ld4", .many, 0x0c400000, 4, 0, no_operands },
    .{ "st1", .one, 0x0d000000, 1, 0, no_operands },
    .{ "ld1", .one, 0x0d400000, 1, 0, no_operands },
    .{ "st2", .one, 0x0d200000, 2, 0, no_operands },
    .{ "ld2", .one, 0x0d600000, 2, 0, no_operands },
    .{ "st3", .one, 0x0d002000, 3, 0, no_operands },
    .{ "ld3", .one, 0x0d402000, 3, 0, no_operands },
    .{ "st4", .one, 0x0d202000, 4, 0, no_operands },
    .{ "ld4", .one, 0x0d602000, 4, 0, no_operands },
    .{ "ld1r", .all, 0x0d40c000, 1, 0, no_operands },
    .{ "ld2r", .all, 0x0d60c000, 2, 0, no_operands },
    .{ "ld3r", .all, 0x0d40e000, 3, 0, no_operands },
    .{ "ld4r", .all, 0x0d60e000, 4, 0, no_operands },
    // cryptography
    .{ "aese", .exact, 0x4e284800, 0, 0, .{ .b16, .b16, .none, .none } },
    .{ "aesd", .exact, 0x4e285800, 0, 0, .{ .b16, .b16, .none, .none } },
    .{ "aesmc", .exact, 0x4e286800, 0, 0, .{ .b16, .b16, .none, .none } },
    .{ "aesimc", .exact, 0x4e287800, 0, 0, .{ .b16, .b16, .none, .none } },
    .{ "sha1c", .exact, 0x5e000000, 0, 0, .{ .sq, .ss, .s4, .none } },
    .{ "sha1p", .exact, 0x5e001000, 0, 0, .{ .sq, .ss, .s4, .none } },
    .{ "sha1m", .exact, 0x5e002000, 0, 0, .{ .sq, .ss, .s4, .none } },
    .{ "sha1su0", .exact, 0x5e003000, 0, 0, .{ .s4, .s4, .s4, .none } },
    .{ "sha256h", .exact, 0x5e004000, 0, 0, .{ .sq, .sq, .s4, .none } },
    .{ "sha256h2", .exact, 0x5e005000, 0, 0, .{ .sq, .sq, .s4, .none } },
    .{ "sha256su1", .exact, 0x5e006000, 0, 0, .{ .s4, .s4, .s4, .none } },
    .{ "sha1h", .exact, 0x5e280800, 0, 0, .{ .ss, .ss, .none, .none } },
    .{ "sha1su1", .exact, 0x5e281800, 0, 0, .{ .s4, .s4, .none, .none } },
    .{ "sha256su0", .exact, 0x5e282800, 0, 0, .{ .s4, .s4, .none, .none } },
    .{ "sha512h", .exact, 0xce608000, 0, 0, .{ .sq, .sq, .d2, .none } },
    .{ "sha512h2", .exact, 0xce608400, 0, 0, .{ .sq, .sq, .d2, .none } },
    .{ "sha512su1", .exact, 0xce608800, 0, 0, .{ .d2, .d2, .d2, .none } },
    .{ "sha512su0", .exact, 0xcec08000, 0, 0, .{ .d2, .d2, .none, .none } },
    .{ "eor3", .exact, 0xce000000, 0, 0, .{ .b16, .b16, .b16, .b16 } },
    .{ "bcax", .exact, 0xce200000, 0, 0, .{ .b16, .b16, .b16, .b16 } },
    .{ "rax1", .exact, 0xce608c00, 0, 0, .{ .d2, .d2, .d2, .none } },
    .{ "xar", .xar, 0xce800000, 0, 0, no_operands },
    .{ "sm3ss1", .exact, 0xce400000, 0, 0, .{ .s4, .s4, .s4, .s4 } },
    .{ "sm3tt1a", .sm3tt, 0xce408000, 0, 0, no_operands },
    .{ "sm3tt1b", .sm3tt, 0xce408400, 0, 0, no_operands },
    .{ "sm3tt2a", .sm3tt, 0xce408800, 0, 0, no_operands },
    .{ "sm3tt2b", .sm3tt, 0xce408c00, 0, 0, no_operands },
    .{ "sm3partw1", .exact, 0xce60c000, 0, 0, .{ .s4, .s4, .s4, .none } },
    .{ "sm3partw2", .exact, 0xce60c400, 0, 0, .{ .s4, .s4, .s4, .none } },
    .{ "sm4e", .exact, 0xcec08400, 0, 0, .{ .s4, .s4, .none, .none } },
    .{ "sm4ekey", .exact, 0xce60c800, 0, 0, .{ .s4, .s4, .s4, .none } },
};

pub fn known(name: []const u8) bool {
    for (&rows) |*r| if (eql(u8, r[0], name)) return true;
    return false;
}

/// Null when no row has a form for the operands.
pub fn encode(i: *Inst) Error!?u32 {
    for (&rows) |*r| {
        if (!eql(u8, r[0], i.name)) continue;
        if (try form(i, r)) |w| return w;
    }
    return null;
}

// -------------------------------------------------------------------- operands

const Shape = struct {
    /// log2 of the bytes of an element
    e: u5,
    q: bool,
    num: u32,
};

/// A whole vector; its arrangement may stand behind the name of the instruction.
fn vector(i: *const Inst, k: usize) ?Shape {
    if (k >= i.n) return null;
    const o = &i.ops[k];
    if (o.kind != .vec or o.index != arm64.no_index) return null;
    const r = if (o.arr == .none) i.arr else o.arr;
    return switch (r) {
        .none, .b, .h, .s, .d, .b4, .h2 => null,
        else => .{ .e = arm64.elementOf(r), .q = arm64.whole(r), .num = o.num },
    };
}
/// The same, where only the operands themselves count: null for one that says nothing.
fn said(i: *const Inst, k: usize) bool {
    return i.ops[k].arr != .none;
}
/// A vector of this shape, or one that says nothing when the name does.
fn vectorOf(i: *const Inst, k: usize, e: u5, q: bool) ?u32 {
    if (k >= i.n) return null;
    const o = &i.ops[k];
    if (o.kind != .vec or o.index != arm64.no_index) return null;
    if (o.arr == .none) return if (i.arr != .none) @as(u32, o.num) else null;
    switch (o.arr) {
        .b, .h, .s, .d, .b4, .h2 => return null,
        else => {},
    }
    return if (arm64.elementOf(o.arr) == e and arm64.whole(o.arr) == q) @as(u32, o.num) else null;
}
/// A scalar register: its size and number.
fn scalar(i: *const Inst, k: usize) ?Shape {
    if (k >= i.n or i.ops[k].kind != .reg) return null;
    const e: u5 = switch (i.ops[k].class) {
        .b => 0,
        .h => 1,
        .s => 2,
        .d => 3,
        .q => 4,
        .w, .x => return null,
    };
    return .{ .e = e, .q = false, .num = i.ops[k].num };
}
fn scalarOf(i: *const Inst, k: usize, e: u5) ?u32 {
    const s = scalar(i, k) orelse return null;
    return if (s.e == e) s.num else null;
}
fn general(i: *const Inst, k: usize, x: bool) ?u32 {
    if (k >= i.n or i.ops[k].kind != .reg or i.ops[k].sp) return null;
    return switch (i.ops[k].class) {
        .w => if (x) null else i.ops[k].num,
        .x => if (x) @as(u32, i.ops[k].num) else null,
        else => null,
    };
}
const One = struct { e: u5, num: u32, index: u32 };
/// v0.s[1]
fn single(i: *const Inst, k: usize) ?One {
    if (k >= i.n) return null;
    const o = &i.ops[k];
    if (o.kind != .vec or o.index == arm64.no_index) return null;
    const r = if (o.arr == .none) i.arr else o.arr;
    if (r == .none) return null;
    const e = arm64.elementOf(r);
    if (e > 3 or @as(u32, o.index) << e > 15) return null;
    return .{ .e = e, .num = o.num, .index = o.index };
}
fn has(mask: u8, e: u5) bool {
    return e < 4 and (mask >> @intCast(e)) & 1 != 0;
}
fn quad(q: bool) u32 {
    return if (q) 0x4000_0000 else 0;
}
const as_scalar = 0x5000_0000;

/// The bits of a row with floats of this size: halves have rows of their own shape.
fn floatBits(b: u32, e: u5, three: bool) ?u32 {
    return switch (e) {
        1 => if (three) 0x0e40_0400 | (b & 0x2080_0000) | (b & 0x3800) else b | 0x0058_0000,
        2 => b,
        3 => b | 0x40_0000,
        else => null,
    };
}

fn regs(d: u32, n: u32, m: u32) u32 {
    return d | (n << 5) | (m << 16);
}

// -------------------------------------------------------------------- forms

fn form(i: *Inst, r: *const Row) Error!?u32 {
    const b = r[2];
    const m = r[3];
    const s = r[4];
    switch (r[1]) {
        .same, .floats => {
            if (i.n != 3) return null;
            const fp = r[1] == .floats;
            if (vector(i, 0)) |d| {
                const x = vectorOf(i, 1, d.e, d.q) orelse return null;
                const y = vectorOf(i, 2, d.e, d.q) orelse return null;
                // 1d has no such form
                if (d.e == 3 and !d.q) return null;
                const w = if (fp) floatBits(b, d.e, true) orelse return null else blk: {
                    if (!has(m, d.e)) return null;
                    break :blk b | (@as(u32, d.e) << 22);
                };
                return w | quad(d.q) | regs(d.num, x, y);
            }
            const d = scalar(i, 0) orelse return null;
            const x = scalarOf(i, 1, d.e) orelse return null;
            const y = scalarOf(i, 2, d.e) orelse return null;
            const w = if (fp) (if (s != 0) floatBits(b, d.e, true) orelse return null else return null) else blk: {
                if (!has(s, d.e)) return null;
                break :blk b | (@as(u32, d.e) << 22);
            };
            return w | as_scalar | regs(d.num, x, y);
        },
        .bytes => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e != 0) return null;
            const x = vectorOf(i, 1, 0, d.q) orelse return null;
            const y = vectorOf(i, 2, 0, d.q) orelse return null;
            return b | quad(d.q) | regs(d.num, x, y);
        },
        .two, .two_bytes, .two_floats, .zero, .zero_float => {
            const zero = r[1] == .zero or r[1] == .zero_float;
            if (i.n != @as(usize, if (zero) 3 else 2)) return null;
            if (zero and !arm64.isZero(&i.ops[2])) return null;
            const fp = r[1] == .two_floats or r[1] == .zero_float;
            const v = vector(i, 0);
            const d = v orelse scalar(i, 0) orelse return null;
            const x = (if (v != null) vectorOf(i, 1, d.e, d.q) else scalarOf(i, 1, d.e)) orelse return null;
            if (v != null and d.e == 3 and !d.q) return null;
            var w = b;
            if (fp) {
                if (v == null and s == 0) return null;
                if (m == 1 and d.e == 1) return null;
                if (m == 2 and v != null) return null;
                w = floatBits(b, d.e, false) orelse return null;
            } else if (r[1] == .two_bytes) {
                if (v == null or d.e != 0) return null;
            } else {
                if (!has(if (v != null) m else s, d.e)) return null;
                // urecpe and ursqrte have only one size, which is in the row.
                if (b & 0x1_0000 == 0) w |= @as(u32, d.e) << 22 else w |= 0x80_0000;
            }
            return w | (if (v != null) quad(d.q) else as_scalar) | regs(d.num, x, 0);
        },
        .pairs_long => {
            if (i.n != 2) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e == 0 or !has(m, d.e - 1)) return null;
            const x = vectorOf(i, 1, d.e - 1, d.q) orelse return null;
            return b | (@as(u32, d.e - 1) << 22) | quad(d.q) | regs(d.num, x, 0);
        },
        .narrow => {
            if (i.n != 2) return null;
            const n = narrowed(i, b, s) orelse return null;
            return n.w | (@as(u32, n.e) << 22) | regs(n.d, n.n, 0);
        },
        .shll => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e == 0 or d.e > 3 or !d.q) return null;
            const x = vectorOf(i, 1, d.e - 1, b & 0x4000_0000 != 0) orelse return null;
            const bits = @as(i64, 8) << (d.e - 1);
            _ = try i.num(2, bits, bits);
            return b | (@as(u32, d.e - 1) << 22) | regs(d.num, x, 0);
        },
        .fcvtl => {
            if (i.n != 2) return null;
            const d = vector(i, 0) orelse return null;
            if ((d.e != 2 and d.e != 3) or !d.q) return null;
            const x = vectorOf(i, 1, d.e - 1, b & 0x4000_0000 != 0) orelse return null;
            return b | (@as(u32, d.e - 2) << 22) | regs(d.num, x, 0);
        },
        .fcvtn => {
            if (i.n != 2) return null;
            const d = vector(i, 0) orelse return null;
            if ((d.e != 1 and d.e != 2) or d.q != (b & 0x4000_0000 != 0)) return null;
            const x = vectorOf(i, 1, d.e + 1, true) orelse return null;
            return b | (@as(u32, d.e - 1) << 22) | regs(d.num, x, 0);
        },
        .across, .across_long, .across_float => {
            if (i.n != 2) return null;
            const x = vector(i, 1) orelse return null;
            const long = r[1] == .across_long;
            const d = scalarOf(i, 0, if (long) x.e + 1 else x.e) orelse return null;
            if (r[1] == .across_float) {
                // Halves take the row without bit 29.
                if (x.e == 1) return (b & ~@as(u32, 0x2000_0000)) | quad(x.q) | regs(d, x.num, 0);
                if (x.e != 2 or !x.q) return null;
                return b | 0x4000_0000 | regs(d, x.num, 0);
            }
            if (x.e > 2 or (x.e == 2 and !x.q)) return null;
            return b | (@as(u32, x.e) << 22) | quad(x.q) | regs(d, x.num, 0);
        },
        .pair => {
            if (i.n != 2) return null;
            const d = scalarOf(i, 0, 3) orelse return null;
            const x = vectorOf(i, 1, 3, true) orelse return null;
            return b | regs(d, x, 0);
        },
        .pair_float => {
            if (i.n != 2) return null;
            const d = scalar(i, 0) orelse return null;
            if (i.ops[1].kind != .vec) return null;
            // 2h, 2s, 2d
            const o = &i.ops[1];
            const arr = if (o.arr == .none) i.arr else o.arr;
            const w: u32 = switch (d.e) {
                1 => if (arr == .h2) b & ~@as(u32, 0x2000_0000) else return null,
                2 => if (arr == .s2) b else return null,
                3 => if (arr == .d2) b | 0x40_0000 else return null,
                else => return null,
            };
            return w | regs(d.num, o.num, 0);
        },
        .long => {
            if (i.n != 3) return null;
            const upper = b & 0x4000_0000 != 0;
            if (vector(i, 0)) |d| {
                if (d.e == 0 or !d.q or !has(m, d.e - 1)) return null;
                const x = vectorOf(i, 1, d.e - 1, upper) orelse return null;
                const y = vectorOf(i, 2, d.e - 1, upper) orelse return null;
                return b | (@as(u32, d.e - 1) << 22) | regs(d.num, x, y);
            }
            const d = scalar(i, 0) orelse return null;
            if (d.e == 0 or !has(s, d.e - 1)) return null;
            const x = scalarOf(i, 1, d.e - 1) orelse return null;
            const y = scalarOf(i, 2, d.e - 1) orelse return null;
            return b | as_scalar | (@as(u32, d.e - 1) << 22) | regs(d.num, x, y);
        },
        .wide => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e == 0 or d.e > 3 or !d.q) return null;
            const x = vectorOf(i, 1, d.e, true) orelse return null;
            const y = vectorOf(i, 2, d.e - 1, b & 0x4000_0000 != 0) orelse return null;
            return b | (@as(u32, d.e - 1) << 22) | regs(d.num, x, y);
        },
        .half => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e > 2 or d.q != (b & 0x4000_0000 != 0)) return null;
            const x = vectorOf(i, 1, d.e + 1, true) orelse return null;
            const y = vectorOf(i, 2, d.e + 1, true) orelse return null;
            return b | (@as(u32, d.e) << 22) | regs(d.num, x, y);
        },
        .element, .element_long, .element_float => {
            if (i.n != 3) return null;
            const y = single(i, 2) orelse return null;
            const long = r[1] == .element_long;
            const fp = r[1] == .element_float;
            const v = vector(i, 0);
            const d = v orelse scalar(i, 0) orelse return null;
            if (long and d.e == 0) return null;
            const e = if (long) d.e - 1 else d.e;
            if (y.e != e) return null;
            var w = b;
            var x: u32 = undefined;
            if (v != null) {
                const upper = b & 0x4000_0000 != 0;
                if (long and !d.q) return null;
                if (!long and d.e == 3 and !d.q) return null;
                x = vectorOf(i, 1, e, if (long) upper else d.q) orelse return null;
                if (!long) w |= quad(d.q);
            } else {
                if ((long and s == 0) or (!long and !fp and !has(s, e))) return null;
                x = scalarOf(i, 1, e) orelse return null;
                w |= as_scalar;
            }
            if (fp) {
                w |= switch (e) {
                    1 => 0,
                    2 => 0x80_0000,
                    3 => 0xc0_0000,
                    else => return null,
                };
            } else {
                if (e != 1 and e != 2) return null;
                w |= @as(u32, e) << 22;
            }
            return w | (try indexed(i, y) orelse return null) | regs(d.num, x, 0);
        },
        .element_dot => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            const halves = m != 0;
            if (d.e != 2) return null;
            const x = vectorOf(i, 1, if (halves) 1 else 0, d.q) orelse return null;
            const o = &i.ops[2];
            if (o.kind != .vec or o.index > 3) return null;
            if (o.arr != (if (halves) Arr.h2 else Arr.b4) and !(o.arr == .none and i.arr != .none)) return null;
            return b | quad(d.q) | regs(d.num, x, o.num) | ((@as(u32, o.index) & 1) << 21) | ((@as(u32, o.index) >> 1) << 11);
        },
        .dot => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e != 2) return null;
            const e: u5 = if (m != 0) 1 else 0;
            const x = vectorOf(i, 1, e, d.q) orelse return null;
            const y = vectorOf(i, 2, e, d.q) orelse return null;
            return b | quad(d.q) | regs(d.num, x, y);
        },
        .fcmla, .fcadd => {
            if (i.n != 4) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e == 0 or d.e > 3 or (d.e == 3 and !d.q)) return null;
            const x = vectorOf(i, 1, d.e, d.q) orelse return null;
            const y = vectorOf(i, 2, d.e, d.q) orelse return null;
            const w = b | quad(d.q) | (@as(u32, d.e) << 22) | regs(d.num, x, y);
            const angle = try i.num(3, 0, 270);
            if (r[1] == .fcadd) {
                if (angle != 90 and angle != 270) return i.bad();
                return w | (@as(u32, @intFromBool(angle == 270)) << 12);
            }
            if (angle % 90 != 0) return i.bad();
            return w | ((angle / 90) << 11);
        },
        .element_fcmla => {
            if (i.n != 4) return null;
            const y = single(i, 2) orelse return null;
            const d = vector(i, 0) orelse return null;
            if ((d.e != 1 and d.e != 2) or y.e != d.e or (d.e == 2 and !d.q)) return null;
            const x = vectorOf(i, 1, d.e, d.q) orelse return null;
            const angle = try i.num(3, 0, 270);
            if (angle % 90 != 0) return i.bad();
            // The index counts pairs.
            if (y.index > @as(u32, if (d.e == 2) 1 else if (d.q) 3 else 1)) return i.bad();
            const at = if (d.e == 2) y.index << 11 else ((y.index & 1) << 21) | ((y.index >> 1) << 11);
            return b | quad(d.q) | (@as(u32, d.e) << 22) | ((angle / 90) << 13) | at | regs(d.num, x, y.num);
        },
        .fmlal => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e != 2) return null;
            const x = halvesOf(i, 1, d.q) orelse return null;
            const y = halvesOf(i, 2, d.q) orelse return null;
            return b | quad(d.q) | regs(d.num, x, y);
        },
        .element_fmlal => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            const y = single(i, 2) orelse return null;
            if (d.e != 2 or y.e != 1 or y.num > 15) return null;
            const x = halvesOf(i, 1, d.q) orelse return null;
            return b | quad(d.q) | (try indexed(i, y) orelse return null) | regs(d.num, x, 0);
        },
        .shift_right, .shift_left => {
            if (i.n != 3) return null;
            const v = vector(i, 0);
            const d = v orelse scalar(i, 0) orelse return null;
            if (!has(if (v != null) m else s, d.e) or i.ops[2].kind == .vec or i.ops[2].kind == .reg) return null;
            const x = (if (v != null) vectorOf(i, 1, d.e, d.q) else scalarOf(i, 1, d.e)) orelse return null;
            if (v != null and d.e == 3 and !d.q) return null;
            const bits = @as(u32, 8) << d.e;
            const n = if (r[1] == .shift_right) bits * 2 - try i.num(2, 1, bits) else bits + try i.num(2, 0, bits - 1);
            return b | (if (v != null) quad(d.q) else as_scalar) | (n << 16) | regs(d.num, x, 0);
        },
        .shift_narrow => {
            if (i.n != 3) return null;
            const n = narrowed(i, b, s) orelse return null;
            const bits = @as(u32, 8) << n.e;
            return n.w | ((bits * 2 - try i.num(2, 1, bits)) << 16) | regs(n.d, n.n, 0);
        },
        .shift_long, .extend_long => {
            const by = r[1] == .shift_long;
            if (i.n != @as(usize, if (by) 3 else 2)) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e == 0 or d.e > 3 or !d.q) return null;
            const x = vectorOf(i, 1, d.e - 1, b & 0x4000_0000 != 0) orelse return null;
            const bits = @as(u32, 8) << (d.e - 1);
            const n = if (by) try i.num(2, 0, bits - 1) else 0;
            return b | ((bits + n) << 16) | regs(d.num, x, 0);
        },
        .fixed_point => {
            if (i.n != 3) return null;
            const v = vector(i, 0);
            const d = v orelse scalar(i, 0) orelse return null;
            if (d.e == 0 or d.e > 3) return null;
            const x = (if (v != null) vectorOf(i, 1, d.e, d.q) else scalarOf(i, 1, d.e)) orelse return null;
            if (v != null and d.e == 3 and !d.q) return null;
            const bits = @as(u32, 8) << d.e;
            return b | (if (v != null) quad(d.q) else as_scalar) | ((bits * 2 - try i.num(2, 1, bits)) << 16) | regs(d.num, x, 0);
        },
        .dup => return duplicate(i),
        .smov, .umov => {
            if (i.n != 2) return null;
            const y = single(i, 1) orelse return null;
            const x = i.ops[0].kind == .reg and i.ops[0].class == .x;
            const d = general(i, 0, x) orelse return null;
            if (r[1] == .smov) {
                if (y.e > @as(u5, if (x) 2 else 1)) return null;
            } else if ((y.e == 3) != x) return null;
            return b | quad(x) | (place(y) << 16) | regs(d, y.num, 0);
        },
        .ins => return insert(i),
        .mov => {
            if (i.n != 2) return null;
            if (try insert(i)) |w| return w;
            // mov s0, v1.s[2] and mov w0, v1.s[2]
            if (single(i, 1)) |y| {
                if (scalarOf(i, 0, y.e)) |d| return 0x5e00_0400 | (place(y) << 16) | regs(d, y.num, 0);
                if (y.e < 2) return null;
                const d = general(i, 0, y.e == 3) orelse return null;
                return 0x0e00_3c00 | quad(y.e == 3) | (place(y) << 16) | regs(d, y.num, 0);
            }
            const d = vector(i, 0) orelse return null;
            const x = vectorOf(i, 1, d.e, d.q) orelse return null;
            return 0x0ea0_1c00 | quad(d.q) | regs(d.num, x, x);
        },
        .movi, .mvni, .logic_imm => return modified(i, r),
        .fmov => return moveFloat(i),
        .permute => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e > 3 or (d.e == 3 and !d.q)) return null;
            const x = vectorOf(i, 1, d.e, d.q) orelse return null;
            const y = vectorOf(i, 2, d.e, d.q) orelse return null;
            return b | (@as(u32, d.e) << 22) | quad(d.q) | regs(d.num, x, y);
        },
        .ext => {
            if (i.n != 4) return null;
            const d = vector(i, 0) orelse return null;
            if (d.e != 0) return null;
            const x = vectorOf(i, 1, 0, d.q) orelse return null;
            const y = vectorOf(i, 2, 0, d.q) orelse return null;
            return b | quad(d.q) | (try i.num(3, 0, if (d.q) 15 else 7) << 11) | regs(d.num, x, y);
        },
        .tbl => {
            if (i.n != 3) return null;
            const d = vector(i, 0) orelse return null;
            const o = &i.ops[1];
            if (d.e != 0 or o.kind != .list or o.index != arm64.no_index or (o.arr != .b16 and !(o.arr == .none and i.arr != .none))) return null;
            const y = vectorOf(i, 2, 0, d.q) orelse return null;
            return b | quad(d.q) | (@as(u32, o.count - 1) << 13) | regs(d.num, o.num, y);
        },
        .many, .one, .all => return structure(i, r),
        .exact => {
            var w = b;
            const at = [4]u5{ 0, 5, 16, 10 };
            for (r[5], at, 0..) |t, shift, k| {
                if (t == .none) return if (i.n == k) w else null;
                w |= (exactly(i, k, t) orelse return null) << shift;
            }
            return if (i.n == 4) w else null;
        },
        .sm3tt => {
            if (i.n != 3) return null;
            const d = vectorOf(i, 0, 2, true) orelse return null;
            const x = vectorOf(i, 1, 2, true) orelse return null;
            const y = single(i, 2) orelse return null;
            if (y.e != 2) return null;
            return b | (y.index << 12) | regs(d, x, y.num);
        },
        .xar => {
            if (i.n != 4) return null;
            const d = vectorOf(i, 0, 3, true) orelse return null;
            const x = vectorOf(i, 1, 3, true) orelse return null;
            const y = vectorOf(i, 2, 3, true) orelse return null;
            return b | (try i.num(3, 0, 63) << 10) | regs(d, x, y);
        },
    }
}

fn exactly(i: *const Inst, k: usize, t: T) ?u32 {
    return switch (t) {
        .b8 => vectorOf(i, k, 0, false),
        .b16 => vectorOf(i, k, 0, true),
        .h4 => vectorOf(i, k, 1, false),
        .h8 => vectorOf(i, k, 1, true),
        .s2 => vectorOf(i, k, 2, false),
        .s4 => vectorOf(i, k, 2, true),
        .d1 => vectorOf(i, k, 3, false),
        .d2 => vectorOf(i, k, 3, true),
        // A name that says .8h is not this one.
        .q1 => blk: {
            if (k < i.n and i.ops[k].kind == .vec and !said(i, k) and i.arr != .q1) break :blk null;
            break :blk vectorOf(i, k, 4, true);
        },
        .sb => scalarOf(i, k, 0),
        .sh => scalarOf(i, k, 1),
        .ss => scalarOf(i, k, 2),
        .sd => scalarOf(i, k, 3),
        // Operands of inline assembly are v0 without a word about lanes, which Apple's names take too.
        .sq => scalarOf(i, k, 4) orelse if (i.arr != .none and k < i.n and i.ops[k].kind == .vec and i.ops[k].index == arm64.no_index and !said(i, k)) i.ops[k].num else null,
        .none, .i6, .h2, .b4 => null,
    };
}

const Narrowed = struct { w: u32, e: u5, d: u32, n: u32 };
fn narrowed(i: *const Inst, b: u32, s: u8) ?Narrowed {
    const upper = b & 0x4000_0000 != 0;
    if (vector(i, 0)) |d| {
        if (d.e > 2 or d.q != upper) return null;
        return .{ .w = b, .e = d.e, .d = d.num, .n = vectorOf(i, 1, d.e + 1, true) orelse return null };
    }
    if (s == 0) return null;
    const d = scalar(i, 0) orelse return null;
    if (d.e > 2) return null;
    return .{ .w = b | as_scalar, .e = d.e, .d = d.num, .n = scalarOf(i, 1, d.e + 1) orelse return null };
}
/// 2h for 2s, 4h for 4s
fn halvesOf(i: *const Inst, k: usize, q: bool) ?u32 {
    const o = &i.ops[k];
    if (o.kind != .vec or o.index != arm64.no_index) return null;
    if (o.arr == .none) return if (i.arr != .none) @as(u32, o.num) else null;
    return if (o.arr == (if (q) Arr.h4 else Arr.h2)) @as(u32, o.num) else null;
}

/// The register and the index of an element that is a factor.
fn indexed(i: *const Inst, y: One) Error!?u32 {
    switch (y.e) {
        1 => {
            if (y.num > 15) return i.a.fail("an element of 16 bits must be in v0 to v15", .{});
            return (y.num << 16) | ((y.index & 1) << 20) | (((y.index >> 1) & 1) << 21) | ((y.index >> 2) << 11);
        },
        2 => return (y.num << 16) | ((y.index & 1) << 21) | ((y.index >> 1) << 11),
        3 => return (y.num << 16) | (y.index << 11),
        else => return null,
    }
}
/// Size and index in the five bits of the copies.
fn place(y: One) u32 {
    return (@as(u32, 1) << y.e) | (y.index << (y.e + 1));
}

fn duplicate(i: *const Inst) ?u32 {
    if (i.n != 2) return null;
    if (single(i, 1)) |y| {
        if (vector(i, 0)) |d| {
            if ((d.e != y.e) or (d.e == 3 and !d.q)) return null;
            return 0x0e00_0400 | quad(d.q) | (place(y) << 16) | regs(d.num, y.num, 0);
        }
        const d = scalarOf(i, 0, y.e) orelse return null;
        return 0x5e00_0400 | (place(y) << 16) | regs(d, y.num, 0);
    }
    const d = vector(i, 0) orelse return null;
    if (d.e > 3 or (d.e == 3 and !d.q)) return null;
    const x = general(i, 1, d.e == 3) orelse return null;
    return 0x0e00_0c00 | quad(d.q) | ((@as(u32, 1) << d.e) << 16) | regs(d.num, x, 0);
}
fn insert(i: *const Inst) Error!?u32 {
    if (i.n != 2) return null;
    const d = single(i, 0) orelse return null;
    if (single(i, 1)) |y| {
        if (y.e != d.e) return null;
        return 0x6e00_0400 | (place(d) << 16) | ((y.index << y.e) << 11) | regs(d.num, y.num, 0);
    }
    const x = general(i, 1, d.e == 3) orelse return null;
    return 0x4e00_1c00 | (place(d) << 16) | regs(d.num, x, 0);
}

fn eight(v: u32) u32 {
    return ((v >> 5) << 16) | ((v & 31) << 5);
}
/// movi, mvni, orr and bic with a number
fn modified(i: *const Inst, r: *const Row) Error!?u32 {
    if (i.n < 2 or i.n > 3) return null;
    if (i.ops[1].kind != .imm and i.ops[1].kind != .word) return null;
    const movi = r[1] == .movi;
    const logic = r[1] == .logic_imm;
    const v = vector(i, 0) orelse {
        // movi d0, #...
        const d = scalarOf(i, 0, 3) orelse return null;
        if (!movi or i.n != 2) return null;
        return 0x2f00_e400 | try spread(i) | d;
    };
    const b = r[2] | quad(v.q) | v.num;
    var by: u32 = 0;
    var ones = false;
    if (i.n == 3) {
        const o = &i.ops[2];
        if (o.kind != .shift or (o.op != 0 and o.op != 4)) return null;
        by = o.amount.?;
        ones = o.op == 4;
        if (by % 8 != 0) return i.bad();
    }
    switch (v.e) {
        0 => {
            if (!movi or by != 0 or ones) return null;
            return b | 0xe000 | eight(try byte(i));
        },
        1 => {
            if (by > 8 or ones) return i.bad();
            return b | 0x8000 | ((by / 8) << 13) | eight(try i.num(1, 0, 255));
        },
        2 => {
            if (ones) {
                if (logic or (by != 8 and by != 16)) return i.bad();
                return b | 0xc000 | ((by / 16) << 12) | eight(try i.num(1, 0, 255));
            }
            if (by > 24) return i.bad();
            return b | ((by / 8) << 13) | eight(try i.num(1, 0, 255));
        },
        3 => {
            if (!movi or !v.q or i.n != 2) return null;
            return 0x6f00_e400 | try spread(i) | v.num;
        },
        else => return null,
    }
}
fn byte(i: *const Inst) Error!u32 {
    return try i.num(1, -128, 255) & 0xff;
}
/// 64 bits of which each byte is 00 or ff.
fn spread(i: *const Inst) Error!u32 {
    const v: u64 = @bitCast(try i.constant(1));
    var x: u32 = 0;
    for (0..8) |k| {
        const c = (v >> @intCast(k * 8)) & 0xff;
        if (c == 0xff) x |= @as(u32, 1) << @intCast(k) else if (c != 0) return i.a.fail("movi needs bytes that are 0 or 0xff here", .{});
    }
    return eight(x);
}

fn moveFloat(i: *const Inst) Error!?u32 {
    if (i.n != 2) return null;
    // The upper half of a register.
    if (single(i, 1)) |y| {
        const d = general(i, 0, true) orelse return null;
        return if (y.e == 3 and y.index == 1) 0x9eae_0000 | regs(d, y.num, 0) else null;
    }
    if (single(i, 0)) |d| {
        const x = general(i, 1, true) orelse return null;
        return if (d.e == 3 and d.index == 1) 0x9eaf_0000 | regs(d.num, x, 0) else null;
    }
    const d = vector(i, 0) orelse return null;
    if (i.ops[1].kind != .imm and i.ops[1].kind != .float) return null;
    const f = arm64.floatImm(try arm64.floatAt(i, 1)) orelse return i.a.fail("fmov cannot hold this number", .{});
    const b: u32 = switch (d.e) {
        1 => 0x0f00_fc00,
        2 => 0x0f00_f400,
        3 => if (d.q) 0x2f00_f400 else return null,
        else => return null,
    };
    return b | quad(d.q) | eight(f) | d.num;
}

fn structure(i: *const Inst, r: *const Row) Error!?u32 {
    if (i.n < 2 or i.n > 3) return null;
    const o = &i.ops[0];
    const a = &i.ops[1];
    const count: u32 = r[3];
    if (o.kind != .list or a.kind != .mem or a.pre or a.offset != .none) return null;
    const arr = if (o.arr == .none) i.arr else o.arr;
    if (arr == .none) return null;
    const e = arm64.elementOf(arr);
    if (e > 3) return null;
    const element = o.index != arm64.no_index;
    if ((r[1] == .one) != element) return null;
    var w = r[2];
    var bytes: u32 = undefined;
    switch (r[1]) {
        .many => {
            if (count == 1) {
                // ld1 with one to four registers
                w |= ([_]u32{ 0x7000, 0xa000, 0x6000, 0x2000 })[o.count - 1];
            } else if (o.count != count or arr == .d1) return null;
            switch (arr) {
                .b, .h, .s, .d, .b4, .h2 => return null,
                else => {},
            }
            w |= quad(arm64.whole(arr)) | (@as(u32, e) << 10);
            bytes = @as(u32, o.count) * @as(u32, if (arm64.whole(arr)) 16 else 8);
        },
        .all => {
            if (o.count != count) return null;
            switch (arr) {
                .b, .h, .s, .d, .b4, .h2 => return null,
                else => {},
            }
            w |= quad(arm64.whole(arr)) | (@as(u32, e) << 10);
            bytes = count << e;
        },
        else => {
            if (o.count != count or @as(u32, o.index) << e > 15) return null;
            const x: u32 = o.index;
            // Q, S and size hold the index, as many bits as the size leaves.
            w |= switch (e) {
                0 => ((x >> 3) << 30) | (((x >> 2) & 1) << 12) | ((x & 3) << 10),
                1 => 0x4000 | ((x >> 2) << 30) | (((x >> 1) & 1) << 12) | ((x & 1) << 11),
                2 => 0x8000 | ((x >> 1) << 30) | ((x & 1) << 12),
                else => 0x8400 | (x << 30),
            };
            bytes = count << e;
        },
    }
    w |= o.num | (@as(u32, a.num) << 5);
    if (i.n == 2) return w;
    w |= 0x80_0000;
    if (general(i, 2, true)) |x| return if (x == 31) null else w | (x << 16);
    if (try i.constant(2) != bytes) return i.a.fail("the address can only move by {d} here", .{bytes});
    return w | 0x1f_0000;
}
