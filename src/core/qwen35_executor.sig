//! qwen35 GPU-streaming executor.
//!
//! Runs the Qwen3.5 / Qwen3-Next GDN-hybrid decoder with tiled prefill and
//! single-token decode. Quantized projection weights are uploaded once.
//! Device-resident prefill and decode share the recurrence, convolution and
//! attention caches. The host-assisted path uses caller-provided cache slices.
//!
//! No allocator: the caller owns the Model (device handles) and Work (host
//! activations + states). Fixed scratch covers the supported 4B and 9B shapes.

const std = @import("std");
const math = @import("sig_math");
const gguf = @import("gguf");
const plan_mod = @import("qwen35_plan");
const kernels = @import("qwen35_kernels");
const cuda = @import("matmul_cuda");
const gdn = @import("qwen35_gdn");
const attn = @import("qwen35_attn");
const quantized = @import("quantized_linear");

pub const Error = error{
    GpuUnavailable,
    KernelCompile,
    UploadFailed,
    MatvecFailed,
    DequantFailed,
    Sync,
    Download,
    InvalidPlan,
    Capacity,
    NonFinite,
};

// Scratch bounds for the supported Qwen3.5 shapes.
pub const HIDDEN: usize = 4096;
pub const FFN: usize = 12288;
pub const QKV_DIM: usize = 8192; // GDN attn_qkv output (Q2048|K2048|V4096)
pub const GDN_Z: usize = 4096; // GDN gate z
pub const GDN_KQ: usize = 2048; // GDN Q or K width (16*128)
pub const GDN_V: usize = 4096; // GDN V width (32*128)
pub const ATTN_QG: usize = 8192; // full-attn attn_q output (Q4096|gate4096)
pub const ATTN_Q: usize = 4096; // full-attn Q width (16*256)
pub const ATTN_KV: usize = 1024; // full-attn K or V width (4*256)
pub const SSM_PROJ: usize = 32; // alpha/beta projection dim (= v_heads)
pub const CONV_W: usize = 8192; // conv channels (= QKV_DIM)
pub const CONV_K: usize = 4; // conv kernel width
pub const MAX_TENSORS: usize = 512;
pub const MAX_VOCAB: usize = 262_144;
/// With a cache of 32-bit floats, on the host or the device.
pub const MAX_CONTEXT: usize = attn.MAX_CONTEXT;
/// With a cache of 16-bit floats, which lives on the device alone. 32 MiB
/// for each 1,024 tokens of a model with eight attention layers.
pub const MAX_HALF_CONTEXT: usize = 65_536;
pub const CacheCell = enum {
    single,
    half,

    pub fn bytes(cell: CacheCell) usize {
        return if (cell == .half) 2 else 4;
    }
    pub fn maxContext(cell: CacheCell) usize {
        return if (cell == .half) MAX_HALF_CONTEXT else MAX_CONTEXT;
    }
};

// Max independent projections batched into one sync (GDN: qkv,gate,alpha,beta).
pub const MAX_GROUP: usize = 4;

pub const gdn_dims = gdn.GdnDims{ .kq_heads = 16, .v_heads = 32, .head_dim = 128 };
pub const attn_dims = attn.AttnDims{ .head_count = 16, .kv_head_count = 4, .head_dim = 256, .rope_dim = 64 };

// Host-resident cache for the small 1-D f32 tensors (norm weights, conv1d
// weight, ssm_a / dt_bias / ssm_norm). These are constant across tokens, so we
// parse them from the GGUF mmap once at init and read from RAM every token.
// The 9B model uses around 1.1M floats including the 24 convolution kernels.
const HOST_VEC_POOL: usize = 1_200_000;

const RecurrenceInputs = extern struct {
    qkv: [QKV_DIM]f32,
    z: [GDN_Z]f32,
    alpha: [SSM_PROJ]f32,
    beta: [SSM_PROJ]f32,
    decay: [SSM_PROJ]f32,
    bias: [SSM_PROJ]f32,
    norm: [gdn_dims.head_dim]f32,
};

const GpuRecurrence = struct {
    kernel: kernels.GdnKernel,
    state: cuda.CUdeviceptr,
    state_bytes: usize,
    inputs: cuda.CUdeviceptr,
};

/// Per-tensor device residency: one VRAM pointer per plan tensor index.
pub const Model = struct {
    dptr: [MAX_TENSORS]cuda.CUdeviceptr = @splat(0),
    ty: [MAX_TENSORS]kernels.GgmlType = @splat(.f32),
    n: [MAX_TENSORS]u32 = @splat(0), // rows (output dim)
    k: [MAX_TENSORS]u32 = @splat(0), // cols (input dim) for 2-D weights
    count: usize = 0,
    // Persistent device scratch for one matvec (reused across all projections).
    d_in: cuda.CUdeviceptr = 0,
    d_dot: cuda.CUdeviceptr = 0,
    packed_weight: [MAX_TENSORS]bool = @splat(false),
    d_out: cuda.CUdeviceptr = 0,
    // Extra output buffers for batching independent projections that share the
    // same input (GDN qkv/gate/alpha/beta, attn q/k/v, FFN gate/up): launch all
    // reading d_in â†’ distinct d_out_extra[i], then sync ONCE instead of per
    // projection. Sized to the largest grouped output.
    d_out_extra: [MAX_GROUP - 1]cuda.CUdeviceptr = @splat(0),
    kern: kernels.DequantKernels = undefined,
    kernel_loaded: bool = false,
    previous_wait_flags: ?u32 = null,
    recurrence: ?GpuRecurrence = null,
    // Host-resident 1-D f32 tensor cache. vec_off[idx]/vec_len[idx] slice into
    // vec_pool; vec_len[idx]==0 means this tensor is not host-cached (2-D quant).
    vec_pool: [HOST_VEC_POOL]f32 = @splat(0),
    vec_off: [MAX_TENSORS]u32 = @splat(0),
    vec_len: [MAX_TENSORS]u32 = @splat(0),
    vec_used: usize = 0,
    ready: bool = false,
};

/// Full-attention KV cache: one region per full-attn layer. 8 layers.
pub const AttnKv = struct {
    // 2 (K,V) * kv_heads(4) * context * head_dim(256) per layer.
    data: []f32, // caller-provided, len >= 8 * attn_dims.kvElements(context)
};

/// GDN persistent states across tokens: recurrent state + conv state per GDN layer.
pub const GdnState = struct {
    recurrent: []f32, // 25 layers * gdn_dims.stateElements() (32*128*128)
    conv: []f32, // 25 layers * CONV_W * CONV_K (ring of last 4 inputs per channel)
};

/// Host activation scratch (one token). All fixed arrays.
pub const Work = struct {
    hidden: [HIDDEN]f32 = @splat(0),
    normed: [HIDDEN]f32 = @splat(0),
    tmp_hidden: [HIDDEN]f32 = @splat(0),
    // GDN
    qkv: [QKV_DIM]f32 = @splat(0),
    z: [GDN_Z]f32 = @splat(0),
    conv_out: [CONV_W]f32 = @splat(0),
    a_raw: [SSM_PROJ]f32 = @splat(0),
    b_raw: [SSM_PROJ]f32 = @splat(0),
    gdn_o: [GDN_V]f32 = @splat(0),
    recurrence_inputs: RecurrenceInputs = undefined,
    // full-attn
    q: [ATTN_QG]f32 = @splat(0), // Q + gate fused
    k: [ATTN_KV]f32 = @splat(0),
    v: [ATTN_KV]f32 = @splat(0),
    attn_o: [ATTN_Q]f32 = @splat(0),
    // logits
    logits: [MAX_VOCAB]f32 = @splat(0),
};

// â”€â”€ Init: compile kernels, upload all quantized 2-D weights to VRAM â”€â”€

fn tyOf(ggml_type: u32) ?kernels.GgmlType {
    return switch (ggml_type) {
        0 => .f32,
        12 => .q4_k,
        14 => .q6_k,
        else => null,
    };
}

/// Record a tensor's dimensions and store it on the GPU if quantized.
/// The CPU steps consume the F32 norms and convolution weights directly.
const upload_chunk_bytes = 64 << 20;

fn uploadPackedWeight(model: *Model, ty: kernels.GgmlType, bytes: []const u8, stage: cuda.CUdeviceptr, cols: usize, rows: usize) Error!cuda.CUdeviceptr {
    if (cols == 0 or cols % kernels.QK_K != 0 or rows == 0) return error.InvalidPlan;
    const row_bytes = kernels.packedWeightBytes(ty, cols, 16) / 16;
    if (row_bytes == 0 or bytes.len != row_bytes * rows) return error.InvalidPlan;
    const chunk_rows = (upload_chunk_bytes / row_bytes) & ~@as(usize, 15);
    if (chunk_rows == 0) return 0;
    const output = cuda.gpuAlloc(kernels.packedWeightBytes(ty, cols, rows));
    if (output == 0) return 0;
    errdefer cuda.gpuFree(output);
    var row: usize = 0;
    while (row < rows) {
        const count = @min(chunk_rows, rows - row);
        const offset = row * row_bytes;
        if (!cuda.uploadToGpu(stage, bytes[offset..].ptr, count * row_bytes)) return error.UploadFailed;
        if (!kernels.repackWeight(model.kern, ty, stage, output + offset, cols, count)) return error.MatvecFailed;
        if (!cuda.syncActiveStream()) return error.Sync;
        row += count;
    }
    return output;
}

fn uploadTensor(model: *Model, source: gguf.Source, t: *const gguf.TensorInfo, idx: usize, stage: cuda.CUdeviceptr) Error!void {
    if (idx >= MAX_TENSORS) return error.Capacity;
    const ty = tyOf(t.ggml_type) orelse return error.InvalidPlan;
    model.ty[idx] = ty;
    if (t.dimension_count == 2) {
        model.k[idx] = @intCast(t.dimensions[0]);
        model.n[idx] = @intCast(t.dimensions[1]);
    } else {
        model.k[idx] = @intCast(t.dimensions[0]);
        model.n[idx] = 1;
    }
    if (ty != .f32) {
        const bytes = source.view(t.file_offset, @intCast(t.byte_size), 1) orelse return error.UploadFailed;
        if (stage != 0 and t.dimension_count == 2 and kernels.packedWeightAvailable(model.kern, ty)) {
            const ptr = try uploadPackedWeight(model, ty, bytes, stage, model.k[idx], model.n[idx]);
            if (ptr != 0) {
                model.dptr[idx] = ptr;
                model.packed_weight[idx] = true;
                return;
            }
        }
        const d = cuda.gpuAlloc(bytes.len);
        if (d == 0) return error.UploadFailed;
        errdefer cuda.gpuFree(d);
        if (!cuda.uploadToGpu(d, bytes.ptr, bytes.len)) return error.UploadFailed;
        model.dptr[idx] = d;
    }
    // Parse any f32 tensor's payload into the host cache ONCE (norm weights,
    // conv1d weight, ssm_a / dt_bias / ssm_norm â€” 1-D and the 2-D conv kernel).
    // Later tokens read straight from model.vec_pool instead of re-bit-casting
    // ~800K floats off the mmap every step.
    if (ty == .f32) {
        const count: usize = @intCast(t.byte_size / @sizeOf(f32));
        if (model.vec_used + count > HOST_VEC_POOL) return error.Capacity;
        const bytes = source.view(t.file_offset, @intCast(t.byte_size), 1) orelse return error.UploadFailed;
        const dst = model.vec_pool[model.vec_used..][0..count];
        for (dst, 0..) |*dv, i| {
            const o = i * 4;
            const bits = @as(u32, bytes[o]) | (@as(u32, bytes[o + 1]) << 8) |
                (@as(u32, bytes[o + 2]) << 16) | (@as(u32, bytes[o + 3]) << 24);
            dv.* = @bitCast(bits);
        }
        model.vec_off[idx] = @intCast(model.vec_used);
        model.vec_len[idx] = @intCast(count);
        model.vec_used += count;
    }
}

