//! @zpm/cxx: programs that are compiled and run, as in run_test.sig: what the headers of libc++ need.

const run_test = @import("run_test.sig");
const runs = run_test.runs;
const refused = run_test.refused;
const refusedOn = run_test.refusedOn;
const runsAs = run_test.runsAs;
const compiles = run_test.compiles;
const runsOn = run_test.runsOn;

test "packs in the template arguments of a called function" {
    try runs(
        \\template <class T> T &&declval() noexcept;
        \\template <class F, class... A> using result = decltype(declval<F>()(declval<A>()...));
        \\template <class M, class T, class... A> using through = decltype((declval<T>().*declval<M>())(declval<A>()...));
        \\struct add { long operator()(int a, long b) const { return a + b; } int twice(int a) { return 2 * a; } };
        \\template <class, class F, class... A> inline const bool calls = false;
        \\template <class F, class... A> inline const bool calls<decltype((void)declval<F>()(declval<A>()...)), F, A...> = true;
        \\static_assert(calls<void, add, int, long> && !calls<void, add, int *> && !calls<void, add>);
        \\int main() { result<add, int, char> r = add()(1, 2); return r == 3 && sizeof(through<int (add::*)(int), add &, int>) == 4 ? 0 : 1; }
    , &.{});
}

test "templates declared again with expressions in their types" {
    try runs(
        \\template <bool B, class T = void> struct enable_if {}; template <class T> struct enable_if<true, T> { using type = T; };
        \\template <bool B, class T = void> using enable_t = typename enable_if<B, T>::type;
        \\template <class T> struct moves { static const bool value = true; };
        \\template <class T> using swapped = enable_t<moves<T>::value && sizeof(T) != 0>;
        \\template <class T> inline swapped<T> swap(T &x, T &y) noexcept(moves<T>::value);
        \\template <class T, unsigned long N, enable_t<moves<T>::value, int> = 0> void swap(T (&a)[N], T (&b)[N]);
        \\template <class T> using swapped = enable_t<moves<T>::value && sizeof(T) != 0>;
        \\template <class T> inline swapped<T> swap(T &x, T &y) noexcept(moves<T>::value) { T t = x; x = y; y = t; }
        \\template <class T, unsigned long N, enable_t<moves<T>::value, int>> void swap(T (&a)[N], T (&b)[N]) { for (unsigned long i = 0; i != N; ++i) swap(a[i], b[i]); }
        \\int main() {
        \\  int a = 1, b = 2; swap(a, b);
        \\  int x[2] = {1, 2}, y[2] = {3, 4}; swap(x, y);
        \\  return a == 2 && b == 1 && x[1] == 4 && y[0] == 1 ? 0 : 1;
        \\}
    , &.{});
    try refused("template <class T> using A = T *; template <class T> using A = T &; int main() { return 0; }", "declared twice");
}

test "packs given to a template by a pack that is not known yet" {
    try runs(
        \\template <bool B> struct truth { static constexpr bool value = B; };
        \\template <bool B, class T = void> struct enable_if {}; template <class T> struct enable_if<true, T> { using type = T; };
        \\template <bool... B> struct all { static constexpr bool value = (B && ...); };
        \\template <class T> struct hash { static constexpr int n = 0; };
        \\template <class K, class H = hash<K>> using has = truth<sizeof(K) + sizeof(H) != 0>;
        \\template <class T, class> using first = T;
        \\template <class T, class... K> using helper = first<T, typename enable_if<all<has<K>::value...>::value>::type>;
        \\template <class... T> struct variant {};
        \\template <class... T> struct hash<helper<variant<T...>, const T...>> { static constexpr int n = 1 + sizeof...(T); };
        \\int main() { return hash<variant<int, long>>::n == 3 && hash<int>::n == 0 ? 0 : 1; }
    , &.{});
}

test "_BitInt of a width that is deduced" {
    try runs(
        \\template <int N> constexpr _BitInt(N) twice(_BitInt(N) x) { return x * 2; }
        \\template <int N> constexpr int width(unsigned _BitInt(N)) { return N; }
        \\int main() { _BitInt(40) v = 5; unsigned _BitInt(9) w = 1; return twice(v) == 10 && width(w) == 9 ? 0 : 1; }
    , &.{});
}

test "enumerators while their enumeration is read" {
    try runs(
        \\enum class form { a = 1, b = 2, both = a | b };
        \\constexpr form operator|(form x, form y) { return form(int(x) | int(y)); }
        \\enum small : unsigned char { one = 1, three = one | 2 };
        \\int main() { return form::both == (form::a | form::b) && three == 3 && sizeof(small) == 1 ? 0 : 1; }
    , &.{});
}

test "constants where a number is needed" {
    try runs(
        \\namespace { static const unsigned long size = 512; }
        \\namespace n { inline constexpr unsigned long strict = alignof(void *); struct four { constexpr operator int() const { return 4; } }; }
        \\char heap[size] __attribute__((aligned));
        \\struct S { union { void *p; alignas(n::strict) char bytes[3 * n::strict]; }; char more[n::four()]; int bits : n::four(); };
        \\typedef int wide __attribute__((__mode__(__DI__)));
        \\typedef unsigned long word __attribute__((__mode__(__unwind_word__)));
        \\static_assert(sizeof(wide) == 8 && wide(-1) < 0 && sizeof(word) == 8 && word(-1) > 0);
        \\int main() { return sizeof heap == 512 && alignof(S) == 8 && sizeof(S::more) == 4 && sizeof(__uint128_t) == 16 && __int128_t(-1) < 0 ? 0 : 1; }
    , &.{});
}

test "the modes of numbers, complex numbers and vectors" {
    // Floats of 80 bits are there on x86 alone.
    try runsOn(
        \\typedef _Complex float c128 __attribute__((__mode__(__TC__))); typedef _Complex double c80 __attribute__((mode(XC)));
        \\typedef _Complex float c32 __attribute__((mode(SC))), c64 __attribute__((mode(DC))); typedef float f128 __attribute__((mode(TF)));
        \\typedef double f80 __attribute__((mode(XF))); typedef float f16 __attribute__((mode(HF)));
        \\typedef int v4si __attribute__((mode(V4SI))); typedef float v2df __attribute__((__mode__(__V2DF__))); typedef unsigned v16qi __attribute__((mode(V16QI)));
        \\typedef unsigned wide __attribute__((mode(TI)));
        \\static_assert(sizeof(c128) == 32 && sizeof(c80) == 32 && sizeof(c32) == 8 && sizeof(c64) == 16 && sizeof(f128) == 16 && sizeof(f80) == 16 && sizeof(f16) == 2);
        \\static_assert(sizeof(v4si) == 16 && sizeof(v2df) == 16 && sizeof(v16qi) == 16 && sizeof(wide) == 16 && wide(-1) > 0);
        \\template <class A, class B> struct same { static const bool value = false; }; template <class A> struct same<A, A> { static const bool value = true; };
        \\static_assert(same<c128, _Complex __float128>::value && same<c80, _Complex long double>::value && same<f80, long double>::value);
        \\static_assert(f80(1.25L) * 4 == 5);
        \\int main() {
        \\  v4si a = {1, 2, 3, 4}; v2df b = {1.5, 2.5}; v16qi c = {}; c = ~c; c64 z = 3.0;
        \\  return a[3] == 4 && b[1] == 2.5 && c[7] == 255 && __real__ z == 3 && __imag__ z == 0 ? 0 : 1; }
    , &.{}, .x86_64);
    try refused("typedef float t __attribute__((mode(TC)));", "does not fit");
    try refused("typedef float t __attribute__((mode(V3SF)));", "not supported");
    try refused("typedef float t __attribute__((mode(SD)));", "not supported");
}

test "members whose default constructor is a template" {
    try runs(
        \\template <bool B, class T = void> struct en {}; template <class T> struct en<true, T> { typedef T type; };
        \\template <class T, class U> struct same { static const bool value = false; }; template <class T> struct same<T, T> { static const bool value = true; };
        \\struct u { int k; template <bool D = true, class = typename en<D>::type> u() : k(7) {} u(u &&) = default; };
        \\struct many { int n; template <class... A> many(A...) : n(sizeof...(A)) {} };
        \\template <class T> struct never { template <class U = T, class = typename en<same<U, int>::value>::type> never() {} };
        \\struct c { u r; many m; }; struct d : c { int more = 1; };
        \\struct no { never<char> x; }; struct yes { never<int> x; };
        \\static_assert(!__is_constructible(no) && __is_constructible(yes) && __is_constructible(d));
        \\int main() { c x; d y; return x.r.k == 7 && x.m.n == 0 && y.r.k == 7 && y.more == 1 ? 0 : 1; }
    , &.{});
}

test "designators of members in an anonymous union" {
    try runs(
        \\struct A { int x : 3; }; struct B { int y; int z; };
        \\struct S { union { int al : 3; A a; B b; }; int w; int p; struct { int m; union { int n; char o; }; }; int last = 9; };
        \\constexpr S made(int k) { return S{.b = B{.y = 1, .z = k}, .w{2}, .p{3}}; }
        \\static_assert(made(4).b.z == 4 && made(4).w == 2);
        \\int main() {
        \\  S s{.a = A{.x = 1}, .w = 2, .p = 3, .m = 5, .o = 'x'}; S t = made(6);
        \\  return s.a.x == 1 && s.w == 2 && s.p == 3 && s.m == 5 && s.o == 'x' && s.last == 9 && t.b.y == 1 && t.b.z == 6 && t.p == 3 && t.m == 0 ? 0 : 1; }
    , &.{});
    try refused("struct S { union { int a; int b; }; int w; }; int main() { S s{.w = 1, .a = 2}; return 0; }", "order");
}

test "conversion operators that are templates" {
    try runs(
        \\template <class A, class B> struct res { A in; B out; }; struct it { int *p; };
        \\template <class A, class B> struct own { A in; B out;
        \\  template <class C, class D> requires __is_convertible(A, C) constexpr operator res<C, D>() const & { return {in, out}; }
        \\  template <class C, class D> requires __is_convertible(A, C) constexpr operator res<C, D>() && { return {in, {out.p + 1}}; } };
        \\own<const char *, it> mk(it x) { return {"a", x}; }
        \\res<const char *, it> f(it x) { return mk(x); }
        \\struct any { template <class T> operator T() const { return T(sizeof(T)); } operator char() const { return 'c'; } };
        \\template <class T> struct ref { T *p; template <class U> operator U &() const { return *p; } };
        \\struct no { int a; }; static_assert(!__is_convertible(own<const char *, it>, no) && !__is_convertible(own<int, it>, res<it, it>));
        \\int main() {
        \\  int k[2] = {}; own<const char *, it> o = mk({k}); res<const char *, it> r = o; any a; short s = a; long l = a; char c = a;
        \\  int n = 5; ref<int> m{&n}; int &z = m; z = 6;
        \\  return f({k}).out.p == k + 1 && r.out.p == k && s == 2 && l == 8 && c == 'c' && n == 6 ? 0 : 1; }
    , &.{});
}

test "static members of a class template are read when they are used" {
    try runs(
        \\template <class T> struct bad { bad() = delete; }; template <class T> constexpr int en() { bad<T> x; return 1; }
        \\template <class T> struct S { static constexpr int never{en<T>()}; static constexpr int n = sizeof(T), m = n * 2; int k; };
        \\template <class T> struct A { static constexpr T list[3] = {1, 2, 3}; static const int len = sizeof(list) / sizeof(T); static inline T count = 5; static constexpr const T &first = list[1]; };
        \\template <int N> struct fac { static constexpr int v = N * fac<N - 1>::v; }; template <> struct fac<0> { static constexpr int v = 1; };
        \\template <class T> struct late { static const int n = 7; T x[n]; static int f() { return n; } }; template <class T> const int late<T>::n;
        \\template <int N> struct num { static constexpr int v = N; }; struct P { int a; };
        \\template <class T> struct Q { static constexpr P p{4}; P q[p.a]; };
        \\static_assert(sizeof(S<int>) == 4 && S<int>::m == 8 && fac<5>::v == 120 && sizeof(A<short>::list) == 6 && num<A<int>::len>::v == 3);
        \\int main() {
        \\  A<int>::count++; const int *p = &late<char>::n; decltype(A<int>::first) r = A<int>::first; S<char> s{};
        \\  return A<int>::count == 6 && *p == 7 && late<char>::f() == 7 && r == 2 && s.n == 1 && sizeof(Q<int>) == 16 && A<int>::list[2] == 3 ? 0 : 1; }
    , &.{});
    try refused("template <class T> struct S { static constexpr int v = T::none; }; struct X {}; int main() { return S<X>::v; }", "none");
}

test "static member functions as values inside their class" {
    try runs(
        \\struct B { typedef void (*F)(B &, int); F f; int c = 0; B(F g, int n) : f(g), c(n) {} };
        \\template <class T> struct D : B {
        \\  char s[8]; static void pw(B &b, int k) { static_cast<D &>(b).pw(k + 1); } void pw(int k) { c = k; }
        \\  D() : B{pw, 8} {} void again() { f = pw; (pw)(*this, 6); auto g = one; c += g(1); c += (one)(1) + one(1); }
        \\  static int one(int x) { return x; } template <class U> static U many(U u) { return u; } int m() { int (*g)(int) = many<int>; int (*h)(int) = many; return g(1) + h(2); } };
        \\int main() { D<int> d; d.f(d, 1); int a = d.c; d.again(); int b = d.c; d.f(d, 2); return a == 2 && b == 10 && d.c == 3 && d.m() == 3 ? 0 : 1; }
    , &.{});
}

test "default arguments of a function template that is defined later" {
    try runs(
        \\template <class T> int f(T a, int n = sizeof(T), T z = T(3)); template <class U> int f(U x, int m, U y) { return x + m + y; }
        \\template <class K> struct M { typedef K size_type; int v; template <class I> M(I a, I b, size_type n = sizeof(I), const K &k = K(2)); template <class I> int g(I a, int q = v0) const; static const int v0 = 9; };
        \\template <class A> template <class It> M<A>::M(It x, It y, size_type c, const A &e) : v(x + y + c + e) {}
        \\template <class A> template <class It> int M<A>::g(It x, int w) const { return x + w; }
        \\template <class T> int late(T a, int b) { return a + b; } template <class V> int late(V a, int b = sizeof(V) * 2);
        \\template <class T> int twice(T a, int b = 5); template <class T> int twice(T, int); template <class Q> int twice(Q a, int b) { return a * b; }
        \\int main() {
        \\  M<int> m(1, 2); M<long> n((char)1, (char)2); if (m.v != 9 || n.v != 6 || m.g(1) != 10 || n.g(1, 1) != 2) return 1;
        \\  return f((short)1) == 6 && f(1, 1) == 5 && f(1, 1, 1) == 3 && late((short)1) == 5 && twice(2) == 10 ? 0 : 2; }
    , &.{});
}

test "operators of a base beside those that are no members" {
    try runs(
        \\struct B { int last = 0; B &operator<<(const void *) { last = 1; return *this; } B &operator<<(bool) { last = 2; return *this; } B &operator<<(long) { last = 3; return *this; } };
        \\struct D : B {}; struct E : B { using B::operator<<; void operator<<(char *) { last = 5; } };
        \\template <class S> struct W { }; B &operator<<(B &b, const char *) { b.last = 4; return b; }
        \\int main() { D d; d << "a"; if (d.last != 4) return 1; d << true; if (d.last != 2) return 2; d << (void *)0; if (d.last != 1) return 3; E e; e << (void *)0; return e.last == 1 ? 0 : 4; }
    , &.{});
}

