//! qwen35 GPU kernels â€” CUDA-C source strings + a numerical self-test.
//!
//! These kernels are the GPU half of the quantized-resident executor: weights
//! stay Q4_K/Q6_K in VRAM and each kernel expands one weight tensor to F32 in a
//! reused device scratch buffer, which `cublasSgemm` then consumes. The bit
//! layout below MUST match `quantized_linear.sig` exactly (canonical GGML
//! Q4_K/Q6_K), so `selfTestDequant` cross-checks GPU output against the host
//! `dequantizeQ4K`/`dequantizeQ6K` on a caller-supplied real block.
//!
//! Nothing here allocates: the caller owns all device memory and host scratch.
//! Everything degrades â€” if `cuda.kernelsAvailable()` is false the self-test
//! returns a nonzero stage code and the executor refuses the GPU path.

const cuda = @import("matmul_cuda");
const quantized = @import("quantized_linear");

pub const QK_K: usize = quantized.QK_K; // 256 elements per super-block
pub const Q4_K_BLOCK_BYTES: usize = quantized.Q4_K_BLOCK_BYTES; // 144
pub const Q6_K_BLOCK_BYTES: usize = quantized.Q6_K_BLOCK_BYTES; // 210

/// CUDA-C source for both dequant kernels. One CUDA block per 256-element
/// GGML super-block; 256 threads per block, each thread writes one output
/// element. `nblocks` is the number of super-blocks in the tensor.
///
/// Q4_K super-block (144 B): d(f16)@0, dmin(f16)@2, scales[12]@4, quants[128]@16.
///   6-bit scale/min packing matches ggml's get_scale_min_k4.
///   value = d*scale*nibble - dmin*min.
/// Q6_K super-block (210 B): ql[128]@0, qh[64]@128, scales[16 i8]@192, d(f16)@208.
///   value = d * (i8)scale * ((6-bit)-32).
pub const dequant_src: [*:0]const u8 =
    \\// ---- half -> float (IEEE, matches quantized_linear.f16ToF32) ----
    \\__device__ __forceinline__ float f16f(unsigned short h){
    \\  unsigned int sign = (unsigned int)(h >> 15) << 31;
    \\  unsigned int exp  = (h >> 10) & 0x1f;
    \\  unsigned int man  = h & 0x3ff;
    \\  unsigned int bits;
    \\  if (exp == 0){
    \\    if (man == 0){ bits = sign; }
    \\    else {
    \\      int shift = 0;
    \\      while ((man & 0x400) == 0){ man <<= 1; shift++; }
    \\      bits = sign | ((unsigned)(127-14-shift) << 23) | ((man & 0x3ff) << 13);
    \\    }
    \\  } else if (exp == 31){
    \\    bits = sign | 0x7f800000u | (man << 13);
    \\  } else {
    \\    bits = sign | ((exp + (127-15)) << 23) | (man << 13);
    \\  }
    \\  return __int_as_float((int)bits);
    \\}
    \\
    \\// ggml Q4_K 6-bit scale/min unpack for one of 8 groups.
    \\__device__ __forceinline__ void q4k_scale_min(const unsigned char* s, int g, int* sc, int* mn){
    \\  if (g < 4){ *sc = s[g] & 63; *mn = s[g+4] & 63; }
    \\  else {
    \\    *sc = (s[g+4] & 0x0f) | ((s[g-4] >> 6) << 4);
    \\    *mn = (s[g+4] >> 4)  | ((s[g]   >> 6) << 4);
    \\  }
    \\}
    \\
    \\extern "C" __global__ void dequant_q4k(const unsigned char* __restrict__ blocks,
    \\                                       float* __restrict__ out, int nblocks){
    \\  int b = blockIdx.x;            // super-block index
    \\  if (b >= nblocks) return;
    \\  int lane = threadIdx.x;        // 0..255 output element within the block
    \\  const unsigned char* blk = blocks + (size_t)b * 144;
    \\  float d    = f16f(*(const unsigned short*)(blk + 0));
    \\  float dmin = f16f(*(const unsigned short*)(blk + 2));
    \\  const unsigned char* scales = blk + 4;
    \\  const unsigned char* quants = blk + 16;
    \\  // Element `lane` lives in pair = lane/64, half = (lane%64)>=32, within = lane%32.
    \\  int pair  = lane >> 6;         // 0..3
    \\  int rem   = lane & 63;
    \\  int high  = rem >> 5;          // 0 low-nibble half, 1 high-nibble half
    \\  int within= rem & 31;          // 0..31
    \\  int group = pair * 2 + high;   // 0..7
    \\  int sc, mn; q4k_scale_min(scales, group, &sc, &mn);
    \\  unsigned char qb = quants[pair * 32 + within];
    \\  int q = high ? (qb >> 4) : (qb & 0x0f);
    \\  out[(size_t)b * 256 + lane] = d * (float)sc * (float)q - dmin * (float)mn;
    \\}
    \\
    \\extern "C" __global__ void dequant_q6k(const unsigned char* __restrict__ blocks,
    \\                                       float* __restrict__ out, int nblocks){
    \\  int b = blockIdx.x;
    \\  if (b >= nblocks) return;
    \\  int lane = threadIdx.x;        // 0..255
    \\  const unsigned char* blk = blocks + (size_t)b * 210;
    \\  const unsigned char* ql = blk + 0;
    \\  const unsigned char* qh = blk + 128;
    \\  const signed char*   sc = (const signed char*)(blk + 192);
    \\  float d = f16f(*(const unsigned short*)(blk + 208));
    \\  // ggml Q6_K layout: two halves of 128 elems. Within a half, 4 sub-lanes
    \\  // (offsets 0,32,64,96) share ql/qh bytes; scale index = base + {0,2,4,6}.
    \\  int half   = lane >> 7;        // 0..1
    \\  int within = lane & 127;       // 0..127
    \\  int sub    = within >> 5;      // 0..3 -> which of the 4 packed values
    \\  int idx    = within & 31;      // 0..31 within the 32-wide lane group
    \\  int ql_off = half * 64;
    \\  int qh_off = half * 32;
    \\  int sc_off = half * 8;
    \\  int scale_lane = idx / 16;     // matches host: lane/16 over the 32-group
    \\  unsigned char hbyte = qh[qh_off + idx];
    \\  int qv;
    \\  if      (sub == 0) qv = (ql[ql_off + idx]      & 0x0f) | (((hbyte >> 0) & 3) << 4);
    \\  else if (sub == 1) qv = (ql[ql_off + 32 + idx] & 0x0f) | (((hbyte >> 2) & 3) << 4);
    \\  else if (sub == 2) qv = (ql[ql_off + idx]      >> 4)   | (((hbyte >> 4) & 3) << 4);
    \\  else               qv = (ql[ql_off + 32 + idx] >> 4)   | (((hbyte >> 6) & 3) << 4);
    \\  int scv = (int)sc[sc_off + scale_lane + sub * 2];
    \\  out[(size_t)b * 256 + lane] = d * (float)scv * (float)(qv - 32);
    \\}
    \\
    \\// ---- fused dequant + matvec: out[row] = sum_c W[row][c] * in[c] ----
    \\// One warp per output row; 32 lanes cooperate over
    \\// the row's k elements (k must be a multiple of 256). Warp-shuffle reduction.
    \\// Weight is row-major: row `r` starts at r * (k/256) * block_bytes.
    \\extern "C" __global__ void matvec_q4k(const unsigned char* __restrict__ w,
    \\                                      const float* __restrict__ in,
    \\                                      float* __restrict__ out, int k, int n){
    \\  const int row = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32;
    \\  if (row >= n) return;
    \\  const int lane = threadIdx.x & 31;
    \\  const int nb = k >> 8;
    \\  const unsigned char* rowp = w + (size_t)row * nb * 144;
    \\  float sums[8] = {};
    \\  for (int bk = 0; bk < nb; ++bk){
    \\    const unsigned char* blk = rowp + (size_t)bk * 144;
    \\    const float d = f16f(*(const unsigned short*)(blk));
    \\    const float dmin = f16f(*(const unsigned short*)(blk + 2));
    \\    const float* x = in + bk * 256 + lane;
    \\    #pragma unroll
    \\    for (int pair = 0; pair < 4; ++pair) {
    \\      const int packed = blk[16 + pair * 32 + lane];
    \\      int scale_lo, min_lo, scale_hi, min_hi;
    \\      q4k_scale_min(blk + 4, pair * 2, &scale_lo, &min_lo);
    \\      q4k_scale_min(blk + 4, pair * 2 + 1, &scale_hi, &min_hi);
    \\      const float lo = d * (float)scale_lo * (float)(packed & 15) - dmin * (float)min_lo;
    \\      const float hi = d * (float)scale_hi * (float)(packed >> 4) - dmin * (float)min_hi;
    \\      sums[2 * pair] += lo * x[64 * pair];
    \\      sums[2 * pair + 1] += hi * x[64 * pair + 32];
    \\    }
    \\  }
    \\  float acc = 0.0f;
    \\  #pragma unroll
    \\  for (int i = 0; i < 8; ++i) acc += sums[i];
    \\  for (int s = 16; s > 0; s >>= 1) acc += __shfl_down_sync(0xffffffff, acc, s);
    \\  if (lane == 0) out[row] = acc;
    \\}
    \\
    \\extern "C" __global__ void matvec_q6k(const unsigned char* __restrict__ w,
    \\                                      const float* __restrict__ in,
    \\                                      float* __restrict__ out, int k, int n){
    \\  const int row = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32;
    \\  if (row >= n) return;
    \\  const int lane = threadIdx.x & 31;
    \\  const int nb = k >> 8;
    \\  const unsigned char* rowp = w + (size_t)row * nb * 210;
    \\  float sums[8] = {};
    \\  for (int bk = 0; bk < nb; ++bk){
    \\    const unsigned char* blk = rowp + (size_t)bk * 210;
    \\    const float d = f16f(*(const unsigned short*)(blk + 208));
    \\    const signed char* scales = (const signed char*)(blk + 192) + lane / 16;
    \\    const float* x = in + bk * 256 + lane;
    \\    #pragma unroll
    \\    for (int half = 0; half < 2; ++half){
    \\      const int lo0 = blk[half * 64 + lane];
    \\      const int lo1 = blk[half * 64 + 32 + lane];
    \\      const int hi = blk[128 + half * 32 + lane];
    \\      const int q0 = ((lo0 & 15) | ((hi & 3) << 4)) - 32;
    \\      const int q1 = ((lo1 & 15) | (((hi >> 2) & 3) << 4)) - 32;
    \\      const int q2 = ((lo0 >> 4) | (((hi >> 4) & 3) << 4)) - 32;
    \\      const int q3 = ((lo1 >> 4) | ((hi >> 6) << 4)) - 32;
    \\      sums[4 * half] += (d * (float)scales[8 * half] * (float)q0) * x[128 * half];
    \\      sums[4 * half + 1] += (d * (float)scales[8 * half + 2] * (float)q1) * x[128 * half + 32];
    \\      sums[4 * half + 2] += (d * (float)scales[8 * half + 4] * (float)q2) * x[128 * half + 64];
    \\      sums[4 * half + 3] += (d * (float)scales[8 * half + 6] * (float)q3) * x[128 * half + 96];
    \\    }
    \\  }
    \\  float acc = 0.0f;
    \\  #pragma unroll
    \\  for (int i = 0; i < 8; ++i) acc += sums[i];
    \\  for (int s = 16; s > 0; s >>= 1) acc += __shfl_down_sync(0xffffffff, acc, s);
    \\  if (lane == 0) out[row] = acc;
    \\}
    \\struct PackedInput {
    \\  float scale;
    \\  signed char values[32];
    \\};
    \\
    \\extern "C" __global__ void quantize_dot_input(const float* in, PackedInput* out) {
    \\  const int lane = threadIdx.x & 31;
    \\  const int group = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32;
    \\  const float value = in[group * 32 + lane];
    \\  float max_abs = fabsf(value);
    \\  for (int step = 16; step > 0; step >>= 1)
    \\    max_abs = fmaxf(max_abs, __shfl_xor_sync(0xffffffff, max_abs, step));
    \\  const float scale = max_abs * (1.0f / 127.0f);
    \\  if (lane == 0) out[group].scale = scale;
    \\  const float inv = max_abs == 0.0f ? 0.0f : 127.0f / max_abs;
    \\  out[group].values[lane] = (signed char)__float2int_rn(value * inv);
    \\}
    \\
    \\__device__ __forceinline__ float dot_group(const unsigned char* block, const PackedInput* x,
    \\                                            int group, int word, float d, float dmin) {
    \\  const int xq = ((const int*)x[group].values)[word];
    \\  const unsigned int bytes = ((const unsigned int*)(block + 16 + (group / 2) * 32))[word];
    \\  const int weight = (bytes >> ((group & 1) * 4)) & 0x0f0f0f0f;
    \\  int sc, mn;
    \\  q4k_scale_min(block + 4, group, &sc, &mn);
    \\  return x[group].scale * (d * (float)sc * (float)__dp4a(weight, xq, 0) -
    \\                           dmin * (float)mn * (float)__dp4a(0x01010101, xq, 0));
    \\}
    \\
    \\__device__ __forceinline__ void matvec_dot(const unsigned char* w, const PackedInput* x,
    \\                                           float* out, int k, int n) {
    \\  const int row = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32;
    \\  if (row >= n) return;
    \\  const int lane = threadIdx.x & 31;
    \\  const int blocks = k / 256;
    \\  const int stride = 144;
    \\  const int group = lane / 8;
    \\  const int word = lane & 7;
    \\  const unsigned char* weights = w + (size_t)row * blocks * stride;
    \\  float lo = 0.0f, hi = 0.0f;
    \\  for (int b = 0; b < blocks; ++b) {
    \\    const unsigned char* block = weights + b * stride;
    \\    const float d = f16f(*(const unsigned short*)(block));
    \\    const float dmin = f16f(*(const unsigned short*)(block + 2));
    \\    lo += dot_group(block, x + b * 8, group, word, d, dmin);
    \\    hi += dot_group(block, x + b * 8, group + 4, word, d, dmin);
    \\  }
    \\  float sum = lo + hi;
    \\  for (int step = 16; step > 0; step >>= 1) sum += __shfl_down_sync(0xffffffff, sum, step);
    \\  if (lane == 0) out[row] = sum;
    \\}
    \\
    \\extern "C" __global__ void matvec_q4k_dot(const unsigned char* w, const PackedInput* x, float* out, int k, int n) {
    \\  matvec_dot(w, x, out, k, n);
    \\}
    \\
    \\__device__ __forceinline__ unsigned short f32_to_half(float f) {
    \\  unsigned short h;
    \\  asm("cvt.rn.f16.f32 %0, %1;" : "=h"(h) : "f"(f));
    \\  return h;
    \\}
    \\
    \\__device__ __forceinline__ float fast_half(unsigned short h) {
    \\  float result;
    \\  asm("cvt.f32.f16 %0, %1;" : "=f"(result) : "h"(h));
    \\  return result;
    \\}
    \\
    \\template<bool Q4>
    \\__device__ __forceinline__ void expand_prefill_block(const unsigned char* block, unsigned short* out, int lane) {
    \\  if (Q4) {
    \\    const float d = fast_half(*(const unsigned short*)block);
    \\    const float dmin = fast_half(*(const unsigned short*)(block + 2));
    \\    #pragma unroll
    \\    for (int pair = 0; pair < 4; ++pair) {
    \\      const int packed = block[16 + pair * 32 + lane];
    \\      int sl, ml, sh, mh;
    \\      q4k_scale_min(block + 4, pair * 2, &sl, &ml);
    \\      q4k_scale_min(block + 4, pair * 2 + 1, &sh, &mh);
    \\      out[pair * 64 + lane] = f32_to_half(d * (float)sl * (float)(packed & 15) - dmin * (float)ml);
    \\      out[pair * 64 + 32 + lane] = f32_to_half(d * (float)sh * (float)(packed >> 4) - dmin * (float)mh);
    \\    }
    \\  } else {
    \\    const float d = fast_half(*(const unsigned short*)(block + 208));
    \\    const signed char* scales = (const signed char*)(block + 192) + lane / 16;
    \\    #pragma unroll
    \\    for (int half = 0; half < 2; ++half) {
    \\      const int lo0 = block[half * 64 + lane];
    \\      const int lo1 = block[half * 64 + lane + 32];
    \\      const int hi = block[128 + half * 32 + lane];
    \\      const int q0 = ((lo0 & 15) | ((hi & 3) << 4)) - 32;
    \\      const int q1 = ((lo1 & 15) | (((hi >> 2) & 3) << 4)) - 32;
    \\      const int q2 = ((lo0 >> 4) | (((hi >> 4) & 3) << 4)) - 32;
    \\      const int q3 = ((lo1 >> 4) | ((hi >> 6) << 4)) - 32;
    \\      out[half * 128 + lane] = f32_to_half(d * (float)scales[half * 8] * (float)q0);
    \\      out[half * 128 + lane + 32] = f32_to_half(d * (float)scales[half * 8 + 2] * (float)q1);
    \\      out[half * 128 + lane + 64] = f32_to_half(d * (float)scales[half * 8 + 4] * (float)q2);
    \\      out[half * 128 + lane + 96] = f32_to_half(d * (float)scales[half * 8 + 6] * (float)q3);
    \\    }
    \\  }
    \\}
    \\
    \\__device__ __forceinline__ void mma16x8(const unsigned int (&a)[4], unsigned int b0,
    \\                                      unsigned int b1, float (&c)[4]) {
    \\  asm("mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%0,%1,%2,%3},"
    \\      " {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};"
    \\      : "+f"(c[0]), "+f"(c[1]), "+f"(c[2]), "+f"(c[3])
    \\      : "r"(a[0]), "r"(a[1]), "r"(a[2]), "r"(a[3]), "r"(b0), "r"(b1));
    \\}
    \\
    \\// One CTA handles 64 weight rows; all prompt positions reuse the same
    \\// dequantized block in shared memory. The padding avoids shared-bank aliasing.
    \\template<bool Q4>
    \\__device__ __forceinline__ void prefill_mma(const unsigned char* w, const float* x,
    \\                                           float* out, int width, int rows, int tokens,
    \\                                           unsigned short* tile_w, unsigned short* tile_x) {
    \\  const int warps = 4;
    \\  const int tile_rows = 64;
    \\  const int pitch = 264;
    \\  const int tid = threadIdx.x;
    \\  const int warp = tid / 32;
    \\  const int lane = tid & 31;
    \\  const int group = lane / 4;
    \\  const int pair = (lane & 3) * 2;
    \\  const int row_base = blockIdx.x * tile_rows;
    \\  const int blocks = width / 256;
    \\  const int weight_bytes = Q4 ? 144 : 210;
    \\  float acc[8][4] = {};
    \\
    \\  for (int block = 0; block < blocks; ++block) {
    \\    for (int r = warp; r < tile_rows; r += warps) {
    \\      unsigned short* row = tile_w + r * pitch;
    \\      if (row_base + r < rows) {
    \\        const unsigned char* source = w + ((size_t)(row_base + r) * blocks + block) * weight_bytes;
    \\        expand_prefill_block<Q4>(source, row, lane);
    \\      } else {
    \\        for (int i = lane; i < 256; i += 32) row[i] = 0;
    \\      }
    \\    }
    \\    for (int i = tid; i < ((tokens + 7) & ~7) * 256; i += 128) {
    \\      const int t = i / 256;
    \\      const int col = i & 255;
    \\      tile_x[t * pitch + col] = t < tokens ? f32_to_half(x[(size_t)t * width + block * 256 + col]) : 0;
    \\    }
    \\    __syncthreads();
    \\
    \\    const unsigned short* w0 = tile_w + (warp * 16 + group) * pitch + pair;
    \\    const unsigned short* w1 = w0 + 8 * pitch;
    \\    for (int k = 0; k < 256; k += 16) {
    \\      const unsigned int a[4] = {
    \\        *(const unsigned int*)(w0 + k), *(const unsigned int*)(w1 + k),
    \\        *(const unsigned int*)(w0 + k + 8), *(const unsigned int*)(w1 + k + 8),
    \\      };
    \\      #pragma unroll
    \\      for (int t = 0; t < 8; ++t) {
    \\        if (t * 8 < tokens) {
    \\          const unsigned short* b = tile_x + (t * 8 + group) * pitch + k + pair;
    \\          mma16x8(a, *(const unsigned int*)b, *(const unsigned int*)(b + 8), acc[t]);
    \\        }
    \\      }
    \\    }
    \\    __syncthreads();
    \\  }
    \\
    \\  const int r0 = row_base + warp * 16 + group;
    \\  const int r1 = r0 + 8;
    \\  #pragma unroll
    \\  for (int t = 0; t < 8; ++t) {
    \\    const int token0 = t * 8 + pair;
    \\    if (token0 < tokens) {
    \\      if (r0 < rows) out[(size_t)token0 * rows + r0] = acc[t][0];
    \\      if (r1 < rows) out[(size_t)token0 * rows + r1] = acc[t][2];
    \\    }
    \\    if (token0 + 1 < tokens) {
    \\      if (r0 < rows) out[(size_t)(token0 + 1) * rows + r0] = acc[t][1];
    \\      if (r1 < rows) out[(size_t)(token0 + 1) * rows + r1] = acc[t][3];
    \\    }
    \\  }
    \\}
    \\
    \\extern "C" __global__ void prefill_q4k_mma(const unsigned char* w, const float* x, float* out,
    \\                                            int width, int rows, int tokens) {
    \\  extern __shared__ __align__(4) unsigned short storage[];
    \\  prefill_mma<true>(w, x, out, width, rows, tokens, storage, storage + 64 * 264);
    \\}
    \\
    \\extern "C" __global__ void prefill_q6k_mma(const unsigned char* w, const float* x, float* out,
    \\                                            int width, int rows, int tokens) {
    \\  extern __shared__ __align__(4) unsigned short storage[];
    \\  prefill_mma<false>(w, x, out, width, rows, tokens, storage, storage + 64 * 264);
    \\}
    \\// Q4_K affine terms stay in F32; only the 32-value dot is integer.
    \\struct PrefillQ8Block {
    \\  float scale;
    \\  float scaled_sum;
    \\  signed char values[32];
    \\};
    \\
    \\extern "C" __global__ void quantize_prefill_q8(const float* in, PrefillQ8Block* out,
    \\                                               int width, int tokens, int groups) {
    \\  const int lane = threadIdx.x & 31;
    \\  const int g = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32;
    \\  if (g >= groups) return;
    \\  const int offset = g * 32 + lane;
    \\  const float value = offset < width * tokens ? in[offset] : 0.0f;
    \\  float peak = fabsf(value);
    \\  for (int step = 16; step > 0; step >>= 1)
    \\    peak = fmaxf(peak, __shfl_xor_sync(0xffffffff, peak, step));
    \\  const float scale = peak * (1.0f / 127.0f);
    \\  const int q = peak == 0.0f ? 0 : __float2int_rn(value * (127.0f / peak));
    \\  int sum = q;
    \\  for (int step = 16; step > 0; step >>= 1)
    \\    sum += __shfl_down_sync(0xffffffff, sum, step);
    \\  const int groups_per_token = width / 32;
    \\  const int padded = (tokens + 7) & ~7;
    \\  const int dst = (g % groups_per_token) * padded + g / groups_per_token;
    \\  if (lane == 0) {
    \\    out[dst].scale = scale;
    \\    out[dst].scaled_sum = scale * (float)sum;
    \\  }
    \\  out[dst].values[lane] = (signed char)q;
    \\}
    \\
    \\__device__ __forceinline__ void q4_group_fragment(const unsigned char* block, int g, int lane,
    \\                                                  unsigned int* low, unsigned int* high,
    \\                                                  float* scale, float* offset) {
    \\  const unsigned int* words = (const unsigned int*)(block + 16 + (g / 2) * 32);
    \\  const int shift = (g & 1) * 4;
    \\  *low = (words[lane] >> shift) & 0x0f0f0f0f;
    \\  *high = (words[lane + 4] >> shift) & 0x0f0f0f0f;
    \\  int sc, mn;
    \\  q4k_scale_min(block + 4, g, &sc, &mn);
    \\  *scale = fast_half(*(const unsigned short*)block) * (float)sc;
    \\  *offset = fast_half(*(const unsigned short*)(block + 2)) * (float)mn;
    \\}
    \\
    \\__device__ __forceinline__ void i8_mma(const unsigned int (&a)[4],
    \\                                      unsigned int b0, unsigned int b1, int (&d)[4]) {
    \\  asm("mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32 {%0,%1,%2,%3},"
    \\      " {%4,%5,%6,%7}, {%8,%9}, {%10,%10,%10,%10};"
    \\      : "=r"(d[0]), "=r"(d[1]), "=r"(d[2]), "=r"(d[3])
    \\      : "r"(a[0]), "r"(a[1]), "r"(a[2]), "r"(a[3]), "r"(b0), "r"(b1), "r"(0));
    \\}
    \\
    \\extern "C" __global__ void prefill_q4k_i8(const unsigned char* w, const PrefillQ8Block* x,
    \\                                           float* out, int width, int rows, int tokens) {
    \\  const int warp = threadIdx.x / 32;
    \\  const int lane = threadIdx.x & 31;
    \\  const int row0 = blockIdx.x * 64 + warp * 16 + lane / 4;
    \\  const int row1 = row0 + 8;
    \\  const int word = lane & 3;
    \\  const int blocks = width / 256;
    \\  const int groups = width / 32;
    \\  const unsigned char* a0 = w + (size_t)min(row0, rows - 1) * blocks * 144;
    \\  const unsigned char* a1 = w + (size_t)min(row1, rows - 1) * blocks * 144;
    \\  float acc[8][4] = {};
    \\
    \\  for (int block = 0; block < blocks; ++block) {
    \\    for (int g = 0; g < 8; ++g) {
    \\      unsigned int a[4];
    \\      float scale0, scale1, offset0, offset1;
    \\      q4_group_fragment(a0 + block * 144, g, word, &a[0], &a[2], &scale0, &offset0);
    \\      q4_group_fragment(a1 + block * 144, g, word, &a[1], &a[3], &scale1, &offset1);
    \\      const int kg = block * 8 + g;
    \\      #pragma unroll
    \\      for (int tile = 0; tile < 8; ++tile) {
    \\        if (tile * 8 < tokens) {
    \\          const PrefillQ8Block* col = x + (size_t)kg * ((tokens + 7) & ~7) + tile * 8;
    \\          const unsigned int* b = (const unsigned int*)col[lane / 4].values;
    \\          int dot[4];
    \\          i8_mma(a, b[word], b[word + 4], dot);
    \\          const PrefillQ8Block* x0 = col + word * 2;
    \\          const PrefillQ8Block* x1 = x0 + 1;
    \\          acc[tile][0] += scale0 * x0->scale * (float)dot[0] - offset0 * x0->scaled_sum;
    \\          acc[tile][1] += scale0 * x1->scale * (float)dot[1] - offset0 * x1->scaled_sum;
    \\          acc[tile][2] += scale1 * x0->scale * (float)dot[2] - offset1 * x0->scaled_sum;
    \\          acc[tile][3] += scale1 * x1->scale * (float)dot[3] - offset1 * x1->scaled_sum;
    \\        }
    \\      }
    \\    }
    \\  }
    \\
    \\  #pragma unroll
    \\  for (int tile = 0; tile < 8; ++tile) {
    \\    const int token0 = tile * 8 + word * 2;
    \\    if (token0 < tokens) {
    \\      if (row0 < rows) out[(size_t)token0 * rows + row0] = acc[tile][0];
    \\      if (row1 < rows) out[(size_t)token0 * rows + row1] = acc[tile][2];
    \\    }
    \\    if (token0 + 1 < tokens) {
    \\      if (row0 < rows) out[(size_t)(token0 + 1) * rows + row0] = acc[tile][1];
    \\      if (row1 < rows) out[(size_t)(token0 + 1) * rows + row1] = acc[tile][3];
    \\    }
    \\  }
    \\}
    \\// Copy the 36 original GGUF words per block into 16-row, word-major tiles.
    \\extern "C" __global__ void repack_q4k_tiles(const unsigned int* input, unsigned int* output,
    \\                                             int rows, int blocks) {
    \\  const int block = blockIdx.x % blocks;
    \\  const int base_row = (blockIdx.x / blocks) * 16;
    \\  unsigned int* tile = output + (size_t)blockIdx.x * (36 * 16);
    \\  for (int i = threadIdx.x; i < 36 * 16; i += blockDim.x) {
    \\    const int row = base_row + (i & 15);
    \\    const int word = i / 16;
    \\    tile[i] = row < rows ? input[((size_t)row * blocks + block) * 36 + word] : 0;
    \\  }
    \\}
    \\
    \\__device__ __forceinline__ void q4_swizzled_fragment(const unsigned int* tile, int row, int g, int lane,
    \\                                                      unsigned int* low, unsigned int* high,
    \\                                                      float* scale, float* offset) {
    \\  const int shift = (g & 1) * 4;
    \\  const int offset_word = 4 + (g / 2) * 8 + lane;
    \\  *low = (tile[offset_word * 16 + row] >> shift) & 0x0f0f0f0f;
    \\  *high = (tile[(offset_word + 4) * 16 + row] >> shift) & 0x0f0f0f0f;
    \\  const unsigned int lo = tile[16 + row], hi = tile[32 + row], packed = tile[48 + row];
    \\  const int s = (g & 3) * 8;
    \\  const int ql = lo >> s, qh = hi >> s, qp = packed >> s;
    \\  const int sc = g < 4 ? ql & 63 : (qp & 15) | (((ql >> 6) & 3) << 4);
    \\  const int mn = g < 4 ? qh & 63 : ((qp >> 4) & 15) | (((qh >> 6) & 3) << 4);
    \\  const unsigned int base = tile[row];
    \\  *scale = fast_half((unsigned short)base) * (float)sc;
    \\  *offset = fast_half((unsigned short)(base >> 16)) * (float)mn;
    \\}
    \\extern "C" __global__ void prefill_q4k_swizzled_i8(const unsigned int* w, const PrefillQ8Block* x,
    \\                                           float* out, int width, int rows, int tokens) {
    \\  const int warp = threadIdx.x / 32;
    \\  const int lane = threadIdx.x & 31;
    \\  const int row0 = blockIdx.x * 64 + warp * 16 + lane / 4;
    \\  if ((row0 & ~15) >= rows) return;
    \\  const int row1 = row0 + 8;
    \\  const int word = lane & 3;
    \\  const int blocks = width / 256;
    \\  const int groups = width / 32;
    \\  const unsigned int* tile_weights = w + ((size_t)blockIdx.x * 4 + warp) * blocks * 36 * 16;
    \\  float acc[8][4] = {};
    \\
    \\  for (int block = 0; block < blocks; ++block) {
    \\    for (int g = 0; g < 8; ++g) {
    \\      unsigned int a[4];
    \\      float scale0, scale1, offset0, offset1;
    \\      q4_swizzled_fragment(tile_weights + block * 36 * 16, lane / 4, g, word, &a[0], &a[2], &scale0, &offset0);
    \\      q4_swizzled_fragment(tile_weights + block * 36 * 16, lane / 4 + 8, g, word, &a[1], &a[3], &scale1, &offset1);
    \\      const int kg = block * 8 + g;
    \\      #pragma unroll
    \\      for (int tile = 0; tile < 8; ++tile) {
    \\        if (tile * 8 < tokens) {
    \\          const PrefillQ8Block* col = x + (size_t)kg * ((tokens + 7) & ~7) + tile * 8;
    \\          const unsigned int* b = (const unsigned int*)col[lane / 4].values;
    \\          int dot[4];
    \\          i8_mma(a, b[word], b[word + 4], dot);
    \\          const PrefillQ8Block* x0 = col + word * 2;
    \\          const PrefillQ8Block* x1 = x0 + 1;
    \\          acc[tile][0] += scale0 * x0->scale * (float)dot[0] - offset0 * x0->scaled_sum;
    \\          acc[tile][1] += scale0 * x1->scale * (float)dot[1] - offset0 * x1->scaled_sum;
    \\          acc[tile][2] += scale1 * x0->scale * (float)dot[2] - offset1 * x0->scaled_sum;
    \\          acc[tile][3] += scale1 * x1->scale * (float)dot[3] - offset1 * x1->scaled_sum;
    \\        }
    \\      }
    \\    }
    \\  }
    \\
    \\  #pragma unroll
    \\  for (int tile = 0; tile < 8; ++tile) {
    \\    const int token0 = tile * 8 + word * 2;
    \\    if (token0 < tokens) {
    \\      if (row0 < rows) out[(size_t)token0 * rows + row0] = acc[tile][0];
    \\      if (row1 < rows) out[(size_t)token0 * rows + row1] = acc[tile][2];
    \\    }
    \\    if (token0 + 1 < tokens) {
    \\      if (row0 < rows) out[(size_t)(token0 + 1) * rows + row0] = acc[tile][1];
    \\      if (row1 < rows) out[(size_t)(token0 + 1) * rows + row1] = acc[tile][3];
    \\    }
    \\  }
    \\}
    \\extern "C" __global__ void matvec_q4k_swizzled(const unsigned int* weights, const PackedInput* x,
    \\                                               float* out, int k, int n) {
    \\  const int lane = threadIdx.x & 31;
    \\  const int warp = threadIdx.x / 32;
    \\  const int row = blockIdx.x * 32 + warp * 8 + (lane & 7);
    \\  if ((row & ~7) >= n) return;
    \\  const int tile_row = row & 15;
    \\  const int word = lane / 8;
    \\  const int blocks = k / 256;
    \\  const unsigned int* matrix = weights + (size_t)(row / 16) * blocks * 36 * 16;
    \\  float acc[4] = {};
    \\
    \\  for (int b = 0; b < blocks; ++b) {
    \\    const unsigned int* tile = matrix + b * 36 * 16;
    \\    #pragma unroll
    \\    for (int pair = 0; pair < 4; ++pair) {
    \\      unsigned int a0, a1, b0, b1;
    \\      float scale0, scale1, offset0, offset1;
    \\      q4_swizzled_fragment(tile, tile_row, pair * 2, word, &a0, &a1, &scale0, &offset0);
    \\      q4_swizzled_fragment(tile, tile_row, pair * 2 + 1, word, &b0, &b1, &scale1, &offset1);
    \\      const PackedInput* x0 = x + b * 8 + pair * 2;
    \\      const PackedInput* x1 = x0 + 1;
    \\      const int* words0 = (const int*)x0->values;
    \\      const int* words1 = (const int*)x1->values;
    \\      const int x00 = words0[word], x01 = words0[word + 4];
    \\      const int x10 = words1[word], x11 = words1[word + 4];
    \\      acc[0] += x0->scale * (scale0 * (float)__dp4a((int)a0, x00, 0) - offset0 * (float)__dp4a(0x01010101, x00, 0));
    \\      acc[1] += x0->scale * (scale0 * (float)__dp4a((int)a1, x01, 0) - offset0 * (float)__dp4a(0x01010101, x01, 0));
    \\      acc[2] += x1->scale * (scale1 * (float)__dp4a((int)b0, x10, 0) - offset1 * (float)__dp4a(0x01010101, x10, 0));
    \\      acc[3] += x1->scale * (scale1 * (float)__dp4a((int)b1, x11, 0) - offset1 * (float)__dp4a(0x01010101, x11, 0));
    \\    }
    \\  }
    \\
    \\  float sum = (acc[0] + acc[1]) + (acc[2] + acc[3]);
    \\  sum += __shfl_down_sync(0xffffffff, sum, 16);
    \\  sum += __shfl_down_sync(0xffffffff, sum, 8);
    \\  if (word == 0 && row < n) out[row] = sum;
    \\}
    \\// 16 rows in word-major order. Fifty-two u32 words and one f16 scale per row.
    \\static constexpr int q6_tile_rows = 16;
    \\static constexpr int q6_tile_words = 840;
    \\
    \\extern "C" __global__ void repack_q6k_tiles(const unsigned short* src, unsigned int* out,
    \\                                           int rows, int blocks) {
    \\  const int block = blockIdx.x % blocks;
    \\  const int row_base = (blockIdx.x / blocks) * q6_tile_rows;
    \\  unsigned int* tile = out + (size_t)blockIdx.x * q6_tile_words;
    \\  for (int i = threadIdx.x; i < 52 * 16; i += blockDim.x) {
    \\    const int row = row_base + (i & 15);
    \\    const int word = i / 16;
    \\    unsigned int bits = 0;
    \\    if (row < rows) {
    \\      const unsigned short* raw = src + ((size_t)row * blocks + block) * 105 + word * 2;
    \\      bits = (unsigned int)raw[0] | ((unsigned int)raw[1] << 16);
    \\    }
    \\    tile[i] = bits;
    \\  }
    \\  if (threadIdx.x < 16) {
    \\    const int row = row_base + threadIdx.x;
    \\    unsigned short* scales = (unsigned short*)(tile + 52 * 16);
    \\    scales[threadIdx.x] = row < rows ? src[((size_t)row * blocks + block) * 105 + 104] : 0;
    \\  }
    \\}
    \\
    \\__device__ __forceinline__ float q6_block_scale(const unsigned int* tile, int row) {
    \\  return fast_half(((const unsigned short*)(tile + 52 * 16))[row]);
    \\}
    \\
    \\__device__ __forceinline__ int q6_scales(const unsigned int* tile, int row, int group) {
    \\  return tile[(48 + group / 2) * 16 + row] >> ((group & 1) * 16);
    \\}
    \\
    \\__device__ __forceinline__ unsigned int q6_word(const unsigned int* tile, int row, int group, int word) {
    \\  const int half = group / 4;
    \\  const int channel = group & 3;
    \\  const unsigned int lo = tile[(half * 16 + (channel & 1) * 8 + word) * 16 + row];
    \\  const unsigned int hi = tile[(32 + half * 8 + word) * 16 + row];
    \\  const unsigned int q = ((lo >> (channel / 2 * 4)) & 0x0f0f0f0f)
    \\                       | (((hi >> (channel * 2)) & 0x03030303) << 4);
    \\  // Extend each complemented bit 5 into the sign bits of its own byte.
    \\  return (q & 0x1f1f1f1f) | ((~q & 0x20202020) * 7U);
    \\}
    \\
    \\extern "C" __global__ void matvec_q6k_swizzled(const unsigned int* weights, const PackedInput* x,
    \\                                               float* out, int k, int n) {
    \\  const int lane = threadIdx.x & 31;
    \\  const int row = blockIdx.x * (blockDim.x / 4) + (threadIdx.x / 32) * 8 + (lane & 7);
    \\  if ((row & ~7) >= n) return;
    \\  const int tile_row = row & 15;
    \\  const int word = lane / 8;
    \\  const int blocks = k / 256;
    \\  const unsigned int* matrix = weights + (size_t)(row / 16) * blocks * q6_tile_words;
    \\  float acc0 = 0.0f, acc1 = 0.0f;
    \\  for (int block = 0; block < blocks; ++block) {
    \\    const unsigned int* tile = matrix + block * q6_tile_words;
    \\    const float d = q6_block_scale(tile, tile_row);
    \\    #pragma unroll
    \\    for (int group = 0; group < 8; ++group) {
    \\      const PackedInput* activation = x + block * 8 + group;
    \\      const int* words = (const int*)activation->values;
    \\      const int scale = q6_scales(tile, tile_row, group);
    \\      const int a = q6_word(tile, tile_row, group, word);
    \\      const int b = q6_word(tile, tile_row, group, word + 4);
    \\      const float mult = activation->scale * d;
    \\      acc0 += mult * (float)((signed char)scale * __dp4a(a, words[word], 0));
    \\      acc1 += mult * (float)((signed char)(scale >> 8) * __dp4a(b, words[word + 4], 0));
    \\    }
    \\  }
    \\  float sum = acc0 + acc1;
    \\  sum += __shfl_down_sync(0xffffffff, sum, 16);
    \\  sum += __shfl_down_sync(0xffffffff, sum, 8);
    \\  if (word == 0 && row < n) out[row] = sum;
    \\}
    \\
    \\__device__ __forceinline__ void q6_mma16(unsigned int a0, unsigned int a1, unsigned int b, int (&out)[4]) {
    \\  asm("mma.sync.aligned.m16n8k16.row.col.s32.s8.s8.s32 {%0,%1,%2,%3},"
    \\      " {%4,%5}, {%6}, {0,0,0,0};"
    \\      : "=r"(out[0]), "=r"(out[1]), "=r"(out[2]), "=r"(out[3])
    \\      : "r"(a0), "r"(a1), "r"(b));
    \\}
    \\
    \\extern "C" __global__ void prefill_q6k_swizzled_i8(const unsigned int* w, const PrefillQ8Block* x,
    \\                                                   float* out, int width, int rows, int tokens) {
    \\  const int warp = threadIdx.x / 32;
    \\  const int lane = threadIdx.x & 31;
    \\  const int tile_row = blockIdx.x * 64 + warp * 16;
    \\  if (tile_row >= rows) return;
    \\  const int row0 = tile_row + lane / 4;
    \\  const int row1 = row0 + 8;
    \\  const int word = lane & 3;
    \\  const int blocks = width / 256;
    \\  const int groups = width / 32;
    \\  const unsigned int* matrix = w + (size_t)(tile_row / 16) * blocks * q6_tile_words;
    \\  float acc[8][4] = {};
    \\  for (int block = 0; block < blocks; ++block) {
    \\    const unsigned int* tile = matrix + block * q6_tile_words;
    \\    const float d0 = q6_block_scale(tile, lane / 4);
    \\    const float d1 = q6_block_scale(tile, lane / 4 + 8);
    \\    for (int group = 0; group < 8; ++group) {
    \\      const int s0 = q6_scales(tile, lane / 4, group);
    \\      const int s1 = q6_scales(tile, lane / 4 + 8, group);
    \\      const unsigned int a00 = q6_word(tile, lane / 4, group, word);
    \\      const unsigned int a01 = q6_word(tile, lane / 4 + 8, group, word);
    \\      const unsigned int a10 = q6_word(tile, lane / 4, group, word + 4);
    \\      const unsigned int a11 = q6_word(tile, lane / 4 + 8, group, word + 4);
    \\      const int kg = block * 8 + group;
    \\      #pragma unroll
    \\      for (int t = 0; t < 8; ++t) {
    \\        if (t * 8 < tokens) {
    \\          const PrefillQ8Block* col = x + (size_t)kg * ((tokens + 7) & ~7) + t * 8;
    \\          const unsigned int* b = (const unsigned int*)col[lane / 4].values;
    \\          int lo[4], hi[4];
    \\          q6_mma16(a00, a01, b[word], lo);
    \\          q6_mma16(a10, a11, b[word + 4], hi);
    \\          const PrefillQ8Block* x0 = col + word * 2;
    \\          const PrefillQ8Block* x1 = x0 + 1;
    \\          acc[t][0] += d0 * x0->scale * (float)((signed char)s0 * lo[0] + (signed char)(s0 >> 8) * hi[0]);
    \\          acc[t][1] += d0 * x1->scale * (float)((signed char)s0 * lo[1] + (signed char)(s0 >> 8) * hi[1]);
    \\          acc[t][2] += d1 * x0->scale * (float)((signed char)s1 * lo[2] + (signed char)(s1 >> 8) * hi[2]);
    \\          acc[t][3] += d1 * x1->scale * (float)((signed char)s1 * lo[3] + (signed char)(s1 >> 8) * hi[3]);
    \\        }
    \\      }
    \\    }
    \\  }
    \\  #pragma unroll
    \\  for (int t = 0; t < 8; ++t) {
    \\    const int token0 = t * 8 + word * 2;
    \\    if (token0 < tokens) {
    \\      if (row0 < rows) out[(size_t)token0 * rows + row0] = acc[t][0];
    \\      if (row1 < rows) out[(size_t)token0 * rows + row1] = acc[t][2];
    \\    }
    \\    if (token0 + 1 < tokens) {
    \\      if (row0 < rows) out[(size_t)(token0 + 1) * rows + row0] = acc[t][1];
    \\      if (row1 < rows) out[(size_t)(token0 + 1) * rows + row1] = acc[t][3];
    \\    }
    \\  }
    \\}
    \\extern "C" __global__ void swiglu(float* gate, const float* up, unsigned int n){
    \\  unsigned int i = blockIdx.x * blockDim.x + threadIdx.x;
    \\  if (i < n) {
    \\    float value = gate[i];
    \\    gate[i] = (value / (1.0f + expf(-value))) * up[i];
    \\  }
    \\}
