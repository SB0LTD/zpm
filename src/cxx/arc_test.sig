//! Tests of ARC and of `__weak`: programs with a runtime of their own that counts, tells when an
//! object ends, and says at last how many are left.

const features = @import("features.sig");
const t = @import("run_test.sig");

const c: features.Options = .{ .c = true, .standard = 17, .objc = true, .blocks = true, .rtti = false, .arc = true };
const cxx: features.Options = .{ .objc = true, .blocks = true, .arc = true };
const by_hand: features.Options = .{ .c = true, .standard = 17, .objc = true, .blocks = true, .rtti = false, .weak = true };

/// Nothing in it is an object for the compiler, so that nothing is counted twice.
const runtime =
    \\#ifdef __cplusplus
    \\extern "C" {
    \\#endif
    \\void note(int);
    \\void *memmove(void *, const void *, unsigned long);
    \\void objc_msgSend(void);
    \\void *_NSConcreteStackBlock[32], *_NSConcreteGlobalBlock[32], *_NSConcreteMallocBlock[32];
    \\int __CFConstantStringClassReference[10];
    \\struct List { unsigned size, n; struct { const char *name, *type; void (*f)(void *, void *); } m[9]; };
    \\struct Info { unsigned flags, start, size, pad; const unsigned char *layout; const char *name; struct List *methods; void *protocols, *ivars; const unsigned char *weak; struct { unsigned size, n; struct { const char *name, *type; } p[4]; } *props; };
    \\struct C { struct C *isa, *super; void *cache, *none; struct Info *info; };
    \\struct O { struct C *isa; long count; };
    \\struct D { unsigned long reserved, size; void *rest[4]; };
    \\struct B { void *isa; int flags, count; void *invoke; struct D *d; };
    \\struct R { void *isa; struct R *forwarding; int flags, size; void (*keep)(void *, void *); void (*drop)(void *); };
    \\static char heap[16384] __attribute__((aligned(16))); static int used, live;
    \\static char *take(long n) { char *p = heap + used; used += (int)((n + 15) & ~15L); for (long i = 0; i < n; i++) p[i] = 0; live++; return p; }
    \\static int same(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == *b; }
    \\static void **weaks[64]; static int nweaks;
    \\static void *pool[256]; static int pooled;
    \\void *objc_retainBlock(void *p) {
    \\  struct B *b = (struct B *)p;
    \\  if (!b || b->isa == _NSConcreteGlobalBlock) return b;
    \\  if (b->isa == _NSConcreteMallocBlock) { b->count++; return b; }
    \\  struct B *n = (struct B *)take((long)b->d->size);
    \\  memmove(n, b, b->d->size);
    \\  n->isa = _NSConcreteMallocBlock; n->count = 1;
    \\  if (b->flags & (1 << 25)) ((void (*)(void *, void *))b->d->rest[0])(n, b);
    \\  return n;
    \\}
    \\static int isBlock(void *p) { void *k = *(void **)p; return k == _NSConcreteStackBlock || k == _NSConcreteGlobalBlock || k == _NSConcreteMallocBlock; }
    \\void *objc_retain(void *p) {
    \\  if (!p) return p;
    \\  if (isBlock(p)) { if (*(void **)p == _NSConcreteStackBlock) note(-1); ((struct B *)p)->count++; return p; }
    \\  ((struct O *)p)->count++;
    \\  return p;
    \\}
    \\void objc_release(void *p) {
    \\  if (!p) return;
    \\  if (isBlock(p)) {
    \\    struct B *b = (struct B *)p;
    \\    if (b->isa != _NSConcreteMallocBlock || --b->count) return;
    \\    if (b->flags & (1 << 25)) ((void (*)(void *))b->d->rest[1])(b);
    \\    live--;
    \\    return;
    \\  }
    \\  struct O *o = (struct O *)p;
    \\  if (o->count <= 0) note(-2);
    \\  if (--o->count) return;
    \\  for (int i = 0; i < nweaks; i++) if (weaks[i] && *weaks[i] == p) *weaks[i] = 0;
    \\  ((void (*)(void *, SEL))objc_msgSend)(p, @selector(dealloc));
    \\}
    \\static void ended(void *p) {
    \\  for (struct C *k = ((struct O *)p)->isa; k; k = k->super) {
    \\    struct List *l = k->info->methods;
    \\    if (l) for (unsigned i = 0; i < l->n; i++) if (same(l->m[i].name, ".cxx_destruct")) l->m[i].f(p, 0);
    \\  }
    \\  live--;
    \\}
    \\void *objc_autorelease(void *p) { if (p) pool[pooled++] = p; return p; }
    \\void *objc_autoreleaseReturnValue(void *p) { return objc_autorelease(p); }
    \\void *objc_retainAutoreleasedReturnValue(void *p) { return objc_retain(p); }
    \\void *objc_autoreleasePoolPush(void) { return (void *)(long)pooled; }
    \\void objc_autoreleasePoolPop(void *p) { while (pooled > (long)p) objc_release(pool[--pooled]); }
    \\void *objc_initWeak(void **at, void *p) { *at = p; if (p) weaks[nweaks++] = at; return p; }
    \\void objc_destroyWeak(void **at) { for (int i = 0; i < nweaks; i++) if (weaks[i] == at) weaks[i] = 0; }
    \\void *objc_storeWeak(void **at, void *p) { objc_destroyWeak(at); return objc_initWeak(at, p); }
    \\void *objc_loadWeakRetained(void **at) { return objc_retain(*at); }
    \\void *objc_loadWeak(void **at) { return objc_autorelease(objc_retain(*at)); }
    \\void objc_copyWeak(void **to, void **from) { objc_initWeak(to, *from); }
    \\void objc_moveWeak(void **to, void **from) { objc_initWeak(to, *from); objc_destroyWeak(from); *from = 0; }
    \\void objc_setProperty_nonatomic(void *o, SEL s, void *v, long at) { void **p = (void **)((char *)o + at); void *old = *p; *p = objc_retain(v); objc_release(old); }
    \\void _Block_object_dispose(const void *from, const int how) {
    \\  if (how != 8) { objc_release((void *)from); return; }
    \\  struct R *r = ((struct R *)from)->forwarding;
    \\  if (!(r->flags & 0xffff) || (--r->flags & 0xffff)) return;
    \\  if (r->flags & (1 << 25)) r->drop(r);
    \\  live--;
    \\}
    \\void _Block_object_assign(void *to, const void *from, const int how) {
    \\  if (how == 7) { *(void **)to = objc_retainBlock((void *)from); return; }
    \\  if (how == 3) { *(void **)to = objc_retain((void *)from); return; }
    \\  struct R *r = (struct R *)from;
    \\  if (r->forwarding == r && !(r->flags & 0xffff)) {
    \\    struct R *n = (struct R *)take(r->size);
    \\    memmove(n, r, r->size);
    \\    n->flags += 1; n->forwarding = n; r->forwarding = n;
    \\    if (r->flags & (1 << 25)) r->keep(n, r);
    \\  }
    \\  r->forwarding->flags++;
    \\  *(void **)to = r->forwarding;
    \\}
    \\#ifdef __cplusplus
    \\}
    \\#endif
    \\#if __has_feature(objc_arc)
    \\#define GIVE(T, p) (__bridge_transfer T)(void *)(p)
    \\#define PLAIN(p) (__bridge void *)(p)
    \\#else
    \\#define GIVE(T, p) (T)(void *)(p)
    \\#define PLAIN(p) (void *)(p)
    \\#endif
    \\__attribute__((objc_root_class)) @interface Root { Class isa; long count; }
    \\+ (id)alloc;
    \\+ (Class)class;
    \\- (id)init;
    \\- (void)dealloc;
    \\#if !__has_feature(objc_arc)
    \\- (void)release;
    \\#endif
    \\@end
    \\@implementation Root
    \\+ (id)alloc { struct C *k = (struct C *)PLAIN(self); struct O *o = (struct O *)take(k->info->size); o->isa = k; o->count = 1; return GIVE(id, o); }
    \\+ (Class)class { return self; }
    \\- (id)init { return self; }
    \\- (void)dealloc { ended(PLAIN(self)); }
    \\#if !__has_feature(objc_arc)
    \\- (void)release { objc_release(self); }
    \\#endif
    \\@end
    \\@interface Thing : Root { int n; }
    \\- (id)initWithN:(int)k;
    \\- (int)n;
    \\+ (Thing *)newThing;
    \\@end
    \\@implementation Thing
    \\- (id)initWithN:(int)k { self = [super init]; if (self) n = k; return self; }
    \\- (int)n { return n; }
    \\+ (Thing *)newThing { return [[Thing alloc] initWithN:4]; }
    \\#if __has_feature(objc_arc)
    \\- (void)dealloc { note(n); }
    \\#else
    \\- (void)dealloc { note(n); [super dealloc]; }
    \\#endif
    \\@end
    \\