/// Host-cached f32 tensor payload for a plan tensor index, or null if the
/// tensor was not cached (e.g. a 2-D quantized weight).
fn cachedVec(model: *const Model, ref: plan_mod.TensorRef) ?[]const f32 {
    if (!ref.present()) return null;
    const idx = ref.index;
    const len = model.vec_len[idx];
    if (len == 0) return null;
    return model.vec_pool[model.vec_off[idx]..][0..len];
}

/// Initialize the model: compile GPU kernels, allocate matvec scratch, and
/// upload every plan-referenced tensor to VRAM. `image`/`log` are caller
/// scratch for NVRTC (image ~256 KB).
pub fn init(
    comptime tensor_capacity: usize,
    model: *Model,
    source: gguf.Source,
    index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan,
    image: []u8,
    log: []u8,
) Error!void {
    return initModel(tensor_capacity, model, source, index, plan, image, log, false);
}

/// Upload directly into the shared Q4_K/Q6_K layout through bounded staging.
/// Only one full device copy of each selected weight is live during loading.
pub fn initPacked(
    comptime tensor_capacity: usize,
    model: *Model,
    source: gguf.Source,
    index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan,
    image: []u8,
    log: []u8,
) Error!void {
    return initModel(tensor_capacity, model, source, index, plan, image, log, true);
}

fn initModel(
    comptime tensor_capacity: usize,
    model: *Model,
    source: gguf.Source,
    index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan,
    image: []u8,
    log: []u8,
    pack_weights: bool,
) Error!void {
    if (model.ready) return error.InvalidPlan;
    if (plan.hidden_size == 0 or plan.hidden_size > HIDDEN or
        plan.feed_forward_size == 0 or plan.feed_forward_size > FFN or
        plan.vocabulary_size == 0 or plan.vocabulary_size > MAX_VOCAB or
        plan.head_count != attn_dims.head_count or plan.kv_head_count != attn_dims.kv_head_count or
        plan.head_size != attn_dims.head_dim or plan.rope_dimension_count != attn_dims.rope_dim or
        plan.ssm_conv_kernel != CONV_K or plan.ssm_state_size != gdn_dims.head_dim or
        plan.ssm_head_count != gdn_dims.kq_heads or plan.ssm_time_step_rank != gdn_dims.v_heads or
        plan.ssm_inner_size != GDN_V)
        return error.InvalidPlan;

    if (index.tensor_count > MAX_TENSORS) return error.Capacity;
    if (!cuda.init() or !cuda.kernelsAvailable()) return error.GpuUnavailable;
    errdefer deinit(model);
    if (pack_weights) model.previous_wait_flags = cuda.preferBlockingWait();
    model.kern = kernels.compile(image, log) orelse return error.KernelCompile;
    model.kernel_loaded = true;

    const input_width = @max(plan.feed_forward_size, plan.hidden_size, GDN_V, ATTN_Q);
    if (pack_weights) {
        model.d_dot = cuda.gpuAlloc(kernels.dotInputBytes(input_width));
        if (model.d_dot == 0) return error.UploadFailed;
    }
    const can_pack = kernels.packedWeightAvailable(model.kern, .q4_k) or kernels.packedWeightAvailable(model.kern, .q6_k);
    const stage = if (pack_weights and can_pack) cuda.gpuAlloc(upload_chunk_bytes) else 0;
    defer cuda.gpuFree(stage);
    model.count = index.tensor_count;
    for (index.tensors[0..index.tensor_count], 0..) |*tensor, i| {
        // The embedding path reads one row from the mapping. Only the tied
        // output projection needs the full embedding matrix resident in VRAM.
        if (i == plan.token_embedding.index and i != plan.output.index) continue;
        try uploadTensor(model, source, tensor, i, stage);
    }

    const grouped_width = @max(plan.feed_forward_size, GDN_Z, ATTN_KV);
    model.d_in = cuda.gpuAlloc(input_width * @sizeOf(f32));
    model.d_out = cuda.gpuAlloc(@max(plan.vocabulary_size, QKV_DIM, ATTN_QG, grouped_width) * @sizeOf(f32));
    if (model.d_in == 0 or model.d_out == 0) return error.UploadFailed;
    for (&model.d_out_extra) |*d| {
        d.* = cuda.gpuAlloc(grouped_width * @sizeOf(f32));
        if (d.* == 0) return error.UploadFailed;
    }
    model.ready = true;
}

/// Release the device resources owned by this model, including a partial load.
pub fn deinit(model: *Model) void {
    if (model.recurrence) |recurrence| {
        cuda.gpuFree(recurrence.inputs);
        cuda.gpuFree(recurrence.state);
        cuda.unloadModule(recurrence.kernel.module);
        model.recurrence = null;
    }
    for (model.dptr[0..model.count]) |*d| {
        if (d.* != 0) cuda.gpuFree(d.*);
        d.* = 0;
    }
    @memset(&model.packed_weight, false);
    for (&model.d_out_extra) |*d| {
        if (d.* != 0) cuda.gpuFree(d.*);
        d.* = 0;
    }
    if (model.d_in != 0) cuda.gpuFree(model.d_in);
    if (model.d_dot != 0) cuda.gpuFree(model.d_dot);
    if (model.d_out != 0) cuda.gpuFree(model.d_out);
    if (model.kernel_loaded) cuda.unloadModule(model.kern.module);
    if (model.previous_wait_flags) |flags| cuda.restoreContextFlags(flags);
    model.previous_wait_flags = null;
    model.d_in = 0;
    model.d_dot = 0;
    model.d_out = 0;
    model.kernel_loaded = false;
    model.ready = false;
    model.count = 0;
    model.vec_used = 0;
    @memset(&model.vec_len, 0);
}

/// Enable Q8 activation quantization for Q4_K projections. Q6_K keeps
/// the floating-point activation path. Existing callers can leave this off.
pub fn enableIntegerQ4(model: *Model) Error!void {
    if (!model.ready or model.d_dot != 0) return error.InvalidPlan;
    model.d_dot = cuda.gpuAlloc(kernels.dotInputBytes(@max(FFN, HIDDEN, GDN_V, ATTN_Q)));
    if (model.d_dot == 0) return error.UploadFailed;
}

/// Retain one lossless GPU weight layout per Q4_K tensor. A tensor stays
/// in its original layout if the temporary repack allocation fails.
pub fn repackIntegerQ4(model: *Model) Error!void {
    if (model.d_dot == 0 or !kernels.swizzledQ4Available(model.kern)) return;
    for (0..model.count) |idx| {
        if (model.dptr[idx] == 0 or model.ty[idx] != .q4_k or model.packed_weight[idx]) continue;
        const cols = model.k[idx];
        const rows = model.n[idx];
        if (cols % kernels.QK_K != 0 or rows == 0) continue;
        const ptr = cuda.gpuAlloc(kernels.repackBytes(cols, rows));
        if (ptr == 0) continue;
        errdefer cuda.gpuFree(ptr);
        if (!kernels.repackQ4(model.kern, model.dptr[idx], ptr, cols, rows)) return error.MatvecFailed;
        if (!cuda.syncActiveStream()) return error.Sync;
        cuda.gpuFree(model.dptr[idx]);
        model.dptr[idx] = ptr;
        model.packed_weight[idx] = true;
    }
}

fn usesIntegerProjection(model: *const Model, ref: plan_mod.TensorRef) bool {
    return model.d_dot != 0 and ref.present() and (model.ty[ref.index] == .q4_k or model.packed_weight[ref.index]);
}

fn prepareIntegerInput(model: *const Model, input: cuda.CUdeviceptr, width: usize) Error!void {
    if (!kernels.quantizeDotInput(model.kern, input, model.d_dot, width)) return error.MatvecFailed;
}

fn launchProjection(model: *const Model, ref: plan_mod.TensorRef, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, cols: usize, rows: usize) Error!void {
    const idx = ref.index;
    const ok = if (model.packed_weight[idx])
        kernels.packedMatvec(model.kern, model.ty[idx], model.dptr[idx], model.d_dot, output, rows, cols)
    else if (usesIntegerProjection(model, ref))
        kernels.matvecDot(model.kern, model.dptr[idx], model.d_dot, output, rows, cols)
    else
        kernels.matvecFused(model.kern, model.ty[idx], model.dptr[idx], input, output, rows, cols);
    if (!ok) return error.MatvecFailed;
}

/// Move recurrent state to the GPU for a new sequence. The CPU path remains
/// available to callers that need access to the state after each step.
pub fn enableGpuRecurrence(model: *Model, initial: []const f32, image: []u8, log: []u8) Error!void {
    if (!model.ready or model.recurrence != null or initial.len == 0) return error.InvalidPlan;
    const kernel = kernels.compileGdnWithResident(image, log) orelse return error.KernelCompile;
    errdefer cuda.unloadModule(kernel.module);
    const bytes = std.mem.sliceAsBytes(initial);
    const state = cuda.gpuAlloc(bytes.len);
    if (state == 0) return error.UploadFailed;
    errdefer cuda.gpuFree(state);
    if (!cuda.uploadToGpu(state, bytes.ptr, bytes.len)) return error.UploadFailed;
    const inputs = cuda.gpuAlloc(@sizeOf(RecurrenceInputs));
    if (inputs == 0) return error.UploadFailed;
    model.recurrence = .{ .kernel = kernel, .state = state, .state_bytes = bytes.len, .inputs = inputs };
}

