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
