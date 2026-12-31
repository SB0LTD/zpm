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
    try refused("int main(void) { int x = (char *)0 + 1; return x; }", "cannot be converted");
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

test "C: _Generic" {
    try runs(
        \\#define kind(x) _Generic((x), int: 1, char *: 2, const char *: 3, double: 4, default: 5)
        \\int main(void) {
        \\  const int c = 1; const char *s = ""; char a[2];
        \\  return !(kind(c) == 1 && kind(a) == 2 && kind(s) == 3 && kind(1.0) == 4 && kind(1.0f) == 5 && kind('a') == 1);
        \\}
    , &.{});
}
