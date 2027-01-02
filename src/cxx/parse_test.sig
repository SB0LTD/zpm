//! Tests of the front end from the text of a program on: parser, classes, overloads, constants
//! and templates. What a program means is asked by its own `static_assert`.
//!
//!     sig build test-cxx

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const mangle = @import("mangle.sig");
const testkit = @import("testkit.sig");

const Program = struct {
    arena: base.Arena,
    bench: testkit.Bench,
    u: unit.Unit,

    /// Reads a program. Errors in it are in `bench.log`.
    fn read(x: *Program, src: []const u8) !void {
        x.arena = .{ .mem = &testkit.memory };
        const options: pp.Options = .{};
        try x.bench.setup(&x.arena, &.{.{ "main.cc", src }}, options);
        try x.bench.p.run("main.cc");
        try std.testing.expectEqual(0, x.bench.log.errors);
        x.u = try .init(&x.arena, &x.bench.symbols, &x.bench.log, .{}, options.features, x.bench.p.out.slice(), .small);
        x.u.lines = &x.bench.p;
        var p: parser.Parser = try .init(&x.arena, &x.u);
        try decls.translationUnit(&p);
    }

    fn print(x: *Program) void {
        for (x.bench.log.list.slice()) |m| {
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            base.Log.write(m, &x.bench.symbols, &w) catch {};
            std.debug.print("line {d}: {s}\n", .{ x.bench.p.where(m.loc).line, w.buffered() });
        }
    }
};

/// Says which source it was: a test has many.
fn failed(src: []const u8) void {
    std.debug.print("in the source:\n{s}\n", .{src});
}

fn good(src: []const u8) !void {
    errdefer failed(src);
    var x: Program = undefined;
    try x.read(src);
    if (x.bench.log.errors == 0) return;
    x.print();
    return error.TestUnexpectedResult;
}

/// The first error has `part` in it.
fn bad(src: []const u8, part: []const u8) !void {
    errdefer failed(src);
    var x: Program = undefined;
    try x.read(src);
    if (x.bench.log.errors != 0) for (x.bench.log.list.slice()) |m| if (m.severity == .err) {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try base.Log.write(m, &x.bench.symbols, &w);
        if (std.mem.indexOf(u8, w.buffered(), part) != null) return;
        break;
    };
    x.print();
    std.debug.print("expected an error with: {s}\n", .{part});
    return error.TestUnexpectedResult;
}

/// One of the functions called `name` that are needed has this symbol.
fn symbol(src: []const u8, name: []const u8, want: []const u8) !void {
    errdefer failed(src);
    var x: Program = undefined;
    try x.read(src);
    if (x.bench.log.errors != 0) {
        x.print();
        return error.TestUnexpectedResult;
    }
    var i: u32 = 0;
    while (i < x.u.decls.len) : (i += 1) {
        const d = x.u.decl(i);
        if (d.kind != .function or d.name == base.none or !std.mem.eql(u8, x.u.text(d.name), name)) continue;
        if (x.u.funcOf(i).body == base.none) continue;
        var buf: [512]u8 = undefined;
        var m: mangle.Mangler = .init(&x.u, &buf);
        const s = try m.symbol(i, .plain);
        if (std.mem.eql(u8, s, want)) return;
        std.debug.print("found  {s}\n", .{s});
    }
    // Without a name above: no such function has a body, its call was lost.
    std.debug.print("wanted {s}\n", .{want});
    return error.TestUnexpectedResult;
}

test "declarations" {
    try good(
        \\int a, *b = &a, c[3] = {1, 2, 3};
        \\const char *const names[] = {"one", "two"};
        \\int (*fp)(int, char), (&r)[3] = c;
        \\typedef unsigned long long u64;
        \\using callback = void (*)(u64);
        \\extern "C" int puts(const char *);
        \\extern "C" { void abort() noexcept; }
        \\static_assert(sizeof(names) == 16);
        \\static_assert(sizeof(u64) == 8 && sizeof(callback) == sizeof(void *));
        \\enum color { red, green = 5, blue };
        \\enum class small : unsigned char { x = 200 };
        \\static_assert(blue == 6 && sizeof(small) == 1);
        \\auto trailing(int x) -> long { return x; }
        \\static_assert(sizeof(trailing(1)) == sizeof(long));
        \\int main() { return trailing(c[1]) + r[0]; }
    );
    try bad("int x; int x;", "");
    try bad("int f() { return y; }", "y");
    try bad("void f() { undefined_type z; }", "");
}

test "declaration or expression" {
    try good(
        \\struct T { T(int); T(); int m; };
        \\int g(int);
        \\void f(int a) {
        \\    T(b);
        \\    b.m = 1;
        \\    T(a).m;
        \\    T q(T());
        \\    int n(3), *p(&n);
        \\    T w((T()));
        \\    w.m = n;
        \\    g(a), n;
        \\    int(n) + 1;
        \\}
    );
    // The most vexing parse: `q` is a function.
    try bad("struct T { int m; }; void f() { T q(T()); q.m = 1; }", "");
    try good(
        \\template<int N> struct A { static constexpr int v = N; };
        \\static_assert(A<(3 > 2)>::v == 1);
        \\static_assert(A<A<4>::v>::v == 4);
    );
}

test "scopes and lookup by arguments" {
    try good(
        \\namespace a {
        \\    struct S {};
        \\    constexpr int f(S) { return 1; }
        \\    constexpr int f(int) { return 2; }
        \\    inline namespace v1 { constexpr int deep = 7; }
        \\}
        \\namespace b { using namespace a; constexpr int deeper = deep; }
        \\namespace c = a::v1;
        \\static_assert(b::deep == 7 && b::deeper == 7 && c::deep == 7);
        \\static_assert(sizeof(a::S) == 1);
        \\using a::f;
        \\static_assert(f(3) == 2);
        \\void t() { f(a::S()); }
        \\namespace d { void h() { a::S s; f(s); } }
        \\int x = 1;
        \\void u() { int x = 2; ::x = x; { using namespace a; int y = deep; ::x = y; } }
    );
    try bad("namespace a { int f(int); } int x = f(1);", "f");
    try bad("namespace a { int n; } namespace b { int n; } using namespace a; using namespace b; int x = n;", "");
    try good("namespace a { typedef long o; struct q {}; typedef q r; } using namespace a; typedef a::o o; typedef a::r r; o f(o x) { return x; } int h(r) { return sizeof(o); }");
    try bad("namespace a { typedef long o; } using namespace a; typedef int o; o f();", "");
    try good("inline void *operator new(unsigned long, void *p) { return p; } struct alignas(64) C { int x; C(); }; C *m(void *p) { return new (p) C; }");
    try good("template <class T> struct M { T a[4]; void f() { ::new (&a[1]) T(); } }; inline void *operator new(unsigned long, void *p) { return p; } void g(M<long> &m) { m.f(); }");
}

