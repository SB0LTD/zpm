//! Tests of blocks: programs with a small runtime of their own, which does what the library does.

const features = @import("features.sig");
const t = @import("run_test.sig");

const c: features.Options = .{ .c = true, .standard = 17, .blocks = true, .exceptions = false, .rtti = false };
const cxx: features.Options = .{ .blocks = true };

/// Copies go to memory that is taken once; `live` counts them.
const runtime =
    \\#ifdef __cplusplus
    \\extern "C" {
    \\#endif
    \\void note(int);
    \\void *memmove(void *, const void *, unsigned long);
    \\void *_NSConcreteStackBlock[32]; void *_NSConcreteGlobalBlock[32]; void *_NSConcreteMallocBlock[32];
    \\struct D { unsigned long reserved, size; void *rest[4]; };
    \\struct B { void *isa; int flags, count; void (*invoke)(void *, ...); struct D *d; };
    \\struct R { void *isa; struct R *forwarding; int flags, size; };
    \\static char heap[4096] __attribute__((aligned(16))); static int used, live;
    \\static void *take(int n) { void *p = heap + used; used += (n + 15) & ~15; live++; return p; }
    \\void *_Block_copy(const void *from) {
    \\  struct B *b = (struct B *)from;
    \\  if (!b || b->isa == _NSConcreteGlobalBlock) return b;
    \\  if (b->isa == _NSConcreteMallocBlock) { b->count++; return b; }
    \\  struct B *n = (struct B *)take((int)b->d->size);
    \\  memmove(n, b, b->d->size);
    \\  n->isa = _NSConcreteMallocBlock; n->count = 1;
    \\  if (b->flags & (1 << 25)) ((void (*)(void *, void *))b->d->rest[0])(n, b);
    \\  return n;
    \\}
    \\void _Block_release(const void *from) {
    \\  struct B *b = (struct B *)from;
    \\  if (!b || b->isa != _NSConcreteMallocBlock || --b->count) return;
    \\  if (b->flags & (1 << 25)) ((void (*)(void *))b->d->rest[1])(b);
    \\  live--;
    \\}
    \\void _Block_object_assign(void *to, const void *from, const int how) {
    \\  if (how == 7) { *(void **)to = _Block_copy(from); return; }
    \\  struct R *r = (struct R *)from;
    \\  if (r->forwarding == r) {
    \\    if (r->flags) { r->flags++; *(void **)to = r; return; }
    \\    struct R *n = (struct R *)take(r->size);
    \\    memmove(n, r, r->size);
    \\    n->flags = 2; n->forwarding = n; r->forwarding = n;
    \\    *(void **)to = n;
    \\    return;
    \\  }
    \\  r->forwarding->flags++;
    \\  *(void **)to = r->forwarding;
    \\}
    \\void _Block_object_dispose(const void *from, const int how) {
    \\  if (how == 7) { _Block_release(from); return; }
    \\  struct R *r = ((struct R *)from)->forwarding;
    \\  if (r->flags && --r->flags == 0) live--;
    \\}
    \\#ifdef __cplusplus
    \\}
    \\#endif
    \\
;

fn runs(o: features.Options, comptime src: []const u8, notes: []const i32) !void {
    return t.runsIn(o, runtime ++ src, notes);
}

test "blocks: captures, results and types" {
    try runs(c,
        \\typedef int (^Op)(int, int);
        \\struct Big { long a[5]; };
        \\static int twice(Op o, int x) { return o(x, x) + o(1, 2); }
        \\static Op always = ^(int a, int b) { return a * b; };
        \\int main(void) {
        \\  int k = 10;
        \\  const char *s = "ab";
        \\  Op add = ^(int a, int b) { return a + b + k; };
        \\  k = 0;
        \\  if (twice(add, 3) != 29 || twice(always, 4) != 18) return 1;
        \\  struct Big (^big)(long) = ^(long x) { struct Big b = { { x, 2, 3, 4, s[1] } }; return b; };
        \\  if (big(7).a[0] != 7 || big(1).a[4] != 'b') return 2;
        \\  char (^typed)(void) = ^char { return 'x'; };
        \\  if (typed() != 'x' || ^{ return 5; }() != 5) return 3;
        \\  if (((struct B *)add)->isa != _NSConcreteStackBlock || ((struct B *)always)->isa != _NSConcreteGlobalBlock) return 4;
        \\  void *any = add;
        \\  Op back = any;
        \\  return back(1, 1) != 12 || !add || (1 ? add : 0) != add;
        \\}
    , &.{});
    try t.refusedIn(c, "int main(void) { int a[2]; ^{ return a[0]; }; return 0; }", "cannot capture the array");
    try t.refusedIn(c, "int main(void) { int a = 1; ^{ a = 2; }; return a; }", "");
    try t.refusedIn(.{ .c = true, .standard = 17 }, "int main(void) { ^{ }; return 0; }", "blocks are switched off");
}

