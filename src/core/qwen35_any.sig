//! Allocator-free Qwen3.5 model execution on ZPM's GPU device.
//! All intermediate activations and per-layer state stay on the device.
const std = @import("std");
const gpu = @import("gpu");
const gguf = @import("gguf");
const schema = @import("qwen35_plan");
const k = @import("lfm3_kir");
const q = @import("qwen35_kir");
const quant = @import("quantized_linear");
const math = @import("sig_math");
const mma = @import("qwen35_sm120_mma");
const Buffer = gpu.Buffer;
const Ref = schema.TensorRef;
const timeout = 30_000_000;
pub const max_batch = 64;
const panel_tokens = 8;
const q4_lane_major_layout = k.Layout{ .lanes = 2, .q4_lane_major = true };
const layouts = [_]k.Layout{
    .{ .lanes = 4 },
    .{ .lanes = 4, .slots = 2 },
    .{ .lanes = 4, .slots = 4 },
    .{ .lanes = 4, .slots = 8 },
    .{ .lanes = 4, .unroll = 2 },
    .{ .lanes = 2, .slots = 2 },
    .{ .lanes = 2 },
    .{ .lanes = 1 },
    .{ .lanes = 4, .threads = 128 },
    .{ .lanes = 4, .threads = 128, .slots = 2 },
    .{ .lanes = 4, .threads = 128, .slots = 4 },
    .{ .lanes = 4, .threads = 128, .slots = 8 },
    .{ .lanes = 1, .threads = 128 },
    .{ .lanes = 4, .threads = 256, .slots = 4 },
    .{ .lanes = 4, .slots = 2, .unroll = 2 },
    .{ .lanes = 4, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .shared_activations = true },
    .{ .lanes = 2, .threads = 128, .shared_activations = true },
    .{ .lanes = 4, .unroll = 2, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .unroll = 2, .shared_activations = true },
};
const pair_layouts = [_]k.Layout{
    .{ .lanes = 4 },
    .{ .lanes = 4, .slots = 2 },
    .{ .lanes = 4, .slots = 4 },
    .{ .lanes = 2, .slots = 2 },
    .{ .lanes = 2 },
    .{ .lanes = 1 },
    .{ .lanes = 4, .threads = 128, .slots = 4 },
    .{ .lanes = 1, .threads = 128 },
    .{ .lanes = 2, .threads = 128, .shared_activations = true },
};
const prefill_layouts = [_]k.Layout{
    .{ .lanes = 4 },
    .{ .lanes = 2 },
    .{ .lanes = 1 },
    .{ .lanes = 4, .threads = 128 },
    .{ .lanes = 2, .slots = 2 },
    .{ .lanes = 4, .shared_activations = true },
    .{ .lanes = 2, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .shared_activations = true },
    .{ .lanes = 2, .threads = 128, .shared_activations = true },
    .{ .lanes = 1, .threads = 128, .shared_activations = true },
    .{ .lanes = 2, .threads = 128, .shared_activations = true },
    .{ .lanes = 1, .threads = 128, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .shared_activations = true },
    .{ .lanes = 2, .threads = 128, .unroll = 2, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .unroll = 2, .shared_activations = true },
    q4_lane_major_layout,
    .{ .lanes = 2, .threads = 128, .shared_activations = true, .q4_lane_major = true },
    .{ .lanes = 4, .threads = 128, .shared_activations = true },
    .{ .lanes = 2, .threads = 128, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .shared_activations = true },
    .{ .lanes = 2, .threads = 128, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .shared_activations = true },
    .{ .lanes = 2, .threads = 128, .shared_activations = true },
    .{ .lanes = 4, .threads = 128, .shared_activations = true, .q4_lane_major = true, .q4_stream_lanes = true },
    .{ .lanes = 2, .threads = 128, .shared_activations = true, .q4_lane_major = true, .q4_stream_lanes = true },
};
pub const shared_prefill_first = 5;
pub const shared_decode_first = 15;
const wide_prefill_first = 10;
const prefill_schedule_choices = [_]gpu.device.NvidiaSchedule{
    .{ .pressure = 16, .window = 96 },
    .{ .prefer_ready = true },
    .{ .pressure = 96, .prefer_ready = true },
};
const stream_prefill_first = prefill_layouts.len - 2;
const schedule_prefill_first = stream_prefill_first - prefill_schedule_choices.len * 2;
const lane_major_prefill = schedule_prefill_first - 2;

fn prefillPanelWidth(layout: usize) u32 {
    return if (layout >= wide_prefill_first and layout < 13) 16 else panel_tokens;
}
const head_layouts = [_]k.Layout{
    .{ .lanes = 4 },
    .{ .lanes = 4, .threads = 128 },
    .{ .lanes = 2 },
    .{ .lanes = 4, .slots = 2 },
};
pub const Tuning = struct {
    format: k.Format,
    rows: u32,
    blocks: u32,
    chosen: usize = 0,
    ns: [layouts.len]u64 = @splat(0),
    pair_chosen: usize = 0,
    pair_ns: [pair_layouts.len]u64 = @splat(0),
    prefill_chosen: usize = 0,
    prefill_ns: [prefill_layouts.len]u64 = @splat(0),
    imma_ns: u64 = 0,
    imma_wide_ns: u64 = 0,
    imma_dual_ns: u64 = 0,
    imma_wide: bool = false,
    imma_dual: bool = false,
    imma_chosen: bool = false,
    pair_reference_fallback: bool = false,
};
pub const Profile = struct { ns: u64 = 0, dispatches: u32 = 0 };
pub const Q4LaneMajorCheck = enum { off, direct, shared };
pub const InitOptions = struct {
    aligned_q6: bool = false,
    tiled_q4: bool = false,
    tiled_q6: bool = false,
    verification_enabled: bool = false,
    draft_enabled: bool = false,
    wide_mma_enabled: bool = false,
    lane_major_enabled: bool = false,
    expanded_q4: bool = false,
    q4_lane_weights: bool = false,
    schedule_tuning: bool = false,
    exact_mma_enabled: bool = false,
    lane_approx_mma_enabled: bool = false,
    scaled_cache_budget: u64 = 0,
    gdn_vector_enabled: bool = false,
};

pub const Work = struct {
    insts: [16384]gpu.kir.Inst = undefined,
    types: [16384]gpu.kir.Ty = undefined,
    compile_mem: [24 << 20]u8 align(16) = undefined,
    code: [512 << 10]u8 align(16) = undefined,
    dispatches: [512]gpu.Dispatch = undefined,
    bindings: [512][9]Buffer = undefined,
    words: [512][13]u32 = undefined,
    tags: [512]Kernel = undefined,
    ends: [512]u64 = undefined,
    // Repack up to 65536 GGUF super-blocks per upload into the 32 MiB staging buffer.
    weight_upload: [210 * 65536]u8 = undefined,
    check_rows: [max_batch * 32768]f32 = undefined,
};

pub const Kernel = enum { copy, q4, q6, q4_2, q6_2, q4_4, q6_4, q4_8, q6_8, q4_panels, q6_panels, q4_partial, q6_partial, q4_imma, q6_imma, q4_imma_wide, norm, plain, swiglu, swiglu_pair, residual, residual_norm, prepare, scores, softmax, values, prepare_batch, scores_batch, softmax_batch, values_batch, conv, gdn, conv_batch, conv_batch_checkpoint, gdn_batch, gdn_batch_checkpoint, gdn_prepare, gdn_batch_prepared, gdn_batch_split, gdn_norm_output, argmax_tiles, argmax_final, argmax_projection, draft_quant, draft_projection, q4_transpose_aq, q4_lane_major, q4_imma_dual, q4_imma_cached, q4_pack_affine, gdn_batch_vector };
const Scratch = enum { embedding, hidden, normalized, aq, ad, sums, qkv, key, value, gate, alpha, beta, prepared, scores, mixed, block, ffn_gate, ffn_up, rope, logits, logits_host, argmax_tiles, winner, zero, ffn_pair, coeff_pair, head_winners, aq_lane_major, q4_affine_sums };
const LayerState = struct { cache: Buffer = .{}, conv: Buffer = .{} };

fn view(parent: Buffer, offset: u64, size: u64) Buffer {
    return gpu.device.external(parent.gpu + offset, size, if (parent.cpu.len == 0) &.{} else parent.cpu[@intCast(offset)..][0..@intCast(size)]);
}