;

/// CUDA-C source for the fused GDN recurrent decode step. Mirrors
/// `qwen35_gdn.step` exactly. Launch: grid = v_heads, block = head_dim (<=256).
/// Each block owns one v-head; thread `dv` owns output column dv. The recurrent
/// state S lives in VRAM across tokens, layout state[head*hd*hd + dk*hd + dv].
///
/// Inputs (device pointers), all f32 unless noted:
///   q,k  [kq_heads*hd]   (raw, per-head L2-norm applied here)
///   v,z  [v_heads*hd]
///   a_raw,b_raw,a_log,dt_bias  [v_heads]
///   ssm_norm_w [hd]
///   state [v_heads*hd*hd] (mutated)
///   out   [v_heads*hd]
/// Scalars: hd, group (v_heads/kq_heads), rms_eps.
const gdn_body =
    \\extern "C" __global__ void gdn_step(
    \\    const float* __restrict__ q, const float* __restrict__ k,
    \\    const float* __restrict__ v, const float* __restrict__ z,
    \\    const float* __restrict__ a_raw, const float* __restrict__ b_raw,
    \\    const float* __restrict__ a_log, const float* __restrict__ dt_bias,
    \\    const float* __restrict__ ssm_norm_w,
    \\    float* __restrict__ state, float* __restrict__ out,
    \\    int hd, int group, float rms_eps){
    \\  int h  = blockIdx.x;            // v-head
    \\  int dv = threadIdx.x;           // output column, 0..hd-1
    \\  if (dv >= hd) return;
    \\  int nkq = gridDim.x / group;    // num_k_heads = v_heads / (v_heads/kq_heads)
    \\  int kq = h % nkq;               // qwen35 uses plain repeat (tile), so kq = h % num_k_heads
    \\  extern __shared__ float sh[];   // [0..hd) qn, [hd..2hd) kn, [2hd..3hd) red
    \\  float* qn  = sh;
    \\  float* kn  = sh + hd;
    \\  float* red = sh + 2*hd;
    \\  // Load q,k for this head; L2-norm via shared reduction.
    \\  qn[dv] = q[kq*hd + dv];
    \\  kn[dv] = k[kq*hd + dv];
    \\  __syncthreads();
    \\  red[dv] = qn[dv]*qn[dv]; __syncthreads();
    \\  for (int s = hd>>1; s > 0; s >>= 1){ if (dv < s) red[dv] += red[dv+s]; __syncthreads(); }
    \\  float qinv = rsqrtf(red[0] + 1e-6f); __syncthreads();
    \\  red[dv] = kn[dv]*kn[dv]; __syncthreads();
    \\  for (int s = hd>>1; s > 0; s >>= 1){ if (dv < s) red[dv] += red[dv+s]; __syncthreads(); }
    \\  float kinv = rsqrtf(red[0] + 1e-6f); __syncthreads();
    \\  qn[dv] *= qinv * rsqrtf((float)hd); kn[dv] *= kinv; // query scaled by 1/sqrt(hd)
    \\  __syncthreads();
    \\  // Gates (recomputed per thread; cheap and avoids extra sync).
    \\  float sp = (fabsf(a_raw[h]+dt_bias[h])>20.0f ? (a_raw[h]+dt_bias[h]>0?(a_raw[h]+dt_bias[h]):__expf(a_raw[h]+dt_bias[h])) : __logf(1.0f+__expf(a_raw[h]+dt_bias[h])));
    \\  float g    = __expf(a_log[h] * sp); // a_log carries ssm_a = -exp(A_log)
    \\  float beta = 1.0f/(1.0f+__expf(-b_raw[h]));
    \\  long base = (long)h*hd*hd;
    \\  float vv = v[h*hd + dv];
    \\  // Gated delta rule: decay S first, retrieve from decayed S, then update.
    \\  //   S = g*S ; retrieved = sum_dk k*S ; delta = (v-retrieved)*beta ;
    \\  //   S += k*delta ; o = sum_dk q*S
    \\  float retrieved = 0.0f;
    \\  for (int dk = 0; dk < hd; ++dk) {
    \\    float decayed = state[base + (long)dk*hd + dv] * g;
    \\    retrieved += kn[dk] * decayed;
    \\  }
    \\  float delta = (vv - retrieved) * beta;
    \\  float o = 0.0f;
    \\  for (int dk = 0; dk < hd; ++dk){
    \\    long idx = base + (long)dk*hd + dv;
    \\    float decayed = state[idx] * g;
    \\    float s = decayed + kn[dk]*delta;
    \\    state[idx] = s;
    \\    o += qn[dk]*s;
    \\  }
    \\  // Gated RMSNorm over o (across dv): rmsnorm(o)*silu(z).
    \\  __syncthreads();
    \\  red[dv] = o*o; __syncthreads();
    \\  for (int s = hd>>1; s > 0; s >>= 1){ if (dv < s) red[dv] += red[dv+s]; __syncthreads(); }
    \\  float inv = rsqrtf(red[0]/(float)hd + rms_eps);
    \\  float zz = z[h*hd + dv];
    \\  float sz = zz/(1.0f+__expf(-zz));
    \\  out[h*hd + dv] = (o*inv*ssm_norm_w[dv]) * sz;
    \\}
    \\__device__ __forceinline__ float reduce_gdn128(float value, float* sums) {
    \\  const int t = threadIdx.x;
    \\  for (int step = 16; step > 0; step >>= 1)
    \\    value += __shfl_down_sync(0xffffffff, value, step);
    \\  if ((t & 31) == 0) sums[t / 32] = value;
    \\  __syncthreads();
    \\  const float total = (sums[0] + sums[1]) + (sums[2] + sums[3]);
    \\  __syncthreads();
    \\  return total;
    \\}
    \\
    \\extern "C" __global__ void prefill_conv_device(float* qkv, const float* filter,
    \\                                                 float* state, int tokens) {
    \\  const int c = blockIdx.x * blockDim.x + threadIdx.x;
    \\  if (c >= 8192) return;
    \\  const int i = c * 4;
    \\  const float w0 = filter[i], w1 = filter[i + 1], w2 = filter[i + 2], w3 = filter[i + 3];
    \\  float s0 = state[i], s1 = state[i + 1], s2 = state[i + 2], s3 = state[i + 3];
    \\  for (int token = 0; token < tokens; ++token) {
    \\    float* channel = qkv + token * 8192 + c;
    \\    s0 = s1; s1 = s2; s2 = s3; s3 = *channel;
    \\    const float sum = s0 * w0 + s1 * w1 + s2 * w2 + s3 * w3;
    \\    *channel = sum / (1.0f + __expf(-sum));
    \\  }
    \\  state[i] = s0; state[i + 1] = s1; state[i + 2] = s2; state[i + 3] = s3;
    \\}
    \\// One block owns a value head, and each thread retains one state column
    \\// for the entire prompt tile. Only the initial and final states touch VRAM.
    \\extern "C" __global__ void gdn_prefill_device(const float* qkv, const float* z_in,
    \\                                            const float* alpha_in, const float* beta_in,
    \\                                            const float* decay_in, const float* bias_in, const float* norm_in,
    \\                                            float* state, float* out, int tokens, float eps) {
    \\  const int t = threadIdx.x;
    \\  const int h = blockIdx.x;
    \\  const int qk_head = h & 15;
    \\  float* state_head = state + h * 128 * 128 + t;
    \\  float column[128];
    \\  #pragma unroll
    \\  for (int row = 0; row < 128; ++row) column[row] = state_head[row * 128];
    \\  __shared__ float query[128], key[128], sums[4];
    \\
    \\  for (int token = 0; token < tokens; ++token) {
    \\    const float* p = qkv + (size_t)token * 8192;
    \\    const float q = p[qk_head * 128 + t], k = p[2048 + qk_head * 128 + t];
    \\    const float value = p[4096 + h * 128 + t];
    \\    const float z = z_in[(size_t)token * 4096 + h * 128 + t];
    \\    const float alpha = alpha_in[token * 32 + h], beta_raw = beta_in[token * 32 + h];
    \\    const float decay = decay_in[h], bias = bias_in[h], norm = norm_in[t];
    \\
    \\    const float qinv = rsqrtf(reduce_gdn128(q * q, sums) + 1e-6f) * rsqrtf(128.0f);
    \\    const float kinv = rsqrtf(reduce_gdn128(k * k, sums) + 1e-6f);
    \\    query[t] = q * qinv;
    \\    key[t] = k * kinv;
    \\    __syncthreads();
    \\
    \\    const float x = alpha + bias;
    \\    const float softplus = x > 20.0f ? x : (x < -20.0f ? __expf(x) : __logf(1.0f + __expf(x)));
    \\    const float g = __expf(decay * softplus);
    \\    const float beta = 1.0f / (1.0f + __expf(-beta_raw));
    \\    float retrieved = 0.0f;
    \\    #pragma unroll
    \\    for (int row = 0; row < 128; ++row) {
    \\      column[row] *= g;
    \\      retrieved += key[row] * column[row];
    \\    }
    \\    const float delta = (value - retrieved) * beta;
    \\    float mixed = 0.0f;
    \\    #pragma unroll
    \\    for (int row = 0; row < 128; ++row) {
    \\      column[row] += key[row] * delta;
    \\      mixed += query[row] * column[row];
    \\    }
    \\    const float inv = rsqrtf(reduce_gdn128(mixed * mixed, sums) * (1.0f / 128.0f) + eps);
    \\    out[(size_t)token * 4096 + h * 128 + t] = (mixed * inv * norm) * (z / (1.0f + __expf(-z)));
    \\  }
    \\
    \\  #pragma unroll
    \\  for (int row = 0; row < 128; ++row) state_head[row * 128] = column[row];
    \\}
