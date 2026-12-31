//! @zpm/cxx: arrays of variable length: programs that run.

const t = @import("run_test.sig");
const c17 = @import("c_test.sig").c17;

test "C: arrays of variable length" {
    try t.runsIn(c17,
        \\typedef __SIZE_TYPE__ size;
        \\static int sum(int n, const int a[n]) { int r = 0; for (int i = 0; i < n; i++) r += a[i]; return r; }
        \\static int trace(int n, int m, int a[n][m]) { int r = 0; for (int i = 0; i < n && i < m; i++) r += a[i][i]; return r; }
        \\static int simple(int n) {
        \\  int a[n], *end = a + n;
        \\  for (int i = 0; i < n; i++) a[i] = i;
        \\  return sizeof a == n * sizeof(int) && end - a == n && sizeof(a) / sizeof(a[0]) == (size)n ? sum(n, a) : -1;
        \\}
        \\static int grid(int n, int m) {
        \\  int a[n][m];
        \\  for (int i = 0; i < n; i++) for (int k = 0; k < m; k++) a[i][k] = 10 * i + k;
        \\  if (sizeof a != n * m * sizeof(int) || sizeof a[0] != m * sizeof(int) || sizeof(int[n][3]) != 12 * (size)n) return -1;
        \\  int (*p)[m] = a, (*q)[m] = &a[n - 1];
        \\  if (q - p != n - 1 || (*q)[1] != 10 * (n - 1) + 1) return -2;
        \\  p++;
        \\  if ((*p)[0] != 10 || p[1][2] != 22) return -3;
        \\  if ((*p++)[1] != 11 || (*--p)[1] != 11) return -4;
        \\  p += 1; p -= 2;
        \\  if (p != a || *(*(1 + p) + 2) != 12 || (q - 1)[0][0] != 10 * (n - 2)) return -5;
        \\  return trace(n, m, a);
        \\}
        \\static int again(int n) {
        \\  int r = 0;
        \\  for (int i = 1; i < 2000; i++) { char room[n * 40]; room[0] = 1; room[n * 40 - 1] = 2; if (i % 3 == 0) continue; r += room[0] + room[n * 40 - 1]; }
        \\  return r;
        \\}
        \\static int kinds(int n) {
        \\  typedef short row[n];
        \\  row a, b; n = 1;
        \\  row *p = &a; __typeof__(a) c;
        \\  a[2] = 5; b[2] = 6; c[2] = 7;
        \\  void *raw = a;
        \\  return (*p)[2] + b[2] + c[2] + (int)sizeof(row) + ((short (*)[n + 1])raw)[1][0] + (int)sizeof(c);
        \\}
        \\static int back(int n) {
        \\  int k = 0;
        \\again: ;
        \\  int a[n];
        \\  a[n - 1] = k++;
        \\  if (k < 500) goto again;
        \\  { int inner[2 * n]; inner[0] = 1; if (k == 500) goto out; k = 0; }
        \\out:
        \\  return a[n - 1];
        \\}
        \\static int side(int n) { int a[n++]; return n * 100 + (int)sizeof a; }
        \\static int old(n, a) int n; int a[n][n]; { return a[1][1]; }
        \\int main(void) {
        \\  int square[2][2] = {{1, 2}, {3, 4}};
        \\  if (simple(5) != 10) return 1;
        \\  if (grid(3, 4) != 33) return 2;
        \\  if (again(100) != 3999) return 3;
        \\  if (kinds(4) != 5 + 6 + 7 + 8 + 5 + 8) return 4;
        \\  if (back(3) != 499) return 5;
        \\  return side(3) != 412 || old(2, square) != 4 || trace(2, 2, square) != 5;
        \\}
    , &.{});
}

test "C: where the length of an array must be a constant" {
    try t.refusedIn(c17, "int n; int a[n]; int main(void) { return 0; }", "");
    try t.refusedIn(c17, "int main(void) { int n = 2; static int a[n]; return 0; }", "lives in its block");
    try t.refusedIn(c17, "int main(void) { int n = 2; struct { int a[n]; } s; return 0; }", "");
    try t.refusedIn(c17, "int main(void) { int n = 2; int a[n] = {1}; return 0; }", "not constant");
    try t.refusedIn(c17, "int main(void) { int n = 2; goto out; int a[n]; out: return 0; }", "a jump past");
    try t.refusedIn(c17, "int main(void) { int n = 2; switch (n) { int a[n]; case 2: return 0; } return 1; }", "");
}
