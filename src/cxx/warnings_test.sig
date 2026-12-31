//! Tests of the warnings.
//!
//!     sig build test-cxx

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const testkit = @import("testkit.sig");

var bench: testkit.Bench = undefined;
var program: unit.Unit = undefined;

/// With these flags the program has these messages, in this order: a line, and a part of the text.
/// None of them is an error, unless `errors` says how many.
fn says(flags: []const []const u8, src: []const u8, expected: []const struct { u32, []const u8 }, errors: u32) !void {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var options: pp.Options = .{};
    for (flags) |f| try std.testing.expect(options.features.warnings.flag(f));
    try bench.setup(&a, &.{.{ "main.cc", src }}, options);
    try bench.p.run("main.cc");
    program = try .init(&a, &bench.symbols, &bench.log, .{}, options.features, bench.p.out.slice(), .small);
    program.warnings = &bench.p.warnings;
    var p: parser.Parser = try .init(&a, &program);
    try decls.translationUnit(&p);
    const got = bench.log.list.slice();
    errdefer {
        std.debug.print("in the source:\n{s}\nthese were the messages:\n", .{src});
        for (got) |m| std.debug.print("line {d}: {s} {s}\n", .{ bench.p.where(m.loc).line, m.text, bench.symbols.text(m.arg) });
    }
    try std.testing.expectEqual(errors, bench.log.errors);
    try std.testing.expectEqual(expected.len, got.len);
    for (got, expected) |m, e| {
        try std.testing.expectEqual(e[0], bench.p.where(m.loc).line);
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try base.Log.write(m, &bench.symbols, &w);
        try std.testing.expect(std.mem.indexOf(u8, w.buffered(), e[1]) != null);
    }
}

test "ways to the end of a function" {
    try says(&.{},
        \\int a(int x) { if (x) return 1; }
        \\int b(int x) { while (true) { if (x) break; } }
        \\int c(int x) { switch (x) { case 1: return 1; } }
        \\int main() {}
    , &.{ .{ 1, "not on every way" }, .{ 2, "not on every way" }, .{ 3, "not on every way" } }, 0);
    try says(&.{ "-Wall", "-Wextra" },
        \\[[noreturn]] void end(); enum class E { x, y }; struct Fatal { ~Fatal() __attribute__((noreturn)); int n; };
        \\int a(int x) { if (x) return 1; else return 2; }
        \\int b(int x) { for (;;) { if (x) return 1; switch (x) { case 2: break; } } }
        \\int c(E e) { switch (e) { case E::x: return 1; case E::y: return 2; } }
        \\int d(int x) { switch (x) { case 1: return 1; break; default: return 3; } }
        \\int e() { end(); } int f() { throw 1; } int g() { __builtin_unreachable(); } int h() { Fatal(); }
        \\template <int N> int i() { if constexpr (N + 1 > 1) return 1; else return 2; } int j() { return i<0>() + i<3>(); }
        \\int k() { do { return 1; } while (false); } int l() { try { return 1; } catch (...) { throw; } }
        \\auto m = [](int x) { return x; };
    , &.{}, 0);
}

test "values and variables that nobody uses" {
    try says(&.{ "-Wall", "-Wextra" },
        \\struct Guard { Guard(); ~Guard(); };
        \\int f(int a, int b, int) {
        \\  int x = 1;
        \\  int y = a; [[maybe_unused]] int z = 2; __attribute__((unused)) int v; Guard g; int w = 1; auto l = [&] { return w; }; l();
        \\  y == 2;
        \\  y + 1;
        \\  y = y;
        \\  return y;
        \\}
        \\int g([[maybe_unused]] int a) { return 0; }
    , &.{ .{ 2, "parameter 'b'" }, .{ 3, "variable 'x'" }, .{ 5, "comparison" }, .{ 6, "nobody uses this value" }, .{ 7, "'y' is given its own value" } }, 0);
}