;

pub const gdn_src: [*:0]const u8 = gdn_body;

/// Compiled kernel handles. Compile once, reuse for every matmul.
/// `q4k`/`q6k` are element-parallel dequant-to-F32 kernels; `mv_q4k`/`mv_q6k`
/// are fused dequant+matvec kernels (one block per output row) used for the
/// single-token decode path â€” faster and zero-scratch vs dequant+cuBLAS.
pub const DequantKernels = struct {
    module: cuda.CUmodule,
    q4k: cuda.CUfunction,
    q6k: cuda.CUfunction,
    mv_q4k: cuda.CUfunction,
    mv_q6k: cuda.CUfunction,
    swiglu: cuda.CUfunction,
    quantize_dot_input: cuda.CUfunction,
    mv_q4k_dot: cuda.CUfunction,
    prefill_q4k: ?cuda.CUfunction,
    prefill_q6k: ?cuda.CUfunction,
    prefill_quantize_q8: ?cuda.CUfunction,
    prefill_q4k_i8: ?cuda.CUfunction,
    repack_q4k: ?cuda.CUfunction,
    prefill_q4k_swizzled_i8: ?cuda.CUfunction,
    mv_q4k_swizzled: ?cuda.CUfunction,
    repack_q6k: ?cuda.CUfunction,
    prefill_q6k_swizzled_i8: ?cuda.CUfunction,
    mv_q6k_swizzled: ?cuda.CUfunction,
};

