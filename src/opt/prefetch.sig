//! `@prefetch` and `__builtin_prefetch`: the instruction that each processor has for it. It is only
//! a hint: a processor without one runs the program as well, and nothing is written then.

const std = @import("std");

/// As `std.Target` and the assembler name them.
pub const Arch = enum {
    x86,
    x86_64,
    aarch64,
    aarch64be,
    arm,
    armeb,
    thumb,
    thumbeb,
    riscv32,
    riscv32be,
    riscv64,
    riscv64be,
    powerpc,
    powerpcle,
    powerpc64,
    powerpc64le,
    mips,
    mipsel,
    mips64,
    mips64el,
    mipsr6,
    mipsr6el,
    mips64r6,
    mips64r6el,
    loongarch64,
    s390x,
    sparc64,
    /// Only processors with the instructions of V9.
    sparc,
};

pub const How = packed struct(u4) {
    write: bool = false,
    instruction: bool = false,
    /// 0: used once; 3: used again and again.
    locality: u2 = 3,

    /// The operand of ARM64's `prfm`.
    pub fn arm64(how: How) ?u5 {
        if (how.write and how.instruction) return null;
        const kind: u5 = if (how.write) 2 else @intFromBool(how.instruction);
        // The first, second or third cache; "stream" for what is used once.
        const place: u5 = if (how.locality == 0) 1 else 2 * @as(u5, 3 - how.locality);
        return (kind << 3) | place;
    }
};

/// The register that C and C++ take, by its number and its name.
pub fn register(arch: Arch) struct { u5, []const u8 } {
    return switch (arch) {
        .x86 => .{ 0, "%eax" },
        .x86_64 => .{ 7, "%rdi" },
        .aarch64, .aarch64be => .{ 0, "x0" },
        .arm, .armeb, .thumb, .thumbeb => .{ 0, "r0" },
        .riscv32, .riscv32be, .riscv64, .riscv64be => .{ 10, "x10" },
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => .{ 3, "3" },
        .mips, .mipsel, .mips64, .mips64el, .mipsr6, .mipsr6el, .mips64r6, .mips64r6el => .{ 4, "$4" },
        .loongarch64 => .{ 4, "$r4" },
        .s390x => .{ 2, "%r2" },
        .sparc64, .sparc => .{ 8, "%o0" },
    };
}

/// One instruction, without the end of the line. `address` is the register that has it, as the
/// assembler wants registers, with its sign.
pub fn text(buffer: []u8, arch: Arch, how: How, address: []const u8) error{NoSpaceLeft}!?[]const u8 {
    if (how.write and how.instruction) return null;
    // Those that can only ask for data.
    if (how.instruction) switch (arch) {
        .arm, .armeb, .thumb, .thumbeb, .aarch64, .aarch64be, .riscv32, .riscv32be, .riscv64, .riscv64be => {},
        else => return null,
    };
    const w = how.write;
    return switch (arch) {
        .x86, .x86_64 => try std.mem.print(buffer, "prefetch{s} ({s})", .{ @as([]const u8, switch (how.locality) {
            0 => "nta",
            1 => "t2",
            2 => "t1",
            3 => "t0",
        }), address }),
        .aarch64, .aarch64be => try std.mem.print(buffer, "prfm #{d}, [{s}]", .{ how.arm64().?, address }),
        // `pldw` is only for processors that share memory with others: reading is asked for instead.
        .arm, .armeb, .thumb, .thumbeb => try std.mem.print(buffer, "{s} [{s}]", .{ @as([]const u8, if (how.instruction) "pli" else "pld"), address }),
        // prefetch.i, prefetch.r and prefetch.w.
        .riscv32, .riscv32be, .riscv64, .riscv64be => try std.mem.print(buffer, "ori x0, {s}, {d}", .{ address, @as(u32, if (how.instruction) 0 else if (w) 3 else 1) }),
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => try std.mem.print(buffer, "{s} 0, {s}", .{ @as([]const u8, if (w) "dcbtst" else "dcbt"), address }),
        .mips, .mipsel, .mips64, .mips64el, .mipsr6, .mipsr6el, .mips64r6, .mips64r6el => try std.mem.print(buffer, "pref {d}, 0({s})", .{ @intFromBool(w), address }),
        .loongarch64 => try std.mem.print(buffer, "preld {d}, {s}, 0", .{ @as(u32, if (w) 8 else 0), address }),
        .s390x => try std.mem.print(buffer, "pfd {d}, 0({s})", .{ @as(u32, if (w) 2 else 1), address }),
        // For many uses, or for one.
        .sparc64, .sparc => try std.mem.print(buffer, "prefetch [{s}], {d}", .{ address, 2 * @as(u32, @intFromBool(w)) + @intFromBool(how.locality == 0) }),
    };
}

/// The same as a line of assembly for C and C++, with the address in `register`. Null: `arch` has no
/// such instruction. `arch`: any enum with these names.
pub fn line(buffer: []u8, arch: anytype, how: How) error{NoSpaceLeft}!?struct { u5, []const u8 } {
    const a = std.meta.stringToEnum(Arch, @tagName(arch)) orelse return null;
    const r = register(a);
    var one: [64]u8 = undefined;
    const x = try text(&one, a, how, r[1]) orelse return null;
    return .{ r[0], try std.mem.print(buffer, "\t{s}\n", .{x}) };
}

test "the instructions" {
    var buffer: [64]u8 = undefined;
    const Case = struct { Arch, How, []const u8, []const u8 };
    for ([_]Case{
        .{ .x86_64, .{ .locality = 1 }, "%rax", "prefetcht2 (%rax)" },
        .{ .aarch64, .{ .write = true }, "x3", "prfm #16, [x3]" },
        .{ .thumb, .{}, "r2", "pld [r2]" },
        .{ .riscv64, .{ .write = true }, "x10", "ori x0, x10, 3" },
        .{ .powerpc64le, .{}, "4", "dcbt 0, 4" },
        .{ .mipsel, .{ .write = true }, "$4", "pref 1, 0($4)" },
        .{ .loongarch64, .{}, "$r4", "preld 0, $r4, 0" },
        .{ .s390x, .{}, "%r2", "pfd 1, 0(%r2)" },
        .{ .sparc64, .{ .write = true, .locality = 0 }, "%o0", "prefetch [%o0], 3" },
    }) |x| try std.testing.expectEqualStrings(x[3], (try text(&buffer, x[0], x[1], x[2])).?);
    try std.testing.expectEqual(null, try text(&buffer, .s390x, .{ .instruction = true }, "%r2"));
    // pldl1keep, pldl3keep, pldl1strm, plil1keep and pstl2keep.
    for ([_]How{ .{}, .{ .locality = 1 }, .{ .locality = 0 }, .{ .instruction = true }, .{ .write = true, .locality = 2 } }, [_]u5{ 0, 4, 1, 8, 18 }) |how, n|
        try std.testing.expectEqual(n, how.arm64().?);
    const x = (try line(&buffer, .mips64, .{})).?;
    try std.testing.expectEqual(4, x[0]);
    try std.testing.expectEqualStrings("\tpref 0, 0($4)\n", x[1]);
    try std.testing.expectEqual(null, try line(&buffer, .m68k, .{}));
}
