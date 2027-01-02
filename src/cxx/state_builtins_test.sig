//! @zpm/cxx: state_builtins.sig and functions that are called as on another system.

const t = @import("run_test.sig");
const c17 = @import("c_test.sig").c17;

test "the kind of a float by its bits" {
    try t.runsIn(c17,
        \\static int kind(double x) { int r = 0;
        \\#define K(n) if (__builtin_isfpclass(x, 1 << n)) r |= 1 << n;
        \\  K(0) K(1) K(2) K(3) K(4) K(5) K(6) K(7) K(8) K(9)
        \\  return r; }
        \\static int small(float x) { return __builtin_isfpclass(x, 0x90) ? 1 : __builtin_isfpclass(x, 0x60) ? 2 : __builtin_isfpclass(x, 0x204) ? 3 : __builtin_isfpclass(x, 3) ? 4 : 5; }
        \\int main(void) {
        \\  double inf = __builtin_inf();
        \\  union { unsigned long long i; double d; } s = { 0x7ff0000000000001ull };
        \\  if (kind(-inf) != 4 || kind(-2.5) != 8 || kind(-4e-320) != 16 || kind(-0.0) != 32) return 1;
        \\  if (kind(0.0) != 64 || kind(4e-320) != 128 || kind(2.5) != 256 || kind(inf) != 512) return 2;
        \\  if (kind(__builtin_nan("")) != 2 || __builtin_issignaling(__builtin_nan("")) || __builtin_issignaling(1.0)) return 3;
        \\  if (small(1e-40f) != 1 || small(0) != 2 || small(-__builtin_inff()) != 3 || small(__builtin_nanf("")) != 4 || small(3) != 5) return 4;
        \\  return __builtin_issignaling(s.d) ? 0 : 5;
        \\}
    , &.{});
    try t.refusedIn(c17, "int f(double x) { return __builtin_isfpclass(x, 1024); }", "10 bits");
}

test "functions that are called as on another system" {
    try t.runsIn(c17,
        \\#ifdef __x86_64__
        \\#define ms __attribute__((ms_abi))
        \\struct two { long a, b; };
        \\struct big { long a, b, c; };
        \\ms static long six(int a, double b, long c, float d, int e, double f) { return a + 2 * (long)b + 3 * c + 4 * (long)d + 5 * e + 6 * (long)f; }
        \\ms static struct two swap(struct two x) { struct two r = { x.b, x.a }; return r; }
        \\ms static struct big make(long a, struct big x) { x.a += a; return x; }
        \\static long usual(long a, long b, long c, long d, long e, long f, long g) { return a - b + c - d + e - f + g; }
        \\ms static long through(long a, long b) { return usual(a, b, 3, 4, 5, 6, 7) + a; }
        \\static long apply(long (ms *f)(long, long)) { return f(10, 4); }
        \\ms long later(int);
        \\long later(int x) { return x + 1; }
        \\ms static double all(int n, ...) {
        \\  __builtin_ms_va_list ap, again;
        \\  double r = 0;
        \\  __builtin_ms_va_start(ap, n);
        \\  __builtin_ms_va_copy(again, ap);
        \\  for (int i = 0; i < n; i++) { r += __builtin_va_arg(ap, int); r += __builtin_va_arg(ap, double); }
        \\  if (__builtin_va_arg(ap, struct big).c != 9) r = -1000;
        \\  if (__builtin_va_arg(again, int) != 1) r = -2000;
        \\  __builtin_ms_va_end(again);
        \\  __builtin_ms_va_end(ap);
        \\  return r;
        \\}
        \\int main(void) {
        \\  if (six(1, 2, 3, 4, 5, 6) != 91) return 1;
        \\  struct two x = swap((struct two){ 1, 2 });
        \\  struct big y = make(5, (struct big){ 1, 2, 9 });
        \\  if (x.a != 2 || x.b != 1 || y.a != 6 || y.b != 2 || y.c != 9) return 2;
        \\  if (apply(through) != 10 - 4 + 3 - 4 + 5 - 6 + 7 + 10) return 3;
        \\  if (later(4) != 5) return 4;
        \\  return all(2, 1, 0.5, 3, 1.5, y) == 6 ? 0 : 5;
        \\}
        \\#else
        \\int __attribute__((ms_abi)) f(int x) { return x; }
        \\int main(void) { return f(0); }
        \\#endif
    , &.{});
    try t.refusedIn(c17, "__attribute__((ms_abi)) int f(int n, ...) { __builtin_va_list ap; __builtin_va_start(ap, n); return 0; }", "__builtin_ms_va_start");
    try t.refusedIn(c17, "int f(int n, ...) { __builtin_ms_va_list ap; __builtin_ms_va_start(ap, n); return 0; }", "'ms_abi'");
    try t.refusedIn(c17, "int f(int); __attribute__((ms_abi)) int f(int n) { return n; }", "without this way");
}

test "an attribute behind the name of a structure is one of what is declared" {
    try t.runsIn(c17,
        \\struct s { char v[40]; };
        \\struct s __attribute__((aligned(64))) x;
        \\struct s __attribute__((ms_abi)) f(struct s a) { a.v[0]++; return a; }
        \\struct s __attribute__((ms_abi)) (*p)(struct s) = f;
        \\struct __attribute__((aligned(32))) q { char v; };
        \\int main(void) {
        \\  if (_Alignof(x) != 64 || _Alignof(struct s) != 1 || _Alignof(struct q) != 32) return 1;
        \\  x.v[0] = 4;
        \\  return f(x).v[0] == 5 && p(x).v[0] == 5 && x.v[0] == 4 ? 0 : 2;
        \\}
    , &.{});
}

test "the places a function comes back to" {
    try t.writes(c17,
        \\long buf[5];
        \\__attribute__((noinline)) void out(void) { __builtin_longjmp(buf, 1); }
        \\int go(void) { int n = 1; if (__builtin_setjmp(buf) == 0) { n = 2; out(); } return n; }
        \\void *up(void) { return __builtin_return_address(1); }
        \\int main(void) { return 0; }
    , "\tmovq %rsp, 16(%rax)\n");
    try t.writes(c17, "int f(void) { return __builtin_flt_rounds(); } int main(void) { return 0; }", "\tfnstcw (%rax)\n");
    try t.refusedIn(c17, "long b[5]; void f(void) { __builtin_longjmp(b, 2); }", "is 1");
}