/// Compile the dequant kernels to a finished cubin for the live GPU (sm_120)
/// and resolve both functions. `image`/`log` are caller-owned scratch (image
/// ~256 KB, log a few KB). Returns null on any failure; on a compile error the
/// NVRTC log is written into `log`.
pub fn compile(image: []u8, log: []u8) ?DequantKernels {
    if (!cuda.init()) return null;
    if (!cuda.kernelsAvailable()) return null;
    const image_len = cuda.compile(dequant_src, "sm_120", .cubin, image, log) orelse return null;
    if (image_len == 0) return null;
    const module = cuda.loadModule(image.ptr) orelse return null;
    const q4k = cuda.getFunction(module, "dequant_q4k") orelse {
        cuda.unloadModule(module);
        return null;
    };
    const q6k = cuda.getFunction(module, "dequant_q6k") orelse {
        cuda.unloadModule(module);
        return null;
    };
    const mv_q4k = cuda.getFunction(module, "matvec_q4k") orelse {
        cuda.unloadModule(module);
        return null;
    };
    const mv_q6k = cuda.getFunction(module, "matvec_q6k") orelse {
        cuda.unloadModule(module);
        return null;
    };
    const swiglu = cuda.getFunction(module, "swiglu") orelse {
        cuda.unloadModule(module);
        return null;
    };
    const quantize_dot_input = cuda.getFunction(module, "quantize_dot_input") orelse {
        cuda.unloadModule(module);
        return null;
    };
    const mv_q4k_dot = cuda.getFunction(module, "matvec_q4k_dot") orelse {
        cuda.unloadModule(module);
        return null;
    };
    return .{
        .module = module, .q4k = q4k, .q6k = q6k, .mv_q4k = mv_q4k, .mv_q6k = mv_q6k,
        .swiglu = swiglu, .quantize_dot_input = quantize_dot_input,
        .mv_q4k_dot = mv_q4k_dot,
        .prefill_q4k = prefillFunction(module, "prefill_q4k_mma"),
        .prefill_q6k = prefillFunction(module, "prefill_q6k_mma"),
        .prefill_quantize_q8 = cuda.getFunction(module, "quantize_prefill_q8"),
        .prefill_q4k_i8 = cuda.getFunction(module, "prefill_q4k_i8"),
        .repack_q4k = cuda.getFunction(module, "repack_q4k_tiles"),
        .prefill_q4k_swizzled_i8 = cuda.getFunction(module, "prefill_q4k_swizzled_i8"),
        .mv_q4k_swizzled = cuda.getFunction(module, "matvec_q4k_swizzled"),
        .repack_q6k = cuda.getFunction(module, "repack_q6k_tiles"),
        .prefill_q6k_swizzled_i8 = cuda.getFunction(module, "prefill_q6k_swizzled_i8"),
        .mv_q6k_swizzled = cuda.getFunction(module, "matvec_q6k_swizzled"),
    };
}

