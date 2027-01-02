//! The instructions of x86 that x86.sig can encode: for each name the forms it has.
//!
//! Made by tools/gen_x86_table.py from the encoding table of Zig (MIT, src/codegen/x86_64/encodings.zon) and
//! from the forms that table lacks. Change the script, not this file.

/// Which operand goes where: r ModRM.reg, m ModRM.rm, v VEX.vvvv, o the low bits of the opcode, i an
/// immediate, z nowhere, d a jump distance, f and t an absolute address, 1 and c a shift by 1 and by cl.
/// A second r is in the upper half of a last byte.
pub const En = enum(u8) { d, fd, i, ia, ii, m, m1, mc, mi, mii, mr, mrc, mri, mrv, mvr, o, oi, oz, r, rm, rm0, rmi, rmii, rmv, rvm, rvmi, rvmr, rvrm, td, vm, vmi, z, zi, zo };
pub const Kind = enum(u8) {
    none, al, ax, cl, cr, cs, dr, ds, dx, eax, es, fs, gs, imm16, imm32, imm32s, imm64, imm8, imm8s,
    k, k_m16, k_m32, k_m64, k_m8, m, m128, m16, m256, m32, m64, m8, m80, mm, mm_m64, moffs, msib, r16,
    r32, r32_m16, r32_m8, r64, r64_m16, r8, rax, rel8, rm16, rm32, rm64, rm8, sreg, ss, st, st0, tmm,
    unity, vx32, vx64, vy32, vy64, xmm, xmm0, xmm_m128, xmm_m16, xmm_m32, xmm_m64, xmm_m8, ymm,
    ymm_m256,
};
pub const Mode = enum(u8) { none, short, long, wait, vex_128_w0, vex_128_w1, vex_128_wig, vex_256_w0, vex_256_w1, vex_256_wig, vex_lig_w0, vex_lig_w1, vex_lig_wig, vex_lz_w0, vex_lz_w1, vex_lz_wig, xop_128_w0, xop_128_w1, xop_256_w0, xop_256_w1, now };
pub const Only = enum(u8) { any, code32, code64 };
pub const Row = struct {
    en: En,
    ops: [4]Kind,
    len: u8,
    opc: [5]u8,
    ext: u8,
    mode: Mode,
    only: Only,

    pub fn count(r: *const Row) usize {
        for (r.ops, 0..) |o, i| if (o == .none) return i;
        return 4;
    }
};
pub const Name = struct { name: []const u8, first: u16, count: u16 };


