//! Tests of C in the front end of C++ (language.sig, rules.sig).

const std = @import("std");
const features = @import("features.sig");
const t = @import("run_test.sig");

pub const c17: features.Options = .{ .c = true, .standard = 17, .exceptions = false, .rtti = false };

fn runs(src: []const u8, notes: []const i32) !void {
    return t.runsIn(c17, src, notes);
}
fn refused(src: []const u8, part: []const u8) !void {
    return t.refusedIn(c17, src, part);
}

test "C: names, pointers and numbers" {
    try runs(
        \\struct class { int new; struct inner { int x; } in; };
        \\struct inner outside = { 5 };
        \\typedef struct node *node;
        \\struct node { node next; int this; };
        \\enum color { red, green = 5, blue };
        \\void *give(void *p) { return p; }
        \\int main(void) {
        \\  int delete = 3, *p = give(&delete);
        \\  const int c = 4;
        \\  struct class k = { 1, { 2 } };
        \\  struct node b = { 0, 7 }, a = { &b, 1 };
        \\  enum color x = 5;
        \\  char *s = "abc";
        \\  if (sizeof 'a' != sizeof(int) || sizeof(1 == 1) != sizeof(int) || sizeof(!p) != sizeof(int)) return 1;
        \\  if (*p != 3 || k.in.x != 2 || a.next->this != 7 || x != green || s[2] != 'c') return 2;
        \\  if (c + outside.x != 9 || (delete == 3) + (delete != 3) != 1) return 3;
        \\  _Bool f = 7;
        \\  f++;
        \\  return f != 1 || (1 ? p : (void *)0) != p;
        \\}
    , &.{});
    try refused("int f(int); int f(char *p) { return 0; } int main(void) { return 0; }", "with other parameters");
    try refused("struct S { int a; } s; int main(void) { int x = s; return x; }", "cannot be converted");
}

test "C: functions as pointers of other types" {
    try runs(
        \\typedef long (*other)(void *);
        \\static long step(unsigned i, void *p) { return i + *(int *)p; }
        \\static long by(void *f, int x) { return ((long (*)(unsigned, void *))f)(2, &x); }
        \\static void *last(int n, ...) { __builtin_va_list l; __builtin_va_start(l, n); void *p = __builtin_va_arg(l, void *); __builtin_va_end(l); return p; }
        \\static void *kept = (void *)step;
        \\int main(void) {
        \\  void *p = step, *q = (step), *r = &step;
        \\  other o = (other)step;
        \\  if (by(step, 5) != 7 || by(&step, 1) != 3 || p != q || q != r || p != kept) return 1;
        \\  return last(1, step) != p || (void *)o != p;
        \\}
    , &.{});
}

test "C: small enumerations, attributes for systems" {
    const src =
        \\enum __attribute__((packed)) a { a0, a1 = 200 };
        \\enum b { b0 = -1, b1 = 300 } __attribute__((packed));
        \\enum c { c0, c1 };
        \\struct s { enum a x; enum b y; char z; };
        \\struct __attribute__((scalar_storage_order("little-endian"))) t { int x; };
        \\__attribute__((optnone)) static int f(int x) { return x + 1; }
        \\__attribute__((internal_linkage)) int g(int x) { return x + 1; }
        \\__attribute__((patchable_function_entry(0, 0))) int h(int x) { return x + 1; }
        \\int main(void) {
        \\  struct s s = { a1, b0, 1 };
        \\  if (sizeof(enum a) != 1 || sizeof(enum b) != 2 || sizeof s != 6 || s.x != 200 || s.y != -1) return 1;
        \\  return h(g(f(1))) != 4 || sizeof(enum c) != @;
        \\}
    ;
    var buf: [src.len]u8 = undefined;
    for ("41", [_]bool{ false, true }) |size, short| {
        @memcpy(&buf, src);
        buf[std.mem.indexOfScalar(u8, src, '@').?] = size;
        var o = c17;
        o.short_enums = short;
        try t.runsIn(o, &buf, &.{});
    }
    try t.writes(c17, "__attribute__((symver(\"open@@V2\"))) int open_new(void) { return 2; } int main(void) { return 0; }", "\t.symver open_new, open@@V2\n");
    try refused("__attribute__((scalar_storage_order(\"big-endian\"))) struct s { int x; }; int main(void) { return 0; }", "other order of bytes");
    try refused("__attribute__((interrupt)) void f(int *p) { *p = 1; } int main(void) { return 0; }", "needs -mgeneral-regs-only");
    try refused("__attribute__((signal)) void f(void) { } int main(void) { return 0; }", "not supported on this processor");
}