test "classes" {
    try good(
        \\struct A { char c; int i; double d; };
        \\static_assert(sizeof(A) == 16 && alignof(A) == 8);
        \\struct B : A { char e; };
        \\static_assert(sizeof(B) == 24);
        \\struct Empty {};
        \\struct C : Empty { int i; };
        \\static_assert(sizeof(C) == 4);
        \\struct V { virtual ~V(); virtual int f() const = 0; int i; };
        \\static_assert(sizeof(V) == 16);
        \\struct W final : V { int f() const override { return i + g(); } int g() const { return 1; } };
        \\static_assert(__is_abstract(V) && !__is_abstract(W) && __is_final(W));
        \\static_assert(__is_base_of(V, W) && __is_polymorphic(W));
        \\struct Bits { unsigned a : 3; unsigned b : 7; unsigned : 0; unsigned c : 1; };
        \\static_assert(sizeof(Bits) == 8);
        \\union U { int i; char c[7]; };
        \\static_assert(sizeof(U) == 8);
        \\struct Anon { int k; union { int a; float b; }; };
        \\int get(Anon &x) { return x.a + x.k; }
        \\struct N { struct In { int z; }; static int count; In in; int sum() const { return in.z + late; } int late = 4; };
        \\int N::count = 3;
        \\int use(const V &v, N n) { return v.f() + n.sum() + N::count; }
        \\int make() { W w; return use(w, N()); }
    );
    try bad("struct V { virtual void f() = 0; }; V v;", "");
    try bad("struct A { void f() override; };", "overrides nothing");
    try bad("struct A final {}; struct B : A {};", "");
    try bad("struct A { int x; }; int f(A a) { return a.y; }", "y");
}

test "special members" {
    try good(
        \\struct Plain { int a; };
        \\static_assert(__is_trivially_copyable(Plain) && __is_trivially_constructible(Plain, const Plain &));
        \\struct Own { Own(); Own(Own &&) noexcept; ~Own(); };
        \\static_assert(!__is_trivially_copyable(Own));
        \\static_assert(!__is_constructible(Own, const Own &) && __is_constructible(Own, Own));
        \\static_assert(__is_nothrow_constructible(Own, Own) && !__is_nothrow_constructible(Own));
        \\struct Holder { Own o; int n = 3; };
        \\static_assert(!__is_constructible(Holder, Holder &) && !__is_assignable(Holder &, Holder));
        \\struct No { No(const No &) = delete; No() = default; };
        \\static_assert(__is_constructible(No) && !__is_constructible(No, No));
        \\struct Base { Base(int); };
        \\struct Derived : Base { using Base::Base; int k = 1; };
        \\Derived d(4);
        \\struct Deleg { int v; Deleg(int a, int b) : v(a + b) {} Deleg() : Deleg(1, 2) {} };
        \\Deleg e;
        \\Holder move(Holder h) { Holder x = static_cast<Holder &&>(h); return x; }
    );
    try bad("struct A { A(const A &) = delete; A(); }; void f(A); void g() { A a; f(a); }", "deleted");
    try bad("struct A { A(int); }; A a;", "");
    try bad("struct A { explicit A(int); }; A a = 3;", "");
}

test "overloads and conversions" {
    try good(
        \\template<int N> struct is { static constexpr int n = N; };
        \\is<1> f(int); is<2> f(double); is<3> f(const char *); is<4> f(...); is<5> f(bool);
        \\static_assert(decltype(f('a'))::n == 1);
        \\static_assert(decltype(f(1.0f))::n == 2);
        \\static_assert(decltype(f("x"))::n == 3);
        \\int *ip;
        \\static_assert(decltype(f(ip))::n == 5);
        \\struct S {} s;
        \\static_assert(decltype(f(s))::n == 4);
        \\is<1> r(int &); is<2> r(const int &); is<3> r(int &&);
        \\int i; const int ci = 0;
        \\static_assert(decltype(r(i))::n == 1 && decltype(r(ci))::n == 2 && decltype(r(3))::n == 3);
        \\struct A {}; struct B : A {}; struct C : B {};
        \\is<1> up(A *); is<2> up(B *); is<3> up(void *);
        \\C *c;
        \\static_assert(decltype(up(c))::n == 2);
        \\struct From { From(int); }; struct To { operator int() const; };
        \\is<1> conv(From); is<2> conv(const char *);
        \\static_assert(decltype(conv(1))::n == 1);
        \\int from_to = To();
        \\struct M { is<1> m(); is<2> m() const; };
        \\M m; const M cm = {};
        \\static_assert(decltype(m.m())::n == 1 && decltype(cm.m())::n == 2);
        \\struct Num { int v; };
        \\Num operator+(Num a, Num b) { return Num{a.v + b.v}; }
        \\bool operator==(const Num &a, const Num &b) { return a.v == b.v; }
        \\bool q = Num{1} + Num{2} == Num{3} && Num{1} != Num{2};
        \\void (*pick)(int *) = nullptr;
        \\int g(int); double g(double);
        \\double (*pg)(double) = g;
    );
    try bad("void f(int, double); void f(double, int); void g() { f(1, 1); }", "ambiguous");
    try bad("void f(char *); void g() { f(3); }", "");
    try bad("int x{3.5};", "braces");
    try bad("char c{300};", "braces");
}