/// Sorted by name.
pub const names = [_]Name{
    .{ .name = "aaa", .first = 0, .count = 1 },
    .{ .name = "aad", .first = 1, .count = 2 },
    .{ .name = "aam", .first = 3, .count = 2 },
    .{ .name = "aas", .first = 5, .count = 1 },
    .{ .name = "adc", .first = 6, .count = 19 },
    .{ .name = "adcx", .first = 25, .count = 2 },
    .{ .name = "add", .first = 27, .count = 19 },
    .{ .name = "addpd", .first = 46, .count = 1 },
    .{ .name = "addps", .first = 47, .count = 1 },
    .{ .name = "addsd", .first = 48, .count = 1 },
    .{ .name = "addss", .first = 49, .count = 1 },
    .{ .name = "addsubpd", .first = 50, .count = 1 },
    .{ .name = "addsubps", .first = 51, .count = 1 },
    .{ .name = "adox", .first = 52, .count = 2 },
    .{ .name = "aesdec", .first = 54, .count = 1 },
    .{ .name = "aesdec128kl", .first = 55, .count = 1 },
    .{ .name = "aesdec256kl", .first = 56, .count = 1 },
    .{ .name = "aesdeclast", .first = 57, .count = 1 },
    .{ .name = "aesdecwide128kl", .first = 58, .count = 1 },
    .{ .name = "aesdecwide256kl", .first = 59, .count = 1 },
    .{ .name = "aesenc", .first = 60, .count = 1 },
    .{ .name = "aesenc128kl", .first = 61, .count = 1 },
    .{ .name = "aesenc256kl", .first = 62, .count = 1 },
    .{ .name = "aesenclast", .first = 63, .count = 1 },
    .{ .name = "aesencwide128kl", .first = 64, .count = 1 },
    .{ .name = "aesencwide256kl", .first = 65, .count = 1 },
    .{ .name = "aesimc", .first = 66, .count = 1 },
    .{ .name = "aeskeygenassist", .first = 67, .count = 1 },
    .{ .name = "and", .first = 68, .count = 19 },
    .{ .name = "andn", .first = 87, .count = 2 },
    .{ .name = "andnpd", .first = 89, .count = 1 },
    .{ .name = "andnps", .first = 90, .count = 1 },
    .{ .name = "andpd", .first = 91, .count = 1 },
    .{ .name = "andps", .first = 92, .count = 1 },
    .{ .name = "arpl", .first = 93, .count = 1 },
    .{ .name = "bextr", .first = 94, .count = 4 },
    .{ .name = "blcfill", .first = 98, .count = 2 },
    .{ .name = "blci", .first = 100, .count = 2 },
    .{ .name = "blcic", .first = 102, .count = 2 },
    .{ .name = "blcmsk", .first = 104, .count = 2 },
    .{ .name = "blcs", .first = 106, .count = 2 },
    .{ .name = "blendpd", .first = 108, .count = 1 },
    .{ .name = "blendps", .first = 109, .count = 1 },
    .{ .name = "blendvpd", .first = 110, .count = 2 },
    .{ .name = "blendvps", .first = 112, .count = 2 },
    .{ .name = "blsfill", .first = 114, .count = 2 },
    .{ .name = "blsi", .first = 116, .count = 2 },
    .{ .name = "blsic", .first = 118, .count = 2 },
    .{ .name = "blsmsk", .first = 120, .count = 2 },
    .{ .name = "blsr", .first = 122, .count = 2 },
    .{ .name = "bound", .first = 124, .count = 2 },
    .{ .name = "bsf", .first = 126, .count = 3 },
    .{ .name = "bsr", .first = 129, .count = 3 },
    .{ .name = "bswap", .first = 132, .count = 2 },
    .{ .name = "bt", .first = 134, .count = 6 },
    .{ .name = "btc", .first = 140, .count = 6 },
    .{ .name = "btr", .first = 146, .count = 6 },
    .{ .name = "bts", .first = 152, .count = 6 },
    .{ .name = "bzhi", .first = 158, .count = 2 },
    .{ .name = "call", .first = 160, .count = 3 },
    .{ .name = "cbw", .first = 163, .count = 1 },
    .{ .name = "cdq", .first = 164, .count = 1 },
    .{ .name = "cdqe", .first = 165, .count = 1 },
    .{ .name = "clac", .first = 166, .count = 1 },
    .{ .name = "clc", .first = 167, .count = 1 },
    .{ .name = "cld", .first = 168, .count = 1 },
    .{ .name = "cldemote", .first = 169, .count = 1 },
    .{ .name = "clflush", .first = 170, .count = 1 },
    .{ .name = "clflushopt", .first = 171, .count = 1 },
    .{ .name = "clgi", .first = 172, .count = 1 },
    .{ .name = "cli", .first = 173, .count = 1 },
    .{ .name = "clrssbsy", .first = 174, .count = 1 },
    .{ .name = "clts", .first = 175, .count = 1 },
    .{ .name = "clui", .first = 176, .count = 1 },
    .{ .name = "clwb", .first = 177, .count = 1 },
    .{ .name = "clzero", .first = 178, .count = 1 },
    .{ .name = "cmc", .first = 179, .count = 1 },
    .{ .name = "cmova", .first = 180, .count = 3 },
    .{ .name = "cmovae", .first = 183, .count = 3 },
    .{ .name = "cmovb", .first = 186, .count = 3 },
    .{ .name = "cmovbe", .first = 189, .count = 3 },
    .{ .name = "cmovc", .first = 192, .count = 3 },
    .{ .name = "cmove", .first = 195, .count = 3 },
    .{ .name = "cmovg", .first = 198, .count = 3 },
    .{ .name = "cmovge", .first = 201, .count = 3 },
    .{ .name = "cmovl", .first = 204, .count = 3 },
    .{ .name = "cmovle", .first = 207, .count = 3 },
    .{ .name = "cmovna", .first = 210, .count = 3 },
    .{ .name = "cmovnae", .first = 213, .count = 3 },
    .{ .name = "cmovnb", .first = 216, .count = 3 },
    .{ .name = "cmovnbe", .first = 219, .count = 3 },
    .{ .name = "cmovnc", .first = 222, .count = 3 },
    .{ .name = "cmovne", .first = 225, .count = 3 },
    .{ .name = "cmovng", .first = 228, .count = 3 },
    .{ .name = "cmovnge", .first = 231, .count = 3 },
    .{ .name = "cmovnl", .first = 234, .count = 3 },
    .{ .name = "cmovnle", .first = 237, .count = 3 },
    .{ .name = "cmovno", .first = 240, .count = 3 },
    .{ .name = "cmovnp", .first = 243, .count = 3 },
    .{ .name = "cmovns", .first = 246, .count = 3 },
    .{ .name = "cmovnz", .first = 249, .count = 3 },
    .{ .name = "cmovo", .first = 252, .count = 3 },
    .{ .name = "cmovp", .first = 255, .count = 3 },
    .{ .name = "cmovpe", .first = 258, .count = 3 },
    .{ .name = "cmovpo", .first = 261, .count = 3 },
    .{ .name = "cmovs", .first = 264, .count = 3 },
    .{ .name = "cmovz", .first = 267, .count = 3 },
    .{ .name = "cmp", .first = 270, .count = 19 },
    .{ .name = "cmpaexadd", .first = 289, .count = 2 },
    .{ .name = "cmpaxadd", .first = 291, .count = 2 },
    .{ .name = "cmpbexadd", .first = 293, .count = 2 },
    .{ .name = "cmpbxadd", .first = 295, .count = 2 },
    .{ .name = "cmpexadd", .first = 297, .count = 2 },
    .{ .name = "cmpgexadd", .first = 299, .count = 2 },
    .{ .name = "cmpgxadd", .first = 301, .count = 2 },
    .{ .name = "cmplexadd", .first = 303, .count = 2 },
    .{ .name = "cmplxadd", .first = 305, .count = 2 },
    .{ .name = "cmpnbexadd", .first = 307, .count = 2 },
    .{ .name = "cmpnbxadd", .first = 309, .count = 2 },
    .{ .name = "cmpnexadd", .first = 311, .count = 2 },
    .{ .name = "cmpnlexadd", .first = 313, .count = 2 },
    .{ .name = "cmpnlxadd", .first = 315, .count = 2 },
    .{ .name = "cmpnoxadd", .first = 317, .count = 2 },
    .{ .name = "cmpnpxadd", .first = 319, .count = 2 },
    .{ .name = "cmpnsxadd", .first = 321, .count = 2 },
    .{ .name = "cmpnzxadd", .first = 323, .count = 2 },
    .{ .name = "cmpoxadd", .first = 325, .count = 2 },
    .{ .name = "cmppd", .first = 327, .count = 1 },
    .{ .name = "cmpps", .first = 328, .count = 1 },
    .{ .name = "cmppxadd", .first = 329, .count = 2 },
    .{ .name = "cmpsb", .first = 331, .count = 1 },
    .{ .name = "cmpsd", .first = 332, .count = 2 },
    .{ .name = "cmpsq", .first = 334, .count = 1 },
    .{ .name = "cmpss", .first = 335, .count = 1 },
    .{ .name = "cmpsw", .first = 336, .count = 1 },
    .{ .name = "cmpsxadd", .first = 337, .count = 2 },
    .{ .name = "cmpxchg", .first = 339, .count = 4 },
    .{ .name = "cmpxchg16b", .first = 343, .count = 1 },
    .{ .name = "cmpxchg8b", .first = 344, .count = 1 },
    .{ .name = "cmpzxadd", .first = 345, .count = 2 },
    .{ .name = "comisd", .first = 347, .count = 1 },
    .{ .name = "comiss", .first = 348, .count = 1 },
    .{ .name = "cpuid", .first = 349, .count = 1 },
    .{ .name = "cqo", .first = 350, .count = 1 },
    .{ .name = "crc32", .first = 351, .count = 5 },
    .{ .name = "cvtdq2pd", .first = 356, .count = 1 },
    .{ .name = "cvtdq2ps", .first = 357, .count = 1 },
    .{ .name = "cvtpd2dq", .first = 358, .count = 1 },
    .{ .name = "cvtpd2pi", .first = 359, .count = 1 },
    .{ .name = "cvtpd2ps", .first = 360, .count = 1 },
    .{ .name = "cvtpi2pd", .first = 361, .count = 1 },
    .{ .name = "cvtpi2ps", .first = 362, .count = 1 },
    .{ .name = "cvtps2dq", .first = 363, .count = 1 },
    .{ .name = "cvtps2pd", .first = 364, .count = 1 },
    .{ .name = "cvtps2pi", .first = 365, .count = 1 },
    .{ .name = "cvtsd2si", .first = 366, .count = 2 },
    .{ .name = "cvtsd2ss", .first = 368, .count = 1 },
    .{ .name = "cvtsi2sd", .first = 369, .count = 2 },
    .{ .name = "cvtsi2ss", .first = 371, .count = 2 },
    .{ .name = "cvtss2sd", .first = 373, .count = 1 },
    .{ .name = "cvtss2si", .first = 374, .count = 2 },
    .{ .name = "cvttpd2dq", .first = 376, .count = 1 },
    .{ .name = "cvttpd2pi", .first = 377, .count = 1 },
    .{ .name = "cvttps2dq", .first = 378, .count = 1 },
    .{ .name = "cvttps2pi", .first = 379, .count = 1 },
    .{ .name = "cvttsd2si", .first = 380, .count = 2 },
    .{ .name = "cvttss2si", .first = 382, .count = 2 },
    .{ .name = "cwd", .first = 384, .count = 1 },
    .{ .name = "cwde", .first = 385, .count = 1 },
    .{ .name = "daa", .first = 386, .count = 1 },
    .{ .name = "das", .first = 387, .count = 1 },
    .{ .name = "dec", .first = 388, .count = 6 },
    .{ .name = "div", .first = 394, .count = 4 },
    .{ .name = "divpd", .first = 398, .count = 1 },
    .{ .name = "divps", .first = 399, .count = 1 },
    .{ .name = "divsd", .first = 400, .count = 1 },
    .{ .name = "divss", .first = 401, .count = 1 },
    .{ .name = "dppd", .first = 402, .count = 1 },
    .{ .name = "dpps", .first = 403, .count = 1 },
    .{ .name = "emms", .first = 404, .count = 1 },
    .{ .name = "encls", .first = 405, .count = 1 },
    .{ .name = "enclu", .first = 406, .count = 1 },
    .{ .name = "enclv", .first = 407, .count = 1 },
    .{ .name = "encodekey128", .first = 408, .count = 1 },
    .{ .name = "encodekey256", .first = 409, .count = 1 },
    .{ .name = "endbr32", .first = 410, .count = 1 },
    .{ .name = "endbr64", .first = 411, .count = 1 },
    .{ .name = "enqcmd", .first = 412, .count = 2 },
    .{ .name = "enqcmds", .first = 414, .count = 2 },
    .{ .name = "enter", .first = 416, .count = 1 },
    .{ .name = "erets", .first = 417, .count = 1 },
    .{ .name = "eretu", .first = 418, .count = 1 },
    .{ .name = "extractps", .first = 419, .count = 1 },
    .{ .name = "extrq", .first = 420, .count = 2 },
    .{ .name = "f2xm1", .first = 422, .count = 1 },
    .{ .name = "fabs", .first = 423, .count = 1 },
    .{ .name = "fadd", .first = 424, .count = 4 },
    .{ .name = "faddp", .first = 428, .count = 2 },
    .{ .name = "fbld", .first = 430, .count = 1 },
    .{ .name = "fbstp", .first = 431, .count = 1 },
    .{ .name = "fchs", .first = 432, .count = 1 },
    .{ .name = "fclex", .first = 433, .count = 1 },
    .{ .name = "fcmovb", .first = 434, .count = 1 },
    .{ .name = "fcmovbe", .first = 435, .count = 1 },
    .{ .name = "fcmove", .first = 436, .count = 1 },
    .{ .name = "fcmovnb", .first = 437, .count = 1 },
    .{ .name = "fcmovnbe", .first = 438, .count = 1 },
    .{ .name = "fcmovne", .first = 439, .count = 1 },
    .{ .name = "fcmovnu", .first = 440, .count = 1 },
    .{ .name = "fcmovu", .first = 441, .count = 1 },
    .{ .name = "fcom", .first = 442, .count = 4 },
    .{ .name = "fcomi", .first = 446, .count = 3 },
    .{ .name = "fcomip", .first = 449, .count = 3 },
    .{ .name = "fcomp", .first = 452, .count = 4 },
    .{ .name = "fcompp", .first = 456, .count = 1 },
    .{ .name = "fcos", .first = 457, .count = 1 },
    .{ .name = "fdecstp", .first = 458, .count = 1 },
    .{ .name = "fdiv", .first = 459, .count = 4 },
    .{ .name = "fdivp", .first = 463, .count = 2 },
    .{ .name = "fdivr", .first = 465, .count = 4 },
    .{ .name = "fdivrp", .first = 469, .count = 2 },
    .{ .name = "femms", .first = 471, .count = 1 },
    .{ .name = "ffree", .first = 472, .count = 1 },
    .{ .name = "ffreep", .first = 473, .count = 1 },
    .{ .name = "fiadd", .first = 474, .count = 2 },
    .{ .name = "ficom", .first = 476, .count = 2 },
    .{ .name = "ficomp", .first = 478, .count = 2 },
    .{ .name = "fidiv", .first = 480, .count = 2 },
    .{ .name = "fidivr", .first = 482, .count = 2 },
    .{ .name = "fild", .first = 484, .count = 3 },
    .{ .name = "fimul", .first = 487, .count = 2 },
    .{ .name = "fincstp", .first = 489, .count = 1 },
    .{ .name = "finit", .first = 490, .count = 1 },
    .{ .name = "fist", .first = 491, .count = 2 },
    .{ .name = "fistp", .first = 493, .count = 3 },
    .{ .name = "fisttp", .first = 496, .count = 3 },
    .{ .name = "fisub", .first = 499, .count = 2 },
    .{ .name = "fisubr", .first = 501, .count = 2 },
    .{ .name = "fld", .first = 503, .count = 4 },
    .{ .name = "fld1", .first = 507, .count = 1 },
    .{ .name = "fldcw", .first = 508, .count = 1 },
    .{ .name = "fldenv", .first = 509, .count = 1 },
    .{ .name = "fldl2e", .first = 510, .count = 1 },
    .{ .name = "fldl2t", .first = 511, .count = 1 },
    .{ .name = "fldlg2", .first = 512, .count = 1 },
    .{ .name = "fldln2", .first = 513, .count = 1 },
    .{ .name = "fldpi", .first = 514, .count = 1 },
    .{ .name = "fldz", .first = 515, .count = 1 },
    .{ .name = "fmul", .first = 516, .count = 4 },
    .{ .name = "fmulp", .first = 520, .count = 2 },
    .{ .name = "fnclex", .first = 522, .count = 1 },
    .{ .name = "fninit", .first = 523, .count = 1 },
    .{ .name = "fnop", .first = 524, .count = 1 },
    .{ .name = "fnsave", .first = 525, .count = 1 },
    .{ .name = "fnstcw", .first = 526, .count = 1 },
    .{ .name = "fnstenv", .first = 527, .count = 1 },
    .{ .name = "fnstsw", .first = 528, .count = 2 },
    .{ .name = "fpatan", .first = 530, .count = 1 },
    .{ .name = "fprem", .first = 531, .count = 1 },
    .{ .name = "fprem1", .first = 532, .count = 1 },
    .{ .name = "fptan", .first = 533, .count = 1 },
    .{ .name = "frndint", .first = 534, .count = 1 },
    .{ .name = "frstor", .first = 535, .count = 1 },
    .{ .name = "fsave", .first = 536, .count = 1 },
    .{ .name = "fscale", .first = 537, .count = 1 },
    .{ .name = "fsin", .first = 538, .count = 1 },
    .{ .name = "fsincos", .first = 539, .count = 1 },
    .{ .name = "fsqrt", .first = 540, .count = 1 },
    .{ .name = "fst", .first = 541, .count = 3 },
    .{ .name = "fstcw", .first = 544, .count = 1 },
    .{ .name = "fstenv", .first = 545, .count = 1 },
    .{ .name = "fstp", .first = 546, .count = 4 },
    .{ .name = "fstsw", .first = 550, .count = 2 },
    .{ .name = "fsub", .first = 552, .count = 4 },
    .{ .name = "fsubp", .first = 556, .count = 2 },
    .{ .name = "fsubr", .first = 558, .count = 4 },
    .{ .name = "fsubrp", .first = 562, .count = 2 },
    .{ .name = "ftst", .first = 564, .count = 1 },
    .{ .name = "fucom", .first = 565, .count = 2 },
    .{ .name = "fucomi", .first = 567, .count = 3 },
    .{ .name = "fucomip", .first = 570, .count = 3 },
    .{ .name = "fucomp", .first = 573, .count = 2 },
    .{ .name = "fucompp", .first = 575, .count = 1 },
    .{ .name = "fwait", .first = 576, .count = 1 },
    .{ .name = "fxam", .first = 577, .count = 1 },
    .{ .name = "fxch", .first = 578, .count = 2 },
    .{ .name = "fxrstor", .first = 580, .count = 1 },
    .{ .name = "fxrstor64", .first = 581, .count = 1 },
    .{ .name = "fxsave", .first = 582, .count = 1 },
    .{ .name = "fxsave64", .first = 583, .count = 1 },
    .{ .name = "fxtract", .first = 584, .count = 1 },
    .{ .name = "fyl2x", .first = 585, .count = 1 },
    .{ .name = "fyl2xp1", .first = 586, .count = 1 },
    .{ .name = "getsec", .first = 587, .count = 1 },
    .{ .name = "gf2p8affineinvqb", .first = 588, .count = 1 },
    .{ .name = "gf2p8affineqb", .first = 589, .count = 1 },
    .{ .name = "gf2p8mulb", .first = 590, .count = 1 },
    .{ .name = "haddpd", .first = 591, .count = 1 },
    .{ .name = "haddps", .first = 592, .count = 1 },
    .{ .name = "hlt", .first = 593, .count = 1 },
    .{ .name = "hreset", .first = 594, .count = 2 },
    .{ .name = "hsubpd", .first = 596, .count = 1 },
    .{ .name = "hsubps", .first = 597, .count = 1 },
    .{ .name = "idiv", .first = 598, .count = 4 },
    .{ .name = "imul", .first = 602, .count = 13 },
    .{ .name = "in", .first = 615, .count = 6 },
    .{ .name = "inc", .first = 621, .count = 6 },
    .{ .name = "incsspd", .first = 627, .count = 1 },
    .{ .name = "incsspq", .first = 628, .count = 1 },
    .{ .name = "insb", .first = 629, .count = 1 },
    .{ .name = "insd", .first = 630, .count = 1 },
    .{ .name = "insertps", .first = 631, .count = 1 },
    .{ .name = "insertq", .first = 632, .count = 2 },
    .{ .name = "insw", .first = 634, .count = 1 },
    .{ .name = "int", .first = 635, .count = 1 },
    .{ .name = "int1", .first = 636, .count = 1 },
    .{ .name = "int3", .first = 637, .count = 1 },
    .{ .name = "into", .first = 638, .count = 1 },
    .{ .name = "invd", .first = 639, .count = 1 },
    .{ .name = "invept", .first = 640, .count = 2 },
    .{ .name = "invlpg", .first = 642, .count = 1 },
    .{ .name = "invlpga", .first = 643, .count = 1 },
    .{ .name = "invlpgb", .first = 644, .count = 1 },
    .{ .name = "invpcid", .first = 645, .count = 2 },
    .{ .name = "invvpid", .first = 647, .count = 2 },
    .{ .name = "iret", .first = 649, .count = 1 },
    .{ .name = "iretd", .first = 650, .count = 1 },
    .{ .name = "iretl", .first = 651, .count = 1 },
    .{ .name = "iretq", .first = 652, .count = 1 },
    .{ .name = "iretw", .first = 653, .count = 1 },
    .{ .name = "jcxz", .first = 654, .count = 1 },
    .{ .name = "jecxz", .first = 655, .count = 1 },
    .{ .name = "jmp", .first = 656, .count = 3 },
    .{ .name = "jrcxz", .first = 659, .count = 1 },
    .{ .name = "kaddb", .first = 660, .count = 1 },
    .{ .name = "kaddd", .first = 661, .count = 1 },
    .{ .name = "kaddq", .first = 662, .count = 1 },
    .{ .name = "kaddw", .first = 663, .count = 1 },
    .{ .name = "kandb", .first = 664, .count = 1 },
    .{ .name = "kandd", .first = 665, .count = 1 },
    .{ .name = "kandnb", .first = 666, .count = 1 },
    .{ .name = "kandnd", .first = 667, .count = 1 },
    .{ .name = "kandnq", .first = 668, .count = 1 },
    .{ .name = "kandnw", .first = 669, .count = 1 },
    .{ .name = "kandq", .first = 670, .count = 1 },
    .{ .name = "kandw", .first = 671, .count = 1 },
    .{ .name = "kmovb", .first = 672, .count = 4 },
    .{ .name = "kmovd", .first = 676, .count = 4 },
    .{ .name = "kmovq", .first = 680, .count = 4 },
    .{ .name = "kmovw", .first = 684, .count = 4 },
    .{ .name = "knotb", .first = 688, .count = 1 },
    .{ .name = "knotd", .first = 689, .count = 1 },
    .{ .name = "knotq", .first = 690, .count = 1 },
    .{ .name = "knotw", .first = 691, .count = 1 },
    .{ .name = "korb", .first = 692, .count = 1 },
    .{ .name = "kord", .first = 693, .count = 1 },
    .{ .name = "korq", .first = 694, .count = 1 },
    .{ .name = "kortestb", .first = 695, .count = 1 },
    .{ .name = "kortestd", .first = 696, .count = 1 },
    .{ .name = "kortestq", .first = 697, .count = 1 },
    .{ .name = "kortestw", .first = 698, .count = 1 },
    .{ .name = "korw", .first = 699, .count = 1 },
    .{ .name = "kshiftlb", .first = 700, .count = 1 },
    .{ .name = "kshiftld", .first = 701, .count = 1 },
    .{ .name = "kshiftlq", .first = 702, .count = 1 },
    .{ .name = "kshiftlw", .first = 703, .count = 1 },
    .{ .name = "kshiftrb", .first = 704, .count = 1 },
    .{ .name = "kshiftrd", .first = 705, .count = 1 },
    .{ .name = "kshiftrq", .first = 706, .count = 1 },
    .{ .name = "kshiftrw", .first = 707, .count = 1 },
    .{ .name = "ktestb", .first = 708, .count = 1 },
    .{ .name = "ktestd", .first = 709, .count = 1 },
    .{ .name = "ktestq", .first = 710, .count = 1 },
    .{ .name = "ktestw", .first = 711, .count = 1 },
    .{ .name = "kunpckbw", .first = 712, .count = 1 },
    .{ .name = "kunpckdq", .first = 713, .count = 1 },
    .{ .name = "kunpckwd", .first = 714, .count = 1 },
    .{ .name = "kxnorb", .first = 715, .count = 1 },
    .{ .name = "kxnord", .first = 716, .count = 1 },
    .{ .name = "kxnorq", .first = 717, .count = 1 },
    .{ .name = "kxnorw", .first = 718, .count = 1 },
    .{ .name = "kxorb", .first = 719, .count = 1 },
    .{ .name = "kxord", .first = 720, .count = 1 },
    .{ .name = "kxorq", .first = 721, .count = 1 },
    .{ .name = "kxorw", .first = 722, .count = 1 },
    .{ .name = "lahf", .first = 723, .count = 1 },
    .{ .name = "lar", .first = 724, .count = 2 },
    .{ .name = "lcall", .first = 726, .count = 1 },
    .{ .name = "lcallq", .first = 727, .count = 1 },
    .{ .name = "lddqu", .first = 728, .count = 1 },
    .{ .name = "ldmxcsr", .first = 729, .count = 1 },
    .{ .name = "lds", .first = 730, .count = 1 },
    .{ .name = "ldtilecfg", .first = 731, .count = 1 },
    .{ .name = "lea", .first = 732, .count = 3 },
    .{ .name = "leave", .first = 735, .count = 1 },
    .{ .name = "les", .first = 736, .count = 1 },
    .{ .name = "lfence", .first = 737, .count = 1 },
    .{ .name = "lfs", .first = 738, .count = 3 },
    .{ .name = "lgdt", .first = 741, .count = 1 },
    .{ .name = "lgs", .first = 742, .count = 3 },
    .{ .name = "lidt", .first = 745, .count = 1 },
    .{ .name = "ljmp", .first = 746, .count = 1 },
    .{ .name = "ljmpq", .first = 747, .count = 1 },
    .{ .name = "lldt", .first = 748, .count = 1 },
    .{ .name = "llwpcb", .first = 749, .count = 2 },
    .{ .name = "lmsw", .first = 751, .count = 1 },
    .{ .name = "loadiwkey", .first = 752, .count = 2 },
    .{ .name = "lodsb", .first = 754, .count = 1 },
    .{ .name = "lodsd", .first = 755, .count = 1 },
    .{ .name = "lodsq", .first = 756, .count = 1 },
    .{ .name = "lodsw", .first = 757, .count = 1 },
    .{ .name = "loop", .first = 758, .count = 1 },
    .{ .name = "loope", .first = 759, .count = 1 },
    .{ .name = "loopne", .first = 760, .count = 1 },
    .{ .name = "lret", .first = 761, .count = 2 },
    .{ .name = "lretq", .first = 763, .count = 1 },
    .{ .name = "lretw", .first = 764, .count = 1 },
    .{ .name = "lsl", .first = 765, .count = 3 },
    .{ .name = "lss", .first = 768, .count = 3 },
    .{ .name = "ltr", .first = 771, .count = 1 },
    .{ .name = "lwpins", .first = 772, .count = 2 },
    .{ .name = "lwpval", .first = 774, .count = 2 },
    .{ .name = "lzcnt", .first = 776, .count = 3 },
    .{ .name = "maskmovdqu", .first = 779, .count = 1 },
    .{ .name = "maskmovq", .first = 780, .count = 1 },
    .{ .name = "maxpd", .first = 781, .count = 1 },
    .{ .name = "maxps", .first = 782, .count = 1 },
    .{ .name = "maxsd", .first = 783, .count = 1 },
    .{ .name = "maxss", .first = 784, .count = 1 },
    .{ .name = "mfence", .first = 785, .count = 1 },
    .{ .name = "minpd", .first = 786, .count = 1 },
    .{ .name = "minps", .first = 787, .count = 1 },
    .{ .name = "minsd", .first = 788, .count = 1 },
    .{ .name = "minss", .first = 789, .count = 1 },
    .{ .name = "monitor", .first = 790, .count = 1 },
    .{ .name = "monitorx", .first = 791, .count = 1 },
    .{ .name = "mov", .first = 792, .count = 38 },
    .{ .name = "movapd", .first = 830, .count = 2 },
    .{ .name = "movaps", .first = 832, .count = 2 },
    .{ .name = "movbe", .first = 834, .count = 6 },
    .{ .name = "movd", .first = 840, .count = 8 },
    .{ .name = "movddup", .first = 848, .count = 1 },
    .{ .name = "movdir64b", .first = 849, .count = 2 },
    .{ .name = "movdiri", .first = 851, .count = 2 },
    .{ .name = "movdq2q", .first = 853, .count = 1 },
    .{ .name = "movdqa", .first = 854, .count = 2 },
    .{ .name = "movdqu", .first = 856, .count = 2 },
    .{ .name = "movhlps", .first = 858, .count = 1 },
    .{ .name = "movhpd", .first = 859, .count = 2 },
    .{ .name = "movhps", .first = 861, .count = 2 },
    .{ .name = "movlhps", .first = 863, .count = 1 },
    .{ .name = "movlpd", .first = 864, .count = 2 },
    .{ .name = "movlps", .first = 866, .count = 2 },
    .{ .name = "movmskpd", .first = 868, .count = 2 },
    .{ .name = "movmskps", .first = 870, .count = 2 },
    .{ .name = "movntdq", .first = 872, .count = 1 },
    .{ .name = "movntdqa", .first = 873, .count = 1 },
    .{ .name = "movnti", .first = 874, .count = 2 },
    .{ .name = "movntpd", .first = 876, .count = 1 },
    .{ .name = "movntps", .first = 877, .count = 1 },
    .{ .name = "movntq", .first = 878, .count = 1 },
    .{ .name = "movntsd", .first = 879, .count = 1 },
    .{ .name = "movntss", .first = 880, .count = 1 },
    .{ .name = "movq", .first = 881, .count = 8 },
    .{ .name = "movq2dq", .first = 889, .count = 1 },
    .{ .name = "movsb", .first = 890, .count = 1 },
    .{ .name = "movsd", .first = 891, .count = 3 },
    .{ .name = "movshdup", .first = 894, .count = 1 },
    .{ .name = "movsldup", .first = 895, .count = 1 },
    .{ .name = "movsq", .first = 896, .count = 1 },
    .{ .name = "movss", .first = 897, .count = 2 },
    .{ .name = "movsw", .first = 899, .count = 1 },
    .{ .name = "movsx", .first = 900, .count = 5 },
    .{ .name = "movsxd", .first = 905, .count = 2 },
    .{ .name = "movupd", .first = 907, .count = 2 },
    .{ .name = "movups", .first = 909, .count = 2 },
    .{ .name = "movzx", .first = 911, .count = 5 },
    .{ .name = "mpsadbw", .first = 916, .count = 1 },
    .{ .name = "mul", .first = 917, .count = 4 },
    .{ .name = "mulpd", .first = 921, .count = 1 },
    .{ .name = "mulps", .first = 922, .count = 1 },
    .{ .name = "mulsd", .first = 923, .count = 1 },
    .{ .name = "mulss", .first = 924, .count = 1 },
    .{ .name = "mulx", .first = 925, .count = 2 },
    .{ .name = "mwait", .first = 927, .count = 1 },
    .{ .name = "mwaitx", .first = 928, .count = 1 },
    .{ .name = "neg", .first = 929, .count = 4 },
    .{ .name = "nop", .first = 933, .count = 4 },
    .{ .name = "not", .first = 937, .count = 4 },
    .{ .name = "or", .first = 941, .count = 19 },
    .{ .name = "orpd", .first = 960, .count = 1 },
    .{ .name = "orps", .first = 961, .count = 1 },
    .{ .name = "out", .first = 962, .count = 6 },
    .{ .name = "outsb", .first = 968, .count = 1 },
    .{ .name = "outsd", .first = 969, .count = 1 },
    .{ .name = "outsw", .first = 970, .count = 1 },
    .{ .name = "pabsb", .first = 971, .count = 2 },
    .{ .name = "pabsd", .first = 973, .count = 2 },
    .{ .name = "pabsw", .first = 975, .count = 2 },
    .{ .name = "packssdw", .first = 977, .count = 2 },
    .{ .name = "packsswb", .first = 979, .count = 2 },
    .{ .name = "packusdw", .first = 981, .count = 1 },
    .{ .name = "packuswb", .first = 982, .count = 2 },
    .{ .name = "paddb", .first = 984, .count = 2 },
    .{ .name = "paddd", .first = 986, .count = 2 },
    .{ .name = "paddq", .first = 988, .count = 2 },
    .{ .name = "paddsb", .first = 990, .count = 2 },
    .{ .name = "paddsw", .first = 992, .count = 2 },
    .{ .name = "paddusb", .first = 994, .count = 2 },
    .{ .name = "paddusw", .first = 996, .count = 2 },
    .{ .name = "paddw", .first = 998, .count = 2 },
    .{ .name = "palignr", .first = 1000, .count = 2 },
    .{ .name = "pand", .first = 1002, .count = 2 },
    .{ .name = "pandn", .first = 1004, .count = 2 },
    .{ .name = "pause", .first = 1006, .count = 1 },
    .{ .name = "pavgb", .first = 1007, .count = 2 },
    .{ .name = "pavgusb", .first = 1009, .count = 1 },
    .{ .name = "pavgw", .first = 1010, .count = 2 },
    .{ .name = "pblendvb", .first = 1012, .count = 2 },
    .{ .name = "pblendw", .first = 1014, .count = 1 },
    .{ .name = "pclmulqdq", .first = 1015, .count = 1 },
    .{ .name = "pcmpeqb", .first = 1016, .count = 2 },
    .{ .name = "pcmpeqd", .first = 1018, .count = 2 },
    .{ .name = "pcmpeqq", .first = 1020, .count = 1 },
    .{ .name = "pcmpeqw", .first = 1021, .count = 2 },
    .{ .name = "pcmpestri", .first = 1023, .count = 1 },
    .{ .name = "pcmpestrm", .first = 1024, .count = 1 },
    .{ .name = "pcmpgtb", .first = 1025, .count = 2 },
    .{ .name = "pcmpgtd", .first = 1027, .count = 2 },
    .{ .name = "pcmpgtq", .first = 1029, .count = 1 },
    .{ .name = "pcmpgtw", .first = 1030, .count = 2 },
    .{ .name = "pcmpistri", .first = 1032, .count = 1 },
    .{ .name = "pcmpistrm", .first = 1033, .count = 1 },
    .{ .name = "pconfig", .first = 1034, .count = 1 },
    .{ .name = "pdep", .first = 1035, .count = 2 },
    .{ .name = "pext", .first = 1037, .count = 2 },
    .{ .name = "pextrb", .first = 1039, .count = 1 },
    .{ .name = "pextrd", .first = 1040, .count = 1 },
    .{ .name = "pextrq", .first = 1041, .count = 1 },
    .{ .name = "pextrw", .first = 1042, .count = 3 },
    .{ .name = "pf2id", .first = 1045, .count = 1 },
    .{ .name = "pf2iw", .first = 1046, .count = 1 },
    .{ .name = "pfacc", .first = 1047, .count = 1 },
    .{ .name = "pfadd", .first = 1048, .count = 1 },
    .{ .name = "pfcmpeq", .first = 1049, .count = 1 },
    .{ .name = "pfcmpge", .first = 1050, .count = 1 },
    .{ .name = "pfcmpgt", .first = 1051, .count = 1 },
    .{ .name = "pfmax", .first = 1052, .count = 1 },
    .{ .name = "pfmin", .first = 1053, .count = 1 },
    .{ .name = "pfmul", .first = 1054, .count = 1 },
    .{ .name = "pfnacc", .first = 1055, .count = 1 },
    .{ .name = "pfpnacc", .first = 1056, .count = 1 },
    .{ .name = "pfrcp", .first = 1057, .count = 1 },
    .{ .name = "pfrcpit1", .first = 1058, .count = 1 },
    .{ .name = "pfrcpit2", .first = 1059, .count = 1 },
    .{ .name = "pfrsqit1", .first = 1060, .count = 1 },
    .{ .name = "pfrsqrt", .first = 1061, .count = 1 },
    .{ .name = "pfsub", .first = 1062, .count = 1 },
    .{ .name = "pfsubr", .first = 1063, .count = 1 },
    .{ .name = "phaddd", .first = 1064, .count = 2 },
    .{ .name = "phaddsw", .first = 1066, .count = 2 },
    .{ .name = "phaddw", .first = 1068, .count = 2 },
    .{ .name = "phminposuw", .first = 1070, .count = 1 },
    .{ .name = "phsubd", .first = 1071, .count = 2 },
    .{ .name = "phsubsw", .first = 1073, .count = 2 },
    .{ .name = "phsubw", .first = 1075, .count = 2 },
    .{ .name = "pi2fd", .first = 1077, .count = 1 },
    .{ .name = "pi2fw", .first = 1078, .count = 1 },
    .{ .name = "pinsrb", .first = 1079, .count = 1 },
    .{ .name = "pinsrd", .first = 1080, .count = 1 },
    .{ .name = "pinsrq", .first = 1081, .count = 1 },
    .{ .name = "pinsrw", .first = 1082, .count = 2 },
    .{ .name = "pmaddubsw", .first = 1084, .count = 2 },
    .{ .name = "pmaddwd", .first = 1086, .count = 2 },
    .{ .name = "pmaxsb", .first = 1088, .count = 1 },
    .{ .name = "pmaxsd", .first = 1089, .count = 1 },
    .{ .name = "pmaxsw", .first = 1090, .count = 2 },
    .{ .name = "pmaxub", .first = 1092, .count = 2 },
    .{ .name = "pmaxud", .first = 1094, .count = 1 },
    .{ .name = "pmaxuw", .first = 1095, .count = 1 },
    .{ .name = "pminsb", .first = 1096, .count = 1 },
    .{ .name = "pminsd", .first = 1097, .count = 1 },
    .{ .name = "pminsw", .first = 1098, .count = 2 },
    .{ .name = "pminub", .first = 1100, .count = 2 },
    .{ .name = "pminud", .first = 1102, .count = 1 },
    .{ .name = "pminuw", .first = 1103, .count = 1 },
    .{ .name = "pmovmskb", .first = 1104, .count = 3 },
    .{ .name = "pmovsxbd", .first = 1107, .count = 1 },
    .{ .name = "pmovsxbq", .first = 1108, .count = 1 },
    .{ .name = "pmovsxbw", .first = 1109, .count = 1 },
    .{ .name = "pmovsxdq", .first = 1110, .count = 1 },
    .{ .name = "pmovsxwd", .first = 1111, .count = 1 },
    .{ .name = "pmovsxwq", .first = 1112, .count = 1 },
    .{ .name = "pmovzxbd", .first = 1113, .count = 1 },
    .{ .name = "pmovzxbq", .first = 1114, .count = 1 },
    .{ .name = "pmovzxbw", .first = 1115, .count = 1 },
    .{ .name = "pmovzxdq", .first = 1116, .count = 1 },
    .{ .name = "pmovzxwd", .first = 1117, .count = 1 },
    .{ .name = "pmovzxwq", .first = 1118, .count = 1 },
    .{ .name = "pmuldq", .first = 1119, .count = 1 },
    .{ .name = "pmulhrsw", .first = 1120, .count = 2 },
    .{ .name = "pmulhrw", .first = 1122, .count = 1 },
    .{ .name = "pmulhuw", .first = 1123, .count = 2 },
    .{ .name = "pmulhw", .first = 1125, .count = 2 },
    .{ .name = "pmulld", .first = 1127, .count = 1 },
    .{ .name = "pmullw", .first = 1128, .count = 2 },
    .{ .name = "pmuludq", .first = 1130, .count = 2 },
    .{ .name = "pop", .first = 1132, .count = 11 },
    .{ .name = "popa", .first = 1143, .count = 1 },
    .{ .name = "popad", .first = 1144, .count = 1 },
    .{ .name = "popal", .first = 1145, .count = 1 },
    .{ .name = "popcnt", .first = 1146, .count = 3 },
    .{ .name = "popf", .first = 1149, .count = 1 },
    .{ .name = "popfd", .first = 1150, .count = 1 },
    .{ .name = "popfq", .first = 1151, .count = 1 },
    .{ .name = "popfw", .first = 1152, .count = 1 },
    .{ .name = "por", .first = 1153, .count = 2 },
    .{ .name = "prefetch", .first = 1155, .count = 1 },
    .{ .name = "prefetchit0", .first = 1156, .count = 1 },
    .{ .name = "prefetchit1", .first = 1157, .count = 1 },
    .{ .name = "prefetchnta", .first = 1158, .count = 1 },
    .{ .name = "prefetcht0", .first = 1159, .count = 1 },
    .{ .name = "prefetcht1", .first = 1160, .count = 1 },
    .{ .name = "prefetcht2", .first = 1161, .count = 1 },
    .{ .name = "prefetchw", .first = 1162, .count = 1 },
    .{ .name = "prefetchwt1", .first = 1163, .count = 1 },
    .{ .name = "psadbw", .first = 1164, .count = 2 },
    .{ .name = "pshufb", .first = 1166, .count = 2 },
    .{ .name = "pshufd", .first = 1168, .count = 1 },
    .{ .name = "pshufhw", .first = 1169, .count = 1 },
    .{ .name = "pshuflw", .first = 1170, .count = 1 },
    .{ .name = "pshufw", .first = 1171, .count = 1 },
    .{ .name = "psignb", .first = 1172, .count = 2 },
    .{ .name = "psignd", .first = 1174, .count = 2 },
    .{ .name = "psignw", .first = 1176, .count = 2 },
    .{ .name = "pslld", .first = 1178, .count = 4 },
    .{ .name = "pslldq", .first = 1182, .count = 1 },
    .{ .name = "psllq", .first = 1183, .count = 4 },
    .{ .name = "psllw", .first = 1187, .count = 4 },
    .{ .name = "psmash", .first = 1191, .count = 1 },
    .{ .name = "psrad", .first = 1192, .count = 4 },
    .{ .name = "psraw", .first = 1196, .count = 4 },
    .{ .name = "psrld", .first = 1200, .count = 4 },
    .{ .name = "psrldq", .first = 1204, .count = 1 },
    .{ .name = "psrlq", .first = 1205, .count = 4 },
    .{ .name = "psrlw", .first = 1209, .count = 4 },
    .{ .name = "psubb", .first = 1213, .count = 2 },
    .{ .name = "psubd", .first = 1215, .count = 2 },
    .{ .name = "psubq", .first = 1217, .count = 2 },
    .{ .name = "psubsb", .first = 1219, .count = 2 },
    .{ .name = "psubsw", .first = 1221, .count = 2 },
    .{ .name = "psubusb", .first = 1223, .count = 2 },
    .{ .name = "psubusw", .first = 1225, .count = 2 },
    .{ .name = "psubw", .first = 1227, .count = 2 },
    .{ .name = "pswapd", .first = 1229, .count = 1 },
    .{ .name = "ptest", .first = 1230, .count = 1 },
    .{ .name = "ptwrite", .first = 1231, .count = 2 },
    .{ .name = "punpckhbw", .first = 1233, .count = 2 },
    .{ .name = "punpckhdq", .first = 1235, .count = 2 },
    .{ .name = "punpckhqdq", .first = 1237, .count = 1 },
    .{ .name = "punpckhwd", .first = 1238, .count = 2 },
    .{ .name = "punpcklbw", .first = 1240, .count = 2 },
    .{ .name = "punpckldq", .first = 1242, .count = 2 },
    .{ .name = "punpcklqdq", .first = 1244, .count = 1 },
    .{ .name = "punpcklwd", .first = 1245, .count = 2 },
    .{ .name = "push", .first = 1247, .count = 15 },
    .{ .name = "pusha", .first = 1262, .count = 1 },
    .{ .name = "pushad", .first = 1263, .count = 1 },
    .{ .name = "pushal", .first = 1264, .count = 1 },
    .{ .name = "pushf", .first = 1265, .count = 1 },
    .{ .name = "pushfd", .first = 1266, .count = 1 },
    .{ .name = "pushfq", .first = 1267, .count = 1 },
    .{ .name = "pushfw", .first = 1268, .count = 1 },
    .{ .name = "pushw", .first = 1269, .count = 4 },
    .{ .name = "pvalidate", .first = 1273, .count = 1 },
    .{ .name = "pxor", .first = 1274, .count = 2 },
    .{ .name = "rcl", .first = 1276, .count = 12 },
    .{ .name = "rcpps", .first = 1288, .count = 1 },
    .{ .name = "rcpss", .first = 1289, .count = 1 },
    .{ .name = "rcr", .first = 1290, .count = 12 },
    .{ .name = "rdfsbase", .first = 1302, .count = 2 },
    .{ .name = "rdgsbase", .first = 1304, .count = 2 },
    .{ .name = "rdmsr", .first = 1306, .count = 1 },
    .{ .name = "rdmsrlist", .first = 1307, .count = 1 },
    .{ .name = "rdpid", .first = 1308, .count = 2 },
    .{ .name = "rdpkru", .first = 1310, .count = 1 },
    .{ .name = "rdpmc", .first = 1311, .count = 1 },
    .{ .name = "rdpru", .first = 1312, .count = 1 },
    .{ .name = "rdrand", .first = 1313, .count = 3 },
    .{ .name = "rdseed", .first = 1316, .count = 3 },
    .{ .name = "rdsspd", .first = 1319, .count = 1 },
    .{ .name = "rdsspq", .first = 1320, .count = 1 },
    .{ .name = "rdtsc", .first = 1321, .count = 1 },
    .{ .name = "rdtscp", .first = 1322, .count = 1 },
    .{ .name = "ret", .first = 1323, .count = 2 },
    .{ .name = "retf", .first = 1325, .count = 1 },
    .{ .name = "retfq", .first = 1326, .count = 1 },
    .{ .name = "retw", .first = 1327, .count = 2 },
    .{ .name = "rmpadjust", .first = 1329, .count = 1 },
    .{ .name = "rmpquery", .first = 1330, .count = 1 },
    .{ .name = "rmpupdate", .first = 1331, .count = 1 },
    .{ .name = "rol", .first = 1332, .count = 12 },
    .{ .name = "ror", .first = 1344, .count = 12 },
    .{ .name = "rorx", .first = 1356, .count = 2 },
    .{ .name = "roundpd", .first = 1358, .count = 1 },
    .{ .name = "roundps", .first = 1359, .count = 1 },
    .{ .name = "roundsd", .first = 1360, .count = 1 },
    .{ .name = "roundss", .first = 1361, .count = 1 },
    .{ .name = "rsm", .first = 1362, .count = 1 },
    .{ .name = "rsqrtps", .first = 1363, .count = 1 },
    .{ .name = "rsqrtss", .first = 1364, .count = 1 },
    .{ .name = "rstorssp", .first = 1365, .count = 1 },
    .{ .name = "sahf", .first = 1366, .count = 1 },
    .{ .name = "sal", .first = 1367, .count = 12 },
    .{ .name = "salc", .first = 1379, .count = 1 },
    .{ .name = "sar", .first = 1380, .count = 12 },
    .{ .name = "sarx", .first = 1392, .count = 2 },
    .{ .name = "saveprevssp", .first = 1394, .count = 1 },
    .{ .name = "sbb", .first = 1395, .count = 19 },
    .{ .name = "scasb", .first = 1414, .count = 1 },
    .{ .name = "scasd", .first = 1415, .count = 1 },
    .{ .name = "scasq", .first = 1416, .count = 1 },
    .{ .name = "scasw", .first = 1417, .count = 1 },
    .{ .name = "seamcall", .first = 1418, .count = 1 },
    .{ .name = "seamops", .first = 1419, .count = 1 },
    .{ .name = "seamret", .first = 1420, .count = 1 },
    .{ .name = "senduipi", .first = 1421, .count = 1 },
    .{ .name = "serialize", .first = 1422, .count = 1 },
    .{ .name = "seta", .first = 1423, .count = 1 },
    .{ .name = "setae", .first = 1424, .count = 1 },
    .{ .name = "setb", .first = 1425, .count = 1 },
    .{ .name = "setbe", .first = 1426, .count = 1 },
    .{ .name = "setc", .first = 1427, .count = 1 },
    .{ .name = "sete", .first = 1428, .count = 1 },
    .{ .name = "setg", .first = 1429, .count = 1 },
    .{ .name = "setge", .first = 1430, .count = 1 },
    .{ .name = "setl", .first = 1431, .count = 1 },
    .{ .name = "setle", .first = 1432, .count = 1 },
    .{ .name = "setna", .first = 1433, .count = 1 },
    .{ .name = "setnae", .first = 1434, .count = 1 },
    .{ .name = "setnb", .first = 1435, .count = 1 },
    .{ .name = "setnbe", .first = 1436, .count = 1 },
    .{ .name = "setnc", .first = 1437, .count = 1 },
    .{ .name = "setne", .first = 1438, .count = 1 },
    .{ .name = "setng", .first = 1439, .count = 1 },
    .{ .name = "setnge", .first = 1440, .count = 1 },
    .{ .name = "setnl", .first = 1441, .count = 1 },
    .{ .name = "setnle", .first = 1442, .count = 1 },
    .{ .name = "setno", .first = 1443, .count = 1 },
    .{ .name = "setnp", .first = 1444, .count = 1 },
    .{ .name = "setns", .first = 1445, .count = 1 },
    .{ .name = "setnz", .first = 1446, .count = 1 },
    .{ .name = "seto", .first = 1447, .count = 1 },
    .{ .name = "setp", .first = 1448, .count = 1 },
    .{ .name = "setpe", .first = 1449, .count = 1 },
    .{ .name = "setpo", .first = 1450, .count = 1 },
    .{ .name = "sets", .first = 1451, .count = 1 },
    .{ .name = "setssbsy", .first = 1452, .count = 1 },
    .{ .name = "setz", .first = 1453, .count = 1 },
    .{ .name = "sfence", .first = 1454, .count = 1 },
    .{ .name = "sgdt", .first = 1455, .count = 1 },
    .{ .name = "sgdtq", .first = 1456, .count = 1 },
    .{ .name = "sha1msg1", .first = 1457, .count = 1 },
    .{ .name = "sha1msg2", .first = 1458, .count = 1 },
    .{ .name = "sha1nexte", .first = 1459, .count = 1 },
    .{ .name = "sha1rnds4", .first = 1460, .count = 1 },
    .{ .name = "sha256msg1", .first = 1461, .count = 1 },
    .{ .name = "sha256msg2", .first = 1462, .count = 1 },
    .{ .name = "sha256rnds2", .first = 1463, .count = 2 },
    .{ .name = "shl", .first = 1465, .count = 12 },
    .{ .name = "shld", .first = 1477, .count = 6 },
    .{ .name = "shlx", .first = 1483, .count = 2 },
    .{ .name = "shr", .first = 1485, .count = 12 },
    .{ .name = "shrd", .first = 1497, .count = 6 },
    .{ .name = "shrx", .first = 1503, .count = 2 },
    .{ .name = "shufpd", .first = 1505, .count = 1 },
    .{ .name = "shufps", .first = 1506, .count = 1 },
    .{ .name = "sidt", .first = 1507, .count = 1 },
    .{ .name = "sidtq", .first = 1508, .count = 1 },
    .{ .name = "skinit", .first = 1509, .count = 1 },
    .{ .name = "sldt", .first = 1510, .count = 4 },
    .{ .name = "slwpcb", .first = 1514, .count = 2 },
    .{ .name = "smsw", .first = 1516, .count = 3 },
    .{ .name = "sqrtpd", .first = 1519, .count = 1 },
    .{ .name = "sqrtps", .first = 1520, .count = 1 },
    .{ .name = "sqrtsd", .first = 1521, .count = 1 },
    .{ .name = "sqrtss", .first = 1522, .count = 1 },
    .{ .name = "stac", .first = 1523, .count = 1 },
    .{ .name = "stc", .first = 1524, .count = 1 },
    .{ .name = "std", .first = 1525, .count = 1 },
    .{ .name = "stgi", .first = 1526, .count = 1 },
    .{ .name = "sti", .first = 1527, .count = 1 },
    .{ .name = "stmxcsr", .first = 1528, .count = 1 },
    .{ .name = "stosb", .first = 1529, .count = 1 },
    .{ .name = "stosd", .first = 1530, .count = 1 },
    .{ .name = "stosq", .first = 1531, .count = 1 },
    .{ .name = "stosw", .first = 1532, .count = 1 },
    .{ .name = "str", .first = 1533, .count = 4 },
    .{ .name = "sttilecfg", .first = 1537, .count = 1 },
    .{ .name = "stui", .first = 1538, .count = 1 },
    .{ .name = "sub", .first = 1539, .count = 19 },
    .{ .name = "subpd", .first = 1558, .count = 1 },
    .{ .name = "subps", .first = 1559, .count = 1 },
    .{ .name = "subsd", .first = 1560, .count = 1 },
    .{ .name = "subss", .first = 1561, .count = 1 },
    .{ .name = "swapgs", .first = 1562, .count = 1 },
    .{ .name = "syscall", .first = 1563, .count = 1 },
    .{ .name = "sysenter", .first = 1564, .count = 1 },
    .{ .name = "sysexit", .first = 1565, .count = 1 },
    .{ .name = "sysexitl", .first = 1566, .count = 1 },
    .{ .name = "sysexitq", .first = 1567, .count = 1 },
    .{ .name = "sysret", .first = 1568, .count = 1 },
    .{ .name = "sysretl", .first = 1569, .count = 1 },
    .{ .name = "sysretq", .first = 1570, .count = 1 },
    .{ .name = "t1mskc", .first = 1571, .count = 2 },
    .{ .name = "tcmmimfp16ps", .first = 1573, .count = 1 },
    .{ .name = "tcmmrlfp16ps", .first = 1574, .count = 1 },
    .{ .name = "tdcall", .first = 1575, .count = 1 },
    .{ .name = "tdpbf16ps", .first = 1576, .count = 1 },
    .{ .name = "tdpbssd", .first = 1577, .count = 1 },
    .{ .name = "tdpbsud", .first = 1578, .count = 1 },
    .{ .name = "tdpbusd", .first = 1579, .count = 1 },
    .{ .name = "tdpbuud", .first = 1580, .count = 1 },
    .{ .name = "tdpfp16ps", .first = 1581, .count = 1 },
    .{ .name = "test", .first = 1582, .count = 12 },
    .{ .name = "testui", .first = 1594, .count = 1 },
    .{ .name = "tileloadd", .first = 1595, .count = 1 },
    .{ .name = "tileloaddrs", .first = 1596, .count = 1 },
    .{ .name = "tileloaddrst1", .first = 1597, .count = 1 },
    .{ .name = "tileloaddt1", .first = 1598, .count = 1 },
    .{ .name = "tilerelease", .first = 1599, .count = 1 },
    .{ .name = "tilestored", .first = 1600, .count = 1 },
    .{ .name = "tilezero", .first = 1601, .count = 1 },
    .{ .name = "tlbsync", .first = 1602, .count = 1 },
    .{ .name = "tmmultf32ps", .first = 1603, .count = 1 },
    .{ .name = "tpause", .first = 1604, .count = 1 },
    .{ .name = "tzcnt", .first = 1605, .count = 3 },
    .{ .name = "tzmsk", .first = 1608, .count = 2 },
    .{ .name = "ucomisd", .first = 1610, .count = 1 },
    .{ .name = "ucomiss", .first = 1611, .count = 1 },
    .{ .name = "ud0", .first = 1612, .count = 1 },
    .{ .name = "ud1", .first = 1613, .count = 1 },
    .{ .name = "ud2", .first = 1614, .count = 1 },
    .{ .name = "ud2a", .first = 1615, .count = 1 },
    .{ .name = "ud2b", .first = 1616, .count = 1 },
    .{ .name = "uiret", .first = 1617, .count = 1 },
    .{ .name = "umonitor", .first = 1618, .count = 1 },
    .{ .name = "umwait", .first = 1619, .count = 1 },
    .{ .name = "unpckhpd", .first = 1620, .count = 1 },
    .{ .name = "unpckhps", .first = 1621, .count = 1 },
    .{ .name = "unpcklpd", .first = 1622, .count = 1 },
    .{ .name = "unpcklps", .first = 1623, .count = 1 },
    .{ .name = "vaddpd", .first = 1624, .count = 2 },
    .{ .name = "vaddps", .first = 1626, .count = 2 },
    .{ .name = "vaddsd", .first = 1628, .count = 1 },
    .{ .name = "vaddss", .first = 1629, .count = 1 },
    .{ .name = "vaddsubpd", .first = 1630, .count = 2 },
    .{ .name = "vaddsubps", .first = 1632, .count = 2 },
    .{ .name = "vaesdec", .first = 1634, .count = 2 },
    .{ .name = "vaesdeclast", .first = 1636, .count = 2 },
    .{ .name = "vaesenc", .first = 1638, .count = 2 },
    .{ .name = "vaesenclast", .first = 1640, .count = 2 },
    .{ .name = "vaesimc", .first = 1642, .count = 1 },
    .{ .name = "vaeskeygenassist", .first = 1643, .count = 1 },
    .{ .name = "vandnpd", .first = 1644, .count = 2 },
    .{ .name = "vandnps", .first = 1646, .count = 2 },
    .{ .name = "vandpd", .first = 1648, .count = 2 },
    .{ .name = "vandps", .first = 1650, .count = 2 },
    .{ .name = "vbcstnebf162ps", .first = 1652, .count = 2 },
    .{ .name = "vbcstnesh2ps", .first = 1654, .count = 2 },
    .{ .name = "vblendpd", .first = 1656, .count = 2 },
    .{ .name = "vblendps", .first = 1658, .count = 2 },
    .{ .name = "vblendvpd", .first = 1660, .count = 2 },
    .{ .name = "vblendvps", .first = 1662, .count = 2 },
    .{ .name = "vbroadcastf128", .first = 1664, .count = 1 },
    .{ .name = "vbroadcasti128", .first = 1665, .count = 1 },
    .{ .name = "vbroadcastsd", .first = 1666, .count = 2 },
    .{ .name = "vbroadcastss", .first = 1668, .count = 4 },
    .{ .name = "vcmppd", .first = 1672, .count = 2 },
    .{ .name = "vcmpps", .first = 1674, .count = 2 },
    .{ .name = "vcmpsd", .first = 1676, .count = 1 },
    .{ .name = "vcmpss", .first = 1677, .count = 1 },
    .{ .name = "vcomisd", .first = 1678, .count = 1 },
    .{ .name = "vcomiss", .first = 1679, .count = 1 },
    .{ .name = "vcvtdq2pd", .first = 1680, .count = 2 },
    .{ .name = "vcvtdq2ps", .first = 1682, .count = 2 },
    .{ .name = "vcvtneebf162ps", .first = 1684, .count = 2 },
    .{ .name = "vcvtneeph2ps", .first = 1686, .count = 2 },
    .{ .name = "vcvtneobf162ps", .first = 1688, .count = 2 },
    .{ .name = "vcvtneoph2ps", .first = 1690, .count = 2 },
    .{ .name = "vcvtneps2bf16", .first = 1692, .count = 2 },
    .{ .name = "vcvtpd2dq", .first = 1694, .count = 2 },
    .{ .name = "vcvtpd2ps", .first = 1696, .count = 2 },
    .{ .name = "vcvtph2ps", .first = 1698, .count = 2 },
    .{ .name = "vcvtps2dq", .first = 1700, .count = 2 },
    .{ .name = "vcvtps2pd", .first = 1702, .count = 2 },
    .{ .name = "vcvtps2ph", .first = 1704, .count = 2 },
    .{ .name = "vcvtsd2si", .first = 1706, .count = 2 },
    .{ .name = "vcvtsd2ss", .first = 1708, .count = 1 },
    .{ .name = "vcvtsi2sd", .first = 1709, .count = 2 },
    .{ .name = "vcvtsi2ss", .first = 1711, .count = 2 },
    .{ .name = "vcvtss2sd", .first = 1713, .count = 1 },
    .{ .name = "vcvtss2si", .first = 1714, .count = 2 },
    .{ .name = "vcvttpd2dq", .first = 1716, .count = 2 },
    .{ .name = "vcvttps2dq", .first = 1718, .count = 2 },
    .{ .name = "vcvttsd2si", .first = 1720, .count = 2 },
    .{ .name = "vcvttss2si", .first = 1722, .count = 2 },
    .{ .name = "vdivpd", .first = 1724, .count = 2 },
    .{ .name = "vdivps", .first = 1726, .count = 2 },
    .{ .name = "vdivsd", .first = 1728, .count = 1 },
    .{ .name = "vdivss", .first = 1729, .count = 1 },
    .{ .name = "vdppd", .first = 1730, .count = 1 },
    .{ .name = "vdpps", .first = 1731, .count = 2 },
    .{ .name = "verr", .first = 1733, .count = 1 },
    .{ .name = "verw", .first = 1734, .count = 1 },
    .{ .name = "vextractf128", .first = 1735, .count = 1 },
    .{ .name = "vextracti128", .first = 1736, .count = 1 },
    .{ .name = "vextractps", .first = 1737, .count = 1 },
    .{ .name = "vfmadd132pd", .first = 1738, .count = 2 },
    .{ .name = "vfmadd132ps", .first = 1740, .count = 2 },
    .{ .name = "vfmadd132sd", .first = 1742, .count = 1 },
    .{ .name = "vfmadd132ss", .first = 1743, .count = 1 },
    .{ .name = "vfmadd213pd", .first = 1744, .count = 2 },
    .{ .name = "vfmadd213ps", .first = 1746, .count = 2 },
    .{ .name = "vfmadd213sd", .first = 1748, .count = 1 },
    .{ .name = "vfmadd213ss", .first = 1749, .count = 1 },
    .{ .name = "vfmadd231pd", .first = 1750, .count = 2 },
    .{ .name = "vfmadd231ps", .first = 1752, .count = 2 },
    .{ .name = "vfmadd231sd", .first = 1754, .count = 1 },
    .{ .name = "vfmadd231ss", .first = 1755, .count = 1 },
    .{ .name = "vfmaddpd", .first = 1756, .count = 4 },
    .{ .name = "vfmaddps", .first = 1760, .count = 4 },
    .{ .name = "vfmaddsd", .first = 1764, .count = 2 },
    .{ .name = "vfmaddss", .first = 1766, .count = 2 },
    .{ .name = "vfmaddsub132pd", .first = 1768, .count = 2 },
    .{ .name = "vfmaddsub132ps", .first = 1770, .count = 2 },
    .{ .name = "vfmaddsub213pd", .first = 1772, .count = 2 },
    .{ .name = "vfmaddsub213ps", .first = 1774, .count = 2 },
    .{ .name = "vfmaddsub231pd", .first = 1776, .count = 2 },
    .{ .name = "vfmaddsub231ps", .first = 1778, .count = 2 },
    .{ .name = "vfmaddsubpd", .first = 1780, .count = 4 },
    .{ .name = "vfmaddsubps", .first = 1784, .count = 4 },
    .{ .name = "vfmsub132pd", .first = 1788, .count = 2 },
    .{ .name = "vfmsub132ps", .first = 1790, .count = 2 },
    .{ .name = "vfmsub132sd", .first = 1792, .count = 1 },
    .{ .name = "vfmsub132ss", .first = 1793, .count = 1 },
    .{ .name = "vfmsub213pd", .first = 1794, .count = 2 },
    .{ .name = "vfmsub213ps", .first = 1796, .count = 2 },
    .{ .name = "vfmsub213sd", .first = 1798, .count = 1 },
    .{ .name = "vfmsub213ss", .first = 1799, .count = 1 },
    .{ .name = "vfmsub231pd", .first = 1800, .count = 2 },
    .{ .name = "vfmsub231ps", .first = 1802, .count = 2 },
    .{ .name = "vfmsub231sd", .first = 1804, .count = 1 },
    .{ .name = "vfmsub231ss", .first = 1805, .count = 1 },
    .{ .name = "vfmsubadd132pd", .first = 1806, .count = 2 },
    .{ .name = "vfmsubadd132ps", .first = 1808, .count = 2 },
    .{ .name = "vfmsubadd213pd", .first = 1810, .count = 2 },
    .{ .name = "vfmsubadd213ps", .first = 1812, .count = 2 },
    .{ .name = "vfmsubadd231pd", .first = 1814, .count = 2 },
    .{ .name = "vfmsubadd231ps", .first = 1816, .count = 2 },
    .{ .name = "vfmsubaddpd", .first = 1818, .count = 4 },
    .{ .name = "vfmsubaddps", .first = 1822, .count = 4 },
    .{ .name = "vfmsubpd", .first = 1826, .count = 4 },
    .{ .name = "vfmsubps", .first = 1830, .count = 4 },
    .{ .name = "vfmsubsd", .first = 1834, .count = 2 },
    .{ .name = "vfmsubss", .first = 1836, .count = 2 },
    .{ .name = "vfnmadd132pd", .first = 1838, .count = 2 },
    .{ .name = "vfnmadd132ps", .first = 1840, .count = 2 },
    .{ .name = "vfnmadd132sd", .first = 1842, .count = 1 },
    .{ .name = "vfnmadd132ss", .first = 1843, .count = 1 },
    .{ .name = "vfnmadd213pd", .first = 1844, .count = 2 },
    .{ .name = "vfnmadd213ps", .first = 1846, .count = 2 },
    .{ .name = "vfnmadd213sd", .first = 1848, .count = 1 },
    .{ .name = "vfnmadd213ss", .first = 1849, .count = 1 },
    .{ .name = "vfnmadd231pd", .first = 1850, .count = 2 },
    .{ .name = "vfnmadd231ps", .first = 1852, .count = 2 },
    .{ .name = "vfnmadd231sd", .first = 1854, .count = 1 },
    .{ .name = "vfnmadd231ss", .first = 1855, .count = 1 },
    .{ .name = "vfnmaddpd", .first = 1856, .count = 4 },
    .{ .name = "vfnmaddps", .first = 1860, .count = 4 },
    .{ .name = "vfnmaddsd", .first = 1864, .count = 2 },
    .{ .name = "vfnmaddss", .first = 1866, .count = 2 },
    .{ .name = "vfnmsub132pd", .first = 1868, .count = 2 },
    .{ .name = "vfnmsub132ps", .first = 1870, .count = 2 },
    .{ .name = "vfnmsub132sd", .first = 1872, .count = 1 },
    .{ .name = "vfnmsub132ss", .first = 1873, .count = 1 },
    .{ .name = "vfnmsub213pd", .first = 1874, .count = 2 },
    .{ .name = "vfnmsub213ps", .first = 1876, .count = 2 },
    .{ .name = "vfnmsub213sd", .first = 1878, .count = 1 },
    .{ .name = "vfnmsub213ss", .first = 1879, .count = 1 },
    .{ .name = "vfnmsub231pd", .first = 1880, .count = 2 },
    .{ .name = "vfnmsub231ps", .first = 1882, .count = 2 },
    .{ .name = "vfnmsub231sd", .first = 1884, .count = 1 },
    .{ .name = "vfnmsub231ss", .first = 1885, .count = 1 },
    .{ .name = "vfnmsubpd", .first = 1886, .count = 4 },
    .{ .name = "vfnmsubps", .first = 1890, .count = 4 },
    .{ .name = "vfnmsubsd", .first = 1894, .count = 2 },
    .{ .name = "vfnmsubss", .first = 1896, .count = 2 },
    .{ .name = "vfrczpd", .first = 1898, .count = 2 },
    .{ .name = "vfrczps", .first = 1900, .count = 2 },
    .{ .name = "vfrczsd", .first = 1902, .count = 1 },
    .{ .name = "vfrczss", .first = 1903, .count = 1 },
    .{ .name = "vgatherdpd", .first = 1904, .count = 2 },
    .{ .name = "vgatherdps", .first = 1906, .count = 2 },
    .{ .name = "vgatherqpd", .first = 1908, .count = 2 },
    .{ .name = "vgatherqps", .first = 1910, .count = 2 },
    .{ .name = "vgf2p8affineinvqb", .first = 1912, .count = 2 },
    .{ .name = "vgf2p8affineqb", .first = 1914, .count = 2 },
    .{ .name = "vgf2p8mulb", .first = 1916, .count = 2 },
    .{ .name = "vhaddpd", .first = 1918, .count = 2 },
    .{ .name = "vhaddps", .first = 1920, .count = 2 },
    .{ .name = "vhsubpd", .first = 1922, .count = 2 },
    .{ .name = "vhsubps", .first = 1924, .count = 2 },
    .{ .name = "vinsertf128", .first = 1926, .count = 1 },
    .{ .name = "vinserti128", .first = 1927, .count = 1 },
    .{ .name = "vinsertps", .first = 1928, .count = 1 },
    .{ .name = "vlddqu", .first = 1929, .count = 2 },
    .{ .name = "vldmxcsr", .first = 1931, .count = 1 },
    .{ .name = "vmaskmovdqu", .first = 1932, .count = 1 },
    .{ .name = "vmaskmovpd", .first = 1933, .count = 4 },
    .{ .name = "vmaskmovps", .first = 1937, .count = 4 },
    .{ .name = "vmaxpd", .first = 1941, .count = 2 },
    .{ .name = "vmaxps", .first = 1943, .count = 2 },
    .{ .name = "vmaxsd", .first = 1945, .count = 1 },
    .{ .name = "vmaxss", .first = 1946, .count = 1 },
    .{ .name = "vmcall", .first = 1947, .count = 1 },
    .{ .name = "vmclear", .first = 1948, .count = 1 },
    .{ .name = "vmfunc", .first = 1949, .count = 1 },
    .{ .name = "vmgexit", .first = 1950, .count = 1 },
    .{ .name = "vminpd", .first = 1951, .count = 2 },
    .{ .name = "vminps", .first = 1953, .count = 2 },
    .{ .name = "vminsd", .first = 1955, .count = 1 },
    .{ .name = "vminss", .first = 1956, .count = 1 },
    .{ .name = "vmlaunch", .first = 1957, .count = 1 },
    .{ .name = "vmload", .first = 1958, .count = 1 },
    .{ .name = "vmmcall", .first = 1959, .count = 1 },
    .{ .name = "vmovapd", .first = 1960, .count = 4 },
    .{ .name = "vmovaps", .first = 1964, .count = 4 },
    .{ .name = "vmovd", .first = 1968, .count = 2 },
    .{ .name = "vmovddup", .first = 1970, .count = 2 },
    .{ .name = "vmovdqa", .first = 1972, .count = 4 },
    .{ .name = "vmovdqu", .first = 1976, .count = 4 },
    .{ .name = "vmovhlps", .first = 1980, .count = 1 },
    .{ .name = "vmovhpd", .first = 1981, .count = 2 },
    .{ .name = "vmovhps", .first = 1983, .count = 2 },
    .{ .name = "vmovlhps", .first = 1985, .count = 1 },
    .{ .name = "vmovlpd", .first = 1986, .count = 2 },
    .{ .name = "vmovlps", .first = 1988, .count = 2 },
    .{ .name = "vmovmskpd", .first = 1990, .count = 4 },
    .{ .name = "vmovmskps", .first = 1994, .count = 4 },
    .{ .name = "vmovntdq", .first = 1998, .count = 2 },
    .{ .name = "vmovntdqa", .first = 2000, .count = 2 },
    .{ .name = "vmovntpd", .first = 2002, .count = 2 },
    .{ .name = "vmovntps", .first = 2004, .count = 2 },
    .{ .name = "vmovq", .first = 2006, .count = 4 },
    .{ .name = "vmovsd", .first = 2010, .count = 4 },
    .{ .name = "vmovshdup", .first = 2014, .count = 2 },
    .{ .name = "vmovsldup", .first = 2016, .count = 2 },
    .{ .name = "vmovss", .first = 2018, .count = 4 },
    .{ .name = "vmovupd", .first = 2022, .count = 4 },
    .{ .name = "vmovups", .first = 2026, .count = 4 },
    .{ .name = "vmpsadbw", .first = 2030, .count = 2 },
    .{ .name = "vmptrld", .first = 2032, .count = 1 },
    .{ .name = "vmptrst", .first = 2033, .count = 1 },
    .{ .name = "vmread", .first = 2034, .count = 2 },
    .{ .name = "vmresume", .first = 2036, .count = 1 },
    .{ .name = "vmrun", .first = 2037, .count = 1 },
    .{ .name = "vmsave", .first = 2038, .count = 1 },
    .{ .name = "vmulpd", .first = 2039, .count = 2 },
    .{ .name = "vmulps", .first = 2041, .count = 2 },
    .{ .name = "vmulsd", .first = 2043, .count = 1 },
    .{ .name = "vmulss", .first = 2044, .count = 1 },
    .{ .name = "vmwrite", .first = 2045, .count = 2 },
    .{ .name = "vmxoff", .first = 2047, .count = 1 },
    .{ .name = "vmxon", .first = 2048, .count = 1 },
    .{ .name = "vorpd", .first = 2049, .count = 2 },
    .{ .name = "vorps", .first = 2051, .count = 2 },
    .{ .name = "vpabsb", .first = 2053, .count = 2 },
    .{ .name = "vpabsd", .first = 2055, .count = 2 },
    .{ .name = "vpabsw", .first = 2057, .count = 2 },
    .{ .name = "vpackssdw", .first = 2059, .count = 2 },
    .{ .name = "vpacksswb", .first = 2061, .count = 2 },
    .{ .name = "vpackusdw", .first = 2063, .count = 2 },
    .{ .name = "vpackuswb", .first = 2065, .count = 2 },
    .{ .name = "vpaddb", .first = 2067, .count = 2 },
    .{ .name = "vpaddd", .first = 2069, .count = 2 },
    .{ .name = "vpaddq", .first = 2071, .count = 2 },
    .{ .name = "vpaddsb", .first = 2073, .count = 2 },
    .{ .name = "vpaddsw", .first = 2075, .count = 2 },
    .{ .name = "vpaddusb", .first = 2077, .count = 2 },
    .{ .name = "vpaddusw", .first = 2079, .count = 2 },
    .{ .name = "vpaddw", .first = 2081, .count = 2 },
    .{ .name = "vpalignr", .first = 2083, .count = 2 },
    .{ .name = "vpand", .first = 2085, .count = 2 },
    .{ .name = "vpandn", .first = 2087, .count = 2 },
    .{ .name = "vpavgb", .first = 2089, .count = 2 },
    .{ .name = "vpavgw", .first = 2091, .count = 2 },
    .{ .name = "vpblendd", .first = 2093, .count = 2 },
    .{ .name = "vpblendvb", .first = 2095, .count = 2 },
    .{ .name = "vpblendw", .first = 2097, .count = 2 },
    .{ .name = "vpbroadcastb", .first = 2099, .count = 2 },
    .{ .name = "vpbroadcastd", .first = 2101, .count = 2 },
    .{ .name = "vpbroadcastq", .first = 2103, .count = 2 },
    .{ .name = "vpbroadcastw", .first = 2105, .count = 2 },
    .{ .name = "vpclmulqdq", .first = 2107, .count = 2 },
    .{ .name = "vpcmov", .first = 2109, .count = 4 },
    .{ .name = "vpcmpeqb", .first = 2113, .count = 2 },
    .{ .name = "vpcmpeqd", .first = 2115, .count = 2 },
    .{ .name = "vpcmpeqq", .first = 2117, .count = 2 },
    .{ .name = "vpcmpeqw", .first = 2119, .count = 2 },
    .{ .name = "vpcmpestri", .first = 2121, .count = 1 },
    .{ .name = "vpcmpestrm", .first = 2122, .count = 1 },
    .{ .name = "vpcmpgtb", .first = 2123, .count = 2 },
    .{ .name = "vpcmpgtd", .first = 2125, .count = 2 },
    .{ .name = "vpcmpgtq", .first = 2127, .count = 2 },
    .{ .name = "vpcmpgtw", .first = 2129, .count = 2 },
    .{ .name = "vpcmpistri", .first = 2131, .count = 1 },
    .{ .name = "vpcmpistrm", .first = 2132, .count = 1 },
    .{ .name = "vpcomb", .first = 2133, .count = 1 },
    .{ .name = "vpcomd", .first = 2134, .count = 1 },
    .{ .name = "vpcomq", .first = 2135, .count = 1 },
    .{ .name = "vpcomub", .first = 2136, .count = 1 },
    .{ .name = "vpcomud", .first = 2137, .count = 1 },
    .{ .name = "vpcomuq", .first = 2138, .count = 1 },
    .{ .name = "vpcomuw", .first = 2139, .count = 1 },
    .{ .name = "vpcomw", .first = 2140, .count = 1 },
    .{ .name = "vpdpbssd", .first = 2141, .count = 2 },
    .{ .name = "vpdpbssds", .first = 2143, .count = 2 },
    .{ .name = "vpdpbsud", .first = 2145, .count = 2 },
    .{ .name = "vpdpbsuds", .first = 2147, .count = 2 },
    .{ .name = "vpdpbusd", .first = 2149, .count = 2 },
    .{ .name = "vpdpbusds", .first = 2151, .count = 2 },
    .{ .name = "vpdpbuud", .first = 2153, .count = 2 },
    .{ .name = "vpdpbuuds", .first = 2155, .count = 2 },
    .{ .name = "vpdpwssd", .first = 2157, .count = 2 },
    .{ .name = "vpdpwssds", .first = 2159, .count = 2 },
    .{ .name = "vpdpwsud", .first = 2161, .count = 2 },
    .{ .name = "vpdpwsuds", .first = 2163, .count = 2 },
    .{ .name = "vpdpwusd", .first = 2165, .count = 2 },
    .{ .name = "vpdpwusds", .first = 2167, .count = 2 },
    .{ .name = "vpdpwuud", .first = 2169, .count = 2 },
    .{ .name = "vpdpwuuds", .first = 2171, .count = 2 },
    .{ .name = "vperm2f128", .first = 2173, .count = 1 },
    .{ .name = "vperm2i128", .first = 2174, .count = 1 },
    .{ .name = "vpermd", .first = 2175, .count = 1 },
    .{ .name = "vpermilpd", .first = 2176, .count = 5 },
    .{ .name = "vpermilps", .first = 2181, .count = 3 },
    .{ .name = "vpermpd", .first = 2184, .count = 1 },
    .{ .name = "vpermps", .first = 2185, .count = 1 },
    .{ .name = "vpermq", .first = 2186, .count = 1 },
    .{ .name = "vpextrb", .first = 2187, .count = 1 },
    .{ .name = "vpextrd", .first = 2188, .count = 1 },
    .{ .name = "vpextrq", .first = 2189, .count = 1 },
    .{ .name = "vpextrw", .first = 2190, .count = 2 },
    .{ .name = "vpgatherdd", .first = 2192, .count = 2 },
    .{ .name = "vpgatherdq", .first = 2194, .count = 2 },
    .{ .name = "vpgatherqd", .first = 2196, .count = 2 },
    .{ .name = "vpgatherqq", .first = 2198, .count = 2 },
    .{ .name = "vphaddbd", .first = 2200, .count = 1 },
    .{ .name = "vphaddbq", .first = 2201, .count = 1 },
    .{ .name = "vphaddbw", .first = 2202, .count = 1 },
    .{ .name = "vphaddd", .first = 2203, .count = 3 },
    .{ .name = "vphadddq", .first = 2206, .count = 1 },
    .{ .name = "vphaddsw", .first = 2207, .count = 3 },
    .{ .name = "vphaddubd", .first = 2210, .count = 1 },
    .{ .name = "vphaddubq", .first = 2211, .count = 1 },
    .{ .name = "vphaddubw", .first = 2212, .count = 1 },
    .{ .name = "vphaddudq", .first = 2213, .count = 1 },
    .{ .name = "vphadduwd", .first = 2214, .count = 1 },
    .{ .name = "vphadduwq", .first = 2215, .count = 1 },
    .{ .name = "vphaddw", .first = 2216, .count = 3 },
    .{ .name = "vphaddwd", .first = 2219, .count = 1 },
    .{ .name = "vphaddwq", .first = 2220, .count = 1 },
    .{ .name = "vphminposuw", .first = 2221, .count = 1 },
    .{ .name = "vphsubbw", .first = 2222, .count = 1 },
    .{ .name = "vphsubd", .first = 2223, .count = 1 },
    .{ .name = "vphsubdq", .first = 2224, .count = 1 },
    .{ .name = "vphsubsw", .first = 2225, .count = 1 },
    .{ .name = "vphsubw", .first = 2226, .count = 1 },
    .{ .name = "vphsubwd", .first = 2227, .count = 1 },
    .{ .name = "vpinsrb", .first = 2228, .count = 1 },
    .{ .name = "vpinsrd", .first = 2229, .count = 1 },
    .{ .name = "vpinsrq", .first = 2230, .count = 1 },
    .{ .name = "vpinsrw", .first = 2231, .count = 1 },
    .{ .name = "vpmacsdd", .first = 2232, .count = 1 },
    .{ .name = "vpmacsdqh", .first = 2233, .count = 1 },
    .{ .name = "vpmacsdql", .first = 2234, .count = 1 },
    .{ .name = "vpmacssdd", .first = 2235, .count = 1 },
    .{ .name = "vpmacssdqh", .first = 2236, .count = 1 },
    .{ .name = "vpmacssdql", .first = 2237, .count = 1 },
    .{ .name = "vpmacsswd", .first = 2238, .count = 1 },
    .{ .name = "vpmacssww", .first = 2239, .count = 1 },
    .{ .name = "vpmacswd", .first = 2240, .count = 1 },
    .{ .name = "vpmacsww", .first = 2241, .count = 1 },
    .{ .name = "vpmadcsswd", .first = 2242, .count = 1 },
    .{ .name = "vpmadcswd", .first = 2243, .count = 1 },
    .{ .name = "vpmadd52huq", .first = 2244, .count = 2 },
    .{ .name = "vpmadd52luq", .first = 2246, .count = 2 },
    .{ .name = "vpmaddubsw", .first = 2248, .count = 2 },
    .{ .name = "vpmaddwd", .first = 2250, .count = 2 },
    .{ .name = "vpmaskmovd", .first = 2252, .count = 4 },
    .{ .name = "vpmaskmovq", .first = 2256, .count = 4 },
    .{ .name = "vpmaxsb", .first = 2260, .count = 2 },
    .{ .name = "vpmaxsd", .first = 2262, .count = 2 },
    .{ .name = "vpmaxsw", .first = 2264, .count = 2 },
    .{ .name = "vpmaxub", .first = 2266, .count = 2 },
    .{ .name = "vpmaxud", .first = 2268, .count = 2 },
    .{ .name = "vpmaxuw", .first = 2270, .count = 2 },
    .{ .name = "vpminsb", .first = 2272, .count = 2 },
    .{ .name = "vpminsd", .first = 2274, .count = 2 },
    .{ .name = "vpminsw", .first = 2276, .count = 2 },
    .{ .name = "vpminub", .first = 2278, .count = 2 },
    .{ .name = "vpminud", .first = 2280, .count = 2 },
    .{ .name = "vpminuw", .first = 2282, .count = 2 },
    .{ .name = "vpmovmskb", .first = 2284, .count = 4 },
    .{ .name = "vpmovsxbd", .first = 2288, .count = 2 },
    .{ .name = "vpmovsxbq", .first = 2290, .count = 2 },
    .{ .name = "vpmovsxbw", .first = 2292, .count = 2 },
    .{ .name = "vpmovsxdq", .first = 2294, .count = 2 },
    .{ .name = "vpmovsxwd", .first = 2296, .count = 2 },
    .{ .name = "vpmovsxwq", .first = 2298, .count = 2 },
    .{ .name = "vpmovzxbd", .first = 2300, .count = 2 },
    .{ .name = "vpmovzxbq", .first = 2302, .count = 2 },
    .{ .name = "vpmovzxbw", .first = 2304, .count = 2 },
    .{ .name = "vpmovzxdq", .first = 2306, .count = 2 },
    .{ .name = "vpmovzxwd", .first = 2308, .count = 2 },
    .{ .name = "vpmovzxwq", .first = 2310, .count = 2 },
    .{ .name = "vpmuldq", .first = 2312, .count = 2 },
    .{ .name = "vpmulhrsw", .first = 2314, .count = 2 },
    .{ .name = "vpmulhuw", .first = 2316, .count = 2 },
    .{ .name = "vpmulhw", .first = 2318, .count = 2 },
    .{ .name = "vpmulld", .first = 2320, .count = 2 },
    .{ .name = "vpmullw", .first = 2322, .count = 2 },
    .{ .name = "vpmuludq", .first = 2324, .count = 2 },
    .{ .name = "vpor", .first = 2326, .count = 2 },
    .{ .name = "vpperm", .first = 2328, .count = 2 },
    .{ .name = "vprotb", .first = 2330, .count = 3 },
    .{ .name = "vprotd", .first = 2333, .count = 3 },
    .{ .name = "vprotq", .first = 2336, .count = 3 },
    .{ .name = "vprotw", .first = 2339, .count = 3 },
    .{ .name = "vpsadbw", .first = 2342, .count = 2 },
    .{ .name = "vpshab", .first = 2344, .count = 2 },
    .{ .name = "vpshad", .first = 2346, .count = 2 },
    .{ .name = "vpshaq", .first = 2348, .count = 2 },
    .{ .name = "vpshaw", .first = 2350, .count = 2 },
    .{ .name = "vpshlb", .first = 2352, .count = 2 },
    .{ .name = "vpshld", .first = 2354, .count = 2 },
    .{ .name = "vpshlq", .first = 2356, .count = 2 },
    .{ .name = "vpshlw", .first = 2358, .count = 2 },
    .{ .name = "vpshufb", .first = 2360, .count = 2 },
    .{ .name = "vpshufd", .first = 2362, .count = 2 },
    .{ .name = "vpshufhw", .first = 2364, .count = 2 },
    .{ .name = "vpshuflw", .first = 2366, .count = 2 },
    .{ .name = "vpsignb", .first = 2368, .count = 2 },
    .{ .name = "vpsignd", .first = 2370, .count = 2 },
    .{ .name = "vpsignw", .first = 2372, .count = 2 },
    .{ .name = "vpslld", .first = 2374, .count = 4 },
    .{ .name = "vpslldq", .first = 2378, .count = 2 },
    .{ .name = "vpsllq", .first = 2380, .count = 4 },
    .{ .name = "vpsllvd", .first = 2384, .count = 2 },
    .{ .name = "vpsllvq", .first = 2386, .count = 2 },
    .{ .name = "vpsllw", .first = 2388, .count = 4 },
    .{ .name = "vpsrad", .first = 2392, .count = 4 },
    .{ .name = "vpsravd", .first = 2396, .count = 2 },
    .{ .name = "vpsraw", .first = 2398, .count = 4 },
    .{ .name = "vpsrld", .first = 2402, .count = 4 },
    .{ .name = "vpsrldq", .first = 2406, .count = 2 },
    .{ .name = "vpsrlq", .first = 2408, .count = 4 },
    .{ .name = "vpsrlvd", .first = 2412, .count = 2 },
    .{ .name = "vpsrlvq", .first = 2414, .count = 2 },
    .{ .name = "vpsrlw", .first = 2416, .count = 4 },
    .{ .name = "vpsubb", .first = 2420, .count = 2 },
    .{ .name = "vpsubd", .first = 2422, .count = 2 },
    .{ .name = "vpsubq", .first = 2424, .count = 2 },
    .{ .name = "vpsubsb", .first = 2426, .count = 2 },
    .{ .name = "vpsubsw", .first = 2428, .count = 2 },
    .{ .name = "vpsubusb", .first = 2430, .count = 2 },
    .{ .name = "vpsubusw", .first = 2432, .count = 2 },
    .{ .name = "vpsubw", .first = 2434, .count = 2 },
    .{ .name = "vptest", .first = 2436, .count = 2 },
    .{ .name = "vpunpckhbw", .first = 2438, .count = 2 },
    .{ .name = "vpunpckhdq", .first = 2440, .count = 2 },
    .{ .name = "vpunpckhqdq", .first = 2442, .count = 2 },
    .{ .name = "vpunpckhwd", .first = 2444, .count = 2 },
    .{ .name = "vpunpcklbw", .first = 2446, .count = 2 },
    .{ .name = "vpunpckldq", .first = 2448, .count = 2 },
    .{ .name = "vpunpcklqdq", .first = 2450, .count = 2 },
    .{ .name = "vpunpcklwd", .first = 2452, .count = 2 },
    .{ .name = "vpxor", .first = 2454, .count = 2 },
    .{ .name = "vrcpps", .first = 2456, .count = 2 },
    .{ .name = "vrcpss", .first = 2458, .count = 1 },
    .{ .name = "vroundpd", .first = 2459, .count = 2 },
    .{ .name = "vroundps", .first = 2461, .count = 2 },
    .{ .name = "vroundsd", .first = 2463, .count = 1 },
    .{ .name = "vroundss", .first = 2464, .count = 1 },
    .{ .name = "vrsqrtps", .first = 2465, .count = 2 },
    .{ .name = "vrsqrtss", .first = 2467, .count = 1 },
    .{ .name = "vsha512msg1", .first = 2468, .count = 1 },
    .{ .name = "vsha512msg2", .first = 2469, .count = 1 },
    .{ .name = "vsha512rnds2", .first = 2470, .count = 1 },
    .{ .name = "vshufpd", .first = 2471, .count = 2 },
    .{ .name = "vshufps", .first = 2473, .count = 2 },
    .{ .name = "vsm3msg1", .first = 2475, .count = 1 },
    .{ .name = "vsm3msg2", .first = 2476, .count = 1 },
    .{ .name = "vsm3rnds2", .first = 2477, .count = 1 },
    .{ .name = "vsm4key4", .first = 2478, .count = 2 },
    .{ .name = "vsm4rnds4", .first = 2480, .count = 2 },
    .{ .name = "vsqrtpd", .first = 2482, .count = 2 },
    .{ .name = "vsqrtps", .first = 2484, .count = 2 },
    .{ .name = "vsqrtsd", .first = 2486, .count = 1 },
    .{ .name = "vsqrtss", .first = 2487, .count = 1 },
    .{ .name = "vstmxcsr", .first = 2488, .count = 1 },
    .{ .name = "vsubpd", .first = 2489, .count = 2 },
    .{ .name = "vsubps", .first = 2491, .count = 2 },
    .{ .name = "vsubsd", .first = 2493, .count = 1 },
    .{ .name = "vsubss", .first = 2494, .count = 1 },
    .{ .name = "vtestpd", .first = 2495, .count = 2 },
    .{ .name = "vtestps", .first = 2497, .count = 2 },
    .{ .name = "vucomisd", .first = 2499, .count = 1 },
    .{ .name = "vucomiss", .first = 2500, .count = 1 },
    .{ .name = "vunpckhpd", .first = 2501, .count = 2 },
    .{ .name = "vunpckhps", .first = 2503, .count = 2 },
    .{ .name = "vunpcklpd", .first = 2505, .count = 2 },
    .{ .name = "vunpcklps", .first = 2507, .count = 2 },
    .{ .name = "vxorpd", .first = 2509, .count = 2 },
    .{ .name = "vxorps", .first = 2511, .count = 2 },
    .{ .name = "vzeroall", .first = 2513, .count = 1 },
    .{ .name = "vzeroupper", .first = 2514, .count = 1 },
    .{ .name = "wait", .first = 2515, .count = 1 },
    .{ .name = "wbinvd", .first = 2516, .count = 1 },
    .{ .name = "wbnoinvd", .first = 2517, .count = 1 },
    .{ .name = "wrfsbase", .first = 2518, .count = 2 },
    .{ .name = "wrgsbase", .first = 2520, .count = 2 },
    .{ .name = "wrmsr", .first = 2522, .count = 1 },
    .{ .name = "wrmsrlist", .first = 2523, .count = 1 },
    .{ .name = "wrmsrns", .first = 2524, .count = 1 },
    .{ .name = "wrpkru", .first = 2525, .count = 1 },
    .{ .name = "wrssd", .first = 2526, .count = 1 },
    .{ .name = "wrssq", .first = 2527, .count = 1 },
    .{ .name = "wrussd", .first = 2528, .count = 1 },
    .{ .name = "wrussq", .first = 2529, .count = 1 },
    .{ .name = "xabort", .first = 2530, .count = 1 },
    .{ .name = "xadd", .first = 2531, .count = 4 },
    .{ .name = "xchg", .first = 2535, .count = 14 },
    .{ .name = "xend", .first = 2549, .count = 1 },
    .{ .name = "xgetbv", .first = 2550, .count = 1 },
    .{ .name = "xlat", .first = 2551, .count = 1 },
    .{ .name = "xlatb", .first = 2552, .count = 1 },
    .{ .name = "xor", .first = 2553, .count = 19 },
    .{ .name = "xorpd", .first = 2572, .count = 1 },
    .{ .name = "xorps", .first = 2573, .count = 1 },
    .{ .name = "xresldtrk", .first = 2574, .count = 1 },
    .{ .name = "xrstor", .first = 2575, .count = 1 },
    .{ .name = "xrstor64", .first = 2576, .count = 1 },
    .{ .name = "xrstors", .first = 2577, .count = 1 },
    .{ .name = "xrstors64", .first = 2578, .count = 1 },
    .{ .name = "xsave", .first = 2579, .count = 1 },
    .{ .name = "xsave64", .first = 2580, .count = 1 },
    .{ .name = "xsavec", .first = 2581, .count = 1 },
    .{ .name = "xsavec64", .first = 2582, .count = 1 },
    .{ .name = "xsaveopt", .first = 2583, .count = 1 },
    .{ .name = "xsaveopt64", .first = 2584, .count = 1 },
    .{ .name = "xsaves", .first = 2585, .count = 1 },
    .{ .name = "xsaves64", .first = 2586, .count = 1 },
    .{ .name = "xsetbv", .first = 2587, .count = 1 },
    .{ .name = "xsusldtrk", .first = 2588, .count = 1 },
    .{ .name = "xtest", .first = 2589, .count = 1 },
};

