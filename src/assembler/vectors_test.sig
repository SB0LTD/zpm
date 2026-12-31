//! Known encodings of vector instructions, from the files vectors_*.sig: one a line, the bytes of the
//! code in hexadecimal and the text.

const std = @import("std");
const types = @import("types.sig");
const entry = @import("assembler.sig");
const testing = std.testing;
const Target = types.Target;

const Room = struct {
    var mem: [1 << 20]u8 align(16) = undefined;
};

/// `before` stands in front of each line. All that is wrong is shown, up to 40 lines.
pub fn check(list: []const u8, target: Target, before: []const u8) !void {
    var wrong: usize = 0;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        const gap = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        count += 1;
        var buf: [32]u8 = undefined;
        const want = try std.fmt.hexToBytes(&buf, line[0..gap]);
        var text: [256]u8 = undefined;
        const source = try std.fmt.bufPrint(&text, "{s}{s}\n", .{ before, line[gap + 1 ..] });
        var diag: types.Diag = .{};
        if (entry.assemble(source, .{ .target = target }, &Room.mem, &diag)) |out| {
            if (std.mem.eql(u8, want, out.sections[0].bytes)) continue;
            wrong += 1;
            if (wrong <= 40) std.debug.print("{s}: {x}\n", .{ line, out.sections[0].bytes });
        } else |_| {
            wrong += 1;
            if (wrong <= 40) std.debug.print("{s}: {s}\n", .{ line, diag.message() });
        }
    }
    if (wrong != 0) {
        std.debug.print("{t}: {d} of {d} wrong\n", .{ target.arch, wrong, count });
        return error.TestUnexpectedResult;
    }
}
pub fn refused(source: []const u8, target: Target) !void {
    var diag: types.Diag = .{};
    if (entry.assemble(source, .{ .target = target }, &Room.mem, &diag)) |_| {
        std.debug.print("not refused: {s}\n", .{source});
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expect(err != error.NoSpace);
        try testing.expect(diag.message().len > 0);
    }
}

test "AVX-512, AMX, XOP and the other vector instructions of x86" {
    const elf: Target = .{ .arch = .x86_64, .format = .elf };
    const known = @import("vectors_x86.sig");
    try check(known.att, elf, "");
    try check(known.intel, elf, ".intel_syntax noprefix; ");
    for ([_][]const u8{
        // Two lengths, no mask that is needed, zeroing of memory, a mask at the wrong place.
        "vaddps %zmm1, %ymm2, %zmm3",                "vpgatherdd (%rax,%zmm1,4), %zmm2", "vmovdqu32 %zmm1, (%rax){%k1}{z}",
        "vaddps %zmm1{%k1}, %zmm2, %zmm3",           "vaddps %zmm1, %zmm2, %zmm3{%k0}",  "vaddps %zmm1, %zmm2, %zmm3{z}",
        // The number of copies, roundings with memory, with ymm and where there are none.
        "vaddps (%rax){1to8}, %zmm2, %zmm3",         "vaddps (%rax){1to3}, %zmm2, %zmm3", "vaddps {rn-sae}, (%rax), %zmm2, %zmm3",
        "vaddps {rn-sae}, %ymm1, %ymm2, %ymm3",      "vandps {rn-sae}, %zmm1, %zmm2, %zmm3", "vaddps {sae}, %zmm1, %zmm2, %zmm3",
        // A size that is not said, VEX with what it lacks, the instruction pointer of tiles.
        "vfpclassps $1, (%rax), %k1",                "{vex} vaddps %zmm1, %zmm2, %zmm3", "tileloadd 8(%rip), %tmm1",
        "{evex} addps %xmm1, %xmm2",                 "tdpbssd %tmm1, %tmm1, %tmm2",      "addps %xmm16, %xmm1",
        "vaddps (%rax,%zmm1), %zmm2, %zmm3",         "vaddps %zmm32, %zmm1, %zmm2",      "{evex2} vaddps %xmm1, %xmm2, %xmm3",
    }) |x| try refused(x, elf);
}

test "RISC-V: vectors, bit manipulation, codes, compressed instructions, .insn" {
    const rv64: Target = .{ .arch = .riscv64, .format = .elf };
    const rv32: Target = .{ .arch = .riscv32, .format = .elf };
    const known = @import("vectors_riscv.sig");
    try check(known.rv64, rv64, "");
    try check(known.jumps, rv64, "");
    try check(known.rv32, rv32, "");
    for ([_][]const u8{
        "vadd.vi v1, v2, 16",       "vadd.vv v0, v2, v3, v0.t", "vadd.vv v1, v2, v3, v1.t", "vmv8r.v v8, v4",      "vl2re8.v v1, (a0)",
        "vsetvli a0, a1, e128, m1", "vle8.v v1, 4(a0)",         "vmsge.vx v0, v1, a0, v0.t", "vmsltu.vi v1, v2, 0", "fli.d fa0, 0.3",
        "prefetch.r 4(a0)",         "aes32dsi a0, a1, a2, 1",   "ror a0, a1, 64",            "sspush a0",           "c.addi a0, 0",
        "c.lw a0, 2(a1)",           "c.lw t0, 0(a1)",           "c.addi zero, 1",            "cm.push {ra, s0-s10}, -112", "cm.push {ra}, -80",
        "cm.jalt 3",                "cm.mvsa01 s0, s0",         ".insn 2, 0x13",             "csrr a0, cycleh",     "amocas.q a1, a2, (a0)",
    }) |x| try refused(x, rv64);
    for ([_][]const u8{ "add.uw a0, a1, a2", "vluxei64.v v8, (a0), v4", "amocas.d a1, a2, (a0)" }) |x| try refused(x, rv32);
}