pub fn Executor(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        dev: gpu.Device,
        work: *Work,
        index: *const gguf.Index(capacity),
        source: gguf.Source,
        plan: schema.Plan = .{},
        context: u32,
        position: u32 = 0,
        mtp: ?schema.MtpPlan = null,
        draft_state: LayerState = .{},
        draft_position: u32 = 0,
        draft_vocab_limit: u32 = 0,
        draft_active_limit: u32 = 0,
        draft_history: Buffer = .{},
        draft_concat: Buffer = .{},
        draft_scales: Buffer = .{},
        batch: u32 = 1,
        programs: [@typeInfo(Kernel).@"enum".field_names.len]?gpu.Program = @splat(null),
        scratch: [@typeInfo(Scratch).@"enum".field_names.len]Buffer = @splat(.{}),
        weights: [capacity]Buffer = @splat(.{}),
        scaled_weights: [capacity]Buffer = @splat(.{}),
        scaled_arena: Buffer = .{},
        scaled_cache_bytes: u64 = 0,
        arenas: [schema.MAX_LAYERS + 2]Buffer = @splat(.{}),
        states: [schema.MAX_LAYERS]LayerState = @splat(.{}),
        count: usize = 0,
        tuned: [64]Tuning = undefined,
        tuned_count: usize = 0,
        alternatives: [2][layouts.len]?gpu.Program = @splat(@splat(null)),
        pair_alternatives: [2][pair_layouts.len]?gpu.Program = @splat(@splat(null)),
        prefill_alternatives: [2][prefill_layouts.len]?gpu.Program = @splat(@splat(null)),
        head_programs: [head_layouts.len]?gpu.Program = @splat(null),
        head_choice: ?usize = null,
        head_timings: [head_layouts.len + 1]u64 = @splat(0),
        use_head_fusion: bool = true,
        profiling: bool = false,
        aligned_q6: bool = false,
        tiled_q4: bool = false,
        expanded_q4: bool = false,
        q4_lane_weights: bool = false,
        lane_approx_mma: bool = false,
        tiled_q6: bool = false,
        verification_enabled: bool = false,
        verification_active: bool = false,
        verification_plane: u32 = 0,
        use_mma_q4: bool = false,
        use_wide_mma: bool = false,
        use_dual_mma: bool = false,
        use_cached_mma: bool = false,
        use_mma_q6: bool = false,
        use_gdn_batch: bool = true,
        use_gdn_prepare: bool = false,
        use_gdn_split: bool = false,
        use_gdn_vector: bool = false,
        q4_lane_major_check: Q4LaneMajorCheck = .off,
        q4_aq_current: bool = false,
        q4_affine_current: bool = false,
        use_attention_batch: bool = true,
        use_ffn_pair: bool = true,
        ffn_pair_min_batch: u32 = 16,
        use_tuning: bool = true,
        use_prefill_tuning: bool = true,
        use_coeff_pair: bool = false,
        use_coeff_batch: bool = false,
        prefill_limit: u32 = max_batch,
        ragged_tiles: bool = true,
        check_mma: bool = false,
        check_peak_l2: f64 = 0,
        check_tensor: ?u16 = null,
        profile: [@typeInfo(Kernel).@"enum".field_names.len]Profile = @splat(.{}),

        pub fn init(self: *Self, comptime targets: []const gpu.Target, dev: gpu.Device, work: *Work, source: gguf.Source, index: *const gguf.Index(capacity), context: u32, options: InitOptions) !void {
            const aligned_q6 = options.aligned_q6;
            const tiled_q4 = options.tiled_q4;
            const tiled_q6 = options.tiled_q6;
            const verification_enabled = options.verification_enabled;
            const draft_enabled = options.draft_enabled;
            const wide_mma_enabled = options.wide_mma_enabled;
            const lane_major_enabled = options.lane_major_enabled;
            const expanded_q4 = options.expanded_q4;
            const q4_lane_weights = options.q4_lane_weights;
            self.* = .{ .dev = dev, .work = work, .source = source, .index = index, .context = context, .aligned_q6 = aligned_q6, .tiled_q4 = tiled_q4, .expanded_q4 = expanded_q4, .q4_lane_weights = q4_lane_weights, .lane_approx_mma = options.lane_approx_mma_enabled, .tiled_q6 = tiled_q6, .verification_enabled = verification_enabled };
            if ((expanded_q4 or q4_lane_weights) and !tiled_q4) return error.UnsupportedShape;
            errdefer self.deinit();
            try schema.build(capacity, index, &self.plan);
            const p = &self.plan;
            if (draft_enabled) self.mtp = try schema.buildMtp(capacity, index, p);
            if (context == 0 or p.head_count != q.heads or p.kv_head_count != q.kv_heads or p.head_size != q.head_dim or p.rope_dimension_count != q.rotary_dim or p.ssm_head_count != q.gdn_qk_heads or p.ssm_state_size != q.gdn_head_dim or p.ssm_time_step_rank != q.gdn_value_heads or p.ssm_inner_size != q.gdn_value_width or p.ssm_conv_kernel != q.conv_taps or p.hidden_size % 256 != 0 or p.feed_forward_size % 256 != 0) return error.UnsupportedShape;
            const storage = gpu.kir.Storage{ .insts = &work.insts, .tys = &work.types };
            const caps = dev.caps;
            var q4_layout = k.Layout.of(caps);
            q4_layout.tiled_q4 = tiled_q4;
            q4_layout.expanded_q4 = expanded_q4;
            q4_layout.q4_lane_weights = q4_lane_weights;
            var q6_layout = k.Layout.of(caps);
            q6_layout.aligned_q6 = aligned_q6;
            q6_layout.tiled_q6 = tiled_q6;
            inline for (@typeInfo(Kernel).@"enum".field_values) |value| {
                const tag: Kernel = @fromBackingInt(@intCast(value));
                if (tag == .argmax_projection) continue;
                if (tag == .q4_pack_affine) {
                    if (options.lane_approx_mma_enabled) {
                        const kernel = try k.packQ4AffineSums(storage, caps);
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = try gpu.compileFor(targets, &kernel, caps, &compiler, &work.code);
                        self.programs[value] = try dev.load(&bin);
                    }
                    continue;
                }
                if (tag == .q4_lane_major) continue;
                if (tag == .q4_transpose_aq) {
                    if (lane_major_enabled) {
                        const kernel = try k.transposeQ4Activations(storage, caps);
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = try gpu.compileFor(targets, &kernel, caps, &compiler, &work.code);
                        self.programs[value] = try dev.load(&bin);
                    }
                    continue;
                }
                if (tag == .draft_quant or tag == .draft_projection) {
                    if (draft_enabled) {
                        const kernel = try if (tag == .draft_quant) k.q80Quant(storage, caps) else k.matrixPanelsWith(storage, caps, k.Layout.of(caps), .q8_0, panel_tokens, true);
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = try gpu.compileFor(targets, &kernel, caps, &compiler, &work.code);
                        self.programs[value] = try dev.load(&bin);
                    }
                    continue;
                }
                if (tag == .q4_imma_cached) {
                    if (caps.target == .sm_120 and q4_lane_weights and !expanded_q4 and options.scaled_cache_budget != 0) {
                        self.programs[value] = try dev.load(&try mma.exactProjectionIn(&work.compile_mem, &work.code, .cached));
                    }
                    continue;
                }
                if (tag == .q4_imma_dual) {
                    if (caps.target == .sm_120 and q4_lane_weights and !expanded_q4 and options.exact_mma_enabled) {
                        self.programs[value] = try dev.load(&try mma.exactProjectionIn(&work.compile_mem, &work.code, .dual));
                    }
                    continue;
                }
                if (tag == .q4_imma_wide) {
                    if (caps.target == .sm_120 and q4_lane_weights and !expanded_q4 and options.lane_approx_mma_enabled) {
                        self.programs[value] = try dev.load(&try mma.laneApproxProjectionIn(&work.compile_mem, &work.code, true));
                    } else if (caps.target == .sm_120 and q4_lane_weights and !expanded_q4 and options.exact_mma_enabled) {
                        self.programs[value] = try dev.load(&try mma.exactProjectionIn(&work.compile_mem, &work.code, .shared));
                    } else if (caps.target == .sm_120 and tiled_q4 and !expanded_q4 and !q4_lane_weights and wide_mma_enabled) {
                        const bin = try mma.wideProjectionIn(&work.compile_mem, &work.code);
                        self.programs[value] = try dev.load(&bin);
                    }
                    continue;
                }
                if (tag == .q4_imma or tag == .q6_imma) {
                    if (caps.target == .sm_120 and tag == .q4_imma and q4_lane_weights and !expanded_q4 and options.lane_approx_mma_enabled) {
                        self.programs[value] = try dev.load(&try mma.laneApproxProjectionIn(&work.compile_mem, &work.code, false));
                    } else if (caps.target == .sm_120 and tag == .q4_imma and q4_lane_weights and !expanded_q4 and options.exact_mma_enabled) {
                        self.programs[value] = try dev.load(&try mma.exactProjectionIn(&work.compile_mem, &work.code, .separate));
                    } else if (caps.target == .sm_120 and (if (tag == .q4_imma) !expanded_q4 and !q4_lane_weights else !tiled_q6)) {
                        const q4 = tag == .q4_imma;
                        self.programs[value] = try dev.load(&try mma.projectionIn(if (q4) .q4_k else .q6_k, &work.compile_mem, &work.code, true, if (q4) tiled_q4 else aligned_q6));
                    }
                    continue;
                }
                if (tag == .conv_batch_checkpoint) {
                    if (verification_enabled) {
                        const kernel = try q.gdnConvolutionCheckpoint(storage, caps);
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = try gpu.compileFor(targets, &kernel, caps, &compiler, &work.code);
                        self.programs[value] = try dev.load(&bin);
                    }
                    continue;
                }
                if (tag == .gdn_batch or tag == .gdn_batch_prepared or tag == .gdn_batch_checkpoint or tag == .gdn_batch_split or tag == .gdn_batch_vector) {
                    const enabled = if (tag == .gdn_batch_vector) options.gdn_vector_enabled
                        else caps.shared_bytes >= q.gdn_batch_shared_bytes and (tag != .gdn_batch_checkpoint or verification_enabled);
                    if (enabled) {
                        const recurrent = try switch (tag) {
                            .gdn_batch => q.gdnBatch(storage, caps),
                            .gdn_batch_prepared => q.gdnBatchPrepared(storage, caps),
                            .gdn_batch_split => q.gdnBatchSplit(storage, caps),
                            .gdn_batch_vector => q.gdnBatchVector(storage, caps),
                            .gdn_batch_checkpoint => q.gdnBatchCheckpoint(storage, caps),
                            else => unreachable,
                        };
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = try gpu.compileFor(targets, &recurrent, caps, &compiler, &work.code);
                        self.programs[value] = try dev.load(&bin);
                    }
                    continue;
                }
                const kernel = try switch (tag) {
                    .draft_quant, .draft_projection => unreachable,
                    .copy => k.copy(storage, caps),
                    .q4 => k.matrixWith(storage, caps, q4_layout, .q4_k, 1),
                    .q6 => k.matrixWith(storage, caps, q6_layout, .q6_k, 1),
                    .q4_2 => k.matrixWith(storage, caps, q4_layout, .q4_k, 2),
                    .q6_2 => k.matrixWith(storage, caps, q6_layout, .q6_k, 2),
                    .q4_4 => k.matrixWith(storage, caps, q4_layout, .q4_k, 4),
                    .q6_4 => k.matrixWith(storage, caps, q6_layout, .q6_k, 4),
                    .q4_8 => k.matrixWith(storage, caps, q4_layout, .q4_k, 8),
                    .q6_8 => k.matrixWith(storage, caps, q6_layout, .q6_k, 8),
                    .q4_panels => k.matrixPanelsWith(storage, caps, q4_layout, .q4_k, panel_tokens, false),
                    .q6_panels => k.matrixPanelsWith(storage, caps, q6_layout, .q6_k, panel_tokens, false),
                    .q4_partial => k.matrixPanelsWith(storage, caps, q4_layout, .q4_k, panel_tokens, true),
                    .q4_lane_major, .q4_transpose_aq, .q4_pack_affine => unreachable,
                    .q6_partial => k.matrixPanelsWith(storage, caps, q6_layout, .q6_k, panel_tokens, true),
                    .q4_imma, .q6_imma, .q4_imma_wide, .q4_imma_dual, .q4_imma_cached => unreachable,
                    .norm => k.quant(storage, caps, .norm),
                    .plain => k.quant(storage, caps, .plain),
                    .swiglu => k.quant(storage, caps, .swiglu),
                    .swiglu_pair => k.quantSwiGluPair(storage, caps),
                    .residual => k.residual(storage, caps, false),
                    .residual_norm => k.residualNormQuant(storage, caps, false),
                    .prepare => q.prepareAttention(storage, caps),
                    .scores => q.attentionScores(storage, caps),
                    .softmax => q.attentionSoftmax(storage, caps),
                    .values => q.attentionValues(storage, caps),
                    .prepare_batch => q.prepareAttentionBatch(storage, caps),
                    .scores_batch => q.attentionScoresBatch(storage, caps),
                    .softmax_batch => q.attentionSoftmaxBatch(storage, caps),
                    .values_batch => q.attentionValuesBatch(storage, caps),
                    .conv => q.gdnConvolution(storage, caps),
                    .gdn => q.gdnStep(storage, caps),
                    .conv_batch => q.gdnConvolutionBatch(storage, caps),
                    .conv_batch_checkpoint => unreachable,
                    .gdn_batch, .gdn_batch_prepared, .gdn_batch_checkpoint, .gdn_batch_split, .gdn_batch_vector => unreachable,
                    .gdn_prepare => q.gdnPrepareBatch(storage, caps),
                    .gdn_norm_output => q.gdnNormalizeOutput(storage, caps),
                    .argmax_tiles => q.greedyArgmax(storage, caps, false),
                    .argmax_final => q.greedyArgmax(storage, caps, true),
                    .argmax_projection => unreachable,
                };
                var compiler = gpu.Work.init(&work.compile_mem);
                const bin = try gpu.compileFor(targets, &kernel, caps, &compiler, &work.code);
                self.programs[value] = try dev.load(&bin);
            }
            if (caps.target == .sm_120 or caps.target == .sm_75) {
                const head = index.tensors[p.output.index];
                const head_format: k.Format = if (head.ggml_type == 12) .q4_k else .q6_k;
                for (head_layouts, 0..) |layout, li| {
                    var variant = layout;
                    variant.aligned_q6 = aligned_q6 and head_format == .q6_k;
                    variant.tiled_q4 = tiled_q4 and head_format == .q4_k;
                    variant.expanded_q4 = expanded_q4 and head_format == .q4_k;
                    variant.q4_lane_weights = q4_lane_weights and head_format == .q4_k;
                    variant.tiled_q6 = tiled_q6 and head_format == .q6_k;
                    const kernel = k.matrixGreedy(storage, caps, variant, head_format) catch continue;
                    var compiler = gpu.Work.init(&work.compile_mem);
                    const bin = gpu.compileFor(targets, &kernel, caps, &compiler, &work.code) catch continue;
                    self.head_programs[li] = dev.load(&bin) catch continue;
                }
                for ([_]k.Format{ .q4_k, .q6_k }, 0..) |format, fi| {
                    for (layouts[1..], 1..) |layout, li| {
                        var variant = layout;
                        variant.aligned_q6 = aligned_q6 and format == .q6_k;
                        variant.tiled_q4 = tiled_q4 and format == .q4_k;
                        variant.expanded_q4 = expanded_q4 and format == .q4_k;
                        variant.q4_lane_weights = q4_lane_weights and format == .q4_k;
                        variant.tiled_q6 = tiled_q6 and format == .q6_k;
                        const kernel = k.matrixWith(storage, caps, variant, format, 1) catch continue;
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = gpu.compileFor(targets, &kernel, caps, &compiler, &work.code) catch continue;
                        self.alternatives[fi][li] = dev.load(&bin) catch continue;
                    }
                    if (verification_enabled) for (pair_layouts[1..], 1..) |layout, li| {
                        var variant = layout;
                        variant.aligned_q6 = aligned_q6 and format == .q6_k;
                        variant.tiled_q4 = tiled_q4 and format == .q4_k;
                        variant.expanded_q4 = expanded_q4 and format == .q4_k;
                        variant.q4_lane_weights = q4_lane_weights and format == .q4_k;
                        variant.tiled_q6 = tiled_q6 and format == .q6_k;
                        const kernel = k.matrixWith(storage, caps, variant, format, 2) catch continue;
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = gpu.compileFor(targets, &kernel, caps, &compiler, &work.code) catch continue;
                        self.pair_alternatives[fi][li] = dev.load(&bin) catch continue;
                    };
                    for (prefill_layouts[1..], 1..) |layout, li| {
                        if (layout.q4_lane_major and (!lane_major_enabled or format != .q4_k)) continue;
                        if (li >= schedule_prefill_first and !options.schedule_tuning) continue;
                        var variant = layout;
                        variant.aligned_q6 = aligned_q6 and format == .q6_k;
                        variant.tiled_q4 = tiled_q4 and format == .q4_k;
                        variant.expanded_q4 = expanded_q4 and format == .q4_k;
                        variant.q4_lane_weights = q4_lane_weights and format == .q4_k;
                        variant.tiled_q6 = tiled_q6 and format == .q6_k;
                        const kernel = k.matrixPanelsWith(storage, caps, variant, format, prefillPanelWidth(li), true) catch continue;
                        var compiler = gpu.Work.init(&work.compile_mem);
                        const bin = if (li >= schedule_prefill_first and li < stream_prefill_first)
                            gpu.device.compileNvidiaScheduled(&kernel, caps, &compiler, &work.code, prefill_schedule_choices[(li - schedule_prefill_first) / 2]) catch continue
                        else
                            gpu.compileFor(targets, &kernel, caps, &compiler, &work.code) catch continue;
                        self.prefill_alternatives[fi][li] = dev.load(&bin) catch continue;
                    }
                }
            }
            const stage = try dev.alloc(32 << 20, .upload);
            defer dev.free(stage);
            if (stage.cpu.len < stage.bytes) return error.UnmappedStaging;
            for (p.layers[0..p.layer_count], 0..) |layer, li| {
                var refs: [16]Ref = undefined;
                const common = [_]Ref{ layer.attn_norm, layer.post_attention_norm, layer.ffn_gate, layer.ffn_up, layer.ffn_down };
                @memcpy(refs[0..common.len], &common);
                const mixers: []const Ref = switch (layer.kind) {
                    .full_attention => &.{ layer.attn_q, layer.attn_k, layer.attn_v, layer.attn_q_norm, layer.attn_k_norm, layer.attn_output },
                    .gdn => &.{ layer.attn_qkv, layer.attn_gate, layer.ssm_conv1d, layer.ssm_a, layer.ssm_dt_bias, layer.ssm_alpha, layer.ssm_beta, layer.ssm_norm, layer.ssm_out },
                };
                @memcpy(refs[common.len..][0..mixers.len], mixers);
                try self.uploadArena(li, refs[0 .. common.len + mixers.len], stage);
                const state = &self.states[li];
                switch (layer.kind) {
                    .full_attention => state.cache = try dev.alloc((q.AttentionParams{ .context = context, .position = 0, .epsilon = 0 }).cacheBytes(), .device),
                    .gdn => {
                        const state_planes: u64 = if (verification_enabled) 2 else 1;
                        state.cache = try dev.alloc(q.gdn_recurrent_state_bytes * state_planes, .device);
                        state.conv = try dev.alloc(q.gdn_conv_state_bytes * state_planes, .device);
                        try self.zero(state.cache, stage);
                        try self.zero(state.conv, stage);
                    },
                }
            }
            try self.uploadArena(p.layer_count, &.{ p.output_norm, p.output }, stage);
            if (self.mtp) |draft| {
                const l = draft.layer;
                try self.uploadArena(p.layer_count + 1, &.{ l.attn_norm, l.post_attention_norm, l.ffn_gate, l.ffn_up, l.ffn_down, l.attn_q, l.attn_k, l.attn_v, l.attn_q_norm, l.attn_k_norm, l.attn_output, draft.embedding_norm, draft.hidden_norm, draft.projection, draft.head_norm }, stage);
                self.draft_state.cache = try dev.alloc((q.AttentionParams{ .context = context, .position = 0, .epsilon = 0 }).cacheBytes(), .device);
                self.draft_history = try dev.alloc(@as(u64, context) * p.hidden_size * 4, .device);
                self.draft_concat = try dev.alloc(@as(u64, max_batch) * p.hidden_size * 8, .device);
                self.draft_scales = try dev.alloc(@as(u64, max_batch) * p.hidden_size * 2 / 32 * 4, .device);
            }
            const width = @max(@max(p.hidden_size, p.feed_forward_size), q.gdn_value_width);
            const h = p.hidden_size * 4;
            const attn = q.heads * q.head_dim * 4;
            const sizes = [_]u64{ h, h, h, width, width / 256 * 4, width / 256 * 32, q.gdn_qkv_width * 4, q.kv_heads * q.head_dim * 4, q.kv_heads * q.head_dim * 4, attn, q.gdn_value_heads * 4, q.gdn_value_heads * 4, attn, @as(u64, context) * q.heads * 4, attn, h, p.feed_forward_size * 4, p.feed_forward_size * 4, q.rotary_dim * 4, std.mem.alignForward(u32, p.vocabulary_size * 4, 16), std.mem.alignForward(u32, p.vocabulary_size * 4, 16), ((p.vocabulary_size + q.argmax_tile - 1) / q.argmax_tile) * 8, 16, q.gdn_value_heads * q.gdn_head_dim * q.gdn_head_dim * 4, p.feed_forward_size * 8, q.gdn_value_heads * 8, ((p.vocabulary_size + 15) / 16) * 8, width, width / 256 * 32 };
            for (&self.scratch, sizes, 0..) |*buffer, size, i| {
                const tag: Scratch = @fromBackingInt(@intCast(i));
                if (tag == .aq_lane_major and !lane_major_enabled) continue;
                if (tag == .q4_affine_sums and !options.lane_approx_mma_enabled) continue;
                const batched = tag != .logits and tag != .logits_host and tag != .argmax_tiles and tag != .winner and tag != .zero and tag != .head_winners;
                const planes: u64 = if (batched) max_batch else if (verification_enabled and (tag == .logits or tag == .winner)) 2 else 1;
                buffer.* = try dev.alloc(size * planes, if (tag == .embedding or tag == .rope or tag == .logits_host or tag == .winner) .host else .device);
            }
            try self.zero(self.buf(.zero), stage);
            if (options.scaled_cache_budget != 0) try self.uploadScaledCache(stage, options.scaled_cache_budget);
        }

        pub fn deinit(self: *Self) void {
            for (&self.pair_alternatives) |*set| for (set) |*prog| if (prog.*) |*program| self.dev.unload(program);
            for (&self.head_programs) |*program| if (program.*) |*p| self.dev.unload(p);
            for (&self.alternatives) |*set| for (set) |*prog| if (prog.*) |*program| self.dev.unload(program);
            for (&self.prefill_alternatives) |*set| for (set) |*prog| if (prog.*) |*program| self.dev.unload(program);
            for (&self.programs) |*prog| if (prog.*) |*p| self.dev.unload(p);
            for (self.scratch) |b| if (b.gpu != 0) self.dev.free(b);
            for (self.arenas) |b| if (b.gpu != 0) self.dev.free(b);
            if (self.scaled_arena.gpu != 0) self.dev.free(self.scaled_arena);
            for ([_]Buffer{ self.draft_state.cache, self.draft_history, self.draft_concat, self.draft_scales }) |b| if (b.gpu != 0) self.dev.free(b);
            for (self.states) |s| {
                if (s.cache.gpu != 0) self.dev.free(s.cache);
                if (s.conv.gpu != 0) self.dev.free(s.conv);
            }
        }

        fn weightBytes(self: *const Self, tensor: gguf.TensorInfo) u64 {
            if (self.aligned_q6 and tensor.ggml_type == 14) return tensor.byte_size / k.Q6_K_BLOCK * k.Q6_K_ALIGNED_BLOCK;
            if (self.expanded_q4 and tensor.ggml_type == 12) return tensor.byte_size / k.Q4_K_BLOCK * k.Q4_K_EXPANDED_BLOCK;
            return tensor.byte_size;
        }

        fn residentBytes(self: *const Self, tensor: gguf.TensorInfo) u64 {
            return if (tensor.ggml_type == 12) self.weightBytes(tensor) else tensor.byte_size;
        }

        fn uploadArena(self: *Self, ai: usize, refs: []const Ref, stage: Buffer) !void {
            var bytes: u64 = 0;
            for (refs) |ref| bytes += std.mem.alignForward(u64, self.residentBytes(self.index.tensors[ref.index]), 16);
            const arena = try self.dev.alloc(bytes, .device);
            self.arenas[ai] = arena;
            const capacity_bytes: usize = @intCast(stage.bytes);
            var staged: usize = 0;
            var written: u64 = 0;
            var offset: u64 = 0;
            for (refs) |ref| {
                const t = self.index.tensors[ref.index];
                const padded = std.mem.alignForward(u64, self.residentBytes(t), 16);
                self.weights[ref.index] = view(arena, offset, padded);
                if ((self.aligned_q6 and t.ggml_type == 14) or (self.tiled_q4 and t.ggml_type == 12)) {
                    if (staged != 0) {
                        self.dev.toDevice(stage, 0, staged);
                        try self.copy(stage, view(arena, written, staged), staged);
                        staged = 0;
                    }
                    if (t.ggml_type == 14 and !self.tiled_q6) {
                        try self.uploadAlignedQ6(t, stage, arena, offset);
                    } else {
                        try self.uploadTiled(t, stage, arena, offset, false);
                    }
                    offset += padded;
                    written = offset;
                    continue;
                }
                var at: u64 = 0;
                while (at < t.byte_size) {
                    const n: usize = @intCast(@min(t.byte_size - at, capacity_bytes - staged));
                    const aligned = std.mem.alignForward(usize, n, 16);
                    if (!self.source.read(t.file_offset + at, stage.cpu[staged..][0..n])) return error.TruncatedTensor;
                    @memset(stage.cpu[staged + n .. staged + aligned], 0);
                    staged += aligned;
                    at += n;
                    if (staged == capacity_bytes) {
                        self.dev.toDevice(stage, 0, staged);
                        try self.copy(stage, view(arena, written, staged), staged);
                        written += staged;
                        staged = 0;
                    }
                }
                offset += padded;
            }
            if (staged != 0) {
                self.dev.toDevice(stage, 0, staged);
                try self.copy(stage, view(arena, written, staged), staged);
            }
        }

        fn uploadScaledCache(self: *Self, stage: Buffer, budget: u64) !void {
            var selected: [capacity]bool = @splat(false);
            var total: u64 = 0;
            // Favor the large FFN matrices, then other sizeable projections.
            for ([_]u64{ 12288, 4096 }) |min_rows| {
                for (self.index.tensors[0..self.index.tensor_count], 0..) |tensor, i| {
                    if (selected[i] or self.weights[i].gpu == 0 or tensor.ggml_type != 12 or tensor.dimension_count != 2 or tensor.dimensions[0] < 4096 or tensor.dimensions[1] < min_rows or tensor.dimensions[1] % 16 != 0) continue;
                    const bytes = tensor.byte_size / k.Q4_K_BLOCK * quant.Q4_K_SCALED_BYTES;
                    if (bytes > budget - total) continue;
                    selected[i] = true;
                    total += bytes;
                }
            }
            if (total == 0) return error.ScaledCacheUnavailable;
            self.scaled_arena = try self.dev.alloc(total, .device);
            self.scaled_cache_bytes = total;
            var offset: u64 = 0;
            for (self.index.tensors[0..self.index.tensor_count], 0..) |tensor, i| {
                if (!selected[i]) continue;
                const bytes = tensor.byte_size / k.Q4_K_BLOCK * quant.Q4_K_SCALED_BYTES;
                self.scaled_weights[i] = view(self.scaled_arena, offset, bytes);
                try self.uploadTiled(tensor, stage, self.scaled_arena, offset, true);
                offset += bytes;
            }
        }

        /// Interleave each 16-byte stripe across 16 rows. Expanded Q4_K
        /// stores the converted header and lane-major packed nibbles, while
        /// Q6_K's original f16 scales stay in a separate row-major plane.
        fn uploadTiled(self: *Self, tensor: gguf.TensorInfo, stage: Buffer, arena: Buffer, offset: u64, scaled: bool) !void {
            const rows: usize = @intCast(tensor.dimensions[1]);
            if (rows == 0 or rows % 16 != 0 or tensor.byte_size % rows != 0) return error.UnsupportedShape;
            const q6 = tensor.ggml_type == 14;
            const expanded = !q6 and self.expanded_q4 and !scaled;
            const lane_weights = !q6 and self.q4_lane_weights and !scaled;
            const raw_block: usize = if (q6) k.Q6_K_BLOCK else k.Q4_K_BLOCK;
            const body_block: usize = if (scaled) quant.Q4_K_SCALED_BYTES else if (q6) k.Q6_K_ALIGNED_BLOCK else if (expanded) k.Q4_K_EXPANDED_BLOCK else k.Q4_K_BLOCK;
            const row_bytes: usize = @intCast(tensor.byte_size / rows);
            if (row_bytes % raw_block != 0) return error.InvalidWeightSize;
            const blocks = row_bytes / raw_block;
            const tile_bytes = row_bytes * 16;
            const body_tile_bytes = blocks * body_block * 16;
            const scale_tile_bytes = if (q6) blocks * 2 * 16 else 0;
            const scale_offset = offset + body_tile_bytes * (rows / 16);
            const raw = &self.work.weight_upload;
            const tile_capacity = @min(raw.len / tile_bytes, stage.cpu.len / (body_tile_bytes + scale_tile_bytes));
            if (tile_capacity == 0) return error.UploadCapacity;
            var start: usize = 0;
            while (start < rows / 16) {
                const tiles = @min(tile_capacity, rows / 16 - start);
                const bytes = tiles * tile_bytes;
                const body_bytes = tiles * body_tile_bytes;
                const scale_bytes = tiles * scale_tile_bytes;
                if (!self.source.read(tensor.file_offset + start * tile_bytes, raw[0..bytes])) return error.TruncatedTensor;
                for (0..tiles) |tile| {
                    const src = raw[tile * tile_bytes ..][0..tile_bytes];
                    const dst = stage.cpu[tile * body_tile_bytes ..][0..body_tile_bytes];
                    if (expanded or lane_weights or scaled) {
                        for (0..blocks) |block| for (0..16) |tile_row| {
                            var expanded_block: [quant.Q4_K_SCALED_BYTES]u8 = undefined;
                            const input = tile_row * row_bytes + block * raw_block;
                            if (scaled) quant.packQ4KScaledLanes(&expanded_block, src[input..][0..k.Q4_K_BLOCK])
                            else if (expanded) quant.packQ4KExpanded(expanded_block[0..k.Q4_K_EXPANDED_BLOCK], src[input..][0..k.Q4_K_BLOCK])
                            else quant.packQ4KCompactLanes(expanded_block[0..k.Q4_K_BLOCK], src[input..][0..k.Q4_K_BLOCK]);
                            for (0..body_block / 16) |stripe| {
                                const output = block * body_block * 16 + stripe * 256 + tile_row * 16;
                                @memcpy(dst[output..][0..16], expanded_block[stripe * 16 ..][0..16]);
                            }
                        };
                    } else {
                        for (0..blocks) |block| for (0..body_block / 16) |stripe| for (0..16) |tile_row| {
                            const input = tile_row * row_bytes + block * raw_block + stripe * 16;
                            const output = block * body_block * 16 + stripe * 256 + tile_row * 16;
                            @memcpy(dst[output..][0..16], src[input..][0..16]);
                        };
                    }
                    if (q6) {
                        const scales = stage.cpu[body_bytes + tile * scale_tile_bytes ..][0..scale_tile_bytes];
                        for (0..16) |tile_row| for (0..blocks) |block| {
                            const input = tile_row * row_bytes + block * raw_block + body_block;
                            const output = (tile_row * blocks + block) * 2;
                            @memcpy(scales[output..][0..2], src[input..][0..2]);
                        };
                    }
                }
                self.dev.toDevice(stage, 0, body_bytes + scale_bytes);
                try self.copy(stage, view(arena, offset + start * body_tile_bytes, body_bytes), body_bytes);
                if (q6) try self.copy(view(stage, body_bytes, scale_bytes), view(arena, scale_offset + start * scale_tile_bytes, scale_bytes), scale_bytes);
                start += tiles;
            }
        }

        fn uploadAlignedQ6(self: *Self, tensor: gguf.TensorInfo, stage: Buffer, arena: Buffer, offset: u64) !void {
            if (tensor.byte_size % k.Q6_K_BLOCK != 0) return error.InvalidWeightSize;
            const count = tensor.byte_size / k.Q6_K_BLOCK;
            const scale_offset = offset + count * k.Q6_K_ALIGNED_BLOCK;
            const raw = &self.work.weight_upload;
            var start: u64 = 0;
            while (start < count) {
                const n: usize = @intCast(@min(count - start, raw.len / k.Q6_K_BLOCK));
                const body_bytes = n * k.Q6_K_ALIGNED_BLOCK;
                const scale_bytes = std.mem.alignForward(usize, n * 2, 16);
                if (body_bytes + scale_bytes > stage.cpu.len) return error.UploadCapacity;
                if (!self.source.read(tensor.file_offset + start * k.Q6_K_BLOCK, raw[0 .. n * k.Q6_K_BLOCK])) return error.TruncatedTensor;
                for (0..n) |i| {
                    const block = raw[i * k.Q6_K_BLOCK ..][0..k.Q6_K_BLOCK];
                    @memcpy(stage.cpu[i * k.Q6_K_ALIGNED_BLOCK ..][0..k.Q6_K_ALIGNED_BLOCK], block[0..k.Q6_K_ALIGNED_BLOCK]);
                    @memcpy(stage.cpu[body_bytes + i * 2 ..][0..2], block[k.Q6_K_ALIGNED_BLOCK..]);
                }
                @memset(stage.cpu[body_bytes + n * 2 .. body_bytes + scale_bytes], 0);
                self.dev.toDevice(stage, 0, body_bytes + scale_bytes);
                try self.copy(stage, view(arena, offset + start * k.Q6_K_ALIGNED_BLOCK, body_bytes), body_bytes);
                try self.copy(view(stage, body_bytes, scale_bytes), view(arena, scale_offset + start * 2, scale_bytes), scale_bytes);
                start += n;
            }
        }

        fn copy(self: *Self, src: Buffer, dst: Buffer, bytes: u64) !void {
            const words: u32 = @intCast(bytes / 16);
            try self.dev.runWait(&.{.{ .prog = &self.programs[@backingInt(Kernel.copy)].?, .groups = k.copyGroups(words), .buffers = &.{ src, dst }, .params = &.{ words, 0, 0 } }}, timeout);
        }

        fn zero(self: *Self, dst: Buffer, stage: Buffer) !void {
            if (dst.bytes > stage.bytes) return error.StagingCapacity;
            @memset(stage.cpu[0..@intCast(dst.bytes)], 0);
            self.dev.toDevice(stage, 0, dst.bytes);
            try self.copy(stage, dst, dst.bytes);
        }

        fn buf(self: *Self, tag: Scratch) Buffer {
            return self.scratch[@backingInt(tag)];
        }
        fn row(self: *Self, tag: Scratch, i: u32) Buffer {
            const b = self.buf(tag);
            const size = b.bytes / max_batch;
            return view(b, i * size, size);
        }

        fn w(self: *Self, ref: Ref) Buffer {
            return self.weights[ref.index];
        }

        fn add(self: *Self, tag: Kernel, groups: [3]u32, buffers: []const Buffer, words: []const u32) !void {
            try self.addProgram(tag, &self.programs[@backingInt(tag)].?, groups, buffers, words);
        }

        fn addProgram(self: *Self, tag: Kernel, program: *const gpu.Program, groups: [3]u32, buffers: []const Buffer, words: []const u32) !void {
            if (self.count == @min(self.dev.caps.max_run, self.work.dispatches.len)) try self.flush();
            const i = self.count;
            const bs = self.work.bindings[i][0..buffers.len];
            const ws = self.work.words[i][0..words.len];
            @memcpy(bs, buffers);
            @memcpy(ws, words);
            self.work.dispatches[i] = .{ .prog = program, .groups = groups, .buffers = bs, .params = ws };
            self.work.tags[i] = tag;
            self.count += 1;
        }

        fn flush(self: *Self) !void {
            if (self.count == 0) return;
            try self.dev.runWait(self.work.dispatches[0..self.count], timeout);
            if (self.profiling) {
                const n = self.dev.dispatchNs(&self.work.ends);
                var previous: u64 = 0;
                for (self.work.ends[0..n], self.work.tags[0..n]) |end, tag| {
                    const entry = &self.profile[@backingInt(tag)];
                    entry.ns += end -| previous;
                    entry.dispatches += 1;
                    previous = end;
                }
            }
            self.count = 0;
        }

        fn projection(self: *Self, ref: Ref, result: Scratch) !void {
            const t = self.index.tensors[ref.index];
            const format: k.Format = switch (t.ggml_type) {
                12 => .q4_k,
                14 => .q6_k,
                else => return error.UnsupportedMatrix,
            };
            const rows: u32 = @intCast(t.dimensions[1]);
            const cols: u32 = @intCast(t.dimensions[0]);
            const params = k.MatrixParams{ .row_bytes = @intCast(self.weightBytes(t) / rows), .blocks = cols / 256, .rows = rows, .out_stride = rows * 4 };
            try self.projectRows(format, params, self.w(ref), result, ref.index);
        }

        fn projectRows(self: *Self, format: k.Format, params: k.MatrixParams, weight: Buffer, result: Scratch, tensor_index: ?u16) !void {
            const rows = params.rows;
            if (self.q4_lane_major_check != .off and self.batch >= 16 and format == .q4_k) {
                var words: [k.MatrixParams.WORDS + 1]u32 = undefined;
                words[0..k.MatrixParams.WORDS].* = params.words(format);
                words[k.MatrixParams.WORDS] = self.batch;
                const li = lane_major_prefill + @as(usize, @intFromBool(self.q4_lane_major_check == .shared));
                const groups = .{ (self.batch + panel_tokens - 1) / panel_tokens, k.matrixGroupsWith(prefill_layouts[li], rows)[0], 1 };
                const aq = if (prefill_layouts[li].shared_activations) self.buf(.aq) else aq: {
                    try self.transposeQ4Activations(params.blocks * 256);
                    break :aq self.buf(.aq_lane_major);
                };
                const program = if (self.prefill_alternatives[0][li]) |*p| p else return error.LaneMajorProjectionUnavailable;
                try self.addProgram(.q4_lane_major, program, groups, &.{ weight, aq, self.buf(.ad), self.buf(.sums), self.buf(result) }, &words);
                return;
            }
            const tag: Kernel = switch (self.batch) {
                1 => if (format == .q4_k) .q4 else .q6,
                2 => if (format == .q4_k) .q4_2 else .q6_2,
                4 => if (format == .q4_k) .q4_4 else .q6_4,
                8 => if (format == .q4_k) .q4_8 else .q6_8,
                else => if (self.batch % panel_tokens == 0)
                    (if (format == .q4_k) .q4_panels else .q6_panels)
                else
                    (if (format == .q4_k) .q4_partial else .q6_partial),
            };
            const buffers = [_]Buffer{ weight, self.buf(.aq), self.buf(.ad), self.buf(.sums), self.buf(result) };
            var mma_tag: Kernel = if (format == .q4_k) .q4_imma else .q6_imma;
            var wide = format == .q4_k and self.use_wide_mma and self.tiled_q4;
            var dual = format == .q4_k and self.use_dual_mma and self.q4_lane_weights;
            var mma_enabled = if (format == .q4_k) self.use_mma_q4 else self.use_mma_q6;
            if (mma_enabled and self.use_prefill_tuning and !self.check_mma and self.tuned_count != 0) {
                const tuning_rows = if (result == .ffn_pair or result == .coeff_pair) rows / 2 else rows;
                for (self.tuned[0..self.tuned_count]) |tuning| {
                    if (tuning.format == format and tuning.rows == tuning_rows and tuning.blocks == params.blocks) {
                        mma_enabled = tuning.imma_chosen;
                        wide = tuning.imma_wide;
                        dual = tuning.imma_dual;
                        break;
                    }
                }
            }
            if (wide and self.programs[@backingInt(Kernel.q4_imma_wide)] != null) mma_tag = .q4_imma_wide;
            if (dual and self.programs[@backingInt(Kernel.q4_imma_dual)] != null) mma_tag = .q4_imma_dual;
            const cached_weight = if (tensor_index) |i| self.scaled_weights[i] else Buffer{};
            const cached_exact = self.use_cached_mma and format == .q4_k and cached_weight.gpu != 0 and self.programs[@backingInt(Kernel.q4_imma_cached)] != null;
            if (cached_exact) {
                mma_tag = .q4_imma_cached;
                mma_enabled = true;
            }
            const shared_exact = mma_tag == .q4_imma_wide and self.q4_lane_weights and !self.lane_approx_mma;
            const dual_exact = mma_tag == .q4_imma_dual;
            const mma_width: u32 = if (cached_exact) mma.exact_cached_tokens else if (dual_exact) mma.exact_dual_tokens else if (shared_exact) mma.exact_shared_tokens else if (mma_tag == .q4_imma_wide) mma.wide_tokens else mma.projection_tokens;
            const mma_rows: u32 = if (cached_exact) mma.exact_cached_rows else if (dual_exact) mma.exact_dual_rows else if (shared_exact) mma.exact_shared_rows else mma.projection_rows;
            if (self.batch >= mma.projection_tokens and mma_enabled and rows % 16 == 0 and params.out_stride == rows * 4 and self.programs[@backingInt(mma_tag)] != null) {
                const groups = .{ (self.batch + mma_width - 1) / mma_width, (rows + mma_rows - 1) / mma_rows, 1 };
                const mma_words = [_]u32{ rows, params.blocks, self.batch };
                const exact_mma = format == .q4_k and self.q4_lane_weights and !self.lane_approx_mma;
                var mma_buffers = buffers;
                if (cached_exact) mma_buffers[0] = cached_weight;
                if (exact_mma) {
                    try self.transposeQ4Activations(params.blocks * 256);
                    mma_buffers[1] = self.buf(.aq_lane_major);
                }
                if (format == .q4_k and self.lane_approx_mma) {
                    if (!self.q4_affine_current) {
                        try self.packQ4AffineSums(params.blocks * self.batch);
                        self.q4_affine_current = true;
                    }
                    mma_buffers[3] = self.buf(.q4_affine_sums);
                }
                if (self.check_mma) {
                    const size = @as(usize, rows) * self.batch;
                    if (size > self.work.check_rows.len) return error.ProjectionCheckCapacity;
                    const old_q4 = self.use_mma_q4;
                    const old_q6 = self.use_mma_q6;
                    const old_cached = self.use_cached_mma;
                    self.use_mma_q4 = false;
                    self.use_mma_q6 = false;
                    self.use_cached_mma = false;
                    defer {
                        self.use_mma_q4 = old_q4;
                        self.use_mma_q6 = old_q6;
                        self.use_cached_mma = old_cached;
                    }
                    try self.projectRows(format, params, weight, result, tensor_index);
                    const chunk_capacity = self.buf(.logits_host).cpu.len / 4;
                    var at: usize = 0;
                    while (at < size) {
                        const n = @min(size - at, chunk_capacity);
                        const reference = try self.projectionReadback(view(self.buf(result), at * 4, n * 4), n);
                        @memcpy(self.work.check_rows[at..][0..n], reference);
                        at += n;
                    }
                    try self.add(mma_tag, groups, &mma_buffers, &mma_words);
                    var diff_sq: f64 = 0;
                    var ref_sq: f64 = 0;
                    at = 0;
                    while (at < size) {
                        const n = @min(size - at, chunk_capacity);
                        const actual = try self.projectionReadback(view(self.buf(result), at * 4, n * 4), n);
                        if (exact_mma and !std.mem.eql(u8, std.mem.sliceAsBytes(actual), std.mem.sliceAsBytes(self.work.check_rows[at..][0..n]))) {
                            self.check_tensor = tensor_index;
                            return error.LogitMismatch;
                        }
                        for (actual, self.work.check_rows[at..][0..n]) |got, want| {
                            if (!std.math.isFinite(got) or !std.math.isFinite(want)) return error.NonFiniteProjection;
                            const diff = @as(f64, got) - want;
                            diff_sq += diff * diff;
                            ref_sq += @as(f64, want) * want;
                        }
                        at += n;
                    }
                    const rel = @sqrt(diff_sq / @max(ref_sq, 1e-30));
                    if (rel > self.check_peak_l2) {
                        self.check_peak_l2 = rel;
                        self.check_tensor = tensor_index;
                    }
                } else {
                    try self.add(mma_tag, groups, &mma_buffers, &mma_words);
                }
                return;
            }
            if (self.batch == 1 and self.use_tuning) {
                const tuning_rows = if (result == .coeff_pair) rows / 2 else rows;
                for (self.tuned[0..self.tuned_count]) |tuning| {
                    if (tuning.format == format and tuning.rows == tuning_rows and tuning.blocks == params.blocks and tuning.chosen != 0) {
                        const fi: usize = if (format == .q4_k) 0 else 1;
                        if (self.alternatives[fi][tuning.chosen]) |*program| {
                            try self.addProgram(tag, program, k.matrixGroupsWith(layouts[tuning.chosen], rows), &buffers, &params.words(format));
                            return;
                        }
                    }
                }
            }
            if (self.batch == 2 and self.use_tuning) {
                const tuning_rows = if (result == .ffn_pair or result == .coeff_pair) rows / 2 else rows;
                for (self.tuned[0..self.tuned_count]) |tuning| {
                    if (tuning.format != format or tuning.rows != tuning_rows or tuning.blocks != params.blocks or tuning.pair_chosen == 0) continue;
                    const fi: usize = if (format == .q4_k) 0 else 1;
                    if (self.pair_alternatives[fi][tuning.pair_chosen]) |*program| {
                        try self.addProgram(tag, program, k.matrixGroupsWith(pair_layouts[tuning.pair_chosen], rows), &buffers, &params.words(format));
                        return;
                    }
                }
            }
            if (self.use_prefill_tuning and self.batch >= 16) {
                const tuning_rows = if (result == .ffn_pair or result == .coeff_pair) rows / 2 else rows;
                for (self.tuned[0..self.tuned_count]) |tuning| {
                    if (tuning.format != format or tuning.rows != tuning_rows or tuning.blocks != params.blocks or tuning.prefill_chosen == 0) continue;
                    const fi: usize = if (format == .q4_k) 0 else 1;
                    if (self.prefill_alternatives[fi][tuning.prefill_chosen]) |*program| {
                        const width = prefillPanelWidth(tuning.prefill_chosen);
                        const groups = .{ (self.batch + width - 1) / width, k.matrixGroupsWith(prefill_layouts[tuning.prefill_chosen], rows)[0], 1 };
                        var words: [k.MatrixParams.WORDS + 1]u32 = undefined;
                        words[0..k.MatrixParams.WORDS].* = params.words(format);
                        words[k.MatrixParams.WORDS] = self.batch;
                        if (prefill_layouts[tuning.prefill_chosen].q4_lane_major) {
                            const aq = if (prefill_layouts[tuning.prefill_chosen].shared_activations) self.buf(.aq) else aq: {
                                try self.transposeQ4Activations(params.blocks * 256);
                                break :aq self.buf(.aq_lane_major);
                            };
                            try self.addProgram(.q4_lane_major, program, groups, &.{ weight, aq, self.buf(.ad), self.buf(.sums), self.buf(result) }, &words);
                            return;
                        }
                        try self.addProgram(if (format == .q4_k) .q4_partial else .q6_partial, program, groups, &buffers, &words);
                        return;
                    }
                }
            }
            const row_groups = k.matrixGroups(self.dev.caps, rows);
            if (tag == .q4_partial or tag == .q6_partial) {
                var words: [k.MatrixParams.WORDS + 1]u32 = undefined;
                words[0..k.MatrixParams.WORDS].* = params.words(format);
                words[k.MatrixParams.WORDS] = self.batch;
                const groups = .{ (self.batch + panel_tokens - 1) / panel_tokens, row_groups[0], 1 };
                try self.add(tag, groups, &buffers, &words);
                return;
            }
            const groups: [3]u32 = if (self.batch > panel_tokens) .{ self.batch / panel_tokens, row_groups[0], 1 } else row_groups;
            try self.add(tag, groups, &buffers, &params.words(format));
        }

        fn projectionReadback(self: *Self, src: Buffer, count: usize) ![]const f32 {
            const host = self.buf(.logits_host);
            const bytes = count * 4;
            if (bytes > host.cpu.len) return error.ProjectionCheckCapacity;
            const words: u32 = @intCast(bytes / 16);
            try self.add(.copy, k.copyGroups(words), &.{ src, host }, &.{ words, 0, 0 });
            try self.flush();
            self.dev.fromDevice(host, 0, bytes);
            return @alignCast(std.mem.bytesAsSlice(f32, host.cpu[0..bytes]));
        }
        fn quantize(self: *Self, mode: k.QuantMode, x: Scratch, weight: Buffer, normalized: Scratch, width: u32) !void {
            const tag: Kernel = switch (mode) {
                .norm => .norm,
                .plain => .plain,
                .swiglu => .swiglu,
            };
            try self.add(tag, k.quantGroups(self.dev.caps, mode, width, self.batch), &.{ self.buf(x), weight, self.buf(normalized), self.buf(.aq), self.buf(.ad), self.buf(.sums) }, &k.quantParams(width, self.plan.rms_norm_epsilon, 0, 0, 0));
            self.q4_aq_current = false;
            self.q4_affine_current = false;
        }

        fn transposeQ4Activations(self: *Self, width: u32) !void {
            if (self.q4_aq_current) return;
            const words = width * self.batch / 4;
            try self.add(.q4_transpose_aq, .{ (words + 127) / 128, 1, 1 }, &.{ self.buf(.aq), self.buf(.aq_lane_major) }, &.{words});
            self.q4_aq_current = true;
        }

        fn packQ4AffineSums(self: *Self, blocks: u32) !void {
            try self.add(.q4_pack_affine, .{ (blocks + 127) / 128, 1, 1 }, &.{ self.buf(.sums), self.buf(.q4_affine_sums) }, &.{blocks});
        }

        fn norm(self: *Self, ref: Ref) !void {
            try self.quantize(.norm, .hidden, self.w(ref), .normalized, self.plan.hidden_size);
        }

        fn residual(self: *Self) !void {
            try self.add(.residual, .{ 1, self.batch, 1 }, &.{ self.buf(.hidden), self.buf(.block), self.buf(.hidden) }, &.{ self.plan.hidden_size, 0, 0 });
        }

        fn residualNorm(self: *Self, ref: Ref) !void {
            try self.add(.residual_norm, .{ 1, self.batch, 1 }, &.{ self.buf(.hidden), self.buf(.block), self.w(ref), self.buf(.normalized), self.buf(.aq), self.buf(.ad), self.buf(.sums) }, &k.ResidualNormParams.words(self.plan.hidden_size, self.plan.rms_norm_epsilon, 0, 0, 0, 0));
            self.q4_aq_current = false;
            self.q4_affine_current = false;
        }

        fn pairedFeedForward(self: *Self, l: schema.Layer) !bool {
            if (self.batch < self.ffn_pair_min_batch or !self.use_ffn_pair) return false;
            const width = self.plan.feed_forward_size;
            if (!try self.pairedProjection(l.ffn_gate, l.ffn_up, width, .ffn_pair)) return false;
            const pair = self.buf(.ffn_pair);
            try self.add(.swiglu_pair, k.quantGroups(self.dev.caps, .swiglu, width, self.batch), &.{ pair, pair, pair, self.buf(.aq), self.buf(.ad), self.buf(.sums) }, &k.quantParams(width, self.plan.rms_norm_epsilon, 0, width * 4, 0));
            self.q4_aq_current = false;
            self.q4_affine_current = false;
            return true;
        }

        fn pairedProjection(self: *Self, first: Ref, second: Ref, rows: u32, result: Scratch) !bool {
            if (self.use_cached_mma and self.batch >= mma.exact_cached_tokens and (self.scaled_weights[first.index].gpu != 0 or self.scaled_weights[second.index].gpu != 0)) return false;
            const a = self.index.tensors[first.index];
            const b = self.index.tensors[second.index];
            const first_weight = self.w(first);
            const weight_bytes = self.weightBytes(a);
            if (a.ggml_type != 12 or b.ggml_type != 12 or a.byte_size != b.byte_size or
                first_weight.gpu + weight_bytes != self.w(second).gpu) return false;
            const params = k.MatrixParams{ .row_bytes = @intCast(weight_bytes / rows), .blocks = self.plan.hidden_size / 256, .rows = rows * 2, .out_stride = rows * 8 };
            try self.projectRows(.q4_k, params, gpu.device.external(first_weight.gpu, weight_bytes * 2, &.{}), result, null);
            return true;
        }

        fn executeLayer(self: *Self, l: schema.Layer, state: LayerState) !void {
            switch (l.kind) {
                .full_attention => {
                    try self.projection(l.attn_q, .qkv);
                    try self.projection(l.attn_k, .key);
                    try self.projection(l.attn_v, .value);
                    if (self.batch > 1 and self.use_attention_batch) {
                        const params = (q.AttentionParams{ .context = self.context, .position = self.position, .epsilon = self.plan.rms_norm_epsilon }).words();
                        try self.add(.prepare_batch, .{ q.heads + q.kv_heads, self.batch, 1 }, &.{ self.buf(.qkv), self.buf(.key), self.buf(.value), self.w(l.attn_q_norm), self.w(l.attn_k_norm), self.buf(.rope), self.buf(.prepared), state.cache }, &params);
                        try self.add(.scores_batch, .{ self.position + self.batch, q.heads, self.batch }, &.{ self.buf(.prepared), state.cache, self.buf(.scores) }, &params);
                        try self.add(.softmax_batch, .{ q.heads, self.batch, 1 }, &.{self.buf(.scores)}, &params);
                        try self.add(.values_batch, .{ q.heads, self.batch, 1 }, &.{ state.cache, self.buf(.scores), self.buf(.qkv), self.buf(.mixed) }, &params);
                    } else {
                        for (0..self.batch) |i| {
                            const row_index: u32 = @intCast(i);
                            const pos = self.position + row_index;
                            const params = (q.AttentionParams{ .context = self.context, .position = pos, .epsilon = self.plan.rms_norm_epsilon }).words();
                            try self.add(.prepare, .{ q.heads + q.kv_heads, 1, 1 }, &.{ self.row(.qkv, row_index), self.row(.key, row_index), self.row(.value, row_index), self.w(l.attn_q_norm), self.w(l.attn_k_norm), self.row(.rope, row_index), self.buf(.prepared), state.cache }, &params);
                            try self.add(.scores, .{ pos + 1, q.heads, 1 }, &.{ self.buf(.prepared), state.cache, self.buf(.scores) }, &params);
                            try self.add(.softmax, .{ q.heads, 1, 1 }, &.{self.buf(.scores)}, &params);
                            try self.add(.values, .{ q.heads, 1, 1 }, &.{ state.cache, self.buf(.scores), self.row(.qkv, row_index), self.row(.mixed, row_index) }, &params);
                        }
                    }
                    try self.quantize(.plain, .mixed, self.buf(.mixed), .mixed, q.heads * q.head_dim);
                    try self.projection(l.attn_output, .block);
                },
                .gdn => {
                    try self.projection(l.attn_qkv, .qkv);
                    try self.projection(l.attn_gate, .gate);
                    // Normal passes bind only the live plane. Verification binds both planes.
                    const conv_state = if (self.verification_active or !self.verification_enabled) state.conv else view(state.conv, @as(u64, self.verification_plane) * q.gdn_conv_state_bytes, q.gdn_conv_state_bytes);
                    const recurrent_state = if (self.verification_active or !self.verification_enabled) state.cache else view(state.cache, @as(u64, self.verification_plane) * q.gdn_recurrent_state_bytes, q.gdn_recurrent_state_bytes);
                    const tiled_gdn = self.batch > 1 and self.use_gdn_batch and self.programs[@backingInt(Kernel.gdn_batch)] != null;
                    const pair_allowed = if (self.batch == 1) self.use_coeff_pair else tiled_gdn and self.use_coeff_batch;
                    const paired_coeff = pair_allowed and try self.pairedProjection(l.ssm_alpha, l.ssm_beta, q.gdn_value_heads, .coeff_pair);
                    if (!paired_coeff) {
                        try self.projection(l.ssm_alpha, .alpha);
                        try self.projection(l.ssm_beta, .beta);
                    }
                    if (tiled_gdn) {
                        const pair = self.buf(.coeff_pair);
                        const coeff_bytes = q.gdn_value_heads * 4;
                        const alpha = if (paired_coeff) pair else self.buf(.alpha);
                        const beta = if (paired_coeff) view(pair, coeff_bytes, pair.bytes - coeff_bytes) else self.buf(.beta);
                        const stride: u32 = if (paired_coeff) coeff_bytes * 2 else coeff_bytes;
                        try self.add(if (self.verification_active) .conv_batch_checkpoint else .conv_batch, .{ q.gdn_qkv_width / 128, 1, 1 }, &.{ self.buf(.qkv), self.w(l.ssm_conv1d), conv_state }, if (self.verification_active) &.{ self.batch, self.verification_plane } else &.{self.batch});
                        const split = (self.use_gdn_split or self.use_gdn_vector) and self.batch >= 16 and !self.verification_active;
                        const columns: u32 = if (self.use_gdn_vector) q.gdn_vector_columns else q.gdn_split_columns;
                        if ((self.use_gdn_prepare or split) and !self.verification_active) try self.add(.gdn_prepare, .{ q.gdn_qk_heads, self.batch, 1 }, &.{self.buf(.qkv)}, &.{});
                        const recurrent: Kernel = if (self.verification_active) .gdn_batch_checkpoint else if (split) (if (self.use_gdn_vector) .gdn_batch_vector else .gdn_batch_split) else if (self.use_gdn_prepare) .gdn_batch_prepared else .gdn_batch;
                        try self.add(recurrent, .{ q.gdn_value_heads, if (split) q.gdn_head_dim / columns else 1, 1 }, &.{ self.buf(.qkv), self.buf(.gate), alpha, beta, self.w(l.ssm_a), self.w(l.ssm_dt_bias), self.w(l.ssm_norm), recurrent_state, self.buf(.mixed) }, if (self.verification_active) &.{ @bitCast(self.plan.rms_norm_epsilon), self.batch, stride, self.verification_plane } else &.{ @bitCast(self.plan.rms_norm_epsilon), self.batch, stride });
                        if (split) try self.add(.gdn_norm_output, .{ q.gdn_value_heads, self.batch, 1 }, &.{ self.buf(.mixed), self.buf(.gate), self.w(l.ssm_norm) }, &.{@bitCast(self.plan.rms_norm_epsilon)});
                    } else {
                        for (0..self.batch) |i| {
                            const row_index: u32 = @intCast(i);
                            try self.add(.conv, .{ q.gdn_qkv_width / 128, 1, 1 }, &.{ self.row(.qkv, row_index), self.w(l.ssm_conv1d), conv_state }, &.{});
                            const coeff_bytes = q.gdn_value_heads * 4;
                            const alpha = if (paired_coeff) view(self.buf(.coeff_pair), 0, coeff_bytes) else self.row(.alpha, row_index);
                            const beta = if (paired_coeff) view(self.buf(.coeff_pair), coeff_bytes, coeff_bytes) else self.row(.beta, row_index);
                            try self.add(.gdn, .{ q.gdn_value_heads, 1, 1 }, &.{ self.row(.qkv, row_index), self.row(.gate, row_index), alpha, beta, self.w(l.ssm_a), self.w(l.ssm_dt_bias), self.w(l.ssm_norm), recurrent_state, self.row(.mixed, row_index) }, &.{@bitCast(self.plan.rms_norm_epsilon)});
                        }
                    }
                    try self.quantize(.plain, .mixed, self.buf(.mixed), .mixed, q.gdn_value_width);
                    try self.projection(l.ssm_out, .block);
                },
            }
            try self.residualNorm(l.post_attention_norm);
            if (!try self.pairedFeedForward(l)) {
                try self.projection(l.ffn_gate, .ffn_gate);
                try self.projection(l.ffn_up, .ffn_up);
                try self.quantize(.swiglu, .ffn_gate, self.buf(.ffn_up), .ffn_gate, self.plan.feed_forward_size);
            }
            try self.projection(l.ffn_down, .block);
        }

        const Output = enum { none, logits, greedy, greedy_last, greedy_pair, hidden_rows };

        fn greedyProjection(self: *Self, candidate: ?usize, activation: u32, limit: u32) !void {
            // Prompt processing already has the last token's normalized Q8_K row.
            // Project that row directly, without another pass through the model.
            const previous_batch = self.batch;
            self.batch = 1;
            defer self.batch = previous_batch;
            const head = self.index.tensors[self.plan.output.index];
            const format: k.Format = if (head.ggml_type == 12) .q4_k else .q6_k;
            const rows = self.plan.vocabulary_size;
            const selected_rows = if (limit == 0) rows else @min(rows, limit);
            const blocks = self.plan.hidden_size / 256;
            const params = k.MatrixParams{
                .row_bytes = @intCast(self.weightBytes(head) / rows),
                .blocks = blocks,
                .rows = rows,
                .out_stride = rows * 4,
                .act_q = activation * self.plan.hidden_size,
                .act_d = activation * blocks * 4,
                .act_sums = activation * blocks * 32,
            };
            if (candidate) |li| {
                if (self.head_programs[li]) |*program| {
                    const groups = k.matrixGroupsWith(head_layouts[li], selected_rows);
                    const winners = self.buf(.head_winners);
                    try self.addProgram(.argmax_projection, program, groups, &.{ self.w(self.plan.output), self.buf(.aq), self.buf(.ad), self.buf(.sums), winners }, &params.words(format));
                    try self.add(.argmax_final, .{ 1, 1, 1 }, &.{ winners, self.buf(.winner) }, &.{groups[0]});
                    return;
                }
            }
            if (selected_rows == rows) {
                try self.projectRows(format, params, self.w(self.plan.output), .logits, self.plan.output.index);
            } else {
                const tag: Kernel = if (format == .q4_k) .q4 else .q6;
                const fi: usize = if (format == .q4_k) 0 else 1;
                var chosen: usize = 0;
                for (self.tuned[0..self.tuned_count]) |tuning| {
                    if (tuning.format == format and tuning.rows == rows and tuning.blocks == blocks) { chosen = tuning.chosen; break; }
                }
                const program = if (chosen == 0) &self.programs[@backingInt(tag)].? else if (self.alternatives[fi][chosen]) |*p| p else &self.programs[@backingInt(tag)].?;
                try self.addProgram(tag, program, k.matrixGroupsWith(layouts[chosen], selected_rows), &.{ self.w(self.plan.output), self.buf(.aq), self.buf(.ad), self.buf(.sums), self.buf(.logits) }, &params.words(format));
            }
            const tiles = (selected_rows + q.argmax_tile - 1) / q.argmax_tile;
            try self.add(.argmax_tiles, .{ tiles, 1, 1 }, &.{ self.buf(.logits), self.buf(.argmax_tiles) }, &.{selected_rows});
            try self.add(.argmax_final, .{ 1, 1, 1 }, &.{ self.buf(.argmax_tiles), self.buf(.winner) }, &.{tiles});
        }

        fn loadInputs(self: *Self, tokens: []const u32) !void {
            const embedding = self.index.tensors[self.plan.token_embedding.index];
            const row_bytes = embedding.byte_size / embedding.dimensions[1];
            var encoded: [32768]u8 = undefined;
            if (row_bytes > encoded.len) return error.EmbeddingCapacity;
            const bytes = encoded[0..@intCast(row_bytes)];
            const hidden = self.buf(.embedding);
            const rope = self.buf(.rope);
            for (tokens, 0..) |token, i| {
                if (token >= self.plan.vocabulary_size) return error.InvalidToken;
                if (!self.source.read(embedding.file_offset + @as(u64, token) * row_bytes, bytes)) return error.TruncatedTensor;
                const values: []f32 = @alignCast(std.mem.bytesAsSlice(f32, self.row(.embedding, @intCast(i)).cpu));
                switch (embedding.ggml_type) {
                    12 => try quant.dequantizeQ4K(values, bytes),
                    14 => try quant.dequantizeQ6K(values, bytes),
                    else => return error.UnsupportedEmbedding,
                }
                const pairs: []f32 = @alignCast(std.mem.bytesAsSlice(f32, self.row(.rope, @intCast(i)).cpu));
                for (0..q.rotary_dim / 2) |r| {
                    const exponent = @as(f32, @floatFromInt(2 * r)) / q.rotary_dim;
                    const angle = @as(f32, @floatFromInt(self.position + i)) / math.pow(self.plan.rope_frequency_base, exponent);
                    pairs[r * 2] = @cos(angle);
                    pairs[r * 2 + 1] = @sin(angle);
                }
            }
            const input_bytes = @as(u64, self.plan.hidden_size) * 4 * self.batch;
            self.dev.toDevice(hidden, 0, input_bytes);
            self.dev.toDevice(rope, 0, @as(u64, q.rotary_dim) * 4 * self.batch);
        }

        fn forward(self: *Self, tokens: []const u32, output: Output) !void {
            if (tokens.len == 0 or tokens.len > max_batch or tokens.len > self.context - self.position) return error.ContextCapacity;
            if (output == .greedy_pair) {
                if (!self.verification_enabled or tokens.len != 2 or self.programs[@backingInt(Kernel.gdn_batch_checkpoint)] == null) return error.VerificationUnsupported;
            } else if (output != .none and output != .greedy_last and output != .hidden_rows and tokens.len != 1) return error.ContextCapacity;
            self.verification_active = output == .greedy_pair;
            defer self.verification_active = false;
            self.batch = @intCast(tokens.len);
            try self.loadInputs(tokens);
            const hidden = self.buf(.embedding);
            const input_bytes = @as(u64, self.plan.hidden_size) * 4 * self.batch;
            const words: u32 = @intCast(input_bytes / 16);
            try self.add(.copy, k.copyGroups(words), &.{ hidden, self.buf(.hidden) }, &.{ words, 0, 0 });
            try self.norm(self.plan.layers[0].attn_norm);
            for (self.plan.layers[0..self.plan.layer_count], self.states[0..self.plan.layer_count], 0..) |l, state, li| {
                try self.executeLayer(l, state);
                if (li + 1 < self.plan.layer_count) {
                    try self.residualNorm(self.plan.layers[li + 1].attn_norm);
                } else if (output != .none or self.mtp != null) {
                    try self.residualNorm(self.plan.output_norm);
                } else {
                    try self.residual();
                }
            }
            if (self.mtp != null) {
                const row_bytes = @as(u64, self.plan.hidden_size) * 4;
                const bytes = row_bytes * self.batch;
                const history_words: u32 = @intCast(bytes / 16);
                try self.add(.copy, k.copyGroups(history_words), &.{ self.buf(.normalized), view(self.draft_history, row_bytes * self.position, bytes) }, &.{ history_words, 0, 0 });
            }
            if (output != .none and output != .hidden_rows) {
                if (output == .greedy or output == .greedy_last) {
                    try self.greedyProjection(if (self.use_head_fusion) self.head_choice else null, self.batch - 1, 0);
                } else if (output == .greedy_pair) {
                    try self.projection(self.plan.output, .logits);
                    const tiles = (self.plan.vocabulary_size + q.argmax_tile - 1) / q.argmax_tile;
                    const logits_bytes: u64 = self.plan.vocabulary_size * 4;
                    for (0..2) |i| {
                        try self.add(.argmax_tiles, .{ tiles, 1, 1 }, &.{ view(self.buf(.logits), i * logits_bytes, logits_bytes), self.buf(.argmax_tiles) }, &.{self.plan.vocabulary_size});
                        try self.add(.argmax_final, .{ 1, 1, 1 }, &.{ self.buf(.argmax_tiles), view(self.buf(.winner), i * 16, 16) }, &.{tiles});
                    }
                } else {
                    try self.projection(self.plan.output, .logits);
                    const result_words: u32 = @intCast(self.buf(.logits_host).bytes / 16);
                    try self.add(.copy, k.copyGroups(result_words), &.{ self.buf(.logits), self.buf(.logits_host) }, &.{ result_words, 0, 0 });
                }
            }
            try self.flush();
            self.position += self.batch;
        }

        pub fn reset(self: *Self) !void {
            for (self.plan.layers[0..self.plan.layer_count], self.states[0..self.plan.layer_count]) |l, state| {
                if (l.kind == .gdn) {
                    for ([_]Buffer{ view(state.cache, 0, q.gdn_recurrent_state_bytes), view(state.conv, 0, q.gdn_conv_state_bytes) }) |dst| {
                        const words: u32 = @intCast(dst.bytes / 16);
                        try self.add(.copy, k.copyGroups(words), &.{ self.buf(.zero), dst }, &.{ words, 0, 0 });
                    }
                }
            }
            try self.flush();
            self.position = 0;
            self.verification_plane = 0;
            self.draft_position = 0;
        }

        pub fn beginProfile(self: *Self) bool {
            self.profile = @splat(.{});
            self.profiling = self.dev.profile(true);
            return self.profiling;
        }

        pub fn endProfile(self: *Self) []const Profile {
            _ = self.dev.profile(false);
            self.profiling = false;
            return &self.profile;
        }

        pub fn tune(self: *Self) ![]const Tuning {
            if (self.dev.caps.target != .sm_120 and self.dev.caps.target != .sm_75) return &.{};
            try self.zeroTuningInputs();
            self.tuned_count = 0;
            for (self.index.tensors[0..self.index.tensor_count], 0..) |tensor, i| {
                if (self.weights[i].gpu == 0 or tensor.dimension_count != 2 or (tensor.ggml_type != 12 and tensor.ggml_type != 14)) continue;
                const format: k.Format = if (tensor.ggml_type == 12) .q4_k else .q6_k;
                const rows: u32 = @intCast(tensor.dimensions[1]);
                const blocks: u32 = @intCast(tensor.dimensions[0] / 256);
                for (self.tuned[0..self.tuned_count]) |tuning| {
                    if (tuning.format == format and tuning.rows == rows and tuning.blocks == blocks) break;
                } else {
                    if (self.tuned_count == self.tuned.len) return error.TuningCapacity;
                    self.tuned[self.tuned_count] = .{ .format = format, .rows = rows, .blocks = blocks };
                    self.tuned_count += 1;
                }
            }
            for (self.tuned[0..self.tuned_count]) |*tuning| {
                const format = tuning.format;
                const tag: Kernel = if (format == .q4_k) .q4 else .q6;
                const fi: usize = if (format == .q4_k) 0 else 1;
                var samples: [layouts.len][5]u64 = @splat(@splat(0));
                for (0..6) |trial| {
                    for (0..layouts.len) |order| {
                        const li = if (trial % 2 == 0) order else layouts.len - 1 - order;
                        const layout = layouts[li];
                        if (tuning.blocks < layout.step()) continue;
                        const program = if (li == 0) &self.programs[@backingInt(tag)].? else if (self.alternatives[fi][li]) |*p| p else continue;
                        for (self.index.tensors[0..self.index.tensor_count], 0..) |tensor, i| {
                            if (self.weights[i].gpu == 0 or tensor.dimension_count != 2 or tensor.dimensions[1] != tuning.rows or tensor.dimensions[0] != tuning.blocks * 256 or tensor.ggml_type != @as(u32, if (format == .q4_k) 12 else 14)) continue;
                            const params = k.MatrixParams{ .row_bytes = @intCast(self.weightBytes(tensor) / tuning.rows), .blocks = tuning.blocks, .rows = tuning.rows, .out_stride = tuning.rows * 4 };
                            try self.addProgram(tag, program, k.matrixGroupsWith(layout, tuning.rows), &.{ self.weights[i], self.buf(.aq), self.buf(.ad), self.buf(.sums), self.buf(.logits) }, &params.words(format));
                        }
                        try self.flush();
                        if (trial > 0) samples[li][trial - 1] = self.dev.lastRunNs();
                    }
                }
                var best: u64 = std.math.maxInt(u64);
                for (&samples, 0..) |*values, li| {
                    std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
                    tuning.ns[li] = values[2];
                    if (tuning.ns[li] != 0 and tuning.ns[li] < best) {
                        best = tuning.ns[li];
                        tuning.chosen = li;
                    }
                }
            }
            return self.tuned[0..self.tuned_count];
        }

        /// Choose projection layouts for the two-token target verifier independently.
        pub fn tunePair(self: *Self) ![]const Tuning {
            if (!self.verification_enabled) return self.tuned[0..self.tuned_count];
            try self.zeroTuningInputs();
            const destination = self.buf(.logits);
            for (self.tuned[0..self.tuned_count]) |*tuning| {
                if (@as(u64, tuning.rows) * 8 > destination.bytes) continue;
                const format = tuning.format;
                const tag: Kernel = if (format == .q4_k) .q4_2 else .q6_2;
                const fi: usize = if (format == .q4_k) 0 else 1;
                var samples: [pair_layouts.len][3]u64 = @splat(@splat(0));
                for (0..4) |trial| {
                    for (0..pair_layouts.len) |order| {
                        const li = if (trial % 2 == 0) order else pair_layouts.len - 1 - order;
                        const layout = pair_layouts[li];
                        if (tuning.blocks < layout.step()) continue;
                        const program = if (li == 0) &self.programs[@backingInt(tag)].? else if (self.pair_alternatives[fi][li]) |*p| p else continue;
                        for (self.index.tensors[0..self.index.tensor_count], 0..) |tensor, i| {
                            if (self.weights[i].gpu == 0 or tensor.dimension_count != 2 or tensor.dimensions[1] != tuning.rows or tensor.dimensions[0] != tuning.blocks * 256 or tensor.ggml_type != @as(u32, if (format == .q4_k) 12 else 14)) continue;
                            const params = k.MatrixParams{ .row_bytes = @intCast(self.weightBytes(tensor) / tuning.rows), .blocks = tuning.blocks, .rows = tuning.rows, .out_stride = tuning.rows * 4 };
                            try self.addProgram(tag, program, k.matrixGroupsWith(layout, tuning.rows), &.{ self.weights[i], self.buf(.aq), self.buf(.ad), self.buf(.sums), destination }, &params.words(format));
                        }
                        try self.flush();
                        if (trial > 0) samples[li][trial - 1] = self.dev.lastRunNs();
                    }
                }
                var best: u64 = std.math.maxInt(u64);
                for (&samples, 0..) |*values, li| {
                    std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
                    tuning.pair_ns[li] = values[1];
                    if (values[1] != 0 and values[1] < best) {
                        best = values[1];
                        tuning.pair_chosen = li;
                    }
                }
            }
            try self.validatePairLayouts();
            return self.tuned[0..self.tuned_count];
        }

        /// Timing uses zero activations. Validate the selected pair and
        /// single-token programs on two different nonzero activation rows.
        fn validatePairLayouts(self: *Self) !void {
            const previous_batch = self.batch;
            defer self.batch = previous_batch;
            for (self.tuned[0..self.tuned_count]) |*tuning| {
                const rows = tuning.rows;
                if (rows % 4 != 0 or @as(u64, rows) * 8 > self.buf(.logits).bytes or @as(usize, rows) * 2 > self.work.check_rows.len) continue;
                for (self.index.tensors[0..self.index.tensor_count], 0..) |tensor, i| {
                    if (self.weights[i].gpu == 0 or tensor.dimension_count != 2 or tensor.dimensions[1] != rows or tensor.dimensions[0] != tuning.blocks * 256 or tensor.ggml_type != @as(u32, if (tuning.format == .q4_k) 12 else 14)) continue;
                    const width = tuning.blocks * 256;
                    const staging = self.buf(.embedding);
                    const bytes = @as(usize, width) * 8;
                    if (bytes > staging.cpu.len) return error.TuningCapacity;
                    const input: []f32 = @alignCast(std.mem.bytesAsSlice(f32, staging.cpu[0..bytes]));
                    var seed: u32 = 0x9e3779b9;
                    for (input) |*value| {
                        seed = seed *% 1664525 +% 1013904223;
                        value.* = @as(f32, @floatFromInt(@as(i32, @intCast(seed >> 20)) - 2048)) / 257;
                    }
                    self.dev.toDevice(staging, 0, bytes);
                    self.batch = 2;
                    try self.quantize(.plain, .embedding, self.buf(.normalized), .normalized, width);
                    const params = k.MatrixParams{ .row_bytes = @intCast(self.weightBytes(tensor) / rows), .blocks = tuning.blocks, .rows = rows, .out_stride = rows * 4 };
                    if (!try self.pairProjectionMatches(tuning.format, params, self.weights[i])) {
                        tuning.chosen = 0;
                        tuning.pair_chosen = 0;
                        tuning.pair_reference_fallback = true;
                        if (!try self.pairProjectionMatches(tuning.format, params, self.weights[i])) return error.PairProjectionMismatch;
                    }
                    break;
                }
            }
        }

        fn pairProjectionMatches(self: *Self, format: k.Format, params: k.MatrixParams, weight: Buffer) !bool {
            const rows = params.rows;
            const output = self.buf(.logits);
            self.batch = 1;
            for (0..2) |i| {
                const token: u32 = @intCast(i);
                var single = params;
                single.act_q = token * params.blocks * 256;
                single.act_d = token * params.blocks * 4;
                single.act_sums = token * params.blocks * 32;
                try self.projectRows(format, single, weight, .logits, null);
                const reference = try self.projectionReadback(output, rows);
                @memcpy(self.work.check_rows[i * rows ..][0..rows], reference);
            }
            self.batch = 2;
            try self.projectRows(format, params, weight, .logits, null);
            for (0..2) |i| {
                const actual = try self.projectionReadback(view(output, @as(u64, rows) * 4 * i, @as(u64, rows) * 4), rows);
                const reference = self.work.check_rows[i * rows ..][0..rows];
                if (!std.mem.eql(u8, std.mem.sliceAsBytes(reference), std.mem.sliceAsBytes(actual))) return false;
            }
            return true;
        }

        fn zeroTuningInputs(self: *Self) !void {
            const zeros = self.buf(.zero);
            for ([_]Scratch{ .aq, .ad, .sums }) |scratch| {
                const buffer = self.buf(scratch);
                if (buffer.bytes > zeros.bytes) return error.TuningCapacity;
                try self.copy(zeros, buffer, buffer.bytes);
            }
        }

        /// Select an independent launch layout for the prompt's projection
        /// panels using the actual matrix shapes and the resident weights.
        pub fn tunePrefill(self: *Self, prompt_tokens: u32) ![]const Tuning {
            if (self.tuned_count == 0 or prompt_tokens < 16) return self.tuned[0..self.tuned_count];
            const n = @min(prompt_tokens, max_batch);
            try self.zeroTuningInputs();
            const destination = self.buf(.ffn_pair);
            for (self.tuned[0..self.tuned_count]) |*tuning| {
                if (tuning.rows == self.plan.vocabulary_size or @as(u64, tuning.rows) * n * 4 > destination.bytes) continue;
                const format = tuning.format;
                const tag: Kernel = if (format == .q4_k) .q4_partial else .q6_partial;
                const fi: usize = if (format == .q4_k) 0 else 1;
                const imma_tag: Kernel = if (format == .q4_k) .q4_imma else .q6_imma;
                const use_imma = tuning.rows % 16 == 0 and self.programs[@backingInt(imma_tag)] != null and
                    (if (format == .q4_k) self.use_mma_q4 else self.use_mma_q6);
                const use_wide = use_imma and format == .q4_k and self.programs[@backingInt(Kernel.q4_imma_wide)] != null;
                const use_dual = use_wide and self.programs[@backingInt(Kernel.q4_imma_dual)] != null;
                const candidates = prefill_layouts.len + @as(usize, @intFromBool(use_imma)) + @as(usize, @intFromBool(use_wide)) + @as(usize, @intFromBool(use_dual));
                var samples: [prefill_layouts.len + 3][5]u64 = @splat(@splat(0));
                for (0..6) |trial| {
                    for (0..candidates) |order| {
                        const li = if (trial % 2 == 0) order else candidates - 1 - order;
                        const is_imma = li >= prefill_layouts.len;
                        const is_wide = li == prefill_layouts.len + 1;
                        const is_dual = li == prefill_layouts.len + 2;
                        const mma_candidate: Kernel = if (is_dual) .q4_imma_dual else if (is_wide) .q4_imma_wide else imma_tag;
                        const shared_exact = is_wide and self.q4_lane_weights and !self.lane_approx_mma;
                        const mma_width: u32 = if (is_dual) mma.exact_dual_tokens else if (shared_exact) mma.exact_shared_tokens else if (is_wide) mma.wide_tokens else mma.projection_tokens;
                        const mma_rows: u32 = if (is_dual) mma.exact_dual_rows else if (shared_exact) mma.exact_shared_rows else mma.projection_rows;
                        const layout = prefill_layouts[if (is_imma) 0 else li];
                        if (!is_imma and tuning.blocks < layout.step()) continue;
                        const program = if (is_imma) &self.programs[@backingInt(mma_candidate)].? else if (li == 0) &self.programs[@backingInt(tag)].? else if (self.prefill_alternatives[fi][li]) |*p| p else continue;
                        for (self.index.tensors[0..self.index.tensor_count], 0..) |tensor, i| {
                            if (self.weights[i].gpu == 0 or tensor.dimension_count != 2 or tensor.dimensions[1] != tuning.rows or tensor.dimensions[0] != tuning.blocks * 256 or tensor.ggml_type != @as(u32, if (format == .q4_k) 12 else 14)) continue;
                            const params = k.MatrixParams{ .row_bytes = @intCast(self.weightBytes(tensor) / tuning.rows), .blocks = tuning.blocks, .rows = tuning.rows, .out_stride = tuning.rows * 4 };
                            if (is_imma) {
                                const aq = if (format == .q4_k and self.q4_lane_weights and !self.lane_approx_mma) aq: {
                                    const aq_words = tuning.blocks * 64 * n;
                                    const transposed = self.buf(.aq_lane_major);
                                    try self.add(.q4_transpose_aq, .{ (aq_words + 127) / 128, 1, 1 }, &.{ self.buf(.aq), transposed }, &.{aq_words});
                                    break :aq transposed;
                                } else self.buf(.aq);
                                const sums = if (format == .q4_k and self.lane_approx_mma) sums: {
                                    try self.packQ4AffineSums(tuning.blocks * n);
                                    break :sums self.buf(.q4_affine_sums);
                                } else self.buf(.sums);
                                try self.addProgram(mma_candidate, program, .{ (n + mma_width - 1) / mma_width, (tuning.rows + mma_rows - 1) / mma_rows, 1 }, &.{ self.weights[i], aq, self.buf(.ad), sums, destination }, &.{ tuning.rows, tuning.blocks, n });
                                continue;
                            }
                            var words: [k.MatrixParams.WORDS + 1]u32 = undefined;
                            words[0..k.MatrixParams.WORDS].* = params.words(format);
                            words[k.MatrixParams.WORDS] = n;
                            const width = prefillPanelWidth(li);
                            const global_transpose = layout.q4_lane_major and !layout.shared_activations;
                            const aq = if (global_transpose) self.buf(.aq_lane_major) else self.buf(.aq);
                            if (global_transpose) {
                                // Charge a transpose for each measured projection. The
                                // actual layer can reuse it across sibling projections.
                                const aq_words = tuning.blocks * 64 * n;
                                try self.add(.q4_transpose_aq, .{ (aq_words + 127) / 128, 1, 1 }, &.{ self.buf(.aq), aq }, &.{aq_words});
                            }
                            try self.addProgram(tag, program, .{ (n + width - 1) / width, k.matrixGroupsWith(layout, tuning.rows)[0], 1 }, &.{ self.weights[i], aq, self.buf(.ad), self.buf(.sums), destination }, &words);
                        }
                        try self.flush();
                        if (trial > 0) samples[li][trial - 1] = self.dev.lastRunNs();
                    }
                }
                for (samples[0..prefill_layouts.len], 0..) |*values, li| {
                    std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
                    tuning.prefill_ns[li] = values[2];
                }
                std.mem.sort(u64, &samples[prefill_layouts.len], {}, comptime std.sort.asc(u64));
                tuning.imma_ns = samples[prefill_layouts.len][2];
                std.mem.sort(u64, &samples[prefill_layouts.len + 1], {}, comptime std.sort.asc(u64));
                tuning.imma_wide_ns = samples[prefill_layouts.len + 1][2];
                std.mem.sort(u64, &samples[prefill_layouts.len + 2], {}, comptime std.sort.asc(u64));
                tuning.imma_dual_ns = samples[prefill_layouts.len + 2][2];
                var best = tuning.prefill_ns[0];
                tuning.prefill_chosen = 0;
                for (tuning.prefill_ns[1..], 1..) |ns, li| {
                    if (ns != 0 and ns < best) {
                        best = ns;
                        tuning.prefill_chosen = li;
                    }
                }
                if (best * 100 >= tuning.prefill_ns[0] * 97) tuning.prefill_chosen = 0;
                tuning.imma_wide = use_wide and tuning.imma_wide_ns != 0 and tuning.imma_wide_ns < tuning.imma_ns;
                var mma_ns = if (tuning.imma_wide) tuning.imma_wide_ns else tuning.imma_ns;
                tuning.imma_dual = use_dual and tuning.imma_dual_ns != 0 and tuning.imma_dual_ns < mma_ns;
                if (tuning.imma_dual) {
                    tuning.imma_wide = false;
                    mma_ns = tuning.imma_dual_ns;
                }
                tuning.imma_chosen = use_imma and mma_ns != 0 and mma_ns * 100 < best * 97;
            }
            return self.tuned[0..self.tuned_count];
        }

        pub fn prefill(self: *Self, tokens: []const u32) !void {
            if (tokens.len > self.context - self.position) return error.ContextCapacity;
            var at: usize = 0;
            while (at < tokens.len) {
                const remaining = @min(tokens.len - at, self.prefill_limit);
                const n: usize = if (self.ragged_tiles) remaining else if (remaining >= 32) 32 else if (remaining >= 16) 16 else if (remaining >= 8) 8 else if (remaining >= 4) 4 else if (remaining >= 2) 2 else 1;
                try self.forward(tokens[at..][0..n], .none);
                at += n;
            }
        }

        /// Compare the complete GPU-only greedy head, including reductions.
        /// Returns the best fused layout even if its median is slower than
        /// the ordinary projection, for direct diagnostic comparison.
        pub fn tuneGreedyHead(self: *Self) !?usize {
            self.batch = 1;
            var samples: [head_layouts.len + 1][7]u64 = @splat(@splat(0));
            const winner = self.buf(.winner);
            var reference: ?u32 = null;
            for (0..8) |trial| {
                for (0..samples.len) |order| {
                    const variant = if (trial % 2 == 0) order else samples.len - 1 - order;
                    if (variant != 0 and self.head_programs[variant - 1] == null) continue;
                    try self.greedyProjection(if (variant == 0) null else variant - 1, 0, 0);
                    try self.flush();
                    if (trial != 0) samples[variant][trial - 1] = self.dev.lastRunNs();
                    self.dev.fromDevice(winner, 0, 4);
                    const id = std.mem.readInt(u32, winner.cpu[0..4], .little);
                    if (id >= self.plan.vocabulary_size) return error.InvalidLogits;
                    if (reference) |expected| {
                        if (id != expected) return error.GreedyHeadMismatch;
                    } else reference = id;
                }
            }
            for (&samples, 0..) |*values, i| {
                std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
                self.head_timings[i] = values[3];
            }
            var fastest: ?usize = null;
            var best: u64 = std.math.maxInt(u64);
            for (self.head_timings[1..], 0..) |ns, li| {
                if (ns != 0 and ns < best) {
                    best = ns;
                    fastest = li;
                }
            }
            self.head_choice = if (best < self.head_timings[0]) fastest else null;
            return fastest;
        }

        /// Verify a proposed token in the same weight pass as the current token.
        /// If it is rejected, restore the recurrent state after the current token.
        /// Attention caches are position-indexed, so rewinding position suffices.
        pub fn verifyPair(self: *Self, current: u32, proposal: u32) ![2]u32 {
            if (!self.verification_enabled or !self.use_gdn_batch or !self.use_attention_batch) return error.VerificationUnsupported;
            try self.forward(&.{ current, proposal }, .greedy_pair);
            const winner = self.buf(.winner);
            self.dev.fromDevice(winner, 0, 32);
            const first = std.mem.readInt(u32, winner.cpu[0..4], .little);
            const second = std.mem.readInt(u32, winner.cpu[16..20], .little);
            if (first >= self.plan.vocabulary_size or second >= self.plan.vocabulary_size) return error.InvalidLogits;
            if (first != proposal) {
                // The checkpoint is already in the other plane for every GDN layer.
                // Commit it by changing the shared plane index, with no GPU copies.
                self.verification_plane ^= 1;
                self.position -= 1;
            }
            return .{ first, second };
        }

        /// Finish the prompt in the same batched pass, then select from its last row.
        pub fn prefillGreedy(self: *Self, tokens: []const u32) !u32 {
            if (tokens.len == 0 or tokens.len > self.context - self.position or self.prefill_limit == 0) return error.ContextCapacity;
            const limit = @min(self.prefill_limit, max_batch);
            const prefix = ((tokens.len - 1) / limit) * limit;
            if (prefix != 0) try self.prefill(tokens[0..prefix]);
            try self.forward(tokens[prefix..], .greedy_last);
            return self.readWinner();
        }

        /// Advance the draft attention cache using verified target hidden rows.
        fn advanceDraft(self: *Self, inputs: []const u32, hidden: Buffer, select: bool) !u32 {
            const draft = self.mtp orelse return error.VerificationUnsupported;
            if (inputs.len == 0 or inputs.len > max_batch or inputs.len > self.context - self.draft_position) return error.ContextCapacity;
            const old_position = self.position;
            const old_batch = self.batch;
            defer { self.position = old_position; self.batch = old_batch; }
            self.position = self.draft_position;
            self.batch = @intCast(inputs.len);
            try self.loadInputs(inputs);
            const width = self.plan.hidden_size;
            const row_bytes = @as(u64, width) * 4;
            for (0..inputs.len) |i| {
                const e = view(self.draft_concat, i * row_bytes * 2, row_bytes);
                const h = view(self.draft_concat, (i * 2 + 1) * row_bytes, row_bytes);
                try self.add(.norm, k.quantGroups(self.dev.caps, .norm, width, 1), &.{ self.row(.embedding, @intCast(i)), self.w(draft.embedding_norm), e, self.buf(.aq), self.buf(.ad), self.buf(.sums) }, &k.quantParams(width, self.plan.rms_norm_epsilon, 0, 0, 0));
                try self.add(.norm, k.quantGroups(self.dev.caps, .norm, width, 1), &.{ view(hidden, i * row_bytes, row_bytes), self.w(draft.hidden_norm), h, self.buf(.aq), self.buf(.ad), self.buf(.sums) }, &k.quantParams(width, self.plan.rms_norm_epsilon, 0, 0, 0));
            }
            const columns = width * 2;
            try self.add(.draft_quant, k.q80Groups(columns, self.batch), &.{ self.draft_concat, self.buf(.aq), self.draft_scales }, &.{ columns, columns / 32, 0 });
            const tensor = self.index.tensors[draft.projection.index];
            const params = k.MatrixParams{ .row_bytes = @intCast(tensor.byte_size / width), .blocks = columns / 32, .rows = width, .out_stride = width * 4 };
            var words: [k.MatrixParams.WORDS + 1]u32 = undefined;
            words[0..k.MatrixParams.WORDS].* = params.words(.q8_0);
            words[k.MatrixParams.WORDS] = self.batch;
            try self.add(.draft_projection, .{ (self.batch + panel_tokens - 1) / panel_tokens, k.matrixGroups(self.dev.caps, width)[0], 1 }, &.{ self.w(draft.projection), self.buf(.aq), self.draft_scales, self.buf(.sums), self.buf(.hidden) }, &words);
            try self.norm(draft.layer.attn_norm);
            try self.executeLayer(draft.layer, self.draft_state);
            if (select) {
                try self.residualNorm(draft.head_norm);
                try self.greedyProjection(if (self.use_head_fusion) self.head_choice else null, self.batch - 1, self.draft_active_limit);
            }
            try self.flush();
            self.draft_position += self.batch;
            return if (select) try self.readWinner() else 0;
        }

        /// The draft is initialized after the first target token is selected.
        pub fn initDraft(self: *Self, prompt: []const u32, first: u32) !u32 {
            if (prompt.len == 0 or self.position != prompt.len or self.draft_position != 0) return error.ContextCapacity;
            self.draft_active_limit = self.draft_vocab_limit;
            if (self.draft_active_limit != 0) {
                var outside: usize = 0;
                for (prompt) |id| if (id >= self.draft_active_limit and id < self.plan.vocabulary_size -| 512) { outside += 1; };
                if (outside * 8 > prompt.len) self.draft_active_limit = 0;
            }
            _ = try self.advanceDraft(prompt[0..1], self.buf(.zero), false);
            const row_bytes = @as(u64, self.plan.hidden_size) * 4;
            var at: usize = 0;
            var input: [max_batch]u32 = undefined;
            while (at < prompt.len) {
                const n = @min(max_batch, prompt.len - at);
                for (0..n) |i| input[i] = if (at + i + 1 < prompt.len) prompt[at + i + 1] else first;
                const last = at + n == prompt.len;
                const next = try self.advanceDraft(input[0..n], view(self.draft_history, at * row_bytes, n * row_bytes), last);
                if (last) return next;
                at += n;
            }
            unreachable;
        }

        pub fn draftNext(self: *Self, accepted: []const u32) !u32 {
            if (accepted.len == 0 or accepted.len > 2 or self.position < accepted.len or self.draft_position != self.position + 1 - accepted.len) return error.ContextCapacity;
            const row_bytes = @as(u64, self.plan.hidden_size) * 4;
            return self.advanceDraft(accepted, view(self.draft_history, (self.position - accepted.len) * row_bytes, accepted.len * row_bytes), true);
        }

        fn readWinner(self: *Self) !u32 {
            const winner = self.buf(.winner);
            self.dev.fromDevice(winner, 0, 4);
            const id = std.mem.readInt(u32, winner.cpu[0..4], .little);
            if (id >= self.plan.vocabulary_size) return error.InvalidLogits;
            return id;
        }

        pub fn greedy(self: *Self, token: u32) !u32 {
            try self.forward(&.{token}, .greedy);
            return self.readWinner();
        }

        pub fn step(self: *Self, token: u32, logits: bool) ![]const f32 {
            try self.forward(&.{token}, if (logits) .logits else .none);
            if (!logits) return &.{};
            const result = self.buf(.logits_host);
            self.dev.fromDevice(result, 0, result.bytes);
            return @alignCast(std.mem.bytesAsSlice(f32, result.cpu[0 .. self.plan.vocabulary_size * 4]));
        }
    };
}