test "member templates defined outside name the parameters of their class" {
    try runs(
        \\template <class K, int N> struct M { int v; template <class I> M(I a, K n); template <class I> K g(I a, K n) const; template <class I> struct In { template <class J> K h(I i, J j, K k); }; };
        \\template <class A, int B> template <class It> M<A, B>::M(It x, A c) : v(x + c + B) {}
        \\template <class A, int B> template <class It> A M<A, B>::g(It x, A c) const { A r = x * c; return r + B; }
        \\template <class A, int B> template <class C> template <class D> A M<A, B>::In<C>::h(C i, D j, A k) { return i + j + k + B; }
        \\int main() { M<int, 4> m((char)1, 2); M<int, 4>::In<char> i; return m.v == 7 && m.g(2, 3) == 10 && i.h(1, 2L, 3) == 10 ? 0 : 1; }
    , &.{});
}

test "concepts, requires and defaults asked inside of a lambda" {
    try runs(
        \\template <class T> int en(T &t) { return t.n; } template <class T> concept has = requires(T &t) { en(t); t.n; }; template <class T> concept big = has<T> && requires(const T &u) { sizeof(u); u.n + 1; };
        \\struct S { int n = 3; int f(int k = sizeof(S)) { return n + k; } }; template <class T> struct A { static constexpr int v = sizeof(T); };
        \\template <class T> int g(T t) { if constexpr (big<T>) return 1; else return 2; }
        \\int main() { S s; long x = 0;
        \\  auto a = [](S t) { return g(t) + t.f(); }; auto b = [](auto t) requires big<decltype(t)> { return A<decltype(t)>::v; };
        \\  auto c = [] { return requires { x + 1; } ? 5 : 6; }; auto d = [](auto t) { return requires { t.n; } ? 7 : 8; };
        \\  return a(s) == 8 && b(s) == 4 && c() == 5 && d(s) == 7 && d(1) == 8 ? 0 : 1; }
    , &.{});
}

test "the first use of a class template is an operator" {
    try runs(
        \\template <class C> struct O { O &operator*() { return *this; } O &operator++() { return *this; } friend int operator%(int a, O) { return a; } int n = 2; }; template <class T> concept star = requires(T o) { *o; }; template <class T> concept mod = requires(T o) { 1 % o; };
        \\static_assert(mod<O<char>> && star<O<int>> && requires(O<long> o) { ++o; } && !star<int>); O<short> &get(); int f() { return (*get()).n; } O<short> own; O<short> &get() { return own; }
        \\int main() { return f() - 2; }
    , &.{});
}

test "calls of consteval functions are constants" {
    try runs(
        \\consteval int sq(int x) { if (!__builtin_is_constant_evaluated()) return -1; return x * x; } constexpr int both(int x) { if consteval { return sq(3) + x; } else { return x; } }
        \\struct S { const char *p; int n; consteval S(const char *q) : p(q), n(0) { while (q[n]) n++; if (!__builtin_is_constant_evaluated()) n = -1; if (n > 5) throw 1; } }; int len(S s) { return s.n + s.p[0]; }
        \\template <class T> struct F { const char *p; int k; template <class U> consteval F(const U &q) : p(q), k(__builtin_is_constant_evaluated()) {} consteval int m() const { return k + 1; } }; int ff(F<int> f) { return f.k; }
        \\template <class T> constexpr int up(T x) { return x + 1; } struct Self { Self *me; consteval Self() : me(this) {} }; consteval void nothing() {} consteval const int &ref(const int &x) { return x; } int g = 7; const int h = 8;
        \\int main(int c, char **) { constexpr int k = 4; auto l = [](int x) consteval { return x + 1; }; Self s; nothing(); int run = c;
        \\  return sq(k) == 16 && both(run) == run && len("abc") == 3 + 97 && ff("x") == 1 && F<int>("y").m() == 2 && up(sq(2)) == 5 && l(2) == 3 && s.me == &s && &ref(g) == &g && ref(h) == 8 ? 0 : 1; }
    , &.{});
    for ([_][]const u8{
        "consteval int f(int x) { if (x > 3) throw 1; return x; } int main() { return f(4); }",
        "struct S { const char *p; consteval S(const char *q) : p(q) { if (q[0] == 97) throw 1; } }; int g(S s) { return s.p[0]; } int main() { return g(\"abc\"); }",
        "consteval int f(int x) { return x; } int main(int c, char **) { return f(c); }",
        "struct S { const int *p; consteval S(const int &q) : p(&q) {} }; int g(S s) { return *s.p; } int main() { int x = 1; return g(x); }",
    }) |src| try refused(src, "in this call of the consteval function");
}

test "memory is copied in constants" {
    try runs(
        \\struct P { short a; int b; const char *c; }; constexpr const char *text = "hello";
        \\constexpr int f() { char a[8] = {}; __builtin_memmove(a + 1, "hey", 4); __builtin_memmove(a + 2, a + 1, 3); __builtin_memmove(a, a + 1, 4); P p[3] = {{1, 2, text}, {3, 4, text + 1}, {5, 6, text + 2}}; __builtin_memcpy(p, p + 1, 2 * sizeof(P)); __builtin_memcpy(a, a + 1, 0);
        \\  return a[0] == 'h' && a[1] == 'h' && a[2] == 'e' && a[3] == 'y' && a[4] == 'y' && p[0].a == 3 && p[1].b == 6 && *p[1].c == 'l' && p[2].a == 5; }
        \\static_assert(f()); int main() { return f() ? 0 : 1; }
    , &.{});
    for ([_][]const u8{
        "constexpr int f() { char a[3] = {}; __builtin_memcpy(a, \"abc\", 4); return a[0]; } static_assert(f()); int main() {}",
        "constexpr int f() { char a[4] = {}; char b[3] = {}; __builtin_memcpy(a, b, 4); return a[0] + 1; } static_assert(f()); int main() {}",
    }) |src| try refused(src, "this is outside of the object");
    try refused("constexpr int f() { int a[2] = {}, b[2] = {}; __builtin_memcpy(a, b, 6); return 1; } static_assert(f()); int main() {}", "a part of a number is copied");
}

test "operators of the language beside those of the program" {
    try runs(
        \\struct Id { long v; Id(long x) : v(x) {} }; bool operator==(Id, Id) { return false; } int operator+(Id, Id) { return 100; } enum E { a, b }; enum class S { x, y }; bool operator<(E, E) { return true; }
        \\bool operator==(S, S) { return false; } S operator|(S, S) { return S::y; } struct In { enum K { p, q } k; constexpr bool is() const { return k == q; } }; static_assert(In{In::q}.is());
        \\int main() { E e = b; S s = S::x; return e == b && e + 1 == 2 && b < a && !(s == S::x) && (s | s) == S::y == false && (e == Id(1)) == false && e + Id(1) == 100 ? 0 : 1; }
    , &.{});
}

test "names of functions as pointers" {
    try runs(
        \\extern "C" int puts(const char *);
        \\void g(int) {}
        \\template <bool B, class T = void> struct en {}; template <class T> struct en<true, T> { typedef T type; };
        \\template <class T> struct us { static const bool value = false; }; template <> struct us<unsigned> { static const bool value = true; };
        \\template <class T, typename en<us<T>::value, int>::type = 0> int at(const char *, T &v) { v = 4; return 1; }
        \\template <class T, class F> int comb(const char *p, T &v, F f) { unsigned x; int r = f(p, x); v = x; return r; }
        \\template <class T, typename en<!us<T>::value, int>::type = 0> int at(const char *p, T &v) { return comb(p, v, at<unsigned>); }
        \\int main() {
        \\  void *a = (void *)g, *b = (void *)&g, *c = reinterpret_cast<void *>(g); unsigned long d = (unsigned long)g; void *m = (void *)main;
        \\  int v = 0;
        \\  return a && a == b && b == c && d == (unsigned long)a && m != a && at("", v) == 1 && v == 4 ? 0 : 1; }
    , &.{});
}

test "arithmetic that says whether it overflows" {
    try runs(
        \\template <class A, class B, class R> constexpr bool add(A a, B b, R r) { R x{}; return !__builtin_add_overflow(a, b, &x) && x == r; }
        \\template <class A, class B, class R> constexpr bool sub(A a, B b, R r) { R x{}; return !__builtin_sub_overflow(a, b, &x) && x == r; }
        \\template <class A, class B, class R> constexpr bool mul(A a, B b, R r) { R x{}; return !__builtin_mul_overflow(a, b, &x) && x == r; }
        \\constexpr unsigned long long top = ~0ull;
        \\constexpr int numbers() {
        \\  if (!add(1, 2, 3) || add(2147483647, 1, 0) || !add(2147483647, 1, 2147483648ll) || !add(top, -1, top - 1) || add(top, 1, 0ull)) return 1;
        \\  if (!sub(1u, 2u, -1) || sub(1u, 2u, ~0u) || !sub(5ull, 3ull, 2ull) || sub(3ull, 5ull, -2ull)) return 2;
        \\  if (!mul(65536, 65536, 1ll << 32) || mul(65536, 65536, 0) || mul(top, 2ull, top) || !mul(top, 1ull, top) || mul(top, top, 1ll)) return 3;
        \\  if (!mul(-3ll, 5u, (short)-15) || mul(-3ll, 5u, (unsigned short)65521)) return 4;
        \\  unsigned __int128 big = (unsigned __int128)1 << 127;
        \\  if (add(big, big, big) || !add(big, big - 1, ~(unsigned __int128)0) || mul(big, (unsigned __int128)2, big) || sub(big, big + 1, big)) return 5;
        \\  if (!mul((unsigned __int128)top, (unsigned __int128)top, (unsigned __int128)top * top)) return 6;
        \\  return 0;
        \\}
        \\static_assert(numbers() == 0);
        \\int main() { return numbers(); }
    , &.{});
    try refused("int main() { const int r = 0; return __builtin_add_overflow(1, 2, &r); }", "that can be changed");
}

test "functions as conditions" {
    try runs(
        \\int f() { return 1; }
        \\int main() { bool b = f; if (f) return b && !!f ? 0 : 1; return 2; }
    , &.{});
}

test "braces in the bases of a class template" {
    try runs(
        \\template <bool B> struct truth { static constexpr bool value = B; };
        \\struct mark { int m = 7; };
        \\template <class T> struct has_size : truth < requires(T t) { t.size(); } >, mark {};
        \\struct sized { int size(); };
        \\int main() { has_size<int> h; return has_size<sized>::value && !has_size<int>::value && h.m == 7 ? 0 : 1; }
    , &.{});
}

test "arguments of aggregates and members said for some classes" {
    try runs(
        \\template <class T, int N> struct array { T items[N]; };
        \\template <class T> struct pair { T a; T b; };
        \\template <class T, int N> constexpr int count(const T (&)[N]) { return N; }
        \\template <class T> struct outer { template <class U> static int f(U) { return 1; } template <class U> struct in { static constexpr int n = 1; }; };
        \\template <> template <class U> int outer<int>::f(U) { return 2; }
        \\template <> template <> int outer<char>::f(long) { return 3; }
        \\template <> template <class U> struct outer<int>::in { static constexpr int n = 4; };
        \\int main() {
        \\  pair p{3, 4}; static_assert(__is_same(decltype(p), pair<int>));
        \\  if (p.b != 4 || count({1, 2, 3}) != 3) return 1;
        \\  if (outer<int>::f('a') != 2 || outer<char>::f(1l) != 3 || outer<char>::f(1) != 1) return 2;
        \\  return outer<int>::in<long>::n == 4 && outer<char>::in<long>::n == 1 ? 0 : 3;
        \\}
    , &.{});
}

test "attributes behind a constraint" {
    try runs(
        \\template <class T> concept small = sizeof(T) < 4;
        \\struct f {
        \\  template <class T> requires small<T> [[nodiscard]] constexpr auto operator()(T) const noexcept(noexcept(T())) { return 1; }
        \\  template <class T> requires(!small<T>) [[nodiscard]] constexpr auto operator()(T) const -> decltype(sizeof(T)) { return 2; }
        \\};
        \\int main() { return f{}('a') == 1 && f{}(1) == 2 ? 0 : 1; }
    , &.{});
}

test "members defined outside whose parameters have types of the class" {
    try runs(
        \\template <class T> struct traits;
        \\template <> struct traits<char> { typedef char type; static int length(const type *s); static bool less(type a, type b) noexcept { return a < b; } };
        \\inline int traits<char>::length(const type *s) { int n = 0; for (; !less(*s, type(1)); ++s) ++n; return n; }
        \\struct space { typedef unsigned long place; int at(place p); explicit space(place p); template <class R> bool holds(typename R::word w, place &p); int base; };
        \\inline int space::at(place p) { return base + (int)p; }
        \\space::space(place p) : base((int)p) {}
        \\struct regs { typedef int word; };
        \\template <class R> inline bool space::holds(typename R::word w, place &p) { p = w; return w != 0; }
        \\int main() { space s(3); unsigned long p = 0; return traits<char>::length("abc") == 3 && s.at(4) == 7 && s.holds<regs>(5, p) && p == 5 ? 0 : 1; }
    , &.{});
}

test "a class with the name of a template around it" {
    try runs(
        \\namespace a {
        \\template <class T> struct less { bool operator()(T x, T y) const { return x < y; } };
        \\template <class T> void destroy(T *) {}
        \\namespace ranges {
        \\struct less { template <class T, class U> constexpr bool operator()(T x, U y) const { return x < y; } using is_transparent = void; };
        \\struct destroy { constexpr int operator()(int *p) const { return *p; } };
        \\inline namespace cpo { inline constexpr auto gone = destroy{}; }
        \\template <class C = less> bool in_order(int x, long y, C c = {}) { return c(x, y); }
        \\}
        \\}
        \\int main() { int n = 5; return a::ranges::in_order(1, 2) && a::less<int>()(1, 2) && a::ranges::gone(&n) == 5 ? 0 : 1; }
    , &.{});
}

test "classes in class templates are defined when they are needed" {
    try runs(
        \\template <int N> struct big {
        \\  struct division { big quotient{}; big rest{}; };
        \\  template <class T> struct typed { T value; constexpr explicit typed(T v) : value(v) {} };
        \\  struct never { typename typed<big>::nothing x; };
        \\  struct exponent : typed<int> { using up = typed<int>; using up::up; static constexpr auto zero() { return exponent(N); } };
        \\  union both { int i; char c; };
        \\  int word = N;
        \\  constexpr big() = default;
        \\  constexpr division divide() const { division d; d.rest.word = word % 10; d.quotient.word = word / 10; return d; }
        \\  static int step(both *p) { return (int)((char *)(p + 1) - (char *)p); }
        \\};
        \\static_assert(big<42>().divide().rest.word == 2 && big<3>::exponent::zero().value == 3);
        \\int main() { return big<57>().divide().quotient.word == 5 && big<1>::exponent(4).value == 4 && big<1>::step(nullptr) == 4 ? 0 : 1; }
    , &.{});
    try refused("template <class T> struct a { struct in { typename T::nothing x; }; in *p; }; int main() { a<int> x; return x.p->x; }", "");
}