test "blocks: __block variables move with the first copy" {
    try runs(c,
        \\typedef int (^Next)(void);
        \\static Next counter(int from) {
        \\  __block int n = from;
        \\  n++;
        \\  Next r = _Block_copy(^{ return n++; });
        \\  n += 100;
        \\  return r;
        \\}
        \\int main(void) {
        \\  Next a = counter(1), b = counter(50);
        \\  if (live != 4) return 1;
        \\  note(a()); note(a()); note(b());
        \\  _Block_release(a); _Block_release(b);
        \\  if (live) return 2;
        \\  {
        \\  int __block sum = 0;
        \\  void (^add)(int) = ^(int x) { sum += x; };
        \\  void (^outer)(void) = ^{ add(3); ^{ sum *= 2; }(); };
        \\  outer();
        \\  void (^kept)(void) = _Block_copy(outer);
        \\  kept();
        \\  note(sum);
        \\  _Block_release(kept);
        \\  }
        \\  for (int i = 0; i < 3; i++) { __block int k = i; Next f = _Block_copy(^{ return ++k; }); f(); note(k); _Block_release(f); }
        \\  return live;
        \\}
    , &.{ 102, 103, 151, 18, 1, 2, 3 });
}

test "blocks: objects of C++" {
    try runs(cxx,
        \\struct S { int v; S(int v) : v(v) { note(v); } S(const S &o) : v(o.v + 1) { note(100 + v); } ~S() { note(-v); } };
        \\struct H {
        \\  int m = 4;
        \\  int go() { int (^f)() = ^{ return m + 1; }; return f(); }
        \\};
        \\int main() {
        \\  {
        \\    S s(1);
        \\    int (^f)() = ^{ return s.v; };
        \\    note(f());
        \\    int (^g)() = (int (^)())_Block_copy(f);
        \\    note(g());
        \\    _Block_release(g);
        \\  }
        \\  int n = 1;
        \\  int &r = n;
        \\  int (^h)() = ^{ return r; };
        \\  n = 9;
        \\  return h() != 9 || H().go() != 5 || live;
        \\}
    , &.{ 1, 102, 2, 103, 3, -3, -2, -1 });
}

test "blocks: what the library reads" {
    // The signature: result, all bytes, the block, then the arguments with their places.
    try runs(c,
        \\static int same(const char *a, const char *b) { while (*a && *a == *b) a++, b++; return *a == *b; }
        \\struct P { double x; char c; };
        \\int main(void) {
        \\  struct B *b = (struct B *)^(char x, struct P *p, const char *s, void (^f)(void)) { return 1.0f; };
        \\  if (b->flags != (1 << 30 | 1 << 28) || b->d->size != 32) return 1;
        \\#ifdef __APPLE__
        \\  if (!same((char *)b->d->rest[0], "f36@?0c8^{P=dc}12r*20@?<v@?>28")) return 2;
        \\#else
        \\  if (!same((char *)b->d->rest[0], "f36@?0c8^{P=dc}12r*20@?28")) return 2;
        \\#endif
        \\  int k = 1;
        \\  struct B *q = (struct B *)^{ return k; };
        \\  return q->d->size != 40 || !same((char *)q->d->rest[0], "i8@?0") || q->flags != 1 << 30;
        \\}
    , &.{});
}
