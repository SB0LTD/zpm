//! Tests of what is different for Visual C++: names, places in classes, what its headers need.
//!
//!     sig build test-cxx

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");
const types = @import("types.sig");
const target_ = @import("target.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const mangle = @import("mangle.sig");
const testkit = @import("testkit.sig");
const Target = target_.Target;

pub const x64: Target = .{ .arch = .x86_64, .os = .windows, .libc = .msvc };
pub const x86: Target = .{ .arch = .x86, .os = .windows, .libc = .msvc };

pub const Program = struct {
    arena: base.Arena,
    bench: testkit.Bench,
    u: unit.Unit,
    p: parser.Parser,

    pub fn read(x: *Program, target: Target, src: []const u8) !void {
        x.arena = .{ .mem = &testkit.memory };
        var options: pp.Options = .{ .features = .{ .msvc = true } };
        var w: std.Io.Writer = .fixed(try x.arena.take(u8, 64 << 10));
        try target_.predefined(target, options.features, &w);
        options.predefined = w.buffered();
        try x.bench.setup(&x.arena, &.{.{ "main.cc", src }}, options);
        try x.bench.p.run("main.cc");
        try std.testing.expectEqual(0, x.bench.log.errors);
        x.u = try .init(&x.arena, &x.bench.symbols, &x.bench.log, target, options.features, x.bench.p.out.slice(), .small);
        x.p = try .init(&x.arena, &x.u);
        try decls.translationUnit(&x.p);
    }
    pub fn print(x: *Program) void {
        for (x.bench.log.list.slice()) |m| {
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            base.Log.write(m, &x.bench.symbols, &w) catch {};
            std.debug.print("line {d}: {s}\n", .{ x.bench.p.where(m.loc).line, w.buffered() });
        }
    }
    fn has(x: *Program, want: []const u8) !bool {
        var i: u32 = 0;
        while (i < x.u.decls.len) : (i += 1) {
            const d = x.u.decl(i);
            if ((d.kind != .function and d.kind != .variable) or d.name == base.none) continue;
            if (d.scope == base.none or d.ty == types.no_type or x.u.types.isDependent(d.ty)) continue;
            var buf: [1024]u8 = undefined;
            var m: mangle.Mangler = .init(&x.u, &buf);
            x.u.log.quiet += 1;
            defer x.u.log.quiet -= 1;
            const s = m.symbol(i, if (d.kind == .function and x.u.funcOf(i).role == .destructor) .base else .plain) catch continue;
            if (std.mem.eql(u8, s, want)) return true;
        }
        return false;
    }
    fn printNames(x: *Program) void {
        var i: u32 = 0;
        while (i < x.u.decls.len) : (i += 1) {
            const d = x.u.decl(i);
            if ((d.kind != .function and d.kind != .variable) or d.name == base.none or d.scope == base.none or d.ty == types.no_type) continue;
            var buf: [1024]u8 = undefined;
            var m: mangle.Mangler = .init(&x.u, &buf);
            x.u.log.quiet += 1;
            defer x.u.log.quiet -= 1;
            const s = m.symbol(i, if (d.kind == .function and x.u.funcOf(i).role == .destructor) .base else .plain) catch continue;
            std.debug.print("  has {s}\n", .{s});
        }
    }
};

fn failed(src: []const u8) void {
    std.debug.print("in the source:\n{s}\n", .{src});
}

/// Something in the source has each of these names.
fn names(target: Target, src: []const u8, wants: []const []const u8) !void {
    errdefer failed(src);
    var x: Program = undefined;
    try x.read(target, src);
    if (x.bench.log.errors != 0) {
        x.print();
        return error.TestUnexpectedResult;
    }
    for (wants) |w| if (!try x.has(w)) {
        std.debug.print("nothing is called {s}\n", .{w});
        x.printNames();
        return error.TestUnexpectedResult;
    };
}

pub fn good(target: Target, src: []const u8) !void {
    errdefer failed(src);
    var x: Program = undefined;
    try x.read(target, src);
    if (x.bench.log.errors == 0) return;
    x.print();
    return error.TestUnexpectedResult;
}

test "names of functions and variables" {
    try names(x64,
        \\void f();
        \\int f(int, char *);
        \\void g(const char *, const char *);
        \\void h(void (*)(), void (*)(int) noexcept);
        \\void r(int &&, int (&)[3], decltype(nullptr));
        \\int format(const char *, ...);
        \\const int ci();
        \\int x; const int *p; extern const int c; int *const q = nullptr; int a[3]; int m[2][3]; int &ref = x;
        \\namespace n { namespace k { void f(long long, bool, wchar_t, unsigned char); } int v; }
        \\extern "C" int plain(int);
        \\void quiet() noexcept;
    , &.{
        "?f@@YAXXZ",
        "?f@@YAHHPEAD@Z",
        "?g@@YAXPEBD0@Z",
        "?h@@YAXP6AXXZP6AXH@_E@Z",
        "?r@@YAX$$QEAHAEAY02H$$T@Z",
        "?format@@YAHPEBDZZ",
        "?ci@@YA?BHXZ",
        "?x@@3HA",
        "?p@@3PEBHEB",
        "?c@@3HB",
        "?q@@3QEAHEA",
        "?a@@3PAHA",
        "?m@@3PAY02HA",
        "?ref@@3AEAHEA",
        "?f@k@n@@YAX_J_N_WE@Z",
        "?v@n@@3HA",
        "plain",
        "?quiet@@YAXXZ",
    });
}

test "names of members" {
    try names(x64,
        \\enum E { e }; enum class F : char { z };
        \\struct S {
        \\    S(); S(const S &); ~S(); S &operator=(const S &);
        \\    void m() const; static int s; static void t(); operator bool() const;
        \\    virtual void v(); void l() &; void o() &&; int operator[](int); int operator()(int, int);
        \\    S *operator->(); bool operator==(const S &) const; S operator+(S) const;
        \\private: void p(); static int ps; virtual void pv();
        \\protected: void q(); static void qs();
        \\};
        \\S make(); E en(E, F); void a(int S::*, void (S::*)(), int (S::*)(int) const);
        \\int S::*dm; void (S::*fm)();
        \\S operator-(S, S);
        \\class C; union U; void u(C *, U *, C &);
    , &.{
        "??0S@@QEAA@XZ",         "??0S@@QEAA@AEBU0@@Z", "??1S@@QEAA@XZ",      "??4S@@QEAAAEAU0@AEBU0@@Z",
        "?m@S@@QEBAXXZ",         "?s@S@@2HA",           "?t@S@@SAXXZ",        "??BS@@QEBA_NXZ",
        "?v@S@@UEAAXXZ",         "?l@S@@QEGAAXXZ",      "?o@S@@QEHAAXXZ",     "??AS@@QEAAHH@Z",
        "??RS@@QEAAHHH@Z",       "??CS@@QEAAPEAU0@XZ",  "??8S@@QEBA_NAEBU0@@Z", "??HS@@QEBA?AU0@U0@@Z",
        "?p@S@@AEAAXXZ",         "?ps@S@@0HA",          "?pv@S@@EEAAXXZ",     "?q@S@@IEAAXXZ",
        "?qs@S@@KAXXZ",          "?make@@YA?AUS@@XZ",   "?en@@YA?AW4E@@W41@W4F@@@Z",
        "?a@@YAXPEQS@@HP81@EAAXXZP81@EBAHH@Z@Z", "?dm@@3PEQS@@HEQ1@", "?fm@@3P8S@@EAAXXZEQ1@",
        "??G@YA?AUS@@U0@0@Z",    "?u@@YAXPEAVC@@PEATU@@AEAV1@@Z",
    });
}

test "names of templates" {
    try names(x64,
        \\template <class T> T max(T a, T b) { return a; }
        \\template <int N> struct A { void f(); }; template <class T> struct B { T t; B(); };
        \\template <class... Ts> void all(Ts &&...) {}
        \\template <void (*F)()> struct Fn {}; template <int *P> struct Ptr {};
        \\template <auto V> struct Au {}; template <template <class> class T> struct Tt {}; template <class T, class U> struct Two {};
        \\template <class T> constexpr T var = T(); void fn(); int obj;
        \\void a(A<3>); void z(A<0>); void n(A<-1>); void big(A<100>); void b(B<B<int>>, B<int>); void e(B<const int>); void t(B<void ()>); void s(B<int[3]>);
        \\void f(Fn<fn>, Ptr<&obj>); void u(Au<3>); void w(Tt<B>); void d(Two<B<int>, B<int>>);
        \\void use() { max(1, 2); int i; all(i, 'c'); all(); const int &r = var<int>; }
    , &.{
        "??$max@H@@YAHHH@Z",
        "?a@@YAXU?$A@$02@@@Z",
        "?z@@YAXU?$A@$0A@@@@Z",
        "?n@@YAXU?$A@$0?0@@@Z",
        "?big@@YAXU?$A@$0GE@@@@Z",
        "?b@@YAXU?$B@U?$B@H@@@@U?$B@H@@@Z",
        "?e@@YAXU?$B@$$CBH@@@Z",
        "?t@@YAXU?$B@$$A6AXXZ@@@Z",
        "?s@@YAXU?$B@$$BY02H@@@Z",
        "?f@@YAXU?$Fn@$1?fn@@YAXXZ@@U?$Ptr@$1?obj@@3HA@@@Z",
        "?u@@YAXU?$Au@$MH02@@@Z",
        "?w@@YAXU?$Tt@UB@@@@@Z",
        "?d@@YAXU?$Two@U?$B@H@@U1@@@@Z",
        "??$all@AEAHD@@YAXAEAH$$QEAD@Z",
        "??$all@$$V@@YAXXZ",
        "??$var@H@@3HB",
    });
}

test "names of the library" {
    try names(x64,
        \\namespace std {
        \\    struct nothrow_t {}; template <class C> struct char_traits {}; template <class T> class allocator {};
        \\    template <class C, class T, class A> class basic_string {};
        \\    template <class C, class T> class basic_ostream {
        \\    public: basic_ostream &operator<<(int); basic_ostream &operator<<(basic_ostream &(*)(basic_ostream &)); };
        \\    template <class C, class T> basic_ostream<C, T> &endl(basic_ostream<C, T> &o) { return o; }
        \\    extern basic_ostream<char, char_traits<char>> cout;
        \\    void _Xlength_error(const char *); bool uncaught_exception() noexcept;
        \\}
        \\void *operator new(unsigned long long); void *operator new[](unsigned long long);
        \\void operator delete(void *) noexcept; void operator delete(void *, unsigned long long) noexcept; void operator delete[](void *) noexcept;
        \\void *operator new(unsigned long long, const std::nothrow_t &) noexcept;
        \\void f(std::basic_string<char, std::char_traits<char>, std::allocator<char>>);
        \\void g() { std::cout << 1 << std::endl; }
    , &.{
        "??2@YAPEAX_K@Z",
        "??_U@YAPEAX_K@Z",
        "??3@YAXPEAX@Z",
        "??3@YAXPEAX_K@Z",
        "??_V@YAXPEAX@Z",
        "??2@YAPEAX_KAEBUnothrow_t@std@@@Z",
        "?_Xlength_error@std@@YAXPEBD@Z",
        "?uncaught_exception@std@@YA_NXZ",
        "?f@@YAXV?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@@Z",
        "?cout@std@@3V?$basic_ostream@DU?$char_traits@D@std@@@1@A",
        "??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QEAAAEAV01@H@Z",
        "??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QEAAAEAV01@P6AAEAV01@AEAV01@@Z@Z",
        "??$endl@DU?$char_traits@D@std@@@std@@YAAEAV?$basic_ostream@DU?$char_traits@D@std@@@0@AEAV10@@Z",
    });
}

test "local names" {
    try names(x64,
        \\inline int f() { static int n; { static int n; } struct L { int g() { static int k; return k; } } l; return n + l.g(); }
        \\int h() { static int s; return s; }
        \\int main() { static int s; return s; }
        \\namespace { int hidden() { return 1; } }
        \\int call() { return hidden() + [](int x) { return x; }(1); }
    , &.{
        "?n@?1??f@@YAHXZ@4HA",
        "?n@?2??f@@YAHXZ@4HA",
        "?g@L@?1??f@@YAHXZ@QEAAHXZ",
        "?k@?1??g@L@?1??f@@YAHXZ@QEAAHXZ@4HA",
        "?s@?1??h@@YAHXZ@4HA",
        "?s@?1??main@@9@4HA",
        "??R<lambda_1>@?0??call@@YAHXZ@QEBA@H@Z",
    });
}

test "names with 32 bits" {
    try names(x86,
        \\struct S { void m(int *) const; static void s(); void __cdecl c(); void v(...); };
        \\void f(const char *); void __stdcall w(int); int __fastcall q(int); void cb(int(__stdcall *)(int));
        \\void *operator new(unsigned);
    , &.{
        "?m@S@@QBEXPAH@Z", "?s@S@@SAXXZ", "?c@S@@QAAXXZ", "?v@S@@QAAXZZ", "?f@@YAXPBD@Z", "?w@@YGXH@Z", "?q@@YIHH@Z", "?cb@@YAXP6GHH@Z@Z", "??2@YAPAXI@Z",
    });
}

test "strings, tables and type information" {
    const ms = @import("ms_mangle.sig");
    var x: Program = undefined;
    try x.read(x64, "struct A { virtual void f(); }; struct B : virtual A {};");
    var buf: [256]u8 = undefined;
    const Case = struct {
        fn is(p: *Program, b: []u8, comptime name: []const u8, args: anytype, want: []const u8) !void {
            var m: ms.Mangler = .init(&p.u, b);
            try std.testing.expectEqualStrings(want, try @call(.auto, @field(ms.Mangler, name), .{&m} ++ args));
        }
    };
    const a = x.u.named(0, try x.bench.symbols.intern("A"));
    const b = x.u.named(0, try x.bench.symbols.intern("B"));
    const ty = x.u.decl(a).ty;
    try Case.is(&x, &buf, "string", .{ "hi\x00", 1, false }, "??_C@_02PCEFGMJL@hi?$AA@");
    try Case.is(&x, &buf, "string", .{ "\x00", 1, false }, "??_C@_00CNPNBAHC@?$AA@");
    try Case.is(&x, &buf, "table", .{ .vftable, a, &.{} }, "??_7A@@6B@");
    try Case.is(&x, &buf, "table", .{ .vftable, b, &.{a} }, "??_7B@@6BA@@@");
    try Case.is(&x, &buf, "table", .{ .vbtable, b, &.{} }, "??_8B@@7B@");
    try Case.is(&x, &buf, "table", .{ .locator, a, &.{} }, "??_R4A@@6B@");
    try Case.is(&x, &buf, "typeDescriptor", .{ty}, "??_R0?AUA@@@8");
    try Case.is(&x, &buf, "typeText", .{ty}, ".?AUA@@");
    try Case.is(&x, &buf, "typeText", .{types.Type.basic(.int)}, ".H");
    try Case.is(&x, &buf, "baseDescriptor", .{ a, 0, -1, 0, 64 }, "??_R1A@?0A@EA@A@@8");
    try Case.is(&x, &buf, "baseArray", .{a}, "??_R2A@@8");
    try Case.is(&x, &buf, "hierarchy", .{a}, "??_R3A@@8");
    try Case.is(&x, &buf, "virtualCall", .{ a, 8, .cdecl }, "??_9A@@$B7AA");
}
