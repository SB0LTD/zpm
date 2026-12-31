//! Tests of Objective-C: programs with a few classes of their own. The test machine sends the
//! messages, from the data that objc_data.sig writes; the rest of the runtime is in the source.

const features = @import("features.sig");
const t = @import("run_test.sig");

const c: features.Options = .{ .c = true, .standard = 17, .objc = true, .blocks = true, .rtti = false };
const cxx: features.Options = .{ .objc = true, .blocks = true };

const runtime =
    \\#ifdef __cplusplus
    \\extern "C" {
    \\#endif
    \\void note(int);
    \\void *memmove(void *, const void *, unsigned long);
    \\static char heap[8192] __attribute__((aligned(16))); static int used;
    \\static void *take(long n) { char *p = heap + used; used += (int)((n + 15) & ~15L); for (long i = 0; i < n; i++) p[i] = 0; return p; }
    \\void *objc_autoreleasePoolPush(void) { note(900); return heap; }
    \\void objc_autoreleasePoolPop(void *p) { note(p == heap ? 901 : -1); }
    \\int objc_sync_enter(id o) { note(910); return 0; }
    \\int objc_sync_exit(id o) { note(911); return 0; }
    \\void objc_enumerationMutation(id o) { note(920); }
    \\id objc_getProperty(id o, SEL s, long at, signed char atomic) { note(930); return *(id *)((char *)o + at); }
    \\void objc_setProperty_atomic(id o, SEL s, id v, long at) { note(931); *(id *)((char *)o + at) = v; }
    \\void objc_setProperty_nonatomic(id o, SEL s, id v, long at) { note(932); *(id *)((char *)o + at) = v; }
    \\void objc_setProperty_nonatomic_copy(id o, SEL s, id v, long at) { note(933); *(id *)((char *)o + at) = v; }
    \\void objc_copyStruct(void *to, const void *from, long n, signed char atomic, signed char strong) { note(934); memmove(to, from, n); }
    \\int __CFConstantStringClassReference[10];
    \\#ifdef __cplusplus
    \\}
    \\#endif
    \\static int same(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == *b; }
    \\__attribute__((objc_root_class)) @interface Root { Class isa; }
    \\+ (id)alloc;
    \\+ (Class)class;
    \\- (id)init;
    \\- (Class)class;
    \\@end
    \\@implementation Root
    \\+ (id)alloc { unsigned *ro = (unsigned *)((long *)self)[4]; Root *r = (Root *)take(ro[2]); r->isa = self; return r; }
    \\+ (Class)class { return self; }
    \\- (id)init { return self; }
    \\- (Class)class { return isa; }
    \\@end
    \\
;

fn runs(o: features.Options, comptime src: []const u8, notes: []const i32) !void {
    return t.runsOnApple(o, runtime ++ src, notes);
}
fn refused(o: features.Options, comptime src: []const u8, part: []const u8) !void {
    return t.refusedOnApple(o, runtime ++ src, part);
}

const shapes =
    \\@interface Point : Root { @public int x; @private int y; }
    \\- (id)initWithX:(int)a y:(int)b;
    \\- (int)sum;
    \\+ (int)count;
    \\- (void)add:(int)n, ...;
    \\@end
    \\static int made;
    \\@implementation Point
    \\- (id)initWithX:(int)a y:(int)b { if ((self = [super init])) { x = a; self->y = b; made++; } return self; }
    \\- (int)sum { return x + y; }
    \\+ (int)count { return made; }
    \\- (void)add:(int)n, ... { x += n; }
    \\@end
    \\@interface Point3 : Point { double z; }
    \\@end
    \\@implementation Point3
    \\- (id)initWithX:(int)a y:(int)b { self = [super initWithX:a y:b]; z = 1.5; return self; }
    \\- (int)sum { return [super sum] + (int)(z * 2); }
    \\+ (int)count { return [super count] * 100; }
    \\@end
    \\
;

test "objects, messages, super and nil" {
    const src = shapes ++
        \\int main(void) {
        \\  Point *p = [[Point alloc] initWithX:3 y:4];
        \\  note([p sum]);
        \\  [p add:5, 1, 2.0];
        \\  note(p->x);
        \\  Point3 *q = [[Point3 alloc] initWithX:1 y:2];
        \\  note([q sum]);
        \\  p = q;
        \\  note([p sum]);
        \\  note([Point count]); note([Point3 count]);
        \\  id any = q;
        \\  note([any sum]);
        \\  Point *n = nil_();
        \\  note([n sum]);
        \\  return 0;
        \\}
    ;
    const all = "static id nil_(void) { return 0; }\n" ++ src;
    const notes = [_]i32{ 7, 8, 6, 6, 2, 200, 6, 0 };
    try runs(c, all, &notes);
    try runs(cxx, all, &notes);
}

