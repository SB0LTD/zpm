// Products of matrices for Apple's chips, with their own instruction for
// 8 x 8 numbers. They stand in for the kernels of the same names that the
// decoder, the pictures and the training have for NVIDIA's tensor cores
// (src/decoder/card_kernels.sig, src/image_gen/tiles.sig,
// src/train/card_teams.sig, where the parameters are explained): the same
// parameters, the same blocks of 128 threads, the same results.
//
// metal_card.sig writes before this file:
//   PART   which kernel: see the end
//   KIND   how the weights lie: 0 f16, 1 bf16, 2 Q4_0, 3 Q8_0, 4 Q4_K,
//          5 Q5_K, 6 Q6_K
//   MANY   rows of x that one launch of a vector kernel takes at most
//   X_DOWN, W_DOWN  the matrix lies the other way
//   LANES  numbers of a head that a block of attention makes
//   KEPT   how the decoder keeps keys and values: 0 f16, 1 Q8, 2 Q4
#include <metal_stdlib>
using namespace metal;

struct Launch { ulong constants; ulong spill; uint first; uint unused; };

static inline float brain(ushort x) { return as_type<float>(uint(x) << 16); }
static inline float4 brain(ushort4 x) { return as_type<float4>(uint4(x) << 16); }
static inline float half_at(ulong at) { return float(*(device const half*)at); }

// ── A product of 64 x 64 results, `depth` numbers deep at a time ───────────

// Threadgroup memory: 64 rows of x, then 64 rows of w, `depth` numbers each. In
// the end the results stand there. They are HALVES: with floats the chip is
// three to nine times as slow. A half has the 8 bits of a bf16, but not its
// range: 64 rows of such a matrix are first brought near to 2^12 by one power
// of two (`Near`), and the results back again. What is 2^26 times smaller than
// the largest loses bits then.
constant uint side = 64;
constant uint depth = DEPTH;

// c += x . w for a quarter of the results: 32 x 32, by one SIMD group.
static inline void multiply(thread simdgroup_float8x8 (&c)[4][4], threadgroup const half* x, threadgroup const half* w, uint simd, uint deep) {
  x += simd / 2 * 32 * depth;
  w += simd % 2 * 32 * depth;
  for (uint k = 0; k < deep; k += 8) {
    simdgroup_half8x8 l[4], r[4];
    for (uint i = 0; i < 4; i++) {
      simdgroup_load(l[i], x + i * 8 * depth + k, depth);
      simdgroup_load(r[i], w + i * 8 * depth + k, depth, ulong2(0), true);
    }
    for (uint m = 0; m < 4; m++) for (uint n = 0; n < 4; n++) simdgroup_multiply_accumulate(c[m][n], l[m], r[n], c[m][n]);
  }
}
static inline void lay_down(thread simdgroup_float8x8 (&c)[4][4], threadgroup float* to, uint simd) {
  to += simd / 2 * 32 * side + simd % 2 * 32;
  for (uint m = 0; m < 4; m++) for (uint n = 0; n < 4; n++) simdgroup_store(c[m][n], to + m * 8 * side + n * 8, side);
}
static inline void nothing(thread simdgroup_float8x8 (&c)[4][4]) {
  for (uint m = 0; m < 4; m++) for (uint n = 0; n < 4; n++) c[m][n] = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
}
#define WAIT threadgroup_barrier(mem_flags::mem_threadgroup)

// Of the largest number of a part, without its sign, as a bf16 has it.
struct Near { float there, back; };
static inline Near near(uint largest) {
  const int e = clamp(int(largest >> 7) - 127, -100, 100) - 12;
  return { ldexp(1.0f, -e), ldexp(1.0f, e) };
}
static inline uint largest(ushort4 x) { x &= 0x7fff; return max(max(x.x, x.y), max(x.z, x.w)); }
// Each thread brings the largest that it saw, those of x before those of w.
static inline void agree(uint saw, uint simd, threadgroup uint* s, thread Near& x, thread Near& w) {
  saw = simd_max(saw);
  if (simd_is_first()) s[simd] = saw;
  WAIT;
  x = near(max(s[0], s[1])); w = near(max(s[2], s[3]));
  WAIT;
}

// ── Packed weights, 64 at a time ────────────────────────────────────────────

#ifdef KIND
struct Raw { uint4 d[4]; uint4 h[2]; float scale[4]; float offset[4]; };

