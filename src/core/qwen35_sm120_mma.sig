//! The native SM120 integer tensor-core fragment ABI used by quantized LLM prefill.
//! Each lane loads A's four 32-bit fragments and B's two 32-bit fragments.
//! The four signed results are stored in the lane's fragment order.
const std = @import("std");
const nvidia = @import("nvidia");
const gpu = @import("gpu");

pub const fragment_source =
    \\.params 24
    \\S2R R0, SR_TID.X
    \\LDCU.64 UR4, c[0x0][0x358]
    \\LDC.64 R2, c[0x0][0x380]
    \\LDC.64 R4, c[0x0][0x388]
    \\LDC.64 R6, c[0x0][0x390]
    \\IMAD.WIDE.U32 R2, R0, 0x10, R2
    \\IMAD.WIDE.U32 R4, R0, 0x8, R4
    \\IMAD.WIDE.U32 R6, R0, 0x10, R6
    \\LDG.E.128 R8, desc[UR4][R2.64]
    \\LDG.E.64 R12, desc[UR4][R4.64]
    \\MOV R16, RZ
    \\MOV R17, RZ
    \\MOV R18, RZ
    \\MOV R19, RZ
    \\IMMA.16832.S8.S8 R20, R8.ROW, R12.COL, R16
    \\STG.E.128 desc[UR4][R6.64], R20
    \\EXIT
;

pub fn fragmentBinary(words: []u64, work: *nvidia.sm120_asm.Work) !gpu.Binary {
    const assembled = try nvidia.sm120_asm.assemble(fragment_source, words, work);
    return .{
        .target = .sm_120,
        .code = std.mem.sliceAsBytes(assembled.code),
        .regs = assembled.registers,
        .shared_bytes = 0,
        .group = .{ 32, 1, 1 },
        .bindings = 3,
        .param_words = 0,
        .writes = 1 << 2,
    };
}

pub const A = [16][32]i8;
pub const B = [8][32]i8;
pub const AFragments = [32][4][4]i8;
pub const BFragments = [32][2][4]i8;
pub const Results = [32][4]i32;

pub fn fragments(a: *const A, b: *const B, af: *AFragments, bf: *BFragments) void {
    for (0..32) |lane| {
        const row = lane / 4;
        const col = (lane % 4) * 4;
        @memcpy(&af[lane][0], a[row][col..][0..4]);
        @memcpy(&af[lane][1], a[row + 8][col..][0..4]);
        @memcpy(&af[lane][2], a[row][col + 16 ..][0..4]);
        @memcpy(&af[lane][3], a[row + 8][col + 16 ..][0..4]);
        @memcpy(&bf[lane][0], b[row][col..][0..4]);
        @memcpy(&bf[lane][1], b[row][col + 16 ..][0..4]);
    }
}

pub fn reference(a: *const A, b: *const B, out: *Results) void {
    for (0..32) |lane| {
        const row = lane / 4;
        const col = (lane % 4) * 2;
        for (0..4) |fragment| {
            var sum: i32 = 0;
            const ar = row + (fragment / 2) * 8;
            const br = col + fragment % 2;
            for (a[ar], b[br]) |x, y| sum += @as(i32, x) * @as(i32, y);
            out[lane][fragment] = sum;
        }
    }
}

pub const projection_rows = 64;
pub const projection_tokens = 8;

// A warp computes a 16-row by 8-token tile. The Q4_K affine terms and
// the signed Q8_K sums remain integer until the end of each 256-value block.
const projection_prologue =
    \\.params 48
    \\S2R R0, SR_TID.X
    \\S2R R1, SR_CTAID.X
    \\LDCU.64 UR4, c[0x0][0x358]
    \\LDC.64 R2, c[0x0][0x380]
    \\LDC.64 R6, c[0x0][0x388]
    \\LDC.64 R14, c[0x0][0x390]
    \\LDC.64 R52, c[0x0][0x398]
    \\LDC.64 R56, c[0x0][0x3a0]
    \\LDC R44, c[0x0][0x3a8]
    \\LDC R43, c[0x0][0x3ac]
    \\LOP3.LUT R45, R0, 0x3, RZ, 0xc0, !PT
    \\LOP3.LUT R46, R0, 0x1f, RZ, 0xc0, !PT
    \\SHF.R.U32.HI R46, RZ, 0x2, R46
    \\SHF.R.U32.HI R40, RZ, 0x5, R0
    \\IMAD R40, R40, 0x10, R46
    \\IMAD R40, R1, 0x40, R40
    \\ISETP.GE.U32.AND P0, PT, R40, R44, PT
    \\@P0 EXIT
    \\IADD R41, R40, 0x8
    \\IMAD R42, R43, 0x90, RZ
    \\IMAD.WIDE.U32 R4, R41, R42, R2
    \\IMAD.WIDE.U32 R2, R40, R42, R2
    \\IMAD R47, R45, 0x4, RZ
    \\IMAD R48, R43, 0x100, RZ
    \\IMAD R48, R46, R48, R47
    \\IMAD.WIDE.U32 R6, R48, 0x1, R6
    \\IMAD R49, R45, 0x2, RZ
    \\IADD R50, R49, 0x1
    \\IMAD R48, R43, 0x4, RZ
    \\IMAD.WIDE.U32 R28, R50, R48, R14
    \\IMAD.WIDE.U32 R14, R49, R48, R14
    \\IMAD R48, R43, 0x20, RZ
    \\IMAD.WIDE.U32 R54, R50, R48, R52
    \\IMAD.WIDE.U32 R52, R49, R48, R52
    \\IMAD R48, R50, R44, R40
    \\IMAD.WIDE.U32 R58, R48, 0x4, R56
    \\IMAD R48, R49, R44, R40
    \\IMAD.WIDE.U32 R56, R48, 0x4, R56
    \\MOV R16, RZ
    \\MOV R17, RZ
    \\MOV R18, RZ
    \\MOV R19, RZ
    \\MOV R24, RZ
    \\MOV R25, RZ
    \\MOV R26, RZ
    \\MOV R27, RZ
    \\MOV R51, RZ
    \\MOV R90, 0x1
    \\projection_loop:
    \\
;

const q4_block =
    \\LDG.E.128.CONSTANT R60, desc[UR4][R2.64]
    \\LDG.E.128.CONSTANT R64, desc[UR4][R4.64]
    \\IMAD.WIDE.U32 R84, R47, 0x1, R2
    \\IMAD.WIDE.U32 R86, R47, 0x1, R4
    \\MOV R76, RZ
    \\MOV R77, RZ
    \\MOV R78, RZ
    \\MOV R79, RZ
    \\MOV R80, RZ
    \\MOV R81, RZ
    \\MOV R82, RZ
    \\MOV R83, RZ
    \\
;

fn q4ScaleWords(comptime header: usize, comptime first: usize) []const u8 {
    return std.fmt.comptimePrint(
        "LOP3.LUT R{d}, R{d}, 0x3f3f3f3f, RZ, 0xc0, !PT\n" ++
            "SHF.R.U32.HI R{d}, RZ, 0x2, R{d}\n" ++
            "LOP3.LUT R{d}, R{d}, 0x30303030, RZ, 0xc0, !PT\n" ++
            "LOP3.LUT R{d}, R{d}, 0xf0f0f0f, R{d}, 0xea, !PT\n" ++
            "LOP3.LUT R{d}, R{d}, 0x3f3f3f3f, RZ, 0xc0, !PT\n" ++
            "SHF.R.U32.HI R74, RZ, 0x4, R{d}\n" ++
            "SHF.R.U32.HI R{d}, RZ, 0x2, R{d}\n" ++
            "LOP3.LUT R{d}, R{d}, 0x30303030, RZ, 0xc0, !PT\n" ++
            "LOP3.LUT R{d}, R74, 0xf0f0f0f, R{d}, 0xea, !PT\n",
        .{ first, header + 1, first + 1, header + 1, first + 1, first + 1, first + 1, header + 3, first + 1, first + 2, header + 2, header + 3, first + 3, header + 2, first + 3, first + 3, first + 3, first + 3 },
    );
}