test "large and small results" {
    try runs(c,
        \\struct Big { long a[6]; }; struct Two { double x, y; };
        \\@interface R : Root
        \\- (struct Big)big:(int)n; - (struct Two)two; - (float)f:(float)x; - (long double)l;
        \\@end
        \\@implementation R
        \\- (struct Big)big:(int)n { struct Big b = { { n, 2, 3, 4, 5, 6 } }; return b; }
        \\- (struct Two)two { return (struct Two){ 1.5, 2.5 }; }
        \\- (float)f:(float)x { return x * 2; }
        \\- (long double)l { return 7; }
        \\@end
        \\@interface S : R @end
        \\@implementation S
        \\- (struct Big)big:(int)n { struct Big b = [super big:n + 1]; b.a[1] = 9; return b; }
        \\@end
        \\int main(void) {
        \\  R *r = [[R alloc] init]; S *s = [[S alloc] init]; R *no = 0;
        \\  note((int)[r big:7].a[0]); note((int)[s big:7].a[0]); note((int)[s big:7].a[1]);
        \\  note((int)([r two].x + [r two].y)); note((int)[r f:4]);
        \\  note((int)[no big:7].a[5]); note((int)[no two].y);
        \\  return 0;
        \\}
    , &.{ 7, 8, 9, 4, 8, 0, 0 });
}