test "a constructor of an instance that is asked for" {
    try runs(
        \\template <class T> struct list { typedef T value; int n; list(); list(const value &x, int n); list(const list &); ~list(); };
        \\template <class T> inline list<T>::list() : n(1) {}
        \\template <class T> list<T>::list(const value &, int n) : n(n) {}
        \\template <class T> list<T>::list(const list &o) : n(o.n + 1) {}
        \\template <class T> list<T>::~list() {}
        \\template list<int>::list(const int &, int);
        \\template list<int>::~list();
        \\int main() { list<int> a(1, 5), b = a; return b.n == 6 && list<char>().n == 1 ? 0 : 1; }
    , &.{});
}

test "types that are known while constants are computed" {
    try runs(
        \\namespace std { class type_info { public: virtual ~type_info(); const char *name() const { return s; } bool operator==(const type_info &o) const { return s == o.s; } private: const char *s; }; }
        \\struct policy { void (*const call)(); bool empty; const std::type_info *info; };
        \\template <class T> const policy *make() { static constexpr policy p = {nullptr, true, &typeid(T)}; return &p; }
        \\int main() { return make<int>()->info == &typeid(int) && make<void>()->info != make<int>()->info && make<policy>()->empty ? 0 : 1; }
    , &.{});
}

test "a guide of the program goes before the others" {
    try runs(
        \\template <class A, class B> struct pair { A first; B second; constexpr pair(const A &a, const B &b) : first(a), second(b) {} template <class U, class V> constexpr pair(U &&u, V &&v) : first(u), second(v) {} };
        \\template <class A, class B> pair(A, B) -> pair<A, B>;
        \\template <class T> struct one { T t; };
        \\template <class T> one(T) -> one<T>;
        \\constexpr int f(int n) { return n; }
        \\int main() { auto p = pair{f(1), f(2)}; one o{5}; const int c = 3; auto q = pair{c, 'x'}; static_assert(__is_same(decltype(q), pair<int, char>)); return p.second == 2 && o.t == 5 && q.first == 3 ? 0 : 1; }
    , &.{});
}

test "static members with a value in the class that are defined outside of it" {
    try runs(
        \\template <class T> struct text { typedef unsigned long size_type; static const size_type npos = -1; static constexpr int width = 4; };
        \\template <class T> const typename text<T>::size_type text<T>::npos;
        \\template <class T> constexpr int text<T>::width;
        \\template const text<char>::size_type text<char>::npos;
        \\struct plain { static const int n = 3; static constexpr int m = 5; };
        \\const int plain::n;
        \\constexpr int plain::m;
        \\const int *at(const int &r) { return &r; }
        \\int main() { const unsigned long *p = &text<char>::npos; return *p == ~0ul && *at(plain::n) == 3 && *at(plain::m) == 5 && *at(text<int>::width) == 4 ? 0 : 1; }
    , &.{});
    try refused("struct A { static const int n = 3; }; const int A::n; const int A::n; int main() { return 0; }", "defined twice");
}

test "bases by decltype, and written arguments around a pack" {
    try runs(
        \\struct yes { static constexpr bool value = true; }; struct no { static constexpr bool value = false; };
        \\template <class T> yes test(int, typename T::type * = 0); template <class T> no test(...);
        \\template <class T> struct has : decltype(test<T>(0)) {};
        \\struct with { typedef int type; };
        \\template <class... Ts, int N = 7> constexpr int count() { return sizeof...(Ts) * 10 + N; }
        \\int main() { return has<with>::value && !has<int>::value && count<int, char>() == 27 && count<>() == 7 ? 0 : 1; }
    , &.{});
}

test "explicit conversions to the class that is made, and lists that are assigned" {
    try runs(
        \\struct days { int n; explicit constexpr days(int n) : n(n) {} };
        \\struct date { int y; explicit constexpr operator days() const { return days(y * 365); } };
        \\struct pair { int a, b; };
        \\int main() { date d{2}; auto x = days{d}; days y(d); auto z = static_cast<days>(d); pair p{1, 2}; p = {3, 4}; int s = p.a * 10 + p.b; p = {}; return x.n == 730 && y.n == 730 && z.n == 730 && s == 34 && p.a == 0 && p.b == 0 ? 0 : 1; }
    , &.{});
    try refused("struct A {}; struct B { explicit operator A() const { return A(); } }; int main() { B b; A a = b; return 0; }", "");
}

test "members of unnamed unions that are variables" {
    try runs(
        \\struct A { int n; int f(int x) { union { int i; unsigned char c[4]; }; i = x; c[0] = 9; n = i; return i; } };
        \\int g(int x) { union { int i; struct { short lo, hi; }; }; i = x; return lo + hi; }
        \\int main() { A a{0}; return a.f(256) == 265 && a.n == 265 && g(0x20001) == 3 ? 0 : 1; }
    , &.{});
}

test "definitions outside of the class do not repeat static" {
    try runs(
        \\template <class T> struct space { static int find(int n); template <class U> static int each(U u); template <class U> struct in; T t; };
        \\template <class T> int space<T>::find(int n) { return n + each('a'); }
        \\template <class T> template <class U> int space<T>::each(U u) { return sizeof(T) + sizeof(u); }
        \\template <class T> template <class U> struct space<T>::in final { U u; T t; };
        \\struct plain { template <class U> static int f(U u); }; template <class U> int plain::f(U u) { return u + 1; }
        \\int main() { space<int>::in<char> i{'a', 3}; return space<int>::find(1) == 6 && plain::f(4) == 5 && i.t == 3 ? 0 : 1; }
    , &.{});
}

test "names of inline and unnamed namespaces, and variables made from this" {
    try runs(
        \\namespace lib { inline namespace v1 { namespace { enum order { relaxed, acquire = 2 }; } } int f() { return acquire; } }
        \\struct part; struct whole { int n; int f(); };
        \\struct part { whole *w; part(whole *w) : w(w) {} int get() { return w->n; } };
        \\int whole::f() { part p(this); return p.get(); }
        \\int main() { whole w{4}; return lib::f() == 2 && w.f() == 4 ? 0 : 1; }
    , &.{});
}

test "constructors of abstract classes that call another, and alignas of a class" {
    try runs(
        \\struct node { int k; node(int k, int) : k(k) {} node(int k) : node(k + 1, 0) {} virtual int f() = 0; };
        \\struct leaf : node { leaf() : node(1) {} int f() override { return k; } };
        \\template <class T> struct alignas(16) wide { T t; };
        \\template <class T> struct room { alignas(wide<T>) char bytes[sizeof(wide<T>)]; };
        \\int main() { leaf l; node &n = l; return n.f() == 2 && alignof(room<int>) == 16 ? 0 : 1; }
    , &.{});
}

test "operator new and delete that nobody declares" {
    try runs(
        \\namespace std { enum class align_val_t : unsigned long {}; }
        \\struct alignas(64) line { int n; line() : n(3) {} };
        \\int main() {
        \\    void *a = ::operator new(8); ::operator delete(a);
        \\    void *b = __builtin_operator_new(8, std::align_val_t(64)); bool good = (unsigned long)b % 64 == 0; __builtin_operator_delete(b, std::align_val_t(64));
        \\    line *l = new line[2]; good = good && (unsigned long)l % 64 == 0 && l[1].n == 3; delete[] l;
        \\    int x = 4; __builtin_assume_dereferenceable(&x, sizeof x);
        \\    return good && x == 4 ? 0 : 1;
        \\}
    , &.{});
}

test "objects of classes as template arguments" {
    try runs(
        \\struct point { int x, y; constexpr point(int x, int y) : x(x), y(y) {} constexpr point operator+(point o) const { return point(x + o.x, y + o.y); } };
        \\template <point P> struct at { static constexpr int sum = P.x + P.y; int get() { const point &r = P; return r.x; } };
        \\template <point P> int id() { static int n; return ++n; }
        \\template <class T> struct box { T t; constexpr box(T t) : t(t) {} };
        \\template <box B> constexpr auto open() { return B.t; }
        \\template <auto V> constexpr int first() { return V.x; }
        \\int main() {
        \\    static_assert(__is_same(at<point(1, 2)>, at<point(0, 1) + point(1, 1)>));
        \\    static_assert(!__is_same(at<point(1, 2)>, at<point(2, 1)>));
        \\    id<point(1, 0)>(); id<point{1, 0}>();
        \\    return at<point(1, 2)>::sum == 3 && at<point(5, 2)>().get() == 5 && id<point(1, 0)>() == 3 && id<point(0, 0)>() == 1 && open<7>() == 7 && first<point(8, 1)>() == 8 ? 0 : 1;
        \\}
    , &.{});
    try refused("struct A { int n; constexpr A(int n) : n(n) {} }; template <A a> struct B {}; int v; B<A(v)> b; int main() { return 0; }", "");
}

test "overloaded functions and references to variables as template arguments" {
    try runs(
        \\struct lock { int n; };
        \\int twice(int x) { return 2 * x; } long twice(long x) { return 3 * x; }
        \\template <class T> T same(T t) { return t; }
        \\template <int (*F)(int)> int call(int x) { return F(x); }
        \\template <class T, T (*F)(T)> struct user { static T run(T t) { return F(t); } };
        \\template <class T> struct global { static T instance; }; template <class T> T global<T>::instance = {5};
        \\template <class T, T &R> struct guard { static int get() { return ++R.n; } };
        \\int count = 1;
        \\template <int &R> void add() { R += 2; }
        \\int main() { add<count>(); return call<twice>(4) == 8 && user<long, twice>::run(4) == 12 && call<same>(6) == 6 && guard<lock, global<lock>::instance>::get() == 6 && global<lock>::instance.n == 6 && count == 3 ? 0 : 1; }
    , &.{});
}

test "a pointer that is said to be aligned" {
    try runs(
        \\template <unsigned long N, class T> constexpr T *assume(T *p) { return static_cast<T *>(__builtin_assume_aligned(p, N)); }
        \\alignas(16) int a[4] = {1, 2, 3, 4};
        \\int main() { const int *p = a; const void *q = __builtin_assume_aligned(p + 1, 16, sizeof(int)); return assume<16>(a)[2] == 3 && *assume<16>(p) == 1 && q == a + 1 ? 0 : 1; }
    , &.{});
    try refused("int main() { int x; __builtin_assume_aligned(&x); return 0; }", "two or three arguments");
}

test "a class in a class with the name of a template around it" {
    try runs(
        \\namespace lib { template <class C, class T> struct iterator { T t; };
        \\struct path { class iterator; typedef iterator const_iterator; iterator begin() const; int n = 6; };
        \\class path::iterator { public: int at; int operator*() const { return at; } };
        \\path::iterator path::begin() const { iterator i; i.at = n; return i; } }
        \\int main() { lib::path p; lib::iterator<int, char> i{'a'}; return *p.begin() == 6 && i.t == 'a' ? 0 : 1; }
    , &.{});
}

test "a class with a qualified name whose bases are named from inside" {
    try runs(
        \\namespace lib { struct locale { struct facet { int refs; facet(int r) : refs(r) {} virtual ~facet() {} virtual int id() const { return 1; } }; class imp; static int run(); }; }
        \\class lib::locale::imp : public facet { public: imp() : facet(3) {} int id() const override { return refs + 1; } };
        \\int lib::locale::run() { imp i; const facet &f = i; return f.id(); }
        \\int main() { return lib::locale::run() == 4 ? 0 : 1; }
    , &.{});
}

test "a member operator against free ones that fit alike" {
    try runs(
        \\template <class C> struct stream { int got = 0; stream &operator<<(double) { got = 1; return *this; } stream &operator<<(const void *) { got = 2; return *this; } };
        \\template <class C> stream<C> &operator<<(stream<C> &s, char) { s.got = 3; return s; }
        \\template <class C> stream<C> &operator<<(stream<C> &s, signed char) { s.got = 4; return s; }
        \\template <class C> stream<C> &operator<<(stream<C> &s, const char *) { s.got = 5; return s; }
        \\int main() { stream<char> s; s << 1.5; int a = s.got; s << 'x'; int b = s.got; s << "x"; int c = s.got; s << &a; return a == 1 && b == 3 && c == 5 && s.got == 2 ? 0 : 1; }
    , &.{});
    try refused("struct A { int operator+(long); }; int operator+(A &, char); int main() { A a; return a + 1; }", "more than one operator");
}

test "an operator template of a namespace that is a friend of a class template" {
    try runs(
        \\template <class C, class T> struct string;
        \\template <class C, class T> bool operator==(const string<C, T> &a, const C *b);
        \\template <class C, class T> struct string { C c; string(C c) : c(c) {} template <class C2, class T2> friend bool operator==(const string<C2, T2> &, const C2 *); private: int secret = 1; };
        \\template <class C, class T> bool operator==(const string<C, T> &a, const C *b) { return a.c == *b && a.secret == 1; }
        \\int main() { string<char, int> s('*'); string<wchar_t, int> w(L'*'); return s == "*" && !(s == "+") && w == L"*" ? 0 : 1; }
    , &.{});
}

test "constant unions with objects that have virtual functions" {
    try runs(
        \\struct base { constexpr base(int n) : n(n) {} virtual int get() const { return n; } int n; };
        \\struct leaf : base { constexpr leaf(int n) : base(n), m(n + 1) {} int get() const override { return m; } int m; };
        \\union holder { leaf l; char none; constexpr holder() : l(4) {} constexpr holder(int) : none(0) {} ~holder() {} };
        \\struct two { base b; leaf l; constexpr two() : b(1), l(2) {} };
        \\union pair { struct both { two t; } x; char none; constexpr pair() : x{} {} ~pair() {} };
        \\constinit holder h; constinit holder empty(0); constinit pair q;
        \\int ask(const base &b) { return b.get(); }
        \\int main() { return ask(h.l) == 5 && *(void **)&empty == nullptr && ask(q.x.t.b) == 1 && ask(q.x.t.l) == 3 ? 0 : 1; }
    , &.{});
}

test "folds in the constraints of an alias" {
    try runs(
        \\template <class T> concept small = sizeof(T) <= 4; template <class F, class... A> concept calls = requires(F f, A... a) { f(a...); };
        \\template <class F, class... A> requires(small<A> && ...) && calls<F, A...> using result = decltype(F()(A()...));
        \\struct add { long operator()(int a, char b) { return a + b; } };
        \\template <class F, class... A> concept has = requires { typename result<F, A...>; };
        \\template <class... A> requires(... || small<A>) int any(A...) { return 1; } int any(...) { return 2; }
        \\static_assert(has<add, int, char> && !has<add, long, char> && !has<add, int *, char>);
        \\int main() { result<add, int, char> r = 3; return r == 3 && any(1l, 1) == 1 && any(1l, 2l) == 2 ? 0 : 1; }
    , &.{});
}

test "constructors inherited through the name of an alias template" {
    try runs(
        \\template <class Op, class I, class... A> struct forward_impl { int n; template <class... B> constexpr explicit forward_impl(B... b) : n((0 + ... + b)) {} };
        \\template <class Op, class... A> using forward = forward_impl<Op, int, A...>;
        \\template <class F, class A> struct bind_back : forward<F, A> { using forward<F, A>::forward; };
        \\int main() { bind_back<int, char> b(1, 2, 3); return b.n == 6 ? 0 : 1; }
    , &.{});
}

test "a pack in a parameter from which nothing is deduced" {
    try runs(
        \\template <class T> struct identity { using type = T; }; template <class T> using identity_t = typename identity<T>::type;
        \\template <class C, class... A> struct checked { const C *s; template <class T> constexpr checked(const T &t) : s(t) {} };
        \\template <class... A> using format_string = checked<char, identity_t<A>...>;
        \\template <class... A> int format(format_string<A...> f, A &&...a) { return f.s[0] + sizeof...(a); }
        \\struct text { int n; };
        \\int main() { const text t{1}; return format("a", t, 2) == 'a' + 2 && format("b") == 'b' ? 0 : 1; }
    , &.{});
}