// `n`: numbers of a line; `k`: the first one, both multiples of 64.
static inline Raw fetch(ulong line, uint n, uint k) {
  Raw r;
  const uint b = k / 256, in = k % 256;
#if KIND < 2
  // (Four times sixteen numbers: see `four`.)
  r.d[0].xy = as_type<uint2>(line + 2 * k);
#elif KIND == 2
  for (uint i = 0; i < 2; i++) { r.d[i] = *(device const uint4*)(line + k / 2 + 16 * i); r.scale[i] = half_at(line + n / 2 + k / 16 + 2 * i); r.offset[i] = -8 * r.scale[i]; }
#elif KIND == 3
  for (uint i = 0; i < 4; i++) r.d[i] = *(device const uint4*)(line + k + 16 * i);
  for (uint i = 0; i < 2; i++) r.scale[i] = half_at(line + n + k / 16 + 2 * i);
#elif KIND == 4 || KIND == 5
  const ulong at = line + (KIND == 4 ? 144 : 176) * b;
  const uint4 s = *(device const uint4*)at;
  for (uint i = 0; i < 2; i++) {
    r.d[i] = *(device const uint4*)(at + (KIND == 4 ? 16 : 48) + in / 2 + 16 * i);
#if KIND == 5
    r.h[i] = *(device const uint4*)(at + 16 + 16 * i);
#endif
    const uint j = in / 32 + i, by = j % 4 * 8, mixed = s[3] >> by;
    const uint2 got = j < 4 ? uint2(s[1] >> by, s[2] >> by) & 63 : uint2((mixed & 15) | (((s[1] >> by) & 0xc0) >> 2), ((mixed >> 4) & 15) | (((s[2] >> by) & 0xc0) >> 2));
    const float2 of = float2(as_type<half2>(s[0])) * float2(got);
    r.scale[i] = of.x; r.offset[i] = -of.y;
  }
#else
  for (uint i = 0; i < 4; i++) r.d[i] = *(device const uint4*)(line + k / 128 * 64 + 16 * i);
  for (uint i = 0; i < 2; i++) r.h[i] = *(device const uint4*)(line + n / 2 + k / 128 * 32 + 16 * i);
  const float all = half_at(line + n / 4 * 3 + n / 16 + b * 2);
  const char4 each = *(device const char4*)(line + n / 4 * 3 + k / 16);
  for (uint i = 0; i < 4; i++) { r.scale[i] = all * float(each[i]); r.offset[i] = -32 * r.scale[i]; }
#endif
  return r;
}
// Weights 4 i to 4 i + 3 of the 64 from `k` on.
static inline float4 four(thread const Raw& r, uint i, uint k) {
#if KIND == 0
  return float4(((device const half4*)as_type<ulong>(r.d[0].xy))[i]);
#elif KIND == 1
  return brain(((device const ushort4*)as_type<ulong>(r.d[0].xy))[i]);
#elif KIND == 2
  return fma(float4(as_type<uchar4>((r.d[i / 8][i % 4] >> (i % 8 / 4 * 4)) & 0x0f0f0f0f)), r.scale[i / 8], r.offset[i / 8]);
#elif KIND == 3
  return float4(as_type<char4>(r.d[i / 4][i % 4])) * r.scale[i / 8];
#elif KIND == 4
  return fma(float4(as_type<uchar4>((r.d[i % 8 / 4][i % 4] >> (i / 8 * 4)) & 0x0f0f0f0f)), r.scale[i / 8], r.offset[i / 8]);
#elif KIND == 5
  const uint low = (r.d[i % 8 / 4][i % 4] >> (i / 8 * 4)) & 0x0f0f0f0f, high = (r.h[i % 8 / 4][i % 4] >> (k % 256 / 32 + i / 8)) & 0x01010101;
  return fma(float4(as_type<uchar4>(low | (high << 4))), r.scale[i / 8], r.offset[i / 8]);
#else
  const uint up = k % 128 / 64 * 4;
  const uint low = (r.d[i / 4][i % 4] >> up) & 0x0f0f0f0f, high = (r.h[i % 8 / 4][i % 4] >> (up + i / 8 * 2)) & 0x03030303;
  return fma(float4(as_type<uchar4>(low | (high << 4))), r.scale[i / 4], r.offset[i / 4]);
#endif
}
#endif

// ── Many rows at once: decoder_product_* ────────────────────────────────────

