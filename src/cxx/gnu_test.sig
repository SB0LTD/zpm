//! Tests of gnu.sig.

const std = @import("std");
const t = @import("run_test.sig");
const c_test = @import("c_test.sig");

test "GNU C: types that are the same, and only one of two expressions" {
    try t.runsIn(c_test.c17,
        \\typedef int number; struct S { int a; };
        \\#define kind(x) __builtin_choose_expr(__builtin_types_compatible_p(__typeof__(x), struct S), (x).a, x)
        \\_Static_assert(__builtin_types_compatible_p(const int, number) && !__builtin_types_compatible_p(int, long), "");
        \\_Static_assert(__builtin_types_compatible_p(int[], int[5]) && !__builtin_types_compatible_p(char *, const char *), "");
        \\int main(void) {
        \\  struct S s = { 4 }; int n = 3;
        \\  __builtin_choose_expr(1, n, s) = 5;
        \\  return kind(s) != 4 || kind(n) != 5 || !__has_builtin(__builtin_choose_expr);
        \\}
    , &.{});
    try t.refusedIn(c_test.c17, "int main(void) { int n = 1; return __builtin_choose_expr(n, 1, 2); }", "");
}

const c23: @import("features.sig").Options = .{ .c = true, .standard = 23, .exceptions = false, .rtti = false };

test "C23: auto, typeof_unqual, constexpr, _BitInt literals, static literals" {
    try t.runsIn(c23,
        \\constexpr int size = 4; static int room[size]; enum E : unsigned char { one = 1 };
        \\struct P { int x; struct { char c[3]; } in; struct P *next; unsigned b : 3; };
        \\struct P { int x; struct { char c[3]; } in; struct P *next; unsigned b : 3; };
        \\static int *counter(void) { return (static int[2]){ 5, 6 }; }
        \\static int sum(...) { __builtin_va_list l; __builtin_c23_va_start(l); int n = __builtin_va_arg(l, int) + __builtin_va_arg(l, int); __builtin_va_end(l); return n; }
        \\[[nodiscard]] static int unnamed(int, int b) { return b; }
        \\int main(void) {
        \\  auto x = 3L; auto const y = 2.5; auto int z = 1'0; const int k = 1; typeof_unqual(k) m = k; m++;
        \\  const int list[2] = { 1, 2 }; typeof_unqual(list) copy = { 3, 4 }; copy[0]++;
        \\  static_assert(sizeof x == sizeof(long) && sizeof y == 8 && sizeof(enum E) == 1 && sizeof room == 16);
        \\  static_assert(_Generic(3wb, _BitInt(3): 1, default: 0) && _Generic(3uwb, unsigned _BitInt(2): 1, default: 0) && _Generic(0WB, _BitInt(2): 1, default: 0));
        \\  if (x + z != 13 || y != 2.5 || m != 2 || copy[0] + copy[1] != 8) return 1;
        \\  counter()[1]++; if (counter()[1] != 7 || counter() != counter()) return 2;
        \\  int *p = nullptr; bool b = true; struct P q = {}; q.in.c[1] = 4;
        \\  if (p || !b || q.x || q.in.c[1] != 4 || unnamed(1, 2) != 2) return 3;
        \\  if (b) goto end;
        \\end: int last = sum(40, 2); return last != 42;
        \\}
    , &.{});
    try t.refusedIn(c23, "struct S { int a; }; struct S { long a; }; int main(void) { return 0; }", "with other members");
    try t.refusedIn(c_test.c17, "int main(void) { int f(int a) { return a; } return f(0); }", "inside of another one");
}

test "C: auto says where a variable is, names behind literals" {
    try t.runsIn(c_test.c17,
        \\#define _t "b"
        \\#define s "c"
        \\typedef int T;
        \\int main(void) { auto int a = 1; auto T b = 2; int auto c = 3; return a + b + c != 6 || sizeof("a"_t"d") != 4 || sizeof("a"s) != 3; }
    , &.{});
}

