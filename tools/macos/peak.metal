// What the chip does at most: products of 8 x 8 matrices that stay in registers.
#include <metal_stdlib>
using namespace metal;
kernel void peak(device float* out [[buffer(0)]], uint t [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
  simdgroup_half8x8 a = make_filled_simdgroup_matrix<half, 8, 8>(0.01h), b = make_filled_simdgroup_matrix<half, 8, 8>(0.02h);
  simdgroup_float8x8 c[8];
  for (uint i = 0; i < 8; i++) c[i] = make_filled_simdgroup_matrix<float, 8, 8>(float(t));
  for (uint n = 0; n < 2000; n++) for (uint i = 0; i < 8; i++) simdgroup_multiply_accumulate(c[i], a, b, c[i]);
  threadgroup_barrier(mem_flags::mem_none);
  simdgroup_float8x8 s = c[0];
  const simdgroup_float8x8 one = make_diagonal_simdgroup_matrix<float, 8, 8>(1.0f);
  for (uint i = 1; i < 8; i++) simdgroup_multiply_accumulate(s, c[i], one, s);
  simdgroup_store(s, out + t / 32 * 64, 8);
}