#if PART == 1
struct Args { ulong p[10]; uint n[12]; float f[2]; uint items; };
kernel void run(constant Args& a [[buffer(0)]], constant Launch& launch [[buffer(1)]], uint t [[thread_position_in_threadgroup]], uint inner [[threadgroup_position_in_grid]], uint simd [[simdgroup_index_in_threadgroup]], threadgroup float* s [[threadgroup(0)]]) {
  const uint group = inner + launch.first, down = (a.n[2] + 127) / 128;
  const uint line = (a.n[0] + 63) / 64 * 64;
  for (uint tile = 0; tile < 4; tile++) {
    const uint row = group % down * 128 + tile / 2 * 64, column = group / down * 128 + tile % 2 * 64;
    if (row >= a.n[2] || column >= a.n[1]) continue;
    simdgroup_float8x8 c[4][4];
    nothing(c);
    const bool first = t < side;
    const uint mine = min(row + t, a.n[2] - 1);
    const uint x_line = !first ? 0 : a.p[4] != 0 ? ((device const uint*)a.p[4])[mine] / a.n[6] : mine;
    const ulong x = a.p[1] + 2 * ulong(x_line) * a.n[4];
    const ulong w = a.p[0] + ulong(min(column + t - (first ? 0 : side), a.n[1] - 1)) * a.n[3];
    uint saw = 0;
    if (first) for (uint k = 0; k < line; k += 4) saw = max(saw, largest(*(device const ushort4*)(x + 2 * k)));
#if KIND == 1
    else for (uint k = 0; k < line; k += 4) saw = max(saw, largest(*(device const ushort4*)(w + 2 * k)));
#endif
    Near by_x, by_w;
    agree(saw, simd, (threadgroup uint*)s, by_x, by_w);
#if KIND != 1
    by_w = { 1, 1 };
#endif
    threadgroup half* h = (threadgroup half*)s;
    threadgroup half4* to = (threadgroup half4*)(h + t * depth);
    for (uint k = 0; k < line; k += 64) {
      Raw r;
      if (!first) r = fetch(w, line, k);
      for (uint from = 0; from < 64; from += depth) {
        if (first) {
          device const ushort4* at = (device const ushort4*)(x + 2 * (k + from));
          for (uint i = 0; i < depth / 4; i++) to[i] = half4(brain(at[i]) * by_x.there);
        } else
#pragma clang loop unroll(full)
          for (uint i = 0; i < depth / 4; i++) to[i] = half4(four(r, from / 4 + i, k) * by_w.there);
        WAIT;
        multiply(c, h, h + side * depth, simd, depth);
        WAIT;
      }
    }
    lay_down(c, s, simd);
    WAIT;
    for (uint i = t; i < side * side; i += 128) {
      const uint y = row + i / side, z = column + i % side;
      if (y < a.n[2] && z < a.n[1]) ((device float*)a.p[3])[ulong(y) * a.n[5] + z] = s[i] * by_x.back * by_w.back + (a.p[2] != 0 ? ((device const float*)a.p[2])[z] : 0.0f);
    }
    WAIT;
  }
}
#endif

// ── One or a few rows: decoder_vector_*, decoder_vectors_*, decoder_expert_* ─

#if PART == 2 || PART == 3
struct Args { ulong p[10]; uint n[12]; float f[2]; uint items; };
constant uint rows = 16;
struct Matrix { ulong x, w, bias, out; uint count, out_line; };

static inline uint sets(constant Args& a) { return max(1u, 128 / ((a.n[0] + 63) / 64)); }
static inline uint blocks_of(constant Args& a, uint m) { const uint some = sets(a) * rows; return (a.n[2 + m] + some - 1) / some; }