test "C: what large programs in C do" {
    try t.runsIn(c_test.c17,
        \\typedef unsigned char u8; typedef unsigned int u32; typedef __UINT64_TYPE__ u64;
        \\static u32 adler(sum, text, n) u32 sum; const u8 *text; u32 n; { u32 hi = sum >> 16; sum &= 0xffff; while (n--) { sum += *text++; hi += sum; } return sum | hi << 16; }
        \\static int first(int n, int a[const static 2], int b[n][2], int c[restrict]) { return a[0] + b[1][1] + c[0]; }
        \\union pun { double d; u64 bits; struct { u32 lo, hi; } half; };
        \\struct code { u32 op : 7; int a : 9; u32 : 0; int k : 17; unsigned long long wide : 40; } __attribute__((packed));
        \\extern inline int twice(int n) { return n * 2; }
        \\_Atomic int hits; static _Atomic u64 all; static __thread int own = 3;
        \\static int kind(int c) { switch (c) { case '0' ... '9': return 1; case 'a' ... 'f': case 'A' ... 'F': return 2; default: return 0; } }
        \\static int run(const u8 *pc) {
        \\  static const void *const table[256] = { [0 ... 255] = &&bad, [1] = &&add, [2] = &&stop }; int acc = 0;
        \\  goto *table[*pc++]; add: acc += *pc++; goto *table[*pc++]; bad: return -1; stop: return acc;
        \\}
        \\int main(void) {
        \\  int two[2] = { 1, 2 }, grid[2][2] = { { 1, 2 }, { 3, 4 } }; union pun p = { .d = 1.0 }; struct code c = { .op = 100, .a = -5, .k = -70, .wide = 1ull << 39 };
        \\  if (adler(1, (const u8 *)"abc", 3) != 0x024d0127 || first(2, two, grid, two) != 6) return 1;
        \\  if (p.bits != 0x3ff0000000000000 || p.half.hi != 0x3ff00000 || c.op != 100 || c.a != -5 || c.k != -70 || c.wide >> 39 != 1) return 2;
        \\  hits++; hits += 4; all = hits; all |= 8; own -= 1;
        \\  if (hits != 5 || all != 13 || own != 2 || twice(4) != 8 || kind('7') + kind('b') != 3 || kind('x')) return 3;
        \\  return run((const u8[]){ 1, 7, 1, 8, 2 }) != 15 || run((const u8[]){ 9 }) != -1;
        \\}
    , &.{});
}

test "GNU C: sizes of objects" {
    try t.runsIn(c_test.c17,
        \\typedef __SIZE_TYPE__ size;
        \\struct S { char a[4]; struct { int x; char b[8]; } in; char last[4]; } s;
        \\char text[10];
        \\size of(char *p) { return __builtin_object_size(p, 0); }
        \\char *copy(char *d, const char *p, size n, size room) { return __builtin___strncpy_chk(d, p, n, room); }
        \\char *__strncpy_chk(char *d, const char *p, size n, size room) { d[0] = 'c'; return d; }
        \\char *strncpy(char *d, const char *p, size n) { d[0] = 'p'; return d; }
        \\int main(void) {
        \\  const size all = sizeof(struct S);
        \\  if (__builtin_object_size(text, 0) != 10 || __builtin_object_size(text + 3, 1) != 7 || __builtin_object_size(&text[4], 0) != 6) return 1;
        \\  if (__builtin_object_size(s.in.b, 1) != 8 || __builtin_object_size(s.in.b, 0) != all - 8 || __builtin_object_size(s.last, 1) != all - 16) return 2;
        \\  if (of(text) != (size)-1 || __builtin_object_size((char *)0 + of(text), 2) != 0 || __builtin_object_size("abc", 0) != 4) return 3;
        \\  if (__builtin___memcpy_chk(text, "wxyz", 4, __builtin_object_size(text, 0)) != text || text[3] != 'z') return 4;
        \\  __builtin___strncpy_chk(text, "a", 3, __builtin_object_size(text, 0));
        \\  if (text[0] != 'p') return 5;
        \\  copy(text, "a", 3, 2);
        \\  if (text[0] != 'c') return 6;
        \\  __builtin___memset_chk(text, 7, 5, -1);
        \\  return text[4] != 7 || text[5] == 7;
        \\}
    , &.{});
}

test "GNU C: functions of the library with any arguments" {
    try t.runsIn(c_test.c17,
        \\int printf(const char *f, ...) { __builtin_va_list l; __builtin_va_start(l, f); int n = __builtin_va_arg(l, int); __builtin_va_end(l); return n; }
        \\int isdigit(int c) { return c >= '0' && c <= '9'; }
        \\double __powidf2(double x, int n) { double r = 1; while (n--) r *= x; return r; }
        \\int main(void) { return __builtin_printf("%d", 7) != 7 || !__builtin_isdigit('5') || __builtin_isdigit('a') || __builtin_powi(3, 4) != 81; }
    , &.{});
    try t.refusedIn(c_test.c17, "int main(void) { return __builtin_puts(1, 2); }", "");
}