test "constants" {
    try good(
        \\constexpr int fact(int n) { return n <= 1 ? 1 : n * fact(n - 1); }
        \\static_assert(fact(10) == 3628800);
        \\constexpr unsigned gcd(unsigned a, unsigned b) { while (b) { unsigned t = a % b; a = b; b = t; } return a; }
        \\static_assert(gcd(48, 36) == 12);
        \\constexpr int sum(int n) { int s = 0; for (int i = 0; i < n; ++i) { if (i == 5) continue; if (i > 8) break; s += i; } return s; }
        \\static_assert(sum(100) == 31);
        \\constexpr const int &max(const int &a, const int &b) { return a < b ? b : a; }
        \\static_assert(max(3, 8) == 8 && max(max(9, 2), 4) == 9);
        \\constexpr int table[] = {2, 3, 5, 7};
        \\static_assert(table[2] == 5 && *(table + 3) == 7);
        \\constexpr unsigned long length(const char *s) { const char *e = s; while (*e) ++e; return e - s; }
        \\static_assert(length("hello") == 5);
        \\constexpr void put(int *p, int v) { *p = v; }
        \\constexpr int through() { int x = 1; put(&x, 6); return x; }
        \\static_assert(through() == 6);
        \\static_assert(static_cast<unsigned char>(257) == 1 && -7 / 2 == -3 && -7 % 2 == -1 && (-8 >> 1) == -4);
        \\static_assert(1.5 + 2.25 == 3.75 && static_cast<int>(2.9) == 2);
        \\static_assert(__builtin_popcount(255) == 8 && __builtin_clz(1) == 31 && __builtin_ctzll(8) == 3);
        \\int sized[fact(3)];
        \\static_assert(sizeof(sized) == 24);
        \\static_assert(0xffffffffffffffffull == ~0ull && 'a' == 97 && u8'a' == 97 && L'\x20' == 32);
    );
    try bad("static_assert(1 / 0);", "");
    try bad("constexpr int f(int n) { return f(n + 1); } static_assert(f(0));", "");
    try bad("constexpr int m = 2147483647 + 1;", "overflow");
    try bad("int n; static_assert(n == 0);", "");
    try bad("static_assert(sizeof(int) == 5, \"size\");", "static assertion failed");
    try bad("constexpr const int *f() { int x = 1; return &x; } static_assert(*f() == 1);", "");
}

test "objects in constants" {
    try good(
        \\struct P { int a; constexpr P(int x) : a(x) {} constexpr int twice() const { return 2 * a; } };
        \\constexpr P p(3);
        \\static_assert(p.a == 3 && p.twice() == 6 && P(4).a == 4);
        \\constexpr P list[] = {1, P(2), 3};
        \\static_assert(list[1].a + list[2].twice() == 8);
        \\struct Q { int x, y = 7; P z{x + 1}; char s[4]; };
        \\constexpr Q q{5, 6, 2, "ab"};
        \\static_assert(q.x == 5 && q.y == 6 && q.z.a == 2 && q.s[1] == 'b' && q.s[3] == 0);
        \\constexpr Q r{1};
        \\static_assert(r.y == 7 && r.z.a == 2 && r.s[0] == 0);
        \\constexpr Q many[2] = {{4}};
        \\static_assert(many[0].x == 4 && many[1].y == 7 && many[1].z.a == 1);
        \\constexpr const Q *at = &many[1];
        \\static_assert(at->y == 7 && at - many == 1 && &many[0].x != &many[1].x);
        \\struct Zero { int n; double d; int *p; };
        \\constexpr Zero zero = Zero();
        \\static_assert(zero.n == 0 && zero.d == 0 && zero.p == nullptr);
    );
    // Bases, copies, assignment, members that are changed.
    try good(
        \\struct A { int a = 1; constexpr int get() const { return a; } };
        \\struct B { int b; constexpr B(int n) : b(n) {} };
        \\struct C : A, B { int c; constexpr C(int n) : B(n + 1), c(n) {} constexpr C() : C(9) {} };
        \\constexpr C c(5);
        \\static_assert(c.a == 1 && c.b == 6 && c.c == 5 && c.get() == 1);
        \\constexpr const B &as_b = c;
        \\constexpr const B *to_b = &c;
        \\static_assert(as_b.b == 6 && to_b->b == 6 && static_cast<const C *>(to_b)->c == 5 && C().b == 10);
        \\constexpr int change() { C x(1), y = x; y.b += 10; x = y; x.a++; return x.a * 100 + x.b; }
        \\static_assert(change() == 212);
        \\struct D { int n; constexpr D(int x) : n(x) {} constexpr D(const D &o) : n(o.n + 1) {} constexpr D &operator=(const D &o) { n = o.n * 2; return *this; } };
        \\struct Holds { D d; int m; };
        \\constexpr int copies() { Holds a{D(1), 5}, b = a; a = b; return a.d.n * 10 + b.d.n + a.m; }
        \\static_assert(copies() == 47);
        \\constexpr D made(int n) { D d(n); return d.n > 3 ? D(d.n) : D(0); }
        \\static_assert(made(4).n == 4 && made(2).n == 0);
        \\constexpr int by_value(D d, D e) { return d.n * 10 + e.n; }
        \\constexpr D one(1);
        \\static_assert(by_value(one, 5) == 25);
        \\struct Same : B { using B::B; int more = 3; };
        \\constexpr Same same(8);
        \\static_assert(same.b == 8 && same.more == 3);
    );
    // Arrays of functions, loops over ranges, structured bindings.
    try good(
        \\constexpr int sieve(int n) { bool no[50] = {}; int count = 0; for (int i = 2; i < n; i++) { if (no[i]) continue; ++count; for (int k = i * i; k < n; k += i) no[k] = true; } return count; }
        \\static_assert(sieve(50) == 15);
        \\constexpr int total() { int xs[] = {1, 2, 3}; for (int &x : xs) x *= 2; int s = 0; for (int x : xs) s += x; return s; }
        \\static_assert(total() == 12);
        \\template<class T, int N> struct array { T items[N]; constexpr const T *begin() const { return items; } constexpr const T *end() const { return items + N; } constexpr T &operator[](int i) { return items[i]; } constexpr const T &operator[](int i) const { return items[i]; } };
        \\constexpr array<int, 4> squares() { array<int, 4> r{}; for (int i = 0; i < 4; ++i) r[i] = i * i; return r; }
        \\constexpr auto sq = squares();
        \\static_assert(sq[3] == 9);
        \\constexpr int sum(const array<int, 4> &a) { int s = 0; for (auto x : a) s += x; return s; }
        \\static_assert(sum(sq) == 14);
        \\struct Pair { int a; char b; };
        \\constexpr int apart(Pair p) { auto [x, y] = p; auto &[z, w] = p; z = 4; return x * 100 + p.a * 10 + (y == w); }
        \\static_assert(apart({2, 'c'}) == 241);
        \\constexpr int grid() { int g[2][3] = {{1, 2, 3}, {4}}; g[1][2] = 9; return g[0][2] * 100 + g[1][0] * 10 + g[1][1] + g[1][2]; }
        \\static_assert(grid() == 349);
        \\constexpr int through(int Pair::*m, const Pair &p) { return p.*m; }
        \\static_assert(through(&Pair::a, Pair{6, 'x'}) == 6);
    );
    try good(
        \\constexpr int kind(int n) { int r = 0; switch (n) { case 1: r = 10; break; case 2 ... 4: r = 20; case 9: r += 1; break; default: r = -1; } return r; }
        \\static_assert(kind(1) == 10 && kind(3) == 21 && kind(9) == 1 && kind(7) == -1);
        \\enum class E { a, b };
        \\constexpr const char *text(E e) { switch (e) { case E::a: return "a"; case E::b: return "b"; } return ""; }
        \\static_assert(text(E::b)[0] == 'b');
        \\constexpr int loop() { int s = 0; for (int i = 0; i < 6; ++i) switch (i) { case 1: case 2: continue; case 4: return s; default: s += i; } return -1; }
        \\static_assert(loop() == 3);
        \\constexpr int none(int n) { switch (int k = n; k) { case 1: return 1; } return 2; }
        \\static_assert(none(1) == 1 && none(5) == 2);
    );
    // Unions, bit-fields, lambdas with captures, destructors, virtual functions.
    try good(
        \\union U { int i; float f; constexpr U(int n) : i(n) {} constexpr U(float x) : f(x) {} };
        \\constexpr U u(3), v(1.5f);
        \\static_assert(u.i == 3 && v.f == 1.5f);
        \\constexpr int swap() { U x(1); x.f = 2.5f; return static_cast<int>(x.f * 2); }
        \\static_assert(swap() == 5);
        \\struct Bits { unsigned a : 3, b : 5; int c : 4; };
        \\constexpr int bits() { Bits b{1, 2, -3}; b.a += 9; ++b.b; return b.a * 100 + b.b * 10 + b.c; }
        \\static_assert(bits() == 227);
        \\constexpr int captured(int n) { int m = 2; auto l = [n, &m](int k) { m += k; return n * m; }; return l(1) + m; }
        \\static_assert(captured(5) == 18);
        \\constexpr auto adds = [n = 4](int k) { return n + k; };
        \\static_assert(adds(3) == 7);
        \\struct Guard { int &n; constexpr Guard(int &x) : n(x) { n += 1; } constexpr ~Guard() { n *= 10; } };
        \\constexpr int guards() { int n = 0; { Guard a(n); Guard b(n); } Guard{n}, n += 5; return n; }
        \\static_assert(guards() == 2060);
        \\struct Base { constexpr virtual int f() const { return 1; } }; struct Derived : Base { int k = 6; constexpr int f() const override { return k; } };
        \\constexpr Derived derived;
        \\constexpr int ask(const Base &b) { return b.f(); }
        \\static_assert(ask(derived) == 6 && derived.Base::f() == 1);
        \\struct Shape { virtual int area() const = 0; }; struct Box : Shape { int s; constexpr Box(int n) : s(n) {} constexpr int area() const override { return s * s; } };
        \\constexpr Box box(3);
        \\static_assert(box.area() == 9);
    );
    try good(
        \\namespace std { template<class T> class initializer_list { const T *p; unsigned long n; public: constexpr const T *begin() const { return p; } constexpr const T *end() const { return p + n; } constexpr unsigned long size() const { return n; } }; }
        \\constexpr int most(std::initializer_list<int> xs) { int m = 0; for (int x : xs) if (x > m) m = x; return m; }
        \\static_assert(most({3, 8, 5}) == 8 && most({}) == 0);
        \\constexpr std::initializer_list<int> kept = {4, 5};
        \\static_assert(kept.size() == 2 && kept.begin()[1] == 5);
        \\struct Node { const Node *next; int v; };
        \\constexpr Node first{nullptr, 1}, second{&first, 2};
        \\static_assert(second.next->v == 1 && second.next == &first);
        \\struct Ref { const int &r; }; constexpr Ref ref{42};
        \\static_assert(ref.r == 42);
    );
    try bad("struct P { int a; }; constexpr int f() { P p; return p.a; } static_assert(f() == 0);", "without a value");
    try bad("constexpr int f() { int a[3] = {1, 2, 3}; return a[3]; } static_assert(f());", "outside");
    try bad("union U { int i; float f; }; constexpr U u{1}; static_assert(u.f == 1);", "");
    try bad("struct P { int a; }; int n; constexpr P p{n};", "no constant");
    try bad("struct P { int a; P(int n) : a(n) {} }; constexpr P p(1);", "not constexpr");
    try bad("struct P { int a; }; P p{1}; static_assert(p.a == 1);", "no constant");
    try bad("struct S { const int *p; }; constexpr S f() { int n = 1; return {&n}; } constexpr S s = f();", "over");
    try bad("constexpr int f(int n) { switch (n) { default: if (n) { case 1: return 1; } } return 0; } static_assert(f(1));", "not supported");
}