test "C: small copies need no function" {
    try runs(
        \\void *memcpy(void *, const void *, unsigned long); void *memmove(void *, const void *, unsigned long);
        \\void *memset(void *, int, unsigned long);
        \\struct S { int a; char b[23]; long c; };
        \\int main(void) {
        \\  struct S x = { 1, "two", 3 }, y; char t[40] = "0123456789abcdefghijklmno"; double d; long bits = 0x4000000000000000;
        \\  int n = 0;
        \\  if (memcpy(&y, (n++, &x), sizeof x) != &y || n != 1 || y.a != 1 || y.b[2] != 'o' || y.c != 3) return 1;
        \\  memmove(t + 3, t, 17); if (t[2] != '2' || t[3] != '0' || t[19] != 'g' || t[20] != 'k') return 2;
        \\  memset(&x, 0, sizeof x); if (x.a || x.b[0] || x.c) return 3;
        \\  __builtin_memset(t, 7, 5); if (t[4] != 7 || t[5] != '2') return 4;
        \\  __builtin_memcpy(&d, &bits, sizeof d); return d != 2.0;
        \\}
    , &.{});
}

test "C: names of members are apart" {
    try runs(
        \\typedef int T; typedef struct S S;
        \\struct S { T T; T b; S *S; char c[sizeof(S *)]; };
        \\int main(void) { S s = { 1, 2, &s }; return s.S->T + s.S->b != 3 || sizeof s.c != sizeof(void *); }
    , &.{});
}

test "C: only conversions that nobody wrote are warned about" {
    try runs("struct S { int x; }; int main(void) { const char *s = \"a\"; struct S *q = (struct S *)s; return !q; }", &.{});
    try std.testing.expectEqual(0, t.warned());
    try runs("int main(void) { const char *s = \"a\"; char *q = s; return !q; }", &.{});
    try std.testing.expectEqual(1, t.warned());
}

test "C: pointers and numbers without a cast, sides without a value, strings without an end" {
    try runs(
        \\int sink;
        \\static void set(int x) { sink = x; }
        \\int main(void) {
        \\  char three[3] = "abc", *p = three;
        \\  struct { char name[4]; int n; } s = { "wxyz", 5 };
        \\  long n = p;
        \\  char *q = n;
        \\  if (q != p || n == 0 || p == 1) return 1;
        \\  sink ? (void)0 : set(4);
        \\  sink ? set(9) : 3;
        \\  return !(sink == 9 && sizeof three == 3 && three[2] == 'c' && s.name[3] == 'z' && s.n == 5);
        \\}
    , &.{});
    // The two conversions and the comparison.
    try std.testing.expectEqual(3, t.warned());
}

test "C: a function that ends without its result" {
    try runs(
        \\int seen; struct S { int a, b; };
        \\int plain(int n) { seen = n; }
        \\double real(int n) { if (n) return 2; seen++; }
        \\struct S pair(int n) { struct S s = { n, 2 }; if (n) return s; seen++; }
        \\int main(void) { plain(3); real(0); pair(0); return seen != 5 || real(1) != 2 || pair(4).a != 4; }
    , &.{});
}

test "C: functions whose parameters nobody said" {
    try runs(
        \\int add();
        \\double half();
        \\int (*later)();
        \\typedef int compare(const void *, const void *);
        \\int by(int (*f)(), int a, int b) { return f(a, b); }
        \\int sum(a, b, c, f)
        \\  char a; int b[]; float c;
        \\  int (*f)();
        \\{ float *at = &c; return a + b[1] + (int)(*at * 2) + f(1, 2) + (int)sizeof c; }
        \\static unsigned few(unsigned char x);
        \\static unsigned few(x) unsigned char x; { return x; }
        \\static int none() { return 7; }
        \\int main() {
        \\  int two[2] = { 3, 4 };
        \\  compare *c = 0;
        \\  int (*vague)() = c;
        \\  later = add;
        \\  if (add(2, 3) != 5 || (*later)(4, 5) != 9 || later((short)1, 'a') != 98 || by(add, 6, 7) != 13) return 1;
        \\  if (half(3.0) != 1.5 || half(1.0f) != 0.5) return 2;
        \\  if (sum(1, two, 1.5, add) != 1 + 4 + 3 + 3 + 4) return 3;
        \\  return few(258) != 2 || none() != 7 || vague != 0;
        \\}
        \\int add(int a, int b) { return a + b; }
        \\double half(double x) { return x / 2; }
    , &.{});
    try std.testing.expectEqual(0, t.warned());
    try refused("int f(void); int f(int a) { return a; } int main(void) { return 0; }", "with other parameters");
    try refused("int f(a) int b; { return 0; } int main(void) { return 0; }", "no parameter");
    try refused("int f(a, b); int main(void) { return 0; }", "only a definition");
    try refused("int main(void) { return later(1); }", "not declared");
    try t.refusedIn(.{ .c = true, .standard = 23, .exceptions = false, .rtti = false }, "int f(); int main(void) { return f(1); }", "");
}

