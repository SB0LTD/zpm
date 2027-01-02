//! The forms of AVX-512 that x86_evex.sig encodes: for each name one row for all its lengths.
//!
//! Made by tools/gen_x86_evex.py, which holds them as the manual of Intel writes them. Change the script,
//! not this file.

/// Which operand goes where: r ModRM.reg, m ModRM.rm, v EVEX.vvvv, i an immediate.
pub const En = enum(u8) { m, mr, mri, rm, rmi, rvm, rvmi, vmi };
/// v: a register of the full length; h, q, e: of a half, a quarter and an eighth of it, at least xmm;
/// sv and sh: memory with a register v or h as index; mem: memory only.
pub const Kind = enum(u8) { none, v, h, q, e, x, y, k, r32, r64, imm8, mem, sv, sh };
/// What a short displacement counts in. fv, hv, qv: a full, half and quarter vector, or one element of so
/// many bytes for all places; t: so many bytes.
pub const Tuple = enum(u8) { dup, fv2, fv4, fv8, fvm, hv2, hv4, hvm, m128, none, ovm, qv2, qvm, t1, t16, t2, t32, t4, t8 };
pub const Row = struct {
    en: En,
    ops: [4]Kind,
    /// The operand m can also be memory.
    mem: bool = false,
    /// 1: 128 bits, 2: 256, 4: 512, 8: the length does not matter.
    lens: u8,
    pp: u8,
    map: u8,
    w: u8,
    op: u8,
    ext: u8,
    tuple: Tuple,
    mask: bool = false,
    zero: bool = false,
    /// The mask cannot be left out.
    needs: bool = false,
    /// {rn-sae} and its like.
    round: bool = false,
    /// {sae}
    sae: bool = false,

    pub fn count(r: *const Row) usize {
        for (r.ops, 0..) |o, i| if (o == .none) return i;
        return 4;
    }
};
pub const Name = struct { name: []const u8, first: u16, count: u16 };

