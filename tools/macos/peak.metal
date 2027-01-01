// Where the time of a product goes. x: ROWS x IN half, w: OUT x IN half, out = x . w^T float.
#include <metal_stdlib>
using namespace metal;
constant uint IN = 2048, ROWS = 512, OUT = 2048;
#ifndef T
#define T float
#endif
#define M8 simdgroup_matrix<T, 8, 8>
#if V <= 3
// SG simdgroups in a block; the sides are copied to threadgroup memory as T.
#if V == 0
constant uint sgs = 4;
#else
constant uint sgs = 1;
#endif
constant uint side = sgs == 4 ? 64 : 32;
kernel void run(device const half* xs [[buffer(0)]], device const half* ws [[buffer(1)]], device float* out [[buffer(2)]], uint2 t2 [[thread_position_in_threadgroup]], uint2 g [[threadgroup_position_in_grid]], uint simd [[simdgroup_index_in_threadgroup]], threadgroup T* s [[threadgroup(0)]]) {
  const uint t = t2.x, row = g.x * side, column = g.y * side;
  simdgroup_float8x8 c[4][4];
  for (uint m = 0; m < 4; m++) for (uint n = 0; n < 4; n++) c[m][n] = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
  threadgroup T* x = s + simd / 2 * 32 * D; threadgroup T* w = s + side * D + simd % 2 * 32 * D;
  for (uint k = 0; k < IN; k += D) {
#if V != 3
    if (k == 0 || FILL) {
      for (uint u = t; u < 2 * side; u += 32 * sgs) {
        device const half4* at = (device const half4*)(u < side ? xs + (row + u) * IN + k : ws + (column + u - side) * IN + k);
        threadgroup vec<T, 4>* to = (threadgroup vec<T, 4>*)(s + u * D);
        for (uint i = 0; i < D / 4; i++) to[i] = vec<T, 4>(at[i]);
      }
      threadgroup_barrier(mem_flags::mem_threadgroup);
    }
#endif
    for (uint j = 0; j < D; j += 8) {
      M8 l[4], r[4];
      for (uint i = 0; i < 4; i++) {
#if V == 3
        simdgroup_load(l[i], (device const T*)xs + (row + i * 8) * IN + k + j, IN);
        simdgroup_load(r[i], (device const T*)ws + (column + i * 8) * IN + k + j, IN, ulong2(0), true);
#else
        simdgroup_load(l[i], x + i * 8 * D + j, D);
        simdgroup_load(r[i], w + i * 8 * D + j, D, ulong2(0), true);
#endif
      }
      for (uint m = 0; m < 4; m++) for (uint n = 0; n < 4; n++) simdgroup_multiply_accumulate(c[m][n], l[m], r[n], c[m][n]);
    }
#if V != 3
    if (FILL) threadgroup_barrier(mem_flags::mem_threadgroup);
#endif
  }
  device float* to = out + (row + simd / 2 * 32) * OUT + column + simd % 2 * 32;
  for (uint m = 0; m < 4; m++) for (uint n = 0; n < 4; n++) simdgroup_store(c[m][n], to + m * 8 * OUT + n * 8, OUT);
}
#endif