const prefill_weight_rows = 64;
const prefill_shared_pitch = 264;
const max_prefill_tokens = 64;
const prefill_shared_bytes = (prefill_weight_rows + max_prefill_tokens) * prefill_shared_pitch * @sizeOf(f16);

fn prefillFunction(module: cuda.CUmodule, name: [*:0]const u8) ?cuda.CUfunction {
    const function = cuda.getFunction(module, name) orelse return null;
    return if (cuda.enableDynamicSharedMemory(function, prefill_shared_bytes)) function else null;
}

pub fn fusedPrefillAvailable(kern: DequantKernels) bool {
    return kern.prefill_q4k != null and kern.prefill_q6k != null;
}

pub fn fusedPrefill(kern: DequantKernels, ty: GgmlType, weights: cuda.CUdeviceptr, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, tokens: usize, k: usize, n: usize) bool {
    if (tokens == 0 or tokens > max_prefill_tokens or k == 0 or k % QK_K != 0 or n == 0) return false;
    const function = switch (ty) {
        .q4_k => kern.prefill_q4k,
        .q6_k => kern.prefill_q6k,
        .f32 => null,
    } orelse return false;
    var wp = weights;
    var ip = input;
    var op = output;
    var width: i32 = @intCast(k);
    var rows: i32 = @intCast(n);
    var count: i32 = @intCast(tokens);
    var args = [_]?*anyopaque{ @ptrCast(&wp), @ptrCast(&ip), @ptrCast(&op), @ptrCast(&width), @ptrCast(&rows), @ptrCast(&count) };
    const padded_tokens = (tokens + 7) & ~@as(usize, 7);
    const shared_bytes = (prefill_weight_rows + padded_tokens) * prefill_shared_pitch * @sizeOf(f16);
    return cuda.launchKernel(function, @intCast((n + prefill_weight_rows - 1) / prefill_weight_rows), 128, @intCast(shared_bytes), &args);
}

pub fn int8PrefillAvailable(kern: DequantKernels) bool {
    return kern.prefill_quantize_q8 != null and kern.prefill_q4k_i8 != null;
}

pub fn int8PrefillBytes(width: usize, tokens: usize) usize {
    return (((tokens + 7) & ~@as(usize, 7)) * (width / 32)) * 40;
}

pub fn int8PrefillInput(kern: DequantKernels, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, width: usize, tokens: usize) bool {
    if (tokens == 0 or tokens > max_prefill_tokens or width == 0 or width % QK_K != 0) return false;
    const function = kern.prefill_quantize_q8 orelse return false;
    var src = input;
    var dst = output;
    var cols: i32 = @intCast(width);
    var count: i32 = @intCast(tokens);
    const groups = (((tokens + 7) & ~@as(usize, 7)) * (width / 32));
    var total: i32 = @intCast(groups);
    var args = [_]?*anyopaque{ @ptrCast(&src), @ptrCast(&dst), @ptrCast(&cols), @ptrCast(&count), @ptrCast(&total) };
    return cuda.launchKernel(function, @intCast((groups + 3) / 4), 128, 0, &args);
}

pub fn int8PrefillQ4(kern: DequantKernels, weights: cuda.CUdeviceptr, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, tokens: usize, k: usize, n: usize) bool {
    if (tokens == 0 or tokens > max_prefill_tokens or k == 0 or k % QK_K != 0 or n == 0) return false;
    const function = kern.prefill_q4k_i8 orelse return false;
    var wp = weights;
    var ip = input;
    var op = output;
    var width: i32 = @intCast(k);
    var rows: i32 = @intCast(n);
    var count: i32 = @intCast(tokens);
    var args = [_]?*anyopaque{ @ptrCast(&wp), @ptrCast(&ip), @ptrCast(&op), @ptrCast(&width), @ptrCast(&rows), @ptrCast(&count) };
    return cuda.launchKernel(function, @intCast((n + 63) / 64), 128, 0, &args);
}

pub fn repackBytes(k: usize, n: usize) usize {
    return packedWeightBytes(.q4_k, k, n);
}

pub fn packedWeightBytes(ty: GgmlType, k: usize, n: usize) usize {
    const bytes = switch (ty) {
        .q4_k => Q4_K_BLOCK_BYTES,
        .q6_k => Q6_K_BLOCK_BYTES,
        .f32 => return 0,
    };
    return ((n + 15) & ~@as(usize, 15)) * (k / QK_K) * bytes;
}

pub fn repackQ4(kern: DequantKernels, weight: cuda.CUdeviceptr, output: cuda.CUdeviceptr, k: usize, n: usize) bool {
    return repackWeight(kern, .q4_k, weight, output, k, n);
}

pub fn repackWeight(kern: DequantKernels, ty: GgmlType, weight: cuda.CUdeviceptr, output: cuda.CUdeviceptr, k: usize, n: usize) bool {
    if (k == 0 or k % QK_K != 0 or n == 0) return false;
    const function = (switch (ty) {
        .q4_k => kern.repack_q4k,
        .q6_k => kern.repack_q6k,
        .f32 => null,
    }) orelse return false;
    var wp = weight;
    var op = output;
    var rows: i32 = @intCast(n);
    var blocks: i32 = @intCast(k / QK_K);
    var args = [_]?*anyopaque{ @ptrCast(&wp), @ptrCast(&op), @ptrCast(&rows), @ptrCast(&blocks) };
    return cuda.launchKernel(function, @intCast(((n + 15) / 16) * (k / QK_K)), 128, 0, &args);
}

pub fn swizzledQ4Available(kern: DequantKernels) bool {
    return packedWeightAvailable(kern, .q4_k);
}

pub fn packedWeightAvailable(kern: DequantKernels, ty: GgmlType) bool {
    if (kern.prefill_quantize_q8 == null) return false;
    return switch (ty) {
        .q4_k => kern.repack_q4k != null and kern.prefill_q4k_swizzled_i8 != null and kern.mv_q4k_swizzled != null,
        .q6_k => kern.repack_q6k != null and kern.prefill_q6k_swizzled_i8 != null and kern.mv_q6k_swizzled != null,
        .f32 => false,
    };
}

pub fn swizzledMatvec(kern: DequantKernels, weights: cuda.CUdeviceptr, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, n: usize, k: usize) bool {
    return packedMatvec(kern, .q4_k, weights, input, output, n, k);
}

pub fn packedMatvec(kern: DequantKernels, ty: GgmlType, weights: cuda.CUdeviceptr, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, n: usize, k: usize) bool {
    if (k == 0 or k % QK_K != 0 or n == 0) return false;
    const function = (switch (ty) {
        .q4_k => kern.mv_q4k_swizzled,
        .q6_k => kern.mv_q6k_swizzled,
        .f32 => null,
    }) orelse return false;
    const threads: usize = if (ty == .q6_k) 64 else 128;
    const rows_per_cta = threads / 4;
    var wp = weights;
    var ip = input;
    var op = output;
    var cols: i32 = @intCast(k);
    var rows: i32 = @intCast(n);
    var args = [_]?*anyopaque{ @ptrCast(&wp), @ptrCast(&ip), @ptrCast(&op), @ptrCast(&cols), @ptrCast(&rows) };
    return cuda.launchKernel(function, @intCast((n + rows_per_cta - 1) / rows_per_cta), @intCast(threads), 0, &args);
}

pub fn int8PrefillQ4Swizzled(kern: DequantKernels, weights: cuda.CUdeviceptr, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, tokens: usize, k: usize, n: usize) bool {
    return packedPrefill(kern, .q4_k, weights, input, output, tokens, k, n);
}

pub fn packedPrefill(kern: DequantKernels, ty: GgmlType, weights: cuda.CUdeviceptr, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, tokens: usize, k: usize, n: usize) bool {
    if (tokens == 0 or tokens > max_prefill_tokens or k == 0 or k % QK_K != 0 or n == 0) return false;
    const function = (switch (ty) {
        .q4_k => kern.prefill_q4k_swizzled_i8,
        .q6_k => kern.prefill_q6k_swizzled_i8,
        .f32 => null,
    }) orelse return false;
    var wp = weights;
    var ip = input;
    var op = output;
    var width: i32 = @intCast(k);
    var rows: i32 = @intCast(n);
    var count: i32 = @intCast(tokens);
    var args = [_]?*anyopaque{ @ptrCast(&wp), @ptrCast(&ip), @ptrCast(&op), @ptrCast(&width), @ptrCast(&rows), @ptrCast(&count) };
    return cuda.launchKernel(function, @intCast((n + 63) / 64), 128, 0, &args);
}

pub fn applySwiGlu(kernels: DequantKernels, gate: cuda.CUdeviceptr, up: cuda.CUdeviceptr, count: u32) bool {
    var gate_ptr = gate;
    var up_ptr = up;
    var len = count;
    var args = [_]?*anyopaque{ @ptrCast(&gate_ptr), @ptrCast(&up_ptr), @ptrCast(&len) };
    return cuda.launchKernel(kernels.swiglu, (count + 255) / 256, 256, 0, &args);
}

/// Fused dequant+matvec: out[n] = W[n,k] @ in[k], W quantized-resident in VRAM.
/// One warp per output row. No F32 weight
/// scratch, no cuBLAS. `k` must be a multiple of 256. Enqueue only; caller syncs.
pub fn matvecFused(
    kern: DequantKernels,
    ty: GgmlType,
    d_weight_q: cuda.CUdeviceptr,
    d_input: cuda.CUdeviceptr,
    d_out: cuda.CUdeviceptr,
    n: usize,
    k: usize,
) bool {
    if (k % QK_K != 0 or n == 0) return false;
    const fnh = switch (ty) {
        .q4_k => kern.mv_q4k,
        .q6_k => kern.mv_q6k,
        .f32 => return false,
    };
    var wp = d_weight_q;
    var ip = d_input;
    var op = d_out;
    var kk: i32 = @intCast(k);
    var rows: i32 = @intCast(n);
    var params = [_]?*anyopaque{ @ptrCast(&wp), @ptrCast(&ip), @ptrCast(&op), @ptrCast(&kk), @ptrCast(&rows) };
    const warps_per_block = 4;
    return cuda.launchKernel(fnh, @intCast((n + warps_per_block - 1) / warps_per_block), warps_per_block * 32, 0, &params);
}

/// Scratch for one activation vector, including one F32 scale per 32 values.
pub fn dotInputBytes(width: usize) usize {
    return (width / 32) * 36;
}

pub fn quantizeDotInput(kern: DequantKernels, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, width: usize) bool {
    if (width == 0 or width % 256 != 0) return false;
    var src = input;
    var dst = output;
    var args = [_]?*anyopaque{ @ptrCast(&src), @ptrCast(&dst) };
    return cuda.launchKernel(kern.quantize_dot_input, @intCast(width / 128), 128, 0, &args);
}

pub fn matvecDot(kern: DequantKernels, weights: cuda.CUdeviceptr, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, n: usize, k: usize) bool {
    if (k % QK_K != 0 or n == 0) return false;
    var wp = weights;
    var ip = input;
    var op = output;
    var cols: i32 = @intCast(k);
    var rows: i32 = @intCast(n);
    var args = [_]?*anyopaque{ @ptrCast(&wp), @ptrCast(&ip), @ptrCast(&op), @ptrCast(&cols), @ptrCast(&rows) };
    return cuda.launchKernel(kern.mv_q4k_dot, @intCast((n + 3) / 4), 128, 0, &args);
}

/// Launch dequant_q4k: expand `nblocks` Q4_K super-blocks (in device memory
/// `d_blocks`) to `nblocks*256` f32 in device memory `d_out`. Enqueue only;
/// caller syncs. One CUDA block per super-block, 256 threads each.
pub fn launchQ4K(k: DequantKernels, d_blocks: cuda.CUdeviceptr, d_out: cuda.CUdeviceptr, nblocks: u32) bool {
    var blocks_ptr = d_blocks;
    var out_ptr = d_out;
    var n = nblocks;
    var params = [_]?*anyopaque{ @ptrCast(&blocks_ptr), @ptrCast(&out_ptr), @ptrCast(&n) };
    return cuda.launchKernel(k.q4k, nblocks, 256, 0, &params);
}

/// Launch dequant_q6k (same contract as launchQ4K).
pub fn launchQ6K(k: DequantKernels, d_blocks: cuda.CUdeviceptr, d_out: cuda.CUdeviceptr, nblocks: u32) bool {
    var blocks_ptr = d_blocks;
    var out_ptr = d_out;
    var n = nblocks;
    var params = [_]?*anyopaque{ @ptrCast(&blocks_ptr), @ptrCast(&out_ptr), @ptrCast(&n) };
    return cuda.launchKernel(k.q6k, nblocks, 256, 0, &params);
}

/// Stage codes for selfTestDequant diagnostics.
pub const DequantStage = enum(u32) {
    pass = 0,
    compile = 1,
    alloc = 2,
    upload = 3,
    launch_q4k = 4,
    launch_q6k = 5,
    sync = 6,
    download = 7,
    mismatch_q4k = 8,
    mismatch_q6k = 9,
};