test "a class that is only named in an alias" {
    try runs(
        \\struct stat { int size; }; int stat(const char *, struct stat *s) { s->size = 5; return 0; }
        \\namespace lib { using info = struct stat; using fixed = const struct stat; struct later; using early = struct later; struct later { int n; };
        \\int ask() { info i; ::stat("", &i); fixed f = i; early e{2}; return f.size + e.n; } }
        \\int main() { return lib::ask() == 7 ? 0 : 1; }
    , &.{});
}

test "an unnamed union whose member the program destroys" {
    try runs(
        \\int gone; struct part { int n; part(int n) : n(n) {} ~part() { ++gone; } };
        \\struct whole { part first; union { part last; }; whole(bool yes) : first(1), last(2) { if (yes) throw 3; } ~whole() { last.~part(); } };
        \\struct outer : whole { outer() : whole(false) {} };
        \\int main() {
        \\    { outer o; if (o.last.n != 2) return 1; } if (gone != 2) return 2;
        \\    try { whole w(true); } catch (int i) { return i == 3 && gone == 4 ? 0 : 3; }
        \\    return 4;
        \\}
    , &.{});
    try refused("struct A { ~A(); }; struct B { union { A a; }; B() {} }; int main() { B b; return 0; }", "");
}

test "attributes behind the parameters of a lambda" {
    try runs(
        \\template <int... I> struct list {};
        \\template <class T> int all(T *p) { return [=]<int... I>(list<I...>) __attribute__((__always_inline__)) noexcept { return (p[I] + ...); }(list<0, 1, 2>{}); }
        \\int main() { int a[] = {1, 2, 3}; auto f = [&](int i) __attribute__((__no_sanitize__("memory"))) noexcept -> int { return a[i]; }; static_assert(noexcept(f(0))); return all(a) == 6 && f(2) == 3 ? 0 : 1; }
    , &.{});
}

test "arguments of alias templates that are found" {
    try runs(
        \\template <class F> struct guard_impl { F f; bool done = false; guard_impl() = delete; explicit guard_impl(F f) : f(f) {} guard_impl(const guard_impl &) = delete; ~guard_impl() { if (!done) f(); } };
        \\template <class F> using guard = guard_impl<F>;
        \\template <class A, class B> struct pair { A a; B b; pair(A a, B b) : a(a), b(b) {} };
        \\template <class X, class Y> using turned = pair<Y, X>;
        \\int main() {
        \\    int n = 0; { guard g([&] { n += 2; }); guard h{[&] { n += 1; }}; h.done = true; }
        \\    turned t(1, 'a'); static_assert(__is_same(decltype(t), pair<int, char>)); const turned u = t; static_assert(__is_same(decltype(u), const pair<int, char>));
        \\    return n == 2 && t.b == 'a' && u.a == 1 ? 0 : 1;
        \\}
    , &.{});
    // Aliases that say some of the arguments, or compute them.
    try runs(
        \\template <class T> struct usual { T *p = 0; }; template <class T> struct other { int id; other(int i) : id(i) {} };
        \\template <class T, class A = usual<T>> struct list { T first; A a; list(T t) : first(t), a{} {} list(T t, const A &a) : first(t), a(a) {} };
        \\namespace pm { template <class T> using list = ::list<T, other<T>>; }
        \\template <class T, class U> struct A { A(T, U *) {} T t; }; template <class T> using B = A<T, const char>; template <class T> using C = A<T *, int>;
        \\template <class T, int N> struct arr { T a[N]; }; template <class T, class... U> arr(T, U...) -> arr<T, 1 + sizeof...(U)>; template <int N> using ints = arr<int, N>; template <class T> using two = arr<T, 2>;
        \\template <class T> concept small = sizeof(T) < 4; template <small T> using tiny = usual<T>;
        \\template <class A, class B> struct from { from(A) {} from(B, int = 0) {} }; template <class T> using fixed = from<long, T>;
        \\int main() {
        \\    pm::list l(1, other<int>(4)); static_assert(__is_same(decltype(l), list<int, other<int>>));
        \\    B b(1, "x"); static_assert(__is_same(decltype(b), A<int, const char>)); int n = 0; C c(&n, &n); static_assert(__is_same(decltype(c), A<int *, int>));
        \\    ints i{1, 2, 3}; static_assert(sizeof(i) == 12); two t{'a', 'b'}; static_assert(sizeof(t) == 2);
        \\    fixed f('a', 1); static_assert(__is_same(decltype(f), from<long, char>));
        \\    return l.a.id == 4 && i.a[2] == 3 && t.a[1] == 'b' ? 0 : 1;
        \\}
    , &.{});
    try refused("template <class T, class U> struct A { A(T, U) {} }; template <class T> using B = A<T, T>; int main() { B b(1, 'a'); return 0; }", "cannot be found");
    try refused("template <class T, class U> struct A { A(T, U) {} }; template <class T> using B = A<T *, int>; int main() { B b(1, 1); return 0; }", "cannot be found");
    try refused("template <class T> using P = T *; int main() { P p(0); return 0; }", "needs arguments");
}

test "what the body of an explicit specialization sees" {
    try runs(
        \\template <class T> struct store { const int *weeks() const; template <class U> int each(U u) const { return 0; } };
        \\static int *begin() { static int days[2]; days[1] = 7; return days; }
        \\template <> const int *store<char>::weeks() const { static const int *w = begin(); return w; }
        \\template <> template <> int store<char>::each(int i) const { return begin()[i]; }
        \\int main() { store<char> s; return s.weeks()[1] == 7 && s.each(1) == 7 && s.each('a') == 0 ? 0 : 1; }
    , &.{});
}

test "a friend declaration that comes while the body of the function is read" {
    try runs(
        \\struct stream { int n; }; int file(stream &s);
        \\template <class T> struct buffer { T t; friend int file(stream &); };
        \\int file(stream &s) { buffer<int> b{s.n}; return b.t + s.n; }
        \\int main() { stream s{4}; return file(s) == 8 ? 0 : 1; }
    , &.{});
}

test "functions that must run while compiling" {
    try runs(
        \\template <class A, class B> inline constexpr bool same = false; template <class A> inline constexpr bool same<A, A> = true;
        \\template <class T> consteval int kind(); template <class T> requires same<T, char> consteval int kind() { return 1; } template <class T> consteval int kind() { return 2; }
        \\template <class... T> struct kinds { static constexpr int all[sizeof...(T)] = {kind<T>()...}; };
        \\int main() { static_assert(kinds<char, int>::all[0] == 1); return kinds<int, char>::all[0] == 2 && kinds<int, char>::all[1] == 1 ? 0 : 1; }
    , &.{});
}

test "constraints whose arguments have expressions in them" {
    try runs(
        \\template <class T> T &&declval() noexcept; template <class T> using result = decltype(*declval<T &>());
        \\template <class T> concept any = sizeof(T *) != 0; template <class T> concept plain = any<result<T>>; template <class T> concept more = plain<T> && any<T>;
        \\template <class T> struct traits { static const int n = 0; }; template <plain T> struct traits<T> { static const int n = 1; }; template <more T> struct traits<T> { static const int n = 2; };
        \\struct it { it operator*(); };
        \\int main() { return traits<it>::n == 2 && traits<int>::n == 0 ? 0 : 1; }
    , &.{});
}

test "noexcept of a friend whose constraints do not hold" {
    try runs(
        \\void swap_all(int &, int &) noexcept; void swap_all(int &a, int &b) noexcept { int c = a; a = b; b = c; }
        \\template <class T> concept swaps = requires(T &a) { swap_all(a, a); };
        \\template <class T> struct box { T t; friend void swap(box &a, box &b) noexcept(noexcept(swap_all(a.t, b.t))) requires swaps<T> { swap_all(a.t, b.t); } };
        \\struct other {};
        \\int main() { box<other> o; box<int> a{1}, b{2}; static_assert(noexcept(swap(a, b))); swap(a, b); return a.t == 2 && b.t == 1 ? 0 : 1; }
    , &.{});
}

test "constructors of a class made from a template that are written for it alone" {
    try runs(
        \\struct base { int n; base(int n) : n(n) {} };
        \\template <class T> struct store : base { int more; explicit store(int); explicit store(const T *); ~store(); void init() { more = n + 1; } };
        \\static int gone = 0; static int twice(int n) { return n * 2; } template <class T> struct temp { T t; explicit temp(T t) : t(t) {} };
        \\template <> store<char>::store(int n) : base(twice(n)) { const temp<int> t(n); more = t.t; }
        \\template <> store<char>::store(const char *s) : base(s[0]) { init(); }
        \\template <> store<char>::~store() { gone += twice(1); }
        \\int main() { { store<char> a(4), b("a"); if (a.n != 8 || a.more != 4 || b.n != 'a' || b.more != 'b') return 1; } return gone == 4 ? 0 : 2; }
    , &.{});
    try refused("template <class T> struct A { A(int) {} }; template <> A<char>::A(char *) {} int main() { return 0; }", "no template");
}

test "functions bind to & before &&" {
    try runs(
        \\template <class T> T *address(T &x) noexcept { return &x; } template <class T> T *address(const T &&) noexcept = delete;
        \\template <class T> void proxy(void *p) { *static_cast<T *>(p) = 5; } void plain(void *p) { *static_cast<int *>(p) += 1; }
        \\void call(void *p, void (*f)(void *)) { f(p); } template <class T> int which(T &) { return 1; } template <class T> int which(T &&) { return 2; }
        \\int main() { int n = 0; call(address(n), address(proxy<int>)); call(&n, address(plain)); return n == 6 && which(plain) == 1 && which(n) == 1 && which(3) == 2 ? 0 : 1; }
    , &.{});
}

test "bases of a pack in the initializers of a constructor" {
    try runs(
        \\template <int I, class T> struct leaf { T t; template <class U> explicit leaf(U &&u) : t(static_cast<U &&>(u)) {} leaf(int, int n) : t(n + I) {} };
        \\template <int... I> struct list {}; struct each {}; template <class L, class... T> struct impl;
        \\template <int... I, class... T> struct impl<list<I...>, T...> : leaf<I, T>... {
        \\  template <class... A> explicit impl(each, A &&...a) : leaf<I, T>(static_cast<A &&>(a))... {}
        \\  explicit impl(int n) : leaf<I, T>{0, n}... {}
        \\};
        \\template <class... B> struct all : B... { all(B... b) : B(b)... {} };
        \\struct one { int a; }; struct two { int b; };
        \\int main() {
        \\  int n = 7; impl<list<0, 1>, int &, char> x(each(), n, 'c'); static_cast<leaf<0, int &> &>(x).t = 8;
        \\  impl<list<0, 1>, int, long> y(3); impl<list<>> none(each{});
        \\  all<one, two> z(one{1}, two{2});
        \\  return n == 8 && static_cast<leaf<1, char> &>(x).t == 'c' && static_cast<leaf<1, long> &>(y).t == 4 && z.a == 1 && z.b == 2 ? 0 : 1;
        \\}
    , &.{});
}

test "vectors made by their type and a list" {
    try runs(
        \\template <class T, unsigned long N> using vec __attribute__((__ext_vector_type__(N))) = T; template <int... I> struct list {};
        \\template <class V, class P> V load(P p) { return [=]<int... I, int... Z>(list<I...>, list<Z...>) { return V{p[I]..., ((void)Z, 0)...}; }(list<0, 1, 2>{}, list<0>{}); }
        \\template <class T, unsigned long N> T last(vec<T, N> v) { return v[N - 1]; }
        \\int main() {
        \\  char c[] = {1, 2, 3, 4}; auto a = load<vec<int, 4>>(c); auto b = vec<int, 4>{5, 6}; auto z = vec<int, 4>{};
        \\  static_assert(__is_same(decltype(b), vec<int, 4>) && __is_same(decltype(z), vec<int, 4>));
        \\  return a[2] == 3 && a[3] == 0 && b[1] == 6 && z[0] == 0 && last(vec<int, 4>{1, 2, 3, 9}) == 9 ? 0 : 1;
        \\}
    , &.{});
}

test "several operator delete in one class" {
    const start =
        \\using size_t = decltype(sizeof 0); extern "C" void note(int); void operator delete(void *) noexcept; void *operator new(size_t);
        \\namespace std { enum class align_val_t : size_t {}; struct destroying_delete_t { explicit destroying_delete_t() = default; }; }
        \\
    ;
    try runs(start ++
        \\struct A {
        \\  long a; ~A() {} static void operator delete(void *p, size_t n) { note(2); ::operator delete(p); } static void operator delete(void *p) { note(1); ::operator delete(p); }
        \\  static void operator delete[](void *p, size_t n) { note(n >= 24 ? 24 : 0); ::operator delete(p); } static void operator delete[](void *p, int, int);
        \\};
        \\struct B { virtual ~B() {} static void operator delete(void *p, size_t n, std::align_val_t) { note(3); ::operator delete(p); } static void operator delete(void *p, size_t n) { note((int)n); ::operator delete(p); } };
        \\struct C : B { long c[2]; };
        \\template <class T> struct D { virtual ~D() {} static void operator delete(void *p) { note(sizeof(T)); ::operator delete(p); } static void operator delete(void *p, size_t) { note(4); } };
        \\struct E : D<short> { ~E() {} };
        \\int main() { delete new A; delete[] new A[2]; B *b = new C; delete b; D<short> *d = new E; delete d; return 0; }
    , &.{ 1, 24, 24, 2 });
    // It destroys the object itself; the one with an alignment is for objects that need it.
    try runs(start ++
        \\struct A {
        \\  int n; explicit A(int n) : n(n) {} ~A() { note(n); }
        \\  static void operator delete(A *a, std::destroying_delete_t) { note(100); a->~A(); ::operator delete(a); }
        \\  static void operator delete(void *p) { note(5); }
        \\};
        \\struct B : A { B() : A(7) {} };
        \\struct V { virtual ~V() { note(1); } static void operator delete(V *v, std::destroying_delete_t, size_t n) { note((int)n); v->~V(); ::operator delete(v); } };
        \\struct W : V { long w; ~W() { note(2); } };
        \\struct alignas(32) L { char c; static void operator delete(void *p) { note(6); } static void operator delete(void *p, std::align_val_t a) { note((int)a); ::operator delete(p); } static void *operator new(size_t n) { return ::operator new(n); } };
        \\int main() { delete new A(3); A *b = new B; delete b; V *v = new W; delete v; delete new L; A *none = nullptr; delete none; return 0; }
    , &.{ 100, 3, 100, 7, 16, 2, 1, 32 });
    try refused(start ++ "struct A { static void operator delete(void *, int, int); }; void f(A *a) { delete a; } int main() { return 0; }", "fits");
    try refused(start ++ "struct A { static void operator delete(void *) = delete; static void operator delete(void *, size_t); }; void f(A *a) { delete a; } int main() { return 0; }", "is deleted");
}