/// Reuse the compiled recurrence and its device storage for a new conversation.
pub fn resetGpuRecurrence(model: *Model, initial: []const f32) Error!void {
    const recurrence = model.recurrence orelse return error.InvalidPlan;
    const bytes = std.mem.sliceAsBytes(initial);
    if (bytes.len != recurrence.state_bytes) return error.InvalidPlan;
    if (!cuda.uploadToGpu(recurrence.state, bytes.ptr, bytes.len)) return error.UploadFailed;
}

/// Bytes of what a conversation leaves behind beside its attention cache.
/// The cache is kept by place: going back needs nothing of it.
pub fn stateBytes(model: *const Model, device: *const PrefillDevice) usize {
    const recurrence = model.recurrence orelse return 0;
    return recurrence.state_bytes + device.conv_count * @sizeOf(f32);
}

pub fn saveState(model: *const Model, device: *const PrefillDevice, out: []u8) Error!void {
    const recurrence = model.recurrence orelse return error.GpuUnavailable;
    if (device.conv == 0 or out.len != stateBytes(model, device)) return error.InvalidPlan;
    if (!cuda.syncActiveStream()) return error.Sync;
    if (!cuda.downloadFromGpu(out.ptr, recurrence.state, recurrence.state_bytes)) return error.Download;
    const rest = out[recurrence.state_bytes..];
    if (!cuda.downloadFromGpu(rest.ptr, device.conv, rest.len)) return error.Download;
}

pub fn restoreState(model: *Model, device: *const PrefillDevice, from: []const u8) Error!void {
    const recurrence = model.recurrence orelse return error.GpuUnavailable;
    if (device.conv == 0 or from.len != stateBytes(model, device)) return error.InvalidPlan;
    if (!cuda.syncActiveStream()) return error.Sync;
    if (!cuda.uploadToGpu(recurrence.state, from.ptr, recurrence.state_bytes)) return error.UploadFailed;
    const rest = from[recurrence.state_bytes..];
    if (!cuda.uploadToGpu(device.conv, rest.ptr, rest.len)) return error.UploadFailed;
}

fn projectGpuRecurrence(model: *Model, rec: GpuRecurrence, layer_index: usize, projection: plan_mod.TensorRef, input: *const RecurrenceInputs, epsilon: f32, output: []f32) Error!void {
    if (!projection.present()) return error.InvalidPlan;
    const idx = projection.index;
    if (model.k[idx] != GDN_V or model.n[idx] != output.len) return error.InvalidPlan;
    if (!cuda.uploadToGpu(rec.inputs, input, @sizeOf(RecurrenceInputs))) return error.UploadFailed;
    try enqueueRecurrence(rec, layer_index, rec.inputs, model.d_in, epsilon);
    if (usesIntegerProjection(model, projection)) try prepareIntegerInput(model, model.d_in, GDN_V);
    try launchProjection(model, projection, model.d_in, model.d_out, GDN_V, output.len);
    if (!cuda.syncActiveStream()) return error.Sync;
    if (!cuda.downloadFromGpu(output.ptr, model.d_out, output.len * @sizeOf(f32))) return error.Download;
    for (output) |value| if (!math.isFinite(value)) return error.NonFinite;
}

fn enqueueRecurrence(rec: GpuRecurrence, layer_index: usize, base: cuda.CUdeviceptr, output: cuda.CUdeviceptr, epsilon: f32) Error!void {
    const stride = gdn_dims.stateElements() * @sizeOf(f32);
    if (layer_index >= rec.state_bytes / stride) return error.InvalidPlan;
    const qkv = base + @offsetOf(RecurrenceInputs, "qkv");
    if (!kernels.launchGdn(
        rec.kernel, gdn_dims, qkv,
        qkv + GDN_KQ * @sizeOf(f32),
        qkv + 2 * GDN_KQ * @sizeOf(f32),
        base + @offsetOf(RecurrenceInputs, "z"),
        base + @offsetOf(RecurrenceInputs, "alpha"),
        base + @offsetOf(RecurrenceInputs, "beta"),
        base + @offsetOf(RecurrenceInputs, "decay"),
        base + @offsetOf(RecurrenceInputs, "bias"),
        base + @offsetOf(RecurrenceInputs, "norm"),
        rec.state + layer_index * stride, output, epsilon,
    )) return error.MatvecFailed;
}

/// GPU fused matvec for a plan tensor: out[n] = W[n,k] @ in[k].
/// Uploads `in`, launches matvecFused straight from the resident quantized
/// weight, downloads `out`. n/k come from the recorded tensor metadata.
fn gpuMatvec(model: *Model, ref: plan_mod.TensorRef, in: []const f32, out: []f32) Error!void {
    if (!ref.present()) return error.InvalidPlan;
    const idx = ref.index;
    const n = model.n[idx];
    const k = model.k[idx];
    if (in.len != k or out.len != n) return error.Capacity; // dim mismatch (distinct from missing ref)
    if (!cuda.uploadToGpu(model.d_in, in.ptr, in.len * @sizeOf(f32))) return error.UploadFailed;
    if (usesIntegerProjection(model, ref)) try prepareIntegerInput(model, model.d_in, in.len);
    try launchProjection(model, ref, model.d_in, model.d_out, k, n);
    if (!cuda.syncActiveStream()) return error.Sync;
    if (!cuda.downloadFromGpu(out.ptr, model.d_out, out.len * @sizeOf(f32))) return error.Download;
    for (out) |x| if (!math.isFinite(x)) return error.NonFinite;
}

/// One projection in a batched group: a weight ref and its host output slice.
const Proj = struct { ref: plan_mod.TensorRef, out: []f32 };

/// Batched fused matvec for independent projections that share the SAME input.
/// Uploads `in` to d_in ONCE, launches every projection (each reads d_in and
/// writes its own device buffer), syncs ONCE, then downloads all outputs. This
/// collapses N per-projection sync stalls into a single pipeline flush.
fn gpuMatvecGroup(model: *Model, in: []const f32, projs: []const Proj) Error!void {
    if (projs.len == 0 or projs.len > MAX_GROUP) return error.Capacity;
    if (!cuda.uploadToGpu(model.d_in, in.ptr, in.len * @sizeOf(f32))) return error.UploadFailed;
    for (projs) |projection| {
        if (usesIntegerProjection(model, projection.ref)) {
            try prepareIntegerInput(model, model.d_in, in.len);
            break;
        }
    }
    // Launch all projections onto the active stream (enqueue-only, no sync).
    for (projs, 0..) |p, i| {
        if (!p.ref.present()) return error.InvalidPlan;
        const idx = p.ref.index;
        const n = model.n[idx];
        const k = model.k[idx];
        if (in.len != k or p.out.len != n) return error.Capacity;
        const d_dst = if (i == 0) model.d_out else model.d_out_extra[i - 1];
        try launchProjection(model, p.ref, model.d_in, d_dst, k, n);
    }
    if (!cuda.syncActiveStream()) return error.Sync;
    // Download every output now that the whole group has completed.
    for (projs, 0..) |p, i| {
        const d_dst = if (i == 0) model.d_out else model.d_out_extra[i - 1];
        if (!cuda.downloadFromGpu(p.out.ptr, d_dst, p.out.len * @sizeOf(f32))) return error.Download;
        for (p.out) |x| if (!math.isFinite(x)) return error.NonFinite;
    }
}

// Module-static host buffers for de-interleaving fused attn Q/gate (avoid stack).
var q_contig_buf: [ATTN_Q]f32 = @splat(0);
var gate_contig_buf: [ATTN_Q]f32 = @splat(0);

// â”€â”€ Host helpers â”€â”€

/// Qwen3-Next RMSNorm uses a zero-centered weight: multiplier = (1 + weight).
/// If the GGUF converter did not bake the +1, set dbg_norm_plus_one=true.
pub var dbg_norm_plus_one: bool = false;

fn rmsNorm(in: []const f32, w: []const f32, out: []f32, eps: f32) void {
    // Accumulate the sum-of-squares in f64 to match ggml_rms_norm (which uses
    // ggml_float/double); f32 accumulation over 2560 elems drifts enough to
    // compound across 33 layers.
    var ss: f64 = 0;
    for (in) |x| ss += @as(f64, x) * @as(f64, x);
    const mean = ss / @as(f64, @floatFromInt(in.len));
    const inv: f32 = @floatCast(1.0 / @sqrt(mean + @as(f64, eps)));
    const bias: f32 = if (dbg_norm_plus_one) 1.0 else 0.0;
    for (out, in, w) |*o, x, wi| o.* = x * inv * (wi + bias);
}

fn tref(index: anytype, ref: plan_mod.TensorRef) *const gguf.TensorInfo {
    return &index.tensors[ref.index];
}