fn q4Group(comptime group: usize) []const u8 {
    const high = group % 2 != 0;
    const scales = if (group < 4) 92 else 93;
    const selector = 0x4440 + group % 4;
    return (if (high)
        \\SHF.R.U32.HI R8, RZ, 0x4, R100
        \\SHF.R.U32.HI R9, RZ, 0x4, R101
        \\SHF.R.U32.HI R10, RZ, 0x4, R102
        \\SHF.R.U32.HI R11, RZ, 0x4, R103
        \\
    else
        "") ++ std.fmt.comptimePrint(
        "LOP3.LUT R8, R{d}, 0xf0f0f0f, RZ, 0xc0, !PT\n" ++
            "LOP3.LUT R9, R{d}, 0xf0f0f0f, RZ, 0xc0, !PT\n" ++
            "LOP3.LUT R10, R{d}, 0xf0f0f0f, RZ, 0xc0, !PT\n" ++
            "LOP3.LUT R11, R{d}, 0xf0f0f0f, RZ, 0xc0, !PT\n" ++
            "LDG.E R12, desc[UR4][R6.64+0x{x}]\n" ++
            "LDG.E R13, desc[UR4][R6.64+0x{x}]\n" ++
            "LDG.E R72, desc[UR4][R52.64+0x{x}]\n" ++
            "LDG.E R73, desc[UR4][R54.64+0x{x}]\n" ++
            "PRMT R68, R{d}, 0x{x}, RZ\n" ++
            "PRMT R69, R{d}, 0x{x}, RZ\n" ++
            "PRMT R70, R{d}, 0x{x}, RZ\n" ++
            "PRMT R71, R{d}, 0x{x}, RZ\n",
        .{ if (high) 8 else 100, if (high) 9 else 101, if (high) 10 else 102, if (high) 11 else 103, group * 32, group * 32 + 16, group * 4, group * 4, scales, selector, scales + 2, selector, scales + 4, selector, scales + 6, selector },
    ) ++
        \\IMMA.16832.S8.S8 R20, R8.ROW, R12.COL, R16
        \\IMAD R72, R72, 0x10000, R72
        \\IMAD R73, R73, 0x10000, R73
        \\SHF.R.S32.HI R72, RZ, 0x10, R72
        \\SHF.R.S32.HI R73, RZ, 0x10, R73
        \\IMAD R76, R20, R68, R76
        \\IMAD R77, R21, R68, R77
        \\IMAD R78, R22, R70, R78
        \\IMAD R79, R23, R70, R79
        \\IMAD R80, R72, R69, R80
        \\IMAD R81, R73, R69, R81
        \\IMAD R82, R72, R71, R82
        \\IMAD R83, R73, R71, R83
        \\
    ;
}

fn q4PairLoads(comptime pair: usize, comptime tiled: bool) []const u8 {
    const stride: usize = if (tiled) 16 else 1;
    const offset = (16 + pair * 32) * stride;
    return std.fmt.comptimePrint(
        "LDG.E.CONSTANT R100, desc[UR4][R84.64+0x{x}]\n" ++
            "LDG.E.CONSTANT R101, desc[UR4][R86.64+0x{x}]\n" ++
            "LDG.E.CONSTANT R102, desc[UR4][R84.64+0x{x}]\n" ++
            "LDG.E.CONSTANT R103, desc[UR4][R86.64+0x{x}]\n",
        .{ offset, offset, offset + 16 * stride, offset + 16 * stride },
    );
}
fn q4Pair(comptime pair: usize, comptime tiled: bool) []const u8 {
    return q4PairLoads(pair, tiled) ++ q4Group(pair * 2) ++ q4Group(pair * 2 + 1);
}

fn q4Accumulate(comptime fragment: usize) []const u8 {
    const scale = 68 + (fragment / 2) * 2;
    const minimum = scale + 1;
    const activation = 72 + fragment % 2;
    const acc = 24 + fragment;
    return std.fmt.comptimePrint(
        "I2FP.F32.S32 R74, R{d}\n" ++
            "I2FP.F32.S32 R75, R{d}\n" ++
            "FMUL R74, R74, R{d}\n" ++
            "FMUL R75, R75, R{d}\n" ++
            "FADD R74, R74, -R75\n" ++
            "FFMA R{d}, R74, R{d}, R{d}\n",
        .{ 76 + fragment, 80 + fragment, scale, minimum, acc, activation, acc },
    );
}

const q4_epilogue =
    \\LDG.E R72, desc[UR4][R14.64]
    \\LDG.E R73, desc[UR4][R28.64]
    \\HADD2.F32 R68, -RZ, R60.H0_H0
    \\HADD2.F32 R69, -RZ, R60.H1_H1
    \\HADD2.F32 R70, -RZ, R64.H0_H0
    \\HADD2.F32 R71, -RZ, R64.H1_H1
    \\
++ q4Accumulate(0) ++ q4Accumulate(1) ++ q4Accumulate(2) ++ q4Accumulate(3);

