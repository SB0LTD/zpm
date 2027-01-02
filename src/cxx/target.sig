//! @zpm/cxx: the machine compiled for (sizes, alignments), and its predefined macros.

const std = @import("std");
const features = @import("features.sig");
const language = @import("language.sig");
const more = @import("target_more.sig");
const systems = @import("systems.sig");

pub const Target = struct {
    arch: Arch = .x86_64,
    os: Os = .linux,
    /// Of Linux the library. On Windows `msvc` asks for Microsoft's C++ ABI instead of MinGW's.
    libc: Libc = .gnu,
    /// Which one of the family that `os` names.
    system: systems.System = .usual,
    /// The bits long double means, where a system has another one than its processor's usual one.
    long_double: u8 = 0,
    /// PowerPC: a `long double` of 128 bits is IEEE's and not two of `double`.
    ieee_long_double: bool = false,
    /// ARM, ARM64 and RISC-V with the highest byte first. The other processors that can do so have an
    /// `Arch` of their own for it.
    big: bool = false,
    /// PowerPC with 64 bits: the address of a function is that of a description of it.
    elfv1: bool = false,
    /// -fshort-wchar: wchar_t is an unsigned short.
    short_wchar: bool = false,
    /// The oldest macOS the program is for: major, minor and patch, 8 bits for each of the last two. 0: not
    /// known, and then nothing is newer.
    oldest: u32 = 0,
    /// SPARC V8: nothing changes memory at once that several threads share. The library has locks.
    locks: bool = false,

    pub const Arch = enum {
        x86_64,
        aarch64,
        x86,
        arm,
        thumb,
        riscv64,
        riscv32,
        loongarch64,
        loongarch32,
        wasm32,
        mips,
        mipsel,
        mips64,
        mips64el,
        powerpc,
        powerpc64,
        powerpc64le,
        s390x,
        sparc,
        sparc64,
        m68k,
        wasm64,
        bpfel,
        bpfeb,
        avr,

        pub fn isWasm(a: Arch) bool {
            return a == .wasm32 or a == .wasm64;
        }
        pub fn isBpf(a: Arch) bool {
            return a == .bpfel or a == .bpfeb;
        }
        pub fn isArm(a: Arch) bool {
            return a == .arm or a == .thumb;
        }
        pub fn isMips(a: Arch) bool {
            return a == .mips or a == .mipsel or a == .mips64 or a == .mips64el;
        }
        pub fn isPpc(a: Arch) bool {
            return a == .powerpc or a == .powerpc64 or a == .powerpc64le;
        }
        pub fn isBig(a: Arch) bool {
            return switch (a) {
                .mips, .mips64, .powerpc, .powerpc64, .s390x, .sparc, .sparc64, .m68k, .bpfeb => true,
                else => false,
            };
        }
        /// Bytes of a pointer.
        pub fn word(a: Arch) u32 {
            return switch (a) {
                .x86, .arm, .thumb, .riscv32, .loongarch32, .wasm32, .mips, .mipsel, .powerpc, .sparc, .m68k => 4,
                .avr => 2,
                else => 8,
            };
        }
    };
    pub const Os = enum { linux, macos, windows };
    pub const Libc = enum { gnu, musl, msvc };

    /// The classes, names, vtables and calls of Visual C++ (ms_*.sig).
    pub fn msvc(t: Target) bool {
        return t.os == .windows and t.libc == .msvc;
    }
    /// 32-bit x86 has conventions for calls that are a part of a function's type.
    pub fn hasConventions(t: Target) bool {
        return t.arch == .x86;
    }

    pub fn isBig(t: Target) bool {
        return t.big or t.arch.isBig();
    }
    /// The assembler has an underscore in front of every name of C that the front end does not put
    /// there itself.
    pub fn isPrefixed(t: Target) bool {
        return t.os == .macos or (t.os == .windows and t.arch == .x86 and !t.msvc());
    }
    /// Bytes of a pointer, of `size_t` and of a pointer to a member that is no function.
    pub fn word(t: Target) u32 {
        return t.arch.word();
    }
    pub fn longSize(t: Target) u32 {
        return if (t.os == .windows) 4 else @max(4, t.word());
    }
    /// Bytes of `int`; what is smaller becomes one in calculations.
    pub fn intSize(t: Target) u32 {
        return if (t.arch == .avr) 2 else 4;
    }
    pub fn doubleSize(t: Target) u32 {
        return if (t.arch == .avr) 4 else 8;
    }
    /// The most that a number or a pointer is aligned by because of its type.
    pub fn plainAlign(t: Target) u32 {
        return switch (t.arch) {
            .avr => 1,
            .m68k => 2,
            .s390x, .sparc => 8,
            else => 16,
        };
    }
    pub const Word = enum { int, long, llong };
    /// Which type `size_t` and `ptrdiff_t` are.
    pub fn sizeWord(t: Target) Word {
        if (t.word() < 8) return if (t.arch == .wasm32 or systems.longWords(t)) .long else .int;
        return if (t.os == .windows) .llong else .long;
    }
    /// `long long` and `double`; the others are aligned by their size.
    pub fn wideAlign(t: Target) u32 {
        return switch (t.arch) {
            .x86 => if (t.os == .windows) 8 else 4,
            .avr => 1,
            .m68k => 2,
            else => 8,
        };
    }
    pub fn hasInt128(t: Target) bool {
        return t.word() == 8 or t.arch.isWasm();
    }
    /// The largest alignment a vector has because of its type.
    pub fn vectorAlign(t: Target) u32 {
        return if (t.arch.isArm()) 8 else if (t.arch == .avr) 1 else 1 << 15;
    }
    /// The largest number of bytes for which _Atomic asks for an alignment by the size.
    pub fn atomicAlign(t: Target) u32 {
        if (t.arch == .avr) return 0;
        return if (t.word() == 8 or t.arch == .riscv32) 16 else 8;
    }
    /// Of _BitInt with more than 64 bits, and the most for the smaller ones.
    pub fn bitIntAlign(t: Target) [2]u32 {
        return switch (t.arch) {
            .x86_64 => .{ 8, 8 },
            .x86 => .{ 4, 4 },
            .avr => .{ 1, 1 },
            .aarch64, .riscv64, .loongarch64 => .{ 16, 8 },
            else => .{ 8, 8 },
        };
    }
    /// Bit-fields without a name count for the alignment of their class as well.
    pub fn namelessBits(t: Target) bool {
        return (t.arch == .aarch64 and t.os == .linux) or t.arch.isArm();
    }
    /// The ARM EABI's changes to the Itanium C++ ABI.
    pub fn eabi(t: Target) bool {
        return t.arch.isArm();
    }
    /// The variable that guards a static one has 32 bits, of which the lowest counts.
    pub fn armGuards(t: Target) bool {
        return t.arch.isArm() or t.arch.isWasm();
    }
    /// A pointer to a member function has its "virtual" bit in the adjustment, not in the address.
    pub fn armMembers(t: Target) bool {
        return t.arch == .aarch64 or t.arch.isArm() or t.arch.isMips() or t.arch.isWasm();
    }
    pub fn wcharSize(t: Target) u32 {
        return if (t.short_wchar or t.os == .windows or t.system == .playstation or t.arch == .avr) 2 else 4;
    }
    /// wchar_t has a sign.
    pub fn wcharSigned(t: Target) bool {
        if (t.short_wchar) return false;
        if (systems.wcharSigned(t)) |x| return x;
        return t.os == .macos or (t.os == .linux and t.arch != .aarch64 and !t.arch.isArm());
    }
    pub fn charSigned(t: Target) bool {
        if (t.os != .linux) return true;
        return switch (t.arch) {
            .aarch64, .arm, .thumb, .riscv64, .riscv32, .powerpc, .powerpc64, .powerpc64le, .s390x => false,
            else => true,
        };
    }
    /// The bits long double means: 64, 80 or 128.
    pub fn longDoubleBits(t: Target) u32 {
        if (t.msvc()) return 64;
        if (t.long_double != 0) return t.long_double;
        return switch (t.arch) {
            .avr => 32,
            .x86_64, .x86, .m68k => 80,
            .arm, .thumb, .mips, .mipsel, .powerpc, .powerpc64, .powerpc64le => 64,
            else => if (t.os == .linux) 128 else 64,
        };
    }
    /// It is two of `double` of which the first is the sum rounded, as PowerPC with the GNU library has it
    /// unless the program asks for IEEE's (`-mabi=ieeelongdouble`).
    pub fn twoDoubles(t: Target) bool {
        return t.arch.isPpc() and t.longDoubleBits() == 128 and !t.ieee_long_double;
    }
    /// PowerPC: `long double` and `__float128` are one type.
    pub fn quadIsLong(t: Target) bool {
        return t.arch.isPpc() and t.longDoubleBits() == 128 and t.ieee_long_double;
    }
    /// The bytes it takes, and its alignment.
    pub fn longDoubleSize(t: Target) struct { size: u32, alignment: u32 } {
        if (t.msvc()) return .{ .size = 8, .alignment = 8 };
        if (t.arch == .avr) return .{ .size = 4, .alignment = 1 };
        if (t.arch == .x86 and t.longDoubleBits() == 80) return .{ .size = 12, .alignment = 4 };
        if (t.arch == .m68k and t.longDoubleBits() == 80) return .{ .size = 12, .alignment = 2 };
        return if (t.longDoubleBits() == 64) .{ .size = 8, .alignment = t.wideAlign() } else .{ .size = 16, .alignment = t.plainAlign() };
    }
    /// Bit-fields as Microsoft lays them out; GCC for Windows does so too.
    pub fn msBitfields(t: Target) bool {
        return t.os == .windows;
    }
};