test "GNU C: cleanup, labels of a block, weakref" {
    try t.runsIn(c_test.c17,
        \\int order;
        \\static void out(int *p) { order = order * 10 + *p; }
        \\static void given(void *p) { *(int *)p = 0; }
        \\#define tagged(x) __attribute__((cleanup(out))) int x
        \\static int early(int n) {
        \\  tagged(a) = 1, b = 2;
        \\  if (n) return a + b;
        \\  { tagged(c) = 3; }
        \\  for (int i = 0; i < 2; i++) { tagged(d) = 4 + i; if (i == 0) continue; }
        \\  return a;
        \\}
        \\static int kept(void) { __attribute__((__cleanup__(given))) int x = 5; return x; }
        \\#define first(n) ({ __label__ done; int r = 0; for (int i = 0; i < 9; i++) if (i * i > (n)) { r = i; goto done; } done: r; })
        \\#ifdef __ELF__
        \\static int missing(void) __attribute__((weakref("nowhere_to_be_found")));
        \\#endif
        \\int main(void) {
        \\  __extension__ int three = first(5) + 0;
        \\  if (early(1) != 3 || order != 21) return 1;
        \\  order = 0;
        \\  if (early(0) != 1 || order != 34521) return 2;
        \\  return kept() != 5 || three != 3 || first(10) != 4;
        \\}
    , &.{});
    try t.refusedIn(c_test.c17, "void f(int *p); int main(void) { goto on; { __attribute__((cleanup(f))) int a = 1; on: a = 2; } return 0; }", "");
}

test "GNU C: transparent unions, alignments of typedefs" {
    try t.runsIn(c_test.c17,
        \\struct A { int a; }; struct B { long b; };
        \\typedef union { struct A *a; struct B *b; } either __attribute__((__transparent_union__));
        \\static int one(either e, int n) { return e.a->a + n; }
        \\typedef int wide __attribute__((aligned(16)));
        \\typedef long long narrow __attribute__((aligned(4)));
        \\struct S { char c; wide w; }; struct T { char c; narrow n; }; struct P { char c; wide w; } __attribute__((packed));
        \\_Static_assert(sizeof(struct S) == 32 && _Alignof(wide) == 16 && sizeof(wide) == 4 && _Alignof(int) == 4, "");
        \\_Static_assert(sizeof(struct T) == 12 && _Alignof(struct T) == 4 && sizeof(struct P) == 5, "");
        \\int main(void) {
        \\  struct A a = { 3 }; struct B b = { 4 }; either e = { &a }; wide x; wide *p = &x; _Alignas(16) char c; struct S s;
        \\  _Static_assert(__alignof__(x) == 16 && __alignof__(p) == 8 && __alignof__(c) == 16 && __alignof__(s.w) == 16, "");
        \\  return one(&a, 1) != 4 || one(e, 2) != 5 || one(&b, 0) != 4 || (unsigned long)p % 16;
        \\}
    , &.{});
    try t.refusedIn(c_test.c17, "typedef union { int *a; } U __attribute__((transparent_union)); int f(U u); int main(void) { struct { int x; } s; return f(s); }", "");
    try t.refusedIn(c_test.c17, "__attribute__((interrupt)) void f(void) {} int main(void) { return 0; }", "needs -mgeneral-regs-only");
}