test "class templates" {
    try good(
        \\template<class T, class U> struct same { static constexpr bool value = false; };
        \\template<class T> struct same<T, T> { static constexpr bool value = true; };
        \\template<class T> struct remove_ref { using type = T; };
        \\template<class T> struct remove_ref<T &> { using type = T; };
        \\template<class T> struct remove_ref<T &&> { using type = T; };
        \\template<class T> using bare = typename remove_ref<T>::type;
        \\static_assert(same<bare<int &>, int>::value && same<bare<int &&>, int>::value && !same<bare<int *>, int>::value);
        \\template<class T> struct parts { static constexpr int n = 0; };
        \\template<class T, int N> struct parts<T[N]> { static constexpr int n = N; };
        \\template<class R, class... A> struct parts<R(A...)> { static constexpr int n = sizeof...(A); };
        \\template<class C, class T> struct parts<T C::*> { static constexpr int n = 100; };
        \\template<template<class> class X, class T> struct parts<X<T>> { static constexpr int n = 200; };
        \\struct K; template<class> struct box {};
        \\static_assert(parts<char[9]>::n == 9 && parts<void(int, int, char)>::n == 3 && parts<int K::*>::n == 100 && parts<box<int>>::n == 200);
        \\template<class T, int N = 4> struct vec {
        \\    T items[N];
        \\    using value_type = T;
        \\    int size() const { return N; }
        \\    T &at(int i);
        \\    template<class U> bool has(const U &u) const { for (int i = 0; i < size(); ++i) if (items[i] == u) return true; return false; }
        \\};
        \\template<class T, int N> T &vec<T, N>::at(int i) { return items[i]; }
        \\static_assert(sizeof(vec<short>) == 8 && sizeof(vec<vec<int, 2>, 3>) == 24);
        \\int f(vec<int> &v) { v.at(1) = 3; return v.has(3L) ? v.size() : 0; }
        \\template<> struct vec<bool, 8> { unsigned char all; };
        \\static_assert(sizeof(vec<bool, 8>) == 1);
        \\template<int N> struct fib { static constexpr int v = fib<N - 1>::v + fib<N - 2>::v; };
        \\template<> struct fib<0> { static constexpr int v = 0; };
        \\template<> struct fib<1> { static constexpr int v = 1; };
        \\static_assert(fib<20>::v == 6765);
        \\template<class D> struct crtp { int run() { return static_cast<D *>(this)->own(); } };
        \\struct user : crtp<user> { int own() { return 5; } };
        \\int g() { user u; return u.run(); }
        \\// A member that would not work for this type is no error until it is used.
        \\template<class T> struct lazy { void bad() { T::nothing(); } int good() { return 1; } };
        \\int h() { return lazy<int>().good(); }
    );
    try bad("template<class T> struct A { void f() { T::nothing(); } }; void g() { A<int>().f(); }", "");
    try bad("template<class T> struct A; A<int> a;", "");
    try bad("template<class T> struct A {}; A<3> a;", "");
}

