//! Experimental native SM120 IQ2_XXS expert projection.
//! A warp computes 16 output channels against one union record (up to
//! eight tokens). Each 32-weight group uses signed integer tensor cores,
//! while the eight independent FP32 accumulation chains preserve the
//! scalar expert kernel's block and reduction order.
const std = @import("std");
const gpu = @import("gpu");
const nvidia = @import("nvidia");
const iq = @import("qwen4_iq_kir");

const setup =
    \\.params 72
    \\S2R R0, SR_TID.X
    \\S2R R1, SR_CTAID.X
    \\S2R R28, SR_CTAID.Y
    \\LDCU.64 UR4, c[0x0][0x358]
    \\LDC.64 R2, c[0x0][0x380]
    \\LDC.64 R4, c[0x0][0x388]
    \\LDC.64 R6, c[0x0][0x390]
    \\LDC.64 R14, c[0x0][0x3a0]
    \\LDC.64 R26, c[0x0][0x3a8]
    \\LDC.64 R24, c[0x0][0x3b0]
    \\LDC R30, c[0x0][0x3b8]
    \\LDC R31, c[0x0][0x3bc]
    \\LDC R32, c[0x0][0x3c0]
    \\LDC R33, c[0x0][0x3c4]
    \\IMAD.WIDE.U32 R24, R28, 0x14, R24
    \\LDG.E R28, desc[UR4][R24.64]
    \\ISETP.EQ.U32.AND P0, PT, R28, 0xffffffff, PT
    \\@P0 EXIT
    \\LDG.E R29, desc[UR4][R24.64+0x4]
    \\SHF.R.U32.HI R38, RZ, 0x2, R0
    \\LOP3.LUT R35, R0, 0x3, RZ, 0xc0, !PT
    \\IMAD R34, R1, 0x10, R38
    \\IMAD R36, R35, 0x2, RZ
    \\IADD R37, R36, 0x1
    \\VIMNMX.U32 R39, R38, 0x2, PT
    \\IMAD.WIDE.U32 R76, R39, 0x4, R24
    \\LDG.E R56, desc[UR4][R76.64+0x8]
    \\VIMNMX.U32 R39, R36, 0x2, PT
    \\IMAD.WIDE.U32 R76, R39, 0x4, R24
    \\LDG.E R57, desc[UR4][R76.64+0x8]
    \\VIMNMX.U32 R39, R37, 0x2, PT
    \\IMAD.WIDE.U32 R76, R39, 0x4, R24
    \\LDG.E R58, desc[UR4][R76.64+0x8]
    \\MOV R115, 0x1
    \\MOV R114, 0x3e000000
    \\IMAD.WIDE.U32 R2, R28, R32, R2
    \\IMAD.WIDE.U32 R2, R33, 0x1, R2
    \\IMAD R59, R31, 0x42, RZ
    \\IMAD.WIDE.U32 R40, R34, R59, R2
    \\IADD R65, R34, 0x8
    \\IMAD.WIDE.U32 R42, R65, R59, R2
    \\LOP3.LUT R65, R57, 0xffff, RZ, 0xc0, !PT
    \\IMAD R65, R65, R30, R34
    \\IMAD.WIDE.U32 R50, R65, 0x4, R26
    \\LOP3.LUT R65, R58, 0xffff, RZ, 0xc0, !PT
    \\IMAD R65, R65, R30, R34
    \\IMAD.WIDE.U32 R52, R65, 0x4, R26
    \\ISETP.GE.U32.AND P1, PT, R38, R29, PT
    \\
;

fn inputAddresses(comptime down: bool) []const u8 {
    @setEvalBranchQuota(10000);
    comptime var result: []const u8 = "";
    inline for (0..3) |i| {
        const op = if (down) "LOP3.LUT R{d}, R{d}, 0xffff, RZ, 0xc0, !PT\n"
            else "SHF.R.U32.HI R{d}, RZ, 0x10, R{d}\n";
        result = result ++ std.fmt.comptimePrint(op, .{56+i,56+i});
    }
    return result ++
        \\IMAD R66, R31, 0x100, RZ
        \\IMAD R65, R56, R66, RZ
        \\IMAD R65, R35, 0x4, R65
        \\IMAD.WIDE.U32 R44, R65, 0x1, R4
        \\IMAD R66, R31, 0x4, RZ
        \\IMAD.WIDE.U32 R46, R57, R66, R6
        \\IMAD.WIDE.U32 R48, R58, R66, R6
        \\SHF.R.U32.HI R67, RZ, 0x1, R35
        \\LOP3.LUT R68, R35, 0x1, RZ, 0xc0, !PT
        \\IMAD R68, R68, 0x4, RZ
        \\IMAD R69, R67, 0x7, RZ
        \\IADD R118, R69, 0xe
        \\MOV R16, RZ
        \\MOV R17, RZ
        \\MOV R18, RZ
        \\MOV R19, RZ
        \\MOV R60, RZ
        \\
    ;
}