/// End-to-end numerical check on the live GPU for ONE Q4_K and ONE Q6_K
/// super-block supplied by the caller (e.g. the first block of a real GGUF
/// weight row). Dequantizes on the GPU and on the host, and requires every one
/// of the 256 lanes to agree within `tol`. Returns 0 (pass) or a stage code.
/// Caller owns all scratch; nothing is allocated here beyond fixed stack.
pub fn selfTestDequant(
    q4k_block: *const [Q4_K_BLOCK_BYTES]u8,
    q6k_block: *const [Q6_K_BLOCK_BYTES]u8,
    tol: f32,
) u32 {
    var image: [256 * 1024]u8 = undefined;
    var log: [4 * 1024]u8 = @splat(0);
    const kernels = compile(&image, &log) orelse return @intFromEnum(DequantStage.compile);
    defer cuda.unloadModule(kernels.module);

    // Device buffers: quantized inputs + f32 outputs (256 elems each).
    const d_q4_in = cuda.gpuAlloc(Q4_K_BLOCK_BYTES);
    const d_q6_in = cuda.gpuAlloc(Q6_K_BLOCK_BYTES);
    const d_q4_out = cuda.gpuAlloc(QK_K * @sizeOf(f32));
    const d_q6_out = cuda.gpuAlloc(QK_K * @sizeOf(f32));
    defer cuda.gpuFree(d_q4_in);
    defer cuda.gpuFree(d_q6_in);
    defer cuda.gpuFree(d_q4_out);
    defer cuda.gpuFree(d_q6_out);
    if (d_q4_in == 0 or d_q6_in == 0 or d_q4_out == 0 or d_q6_out == 0)
        return @intFromEnum(DequantStage.alloc);

    if (!cuda.uploadToGpu(d_q4_in, q4k_block, Q4_K_BLOCK_BYTES)) return @intFromEnum(DequantStage.upload);
    if (!cuda.uploadToGpu(d_q6_in, q6k_block, Q6_K_BLOCK_BYTES)) return @intFromEnum(DequantStage.upload);

    if (!launchQ4K(kernels, d_q4_in, d_q4_out, 1)) return @intFromEnum(DequantStage.launch_q4k);
    if (!launchQ6K(kernels, d_q6_in, d_q6_out, 1)) return @intFromEnum(DequantStage.launch_q6k);
    if (!cuda.syncActiveStream()) return @intFromEnum(DequantStage.sync);

    var gpu_q4: [QK_K]f32 = undefined;
    var gpu_q6: [QK_K]f32 = undefined;
    if (!cuda.downloadFromGpu(&gpu_q4, d_q4_out, QK_K * @sizeOf(f32))) return @intFromEnum(DequantStage.download);
    if (!cuda.downloadFromGpu(&gpu_q6, d_q6_out, QK_K * @sizeOf(f32))) return @intFromEnum(DequantStage.download);

    var host_q4: [QK_K]f32 = undefined;
    var host_q6: [QK_K]f32 = undefined;
    quantized.dequantizeQ4K(&host_q4, q4k_block) catch return @intFromEnum(DequantStage.mismatch_q4k);
    quantized.dequantizeQ6K(&host_q6, q6k_block) catch return @intFromEnum(DequantStage.mismatch_q6k);

    for (gpu_q4, host_q4) |g, h| if (@abs(g - h) > tol) return @intFromEnum(DequantStage.mismatch_q4k);
    for (gpu_q6, host_q6) |g, h| if (@abs(g - h) > tol) return @intFromEnum(DequantStage.mismatch_q6k);
    return @intFromEnum(DequantStage.pass);
}

// Tests â€” compile-time wiring only. The live-GPU numerical check runs in the
// end-to-end harness (selfTestDequant needs a real device + a real GGUF block).

test "dequant kernel source and API are well-formed" {
    // The CUDA-C source is a valid NUL-terminated comptime constant.
    if (dequant_src[0] == 0) return error.TestUnexpectedResult;
    // Block-size constants agree with quantized_linear.
    if (Q4_K_BLOCK_BYTES != 144 or Q6_K_BLOCK_BYTES != 210 or QK_K != 256)
        return error.TestUnexpectedResult;
    // Stage enum is stable (pass == 0 so callers can `== 0`).
    if (@intFromEnum(DequantStage.pass) != 0) return error.TestUnexpectedResult;
}

// â”€â”€ GPU matmul path â”€â”€
//
// A weight tensor is stored row-major in VRAM as `n` rows of `k` columns, each
// row a sequence of GGML super-blocks. The single-token decode matvec uses the
// FUSED dequant+matvec kernel (`matvecFused`, one warp per output row): it
// reads quantized bytes straight from VRAM, dequantizes per-element in-register,
// and reduces the dot product â€” no F32 weight materialization, no cuBLAS. K must
// be a multiple of QK_K (256), which every qwen35 2-D weight satisfies. The
// element-parallel `dequant` kernel remains for embedding-row lookup.

pub const GgmlType = enum(u32) { q4_k = 12, q6_k = 14, f32 = 0 };

/// Dequantize `nblocks` super-blocks of `ty` from `d_blocks` into `d_out`
/// (f32). Enqueue only. Returns false on unsupported type or launch failure.
pub fn dequant(k: DequantKernels, ty: GgmlType, d_blocks: cuda.CUdeviceptr, d_out: cuda.CUdeviceptr, nblocks: u32) bool {
    return switch (ty) {
        .q4_k => launchQ4K(k, d_blocks, d_out, nblocks),
        .q6_k => launchQ6K(k, d_blocks, d_out, nblocks),
        .f32 => false, // f32 weights need no dequant; caller uses them directly
    };
}

/// Stage codes for selfTestMatvec.
pub const MatvecStage = enum(u32) {
    pass = 0,
    compile = 1,
    alloc = 2,
    upload = 3,
    dequant = 4,
    sync = 5,
    download = 6,
    mismatch = 7,
};

/// Validate the GPU matvec against the host `quantized_linear.matvecQ4K` for a
/// caller-supplied Q4_K weight row block set. `weight` is `n` rows of
/// `k/256 * 144` bytes; `input` is `k` floats; `expected`/`out` are `n` floats.
/// The caller sizes everything; `d_wf32_bytes` must hold n*k f32. Returns 0
/// (pass) or a stage code. rel tolerance scaled by magnitude.
pub fn selfTestMatvecQ4K(
    weight: []const u8,
    input: []const f32,
    n: usize,
    k: usize,
    tol: f32,
) u32 {
    return selfTestMatvecQ4KDiag(weight, input, n, k, tol, null, null);
}

/// Same as selfTestMatvecQ4K but optionally copies the GPU and host output
/// vectors into caller buffers for diagnostics.
pub fn selfTestMatvecQ4KDiag(
    weight: []const u8,
    input: []const f32,
    n: usize,
    k: usize,
    tol: f32,
    gpu_dbg: ?[]f32,
    host_dbg: ?[]f32,
) u32 {
    var image: [256 * 1024]u8 = undefined;
    var log: [4 * 1024]u8 = @splat(0);
    const kern = compile(&image, &log) orelse return @intFromEnum(MatvecStage.compile);
    defer cuda.unloadModule(kern.module);

    // Fused path: no F32 weight scratch needed.
    const d_wq = cuda.gpuAlloc(weight.len);
    const d_in = cuda.gpuAlloc(k * @sizeOf(f32));
    const d_out = cuda.gpuAlloc(n * @sizeOf(f32));
    defer cuda.gpuFree(d_wq);
    defer cuda.gpuFree(d_in);
    defer cuda.gpuFree(d_out);
    if (d_wq == 0 or d_in == 0 or d_out == 0) return @intFromEnum(MatvecStage.alloc);

    if (!cuda.uploadToGpu(d_wq, weight.ptr, weight.len)) return @intFromEnum(MatvecStage.upload);
    if (!cuda.uploadToGpu(d_in, input.ptr, k * @sizeOf(f32))) return @intFromEnum(MatvecStage.upload);

    if (!matvecFused(kern, .q4_k, d_wq, d_in, d_out, n, k)) return @intFromEnum(MatvecStage.dequant);
    if (!cuda.syncActiveStream()) return @intFromEnum(MatvecStage.sync);

    var gpu_out: [4096]f32 = undefined;
    if (n > gpu_out.len) return @intFromEnum(MatvecStage.alloc);
    if (!cuda.downloadFromGpu(&gpu_out, d_out, n * @sizeOf(f32))) return @intFromEnum(MatvecStage.download);

    var host_out: [4096]f32 = undefined;
    quantized.matvecQ4K(host_out[0..n], weight, input) catch return @intFromEnum(MatvecStage.mismatch);
    if (gpu_dbg) |d| {
        const m = @min(d.len, n);
        @memcpy(d[0..m], gpu_out[0..m]);
    }
    if (host_dbg) |d| {
        const m = @min(d.len, n);
        @memcpy(d[0..m], host_out[0..m]);
    }
    for (gpu_out[0..n], host_out[0..n]) |g, h| {
        const scale = @max(@as(f32, 1.0), @abs(h));
        if (@abs(g - h) > tol * scale) return @intFromEnum(MatvecStage.mismatch);
    }
    return @intFromEnum(MatvecStage.pass);
}

// â”€â”€ GDN recurrent step kernel: compile, launch, validate â”€â”€

const gdn = @import("qwen35_gdn");

// Static scratch for selfTestGdn (state matrix is ~2 MB â€” keep it off the stack).
var gdn_host_state: [gdn.MAX_STATE]f32 = undefined;
var gdn_gpu_out: [gdn.MAX_V_HEADS * gdn.MAX_HEAD_DIM]f32 = undefined;
var gdn_host_out: [gdn.MAX_V_HEADS * gdn.MAX_HEAD_DIM]f32 = undefined;

pub const GdnKernel = struct {
    module: cuda.CUmodule,
    step: cuda.CUfunction,
    tile_device: ?cuda.CUfunction,
    prefill_conv: ?cuda.CUfunction,
};

/// Compile the fused GDN step kernel to a cubin (sm_120) and resolve it.
pub fn compileGdn(image: []u8, log: []u8) ?GdnKernel {
    return compileGdnSource(gdn_src, image, log);
}

pub fn compileGdnWithResident(image: []u8, log: []u8) ?GdnKernel {
    return compileGdnSource(gdn_and_resident_source, image, log);
}

fn compileGdnSource(source: [*:0]const u8, image: []u8, log: []u8) ?GdnKernel {
    if (!cuda.init()) return null;
    if (!cuda.kernelsAvailable()) return null;
    const image_len = cuda.compile(source, "sm_120", .cubin, image, log) orelse return null;
    if (image_len == 0) return null;
    const module = cuda.loadModule(image.ptr) orelse return null;
    const step = cuda.getFunction(module, "gdn_step") orelse {
        cuda.unloadModule(module);
        return null;
    };
    return .{
        .module = module, .step = step,
        .tile_device = cuda.getFunction(module, "gdn_prefill_device"),
        .prefill_conv = cuda.getFunction(module, "prefill_conv_device"),
    };
}

/// Launch the GDN step. grid = v_heads, block = head_dim, shared = 3*hd f32.
/// All pointers are device pointers; state is mutated. Enqueue only.
pub const PrefillGdnInput = struct {
    qkv: cuda.CUdeviceptr,
    z: cuda.CUdeviceptr,
    alpha: cuda.CUdeviceptr,
    beta: cuda.CUdeviceptr,
    decay: cuda.CUdeviceptr,
    bias: cuda.CUdeviceptr,
    norm: cuda.CUdeviceptr,
    filter: cuda.CUdeviceptr,
    conv_state: cuda.CUdeviceptr,
    state: cuda.CUdeviceptr,
    output: cuda.CUdeviceptr,
    tokens: u32,
    epsilon: f32,
};

pub fn launchGdnDevice(kern: GdnKernel, input: PrefillGdnInput) bool {
    const convolve = kern.prefill_conv orelse return false;
    const recurrent = kern.tile_device orelse return false;
    var qkv = input.qkv;
    var filter = input.filter;
    var conv_state = input.conv_state;
    var count = input.tokens;
    var conv_args = [_]?*anyopaque{ @ptrCast(&qkv), @ptrCast(&filter), @ptrCast(&conv_state), @ptrCast(&count) };
    if (!cuda.launchKernel(convolve, 32, 256, 0, &conv_args)) return false;

    var z = input.z;
    var alpha = input.alpha;
    var beta = input.beta;
    var decay = input.decay;
    var bias = input.bias;
    var norm = input.norm;
    var state = input.state;
    var output = input.output;
    var eps = input.epsilon;
    var args = [_]?*anyopaque{
        @ptrCast(&qkv), @ptrCast(&z), @ptrCast(&alpha), @ptrCast(&beta), @ptrCast(&decay), @ptrCast(&bias),
        @ptrCast(&norm), @ptrCast(&state), @ptrCast(&output), @ptrCast(&count), @ptrCast(&eps),
    };
    return cuda.launchKernel(recurrent, 32, 128, 0, &args);
}

pub fn launchGdn(
    kern: GdnKernel,
    dims: gdn.GdnDims,
    d_q: cuda.CUdeviceptr,
    d_k: cuda.CUdeviceptr,
    d_v: cuda.CUdeviceptr,
    d_z: cuda.CUdeviceptr,
    d_a_raw: cuda.CUdeviceptr,
    d_b_raw: cuda.CUdeviceptr,
    d_a_log: cuda.CUdeviceptr,
    d_dt_bias: cuda.CUdeviceptr,
    d_ssm_norm: cuda.CUdeviceptr,
    d_state: cuda.CUdeviceptr,
    d_out: cuda.CUdeviceptr,
    rms_eps: f32,
) bool {
    var q = d_q;
    var k = d_k;
    var v = d_v;
    var z = d_z;
    var ar = d_a_raw;
    var br = d_b_raw;
    var al = d_a_log;
    var dt = d_dt_bias;
    var nw = d_ssm_norm;
    var st = d_state;
    var o = d_out;
    var hd: i32 = @intCast(dims.head_dim);
    var group: i32 = @intCast(dims.v_heads / dims.kq_heads);
    var eps = rms_eps;
    var params = [_]?*anyopaque{
        @ptrCast(&q),  @ptrCast(&k),  @ptrCast(&v),     @ptrCast(&z),
        @ptrCast(&ar), @ptrCast(&br), @ptrCast(&al),    @ptrCast(&dt),
        @ptrCast(&nw), @ptrCast(&st), @ptrCast(&o),     @ptrCast(&hd),
        @ptrCast(&group), @ptrCast(&eps),
    };
    const shared: u32 = @intCast(3 * dims.head_dim * @sizeOf(f32));
    return cuda.launchKernel(kern.step, @intCast(dims.v_heads), @intCast(dims.head_dim), shared, &params);
}

pub const GdnStage = enum(u32) {
    pass = 0,
    compile = 1,
    alloc = 2,
    upload = 3,
    launch = 4,
    sync = 5,
    download = 6,
    mismatch = 7,
    dims = 8,
};