const W = std.Io.Writer;

fn define(w: *W, name: []const u8, value: []const u8) W.Error!void {
    try w.print("#define {s} {s}\n", .{ name, value });
}
fn defineInt(w: *W, name: []const u8, value: u64) W.Error!void {
    try w.print("#define {s} {d}\n", .{ name, value });
}

/// Macros of an integer type: the type, its size, its largest value.
fn intType(w: *W, name: []const u8, spelled: []const u8, size: u32, signed: bool, suffix: []const u8) W.Error!void {
    try w.print("#define __{s}_TYPE__ {s}\n", .{ name, spelled });
    try w.print("#define __{s}_WIDTH__ {d}\n", .{ name, size * 8 });
    const all: u64 = ~@as(u64, 0) >> @intCast(64 - 8 * size + @intFromBool(signed));
    try w.print("#define __{s}_MAX__ {d}{s}\n", .{ name, all, suffix });
    const has = std.mem.startsWith;
    if (has(u8, name, "WCHAR") or has(u8, name, "WINT") or has(u8, name, "SIG_ATOMIC")) {
        if (signed) try w.print("#define __{s}_MIN__ (-__{s}_MAX__ - 1)\n", .{ name, name }) else try w.print("#define __{s}_MIN__ 0{s}\n", .{ name, suffix });
        return;
    }
    // How `printf` writes it, for headers that have no name of their own for the type.
    const kind = if (std.mem.indexOf(u8, spelled, "long long") != null) "ll" else if (std.mem.indexOf(u8, spelled, "long") != null) "l" else if (std.mem.indexOf(u8, spelled, "short") != null) "h" else if (std.mem.indexOf(u8, spelled, "char") != null) "hh" else "";
    for (@as([]const u8, if (signed) "di" else "ouxX")) |c| try w.print("#define __{s}_FMT{c}__ \"{s}{c}\"\n", .{ name, c, kind, c });
}
/// `__INT64_C(5)`: a number of that type.
fn constant(w: *W, name: []const u8, suffix: []const u8) W.Error!void {
    try w.print("#define __{s}_C_SUFFIX__ {s}\n#define __{s}_C(c) c{s}{s}\n", .{ name, suffix, name, if (suffix.len == 0) "" else "##", suffix });
}

