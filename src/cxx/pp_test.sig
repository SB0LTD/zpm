//! Tests of the preprocessor (pp.sig).

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");
const testkit = @import("testkit.sig");
const Kind = @import("lex.sig").Kind;

fn expectText(list: []const testkit.FileText, options: pp.Options, want: []const u8) !void {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var b: testkit.Bench = undefined;
    try b.setup(&a, list, options);
    try b.p.run(list[0][0]);
    for (b.log.list.slice()) |m| if (m.severity == .err) {
        std.debug.print("{s} ({s})\n", .{ m.text, b.symbols.text(m.arg) });
        return error.TestUnexpectedResult;
    };
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(want, try b.text(&buf));
}

fn expectMacro(src: []const u8, want: []const u8) !void {
    try expectText(&.{.{ "main.cc", src }}, .{}, want);
}

fn expectError(src: []const u8, part: []const u8) !void {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var b: testkit.Bench = undefined;
    try b.setup(&a, &.{.{ "main.cc", src }}, .{});
    try b.p.run("main.cc");
    try std.testing.expect(b.log.errors != 0);
    try std.testing.expect(std.mem.indexOf(u8, b.log.list.at(0).text, part) != null);
}

test "object-like and function-like macros" {
    try expectMacro("#define A 1\n#define F(x) x+A\nF(A) F (2) F", "1+1 2+1 F");
    try expectMacro("#define F(x,y) [x|y]\nF((1,2),) F(,)", "[(1,2)|] [|]");
    try expectMacro("#define A B\n#define B A\nA B", "A B");
    try expectMacro("#define f(x) x f\nf(1)(2)", "1 f(2)");
    try expectMacro("#define f(a) a*g\n#define g(a) f(a)\nf(2)(9)", "2*9*g");
    try expectMacro("#define F(x) <x>\nF(1\n 2)", "<1 2>");
    try expectMacro("#define A 1\n#undef A\nA", "A");
}

test "the examples of the standard" {
    // [cpp.rescan]
    try expectMacro(
        \\#define x 3
        \\#define f(a) f(x * (a))
        \\#undef x
        \\#define x 2
        \\#define g f
        \\#define z z[0]
        \\#define h g(~
        \\#define m(a) a(w)
        \\#define w 0,1
        \\#define t(a) a
        \\#define p() int
        \\#define q(x) x
        \\#define r(x,y) x ## y
        \\#define str(x) # x
        \\f(y+1) + f(f(z)) % t(t(g)(0) + t)(1);
        \\p() i[q()] = { q(1), r(2,3), r(4,), r(,5), r(,) };
        \\char c[2][6] = { str(hello), str() };
    , "f(2 * (y+1)) + f(2 * (f(2 * (z[0])))) % f(2 * (0)) + t(1);" ++
        " int i[] = { 1, 23, 4, 5, }; char c[2][6] = { \"hello\", \"\" };");
    try expectMacro("#define hash_hash # ## #\n#define mkstr(a) # a\n#define in_between(a) mkstr(a)\n#define join(c, d) in_between(c hash_hash d)\njoin(x, y)", "\"x ## y\"");
    try expectMacro("#define str(s) # s\nstr(strncmp(\"abc\\0d\", \"abc\", '\\4') == 0)", "\"strncmp(\\\"abc\\\\0d\\\", \\\"abc\\\", '\\\\4') == 0\"");
}

test "variable arguments" {
    try expectMacro("#define F(...) f(__VA_ARGS__)\nF() F(1) F(1, 2)", "f() f(1) f(1, 2)");
    try expectMacro("#define P(s, ...) p(s, ## __VA_ARGS__)\nP(1) P(1,2,3)", "p(1) p(1,2,3)");
    try expectMacro("#define P(s, a...) p(s, a)\nP(1,2,3)", "p(1, 2,3)");
    try expectMacro("#define P(s, ...) p(s __VA_OPT__(,) __VA_ARGS__)\nP(1) P(1,) P(1,2)", "p(1) p(1) p(1 , 2)");
}