test "GNU C: typedefs with a smaller alignment, where every access has to be aligned" {
    try t.runsStrict(c_test.c17,
        \\typedef unsigned u32u __attribute__((aligned(1)));
        \\typedef unsigned long long u64h __attribute__((aligned(2)));
        \\typedef double du __attribute__((aligned(1)));
        \\struct S { int a; long long b; short c[3]; };
        \\typedef struct S Su __attribute__((aligned(1)));
        \\struct F { char c; u32u v; u32u t[2]; };
        \\struct __attribute__((packed)) P { char c; unsigned arr[3]; };
        \\_Static_assert(sizeof(struct F) == 13 && _Alignof(struct F) == 1 && _Alignof(u32u) == 1 && _Alignof(u64h) == 2 && sizeof(u32u[2]) == 8, "");
        \\_Static_assert(_Generic((u32u *)0, unsigned *: 1, default: 0) && __builtin_types_compatible_p(u32u *, unsigned *), "");
        \\static _Alignas(16) char mem[128];
        \\static u32u odd = 3;
        \\static unsigned get(const void *p) { return *(const u32u *)p; }
        \\static void put(u32u *p, u32u v) { *p = v; }
        \\unsigned *same(unsigned *);
        \\u32u *same(u32u *p) { *p += 1; return p; }
        \\int main(void) {
        \\  char *m = mem + 1;
        \\  put((u32u *)m, 0x01020304);
        \\  if (get(m) != 0x01020304 || mem[1] != 4 || mem[4] != 1) return 1;
        \\  u32u *p = (u32u *)m;
        \\  p[1] = 5; p[1] += 6; ++p[1]; p[1]++;
        \\  if (p[1] != 13 || *(p + 1) != 13) return 2;
        \\  __typeof__(*p) *q = p; __auto_type r = p + 1; __auto_type v = *p;
        \\  *q = *r; same(p);
        \\  if (*p != 14 || v != 0x01020304 || p[0] - p[1] != 1 || r - p != 1) return 3;
        \\  Su *s = (Su *)(m + 8), *z = (Su *)(m + 40);
        \\  s->a = 1; s->b = 2; s->c[1] = 3;
        \\  struct S own = *s;
        \\  *z = own;
        \\  z->c[own.a]++;
        \\  if (z->a != 1 || z->b != 2 || z->c[1] != 4 || s->c[own.a] != 3) return 4;
        \\  *(du *)(m + 80) = 1.5; *(du *)(m + 80) *= 2;
        \\  if (*(du *)(m + 80) != 3) return 5;
        \\  u64h *h = (u64h *)(m + 89);
        \\  *h = 1ull << 40; *h |= 1;
        \\  if (*h != (1ull << 40) + 1) return 6;
        \\  struct F f = { 1, 2, { 3, 4 } };
        \\  f.v += f.t[1]; f.t[f.c] = f.v;
        \\  if (f.v != 6 || f.t[1] != 6 || (unsigned long)&f.v - (unsigned long)&f != 1) return 7;
        \\  struct P k = { 1, { 2, 3, 4 } };
        \\  for (int i = 0; i < 3; i++) k.arr[i] += i;
        \\  if (k.arr[0] + k.arr[1] * 10 + k.arr[2] * 100 != 642) return 8;
        \\  unsigned n = 7;
        \\  *(n ? &n : p) = 8; *(n == 7 ? &n : p) = 9;
        \\  if (n != 8 || *p != 9) return 9;
        \\  odd *= n;
        \\  u32u local = odd;
        \\  return local != 24;
        \\}
    , &.{});
}
test "C++: typedefs with a smaller alignment, where every access has to be aligned" {
    try t.runsStrict(.{},
        \\using u32u __attribute__((aligned(1))) = unsigned;
        \\struct B { int a; long long b; };
        \\struct S : B { short c; };
        \\typedef S Su __attribute__((aligned(1)));
        \\static_assert(__is_same(u32u, unsigned) && __is_same(u32u *, unsigned *) && alignof(u32u) == 1);
        \\template <class T> struct Is { static constexpr int n = 0; };
        \\template <> struct Is<unsigned *> { static constexpr int n = 1; };
        \\static_assert(Is<u32u *>::n == 1);
        \\template <class T> int both(T, T) { return sizeof(T); }
        \\unsigned *next(unsigned *);
        \\u32u *next(u32u *p) { return p + 1; }
        \\int kind(const void *) { return 1; }
        \\int kind(unsigned *) { return 2; }
        \\alignas(16) char mem[96];
        \\int main() {
        \\  u32u *p = reinterpret_cast<u32u *>(mem + 3);
        \\  u32u &r = *p;
        \\  r = 5; r += 2;
        \\  const auto &c = *p; auto *a = p; auto v = *p;
        \\  if (c != 7 || *a != 7 || v != 7) return 1;
        \\  unsigned n = 1;
        \\  if (both(p, &n) != sizeof(p) || kind(p) != 2 || next(p) - p != 1) return 2;
        \\  (v == 7 ? *p : n) = 4;
        \\  if (r != 4 || n != 1) return 3;
        \\  Su *s = reinterpret_cast<Su *>(mem + 9), *z = reinterpret_cast<Su *>(mem + 41);
        \\  s->a = 1; s->b = 2; s->c = 3;
        \\  S own = *s;
        \\  own.b++;
        \\  *z = own;
        \\  *s = *z;
        \\  return s->b != 3 || z->a != 1 || s->c != 3;
        \\}
    , &.{});
}

