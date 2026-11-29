//! @zpm/lfm3-kir — LFM3's kernels in KIR, the GPU-neutral kernel IR of the
//! gpu module: written once here, compiled for any GPU by its backend
//! (ir3 on the Surface's Adreno, sm_120 on the Legion's RTX, the reference
//! interpreter in tests). The generalization of lfm3_gpu_kernels.sig (ir3
//! text) and lfm3_nv_matrix.sig + lfm3_nv_ops.sig (sm_120 text).
//!
//! # The kernels
//!
//! | builder              | computes                                              |
//! |----------------------|-------------------------------------------------------|
//! | `matrix(.q4_k, T)`   | out[t][row] = Q4_K row . Q8_K activations t, T = 1..8 |
//! | `matrix(.q6_k, T)`   | out[t][row] = Q6_K row . Q8_K activations t           |
//! | `matrix(.q8_0, T)`   | out[t][row] = Q8_0 row . Q8_0 activations t           |
//! | `matrixTiled(f, G)`  | the same, Q4_K/Q6_K, 32 rows x 8 G tokens a workgroup |
//! | `matrixMma(f)`       | the same on the tensor cores (Caps.mma), 32 x 32      |
//! | `quant(.plain)`      | rows of f32 to Q8_K (quantizeQ8K)                     |
//! | `quant(.norm)`       | RMSNorm, the normalized rows out, then Q8_K           |
//! | `quant(.swiglu)`     | silu(gate) * up, then Q8_K (SwiGluQuantizeTask)       |
//! | `q80Quant()`         | rows of f32 to Q8_0 (quantizeQ80)                     |
//! | `residual(postnorm)` | hidden += rmsnorm(block) * w, or += block             |
//! | `conv(taps)`         | LFM3's gated short convolution, its state carried     |
//! | `prepare()`          | per-head RMSNorm, NeoX RoPE, f16 query, f16 KV rows   |
//! | `attnScores(HG, TT)` | q . k * scale for a 64-position chunk of keys         |
//! | `attnSoftmax()`      | a row's maximum, exp, total, f16 weights in place     |
//! | `attnValues(HG, TT)` | f16 weights times f16 values over a chunk             |
//! | `attnCombine()`      | the chunks' partial outputs summed, times the gate    |
//! | `copy()`             | 16-byte words from one buffer to another              |
//!
//! Each builder writes a `kir.Kernel` into caller-owned `kir.Storage` and
//! returns it; `gpu.compile` makes it a Binary for the Device's target. Each
//! kernel's bindings and parameter words are listed with its builder.
//!
//! # Exactness (the CPU's bits)
//!
//! KIR's fadd, fsub, fmul, fdiv and fsqrt are correctly rounded on every
//! backend, and these kernels use nothing else where the CPU's floats are to
//! be met:
//!
//! - The matrices keep quantized_linear's eight lanes per row (lane l holds
//!   elements 4l..4l+3 of every 32), the same integer sums (dot4), the same
//!   float epilogue per block in the CPU's order, and the lanes added in the
//!   CPU's order: Q4_K and Q6_K are the CPU's to the bit under any Caps.
//!   The tiled and tensor-core kernels make the same integers other ways
//!   (dot4 from shared memory; mma with the scales folded into the quants,
//!   see "Tensor-core matrices") and convert them exactly (smallF32's
//!   1.5 * 2^23 where they are under 2^22, as the tests' extremes prove).
//!   Q8_0's epilogue is the CPU's fused multiply-add: ffma where
//!   Caps.fused_fma, otherwise an exact emulation (Builder.fma): the CPU's
//!   bits either way.
//! - The quantizations (Q8_K, Q8_0) divide exactly (fdiv) and round to
//!   nearest even: the CPU's bits for the same input.
//! - RMSNorm: the CPU sums squares in f64. Here each square is split exactly
//!   (Dekker's product, or ffma) and summed as a double-f32 (hi, lo) pair by
//!   a fixed xor tree, then rounded once: the CPU's mean in all but about one
//!   row in 2^18, and with fsqrt and fdiv exact, its inverse and normalized
//!   values with it. The tree's shape does not depend on the subgroup width
//!   (steps wider than a subgroup go through shared memory), so every GPU
//!   gets the same bits.
//! - The short convolution, RoPE (given the host's tables), the f16
//!   roundings and the residual: exact.
//! - exp (SwiGLU, softmax, the attention gate) is not KIR's approximate
//!   fexp2 but `expCpu`: the CPU's own expf (compiler_rt's, musl's f32
//!   algorithm: f32 multiplies and adds, one division, scalbn) in exact
//!   KIR ops, so the CPU's bits on every GPU. With it attention is the
//!   CPU's: its scores (dotHalf's lanes), maximum, exps, the total (double-
//!   f32 for its f64, rounded once), the f16 weights and the value sums in
//!   position order, bit for bit when a row's span is one value chunk;
//!   longer spans add the chunks' partial sums in order (the only
//!   association the CPU does not have).
//!
//! So a whole forward pass gives the CPU executor's logits to the bit
//! (tests/test_lfm3_any.sig), but for the rare rows (about one in 2^18)
//! where the double-f32 square sum and the CPU's f64 one round apart, and
//! for attention spans over VALUE_CHUNK positions.
//!
//! # Long context
//!
//! Attention is split by keys (flash-decoding): attnScores writes each
//! row's scores (a row is one query head at one token) into a scratch
//! buffer, attnSoftmax turns them into the CPU's f16 weights, attnValues
//! sums weights times values over chunks of `CV` positions into partial
//! outputs, and attnCombine adds the partials in order and gates them. Any
//! span the scratch holds runs on the GPU (lfm3_any sizes it: 8192 by
//! default). Workgroups take `HG` query heads of one KV head and `TT`
//! tokens (the tiled prefill path: each key and value row is read once for
//! HG * TT rows).
//!
//! Allocation-free: kernels are built into the caller's Storage.

const std = @import("std");
const gpu = @import("gpu");

pub const kir = gpu.kir;
pub const Caps = gpu.Caps;

const V = kir.V;
const Arg = kir.Arg;
const Ty = kir.Ty;
const Op = kir.Op;

pub const QK_K = 256;
pub const Q4_K_BLOCK = 144;
pub const Q6_K_BLOCK = 210;
pub const QK8_0 = 32;
pub const Q8_0_BLOCK = 34;
/// Tokens one matrix pass multiplies (variants 1..MAX_TOKENS).
pub const MAX_TOKENS = 8;
pub const HEAD_SIZE = 128;
/// Positions one attnScores workgroup scores (one a thread).
pub const SCORE_CHUNK = 64;
/// Positions one attnValues workgroup sums.
pub const VALUE_CHUNK = 256;
/// Positions attnValues loads before it adds them, at most (a divisor of
/// VALUE_CHUNK): valueUnroll's for a tile of `rows`.
pub const VALUE_UNROLL = 32;

/// Positions an attnValues iteration loads for a tile of `rows` rows: as
/// many as the target's budget of registers for loaded values and weights
/// holds (each iteration waits out about one memory round trip). The RTX
/// (255 registers a thread): about 96, 32 positions for a decode token's
/// two heads. The Adreno (its registers shared by 64 threads a wave, the
/// kernel refused past them): about 24.
pub fn valueUnroll(caps: Caps, rows: usize) u32 {
    const budget: u32 = if (caps.target == .ir3_a7xx) 24 else 96;
    var u: u32 = VALUE_UNROLL;
    while (u > 2 and u * (1 + @as(u32, @intCast(rows))) > budget) u /= 2;
    return u;
}
/// Rows (heads x tokens) one attention workgroup takes at most.
pub const MAX_ROWS = 8;
/// Threads of the row kernels (norms, quantization, residual).
pub const ROW_THREADS = 256;

pub const Error = kir.Error || error{
    /// A shape the kernels do not build (more tokens than MAX_TOKENS, too
    /// many attention rows, conv taps out of range, a group too small).
    Unsupported,
};

pub const Format = enum { q4_k, q6_k, q8_0 };

/// How a matrix kernel maps the CPU's eight lanes of a row onto threads:
/// `lanes` a thread (1: eight threads a row, as the Adreno hand kernel; 4:
/// two a row with 128-bit loads, as the sm_120 one).
pub const Layout = struct {
    lanes: u32,
    threads: u32 = 64,
    /// Blocks a slot's threads take an iteration (1 to MAX_UNROLL): all
    /// their weights loaded before any is used, so a warp has that many
    /// blocks' bytes in flight at once.
    unroll: u32 = 1,
    /// Blocks a row takes side by side (1 to MAX_SLOTS, a power of two):
    /// each slot's 8 / lanes threads their own block, every block's sums
    /// then added in the CPU's order by every slot (shuffled across), so a
    /// few long rows (ffn_down: 2048 of 30 blocks) still fill the GPU. A row's block count must be at least slots * unroll
    /// (`step`); any count above it is fine.
    slots: u32 = 1,

    pub fn of(caps: Caps) Layout {
        if (caps.target == .ir3_a7xx) return .{ .lanes = 1 };
        return .{ .lanes = 4 };
    }

    /// Q8_0 passes of a few rows and tokens (the voice parts': 32 to 2816
    /// rows of 8 to 128 blocks): a row's blocks side by side, so a pass
    /// has threads enough to keep its loads in flight (four slots of two
    /// threads, eight rows a 64-thread group: rows of 4 blocks or more).
    /// On the RTX the depthformer's pass took 2.9 ms against 3.5 with the
    /// target's layout (8 slots 3.0, 16 slots 4.9; unrolled slower); the
    /// target's layout where a subgroup is too narrow for it.
    pub fn wide(caps: Caps) Layout {
        const lay = Layout{ .lanes = 4, .slots = 4 };
        if (caps.target == .ir3_a7xx or caps.subgroup < lay.threadsPerRow()) return of(caps);
        return lay;
    }

    /// The threads that share one block (its eight lanes between them).
    pub fn blockThreads(l: Layout) u32 {
        return 8 / l.lanes;
    }

    pub fn threadsPerRow(l: Layout) u32 {
        return l.blockThreads() * l.slots;
    }

    pub fn rowsPerGroup(l: Layout) u32 {
        return l.threads / l.threadsPerRow();
    }

    /// The blocks an iteration takes (and the fewest a row may have).
    pub fn step(l: Layout) u32 {
        return l.slots * l.unroll;
    }
};

// ── The builder ─────────────────────────────────────────────────────────────

pub fn R(v: V) Arg {
    return .{ .reg = v };
}
pub fn U(x: u32) Arg {
    return .{ .imm = x };
}
pub fn F(x: f32) Arg {
    return .{ .imm = @bitCast(x) };
}
pub fn I(x: i32) Arg {
    return .{ .imm = @bitCast(x) };
}
pub const NO: Arg = kir.no;

/// The `i`th register of a vector `v` (Kernel.vec).
pub fn at(v: V, i: usize) V {
    return @enumFromInt(@intFromEnum(v) + @as(u16, @intCast(i)));
}

fn isInt(t: Ty) bool {
    return t == .u32 or t == .i32;
}

pub fn log2(x: u32) u5 {
    return @intCast(std.math.log2_int(u32, x));
}

/// A double-f32: hi + lo, |lo| <= ulp(hi) / 2.
pub const DD = struct { hi: V, lo: V };

/// Kernel text the way these kernels write it: SSA values (a fresh register
/// each), `set` for what a loop carries. Public, with R, U, F, I, NO, at,
/// begin and expGgml: other kernel files (lfm3_kir_codec) build with it.
pub const Builder = struct {
    k: *kir.Kernel,
    caps: Caps,
    /// Threads of the workgroup (x).
    threads: u32,
    /// Shared bytes from which the xor exchange keeps a word a thread (two
    /// for double-f32 steps); none when every step fits a subgroup.
    xchg: ?u32 = null,

    pub fn init(k: *kir.Kernel, caps: Caps) Builder {
        return .{ .k = k, .caps = caps, .threads = k.group[0] };
    }

    /// Reserve the xor exchange's shared memory (when `span` threads exceed
    /// a subgroup).
    pub fn needExchange(b: *Builder, span: u32) void {
        if (span <= b.caps.subgroup or b.xchg != null) return;
        b.xchg = b.k.shared_bytes;
        b.k.shared_bytes += b.threads * 8;
    }

    pub fn reg(b: *Builder, ty: Ty) V {
        return b.k.reg(ty);
    }

    pub fn emit(b: *Builder, op: Op, ty: Ty, dst: V, a: Arg, x: Arg, c: Arg, aux: u32) void {
        b.k.emit(.{ .op = op, .ty = ty, .dst = dst, .a = a, .b = x, .c = c, .aux = aux });
    }

    pub fn op1(b: *Builder, op: Op, ty: Ty, a: Arg) V {
        const d = b.reg(ty);
        b.emit(op, ty, d, a, NO, NO, 0);
        return d;
    }
    pub fn op2(b: *Builder, op: Op, ty: Ty, a: Arg, x: Arg) V {
        const d = b.reg(ty);
        b.emit(op, ty, d, a, x, NO, 0);
        return d;
    }
    pub fn op3(b: *Builder, op: Op, ty: Ty, a: Arg, x: Arg, c: Arg) V {
        const d = b.reg(ty);
        b.emit(op, ty, d, a, x, c, 0);
        return d;
    }
    /// dst = op(a, x, c), dst an existing register (what a loop carries).
    pub fn set(b: *Builder, dst: V, op: Op, ty: Ty, a: Arg, x: Arg, c: Arg) void {
        b.emit(op, ty, dst, a, x, c, 0);
    }

    pub fn mov(b: *Builder, ty: Ty, a: Arg) V {
        return b.op1(.mov, ty, a);
    }
    /// The same 32 bits as another type.
    pub fn as(b: *Builder, ty: Ty, v: V) V {
        const have = b.k.tys[@intFromEnum(v)];
        if (have == ty or (isInt(have) and isInt(ty))) return v;
        return b.op1(.mov, ty, R(v));
    }

    // integers (u32 unless named)
    pub fn add(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.iadd, .u32, a, x);
    }
    pub fn sub(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.isub, .u32, a, x);
    }
    pub fn mul(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.imul, .u32, a, x);
    }
    pub fn shl(b: *Builder, a: Arg, n: u32) V {
        if (n == 0) return b.mov(.u32, a);
        return b.op2(.shl, .u32, a, U(n));
    }
    pub fn shr(b: *Builder, a: Arg, n: u32) V {
        return b.op2(.shr, .u32, a, U(n));
    }
    pub fn band(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.@"and", .u32, a, x);
    }
    pub fn bor(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.@"or", .u32, a, x);
    }
    pub fn umin(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.imin, .u32, a, x);
    }
    pub fn umax(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.imax, .u32, a, x);
    }
    pub fn bfeU(b: *Builder, a: Arg, off: Arg, len: u32) V {
        return b.op3(.bfe, .u32, a, off, U(len));
    }
    pub fn bfeS(b: *Builder, a: Arg, off: Arg, len: u32) V {
        return b.op3(.bfe, .i32, a, off, U(len));
    }
    pub fn iaddS(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.iadd, .i32, a, x);
    }
    pub fn imulS(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.imul, .i32, a, x);
    }
    pub fn imadS(b: *Builder, a: Arg, x: Arg, c: Arg) V {
        return b.op3(.imad, .i32, a, x, c);
    }
    pub fn dot4(b: *Builder, kind: kir.Dot4, a: Arg, x: Arg, c: Arg) V {
        const d = b.reg(.i32);
        b.emit(.dot4, .i32, d, a, x, c, @intFromEnum(kind));
        return d;
    }

    // predicates
    pub fn icmp(b: *Builder, ty: Ty, c: kir.Cmp, a: Arg, x: Arg) V {
        const d = b.reg(.pred);
        b.emit(.icmp, ty, d, a, x, NO, @intFromEnum(c));
        return d;
    }
    pub fn fcmp(b: *Builder, c: kir.Cmp, a: Arg, x: Arg) V {
        const d = b.reg(.pred);
        b.emit(.fcmp, .f32, d, a, x, NO, @intFromEnum(c));
        return d;
    }
    pub fn pand(b: *Builder, a: V, x: V) V {
        return b.op2(.pand, .pred, R(a), R(x));
    }
    /// p ? a : x
    pub fn sel(b: *Builder, ty: Ty, p: V, a: Arg, x: Arg) V {
        return b.op3(.sel, ty, a, x, R(p));
    }

    // f32
    pub fn fadd(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.fadd, .f32, a, x);
    }
    pub fn fsub(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.fsub, .f32, a, x);
    }
    pub fn fmul(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.fmul, .f32, a, x);
    }
    pub fn fdiv(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.fdiv, .f32, a, x);
    }
    pub fn fsqrt(b: *Builder, a: Arg) V {
        return b.op1(.fsqrt, .f32, a);
    }
    pub fn fmax(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.fmax, .f32, a, x);
    }
    pub fn fmin(b: *Builder, a: Arg, x: Arg) V {
        return b.op2(.fmin, .f32, a, x);
    }
    pub fn fabs(b: *Builder, a: Arg) V {
        return b.op1(.fabs, .f32, a);
    }
    pub fn fneg(b: *Builder, a: Arg) V {
        return b.op1(.fneg, .f32, a);
    }
    pub fn frne(b: *Builder, a: Arg) V {
        return b.op1(.frne, .f32, a);
    }
    pub fn cvt(b: *Builder, from: Ty, to: Ty, round: kir.Round, a: Arg) V {
        const d = b.reg(to);
        b.emit(.cvt, to, d, a, NO, NO, @bitCast(kir.Cvt{ .from = from, .to = to, .round = round }));
        return d;
    }
    /// An integer (|x| < 2^24) as f32.
    pub fn i2f(b: *Builder, a: V) V {
        return b.cvt(.i32, .f32, .rne, R(a));
    }

    // halves
    /// The f16 in the low (hi = false) or high half of `word`, as f32.
    pub fn half(b: *Builder, word: V, hi: bool) V {
        const bits = if (hi) b.shr(R(word), 16) else b.band(R(word), U(0xffff));
        return b.cvt(.f16, .f32, .rne, R(b.as(.f16, bits)));
    }
    /// x rounded to f16 (nearest even), its 16 bits in a u32.
    pub fn halfBits(b: *Builder, x: V) V {
        const h = b.cvt(.f32, .f16, .rne, R(x));
        return b.band(R(b.as(.u32, h)), U(0xffff));
    }
    /// x rounded through f16 and back.
    pub fn f16r(b: *Builder, x: V) V {
        const h = b.cvt(.f32, .f16, .rne, R(x));
        return b.cvt(.f16, .f32, .rne, R(h));
    }

    // ids and parameters
    pub fn tid(b: *Builder, axis: u32) V {
        const d = b.reg(.u32);
        b.emit(.tid, .u32, d, NO, NO, NO, axis);
        return d;
    }
    pub fn gid(b: *Builder, axis: u32) V {
        const d = b.reg(.u32);
        b.emit(.gid, .u32, d, NO, NO, NO, axis);
        return d;
    }
    pub fn param(b: *Builder, word: u32) V {
        const d = b.reg(.u32);
        b.emit(.param, .u32, d, NO, NO, NO, word);
        return d;
    }

    // memory
    pub fn mem(binding: u8, space: kir.Space, width_log2: u3, signed: bool, imm: u32) u32 {
        return @bitCast(kir.Mem{ .binding = binding, .space = space, .width_log2 = width_log2, .signed = signed, .imm = @intCast(imm) });
    }
    /// One 8, 16 or 32-bit load (zero-extended unless `ty` is i32).
    pub fn ld(b: *Builder, binding: u8, ty: Ty, addr: Arg, imm: u32, width_log2: u3) V {
        const d = b.reg(ty);
        b.emit(.ld, ty, d, addr, NO, NO, mem(binding, .global, width_log2, ty == .i32 and width_log2 < 5, imm));
        return d;
    }
    /// `n` consecutive 32-bit words (n = 1, 2 or 4) from one load.
    pub fn ldv(b: *Builder, binding: u8, ty: Ty, addr: Arg, imm: u32, n: u32) V {
        if (n == 1) return b.ld(binding, ty, addr, imm, 5);
        const d = b.k.vec(ty, @intCast(n));
        b.emit(.ld, ty, d, addr, NO, NO, mem(binding, .global, @intCast(5 + @as(u32, log2(n))), false, imm));
        return d;
    }
    pub fn st(b: *Builder, binding: u8, addr: Arg, imm: u32, width_log2: u3, src: V) void {
        b.emit(.st, b.k.tys[@intFromEnum(src)], .none, addr, R(src), NO, mem(binding, .global, width_log2, false, imm));
    }
    pub fn lds(b: *Builder, ty: Ty, addr: Arg, imm: u32, n: u32) V {
        const d = if (n == 1) b.reg(ty) else b.k.vec(ty, @intCast(n));
        b.emit(.ld, ty, d, addr, NO, NO, mem(0, .shared, @intCast(5 + @as(u32, log2(n))), false, imm));
        return d;
    }
    pub fn sts(b: *Builder, addr: Arg, imm: u32, src: V, n: u32) void {
        b.emit(.st, b.k.tys[@intFromEnum(src)], .none, addr, R(src), NO, mem(0, .shared, @intCast(5 + @as(u32, log2(n))), false, imm));
    }
    pub fn barrier(b: *Builder) void {
        b.emit(.barrier, .u32, .none, NO, NO, NO, 0);
    }
    pub fn shfl(b: *Builder, mode: kir.Shfl, v: V, lane_arg: Arg) V {
        const ty = b.k.tys[@intFromEnum(v)];
        const d = b.reg(ty);
        b.emit(.shfl, ty, d, R(v), lane_arg, NO, @intFromEnum(mode));
        return d;
    }

    // structured control flow
    pub fn if_(b: *Builder, p: V) void {
        b.emit(.@"if", .pred, .none, R(p), NO, NO, 0);
    }
    pub fn else_(b: *Builder) void {
        b.emit(.@"else", .pred, .none, NO, NO, NO, 0);
    }
    pub fn endif(b: *Builder) void {
        b.emit(.endif, .pred, .none, NO, NO, NO, 0);
    }
    pub fn loop(b: *Builder) void {
        b.emit(.loop, .pred, .none, NO, NO, NO, 0);
    }
    pub fn brk(b: *Builder, p: V) void {
        b.emit(.brk, .pred, .none, R(p), NO, NO, 0);
    }
    pub fn endloop(b: *Builder) void {
        b.emit(.endloop, .pred, .none, NO, NO, NO, 0);
    }

    // ── reductions ──

    /// v from the thread `m` apart (tid ^ m) in the workgroup: a shuffle
    /// within a subgroup, else through shared memory. Uniform control flow
    /// only (it may hold a barrier).
    pub fn xorPartner(b: *Builder, v: V, m: u32, t: V) V {
        if (m < b.caps.subgroup) return b.shfl(.xor, v, U(m));
        const base = b.xchg.?;
        const ty = b.k.tys[@intFromEnum(v)];
        const mine = b.shl(R(t), 2);
        const theirs = b.shl(R(b.op2(.xor, .u32, R(t), U(m))), 2);
        b.sts(R(mine), base, v, 1);
        b.barrier();
        const r = b.lds(ty, R(theirs), base, 1);
        b.barrier();
        return r;
    }

    /// v combined over each aligned group of `span` threads by a butterfly
    /// (masks 1, 2, .. span / 2): the same value in every thread when `op`
    /// is commutative.
    pub fn xorReduce(b: *Builder, op: Op, ty: Ty, v: V, span: u32, t: V) V {
        var acc = v;
        var m: u32 = 1;
        while (m < span) : (m *= 2) acc = b.op2(op, ty, R(acc), R(b.xorPartner(acc, m, t)));
        return acc;
    }

    pub fn xorReduceDD(b: *Builder, v: DD, span: u32, t: V) DD {
        var acc = v;
        var m: u32 = 1;
        while (m < span) : (m *= 2) acc = b.ddAdd(acc, .{ .hi = b.xorPartner(acc.hi, m, t), .lo = b.xorPartner(acc.lo, m, t) });
        return acc;
    }

    // ── exact arithmetic helpers ──

    /// x * x as an exact double-f32 (no overflow: |x| < 2^60).
    pub fn square(b: *Builder, x: V) DD {
        const p = b.fmul(R(x), R(x));
        if (b.caps.fused_fma) {
            const e = b.op3(.ffma, .f32, R(x), R(x), R(b.fneg(R(p))));
            return .{ .hi = p, .lo = e };
        }
        // Veltkamp's split (2^12 + 1), then Dekker's exact error
        const c = b.fmul(F(4097.0), R(x));
        const xh = b.fsub(R(c), R(b.fsub(R(c), R(x))));
        const xl = b.fsub(R(x), R(xh));
        const t1 = b.fsub(R(b.fmul(R(xh), R(xh))), R(p));
        const t2 = b.fmul(R(b.fmul(R(xh), R(xl))), F(2.0));
        const e = b.fadd(R(b.fadd(R(t1), R(t2))), R(b.fmul(R(xl), R(xl))));
        return .{ .hi = p, .lo = e };
    }

    /// a * c's rounding error, exactly (a * c = p + e).
    pub fn prodErr(b: *Builder, a: V, c: V, p: V) V {
        if (b.caps.fused_fma) return b.op3(.ffma, .f32, R(a), R(c), R(b.fneg(R(p))));
        const ca = b.fmul(F(4097.0), R(a));
        const ah = b.fsub(R(ca), R(b.fsub(R(ca), R(a))));
        const al = b.fsub(R(a), R(ah));
        const cc = b.fmul(F(4097.0), R(c));
        const ch = b.fsub(R(cc), R(b.fsub(R(cc), R(c))));
        const cl = b.fsub(R(c), R(ch));
        const t1 = b.fsub(R(b.fmul(R(ah), R(ch))), R(p));
        const t2 = b.fadd(R(t1), R(b.fmul(R(ah), R(cl))));
        const t3 = b.fadd(R(t2), R(b.fmul(R(al), R(ch))));
        return b.fadd(R(t3), R(b.fmul(R(al), R(cl))));
    }

    pub fn toReg(b: *Builder, a: Arg) V {
        return switch (a) {
            .reg => |v| v,
            .imm => b.mov(.f32, a),
        };
    }

    /// a * x + c rounded once, as the CPU's @mulAdd: ffma where the GPU
    /// fuses; elsewhere emulated exactly from correctly rounded multiplies
    /// and adds (Boldo and Melquiond's: the product split exactly (Dekker),
    /// c + its high part by TwoSum, the two low parts added with rounding
    /// to odd, then one rounding to nearest). Exact but for overflow and
    /// underflow; about 35 operations.
    pub fn fma(b: *Builder, a: Arg, x: Arg, c: Arg) V {
        if (b.caps.fused_fma) return b.op3(.ffma, .f32, a, x, c);
        const av = b.toReg(a);
        const xv = b.toReg(x);
        const cv = b.toReg(c);
        const ph = b.fmul(R(av), R(xv));
        const pl = b.prodErr(av, xv, ph);
        // (th, tl) = TwoSum(c, ph)
        const th = b.fadd(R(cv), R(ph));
        const t1 = b.fsub(R(th), R(cv));
        const tl = b.fadd(R(b.fsub(R(cv), R(b.fsub(R(th), R(t1))))), R(b.fsub(R(ph), R(t1))));
        // v = RO(tl + pl): the nearest sum, moved one ulp toward the exact one
        // when it was inexact and came out even
        const sn = b.fadd(R(tl), R(pl));
        const s1 = b.fsub(R(sn), R(tl));
        const err = b.fadd(R(b.fsub(R(tl), R(b.fsub(R(sn), R(s1))))), R(b.fsub(R(pl), R(s1))));
        const sb = b.as(.u32, sn);
        const even = b.icmp(.u32, .eq, R(b.band(R(sb), U(1))), U(0));
        const inexact = b.fcmp(.ne, R(err), F(0));
        const same = b.icmp(.u32, .eq, R(b.shr(R(b.op2(.xor, .u32, R(b.as(.u32, err)), R(sb))), 31)), U(0));
        const moved = b.sel(.u32, same, R(b.add(R(sb), U(1))), R(b.sub(R(sb), U(1))));
        const v = b.as(.f32, b.sel(.u32, b.pand(even, inexact), R(moved), R(sb)));
        return b.fadd(R(th), R(v));
    }

    /// a + c as a double-f32, symmetric in a and c (the butterfly's
    /// partners get the same bits).
    pub fn ddAdd(b: *Builder, a: DD, c: DD) DD {
        const s = b.fadd(R(a.hi), R(c.hi));
        const bb = b.fsub(R(s), R(a.hi));
        const err = b.fadd(R(b.fsub(R(a.hi), R(b.fsub(R(s), R(bb))))), R(b.fsub(R(c.hi), R(bb))));
        const lo = b.fadd(R(err), R(b.fadd(R(a.lo), R(c.lo))));
        const hi = b.fadd(R(s), R(lo));
        return .{ .hi = hi, .lo = b.fsub(R(lo), R(b.fsub(R(hi), R(s)))) };
    }

    pub fn ddZero(b: *Builder) DD {
        return .{ .hi = b.mov(.f32, F(0)), .lo = b.mov(.f32, F(0)) };
    }

    /// acc += v (loop-carried: acc's registers are written).
    pub fn ddAccumulate(b: *Builder, acc: DD, v: DD) void {
        const r = b.ddAdd(acc, v);
        b.set(acc.hi, .mov, .f32, R(r.hi), NO, NO);
        b.set(acc.lo, .mov, .f32, R(r.lo), NO, NO);
    }

    /// 1 / (hi + lo), correctly rounded but for ties of the pair.
    pub fn ddRecip(b: *Builder, s: DD) V {
        const q = b.fdiv(F(1.0), R(s.hi));
        const p = b.fmul(R(q), R(s.hi));
        const e = b.prodErr(q, s.hi, p);
        // r = 1 - q * (hi + lo): 1 - p is exact (p is within an ulp of 1)
        const r = b.fsub(R(b.fsub(R(b.fsub(F(1.0), R(p))), R(e))), R(b.fmul(R(q), R(s.lo))));
        return b.fadd(R(q), R(b.fmul(R(q), R(r))));
    }

    /// RMSNorm's 1 / sqrt(mean + eps) from the row's square sum, as
    /// lfm3_executor.rmsNormRow (mean = sum / n rounded once).
    pub fn normInverse(b: *Builder, sum: DD, n: Arg, epsilon: Arg) V {
        const mean = b.ddDiv(sum, n);
        return b.fdiv(F(1.0), R(b.fsqrt(R(b.fadd(R(mean), epsilon)))));
    }

    /// normInverse for a row of `n` elements, n a power of two: ddDiv's
    /// divisions by n as multiplications by 1 / n (x / 2^k and x * 2^-k are
    /// the same correctly rounded value of the same real number, for every
    /// x), so its bits with two fewer divisions' code.
    pub fn normInversePow2(b: *Builder, sum: DD, n: u32, epsilon: Arg) V {
        if (!std.math.isPowerOfTwo(n) or n > (1 << 24)) return b.normInverse(sum, F(@floatFromInt(n)), epsilon);
        const nf = b.mov(.f32, F(@floatFromInt(n)));
        const r_n = F(1.0 / @as(f32, @floatFromInt(n)));
        const q = b.fmul(R(sum.hi), r_n);
        const p = b.fmul(R(q), R(nf));
        const e = b.prodErr(q, nf, p);
        const r = b.fadd(R(b.fsub(R(b.fsub(R(sum.hi), R(p))), R(e))), R(sum.lo));
        const mean = b.fadd(R(q), R(b.fmul(R(r), r_n)));
        return b.fdiv(F(1.0), R(b.fsqrt(R(b.fadd(R(mean), epsilon)))));
    }

    /// (hi + lo) / n rounded once (but for ties of the pair): q = hi / n,
    /// then the remainder hi - q n (exact) + lo divided again.
    pub fn ddDiv(b: *Builder, s: DD, n: Arg) V {
        const nv = switch (n) {
            .reg => |v| v,
            .imm => b.mov(.f32, n),
        };
        const q = b.fdiv(R(s.hi), R(nv));
        const p = b.fmul(R(q), R(nv));
        const e = b.prodErr(q, nv, p);
        const r = b.fadd(R(b.fsub(R(b.fsub(R(s.hi), R(p))), R(e))), R(s.lo));
        return b.fadd(R(q), R(b.fdiv(R(r), R(nv))));
    }

    /// e^x exactly as the CPU's @exp: compiler_rt's expf (musl's f32
    /// expf: k = trunc(x / ln 2 + 1/2), Cody-Waite in two parts, the
    /// rational step with its division, scalbn), in correctly rounded f32
    /// operations only, so the CPU's bits on every GPU. Branch-free: every
    /// path computed, the right one selected.
    pub fn expCpu(b: *Builder, x: V) V {
        const bits = b.as(.u32, x);
        const sign = b.shr(R(bits), 31);
        const hx = b.band(R(bits), U(0x7fffffff));
        const negative = b.icmp(.u32, .ne, R(sign), U(0));
        // |x| > 1.5 ln 2: k = trunc(invln2 * x + (+-1/2)), else +-1
        const big = b.icmp(.u32, .gt, R(hx), U(0x3F851592));
        const halfs = b.sel(.f32, negative, F(-0.5), F(0.5));
        const kb = b.cvt(.f32, .i32, .rz, R(b.fadd(R(b.fmul(F(1.4426950216e+0), R(x))), R(halfs))));
        const ks = b.op2(.isub, .i32, I(1), R(b.shl(R(sign), 1)));
        // |x| > 0.5 ln 2: reduced; else k = 0 and x itself
        const mid = b.icmp(.u32, .gt, R(hx), U(0x3EB17218));
        const k = b.sel(.i32, mid, R(b.sel(.i32, big, R(kb), R(ks))), I(0));
        const fk = b.cvt(.i32, .f32, .rne, R(k));
        const hi = b.sel(.f32, mid, R(b.fsub(R(x), R(b.fmul(R(fk), F(6.9314575195e-1))))), R(x));
        const lo = b.sel(.f32, mid, R(b.fmul(R(fk), F(1.4286067653e-6))), F(0));
        const xr = b.sel(.f32, mid, R(b.fsub(R(hi), R(lo))), R(x));
        // y = 1 + (x c / (2 - c) - lo + hi), c = x - xx (P1 + xx P2)
        const xx = b.fmul(R(xr), R(xr));
        const poly = b.fadd(F(1.6666625440e-1), R(b.fmul(R(xx), F(-2.7667332906e-3))));
        const c = b.fsub(R(xr), R(b.fmul(R(xx), R(poly))));
        const q = b.fdiv(R(b.fmul(R(xr), R(c))), R(b.fsub(F(2.0), R(c))));
        const y = b.fadd(F(1.0), R(b.fadd(R(b.fsub(R(q), R(lo))), R(hi))));
        // scalbn(y, k): y * 2^k in at most two exact steps, the last rounded
        const over = b.icmp(.i32, .gt, R(k), I(127));
        const under = b.icmp(.i32, .lt, R(k), I(-126));
        const first = b.sel(.f32, over, F(0x1.0p127), R(b.sel(.f32, under, F(0x1.0p-102), F(1.0))));
        const k2 = b.op2(.isub, .i32, R(k), R(b.sel(.i32, over, I(127), R(b.sel(.i32, under, I(-102), I(0))))));
        const scale = b.as(.f32, b.op2(.shl, .i32, R(b.iaddS(R(k2), I(127))), U(23)));
        var r = b.fmul(R(b.fmul(R(y), R(first))), R(scale));
        // |x| <= 2^-14: 1 + x
        r = b.sel(.f32, b.icmp(.u32, .gt, R(hx), U(0x39000000)), R(r), R(b.fadd(F(1.0), R(x))));
        // x >= 88.722839: x * 2^127 (inf); x <= -103.972084: 0; NaN: x
        const overflow = b.pand(b.icmp(.u32, .ge, R(hx), U(0x42b17218)), b.op1(.pnot, .pred, R(negative)));
        r = b.sel(.f32, overflow, R(b.fmul(R(x), F(0x1.0p127))), R(r));
        const underflow = b.pand(b.icmp(.u32, .ge, R(hx), U(0x42CFF1B5)), negative);
        r = b.sel(.f32, underflow, F(0), R(r));
        return b.sel(.f32, b.icmp(.u32, .gt, R(hx), U(0x7f800000)), R(x), R(r));
    }

    /// x / (1 + e^-x), as the CPU's silu (exact division).
    pub fn silu(b: *Builder, x: V) V {
        return b.fdiv(R(x), R(b.fadd(F(1.0), R(b.expCpu(b.fneg(R(x)))))));
    }

    /// 1 / (1 + e^-x).
    pub fn sigmoid(b: *Builder, x: V) V {
        return b.fdiv(F(1.0), R(b.fadd(F(1.0), R(b.expCpu(b.fneg(R(x)))))));
    }
};

pub fn begin(s: kir.Storage, name: []const u8, threads: u32) kir.Kernel {
    return kir.Kernel.init(s, name, .{ threads, 1, 1 });
}

// ── Matrices ────────────────────────────────────────────────────────────────

/// The matrix kernels' bindings, in order.
pub const MatrixBinding = enum(u8) { weights, act_q, act_d, act_sums, out };

/// The matrix kernels' parameter words.
pub const MatrixParams = struct {
    /// Bytes from one weight row to the next.
    row_bytes: u32,
    /// Blocks a row (K / 256 for Q8_K activations, K / 32 for Q8_0).
    blocks: u32,
    rows: u32,
    /// Bytes from token t's results to t + 1's.
    out_stride: u32,
    /// Byte offsets in the bindings: the matrix's first row, the first
    /// token's activations (its values, scales, sums), its first result.
    weights: u32 = 0,
    act_q: u32 = 0,
    act_d: u32 = 0,
    act_sums: u32 = 0,
    out: u32 = 0,

    pub const WORDS = 12;

    pub fn words(p: MatrixParams, format: Format) [WORDS]u32 {
        const per_token: u32 = if (format == .q8_0) p.blocks * QK8_0 else p.blocks * QK_K;
        return .{ p.row_bytes, p.blocks, p.rows, p.out_stride, per_token, p.blocks * 4, p.blocks * 32, p.weights, p.act_q, p.act_d, p.act_sums, p.out };
    }
};

/// Workgroups of a matrix launch.
pub fn matrixGroups(caps: Caps, rows: u32) [3]u32 {
    return matrixGroupsWith(Layout.of(caps), rows);
}

pub fn matrixGroupsWith(lay: Layout, rows: u32) [3]u32 {
    const rpg = lay.rowsPerGroup();
    return .{ (rows + rpg - 1) / rpg, 1, 1 };
}

/// out[t][row] = W[row] . activations[t] for `tokens` tokens (1..8), in
/// the target's layout (Layout.of).
pub fn matrix(s: kir.Storage, caps: Caps, format: Format, tokens: u32) Error!kir.Kernel {
    return matrixWith(s, caps, Layout.of(caps), format, tokens);
}

/// out[t][row] = W[row] . activations[t] for `tokens` tokens (1..8).
/// Bindings: MatrixBinding. Params: MatrixParams.words. Rows past `rows`
/// in the last workgroup read the last row and store nothing. Weights:
/// Q4_K rows 16-byte aligned (GGUF's alignment and 144-byte blocks give it),
/// Q6_K and Q8_0 rows 2-byte aligned (their blocks are read in halves).
pub fn matrixWith(s: kir.Storage, caps: Caps, lay: Layout, format: Format, tokens: u32) Error!kir.Kernel {
    if (tokens < 1 or tokens > MAX_TOKENS) return error.Unsupported;
    if (lay.lanes != 1 and lay.lanes != 2 and lay.lanes != 4) return error.Unsupported;
    if (lay.unroll < 1 or lay.unroll > MAX_UNROLL) return error.Unsupported;
    if (lay.slots < 1 or lay.slots > MAX_SLOTS or !std.math.isPowerOfTwo(lay.slots)) return error.Unsupported;
    if (caps.subgroup < lay.threadsPerRow() or lay.threads % lay.threadsPerRow() != 0) return error.Unsupported;
    var k = begin(s, switch (format) {
        .q4_k => "lfm3_q4k",
        .q6_k => "lfm3_q6k",
        .q8_0 => "lfm3_q80",
    }, lay.threads);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    const OUT = k.binding();
    k.param_words = MatrixParams.WORDS;
    const lpt = lay.lanes;
    const tpb = lay.blockThreads();
    const tpr = lay.threadsPerRow();

    const t = b.tid(0);
    // the thread of its row, and of its slot's block
    const rt = b.band(R(t), U(tpr - 1));
    const lt = if (lay.slots == 1) rt else b.band(R(rt), U(tpb - 1));
    const row = b.add(R(b.mul(R(b.gid(0)), U(lay.rowsPerGroup()))), R(b.shr(R(t), log2(tpr))));
    const row_bytes = b.param(0);
    const blocks = b.param(1);
    const rows = b.param(2);
    const valid = b.icmp(.u32, .lt, R(row), R(rows));
    const rowc = b.umin(R(row), R(b.sub(R(rows), U(1))));
    const wrow = b.add(R(b.param(7)), R(b.mul(R(rowc), R(row_bytes))));
    const l0 = b.shl(R(lt), log2(lpt));
    const l0x4 = b.shl(R(l0), 2);
    // per token: the activation bases (this thread's lanes included)
    var aq_t: [MAX_TOKENS]V = undefined;
    var ad_t: [MAX_TOKENS]V = undefined;
    var as_t: [MAX_TOKENS]V = undefined;
    const aq0 = b.add(R(b.param(8)), R(l0x4));
    const ad0 = b.param(9);
    const as0 = b.add(R(b.param(10)), R(l0x4));
    for (0..tokens) |ti| {
        const tw: u32 = @intCast(ti);
        aq_t[ti] = if (tw == 0) aq0 else b.add(R(b.mul(R(b.param(4)), U(tw))), R(aq0));
        ad_t[ti] = if (tw == 0) ad0 else b.add(R(b.mul(R(b.param(5)), U(tw))), R(ad0));
        as_t[ti] = if (tw == 0) as0 else b.add(R(b.mul(R(b.param(6)), U(tw))), R(as0));
    }
    // the lanes' float sums
    var acc: [MAX_TOKENS][4]V = undefined;
    for (0..tokens) |ti| for (0..lpt) |j| {
        acc[ti][j] = b.mov(.f32, F(0));
    };
    const blk = b.mov(.u32, U(0));
    const mb = MB{ .W = W, .AQ = AQ, .AD = AD, .AS = AS };
    var bl = Blocks.init(&b, caps, lay, format, t, rt, wrow, blk, blocks);
    switch (format) {
        .q8_0 => q80Body(&b, mb, lpt, &bl, tokens, l0x4, &aq_t, &ad_t, &acc),
        .q4_k => q4kBody(&b, mb, lpt, &bl, tokens, l0, l0x4, &aq_t, &ad_t, &as_t, &acc),
        .q6_k => q6kBody(&b, mb, lpt, &bl, tokens, l0, l0x4, &aq_t, &ad_t, &as_t, &acc),
    }

    // Each token's lanes to the row's first thread (xor k from it is the
    // row's thread k: slot 0's, every slot holding the same sums), added as
    // the CPU adds them.
    const store = b.pand(b.icmp(.u32, .eq, R(rt), U(0)), valid);
    const row4 = b.add(R(b.param(11)), R(b.shl(R(row), 2)));
    for (0..tokens) |ti| {
        var lane: [8]V = undefined;
        for (0..8) |l| {
            const owner: u32 = @intCast(l / lpt);
            const v = acc[ti][l % lpt];
            lane[l] = if (owner == 0) v else b.shfl(.xor, v, U(owner));
        }
        const total = if (format == .q8_0) avx: {
            // GGML's AVX reduction: (l + l^4), then the halves, then the two
            var q: [4]V = undefined;
            for (0..4) |i| q[i] = b.fadd(R(lane[i + 4]), R(lane[i]));
            const h0 = b.fadd(R(q[0]), R(q[2]));
            const h1 = b.fadd(R(q[1]), R(q[3]));
            break :avx b.fadd(R(h0), R(h1));
        } else seq: {
            var sum = lane[0];
            for (1..8) |l| sum = b.fadd(R(sum), R(lane[l]));
            break :seq sum;
        };
        const addr = if (ti == 0) row4 else b.add(R(b.mul(R(b.param(3)), U(@intCast(ti)))), R(row4));
        b.if_(store);
        b.st(OUT, R(addr), 0, 5, total);
        b.endif();
    }
    try k.finish();
    return k;
}

const MB = struct { W: u8, AQ: u8, AD: u8, AS: u8 };

/// The block loop's end: the next `step` blocks, and out when all are done.
fn nextBlock(b: *Builder, boff: V, blk: V, blocks: V, block_bytes: u32, step: u32) void {
    b.set(boff, .iadd, .u32, R(boff), U(block_bytes * step), NO);
    b.set(blk, .iadd, .u32, R(blk), U(step), NO);
    b.brk(b.icmp(.u32, .ge, R(blk), R(blocks)));
}

pub const MAX_UNROLL = 4;
pub const MAX_SLOTS = 16;

/// A row's block loop (Layout.slots and unroll): unroll step
/// u of slot s takes block base + u * slots + s, base the iteration's
/// first block. The last iteration's base is moved back to blocks - step
/// (a row needs at least `step` blocks), and the blocks it takes again
/// are not added twice: any block count runs. Each block's sums are added
/// to every slot's in the CPU's block order.
const Blocks = struct {
    slots: u32,
    unroll: u32,
    block_bytes: u32,
    wrow: V,
    /// this thread's slot
    slot: V,
    /// the next block to add, and the row's block count
    blk: V,
    blocks: V,
    /// blocks - step: the last iteration's base
    last: V,
    /// the lane of each slot's thread with this thread's lanes
    src: [MAX_SLOTS]V,
    /// this iteration's: its first block plus the slot (this thread's
    /// first block), that block's weights, and how many of the
    /// iteration's blocks were added already (0 but in the last)
    bslot: V = undefined,
    boff: V = undefined,
    lag: V = undefined,

    fn init(b: *Builder, caps: Caps, lay: Layout, format: Format, t: V, rt: V, wrow: V, blk: V, blocks: V) Blocks {
        const tpb_log = log2(lay.blockThreads());
        var self = Blocks{
            .slots = lay.slots,
            .unroll = lay.unroll,
            .block_bytes = switch (format) {
                .q4_k => Q4_K_BLOCK,
                .q6_k => Q6_K_BLOCK,
                .q8_0 => Q8_0_BLOCK,
            },
            .wrow = wrow,
            .slot = undefined,
            .blk = blk,
            .blocks = blocks,
            .last = b.sub(R(blocks), U(lay.step())),
            .src = undefined,
        };
        if (lay.slots > 1) {
            self.slot = b.shr(R(rt), tpb_log);
            const slot_bits = (lay.slots - 1) << tpb_log;
            const lane0 = b.band(R(t), U((caps.subgroup - 1) & ~slot_bits));
            for (0..lay.slots) |s| self.src[s] = if (s == 0) lane0 else b.bor(R(lane0), U(@as(u32, @intCast(s)) << tpb_log));
        }
        return self;
    }

    /// The loop's start: this iteration's blocks.
    fn begin(self: *Blocks, b: *Builder) void {
        b.loop();
        const base = b.umin(R(self.blk), R(self.last));
        self.lag = b.sub(R(self.blk), R(base));
        self.bslot = if (self.slots == 1) base else b.add(R(base), R(self.slot));
        self.boff = b.add(R(b.mul(R(self.bslot), U(self.block_bytes))), R(self.wrow));
    }

    /// Unroll step u's blocks past this thread's first.
    fn ahead(self: *const Blocks, u: usize) u32 {
        return @intCast(u * self.slots);
    }

    /// Unroll step u's sums `c` (this thread's block's) added to `acc` in
    /// the CPU's order: slot 0's block, slot 1's... each from a thread of
    /// that slot with these lanes, a block of the iteration added already
    /// left out.
    fn add(self: *const Blocks, b: *Builder, u: usize, tokens: u32, lpt: u32, c: *const [MAX_TOKENS][4]V, acc: *[MAX_TOKENS][4]V) void {
        for (0..self.slots) |s| {
            const fresh = b.icmp(.u32, .le, R(self.lag), U(@intCast(u * self.slots + s)));
            for (0..tokens) |ti| for (0..lpt) |j| {
                const v = if (self.slots == 1) c[ti][j] else b.shfl(.idx, c[ti][j], R(self.src[s]));
                const sum = b.fadd(R(acc[ti][j]), R(v));
                b.set(acc[ti][j], .sel, .f32, R(sum), R(acc[ti][j]), R(fresh));
            };
        }
    }

    /// Q8_0's: unroll step u's integer sums `c` (as floats) and scales
    /// `da` (this thread's block's) fused into `acc` in the CPU's order,
    /// acc = da * c + acc a block at a time (its @mulAdd), as `add`.
    fn addFma(self: *const Blocks, b: *Builder, u: usize, tokens: u32, lpt: u32, da: *const [MAX_TOKENS]V, c: *const [MAX_TOKENS][4]V, acc: *[MAX_TOKENS][4]V) void {
        for (0..self.slots) |s| {
            const fresh = b.icmp(.u32, .le, R(self.lag), U(@intCast(u * self.slots + s)));
            for (0..tokens) |ti| {
                const a = if (self.slots == 1) da[ti] else b.shfl(.idx, da[ti], R(self.src[s]));
                for (0..lpt) |j| {
                    const v = if (self.slots == 1) c[ti][j] else b.shfl(.idx, c[ti][j], R(self.src[s]));
                    const sum = b.fma(R(a), R(v), R(acc[ti][j]));
                    b.set(acc[ti][j], .sel, .f32, R(sum), R(acc[ti][j]), R(fresh));
                }
            }
        }
    }

    /// The loop's end: the next `step` blocks, and out when all are added.
    fn end(self: *const Blocks, b: *Builder) void {
        b.set(self.blk, .iadd, .u32, R(self.blk), U(self.slots * self.unroll), NO);
        b.brk(b.icmp(.u32, .ge, R(self.blk), R(self.blocks)));
        b.endloop();
    }
};

fn q4kBody(b: *Builder, m: MB, lpt: u32, bl: *Blocks, tokens: u32, l0: V, l0x4: V, aq_t: []const V, ad_t: []const V, as_t: []const V, acc: *[MAX_TOKENS][4]V) void {
    // this thread's lanes in the minimums: their half and byte shifts
    const hi_half = b.icmp(.u32, .ge, R(l0), U(4));
    const mshift0 = b.shl(R(b.band(R(l0), U(3))), 3);
    var mshift: [4]V = undefined;
    for (0..lpt) |j| mshift[j] = if (j == 0) mshift0 else b.add(R(mshift0), U(@intCast(8 * j)));
    const unroll = bl.unroll;
    bl.begin(b);
    // every block's weights of this iteration first (their loads in flight
    // together), then each block in turn, in the CPU's order
    const boff = bl.boff;
    const qaddr = b.add(R(boff), R(l0x4));
    var hdrs: [MAX_UNROLL]V = undefined;
    var raw: [MAX_UNROLL][4]V = undefined;
    for (0..unroll) |u| {
        const ub: u32 = bl.ahead(u) * Q4_K_BLOCK;
        hdrs[u] = b.ldv(m.W, .u32, R(boff), ub, 4);
        for (0..4) |p| raw[u][p] = b.ldv(m.W, .u32, R(qaddr), ub + @as(u32, @intCast(16 + 32 * p)), lpt);
    }
    const a_off = b.shl(R(bl.bslot), 8);
    const d_off = b.shl(R(bl.bslot), 2);
    const s_off = b.shl(R(bl.bslot), 5);
    for (0..unroll) |u| {
        const hdr = hdrs[u];
        const h0 = at(hdr, 0);
        const h1 = at(hdr, 1);
        const h2 = at(hdr, 2);
        const h3 = at(hdr, 3);
        const d = b.half(h0, false);
        const dmin = b.half(h0, true);
        // GGML's four-word mask sequence (quantized_linear.unpackScalesQ4K)
        const sc_lo = b.band(R(h1), U(0x3f3f3f3f));
        const sc_hi = b.bor(R(b.band(R(h3), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h1), 6)), U(0x03030303))), 4)));
        const mn_lo = b.band(R(h2), U(0x3f3f3f3f));
        const mn_hi = b.bor(R(b.band(R(b.shr(R(h3), 4)), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h2), 6)), U(0x03030303))), 4)));
        var scale: [8]V = undefined;
        for (0..8) |j| scale[j] = b.as(.i32, b.bfeU(R(if (j < 4) sc_lo else sc_hi), U(@intCast(8 * (j % 4))), 8));
        const mnw = b.sel(.u32, hi_half, R(mn_hi), R(mn_lo));
        var minimum: [4]V = undefined;
        for (0..lpt) |j| minimum[j] = b.as(.i32, b.bfeU(R(mnw), R(mshift[j]), 8));
        // the weight nibbles: sub-block 2p the low, 2p + 1 the high nibbles of pair p
        var wq: [8][4]V = undefined;
        for (0..4) |p| {
            const w = raw[u][p];
            for (0..lpt) |j| {
                wq[2 * p][j] = b.band(R(at(w, j)), U(0x0f0f0f0f));
                wq[2 * p + 1][j] = b.band(R(b.shr(R(at(w, j)), 4)), U(0x0f0f0f0f));
            }
        }
        const ua = bl.ahead(u);
        const uq: u32 = ua * 256;
        const ud: u32 = ua * 4;
        const us: u32 = ua * 32;
        var c: [MAX_TOKENS][4]V = undefined;
        for (0..tokens) |ti| {
            const aa = b.add(R(aq_t[ti]), R(a_off));
            var aw: [8]V = undefined;
            for (0..8) |j| aw[j] = b.ldv(m.AQ, .u32, R(aa), uq + @as(u32, @intCast(32 * j)), lpt);
            const ad = b.ld(m.AD, .f32, R(b.add(R(ad_t[ti]), R(d_off))), ud, 5);
            const bs = b.ldv(m.AS, .u32, R(b.add(R(as_t[ti]), R(s_off))), us, lpt);
            const da = b.fmul(R(d), R(ad));
            const dm = b.fmul(R(dmin), R(ad));
            for (0..lpt) |j| {
                var sum: V = undefined;
                for (0..8) |sb| {
                    const dot = b.dot4(.s8u8, R(at(aw[sb], j)), R(wq[sb][j]), I(0));
                    sum = if (sb == 0) b.imulS(R(dot), R(scale[0])) else b.imadS(R(dot), R(scale[sb]), R(sum));
                }
                // the minimum: min[lane] * (bsums[2 lane] + bsums[2 lane + 1])
                const bsw = b.as(.i32, at(bs, j));
                const pair = b.iaddS(R(b.bfeS(R(bsw), U(0), 16)), R(b.bfeS(R(bsw), U(16), 16)));
                const mm = b.imulS(R(pair), R(minimum[j]));
                // sums += (d * ad) * I - (dmin * ad) * M
                const x = b.fmul(R(da), R(b.i2f(sum)));
                const y = b.fmul(R(dm), R(b.i2f(mm)));
                c[ti][j] = b.fsub(R(x), R(y));
            }
        }
        bl.add(b, u, tokens, lpt, &c, acc);
    }
    bl.end(b);
}

/// The word at an aligned word lo's address + sh / 8 (sh 0 or 16; mul
/// 65536 with 16, 0 with 0): (lo >> sh) + hi * mul, the halves apart.
fn join6(b: *Builder, lo: V, hi: V, sh: V, mul: V) V {
    return b.op3(.imad, .u32, R(hi), R(mul), R(b.op2(.shr, .u32, R(lo), R(sh))));
}

/// `n` consecutive words of a Q6_K block at aligned base + imm (+ sh / 8),
/// from n + 1 aligned loads.
fn run6(b: *Builder, binding: u8, base: V, imm: u32, n: u32, sh: V, mul: V, out: *[4]V) void {
    var w: [5]V = undefined;
    for (0..n + 1) |k| w[k] = b.ld(binding, .u32, R(base), imm + @as(u32, @intCast(4 * k)), 5);
    for (0..n) |k| out[k] = join6(b, w[k], w[k + 1], sh, mul);
}

/// A little-endian u32 at a 2-byte aligned address, from two halves.
fn word16(b: *Builder, binding: u8, addr: V, imm: u32) V {
    const lo = b.ld(binding, .u32, R(addr), imm, 4);
    const hi = b.ld(binding, .u32, R(addr), imm + 2, 4);
    return b.bor(R(lo), R(b.shl(R(hi), 16)));
}

fn q6kBody(b: *Builder, m: MB, lpt: u32, bl: *Blocks, tokens: u32, l0: V, l0x4: V, aq_t: []const V, ad_t: []const V, as_t: []const V, acc: *[MAX_TOKENS][4]V) void {
    // the quarter scales of this thread's lanes: byte 2 (q % 2) + hs of
    // word 2h + q / 2 (hs: lanes 4..7 take a block's odd scales)
    const hs = b.shr(R(l0), 2);
    const sh_even = b.shl(R(hs), 3);
    const sh_odd = b.add(R(sh_even), U(16));
    // the offset scales 2L and 2L + 1 of lane L: word L / 2, shift 16 (L % 2)
    var ow0: [4]V = undefined; // word index bit 0 / bit 1 per lane
    var ow1: [4]V = undefined;
    var osh: [4]Arg = undefined;
    for (0..lpt) |j| {
        const lane = if (j == 0) l0 else b.add(R(l0), U(@intCast(j)));
        const widx = b.shr(R(lane), 1);
        ow0[j] = b.icmp(.u32, .ne, R(b.band(R(widx), U(1))), U(0));
        ow1[j] = b.icmp(.u32, .ne, R(b.band(R(widx), U(2))), U(0));
        osh[j] = if (lpt == 1) R(b.shl(R(b.band(R(l0), U(1))), 4)) else U(@intCast(16 * (j % 2)));
    }
    const unroll = bl.unroll;
    bl.begin(b);
    // every block's weights of this iteration first (their loads in flight
    // together), then each block in turn, in the CPU's order
    const boff = bl.boff;
    // A block is 2-byte aligned: each run of its words is read as the
    // 4-byte aligned words around it (n + 1 loads for n words, not 2n
    // halves), each pair joined as (lo >> sh) + hi * mul: sh 16 and mul
    // 65536 for a block two bytes off, 0 and 0 for one that is not. An
    // unroll step's blocks are two bytes off from this thread's first
    // block (class 1) when u * slots is odd: 210 bytes a block.
    const off2 = b.band(R(boff), U(2));
    const sh0 = b.shl(R(off2), 3);
    const mul0 = b.shl(R(off2), 15);
    // per class: the aligned base (class 1's with the immediate less 2),
    // sh and mul
    const al = [2]V{ b.sub(R(boff), R(off2)), b.band(R(b.add(R(boff), U(2))), U(~@as(u32, 3))) };
    const sh = [2]V{ sh0, b.op2(.xor, .u32, R(sh0), U(16)) };
    const mul = [2]V{ mul0, b.op2(.xor, .u32, R(mul0), U(65536)) };
    const qa = [2]V{ b.add(R(al[0]), R(l0x4)), b.add(R(al[1]), R(l0x4)) };
    // per block and lane: ql (low, next) and qh (high) words of each half,
    // the scale words and d
    var low: [MAX_UNROLL][2][4]V = undefined;
    var next: [MAX_UNROLL][2][4]V = undefined;
    var high: [MAX_UNROLL][2][4]V = undefined;
    var sws: [MAX_UNROLL][4]V = undefined;
    var draw: [MAX_UNROLL]V = undefined;
    for (0..unroll) |u| {
        const ub: u32 = bl.ahead(u) * Q6_K_BLOCK;
        const cls: usize = if ((u * bl.slots) % 2 == 1) 1 else 0;
        const ua: u32 = ub - 2 * @as(u32, @intCast(cls));
        for (0..2) |h| {
            run6(b, m.W, qa[cls], ua + @as(u32, @intCast(h * 64)), lpt, sh[cls], mul[cls], &low[u][h]);
            run6(b, m.W, qa[cls], ua + @as(u32, @intCast(h * 64 + 32)), lpt, sh[cls], mul[cls], &next[u][h]);
            run6(b, m.W, qa[cls], ua + @as(u32, @intCast(128 + h * 32)), lpt, sh[cls], mul[cls], &high[u][h]);
        }
        // the scales: four aligned words and the half after them (d's
        // own where not two bytes off, so nothing past the block is read)
        var s: [5]V = undefined;
        for (0..4) |q| s[q] = b.ld(m.W, .u32, R(al[cls]), ua + @as(u32, @intCast(192 + 4 * q)), 5);
        s[4] = b.ld(m.W, .u32, R(al[cls]), ua + 208, 4);
        for (0..4) |q| sws[u][q] = join6(b, s[q], s[q + 1], sh[cls], mul[cls]);
        draw[u] = b.ld(m.W, .u32, R(boff), ub + 208, 4);
    }
    const a_off = b.shl(R(bl.bslot), 8);
    const d_off = b.shl(R(bl.bslot), 2);
    const s_off = b.shl(R(bl.bslot), 5);
    for (0..unroll) |u| {
        const sw = sws[u];
        const d = b.half(draw[u], false);
        var scale: [2][4]V = undefined;
        for (0..2) |h| for (0..4) |q| {
            scale[h][q] = b.bfeS(R(b.as(.i32, sw[2 * h + q / 2])), R(if (q % 2 == 0) sh_even else sh_odd), 8);
        };
        var osc0: [4]V = undefined;
        var osc1: [4]V = undefined;
        for (0..lpt) |j| {
            const w = b.sel(.u32, ow1[j], R(b.sel(.u32, ow0[j], R(sw[3]), R(sw[2]))), R(b.sel(.u32, ow0[j], R(sw[1]), R(sw[0]))));
            const wi = b.as(.i32, w);
            osc0[j] = b.bfeS(R(wi), osh[j], 8);
            osc1[j] = b.bfeS(R(wi), if (lpt == 1) R(b.add(R(osh[j].reg), U(8))) else U(osh[j].imm + 8), 8);
        }
        // the 6-bit values of each half's four quarters
        var quarter: [2][4][4]V = undefined;
        for (0..2) |h| for (0..lpt) |j| {
            const L = low[u][h][j];
            const N = next[u][h][j];
            const H = high[u][h][j];
            const nib = U(0x0f0f0f0f);
            const three = U(0x03030303);
            quarter[h][0][j] = b.bor(R(b.band(R(L), nib)), R(b.shl(R(b.band(R(H), three)), 4)));
            quarter[h][1][j] = b.bor(R(b.band(R(N), nib)), R(b.shl(R(b.band(R(b.shr(R(H), 2)), three)), 4)));
            quarter[h][2][j] = b.bor(R(b.band(R(b.shr(R(L), 4)), nib)), R(b.shl(R(b.band(R(b.shr(R(H), 4)), three)), 4)));
            quarter[h][3][j] = b.bor(R(b.band(R(b.shr(R(N), 4)), nib)), R(b.shl(R(b.band(R(b.shr(R(H), 6)), three)), 4)));
        };
        const ua = bl.ahead(u);
        const uq: u32 = ua * 256;
        const ud: u32 = ua * 4;
        const us: u32 = ua * 32;
        var c: [MAX_TOKENS][4]V = undefined;
        for (0..tokens) |ti| {
            const aa = b.add(R(aq_t[ti]), R(a_off));
            var aw: [2][4]V = undefined;
            for (0..2) |h| for (0..4) |q| {
                aw[h][q] = b.ldv(m.AQ, .u32, R(aa), uq + @as(u32, @intCast(h * 128 + q * 32)), lpt);
            };
            const ad = b.ld(m.AD, .f32, R(b.add(R(ad_t[ti]), R(d_off))), ud, 5);
            const bs = b.ldv(m.AS, .u32, R(b.add(R(as_t[ti]), R(s_off))), us, lpt);
            const ds = b.fmul(R(d), R(ad));
            for (0..lpt) |j| {
                var sum: V = undefined;
                var first = true;
                for (0..2) |h| for (0..4) |q| {
                    const dot = b.dot4(.s8u8, R(at(aw[h][q], j)), R(quarter[h][q][j]), I(0));
                    sum = if (first) b.imulS(R(dot), R(scale[h][q])) else b.imadS(R(dot), R(scale[h][q]), R(sum));
                    first = false;
                };
                // offset: bsums[2L] * scale[2L] + bsums[2L + 1] * scale[2L + 1]
                const bsw = b.as(.i32, at(bs, j));
                const off = b.imadS(R(b.bfeS(R(bsw), U(16), 16)), R(osc1[j]), R(b.imulS(R(b.bfeS(R(bsw), U(0), 16)), R(osc0[j]))));
                // sums += (d * ad) * (I - 32 offset)
                const z = b.fsub(R(b.i2f(sum)), R(b.fmul(F(32.0), R(b.i2f(off)))));
                c[ti][j] = b.fmul(R(ds), R(z));
            }
        }
        bl.add(b, u, tokens, lpt, &c, acc);
    }
    bl.end(b);
}

fn q80Body(b: *Builder, m: MB, lpt: u32, bl: *Blocks, tokens: u32, l0x4: V, aq_t: []const V, ad_t: []const V, acc: *[MAX_TOKENS][4]V) void {
    const unroll = bl.unroll;
    bl.begin(b);
    // every block's weights of this iteration first, then each in turn
    const boff = bl.boff;
    const qaddr = b.add(R(boff), R(l0x4));
    var w: [MAX_UNROLL][4]V = undefined;
    var dw: [MAX_UNROLL]V = undefined;
    for (0..unroll) |u| {
        const ub: u32 = bl.ahead(u) * Q8_0_BLOCK;
        dw[u] = b.ld(m.W, .u32, R(boff), ub, 4);
        for (0..lpt) |j| w[u][j] = word16(b, m.W, qaddr, ub + @as(u32, @intCast(2 + 4 * j)));
    }
    const a_off = b.shl(R(bl.bslot), 5);
    const d_off = b.shl(R(bl.bslot), 2);
    for (0..unroll) |u| {
        const d = b.half(dw[u], false);
        const ua = bl.ahead(u);
        var da: [MAX_TOKENS]V = undefined;
        var c: [MAX_TOKENS][4]V = undefined;
        for (0..tokens) |ti| {
            const aw = b.ldv(m.AQ, .u32, R(b.add(R(aq_t[ti]), R(a_off))), ua * 32, lpt);
            const ad = b.ld(m.AD, .f32, R(b.add(R(ad_t[ti]), R(d_off))), ua * 4, 5);
            da[ti] = b.fmul(R(d), R(ad));
            for (0..lpt) |j| c[ti][j] = b.i2f(b.dot4(.s8s8, R(at(aw, j)), R(w[u][j]), I(0)));
        }
        // the CPU's @mulAdd: fused where the GPU fuses
        bl.addFma(b, u, tokens, lpt, &da, &c, acc);
    }
    bl.end(b);
}

// ── Tiled matrices (a prompt's part) ────────────────────────────────────────
//
// A prompt's part multiplies every weight block by many tokens; `matrix`
// reads each token's activations again for every row and keeps few loads in
// flight. The tiled kernels take TILE_ROWS rows by up to TILE_TOKENS tokens
// a workgroup: each block's activations (the tile's tokens) and weights
// (its rows: the quants decoded to bytes, the scales unpacked) are staged in
// shared memory once, the next block's loads in flight while the current
// one is multiplied, and each thread multiplies one of the CPU's eight lanes
// for 4 rows by 8 tokens out of shared memory. The integer sums, the float
// epilogue of each block and the lanes' final sum in order are matrix's (the
// CPU's), so the results are the CPU's bits.

/// Rows a tiled workgroup takes (8 quads of rows).
pub const TILE_ROWS = 32;
/// Tokens a thread of a tiled workgroup takes (a token group).
pub const TILE_GROUP_TOKENS = 8;
/// Token groups a tiled workgroup takes at most: 32 tokens, 256 threads.
pub const MAX_TILE_GROUPS = 4;
pub const TILE_TOKENS = MAX_TILE_GROUPS * TILE_GROUP_TOKENS;

/// The tiled kernels' parameter words: matrix's, then the call's tokens.
pub const TiledParams = struct {
    m: MatrixParams,
    tokens: u32,

    pub const WORDS = MatrixParams.WORDS + 1;

    pub fn words(p: TiledParams) [WORDS]u32 {
        var w: [WORDS]u32 = undefined;
        w[0..MatrixParams.WORDS].* = p.m.words(.q4_k);
        w[MatrixParams.WORDS] = p.tokens;
        return w;
    }
};

/// Workgroups of a tiled launch of `groups` token groups: the tokens'
/// tiles across (a row tile's token tiles side by side, so its weights are
/// read from the L2 by all but the first), the rows' tiles down.
pub fn tiledGroups(groups: u32, rows: u32, tokens: u32) [3]u32 {
    const tt = groups * TILE_GROUP_TOKENS;
    return .{ (tokens + tt - 1) / tt, (rows + TILE_ROWS - 1) / TILE_ROWS, 1 };
}

/// Shared memory of a tiled workgroup (byte offsets, each 16-byte aligned):
/// a block's activations, as words [token][half][lane][4] (word j of half h
/// is sub-block 4h + j's four elements of the lane), their scales, their
/// bsums (Q4_K: each lane's pair added; Q6_K: the pair as two words), the
/// rows' quants decoded to bytes [row][half][lane][4] as the activations,
/// their scales (Q4_K: [row][8]; Q6_K: [row][lane / 4][8], the scale of
/// each of a lane's eight sub-blocks of 32), minimums (Q4_K: [row][8]) or
/// the scales as the bsums pair them (Q6_K: [row][16]), and d (and dmin).
const TileShared = struct {
    a: u32,
    ad: u32,
    ax: u32,
    w: u32,
    s: u32,
    m: u32,
    d: u32,
    total: u32,

    fn of(format: Format, tt: u32) TileShared {
        const q6 = format == .q6_k;
        var o: TileShared = undefined;
        var n: u32 = 0;
        o.a = n;
        n += tt * 256;
        o.ad = n;
        n += std.mem.alignForward(u32, tt * 4, 16);
        o.ax = n;
        n += tt * @as(u32, if (q6) 64 else 32);
        o.w = n;
        n += TILE_ROWS * 256;
        o.s = n;
        n += TILE_ROWS * @as(u32, if (q6) 64 else 32);
        o.m = n;
        n += TILE_ROWS * @as(u32, if (q6) 64 else 32);
        o.d = n;
        n += TILE_ROWS * 8;
        o.total = n;
        return o;
    }
};

/// A block's global loads for its staging, in registers while the block
/// before it is multiplied.
const TileLoads = struct {
    /// The thread's token's activation words (sub-blocks 0..7 of its lane),
    /// the token's scale and the lane's bsums word.
    aw: [8]V,
    ad: V,
    bs: V,
    /// The thread's rows' quant words: Q4_K the four of its lane, Q6_K the
    /// aligned pairs around the six (low, next and high of each half).
    raw: [4][12]V,
    /// Q6_K: each row's two-byte offset as a shift and a multiplier.
    sh: [4]V,
    mul: [4]V,
    /// The header row's words (threads 0..31): Q4_K d, dmin and the packed
    /// scales; Q6_K the scales' aligned words and d's half.
    hdr: [6]V,
    hsh: V,
    hmul: V,
};

const TileCtx = struct {
    format: Format,
    threads: u32,
    tt: u32,
    sh: TileShared,
    W: u8,
    AQ: u8,
    AD: u8,
    AS: u8,
    t: V,
    l: V,
    /// Staging: this thread's token (its activations' bases), its rows
    /// (their bases in the weights) and the header row's base.
    st_tok: V,
    aq_tok: V,
    ad_tok: V,
    as_tok: V,
    w_rows: u32,
    st_row: [4]V,
    wrow: [4]V,
    hdr_on: V,
    hrow: V,
};

/// An integer x with |x| < 2^22 as f32, exactly (i2f's value) in two
/// full-rate ops: 1.5 * 2^23 + x has x in its mantissa (an ulp of 1 from
/// 2^23 to 2^24), and taking 1.5 * 2^23 away again is exact. Turing's I2F
/// is a quarter-rate op.
fn smallF32(b: *Builder, x: V) V {
    return b.fsub(R(b.as(.f32, b.add(R(x), U(0x4B400000)))), F(12582912.0));
}

fn blockBytes(format: Format) u32 {
    return switch (format) {
        .q4_k => Q4_K_BLOCK,
        .q6_k => Q6_K_BLOCK,
        .q8_0 => Q8_0_BLOCK,
    };
}

/// Block `blk`'s loads (the tile's tokens' activations, its rows' quants,
/// the header rows).
fn tileLoad(b: *Builder, c: *const TileCtx, blk: V) TileLoads {
    var x: TileLoads = undefined;
    const q6 = c.format == .q6_k;
    const bb = blockBytes(c.format);
    const aq = b.add(R(c.aq_tok), R(b.shl(R(blk), 8)));
    for (0..8) |sb| x.aw[sb] = b.ld(c.AQ, .u32, R(aq), @intCast(sb * 32), 5);
    x.ad = b.ld(c.AD, .f32, R(b.add(R(c.ad_tok), R(b.shl(R(blk), 2)))), 0, 5);
    x.bs = b.ld(c.AS, .u32, R(b.add(R(c.as_tok), R(b.shl(R(blk), 5)))), 0, 5);
    const boff = b.mul(R(blk), U(bb));
    const l4 = b.shl(R(c.l), 2);
    for (0..c.w_rows) |i| {
        const base = b.add(R(c.wrow[i]), R(boff));
        if (!q6) {
            const qa = b.add(R(base), R(l4));
            for (0..4) |p| x.raw[i][p] = b.ld(c.W, .u32, R(qa), @intCast(16 + 32 * p), 5);
        } else {
            // (a block is 2-byte aligned: each word from the aligned pair
            // around it, joined at the store)
            const off2 = b.band(R(base), U(2));
            x.sh[i] = b.shl(R(off2), 3);
            x.mul[i] = b.shl(R(off2), 15);
            const qa = b.add(R(b.sub(R(base), R(off2))), R(l4));
            const offs = [6]u32{ 0, 32, 64, 96, 128, 160 };
            for (offs, 0..) |o, w| {
                x.raw[i][2 * w] = b.ld(c.W, .u32, R(qa), o, 5);
                x.raw[i][2 * w + 1] = b.ld(c.W, .u32, R(qa), o + 4, 5);
            }
        }
    }
    b.if_(c.hdr_on);
    const hb = b.add(R(c.hrow), R(boff));
    if (!q6) {
        const h = b.ldv(c.W, .u32, R(hb), 0, 4);
        for (0..4) |w| x.hdr[w] = at(h, w);
    } else {
        const off2 = b.band(R(hb), U(2));
        x.hsh = b.shl(R(off2), 3);
        x.hmul = b.shl(R(off2), 15);
        const al = b.sub(R(hb), R(off2));
        for (0..4) |q| x.hdr[q] = b.ld(c.W, .u32, R(al), @intCast(192 + 4 * q), 5);
        x.hdr[4] = b.ld(c.W, .u32, R(al), 208, 4);
        x.hdr[5] = b.ld(c.W, .u32, R(hb), 208, 4);
    }
    b.endif();
    return x;
}

/// `x` (a block's loads) decoded into shared memory.
fn tileStore(b: *Builder, c: *const TileCtx, x: *const TileLoads) void {
    const q6 = c.format == .q6_k;
    const sh = c.sh;
    const l16 = b.shl(R(c.l), 4);
    // activations: [token][half][lane][4]
    const sa = b.add(R(b.shl(R(c.st_tok), 8)), R(l16));
    for (0..2) |h| {
        const v = b.k.vec(.u32, 4);
        for (0..4) |j| b.set(at(v, j), .mov, .u32, R(x.aw[4 * h + j]), NO, NO);
        b.sts(R(sa), sh.a + @as(u32, @intCast(h * 128)), v, 4);
    }
    b.if_(b.icmp(.u32, .eq, R(c.l), U(0)));
    b.sts(R(b.shl(R(c.st_tok), 2)), sh.ad, x.ad, 1);
    b.endif();
    const bsw = b.as(.i32, x.bs);
    const lo = b.bfeS(R(bsw), U(0), 16);
    const hi = b.bfeS(R(bsw), U(16), 16);
    if (!q6) {
        b.sts(R(b.add(R(b.shl(R(c.st_tok), 5)), R(b.shl(R(c.l), 2)))), sh.ax, b.iaddS(R(lo), R(hi)), 1);
    } else {
        const v = b.k.vec(.i32, 2);
        b.set(at(v, 0), .mov, .i32, R(lo), NO, NO);
        b.set(at(v, 1), .mov, .i32, R(hi), NO, NO);
        b.sts(R(b.add(R(b.shl(R(c.st_tok), 6)), R(b.shl(R(c.l), 3)))), sh.ax, v, 2);
    }
    // the rows' quants as bytes, sub-blocks of 32 in order
    const nib = U(0x0f0f0f0f);
    for (0..c.w_rows) |i| {
        var q: [8]V = undefined;
        if (!q6) {
            for (0..4) |p| {
                q[2 * p] = b.band(R(x.raw[i][p]), nib);
                q[2 * p + 1] = b.band(R(b.shr(R(x.raw[i][p]), 4)), nib);
            }
        } else {
            var w: [6]V = undefined;
            for (0..6) |k| w[k] = join6(b, x.raw[i][2 * k], x.raw[i][2 * k + 1], x.sh[i], x.mul[i]);
            const three = U(0x03030303);
            for (0..2) |h| {
                const L = w[2 * h];
                const N = w[2 * h + 1];
                const H = w[4 + h];
                q[4 * h + 0] = b.bor(R(b.band(R(L), nib)), R(b.shl(R(b.band(R(H), three)), 4)));
                q[4 * h + 1] = b.bor(R(b.band(R(N), nib)), R(b.shl(R(b.band(R(b.shr(R(H), 2)), three)), 4)));
                q[4 * h + 2] = b.bor(R(b.band(R(b.shr(R(L), 4)), nib)), R(b.shl(R(b.band(R(b.shr(R(H), 4)), three)), 4)));
                q[4 * h + 3] = b.bor(R(b.band(R(b.shr(R(N), 4)), nib)), R(b.shl(R(b.band(R(b.shr(R(H), 6)), three)), 4)));
            }
        }
        const sw = b.add(R(b.shl(R(c.st_row[i]), 8)), R(l16));
        for (0..2) |h| {
            const v = b.k.vec(.u32, 4);
            for (0..4) |j| b.set(at(v, j), .mov, .u32, R(q[4 * h + j]), NO, NO);
            b.sts(R(sw), sh.w + @as(u32, @intCast(h * 128)), v, 4);
        }
    }
    // the header rows: scales, minimums (or the paired scales), d
    b.if_(c.hdr_on);
    const hr = c.t; // (threads 0..31: row t)
    if (!q6) {
        const h0 = x.hdr[0];
        const h1 = x.hdr[1];
        const h2 = x.hdr[2];
        const h3 = x.hdr[3];
        const dd = b.k.vec(.f32, 2);
        b.set(at(dd, 0), .mov, .f32, R(b.half(h0, false)), NO, NO);
        b.set(at(dd, 1), .mov, .f32, R(b.half(h0, true)), NO, NO);
        b.sts(R(b.shl(R(hr), 3)), sh.d, dd, 2);
        // GGML's four-word mask sequence (quantized_linear.unpackScalesQ4K)
        const sc_lo = b.band(R(h1), U(0x3f3f3f3f));
        const sc_hi = b.bor(R(b.band(R(h3), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h1), 6)), U(0x03030303))), 4)));
        const mn_lo = b.band(R(h2), U(0x3f3f3f3f));
        const mn_hi = b.bor(R(b.band(R(b.shr(R(h3), 4)), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h2), 6)), U(0x03030303))), 4)));
        const r32 = b.shl(R(hr), 5);
        const words = [4]V{ sc_lo, sc_hi, mn_lo, mn_hi };
        for (words, 0..) |wd, wi| {
            const v = b.k.vec(.i32, 4);
            for (0..4) |j| b.set(at(v, j), .mov, .i32, R(b.as(.i32, b.bfeU(R(wd), U(@intCast(8 * j)), 8))), NO, NO);
            const base: u32 = if (wi < 2) sh.s else sh.m;
            b.sts(R(r32), base + @as(u32, @intCast(16 * (wi % 2))), v, 4);
        }
    } else {
        var sw: [4]V = undefined;
        for (0..4) |q| sw[q] = b.as(.i32, join6(b, x.hdr[q], x.hdr[q + 1], x.hsh, x.hmul));
        b.sts(R(b.shl(R(hr), 3)), sh.d, b.half(x.hdr[5], false), 1);
        const r64 = b.shl(R(hr), 6);
        // [row][lane / 4][8]: sub-block of 32 j's scale for lanes of half
        // hs is scale 2 j + hs; and the sixteen as the bsums pair them
        for (0..2) |hs| for (0..2) |part| {
            const v = b.k.vec(.i32, 4);
            for (0..4) |jj| {
                const sc: u32 = @intCast(2 * (4 * part + jj) + hs);
                b.set(at(v, jj), .mov, .i32, R(b.bfeS(R(sw[sc / 4]), U(8 * (sc % 4)), 8)), NO, NO);
            }
            b.sts(R(r64), sh.s + @as(u32, @intCast(32 * hs + 16 * part)), v, 4);
        };
        for (0..4) |q| {
            const v = b.k.vec(.i32, 4);
            for (0..4) |jj| b.set(at(v, jj), .mov, .i32, R(b.bfeS(R(sw[q]), U(@intCast(8 * jj)), 8)), NO, NO);
            b.sts(R(r64), sh.m + @as(u32, @intCast(16 * q)), v, 4);
        }
    }
    b.endif();
}

/// out[t][row] = W[row] . activations[t] for a prompt's part: TILE_ROWS
/// rows by `groups` * 8 tokens a workgroup (64 * groups threads), the call's
/// tokens in the last parameter word. Bindings: MatrixBinding. Params:
/// TiledParams.words. Groups: tiledGroups. Q4_K and Q6_K; weights as
/// matrix's. Rows and tokens past the call's read the last one's and store
/// nothing.
pub fn matrixTiled(s: kir.Storage, caps: Caps, format: Format, groups: u32) Error!kir.Kernel {
    if (format == .q8_0 or groups < 1 or groups > MAX_TILE_GROUPS or !std.math.isPowerOfTwo(groups)) return error.Unsupported;
    const threads: u32 = 64 * groups;
    const tt: u32 = groups * TILE_GROUP_TOKENS;
    if (threads > caps.max_group) return error.Unsupported;
    const q6 = format == .q6_k;
    var k = begin(s, if (q6) "lfm3_q6k_tiled" else "lfm3_q4k_tiled", threads);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    const OUT = k.binding();
    k.param_words = TiledParams.WORDS;
    const sh = TileShared.of(format, tt);
    // (the lanes' sums at the end: half the tile's outputs at a time)
    k.shared_bytes = @max(sh.total, 512 * tt);
    if (k.shared_bytes > caps.shared_bytes) return error.Unsupported;

    const t = b.tid(0);
    const l = b.band(R(t), U(7));
    const rq = b.band(R(b.shr(R(t), 3)), U(7));
    const tg = b.shr(R(t), 6);
    const row_bytes = b.param(0);
    const blocks = b.param(1);
    const rows = b.param(2);
    const ntok = b.param(12);
    const tok_base = b.mul(R(b.gid(0)), U(tt));
    const row_base = b.mul(R(b.gid(1)), U(TILE_ROWS));
    const last_tok = b.sub(R(ntok), U(1));
    const last_row = b.sub(R(rows), U(1));

    // staging: a token and a lane a thread; rows by 8 threads; the header
    // rows by threads 0..31
    var c = TileCtx{
        .format = format,
        .threads = threads,
        .tt = tt,
        .sh = sh,
        .W = W,
        .AQ = AQ,
        .AD = AD,
        .AS = AS,
        .t = t,
        .l = l,
        .st_tok = b.shr(R(t), 3),
        .aq_tok = undefined,
        .ad_tok = undefined,
        .as_tok = undefined,
        .w_rows = TILE_ROWS * 8 / threads,
        .st_row = undefined,
        .wrow = undefined,
        .hdr_on = b.icmp(.u32, .lt, R(t), U(TILE_ROWS)),
        .hrow = undefined,
    };
    const gtok = b.umin(R(b.add(R(tok_base), R(c.st_tok))), R(last_tok));
    c.aq_tok = b.add(R(b.add(R(b.param(8)), R(b.mul(R(gtok), R(b.param(4)))))), R(b.shl(R(l), 2)));
    c.ad_tok = b.add(R(b.param(9)), R(b.mul(R(gtok), R(b.param(5)))));
    c.as_tok = b.add(R(b.add(R(b.param(10)), R(b.mul(R(gtok), R(b.param(6)))))), R(b.shl(R(l), 2)));
    for (0..c.w_rows) |i| {
        c.st_row[i] = b.add(R(b.shr(R(t), 3)), U(@intCast(i * threads / 8)));
        const grow = b.umin(R(b.add(R(row_base), R(c.st_row[i]))), R(last_row));
        c.wrow[i] = b.add(R(b.param(7)), R(b.mul(R(grow), R(row_bytes))));
    }
    {
        const grow = b.umin(R(b.add(R(row_base), R(b.band(R(t), U(TILE_ROWS - 1))))), R(last_row));
        c.hrow = b.add(R(b.param(7)), R(b.mul(R(grow), R(row_bytes))));
    }

    // this thread's outputs: lane l of rows rq * 4 .. + 3, tokens tg * 8 .. + 7
    var acc: [4][TILE_GROUP_TOKENS]V = undefined;
    for (0..4) |r| for (0..TILE_GROUP_TOKENS) |j| {
        acc[r][j] = b.mov(.f32, F(0));
    };
    const l16 = b.shl(R(l), 4);
    const l4 = b.shl(R(l), 2);
    const base_w = b.add(R(b.shl(R(rq), 10)), R(l16));
    const base_s = if (q6) b.add(R(b.shl(R(rq), 8)), R(b.shl(R(b.shr(R(l), 2)), 5))) else b.shl(R(rq), 7);
    const base_m = if (q6) b.add(R(b.shl(R(rq), 8)), R(b.shl(R(l), 3))) else b.add(R(b.shl(R(rq), 7)), R(l4));
    const base_d = b.shl(R(rq), 5);
    const base_a = b.add(R(b.shl(R(tg), 11)), R(l16));
    const base_ad = b.shl(R(tg), 5);
    const base_x = if (q6) b.add(R(b.shl(R(tg), 9)), R(b.shl(R(l), 3))) else b.add(R(b.shl(R(tg), 8)), R(l4));
    const rs: u32 = if (q6) 64 else 32;

    const blk = b.mov(.u32, U(0));
    {
        const x0 = tileLoad(&b, &c, blk);
        tileStore(&b, &c, &x0);
        b.barrier();
    }
    b.loop();
    {
        const nxt = b.umin(R(b.add(R(blk), U(1))), R(b.sub(R(blocks), U(1))));
        const x = tileLoad(&b, &c, nxt);
        // this block: the rows' quants, scales, d (and minimums or paired
        // scales), then each token's activations against them
        var wv: [4][2]V = undefined;
        var sv: [4][2]V = undefined;
        var dd: [4]V = undefined;
        var mv: [4]V = undefined;
        for (0..4) |r| {
            const ru: u32 = @intCast(r);
            for (0..2) |h| {
                wv[r][h] = b.lds(.u32, R(base_w), sh.w + ru * 256 + @as(u32, @intCast(h * 128)), 4);
                sv[r][h] = b.lds(.i32, R(base_s), sh.s + ru * rs + @as(u32, @intCast(h * 16)), 4);
            }
            dd[r] = b.lds(.f32, R(base_d), sh.d + ru * 8, if (q6) 1 else 2);
            mv[r] = b.lds(.i32, R(base_m), sh.m + ru * rs, if (q6) 2 else 1);
        }
        // (the code is issued in the order written: each step is written
        // for the four rows side by side, so no result is read right after
        // it is made. A token's loads a token ahead held too many
        // registers for sm_75)
        const TokLoads = struct { av: [2]V, ad: V, ax: V };
        const tokLoads = struct {
            fn f(bb: *Builder, ju: u32, ba: V, bad: V, bx: V, s_: TileShared, q6_: bool) TokLoads {
                var o: TokLoads = undefined;
                for (0..2) |h| o.av[h] = bb.lds(.u32, R(ba), s_.a + ju * 256 + @as(u32, @intCast(h * 128)), 4);
                o.ad = bb.lds(.f32, R(bad), s_.ad + ju * 4, 1);
                o.ax = bb.lds(.i32, R(bx), s_.ax + ju * @as(u32, if (q6_) 64 else 32), if (q6_) 2 else 1);
                return o;
            }
        }.f;
        for (0..TILE_GROUP_TOKENS) |j| {
            const cur = tokLoads(&b, @intCast(j), base_a, base_ad, base_x, sh, q6);
            const av = cur.av;
            const ad = cur.ad;
            const ax = cur.ax;
            var sum: [4]V = undefined;
            for (0..8) |sb| {
                var dot: [4]V = undefined;
                for (0..4) |r| dot[r] = b.dot4(.s8u8, R(at(av[sb / 4], sb % 4)), R(at(wv[r][sb / 4], sb % 4)), I(0));
                for (0..4) |r| {
                    const scale = at(sv[r][sb / 4], sb % 4);
                    sum[r] = if (sb == 0) b.imulS(R(dot[r]), R(scale)) else b.imadS(R(dot[r]), R(scale), R(sum[r]));
                }
            }
            var cv: [4]V = undefined;
            if (!q6) {
                // sums += (d * ad) * I - (dmin * ad) * min * (bsums pair)
                // (|I| <= 8 * 63 * 4 * 127 * 15 and |M| <= 63 * 32 * 127,
                // both under 2^22: smallF32's exact conversion)
                var da: [4]V = undefined;
                var dm: [4]V = undefined;
                var mm: [4]V = undefined;
                var fi: [4]V = undefined;
                var fm: [4]V = undefined;
                var px: [4]V = undefined;
                var y: [4]V = undefined;
                for (0..4) |r| da[r] = b.fmul(R(at(dd[r], 0)), R(ad));
                for (0..4) |r| dm[r] = b.fmul(R(at(dd[r], 1)), R(ad));
                for (0..4) |r| mm[r] = b.imulS(R(ax), R(mv[r]));
                for (0..4) |r| fi[r] = smallF32(&b, sum[r]);
                for (0..4) |r| fm[r] = smallF32(&b, mm[r]);
                for (0..4) |r| px[r] = b.fmul(R(da[r]), R(fi[r]));
                for (0..4) |r| y[r] = b.fmul(R(dm[r]), R(fm[r]));
                for (0..4) |r| cv[r] = b.fsub(R(px[r]), R(y[r]));
            } else {
                // sums += (d * ad) * (I - 32 (bsums . paired scales))
                // (|I| up to 8 * 128 * 4 * 63 * 127: converted as the
                // CPU does; |offset| <= 2 * 16 * 127 * 128 < 2^22)
                var off: [4]V = undefined;
                var ds: [4]V = undefined;
                var fi: [4]V = undefined;
                var fo: [4]V = undefined;
                var z: [4]V = undefined;
                for (0..4) |r| off[r] = b.imulS(R(at(ax, 0)), R(at(mv[r], 0)));
                for (0..4) |r| off[r] = b.imadS(R(at(ax, 1)), R(at(mv[r], 1)), R(off[r]));
                for (0..4) |r| ds[r] = b.fmul(R(dd[r]), R(ad));
                for (0..4) |r| fi[r] = b.i2f(sum[r]);
                for (0..4) |r| fo[r] = b.fmul(F(32.0), R(smallF32(&b, off[r])));
                for (0..4) |r| z[r] = b.fsub(R(fi[r]), R(fo[r]));
                for (0..4) |r| cv[r] = b.fmul(R(ds[r]), R(z[r]));
            }
            for (0..4) |r| b.set(acc[r][j], .fadd, .f32, R(acc[r][j]), R(cv[r]), NO);
        }
        b.barrier();
        tileStore(&b, &c, &x);
        b.barrier();
        b.set(blk, .iadd, .u32, R(blk), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(blk), R(blocks)));
    }
    b.endloop();

    // The lanes added in the CPU's order: half the tile's outputs at a
    // time through shared memory ([token][row][lane] words), each thread
    // then two outputs' eight lanes.
    const red = b.add(R(b.add(R(b.shl(R(tg), 12)), R(b.shl(R(rq), 7)))), R(l4));
    const out_stride = b.param(3);
    const out0 = b.param(11);
    for (0..2) |q| {
        for (0..4) |r| for (0..4) |jj| {
            b.sts(R(red), @intCast(jj * 1024 + r * 32), acc[r][4 * q + jj], 1);
        };
        b.barrier();
        for (0..2) |pi| {
            const p = b.add(R(t), U(@intCast(pi * threads)));
            const lanes = [2]V{ b.lds(.f32, R(b.shl(R(p), 5)), 0, 4), b.lds(.f32, R(b.shl(R(p), 5)), 16, 4) };
            var sum = at(lanes[0], 0);
            for (1..8) |ln| sum = b.fadd(R(sum), R(at(lanes[ln / 4], ln % 4)));
            const rowl = b.band(R(p), U(TILE_ROWS - 1));
            const tl = b.shr(R(p), 5);
            const tokl = b.add(R(b.shl(R(b.shr(R(tl), 2)), 3)), R(b.add(R(b.band(R(tl), U(3))), U(@intCast(4 * q)))));
            const grow = b.add(R(row_base), R(rowl));
            const gt = b.add(R(tok_base), R(tokl));
            const ok = b.pand(b.icmp(.u32, .lt, R(grow), R(rows)), b.icmp(.u32, .lt, R(gt), R(ntok)));
            b.if_(ok);
            b.st(OUT, R(b.add(R(b.add(R(out0), R(b.mul(R(gt), R(out_stride))))), R(b.shl(R(grow), 2)))), 0, 5, sum);
            b.endif();
        }
        b.barrier();
    }
    try k.finish();
    return k;
}

// ── Tensor-core matrices (a prompt's part, Caps.mma) ────────────────────────
//
// The tiled kernel's tile (TILE_ROWS rows by TILE_TOKENS tokens), its
// integer sums made by KIR's mma (IMMA.8816 on Turing). A lane of the CPU's
// (four elements of every sub-block of 32: "slice" s here, to keep it apart
// from a warp's lanes) is, for one row and token, the dot product of 32
// activation bytes with the row's quants each times its sub-block's scale:
// I_s = sum over sub-blocks b of scale_b * dot4. Each scale (6 bits) is
// split into 16 hi + lo (lo 4 bits, hi 2): a quant (4 bits) times either
// fits a byte, so one 32-bit multiply scales four quant bytes at once, and
// I_s = 16 (a . q hi) + (a . q lo) from two mma chains: the CPU's integer.
// The minimums' term's product and the conversions are exact in f32, the
// epilogue's roundings the CPU's: the CPU's bits.
//
// A warp takes 8 rows by 32 tokens: mma's m (8) the tokens of a token group,
// its n (8) the rows, its k (16) four sub-blocks' four elements of a slice:
// chunk q of lane l (j = l % 4) is sub-block 2 j + q, so chunk 0 takes the
// low nibbles of the row's quant bytes 32 j .. 32 j + 31 and chunk 1 their
// high ones. Each thread so has all eight slices of its outputs (row 2 j
// and 2 j + 1 of the warp's, token l / 4 of each group) and adds them in
// order itself.

/// Threads of a tensor-core matrix workgroup (four warps).
pub const MMA_THREADS = 128;

/// Shared memory of a tensor-core workgroup: the activations (token stride
/// 72 words, sub-block b's two chunks of four words at chunk 2 b + h +
/// b / 4, so a quarter-warp's sixteen-byte reads fall in eight banks
/// apart), their scales, their bsums pairs as f32 [token][8], the rows'
/// scales [row][8] (words), minimums as f32 [row][8], d and dmin.
const MmaShared = struct {
    const a = 0;
    const A_TOKEN = 288;
    const ad = a + TILE_TOKENS * A_TOKEN;
    const fp = ad + TILE_TOKENS * 4;
    const sc = fp + TILE_TOKENS * 32;
    const fm = sc + TILE_ROWS * 32;
    const d = fm + TILE_ROWS * 32;
    const total = d + TILE_ROWS * 8;

    /// The byte offset of sub-block b's half h in a token's row.
    fn chunk(blk: u32, h: u32) u32 {
        return 16 * (2 * blk + h + blk / 4);
    }
};

/// out[t][row] = W[row] . activations[t] on the tensor cores (Caps.mma):
/// TILE_ROWS rows by TILE_TOKENS tokens a workgroup of MMA_THREADS, the
/// call's tokens in the last parameter word. Bindings: MatrixBinding.
/// Params: TiledParams.words. Groups: tiledGroups(MAX_TILE_GROUPS, ..).
/// Q4_K and Q6_K (matrixMma6's).
pub fn matrixMma(s: kir.Storage, caps: Caps, format: Format) Error!kir.Kernel {
    if (format == .q6_k) return matrixMma6(s, caps);
    if (format != .q4_k or !caps.mma or caps.subgroup != 32 or caps.max_group < MMA_THREADS) return error.Unsupported;
    if (MmaShared.total > caps.shared_bytes) return error.Unsupported;
    var k = begin(s, "lfm3_q4k_mma", MMA_THREADS);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    const OUT = k.binding();
    k.param_words = TiledParams.WORDS;
    k.shared_bytes = MmaShared.total;
    const SH = MmaShared;

    const t = b.tid(0);
    const ln = b.band(R(t), U(31));
    const wp = b.shr(R(t), 5);
    const j = b.band(R(ln), U(3));
    const g = b.shr(R(ln), 2);
    const row_bytes = b.param(0);
    const blocks = b.param(1);
    const rows = b.param(2);
    const ntok = b.param(12);
    const tok_base = b.mul(R(b.gid(0)), U(TILE_TOKENS));
    const row_base = b.mul(R(b.gid(1)), U(TILE_ROWS));
    const last_tok = b.sub(R(ntok), U(1));
    const last_row = b.sub(R(rows), U(1));
    const wbase = b.param(7);

    // Staging (each block): thread t a quarter of token t / 4's activations
    // (sub-blocks 2 (t % 4) and + 1) and its two bsums pairs; threads
    // 0..31 a row's header each.
    const st_tok = b.shr(R(t), 2);
    const st_q = b.band(R(t), U(3));
    const gtok = b.umin(R(b.add(R(tok_base), R(st_tok))), R(last_tok));
    const aq_tok = b.add(R(b.add(R(b.param(8)), R(b.mul(R(gtok), R(b.param(4)))))), R(b.shl(R(st_q), 6)));
    const ad_tok = b.add(R(b.param(9)), R(b.mul(R(gtok), R(b.param(5)))));
    const as_tok = b.add(R(b.add(R(b.param(10)), R(b.mul(R(gtok), R(b.param(6)))))), R(b.shl(R(st_q), 3)));
    const st_a = b.mul(R(st_tok), U(SH.A_TOKEN));
    const hdr_on = b.icmp(.u32, .lt, R(t), U(TILE_ROWS));
    const hrow = b.add(R(wbase), R(b.mul(R(b.umin(R(b.add(R(row_base), R(b.band(R(t), U(TILE_ROWS - 1))))), R(last_row))), R(row_bytes))));
    // this lane's mma column: row 8 wp + l / 4, its quant bytes 32 j ..
    const rb = b.add(R(b.shl(R(wp), 3)), R(g));
    const qa = b.add(R(b.add(R(wbase), R(b.mul(R(b.umin(R(b.add(R(row_base), R(rb))), R(last_row))), R(row_bytes))))), R(b.add(R(b.shl(R(j), 5)), U(16))));

    const Loads = struct { aw: [4]V, ad: V, bs: V, raw: [2]V, hdr: V };
    const LoadCtx = struct { W: u8, AQ: u8, AD: u8, AS: u8, aq: V, ad: V, as_: V, qa: V, hrow: V, on: V };
    const L = struct {
        fn load(bb: *Builder, blk: V, x: LoadCtx) Loads {
            var o: Loads = undefined;
            const aq = bb.add(R(x.aq), R(bb.shl(R(blk), 8)));
            for (0..4) |i| o.aw[i] = bb.ldv(x.AQ, .u32, R(aq), @intCast(16 * i), 4);
            o.ad = bb.ld(x.AD, .f32, R(bb.add(R(x.ad), R(bb.shl(R(blk), 2)))), 0, 5);
            o.bs = bb.ldv(x.AS, .u32, R(bb.add(R(x.as_), R(bb.shl(R(blk), 5)))), 0, 2);
            const boff = bb.mul(R(blk), U(Q4_K_BLOCK));
            const q = bb.add(R(x.qa), R(boff));
            for (0..2) |i| o.raw[i] = bb.ldv(x.W, .u32, R(q), @intCast(16 * i), 4);
            bb.if_(x.on);
            o.hdr = bb.ldv(x.W, .u32, R(bb.add(R(x.hrow), R(boff))), 0, 4);
            bb.endif();
            return o;
        }
    };
    const lx = LoadCtx{ .W = W, .AQ = AQ, .AD = AD, .AS = AS, .aq = aq_tok, .ad = ad_tok, .as_ = as_tok, .qa = qa, .hrow = hrow, .on = hdr_on };

    // The staging's stores: the activations at their chunks, a token's
    // scale, its bsums pairs as f32; the header rows' scales, minimums
    // (f32: exact) and d, dmin.
    const Store = struct {
        fn run(bb: *Builder, o: *const Loads, sa: V, stt: V, sq: V, tt: V, on: V) void {
            // (thread t: sub-blocks 2 (t % 4) and + 1, both halves)
            for (0..4) |i| {
                const blk_in = bb.add(R(bb.shl(R(sq), 1)), U(@intCast(i / 2)));
                const at_ = bb.add(R(sa), R(bb.shl(R(bb.add(R(bb.add(R(bb.shl(R(blk_in), 1)), U(@intCast(i % 2)))), R(bb.shr(R(blk_in), 2)))), 4)));
                bb.sts(R(at_), SH.a, o.aw[i], 4);
            }
            bb.if_(bb.icmp(.u32, .eq, R(sq), U(0)));
            bb.sts(R(bb.shl(R(stt), 2)), SH.ad, o.ad, 1);
            bb.endif();
            const fv = bb.k.vec(.f32, 2);
            for (0..2) |i| {
                const w = bb.as(.i32, at(o.bs, i));
                const pair = bb.iaddS(R(bb.bfeS(R(w), U(0), 16)), R(bb.bfeS(R(w), U(16), 16)));
                bb.set(at(fv, i), .mov, .f32, R(bb.i2f(pair)), NO, NO);
            }
            bb.sts(R(bb.add(R(bb.shl(R(stt), 5)), R(bb.shl(R(sq), 3)))), SH.fp, fv, 2);
            bb.if_(on);
            const h0 = at(o.hdr, 0);
            const h1 = at(o.hdr, 1);
            const h2 = at(o.hdr, 2);
            const h3 = at(o.hdr, 3);
            const dd = bb.k.vec(.f32, 2);
            bb.set(at(dd, 0), .mov, .f32, R(bb.half(h0, false)), NO, NO);
            bb.set(at(dd, 1), .mov, .f32, R(bb.half(h0, true)), NO, NO);
            bb.sts(R(bb.shl(R(tt), 3)), SH.d, dd, 2);
            const sc_lo = bb.band(R(h1), U(0x3f3f3f3f));
            const sc_hi = bb.bor(R(bb.band(R(h3), U(0x0f0f0f0f))), R(bb.shl(R(bb.band(R(bb.shr(R(h1), 6)), U(0x03030303))), 4)));
            const mn_lo = bb.band(R(h2), U(0x3f3f3f3f));
            const mn_hi = bb.bor(R(bb.band(R(bb.shr(R(h3), 4)), U(0x0f0f0f0f))), R(bb.shl(R(bb.band(R(bb.shr(R(h2), 6)), U(0x03030303))), 4)));
            const r32 = bb.shl(R(tt), 5);
            for ([2]V{ sc_lo, sc_hi }, 0..) |wd, wi| {
                const v = bb.k.vec(.u32, 4);
                for (0..4) |jj| bb.set(at(v, jj), .mov, .u32, R(bb.bfeU(R(wd), U(@intCast(8 * jj)), 8)), NO, NO);
                bb.sts(R(r32), SH.sc + @as(u32, @intCast(16 * wi)), v, 4);
            }
            for ([2]V{ mn_lo, mn_hi }, 0..) |wd, wi| {
                const v = bb.k.vec(.f32, 4);
                for (0..4) |jj| bb.set(at(v, jj), .mov, .f32, R(bb.cvt(.i32, .f32, .rne, R(bb.bfeU(R(wd), U(@intCast(8 * jj)), 8)))), NO, NO);
                bb.sts(R(r32), SH.fm + @as(u32, @intCast(16 * wi)), v, 4);
            }
            bb.endif();
        }
    };

    // The lane's mma b fragments for a block: chunk q, slice s: the quant
    // bytes' nibbles (low for q = 0) times its sub-block's scale's lo and hi.
    const Fold = struct {
        fn run(bb: *Builder, raw: [2]V, rbv: V, jv: V, b_lo: *[2][8]V, b_hi: *[2][8]V) void {
            const sw = bb.lds(.u32, R(bb.add(R(bb.shl(R(rbv), 5)), R(bb.shl(R(jv), 3)))), SH.sc, 2);
            for (0..2) |q| {
                const scv = at(sw, q);
                const lo = bb.band(R(scv), U(15));
                const hi = bb.shr(R(scv), 4);
                for (0..8) |sl| {
                    const w = at(raw[sl / 4], sl % 4);
                    const nib = if (q == 0) bb.band(R(w), U(0x0f0f0f0f)) else bb.band(R(bb.shr(R(w), 4)), U(0x0f0f0f0f));
                    bb.set(b_lo[q][sl], .imul, .u32, R(nib), R(lo), NO);
                    bb.set(b_hi[q][sl], .imul, .u32, R(nib), R(hi), NO);
                }
            }
        }
    };

    var b_lo: [2][8]V = undefined;
    var b_hi: [2][8]V = undefined;
    for (0..2) |q| for (0..8) |sl| {
        b_lo[q][sl] = b.reg(.u32);
        b_hi[q][sl] = b.reg(.u32);
    };
    // this thread's outputs: token group tg's token l / 4, rows 2 j, 2 j + 1
    // of the warp's eight, each slice's sum
    var acc: [MAX_TILE_GROUPS][8][2]V = undefined;
    for (0..MAX_TILE_GROUPS) |tg| for (0..8) |sl| for (0..2) |i| {
        acc[tg][sl][i] = b.mov(.f32, F(0));
    };
    // (the accumulator of each lo chain: 1.5 * 2^23, so 16 hi + lo is the
    // integer's f32 bits plus it: smallF32's conversion in one add)
    const magic = b.k.vec(.i32, 2);
    for (0..2) |i| b.set(at(magic, i), .mov, .i32, U(0x4B400000), NO, NO);
    const rd = b.add(R(b.shl(R(wp), 3)), R(b.shl(R(j), 1)));
    // a's reads: token l / 4 of a group, sub-block 2 j + q's chunks
    const a_tok = b.mul(R(g), U(SH.A_TOKEN));
    var a_off: [2][2]V = undefined;
    for (0..2) |q| for (0..2) |h| {
        const blk_in = b.add(R(b.shl(R(j), 1)), U(@intCast(q)));
        a_off[q][h] = b.add(R(a_tok), R(b.shl(R(b.add(R(b.add(R(b.shl(R(blk_in), 1)), U(@intCast(h)))), R(b.shr(R(blk_in), 2)))), 4)));
    };
    // (the loop's shared bases, made once: the backend does not fold an
    // address's shifted sum)
    const rd8 = b.shl(R(rd), 3);
    const rd32 = b.shl(R(rd), 5);
    const g4 = b.shl(R(g), 2);
    const g32 = b.shl(R(g), 5);

    const blk = b.mov(.u32, U(0));
    {
        const x0 = L.load(&b, blk, lx);
        Store.run(&b, &x0, st_a, st_tok, st_q, t, hdr_on);
        b.barrier();
        Fold.run(&b, x0.raw, rb, j, &b_lo, &b_hi);
    }
    b.loop();
    {
        const nxt = b.umin(R(b.add(R(blk), U(1))), R(b.sub(R(blocks), U(1))));
        const x = L.load(&b, nxt, lx);
        // this block: the rows' d, dmin and minimums
        var dd: [2]V = undefined;
        var fmn: [2][2]V = undefined;
        for (0..2) |i| {
            const iu: u32 = @intCast(i);
            dd[i] = b.lds(.f32, R(rd8), SH.d + 8 * iu, 2);
            for (0..2) |h| fmn[i][h] = b.lds(.f32, R(rd32), SH.fm + 32 * iu + @as(u32, @intCast(16 * h)), 4);
        }
        // (the code is issued in the order written: the slices are
        // pipelined, step k making slice k's first products, slice k - 1's
        // second ones and slice k - 3's epilogue, so no result is read right
        // after it is made. A group's loads a group ahead held too many
        // registers for sm_75)
        const GroupLoads = struct { av: [2][2]V, ad: V, fp: [2]V };
        const groupLoads = struct {
            fn f(bb: *Builder, tb: u32, ao: [2][2]V, gv4: V, gv32: V) GroupLoads {
                var o: GroupLoads = undefined;
                for (0..2) |q| for (0..2) |h| {
                    o.av[q][h] = bb.lds(.u32, R(ao[q][h]), SH.a + tb * SH.A_TOKEN, 4);
                };
                o.ad = bb.lds(.f32, R(gv4), SH.ad + 4 * tb, 1);
                for (0..2) |h| o.fp[h] = bb.lds(.f32, R(gv32), SH.fp + 32 * tb + @as(u32, @intCast(16 * h)), 4);
                return o;
            }
        }.f;
        for (0..MAX_TILE_GROUPS) |tg| {
            const cur = groupLoads(&b, @intCast(tg * 8), a_off, g4, g32);
            const av = cur.av;
            const ad = cur.ad;
            const fp = cur.fp;
            var da: [2]V = undefined;
            var dm: [2]V = undefined;
            for (0..2) |i| da[i] = b.fmul(R(at(dd[i], 0)), R(ad));
            for (0..2) |i| dm[i] = b.fmul(R(at(dd[i], 1)), R(ad));
            var lo0: [8]V = undefined;
            var hi0: [8]V = undefined;
            var lo: [8]V = undefined;
            var hi: [8]V = undefined;
            // (the epilogue two slices at a time, every other step from
            // the fourth: its four outputs side by side)
            for (0..8 + 3) |step| {
                if (step < 8) {
                    const sl = step;
                    const a0 = at(av[0][sl / 4], sl % 4);
                    lo0[sl] = b.k.mma(.s8u8, a0, b_lo[0][sl], magic);
                    hi0[sl] = b.k.mma(.s8u8, a0, b_hi[0][sl], null);
                }
                if (step >= 1 and step <= 8) {
                    const sl = step - 1;
                    const a1 = at(av[1][sl / 4], sl % 4);
                    lo[sl] = b.k.mma(.s8u8, a1, b_lo[1][sl], lo0[sl]);
                    hi[sl] = b.k.mma(.s8u8, a1, b_hi[1][sl], hi0[sl]);
                }
                if (step >= 4 and step % 2 == 0) {
                    const s0 = step - 4;
                    // f32(I) exactly (16 hi + lo + 1.5 * 2^23, less it);
                    // f32(M) = min * pair exactly (< 2^24); output o is
                    // slice s0 + o / 2's row o % 2
                    var fmv: [4]V = undefined;
                    var bits: [4]V = undefined;
                    var fi: [4]V = undefined;
                    var px: [4]V = undefined;
                    var y: [4]V = undefined;
                    var cv: [4]V = undefined;
                    for (0..4) |o| {
                        const sl = s0 + o / 2;
                        fmv[o] = b.fmul(R(at(fmn[o % 2][sl / 4], sl % 4)), R(at(fp[sl / 4], sl % 4)));
                    }
                    for (0..4) |o| bits[o] = b.op3(.imad, .i32, R(at(hi[s0 + o / 2], @intCast(o % 2))), I(16), R(at(lo[s0 + o / 2], @intCast(o % 2))));
                    for (0..4) |o| y[o] = b.fmul(R(dm[o % 2]), R(fmv[o]));
                    for (0..4) |o| fi[o] = b.fsub(R(b.as(.f32, bits[o])), F(12582912.0));
                    for (0..4) |o| px[o] = b.fmul(R(da[o % 2]), R(fi[o]));
                    for (0..4) |o| cv[o] = b.fsub(R(px[o]), R(y[o]));
                    for (0..4) |o| b.set(acc[tg][s0 + o / 2][o % 2], .fadd, .f32, R(acc[tg][s0 + o / 2][o % 2]), R(cv[o]), NO);
                }
            }
        }
        b.barrier();
        Store.run(&b, &x, st_a, st_tok, st_q, t, hdr_on);
        b.barrier();
        Fold.run(&b, x.raw, rb, j, &b_lo, &b_hi);
        b.set(blk, .iadd, .u32, R(blk), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(blk), R(blocks)));
    }
    b.endloop();

    // each output's slices in the CPU's order, stored
    const out_stride = b.param(3);
    const out0 = b.param(11);
    for (0..MAX_TILE_GROUPS) |tg| {
        const gt = b.add(R(tok_base), R(b.add(R(g), U(@intCast(tg * 8)))));
        for (0..2) |i| {
            var sum = acc[tg][0][i];
            for (1..8) |sl| sum = b.fadd(R(sum), R(acc[tg][sl][i]));
            const grow = b.add(R(b.add(R(row_base), R(rd))), U(@intCast(i)));
            const ok = b.pand(b.icmp(.u32, .lt, R(grow), R(rows)), b.icmp(.u32, .lt, R(gt), R(ntok)));
            b.if_(ok);
            b.st(OUT, R(b.add(R(b.add(R(out0), R(b.mul(R(gt), R(out_stride))))), R(b.shl(R(grow), 2)))), 0, 5, sum);
            b.endif();
        }
    }
    try k.finish();
    return k;
}

/// Shared memory of a Q6_K tensor-core workgroup: the activations, their
/// scales and their bsums as f32 [token][16]; the rows' quants decoded to
/// bytes in the activations' layout (row stride A_TOKEN, sub-block b's
/// halves at MmaShared.chunk); their scales plus 128 [row][16] (words),
/// as f32 [row][16], and d.
const Mma6Shared = struct {
    const a = 0;
    const ad = a + TILE_TOKENS * MmaShared.A_TOKEN;
    const fb = ad + TILE_TOKENS * 4;
    const w = fb + TILE_TOKENS * 64;
    const su = w + TILE_ROWS * MmaShared.A_TOKEN;
    const fs = su + TILE_ROWS * 64;
    const d = fs + TILE_ROWS * 64;
    const total = d + TILE_ROWS * 4;
};

/// matrixMma for Q6_K. Its scales are signed bytes and its quants 6 bits,
/// so no split keeps a product in a byte as Q4_K's does; instead each scale
/// is taken plus 128 (0..255): a quant times it is at most 16065, 128 hi +
/// lo with hi and lo bytes (16-bit lanes make two of them a multiply), and
/// I = 128 (a . q hi) + (a . q lo) - 128 (a . q): three mma chains, the
/// CPU's integer exactly; then as the CPU, f32(I) (rounded where |I| is
/// past 2^24, as the CPU's conversion is), less 32 times the bsums'
/// offset (exact in f32), times d * ad. Sub-block b of a lane's chunk q is
/// 2 j + q as Q4_K's; the slices are the outer loop (one slice's b
/// fragments at a time), the token groups the inner, pipelined.
pub fn matrixMma6(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    if (!caps.mma or caps.subgroup != 32 or caps.max_group < MMA_THREADS) return error.Unsupported;
    if (Mma6Shared.total > caps.shared_bytes) return error.Unsupported;
    var k = begin(s, "lfm3_q6k_mma", MMA_THREADS);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    const OUT = k.binding();
    k.param_words = TiledParams.WORDS;
    k.shared_bytes = Mma6Shared.total;
    const SH = Mma6Shared;
    const AT = MmaShared.A_TOKEN;

    const t = b.tid(0);
    const ln = b.band(R(t), U(31));
    const wp = b.shr(R(t), 5);
    const j = b.band(R(ln), U(3));
    const g = b.shr(R(ln), 2);
    const row_bytes = b.param(0);
    const blocks = b.param(1);
    const rows = b.param(2);
    const ntok = b.param(12);
    const tok_base = b.mul(R(b.gid(0)), U(TILE_TOKENS));
    const row_base = b.mul(R(b.gid(1)), U(TILE_ROWS));
    const last_tok = b.sub(R(ntok), U(1));
    const last_row = b.sub(R(rows), U(1));
    const wbase = b.param(7);

    // Staging: thread t a quarter of token t / 4's activations and of its
    // bsums; and of row t / 4's quants: half h = (t % 4) / 2, elements
    // 16 ((t % 4) % 2) .. + 15 of each of its four quarters; threads with
    // t % 4 == 0 the row's scales and d.
    const st_tok = b.shr(R(t), 2);
    const st_q = b.band(R(t), U(3));
    const gtok = b.umin(R(b.add(R(tok_base), R(st_tok))), R(last_tok));
    const aq_tok = b.add(R(b.add(R(b.param(8)), R(b.mul(R(gtok), R(b.param(4)))))), R(b.shl(R(st_q), 6)));
    const ad_tok = b.add(R(b.param(9)), R(b.mul(R(gtok), R(b.param(5)))));
    const as_tok = b.add(R(b.add(R(b.param(10)), R(b.mul(R(gtok), R(b.param(6)))))), R(b.shl(R(st_q), 3)));
    const st_a = b.mul(R(st_tok), U(AT));
    const wr = st_tok;
    const wrow = b.add(R(wbase), R(b.mul(R(b.umin(R(b.add(R(row_base), R(wr))), R(last_row))), R(row_bytes))));
    const ph = b.shr(R(st_q), 1);
    const pi = b.band(R(st_q), U(1));
    // (the three runs' byte offsets in a block: ql at 64 h, ql at 64 h +
    // 32, qh at 128 + 32 h, each + 16 of the element half)
    const oa = b.add(R(b.shl(R(ph), 6)), R(b.shl(R(pi), 4)));
    const ohh = b.add(R(b.add(R(b.shl(R(ph), 5)), R(b.shl(R(pi), 4)))), U(128));
    const sc_on = b.icmp(.u32, .eq, R(st_q), U(0));

    const Loads = struct { aw: [4]V, ad: V, bs: V, raw: [3][5]V, sh: V, mul: V, sc: [5]V, dh: V, ssh: V, smul: V };
    const LoadCtx = struct { W: u8, AQ: u8, AD: u8, AS: u8, aq: V, ad: V, as_: V, wrow: V, oa: V, oh: V, on: V };
    // (the activations' loads go out a block ahead; the quants' and scales'
    // after the block's products: ahead too, they held too many registers
    // for sm_75)
    const L = struct {
        fn act(bb: *Builder, blk: V, x: LoadCtx, o: *Loads) void {
            const aq = bb.add(R(x.aq), R(bb.shl(R(blk), 8)));
            for (0..4) |i| o.aw[i] = bb.ldv(x.AQ, .u32, R(aq), @intCast(16 * i), 4);
            o.ad = bb.ld(x.AD, .f32, R(bb.add(R(x.ad), R(bb.shl(R(blk), 2)))), 0, 5);
            o.bs = bb.ldv(x.AS, .u32, R(bb.add(R(x.as_), R(bb.shl(R(blk), 5)))), 0, 2);
        }
        fn weights(bb: *Builder, blk: V, x: LoadCtx, o: *Loads) void {
            const base = bb.add(R(x.wrow), R(bb.mul(R(blk), U(Q6_K_BLOCK))));
            // (a block is 2-byte aligned: each run's words from the aligned
            // words around them, joined at the store)
            const off2 = bb.band(R(base), U(2));
            o.sh = bb.shl(R(off2), 3);
            o.mul = bb.shl(R(off2), 15);
            const al = bb.sub(R(base), R(off2));
            const ra = bb.add(R(al), R(x.oa));
            const rh = bb.add(R(al), R(x.oh));
            for (0..5) |w| {
                o.raw[0][w] = bb.ld(x.W, .u32, R(ra), @intCast(4 * w), 5);
                o.raw[1][w] = bb.ld(x.W, .u32, R(ra), @intCast(32 + 4 * w), 5);
                o.raw[2][w] = bb.ld(x.W, .u32, R(rh), @intCast(4 * w), 5);
            }
            bb.if_(x.on);
            o.ssh = o.sh;
            o.smul = o.mul;
            for (0..4) |q| o.sc[q] = bb.ld(x.W, .u32, R(al), @intCast(192 + 4 * q), 5);
            o.sc[4] = bb.ld(x.W, .u32, R(al), 208, 4);
            o.dh = bb.ld(x.W, .u32, R(base), 208, 4);
            bb.endif();
        }
    };
    const lx = LoadCtx{ .W = W, .AQ = AQ, .AD = AD, .AS = AS, .aq = aq_tok, .ad = ad_tok, .as_ = as_tok, .wrow = wrow, .oa = oa, .oh = ohh, .on = sc_on };

    const StoreCtx = struct { sa: V, stt: V, sq: V, wr: V, ph: V, pi: V, on: V };
    const Store = struct {
        fn run(bb: *Builder, o: *const Loads, x: StoreCtx) void {
            // activations at their chunks (thread t: sub-blocks 2 (t % 4) and + 1)
            for (0..4) |i| {
                const blk_in = bb.add(R(bb.shl(R(x.sq), 1)), U(@intCast(i / 2)));
                const at_ = bb.add(R(x.sa), R(bb.shl(R(bb.add(R(bb.add(R(bb.shl(R(blk_in), 1)), U(@intCast(i % 2)))), R(bb.shr(R(blk_in), 2)))), 4)));
                bb.sts(R(at_), SH.a, o.aw[i], 4);
            }
            bb.if_(bb.icmp(.u32, .eq, R(x.sq), U(0)));
            bb.sts(R(bb.shl(R(x.stt), 2)), SH.ad, o.ad, 1);
            bb.endif();
            // the bsums 4 sq .. + 3 as f32
            const fv = bb.k.vec(.f32, 4);
            for (0..2) |wi| {
                const wv = bb.as(.i32, at(o.bs, wi));
                bb.set(at(fv, 2 * wi), .mov, .f32, R(bb.i2f(bb.bfeS(R(wv), U(0), 16))), NO, NO);
                bb.set(at(fv, 2 * wi + 1), .mov, .f32, R(bb.i2f(bb.bfeS(R(wv), U(16), 16))), NO, NO);
            }
            bb.sts(R(bb.add(R(bb.shl(R(x.stt), 6)), R(bb.shl(R(x.sq), 4)))), SH.fb, fv, 4);
            // the quants: quarter qq of half h is sub-block 4 h + qq; its
            // words 4 pi .. + 3 one chunk (half pi of its slices)
            var lo: [4]V = undefined;
            var nx: [4]V = undefined;
            var hb: [4]V = undefined;
            for (0..4) |kk| {
                lo[kk] = join6(bb, o.raw[0][kk], o.raw[0][kk + 1], o.sh, o.mul);
                nx[kk] = join6(bb, o.raw[1][kk], o.raw[1][kk + 1], o.sh, o.mul);
                hb[kk] = join6(bb, o.raw[2][kk], o.raw[2][kk + 1], o.sh, o.mul);
            }
            const nib = U(0x0f0f0f0f);
            const three = U(0x03030303);
            const wbase_ = bb.mul(R(x.wr), U(AT));
            for (0..4) |qq| {
                const v = bb.k.vec(.u32, 4);
                for (0..4) |kk| {
                    const src = if (qq % 2 == 0) lo[kk] else nx[kk];
                    const low = if (qq < 2) bb.band(R(src), nib) else bb.band(R(bb.shr(R(src), 4)), nib);
                    const high = bb.shl(R(bb.band(R(bb.shr(R(hb[kk]), @intCast(2 * qq))), three)), 4);
                    bb.set(at(v, kk), .@"or", .u32, R(low), R(high), NO);
                }
                const sb_ = bb.add(R(bb.shl(R(x.ph), 2)), U(@intCast(qq)));
                const at_ = bb.add(R(wbase_), R(bb.shl(R(bb.add(R(bb.add(R(bb.shl(R(sb_), 1)), R(x.pi))), R(bb.shr(R(sb_), 2)))), 4)));
                bb.sts(R(at_), SH.w, v, 4);
            }
            // the row's scales (+ 128, and as f32) and d
            bb.if_(x.on);
            var sw: [4]V = undefined;
            for (0..4) |q| sw[q] = bb.as(.i32, join6(bb, o.sc[q], o.sc[q + 1], o.ssh, o.smul));
            const r64 = bb.shl(R(x.wr), 6);
            for (0..4) |q| {
                const vu = bb.k.vec(.u32, 4);
                const vf = bb.k.vec(.f32, 4);
                for (0..4) |jj| {
                    const sc = bb.bfeS(R(sw[q]), U(@intCast(8 * jj)), 8);
                    bb.set(at(vu, jj), .iadd, .u32, R(sc), U(128), NO);
                    bb.set(at(vf, jj), .mov, .f32, R(bb.i2f(sc)), NO, NO);
                }
                bb.sts(R(r64), SH.su + @as(u32, @intCast(16 * q)), vu, 4);
                bb.sts(R(r64), SH.fs + @as(u32, @intCast(16 * q)), vf, 4);
            }
            bb.sts(R(bb.shl(R(x.wr), 2)), SH.d, bb.half(o.dh, false), 1);
            bb.endif();
        }
    };
    const sx = StoreCtx{ .sa = st_a, .stt = st_tok, .sq = st_q, .wr = wr, .ph = ph, .pi = pi, .on = sc_on };

    // this thread's outputs: token group tg's token l / 4, rows 2 j and
    // 2 j + 1 of the warp's eight, each slice's sum
    var acc: [MAX_TILE_GROUPS][8][2]V = undefined;
    for (0..MAX_TILE_GROUPS) |tg| for (0..8) |sl| for (0..2) |i| {
        acc[tg][sl][i] = b.mov(.f32, F(0));
    };
    const rb = b.add(R(b.shl(R(wp), 3)), R(g));
    const rd = b.add(R(b.shl(R(wp), 3)), R(b.shl(R(j), 1)));
    // (sub-block 2 j + q's chunk h, in a token's (or a row's) bytes)
    var c_off: [2][2]V = undefined;
    for (0..2) |q| for (0..2) |h| {
        const blk_in = b.add(R(b.shl(R(j), 1)), U(@intCast(q)));
        c_off[q][h] = b.shl(R(b.add(R(b.add(R(b.shl(R(blk_in), 1)), U(@intCast(h)))), R(b.shr(R(blk_in), 2)))), 4);
    };
    const a_tok = b.mul(R(g), U(AT));
    const w_row = b.mul(R(rb), U(AT));
    // (the loop's shared bases, made once: the backend does not fold an
    // address's shifted sum)
    const rd4 = b.shl(R(rd), 2);
    const rd64 = b.shl(R(rd), 6);
    const g4 = b.shl(R(g), 2);
    const g64 = b.shl(R(g), 6);

    const blk = b.mov(.u32, U(0));
    {
        var x0: Loads = undefined;
        L.act(&b, blk, lx, &x0);
        L.weights(&b, blk, lx, &x0);
        Store.run(&b, &x0, sx);
        b.barrier();
    }
    b.loop();
    {
        const nxt = b.umin(R(b.add(R(blk), U(1))), R(b.sub(R(blocks), U(1))));
        var x: Loads = undefined;
        L.act(&b, nxt, lx, &x);
        // the block's: the b row's scales + 128 for its sub-blocks 2 j and
        // 2 j + 1 (both halves), the d rows' d, each group's d * ad
        const suv = b.lds(.u32, R(b.add(R(b.shl(R(rb), 6)), R(b.shl(R(j), 4)))), SH.su, 4);
        var dv: [2]V = undefined;
        for (0..2) |i| dv[i] = b.lds(.f32, R(rd4), SH.d + @as(u32, @intCast(4 * i)), 1);
        var ds: [MAX_TILE_GROUPS][2]V = undefined;
        for (0..MAX_TILE_GROUPS) |tg| {
            const adv = b.lds(.f32, R(g4), SH.ad + @as(u32, @intCast(tg * 32)), 1);
            for (0..2) |i| ds[tg][i] = b.fmul(R(dv[i]), R(adv));
        }
        // step st = 4 sl + tg: slice sl's b fragments made at its first
        // step; each step its loads and first products, the step before's
        // second products, the epilogue of the step three back
        var bq: [8][2]V = undefined;
        var bl: [8][2]V = undefined;
        var bh: [8][2]V = undefined;
        var fsv: [8][2]V = undefined;
        var av: [32][2]V = undefined;
        var fbv: [32]V = undefined;
        var q0: [32]V = undefined;
        var l0: [32]V = undefined;
        var h0: [32]V = undefined;
        var qd: [32]V = undefined;
        var ld_: [32]V = undefined;
        var hd: [32]V = undefined;
        for (0..32 + 3) |st| {
            if (st < 32) {
                const sl = st / 4;
                const tg = st % 4;
                if (tg == 0) {
                    // slice sl's b fragments: the quant word of each chunk,
                    // its scale + 128 (index 2 (2 j + q) + sl / 4), and the
                    // products' hi and lo bytes
                    for (0..2) |q| {
                        const qw = b.lds(.u32, R(b.add(R(w_row), R(c_off[q][sl / 4]))), SH.w + @as(u32, @intCast(4 * (sl % 4))), 1);
                        const sv = at(suv, @intCast(2 * q + sl / 4));
                        const qe = b.band(R(qw), U(0x00ff00ff));
                        const qo = b.band(R(b.shr(R(qw), 8)), U(0x00ff00ff));
                        const pe = b.mul(R(qe), R(sv));
                        const po = b.mul(R(qo), R(sv));
                        bq[sl][q] = qw;
                        bl[sl][q] = b.bor(R(b.band(R(pe), U(0x007f007f))), R(b.shl(R(b.band(R(po), U(0x007f007f))), 8)));
                        bh[sl][q] = b.bor(R(b.band(R(b.shr(R(pe), 7)), U(0x007f007f))), R(b.shl(R(b.band(R(b.shr(R(po), 7)), U(0x007f007f))), 8)));
                    }
                    // the d rows' scales 2 sl and 2 sl + 1, as f32
                    for (0..2) |i| fsv[sl][i] = b.lds(.f32, R(rd64), SH.fs + @as(u32, @intCast(64 * i + 8 * sl)), 2);
                }
                const tb: u32 = @intCast(tg * 8 * AT);
                for (0..2) |q| av[st][q] = b.lds(.u32, R(b.add(R(a_tok), R(c_off[q][sl / 4]))), SH.a + tb + @as(u32, @intCast(4 * (sl % 4))), 1);
                fbv[st] = b.lds(.f32, R(g64), SH.fb + @as(u32, @intCast(512 * tg + 8 * sl)), 2);
                q0[st] = b.k.mma(.s8u8, av[st][0], bq[sl][0], null);
                l0[st] = b.k.mma(.s8u8, av[st][0], bl[sl][0], null);
                h0[st] = b.k.mma(.s8u8, av[st][0], bh[sl][0], null);
            }
            if (st >= 3) {
                const e = st - 3;
                const sl = e / 4;
                const tg = e % 4;
                const fb0 = at(fbv[e], 0);
                const fb1 = at(fbv[e], 1);
                var iv: [2]V = undefined;
                var fo: [2]V = undefined;
                var z: [2]V = undefined;
                for (0..2) |i| iv[i] = b.op3(.imad, .i32, R(b.op2(.isub, .i32, R(at(hd[e], @intCast(i))), R(at(qd[e], @intCast(i))))), I(128), R(at(ld_[e], @intCast(i))));
                for (0..2) |i| fo[i] = b.fadd(R(b.fmul(R(fb0), R(at(fsv[sl][i], 0)))), R(b.fmul(R(fb1), R(at(fsv[sl][i], 1)))));
                for (0..2) |i| z[i] = b.fsub(R(b.i2f(iv[i])), R(b.fmul(F(32.0), R(fo[i]))));
                for (0..2) |i| b.set(acc[tg][sl][i], .fadd, .f32, R(acc[tg][sl][i]), R(b.fmul(R(ds[tg][i]), R(z[i]))), NO);
            }
            if (st >= 1 and st <= 32) {
                const p = st - 1;
                const sl = p / 4;
                qd[p] = b.k.mma(.s8u8, av[p][1], bq[sl][1], q0[p]);
                ld_[p] = b.k.mma(.s8u8, av[p][1], bl[sl][1], l0[p]);
                hd[p] = b.k.mma(.s8u8, av[p][1], bh[sl][1], h0[p]);
            }
        }
        L.weights(&b, nxt, lx, &x);
        b.barrier();
        Store.run(&b, &x, sx);
        b.barrier();
        b.set(blk, .iadd, .u32, R(blk), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(blk), R(blocks)));
    }
    b.endloop();

    // each output's slices in the CPU's order, stored
    const out_stride = b.param(3);
    const out0 = b.param(11);
    for (0..MAX_TILE_GROUPS) |tg| {
        const gt = b.add(R(tok_base), R(b.add(R(g), U(@intCast(tg * 8)))));
        for (0..2) |i| {
            var sum = acc[tg][0][i];
            for (1..8) |sl| sum = b.fadd(R(sum), R(acc[tg][sl][i]));
            const grow = b.add(R(b.add(R(row_base), R(rd))), U(@intCast(i)));
            const ok = b.pand(b.icmp(.u32, .lt, R(grow), R(rows)), b.icmp(.u32, .lt, R(gt), R(ntok)));
            b.if_(ok);
            b.st(OUT, R(b.add(R(b.add(R(out0), R(b.mul(R(gt), R(out_stride))))), R(b.shl(R(grow), 2)))), 0, 5, sum);
            b.endif();
        }
    }
    try k.finish();
    return k;
}

// ── Q8_K quantization ───────────────────────────────────────────────────────

pub const QuantMode = enum { plain, norm, swiglu };

/// The quantization kernels' bindings: x (plain, norm) or gate (swiglu);
/// weight (norm: RMSNorm's) or up (swiglu), unused by plain; normalized
/// (norm: the normalized rows written out), unused otherwise; the
/// activation arrays.
pub const QuantBinding = enum(u8) { x, weight, normalized, act_q, act_d, act_sums };

/// Parameter words: K (the row's width), K / 256, epsilon's bits (norm);
/// byte offsets of the first row in x, of the weights (norm's) or up
/// (swiglu's), of the first normalized row.
pub fn quantParams(k: u32, epsilon: f32, x: u32, weight: u32, normalized: u32) [6]u32 {
    return .{ k, k / QK_K, @bitCast(epsilon), x, weight, normalized };
}

/// Threads of the row kernels on a device: ROW_THREADS, or the device's
/// largest group when that is smaller.
pub fn rowThreads(caps: Caps) u32 {
    return @min(ROW_THREADS, caps.max_group);
}

/// Workgroups: (1, T) with the norm (a workgroup a row), else (K / 256
/// blocks over the blocks a workgroup quantizes, rounded up; T).
pub fn quantGroups(caps: Caps, mode: QuantMode, k: u32, tokens: u32) [3]u32 {
    if (mode == .norm) return .{ 1, tokens, 1 };
    const blocks = k / QK_K;
    const per = rowThreads(caps) / 32;
    return .{ (blocks + per - 1) / per, tokens, 1 };
}

/// Q8_K of the 256-lane block whose elements 8i .. 8i + 7 thread `i` (of its
/// 32) holds in `x`, as quantized_linear.quantizeQ8K: the first element of
/// largest magnitude sets the scale, -127 / max and its reciprocal divided
/// exactly, rounded to nearest even; a zero block is zeros. `index` is the
/// block's number in the activation arrays; `ok`: store (else only compute).
fn quantQ8K(b: *Builder, x: [8]V, i: V, t: V, index: V, ok: V, AQ: u8, AD: u8, AS: u8) void {
    quantQ8KWith(b, x, i, t, index, ok, false, AQ, AD, AS);
}

/// quantizeQ8K's inverse (-127 / maximum) and d (1 / inverse) from one copy
/// of the division's code: a loop of two (the compact kernels').
fn q8kDivs(b: *Builder, maximum: V) struct { inverse: V, d: V } {
    const num = b.mov(.f32, F(-127.0));
    const den = b.mov(.f32, R(maximum));
    const inverse = b.mov(.f32, F(0));
    const d = b.mov(.f32, F(0));
    const it = b.mov(.u32, U(0));
    b.loop();
    {
        const q = b.fdiv(R(num), R(den));
        b.set(d, .mov, .f32, R(q), NO, NO);
        b.brk(b.icmp(.u32, .ne, R(it), U(0)));
        b.set(inverse, .mov, .f32, R(q), NO, NO);
        b.set(num, .mov, .f32, F(1.0), NO, NO);
        b.set(den, .mov, .f32, R(q), NO, NO);
        b.set(it, .mov, .u32, U(1), NO, NO);
    }
    b.endloop();
    return .{ .inverse = inverse, .d = d };
}

/// quantQ8K; `one_div`: its two divisions from one copy of the code.
fn quantQ8KWith(b: *Builder, x: [8]V, i: V, t: V, index: V, ok: V, one_div: bool, AQ: u8, AD: u8, AS: u8) void {
    var a: [8]V = undefined;
    for (0..8) |j| a[j] = b.as(.u32, b.fabs(R(x[j])));
    var mag = a[0];
    for (1..8) |j| mag = b.umax(R(mag), R(a[j]));
    mag = b.xorReduce(.imax, .u32, mag, 32, t);
    // the first element of that magnitude: key = index << 1 | sign, least wins
    var key = b.mov(.u32, U(0xffffffff));
    const base = b.shl(R(i), 4);
    var j: usize = 8;
    while (j > 0) {
        j -= 1;
        const kj = b.bor(R(b.add(R(base), U(@intCast(2 * j)))), R(b.shr(R(b.as(.u32, x[j])), 31)));
        key = b.sel(.u32, b.icmp(.u32, .eq, R(a[j]), R(mag)), R(kj), R(key));
    }
    key = b.xorReduce(.imin, .u32, key, 32, t);
    const maximum = b.as(.f32, b.bor(R(mag), R(b.shl(R(key), 31))));
    const zero = b.icmp(.u32, .eq, R(mag), U(0));
    var inverse: V = undefined;
    var d: V = undefined;
    if (one_div) {
        const dv = q8kDivs(b, maximum);
        inverse = dv.inverse;
        d = b.sel(.f32, zero, F(0), R(dv.d));
    } else {
        inverse = b.fdiv(F(-127.0), R(maximum));
        d = b.sel(.f32, zero, F(0), R(b.fdiv(F(1.0), R(inverse))));
    }
    var q: [8]V = undefined;
    for (0..8) |e| {
        const n = b.cvt(.f32, .i32, .rz, R(b.frne(R(b.fmul(R(inverse), R(x[e]))))));
        q[e] = b.sel(.i32, zero, I(0), R(b.op2(.imin, .i32, R(n), I(127))));
    }
    // the bytes, two words
    const packed_words = b.k.vec(.u32, 2);
    for (0..2) |w| {
        var acc = b.band(R(b.as(.u32, q[4 * w])), U(0xff));
        for (1..4) |e| acc = b.bor(R(acc), R(b.shl(R(b.band(R(b.as(.u32, q[4 * w + e])), U(0xff))), @intCast(8 * e))));
        b.set(at(packed_words, w), .mov, .u32, R(acc), NO, NO);
    }
    // sums of 16: this thread's eight and its neighbour's
    var s8 = q[0];
    for (1..8) |e| s8 = b.iaddS(R(s8), R(q[e]));
    const s16 = b.iaddS(R(s8), R(b.xorPartner(s8, 1, t)));
    b.if_(ok);
    b.st(AQ, R(b.add(R(b.shl(R(index), 8)), R(b.shl(R(i), 3)))), 0, 6, packed_words);
    const even = b.icmp(.u32, .eq, R(b.band(R(i), U(1))), U(0));
    b.if_(even);
    b.st(AS, R(b.add(R(b.shl(R(index), 5)), R(i))), 0, 4, s16);
    b.endif();
    b.if_(b.icmp(.u32, .eq, R(i), U(0)));
    b.st(AD, R(b.shl(R(index), 2)), 0, 5, d);
    b.endif();
    b.endif();
}

/// Rows of f32 to Q8_K activations (`.plain`), with RMSNorm first and the
/// normalized rows written out (`.norm`, lfm3_executor's NormQuantizeTask),
/// or of silu(gate) * up (`.swiglu`, SwiGluQuantizeTask). ROW_THREADS
/// threads: eight blocks at a time, 32 threads a block, 8 elements a thread.
/// Bindings: QuantBinding. Params: quantParams. Groups: quantGroups. Rows
/// 16-byte aligned (K a multiple of 256).
pub fn quant(s: kir.Storage, caps: Caps, mode: QuantMode) Error!kir.Kernel {
    const threads: u32 = rowThreads(caps);
    if (threads < 32) return error.Unsupported;
    var k = begin(s, switch (mode) {
        .plain => "lfm3_quant",
        .norm => "lfm3_norm_quant",
        .swiglu => "lfm3_swiglu_quant",
    }, threads);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const WB = k.binding();
    const NB = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    k.param_words = 6;
    b.needExchange(if (mode == .norm) threads else 32);
    const per_pass = threads / 32;
    const t = b.tid(0);
    const i = b.band(R(t), U(31));
    const bin = b.shr(R(t), 5);
    const width = b.param(0);
    const blocks = b.param(1);
    const tok = b.gid(1);
    const row_blocks = b.mul(R(tok), R(blocks));
    const row_bytes = b.shl(R(b.mul(R(tok), R(width))), 2);
    const last = b.sub(R(blocks), U(1));
    const lane_bytes = b.shl(R(i), 5);
    const x_base = b.add(R(b.param(3)), R(row_bytes));
    const w_base = b.param(4);

    if (mode != .norm) {
        const bl = b.add(R(b.mul(R(b.gid(0)), U(per_pass))), R(bin));
        const ok = b.icmp(.u32, .lt, R(bl), R(blocks));
        const blc = b.umin(R(bl), R(last));
        const col = b.add(R(b.shl(R(blc), 10)), R(lane_bytes));
        const off = b.add(R(x_base), R(col));
        var x: [8]V = undefined;
        const x0 = b.ldv(X, .f32, R(off), 0, 4);
        const x1 = b.ldv(X, .f32, R(off), 16, 4);
        for (0..4) |e| {
            x[e] = at(x0, e);
            x[4 + e] = at(x1, e);
        }
        if (mode == .swiglu) {
            const uoff = b.add(R(b.add(R(w_base), R(row_bytes))), R(col));
            const up0 = b.ldv(WB, .f32, R(uoff), 0, 4);
            const up1 = b.ldv(WB, .f32, R(uoff), 16, 4);
            // (g / (1 + exp(-g))) * u
            for (0..8) |e| x[e] = b.fmul(R(b.silu(x[e])), R(at(if (e < 4) up0 else up1, e % 4)));
        }
        quantQ8K(&b, x, i, t, b.add(R(row_blocks), R(blc)), ok, AQ, AD, AS);
        try k.finish();
        return k;
    }

    normQuantBody(&b, .{ .X = X, .WB = WB, .NB = NB, .AQ = AQ, .AD = AD, .AS = AS }, threads, .{ .width = width, .blocks = blocks, .epsilon = b.param(2), .x = b.param(3), .weight = w_base, .normalized = b.param(5) });
    try k.finish();
    return k;
}

const NormBind = struct { X: u8, WB: u8, NB: u8, AQ: u8, AD: u8, AS: u8 };
const NormArgs = struct { width: V, blocks: V, epsilon: V, x: V, weight: V, normalized: V };

/// RMSNorm of each token's row (group y) at byte offset `x` of X, then
/// each pass of eight blocks normalized, written to NB (at `normalized`)
/// and quantized: the row's square sum as a double-f32, the CPU's bits.
/// quant's `.norm`, and residualNormQuant's second half.
fn normQuantBody(b: *Builder, m: NormBind, threads: u32, a: NormArgs) void {
    const X = m.X;
    const WB = m.WB;
    const NB = m.NB;
    const AQ = m.AQ;
    const AD = m.AD;
    const AS = m.AS;
    const per_pass = threads / 32;
    const t = b.tid(0);
    const i = b.band(R(t), U(31));
    const bin = b.shr(R(t), 5);
    const width = a.width;
    const blocks = a.blocks;
    const tok = b.gid(1);
    const row_blocks = b.mul(R(tok), R(blocks));
    const row_bytes = b.shl(R(b.mul(R(tok), R(width))), 2);
    const last = b.sub(R(blocks), U(1));
    const lane_bytes = b.shl(R(i), 5);
    const x_base = b.add(R(a.x), R(row_bytes));
    const w_base = a.weight;
    // RMSNorm: the row's square sum (double-f32), then each pass of eight
    // blocks normalized, written out and quantized.
    const passes = b.shr(R(b.add(R(blocks), U(per_pass - 1))), log2(per_pass));
    const sum = b.ddZero();
    const p = b.mov(.u32, U(0));
    b.loop();
    {
        const bl = b.add(R(b.mul(R(p), U(per_pass))), R(bin));
        const ok = b.icmp(.u32, .lt, R(bl), R(blocks));
        const off = b.add(R(x_base), R(b.add(R(b.shl(R(b.umin(R(bl), R(last))), 10)), R(lane_bytes))));
        const x0 = b.ldv(X, .f32, R(off), 0, 4);
        const x1 = b.ldv(X, .f32, R(off), 16, 4);
        for (0..8) |e| {
            const v = b.sel(.f32, ok, R(at(if (e < 4) x0 else x1, e % 4)), F(0));
            b.ddAccumulate(sum, b.square(v));
        }
        b.set(p, .iadd, .u32, R(p), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(p), R(passes)));
    }
    b.endloop();
    const total = b.xorReduceDD(sum, threads, t);
    const inverse = b.normInverse(total, R(b.cvt(.u32, .f32, .rne, R(width))), R(b.as(.f32, a.epsilon)));
    b.set(p, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const bl = b.add(R(b.mul(R(p), U(per_pass))), R(bin));
        const ok = b.icmp(.u32, .lt, R(bl), R(blocks));
        const blc = b.umin(R(bl), R(last));
        const col = b.add(R(b.shl(R(blc), 10)), R(lane_bytes));
        const off = b.add(R(x_base), R(col));
        const noff = b.add(R(b.add(R(a.normalized), R(row_bytes))), R(col));
        const wo = b.add(R(w_base), R(col));
        const x0 = b.ldv(X, .f32, R(off), 0, 4);
        const x1 = b.ldv(X, .f32, R(off), 16, 4);
        const w0 = b.ldv(WB, .f32, R(wo), 0, 4);
        const w1 = b.ldv(WB, .f32, R(wo), 16, 4);
        const y0 = b.k.vec(.f32, 4);
        const y1 = b.k.vec(.f32, 4);
        var y: [8]V = undefined;
        for (0..8) |e| {
            const dst = at(if (e < 4) y0 else y1, e % 4);
            // value * inverse * weight
            const v = b.fmul(R(b.fmul(R(at(if (e < 4) x0 else x1, e % 4)), R(inverse))), R(at(if (e < 4) w0 else w1, e % 4)));
            b.set(dst, .mov, .f32, R(v), NO, NO);
            y[e] = dst;
        }
        b.if_(ok);
        b.st(NB, R(noff), 0, 7, y0);
        b.st(NB, R(noff), 16, 7, y1);
        b.endif();
        quantQ8K(b, y, i, t, b.add(R(row_blocks), R(blc)), ok, AQ, AD, AS);
        b.set(p, .iadd, .u32, R(p), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(p), R(passes)));
    }
    b.endloop();
}

// ── Q8_0 quantization ───────────────────────────────────────────────────────

/// Bindings: x, act_q, act_d. Params: K, K / 32, x's first row (bytes).
/// Groups: (K / 2048 rounded up, T).
pub fn q80Groups(k: u32, tokens: u32) [3]u32 {
    const blocks = k / QK8_0;
    return .{ (blocks + 63) / 64, tokens, 1 };
}

/// Rows of f32 to Q8_0 activations as quantized_linear.quantizeQ80 (GGML's
/// x86 rule): d = amax / 127 rounded to f16, values times 127 / amax
/// rounded to nearest even and held to [-127, 127]; both quotients exact; a
/// zero block stays zero. 256 threads: 64 blocks of 32 a workgroup, four
/// threads a block, eight elements a thread.
pub fn q80Quant(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3_q80_quant", 256);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    k.param_words = 3;
    b.needExchange(4);
    const t = b.tid(0);
    const i = b.band(R(t), U(3));
    const blocks = b.param(1);
    const bl = b.add(R(b.shl(R(b.gid(0)), 6)), R(b.shr(R(t), 2)));
    const ok = b.icmp(.u32, .lt, R(bl), R(blocks));
    const blc = b.umin(R(bl), R(b.sub(R(blocks), U(1))));
    const index = b.add(R(b.mul(R(b.gid(1)), R(blocks))), R(blc));
    const off = b.add(R(b.param(2)), R(b.add(R(b.shl(R(index), 7)), R(b.shl(R(i), 5)))));
    const x0 = b.ldv(X, .f32, R(off), 0, 4);
    const x1 = b.ldv(X, .f32, R(off), 16, 4);
    var x: [8]V = undefined;
    for (0..4) |e| {
        x[e] = at(x0, e);
        x[4 + e] = at(x1, e);
    }
    var mag = b.fabs(R(x[0]));
    for (1..8) |e| mag = b.fmax(R(mag), R(b.fabs(R(x[e]))));
    mag = b.xorReduce(.fmax, .f32, mag, 4, t);
    const nonzero = b.fcmp(.ne, R(mag), F(0));
    const d = b.f16r(b.fdiv(R(mag), F(127.0)));
    const inverse = b.sel(.f32, nonzero, R(b.fdiv(F(127.0), R(mag))), F(0));
    const words = b.k.vec(.u32, 2);
    for (0..2) |w| {
        var acc: V = undefined;
        for (0..4) |e| {
            const n = b.cvt(.f32, .i32, .rz, R(b.frne(R(b.fmul(R(x[4 * w + e]), R(inverse))))));
            const c = b.op2(.imax, .i32, R(b.op2(.imin, .i32, R(n), I(127))), I(-127));
            const byte = b.band(R(b.as(.u32, c)), U(0xff));
            acc = if (e == 0) byte else b.bor(R(acc), R(b.shl(R(byte), @intCast(8 * e))));
        }
        b.set(at(words, w), .mov, .u32, R(acc), NO, NO);
    }
    b.if_(ok);
    b.st(AQ, R(b.add(R(b.shl(R(index), 5)), R(b.shl(R(i), 3)))), 0, 6, words);
    b.if_(b.icmp(.u32, .eq, R(i), U(0)));
    b.st(AD, R(b.shl(R(index), 2)), 0, 5, d);
    b.endif();
    b.endif();
    try k.finish();
    return k;
}

// ── Residual ────────────────────────────────────────────────────────────────

/// Bindings: hidden (f32 [T][K], updated), block (f32 [T][K]), weight (the
/// post-norm's, f32 [K]; unused without it). Params: K, epsilon's bits,
/// the weights' byte offset. Groups (1, T).
pub const ResidualBinding = enum(u8) { hidden, block, weight };

/// hidden[t] += rmsnorm(block[t]) * weight (`postnorm`: LFM3's sandwich
/// norms) or += block[t], as lfm3_executor's ResidualTask. K a multiple of
/// ROW_THREADS.
pub fn residual(s: kir.Storage, caps: Caps, postnorm: bool) Error!kir.Kernel {
    const threads: u32 = rowThreads(caps);
    var k = begin(s, if (postnorm) "lfm3_residual_norm" else "lfm3_residual", threads);
    var b = Builder.init(&k, caps);
    const HID = k.binding();
    const BLK = k.binding();
    const WB = k.binding();
    k.param_words = 3;
    if (postnorm) b.needExchange(threads);
    residualBody(&b, .{ .HID = HID, .BLK = BLK, .WB = WB }, threads, postnorm, .{ .width = b.param(0), .epsilon = b.param(1), .weight = b.param(2) });
    try k.finish();
    return k;
}

/// residual, then norm+quant over the same rows, in one kernel: lfm3_any's
/// residual and the norm after it (the FFN's, the next layer's, the
/// output's) without a dispatch, a barrier of the device's and a trip of
/// the hidden rows through memory between them. hidden += post(block), a
/// barrier (the group's global memory ordered), then norm+quant of the new
/// hidden rows: both kernels' code, the same bits. Bindings: hidden, block,
/// weights, normalized, AQ, AD, AS. Params: ResidualNormParams. Groups
/// (1, tokens, 1).
pub fn residualNormQuant(s: kir.Storage, caps: Caps, postnorm: bool) Error!kir.Kernel {
    const threads: u32 = rowThreads(caps);
    if (threads < 32) return error.Unsupported;
    var k = begin(s, if (postnorm) "lfm3_residual_norm_quant_post" else "lfm3_residual_norm_quant", threads);
    var b = Builder.init(&k, caps);
    const HID = k.binding();
    const BLK = k.binding();
    const W = k.binding();
    const NB = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    k.param_words = ResidualNormParams.WORDS;
    b.needExchange(threads);
    residualBody(&b, .{ .HID = HID, .BLK = BLK, .WB = W }, threads, postnorm, .{ .width = b.param(0), .epsilon = b.param(2), .weight = b.param(6) });
    b.barrier();
    normQuantBody(&b, .{ .X = HID, .WB = W, .NB = NB, .AQ = AQ, .AD = AD, .AS = AS }, threads, .{ .width = b.param(0), .blocks = b.param(1), .epsilon = b.param(2), .x = b.param(3), .weight = b.param(4), .normalized = b.param(5) });
    try k.finish();
    return k;
}

/// residualNormQuant's words: quantParams' six (the width, its blocks, the
/// epsilon, the rows' offset, the norm's weights, the normalized rows'
/// offset), then the residual's post-norm weights.
pub const ResidualNormParams = struct {
    pub const WORDS = 7;
    pub fn words(width: u32, epsilon: f32, x: u32, norm_weight: u32, normalized: u32, post_weight: u32) [WORDS]u32 {
        const q = quantParams(width, epsilon, x, norm_weight, normalized);
        return .{ q[0], q[1], q[2], q[3], q[4], q[5], post_weight };
    }
};

const ResidualBind = struct { HID: u8, BLK: u8, WB: u8 };
const ResidualArgs = struct { width: V, epsilon: V, weight: V };

/// hidden += block for each token's row (group y), the block RMSNormed
/// and weighted first with `postnorm` (sandwich norms): residual's body.
fn residualBody(b: *Builder, m: ResidualBind, threads: u32, postnorm: bool, a: ResidualArgs) void {
    const HID = m.HID;
    const BLK = m.BLK;
    const WB = m.WB;
    const t = b.tid(0);
    const width = a.width;
    const row = b.shl(R(b.mul(R(b.gid(1)), R(width))), 2);
    const chunks = b.shr(R(width), log2(threads));
    const t4 = b.shl(R(t), 2);
    var inverse: V = undefined;
    const c = b.mov(.u32, U(0));
    if (postnorm) {
        const sum = b.ddZero();
        b.loop();
        const off = b.add(R(row), R(b.add(R(b.shl(R(c), log2(threads) + 2)), R(t4))));
        b.ddAccumulate(sum, b.square(b.ld(BLK, .f32, R(off), 0, 5)));
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(chunks)));
        b.endloop();
        inverse = b.normInverse(b.xorReduceDD(sum, threads, t), R(b.cvt(.u32, .f32, .rne, R(width))), R(b.as(.f32, a.epsilon)));
        b.set(c, .mov, .u32, U(0), NO, NO);
    }
    b.loop();
    const col = b.add(R(b.shl(R(c), log2(threads) + 2)), R(t4));
    const off = b.add(R(row), R(col));
    var x = b.ld(BLK, .f32, R(off), 0, 5);
    if (postnorm) x = b.fmul(R(b.fmul(R(x), R(inverse))), R(b.ld(WB, .f32, R(b.add(R(a.weight), R(col))), 0, 5)));
    b.st(HID, R(off), 0, 5, b.fadd(R(b.ld(HID, .f32, R(off), 0, 5)), R(x)));
    b.set(c, .iadd, .u32, R(c), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(c), R(chunks)));
    b.endloop();
}

// ── Compact row kernels (little code a launch) ──────────────────────────────
//
// On the RTX 2080 Ti (galaxy-turing, a decode step profiled) a launch's time
// past its ~5 us floor grew with its code, about 12 ns an instruction
// whatever the kernel did (swiglu+quant 2958 instructions: 37 us; quant 462:
// 7 us; the matrices, a short loop each, near the memory's speed): a
// launch's workgroups fetch their code anew, the step's other kernels having
// taken the SM's instruction cache since. A one-token row kernel is mostly
// that fetch. These make the same values as quant, residualNormQuant and
// the quant after conv and attention, with little code a launch: one
// element a thread where those unrolled eight (silu once, not eight times),
// one copy of the reduction and the inverse for both of a residual's norms
// (a loop of two), and the quantization inside the kernel before it (one
// launch, not two).

/// Shared bytes quantQ8K1 takes: a word a warp, for the maximum and the key.
const Q1_SHARED = 64;

/// Q8_K of a workgroup of QK_K threads, element i of the block in thread i
/// (`x`), as quantQ8K (quantizeQ8K's bits): the first element of largest
/// magnitude sets the scale, -127 / max and its reciprocal divided exactly,
/// rounded to nearest even; a zero block is zeros. The maximum and the key
/// are each warp's (shuffles), then the eight warps' from shared memory
/// (`sm`: Q1_SHARED bytes). `index`: the block's number in the activation
/// arrays. `lead`: a barrier first (when called again in a loop, so no
/// thread still reads the last call's words).
fn quantQ8K1(b: *Builder, x: V, i: V, index: V, sm: u32, lead: bool, AQ: u8, AD: u8, AS: u8) void {
    const lane = b.band(R(i), U(31));
    const w4 = b.shl(R(b.shr(R(i), 5)), 2);
    const zero = b.mov(.u32, U(0));
    const first = b.icmp(.u32, .eq, R(lane), U(0));
    const a = b.as(.u32, b.fabs(R(x)));
    // the largest magnitude: the warp's, then the block's
    var mag = b.xorReduce(.imax, .u32, a, 32, i);
    if (lead) b.barrier();
    b.if_(first);
    b.sts(R(w4), sm, mag, 1);
    b.endif();
    b.barrier();
    {
        const m0 = b.lds(.u32, R(zero), sm, 4);
        const m1 = b.lds(.u32, R(zero), sm + 16, 4);
        const p0 = b.umax(R(b.umax(R(at(m0, 0)), R(at(m0, 1)))), R(b.umax(R(at(m0, 2)), R(at(m0, 3)))));
        const p1 = b.umax(R(b.umax(R(at(m1, 0)), R(at(m1, 1)))), R(b.umax(R(at(m1, 2)), R(at(m1, 3)))));
        mag = b.umax(R(p0), R(p1));
    }
    // the first element of that magnitude: key = index << 1 | sign, least wins
    const kj = b.bor(R(b.shl(R(i), 1)), R(b.shr(R(b.as(.u32, x)), 31)));
    var key = b.sel(.u32, b.icmp(.u32, .eq, R(a), R(mag)), R(kj), U(0xffffffff));
    key = b.xorReduce(.imin, .u32, key, 32, i);
    b.if_(first);
    b.sts(R(w4), sm + 32, key, 1);
    b.endif();
    b.barrier();
    {
        const k0 = b.lds(.u32, R(zero), sm + 32, 4);
        const k1 = b.lds(.u32, R(zero), sm + 48, 4);
        const p0 = b.umin(R(b.umin(R(at(k0, 0)), R(at(k0, 1)))), R(b.umin(R(at(k0, 2)), R(at(k0, 3)))));
        const p1 = b.umin(R(b.umin(R(at(k1, 0)), R(at(k1, 1)))), R(b.umin(R(at(k1, 2)), R(at(k1, 3)))));
        key = b.umin(R(p0), R(p1));
    }
    const maximum = b.as(.f32, b.bor(R(mag), R(b.shl(R(key), 31))));
    const zero_block = b.icmp(.u32, .eq, R(mag), U(0));
    const dv = q8kDivs(b, maximum);
    const inverse = dv.inverse;
    const d = b.sel(.f32, zero_block, F(0), R(dv.d));
    const n = b.cvt(.f32, .i32, .rz, R(b.frne(R(b.fmul(R(inverse), R(x))))));
    const q = b.sel(.i32, zero_block, I(0), R(b.op2(.imin, .i32, R(n), I(127))));
    // the bytes: a word of four elements, from the lanes of 4k .. 4k + 3
    const byte = b.band(R(b.as(.u32, q)), U(0xff));
    var word = byte;
    for (1..4) |e| word = b.bor(R(word), R(b.shl(R(b.shfl(.down, byte, U(@intCast(e)))), @intCast(8 * e))));
    // sums of 16 (exact in integers, any order)
    var s16 = q;
    var m: u32 = 1;
    while (m < 16) : (m *= 2) s16 = b.iaddS(R(s16), R(b.shfl(.xor, s16, U(m))));
    b.if_(b.icmp(.u32, .eq, R(b.band(R(i), U(3))), U(0)));
    b.st(AQ, R(b.add(R(b.shl(R(index), 8)), R(i))), 0, 5, word);
    b.endif();
    b.if_(b.icmp(.u32, .eq, R(b.band(R(i), U(15))), U(0)));
    b.st(AS, R(b.add(R(b.shl(R(index), 5)), R(b.shr(R(i), 3)))), 0, 4, s16);
    b.endif();
    b.if_(b.icmp(.u32, .eq, R(i), U(0)));
    b.st(AD, R(b.shl(R(index), 2)), 0, 5, d);
    b.endif();
}

/// Workgroups of quant1: a block a workgroup, by token.
pub fn quant1Groups(k: u32, tokens: u32) [3]u32 {
    return .{ k / QK_K, tokens, 1 };
}

/// quant's `.plain` and `.swiglu` with one element a thread: a workgroup a
/// Q8_K block (QK_K threads), each element's silu and product as quant
/// makes them, then quantQ8K1. The same bits as quant. Bindings:
/// QuantBinding (normalized unused). Params: quantParams. Groups:
/// quant1Groups. K a multiple of 256.
pub fn quant1(s: kir.Storage, caps: Caps, mode: QuantMode) Error!kir.Kernel {
    if (mode == .norm or caps.subgroup < 32 or caps.max_group < QK_K) return error.Unsupported;
    var k = begin(s, if (mode == .swiglu) "lfm3_swiglu_quant1" else "lfm3_quant1", QK_K);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const WB = k.binding();
    _ = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    k.param_words = 6;
    k.shared_bytes = Q1_SHARED;
    const i = b.tid(0);
    const index = b.add(R(b.mul(R(b.gid(1)), R(b.param(1)))), R(b.gid(0)));
    const off = b.shl(R(b.add(R(b.shl(R(index), 8)), R(i))), 2);
    var x = b.ld(X, .f32, R(b.add(R(b.param(3)), R(off))), 0, 5);
    if (mode == .swiglu) {
        const u = b.ld(WB, .f32, R(b.add(R(b.param(4)), R(off))), 0, 5);
        // (g / (1 + exp(-g))) * u
        x = b.fmul(R(b.silu(x)), R(u));
    }
    quantQ8K1(&b, x, i, index, 0, false, AQ, AD, AS);
    try k.finish();
    return k;
}

/// A token's row of `width` (8 a thread) whose square sum is reduced: each
/// thread's in turn, then the butterfly's pairs (residualBody's and
/// normQuantBody's xorReduceDD): within a warp by shuffles, across warps
/// from shared memory (`sm` + `base`: 8 bytes a warp), the same pairs, so
/// the same bits with one barrier.
fn reduceRowDD(b: *Builder, sum: DD, i: V, warps: u32, sm: u32, base: V) DD {
    var acc = sum;
    var m: u32 = 1;
    while (m < 32) : (m *= 2) acc = b.ddAdd(acc, .{ .hi = b.shfl(.xor, acc.hi, U(m)), .lo = b.shfl(.xor, acc.lo, U(m)) });
    if (warps == 1) return acc;
    const w8 = b.add(R(base), R(b.shl(R(b.shr(R(i), 5)), 3)));
    b.if_(b.icmp(.u32, .eq, R(b.band(R(i), U(31))), U(0)));
    b.sts(R(w8), sm, acc.hi, 1);
    b.sts(R(w8), sm + 4, acc.lo, 1);
    b.endif();
    b.barrier();
    var vals: [32]DD = undefined;
    var w: u32 = 0;
    while (w < warps) : (w += 2) {
        const v = b.lds(.f32, R(base), sm + 8 * w, 4);
        vals[w] = .{ .hi = at(v, 0), .lo = at(v, 1) };
        vals[w + 1] = .{ .hi = at(v, 2), .lo = at(v, 3) };
    }
    var n = warps;
    while (n > 1) : (n /= 2) {
        for (0..n / 2) |j| vals[j] = b.ddAdd(vals[2 * j], vals[2 * j + 1]);
    }
    return vals[0];
}

/// The threads of the compact norm kernels for a row of `width`, or null
/// when they do not take it (width / 8 a power of two from 32 to 1024).
pub fn normThreads(caps: Caps, width: u32) ?u32 {
    if (width % 8 != 0 or caps.subgroup < 32) return null;
    const t = width / 8;
    if (t < 32 or t > @min(1024, caps.max_group) or !std.math.isPowerOfTwo(t)) return null;
    return t;
}

/// residualNormQuant (hidden += post(block), then norm+quant of the new
/// rows) for rows of exactly `width`, compact: a workgroup a token, eight
/// elements a thread (normQuantBody's: block t / 32's lanes 8 (t % 32) ..
/// + 7); the residual's square sum over residualBody's elements (t + 256 c)
/// in its order; both norms' reduction and inverse one copy of code (a loop
/// of two); everything each thread reads loaded at once. The two kernels'
/// bits. Bindings, params and groups: residualNormQuant's.
pub fn residualNormQuant2(s: kir.Storage, caps: Caps, width: u32, postnorm: bool) Error!kir.Kernel {
    const threads = normThreads(caps, width) orelse return error.Unsupported;
    var k = begin(s, if (postnorm) "lfm3_residual_norm_quant_post2" else "lfm3_residual_norm_quant2", threads);
    var b = Builder.init(&k, caps);
    const HID = k.binding();
    const BLK = k.binding();
    const W = k.binding();
    const NB = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    k.param_words = ResidualNormParams.WORDS;
    const warps = threads / 32;
    // two areas of the warps' sums (the loop's two reductions)
    k.shared_bytes = 2 * warps * 8;
    const t = b.tid(0);
    const i = b.band(R(t), U(31));
    const bin = b.shr(R(t), 5);
    const tok = b.gid(1);
    const row = b.mul(R(tok), U(width * 4));
    const col = b.add(R(b.shl(R(bin), 10)), R(b.shl(R(i), 5)));
    const off = b.add(R(row), R(col));
    const eps = R(b.as(.f32, b.param(2)));
    // everything this thread reads, at once
    const hid = [2]V{ b.ldv(HID, .f32, R(off), 0, 4), b.ldv(HID, .f32, R(off), 16, 4) };
    const blk = [2]V{ b.ldv(BLK, .f32, R(off), 0, 4), b.ldv(BLK, .f32, R(off), 16, 4) };
    const wo = b.add(R(b.param(4)), R(col));
    const wn = [2]V{ b.ldv(W, .f32, R(wo), 0, 4), b.ldv(W, .f32, R(wo), 16, 4) };
    // the new rows (vectors, for the stores)
    const h = [2]V{ b.k.vec(.f32, 4), b.k.vec(.f32, 4) };
    var inverse: V = undefined;
    if (postnorm) {
        const po = b.add(R(b.param(6)), R(col));
        const wp = [2]V{ b.ldv(W, .f32, R(po), 0, 4), b.ldv(W, .f32, R(po), 16, 4) };
        // residualBody's elements t + threads c, its square sum in its order
        var strided: [8]V = undefined;
        const so = b.add(R(row), R(b.shl(R(t), 2)));
        for (0..8) |c| strided[c] = b.ld(BLK, .f32, R(so), @intCast(c * threads * 4), 5);
        const sum = b.ddZero();
        for (0..8) |c| b.ddAccumulate(sum, b.square(strided[c]));
        for (0..2) |v| for (0..4) |e| b.set(at(h[v], e), .mov, .f32, F(0), NO, NO);
        inverse = b.mov(.f32, F(0));
        const it = b.mov(.u32, U(0));
        // two turns: the residual's norm (then the new rows), the norm's
        b.loop();
        {
            const total = reduceRowDD(&b, sum, t, warps, 0, b.mul(R(it), U(warps * 8)));
            const inv = b.normInversePow2(total, width, eps);
            b.set(inverse, .mov, .f32, R(inv), NO, NO);
            b.brk(b.icmp(.u32, .ne, R(it), U(0)));
            // hidden += block * inverse * weight
            for (0..2) |v| for (0..4) |e| {
                const x = b.fmul(R(b.fmul(R(at(blk[v], e)), R(inv))), R(at(wp[v], e)));
                b.set(at(h[v], e), .fadd, .f32, R(at(hid[v], e)), R(x), NO);
            };
            b.st(HID, R(off), 0, 7, h[0]);
            b.st(HID, R(off), 16, 7, h[1]);
            const s2 = b.ddZero();
            for (0..2) |v| for (0..4) |e| b.ddAccumulate(s2, b.square(at(h[v], e)));
            b.set(sum.hi, .mov, .f32, R(s2.hi), NO, NO);
            b.set(sum.lo, .mov, .f32, R(s2.lo), NO, NO);
            b.set(it, .mov, .u32, U(1), NO, NO);
        }
        b.endloop();
    } else {
        for (0..2) |v| for (0..4) |e| b.set(at(h[v], e), .fadd, .f32, R(at(hid[v], e)), R(at(blk[v], e)), NO);
        b.st(HID, R(off), 0, 7, h[0]);
        b.st(HID, R(off), 16, 7, h[1]);
        const sum = b.ddZero();
        for (0..2) |v| for (0..4) |e| b.ddAccumulate(sum, b.square(at(h[v], e)));
        inverse = b.normInversePow2(reduceRowDD(&b, sum, t, warps, 0, b.mov(.u32, U(0))), width, eps);
    }
    normOut(&b, h, inverse, wn, b.add(R(b.param(5)), R(off)), b.add(R(b.mul(R(tok), U(width / QK_K))), R(bin)), i, t, NB, AQ, AD, AS);
    try k.finish();
    return k;
}

/// quant's `.norm` (RMSNorm, the normalized rows out, then Q8_K) for rows
/// of exactly `width`, compact: residualNormQuant2's second half alone. The
/// same bits. Bindings, params and groups: quant's (.norm).
pub fn normQuant2(s: kir.Storage, caps: Caps, width: u32) Error!kir.Kernel {
    const threads = normThreads(caps, width) orelse return error.Unsupported;
    var k = begin(s, "lfm3_norm_quant2", threads);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const WB = k.binding();
    const NB = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    k.param_words = 6;
    const warps = threads / 32;
    k.shared_bytes = warps * 8;
    const t = b.tid(0);
    const i = b.band(R(t), U(31));
    const bin = b.shr(R(t), 5);
    const tok = b.gid(1);
    const row = b.mul(R(tok), U(width * 4));
    const col = b.add(R(b.shl(R(bin), 10)), R(b.shl(R(i), 5)));
    const xo = b.add(R(b.add(R(b.param(3)), R(row))), R(col));
    const x = [2]V{ b.ldv(X, .f32, R(xo), 0, 4), b.ldv(X, .f32, R(xo), 16, 4) };
    const wo = b.add(R(b.param(4)), R(col));
    const wn = [2]V{ b.ldv(WB, .f32, R(wo), 0, 4), b.ldv(WB, .f32, R(wo), 16, 4) };
    const sum = b.ddZero();
    for (0..2) |v| for (0..4) |e| b.ddAccumulate(sum, b.square(at(x[v], e)));
    const inverse = b.normInversePow2(reduceRowDD(&b, sum, t, warps, 0, b.mov(.u32, U(0))), width, R(b.as(.f32, b.param(2))));
    normOut(&b, x, inverse, wn, b.add(R(b.add(R(b.param(5)), R(row))), R(col)), b.add(R(b.mul(R(tok), U(width / QK_K))), R(bin)), i, t, NB, AQ, AD, AS);
    try k.finish();
    return k;
}

/// The normalized elements (x * inverse * weight, normQuantBody's), stored
/// at `noff` and quantized (quantQ8K: block `index`).
fn normOut(b: *Builder, x: [2]V, inverse: V, wn: [2]V, noff: V, index: V, i: V, t: V, NB: u8, AQ: u8, AD: u8, AS: u8) void {
    const y = [2]V{ b.k.vec(.f32, 4), b.k.vec(.f32, 4) };
    var ys: [8]V = undefined;
    for (0..2) |v| for (0..4) |e| {
        b.set(at(y[v], e), .fmul, .f32, R(b.fmul(R(at(x[v], e)), R(inverse))), R(at(wn[v], e)), NO);
        ys[v * 4 + e] = at(y[v], e);
    };
    b.st(NB, R(noff), 0, 7, y[0]);
    b.st(NB, R(noff), 16, 7, y[1]);
    const yes = b.icmp(.u32, .eq, R(i), R(i));
    quantQ8KWith(b, ys, i, t, index, yes, true, AQ, AD, AS);
}

// ── Short convolution ───────────────────────────────────────────────────────

pub const MIN_TAPS = 2;
pub const MAX_TAPS = 8;

/// Bindings: mixed (f32 [T][B | C | X]), taps (f32 [hidden][taps]), state
/// (f32 [taps - 1][hidden], the oldest row first; updated), out (f32
/// [T][hidden]). Params: hidden, T, the taps' and the state's byte offsets.
/// Groups (hidden / 64 rounded up).
pub const ConvBinding = enum(u8) { mixed, taps, state, out };

pub fn convGroups(hidden: u32) [3]u32 {
    return .{ (hidden + 63) / 64, 1, 1 };
}

/// LFM3's gated short convolution, as lfm3_executor.shortConvChannels: a
/// thread a channel, the tokens in order; the window is the state's rows
/// then B * X, summed oldest tap first from 0; out = C * sum; the last
/// `taps - 1` inputs left in the state. Separate multiplies and adds: the
/// CPU's floats.
pub fn conv(s: kir.Storage, caps: Caps, taps: u32) Error!kir.Kernel {
    if (taps < MIN_TAPS or taps > MAX_TAPS) return error.Unsupported;
    var k = begin(s, "lfm3_conv", 64);
    var b = Builder.init(&k, caps);
    const MIX = k.binding();
    const TAP = k.binding();
    const STATE = k.binding();
    const OUT = k.binding();
    k.param_words = 4;
    const hist = taps - 1;
    const hidden = b.param(0);
    const tokens = b.param(1);
    const ch = b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)));
    const ok = b.icmp(.u32, .lt, R(ch), R(hidden));
    const chc = b.umin(R(ch), R(b.sub(R(hidden), U(1))));
    const c4 = b.shl(R(chc), 2);
    const h4 = b.shl(R(hidden), 2);
    const sc4 = b.add(R(b.param(3)), R(c4));
    var w: [MAX_TAPS]V = undefined;
    const toff = b.add(R(b.param(2)), R(b.mul(R(chc), U(taps * 4))));
    for (0..taps) |j| w[j] = b.ld(TAP, .f32, R(toff), @intCast(4 * j), 5);
    var win: [MAX_TAPS]V = undefined;
    for (0..hist) |r| win[r] = b.mov(.f32, R(b.ld(STATE, .f32, R(b.add(R(b.mul(R(h4), U(@intCast(r)))), R(sc4))), 0, 5)));
    win[hist] = b.mov(.f32, F(0));
    const tok = b.mov(.u32, U(0));
    const moff = b.mov(.u32, R(c4));
    const ooff = b.mov(.u32, R(c4));
    const m3 = b.mul(R(h4), U(3));
    b.loop();
    {
        const bv = b.ld(MIX, .f32, R(moff), 0, 5);
        const cv = b.ld(MIX, .f32, R(b.add(R(moff), R(h4))), 0, 5);
        const xv = b.ld(MIX, .f32, R(b.add(R(moff), R(b.shl(R(h4), 1)))), 0, 5);
        b.set(win[hist], .fmul, .f32, R(bv), R(xv), NO);
        var sum = b.mov(.f32, F(0));
        for (0..taps) |j| sum = b.fadd(R(sum), R(b.fmul(R(win[j]), R(w[j]))));
        b.if_(ok);
        b.st(OUT, R(ooff), 0, 5, b.fmul(R(cv), R(sum)));
        b.endif();
        for (0..hist) |j| b.set(win[j], .mov, .f32, R(win[j + 1]), NO, NO);
        b.set(moff, .iadd, .u32, R(moff), R(m3), NO);
        b.set(ooff, .iadd, .u32, R(ooff), R(h4), NO);
        b.set(tok, .iadd, .u32, R(tok), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(tok), R(tokens)));
    }
    b.endloop();
    b.if_(ok);
    for (0..hist) |r| b.st(STATE, R(b.add(R(b.mul(R(h4), U(@intCast(r)))), R(sc4))), 0, 5, win[r]);
    b.endif();
    try k.finish();
    return k;
}

/// Workgroups of convQuant: a Q8_K block of channels each.
pub fn convQuantGroups(hidden: u32) [3]u32 {
    return .{ hidden / QK_K, 1, 1 };
}

/// conv, then each token's row of its outputs quantized (Q8_K) as quant
/// does it after conv: a workgroup QK_K channels (one block), a thread a
/// channel; each token's outputs (conv's per channel, also stored to `out`)
/// quantized by quantQ8K1. One launch for conv and the quant after it, the
/// same bits. Bindings: conv's four, then act_q, act_d, act_sums. Params:
/// conv's. Groups: convQuantGroups (hidden a multiple of 256).
pub fn convQuant(s: kir.Storage, caps: Caps, taps: u32) Error!kir.Kernel {
    if (taps < MIN_TAPS or taps > MAX_TAPS or caps.subgroup < 32 or caps.max_group < QK_K) return error.Unsupported;
    var k = begin(s, "lfm3_conv_quant", QK_K);
    var b = Builder.init(&k, caps);
    const MIX = k.binding();
    const TAP = k.binding();
    const STATE = k.binding();
    const OUT = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    k.param_words = 4;
    k.shared_bytes = Q1_SHARED;
    const hist = taps - 1;
    const hidden = b.param(0);
    const tokens = b.param(1);
    const i = b.tid(0);
    const bl = b.gid(0);
    const blocks = b.shr(R(hidden), log2(QK_K));
    const ch = b.add(R(b.shl(R(bl), log2(QK_K))), R(i));
    const c4 = b.shl(R(ch), 2);
    const h4 = b.shl(R(hidden), 2);
    const sc4 = b.add(R(b.param(3)), R(c4));
    var w: [MAX_TAPS]V = undefined;
    const toff = b.add(R(b.param(2)), R(b.mul(R(ch), U(taps * 4))));
    for (0..taps) |j| w[j] = b.ld(TAP, .f32, R(toff), @intCast(4 * j), 5);
    var win: [MAX_TAPS]V = undefined;
    for (0..hist) |r| win[r] = b.mov(.f32, R(b.ld(STATE, .f32, R(b.add(R(b.mul(R(h4), U(@intCast(r)))), R(sc4))), 0, 5)));
    win[hist] = b.mov(.f32, F(0));
    const tok = b.mov(.u32, U(0));
    const moff = b.mov(.u32, R(c4));
    const ooff = b.mov(.u32, R(c4));
    const index = b.mov(.u32, R(bl));
    const m3 = b.mul(R(h4), U(3));
    b.loop();
    {
        const bv = b.ld(MIX, .f32, R(moff), 0, 5);
        const cv = b.ld(MIX, .f32, R(b.add(R(moff), R(h4))), 0, 5);
        const xv = b.ld(MIX, .f32, R(b.add(R(moff), R(b.shl(R(h4), 1)))), 0, 5);
        b.set(win[hist], .fmul, .f32, R(bv), R(xv), NO);
        var sum = b.mov(.f32, F(0));
        for (0..taps) |j| sum = b.fadd(R(sum), R(b.fmul(R(win[j]), R(w[j]))));
        const y = b.fmul(R(cv), R(sum));
        b.st(OUT, R(ooff), 0, 5, y);
        quantQ8K1(&b, y, i, index, 0, true, AQ, AD, AS);
        for (0..hist) |j| b.set(win[j], .mov, .f32, R(win[j + 1]), NO, NO);
        b.set(moff, .iadd, .u32, R(moff), R(m3), NO);
        b.set(ooff, .iadd, .u32, R(ooff), R(h4), NO);
        b.set(index, .iadd, .u32, R(index), R(blocks), NO);
        b.set(tok, .iadd, .u32, R(tok), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(tok), R(tokens)));
    }
    b.endloop();
    for (0..hist) |r| b.st(STATE, R(b.add(R(b.mul(R(h4), U(@intCast(r)))), R(sc4))), 0, 5, win[r]);
    try k.finish();
    return k;
}

// ── Attention ───────────────────────────────────────────────────────────────

/// Bindings of prepare: query (f32 [T][heads][128], normed, rotated and
/// rounded through f16 in place), key and value (f32 [T][kv_heads][128]),
/// the query and key norms' weights (f32 [128]), rope (f32 [T][64][2]: cos,
/// sin), kv (the f16 cache, lfm3_executor's layout).
pub const PrepareBinding = enum(u8) { query, key, value, query_norm, key_norm, rope, kv };

/// Prepare's params: heads, kv_heads, epsilon's bits, the first token's
/// position, the cache's context, the layer's slot, max_kv_heads, the
/// norms' byte offsets.
pub const PrepareParams = struct {
    heads: u32,
    kv_heads: u32,
    epsilon: f32,
    first_position: u32,
    context: u32,
    slot: u32,
    max_kv_heads: u32,
    query_norm: u32 = 0,
    key_norm: u32 = 0,

    pub fn words(p: PrepareParams) [9]u32 {
        return .{ p.heads, p.kv_heads, @bitCast(p.epsilon), p.first_position, p.context, p.slot, p.max_kv_heads, p.query_norm, p.key_norm };
    }
};

pub fn prepareGroups(heads: u32, kv_heads: u32, tokens: u32) [3]u32 {
    return .{ heads + 2 * kv_heads, tokens, 1 };
}

/// lfm3_executor's PrepareTask per (head, token): a workgroup a head, 64
/// threads, thread j holding elements j and j + 64 (a RoPE pair). Query
/// heads: RMSNorm, RoPE (the host's cos and sin, as ropeNeox has them),
/// rounded through f16, back in place. Key heads: RMSNorm, RoPE, f16 into
/// the cache. Value heads: f16 into the cache. Groups: prepareGroups.
pub fn prepare(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    return prepareWith(s, caps, false);
}

/// prepare; `pow2`: the head's RMSNorm mean divided by its 128 as a
/// multiplication (normInversePow2: the same bits, two divisions' less
/// code a launch: the compact kernels').
pub fn prepareWith(s: kir.Storage, caps: Caps, pow2: bool) Error!kir.Kernel {
    var k = begin(s, if (pow2) "lfm3_prepare2" else "lfm3_prepare", 64);
    var b = Builder.init(&k, caps);
    const Q = k.binding();
    const K = k.binding();
    const VB = k.binding();
    const QN = k.binding();
    const KN = k.binding();
    const ROPE = k.binding();
    const KV = k.binding();
    k.param_words = 9;
    b.needExchange(64);
    const t = b.tid(0);
    const heads = b.param(0);
    const kv_heads = b.param(1);
    const tok = b.gid(1);
    const g = b.gid(0);
    const is_q = b.icmp(.u32, .lt, R(g), R(heads));
    const kg = b.sub(R(g), R(heads));
    const is_v = b.icmp(.u32, .ge, R(kg), R(kv_heads));
    const kh = b.sel(.u32, is_v, R(b.sub(R(kg), R(kv_heads))), R(kg));
    const t4 = b.shl(R(t), 2);
    const qoff = b.add(R(b.shl(R(b.add(R(b.mul(R(tok), R(heads))), R(g))), 9)), R(t4));
    const koff = b.add(R(b.shl(R(b.add(R(b.mul(R(tok), R(kv_heads))), R(kh))), 9)), R(t4));
    const lo = b.mov(.f32, F(0));
    const hi = b.mov(.f32, F(0));
    b.if_(is_q);
    b.set(lo, .mov, .f32, R(b.ld(Q, .f32, R(qoff), 0, 5)), NO, NO);
    b.set(hi, .mov, .f32, R(b.ld(Q, .f32, R(qoff), 256, 5)), NO, NO);
    b.else_();
    b.if_(is_v);
    b.set(lo, .mov, .f32, R(b.ld(VB, .f32, R(koff), 0, 5)), NO, NO);
    b.set(hi, .mov, .f32, R(b.ld(VB, .f32, R(koff), 256, 5)), NO, NO);
    b.else_();
    b.set(lo, .mov, .f32, R(b.ld(K, .f32, R(koff), 0, 5)), NO, NO);
    b.set(hi, .mov, .f32, R(b.ld(K, .f32, R(koff), 256, 5)), NO, NO);
    b.endif();
    b.endif();
    // the head's RMSNorm (every workgroup computes it: uniform reductions)
    const total = b.xorReduceDD(b.ddAdd(b.square(lo), b.square(hi)), 64, t);
    const inverse = if (pow2) b.normInversePow2(total, HEAD_SIZE, R(b.as(.f32, b.param(2)))) else b.normInverse(total, F(128.0), R(b.as(.f32, b.param(2))));
    const nlo = b.mov(.f32, F(0));
    const nhi = b.mov(.f32, F(0));
    b.if_(is_q);
    const qn = b.add(R(b.param(7)), R(t4));
    b.set(nlo, .mov, .f32, R(b.ld(QN, .f32, R(qn), 0, 5)), NO, NO);
    b.set(nhi, .mov, .f32, R(b.ld(QN, .f32, R(qn), 256, 5)), NO, NO);
    b.else_();
    const kn = b.add(R(b.param(8)), R(t4));
    b.set(nlo, .mov, .f32, R(b.ld(KN, .f32, R(kn), 0, 5)), NO, NO);
    b.set(nhi, .mov, .f32, R(b.ld(KN, .f32, R(kn), 256, 5)), NO, NO);
    b.endif();
    const a = b.fmul(R(b.fmul(R(lo), R(inverse))), R(nlo));
    const c = b.fmul(R(b.fmul(R(hi), R(inverse))), R(nhi));
    // NeoX RoPE: rope[(t * 64 + j) * 2] = cos, sin
    const cs = b.ldv(ROPE, .f32, R(b.shl(R(b.add(R(b.shl(R(tok), 6)), R(t))), 3)), 0, 2);
    const cosv = at(cs, 0);
    const sinv = at(cs, 1);
    const rlo = b.fsub(R(b.fmul(R(a), R(cosv))), R(b.fmul(R(c), R(sinv))));
    const rhi = b.fadd(R(b.fmul(R(a), R(sinv))), R(b.fmul(R(c), R(cosv))));
    b.if_(is_q);
    b.st(Q, R(qoff), 0, 5, b.f16r(rlo));
    b.st(Q, R(qoff), 256, 5, b.f16r(rhi));
    b.else_();
    // cache row (((slot * 2 + is_value) * max_kv + kh) * context + position) * 256 bytes
    const v01 = b.sel(.u32, is_v, U(1), U(0));
    const blkn = b.add(R(b.mul(R(b.add(R(b.shl(R(b.param(5)), 1)), R(v01))), R(b.param(6)))), R(kh));
    const pos = b.add(R(b.param(3)), R(tok));
    const crow = b.add(R(b.mul(R(blkn), R(b.param(4)))), R(pos));
    const coff = b.add(R(b.shl(R(crow), 8)), R(b.shl(R(t), 1)));
    const vlo = b.sel(.f32, is_v, R(lo), R(rlo));
    const vhi = b.sel(.f32, is_v, R(hi), R(rhi));
    b.st(KV, R(coff), 0, 4, b.halfBits(vlo));
    b.st(KV, R(coff), 128, 4, b.halfBits(vhi));
    b.endif();
    try k.finish();
    return k;
}

/// The attention kernels' bindings (each takes the ones it reads):
/// query (f32 [T][heads][128], prepared), kv (the f16 cache), scores (f32
/// [T][heads][span]: scores, then weights), partial (f32
/// [T][heads][chunks][128]), gate (f32 [T][heads]: logits), out (f32
/// [T][heads][128]).
pub const AttnParams = struct {
    heads: u32,
    kv_heads: u32,
    /// The position of this launch's first token.
    first_position: u32,
    tokens: u32,
    /// The sliding window (0: full attention).
    window: u32,
    context: u32,
    slot: u32,
    max_kv_heads: u32,
    /// Scores a row (the scratch's stride, elements).
    span: u32,
    /// Partial outputs a row (the partial scratch's stride, chunks).
    chunks: u32,
    /// Byte offsets of this launch's first token's query rows, gate logits
    /// and output rows.
    query: u32 = 0,
    gate: u32 = 0,
    out: u32 = 0,
    /// A launch whose rows all see the same keys, not each its own past
    /// (d1's sets: lfm3_executor.Sees): every row reads positions 0 up to
    /// `seen` - 1, but for those from `hole_first` up to `hole_end` - 1,
    /// which none sees. 0: causal, each row up to its own position. Full
    /// attention only (window 0).
    seen: u32 = 0,
    hole_first: u32 = 0,
    hole_end: u32 = 0,

    pub const WORDS = 18;

    pub fn words(p: AttnParams) [WORDS]u32 {
        const group = p.heads / p.kv_heads;
        const scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(HEAD_SIZE)));
        return .{ p.heads, p.kv_heads, p.first_position, p.tokens, p.window, p.context, p.slot, p.max_kv_heads, p.span, p.chunks, std.math.log2_int(u32, group), @bitCast(scale), p.query, p.gate, p.out, p.seen, p.hole_first, p.hole_end };
    }

    /// The last position row `t` reads.
    pub fn last(p: AttnParams, t: u32) u32 {
        return if (p.seen != 0) p.seen - 1 else p.first_position + t;
    }

    /// The first position row `t` sees.
    pub fn visible(p: AttnParams, t: u32) u32 {
        const pos = p.first_position + t;
        return if (p.window != 0 and pos >= p.window) pos - p.window + 1 else 0;
    }

    /// Positions row `t` reads.
    pub fn span_of(p: AttnParams, t: u32) u32 {
        return p.last(t) + 1 - p.visible(t);
    }

    /// Chunks of `chunk` positions (aligned) a tile of `tt` tokens covers at most.
    pub fn tileChunks(p: AttnParams, tt: u32, chunk: u32) u32 {
        var most: u32 = 0;
        var t0: u32 = 0;
        while (t0 < p.tokens) : (t0 += tt) {
            const last_t = @min(t0 + tt, p.tokens) - 1;
            const first_chunk = p.visible(t0) / chunk;
            const last_chunk = p.last(last_t) / chunk;
            most = @max(most, last_chunk - first_chunk + 1);
        }
        return most;
    }
};

pub fn scoreGroups(p: AttnParams, hg: u32, tt: u32) [3]u32 {
    return .{ p.heads / hg, (p.tokens + tt - 1) / tt, p.tileChunks(tt, SCORE_CHUNK) };
}
pub fn softmaxGroups(p: AttnParams) [3]u32 {
    return .{ p.heads, p.tokens, 1 };
}
pub fn valueGroups(p: AttnParams, hg: u32, tt: u32) [3]u32 {
    return .{ p.heads / hg, (p.tokens + tt - 1) / tt, p.tileChunks(tt, VALUE_CHUNK) };
}
pub fn combineGroups(p: AttnParams) [3]u32 {
    return .{ p.heads, p.tokens, 1 };
}

/// What every attention kernel works out of its params for row (t, h).
const Row = struct {
    /// The last position the row reads: its own, or the launch's `seen` - 1.
    last: V,
    first: V,
    ok: V,
};

fn attnRow(b: *Builder, t: V, tokens: V, window: V, first_position: V) Row {
    const pos = b.add(R(first_position), R(t));
    const windowed = b.pand(b.icmp(.u32, .ne, R(window), U(0)), b.icmp(.u32, .ge, R(pos), R(window)));
    const first = b.sel(.u32, windowed, R(b.add(R(b.sub(R(pos), R(window))), U(1))), U(0));
    const seen = b.param(15);
    const last = b.sel(.u32, b.icmp(.u32, .ne, R(seen), U(0)), R(b.sub(R(seen), U(1))), R(pos));
    return .{ .last = last, .first = first, .ok = b.icmp(.u32, .lt, R(t), R(tokens)) };
}

/// Position `p` is outside the launch's hole (AttnParams.hole_*: the keys
/// no row sees; empty when causal, so every position is outside).
fn attnSeen(b: *Builder, p: V) V {
    // (one unsigned compare: p - hole_first wraps past the hole's width
    // below it, and is at least the width above it)
    return b.icmp(.u32, .ge, R(b.sub(R(p), R(b.param(16)))), R(b.sub(R(b.param(17)), R(b.param(16)))));
}

/// The tile's rows: `hg` heads from h0 (one KV head), `tt` tokens from t0.
const Tile = struct {
    rows: [MAX_ROWS]Row,
    head: [MAX_ROWS]V,
    token: [MAX_ROWS]V,
    n: usize,
    /// The first position any row sees, the last one any reads.
    base: V,
    end: V,
    kvh: V,
};

fn attnTile(b: *Builder, hg: u32, tt: u32) Tile {
    var tile: Tile = undefined;
    const tokens = b.param(3);
    const window = b.param(4);
    const first_position = b.param(2);
    const h0 = b.mul(R(b.gid(0)), U(hg));
    const t0 = b.mul(R(b.gid(1)), U(tt));
    tile.kvh = b.op2(.shr, .u32, R(h0), R(b.param(10)));
    tile.n = hg * tt;
    for (0..tt) |ti| {
        const tok = if (ti == 0) t0 else b.add(R(t0), U(@intCast(ti)));
        const row = attnRow(b, tok, tokens, window, first_position);
        for (0..hg) |hi| {
            const r = ti * hg + hi;
            tile.rows[r] = row;
            tile.token[r] = tok;
            tile.head[r] = if (hi == 0) h0 else b.add(R(h0), U(@intCast(hi)));
        }
    }
    tile.base = tile.rows[0].first;
    // the last valid token of the tile
    const last_t = b.umin(R(b.add(R(t0), U(tt - 1))), R(b.sub(R(tokens), U(1))));
    const seen = b.param(15);
    tile.end = b.sel(.u32, b.icmp(.u32, .ne, R(seen), U(0)), R(b.sub(R(seen), U(1))), R(b.add(R(first_position), R(last_t))));
    return tile;
}

/// The cache's byte offset of (keys or values, kv head) at position 0.
fn kvBlock(b: *Builder, values: bool, kvh: V) V {
    const slot2 = b.add(R(b.shl(R(b.param(6)), 1)), U(if (values) 1 else 0));
    const blkn = b.add(R(b.mul(R(slot2), R(b.param(7)))), R(kvh));
    return b.shl(R(b.mul(R(blkn), R(b.param(5)))), 8);
}

/// A row's offset in an [T][heads] array of `stride` bytes a row.
fn rowOffset(b: *Builder, t: V, h: V, stride: V) V {
    return b.mul(R(b.add(R(b.mul(R(t), R(b.param(0)))), R(h))), R(stride));
}

pub const AttnBinding = struct {
    pub const scores = enum(u8) { query, kv, scores };
    pub const softmax = enum(u8) { scores };
    pub const values = enum(u8) { kv, scores, partial };
    pub const combine = enum(u8) { partial, gate, out };
};

/// Scores q . k * scale (lfm3_executor's dotHalf: eight lanes over the f16
/// keys, added in order) for one chunk of SCORE_CHUNK positions (a thread
/// each) of a tile of `hg` heads by `tt` tokens; each row's visible ones
/// stored at scores[row][position - first]. Groups: scoreGroups.
pub fn attnScores(s: kir.Storage, caps: Caps, hg: u32, tt: u32) Error!kir.Kernel {
    if (hg * tt == 0 or hg * tt > MAX_ROWS) return error.Unsupported;
    var k = begin(s, "lfm3_attn_scores", SCORE_CHUNK);
    var b = Builder.init(&k, caps);
    const Q = k.binding();
    const KV = k.binding();
    const S = k.binding();
    k.param_words = AttnParams.WORDS;
    const tile = attnTile(&b, hg, tt);
    const n = tile.n;
    k.shared_bytes = @intCast(n * HEAD_SIZE * 4);
    const t = b.tid(0);
    const t4 = b.shl(R(t), 2);
    // the tile's queries into shared memory: row r at r * 512
    const row_bytes = b.mov(.u32, U(HEAD_SIZE * 4));
    for (0..n) |r| {
        const tc = b.umin(R(tile.token[r]), R(b.sub(R(b.param(3)), U(1))));
        const qo = b.add(R(b.add(R(b.param(12)), R(rowOffset(&b, tc, tile.head[r], row_bytes)))), R(t4));
        const sa = b.add(R(t4), U(@intCast(r * HEAD_SIZE * 4)));
        b.sts(R(sa), 0, b.ld(Q, .f32, R(qo), 0, 5), 1);
        b.sts(R(sa), 256, b.ld(Q, .f32, R(qo), 256, 5), 1);
    }
    b.barrier();
    const p = b.add(R(b.mul(R(b.add(R(b.op2(.shr, .u32, R(tile.base), U(log2(SCORE_CHUNK)))), R(b.gid(2)))), U(SCORE_CHUNK))), R(t));
    const pc = b.umin(R(p), R(tile.end));
    const kaddr = b.add(R(kvBlock(&b, false, tile.kvh)), R(b.shl(R(pc), 8)));
    var lanes: [MAX_ROWS][8]V = undefined;
    for (0..n) |r| for (0..8) |l| {
        lanes[r][l] = b.mov(.f32, F(0));
    };
    const i = b.mov(.u32, U(0));
    b.loop();
    {
        const ko = b.add(R(kaddr), R(b.shl(R(i), 4)));
        const kw = b.ldv(KV, .u32, R(ko), 0, 4);
        var kf: [8]V = undefined;
        for (0..8) |l| kf[l] = b.half(at(kw, l / 2), l % 2 == 1);
        const qa = b.shl(R(i), 5);
        for (0..n) |r| {
            const q0 = b.lds(.f32, R(qa), @intCast(r * HEAD_SIZE * 4), 4);
            const q1 = b.lds(.f32, R(qa), @intCast(r * HEAD_SIZE * 4 + 16), 4);
            for (0..8) |l| {
                const qv = at(if (l < 4) q0 else q1, l % 4);
                b.set(lanes[r][l], .fadd, .f32, R(lanes[r][l]), R(b.fmul(R(qv), R(kf[l]))), NO);
            }
        }
        b.set(i, .iadd, .u32, R(i), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(i), U(HEAD_SIZE / 8)));
    }
    b.endloop();
    const scale = b.as(.f32, b.param(11));
    const span4 = b.shl(R(b.param(8)), 2);
    const seen_p = attnSeen(&b, p);
    const minus_inf = b.mov(.f32, F(-std.math.inf(f32)));
    for (0..n) |r| {
        var sum = lanes[r][0];
        for (1..8) |l| sum = b.fadd(R(sum), R(lanes[r][l]));
        const score = b.fmul(R(sum), R(scale));
        const row = tile.rows[r];
        const in = b.pand(b.pand(row.ok, b.icmp(.u32, .ge, R(p), R(row.first))), b.icmp(.u32, .le, R(p), R(row.last)));
        b.if_(in);
        const so = b.add(R(rowOffset(&b, tile.token[r], tile.head[r], span4)), R(b.shl(R(b.sub(R(p), R(row.first))), 2)));
        // (a key in the hole: -inf, so the softmax gives it exactly 0 and
        // neither the maximum nor the total knows of it)
        b.st(S, R(so), 0, 5, b.sel(.f32, seen_p, R(score), R(minus_inf)));
        b.endif();
    }
    try k.finish();
    return k;
}

/// A row's softmax in place, as lfm3_executor's AttentionTask: the maximum,
/// e = exp(score - maximum), the total (double-f32 where the CPU sums in
/// f64), its inverse, then weights f16(e * inverse). 64 threads a row.
/// Groups: softmaxGroups.
pub fn attnSoftmax(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3_attn_softmax", 64);
    var b = Builder.init(&k, caps);
    const S = k.binding();
    k.param_words = AttnParams.WORDS;
    b.needExchange(64);
    const t = b.tid(0);
    const h = b.gid(0);
    const tok = b.gid(1);
    const row = attnRow(&b, tok, b.param(3), b.param(4), b.param(2));
    const len = b.sub(R(b.add(R(row.last), U(1))), R(row.first));
    const passes = b.shr(R(b.add(R(len), U(63))), 6);
    const base = rowOffset(&b, tok, h, b.shl(R(b.param(8)), 2));
    const last = b.sub(R(len), U(1));
    const c = b.mov(.u32, U(0));
    // the maximum
    const maximum = b.mov(.f32, F(-std.math.inf(f32)));
    b.loop();
    {
        const e = b.add(R(b.shl(R(c), 6)), R(t));
        const ok = b.icmp(.u32, .lt, R(e), R(len));
        const v = b.ld(S, .f32, R(b.add(R(base), R(b.shl(R(b.umin(R(e), R(last))), 2)))), 0, 5);
        b.set(maximum, .sel, .f32, R(b.fmax(R(maximum), R(v))), R(maximum), R(ok));
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(passes)));
    }
    b.endloop();
    const top = b.xorReduce(.fmax, .f32, maximum, 64, t);
    // e = exp(score - maximum) in place, and the total
    const sum = b.ddZero();
    const zero = b.mov(.f32, F(0));
    b.set(c, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const e = b.add(R(b.shl(R(c), 6)), R(t));
        const ok = b.icmp(.u32, .lt, R(e), R(len));
        const off = b.add(R(base), R(b.shl(R(b.umin(R(e), R(last))), 2)));
        const v = b.expCpu(b.fsub(R(b.ld(S, .f32, R(off), 0, 5)), R(top)));
        b.if_(ok);
        b.st(S, R(off), 0, 5, v);
        b.endif();
        b.ddAccumulate(sum, .{ .hi = b.sel(.f32, ok, R(v), R(zero)), .lo = zero });
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(passes)));
    }
    b.endloop();
    const inverse = b.ddRecip(b.xorReduceDD(sum, 64, t));
    // the weights: f16(e * inverse)
    b.set(c, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const e = b.add(R(b.shl(R(c), 6)), R(t));
        const ok = b.icmp(.u32, .lt, R(e), R(len));
        const off = b.add(R(base), R(b.shl(R(b.umin(R(e), R(last))), 2)));
        const w = b.f16r(b.fmul(R(b.ld(S, .f32, R(off), 0, 5)), R(inverse)));
        b.if_(ok);
        b.st(S, R(off), 0, 5, w);
        b.endif();
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(passes)));
    }
    b.endloop();
    try k.finish();
    return k;
}

/// Sums weight * f16 value in position order over one chunk of
/// VALUE_CHUNK positions (aligned) for a tile of `hg` heads by `tt` tokens:
/// thread j has elements 2j and 2j + 1 of every row (one 32-bit load a
/// position: two 16-bit loads made the kernel three times slower on the
/// RTX). Each row's partial for the chunk goes to partial[row][chunk -
/// first chunk]. Groups: valueGroups.
pub fn attnValues(s: kir.Storage, caps: Caps, hg: u32, tt: u32) Error!kir.Kernel {
    return attnValuesWith(s, caps, hg, tt, false);
}

/// attnValues; `one_path` (a token a workgroup, tt 1: decode's): every row
/// is the same token's, so each position's test is the rows' one, made
/// once, and no fast iterations beside the general ones (half the code a
/// launch: lfm3_kir's compact kernels). The same adds in the same order.
pub fn attnValuesWith(s: kir.Storage, caps: Caps, hg: u32, tt: u32, one_path: bool) Error!kir.Kernel {
    if (hg * tt == 0 or hg * tt > MAX_ROWS) return error.Unsupported;
    if (one_path and tt != 1) return error.Unsupported;
    var k = begin(s, if (one_path) "lfm3_attn_values1" else "lfm3_attn_values", 64);
    var b = Builder.init(&k, caps);
    const KV = k.binding();
    const S = k.binding();
    const P = k.binding();
    k.param_words = AttnParams.WORDS;
    const tile = attnTile(&b, hg, tt);
    const n = tile.n;
    const t = b.tid(0);
    const cshift = log2(VALUE_CHUNK);
    const chunk = b.add(R(b.shr(R(tile.base), cshift)), R(b.gid(2)));
    const cs = b.shl(R(chunk), cshift);
    const ce = b.umin(R(b.add(R(cs), U(VALUE_CHUNK - 1))), R(tile.end));
    const span4 = b.shl(R(b.param(8)), 2);
    var acc: [MAX_ROWS][2]V = undefined;
    var srow: [MAX_ROWS]V = undefined;
    const last_token = b.sub(R(b.param(3)), U(1));
    for (0..n) |r| {
        acc[r] = .{ b.mov(.f32, F(0)), b.mov(.f32, F(0)) };
        srow[r] = rowOffset(&b, b.umin(R(tile.token[r]), R(last_token)), tile.head[r], span4);
    }
    b.if_(b.icmp(.u32, .le, R(cs), R(tile.end)));
    {
        const vaddr = b.add(R(kvBlock(&b, true, tile.kvh)), R(b.shl(R(t), 2)));
        const p = b.mov(.u32, R(cs));
        // valueUnroll positions an iteration: every load of theirs first
        // (positions past the chunk's end read its last one, and add
        // nothing), then each added in position order, the CPU's: a
        // backend's loop branch waits for every load in flight, so one
        // position an iteration waited out a memory round trip each.
        const unroll = valueUnroll(caps, n);
        if (one_path) {
            // (a token's rows: one test a position, theirs all)
            const row0 = tile.rows[0];
            b.loop();
            {
                var v0: [VALUE_UNROLL]V = undefined;
                var v1: [VALUE_UNROLL]V = undefined;
                var w: [VALUE_UNROLL][MAX_ROWS]V = undefined;
                var in: [VALUE_UNROLL]V = undefined;
                for (0..unroll) |u| {
                    const pu = if (u == 0) p else b.add(R(p), U(@intCast(u)));
                    const valid = b.icmp(.u32, .le, R(pu), R(ce));
                    const pc = b.umin(R(pu), R(ce));
                    const vw = b.ld(KV, .u32, R(b.add(R(vaddr), R(b.shl(R(pc), 8)))), 0, 5);
                    v0[u] = b.half(vw, false);
                    v1[u] = b.half(vw, true);
                    in[u] = b.pand(b.pand(b.pand(row0.ok, b.icmp(.u32, .ge, R(pc), R(row0.first))), b.icmp(.u32, .le, R(pc), R(row0.last))), b.pand(attnSeen(&b, pc), valid));
                    const rel4 = b.shl(R(b.sel(.u32, in[u], R(b.sub(R(pc), R(row0.first))), U(0))), 2);
                    for (0..n) |r| w[u][r] = b.ld(S, .f32, R(b.add(R(srow[r]), R(rel4))), 0, 5);
                }
                for (0..unroll) |u| {
                    for (0..n) |r| {
                        b.set(acc[r][0], .sel, .f32, R(b.fadd(R(acc[r][0]), R(b.fmul(R(w[u][r]), R(v0[u]))))), R(acc[r][0]), R(in[u]));
                        b.set(acc[r][1], .sel, .f32, R(b.fadd(R(acc[r][1]), R(b.fmul(R(w[u][r]), R(v1[u]))))), R(acc[r][1]), R(in[u]));
                    }
                }
                b.set(p, .iadd, .u32, R(p), U(unroll), NO);
                b.brk(b.icmp(.u32, .gt, R(p), R(ce)));
            }
            b.endloop();
        } else {
        // The fast iterations: every row sees all `unroll` positions (each
        // token's span covers them, no hole), so no clamps, no per-row
        // tests and no selects, the same adds in the same order. The rest
        // (a span's ends, a tile's missing tokens, a hole) take the general
        // iteration below. (Per-row tests kept a predicate a row and
        // position: more than the RTX's seven, so each was rebuilt from a
        // register, a 13-cycle wait each, about 9000 cycles an iteration.)
        var lo_all = tile.rows[0].first;
        var hi_all = b.umin(R(ce), R(tile.rows[0].last));
        var all_ok = tile.rows[0].ok;
        var tr: usize = hg;
        while (tr < n) : (tr += hg) {
            lo_all = b.umax(R(lo_all), R(tile.rows[tr].first));
            hi_all = b.umin(R(hi_all), R(tile.rows[tr].last));
            all_ok = b.pand(all_ok, tile.rows[tr].ok);
        }
        const fast_ok = b.pand(all_ok, b.icmp(.u32, .le, R(b.param(17)), R(b.param(16))));
        const lo_fast = b.sel(.u32, fast_ok, R(lo_all), U(0xffff_ffff));
        // each row's scores, less its first position's: + 4 p is position p's
        var sbase: [MAX_ROWS]V = undefined;
        for (0..n) |r| sbase[r] = b.sub(R(srow[r]), R(b.shl(R(tile.rows[r].first), 2)));
        b.loop();
        {
            const fast = b.pand(b.icmp(.u32, .ge, R(p), R(lo_fast)), b.icmp(.u32, .le, R(b.add(R(p), U(unroll - 1))), R(hi_all)));
            b.if_(fast);
            {
                var fv0: [VALUE_UNROLL]V = undefined;
                var fv1: [VALUE_UNROLL]V = undefined;
                var fw: [VALUE_UNROLL][MAX_ROWS]V = undefined;
                const vo = b.add(R(vaddr), R(b.shl(R(p), 8)));
                for (0..unroll) |u| {
                    const vw = b.ld(KV, .u32, R(vo), @intCast(u * 256), 5);
                    fv0[u] = b.half(vw, false);
                    fv1[u] = b.half(vw, true);
                }
                const p4 = b.shl(R(p), 2);
                for (0..n) |r| {
                    const wb = b.add(R(sbase[r]), R(p4));
                    for (0..unroll) |u| fw[u][r] = b.ld(S, .f32, R(wb), @intCast(u * 4), 5);
                }
                for (0..unroll) |u| {
                    for (0..n) |r| {
                        b.set(acc[r][0], .fadd, .f32, R(acc[r][0]), R(b.fmul(R(fw[u][r]), R(fv0[u]))), NO);
                        b.set(acc[r][1], .fadd, .f32, R(acc[r][1]), R(b.fmul(R(fw[u][r]), R(fv1[u]))), NO);
                    }
                }
            }
            b.else_();
            var v0: [VALUE_UNROLL]V = undefined;
            var v1: [VALUE_UNROLL]V = undefined;
            var w: [VALUE_UNROLL][MAX_ROWS]V = undefined;
            var in: [VALUE_UNROLL][MAX_ROWS]V = undefined;
            for (0..unroll) |u| {
                const pu = if (u == 0) p else b.add(R(p), U(@intCast(u)));
                const valid = b.icmp(.u32, .le, R(pu), R(ce));
                const pc = b.umin(R(pu), R(ce));
                const vo = b.add(R(vaddr), R(b.shl(R(pc), 8)));
                const vw = b.ld(KV, .u32, R(vo), 0, 5);
                v0[u] = b.half(vw, false);
                v1[u] = b.half(vw, true);
                // (a key in the hole adds nothing: left out, as the CPU leaves it)
                const seen_p = b.pand(attnSeen(&b, pc), valid);
                for (0..n) |r| {
                    const row = tile.rows[r];
                    in[u][r] = b.pand(b.pand(b.pand(row.ok, b.icmp(.u32, .ge, R(pc), R(row.first))), b.icmp(.u32, .le, R(pc), R(row.last))), seen_p);
                    const rel = b.sel(.u32, in[u][r], R(b.sub(R(pc), R(row.first))), U(0));
                    w[u][r] = b.ld(S, .f32, R(b.add(R(srow[r]), R(b.shl(R(rel), 2)))), 0, 5);
                }
            }
            for (0..unroll) |u| {
                for (0..n) |r| {
                    b.set(acc[r][0], .sel, .f32, R(b.fadd(R(acc[r][0]), R(b.fmul(R(w[u][r]), R(v0[u]))))), R(acc[r][0]), R(in[u][r]));
                    b.set(acc[r][1], .sel, .f32, R(b.fadd(R(acc[r][1]), R(b.fmul(R(w[u][r]), R(v1[u]))))), R(acc[r][1]), R(in[u][r]));
                }
            }
            b.endif();
            b.set(p, .iadd, .u32, R(p), U(unroll), NO);
            b.brk(b.icmp(.u32, .gt, R(p), R(ce)));
        }
        b.endloop();
        }
        // each row's partial, where the chunk meets the row's span
        const chunks_bytes = b.shl(R(b.param(9)), 9);
        for (0..n) |r| {
            const row = tile.rows[r];
            const first_chunk = b.shr(R(row.first), cshift);
            const meets = b.pand(b.pand(row.ok, b.icmp(.u32, .ge, R(chunk), R(first_chunk))), b.icmp(.u32, .le, R(cs), R(row.last)));
            b.if_(meets);
            const po = b.add(R(b.add(R(rowOffset(&b, tile.token[r], tile.head[r], chunks_bytes)), R(b.shl(R(b.sub(R(chunk), R(first_chunk))), 9)))), R(b.shl(R(t), 3)));
            b.st(P, R(po), 0, 5, acc[r][0]);
            b.st(P, R(po), 4, 5, acc[r][1]);
            b.endif();
        }
    }
    b.endif();
    try k.finish();
    return k;
}

/// out = the row's partials added in chunk order, times the head's sigmoid
/// gate 1 / (1 + exp(-logit)). 64 threads, two elements each. Groups:
/// combineGroups.
pub fn attnCombine(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3_attn_combine", 64);
    var b = Builder.init(&k, caps);
    const P = k.binding();
    const G = k.binding();
    const OUT = k.binding();
    k.param_words = AttnParams.WORDS;
    const t = b.tid(0);
    const h = b.gid(0);
    const tok = b.gid(1);
    const row = attnRow(&b, tok, b.param(3), b.param(4), b.param(2));
    const cshift = log2(VALUE_CHUNK);
    const count = b.add(R(b.sub(R(b.shr(R(row.last), cshift)), R(b.shr(R(row.first), cshift)))), U(1));
    const base = b.add(R(rowOffset(&b, tok, h, b.shl(R(b.param(9)), 9))), R(b.shl(R(t), 2)));
    const o0 = b.mov(.f32, R(b.ld(P, .f32, R(base), 0, 5)));
    const o1 = b.mov(.f32, R(b.ld(P, .f32, R(base), 256, 5)));
    const c = b.mov(.u32, U(1));
    b.if_(b.icmp(.u32, .gt, R(count), U(1)));
    b.loop();
    {
        const off = b.add(R(base), R(b.shl(R(c), 9)));
        b.set(o0, .fadd, .f32, R(o0), R(b.ld(P, .f32, R(off), 0, 5)), NO);
        b.set(o1, .fadd, .f32, R(o1), R(b.ld(P, .f32, R(off), 256, 5)), NO);
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(count)));
    }
    b.endloop();
    b.endif();
    const gate = b.sigmoid(b.ld(G, .f32, R(b.add(R(b.param(13)), R(rowOffset(&b, tok, h, b.mov(.u32, U(4)))))), 0, 5));
    const oo = b.add(R(b.add(R(b.param(14)), R(rowOffset(&b, tok, h, b.mov(.u32, U(HEAD_SIZE * 4)))))), R(b.shl(R(t), 2)));
    b.st(OUT, R(oo), 0, 5, b.fmul(R(o0), R(gate)));
    b.st(OUT, R(oo), 256, 5, b.fmul(R(o1), R(gate)));
    try k.finish();
    return k;
}

/// Workgroups of attnCombineQuant: two heads (a Q8_K block) by token.
pub fn combineQuantGroups(p: AttnParams) [3]u32 {
    return .{ p.heads / 2, p.tokens, 1 };
}

/// attnCombine, then each row's output quantized (Q8_K) as quant does it
/// after attention: a workgroup two heads of a token (QK_K threads, an
/// element each: attnCombine's sums in chunk order and gate), quantized by
/// quantQ8K1 into block (out / 1024) + token * heads / 2 + the pair. One
/// launch for combine and the quant after it, the same bits. Bindings:
/// combine's three, then act_q, act_d, act_sums. Params: AttnParams.
/// Groups: combineQuantGroups (heads even).
pub fn attnCombineQuant(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    if (caps.subgroup < 32 or caps.max_group < QK_K) return error.Unsupported;
    var k = begin(s, "lfm3_attn_combine_quant", QK_K);
    var b = Builder.init(&k, caps);
    const P = k.binding();
    const G = k.binding();
    const OUT = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    k.param_words = AttnParams.WORDS;
    k.shared_bytes = Q1_SHARED;
    const t = b.tid(0);
    const pair = b.gid(0);
    const h = b.add(R(b.shl(R(pair), 1)), R(b.shr(R(t), 7)));
    const e4 = b.shl(R(b.band(R(t), U(HEAD_SIZE - 1))), 2);
    const tok = b.gid(1);
    const row = attnRow(&b, tok, b.param(3), b.param(4), b.param(2));
    const cshift = log2(VALUE_CHUNK);
    const count = b.add(R(b.sub(R(b.shr(R(row.last), cshift)), R(b.shr(R(row.first), cshift)))), U(1));
    const base = b.add(R(rowOffset(&b, tok, h, b.shl(R(b.param(9)), 9))), R(e4));
    const o = b.mov(.f32, R(b.ld(P, .f32, R(base), 0, 5)));
    const c = b.mov(.u32, U(1));
    b.if_(b.icmp(.u32, .gt, R(count), U(1)));
    b.loop();
    {
        b.set(o, .fadd, .f32, R(o), R(b.ld(P, .f32, R(b.add(R(base), R(b.shl(R(c), 9)))), 0, 5)), NO);
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(count)));
    }
    b.endloop();
    b.endif();
    const gate = b.sigmoid(b.ld(G, .f32, R(b.add(R(b.param(13)), R(rowOffset(&b, tok, h, b.mov(.u32, U(4)))))), 0, 5));
    const y = b.fmul(R(o), R(gate));
    b.st(OUT, R(b.add(R(b.add(R(b.param(14)), R(rowOffset(&b, tok, h, b.mov(.u32, U(HEAD_SIZE * 4)))))), R(e4))), 0, 5, y);
    // the block: the launch's first token's (out / 1024: heads / 2 blocks of
    // 1024 bytes a token), then this token's and this pair's
    const index = b.add(R(b.add(R(b.shr(R(b.param(14)), 10)), R(b.mul(R(tok), R(b.shr(R(b.param(0)), 1)))))), R(pair));
    quantQ8K1(&b, y, t, index, 0, false, AQ, AD, AS);
    try k.finish();
    return k;
}

// ── The instruction fetch probe ─────────────────────────────────────────────

/// Instructions a fetch probe's loop body takes (fetchProbe's `loop`).
pub const PROBE_BODY = 64;

/// A probe of what a launch's code costs: one warp of 32 threads runs `n`
/// integer multiply-adds (eight independent chains, side by side), either
/// straight (`loop` false: n instructions of code) or as a loop of
/// PROBE_BODY of them n / PROBE_BODY times (PROBE_BODY of code); then one
/// word stored. The same work either way: a straight probe slower than its
/// loop is its code's fetching. Bindings: out (4 bytes). Groups (1, 1, 1).
pub fn fetchProbe(s: kir.Storage, caps: Caps, n: u32, loop: bool) Error!kir.Kernel {
    if (n < 8 or (loop and n % PROBE_BODY != 0)) return error.Unsupported;
    var k = begin(s, if (loop) "fetch_probe_loop" else "fetch_probe_straight", 32);
    var b = Builder.init(&k, caps);
    const OUT = k.binding();
    const t = b.tid(0);
    var x: [8]V = undefined;
    for (0..8) |c| x[c] = b.add(R(t), U(@intCast(c)));
    const steps = (if (loop) PROBE_BODY else n) / 8;
    if (loop) {
        const it = b.mov(.u32, U(0));
        b.loop();
        for (0..steps) |_| for (0..8) |c| b.set(x[c], .imad, .u32, R(x[c]), U(3), U(@intCast(c + 1)));
        b.set(it, .iadd, .u32, R(it), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(it), U(n / PROBE_BODY)));
        b.endloop();
    } else {
        for (0..steps) |_| for (0..8) |c| {
            x[c] = b.op3(.imad, .u32, R(x[c]), U(3), U(@intCast(c + 1)));
        };
    }
    var sum = x[0];
    for (1..8) |c| sum = b.add(R(sum), R(x[c]));
    b.if_(b.icmp(.u32, .eq, R(t), U(0)));
    b.st(OUT, R(b.mov(.u32, U(0))), 0, 5, sum);
    b.endif();
    try k.finish();
    return k;
}

// ── Copy ────────────────────────────────────────────────────────────────────

/// Bindings: from, to. Params: 16-byte words, the byte offsets in from and
/// in to. Groups (words / 64 rounded up).
pub fn copyGroups(words16: u32) [3]u32 {
    return .{ (words16 + 63) / 64, 1, 1 };
}

/// 16 bytes a thread, from `from` to `to` (both 16-byte aligned).
pub fn copy(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3_copy", 64);
    var b = Builder.init(&k, caps);
    const FROM = k.binding();
    const TO = k.binding();
    k.param_words = 3;
    const w = b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)));
    b.if_(b.icmp(.u32, .lt, R(w), R(b.param(0))));
    const off = b.shl(R(w), 4);
    b.st(TO, R(b.add(R(b.param(2)), R(off))), 0, 7, b.ldv(FROM, .u32, R(b.add(R(b.param(1)), R(off))), 0, 4));
    b.endif();
    try k.finish();
    return k;
}

/// The memory's read speed: 16 bytes a thread read from `from`, and written
/// to `to` only where their words' sum is the mark (param 2), so almost
/// nothing is written but no load can be left out. Bindings: from, to (16
/// bytes). Params: 16-byte words, the byte offset in from, the mark. Groups
/// as copyGroups.
pub fn readProbe(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3_read", 64);
    var b = Builder.init(&k, caps);
    const FROM = k.binding();
    const TO = k.binding();
    k.param_words = 3;
    const w = b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)));
    b.if_(b.icmp(.u32, .lt, R(w), R(b.param(0))));
    const v = b.ldv(FROM, .u32, R(b.add(R(b.param(1)), R(b.shl(R(w), 4)))), 0, 4);
    const sum = b.add(R(b.add(R(at(v, 0)), R(at(v, 1)))), R(b.add(R(at(v, 2)), R(at(v, 3)))));
    b.if_(b.icmp(.u32, .eq, R(sum), R(b.param(2))));
    b.st(TO, U(0), 0, 7, v);
    b.endif();
    b.endif();
    try k.finish();
    return k;
}

// ── LFM3-Audio (the depthformer, as lfm3_audio_gen and lfm3_audio_ops) ──────
//
// The audio networks are ggml's CPU graph (lfm3_audio_ops): its RMSNorm
// rounds each square to f32 before the f64 sum, its exp (ggml_v_expf) and
// its dot products (ggml_vec_dot_f32) are built of fused multiply-adds, as
// is the Q8_0 matrices' epilogue. Each fused step is ffma where the GPU
// fuses and Builder.fma's exact emulation where it does not: the CPU's bits
// on every GPU.

/// a * b + c, as the CPU's @mulAdd where the GPU fuses.
pub fn mulAdd(b: *Builder, a: Arg, x: Arg, c: Arg) V {
    return b.fma(a, x, c);
}

/// ggml_v_expf (lfm3_audio_ops.expGgml), op for op, branch-free.
pub fn expGgml(b: *Builder, x: V) V {
    const r = F(0x1.8p23);
    const z = mulAdd(b, R(x), F(0x1.715476p+0), r);
    const n = b.fsub(R(z), r);
    const nn = b.fneg(R(n));
    const bb = mulAdd(b, R(nn), F(0x1.7f7d1cp-20), R(mulAdd(b, R(nn), F(0x1.62e4p-1), R(x))));
    const e = b.shl(R(b.as(.u32, z)), 23);
    const k = b.as(.f32, b.add(R(e), U(@bitCast(@as(f32, 1.0)))));
    const u = b.fmul(R(bb), R(bb));
    const inner = mulAdd(b, R(mulAdd(b, F(0x1.0e4020p-7), R(bb), F(0x1.573e2ep-5))), R(u), R(mulAdd(b, F(0x1.555e66p-3), R(bb), F(0x1.fffdb6p-2))));
    const j = mulAdd(b, R(inner), R(u), R(b.fmul(F(0x1.ffffecp-1), R(bb))));
    const normal = mulAdd(b, R(j), R(k), R(k));
    const an = b.fabs(R(n));
    const g = b.sel(.u32, b.fcmp(.le, R(n), F(0)), U(0x82000000), U(0));
    const s1 = b.as(.f32, b.add(R(g), U(0x7f000000)));
    const s2 = b.as(.f32, b.sub(R(e), R(g)));
    const huge = b.fmul(R(s1), R(s1));
    const scaled = b.fmul(R(mulAdd(b, R(s2), R(j), R(s2))), R(s1));
    const far = b.sel(.f32, b.fcmp(.gt, R(an), F(192)), R(huge), R(scaled));
    // !(|n| > 126): the normal path (NaN included, as the CPU's test)
    return b.sel(.f32, b.fcmp(.gt, R(an), F(126)), R(far), R(normal));
}

/// The host's twin of expGgml with the twice-rounded mad an unfused GPU
/// has (fused: lfm3_audio_ops.expGgml itself).
pub fn expGgmlUnfused(x: f32) f32 {
    const M = struct {
        fn mad(a: f32, c: f32, d: f32) f32 {
            return a * c + d;
        }
    };
    const r: f32 = 0x1.8p23;
    const z = M.mad(x, 0x1.715476p+0, r);
    const n = z - r;
    const bb = M.mad(-n, 0x1.7f7d1cp-20, M.mad(-n, 0x1.62e4p-1, x));
    const e: u32 = @as(u32, @bitCast(z)) << 23;
    const k: f32 = @bitCast(e +% @as(u32, @bitCast(@as(f32, 1.0))));
    const u = bb * bb;
    const j = M.mad(M.mad(M.mad(0x1.0e4020p-7, bb, 0x1.573e2ep-5), u, M.mad(0x1.555e66p-3, bb, 0x1.fffdb6p-2)), u, 0x1.ffffecp-1 * bb);
    if (!(@abs(n) > 126)) return M.mad(j, k, k);
    const g: u32 = if (n <= 0) 0x82000000 else 0;
    const s1: f32 = @bitCast(g +% 0x7f000000);
    const s2: f32 = @bitCast(e -% g);
    if (@abs(n) > 192) return s1 * s1;
    return M.mad(s2, j, s2) * s1;
}

/// RMSNorm of rows as lfm3_audio_ops.rmsNorm (each square rounded to f32,
/// the squares summed as the CPU's f64 does, mean = sum / width rounded
/// once), and with `twice` a second one over the result (the depthformer's
/// output norm then its codebook's head norm). Bindings: x, weight, out.
/// Params: width, epsilon's bits, x's first row (bytes), the weights'
/// offset and stride between rows (0: one vector), out's first row, the
/// second weights' offset and stride. Groups (1, rows).
pub fn normRows(s: kir.Storage, caps: Caps, twice: bool) Error!kir.Kernel {
    const threads = rowThreads(caps);
    var k = begin(s, if (twice) "lfm3a_norm2" else "lfm3a_norm", threads);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const WB = k.binding();
    const OUT = k.binding();
    k.param_words = 8;
    b.needExchange(threads);
    const t = b.tid(0);
    const row = b.gid(1);
    const width = b.param(0);
    const eps = b.as(.f32, b.param(1));
    const nf = b.cvt(.u32, .f32, .rne, R(width));
    const row_bytes = b.shl(R(b.mul(R(row), R(width))), 2);
    const x_base = b.add(R(b.param(2)), R(row_bytes));
    const o_base = b.add(R(b.param(5)), R(row_bytes));
    const chunks = b.shr(R(b.add(R(width), U(threads - 1))), log2(threads));
    const t4 = b.shl(R(t), 2);
    const step = threads * 4;
    for (0..@as(usize, if (twice) 2 else 1)) |pass| {
        const src = if (pass == 0) X else OUT;
        const src_base = if (pass == 0) x_base else o_base;
        const w_base = b.add(R(b.param(if (pass == 0) 3 else 6)), R(b.mul(R(row), R(b.param(if (pass == 0) 4 else 7)))));
        const sum = b.ddZero();
        const c = b.mov(.u32, U(0));
        b.loop();
        {
            const col = b.add(R(b.mul(R(c), U(step))), R(t4));
            const ok = b.icmp(.u32, .lt, R(col), R(b.shl(R(width), 2)));
            const v = b.ld(src, .f32, R(b.add(R(src_base), R(b.sel(.u32, ok, R(col), U(0))))), 0, 5);
            const sq = b.sel(.f32, ok, R(b.fmul(R(v), R(v))), F(0));
            b.ddAccumulate(sum, .{ .hi = sq, .lo = b.mov(.f32, F(0)) });
            b.set(c, .iadd, .u32, R(c), U(1), NO);
            b.brk(b.icmp(.u32, .ge, R(c), R(chunks)));
        }
        b.endloop();
        const inverse = b.normInverse(b.xorReduceDD(sum, threads, t), R(nf), R(eps));
        b.set(c, .mov, .u32, U(0), NO, NO);
        b.loop();
        {
            const col = b.add(R(b.mul(R(c), U(step))), R(t4));
            const ok = b.icmp(.u32, .lt, R(col), R(b.shl(R(width), 2)));
            b.if_(ok);
            const v = b.ld(src, .f32, R(b.add(R(src_base), R(col))), 0, 5);
            const w = b.ld(WB, .f32, R(b.add(R(w_base), R(col))), 0, 5);
            b.st(OUT, R(b.add(R(o_base), R(col))), 0, 5, b.fmul(R(b.fmul(R(v), R(inverse))), R(w)));
            b.endif();
            b.set(c, .iadd, .u32, R(c), U(1), NO);
            b.brk(b.icmp(.u32, .ge, R(c), R(chunks)));
        }
        b.endloop();
    }
    try k.finish();
    return k;
}

/// A small head's RMSNorm (f32 squares) then NeoX RoPE by the host's table,
/// in place, as lfm3_audio_gen's attention prepares queries and keys. A
/// workgroup of head_size / 2 threads a (head, position), thread j holding
/// elements j and j + head_size / 2. Bindings: x (f32 [T][heads][head]),
/// weight (head f32), rope (f32 [T][head / 2][2]). Params: heads, epsilon's
/// bits, x's offset, the weights' offset. Groups (heads, T).
pub fn headNormRope(s: kir.Storage, caps: Caps, head_size: u32) Error!kir.Kernel {
    if (head_size < 2 or head_size > 256 or !std.math.isPowerOfTwo(head_size)) return error.Unsupported;
    const half = head_size / 2;
    var k = begin(s, "lfm3a_head", half);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const WB = k.binding();
    const ROPE = k.binding();
    k.param_words = 4;
    b.needExchange(half);
    const t = b.tid(0);
    const h = b.gid(0);
    const tok = b.gid(1);
    const heads = b.param(0);
    const row = b.add(R(b.param(2)), R(b.mul(R(b.add(R(b.mul(R(tok), R(heads))), R(h))), U(head_size * 4))));
    const t4 = b.shl(R(t), 2);
    const lo = b.ld(X, .f32, R(b.add(R(row), R(t4))), 0, 5);
    const hi = b.ld(X, .f32, R(b.add(R(row), R(t4))), half * 4, 5);
    const sq = b.ddAdd(.{ .hi = b.fmul(R(lo), R(lo)), .lo = b.mov(.f32, F(0)) }, .{ .hi = b.fmul(R(hi), R(hi)), .lo = b.mov(.f32, F(0)) });
    const inverse = b.normInverse(b.xorReduceDD(sq, half, t), F(@floatFromInt(head_size)), R(b.as(.f32, b.param(1))));
    const wo = b.add(R(b.param(3)), R(t4));
    const a = b.fmul(R(b.fmul(R(lo), R(inverse))), R(b.ld(WB, .f32, R(wo), 0, 5)));
    const c = b.fmul(R(b.fmul(R(hi), R(inverse))), R(b.ld(WB, .f32, R(wo), half * 4, 5)));
    const cs = b.ldv(ROPE, .f32, R(b.shl(R(b.add(R(b.mul(R(tok), U(half))), R(t))), 3)), 0, 2);
    const cosv = at(cs, 0);
    const sinv = at(cs, 1);
    b.st(X, R(b.add(R(row), R(t4))), 0, 5, b.fsub(R(b.fmul(R(a), R(cosv))), R(b.fmul(R(c), R(sinv)))));
    b.st(X, R(b.add(R(row), R(t4))), half * 4, 5, b.fadd(R(b.fmul(R(a), R(sinv))), R(b.fmul(R(c), R(cosv)))));
    try k.finish();
    return k;
}

/// The depthformer's attention, as lfm3_audio_ops.attendHeadGgml with every
/// key visible: a workgroup a (query head, position), 32 threads (thread j
/// key j, then element j). Scores by ggml_vec_dot_f32's tree, scaled, + 0;
/// the maximum; exps by ggml_v_expf over whole groups of eight keys and the
/// CPU's expf over the rest; the total (groups of eight summed in f32 as
/// ggml does, then all in the CPU's f64 order); weights times the inverse;
/// each element the fused sum over the keys in order; then the head's
/// sigmoid gate (`gated`). Up to 31 keys, heads of 32. Bindings: query
/// (f32 [T][heads][32]), key and value ([T][kv_heads][32]), gate
/// ([T][heads]), out ([T][heads][32]). Params: heads, kv_heads' log2 group,
/// T (the keys), the scale's bits. Groups (heads, T).
pub fn attendGgml(s: kir.Storage, caps: Caps, gated: bool) Error!kir.Kernel {
    const hs = 32;
    var k = begin(s, "lfm3a_attend", 32);
    var b = Builder.init(&k, caps);
    const Q = k.binding();
    const KB = k.binding();
    const VB = k.binding();
    const G = k.binding();
    const OUT = k.binding();
    k.param_words = 4;
    const wbase = k.shared_bytes;
    k.shared_bytes += 32 * 4;
    b.needExchange(32);
    const t = b.tid(0);
    const h = b.gid(0);
    const pos = b.gid(1);
    const heads = b.param(0);
    const n = b.param(2);
    const kvh = b.op2(.shr, .u32, R(h), R(b.param(1)));
    const kv_heads = b.op2(.shr, .u32, R(heads), R(b.param(1)));
    const qrow = b.mul(R(b.add(R(b.mul(R(pos), R(heads))), R(h))), U(hs * 4));
    const valid = b.icmp(.u32, .lt, R(t), R(n));
    const key = b.sel(.u32, valid, R(t), U(0));
    const krow = b.mul(R(b.add(R(b.mul(R(key), R(kv_heads))), R(kvh))), U(hs * 4));
    // ggml_vec_dot_f32(key, query) over one 32-wide step: four 8-lane
    // products, (0 + 2), (1 + 3), (0 + 1), the halves, then pairs
    var p: [32]V = undefined;
    for (0..32) |i| {
        const kv = b.ld(KB, .f32, R(krow), @intCast(4 * i), 5);
        const qv = b.ld(Q, .f32, R(qrow), @intCast(4 * i), 5);
        p[i] = b.fadd(R(b.fmul(R(kv), R(qv))), F(0));
    }
    var s0: [8]V = undefined;
    for (0..8) |l| {
        const a0 = b.fadd(R(p[l]), R(p[16 + l]));
        const a1 = b.fadd(R(p[8 + l]), R(p[24 + l]));
        s0[l] = b.fadd(R(a0), R(a1));
    }
    var t0: [4]V = undefined;
    for (0..4) |i| t0[i] = b.fadd(R(s0[i]), R(s0[i + 4]));
    const dot = b.fadd(R(b.fadd(R(t0[0]), R(t0[1]))), R(b.fadd(R(t0[2]), R(t0[3]))));
    const score = b.fadd(R(b.fmul(R(dot), R(b.as(.f32, b.param(3))))), F(0));
    const ninf = F(-std.math.inf(f32));
    const maximum = b.xorReduce(.fmax, .f32, b.sel(.f32, valid, R(score), ninf), 32, t);
    // exps: ggml's over whole groups of eight keys, expf over the rest
    const d = b.fsub(R(score), R(maximum));
    const grouped = b.icmp(.u32, .lt, R(t), R(b.band(R(n), U(0xfffffff8))));
    const e = b.sel(.f32, valid, R(b.sel(.f32, grouped, R(expGgml(&b, d)), R(b.expCpu(d)))), F(0));
    // the total: every thread gathers the 32 exps (the same order everywhere)
    var ev: [32]V = undefined;
    for (0..32) |i| ev[i] = b.shfl(.idx, e, U(@intCast(i)));
    const groups = b.shr(R(n), 3);
    var total = b.ddZero();
    for (0..4) |g| {
        var q: [4]V = undefined;
        for (0..4) |i| q[i] = b.fadd(R(ev[8 * g + i + 4]), R(ev[8 * g + i]));
        const gsum = b.fadd(R(b.fadd(R(q[0]), R(q[2]))), R(b.fadd(R(q[1]), R(q[3]))));
        const in = b.icmp(.u32, .lt, U(@intCast(g)), R(groups));
        total = b.ddAdd(total, .{ .hi = b.sel(.f32, in, R(gsum), F(0)), .lo = b.mov(.f32, F(0)) });
    }
    // (the tail: the keys past the groups, in order)
    for (0..32) |i| {
        const tail = b.pand(b.icmp(.u32, .ge, U(@intCast(i)), R(b.shl(R(groups), 3))), b.icmp(.u32, .lt, U(@intCast(i)), R(n)));
        total = b.ddAdd(total, .{ .hi = b.sel(.f32, tail, R(ev[i]), F(0)), .lo = b.mov(.f32, F(0)) });
    }
    const inverse = b.ddRecip(total);
    const w = b.fmul(R(e), R(inverse));
    b.sts(R(b.shl(R(t), 2)), wbase, w, 1);
    b.barrier();
    // element t: ggml_vec_dot_f32(column, weights) for fewer than 32 keys:
    // (0 + 0) + (0 + 0), then fused products in key order
    const acc = b.mov(.f32, F(0));
    const kk = b.mov(.u32, U(0));
    b.if_(b.icmp(.u32, .ne, R(n), U(0)));
    b.loop();
    {
        const vrow = b.mul(R(b.add(R(b.mul(R(kk), R(kv_heads))), R(kvh))), U(hs * 4));
        const v = b.ld(VB, .f32, R(b.add(R(vrow), R(b.shl(R(t), 2)))), 0, 5);
        const wk = b.lds(.f32, R(b.shl(R(kk), 2)), wbase, 1);
        b.set(acc, .mov, .f32, R(b.fma(R(v), R(wk), R(acc))), NO, NO);
        b.set(kk, .iadd, .u32, R(kk), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(kk), R(n)));
    }
    b.endloop();
    b.endif();
    var out = acc;
    if (gated) {
        const g = b.ld(G, .f32, R(b.shl(R(b.add(R(b.mul(R(pos), R(heads))), R(h))), 2)), 0, 5);
        out = b.fmul(R(out), R(b.sigmoid(g)));
    }
    b.st(OUT, R(b.add(R(qrow), R(b.shl(R(t), 2)))), 0, 5, out);
    try k.finish();
    return k;
}

/// gate = silu(gate) * up elementwise with ggml's silu (x / (1 +
/// ggml_v_expf(0 - x))), as lfm3_audio_gen's FFN. Bindings: gate (updated),
/// up. Params: count. Groups (count / 64 rounded up).
pub fn gluGgml(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3a_glu", 64);
    var b = Builder.init(&k, caps);
    const GB = k.binding();
    const UB = k.binding();
    k.param_words = 1;
    const i = b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)));
    b.if_(b.icmp(.u32, .lt, R(i), R(b.param(0))));
    const off = b.shl(R(i), 2);
    const g = b.ld(GB, .f32, R(off), 0, 5);
    const silu = b.fdiv(R(g), R(b.fadd(F(1.0), R(expGgml(&b, b.fsub(F(0), R(g)))))));
    b.st(GB, R(off), 0, 5, b.fmul(R(silu), R(b.ld(UB, .f32, R(off), 0, 5))));
    b.endif();
    try k.finish();
    return k;
}

/// The depthformer's input rows: row `book` = the projected state's row +
/// the code's embedding (a Q8_0 row of the table, dequantized: d * q) or
/// the mask embedding when the code is -1. Bindings: projected (f32 [12][d]),
/// weights (the model: table and mask), out (f32 [12][d]). Params: d, the
/// table's offset, its row bytes, the vocabulary, the mask's offset, then
/// the twelve codes (i32 bits). Groups (d / 64 rounded up, 12).
pub fn depthInput(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3a_input", 64);
    var b = Builder.init(&k, caps);
    const P = k.binding();
    const WB = k.binding();
    const OUT = k.binding();
    k.param_words = 5 + 12;
    const e = b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)));
    const book = b.gid(1);
    const d = b.param(0);
    b.if_(b.icmp(.u32, .lt, R(e), R(d)));
    // the book's code: params 5 + book (selected: a param's word is static)
    var code = b.mov(.u32, R(b.param(5)));
    for (1..12) |i| code = b.sel(.u32, b.icmp(.u32, .eq, R(book), U(@intCast(i))), R(b.param(@intCast(5 + i))), R(code));
    const masked = b.icmp(.i32, .lt, R(code), I(0));
    const off = b.shl(R(b.add(R(b.mul(R(book), R(d))), R(e))), 2);
    const base = b.ld(P, .f32, R(off), 0, 5);
    const mask = b.ld(WB, .f32, R(b.add(R(b.param(4)), R(b.shl(R(e), 2)))), 0, 5);
    // the table row (book * vocabulary + code), block e / 32, quant e % 32
    const trow = b.add(R(b.mul(R(book), R(b.param(3)))), R(b.sel(.u32, masked, U(0), R(code))));
    const blk = b.add(R(b.add(R(b.param(1)), R(b.mul(R(trow), R(b.param(2)))))), R(b.mul(R(b.shr(R(e), 5)), U(Q8_0_BLOCK))));
    const dh = b.half(b.ld(WB, .u32, R(blk), 0, 4), false);
    const q = b.ld(WB, .i32, R(b.add(R(blk), R(b.add(R(b.band(R(e), U(31))), U(2))))), 0, 3);
    const emb = b.fmul(R(dh), R(b.cvt(.i32, .f32, .rne, R(q))));
    b.st(OUT, R(off), 0, 5, b.fadd(R(base), R(b.sel(.f32, masked, R(mask), R(emb)))));
    b.endif();
    try k.finish();
    return k;
}

/// out[t][i] += v[i] (a bias). Bindings: out, v. Params: width, v's
/// offset. Groups (width / 64 rounded up, T).
pub fn addBias(s: kir.Storage, caps: Caps) Error!kir.Kernel {
    var k = begin(s, "lfm3a_bias", 64);
    var b = Builder.init(&k, caps);
    const OUT = k.binding();
    const VB = k.binding();
    k.param_words = 2;
    const i = b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)));
    const width = b.param(0);
    b.if_(b.icmp(.u32, .lt, R(i), R(width)));
    const off = b.shl(R(b.add(R(b.mul(R(b.gid(1)), R(width))), R(i))), 2);
    const v = b.ld(VB, .f32, R(b.add(R(b.param(1)), R(b.shl(R(i), 2)))), 0, 5);
    b.st(OUT, R(off), 0, 5, b.fadd(R(b.ld(OUT, .f32, R(off), 0, 5)), R(v)));
    b.endif();
    try k.finish();
    return k;
}

// ── Host helpers ────────────────────────────────────────────────────────────

/// The cosines and sines prepare rotates by, for `tokens` positions from
/// `first_position`: exactly lfm3_executor.ropeNeox's angles and its f32
/// @cos and @sin. out[(t * half + lane) * 2] is the cosine, + 1 the sine.
pub fn ropeTable(out: []f32, first_position: usize, tokens: usize, head_size: usize, base: f32, factors: ?[]const f32) void {
    const half_size = head_size / 2;
    const exponent = -2.0 / @as(f64, @floatFromInt(head_size));
    const theta_scale: f32 = @floatCast(@exp(exponent * @log(@as(f64, base))));
    for (0..tokens) |t| {
        var theta: f32 = @floatFromInt(first_position + t);
        for (0..half_size) |lane| {
            const angle = if (factors) |divisors| theta / divisors[lane] else theta;
            out[(t * half_size + lane) * 2] = @cos(angle);
            out[(t * half_size + lane) * 2 + 1] = @sin(angle);
            theta *= theta_scale;
        }
    }
}

/// The host's twin of the kernels' exp (Builder.expCpu): compiler_rt's
/// expf (musl's), line for line, for tests and for hosts without it.
pub fn expRef(x_in: f32) f32 {
    const half = [_]f32{ 0.5, -0.5 };
    var x = x_in;
    var hx: u32 = @bitCast(x);
    const sign: i32 = @intCast(hx >> 31);
    hx &= 0x7FFFFFFF;
    if (std.math.isNan(x)) return x;
    if (hx >= 0x42AEAC50) {
        if (hx > 0x7F800000) return x;
        if (hx >= 0x42b17218 and sign == 0) return x * 0x1.0p127;
        if (sign != 0 and hx >= 0x42CFF1B5) return 0;
    }
    var k: i32 = undefined;
    var hi: f32 = undefined;
    var lo: f32 = undefined;
    if (hx > 0x3EB17218) {
        if (hx > 0x3F851592) {
            k = @intFromFloat(@as(f32, 1.4426950216e+0) * x + half[@intCast(sign)]);
        } else {
            k = 1 - sign - sign;
        }
        const fk: f32 = @floatFromInt(k);
        hi = x - fk * @as(f32, 6.9314575195e-1);
        lo = fk * @as(f32, 1.4286067653e-6);
        x = hi - lo;
    } else if (hx > 0x39000000) {
        k = 0;
        hi = x;
        lo = 0;
    } else {
        return 1 + x;
    }
    const xx = x * x;
    const c = x - xx * (@as(f32, 1.6666625440e-1) + xx * @as(f32, -2.7667332906e-3));
    const y = 1 + (x * c / (2 - c) - lo + hi);
    if (k == 0) return y;
    return std.math.scalbn(y, k);
}

// ── Tests (on the reference interpreter, against the CPU's kernels) ─────────

const quantized = @import("quantized_linear");
const interp = gpu.interp;

const TestRig = struct {
    var insts: [16384]kir.Inst = undefined;
    var tys: [16384]Ty = undefined;
    var work: [24 << 20]u8 align(64) = undefined;
    var a: [1 << 20]u8 align(16) = undefined;
    var b: [1 << 20]u8 align(16) = undefined;
    var c: [1 << 20]u8 align(16) = undefined;
    var d: [1 << 20]u8 align(16) = undefined;
    var e: [4 << 20]u8 align(16) = undefined;
    var f: [1 << 20]u8 align(16) = undefined;
    var g: [1 << 20]u8 align(16) = undefined;
    var x: [MAX_TOKENS * 7680]f32 = undefined;
    var q8k: [MAX_TOKENS * 30]quantized.Q8KBlock = undefined;
    var q80: [MAX_TOKENS * 240]quantized.Q80Block = undefined;
    var ccache: [2 * 2 * 4 * 1100 * HEAD_SIZE]u16 = undefined;
};

fn testStorage() kir.Storage {
    return .{ .insts = &TestRig.insts, .tys = &TestRig.tys };
}

fn runOn(k: *const kir.Kernel, caps: Caps, groups: [3]u32, bindings: []const []u8, params: []const u32) !interp.Stats {
    var w = gpu.Work.init(&TestRig.work);
    var trap: interp.Trap = .{};
    return interp.runKernel(k, caps, groups, bindings, params, &w, &trap) catch |e| {
        std.debug.print("{s}: {s}, trap {s} at {d} ({s}), group {any}, thread {d}, binding {d}, offset {d}\n", .{
            k.name, @errorName(e), @tagName(trap.what), trap.pc, if (trap.pc < k.n) @tagName(k.insts[trap.pc].op) else "-", trap.group, trap.thread, trap.binding, trap.offset,
        });
        return e;
    };
}

/// The emulated RTX (kir_sm120 in sm120_emu, its hazard checks on).
const Rtx = struct {
    const nvidia = @import("nvidia");
    var arena: [24 << 20]u8 align(4096) = undefined;
    var view: [24 << 20]u8 align(4096) = undefined;
    var emu_work: nvidia.sm120_emu.Work = undefined;
    var dev: gpu.nvidia_device.Emu = undefined;
    var code: [512 << 10]u8 align(16) = undefined;
    /// The generation the emulated card is (sm_75: a Turing one, the RTX
    /// 2080 Ti; its tests set it back).
    var sm: nvidia.chips.Sm = .sm_120;

    /// A fresh emulated RTX (its buffers are bump-allocated: one a run)
    fn device() gpu.Device {
        dev.init(&arena, &view, &emu_work);
        dev.setSm(sm);
        return dev.device();
    }
};

/// `k` once on the emulated RTX, `bindings` copied in and read back.
fn runOnRtx(k: *const kir.Kernel, groups: [3]u32, bindings: []const []u8, params: []const u32) !void {
    const d = Rtx.device();
    var cw = gpu.Work.init(&TestRig.work);
    const bin = try gpu.compile(k, d.caps, &cw, &Rtx.code);
    var loads: u32 = 0;
    for (k.insts[0..k.n]) |in| loads += @intFromBool(in.op == .ld);
    std.debug.print("  {s} on the emulated RTX: {d} instructions, {d} registers, {d} loads in KIR\n", .{ k.name, bin.extra[gpu.nvidia_device.kir_sm120.EXTRA_INSTRUCTIONS], bin.regs, loads });
    const prog = try d.load(&bin);
    defer d.unload(&prog);
    var bufs: [8]gpu.Buffer = undefined;
    for (bindings, 0..) |bytes, i| {
        bufs[i] = try d.alloc(std.mem.alignForward(u64, @max(bytes.len, 16), 16), .host);
        @memcpy(bufs[i].cpu[0..bytes.len], bytes);
        d.toDevice(bufs[i], 0, bufs[i].bytes);
    }
    defer for (bufs[0..bindings.len]) |b| d.free(b);
    const fence = try d.run(&.{.{ .prog = &prog, .groups = groups, .buffers = bufs[0..bindings.len], .params = params }});
    d.wait(fence, 60_000_000) catch |e| {
        var buf: [512]u8 = undefined;
        std.debug.print("emulated RTX, {s}: {s}: {s}\n", .{ k.name, @errorName(e), Rtx.dev.explain(&buf) });
        return e;
    };
    for (bindings, 0..) |bytes, i| {
        d.fromDevice(bufs[i], 0, bufs[i].bytes);
        @memcpy(bytes, bufs[i].cpu[0..bytes.len]);
    }
}

/// The emulated Adreno (kir_ir3 in the A7xx emulator).
const Adreno = struct {
    var arena: [24 << 20]u8 align(4096) = undefined;
    var view: [24 << 20]u8 align(4096) = undefined;
    var dev: gpu.adreno_device.Emu = undefined;
};

/// `k` once on a fresh emulated Adreno, `bindings` copied in and read back.
fn runOnAdreno(k: *const kir.Kernel, groups: [3]u32, bindings: []const []u8, params: []const u32) !void {
    Adreno.dev.init(&Adreno.arena, &Adreno.view);
    const d = Adreno.dev.device();
    var cw = gpu.Work.init(&TestRig.work);
    const bin = try gpu.compile(k, d.caps, &cw, &Rtx.code);
    const prog = try d.load(&bin);
    var bufs: [8]gpu.Buffer = undefined;
    for (bindings, 0..) |bytes, i| {
        bufs[i] = try d.alloc(@max(bytes.len, 4), .host);
        @memcpy(bufs[i].cpu[0..bytes.len], bytes);
        d.toDevice(bufs[i], 0, bytes.len);
    }
    const fence = try d.run(&.{.{ .prog = &prog, .groups = groups, .buffers = bufs[0..bindings.len], .params = params }});
    d.wait(fence, 60_000_000) catch |e| {
        std.debug.print("emulated Adreno, {s}: {s}\n", .{ k.name, @errorName(e) });
        return e;
    };
    for (bindings, 0..) |bytes, i| {
        d.fromDevice(bufs[i], 0, bytes.len);
        @memcpy(bytes, bufs[i].cpu[0..bytes.len]);
    }
}

fn lcg(seed: *u32) u32 {
    seed.* = seed.* *% 1664525 +% 1013904223;
    return seed.*;
}

fn unit(seed: *u32) f32 {
    return @as(f32, @floatFromInt(lcg(seed) >> 8)) / 16777216.0 - 0.5;
}

fn f32s(bytes: []u8) []f32 {
    return @alignCast(std.mem.bytesAsSlice(f32, bytes));
}

/// Q8_K blocks as the kernels' three arrays.
fn splitQ8K(blocks: []const quantized.Q8KBlock, aq: []u8, ad: []u8, as_: []u8) void {
    for (blocks, 0..) |blk, i| {
        @memcpy(aq[i * QK_K ..][0..QK_K], std.mem.asBytes(&blk.qs));
        @memcpy(ad[i * 4 ..][0..4], std.mem.asBytes(&blk.d));
        @memcpy(as_[i * 32 ..][0..32], std.mem.asBytes(&blk.bsums));
    }
}

fn caps32(fused: bool, subgroup: u32) Caps {
    var c = gpu.interp_caps;
    c.fused_fma = fused;
    c.mad = if (fused) .fused else .unfused;
    c.subgroup = subgroup;
    return c;
}

fn testMatrix(caps: Caps, lay: Layout, format: Format, tokens: u32, rows: u32, blocks: u32) !void {
    return testMatrixOn(.interp, caps, lay, format, tokens, rows, blocks);
}

/// The matrix kernel as the Legion's RTX runs it: kir_sm120's code in
/// sm120_emu, its hazard checks on.
fn testMatrixRtx(lay: Layout, format: Format, tokens: u32, rows: u32, blocks: u32) !void {
    return testMatrixOn(.rtx, gpu.nvidia_device.emuCapsFor(Rtx.sm), lay, format, tokens, rows, blocks);
}

/// The matrix kernel as the Surface's Adreno runs it: kir_ir3's code in
/// the emulated A7xx.
fn testMatrixAdreno(lay: Layout, format: Format, tokens: u32, rows: u32, blocks: u32) !void {
    return testMatrixOn(.adreno, gpu.adreno_device.emuCaps(Adreno.arena.len), lay, format, tokens, rows, blocks);
}

fn testMatrixOn(where: enum { interp, rtx, adreno }, caps: Caps, lay: Layout, format: Format, tokens: u32, rows: u32, blocks: u32) !void {
    const T = TestRig;
    const k_cols: u32 = blocks * (if (format == .q8_0) @as(u32, QK8_0) else QK_K);
    const block_bytes: u32 = switch (format) {
        .q4_k => Q4_K_BLOCK,
        .q6_k => Q6_K_BLOCK,
        .q8_0 => Q8_0_BLOCK,
    };
    const row_bytes = blocks * block_bytes;
    // (weights and results away from their bindings' starts: the offsets)
    const w_off: u32 = 48;
    const out_off: u32 = 32;
    const w = T.a[w_off..][0 .. rows * row_bytes];
    var seed: u32 = 99 + rows + blocks * 7 + tokens;
    for (w, 0..) |*byte, i| byte.* = @truncate(lcg(&seed) >> 13 ^ i);
    for (0..rows * blocks) |blk| {
        const base = blk * block_bytes;
        switch (format) {
            .q4_k => {
                std.mem.writeInt(u16, w[base..][0..2], @intCast(0x1400 + (lcg(&seed) >> 22)), .little);
                std.mem.writeInt(u16, w[base + 2 ..][0..2], @intCast(0x1400 + (lcg(&seed) >> 22)), .little);
            },
            .q6_k => std.mem.writeInt(u16, w[base + 208 ..][0..2], @intCast(0x1400 + (lcg(&seed) >> 22)), .little),
            .q8_0 => {
                const sign: u32 = (lcg(&seed) >> 7) & 1;
                std.mem.writeInt(u16, w[base..][0..2], @intCast((0x1400 + (lcg(&seed) >> 22)) | (sign << 15)), .little);
                for (w[base + 2 .. base + 34]) |*q| q.* = @bitCast(@as(i8, @intCast(@as(i32, @intCast((lcg(&seed) >> 8) % 255)) - 127)));
            },
        }
    }
    const x = &T.x;
    for (x[0 .. tokens * k_cols]) |*v| v.* = unit(&seed) * 3.0;
    const q8k = &T.q8k;
    const q80 = &T.q80;
    if (format == .q8_0) {
        try quantized.quantizeQ80(x[0 .. tokens * k_cols], q80[0 .. tokens * blocks]);
        for (q80[0 .. tokens * blocks], 0..) |blk, i| {
            @memcpy(T.b[i * QK8_0 ..][0..QK8_0], std.mem.asBytes(&blk.qs));
            @memcpy(T.c[i * 4 ..][0..4], std.mem.asBytes(&blk.d));
        }
    } else {
        try quantized.quantizeQ8K(x[0 .. tokens * k_cols], q8k[0 .. tokens * blocks]);
        splitQ8K(q8k[0 .. tokens * blocks], &T.b, &T.c, &T.d);
    }
    var k = try matrixWith(testStorage(), caps, lay, format, tokens);
    const p = MatrixParams{ .row_bytes = row_bytes, .blocks = blocks, .rows = rows, .out_stride = rows * 4, .weights = w_off, .out = out_off };
    const bindings = [_][]u8{ T.a[0 .. w_off + rows * row_bytes], T.b[0 .. tokens * k_cols], T.c[0 .. tokens * blocks * 4], T.d[0 .. tokens * blocks * 32 + 4], T.e[0 .. out_off + tokens * rows * 4] };
    if (where != .interp) std.debug.print("{s} lanes {d} unroll {d} slots {d} x{d}, {d} rows of {d} blocks:\n", .{ @tagName(format), lay.lanes, lay.unroll, lay.slots, tokens, rows, blocks });
    switch (where) {
        .interp => _ = try runOn(&k, caps, matrixGroupsWith(lay, rows), &bindings, &p.words(format)),
        .rtx => try runOnRtx(&k, matrixGroupsWith(lay, rows), &bindings, &p.words(format)),
        .adreno => try runOnAdreno(&k, matrixGroupsWith(lay, rows), &bindings, &p.words(format)),
    }
    const got = f32s(T.e[out_off..][0 .. tokens * rows * 4]);
    var mismatches: usize = 0;
    for (0..rows) |row| {
        const wrow = w[row * row_bytes ..][0..row_bytes];
        for (0..tokens) |t| {
            const want = switch (format) {
                .q4_k => quantized.dotQ4KQ8KTile(1, wrow, .{q8k[t * blocks ..].ptr}, blocks)[0],
                .q6_k => quantized.dotQ6KQ8KTile(1, wrow, .{q8k[t * blocks ..].ptr}, blocks)[0],
                .q8_0 => quantized.dotQ80Q80Tile(1, wrow, .{q80[t * blocks ..].ptr}, blocks)[0],
            };
            const g = got[t * rows + row];
            if (@as(u32, @bitCast(g)) != @as(u32, @bitCast(want))) {
                if (mismatches < 5) std.debug.print("{s} lanes {d} unroll {d} slots {d} x{d}: row {d} token {d}: {e} want {e}\n", .{ @tagName(format), lay.lanes, lay.unroll, lay.slots, tokens, row, t, g, want });
                mismatches += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), mismatches);
}

test "Q4_K x Q8_K: the CPU's bits, every layout, 1 to 8 tokens, rows not in whole groups" {
    for ([_]u32{ 1, 2, 4 }) |lanes| {
        try testMatrix(caps32(true, 32), .{ .lanes = lanes }, .q4_k, 1, 21, 3);
        try testMatrix(caps32(false, 64), .{ .lanes = lanes }, .q4_k, 3, 16, 2);
        // two and four blocks an iteration (block counts their multiples)
        try testMatrix(caps32(true, 32), .{ .lanes = lanes, .unroll = 2 }, .q4_k, 1, 21, 6);
        try testMatrix(caps32(false, 64), .{ .lanes = lanes, .unroll = 4 }, .q4_k, 2, 13, 8);
        // and not: the last iteration moved back (30 blocks, 4 or 3 an iteration)
        try testMatrix(caps32(true, 32), .{ .lanes = lanes, .unroll = 4 }, .q4_k, 1, 13, 30);
        try testMatrix(caps32(false, 32), .{ .lanes = lanes, .unroll = 3 }, .q4_k, 1, 9, 7);
        // blocks side by side: 2 or 4 slots, alone and with unroll
        try testMatrix(caps32(true, 32), .{ .lanes = lanes, .slots = 2 }, .q4_k, 1, 21, 3);
        try testMatrix(caps32(false, 32), .{ .lanes = lanes, .slots = 4, .unroll = 2 }, .q4_k, 2, 11, 30);
    }
    // the widest rows: 16 slots of two threads, 8 of four
    try testMatrix(caps32(true, 32), .{ .lanes = 4, .slots = 16 }, .q4_k, 1, 5, 30);
    try testMatrix(caps32(false, 32), .{ .lanes = 2, .slots = 8 }, .q4_k, 3, 6, 8);
    try testMatrix(caps32(true, 32), .{ .lanes = 4 }, .q4_k, 8, 40, 2);
    try testMatrix(caps32(true, 128), .{ .lanes = 1 }, .q4_k, 5, 8, 30);
}

test "Q6_K x Q8_K: the CPU's bits, odd blocks two bytes off, odd block counts" {
    for ([_]u32{ 1, 2, 4 }) |lanes| {
        try testMatrix(caps32(true, 32), .{ .lanes = lanes }, .q6_k, 1, 21, 3);
        try testMatrix(caps32(false, 64), .{ .lanes = lanes }, .q6_k, 2, 9, 30);
        // two and four blocks an iteration (block counts their multiples)
        try testMatrix(caps32(true, 32), .{ .lanes = lanes, .unroll = 2 }, .q6_k, 1, 21, 30);
        try testMatrix(caps32(false, 64), .{ .lanes = lanes, .unroll = 4 }, .q6_k, 1, 9, 8);
        // and not: the last iteration moved back (30 blocks, 4 or 3 an iteration)
        try testMatrix(caps32(true, 32), .{ .lanes = lanes, .unroll = 4 }, .q6_k, 1, 13, 30);
        try testMatrix(caps32(false, 32), .{ .lanes = lanes, .unroll = 3 }, .q6_k, 2, 9, 7);
        // blocks side by side: 2 or 4 slots, alone and with unroll
        try testMatrix(caps32(true, 32), .{ .lanes = lanes, .slots = 2 }, .q6_k, 1, 21, 3);
        try testMatrix(caps32(false, 32), .{ .lanes = lanes, .slots = 4, .unroll = 2 }, .q6_k, 1, 11, 30);
    }
    // the widest rows: 16 slots of two threads, 8 of four
    try testMatrix(caps32(true, 32), .{ .lanes = 4, .slots = 16 }, .q6_k, 1, 5, 30);
    try testMatrix(caps32(false, 32), .{ .lanes = 2, .slots = 8 }, .q6_k, 2, 6, 8);
    try testMatrix(caps32(true, 32), .{ .lanes = 4 }, .q6_k, 8, 33, 1);
}

test "Q4_K and Q6_K on the emulated RTX (kir_sm120 in sm120_emu): the CPU's bits in every kind of layout" {
    // (the default, unroll with the last iteration moved back, slots, both)
    for ([_]Format{ .q4_k, .q6_k }) |f| {
        try testMatrixRtx(.{ .lanes = 4 }, f, 1, 21, 3);
        try testMatrixRtx(.{ .lanes = 4, .unroll = 4 }, f, 1, 13, 30);
        try testMatrixRtx(.{ .lanes = 1, .slots = 4 }, f, 1, 9, 30);
        try testMatrixRtx(.{ .lanes = 2, .slots = 8, .unroll = 2 }, f, 1, 7, 30);
        try testMatrixRtx(.{ .lanes = 4, .slots = 2, .unroll = 2 }, f, 2, 37, 8);
    }
}

test "Q4_K and Q6_K on the emulated RTX 2080 Ti (kir_sm120 for sm_75; sm120_emu as a Turing card): the CPU's bits in every kind of layout" {
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    try std.testing.expectEqual(gpu.Target.sm_75, gpu.nvidia_device.emuCapsFor(Rtx.sm).target);
    for ([_]Format{ .q4_k, .q6_k }) |f| {
        try testMatrixRtx(.{ .lanes = 4 }, f, 1, 21, 3);
        try testMatrixRtx(.{ .lanes = 4, .unroll = 4 }, f, 1, 13, 30);
        try testMatrixRtx(.{ .lanes = 1, .slots = 4 }, f, 1, 9, 30);
        try testMatrixRtx(.{ .lanes = 2, .slots = 8, .unroll = 2 }, f, 1, 7, 30);
        try testMatrixRtx(.{ .lanes = 4, .slots = 2, .unroll = 2 }, f, 2, 37, 8);
        // (lfm3_any's narrow passes: one lane, two slots, 3 and 8 tokens)
        try testMatrixRtx(.{ .lanes = 1, .slots = 2 }, f, 3, 21, 30);
        try testMatrixRtx(.{ .lanes = 1, .slots = 2 }, f, 8, 13, 8);
        // (its tuner's wide workgroups: 256 threads, rows not in whole groups)
        try testMatrixRtx(.{ .lanes = 1, .slots = 2, .threads = 256 }, f, 1, 37, 30);
        try testMatrixRtx(.{ .lanes = 2, .slots = 4, .threads = 256 }, f, 1, 21, 8);
    }
}

test "Q4_K and Q6_K on the emulated Adreno (kir_ir3 in the A7xx emulator): the CPU's bits in its layout" {
    for ([_]Format{ .q4_k, .q6_k }) |f| {
        try testMatrixAdreno(.{ .lanes = 1 }, f, 1, 21, 3);
        try testMatrixAdreno(.{ .lanes = 1, .unroll = 2 }, f, 2, 9, 7);
    }
}

test "Q8_0 x Q8_0: the CPU's fused bits, ffma where the GPU fuses, the exact emulation where not" {
    for ([_]u32{ 1, 4 }) |lanes| {
        try testMatrix(caps32(true, 32), .{ .lanes = lanes }, .q8_0, 1, 21, 37);
        try testMatrix(caps32(false, 32), .{ .lanes = lanes }, .q8_0, 8, 16, 24);
        // blocks side by side, unrolled, the last iteration moved back
        try testMatrix(caps32(true, 32), .{ .lanes = lanes, .unroll = 2 }, .q8_0, 3, 13, 7);
        try testMatrix(caps32(false, 32), .{ .lanes = lanes, .slots = 2 }, .q8_0, 2, 11, 9);
    }
    // the voice parts' wide layout, and its widest kin
    try testMatrix(caps32(true, 32), Layout.wide(caps32(true, 32)), .q8_0, 8, 9, 32);
    try testMatrix(caps32(false, 32), Layout.wide(caps32(false, 32)), .q8_0, 4, 7, 37);
    try testMatrix(caps32(true, 32), .{ .lanes = 4, .slots = 16, .unroll = 2 }, .q8_0, 5, 6, 88);
    try testMatrix(caps32(true, 64), .{ .lanes = 1, .slots = 4, .unroll = 4 }, .q8_0, 8, 5, 30);
}

test "Q8_0 on the emulated RTX (kir_sm120 in sm120_emu): the CPU's bits in the wide layout" {
    try testMatrixRtx(.{ .lanes = 4 }, .q8_0, 1, 21, 3);
    try testMatrixRtx(.{ .lanes = 4, .slots = 8, .unroll = 2 }, .q8_0, 8, 9, 32);
    try testMatrixRtx(.{ .lanes = 4, .slots = 4, .unroll = 4 }, .q8_0, 3, 7, 37);
}

/// The tiled tests' activations: up to TILED_TEST_TOKENS tokens of 30 blocks.
const TILED_TEST_TOKENS = 72;
const TiledRig = struct {
    var x: [TILED_TEST_TOKENS * 7680]f32 = undefined;
    var q8k: [TILED_TEST_TOKENS * 30]quantized.Q8KBlock = undefined;
};

/// A tiled kernel against the CPU's dots: `tokens` tokens (any number:
/// several token tiles, the last part full), `rows` rows of `blocks` blocks
/// (rows not in whole tiles), every result the CPU's bits.
fn testTiledOn(where: Where2, caps: Caps, format: Format, groups: u32, tokens: u32, rows: u32, blocks: u32) !void {
    return testTiledWith(where, caps, format, groups, tokens, rows, blocks, false, false);
}

/// The tensor-core kernel (matrixMma) as testTiledOn tests the tiled one.
fn testMmaOn(where: Where2, caps: Caps, format: Format, tokens: u32, rows: u32, blocks: u32, extreme: bool) !void {
    return testTiledWith(where, caps, format, MAX_TILE_GROUPS, tokens, rows, blocks, extreme, true);
}

const Where2 = enum { interp, rtx };

/// `extreme`: every quant, scale and minimum at its largest (Q6_K's scales
/// -128), every activation +-127: the integer sums at their bounds (Q4_K's
/// lane sums 3840480 and minimums 256032, under smallF32's 2^22). `mma`:
/// matrixMma's kernel instead of matrixTiled's.
fn testTiledWith(where: Where2, caps: Caps, format: Format, groups: u32, tokens: u32, rows: u32, blocks: u32, extreme: bool, mma: bool) !void {
    const T = TestRig;
    const k_cols: u32 = blocks * QK_K;
    const block_bytes = blockBytes(format);
    const row_bytes = blocks * block_bytes;
    const w_off: u32 = 48;
    const out_off: u32 = 32;
    const w = T.a[w_off..][0 .. rows * row_bytes];
    var seed: u32 = 77 + rows * 3 + blocks * 7 + tokens + groups;
    for (w, 0..) |*byte, i| byte.* = if (extreme) 0xff else @truncate(lcg(&seed) >> 13 ^ i);
    for (0..rows * blocks) |blk| {
        const base = blk * block_bytes;
        switch (format) {
            .q4_k => {
                std.mem.writeInt(u16, w[base..][0..2], @intCast(0x1400 + (lcg(&seed) >> 22)), .little);
                std.mem.writeInt(u16, w[base + 2 ..][0..2], @intCast(0x1400 + (lcg(&seed) >> 22)), .little);
            },
            .q6_k => {
                if (extreme) @memset(w[base + 192 ..][0..16], 0x80);
                std.mem.writeInt(u16, w[base + 208 ..][0..2], @intCast(0x1400 + (lcg(&seed) >> 22)), .little);
            },
            .q8_0 => unreachable,
        }
    }
    const x = TiledRig.x[0 .. tokens * k_cols];
    for (x, 0..) |*v, i| v.* = if (extreme) (if ((i / k_cols) % 2 == 0) 1.0 else -1.0) else unit(&seed) * 3.0;
    const q8k = TiledRig.q8k[0 .. tokens * blocks];
    try quantized.quantizeQ8K(x, q8k);
    splitQ8K(q8k, &T.b, &T.c, &T.d);
    @memset(T.e[0 .. out_off + tokens * rows * 4], 0xa5);
    var k = if (mma) try matrixMma(testStorage(), caps, format) else try matrixTiled(testStorage(), caps, format, groups);
    const p = TiledParams{ .m = .{ .row_bytes = row_bytes, .blocks = blocks, .rows = rows, .out_stride = rows * 4, .weights = w_off, .out = out_off }, .tokens = tokens };
    const bindings = [_][]u8{ T.a[0 .. w_off + rows * row_bytes], T.b[0 .. tokens * k_cols], T.c[0 .. tokens * blocks * 4], T.d[0 .. tokens * blocks * 32 + 4], T.e[0 .. out_off + tokens * rows * 4] };
    const grid = tiledGroups(groups, rows, tokens);
    if (where != .interp) std.debug.print("{s} {s}, {d} token groups, x{d}, {d} rows of {d} blocks:\n", .{ @tagName(format), if (mma) "mma" else "tiled", groups, tokens, rows, blocks });
    switch (where) {
        .interp => _ = try runOn(&k, caps, grid, &bindings, &p.words()),
        .rtx => try runOnRtx(&k, grid, &bindings, &p.words()),
    }
    const got = f32s(T.e[out_off..][0 .. tokens * rows * 4]);
    var mismatches: usize = 0;
    for (0..rows) |row| {
        const wrow = w[row * row_bytes ..][0..row_bytes];
        for (0..tokens) |t| {
            const want = switch (format) {
                .q4_k => quantized.dotQ4KQ8KTile(1, wrow, .{q8k[t * blocks ..].ptr}, blocks)[0],
                .q6_k => quantized.dotQ6KQ8KTile(1, wrow, .{q8k[t * blocks ..].ptr}, blocks)[0],
                .q8_0 => unreachable,
            };
            const g = got[t * rows + row];
            if (@as(u32, @bitCast(g)) != @as(u32, @bitCast(want))) {
                if (mismatches < 5) std.debug.print("{s} tiled x{d} ({d} groups): row {d} token {d}: {e} want {e}\n", .{ @tagName(format), tokens, groups, row, t, g, want });
                mismatches += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), mismatches);
}

test "tiled Q4_K and Q6_K x Q8_K: the CPU's bits, any tokens and rows, odd blocks two bytes off" {
    for ([_]Format{ .q4_k, .q6_k }) |f| {
        // several token tiles, the last part full; rows not in whole tiles
        try testTiledOn(.interp, caps32(true, 32), f, 4, 40, 70, 3);
        // odd block counts (Q6_K rows two bytes off by turns), 30 blocks
        try testTiledOn(.interp, caps32(false, 32), f, 2, 13, 33, 7);
        try testTiledOn(.interp, caps32(true, 32), f, 1, 5, 20, 30);
        // one token, one row
        try testTiledOn(.interp, caps32(true, 32), f, 4, 1, 1, 2);
        try testTiledOn(.interp, caps32(true, 64), f, 4, 64, 32, 1);
        // the integer sums at their bounds
        try testTiledWith(.interp, caps32(true, 32), f, 4, 6, 9, 3, true, false);
    }
}

test "tensor-core (mma) Q4_K and Q6_K x Q8_K: the CPU's bits, any tokens and rows, odd blocks two bytes off, the sums at their bounds" {
    for ([_]Format{ .q4_k, .q6_k }) |f| {
        try testMmaOn(.interp, caps32(true, 32), f, 40, 70, 3, false);
        try testMmaOn(.interp, caps32(false, 32), f, 13, 33, 7, false);
        try testMmaOn(.interp, caps32(true, 32), f, 1, 1, 2, false);
        try testMmaOn(.interp, caps32(true, 32), f, 64, 32, 30, false);
        // (Q6_K's: quants 63, scales -128, |I| 32772096: past 2^24, so its
        // conversion rounds, as the CPU's does)
        try testMmaOn(.interp, caps32(true, 32), f, 6, 9, 3, true);
    }
    // (no mma: refused, the tiled kernel is the caller's)
    var c = caps32(true, 32);
    c.mma = false;
    try std.testing.expectError(error.Unsupported, matrixMma(testStorage(), c, .q4_k));
    try std.testing.expectError(error.Unsupported, matrixMma(testStorage(), c, .q6_k));
    try std.testing.expectError(error.Unsupported, matrixMma(testStorage(), caps32(true, 32), .q8_0));
}

test "tensor-core (mma) Q4_K and Q6_K on the emulated RTX 2080 Ti (IMMA.8816 in sm120_emu): the CPU's bits" {
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    const caps = gpu.nvidia_device.emuCapsFor(.sm_75);
    for ([_]Format{ .q4_k, .q6_k }) |f| {
        try testMmaOn(.rtx, caps, f, 37, 40, 3, false);
        try testMmaOn(.rtx, caps, f, 9, 35, 7, true);
    }
}

test "tiled Q4_K and Q6_K on the emulated RTX 2080 Ti and RTX 5070: the CPU's bits" {
    defer Rtx.sm = .sm_120;
    for ([_]nvidia_chips_sm{ .sm_75, .sm_120 }) |sm| {
        Rtx.sm = sm;
        const caps = gpu.nvidia_device.emuCapsFor(sm);
        // (the variants lfm3_any builds there: 32 tokens a group, and 16
        // for Q4_K; Q6_K's of 16 or 8 hold too many registers for the RTX)
        for ([_]Format{ .q4_k, .q6_k }) |f| try testTiledOn(.rtx, caps, f, 4, 37, 40, 3);
        try testTiledOn(.rtx, caps, .q4_k, 2, 9, 35, 7);
        try testTiledOn(.rtx, caps, .q6_k, 4, 9, 35, 7);
    }
}
const nvidia_chips_sm = @import("nvidia").chips.Sm;

fn quantInput(x: []f32, seed: *u32) void {
    for (x, 0..) |*v, i| {
        v.* = unit(seed) * 6.0;
        // a block of zeros, ties of magnitude of either sign
        if (i / QK_K == 3) v.* = 0;
        if (i % 997 == 5) v.* = 9.0;
        if (i % 997 == 9) v.* = -9.0;
        if (i % 331 == 7) v.* = -9.0;
    }
}

fn expectQ8K(cpu: []const quantized.Q8KBlock, aq: []const u8, ad: []const u8, as_: []const u8) !void {
    for (cpu, 0..) |blk, i| {
        const d: f32 = @bitCast(std.mem.readInt(u32, ad[i * 4 ..][0..4], .little));
        if (@as(u32, @bitCast(blk.d)) != @as(u32, @bitCast(d))) {
            std.debug.print("block {d}: d {e} want {e}\n", .{ i, d, blk.d });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&blk.qs), aq[i * QK_K ..][0..QK_K]);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&blk.bsums), as_[i * 32 ..][0..32]);
    }
}

test "fma: the emulation where the GPU does not fuse is the CPU's @mulAdd, on 4 million triples" {
    const T = TestRig;
    const caps = caps32(false, 32);
    var k = begin(testStorage(), "fma", 64);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const Y = k.binding();
    const ix4 = b.shl(R(b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)))), 2);
    const o12 = b.mul(R(ix4), U(3));
    const r = b.fma(R(b.ld(X, .f32, R(o12), 0, 5)), R(b.ld(X, .f32, R(o12), 4, 5)), R(b.ld(X, .f32, R(o12), 8, 5)));
    b.st(Y, R(ix4), 0, 5, r);
    try k.finish();
    const n = 1 << 16;
    const xs = f32s(T.a[0 .. 3 * n * 4]);
    const ys = f32s(T.b[0 .. n * 4]);
    var seed: u32 = 12;
    var mismatches: usize = 0;
    for (0..64) |round| {
        for (0..n) |i| {
            // products near the addend (cancellation), moderate exponents
            const a = unit(&seed) * @as(f32, @floatFromInt(1 + (lcg(&seed) >> 20)));
            const c2 = unit(&seed) * 3;
            xs[3 * i] = a;
            xs[3 * i + 1] = c2;
            xs[3 * i + 2] = if (round % 2 == 0) -(a * c2) * (1 + unit(&seed) * 1e-6) else unit(&seed) * 100;
        }
        _ = try runOn(&k, caps, .{ n / 64, 1, 1 }, &.{ T.a[0 .. 3 * n * 4], T.b[0 .. n * 4] }, &.{});
        for (0..n) |i| {
            const want = @mulAdd(f32, xs[3 * i], xs[3 * i + 1], xs[3 * i + 2]);
            if (@as(u32, @bitCast(want)) != @as(u32, @bitCast(ys[i]))) {
                if (mismatches < 4) std.debug.print("fma({e}, {e}, {e}) = {e}, want {e}\n", .{ xs[3 * i], xs[3 * i + 1], xs[3 * i + 2], ys[i], want });
                mismatches += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), mismatches);
}

test "Q8_K quantization: quantizeQ8K's bits (a zero block, magnitude ties), any subgroup" {
    const T = TestRig;
    for ([_]u32{ 8, 32, 64 }) |sg| {
        var caps = caps32(false, sg);
        // (groups of 64 on the narrow one: two blocks a workgroup)
        if (sg == 8) caps.max_group = 64;
        const tokens = 3;
        const k_cols = 7680;
        const blocks = k_cols / QK_K;
        var seed: u32 = 5;
        const x = f32s(T.a[64..][0 .. tokens * k_cols * 4]);
        quantInput(x, &seed);
        var k = try quant(testStorage(), caps, .plain);
        _ = try runOn(&k, caps, quantGroups(caps, .plain, k_cols, tokens), &.{ T.a[0 .. 64 + tokens * k_cols * 4], T.a[0..16], T.a[0..16], T.b[0 .. tokens * k_cols], T.c[0 .. tokens * blocks * 4], T.d[0 .. tokens * blocks * 32] }, &quantParams(k_cols, 0, 64, 0, 0));
        var cpu: [tokens * blocks]quantized.Q8KBlock = undefined;
        try quantized.quantizeQ8K(x, &cpu);
        try expectQ8K(&cpu, &T.b, &T.c, &T.d);
    }
}

/// lfm3_executor's rmsNormRow.
fn rmsNormRow(input: []const f32, weight: []const f32, output: []f32, epsilon: f32) void {
    var squares: f64 = 0;
    for (input) |value| squares += @as(f64, value) * value;
    const mean: f32 = @floatCast(squares / @as(f64, @floatFromInt(input.len)));
    const inverse = 1.0 / @sqrt(mean + epsilon);
    for (input, weight, output[0..input.len]) |value, scale, *destination| destination.* = value * inverse * scale;
}

test "RMSNorm then Q8_K: the CPU's normalized rows (its f64 sums met by double-f32), then quantizeQ8K's bits" {
    const T = TestRig;
    for ([_]u32{ 8, 32, 128 }) |sg| for ([_]bool{ false, true }) |fused| {
        var caps = caps32(fused, sg);
        if (sg == 8 and fused) caps.max_group = 64;
        const tokens = 4;
        const k_cols = 2048 + 256;
        const blocks = k_cols / QK_K;
        var seed: u32 = 17 + sg;
        const x = f32s(T.a[0 .. tokens * k_cols * 4]);
        quantInput(x, &seed);
        const wv = f32s(T.e[32..][0 .. k_cols * 4]);
        for (wv) |*v| v.* = 0.5 + unit(&seed) + 0.5;
        var k = try quant(testStorage(), caps, .norm);
        _ = try runOn(&k, caps, quantGroups(caps, .norm, k_cols, tokens), &.{ T.a[0 .. tokens * k_cols * 4], T.e[0 .. 32 + k_cols * 4], T.f[0 .. 16 + tokens * k_cols * 4], T.b[0 .. tokens * k_cols], T.c[0 .. tokens * blocks * 4], T.d[0 .. tokens * blocks * 32] }, &quantParams(k_cols, 1e-5, 0, 32, 16));
        const y = f32s(T.f[16..][0 .. tokens * k_cols * 4]);
        var want: [tokens * k_cols]f32 = undefined;
        var mismatches: usize = 0;
        for (0..tokens) |t| {
            rmsNormRow(x[t * k_cols ..][0..k_cols], wv, want[t * k_cols ..][0..k_cols], 1e-5);
            // (the zero block's row: the CPU's too)
        }
        for (want, y) |a, b| {
            if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b))) mismatches += 1;
        }
        if (mismatches != 0) std.debug.print("norm: {d} of {d} values differ from the CPU's\n", .{ mismatches, want.len });
        try std.testing.expectEqual(@as(usize, 0), mismatches);
        var cpu: [tokens * blocks]quantized.Q8KBlock = undefined;
        try quantized.quantizeQ8K(y, &cpu);
        try expectQ8K(&cpu, &T.b, &T.c, &T.d);
    };
}

test "exp: the CPU's @exp is compiler_rt's expf (expRef's bits); the kernels' too, so SwiGLU then Q8_K exact" {
    // the host twin against the CPU's @exp, everywhere it matters
    var mismatches: usize = 0;
    var x: f32 = -110.0;
    while (x < 92.0) : (x += 0.000731) {
        if (@as(u32, @bitCast(expRef(x))) != @as(u32, @bitCast(@exp(x)))) mismatches += 1;
    }
    var sweep: u32 = 1;
    for (0..2_000_000) |_| {
        const bits = (lcg(&sweep) & 0x7fffffff) % 0x42d00000 | (lcg(&sweep) & 0x80000000);
        const v: f32 = @bitCast(bits);
        if (@as(u32, @bitCast(expRef(v))) != @as(u32, @bitCast(@exp(v)))) mismatches += 1;
    }
    if (mismatches != 0) std.debug.print("expRef differs from @exp {d} times\n", .{mismatches});
    try std.testing.expectEqual(@as(usize, 0), mismatches);
    // SwiGLU in the kernel against the CPU's formula
    const T = TestRig;
    const caps = caps32(false, 32);
    const tokens = 2;
    const k_cols = 1024 + 512;
    const blocks = k_cols / QK_K;
    var seed: u32 = 23;
    const g = f32s(T.a[0 .. tokens * k_cols * 4]);
    const u = f32s(T.e[0 .. tokens * k_cols * 4]);
    for (g, u, 0..) |*gv, *uv, i| {
        gv.* = unit(&seed) * 24.0;
        uv.* = unit(&seed) * 4.0;
        if (i == 77) gv.* = -95.0;
        if (i == 78) gv.* = 90.0;
    }
    var k = try quant(testStorage(), caps, .swiglu);
    _ = try runOn(&k, caps, quantGroups(caps, .swiglu, k_cols, tokens), &.{ T.a[0 .. tokens * k_cols * 4], T.e[0 .. tokens * k_cols * 4], T.a[0..16], T.b[0 .. tokens * k_cols], T.c[0 .. tokens * blocks * 4], T.d[0 .. tokens * blocks * 32] }, &quantParams(k_cols, 0, 0, 0, 0));
    var v: [tokens * k_cols]f32 = undefined;
    for (&v, g, u) |*o, gv, uv| o.* = (gv / (1.0 + @exp(-gv))) * uv;
    var cpu: [tokens * blocks]quantized.Q8KBlock = undefined;
    try quantized.quantizeQ8K(&v, &cpu);
    try expectQ8K(&cpu, &T.b, &T.c, &T.d);
}

test "expCpu in KIR: expRef's bits on 4 million arguments, specials included" {
    const T = TestRig;
    const caps = caps32(false, 32);
    var k = begin(testStorage(), "exp", 64);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const Y = k.binding();
    const off = b.shl(R(b.add(R(b.shl(R(b.gid(0)), 6)), R(b.tid(0)))), 2);
    b.st(Y, R(off), 0, 5, b.expCpu(b.ld(X, .f32, R(off), 0, 5)));
    try k.finish();
    const n = 1 << 18;
    const xs = f32s(T.a[0 .. n * 4]);
    const ys = f32s(T.b[0 .. n * 4]);
    var seed: u32 = 3;
    for (0..16) |round| {
        for (xs, 0..) |*v, i| {
            const bits = if (round < 12) ((lcg(&seed) & 0x7fffffff) % 0x42d80000) | (lcg(&seed) & 0x80000000) else lcg(&seed);
            v.* = @bitCast(bits);
            if (round == 15 and i < 8) v.* = ([8]f32{ 0, -0.0, std.math.inf(f32), -std.math.inf(f32), 88.72, -103.98, 1e-30, std.math.nan(f32) })[i];
        }
        _ = try runOn(&k, caps, .{ n / 64, 1, 1 }, &.{ T.a[0 .. n * 4], T.b[0 .. n * 4] }, &.{});
        for (xs, ys) |v, got| {
            const want = expRef(v);
            if (std.math.isNan(want)) {
                try std.testing.expect(std.math.isNan(got));
                continue;
            }
            if (@as(u32, @bitCast(want)) != @as(u32, @bitCast(got))) {
                std.debug.print("exp({e}) = {e}, want {e}\n", .{ v, got, want });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "Q8_0 quantization: quantizeQ80's bits (a zero block, ties, a last partial group)" {
    const T = TestRig;
    const caps = caps32(false, 32);
    const tokens = 3;
    const k_cols = 32 * 37;
    const blocks = k_cols / QK8_0;
    var seed: u32 = 11;
    const x = f32s(T.a[16..][0 .. tokens * k_cols * 4]);
    for (x, 0..) |*v, i| {
        v.* = unit(&seed) * 6.0;
        if (i / QK8_0 == 2) v.* = 0;
        if (i % 331 == 5) v.* = 9.0;
        if (i % 331 == 9) v.* = -9.0;
        if (i % 331 == 13) v.* = 9.0 * 2.5 / 127.0;
    }
    var k = try q80Quant(testStorage(), caps);
    _ = try runOn(&k, caps, q80Groups(k_cols, tokens), &.{ T.a[0 .. 16 + tokens * k_cols * 4], T.b[0 .. tokens * k_cols], T.c[0 .. tokens * blocks * 4] }, &.{ k_cols, blocks, 16 });
    var cpu: [tokens * blocks]quantized.Q80Block = undefined;
    try quantized.quantizeQ80(x, &cpu);
    for (cpu, 0..) |blk, i| {
        const d: f32 = @bitCast(std.mem.readInt(u32, T.c[i * 4 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, @bitCast(blk.d)), @as(u32, @bitCast(d)));
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&blk.qs), T.b[i * QK8_0 ..][0..QK8_0]);
    }
}

test "residual: hidden += rmsnorm(block) * w, and += block, the CPU's bits" {
    const T = TestRig;
    for ([_]bool{ true, false }) |postnorm| {
        const caps = caps32(true, 32);
        const tokens = 3;
        const width = 1024 + 256;
        var seed: u32 = 31;
        const hid = f32s(T.a[0 .. tokens * width * 4]);
        const blk = f32s(T.b[0 .. tokens * width * 4]);
        const wv = f32s(T.c[64..][0 .. width * 4]);
        for (hid) |*v| v.* = unit(&seed) * 8;
        for (blk) |*v| v.* = unit(&seed) * 3;
        for (wv) |*v| v.* = 0.75 + unit(&seed);
        var want: [tokens * width]f32 = undefined;
        for (0..tokens) |t| {
            var row: [width]f32 = undefined;
            @memcpy(&row, blk[t * width ..][0..width]);
            if (postnorm) rmsNormRow(&row, wv, &row, 1e-5);
            for (want[t * width ..][0..width], hid[t * width ..][0..width], row) |*o, h, r| o.* = h + r;
        }
        var k = try residual(testStorage(), caps, postnorm);
        _ = try runOn(&k, caps, .{ 1, tokens, 1 }, &.{ T.a[0 .. tokens * width * 4], T.b[0 .. tokens * width * 4], T.c[0 .. 64 + width * 4] }, &.{ width, @as(u32, @bitCast(@as(f32, 1e-5))), 64 });
        for (want, hid) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
    }
}

test "residual then norm+quant in one kernel: the two kernels' bits (hidden, normalized rows, Q8_K)" {
    const T = TestRig;
    for ([_]bool{ true, false }) |postnorm| for ([_]bool{ true, false }) |fused| {
        const caps = caps32(fused, 32);
        const tokens = 3;
        const width = 2048;
        const blocks = width / QK_K;
        var seed: u32 = 41 + @as(u32, @intFromBool(postnorm)) * 7;
        const hid = f32s(T.a[0 .. tokens * width * 4]);
        const blk = f32s(T.b[0 .. tokens * width * 4]);
        // the weights: the residual's post-norm at 64, the norm's at 64 + width * 4
        const post_w = f32s(T.e[64..][0 .. width * 4]);
        const norm_w = f32s(T.e[64 + width * 4 ..][0 .. width * 4]);
        for (hid) |*v| v.* = unit(&seed) * 8;
        for (blk) |*v| v.* = unit(&seed) * 3;
        for (post_w) |*v| v.* = 0.75 + unit(&seed);
        for (norm_w) |*v| v.* = 0.5 + unit(&seed) + 0.5;
        // the CPU: the residual, then RMSNorm and quantizeQ8K of the new rows
        var want_hid: [tokens * width]f32 = undefined;
        var want_y: [tokens * width]f32 = undefined;
        for (0..tokens) |t| {
            var row: [width]f32 = undefined;
            @memcpy(&row, blk[t * width ..][0..width]);
            if (postnorm) rmsNormRow(&row, post_w, &row, 1e-5);
            for (want_hid[t * width ..][0..width], hid[t * width ..][0..width], row) |*o, h, r| o.* = h + r;
            rmsNormRow(want_hid[t * width ..][0..width], norm_w, want_y[t * width ..][0..width], 1e-5);
        }
        var k = try residualNormQuant(testStorage(), caps, postnorm);
        _ = try runOn(&k, caps, .{ 1, tokens, 1 }, &.{ T.a[0 .. tokens * width * 4], T.b[0 .. tokens * width * 4], T.e[0 .. 64 + 2 * width * 4], T.f[0 .. 16 + tokens * width * 4], T.c[0 .. tokens * width], T.d[0 .. tokens * blocks * 4], T.g[0 .. tokens * blocks * 32] }, &ResidualNormParams.words(width, 1e-5, 0, 64 + width * 4, 16, 64));
        for (want_hid, hid) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
        const y = f32s(T.f[16..][0 .. tokens * width * 4]);
        for (want_y, y) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
        var cpu: [tokens * blocks]quantized.Q8KBlock = undefined;
        try quantized.quantizeQ8K(&want_y, &cpu);
        try expectQ8K(&cpu, &T.c, &T.d, &T.g);
    };
}

test "short convolution: the CPU's floats exactly, the state carried" {
    const T = TestRig;
    const caps = caps32(true, 32);
    const hidden = 320;
    const tokens = 5;
    const taps = 3;
    var seed: u32 = 31;
    const mixed = f32s(T.a[0 .. tokens * 3 * hidden * 4]);
    const tw = f32s(T.b[32..][0 .. hidden * taps * 4]);
    const state = f32s(T.c[64..][0 .. 2 * hidden * 4]);
    for (mixed) |*v| v.* = unit(&seed) * 2;
    for (tw) |*v| v.* = unit(&seed) * 2;
    for (state) |*v| v.* = unit(&seed) * 2;
    var cpu_state: [2 * hidden]f32 = undefined;
    @memcpy(&cpu_state, state);
    var cpu_out: [tokens * hidden]f32 = undefined;
    // lfm3_executor.shortConvChannels
    var window: [16]f32 = undefined;
    for (0..hidden) |channel| {
        for (0..taps - 1) |row| window[row] = cpu_state[row * hidden + channel];
        const weights = tw[channel * taps ..][0..taps];
        for (0..tokens) |slot| {
            const row = mixed[slot * 3 * hidden ..][0 .. 3 * hidden];
            window[taps - 1] = row[channel] * row[2 * hidden + channel];
            var sum: f32 = 0;
            for (window[0..taps], weights) |input, weight| sum += input * weight;
            cpu_out[slot * hidden + channel] = row[hidden + channel] * sum;
            for (0..taps - 1) |shift| window[shift] = window[shift + 1];
        }
        for (0..taps - 1) |row| cpu_state[row * hidden + channel] = window[row];
    }
    var k = try conv(testStorage(), caps, taps);
    _ = try runOn(&k, caps, convGroups(hidden), &.{ T.a[0 .. tokens * 3 * hidden * 4], T.b[0 .. 32 + hidden * taps * 4], T.c[0 .. 64 + 2 * hidden * 4], T.d[0 .. tokens * hidden * 4] }, &.{ hidden, tokens, 32, 64 });
    const got = f32s(T.d[0 .. tokens * hidden * 4]);
    for (cpu_out, got) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
    for (cpu_state, state) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
}

fn f16r(v: f32) f32 {
    return @floatCast(@as(f16, @floatCast(v)));
}

fn halfOf(bits: u16) f32 {
    return @floatCast(@as(f16, @bitCast(bits)));
}

/// testAttention also runs the values kernel on this emulated RTX.
var attention_rtx: ?Rtx.nvidia.chips.Sm = null;

/// lfm3_executor's PrepareTask then AttentionTask,
/// against prepare, scores, softmax, values and combine.
/// `sn`: AttnParams' seen, hole_first and hole_end (all 0: causal).
fn testAttention(caps: Caps, heads: u32, kv_heads: u32, context: u32, tokens: u32, first: u32, window: u32, hg: u32, tt: u32, sn: [3]u32) !f64 {
    const T = TestRig;
    const hd = HEAD_SIZE;
    const max_kv = kv_heads;
    const slot = 1;
    const span: u32 = 1024;
    const chunks: u32 = span / VALUE_CHUNK + 2;
    var seed: u32 = 77 + first;
    const q = f32s(T.a[0 .. tokens * heads * hd * 4]);
    const kb = f32s(T.b[0 .. tokens * kv_heads * hd * 4]);
    const vb = f32s(T.b[tokens * kv_heads * hd * 4 ..][0 .. tokens * kv_heads * hd * 4]);
    const norms = f32s(T.c[0 .. 2 * hd * 4]);
    const rope_t = f32s(T.c[2 * hd * 4 ..][0 .. tokens * 64 * 2 * 4]);
    const gate = f32s(T.d[0 .. tokens * heads * 4]);
    const kv_bytes = 2 * 2 * max_kv * context * hd * 2;
    const cache: []u16 = @alignCast(std.mem.bytesAsSlice(u16, T.e[0..kv_bytes]));
    for (q) |*v| v.* = unit(&seed) * 4;
    for (kb) |*v| v.* = unit(&seed) * 4;
    for (vb) |*v| v.* = unit(&seed) * 2;
    for (norms) |*v| v.* = 1.0 + unit(&seed) * 0.5;
    for (gate) |*v| v.* = unit(&seed) * 4;
    for (cache) |*c| c.* = @bitCast(@as(f16, @floatCast(unit(&seed) * 2.0)));
    ropeTable(rope_t, first, tokens, hd, 10000.0, null);
    // CPU
    var cq: [8 * 8 * HEAD_SIZE]f32 = undefined;
    @memcpy(cq[0..q.len], q);
    var ck: [8 * 8 * HEAD_SIZE]f32 = undefined;
    @memcpy(ck[0..kb.len], kb);
    const ccache = &T.ccache;
    @memcpy(ccache[0..cache.len], cache);
    const CacheRow = struct {
        fn at(ctx: u32, mkv: u32, v: bool, head: usize, position: usize) usize {
            return ((((slot * 2 + @as(usize, @intFromBool(v))) * mkv + head) * ctx) + position) * HEAD_SIZE;
        }
    };
    for (0..tokens) |t| {
        const pos = first + t;
        for (0..heads) |h| rmsNormRow(cq[(t * heads + h) * hd ..][0..hd], norms[0..hd], cq[(t * heads + h) * hd ..][0..hd], 1e-5);
        for (0..kv_heads) |h| rmsNormRow(ck[(t * kv_heads + h) * hd ..][0..hd], norms[hd..], ck[(t * kv_heads + h) * hd ..][0..hd], 1e-5);
        for ([2]bool{ false, true }) |is_k| {
            const n = if (is_k) kv_heads else heads;
            const vals = if (is_k) ck[t * kv_heads * hd ..][0 .. n * hd] else cq[t * heads * hd ..][0 .. n * hd];
            for (0..hd / 2) |lane| {
                const cosv = rope_t[(t * 64 + lane) * 2];
                const sinv = rope_t[(t * 64 + lane) * 2 + 1];
                for (0..n) |head| {
                    const row = vals[head * hd ..][0..hd];
                    const low = row[lane];
                    const high = row[lane + hd / 2];
                    row[lane] = low * cosv - high * sinv;
                    row[lane + hd / 2] = low * sinv + high * cosv;
                }
            }
        }
        for (cq[t * heads * hd ..][0 .. heads * hd]) |*e| e.* = f16r(e.*);
        for (0..kv_heads) |h| for (0..hd) |e| {
            ccache[CacheRow.at(context, max_kv, false, h, pos) + e] = @bitCast(@as(f16, @floatCast(ck[(t * kv_heads + h) * hd + e])));
            ccache[CacheRow.at(context, max_kv, true, h, pos) + e] = @bitCast(@as(f16, @floatCast(vb[(t * kv_heads + h) * hd + e])));
        };
    }
    var cout: [8 * 8 * HEAD_SIZE]f32 = undefined;
    const scale = 1.0 / @sqrt(@as(f32, @floatFromInt(hd)));
    for (0..tokens) |t| for (0..heads) |h| {
        const pos = first + t;
        const visible: usize = if (window != 0 and pos >= window) pos - window + 1 else 0;
        const kh = h / (heads / kv_heads);
        const query = cq[(t * heads + h) * hd ..][0..hd];
        var scores: [1100]f32 = undefined;
        var seen_at: [1100]usize = undefined;
        var length: usize = 0;
        var maximum: f32 = -std.math.inf(f32);
        // (the keys the row sees, as lfm3_executor's AttentionTask walks
        // them with a mask: in position order, the hole's left out)
        const last: usize = if (sn[0] != 0) sn[0] - 1 else pos;
        for (visible..last + 1) |p| {
            if (p >= sn[1] and p < sn[2]) continue;
            var lanes = [_]f32{0} ** 8;
            for (0..hd / 8) |i| for (0..8) |l| {
                lanes[l] += query[8 * i + l] * halfOf(ccache[CacheRow.at(context, max_kv, false, kh, p) + 8 * i + l]);
            };
            var sum = lanes[0];
            for (1..8) |l| sum += lanes[l];
            scores[length] = sum * scale;
            seen_at[length] = p;
            maximum = @max(maximum, scores[length]);
            length += 1;
        }
        var total: f64 = 0;
        for (scores[0..length]) |*sc| {
            sc.* = @exp(sc.* - maximum);
            total += sc.*;
        }
        const inverse: f32 = @floatCast(1.0 / total);
        const dst = cout[(t * heads + h) * hd ..][0..hd];
        @memset(dst, 0);
        for (scores[0..length], seen_at[0..length]) |sc, p| {
            const wgt = f16r(sc * inverse);
            for (dst, 0..) |*acc, e| acc.* += wgt * halfOf(ccache[CacheRow.at(context, max_kv, true, kh, p) + e]);
        }
        const g = 1.0 / (1.0 + @exp(-gate[t * heads + h]));
        for (dst) |*e| e.* *= g;
    };
    // GPU
    const pp = PrepareParams{ .heads = heads, .kv_heads = kv_heads, .epsilon = 1e-5, .first_position = first, .context = context, .slot = slot, .max_kv_heads = max_kv, .query_norm = 0, .key_norm = hd * 4 };
    // (the queries as they were, for the compact prepare after prepare)
    const qb2 = T.f[0 .. q.len * 4];
    @memcpy(qb2, T.a[0 .. tokens * heads * hd * 4]);
    var k = try prepare(testStorage(), caps);
    _ = try runOn(&k, caps, prepareGroups(heads, kv_heads, tokens), &.{ T.a[0 .. tokens * heads * hd * 4], T.b[0 .. tokens * kv_heads * hd * 4], T.b[tokens * kv_heads * hd * 4 ..][0 .. tokens * kv_heads * hd * 4], T.c[0 .. 2 * hd * 4], T.c[0 .. 2 * hd * 4], T.c[2 * hd * 4 ..][0 .. tokens * 64 * 2 * 4], T.e[0..kv_bytes] }, &pp.words());
    // the compact prepare: prepare's queries, and the cache rows (written
    // over prepare's: the CPU's, checked below), bit for bit
    var k2 = try prepareWith(testStorage(), caps, true);
    _ = try runOn(&k2, caps, prepareGroups(heads, kv_heads, tokens), &.{ qb2, T.b[0 .. tokens * kv_heads * hd * 4], T.b[tokens * kv_heads * hd * 4 ..][0 .. tokens * kv_heads * hd * 4], T.c[0 .. 2 * hd * 4], T.c[0 .. 2 * hd * 4], T.c[2 * hd * 4 ..][0 .. tokens * 64 * 2 * 4], T.e[0..kv_bytes] }, &pp.words());
    try std.testing.expectEqualSlices(u8, T.a[0 .. tokens * heads * hd * 4], qb2);
    // the prepared queries and the cache: the CPU's (norms within an ulp, w.h.p. exact)
    var q_diff: usize = 0;
    for (cq[0..q.len], q) |a, b| {
        if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b))) q_diff += 1;
    }
    var kv_diff: usize = 0;
    for (ccache[0..cache.len], cache) |a, b| {
        if (a != b) kv_diff += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), q_diff);
    try std.testing.expectEqual(@as(usize, 0), kv_diff);
    const ap = AttnParams{ .heads = heads, .kv_heads = kv_heads, .first_position = first, .tokens = tokens, .window = window, .context = context, .slot = slot, .max_kv_heads = max_kv, .span = span, .chunks = chunks, .query = 0, .gate = 0, .out = 0, .seen = sn[0], .hole_first = sn[1], .hole_end = sn[2] };
    const words = ap.words();
    const sbuf = T.f[0 .. tokens * heads * span * 4];
    const pbuf = T.g[0 .. tokens * heads * chunks * HEAD_SIZE * 4];
    const obuf = T.d[4096..][0 .. tokens * heads * hd * 4];
    k = try attnScores(testStorage(), caps, hg, tt);
    _ = try runOn(&k, caps, scoreGroups(ap, hg, tt), &.{ T.a[0 .. tokens * heads * hd * 4], T.e[0..kv_bytes], sbuf }, &words);
    k = try attnSoftmax(testStorage(), caps);
    _ = try runOn(&k, caps, softmaxGroups(ap), &.{sbuf}, &words);
    k = try attnValues(testStorage(), caps, hg, tt);
    @memset(pbuf, 0);
    _ = try runOn(&k, caps, valueGroups(ap, hg, tt), &.{ T.e[0..kv_bytes], sbuf, pbuf }, &words);
    if (tt == 1) {
        // decode's one-path values (the compact kernels'): the same partials, bit for bit
        const obuf1 = T.g[256 << 10 ..][0..pbuf.len];
        @memset(obuf1, 0);
        var k1 = try attnValuesWith(testStorage(), caps, hg, tt, true);
        _ = try runOn(&k1, caps, valueGroups(ap, hg, tt), &.{ T.e[0..kv_bytes], sbuf, obuf1 }, &words);
        try std.testing.expectEqualSlices(u8, pbuf, obuf1);
        if (attention_rtx) |sm| {
            Rtx.sm = sm;
            defer Rtx.sm = .sm_120;
            @memset(obuf1, 0);
            var rk1 = try attnValuesWith(testStorage(), gpu.nvidia_device.emuCapsFor(sm), hg, tt, true);
            try runOnRtx(&rk1, valueGroups(ap, hg, tt), &.{ T.e[0..kv_bytes], sbuf, obuf1 }, &words);
            try std.testing.expectEqualSlices(u8, pbuf, obuf1);
        }
    }
    if (attention_rtx) |sm| {
        // the values kernel built for the emulated RTX: the interpreter's partials, bit for bit
        Rtx.sm = sm;
        defer Rtx.sm = .sm_120;
        const rbuf = T.g[512 << 10 ..][0..pbuf.len];
        @memset(rbuf, 0);
        var rk = try attnValues(testStorage(), gpu.nvidia_device.emuCapsFor(sm), hg, tt);
        try runOnRtx(&rk, valueGroups(ap, hg, tt), &.{ T.e[0..kv_bytes], sbuf, rbuf }, &words);
        try std.testing.expectEqualSlices(u8, pbuf, rbuf);
    }
    k = try attnCombine(testStorage(), caps);
    _ = try runOn(&k, caps, combineGroups(ap), &.{ pbuf, T.d[0 .. tokens * heads * 4], obuf }, &words);
    const got = f32s(obuf);
    var worst: f64 = 0;
    var exact: usize = 0;
    for (cout[0..got.len], got) |a, b| {
        worst = @max(worst, @abs(@as(f64, a) - b) / @max(@abs(@as(f64, a)), 0.05));
        if (@as(u32, @bitCast(a)) == @as(u32, @bitCast(b))) exact += 1;
    }
    std.debug.print("attention ({d} heads, {d} kv, {d} tokens from {d}, window {d}, seen {d} but {d}..{d}, {d}x{d} a workgroup): worst {e}, {d} of {d} the CPU's bits\n", .{ heads, kv_heads, tokens, first, window, sn[0], sn[1], sn[2], hg, tt, worst, exact, got.len });
    return worst;
}

test "attention: prepare, then scores, softmax, values and combine, against the executor's tasks" {
    const caps = caps32(false, 32);
    // one value chunk: the CPU's operations in its order
    try std.testing.expect(try testAttention(caps, 8, 2, 300, 3, 37, 0, 4, 2, .{ 0, 0, 0 }) < 1e-6);
    // spans over several chunks, decode and tiles, a sliding window, GQA groups of 2
    try std.testing.expect(try testAttention(caps, 8, 2, 1100, 1, 1000, 0, 4, 1, .{ 0, 0, 0 }) < 1e-5);
    try std.testing.expect(try testAttention(caps, 4, 2, 1100, 5, 700, 0, 2, 4, .{ 0, 0, 0 }) < 1e-5);
    try std.testing.expect(try testAttention(caps32(true, 64), 8, 2, 1100, 4, 1050, 64, 1, 1, .{ 0, 0, 0 }) < 1e-5);
}

test "attention: a launch whose rows all see the same keys (d1's sets), against the CPU" {
    const caps = caps32(false, 32);
    // the state's rows: every position of the pass, those after them too
    try std.testing.expect(try testAttention(caps, 8, 2, 300, 5, 0, 0, 4, 2, .{ 40, 0, 0 }) < 1e-6);
    // a question's rows: the state (20 positions) and the question itself
    // (30..33), never the questions between
    try std.testing.expect(try testAttention(caps, 8, 2, 300, 4, 30, 0, 4, 2, .{ 34, 20, 30 }) < 1e-6);
    try std.testing.expect(try testAttention(caps, 8, 2, 300, 4, 30, 0, 1, 1, .{ 34, 20, 30 }) < 1e-6);
    // over several chunks, a hole that starts and ends inside chunks, tiles of 2 x 3
    try std.testing.expect(try testAttention(caps, 4, 2, 1100, 3, 900, 0, 2, 3, .{ 903, 600, 900 }) < 1e-5);
    // the discrete-memory, wide-group caps the RTX has
    try std.testing.expect(try testAttention(caps32(true, 64), 8, 2, 1100, 4, 700, 0, 2, 2, .{ 1000, 0, 0 }) < 1e-5);
}

test "attention values on the emulated RTX 2080 Ti and 5070: the interpreter's partials to the bit" {
    defer attention_rtx = null;
    for ([_]Rtx.nvidia.chips.Sm{ .sm_75, .sm_120 }) |sm| {
        attention_rtx = sm;
        // one chunk (its fast iterations and its last, general one): the CPU's bits
        try std.testing.expect(try testAttention(caps32(false, 32), 8, 2, 300, 3, 37, 0, 4, 2, .{ 0, 0, 0 }) == 0);
        // several chunks; a sliding window's first positions; decode
        try std.testing.expect(try testAttention(caps32(true, 64), 4, 2, 1100, 5, 700, 0, 2, 4, .{ 0, 0, 0 }) < 1e-5);
        try std.testing.expect(try testAttention(caps32(true, 64), 8, 2, 1100, 4, 1050, 64, 4, 2, .{ 0, 0, 0 }) < 1e-5);
        try std.testing.expect(try testAttention(caps32(true, 64), 8, 2, 1100, 1, 1000, 0, 4, 1, .{ 0, 0, 0 }) < 1e-5);
        // seen rows: no hole (fast), a hole (general throughout)
        try std.testing.expect(try testAttention(caps32(false, 32), 8, 2, 300, 5, 0, 0, 4, 2, .{ 40, 0, 0 }) == 0);
        try std.testing.expect(try testAttention(caps32(false, 32), 4, 2, 1100, 3, 900, 0, 2, 3, .{ 903, 600, 900 }) < 1e-5);
    }
}

test "copy: 16-byte words between offsets" {
    const T = TestRig;
    const caps = caps32(true, 32);
    for (T.a[0..4096], 0..) |*x, i| x.* = @truncate(i * 7 + 3);
    @memset(T.b[0..4096], 0);
    var k = try copy(testStorage(), caps);
    _ = try runOn(&k, caps, copyGroups(100), &.{ T.a[0..4096], T.b[0..4096] }, &.{ 100, 32, 64 });
    try std.testing.expectEqualSlices(u8, T.a[32..][0..1600], T.b[64..][0..1600]);
    try std.testing.expect(T.b[63] == 0 and T.b[64 + 1600] == 0);
}

test "readProbe: writes only the 16 bytes whose sum is the mark" {
    const T = TestRig;
    const caps = caps32(true, 32);
    for (T.a[0..4096], 0..) |*x, i| x.* = @truncate(i * 7 + 3);
    const words: []align(16) const u32 = @alignCast(std.mem.bytesAsSlice(u32, T.a[0..4096]));
    // the sum of the 16 bytes thread 37 reads (from byte 32 + 16 * 37)
    const at_w = (32 + 16 * 37) / 4;
    const mark = words[at_w] +% words[at_w + 1] +% words[at_w + 2] +% words[at_w + 3];
    var k = try readProbe(testStorage(), caps);
    @memset(T.b[0..4096], 0);
    _ = try runOn(&k, caps, copyGroups(100), &.{ T.a[0..4096], T.b[0..4096] }, &.{ 100, 32, mark });
    try std.testing.expectEqualSlices(u8, T.a[32 + 16 * 37 ..][0..16], T.b[0..16]);
    @memset(T.b[0..4096], 0);
    _ = try runOn(&k, caps, copyGroups(100), &.{ T.a[0..4096], T.b[0..4096] }, &.{ 100, 32, 0xdead_beef });
    for (T.b[0..16]) |x| try std.testing.expect(x == 0);
}

/// ── The compact row kernels, against the CPU and the kernels they replace ───

fn runWhere(where: Where2, k: *const kir.Kernel, caps: Caps, groups: [3]u32, bindings: []const []u8, params: []const u32) !void {
    if (where == .interp) {
        _ = try runOn(k, caps, groups, bindings, params);
    } else try runOnRtx(k, groups, bindings, params);
}

fn capsWhere(where: Where2, fused: bool) Caps {
    return if (where == .interp) caps32(fused, 32) else gpu.nvidia_device.emuCapsFor(.sm_75);
}

fn expectSameBits(what: []const u8, a: []const u8, b: []const u8) !void {
    if (!std.mem.eql(u8, a, b)) {
        const at_ = std.mem.indexOfDiff(u8, a, b).?;
        std.debug.print("{s}: differs from byte {d} (of {d})\n", .{ what, at_, a.len });
        return error.TestUnexpectedResult;
    }
}

test "compact quantization (quant1): quantizeQ8K's bits, plain and SwiGLU, interpreter and emulated RTX 2080 Ti" {
    const T = TestRig;
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    for ([_]Where2{ .interp, .rtx }) |where| for ([_]QuantMode{ .plain, .swiglu }) |mode| {
        const caps = capsWhere(where, false);
        const tokens = 2;
        const k_cols = 7680;
        const blocks = k_cols / QK_K;
        var seed: u32 = 5 + @as(u32, @intFromEnum(mode));
        const x = f32s(T.a[0 .. tokens * k_cols * 4]);
        quantInput(x, &seed);
        const u = f32s(T.e[0 .. tokens * k_cols * 4]);
        for (u) |*v| v.* = unit(&seed) * 4;
        var k = try quant1(testStorage(), caps, mode);
        try runWhere(where, &k, caps, quant1Groups(k_cols, tokens), &.{ T.a[0 .. tokens * k_cols * 4], T.e[0 .. tokens * k_cols * 4], T.a[0..16], T.b[0 .. tokens * k_cols], T.c[0 .. tokens * blocks * 4], T.d[0 .. tokens * blocks * 32] }, &quantParams(k_cols, 0, 0, 0, 0));
        const v = T.x[0 .. tokens * k_cols];
        if (mode == .swiglu) {
            for (v, x, u) |*o, g, uv| o.* = (g / (1.0 + @exp(-g))) * uv;
        } else @memcpy(v, x);
        const cpu = T.q8k[0 .. tokens * blocks];
        try quantized.quantizeQ8K(v, cpu);
        try expectQ8K(cpu, &T.b, &T.c, &T.d);
    };
}

test "compact residual+norm+quant and norm+quant: the old kernels' bits and the CPU's, interpreter and emulated RTX 2080 Ti" {
    const T = TestRig;
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    const tokens = 3;
    const width = 2048;
    const blocks = width / QK_K;
    const rb = tokens * width * 4;
    const old_at = 0;
    const new_at = 256 << 10;
    for ([_]Where2{ .interp, .rtx }) |where| for ([_]bool{ true, false }) |postnorm| for ([_]bool{ false, true }) |fused| {
        if (where == .rtx and fused) continue;
        const caps = capsWhere(where, fused);
        var seed: u32 = 41 + @as(u32, @intFromBool(postnorm)) * 7 + @as(u32, @intFromBool(fused));
        const hid = f32s(T.a[old_at..][0..rb]);
        const blk = f32s(T.b[0..rb]);
        const post_w = f32s(T.e[64..][0 .. width * 4]);
        const norm_w = f32s(T.e[64 + width * 4 ..][0 .. width * 4]);
        for (hid) |*v| v.* = unit(&seed) * 8;
        for (blk) |*v| v.* = unit(&seed) * 3;
        for (post_w) |*v| v.* = 0.75 + unit(&seed);
        for (norm_w) |*v| v.* = 0.5 + unit(&seed) + 0.5;
        // (a row whose block is zeros: the residual's square sum 0)
        @memset(blk[width .. 2 * width], 0);
        @memcpy(T.a[new_at..][0..rb], T.a[old_at..][0..rb]);
        const params = ResidualNormParams.words(width, 1e-5, 0, 64 + width * 4, 16, 64);
        var ko = try residualNormQuant(testStorage(), caps, postnorm);
        try runWhere(where, &ko, caps, .{ 1, tokens, 1 }, &.{ T.a[old_at..][0..rb], T.b[0..rb], T.e[0 .. 64 + 2 * width * 4], T.f[old_at..][0 .. 16 + rb], T.c[old_at..][0 .. tokens * width], T.d[old_at..][0 .. tokens * blocks * 4], T.g[old_at..][0 .. tokens * blocks * 32] }, &params);
        var kn = try residualNormQuant2(testStorage(), caps, width, postnorm);
        try runWhere(where, &kn, caps, .{ 1, tokens, 1 }, &.{ T.a[new_at..][0..rb], T.b[0..rb], T.e[0 .. 64 + 2 * width * 4], T.f[new_at..][0 .. 16 + rb], T.c[new_at..][0 .. tokens * width], T.d[new_at..][0 .. tokens * blocks * 4], T.g[new_at..][0 .. tokens * blocks * 32] }, &params);
        try expectSameBits("hidden", T.a[old_at..][0..rb], T.a[new_at..][0..rb]);
        try expectSameBits("normalized", T.f[old_at + 16 ..][0..rb], T.f[new_at + 16 ..][0..rb]);
        try expectSameBits("act_q", T.c[old_at..][0 .. tokens * width], T.c[new_at..][0 .. tokens * width]);
        try expectSameBits("act_d", T.d[old_at..][0 .. tokens * blocks * 4], T.d[new_at..][0 .. tokens * blocks * 4]);
        try expectSameBits("act_sums", T.g[old_at..][0 .. tokens * blocks * 32], T.g[new_at..][0 .. tokens * blocks * 32]);
        // and the CPU's: the new rows' RMSNorm, then quantizeQ8K
        const got_hid = f32s(T.a[new_at..][0..rb]);
        const want_y = T.x[0 .. tokens * width];
        for (0..tokens) |t| rmsNormRow(got_hid[t * width ..][0..width], norm_w, want_y[t * width ..][0..width], 1e-5);
        const y = f32s(T.f[new_at + 16 ..][0..rb]);
        for (want_y, y) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
        const cpu = T.q8k[0 .. tokens * blocks];
        try quantized.quantizeQ8K(want_y, cpu);
        try expectQ8K(cpu, T.c[new_at..], T.d[new_at..], T.g[new_at..]);

        // norm+quant alone: quant(.norm)'s bits
        const qp = quantParams(width, 1e-5, 0, 64 + width * 4, 16);
        var qo = try quant(testStorage(), caps, .norm);
        try runWhere(where, &qo, caps, quantGroups(caps, .norm, width, tokens), &.{ T.a[old_at..][0..rb], T.e[0 .. 64 + 2 * width * 4], T.f[old_at..][0 .. 16 + rb], T.c[old_at..][0 .. tokens * width], T.d[old_at..][0 .. tokens * blocks * 4], T.g[old_at..][0 .. tokens * blocks * 32] }, &qp);
        var qn = try normQuant2(testStorage(), caps, width);
        try runWhere(where, &qn, caps, .{ 1, tokens, 1 }, &.{ T.a[old_at..][0..rb], T.e[0 .. 64 + 2 * width * 4], T.f[new_at..][0 .. 16 + rb], T.c[new_at..][0 .. tokens * width], T.d[new_at..][0 .. tokens * blocks * 4], T.g[new_at..][0 .. tokens * blocks * 32] }, &qp);
        try expectSameBits("normalized (norm+quant)", T.f[old_at + 16 ..][0..rb], T.f[new_at + 16 ..][0..rb]);
        try expectSameBits("act_q (norm+quant)", T.c[old_at..][0 .. tokens * width], T.c[new_at..][0 .. tokens * width]);
        try expectSameBits("act_d (norm+quant)", T.d[old_at..][0 .. tokens * blocks * 4], T.d[new_at..][0 .. tokens * blocks * 4]);
        try expectSameBits("act_sums (norm+quant)", T.g[old_at..][0 .. tokens * blocks * 32], T.g[new_at..][0 .. tokens * blocks * 32]);
    };
}

test "conv with its quantization (convQuant): conv then quant's bits, interpreter and emulated RTX 2080 Ti" {
    const T = TestRig;
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    const hidden = 512;
    const taps = 3;
    const blocks = hidden / QK_K;
    for ([_]Where2{ .interp, .rtx }) |where| for ([_]u32{ 1, 5 }) |tokens| {
        const caps = capsWhere(where, true);
        var seed: u32 = 71 + tokens;
        const mixed = f32s(T.a[0 .. tokens * 3 * hidden * 4]);
        for (mixed) |*v| v.* = unit(&seed) * 4;
        const tw = f32s(T.e[0 .. hidden * taps * 4]);
        for (tw) |*v| v.* = unit(&seed);
        const st_bytes = (taps - 1) * hidden * 4;
        const st0 = f32s(T.b[0..st_bytes]);
        for (st0) |*v| v.* = unit(&seed) * 2;
        @memcpy(T.b[64 << 10 ..][0..st_bytes], T.b[0..st_bytes]);
        const ob = tokens * hidden * 4;
        // the old: conv, then quant of its rows
        var kc = try conv(testStorage(), caps, taps);
        try runWhere(where, &kc, caps, convGroups(hidden), &.{ T.a[0 .. tokens * 3 * hidden * 4], T.e[0 .. hidden * taps * 4], T.b[0..st_bytes], T.f[0..ob] }, &.{ hidden, tokens, 0, 0 });
        var kq = try quant(testStorage(), caps, .plain);
        try runWhere(where, &kq, caps, quantGroups(caps, .plain, hidden, tokens), &.{ T.f[0..ob], T.f[0..16], T.f[0..16], T.c[0 .. tokens * hidden], T.d[0 .. tokens * blocks * 4], T.g[0 .. tokens * blocks * 32] }, &quantParams(hidden, 0, 0, 0, 0));
        // the new, one launch
        var kn = try convQuant(testStorage(), caps, taps);
        try runWhere(where, &kn, caps, convQuantGroups(hidden), &.{ T.a[0 .. tokens * 3 * hidden * 4], T.e[0 .. hidden * taps * 4], T.b[64 << 10 ..][0..st_bytes], T.f[256 << 10 ..][0..ob], T.c[256 << 10 ..][0 .. tokens * hidden], T.d[256 << 10 ..][0 .. tokens * blocks * 4], T.g[256 << 10 ..][0 .. tokens * blocks * 32] }, &.{ hidden, tokens, 0, 0 });
        try expectSameBits("conv out", T.f[0..ob], T.f[256 << 10 ..][0..ob]);
        try expectSameBits("conv state", T.b[0..st_bytes], T.b[64 << 10 ..][0..st_bytes]);
        try expectSameBits("act_q", T.c[0 .. tokens * hidden], T.c[256 << 10 ..][0 .. tokens * hidden]);
        try expectSameBits("act_d", T.d[0 .. tokens * blocks * 4], T.d[256 << 10 ..][0 .. tokens * blocks * 4]);
        try expectSameBits("act_sums", T.g[0 .. tokens * blocks * 32], T.g[256 << 10 ..][0 .. tokens * blocks * 32]);
    };
}

test "attention combine with its quantization: combine then quant's bits, interpreter and emulated RTX 2080 Ti" {
    const T = TestRig;
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    const heads = 4;
    const chunks = 4;
    const tokens = 3;
    const width = heads * HEAD_SIZE;
    const blocks = width / QK_K;
    for ([_]Where2{ .interp, .rtx }) |where| for ([_]u32{ 0, 2 }) |t0| {
        const caps = capsWhere(where, true);
        var seed: u32 = 91 + t0;
        const all = t0 + tokens;
        const pb = all * heads * chunks * HEAD_SIZE * 4;
        for (f32s(T.a[0..pb])) |*v| v.* = unit(&seed) * 3;
        for (f32s(T.e[0 .. all * heads * 4])) |*v| v.* = unit(&seed) * 6;
        // (a launch of `tokens` rows from token t0, as attend sends them:
        // its first rows' partials, gates and outputs at its own offsets)
        const ap = AttnParams{ .heads = heads, .kv_heads = 2, .first_position = 700 + t0, .tokens = tokens, .window = 0, .context = 1024, .slot = 0, .max_kv_heads = 2, .span = 1024, .chunks = chunks, .gate = t0 * heads * 4, .out = t0 * heads * HEAD_SIZE * 4 };
        const pa = t0 * heads * chunks * HEAD_SIZE * 4;
        const ob = all * width * 4;
        @memset(T.f[0..ob], 0);
        @memset(T.f[256 << 10 ..][0..ob], 0);
        var kc = try attnCombine(testStorage(), caps);
        try runWhere(where, &kc, caps, combineGroups(ap), &.{ T.a[pa..pb], T.e[0 .. all * heads * 4], T.f[0..ob] }, &ap.words());
        var kq = try quant(testStorage(), caps, .plain);
        try runWhere(where, &kq, caps, quantGroups(caps, .plain, width, all), &.{ T.f[0..ob], T.f[0..16], T.f[0..16], T.c[0 .. all * width], T.d[0 .. all * blocks * 4], T.g[0 .. all * blocks * 32] }, &quantParams(width, 0, 0, 0, 0));
        @memset(T.c[256 << 10 ..][0 .. all * width], 0);
        var kn = try attnCombineQuant(testStorage(), caps);
        try runWhere(where, &kn, caps, combineQuantGroups(ap), &.{ T.a[pa..pb], T.e[0 .. all * heads * 4], T.f[256 << 10 ..][0..ob], T.c[256 << 10 ..][0 .. all * width], T.d[256 << 10 ..][0 .. all * blocks * 4], T.g[256 << 10 ..][0 .. all * blocks * 32] }, &ap.words());
        const r0 = t0 * width;
        try expectSameBits("combine out", T.f[r0 * 4 .. ob], T.f[(256 << 10) + r0 * 4 ..][0 .. ob - r0 * 4]);
        try expectSameBits("act_q", T.c[r0 .. all * width], T.c[(256 << 10) + r0 ..][0 .. tokens * width]);
        const b0 = t0 * blocks;
        try expectSameBits("act_d", T.d[b0 * 4 .. all * blocks * 4], T.d[(256 << 10) + b0 * 4 ..][0 .. tokens * blocks * 4]);
        try expectSameBits("act_sums", T.g[b0 * 32 .. all * blocks * 32], T.g[(256 << 10) + b0 * 32 ..][0 .. tokens * blocks * 32]);
    };
}

test "fetch probe: the straight and the looped probes compute the same" {
    const T = TestRig;
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    for ([_]Where2{ .interp, .rtx }) |where| {
        const caps = capsWhere(where, true);
        var ks = try fetchProbe(testStorage(), caps, 1024, false);
        try runWhere(where, &ks, caps, .{ 1, 1, 1 }, &.{T.a[0..16]}, &.{});
        var kl = try fetchProbe(testStorage(), caps, 1024, true);
        try runWhere(where, &kl, caps, .{ 1, 1, 1 }, &.{T.b[0..16]}, &.{});
        try expectSameBits("probe", T.a[0..4], T.b[0..4]);
    }
}

// ── Costs on the emulated RTX 2080 Ti (printed: "COST" in a test filter) ────
//
// What compares kernels where the card's own timing is not at hand: each
// kernel's code size on sm_75 (a launch fetches it: about 12 ns an
// instruction on galaxy-turing) and, run once, its warp instructions and
// its longest warp's in-order cycles (no memory latency).

/// `k` once on the emulated RTX (sm as Rtx.sm): its warp instructions and
/// longest warp's cycles, printed with `what`.
fn costOnRtx(what: []const u8, k: *const kir.Kernel, groups: [3]u32, bindings: []const []u8, params: []const u32) !void {
    Rtx.dev.raw.stats = .{};
    try runOnRtx(k, groups, bindings, params);
    const st = Rtx.dev.raw.stats;
    std.debug.print("COST {s}: {d} ctas, {d} warp instructions, longest warp {d} cycles\n", .{ what, st.ctas, st.instructions, st.cycles });
}

test "COST row kernels, 1 token" {
    const T = TestRig;
    Rtx.sm = .sm_75;
    defer Rtx.sm = .sm_120;
    const caps = gpu.nvidia_device.emuCapsFor(.sm_75);
    var seed: u32 = 9;
    const width = 2048;
    const blocks = width / QK_K;
    for (f32s(T.a[0 .. width * 4])) |*v| v.* = unit(&seed) * 8;
    for (f32s(T.b[0 .. width * 4])) |*v| v.* = unit(&seed) * 3;
    for (f32s(T.e[64..][0 .. 2 * width * 4])) |*v| v.* = 0.75 + unit(&seed);
    const rp = ResidualNormParams.words(width, 1e-5, 0, 64 + width * 4, 16, 64);
    {
        var k = try residualNormQuant(testStorage(), caps, true);
        try costOnRtx("residual+norm+quant (old)", &k, .{ 1, 1, 1 }, &.{ T.a[0 .. width * 4], T.b[0 .. width * 4], T.e[0 .. 64 + 2 * width * 4], T.f[0 .. 16 + width * 4], T.c[0..width], T.d[0 .. blocks * 4], T.g[0 .. blocks * 32] }, &rp);
        var k2 = try residualNormQuant2(testStorage(), caps, width, true);
        try costOnRtx("residual+norm+quant (compact)", &k2, .{ 1, 1, 1 }, &.{ T.a[0 .. width * 4], T.b[0 .. width * 4], T.e[0 .. 64 + 2 * width * 4], T.f[0 .. 16 + width * 4], T.c[0..width], T.d[0 .. blocks * 4], T.g[0 .. blocks * 32] }, &rp);
    }
    {
        const ff = 7680;
        const fb = ff / QK_K;
        for (f32s(T.a[0 .. ff * 4])) |*v| v.* = unit(&seed) * 8;
        for (f32s(T.e[0 .. ff * 4])) |*v| v.* = unit(&seed) * 3;
        var k = try quant(testStorage(), caps, .swiglu);
        try costOnRtx("swiglu+quant (old)", &k, quantGroups(caps, .swiglu, ff, 1), &.{ T.a[0 .. ff * 4], T.e[0 .. ff * 4], T.a[0..16], T.b[0..ff], T.c[0 .. fb * 4], T.d[0 .. fb * 32] }, &quantParams(ff, 0, 0, 0, 0));
        var k1 = try quant1(testStorage(), caps, .swiglu);
        try costOnRtx("swiglu+quant (compact)", &k1, quant1Groups(ff, 1), &.{ T.a[0 .. ff * 4], T.e[0 .. ff * 4], T.a[0..16], T.b[0..ff], T.c[0 .. fb * 4], T.d[0 .. fb * 32] }, &quantParams(ff, 0, 0, 0, 0));
        var kq = try quant(testStorage(), caps, .plain);
        try costOnRtx("quant (old)", &kq, quantGroups(caps, .plain, width, 1), &.{ T.a[0 .. width * 4], T.a[0..16], T.a[0..16], T.b[0..width], T.c[0 .. blocks * 4], T.d[0 .. blocks * 32] }, &quantParams(width, 0, 0, 0, 0));
    }
}

fn sizeOn75(k: kir.Kernel) !void {
    const caps = gpu.nvidia_device.emuCapsFor(.sm_75);
    var cw = gpu.Work.init(&TestRig.work);
    const bin = try gpu.compile(&k, caps, &cw, &Rtx.code);
    std.debug.print("SIZE {s}: {d} instructions, {d} registers\n", .{ k.name, bin.extra[gpu.nvidia_device.kir_sm120.EXTRA_INSTRUCTIONS], bin.regs });
}

test "COST sizes of a decode step's kernels on sm_75" {
    const caps = gpu.nvidia_device.emuCapsFor(.sm_75);
    const s = testStorage();
    try sizeOn75(try residualNormQuant(s, caps, true));
    try sizeOn75(try residualNormQuant2(s, caps, 2048, true));
    try sizeOn75(try quant(s, caps, .swiglu));
    try sizeOn75(try quant1(s, caps, .swiglu));
    try sizeOn75(try quant(s, caps, .plain));
    try sizeOn75(try quant1(s, caps, .plain));
    try sizeOn75(try quant(s, caps, .norm));
    try sizeOn75(try normQuant2(s, caps, 2048));
    try sizeOn75(try conv(s, caps, 3));
    try sizeOn75(try convQuant(s, caps, 3));
    try sizeOn75(try attnCombine(s, caps));
    try sizeOn75(try attnCombineQuant(s, caps));
    try sizeOn75(try prepare(s, caps));
    try sizeOn75(try prepareWith(s, caps, true));
    try sizeOn75(try attnScores(s, caps, 4, 1));
    try sizeOn75(try attnSoftmax(s, caps));
    try sizeOn75(try attnValues(s, caps, 4, 1));
    try sizeOn75(try attnValuesWith(s, caps, 4, 1, true));
    try sizeOn75(try fetchProbe(s, caps, 4096, false));
    try sizeOn75(try fetchProbe(s, caps, 4096, true));
}