const block_start =
    \\LDG.E.U16.CONSTANT R61, desc[UR4][R40.64]
    \\LDG.E.U16.CONSTANT R62, desc[UR4][R42.64]
    \\HADD2.F32 R61, -RZ, R61.H0_H0
    \\HADD2.F32 R62, -RZ, R62.H0_H0
    \\FMUL R61, R61, R114
    \\FMUL R62, R62, R114
    \\LDG.E R72, desc[UR4][R46.64]
    \\LDG.E R73, desc[UR4][R48.64]
    \\IMAD.WIDE.U32 R112, R67, 0x1, R40
    \\IMAD.WIDE.U32 R116, R67, 0x1, R42
    \\
;

fn groupSource(comptime group: usize) []const u8 {
    @setEvalBranchQuota(100000);
    comptime var source: []const u8 = "";
    const offset = group * 8;
    inline for (0..2) |row| {
        const aux = 63 + row;
        const addr = 40 + 2 * row;
        const factor = 70 + row;
        source = source ++ std.fmt.comptimePrint(
            "LDG.E.U16.CONSTANT R{d}, desc[UR4][R{d}.64+0x{x}]\n" ++
            "LDG.E.U16.CONSTANT R65, desc[UR4][R{d}.64+0x{x}]\n" ++
            "IMAD R{d}, R65, 0x10000, R{d}\n" ++
            "SHF.R.U32.HI R{d}, RZ, 0x1c, R{d}\n" ++
            "IMAD R{d}, R{d}, 0x2, R115\n",
            .{aux,addr,offset+6,addr,offset+8,aux,aux,factor,aux,factor,factor});
    }
    // The MMA A fragment order is row0, row8, and then the second
    // sixteen channels of each row. Each codebook entry is eight bytes.
    inline for (0..4) |fragment| {
        const row = fragment % 2;
        const lower = 112 + row * 4;
        const aux = 63 + row;
        const sign_shift = if (fragment < 2) 69 else 118;
        const code_offset = offset + 2 + (if (fragment < 2) @as(usize,0) else 2);
        source = source ++ std.fmt.comptimePrint(
            "LDG.E.U8.CONSTANT R74, desc[UR4][R{d}.64+0x{x}]\n" ++
            "SHF.R.U32.HI R75, RZ, R{d}, R{d}\n" ++
            "LOP3.LUT R75, R75, 0x7f, RZ, 0xc0, !PT\n" ++
            "IMAD R74, R75, 0x100, R74\n" ++
            "IMAD R74, R74, 0x8, R68\n" ++
            "IMAD.WIDE.U32 R76, R74, 0x1, R14\n" ++
            "LDG.E.CONSTANT R{d}, desc[UR4][R76.64]\n",
            .{lower,code_offset,sign_shift,aux,8+fragment});
    }
    source = source ++ std.fmt.comptimePrint(
        "LDG.E R12, desc[UR4][R44.64+0x{x}]\n" ++
        "LDG.E R13, desc[UR4][R44.64+0x{x}]\n",
        .{group*32,group*32+16}) ++
        \\@P1 MOV R12, RZ
        \\@P1 MOV R13, RZ
        \\IMMA.16832.S8.S8 R20, R8.ROW, R12.COL, R16
        \\
    ;
    inline for (0..4) |i| {
        const dot = 20+i;
        const acc = 80+group*4+i;
        source = source ++ std.fmt.comptimePrint(
            "IMAD R{d}, R{d}, R{d}, RZ\n" ++
            "I2FP.F32.S32 R{d}, R{d}\n" ++
            "FMUL R{d}, R{d}, R{d}\n" ++
            "FMUL R{d}, R{d}, R{d}\n" ++
            "FADD R{d}, R{d}, R{d}\n",
            .{dot,dot,70+i/2,dot,dot,dot,61+i/2,dot,dot,72+i%2,dot,acc,acc,dot});
    }
    return source;
}