test "a base of an lvalue by an rvalue reference" {
    try runs(
        \\template <int I, class T> struct leaf { T t; explicit leaf(T &&t) : t(static_cast<T &&>(t)) {} T &get() { return t; } leaf(leaf &&) = delete; };
        \\template <class T> struct both : leaf<1, int>, leaf<0, T> { both(int n, T &&t) : leaf<1, int>(static_cast<int &&>(n)), leaf<0, T>(static_cast<T &&>(t)) {} };
        \\template <class T> T &&get(both<T> &&b) { return static_cast<T &&>(static_cast<leaf<0, T> &&>(b).get()); }
        \\struct fun { int *p; void operator()() && { ++*p; } };
        \\int main() { int n = 0; fun f{&n}; both<fun &&> b(1, static_cast<fun &&>(f)); get(static_cast<both<fun &&> &&>(b))(); leaf<1, int> &&l = static_cast<leaf<1, int> &&>(b); l.t = 5; return n == 1 && b.leaf<1, int>::t == 5 ? 0 : 1; }
    , &.{});
}

test "memory of new in constants" {
    try runs(
        \\struct node { int n; node *next = nullptr; constexpr node(int n) : n(n) {} constexpr ~node() { delete next; } };
        \\constexpr int chain(int k) { node *first = nullptr; for (int i = 0; i < k; i++) { node *x = new node(i); x->next = first; first = x; } int s = 0; for (node *x = first; x; x = x->next) s = s * 3 + x->n; delete first; return s; }
        \\static_assert(chain(4) == 3 * 27 + 2 * 9 + 1 * 3);
        \\constexpr int array(int n) { int *p = new int[n]{1, 2}; int s = 0; for (int i = 0; i < n; i++) s = s * 10 + p[i]; delete[] p; return s; } static_assert(array(4) == 1200);
        \\struct counted { int *n; constexpr counted() : n(nullptr) {} constexpr ~counted() { if (n) ++*n; } };
        \\constexpr int all() { int n = 0; counted *p = new counted[3]; for (int i = 0; i < 3; i++) p[i].n = &n; delete[] p; return n; } static_assert(all() == 3);
        \\struct base { constexpr virtual int id() const { return 1; } constexpr virtual ~base() {} }; struct derived : base { int *n; constexpr derived(int *n) : n(n) {} constexpr int id() const override { return 2; } constexpr ~derived() { *n = 9; } };
        \\constexpr int poly() { int n = 0; base *b = new derived(&n); int k = b->id(); delete b; return k * 10 + n; } static_assert(poly() == 29);
        \\constexpr int size(const char *s) { struct text { char *p; int n = 0; constexpr text(const char *s) { while (s[n]) ++n; p = new char[n + 1]{}; for (int i = 0; i < n; i++) p[i] = s[i]; } constexpr ~text() { delete[] p; } }; return text(s).n; }
        \\constexpr int length = size("four"); static_assert(length == 4);
        \\int main() { return chain(3) == 2 * 9 + 3 && array(3) == 120 && poly() == 29 ? 0 : 1; }
    , &.{});
    // std::allocator and std::construct_at.
    try runs(
        \\using size_t = decltype(sizeof 0); void *operator new(size_t); void operator delete(void *) noexcept; constexpr void *operator new(size_t, void *p) noexcept { return p; }
        \\namespace std {
        \\  template <class T> struct allocator { constexpr T *allocate(size_t n) { return static_cast<T *>(::operator new(n * sizeof(T))); } constexpr void deallocate(T *p, size_t) { ::operator delete(p); } };
        \\  template <class T, class... A> constexpr T *construct_at(T *p, A &&...a) { return ::new ((void *)p) T(static_cast<A &&>(a)...); }
        \\  template <class T> constexpr void destroy_at(T *p) { p->~T(); }
        \\}
        \\template <class T> struct list {
        \\  T *p = nullptr; size_t n = 0, room = 0; std::allocator<T> a;
        \\  constexpr void add(T t) { if (n == room) { size_t m = room ? 2 * room : 1; T *q = a.allocate(m); for (size_t i = 0; i < n; i++) { std::construct_at(q + i, static_cast<T &&>(p[i])); std::destroy_at(p + i); } if (p) a.deallocate(p, room); p = q; room = m; } std::construct_at(p + n++, static_cast<T &&>(t)); }
        \\  constexpr ~list() { for (size_t i = 0; i < n; i++) std::destroy_at(p + i); if (p) a.deallocate(p, room); }
        \\};
        \\struct pair { int a; long b; constexpr pair(int a, long b) : a(a), b(b) {} };
        \\constexpr long sum(int n) { list<pair> l; for (int i = 0; i < n; i++) l.add(pair(i, i * i)); long s = 0; for (size_t i = 0; i < l.n; i++) s += l.p[i].a + l.p[i].b; return s; }
        \\static_assert(sum(10) == 45 + 285);
        \\int main() { return sum(5) == 10 + 30 ? 0 : 1; }
    , &.{});
    try refused("constexpr int f() { int *p = new int[2]{}; delete p; return 1; } static_assert(f()); int main() { return 0; }", "delete[]");
    try refused("constexpr int f() { int n = 1; delete &n; return 1; } static_assert(f()); int main() { return 0; }", "not from new");
    try refused("constexpr int *p = new int(3); int main() { return 0; }", "");
    try refused("constexpr int f() { return *new int; } static_assert(f()); int main() { return 0; }", "without a value");
}

test "__builtin_bit_cast in constants" {
    try runs(
        \\static_assert(__builtin_bit_cast(unsigned, 1.0f) == 0x3f800000 && __builtin_bit_cast(double, 0x4000000000000000ull) == 2.0 && __builtin_bit_cast(int, 0xffffffffu) == -1);
        \\struct two { unsigned short a; unsigned char b[2]; }; struct bits { unsigned low : 4, high : 12, rest : 16; }; struct gap { char c; int n; }; struct bytes { unsigned char b[8]; };
        \\constexpr two t = __builtin_bit_cast(two, 0x04030201u); static_assert(t.a == 0x0201 && t.b[0] == 3 && t.b[1] == 4 && __builtin_bit_cast(unsigned, t) == 0x04030201u);
        \\constexpr bits b = __builtin_bit_cast(bits, 0xabcd1234u); static_assert(b.low == 4 && b.high == 0x123 && b.rest == 0xabcd);
        \\constexpr bytes y = __builtin_bit_cast(bytes, gap{7, 0x01020304}); static_assert(y.b[0] == 7 && y.b[4] == 4 && y.b[7] == 1);
        \\int main() { return __builtin_bit_cast(unsigned, t) == 0x04030201u && y.b[5] == 3 ? 0 : 1; }
    , &.{});
    try refused("struct gap { char c; int n; }; static_assert(__builtin_bit_cast(long, gap{1, 2}) != 0); int main() { return 0; }", "no value");
    try refused("int n; constexpr long f() { return __builtin_bit_cast(long, &n); } static_assert(f() != 0); int main() { return 0; }", "pointer");
}

test "virtual bases in constants" {
    // Where the base of a variable is, is known in every standard.
    try runs("struct A { int a = 3; }; struct B : virtual A { int b = 4; }; struct C : B { int c = 5; }; C c; constinit A *a = &c; int main() { return a == static_cast<A *>(&c) && a->a == 3 ? 0 : 1; }", &.{});
    try runsAs(26,
        \\struct A { int a; constexpr A(int a) : a(a) {} constexpr virtual int id() const { return a; } };
        \\struct B : virtual A { int b = 2; constexpr B() : A(10) {} }; struct C : virtual A { int c = 3; constexpr C() : A(20) {} constexpr int id() const override { return a * 100 + c; } };
        \\struct D : B, C { int d = 4; constexpr D() : A(30) {} };
        \\constexpr int through(const B &b) { const A &a = b; return a.id(); }
        \\constexpr D d; static_assert(d.a == 30 && through(d) == 3003 && static_cast<const A &>(static_cast<const C &>(d)).a == 30);
        \\constexpr int copied() { D x = d; x.a = 1; D y(x); D *p = new D(y); const A *q = p; int r = q->id(); delete p; return r; } static_assert(copied() == 103);
        \\constexpr int whole() { D x; B &b = x; A &a = b; a.a = 7; return x.a; } static_assert(whole() == 7);
        \\int main() { const A *p = &d; return p->id() == 3003 && through(d) == 3003 ? 0 : 1; }
    , &.{});
    try refused("struct A { int a = 1; }; struct B : virtual A { constexpr B() {} }; constexpr B b; int main() { return 0; }", "virtual bases");
}

test "a vector as the condition of ?:" {
    try runs(
        \\typedef int v4 __attribute__((vector_size(16))); typedef float f4 __attribute__((vector_size(16))); typedef int e4 __attribute__((ext_vector_type(4))); typedef unsigned char b16 __attribute__((vector_size(16)));
        \\template <class M, class T> T pick(M m, T a, T b) { return m ? a : b; }
        \\int main() {
        \\  v4 a = {1, 5, 3, 8}, b = {4, 2, 6, 7}; v4 most = a > b ? a : b; if (most[0] != 4 || most[1] != 5 || most[2] != 6 || most[3] != 8) return 1;
        \\  f4 x = {1, 2, 3, 4}; f4 y = a ? x : 0.5f; v4 none = {0, 1, 0, 2}; y = pick(none, x, y + y); if (y[0] != 2 || y[1] != 2 || y[2] != 6 || y[3] != 4) return 2;
        \\  e4 m = {-1, 1, 0, -5}, p = {1, 2, 3, 4}, q = {5, 6, 7, 8}; e4 r = m ? p : q; if (r[0] != 1 || r[1] != 6 || r[2] != 7 || r[3] != 4) return 3;
        \\  v4 n = none ? 3 : 9; if (n[0] != 9 || n[1] != 3) return 4;
        \\  b16 s = {1, 0, 1}, t = s ? s + (unsigned char)4 : s; return t[0] == 5 && t[1] == 0 && t[2] == 5 && t[15] == 0 ? 0 : 5;
        \\}
    , &.{});
    try refused("typedef int v4 __attribute__((vector_size(16))); typedef int v2 __attribute__((vector_size(8))); int main() { v4 a = {}; v2 b = {}; a ? b : b; return 0; }", "number of elements");
}

test "computed goto" {
    try runs(
        \\int run(const char *s) {
        \\  static void *const code[] = {&&stop, &&add, &&twice, &&less}; int n = 0; goto *code[*s++];
        \\add: n += *s++; goto *code[*s++];
        \\twice: n *= 2; goto *code[*s++];
        \\less: --n; goto *code[*s++];
        \\stop: return n;
        \\}
        \\template <class T> T count(T n) { void *p = n > 3 ? &&large : &&small; if (!p) return 0; T k = 0; { struct own { int n; } o{1}; k += o.n; goto *p; } large: k += 10; small: return k + n; }
        \\int main() { const char s[] = {1, 5, 2, 1, 3, 3, 0}; return run(s) == 12 && count(2) == 3 && count(4L) == 15 ? 0 : 1; }
    , &.{});
    try refused("struct S { ~S() {} }; int main() { void *p = &&end; { S s; goto *p; } end: return 0; }", "computed goto");
    try refused("int main() { void *p = &&nowhere; return p != nullptr; }", "no label");
}

test "__builtin_assume and words that are shifted in constants" {
    try runs(
        \\template <class W, unsigned N> struct words { W w[N]; constexpr W &operator[](unsigned i) { return w[i]; } constexpr const W &operator[](unsigned i) const { return w[i]; } };
        \\template <bool left, class W, unsigned N> constexpr words<W, N> shift(words<W, N> array, unsigned offset) {
        \\  constexpr unsigned bits = 8 * sizeof(W); if (offset == 0) return array;
        \\  constexpr auto at = [](unsigned index) -> int { if constexpr (left) return int(N) - int(index) - 1; return int(index); };
        \\  const auto get = [&](unsigned index) -> W { const int i = at(index); if (i < 0) return 0; if (i >= int(N)) return 0; return array[static_cast<unsigned>(i)]; };
        \\  const unsigned whole = offset / bits, rest = offset % bits; __builtin_assume(whole < N); words<W, N> out = {};
        \\  for (unsigned index = 0; index < N; ++index) {
        \\    const W a = get(index + whole), b = get(index + whole + 1); W &to = out[static_cast<unsigned>(at(index))];
        \\    if (rest == 0) to = a; else if constexpr (left) to = static_cast<W>((a << rest) | (b >> (bits - rest))); else to = static_cast<W>((a >> rest) | (b << (bits - rest)));
        \\  }
        \\  return out;
        \\}
        \\template <class W> struct mask { static constexpr words<W, 3> value = shift<true>(words<W, 3>{0xffff, 0, 1}, 40); };
        \\static_assert(mask<unsigned>::value[0] == 0 && mask<unsigned>::value[1] == 0xffff00 && mask<unsigned>::value[2] == 0);
        \\static_assert(shift<false>(words<unsigned, 3>{1, 2, 0x80000000}, 33)[0] == 1);
        \\int main() { return mask<unsigned>::value[1] == 0xffff00 && shift<false>(words<unsigned, 3>{1, 2, 4}, 1)[0] == 0 ? 0 : 1; }
    , &.{});
    try refused("constexpr int f(int n) { __builtin_assume(n > 3); return n; } static_assert(f(4) == 4); static_assert(f(3) == 3); int main() { return 0; }", "__builtin_assume");
}

test "vectors as arguments and results on every processor" {
    const src =
        \\typedef char v32 __attribute__((ext_vector_type(32))); typedef unsigned char v8 __attribute__((vector_size(8))); typedef double d32 __attribute__((vector_size(32)));
        \\v32 pass(v32 a, int n, v32 b) { a[3] += n; return a + b; }
        \\v8 little(int n, v8 a, v8 b) { a[1] += n; return a + b; }
        \\template <class V, class T> V fill(T x) { V v = {}; v[0] = x; v[1] = x; return v; }
        \\d32 twice(d32 a) { return a + a; }
        \\v32 (*through)(v32, int, v32) = pass;
        \\int main() {
        \\  v32 a = fill<v32>((char)3), b = through(a, 5, pass(a, 1, a)); if (b[0] != 9 || b[1] != 9 || b[3] != 6 || b[31] != 0) return 1;
        \\  v8 c = little(2, fill<v8>((unsigned char)4), fill<v8>((unsigned char)1)); if (c[0] != 5 || c[1] != 7 || c[7] != 0) return 2;
        \\  return twice(fill<d32>(1.5))[1] == 3 ? 0 : 3;
        \\}
    ;
    try runs(src, &.{});
    try compiles(src, .s390x, .s390x, 2);
    try compiles(src, .sparc64, .sparcv9, 8);
    try compiles(src, .mips64, .n64, 4);
    try compiles(src, .powerpc64le, .elfv2, 3);
    try compiles(src, .riscv64, .lp64d, 10);
}

test "__int128 where it goes through memory" {
    const src =
        \\typedef __int128 wide;
        \\struct S { wide v; S(const wide &x) : v(x) {} virtual wide get(int k) { return v + k; } };
        \\struct T : S { T(wide x) : S(x) {} wide get(int k) override { return S::get(k) - 1; } };
        \\struct both { wide a; int b; };
        \\wide twice(wide a) { return a * 2; }
        \\wide last(long, long, long, long, long, long, long, long, long, long, long, long, wide x) { return x; }
        \\both make(wide a) { return {twice(a), 1}; }
        \\bool less(const wide &a, const wide &b) { return a < b; }
        \\template <class F> wide apply(F f, wide x) { return f(x); }
        \\int main() {
        \\  T t(twice(5)); S *s = &t; const wide &r = twice(3); wide n = last(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, s->get(2)); n += twice(n); wide (*f)(wide) = [](wide x) { return twice(x); };
        \\  twice(1); return less(twice(1), make(n).a) && r == 6 && n == 33 && (bool)apply(f, 4) && -twice(2) == -4 ? 0 : 1;
        \\}
    ;
    // Its function of the library gives its result back in the same way.
    const part = "\nunsigned __int128 part(unsigned __int128 a, unsigned __int128 b) { return a / b; }";
    try runs(src, &.{});
    try compiles(src ++ part, .s390x, .s390x, 2);
    try compiles(src ++ part, .sparc64, .sparcv9, 8);
    try compiles(src ++ part, .mips64, .n64, 4);
    try compiles(src ++ part, .powerpc64le, .elfv2, 3);
    try compiles(src ++ part, .riscv64, .lp64d, 10);
}