test "C: before C99" {
    const c90: features.Options = .{ .c = true, .standard = 11, .old = .c90, .exceptions = false, .rtti = false };
    try t.runsIn(c90,
        \\#ifdef __STDC_VERSION__
        \\#error
        \\#endif
        \\static count = 1;
        \\nothing(x) { if (x) return; count++; }
        \\main() {
        \\  const c = 3;
        \\  register i;
        \\  for (i = 0; i < c; i++) nothing(i);
        \\  return count != 2 || later(4, 'a') != 101;
        \\}
        \\later(a, b) { return a + b; }
    , &.{});
}

test "C: definitions without a value" {
    try runs(
        \\int a; int a; int a = 4; int a;
        \\static int b[3]; extern int b[3];
        \\const int c; const int d = 6;
        \\int old();
        \\int old(int x) { return x + 1; }
        \\inline int in(void) { return 2; }
        \\extern inline int ex(void) { return 3; }
        \\int main(void) { return !(a == 4 && b[2] == 0 && c == 0 && d == 6 && old(1) == 2 && in() + ex() == 5); }
    , &.{});
    try refused("int a = 1; int a = 2; int main(void) { return a; }", "defined twice");
}

test "C: several functions of one name, and conditions on their arguments" {
    const kinds =
        \\#define over __attribute__((overloadable))
        \\typedef void nothing;
        \\static nothing over kind(...);
        \\static int over kind(int x) { return 1; }
        \\static int over kind(double x) { return 2; }
        \\static int over kind(const char *x) { return 3; }
        \\static int over kind(const void *x) { return 4; }
        \\static int over kind(double _Complex x);
        \\static int over kind(double _Complex x) { return 5; }
        \\int plain(int); int over plain(double x) { return 7; } int plain(int x) { return 6; }
        \\
    ;
    try runs(kinds ++
        \\#define when(c) __attribute__((enable_if(c, "no")))
        \\static int over size(int n) when(n > 0) { return 1; }
        \\static int over size(int n) { return 0; }
        \\static int over size(int n) when(n > 0) when(n < 10) { return 2; }
        \\int main(void) {
        \\  int n = 5; char c = 0; char *s = 0; double _Complex z = 1;
        \\  if (kind(n) != 1 || kind(c) != 1 || kind(1.5) != 2 || kind(s) != 3 || kind(&n) != 4 || kind(z) != 5) return 1;
        \\  if (plain(1) != 6 || plain(1.0) != 7 || sizeof(__typeof__(kind(1.5f))) != sizeof(int)) return 2;
        \\  return size(n) != 0 || size(20) != 1 || size(5) != 2 || size(-1) != 0;
        \\}
    , &.{});
    try refused("int f(int n) __attribute__((enable_if(n > 0, \"\"))); int main(void) { return f(-1); }", "cannot be called");
}

test "C: the bit where a member begins" {
    try runs(
        \\struct S { int a; struct { int b : 3, c : 4; char d[4]; } in; };
        \\_Static_assert(__builtin_bitoffsetof(struct S, in.d[1]) == 8 * __builtin_offsetof(struct S, in.d[1]), "");
        \\int main(void) { return __builtin_bitoffsetof(struct S, in.c) != 35 || __builtin_bitoffsetof(struct S, a) != 0; }
    , &.{});
}