/// Validate the GPU GDN step against the host `qwen35_gdn.step` on caller-
/// supplied inputs for ONE token from a given initial state. Runs both on the
/// same inputs (fresh copies of state) and requires the mixer output to agree
/// within `tol` (magnitude-scaled). Caller owns all host buffers. Fixed device
/// scratch; nothing allocated beyond stack + gpuAlloc.
pub fn selfTestGdn(
    dims: gdn.GdnDims,
    q_in: []const f32,
    k_in: []const f32,
    v: []const f32,
    z: []const f32,
    a_raw: []const f32,
    b_raw: []const f32,
    a_log: []const f32,
    dt_bias: []const f32,
    ssm_norm_w: []const f32,
    init_state: []const f32,
    rms_eps: f32,
    tol: f32,
) u32 {
    if (!dims.valid()) return @intFromEnum(GdnStage.dims);
    const vdim = dims.vDim();
    const qkdim = dims.qkDim();
    const st_elems = dims.stateElements();

    var image: [256 * 1024]u8 = undefined;
    var log: [4 * 1024]u8 = @splat(0);
    const kern = compileGdn(&image, &log) orelse return @intFromEnum(GdnStage.compile);
    defer cuda.unloadModule(kern.module);

    const d_q = cuda.gpuAlloc(qkdim * 4);
    const d_k = cuda.gpuAlloc(qkdim * 4);
    const d_v = cuda.gpuAlloc(vdim * 4);
    const d_z = cuda.gpuAlloc(vdim * 4);
    const d_ar = cuda.gpuAlloc(dims.v_heads * 4);
    const d_br = cuda.gpuAlloc(dims.v_heads * 4);
    const d_al = cuda.gpuAlloc(dims.v_heads * 4);
    const d_dt = cuda.gpuAlloc(dims.v_heads * 4);
    const d_nw = cuda.gpuAlloc(dims.head_dim * 4);
    const d_st = cuda.gpuAlloc(st_elems * 4);
    const d_out = cuda.gpuAlloc(vdim * 4);
    defer {
        cuda.gpuFree(d_q);
        cuda.gpuFree(d_k);
        cuda.gpuFree(d_v);
        cuda.gpuFree(d_z);
        cuda.gpuFree(d_ar);
        cuda.gpuFree(d_br);
        cuda.gpuFree(d_al);
        cuda.gpuFree(d_dt);
        cuda.gpuFree(d_nw);
        cuda.gpuFree(d_st);
        cuda.gpuFree(d_out);
    }
    if (d_q == 0 or d_k == 0 or d_v == 0 or d_z == 0 or d_ar == 0 or d_br == 0 or
        d_al == 0 or d_dt == 0 or d_nw == 0 or d_st == 0 or d_out == 0)
        return @intFromEnum(GdnStage.alloc);

    if (!cuda.uploadToGpu(d_q, q_in.ptr, qkdim * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_k, k_in.ptr, qkdim * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_v, v.ptr, vdim * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_z, z.ptr, vdim * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_ar, a_raw.ptr, dims.v_heads * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_br, b_raw.ptr, dims.v_heads * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_al, a_log.ptr, dims.v_heads * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_dt, dt_bias.ptr, dims.v_heads * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_nw, ssm_norm_w.ptr, dims.head_dim * 4)) return @intFromEnum(GdnStage.upload);
    if (!cuda.uploadToGpu(d_st, init_state.ptr, st_elems * 4)) return @intFromEnum(GdnStage.upload);

    if (!launchGdn(kern, dims, d_q, d_k, d_v, d_z, d_ar, d_br, d_al, d_dt, d_nw, d_st, d_out, rms_eps))
        return @intFromEnum(GdnStage.launch);
    if (!cuda.syncActiveStream()) return @intFromEnum(GdnStage.sync);

    if (!cuda.downloadFromGpu(&gdn_gpu_out, d_out, vdim * 4)) return @intFromEnum(GdnStage.download);

    // Host reference on a private copy of the state (static â€” the state is 2 MB).
    @memcpy(gdn_host_state[0..st_elems], init_state[0..st_elems]);
    gdn.step(dims, q_in, k_in, v, z, a_raw, b_raw, a_log, dt_bias, ssm_norm_w, rms_eps, gdn_host_state[0..st_elems], gdn_host_out[0..vdim]) catch return @intFromEnum(GdnStage.mismatch);

    for (gdn_gpu_out[0..vdim], gdn_host_out[0..vdim]) |gp, hs| {
        const scale = @max(@as(f32, 1.0), @abs(hs));
        if (@abs(gp - hs) > tol * scale) return @intFromEnum(GdnStage.mismatch);
    }
    return @intFromEnum(GdnStage.pass);
}

// Device-resident decode kernels for the executor's fixed Qwen3.5 head layout.
const resident_src =
    \\__device__ __forceinline__ float warp_sum(float x) {
    \\  for (int d = 16; d > 0; d >>= 1) x += __shfl_down_sync(0xffffffff, x, d);
    \\  return x;
    \\}
    \\
    \\__device__ __forceinline__ float warp_max(float x) {
    \\  for (int d = 16; d > 0; d >>= 1) x = fmaxf(x, __shfl_down_sync(0xffffffff, x, d));
    \\  return x;
    \\}
    \\
    \\template<bool Maximum>
    \\__device__ __forceinline__ float block_reduce(float x, float* warp_results) {
    \\  const int lane = threadIdx.x & 31;
    \\  const int warp = threadIdx.x / 32;
    \\  const float value = Maximum ? warp_max(x) : warp_sum(x);
    \\  if (lane == 0) warp_results[warp] = value;
    \\  __syncthreads();
    \\  if (warp == 0) {
    \\    const float part = lane < 8 ? warp_results[lane] : (Maximum ? -3.402823466e38f : 0.0f);
    \\    const float total = Maximum ? warp_max(part) : warp_sum(part);
    \\    if (lane == 0) warp_results[0] = total;
    \\  }
    \\  __syncthreads();
    \\  const float total = warp_results[0];
    \\  __syncthreads();
    \\  return total;
    \\}
    \\
    \\extern "C" __global__ void decode_norm(const float* x, const float* w, float* out, int n, float eps) {
    \\  __shared__ float partial[8];
    \\  x += blockIdx.x * n;
    \\  out += blockIdx.x * n;
    \\  float sq = 0.0f;
    \\  for (int i = threadIdx.x; i < n; i += 256) sq += x[i] * x[i];
    \\  const float inv = rsqrtf(block_reduce<false>(sq, partial) / (float)n + eps);
    \\  for (int i = threadIdx.x; i < n; i += 256) out[i] = x[i] * inv * w[i];
    \\}
    \\
    \\extern "C" __global__ void decode_add(float* hidden, const float* value, int n) {
    \\  const int i = blockIdx.x * blockDim.x + threadIdx.x;
    \\  if (i < n) hidden[i] += value[i];
    \\}
    \\
    \\__device__ __forceinline__ unsigned long long score_key(float value, unsigned int i) {
    \\  const unsigned int bits = __float_as_uint(value);
    \\  if ((bits & 0x7f800000U) == 0x7f800000U) return ~0ULL;
    \\  const unsigned int canonical = value == 0.0f ? 0U : bits;
    \\  const unsigned int ordered = canonical ^ ((canonical & 0x80000000U) ? ~0U : 0x80000000U);
    \\  return ((unsigned long long)ordered << 32) | (~i);
    \\}
    \\
    \\__device__ __forceinline__ unsigned long long reduce_score(unsigned long long key) {
    \\  __shared__ unsigned long long partial[8];
    \\  const int lane = threadIdx.x & 31;
    \\  const int warp = threadIdx.x / 32;
    \\  for (int step = 16; step != 0; step >>= 1) {
    \\    const unsigned long long other = __shfl_down_sync(0xffffffff,key,step);
    \\    key = key > other ? key : other;
    \\  }
    \\  if (lane == 0) partial[warp] = key;
    \\  __syncthreads();
    \\  if (warp == 0) {
    \\    key = lane < 8 ? partial[lane] : 0ULL;
    \\    for (int step = 16; step != 0; step >>= 1) {
    \\      const unsigned long long other = __shfl_down_sync(0xffffffff,key,step);
    \\      key = key > other ? key : other;
    \\    }
    \\  }
    \\  return key;
    \\}
    \\
    \\extern "C" __global__ void decode_argmax_parts(const float* logits, unsigned long long* parts, unsigned int count) {
    \\  unsigned long long key = 0ULL;
    \\  const unsigned int base = blockIdx.x * 1024 + threadIdx.x;
    \\  for (unsigned int i = base; i < (blockIdx.x + 1) * 1024 && i < count; i += 256) {
    \\    const unsigned long long next = score_key(logits[i],i);
    \\    key = key > next ? key : next;
    \\  }
    \\  key = reduce_score(key);
    \\  if (threadIdx.x == 0) parts[blockIdx.x] = key;
    \\}
    \\
    \\extern "C" __global__ void decode_argmax_finish(const unsigned long long* parts, unsigned long long* result, unsigned int count) {
    \\  unsigned long long key = threadIdx.x < count ? parts[threadIdx.x] : 0ULL;
    \\  key = reduce_score(key);
    \\  if (threadIdx.x == 0) result[0] = key;
    \\}
    \\
    \\extern "C" __global__ void decode_conv(float* qkv, const float* filter, float* state, int channels) {
    \\  const int c = blockIdx.x * blockDim.x + threadIdx.x;
    \\  if (c >= channels) return;
    \\  const int i = c * 4;
    \\  const float s0 = state[i + 1], s1 = state[i + 2], s2 = state[i + 3], s3 = qkv[c];
    \\  state[i] = s0; state[i + 1] = s1; state[i + 2] = s2; state[i + 3] = s3;
    \\  const float sum = s0 * filter[i] + s1 * filter[i + 1] + s2 * filter[i + 2] + s3 * filter[i + 3];
    \\  qkv[c] = sum / (1.0f + __expf(-sum));
    \\}
    \\
    \\extern "C" __global__ void decode_attention_prepare(
    \\    const float* query_gate, const float* key, const float* value,
    \\    const float* query_weight, const float* key_weight,
    \\    float* query, float* kv, int context, const int* token_position, int start, float eps, float rope_base) {
    \\  const int token = blockIdx.x / 20;
    \\  const int position = token_position ? *token_position : start + token;
    \\  __shared__ float partial[8];
    \\  __shared__ float head[256];
    \\  const int h = blockIdx.x % 20;
    \\  const int d = threadIdx.x;
    \\  query_gate += token * 8192;
    \\  key += token * 1024;
    \\  value += token * 1024;
    \\  query += token * 4096;
    \\  const bool is_query = h < 16;
    \\  const int index = is_query ? h : h - 16;
    \\  const float x = is_query ? query_gate[index * 512 + d] : key[index * 256 + d];
    \\  const float weight = is_query ? query_weight[d] : key_weight[d];
    \\  const float inv = rsqrtf(block_reduce<false>(x * x, partial) / 256.0f + eps);
    \\  head[d] = x * inv * weight;
    \\  __syncthreads();
    \\
    \\  float rotated = head[d];
    \\  if (d < 64) {
    \\    const int pair = d & 31;
    \\    const float angle = (float)position * powf(rope_base, -(float)pair / 32.0f);
    \\    float sine, cosine;
    \\    sincosf(angle, &sine, &cosine);
    \\    rotated = d < 32 ? head[pair] * cosine - head[pair + 32] * sine
    \\                     : head[pair + 32] * cosine + head[pair] * sine;
    \\  }
    \\
    \\  if (is_query) {
    \\    query[index * 256 + d] = rotated;
    \\  } else {
    \\    const int offset = (index * context + position) * 256 + d;
    \\    kv[offset] = rotated;
    \\    kv[4 * context * 256 + offset] = value[index * 256 + d];
    \\  }
    \\}
    \\
    \\extern "C" __global__ void decode_attention(
    \\    const float* query, const float* query_gate, const float* kv, float* out,
    \\    int context, const int* token_position, int start) {
    \\  const int token = blockIdx.x / 16;
    \\  const int position = token_position ? *token_position : start + token;
    \\  __shared__ float partial[8];
    \\  extern __shared__ float scores[];
    \\  const int h = blockIdx.x % 16;
    \\  const int d = threadIdx.x;
    \\  const int lane = d & 31;
    \\  const int warp = d / 32;
    \\  const int kv_head = h / 4;
    \\  const float* q = query + token * 4096 + h * 256;
    \\  const float* keys = kv + kv_head * context * 256;
    \\  const float* values = keys + 4 * context * 256;
    \\
    \\  for (int t = warp; t <= position; t += 8) {
    \\    const float* k = keys + t * 256;
    \\    float dot = 0.0f;
    \\    #pragma unroll
    \\    for (int i = lane; i < 256; i += 32) dot += q[i] * k[i];
    \\    dot = warp_sum(dot);
    \\    if (lane == 0) scores[t] = dot * 0.0625f;
    \\  }
    \\  __syncthreads();
    \\  float maximum = -3.402823466e38f;
    \\  for (int t = d; t <= position; t += 256) maximum = fmaxf(maximum, scores[t]);
    \\  maximum = block_reduce<true>(maximum, partial);
    \\
    \\  float sum = 0.0f;
    \\  for (int t = d; t <= position; t += 256) {
    \\    const float p = __expf(scores[t] - maximum);
    \\    scores[t] = p;
    \\    sum += p;
    \\  }
    \\  const float inv = 1.0f / block_reduce<false>(sum, partial);
    \\  float mixed = 0.0f;
    \\  for (int t = 0; t <= position; ++t) mixed += scores[t] * values[t * 256 + d];
    \\  const float gate = query_gate[token * 8192 + h * 512 + 256 + d];
    \\  out[token * 4096 + h * 256 + d] = (mixed * inv) / (1.0f + __expf(-gate));
    \\}
;

/// `decode_attention_prepare` for conversations with pictures: the turn of a
/// token is given on three axes, time, row and column, and a head's 32 pairs
/// take them in turn (transformers modeling_qwen3_5.py,
/// apply_interleaved_mrope with mrope_section [11, 11, 10]). The place in the
/// cache stays the token's own. Made from the kernel above, which text alone
/// keeps using, so that the two cannot drift apart.
const pictured_prepare_src = variant(prepare_src, &.{
    .{ "decode_attention_prepare(", "decode_attention_prepare_pictured(" },
    .{ "float rope_base) {", "float rope_base, const int* turns) {" },
    .{ "(float)position * powf(", "(float)turns[token * 3 + pair % 3] * powf(" },
});

const prepare_src = src: {
    const std = @import("std");
    @setEvalBranchQuota(400_000);
    const from = std.mem.indexOf(u8, resident_src, "extern \"C\" __global__ void decode_attention_prepare(").?;
    const to = std.mem.indexOf(u8, resident_src, "extern \"C\" __global__ void decode_attention(").?;
    break :src resident_src[from..to];
};

fn variant(comptime source: []const u8, comptime changes: []const [2][]const u8) []const u8 {
    const std = @import("std");
    comptime {
        @setEvalBranchQuota(400_000);
        var out: []const u8 = source;
        for (changes) |change| {
            const at = std.mem.indexOf(u8, out, change[0]).?;
            out = out[0..at] ++ change[1] ++ out[at + change[0].len ..];
        }
        const done = out[0..out.len].*;
        return &done;
    }
}

const to_half = [_][2][]const u8{
    .{ "float* kv,", "Half* kv," },
    .{ "kv[offset] = rotated;", "kv[offset] = to_half(rotated);" },
    .{ "kv[4 * context * 256 + offset] = value[index * 256 + d];", "kv[4 * context * 256 + offset] = to_half(value[index * 256 + d]);" },
};