pub const rows = [_]Row{
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x37, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // aaa
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd5, 0x0a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // aad
    .{ .en = .zi, .ops = .{ .imm8, .none, .none, .none }, .len = 1, .opc = .{ 0xd5, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // aad
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd4, 0x0a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // aam
    .{ .en = .zi, .ops = .{ .imm8, .none, .none, .none }, .len = 1, .opc = .{ 0xd4, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // aam
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x3f, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // aas
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x14, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // adc
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x15, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // adc
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x15, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // adc
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x15, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // adc
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // adc
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 2, .mode = .short, .only = .any }, // adc
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // adc
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 2, .mode = .long, .only = .any }, // adc
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 2, .mode = .short, .only = .any }, // adc
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // adc
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 2, .mode = .long, .only = .any }, // adc
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x10, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // adc
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x11, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // adc
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x11, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // adc
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x11, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // adc
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x12, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // adc
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x13, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // adc
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x13, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // adc
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x13, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // adc
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf6, 0 }, .ext = 0, .mode = .none, .only = .any }, // adcx
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf6, 0 }, .ext = 0, .mode = .long, .only = .any }, // adcx
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x04, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x05, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // add
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x05, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x05, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // add
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // add
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // add
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // add
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // add
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x00, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x01, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // add
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x01, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x01, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // add
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x02, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x03, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // add
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x03, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // add
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x03, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // add
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x58, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // addpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x58, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // addps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x58, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // addsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x58, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // addss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // addsubpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xd0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // addsubps
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf6, 0 }, .ext = 0, .mode = .none, .only = .any }, // adox
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf6, 0 }, .ext = 0, .mode = .long, .only = .any }, // adox
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xde, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesdec
    .{ .en = .rm, .ops = .{ .xmm, .m, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xdd, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesdec128kl
    .{ .en = .rm, .ops = .{ .xmm, .m, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xdf, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesdec256kl
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdf, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesdeclast
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd8, 0 }, .ext = 1, .mode = .none, .only = .any }, // aesdecwide128kl
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd8, 0 }, .ext = 3, .mode = .none, .only = .any }, // aesdecwide256kl
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdc, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesenc
    .{ .en = .rm, .ops = .{ .xmm, .m, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xdc, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesenc128kl
    .{ .en = .rm, .ops = .{ .xmm, .m, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xde, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesenc256kl
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdd, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesenclast
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd8, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesencwide128kl
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd8, 0 }, .ext = 2, .mode = .none, .only = .any }, // aesencwide256kl
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdb, 0 }, .ext = 0, .mode = .none, .only = .any }, // aesimc
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xdf, 0 }, .ext = 0, .mode = .none, .only = .any }, // aeskeygenassist
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x24, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // and
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x25, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // and
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x25, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // and
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x25, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // and
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // and
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // and
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // and
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // and
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // and
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // and
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // and
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x20, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // and
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x21, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // and
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x21, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // and
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x21, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // and
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x22, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // and
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x23, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // and
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x23, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // and
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x23, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // and
    .{ .en = .rvm, .ops = .{ .r32, .r32, .rm32, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf2, 0, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // andn
    .{ .en = .rvm, .ops = .{ .r64, .r64, .rm64, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf2, 0, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // andn
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x55, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // andnpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x55, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // andnps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x54, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // andpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x54, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // andps
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x63, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // arpl
    .{ .en = .rmv, .ops = .{ .r32, .rm32, .r32, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf7, 0, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // bextr
    .{ .en = .rmv, .ops = .{ .r64, .rm64, .r64, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf7, 0, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // bextr
    .{ .en = .rmi, .ops = .{ .r32, .rm32, .imm32, .none }, .len = 2, .opc = .{ 0x0a, 0x10, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // bextr
    .{ .en = .rmi, .ops = .{ .r64, .rm64, .imm32, .none }, .len = 2, .opc = .{ 0x0a, 0x10, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .code64 }, // bextr
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w0, .only = .any }, // blcfill
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w1, .only = .code64 }, // blcfill
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x02, 0, 0, 0 }, .ext = 6, .mode = .xop_128_w0, .only = .any }, // blci
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x02, 0, 0, 0 }, .ext = 6, .mode = .xop_128_w1, .only = .code64 }, // blci
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 5, .mode = .xop_128_w0, .only = .any }, // blcic
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 5, .mode = .xop_128_w1, .only = .code64 }, // blcic
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x02, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w0, .only = .any }, // blcmsk
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x02, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w1, .only = .code64 }, // blcmsk
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 3, .mode = .xop_128_w0, .only = .any }, // blcs
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 3, .mode = .xop_128_w1, .only = .code64 }, // blcs
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0d, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendpd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0c, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendps
    .{ .en = .rm0, .ops = .{ .xmm, .xmm_m128, .xmm0, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x15, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x15, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvpd
    .{ .en = .rm0, .ops = .{ .xmm, .xmm_m128, .xmm0, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x14, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x14, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvps
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 2, .mode = .xop_128_w0, .only = .any }, // blsfill
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 2, .mode = .xop_128_w1, .only = .code64 }, // blsfill
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 3, .mode = .vex_lz_w0, .only = .any }, // blsi
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 3, .mode = .vex_lz_w1, .only = .any }, // blsi
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 6, .mode = .xop_128_w0, .only = .any }, // blsic
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 6, .mode = .xop_128_w1, .only = .code64 }, // blsic
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 2, .mode = .vex_lz_w0, .only = .any }, // blsmsk
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 2, .mode = .vex_lz_w1, .only = .any }, // blsmsk
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 1, .mode = .vex_lz_w0, .only = .any }, // blsr
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 1, .mode = .vex_lz_w1, .only = .any }, // blsr
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 1, .opc = .{ 0x62, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // bound
    .{ .en = .rm, .ops = .{ .r16, .m, .none, .none }, .len = 1, .opc = .{ 0x62, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .code32 }, // bound
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbc, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // bsf
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbc, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // bsf
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbc, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // bsf
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbd, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // bsr
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbd, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // bsr
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbd, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // bsr
    .{ .en = .o, .ops = .{ .r32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // bswap
    .{ .en = .o, .ops = .{ .r64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // bswap
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa3, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // bt
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // bt
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa3, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // bt
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // bt
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // bt
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // bt
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbb, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // btc
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbb, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // btc
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbb, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // btc
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // btc
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // btc
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // btc
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb3, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // btr
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // btr
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb3, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // btr
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 6, .mode = .short, .only = .any }, // btr
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // btr
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 6, .mode = .long, .only = .any }, // btr
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xab, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // bts
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xab, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // bts
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xab, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // bts
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 5, .mode = .short, .only = .any }, // bts
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // bts
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xba, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // bts
    .{ .en = .rmv, .ops = .{ .r32, .rm32, .r32, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf5, 0, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // bzhi
    .{ .en = .rmv, .ops = .{ .r64, .rm64, .r64, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf5, 0, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // bzhi
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .code32 }, // call
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .code64 }, // call
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 2, .mode = .short, .only = .any }, // call
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x98, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cbw
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x99, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cdq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x98, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cdqe
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xca, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // clac
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xf8, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // clc
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xfc, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cld
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x1c, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cldemote
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // clflush
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xae, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // clflushopt
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xdd, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // clgi
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xfa, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cli
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // clrssbsy
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x06, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // clts
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xee, 0 }, .ext = 0, .mode = .none, .only = .any }, // clui
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xae, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // clwb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xfc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // clzero
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xf5, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmc
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmova
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmova
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmova
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovae
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovae
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovae
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovb
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovb
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovb
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovbe
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovbe
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovbe
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovc
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovc
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovc
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmove
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmove
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmove
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4f, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovg
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovg
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4f, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovg
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4d, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovge
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4d, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovge
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4d, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovge
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4c, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovl
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4c, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovl
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4c, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovl
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4e, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovle
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovle
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4e, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovle
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovna
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovna
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovna
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnae
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnae
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnae
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnb
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnb
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnb
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnbe
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnbe
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnbe
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnc
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnc
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x43, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnc
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovne
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovne
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovne
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4e, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovng
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovng
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4e, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovng
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4c, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnge
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4c, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnge
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4c, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnge
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4d, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnl
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4d, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnl
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4d, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnl
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4f, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnle
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnle
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4f, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnle
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x41, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovno
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x41, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovno
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x41, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovno
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnp
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnp
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnp
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x49, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovns
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x49, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovns
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x49, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovns
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovnz
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovnz
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovnz
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x40, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovo
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x40, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovo
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x40, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovo
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovp
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovp
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovp
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovpe
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovpe
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovpe
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovpo
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovpo
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovpo
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x48, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovs
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x48, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovs
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x48, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovs
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmovz
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmovz
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmovz
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x3c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmp
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x3d, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmp
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x3d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmp
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x3d, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmp
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // cmp
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // cmp
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // cmp
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // cmp
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // cmp
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // cmp
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // cmp
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x38, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmp
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x39, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmp
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x39, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmp
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x39, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmp
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x3a, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmp
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x3b, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmp
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x3b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmp
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x3b, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmp
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe3, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpaexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe3, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpaexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe7, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpaxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe7, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpaxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe6, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpbexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe6, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpbexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe2, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpbxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe2, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpbxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe4, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe4, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xed, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpgexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xed, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpgexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xef, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpgxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xef, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpgxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xee, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmplexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xee, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmplexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xec, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmplxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xec, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmplxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe7, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnbexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe7, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnbexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe3, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnbxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe3, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnbxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe5, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe5, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xef, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnlexadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xef, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnlexadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xed, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnlxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xed, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnlxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe1, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnoxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe1, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnoxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xeb, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnpxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xeb, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnpxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe9, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnsxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe9, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnsxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe5, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpnzxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe5, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpnzxadd
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpoxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpoxadd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmppd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xc2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpps
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xea, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmppxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xea, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmppxadd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa6, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpsb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa7, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpsd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m64, .imm8, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpsd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa7, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmpsq
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m32, .imm8, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa7, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmpsw
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe8, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpsxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe8, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpsxadd
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpxchg
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb1, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmpxchg
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpxchg
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb1, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmpxchg
    .{ .en = .m, .ops = .{ .m128, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // cmpxchg16b
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // cmpxchg8b
    .{ .en = .mrv, .ops = .{ .m32, .r32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe4, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // cmpzxadd
    .{ .en = .mrv, .ops = .{ .m64, .r64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xe4, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // cmpzxadd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // comisd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // comiss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cpuid
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x99, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cqo
    .{ .en = .rm, .ops = .{ .r32, .rm8, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf0, 0 }, .ext = 0, .mode = .none, .only = .any }, // crc32
    .{ .en = .rm, .ops = .{ .r32, .rm16, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf1, 0 }, .ext = 0, .mode = .short, .only = .any }, // crc32
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf1, 0 }, .ext = 0, .mode = .none, .only = .any }, // crc32
    .{ .en = .rm, .ops = .{ .r64, .rm8, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf0, 0 }, .ext = 0, .mode = .long, .only = .any }, // crc32
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf1, 0 }, .ext = 0, .mode = .long, .only = .any }, // crc32
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtdq2pd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtdq2ps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtpd2dq
    .{ .en = .rm, .ops = .{ .mm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtpd2pi
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtpd2ps
    .{ .en = .rm, .ops = .{ .xmm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtpi2pd
    .{ .en = .rm, .ops = .{ .xmm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtpi2ps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5b, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtps2dq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtps2pd
    .{ .en = .rm, .ops = .{ .mm, .xmm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2d, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtps2pi
    .{ .en = .rm, .ops = .{ .r32, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtsd2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cvtsd2si
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtsd2ss
    .{ .en = .rm, .ops = .{ .xmm, .rm32, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtsi2sd
    .{ .en = .rm, .ops = .{ .xmm, .rm64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cvtsi2sd
    .{ .en = .rm, .ops = .{ .xmm, .rm32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtsi2ss
    .{ .en = .rm, .ops = .{ .xmm, .rm64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cvtsi2ss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtss2sd
    .{ .en = .rm, .ops = .{ .r32, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvtss2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cvtss2si
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvttpd2dq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvttpd2pi
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5b, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvttps2dq
    .{ .en = .rm, .ops = .{ .mm, .xmm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2c, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvttps2pi
    .{ .en = .rm, .ops = .{ .r32, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvttsd2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cvttsd2si
    .{ .en = .rm, .ops = .{ .r32, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cvttss2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cvttss2si
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x99, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cwd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x98, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cwde
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x27, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // daa
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x27, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // das
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xfe, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // dec
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 1, .mode = .short, .only = .any }, // dec
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // dec
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // dec
    .{ .en = .o, .ops = .{ .r16, .none, .none, .none }, .len = 1, .opc = .{ 0x48, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .code32 }, // dec
    .{ .en = .o, .ops = .{ .r32, .none, .none, .none }, .len = 1, .opc = .{ 0x48, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // dec
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xf6, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // div
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 6, .mode = .short, .only = .any }, // div
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // div
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 6, .mode = .long, .only = .any }, // div
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // divpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // divps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // divsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // divss
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x41, 0 }, .ext = 0, .mode = .none, .only = .any }, // dppd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x40, 0 }, .ext = 0, .mode = .none, .only = .any }, // dpps
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x77, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // emms
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xcf, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // encls
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd7, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // enclu
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // enclv
    .{ .en = .rm, .ops = .{ .r32, .r32, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xfa, 0 }, .ext = 0, .mode = .none, .only = .any }, // encodekey128
    .{ .en = .rm, .ops = .{ .r32, .r32, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xfb, 0 }, .ext = 0, .mode = .none, .only = .any }, // encodekey256
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x1e, 0xfb, 0 }, .ext = 0, .mode = .none, .only = .any }, // endbr32
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x1e, 0xfa, 0 }, .ext = 0, .mode = .none, .only = .any }, // endbr64
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf8, 0 }, .ext = 0, .mode = .none, .only = .any }, // enqcmd
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf8, 0 }, .ext = 0, .mode = .none, .only = .any }, // enqcmd
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf8, 0 }, .ext = 0, .mode = .none, .only = .any }, // enqcmds
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf8, 0 }, .ext = 0, .mode = .none, .only = .any }, // enqcmds
    .{ .en = .ii, .ops = .{ .imm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc8, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // enter
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x01, 0xca, 0 }, .ext = 0, .mode = .none, .only = .any }, // erets
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xca, 0 }, .ext = 0, .mode = .none, .only = .any }, // eretu
    .{ .en = .mri, .ops = .{ .rm32, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x17, 0 }, .ext = 0, .mode = .none, .only = .any }, // extractps
    .{ .en = .mii, .ops = .{ .xmm, .imm8, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x78, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // extrq
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x79, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // extrq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // f2xm1
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xe1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fabs
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fadd
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fadd
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fadd
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xdc, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fadd
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xde, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // faddp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xde, 0xc1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // faddp
    .{ .en = .m, .ops = .{ .m80, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // fbld
    .{ .en = .m, .ops = .{ .m80, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // fbstp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xe0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fchs
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xe2, 0, 0, 0 }, .ext = 0, .mode = .wait, .only = .any }, // fclex
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xda, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmovb
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xda, 0xd0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmovbe
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xda, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmove
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmovnb
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xd0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmovnbe
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmovne
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xd8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmovnu
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xda, 0xd8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcmovu
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // fcom
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // fcom
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xd0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcom
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xd1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcom
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomi
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomi
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xf1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomi
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdf, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomip
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdf, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomip
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdf, 0xf1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomip
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // fcomp
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // fcomp
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xd8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xd9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcomp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xde, 0xd9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcompp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xff, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fcos
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf6, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdecstp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // fdiv
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // fdiv
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdiv
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xdc, 0xf8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdiv
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xde, 0xf8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdivp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xde, 0xf9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdivp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fdivr
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fdivr
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xf8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdivr
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xdc, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdivr
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xde, 0xf0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdivrp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xde, 0xf1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fdivrp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // femms
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdd, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ffree
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdf, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ffreep
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fiadd
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fiadd
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // ficom
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // ficom
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // ficomp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // ficomp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // fidiv
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // fidiv
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fidivr
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fidivr
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fild
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xdb, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fild
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // fild
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fimul
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fimul
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf7, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fincstp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xe3, 0, 0, 0 }, .ext = 0, .mode = .wait, .only = .any }, // finit
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // fist
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xdb, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // fist
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // fistp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xdb, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // fistp
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fistp
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fisttp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xdb, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fisttp
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fisttp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // fisub
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // fisub
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xda, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // fisubr
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xde, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // fisubr
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fld
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fld
    .{ .en = .m, .ops = .{ .m80, .none, .none, .none }, .len = 1, .opc = .{ 0xdb, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // fld
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fld
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fld1
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // fldcw
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // fldenv
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xea, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fldl2e
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xe9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fldl2t
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xec, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fldlg2
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xed, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fldln2
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xeb, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fldpi
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xee, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fldz
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fmul
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fmul
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fmul
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xdc, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fmul
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xde, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fmulp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xde, 0xc9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fmulp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xe2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fnclex
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xe3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fninit
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xd0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fnop
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // fnsave
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fnstcw
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // fnstenv
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fnstsw
    .{ .en = .m, .ops = .{ .ax, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // fnstsw
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fpatan
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fprem
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fprem1
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fptan
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xfc, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // frndint
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // frstor
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 6, .mode = .wait, .only = .any }, // fsave
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xfd, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fscale
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xfe, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsin
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xfb, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsincos
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xfa, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsqrt
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // fst
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // fst
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdd, 0xd0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fst
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 7, .mode = .wait, .only = .any }, // fstcw
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 6, .mode = .wait, .only = .any }, // fstenv
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd9, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // fstp
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // fstp
    .{ .en = .m, .ops = .{ .m80, .none, .none, .none }, .len = 1, .opc = .{ 0xdb, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // fstp
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdd, 0xd8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fstp
    .{ .en = .m, .ops = .{ .m16, .none, .none, .none }, .len = 1, .opc = .{ 0xdd, 0, 0, 0, 0 }, .ext = 7, .mode = .wait, .only = .any }, // fstsw
    .{ .en = .m, .ops = .{ .ax, .none, .none, .none }, .len = 1, .opc = .{ 0xdf, 0, 0, 0, 0 }, .ext = 4, .mode = .wait, .only = .any }, // fstsw
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // fsub
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // fsub
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xe0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsub
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xdc, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsub
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xde, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsubp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xde, 0xe9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsubp
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 1, .opc = .{ 0xd8, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // fsubr
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 1, .opc = .{ 0xdc, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // fsubr
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xd8, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsubr
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xdc, 0xe0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsubr
    .{ .en = .oz, .ops = .{ .st, .st0, .none, .none }, .len = 2, .opc = .{ 0xde, 0xe0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsubrp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xde, 0xe1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fsubrp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xe4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ftst
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdd, 0xe0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucom
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdd, 0xe1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucom
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomi
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomi
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdb, 0xe9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomi
    .{ .en = .zo, .ops = .{ .st0, .st, .none, .none }, .len = 2, .opc = .{ 0xdf, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomip
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdf, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomip
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdf, 0xe9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomip
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xdd, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xdd, 0xe9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucomp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xda, 0xe9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fucompp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fwait
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xe5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fxam
    .{ .en = .o, .ops = .{ .st, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xc8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fxch
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xc9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fxch
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // fxrstor
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // fxrstor64
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fxsave
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // fxsave64
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fxtract
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fyl2x
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xd9, 0xf9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // fyl2xp1
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x37, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // getsec
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xcf, 0 }, .ext = 0, .mode = .none, .only = .any }, // gf2p8affineinvqb
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xce, 0 }, .ext = 0, .mode = .none, .only = .any }, // gf2p8affineqb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xcf, 0 }, .ext = 0, .mode = .none, .only = .any }, // gf2p8mulb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // haddpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x7c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // haddps
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xf4, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // hlt
    .{ .en = .ia, .ops = .{ .imm8, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x3a, 0xf0, 0 }, .ext = 0, .mode = .none, .only = .any }, // hreset
    .{ .en = .ia, .ops = .{ .imm8, .eax, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x3a, 0xf0, 0 }, .ext = 0, .mode = .none, .only = .any }, // hreset
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // hsubpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x7d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // hsubps
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xf6, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // idiv
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // idiv
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // idiv
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // idiv
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xf6, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // imul
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 5, .mode = .short, .only = .any }, // imul
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // imul
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // imul
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xaf, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // imul
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xaf, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // imul
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xaf, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // imul
    .{ .en = .rmi, .ops = .{ .r16, .rm16, .imm8s, .none }, .len = 1, .opc = .{ 0x6b, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // imul
    .{ .en = .rmi, .ops = .{ .r32, .rm32, .imm8s, .none }, .len = 1, .opc = .{ 0x6b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // imul
    .{ .en = .rmi, .ops = .{ .r64, .rm64, .imm8s, .none }, .len = 1, .opc = .{ 0x6b, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // imul
    .{ .en = .rmi, .ops = .{ .r16, .rm16, .imm16, .none }, .len = 1, .opc = .{ 0x69, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // imul
    .{ .en = .rmi, .ops = .{ .r32, .rm32, .imm32, .none }, .len = 1, .opc = .{ 0x69, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // imul
    .{ .en = .rmi, .ops = .{ .r64, .rm64, .imm32s, .none }, .len = 1, .opc = .{ 0x69, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // imul
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0xe4, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // in
    .{ .en = .zi, .ops = .{ .ax, .imm8, .none, .none }, .len = 1, .opc = .{ 0xe5, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // in
    .{ .en = .zi, .ops = .{ .eax, .imm8, .none, .none }, .len = 1, .opc = .{ 0xe5, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // in
    .{ .en = .z, .ops = .{ .al, .dx, .none, .none }, .len = 1, .opc = .{ 0xec, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // in
    .{ .en = .z, .ops = .{ .ax, .dx, .none, .none }, .len = 1, .opc = .{ 0xed, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // in
    .{ .en = .z, .ops = .{ .eax, .dx, .none, .none }, .len = 1, .opc = .{ 0xed, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // in
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xfe, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // inc
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // inc
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // inc
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // inc
    .{ .en = .o, .ops = .{ .r16, .none, .none, .none }, .len = 1, .opc = .{ 0x40, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .code32 }, // inc
    .{ .en = .o, .ops = .{ .r32, .none, .none, .none }, .len = 1, .opc = .{ 0x40, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // inc
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // incsspd
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // incsspq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x6c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // insb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x6d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // insd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m32, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x21, 0 }, .ext = 0, .mode = .none, .only = .any }, // insertps
    .{ .en = .rmii, .ops = .{ .xmm, .xmm, .imm8, .imm8 }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x78, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // insertq
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x79, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // insertq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x6d, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // insw
    .{ .en = .i, .ops = .{ .imm8, .none, .none, .none }, .len = 1, .opc = .{ 0xcd, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // int
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xf1, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // int1
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcc, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // int3
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xce, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // into
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x08, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // invd
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x80, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // invept
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x80, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // invept
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // invlpg
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xdf, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // invlpga
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xfe, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // invlpgb
    .{ .en = .rm, .ops = .{ .r32, .m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x82, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // invpcid
    .{ .en = .rm, .ops = .{ .r64, .m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x82, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // invpcid
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x81, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // invvpid
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x81, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // invvpid
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcf, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // iret
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcf, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // iretd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcf, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // iretl
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcf, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // iretq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcf, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // iretw
    .{ .en = .d, .ops = .{ .rel8, .none, .none, .none }, .len = 1, .opc = .{ 0xe3, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .code32 }, // jcxz
    .{ .en = .d, .ops = .{ .rel8, .none, .none, .none }, .len = 1, .opc = .{ 0xe3, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // jecxz
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .code64 }, // jmp
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .code32 }, // jmp
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // jmp
    .{ .en = .d, .ops = .{ .rel8, .none, .none, .none }, .len = 1, .opc = .{ 0xe3, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // jrcxz
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x4a, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kaddb
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x4a, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kaddd
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kaddq
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x4a, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kaddw
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x41, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kandb
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x41, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kandd
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x42, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kandnb
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x42, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kandnd
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kandnq
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x42, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kandnw
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x41, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kandq
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x41, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kandw
    .{ .en = .rm, .ops = .{ .k, .k_m8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x90, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovb
    .{ .en = .mr, .ops = .{ .m8, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x91, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovb
    .{ .en = .rm, .ops = .{ .k, .r32, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x92, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovb
    .{ .en = .rm, .ops = .{ .r32, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x93, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovb
    .{ .en = .rm, .ops = .{ .k, .k_m32, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x90, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kmovd
    .{ .en = .mr, .ops = .{ .m32, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x91, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kmovd
    .{ .en = .rm, .ops = .{ .k, .r32, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x92, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovd
    .{ .en = .rm, .ops = .{ .r32, .k, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x93, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovd
    .{ .en = .rm, .ops = .{ .k, .k_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x90, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kmovq
    .{ .en = .mr, .ops = .{ .m64, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x91, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kmovq
    .{ .en = .rm, .ops = .{ .k, .r64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x92, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // kmovq
    .{ .en = .rm, .ops = .{ .r64, .k, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x93, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .code64 }, // kmovq
    .{ .en = .rm, .ops = .{ .k, .k_m16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x90, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovw
    .{ .en = .mr, .ops = .{ .m16, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x91, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovw
    .{ .en = .rm, .ops = .{ .k, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x92, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovw
    .{ .en = .rm, .ops = .{ .r32, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x93, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kmovw
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x44, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // knotb
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x44, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // knotd
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // knotq
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x44, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // knotw
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x45, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // korb
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x45, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kord
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // korq
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x98, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kortestb
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x98, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kortestd
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x98, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kortestq
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x98, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kortestw
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x45, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // korw
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x32, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kshiftlb
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x33, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kshiftld
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x33, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kshiftlq
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x32, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kshiftlw
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x30, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kshiftrb
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x31, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // kshiftrd
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x31, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kshiftrq
    .{ .en = .rmi, .ops = .{ .k, .k, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x30, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // kshiftrw
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x99, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // ktestb
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x99, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // ktestd
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x99, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // ktestq
    .{ .en = .rm, .ops = .{ .k, .k, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x99, 0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // ktestw
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x4b, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kunpckbw
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kunpckdq
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x4b, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kunpckwd
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x46, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kxnorb
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x46, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kxnord
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kxnorq
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x46, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kxnorw
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x47, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kxorb
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x47, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kxord
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // kxorq
    .{ .en = .rvm, .ops = .{ .k, .k, .k, .none }, .len = 2, .opc = .{ 0x0f, 0x47, 0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // kxorw
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9f, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lahf
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x02, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lar
    .{ .en = .rm, .ops = .{ .r32, .r32_m16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x02, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lar
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // lcall
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .code64 }, // lcallq
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xf0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lddqu
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // ldmxcsr
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 1, .opc = .{ 0xc5, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // lds
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x49, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // ldtilecfg
    .{ .en = .rm, .ops = .{ .r16, .m, .none, .none }, .len = 1, .opc = .{ 0x8d, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lea
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 1, .opc = .{ 0x8d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lea
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 1, .opc = .{ 0x8d, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // lea
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xc9, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // leave
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 1, .opc = .{ 0xc4, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // les
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0xae, 0xe8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lfence
    .{ .en = .rm, .ops = .{ .r16, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb4, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lfs
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lfs
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb4, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // lfs
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // lgdt
    .{ .en = .rm, .ops = .{ .r16, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb5, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lgs
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lgs
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb5, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // lgs
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // lidt
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // ljmp
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .code64 }, // ljmpq
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // lldt
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 2, .opc = .{ 0x09, 0x12, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // llwpcb
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 2, .opc = .{ 0x09, 0x12, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .code64 }, // llwpcb
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // lmsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xdc, 0 }, .ext = 0, .mode = .none, .only = .any }, // loadiwkey
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .eax, .xmm0 }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xdc, 0 }, .ext = 0, .mode = .none, .only = .any }, // loadiwkey
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xac, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lodsb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xad, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lodsd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xad, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // lodsq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xad, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lodsw
    .{ .en = .d, .ops = .{ .rel8, .none, .none, .none }, .len = 1, .opc = .{ 0xe2, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // loop
    .{ .en = .d, .ops = .{ .rel8, .none, .none, .none }, .len = 1, .opc = .{ 0xe1, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // loope
    .{ .en = .d, .ops = .{ .rel8, .none, .none, .none }, .len = 1, .opc = .{ 0xe0, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // loopne
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcb, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lret
    .{ .en = .i, .ops = .{ .imm16, .none, .none, .none }, .len = 1, .opc = .{ 0xca, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lret
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcb, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // lretq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcb, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lretw
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x03, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lsl
    .{ .en = .rm, .ops = .{ .r32, .r32_m16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x03, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lsl
    .{ .en = .rm, .ops = .{ .r64, .r32_m16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x03, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lsl
    .{ .en = .rm, .ops = .{ .r16, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb2, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lss
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lss
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb2, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // lss
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // ltr
    .{ .en = .vmi, .ops = .{ .r32, .rm32, .imm32, .none }, .len = 2, .opc = .{ 0x0a, 0x12, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // lwpins
    .{ .en = .vmi, .ops = .{ .r64, .rm32, .imm32, .none }, .len = 2, .opc = .{ 0x0a, 0x12, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .code64 }, // lwpins
    .{ .en = .vmi, .ops = .{ .r32, .rm32, .imm32, .none }, .len = 2, .opc = .{ 0x0a, 0x12, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w0, .only = .any }, // lwpval
    .{ .en = .vmi, .ops = .{ .r64, .rm32, .imm32, .none }, .len = 2, .opc = .{ 0x0a, 0x12, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w1, .only = .code64 }, // lwpval
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbd, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lzcnt
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbd, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lzcnt
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbd, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // lzcnt
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf7, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // maskmovdqu
    .{ .en = .rm, .ops = .{ .mm, .mm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf7, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // maskmovq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // maxpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // maxps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // maxsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // maxss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0xae, 0xf0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mfence
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // minpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5d, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // minps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // minsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // minss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // monitor
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xfa, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // monitorx
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x88, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x89, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x89, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x89, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x8a, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x8b, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x8b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x8b, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .mr, .ops = .{ .rm16, .sreg, .none, .none }, .len = 1, .opc = .{ 0x8c, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .mr, .ops = .{ .r32_m16, .sreg, .none, .none }, .len = 1, .opc = .{ 0x8c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .mr, .ops = .{ .r64_m16, .sreg, .none, .none }, .len = 1, .opc = .{ 0x8c, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .rm, .ops = .{ .sreg, .rm16, .none, .none }, .len = 1, .opc = .{ 0x8e, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .rm, .ops = .{ .sreg, .r32_m16, .none, .none }, .len = 1, .opc = .{ 0x8e, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .rm, .ops = .{ .sreg, .r64_m16, .none, .none }, .len = 1, .opc = .{ 0x8e, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .fd, .ops = .{ .al, .moffs, .none, .none }, .len = 1, .opc = .{ 0xa0, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .fd, .ops = .{ .ax, .moffs, .none, .none }, .len = 1, .opc = .{ 0xa1, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .fd, .ops = .{ .eax, .moffs, .none, .none }, .len = 1, .opc = .{ 0xa1, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .fd, .ops = .{ .rax, .moffs, .none, .none }, .len = 1, .opc = .{ 0xa1, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .td, .ops = .{ .moffs, .al, .none, .none }, .len = 1, .opc = .{ 0xa2, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .td, .ops = .{ .moffs, .ax, .none, .none }, .len = 1, .opc = .{ 0xa3, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .td, .ops = .{ .moffs, .eax, .none, .none }, .len = 1, .opc = .{ 0xa3, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .td, .ops = .{ .moffs, .rax, .none, .none }, .len = 1, .opc = .{ 0xa3, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .oi, .ops = .{ .r8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xb0, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .oi, .ops = .{ .r16, .imm16, .none, .none }, .len = 1, .opc = .{ 0xb8, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .oi, .ops = .{ .r32, .imm32, .none, .none }, .len = 1, .opc = .{ 0xb8, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .oi, .ops = .{ .r64, .imm64, .none, .none }, .len = 1, .opc = .{ 0xb8, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc6, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0xc7, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // mov
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0xc7, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mov
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0xc7, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // mov
    .{ .en = .mr, .ops = .{ .r32, .cr, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x20, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // mov
    .{ .en = .mr, .ops = .{ .r64, .cr, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x20, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // mov
    .{ .en = .rm, .ops = .{ .cr, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x22, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // mov
    .{ .en = .rm, .ops = .{ .cr, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x22, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // mov
    .{ .en = .mr, .ops = .{ .r32, .dr, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x21, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // mov
    .{ .en = .mr, .ops = .{ .r64, .dr, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x21, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // mov
    .{ .en = .rm, .ops = .{ .dr, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x23, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // mov
    .{ .en = .rm, .ops = .{ .dr, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x23, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // mov
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x28, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movapd
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x29, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movapd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x28, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movaps
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x29, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movaps
    .{ .en = .rm, .ops = .{ .r16, .m16, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // movbe
    .{ .en = .rm, .ops = .{ .r32, .m32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movbe
    .{ .en = .rm, .ops = .{ .r64, .m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movbe
    .{ .en = .mr, .ops = .{ .m16, .r16, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf1, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // movbe
    .{ .en = .mr, .ops = .{ .m32, .r32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf1, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movbe
    .{ .en = .mr, .ops = .{ .m64, .r64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf1, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movbe
    .{ .en = .rm, .ops = .{ .xmm, .rm32, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movd
    .{ .en = .mr, .ops = .{ .rm32, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movd
    .{ .en = .rm, .ops = .{ .mm, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x6e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movd
    .{ .en = .mr, .ops = .{ .rm32, .mm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x7e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movd
    .{ .en = .rm, .ops = .{ .xmm, .rm64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6e, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movd
    .{ .en = .mr, .ops = .{ .rm64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7e, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movd
    .{ .en = .rm, .ops = .{ .mm, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x6e, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movd
    .{ .en = .mr, .ops = .{ .rm64, .mm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x7e, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movddup
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf8, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // movdir64b
    .{ .en = .rm, .ops = .{ .r64, .m, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf8, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // movdir64b
    .{ .en = .mr, .ops = .{ .m32, .r32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movdiri
    .{ .en = .mr, .ops = .{ .m64, .r64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf9, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movdiri
    .{ .en = .rm, .ops = .{ .mm, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xd6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movdq2q
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movdqa
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movdqa
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x6f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movdqu
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x7f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movdqu
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x12, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movhlps
    .{ .en = .rm, .ops = .{ .xmm, .m64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x16, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movhpd
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x17, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movhpd
    .{ .en = .rm, .ops = .{ .xmm, .m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x16, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movhps
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x17, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movhps
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x16, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movlhps
    .{ .en = .rm, .ops = .{ .xmm, .m64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movlpd
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x13, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movlpd
    .{ .en = .rm, .ops = .{ .xmm, .m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x12, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movlps
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x13, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movlps
    .{ .en = .rm, .ops = .{ .r32, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x50, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movmskpd
    .{ .en = .rm, .ops = .{ .r64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x50, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movmskpd
    .{ .en = .rm, .ops = .{ .r32, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x50, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movmskps
    .{ .en = .rm, .ops = .{ .r64, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x50, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movmskps
    .{ .en = .mr, .ops = .{ .m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe7, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movntdq
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2a, 0 }, .ext = 0, .mode = .none, .only = .any }, // movntdqa
    .{ .en = .mr, .ops = .{ .m32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movnti
    .{ .en = .mr, .ops = .{ .m64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc3, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movnti
    .{ .en = .mr, .ops = .{ .m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2b, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movntpd
    .{ .en = .mr, .ops = .{ .m128, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movntps
    .{ .en = .mr, .ops = .{ .m64, .mm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe7, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movntq
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2b, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movntsd
    .{ .en = .mr, .ops = .{ .m32, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2b, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movntss
    .{ .en = .rm, .ops = .{ .xmm, .rm64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6e, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movq
    .{ .en = .mr, .ops = .{ .rm64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7e, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x7e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movq
    .{ .en = .mr, .ops = .{ .xmm_m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x6f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movq
    .{ .en = .mr, .ops = .{ .mm_m64, .mm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x7f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movq
    .{ .en = .rm, .ops = .{ .mm, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x6e, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movq
    .{ .en = .mr, .ops = .{ .rm64, .mm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x7e, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movq
    .{ .en = .rm, .ops = .{ .xmm, .mm, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xd6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movq2dq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa4, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movsb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa5, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movsd
    .{ .en = .mr, .ops = .{ .xmm_m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x16, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movshdup
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movsldup
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa5, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movsq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movss
    .{ .en = .mr, .ops = .{ .xmm_m32, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa5, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // movsw
    .{ .en = .rm, .ops = .{ .r16, .rm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbe, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // movsx
    .{ .en = .rm, .ops = .{ .r32, .rm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbe, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movsx
    .{ .en = .rm, .ops = .{ .r64, .rm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbe, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movsx
    .{ .en = .rm, .ops = .{ .r32, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbf, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movsx
    .{ .en = .rm, .ops = .{ .r64, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xbf, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movsx
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x63, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // movsxd
    .{ .en = .rm, .ops = .{ .r64, .rm32, .none, .none }, .len = 1, .opc = .{ 0x63, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // movsxd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movupd
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movupd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x10, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movups
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x11, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movups
    .{ .en = .rm, .ops = .{ .r16, .rm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb6, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // movzx
    .{ .en = .rm, .ops = .{ .r32, .rm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb6, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movzx
    .{ .en = .rm, .ops = .{ .r64, .rm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb6, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movzx
    .{ .en = .rm, .ops = .{ .r32, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb7, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // movzx
    .{ .en = .rm, .ops = .{ .r64, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb7, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // movzx
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x42, 0 }, .ext = 0, .mode = .none, .only = .any }, // mpsadbw
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xf6, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // mul
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // mul
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // mul
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // mul
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x59, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mulpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x59, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mulps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x59, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mulsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x59, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mulss
    .{ .en = .rvm, .ops = .{ .r32, .r32, .rm32, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf6, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // mulx
    .{ .en = .rvm, .ops = .{ .r64, .r64, .rm64, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf6, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // mulx
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mwait
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xfb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // mwaitx
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xf6, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // neg
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 3, .mode = .short, .only = .any }, // neg
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // neg
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .any }, // neg
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x90, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // nop
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x1f, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // nop
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x1f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // nop
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x1f, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // nop
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 1, .opc = .{ 0xf6, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // not
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 2, .mode = .short, .only = .any }, // not
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // not
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 2, .mode = .long, .only = .any }, // not
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x0c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // or
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x0d, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // or
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x0d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // or
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x0d, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // or
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // or
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 1, .mode = .short, .only = .any }, // or
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // or
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // or
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 1, .mode = .short, .only = .any }, // or
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // or
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // or
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x08, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // or
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x09, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // or
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x09, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // or
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x09, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // or
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x0a, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // or
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x0b, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // or
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x0b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // or
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x0b, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // or
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x56, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // orpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x56, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // orps
    .{ .en = .i, .ops = .{ .imm8, .al, .none, .none }, .len = 1, .opc = .{ 0xe6, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // out
    .{ .en = .i, .ops = .{ .imm8, .ax, .none, .none }, .len = 1, .opc = .{ 0xe7, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // out
    .{ .en = .i, .ops = .{ .imm8, .eax, .none, .none }, .len = 1, .opc = .{ 0xe7, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // out
    .{ .en = .z, .ops = .{ .dx, .al, .none, .none }, .len = 1, .opc = .{ 0xee, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // out
    .{ .en = .z, .ops = .{ .dx, .ax, .none, .none }, .len = 1, .opc = .{ 0xef, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // out
    .{ .en = .z, .ops = .{ .dx, .eax, .none, .none }, .len = 1, .opc = .{ 0xef, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // out
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x6e, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // outsb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x6f, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // outsd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x6f, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // outsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x1c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pabsb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1c, 0 }, .ext = 0, .mode = .none, .only = .any }, // pabsb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x1e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pabsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1e, 0 }, .ext = 0, .mode = .none, .only = .any }, // pabsd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x1d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pabsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1d, 0 }, .ext = 0, .mode = .none, .only = .any }, // pabsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6b, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // packssdw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x6b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // packssdw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x63, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // packsswb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x63, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // packsswb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2b, 0 }, .ext = 0, .mode = .none, .only = .any }, // packusdw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x67, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // packuswb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x67, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // packuswb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xfc, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfe, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xfe, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd4, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xec, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddsb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xec, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddsb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xed, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xed, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddusb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xdc, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddusb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdd, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddusw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xdd, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddusw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfd, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xfd, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // paddw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0f, 0 }, .ext = 0, .mode = .none, .only = .any }, // palignr
    .{ .en = .rmi, .ops = .{ .mm, .mm_m64, .imm8, .none }, .len = 3, .opc = .{ 0x0f, 0x3a, 0x0f, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // palignr
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pand
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xdb, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pand
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdf, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pandn
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xdf, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pandn
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0xf3, 0x90, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pause
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pavgb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pavgb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 191, .mode = .now, .only = .any }, // pavgusb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pavgw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe3, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pavgw
    .{ .en = .rm0, .ops = .{ .xmm, .xmm_m128, .xmm0, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x10, 0 }, .ext = 0, .mode = .none, .only = .any }, // pblendvb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x10, 0 }, .ext = 0, .mode = .none, .only = .any }, // pblendvb
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0e, 0 }, .ext = 0, .mode = .none, .only = .any }, // pblendw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x44, 0 }, .ext = 0, .mode = .none, .only = .any }, // pclmulqdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x74, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpeqb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x74, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpeqb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x76, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpeqd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x76, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpeqd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x29, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpeqq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x75, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpeqw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x75, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpeqw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x61, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpestri
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x60, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpestrm
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x64, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpgtb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x64, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpgtb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x66, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpgtd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x66, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpgtd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x37, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpgtq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x65, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpgtw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x65, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpgtw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x63, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpistri
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x62, 0 }, .ext = 0, .mode = .none, .only = .any }, // pcmpistrm
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc5, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pconfig
    .{ .en = .rvm, .ops = .{ .r32, .r32, .rm32, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf5, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // pdep
    .{ .en = .rvm, .ops = .{ .r64, .r64, .rm64, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf5, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // pdep
    .{ .en = .rvm, .ops = .{ .r32, .r32, .rm32, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf5, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // pext
    .{ .en = .rvm, .ops = .{ .r64, .r64, .rm64, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf5, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // pext
    .{ .en = .mri, .ops = .{ .r32_m8, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x14, 0 }, .ext = 0, .mode = .none, .only = .any }, // pextrb
    .{ .en = .mri, .ops = .{ .rm32, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x16, 0 }, .ext = 0, .mode = .none, .only = .any }, // pextrd
    .{ .en = .mri, .ops = .{ .rm64, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x16, 0 }, .ext = 0, .mode = .long, .only = .any }, // pextrq
    .{ .en = .rmi, .ops = .{ .r32, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc5, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pextrw
    .{ .en = .mri, .ops = .{ .r32_m16, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x15, 0 }, .ext = 0, .mode = .none, .only = .any }, // pextrw
    .{ .en = .rmi, .ops = .{ .r32, .mm, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xc5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pextrw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 29, .mode = .now, .only = .any }, // pf2id
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 28, .mode = .now, .only = .any }, // pf2iw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 174, .mode = .now, .only = .any }, // pfacc
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 158, .mode = .now, .only = .any }, // pfadd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 176, .mode = .now, .only = .any }, // pfcmpeq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 144, .mode = .now, .only = .any }, // pfcmpge
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 160, .mode = .now, .only = .any }, // pfcmpgt
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 164, .mode = .now, .only = .any }, // pfmax
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 148, .mode = .now, .only = .any }, // pfmin
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 180, .mode = .now, .only = .any }, // pfmul
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 138, .mode = .now, .only = .any }, // pfnacc
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 142, .mode = .now, .only = .any }, // pfpnacc
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 150, .mode = .now, .only = .any }, // pfrcp
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 166, .mode = .now, .only = .any }, // pfrcpit1
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 182, .mode = .now, .only = .any }, // pfrcpit2
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 167, .mode = .now, .only = .any }, // pfrsqit1
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 151, .mode = .now, .only = .any }, // pfrsqrt
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 154, .mode = .now, .only = .any }, // pfsub
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 170, .mode = .now, .only = .any }, // pfsubr
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x02, 0 }, .ext = 0, .mode = .none, .only = .any }, // phaddd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x02, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // phaddd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x03, 0 }, .ext = 0, .mode = .none, .only = .any }, // phaddsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x03, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // phaddsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x01, 0 }, .ext = 0, .mode = .none, .only = .any }, // phaddw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x01, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // phaddw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x41, 0 }, .ext = 0, .mode = .none, .only = .any }, // phminposuw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x06, 0 }, .ext = 0, .mode = .none, .only = .any }, // phsubd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x06, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // phsubd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x07, 0 }, .ext = 0, .mode = .none, .only = .any }, // phsubsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x07, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // phsubsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x05, 0 }, .ext = 0, .mode = .none, .only = .any }, // phsubw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x05, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // phsubw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 13, .mode = .now, .only = .any }, // pi2fd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 12, .mode = .now, .only = .any }, // pi2fw
    .{ .en = .rmi, .ops = .{ .xmm, .r32_m8, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x20, 0 }, .ext = 0, .mode = .none, .only = .any }, // pinsrb
    .{ .en = .rmi, .ops = .{ .xmm, .rm32, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x22, 0 }, .ext = 0, .mode = .none, .only = .any }, // pinsrd
    .{ .en = .rmi, .ops = .{ .xmm, .rm64, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x22, 0 }, .ext = 0, .mode = .long, .only = .any }, // pinsrq
    .{ .en = .rmi, .ops = .{ .xmm, .r32_m16, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc4, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pinsrw
    .{ .en = .rmi, .ops = .{ .mm, .r32_m16, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xc4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pinsrw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x04, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaddubsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x04, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaddubsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf5, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaddwd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaddwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3c, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxsb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3d, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xee, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xee, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xde, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxub
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xde, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxub
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3f, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxud
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3e, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmaxuw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x38, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminsb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x39, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xea, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xea, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xda, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminub
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xda, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminub
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3b, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminud
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3a, 0 }, .ext = 0, .mode = .none, .only = .any }, // pminuw
    .{ .en = .rm, .ops = .{ .r32, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd7, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovmskb
    .{ .en = .rm, .ops = .{ .r64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd7, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovmskb
    .{ .en = .rm, .ops = .{ .r32, .mm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd7, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovmskb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x21, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovsxbd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x22, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovsxbq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x20, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovsxbw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x25, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovsxdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x23, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovsxwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x24, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovsxwq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x31, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovzxbd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x32, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovzxbq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x30, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovzxbw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x35, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovzxdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x33, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovzxwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x34, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmovzxwq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x28, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmuldq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0b, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmulhrsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x0b, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmulhrsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 183, .mode = .now, .only = .any }, // pmulhrw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe4, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmulhuw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmulhuw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe5, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmulhw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmulhw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x40, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmulld
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd5, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmullw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmullw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf4, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmuludq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pmuludq
    .{ .en = .o, .ops = .{ .r16, .none, .none, .none }, .len = 1, .opc = .{ 0x58, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // pop
    .{ .en = .o, .ops = .{ .r64, .none, .none, .none }, .len = 1, .opc = .{ 0x58, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // pop
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0x8f, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // pop
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0x8f, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // pop
    .{ .en = .o, .ops = .{ .r32, .none, .none, .none }, .len = 1, .opc = .{ 0x58, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pop
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0x8f, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pop
    .{ .en = .z, .ops = .{ .fs, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pop
    .{ .en = .z, .ops = .{ .gs, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pop
    .{ .en = .z, .ops = .{ .es, .none, .none, .none }, .len = 1, .opc = .{ 0x07, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pop
    .{ .en = .z, .ops = .{ .ss, .none, .none, .none }, .len = 1, .opc = .{ 0x17, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pop
    .{ .en = .z, .ops = .{ .ds, .none, .none, .none }, .len = 1, .opc = .{ 0x1f, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pop
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x61, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // popa
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x61, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // popad
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x61, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // popal
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xb8, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // popcnt
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xb8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // popcnt
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xb8, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // popcnt
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // popf
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // popfd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // popfq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9d, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // popfw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xeb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // por
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xeb, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // por
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0d, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // prefetch
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x18, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .code64 }, // prefetchit0
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x18, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .code64 }, // prefetchit1
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x18, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // prefetchnta
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x18, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // prefetcht0
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x18, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // prefetcht1
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x18, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // prefetcht2
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0d, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // prefetchw
    .{ .en = .m, .ops = .{ .m8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0d, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // prefetchwt1
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psadbw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf6, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psadbw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x00, 0 }, .ext = 0, .mode = .none, .only = .any }, // pshufb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x00, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pshufb
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pshufd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pshufhw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pshuflw
    .{ .en = .rmi, .ops = .{ .mm, .mm_m64, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0x70, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pshufw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x08, 0 }, .ext = 0, .mode = .none, .only = .any }, // psignb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x08, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psignb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0a, 0 }, .ext = 0, .mode = .none, .only = .any }, // psignd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x0a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psignd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x09, 0 }, .ext = 0, .mode = .none, .only = .any }, // psignw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x09, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psignw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pslld
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // pslld
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pslld
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x72, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // pslld
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // pslldq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf3, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psllq
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // psllq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psllq
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x73, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // psllq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf1, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psllw
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // psllw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psllw
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x71, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // psllw
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xff, 0 }, .ext = 0, .mode = .none, .only = .any }, // psmash
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrad
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // psrad
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrad
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x72, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // psrad
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe1, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psraw
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // psraw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psraw
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x71, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // psraw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrld
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // psrld
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrld
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x72, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // psrld
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // psrldq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd3, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrlq
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // psrlq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd3, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrlq
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x73, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // psrlq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd1, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrlw
    .{ .en = .mi, .ops = .{ .xmm, .imm8, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // psrlw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psrlw
    .{ .en = .mi, .ops = .{ .mm, .imm8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x71, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // psrlw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfa, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xfa, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xfb, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubsb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubsb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubsw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xe9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubusb
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubusb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubusw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xd9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubusw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xf9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // psubw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0f, 0, 0, 0 }, .ext = 187, .mode = .now, .only = .any }, // pswapd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x17, 0 }, .ext = 0, .mode = .none, .only = .any }, // ptest
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // ptwrite
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 4, .mode = .long, .only = .code64 }, // ptwrite
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x68, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckhbw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x68, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckhbw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6a, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckhdq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x6a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckhdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6d, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckhqdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x69, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckhwd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x69, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckhwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x60, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpcklbw
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x60, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpcklbw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x62, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckldq
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x62, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpckldq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpcklqdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x61, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpcklwd
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x61, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // punpcklwd
    .{ .en = .o, .ops = .{ .r16, .none, .none, .none }, .len = 1, .opc = .{ 0x50, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // push
    .{ .en = .o, .ops = .{ .r64, .none, .none, .none }, .len = 1, .opc = .{ 0x50, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // push
    .{ .en = .o, .ops = .{ .r32, .none, .none, .none }, .len = 1, .opc = .{ 0x50, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // push
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 6, .mode = .short, .only = .any }, // push
    .{ .en = .m, .ops = .{ .rm64, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .code64 }, // push
    .{ .en = .m, .ops = .{ .rm32, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .code32 }, // push
    .{ .en = .i, .ops = .{ .imm8s, .none, .none, .none }, .len = 1, .opc = .{ 0x6a, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // push
    .{ .en = .i, .ops = .{ .imm32s, .none, .none, .none }, .len = 1, .opc = .{ 0x68, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // push
    .{ .en = .i, .ops = .{ .imm32, .none, .none, .none }, .len = 1, .opc = .{ 0x68, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // push
    .{ .en = .z, .ops = .{ .fs, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // push
    .{ .en = .z, .ops = .{ .gs, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xa8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // push
    .{ .en = .z, .ops = .{ .es, .none, .none, .none }, .len = 1, .opc = .{ 0x06, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // push
    .{ .en = .z, .ops = .{ .cs, .none, .none, .none }, .len = 1, .opc = .{ 0x0e, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // push
    .{ .en = .z, .ops = .{ .ss, .none, .none, .none }, .len = 1, .opc = .{ 0x16, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // push
    .{ .en = .z, .ops = .{ .ds, .none, .none, .none }, .len = 1, .opc = .{ 0x1e, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // push
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x60, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pusha
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x60, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pushad
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x60, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pushal
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pushf
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // pushfd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // pushfq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9c, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // pushfw
    .{ .en = .i, .ops = .{ .imm8s, .none, .none, .none }, .len = 1, .opc = .{ 0x6a, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // pushw
    .{ .en = .i, .ops = .{ .imm16, .none, .none, .none }, .len = 1, .opc = .{ 0x68, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // pushw
    .{ .en = .o, .ops = .{ .r16, .none, .none, .none }, .len = 1, .opc = .{ 0x50, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // pushw
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 6, .mode = .short, .only = .any }, // pushw
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x01, 0xff, 0 }, .ext = 0, .mode = .none, .only = .any }, // pvalidate
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xef, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pxor
    .{ .en = .rm, .ops = .{ .mm, .mm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xef, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // pxor
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // rcl
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // rcl
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // rcl
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 2, .mode = .short, .only = .any }, // rcl
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 2, .mode = .short, .only = .any }, // rcl
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 2, .mode = .short, .only = .any }, // rcl
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // rcl
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 2, .mode = .long, .only = .any }, // rcl
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // rcl
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 2, .mode = .long, .only = .any }, // rcl
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // rcl
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 2, .mode = .long, .only = .any }, // rcl
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x53, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rcpps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x53, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rcpss
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // rcr
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // rcr
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // rcr
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 3, .mode = .short, .only = .any }, // rcr
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 3, .mode = .short, .only = .any }, // rcr
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 3, .mode = .short, .only = .any }, // rcr
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // rcr
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .any }, // rcr
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // rcr
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .any }, // rcr
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // rcr
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .any }, // rcr
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdfsbase
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // rdfsbase
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // rdgsbase
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // rdgsbase
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x32, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdmsr
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x01, 0xc6, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdmsrlist
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xc7, 0, 0 }, .ext = 7, .mode = .none, .only = .code32 }, // rdpid
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xc7, 0, 0 }, .ext = 7, .mode = .none, .only = .code64 }, // rdpid
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xee, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdpkru
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x33, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdpmc
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xfd, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdpru
    .{ .en = .m, .ops = .{ .r16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 6, .mode = .short, .only = .any }, // rdrand
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // rdrand
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 6, .mode = .long, .only = .any }, // rdrand
    .{ .en = .m, .ops = .{ .r16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // rdseed
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // rdseed
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // rdseed
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x1e, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // rdsspd
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x1e, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // rdsspq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x31, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdtsc
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xf9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rdtscp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xc3, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ret
    .{ .en = .i, .ops = .{ .imm16, .none, .none, .none }, .len = 1, .opc = .{ 0xc2, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ret
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcb, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // retf
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xcb, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // retfq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xc3, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // retw
    .{ .en = .i, .ops = .{ .imm16, .none, .none, .none }, .len = 1, .opc = .{ 0xc2, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // retw
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xfe, 0 }, .ext = 0, .mode = .none, .only = .any }, // rmpadjust
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xfd, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // rmpquery
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x01, 0xfe, 0 }, .ext = 0, .mode = .none, .only = .any }, // rmpupdate
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rol
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rol
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rol
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // rol
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // rol
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // rol
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rol
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // rol
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rol
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // rol
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rol
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // rol
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // ror
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // ror
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // ror
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 1, .mode = .short, .only = .any }, // ror
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 1, .mode = .short, .only = .any }, // ror
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 1, .mode = .short, .only = .any }, // ror
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // ror
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // ror
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // ror
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // ror
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // ror
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // ror
    .{ .en = .rmi, .ops = .{ .r32, .rm32, .imm8, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x3a, 0xf0, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // rorx
    .{ .en = .rmi, .ops = .{ .r64, .rm64, .imm8, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x3a, 0xf0, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // rorx
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x09, 0 }, .ext = 0, .mode = .none, .only = .any }, // roundpd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x08, 0 }, .ext = 0, .mode = .none, .only = .any }, // roundps
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m64, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0b, 0 }, .ext = 0, .mode = .none, .only = .any }, // roundsd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m32, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0a, 0 }, .ext = 0, .mode = .none, .only = .any }, // roundss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xaa, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rsm
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x52, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rsqrtps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x52, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // rsqrtss
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x01, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // rstorssp
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9e, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sahf
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // sal
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // sal
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // sal
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // sal
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // sal
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // sal
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // sal
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // sal
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // sal
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // sal
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // sal
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // sal
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xd6, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // salc
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // sar
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // sar
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // sar
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // sar
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // sar
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // sar
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // sar
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // sar
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // sar
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 7, .mode = .short, .only = .any }, // sar
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // sar
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 7, .mode = .long, .only = .any }, // sar
    .{ .en = .rmv, .ops = .{ .r32, .rm32, .r32, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf7, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // sarx
    .{ .en = .rmv, .ops = .{ .r64, .rm64, .r64, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xf7, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // sarx
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xea, 0 }, .ext = 0, .mode = .none, .only = .any }, // saveprevssp
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x1c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sbb
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x1d, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // sbb
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x1d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sbb
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x1d, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // sbb
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // sbb
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 3, .mode = .short, .only = .any }, // sbb
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // sbb
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .any }, // sbb
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 3, .mode = .short, .only = .any }, // sbb
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // sbb
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .any }, // sbb
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x18, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sbb
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x19, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // sbb
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x19, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sbb
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x19, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // sbb
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x1a, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sbb
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x1b, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // sbb
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x1b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sbb
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x1b, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // sbb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xae, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // scasb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xaf, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // scasd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xaf, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // scasq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xaf, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // scasw
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x01, 0xcf, 0 }, .ext = 0, .mode = .none, .only = .any }, // seamcall
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x01, 0xce, 0 }, .ext = 0, .mode = .none, .only = .any }, // seamops
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x01, 0xcd, 0 }, .ext = 0, .mode = .none, .only = .any }, // seamret
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xc7, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // senduipi
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xe8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // serialize
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x97, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // seta
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x93, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setae
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x92, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setb
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x96, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setbe
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x92, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setc
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x94, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sete
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setg
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9d, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setge
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9c, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setl
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setle
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x96, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setna
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x92, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnae
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x93, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnb
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x97, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnbe
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x93, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnc
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x95, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setne
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setng
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9c, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnge
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9d, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnl
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9f, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnle
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x91, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setno
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnp
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x99, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setns
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x95, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setnz
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x90, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // seto
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setp
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9a, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setpe
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x9b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setpo
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x98, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sets
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xe8, 0 }, .ext = 0, .mode = .none, .only = .any }, // setssbsy
    .{ .en = .m, .ops = .{ .rm8, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x94, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // setz
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0xae, 0xf8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sfence
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sgdt
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sgdtq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xc9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha1msg1
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xca, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha1msg2
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xc8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha1nexte
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0x0f, 0x3a, 0xcc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha1rnds4
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xcc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha256msg1
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xcd, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha256msg2
    .{ .en = .rm0, .ops = .{ .xmm, .xmm_m128, .xmm0, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xcb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha256rnds2
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xcb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sha256rnds2
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // shl
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // shl
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // shl
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // shl
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // shl
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // shl
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // shl
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // shl
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // shl
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // shl
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // shl
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // shl
    .{ .en = .mri, .ops = .{ .rm16, .r16, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xa4, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // shld
    .{ .en = .mrc, .ops = .{ .rm16, .r16, .cl, .none }, .len = 2, .opc = .{ 0x0f, 0xa5, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // shld
    .{ .en = .mri, .ops = .{ .rm32, .r32, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xa4, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // shld
    .{ .en = .mri, .ops = .{ .rm64, .r64, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xa4, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // shld
    .{ .en = .mrc, .ops = .{ .rm32, .r32, .cl, .none }, .len = 2, .opc = .{ 0x0f, 0xa5, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // shld
    .{ .en = .mrc, .ops = .{ .rm64, .r64, .cl, .none }, .len = 2, .opc = .{ 0x0f, 0xa5, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // shld
    .{ .en = .rmv, .ops = .{ .r32, .rm32, .r32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf7, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // shlx
    .{ .en = .rmv, .ops = .{ .r64, .rm64, .r64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf7, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // shlx
    .{ .en = .m1, .ops = .{ .rm8, .unity, .none, .none }, .len = 1, .opc = .{ 0xd0, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // shr
    .{ .en = .m1, .ops = .{ .rm16, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 5, .mode = .short, .only = .any }, // shr
    .{ .en = .m1, .ops = .{ .rm32, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // shr
    .{ .en = .m1, .ops = .{ .rm64, .unity, .none, .none }, .len = 1, .opc = .{ 0xd1, 0, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // shr
    .{ .en = .mc, .ops = .{ .rm8, .cl, .none, .none }, .len = 1, .opc = .{ 0xd2, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // shr
    .{ .en = .mc, .ops = .{ .rm16, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 5, .mode = .short, .only = .any }, // shr
    .{ .en = .mc, .ops = .{ .rm32, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // shr
    .{ .en = .mc, .ops = .{ .rm64, .cl, .none, .none }, .len = 1, .opc = .{ 0xd3, 0, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // shr
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc0, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // shr
    .{ .en = .mi, .ops = .{ .rm16, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 5, .mode = .short, .only = .any }, // shr
    .{ .en = .mi, .ops = .{ .rm32, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // shr
    .{ .en = .mi, .ops = .{ .rm64, .imm8, .none, .none }, .len = 1, .opc = .{ 0xc1, 0, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // shr
    .{ .en = .mri, .ops = .{ .rm16, .r16, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xac, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // shrd
    .{ .en = .mrc, .ops = .{ .rm16, .r16, .cl, .none }, .len = 2, .opc = .{ 0x0f, 0xad, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // shrd
    .{ .en = .mri, .ops = .{ .rm32, .r32, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xac, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // shrd
    .{ .en = .mri, .ops = .{ .rm64, .r64, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xac, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // shrd
    .{ .en = .mrc, .ops = .{ .rm32, .r32, .cl, .none }, .len = 2, .opc = .{ 0x0f, 0xad, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // shrd
    .{ .en = .mrc, .ops = .{ .rm64, .r64, .cl, .none }, .len = 2, .opc = .{ 0x0f, 0xad, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // shrd
    .{ .en = .rmv, .ops = .{ .r32, .rm32, .r32, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf7, 0 }, .ext = 0, .mode = .vex_lz_w0, .only = .any }, // shrx
    .{ .en = .rmv, .ops = .{ .r64, .rm64, .r64, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xf7, 0 }, .ext = 0, .mode = .vex_lz_w1, .only = .any }, // shrx
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // shufpd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xc6, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // shufps
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // sidt
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // sidtq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xde, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // skinit
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sldt
    .{ .en = .m, .ops = .{ .r16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // sldt
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sldt
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // sldt
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 2, .opc = .{ 0x09, 0x12, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w0, .only = .any }, // slwpcb
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 2, .opc = .{ 0x09, 0x12, 0, 0, 0 }, .ext = 1, .mode = .xop_128_w1, .only = .code64 }, // slwpcb
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 4, .mode = .short, .only = .any }, // smsw
    .{ .en = .m, .ops = .{ .r32_m16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // smsw
    .{ .en = .m, .ops = .{ .r64_m16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x01, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .any }, // smsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x51, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sqrtpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x51, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sqrtps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x51, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sqrtsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x51, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sqrtss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xcb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // stac
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xf9, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // stc
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xfd, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // std
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xdc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // stgi
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xfb, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sti
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // stmxcsr
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xaa, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // stosb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xab, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // stosd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xab, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // stosq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xab, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // stosw
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // str
    .{ .en = .m, .ops = .{ .r16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 1, .mode = .short, .only = .any }, // str
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // str
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .code64 }, // str
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x49, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // sttilecfg
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xef, 0 }, .ext = 0, .mode = .none, .only = .any }, // stui
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x2c, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sub
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x2d, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // sub
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x2d, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sub
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x2d, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // sub
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // sub
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 5, .mode = .short, .only = .any }, // sub
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // sub
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // sub
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 5, .mode = .short, .only = .any }, // sub
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // sub
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .any }, // sub
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x28, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sub
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x29, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // sub
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x29, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sub
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x29, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // sub
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x2a, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sub
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x2b, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // sub
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x2b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sub
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x2b, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // sub
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // subpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5c, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // subps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // subsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5c, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // subss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xf8, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // swapgs
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x05, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // syscall
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x34, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sysenter
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x35, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sysexit
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x35, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sysexitl
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x35, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // sysexitq
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x07, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // sysret
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x07, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // sysretl
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x07, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .code64 }, // sysretq
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 7, .mode = .xop_128_w0, .only = .any }, // t1mskc
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 7, .mode = .xop_128_w1, .only = .code64 }, // t1mskc
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x6c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tcmmimfp16ps
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x6c, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tcmmrlfp16ps
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x01, 0xcc, 0 }, .ext = 0, .mode = .none, .only = .any }, // tdcall
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x5c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tdpbf16ps
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x5e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tdpbssd
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x5e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tdpbsud
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x5e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tdpbusd
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x5e, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tdpbuud
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x5c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tdpfp16ps
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0xa8, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // test
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0xa9, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // test
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0xa9, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // test
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0xa9, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // test
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0xf6, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // test
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // test
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // test
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0xf7, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // test
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x84, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // test
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x85, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // test
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x85, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // test
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x85, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // test
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xed, 0 }, .ext = 0, .mode = .none, .only = .any }, // testui
    .{ .en = .rm, .ops = .{ .tmm, .msib, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x4b, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tileloadd
    .{ .en = .rm, .ops = .{ .tmm, .msib, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x4a, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tileloaddrs
    .{ .en = .rm, .ops = .{ .tmm, .msib, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x4a, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tileloaddrst1
    .{ .en = .rm, .ops = .{ .tmm, .msib, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x4b, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tileloaddt1
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0x0f, 0x38, 0x49, 0xc0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tilerelease
    .{ .en = .mr, .ops = .{ .msib, .tmm, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x4b, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tilestored
    .{ .en = .r, .ops = .{ .tmm, .none, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x49, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tilezero
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xff, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // tlbsync
    .{ .en = .rmv, .ops = .{ .tmm, .tmm, .tmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x48, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .code64 }, // tmmultf32ps
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xae, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // tpause
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbc, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // tzcnt
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // tzcnt
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbc, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // tzcnt
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 4, .mode = .xop_128_w0, .only = .any }, // tzmsk
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x01, 0, 0, 0 }, .ext = 4, .mode = .xop_128_w1, .only = .code64 }, // tzmsk
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2e, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ucomisd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2e, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ucomiss
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xff, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ud0
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ud1
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ud2
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x0b, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ud2a
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb9, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // ud2b
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xec, 0 }, .ext = 0, .mode = .none, .only = .any }, // uiret
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // umonitor
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xae, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // umwait
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x15, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // unpckhpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x15, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // unpckhps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x14, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // unpcklpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x14, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // unpcklps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x58, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaddpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x58, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaddpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x58, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaddps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x58, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaddps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x58, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vaddsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x58, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vaddss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaddsubpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaddsubpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xd0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaddsubps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xd0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaddsubps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xde, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaesdec
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xde, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaesdec
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdf, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaesdeclast
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdf, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaesdeclast
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdc, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaesenc
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdc, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaesenc
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdd, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaesenclast
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdd, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vaesenclast
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xdb, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaesimc
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xdf, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vaeskeygenassist
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x55, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vandnpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x55, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vandnpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x55, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vandnps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x55, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vandnps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x54, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vandpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x54, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vandpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x54, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vandps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x54, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vandps
    .{ .en = .rm, .ops = .{ .xmm, .m16, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xb1, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vbcstnebf162ps
    .{ .en = .rm, .ops = .{ .ymm, .m16, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xb1, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbcstnebf162ps
    .{ .en = .rm, .ops = .{ .xmm, .m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb1, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vbcstnesh2ps
    .{ .en = .rm, .ops = .{ .ymm, .m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb1, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbcstnesh2ps
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0d, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vblendpd
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0d, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vblendpd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0c, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vblendps
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0c, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vblendps
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x4b, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vblendvpd
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x4b, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vblendvpd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x4a, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vblendvps
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x4a, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vblendvps
    .{ .en = .rm, .ops = .{ .ymm, .m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1a, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbroadcastf128
    .{ .en = .rm, .ops = .{ .ymm, .m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x5a, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbroadcasti128
    .{ .en = .rm, .ops = .{ .ymm, .m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x19, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbroadcastsd
    .{ .en = .rm, .ops = .{ .ymm, .xmm, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x19, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbroadcastsd
    .{ .en = .rm, .ops = .{ .xmm, .m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x18, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vbroadcastss
    .{ .en = .rm, .ops = .{ .ymm, .m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x18, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbroadcastss
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x18, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vbroadcastss
    .{ .en = .rm, .ops = .{ .ymm, .xmm, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x18, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vbroadcastss
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcmppd
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcmppd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x0f, 0xc2, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcmpps
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 2, .opc = .{ 0x0f, 0xc2, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcmpps
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m64, .imm8 }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vcmpsd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m32, .imm8 }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vcmpss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2f, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vcomisd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2f, 0, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vcomiss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvtdq2pd
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvtdq2pd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5b, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvtdq2ps
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5b, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvtdq2ps
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xb0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vcvtneebf162ps
    .{ .en = .rm, .ops = .{ .ymm, .m256, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xb0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vcvtneebf162ps
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vcvtneeph2ps
    .{ .en = .rm, .ops = .{ .ymm, .m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vcvtneeph2ps
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xb0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vcvtneobf162ps
    .{ .en = .rm, .ops = .{ .ymm, .m256, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xb0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vcvtneobf162ps
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xb0, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vcvtneoph2ps
    .{ .en = .rm, .ops = .{ .ymm, .m256, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xb0, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vcvtneoph2ps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x72, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vcvtneps2bf16
    .{ .en = .rm, .ops = .{ .xmm, .ymm_m256, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x72, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vcvtneps2bf16
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvtpd2dq
    .{ .en = .rm, .ops = .{ .xmm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvtpd2dq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5a, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvtpd2ps
    .{ .en = .rm, .ops = .{ .xmm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5a, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvtpd2ps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x13, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vcvtph2ps
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x13, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vcvtph2ps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5b, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvtps2dq
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5b, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvtps2dq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5a, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvtps2pd
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x5a, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvtps2pd
    .{ .en = .mri, .ops = .{ .xmm_m64, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x1d, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vcvtps2ph
    .{ .en = .mri, .ops = .{ .xmm_m128, .ymm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x1d, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vcvtps2ph
    .{ .en = .rm, .ops = .{ .r32, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vcvtsd2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vcvtsd2si
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5a, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vcvtsd2ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .rm32, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vcvtsi2sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .rm64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vcvtsi2sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .rm32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vcvtsi2ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .rm64, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2a, 0, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vcvtsi2ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5a, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vcvtss2sd
    .{ .en = .rm, .ops = .{ .r32, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vcvtss2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2d, 0, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vcvtss2si
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvttpd2dq
    .{ .en = .rm, .ops = .{ .xmm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe6, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvttpd2dq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5b, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vcvttps2dq
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5b, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vcvttps2dq
    .{ .en = .rm, .ops = .{ .r32, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vcvttsd2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vcvttsd2si
    .{ .en = .rm, .ops = .{ .r32, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vcvttss2si
    .{ .en = .rm, .ops = .{ .r64, .xmm_m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x2c, 0, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vcvttss2si
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5e, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vdivpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5e, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vdivpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x5e, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vdivps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x5e, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vdivps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5e, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vdivsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5e, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vdivss
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x41, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vdppd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x40, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vdpps
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x40, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vdpps
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // verr
    .{ .en = .m, .ops = .{ .rm16, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x00, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // verw
    .{ .en = .mri, .ops = .{ .xmm_m128, .ymm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x19, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vextractf128
    .{ .en = .mri, .ops = .{ .xmm_m128, .ymm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x39, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vextracti128
    .{ .en = .mri, .ops = .{ .rm32, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x17, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vextractps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x98, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmadd132pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x98, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmadd132pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x98, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmadd132ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x98, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmadd132ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x99, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmadd132sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x99, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmadd132ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa8, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmadd213pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa8, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmadd213pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa8, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmadd213ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa8, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmadd213ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa9, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmadd213sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa9, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmadd213ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb8, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmadd231pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb8, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmadd231pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb8, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmadd231ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb8, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmadd231ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb9, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmadd231sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb9, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmadd231ss
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x69, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmaddpd
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x69, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmaddpd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x69, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmaddpd
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x69, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmaddpd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x68, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmaddps
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x68, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmaddps
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x68, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmaddps
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x68, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmaddps
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m64 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6b, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmaddsd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m64, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6b, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmaddsd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m32 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6a, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmaddss
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m32, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6a, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmaddss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x96, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmaddsub132pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x96, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmaddsub132pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x96, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmaddsub132ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x96, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmaddsub132ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa6, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmaddsub213pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa6, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmaddsub213pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa6, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmaddsub213ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa6, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmaddsub213ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb6, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmaddsub231pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb6, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmaddsub231pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb6, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmaddsub231ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb6, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmaddsub231ps
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5d, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmaddsubpd
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5d, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmaddsubpd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5d, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmaddsubpd
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5d, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmaddsubpd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5c, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmaddsubps
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5c, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmaddsubps
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmaddsubps
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmaddsubps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9a, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsub132pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9a, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsub132pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9a, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsub132ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9a, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsub132ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9b, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmsub132sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9b, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmsub132ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xaa, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsub213pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xaa, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsub213pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xaa, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsub213ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xaa, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsub213ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xab, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmsub213sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xab, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmsub213ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xba, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsub231pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xba, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsub231pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xba, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsub231ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xba, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsub231ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbb, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmsub231sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbb, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmsub231ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x97, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsubadd132pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x97, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsubadd132pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x97, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsubadd132ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x97, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsubadd132ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa7, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsubadd213pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa7, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsubadd213pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa7, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsubadd213ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xa7, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsubadd213ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb7, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsubadd231pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb7, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsubadd231pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb7, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsubadd231ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb7, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsubadd231ps
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5f, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsubaddpd
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5f, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsubaddpd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5f, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsubaddpd
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5f, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsubaddpd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5e, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsubaddps
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5e, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsubaddps
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsubaddps
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x5e, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsubaddps
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6d, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsubpd
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6d, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsubpd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6d, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsubpd
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6d, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsubpd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6c, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfmsubps
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6c, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfmsubps
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfmsubps
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfmsubps
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m64 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6f, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmsubsd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m64, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6f, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmsubsd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m32 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6e, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfmsubss
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m32, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x6e, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfmsubss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9c, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmadd132pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9c, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmadd132pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmadd132ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmadd132ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9d, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmadd132sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9d, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmadd132ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xac, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmadd213pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xac, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmadd213pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xac, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmadd213ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xac, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmadd213ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xad, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmadd213sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xad, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmadd213ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbc, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmadd231pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbc, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmadd231pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbc, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmadd231ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbc, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmadd231ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbd, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmadd231sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbd, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmadd231ss
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x79, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmaddpd
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x79, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmaddpd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x79, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmaddpd
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x79, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmaddpd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x78, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmaddps
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x78, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmaddps
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x78, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmaddps
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x78, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmaddps
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m64 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7b, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmaddsd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m64, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7b, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmaddsd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m32 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7a, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmaddss
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m32, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7a, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmaddss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9e, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmsub132pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9e, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmsub132pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmsub132ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9e, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmsub132ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9f, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmsub132sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x9f, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmsub132ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xae, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmsub213pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xae, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmsub213pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xae, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmsub213ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xae, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmsub213ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xaf, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmsub213sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xaf, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmsub213ss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbe, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmsub231pd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbe, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmsub231pd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbe, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmsub231ps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbe, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmsub231ps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbf, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmsub231sd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xbf, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmsub231ss
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7d, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmsubpd
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7d, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmsubpd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7d, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmsubpd
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7d, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmsubpd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7c, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vfnmsubps
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7c, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vfnmsubps
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vfnmsubps
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vfnmsubps
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m64 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7f, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmsubsd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m64, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7f, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmsubsd
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m32 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7e, 0 }, .ext = 0, .mode = .vex_lig_w1, .only = .any }, // vfnmsubss
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m32, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x7e, 0 }, .ext = 0, .mode = .vex_lig_w0, .only = .any }, // vfnmsubss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0x81, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vfrczpd
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x09, 0x81, 0, 0, 0 }, .ext = 0, .mode = .xop_256_w0, .only = .any }, // vfrczpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0x80, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vfrczps
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x09, 0x80, 0, 0, 0 }, .ext = 0, .mode = .xop_256_w0, .only = .any }, // vfrczps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 2, .opc = .{ 0x09, 0x83, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vfrczsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 2, .opc = .{ 0x09, 0x82, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vfrczss
    .{ .en = .rmv, .ops = .{ .xmm, .vx64, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x92, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vgatherdpd
    .{ .en = .rmv, .ops = .{ .ymm, .vx64, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x92, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vgatherdpd
    .{ .en = .rmv, .ops = .{ .xmm, .vx32, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x92, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vgatherdps
    .{ .en = .rmv, .ops = .{ .ymm, .vy32, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x92, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vgatherdps
    .{ .en = .rmv, .ops = .{ .xmm, .vx64, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x93, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vgatherqpd
    .{ .en = .rmv, .ops = .{ .ymm, .vy64, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x93, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vgatherqpd
    .{ .en = .rmv, .ops = .{ .xmm, .vx32, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x93, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vgatherqps
    .{ .en = .rmv, .ops = .{ .xmm, .vy32, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x93, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vgatherqps
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xcf, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vgf2p8affineinvqb
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xcf, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vgf2p8affineinvqb
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xce, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vgf2p8affineqb
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xce, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vgf2p8affineqb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xcf, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vgf2p8mulb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xcf, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vgf2p8mulb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7c, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vhaddpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7c, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vhaddpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x7c, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vhaddps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x7c, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vhaddps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7d, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vhsubpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7d, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vhsubpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x7d, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vhsubps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x7d, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vhsubps
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x18, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vinsertf128
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x38, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vinserti128
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m32, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x21, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vinsertps
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xf0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vlddqu
    .{ .en = .rm, .ops = .{ .ymm, .m256, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xf0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vlddqu
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 2, .mode = .vex_lz_wig, .only = .any }, // vldmxcsr
    .{ .en = .rm, .ops = .{ .xmm, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf7, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmaskmovdqu
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2d, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vmaskmovpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2d, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vmaskmovpd
    .{ .en = .mvr, .ops = .{ .m128, .xmm, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2f, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vmaskmovpd
    .{ .en = .mvr, .ops = .{ .m256, .ymm, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2f, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vmaskmovpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vmaskmovps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vmaskmovps
    .{ .en = .mvr, .ops = .{ .m128, .xmm, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vmaskmovps
    .{ .en = .mvr, .ops = .{ .m256, .ymm, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2e, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vmaskmovps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5f, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmaxpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5f, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmaxpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x5f, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmaxps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x5f, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmaxps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5f, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmaxsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5f, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmaxss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc1, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmcall
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc7, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // vmclear
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd4, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmfunc
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xd9, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmgexit
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5d, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vminpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5d, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vminpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x5d, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vminps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x5d, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vminps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5d, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vminsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5d, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vminss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmlaunch
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xda, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmload
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd9, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmmcall
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x28, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovapd
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x29, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovapd
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x28, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovapd
    .{ .en = .mr, .ops = .{ .ymm_m256, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x29, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovapd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x28, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovaps
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x29, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovaps
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x28, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovaps
    .{ .en = .mr, .ops = .{ .ymm_m256, .ymm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x29, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovaps
    .{ .en = .rm, .ops = .{ .xmm, .rm32, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6e, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vmovd
    .{ .en = .mr, .ops = .{ .rm32, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7e, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vmovd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovddup
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovddup
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6f, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovdqa
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7f, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovdqa
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6f, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovdqa
    .{ .en = .mr, .ops = .{ .ymm_m256, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7f, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovdqa
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x6f, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovdqu
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x7f, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovdqu
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x6f, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovdqu
    .{ .en = .mr, .ops = .{ .ymm_m256, .ymm, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x7f, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovdqu
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm, .none }, .len = 2, .opc = .{ 0x0f, 0x12, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovhlps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m64, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x16, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovhpd
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x17, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovhpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m64, .none }, .len = 2, .opc = .{ 0x0f, 0x16, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovhps
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x17, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovhps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm, .none }, .len = 2, .opc = .{ 0x0f, 0x16, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovlhps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m64, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovlpd
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x13, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovlpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m64, .none }, .len = 2, .opc = .{ 0x0f, 0x12, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovlps
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x13, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovlps
    .{ .en = .rm, .ops = .{ .r32, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x50, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovmskpd
    .{ .en = .rm, .ops = .{ .r64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x50, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovmskpd
    .{ .en = .rm, .ops = .{ .r32, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x50, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovmskpd
    .{ .en = .rm, .ops = .{ .r64, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x50, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovmskpd
    .{ .en = .rm, .ops = .{ .r32, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x50, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovmskps
    .{ .en = .rm, .ops = .{ .r64, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x50, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovmskps
    .{ .en = .rm, .ops = .{ .r32, .ymm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x50, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovmskps
    .{ .en = .rm, .ops = .{ .r64, .ymm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x50, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovmskps
    .{ .en = .mr, .ops = .{ .m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe7, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovntdq
    .{ .en = .mr, .ops = .{ .m256, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe7, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovntdq
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2a, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovntdqa
    .{ .en = .rm, .ops = .{ .ymm, .m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2a, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovntdqa
    .{ .en = .mr, .ops = .{ .m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2b, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovntpd
    .{ .en = .mr, .ops = .{ .m256, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2b, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovntpd
    .{ .en = .mr, .ops = .{ .m128, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2b, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovntps
    .{ .en = .mr, .ops = .{ .m256, .ymm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2b, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovntps
    .{ .en = .rm, .ops = .{ .xmm, .rm64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6e, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vmovq
    .{ .en = .mr, .ops = .{ .rm64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x7e, 0, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vmovq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x7e, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovq
    .{ .en = .mr, .ops = .{ .xmm_m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovsd
    .{ .en = .rm, .ops = .{ .xmm, .m64, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovsd
    .{ .en = .mvr, .ops = .{ .xmm, .xmm, .xmm, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovsd
    .{ .en = .mr, .ops = .{ .m64, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x16, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovshdup
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x16, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovshdup
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovsldup
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x12, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovsldup
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovss
    .{ .en = .rm, .ops = .{ .xmm, .m32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovss
    .{ .en = .mvr, .ops = .{ .xmm, .xmm, .xmm, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovss
    .{ .en = .mr, .ops = .{ .m32, .xmm, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmovss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovupd
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovupd
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x10, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovupd
    .{ .en = .mr, .ops = .{ .ymm_m256, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x11, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovupd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x10, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovups
    .{ .en = .mr, .ops = .{ .xmm_m128, .xmm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x11, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmovups
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x10, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovups
    .{ .en = .mr, .ops = .{ .ymm_m256, .ymm, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x11, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmovups
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x42, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmpsadbw
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x42, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmpsadbw
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // vmptrld
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 7, .mode = .none, .only = .any }, // vmptrst
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x78, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // vmread
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x78, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // vmread
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc3, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmresume
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd8, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmrun
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xdb, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmsave
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x59, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmulpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x59, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmulpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x59, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vmulps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x59, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vmulps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x59, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmulsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x59, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vmulss
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x79, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // vmwrite
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x79, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code64 }, // vmwrite
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc4, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // vmxoff
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xc7, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // vmxon
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x56, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vorpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x56, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vorpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x56, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vorps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x56, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vorps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1c, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpabsb
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1c, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpabsb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1e, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpabsd
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1e, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpabsd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1d, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpabsw
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x1d, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpabsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6b, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpackssdw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6b, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpackssdw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x63, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpacksswb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x63, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpacksswb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2b, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpackusdw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x2b, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpackusdw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x67, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpackuswb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x67, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpackuswb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfc, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfc, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfe, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfe, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd4, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd4, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xec, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddsb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xec, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddsb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xed, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xed, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdc, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddusb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdc, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddusb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdd, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddusw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdd, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddusw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfd, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpaddw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfd, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpaddw
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0f, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpalignr
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0f, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpalignr
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdb, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpand
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdb, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpand
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdf, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpandn
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xdf, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpandn
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpavgb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpavgb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe3, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpavgw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe3, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpavgw
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x02, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpblendd
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x02, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpblendd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x4c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpblendvb
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x4c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpblendvb
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0e, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpblendw
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0e, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpblendw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m8, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x78, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpbroadcastb
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m8, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x78, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpbroadcastb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x58, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpbroadcastd
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x58, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpbroadcastd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x59, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpbroadcastq
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x59, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpbroadcastq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x79, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpbroadcastw
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x79, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpbroadcastw
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x44, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpclmulqdq
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x44, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpclmulqdq
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0xa2, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcmov
    .{ .en = .rvmr, .ops = .{ .ymm, .ymm, .ymm_m256, .ymm }, .len = 2, .opc = .{ 0x08, 0xa2, 0, 0, 0 }, .ext = 0, .mode = .xop_256_w0, .only = .any }, // vpcmov
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 2, .opc = .{ 0x08, 0xa2, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpcmov
    .{ .en = .rvrm, .ops = .{ .ymm, .ymm, .ymm, .ymm_m256 }, .len = 2, .opc = .{ 0x08, 0xa2, 0, 0, 0 }, .ext = 0, .mode = .xop_256_w1, .only = .any }, // vpcmov
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x74, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpeqb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x74, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpeqb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x76, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpeqd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x76, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpeqd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x29, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpeqq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x29, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpeqq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x75, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpeqw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x75, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpeqw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x61, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpestri
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x60, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpestrm
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x64, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpgtb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x64, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpgtb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x66, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpgtd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x66, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpgtd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x37, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpgtq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x37, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpgtq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x65, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpgtw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x65, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpcmpgtw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x63, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpistri
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x62, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpcmpistrm
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xcc, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomb
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xce, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xcf, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomq
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xec, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomub
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xee, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomud
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xef, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomuq
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xed, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomuw
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x08, 0xcd, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpcomw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbssd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbssd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbssds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbssds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbsud
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbsud
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbsuds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbsuds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbusd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbusd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbusds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbusds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x50, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbuud
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x50, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbuud
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x51, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbuuds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0x51, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbuuds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x52, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwssd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x52, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwssd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x53, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwssds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x53, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwssds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd2, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwsud
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd2, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwsud
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd3, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwsuds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xd3, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwsuds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xd2, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwusd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xd2, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwusd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xd3, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwusds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xd3, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwusds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xd2, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwuud
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xd2, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwuud
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xd3, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwuuds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xd3, 0, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwuuds
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x06, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vperm2f128
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x46, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vperm2i128
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x36, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpermd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0d, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpermilpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0d, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpermilpd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x05, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpermilpd
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x05, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpermilpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpermilpd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x04, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpermilps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpermilps
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x04, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpermilps
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x01, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpermpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x16, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpermps
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x00, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpermq
    .{ .en = .mri, .ops = .{ .r32_m8, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x14, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpextrb
    .{ .en = .mri, .ops = .{ .rm32, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x16, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpextrd
    .{ .en = .mri, .ops = .{ .rm64, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x16, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpextrq
    .{ .en = .rmi, .ops = .{ .r32, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc5, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpextrw
    .{ .en = .mri, .ops = .{ .r32_m16, .xmm, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x15, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpextrw
    .{ .en = .rmv, .ops = .{ .xmm, .vx32, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x90, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpgatherdd
    .{ .en = .rmv, .ops = .{ .ymm, .vy32, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x90, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpgatherdd
    .{ .en = .rmv, .ops = .{ .xmm, .vx64, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x90, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpgatherdq
    .{ .en = .rmv, .ops = .{ .ymm, .vx64, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x90, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpgatherdq
    .{ .en = .rmv, .ops = .{ .xmm, .vx32, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x91, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpgatherqd
    .{ .en = .rmv, .ops = .{ .xmm, .vy32, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x91, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpgatherqd
    .{ .en = .rmv, .ops = .{ .xmm, .vx64, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x91, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpgatherqq
    .{ .en = .rmv, .ops = .{ .ymm, .vy64, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x91, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpgatherqq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xc2, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddbd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xc3, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddbq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xc1, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddbw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x02, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphaddd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x02, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x06, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xcb, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphadddq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x03, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphaddsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x03, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x07, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddsw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xd2, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddubd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xd3, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddubq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xd1, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddubw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xdb, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddudq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xd6, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphadduwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xd7, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphadduwq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x01, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphaddw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x01, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x05, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xc6, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xc7, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphaddwq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x41, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphminposuw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xe1, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphsubbw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x06, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphsubd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xe3, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphsubdq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x07, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphsubsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x05, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphsubw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x09, 0xe2, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vphsubwd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .r32_m8, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x20, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpinsrb
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .rm32, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x22, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpinsrd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .rm64, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x22, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpinsrq
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .r32_m16, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc4, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpinsrw
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x9e, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacsdd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x9f, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacsdqh
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x97, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacsdql
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x8e, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacssdd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x8f, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacssdqh
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x87, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacssdql
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x86, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacsswd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x85, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacssww
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x96, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacswd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0x95, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmacsww
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0xa6, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmadcsswd
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0xb6, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpmadcswd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb5, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpmadd52huq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb5, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpmadd52huq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb4, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpmadd52luq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xb4, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpmadd52luq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x04, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaddubsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x04, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaddubsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf5, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaddwd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf5, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaddwd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8c, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpmaskmovd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8c, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpmaskmovd
    .{ .en = .mvr, .ops = .{ .m128, .xmm, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpmaskmovd
    .{ .en = .mvr, .ops = .{ .m256, .ymm, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8e, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpmaskmovd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8c, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpmaskmovq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8c, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpmaskmovq
    .{ .en = .mvr, .ops = .{ .m128, .xmm, .xmm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8e, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpmaskmovq
    .{ .en = .mvr, .ops = .{ .m256, .ymm, .ymm, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x8e, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpmaskmovq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3c, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaxsb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3c, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaxsb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3d, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaxsd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3d, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaxsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xee, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaxsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xee, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaxsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xde, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaxub
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xde, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaxub
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3f, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaxud
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3f, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaxud
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3e, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmaxuw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3e, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmaxuw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x38, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpminsb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x38, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpminsb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x39, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpminsd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x39, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpminsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xea, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpminsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xea, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpminsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xda, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpminub
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xda, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpminub
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3b, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpminud
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3b, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpminud
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3a, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpminuw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x3a, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpminuw
    .{ .en = .rm, .ops = .{ .r32, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd7, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovmskb
    .{ .en = .rm, .ops = .{ .r64, .xmm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd7, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovmskb
    .{ .en = .rm, .ops = .{ .r32, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd7, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovmskb
    .{ .en = .rm, .ops = .{ .r64, .ymm, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd7, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovmskb
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x21, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovsxbd
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x21, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovsxbd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x22, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovsxbq
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x22, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovsxbq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x20, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovsxbw
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x20, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovsxbw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x25, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovsxdq
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x25, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovsxdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x23, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovsxwd
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x23, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovsxwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x24, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovsxwq
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x24, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovsxwq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x31, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovzxbd
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x31, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovzxbd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m16, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x32, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovzxbq
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x32, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovzxbq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x30, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovzxbw
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x30, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovzxbw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x35, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovzxdq
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x35, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovzxdq
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x33, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovzxwd
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x33, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovzxwd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x34, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmovzxwq
    .{ .en = .rm, .ops = .{ .ymm, .xmm_m64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x34, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmovzxwq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x28, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmuldq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x28, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmuldq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0b, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmulhrsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0b, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmulhrsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe4, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmulhuw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe4, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmulhuw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe5, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmulhw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe5, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmulhw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x40, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmulld
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x40, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmulld
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd5, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmullw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd5, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmullw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf4, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpmuludq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf4, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpmuludq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xeb, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpor
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xeb, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpor
    .{ .en = .rvmr, .ops = .{ .xmm, .xmm, .xmm_m128, .xmm }, .len = 2, .opc = .{ 0x08, 0xa3, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpperm
    .{ .en = .rvrm, .ops = .{ .xmm, .xmm, .xmm, .xmm_m128 }, .len = 2, .opc = .{ 0x08, 0xa3, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpperm
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 2, .opc = .{ 0x08, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotb
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x90, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x90, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vprotb
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 2, .opc = .{ 0x08, 0xc2, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotd
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x92, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x92, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vprotd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 2, .opc = .{ 0x08, 0xc3, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotq
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x93, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x93, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vprotq
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 2, .opc = .{ 0x08, 0xc1, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotw
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x91, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vprotw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x91, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vprotw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsadbw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf6, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsadbw
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x98, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshab
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x98, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshab
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x9a, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshad
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x9a, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshad
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x9b, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshaq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x9b, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshaq
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x99, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshaw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x99, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshaw
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x94, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshlb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x94, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshlb
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x96, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshld
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x96, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshld
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x97, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshlq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x97, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshlq
    .{ .en = .rmv, .ops = .{ .xmm, .xmm_m128, .xmm, .none }, .len = 2, .opc = .{ 0x09, 0x95, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w0, .only = .any }, // vpshlw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x09, 0x95, 0, 0, 0 }, .ext = 0, .mode = .xop_128_w1, .only = .any }, // vpshlw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x00, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpshufb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x00, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpshufb
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpshufd
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpshufd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpshufhw
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpshufhw
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpshuflw
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x70, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpshuflw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x08, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsignb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x08, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsignb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0a, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsignd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0a, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsignd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x09, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsignw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x09, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsignw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf2, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpslld
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 6, .mode = .vex_128_wig, .only = .any }, // vpslld
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf2, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpslld
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 6, .mode = .vex_256_wig, .only = .any }, // vpslld
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 7, .mode = .vex_128_wig, .only = .any }, // vpslldq
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 7, .mode = .vex_256_wig, .only = .any }, // vpslldq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf3, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsllq
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 6, .mode = .vex_128_wig, .only = .any }, // vpsllq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf3, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsllq
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 6, .mode = .vex_256_wig, .only = .any }, // vpsllq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x47, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpsllvd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x47, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpsllvd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x47, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpsllvq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x47, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpsllvq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf1, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsllw
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 6, .mode = .vex_128_wig, .only = .any }, // vpsllw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf1, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsllw
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 6, .mode = .vex_256_wig, .only = .any }, // vpsllw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe2, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsrad
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 4, .mode = .vex_128_wig, .only = .any }, // vpsrad
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe2, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsrad
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 4, .mode = .vex_256_wig, .only = .any }, // vpsrad
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x46, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpsravd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x46, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpsravd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe1, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsraw
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 4, .mode = .vex_128_wig, .only = .any }, // vpsraw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe1, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsraw
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 4, .mode = .vex_256_wig, .only = .any }, // vpsraw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd2, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsrld
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 2, .mode = .vex_128_wig, .only = .any }, // vpsrld
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd2, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsrld
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x72, 0, 0 }, .ext = 2, .mode = .vex_256_wig, .only = .any }, // vpsrld
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 3, .mode = .vex_128_wig, .only = .any }, // vpsrldq
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 3, .mode = .vex_256_wig, .only = .any }, // vpsrldq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd3, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsrlq
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 2, .mode = .vex_128_wig, .only = .any }, // vpsrlq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd3, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsrlq
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x73, 0, 0 }, .ext = 2, .mode = .vex_256_wig, .only = .any }, // vpsrlq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x45, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpsrlvd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x45, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpsrlvd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x45, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpsrlvq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x45, 0 }, .ext = 0, .mode = .vex_256_w1, .only = .any }, // vpsrlvq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd1, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsrlw
    .{ .en = .vmi, .ops = .{ .xmm, .xmm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 2, .mode = .vex_128_wig, .only = .any }, // vpsrlw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd1, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsrlw
    .{ .en = .vmi, .ops = .{ .ymm, .ymm, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x71, 0, 0 }, .ext = 2, .mode = .vex_256_wig, .only = .any }, // vpsrlw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf8, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf8, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfa, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfa, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfb, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xfb, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe8, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubsb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe8, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubsb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe9, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xe9, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd8, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubusb
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd8, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubusb
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd9, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubusw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xd9, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubusw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf9, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsubw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf9, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsubw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x17, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vptest
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x17, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vptest
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x68, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpckhbw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x68, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpckhbw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6a, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpckhdq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6a, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpckhdq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6d, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpckhqdq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6d, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpckhqdq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x69, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpckhwd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x69, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpckhwd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x60, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpcklbw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x60, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpcklbw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x62, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpckldq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x62, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpckldq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6c, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpcklqdq
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x6c, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpcklqdq
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x61, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpunpcklwd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x61, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpunpcklwd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xef, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpxor
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xef, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpxor
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x53, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vrcpps
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x53, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vrcpps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x53, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vrcpss
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x09, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vroundpd
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x09, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vroundpd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x08, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vroundps
    .{ .en = .rmi, .ops = .{ .ymm, .ymm_m256, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x08, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vroundps
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m64, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0b, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vroundsd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m32, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0a, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vroundss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x52, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vrsqrtps
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x52, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vrsqrtps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x52, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vrsqrtss
    .{ .en = .rm, .ops = .{ .ymm, .xmm, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xcc, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vsha512msg1
    .{ .en = .rm, .ops = .{ .ymm, .ymm, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xcd, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vsha512msg2
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .xmm, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xcb, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vsha512rnds2
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vshufpd
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc6, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vshufpd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x0f, 0xc6, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vshufps
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 2, .opc = .{ 0x0f, 0xc6, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vshufps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xda, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vsm3msg1
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xda, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vsm3msg2
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0xde, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vsm3rnds2
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xda, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vsm4key4
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x38, 0xda, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vsm4key4
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xda, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vsm4rnds4
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x38, 0xda, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vsm4rnds4
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x51, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vsqrtpd
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x51, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vsqrtpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x51, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vsqrtps
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x51, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vsqrtps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x51, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vsqrtsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x51, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vsqrtss
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 3, .mode = .vex_lz_wig, .only = .any }, // vstmxcsr
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5c, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vsubpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x5c, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vsubpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x5c, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vsubps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x5c, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vsubps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m64, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0x5c, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vsubsd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m32, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x5c, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vsubss
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0f, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vtestpd
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0f, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vtestpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0e, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vtestps
    .{ .en = .rm, .ops = .{ .ymm, .ymm_m256, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x0e, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vtestps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m64, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x2e, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vucomisd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x2e, 0, 0, 0 }, .ext = 0, .mode = .vex_lig_wig, .only = .any }, // vucomiss
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x15, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vunpckhpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x15, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vunpckhpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x15, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vunpckhps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x15, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vunpckhps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x14, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vunpcklpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x14, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vunpcklpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x14, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vunpcklps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x14, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vunpcklps
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x57, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vxorpd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x57, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vxorpd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 2, .opc = .{ 0x0f, 0x57, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vxorps
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 2, .opc = .{ 0x0f, 0x57, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vxorps
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x77, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vzeroall
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x77, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vzeroupper
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9b, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // wait
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x09, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // wbinvd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0x09, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // wbnoinvd
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // wrfsbase
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 2, .mode = .long, .only = .any }, // wrfsbase
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // wrgsbase
    .{ .en = .m, .ops = .{ .r64, .none, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xae, 0, 0 }, .ext = 3, .mode = .long, .only = .any }, // wrgsbase
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x30, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // wrmsr
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf3, 0x0f, 0x01, 0xc6, 0 }, .ext = 0, .mode = .none, .only = .any }, // wrmsrlist
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xc6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // wrmsrns
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xef, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // wrpkru
    .{ .en = .mr, .ops = .{ .m32, .r32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // wrssd
    .{ .en = .mr, .ops = .{ .m64, .r64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf6, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // wrssq
    .{ .en = .mr, .ops = .{ .m32, .r32, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf5, 0 }, .ext = 0, .mode = .none, .only = .any }, // wrussd
    .{ .en = .mr, .ops = .{ .m64, .r64, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0xf5, 0 }, .ext = 0, .mode = .long, .only = .any }, // wrussq
    .{ .en = .i, .ops = .{ .imm8, .none, .none, .none }, .len = 2, .opc = .{ 0xc6, 0xf8, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xabort
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xadd
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc1, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xadd
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xadd
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc1, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xadd
    .{ .en = .zo, .ops = .{ .ax, .r16, .none, .none }, .len = 1, .opc = .{ 0x90, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xchg
    .{ .en = .oz, .ops = .{ .r16, .ax, .none, .none }, .len = 1, .opc = .{ 0x90, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xchg
    .{ .en = .zo, .ops = .{ .eax, .r32, .none, .none }, .len = 1, .opc = .{ 0x90, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xchg
    .{ .en = .zo, .ops = .{ .rax, .r64, .none, .none }, .len = 1, .opc = .{ 0x90, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xchg
    .{ .en = .oz, .ops = .{ .r32, .eax, .none, .none }, .len = 1, .opc = .{ 0x90, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xchg
    .{ .en = .oz, .ops = .{ .r64, .rax, .none, .none }, .len = 1, .opc = .{ 0x90, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xchg
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x86, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xchg
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x86, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xchg
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x87, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xchg
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x87, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xchg
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x87, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xchg
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x87, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xchg
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x87, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xchg
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x87, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xchg
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd5, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xend
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xgetbv
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xd7, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xlat
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xd7, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xlatb
    .{ .en = .zi, .ops = .{ .al, .imm8, .none, .none }, .len = 1, .opc = .{ 0x34, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xor
    .{ .en = .zi, .ops = .{ .ax, .imm16, .none, .none }, .len = 1, .opc = .{ 0x35, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xor
    .{ .en = .zi, .ops = .{ .eax, .imm32, .none, .none }, .len = 1, .opc = .{ 0x35, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xor
    .{ .en = .zi, .ops = .{ .rax, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x35, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xor
    .{ .en = .mi, .ops = .{ .rm8, .imm8, .none, .none }, .len = 1, .opc = .{ 0x80, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // xor
    .{ .en = .mi, .ops = .{ .rm16, .imm16, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 6, .mode = .short, .only = .any }, // xor
    .{ .en = .mi, .ops = .{ .rm32, .imm32, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // xor
    .{ .en = .mi, .ops = .{ .rm64, .imm32s, .none, .none }, .len = 1, .opc = .{ 0x81, 0, 0, 0, 0 }, .ext = 6, .mode = .long, .only = .any }, // xor
    .{ .en = .mi, .ops = .{ .rm16, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 6, .mode = .short, .only = .any }, // xor
    .{ .en = .mi, .ops = .{ .rm32, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // xor
    .{ .en = .mi, .ops = .{ .rm64, .imm8s, .none, .none }, .len = 1, .opc = .{ 0x83, 0, 0, 0, 0 }, .ext = 6, .mode = .long, .only = .any }, // xor
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 1, .opc = .{ 0x30, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xor
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 1, .opc = .{ 0x31, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xor
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 1, .opc = .{ 0x31, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xor
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 1, .opc = .{ 0x31, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xor
    .{ .en = .rm, .ops = .{ .r8, .rm8, .none, .none }, .len = 1, .opc = .{ 0x32, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xor
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 1, .opc = .{ 0x33, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // xor
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 1, .opc = .{ 0x33, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xor
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 1, .opc = .{ 0x33, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // xor
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0x57, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xorpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x57, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xorps
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x01, 0xe9, 0 }, .ext = 0, .mode = .none, .only = .any }, // xresldtrk
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // xrstor
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .code64 }, // xrstor64
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // xrstors
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .code64 }, // xrstors64
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // xsave
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .code64 }, // xsave64
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 4, .mode = .none, .only = .any }, // xsavec
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 4, .mode = .long, .only = .code64 }, // xsavec64
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // xsaveopt
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 6, .mode = .long, .only = .code64 }, // xsaveopt64
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 5, .mode = .none, .only = .any }, // xsaves
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 5, .mode = .long, .only = .code64 }, // xsaves64
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd1, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xsetbv
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0xf2, 0x0f, 0x01, 0xe8, 0 }, .ext = 0, .mode = .none, .only = .any }, // xsusldtrk
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xd6, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // xtest
};
