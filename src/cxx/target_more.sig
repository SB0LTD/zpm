//! @zpm/cxx: facts about the processors besides x86-64 and ARM64, and the macros they all have.
//! What depends on the model of a processor is added by whoever knows it.

const std = @import("std");
const target = @import("target.sig");

const Target = target.Target;
const W = std.Io.Writer;

/// The processor changes 8 bytes at once, or the system's library does it for it.
pub fn wideAtomics(t: Target) bool {
    return switch (t.arch) {
        .riscv32, .loongarch32, .mips, .mipsel, .powerpc, .sparc, .m68k, .avr => false,
        else => true,
    };
}

/// The largest alignment of any type without attributes.
pub fn biggestAlign(t: Target) u32 {
    return switch (t.arch) {
        .avr => 1,
        .arm, .thumb, .mips, .mipsel, .s390x, .sparc, .bpfel, .bpfeb => 8,
        .m68k => 2,
        else => 16,
    };
}

/// What `operator new` without an alignment gives: what malloc of the system promises.
pub fn newAlign(t: Target) u32 {
    if (t.arch == .avr) return 2;
    if (t.arch.isWasm()) return 16;
    if (t.word() == 8) return 16;
    return if (t.arch == .riscv32 and t.libc == .musl) 16 else 8;
}

/// How far apart two threads should have what each of them writes, and how much is surely together.
pub fn cacheLines(t: Target) [2]u32 {
    return switch (t.arch) {
        .aarch64 => .{ if (t.os == .macos) 128 else 256, 64 },
        .mips, .mipsel, .mips64, .mips64el, .m68k, .powerpc, .sparc, .sparc64 => .{ 32, 32 },
        .powerpc64, .powerpc64le => .{ 128, 128 },
        .s390x => .{ 256, 256 },
        else => .{ 64, 64 },
    };
}

fn ones(w: *W, names: []const []const u8) W.Error!void {
    for (names) |n| try w.print("#define {s} 1\n", .{n});
}