static inline void go(uint t, uint group, constant Args& a, Matrix m, threadgroup float* s) {
  const uint line = (a.n[0] + 63) / 64 * 64, units = line / 64, some = sets(a);
  const uint set = some == 1 ? 0 : t / units;
  const uint first = (group * some + set) * rows;
  const uint many = MANY == 1 ? 1 : max(1u, min(a.n[9], uint(MANY)));
  float sum[MANY][rows];
  for (uint q = 0; q < MANY; q++) for (uint r = 0; r < rows; r++) sum[q][r] = 0;
  if (set < some) for (uint unit = some == 1 ? t : t % units; unit < units; unit += 128) {
    const uint k = unit * 64;
    float4 x[MANY][16];
    for (uint q = 0; q < MANY; q++) {
      device const float4* from = (device const float4*)(m.x + 4 * (ulong(min(q, many - 1)) * a.n[5] + k));
      for (uint i = 0; i < 16; i++) x[q][i] = from[i];
    }
    for (uint r = 0; r < rows && first + r < m.count; r++) {
      const Raw raw = fetch(m.w + ulong(first + r) * a.n[1], line, k);
      float4 got[MANY];
      for (uint q = 0; q < MANY; q++) got[q] = 0;
      // (Written out: else the chip looks each part of `raw` up in its slow
      // own memory.)
#pragma clang loop unroll(full)
      for (uint i = 0; i < 16; i++) {
        const float4 w = four(raw, i, k);
        for (uint q = 0; q < MANY; q++) got[q] = fma(w, x[q][i], got[q]);
      }
      for (uint q = 0; q < MANY; q++) sum[q][r] += got[q].x + got[q].y + got[q].z + got[q].w;
    }
  }
  for (uint q = 0; q < MANY; q++) for (uint r = 0; r < rows; r++) s[(q * rows + r) * 128 + t] = sum[q][r];
  WAIT;
  for (uint o = t; o < some * rows; o += 128) {
    const uint row = group * some * rows + o;
    if (row >= m.count) return;
    for (uint q = 0; q < many; q++) {
      float all = m.bias != 0 ? ((device const float*)m.bias)[row] : 0.0f;
      threadgroup const float* from = s + (q * rows + o % rows) * 128 + o / rows * units;
      for (uint i = 0; i < min(units, 128u); i++) all += from[i];
      ((device float*)m.out)[ulong(q) * m.out_line + row] = all;
    }
  }
}
kernel void run(constant Args& a [[buffer(0)]], constant Launch& launch [[buffer(1)]], uint t [[thread_position_in_threadgroup]], uint inner [[threadgroup_position_in_grid]], threadgroup float* s [[threadgroup(0)]]) {
  uint group = inner + launch.first;
  uint which = 0;
#if PART == 3
  const uint each = blocks_of(a, 0) + blocks_of(a, 1) + blocks_of(a, 2), pair = group / each;
  group %= each;
#endif
  const uint one = blocks_of(a, 0), two = one + blocks_of(a, 1);
  if (group >= two) { which = 2; group -= two; } else if (group >= one) { which = 1; group -= one; }
  Matrix m = { a.p[0], a.p[1 + 3 * which], a.p[2 + 3 * which], a.p[3 + 3 * which], a.n[2 + which], a.n[6 + which] };
#if PART == 3
  m.x += 4 * ulong(pair / a.n[11]) * a.n[5];
  m.w += ulong(((device const uint*)a.p[7])[pair]) * a.n[2] * a.n[1];
  m.out += 4 * ulong(pair) * a.n[6];
#endif
  go(t, group, a, m, s);
}
#endif

// ── Pictures: sbai_multiply_*, sbai_convolve_half ───────────────────────────