fn floatType(w: *W, name: []const u8, suffix: []const u8, bits: u32) W.Error!void {
    const F = struct { mant: u32, dig: u32, dec: u32, min_exp: i32, max_exp: i32, min_10: i32, max_10: i32, eps: []const u8, min: []const u8, max: []const u8, denorm: []const u8 };
    const f: F = switch (bits) {
        32 => .{ .mant = 24, .dig = 6, .dec = 9, .min_exp = -125, .max_exp = 128, .min_10 = -37, .max_10 = 38, .eps = "0x1p-23", .min = "0x1p-126", .max = "0x1.fffffep+127", .denorm = "0x1p-149" },
        64 => .{ .mant = 53, .dig = 15, .dec = 17, .min_exp = -1021, .max_exp = 1024, .min_10 = -307, .max_10 = 308, .eps = "0x1p-52", .min = "0x1p-1022", .max = "0x1.fffffffffffffp+1023", .denorm = "0x1p-1074" },
        80 => .{ .mant = 64, .dig = 18, .dec = 21, .min_exp = -16381, .max_exp = 16384, .min_10 = -4931, .max_10 = 4932, .eps = "0x1p-63", .min = "0x1p-16382", .max = "0x1.fffffffffffffffep+16383", .denorm = "0x1p-16445" },
        // Two of `double`.
        106 => .{ .mant = 106, .dig = 31, .dec = 33, .min_exp = -968, .max_exp = 1024, .min_10 = -291, .max_10 = 308, .eps = "0x1p-1074", .min = "0x1p-969", .max = "0x1.fffffffffffff7ffffffffffff8p+1023", .denorm = "0x1p-1074" },
        else => .{ .mant = 113, .dig = 33, .dec = 36, .min_exp = -16381, .max_exp = 16384, .min_10 = -4931, .max_10 = 4932, .eps = "0x1p-112", .min = "0x1p-16382", .max = "0x1.ffffffffffffffffffffffffffffp+16383", .denorm = "0x1p-16494" },
    };
    try w.print("#define __{s}_MANT_DIG__ {d}\n#define __{s}_DIG__ {d}\n#define __{s}_DECIMAL_DIG__ {d}\n", .{ name, f.mant, name, f.dig, name, f.dec });
    try w.print("#define __{s}_MIN_EXP__ ({d})\n#define __{s}_MAX_EXP__ {d}\n", .{ name, f.min_exp, name, f.max_exp });
    try w.print("#define __{s}_MIN_10_EXP__ ({d})\n#define __{s}_MAX_10_EXP__ {d}\n", .{ name, f.min_10, name, f.max_10 });
    try w.print("#define __{s}_EPSILON__ {s}{s}\n#define __{s}_MIN__ {s}{s}\n", .{ name, f.eps, suffix, name, f.min, suffix });
    try w.print("#define __{s}_MAX__ {s}{s}\n#define __{s}_NORM_MAX__ {s}{s}\n", .{ name, f.max, suffix, name, f.max, suffix });
    try w.print("#define __{s}_DENORM_MIN__ {s}{s}\n", .{ name, f.denorm, suffix });
    try w.print("#define __{s}_HAS_DENORM__ 1\n#define __{s}_HAS_INFINITY__ 1\n#define __{s}_HAS_QUIET_NAN__ 1\n", .{ name, name, name });
}