test "variables without a value" {
    try says(&.{"-Wall"},
        \\void set(int &); int one(int);
        \\int a() { int x; return x; }
        \\int b(int c) { int x; if (c) x = 1; return x; }
        \\int d() { int x; set(x); return x; }
        \\int e(int c) { int x; if (c) return one(x); x = 1; return x; }
        \\int f() { int x, y = 1; x += y; return x; }
        \\int g() { int x; (void)x; for (x = 0; x < 3; x++) {} return x; }
    , &.{ .{ 2, "'x' has no value" }, .{ 5, "'x' has no value" }, .{ 6, "'x' has no value" } }, 0);
}

test "comparisons and brackets" {
    try says(&.{ "-Wall", "-Wextra" },
        \\int f(int i, unsigned u, unsigned char c, bool a, bool b) {
        \\  int n = 0;
        \\  if (i < u) n++;
        \\  if (c < u || 5 > u || i == 3u || (i & 7) < u || (unsigned)i < u) n++;
        \\  if (n = i) n++;
        \\  if ((n = i)) n++;
        \\  if (a || b && i) n++;
        \\  if (i & 1 == 0) n++;
        \\  if ((a && b) || (i & 1) == 0) n++;
        \\  return n / 0;
        \\}
    , &.{ .{ 3, "signed" }, .{ 5, "assignment" }, .{ 7, "'||'" }, .{ 8, "comparison goes before" }, .{ 10, "divides by zero" } }, 0);
}

test "enumerations, classes and names" {
    try says(&.{ "-Wall", "-Wshadow" },
        \\enum E { p, q, r }; struct A { virtual void f(); }; struct B { virtual void f() = 0; virtual ~B(); }; struct C final : A {};
        \\int s(E e) { switch (e) { case p: return 1; case r: break; } return 0; }
        \\int t(E e) { switch (e) { case p: return 1; default: return 0; } }
        \\void d(A *a) { delete a; }
        \\void d(B *b, C *c) { delete b; delete c; }
        \\struct M { int one, two; M() : two(1), one(2) {} M(int) : one(1), two(2) {} };
        \\int h(int a) { { int a = 1; if (a) return a; } auto l = [] { int a = 2; return a; }; return a + l(); }
    , &.{ .{ 2, "'q'" }, .{ 4, "no virtual destructor" }, .{ 6, "'one'" }, .{ 7, "'a' hides" } }, 0);
}

test "formats" {
    try says(&.{},
        \\extern "C" int printf(const char *, ...); extern "C" int fprintf(void *, const char *, ...);
        \\void f(const char *s, long l, double d, float g, void *p, short h, wchar_t *w) {
        \\  printf("%s %ld %5.2f %g %p %d %% %-*d %lld %zu %c\n", s, l, d, g, p, h, 3, 4, 5ll, sizeof l, 'x');
        \\  printf("%d\n", l);
        \\  printf("%s\n", 1);
        \\  fprintf(p, "%d %d\n", 1);
        \\  printf("%d\n", 1, 2);
        \\  printf(s);
        \\  printf("%f\n", 1);
        \\}
    , &.{ .{ 4, "'%d'" }, .{ 5, "'%s'" }, .{ 6, "more values" }, .{ 7, "does not use" }, .{ 8, "no text of the program" }, .{ 9, "'%f'" } }, 0);
}

test "warnings are switched on and off" {
    const src =
        \\#pragma GCC diagnostic push
        \\#pragma GCC diagnostic ignored "-Wunused-variable"
        \\void f() { int x = 1; }
        \\#pragma GCC diagnostic pop
        \\void g() { int x = 1; }
        \\#define QUIET _Pragma("clang diagnostic push") _Pragma("clang diagnostic ignored \"-Wunused\"") int x = 1; _Pragma("clang diagnostic pop")
        \\void h() { QUIET int y = 1; }
        \\template <class T> int t(T a, unsigned b) { return a < b; } int u = t(1, 2) + t(2, 1);
    ;
    try says(&.{}, src, &.{}, 0);
    try says(&.{"-Wall"}, src, &.{ .{ 5, "'x'" }, .{ 7, "'y'" } }, 0);
    try says(&.{ "-Wall", "-Wextra", "-w" }, src, &.{}, 0);
    try says(&.{ "-Wall", "-Werror", "-Wno-error=unused-variable", "-Wsign-compare" }, src, &.{ .{ 5, "'x'" }, .{ 7, "'y'" }, .{ 8, "signed" }, .{ 8, "this is in" } }, 1);
}
