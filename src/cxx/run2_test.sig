//! @zpm/cxx: programs that are compiled and run, as in run_test.sig: what the headers of libc++ need.

const run_test = @import("run_test.sig");
const runs = run_test.runs;
const refused = run_test.refused;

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