test "C: designators" {
    try runs(
        \\struct P { int x, y; };
        \\struct Q { struct P p[3]; union { int i; float f; }; char name[4]; int last; };
        \\int t[] = { [3] = 30, 40, [1] = 10 };
        \\int r[8] = { [2 ... 4] = 7, 8 };
        \\struct Q g = { .last = 9, .p[1].y = 5, .p[1].x = 4, .i = 6, .name = "ab" };
        \\struct Q h = { 1, 2, 3, 4, 5, 6, 7, "xyz", 8 };
        \\struct P twice = { .x = 1, .x = 2, .y = 3 };
        \\int main(void) {
        \\  int n = 11;
        \\  struct Q l = { .p = { [2] = { .y = n } }, .last = n + 1 };
        \\  if (sizeof t != 5 * sizeof(int) || t[0] || t[1] != 10 || t[3] != 30 || t[4] != 40) return 1;
        \\  if (r[1] || r[2] != 7 || r[4] != 7 || r[5] != 8 || r[6]) return 2;
        \\  if (g.p[0].x || g.p[1].x != 4 || g.p[1].y != 5 || g.i != 6 || g.name[1] != 'b' || g.last != 9) return 3;
        \\  if (h.p[2].y != 6 || h.i != 7 || h.name[2] != 'z' || h.last != 8) return 4;
        \\  if (twice.x != 2 || twice.y != 3) return 5;
        \\  return l.p[2].y != 11 || l.p[2].x || l.last != 12 || l.i;
        \\}
    , &.{});
    // A value for several elements is computed once.
    try runs(
        \\struct P { int x, y; }; static int count; static int next(void) { return ++count; }
        \\static struct P pair(int n) { return (struct P){ n, next() }; }
        \\static int *const same[] = { [0 ... 6] = &count, [3] = 0 };
        \\int main(void) {
        \\  int a[20] = { [2 ... 15] = next(), [7] = 50, 51, [17 ... 18] = next() };
        \\  if (count != 2 || a[1] || a[2] != 1 || a[6] != 1 || a[7] != 50 || a[8] != 51 || a[9] != 1 || a[15] != 1 || a[16] || a[18] != 2) return 1;
        \\  char c[8] = { [0 ... 7] = next() + 256 }; struct P p[6] = { [1 ... 5] = pair(9) }, q[3] = { [0 ... 2] = { next(), 7 } };
        \\  if (c[0] != 3 || c[7] != 3 || p[0].x || p[1].y != 4 || p[5].x != 9 || p[5].y != 4 || q[2].x != 5 || q[2].y != 7) return 2;
        \\  int in[2][2] = { [0 ... 1] = { [0 ... 1] = next() } };
        \\  return in[0][0] != 6 || in[1][1] != 6 || same[2] != &count || same[3] || same[6] != &count;
        \\}
    , &.{});
    try refused("int f(void); int main(void) { struct { int a; } s[3] = { [0 ... 2].a = f() }; return s[1].a; }", "computed");
    try refused("int a[2] = { [2] = 1 }; int main(void) { return 0; }", "not in the array");
    try refused("struct { int a; } s = { .b = 1 }; int main(void) { return 0; }", "no member 'b'");
}

test "C: compound literals" {
    try runs(
        \\struct P { int x, y; };
        \\int *table = (int[]){ 1, 2, 3 };
        \\struct P whole = (struct P){ 4, 5 };
        \\struct P *there = &(struct P){ 6, 7 };
        \\static int sum(struct P *p) { return p->x + p->y; }
        \\static int by(struct P p) { return p.x * p.y; }
        \\int main(void) {
        \\  int *q = (int[4]){ 1, 2 };
        \\  q[3] = 5;
        \\  struct P *p = &(struct P){ .y = 8 };
        \\  p->x = 1;
        \\  for (int i = 0; i < 3; i++) if (sum(&(struct P){ i, 1 }) != i + 1) return 1;
        \\  if (table[2] != 3 || whole.y != 5 || there->x != 6 || q[1] != 2 || q[2] || q[3] != 5) return 2;
        \\  return sum(p) != 9 || by((struct P){ 3, 4 }) != 12;
        \\}
    , &.{});
}

test "C: a body for copies and the function itself" {
    try runs(
        \\extern inline __attribute__((gnu_inline)) int one(int a) { return a + 100; }
        \\int one(int a);
        \\int one(int a) { return a + 1; }
        \\inline int two(int a) { return a + 2; }
        \\extern int two(int a);
        \\inline int three(int a);
        \\int three(int a) { return a + 3; }
        \\static int four(int);
        \\inline int four(int a) { return a + 4; }
        \\int main(void) { return one(1) != 2 || two(1) != 3 || three(1) != 4 || four(1) != 5; }
    , &.{});
    try refused("inline int f(void) { return 1; } int f(void) { return 2; } int main(void) { return 0; }", "defined twice");
    try refused("int f(void) { return 1; } int f(void) { return 2; } int main(void) { return 0; }", "defined twice");
}