;

fn runs(o: features.Options, comptime src: []const u8, notes: []const i32) !void {
    return t.runsOnApple(o, runtime ++ src, notes);
}
fn refused(o: features.Options, comptime src: []const u8, part: []const u8) !void {
    return t.refusedOnApple(o, runtime ++ src, part);
}

test "ARC: variables, results and values nobody wants" {
    const src =
        \\static Thing *make(int n) { Thing *t = [[Thing alloc] initWithN:n]; return t; }
        \\static Thing *pass(Thing *t) { return t; }
        \\int main(void) {
        \\  @autoreleasepool {
        \\    { Thing *a = [[Thing alloc] initWithN:1]; Thing *b = a; a = 0; note(50); }
        \\    { Thing *d = make(2); note(51); }
        \\    note(52);
        \\    [[Thing alloc] initWithN:3];
        \\    note(53);
        \\    { Thing *x = [Thing newThing]; note(62); }
        \\    { void *raw = (__bridge_retained void *)[[Thing alloc] initWithN:6]; note(61); Thing *back = (__bridge_transfer Thing *)raw; back = 0; note(63); }
        \\  }
        \\  @autoreleasepool { Thing *a = pass([[Thing alloc] initWithN:7]); note(a ? [a n] : 0); }
        \\  for (int i = 0; i < 2; i++) { Thing *a = [[Thing alloc] initWithN:i]; if (i) break; }
        \\  note(live);
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 50, 1, 51, 52, 3, 53, 62, 4, 61, 6, 63, 2, 7, 7, 0, 1, 0 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

const node =
    \\@interface Node : Root
    \\@property (nonatomic, strong) Node *child;
    \\@property (nonatomic, weak) Node *parent;
    \\@property (nonatomic) int n;
    \\@end
    \\@implementation Node
    \\- (void)dealloc { note(_n); }
    \\@end
    \\
;

test "ARC: properties, weak variables and the end of an object" {
    const src = node ++
        \\int main(void) {
        \\  @autoreleasepool {
        \\    Node *p = [[Node alloc] init]; p.n = 1;
        \\    Node *k = [[Node alloc] init]; k.n = 2;
        \\    p.child = k; k.parent = p;
        \\    __weak Node *w = k;
        \\    @autoreleasepool { note(k.parent == p); }
        \\    k = 0;
        \\    note(w.n);
        \\    p = 0;
        \\    note(w == 0);
        \\  }
        \\  note(live);
        \\  struct Info *i = ((struct C *)(__bridge void *)[Node class])->info;
        \\  note(i->flags); note(i->layout[0]); note(i->layout[1]); note(i->weak[0]); note(i->weak[1]);
        \\  note(same(i->props->p[0].type, "T@\"Node\",&,N,V_child")); note(same(i->props->p[1].type, "T@\"Node\",W,N,V_parent"));
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 1, 2, 1, 2, 1, 0, 0x184, 0x01, 0, 0x11, 0, 1, 1 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "ARC: blocks and what they keep" {
    const src =
        \\typedef int (^Get)(void);
        \\static Get getter(Thing *t) { return ^{ return [t n]; }; }
        \\int main(void) {
        \\  @autoreleasepool {
        \\    Get g;
        \\    { Thing *t = [[Thing alloc] initWithN:7]; g = getter(t); }
        \\    note(g());
        \\  }
        \\  note(live);
        \\  { __block Thing *b = [[Thing alloc] initWithN:8]; void (^set)(void) = ^{ b = 0; note(60); }; set(); }
        \\  note(live);
        \\  { __block Thing *b = [[Thing alloc] initWithN:9]; note([b n]); }
        \\  {
        \\    Thing *t = [[Thing alloc] initWithN:10]; __weak Thing *w = t;
        \\    Get f = ^{ Thing *s = w; return s ? 1 : 0; };
        \\    note(f()); t = 0; note(f());
        \\  }
        \\  note(live);
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 7, 7, 0, 8, 60, 0, 9, 9, 1, 10, 0, 0 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "ARC: results through addresses" {
    const src =
        \\static void fail(Thing **out) { *out = [[Thing alloc] initWithN:5]; }
        \\static int maybe(Thing **out) { if (out) *out = 0; return out != 0; }
        \\int main(void) {
        \\  @autoreleasepool {
        \\    Thing *e = 0;
        \\    fail(&e);
        \\    note([e n]);
        \\    note(maybe(&e)); note(e == 0); note(maybe(0));
        \\    note(70);
        \\  }
        \\  note(live);
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 5, 1, 1, 0, 70, 5, 0 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "ARC: exceptions and members of C++" {
    try runs(c,
        \\static void fall(Thing *t) { Thing *mine = [[Thing alloc] initWithN:20]; @throw t; }
        \\int main(void) {
        \\  @autoreleasepool {
        \\    Thing *x = [[Thing alloc] initWithN:3];
        \\    @try { fall(x); } @catch (Thing *t) { note([t n]); }
        \\    note(80);
        \\  }
        \\  note(live);
        \\  return 0;
        \\}
    , &.{ 20, 3, 80, 3, 0 });
    try runs(cxx,
        \\struct Pair { Thing *a; __weak Thing *b; };
        \\int main() {
        \\  Thing *x = [[Thing alloc] initWithN:3];
        \\  {
        \\    Pair p{x, x}; Pair q = p; Pair r; r = q;
        \\    x = nullptr;
        \\    note(r.a == q.b); note(__is_trivially_copyable(Pair));
        \\  }
        \\  note(live);
        \\  Pair *h = new Pair{[[Thing alloc] initWithN:4], nullptr};
        \\  note(81);
        \\  delete h;
        \\  note(live);
        \\  return 0;
        \\}
    , &.{ 1, 0, 3, 0, 81, 4, 0 });
}

test "weak variables without ARC" {
    try runs(by_hand,
        \\@interface Held : Root { @public __weak Thing *it; } @end
        \\@implementation Held @end
        \\int main(void) {
        \\  Thing *t = [[Thing alloc] initWithN:2];
        \\  Held *h = [[Held alloc] init];
        \\  __weak Thing *w = t; h->it = t;
        \\  @autoreleasepool { note(w == t); note(h->it == t); }
        \\  [t release];
        \\  note(w == 0); note(h->it == 0);
        \\  [h release];
        \\  note(live);
        \\  note(((struct C *)[Held class])->info->flags);
        \\  return 0;
        \\}
    , &.{ 1, 1, 2, 1, 1, 0, 0x304 });
}

test "ARC: what is refused" {
    try refused(c, "int main(void) { Thing *t = 0; [t release]; return 0; }", "does not send 'release'");
    try refused(c, "int main(void) { Thing *t = 0; [(id)t nothing]; return 0; }", "ARC has to know it");
    try refused(c, "struct S { Thing *t; }; int main(void) { return 0; }", "__unsafe_unretained");
    try refused(c, "@interface A : Root @end @implementation A - (void)go { self = 0; } @end int main(void) { return 0; }", "'self'");
    try refused(c, "@interface A : Root @property (nonatomic) Thing *newOne; @end @implementation A @end int main(void) { return 0; }", "ns_returns_not_retained");
    try refused(c, "static void f(__weak Thing **p) {} int main(void) { Thing *t = 0; f(&t); return 0; }", "");
}