// What <coroutine> has, and what the tests make of it.
const coroutine =
    \\namespace std {
    \\template <class R, class... A> struct coroutine_traits { using promise_type = typename R::promise_type; };
    \\template <class P = void> struct coroutine_handle;
    \\template <> struct coroutine_handle<void> {
    \\  void *at = nullptr;
    \\  constexpr coroutine_handle() noexcept {}
    \\  static coroutine_handle from_address(void *a) noexcept { coroutine_handle h; h.at = a; return h; }
    \\  constexpr void *address() const noexcept { return at; }
    \\  explicit operator bool() const noexcept { return at != nullptr; }
    \\  bool done() const { return __builtin_coro_done(at); }
    \\  void resume() const { __builtin_coro_resume(at); }
    \\  void destroy() const { __builtin_coro_destroy(at); }
    \\};
    \\template <class P> struct coroutine_handle {
    \\  void *at = nullptr;
    \\  constexpr coroutine_handle() noexcept {}
    \\  static coroutine_handle from_address(void *a) noexcept { coroutine_handle h; h.at = a; return h; }
    \\  static coroutine_handle from_promise(P &p) { return from_address(__builtin_coro_promise(__builtin_addressof(p), alignof(P), true)); }
    \\  constexpr void *address() const noexcept { return at; }
    \\  explicit operator bool() const noexcept { return at != nullptr; }
    \\  operator coroutine_handle<>() const noexcept { return coroutine_handle<>::from_address(at); }
    \\  bool done() const { return __builtin_coro_done(at); }
    \\  void resume() const { __builtin_coro_resume(at); }
    \\  void destroy() const { __builtin_coro_destroy(at); }
    \\  P &promise() const { return *static_cast<P *>(__builtin_coro_promise(at, alignof(P), false)); }
    \\};
    \\inline coroutine_handle<> noop_coroutine() noexcept { return coroutine_handle<>::from_address(__builtin_coro_noop()); }
    \\struct suspend_always { bool await_ready() const noexcept { return false; } void await_suspend(coroutine_handle<>) const noexcept {} void await_resume() const noexcept {} };
    \\struct suspend_never { bool await_ready() const noexcept { return true; } void await_suspend(coroutine_handle<>) const noexcept {} void await_resume() const noexcept {} };
    \\}
    \\extern "C" void note(int);
    \\struct own { int n; ~own() { note(n); } };
    \\struct gen {
    \\  struct promise_type {
    \\    int value = 0;
    \\    ~promise_type() { note(90); }
    \\    gen get_return_object() { return gen(std::coroutine_handle<promise_type>::from_promise(*this)); }
    \\    std::suspend_always initial_suspend() { return {}; }
    \\    std::suspend_always final_suspend() noexcept { return {}; }
    \\    std::suspend_always yield_value(int v) { value = v; return {}; }
    \\    void return_void() {}
    \\    void unhandled_exception() { throw; }
    \\  };
    \\  std::coroutine_handle<promise_type> h;
    \\  explicit gen(std::coroutine_handle<promise_type> x) : h(x) {}
    \\  gen(const gen &) = delete;
    \\  ~gen() { h.destroy(); }
    \\  bool next() { h.resume(); return !h.done(); }
    \\  int get() { return h.promise().value; }
    \\  int sum() { int s = 0; while (next()) s = 10 * s + get(); return s; }
    \\};
    \\
;

test "coroutines: a generator, to its end and destroyed before" {
    try runs(coroutine ++
        \\gen squares(int n) { own a{1}; for (int i = 0; i < n; ++i) { own b{10 + i}; co_yield i * i; } }
        \\int main() {
        \\  { gen g = squares(3); if (g.sum() != 14) return 1; }
        \\  note(0);
        \\  { gen g = squares(3); g.next(); g.next(); if (g.get() != 1) return 2; }
        \\  note(0);
        \\  gen never = squares(5);
        \\  return 0;
        \\}
    , &.{ 10, 11, 12, 1, 90, 0, 10, 11, 1, 90, 0, 90 });
}

test "coroutines go on with each other on every processor" {
    const src = coroutine ++
        \\struct other { std::coroutine_handle<> to; bool await_ready() const noexcept { return false; } std::coroutine_handle<> await_suspend(std::coroutine_handle<>) const noexcept { return to; } void await_resume() const noexcept {} };
        \\gen last() { note(2); co_yield 5; }
        \\gen first(std::coroutine_handle<> to) { note(1); co_await other{to}; note(3); }
        \\int main() { gen b = last(); gen a = first(std::coroutine_handle<>::from_address(b.h.address())); a.next(); if (b.get() != 5) return 1; a.next(); return 0; }
    ;
    try runs(src, &.{ 1, 2, 3, 90, 90 });
    try compiles(src, .s390x, .s390x, 2);
    try compiles(src, .sparc64, .sparcv9, 8);
    try compiles(src, .mips64, .n64, 4);
    try compiles(src, .powerpc64le, .elfv2, 3);
}

test "variables that no stop separates are not in the frame of a coroutine" {
    try runs(coroutine ++
        \\gen plain(long n) { co_yield (int)__builtin_coro_size(); co_yield (int)n; }
        \\gen busy(long n) { long a = n * 2, b = a + 1, c = b + a, d = c + b, e = d + c, f = e + d, g = f + e, h = g + f; n = h + a; co_yield (int)__builtin_coro_size(); co_yield (int)n; }
        \\gen kept(long n) { long a = n * 2, b = a + 1, c = b + a, d = c + b; co_yield (int)__builtin_coro_size(); co_yield (int)(a + b + c + d); }
        \\int main() {
        \\  gen p = plain(1), b = busy(1), k = kept(1); p.next(); b.next(); k.next();
        \\  if (p.get() != b.get() || k.get() < p.get() + 32) return 1;
        \\  b.next(); k.next(); return b.get() == 57 && k.get() == 18 ? 0 : 2;
        \\}
    , &.{ 90, 90, 90 });
}

test "coroutines: lambdas, members, templates, references and jumps" {
    try runs(coroutine ++
        \\struct M { int k; gen each(int n) const { for (int i = 1; i <= n; ++i) co_yield k * i; } };
        \\template <class T> gen twice(T x) { co_yield x; if constexpr (sizeof(T) > 4) co_yield 7; co_yield x + x; }
        \\gen refs(int &r) { ++r; co_yield r; ++r; co_yield r; }
        \\gen jumps(int n) { again: if (n == 0) co_return; { own o{n}; co_yield n; --n; goto again; } }
        \\int main() {
        \\  M m{2}; if (m.each(3).sum() != 246) return 1;
        \\  if (twice(3).sum() != 36 || twice(1ll).sum() != 172) return 2;
        \\  int r = 1; if (refs(r).sum() != 23 || r != 3) return 3;
        \\  auto f = [](int n) -> gen { co_yield n; co_yield n + 1; }; if (f(4).sum() != 45) return 4;
        \\  return jumps(2).sum() == 21 ? 0 : 5;
        \\}
    , &.{ 90, 90, 90, 90, 90, 2, 1, 90 });
}

const task =
    \\struct task {
    \\  struct promise_type {
    \\    int v; std::coroutine_handle<> next;
    \\    task get_return_object() { return task(std::coroutine_handle<promise_type>::from_promise(*this)); }
    \\    std::suspend_always initial_suspend() { return {}; }
    \\    struct last { bool await_ready() noexcept { return false; } std::coroutine_handle<> await_suspend(std::coroutine_handle<promise_type> h) noexcept { return h.promise().next; } void await_resume() noexcept {} };
    \\    last final_suspend() noexcept { return {}; }
    \\    void return_value(int x) { v = x; }
    \\    void unhandled_exception() { v = -1; }
    \\  };
    \\  std::coroutine_handle<promise_type> h;
    \\  explicit task(std::coroutine_handle<promise_type> x) : h(x) {}
    \\  task(const task &) = delete;
    \\  ~task() { h.destroy(); }
    \\  bool await_ready() { return false; }
    \\  std::coroutine_handle<> await_suspend(std::coroutine_handle<> c) { h.promise().next = c; return h; }
    \\  int await_resume() { return h.promise().v; }
    \\  int run() { h.promise().next = std::noop_coroutine(); h.resume(); return h.promise().v; }
    \\};
    \\task leaf(int n) { co_return n * 2; }
    \\task sum(int n) { int s = 0; for (int i = 1; i <= n; i++) s += co_await leaf(i); co_return s + co_await leaf(100); }
    \\int main() { return sum(4).run() == 220 && leaf(4).run() == 8 ? 0 : 1; }
;

test "coroutines: tasks that wait for each other" {
    try runs(coroutine ++ task, &.{});
    try compiles(coroutine ++ task, .riscv64, .lp64d, 10);
    try compiles(coroutine ++ task, .powerpc64le, .elfv2, 3);
    try compiles(coroutine ++ task, .s390x, .s390x, 2);
}

test "coroutines: values on both sides of a stop, conditions and awaiters" {
    try runs(coroutine ++
        \\struct ask { int n; bool ready; bool stop; bool await_ready() { return ready; } bool await_suspend(std::coroutine_handle<>) { note(n); return stop; } long await_resume() { return n; } ~ask() { note(-n); } };
        \\struct deep { int n; ask operator co_await() const { return {n, false, true}; } };
        \\struct job {
        \\  struct promise_type {
        \\    long out = 0;
        \\    job get_return_object() { return {std::coroutine_handle<promise_type>::from_promise(*this)}; }
        \\    std::suspend_never initial_suspend() { return {}; }
        \\    std::suspend_always final_suspend() noexcept { return {}; }
        \\    ask await_transform(int n) { return {n, n > 5, n > 2}; }
        \\    deep await_transform(deep d) { return d; }
        \\    void return_value(long x) { out = x; }
        \\    void unhandled_exception() {}
        \\  };
        \\  std::coroutine_handle<promise_type> h;
        \\};
        \\double half(double x) { return x / 2; }
        \\job work(long a, double b) { long r = a * 3 + co_await 1 * (a > 1 && co_await 3 ? co_await 6 : 50); r += (long)(half(b) + co_await deep{4}); co_return r; }
        \\int main() {
        \\  job j = work(2, 5.0); int n = 0; while (!j.h.done()) { j.h.resume(); ++n; }
        \\  const long r = j.h.promise().out; j.h.destroy(); return n == 2 && r == 18 ? 0 : 1;
        \\}
    , &.{ 1, 3, -6, -3, -1, 4, -4 });
}

const eager =
    \\struct par { int n; par(int x) : n(x) {} par(par &&o) : n(o.n) { note(41); } ~par() { note(40); } };
    \\template <bool early> struct fire {
    \\  struct promise_type {
    \\    int seen;
    \\    promise_type(par &p, int k) : seen(p.n + k) { note(seen); }
    \\    ~promise_type() { note(91); }
    \\    fire get_return_object() { return {}; }
    \\    std::suspend_never initial_suspend() { if (early) { note(3); throw 4; } return {}; }
    \\    std::suspend_never final_suspend() noexcept { return {}; }
    \\    void return_void() {}
    \\    void unhandled_exception() { note(60); }
    \\  };
    \\};
    \\template <bool early> fire<early> run(par p, int k) { own a{2}; if (k) throw 5; note(7); co_return; }
    \\
;

test "coroutines: exceptions and copies of parameters" {
    try runs(coroutine ++ eager ++
        \\int main() { run<false>(par(20), 1); note(0); run<false>(par(20), 0); return 0; }
    , &.{ 41, 21, 2, 60, 91, 40, 40, 0, 41, 20, 7, 2, 91, 40, 40 });
    // Before it has begun an exception is the caller's.
    try runs(coroutine ++ eager ++
        \\int main() { try { run<true>(par(20), 1); } catch (int e) { note(e); } return 0; }
    , &.{ 41, 21, 3, 91, 40, 40, 4 });
    // The promise throws it again: the coroutine is at its end then.
    try runs(coroutine ++
        \\gen boom(int n) { own a{1}; co_yield n; throw 8; }
        \\int main() {
        \\  gen g = boom(5); if (!g.next()) return 1;
        \\  try { g.next(); return 2; } catch (int e) { note(e); }
        \\  return g.h.done() ? 0 : 3;
        \\}
    , &.{ 1, 8, 90 });
}

test "coroutines: where the memory comes from" {
    try runs(coroutine ++
        \\typedef decltype(sizeof 0) size;
        \\bool full; size got;
        \\struct S {
        \\  struct promise_type {
        \\    static void *operator new(size n) noexcept { got = n; return full ? nullptr : ::operator new(n); }
        \\    static void operator delete(void *p, size n) { note(n == got && n != 0); ::operator delete(p); }
        \\    static S get_return_object_on_allocation_failure() { return S{-1}; }
        \\    S get_return_object() { return S{1}; }
        \\    std::suspend_never initial_suspend() { return {}; }
        \\    std::suspend_never final_suspend() noexcept { return {}; }
        \\    void return_void() {}
        \\    void unhandled_exception() {}
        \\  };
        \\  int n;
        \\};
        \\S f(int k) { int a[20] = {k}; co_await std::suspend_never(); note(a[0] + a[19]); }
        \\int main() { if (f(5).n != 1) return 1; full = true; return f(6).n == -1 ? 0 : 2; }
    , &.{ 5, 1 });
}

test "coroutines: what is wrong is said" {
    try refused(coroutine ++ "auto f() { co_yield 1; } int main() { return 0; }", "must be written");
    try refused(coroutine ++ "gen f(gen &g) { co_yield 1; return gen(g.h); } int main() { return 0; }", "co_return");
    try refused(coroutine ++ "int main() { co_return 0; }", "'main' cannot be a coroutine");
    try refused(coroutine ++ "gen f(int n) { try { co_yield 1; } catch (...) { co_yield n; } } int main() { return 0; }", "a handler cannot wait");
    try refused(coroutine ++ "gen f(int n, ...) { co_yield n; } int main() { return 0; }", "'...'");
    try refused(coroutine ++ "constexpr gen f() { co_yield 1; } int main() { return 0; }", "constexpr");
    try refused(coroutine ++ "gen f() { co_await 1; } int main() { return 0; }", "cannot be waited for");
    try refused(coroutine ++ "gen f() { alignas(64) int a[4] = {}; co_yield a[0]; } int main() { f(); return 0; }", "alignment");
    try refused(coroutine ++ "struct S { struct promise_type { S get_return_object() { return {}; } std::suspend_never initial_suspend() { return {}; } std::suspend_never final_suspend() { return {}; } void return_void() {} void unhandled_exception() {} }; }; S f() { co_return; } int main() { return 0; }", "must be noexcept");
}

