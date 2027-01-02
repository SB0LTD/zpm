//! Tests of number_table.sig: programs with long lists of numbers, which `run_test.sig` runs. The bytes in
//! objects are tested in Sig's src/cfront/cfront.sig.

const std = @import("std");
const t = @import("run_test.sig");
const c17 = @import("c_test.sig").c17;

const Text = struct {
    var buffer: [200_000]u8 = undefined;
    w: std.Io.Writer,

    fn start() Text {
        return .{ .w = .fixed(&buffer) };
    }
    fn all(x: *Text, s: []const u8) !void {
        try x.w.writeAll(s);
    }
    /// `head`, 0 to `n` with a comma behind each and `mark` in front of every third, and `tail`.
    fn list(x: *Text, head: []const u8, n: usize, mark: []const u8, tail: []const u8) !void {
        try x.all(head);
        for (0..n) |i| try x.w.print("{s}{d},{s}", .{ if (i % 3 == 0) mark else "", i, if (i % 16 == 15) "\n" else " " });
        try x.all(tail);
        try x.all("\n");
    }
};

test "tables: whole arrays, in classes, of functions and templates" {
    var x: Text = .start();
    try x.list("extern const int a[] = { ", 2000, "-", "};");
    try x.list("double d[2001] = { ", 2000, "+", "0.5 };");
    try x.list("struct S { int n; short v[1503]; int m; } s = { 7, { ", 1500, "", "}, 9 };");
    try x.list("constexpr long long c[] = { ", 1200, "-", "5 + 6, (char)7, };");
    try x.list("int two[601][2] = { ", 1201, "", "};");
    try x.list("template <class T> T pick(int i) { static const T x[] = { ", 1100, "", "}; return x[i]; }");
    try x.list("int of(int i) { const int x[1200] = { ", 1100, "", "}; return x[i]; }");
    try x.list("template <class T, int n> struct Array { T items[n]; }; Array<unsigned short, 1300> made = { { ", 1300, "", "} };");
    try x.list("int least(int i) { int x[] = { ", 1100, "", "i }; return x[1100]; }");
    try x.all(
        \\static_assert(sizeof c == 1202 * 8 && c[3] == -3 && c[1199] == 1199 && c[1200] == 11 && c[1201] == 7);
        \\int main() {
        \\  if (sizeof a != 8000) return 1;
        \\  for (int i = 0; i < 2000; i++) if (a[i] != (i % 3 ? i : -i)) return 2;
        \\  for (int i = 0; i < 2000; i++) if (d[i] != i) return 3;
        \\  if (d[2000] != 0.5 || s.n != 7 || s.v[1] != 1 || s.v[1499] != 1499 || s.v[1500] || s.v[1502] || s.m != 9) return 4;
        \\  if (two[3][1] != 7 || two[600][0] != 1200 || two[600][1]) return 5;
        \\  if (pick<long>(99) != 99 || pick<float>(1099) != 1099) return 6;
        \\  if (of(5) != 5 || of(1099) != 1099 || of(1100) || of(1199)) return 7;
        \\  int *p = new int[1101]{
    );
    try x.list("", 1100, "", "};");
    try x.all(
        \\  int r = p[1099] - 1099 + p[1100];
        \\  delete[] p;
        \\  return r != 0 || made.items[1299] != 1299 || least(42) != 42;
        \\}
    );
    try t.runs(x.w.buffered(), &.{});
}

test "tables of C: ranges, lengths and values that do not fit" {
    var x: Text = .start();
    try x.all(
        \\int r[5000] = { [0 ... 4999] = 3 };
        \\double e[5000] = { 1, [1 ... 4999] = 0.1 };
        \\int q[3000] = { [2] = 5, 6, [2000 ... 2999] = -1, [2500] = 8 };
        \\short w[] = { [1500] = 2, 3, [4] = 1 };
        \\static int z[1 << 16] = { [0 ... (1 << 16) - 1] = 0 };
        \\
    );
    try x.list("unsigned char u[] = { ", 1500, "-", "};");
    try x.list("struct F { int n; int v[]; } f = { 3, { ", 1100, "", "} };");
    try x.list("int few[1000] = { ", 1100, "", "};");
    try x.all(
        \\int main(void) {
        \\  int i;
        \\  for (i = 0; i < 5000; i++) if (r[i] != 3 || e[i] != (i ? 0.1 : 1)) return 1;
        \\  for (i = 0; i < 3000; i++) if (q[i] != (i == 2 ? 5 : i == 3 ? 6 : i == 2500 ? 8 : i >= 2000 ? -1 : 0)) return 2;
        \\  if (sizeof w != 1502 * 2 || w[1500] != 2 || w[1501] != 3 || w[4] != 1 || w[5] || z[1000]) return 3;
        \\  for (i = 0; i < 1500; i++) if (u[i] != (unsigned char)(i % 3 ? i : -i)) return 4;
        \\  return f.v[1099] != 1099 || few[999] != 999;
        \\}
    );
    try t.runsIn(c17, x.w.buffered(), &.{});
}

test "tables: what is wrong in them is said" {
    var x: Text = .start();
    try x.list("int few[1000] = { ", 1100, "", "}; int main() { return 0; }");
    try t.refused(x.w.buffered(), "there are more initializers than members");
    x = .start();
    try x.list("int bad[] = { ", 1100, "", "09, 1 }; int main() { return 0; }");
    try t.refused(x.w.buffered(), "");
}