fn iq1SGroupSource(comptime group: usize) []const u8 {
    @setEvalBranchQuota(100000);
    comptime var source: []const u8 = "";
    inline for (0..2) |row| {
        const aux = 63 + row;
        const addr = 40 + 2 * row;
        const factor = 70 + row;
        source = source ++ std.fmt.comptimePrint(
            "LDG.E.U16.CONSTANT R{d}, desc[UR4][R{d}.64+0x{x}]\n" ++
            "SHF.R.U32.HI R{d}, RZ, 0xc, R{d}\n" ++
            "LOP3.LUT R{d}, R{d}, 0x7, RZ, 0xc0, !PT\n" ++
            "IMAD R{d}, R{d}, 0x2, R115\n",
            .{aux,addr,34+group*2,factor,aux,factor,factor,factor,factor});
    }
    inline for (0..4) |fragment| {
        const row = fragment % 2;
        const lower = 112 + row * 4;
        const aux = 63 + row;
        const upper_shift = if (fragment < 2) 69 else 118;
        const code_offset = group*4 + 2 + (if (fragment < 2) @as(usize,0) else 2);
        source = source ++ std.fmt.comptimePrint(
            "LDG.E.U8.CONSTANT R74, desc[UR4][R{d}.64+0x{x}]\n" ++
            "SHF.R.U32.HI R75, RZ, R{d}, R{d}\n" ++
            "LOP3.LUT R75, R75, 0x7, RZ, 0xc0, !PT\n" ++
            "IMAD R74, R75, 0x100, R74\n" ++
            "SHF.R.U32.HI R75, RZ, 0xf, R{d}\n" ++
            "IMAD R74, R75, 0x800, R74\n" ++
            "IMAD R74, R74, 0x8, R68\n" ++
            "IMAD.WIDE.U32 R76, R74, 0x1, R14\n" ++
            "LDG.E.CONSTANT R{d}, desc[UR4][R76.64]\n",
            .{lower,code_offset,upper_shift,aux,aux,8+fragment});
    }
    source = source ++ std.fmt.comptimePrint(
        "LDG.E R12, desc[UR4][R44.64+0x{x}]\n" ++
        "LDG.E R13, desc[UR4][R44.64+0x{x}]\n",
        .{group*32,group*32+16}) ++
        \\@P1 MOV R12, RZ
        \\@P1 MOV R13, RZ
        \\IMMA.16832.S8.S8 R20, R8.ROW, R12.COL, R16
        \\
    ;
    inline for (0..4) |i| {
        const dot = 20+i;
        const acc = 80+group*4+i;
        source = source ++ std.fmt.comptimePrint(
            "IMAD R{d}, R{d}, R{d}, RZ\n" ++
            "I2FP.F32.S32 R{d}, R{d}\n" ++
            "FMUL R{d}, R{d}, R{d}\n" ++
            "FMUL R{d}, R{d}, R{d}\n" ++
            "FADD R{d}, R{d}, R{d}\n",
            .{dot,dot,70+i/2,dot,dot,dot,61+i/2,dot,dot,72+i%2,dot,acc,acc,dot});
    }
    return source;
}