/// One GDN mixer layer (writes result added into work.hidden).
fn gdnLayer(
    model: *Model,
    plan: *const plan_mod.Plan,
    layer: *const plan_mod.Layer,
    gdn_layer_idx: usize,
    work: *Work,
    st: GdnState,
) Error!void {
    // 1. pre-mixer RMSNorm (weights served from the host cache, no per-token parse)
    const attn_norm_w = cachedVec(model, layer.attn_norm) orelse return error.InvalidPlan;
    rmsNorm(work.hidden[0..plan.hidden_size], attn_norm_w, work.normed[0..plan.hidden_size], plan.rms_norm_epsilon);
    if (gdn_layer_idx == 0) dbgFp("g.attn_norm", work.normed[0..plan.hidden_size]);
    // 2. projections (GPU): qkv[8192], z[4096], a_raw[32], b_raw[32]. All four
    // read work.normed, so batch them into one upload + one sync.
    try gpuMatvecGroup(model, work.normed[0..plan.hidden_size], &.{
        .{ .ref = layer.attn_qkv, .out = work.qkv[0..QKV_DIM] },
        .{ .ref = layer.attn_gate, .out = work.z[0..GDN_Z] },
        .{ .ref = layer.ssm_alpha, .out = work.a_raw[0..SSM_PROJ] },
        .{ .ref = layer.ssm_beta, .out = work.b_raw[0..SSM_PROJ] },
    });
    if (gdn_layer_idx == 0) dbgFp("g.z", work.z[0..GDN_Z]);
    // 3. depthwise causal conv1d + SiLU over the 8192 qkv channels (host).
    const conv_base = gdn_layer_idx * CONV_W * CONV_K;
    // conv1d weight (32768 f32) served from the host cache â€” this was the single
    // biggest per-token redundant parse.
    const conv1d_w = cachedVec(model, layer.ssm_conv1d) orelse return error.InvalidPlan;
    gdn.conv1dSilu(work.qkv[0..CONV_W], conv1d_w, st.conv[conv_base..][0 .. CONV_W * CONV_K], work.conv_out[0..CONV_W]) catch return error.InvalidPlan;
    // 4. split conv_out into Q[2048], K[2048], V[4096]
    const q = work.conv_out[0..GDN_KQ];
    const k = work.conv_out[GDN_KQ..][0..GDN_KQ];
    const v = work.conv_out[GDN_KQ * 2 ..][0..GDN_V];
    // 5. gates need ssm_a (A_log), ssm_dt.bias, and ssm_norm vectors (host cache).
    const a_log = cachedVec(model, layer.ssm_a) orelse return error.InvalidPlan;
    const dt_bias = cachedVec(model, layer.ssm_dt_bias) orelse return error.InvalidPlan;
    const ssm_norm_w = cachedVec(model, layer.ssm_norm) orelse return error.InvalidPlan;
    const output = work.tmp_hidden[0..plan.hidden_size];
    if (model.recurrence) |rec| {
        const input = &work.recurrence_inputs;
        input.qkv = work.conv_out;
        input.z = work.z;
        input.alpha = work.a_raw;
        input.beta = work.b_raw;
        @memcpy(&input.decay, a_log[0..SSM_PROJ]);
        @memcpy(&input.bias, dt_bias[0..SSM_PROJ]);
        @memcpy(&input.norm, ssm_norm_w[0..gdn_dims.head_dim]);
        try projectGpuRecurrence(model, rec, gdn_layer_idx, layer.ssm_out, input, plan.rms_norm_epsilon, output);
    } else {
        const rec_base = gdn_layer_idx * gdn_dims.stateElements();
        gdn.step(gdn_dims, q, k, v, &work.z, &work.a_raw, &work.b_raw, a_log[0..SSM_PROJ], dt_bias[0..SSM_PROJ], ssm_norm_w[0..gdn_dims.head_dim], plan.rms_norm_epsilon, st.recurrent[rec_base..][0..gdn_dims.stateElements()], &work.gdn_o) catch return error.InvalidPlan;
        try gpuMatvec(model, layer.ssm_out, &work.gdn_o, output);
    }
    if (gdn_layer_idx == 0) dbgFp("g.linear_out", work.tmp_hidden[0..plan.hidden_size]);
    for (work.hidden[0..plan.hidden_size], work.tmp_hidden[0..plan.hidden_size]) |*h, o| h.* += o;
    if (gdn_layer_idx == 0) dbgFp("g.attn_resid", work.hidden[0..plan.hidden_size]);
}

/// One full-attention layer (writes result added into work.hidden).
fn attnLayer(
    model: *Model,
    plan: *const plan_mod.Plan,
    layer: *const plan_mod.Layer,
    attn_layer_idx: usize,
    work: *Work,
    kv: AttnKv,
    context: usize,
    position: usize,
) Error!void {
    const attn_norm_w = cachedVec(model, layer.attn_norm) orelse return error.InvalidPlan;
    rmsNorm(work.hidden[0..plan.hidden_size], attn_norm_w, work.normed[0..plan.hidden_size], plan.rms_norm_epsilon);
    // Projections (GPU). attn_q is query+gate fused [8192]; k,v [1024]. All
    // three read work.normed â†’ batch into one upload + one sync.
    try gpuMatvecGroup(model, work.normed[0..plan.hidden_size], &.{
        .{ .ref = layer.attn_q, .out = work.q[0..ATTN_QG] },
        .{ .ref = layer.attn_k, .out = work.k[0..ATTN_KV] },
        .{ .ref = layer.attn_v, .out = work.v[0..ATTN_KV] },
    });
    try mixAttention(model, plan, layer, attn_layer_idx, &work.q, &work.k, &work.v, &work.attn_o, kv, context, position);
    // Output projection [4096->2560] (GPU), add residual.
    try gpuMatvec(model, layer.attn_output, work.attn_o[0..ATTN_Q], work.tmp_hidden[0..plan.hidden_size]);
    for (work.hidden[0..plan.hidden_size], work.tmp_hidden[0..plan.hidden_size]) |*h, o| h.* += o;
}

fn mixAttention(
    model: *const Model, plan: *const plan_mod.Plan, layer: *const plan_mod.Layer,
    attn_layer_idx: usize, query: []const f32, keys: []f32, values: []const f32,
    output: []f32, kv: AttnKv, context: usize, position: usize,
) Error!void {
    // attn_q is PER-HEAD interleaved [q_h0(hd), gate_h0(hd), q_h1(hd), ...]
    // (HF q_proj -> view(-1, head_dim*2).chunk(2)). De-interleave into
    // contiguous Q[4096] and gate[4096].
    const hd = attn_dims.head_dim;
    for (0..attn_dims.head_count) |h| {
        @memcpy(q_contig_buf[h * hd ..][0..hd], query[h * 2 * hd ..][0..hd]);
        @memcpy(gate_contig_buf[h * hd ..][0..hd], query[h * 2 * hd + hd ..][0..hd]);
    }
    const q = q_contig_buf[0..ATTN_Q];
    const gate = gate_contig_buf[0..ATTN_Q];
    const qnorm_w = cachedVec(model, layer.attn_q_norm) orelse return error.InvalidPlan;
    const knorm_w = cachedVec(model, layer.attn_k_norm) orelse return error.InvalidPlan;
    // Attention (host) into attn_o; this layer's KV slice.
    const kv_layer_elems = attn_dims.kvElements(context);
    const kv_slice = kv.data[attn_layer_idx * kv_layer_elems ..][0..kv_layer_elems];
    attn.step(attn_dims, q, keys, values, gate, qnorm_w[0..attn_dims.head_dim], knorm_w[0..attn_dims.head_dim], plan.rms_norm_epsilon, plan.rope_frequency_base, kv_slice, context, position, output) catch return error.InvalidPlan;
}

/// SwiGLU FFN (both layer kinds): post_attention_norm -> gate/up -> silu(gate)*up -> down.
fn ffnLayer(
    model: *Model,
    plan: *const plan_mod.Plan,
    layer: *const plan_mod.Layer,
    work: *Work,
) Error!void {
    const post_norm_w = cachedVec(model, layer.post_attention_norm) orelse return error.InvalidPlan;
    rmsNorm(work.hidden[0..plan.hidden_size], post_norm_w, work.normed[0..plan.hidden_size], plan.rms_norm_epsilon);
    const hidden_bytes = plan.hidden_size * @sizeOf(f32);
    if (!cuda.uploadToGpu(model.d_in, &work.normed, hidden_bytes)) return error.UploadFailed;
    try enqueueFeedForward(model, plan, layer);
    if (!cuda.syncActiveStream()) return error.Sync;
    if (!cuda.downloadFromGpu(&work.tmp_hidden, model.d_out, hidden_bytes)) return error.Download;
    for (work.tmp_hidden[0..plan.hidden_size]) |value| if (!math.isFinite(value)) return error.NonFinite;
    for (work.hidden[0..plan.hidden_size], work.tmp_hidden[0..plan.hidden_size]) |*h, o| h.* += o;
}

fn enqueueFeedForward(model: *Model, plan: *const plan_mod.Plan, layer: *const plan_mod.Layer) Error!void {
    const gate = model.d_out_extra[0];
    const up = model.d_out_extra[1];
    if (usesIntegerProjection(model, layer.ffn_gate) or usesIntegerProjection(model, layer.ffn_up))
        try prepareIntegerInput(model, model.d_in, plan.hidden_size);
    try projectDevice(model, layer.ffn_gate, model.d_in, gate, plan.hidden_size, plan.feed_forward_size);
    try projectDevice(model, layer.ffn_up, model.d_in, up, plan.hidden_size, plan.feed_forward_size);
    if (!kernels.applySwiGlu(model.kern, gate, up, plan.feed_forward_size)) return error.MatvecFailed;
    if (usesIntegerProjection(model, layer.ffn_down)) try prepareIntegerInput(model, gate, plan.feed_forward_size);
    try projectDevice(model, layer.ffn_down, gate, model.d_out, plan.feed_forward_size, plan.hidden_size);
}

fn projectDevice(model: *const Model, ref: plan_mod.TensorRef, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, cols: u32, rows: u32) Error!void {
    if (!ref.present()) return error.InvalidPlan;
    const idx = ref.index;
    if (model.k[idx] != cols or model.n[idx] != rows) return error.InvalidPlan;
    try launchProjection(model, ref, input, output, cols, rows);
}

/// Embedding lookup: dequantize row `token` of token_embd into work.hidden.
fn embedding(
    comptime tensor_capacity: usize,
    source: gguf.Source,
    index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan,
    token: u32,
    work: *Work,
) Error!void {
    const t = tref(index, plan.token_embedding);
    if (t.dimensions[0] != plan.hidden_size or token >= t.dimensions[1]) return error.InvalidPlan;
    const row_bytes: usize = @intCast(t.byte_size / t.dimensions[1]);
    const off = t.file_offset + @as(u64, token) * row_bytes;
    const bytes = source.view(off, row_bytes, 1) orelse return error.UploadFailed;
    switch (t.ggml_type) {
        12 => quantized.dequantizeQ4K(work.hidden[0..plan.hidden_size], bytes) catch return error.DequantFailed,
        14 => quantized.dequantizeQ6K(work.hidden[0..plan.hidden_size], bytes) catch return error.DequantFailed,
        else => return error.InvalidPlan,
    }
}

/// Debug bisect switches (dev only): make a mixer a no-op residual pass-through.
pub var dbg_skip_gdn: bool = false;
pub var dbg_skip_attn: bool = false;

/// Debug fingerprint capture: for the layer-by-layer diff against llama.cpp's
/// eval-callback. Records first-3, last-3, and sum of a vector under a label.
pub var dbg_fp_enable: bool = false;
pub const DbgFp = struct { label: [24]u8 = @splat(0), f0: f32 = 0, f1: f32 = 0, f2: f32 = 0, l0: f32 = 0, l1: f32 = 0, l2: f32 = 0, sum: f32 = 0 };
pub var dbg_fps: [80]DbgFp = @splat(.{});
pub var dbg_fp_count: usize = 0;

fn dbgFp(label: []const u8, v: []const f32) void {
    if (!dbg_fp_enable or dbg_fp_count >= dbg_fps.len or v.len < 6) return;
    var e = &dbg_fps[dbg_fp_count];
    e.* = .{};
    const n = @min(label.len, 23);
    @memcpy(e.label[0..n], label[0..n]);
    e.f0 = v[0];
    e.f1 = v[1];
    e.f2 = v[2];
    e.l0 = v[v.len - 3];
    e.l1 = v[v.len - 2];
    e.l2 = v[v.len - 1];
    var s: f32 = 0;
    for (v) |x| s += x;
    e.sum = s;
    dbg_fp_count += 1;
}