test "conditionals" {
    try expectMacro("#if 1 + 2 * 3 == 7 && defined(A) == 0\nyes\n#else\nno\n#endif", "yes");
    try expectMacro("#define A\n#ifdef A\n1\n#elif garbage(\n2\n#endif\n#ifndef A\n3\n#else\n4\n#endif", "1 4");
    try expectMacro("#if 0\n#if 1\na\n#else\nb\n#endif\n#elif -1 < 0u\nc\n#elif -1 < 0\nd\n#endif", "d");
    try expectMacro("#if 0\n it's \"open\n#endif\nok", "ok");
    try expectMacro("#if 1 ? 2 : (1/0)\nok\n#endif\n#if 0 && 1/0\n#else\nok\n#endif", "ok ok");
    try expectMacro("#if true and not false\nok\n#endif", "ok");
    try expectMacro("#if 'a' == 97 && 0x10 == 1'6\nok\n#endif", "ok");
    try expectMacro("#define EMPTY\n#if __cplusplus EMPTY >= 1\n#else\nok\n#endif", "ok");
}

test "includes" {
    const dirs = [_]pp.Dir{ .{ .path = "one", .system = true }, .{ .path = "two/", .system = true } };
    const o: pp.Options = .{ .dirs = &dirs, .predefined = "#define P 5\n" };
    try expectText(&.{
        .{ "src/main.cc", "#include \"a.h\"\n#include \"a.h\"\n#include <b.h>\n#define N <c.h>\n#include N\nP" },
        .{ "src/a.h", "#ifndef A\n#define A\nA_H\n#endif\n" },
        .{ "one/b.h", "one #include_next\n#include_next <b.h>\n#if __has_include(<c.h>) && !__has_include(\"zz.h\") && __has_include_next(<b.h>)\nhas\n#endif\n" },
        .{ "two/b.h", "two" },
        .{ "two/c.h", "#pragma once\n#include <c.h>\nc __LINE__" },
    }, o, "A_H one #include_next two has c 3 5");
}

test "imports, frameworks and modules" {
    const o: pp.Options = .{ .dirs = &.{ .{ .path = "F", .framework = true }, .{ .path = "inc" } }, .features = .{ .c = true, .standard = 17, .objc = true, .blocks = true } };
    try expectText(&.{
        .{ "main.cc", "#import <A/A.h>\n#import <A/A.h>\n#include <A/A.h>\n@import A.b;\n@import B;\n@import Dispatch;\n@end _Nullable class\n#import \"once.h\"\n#import \"once.h\"" },
        .{ "F/A.framework/Headers/A.h", "a #import\n#import <In/in.h>" },
        .{ "F/A.framework/Headers/b.h", "b" },
        .{ "F/A.framework/Frameworks/In.framework/Headers/in.h", "inner" },
        .{ "F/B.framework/PrivateHeaders/B.h", "private" },
        .{ "inc/dispatch/dispatch.h", "d __OBJC__ __has_feature(objc_arc)" },
        .{ "once.h", "o" },
    }, o, "a #import inner b private d __OBJC__ 0 @end class o");
}

test "#embed" {
    const list = [_]testkit.FileText{
        .{ "dir/main.c",
            \\#define FILE "data.bin"
            \\#define N 2
            \\a
            \\#embed "data.bin"
            \\b
            \\#embed FILE limit(N - 1) prefix(1 +) suffix(, 0)
            \\c
            \\#embed <far.bin> __limit__(4) clang::offset(1)
            \\d
            \\#embed "none.bin" if_empty(7) prefix(8)
            \\#if __has_embed("data.bin") == 1 && __has_embed("none.bin") == 2 && __has_embed("data.bin" limit(0)) == 2 && !__has_embed("zz") && !__has_embed("data.bin" zz(1))
            \\ok
            \\#endif
            \\#if __has_c_attribute(nodiscard) == 202311 && !defined(__has_cpp_attribute) && 3wb == 3
            \\ok
            \\#endif
        },
        .{ "dir/data.bin", "\xff\x00\n" },
        .{ "dir/none.bin", "" },
        .{ "embed/far.bin", "xAB" },
    };
    try expectText(&list, .{ .features = .{ .c = true, .standard = 23 }, .embed_dirs = &.{.{ .path = "embed" }} }, "a 255, 0, 10 b 1 + 255 , 0 c 65, 66 d 7 ok ok");
}

test "trigraphs" {
    try expectText(&.{.{ "main.c", "??=define A 1\nA??(0??) \"??/n\"" }}, .{ .features = .{ .c = true, .standard = 17 }, .trigraphs = true }, "1[0] \"\\n\"");
    try expectText(&.{.{ "main.c", "\"??!\"" }}, .{ .features = .{ .c = true, .standard = 17 } }, "\"??!\"");
}

