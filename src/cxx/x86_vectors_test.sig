//! @zpm/cxx: programs with the vectors and functions of <immintrin.h>, compiled for an x86-64. What
//! each instruction is and does is tested in src/opt/x86_vector_test.sig, and with real headers and
//! a real processor in Sig's test/cfront/x86_intrinsics.c, which is C++ too.

const run_test = @import("run_test.sig");
const runs = run_test.runs;
const compiles = run_test.compilesWith;
const refused = run_test.refusedWith;

/// As the headers write it.
const head =
    \\typedef long long m128i __attribute__((__vector_size__(16), __aligned__(16)));
    \\typedef long long m256i __attribute__((__vector_size__(32), __aligned__(32)));
    \\typedef float m128 __attribute__((__vector_size__(16), __aligned__(16)));
    \\typedef double m128d __attribute__((__vector_size__(16)));
    \\typedef float m256 __attribute__((__vector_size__(32)));
    \\typedef int v4si __attribute__((__vector_size__(16)));
    \\typedef unsigned v4su __attribute__((__vector_size__(16)));
    \\typedef short v8hi __attribute__((__vector_size__(16)));
    \\typedef char v16qi __attribute__((__vector_size__(16)));
    \\typedef int v8si __attribute__((__vector_size__(32)));
    \\typedef short v16hi __attribute__((__vector_size__(32)));
    \\#define IN(f) static __inline__ __attribute__((__always_inline__, __nodebug__, __target__(f), __min_vector_width__(128)))
    \\
;

test "vectors stay in registers" {
    try compiles("", head ++
        \\m128i f(m128i a, m128i b, const m128i *p) {
        \\  m128i t = (m128i)((v4su)a + (v4su)b);
        \\  t = (m128i)__builtin_ia32_pmaddwd128((v8hi)t, (v8hi)*p);
        \\  t ^= ~a; t = (m128i)((v4si)t >> 3);
        \\  return (m128i)__builtin_shufflevector((v4si)t, (v4si)b, 0, 4, 1, 5);
        \\}
        \\int main() { m128i a = {1, 2}; return f(a, a, &a)[0]; }
    , "_Z1fDv2_xS_PKS_");
    try compiles("avx2", head ++
        \\struct both { m256i a, b; };
        \\m256i f(m256i a, m256i b) {
        \\  both x{a, b}; both y = x;
        \\  return (m256i)((v8si)y.a * (v8si)y.b) + (m256i)__builtin_ia32_pmaddwd256((v16hi)a, (v16hi)b);
        \\}
        \\int main() { return f(m256i{1}, m256i{})[0]; }
    , "_Z1fDv4_xS_");
}

test "built-in functions of the headers" {
    try compiles("sse4.2,aes,pclmul,popcnt,fma,avx2,bmi2", head ++
        \\template <class T> T twice(T a) { return a + a; }
        \\int main() {
        \\  m128 a = {1, 2, 3, 4}; m128d d = {1, 2}; v4si i = __extension__(v4si){1, 2};
        \\  a = __builtin_ia32_rsqrtps(a); a = twice(a);
        \\  a = __builtin_ia32_cmpps(a, a, 1);
        \\  i = __builtin_ia32_cvttps2dq(a);
        \\  i = __builtin_elementwise_max(i, twice(i));
        \\  a = __builtin_elementwise_fma(a, a, -a);
        \\  d = __builtin_elementwise_sqrt(d);
        \\  a = __builtin_convertvector(i, m128);
        \\  m128i s = __builtin_ia32_aesenc128((m128i)i, (m128i)i);
        \\  s = (m128i)__builtin_ia32_pclmulqdq128(s, s, 0x11);
        \\  s = __builtin_shufflevector(s, __builtin_nondeterministic_value(s), 0, -1);
        \\  unsigned c = __builtin_ia32_crc32si(1u, 2u);
        \\  c += __builtin_ia32_pext_si(c, 7u) + __builtin_ia32_pmovmskb128((v16qi)s);
        \\  __builtin_nontemporal_store(s, &s);
        \\  __builtin_ia32_sfence(); __builtin_ia32_pause();
        \\  unsigned long long t = __builtin_ia32_rdtsc();
        \\  return c + (int)t + __builtin_reduce_add(i) + (int)a[0] + (int)d[1];
        \\}
    , "");
    try compiles("", head ++
        \\extern "C" { void _mm_pause(void); void _mm_clflush(void const *); unsigned int _mm_getcsr(void); }
        \\int main() { int x = 0; _mm_pause(); _mm_clflush(&x); return _mm_getcsr() + __builtin_cpu_supports("avx2") + __builtin_cpu_is("intel") + __builtin_cpu_init(); }
    , "");
    try compiles("", "#if !__has_builtin(__builtin_ia32_pause) || __has_builtin(__builtin_ia32_nothing) || !__has_attribute(target)\n#error\n#endif\nint main() { return 0; }", "");
    try refused("", head ++ "int main() { m128i a = {}; return __builtin_ia32_ptestz128(a, a); }", "'__builtin_ia32_ptestz128' needs target feature sse4.1");
    try refused("", head ++ "int main() { m128i a = {}; return __builtin_ia32_pmaddwd128(a); }", "another number of arguments");
    try refused("", "int main() { return __builtin_cpu_supports(\"warp\"); }", "invalid cpu feature string for builtin: \"warp\"");
    try refused("", head ++ "int main() { m128i a = {}; return __builtin_ia32_nothing(a); }", "is not declared");
}