/// Run one token through the whole decoder and return the greedy argmax token.
/// `position` is the 0-based sequence index (must be < context).
pub fn forward(
    comptime tensor_capacity: usize,
    model: *Model,
    source: gguf.Source,
    index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan,
    work: *Work,
    kv: AttnKv,
    st: GdnState,
    context: usize,
    token: u32,
    position: usize,
    produce_logits: bool,
) Error!u32 {
    if (!model.ready) return error.GpuUnavailable;
    if (position >= context) return error.Capacity;

    if (dbg_fp_enable) dbg_fp_count = 0;
    try embedding(tensor_capacity, source, index, plan, token, work);
    dbgFp("embed", work.hidden[0..plan.hidden_size]);

    var attn_idx: usize = 0;
    var gdn_idx: usize = 0;
    for (0..plan.layer_count) |li| {
        const layer = &plan.layers[li];
        if (layer.kind == .full_attention) {
            if (!dbg_skip_attn) try attnLayer(model, plan, layer, attn_idx, work, kv, context, position);
            attn_idx += 1;
        } else {
            if (!dbg_skip_gdn) try gdnLayer(model, plan, layer, gdn_idx, work, st);
            gdn_idx += 1;
        }
        try ffnLayer(model, plan, layer, work);
        var lbl: [8]u8 = undefined;
        lbl[0] = 'L';
        const d0: u8 = @intCast((li / 10) % 10);
        const d1: u8 = @intCast(li % 10);
        lbl[1] = '0' + d0;
        lbl[2] = '0' + d1;
        dbgFp(lbl[0..3], work.hidden[0..plan.hidden_size]);
    }

    // Intermediate prefill positions don't need logits â€” skip the huge lm_head.
    if (!produce_logits) return 0;

    return finishLogits(model, plan, work);
}

fn finishLogits(model: *Model, plan: *const plan_mod.Plan, work: *Work) Error!u32 {
    // Final norm + lm_head.
    const out_norm_w = cachedVec(model, plan.output_norm) orelse return error.InvalidPlan;
    rmsNorm(work.hidden[0..plan.hidden_size], out_norm_w, work.normed[0..plan.hidden_size], plan.rms_norm_epsilon);
    try gpuMatvec(model, plan.output, work.normed[0..plan.hidden_size], work.logits[0..plan.vocabulary_size]);

    return greedyToken(work.logits[0..plan.vocabulary_size]);
}

fn greedyToken(logits: []const f32) u32 {
    var best: u32 = 0;
    var best_v: f32 = logits[0];
    for (logits[1..], 1..) |lv, i| {
        if (lv > best_v) {
            best_v = lv;
            best = @intCast(i);
        }
    }
    return best;
}

/// A layer-major prefill tile. Hidden states and projection results use
/// token-major storage, with only the active rows and dimensions occupied.
pub const PREFILL_TILE: usize = 64;
const PREFILL_WIDTH: usize = @max(FFN, HIDDEN, QKV_DIM, ATTN_QG);
pub const PrefillWork = struct {
    hidden: [PREFILL_TILE * HIDDEN]f32 = undefined,
    normed: [PREFILL_TILE * HIDDEN]f32 = undefined,
    mixed: [PREFILL_TILE * @as(usize, @max(ATTN_Q, GDN_V))]f32 = undefined,
    projection: [MAX_GROUP][PREFILL_TILE * @as(usize, @max(QKV_DIM, ATTN_QG))]f32 = undefined,
    recurrent: [PREFILL_TILE]RecurrenceInputs = undefined,
};

pub const PrefillDevice = struct {
    input: cuda.CUdeviceptr = 0,
    hidden: cuda.CUdeviceptr = 0,
    resident: ?kernels.ResidentKernels = null,
    kv: cuda.CUdeviceptr = 0,
    kv_context: usize = 0,
    kv_heads: usize = 0,
    kv_cell: CacheCell = .single,
    state_borrowed: bool = false,
    output: [MAX_GROUP]cuda.CUdeviceptr = @splat(0),
    weights: cuda.CUdeviceptr = 0, // allocated only for the cuBLAS fallback
    recurrence: cuda.CUdeviceptr = 0,
    conv: cuda.CUdeviceptr = 0,
    conv_count: usize = 0,
    vectors: cuda.CUdeviceptr = 0,
    integer_input: cuda.CUdeviceptr = 0,
    /// A tile's places on three axes, once there was a picture.
    turns: cuda.CUdeviceptr = 0,
    weight_capacity: usize = 0,

    pub fn init(model: *const Model, plan: *const plan_mod.Plan) Error!PrefillDevice {
        const hidden: usize = plan.hidden_size;
        const ffn: usize = plan.feed_forward_size;
        if (hidden == 0 or hidden > HIDDEN or ffn == 0 or ffn > FFN) return error.InvalidPlan;
        var device: PrefillDevice = .{
            .weight_capacity = hidden * @max(ffn, QKV_DIM, ATTN_QG),
        };
        errdefer device.deinit();
        const tile_bytes = PREFILL_TILE * PREFILL_WIDTH * @sizeOf(f32);
        if (!kernels.fusedPrefillAvailable(model.kern)) {
            device.weights = cuda.gpuAlloc(device.weight_capacity * @sizeOf(f32));
            if (device.weights == 0) return error.UploadFailed;
        }
        device.input = cuda.gpuAlloc(tile_bytes);
        if (kernels.int8PrefillAvailable(model.kern))
            device.integer_input = cuda.gpuAlloc(kernels.int8PrefillBytes(PREFILL_WIDTH, PREFILL_TILE));
        if (device.integer_input == 0) {
            for (model.packed_weight[0..model.count]) |swizzled| if (swizzled) return error.UploadFailed;
        }
        if (model.recurrence) |rec| {
            if (rec.kernel.tile_device != null and rec.kernel.prefill_conv != null) {
                for (plan.layers[0..plan.layer_count]) |layer| {
                    if (layer.kind == .gdn) device.conv_count += CONV_W * CONV_K;
                }
                if (device.conv_count != 0) {
                    device.conv = cuda.gpuAlloc(device.conv_count * @sizeOf(f32));
                    device.vectors = cuda.gpuAlloc(model.vec_used * @sizeOf(f32));
                    if (device.conv == 0 or device.vectors == 0) return error.UploadFailed;
                    try batchUpload(device.vectors, model.vec_pool[0..model.vec_used]);
                    if (!dbg_norm_plus_one and !dbg_fp_enable) {
                        device.resident = kernels.ResidentKernels.bind(rec.kernel.module);
                        if (device.resident != null) {
                            device.hidden = cuda.gpuAlloc(PREFILL_TILE * hidden * @sizeOf(f32));
                            if (device.hidden == 0) device.resident = null;
                        }
                    }
                }
            }
        }
        if (device.conv == 0) {
            device.recurrence = cuda.gpuAlloc(PREFILL_TILE * @sizeOf(RecurrenceInputs));
        }
        if (device.input == 0 or (device.recurrence == 0 and device.conv == 0)) return error.UploadFailed;
        for (&device.output) |*buffer| {
            buffer.* = cuda.gpuAlloc(tile_bytes);
            if (buffer.* == 0) return error.UploadFailed;
        }
        return device;
    }

    pub fn deinit(device: *PrefillDevice) void {
        cuda.gpuFree(device.weights);
        cuda.gpuFree(device.input);
        cuda.gpuFree(device.hidden);
        cuda.gpuFree(device.integer_input);
        cuda.gpuFree(device.recurrence);
        cuda.gpuFree(device.turns);
        if (!device.state_borrowed) {
            cuda.gpuFree(device.kv);
            cuda.gpuFree(device.conv);
            cuda.gpuFree(device.vectors);
        }
        for (device.output) |buffer| cuda.gpuFree(buffer);
        device.* = .{};
    }

    /// Opt in to device KV and convolution handoff. The default prefill
    /// contract still produces the caller's host cache.
    pub fn enableDeviceAttention(device: *PrefillDevice, context: usize, plan: *const plan_mod.Plan) void {
        device.enableDeviceAttentionOf(.single, context, plan);
    }

    /// `kv` stays 0 when the kernels or the memory for it are missing.
    pub fn enableDeviceAttentionOf(device: *PrefillDevice, cell: CacheCell, context: usize, plan: *const plan_mod.Plan) void {
        const kern = device.resident orelse return;
        if (device.kv != 0 or attn.dbg_disable_rope or dbg_skip_attn or dbg_skip_gdn) return;
        if (context == 0 or context > cell.maxContext() or (cell == .half and kern.half == null)) return;
        var layers: usize = 0;
        for (plan.layers[0..plan.layer_count]) |layer| {
            if (layer.kind == .full_attention) layers += 1;
        }
        if (layers == 0) return;
        const head_count = layers * attn_dims.kv_head_count * 2;
        device.kv = cuda.gpuAlloc(head_count * context * attn_dims.head_dim * cell.bytes());
        if (device.kv == 0) return;
        device.kv_cell = cell;
        device.kv_context = context;
        device.kv_heads = head_count;
    }

    /// Restore the caller-owned caches if resident decode cannot start.
    pub fn exportState(device: *const PrefillDevice, host_kv: AttnKv, state: GdnState, filled: usize) Error!void {
        if (device.kv == 0) return;
        if (device.kv_cell != .single) return error.InvalidPlan;
        const stride = device.kv_context * attn_dims.head_dim;
        if (filled > device.kv_context or host_kv.data.len < device.kv_heads * stride or state.conv.len < device.conv_count)
            return error.Capacity;
        try batchDownload(device.conv, state.conv[0..device.conv_count]);
        for (0..device.kv_heads) |head| {
            const offset = head * stride;
            try batchDownload(device.kv + offset * @sizeOf(f32), host_kv.data[offset..][0 .. filled * attn_dims.head_dim]);
        }
    }
};

const BatchProjection = struct { ref: plan_mod.TensorRef, output: cuda.CUdeviceptr, width: usize };

fn batchProjectGroup(model: *const Model, device: *const PrefillDevice, input: cuda.CUdeviceptr, count: usize, k: usize, group: []const BatchProjection) Error!void {
    var integer_ready = false;
    for (group) |item| {
        try batchProject(model, device, item.ref, input, item.output, count, k, item.width, &integer_ready);
    }
}