test "GNU C: overflow and switch with integers of 128 bits" {
    try t.runs(
        \\typedef __int128 q; typedef unsigned __int128 uq;
        \\#define top ((q)1 << 126)
        \\#define least (-top - top)
        \\static volatile q half = top;
        \\template <class A, class B, class R> int check(char op, A a, B b, R want, bool over) {
        \\  volatile A x = a; volatile B y = b; R r;
        \\  bool o = op == '+' ? __builtin_add_overflow(x, y, &r) : op == '-' ? __builtin_sub_overflow(x, y, &r) : __builtin_mul_overflow(x, y, &r);
        \\  return r != want || o != over;
        \\}
        \\int kind(q x) { switch (x) { case 1: return 5; case -7 ... -3: return 6; case (q)1 << 100: return 7; case least: return 8; case ((q)1 << 100) + 1 ... ((q)1 << 100) + 9: return 9; default: return 0; } }
        \\int plain(uq x) { switch (x) { case ~(uq)0: return 1; case 0 ... 5: return 2; case (uq)1 << 127: return 3; } return 0; }
        \\int main() {
        \\  if (check('+', (q)-1, 1ul, (uq)0, false)) return 1;
        \\  if (check('+', (q)-2, 1ul, (uq)-1, true)) return 2;
        \\  if (check('-', 5, (uq)6, (q)-1, false)) return 3;
        \\  if (check('-', (uq)5, 6, (uq)-1, true)) return 4;
        \\  if (check('*', (q)1 << 32, -(1l << 31), (long)(1ul << 63), false)) return 5;
        \\  if (check('*', (q)1 << 32, 1l << 31, (long)(1ul << 63), true)) return 6;
        \\  if (check('*', least, 1u, least, false) || check('*', least, -1, least, true)) return 7;
        \\  if (check('*', least, -1, (uq)1 << 127, false)) return 8;
        \\  if (check('+', ~(uq)0, -1, ~(uq)0 - 1, false) || check('+', ~(uq)0, 1, (uq)0, true)) return 9;
        \\  if (check('+', ~(uq)0, least, (q)(((uq)1 << 127) - 1), false)) return 10;
        \\  if (check('*', 0, least, 0u, false) || check('-', least, least, (unsigned char)0, false)) return 11;
        \\  if (check('*', ~0ul, ~0ul, (uq)~0ul * ~0ul, false) || check('*', ~0ul, ~0ul, (q)((uq)~0ul * ~0ul), true)) return 12;
        \\  if (check('-', 3, (q)300, (signed char)-41, true) || check('-', 3, (q)100, (signed char)-97, false)) return 13;
        \\  if (kind(1) != 5 || kind(-7) != 6 || kind(-3) != 6 || kind(-8) || kind(-2) || kind(half >> 26) != 7 || kind(-half - half) != 8 || kind((half >> 26) + 9) != 9 || kind((half >> 26) + 10) || kind(((q)1 << 64) + 1)) return 14;
        \\  return plain(-1) != 1 || plain(5) != 2 || plain(6) || plain((uq)half * 2) != 3;
        \\}
    , &.{});
}

test "always_inline without the optimizer" {
    const src =
        \\static inline __attribute__((always_inline)) int two(int x) { return x + 2; }
        \\static inline __attribute__((always_inline)) int four(int x) { for (int i = 0; i < 2; i++) x = two(x); return x; }
        \\int main(void) { return four(3) != 7 || two(1) != 3; }
    ;
    try t.copiedAway(c_test.c17, src, "two");
    try t.copiedAway(c_test.c17, src, "four");
}

test "the arguments behind the parameters" {
    try t.runsIn(c_test.c17,
        \\static int sum(int n, ...) { __builtin_va_list a; __builtin_va_start(a, n); double r = 0; while (n--) r += __builtin_va_arg(a, double); __builtin_va_end(a); return r; }
        \\extern inline __attribute__((always_inline, gnu_inline)) int all(int k, ...) {
        \\  if (__builtin_va_arg_pack_len() == 0) return -k;
        \\  return k * sum(__builtin_va_arg_pack_len(), __builtin_va_arg_pack());
        \\}
        \\int main(void) { float f = 1; return all(5) != -5 || all(2, f) != 2 || all(2, 1.0, 2.0) != 6 || all(3, 4.0) != 12; }
    , &.{});
    try t.refusedIn(c_test.c17, "int f(int, ...); int g(int a, ...) { return f(a, __builtin_va_arg_pack()); } int (*h)(int, ...) = g; int main(void) { return h(1); }", "only known in a function");
}