test "C: members that declare nothing" {
    const src =
        \\typedef struct { int a, b; } T;
        \\struct U { char c; union { int d; float e; }; };
        \\int;
    ;
    try t.runsIn(c17, src ++
        \\
        \\struct S { int first; T; struct U; struct V; int; };
        \\struct V { int x; };
        \\int main(void) { struct S s = { 7 }; return sizeof s != 4 || s.first != 7; }
    , &.{});
    var ms = c17;
    ms.ms_extensions = true;
    try t.runsIn(ms, src ++
        \\
        \\struct S { int first; T; struct U; };
        \\struct R { struct S; char last; };
        \\static struct S whole = { 1, { 2, 3 }, { 4, { 5 } } };
        \\static struct R named = { .b = 8, .d = 9, .last = 1 };
        \\_Static_assert(__builtin_offsetof(struct S, b) == 8 && __builtin_offsetof(struct R, d) == 16, "");
        \\int main(void) {
        \\  T t = { 10, 11 }; struct U u = { 12, { 13 } }; struct S *p = &whole; struct R r = named;
        \\  if (t.b != 11 || u.d != 13 || u.c != 12) return 1;
        \\  if (p->a != 2 || p->b != 3 || p->c != 4 || p->d != 5 || whole.first != 1) return 2;
        \\  p->b = 6; r.a = 7; r.d++;
        \\  return whole.b != 6 || r.a != 7 || r.b != 8 || r.d != 10 || r.last != 1 || named.d != 9;
        \\}
    , &.{});
}

test "C: arrays whose length is said later or never" {
    try runs(
        \\static const unsigned char tab[];
        \\static const int rows[][2];
        \\int never[];
        \\static struct Later later;
        \\static int sum(void) { return tab[2] + rows[1][1]; }
        \\static const unsigned char tab[] = { 1, 2, 3 };
        \\static const int rows[][2] = { { 1, 2 }, { 3, 4 } };
        \\struct Later { int x, y; };
        \\_Static_assert(sizeof tab == 3 && sizeof rows == 16, "");
        \\struct match { struct match *next; char name[]; };
        \\static struct match first = { .next = 0 };
        \\int main(void) {
        \\  struct match head = { .next = &first }, other = { &head, {} };
        \\  never[0] = 5;
        \\  return sum() != 7 || never[0] != 5 || later.y || head.next->next || other.next != &head;
        \\}
    , &.{});
    try refused("struct S { int n; char s[]; }; int main(void) { struct S x = { 1, \"abc\" }; return x.n; }", "without a length");
    try refused("struct S { int n; char s[]; }; struct T { struct S s; } x = { { 1, \"abc\" } }; int main(void) { return x.s.n; }", "without a length");
    try refused("int main(void) { int a[]; return 0; }", "length");
}

test "C: qualifiers of both, and what is left of a complex number" {
    try runs(
        \\#define CMPLX(x, y) ((union { _Complex double z; double xy[2]; }){ .xy = { (x), (y) } }.z)
        \\static double given(double x) { return x; }
        \\int main(void) {
        \\  static const int c = 1; static int v = 2; volatile int w = 3; int a[2] = { 4, 5 };
        \\  const int *p = v ? &c : &v;
        \\  const volatile int *q = v ? &c : &w;
        \\  _Static_assert(_Generic(1 ? &c : &v, const int *: 1, default: 0), "");
        \\  _Static_assert(_Generic(1 ? a : &c, const int *: 1, default: 0), "");
        \\  _Complex double z = CMPLX(3, 4), y = CMPLX(z, 5);
        \\  double d = z; int i = z;
        \\  return *p != 1 || *q != 1 || d != 3 || i != 3 || given(z) != 3 || __real__ y != 3 || __imag__ y != 5;
        \\}
    , &.{});
    try std.testing.expectEqual(0, t.warned());
}

test "C: _Generic" {
    try runs(
        \\#define kind(x) _Generic((x), int: 1, char *: 2, const char *: 3, double: 4, default: 5)
        \\int main(void) {
        \\  const int c = 1; const char *s = ""; char a[2];
        \\  return !(kind(c) == 1 && kind(a) == 2 && kind(s) == 3 && kind(1.0) == 4 && kind(1.0f) == 5 && kind('a') == 1);
        \\}
    , &.{});
}