fn batchProject(model: *const Model, device: *const PrefillDevice, ref: plan_mod.TensorRef, input: cuda.CUdeviceptr, output: cuda.CUdeviceptr, count: usize, k: usize, n: usize, integer_ready: *bool) Error!void {
    if (!ref.present() or k % kernels.QK_K != 0 or k * n > device.weight_capacity) return error.InvalidPlan;
    const idx = ref.index;
    if (model.k[idx] != k or model.n[idx] != n) return error.InvalidPlan;
    if (device.integer_input != 0 and (model.ty[idx] == .q4_k or model.packed_weight[idx])) {
        if (!integer_ready.*) {
            if (!kernels.int8PrefillInput(model.kern, input, device.integer_input, k, count)) return error.MatvecFailed;
            integer_ready.* = true;
        }
        const projected = if (model.packed_weight[idx])
            kernels.packedPrefill(model.kern, model.ty[idx], model.dptr[idx], device.integer_input, output, count, k, n)
        else
            kernels.int8PrefillQ4(model.kern, model.dptr[idx], device.integer_input, output, count, k, n);
        if (!projected) return error.MatvecFailed;
        return;
    }
    if (device.weights == 0) {
        if (!kernels.fusedPrefill(model.kern, model.ty[idx], model.dptr[idx], input, output, count, k, n))
            return error.MatvecFailed;
        return;
    }
    if (!kernels.dequant(model.kern, model.ty[idx], model.dptr[idx], device.weights, @intCast(k * n / kernels.QK_K)))
        return error.MatvecFailed;
    if (!cuda.gemmDevChecked(output, input, device.weights, count, k, n)) return error.MatvecFailed;
}

fn batchUpload(device: cuda.CUdeviceptr, values: []const f32) Error!void {
    if (!cuda.uploadToGpu(device, values.ptr, values.len * @sizeOf(f32))) return error.UploadFailed;
}

fn batchDownload(device: cuda.CUdeviceptr, values: []f32) Error!void {
    if (!cuda.downloadFromGpu(values.ptr, device, values.len * @sizeOf(f32))) return error.Download;
    for (values) |value| if (!math.isFinite(value)) return error.NonFinite;
}

fn batchNormalize(model: *const Model, device: *const PrefillDevice, plan: *const plan_mod.Plan, ref: plan_mod.TensorRef, work: *PrefillWork, count: usize) Error!void {
    if (device.resident) |kern| {
        if (!kern.normalizeRows(device.hidden, try prefillVector(device, model, ref), device.input, plan.hidden_size, @intCast(count), plan.rms_norm_epsilon))
            return error.MatvecFailed;
        return;
    }
    const weights = cachedVec(model, ref) orelse return error.InvalidPlan;
    const width: usize = plan.hidden_size;
    for (0..count) |i| {
        const offset = i * width;
        rmsNorm(work.hidden[offset..][0..width], weights, work.normed[offset..][0..width], plan.rms_norm_epsilon);
    }
    try batchUpload(device.input, work.normed[0 .. count * width]);
}

fn batchResidual(device: *const PrefillDevice, value: cuda.CUdeviceptr, work: *PrefillWork, len: usize) Error!void {
    if (device.resident) |kern| {
        if (!kern.addResidual(device.hidden, value, @intCast(len))) return error.MatvecFailed;
        return;
    }
    if (!cuda.syncActiveStream()) return error.Sync;
    try batchDownload(value, work.normed[0..len]);
    for (work.hidden[0..len], work.normed[0..len]) |*hidden, residual| hidden.* += residual;
}

fn prefillAttention(model: *const Model, device: *const PrefillDevice, plan: *const plan_mod.Plan, layer: *const plan_mod.Layer, index: usize, work: *PrefillWork, kv: AttnKv, context: usize, start: usize, count: usize, turns: cuda.CUdeviceptr) Error!void {
    const width: usize = plan.hidden_size;
    try batchProjectGroup(model, device, device.input, count, width, &.{
        .{ .ref = layer.attn_q, .output = device.output[0], .width = ATTN_QG },
        .{ .ref = layer.attn_k, .output = device.output[1], .width = ATTN_KV },
        .{ .ref = layer.attn_v, .output = device.output[2], .width = ATTN_KV },
    });
    if (device.kv != 0) {
        const kern = device.resident orelse return error.InvalidPlan;
        if (!kern.attend(.{
            .query_gate = device.output[0],
            .key = device.output[1],
            .value = device.output[2],
            .query_weight = try prefillVector(device, model, layer.attn_q_norm),
            .key_weight = try prefillVector(device, model, layer.attn_k_norm),
            .query = device.output[3],
            .kv = device.kv + index * attn_dims.kvElements(context) * device.kv_cell.bytes(),
            .half = device.kv_cell == .half,
            .output = device.input,
            .context = @intCast(context),
            .start = @intCast(start),
            .tokens = @intCast(count),
            .epsilon = plan.rms_norm_epsilon,
            .rope_base = plan.rope_frequency_base,
            .turns = turns,
        })) return error.MatvecFailed;
        try batchProjectGroup(model, device, device.input, count, ATTN_Q, &.{.{ .ref = layer.attn_output, .output = device.output[0], .width = width }});
        return;
    }
    if (!cuda.syncActiveStream()) return error.Sync;
    try batchDownload(device.output[0], work.projection[0][0 .. count * ATTN_QG]);
    try batchDownload(device.output[1], work.projection[1][0 .. count * ATTN_KV]);
    try batchDownload(device.output[2], work.projection[2][0 .. count * ATTN_KV]);

    for (0..count) |i| {
        try mixAttention(model, plan, layer, index, work.projection[0][i * ATTN_QG ..][0..ATTN_QG],
            work.projection[1][i * ATTN_KV ..][0..ATTN_KV], work.projection[2][i * ATTN_KV ..][0..ATTN_KV],
            work.mixed[i * ATTN_Q ..][0..ATTN_Q], kv, context, start + i);
    }
    try batchUpload(device.input, work.mixed[0 .. count * ATTN_Q]);
    try batchProjectGroup(model, device, device.input, count, ATTN_Q, &.{.{ .ref = layer.attn_output, .output = device.output[0], .width = width }});
}

fn prefillVector(device: *const PrefillDevice, model: *const Model, ref: plan_mod.TensorRef) Error!cuda.CUdeviceptr {
    if (!ref.present() or model.vec_len[ref.index] == 0) return error.InvalidPlan;
    return device.vectors + @as(usize, model.vec_off[ref.index]) * @sizeOf(f32);
}

fn prefillRecurrence(model: *const Model, device: *const PrefillDevice, plan: *const plan_mod.Plan, layer: *const plan_mod.Layer, index: usize, work: *PrefillWork, state: GdnState, count: usize) Error!void {
    const recurrence = model.recurrence orelse return error.GpuUnavailable;
    const width: usize = plan.hidden_size;
    try batchProjectGroup(model, device, device.input, count, width, &.{
        .{ .ref = layer.attn_qkv, .output = device.output[0], .width = QKV_DIM },
        .{ .ref = layer.attn_gate, .output = device.output[1], .width = GDN_Z },
        .{ .ref = layer.ssm_alpha, .output = device.output[2], .width = SSM_PROJ },
        .{ .ref = layer.ssm_beta, .output = device.output[3], .width = SSM_PROJ },
    });
    if (device.conv != 0) {
        const stride = gdn_dims.stateElements() * @sizeOf(f32);
        if (index >= recurrence.state_bytes / stride) return error.InvalidPlan;
        if (!kernels.launchGdnDevice(recurrence.kernel, .{
            .qkv = device.output[0], .z = device.output[1], .alpha = device.output[2], .beta = device.output[3],
            .decay = try prefillVector(device, model, layer.ssm_a),
            .bias = try prefillVector(device, model, layer.ssm_dt_bias),
            .norm = try prefillVector(device, model, layer.ssm_norm),
            .filter = try prefillVector(device, model, layer.ssm_conv1d),
            .conv_state = device.conv + index * CONV_W * CONV_K * @sizeOf(f32),
            .state = recurrence.state + index * stride, .output = device.input,
            .tokens = @intCast(count), .epsilon = plan.rms_norm_epsilon,
        })) return error.MatvecFailed;
        try batchProjectGroup(model, device, device.input, count, GDN_V, &.{.{ .ref = layer.ssm_out, .output = device.output[0], .width = width }});
        return;
    }
    if (!cuda.syncActiveStream()) return error.Sync;
    try batchDownload(device.output[0], work.projection[0][0 .. count * QKV_DIM]);
    try batchDownload(device.output[1], work.projection[1][0 .. count * GDN_Z]);
    try batchDownload(device.output[2], work.projection[2][0 .. count * SSM_PROJ]);
    try batchDownload(device.output[3], work.projection[3][0 .. count * SSM_PROJ]);

    const decay = cachedVec(model, layer.ssm_a) orelse return error.InvalidPlan;
    const bias = cachedVec(model, layer.ssm_dt_bias) orelse return error.InvalidPlan;
    const norm = cachedVec(model, layer.ssm_norm) orelse return error.InvalidPlan;
    const filter = cachedVec(model, layer.ssm_conv1d) orelse return error.InvalidPlan;
    const conv_state = state.conv[index * CONV_W * CONV_K ..][0 .. CONV_W * CONV_K];
    for (work.recurrent[0..count], 0..) |*inputs, i| {
        gdn.conv1dSilu(work.projection[0][i * QKV_DIM ..][0..QKV_DIM], filter, conv_state, &inputs.qkv) catch return error.InvalidPlan;
        @memcpy(&inputs.z, work.projection[1][i * GDN_Z ..][0..GDN_Z]);
        @memcpy(&inputs.alpha, work.projection[2][i * SSM_PROJ ..][0..SSM_PROJ]);
        @memcpy(&inputs.beta, work.projection[3][i * SSM_PROJ ..][0..SSM_PROJ]);
        @memcpy(&inputs.decay, decay[0..SSM_PROJ]);
        @memcpy(&inputs.bias, bias[0..SSM_PROJ]);
        @memcpy(&inputs.norm, norm[0..gdn_dims.head_dim]);
    }
    const recurrence_bytes = std.mem.sliceAsBytes(work.recurrent[0..count]);
    if (!cuda.uploadToGpu(device.recurrence, recurrence_bytes.ptr, recurrence_bytes.len)) return error.UploadFailed;
    for (0..count) |i| {
        try enqueueRecurrence(recurrence, index, device.recurrence + i * @sizeOf(RecurrenceInputs),
            device.output[1] + i * GDN_V * @sizeOf(f32), plan.rms_norm_epsilon);
    }
    try batchProjectGroup(model, device, device.output[1], count, GDN_V, &.{.{ .ref = layer.ssm_out, .output = device.output[0], .width = width }});
}

fn prefillFfn(model: *const Model, device: *const PrefillDevice, plan: *const plan_mod.Plan, layer: *const plan_mod.Layer, work: *PrefillWork, count: usize) Error!void {
    const width: usize = plan.hidden_size;
    const ffn: usize = plan.feed_forward_size;
    try batchNormalize(model, device, plan, layer.post_attention_norm, work, count);
    try batchProjectGroup(model, device, device.input, count, width, &.{
        .{ .ref = layer.ffn_gate, .output = device.output[0], .width = ffn },
        .{ .ref = layer.ffn_up, .output = device.output[1], .width = ffn },
    });
    if (!kernels.applySwiGlu(model.kern, device.output[0], device.output[1], @intCast(count * ffn)))
        return error.MatvecFailed;
    try batchProjectGroup(model, device, device.output[0], count, ffn, &.{.{ .ref = layer.ffn_down, .output = device.output[2], .width = width }});
    try batchResidual(device, device.output[2], work, count * width);
}