/// Sorted by name.
pub const names = [_]Name{
    .{ .name = "v4fmaddps", .first = 0, .count = 1 },
    .{ .name = "v4fmaddss", .first = 1, .count = 1 },
    .{ .name = "v4fnmaddps", .first = 2, .count = 1 },
    .{ .name = "v4fnmaddss", .first = 3, .count = 1 },
    .{ .name = "vaddbf16", .first = 4, .count = 1 },
    .{ .name = "vaddpd", .first = 5, .count = 1 },
    .{ .name = "vaddph", .first = 6, .count = 1 },
    .{ .name = "vaddps", .first = 7, .count = 1 },
    .{ .name = "vaddsd", .first = 8, .count = 1 },
    .{ .name = "vaddsh", .first = 9, .count = 1 },
    .{ .name = "vaddss", .first = 10, .count = 1 },
    .{ .name = "vaesdec", .first = 11, .count = 1 },
    .{ .name = "vaesdeclast", .first = 12, .count = 1 },
    .{ .name = "vaesenc", .first = 13, .count = 1 },
    .{ .name = "vaesenclast", .first = 14, .count = 1 },
    .{ .name = "valignd", .first = 15, .count = 1 },
    .{ .name = "valignq", .first = 16, .count = 1 },
    .{ .name = "vandnpd", .first = 17, .count = 1 },
    .{ .name = "vandnps", .first = 18, .count = 1 },
    .{ .name = "vandpd", .first = 19, .count = 1 },
    .{ .name = "vandps", .first = 20, .count = 1 },
    .{ .name = "vblendmpd", .first = 21, .count = 1 },
    .{ .name = "vblendmps", .first = 22, .count = 1 },
    .{ .name = "vbroadcastf32x2", .first = 23, .count = 1 },
    .{ .name = "vbroadcastf32x4", .first = 24, .count = 1 },
    .{ .name = "vbroadcastf32x8", .first = 25, .count = 1 },
    .{ .name = "vbroadcastf64x2", .first = 26, .count = 1 },
    .{ .name = "vbroadcastf64x4", .first = 27, .count = 1 },
    .{ .name = "vbroadcasti32x2", .first = 28, .count = 1 },
    .{ .name = "vbroadcasti32x4", .first = 29, .count = 1 },
    .{ .name = "vbroadcasti32x8", .first = 30, .count = 1 },
    .{ .name = "vbroadcasti64x2", .first = 31, .count = 1 },
    .{ .name = "vbroadcasti64x4", .first = 32, .count = 1 },
    .{ .name = "vbroadcastsd", .first = 33, .count = 1 },
    .{ .name = "vbroadcastss", .first = 34, .count = 1 },
    .{ .name = "vcmpbf16", .first = 35, .count = 1 },
    .{ .name = "vcmppd", .first = 36, .count = 1 },
    .{ .name = "vcmpph", .first = 37, .count = 1 },
    .{ .name = "vcmpps", .first = 38, .count = 1 },
    .{ .name = "vcmpsd", .first = 39, .count = 1 },
    .{ .name = "vcmpsh", .first = 40, .count = 1 },
    .{ .name = "vcmpss", .first = 41, .count = 1 },
    .{ .name = "vcomisbf16", .first = 42, .count = 1 },
    .{ .name = "vcomisd", .first = 43, .count = 1 },
    .{ .name = "vcomish", .first = 44, .count = 1 },
    .{ .name = "vcomiss", .first = 45, .count = 1 },
    .{ .name = "vcompresspd", .first = 46, .count = 1 },
    .{ .name = "vcompressps", .first = 47, .count = 1 },
    .{ .name = "vcomxsd", .first = 48, .count = 1 },
    .{ .name = "vcomxsh", .first = 49, .count = 1 },
    .{ .name = "vcomxss", .first = 50, .count = 1 },
    .{ .name = "vcvt2ph2bf8", .first = 51, .count = 1 },
    .{ .name = "vcvt2ph2bf8s", .first = 52, .count = 1 },
    .{ .name = "vcvt2ph2hf8", .first = 53, .count = 1 },
    .{ .name = "vcvt2ph2hf8s", .first = 54, .count = 1 },
    .{ .name = "vcvt2ps2phx", .first = 55, .count = 1 },
    .{ .name = "vcvtbf162ibs", .first = 56, .count = 1 },
    .{ .name = "vcvtbf162iubs", .first = 57, .count = 1 },
    .{ .name = "vcvtbiasph2bf8", .first = 58, .count = 1 },
    .{ .name = "vcvtbiasph2bf8s", .first = 59, .count = 1 },
    .{ .name = "vcvtbiasph2hf8", .first = 60, .count = 1 },
    .{ .name = "vcvtbiasph2hf8s", .first = 61, .count = 1 },
    .{ .name = "vcvtdq2pd", .first = 62, .count = 1 },
    .{ .name = "vcvtdq2ph", .first = 63, .count = 1 },
    .{ .name = "vcvtdq2ps", .first = 64, .count = 1 },
    .{ .name = "vcvthf82ph", .first = 65, .count = 1 },
    .{ .name = "vcvtne2ps2bf16", .first = 66, .count = 1 },
    .{ .name = "vcvtneps2bf16", .first = 67, .count = 1 },
    .{ .name = "vcvtpd2dq", .first = 68, .count = 1 },
    .{ .name = "vcvtpd2ph", .first = 69, .count = 1 },
    .{ .name = "vcvtpd2ps", .first = 70, .count = 1 },
    .{ .name = "vcvtpd2qq", .first = 71, .count = 1 },
    .{ .name = "vcvtpd2udq", .first = 72, .count = 1 },
    .{ .name = "vcvtpd2uqq", .first = 73, .count = 1 },
    .{ .name = "vcvtph2bf8", .first = 74, .count = 1 },
    .{ .name = "vcvtph2bf8s", .first = 75, .count = 1 },
    .{ .name = "vcvtph2dq", .first = 76, .count = 1 },
    .{ .name = "vcvtph2hf8", .first = 77, .count = 1 },
    .{ .name = "vcvtph2hf8s", .first = 78, .count = 1 },
    .{ .name = "vcvtph2ibs", .first = 79, .count = 1 },
    .{ .name = "vcvtph2iubs", .first = 80, .count = 1 },
    .{ .name = "vcvtph2pd", .first = 81, .count = 1 },
    .{ .name = "vcvtph2ps", .first = 82, .count = 1 },
    .{ .name = "vcvtph2psx", .first = 83, .count = 1 },
    .{ .name = "vcvtph2qq", .first = 84, .count = 1 },
    .{ .name = "vcvtph2udq", .first = 85, .count = 1 },
    .{ .name = "vcvtph2uqq", .first = 86, .count = 1 },
    .{ .name = "vcvtph2uw", .first = 87, .count = 1 },
    .{ .name = "vcvtph2w", .first = 88, .count = 1 },
    .{ .name = "vcvtps2dq", .first = 89, .count = 1 },
    .{ .name = "vcvtps2ibs", .first = 90, .count = 1 },
    .{ .name = "vcvtps2iubs", .first = 91, .count = 1 },
    .{ .name = "vcvtps2pd", .first = 92, .count = 1 },
    .{ .name = "vcvtps2ph", .first = 93, .count = 1 },
    .{ .name = "vcvtps2phx", .first = 94, .count = 1 },
    .{ .name = "vcvtps2qq", .first = 95, .count = 1 },
    .{ .name = "vcvtps2udq", .first = 96, .count = 1 },
    .{ .name = "vcvtps2uqq", .first = 97, .count = 1 },
    .{ .name = "vcvtqq2pd", .first = 98, .count = 1 },
    .{ .name = "vcvtqq2ph", .first = 99, .count = 1 },
    .{ .name = "vcvtqq2ps", .first = 100, .count = 1 },
    .{ .name = "vcvtsd2sh", .first = 101, .count = 1 },
    .{ .name = "vcvtsd2si", .first = 102, .count = 2 },
    .{ .name = "vcvtsd2ss", .first = 104, .count = 1 },
    .{ .name = "vcvtsd2usi", .first = 105, .count = 2 },
    .{ .name = "vcvtsh2sd", .first = 107, .count = 1 },
    .{ .name = "vcvtsh2si", .first = 108, .count = 2 },
    .{ .name = "vcvtsh2ss", .first = 110, .count = 1 },
    .{ .name = "vcvtsh2usi", .first = 111, .count = 2 },
    .{ .name = "vcvtsi2sd", .first = 113, .count = 2 },
    .{ .name = "vcvtsi2sh", .first = 115, .count = 2 },
    .{ .name = "vcvtsi2ss", .first = 117, .count = 2 },
    .{ .name = "vcvtss2sd", .first = 119, .count = 1 },
    .{ .name = "vcvtss2sh", .first = 120, .count = 1 },
    .{ .name = "vcvtss2si", .first = 121, .count = 2 },
    .{ .name = "vcvtss2usi", .first = 123, .count = 2 },
    .{ .name = "vcvttbf162ibs", .first = 125, .count = 1 },
    .{ .name = "vcvttbf162iubs", .first = 126, .count = 1 },
    .{ .name = "vcvttpd2dq", .first = 127, .count = 1 },
    .{ .name = "vcvttpd2dqs", .first = 128, .count = 1 },
    .{ .name = "vcvttpd2qq", .first = 129, .count = 1 },
    .{ .name = "vcvttpd2qqs", .first = 130, .count = 1 },
    .{ .name = "vcvttpd2udq", .first = 131, .count = 1 },
    .{ .name = "vcvttpd2udqs", .first = 132, .count = 1 },
    .{ .name = "vcvttpd2uqq", .first = 133, .count = 1 },
    .{ .name = "vcvttpd2uqqs", .first = 134, .count = 1 },
    .{ .name = "vcvttph2dq", .first = 135, .count = 1 },
    .{ .name = "vcvttph2ibs", .first = 136, .count = 1 },
    .{ .name = "vcvttph2iubs", .first = 137, .count = 1 },
    .{ .name = "vcvttph2qq", .first = 138, .count = 1 },
    .{ .name = "vcvttph2udq", .first = 139, .count = 1 },
    .{ .name = "vcvttph2uqq", .first = 140, .count = 1 },
    .{ .name = "vcvttph2uw", .first = 141, .count = 1 },
    .{ .name = "vcvttph2w", .first = 142, .count = 1 },
    .{ .name = "vcvttps2dq", .first = 143, .count = 1 },
    .{ .name = "vcvttps2dqs", .first = 144, .count = 1 },
    .{ .name = "vcvttps2ibs", .first = 145, .count = 1 },
    .{ .name = "vcvttps2iubs", .first = 146, .count = 1 },
    .{ .name = "vcvttps2qq", .first = 147, .count = 1 },
    .{ .name = "vcvttps2qqs", .first = 148, .count = 1 },
    .{ .name = "vcvttps2udq", .first = 149, .count = 1 },
    .{ .name = "vcvttps2udqs", .first = 150, .count = 1 },
    .{ .name = "vcvttps2uqq", .first = 151, .count = 1 },
    .{ .name = "vcvttps2uqqs", .first = 152, .count = 1 },
    .{ .name = "vcvttsd2si", .first = 153, .count = 2 },
    .{ .name = "vcvttsd2sis", .first = 155, .count = 2 },
    .{ .name = "vcvttsd2usi", .first = 157, .count = 2 },
    .{ .name = "vcvttsd2usis", .first = 159, .count = 2 },
    .{ .name = "vcvttsh2si", .first = 161, .count = 2 },
    .{ .name = "vcvttsh2usi", .first = 163, .count = 2 },
    .{ .name = "vcvttss2si", .first = 165, .count = 2 },
    .{ .name = "vcvttss2sis", .first = 167, .count = 2 },
    .{ .name = "vcvttss2usi", .first = 169, .count = 2 },
    .{ .name = "vcvttss2usis", .first = 171, .count = 2 },
    .{ .name = "vcvtudq2pd", .first = 173, .count = 1 },
    .{ .name = "vcvtudq2ph", .first = 174, .count = 1 },
    .{ .name = "vcvtudq2ps", .first = 175, .count = 1 },
    .{ .name = "vcvtuqq2pd", .first = 176, .count = 1 },
    .{ .name = "vcvtuqq2ph", .first = 177, .count = 1 },
    .{ .name = "vcvtuqq2ps", .first = 178, .count = 1 },
    .{ .name = "vcvtusi2sd", .first = 179, .count = 2 },
    .{ .name = "vcvtusi2sh", .first = 181, .count = 2 },
    .{ .name = "vcvtusi2ss", .first = 183, .count = 2 },
    .{ .name = "vcvtuw2ph", .first = 185, .count = 1 },
    .{ .name = "vcvtw2ph", .first = 186, .count = 1 },
    .{ .name = "vdbpsadbw", .first = 187, .count = 1 },
    .{ .name = "vdivbf16", .first = 188, .count = 1 },
    .{ .name = "vdivpd", .first = 189, .count = 1 },
    .{ .name = "vdivph", .first = 190, .count = 1 },
    .{ .name = "vdivps", .first = 191, .count = 1 },
    .{ .name = "vdivsd", .first = 192, .count = 1 },
    .{ .name = "vdivsh", .first = 193, .count = 1 },
    .{ .name = "vdivss", .first = 194, .count = 1 },
    .{ .name = "vdpbf16ps", .first = 195, .count = 1 },
    .{ .name = "vdpphps", .first = 196, .count = 1 },
    .{ .name = "vexp2pd", .first = 197, .count = 1 },
    .{ .name = "vexp2ps", .first = 198, .count = 1 },
    .{ .name = "vexpandpd", .first = 199, .count = 1 },
    .{ .name = "vexpandps", .first = 200, .count = 1 },
    .{ .name = "vextractf32x4", .first = 201, .count = 1 },
    .{ .name = "vextractf32x8", .first = 202, .count = 1 },
    .{ .name = "vextractf64x2", .first = 203, .count = 1 },
    .{ .name = "vextractf64x4", .first = 204, .count = 1 },
    .{ .name = "vextracti32x4", .first = 205, .count = 1 },
    .{ .name = "vextracti32x8", .first = 206, .count = 1 },
    .{ .name = "vextracti64x2", .first = 207, .count = 1 },
    .{ .name = "vextracti64x4", .first = 208, .count = 1 },
    .{ .name = "vextractps", .first = 209, .count = 1 },
    .{ .name = "vfcmaddcph", .first = 210, .count = 1 },
    .{ .name = "vfcmaddcsh", .first = 211, .count = 1 },
    .{ .name = "vfcmulcph", .first = 212, .count = 1 },
    .{ .name = "vfcmulcsh", .first = 213, .count = 1 },
    .{ .name = "vfixupimmpd", .first = 214, .count = 1 },
    .{ .name = "vfixupimmps", .first = 215, .count = 1 },
    .{ .name = "vfixupimmsd", .first = 216, .count = 1 },
    .{ .name = "vfixupimmss", .first = 217, .count = 1 },
    .{ .name = "vfmadd132bf16", .first = 218, .count = 1 },
    .{ .name = "vfmadd132pd", .first = 219, .count = 1 },
    .{ .name = "vfmadd132ph", .first = 220, .count = 1 },
    .{ .name = "vfmadd132ps", .first = 221, .count = 1 },
    .{ .name = "vfmadd132sd", .first = 222, .count = 1 },
    .{ .name = "vfmadd132sh", .first = 223, .count = 1 },
    .{ .name = "vfmadd132ss", .first = 224, .count = 1 },
    .{ .name = "vfmadd213bf16", .first = 225, .count = 1 },
    .{ .name = "vfmadd213pd", .first = 226, .count = 1 },
    .{ .name = "vfmadd213ph", .first = 227, .count = 1 },
    .{ .name = "vfmadd213ps", .first = 228, .count = 1 },
    .{ .name = "vfmadd213sd", .first = 229, .count = 1 },
    .{ .name = "vfmadd213sh", .first = 230, .count = 1 },
    .{ .name = "vfmadd213ss", .first = 231, .count = 1 },
    .{ .name = "vfmadd231bf16", .first = 232, .count = 1 },
    .{ .name = "vfmadd231pd", .first = 233, .count = 1 },
    .{ .name = "vfmadd231ph", .first = 234, .count = 1 },
    .{ .name = "vfmadd231ps", .first = 235, .count = 1 },
    .{ .name = "vfmadd231sd", .first = 236, .count = 1 },
    .{ .name = "vfmadd231sh", .first = 237, .count = 1 },
    .{ .name = "vfmadd231ss", .first = 238, .count = 1 },
    .{ .name = "vfmaddcph", .first = 239, .count = 1 },
    .{ .name = "vfmaddcsh", .first = 240, .count = 1 },
    .{ .name = "vfmaddsub132pd", .first = 241, .count = 1 },
    .{ .name = "vfmaddsub132ph", .first = 242, .count = 1 },
    .{ .name = "vfmaddsub132ps", .first = 243, .count = 1 },
    .{ .name = "vfmaddsub213pd", .first = 244, .count = 1 },
    .{ .name = "vfmaddsub213ph", .first = 245, .count = 1 },
    .{ .name = "vfmaddsub213ps", .first = 246, .count = 1 },
    .{ .name = "vfmaddsub231pd", .first = 247, .count = 1 },
    .{ .name = "vfmaddsub231ph", .first = 248, .count = 1 },
    .{ .name = "vfmaddsub231ps", .first = 249, .count = 1 },
    .{ .name = "vfmsub132bf16", .first = 250, .count = 1 },
    .{ .name = "vfmsub132pd", .first = 251, .count = 1 },
    .{ .name = "vfmsub132ph", .first = 252, .count = 1 },
    .{ .name = "vfmsub132ps", .first = 253, .count = 1 },
    .{ .name = "vfmsub132sd", .first = 254, .count = 1 },
    .{ .name = "vfmsub132sh", .first = 255, .count = 1 },
    .{ .name = "vfmsub132ss", .first = 256, .count = 1 },
    .{ .name = "vfmsub213bf16", .first = 257, .count = 1 },
    .{ .name = "vfmsub213pd", .first = 258, .count = 1 },
    .{ .name = "vfmsub213ph", .first = 259, .count = 1 },
    .{ .name = "vfmsub213ps", .first = 260, .count = 1 },
    .{ .name = "vfmsub213sd", .first = 261, .count = 1 },
    .{ .name = "vfmsub213sh", .first = 262, .count = 1 },
    .{ .name = "vfmsub213ss", .first = 263, .count = 1 },
    .{ .name = "vfmsub231bf16", .first = 264, .count = 1 },
    .{ .name = "vfmsub231pd", .first = 265, .count = 1 },
    .{ .name = "vfmsub231ph", .first = 266, .count = 1 },
    .{ .name = "vfmsub231ps", .first = 267, .count = 1 },
    .{ .name = "vfmsub231sd", .first = 268, .count = 1 },
    .{ .name = "vfmsub231sh", .first = 269, .count = 1 },
    .{ .name = "vfmsub231ss", .first = 270, .count = 1 },
    .{ .name = "vfmsubadd132pd", .first = 271, .count = 1 },
    .{ .name = "vfmsubadd132ph", .first = 272, .count = 1 },
    .{ .name = "vfmsubadd132ps", .first = 273, .count = 1 },
    .{ .name = "vfmsubadd213pd", .first = 274, .count = 1 },
    .{ .name = "vfmsubadd213ph", .first = 275, .count = 1 },
    .{ .name = "vfmsubadd213ps", .first = 276, .count = 1 },
    .{ .name = "vfmsubadd231pd", .first = 277, .count = 1 },
    .{ .name = "vfmsubadd231ph", .first = 278, .count = 1 },
    .{ .name = "vfmsubadd231ps", .first = 279, .count = 1 },
    .{ .name = "vfmulcph", .first = 280, .count = 1 },
    .{ .name = "vfmulcsh", .first = 281, .count = 1 },
    .{ .name = "vfnmadd132bf16", .first = 282, .count = 1 },
    .{ .name = "vfnmadd132pd", .first = 283, .count = 1 },
    .{ .name = "vfnmadd132ph", .first = 284, .count = 1 },
    .{ .name = "vfnmadd132ps", .first = 285, .count = 1 },
    .{ .name = "vfnmadd132sd", .first = 286, .count = 1 },
    .{ .name = "vfnmadd132sh", .first = 287, .count = 1 },
    .{ .name = "vfnmadd132ss", .first = 288, .count = 1 },
    .{ .name = "vfnmadd213bf16", .first = 289, .count = 1 },
    .{ .name = "vfnmadd213pd", .first = 290, .count = 1 },
    .{ .name = "vfnmadd213ph", .first = 291, .count = 1 },
    .{ .name = "vfnmadd213ps", .first = 292, .count = 1 },
    .{ .name = "vfnmadd213sd", .first = 293, .count = 1 },
    .{ .name = "vfnmadd213sh", .first = 294, .count = 1 },
    .{ .name = "vfnmadd213ss", .first = 295, .count = 1 },
    .{ .name = "vfnmadd231bf16", .first = 296, .count = 1 },
    .{ .name = "vfnmadd231pd", .first = 297, .count = 1 },
    .{ .name = "vfnmadd231ph", .first = 298, .count = 1 },
    .{ .name = "vfnmadd231ps", .first = 299, .count = 1 },
    .{ .name = "vfnmadd231sd", .first = 300, .count = 1 },
    .{ .name = "vfnmadd231sh", .first = 301, .count = 1 },
    .{ .name = "vfnmadd231ss", .first = 302, .count = 1 },
    .{ .name = "vfnmsub132bf16", .first = 303, .count = 1 },
    .{ .name = "vfnmsub132pd", .first = 304, .count = 1 },
    .{ .name = "vfnmsub132ph", .first = 305, .count = 1 },
    .{ .name = "vfnmsub132ps", .first = 306, .count = 1 },
    .{ .name = "vfnmsub132sd", .first = 307, .count = 1 },
    .{ .name = "vfnmsub132sh", .first = 308, .count = 1 },
    .{ .name = "vfnmsub132ss", .first = 309, .count = 1 },
    .{ .name = "vfnmsub213bf16", .first = 310, .count = 1 },
    .{ .name = "vfnmsub213pd", .first = 311, .count = 1 },
    .{ .name = "vfnmsub213ph", .first = 312, .count = 1 },
    .{ .name = "vfnmsub213ps", .first = 313, .count = 1 },
    .{ .name = "vfnmsub213sd", .first = 314, .count = 1 },
    .{ .name = "vfnmsub213sh", .first = 315, .count = 1 },
    .{ .name = "vfnmsub213ss", .first = 316, .count = 1 },
    .{ .name = "vfnmsub231bf16", .first = 317, .count = 1 },
    .{ .name = "vfnmsub231pd", .first = 318, .count = 1 },
    .{ .name = "vfnmsub231ph", .first = 319, .count = 1 },
    .{ .name = "vfnmsub231ps", .first = 320, .count = 1 },
    .{ .name = "vfnmsub231sd", .first = 321, .count = 1 },
    .{ .name = "vfnmsub231sh", .first = 322, .count = 1 },
    .{ .name = "vfnmsub231ss", .first = 323, .count = 1 },
    .{ .name = "vfpclassbf16", .first = 324, .count = 1 },
    .{ .name = "vfpclasspd", .first = 325, .count = 1 },
    .{ .name = "vfpclassph", .first = 326, .count = 1 },
    .{ .name = "vfpclassps", .first = 327, .count = 1 },
    .{ .name = "vfpclasssd", .first = 328, .count = 1 },
    .{ .name = "vfpclasssh", .first = 329, .count = 1 },
    .{ .name = "vfpclassss", .first = 330, .count = 1 },
    .{ .name = "vgatherdpd", .first = 331, .count = 1 },
    .{ .name = "vgatherdps", .first = 332, .count = 1 },
    .{ .name = "vgatherpf0dpd", .first = 333, .count = 1 },
    .{ .name = "vgatherpf0dps", .first = 334, .count = 1 },
    .{ .name = "vgatherpf0qpd", .first = 335, .count = 1 },
    .{ .name = "vgatherpf0qps", .first = 336, .count = 1 },
    .{ .name = "vgatherpf1dpd", .first = 337, .count = 1 },
    .{ .name = "vgatherpf1dps", .first = 338, .count = 1 },
    .{ .name = "vgatherpf1qpd", .first = 339, .count = 1 },
    .{ .name = "vgatherpf1qps", .first = 340, .count = 1 },
    .{ .name = "vgatherqpd", .first = 341, .count = 1 },
    .{ .name = "vgatherqps", .first = 342, .count = 1 },
    .{ .name = "vgetexpbf16", .first = 343, .count = 1 },
    .{ .name = "vgetexppd", .first = 344, .count = 1 },
    .{ .name = "vgetexpph", .first = 345, .count = 1 },
    .{ .name = "vgetexpps", .first = 346, .count = 1 },
    .{ .name = "vgetexpsd", .first = 347, .count = 1 },
    .{ .name = "vgetexpsh", .first = 348, .count = 1 },
    .{ .name = "vgetexpss", .first = 349, .count = 1 },
    .{ .name = "vgetmantbf16", .first = 350, .count = 1 },
    .{ .name = "vgetmantpd", .first = 351, .count = 1 },
    .{ .name = "vgetmantph", .first = 352, .count = 1 },
    .{ .name = "vgetmantps", .first = 353, .count = 1 },
    .{ .name = "vgetmantsd", .first = 354, .count = 1 },
    .{ .name = "vgetmantsh", .first = 355, .count = 1 },
    .{ .name = "vgetmantss", .first = 356, .count = 1 },
    .{ .name = "vgf2p8affineinvqb", .first = 357, .count = 1 },
    .{ .name = "vgf2p8affineqb", .first = 358, .count = 1 },
    .{ .name = "vgf2p8mulb", .first = 359, .count = 1 },
    .{ .name = "vinsertf32x4", .first = 360, .count = 1 },
    .{ .name = "vinsertf32x8", .first = 361, .count = 1 },
    .{ .name = "vinsertf64x2", .first = 362, .count = 1 },
    .{ .name = "vinsertf64x4", .first = 363, .count = 1 },
    .{ .name = "vinserti32x4", .first = 364, .count = 1 },
    .{ .name = "vinserti32x8", .first = 365, .count = 1 },
    .{ .name = "vinserti64x2", .first = 366, .count = 1 },
    .{ .name = "vinserti64x4", .first = 367, .count = 1 },
    .{ .name = "vinsertps", .first = 368, .count = 1 },
    .{ .name = "vmaxbf16", .first = 369, .count = 1 },
    .{ .name = "vmaxpd", .first = 370, .count = 1 },
    .{ .name = "vmaxph", .first = 371, .count = 1 },
    .{ .name = "vmaxps", .first = 372, .count = 1 },
    .{ .name = "vmaxsd", .first = 373, .count = 1 },
    .{ .name = "vmaxsh", .first = 374, .count = 1 },
    .{ .name = "vmaxss", .first = 375, .count = 1 },
    .{ .name = "vminbf16", .first = 376, .count = 1 },
    .{ .name = "vminmaxbf16", .first = 377, .count = 1 },
    .{ .name = "vminmaxpd", .first = 378, .count = 1 },
    .{ .name = "vminmaxph", .first = 379, .count = 1 },
    .{ .name = "vminmaxps", .first = 380, .count = 1 },
    .{ .name = "vminmaxsd", .first = 381, .count = 1 },
    .{ .name = "vminmaxsh", .first = 382, .count = 1 },
    .{ .name = "vminmaxss", .first = 383, .count = 1 },
    .{ .name = "vminpd", .first = 384, .count = 1 },
    .{ .name = "vminph", .first = 385, .count = 1 },
    .{ .name = "vminps", .first = 386, .count = 1 },
    .{ .name = "vminsd", .first = 387, .count = 1 },
    .{ .name = "vminsh", .first = 388, .count = 1 },
    .{ .name = "vminss", .first = 389, .count = 1 },
    .{ .name = "vmovapd", .first = 390, .count = 2 },
    .{ .name = "vmovaps", .first = 392, .count = 2 },
    .{ .name = "vmovd", .first = 394, .count = 3 },
    .{ .name = "vmovddup", .first = 397, .count = 1 },
    .{ .name = "vmovdqa32", .first = 398, .count = 2 },
    .{ .name = "vmovdqa64", .first = 400, .count = 2 },
    .{ .name = "vmovdqu16", .first = 402, .count = 2 },
    .{ .name = "vmovdqu32", .first = 404, .count = 2 },
    .{ .name = "vmovdqu64", .first = 406, .count = 2 },
    .{ .name = "vmovdqu8", .first = 408, .count = 2 },
    .{ .name = "vmovhlps", .first = 410, .count = 1 },
    .{ .name = "vmovhpd", .first = 411, .count = 2 },
    .{ .name = "vmovhps", .first = 413, .count = 2 },
    .{ .name = "vmovlhps", .first = 415, .count = 1 },
    .{ .name = "vmovlpd", .first = 416, .count = 2 },
    .{ .name = "vmovlps", .first = 418, .count = 2 },
    .{ .name = "vmovntdq", .first = 420, .count = 1 },
    .{ .name = "vmovntdqa", .first = 421, .count = 1 },
    .{ .name = "vmovntpd", .first = 422, .count = 1 },
    .{ .name = "vmovntps", .first = 423, .count = 1 },
    .{ .name = "vmovq", .first = 424, .count = 4 },
    .{ .name = "vmovrsb", .first = 428, .count = 1 },
    .{ .name = "vmovrsd", .first = 429, .count = 1 },
    .{ .name = "vmovrsq", .first = 430, .count = 1 },
    .{ .name = "vmovrsw", .first = 431, .count = 1 },
    .{ .name = "vmovsd", .first = 432, .count = 3 },
    .{ .name = "vmovsh", .first = 435, .count = 3 },
    .{ .name = "vmovshdup", .first = 438, .count = 1 },
    .{ .name = "vmovsldup", .first = 439, .count = 1 },
    .{ .name = "vmovss", .first = 440, .count = 3 },
    .{ .name = "vmovupd", .first = 443, .count = 2 },
    .{ .name = "vmovups", .first = 445, .count = 2 },
    .{ .name = "vmovw", .first = 447, .count = 3 },
    .{ .name = "vmpsadbw", .first = 450, .count = 1 },
    .{ .name = "vmulbf16", .first = 451, .count = 1 },
    .{ .name = "vmulpd", .first = 452, .count = 1 },
    .{ .name = "vmulph", .first = 453, .count = 1 },
    .{ .name = "vmulps", .first = 454, .count = 1 },
    .{ .name = "vmulsd", .first = 455, .count = 1 },
    .{ .name = "vmulsh", .first = 456, .count = 1 },
    .{ .name = "vmulss", .first = 457, .count = 1 },
    .{ .name = "vorpd", .first = 458, .count = 1 },
    .{ .name = "vorps", .first = 459, .count = 1 },
    .{ .name = "vp2intersectd", .first = 460, .count = 1 },
    .{ .name = "vp2intersectq", .first = 461, .count = 1 },
    .{ .name = "vp4dpwssd", .first = 462, .count = 1 },
    .{ .name = "vp4dpwssds", .first = 463, .count = 1 },
    .{ .name = "vpabsb", .first = 464, .count = 1 },
    .{ .name = "vpabsd", .first = 465, .count = 1 },
    .{ .name = "vpabsq", .first = 466, .count = 1 },
    .{ .name = "vpabsw", .first = 467, .count = 1 },
    .{ .name = "vpackssdw", .first = 468, .count = 1 },
    .{ .name = "vpacksswb", .first = 469, .count = 1 },
    .{ .name = "vpackusdw", .first = 470, .count = 1 },
    .{ .name = "vpackuswb", .first = 471, .count = 1 },
    .{ .name = "vpaddb", .first = 472, .count = 1 },
    .{ .name = "vpaddd", .first = 473, .count = 1 },
    .{ .name = "vpaddq", .first = 474, .count = 1 },
    .{ .name = "vpaddsb", .first = 475, .count = 1 },
    .{ .name = "vpaddsw", .first = 476, .count = 1 },
    .{ .name = "vpaddusb", .first = 477, .count = 1 },
    .{ .name = "vpaddusw", .first = 478, .count = 1 },
    .{ .name = "vpaddw", .first = 479, .count = 1 },
    .{ .name = "vpalignr", .first = 480, .count = 1 },
    .{ .name = "vpandd", .first = 481, .count = 1 },
    .{ .name = "vpandnd", .first = 482, .count = 1 },
    .{ .name = "vpandnq", .first = 483, .count = 1 },
    .{ .name = "vpandq", .first = 484, .count = 1 },
    .{ .name = "vpavgb", .first = 485, .count = 1 },
    .{ .name = "vpavgw", .first = 486, .count = 1 },
    .{ .name = "vpblendmb", .first = 487, .count = 1 },
    .{ .name = "vpblendmd", .first = 488, .count = 1 },
    .{ .name = "vpblendmq", .first = 489, .count = 1 },
    .{ .name = "vpblendmw", .first = 490, .count = 1 },
    .{ .name = "vpbroadcastb", .first = 491, .count = 2 },
    .{ .name = "vpbroadcastd", .first = 493, .count = 2 },
    .{ .name = "vpbroadcastmb2q", .first = 495, .count = 1 },
    .{ .name = "vpbroadcastmw2d", .first = 496, .count = 1 },
    .{ .name = "vpbroadcastq", .first = 497, .count = 2 },
    .{ .name = "vpbroadcastw", .first = 499, .count = 2 },
    .{ .name = "vpclmulqdq", .first = 501, .count = 1 },
    .{ .name = "vpcmpb", .first = 502, .count = 1 },
    .{ .name = "vpcmpd", .first = 503, .count = 1 },
    .{ .name = "vpcmpeqb", .first = 504, .count = 1 },
    .{ .name = "vpcmpeqd", .first = 505, .count = 1 },
    .{ .name = "vpcmpeqq", .first = 506, .count = 1 },
    .{ .name = "vpcmpeqw", .first = 507, .count = 1 },
    .{ .name = "vpcmpgtb", .first = 508, .count = 1 },
    .{ .name = "vpcmpgtd", .first = 509, .count = 1 },
    .{ .name = "vpcmpgtq", .first = 510, .count = 1 },
    .{ .name = "vpcmpgtw", .first = 511, .count = 1 },
    .{ .name = "vpcmpq", .first = 512, .count = 1 },
    .{ .name = "vpcmpub", .first = 513, .count = 1 },
    .{ .name = "vpcmpud", .first = 514, .count = 1 },
    .{ .name = "vpcmpuq", .first = 515, .count = 1 },
    .{ .name = "vpcmpuw", .first = 516, .count = 1 },
    .{ .name = "vpcmpw", .first = 517, .count = 1 },
    .{ .name = "vpcompressb", .first = 518, .count = 1 },
    .{ .name = "vpcompressd", .first = 519, .count = 1 },
    .{ .name = "vpcompressq", .first = 520, .count = 1 },
    .{ .name = "vpcompressw", .first = 521, .count = 1 },
    .{ .name = "vpconflictd", .first = 522, .count = 1 },
    .{ .name = "vpconflictq", .first = 523, .count = 1 },
    .{ .name = "vpdpbssd", .first = 524, .count = 1 },
    .{ .name = "vpdpbssds", .first = 525, .count = 1 },
    .{ .name = "vpdpbsud", .first = 526, .count = 1 },
    .{ .name = "vpdpbsuds", .first = 527, .count = 1 },
    .{ .name = "vpdpbusd", .first = 528, .count = 1 },
    .{ .name = "vpdpbusds", .first = 529, .count = 1 },
    .{ .name = "vpdpbuud", .first = 530, .count = 1 },
    .{ .name = "vpdpbuuds", .first = 531, .count = 1 },
    .{ .name = "vpdpwssd", .first = 532, .count = 1 },
    .{ .name = "vpdpwssds", .first = 533, .count = 1 },
    .{ .name = "vpdpwsud", .first = 534, .count = 1 },
    .{ .name = "vpdpwsuds", .first = 535, .count = 1 },
    .{ .name = "vpdpwusd", .first = 536, .count = 1 },
    .{ .name = "vpdpwusds", .first = 537, .count = 1 },
    .{ .name = "vpdpwuud", .first = 538, .count = 1 },
    .{ .name = "vpdpwuuds", .first = 539, .count = 1 },
    .{ .name = "vpermb", .first = 540, .count = 1 },
    .{ .name = "vpermd", .first = 541, .count = 1 },
    .{ .name = "vpermi2b", .first = 542, .count = 1 },
    .{ .name = "vpermi2d", .first = 543, .count = 1 },
    .{ .name = "vpermi2pd", .first = 544, .count = 1 },
    .{ .name = "vpermi2ps", .first = 545, .count = 1 },
    .{ .name = "vpermi2q", .first = 546, .count = 1 },
    .{ .name = "vpermi2w", .first = 547, .count = 1 },
    .{ .name = "vpermilpd", .first = 548, .count = 2 },
    .{ .name = "vpermilps", .first = 550, .count = 2 },
    .{ .name = "vpermpd", .first = 552, .count = 2 },
    .{ .name = "vpermps", .first = 554, .count = 1 },
    .{ .name = "vpermq", .first = 555, .count = 2 },
    .{ .name = "vpermt2b", .first = 557, .count = 1 },
    .{ .name = "vpermt2d", .first = 558, .count = 1 },
    .{ .name = "vpermt2pd", .first = 559, .count = 1 },
    .{ .name = "vpermt2ps", .first = 560, .count = 1 },
    .{ .name = "vpermt2q", .first = 561, .count = 1 },
    .{ .name = "vpermt2w", .first = 562, .count = 1 },
    .{ .name = "vpermw", .first = 563, .count = 1 },
    .{ .name = "vpexpandb", .first = 564, .count = 1 },
    .{ .name = "vpexpandd", .first = 565, .count = 1 },
    .{ .name = "vpexpandq", .first = 566, .count = 1 },
    .{ .name = "vpexpandw", .first = 567, .count = 1 },
    .{ .name = "vpextrb", .first = 568, .count = 1 },
    .{ .name = "vpextrd", .first = 569, .count = 1 },
    .{ .name = "vpextrq", .first = 570, .count = 1 },
    .{ .name = "vpextrw", .first = 571, .count = 2 },
    .{ .name = "vpgatherdd", .first = 573, .count = 1 },
    .{ .name = "vpgatherdq", .first = 574, .count = 1 },
    .{ .name = "vpgatherqd", .first = 575, .count = 1 },
    .{ .name = "vpgatherqq", .first = 576, .count = 1 },
    .{ .name = "vpinsrb", .first = 577, .count = 1 },
    .{ .name = "vpinsrd", .first = 578, .count = 1 },
    .{ .name = "vpinsrq", .first = 579, .count = 1 },
    .{ .name = "vpinsrw", .first = 580, .count = 1 },
    .{ .name = "vplzcntd", .first = 581, .count = 1 },
    .{ .name = "vplzcntq", .first = 582, .count = 1 },
    .{ .name = "vpmadd52huq", .first = 583, .count = 1 },
    .{ .name = "vpmadd52luq", .first = 584, .count = 1 },
    .{ .name = "vpmaddubsw", .first = 585, .count = 1 },
    .{ .name = "vpmaddwd", .first = 586, .count = 1 },
    .{ .name = "vpmaxsb", .first = 587, .count = 1 },
    .{ .name = "vpmaxsd", .first = 588, .count = 1 },
    .{ .name = "vpmaxsq", .first = 589, .count = 1 },
    .{ .name = "vpmaxsw", .first = 590, .count = 1 },
    .{ .name = "vpmaxub", .first = 591, .count = 1 },
    .{ .name = "vpmaxud", .first = 592, .count = 1 },
    .{ .name = "vpmaxuq", .first = 593, .count = 1 },
    .{ .name = "vpmaxuw", .first = 594, .count = 1 },
    .{ .name = "vpminsb", .first = 595, .count = 1 },
    .{ .name = "vpminsd", .first = 596, .count = 1 },
    .{ .name = "vpminsq", .first = 597, .count = 1 },
    .{ .name = "vpminsw", .first = 598, .count = 1 },
    .{ .name = "vpminub", .first = 599, .count = 1 },
    .{ .name = "vpminud", .first = 600, .count = 1 },
    .{ .name = "vpminuq", .first = 601, .count = 1 },
    .{ .name = "vpminuw", .first = 602, .count = 1 },
    .{ .name = "vpmovb2m", .first = 603, .count = 1 },
    .{ .name = "vpmovd2m", .first = 604, .count = 1 },
    .{ .name = "vpmovdb", .first = 605, .count = 1 },
    .{ .name = "vpmovdw", .first = 606, .count = 1 },
    .{ .name = "vpmovm2b", .first = 607, .count = 1 },
    .{ .name = "vpmovm2d", .first = 608, .count = 1 },
    .{ .name = "vpmovm2q", .first = 609, .count = 1 },
    .{ .name = "vpmovm2w", .first = 610, .count = 1 },
    .{ .name = "vpmovq2m", .first = 611, .count = 1 },
    .{ .name = "vpmovqb", .first = 612, .count = 1 },
    .{ .name = "vpmovqd", .first = 613, .count = 1 },
    .{ .name = "vpmovqw", .first = 614, .count = 1 },
    .{ .name = "vpmovsdb", .first = 615, .count = 1 },
    .{ .name = "vpmovsdw", .first = 616, .count = 1 },
    .{ .name = "vpmovsqb", .first = 617, .count = 1 },
    .{ .name = "vpmovsqd", .first = 618, .count = 1 },
    .{ .name = "vpmovsqw", .first = 619, .count = 1 },
    .{ .name = "vpmovswb", .first = 620, .count = 1 },
    .{ .name = "vpmovsxbd", .first = 621, .count = 1 },
    .{ .name = "vpmovsxbq", .first = 622, .count = 1 },
    .{ .name = "vpmovsxbw", .first = 623, .count = 1 },
    .{ .name = "vpmovsxdq", .first = 624, .count = 1 },
    .{ .name = "vpmovsxwd", .first = 625, .count = 1 },
    .{ .name = "vpmovsxwq", .first = 626, .count = 1 },
    .{ .name = "vpmovusdb", .first = 627, .count = 1 },
    .{ .name = "vpmovusdw", .first = 628, .count = 1 },
    .{ .name = "vpmovusqb", .first = 629, .count = 1 },
    .{ .name = "vpmovusqd", .first = 630, .count = 1 },
    .{ .name = "vpmovusqw", .first = 631, .count = 1 },
    .{ .name = "vpmovuswb", .first = 632, .count = 1 },
    .{ .name = "vpmovw2m", .first = 633, .count = 1 },
    .{ .name = "vpmovwb", .first = 634, .count = 1 },
    .{ .name = "vpmovzxbd", .first = 635, .count = 1 },
    .{ .name = "vpmovzxbq", .first = 636, .count = 1 },
    .{ .name = "vpmovzxbw", .first = 637, .count = 1 },
    .{ .name = "vpmovzxdq", .first = 638, .count = 1 },
    .{ .name = "vpmovzxwd", .first = 639, .count = 1 },
    .{ .name = "vpmovzxwq", .first = 640, .count = 1 },
    .{ .name = "vpmuldq", .first = 641, .count = 1 },
    .{ .name = "vpmulhrsw", .first = 642, .count = 1 },
    .{ .name = "vpmulhuw", .first = 643, .count = 1 },
    .{ .name = "vpmulhw", .first = 644, .count = 1 },
    .{ .name = "vpmulld", .first = 645, .count = 1 },
    .{ .name = "vpmullq", .first = 646, .count = 1 },
    .{ .name = "vpmullw", .first = 647, .count = 1 },
    .{ .name = "vpmultishiftqb", .first = 648, .count = 1 },
    .{ .name = "vpmuludq", .first = 649, .count = 1 },
    .{ .name = "vpopcntb", .first = 650, .count = 1 },
    .{ .name = "vpopcntd", .first = 651, .count = 1 },
    .{ .name = "vpopcntq", .first = 652, .count = 1 },
    .{ .name = "vpopcntw", .first = 653, .count = 1 },
    .{ .name = "vpord", .first = 654, .count = 1 },
    .{ .name = "vporq", .first = 655, .count = 1 },
    .{ .name = "vprold", .first = 656, .count = 1 },
    .{ .name = "vprolq", .first = 657, .count = 1 },
    .{ .name = "vprolvd", .first = 658, .count = 1 },
    .{ .name = "vprolvq", .first = 659, .count = 1 },
    .{ .name = "vprord", .first = 660, .count = 1 },
    .{ .name = "vprorq", .first = 661, .count = 1 },
    .{ .name = "vprorvd", .first = 662, .count = 1 },
    .{ .name = "vprorvq", .first = 663, .count = 1 },
    .{ .name = "vpsadbw", .first = 664, .count = 1 },
    .{ .name = "vpscatterdd", .first = 665, .count = 1 },
    .{ .name = "vpscatterdq", .first = 666, .count = 1 },
    .{ .name = "vpscatterqd", .first = 667, .count = 1 },
    .{ .name = "vpscatterqq", .first = 668, .count = 1 },
    .{ .name = "vpshldd", .first = 669, .count = 1 },
    .{ .name = "vpshldq", .first = 670, .count = 1 },
    .{ .name = "vpshldvd", .first = 671, .count = 1 },
    .{ .name = "vpshldvq", .first = 672, .count = 1 },
    .{ .name = "vpshldvw", .first = 673, .count = 1 },
    .{ .name = "vpshldw", .first = 674, .count = 1 },
    .{ .name = "vpshrdd", .first = 675, .count = 1 },
    .{ .name = "vpshrdq", .first = 676, .count = 1 },
    .{ .name = "vpshrdvd", .first = 677, .count = 1 },
    .{ .name = "vpshrdvq", .first = 678, .count = 1 },
    .{ .name = "vpshrdvw", .first = 679, .count = 1 },
    .{ .name = "vpshrdw", .first = 680, .count = 1 },
    .{ .name = "vpshufb", .first = 681, .count = 1 },
    .{ .name = "vpshufbitqmb", .first = 682, .count = 1 },
    .{ .name = "vpshufd", .first = 683, .count = 1 },
    .{ .name = "vpshufhw", .first = 684, .count = 1 },
    .{ .name = "vpshuflw", .first = 685, .count = 1 },
    .{ .name = "vpslld", .first = 686, .count = 2 },
    .{ .name = "vpslldq", .first = 688, .count = 1 },
    .{ .name = "vpsllq", .first = 689, .count = 2 },
    .{ .name = "vpsllvd", .first = 691, .count = 1 },
    .{ .name = "vpsllvq", .first = 692, .count = 1 },
    .{ .name = "vpsllvw", .first = 693, .count = 1 },
    .{ .name = "vpsllw", .first = 694, .count = 2 },
    .{ .name = "vpsrad", .first = 696, .count = 2 },
    .{ .name = "vpsraq", .first = 698, .count = 2 },
    .{ .name = "vpsravd", .first = 700, .count = 1 },
    .{ .name = "vpsravq", .first = 701, .count = 1 },
    .{ .name = "vpsravw", .first = 702, .count = 1 },
    .{ .name = "vpsraw", .first = 703, .count = 2 },
    .{ .name = "vpsrld", .first = 705, .count = 2 },
    .{ .name = "vpsrldq", .first = 707, .count = 1 },
    .{ .name = "vpsrlq", .first = 708, .count = 2 },
    .{ .name = "vpsrlvd", .first = 710, .count = 1 },
    .{ .name = "vpsrlvq", .first = 711, .count = 1 },
    .{ .name = "vpsrlvw", .first = 712, .count = 1 },
    .{ .name = "vpsrlw", .first = 713, .count = 2 },
    .{ .name = "vpsubb", .first = 715, .count = 1 },
    .{ .name = "vpsubd", .first = 716, .count = 1 },
    .{ .name = "vpsubq", .first = 717, .count = 1 },
    .{ .name = "vpsubsb", .first = 718, .count = 1 },
    .{ .name = "vpsubsw", .first = 719, .count = 1 },
    .{ .name = "vpsubusb", .first = 720, .count = 1 },
    .{ .name = "vpsubusw", .first = 721, .count = 1 },
    .{ .name = "vpsubw", .first = 722, .count = 1 },
    .{ .name = "vpternlogd", .first = 723, .count = 1 },
    .{ .name = "vpternlogq", .first = 724, .count = 1 },
    .{ .name = "vptestmb", .first = 725, .count = 1 },
    .{ .name = "vptestmd", .first = 726, .count = 1 },
    .{ .name = "vptestmq", .first = 727, .count = 1 },
    .{ .name = "vptestmw", .first = 728, .count = 1 },
    .{ .name = "vptestnmb", .first = 729, .count = 1 },
    .{ .name = "vptestnmd", .first = 730, .count = 1 },
    .{ .name = "vptestnmq", .first = 731, .count = 1 },
    .{ .name = "vptestnmw", .first = 732, .count = 1 },
    .{ .name = "vpunpckhbw", .first = 733, .count = 1 },
    .{ .name = "vpunpckhdq", .first = 734, .count = 1 },
    .{ .name = "vpunpckhqdq", .first = 735, .count = 1 },
    .{ .name = "vpunpckhwd", .first = 736, .count = 1 },
    .{ .name = "vpunpcklbw", .first = 737, .count = 1 },
    .{ .name = "vpunpckldq", .first = 738, .count = 1 },
    .{ .name = "vpunpcklqdq", .first = 739, .count = 1 },
    .{ .name = "vpunpcklwd", .first = 740, .count = 1 },
    .{ .name = "vpxord", .first = 741, .count = 1 },
    .{ .name = "vpxorq", .first = 742, .count = 1 },
    .{ .name = "vrangepd", .first = 743, .count = 1 },
    .{ .name = "vrangeps", .first = 744, .count = 1 },
    .{ .name = "vrangesd", .first = 745, .count = 1 },
    .{ .name = "vrangess", .first = 746, .count = 1 },
    .{ .name = "vrcp14pd", .first = 747, .count = 1 },
    .{ .name = "vrcp14ps", .first = 748, .count = 1 },
    .{ .name = "vrcp14sd", .first = 749, .count = 1 },
    .{ .name = "vrcp14ss", .first = 750, .count = 1 },
    .{ .name = "vrcp28pd", .first = 751, .count = 1 },
    .{ .name = "vrcp28ps", .first = 752, .count = 1 },
    .{ .name = "vrcp28sd", .first = 753, .count = 1 },
    .{ .name = "vrcp28ss", .first = 754, .count = 1 },
    .{ .name = "vrcpbf16", .first = 755, .count = 1 },
    .{ .name = "vrcpph", .first = 756, .count = 1 },
    .{ .name = "vrcpsh", .first = 757, .count = 1 },
    .{ .name = "vreducebf16", .first = 758, .count = 1 },
    .{ .name = "vreducepd", .first = 759, .count = 1 },
    .{ .name = "vreduceph", .first = 760, .count = 1 },
    .{ .name = "vreduceps", .first = 761, .count = 1 },
    .{ .name = "vreducesd", .first = 762, .count = 1 },
    .{ .name = "vreducesh", .first = 763, .count = 1 },
    .{ .name = "vreducess", .first = 764, .count = 1 },
    .{ .name = "vrndscalebf16", .first = 765, .count = 1 },
    .{ .name = "vrndscalepd", .first = 766, .count = 1 },
    .{ .name = "vrndscaleph", .first = 767, .count = 1 },
    .{ .name = "vrndscaleps", .first = 768, .count = 1 },
    .{ .name = "vrndscalesd", .first = 769, .count = 1 },
    .{ .name = "vrndscalesh", .first = 770, .count = 1 },
    .{ .name = "vrndscaless", .first = 771, .count = 1 },
    .{ .name = "vrsqrt14pd", .first = 772, .count = 1 },
    .{ .name = "vrsqrt14ps", .first = 773, .count = 1 },
    .{ .name = "vrsqrt14sd", .first = 774, .count = 1 },
    .{ .name = "vrsqrt14ss", .first = 775, .count = 1 },
    .{ .name = "vrsqrt28pd", .first = 776, .count = 1 },
    .{ .name = "vrsqrt28ps", .first = 777, .count = 1 },
    .{ .name = "vrsqrt28sd", .first = 778, .count = 1 },
    .{ .name = "vrsqrt28ss", .first = 779, .count = 1 },
    .{ .name = "vrsqrtbf16", .first = 780, .count = 1 },
    .{ .name = "vrsqrtph", .first = 781, .count = 1 },
    .{ .name = "vrsqrtsh", .first = 782, .count = 1 },
    .{ .name = "vscalefbf16", .first = 783, .count = 1 },
    .{ .name = "vscalefpd", .first = 784, .count = 1 },
    .{ .name = "vscalefph", .first = 785, .count = 1 },
    .{ .name = "vscalefps", .first = 786, .count = 1 },
    .{ .name = "vscalefsd", .first = 787, .count = 1 },
    .{ .name = "vscalefsh", .first = 788, .count = 1 },
    .{ .name = "vscalefss", .first = 789, .count = 1 },
    .{ .name = "vscatterdpd", .first = 790, .count = 1 },
    .{ .name = "vscatterdps", .first = 791, .count = 1 },
    .{ .name = "vscatterpf0dpd", .first = 792, .count = 1 },
    .{ .name = "vscatterpf0dps", .first = 793, .count = 1 },
    .{ .name = "vscatterpf0qpd", .first = 794, .count = 1 },
    .{ .name = "vscatterpf0qps", .first = 795, .count = 1 },
    .{ .name = "vscatterpf1dpd", .first = 796, .count = 1 },
    .{ .name = "vscatterpf1dps", .first = 797, .count = 1 },
    .{ .name = "vscatterpf1qpd", .first = 798, .count = 1 },
    .{ .name = "vscatterpf1qps", .first = 799, .count = 1 },
    .{ .name = "vscatterqpd", .first = 800, .count = 1 },
    .{ .name = "vscatterqps", .first = 801, .count = 1 },
    .{ .name = "vshuff32x4", .first = 802, .count = 1 },
    .{ .name = "vshuff64x2", .first = 803, .count = 1 },
    .{ .name = "vshufi32x4", .first = 804, .count = 1 },
    .{ .name = "vshufi64x2", .first = 805, .count = 1 },
    .{ .name = "vshufpd", .first = 806, .count = 1 },
    .{ .name = "vshufps", .first = 807, .count = 1 },
    .{ .name = "vsqrtbf16", .first = 808, .count = 1 },
    .{ .name = "vsqrtpd", .first = 809, .count = 1 },
    .{ .name = "vsqrtph", .first = 810, .count = 1 },
    .{ .name = "vsqrtps", .first = 811, .count = 1 },
    .{ .name = "vsqrtsd", .first = 812, .count = 1 },
    .{ .name = "vsqrtsh", .first = 813, .count = 1 },
    .{ .name = "vsqrtss", .first = 814, .count = 1 },
    .{ .name = "vsubbf16", .first = 815, .count = 1 },
    .{ .name = "vsubpd", .first = 816, .count = 1 },
    .{ .name = "vsubph", .first = 817, .count = 1 },
    .{ .name = "vsubps", .first = 818, .count = 1 },
    .{ .name = "vsubsd", .first = 819, .count = 1 },
    .{ .name = "vsubsh", .first = 820, .count = 1 },
    .{ .name = "vsubss", .first = 821, .count = 1 },
    .{ .name = "vucomisd", .first = 822, .count = 1 },
    .{ .name = "vucomish", .first = 823, .count = 1 },
    .{ .name = "vucomiss", .first = 824, .count = 1 },
    .{ .name = "vucomxsd", .first = 825, .count = 1 },
    .{ .name = "vucomxsh", .first = 826, .count = 1 },
    .{ .name = "vucomxss", .first = 827, .count = 1 },
    .{ .name = "vunpckhpd", .first = 828, .count = 1 },
    .{ .name = "vunpckhps", .first = 829, .count = 1 },
    .{ .name = "vunpcklpd", .first = 830, .count = 1 },
    .{ .name = "vunpcklps", .first = 831, .count = 1 },
    .{ .name = "vxorpd", .first = 832, .count = 1 },
    .{ .name = "vxorps", .first = 833, .count = 1 },
};