test "C: a function as the operand of inline assembly" {
    try runs(
        \\int one(int); int one(int a);
        \\__attribute__((noinline)) int one(int a) { return a; }
        \\int main(void) { __asm__ volatile ("" :: "i" (one)); __asm__ volatile ("" :: "i" (&one), "r" (one)); return one(0); }
    , &.{});
}

test "C: elements of a vector of bool are assigned to" {
    try runs(
        \\typedef _Bool b4 __attribute__((ext_vector_type(4)));
        \\typedef _Bool b128 __attribute__((ext_vector_type(128)));
        \\int main(void) {
        \\  b4 r = { 1, 0, 1, 1 }; b128 m = { 1 }; int i = 99;
        \\  r[3] = r[1]; r[1] = 5;
        \\  if ((r[0] = 0) || !r[1] || !r[2] || r[3]) return 1;
        \\  m[++i] = 1; m[i + 1] = m[0]; m[0] ^= 1; m[7] |= 1;
        \\  return i != 100 || !m[100] || !m[101] || m[102] || m[0] || !m[7] || m[8];
        \\}
    , &.{});
    try refused("typedef _Bool b4 __attribute__((ext_vector_type(4))); int main(void) { const b4 r = { 1 }; r[0] = 0; return 0; }", "const");
}

test "C: static data is never code" {
    try runs(
        \\typedef unsigned long long word; typedef void (*call)(void);
        \\struct S { int a; char b[6]; long c; } s, t[4]; int f(void); char *name; call first = 0;
        \\const word u1 = (word)&s; word u2 = (word)(&first + 1), u3 = (word)f + 4 - 1; __INTPTR_TYPE__ u4 = 16 + (__INTPTR_TYPE__)t;
        \\struct T { word a, b; unsigned c; void *back; } u5 = { (word)&name, (word)&t[1] - 8, (unsigned)0, (void *)((word)&s + 4) };
        \\static struct S *made = &(struct S){ 1, "ab", 3 }; static int *some = (int[]){ 4, 5, 6 };
        \\static long apart = &t[3] - &t[1], bytes = (char *)&t[1].c - (char *)t, away = (word)&t[2] - (word)&t[1];
        \\static __SIZE_TYPE__ off = (__SIZE_TYPE__)&((struct S *)0)->b[2]; int sized[(__SIZE_TYPE__)&((struct S *)0)->b];
        \\static double inf = 1.0 / 0.0, third = 1.0 / 3; static const double pi = 3.25; static double two = pi * 2; static int big = 1e30;
        \\static _Bool there = &s; static int is = &s ? 3 : 4, no = !&s, same = &t[1] == t + 1; static const struct S fixed = { 7 }; static struct S copy = fixed;
        \\static struct { struct S in; int n; } holds = { (struct S){ 8 }, (int){ 9 } }; static _Complex double z = 1.0 + 2.0i;
        \\int f(void) { return 1; }
        \\int jump(int n) { static const int to[] = { &&a - &&a, &&b - &&a }; goto *(&&a + to[n]); a: return 5; b: return 6; }
        \\int main(void) {
        \\  if (u1 != (word)&s || u2 != (word)(&first + 1) || u3 != (word)f + 3 || u4 != (__INTPTR_TYPE__)t + 16) return 1;
        \\  if (u5.a != (word)&name || u5.b != (word)&t[1] - 8 || u5.c || u5.back != (char *)&s + 4) return 2;
        \\  if (made->a != 1 || made->b[1] != 'b' || made->c != 3 || some[2] != 6) return 3;
        \\  if (apart != 2 || bytes != sizeof(struct S) + 16 || away != sizeof(struct S) || off != 6 || sizeof sized != 16) return 4;
        \\  if (!(inf > 1e300) || third * 3 != 1 || two != 6.5 || big != 0x7fffffff) return 5;
        \\  if (!there || is != 3 || no || !same || copy.a != 7 || holds.in.a != 8 || holds.n != 9 || __imag__ z != 2) return 6;
        \\  return jump(0) != 5 || jump(1) != 6;
        \\}
    , &.{});
    try runs(
        \\static struct { int n; char text[70000]; } zeros = { 0 };
        \\int main(void) { return zeros.n || zeros.text[69999]; }
    , &.{});
    try runs(
        \\static int one;
        \\static struct E { char name[6]; short k; unsigned lo : 3, hi : 5; int *p; double d; } table[2100] = { { "abc", 1, 2, 3, 0, 1.5 }, [2].p = &table[1].name[0] == 0 ? 0 : &one, [2099] = { .hi = 9, .k = -2 } };
        \\int main(void) {
        \\  if (table[0].name[2] != 'c' || table[0].lo != 2 || table[0].hi != 3 || table[0].d != 1.5) return 1;
        \\  return table[2].p != &one || table[2099].hi != 9 || table[2099].k != -2 || table[2098].k;
        \\}
    , &.{});
    try runs(
        \\static unsigned short wide[3300] = { [0 ... 3298] = 3, 4 };
        \\int main(void) { return wide[0] != 3 || wide[3298] != 3 || wide[3299] != 4; }
    , &.{});
    try refused("int f(void); int x = f(); int main(void) { return x; }", "constant");
    try refused("int f(void); int main(void) { static int x = 1 + f(); return x; }", "constant");
    try refused("int y; int x = y; int main(void) { return x; }", "no constant");
    try refused("int y; unsigned x = (unsigned)(unsigned long)&y; int main(void) { return x; }", "constant");
    try refused("int y; char a[(unsigned long)&y]; int main(void) { return 0; }", "");
    try refused("int f(void); int x[40000] = { 1, f() }; int main(void) { return x[1]; }", "");
}