test "built-in macros and pragmas" {
    try expectMacro("__LINE__ __COUNTER__ __COUNTER__\n__LINE__ __FILE__\n#line 50 \"x.y\"\n__LINE__ __FILE__", "1 0 1 2 \"main.cc\" 50 \"x.y\"");
    try expectMacro("#define min 1\n#pragma push_macro(\"min\")\n#undef min\nmin\n_Pragma(\"pop_macro(\\\"min\\\")\") min", "min 1");
    try expectMacro("#pragma pack(push, 1)\nint", "pack(push, 1) int");
    try expectMacro("#if __has_builtin(__is_same) && __has_cpp_attribute(nodiscard) >= 201603L && !__has_feature(objc_arc)\nok\n#endif", "ok");
    try expectMacro("#if __is_identifier(foo) && !__is_identifier(class)\nok\n#endif", "ok");
    try expectMacro("#if !__building_module(_Builtin_stddef) && defined(__building_module)\nok\n#endif", "ok");
}

test "what Visual C++ adds" {
    const o: pp.Options = .{ .features = .{ .msvc = true } };
    try expectText(&.{.{ "main.cc", "#define P 8\n#define Q P\n#pragma pack(push, Q)\nint\n#define END __pragma(warning(disable: 4, 5)) __pragma(pack(pop)) char\nEND" }}, o, "pack ( push , 8 ) int pack(pop) char");
    try expectText(&.{.{ "main.cc", "#if __has_cpp_attribute(msvc::no_unique_address) && !__has_cpp_attribute(no_unique_address) && __has_declspec_attribute(uuid)\nok\n#endif" }}, o, "ok");
    try expectMacro("__pragma(x)", "__pragma(x)");

    var a: base.Arena = .{ .mem = &testkit.memory };
    var b: testkit.Bench = undefined;
    try b.setup(&a, &.{.{ "main.cc",
        \\#define STEM "libcpmt"
        \\#define DEBUG ""
        \\#define TEXT_(x) #x
        \\#define TEXT(x) TEXT_(x)
        \\#define LEVEL 0
        \\#pragma comment(lib, STEM DEBUG) // the library
        \\#pragma comment(linker, "/alternatename:a=b")
        \\#pragma comment(user, "me")
        \\#pragma detect_mismatch("LEVEL", TEXT(LEVEL))
        \\__pragma(comment(lib, "x\\y.lib")) int
    }}, o);
    try b.p.run("main.cc");
    try std.testing.expectEqual(0, b.log.errors);
    const list = b.p.for_linker.slice();
    try std.testing.expectEqual(4, list.len);
    for (list, [_][]const u8{ "/DEFAULTLIB:\"libcpmt\"", "/alternatename:a=b", "/FAILIFMISMATCH:\"LEVEL=0\"", "/DEFAULTLIB:\"x\\y.lib\"" }) |s, want| {
        try std.testing.expectEqualStrings(want, b.symbols.text(s));
    }
}

test "what ## makes and is no token" {
    // wtypes.h: wrong only where it is used, and then a comment with Microsoft's extensions.
    const o: pp.Options = .{ .features = .{ .ms_extensions = true } };
    const c = "#define C /##/\n#define D C\n";
    try expectMacro(c ++ "int", "int");
    try expectError(c ++ "C int", "which is no token");
    try expectText(&.{.{ "main.cc", c ++ "a C it's (\nb D c\nd" }}, o, "a b d");
    try expectText(&.{.{ "main.cc", "#define F(x) /##x\na F(/) b\nc" }}, o, "a c");
}

test "errors" {
    try expectError("#error bad\n", "#error");
    try expectError("#if 1\n", "no #endif");
    try expectError("#define F(x) x\nF(1,2)", "too many");
    try expectError("#define F(x) x\nF(1", "no ')'");
    try expectError("#include <nothing.h>\n", "not found");
    try expectError("#define A - ## >>\nA", "no token");
    try expectError("#if 1/0\n#endif", "division");
}

test "two closing angles" {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var b: testkit.Bench = undefined;
    try b.setup(&a, &.{.{ "main.cc", "class >> > alignof" }}, .{});
    try b.p.run("main.cc");
    const t = b.p.out.slice();
    try std.testing.expectEqual(@as(usize, 6), t.len);
    try std.testing.expect(t[0].kind == .kw_class and t[4].kind == .kw_alignof);
    try std.testing.expect(t[1].flags.glued and !t[2].flags.glued and !t[3].flags.glued);
    const at = b.p.where(t[4].loc);
    try std.testing.expect(at.line == 1 and at.column == 12);
}