test "function templates" {
    try good(
        \\template<class T> constexpr T max(T a, T b) { return a < b ? b : a; }
        \\static_assert(max(2, 7) == 7 && max<long>(2, 7L) == 7);
        \\template<class T, int N> constexpr int count(const T (&)[N]) { return N; }
        \\static_assert(count("abc") == 4);
        \\template<class T> T &&fwd(typename T::type &);
        \\template<class T> constexpr int kind(T &&) { return __is_lvalue_reference(T) ? 1 : 2; }
        \\int i;
        \\int k = kind(i) + kind(3);
        \\template<int N> struct is { static constexpr int n = N; };
        \\template<class T> is<1> pick(T); template<class T> is<2> pick(T *); template<class T> is<3> pick(const T *);
        \\static_assert(decltype(pick(1))::n == 1 && decltype(pick(&i))::n == 2 && decltype(pick("x"))::n == 3);
        \\is<9> pick(int);
        \\static_assert(decltype(pick(1))::n == 9 && decltype(pick<int>(1))::n == 1);
        \\template<class... T> constexpr int total(T... x) { return (0 + ... + x); }
        \\static_assert(total() == 0 && total(1, 2, 3) == 6);
        \\template<class F, class... R> constexpr int first(F f, R...) { return f; }
        \\static_assert(first(4, 5, 6) == 4);
        \\template<class T> constexpr bool all_same(T) { return true; }
        \\template<class T, class U, class... R> constexpr bool all_same(T, U, R... r) { return __is_same(T, U) && all_same(r...); }
        \\template<class T, class... A> int call(T (*f)(A...), A... a) { return f(a...); }
        \\int two(int, char);
        \\int c = call(two, 1, 'c');
        \\template<class T> auto deduced(T t) { return t; }
        \\static_assert(sizeof(deduced('c')) == 1);
        \\template<class T> constexpr int size_or = sizeof(T);
        \\template<> constexpr int size_or<void> = 0;
        \\static_assert(size_or<int> == 4 && size_or<void> == 0);
        \\template<class T> void out(T); template<> void out<int>(int) {}
        \\template<class T> constexpr int branch() { if constexpr (sizeof(T) == 1) return 1; else return T::nothing; }
        \\static_assert(branch<char>() == 1);
    );
    try bad("template<class T> void f(T, T); void g() { f(1, 2.0); }", "f");
    try bad("template<class T> int f(T t) { return t.x; } int g() { return f(3); }", "");
}

test "substitution that fails" {
    try good(
        \\template<bool, class T = void> struct enable_if {};
        \\template<class T> struct enable_if<true, T> { using type = T; };
        \\template<int N> struct is { static constexpr int n = N; };
        \\template<class T> typename enable_if<sizeof(T) == 1, is<1>>::type f(T);
        \\template<class T> typename enable_if<(sizeof(T) > 1), is<2>>::type f(T);
        \\static_assert(decltype(f('a'))::n == 1 && decltype(f(1))::n == 2);
        \\template<class...> using void_t = void;
        \\template<class T> T &&declval() noexcept;
        \\template<class T, class = void> struct has_size { static constexpr bool value = false; };
        \\template<class T> struct has_size<T, void_t<decltype(declval<T>().size())>> { static constexpr bool value = true; };
        \\struct A { int size(); }; struct B {};
        \\static_assert(has_size<A>::value && !has_size<B>::value && !has_size<int>::value);
        \\template<class T> auto g(T t) -> decltype(t.size(), is<1>());
        \\is<2> g(...);
        \\A a; B b;
        \\static_assert(decltype(g(a))::n == 1 && decltype(g(b))::n == 2);
        \\template<class T, typename enable_if<__is_integral(T), int>::type = 0> constexpr int h(T) { return 1; }
        \\template<class T, typename enable_if<!__is_integral(T), int>::type = 0> constexpr int h(T) { return 2; }
        \\static_assert(h(1) == 1 && h(1.0) == 2);
    );
}

test "concepts" {
    try good(
        \\template<class T> concept integral = __is_integral(T);
        \\template<class T> concept sized = requires(T t) { t.size(); typename T::value_type; { t.size() } noexcept; };
        \\struct A { using value_type = int; int size() noexcept; }; struct B { int size(); };
        \\static_assert(integral<int> && !integral<double> && sized<A> && !sized<B>);
        \\template<int N> struct is { static constexpr int n = N; };
        \\template<class T> is<1> f(T); template<class T> requires integral<T> is<2> f(T);
        \\static_assert(decltype(f(1.0))::n == 1 && decltype(f(1))::n == 2);
        \\template<integral T> constexpr T twice(T t) { return t + t; }
        \\static_assert(twice(4) == 8);
        \\template<class T> struct opt { int n() requires integral<T> { return 1; } };
        \\int g() { return opt<int>().n(); }
        \\template<class T, class U> concept same_as = __is_same(T, U);
        \\template<same_as<int> T> struct only {};
        \\only<int> o;
        \\static_assert(requires { 1 + 1; });
    );
    try bad("template<class T> concept I = __is_integral(T); template<I T> void f(T); void g() { f(1.0); }", "f");
    try bad("template<class T> concept I = __is_integral(T); template<I T> struct S {}; S<double> s;", "");
}