/// What a conversation with pictures adds to its tokens. Some of them stand
/// for a part of a picture: those numbers are above the vocabulary.
pub const Pictures = struct {
    context: *const anyopaque,
    /// The embedding of such a token; null to give up. Asked in order.
    row: *const fn (*const anyopaque, u32) ?[]const f32,
    is_part: *const fn (u32) bool,
    /// Time, row and column of every token of the prompt, text included.
    turns: []const [3]i32,
};

/// A token of a conversation with pictures, for decode.
pub const Placed = struct { row: ?[]const f32 = null, turn: [3]i32 };

/// Fill recurrent and KV state and return logits for the final prompt token.
/// Each layer consumes a tile in order. With device attention enabled,
/// takePrefill hands the cache to resident decode, or exportState can recover
/// the cache slices for the host-assisted path.
pub fn prefill(
    comptime tensor_capacity: usize,
    model: *Model, device: *const PrefillDevice, source: gguf.Source, index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan, scratch: *PrefillWork, work: *Work, kv: AttnKv, state: GdnState,
    context: usize, tokens: []const u32,
) Error!u32 {
    return prefillWith(tensor_capacity, model, device, source, index, plan, scratch, work, kv, state, context, 0, tokens, null);
}

/// `prefill` for a conversation with pictures. Needs device attention.
pub fn prefillPictured(
    comptime tensor_capacity: usize,
    model: *Model, device: *PrefillDevice, source: gguf.Source, index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan, scratch: *PrefillWork, work: *Work, kv: AttnKv, state: GdnState,
    context: usize, tokens: []const u32, pictures: Pictures,
) Error!u32 {
    return prefillFrom(tensor_capacity, model, device, source, index, plan, scratch, work, kv, state, context, 0, tokens, pictures);
}

/// `prefill` for tokens that come after the first `from` of a conversation,
/// whose state and caches are on the device. Needs device attention unless
/// `from` is 0 and there are no pictures.
pub fn prefillFrom(
    comptime tensor_capacity: usize,
    model: *Model, device: *PrefillDevice, source: gguf.Source, index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan, scratch: *PrefillWork, work: *Work, kv: AttnKv, state: GdnState,
    context: usize, from: usize, tokens: []const u32, given: ?Pictures,
) Error!u32 {
    if (from != 0 and (device.kv == 0 or device.conv == 0)) return error.GpuUnavailable;
    const pictures = given orelse return prefillWith(tensor_capacity, model, device, source, index, plan, scratch, work, kv, state, context, from, tokens, null);
    const kern = device.resident orelse return error.GpuUnavailable;
    if (device.kv == 0 or kern.attention_prepare_pictured == null) return error.GpuUnavailable;
    if (pictures.turns.len != tokens.len) return error.Capacity;
    if (device.turns == 0) device.turns = cuda.gpuAlloc(PREFILL_TILE * 3 * @sizeOf(i32));
    if (device.turns == 0) return error.UploadFailed;
    return prefillWith(tensor_capacity, model, device, source, index, plan, scratch, work, kv, state, context, from, tokens, pictures);
}

fn prefillWith(
    comptime tensor_capacity: usize,
    model: *Model, device: *const PrefillDevice, source: gguf.Source, index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan, scratch: *PrefillWork, work: *Work, kv: AttnKv, state: GdnState,
    context: usize, from: usize, tokens: []const u32, pictures: ?Pictures,
) Error!u32 {
    if (!model.ready or device.input == 0) return error.GpuUnavailable;
    if (tokens.len == 0 or from > context or tokens.len > context - from) return error.Capacity;
    if (device.kv != 0 and device.kv_context != context) return error.InvalidPlan;
    const width: usize = plan.hidden_size;
    if (device.conv != 0) {
        if (state.conv.len < device.conv_count) return error.Capacity;
        if (from == 0) try batchUpload(device.conv, state.conv[0..device.conv_count]);
    }
    var start: usize = 0;
    while (start < tokens.len) {
        const tile = tokens[start..][0..@min(tokens.len - start, PREFILL_TILE)];
        for (tile, 0..) |token, i| {
            if (pictures) |shown| if (shown.is_part(token)) {
                const row = shown.row(shown.context, token) orelse return error.UploadFailed;
                if (row.len != width) return error.InvalidPlan;
                @memcpy(scratch.hidden[i * width ..][0..width], row);
                continue;
            };
            try embedding(tensor_capacity, source, index, plan, token, work);
            @memcpy(scratch.hidden[i * width ..][0..width], work.hidden[0..width]);
        }
        if (device.resident != null) try batchUpload(device.hidden, scratch.hidden[0 .. tile.len * width]);
        if (pictures) |shown| {
            if (!cuda.uploadToGpu(device.turns, shown.turns[start..].ptr, tile.len * @sizeOf([3]i32))) return error.UploadFailed;
        }

        var attention_index: usize = 0;
        var recurrence_index: usize = 0;
        for (plan.layers[0..plan.layer_count]) |*layer| {
            try batchNormalize(model, device, plan, layer.attn_norm, scratch, tile.len);
            if (layer.kind == .full_attention) {
                try prefillAttention(model, device, plan, layer, attention_index, scratch, kv, context, from + start, tile.len, if (pictures != null) device.turns else 0);
                attention_index += 1;
            } else {
                try prefillRecurrence(model, device, plan, layer, recurrence_index, scratch, state, tile.len);
                recurrence_index += 1;
            }
            try batchResidual(device, device.output[0], scratch, tile.len * width);
            try prefillFfn(model, device, plan, layer, scratch, tile.len);
        }

        if (device.resident != null) {
            if (!cuda.syncActiveStream()) return error.Sync;
            if (start + tile.len == tokens.len)
                try batchDownload(device.hidden + (tile.len - 1) * width * @sizeOf(f32), work.hidden[0..width]);
        } else @memcpy(work.hidden[0..width], scratch.hidden[(tile.len - 1) * width ..][0..width]);
        start += tile.len;
    }
    if (device.conv != 0 and device.kv == 0) try batchDownload(device.conv, state.conv[0..device.conv_count]);
    return finishLogits(model, plan, work);
}

/// Owns decode's attention and convolution caches. GDN recurrent matrices
/// stay on the model. The prefill device can hand off its caches directly.
pub const ResidentDecode = struct {
    kern: kernels.ResidentKernels,
    hidden: cuda.CUdeviceptr = 0,
    vectors: cuda.CUdeviceptr = 0,
    conv: cuda.CUdeviceptr = 0,
    kv: cuda.CUdeviceptr = 0,
    kv_cell: CacheCell = .single,
    /// Where the blocks of one head's attention meet, for a half cache.
    pieces: cuda.CUdeviceptr = 0,
    context: usize,
    position: usize,
    position_input: cuda.CUdeviceptr = 0,
    graph: ?cuda.CapturedGraph = null,
    capture_attempted: bool = false,
    graph_greedy: bool = false,
    /// Set before each token of a conversation with pictures, and null for
    /// one of text alone.
    placed: ?Placed = null,
    graph_pictured: bool = false,

    pub fn init(model: *const Model, plan: *const plan_mod.Plan, host_kv: AttnKv, state: GdnState, context: usize, filled: usize) Error!ResidentDecode {
        if (!model.ready or dbg_norm_plus_one or dbg_fp_enable or dbg_skip_attn or dbg_skip_gdn or attn.dbg_disable_rope)
            return error.GpuUnavailable;
        const recurrence = model.recurrence orelse return error.GpuUnavailable;
        if (filled == 0 or filled > context or context > MAX_CONTEXT) return error.Capacity;
        var attention_layers: usize = 0;
        for (plan.layers[0..plan.layer_count]) |layer| {
            if (layer.kind == .full_attention) attention_layers += 1;
        }
        const gdn_layers = plan.layer_count - attention_layers;
        const convolution_count = gdn_layers * CONV_W * CONV_K;
        const kv_layer_count = attn_dims.kvElements(context);
        const kv_count = attention_layers * kv_layer_count;
        if (state.conv.len < convolution_count or host_kv.data.len < kv_count) return error.Capacity;
        var device: ResidentDecode = .{
            .kern = kernels.ResidentKernels.bind(recurrence.kernel.module) orelse return error.KernelCompile,
            .context = context, .position = filled,
        };
        errdefer device.deinit();

        device.hidden = try allocFloats(plan.hidden_size);
        device.position_input = try allocFloats(4); // the place, then three turns
        device.vectors = try allocFloats(model.vec_used);
        try batchUpload(device.vectors, model.vec_pool[0..model.vec_used]);
        if (convolution_count != 0) {
            device.conv = try allocFloats(convolution_count);
            try batchUpload(device.conv, state.conv[0..convolution_count]);
        }
        if (kv_count != 0) {
            device.kv = try allocFloats(kv_count);
            const head_stride = context * attn_dims.head_dim;
            for (0..kv_count / head_stride) |head| {
                const offset = head * head_stride;
                try batchUpload(device.kv + offset * @sizeOf(f32), host_kv.data[offset..][0 .. filled * attn_dims.head_dim]);
            }
        }
        return device;
    }

    pub fn takePrefill(prefill_device: *PrefillDevice, plan: *const plan_mod.Plan, filled: usize) Error!ResidentDecode {
        if (prefill_device.state_borrowed or prefill_device.kv == 0 or prefill_device.conv == 0) return error.GpuUnavailable;
        if (filled == 0 or filled > prefill_device.kv_context) return error.Capacity;
        const kern = prefill_device.resident orelse return error.GpuUnavailable;
        var device: ResidentDecode = .{ .kern = kern, .kv_cell = prefill_device.kv_cell, .context = prefill_device.kv_context, .position = filled };
        errdefer device.deinit();
        if (device.kv_cell == .half) device.pieces = try allocFloats(kernels.attentionPartsBytes() / @sizeOf(f32));
        device.hidden = try allocFloats(plan.hidden_size);
        device.position_input = try allocFloats(4); // the place, then three turns
        device.vectors = prefill_device.vectors;
        device.conv = prefill_device.conv;
        device.kv = prefill_device.kv;
        prefill_device.vectors = 0;
        prefill_device.conv = 0;
        prefill_device.kv = 0;
        return device;
    }

    /// Decode owns the persistent caches and prefill borrows them on
    /// subsequent turns of the same context capacity. Destroy both
    /// devices before changing the capacity or unloading the model.
    pub fn sharePrefill(prefill_device: *PrefillDevice, plan: *const plan_mod.Plan, filled: usize) Error!ResidentDecode {
        const device = try takePrefill(prefill_device, plan, filled);
        prefill_device.kv = device.kv;
        prefill_device.conv = device.conv;
        prefill_device.vectors = device.vectors;
        prefill_device.state_borrowed = true;
        return device;
    }

    pub fn deinit(device: *ResidentDecode) void {
        if (device.graph) |graph| graph.deinit();
        cuda.gpuFree(device.position_input);
        cuda.gpuFree(device.pieces);
        cuda.gpuFree(device.hidden);
        cuda.gpuFree(device.vectors);
        cuda.gpuFree(device.conv);
        cuda.gpuFree(device.kv);
    }

    fn allocFloats(count: usize) Error!cuda.CUdeviceptr {
        const ptr = cuda.gpuAlloc(count * @sizeOf(f32));
        return if (ptr != 0) ptr else error.UploadFailed;
    }

    fn vector(device: *const ResidentDecode, model: *const Model, ref: plan_mod.TensorRef) Error!cuda.CUdeviceptr {
        if (!ref.present() or model.vec_len[ref.index] == 0) return error.InvalidPlan;
        return device.vectors + @as(usize, model.vec_off[ref.index]) * @sizeOf(f32);
    }

    fn normalize(device: *const ResidentDecode, model: *const Model, plan: *const plan_mod.Plan, ref: plan_mod.TensorRef) Error!void {
        const weights = try device.vector(model, ref);
        if (!device.kern.normalize(device.hidden, weights, model.d_in, plan.hidden_size, plan.rms_norm_epsilon)) return error.MatvecFailed;
    }

    fn add(device: *const ResidentDecode, value: cuda.CUdeviceptr, width: u32) Error!void {
        if (!device.kern.addResidual(device.hidden, value, width)) return error.MatvecFailed;
    }
};