/// The macros that say which processor it is.
pub fn predefined(t: Target, w: *W) W.Error!void {
    switch (t.arch) {
        .x86_64, .aarch64 => {},
        .x86 => {
            try ones(w, &.{ "__i386", "__i386__", "i386", "__MMX__", "__SSE__", "__SSE2__", "__FXSR__", "__SSE_MATH__", "__SSE2_MATH__", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_8" });
            if (!t.msvc()) try w.writeAll("#define __SIZEOF_FLOAT128__ 16\n#define __FLOAT128__ 1\n");
            try ones(w, &.{ "__code_model_small__", "__NO_MATH_INLINES" });
        },
        .arm, .thumb => {
            try ones(w, &.{ "__arm__", "__arm", "__ARM_32BIT_STATE", "__APCS_32__", "__VFP_FP__", "__ARM_EABI__", "__ARM_PCS", "__ARM_FP16_ARGS", "__ARM_FP16_FORMAT_IEEE", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_8" });
            if (t.arch == .thumb) try ones(w, &.{ "__thumb__", "__thumb2__" });
            try ones(w, if (t.big) &.{ "__ARMEB__", "__ARM_BIG_ENDIAN" } else &.{"__ARMEL__"});
            if (t.big and t.arch == .thumb) try ones(w, &.{"__THUMBEB__"});
            try w.writeAll("#define __ARM_ACLE 200\n#define __ARM_SIZEOF_MINIMAL_ENUM 4\n#define __ARM_SIZEOF_WCHAR_T 4\n");
        },
        .riscv64, .riscv32 => {
            try w.print("#define __riscv 1\n#define __riscv_xlen {d}\n", .{t.word() * 8});
            try ones(w, &.{"__riscv_arch_test"});
            try ones(w, &.{"__riscv_cmodel_medany"});
        },
        .loongarch64 => {
            try ones(w, &.{ "__loongarch__", "__loongarch64", "__loongarch_lp64", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_8" });
            try w.writeAll("#define __loongarch_grlen 64\n#define __loongarch_arch \"loongarch64\"\n#define __loongarch_tune \"loongarch64\"\n");
        },
        .loongarch32 => {
            try ones(w, &.{ "__loongarch__", "__loongarch32", "__loongarch_ilp32", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4" });
            try w.writeAll("#define __loongarch_grlen 32\n#define __loongarch_arch \"la32v1.0\"\n#define __loongarch_tune \"la32v1.0\"\n");
        },
        .bpfel, .bpfeb => try ones(w, &.{ "__bpf__", "__BPF__" }),
        .avr => try w.writeAll("#define AVR 1\n#define __AVR 1\n#define __AVR__ 1\n"),
        .wasm32, .wasm64 => try ones(w, if (t.arch == .wasm64) &.{ "__wasm64", "__wasm64__" } else &.{ "__wasm32", "__wasm32__" }),
        .mips, .mipsel, .mips64, .mips64el => {
            try ones(w, &.{ "__mips__", "_mips", "mips" });
            try ones(w, if (t.isBig()) &.{ "_MIPSEB", "__MIPSEB", "__MIPSEB__", "MIPSEB" } else &.{ "_MIPSEL", "__MIPSEL", "__MIPSEL__", "MIPSEL" });
            if (t.word() == 8) {
                try w.writeAll("#define __mips 64\n#define __mips64 1\n#define __mips64__ 1\n#define __mips_n64 1\n#define _ABI64 3\n#define _MIPS_SIM _ABI64\n#define _MIPS_ISA _MIPS_ISA_MIPS64\n#define _MIPS_SZPTR 64\n#define _MIPS_SZLONG 64\n");
            } else {
                try w.writeAll("#define __mips 32\n#define __mips_o32 1\n#define _ABIO32 1\n#define _MIPS_SIM _ABIO32\n#define _MIPS_ISA _MIPS_ISA_MIPS32\n#define _MIPS_SZPTR 32\n#define _MIPS_SZLONG 32\n");
            }
            try w.writeAll("#define _MIPS_SZINT 32\n");
        },
        .powerpc, .powerpc64, .powerpc64le => {
            try ones(w, &.{ "__ppc__", "__PPC__", "_ARCH_PPC", "__powerpc__", "__POWERPC__" });
            if (t.arch != .powerpc) {
                try ones(w, &.{ "_ARCH_PPC64", "__powerpc64__", "__PPC64__", "__ppc64__" });
                try w.writeAll(if (t.elfv1) "#define _CALL_ELF 1\n" else "#define _CALL_ELF 2\n");
            } else try ones(w, &.{"_CALL_SYSV"});
            try ones(w, if (t.isBig()) &.{"_BIG_ENDIAN"} else &.{"_LITTLE_ENDIAN"});
            // As GCC: only there everything has the registers for it.
            if (t.arch == .powerpc64le) try w.writeAll("#define __SIZEOF_FLOAT128__ 16\n#define __FLOAT128__ 1\n#define __ieee128 __float128\n");
            try ones(w, &.{ "__HAVE_BSWAP__", "__NATURAL_ALIGNMENT__" });
            if (t.twoDoubles()) try w.writeAll("#define __SIZEOF_IBM128__ 16\n#define __ibm128 long double\n");
        },
        .s390x => try ones(w, &.{ "__s390__", "__s390x__", "__zarch__" }),
        .sparc, .sparc64 => {
            try ones(w, &.{ "__sparc__", "__sparc", "sparc" });
            if (t.arch == .sparc64) try ones(w, &.{ "__sparcv9", "__sparcv9__", "__sparc_v9__", "__sparc64__", "__arch64__" });
        },
        .m68k => try ones(w, &.{ "__m68k__", "__mc68000__", "__mc68000", "mc68000", "__HAVE_68881__" }),
    }
    if (t.arch.isWasm()) try ones(w, &.{ "__wasm", "__wasm__", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_8" });
}

test "macros of all processors" {
    var buf: [40 << 10]u8 = undefined;
    for (std.enums.values(Target.Arch)) |arch| {
        const t: Target = .{ .arch = arch };
        var w: W = .fixed(&buf);
        try target.predefined(t, .{}, &w);
        const s = w.buffered();
        const has = struct {
            fn inside(text: []const u8, line: []const u8) bool {
                return std.mem.indexOf(u8, text, line) != null;
            }
        }.inside;
        try std.testing.expect(has(s, if (t.word() == 8) "#define __SIZEOF_POINTER__ 8\n" else if (arch == .avr) "#define __SIZEOF_POINTER__ 2\n" else "#define __SIZEOF_POINTER__ 4\n"));
        try std.testing.expect(has(s, if (t.word() == 8) "#define __LONG_MAX__ 9223372036854775807L\n" else "#define __LONG_MAX__ 2147483647L\n"));
        try std.testing.expectEqual(t.word() == 8, has(s, "#define __LP64__ 1\n"));
        try std.testing.expectEqual(t.isBig(), has(s, "#define __BIG_ENDIAN__ 1\n"));
        try std.testing.expectEqual(!t.charSigned(), has(s, "#define __CHAR_UNSIGNED__ 1\n"));
        // A macro is there once.
        var lines = std.mem.splitScalar(u8, s, '\n');
        var at: usize = 0;
        while (lines.next()) |line| {
            at += line.len + 1;
            const name = std.mem.sliceTo(std.mem.cutPrefix(u8, line, "#define ") orelse continue, ' ');
            var name_buf: [100]u8 = undefined;
            const again = try std.fmt.bufPrint(&name_buf, "#define {s} ", .{name});
            try std.testing.expect(std.mem.indexOfPos(u8, s, @min(at, s.len), again) == null);
        }
    }
    for ([_]Target{ .{ .arch = .aarch64, .big = true }, .{ .arch = .arm, .big = true }, .{ .arch = .riscv32, .big = true } }) |t| {
        var w: W = .fixed(&buf);
        try target.predefined(t, .{}, &w);
        const s = w.buffered();
        try std.testing.expect(std.mem.indexOf(u8, s, "#define __BYTE_ORDER__ __ORDER_BIG_ENDIAN__\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "__ARM_NEON") == null and std.mem.indexOf(u8, s, "ARMEL__") == null);
        try std.testing.expectEqual(t.arch == .aarch64, std.mem.indexOf(u8, s, "#define __AARCH64EB__ 1\n") != null);
        try std.testing.expectEqual(t.arch == .arm, std.mem.indexOf(u8, s, "#define __ARMEB__ 1\n") != null);
    }
    const thirty_two: Target = .{ .arch = .x86 };
    try std.testing.expectEqual(@as(u32, 12), thirty_two.longDoubleSize().size);
    try std.testing.expectEqual(@as(u32, 4), thirty_two.wideAlign());
    try std.testing.expectEqual(@as(u32, 12), (Target{ .arch = .m68k }).longDoubleSize().size);
    try std.testing.expectEqual(@as(u32, 8), (Target{ .arch = .s390x }).longDoubleSize().alignment);
    try std.testing.expectEqual(@as(u32, 16), (Target{ .arch = .sparc }).longDoubleSize().size);
    try std.testing.expectEqual(@as(u32, 8), (Target{ .arch = .sparc }).longDoubleSize().alignment);
    try std.testing.expectEqual(Target.Word.int, thirty_two.sizeWord());
    try std.testing.expectEqual(Target.Word.long, (Target{ .arch = .wasm32 }).sizeWord());
    const small: Target = .{ .arch = .avr, .system = .none };
    try std.testing.expect(small.intSize() == 2 and small.longSize() == 4 and small.doubleSize() == 4 and small.longDoubleBits() == 32 and small.wcharSize() == 2);
    try std.testing.expectEqual(Target.Word.long, (Target{ .arch = .bpfel }).sizeWord());
    try std.testing.expectEqual(Target.Word.long, (Target{ .arch = .wasm64 }).sizeWord());
    try std.testing.expect(!(Target{ .arch = .arm }).wcharSigned() and (Target{ .arch = .riscv64 }).wcharSigned());
}