#if PART == 4 || PART == 5
struct Args { ulong p[6]; uint n[10]; float f[2]; uint items; };
static inline half4 number(ulong at, float by) {
#if KIND == 0
  return *(device const half4*)at;
#else
  return half4(brain(*(device const ushort4*)at) * by);
#endif
}
kernel void run(constant Args& a [[buffer(0)]], constant Launch& launch [[buffer(1)]], uint t [[thread_position_in_threadgroup]], uint inner_group [[threadgroup_position_in_grid]], uint simd [[simdgroup_index_in_threadgroup]], threadgroup float* s [[threadgroup(0)]]) {
  const uint group = inner_group + launch.first;
#if PART == 4
  const uint inner = a.n[0], columns = a.n[1], rows = a.n[2], w_line = a.n[4], out_line = a.n[5], tall = a.n[6];
  const ulong w_from = a.p[1], out = a.p[2];
#else
  const uint around = a.n[4] & 255, inner = ((a.n[4] >> 8) & 255) * around * around * a.n[2];
  const uint columns = a.n[5], rows = a.n[7], w_line = inner, out_line = a.n[5], tall = a.n[6];
  const ulong w_from = a.p[3], out = a.p[4];
  const uint step = (a.n[4] >> 16) & 127, zoom = a.n[4] >> 24;
  const uint pad = step == 1 || (a.n[4] & (1u << 23)) != 0 ? around / 2 : 0;
  const uint high = a.n[1] * zoom, wide = a.n[0] * zoom;
#endif
  const uint across = (columns + 127) / 128, down = (rows + 127) / 128;
  const uint band = group / (across * tall), inside = group - band * across * tall, most = min(tall, down - band * tall);
  const uint row0 = (band * tall + inside % most) * 128, column0 = inside / most * 128;
  for (uint tile = 0; tile < 4; tile++) {
    const uint row = row0 + tile / 2 * 64, column = column0 + tile % 2 * 64;
    if (row >= rows || column >= columns) continue;
    simdgroup_float8x8 c[4][4];
    nothing(c);
    const bool first = t < side;
    const uint mine = first ? row + t : column + t - side;
    const bool there = mine < (first ? rows : columns);
    Near by_x = { 1, 1 }, by_w = { 1, 1 };
#if PART == 4 && KIND == 1
    uint saw = 0;
    if (there) for (uint k = 0; k < inner; k += 4) saw = max(saw, largest(*(device const ushort4*)((first ? a.p[0] : w_from) + 2 * (ulong(mine) * (first ? a.n[3] : w_line) + k))));
    agree(saw, simd, (threadgroup uint*)s, by_x, by_w);
#endif
    const float by = first ? by_x.there : by_w.there;
    threadgroup half* h = (threadgroup half*)s;
    threadgroup half4* to = (threadgroup half4*)(h + t * depth);
    for (uint k = 0; k < inner; k += depth) {
      for (uint i = 0; i < depth / 8; i++) {
        const uint lane = k + i * 8;
        bool good = there && lane < inner;
        ulong from = 0;
        if (good) {
          if (!first) from = w_from + 2 * (ulong(mine) * w_line + lane);
#if PART == 4
          else from = a.p[0] + 2 * (ulong(mine) * a.n[3] + lane);
#else
          else {
            const uint place = lane / a.n[2], channel = lane % a.n[2], within = place % (around * around);
            const ulong picture = a.p[place / (around * around)];
            const uint line = mine / a.n[8];
            // One more than the place, so that it stays above zero.
            const uint y = (a.n[3] + line) * step + within / around + 1 - pad, x = (mine - line * a.n[8]) * step + within % around + 1 - pad;
            good = picture != 0 && y >= 1 && x >= 1 && y <= high && x <= wide;
            if (good) from = picture + 2 * ((ulong((y - 1) / zoom) * a.n[0] + (x - 1) / zoom) * a.n[2] + channel);
          }
#endif
        }
        to[2 * i] = good ? number(from, by) : half4(0);
        to[2 * i + 1] = good ? number(from + 8, by) : half4(0);
      }
      WAIT;
      multiply(c, h, h + side * depth, simd, min(depth, inner - k));
      WAIT;
    }
    lay_down(c, s, simd);
    WAIT;
    for (uint i = t; i < side * side; i += 128) {
      const uint y = row + i / side, z = column + i % side;
      if (y < rows && z < columns) ((device float*)out)[ulong(y) * out_line + z] = s[i] * by_x.back * by_w.back;
    }
    WAIT;
  }
}
#endif

// ── Training: train_product, train_product_back, train_product_grad ─────────

#if PART == 6
struct Args { ulong p[8]; uint n[12]; float f[9]; uint first; };
struct Lies { ulong at; uint line, first, rows; };
static inline ushort to_brain(float x) { const uint b = as_type<uint>(x); return ushort((b + 0x7fff + ((b >> 16) & 1)) >> 16); }