test "z/Architecture: vectors, decimal floating point and the rest of the table" {
    const elf: Target = .{ .arch = .s390x, .format = .elf };
    try check(@import("vectors_s390x.sig").known, elf, "");
    for ([_][]const u8{
        "vl %v32, 0(%r2)",      "vl %r1, 0(%r2)",         "vl %v1, 4096(%r2)",    "vgef %v1, 0(%r2), 1", "vab %v1, %v2",          "vab %v1, %v2, %v3, 1",
        "va %v1, %v2, %v3",     "vgbm %v1, 65536",        "vleib %v1, 40000, 1",  "vpdi %v1, %v2, %v3, 16", "vlvgg %v1, %v2, 0(%r3)", "mvck 1(%r2), 2(%r3), %r4",
        "srp 0(17,%r1), 0, 1",  ".insn vrz,0,%v1",        "cgrjo %r1, %r2, 0",
    }) |x| try refused(x, elf);
}

test "LoongArch: LSX, LASX and the rest of the table" {
    const elf: Target = .{ .arch = .loongarch64, .format = .elf };
    try check(@import("vectors_loongarch.sig").known, elf, "");
    for ([_][]const u8{
        "vadd.b $xr1, $vr2, $vr3",   "xvadd.b $vr1, $xr2, $xr3",   "vadd.b $vr1, $vr2",        "vadd.b $vr1, $vr2, $vr32",  "vseqi.b $vr1, $vr2, 16",
        "vslli.b $vr1, $vr2, 8",     "vldrepl.d $vr1, $r2, 12",    "vldrepl.d $vr1, $r2, 2048", "vstelm.w $vr1, $r2, 2, 0", "vstelm.d $vr1, $r2, 0, 2",
        "vld $vr1, $r2, 2048",       "vldi $vr1, 4096",            "vld $f1, $r2, 0",          "vadd.x $vr1, $vr2, $vr3",   "x86adc.b $r1, $r2",
    }) |x| try refused(x, elf);
}

test "ARM64: SVE, SVE2, SME and the rest of the table" {
    const elf: Target = .{ .arch = .aarch64, .format = .elf };
    try check(@import("vectors_arm64_sve.sig").known, elf, "");
    for ([_][]const u8{
        "add z0.b, p8/m, z0.b, z1.b",      "add z0.b, p0/m, z1.b, z1.b",       "add z0.b, z1.b, z2.h",           "add z0.b, z0.b, #256",          "mul z0.d, z1.d, z16.d[0]",
        "ld1b {z0.b}, p0/z, [x0, xzr]",    "ld1b {z0.b}, p0/z, [x0, #8, mul vl]", "ld1h {z0.h}, p0/z, [x0, x1]",   "ld2b {z0.b, z2.b}, p0/z, [x0]", "and z0.b, z0.b, #5",
        "lsr z0.b, z0.b, #9",              "dup z0.d, w1",                     "whilelt p0.b, w1, x2",           "sdiv z0.b, p0/m, z0.b, z1.b",   "cpyfp [x0]!, [x0]!, x1!",
        "mova za0h.s[w11, 0], p0/m, z0.s", "ldr za[w12, 1], [x0, #2, mul vl]", "add za.s[w8, 0, vgx2], {z0.s-z1.s}", "rcwcasp x1, x2, x4, x5, [x6]", "cbgt w0, #64, #8",
    }) |x| try refused(x, elf);
    try check(
        \\1f2003d542000174e1ffff54 nop; 1: cbgt w2, w1, 2f; b.ne 1b; 2:
    , elf, "");
}