test "members defaulted after their class" {
    try runs(
        \\extern "C" void note(int);
        \\struct Part { int n; Part() : n(7) { note(1); } Part(const Part &o) : n(o.n + 1) { note(2); } Part &operator=(const Part &o) { n = o.n + 10; note(3); return *this; } ~Part() { note(4); } };
        \\struct A { Part a; A(); A(const A &); A &operator=(const A &); virtual ~A(); virtual int g() = 0; };
        \\A::A() = default;
        \\A::A(const A &) = default;
        \\A &A::operator=(const A &) = default;
        \\A::~A() = default;
        \\struct B : A { int g() override { return a.n; } };
        \\template <class T> struct Box { T t; Box(); ~Box(); };
        \\template <class T> Box<T>::Box() = default;
        \\template <class T> Box<T>::~Box() = default;
        \\struct M { int n = 5; M() = default; M(M &&); };
        \\M::M(M &&) = default;
        \\int main() {
        \\  { A *p = new B; note(p->g()); delete p; }
        \\  { B x; B y(x); note(y.g()); y = x; note(y.g()); }
        \\  { Box<Part> b; note(b.t.n); }
        \\  M m; M k(static_cast<M &&>(m)); return k.n == 5 ? 0 : 1;
        \\}
    , &.{ 1, 7, 4, 1, 2, 8, 3, 17, 4, 4, 1, 7, 4 });
    try refused("struct R { int &r; R &operator=(const R &); }; R &R::operator=(const R &) = default; int main() { return 0; }", "cannot be defaulted");
}

test "vectors in constants" {
    try runs(
        \\typedef int v4 __attribute__((vector_size(16))); typedef float f4 __attribute__((vector_size(16))); typedef short s8 __attribute__((vector_size(16)));
        \\template <class T, unsigned long N> using vec __attribute__((__ext_vector_type__(N))) = T;
        \\constexpr v4 a = {1, 2, 3, 4};
        \\static_assert(a[2] == 3 && __builtin_reduce_add(a) == 10 && __builtin_reduce_max(-a) == -1);
        \\constexpr v4 change(v4 x, int k) { x += k; x[0] = 9; ++x; v4 old = x--; return old * old + x - x; }
        \\static_assert(change(a, 1)[0] == 100 && change(a, 1)[3] == 36);
        \\static_assert((a > 2)[3] == -1 && (a > 2)[0] == 0 && (a > 2 ? a : -a)[0] == -1 && (~a & 1)[1] == 1 && (a << 2)[3] == 16);
        \\static_assert(__builtin_shufflevector(a, a * 5, 3, 5)[0] == 4 && __builtin_shufflevector(a, a * 5, 3, 5)[1] == 10);
        \\static_assert(__builtin_convertvector(a, f4)[3] == 4.0f && ((v4)f4{1, 0, 2, 0})[2] == 0x40000000);
        \\constexpr vec<int, 8> c = {1, 0, 5, 1};
        \\static_assert(__builtin_bit_cast(unsigned char, __builtin_convertvector(c, vec<bool, 8>)) == 13);
        \\constexpr vec<float, 4> all = 1.5f; static_assert(all[3] == 1.5f && (all + 1)[0] == 2.5f);
        \\struct S { char c; v4 v; constexpr S(int n) : c(1), v{n, n + 1} {} constexpr int sum() const { int s = 0; for (int i = 0; i < 4; ++i) s += v[i]; return s; } };
        \\static_assert(S(3).sum() == 7);
        \\const v4 table[2] = {a, a * 2}; const S one(5); const s8 small = {1, -2, 3, 4, 5, 6, 7, 8}; const vec<bool, 8> bits = {true, false, true};
        \\template <class V, int... I> constexpr V count() { return V{I...}; }
        \\int main() {
        \\  volatile int i = 1; if (table[i][3] != 8 || one.v[i] != 6 || small[i] != -2 || !bits[i + 1] || bits[i]) return 1;
        \\  constexpr v4 local = count<v4, 4, 5, 6, 7>(); static const v4 kept = local + a; if (kept[i] != 7 || local[i + 2] != 7) return 2;
        \\  auto f = [] { return local[2]; }; if (f() != 6) return 3;
        \\  v4 x = {1, 2}; v4 y = x++; if (y[1] != 2 || x[1] != 3 || x[3] != 1 || (--x)[0] != 1) return 4;
        \\  return 0;
        \\}
    , &.{});
    try refused("typedef int v4 __attribute__((vector_size(16))); constexpr v4 a = {1}; static_assert(a[4] == 0); int main() { return 0; }", "no element");
    try refused("typedef int v4 __attribute__((vector_size(16))); constexpr v4 a = {0x7fffffff}; constexpr v4 b = a + 1; int main() { return 0; }", "overflows");
    try refused("typedef int v4 __attribute__((vector_size(16))); constexpr int f() { v4 a; return a[1]; } static_assert(f() == 0); int main() { return 0; }", "without a value");
}

test "complex numbers in constants, and complex integers" {
    try runs(
        \\using cd = _Complex double; using ci = _Complex int;
        \\constexpr cd b = 3.0 + 4.0i, c = (1.0 + 2.0i) * b;
        \\static_assert(__real__ c == -5 && __imag__ c == 10 && c / b == 1.0 + 2.0i && c / 5 == -1.0 + 2.0i && c != b && ~b == 3.0 - 4.0i);
        \\static_assert(c - 1 == -6.0 + 10.0i && 1 - c == 6.0 - 10.0i && (double)b == 3 && b && !cd());
        \\constexpr cd turn(cd x, int n) { while (n--) { x *= 1.0i; __imag__ x += 1; } x++; return x; }
        \\static_assert(turn(1.0, 2) == -1.0 + 1.0i);
        \\constexpr ci k = {7, 1}; static_assert(__real__(k / ci{2, -1}) == 2 && __imag__(k / ci{2, -1}) == 1);
        \\cd start = c * 2; ci whole[2] = {k, {1}};
        \\int main() {
        \\  ci d = {2, -1}, q = whole[0] / d; if (__real__ q != 2 || __imag__ q != 1 || __real__ whole[1] != 1) return 1;
        \\  cd z = start; z++; if (z != -9.0 + 20.0i) return 2;
        \\  q /= 1; return __real__ q == 2 ? 0 : 3;
        \\}
    , &.{});
    try refused("constexpr _Complex double a = 1.0 / (0.0 + 0.0i); int main() { return 0; }", "division by zero");
}

test "functions that take their object as a parameter" {
    try runs(
        \\struct A { int n; int get(this const A &a, int k) { return a.n + k; } template <class S> auto &&own(this S &&s) { return s.n; } A plus(this A a) { a.n++; return a; } int operator[](this const A &a, int i) { return a.n * i; } };
        \\struct B : A { template <class S> int all(this S &&s) { return s.get(1); } };
        \\int main() { A a{4}; const A c{6}; B b{{8}}; A *p = &a; a.own() = 5; auto fib = [](this auto self, int n) -> int { return n < 2 ? n : self(n - 1) + self(n - 2); }; int k = 3; auto g = [&k](this auto &&self, int n) -> int { return n ? k + self(n - 1) : 0; };
        \\  int (*f)(const A &, int) = &A::get; static_assert(__is_same(decltype(c.own()), const int &));
        \\  return a.get(1) == 6 && p->get(2) == 7 && c.own() == 6 && a.plus().n == 6 && a.n == 5 && b.all() == 9 && fib(10) == 55 && g(4) == 12 && f(a, 1) == 6 && a[3] == 15 ? 0 : 1; }
    , &.{});
}

test "captured arrays and packs, throwing by moving, literals of C" {
    try runs(
        \\template <class T> struct Box { T v; Box(T x) : v(x) {} Box(Box &&o) : v(o.v) { o.v = 0; } Box(const Box &) = delete; }; struct P { int a, b; };
        \\template <class... T> int sum(T... t) { auto f = [...x = t + 1]() { return (x + ...); }; return f(); }
        \\int main() { int a[3] = {1, 2, 3}; auto f = [a](int i) { return a[i]; }; auto [x, y, z] = a; a[1] = 9; int got = 0; try { Box<int> b(7); throw b; } catch (Box<int> &e) { got = e.v; }
        \\  P p = (P){4, 5}; int s = 0; for (int v : a) s += v; return f(1) == 2 && y == 2 && z == 3 && x == 1 && got == 7 && sum(1, 2, 3) == 9 && p.b == 5 && s == 13 ? 0 : 1; }
    , &.{});
}

/// The way `arm_neon.h` says what its functions are.
const neon =
    \\typedef signed char int8_t; typedef unsigned char uint8_t; typedef short int16_t; typedef unsigned short uint16_t; typedef int int32_t;
    \\typedef __attribute__((neon_vector_type(8))) int8_t int8x8_t; typedef __attribute__((neon_vector_type(16))) uint8_t uint8x16_t;
    \\typedef __attribute__((neon_vector_type(8))) uint8_t uint8x8_t; typedef __attribute__((neon_vector_type(8))) int16_t int16x8_t;
    \\typedef __attribute__((neon_vector_type(4))) int32_t int32x4_t; typedef __attribute__((neon_vector_type(4))) float float32x4_t;
    \\typedef __attribute__((neon_polyvector_type(8))) uint8_t poly8x8_t; typedef __attribute__((neon_vector_type(4))) __fp16 float16x4_t;
    \\typedef struct uint8x8x2_t { uint8x8_t val[2]; } uint8x8x2_t;
    \\extern int32x4_t vaddq_s32(int32x4_t, int32x4_t) __asm__("sig:add.4s 0 1");
    \\extern int32x4_t vdupq_n_s32(int32_t) __asm__("sig:dupr.4s 0");
    \\extern int32x4_t vld1q_s32(int32_t const *) __asm__("sig:ldr.q 0 #0");
    \\extern void vst1q_s32(int32_t *, int32x4_t) __asm__("sig:str.q 1 0 #0");
    \\extern int32x4_t vshlq_n_s32(int32x4_t, int) __asm__("sig:shl.4s 0 1");
    \\extern int32_t vgetq_lane_s32(int32x4_t, int) __asm__("sig:umov.4s 0 1");
    \\extern int32_t vaddvq_s32(int32x4_t) __asm__("sig:addv.4s 0");
    \\extern int16x8_t vmull_s8(int8x8_t, int8x8_t) __asm__("sig:smull.8b 0 1");
    \\extern int8x8_t vdup_n_s8(int8_t) __asm__("sig:dupr.8b 0");
    \\extern uint8x8_t vdup_n_u8(uint8_t) __asm__("sig:dupr.8b 0");
    \\extern int16_t vgetq_lane_s16(int16x8_t, int) __asm__("sig:smov.8h 0 1");
    \\extern uint8_t vget_lane_u8(uint8x8_t, int) __asm__("sig:umov.8b 0 1");
    \\extern uint8x8x2_t vzip_u8(uint8x8_t, uint8x8_t) __asm__("sig:zip1.8b 0 1;zip2.8b 0 1;-> a b");
    \\extern poly8x8_t vreinterpret_p8_u8(uint8x8_t) __asm__("sig:-> 0");
    \\
;

test "functions that are machine instructions" {
    try runsOn(neon ++
        \\template <int N> int32x4_t shifted(int32x4_t v) { return vshlq_n_s32(v, N); }
        \\int which(uint8x8_t) { return 1; } int which(poly8x8_t) { return 2; } int which(int8x8_t) { return 3; }
        \\struct four { int32x4_t v; explicit four(int x) : v(vdupq_n_s32(x)) {} four operator+(four o) const { four r(0); r.v = vaddq_s32(v, o.v); return r; } };
        \\constexpr int two = 2;
        \\int main() {
        \\  int a[4] = {1, 2, 3, 4}, b[4];
        \\  int32x4_t s = vdupq_n_s32(0);
        \\  for (int i = 0; i < 5; i++) s = vaddq_s32(s, vld1q_s32(a));
        \\  vst1q_s32(b, shifted<two>(s));
        \\  if (b[0] != 20 || b[1] != 40 || b[2] != 60 || b[3] != 80) return 1;
        \\  if (vaddvq_s32((four(3) + four(4)).v) != 28) return 2;
        \\  if (vgetq_lane_s16(vmull_s8(vdup_n_s8(-100), vdup_n_s8(100)), 7) != -10000) return 3;
        \\  uint8x8x2_t z = vzip_u8(vdup_n_u8(200), vdup_n_u8(9)), y; y = z;
        \\  if (vget_lane_u8(y.val[0], 0) != 200 || vget_lane_u8(y.val[1], 7) != 9) return 4;
        \\  if (which(z.val[0]) != 1 || which(vreinterpret_p8_u8(z.val[0])) != 2 || which(vdup_n_s8(1)) != 3) return 5;
        \\  int32x4_t v = {1, -2, 3, 4}, w = v; w[1] = 5; v = (v + w) * w - (v & w);
        \\  if (v[0] != 1 || v[1] != 11 || v[2] != 15 || v[3] != 28) return 6;
        \\  int32x4_t m = v > w; if (m[0] != 0 || m[1] != -1 || (v != v)[2] != 0 || (v <= w)[0] != -1) return 7;
        \\  return 0;
        \\}
    , &.{}, .aarch64);
    try refused(neon ++ "int main() { return vgetq_lane_s32(vdupq_n_s32(1), 0); }", "not supported yet on this processor");
}

test "__fp16 and __bf16" {
    try runs(
        \\int which(__fp16) { return 1; } int which(float) { return 2; } int which(double) { return 3; }
        \\int main() {
        \\  __fp16 a = 1.5f, b = 2; a += b; a++;
        \\  __bf16 c, d; c = d; (void)c;
        \\  return a == 4.5f && which(a) == 1 && which(a + b) == 2 && which(-a) == 2 && sizeof(__fp16) == 2 && sizeof(c) == 2 ? 0 : 1;
        \\}
    , &.{});
    try refused("__bf16 f(__bf16 a) { return a + a; } int main() { return 0; }", "");
    try refused("typedef __attribute__((neon_vector_type(3))) int v; int main() { return 0; }", "NEON");
    // As glibc declares them.
    try runsOn(
        \\typedef __attribute__((__neon_vector_type__(4))) float __f32x4_t;
        \\typedef __SVFloat32_t __sv_f32_t; typedef __SVFloat64_t __sv_f64_t; typedef __SVBool_t __sv_bool_t; typedef __clang_svint8x2_t two;
        \\#define __vpcs __attribute__ ((__aarch64_vector_pcs__))
        \\extern "C" { __vpcs __f32x4_t _ZGVnN4v_cosf(__f32x4_t); __sv_f32_t _ZGVsMxv_cosf(__sv_f32_t, __sv_bool_t); __sv_f64_t _ZGVsMxvv_pow(__sv_f64_t, __sv_f64_t, __sv_bool_t); }
        \\template <class T, class U> constexpr bool same = false; template <class T> constexpr bool same<T, T> = true;
        \\static_assert(same<decltype(_ZGVsMxv_cosf), __SVFloat32_t(__SVFloat32_t, __SVBool_t)> && !same<__sv_f32_t, __sv_f64_t>);
        \\void f(__sv_f32_t *, two); __attribute__((aarch64_sve_pcs)) void g();
        \\int main() { __sv_f32_t *p = nullptr; int (*q)(int) __attribute__((aarch64_vector_pcs)) = nullptr; return p || q; }
    , &.{}, .aarch64);
    try refusedOn(.aarch64, "int main() { return sizeof(__SVInt8_t); }", "no size that is known");
    try refusedOn(.aarch64, "struct S { __SVBool_t x; }; int main() { return sizeof(S); }", "no size that is known");
    try refusedOn(.aarch64, "__attribute__((aarch64_vector_pcs)) int f() { return 0; } int main() { return f(); }", "needs an assembler");
}