test "functions for processors that have more" {
    try compiles("", head ++
        \\IN("sse4.1") int zero(m128i a) { return __builtin_ia32_ptestz128(a, a); }
        \\IN("avx") m256 more(m256 a) { return a + a; }
        \\__attribute__((target("avx2,fma"))) int f(int x) { m256 a = {(float)x}; a = more(a); return (int)a[0] + zero(m128i{x}); }
        \\struct S { int n; __attribute__((target("sse4.1"))) int g() { return zero(m128i{n}); } };
        \\int h(int); __attribute__((target("avx2"))) int h(int x) { return f(x); }
        \\int main() { S s{1}; return __builtin_cpu_supports("avx2") ? h(1) + s.g() : 0; }
    , "");
    try refused("", head ++
        \\IN("sse4.1") int zero(m128i a) { return __builtin_ia32_ptestz128(a, a); }
        \\int f(int x) { return zero(m128i{x}); }
        \\int main() { return f(1); }
    , "always_inline function 'zero' requires target feature 'sse4.1', but would be inlined into function 'f' that is compiled without support for 'sse4.1'");
    // As simdjson has it, with a template that is read again behind the region.
    try compiles("", head ++
        \\IN("avx") m256 more(m256 a) { return a + a; }
        \\_Pragma("clang attribute push(__attribute__((target(\"avx2,bmi\"))), apply_to=function)")
        \\template <class T> T f(T x) { m256 a = {(float)x}; return more(a)[0]; }
        \\_Pragma("clang attribute pop")
        \\int main() { return f(1); }
    , "");
    try compiles("", head ++
        \\#pragma clang attribute H.push([[gnu::target("cx16")]], apply_to = function)
        \\int f() { return 0; }
        \\#pragma clang attribute H.pop
        \\int main() { return f(); }
    , "");
    try refused("", "#pragma clang attribute push(__attribute__((target(\"avx2\"))), apply_to=function)\n#pragma clang attribute H.pop\nint main() { return 0; }", "has no push");
    @setEvalBranchQuota(20_000);
    try compiles("", ("#pragma clang attribute push(__attribute__((abi_tag(\"x\"))), apply_to=function)\n#pragma clang attribute pop\n" ** 1200) ++ "int main() { return 0; }", "");
    try refused("", "#pragma clang attribute pop\nint main() { return 0; }", "has no push");
    try refused("", "__attribute__((target(\"warp\"))) int main() { return 0; }", "not supported: target(\"warp\")");
}

test "elementwise functions in constants" {
    try compiles("", head ++
        \\constexpr v4si a = __builtin_elementwise_max(v4si{1, -5, 3, 4}, v4si{0, 2, 9, 4});
        \\static_assert(a[0] == 1 && a[1] == 2 && a[2] == 9 && a[3] == 4);
        \\constexpr v4si b = __builtin_elementwise_add_sat(v4si{0x7fffffff, 1}, v4si{5, 2});
        \\static_assert(b[0] == 0x7fffffff && b[1] == 3);
        \\int main() { return 0; }
    , "");
}

test "without these features vectors are as before" {
    try runs(
        \\typedef int v4si __attribute__((vector_size(16)));
        \\__attribute__((min_vector_width(128))) v4si f(v4si a, v4si b) { return (a << 2) + (b >> 1) * a; }
        \\int main() { v4si a = {1, 2, 3, 4}, b = {8, 6, 4, 2}; v4si c = f(a, b); return c[0] == 8 && c[1] == 14 && c[2] == 18 && c[3] == 20 ? 0 : 1; }
    , &.{});
}
