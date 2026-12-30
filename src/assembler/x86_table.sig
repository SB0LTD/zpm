//! The instructions of x86 that x86.sig can encode: for each name the forms it has.
//!
//! Made by tools/gen_x86_table.py from the encoding table of Zig (MIT, src/codegen/x86_64/encodings.zon) and
//! from the forms that table lacks. Change the script, not this file.

/// Which operand goes where: r ModRM.reg, m ModRM.rm, v VEX.vvvv, o the low bits of the opcode, i an
/// immediate, z nowhere, d a jump distance, f and t an absolute address, 1 and c a shift by 1 and by cl.
pub const En = enum(u8) { d, fd, i, ia, ii, m, m1, mc, mi, mr, mrc, mri, mvr, o, oi, oz, rm, rm0, rmi, rmv, rvm, rvmi, rvmr, td, vm, vmi, z, zi, zo };
pub const Kind = enum(u8) {
    none, al, ax, cl, cr, cs, dr, ds, dx, eax, es, fs, gs, imm16, imm32, imm32s, imm64, imm8, imm8s,
    m, m128, m16, m256, m32, m64, m8, m80, mm, mm_m64, moffs, r16, r32, r32_m16, r32_m8, r64, r64_m16,
    r8, rax, rel8, rm16, rm32, rm64, rm8, sreg, ss, st, st0, unity, xmm, xmm0, xmm_m128, xmm_m16,
    xmm_m32, xmm_m64, xmm_m8, ymm, ymm_m256,
};
pub const Mode = enum(u8) { none, short, long, wait, vex_128_w0, vex_128_w1, vex_128_wig, vex_256_w0, vex_256_w1, vex_256_wig, vex_lig_w0, vex_lig_w1, vex_lig_wig, vex_lz_w0, vex_lz_w1, vex_lz_wig };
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
    .{ .name = "bextr", .first = 94, .count = 2 },
    .{ .name = "blendpd", .first = 96, .count = 1 },
    .{ .name = "blendps", .first = 97, .count = 1 },
    .{ .name = "blendvpd", .first = 98, .count = 2 },
    .{ .name = "blendvps", .first = 100, .count = 2 },
    .{ .name = "blsi", .first = 102, .count = 2 },
    .{ .name = "blsmsk", .first = 104, .count = 2 },
    .{ .name = "blsr", .first = 106, .count = 2 },
    .{ .name = "bound", .first = 108, .count = 2 },
    .{ .name = "bsf", .first = 110, .count = 3 },
    .{ .name = "bsr", .first = 113, .count = 3 },
    .{ .name = "bswap", .first = 116, .count = 2 },
    .{ .name = "bt", .first = 118, .count = 6 },
    .{ .name = "btc", .first = 124, .count = 6 },
    .{ .name = "btr", .first = 130, .count = 6 },
    .{ .name = "bts", .first = 136, .count = 6 },
    .{ .name = "bzhi", .first = 142, .count = 2 },
    .{ .name = "call", .first = 144, .count = 3 },
    .{ .name = "cbw", .first = 147, .count = 1 },
    .{ .name = "cdq", .first = 148, .count = 1 },
    .{ .name = "cdqe", .first = 149, .count = 1 },
    .{ .name = "clac", .first = 150, .count = 1 },
    .{ .name = "clc", .first = 151, .count = 1 },
    .{ .name = "cld", .first = 152, .count = 1 },
    .{ .name = "cldemote", .first = 153, .count = 1 },
    .{ .name = "clflush", .first = 154, .count = 1 },
    .{ .name = "clflushopt", .first = 155, .count = 1 },
    .{ .name = "clgi", .first = 156, .count = 1 },
    .{ .name = "cli", .first = 157, .count = 1 },
    .{ .name = "clrssbsy", .first = 158, .count = 1 },
    .{ .name = "clts", .first = 159, .count = 1 },
    .{ .name = "clui", .first = 160, .count = 1 },
    .{ .name = "clwb", .first = 161, .count = 1 },
    .{ .name = "clzero", .first = 162, .count = 1 },
    .{ .name = "cmc", .first = 163, .count = 1 },
    .{ .name = "cmova", .first = 164, .count = 3 },
    .{ .name = "cmovae", .first = 167, .count = 3 },
    .{ .name = "cmovb", .first = 170, .count = 3 },
    .{ .name = "cmovbe", .first = 173, .count = 3 },
    .{ .name = "cmovc", .first = 176, .count = 3 },
    .{ .name = "cmove", .first = 179, .count = 3 },
    .{ .name = "cmovg", .first = 182, .count = 3 },
    .{ .name = "cmovge", .first = 185, .count = 3 },
    .{ .name = "cmovl", .first = 188, .count = 3 },
    .{ .name = "cmovle", .first = 191, .count = 3 },
    .{ .name = "cmovna", .first = 194, .count = 3 },
    .{ .name = "cmovnae", .first = 197, .count = 3 },
    .{ .name = "cmovnb", .first = 200, .count = 3 },
    .{ .name = "cmovnbe", .first = 203, .count = 3 },
    .{ .name = "cmovnc", .first = 206, .count = 3 },
    .{ .name = "cmovne", .first = 209, .count = 3 },
    .{ .name = "cmovng", .first = 212, .count = 3 },
    .{ .name = "cmovnge", .first = 215, .count = 3 },
    .{ .name = "cmovnl", .first = 218, .count = 3 },
    .{ .name = "cmovnle", .first = 221, .count = 3 },
    .{ .name = "cmovno", .first = 224, .count = 3 },
    .{ .name = "cmovnp", .first = 227, .count = 3 },
    .{ .name = "cmovns", .first = 230, .count = 3 },
    .{ .name = "cmovnz", .first = 233, .count = 3 },
    .{ .name = "cmovo", .first = 236, .count = 3 },
    .{ .name = "cmovp", .first = 239, .count = 3 },
    .{ .name = "cmovpe", .first = 242, .count = 3 },
    .{ .name = "cmovpo", .first = 245, .count = 3 },
    .{ .name = "cmovs", .first = 248, .count = 3 },
    .{ .name = "cmovz", .first = 251, .count = 3 },
    .{ .name = "cmp", .first = 254, .count = 19 },
    .{ .name = "cmppd", .first = 273, .count = 1 },
    .{ .name = "cmpps", .first = 274, .count = 1 },
    .{ .name = "cmpsb", .first = 275, .count = 1 },
    .{ .name = "cmpsd", .first = 276, .count = 2 },
    .{ .name = "cmpsq", .first = 278, .count = 1 },
    .{ .name = "cmpss", .first = 279, .count = 1 },
    .{ .name = "cmpsw", .first = 280, .count = 1 },
    .{ .name = "cmpxchg", .first = 281, .count = 4 },
    .{ .name = "cmpxchg16b", .first = 285, .count = 1 },
    .{ .name = "cmpxchg8b", .first = 286, .count = 1 },
    .{ .name = "comisd", .first = 287, .count = 1 },
    .{ .name = "comiss", .first = 288, .count = 1 },
    .{ .name = "cpuid", .first = 289, .count = 1 },
    .{ .name = "cqo", .first = 290, .count = 1 },
    .{ .name = "crc32", .first = 291, .count = 5 },
    .{ .name = "cvtdq2pd", .first = 296, .count = 1 },
    .{ .name = "cvtdq2ps", .first = 297, .count = 1 },
    .{ .name = "cvtpd2dq", .first = 298, .count = 1 },
    .{ .name = "cvtpd2pi", .first = 299, .count = 1 },
    .{ .name = "cvtpd2ps", .first = 300, .count = 1 },
    .{ .name = "cvtpi2pd", .first = 301, .count = 1 },
    .{ .name = "cvtpi2ps", .first = 302, .count = 1 },
    .{ .name = "cvtps2dq", .first = 303, .count = 1 },
    .{ .name = "cvtps2pd", .first = 304, .count = 1 },
    .{ .name = "cvtps2pi", .first = 305, .count = 1 },
    .{ .name = "cvtsd2si", .first = 306, .count = 2 },
    .{ .name = "cvtsd2ss", .first = 308, .count = 1 },
    .{ .name = "cvtsi2sd", .first = 309, .count = 2 },
    .{ .name = "cvtsi2ss", .first = 311, .count = 2 },
    .{ .name = "cvtss2sd", .first = 313, .count = 1 },
    .{ .name = "cvtss2si", .first = 314, .count = 2 },
    .{ .name = "cvttpd2dq", .first = 316, .count = 1 },
    .{ .name = "cvttpd2pi", .first = 317, .count = 1 },
    .{ .name = "cvttps2dq", .first = 318, .count = 1 },
    .{ .name = "cvttps2pi", .first = 319, .count = 1 },
    .{ .name = "cvttsd2si", .first = 320, .count = 2 },
    .{ .name = "cvttss2si", .first = 322, .count = 2 },
    .{ .name = "cwd", .first = 324, .count = 1 },
    .{ .name = "cwde", .first = 325, .count = 1 },
    .{ .name = "daa", .first = 326, .count = 1 },
    .{ .name = "das", .first = 327, .count = 1 },
    .{ .name = "dec", .first = 328, .count = 6 },
    .{ .name = "div", .first = 334, .count = 4 },
    .{ .name = "divpd", .first = 338, .count = 1 },
    .{ .name = "divps", .first = 339, .count = 1 },
    .{ .name = "divsd", .first = 340, .count = 1 },
    .{ .name = "divss", .first = 341, .count = 1 },
    .{ .name = "dppd", .first = 342, .count = 1 },
    .{ .name = "dpps", .first = 343, .count = 1 },
    .{ .name = "emms", .first = 344, .count = 1 },
    .{ .name = "encls", .first = 345, .count = 1 },
    .{ .name = "enclu", .first = 346, .count = 1 },
    .{ .name = "enclv", .first = 347, .count = 1 },
    .{ .name = "encodekey128", .first = 348, .count = 1 },
    .{ .name = "encodekey256", .first = 349, .count = 1 },
    .{ .name = "endbr32", .first = 350, .count = 1 },
    .{ .name = "endbr64", .first = 351, .count = 1 },
    .{ .name = "enqcmd", .first = 352, .count = 2 },
    .{ .name = "enqcmds", .first = 354, .count = 2 },
    .{ .name = "enter", .first = 356, .count = 1 },
    .{ .name = "erets", .first = 357, .count = 1 },
    .{ .name = "eretu", .first = 358, .count = 1 },
    .{ .name = "extractps", .first = 359, .count = 1 },
    .{ .name = "f2xm1", .first = 360, .count = 1 },
    .{ .name = "fabs", .first = 361, .count = 1 },
    .{ .name = "fadd", .first = 362, .count = 4 },
    .{ .name = "faddp", .first = 366, .count = 2 },
    .{ .name = "fbld", .first = 368, .count = 1 },
    .{ .name = "fbstp", .first = 369, .count = 1 },
    .{ .name = "fchs", .first = 370, .count = 1 },
    .{ .name = "fclex", .first = 371, .count = 1 },
    .{ .name = "fcmovb", .first = 372, .count = 1 },
    .{ .name = "fcmovbe", .first = 373, .count = 1 },
    .{ .name = "fcmove", .first = 374, .count = 1 },
    .{ .name = "fcmovnb", .first = 375, .count = 1 },
    .{ .name = "fcmovnbe", .first = 376, .count = 1 },
    .{ .name = "fcmovne", .first = 377, .count = 1 },
    .{ .name = "fcmovnu", .first = 378, .count = 1 },
    .{ .name = "fcmovu", .first = 379, .count = 1 },
    .{ .name = "fcom", .first = 380, .count = 4 },
    .{ .name = "fcomi", .first = 384, .count = 3 },
    .{ .name = "fcomip", .first = 387, .count = 3 },
    .{ .name = "fcomp", .first = 390, .count = 4 },
    .{ .name = "fcompp", .first = 394, .count = 1 },
    .{ .name = "fcos", .first = 395, .count = 1 },
    .{ .name = "fdecstp", .first = 396, .count = 1 },
    .{ .name = "fdiv", .first = 397, .count = 4 },
    .{ .name = "fdivp", .first = 401, .count = 2 },
    .{ .name = "fdivr", .first = 403, .count = 4 },
    .{ .name = "fdivrp", .first = 407, .count = 2 },
    .{ .name = "femms", .first = 409, .count = 1 },
    .{ .name = "ffree", .first = 410, .count = 1 },
    .{ .name = "ffreep", .first = 411, .count = 1 },
    .{ .name = "fiadd", .first = 412, .count = 2 },
    .{ .name = "ficom", .first = 414, .count = 2 },
    .{ .name = "ficomp", .first = 416, .count = 2 },
    .{ .name = "fidiv", .first = 418, .count = 2 },
    .{ .name = "fidivr", .first = 420, .count = 2 },
    .{ .name = "fild", .first = 422, .count = 3 },
    .{ .name = "fimul", .first = 425, .count = 2 },
    .{ .name = "fincstp", .first = 427, .count = 1 },
    .{ .name = "finit", .first = 428, .count = 1 },
    .{ .name = "fist", .first = 429, .count = 2 },
    .{ .name = "fistp", .first = 431, .count = 3 },
    .{ .name = "fisttp", .first = 434, .count = 3 },
    .{ .name = "fisub", .first = 437, .count = 2 },
    .{ .name = "fisubr", .first = 439, .count = 2 },
    .{ .name = "fld", .first = 441, .count = 4 },
    .{ .name = "fld1", .first = 445, .count = 1 },
    .{ .name = "fldcw", .first = 446, .count = 1 },
    .{ .name = "fldenv", .first = 447, .count = 1 },
    .{ .name = "fldl2e", .first = 448, .count = 1 },
    .{ .name = "fldl2t", .first = 449, .count = 1 },
    .{ .name = "fldlg2", .first = 450, .count = 1 },
    .{ .name = "fldln2", .first = 451, .count = 1 },
    .{ .name = "fldpi", .first = 452, .count = 1 },
    .{ .name = "fldz", .first = 453, .count = 1 },
    .{ .name = "fmul", .first = 454, .count = 4 },
    .{ .name = "fmulp", .first = 458, .count = 2 },
    .{ .name = "fnclex", .first = 460, .count = 1 },
    .{ .name = "fninit", .first = 461, .count = 1 },
    .{ .name = "fnop", .first = 462, .count = 1 },
    .{ .name = "fnsave", .first = 463, .count = 1 },
    .{ .name = "fnstcw", .first = 464, .count = 1 },
    .{ .name = "fnstenv", .first = 465, .count = 1 },
    .{ .name = "fnstsw", .first = 466, .count = 2 },
    .{ .name = "fpatan", .first = 468, .count = 1 },
    .{ .name = "fprem", .first = 469, .count = 1 },
    .{ .name = "fprem1", .first = 470, .count = 1 },
    .{ .name = "fptan", .first = 471, .count = 1 },
    .{ .name = "frndint", .first = 472, .count = 1 },
    .{ .name = "frstor", .first = 473, .count = 1 },
    .{ .name = "fsave", .first = 474, .count = 1 },
    .{ .name = "fscale", .first = 475, .count = 1 },
    .{ .name = "fsin", .first = 476, .count = 1 },
    .{ .name = "fsincos", .first = 477, .count = 1 },
    .{ .name = "fsqrt", .first = 478, .count = 1 },
    .{ .name = "fst", .first = 479, .count = 3 },
    .{ .name = "fstcw", .first = 482, .count = 1 },
    .{ .name = "fstenv", .first = 483, .count = 1 },
    .{ .name = "fstp", .first = 484, .count = 4 },
    .{ .name = "fstsw", .first = 488, .count = 2 },
    .{ .name = "fsub", .first = 490, .count = 4 },
    .{ .name = "fsubp", .first = 494, .count = 2 },
    .{ .name = "fsubr", .first = 496, .count = 4 },
    .{ .name = "fsubrp", .first = 500, .count = 2 },
    .{ .name = "ftst", .first = 502, .count = 1 },
    .{ .name = "fucom", .first = 503, .count = 2 },
    .{ .name = "fucomi", .first = 505, .count = 3 },
    .{ .name = "fucomip", .first = 508, .count = 3 },
    .{ .name = "fucomp", .first = 511, .count = 2 },
    .{ .name = "fucompp", .first = 513, .count = 1 },
    .{ .name = "fwait", .first = 514, .count = 1 },
    .{ .name = "fxam", .first = 515, .count = 1 },
    .{ .name = "fxch", .first = 516, .count = 2 },
    .{ .name = "fxrstor", .first = 518, .count = 1 },
    .{ .name = "fxrstor64", .first = 519, .count = 1 },
    .{ .name = "fxsave", .first = 520, .count = 1 },
    .{ .name = "fxsave64", .first = 521, .count = 1 },
    .{ .name = "fxtract", .first = 522, .count = 1 },
    .{ .name = "fyl2x", .first = 523, .count = 1 },
    .{ .name = "fyl2xp1", .first = 524, .count = 1 },
    .{ .name = "getsec", .first = 525, .count = 1 },
    .{ .name = "gf2p8affineinvqb", .first = 526, .count = 1 },
    .{ .name = "gf2p8affineqb", .first = 527, .count = 1 },
    .{ .name = "gf2p8mulb", .first = 528, .count = 1 },
    .{ .name = "haddpd", .first = 529, .count = 1 },
    .{ .name = "haddps", .first = 530, .count = 1 },
    .{ .name = "hlt", .first = 531, .count = 1 },
    .{ .name = "hreset", .first = 532, .count = 2 },
    .{ .name = "idiv", .first = 534, .count = 4 },
    .{ .name = "imul", .first = 538, .count = 13 },
    .{ .name = "in", .first = 551, .count = 6 },
    .{ .name = "inc", .first = 557, .count = 6 },
    .{ .name = "incsspd", .first = 563, .count = 1 },
    .{ .name = "incsspq", .first = 564, .count = 1 },
    .{ .name = "insb", .first = 565, .count = 1 },
    .{ .name = "insd", .first = 566, .count = 1 },
    .{ .name = "insertps", .first = 567, .count = 1 },
    .{ .name = "insw", .first = 568, .count = 1 },
    .{ .name = "int", .first = 569, .count = 1 },
    .{ .name = "int1", .first = 570, .count = 1 },
    .{ .name = "int3", .first = 571, .count = 1 },
    .{ .name = "into", .first = 572, .count = 1 },
    .{ .name = "invd", .first = 573, .count = 1 },
    .{ .name = "invept", .first = 574, .count = 2 },
    .{ .name = "invlpg", .first = 576, .count = 1 },
    .{ .name = "invlpga", .first = 577, .count = 1 },
    .{ .name = "invlpgb", .first = 578, .count = 1 },
    .{ .name = "invpcid", .first = 579, .count = 2 },
    .{ .name = "invvpid", .first = 581, .count = 2 },
    .{ .name = "iret", .first = 583, .count = 1 },
    .{ .name = "iretd", .first = 584, .count = 1 },
    .{ .name = "iretl", .first = 585, .count = 1 },
    .{ .name = "iretq", .first = 586, .count = 1 },
    .{ .name = "iretw", .first = 587, .count = 1 },
    .{ .name = "jcxz", .first = 588, .count = 1 },
    .{ .name = "jecxz", .first = 589, .count = 1 },
    .{ .name = "jmp", .first = 590, .count = 3 },
    .{ .name = "jrcxz", .first = 593, .count = 1 },
    .{ .name = "lahf", .first = 594, .count = 1 },
    .{ .name = "lar", .first = 595, .count = 2 },
    .{ .name = "lcall", .first = 597, .count = 1 },
    .{ .name = "lcallq", .first = 598, .count = 1 },
    .{ .name = "lddqu", .first = 599, .count = 1 },
    .{ .name = "ldmxcsr", .first = 600, .count = 1 },
    .{ .name = "lds", .first = 601, .count = 1 },
    .{ .name = "lea", .first = 602, .count = 3 },
    .{ .name = "leave", .first = 605, .count = 1 },
    .{ .name = "les", .first = 606, .count = 1 },
    .{ .name = "lfence", .first = 607, .count = 1 },
    .{ .name = "lfs", .first = 608, .count = 3 },
    .{ .name = "lgdt", .first = 611, .count = 1 },
    .{ .name = "lgs", .first = 612, .count = 3 },
    .{ .name = "lidt", .first = 615, .count = 1 },
    .{ .name = "ljmp", .first = 616, .count = 1 },
    .{ .name = "ljmpq", .first = 617, .count = 1 },
    .{ .name = "lldt", .first = 618, .count = 1 },
    .{ .name = "lmsw", .first = 619, .count = 1 },
    .{ .name = "loadiwkey", .first = 620, .count = 2 },
    .{ .name = "lodsb", .first = 622, .count = 1 },
    .{ .name = "lodsd", .first = 623, .count = 1 },
    .{ .name = "lodsq", .first = 624, .count = 1 },
    .{ .name = "lodsw", .first = 625, .count = 1 },
    .{ .name = "loop", .first = 626, .count = 1 },
    .{ .name = "loope", .first = 627, .count = 1 },
    .{ .name = "loopne", .first = 628, .count = 1 },
    .{ .name = "lret", .first = 629, .count = 2 },
    .{ .name = "lretq", .first = 631, .count = 1 },
    .{ .name = "lretw", .first = 632, .count = 1 },
    .{ .name = "lsl", .first = 633, .count = 3 },
    .{ .name = "lss", .first = 636, .count = 3 },
    .{ .name = "ltr", .first = 639, .count = 1 },
    .{ .name = "lzcnt", .first = 640, .count = 3 },
    .{ .name = "maskmovdqu", .first = 643, .count = 1 },
    .{ .name = "maskmovq", .first = 644, .count = 1 },
    .{ .name = "maxpd", .first = 645, .count = 1 },
    .{ .name = "maxps", .first = 646, .count = 1 },
    .{ .name = "maxsd", .first = 647, .count = 1 },
    .{ .name = "maxss", .first = 648, .count = 1 },
    .{ .name = "mfence", .first = 649, .count = 1 },
    .{ .name = "minpd", .first = 650, .count = 1 },
    .{ .name = "minps", .first = 651, .count = 1 },
    .{ .name = "minsd", .first = 652, .count = 1 },
    .{ .name = "minss", .first = 653, .count = 1 },
    .{ .name = "monitor", .first = 654, .count = 1 },
    .{ .name = "monitorx", .first = 655, .count = 1 },
    .{ .name = "mov", .first = 656, .count = 38 },
    .{ .name = "movapd", .first = 694, .count = 2 },
    .{ .name = "movaps", .first = 696, .count = 2 },
    .{ .name = "movbe", .first = 698, .count = 6 },
    .{ .name = "movd", .first = 704, .count = 8 },
    .{ .name = "movddup", .first = 712, .count = 1 },
    .{ .name = "movdir64b", .first = 713, .count = 2 },
    .{ .name = "movdiri", .first = 715, .count = 2 },
    .{ .name = "movdq2q", .first = 717, .count = 1 },
    .{ .name = "movdqa", .first = 718, .count = 2 },
    .{ .name = "movdqu", .first = 720, .count = 2 },
    .{ .name = "movhlps", .first = 722, .count = 1 },
    .{ .name = "movhpd", .first = 723, .count = 2 },
    .{ .name = "movhps", .first = 725, .count = 2 },
    .{ .name = "movlhps", .first = 727, .count = 1 },
    .{ .name = "movlpd", .first = 728, .count = 2 },
    .{ .name = "movlps", .first = 730, .count = 2 },
    .{ .name = "movmskpd", .first = 732, .count = 2 },
    .{ .name = "movmskps", .first = 734, .count = 2 },
    .{ .name = "movntdq", .first = 736, .count = 1 },
    .{ .name = "movntdqa", .first = 737, .count = 1 },
    .{ .name = "movnti", .first = 738, .count = 2 },
    .{ .name = "movntpd", .first = 740, .count = 1 },
    .{ .name = "movntps", .first = 741, .count = 1 },
    .{ .name = "movntq", .first = 742, .count = 1 },
    .{ .name = "movq", .first = 743, .count = 8 },
    .{ .name = "movq2dq", .first = 751, .count = 1 },
    .{ .name = "movsb", .first = 752, .count = 1 },
    .{ .name = "movsd", .first = 753, .count = 3 },
    .{ .name = "movshdup", .first = 756, .count = 1 },
    .{ .name = "movsldup", .first = 757, .count = 1 },
    .{ .name = "movsq", .first = 758, .count = 1 },
    .{ .name = "movss", .first = 759, .count = 2 },
    .{ .name = "movsw", .first = 761, .count = 1 },
    .{ .name = "movsx", .first = 762, .count = 5 },
    .{ .name = "movsxd", .first = 767, .count = 2 },
    .{ .name = "movupd", .first = 769, .count = 2 },
    .{ .name = "movups", .first = 771, .count = 2 },
    .{ .name = "movzx", .first = 773, .count = 5 },
    .{ .name = "mpsadbw", .first = 778, .count = 1 },
    .{ .name = "mul", .first = 779, .count = 4 },
    .{ .name = "mulpd", .first = 783, .count = 1 },
    .{ .name = "mulps", .first = 784, .count = 1 },
    .{ .name = "mulsd", .first = 785, .count = 1 },
    .{ .name = "mulss", .first = 786, .count = 1 },
    .{ .name = "mulx", .first = 787, .count = 2 },
    .{ .name = "mwait", .first = 789, .count = 1 },
    .{ .name = "mwaitx", .first = 790, .count = 1 },
    .{ .name = "neg", .first = 791, .count = 4 },
    .{ .name = "nop", .first = 795, .count = 4 },
    .{ .name = "not", .first = 799, .count = 4 },
    .{ .name = "or", .first = 803, .count = 19 },
    .{ .name = "orpd", .first = 822, .count = 1 },
    .{ .name = "orps", .first = 823, .count = 1 },
    .{ .name = "out", .first = 824, .count = 6 },
    .{ .name = "outsb", .first = 830, .count = 1 },
    .{ .name = "outsd", .first = 831, .count = 1 },
    .{ .name = "outsw", .first = 832, .count = 1 },
    .{ .name = "pabsb", .first = 833, .count = 2 },
    .{ .name = "pabsd", .first = 835, .count = 2 },
    .{ .name = "pabsw", .first = 837, .count = 2 },
    .{ .name = "packssdw", .first = 839, .count = 2 },
    .{ .name = "packsswb", .first = 841, .count = 2 },
    .{ .name = "packusdw", .first = 843, .count = 1 },
    .{ .name = "packuswb", .first = 844, .count = 2 },
    .{ .name = "paddb", .first = 846, .count = 2 },
    .{ .name = "paddd", .first = 848, .count = 2 },
    .{ .name = "paddq", .first = 850, .count = 2 },
    .{ .name = "paddsb", .first = 852, .count = 2 },
    .{ .name = "paddsw", .first = 854, .count = 2 },
    .{ .name = "paddusb", .first = 856, .count = 2 },
    .{ .name = "paddusw", .first = 858, .count = 2 },
    .{ .name = "paddw", .first = 860, .count = 2 },
    .{ .name = "palignr", .first = 862, .count = 2 },
    .{ .name = "pand", .first = 864, .count = 2 },
    .{ .name = "pandn", .first = 866, .count = 2 },
    .{ .name = "pause", .first = 868, .count = 1 },
    .{ .name = "pavgb", .first = 869, .count = 2 },
    .{ .name = "pavgw", .first = 871, .count = 2 },
    .{ .name = "pblendvb", .first = 873, .count = 2 },
    .{ .name = "pblendw", .first = 875, .count = 1 },
    .{ .name = "pclmulqdq", .first = 876, .count = 1 },
    .{ .name = "pcmpeqb", .first = 877, .count = 2 },
    .{ .name = "pcmpeqd", .first = 879, .count = 2 },
    .{ .name = "pcmpeqq", .first = 881, .count = 1 },
    .{ .name = "pcmpeqw", .first = 882, .count = 2 },
    .{ .name = "pcmpestri", .first = 884, .count = 1 },
    .{ .name = "pcmpestrm", .first = 885, .count = 1 },
    .{ .name = "pcmpgtb", .first = 886, .count = 2 },
    .{ .name = "pcmpgtd", .first = 888, .count = 2 },
    .{ .name = "pcmpgtq", .first = 890, .count = 1 },
    .{ .name = "pcmpgtw", .first = 891, .count = 2 },
    .{ .name = "pcmpistri", .first = 893, .count = 1 },
    .{ .name = "pcmpistrm", .first = 894, .count = 1 },
    .{ .name = "pconfig", .first = 895, .count = 1 },
    .{ .name = "pdep", .first = 896, .count = 2 },
    .{ .name = "pext", .first = 898, .count = 2 },
    .{ .name = "pextrb", .first = 900, .count = 1 },
    .{ .name = "pextrd", .first = 901, .count = 1 },
    .{ .name = "pextrq", .first = 902, .count = 1 },
    .{ .name = "pextrw", .first = 903, .count = 3 },
    .{ .name = "phaddd", .first = 906, .count = 2 },
    .{ .name = "phaddsw", .first = 908, .count = 2 },
    .{ .name = "phaddw", .first = 910, .count = 2 },
    .{ .name = "phminposuw", .first = 912, .count = 1 },
    .{ .name = "phsubd", .first = 913, .count = 2 },
    .{ .name = "phsubsw", .first = 915, .count = 2 },
    .{ .name = "phsubw", .first = 917, .count = 2 },
    .{ .name = "pinsrb", .first = 919, .count = 1 },
    .{ .name = "pinsrd", .first = 920, .count = 1 },
    .{ .name = "pinsrq", .first = 921, .count = 1 },
    .{ .name = "pinsrw", .first = 922, .count = 2 },
    .{ .name = "pmaddubsw", .first = 924, .count = 2 },
    .{ .name = "pmaddwd", .first = 926, .count = 2 },
    .{ .name = "pmaxsb", .first = 928, .count = 1 },
    .{ .name = "pmaxsd", .first = 929, .count = 1 },
    .{ .name = "pmaxsw", .first = 930, .count = 2 },
    .{ .name = "pmaxub", .first = 932, .count = 2 },
    .{ .name = "pmaxud", .first = 934, .count = 1 },
    .{ .name = "pmaxuw", .first = 935, .count = 1 },
    .{ .name = "pminsb", .first = 936, .count = 1 },
    .{ .name = "pminsd", .first = 937, .count = 1 },
    .{ .name = "pminsw", .first = 938, .count = 2 },
    .{ .name = "pminub", .first = 940, .count = 2 },
    .{ .name = "pminud", .first = 942, .count = 1 },
    .{ .name = "pminuw", .first = 943, .count = 1 },
    .{ .name = "pmovmskb", .first = 944, .count = 3 },
    .{ .name = "pmovsxbd", .first = 947, .count = 1 },
    .{ .name = "pmovsxbq", .first = 948, .count = 1 },
    .{ .name = "pmovsxbw", .first = 949, .count = 1 },
    .{ .name = "pmovsxdq", .first = 950, .count = 1 },
    .{ .name = "pmovsxwd", .first = 951, .count = 1 },
    .{ .name = "pmovsxwq", .first = 952, .count = 1 },
    .{ .name = "pmovzxbd", .first = 953, .count = 1 },
    .{ .name = "pmovzxbq", .first = 954, .count = 1 },
    .{ .name = "pmovzxbw", .first = 955, .count = 1 },
    .{ .name = "pmovzxdq", .first = 956, .count = 1 },
    .{ .name = "pmovzxwd", .first = 957, .count = 1 },
    .{ .name = "pmovzxwq", .first = 958, .count = 1 },
    .{ .name = "pmuldq", .first = 959, .count = 1 },
    .{ .name = "pmulhrsw", .first = 960, .count = 2 },
    .{ .name = "pmulhuw", .first = 962, .count = 2 },
    .{ .name = "pmulhw", .first = 964, .count = 2 },
    .{ .name = "pmulld", .first = 966, .count = 1 },
    .{ .name = "pmullw", .first = 967, .count = 2 },
    .{ .name = "pmuludq", .first = 969, .count = 2 },
    .{ .name = "pop", .first = 971, .count = 11 },
    .{ .name = "popa", .first = 982, .count = 1 },
    .{ .name = "popad", .first = 983, .count = 1 },
    .{ .name = "popal", .first = 984, .count = 1 },
    .{ .name = "popcnt", .first = 985, .count = 3 },
    .{ .name = "popf", .first = 988, .count = 1 },
    .{ .name = "popfd", .first = 989, .count = 1 },
    .{ .name = "popfq", .first = 990, .count = 1 },
    .{ .name = "popfw", .first = 991, .count = 1 },
    .{ .name = "por", .first = 992, .count = 2 },
    .{ .name = "prefetch", .first = 994, .count = 1 },
    .{ .name = "prefetchit0", .first = 995, .count = 1 },
    .{ .name = "prefetchit1", .first = 996, .count = 1 },
    .{ .name = "prefetchnta", .first = 997, .count = 1 },
    .{ .name = "prefetcht0", .first = 998, .count = 1 },
    .{ .name = "prefetcht1", .first = 999, .count = 1 },
    .{ .name = "prefetcht2", .first = 1000, .count = 1 },
    .{ .name = "prefetchw", .first = 1001, .count = 1 },
    .{ .name = "prefetchwt1", .first = 1002, .count = 1 },
    .{ .name = "psadbw", .first = 1003, .count = 2 },
    .{ .name = "pshufb", .first = 1005, .count = 2 },
    .{ .name = "pshufd", .first = 1007, .count = 1 },
    .{ .name = "pshufhw", .first = 1008, .count = 1 },
    .{ .name = "pshuflw", .first = 1009, .count = 1 },
    .{ .name = "pshufw", .first = 1010, .count = 1 },
    .{ .name = "psignb", .first = 1011, .count = 2 },
    .{ .name = "psignd", .first = 1013, .count = 2 },
    .{ .name = "psignw", .first = 1015, .count = 2 },
    .{ .name = "pslld", .first = 1017, .count = 4 },
    .{ .name = "pslldq", .first = 1021, .count = 1 },
    .{ .name = "psllq", .first = 1022, .count = 4 },
    .{ .name = "psllw", .first = 1026, .count = 4 },
    .{ .name = "psmash", .first = 1030, .count = 1 },
    .{ .name = "psrad", .first = 1031, .count = 4 },
    .{ .name = "psraw", .first = 1035, .count = 4 },
    .{ .name = "psrld", .first = 1039, .count = 4 },
    .{ .name = "psrldq", .first = 1043, .count = 1 },
    .{ .name = "psrlq", .first = 1044, .count = 4 },
    .{ .name = "psrlw", .first = 1048, .count = 4 },
    .{ .name = "psubb", .first = 1052, .count = 2 },
    .{ .name = "psubd", .first = 1054, .count = 2 },
    .{ .name = "psubq", .first = 1056, .count = 2 },
    .{ .name = "psubsb", .first = 1058, .count = 2 },
    .{ .name = "psubsw", .first = 1060, .count = 2 },
    .{ .name = "psubusb", .first = 1062, .count = 2 },
    .{ .name = "psubusw", .first = 1064, .count = 2 },
    .{ .name = "psubw", .first = 1066, .count = 2 },
    .{ .name = "ptest", .first = 1068, .count = 1 },
    .{ .name = "ptwrite", .first = 1069, .count = 2 },
    .{ .name = "punpckhbw", .first = 1071, .count = 2 },
    .{ .name = "punpckhdq", .first = 1073, .count = 2 },
    .{ .name = "punpckhqdq", .first = 1075, .count = 1 },
    .{ .name = "punpckhwd", .first = 1076, .count = 2 },
    .{ .name = "punpcklbw", .first = 1078, .count = 2 },
    .{ .name = "punpckldq", .first = 1080, .count = 2 },
    .{ .name = "punpcklqdq", .first = 1082, .count = 1 },
    .{ .name = "punpcklwd", .first = 1083, .count = 2 },
    .{ .name = "push", .first = 1085, .count = 15 },
    .{ .name = "pusha", .first = 1100, .count = 1 },
    .{ .name = "pushad", .first = 1101, .count = 1 },
    .{ .name = "pushal", .first = 1102, .count = 1 },
    .{ .name = "pushf", .first = 1103, .count = 1 },
    .{ .name = "pushfd", .first = 1104, .count = 1 },
    .{ .name = "pushfq", .first = 1105, .count = 1 },
    .{ .name = "pushfw", .first = 1106, .count = 1 },
    .{ .name = "pushw", .first = 1107, .count = 4 },
    .{ .name = "pvalidate", .first = 1111, .count = 1 },
    .{ .name = "pxor", .first = 1112, .count = 2 },
    .{ .name = "rcl", .first = 1114, .count = 12 },
    .{ .name = "rcpps", .first = 1126, .count = 1 },
    .{ .name = "rcpss", .first = 1127, .count = 1 },
    .{ .name = "rcr", .first = 1128, .count = 12 },
    .{ .name = "rdfsbase", .first = 1140, .count = 2 },
    .{ .name = "rdgsbase", .first = 1142, .count = 2 },
    .{ .name = "rdmsr", .first = 1144, .count = 1 },
    .{ .name = "rdmsrlist", .first = 1145, .count = 1 },
    .{ .name = "rdpid", .first = 1146, .count = 2 },
    .{ .name = "rdpkru", .first = 1148, .count = 1 },
    .{ .name = "rdpmc", .first = 1149, .count = 1 },
    .{ .name = "rdpru", .first = 1150, .count = 1 },
    .{ .name = "rdrand", .first = 1151, .count = 3 },
    .{ .name = "rdseed", .first = 1154, .count = 3 },
    .{ .name = "rdsspd", .first = 1157, .count = 1 },
    .{ .name = "rdsspq", .first = 1158, .count = 1 },
    .{ .name = "rdtsc", .first = 1159, .count = 1 },
    .{ .name = "rdtscp", .first = 1160, .count = 1 },
    .{ .name = "ret", .first = 1161, .count = 2 },
    .{ .name = "retf", .first = 1163, .count = 1 },
    .{ .name = "retfq", .first = 1164, .count = 1 },
    .{ .name = "retw", .first = 1165, .count = 2 },
    .{ .name = "rmpadjust", .first = 1167, .count = 1 },
    .{ .name = "rmpupdate", .first = 1168, .count = 1 },
    .{ .name = "rol", .first = 1169, .count = 12 },
    .{ .name = "ror", .first = 1181, .count = 12 },
    .{ .name = "rorx", .first = 1193, .count = 2 },
    .{ .name = "roundpd", .first = 1195, .count = 1 },
    .{ .name = "roundps", .first = 1196, .count = 1 },
    .{ .name = "roundsd", .first = 1197, .count = 1 },
    .{ .name = "roundss", .first = 1198, .count = 1 },
    .{ .name = "rsm", .first = 1199, .count = 1 },
    .{ .name = "rsqrtps", .first = 1200, .count = 1 },
    .{ .name = "rsqrtss", .first = 1201, .count = 1 },
    .{ .name = "rstorssp", .first = 1202, .count = 1 },
    .{ .name = "sahf", .first = 1203, .count = 1 },
    .{ .name = "sal", .first = 1204, .count = 12 },
    .{ .name = "salc", .first = 1216, .count = 1 },
    .{ .name = "sar", .first = 1217, .count = 12 },
    .{ .name = "sarx", .first = 1229, .count = 2 },
    .{ .name = "saveprevssp", .first = 1231, .count = 1 },
    .{ .name = "sbb", .first = 1232, .count = 19 },
    .{ .name = "scasb", .first = 1251, .count = 1 },
    .{ .name = "scasd", .first = 1252, .count = 1 },
    .{ .name = "scasq", .first = 1253, .count = 1 },
    .{ .name = "scasw", .first = 1254, .count = 1 },
    .{ .name = "seamcall", .first = 1255, .count = 1 },
    .{ .name = "seamops", .first = 1256, .count = 1 },
    .{ .name = "seamret", .first = 1257, .count = 1 },
    .{ .name = "senduipi", .first = 1258, .count = 1 },
    .{ .name = "serialize", .first = 1259, .count = 1 },
    .{ .name = "seta", .first = 1260, .count = 1 },
    .{ .name = "setae", .first = 1261, .count = 1 },
    .{ .name = "setb", .first = 1262, .count = 1 },
    .{ .name = "setbe", .first = 1263, .count = 1 },
    .{ .name = "setc", .first = 1264, .count = 1 },
    .{ .name = "sete", .first = 1265, .count = 1 },
    .{ .name = "setg", .first = 1266, .count = 1 },
    .{ .name = "setge", .first = 1267, .count = 1 },
    .{ .name = "setl", .first = 1268, .count = 1 },
    .{ .name = "setle", .first = 1269, .count = 1 },
    .{ .name = "setna", .first = 1270, .count = 1 },
    .{ .name = "setnae", .first = 1271, .count = 1 },
    .{ .name = "setnb", .first = 1272, .count = 1 },
    .{ .name = "setnbe", .first = 1273, .count = 1 },
    .{ .name = "setnc", .first = 1274, .count = 1 },
    .{ .name = "setne", .first = 1275, .count = 1 },
    .{ .name = "setng", .first = 1276, .count = 1 },
    .{ .name = "setnge", .first = 1277, .count = 1 },
    .{ .name = "setnl", .first = 1278, .count = 1 },
    .{ .name = "setnle", .first = 1279, .count = 1 },
    .{ .name = "setno", .first = 1280, .count = 1 },
    .{ .name = "setnp", .first = 1281, .count = 1 },
    .{ .name = "setns", .first = 1282, .count = 1 },
    .{ .name = "setnz", .first = 1283, .count = 1 },
    .{ .name = "seto", .first = 1284, .count = 1 },
    .{ .name = "setp", .first = 1285, .count = 1 },
    .{ .name = "setpe", .first = 1286, .count = 1 },
    .{ .name = "setpo", .first = 1287, .count = 1 },
    .{ .name = "sets", .first = 1288, .count = 1 },
    .{ .name = "setssbsy", .first = 1289, .count = 1 },
    .{ .name = "setz", .first = 1290, .count = 1 },
    .{ .name = "sfence", .first = 1291, .count = 1 },
    .{ .name = "sgdt", .first = 1292, .count = 1 },
    .{ .name = "sgdtq", .first = 1293, .count = 1 },
    .{ .name = "sha1msg1", .first = 1294, .count = 1 },
    .{ .name = "sha1msg2", .first = 1295, .count = 1 },
    .{ .name = "sha1nexte", .first = 1296, .count = 1 },
    .{ .name = "sha1rnds4", .first = 1297, .count = 1 },
    .{ .name = "sha256msg1", .first = 1298, .count = 1 },
    .{ .name = "sha256msg2", .first = 1299, .count = 1 },
    .{ .name = "sha256rnds2", .first = 1300, .count = 2 },
    .{ .name = "shl", .first = 1302, .count = 12 },
    .{ .name = "shld", .first = 1314, .count = 6 },
    .{ .name = "shlx", .first = 1320, .count = 2 },
    .{ .name = "shr", .first = 1322, .count = 12 },
    .{ .name = "shrd", .first = 1334, .count = 6 },
    .{ .name = "shrx", .first = 1340, .count = 2 },
    .{ .name = "shufpd", .first = 1342, .count = 1 },
    .{ .name = "shufps", .first = 1343, .count = 1 },
    .{ .name = "sidt", .first = 1344, .count = 1 },
    .{ .name = "sidtq", .first = 1345, .count = 1 },
    .{ .name = "skinit", .first = 1346, .count = 1 },
    .{ .name = "sldt", .first = 1347, .count = 4 },
    .{ .name = "smsw", .first = 1351, .count = 3 },
    .{ .name = "sqrtpd", .first = 1354, .count = 1 },
    .{ .name = "sqrtps", .first = 1355, .count = 1 },
    .{ .name = "sqrtsd", .first = 1356, .count = 1 },
    .{ .name = "sqrtss", .first = 1357, .count = 1 },
    .{ .name = "stac", .first = 1358, .count = 1 },
    .{ .name = "stc", .first = 1359, .count = 1 },
    .{ .name = "std", .first = 1360, .count = 1 },
    .{ .name = "stgi", .first = 1361, .count = 1 },
    .{ .name = "sti", .first = 1362, .count = 1 },
    .{ .name = "stmxcsr", .first = 1363, .count = 1 },
    .{ .name = "stosb", .first = 1364, .count = 1 },
    .{ .name = "stosd", .first = 1365, .count = 1 },
    .{ .name = "stosq", .first = 1366, .count = 1 },
    .{ .name = "stosw", .first = 1367, .count = 1 },
    .{ .name = "str", .first = 1368, .count = 4 },
    .{ .name = "stui", .first = 1372, .count = 1 },
    .{ .name = "sub", .first = 1373, .count = 19 },
    .{ .name = "subpd", .first = 1392, .count = 1 },
    .{ .name = "subps", .first = 1393, .count = 1 },
    .{ .name = "subsd", .first = 1394, .count = 1 },
    .{ .name = "subss", .first = 1395, .count = 1 },
    .{ .name = "swapgs", .first = 1396, .count = 1 },
    .{ .name = "syscall", .first = 1397, .count = 1 },
    .{ .name = "sysenter", .first = 1398, .count = 1 },
    .{ .name = "sysexit", .first = 1399, .count = 1 },
    .{ .name = "sysexitl", .first = 1400, .count = 1 },
    .{ .name = "sysexitq", .first = 1401, .count = 1 },
    .{ .name = "sysret", .first = 1402, .count = 1 },
    .{ .name = "sysretl", .first = 1403, .count = 1 },
    .{ .name = "sysretq", .first = 1404, .count = 1 },
    .{ .name = "tdcall", .first = 1405, .count = 1 },
    .{ .name = "test", .first = 1406, .count = 12 },
    .{ .name = "testui", .first = 1418, .count = 1 },
    .{ .name = "tlbsync", .first = 1419, .count = 1 },
    .{ .name = "tpause", .first = 1420, .count = 1 },
    .{ .name = "tzcnt", .first = 1421, .count = 3 },
    .{ .name = "ucomisd", .first = 1424, .count = 1 },
    .{ .name = "ucomiss", .first = 1425, .count = 1 },
    .{ .name = "ud0", .first = 1426, .count = 1 },
    .{ .name = "ud1", .first = 1427, .count = 1 },
    .{ .name = "ud2", .first = 1428, .count = 1 },
    .{ .name = "ud2a", .first = 1429, .count = 1 },
    .{ .name = "ud2b", .first = 1430, .count = 1 },
    .{ .name = "uiret", .first = 1431, .count = 1 },
    .{ .name = "umonitor", .first = 1432, .count = 1 },
    .{ .name = "umwait", .first = 1433, .count = 1 },
    .{ .name = "unpckhpd", .first = 1434, .count = 1 },
    .{ .name = "unpckhps", .first = 1435, .count = 1 },
    .{ .name = "unpcklpd", .first = 1436, .count = 1 },
    .{ .name = "unpcklps", .first = 1437, .count = 1 },
    .{ .name = "vaddpd", .first = 1438, .count = 2 },
    .{ .name = "vaddps", .first = 1440, .count = 2 },
    .{ .name = "vaddsd", .first = 1442, .count = 1 },
    .{ .name = "vaddss", .first = 1443, .count = 1 },
    .{ .name = "vaddsubpd", .first = 1444, .count = 2 },
    .{ .name = "vaddsubps", .first = 1446, .count = 2 },
    .{ .name = "vaesdec", .first = 1448, .count = 2 },
    .{ .name = "vaesdeclast", .first = 1450, .count = 2 },
    .{ .name = "vaesenc", .first = 1452, .count = 2 },
    .{ .name = "vaesenclast", .first = 1454, .count = 2 },
    .{ .name = "vaesimc", .first = 1456, .count = 1 },
    .{ .name = "vaeskeygenassist", .first = 1457, .count = 1 },
    .{ .name = "vandnpd", .first = 1458, .count = 2 },
    .{ .name = "vandnps", .first = 1460, .count = 2 },
    .{ .name = "vandpd", .first = 1462, .count = 2 },
    .{ .name = "vandps", .first = 1464, .count = 2 },
    .{ .name = "vblendpd", .first = 1466, .count = 2 },
    .{ .name = "vblendps", .first = 1468, .count = 2 },
    .{ .name = "vblendvpd", .first = 1470, .count = 2 },
    .{ .name = "vblendvps", .first = 1472, .count = 2 },
    .{ .name = "vbroadcastf128", .first = 1474, .count = 1 },
    .{ .name = "vbroadcasti128", .first = 1475, .count = 1 },
    .{ .name = "vbroadcastsd", .first = 1476, .count = 2 },
    .{ .name = "vbroadcastss", .first = 1478, .count = 4 },
    .{ .name = "vcmppd", .first = 1482, .count = 2 },
    .{ .name = "vcmpps", .first = 1484, .count = 2 },
    .{ .name = "vcmpsd", .first = 1486, .count = 1 },
    .{ .name = "vcmpss", .first = 1487, .count = 1 },
    .{ .name = "vcomisd", .first = 1488, .count = 1 },
    .{ .name = "vcomiss", .first = 1489, .count = 1 },
    .{ .name = "vcvtdq2pd", .first = 1490, .count = 2 },
    .{ .name = "vcvtdq2ps", .first = 1492, .count = 2 },
    .{ .name = "vcvtpd2dq", .first = 1494, .count = 2 },
    .{ .name = "vcvtpd2ps", .first = 1496, .count = 2 },
    .{ .name = "vcvtph2ps", .first = 1498, .count = 2 },
    .{ .name = "vcvtps2dq", .first = 1500, .count = 2 },
    .{ .name = "vcvtps2pd", .first = 1502, .count = 2 },
    .{ .name = "vcvtps2ph", .first = 1504, .count = 2 },
    .{ .name = "vcvtsd2si", .first = 1506, .count = 2 },
    .{ .name = "vcvtsd2ss", .first = 1508, .count = 1 },
    .{ .name = "vcvtsi2sd", .first = 1509, .count = 2 },
    .{ .name = "vcvtsi2ss", .first = 1511, .count = 2 },
    .{ .name = "vcvtss2sd", .first = 1513, .count = 1 },
    .{ .name = "vcvtss2si", .first = 1514, .count = 2 },
    .{ .name = "vcvttpd2dq", .first = 1516, .count = 2 },
    .{ .name = "vcvttps2dq", .first = 1518, .count = 2 },
    .{ .name = "vcvttsd2si", .first = 1520, .count = 2 },
    .{ .name = "vcvttss2si", .first = 1522, .count = 2 },
    .{ .name = "vdivpd", .first = 1524, .count = 2 },
    .{ .name = "vdivps", .first = 1526, .count = 2 },
    .{ .name = "vdivsd", .first = 1528, .count = 1 },
    .{ .name = "vdivss", .first = 1529, .count = 1 },
    .{ .name = "vdppd", .first = 1530, .count = 1 },
    .{ .name = "vdpps", .first = 1531, .count = 2 },
    .{ .name = "verr", .first = 1533, .count = 1 },
    .{ .name = "verw", .first = 1534, .count = 1 },
    .{ .name = "vextractf128", .first = 1535, .count = 1 },
    .{ .name = "vextracti128", .first = 1536, .count = 1 },
    .{ .name = "vextractps", .first = 1537, .count = 1 },
    .{ .name = "vfmadd132pd", .first = 1538, .count = 2 },
    .{ .name = "vfmadd132ps", .first = 1540, .count = 2 },
    .{ .name = "vfmadd132sd", .first = 1542, .count = 1 },
    .{ .name = "vfmadd132ss", .first = 1543, .count = 1 },
    .{ .name = "vfmadd213pd", .first = 1544, .count = 2 },
    .{ .name = "vfmadd213ps", .first = 1546, .count = 2 },
    .{ .name = "vfmadd213sd", .first = 1548, .count = 1 },
    .{ .name = "vfmadd213ss", .first = 1549, .count = 1 },
    .{ .name = "vfmadd231pd", .first = 1550, .count = 2 },
    .{ .name = "vfmadd231ps", .first = 1552, .count = 2 },
    .{ .name = "vfmadd231sd", .first = 1554, .count = 1 },
    .{ .name = "vfmadd231ss", .first = 1555, .count = 1 },
    .{ .name = "vfmaddsub132pd", .first = 1556, .count = 2 },
    .{ .name = "vfmaddsub132ps", .first = 1558, .count = 2 },
    .{ .name = "vfmaddsub213pd", .first = 1560, .count = 2 },
    .{ .name = "vfmaddsub213ps", .first = 1562, .count = 2 },
    .{ .name = "vfmaddsub231pd", .first = 1564, .count = 2 },
    .{ .name = "vfmaddsub231ps", .first = 1566, .count = 2 },
    .{ .name = "vfmsub132pd", .first = 1568, .count = 2 },
    .{ .name = "vfmsub132ps", .first = 1570, .count = 2 },
    .{ .name = "vfmsub132sd", .first = 1572, .count = 1 },
    .{ .name = "vfmsub132ss", .first = 1573, .count = 1 },
    .{ .name = "vfmsub213pd", .first = 1574, .count = 2 },
    .{ .name = "vfmsub213ps", .first = 1576, .count = 2 },
    .{ .name = "vfmsub213sd", .first = 1578, .count = 1 },
    .{ .name = "vfmsub213ss", .first = 1579, .count = 1 },
    .{ .name = "vfmsub231pd", .first = 1580, .count = 2 },
    .{ .name = "vfmsub231ps", .first = 1582, .count = 2 },
    .{ .name = "vfmsub231sd", .first = 1584, .count = 1 },
    .{ .name = "vfmsub231ss", .first = 1585, .count = 1 },
    .{ .name = "vfmsubadd132pd", .first = 1586, .count = 2 },
    .{ .name = "vfmsubadd132ps", .first = 1588, .count = 2 },
    .{ .name = "vfmsubadd213pd", .first = 1590, .count = 2 },
    .{ .name = "vfmsubadd213ps", .first = 1592, .count = 2 },
    .{ .name = "vfmsubadd231pd", .first = 1594, .count = 2 },
    .{ .name = "vfmsubadd231ps", .first = 1596, .count = 2 },
    .{ .name = "vfnmadd132pd", .first = 1598, .count = 2 },
    .{ .name = "vfnmadd132ps", .first = 1600, .count = 2 },
    .{ .name = "vfnmadd132sd", .first = 1602, .count = 1 },
    .{ .name = "vfnmadd132ss", .first = 1603, .count = 1 },
    .{ .name = "vfnmadd213pd", .first = 1604, .count = 2 },
    .{ .name = "vfnmadd213ps", .first = 1606, .count = 2 },
    .{ .name = "vfnmadd213sd", .first = 1608, .count = 1 },
    .{ .name = "vfnmadd213ss", .first = 1609, .count = 1 },
    .{ .name = "vfnmadd231pd", .first = 1610, .count = 2 },
    .{ .name = "vfnmadd231ps", .first = 1612, .count = 2 },
    .{ .name = "vfnmadd231sd", .first = 1614, .count = 1 },
    .{ .name = "vfnmadd231ss", .first = 1615, .count = 1 },
    .{ .name = "vfnmsub132pd", .first = 1616, .count = 2 },
    .{ .name = "vfnmsub132ps", .first = 1618, .count = 2 },
    .{ .name = "vfnmsub132sd", .first = 1620, .count = 1 },
    .{ .name = "vfnmsub132ss", .first = 1621, .count = 1 },
    .{ .name = "vfnmsub213pd", .first = 1622, .count = 2 },
    .{ .name = "vfnmsub213ps", .first = 1624, .count = 2 },
    .{ .name = "vfnmsub213sd", .first = 1626, .count = 1 },
    .{ .name = "vfnmsub213ss", .first = 1627, .count = 1 },
    .{ .name = "vfnmsub231pd", .first = 1628, .count = 2 },
    .{ .name = "vfnmsub231ps", .first = 1630, .count = 2 },
    .{ .name = "vfnmsub231sd", .first = 1632, .count = 1 },
    .{ .name = "vfnmsub231ss", .first = 1633, .count = 1 },
    .{ .name = "vgf2p8affineinvqb", .first = 1634, .count = 2 },
    .{ .name = "vgf2p8affineqb", .first = 1636, .count = 2 },
    .{ .name = "vgf2p8mulb", .first = 1638, .count = 2 },
    .{ .name = "vhaddpd", .first = 1640, .count = 2 },
    .{ .name = "vhaddps", .first = 1642, .count = 2 },
    .{ .name = "vinsertf128", .first = 1644, .count = 1 },
    .{ .name = "vinserti128", .first = 1645, .count = 1 },
    .{ .name = "vinsertps", .first = 1646, .count = 1 },
    .{ .name = "vlddqu", .first = 1647, .count = 2 },
    .{ .name = "vldmxcsr", .first = 1649, .count = 1 },
    .{ .name = "vmaskmovdqu", .first = 1650, .count = 1 },
    .{ .name = "vmaskmovpd", .first = 1651, .count = 4 },
    .{ .name = "vmaskmovps", .first = 1655, .count = 4 },
    .{ .name = "vmaxpd", .first = 1659, .count = 2 },
    .{ .name = "vmaxps", .first = 1661, .count = 2 },
    .{ .name = "vmaxsd", .first = 1663, .count = 1 },
    .{ .name = "vmaxss", .first = 1664, .count = 1 },
    .{ .name = "vmcall", .first = 1665, .count = 1 },
    .{ .name = "vmclear", .first = 1666, .count = 1 },
    .{ .name = "vmfunc", .first = 1667, .count = 1 },
    .{ .name = "vmgexit", .first = 1668, .count = 1 },
    .{ .name = "vminpd", .first = 1669, .count = 2 },
    .{ .name = "vminps", .first = 1671, .count = 2 },
    .{ .name = "vminsd", .first = 1673, .count = 1 },
    .{ .name = "vminss", .first = 1674, .count = 1 },
    .{ .name = "vmlaunch", .first = 1675, .count = 1 },
    .{ .name = "vmload", .first = 1676, .count = 1 },
    .{ .name = "vmmcall", .first = 1677, .count = 1 },
    .{ .name = "vmovapd", .first = 1678, .count = 4 },
    .{ .name = "vmovaps", .first = 1682, .count = 4 },
    .{ .name = "vmovd", .first = 1686, .count = 2 },
    .{ .name = "vmovddup", .first = 1688, .count = 2 },
    .{ .name = "vmovdqa", .first = 1690, .count = 4 },
    .{ .name = "vmovdqu", .first = 1694, .count = 4 },
    .{ .name = "vmovhlps", .first = 1698, .count = 1 },
    .{ .name = "vmovhpd", .first = 1699, .count = 2 },
    .{ .name = "vmovhps", .first = 1701, .count = 2 },
    .{ .name = "vmovlhps", .first = 1703, .count = 1 },
    .{ .name = "vmovlpd", .first = 1704, .count = 2 },
    .{ .name = "vmovlps", .first = 1706, .count = 2 },
    .{ .name = "vmovmskpd", .first = 1708, .count = 4 },
    .{ .name = "vmovmskps", .first = 1712, .count = 4 },
    .{ .name = "vmovntdq", .first = 1716, .count = 2 },
    .{ .name = "vmovntdqa", .first = 1718, .count = 2 },
    .{ .name = "vmovntpd", .first = 1720, .count = 2 },
    .{ .name = "vmovntps", .first = 1722, .count = 2 },
    .{ .name = "vmovq", .first = 1724, .count = 4 },
    .{ .name = "vmovsd", .first = 1728, .count = 4 },
    .{ .name = "vmovshdup", .first = 1732, .count = 2 },
    .{ .name = "vmovsldup", .first = 1734, .count = 2 },
    .{ .name = "vmovss", .first = 1736, .count = 4 },
    .{ .name = "vmovupd", .first = 1740, .count = 4 },
    .{ .name = "vmovups", .first = 1744, .count = 4 },
    .{ .name = "vmpsadbw", .first = 1748, .count = 2 },
    .{ .name = "vmptrld", .first = 1750, .count = 1 },
    .{ .name = "vmptrst", .first = 1751, .count = 1 },
    .{ .name = "vmread", .first = 1752, .count = 2 },
    .{ .name = "vmresume", .first = 1754, .count = 1 },
    .{ .name = "vmrun", .first = 1755, .count = 1 },
    .{ .name = "vmsave", .first = 1756, .count = 1 },
    .{ .name = "vmulpd", .first = 1757, .count = 2 },
    .{ .name = "vmulps", .first = 1759, .count = 2 },
    .{ .name = "vmulsd", .first = 1761, .count = 1 },
    .{ .name = "vmulss", .first = 1762, .count = 1 },
    .{ .name = "vmwrite", .first = 1763, .count = 2 },
    .{ .name = "vmxoff", .first = 1765, .count = 1 },
    .{ .name = "vmxon", .first = 1766, .count = 1 },
    .{ .name = "vorpd", .first = 1767, .count = 2 },
    .{ .name = "vorps", .first = 1769, .count = 2 },
    .{ .name = "vpabsb", .first = 1771, .count = 2 },
    .{ .name = "vpabsd", .first = 1773, .count = 2 },
    .{ .name = "vpabsw", .first = 1775, .count = 2 },
    .{ .name = "vpackssdw", .first = 1777, .count = 2 },
    .{ .name = "vpacksswb", .first = 1779, .count = 2 },
    .{ .name = "vpackusdw", .first = 1781, .count = 2 },
    .{ .name = "vpackuswb", .first = 1783, .count = 2 },
    .{ .name = "vpaddb", .first = 1785, .count = 2 },
    .{ .name = "vpaddd", .first = 1787, .count = 2 },
    .{ .name = "vpaddq", .first = 1789, .count = 2 },
    .{ .name = "vpaddsb", .first = 1791, .count = 2 },
    .{ .name = "vpaddsw", .first = 1793, .count = 2 },
    .{ .name = "vpaddusb", .first = 1795, .count = 2 },
    .{ .name = "vpaddusw", .first = 1797, .count = 2 },
    .{ .name = "vpaddw", .first = 1799, .count = 2 },
    .{ .name = "vpalignr", .first = 1801, .count = 2 },
    .{ .name = "vpand", .first = 1803, .count = 2 },
    .{ .name = "vpandn", .first = 1805, .count = 2 },
    .{ .name = "vpavgb", .first = 1807, .count = 2 },
    .{ .name = "vpavgw", .first = 1809, .count = 2 },
    .{ .name = "vpblendd", .first = 1811, .count = 2 },
    .{ .name = "vpblendvb", .first = 1813, .count = 2 },
    .{ .name = "vpblendw", .first = 1815, .count = 2 },
    .{ .name = "vpbroadcastb", .first = 1817, .count = 2 },
    .{ .name = "vpbroadcastd", .first = 1819, .count = 2 },
    .{ .name = "vpbroadcastq", .first = 1821, .count = 2 },
    .{ .name = "vpbroadcastw", .first = 1823, .count = 2 },
    .{ .name = "vpclmulqdq", .first = 1825, .count = 2 },
    .{ .name = "vpcmpeqb", .first = 1827, .count = 2 },
    .{ .name = "vpcmpeqd", .first = 1829, .count = 2 },
    .{ .name = "vpcmpeqq", .first = 1831, .count = 2 },
    .{ .name = "vpcmpeqw", .first = 1833, .count = 2 },
    .{ .name = "vpcmpestri", .first = 1835, .count = 1 },
    .{ .name = "vpcmpestrm", .first = 1836, .count = 1 },
    .{ .name = "vpcmpgtb", .first = 1837, .count = 2 },
    .{ .name = "vpcmpgtd", .first = 1839, .count = 2 },
    .{ .name = "vpcmpgtq", .first = 1841, .count = 2 },
    .{ .name = "vpcmpgtw", .first = 1843, .count = 2 },
    .{ .name = "vpcmpistri", .first = 1845, .count = 1 },
    .{ .name = "vpcmpistrm", .first = 1846, .count = 1 },
    .{ .name = "vpdpbusd", .first = 1847, .count = 2 },
    .{ .name = "vpdpbusds", .first = 1849, .count = 2 },
    .{ .name = "vpdpwssd", .first = 1851, .count = 2 },
    .{ .name = "vpdpwssds", .first = 1853, .count = 2 },
    .{ .name = "vperm2f128", .first = 1855, .count = 1 },
    .{ .name = "vperm2i128", .first = 1856, .count = 1 },
    .{ .name = "vpermd", .first = 1857, .count = 1 },
    .{ .name = "vpermilpd", .first = 1858, .count = 5 },
    .{ .name = "vpermilps", .first = 1863, .count = 3 },
    .{ .name = "vpermpd", .first = 1866, .count = 1 },
    .{ .name = "vpermps", .first = 1867, .count = 1 },
    .{ .name = "vpermq", .first = 1868, .count = 1 },
    .{ .name = "vpextrb", .first = 1869, .count = 1 },
    .{ .name = "vpextrd", .first = 1870, .count = 1 },
    .{ .name = "vpextrq", .first = 1871, .count = 1 },
    .{ .name = "vpextrw", .first = 1872, .count = 2 },
    .{ .name = "vphaddd", .first = 1874, .count = 3 },
    .{ .name = "vphaddsw", .first = 1877, .count = 3 },
    .{ .name = "vphaddw", .first = 1880, .count = 3 },
    .{ .name = "vphminposuw", .first = 1883, .count = 1 },
    .{ .name = "vphsubd", .first = 1884, .count = 1 },
    .{ .name = "vphsubsw", .first = 1885, .count = 1 },
    .{ .name = "vphsubw", .first = 1886, .count = 1 },
    .{ .name = "vpinsrb", .first = 1887, .count = 1 },
    .{ .name = "vpinsrd", .first = 1888, .count = 1 },
    .{ .name = "vpinsrq", .first = 1889, .count = 1 },
    .{ .name = "vpinsrw", .first = 1890, .count = 1 },
    .{ .name = "vpmaddubsw", .first = 1891, .count = 2 },
    .{ .name = "vpmaddwd", .first = 1893, .count = 2 },
    .{ .name = "vpmaskmovd", .first = 1895, .count = 4 },
    .{ .name = "vpmaskmovq", .first = 1899, .count = 4 },
    .{ .name = "vpmaxsb", .first = 1903, .count = 2 },
    .{ .name = "vpmaxsd", .first = 1905, .count = 2 },
    .{ .name = "vpmaxsw", .first = 1907, .count = 2 },
    .{ .name = "vpmaxub", .first = 1909, .count = 2 },
    .{ .name = "vpmaxud", .first = 1911, .count = 2 },
    .{ .name = "vpmaxuw", .first = 1913, .count = 2 },
    .{ .name = "vpminsb", .first = 1915, .count = 2 },
    .{ .name = "vpminsd", .first = 1917, .count = 2 },
    .{ .name = "vpminsw", .first = 1919, .count = 2 },
    .{ .name = "vpminub", .first = 1921, .count = 2 },
    .{ .name = "vpminud", .first = 1923, .count = 2 },
    .{ .name = "vpminuw", .first = 1925, .count = 2 },
    .{ .name = "vpmovmskb", .first = 1927, .count = 4 },
    .{ .name = "vpmovsxbd", .first = 1931, .count = 2 },
    .{ .name = "vpmovsxbq", .first = 1933, .count = 2 },
    .{ .name = "vpmovsxbw", .first = 1935, .count = 2 },
    .{ .name = "vpmovsxdq", .first = 1937, .count = 2 },
    .{ .name = "vpmovsxwd", .first = 1939, .count = 2 },
    .{ .name = "vpmovsxwq", .first = 1941, .count = 2 },
    .{ .name = "vpmovzxbd", .first = 1943, .count = 2 },
    .{ .name = "vpmovzxbq", .first = 1945, .count = 2 },
    .{ .name = "vpmovzxbw", .first = 1947, .count = 2 },
    .{ .name = "vpmovzxdq", .first = 1949, .count = 2 },
    .{ .name = "vpmovzxwd", .first = 1951, .count = 2 },
    .{ .name = "vpmovzxwq", .first = 1953, .count = 2 },
    .{ .name = "vpmuldq", .first = 1955, .count = 2 },
    .{ .name = "vpmulhrsw", .first = 1957, .count = 2 },
    .{ .name = "vpmulhuw", .first = 1959, .count = 2 },
    .{ .name = "vpmulhw", .first = 1961, .count = 2 },
    .{ .name = "vpmulld", .first = 1963, .count = 2 },
    .{ .name = "vpmullw", .first = 1965, .count = 2 },
    .{ .name = "vpmuludq", .first = 1967, .count = 2 },
    .{ .name = "vpor", .first = 1969, .count = 2 },
    .{ .name = "vpsadbw", .first = 1971, .count = 2 },
    .{ .name = "vpshufb", .first = 1973, .count = 2 },
    .{ .name = "vpshufd", .first = 1975, .count = 2 },
    .{ .name = "vpshufhw", .first = 1977, .count = 2 },
    .{ .name = "vpshuflw", .first = 1979, .count = 2 },
    .{ .name = "vpsignb", .first = 1981, .count = 2 },
    .{ .name = "vpsignd", .first = 1983, .count = 2 },
    .{ .name = "vpsignw", .first = 1985, .count = 2 },
    .{ .name = "vpslld", .first = 1987, .count = 4 },
    .{ .name = "vpslldq", .first = 1991, .count = 2 },
    .{ .name = "vpsllq", .first = 1993, .count = 4 },
    .{ .name = "vpsllvd", .first = 1997, .count = 2 },
    .{ .name = "vpsllvq", .first = 1999, .count = 2 },
    .{ .name = "vpsllw", .first = 2001, .count = 4 },
    .{ .name = "vpsrad", .first = 2005, .count = 4 },
    .{ .name = "vpsravd", .first = 2009, .count = 2 },
    .{ .name = "vpsraw", .first = 2011, .count = 4 },
    .{ .name = "vpsrld", .first = 2015, .count = 4 },
    .{ .name = "vpsrldq", .first = 2019, .count = 2 },
    .{ .name = "vpsrlq", .first = 2021, .count = 4 },
    .{ .name = "vpsrlvd", .first = 2025, .count = 2 },
    .{ .name = "vpsrlvq", .first = 2027, .count = 2 },
    .{ .name = "vpsrlw", .first = 2029, .count = 4 },
    .{ .name = "vpsubb", .first = 2033, .count = 2 },
    .{ .name = "vpsubd", .first = 2035, .count = 2 },
    .{ .name = "vpsubq", .first = 2037, .count = 2 },
    .{ .name = "vpsubsb", .first = 2039, .count = 2 },
    .{ .name = "vpsubsw", .first = 2041, .count = 2 },
    .{ .name = "vpsubusb", .first = 2043, .count = 2 },
    .{ .name = "vpsubusw", .first = 2045, .count = 2 },
    .{ .name = "vpsubw", .first = 2047, .count = 2 },
    .{ .name = "vptest", .first = 2049, .count = 2 },
    .{ .name = "vpunpckhbw", .first = 2051, .count = 2 },
    .{ .name = "vpunpckhdq", .first = 2053, .count = 2 },
    .{ .name = "vpunpckhqdq", .first = 2055, .count = 2 },
    .{ .name = "vpunpckhwd", .first = 2057, .count = 2 },
    .{ .name = "vpunpcklbw", .first = 2059, .count = 2 },
    .{ .name = "vpunpckldq", .first = 2061, .count = 2 },
    .{ .name = "vpunpcklqdq", .first = 2063, .count = 2 },
    .{ .name = "vpunpcklwd", .first = 2065, .count = 2 },
    .{ .name = "vpxor", .first = 2067, .count = 2 },
    .{ .name = "vrcpps", .first = 2069, .count = 2 },
    .{ .name = "vrcpss", .first = 2071, .count = 1 },
    .{ .name = "vroundpd", .first = 2072, .count = 2 },
    .{ .name = "vroundps", .first = 2074, .count = 2 },
    .{ .name = "vroundsd", .first = 2076, .count = 1 },
    .{ .name = "vroundss", .first = 2077, .count = 1 },
    .{ .name = "vrsqrtps", .first = 2078, .count = 2 },
    .{ .name = "vrsqrtss", .first = 2080, .count = 1 },
    .{ .name = "vshufpd", .first = 2081, .count = 2 },
    .{ .name = "vshufps", .first = 2083, .count = 2 },
    .{ .name = "vsqrtpd", .first = 2085, .count = 2 },
    .{ .name = "vsqrtps", .first = 2087, .count = 2 },
    .{ .name = "vsqrtsd", .first = 2089, .count = 1 },
    .{ .name = "vsqrtss", .first = 2090, .count = 1 },
    .{ .name = "vstmxcsr", .first = 2091, .count = 1 },
    .{ .name = "vsubpd", .first = 2092, .count = 2 },
    .{ .name = "vsubps", .first = 2094, .count = 2 },
    .{ .name = "vsubsd", .first = 2096, .count = 1 },
    .{ .name = "vsubss", .first = 2097, .count = 1 },
    .{ .name = "vtestpd", .first = 2098, .count = 2 },
    .{ .name = "vtestps", .first = 2100, .count = 2 },
    .{ .name = "vucomisd", .first = 2102, .count = 1 },
    .{ .name = "vucomiss", .first = 2103, .count = 1 },
    .{ .name = "vunpckhpd", .first = 2104, .count = 2 },
    .{ .name = "vunpckhps", .first = 2106, .count = 2 },
    .{ .name = "vunpcklpd", .first = 2108, .count = 2 },
    .{ .name = "vunpcklps", .first = 2110, .count = 2 },
    .{ .name = "vxorpd", .first = 2112, .count = 2 },
    .{ .name = "vxorps", .first = 2114, .count = 2 },
    .{ .name = "vzeroall", .first = 2116, .count = 1 },
    .{ .name = "vzeroupper", .first = 2117, .count = 1 },
    .{ .name = "wait", .first = 2118, .count = 1 },
    .{ .name = "wbinvd", .first = 2119, .count = 1 },
    .{ .name = "wbnoinvd", .first = 2120, .count = 1 },
    .{ .name = "wrfsbase", .first = 2121, .count = 2 },
    .{ .name = "wrgsbase", .first = 2123, .count = 2 },
    .{ .name = "wrmsr", .first = 2125, .count = 1 },
    .{ .name = "wrmsrlist", .first = 2126, .count = 1 },
    .{ .name = "wrmsrns", .first = 2127, .count = 1 },
    .{ .name = "wrpkru", .first = 2128, .count = 1 },
    .{ .name = "wrssd", .first = 2129, .count = 1 },
    .{ .name = "wrssq", .first = 2130, .count = 1 },
    .{ .name = "wrussd", .first = 2131, .count = 1 },
    .{ .name = "wrussq", .first = 2132, .count = 1 },
    .{ .name = "xabort", .first = 2133, .count = 1 },
    .{ .name = "xadd", .first = 2134, .count = 4 },
    .{ .name = "xchg", .first = 2138, .count = 14 },
    .{ .name = "xend", .first = 2152, .count = 1 },
    .{ .name = "xgetbv", .first = 2153, .count = 1 },
    .{ .name = "xlat", .first = 2154, .count = 1 },
    .{ .name = "xlatb", .first = 2155, .count = 1 },
    .{ .name = "xor", .first = 2156, .count = 19 },
    .{ .name = "xorpd", .first = 2175, .count = 1 },
    .{ .name = "xorps", .first = 2176, .count = 1 },
    .{ .name = "xresldtrk", .first = 2177, .count = 1 },
    .{ .name = "xrstor", .first = 2178, .count = 1 },
    .{ .name = "xrstor64", .first = 2179, .count = 1 },
    .{ .name = "xrstors", .first = 2180, .count = 1 },
    .{ .name = "xrstors64", .first = 2181, .count = 1 },
    .{ .name = "xsave", .first = 2182, .count = 1 },
    .{ .name = "xsave64", .first = 2183, .count = 1 },
    .{ .name = "xsavec", .first = 2184, .count = 1 },
    .{ .name = "xsavec64", .first = 2185, .count = 1 },
    .{ .name = "xsaveopt", .first = 2186, .count = 1 },
    .{ .name = "xsaveopt64", .first = 2187, .count = 1 },
    .{ .name = "xsaves", .first = 2188, .count = 1 },
    .{ .name = "xsaves64", .first = 2189, .count = 1 },
    .{ .name = "xsetbv", .first = 2190, .count = 1 },
    .{ .name = "xsusldtrk", .first = 2191, .count = 1 },
    .{ .name = "xtest", .first = 2192, .count = 1 },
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
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0d, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendpd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x0c, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendps
    .{ .en = .rm0, .ops = .{ .xmm, .xmm_m128, .xmm0, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x15, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvpd
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x15, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvpd
    .{ .en = .rm0, .ops = .{ .xmm, .xmm_m128, .xmm0, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x14, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvps
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x14, 0 }, .ext = 0, .mode = .none, .only = .any }, // blendvps
    .{ .en = .vm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 3, .mode = .vex_lz_w0, .only = .any }, // blsi
    .{ .en = .vm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x38, 0xf3, 0, 0 }, .ext = 3, .mode = .vex_lz_w1, .only = .any }, // blsi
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
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmppd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m128, .imm8, .none }, .len = 2, .opc = .{ 0x0f, 0xc2, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpps
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa6, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpsb
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa7, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpsd
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m64, .imm8, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpsd
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa7, 0, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmpsq
    .{ .en = .rmi, .ops = .{ .xmm, .xmm_m32, .imm8, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xc2, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpss
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0xa7, 0, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmpsw
    .{ .en = .mr, .ops = .{ .rm8, .r8, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpxchg
    .{ .en = .mr, .ops = .{ .rm16, .r16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb1, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // cmpxchg
    .{ .en = .mr, .ops = .{ .rm32, .r32, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb1, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // cmpxchg
    .{ .en = .mr, .ops = .{ .rm64, .r64, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xb1, 0, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // cmpxchg
    .{ .en = .m, .ops = .{ .m128, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 1, .mode = .long, .only = .any }, // cmpxchg16b
    .{ .en = .m, .ops = .{ .m64, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xc7, 0, 0, 0 }, .ext = 1, .mode = .none, .only = .any }, // cmpxchg8b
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
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 1, .opc = .{ 0x9f, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lahf
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x02, 0, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // lar
    .{ .en = .rm, .ops = .{ .r32, .r32_m16, .none, .none }, .len = 2, .opc = .{ 0x0f, 0x02, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lar
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 3, .mode = .none, .only = .any }, // lcall
    .{ .en = .m, .ops = .{ .m, .none, .none, .none }, .len = 1, .opc = .{ 0xff, 0, 0, 0, 0 }, .ext = 3, .mode = .long, .only = .code64 }, // lcallq
    .{ .en = .rm, .ops = .{ .xmm, .m128, .none, .none }, .len = 3, .opc = .{ 0xf2, 0x0f, 0xf0, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // lddqu
    .{ .en = .m, .ops = .{ .m32, .none, .none, .none }, .len = 2, .opc = .{ 0x0f, 0xae, 0, 0, 0 }, .ext = 2, .mode = .none, .only = .any }, // ldmxcsr
    .{ .en = .rm, .ops = .{ .r32, .m, .none, .none }, .len = 1, .opc = .{ 0xc5, 0, 0, 0, 0 }, .ext = 0, .mode = .none, .only = .code32 }, // lds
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
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x01, 0xcc, 0 }, .ext = 0, .mode = .none, .only = .any }, // tdcall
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
    .{ .en = .z, .ops = .{ .none, .none, .none, .none }, .len = 3, .opc = .{ 0x0f, 0x01, 0xff, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // tlbsync
    .{ .en = .m, .ops = .{ .r32, .none, .none, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xae, 0, 0 }, .ext = 6, .mode = .none, .only = .any }, // tpause
    .{ .en = .rm, .ops = .{ .r16, .rm16, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbc, 0, 0 }, .ext = 0, .mode = .short, .only = .any }, // tzcnt
    .{ .en = .rm, .ops = .{ .r32, .rm32, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbc, 0, 0 }, .ext = 0, .mode = .none, .only = .any }, // tzcnt
    .{ .en = .rm, .ops = .{ .r64, .rm64, .none, .none }, .len = 3, .opc = .{ 0xf3, 0x0f, 0xbc, 0, 0 }, .ext = 0, .mode = .long, .only = .any }, // tzcnt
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
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbusd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x50, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbusd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpbusds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x51, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpbusds
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x52, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwssd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x52, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwssd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x53, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpdpwssds
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x53, 0 }, .ext = 0, .mode = .vex_256_w0, .only = .any }, // vpdpwssds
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
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x02, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphaddd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x02, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddd
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x06, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x03, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphaddsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x03, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddsw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x07, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x01, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphaddw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x01, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x05, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vphaddw
    .{ .en = .rm, .ops = .{ .xmm, .xmm_m128, .none, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x41, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphminposuw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x06, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphsubd
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x07, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphsubsw
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 4, .opc = .{ 0x66, 0x0f, 0x38, 0x05, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vphsubw
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .r32_m8, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x20, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpinsrb
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .rm32, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x22, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpinsrd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .rm64, .imm8 }, .len = 4, .opc = .{ 0x66, 0x0f, 0x3a, 0x22, 0 }, .ext = 0, .mode = .vex_128_w1, .only = .any }, // vpinsrq
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .r32_m16, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc4, 0, 0 }, .ext = 0, .mode = .vex_128_w0, .only = .any }, // vpinsrw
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
    .{ .en = .rvm, .ops = .{ .xmm, .xmm, .xmm_m128, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vpsadbw
    .{ .en = .rvm, .ops = .{ .ymm, .ymm, .ymm_m256, .none }, .len = 3, .opc = .{ 0x66, 0x0f, 0xf6, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vpsadbw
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
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc6, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vshufpd
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 3, .opc = .{ 0x66, 0x0f, 0xc6, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vshufpd
    .{ .en = .rvmi, .ops = .{ .xmm, .xmm, .xmm_m128, .imm8 }, .len = 2, .opc = .{ 0x0f, 0xc6, 0, 0, 0 }, .ext = 0, .mode = .vex_128_wig, .only = .any }, // vshufps
    .{ .en = .rvmi, .ops = .{ .ymm, .ymm, .ymm_m256, .imm8 }, .len = 2, .opc = .{ 0x0f, 0xc6, 0, 0, 0 }, .ext = 0, .mode = .vex_256_wig, .only = .any }, // vshufps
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