test "arithmetic with 16-bit floats" {
    try runs(
        \\typedef unsigned short u16;
        \\static u16 bits(_Float16 x) { u16 r; __builtin_memcpy(&r, &x, 2); return r; }
        \\static _Float16 of(u16 x) { _Float16 r; __builtin_memcpy(&r, &x, 2); return r; }
        \\int main() {
        \\  volatile float one = 1, third = 3, big = 65520, tiny = 2.98023223876953125e-8f; volatile double d = 1.0004882812500003;
        \\  _Float16 a = one, b = third;
        \\  if (bits(a) != 0x3c00 || bits(a / b) != 0x3555 || bits(-a) != 0xbc00) return 1;
        \\  // Halfway goes to the even one; the double lies above the middle and rounds up only once.
        \\  if (bits((_Float16)d) != 0x3c01 || bits((_Float16)(float)1.00048828125f) != 0x3c00) return 2;
        \\  if (bits((_Float16)big) != 0x7c00 || bits((_Float16)tiny) != 0 || bits((_Float16)(tiny * 1.5f)) != 1) return 3;
        \\  for (int i = 0; i < 0x7c00; i++) { float f = of(i); if (bits((_Float16)f) != i || bits((_Float16)(double)-f) != (i | 0x8000)) return 4; }
        \\  a += b; a++; if ((int)a != 5 || !(a > b) || (a == b)) return 5;
        \\  return (float)of(0x0001) == 5.9604644775390625e-8f ? 0 : 6;
        \\}
    , &.{});
}

/// As libc++ has it: in an inline namespace, and with the struct private.
const own_location =
    \\namespace std { inline namespace __1 { class source_location {
    \\  struct __impl { const char *_M_file_name; const char *_M_function_name; unsigned _M_line; unsigned _M_column; };
    \\  const __impl *p = nullptr; using given = decltype(__builtin_source_location());
    \\public:
    \\  static consteval source_location current(given x = __builtin_source_location()) noexcept { source_location l; l.p = static_cast<const __impl *>(x); return l; }
    \\  constexpr source_location() noexcept = default;
    \\  constexpr unsigned line() const noexcept { return p ? p->_M_line : 0; } constexpr unsigned column() const noexcept { return p ? p->_M_column : 0; }
    \\  constexpr const char *file_name() const noexcept { return p ? p->_M_file_name : ""; } constexpr const char *function_name() const noexcept { return p ? p->_M_function_name : ""; }
    \\  constexpr const void *object() const { return p; }
    \\}; } }
    \\using location = std::source_location;
    \\constexpr bool same(const char *a, const char *b) { while (*a && *a == *b) ++a, ++b; return *a == *b; }
    \\
;

test "std::source_location" {
    try runs(own_location ++
        \\#if !__has_builtin(__builtin_source_location)
        \\#error it is missing
        \\#endif
        \\#line 100 "own.cc"
        \\static_assert(location().line() == 0);
        \\constexpr location outside = location::current();
        \\static_assert(outside.line() == 101 && same(outside.file_name(), "own.cc") && same(outside.function_name(), "") && outside.column() != 0);
        \\constexpr location log(int, location l = location::current()) { return l; }
        \\constexpr location through(int x, location l = log(1)) { return l; }
        \\constexpr bool inside(int) { return log(1).line() == 105 && same(log(2).function_name(), "bool inside(int)") && same(through(1).function_name(), "bool inside(int)"); }
        \\static_assert(inside(1) && through(1).line() == 106);
        \\constexpr bool columns(unsigned c = __builtin_COLUMN(), location l = location::current()) { return c == l.column(); }
        \\static_assert(columns() &&    columns());
        \\template <class T> const char *made(T) { constexpr location l = location::current(); return l.line() == 109 ? l.function_name() : ""; }
        \\struct S { virtual const char *f() const { return location::current().function_name(); } static const char *g() { return location::current().function_name(); } };
        \\location again() { return location::current(); }
        \\int main() {
        \\  if (outside.line() != 101 || !same(outside.file_name(), "own.cc")) return 1;
        \\  location a = log(1), b = log(2);
        \\  if (a.line() != 114 || !same(a.function_name(), "int main()") || a.column() == b.column()) return 2;
        \\  if (through(1).line() != 116 || !same(through(1).function_name(), "int main()")) return 3;
        \\  const char *i = made(1), *d = made(1.5);
        \\  if (!same(i, "const char *made(T) [T = int]") || !same(d, "const char *made(T) [T = double]")) return 4;
        \\  if (!same(S().f(), "const char *S::f() const") || !same(S::g(), "static const char *S::g()")) return 5;
        \\  auto l = [] { return location::current().line(); };
        \\  if (l() != 120 || again().object() != again().object() || again().object() == a.object()) return 6;
        \\  return columns() ? 0 : 7;
        \\}
    , &.{});
}

test "std::source_location in the initializers of members" {
    try runs(own_location ++
        \\#line 200
        \\struct A { int n; location l = location::current(); unsigned line = __builtin_LINE(); };
        \\struct B { location l = location::current();
        \\  B() {}
        \\  B(int) {}
        \\};
        \\constexpr unsigned f(A a = A{1}) { return a.l.line() == a.line ? a.line : 0; }
        \\constexpr A c{1}; static_assert(c.l.line() == 206 && c.line == 206);
        \\static_assert(f() == 207);
        \\int main() {
        \\  A a{1};
        \\  A b{2}; A m[2] = {{1},
        \\    {2}};
        \\  if (a.l.line() != 209 || a.line != 209 || b.l.line() != 210 || !same(b.l.function_name(), "int main()")) return 1;
        \\  if (m[0].line != 210 || m[1].line != 211 || m[1].l.line() != 211) return 2;
        \\  if (B().l.line() != 202 || B(1).l.line() != 203 || !same(B(1).l.function_name(), "B::B(int)")) return 3;
        \\  static A s{3};
        \\  if (s.line != 215 || !same(s.l.function_name(), "int main()")) return 4;
        \\  if (f() != 217) return 5;
        \\  return f() == 218 ? 0 : 6;
        \\}
    , &.{});
}

test "std::source_location that is not there" {
    try refused("int main() { return __builtin_source_location() != nullptr; }", "include <source_location>");
    try refused("namespace std { class source_location; } auto p = __builtin_source_location(); int main() { return 0; }", "include <source_location>");
    try refused("namespace std { struct source_location { struct __impl { int line; }; }; } auto p = __builtin_source_location(); int main() { return 0; }", "other members");
    try refused(own_location ++ "template <auto> struct N {}; N<__builtin_source_location()> n; int main() { return 0; }", "template argument");
}

test "traits by which a library chooses faster code" {
    try runs(
        \\#if !__has_builtin(__is_trivially_equality_comparable) || !__has_builtin(__builtin_lt_synthesizes_from_spaceship) || !__has_builtin(__builtin_is_virtual_base_of) || !__has_builtin(__builtin_is_implicit_lifetime)
        \\#error one is missing
        \\#endif
        \\namespace std { struct strong_ordering { signed char v; static const strong_ordering less, equal, greater, equivalent;
        \\  friend constexpr bool operator==(strong_ordering, strong_ordering) = default;
        \\  friend constexpr bool operator==(strong_ordering a, int) { return a.v == 0; } friend constexpr bool operator<(strong_ordering a, int) { return a.v < 0; }
        \\  friend constexpr bool operator<(int, strong_ordering a) { return a.v > 0; } };
        \\  inline constexpr strong_ordering strong_ordering::less{-1}, strong_ordering::equal{0}, strong_ordering::greater{1}, strong_ordering::equivalent{0}; }
        \\enum E { e }; template <class T> constexpr bool bytes = __is_trivially_equality_comparable(T);
        \\static_assert(bytes<int> && bytes<char> && bytes<void *> && bytes<const long> && !bytes<float> && !bytes<E> && !bytes<int &> && !bytes<int[2]> && !bytes<void>);
        \\struct A { int a, b; bool operator==(const A &) const = default; }; struct B { int a, b; bool operator==(const B &x) const { return a == x.a; } }; struct C { int a, b; };
        \\struct D { char a; int b; bool operator==(const D &) const = default; }; struct F { float a; bool operator==(const F &) const = default; };
        \\struct G { A a; int c[2]; friend bool operator==(const G &, const G &) = default; }; struct H { B a; bool operator==(const H &) const = default; };
        \\struct I : A { int c; bool operator==(const I &) const = default; }; struct J { E a; bool operator==(const J &) const = default; };
        \\struct K { int a; auto operator<=>(const K &) const = default; };
        \\static_assert(bytes<A> && !bytes<B> && !bytes<C> && !bytes<D> && !bytes<F> && bytes<G> && !bytes<H> && bytes<I> && !bytes<J> && bytes<K>);
        \\struct L { int a; bool operator<(const L &) const; std::strong_ordering operator<=>(const L &) const; };
        \\template <class T, class U = T> constexpr bool ordered = __builtin_lt_synthesizes_from_spaceship(const T &, const U &);
        \\static_assert(ordered<K> && !ordered<L> && !ordered<A> && !ordered<int> && !ordered<K, int>);
        \\struct V {}; struct W : virtual V {}; struct X : W {}; struct Y : V {};
        \\static_assert(__builtin_is_virtual_base_of(V, W) && __builtin_is_virtual_base_of(V, X) && !__builtin_is_virtual_base_of(W, X) && !__builtin_is_virtual_base_of(V, Y) && !__builtin_is_virtual_base_of(V, V) && !__builtin_is_virtual_base_of(int, V));
        \\struct M { ~M(); int a; }; struct N { N(int); ~N() = default; }; struct O { O(); O(const O &); };
        \\template <class T> constexpr bool implicit = __builtin_is_implicit_lifetime(T);
        \\static_assert(implicit<int> && implicit<M[2]> && implicit<A> && !implicit<M> && implicit<N> && !implicit<O> && !implicit<void> && !implicit<int &> && !implicit<int()>);
        \\int main() { return 0; }
    , &.{});
}

test "__builtin_clear_padding" {
    try runs(
        \\typedef unsigned char u8;
        \\struct A { char a; int b; short c; }; struct B { unsigned a : 3; unsigned : 7; unsigned b : 9; char c; }; struct C { A a[2]; char d; }; union U { char a; short b[3]; int c; };
        \\template <class T> int count(T &x) { const u8 *p = (const u8 *)&x; int n = 0; for (unsigned i = 0; i < sizeof(T); i++) for (int k = 0; k < 8; k++) n += p[i] >> k & 1; return n; }
        \\template <class T> int left() { T x; __builtin_memset(&x, 255, sizeof x); __builtin_clear_padding(&x); return count(x); }
        \\constexpr int fixed() { A a{1, 2, 3}; __builtin_clear_padding(&a); return a.b; } static_assert(fixed() == 2);
        \\int main() {
        \\  if (left<int>() != 32 || left<A>() != 8 + 32 + 16 || left<B>() != 3 + 9 + 8) return 1;
        \\  if (left<C>() != 2 * 56 + 8 || left<U>() != 48 || left<A[3]>() != 3 * 56) return 2;
        \\  A a; __builtin_memset(&a, 255, sizeof a); a.a = 5; a.b = 0x01020304; a.c = 7; __builtin_clear_padding(&a);
        \\  if (a.a != 5 || a.b != 0x01020304 || a.c != 7 || ((u8 *)&a)[1] || ((u8 *)&a)[3] || ((u8 *)&a)[11]) return 3;
        \\  B b; __builtin_memset(&b, 255, sizeof b); b.a = 5; b.b = 300; b.c = 9; __builtin_clear_padding(&b);
        \\  return b.a == 5 && b.b == 300 && b.c == 9 ? 0 : 4;
        \\}
    , &.{});
    try refused("const int x = 1; int main() { __builtin_clear_padding(&x); return 0; }", "const");
    try refused("struct S { S(const S &); char a; int b; }; void f(S *p) { __builtin_clear_padding(p); } int main() { return 0; }", "copied as bytes");
}

test "__builtin_is_within_lifetime" {
    try runs(
        \\template <class T> consteval bool lives(const T *p) { return __builtin_is_within_lifetime(p); }
        \\union U { char a; int b; }; struct S { int x; U u; }; constexpr int one = 1; constexpr S s{1, {2}};
        \\consteval int f() {
        \\  U u{.a = 1}; int n = lives(&u.a) && !lives(&u.b) && lives(&u); u.b = 3; n += lives(&u.b) && !lives(&u.a);
        \\  int *p; { int k = 1; p = &k; n += lives(p); } n += !lives(p);
        \\  int *q = new int(4); n += lives(q); delete q; return n + !lives(q);
        \\}
        \\static_assert(f() == 6 && lives(&one) && lives(&s.x) && lives(&s.u) && lives(&s.u.a) && !lives(&s.u.b));
        \\int main() { return 0; }
    , &.{});
    try refused("static_assert(__builtin_is_within_lifetime((int *)nullptr)); int main() { return 0; }", "null pointer");
}

test "switches with many cases" {
    const pick =
        \\int dense(int x) { switch (x) { case -2: return 1; case -1: return 20; case 0: return 3; case 1: case 2: return 40; case 3 ... 6: return 5; case 9: return 60; case 12: return 7; } return 0; }
        \\int wide(long long x) { switch (x) { case 1LL << 40: return 1; case (1LL << 40) + 1: return 2; case (1LL << 40) + 2: return 3; case (1LL << 40) + 4: return 4; case (1LL << 40) + 5: return 5; case (1LL << 40) + 7: return 6; default: return 9; } }
        \\int small(unsigned char c) { switch (c) { case 0: return 1; case 1: return 2; case 2: return 3; case 254: return 4; case 255: return 5; case 253: return 6; default: return 7; } }
        \\bool space(char c) { switch (c) { case ' ': case '\t': case '\n': case '\r': case '\v': return true; } return false; }
        \\int falls(unsigned x) { int n = 0; switch (x) { case 0: n++; case 1: n++; case 2: n++; break; default: n = 50; case 7: n += 5; case 5: n += 7; } return n; }
        \\int mixed(int x) { switch (x) { case 0x7fffffff: return 1; case -0x7fffffff - 1: return 2; case 5: return 3; case 6: return 4; case 7: return 5; case 8: return 6; case 100000: return 7; } return 8; }
        \\extern "C" void note(int);
        \\int main() {
        \\  int n = 0; for (int i = -5; i < 15; ++i) n = n * 3 + dense(i); note(n);
        \\  n = 0; for (long long i = -1; i < 9; ++i) n = n * 3 + wide((1LL << 40) + i) + wide(i); note(n);
        \\  n = 0; for (int i = 250; i < 260; ++i) n = n * 3 + small(i); note(n);
        \\  n = 0; for (int i = -128; i < 128; ++i) n += space(i) * i; note(n);
        \\  n = 0; for (int i = 0; i < 9; ++i) n = n * 3 + falls(i); note(n); note(falls(-1));
        \\  note(mixed(0x7fffffff) * 1000 + mixed(-0x7fffffff - 1) * 100 + mixed(7) * 10 + mixed(9)); note(mixed(100000) * 10 + mixed(8));
        \\  return 0;
        \\}
    ;
    try runs(pick, &.{ 430731171, 458739, 204829, 75, 45719, 62, 1258, 76 });
}
