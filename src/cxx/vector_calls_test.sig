//! Tests of vector_calls.sig: the machine of run_test.sig calls the functions as the conventions say. Where
//! everything has to be is checked in opt/cabi.sig.

const t = @import("run_test.sig");
const c17 = @import("c_test.sig").c17;

const bools =
    \\typedef bool b2 __attribute__((ext_vector_type(2)));
    \\typedef bool b4 __attribute__((ext_vector_type(4)));
    \\typedef bool b8 __attribute__((ext_vector_type(8)));
    \\typedef bool b16 __attribute__((ext_vector_type(16)));
    \\typedef bool b32 __attribute__((ext_vector_type(32)));
    \\typedef bool b64 __attribute__((ext_vector_type(64)));
    \\typedef bool b128 __attribute__((ext_vector_type(128)));
    \\typedef bool b256 __attribute__((ext_vector_type(256)));
    \\
;
/// `turn` gives back its vector with one element changed.
fn turning(comptime name: []const u8, comptime n: []const u8) []const u8 {
    return "__attribute__((noinline)) " ++ name ++ " turn_" ++ name ++ "(int k, " ++ name ++ " x, int z) { x[k] = !x[k]; x[0] = z == 7; return x; }\n" ++
        "int try_" ++ name ++ "() { " ++ name ++ " a = {}; for (int i = 0; i < " ++ n ++ "; i += 3) a[i] = 1;\n" ++
        "  " ++ name ++ " b = turn_" ++ name ++ "(1, a, 5);\n" ++
        "  for (int i = 0; i < " ++ n ++ "; i++) if (b[i] != (i == 0 ? 0 : i == 1 ? 1 : i % 3 == 0)) return 1 + i;\n" ++
        "  return 0; }\n";
}
const turns = bools ++ turning("b2", "2") ++ turning("b4", "4") ++ turning("b8", "8") ++ turning("b16", "16") ++ turning("b32", "32") ++
    turning("b64", "64") ++ turning("b128", "128") ++ turning("b256", "256");

test "vectors of bool are arguments and results" {
    try t.runs(turns ++ "int main() { return try_b2() || try_b4() || try_b8() || try_b16() || try_b32() || try_b64() || try_b128() || try_b256(); }", &.{});
    try t.compiles(turns, .s390x, .s390x, 2);
    try t.compiles(turns, .riscv64, .lp64d, 10);
}

const small =
    \\typedef unsigned char c2 __attribute__((ext_vector_type(2)));
    \\typedef unsigned char c3 __attribute__((ext_vector_type(3)));
    \\typedef unsigned char c4 __attribute__((ext_vector_type(4)));
    \\typedef unsigned char c6 __attribute__((ext_vector_type(6)));
    \\typedef unsigned short s2 __attribute__((ext_vector_type(2)));
    \\typedef float f1 __attribute__((ext_vector_type(1)));
    \\typedef double d1 __attribute__((ext_vector_type(1)));
    \\typedef int i4 __attribute__((ext_vector_type(4)));
    \\struct around { i4 x; };
    \\__attribute__((noinline)) c2 more2(c2 a, int n) { a[1] += n; return a; }
    \\__attribute__((noinline)) c3 more3(c3 a, int n) { a[2] += n; return a; }
    \\__attribute__((noinline)) c4 more4(c4 a, int n) { a[3] += n; return a; }
    \\__attribute__((noinline)) c6 more6(c6 a, int n) { a[5] += n; return a; }
    \\__attribute__((noinline)) s2 more5(s2 a, int n) { a[1] += n; return a; }
    \\__attribute__((noinline)) f1 half(f1 a, int n) { a[0] = a[0] / n; return a; }
    \\__attribute__((noinline)) d1 half(d1 a, int n) { a[0] = a[0] / n; return a; }
    \\__attribute__((noinline)) int last(around a, int n) { return a.x[3] + n; }
    \\int main() {
    \\  c2 a = {1, 250}; c3 b = {1, 2, 3}; c4 c = {1, 2, 3, 4}; c6 g = {1, 2, 3, 4, 5, 6}; s2 d = {60000, 7}; f1 e = {5}; d1 h = {7};
    \\  a = more2(a, 5); b = more3(b, 10); c = more4(c, 20); g = more6(g, 30); d = more5(d, 65000); e = half(e, 2); h = half(h, 2);
    \\  if (a[0] != 1 || a[1] != 255 || b[0] != 1 || b[1] != 2 || b[2] != 13) return 1;
    \\  if (c[0] != 1 || c[1] != 2 || c[2] != 3 || c[3] != 24 || g[0] != 1 || g[4] != 5 || g[5] != 36) return 2;
    \\  if (d[0] != 60000 || d[1] != 65007 || e[0] != 2.5f || h[0] != 3.5) return 3;
    \\  return last(around{{1, 2, 3, 4}}, 3) != 7;
    \\}
;
test "vectors of a few bytes" {
    try t.runs(small, &.{});
    try t.compiles(small, .s390x, .s390x, 2);
}

test "large vectors come back in registers" {
    try t.runs(
        \\typedef int i8 __attribute__((vector_size(32)));
        \\typedef float f16 __attribute__((vector_size(64)));
        \\typedef long l3 __attribute__((ext_vector_type(3)));
        \\__attribute__((noinline)) i8 twice(i8 a) { return a + a; }
        \\__attribute__((noinline)) f16 half(f16 a) { return a / 2; }
        \\__attribute__((noinline)) l3 minus(l3 a) { return -a; }
        \\int main() {
        \\  i8 a; f16 b; for (int i = 0; i < 8; i++) a[i] = i; for (int i = 0; i < 16; i++) b[i] = i;
        \\  a = twice(a); b = half(b); l3 c = {1, 2, 3}; c = minus(c);
        \\  for (int i = 0; i < 8; i++) if (a[i] != 2 * i) return 1;
        \\  for (int i = 0; i < 16; i++) if (b[i] != i / 2.0f) return 2;
        \\  return c[0] != -1 || c[1] != -2 || c[2] != -3;
        \\}
    , &.{});
    // The third double of three is on the stack of the x87.
    try t.writes(c17, "typedef double d3 __attribute__((ext_vector_type(3))); d3 one(void) { return (d3){1, 2, 3}; } int main(void) { return 0; }", "fldl (%rcx)");
    try t.writes(c17, "typedef double d3 __attribute__((ext_vector_type(3))); d3 one(void); double three(void) { return one()[2]; } int main(void) { return 0; }", "fstpl (%rcx)");
}

test "_Float16 on z/Architecture" {
    try t.compiles(
        \\_Float16 same(_Float16 a) { return a; }
        \\struct one { _Float16 x; };
        \\one both(one a, _Float16 b, _Float16 c, _Float16 d, _Float16 e, _Float16 f) { a.x = same(f); return a; }
    , .s390x, .s390x, 2);
}