/// The value of `__cplusplus`.
pub fn standardValue(o: features.Options) []const u8 {
    return switch (o.standard) {
        17 => "201703L",
        20 => "202002L",
        23 => "202302L",
        else => "202400L",
    };
}

/// The text to read before a program. `error.WriteFailed`: the writer's buffer is too small (24 KB is enough).
pub fn predefined(t: Target, o: features.Options, w: *W) W.Error!void {
    // libc++ and the systems' headers ask for the compiler they were written for: this version's
    // language and built-in functions are the ones to follow.
    try w.writeAll(
        \\#define __clang__ 1
        \\#define __clang_major__ 23
        \\#define __clang_minor__ 1
        \\#define __clang_patchlevel__ 0
        \\#define __clang_version__ "23.1.0 (Sig)"
        \\#define __clang_literal_encoding__ "UTF-8"
        \\#define __VERSION__ "Sig C++"
        \\#define __GXX_ABI_VERSION 1002
        \\#define __DEPRECATED 1
        \\#define __STDC_HOSTED__ 1
        \\#define __STDC_UTF_16__ 1
        \\#define __STDC_UTF_32__ 1
        \\#define __STDCPP_THREADS__ 1
        \\#define __CONSTANT_CFSTRINGS__ 1
        \\#define __NO_INLINE__ 1
        \\#define __CHAR_BIT__ 8
        \\#define __BOOL_WIDTH__ 1
        \\#define __ORDER_LITTLE_ENDIAN__ 1234
        \\#define __ORDER_BIG_ENDIAN__ 4321
        \\#define __ORDER_PDP_ENDIAN__ 3412
        \\#define __FLT_RADIX__ 2
        \\#define __FINITE_MATH_ONLY__ 0
        \\#define __FLT_EVAL_METHOD__ 0
        \\#define __SIZEOF_SHORT__ 2
        \\#define __SIZEOF_LONG_LONG__ 8
        \\#define __SIZEOF_FLOAT__ 4
        \\#define __BITINT_MAXWIDTH__ 128
        \\#define __GCC_ATOMIC_TEST_AND_SET_TRUEVAL 1
        \\#define __GCC_HAVE_DWARF2_CFI_ASM 1
        \\#define __PRAGMA_REDEFINE_EXTNAME 1
        \\#define __FPCLASS_SNAN 0x0001
        \\#define __FPCLASS_QNAN 0x0002
        \\#define __FPCLASS_NEGINF 0x0004
        \\#define __FPCLASS_NEGNORMAL 0x0008
        \\#define __FPCLASS_NEGSUBNORMAL 0x0010
        \\#define __FPCLASS_NEGZERO 0x0020
        \\#define __FPCLASS_POSZERO 0x0040
        \\#define __FPCLASS_POSSUBNORMAL 0x0080
        \\#define __FPCLASS_POSNORMAL 0x0100
        \\#define __FPCLASS_POSINF 0x0200
        \\#define __MEMORY_SCOPE_SYSTEM 0
        \\#define __MEMORY_SCOPE_DEVICE 1
        \\#define __MEMORY_SCOPE_WRKGRP 2
        \\#define __MEMORY_SCOPE_WVFRNT 3
        \\#define __MEMORY_SCOPE_SINGLE 4
        \\#define __MEMORY_SCOPE_CLUSTR 5
        \\#define __llvm__ 1
        \\#define __ATOMIC_RELAXED 0
        \\#define __ATOMIC_CONSUME 1
        \\#define __ATOMIC_ACQUIRE 2
        \\#define __ATOMIC_RELEASE 3
        \\#define __ATOMIC_ACQ_REL 4
        \\#define __ATOMIC_SEQ_CST 5
        \\#define __CHAR8_TYPE__ unsigned char
        \\#define __CHAR16_TYPE__ unsigned short
        \\#define __CHAR32_TYPE__ unsigned int
        \\
    );
    // Microsoft's headers read `__STDC__` as "without extensions", and `__GNUC__` as another compiler.
    if (!t.msvc()) try w.writeAll(
        \\#define __GNUC__ 4
        \\#define __GNUC_MINOR__ 2
        \\#define __GNUC_PATCHLEVEL__ 1
        \\#define __GNUG__ 4
        \\#define __GXX_WEAK__ 1
        \\#define __GNUC_GNU_INLINE__ 1
        \\#define __STDC__ 1
        \\
    ) else if (t.system == .uefi) try w.writeAll("#define __STDC__ 1\n");
    const lines = more.cacheLines(t);
    try defineInt(w, "__GCC_DESTRUCTIVE_SIZE", lines[0]);
    try defineInt(w, "__GCC_CONSTRUCTIVE_SIZE", lines[1]);
    try defineInt(w, "__SIZEOF_INT__", t.intSize());
    try defineInt(w, "__SIZEOF_DOUBLE__", t.doubleSize());
    if (t.arch != .m68k and t.arch != .avr and !t.arch.isWasm()) try w.writeAll("#define __REGISTER_PREFIX__\n");
    try define(w, "__cplusplus", standardValue(o));
    if (o.c) try w.writeAll("#undef __cplusplus\n#undef __GNUG__\n#undef __DEPRECATED\n#undef __GXX_WEAK__\n#undef __GNUC_GNU_INLINE__\n#define __GNUC_STDC_INLINE__ 1\n#undef __STDCPP_THREADS__\n");
    for ([_][]const u8{ "BOOL", "CHAR", "CHAR8_T", "CHAR16_T", "CHAR32_T", "WCHAR_T", "SHORT", "INT", "LONG", "LLONG", "POINTER" }) |n| {
        const free: u32 = if (t.locks or (std.mem.eql(u8, n, "LLONG") and !more.wideAtomics(t))) 1 else 2;
        try w.print("#define __GCC_ATOMIC_{s}_LOCK_FREE {d}\n#define __CLANG_ATOMIC_{s}_LOCK_FREE {d}\n", .{ n, free, n, free });
    }
    try w.writeAll(if (t.isBig()) "#define __BYTE_ORDER__ __ORDER_BIG_ENDIAN__\n#define __BIG_ENDIAN__ 1\n" else "#define __BYTE_ORDER__ __ORDER_LITTLE_ENDIAN__\n#define __LITTLE_ENDIAN__ 1\n");
    const p_size = t.word();
    for ([_][]const u8{ "POINTER", "SIZE_T", "PTRDIFF_T" }) |n| try w.print("#define __SIZEOF_{s}__ {d}\n", .{ n, p_size });
    if (t.hasInt128()) try defineInt(w, "__SIZEOF_INT128__", 16);
    try defineInt(w, "__POINTER_WIDTH__", p_size * 8);
    try defineInt(w, "__BIGGEST_ALIGNMENT__", more.biggestAlign(t));

    // The types behind the names of <stddef.h> and <stdint.h>.
    const win = t.os == .windows;
    const mac = t.os == .macos;
    const long = t.longSize();
    const word: [2][]const u8 = switch (t.sizeWord()) {
        .int => .{ "int", "" },
        .long => .{ "long int", "L" },
        .llong => .{ "long long int", "LL" },
    };
    const uword: [2][]const u8 = switch (t.sizeWord()) {
        .int => .{ "unsigned int", "U" },
        .long => .{ "long unsigned int", "UL" },
        .llong => .{ "long long unsigned int", "ULL" },
    };
    const wide_long = long == 8 and !systems.longLongs(t);
    const l = if (wide_long) "L" else "LL";
    const ul = if (wide_long) "UL" else "ULL";
    try w.print("#define __STDCPP_DEFAULT_NEW_ALIGNMENT__ {d}{s}\n", .{ more.newAlign(t), uword[1] });
    try defineInt(w, "__SIZEOF_LONG__", long);
    try defineInt(w, "__SIZEOF_WCHAR_T__", t.wcharSize());
    try defineInt(w, "__SIZEOF_WINT_T__", if (win or t.arch == .avr) 2 else 4);
    try defineInt(w, "__SCHAR_MAX__", 127);
    try defineInt(w, "__SHRT_MAX__", 32767);
    try defineInt(w, "__SHRT_WIDTH__", 16);
    try defineInt(w, "__INT_MAX__", if (t.intSize() == 2) 32767 else 2147483647);
    try defineInt(w, "__INT_WIDTH__", t.intSize() * 8);
    try define(w, "__LONG_MAX__", if (long == 8) "9223372036854775807L" else "2147483647L");
    try defineInt(w, "__LONG_WIDTH__", long * 8);
    try define(w, "__LONG_LONG_MAX__", "9223372036854775807LL");
    try defineInt(w, "__LLONG_WIDTH__", 64);
    try intType(w, "SIZE", uword[0], p_size, false, uword[1]);
    try intType(w, "PTRDIFF", word[0], p_size, true, word[1]);
    try intType(w, "INTPTR", word[0], p_size, true, word[1]);
    try intType(w, "UINTPTR", uword[0], p_size, false, uword[1]);
    try intType(w, "INTMAX", if (wide_long) "long int" else "long long int", 8, true, l);
    try intType(w, "UINTMAX", if (wide_long) "long unsigned int" else "long long unsigned int", 8, false, ul);
    try constant(w, "INTMAX", l);
    try constant(w, "UINTMAX", ul);
    const wide_sign = t.wcharSigned();
    try intType(w, "WCHAR", if (wide_sign) "int" else if (t.wcharSize() == 2) "unsigned short" else "unsigned int", t.wcharSize(), wide_sign, if (wide_sign or t.wcharSize() == 2) "" else "U");
    const has_sign = !win and systems.wintSigned(t);
    if (win) {
        try intType(w, "WINT", "unsigned short", 2, false, "");
    } else try intType(w, "WINT", if (has_sign) "int" else "unsigned int", t.intSize(), has_sign, if (has_sign) "" else "U");
    if (!wide_sign) try defineInt(w, "__WCHAR_UNSIGNED__", 1);
    if (!has_sign) try defineInt(w, "__WINT_UNSIGNED__", 1);
    if (t.arch.isWasm()) try intType(w, "SIG_ATOMIC", "long int", long, true, "L") else if (t.arch == .avr) try intType(w, "SIG_ATOMIC", "signed char", 1, true, "") else try intType(w, "SIG_ATOMIC", "int", 4, true, "");
    // Clang uses long long for 64 bits on Apple's systems, and long where long has 64 bits elsewhere.
    const twice = mac or !wide_long;
    const s64 = if (twice) "long long int" else "long int";
    const U64 = if (twice) "long long unsigned int" else "long unsigned int";
    const s64s = if (twice) "LL" else "L";
    const u64s = if (twice) "ULL" else "UL";
    const small_int = t.intSize() == 2;
    const Sized = struct { []const u8, u32, []const u8, []const u8, []const u8, []const u8 };
    for ([_]Sized{
        .{ "8", 1, "signed char", "unsigned char", "", "" },
        if (small_int) .{ "16", 2, "int", "unsigned int", "", "U" } else .{ "16", 2, "short", "unsigned short", "", "" },
        if (small_int) .{ "32", 4, "long int", "long unsigned int", "L", "UL" } else .{ "32", 4, "int", "unsigned int", "", "U" },
        .{ "64", 8, s64, U64, s64s, u64s },
    }) |x| {
        inline for (.{ "", "_LEAST", "_FAST" }) |kind| {
            var buf: [32]u8 = undefined;
            const signed = std.fmt.bufPrint(&buf, "INT" ++ kind ++ "{s}", .{x[0]}) catch unreachable;
            try intType(w, signed, x[2], x[1], true, x[4]);
            const unsigned = std.fmt.bufPrint(&buf, "UINT" ++ kind ++ "{s}", .{x[0]}) catch unreachable;
            try intType(w, unsigned, x[3], x[1], false, x[5]);
        }
        var buf: [8]u8 = undefined;
        try constant(w, std.fmt.bufPrint(&buf, "INT{s}", .{x[0]}) catch unreachable, x[4]);
        try constant(w, std.fmt.bufPrint(&buf, "UINT{s}", .{x[0]}) catch unreachable, x[5]);
    }

    try floatType(w, "FLT", "F", 32);
    try floatType(w, "DBL", "", t.doubleSize() * 8);
    const ldbl = t.longDoubleBits();
    try floatType(w, "LDBL", "L", if (t.twoDoubles()) 106 else ldbl);
    if (t.arch.isPpc() and ldbl == 128) {
        try defineInt(w, "__LONG_DOUBLE_128__", 1);
        try defineInt(w, if (t.twoDoubles()) "__LONG_DOUBLE_IBM128__" else "__LONG_DOUBLE_IEEE128__", 1);
    }
    try defineInt(w, "__SIZEOF_LONG_DOUBLE__", t.longDoubleSize().size);
    try define(w, "__DECIMAL_DIG__", "__LDBL_DECIMAL_DIG__");

    switch (t.arch) {
        .x86_64 => {
            for ([_][]const u8{ "__x86_64", "__x86_64__", "__amd64", "__amd64__", "__k8", "__k8__", "__MMX__", "__SSE__", "__SSE2__", "__FXSR__", "__SSE_MATH__", "__SSE2_MATH__", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_8" }) |n| try defineInt(w, n, 1);
            if (!mac and !t.msvc()) try w.writeAll("#define __SIZEOF_FLOAT128__ 16\n#define __FLOAT128__ 1\n");
            try w.writeAll("#define __code_model_small__ 1\n#define __NO_MATH_INLINES 1\n#define __tune_k8__ 1\n");
        },
        .aarch64 => {
            for ([_][]const u8{ "__aarch64__", "__ARM_64BIT_STATE", "__ARM_ARCH_ISA_A64", "__ARM_FEATURE_FMA", "__ARM_FEATURE_IDIV", "__ARM_FEATURE_UNALIGNED", "__ARM_PCS_AAPCS64", "__AARCH64_CMODEL_SMALL__", "__ARM_FEATURE_CLZ", "__ARM_FEATURE_DIV", "__ARM_FP16_ARGS", "__ARM_FP16_FORMAT_IEEE", "__ARM_PREFETCH_RANGE", "__FP_FAST_FMA", "__FP_FAST_FMAF", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4", "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_8" }) |n| try defineInt(w, n, 1);
            // The order of the lanes would be another one: there are no intrinsics for vectors then.
            for (if (t.big) [_][]const u8{ "__AARCH64EB__", "__ARM_BIG_ENDIAN" } else [_][]const u8{ "__AARCH64EL__", "__ARM_NEON" }) |n| try defineInt(w, n, 1);
            try w.writeAll("#define __ARM_ARCH 8\n#define __ARM_ARCH_PROFILE 'A'\n#define __ARM_ACLE 202420\n#define __ARM_ALIGN_MAX_STACK_PWR 4\n#define __ARM_FEATURE_LDREX 0xF\n#define __ARM_FP 0xE\n#define __ARM_SIZEOF_MINIMAL_ENUM 4\n");
            try defineInt(w, "__ARM_SIZEOF_WCHAR_T", t.wcharSize());
            if (mac) try w.writeAll("#define __arm64 1\n#define __arm64__ 1\n#define __ARM64_ARCH_8__ 1\n#define __AARCH64_SIMD__ 1\n#define __ARM_NEON__ 1\n");
        },
        else => try more.predefined(t, w),
    }
    // `asm("..." : "=@ccz"(x))`, inline_asm.sig.
    if (t.arch == .x86_64 or t.arch == .aarch64) try defineInt(w, "__GCC_ASM_FLAG_OUTPUTS__", 1);
    if (!t.charSigned()) try defineInt(w, "__CHAR_UNSIGNED__", 1);
    // What stands before the name of a C function in assembly.
    try w.writeAll(if (mac or (win and p_size == 4)) "#define __USER_LABEL_PREFIX__ _\n" else "#define __USER_LABEL_PREFIX__\n");
    switch (t.os) {
        // An engine is no system: whoever knows one adds its macros.
        .linux => if (!t.arch.isWasm()) try systems.predefined(t, w),
        .macos => {
            try w.writeAll("#define __APPLE__ 1\n#define __APPLE_CC__ 6000\n#define __MACH__ 1\n#define __apple_build_version__ 21000000\n#define __STDC_NO_THREADS__ 1\n#define __DYNAMIC__ 1\n#define __strong\n#define __unsafe_unretained\n#define __nonnull _Nonnull\n#define __nullable _Nullable\n#define __null_unspecified _Null_unspecified\n#define __weak __attribute__((objc_gc(weak)))\n");
        },
        .windows => if (t.msvc()) try @import("ms_target.sig").predefined(t, o, w) else {
            try w.writeAll("#define _WIN32 1\n#define __WIN32 1\n#define __WIN32__ 1\n#define WIN32 1\n#define __MINGW32__ 1\n#define __MSVCRT__ 1\n#define WINNT 1\n#define __WINNT 1\n#define __WINNT__ 1\n#define _GNU_SOURCE 1\n#define __declspec(a) __attribute__((a))\n");
            // There is one convention on the processors with 64 bits.
            if (p_size == 8) {
                try w.writeAll("#define _WIN64 1\n#define __WIN64 1\n#define __WIN64__ 1\n#define WIN64 1\n#define __MINGW64__ 1\n#define __SEH__ 1\n#define __USE_MINGW_SETJMP_NON_SEH 1\n#define _cdecl\n#define __cdecl\n#define _stdcall\n#define __stdcall\n#define _fastcall\n#define __fastcall\n#define _thiscall\n#define __thiscall\n");
            } else {
                try w.writeAll("#define _X86_ 1\n");
                inline for (.{ "cdecl", "stdcall", "fastcall", "thiscall" }) |n| try w.writeAll("#define _" ++ n ++ " __attribute__((__" ++ n ++ "__))\n#define __" ++ n ++ " __attribute__((__" ++ n ++ "__))\n");
            }
        },
    }
    if (p_size != 2) try w.writeAll("#define __pic__ 2\n#define __PIC__ 2\n");
    if (long == 8) try w.writeAll("#define _LP64 1\n#define __LP64__ 1\n");
    if (p_size == 4 and !t.msvc()) try w.writeAll("#define _ILP32 1\n#define __ILP32__ 1\n");
    try define(w, "__clang_wide_literal_encoding__", if (t.wcharSize() == 2) "\"UTF-16\"" else "\"UTF-32\"");

    if (o.c or o.objc or o.blocks) try language.predefined(&o, mac, mac and t.arch == .x86_64, w);
    if (o.c) {
        // In C the program says whether it wants more than the standard has.
        try w.writeAll("#undef _GNU_SOURCE\n");
        return if (o.exceptions) w.writeAll("#define __EXCEPTIONS 1\n");
    }
    if (o.exceptions) try w.writeAll("#define __EXCEPTIONS 1\n#define __cpp_exceptions 199711L\n");
    if (o.rtti) try w.writeAll("#define __GXX_RTTI 1\n#define __cpp_rtti 199711L\n");
    try w.writeAll(
        \\#define __cpp_aggregate_bases 201603L
        \\#define __cpp_aggregate_nsdmi 201304L
        \\#define __cpp_alias_templates 200704L
        \\#define __cpp_aligned_new 201606L
        \\#define __cpp_attributes 200809L
        \\#define __cpp_binary_literals 201304L
        \\#define __cpp_capture_star_this 201603L
        \\#define __cpp_decltype 200707L
        \\#define __cpp_decltype_auto 201304L
        \\#define __cpp_deduction_guides 201703L
        \\#define __cpp_delegating_constructors 200604L
        \\#define __cpp_digit_separators 201309L
        \\#define __cpp_enumerator_attributes 201411L
        \\#define __cpp_fold_expressions 201603L
        \\#define __cpp_generic_lambdas 201304L
        \\#define __cpp_guaranteed_copy_elision 201606L
        \\#define __cpp_hex_float 201603L
        \\#define __cpp_if_constexpr 201606L
        \\#define __cpp_inheriting_constructors 201511L
        \\#define __cpp_init_captures 201304L
        \\#define __cpp_initializer_lists 200806L
        \\#define __cpp_inline_variables 201606L
        \\#define __cpp_lambdas 200907L
        \\#define __cpp_namespace_attributes 201411L
        \\#define __cpp_nested_namespace_definitions 201411L
        \\#define __cpp_noexcept_function_type 201510L
        \\#define __cpp_nontype_template_args 201411L
        \\#define __cpp_nontype_template_parameter_auto 201606L
        \\#define __cpp_nsdmi 200809L
        \\#define __cpp_range_based_for 201603L
        \\#define __cpp_raw_strings 200710L
        \\#define __cpp_ref_qualifiers 200710L
        \\#define __cpp_return_type_deduction 201304L
        \\#define __cpp_rvalue_references 200610L
        \\#define __cpp_sized_deallocation 201309L
        \\#define __cpp_static_assert 201411L
        \\#define __cpp_structured_bindings 201606L
        \\#define __cpp_template_template_args 201611L
        \\#define __cpp_threadsafe_static_init 200806L
        \\#define __cpp_unicode_characters 200704L
        \\#define __cpp_unicode_literals 200710L
        \\#define __cpp_user_defined_literals 200809L
        \\#define __cpp_variable_templates 201304L
        \\#define __cpp_variadic_templates 200704L
        \\#define __cpp_variadic_using 201611L
        \\
    );
    try define(w, "__cpp_constexpr", if (o.standard >= 20) "201907L" else "201603L");
    if (o.standard >= 20) try w.writeAll(
        \\#define __cpp_aggregate_paren_init 201902L
        \\#define __cpp_char8_t 202207L
        \\#define __cpp_concepts 202002L
        \\#define __cpp_conditional_explicit 201806L
        \\#define __cpp_consteval 202211L
        \\#define __cpp_constexpr_dynamic_alloc 201907L
        \\#define __cpp_constexpr_in_decltype 201711L
        \\#define __cpp_constinit 201907L
        \\#define __cpp_designated_initializers 201707L
        \\#define __cpp_impl_coroutine 201902L
        \\#define __cpp_impl_three_way_comparison 201907L
        \\#define __cpp_modules 201907L
        \\#define __cpp_using_enum 201907L
        \\
    );
    if (o.standard >= 23) try w.writeAll(
        \\#define __cpp_explicit_this_parameter 202110L
        \\#define __cpp_if_consteval 202106L
        \\#define __cpp_multidimensional_subscript 202211L
        \\#define __cpp_static_call_operator 202207L
        \\
    );
}

test "predefined macros" {
    var buf: [32 << 10]u8 = undefined;
    for ([_]Target{ .{}, .{ .arch = .aarch64 }, .{ .os = .macos, .arch = .aarch64 }, .{ .os = .windows } }) |t| {
        var w: W = .fixed(&buf);
        try predefined(t, .{}, &w);
        const s = w.buffered();
        try std.testing.expect(std.mem.indexOf(u8, s, "#define __SIZE_MAX__ 18446744073709551615U") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "#define __INT64_MAX__ 9223372036854775807L") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "#define __INT_FAST16_MAX__ 32767\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "__cplusplus 202002L") != null);
        try std.testing.expectEqual(t.os == .windows, std.mem.indexOf(u8, s, "#define __LONG_MAX__ 2147483647L") != null);
    }
}
