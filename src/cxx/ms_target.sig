//! @zpm/cxx: the macros of Visual C++, with the values Clang gives them for `*-windows-msvc`.

const std = @import("std");
const features = @import("features.sig");
const target = @import("target.sig");

const Target = target.Target;
const W = std.Io.Writer;

/// What stands in the place of MinGW's macros. The words for calls are attributes, because the
/// parser takes those wherever a convention can stand; with 64 bits there is one convention, and
/// only `__vectorcall` is another one.
pub fn predefined(t: Target, o: features.Options, w: *W) W.Error!void {
    if (t.system == .uefi) return firmware(t, w);
    try w.writeAll(
        \\#define _WIN32 1
        \\#define _MSC_EXTENSIONS 1
        \\#define _MSC_BUILD 1
        \\#define _INTEGRAL_MAX_BITS 64
        \\#define _CRT_USE_BUILTIN_OFFSETOF 1
        \\#define _MSVC_EXECUTION_CHARACTER_SET 65001
        \\#define _MT 1
        \\#define __STDC_NO_THREADS__ 1
        \\#define __int8 char
        \\#define _int8 char
        \\#define __int16 short
        \\#define _int16 short
        \\#define __int32 int
        \\#define _int32 int
        \\#define __int64 long long
        \\#define _int64 long long
        \\#define __nullptr nullptr
        \\#define __ptr32 __attribute__((__ptr32__))
        \\#define _ptr32 __attribute__((__ptr32__))
        \\#define __ptr64 __attribute__((__ptr64__))
        \\#define _ptr64 __attribute__((__ptr64__))
        \\#define __sptr __attribute__((__sptr__))
        \\#define _sptr __attribute__((__sptr__))
        \\#define __uptr __attribute__((__uptr__))
        \\#define _uptr __attribute__((__uptr__))
        \\#define __w64
        \\#define _w64
        \\#define __unaligned
        \\#define _unaligned
        \\#define __forceinline inline __attribute__((__always_inline__))
        \\#define _forceinline inline __attribute__((__always_inline__))
        \\#define _inline inline
        \\#define _declspec __declspec
        \\#define __assume(x) __builtin_assume(x)
        \\#define __noop(...) ((int)0)
        \\#define __vectorcall __attribute__((__vectorcall__))
        \\#define _vectorcall __attribute__((__vectorcall__))
        \\
    );
    try w.print("#define _MSC_VER {d}\n#define _MSC_FULL_VER {d}00000\n", .{ o.msc_version, o.msc_version });
    // The headers of C make a type `wchar_t` if nobody has it.
    if (o.c) try w.writeAll("#define __wchar_t unsigned short\n") else {
        try w.writeAll("#define _NATIVE_WCHAR_T_DEFINED 1\n#define _WCHAR_T_DEFINED 1\n#define _HAS_CHAR16_T_LANGUAGE_SUPPORT 1\n#define __wchar_t wchar_t\n");
        try w.print("#define _MSVC_LANG {s}\n", .{target.standardValue(o)});
    }
    if (o.rtti) try w.writeAll("#define _CPPRTTI 1\n");
    // The headers have a way without `try`, but do not take it on their own.
    try w.writeAll(if (o.exceptions) "#define _CPPUNWIND 1\n" else "#define _HAS_EXCEPTIONS 0\n");
    if (o.char_unsigned) try w.writeAll("#define _CHAR_UNSIGNED 1\n");
    if (o.msvc_dll) try w.writeAll("#define _DLL 1\n");
    switch (t.arch) {
        .x86_64 => try w.writeAll("#define _M_X64 100\n#define _M_AMD64 100\n"),
        .aarch64 => try w.writeAll("#define _M_ARM64 1\n"),
        .x86 => try w.writeAll("#define _M_IX86 600\n#define _M_IX86_FP 2\n"),
        else => {},
    }
    if (t.word() == 8) try w.writeAll("#define _WIN64 1\n");
    return ways(t, w);
}
/// UEFI: the same types and calls, but neither Windows nor its headers.
fn firmware(t: Target, w: *W) W.Error!void {
    try w.writeAll(
        \\#define __UEFI__ 1
        \\#define __int8 char
        \\#define __int16 short
        \\#define __int32 int
        \\#define __int64 long long
        \\#define __forceinline inline __attribute__((__always_inline__))
        \\#define __vectorcall __attribute__((__vectorcall__))
        \\#define _vectorcall __attribute__((__vectorcall__))
        \\
    );
    return ways(t, w);
}
/// The words for calls.
fn ways(t: Target, w: *W) W.Error!void {
    if (t.word() == 8) {
        inline for (.{ "cdecl", "stdcall", "fastcall", "thiscall" }) |n| try w.writeAll("#define _" ++ n ++ "\n#define __" ++ n ++ "\n");
    } else {
        inline for (.{ "cdecl", "stdcall", "fastcall", "thiscall" }) |n| try w.writeAll("#define _" ++ n ++ " __attribute__((__" ++ n ++ "__))\n#define __" ++ n ++ " __attribute__((__" ++ n ++ "__))\n");
    }
}

test "macros of Visual C++" {
    var buf: [40 << 10]u8 = undefined;
    for ([_]Target.Arch{ .x86_64, .aarch64, .x86 }) |arch| {
        const t: Target = .{ .arch = arch, .os = .windows, .libc = .msvc };
        var w: W = .fixed(&buf);
        try target.predefined(t, .{}, &w);
        const s = w.buffered();
        const has = struct {
            fn inside(text: []const u8, line: []const u8) bool {
                return std.mem.indexOf(u8, text, line) != null;
            }
        }.inside;
        try std.testing.expect(has(s, "#define _MSC_VER 19") and has(s, "#define _MSVC_LANG 202002L\n"));
        try std.testing.expect(!has(s, "#define __GNUC__ ") and !has(s, "#define __STDC__ ") and !has(s, "__MINGW32__"));
        try std.testing.expect(has(s, "#define __SIZEOF_LONG_DOUBLE__ 8\n") and has(s, "#define __LDBL_MANT_DIG__ 53\n"));
        try std.testing.expectEqual(arch == .x86, has(s, "#define _M_IX86 600\n"));
        try std.testing.expectEqual(arch == .x86, has(s, "__attribute__((__thiscall__))"));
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
}