// 64 rows from `first` on, their numbers from `k` on; thread `t` of 64. `down`:
// the matrix lies the other way, k counts its rows.
static inline void bring(bool down, uint t, Lies m, uint k, float by, threadgroup half* to) {
  if (down) {
    if (t >= depth) return;
    const uint row = k + t;
    device const ushort* from = (device const ushort*)(m.at + 2 * (ulong(min(row, m.rows - 1)) * m.line + m.first));
    for (uint i = 0; i < side; i++) to[i * depth + t] = row < m.rows && m.first + i < m.line ? half(brain(from[i]) * by) : 0.0h;
  } else {
    const uint row = m.first + t;
    device const ushort4* from = (device const ushort4*)(m.at + 2 * (ulong(min(row, m.rows - 1)) * m.line + k));
    threadgroup half4* line = (threadgroup half4*)(to + t * depth);
    for (uint i = 0; i < depth / 4; i++) line[i] = row < m.rows && k + i * 4 < m.line ? half4(brain(from[i]) * by) : half4(0);
  }
}
// The largest of what thread `t` of 64 sees of them, `inner` numbers deep.
static inline uint see(bool down, uint t, Lies m, uint inner) {
  uint saw = 0;
  if (down) {
    for (uint row = t; row < min(inner, m.rows); row += 64) {
      device const ushort* from = (device const ushort*)(m.at + 2 * (ulong(row) * m.line + m.first));
      for (uint i = 0; i < side && m.first + i < m.line; i++) saw = max(saw, uint(from[i] & 0x7fff));
    }
  } else if (m.first + t < m.rows) {
    device const ushort4* from = (device const ushort4*)(m.at + 2 * ulong(m.first + t) * m.line);
    for (uint i = 0; i * 4 < min((inner + 7) / 8 * 8, m.line); i++) saw = max(saw, largest(from[i]));
  }
  return saw;
}
kernel void run(constant Args& a [[buffer(0)]], constant Launch& launch [[buffer(1)]], uint t [[thread_position_in_threadgroup]], uint inner_group [[threadgroup_position_in_grid]], uint simd [[simdgroup_index_in_threadgroup]], threadgroup float* s [[threadgroup(0)]]) {
  const uint group = inner_group + launch.first + a.first;
  const uint across = (a.n[1] + 127) / 128, down = (a.n[2] + 127) / 128;
  if (group >= across * down) return;
  const uint band = group / (across * a.n[6]), inside = group - band * across * a.n[6], tall = min(a.n[6], down - band * a.n[6]);
  const uint row0 = (band * a.n[6] + inside % tall) * 128, column0 = inside / tall * 128;
  for (uint tile = 0; tile < 4; tile++) {
    const uint row = row0 + tile / 2 * 64, column = column0 + tile % 2 * 64;
    if (row >= a.n[2]) continue;
    const bool empty = column >= a.n[1];
    if (empty && (a.n[7] != 2 || column >= a.n[5])) continue;
    simdgroup_float8x8 c[4][4];
    nothing(c);
    Near by_x = { 1, 1 }, by_w = { 1, 1 };
    threadgroup half* h = (threadgroup half*)s;
    if (!empty) {
      // Both passes go into the same sums, so they are brought near by the same.
      const uint passes = a.n[8] != 0 ? 2 : 1, inners[2] = { a.n[0], a.n[8] };
      Lies x[2], w[2];
      uint saw = 0;
      for (uint pass = 0; pass < passes; pass++) {
        const uint inner = inners[pass];
        x[pass] = { pass == 0 ? a.p[0] : a.p[3], pass == 0 ? a.n[3] : (inner + 15) / 16 * 16, row, X_DOWN ? a.n[0] : a.n[2] };
        w[pass] = { pass == 0 ? a.p[1] : a.p[4], pass == 0 ? a.n[4] : a.n[9], column, W_DOWN ? inner : a.n[1] };
        saw = max(saw, t < side ? see(X_DOWN, t, x[pass], inner) : see(W_DOWN, t - side, w[pass], inner));
      }
      agree(saw, simd, (threadgroup uint*)s, by_x, by_w);
      for (uint pass = 0; pass < passes; pass++) for (uint k = 0; k < inners[pass]; k += depth) {
        if (t < side) bring(X_DOWN, t, x[pass], k, by_x.there, h); else bring(W_DOWN, t - side, w[pass], k, by_w.there, h + side * depth);
        WAIT;
        multiply(c, h, h + side * depth, simd, min(depth, (inners[pass] - k + 7) / 8 * 8));
        WAIT;
      }
    }
    lay_down(c, s, simd);
    WAIT;
    for (uint i = t; i < side * side; i += 128) {
      const uint y = row + i / side, z = column + i % side;
      if (y >= a.n[2]) continue;
      const ulong place = ulong(y) * a.n[5] + z;
      const float sum = s[i] * by_x.back * by_w.back * a.f[0] + (a.p[5] != 0 && z < a.n[1] ? ((device const float*)a.p[5])[z] : 0.0f);
      if (a.n[7] == 2) {
        if (z < a.n[5]) ((device ushort*)a.p[2])[place] = z < a.n[1] ? to_brain(sum) : ushort(0);
      } else if (z < a.n[1]) {
        device float* to = (device float*)a.p[2] + place;
        *to = a.n[7] == 1 ? *to + sum : sum;
      }
    }
    WAIT;
  }
}
#endif

// ── Attention: decoder_attend_*, sbai_attend_* ──────────────────────────────

// A block makes LANES numbers for 64 queries of one head and goes along the
// keys, 32 at a time. Each SIMD group has 16 of the queries. Who looks at whom
// is never written down: the results are kept as sums that are weighed anew
// when a larger score comes.
#if PART == 7 || PART == 8
#if PART == 7
struct Args { ulong p[10]; uint n[12]; float f[2]; uint items; };
static inline ulong whole(uint size, uint places) { return ulong(places) * (KEPT == 0 ? 2 * size : KEPT == 1 ? size + size / 16 : size / 2 + size / 16); }
static inline half4 kept(ulong group, uint size, uint places, uint place, uint lane) {
#if KEPT == 0
  return *(device const half4*)(group + 2 * (ulong(place) * size + lane));
#elif KEPT == 1
  const float scale = half_at(group + ulong(places) * size + ulong(place) * (size / 16) + lane / 32 * 2);
  return half4(float4(*(device const char4*)(group + ulong(place) * size + lane)) * scale);
#else
  const float scale = half_at(group + ulong(places) * (size / 2) + ulong(place) * (size / 16) + lane / 32 * 2);
  const uint x = *(device const ushort*)(group + ulong(place) * (size / 2) + lane / 2);
  return half4((float4((uint4(x) >> uint4(0, 4, 8, 12)) & 15) - 8) * scale);
#endif
}
#else
struct Args { ulong p[6]; uint n[10]; float f[2]; uint items; };
static inline half4 number(ulong at) {
#if KIND == 0
  return *(device const half4*)at;
#else
  return half4(brain(*(device const ushort4*)at));
#endif
}
#endif
constant float least = -3.0e38f;