const projection_advance =
    \\IMAD.WIDE.U32 R2, R90, 0x90, R2
    \\IMAD.WIDE.U32 R4, R90, 0x90, R4
    \\IMAD.WIDE.U32 R6, R90, 0x100, R6
    \\IMAD.WIDE.U32 R14, R90, 0x4, R14
    \\IMAD.WIDE.U32 R28, R90, 0x4, R28
    \\IMAD.WIDE.U32 R52, R90, 0x20, R52
    \\IMAD.WIDE.U32 R54, R90, 0x20, R54
    \\IADD R51, R51, 0x1
    \\ISETP.LT.U32.AND P0, PT, R51, R43, PT
    \\@P0 BRA `(projection_loop)
    \\STG.E desc[UR4][R56.64], R24
    \\STG.E desc[UR4][R58.64], R25
    \\STG.E desc[UR4][R56.64+0x20], R26
    \\STG.E desc[UR4][R58.64+0x20], R27
    \\EXIT
;

pub const q4_source = projection_prologue ++ q4_block ++ q4ScaleWords(60, 92) ++ q4ScaleWords(64, 96) ++ q4Pair(0, false) ++ q4Pair(1, false) ++ q4Pair(2, false) ++ q4Pair(3, false) ++ q4_epilogue ++ projection_advance;

// Adjacent CTAs process eight-token panels of the same weight tile to reuse L2.
// Clamp activation reads in the final tile and predicate its output writes.
fn replaceText(comptime src: []const u8, comptime from: []const u8, comptime to: []const u8) []const u8 {
    @setEvalBranchQuota(100000);
    const count = std.mem.count(u8, src, from);
    var result: [src.len - count * from.len + count * to.len]u8 = undefined;
    _ = std.mem.replace(u8, src, from, to, &result);
    const stored = result;
    return &stored;
}

fn panelsSource(comptime src: []const u8) []const u8 {
    @setEvalBranchQuota(8_000_000);
    const params = replaceText(src, ".params 48", ".params 52");
    const row_grid = replaceText(params, "S2R R1, SR_CTAID.X", "S2R R1, SR_CTAID.Y");
    const input = replaceText(row_grid, "IMAD R47, R45, 0x4, RZ", "IMAD R47, R45, 0x4, RZ\n" ++
        "S2R R104, SR_CTAID.X\nIMAD R104, R104, 0x8, RZ\nLDC R105, c[0x0][0x3b0]\nIADD R106, R105, -0x1\nIADD R46, R46, R104\nVIMNMX.U32 R46, R46, R106, PT");
    const pair = replaceText(input, "IADD R50, R49, 0x1", "IADD R49, R49, R104\nIADD R50, R49, 0x1\nVIMNMX.U32 R107, R49, R106, PT\nVIMNMX.U32 R108, R50, R106, PT");
    const scales0 = replaceText(pair, "R50, R48, R14", "R108, R48, R14");
    const scales1 = replaceText(scales0, "R49, R48, R14", "R107, R48, R14");
    const sums0 = replaceText(scales1, "R50, R48, R52", "R108, R48, R52");
    const sums1 = replaceText(sums0, "R49, R48, R52", "R107, R48, R52");
    const stores = replaceText(sums1, "STG.E desc[UR4][R56.64], R24", "ISETP.LT.U32.AND P1, PT, R49, R105, PT\nISETP.LT.U32.AND P2, PT, R50, R105, PT\n@P1 STG.E desc[UR4][R56.64], R24");
    const store1 = replaceText(stores, "STG.E desc[UR4][R58.64], R25", "@P2 STG.E desc[UR4][R58.64], R25");
    const store2 = replaceText(store1, "STG.E desc[UR4][R56.64+0x20], R26", "@P1 STG.E desc[UR4][R56.64+0x20], R26");
    return replaceText(store2, "STG.E desc[UR4][R58.64+0x20], R27", "@P2 STG.E desc[UR4][R58.64+0x20], R27");
}

fn tiledQ4Source() []const u8 {
    @setEvalBranchQuota(2_000_000);
    const prologue = replaceText(projection_prologue,
        "IMAD.WIDE.U32 R4, R41, R42, R2\nIMAD.WIDE.U32 R2, R40, R42, R2",
        "LOP3.LUT R84, R40, 0xfffffff0, RZ, 0xc0, !PT\nIMAD.WIDE.U32 R2, R84, R42, R2\n" ++
        "LOP3.LUT R84, R40, 0xf, RZ, 0xc0, !PT\nIADD R85, R84, 0x8\n" ++
        "IMAD.WIDE.U32 R4, R85, 0x10, R2\nIMAD.WIDE.U32 R2, R84, 0x10, R2");
    const advance = replaceText(projection_advance, "R90, 0x90,", "R90, 0x900,");
    return prologue ++ q4_block ++ q4ScaleWords(60, 92) ++ q4ScaleWords(64, 96) ++
        q4Pair(0, true) ++ q4Pair(1, true) ++ q4Pair(2, true) ++ q4Pair(3, true) ++ q4_epilogue ++ advance;
}

pub const wide_tokens = 16;

// The second token panel shares the original warp's unpacked A fragment.
fn remapPanelAccumulators(comptime source: []const u8) []const u8 {
    @setEvalBranchQuota(2_000_000);
    comptime var result = source;
    inline for (0..8) |i| {
        result = replaceText(result, std.fmt.comptimePrint("R{d}", .{76 + i}), std.fmt.comptimePrint("R{d}", .{128 + i}));
    }
    return result;
}

fn q4SecondGroup(comptime group: usize) []const u8 {
    @setEvalBranchQuota(2_000_000);
    const source = q4Group(group);
    const loads = std.mem.indexOf(u8, source, "LDG.E R12").?;
    const scales = std.mem.indexOf(u8, source, "PRMT R68").?;
    const dot = std.mem.indexOf(u8, source, "IMMA.16832").?;
    const q = replaceText(source[loads..scales] ++ source[dot..], "R6.64", "R110.64");
    const sums0 = replaceText(q, "R52.64", "R116.64");
    const sums1 = replaceText(sums0, "R54.64", "R118.64");
    return remapPanelAccumulators(sums1);
}

fn q4WidePair(comptime pair: usize) []const u8 {
    return q4PairLoads(pair, true) ++ q4Group(pair * 2) ++ q4SecondGroup(pair * 2) ++
        q4Group(pair * 2 + 1) ++ q4SecondGroup(pair * 2 + 1);
}

fn q4SecondEpilogue() []const u8 {
    @setEvalBranchQuota(2_000_000);
    const scales0 = replaceText(q4_epilogue, "R14.64", "R112.64");
    const scales1 = replaceText(scales0, "R28.64", "R114.64");
    comptime var result = remapPanelAccumulators(scales1);
    inline for (0..4) |i| {
        result = replaceText(result, std.fmt.comptimePrint("R{d}", .{24 + i}), std.fmt.comptimePrint("R{d}", .{124 + i}));
    }
    return result;
}

const q4_second_inputs =
    "LDC.64 R110, c[0x0][0x388]\nLDC.64 R112, c[0x0][0x390]\nLDC.64 R114, c[0x0][0x390]\n" ++
    "LDC.64 R116, c[0x0][0x398]\nLDC.64 R118, c[0x0][0x398]\nLDC.64 R120, c[0x0][0x3a0]\nLDC.64 R122, c[0x0][0x3a0]\n" ++
    "LOP3.LUT R136, R0, 0x1f, RZ, 0xc0, !PT\nSHF.R.U32.HI R136, RZ, 0x2, R136\nIADD R136, R136, R104\nIADD R136, R136, 0x8\nVIMNMX.U32 R136, R136, R106, PT\n" ++
    "IMAD R137, R43, 0x100, RZ\nIMAD R137, R136, R137, R47\nIMAD.WIDE.U32 R110, R137, 0x1, R110\n" ++
    "IADD R138, R49, 0x8\nIADD R139, R50, 0x8\nVIMNMX.U32 R136, R138, R106, PT\nVIMNMX.U32 R137, R139, R106, PT\n" ++
    "IMAD R48, R43, 0x4, RZ\nIMAD.WIDE.U32 R112, R136, R48, R112\nIMAD.WIDE.U32 R114, R137, R48, R114\n" ++
    "IMAD R48, R43, 0x20, RZ\nIMAD.WIDE.U32 R116, R136, R48, R116\nIMAD.WIDE.U32 R118, R137, R48, R118\n" ++
    "IMAD R48, R138, R44, R40\nIMAD.WIDE.U32 R120, R48, 0x4, R120\nIMAD R48, R139, R44, R40\nIMAD.WIDE.U32 R122, R48, 0x4, R122\n" ++
    "MOV R124, RZ\nMOV R125, RZ\nMOV R126, RZ\nMOV R127, RZ\n";

const q4_second_zero = "MOV R128, RZ\nMOV R129, RZ\nMOV R130, RZ\nMOV R131, RZ\nMOV R132, RZ\nMOV R133, RZ\nMOV R134, RZ\nMOV R135, RZ\n";
const q4_second_advance = "IMAD.WIDE.U32 R110, R90, 0x100, R110\nIMAD.WIDE.U32 R112, R90, 0x4, R112\nIMAD.WIDE.U32 R114, R90, 0x4, R114\nIMAD.WIDE.U32 R116, R90, 0x20, R116\nIMAD.WIDE.U32 R118, R90, 0x20, R118\n";
const q4_second_store = "ISETP.LT.U32.AND P1, PT, R138, R105, PT\nISETP.LT.U32.AND P2, PT, R139, R105, PT\n@P1 STG.E desc[UR4][R120.64], R124\n@P2 STG.E desc[UR4][R122.64], R125\n@P1 STG.E desc[UR4][R120.64+0x20], R126\n@P2 STG.E desc[UR4][R122.64+0x20], R127\n";

fn q4WideSource() []const u8 {
    @setEvalBranchQuota(8_000_000);
    const tiled = tiledQ4Source();
    const prologue_end = std.mem.indexOf(u8, tiled, "projection_loop:").?;
    const prologue = tiled[0..prologue_end] ++ q4_second_inputs ++ "projection_loop:\n";
    const advance = replaceText(projection_advance, "R90, 0x90,", "R90, 0x900,");
    const step = replaceText(advance, "IADD R51, R51, 0x1", q4_second_advance ++ "IADD R51, R51, 0x1");
    const stores = replaceText(step, "\nEXIT", "\n" ++ q4_second_store ++ "EXIT");
    const source = prologue ++ q4_block ++ q4_second_zero ++ q4ScaleWords(60, 92) ++ q4ScaleWords(64, 96) ++
        q4WidePair(0) ++ q4WidePair(1) ++ q4WidePair(2) ++ q4WidePair(3) ++ q4_epilogue ++ q4SecondEpilogue() ++ stores;
    return replaceText(panelsSource(source), "IMAD R104, R104, 0x8, RZ", "IMAD R104, R104, 0x10, RZ");
}

pub fn wideProjectionIn(storage: []align(16) u8, code: []align(16) u8) !gpu.Binary {
    const Work = nvidia.sm120_asm.Work;
    if (storage.len < @sizeOf(Work) or code.len % @sizeOf(u64) != 0) return error.AssemblyStorage;
    const work: *Work = @ptrCast(storage.ptr);
    work.* = .{};
    const words: []u64 = @alignCast(std.mem.bytesAsSlice(u64, code));
    const assembled = try nvidia.sm120_asm.assemble(comptime q4WideSource(), words, work);
    return .{ .target = .sm_120, .code = std.mem.sliceAsBytes(assembled.code), .regs = assembled.registers,
        .shared_bytes = 0, .group = .{ 128, 1, 1 }, .bindings = 5, .param_words = 3, .writes = 1 << 4 };
}

// The compact resident weight layout groups all four nibble-pair words
// of a lane into a 128-bit stripe. Read the four A fragments once for all
// groups rather than issuing scalar loads for each group.
fn q4LaneApproxGroup(comptime group: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    const pair = group / 2;
    const words = q4Group(group);
    const row0 = replaceText(words, "R100", std.fmt.comptimePrint("R{d}", .{32 + pair}));
    const row1 = replaceText(row0, "R101", std.fmt.comptimePrint("R{d}", .{36 + pair}));
    const upper0 = replaceText(row1, "R102", std.fmt.comptimePrint("R{d}", .{44 + pair}));
    return replaceText(upper0, "R103", std.fmt.comptimePrint("R{d}", .{100 + pair}));
}

fn withoutGroupMinimums(comptime source: []const u8) []const u8 {
    @setEvalBranchQuota(500_000);
    const prefixes = [_][]const u8{
        "LDG.E R72,", "LDG.E R73,", "PRMT R69,", "PRMT R71,",
        "IMAD R72,", "IMAD R73,", "SHF.R.S32.HI R72,", "SHF.R.S32.HI R73,",
        "IMAD R80,", "IMAD R81,", "IMAD R82,", "IMAD R83,",
        "IMAD R132,", "IMAD R133,", "IMAD R134,", "IMAD R135,",
    };
    var lines = std.mem.splitScalar(u8, source, '\n');
    var result: [source.len + 1]u8 = undefined;
    var len: usize = 0;
    next: while (lines.next()) |line| {
        if (line.len == 0) continue;
        for (prefixes) |prefix| if (std.mem.startsWith(u8, line, prefix)) continue :next;
        @memcpy(result[len..][0..line.len], line);
        len += line.len;
        result[len] = '\n';
        len += 1;
    }
    const stored = result;
    return stored[0..len];
}

fn q4LaneAffine(comptime second: bool) []const u8 {
    @setEvalBranchQuota(500_000);
    comptime var source: []const u8 = std.fmt.comptimePrint("LDG.E.128 R100, desc[UR4][R{d}.64]\nLDG.E.128 R32, desc[UR4][R{d}.64]\n", .{
        if (second) @as(usize, 116) else 52, if (second) @as(usize, 118) else 54,
    });
    inline for (0..4) |i| {
        const sums = if (i % 2 == 0) @as(usize, 100) else 32;
        const min = 94 + (i / 2) * 4;
        const acc = (if (second) @as(usize, 132) else 80) + i;
        const high = 68 + i;
        source = source ++ std.fmt.comptimePrint(
            "IDP.4A.U8.U8 R{d}, R{d}, R{d}, RZ\n" ++
                "IDP.4A.U8.U8 R{d}, R{d}, R{d}, R{d}\n" ++
                "IDP.4A.U8.S8 R{d}, R{d}, R{d}, RZ\n" ++
                "IDP.4A.U8.S8 R{d}, R{d}, R{d}, R{d}\n" ++
                "IMAD R{d}, R{d}, 0x100, R{d}\n",
            .{ acc, min, sums, acc, min + 1, sums + 1, acc, high, min, sums + 2, high, min + 1, sums + 3, high, acc, high, acc },
        );
    }
    return source;
}

fn q4LaneApproxSource(comptime wide: bool) []const u8 {
    @setEvalBranchQuota(12_000_000);
    const tiled = tiledQ4Source();
    const end = std.mem.indexOf(u8, tiled, "projection_loop:").?;
    const setup = (if (wide) q4_second_inputs else "") ++ "IMAD R91, R45, 0x100, RZ\n";
    const addr = replaceText(q4_block, "R47, 0x1", "R91, 0x1");
    const weight_loads =
        \\LDG.E.128.CONSTANT R32, desc[UR4][R84.64+0x100]
        \\LDG.E.128.CONSTANT R36, desc[UR4][R86.64+0x100]
        \\LDG.E.128.CONSTANT R44, desc[UR4][R84.64+0x500]
        \\LDG.E.128.CONSTANT R100, desc[UR4][R86.64+0x500]
        \\
    ;
    comptime var body: []const u8 = addr ++ (if (wide) q4_second_zero else "") ++ weight_loads ++ q4ScaleWords(60, 92) ++ q4ScaleWords(64, 96);
    inline for (0..8) |group| {
        body = body ++ withoutGroupMinimums(q4LaneApproxGroup(group));
        if (wide) body = body ++ withoutGroupMinimums(q4SecondGroup(group));
    }
    body = body ++ q4LaneAffine(false) ++ (if (wide) q4LaneAffine(true) else "");
    const advance = replaceText(projection_advance, "R90, 0x90,", "R90, 0x900,");
    const step = if (wide) replaceText(advance, "IADD R51, R51, 0x1", q4_second_advance ++ "IADD R51, R51, 0x1") else advance;
    const stores = if (wide) replaceText(step, "\nEXIT", "\n" ++ q4_second_store ++ "EXIT") else step;
    const source = tiled[0..end] ++ setup ++ "projection_loop:\n" ++ body ++ q4_epilogue ++ (if (wide) q4SecondEpilogue() else "") ++ stores;
    const panels = panelsSource(source);
    return if (wide) replaceText(panels, "IMAD R104, R104, 0x8, RZ", "IMAD R104, R104, 0x10, RZ") else panels;
}

pub fn laneApproxProjectionIn(storage: []align(16) u8, code: []align(16) u8, wide: bool) !gpu.Binary {
    const Work = nvidia.sm120_asm.Work;
    if (storage.len < @sizeOf(Work) or code.len % @sizeOf(u64) != 0) return error.AssemblyStorage;
    const work: *Work = @ptrCast(storage.ptr);
    work.* = .{};
    const words: []u64 = @alignCast(std.mem.bytesAsSlice(u64, code));
    const source = if (wide) comptime q4LaneApproxSource(true) else comptime q4LaneApproxSource(false);
    const assembled = try nvidia.sm120_asm.assemble(source, words, work);
    return .{ .target = .sm_120, .code = std.mem.sliceAsBytes(assembled.code), .regs = assembled.registers, .shared_bytes = 0,
        .group = .{ 128, 1, 1 }, .bindings = 5, .param_words = 3, .writes = 1 << 4 };
}

// A compact lane-weight block has its original 16-byte header followed by
// eight 16-byte stripes. For one accumulation lane, each 32-value matrix
// dot spans the eight GGUF groups, four values per group. Scaling each
// nibble before the integer MMA preserves the integer sum of the KIR path.
const q4_exact_setup =
    \\IMAD R108, R45, 0x8, RZ
    \\LOP3.LUT R109, R45, 0x1, RZ, 0xc0, !PT
    \\IMAD R109, R109, 0x4, RZ
    \\SHF.R.U32.HI R176, RZ, 0x1, R45
    \\IMAD R176, R176, 0x4, RZ
    \\
;

const q4_exact_block =
    \\LDG.E.128.CONSTANT R60, desc[UR4][R2.64]
    \\LDG.E.128.CONSTANT R64, desc[UR4][R4.64]
    \\IMAD.WIDE.U32 R84, R176, 0x1, R2
    \\IMAD.WIDE.U32 R86, R176, 0x1, R4
    \\
;

const q4_exact_scales =
    \\SHF.R.U32.HI R110, RZ, R108, R92
    \\SHF.R.U32.HI R111, RZ, R108, R96
    \\SHF.R.U32.HI R112, RZ, R108, R93
    \\SHF.R.U32.HI R113, RZ, R108, R97
    \\LOP3.LUT R110, R110, 0x3f, RZ, 0xc0, !PT
    \\LOP3.LUT R111, R111, 0x3f, RZ, 0xc0, !PT
    \\LOP3.LUT R112, R112, 0x3f, RZ, 0xc0, !PT
    \\LOP3.LUT R113, R113, 0x3f, RZ, 0xc0, !PT
    \\LDG.E R164, desc[UR4][R14.64]
    \\LDG.E R165, desc[UR4][R28.64]
    \\HADD2.F32 R160, -RZ, R60.H0_H0
    \\HADD2.F32 R161, -RZ, R60.H1_H1
    \\HADD2.F32 R162, -RZ, R64.H0_H0
    \\HADD2.F32 R163, -RZ, R64.H1_H1
    \\FMUL R168, R160, R164
    \\FMUL R169, R160, R165
    \\FMUL R170, R162, R164
    \\FMUL R171, R162, R165
    \\FMUL R172, R161, R164
    \\FMUL R173, R161, R165
    \\FMUL R174, R163, R164
    \\FMUL R175, R163, R165
    \\
;

fn q4ExactWeightFragments(comptime lane: usize) []const u8 {
    @setEvalBranchQuota(1_000_000);
    comptime var source: []const u8 = "";
    // The block's header factors are already in separate registers. Reuse
    // the header registers for four independent memory requests and products.
    inline for (0..4) |i| {
        const addr = 84 + 2 * (i % 2);
        const offset = (1 + lane) * 256 + (if (i >= 2) @as(usize, 8) else 0);
        source = source ++ std.fmt.comptimePrint("LDG.E.CONSTANT R{d}, desc[UR4][R{d}.64+0x{x}]\n", .{ 60 + i, addr, offset });
    }
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("SHF.R.U32.HI R{d}, RZ, R109, R{d}\n", .{ 60 + i, 60 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("LOP3.LUT R{d}, R{d}, 0xf000f, RZ, 0xc0, !PT\n", .{ 64 + i, 60 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("SHF.R.U32.HI R{d}, RZ, 0x8, R{d}\n", .{ 60 + i, 60 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("LOP3.LUT R{d}, R{d}, 0xf000f, RZ, 0xc0, !PT\n", .{ 60 + i, 60 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("IMAD R{d}, R{d}, R{d}, RZ\nIMAD R{d}, R{d}, R{d}, RZ\n", .{ 64 + i, 64 + i, 110 + i, 60 + i, 60 + i, 110 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("PRMT R{d}, R{d}, 0x6240, R{d}\nPRMT R{d}, R{d}, 0x7351, R{d}\n", .{ 8 + i, 64 + i, 60 + i, 116 + i, 64 + i, 60 + i });
    return source;
}

fn q4ExactContributions(comptime lane: usize, comptime second: bool) []const u8 {
    @setEvalBranchQuota(1_000_000);
    comptime var source: []const u8 = "";
    // Each output fragment has an independent accumulation chain. Issue
    // the four chains in parallel while preserving their FP32 operation order.
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("IMAD R{d}, R{d}, 0x100, R{d}\n", .{ 20 + i, 120 + i, 20 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("IMAD R{d}, R{d}, R{d}, RZ\n", .{ 120 + i, 72 + i % 2, 68 + i / 2 });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("I2FP.F32.S32 R{d}, R{d}\nI2FP.F32.S32 R{d}, R{d}\n", .{ 20 + i, 20 + i, 120 + i, 120 + i });
    const factor = if (second) @as(usize, 230) else 168;
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("FMUL R{d}, R{d}, R{d}\nFMUL R{d}, R{d}, R{d}\n", .{ 20 + i, factor + i, 20 + i, 120 + i, factor + 4 + i, 120 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("FADD R{d}, R{d}, -R{d}\n", .{ 20 + i, 20 + i, 120 + i });
    inline for (0..4) |i| {
        const total = (if (second) @as(usize, 198) else 128) + lane * 4 + i;
        source = source ++ std.fmt.comptimePrint("FADD R{d}, R{d}, R{d}\n", .{ total, total, 20 + i });
    }
    return source;
}

fn q4ExactLaneCompute(comptime lane: usize, comptime second: bool) []const u8 {
    const selector = 0x4440 + lane % 4;
    const min_a = if (lane < 4) 94 else 95;
    const min_b = min_a + 4;
    return std.fmt.comptimePrint(
            "LDG.E R12, desc[UR4][R{d}.64+0x{x}]\nLDG.E R13, desc[UR4][R{d}.64+0x{x}]\n" ++
                "LDG.E R72, desc[UR4][R{d}.64+0x{x}]\nLDG.E R73, desc[UR4][R{d}.64+0x{x}]\n" ++
                "PRMT R68, R{d}, 0x{x}, RZ\nPRMT R69, R{d}, 0x{x}, RZ\n",
            .{ if (second) @as(usize, 184) else 6, lane * 32, if (second) @as(usize, 184) else 6, lane * 32 + 16,
                if (second) @as(usize, 190) else 52, lane * 4, if (second) @as(usize, 192) else 54, lane * 4, min_a, selector, min_b, selector },
        ) ++
        \\IMMA.16832.U8.S8 R20, R8.ROW, R12.COL, R16
        \\IMMA.16832.U8.S8 R120, R116.ROW, R12.COL, R16
        \\IMAD R72, R72, 0x10000, R72
        \\IMAD R73, R73, 0x10000, R73
        \\SHF.R.S32.HI R72, RZ, 0x10, R72
        \\SHF.R.S32.HI R73, RZ, 0x10, R73
        \\
    ++ q4ExactContributions(lane, second);
}

pub const exact_shared_rows = 16;
pub const exact_shared_tokens = 32;
const exact_shared_memory = 8 * 1024;
const q4_exact_shared_setup =
    \\SHF.R.U32.HI R177, RZ, 0x5, R0
    \\IMAD R176, R177, 0x200, R176
    \\LOP3.LUT R180, R0, 0x1f, RZ, 0xc0, !PT
    \\IMAD R180, R180, 0x10, RZ
    \\IMAD R179, R177, 0x800, R180
    \\
;

const q4_exact_shared_prep = q4ExactWeightFragments(0) ++
    \\STS.128 [R179], R8
    \\STS.128 [R179+0x200], R116
    \\
++ q4ExactWeightFragments(1) ++
    \\STS.128 [R179+0x400], R8
    \\STS.128 [R179+0x600], R116
    \\BAR.SYNC.DEFER_BLOCKING 0x0
    \\
;

fn q4ExactSharedLane(comptime lane: usize) []const u8 {
    return std.fmt.comptimePrint("LDS.128 R8, [R180+0x{x}]\nLDS.128 R116, [R180+0x{x}]\n", .{ lane * 1024, lane * 1024 + 512 }) ++ q4ExactLaneCompute(lane, false);
}

pub const exact_dual_rows = 32;
pub const exact_dual_tokens = 16;
const q4_exact_dual_setup =
    "LDC.64 R184, c[0x0][0x388]\nLDC.64 R186, c[0x0][0x390]\nLDC.64 R188, c[0x0][0x390]\n" ++
    "LDC.64 R190, c[0x0][0x398]\nLDC.64 R192, c[0x0][0x398]\nLDC.64 R194, c[0x0][0x3a0]\nLDC.64 R196, c[0x0][0x3a0]\n" ++
    "LOP3.LUT R240, R0, 0x1f, RZ, 0xc0, !PT\nSHF.R.U32.HI R240, RZ, 0x2, R240\nIADD R240, R240, R104\nIADD R240, R240, 0x8\nVIMNMX.U32 R240, R240, R106, PT\n" ++
    "IMAD R241, R43, 0x100, RZ\nIMAD R241, R240, R241, R47\nIMAD.WIDE.U32 R184, R241, 0x1, R184\n" ++
    "IADD R238, R49, 0x8\nIADD R239, R50, 0x8\nVIMNMX.U32 R240, R238, R106, PT\nVIMNMX.U32 R241, R239, R106, PT\n" ++
    "IMAD R48, R43, 0x4, RZ\nIMAD.WIDE.U32 R186, R240, R48, R186\nIMAD.WIDE.U32 R188, R241, R48, R188\n" ++
    "IMAD R48, R43, 0x20, RZ\nIMAD.WIDE.U32 R190, R240, R48, R190\nIMAD.WIDE.U32 R192, R241, R48, R192\n" ++
    "IMAD R48, R238, R44, R40\nIMAD.WIDE.U32 R194, R48, 0x4, R194\nIMAD R48, R239, R44, R40\nIMAD.WIDE.U32 R196, R48, 0x4, R196\n";

const q4_exact_dual_scales =
    \\LDG.E R164, desc[UR4][R186.64]
    \\LDG.E R165, desc[UR4][R188.64]
    \\FMUL R230, R160, R164
    \\FMUL R231, R160, R165
    \\FMUL R232, R162, R164
    \\FMUL R233, R162, R165
    \\FMUL R234, R161, R164
    \\FMUL R235, R161, R165
    \\FMUL R236, R163, R164
    \\FMUL R237, R163, R165
    \\
;

const q4_exact_dual_advance =
    "IMAD.WIDE.U32 R184, R90, 0x100, R184\nIMAD.WIDE.U32 R186, R90, 0x4, R186\nIMAD.WIDE.U32 R188, R90, 0x4, R188\n" ++
    "IMAD.WIDE.U32 R190, R90, 0x20, R190\nIMAD.WIDE.U32 R192, R90, 0x20, R192\n";

const q4_exact_dual_store =
    "ISETP.LT.U32.AND P1, PT, R238, R105, PT\nISETP.LT.U32.AND P2, PT, R239, R105, PT\n" ++
    "@P1 STG.E desc[UR4][R194.64], R20\n@P2 STG.E desc[UR4][R196.64], R21\n" ++
    "@P1 STG.E desc[UR4][R194.64+0x20], R22\n@P2 STG.E desc[UR4][R196.64+0x20], R23\n";

pub const exact_cached_rows = 32;
pub const exact_cached_tokens = 8;
const q4_exact_cached_block =
    \\LDG.E.128.CONSTANT R60, desc[UR4][R2.64]
    \\LDG.E.128.CONSTANT R64, desc[UR4][R4.64]
    \\IMAD.WIDE.U32 R84, R176, 0x1, R2
    \\IMAD.WIDE.U32 R86, R176, 0x1, R4
    \\IMAD.WIDE.U32 R184, R177, 0x1, R2
    \\IMAD.WIDE.U32 R186, R177, 0x1, R4
    \\
;

fn q4ExactCachedWeightFragments(comptime lane: usize) []const u8 {
    @setEvalBranchQuota(1_000_000);
    comptime var source: []const u8 = "";
    inline for (0..4) |i| {
        const addr = 84 + 2 * (i % 2);
        const offset = (1 + lane * 2 + i / 2) * 256;
        source = source ++ std.fmt.comptimePrint("LDG.E.CONSTANT R{d}, desc[UR4][R{d}.64+0x{x}]\n", .{ 8 + i, addr, offset });
    }
    inline for (0..4) |i| {
        const addr = 184 + 2 * (i % 2);
        const offset = (17 + lane / 2) * 256 + (lane % 2) * 8 + i / 2 * 4;
        source = source ++ std.fmt.comptimePrint("LDG.E.U8.CONSTANT R{d}, desc[UR4][R{d}.64+0x{x}]\n", .{ 116 + i, addr, offset });
    }
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("IMAD R{d}, R{d}, 0x1001, RZ\n", .{ 116 + i, 116 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("LOP3.LUT R{d}, R{d}, 0xf000f, RZ, 0xc0, !PT\n", .{ 116 + i, 116 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("IMAD R{d}, R{d}, 0x41, RZ\n", .{ 116 + i, 116 + i });
    inline for (0..4) |i| source = source ++ std.fmt.comptimePrint("LOP3.LUT R{d}, R{d}, 0x3030303, RZ, 0xc0, !PT\n", .{ 116 + i, 116 + i });
    return source;
}

pub const ExactLayout = enum { separate, shared, dual, cached };

// Reuse the addressing temporaries once the panel prologue is finished.
// All fragment registers and 64-bit pointer pairs retain their alignment.
fn compactExactRegister(reg: usize) usize {
    const accumulators = [_]usize{
        24, 25, 26, 27, 30, 31, 32, 33,
        34, 35, 36, 37, 38, 39, 100, 101,
        102, 103, 114, 115, 107, 40, 41, 44,
        46, 47, 48, 1, 45, 0, 104, 106,
    };
    return switch (reg) {
        125 => 70,
        126 => 71,
        128...159 => accumulators[reg - 128],
        160...165 => 68 + reg - 160,
        168...175 => 76 + reg - 168,
        176 => 42,
        177 => 91,
        179 => 88,
        180 => 89,
        184...241 => 126 + reg - 184,
        else => reg,
    };
}

fn compactExactRegisters(comptime source: []const u8) []const u8 {
    @setEvalBranchQuota(20_000_000);
    var result: [source.len]u8 = undefined;
    var input: usize = 0;
    var written: usize = 0;
    while (input < source.len) {
        result[written] = source[input];
        written += 1;
        const general = source[input] == 'R' and (input == 0 or source[input - 1] != 'U') and input + 1 < source.len and std.ascii.isDigit(source[input + 1]);
        input += 1;
        if (!general) continue;
        var reg: usize = 0;
        while (input < source.len and std.ascii.isDigit(source[input])) : (input += 1) reg = reg * 10 + source[input] - '0';
        const mapped = compactExactRegister(reg);
        if (mapped >= 100) {
            result[written] = '0' + @as(u8, @intCast(mapped / 100));
            written += 1;
        }
        if (mapped >= 10) {
            result[written] = '0' + @as(u8, @intCast((mapped / 10) % 10));
            written += 1;
        }
        result[written] = '0' + @as(u8, @intCast(mapped % 10));
        written += 1;
    }
    const stored = result;
    return stored[0..written];
}

fn q4ExactSource(comptime layout: ExactLayout) []const u8 {
    @setEvalBranchQuota(20_000_000);
    const shared = layout == .shared;
    const dual = layout == .dual;
    const cached = layout == .cached;
    comptime var zero: []const u8 = "";
    inline for (0..32) |i| zero = zero ++ std.fmt.comptimePrint("MOV R{d}, RZ\n", .{128 + i});
    if (dual) {
        inline for (0..32) |i| zero = zero ++ std.fmt.comptimePrint("MOV R{d}, RZ\n", .{198 + i});
    }
    comptime var body: []const u8 = (if (cached) q4_exact_cached_block else q4_exact_block) ++ q4ScaleWords(60, 92) ++ q4ScaleWords(64, 96) ++ q4_exact_scales;
    if (shared) body = body ++ q4_exact_shared_prep;
    if (dual) body = body ++ q4_exact_dual_scales;
    inline for (0..8) |lane| {
        body = body ++ (if (shared) q4ExactSharedLane(lane) else (if (cached) q4ExactCachedWeightFragments(lane) else q4ExactWeightFragments(lane)) ++ q4ExactLaneCompute(lane, false));
        if (dual) body = body ++ q4ExactLaneCompute(lane, true);
    }
    if (shared) body = body ++ "BAR.SYNC.DEFER_BLOCKING 0x0\n";
    comptime var reduce: []const u8 = "";
    inline for (0..4) |fragment| {
        reduce = reduce ++ std.fmt.comptimePrint("MOV R{d}, R{d}\n", .{ 24 + fragment, 128 + fragment });
        inline for (1..8) |lane| reduce = reduce ++ std.fmt.comptimePrint("FADD R{d}, R{d}, R{d}\n", .{ 24 + fragment, 24 + fragment, 128 + 4 * lane + fragment });
    }
    const tiled = tiledQ4Source();
    const prologue_end = std.mem.indexOf(u8, tiled, "projection_loop:").?;
    const advance = replaceText(projection_advance, "R90, 0x90,", if (cached) "R90, 0x1500," else "R90, 0x900,");
    comptime var stores = replaceText(advance, "STG.E desc[UR4][R56.64], R24", reduce ++ "STG.E desc[UR4][R56.64], R24");
    if (dual) {
        comptime var second_reduce: []const u8 = "";
        inline for (0..4) |fragment| {
            second_reduce = second_reduce ++ std.fmt.comptimePrint("MOV R{d}, R{d}\n", .{ 20 + fragment, 198 + fragment });
            inline for (1..8) |lane| second_reduce = second_reduce ++ std.fmt.comptimePrint("FADD R{d}, R{d}, R{d}\n", .{ 20 + fragment, 20 + fragment, 198 + 4 * lane + fragment });
        }
        stores = replaceText(stores, "IADD R51, R51, 0x1", q4_exact_dual_advance ++ "IADD R51, R51, 0x1");
        stores = replaceText(stores, "\nEXIT", "\n" ++ second_reduce ++ q4_exact_dual_store ++ "EXIT");
    }
    const setup = q4_exact_setup ++ (if (shared) q4_exact_shared_setup else if (dual) q4_exact_dual_setup else if (cached) "MOV R176, R47\nMOV R177, R45\n" else "");
    const panels = panelsSource(tiled[0..prologue_end] ++ setup ++ zero ++ "projection_loop:\n" ++ body ++ stores);
    if (cached) {
        const rows = replaceText(panels, "IMAD R40, R1, 0x40, R40", "IMAD R40, R1, 0x20, R40");
        return compactExactRegisters(replaceText(rows, "IMAD R42, R43, 0x90, RZ", "IMAD R42, R43, 0x150, RZ"));
    }
    if (dual) {
        const row_grid = replaceText(panels, "IMAD R40, R1, 0x40, R40", "IMAD R40, R1, 0x20, R40");
        return compactExactRegisters(replaceText(row_grid, "IMAD R104, R104, 0x8, RZ", "IMAD R104, R104, 0x10, RZ"));
    }
    if (!shared) return compactExactRegisters(panels);
    const rows = replaceText(panels, "IMAD R40, R40, 0x10, R46", "MOV R40, R46");
    const row_grid = replaceText(rows, "IMAD R40, R1, 0x40, R40", "IMAD R40, R1, 0x10, R40");
    const token_grid = replaceText(row_grid, "IMAD R104, R104, 0x8, RZ", "IMAD R104, R104, 0x20, RZ\nSHF.R.U32.HI R177, RZ, 0x5, R0\nIMAD R104, R177, 0x8, R104");
    return compactExactRegisters(token_grid);
}

/// Per-lane integer Tensor Core products followed by the original ordered
/// FP32 block additions and sequential eight-lane reduction.
pub fn exactProjectionIn(storage: []align(16) u8, code: []align(16) u8, layout: ExactLayout) !gpu.Binary {
    const Work = nvidia.sm120_asm.Work;
    if (storage.len < @sizeOf(Work) or code.len % @sizeOf(u64) != 0) return error.AssemblyStorage;
    const work: *Work = @ptrCast(storage.ptr);
    work.* = .{};
    const words: []u64 = @alignCast(std.mem.bytesAsSlice(u64, code));
    const source = switch (layout) {
        .separate => comptime q4ExactSource(.separate),
        .shared => comptime q4ExactSource(.shared),
        .dual => comptime q4ExactSource(.dual),
        .cached => comptime q4ExactSource(.cached),
    };
    const assembled = try nvidia.sm120_asm.assemble(source, words, work);
    return .{ .target = .sm_120, .code = std.mem.sliceAsBytes(assembled.code), .regs = assembled.registers, .shared_bytes = if (layout == .shared) exact_shared_memory else 0,
        .group = .{ if (layout == .dual or layout == .cached) 64 else 128, 1, 1 }, .bindings = 5, .param_words = 3, .writes = 1 << 4 };
}

/// Bindings: GGUF Q4_K weights, Q8_K values, scales, sums, F32 output.
/// Parameters: row count (a multiple of 16), Q4_K blocks per weight row.
pub const Format = enum { q4_k, q6_k };

pub fn projectionBinary(format: Format, words: []u64, work: *nvidia.sm120_asm.Work) !gpu.Binary {
    return assembleProjection(format, words, work, false, false);
}

fn assembleProjection(format: Format, words: []u64, work: *nvidia.sm120_asm.Work, panels: bool, tiled: bool) !gpu.Binary {
    const source = switch (format) {
        .q4_k => if (tiled) (if (panels) comptime panelsSource(tiledQ4Source()) else comptime tiledQ4Source()) else (if (panels) comptime panelsSource(q4_source) else q4_source),
        .q6_k => if (tiled) (if (panels) comptime panelsSource(compactQ6Source()) else comptime compactQ6Source()) else (if (panels) comptime panelsSource(q6_source) else q6_source),
    };
    const assembled = try nvidia.sm120_asm.assemble(source, words, work);
    return .{
        .target = .sm_120,
        .code = std.mem.sliceAsBytes(assembled.code),
        .regs = assembled.registers,
        .shared_bytes = 0,
        .group = .{ 128, 1, 1 },
        .bindings = 5,
        .param_words = if (panels) 3 else 2,
        .writes = 1 << 4,
    };
}

pub fn projectionIn(format: Format, storage: []align(16) u8, code: []align(16) u8, panels: bool, tiled: bool) !gpu.Binary {
    const Work = nvidia.sm120_asm.Work;
    if (storage.len < @sizeOf(Work) or code.len % @sizeOf(u64) != 0) return error.AssemblyStorage;
    const work: *Work = @ptrCast(storage.ptr);
    work.* = .{};
    const words: []u64 = @alignCast(std.mem.bytesAsSlice(u64, code));
    return assembleProjection(format, words, work, panels, tiled);
}

test "Q4 16-token projection assembles with the ragged-panel ABI" {
    const Storage = struct {
        var work: nvidia.sm120_asm.Work = .{};
        var words: [2 * nvidia.sm120_asm.MAX_INSTRS]u64 = undefined;
    };
    const assembled = try nvidia.sm120_asm.assemble(comptime q4WideSource(), &Storage.words, &Storage.work);
    try std.testing.expect(assembled.code.len > 0);
    try std.testing.expectEqual(@as(u32, 52), assembled.params);
    try std.testing.expect(assembled.registers >= 140);
}

test "Q4 compact lane-weight Tensor Core panels assemble" {
    const Storage = struct {
        var work: nvidia.sm120_asm.Work = .{};
        var words: [2 * nvidia.sm120_asm.MAX_INSTRS]u64 = undefined;
    };
    const narrow = try nvidia.sm120_asm.assemble(comptime q4LaneApproxSource(false), &Storage.words, &Storage.work);
    try std.testing.expectEqual(@as(u32, 52), narrow.params);
    const wide = try nvidia.sm120_asm.assemble(comptime q4LaneApproxSource(true), &Storage.words, &Storage.work);
    try std.testing.expectEqual(@as(u32, 52), wide.params);
}

test "Q4 lane-exact integer Tensor Core projection assembles with the ragged-panel ABI" {
    const Storage = struct {
        var work: nvidia.sm120_asm.Work = .{};
        var words: [2 * nvidia.sm120_asm.MAX_INSTRS]u64 = undefined;
    };
    const assembled = try nvidia.sm120_asm.assemble(comptime q4ExactSource(.separate), &Storage.words, &Storage.work);
    try std.testing.expect(assembled.code.len > 0);
    try std.testing.expectEqual(@as(u32, 52), assembled.params);
    try std.testing.expect(assembled.registers <= 128);
    const shared = try nvidia.sm120_asm.assemble(comptime q4ExactSource(.shared), &Storage.words, &Storage.work);
    try std.testing.expectEqual(@as(u32, 52), shared.params);
    try std.testing.expect(shared.registers <= 128);
    const dual = try nvidia.sm120_asm.assemble(comptime q4ExactSource(.dual), &Storage.words, &Storage.work);
    try std.testing.expectEqual(@as(u32, 52), dual.params);
    try std.testing.expect(dual.registers <= 192);
    const cached = try nvidia.sm120_asm.assemble(comptime q4ExactSource(.cached), &Storage.words, &Storage.work);
    try std.testing.expectEqual(@as(u32, 52), cached.params);
    try std.testing.expect(cached.registers <= 136);
}

fn q6Stride(comptime text: []const u8, comptime stride: []const u8) []const u8 {
    @setEvalBranchQuota(10000);
    var result: [text.len]u8 = undefined;
    _ = std.mem.replace(u8, text, "0x90", stride, &result);
    const stored = result;
    return &stored;
}

const q6_block =
    \\LDG.E.U16.CONSTANT R60, desc[UR4][R2.64+0xd0]
    \\LDG.E.U16.CONSTANT R64, desc[UR4][R4.64+0xd0]
    \\IMAD.WIDE.U32 R84, R47, 0x1, R2
    \\IMAD.WIDE.U32 R86, R47, 0x1, R4
    \\MOV R76, RZ
    \\MOV R77, RZ
    \\MOV R78, RZ
    \\MOV R79, RZ
    \\
;

fn q6LoadWord(comptime dest: usize, comptime addr: usize, comptime offset: usize, comptime compact: bool) []const u8 {
    if (compact) return std.fmt.comptimePrint("LDG.E.CONSTANT R{d}, desc[UR4][R{d}.64+0x{x}]\n", .{ dest, addr, offset });
    return std.fmt.comptimePrint(
        "LDG.E.U16.CONSTANT R{d}, desc[UR4][R{d}.64+0x{x}]\n" ++
            "LDG.E.U16.CONSTANT R68, desc[UR4][R{d}.64+0x{x}]\n" ++
            "IMAD R{d}, R68, 0x10000, R{d}\n",
        .{ dest, addr, offset, addr, offset + 2, dest, dest },
    );
}

fn q6Word(comptime dest: usize, comptime lo: usize, comptime hi: usize, comptime channel: usize) []const u8 {
    return std.fmt.comptimePrint(
        "SHF.R.U32.HI R{d}, RZ, 0x{x}, R{d}\n" ++
            "SHF.R.U32.HI R69, RZ, 0x{x}, R{d}\n" ++
            "LOP3.LUT R{d}, R{d}, 0xf0f0f0f, RZ, 0xc0, !PT\n" ++
            "LOP3.LUT R69, R69, 0x3030303, RZ, 0xc0, !PT\n" ++
            "IMAD R69, R69, 0x10, RZ\n" ++
            "LOP3.LUT R{d}, R{d}, R69, RZ, 0xfc, !PT\n" ++
            "LOP3.LUT R68, R{d}, 0x20202020, RZ, 0xc, !PT\n" ++
            "IMAD R68, R68, 0x7, RZ\n" ++
            "LOP3.LUT R{d}, R{d}, 0x1f1f1f1f, R68, 0xea, !PT\n",
        .{ dest, channel / 2 * 4, lo, channel * 2, hi, dest, dest, dest, dest, dest, dest, dest },
    );
}

fn q6Group(comptime half: usize, comptime part: usize, comptime channel: usize) []const u8 {
    const group = half * 4 + channel;
    return q6Word(8, 92 + channel % 2, 94, channel) ++ q6Word(9, 95 + channel % 2, 97, channel) ++ std.fmt.comptimePrint(
        "LDG.E R12, desc[UR4][R6.64+0x{x}]\n" ++
            "LDG.E.S8.CONSTANT R68, desc[UR4][R2.64+0x{x}]\n" ++
            "LDG.E.S8.CONSTANT R69, desc[UR4][R4.64+0x{x}]\n",
        .{ group * 32 + part * 16, 192 + group * 2 + part, 192 + group * 2 + part },
    ) ++
        \\IMMA.16816.S8.S8 R20, R8.ROW, R12.COL, R16
        \\IMAD R76, R20, R68, R76
        \\IMAD R77, R21, R68, R77
        \\IMAD R78, R22, R69, R78
        \\IMAD R79, R23, R69, R79
        \\
    ;
}

// Four channels share the two low-word bit planes and the high word.
fn q6Part(comptime half: usize, comptime part: usize, comptime compact: bool) []const u8 {
    const lo = half * 64 + part * 16;
    const hi = 128 + half * 32 + part * 16;
    return q6LoadWord(92, 84, lo, compact) ++ q6LoadWord(93, 84, lo + 32, compact) ++ q6LoadWord(94, 84, hi, compact) ++
        q6LoadWord(95, 86, lo, compact) ++ q6LoadWord(96, 86, lo + 32, compact) ++ q6LoadWord(97, 86, hi, compact) ++
        q6Group(half, part, 0) ++ q6Group(half, part, 1) ++ q6Group(half, part, 2) ++ q6Group(half, part, 3);
}
fn q6Accumulate(comptime fragment: usize) []const u8 {
    const scale = 68 + fragment / 2;
    const activation = 72 + fragment % 2;
    const acc = 24 + fragment;
    return std.fmt.comptimePrint(
        "I2FP.F32.S32 R74, R{d}\n" ++
            "FMUL R74, R74, R{d}\n" ++
            "FFMA R{d}, R74, R{d}, R{d}\n",
        .{ 76 + fragment, scale, acc, activation, acc },
    );
}

const q6_epilogue =
    \\LDG.E R72, desc[UR4][R14.64]
    \\LDG.E R73, desc[UR4][R28.64]
    \\HADD2.F32 R68, -RZ, R60.H0_H0
    \\HADD2.F32 R69, -RZ, R64.H0_H0
    \\
++ q6Accumulate(0) ++ q6Accumulate(1) ++ q6Accumulate(2) ++ q6Accumulate(3);

pub const q6_source = q6Stride(projection_prologue, "0xd2") ++ q6_block ++
    q6Part(0, 0, false) ++ q6Part(0, 1, false) ++ q6Part(1, 0, false) ++ q6Part(1, 1, false) ++
    q6_epilogue ++ q6Stride(projection_advance, "0xd2");

fn compactQ6Source() []const u8 {
    @setEvalBranchQuota(100_000);
    // The aligned bodies are followed by a contiguous FP16 scale plane.
    const prologue = replaceText(q6Stride(projection_prologue, "0xd0"), "IMAD.WIDE.U32 R4, R41, R42, R2", "IMAD.WIDE.U32 R98, R44, R42, R2\n" ++
        "IMAD R103, R43, 0x2, RZ\nIMAD.WIDE.U32 R100, R41, R103, R98\nIMAD.WIDE.U32 R98, R40, R103, R98\nIMAD.WIDE.U32 R4, R41, R42, R2");
    const block = replaceText(replaceText(q6_block, "R2.64+0xd0", "R98.64"), "R4.64+0xd0", "R100.64");
    const advance = replaceText(q6Stride(projection_advance, "0xd0"), "IADD R51, R51, 0x1", "IMAD.WIDE.U32 R98, R90, 0x2, R98\nIMAD.WIDE.U32 R100, R90, 0x2, R100\nIADD R51, R51, 0x1");
    return prologue ++ block ++ q6Part(0, 0, true) ++ q6Part(0, 1, true) ++
        q6Part(1, 0, true) ++ q6Part(1, 1, true) ++ q6_epilogue ++ advance;
}