test "pragmas of others" {
    try t.runsIn(c_test.c17,
        \\#pragma once_upon a time
        \\#pragma STDC FP_CONTRACT OFF
        \\#pragma pack(push, outer, 1)
        \\#pragma pack(push, 2)
        \\struct A { char c; int n; };
        \\#pragma pack(pop, outer)
        \\struct B { char c; int n; };
        \\int main(void) {
        \\#pragma omp parallel for
        \\  for (int i = 0; i < 2; i++) ;
        \\  return sizeof(struct A) != 6 || sizeof(struct B) != 8;
        \\}
    , &.{});
    try t.refusedIn(c_test.c17, "\n#pragma ms_struct on\nint main(void) { return 0; }", "pragma");
    try t.refusedIn(c_test.c17, "\n#pragma weak a = b\nint main(void) { return 0; }", "is not defined in this file");
    try t.runsIn(c_test.c17,
        \\#pragma STDC FENV_ACCESS ON
        \\static double third(double x) { return x / 3.0; }
        \\#pragma STDC FENV_ACCESS OFF
        \\static double half(double x) {
        \\#pragma STDC FENV_ACCESS ON
        \\  return x * 0.5;
        \\}
        \\#pragma weak other = first
        \\int first(void) { return 7; }
        \\int other(void);
        \\#pragma redefine_extname called made
        \\int called(void);
        \\int made(void) { return 3; }
        \\#pragma GCC push_options
        \\#pragma GCC optimize("O3")
        \\#pragma GCC pop_options
        \\int main(void) { return third(9) != 3 || half(5) != 2.5 || other() != 7 || called() != 3; }
    , &.{});
}

const small =
    \\_Static_assert(__builtin_clrsb(0) == 31 && __builtin_clrsb(-1) == 31 && __builtin_clrsbll(-256) == 55, "");
    \\_Static_assert(__builtin_bitreverse8(1) == 128 && __builtin_bitreverse32(6) == 0x60000000, "");
    \\_Static_assert(__builtin_rotateleft32(0x80000001, 1) == 3 && __builtin_rotateright16(1, 1) == 0x8000 && __builtin_rotateleft8(5, 8) == 5, "");
    \\_Static_assert(__builtin_align_up(5, 4) == 8 && __builtin_align_down(7, 4) == 4 && __builtin_is_aligned(16, 8), "");
    \\_Static_assert(__builtin_isinf_sign(-__builtin_inf()) == -1 && __builtin_iszero(0.0) && !__builtin_issubnormal(1.0), "");
    \\_Static_assert(__builtin_classify_type(1) == 1 && __builtin_classify_type(1.0) == 8 && __builtin_classify_type("") == 5, "");
    \\int bits(int a, unsigned b, unsigned long long c, unsigned char d) {
    \\  return __builtin_clrsb(a) == 31 && __builtin_clrsbll(-256LL + a) == 55 && __builtin_bitreverse8(d) == 128 && __builtin_bitreverse32(b) == 0x60000000
    \\    && __builtin_bitreverse64(c) == 1ull << 63 && __builtin_rotateleft32(b, 31) == 3 && __builtin_rotateright8(d, 1) == 128 && __builtin_rotateleft64(c, 64) == c;
    \\}
    \\int carries(unsigned a, unsigned long long b) {
    \\  unsigned c, d; unsigned long long e;
    \\  if (__builtin_addc(a, 1u, 0u, &c) != 0 || c != 1 || __builtin_addc(1u, 1u, c, &d) != 3 || d != 0) return 0;
    \\  if (__builtin_subcll(b, 1ull, 1ull, &e) != ~0ull || e != 1) return 0;
    \\  int r; long long s;
    \\  return __builtin_sadd_overflow(0x7fffffff, (int)b, &r) && r == -0x7fffffff - 1 && !__builtin_smulll_overflow(1ll << 40, (long long)b, &s) && s == 1ll << 40;
    \\}
    \\int places(char *p, unsigned long n) {
    \\  return __builtin_align_up(p + 1, 8) == p + 8 && __builtin_align_down(p + 9, 8) == p + 8 && !__builtin_is_aligned(p + 1, 2) && __builtin_align_up(n, 16) == 32;
    \\}
    \\int kinds(double x, double y) {
    \\  return __builtin_isinf_sign(x) == 1 && __builtin_isinf_sign(-x) == -1 && __builtin_isinf_sign(y) == 0 && __builtin_iszero(y - y) && !__builtin_iszero(y)
    \\    && __builtin_issubnormal(4.9e-324 * y) && !__builtin_issubnormal(y) && __builtin_finite(y) && !__builtin_finite(x);
    \\}
    \\_Alignas(8) char room[32];
    \\void __clear_cache(void *a, void *b) {}
    \\int main(void) {
    \\  __builtin___clear_cache(room, room + 4);
    \\  char zeros[3] = { 1, 1, 1 };
    \\  __builtin_bzero(zeros, 2);
    \\  if (zeros[0] || zeros[1] || !zeros[2] || __builtin_expect_with_probability(5, 1, 0.5) != 5 || __builtin_bswap64(1) != 1ull << 56) return 1;
    \\  if (!bits(0, 6, 1, 1)) return 2;
    \\  if (!carries(~0u, 1)) return 3;
    \\  return !places(room, 20) ? 4 : !kinds(__builtin_inf(), 1.0) ? 5 : 0;
    \\}