test "a template with the linkage of C++" {
    try good(
        \\extern "C++" template <class T, class U = T> struct Two; extern "C++" template <class T, class U> struct Two { T a; U b; };
        \\static_assert(sizeof(Two<char>) == 2);
    );
}

test "types without 'typename'" {
    try good(
        \\template<bool, class A, class B> struct Cond { using type = A; }; template<class T> struct In { using d = long; static const int v = 2; T t; };
        \\template<bool C, class A, class B> using cond_t = typename Cond<C, A, B>::type;
        \\template<class T> using id = T; template<class T> using a1 = cond_t<(sizeof(T) > 4), In<T>, In<T>>::d; template<class T> using a2 = id<In<T>>::d;
        \\template<class T, class U = In<T>::d> struct Two { U u; T::d m; T::d f(T::d x, const T::d &y); operator T::d(); static constexpr T::d k = T::v; Two(T::d); enum E : T::d { e }; };
        \\template<class T, class U> T::d Two<T, U>::f(T::d x, const T::d &y) { auto l = [](T::d z) -> T::d { return static_cast<T::d>(z); }; return l(x) + y + *new T::d(3); }
        \\template<class T, class U> Two<T, U>::Two(T::d) {} template<class T, class U> Two<T, U>::operator T::d() { return m; }
        \\template<class X> a1<X> f(X x) { return a1<id<X>>(x); } template<class X> a2<X> g(X x) noexcept(noexcept(a2<X>(x))); template<class T> T::d h();
        \\template<class T> int old(T) { return T::v * 2; } int w = old(In<char>());
        \\template<class T> auto back(T) -> T::d; static_assert(__is_same(decltype(back(In<int>())), long) && __is_same(decltype(f(1)), long) && __is_same(decltype(h<In<int>>()), long));
        \\Two<In<int>> two(3); long z = two.f(1, 2) + long(two);
    );
}

test "lambdas" {
    try good(
        \\constexpr auto twice = [](int x) { return 2 * x; };
        \\static_assert(twice(4) == 8 && [](int a, int b) { return a - b; }(5, 3) == 2);
        \\int (*fp)(int) = twice;
        \\int (*gp)(int) = +[](int x) { return x; };
        \\struct Big { long a, b; int m; int get() const; };
        \\int f(int n, Big big) {
        \\    const int k = 7;
        \\    auto none = [] { return k; };
        \\    static_assert(sizeof(none) == 1);
        \\    auto copy = [n, big] { return n + big.m + big.get(); };
        \\    static_assert(sizeof(copy) == 32);
        \\    auto ref = [&n] { n += 1; };
        \\    static_assert(sizeof(ref) == sizeof(int *));
        \\    auto all = [=]() mutable -> int { ++n; auto in = [&] { return n + big.m; }; return in(); };
        \\    static_assert(sizeof(all) == 32);
        \\    auto made = [x = n + 1, &y = big] { y.m = x; return x; };
        \\    ref();
        \\    return copy() + all() + made() + none();
        \\}
        \\struct S {
        \\    int v;
        \\    int by_this() { auto l = [this] { return ++v; }; return l(); }
        \\    int by_default() { return [&] { return v + own(); }(); }
        \\    int by_copy() const { return [*this] { return v; }(); }
        \\    int own() { return 1; }
        \\};
        \\template<class T> T sum(T a, T b) { auto l = [&](T c) { return a + b + c; }; return l(1); }
        \\int g() { return sum(1, 2) + static_cast<int>(sum(1.0, 2.0)); }
        \\template<class... T> int each(T... x) { int n = 0; ([&] { n += x; }(), ...); auto l = [=] { return (0 + ... + x); }; return n + l(); }
        \\int h() { return each(1, 'c', 2L); }
    );
    try bad("int f(int n) { return [] { return n; }(); }", "not captured");
    try bad("int f(int n) { return [n] { return ++n; }(); }", "const");
    try bad("int f(int n) { return [n, n] { return n; }(); }", "twice");
    try bad("struct S { int v; int f() { return [] { return v; }(); } };", "not captured");
    try symbol("inline int f() { return [](int x) { return x; }(1); } int g() { return f(); }", "operator()", "_ZZ1fvENKUliE_clEi");
}

test "auto parameters" {
    try good(
        \\constexpr auto less = [](const auto &a, const auto &b) { return a < b; };
        \\static_assert(less(1, 2.5) && !less(3, 2));
        \\auto rest = [](auto... x) { return sizeof...(x); };
        \\auto n = rest(1, 'c', 2.0);
        \\constexpr auto size = []<class T, int N>(const T (&)[N]) { return N; };
        \\static_assert(size("abc") == 4);
        \\constexpr int kind(auto x) { return sizeof(x); }
        \\static_assert(kind('c') == 1 && kind(1) == 4);
        \\template<class T> concept integral = __is_integral(T);
        \\constexpr int which(auto) { return 1; }
        \\constexpr int which(integral auto) { return 2; }
        \\static_assert(which(1.0) == 1 && which(1) == 2);
        \\int f(int k) { int unused = 0; auto add = [=](auto x) { return x + k; }; return add(1) + static_cast<int>(add(2.0)); }
        \\struct S { int v; int all() { return [&](auto x) { return v + x; }(2); } bool same(const auto &o) const { return v == o.v; } };
        \\bool g(S s) { return s.same(s); }
        \\template<class T> constexpr int two(T, auto y) { return sizeof(T) + sizeof(y); }
        \\static_assert(two('c', 1) == 5);
    );
    try symbol("void f(auto x) {} void g() { f(1); }", "f", "_Z1fIiEvT_");
    try bad("int f(int n) { return [](auto x) { return x + n; }(1); }", "not captured");
}

test "statements" {
    try good(
        \\struct E { int code; };
        \\void maybe();
        \\int f(int n) {
        \\    if (int k = n; k > 3) return k; else if (n == 1) return 2;
        \\    switch (n) { case 1: case 2 ... 4: n++; [[fallthrough]]; default: n--; break; }
        \\    do { --n; } while (n > 0);
        \\    try { maybe(); throw E{3}; } catch (const E &e) { return e.code; } catch (...) { throw; }
        \\    goto end;
        \\end:
        \\    return 0;
        \\}
        \\struct Range { int *begin() const; int *end() const; };
        \\int all(const Range &r) { int s = 0, xs[] = {1, 2}; for (int x : r) s += x; for (auto &x : xs) s += x; return s; }
        \\struct Pair { int a; char b; };
        \\int apart(Pair p) { auto [x, y] = p; auto &[z, w] = p; z = 4; return x + y + w; }
        \\void *operator new(unsigned long, void *) noexcept;
        \\void place(void *m) { Pair *p = new (m) Pair{1, 'c'}; p->~Pair(); int *q = new int[4]; delete[] q; delete new int(3); }
    );
    try bad("void f() { break; }", "outside");
    try bad("int f() { return \"x\"; }", "");
}