const advance =
    \\IMAD.WIDE.U32 R40, R115, 0x42, R40
    \\IMAD.WIDE.U32 R42, R115, 0x42, R42
    \\IMAD.WIDE.U32 R44, R115, 0x100, R44
    \\IMAD.WIDE.U32 R46, R115, 0x4, R46
    \\IMAD.WIDE.U32 R48, R115, 0x4, R48
    \\IADD R60, R60, 0x1
    \\ISETP.LT.U32.AND P0, PT, R60, R31, PT
    \\@P0 BRA `(block_loop)
    \\
;

pub const panel_targets = 8;
pub const panel_record_bytes = (2 + panel_targets) * 4;

fn replaceComptime(comptime source: []const u8, comptime from: []const u8, comptime to: []const u8) []const u8 {
    @setEvalBranchQuota(100000);
    const count = std.mem.count(u8, source, from);
    var result: [source.len - count * from.len + count * to.len]u8 = undefined;
    _ = std.mem.replace(u8, source, from, to, &result);
    const stored = result;
    return &stored;
}

fn projectionSource(comptime down: bool, comptime targets: usize, comptime format: iq.Format) []const u8 {
    @setEvalBranchQuota(1000000);
    const prologue = if (targets == 3) replaceComptime(
        setup,
        "R24, R28, 0x14, R24",
        std.fmt.comptimePrint("R24, R28, 0x{x}, R24", .{iq.union_record_bytes}),
    ) else replaceComptime(
        replaceComptime(setup, "R24, R28, 0x14, R24", "R24, R28, 0x28, R24"),
        "0x2, PT", "0x7, PT",
    );
    const base = if (format == .iq1_s) replaceComptime(prologue, "R59, R31, 0x42, RZ", "R59, R31, 0x32, RZ") else prologue;
    const inputs = if (format == .iq1_s)
        replaceComptime(replaceComptime(inputAddresses(down), "R69, R67, 0x7, RZ", "R69, R67, 0x3, RZ"), "R118, R69, 0xe", "R118, R69, 0x6")
    else inputAddresses(down);
    comptime var src: []const u8 = base ++ inputs;
    inline for (0..32) |i| src = src ++ std.fmt.comptimePrint("MOV R{d}, RZ\n", .{80+i});
    src = src ++ "block_loop:\n" ++ block_start;
    inline for (0..8) |i| src = src ++ (if (format == .iq1_s) iq1SGroupSource(i) else groupSource(i));
    src = src ++ (if (format == .iq1_s) replaceComptime(advance, "R115, 0x42, R4", "R115, 0x32, R4") else advance);
    inline for ([_]usize{1,2,4}) |step| {
        inline for (0..8/(step*2)) |pair| {
            inline for (0..4) |i| {
                const a = 80 + pair*step*2*4 + i;
                const b = a + step*4;
                src = src ++ std.fmt.comptimePrint("FADD R{d}, R{d}, R{d}\n", .{a,a,b});
            }
        }
    }
    return src ++ projectionStores();
}

fn projectionStores() []const u8 {
    return
        \\ISETP.LT.U32.AND P0, PT, R36, R29, PT
        \\@P0 STG.E desc[UR4][R50.64], R80
        \\@P0 STG.E desc[UR4][R50.64+0x20], R82
        \\ISETP.LT.U32.AND P0, PT, R37, R29, PT
        \\@P0 STG.E desc[UR4][R52.64], R81
        \\@P0 STG.E desc[UR4][R52.64+0x20], R83
        \\EXIT
        \\
    ;
}

fn addFragments(comptime dst: u8, comptime source: u8) []const u8 {
    comptime var code: []const u8 = "";
    inline for (0..4) |i| code = code ++ std.fmt.comptimePrint("FADD R{d}, R{d}, R{d}\n", .{dst+i,dst+i,source+i});
    return code;
}

/// One warp computes one of the eight independent 32-weight groups.
/// A CTA publishes the last FP32 accumulators together and its first warp
/// performs the scalar eight-lane tree in the original order.
fn parallelProjectionSource(comptime down: bool, comptime format: iq.Format) []const u8 {
    @setEvalBranchQuota(1000000);
    const panel = replaceComptime(replaceComptime(setup,"R24, R28, 0x14, R24","R24, R28, 0x28, R24"),"0x2, PT","0x7, PT");
    const shape = if (format == .iq1_s) replaceComptime(panel,"R59, R31, 0x42, RZ","R59, R31, 0x32, RZ") else panel;
    const prologue = replaceComptime(shape,"S2R R0, SR_TID.X\n",
        "S2R R0, SR_TID.X\nSHF.R.U32.HI R90, RZ, 0x5, R0\nLOP3.LUT R0, R0, 0x1f, RZ, 0xc0, !PT\n");
    const inputs = if (format == .iq1_s)
        replaceComptime(replaceComptime(inputAddresses(down),"R69, R67, 0x7, RZ","R69, R67, 0x3, RZ"),"R118, R69, 0xe","R118, R69, 0x6")
    else inputAddresses(down);
    const addresses = replaceComptime(block_start,
        "IMAD.WIDE.U32 R112, R67, 0x1, R40\nIMAD.WIDE.U32 R116, R67, 0x1, R42\n",
        std.fmt.comptimePrint(
            "IMAD R65, R90, 0x{x}, R67\nIMAD.WIDE.U32 R54, R65, 0x1, R40\nIMAD.WIDE.U32 R78, R65, 0x1, R42\n" ++
            "IMAD.WIDE.U32 R84, R90, 0x{x}, R40\nIMAD.WIDE.U32 R86, R90, 0x{x}, R42\nIMAD.WIDE.U32 R88, R90, 0x20, R44\n",
            .{if (format == .iq1_s) @as(u32,4) else 8,if (format == .iq1_s) @as(u32,2) else 8,if (format == .iq1_s) @as(u32,2) else 8}));
    comptime var body = if (format == .iq1_s) iq1SGroupSource(0) else groupSource(0);
    body = replaceComptime(body,"[R40.64+","[R84.64+");
    body = replaceComptime(body,"[R42.64+","[R86.64+");
    body = replaceComptime(body,"[R44.64+","[R88.64+");
    body = replaceComptime(body,"[R112.64+","[R54.64+");
    body = replaceComptime(body,"[R116.64+","[R78.64+");
    const step = if (format == .iq1_s) replaceComptime(advance,"R115, 0x42, R4","R115, 0x32, R4") else advance;
    const init = "MOV R80, RZ\nMOV R81, RZ\nMOV R82, RZ\nMOV R83, RZ\n";
    const reduce =
        \\IMAD R65, R90, 0x200, RZ
        \\IMAD R65, R0, 0x10, R65
        \\STS.128 [R65], R80
        \\BAR.SYNC.DEFER_BLOCKING 0x0
        \\ISETP.NE.U32.AND P0, PT, R90, RZ, PT
        \\@P0 EXIT
        \\LDS.128 R8, [R65+0x200]
        \\LDS.128 R12, [R65+0x400]
        \\LDS.128 R16, [R65+0x600]
        \\
    ++ addFragments(80,8) ++ addFragments(12,16) ++ addFragments(80,12) ++
        \\LDS.128 R8, [R65+0x800]
        \\LDS.128 R12, [R65+0xa00]
        \\LDS.128 R16, [R65+0xc00]
        \\LDS.128 R20, [R65+0xe00]
        \\
    ++ addFragments(8,12) ++ addFragments(16,20) ++ addFragments(8,16) ++ addFragments(80,8);
    const source = prologue ++ inputs ++ init ++ "block_loop:\n" ++ addresses ++ body ++ step ++ reduce ++ projectionStores();
    return replaceComptime(replaceComptime(replaceComptime(source,"R114","R91"),"R115","R92"),"R118","R93");
}

/// Same bindings and parameters as the scalar IQ2_XXS union projection.
/// The caller supplies 16-row-aligned model weights, one block per matrix
/// row tile and route record, and caller-owned assembly storage.
pub fn iq2UnionIn(storage: []align(16) u8, code: []align(16) u8, comptime down: bool) !gpu.Binary {
    return iq2UnionPanelIn(storage, code, down, 3);
}

pub fn iq2UnionPanelIn(storage: []align(16) u8, code: []align(16) u8, comptime down: bool, comptime targets: usize) !gpu.Binary {
    return unionPanelIn(storage, code, down, targets, .iq2_xxs, false);
}

pub fn iq1SUnionPanelIn(storage: []align(16) u8, code: []align(16) u8, comptime down: bool) !gpu.Binary {
    return unionPanelIn(storage, code, down, panel_targets, .iq1_s, false);
}

pub fn unionParallelIn(storage: []align(16) u8, code: []align(16) u8, comptime down: bool, comptime format: iq.Format) !gpu.Binary {
    comptime std.debug.assert(format == .iq1_s or format == .iq2_xxs);
    return unionPanelIn(storage, code, down, panel_targets, format, true);
}

fn unionPanelIn(storage: []align(16) u8, code: []align(16) u8, comptime down: bool, comptime targets: usize, comptime format: iq.Format, comptime parallel: bool) !gpu.Binary {
    comptime std.debug.assert(targets == 3 or targets == panel_targets);
    const Work = nvidia.sm120_asm.Work;
    if (storage.len < @sizeOf(Work) or code.len % @sizeOf(u64) != 0) return error.AssemblyStorage;
    const work: *Work = @ptrCast(storage.ptr);
    work.* = .{};
    const words: []u64 = @alignCast(std.mem.bytesAsSlice(u64, code));
    const source = comptime if (parallel) parallelProjectionSource(down, format) else projectionSource(down, targets, format);
    const assembled = try nvidia.sm120_asm.assemble(source, words, work);
    return .{
        .target = .sm_120, .code = std.mem.sliceAsBytes(assembled.code),
        .regs = assembled.registers, .shared_bytes = if (parallel) 8 * 32 * 16 else 0,
        .group = .{if (parallel) 256 else 32,1,1},
        .bindings = 7, .param_words = 4, .writes = 1 << 5,
    };
}

test "IQ2 union tensor fragments assemble for gate and down projections" {
    const Store = struct {
        var work: nvidia.sm120_asm.Work align(16) = undefined;
        var code: [512 << 10]u8 align(16) = undefined;
    };
    inline for (.{3,panel_targets}) |targets| {
        inline for (.{false,true}) |down| {
            const binary = try iq2UnionPanelIn(std.mem.asBytes(&Store.work), &Store.code, down, targets);
            try std.testing.expect(binary.code.len > 0);
            try std.testing.expectEqual(@as(u8, 7), binary.bindings);
            try std.testing.expectEqual(@as(u8,4), binary.param_words);
        }
    }
}


test "IQ2 MMA expert projection matches scalar lane order on SM120" {
    try checkMmaProjection(3, .iq2_xxs, false);
    try checkMmaProjection(panel_targets, .iq2_xxs, false);
    try checkMmaProjection(panel_targets, .iq1_s, false);
}

test "parallel IQ expert MMA preserves scalar reductions across eight warps" {
    try checkMmaProjection(panel_targets, .iq2_xxs, true);
    try checkMmaProjection(panel_targets, .iq1_s, true);
}

fn checkMmaProjection(comptime targets: usize, comptime format: iq.Format, comptime parallel: bool) !void {
    const quant = @import("quantized_linear");
    const rows = 16;
    const blocks = 3;
    const plane_offset = 16;
    const stride = comptime plane_offset + rows * blocks * format.rawBytes();
    const Memory = struct {
        var assembler: nvidia.sm120_asm.Work align(16) = undefined;
        var code: [512 << 10]u8 align(16) = undefined;
        var instructions: [16384]gpu.kir.Inst = undefined;
        var types: [16384]gpu.kir.Ty = undefined;
        var interpreter: [8 << 20]u8 align(64) = undefined;
        var arena: [16 << 20]u8 align(4096) = undefined;
        var gpu_view: [16 << 20]u8 align(4096) = undefined;
        var emu_work: nvidia.sm120_emu.Work = undefined;
        var emulator: gpu.nvidia_device.Emu = undefined;
        var table: [32768]u64 align(16) = undefined;
    };
    var weights: [2 * stride]u8 align(16) = @splat(0);
    for (0..2) |expert| for (0..rows * blocks) |block| {
        const base = expert * stride + plane_offset + block * format.rawBytes();
        const value: f16 = @floatCast(@as(f32, @floatFromInt((block + expert) % 7 + 1)) * 0.125);
        std.mem.writeInt(u16, weights[base..][0..2], @bitCast(value), .little);
        for (0..8) |group| {
            if (format == .iq1_s) {
                const at = base + 2 + group*4;
                for (0..4) |i| weights[at+i] = @truncate((expert+7)*31+block*13+group*17+i*53);
                var high: u16 = @as(u16,@intCast((block+group+expert)%8)) << 12;
                high |= @as(u16,@intCast((group+block)%2)) << 15;
                for (0..4) |i| high |= @as(u16,@intCast((expert*53+block*41+group*7+i*23)%8)) << @as(u4,@intCast(i*3));
                std.mem.writeInt(u16,weights[base+34+group*2..][0..2],high,.little);
                continue;
            }
            const at = base + 2 + group * 8;
            for (0..4) |i| weights[at+i] = @truncate((expert+7) * 31 + block * 13 + group * 17 + i * 53);
            var aux: u32 = @as(u32, @intCast((block + group + expert) % 16)) << 28;
            for (0..4) |i| {
                const sign: u32 = @intCast((expert * 53 + block * 41 + group * 7 + i * 23) % 128);
                aux |= sign << @as(u5, @intCast(i*7));
            }
            std.mem.writeInt(u32, weights[at+4..][0..4], aux, .little);
        }
    };
    const output_rows = 2*targets;
    var activation: [output_rows*blocks*256]i8 align(16) = undefined;
    for (&activation, 0..) |*value, i| value.* = @intCast(@as(i32, @intCast((i * 29 + i / 13) % 251)) - 125);
    var scales: [output_rows*blocks]f32 align(16) = undefined;
    for (&scales, 0..) |*value, i| value.* = @as(f32, @floatFromInt(i+3)) / 103.0;
    var sums: [1]u32 = .{0};
    var map: [4][if (targets == 3) iq.union_record_bytes / 4 else targets + 2]u32 align(16) = @splat(@splat(0));
    var scalar_map: [12][iq.union_record_bytes / 4]u32 align(16) = @splat(@splat(0));
    var scalar_records: u32 = 0;
    var selected: usize = 0;
    for ([_]usize{targets,targets-1,1},0..) |count, record| {
        const slot: u32 = if (record == 0) 0 else 1;
        map[record][0] = slot;
        map[record][1] = @intCast(count);
        for (0..count) |i| {
            const target: u32 = @intCast((((selected*3+1) % output_rows) << 16) | ((selected*5) % output_rows));
            map[record][2+i] = target;
            if (i%3 == 0) {
                scalar_map[scalar_records][0] = slot;
                scalar_map[scalar_records][1] = @intCast(@min(3,count-i));
                scalar_records += 1;
            }
            scalar_map[scalar_records-1][2+i%3] = target;
            selected += 1;
        }
    }
    map[3][0] = 0xffffffff;
    try quant.packIqCodebook(if (format == .iq1_s) .iq1 else .iq2_xxs, if (format == .iq1_s) Memory.table[0..4096] else &Memory.table);
    const caps = gpu.interp_caps;
    const storage: gpu.kir.Storage = .{.insts=&Memory.instructions,.tys=&Memory.types};
    var trap: gpu.interp.Trap = .{};
    inline for (.{false,true}) |down| {
        var expected: [rows*output_rows]u32 align(16) = @splat(0x7fc00000);
        var actual: [rows*output_rows]u32 align(16) = @splat(0x7fc00000);
        const kernel = try iq.matrixExpertUnion(storage,caps,format,down);
        var interpreter = gpu.Work.init(&Memory.interpreter);
        _ = try gpu.interp.runKernel(&kernel,caps,.{1,scalar_records,1},&.{
            &weights,std.mem.asBytes(&activation),std.mem.asBytes(&scales),std.mem.asBytes(&sums),
            std.mem.asBytes(&Memory.table),std.mem.asBytes(&expected),std.mem.asBytes(&scalar_map),
        },&.{rows,blocks,stride,plane_offset},&interpreter,&trap);
        gpu.nvidia_device.Emu.init(&Memory.emulator,&Memory.arena,&Memory.gpu_view,&Memory.emu_work);
        const dev = Memory.emulator.device();
        defer Memory.emulator.adapter.release();
        const binary = try unionPanelIn(std.mem.asBytes(&Memory.assembler),&Memory.code,down,targets,format,parallel);
        const program = try dev.load(&binary);
        defer dev.unload(&program);
        const inputs: [7][]const u8 = .{
            &weights,std.mem.asBytes(&activation),std.mem.asBytes(&scales),std.mem.asBytes(&sums),
            std.mem.asBytes(&Memory.table),std.mem.asBytes(&actual),std.mem.asBytes(&map),
        };
        var buffers: [7]gpu.Buffer = @splat(.{});
        defer for (buffers) |buffer| if (buffer.gpu != 0) dev.free(buffer);
        for (inputs,&buffers) |input,*buffer| {
            buffer.* = try dev.alloc(input.len,.host);
            @memcpy(buffer.cpu[0..input.len],input);
            dev.toDevice(buffer.*,0,input.len);
        }
        dev.runWait(&.{.{.prog=&program,.groups=.{1,map.len,1},.buffers=&buffers,.params=&.{rows,blocks,stride,plane_offset}}},2_000_000) catch |err| {
            var message: [512]u8 = undefined;
            std.debug.print("IQ2 MMA emulation failed: {s}\n",.{Memory.emulator.explain(&message)});
            return err;
        };
        dev.fromDevice(buffers[5],0,@sizeOf(@TypeOf(actual)));
        @memcpy(std.mem.asBytes(&actual),buffers[5].cpu[0..@sizeOf(@TypeOf(actual))]);
        try std.testing.expectEqualSlices(u32,&expected,&actual);
    }
}