test "PowerPC: AltiVec, VSX, the matrix unit, decimal numbers, prefixes" {
    const elf: Target = .{ .arch = .powerpc64, .format = .elf };
    const little: Target = .{ .arch = .powerpc64le, .format = .elf };
    try check(@import("vectors_powerpc.sig").known, elf, "");
    try check(
        \\00000004000064e4 pld 3, 0(4), 0
        \\0000000608006438 pla 3, 8(4)
        \\0000100605006038 paddi 3, 0, 5, 1
    , little, "");
    for ([_][]const u8{
        "vaddfp 1, 2",         "vaddfp 1, 2, 32",       "xvadddp 1, 2, 64",      "lxv 1, 8(3)",         "lxvp 33, 0(3)",     "paddi 3, 4, 5, 1",
        "pld 3, 5(4), 1",      "xxspltiw 1",            "dadd 1, 2",             "daddq 1, 2, 4",       "vspltb 1, 2, 16",   "hashst 3, 8(1)",
        "vaddfp. 1, 2, 3",     "xvi8ger4 8, 1, 2",      "pld 3, x",
    }) |x| try refused(x, elf);
    // At 60 it would lie over a boundary of 64 bytes: an instruction that does nothing comes first.
    var diag: types.Diag = .{};
    const out = try entry.assemble(".skip 60; pld 3, there@pcrel(0), 1; pld 4, there@got@pcrel(0), 1", .{ .target = little }, &Room.mem, &diag);
    const b = out.sections[0].bytes;
    try testing.expectEqual(80, b.len);
    try testing.expectEqual(0x6000_0000, std.mem.readInt(u32, b[60..64], .little));
    try testing.expectEqual(0x0410_0000, std.mem.readInt(u32, b[64..68], .little));
    try testing.expectEqual(2, out.relocs.len);
    try testing.expectEqual(132, out.relocs[0].kind);
    try testing.expectEqual(64, out.relocs[0].offset);
    try testing.expectEqual(133, out.relocs[1].kind);
}

test "MIPS: MSA, DSP, release 6 and the rest of the table" {
    const big: Target = .{ .arch = .mips64, .format = .elf };
    const small: Target = .{ .arch = .mips, .format = .elf };
    const lists = @import("vectors_mips.sig");
    try check(lists.known, big, ".set noreorder; .set noat; ");
    try check(lists.octeon, big, ".set noreorder; .set noat; ");
    try check(lists.release6, big, ".set mips64r6; .set noreorder; .set noat; ");
    try check(
        \\20650002 beqc $5, $3, 8
        \\f89fffff 1: bnezc $4, 1b
        \\ec880000 1: lwpc $4, 1b
        \\5c85ffff 1: bltc $4, $5, 1b
    , big, ".set mips64r6; ");
    for ([_][]const u8{
        "addv.b $w1, $w2",       "addv.b $w1, $w2, $w32", "splati.d $w1, $w2[2]", "ld.w $w1, 2($4)",   "ld.b $w1, 512($4)",  "insert.d $w1[0], $4",
        "mult $ac4, $4, $5",     "seleqz.s $f1, $f2, $f3", "shll.qb $4, $5, 8",   "insve.b $w1[1], $w2[1]", "dextm $4, $5, 1, 40", "lbe $4, 256($5)",
        "copy_s.b $4, $w1[$2]",
    }) |x| try refused(x, small);
    for ([_][]const u8{ "beqzalc $0, 8", "bgec $4, $4, 8", "crc32b $4, $5, $6", "recip.s $f1, $f2", "beqzc $0, 8", "ldpc $4, 4" }) |x| {
        var text: [64]u8 = undefined;
        try refused(try std.fmt.bufPrint(&text, ".set mips64r6; {s}", .{x}), big);
    }
}

test "32-bit ARM: MVE, ARMv8.1-M and what came after the first ARMv8" {
    const t32: Target = .{ .arch = .thumb, .format = .elf };
    const a32: Target = .{ .arch = .arm, .format = .elf };
    const known = @import("vectors_arm.sig");
    try check(known.thumb, t32, "");
    try check(known.a32, a32, "");
    try check(
        \\00bf0ff003c8 1: nop; le lr, 1b
        \\41f001c800bf00bf wls lr, r1, 1f; nop; 1: nop
        \\71fe4d0f22ef4408 vpst; vaddt.i32 q0, q1, q2
        \\71fe4d4f22ef440822ef440822ef4408 vpstee; vaddt.i32 q0, q1, q2; vadde.i32 q0, q1, q2; vadde.i32 q0, q1, q2
        \\71ee829f31fe830e31fe831e vpte.f32 lt, q0, q1; vmovnbt.i16 q0, q1; vmovnte.i16 q0, q1
        \\01fecf5f22ef520103fe051fb0ec011e vpttt.s8 lt, q0, zr; vmovt q0, q1; vcmpt.s8 gt, q1, q2; vldrbt.u8 q0, [r0], #1
        \\71fe4d0f80ef5100 vpst; vmovt.i32 q0, #1
        \\91ed001e vldrb.u8 q0, [r1]
        \\08bfb2ee600a it eq; vcvtbeq.f32.f16 s0, s1
        \\9fe80f90 clrm {r0-r3, r12, apsr}
    , t32, "");
    try check("600ab20e vcvtbeq.f32.f16 s0, s1", a32, "");
    for ([_][]const u8{
        "vpst; vadd.i32 q0, q1, q2", "vaddt.i32 q0, q1, q2",   "vmullb.s32 q0, q0, q1", "vldrw.u32 q0, [r0, #2]", "vldrb.u16 q0, [r8]",
        "lsll r1, r2, #3",           "lsll r0, r1, #33",       "vcmp.s8 hi, q0, q1",    "vidup.u8 q0, r1, #1",    "vidup.u8 q0, r0, #3",
        "vld20.8 {q0, q2}, [r1]",    "csel r0, r1, r2, al",    "vmaxv.s8 r0, r1",       "vmov r0, r1, q0[2], q1[0]", "1: nop; wls lr, r1, 1b",
    }) |x| try refused(x, t32);
}
