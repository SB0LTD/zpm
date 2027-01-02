//! Tests of C++20 modules in the front end: what an importer sees, what is one thing though two units
//! declare it, and the names in object files. All units are texts in memory; those that are imported are
//! read from their source, as a build does it that has no module files yet.
//!
//!     sig build test-cxx

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");
const pp_modules = @import("pp_modules.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const mangle = @import("mangle.sig");
const modules = @import("modules.sig");
const testkit = @import("testkit.sig");

const none = base.none;
const FileText = testkit.FileText;

/// `m.cc` has module `m`, `m-p.cc` its partition `p`.
fn find(ctx: *anyopaque, name: []const u8) ?[]const u8 {
    const buf: *[64]u8 = @ptrCast(@alignCast(ctx));
    const k = std.mem.indexOfScalar(u8, name, ':') orelse return std.fmt.bufPrint(buf, "{s}.cc", .{name}) catch null;
    return std.fmt.bufPrint(buf, "{s}-{s}.cc", .{ name[0..k], name[k + 1 ..] }) catch null;
}

const Program = struct {
    arena: base.Arena,
    bench: testkit.Bench,
    u: unit.Unit,
    p: parser.Parser,
    path: [64]u8,

    /// The first file is the one that is compiled.
    fn read(x: *Program, list: []const FileText) !void {
        x.arena = .{ .mem = &testkit.memory };
        const options: pp.Options = .{ .modules = .{ .ctx = &x.path, .find = find }, .dirs = &.{.{ .path = "inc", .system = true }} };
        try x.bench.setup(&x.arena, list, options);
        x.bench.p.run(list[0][0]) catch |e| return if (e == error.Invalid) {} else e;
        if (x.bench.log.errors != 0) return;
        x.u = try .init(&x.arena, &x.bench.symbols, &x.bench.log, .{}, options.features, x.bench.p.out.slice(), .small);
        x.u.lines = &x.bench.p;
        x.p = try .init(&x.arena, &x.u);
        try modules.begin(&x.arena, &x.p, x.bench.p.modules.?);
        try decls.translationUnit(&x.p);
    }
    fn print(x: *Program) void {
        for (x.bench.log.list.slice()) |m| {
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            base.Log.write(m, &x.bench.symbols, &w) catch {};
            std.debug.print("line {d}: {s}\n", .{ x.bench.p.where(m.loc).line, w.buffered() });
        }
    }
    /// The function `name` that has a body.
    fn function(x: *Program, name: []const u8) ?u32 {
        for (0..x.u.decls.len) |i| {
            const d: u32 = @intCast(i);
            const y = x.u.decl(d);
            if (y.kind == .function and y.name != none and std.mem.eql(u8, x.u.text(y.name), name) and x.u.funcOf(d).body != none) return d;
        }
        return null;
    }
};

/// Too large for the stack of a test.
var program: Program = undefined;

fn good(list: []const FileText) !void {
    try program.read(list);
    if (program.bench.log.errors == 0) return;
    program.print();
    return error.TestUnexpectedResult;
}
/// The first error has `part` in it.
fn bad(list: []const FileText, part: []const u8) !void {
    try program.read(list);
    for (program.bench.log.list.slice()) |m| if (m.severity == .err) {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try base.Log.write(m, &program.bench.symbols, &w);
        if (std.mem.indexOf(u8, w.buffered(), part) != null) return;
        break;
    };
    program.print();
    std.debug.print("expected an error with: {s}\n", .{part});
    return error.TestUnexpectedResult;
}
fn symbol(name: []const u8, want: []const u8) !void {
    const d = program.function(name) orelse return error.TestUnexpectedResult;
    var buf: [512]u8 = undefined;
    var m: mangle.Mangler = .init(&program.u, &buf);
    try std.testing.expectEqualStrings(want, try m.symbol(d, .plain));
}

const simple: FileText = .{ "m.cc",
    \\module;
    \\#include <h.h>
    \\#define HIDDEN 1
    \\export module m;
    \\export int one() { return deep(); }
    \\int two() { return 2; }
    \\export namespace n { inline int three() { return two() + 1; } struct S { int f() { return 4; } int g(); }; }
    \\export { constexpr int four = 4; template <class T> T same(T x) { return x + two() - two(); } }
    \\namespace n { int S::g() { return 5; } }
    \\export const int five = 5;
    \\static int alone() { return 6; }
};
const header: FileText = .{ "inc/h.h",
    \\#ifndef H
    \\#define H
    \\struct shared { int a; };
    \\inline int deep() { return 1; }
    \\typedef unsigned word;
    \\#endif
};

test "what an importer sees" {
    try good(&.{ .{ "main.cc",
        \\import m;
        \\#ifdef HIDDEN
        \\#error a macro came along
        \\#endif
        \\static_assert(four == 4 && five == 5 && n::three);
        \\int two(char);
        \\int main() { n::S s; return one() + n::three() + s.f() + s.g() + same(1); }
    }, simple, header });
    try bad(&.{ .{ "main.cc", "import m;\nint main() { return two(); }" }, simple, header }, "two");
    try bad(&.{ .{ "main.cc", "import m;\nint main() { return deep(); }" }, simple, header }, "deep");
    try bad(&.{ .{ "main.cc", "import m;\nshared x;" }, simple, header }, "");
    try bad(&.{ .{ "main.cc", "import m;\nint main() { return alone(); }" }, simple, header }, "alone");
    try bad(&.{ .{ "main.cc", "import none;" }, simple }, "none");
    // Its own units see all of it, but not what it includes.
    try good(&.{ .{ "main.cc", "module m;\nint seven() { return two() + 5; }" }, simple, header });
    try bad(&.{ .{ "main.cc", "module m;\nint seven() { return deep(); }" }, simple, header }, "deep");
}

test "the same header here and there" {
    try good(&.{ .{ "main.cc",
        \\#include <h.h>
        \\import m;
        \\shared s;
        \\word w;
        \\int main() { return deep() + one() + s.a; }
    }, simple, header });
    try good(&.{ .{ "main.cc", "import m;\n#include <h.h>\nint main() { return deep() + shared().a; }" }, simple, header });
    // Other files may call something else a word.
    try good(&.{ .{ "main.cc", "import m;\ntypedef char word;\nstatic_assert(sizeof(word) == 1);\nstruct two { };" }, simple, header });
    // A header unit brings its macros and its names.
    try good(&.{ .{ "main.cc",
        \\import <h.h>;
        \\#ifndef H
        \\#error no macro
        \\#endif
        \\import m;
        \\shared s;
        \\int main() { return deep() + one(); }
    }, simple, header });
}

test "names in object files" {
    try good(&.{ .{ "main.cc",
        \\export module a.b;
        \\import m;
        \\struct T { int f() { return 1; } };
        \\export int f(T, T*, n::S) { return 1; }
        \\namespace n { int gg(T) { return 1; } }
        \\extern "C" int c() { return 1; }
        \\extern "C++" { int cc() { return 1; } }
        \\export template <class X> int h(X) { return 1; }
        \\int k = h(1);
    }, simple, header });
    const u = &program.u;
    try symbol("gg", "_ZN1nW1aW1b2ggES1_1T");
    try symbol("c", "c");
    try symbol("cc", "_Z2ccv");
    try symbol("h", "_ZW1aW1b1hIiEiT_");
    try symbol("one", "_ZW1m3onev");
    try symbol("deep", "_Z4deepv");
    var buf: [100]u8 = undefined;
    var m: mangle.Mangler = .init(u, &buf);
    const own = u.mods.?.own();
    try std.testing.expectEqualStrings("_ZGIW1aW1b", try m.ofModule(own.name, own.part));
    var i: u32 = 0;
    try std.testing.expectEqualStrings("m", u.text(u.mods.?.nextImport(&i).?.name));
    try std.testing.expect(u.mods.?.nextImport(&i) == null);
}

test "what is made elsewhere" {
    try good(&.{ .{ "main.cc", "import m;\nint main() { n::S s; return one() + s.f() + n::three(); }" }, simple, header });
    const u = &program.u;
    for ([_][]const u8{ "one", "f", "g", "three" }) |name| try std.testing.expect(modules.elsewhere(u, program.function(name).?));
    try std.testing.expect(!modules.elsewhere(u, program.function("main").?));
    // In a module the body in the class does not say `inline`.
    try std.testing.expect(!u.decl(program.function("f").?).flags.@"inline" and u.decl(program.function("three").?).flags.@"inline");
}

test "partitions" {
    const parts = [_]FileText{
        .{ "m.cc", "export module m;\nexport import :p;\nimport :q;\nexport int f() { return p() + q() + inner(); }\nmodule :private;\nint q2() { return q(); }" },
        .{ "m-p.cc", "export module m:p;\nexport int p() { return 1; }\nint inner() { return 2; }" },
        .{ "m-q.cc", "module m:q;\nint q() { return 3; }" },
    };
    try good(&([_]FileText{.{ "main.cc", "import m;\nint main() { return f() + p(); }" }} ++ parts));
    try good(&parts);
    try bad(&([_]FileText{.{ "main.cc", "import m;\nint main() { return q(); }" }} ++ parts), "q");
    try bad(&([_]FileText{.{ "main.cc", "import m;\nint main() { return inner(); }" }} ++ parts), "inner");
}

test "calls that find a function by its arguments" {
    try good(&.{ .{ "main.cc",
        \\import m;
        \\int main() { return call(make()); }
    }, .{ "m.cc",
        \\export module m;
        \\import other;
        \\export auto make() { return n::S(); }
        \\template <class T> int local(T) { return 1; }
        \\export template <class T> int call(T x) { return show(x) + local(x); }
    }, .{ "other.cc",
        \\export module other;
        \\export namespace n { struct S { }; int show(S) { return 1; } }
    } });
}

test "what cannot be" {
    try bad(&.{.{ "main.cc", "export int x;" }}, "'export' stands");
    try bad(&.{.{ "main.cc", "module;\nexport module m;\nexport static int x;" }}, "cannot be exported");
    try bad(&.{.{ "main.cc", "export module m;\nexport { export int x; }" }}, "exported already");
    try bad(&.{.{ "main.cc", "export module m;\nnamespace { export int x; }" }}, "unnamed namespace");
}

test "a module of the library" {
    try good(&.{ .{ "main.cc",
        \\import lib;
        \\int main() { return std::f() + int(sizeof(std::S)); }
    }, .{ "lib.cc", "module;\n#include <l.h>\nexport module lib;\n#pragma sig export std\n" }, .{ "inc/l.h", "namespace std { inline int f() { return 1; } struct S { }; }\nint printf(const char*, ...);" } });
    var i: u32 = 0;
    try std.testing.expect(program.u.mods.?.nextImport(&i) == null);
    try bad(&.{ .{ "main.cc", "import lib;\nint main() { return printf(\"\"); }" }, .{ "lib.cc", "module;\n#include <l.h>\nexport module lib;\n#pragma sig export std\n" }, .{ "inc/l.h", "int printf(const char*, ...);" } }, "printf");
}