test "names in the object file" {
    try symbol("namespace n { struct S { int m(int) const { return 1; } }; } int f(n::S s) { return s.m(2); }", "m", "_ZNK1n1S1mEi");
    try symbol("template<class T> T id(T t) { return t; } int g() { return id(3); }", "id", "_Z2idIiET_S0_");
    try symbol("template<class... T> void all(T...) {} void g() { all(1, 'c'); }", "all", "_Z3allIJicEEvDpT_");
    try symbol("template<int N> void n() {} void g() { n<-3>(); }", "n", "_Z1nILin3EEvv");
    try symbol("template<class T> struct A { void f(A *) {} }; void g() { A<char> a; a.f(&a); }", "f", "_ZN1AIcE1fEPS0_");
    try symbol("static int hidden() { return 1; } int g() { return hidden(); }", "hidden", "_ZL6hiddenv");
}

test "what is not supported is said" {
    try good("int main() { __asm__ goto(\"nop\" :::: out); out: return 0; }");
    try bad("void f(__attribute__((vector_size(6))) int);", "multiple");
    try bad("struct S {}; typedef S v __attribute__((vector_size(16)));", "no vectors of this type");
    try bad("typedef int v4 __attribute__((vector_size(16))); typedef float f4 __attribute__((vector_size(16))); void f(v4 a, f4 b) { a + b; }", "do not fit");
    try bad("int f() { co_return 1; }", "a coroutine needs <coroutine>");
    try bad("int g[2]; auto f() { return [g] { return 1; }; }", "");
    try good("constexpr int f() { int g[2] = {3, 4}; auto h = [g] { return g[1]; }; g[1] = 5; return h(); } static_assert(f() == 4);");
    try good("constexpr int f() { int *p = new int(3); int n = *p; delete p; return n; } static_assert(f() == 3);");
    try bad("constexpr int f() { int *p = new int(3); return *p; } static_assert(f() == 3);", "not given back");
    try bad("constexpr int f() { int *p = new int(3); delete p; return *p; } static_assert(f() == 3);", "given back");
    // Not taken for a failed substitution.
    try bad(
        \\constexpr int n() { switch (2) { for (;;) { case 2: return 3; } } return 0; }
        \\template<int N> struct A {};
        \\template<class T> A<n() + sizeof(T)> f(T); int f(...);
        \\int x = f(1);
    , "not supported");
}