kernel void run(constant Args& a [[buffer(0)]], constant Launch& launch [[buffer(1)]], uint t [[thread_position_in_threadgroup]], uint inner_group [[threadgroup_position_in_grid]], uint simd [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]], threadgroup half* s [[threadgroup(0)]]) {
  const uint group = inner_group + launch.first;
  const uint tiles = (a.n[0] + 63) / 64, query = group % tiles * 64;
#if PART == 7
  const uint size = a.n[2], numbers = a.n[6], parts = (numbers + LANES - 1) / LANES;
  const uint head = group / tiles / parts, first = group / tiles % parts * LANES, rows = min(64u, a.n[0] - query);
  const ulong beside = ulong(a.n[11] * a.n[10] + head / a.n[4]) * whole(size, a.n[7]), k_from = a.p[1] + beside, v_from = a.p[2] + beside;
  const ulong q_from = a.p[0] + 2 * (ulong(head) * a.n[0] + query) * size;
  const uint within = uint(a.p[5]), last = a.n[1] + query, end = ((last + rows - 1) | within) + 1;
  uint key = last + 1 - min(last + 1, a.n[9]);
#else
  const uint size = a.n[2], numbers = size, parts = size / LANES;
  const uint head = group / tiles / parts, first = group / tiles % parts * LANES, rows = min(64u, a.n[0] - min(a.n[0], query));
  if (rows == 0 || head >= a.n[3]) return;
  const ulong beside = 2 * ulong(head / a.n[4]) * a.n[1] * size, k_from = a.p[1] + beside, v_from = a.p[2] + beside;
  const ulong q_from = a.p[0] + 2 * (ulong(head) * a.n[0] + query) * size;
  const uint end = a.n[1];
  uint key = 0;
#endif
  const uint wide = LANES / 4;
  threadgroup half4* q = (threadgroup half4*)s;
  threadgroup half4* k = q + 64 * wide;
  threadgroup half4* v = k + 32 * wide;
  // The keys have been used when the scores are written down.
  threadgroup float* p = LANES == 128 ? (threadgroup float*)k : (threadgroup float*)(v + 32 * wide);
  p += simd * 16 * 32;
  threadgroup const half* my_q = s + simd * 16 * LANES;

  simdgroup_float8x8 out[2][LANES / 8];
  for (uint m = 0; m < 2; m++) for (uint n = 0; n < LANES / 8; n++) out[m][n] = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
  float most[16], sum[16];
  for (uint r = 0; r < 16; r++) { most[r] = least; sum[r] = 0; }

  for (bool start = true; key < end; key += 32, start = false) {
    simdgroup_float8x8 c[2][4];
    for (uint m = 0; m < 2; m++) for (uint n = 0; n < 4; n++) c[m][n] = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    for (uint from = 0; from < size; from += LANES) {
      if (start || size > LANES) for (uint i = t; i < 64 * wide; i += 128) {
        const uint row = i / wide, at = from + i % wide * 4;
        const bool good = row < rows && at < size;
#if PART == 7
        q[i] = good ? *(device const half4*)(q_from + 2 * (ulong(row) * size + at)) : half4(0);
#else
        q[i] = good ? number(q_from + 2 * (ulong(row) * size + at)) : half4(0);
#endif
      }
      for (uint i = t; i < 32 * wide; i += 128) {
        const uint row = key + i / wide, at = from + i % wide * 4, own = first + i % wide * 4;
#if PART == 7
        k[i] = row < end && at < size ? kept(k_from, size, a.n[7], row, at) : half4(0);
        if (from == 0) v[i] = row < end && own < size ? kept(v_from, size, a.n[7], row, own) : half4(0);
#else
        k[i] = row < end ? number(k_from + 2 * (ulong(row) * size + at)) : half4(0);
        if (from == 0) v[i] = row < end ? number(v_from + 2 * (ulong(row) * size + own)) : half4(0);
#endif
      }
      WAIT;
      for (uint l = 0; l < LANES && from + l < size; l += 8) {
        simdgroup_half8x8 x[2], y[4];
        for (uint m = 0; m < 2; m++) simdgroup_load(x[m], my_q + m * 8 * LANES + l, LANES);
        for (uint n = 0; n < 4; n++) simdgroup_load(y[n], (threadgroup const half*)k + n * 8 * LANES + l, LANES, ulong2(0), true);
        for (uint m = 0; m < 2; m++) for (uint n = 0; n < 4; n++) simdgroup_multiply_accumulate(c[m][n], x[m], y[n], c[m][n]);
      }
      WAIT;
    }
    for (uint m = 0; m < 2; m++) for (uint n = 0; n < 4; n++) simdgroup_store(c[m][n], p + m * 8 * 32 + n * 8, 32);
    simdgroup_barrier(mem_flags::mem_threadgroup);

    // A thread has the scores of one key with the 16 queries.
    float score[16], by[16];
    bool same = true;
    const uint column = key + lane;
    for (uint r = 0; r < 16; r++) {
      const uint own = query + simd * 16 + r;
#if PART == 7
      const uint place = a.n[1] + own;
      const bool seen = column <= (place | within) && column < end && place < column + a.n[9];
      float x = p[r * 32 + lane] * a.f[0];
      if (a.f[1] != 0) x = a.f[1] * (2 / (1 + exp(-2 * x / a.f[1])) - 1);
#else
      const bool seen = column < end && (a.n[6] == 0 || column <= own);
      const float x = p[r * 32 + lane] * a.f[0];
#endif
      score[r] = seen ? x : least;
      const float top = max(most[r], simd_max(score[r]));
      by[r] = exp(most[r] - top);
      same = same && (by[r] == 1 || most[r] == least);
      most[r] = top;
      sum[r] *= by[r];
    }
    // (What was summed before the first score is nothing and stays so.)
    if (!same) {
      for (uint i = lane; i < 2 * 64; i += 32) p[i / 64 * 8 * 32 + i % 64 / 8 * 32 + i % 8] = i % 64 / 8 == i % 8 ? by[i / 64 * 8 + i % 8] : 0.0f;
      simdgroup_barrier(mem_flags::mem_threadgroup);
      for (uint m = 0; m < 2; m++) {
        simdgroup_float8x8 d;
        simdgroup_load(d, p + m * 8 * 32, 32);
        for (uint n = 0; n < LANES / 8; n++) out[m][n] = d * out[m][n];
      }
      simdgroup_barrier(mem_flags::mem_threadgroup);
    }
    for (uint r = 0; r < 16; r++) {
      const float share = score[r] == least ? 0.0f : exp(score[r] - most[r]);
      sum[r] += simd_sum(share);
      p[r * 32 + lane] = share;
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (uint h = 0; h < 4; h++) {
      simdgroup_float8x8 x[2];
      for (uint m = 0; m < 2; m++) simdgroup_load(x[m], p + m * 8 * 32 + h * 8, 32);
      for (uint n = 0; n < LANES / 8; n++) {
        simdgroup_half8x8 y;
        simdgroup_load(y, (threadgroup const half*)v + h * 8 * LANES + n * 8, LANES);
        for (uint m = 0; m < 2; m++) simdgroup_multiply_accumulate(out[m][n], x[m], y, out[m][n]);
      }
    }
    WAIT;
  }
  WAIT;
  // Now all of the memory is free for the results.
  threadgroup float* to = (threadgroup float*)s + simd * 16 * LANES;
  for (uint m = 0; m < 2; m++) for (uint n = 0; n < LANES / 8; n++) simdgroup_store(out[m][n], to + m * 8 * LANES + n * 8, LANES);
  simdgroup_barrier(mem_flags::mem_threadgroup);
  for (uint i = lane; i < 16 * LANES; i += 32) {
    const uint r = i / LANES, own = query + simd * 16 + r, l = first + i % LANES;
    if (own >= a.n[0] || l >= numbers) continue;
    const float x = to[i] / sum[r];
#if PART == 7
    const ulong place = ulong(own) * a.n[5] + head * numbers + l;
    if (a.n[8] == 0) ((device float*)a.p[3])[place] = x;
    else if (a.n[8] == 1) { const uint b = as_type<uint>(x); ((device ushort*)a.p[3])[place] = ushort((b + 0x7fff + ((b >> 16) & 1)) >> 16); }
    else ((device half*)a.p[3])[place] = half(x);
#else
    ((device float*)a.p[3])[ulong(own) * a.n[5] + head * size + l] = x;
#endif
  }
}
#endif