/// Positions one block scores at a time, in `decode_attention_half`.
pub const attention_span = 1024;
/// The most blocks that share one head of one token.
pub const attention_max_parts = 32;
/// What a block leaves for `decode_attention_join`: its largest score, the
/// sum of its weights, and a head's values under them.
const attention_part_floats = 2 + 256;
pub fn attentionPartsBytes() usize {
    return 16 * attention_max_parts * attention_part_floats * @sizeOf(f32);
}

/// Attention over a cache of 16-bit floats, of any length. PTX converts to
/// f32 exactly and back to the nearest (PTX ISA, cvt), so K and V are off by
/// at most 2^-11 of their value. The scores of the whole past do not fit a
/// block's shared memory (48 KiB, CU_DEVICE_ATTRIBUTE_MAX_SHARED_MEMORY_PER_
/// BLOCK): the past is taken in spans, and the softmax goes on from one to
/// the next by scaling what it has when a larger score comes. In decode the
/// spans of a head go to `parts` blocks at once and `decode_attention_join`
/// puts them together; in a prompt tile there are blocks enough and one takes
/// them all (`parts` 1).
const half_attention_src =
    \\struct Half { unsigned short bits; };
    \\__device__ __forceinline__ float from_half(Half h) {
    \\  float value;
    \\  asm("cvt.f32.f16 %0, %1;" : "=f"(value) : "h"(h.bits));
    \\  return value;
    \\}
    \\__device__ __forceinline__ Half to_half(float value) {
    \\  Half h;
    \\  asm("cvt.rn.f16.f32 %0, %1;" : "=h"(h.bits) : "f"(value));
    \\  return h;
    \\}
    \\
    \\extern "C" __global__ void decode_attention_half(
    \\    const float* query, const float* query_gate, const Half* kv, float* out,
    \\    int context, const int* token_position, int start, int parts) {
    \\  const int span = 1024;
    \\  const int part = blockIdx.x % parts;
    \\  const int unit = blockIdx.x / parts;
    \\  const int token = unit / 16;
    \\  const int position = token_position ? *token_position : start + token;
    \\  if (part * span > position) return;
    \\  __shared__ float partial[8];
    \\  __shared__ float scores[span];
    \\  const int h = unit % 16;
    \\  const int d = threadIdx.x;
    \\  const int lane = d & 31;
    \\  const int warp = d / 32;
    \\  const float* q = query + token * 4096 + h * 256;
    \\  const Half* keys = kv + h / 4 * context * 256;
    \\  const Half* values = keys + 4 * context * 256;
    \\  float mine[8];
    \\  #pragma unroll
    \\  for (int i = 0; i < 8; ++i) mine[i] = q[lane + i * 32];
    \\
    \\  float top = -3.402823466e38f, sum = 0.0f, mixed = 0.0f;
    \\  for (int from = part * span; from <= position; from += parts * span) {
    \\    const int count = position - from + 1 < span ? position - from + 1 : span;
    \\    for (int t = warp; t < count; t += 8) {
    \\      const Half* k = keys + (from + t) * 256 + lane;
    \\      float dot = 0.0f;
    \\      #pragma unroll
    \\      for (int i = 0; i < 8; ++i) dot += mine[i] * from_half(k[i * 32]);
    \\      dot = warp_sum(dot);
    \\      if (lane == 0) scores[t] = dot * 0.0625f;
    \\    }
    \\    __syncthreads();
    \\    float maximum = top;
    \\    for (int t = d; t < count; t += 256) maximum = fmaxf(maximum, scores[t]);
    \\    maximum = block_reduce<true>(maximum, partial);
    \\    float weight = 0.0f;
    \\    for (int t = d; t < count; t += 256) {
    \\      const float p = __expf(scores[t] - maximum);
    \\      scores[t] = p;
    \\      weight += p;
    \\    }
    \\    weight = block_reduce<false>(weight, partial);
    \\    const float keep = from < parts * span ? 0.0f : __expf(top - maximum);
    \\    sum = sum * keep + weight;
    \\    mixed *= keep;
    \\    const Half* v = values + from * 256 + d;
    \\    for (int t = 0; t < count; ++t) mixed += scores[t] * from_half(v[t * 256]);
    \\    top = maximum;
    \\    __syncthreads();
    \\  }
    \\  if (parts == 1) {
    \\    const float gate = query_gate[token * 8192 + h * 512 + 256 + d];
    \\    out[token * 4096 + h * 256 + d] = (mixed / sum) / (1.0f + __expf(-gate));
    \\  } else {
    \\    out += blockIdx.x * 258;
    \\    if (d == 0) { out[0] = top; out[1] = sum; }
    \\    out[2 + d] = mixed;
    \\  }
    \\}
    \\
    \\extern "C" __global__ void decode_attention_join(
    \\    const float* pieces, const float* query_gate, float* out, const int* token_position, int parts) {
    \\  const int h = blockIdx.x;
    \\  const int d = threadIdx.x;
    \\  const int used = *token_position / 1024 + 1 < parts ? *token_position / 1024 + 1 : parts;
    \\  pieces += h * parts * 258;
    \\  float top = pieces[0];
    \\  for (int p = 1; p < used; ++p) top = fmaxf(top, pieces[p * 258]);
    \\  float sum = 0.0f, mixed = 0.0f;
    \\  for (int p = 0; p < used; ++p) {
    \\    const float* piece = pieces + p * 258;
    \\    const float weight = __expf(piece[0] - top);
    \\    sum += weight * piece[1];
    \\    mixed += weight * piece[2 + d];
    \\  }
    \\  const float gate = query_gate[h * 512 + 256 + d];
    \\  out[h * 256 + d] = (mixed / sum) / (1.0f + __expf(-gate));
    \\}
;

pub const gdn_and_resident_source: [*:0]const u8 = gdn_body ++ "\n" ++ resident_src ++ "\n" ++ pictured_prepare_src ++ "\n" ++ half_attention_src ++ "\n" ++
    variant(prepare_src, &(.{[2][]const u8{ "decode_attention_prepare(", "decode_attention_prepare_half(" }} ++ to_half)) ++ "\n" ++
    variant(pictured_prepare_src, &(.{[2][]const u8{ "decode_attention_prepare_pictured(", "decode_attention_prepare_pictured_half(" }} ++ to_half));

pub const ResidentKernels = struct {
    norm: cuda.CUfunction,
    add: cuda.CUfunction,
    conv: cuda.CUfunction,
    attention_prepare: cuda.CUfunction,
    /// Null in a module without it: then there is only text.
    attention_prepare_pictured: ?cuda.CUfunction = null,
    attention: cuda.CUfunction,
    argmax_parts: cuda.CUfunction,
    argmax_finish: cuda.CUfunction,
    /// For a cache of 16-bit floats; null in a module without them.
    half: ?HalfAttention = null,

    pub const HalfAttention = struct {
        prepare: cuda.CUfunction,
        prepare_pictured: cuda.CUfunction,
        attention: cuda.CUfunction,
        join: cuda.CUfunction,

        fn bind(module: cuda.CUmodule) ?HalfAttention {
            return .{
                .prepare = cuda.getFunction(module, "decode_attention_prepare_half") orelse return null,
                .prepare_pictured = cuda.getFunction(module, "decode_attention_prepare_pictured_half") orelse return null,
                .attention = cuda.getFunction(module, "decode_attention_half") orelse return null,
                .join = cuda.getFunction(module, "decode_attention_join") orelse return null,
            };
        }
    };

    pub fn bind(module: cuda.CUmodule) ?ResidentKernels {
        const functions = [_]?cuda.CUfunction{
            cuda.getFunction(module, "decode_norm"),
            cuda.getFunction(module, "decode_add"),
            cuda.getFunction(module, "decode_conv"),
            cuda.getFunction(module, "decode_attention_prepare"),
            cuda.getFunction(module, "decode_attention"),
            cuda.getFunction(module, "decode_argmax_parts"),
            cuda.getFunction(module, "decode_argmax_finish"),
        };
        for (functions) |function| if (function == null) return null;
        return .{
            .norm = functions[0].?, .add = functions[1].?, .conv = functions[2].?,
            .attention_prepare = functions[3].?, .attention = functions[4].?,
            .argmax_parts = functions[5].?, .argmax_finish = functions[6].?,
            .attention_prepare_pictured = cuda.getFunction(module, "decode_attention_prepare_pictured"),
            .half = .bind(module),
        };
    }

    pub fn normalize(kern: ResidentKernels, input: cuda.CUdeviceptr, weights: cuda.CUdeviceptr, output: cuda.CUdeviceptr, width: u32, epsilon: f32) bool {
        return kern.normalizeRows(input, weights, output, width, 1, epsilon);
    }

    pub fn normalizeRows(kern: ResidentKernels, input: cuda.CUdeviceptr, weights: cuda.CUdeviceptr, output: cuda.CUdeviceptr, width: u32, rows: u32, epsilon: f32) bool {
        var src = input;
        var w = weights;
        var dst = output;
        var n = width;
        var eps = epsilon;
        var args = [_]?*anyopaque{ @ptrCast(&src), @ptrCast(&w), @ptrCast(&dst), @ptrCast(&n), @ptrCast(&eps) };
        return cuda.launchKernel(kern.norm, rows, 256, 0, &args);
    }

    pub fn addResidual(kern: ResidentKernels, hidden: cuda.CUdeviceptr, value: cuda.CUdeviceptr, width: u32) bool {
        var h = hidden;
        var v = value;
        var n = width;
        var args = [_]?*anyopaque{ @ptrCast(&h), @ptrCast(&v), @ptrCast(&n) };
        return cuda.launchKernel(kern.add, (width + 255) / 256, 256, 0, &args);
    }

    /// Two-stage, finite-only reduction. A non-finite logit propagates
    /// the sentinel. Equal logits choose the lowest vocabulary index.
    pub fn argmax(kern: ResidentKernels, input: cuda.CUdeviceptr, scratch: cuda.CUdeviceptr, output: cuda.CUdeviceptr, count: u32) bool {
        if (count == 0 or count > 256 * 1024) return false;
        var src = input;
        var parts = scratch;
        var dst = output;
        var values = count;
        var groups = (count + 1023) / 1024;
        var first_args = [_]?*anyopaque{ @ptrCast(&src), @ptrCast(&parts), @ptrCast(&values) };
        if (!cuda.launchKernel(kern.argmax_parts, groups, 256, 0, &first_args)) return false;
        var final_args = [_]?*anyopaque{ @ptrCast(&parts), @ptrCast(&dst), @ptrCast(&groups) };
        return cuda.launchKernel(kern.argmax_finish, 1, 256, 0, &final_args);
    }

    pub fn convolve(kern: ResidentKernels, qkv: cuda.CUdeviceptr, filter: cuda.CUdeviceptr, state: cuda.CUdeviceptr, channels: u32) bool {
        var x = qkv;
        var w = filter;
        var s = state;
        var n = channels;
        var args = [_]?*anyopaque{ @ptrCast(&x), @ptrCast(&w), @ptrCast(&s), @ptrCast(&n) };
        return cuda.launchKernel(kern.conv, (channels + 255) / 256, 256, 0, &args);
    }

    pub const AttentionInput = struct {
        query_gate: cuda.CUdeviceptr,
        key: cuda.CUdeviceptr,
        value: cuda.CUdeviceptr,
        query_weight: cuda.CUdeviceptr,
        key_weight: cuda.CUdeviceptr,
        query: cuda.CUdeviceptr,
        kv: cuda.CUdeviceptr,
        output: cuda.CUdeviceptr,
        context: u32,
        position: cuda.CUdeviceptr = 0,
        start: u32 = 0,
        tokens: u32 = 1,
        epsilon: f32,
        rope_base: f32,
        /// Three ints a token, for a conversation with pictures.
        turns: cuda.CUdeviceptr = 0,
        /// `kv` holds 16-bit floats.
        half: bool = false,
        /// Room for `attentionPartsBytes`, to decode with such a cache.
        pieces: cuda.CUdeviceptr = 0,
    };

    pub fn attend(kern: ResidentKernels, input: AttentionInput) bool {
        var q_gate = input.query_gate;
        var key = input.key;
        var value = input.value;
        var q_weight = input.query_weight;
        var k_weight = input.key_weight;
        var query = input.query;
        var kv = input.kv;
        var output = input.output;
        var context = input.context;
        var position = input.position;
        var start = input.start;
        var eps = input.epsilon;
        var rope_base = input.rope_base;
        var prepare = [_]?*anyopaque{
            @ptrCast(&q_gate), @ptrCast(&key), @ptrCast(&value), @ptrCast(&q_weight), @ptrCast(&k_weight),
            @ptrCast(&query), @ptrCast(&kv), @ptrCast(&context), @ptrCast(&position), @ptrCast(&start), @ptrCast(&eps), @ptrCast(&rope_base),
        };
        const half: ?HalfAttention = if (input.half) kern.half orelse return false else null;
        if (input.turns != 0) {
            var turns = input.turns;
            var pictured = prepare ++ [_]?*anyopaque{@ptrCast(&turns)};
            if (!cuda.launchKernel(if (half) |own| own.prepare_pictured else kern.attention_prepare_pictured orelse return false, 20 * input.tokens, 256, 0, &pictured)) return false;
        } else if (!cuda.launchKernel(if (half) |own| own.prepare else kern.attention_prepare, 20 * input.tokens, 256, 0, &prepare)) return false;
        if (half) |own| {
            // One token at a time, whose position the device knows: as many
            // blocks as its longest past can use, for a captured graph.
            var pieces = input.pieces;
            const split = position != 0 and pieces != 0 and input.tokens == 1;
            var parts: u32 = if (split) @min(attention_max_parts, (context + attention_span - 1) / attention_span) else 1;
            var args = [_]?*anyopaque{
                @ptrCast(&query), @ptrCast(&q_gate), @ptrCast(&kv), if (parts == 1) @ptrCast(&output) else @ptrCast(&pieces),
                @ptrCast(&context), @ptrCast(&position), @ptrCast(&start), @ptrCast(&parts),
            };
            if (!cuda.launchKernel(own.attention, 16 * input.tokens * parts, 256, 0, &args)) return false;
            if (parts == 1) return true;
            var join = [_]?*anyopaque{ @ptrCast(&pieces), @ptrCast(&q_gate), @ptrCast(&output), @ptrCast(&position), @ptrCast(&parts) };
            return cuda.launchKernel(own.join, 16, 256, 0, &join);
        }
        var compute = [_]?*anyopaque{ @ptrCast(&query), @ptrCast(&q_gate), @ptrCast(&kv), @ptrCast(&output), @ptrCast(&context), @ptrCast(&position), @ptrCast(&start) };
        const score_count = if (input.position == 0) input.start + input.tokens else context;
        return cuda.launchKernel(kern.attention, 16 * input.tokens, 256, score_count * @sizeOf(f32), &compute);
    }
};