test "properties and dot syntax" {
    const src =
        \\@interface Box : Root
        \\@property (nonatomic) int width;
        \\@property (nonatomic, retain) Box *inner;
        \\@property (copy, nonatomic) id text;
        \\@property (retain) id any;
        \\@property (readonly, getter=isWide) int wide;
        \\@property (class, readonly) int limit;
        \\@property (nonatomic) int counted;
        \\@end
        \\@implementation Box
        \\@synthesize width = w;
        \\@dynamic counted;
        \\- (int)counted { note(1); return w; }
        \\- (void)setCounted:(int)n { note(2); w = n; }
        \\- (int)isWide { return w > 10; }
        \\+ (int)limit { return 77; }
        \\- (int)direct { return w + (_inner != 0); }
        \\@end
        \\int main(void) {
        \\  Box *b = [[Box alloc] init];
        \\  b.width = 5;
        \\  note(b.width);
        \\  b.width += 6;
        \\  note(b.width++); note(++b.width); note(b.isWide);
        \\  b.inner = [[Box alloc] init];
        \\  b.inner.width = 40;
        \\  note(b.inner.width); note([b direct]);
        \\  b.text = b; b.any = b; note(b.any == b);
        \\  note(Box.limit);
        \\  b.counted = 3; note(b.counted);
        \\  int k = b.width = 9; note(k);
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 5, 11, 13, 1, 932, 40, 14, 933, 931, 930, 1, 77, 2, 1, 3, 9 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "categories, extensions, protocols and selectors" {
    try runs(c, shapes ++
        \\@protocol Named
        \\- (int)name;
        \\@optional
        \\- (int)other;
        \\@end
        \\@interface Point (More) <Named>
        \\- (int)twice;
        \\+ (int)zero;
        \\@end
        \\@implementation Point (More)
        \\- (int)twice { return 2 * [self sum]; }
        \\- (int)name { return x; }
        \\+ (int)zero { return 5; }
        \\@end
        \\@interface Hidden : Root <Named> @end
        \\@interface Hidden () { int secret; }
        \\- (void)set;
        \\@end
        \\@implementation Hidden
        \\- (void)set { secret = 6; }
        \\- (int)name { [self set]; return secret; }
        \\@end
        \\struct Proto { void *isa; const char *name; };
        \\int main(void) {
        \\  Point *p = [[Point alloc] initWithX:3 y:4];
        \\  note([p twice]); note([Point zero]);
        \\  id<Named> n = p; note([n name]);
        \\  n = [[Hidden alloc] init]; note([n name]);
        \\  SEL s = @selector(initWithX:y:);
        \\  note(same((const char *)s, "initWithX:y:"));
        \\  note(same(((struct Proto *)@protocol(Named))->name, "Named"));
        \\  return 0;
        \\}
    , &.{ 14, 5, 3, 6, 1, 1 });
}

test "what the runtime reads" {
    try runs(c,
        \\@interface T : Root { char c; T *next; unsigned bits : 3; }
        \\@property (nonatomic, copy) T *link;
        \\@property (readonly) int n;
        \\- (void)go:(int)a with:(const char *)b;
        \\@end
        \\@implementation T
        \\- (void)go:(int)a with:(const char *)b {}
        \\@end
        \\struct List { unsigned size, n; struct { const char *name, *type; void *f; } m[4]; };
        \\struct Ivars { unsigned size, n; struct { void *at; const char *name, *type; unsigned align, size; } v[8]; };
        \\struct Props { unsigned size, n; struct { const char *name, *type; } p[4]; };
        \\struct Info { unsigned flags, start, size, pad; void *layout; const char *name; struct List *methods; void *protocols; struct Ivars *ivars; void *weak; struct Props *props; };
        \\struct C { struct C *isa, *super; void *cache, *none; struct Info *info; };
        \\int main(void) {
        \\  struct C *k = (struct C *)[T class];
        \\  struct Info *i = k->info;
        \\  note(i->flags); note(i->start); note(same(i->name, "T"));
        \\  note(i->methods->size); note(same(i->methods->m[0].type, "v28@0:8i16r*20"));
        \\  note(i->ivars->n); note(i->ivars->size);
        \\  note(same(i->ivars->v[1].type, "@\"T\"")); note(same(i->ivars->v[2].type, "b3"));
        \\  note(same(i->props->p[0].type, "T@\"T\",C,N,V_link")); note(same(i->props->p[1].type, "Ti,R,V_n"));
        \\  note(k->isa->info->flags); note(k->isa->info->size); note(k->isa->isa == ((struct C *)[Root class])->isa);
        \\  note(k->isa->super == ((struct C *)[Root class])->isa); note(((struct C *)[Root class])->isa->super == (struct C *)[Root class]);
        \\  note(same(@encode(T *), "@")); note(same(@encode(SEL), ":")); note(same(@encode(int[3]), "[3i]"));
        \\  return 0;
        \\}
    , &.{ 0, 8, 1, 24, 1, 5, 32, 1, 1, 1, 1, 1, 40, 1, 1, 1, 1, 1, 1 });
}

const literals =
    \\@interface NSString : Root @end
    \\@implementation NSString @end
    \\@interface NSNumber : Root { @public int kind; double v; }
    \\+ (NSNumber *)numberWithInt:(int)x;
    \\+ (NSNumber *)numberWithDouble:(double)x;
    \\+ (NSNumber *)numberWithChar:(char)x;
    \\+ (NSNumber *)numberWithBool:(signed char)x;
    \\@end
    \\static NSNumber *number(int k, double v) { NSNumber *n = [NSNumber alloc]; n->kind = k; n->v = v; return n; }
    \\@implementation NSNumber
    \\+ (NSNumber *)numberWithInt:(int)x { return number(1, x); }
    \\+ (NSNumber *)numberWithDouble:(double)x { return number(2, x); }
    \\+ (NSNumber *)numberWithChar:(char)x { return number(3, x); }
    \\+ (NSNumber *)numberWithBool:(signed char)x { return number(4, x); }
    \\@end
    \\struct State { unsigned long state; id *items; unsigned long *changes; unsigned long extra[5]; };
    \\@interface NSArray : Root { @public int n; id a[40]; }
    \\+ (id)arrayWithObjects:(const id *)xs count:(unsigned long)n;
    \\- (id)objectAtIndexedSubscript:(unsigned long)i;
    \\- (void)setObject:(id)o atIndexedSubscript:(unsigned long)i;
    \\- (unsigned long)countByEnumeratingWithState:(struct State *)s objects:(id *)b count:(unsigned long)n;
    \\@end
    \\static unsigned long changes;
    \\@implementation NSArray
    \\+ (id)arrayWithObjects:(const id *)xs count:(unsigned long)k { NSArray *r = [NSArray alloc]; r->n = (int)k; for (int i = 0; i < k; i++) r->a[i] = xs[i]; return r; }
    \\- (id)objectAtIndexedSubscript:(unsigned long)i { return a[i]; }
    \\- (void)setObject:(id)o atIndexedSubscript:(unsigned long)i { a[i] = o; if (i >= n) n = (int)i + 1; }
    \\- (unsigned long)countByEnumeratingWithState:(struct State *)s objects:(id *)b count:(unsigned long)k {
    \\  int left = n - (int)s->state; if (left > 3) left = 3;
    \\  s->items = a + s->state; s->changes = &changes; s->state += left; return left;
    \\}
    \\@end
    \\@interface NSDictionary : Root { @public id k[4], v[4]; int n; }
    \\+ (id)dictionaryWithObjects:(const id *)v forKeys:(const id *)k count:(unsigned long)n;
    \\- (id)objectForKeyedSubscript:(id)key;
    \\@end
    \\@implementation NSDictionary
    \\+ (id)dictionaryWithObjects:(const id *)v forKeys:(const id *)k count:(unsigned long)n { NSDictionary *d = [NSDictionary alloc]; d->n = (int)n; for (int i = 0; i < n; i++) { d->k[i] = k[i]; d->v[i] = v[i]; } return d; }
    \\- (id)objectForKeyedSubscript:(id)key { for (int i = 0; i < n; i++) if (k[i] == key) return v[i]; return 0; }
    \\@end
    \\struct Str { void *isa; int flags; const char *s; long n; };
    \\
;

test "literals and subscripts" {
    const src = literals ++
        \\static NSString *const word = @"ab" "cd";
        \\int main(void) {
        \\  struct Str *s = (struct Str *)word;
        \\  note((int)s->n); note(same(s->s, "abcd")); note(s->flags); note(s->isa == __CFConstantStringClassReference);
        \\  s = (struct Str *)@"\u00e9x"; note(s->flags); note((int)s->n); note(((unsigned short *)s->s)[0]);
        \\  NSNumber *n = @5; note(n->kind); n = @2.5; note(n->kind); n = @'c'; note(n->kind); n = @(3 + 4); note((int)n->v);
        \\  n = @-3; note((int)n->v); n = @__objc_yes; note(n->kind);
        \\  NSArray *a = @[ @1, @2, @3 ];
        \\  note(a->n); note((int)((NSNumber *)a[1])->v);
        \\  a[3] = @9; note((int)((NSNumber *)a[3])->v);
        \\  NSArray *none = @[]; note(none->n);
        \\  id key = @"k";
        \\  NSDictionary *d = @{ key : @11, @"j" : @12, };
        \\  note((int)((NSNumber *)d[key])->v); note(d[@"no"] == 0);
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 4, 1, 0x7c8, 1, 0x7d0, 2, 0xe9, 1, 2, 3, 7, -3, 4, 3, 2, 9, 0, 11, 1 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "for in" {
    const src = literals ++
        \\int main(void) {
        \\  NSArray *a = @[ @1, @2, @3, @4, @5, @6, @7 ];
        \\  int sum = 0;
        \\  for (NSNumber *n in a) { if (n->v == 2) continue; if (n->v == 6) break; sum += (int)n->v; }
        \\  note(sum);
        \\  NSNumber *last; int k = 0;
        \\  for (last in a) k++;
        \\  note(k); note(last == 0);
        \\  for (last in a) if (last->v == 4) break;
        \\  note((int)last->v);
        \\  for (id x in (NSArray *)0) note(-1);
        \\  for (id x in @[ @1, @2 ]) { changes++; k++; }
        \\  note(k);
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 13, 7, 1, 4, 920, 9 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "exceptions, pools and locks" {
    const src = shapes ++
        \\static void fall(id o) { @throw o; }
        \\static int way(int how, Point *p) {
        \\  @try {
        \\    if (how == 1) return 10;
        \\    if (how == 2) fall(p);
        \\    note(1);
        \\  } @catch (Point3 *q) { note(2); }
        \\  @catch (Point *q) { note(3); if (how == 2) return q->x; }
        \\  @finally { note(4); }
        \\  return 11;
        \\}
        \\static void outer(Point *p) {
        \\  @try { @try { fall(p); } @finally { note(5); } } @catch (id x) { note(x == p); }
        \\  @try { @try { fall(p); } @catch (...) { note(6); @throw; } } @catch (Point *x) { note(7); }
        \\  @try { @synchronized (p) { note(8); fall(p); } } @catch (id x) { note(9); }
        \\}
        \\static int early(void) { @autoreleasepool { note(12); return 13; } }
        \\int main(void) {
        \\  Point *p = [[Point alloc] initWithX:30 y:4];
        \\  note(way(0, p)); note(way(1, p)); note(way(2, p));
        \\  note(way(2, [[Point3 alloc] initWithX:1 y:1]));
        \\  outer(p);
        \\  @synchronized (p) { note(14); }
        \\  note(early());
        \\  for (int i = 0; i < 2; i++) @autoreleasepool { if (i) break; continue; }
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 1, 4, 11, 4, 10, 3, 4, 30, 2, 4, 11, 5, 1, 6, 7, 910, 8, 911, 9, 910, 14, 911, 900, 12, 901, 13, 900, 901, 900, 901 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "Objective-C++" {
    try runs(cxx, shapes ++
        \\struct Loud { int n; Loud(int n) : n(n) {} ~Loud() { note(n); } };
        \\template <class T> struct Holder { T it; int sum() { return [it sum]; } };
        \\static int go(Point *p) {
        \\  Loud a(1);
        \\  try { Loud b(2); @throw p; } catch (Point *q) { note([q sum]); }
        \\  @try { Loud c(3); @throw p; } @catch (id) { note(4); }
        \\  return 5;
        \\}
        \\int main() {
        \\  Point *p = [[Point alloc] initWithX:3 y:4];
        \\  auto f = [p](int k) { return [p sum] + k; };
        \\  note(f(1));
        \\  Holder<Point *> h{p};
        \\  note(h.sum());
        \\  note(go(p));
        \\  auto b = ^{ return [p sum]; };
        \\  note(b());
        \\  return 0;
        \\}
    , &.{ 8, 7, 2, 7, 3, 4, 1, 5, 7 });
}

test "blocks keep their objects" {
    const src = shapes ++
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\void *_NSConcreteStackBlock[32], *_NSConcreteGlobalBlock[32];
        \\void _Block_object_assign(void *to, const void *from, const int how) { note(how); *(const void **)to = from; }
        \\void _Block_object_dispose(const void *from, const int how) { note(-how); }
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\struct D { unsigned long reserved, size; void (*copy)(void *, void *); void (*dispose)(void *); };
        \\struct B { void *isa; int flags, count; void *invoke; struct D *d; };
        \\int main(void) {
        \\  Point *p = [[Point alloc] initWithX:3 y:4];
        \\  Class k = [p class];
        \\  int n = 2;
        \\  int (^f)(void) = ^{ return [p sum] * n; };
        \\  int (^g)(void) = ^{ return f() + (k == [p class]); };
        \\  note(g());
        \\  struct B *b = (struct B *)(void *)g;
        \\  note(b->flags >> 25 & 1);
        \\  char room[128] __attribute__((aligned(16)));
        \\  memmove(room, b, b->d->size);
        \\  b->d->copy(room, b);
        \\  b->d->dispose(room);
        \\  return 0;
        \\}
    ;
    const notes = [_]i32{ 15, 1, 7, 3, 3, -7, -3, -3 };
    try runs(c, src, &notes);
    try runs(cxx, src, &notes);
}

test "generics, instancetype and Class" {
    try runs(c,
        \\@interface Bag<__covariant T> : Root { T it; }
        \\+ (instancetype)bag;
        \\- (void)put:(T)x;
        \\- (T)get;
        \\@end
        \\@implementation Bag
        \\+ (instancetype)bag { return [[self alloc] init]; }
        \\- (void)put:(id)x { it = x; }
        \\- (id)get { return it; }
        \\@end
        \\@interface Item : Root { @public int n; } @end
        \\@implementation Item @end
        \\int main(void) {
        \\  Bag<Item *> *b = [Bag bag];
        \\  Item *i = [[Item alloc] init]; i->n = 4;
        \\  [b put:i];
        \\  note([b get]->n);
        \\  Class k = [Item class]; Item *j = [[k alloc] init]; note([j class] == k);
        \\  return 0;
        \\}
    , &.{ 4, 1 });
}

test "what is refused" {
    try refused(c, "int main(void) { Root *r = 0; r.nothing = 1; return 0; }", "property 'nothing'");
    try refused(c, "int main(void) { return [3 go]; }", "only objects");
    try refused(c, "int main(void) { @throw; }", "@catch");
    try refused(c, "@implementation Nobody @end int main(void) { return 0; }", "no interface");
    try refused(c, "int main(void) { @try { } @finally { return 1; } }", "@finally");
    try refused(cxx, "@interface A : Root @end @interface B : Root @end\nvoid f(A *a) { B *b = a; }\nint main() { return 0; }", "");
    // Elsewhere there is no runtime yet.
    try t.refusedIn(c, "__attribute__((objc_root_class)) @interface A @end @implementation A @end int main(void) { return 0; }", "only for macOS");
}