;

test "GNU C: bits, carries, alignments, kinds of numbers" {
    try t.runsIn(c_test.c17, small, &.{});
}

test "built-in functions of _Float16 and __float128; prefetch" {
    try t.runsIn(c_test.c17,
        \\_Static_assert(__builtin_fabsf16(-2.0f16) == 2, "");
        \\_Static_assert(__builtin_sqrtf16(4.0f16) == 2, "");
        \\_Static_assert(__builtin_huge_valf128() > 1, "");
        \\_Static_assert(sizeof(__builtin_nanf128("")) == 16, "");
        \\union q { __float128 f; unsigned long long w[2]; }; union h { _Float16 f; unsigned short w; };
        \\int halves(_Float16 a, _Float16 b) {
        \\  union h n = { __builtin_nanf16("") }, s = { __builtin_nansf16("") };
        \\  return __builtin_copysignf16(a, b) == -3 && __builtin_fabsf16(b) == 9 && __builtin_sqrtf16(__builtin_fabsf16(b)) == 3
        \\    && __builtin_inff16() == __builtin_huge_valf16() && __builtin_isinf(-__builtin_inff16()) && n.w == 0x7e00 && s.w == 0x7d00;
        \\}
        \\int quads(union q a, union q b) {
        \\  union q c = { __builtin_copysignf128(a.f, b.f) }, d = { __builtin_fabsf128(b.f) }, i = { -__builtin_inff128() }, n = { __builtin_nanf128("") };
        \\  return c.w[1] == (a.w[1] | 1ull << 63) && c.w[0] == a.w[0] && d.w[1] == b.w[1] << 1 >> 1 && d.w[0] == b.w[0] && i.w[1] == 0xffffull << 48 && n.w[1] == 0x7fff8ull << 44;
        \\}
        \\int main(void) {
        \\  int x[4] = { 1 };
        \\  __builtin_prefetch(x); __builtin_prefetch(x + 1, 1); __builtin_prefetch((const int *)x, 0, 3);
        \\  union q a = { .w = { 5, 0x3fff000000000000 } }, b = { .w = { 7, 0xc000000000000000 } };
        \\  return !halves(3, -9) ? 1 : !quads(a, b) ? 2 : 0;
        \\}
    , &.{});
    try t.refusedIn(c_test.c17, "void f(int *p) { __builtin_prefetch(p, 2); } int main(void) { return 0; }", "too large");
}

test "a function with many labels" {
    const gpa = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("int f(int x) {\n");
    for (0..600) |k| try text.writer.print("  if (x == {d}) goto l{d};\n", .{ k, k });
    for (0..600) |k| try text.writer.print("  l{d}: x += {d};\n", .{ k, k % 3 });
    try text.writer.writeAll("  return x; }\nint main(void) { return f(597) != 597 + 3; }");
    try t.runsIn(c_test.c17, text.written(), &.{});
}
