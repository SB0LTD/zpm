//! @zpm/cxx: the systems besides Linux, macOS and Windows. `Target.os` says which family one belongs
//! to: `linux` are all with ELF files and those without a system, `windows` has UEFI with it, `macos`
//! all of Apple's. Here is what differs inside of a family: macros, and which of two types of one
//! size stands behind a name.

const std = @import("std");
const target = @import("target.sig");

const Target = target.Target;
const W = std.Io.Writer;

pub const System = enum {
    /// Linux, macOS or Windows itself.
    usual,
    android,
    freebsd,
    netbsd,
    openbsd,
    dragonfly,
    haiku,
    hurd,
    illumos,
    fuchsia,
    serenity,
    /// The fourth and fifth PlayStation.
    playstation,
    /// None, or one that has no macros here: whoever knows it adds them.
    none,
    uefi,
};

/// `size_t`, `ptrdiff_t` and `intptr_t` are kinds of `long` though `int` has as many bits.
pub fn longWords(t: Target) bool {
    return switch (t.system) {
        .openbsd => t.arch == .x86 or t.arch.isArm() or t.arch == .sparc or t.arch == .powerpc,
        .netbsd => t.arch.isArm() or t.arch == .sparc,
        .haiku => true,
        else => false,
    };
}
/// `intmax_t` and `int64_t` are kinds of `long long` though `long` has 64 bits.
pub fn longLongs(t: Target) bool {
    return t.system == .openbsd;
}
/// `wchar_t` where the processor does not decide.
pub fn wcharSigned(t: Target) ?bool {
    return switch (t.system) {
        .netbsd, .openbsd => true,
        .playstation => false,
        else => null,
    };
}
pub fn wintSigned(t: Target) bool {
    if (t.os == .macos or t.arch.isWasm()) return true;
    return switch (t.system) {
        .usual, .android, .fuchsia => false,
        .openbsd => true,
        else => switch (t.arch) {
            .riscv64, .riscv32, .loongarch64, .loongarch32 => false,
            else => true,
        },
    };
}

/// The macros of a system with ELF files. The number of a version is added by whoever knows it.
pub fn predefined(t: Target, w: *W) W.Error!void {
    const own: []const u8 = switch (t.system) {
        .usual => "#define __linux 1\n#define __linux__ 1\n#define linux 1\n#define __gnu_linux__ 1\n",
        .android => "#define __linux 1\n#define __linux__ 1\n#define linux 1\n#define __ANDROID__ 1\n",
        // `__FreeBSD__` is the version.
        .freebsd, .playstation, .haiku, .fuchsia, .none, .uefi => "",
        .netbsd => "#define __NetBSD__ 1\n",
        .openbsd => "#define __OpenBSD__ 1\n#define __STDC_NO_THREADS__ 1\n",
        .dragonfly => "#define __DragonFly__ 1\n#define __DragonFly_cc_version 100001\n",
        .hurd => "#define __GNU__ 1\n#define __gnu_hurd__ 1\n#define __MACH__ 1\n",
        .illumos => "#define __sun 1\n#define __sun__ 1\n#define sun 1\n#define __illumos__ 1\n#define __svr4__ 1\n#define __SVR4 1\n",
        .serenity => "#define __serenity__ 1\n",
    };
    try w.writeAll(own);
    if (t.system == .freebsd) try w.writeAll("#define __KPRINTF_ATTRIBUTE__ 1\n#define __STDC_MB_MIGHT_NEQ_WC__ 1\n");
    if (t.system == .haiku) try w.writeAll("#define __HAIKU__ 1\n");
    if (t.system == .fuchsia) try w.writeAll("#define __Fuchsia__ 1\n");
    if (isUnix(t)) try w.writeAll("#define __unix 1\n#define __unix__ 1\n#define unix 1\n");
    try w.writeAll("#define __ELF__ 1\n");
    // Their libraries show the functions that C++'s needs only with it.
    if (hasGnuSource(t)) try w.writeAll("#define _GNU_SOURCE 1\n");
}
fn isUnix(t: Target) bool {
    return switch (t.system) {
        .none, .uefi, .fuchsia, .serenity => false,
        else => true,
    };
}
fn hasGnuSource(t: Target) bool {
    return switch (t.system) {
        .usual, .android, .hurd, .haiku, .fuchsia => true,
        else => false,
    };
}

test "macros and types of other systems" {
    var buf: [40 << 10]u8 = undefined;
    const has = struct {
        fn has(s: []const u8, line: []const u8) bool {
            return std.mem.indexOf(u8, s, line) != null;
        }
    }.has;
    for (std.enums.values(System)) |system| {
        var w: W = .fixed(&buf);
        const t: Target = .{ .system = system, .os = if (system == .uefi) .windows else .linux, .libc = if (system == .uefi) .msvc else .gnu };
        try target.predefined(t, .{ .c = true }, &w);
        const s = w.buffered();
        try std.testing.expectEqual(system == .usual or system == .android, has(s, "#define __linux__ 1\n"));
        try std.testing.expectEqual(system == .none or system == .uefi or system == .fuchsia or system == .serenity, !has(s, "#define __unix__ 1\n"));
        try std.testing.expectEqual(system != .uefi, has(s, "#define __ELF__ 1\n") and has(s, "#define __LP64__ 1\n"));
        try std.testing.expectEqual(system == .uefi, has(s, "#define __UEFI__ 1\n"));
        try std.testing.expect(!has(s, "_WIN32") and !has(s, "_MSC_VER"));
        try std.testing.expect(has(s, if (system == .openbsd or system == .uefi) "#define __INT64_TYPE__ long long int\n" else "#define __INT64_TYPE__ long int\n"));
        try std.testing.expect(has(s, if (system == .uefi) "#define __SIZE_TYPE__ long long unsigned int\n" else "#define __SIZE_TYPE__ long unsigned int\n"));
        try std.testing.expect(has(s, if (system == .uefi or system == .playstation) "#define __WCHAR_TYPE__ unsigned short\n" else "#define __WCHAR_TYPE__ int\n"));
        try std.testing.expect(has(s, "#define __STDC__ 1\n"));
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
    const arm: Target = .{ .arch = .aarch64, .system = .none };
    try std.testing.expect(!arm.wcharSigned() and arm.longDoubleBits() == 128 and !arm.charSigned());
    try std.testing.expect((Target{ .arch = .aarch64, .system = .netbsd }).wcharSigned());
    try std.testing.expectEqual(Target.Word.long, (Target{ .arch = .x86, .system = .openbsd }).sizeWord());
    try std.testing.expectEqual(Target.Word.int, (Target{ .arch = .x86, .system = .freebsd }).sizeWord());
    const phone: Target = .{ .system = .android, .long_double = 128 };
    try std.testing.expectEqual(@as(u32, 16), phone.longDoubleSize().size);
}