test "names of constrained functions are those of Clang 18" {
    const c = "template<class> concept C = true; template<class, class> concept D = true; template<class T> concept True = true; ";
    // Constrained parameters, with and without arguments, for `auto`, and for constants.
    try symbol(c ++ "template<C T> void f() {} void g() { f<int>(); }", "f", "_Z1fITk1CiEvv");
    try symbol(c ++ "template<D<int> T> void f() {} void g() { f<int>(); }", "f", "_Z1fITk1DIiEiEvv");
    try symbol(c ++ "namespace n { void f(C auto) {} } void g() { n::f(1); }", "f", "_ZN1n1fITk1CiEEvT_");
    try symbol(c ++ "template<class T> void f(D<T> auto) {} void g() { f<int>(1); }", "f", "_Z1fIiTk1DIT_EiEvT0_");
    try symbol(c ++ "template<auto> void f() {} void g() { f<0>(); }", "f", "_Z1fITnDaLi0EEvv");
    try symbol(c ++ "template<C auto> void f() {} void g() { f<0>(); }", "f", "_Z1fITnDk1CLi0EEvv");
    try symbol(c ++ "template<C decltype(auto)> void f() {} void g() { f<0>(); }", "f", "_Z1fITnDK1CLi0EEvv");
    try symbol("template<class T, T v> void f() {} void g() { f<int, 3>(); }", "f", "_Z1fIiTnT_Li3EEvv");
    try symbol(c ++ "template<class... Ts> requires (C<Ts> && ...) void f(Ts...) {} void g() { f(1); }", "f", "_Z1fIJiEQfraa1CIT_EEvDpS0_");
    try symbol("namespace n { template<class T, class... Ts> concept C = true; } template<n::C<int, float> T> void f(T) {} void g() { f(1); }", "f", "_Z1fITkN1n1CIifEEiEvT_");
    // What stands behind the parameters names them.
    try symbol(c ++ "template<class T> void f(T t) requires C<decltype(t)> {} void g() { f(1); }", "f", "_Z1fIiEvT_Q1CIDtfp_EE");
    try symbol(c ++ "template<class T> void f(T t, D<decltype(t)> auto) {} void g() { f(1, 2); }", "f", "_Z1fIiTk1DIDtfL0p_EEiEvT_T0_");
    try symbol(c ++ "namespace n { template<class T> concept C = true; } template<class T> requires n::C<T> void f(T) {} void g() { f(1); }", "f", "_Z1fIiQsr1nE1CIT_EEvS0_");
    try symbol("template<class T> void f(T a, decltype(a) b) {} void g() { f(1, 2); }", "f", "_Z1fIiEvT_DtfL0p_E");
    // Requires-expressions.
    try symbol(
        \\template <typename T, int N> concept SmallerThan = sizeof(T) < N; template <typename T> concept Small = SmallerThan<T, 1000>;
        \\template <typename T> struct X { using type = T; };
        \\template <typename T> void f(int n) requires requires {
        \\  T(); n; n == T(); {T() + 1} -> Small; {T() - 1} noexcept; {T() * 2} noexcept -> SmallerThan<1234>;
        \\  typename T; typename X<T>; typename X<T>::type; typename X<decltype(n)>; requires SmallerThan<T, 256>;
        \\} {}
        \\void g() { f<int>(1); }
    , "f", "_Z1fIiEviQrqXcvT__EXfp_Xeqfp_cvS0__EXplcvS0__ELi1ER5SmallXmicvS0__ELi1ENXmlcvS0__ELi2ENR11SmallerThanILi1234EETS0_T1XIS0_ETNS3_4typeETS2_IiEQ11SmallerThanIS0_Li256EEE");
    try symbol("template <class T> void f(int n) requires requires (T m) { n + m; } {} void g() { f<int>(1); }", "f", "_Z1fIiEviQrQT__XplfL0p_fp_E");
    // Template template parameters are written when the argument's header is another one.
    const t = c ++ "template<typename T, T V> struct X {}; template<typename T, T V> requires C<T> struct Y {}; template<C T, T V> struct Z {}; ";
    try symbol(t ++ "template<template<typename T, T> typename> void f() {} void g() { f<X>(); }", "f", "_Z1fI1XEvv");
    try symbol(t ++ "template<template<typename T, T> typename> void f() {} void g() { f<Y>(); }", "f", "_Z1fITtTyTnTL0__E1YEvv");
    try symbol(t ++ "template<template<typename T, T> requires C<T> typename> void f() {} void g() { f<X>(); }", "f", "_Z1fITtTyTnTL0__Q1CIS0_EE1XEvv");
    try symbol(t ++ "template<template<typename T, T> requires C<T> typename> void f() {} void g() { f<Y>(); }", "f", "_Z1fI1YEvv");
    try symbol(t ++ "template<template<C T, T> typename...> void f() {} void g() { f<X, Y>(); }", "f", "_Z1fITpTtTk1CTnTL0__EJ1X1YEEvv");
    try symbol(t ++ "template<template<C T, T> typename...> void f() {} void g() { f<Z, X>(); }", "f", "_Z1fIJ1Z1XEEvv");
    // Friends of an instance, and members: the parameters of the class are written.
    const a = c ++ "template<class T> struct A { friend void f(...) requires True<T> {} template<class U = void> friend void g(...) requires True<T> && True<U> {} template<class U = void> friend void h(...) requires True<U> {} " ++
        "template<class U = void> requires True<T> && True<U> friend void i(...) {} template<True U = void> requires True<T> friend void k(...) {} void m() requires True<T> {} template<class U> void n(U) requires True<U> {} }; A<int> a; ";
    try symbol(a ++ "void use() { f(a); }", "f", "_ZN1AIiEF1fEzQ4TrueIT_E");
    try symbol(a ++ "void use() { g(a); }", "g", "_ZN1AIiEF1gIvEEvzQaa4TrueIT_E4TrueITL0__E");
    try symbol(a ++ "void use() { h(a); }", "h", "_Z1hIvEvzQ4TrueITL0__E");
    try symbol(a ++ "void use() { i(a); }", "i", "_ZN1AIiEF1iIvQaa4TrueIT_E4TrueITL0__EEEvz");
    try symbol(a ++ "void use() { k(a); }", "k", "_ZN1AIiEF1kITk4TruevQ4TrueIT_EEEvz");
    try symbol(a ++ "void use() { a.m(); }", "m", "_ZN1AIiE1mEvQ4TrueIT_E");
    try symbol(a ++ "void use() { a.n('c'); }", "n", "_ZN1AIiE1nIcEEvT_Q4TrueITL0__E");
    // Lambdas say what they were written with, and are numbered among those that say the same.
    const l = c ++ "template<class T> void f() { ([]<class U> requires C<T> && C<U> (auto x) requires C<decltype(x)> {}).template operator()<int>(0); ([]<class V> requires C<T> && C<V> (auto x) {}).template operator()<int>(0); ([]<class U>(auto x) {}).template operator()<int>(0); } void g() { f<int>(); }";
    try symbol(l, "operator()", "_ZZ1fIiEvvENKUlTyQaa1CIT_E1CITL0__ET0_E_clIiiEEDaS2_Q1CIDtfp_EE");
    try symbol(l, "operator()", "_ZZ1fIiEvvENKUlTyQaa1CIT_E1CITL0__ET0_E0_clIiiEEDaS2_");
    try symbol(l, "operator()", "_ZZ1fIiEvvENKUlTyT0_E_clIiiEEDaS0_");
    // Dependent names have the namespaces that were written.
    try symbol("namespace n { template<class T> struct is { static const bool value = true; }; template<bool, class T = void> struct enable {}; template<class T> struct enable<true, T> { typedef T type; }; } template<class T> typename n::enable<n::is<T>::value>::type f(T) {} void g() { f(1); }", "f", "_Z1fIiEN1n6enableIXsr1n2isIT_EE5valueEvE4typeES2_");
}

test "a function of a system's header does not see what comes behind it" {
    try good(
        \\#pragma GCC system_header
        \\namespace n { struct run { int a; }; } inline int f() { using namespace n; run x = {}; return x.a; }
        \\struct S { int g() { using namespace n; run x = {1}; return x.a + h(); } int h() { return 1; } };
        \\int run(int k) { return f() + S().g() + k; }
    );
    try bad(
        \\#pragma GCC system_header
        \\inline int f() { return late(1); }
        \\int late(int); int run() { return f(); }
    , "late");
}

test "where a call stands" {
    try good(
        \\constexpr bool same(const char *a, const char *b) { while (*a && *a == *b) ++a, ++b; return *a == *b; }
        \\struct at { unsigned line; const char *file, *function;
        \\  static consteval at here(unsigned l = __builtin_LINE(), const char *f = __builtin_FILE(), const char *g = __builtin_FUNCTION()) { return {l, f, g}; } };
        \\constexpr at log(int, at a = at::here()) { return a; }
        \\static_assert(log(1).line == 5 && __builtin_LINE() == 5);
        \\static_assert(log(1).line == 6 && at::here().line == 6 && same(log(1).file, "main.cc") && same(log(1).function, ""));
        \\constexpr bool inside() { return same(log(2).function, "inside") &&
        \\  log(2).line == 8 && log(3).line == 8; }
        \\static_assert(inside());
        \\template <class T> constexpr unsigned made(T x) { return log(x).line; }
        \\static_assert(made(1) == 10 && made('a') == 10);
    );
}

test "traits of Visual C++'s library" {
    try good(
        \\struct B {}; struct D : B {}; struct N { N(); ~N(); }; struct L { constexpr L(int) {} }; struct U { U(int); };
        \\static_assert(__is_convertible_to(D *, B *) && !__is_convertible_to(B *, D *) && __is_convertible_to(void, void));
        \\static_assert(__is_literal_type(int) && __is_literal_type(B) && __is_literal_type(L[2]) && !__is_literal_type(N) && !__is_literal_type(U));
    );
}