fn residentAttention(device: *const ResidentDecode, model: *Model, plan: *const plan_mod.Plan, layer: *const plan_mod.Layer, index: usize) Error!void {
    const input_width = plan.hidden_size;
    if (usesIntegerProjection(model, layer.attn_q) or usesIntegerProjection(model, layer.attn_k) or usesIntegerProjection(model, layer.attn_v))
        try prepareIntegerInput(model, model.d_in, input_width);
    try projectDevice(model, layer.attn_q, model.d_in, model.d_out, input_width, ATTN_QG);
    try projectDevice(model, layer.attn_k, model.d_in, model.d_out_extra[0], input_width, ATTN_KV);
    try projectDevice(model, layer.attn_v, model.d_in, model.d_out_extra[1], input_width, ATTN_KV);
    const mixed = model.d_out_extra[2];
    if (!device.kern.attend(.{
        .query_gate = model.d_out, .key = model.d_out_extra[0], .value = model.d_out_extra[1],
        .query_weight = try device.vector(model, layer.attn_q_norm),
        .key_weight = try device.vector(model, layer.attn_k_norm),
        .query = model.d_in, .kv = device.kv + index * attn_dims.kvElements(device.context) * device.kv_cell.bytes(),
        .half = device.kv_cell == .half, .pieces = device.pieces,
        .output = mixed, .context = @intCast(device.context), .position = device.position_input,
        .turns = if (device.placed != null) device.position_input + @sizeOf(i32) else 0,
        .epsilon = plan.rms_norm_epsilon, .rope_base = plan.rope_frequency_base,
    })) return error.MatvecFailed;
    if (usesIntegerProjection(model, layer.attn_output)) try prepareIntegerInput(model, mixed, ATTN_Q);
    try projectDevice(model, layer.attn_output, mixed, model.d_out, ATTN_Q, input_width);
}

fn residentRecurrence(device: *const ResidentDecode, model: *Model, plan: *const plan_mod.Plan, layer: *const plan_mod.Layer, index: usize) Error!void {
    const rec = model.recurrence orelse return error.InvalidPlan;
    const input_width = plan.hidden_size;
    if (usesIntegerProjection(model, layer.attn_qkv) or usesIntegerProjection(model, layer.attn_gate) or
        usesIntegerProjection(model, layer.ssm_alpha) or usesIntegerProjection(model, layer.ssm_beta))
        try prepareIntegerInput(model, model.d_in, input_width);
    const qkv = model.d_out;
    try projectDevice(model, layer.attn_qkv, model.d_in, qkv, input_width, QKV_DIM);
    try projectDevice(model, layer.attn_gate, model.d_in, model.d_out_extra[0], input_width, GDN_Z);
    try projectDevice(model, layer.ssm_alpha, model.d_in, model.d_out_extra[1], input_width, SSM_PROJ);
    try projectDevice(model, layer.ssm_beta, model.d_in, model.d_out_extra[2], input_width, SSM_PROJ);
    const filter = try device.vector(model, layer.ssm_conv1d);
    const convolution_state = device.conv + index * CONV_W * CONV_K * @sizeOf(f32);
    if (!device.kern.convolve(qkv, filter, convolution_state, CONV_W)) return error.MatvecFailed;

    const stride = gdn_dims.stateElements() * @sizeOf(f32);
    if (index >= rec.state_bytes / stride) return error.InvalidPlan;
    if (!kernels.launchGdn(
        rec.kernel, gdn_dims, qkv, qkv + GDN_KQ * @sizeOf(f32), qkv + 2 * GDN_KQ * @sizeOf(f32),
        model.d_out_extra[0], model.d_out_extra[1], model.d_out_extra[2],
        try device.vector(model, layer.ssm_a), try device.vector(model, layer.ssm_dt_bias),
        try device.vector(model, layer.ssm_norm), rec.state + index * stride, model.d_in, plan.rms_norm_epsilon,
    )) return error.MatvecFailed;
    if (usesIntegerProjection(model, layer.ssm_out)) try prepareIntegerInput(model, model.d_in, GDN_V);
    try projectDevice(model, layer.ssm_out, model.d_in, model.d_out, GDN_V, input_width);
}

/// Decode one token with GPU-resident intermediate activations. CPU handles
/// embedding lookup and the caller's sampling of the final logits.
pub fn forwardResident(
    comptime tensor_capacity: usize,
    model: *Model, device: *ResidentDecode, source: gguf.Source, index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan, work: *Work, token: u32,
) Error!u32 {
    return forwardResidentMode(tensor_capacity, model, device, source, index, plan, work, token, false);
}

/// Greedy decoding reads back one score key instead of the vocabulary.
/// The caller must not consume work.logits after this entry point.
pub fn forwardResidentGreedy(
    comptime tensor_capacity: usize,
    model: *Model, device: *ResidentDecode, source: gguf.Source, index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan, work: *Work, token: u32,
) Error!u32 {
    return forwardResidentMode(tensor_capacity, model, device, source, index, plan, work, token, true);
}

fn forwardResidentMode(
    comptime tensor_capacity: usize,
    model: *Model, device: *ResidentDecode, source: gguf.Source, index: *const gguf.Index(tensor_capacity),
    plan: *const plan_mod.Plan, work: *Work, token: u32, greedy_only: bool,
) Error!u32 {
    if (device.position >= device.context) return error.Capacity;
    const given: ?[]const f32 = if (device.placed) |placed| placed.row else null;
    if (given) |row| {
        if (row.len != plan.hidden_size) return error.InvalidPlan;
        try batchUpload(device.hidden, row);
    } else {
        try embedding(tensor_capacity, source, index, plan, token, work);
        try batchUpload(device.hidden, work.hidden[0..plan.hidden_size]);
    }
    const position: i32 = @intCast(device.position);
    if (device.placed) |placed| {
        if (device.kern.attention_prepare_pictured == null) return error.GpuUnavailable;
        const input = [4]i32{ position, placed.turn[0], placed.turn[1], placed.turn[2] };
        if (!cuda.uploadToGpu(device.position_input, &input, @sizeOf([4]i32))) return error.UploadFailed;
    } else if (!cuda.uploadToGpu(device.position_input, &position, @sizeOf(i32))) return error.UploadFailed;
    const pictured = device.placed != null;
    if (device.capture_attempted and (device.graph_greedy != greedy_only or device.graph_pictured != pictured)) {
        if (device.graph) |graph| graph.deinit();
        device.graph = null;
        device.capture_attempted = false;
    }
    if (!device.capture_attempted) {
        device.capture_attempted = true;
        device.graph_greedy = greedy_only;
        device.graph_pictured = pictured;
        if (cuda.beginGraphCapture()) {
            const queued = enqueueResidentToken(model, device, plan, greedy_only);
            device.graph = cuda.endGraphCapture(if (queued) |_| true else |_| false);
        }
    }
    if (device.graph) |graph| {
        if (!graph.replay()) return error.Sync;
    } else {
        try enqueueResidentToken(model, device, plan, greedy_only);
        if (!cuda.syncActiveStream()) return error.Sync;
    }

    if (greedy_only) {
        var key: u64 = 0;
        if (!cuda.downloadFromGpu(&key, model.d_in, @sizeOf(u64))) return error.Download;
        if (key == ~@as(u64, 0)) return error.NonFinite;
        const selected = ~@as(u32, @truncate(key));
        if (selected >= plan.vocabulary_size) return error.InvalidPlan;
        device.position += 1;
        return selected;
    }
    const logits = work.logits[0..plan.vocabulary_size];
    try batchDownload(model.d_out, logits);
    device.position += 1;
    return greedyToken(logits);
}

fn enqueueResidentToken(model: *Model, device: *const ResidentDecode, plan: *const plan_mod.Plan, greedy_only: bool) Error!void {
    var attention_index: usize = 0;
    var recurrence_index: usize = 0;
    for (plan.layers[0..plan.layer_count]) |*layer| {
        try device.normalize(model, plan, layer.attn_norm);
        if (layer.kind == .full_attention) {
            try residentAttention(device, model, plan, layer, attention_index);
            attention_index += 1;
        } else {
            try residentRecurrence(device, model, plan, layer, recurrence_index);
            recurrence_index += 1;
        }

        try device.add(model.d_out, plan.hidden_size);
        try device.normalize(model, plan, layer.post_attention_norm);
        try enqueueFeedForward(model, plan, layer);
        try device.add(model.d_out, plan.hidden_size);
    }
    try device.normalize(model, plan, plan.output_norm);
    if (usesIntegerProjection(model, plan.output)) try prepareIntegerInput(model, model.d_in, plan.hidden_size);
    try projectDevice(model, plan.output, model.d_in, model.d_out, plan.hidden_size, plan.vocabulary_size);
    if (greedy_only and !device.kern.argmax(model.d_out, model.d_out_extra[0], model.d_in, plan.vocabulary_size))
        return error.MatvecFailed;
}