pub const rows = [_]Row{
    .{ .en = .rvm, .ops = .{ .v, .v, .mem, .none }, .lens = 4, .pp = 3, .map = 2, .w = 0, .op = 0x9a, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // v4fmaddps
    .{ .en = .rvm, .ops = .{ .x, .x, .mem, .none }, .lens = 8, .pp = 3, .map = 2, .w = 0, .op = 0x9b, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // v4fmaddss
    .{ .en = .rvm, .ops = .{ .v, .v, .mem, .none }, .lens = 4, .pp = 3, .map = 2, .w = 0, .op = 0xaa, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // v4fnmaddps
    .{ .en = .rvm, .ops = .{ .x, .x, .mem, .none }, .lens = 8, .pp = 3, .map = 2, .w = 0, .op = 0xab, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // v4fnmaddss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x58, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vaddbf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x58, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vaddpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x58, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vaddph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x58, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vaddps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x58, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vaddsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x58, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vaddsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x58, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vaddss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xde, .ext = 0, .tuple = .fvm }, // vaesdec
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xdf, .ext = 0, .tuple = .fvm }, // vaesdeclast
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xdc, .ext = 0, .tuple = .fvm }, // vaesenc
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xdd, .ext = 0, .tuple = .fvm }, // vaesenclast
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x03, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // valignd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x03, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // valignq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x55, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vandnpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x55, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vandnps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x54, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vandpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x54, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vandps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x65, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vblendmpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x65, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vblendmps
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 6, .pp = 1, .map = 2, .w = 0, .op = 0x19, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vbroadcastf32x2
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 6, .pp = 1, .map = 2, .w = 0, .op = 0x1a, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vbroadcastf32x4
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0x1b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vbroadcastf32x8
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 6, .pp = 1, .map = 2, .w = 1, .op = 0x1a, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vbroadcastf64x2
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0x1b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vbroadcastf64x4
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x59, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vbroadcasti32x2
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 6, .pp = 1, .map = 2, .w = 0, .op = 0x5a, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vbroadcasti32x4
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0x5b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vbroadcasti32x8
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 6, .pp = 1, .map = 2, .w = 1, .op = 0x5a, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vbroadcasti64x2
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0x5b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vbroadcasti64x4
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 6, .pp = 1, .map = 2, .w = 1, .op = 0x19, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vbroadcastsd
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x18, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vbroadcastss
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 3, .map = 3, .w = 0, .op = 0xc2, .ext = 0, .tuple = .fv2, .mask = true }, // vcmpbf16
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xc2, .ext = 0, .tuple = .fv8, .mask = true, .sae = true }, // vcmppd
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 0, .map = 3, .w = 0, .op = 0xc2, .ext = 0, .tuple = .fv2, .mask = true, .sae = true }, // vcmpph
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0xc2, .ext = 0, .tuple = .fv4, .mask = true, .sae = true }, // vcmpps
    .{ .en = .rvmi, .ops = .{ .k, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0xc2, .ext = 0, .tuple = .t8, .mask = true, .sae = true }, // vcmpsd
    .{ .en = .rvmi, .ops = .{ .k, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 2, .map = 3, .w = 0, .op = 0xc2, .ext = 0, .tuple = .t2, .mask = true, .sae = true }, // vcmpsh
    .{ .en = .rvmi, .ops = .{ .k, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0xc2, .ext = 0, .tuple = .t4, .mask = true, .sae = true }, // vcmpss
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 1, .map = 5, .w = 0, .op = 0x2f, .ext = 0, .tuple = .t2 }, // vcomisbf16
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 1, .map = 1, .w = 1, .op = 0x2f, .ext = 0, .tuple = .t8, .sae = true }, // vcomisd
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 0, .map = 5, .w = 0, .op = 0x2f, .ext = 0, .tuple = .t2, .sae = true }, // vcomish
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 0, .map = 1, .w = 0, .op = 0x2f, .ext = 0, .tuple = .t4, .sae = true }, // vcomiss
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x8a, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vcompresspd
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x8a, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vcompressps
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x2f, .ext = 0, .tuple = .t8, .sae = true }, // vcomxsd
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x2f, .ext = 0, .tuple = .t2, .sae = true }, // vcomxsh
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x2f, .ext = 0, .tuple = .t4, .sae = true }, // vcomxss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 2, .w = 0, .op = 0x74, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvt2ph2bf8
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x74, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvt2ph2bf8s
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x18, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvt2ph2hf8
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x1b, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvt2ph2hf8s
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x67, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvt2ps2phx
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x69, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtbf162ibs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x6b, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtbf162iubs
    .{ .en = .rvm, .ops = .{ .h, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 2, .w = 0, .op = 0x74, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtbiasph2bf8
    .{ .en = .rvm, .ops = .{ .h, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x74, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtbiasph2bf8s
    .{ .en = .rvm, .ops = .{ .h, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x18, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtbiasph2hf8
    .{ .en = .rvm, .ops = .{ .h, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x1b, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtbiasph2hf8s
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0xe6, .ext = 0, .tuple = .hv4, .mask = true, .zero = true }, // vcvtdq2pd
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x5b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtdq2ph
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x5b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtdq2ps
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x1e, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vcvthf82ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 2, .w = 0, .op = 0x72, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vcvtne2ps2bf16
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x72, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vcvtneps2bf16
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 1, .op = 0xe6, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtpd2dq
    .{ .en = .rm, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 1, .op = 0x5a, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtpd2ph
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x5a, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtpd2ps
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x7b, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtpd2qq
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 1, .op = 0x79, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtpd2udq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x79, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtpd2uqq
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x74, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtph2bf8
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 5, .w = 0, .op = 0x74, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtph2bf8s
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x5b, .ext = 0, .tuple = .hv2, .mask = true, .zero = true, .round = true }, // vcvtph2dq
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 5, .w = 0, .op = 0x18, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtph2hf8
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 5, .w = 0, .op = 0x1b, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvtph2hf8s
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x69, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vcvtph2ibs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x6b, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vcvtph2iubs
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x5a, .ext = 0, .tuple = .qv2, .mask = true, .zero = true, .sae = true }, // vcvtph2pd
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x13, .ext = 0, .tuple = .hvm, .mask = true, .zero = true, .sae = true }, // vcvtph2ps
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x13, .ext = 0, .tuple = .hv2, .mask = true, .zero = true, .sae = true }, // vcvtph2psx
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x7b, .ext = 0, .tuple = .qv2, .mask = true, .zero = true, .round = true }, // vcvtph2qq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x79, .ext = 0, .tuple = .hv2, .mask = true, .zero = true, .round = true }, // vcvtph2udq
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x79, .ext = 0, .tuple = .qv2, .mask = true, .zero = true, .round = true }, // vcvtph2uqq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x7d, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vcvtph2uw
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x7d, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vcvtph2w
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x5b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtps2dq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x69, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtps2ibs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x6b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtps2iubs
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x5a, .ext = 0, .tuple = .hv4, .mask = true, .zero = true, .sae = true }, // vcvtps2pd
    .{ .en = .mri, .ops = .{ .h, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x1d, .ext = 0, .tuple = .hvm, .mask = true, .zero = true, .sae = true }, // vcvtps2ph
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x1d, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtps2phx
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x7b, .ext = 0, .tuple = .hv4, .mask = true, .zero = true, .round = true }, // vcvtps2qq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x79, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtps2udq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x79, .ext = 0, .tuple = .hv4, .mask = true, .zero = true, .round = true }, // vcvtps2uqq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 1, .op = 0xe6, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtqq2pd
    .{ .en = .rm, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 1, .op = 0x5b, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtqq2ph
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 1, .op = 0x5b, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtqq2ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 5, .w = 1, .op = 0x5a, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vcvtsd2sh
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 0, .op = 0x2d, .ext = 0, .tuple = .t8, .round = true }, // vcvtsd2si
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x2d, .ext = 0, .tuple = .t8, .round = true }, // vcvtsd2si
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x5a, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vcvtsd2ss
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 0, .op = 0x79, .ext = 0, .tuple = .t8, .round = true }, // vcvtsd2usi
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x79, .ext = 0, .tuple = .t8, .round = true }, // vcvtsd2usi
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x5a, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vcvtsh2sd
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x2d, .ext = 0, .tuple = .t2, .round = true }, // vcvtsh2si
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x2d, .ext = 0, .tuple = .t2, .round = true }, // vcvtsh2si
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 0, .map = 6, .w = 0, .op = 0x13, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vcvtsh2ss
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x79, .ext = 0, .tuple = .t2, .round = true }, // vcvtsh2usi
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x79, .ext = 0, .tuple = .t2, .round = true }, // vcvtsh2usi
    .{ .en = .rvm, .ops = .{ .x, .x, .r32, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 0, .op = 0x2a, .ext = 0, .tuple = .t4 }, // vcvtsi2sd
    .{ .en = .rvm, .ops = .{ .x, .x, .r64, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x2a, .ext = 0, .tuple = .t8, .round = true }, // vcvtsi2sd
    .{ .en = .rvm, .ops = .{ .x, .x, .r32, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x2a, .ext = 0, .tuple = .t4, .round = true }, // vcvtsi2sh
    .{ .en = .rvm, .ops = .{ .x, .x, .r64, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x2a, .ext = 0, .tuple = .t8, .round = true }, // vcvtsi2sh
    .{ .en = .rvm, .ops = .{ .x, .x, .r32, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x2a, .ext = 0, .tuple = .t4, .round = true }, // vcvtsi2ss
    .{ .en = .rvm, .ops = .{ .x, .x, .r64, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 1, .op = 0x2a, .ext = 0, .tuple = .t8, .round = true }, // vcvtsi2ss
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x5a, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vcvtss2sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 0, .map = 5, .w = 0, .op = 0x1d, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vcvtss2sh
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x2d, .ext = 0, .tuple = .t4, .round = true }, // vcvtss2si
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 1, .op = 0x2d, .ext = 0, .tuple = .t4, .round = true }, // vcvtss2si
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x79, .ext = 0, .tuple = .t4, .round = true }, // vcvtss2usi
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 1, .op = 0x79, .ext = 0, .tuple = .t4, .round = true }, // vcvtss2usi
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x68, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvttbf162ibs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x6a, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vcvttbf162iubs
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xe6, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2dq
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 1, .op = 0x6d, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2dqs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x7a, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2qq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 1, .op = 0x6d, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2qqs
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 1, .op = 0x78, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2udq
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 1, .op = 0x6c, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2udqs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x78, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2uqq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 1, .op = 0x6c, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vcvttpd2uqqs
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 5, .w = 0, .op = 0x5b, .ext = 0, .tuple = .hv2, .mask = true, .zero = true, .sae = true }, // vcvttph2dq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x68, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vcvttph2ibs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x6a, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vcvttph2iubs
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x7a, .ext = 0, .tuple = .qv2, .mask = true, .zero = true, .sae = true }, // vcvttph2qq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x78, .ext = 0, .tuple = .hv2, .mask = true, .zero = true, .sae = true }, // vcvttph2udq
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x78, .ext = 0, .tuple = .qv2, .mask = true, .zero = true, .sae = true }, // vcvttph2uqq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x7c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vcvttph2uw
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x7c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vcvttph2w
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0x5b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vcvttps2dq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x6d, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vcvttps2dqs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x68, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vcvttps2ibs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x6a, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vcvttps2iubs
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x7a, .ext = 0, .tuple = .hv4, .mask = true, .zero = true, .sae = true }, // vcvttps2qq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x6d, .ext = 0, .tuple = .hv4, .mask = true, .zero = true, .sae = true }, // vcvttps2qqs
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x78, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vcvttps2udq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x6c, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vcvttps2udqs
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x78, .ext = 0, .tuple = .hv4, .mask = true, .zero = true, .sae = true }, // vcvttps2uqq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x6c, .ext = 0, .tuple = .hv4, .mask = true, .zero = true, .sae = true }, // vcvttps2uqqs
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 0, .op = 0x2c, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2si
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x2c, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2si
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 5, .w = 0, .op = 0x6d, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2sis
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 5, .w = 1, .op = 0x6d, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2sis
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 0, .op = 0x78, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2usi
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x78, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2usi
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 5, .w = 0, .op = 0x6c, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2usis
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 5, .w = 1, .op = 0x6c, .ext = 0, .tuple = .t8, .sae = true }, // vcvttsd2usis
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x2c, .ext = 0, .tuple = .t2, .sae = true }, // vcvttsh2si
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x2c, .ext = 0, .tuple = .t2, .sae = true }, // vcvttsh2si
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x78, .ext = 0, .tuple = .t2, .sae = true }, // vcvttsh2usi
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x78, .ext = 0, .tuple = .t2, .sae = true }, // vcvttsh2usi
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x2c, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2si
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 1, .op = 0x2c, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2si
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x6d, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2sis
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x6d, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2sis
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x78, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2usi
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 1, .op = 0x78, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2usi
    .{ .en = .rm, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x6c, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2usis
    .{ .en = .rm, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x6c, .ext = 0, .tuple = .t4, .sae = true }, // vcvttss2usis
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0x7a, .ext = 0, .tuple = .hv4, .mask = true, .zero = true }, // vcvtudq2pd
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x7a, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtudq2ph
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 0, .op = 0x7a, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vcvtudq2ps
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 1, .op = 0x7a, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtuqq2pd
    .{ .en = .rm, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 1, .op = 0x7a, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtuqq2ph
    .{ .en = .rm, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 1, .op = 0x7a, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vcvtuqq2ps
    .{ .en = .rvm, .ops = .{ .x, .x, .r32, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 0, .op = 0x7b, .ext = 0, .tuple = .t4 }, // vcvtusi2sd
    .{ .en = .rvm, .ops = .{ .x, .x, .r64, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x7b, .ext = 0, .tuple = .t8, .round = true }, // vcvtusi2sd
    .{ .en = .rvm, .ops = .{ .x, .x, .r32, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x7b, .ext = 0, .tuple = .t4, .round = true }, // vcvtusi2sh
    .{ .en = .rvm, .ops = .{ .x, .x, .r64, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 1, .op = 0x7b, .ext = 0, .tuple = .t8, .round = true }, // vcvtusi2sh
    .{ .en = .rvm, .ops = .{ .x, .x, .r32, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x7b, .ext = 0, .tuple = .t4, .round = true }, // vcvtusi2ss
    .{ .en = .rvm, .ops = .{ .x, .x, .r64, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 1, .op = 0x7b, .ext = 0, .tuple = .t8, .round = true }, // vcvtusi2ss
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x7d, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vcvtuw2ph
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 5, .w = 0, .op = 0x7d, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vcvtw2ph
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x42, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vdbpsadbw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x5e, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vdivbf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x5e, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vdivpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x5e, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vdivph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x5e, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vdivps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x5e, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vdivsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x5e, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vdivsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x5e, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vdivss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x52, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vdpbf16ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 2, .w = 0, .op = 0x52, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vdpphps
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc8, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vexp2pd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc8, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vexp2ps
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x88, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vexpandpd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x88, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vexpandps
    .{ .en = .mri, .ops = .{ .x, .v, .imm8, .none }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 0, .op = 0x19, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vextractf32x4
    .{ .en = .mri, .ops = .{ .y, .v, .imm8, .none }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 0, .op = 0x1b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vextractf32x8
    .{ .en = .mri, .ops = .{ .x, .v, .imm8, .none }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x19, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vextractf64x2
    .{ .en = .mri, .ops = .{ .y, .v, .imm8, .none }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 1, .op = 0x1b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vextractf64x4
    .{ .en = .mri, .ops = .{ .x, .v, .imm8, .none }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 0, .op = 0x39, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vextracti32x4
    .{ .en = .mri, .ops = .{ .y, .v, .imm8, .none }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 0, .op = 0x3b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vextracti32x8
    .{ .en = .mri, .ops = .{ .x, .v, .imm8, .none }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x39, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vextracti64x2
    .{ .en = .mri, .ops = .{ .y, .v, .imm8, .none }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 1, .op = 0x3b, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vextracti64x4
    .{ .en = .mri, .ops = .{ .r32, .x, .imm8, .none }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 0, .op = 0x17, .ext = 0, .tuple = .t4 }, // vextractps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 6, .w = 0, .op = 0x56, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfcmaddcph
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 6, .w = 0, .op = 0x57, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfcmaddcsh
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 6, .w = 0, .op = 0xd6, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfcmulcph
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 6, .w = 0, .op = 0xd7, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfcmulcsh
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x54, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vfixupimmpd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x54, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vfixupimmps
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 1, .op = 0x55, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vfixupimmsd
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 0, .op = 0x55, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vfixupimmss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x98, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfmadd132bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x98, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmadd132pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x98, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmadd132ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x98, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmadd132ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x99, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfmadd132sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x99, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfmadd132sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x99, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmadd132ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xa8, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfmadd213bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xa8, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmadd213pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xa8, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmadd213ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xa8, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmadd213ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xa9, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfmadd213sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xa9, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfmadd213sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xa9, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmadd213ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xb8, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfmadd231bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xb8, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmadd231pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xb8, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmadd231ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xb8, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmadd231ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xb9, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfmadd231sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xb9, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfmadd231sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xb9, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmadd231ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 6, .w = 0, .op = 0x56, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmaddcph
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 6, .w = 0, .op = 0x57, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmaddcsh
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x96, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmaddsub132pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x96, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmaddsub132ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x96, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmaddsub132ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xa6, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmaddsub213pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xa6, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmaddsub213ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xa6, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmaddsub213ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xb6, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmaddsub231pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xb6, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmaddsub231ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xb6, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmaddsub231ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x9a, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfmsub132bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x9a, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmsub132pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x9a, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmsub132ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x9a, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmsub132ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x9b, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfmsub132sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x9b, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfmsub132sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x9b, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmsub132ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xaa, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfmsub213bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xaa, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmsub213pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xaa, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmsub213ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xaa, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmsub213ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xab, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfmsub213sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xab, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfmsub213sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xab, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmsub213ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xba, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfmsub231bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xba, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmsub231pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xba, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmsub231ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xba, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmsub231ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xbb, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfmsub231sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xbb, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfmsub231sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xbb, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmsub231ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x97, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmsubadd132pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x97, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmsubadd132ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x97, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmsubadd132ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xa7, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmsubadd213pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xa7, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmsubadd213ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xa7, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmsubadd213ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xb7, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfmsubadd231pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xb7, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfmsubadd231ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xb7, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmsubadd231ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 6, .w = 0, .op = 0xd6, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfmulcph
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 6, .w = 0, .op = 0xd7, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfmulcsh
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x9c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfnmadd132bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x9c, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfnmadd132pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x9c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfnmadd132ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x9c, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfnmadd132ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x9d, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfnmadd132sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x9d, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfnmadd132sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x9d, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfnmadd132ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xac, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfnmadd213bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xac, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfnmadd213pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xac, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfnmadd213ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xac, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfnmadd213ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xad, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfnmadd213sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xad, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfnmadd213sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xad, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfnmadd213ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xbc, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfnmadd231bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xbc, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfnmadd231pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xbc, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfnmadd231ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xbc, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfnmadd231ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xbd, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfnmadd231sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xbd, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfnmadd231sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xbd, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfnmadd231ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x9e, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfnmsub132bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x9e, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfnmsub132pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x9e, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfnmsub132ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x9e, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfnmsub132ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x9f, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfnmsub132sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x9f, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfnmsub132sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x9f, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfnmsub132ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xae, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfnmsub213bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xae, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfnmsub213pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xae, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfnmsub213ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xae, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfnmsub213ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xaf, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfnmsub213sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xaf, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfnmsub213sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xaf, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfnmsub213ss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0xbe, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vfnmsub231bf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xbe, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vfnmsub231pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0xbe, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vfnmsub231ph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xbe, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vfnmsub231ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xbf, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vfnmsub231sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0xbf, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vfnmsub231sh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xbf, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vfnmsub231ss
    .{ .en = .rmi, .ops = .{ .k, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 3, .map = 3, .w = 0, .op = 0x66, .ext = 0, .tuple = .fv2, .mask = true }, // vfpclassbf16
    .{ .en = .rmi, .ops = .{ .k, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x66, .ext = 0, .tuple = .fv8, .mask = true }, // vfpclasspd
    .{ .en = .rmi, .ops = .{ .k, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 0, .map = 3, .w = 0, .op = 0x66, .ext = 0, .tuple = .fv2, .mask = true }, // vfpclassph
    .{ .en = .rmi, .ops = .{ .k, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x66, .ext = 0, .tuple = .fv4, .mask = true }, // vfpclassps
    .{ .en = .rmi, .ops = .{ .k, .x, .imm8, .none }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 1, .op = 0x67, .ext = 0, .tuple = .t8, .mask = true }, // vfpclasssd
    .{ .en = .rmi, .ops = .{ .k, .x, .imm8, .none }, .mem = true, .lens = 8, .pp = 0, .map = 3, .w = 0, .op = 0x67, .ext = 0, .tuple = .t2, .mask = true }, // vfpclasssh
    .{ .en = .rmi, .ops = .{ .k, .x, .imm8, .none }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 0, .op = 0x67, .ext = 0, .tuple = .t4, .mask = true }, // vfpclassss
    .{ .en = .rm, .ops = .{ .v, .sh, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x92, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vgatherdpd
    .{ .en = .rm, .ops = .{ .v, .sv, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x92, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vgatherdps
    .{ .en = .m, .ops = .{ .sh, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc6, .ext = 1, .tuple = .t8, .mask = true, .needs = true }, // vgatherpf0dpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc6, .ext = 1, .tuple = .t4, .mask = true, .needs = true }, // vgatherpf0dps
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc7, .ext = 1, .tuple = .t8, .mask = true, .needs = true }, // vgatherpf0qpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc7, .ext = 1, .tuple = .t4, .mask = true, .needs = true }, // vgatherpf0qps
    .{ .en = .m, .ops = .{ .sh, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc6, .ext = 2, .tuple = .t8, .mask = true, .needs = true }, // vgatherpf1dpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc6, .ext = 2, .tuple = .t4, .mask = true, .needs = true }, // vgatherpf1dps
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc7, .ext = 2, .tuple = .t8, .mask = true, .needs = true }, // vgatherpf1qpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc7, .ext = 2, .tuple = .t4, .mask = true, .needs = true }, // vgatherpf1qps
    .{ .en = .rm, .ops = .{ .v, .sv, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x93, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vgatherqpd
    .{ .en = .rm, .ops = .{ .h, .sv, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x93, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vgatherqps
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x42, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vgetexpbf16
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x42, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vgetexppd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x42, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vgetexpph
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x42, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vgetexpps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x43, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vgetexpsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x43, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vgetexpsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x43, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vgetexpss
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 3, .map = 3, .w = 0, .op = 0x26, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vgetmantbf16
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x26, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vgetmantpd
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 0, .map = 3, .w = 0, .op = 0x26, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vgetmantph
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x26, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vgetmantps
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 1, .op = 0x27, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vgetmantsd
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 0, .map = 3, .w = 0, .op = 0x27, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vgetmantsh
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 0, .op = 0x27, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vgetmantss
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0xcf, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vgf2p8affineinvqb
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0xce, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vgf2p8affineqb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xcf, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vgf2p8mulb
    .{ .en = .rvmi, .ops = .{ .v, .v, .x, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 0, .op = 0x18, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vinsertf32x4
    .{ .en = .rvmi, .ops = .{ .v, .v, .y, .imm8 }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 0, .op = 0x1a, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vinsertf32x8
    .{ .en = .rvmi, .ops = .{ .v, .v, .x, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x18, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vinsertf64x2
    .{ .en = .rvmi, .ops = .{ .v, .v, .y, .imm8 }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 1, .op = 0x1a, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vinsertf64x4
    .{ .en = .rvmi, .ops = .{ .v, .v, .x, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 0, .op = 0x38, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vinserti32x4
    .{ .en = .rvmi, .ops = .{ .v, .v, .y, .imm8 }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 0, .op = 0x3a, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vinserti32x8
    .{ .en = .rvmi, .ops = .{ .v, .v, .x, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x38, .ext = 0, .tuple = .t16, .mask = true, .zero = true }, // vinserti64x2
    .{ .en = .rvmi, .ops = .{ .v, .v, .y, .imm8 }, .mem = true, .lens = 4, .pp = 1, .map = 3, .w = 1, .op = 0x3a, .ext = 0, .tuple = .t32, .mask = true, .zero = true }, // vinserti64x4
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 0, .op = 0x21, .ext = 0, .tuple = .t4 }, // vinsertps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x5f, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vmaxbf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x5f, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vmaxpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x5f, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vmaxph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x5f, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vmaxps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x5f, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vmaxsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x5f, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vmaxsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x5f, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vmaxss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x5d, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vminbf16
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 3, .map = 3, .w = 0, .op = 0x52, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vminmaxbf16
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x52, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vminmaxpd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 0, .map = 3, .w = 0, .op = 0x52, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vminmaxph
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x52, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vminmaxps
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 1, .op = 0x53, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vminmaxsd
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 0, .map = 3, .w = 0, .op = 0x53, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vminmaxsh
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 0, .op = 0x53, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vminmaxss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x5d, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vminpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x5d, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vminph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x5d, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vminps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x5d, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vminsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x5d, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vminsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x5d, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vminss
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x28, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovapd
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x29, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovapd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x28, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovaps
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x29, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovaps
    .{ .en = .rm, .ops = .{ .x, .r32, .none, .none }, .mem = true, .lens = 1, .pp = 1, .map = 1, .w = 0, .op = 0x6e, .ext = 0, .tuple = .t4 }, // vmovd
    .{ .en = .mr, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 1, .pp = 1, .map = 1, .w = 0, .op = 0x7e, .ext = 0, .tuple = .t4 }, // vmovd
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 1, .pp = 2, .map = 1, .w = 0, .op = 0x7e, .ext = 0, .tuple = .t4 }, // vmovd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 1, .op = 0x12, .ext = 0, .tuple = .dup, .mask = true, .zero = true }, // vmovddup
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqa32
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x7f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqa32
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqa64
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x7f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqa64
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 1, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu16
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 1, .op = 0x7f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu16
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu32
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0x7f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu32
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 1, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu64
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 1, .op = 0x7f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu64
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 0, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu8
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 0, .op = 0x7f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovdqu8
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .lens = 1, .pp = 0, .map = 1, .w = 0, .op = 0x12, .ext = 0, .tuple = .none }, // vmovhlps
    .{ .en = .rvm, .ops = .{ .x, .x, .mem, .none }, .lens = 1, .pp = 1, .map = 1, .w = 1, .op = 0x16, .ext = 0, .tuple = .t8 }, // vmovhpd
    .{ .en = .mr, .ops = .{ .mem, .x, .none, .none }, .lens = 1, .pp = 1, .map = 1, .w = 1, .op = 0x17, .ext = 0, .tuple = .t8 }, // vmovhpd
    .{ .en = .rvm, .ops = .{ .x, .x, .mem, .none }, .lens = 1, .pp = 0, .map = 1, .w = 0, .op = 0x16, .ext = 0, .tuple = .t8 }, // vmovhps
    .{ .en = .mr, .ops = .{ .mem, .x, .none, .none }, .lens = 1, .pp = 0, .map = 1, .w = 0, .op = 0x17, .ext = 0, .tuple = .t8 }, // vmovhps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .lens = 1, .pp = 0, .map = 1, .w = 0, .op = 0x16, .ext = 0, .tuple = .none }, // vmovlhps
    .{ .en = .rvm, .ops = .{ .x, .x, .mem, .none }, .lens = 1, .pp = 1, .map = 1, .w = 1, .op = 0x12, .ext = 0, .tuple = .t8 }, // vmovlpd
    .{ .en = .mr, .ops = .{ .mem, .x, .none, .none }, .lens = 1, .pp = 1, .map = 1, .w = 1, .op = 0x13, .ext = 0, .tuple = .t8 }, // vmovlpd
    .{ .en = .rvm, .ops = .{ .x, .x, .mem, .none }, .lens = 1, .pp = 0, .map = 1, .w = 0, .op = 0x12, .ext = 0, .tuple = .t8 }, // vmovlps
    .{ .en = .mr, .ops = .{ .mem, .x, .none, .none }, .lens = 1, .pp = 0, .map = 1, .w = 0, .op = 0x13, .ext = 0, .tuple = .t8 }, // vmovlps
    .{ .en = .mr, .ops = .{ .mem, .v, .none, .none }, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe7, .ext = 0, .tuple = .fvm }, // vmovntdq
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x2a, .ext = 0, .tuple = .fvm }, // vmovntdqa
    .{ .en = .mr, .ops = .{ .mem, .v, .none, .none }, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x2b, .ext = 0, .tuple = .fvm }, // vmovntpd
    .{ .en = .mr, .ops = .{ .mem, .v, .none, .none }, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x2b, .ext = 0, .tuple = .fvm }, // vmovntps
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 1, .pp = 2, .map = 1, .w = 1, .op = 0x7e, .ext = 0, .tuple = .t8 }, // vmovq
    .{ .en = .mr, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 1, .pp = 1, .map = 1, .w = 1, .op = 0xd6, .ext = 0, .tuple = .t8 }, // vmovq
    .{ .en = .rm, .ops = .{ .x, .r64, .none, .none }, .mem = true, .lens = 1, .pp = 1, .map = 1, .w = 1, .op = 0x6e, .ext = 0, .tuple = .t8 }, // vmovq
    .{ .en = .mr, .ops = .{ .r64, .x, .none, .none }, .mem = true, .lens = 1, .pp = 1, .map = 1, .w = 1, .op = 0x7e, .ext = 0, .tuple = .t8 }, // vmovq
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 7, .pp = 3, .map = 5, .w = 0, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovrsb
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 7, .pp = 2, .map = 5, .w = 0, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovrsd
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 7, .pp = 2, .map = 5, .w = 1, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovrsq
    .{ .en = .rm, .ops = .{ .v, .mem, .none, .none }, .lens = 7, .pp = 3, .map = 5, .w = 1, .op = 0x6f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovrsw
    .{ .en = .rm, .ops = .{ .x, .mem, .none, .none }, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x10, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vmovsd
    .{ .en = .mr, .ops = .{ .mem, .x, .none, .none }, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x11, .ext = 0, .tuple = .t8, .mask = true }, // vmovsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x10, .ext = 0, .tuple = .none, .mask = true, .zero = true }, // vmovsd
    .{ .en = .rm, .ops = .{ .x, .mem, .none, .none }, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x10, .ext = 0, .tuple = .t2, .mask = true, .zero = true }, // vmovsh
    .{ .en = .mr, .ops = .{ .mem, .x, .none, .none }, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x11, .ext = 0, .tuple = .t2, .mask = true }, // vmovsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x10, .ext = 0, .tuple = .none, .mask = true, .zero = true }, // vmovsh
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0x16, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovshdup
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0x12, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovsldup
    .{ .en = .rm, .ops = .{ .x, .mem, .none, .none }, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x10, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vmovss
    .{ .en = .mr, .ops = .{ .mem, .x, .none, .none }, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x11, .ext = 0, .tuple = .t4, .mask = true }, // vmovss
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x10, .ext = 0, .tuple = .none, .mask = true, .zero = true }, // vmovss
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x10, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovupd
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x11, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovupd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x10, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovups
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x11, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmovups
    .{ .en = .rm, .ops = .{ .x, .r32, .none, .none }, .mem = true, .lens = 1, .pp = 1, .map = 5, .w = 0, .op = 0x6e, .ext = 0, .tuple = .t2 }, // vmovw
    .{ .en = .mr, .ops = .{ .r32, .x, .none, .none }, .mem = true, .lens = 1, .pp = 1, .map = 5, .w = 0, .op = 0x7e, .ext = 0, .tuple = .t2 }, // vmovw
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 1, .pp = 2, .map = 5, .w = 0, .op = 0x6e, .ext = 0, .tuple = .t2 }, // vmovw
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 2, .map = 3, .w = 0, .op = 0x42, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vmpsadbw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x59, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vmulbf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x59, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vmulpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x59, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vmulph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x59, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vmulps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x59, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vmulsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x59, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vmulsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x59, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vmulss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x56, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vorpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x56, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vorps
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 2, .w = 0, .op = 0x68, .ext = 0, .tuple = .fv4 }, // vp2intersectd
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 2, .w = 1, .op = 0x68, .ext = 0, .tuple = .fv8 }, // vp2intersectq
    .{ .en = .rvm, .ops = .{ .v, .v, .mem, .none }, .lens = 4, .pp = 3, .map = 2, .w = 0, .op = 0x52, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vp4dpwssd
    .{ .en = .rvm, .ops = .{ .v, .v, .mem, .none }, .lens = 4, .pp = 3, .map = 2, .w = 0, .op = 0x53, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vp4dpwssds
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x1c, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpabsb
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x1e, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpabsd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x1f, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpabsq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x1d, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpabsw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x6b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpackssdw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x63, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpacksswb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x2b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpackusdw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x67, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpackuswb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xfc, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpaddb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xfe, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpaddd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xd4, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpaddq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xec, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpaddsb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xed, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpaddsw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xdc, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpaddusb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xdd, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpaddusw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xfd, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpaddw
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x0f, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpalignr
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xdb, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpandd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xdf, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpandnd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xdf, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpandnq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xdb, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpandq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe0, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpavgb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe3, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpavgw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x66, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpblendmb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x64, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpblendmd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x64, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpblendmq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x66, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpblendmw
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x78, .ext = 0, .tuple = .t1, .mask = true, .zero = true }, // vpbroadcastb
    .{ .en = .rm, .ops = .{ .v, .r32, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x7a, .ext = 0, .tuple = .none, .mask = true, .zero = true }, // vpbroadcastb
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x58, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vpbroadcastd
    .{ .en = .rm, .ops = .{ .v, .r32, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x7c, .ext = 0, .tuple = .none, .mask = true, .zero = true }, // vpbroadcastd
    .{ .en = .rm, .ops = .{ .v, .k, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 1, .op = 0x2a, .ext = 0, .tuple = .none }, // vpbroadcastmb2q
    .{ .en = .rm, .ops = .{ .v, .k, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x3a, .ext = 0, .tuple = .none }, // vpbroadcastmw2d
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x59, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vpbroadcastq
    .{ .en = .rm, .ops = .{ .v, .r64, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x7c, .ext = 0, .tuple = .none, .mask = true, .zero = true }, // vpbroadcastq
    .{ .en = .rm, .ops = .{ .v, .x, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x79, .ext = 0, .tuple = .t2, .mask = true, .zero = true }, // vpbroadcastw
    .{ .en = .rm, .ops = .{ .v, .r32, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x7b, .ext = 0, .tuple = .none, .mask = true, .zero = true }, // vpbroadcastw
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x44, .ext = 0, .tuple = .fvm }, // vpclmulqdq
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x3f, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpb
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x1f, .ext = 0, .tuple = .fv4, .mask = true }, // vpcmpd
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x74, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpeqb
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x76, .ext = 0, .tuple = .fv4, .mask = true }, // vpcmpeqd
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x29, .ext = 0, .tuple = .fv8, .mask = true }, // vpcmpeqq
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x75, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpeqw
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x64, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpgtb
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x66, .ext = 0, .tuple = .fv4, .mask = true }, // vpcmpgtd
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x37, .ext = 0, .tuple = .fv8, .mask = true }, // vpcmpgtq
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x65, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpgtw
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x1f, .ext = 0, .tuple = .fv8, .mask = true }, // vpcmpq
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x3e, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpub
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x1e, .ext = 0, .tuple = .fv4, .mask = true }, // vpcmpud
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x1e, .ext = 0, .tuple = .fv8, .mask = true }, // vpcmpuq
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x3e, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpuw
    .{ .en = .rvmi, .ops = .{ .k, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x3f, .ext = 0, .tuple = .fvm, .mask = true }, // vpcmpw
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x63, .ext = 0, .tuple = .t1, .mask = true, .zero = true }, // vpcompressb
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x8b, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vpcompressd
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x8b, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vpcompressq
    .{ .en = .mr, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x63, .ext = 0, .tuple = .t2, .mask = true, .zero = true }, // vpcompressw
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xc4, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpconflictd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xc4, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpconflictq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 2, .w = 0, .op = 0x50, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbssd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 3, .map = 2, .w = 0, .op = 0x51, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbssds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x50, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbsud
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x51, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbsuds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x50, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbusd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x51, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbusds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 2, .w = 0, .op = 0x50, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbuud
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 2, .w = 0, .op = 0x51, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpbuuds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x52, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwssd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x53, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwssds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0xd2, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwsud
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0xd3, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwsuds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xd2, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwusd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xd3, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwusds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 2, .w = 0, .op = 0xd2, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwuud
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 2, .w = 0, .op = 0xd3, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpdpwuuds
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x8d, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpermb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 6, .pp = 1, .map = 2, .w = 0, .op = 0x36, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x75, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpermi2b
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x76, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermi2d
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x77, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermi2pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x77, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermi2ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x76, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermi2q
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x75, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpermi2w
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x0d, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermilpd
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x05, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermilpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x0c, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermilps
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x04, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermilps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 6, .pp = 1, .map = 2, .w = 1, .op = 0x16, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermpd
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x01, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 6, .pp = 1, .map = 2, .w = 0, .op = 0x16, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 6, .pp = 1, .map = 2, .w = 1, .op = 0x36, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermq
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x00, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x7d, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpermt2b
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x7e, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermt2d
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x7f, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermt2pd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x7f, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpermt2ps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x7e, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpermt2q
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x7d, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpermt2w
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x8d, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpermw
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x62, .ext = 0, .tuple = .t1, .mask = true, .zero = true }, // vpexpandb
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x89, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vpexpandd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x89, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vpexpandq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x62, .ext = 0, .tuple = .t2, .mask = true, .zero = true }, // vpexpandw
    .{ .en = .mri, .ops = .{ .r32, .x, .imm8, .none }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 0, .op = 0x14, .ext = 0, .tuple = .t1 }, // vpextrb
    .{ .en = .mri, .ops = .{ .r32, .x, .imm8, .none }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 0, .op = 0x16, .ext = 0, .tuple = .t4 }, // vpextrd
    .{ .en = .mri, .ops = .{ .r64, .x, .imm8, .none }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 1, .op = 0x16, .ext = 0, .tuple = .t8 }, // vpextrq
    .{ .en = .rmi, .ops = .{ .r32, .x, .imm8, .none }, .lens = 1, .pp = 1, .map = 1, .w = 0, .op = 0xc5, .ext = 0, .tuple = .none }, // vpextrw
    .{ .en = .mri, .ops = .{ .r32, .x, .imm8, .none }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 0, .op = 0x15, .ext = 0, .tuple = .t2 }, // vpextrw
    .{ .en = .rm, .ops = .{ .v, .sv, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x90, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vpgatherdd
    .{ .en = .rm, .ops = .{ .v, .sh, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x90, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vpgatherdq
    .{ .en = .rm, .ops = .{ .h, .sv, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x91, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vpgatherqd
    .{ .en = .rm, .ops = .{ .v, .sv, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x91, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vpgatherqq
    .{ .en = .rvmi, .ops = .{ .x, .x, .r32, .imm8 }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 0, .op = 0x20, .ext = 0, .tuple = .t1 }, // vpinsrb
    .{ .en = .rvmi, .ops = .{ .x, .x, .r32, .imm8 }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 0, .op = 0x22, .ext = 0, .tuple = .t4 }, // vpinsrd
    .{ .en = .rvmi, .ops = .{ .x, .x, .r64, .imm8 }, .mem = true, .lens = 1, .pp = 1, .map = 3, .w = 1, .op = 0x22, .ext = 0, .tuple = .t8 }, // vpinsrq
    .{ .en = .rvmi, .ops = .{ .x, .x, .r32, .imm8 }, .mem = true, .lens = 1, .pp = 1, .map = 1, .w = 0, .op = 0xc4, .ext = 0, .tuple = .t2 }, // vpinsrw
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x44, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vplzcntd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x44, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vplzcntq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xb5, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmadd52huq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xb4, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmadd52luq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x04, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmaddubsw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xf5, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmaddwd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x3c, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmaxsb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x3d, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpmaxsd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x3d, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmaxsq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xee, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmaxsw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xde, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmaxub
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x3f, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpmaxud
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x3f, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmaxuq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x3e, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmaxuw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x38, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpminsb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x39, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpminsd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x39, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpminsq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xea, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpminsw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xda, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpminub
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x3b, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpminud
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x3b, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpminuq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x3a, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpminuw
    .{ .en = .rm, .ops = .{ .k, .v, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x29, .ext = 0, .tuple = .none }, // vpmovb2m
    .{ .en = .rm, .ops = .{ .k, .v, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x39, .ext = 0, .tuple = .none }, // vpmovd2m
    .{ .en = .mr, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x31, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovdb
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x33, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovdw
    .{ .en = .rm, .ops = .{ .v, .k, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x28, .ext = 0, .tuple = .none }, // vpmovm2b
    .{ .en = .rm, .ops = .{ .v, .k, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x38, .ext = 0, .tuple = .none }, // vpmovm2d
    .{ .en = .rm, .ops = .{ .v, .k, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 1, .op = 0x38, .ext = 0, .tuple = .none }, // vpmovm2q
    .{ .en = .rm, .ops = .{ .v, .k, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 1, .op = 0x28, .ext = 0, .tuple = .none }, // vpmovm2w
    .{ .en = .rm, .ops = .{ .k, .v, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 1, .op = 0x39, .ext = 0, .tuple = .none }, // vpmovq2m
    .{ .en = .mr, .ops = .{ .e, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x32, .ext = 0, .tuple = .ovm, .mask = true, .zero = true }, // vpmovqb
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x35, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovqd
    .{ .en = .mr, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x34, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovqw
    .{ .en = .mr, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x21, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovsdb
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x23, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovsdw
    .{ .en = .mr, .ops = .{ .e, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x22, .ext = 0, .tuple = .ovm, .mask = true, .zero = true }, // vpmovsqb
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x25, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovsqd
    .{ .en = .mr, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x24, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovsqw
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x20, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovswb
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x21, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovsxbd
    .{ .en = .rm, .ops = .{ .v, .e, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x22, .ext = 0, .tuple = .ovm, .mask = true, .zero = true }, // vpmovsxbq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x20, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovsxbw
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x25, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovsxdq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x23, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovsxwd
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x24, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovsxwq
    .{ .en = .mr, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x11, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovusdb
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x13, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovusdw
    .{ .en = .mr, .ops = .{ .e, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x12, .ext = 0, .tuple = .ovm, .mask = true, .zero = true }, // vpmovusqb
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x15, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovusqd
    .{ .en = .mr, .ops = .{ .q, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x14, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovusqw
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x10, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovuswb
    .{ .en = .rm, .ops = .{ .k, .v, .none, .none }, .lens = 7, .pp = 2, .map = 2, .w = 1, .op = 0x29, .ext = 0, .tuple = .none }, // vpmovw2m
    .{ .en = .mr, .ops = .{ .h, .v, .none, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x30, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovwb
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x31, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovzxbd
    .{ .en = .rm, .ops = .{ .v, .e, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x32, .ext = 0, .tuple = .ovm, .mask = true, .zero = true }, // vpmovzxbq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x30, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovzxbw
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x35, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovzxdq
    .{ .en = .rm, .ops = .{ .v, .h, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x33, .ext = 0, .tuple = .hvm, .mask = true, .zero = true }, // vpmovzxwd
    .{ .en = .rm, .ops = .{ .v, .q, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x34, .ext = 0, .tuple = .qvm, .mask = true, .zero = true }, // vpmovzxwq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x28, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmuldq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x0b, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmulhrsw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe4, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmulhuw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe5, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmulhw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x40, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpmulld
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x40, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmullq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xd5, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpmullw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x83, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmultishiftqb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xf4, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpmuludq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x54, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpopcntb
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x55, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpopcntd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x55, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpopcntq
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x54, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpopcntw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xeb, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpord
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xeb, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vporq
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x72, .ext = 1, .tuple = .fv4, .mask = true, .zero = true }, // vprold
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x72, .ext = 1, .tuple = .fv8, .mask = true, .zero = true }, // vprolq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x15, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vprolvd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x15, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vprolvq
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x72, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vprord
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x72, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vprorq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x14, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vprorvd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x14, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vprorvq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xf6, .ext = 0, .tuple = .fvm }, // vpsadbw
    .{ .en = .mr, .ops = .{ .sv, .v, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xa0, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vpscatterdd
    .{ .en = .mr, .ops = .{ .sh, .v, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xa0, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vpscatterdq
    .{ .en = .mr, .ops = .{ .sv, .h, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xa1, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vpscatterqd
    .{ .en = .mr, .ops = .{ .sv, .v, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xa1, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vpscatterqq
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x71, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpshldd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x71, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpshldq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x71, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpshldvd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x71, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpshldvq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x70, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpshldvw
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x70, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpshldw
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x73, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpshrdd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x73, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpshrdq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x73, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpshrdvd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x73, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpshrdvq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x72, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpshrdvw
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x72, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpshrdw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x00, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpshufb
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x8f, .ext = 0, .tuple = .fvm, .mask = true }, // vpshufbitqmb
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x70, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpshufd
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 2, .map = 1, .w = 0, .op = 0x70, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpshufhw
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 3, .map = 1, .w = 0, .op = 0x70, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpshuflw
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xf2, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpslld
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x72, .ext = 6, .tuple = .fv4, .mask = true, .zero = true }, // vpslld
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x73, .ext = 7, .tuple = .fvm }, // vpslldq
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xf3, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsllq
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x73, .ext = 6, .tuple = .fv8, .mask = true, .zero = true }, // vpsllq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x47, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpsllvd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x47, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpsllvq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x12, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsllvw
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xf1, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsllw
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x71, .ext = 6, .tuple = .fvm, .mask = true, .zero = true }, // vpsllw
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe2, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsrad
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x72, .ext = 4, .tuple = .fv4, .mask = true, .zero = true }, // vpsrad
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xe2, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsraq
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x72, .ext = 4, .tuple = .fv8, .mask = true, .zero = true }, // vpsraq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x46, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpsravd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x46, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpsravq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x11, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsravw
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe1, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsraw
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x71, .ext = 4, .tuple = .fvm, .mask = true, .zero = true }, // vpsraw
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xd2, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsrld
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x72, .ext = 2, .tuple = .fv4, .mask = true, .zero = true }, // vpsrld
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x73, .ext = 3, .tuple = .fvm }, // vpsrldq
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xd3, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsrlq
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x73, .ext = 2, .tuple = .fv8, .mask = true, .zero = true }, // vpsrlq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x45, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpsrlvd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x45, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpsrlvq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x10, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsrlvw
    .{ .en = .rvm, .ops = .{ .v, .v, .x, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xd1, .ext = 0, .tuple = .m128, .mask = true, .zero = true }, // vpsrlw
    .{ .en = .vmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x71, .ext = 2, .tuple = .fvm, .mask = true, .zero = true }, // vpsrlw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xf8, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsubb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xfa, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpsubd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xfb, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpsubq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe8, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsubsb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xe9, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsubsw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xd8, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsubusb
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xd9, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsubusw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xf9, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpsubw
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x25, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpternlogd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x25, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpternlogq
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x26, .ext = 0, .tuple = .fvm, .mask = true }, // vptestmb
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x27, .ext = 0, .tuple = .fv4, .mask = true }, // vptestmd
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x27, .ext = 0, .tuple = .fv8, .mask = true }, // vptestmq
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x26, .ext = 0, .tuple = .fvm, .mask = true }, // vptestmw
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x26, .ext = 0, .tuple = .fvm, .mask = true }, // vptestnmb
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 0, .op = 0x27, .ext = 0, .tuple = .fv4, .mask = true }, // vptestnmd
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 1, .op = 0x27, .ext = 0, .tuple = .fv8, .mask = true }, // vptestnmq
    .{ .en = .rvm, .ops = .{ .k, .v, .v, .none }, .mem = true, .lens = 7, .pp = 2, .map = 2, .w = 1, .op = 0x26, .ext = 0, .tuple = .fvm, .mask = true }, // vptestnmw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x68, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpunpckhbw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x6a, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpunpckhdq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x6d, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpunpckhqdq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x69, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpunpckhwd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x60, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpunpcklbw
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x62, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpunpckldq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x6c, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpunpcklqdq
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0x61, .ext = 0, .tuple = .fvm, .mask = true, .zero = true }, // vpunpcklwd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 0, .op = 0xef, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vpxord
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xef, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vpxorq
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x50, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vrangepd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x50, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vrangeps
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 1, .op = 0x51, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vrangesd
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 0, .op = 0x51, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vrangess
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x4c, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vrcp14pd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x4c, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vrcp14ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x4d, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vrcp14sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x4d, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vrcp14ss
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xca, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vrcp28pd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xca, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vrcp28ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xcb, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vrcp28sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xcb, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vrcp28ss
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x4c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vrcpbf16
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x4c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vrcpph
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x4d, .ext = 0, .tuple = .t2, .mask = true, .zero = true }, // vrcpsh
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 3, .map = 3, .w = 0, .op = 0x56, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vreducebf16
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x56, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vreducepd
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 0, .map = 3, .w = 0, .op = 0x56, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vreduceph
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x56, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vreduceps
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 1, .op = 0x57, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vreducesd
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 0, .map = 3, .w = 0, .op = 0x57, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vreducesh
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 0, .op = 0x57, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vreducess
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 3, .map = 3, .w = 0, .op = 0x08, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vrndscalebf16
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 1, .op = 0x09, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vrndscalepd
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 0, .map = 3, .w = 0, .op = 0x08, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .sae = true }, // vrndscaleph
    .{ .en = .rmi, .ops = .{ .v, .v, .imm8, .none }, .mem = true, .lens = 7, .pp = 1, .map = 3, .w = 0, .op = 0x08, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vrndscaleps
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 1, .op = 0x0b, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vrndscalesd
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 0, .map = 3, .w = 0, .op = 0x0a, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .sae = true }, // vrndscalesh
    .{ .en = .rvmi, .ops = .{ .x, .x, .x, .imm8 }, .mem = true, .lens = 8, .pp = 1, .map = 3, .w = 0, .op = 0x0a, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vrndscaless
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x4e, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vrsqrt14pd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x4e, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vrsqrt14ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x4f, .ext = 0, .tuple = .t8, .mask = true, .zero = true }, // vrsqrt14sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x4f, .ext = 0, .tuple = .t4, .mask = true, .zero = true }, // vrsqrt14ss
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xcc, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .sae = true }, // vrsqrt28pd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xcc, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .sae = true }, // vrsqrt28ps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0xcd, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .sae = true }, // vrsqrt28sd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0xcd, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .sae = true }, // vrsqrt28ss
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x4e, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vrsqrtbf16
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x4e, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vrsqrtph
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x4f, .ext = 0, .tuple = .t2, .mask = true, .zero = true }, // vrsqrtsh
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 6, .w = 0, .op = 0x2c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vscalefbf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0x2c, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vscalefpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 6, .w = 0, .op = 0x2c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vscalefph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0x2c, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vscalefps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 1, .op = 0x2d, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vscalefsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 6, .w = 0, .op = 0x2d, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vscalefsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 1, .map = 2, .w = 0, .op = 0x2d, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vscalefss
    .{ .en = .mr, .ops = .{ .sh, .v, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xa2, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vscatterdpd
    .{ .en = .mr, .ops = .{ .sv, .v, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xa2, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vscatterdps
    .{ .en = .m, .ops = .{ .sh, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc6, .ext = 5, .tuple = .t8, .mask = true, .needs = true }, // vscatterpf0dpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc6, .ext = 5, .tuple = .t4, .mask = true, .needs = true }, // vscatterpf0dps
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc7, .ext = 5, .tuple = .t8, .mask = true, .needs = true }, // vscatterpf0qpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc7, .ext = 5, .tuple = .t4, .mask = true, .needs = true }, // vscatterpf0qps
    .{ .en = .m, .ops = .{ .sh, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc6, .ext = 6, .tuple = .t8, .mask = true, .needs = true }, // vscatterpf1dpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc6, .ext = 6, .tuple = .t4, .mask = true, .needs = true }, // vscatterpf1dps
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 1, .op = 0xc7, .ext = 6, .tuple = .t8, .mask = true, .needs = true }, // vscatterpf1qpd
    .{ .en = .m, .ops = .{ .sv, .none, .none, .none }, .lens = 4, .pp = 1, .map = 2, .w = 0, .op = 0xc7, .ext = 6, .tuple = .t4, .mask = true, .needs = true }, // vscatterpf1qps
    .{ .en = .mr, .ops = .{ .sv, .v, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 1, .op = 0xa3, .ext = 0, .tuple = .t8, .mask = true, .needs = true }, // vscatterqpd
    .{ .en = .mr, .ops = .{ .sv, .h, .none, .none }, .lens = 7, .pp = 1, .map = 2, .w = 0, .op = 0xa3, .ext = 0, .tuple = .t4, .mask = true, .needs = true }, // vscatterqps
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 0, .op = 0x23, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vshuff32x4
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x23, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vshuff64x2
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 0, .op = 0x43, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vshufi32x4
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 6, .pp = 1, .map = 3, .w = 1, .op = 0x43, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vshufi64x2
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0xc6, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vshufpd
    .{ .en = .rvmi, .ops = .{ .v, .v, .v, .imm8 }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0xc6, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vshufps
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x51, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vsqrtbf16
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x51, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vsqrtpd
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x51, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vsqrtph
    .{ .en = .rm, .ops = .{ .v, .v, .none, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x51, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vsqrtps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x51, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vsqrtsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x51, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vsqrtsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x51, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vsqrtss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 5, .w = 0, .op = 0x5c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true }, // vsubbf16
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x5c, .ext = 0, .tuple = .fv8, .mask = true, .zero = true, .round = true }, // vsubpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 5, .w = 0, .op = 0x5c, .ext = 0, .tuple = .fv2, .mask = true, .zero = true, .round = true }, // vsubph
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x5c, .ext = 0, .tuple = .fv4, .mask = true, .zero = true, .round = true }, // vsubps
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x5c, .ext = 0, .tuple = .t8, .mask = true, .zero = true, .round = true }, // vsubsd
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x5c, .ext = 0, .tuple = .t2, .mask = true, .zero = true, .round = true }, // vsubsh
    .{ .en = .rvm, .ops = .{ .x, .x, .x, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x5c, .ext = 0, .tuple = .t4, .mask = true, .zero = true, .round = true }, // vsubss
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 1, .map = 1, .w = 1, .op = 0x2e, .ext = 0, .tuple = .t8, .sae = true }, // vucomisd
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 0, .map = 5, .w = 0, .op = 0x2e, .ext = 0, .tuple = .t2, .sae = true }, // vucomish
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 0, .map = 1, .w = 0, .op = 0x2e, .ext = 0, .tuple = .t4, .sae = true }, // vucomiss
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 3, .map = 1, .w = 1, .op = 0x2e, .ext = 0, .tuple = .t8, .sae = true }, // vucomxsd
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 5, .w = 0, .op = 0x2e, .ext = 0, .tuple = .t2, .sae = true }, // vucomxsh
    .{ .en = .rm, .ops = .{ .x, .x, .none, .none }, .mem = true, .lens = 8, .pp = 2, .map = 1, .w = 0, .op = 0x2e, .ext = 0, .tuple = .t4, .sae = true }, // vucomxss
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x15, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vunpckhpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x15, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vunpckhps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x14, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vunpcklpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x14, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vunpcklps
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 1, .map = 1, .w = 1, .op = 0x57, .ext = 0, .tuple = .fv8, .mask = true, .zero = true }, // vxorpd
    .{ .en = .rvm, .ops = .{ .v, .v, .v, .none }, .mem = true, .lens = 7, .pp = 0, .map = 1, .w = 0, .op = 0x57, .ext = 0, .tuple = .fv4, .mask = true, .zero = true }, // vxorps
};