test "C: values for the array at the end of a static object" {
    try runs(
        \\struct S { short n; char s[]; };
        \\struct P { int n; const char *names[]; };
        \\static struct S text = { 3, "abc" };
        \\struct S other = { .s = { 1, 2, 3, 4, 5, 6, 7, 8, 9 }, .n = 9 };
        \\static const struct P list = { 2, { "one", "two", 0 } };
        \\int main(void) {
        \\  static struct S inner = { .s = "xy" };
        \\  if (sizeof text != 2 || text.n != 3 || text.s[2] != 'c' || text.s[3]) return 1;
        \\  if (other.n != 9 || other.s[0] != 1 || other.s[8] != 9) return 2;
        \\  return list.names[1][0] != 't' || list.names[2] || inner.n || inner.s[1] != 'y';
        \\}
    , &.{});
}

test "C: values behind a member that was named inside of another, and more than there is room for" {
    try runs(
        \\struct In { int a, b, c; };
        \\struct Out { int first; struct In in; int v[3]; struct In two[2]; int last; };
        \\static struct Out g = { .in.b = 1, 2, 3, 4, 5, .two[0].c = 6, 7, 8, 9, 10, .v[1] = 11 };
        \\int main(void) {
        \\  struct Out o = { .in.a = 1, .in.c = 3, .v[2] = 4, { 5 } };
        \\  if (g.in.a || g.in.b != 1 || g.in.c != 2 || g.v[0] != 3 || g.v[1] != 11 || g.v[2] != 5) return 1;
        \\  if (g.two[0].c != 6 || g.two[1].a != 7 || g.two[1].c != 9 || g.last != 10) return 2;
        \\  return o.in.a != 1 || o.in.b || o.in.c != 3 || o.v[2] != 4 || o.two[0].a != 5;
        \\}
    , &.{});
    try runs(
        \\int main(void) {
        \\  int a[2] = { 1, 2, 3, 4 }; struct { int x, y; } s = { 1, 2, 3 }; char t[2] = "abc";
        \\  return a[1] != 2 || s.y != 2 || t[1] != 'b' || sizeof t != 2;
        \\}
    , &.{});
    try std.testing.expectEqual(3, t.warned());
}

test "C: what is only a warning" {
    try runs(
        \\int one(int x) { return x; }
        \\int main(void) {
        \\  int i = 7, n = { 3, 4 }; long l = 5; void *v = &i; int (*f)() = one; int (*g)(int) = one;
        \\  int *p = &i; long *q = &l;
        \\  *v;
        \\  if (p == q || *(int *)(i ? p : q) != 7) return 1;
        \\  return n != 3 || f != g || '\d' != 'd' || "\."[0] != '.';
        \\}
    , &.{});
    try std.testing.expectEqual(6, t.warned());
}

test "C: types by the name of a mode" {
    try runs(
        \\typedef float _Complex big __attribute__((__mode__(__TC__)));
        \\typedef float _Complex two __attribute__((mode(DC)));
        \\typedef float quad __attribute__((mode(TF)));
        \\_Static_assert(sizeof(big) == 32 && sizeof(two) == 16 && sizeof(quad) == 16, "");
        \\int main(void) { two z = 3; return __real__ z != 3; }
    , &.{});
    try refused("typedef float bad __attribute__((mode(DC))); int main(void) { return 0; }", "does not fit");
}

