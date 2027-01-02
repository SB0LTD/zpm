//! @zpm/cxx: programs that are compiled and run, as in run_test.sig: what Clang takes besides the
//! standard, and corners of the language that the libraries do not need.

const run_test = @import("run_test.sig");
const runs = run_test.runs;
const refused = run_test.refused;
const runsAs = run_test.runsAs;
const compiles = run_test.compiles;

test "operators of enumerations that only have one of a pair" {
    try runs(
        \\enum class E { a, b }; enum F { c, d };
        \\int asked = 0;
        \\bool operator==(E x, E y) { ++asked; return (int)x % 1 == (int)y % 1; }
        \\bool operator==(F x, int y) { ++asked; return (int)x == y + 1; }
        \\int main() {
        \\  if (E::a != E::b || asked != 1) return 1;
        \\  if (!(d == 0) || !(0 == d) || asked != 3) return 2;
        \\  return d != 0 || 0 != d || asked != 5 ? 3 : 0;
        \\}
    , &.{});
}

test "an overloaded = has its right side first" {
    try runs(
        \\extern "C" void note(int);
        \\struct S { int n; S &operator=(int k) { n = k; return *this; } S &operator+=(const S &o) { n += o.n; return *this; } };
        \\struct T { int n; };
        \\struct U { int n; }; U &operator-=(U &a, int k) { a.n -= k; return a; }
        \\S s[2]; T t[2]; U u;
        \\S &left(int k) { note(k); return s[0]; } int right(int k) { note(k); return k; }
        \\T &plain(int k) { note(k); return t[k & 1]; } U &other(int k) { note(k); return u; }
        \\int main() {
        \\  left(2) = right(1);
        \\  left(4) += (note(3), s[0]);
        \\  t[1].n = 7; plain(6) = plain(5);
        \\  other(8) -= right(7);
        \\  int i = 0; S a[2] = {{5}, {6}}; a[i] = i++;
        \\  return s[0].n == 2 && t[0].n == 7 && u.n == -7 && a[1].n == 0 && a[0].n == 5 ? 0 : 1;
        \\}
    , &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
}

test "elements of vectors by their names" {
    try runs(
        \\typedef float f4 __attribute__((ext_vector_type(4)));
        \\typedef int i2 __attribute__((ext_vector_type(2)));
        \\int calls = 0;
        \\f4 made() { ++calls; return f4{1, 2, 3, 4}; }
        \\int main() {
        \\  f4 v = {1, 2, 3, 4}; f4 *p = &v;
        \\  v.x = 9; p->w += 1; v.s1 = 7;
        \\  if (v[0] != 9 || v[3] != 5 || v.y != 7 || v.b != 3) return 1;
        \\  auto r = v.wzyx; auto lo = v.lo; auto odd = p->odd;
        \\  if (r.x != 5 || r.y != 3 || r.z != 7 || r.w != 9 || lo.x != 9 || lo.y != 7 || odd.x != 7 || odd.y != 5) return 2;
        \\  if (made().xy.y != 2 || made().z != 3 || calls != 2 || sizeof(v.xy) != 8) return 3;
        \\  i2 n = {3, 4}; int &e = n.y; e = 8;
        \\  if (n.x + n.s1 != 11) return 4;
        \\  v = f4{1, 2, 3, 4};
        \\  v.xy = v.yx; if (v.x != 2 || v.y != 1 || v.z != 3) return 5;
        \\  (++calls, p)->wz += v.xy; if (v.w != 6 || v.z != 4 || calls != 3) return 6;
        \\  auto s = (v.hi = v.lo); if (v.z != 2 || v.w != 1 || s.x != 2 || s.y != 1) return 7;
        \\  v.odd = f4{9, 9, 9, 9}.lo; return v.y == 9 && v.w == 9 && v.x == 2 ? 0 : 8;
        \\}
    , &.{});
    try refused("typedef int i2 __attribute__((ext_vector_type(2))); int main() { i2 a = {1, 2}; a.xx = a; return 0; }", "named twice");
    try refused("typedef int i2 __attribute__((ext_vector_type(2))); int main() { const i2 a = {1, 2}; a.xy = a; return 0; }", "const");
    try refused("typedef int i2 __attribute__((ext_vector_type(2))); int main() { i2 a = {1, 2}; return a.z; }", "no element 'z'");
    try refused("typedef int i2 __attribute__((vector_size(8))); int main() { i2 a = {1, 2}; return a.x; }", "no members");
}

test "functions for the elements of vectors" {
    try runs(
        \\typedef float f4 __attribute__((ext_vector_type(4)));
        \\typedef int i4 __attribute__((ext_vector_type(4)));
        \\int main() {
        \\  f4 a = {1, -2, 3, __builtin_nanf("")}, b = {4, -5, 2, 6};
        \\  f4 m = __builtin_elementwise_max(a, b), n = __builtin_elementwise_min(a, b);
        \\  if (m.x != 4 || m.y != -2 || m.z != 3 || m.w != 6 || n.x != 1 || n.y != -5 || n.w != 6) return 1;
        \\  if (__builtin_reduce_max(b) != 6 || __builtin_reduce_min(b) != -5 || __builtin_reduce_max(a) != 3) return 2;
        \\  i4 c = {3, -4, 0, 7}; i4 d = __builtin_elementwise_abs(c); i4 q = __builtin_elementwise_popcount(c);
        \\  if (d.y != 4 || d.w != 7 || q.x != 2 || q.y != 30) return 3;
        \\  if (__builtin_elementwise_max(2, 5) != 5 || __builtin_ordered_reduce_fadd(b, 1.0f) != 8) return 4;
        \\  return 0;
        \\}
    , &.{});
    try refused("typedef float f4 __attribute__((ext_vector_type(4))); int main() { f4 a = {1}; return __builtin_reduce_xor(a) != 0; }", "integers");
}

test "vector_size of what a template is given" {
    try runs(
        \\template <class T, int N> struct pack { typedef T type __attribute__((vector_size(N * sizeof(T)))); type v; };
        \\template <class T> using wide __attribute__((vector_size(16))) = T;
        \\template <class T> T first(T x __attribute__((vector_size(16)))) { return x[0]; }
        \\template <class T, int N> int count(typename pack<T, N>::type x) { return sizeof x / sizeof(T); }
        \\int main() {
        \\  pack<int, 4> p = {{1, 2, 3, 4}}; wide<double> d = {1, 2}; wide<float> f = {5, 6, 7, 8};
        \\  return p.v[3] == 4 && d[1] == 2 && first<float>(f) == 5 && count<int, 4>(p.v) == 4 ? 0 : 1;
        \\}
    , &.{});
}

test "arrays in the middle of an expression" {
    try runs(
        \\int sum(const int *p, int n) { int s = 0; for (int i = 0; i != n; ++i) s += p[i]; return s; }
        \\const char *const *names = (const char *const[]){"ab", "cd"};
        \\int *table = (int[3]){4, 5};
        \\int total(const char *s) { int n = 0; while (*s) n += *s++; return n; }
        \\using three = int[3];
        \\int main() {
        \\  if (sum((int[]){1, 2, 3}, 3) != 6 || sum(three{4, 5}, 3) != 9 || (int[]){7, 8}[1] != 8) return 1;
        \\  if (sizeof((int[]){1, 2, 3}) != 12 || names[1][0] != 'c' || table[1] != 5 || table[2] != 0) return 2;
        \\  table[2] = 6;
        \\  return total((char[]){"abc"}) == 'a' + 'b' + 'c' && table[2] == 6 ? 0 : 3;
        \\}
    , &.{});
}

test "functions whose object is a parameter" {
    try runsAs(23,
        \\struct A {
        \\  int n;
        \\  operator int(this const A &a) { return a.n; }
        \\  A &operator=(this A &a, const A &b) { a.n = b.n + 1; return a; }
        \\  A &operator=(this A &a, int k) { a.n = k; return a; }
        \\};
        \\int main() { A a{1}, b{5}; a = b; int n = a; b = 9; return n == 6 && b + 1 == 10 ? 0 : 1; }
    , &.{});
}

test "several numbers in brackets" {
    try runsAs(23,
        \\struct M { int a[2][3]; int &operator[](int i, int j) { return a[i][j]; } int operator[]() { return 42; } int operator[](int i) { return a[i][0]; } };
        \\template <class... I> int at(M &m, I... i) { return m[i...]; }
        \\int main() { M m = {{{1, 2, 3}, {4, 5, 6}}}; m[1, 2] += 10; int p[2] = {3, 4};
        \\  return m[1, 2] == 16 && m[] == 42 && m[1] == 4 && at(m, 0, 1) == 2 && at(m) == 42 && p[1] == 4 ? 0 : 1; }
    , &.{});
}

test "the type of a name in a lambda that copies it" {
    try runs(
        \\template <class A, class B> constexpr bool same = false; template <class A> constexpr bool same<A, A> = true;
        \\int main() {
        \\  int x = 1, y = 2;
        \\  auto f = [x, &y] { static_assert(same<decltype((x)), const int &> && same<decltype(x), int> && same<decltype((y)), int &>); return x + y; };
        \\  auto g = [=]() mutable { static_assert(same<decltype((x)), int &>); return x; };
        \\  auto h = [=] { static_assert(same<decltype((x)), const int &>); return x; };
        \\  return f() + g() + h() - 5;
        \\}
    , &.{});
}

test "names of functions" {
    try runs(
        \\constexpr bool same(const char *a, const char *b) { while (*a && *a == *b) ++a, ++b; return *a == *b; }
        \\namespace ns { enum class Color { red, green = 5 }; enum Plain { one = 1 }; inline namespace v1 { template <class T, class... A> struct box { static const char *who(T *, A...) { return __PRETTY_FUNCTION__; } }; } }
        \\template <class T> const char *type() { return __PRETTY_FUNCTION__; }
        \\template <auto V> constexpr const char *value() { return __PRETTY_FUNCTION__; }
        \\template <class T, int N> T *first(T (&a)[N], const char *&out) { out = __PRETTY_FUNCTION__; return a; }
        \\struct S { const char *a, *b; S() : a(__func__), b(__PRETTY_FUNCTION__) {} const char *get(int, ...) const { return __PRETTY_FUNCTION__; } virtual const char *v() { return __PRETTY_FUNCTION__; } bool operator<(const S &) { return same(__func__, "operator<"); } };
        \\int main() {
        \\  if (!same(type<int>(), "const char *type() [T = int]") || !same(type<const char *const &>(), "const char *type() [T = const char *const &]")) return 1;
        \\  if (!same(type<void (*)(int, S)>(), "const char *type() [T = void (*)(int, S)]") || !same(type<int[3]>(), "const char *type() [T = int[3]]")) return 2;
        \\  if (!same(value<ns::Color::green>(), "const char *value() [V = ns::Color::green]") || !same(value<(ns::Color)3>(), "const char *value() [V = (ns::Color)3]")) return 3;
        \\  if (!same(value<ns::one>(), "const char *value() [V = ns::one]") || !same(value<-4>(), "const char *value() [V = -4]") || !same(value<'x'>(), "const char *value() [V = 'x']")) return 4;
        \\  int a[2]; const char *p; first(a, p);
        \\  if (!same(p, "T *first(T (&)[N], const char *&) [T = int, N = 2]")) return 5;
        \\  if (!same(ns::box<int, char, bool>::who(0, 'a', true), "static const char *ns::box<int, char, bool>::who(int *, char, bool) [T = int, A = <char, bool>]")) return 6;
        \\  S s; if (!same(s.a, "S") || !same(s.b, "S::S()") || !same(s.get(1), "const char *S::get(int, ...) const") || !same(s.v(), "virtual const char *S::v()") || !(s < s)) return 7;
        \\  return same(__PRETTY_FUNCTION__, "int main()") ? 0 : 8;
        \\}
    , &.{});
}

test "an error in a template names the instances" {
    const src = "template <class T> int inner(T x) { return x.nothing; }\ntemplate <class T> struct A { int go(T t) { return inner(t); } };\nint main() { A<int> a; return a.go(1); }";
    try refused(src, "'inner<int>'");
    try refused(src, "'A<int>::go'");
}

test "conversion templates in their order" {
    try runs(
        \\struct any { template <class T> operator T *() const { return nullptr; } template <class T> operator T() const { return T(7); } };
        \\struct ref { mutable int n = 3; template <class T> operator T &() const { return n; } template <class T> operator const T *() const { return nullptr; } template <class T> operator T *() const { return (T *)&n; } };
        \\int main() { any a; int *p = a; int n = a; ref r; const int *q = r; return p == nullptr && n == 7 && q == nullptr ? 0 : 1; }
    , &.{});
}

test "numbers of 16 bits" {
    try runs(
        \\typedef _Float16 H; union bits { H h; unsigned short n; };
        \\H from(unsigned n) { bits b; b.n = n; return b.h; } unsigned of(H h) { bits b; b.h = h; return b.n; }
        \\template <class T> unsigned as(T x) { return of((H)x); }
        \\int main() {
        \\  volatile float vf = 1.5f; H a = (H)vf, b = (H)0.25f; b += a; if (of(b) != 0x3f00 || (float)b != 1.75f || !(a < b) || a == b) return 1;
        \\  for (unsigned n = 0; n != 0x7c01; ++n) if (as((float)from(n)) != n || as((double)from(n | 0x8000)) != (n | 0x8000)) return 2;
        \\  volatile double d[] = {65519.99, 65520, 1e300, 0x1p-25, 0x1.8p-25, 0x1p-24, 0x1.002p0, 0x1.006p0, 0x1.0020000001p0, -0x1.ffep-15, 1e-300};
        \\  const unsigned r[] = {0x7bff, 0x7c00, 0x7c00, 0, 1, 1, 0x3c00, 0x3c02, 0x3c01, 0x8400, 0};
        \\  for (int i = 0; i != 11; ++i) if (as(d[i]) != r[i]) return 3 + i;
        \\  volatile double z = 0; if (((as(z / z) & 0x7fff) <= 0x7c00) || from(0x7e00) == from(0x7e00)) return 14;
        \\  volatile long long big = 1ll << 40; H c = (H)-7; ++c; return as(big) == 0x7c00 && (int)c == -6 && (unsigned)(H)3 == 3 && a * b / b - a == 0 && !(H)0 ? 0 : 15;
        \\}
    , &.{});
}

test "a long double that becomes a number of 16 bits" {
    // The machine of these tests has no numbers of 128 bits.
    try compiles("_Float16 f(long double x) { return (_Float16)x; } int main() { return 0; }", .riscv64, .lp64d, 10);
}

test "asm that is not possible" {
    try refused("int main() { int z; __asm__(\"testl %1, %1\" : \"=@ccq\"(z) : \"r\"(1)); return z; }", "no condition");
    try refused("int main() { float z; __asm__(\"testl %1, %1\" : \"=@ccz\"(z) : \"r\"(1)); return z != 0; }", "into an integer");
}

test "asm on the other processors: registers by name, two of them for a value, addresses" {
    const main = " int main() { return 0; }";
    // Those the code generator uses itself, and that of the thread.
    try compiles(
        \\long call(long n, long a) { register long r0 asm("r0") = n; register long r3 asm("r3") = a; asm volatile("sc" : "+r"(r0), "+r"(r3) : : "memory", "cr0", "r4", "12", "ctr", "xer"); return r3; }
        \\unsigned long self() { register unsigned long tp asm("r13"); asm("" : "=r"(tp)); return tp; }
        \\__int128 both(__int128 a) { asm("mr %0, %L0" : "+r"(a)); return a; }
        \\typedef int v __attribute__((vector_size(16)));
        \\void add(v *r, v *a, v *b) { asm("vadduwm %0, %1, %2" : "=v"(*r) : "v"(*a), "v"(*b) : "v3"); asm("xxlor %x0, %x0, %x0" : "+wa"(*r)); }
    ++ main, .powerpc64le, .elfv2, 3);
    try compiles(
        \\long call(long n, long a) { register long r1 asm("r1") = n; register long r2 asm("r2") = a; asm volatile("svc 0" : "+r"(r2) : "r"(r1) : "memory", "cc", "a1", "14"); return r2; }
        \\long double near(long double x) { asm("fixbra %0, 0, %1, 4" : "=f"(x) : "f"(x)); return x; }
        \\unsigned __int128 product(unsigned long a, unsigned long b) { unsigned __int128 r; asm("lgr %N0, %1; mlgr %0, %2" : "=&d"(r) : "d"(a), "d"(b)); return r; }
    ++ main, .s390x, .s390x, 2);
    try compiles(
        \\long call(long n, long a) { register long a7 asm("a7") = n; register long a0 asm("a0") = a; asm volatile("ecall" : "=r"(a0) : "r"(a7), "0"(a0) : "v0", "v31", "vl", "vtype", "vxsat", "vxrm", "memory"); return a0; }
        \\unsigned long self() { register unsigned long tp asm("tp"); asm("" : "=r"(tp)); return tp; }
        \\__int128 both(__int128 a) { asm("mv %0, %N0" : "+R"(a)); return a; }
    ++ main, .riscv64, .lp64d, 10);
    try compiles(
        \\long call(long n, long a) { register long r7 asm("$7"); register long r2 asm("$2") = n; register long r4 asm("$4") = a; asm volatile("syscall" : "=&r"(r2), "=r"(r7) : "ir"(n), "0"(r2), "r"(r4) : "$1", "$3", "$24", "$25", "hi", "lo", "ra", "memory"); return r7 ? -r2 : r2; }
        \\long three(long a) { long x, y, z; asm("move %0, %3; move %1, %3; move %2, %3" : "=&r"(x), "=&r"(y), "=r"(z) : "r"(a)); return x + y + z; }
    ++ main, .mips64, .n64, 4);
    try compiles(
        \\long call(long n, long a) { register long g1 asm("g1") = n; register long o0 asm("o0") = a; asm volatile("ta 0x6d" : "+r"(o0) : "r"(g1) : "memory", "cc"); return o0; }
        \\unsigned long self() { register unsigned long tp asm("g7"); asm("" : "=r"(tp)); return tp; }
    ++ main, .sparc64, .sparcv9, 8);
}

test "atomic arithmetic on 16 bytes" {
    try runs(
        \\typedef __int128 T; T n = 5;
        \\int main() {
        \\  const T high = (T)1 << 100;
        \\  if (__atomic_fetch_add(&n, high, 5) != 5 || n != high + 5 || __atomic_sub_fetch(&n, high + 6, 0) != -1) return 1;
        \\  if (__atomic_fetch_and(&n, high | 3, 5) != -1 || __atomic_or_fetch(&n, 4, 5) != (high | 7) || __sync_fetch_and_xor(&n, high) != (high | 7) || n != 7) return 2;
        \\  if (__atomic_nand_fetch(&n, 5, 5) != ~(T)5 || __atomic_fetch_max(&n, high, 5) != ~(T)5 || n != high || __atomic_min_fetch(&n, -high, 5) != -high) return 3;
        \\  return 0;
        \\}
    , &.{});
}

test "auto parameters of members outside of their class template" {
    try runs(
        \\template <class T> struct A { T n; int add(auto x); template <class U> int both(U u, auto x) const; };
        \\template <class T> int A<T>::add(auto x) { n += x; return sizeof x; }
        \\template <class T> template <class U> int A<T>::both(U u, auto x) const { return n + u * x; }
        \\int main() { A<int> a{1}; int k = a.add('\2') + a.add(4); return k == 5 && a.n == 7 && a.both(2, 3L) == 13 ? 0 : 1; }
    , &.{});
}

test "constant variables for parameters that are references" {
    try runs(
        \\constexpr int n = 4; static const int m = 4; int v = 1; template <const int &R> struct by { static const int *at() { return &R; } };
        \\template <class A, class B> constexpr bool same = false; template <class A> constexpr bool same<A, A> = true; template <int N> struct is {};
        \\template <auto &R> const int *any() { return &R; } template <int N, class T> int plain(is<N>, T) { return N; }
        \\int main() { return by<n>::at() == &n && by<m>::at() == &m && by<v>::at() == &v && !same<by<n>, by<m>> && same<is<n>, is<m>> && same<is<n>, is<4>> && any<n>() == &n && plain<n>(is<4>(), 1) == 4 ? 0 : 1; }
    , &.{});
}

test "traits look at access" {
    try runs(
        \\class A { A(const A &); A &operator=(const A &); ~A(); public: A(); operator int(); }; class B { B(int); friend int main(); operator long(); public: B(); B(const B &) = default; };
        \\class P { protected: P &operator=(const P &); }; struct Q : P { using P::operator=; }; struct R { R(const R &) = default; private: R(int); }; template <class T> class S { S(); public: S(T); };
        \\static_assert(!__is_constructible(A, const A &) && !__is_constructible(A) && !__is_assignable(A &, const A &) && !__is_destructible(A) && __is_convertible(A &, int));
        \\static_assert(__is_constructible(B) && !__is_constructible(B, int) && !__is_convertible(int, B) && __is_constructible(B, B) && !__is_convertible(B, long));
        \\static_assert(!__is_assignable(P &, P) && __is_assignable(Q &, P) && __is_constructible(R, R) && !__is_constructible(R, int) && !__is_constructible(S<int>) && __is_constructible(S<int>, int));
        \\int main() { return 0; }
    , &.{});
}

test "a requires looks at access" {
    try runs(
        \\class A { int n; void f(); A(int); protected: int p; public: A() {} int open; void g(); template <class T> static constexpr bool own = requires(T t) { t.n; t.f(); T(1); }; };
        \\class F { int n; friend int main(); }; struct D : A { template <class T> static constexpr bool up = requires(T t) { t.p; }; };
        \\template <class T> concept has_n = requires(T t) { t.n; }; template <class T> concept has_f = requires(T *t) { t->f(); };
        \\template <class T> auto sized(T t, int) -> decltype(t.n, 1) { return 1; } template <class T> int sized(T, long) { return 2; }
        \\struct N { int n; void f(); };
        \\static_assert(!has_n<A> && !has_f<A> && has_n<N> && has_f<N> && !has_n<F> && A::own<A> && D::up<D>);
        \\template <class T> concept has_p = requires(T t) { t.p; }; template <class T> concept others = requires(T t) { t.open; t.g(); T(); }; static_assert(!has_p<A> && others<A>);
        \\template <class T> concept from_int = requires { T(1); }; static_assert(!from_int<A> && from_int<int>);
        \\int main() { return sized(A(), 0) == 2 && sized(N(), 0) == 1 ? 0 : 1; }
    , &.{});
}

test "a returned variable is made in the place of the result" {
    const start =
        \\extern "C" void note(int); void *here;
        \\struct A { int n; long more[4]; A(int n) : n(n) { note(n); } A(const A &o) : n(o.n + 100) { note(n); } A(A &&o) : n(o.n + 200) { note(n); } ~A() { note(-n); } };
        \\
    ;
    try runs(start ++
        \\A one(int k) { A a(k); here = &a; a.n++; if (k > 5) return a; for (int i = 0; i < 2; i++) a.n++; return a; }
        \\int main() { A x = one(1); A y = one(6); return here == &y && x.n == 4 && y.n == 7 ? 0 : 1; }
    , &.{ 1, 6, -7, -4 });
    try runs(start ++
        \\A two(bool b) { if (b) { A a(1); return a; } { A c(2); if (c.n == 3) return c; } A d(3); return d; }
        \\A both(bool b) { A a(4); A c(5); if (b) return a; return c; }
        \\int main() { { A x = two(true); } { A y = two(false); } { A z = both(false); } return 0; }
    , &.{ 1, -1, 2, -2, 3, -3, 4, 5, 205, -5, -4, -205 });
    try runs(start ++
        \\A last(int k) { A a(k); try { A b(k + 1); if (k) throw 1; return b; } catch (int) { note(50); } return a; }
        \\template <class T> T made(int k) { T t{k}; return t; } struct P { long a[5]; }; P plain(P p, int k) { P q = p; q.a[k] = k; return q; }
        \\int main() { { A x = last(7); } { A y = made<A>(9); auto l = [](int k) { A a(k); return a; }; A z = l(3); } P p{}; p = plain(p, 2); p = plain(p, 3); return p.a[2] == 2 && p.a[3] == 3 ? 0 : 1; }
    , &.{ 7, 8, -8, 50, 207, -7, -207, 9, 3, -3, -9 });
}

test "a result is destroyed when the destructor of a variable throws" {
    try runs(
        \\extern "C" void note(int); bool bad;
        \\struct A { int n; A(int n) : n(n) { note(n); } A(A &&o) : n(o.n + 200) { note(n); } ~A() { note(-n); } }; struct B { ~B() noexcept(false) { if (bad) throw 5; } };
        \\A f() { A x(1); B b; return A(2); } A g() { A a(3); B b; A c(4); return a; } A h() { B b; A a(6); return a; }
        \\template <class F> void run(F f) { try { A r = f(); note(10); } catch (int k) { note(k); } }
        \\int main() { bad = true; run(f); run(g); run(h); bad = false; run(g); return 0; }
    , &.{ 1, 2, -2, -1, 5, 3, 4, -4, -3, 5, 6, -6, 5, 3, 4, -4, 10, -3 });
}

test "access is judged as Clang does" {
    const a = "namespace ns { class A { int n; static int s; struct In {}; enum E { e }; void f(); typedef int I; A(int); public: A(); protected: int p; void g(); static int t; }; }\n";
    try refused(a ++ "int main() { ns::A a; return a.n; }", "'n' is a private member of 'ns::A'");
    try refused(a ++ "int main() { ns::A a; return a.n; }", "implicitly declared private here");
    try refused(a ++ "int main() { ns::A a; return a.p; }", "'p' is a protected member of 'ns::A'");
    try refused(a ++ "int main() { ns::A a; return a.p; }", "declared protected here");
    try refused(a ++ "int main() { ns::A a; a.f(); }", "'f' is a private member");
    try refused(a ++ "int main() { return ns::A::s; }", "'s' is a private member");
    try refused(a ++ "int main() { return ns::A::e; }", "'e' is a private member");
    try refused(a ++ "int main() { ns::A::In x; }", "'In' is a private member");
    try refused(a ++ "ns::A::I x; int main() {}", "'I' is a private member");
    try refused(a ++ "int main() { return ns::A(1), 0; }", "calling a private constructor of class 'ns::A'");
    try refused(a ++ "int main() { return &ns::A::f != nullptr; }", "'f' is a private member");
    try refused(a ++ "struct D : ns::A { int f(ns::A &a, D &d) { return d.p + a.p; } }; int main() {}", "can only access this member on an object of type 'D'");
    try refused(a ++ "struct D : ns::A { int f() { return n; } }; int main() {}", "'n' is a private member of 'ns::A'");
    try refused(a ++ "struct D : ns::A { auto f() { return &A::g; } }; int main() {}", "'g' is a protected member");
    const b = "struct B { int x; B(); protected: ~B(); }; class D : B { public: ~D(); }; class V { ~V(); public: V(); }; class K { K(); public: K(int); };\n";
    try refused(b ++ "B *f(D *d) { return d; } int main() {}", "cannot cast 'D' to its private base class 'B'");
    try refused(b ++ "B *f(D *d) { return d; } int main() {}", "constrained by implicitly private inheritance here");
    try refused(b ++ "D *f(B *b) { return static_cast<D *>(b); } int main() {}", "cannot cast private base class 'B' to 'D'");
    try refused(b ++ "int f(D *d) { return d->x; } int main() {}", "'x' is a private member of 'B'");
    try refused(b ++ "int main() { V v; }", "variable of type 'V' has private destructor");
    try refused(b ++ "void f(V *v) { delete v; } int main() {}", "calling a private destructor of class 'V'");
    try refused(b ++ "struct E : K { E() {} }; int main() {}", "base class 'K' has private default constructor");
    try refused(b ++ "struct E : V { E() {} }; int main() {}", "base class 'V' has private destructor");
    try refused("template <class T> class A { T n; public: int get() { return n; } }; int main() { A<int> a; return a.get() + a.n; }", "'n' is a private member of 'A<int>'");
    try refused("class A { int n; friend void f(A &); }; void f(A &a) { a.n = 1; } void g(A &a) { a.n = 1; } int main() {}", "'n' is a private member of 'A'");
}

test "what may name private and protected members" {
    try runs(
        \\class A; int peek(const A &); template <class T> struct Reads; namespace in { struct Also; }
        \\class A {
        \\  int n = 1; struct In { int k = 2; }; enum { five = 5 }; static int count; static In make(); In both(In); A(int k) : n(k) {}
        \\  friend int peek(const A &); friend class Later; template <class T> friend struct Reads; friend struct in::Also; friend A twice(A a) { return A(a.n * 2); }
        \\  template <class T> friend int through(T &t); struct Nested { int up(A &a) { return a.n + five; } };
        \\public: A() {} int nested() { return Nested().up(*this); } auto lambda() { return [this] { return n + In().k; }; }
        \\};
        \\int A::count = five; A::In A::make() { return In(); } A::In A::both(In i) { i.k += five; return i; }
        \\int peek(const A &a) { return a.n + A::five; } class Later { public: static int get(A a) { return a.both(A::make()).k; } };
        \\template <class T> struct Reads { static int get(A &a) { return a.n + (int)sizeof(T); } }; struct in::Also : private A { int all() { A &a = *this; return a.n + n; } };
        \\template <class T> int through(T &t) { return t.n; }
        \\int main() {
        \\  A a; if (peek(a) != 6 || Later::get(a) != 7 || Reads<int>::get(a) != 5 || in::Also().all() != 2 || peek(twice(a)) != 7) return 1;
        \\  return through(a) == 1 && a.nested() == 6 && a.lambda()() == 3 ? 0 : 2;
        \\}
    , &.{});
    try runs(
        \\struct Base { protected: int n = 3; Base() {} Base(const Base &) = default; ~Base() {} void set(int k) { n = k; } struct Tag {}; static int s; int Base::*own() { return &Base::n; } };
        \\int Base::s = 4;
        \\struct Mid : protected Base { Mid(Tag = {}) {} int get() { set(n + s); return n; } int of(Mid &o) { return o.n; } int Mid::*at() { return &Mid::n; } };
        \\struct Low : Mid, private Base::Tag { Base *up() { return this; } using Base::n; int sum() { return Base::n + this->Base::n; } };
        \\class Hidden { public: int x = 9; int f() { return x; } }; class Shows : Hidden { public: using Hidden::x; using Hidden::f; };
        \\int main() {
        \\  Low l; if (l.get() != 7 || l.of(l) != 7 || l.n != 7 || l.sum() != 14 || l.up() == nullptr || l.*l.at() != 7) return 1;
        \\  Shows s; Hidden *h = (Hidden *)&s; return s.x + s.f() + h->x == 27 ? 0 : 2;
        \\}
    , &.{});
    // Whoever writes a specialization or instantiates something may name everything.
    try runs(
        \\template <class T> struct size_of { static const int value = 0; }; template <class T> int g(T) { return sizeof(T); }
        \\class A { struct In { int a[3]; }; public: static In in() { return {}; } };
        \\template <> struct size_of<A::In> { static const int value = 7; }; template struct size_of<A::In *>; template int g(A::In *);
        \\int main() { return size_of<decltype(A::in())>::value == 7 && g(A::in()) == 12 ? 0 : 1; }
    , &.{});
}

test "a special member that is not accessible deletes that of the class around" {
    try runs(
        \\class K { K(); public: K(int); }; class C { C(const C &); public: C(); }; class Z { ~Z(); public: Z(); friend struct Knows; }; struct Low { protected: Low(); ~Low(); };
        \\struct HasK { K k; }; struct FromC : C {}; struct HasZ { Z z; }; struct FromLow : Low {}; struct HasLow { Low l; }; struct Knows { Z z; };
        \\static_assert(!__is_constructible(HasK) && __is_constructible(FromC) && !__is_constructible(FromC, const FromC &) && !__is_constructible(HasZ) && !__is_destructible(HasZ));
        \\static_assert(__is_constructible(FromLow) && __is_destructible(FromLow) && !__is_constructible(HasLow) && __is_constructible(Knows));
        \\int main() { return 0; }
    , &.{});
}

test "friends of many kinds" {
    try runs(
        \\template <class T> class Box; template <class T> int open(const Box<T> &); template <class T> bool operator==(const Box<T> &, const Box<T> &);
        \\struct Tool { typedef int Kind; int use(const Box<int> &, Kind); template <class U> int any(const U &u) { return u.n; } };
        \\template <class T> class Box {
        \\  typedef T Inner; T n; friend int open<>(const Box &); friend bool operator==<>(const Box &, const Box &); template <class U> friend class Box; template <class U> friend class Unseen;
        \\  friend int Tool::use(const Box<int> &, Kind); template <class U> friend int Tool::any(const U &); friend T;
        \\public: Box(T n) : n(n) {} template <class U> Box(const Box<U> &o) : n((T)o.n) {}
        \\};
        \\template <class T> int open(const Box<T> &b) { typename Box<T>::Inner k = b.n; return k; } template <class T> bool operator==(const Box<T> &a, const Box<T> &b) { return a.n == b.n; }
        \\int Tool::use(const Box<int> &b, Kind k) { return b.n + k; } template <class U> class Unseen { public: static int get(const Box<U> &b) { return b.n; } };
        \\class Secret; template <class T> struct Outer { void f(); struct In { static int get(const Secret &); }; }; class Secret { int n = 8; template <class T> friend struct Outer<T>::In; template <class T> friend void Outer<T>::f(); public: Secret() {} };
        \\template <class T> int Outer<T>::In::get(const Secret &s) { return s.n; }
        \\namespace far { class X {}; namespace near { class Owner { int n = 6; friend class X; public: Owner() {} }; class X { public: static int get(Owner &o) { return o.n; } }; } }
        \\int main() {
        \\  Box<int> b(3); Box<char> c(b); far::near::Owner o; Tool t;
        \\  return open(b) == 3 && b == b && t.use(b, 2) == 5 && t.any(b) == 3 && Unseen<char>::get(c) == 3 && Outer<int>::In::get(Secret()) == 8 && far::near::X::get(o) == 6 ? 0 : 1;
        \\}
    , &.{});
}

test "constraints of two declarations are compared by what they say" {
    try runs(
        \\template <class T> concept Small = sizeof(T) < 4; template <class T> concept Big = !Small<T>;
        \\template <class T> requires Small<T> int f(T); template <class T> requires Big<T> int f(T);
        \\template <class U> requires Small<U> int f(U) { return 1; } template <class V> requires Big<V> int f(V) { return 2; }
        \\template <class A, class B> int g(A, B) requires Small<A>; template <class A, class B> int g(A, B) requires Small<B> && Big<A>;
        \\template <class B, class A> int g(B b, A) requires Small<B> { return 3; } template <class B, class A> int g(B, A) requires Small<A> && Big<B> { return 4; }
        \\template <class T> struct S { int m() requires Small<T>; int m() requires Big<T>; template <class U> int k(U u) requires requires { u + 1; } && Small<T>; };
        \\template <class X> int S<X>::m() requires Small<X> { return 5; } template <class X> int S<X>::m() requires Big<X> { return 6; }
        \\template <class X> template <class Y> int S<X>::k(Y y) requires requires { y + 1; } && Small<X> { return 7; }
        \\template <int N> int (&array())[N + 1]; template <int M> int (&array())[M + 1] { static int a[M + 1]; return a; }
        \\int main() {
        \\  if (f('a') != 1 || f(1) != 2 || g('a', 1) != 3 || g(1, 'a') != 4) return 1;
        \\  return S<char>().m() == 5 && S<int>().m() == 6 && S<char>().k(1) == 7 && sizeof(array<3>()) == 16 ? 0 : 2;
        \\}
    , &.{});
}

test "constraints of auto parameters can name other parameters" {
    try runs(
        \\template <class A, class B> concept Same = __is_same(A, B);
        \\template <class T> int f(T t, Same<decltype(t)> auto x) { return 1; } template <class T> int f(T, auto) { return 2; }
        \\template <class T> int g(T t, Same<decltype(t)> auto... xs) { return 3; } template <class T> int g(T, ...) { return 4; }
        \\template <class T> struct S { static const bool value; bool operator=(T) const; };
        \\template <class T> const bool S<T>::value = requires { T() + 1; } && sizeof(T) == 4;
        \\template <class T> bool S<T>::operator=(T) const { return true; }
        \\int main() {
        \\  if (f(1, 2) != 1 || f(1, 'a') != 2 || g(1, 2, 3) != 3 || g(1, 2, 'a') != 4) return 1;
        \\  const S<int> s{}; return S<int>::value && !S<char>::value && (s = 1) ? 0 : 2;
        \\}
    , &.{});
}

test "what asks quietly about members that are private" {
    // In a list of bases names wait for the class; the answer of a trait does not.
    try runs(
        \\template <bool B> struct Is { static constexpr bool value = B; };
        \\template <class T> struct CanAssign : Is<__is_nothrow_assignable(T &, const T &)> {}; template <class T> struct CanMake : Is<__is_constructible(T, int)> {};
        \\template <class A, class B> struct Goes : Is<__is_convertible(A, B)> {}; template <class T> struct Has : Is<requires(T t) { t.x; }> {};
        \\class P { P(int); P &operator=(const P &); int x; friend struct F; public: P(); }; class Q : P { public: int x; Q &operator=(const Q &) noexcept; };
        \\struct F { static bool own() { return !__is_constructible(P, int) && !__is_assignable(P &, const P &); } };
        \\int main() {
        \\  if (CanAssign<P>::value || !CanAssign<Q>::value || CanMake<P>::value || Goes<Q *, P *>::value || !Goes<P *, void *>::value) return 1;
        \\  return !Has<P>::value && Has<Q>::value && F::own() ? 0 : 2;
        \\}
    , &.{});
}

test "using_if_exists" {
    try runs(
        \\int there(); struct type { int a; };
        \\namespace n { using ::there __attribute__((__using_if_exists__)); using ::missing __attribute__((using_if_exists)); using ::type [[clang::using_if_exists]]; }
        \\#if !__has_attribute(__using_if_exists__)
        \\#error it is known
        \\#endif
        \\int there() { return 4; } int main() { n::type t{3}; return n::there() + t.a == 7 ? 0 : 1; }
    , &.{});
    try refused("namespace n { using ::missing __attribute__((using_if_exists)); } int main() { return n::missing(); }", "missing");
    try refused("namespace n { using ::missing; } int main() {}", "is not declared there");
}

test "parentheses behind the constraint of a header" {
    try runs(
        \\template <class T> concept Int = __is_same(T, int);
        \\int main() { auto f = []<class U> requires Int<U> (auto x) requires Int<decltype(x)> { return x; }; return f.template operator()<int>(3) == 3 ? 0 : 1; }
    , &.{});
}

test "a constrained friend is another function for every instance" {
    try runs(
        \\template <class T> concept Any = sizeof(T) != 0;
        \\template <class T> struct A { friend int f(A) requires Any<T> { return sizeof(T); } template <class U> requires (Any<T> && Any<U>) friend int g(A, U) { return sizeof(T) + sizeof(U); } };
        \\template <Any auto N> int n() { return N; } template <class T> concept Int = __is_same(T, int); template <Int auto N> char pick(); template <auto N> long pick();
        \\int main() { return f(A<char>()) == 1 && f(A<int>()) == 4 && g(A<char>(), 'a') == 2 && g(A<int>(), 1) == 8 && n<5>() == 5 && sizeof(pick<1>()) == 1 && sizeof(pick<'a'>()) == sizeof(long) ? 0 : 1; }
    , &.{});
}

test "variadic functions that are called through another base" {
    try runs(
        \\struct A { long a = 1; virtual int sum(int n, ...) = 0; virtual A *next(int n, ...) { return 0; } };
        \\struct B { long b = 2; virtual int sum(int n, ...) = 0; virtual B *next(int n, ...) { return 0; } virtual double real(int n, ...) { return 0; } };
        \\struct C : A, B { long c = 3; int sum(int n, ...) override; C *next(int n, ...) override; double real(int n, ...) override; };
        \\int C::sum(int n, ...) { static int calls; __builtin_va_list l; __builtin_va_start(l, n); int r = (int)c + 100 * ++calls; for (int i = 0; i < n; i++) r += __builtin_va_arg(l, int); __builtin_va_end(l); return r; }
        \\C *C::next(int n, ...) { __builtin_va_list l; __builtin_va_start(l, n); C *r = __builtin_va_arg(l, C *); __builtin_va_end(l); if (n) return r; return this; }
        \\double C::real(int n, ...) { __builtin_va_list l; __builtin_va_start(l, n); double r = c; while (n--) r += __builtin_va_arg(l, double); __builtin_va_end(l); return r; }
        \\struct V { long v = 4; virtual int get(int n, ...) { return 0; } }; struct D : virtual V { long d = 5; int get(int n, ...) override { __builtin_va_list l; __builtin_va_start(l, n); int r = d + v; while (n--) r += __builtin_va_arg(l, int); __builtin_va_end(l); return r; } }; struct E : D { long e = 6; };
        \\int main() {
        \\  C x, y; A *a = &x; B *b = &x; E e; V *v = &e;
        \\  if (a->sum(8, 1, 2, 3, 4, 5, 6, 7, 8) != 139 || b->sum(8, 1, 2, 3, 4, 5, 6, 7, 8) != 239) return 1;
        \\  if (b->next(1, &y) != &y || b->next(1, (C *)0) != 0 || b->next(0, &y) != b || a->next(1, &y) != &y) return 2;
        \\  return b->real(3, 0.5, 1.5, 2.0) == 7 && v->get(3, 1, 2, 3) == 15 ? 0 : 3;
        \\}
    , &.{});
}

test "lists for classes whose bases have virtual bases" {
    try runs(
        \\struct V { int v = 1; }; struct B : virtual V { int b = 2; }; struct D : B { int d = 3; };
        \\int main() { D x{}; D y = {}; D z{x}; return x.v == 1 && y.b == 2 && z.d == 3 && !__is_aggregate(D) ? 0 : 1; }
    , &.{});
}

test "objects with unnamed unions as template arguments" {
    try runs(
        \\struct box { int kind; union { int n; char c; }; constexpr box(int n) : kind(0), n(n) {} constexpr box(char c) : kind(1), c(c) {} };
        \\template <box B> int get() { static int calls; return ++calls * 100 + (B.kind ? B.c : B.n); }
        \\int main() { get<box(5)>(); return get<box(5)>() == 205 && get<box(6)>() == 106 && get<box('a')>() == 197 && __is_same(decltype(&get<box(5)>), int (*)()) ? 0 : 1; }
    , &.{});
}

test "a function that is declared inside of another one" {
    try runs(
        \\double f(double x) { return x * 2; }
        \\inline int by() { extern int late(int); int late(int); return late(3); }
        \\int late(int x) { return x + 1; }
        \\int main() {
        \\  int g(const char *, char **);
        \\  int f(int);
        \\  { int f(int); if (f(2.5) != 3) return 1; }
        \\  return g("", nullptr) != 5 || f(2.5) != 3 || ::f(2.5) != 5 || by() != 4;
        \\}
        \\int f(int x) { return x + 1; }
        \\int g(const char *, char **) { return 5; }
    , &.{});
}

test "0 in parentheses is a null pointer too" {
    try runs(
        \\struct C { void (*f)(void *); void *a; C *n; }; void f(void *) {} C *g;
        \\int h(void *p) { return p == 0; } int h(int, int) { return 2; }
        \\static_assert((0) == nullptr && 0 == nullptr);
        \\int main() { const C c = {(f), (0), *&g}; int *q = ((0)); int C::*m = (0); return c.a == (0) && q == nullptr && m == nullptr && h((0)) == 1 ? 0 : 1; }
    , &.{});
}