test "C: sums that stop at the end, and shifts of two numbers" {
    try runs(
        \\typedef signed char c16 __attribute__((vector_size(16)));
        \\#define add __builtin_elementwise_add_sat
        \\#define sub __builtin_elementwise_sub_sat
        \\int main(void) {
        \\  int a = 0x7ffffff0; unsigned u = 5; signed char c = -100; unsigned short s = 0x8001, z = 0; long long q = -0x7fffffffffffffff;
        \\  if (add(a, 100) != 0x7fffffff || add(a, 1) != 0x7ffffff1 || sub(-a, a) != -0x7fffffff - 1 || sub(a, -100) != 0x7fffffff || add(-a, -3) != -a - 3) return 1;
        \\  if (sub(u, 7u) != 0 || sub(u, 3u) != 2 || add(u, 0xfffffffdu) != 0xffffffffu || add(u, 1u) != 6) return 2;
        \\  if (add(c, c) != -128 || sub(c, (signed char)100) != -128 || sub((signed char)100, c) != 127 || add(q, q) != -0x7fffffffffffffff - 1) return 3;
        \\  c16 v = { 100, -100, 3 }; v = add(v, v);
        \\  if (v[0] != 127 || v[1] != -128 || v[2] != 6) return 4;
        \\  if (__builtin_elementwise_fshl(s, z, (unsigned short)17) != 2 || __builtin_elementwise_fshl(z, s, (unsigned short)4) != 8 || __builtin_elementwise_fshr(s, z, (unsigned short)1) != 0x8000) return 5;
        \\  if (__builtin_elementwise_fshl(1u, 2u, 0u) != 1 || __builtin_elementwise_fshr(1u, 2u, 32u) != 2) return 6;
        \\  return __builtin_elementwise_clzg(s, z) != 0 || __builtin_elementwise_ctzg(z, s) != s || __builtin_elementwise_maxnum(1.5, 2.0) != 2;
        \\}
    , &.{});
}

test "C: enumerations count, shift and take part in every assignment" {
    try t.writes(c17,
        \\typedef enum { A = 1, B = 2, C = 4, big = 256 } many;
        \\typedef enum { minus = -1, none, one } sign;
        \\enum __attribute__((packed)) small { s0, s1, s2 };
        \\static many next(int c) { many q = A; switch (c) { case 1: q |= B; break; case 2: q |= big; break; default: q &= ~A; } return q; }
        \\int main(void) {
        \\  many q = A, *p = &q, a[3] = { A, B, C }, *r = a; sign s = one; enum small t = s0; _Atomic many m = A; volatile many w = C;
        \\  if (next(1) != 3 || next(2) != 257 || next(0) != 0) return 1;
        \\  q |= B; q += 1; q <<= 2; q ^= 1; q -= 2; q *= 3; q /= 5; q %= 7;
        \\  if (q != 2) return 2;
        \\  if (q++ != 2 || ++*p != 4 || q-- != 4 || --q != 2) return 3;
        \\  s -= 2; if (s != minus || s-- != -1 || s != -2 || s >= 0) return 4;
        \\  if (++t != s1 || t++ != 1 || t != s2 || sizeof t != 1 || (t += 255) != 1) return 5;
        \\  m |= C; if (m != 5 || m++ != 5 || ++m != 7) return 6;
        \\  w >>= 1; *r++ |= C; r[0]++; r[1] *= 2.5;
        \\  return w != 2 || a[0] != 5 || a[1] != 3 || a[2] != 10;
        \\}
    , &.{});
}

test "C for macOS: before and after main, and what the system may not have" {
    try t.runsOnApple(c17,
        \\void note(int);
        \\__attribute__((destructor)) static void last(void) { note(5); }
        \\__attribute__((destructor(200))) static void later(void) { note(7); }
        \\__attribute__((destructor(101))) static void latest(void) { note(8); }
        \\__attribute__((constructor)) static void third(void) { note(3); }
        \\__attribute__((constructor(200))) static void second(void) { note(2); }
        \\__attribute__((constructor(101))) static void first(void) { note(1); }
        \\int newer(void) __attribute__((availability(macos,introduced=10.15.4,deprecated=11)));
        \\int main(void) { note(4); return 0; }
    , &.{ 1, 2, 3, 4, 5, 7, 8 });
}
