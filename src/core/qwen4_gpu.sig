//! Native Qwen4 executor. Dense weights and recurrent state stay in VRAM.
//! Expert caches and sparse attention use caller-provided GPU storage.
const std = @import("std");
const gpu = @import("gpu");
const gguf = @import("gguf");
const q = @import("qwen4_plan");
const quant = @import("quantized_linear");
const k = @import("lfm3_kir");
const iq = @import("qwen4_iq_kir");
const iq_mma = @import("qwen4_sm120_mma");
const ops = @import("qwen4_kir");
const qsa = @import("qwen4_qsa_kir");
const mixers = @import("qwen35_kir");
const mma = @import("qwen35_sm120_mma");
const reference = @import("qwen4_reference");
const cpu = @import("qwen4_cpu_experts");
const worker = @import("worker_thread");
const Buffer = gpu.Buffer;
const timeout = 30_000_000;
const stage_size = 32 << 20;
const missing = std.math.maxInt(u16);
const expert_batch = q.active_experts + 1;
const ple_cache_capacity = 32768;
const token_cache_capacity = 256;
/// Dispatches of one submission. A pass that is watched can have over 1,536: with
/// no more room than that it fills a submission, and the card then reads each
/// launch from host memory (nvidia_device: `near`), about 1 us more for each.
pub const run_capacity = 2048;
const q4_layout = k.Layout{ .lanes = 4, .threads = 64, .tiled_q4 = true, .q4_lane_weights = true };
const recurrent_bytes = q.gdn_value_heads * q.gdn_head_dim * q.gdn_head_dim * 4;
const conv_bytes = q.gdn_qkv * 4 * 4;
const kv_width = q.kv_heads * q.head_size;

fn embeddingRow(source: gguf.Source, buffered: ?gguf.Source, offset: u64, bytes: usize, staging: []u8) ![]const u8 {
    if (buffered) |reader| {
        if (bytes > staging.len or !reader.read(offset, staging[0..bytes])) return error.ReadFailed;
        return staging[0..bytes];
    }
    return source.view(offset, bytes, 1) orelse return error.ReadFailed;
}

const PleReads = struct {
    source: gguf.Source,
    buffered: ?gguf.Source,
    tensor: gguf.TensorInfo,
    row_bytes: usize,
    rows: []const [q.ple_heads]u64,
    misses: [3 * q.ple_heads]usize = undefined,
    count: usize = 0,
    values: []const []f32,
    errors: [3 * q.ple_heads]?anyerror = @splat(null),

    fn rowAt(self: *const PleReads, i: usize) u64 {
        return self.rows[i / q.ple_heads][i % q.ple_heads];
    }

    fn resultAt(self: *const PleReads, i: usize) []f32 {
        return self.values[i / q.ple_heads][(i % q.ple_heads) * q.ple_width ..][0..q.ple_width];
    }

    fn read(self: *PleReads, i: usize) !void {
        const row = self.rowAt(i);
        var staging: [q.ple_width * 8]u8 = undefined;
        const raw = try embeddingRow(self.source, self.buffered, self.tensor.file_offset + row * self.row_bytes, self.row_bytes, &staging);
        try quant.dequantizeGgml(self.resultAt(i), raw, self.tensor.ggml_type);
    }

    fn lane(context: *anyopaque, lane_index: usize, lane_count: usize) void {
        const self: *PleReads = @ptrCast(@alignCast(context));
        var job = lane_index;
        while (job < self.count) : (job += lane_count) {
            const i = self.misses[job];
            self.read(i) catch |err| { self.errors[i] = err; };
        }
    }
};

/// One caller-owned job overlaps independent embedding reads with the draft
/// GPU graph. Cache publication stays on the executor thread.
const PlePrefetch = struct {
    thread: worker.Thread = .{},
    state: std.atomic.Value(u32) = .init(0),
    started: bool = false,
    source: gguf.Source = undefined,
    buffered: ?gguf.Source = null,
    tensor: gguf.TensorInfo = undefined,
    row_bytes: usize = 0,
    rows: [q.ple_heads]u64 = undefined,
    decoded: [q.hidden]f32 = undefined,
    misses: [q.ple_heads]usize = undefined,
    count: usize = 0,
    failure: ?anyerror = null,

    fn entry(raw: ?*anyopaque) void {
        const self: *PlePrefetch = @ptrCast(@alignCast(raw.?));
        while (true) {
            const state = self.state.load(.acquire);
            if (state == 3) return;
            if (state != 1) {
                worker.waitForChange(&self.state, state, 1000);
                continue;
            }
            var reads: PleReads = .{
                .source = self.source, .buffered = self.buffered,
                .tensor = self.tensor, .row_bytes = self.row_bytes,
                .rows = &.{self.rows}, .values = &.{&self.decoded},
            };
            self.failure = null;
            for (self.misses[0..self.count]) |i| {
                reads.read(i) catch |err| {
                    self.failure = err;
                    break;
                };
            }
            self.state.store(2, .release);
            worker.wakeAll(&self.state);
        }
    }

    fn wait(self: *PlePrefetch) void {
        while (self.state.load(.acquire) == 1) worker.waitForChange(&self.state, 1, 1000);
    }

    fn stop(self: *PlePrefetch) void {
        if (!self.started) return;
        self.wait();
        self.state.store(3, .release);
        worker.wakeAll(&self.state);
        self.thread.join() catch unreachable;
        self.started = false;
    }
};

pub const Kernel = enum { copy, residual_strength, attention_seen, plain, q80_quant, qsa_quant_mirror, swiglu, swiglu_hybrid, q4, q4_pair, q4_triple, q4_streams, q4_raw, q80, q80_tiled, q80_pair, q80_triple, q80_raw_pair, q80_raw_triple, q5, q5_pair, q5_triple, iq1s, iq1m, iq2xxs, iq2xs, q4_gate, q5_gate, iq1s_gate, iq1s_gate_mma_panel, iq1m_gate, iq2xxs_gate, iq2xxs_gate_union, iq2xxs_gate_mma, iq2xxs_gate_mma_panel, iq2xs_gate, iq2xs_gate_union, q4_down, q5_down, iq1s_down, iq1s_down_mma_panel, iq1m_down, iq2xxs_down, iq2xxs_down_union, iq2xxs_down_mma, iq2xxs_down_mma_panel, iq2xs_down, iq2xs_down_union, f32, bf16, norm, norm_q80, norm_q80_tile, combine_norm_q80, low, low_quant, mix, hc_q4_mix, hc_q4_mix_pair, hc_q4_mix_triple, combine, combine_tile, combine_panels, merge, merge_tile, ple_gate, ple_conv, ple_conv_to, conv, conv_to, conv_pair, conv_triple, gdn, gdn_to, gdn_pair, gdn_triple, prepare, prepare_kv, bulk_prepare, bulk_prepare_kv, scores, softmax, values, argmax_tiles, argmax_final, route_experts, route_experts_marked, clear_expert_marks, stage_expert_weights, route_union_pair, route_union_triple, gather_experts, cache_route, cache_route_pair, cache_route_triple, gather_cache, draft_input, qsa_query, qsa_pool, qsa_pool_panels, qsa_scores, qsa_select, qsa_merge, qsa_order, qsa_gather, qsa_values, qsa_reduce, qsa_attn_pair, qsa_attn_triple, qsa_softmax_wide, qsa_score_panels, qsa_softmax_panels, qsa_value_panels, bulk_q4_panels, bulk_q5_panels, bulk_draft_input, bulk_draft_norm, bulk_draft_q4_raw, bulk_ple_bf16, bulk_ple_f32, bulk_q4_transpose, bulk_q4_mma, bulk_norm_q80, bulk_q80_panels, bulk_conv, bulk_gdn, bulk_gdn_prepare, bulk_gdn_columns, bulk_gdn_normalize, bulk_q4_blocked, bulk_q5_blocked, tensor_gdn, tensor_round, tensor_round_joined, tensor_pack, tensor_q4, tensor_q5, tensor_pack_q8, tensor_q8, tensor_plan_clear, tensor_plan_count, tensor_plan_layout, tensor_plan_slots, tensor_merge, tensor_iq1s_gate, tensor_iq1s_down, tensor_iq1m_gate, tensor_iq1m_down, tensor_iq2xxs_gate, tensor_iq2xxs_down, tensor_iq2xs_gate, tensor_iq2xs_down, q5_four, route_union_four, cache_route_four, route_union_eight, cache_route_eight, route_union_sixteen, cache_route_sixteen, route_union_resident, route_union_resident_wide, route_union_resident_long, route_union_resident_extended, route_tensor_four, route_tensor_eight, route_tensor_sixteen, route_tensor_resident, route_tensor_resident_wide, route_tensor_resident_long, route_tensor_resident_extended, route_tensor_compact, route_union_compact, route_tensor_compact_extended, route_union_compact_extended, clear_union_grid, merge_experts_panel, iq1s_gate_union, iq1m_gate_union, iq1s_down_union, iq1m_down_union, f32_pair, bf16_pair, f32_triple, bf16_triple, iq1s_gate_persistent, iq1s_down_persistent, iq1m_gate_persistent, iq1m_down_persistent, iq2xxs_gate_persistent, iq2xxs_down_persistent, iq2xs_gate_persistent, iq2xs_down_persistent };
/// What is measured of the work inside the model when it is asked for
/// (beginLook). Dispatches are only added, none is changed: the results stay
/// what they are. The columns are the layers, the one that guesses ahead, and
/// the head.
pub const Look = struct {
    pub const columns = q.trunk_layers + 2;
    pub const guessing = q.trunk_layers;
    pub const head = q.trunk_layers + 1;
    pub const max_rows = 3;
    /// Values of a row whose mean square is one number.
    pub const cells = 256;
    pub const Op = enum(u8) { lookup, mix_in, remember, mix_again, pick, fetch, experts, word, other, watching };
    pub const op_count = 8;
    const chosen_bytes = max_rows * q.active_experts * 4;
    const weight_bytes = aligned(max_rows * expert_batch * 4);
    const miss_bytes = aligned((1 + max_rows * q.active_experts) * 4);
    const layer_bytes = chosen_bytes + weight_bytes + miss_bytes + max_rows * cells * 4;
    const score_bytes = aligned(max_rows * (q.experts + 1) * 4);
    const logit_bytes = q.vocabulary * 4;
    const logits_at = q.trunk_layers * layer_bytes + score_bytes;
    /// The layers that look back, and what is kept of each row of them.
    pub const max_backs = 16;
    const back_bytes = aligned(qsa.seen_words * 4);
    /// Row by row, in each layer by layer.
    const backs_bytes = max_backs * max_rows * back_bytes;
    const buffer_bytes = logits_at + max_rows * logit_bytes;

    on: bool = false,
    layer: ?u32 = null,
    buffer: Buffer = .{},
    /// What the layers look back at: gathered on the card, then copied once.
    gathered: Buffer = .{},
    back_buffer: Buffer = .{},
    /// Where the next dispatches belong.
    column: u8 = head,
    op: Op = .other,
    places: [run_capacity]struct { column: u8, op: Op } = undefined,
    ns: [columns][op_count]u64 = @splat(@splat(0)),
    other_ns: u64 = 0,
    watching_ns: u64 = 0,
    /// Rows of the last pass whose values were copied; 0: none.
    rows: u32 = 0,
    routed: [q.trunk_layers]bool = @splat(false),
    /// Whether the scores are those of each row.
    scored: bool = false,
    /// Rows whose next words were copied.
    guessed: u32 = 0,

    /// Of each layer that looks back, in their order, and each row: how many
    /// words it saw, and how many of the softmax's rows they take; 0: not kept.
    backs: [max_backs][max_rows]Reach = @splat(@splat(.{})),
    /// Blocks of a prompt go through the same attention; only times of them.
    in_block: bool = false,

    const Reach = struct { visible: u32 = 0, rows: u32 = 0 };
    /// What a word looked back at: the mean of the heads, row by row.
    pub const Back = struct {
        visible: u32,
        shares: []const f32,
        /// Four words each; null: the rows are the words themselves.
        pools: ?*const [qsa.selected_pools]u32,

        /// The place in the text of a row.
        pub fn place(self: *const Back, row: usize) u32 {
            const at: u32 = @intCast(row);
            const pools = self.pools orelse return at;
            if (at < q.indexer_top_k) return pools[at / qsa.pool_width] * qsa.pool_width + at % qsa.pool_width;
            return self.visible / qsa.pool_width * qsa.pool_width + at - q.indexer_top_k;
        }
    };

    /// What was copied of one row of one layer.
    pub const Row = struct {
        chosen: [q.active_experts]u32,
        /// Of the chosen ones, then of the shared one.
        weights: [expert_batch]f32,
        fetched: u32,
        /// Mean squares, stream by stream.
        squares: *const [cells]f32,
    };
};

const Scratch = enum { upload, input, rope, ple_input, route, route_weights, route_slots, winner, logits_host, residual, normalized, gates, low, mixed, block, qkv, coeff, key, value, query, scores, attention, expert_pair, expert_out, aq, ad, sums, expert_aq, expert_ad, expert_sums, ple_key, ple_value, ple_query, ple_gated, ple_normed, ple_history, logits, tiles, gathered, selected, misses, draft_residual, draft_concat, pair_input, pair_rope, pair_ple_input, pair_residual, ple_checkpoint, pair_logits, draft_aq, draft_ad, draft_sums, pair_mixed, pair_inject, pair_qkv, pair_coeff, pair_attention, pair_blocks, pair_normalized, pair_gates, pair_q80_scales, draft_input_host, draft_rope_host, third_input, third_rope, third_ple_input, third_residual, union_map, tensor_union_map, cpu_stage, expert_grids, index_raw_query, index_query, index_scores, index_tiles_a, index_tiles_b, index_selected, index_rope, kv_token, kv_compact, qsa_partials };

pub const InitStage = enum { setup, compile, load_program, scratch, codebooks, layer_dense, layer_experts, layer_state, kv_prefix_arena, kv_hot, kv_hot_scales, kv_host, kv_host_scales, kv_index, head, draft, rope, reset };
pub const Work = struct {
    init_stage: InitStage = .setup,
    init_kernel: ?Kernel = null,
    init_layer: ?usize = null,
    instructions: [16384]gpu.kir.Inst = undefined,
    types: [16384]gpu.kir.Ty = undefined,
    compile_memory: [24 << 20]u8 align(16) = undefined,
    code: [512 << 10]u8 align(16) = undefined,
    codebook: [65536]u64 = undefined,
    expert_read: [8 << 20]u8 = undefined,
    dispatches: [run_capacity]gpu.Dispatch = undefined,
    bindings: [run_capacity][12]Buffer = undefined,
    words: [run_capacity][12]u32 = undefined,
    tags: [run_capacity]Kernel = undefined,
    ends: [run_capacity]u64 = undefined,
    token_row: [q.hidden]f32 = undefined,
    token_cache_keys: [token_cache_capacity]u32 = undefined,
    token_cache_values: [token_cache_capacity][q.hidden]f32 = undefined,
    ple_cache_keys: [ple_cache_capacity]u64 = undefined,
    ple_cache_values: [ple_cache_capacity][q.ple_width]f32 = undefined,
};

const Weight = struct { buffer: Buffer = .{}, kind: u32 = 0, width: u32 = 0, rows: u32 = 0 };
fn joinWeights(first: Weight, second: Weight) ?Weight {
    if (first.kind != second.kind or first.width != second.width or first.buffer.gpu + first.buffer.bytes != second.buffer.gpu) return null;
    return .{ .buffer = gpu.device.external(first.buffer.gpu, first.buffer.bytes + second.buffer.bytes, &.{}), .kind = first.kind, .width = first.width, .rows = first.rows + second.rows };
}

const ExpertWeights = struct { gate_up: Weight, down: Weight };
const Slot = struct { expert: u16 = missing, age: u64 = 0 };
const LayerCache = struct {
    arena: Buffer = .{},
    slots: [q.experts]Slot = @splat(.{}),
    lookup: [q.experts]u16 = @splat(missing),
    capacity: usize = 0,
    complete: bool = false,
    backing: Buffer = .{},
    metadata: Buffer = .{},
    stride: u64 = 0,
    offsets: [3]u64 = @splat(0),
    sizes: [3]u64 = @splat(0),
};

const ExpertRoutes = struct { cache: *const LayerCache, slots: Buffer, weights: Buffer };

const State = struct {
    convolution: Buffer = .{},
    recurrent: Buffer = .{},
    kv: Buffer = .{},
    kv_scales: Buffer = .{},
    prefix_kv: Buffer = .{},
    host_kv: Buffer = .{},
    host_kv_scales: Buffer = .{},
    index_keys: Buffer = .{},
    index_pools: Buffer = .{},
};
pub const Profile = struct { ns: u64 = 0, dispatches: u64 = 0 };
pub const LayerCacheStats = struct {
    slots: usize = 0,
    device_resident: bool = false,
    accesses: u32 = 0,
    misses: u32 = 0,
    uploaded_bytes: u64 = 0,
};

pub const CachePlacement = enum { prefix, balanced, recurrent };
pub const Stats = struct {
    layers: [q.layer_count]LayerCacheStats = @splat(.{}),
    hits: u64 = 0,
    misses: u64 = 0,
    uploaded_bytes: u64 = 0,
    cache_bytes: u64 = 0,
    dense_bytes: u64 = 0,
    ple_hits: u64 = 0,
    ple_misses: u64 = 0,
    ple_prefetched: u64 = 0,
    host_lookup_ns: u64 = 0,
    token_lookup_ns: u64 = 0,
    gpu_submission_ns: u64 = 0,
    bulk_expert_tiles: u64 = 0,
    bulk_expert_eight_tiles: u64 = 0,
    bulk_expert_sixteen_tiles: u64 = 0,
    bulk_expert_resident_tiles: u64 = 0,
    bulk_expert_resident_wide_tiles: u64 = 0,
    bulk_expert_resident_long_tiles: u64 = 0,
    bulk_expert_resident_extended_tiles: u64 = 0,
    bulk_expert_compact_tiles: u64 = 0,
    bulk_attention_layers: u64 = 0,
    tensor_expert_layers: u64 = 0,
    bulk_ple_layers: u64 = 0,
    bulk_draft_rows: u64 = 0,
    bulk_index_pools: u64 = 0,
    bulk_attention_panel_rows: u64 = 0,
};
pub const ExpertKernels = enum { baseline, route, swiglu, both, compact, compact_swiglu, compact_four, compact_eight, compact_resident24, compact_resident32, compact_resident96, compact_resident192 };
/// Known prompt tokens can be processed in layer order across eight ordinary
/// three-row tiles, keeping all row storage fixed and caller-owned.
pub const bulk_prefill_tokens = 24;
pub const max_bulk_prefill_tokens = 2304;
pub fn validBulkRows(count: u32) bool {
    return count >= bulk_prefill_tokens and count <= max_bulk_prefill_tokens and count % bulk_prefill_tokens == 0;
}
const bulk_panel_tokens = 8;
// The fastest shapes of those measured on the RTX 5070 Laptop.
const q4_block = iq.DenseBlock{ .rows = 4, .tokens = 8, .threads = 128 };
const q5_block = iq.DenseBlock{ .rows = 4, .tokens = 6, .threads = 64 };
/// `prompt_tensor` moves a prompt chunk's low-bit products to the tensor
/// cores. The products agree with the integer kernels' to rounding.
const tc = iq.tensor;
const tensor_q4_shape = tc.Shape{ .row_tiles = 2, .panels = 6 };
const tensor_q5_shape = tc.Shape{ .row_tiles = 1, .panels = 8 };
const tensor_q8_panels = 8;
/// A multiple of every tensor-core kernel's tokens.
const tensor_grid_rows = 192;
/// Rows of padding that cost as much as one token on the token path.
const padding_worth = 6;
const padding_min_tokens = 64;
pub const TensorParts = packed struct(u5) { dense: bool = true, experts: bool = true, q80: bool = true, attention: bool = true, recurrent: bool = true };
const tensor_plan = tc.Plan{ .rows = max_bulk_prefill_tokens };
const tensor_formats = [_]tc.IqFormat{ .iq1_s, .iq1_m, .iq2_xxs, .iq2_xs };
fn tensorFormat(kind: u32) ?tc.IqFormat {
    return switch (kind) { 19 => .iq1_s, 29 => .iq1_m, 16 => .iq2_xxs, 17 => .iq2_xs, else => null };
}
fn tensorKernel(tag: Kernel) bool {
    return @intFromEnum(tag) >= @intFromEnum(Kernel.tensor_gdn) and @intFromEnum(tag) <= @intFromEnum(Kernel.tensor_iq2xs_down);
}
fn tensorExpert(format: tc.IqFormat, down: bool) Kernel {
    return switch (format) {
        .iq1_s => if (down) .tensor_iq1s_down else .tensor_iq1s_gate,
        .iq1_m => if (down) .tensor_iq1m_down else .tensor_iq1m_gate,
        .iq2_xxs => if (down) .tensor_iq2xxs_down else .tensor_iq2xxs_gate,
        .iq2_xs => if (down) .tensor_iq2xs_down else .tensor_iq2xs_gate,
    };
}
/// `prompt_panels` batches work over a whole prompt chunk that otherwise runs
/// a few rows at a time. Dense prompt attention runs in slices of this many query rows. Rows with
/// 256 or fewer visible positions keep the narrow softmax's sum order.
const attention_slice = 48;
/// Rows of index-selected prompt attention that run side by side.
const sparse_group = 8;
const attention_panel_min_visible = 257;
const dense_expert_tile = 4;
const large_expert_tile = 8;
const adaptive_expert_tile = 16;
const resident_expert_tile = 24;
const wide_resident_expert_tile = 32;
const long_resident_expert_tile = 96;
const extended_resident_expert_tile = 192;
const min_expert_stage_rows = 192;
const BulkScratch = enum { mixed, inject, qkv, coeff, attention, blocks, aq, ad, sums, aq_transposed, hc, q80_scales, stage_logits, stage_slots, stage_weights, panel_scores };

fn view(parent: Buffer, offset: u64, bytes: u64) Buffer {
    return gpu.device.external(parent.gpu + offset, bytes, if (parent.cpu.len == 0) &.{} else parent.cpu[@intCast(offset)..][0..@intCast(bytes)]);
}

fn aligned(bytes: u64) u64 { return std.mem.alignForward(u64, bytes, 16); }

fn lowFormat(kind: u32) ?iq.Format {
    return switch (kind) { 12 => .q4_k, 13 => .q5_k, 16 => .iq2_xxs, 17 => .iq2_xs, 19 => .iq1_s, 29 => .iq1_m, else => null };
}

fn gpuRowBytes(tensor: gguf.TensorInfo) u64 {
    if (tensor.ggml_type == 1) return tensor.dimensions[0] * 4; // PLE convolution weights become F32.
    return tensor.dimensions[0] / gguf.typeTraits(tensor.ggml_type).?.elements_per_block * gguf.typeTraits(tensor.ggml_type).?.bytes_per_block;
}

pub fn Executor(comptime capacity: usize, comptime max_context: usize) type {
    if (max_context == 0 or max_context > 131072) @compileError("unsupported Qwen4 GPU capacity");
    return struct {
        const Self = @This();
        dev: gpu.Device,
        source: gguf.Source,
        buffered_embeddings: ?gguf.Source = null,
        index: *const gguf.Index(capacity),
        plan: *const q.Plan,
        work: *Work,
        programs: [@typeInfo(Kernel).@"enum".field_names.len]?gpu.Program = @splat(null),
        scratch: [@typeInfo(Scratch).@"enum".field_names.len]Buffer = @splat(.{}),
        residual_arena: Buffer = .{},
        prefix_arena: Buffer = .{},
        prefix_stride: u64 = 0,
        prefix_next: u64 = 0,
        bulk_stage: Buffer = .{},
        bulk_prefill: bool = false,
        bulk_rows: u32 = bulk_prefill_tokens,
        bulk_capacity: u32 = bulk_prefill_tokens,
        /// The rows of the chunk that are prompt tokens; the rest are padding.
        bulk_live: u32 = bulk_prefill_tokens,
        bulk_projections: bool = false,
        bulk_hc: bool = false,
        bulk_attention: bool = false,
        bulk_attention_active: bool = false,
        bulk_ple: bool = false,
        bulk_ple_active: bool = false,
        bulk_draft: bool = false,
        bulk_draft_active: bool = false,
        bulk_index: bool = false,
        bulk_index_active: bool = false,
        prompt_panels: bool = false,
        prompt_panels_active: bool = false,
        prompt_tensor: bool = false,
        prompt_tensor_active: bool = false,
        /// For checks: which products `prompt_tensor` moves.
        tensor_parts: TensorParts = .{},
        /// For checks: a decode tile's sparse attention side by side.
        tile_attention: bool = true,
        /// The routes of one chunk by expert, and the codebooks as f16.
        tensor_routes: Buffer = .{},
        tensor_tables: [tensor_formats.len]Buffer = @splat(.{}),
        fused_hc: bool = false,
        fused_hc_active: bool = false,
        expert_tile: u32 = 0,
        expert_capacity: u32 = 0,
        expert_mma: bool = false,
        expert_mma_active: bool = false,
        expert_mma_decode: bool = false,
        stage_experts: Buffer = .{},
        stage_experts_active: bool = false,
        expert_marks: Buffer = .{},
        bulk_scratch: [@typeInfo(BulkScratch).@"enum".field_names.len]Buffer = @splat(.{}),
        cpu_runner: ?*cpu.Runner = null,
        ple_scheduler: ?cpu.Scheduler = null,
        ple_prefetch: PlePrefetch = .{},
        ple_prefetch_active: bool = false,
        ple_prefetch_token: u32 = 0,
        batched_ple: bool = false,
        check_ple: bool = false,
        swiglu_block: bool = false,
        compact_cache: bool = false,
        aged_cache: bool = false,
        persistent_union: bool = false,
        persistent_union_active: bool = false,
        tiled_attention: bool = false,
        batched_attention: bool = false,
        wide_softmax: bool = false,
        mirror_kv: bool = false,
        mirror_active: bool = false,
        dense: [q.trunk_layers + 2]Buffer = @splat(.{}),
        weights: [capacity]Weight = @splat(.{}),
        cache: [q.layer_count]LayerCache = @splat(.{}),
        states: [q.trunk_layers]State = @splat(.{}),
        draft_state: State = .{},
        tentative_states: [q.trunk_layers]State = @splat(.{}),
        third_states: [q.trunk_layers]State = @splat(.{}),
        active_row: usize = 0,
        chain_enabled: bool = false,
        lazy_draft_kv: bool = false,
        draft_enabled: bool = false,
        draft_vocabulary: u32 = q.vocabulary,
        second_draft_vocabulary: ?u32 = null,
        pair_enabled: bool = false,
        grids: [3]Buffer = @splat(.{}),
        count: usize = 0,
        indirect_count: usize = 0,
        position: usize = 0,
        context: usize = 0,
        kv_hot: usize = 0,
        age: u64 = 0,
        previous: [2]u32 = @splat(0),
        stats: Stats = .{},
        host_clock: ?*const fn () u64 = null,
        look: Look = .{},
        profiling: bool = false,
        profile: [@typeInfo(Kernel).@"enum".field_names.len]Profile = @splat(.{}),

        pub fn init(self: *Self, dev: gpu.Device, source: gguf.Source, index: *const gguf.Index(capacity), plan: *const q.Plan, work: *Work, cache_budget: u64, full_resident: bool, adaptive: bool, enable_draft: bool, enable_chain: bool, cpu_runner: ?*cpu.Runner, context: usize, expert_kernels: ExpertKernels, tiled_attention: bool, batched_attention: bool, wide_softmax: bool, bulk_prefill: bool, bulk_projections: bool, bulk_mma: bool, bulk_hc: bool, kv_hot: usize, mirror_kv: bool, bulk_rows: u32, cache_placement: CachePlacement, expert_mma: bool, expert_mma_prefill_only: bool, bulk_attention: bool, bulk_ple: bool, aged_cache: bool, persistent_union: bool, bulk_draft: bool, bulk_index: bool, fused_hc: bool, stage_experts: bool, prompt_panels: bool, prompt_tensor: bool) !void {
            work.init_stage = .setup;
            work.init_kernel = null;
            work.init_layer = null;
            if (!validBulkRows(bulk_rows)) return error.ContextCapacity;
            if (cache_placement != .prefix and !adaptive) return error.Unsupported;
            if (context == 0 or context > max_context) return error.ContextCapacity;
            const long_context = context > q.indexer_top_k;
            if (kv_hot == 0 or kv_hot > context or (!long_context and kv_hot != context)) return error.ContextCapacity;
            if (bulk_prefill and !enable_chain) return error.Unsupported;
            if (bulk_attention and (!bulk_hc or !bulk_projections)) return error.Unsupported;
            if (bulk_draft and (!enable_draft or !bulk_hc or bulk_mma)) return error.Unsupported;
            if (bulk_index and !bulk_attention and !bulk_draft) return error.Unsupported;
            if (prompt_panels and (!bulk_attention or !bulk_index or !wide_softmax or !long_context)) return error.Unsupported;
            if (prompt_tensor and (!prompt_panels or !stage_experts or !dev.caps.mma or !dev.caps.indirect)) return error.Unsupported;
            if ((bulk_projections and !bulk_prefill) or ((bulk_mma or bulk_hc) and !bulk_projections)) return error.Unsupported;
            const enable_pair = full_resident or enable_draft;
            const rows: u64 = if (enable_chain) 3 else 2;
            const expert_tile: u32 = switch (expert_kernels) {
                .compact_four => dense_expert_tile,
                .compact_eight => large_expert_tile,
                .compact_resident24 => resident_expert_tile,
                .compact_resident32 => wide_resident_expert_tile,
                .compact_resident96 => long_resident_expert_tile,
                .compact_resident192 => extended_resident_expert_tile,
                else => 0,
            };
            const bulk_experts = expert_tile != 0;
            const compact_grid = persistent_union and dev.caps.indirect and expert_tile >= long_resident_expert_tile;
            const extended_grid = expert_tile >= extended_resident_expert_tile;
            if (stage_experts and (!adaptive or expert_tile < resident_expert_tile or bulk_rows < min_expert_stage_rows)) return error.Unsupported;
            if (bulk_experts and (!bulk_hc or cpu_runner != null)) return error.Unsupported;
            const swiglu_block = bulk_experts or expert_kernels == .swiglu or expert_kernels == .both or expert_kernels == .compact_swiglu;
            const compact_cache = bulk_experts or expert_kernels == .compact or expert_kernels == .compact_swiglu;
            if (aged_cache and (!compact_cache or !adaptive)) return error.Unsupported;
            const warp_route = expert_kernels == .route or expert_kernels == .both or compact_cache;
            self.* = .{ .dev = dev, .source = source, .index = index, .plan = plan, .work = work, .draft_enabled = enable_draft, .pair_enabled = enable_pair, .chain_enabled = enable_chain, .cpu_runner = cpu_runner, .context = context, .swiglu_block = swiglu_block, .compact_cache = compact_cache, .aged_cache = aged_cache, .persistent_union = persistent_union, .persistent_union_active = persistent_union, .tiled_attention = tiled_attention, .batched_attention = batched_attention, .wide_softmax = long_context and wide_softmax, .bulk_prefill = bulk_prefill, .bulk_rows = bulk_rows, .bulk_capacity = bulk_rows, .bulk_projections = bulk_projections, .bulk_hc = bulk_hc, .bulk_attention = bulk_attention, .bulk_attention_active = bulk_attention, .bulk_ple = bulk_ple, .bulk_ple_active = bulk_ple, .bulk_draft = bulk_draft, .bulk_draft_active = bulk_draft, .bulk_index = bulk_index, .bulk_index_active = bulk_index, .prompt_panels = prompt_panels, .prompt_panels_active = prompt_panels, .prompt_tensor = prompt_tensor, .prompt_tensor_active = prompt_tensor, .fused_hc = fused_hc, .fused_hc_active = fused_hc, .expert_tile = expert_tile, .expert_capacity = expert_tile, .expert_mma = expert_mma, .expert_mma_active = expert_mma, .expert_mma_decode = expert_mma and !expert_mma_prefill_only, .kv_hot = kv_hot, .mirror_kv = long_context and mirror_kv, .mirror_active = long_context and mirror_kv };
            @memset(&work.token_cache_keys, std.math.maxInt(u32));
            @memset(&work.ple_cache_keys, std.math.maxInt(u64));
            errdefer self.deinit();
            work.init_stage = .compile;
            const storage = gpu.kir.Storage{ .insts = &work.instructions, .tys = &work.types };
            for (0..self.programs.len) |i| {
                const tag: Kernel = @enumFromInt(i);
                work.init_stage = .compile;
                work.init_kernel = tag;
                if (!long_context and @intFromEnum(tag) >= @intFromEnum(Kernel.qsa_query) and @intFromEnum(tag) < @intFromEnum(Kernel.bulk_q4_panels)) continue;
                if (tag == .qsa_quant_mirror and !self.mirror_kv) continue;
                if (tag == .qsa_attn_pair and (!batched_attention or !enable_pair)) continue;
                if (tag == .qsa_attn_triple and (!batched_attention or !enable_chain)) continue;
                if (tag == .qsa_softmax_wide and !wide_softmax) continue;
                if ((tag == .qsa_score_panels or tag == .qsa_softmax_panels or tag == .qsa_value_panels) and !prompt_panels) continue;
                if (@intFromEnum(tag) >= @intFromEnum(Kernel.iq1s_gate_persistent) and !persistent_union) continue;
                if ((tag == .iq2xs_gate_persistent or tag == .iq2xs_down_persistent) and !compact_grid) continue;
                if (tag == .bulk_q5_panels and !bulk_attention) continue;
                if ((tag == .bulk_draft_input or tag == .bulk_draft_norm or tag == .bulk_draft_q4_raw) and !bulk_draft) continue;
                if (tag == .qsa_pool_panels and !bulk_index) continue;
                if ((tag == .hc_q4_mix or tag == .hc_q4_mix_pair or tag == .hc_q4_mix_triple) and !fused_hc) continue;
                if (!stage_experts and (tag == .route_experts_marked or tag == .clear_expert_marks or
                    tag == .stage_expert_weights)) continue;
                if (tag == .hc_q4_mix_pair and !enable_pair) continue;
                if (tag == .hc_q4_mix_triple and !enable_chain) continue;
                if ((tag == .bulk_ple_bf16 or tag == .bulk_ple_f32) and !bulk_ple and !bulk_index) continue;
                if (tag == .bulk_q4_panels and (!bulk_projections or bulk_mma)) continue;
                if ((tag == .bulk_prepare or tag == .bulk_prepare_kv) and !bulk_index) continue;
                if (tag == .bulk_q4_transpose and !bulk_mma) continue;
                if ((tag == .bulk_norm_q80 or tag == .bulk_q80_panels or tag == .combine_panels) and !bulk_hc) continue;
                if ((tag == .bulk_conv or tag == .bulk_gdn) and (!bulk_hc or dev.caps.shared_bytes < mixers.gdn_batch_shared_bytes)) continue;
                if ((tag == .bulk_gdn_prepare or tag == .bulk_gdn_columns or tag == .bulk_gdn_normalize or tag == .bulk_q4_blocked or tag == .bulk_q5_blocked) and !prompt_panels) continue;
                if (tensorKernel(tag) and !prompt_tensor) continue;
                if ((tag == .q5_four or tag == .route_union_four or tag == .merge_experts_panel) and !bulk_experts) continue;
                if (tag == .cache_route_four and (!bulk_experts or !adaptive)) continue;
                if (tag == .route_union_sixteen and (expert_tile < wide_resident_expert_tile or !adaptive)) continue;
                if (tag == .cache_route_sixteen and (expert_tile < wide_resident_expert_tile or !adaptive)) continue;
                if (tag == .route_tensor_sixteen and (!expert_mma or expert_tile < wide_resident_expert_tile or !adaptive)) continue;
                if (tag == .route_union_eight and expert_tile < large_expert_tile) continue;
                if (tag == .route_union_resident and expert_tile < resident_expert_tile) continue;
                if ((tag == .route_union_compact or tag == .clear_union_grid) and !compact_grid) continue;
                if (tag == .route_tensor_compact and (!compact_grid or !expert_mma)) continue;
                if (tag == .route_union_resident_long and expert_tile < long_resident_expert_tile) continue;
                if (tag == .route_union_resident_extended and !extended_grid) continue;
                if (tag == .route_tensor_resident_extended and (!extended_grid or !expert_mma)) continue;
                if (tag == .route_union_compact_extended and (!extended_grid or !compact_grid)) continue;
                if (tag == .route_tensor_compact_extended and (!extended_grid or !compact_grid or !expert_mma)) continue;
                if (tag == .route_union_resident_wide and expert_tile < wide_resident_expert_tile) continue;
                if (tag == .cache_route_eight and (expert_tile < large_expert_tile or !adaptive)) continue;
                if ((tag == .f32_pair or tag == .bf16_pair) and (!enable_pair or !compact_cache)) continue;
                if ((tag == .f32_triple or tag == .bf16_triple) and (!enable_chain or !compact_cache)) continue;
                if (tag == .route_tensor_four and (!expert_mma or expert_tile < dense_expert_tile)) continue;
                if (tag == .route_tensor_eight and (!expert_mma or expert_tile < large_expert_tile)) continue;
                if (tag == .route_tensor_resident and (!expert_mma or expert_tile < resident_expert_tile)) continue;
                if (tag == .route_tensor_resident_long and (!expert_mma or expert_tile < long_resident_expert_tile)) continue;
                if (tag == .route_tensor_resident_wide and (!expert_mma or expert_tile < wide_resident_expert_tile)) continue;
                if (tag == .iq2xxs_gate_mma or tag == .iq2xxs_down_mma or tag == .iq2xxs_gate_mma_panel or tag == .iq2xxs_down_mma_panel or tag == .iq1s_gate_mma_panel or tag == .iq1s_down_mma_panel) {
                    const panel = tag == .iq2xxs_gate_mma_panel or tag == .iq2xxs_down_mma_panel or tag == .iq1s_gate_mma_panel or tag == .iq1s_down_mma_panel;
                    if (expert_mma and enable_pair and (!panel or bulk_experts)) {
                        const parallel = panel and dev.caps.max_group >= 256 and dev.caps.shared_bytes >= 4096;
                        const binary = if (parallel) switch (tag) {
                            .iq1s_gate_mma_panel => try iq_mma.unionParallelIn(&work.compile_memory, &work.code, false, .iq1_s),
                            .iq1s_down_mma_panel => try iq_mma.unionParallelIn(&work.compile_memory, &work.code, true, .iq1_s),
                            .iq2xxs_gate_mma_panel => try iq_mma.unionParallelIn(&work.compile_memory, &work.code, false, .iq2_xxs),
                            .iq2xxs_down_mma_panel => try iq_mma.unionParallelIn(&work.compile_memory, &work.code, true, .iq2_xxs),
                            else => unreachable,
                        } else switch (tag) {
                            .iq1s_gate_mma_panel => try iq_mma.iq1SUnionPanelIn(&work.compile_memory, &work.code, false),
                            .iq1s_down_mma_panel => try iq_mma.iq1SUnionPanelIn(&work.compile_memory, &work.code, true),
                            .iq2xxs_gate_mma => try iq_mma.iq2UnionIn(&work.compile_memory, &work.code, false),
                            .iq2xxs_down_mma => try iq_mma.iq2UnionIn(&work.compile_memory, &work.code, true),
                            .iq2xxs_gate_mma_panel => try iq_mma.iq2UnionPanelIn(&work.compile_memory, &work.code, false, iq_mma.panel_targets),
                            .iq2xxs_down_mma_panel => try iq_mma.iq2UnionPanelIn(&work.compile_memory, &work.code, true, iq_mma.panel_targets),
                            else => unreachable,
                        };
                        work.init_stage = .load_program;
                        self.programs[i] = try dev.load(&binary);
                    }
                    continue;
                }
                if (tag == .bulk_q4_mma) {
                    if (bulk_mma) {
                        const binary = try mma.exactProjectionIn(&work.compile_memory, &work.code, .dual);
                        self.programs[i] = try dev.load(&binary);
                    }
                    continue;
                }
                if (tag == .swiglu_hybrid and cpu_runner == null) continue;
                if (!enable_draft and (tag == .q4_raw or tag == .q4_gate or tag == .q4_down or tag == .q4_streams or tag == .draft_input)) continue;
                if (!enable_pair and (tag == .q4_pair or tag == .q80_pair or tag == .q80_raw_pair or tag == .gdn_to or tag == .conv_to or tag == .gdn_pair or tag == .conv_pair or tag == .ple_conv_to)) continue;
                if (!enable_pair and tag == .q5_pair) continue;
                if (!enable_pair and (tag == .norm_q80_tile or tag == .combine_tile or tag == .merge_tile)) continue;
                if (!enable_pair and (tag == .route_union_pair or tag == .iq2xxs_gate_union or tag == .iq2xxs_down_union or tag == .iq2xs_gate_union or tag == .iq2xs_down_union or
                    tag == .iq1s_gate_union or tag == .iq1m_gate_union or tag == .iq1s_down_union or tag == .iq1m_down_union)) continue;
                if (!enable_chain and tag == .route_union_triple) continue;
                if (!enable_chain and (tag == .q4_triple or tag == .q80_triple or tag == .q80_raw_triple or tag == .q5_triple or tag == .gdn_triple or tag == .conv_triple)) continue;
                if (dev.caps.shared_bytes < mixers.gdn_batch_shared_bytes and (tag == .gdn_pair or tag == .gdn_triple or tag == .conv_pair or tag == .conv_triple)) continue;
                if (tag == .cache_route_pair and (!enable_pair or !adaptive)) continue;
                if (tag == .cache_route_triple and (!enable_chain or !adaptive)) continue;
                const kernel = try switch (tag) {
                    .copy => k.copy(storage, dev.caps),
                    .residual_strength => ops.residualStrength(storage, dev.caps),
                    .attention_seen => qsa.attentionSeen(storage, dev.caps),
                    .plain => k.quant(storage, dev.caps, .plain),
                    .q80_quant => k.q80Quant(storage, dev.caps),
                    .qsa_quant_mirror => k.q80QuantWithMirror(storage, dev.caps, q.head_size),
                    .swiglu => if (swiglu_block) k.quantSwiGluPairBlock(storage, dev.caps) else k.quantSwiGluPairNarrow(storage, dev.caps),
                    .swiglu_hybrid => k.quantSwiGluHalfExperts(storage, dev.caps, q.active_experts),
                    .q4 => k.matrixWith(storage, dev.caps, q4_layout, .q4_k, 1),
                    .q4_pair => k.matrixWith(storage, dev.caps, q4_layout, .q4_k, 2),
                    .q4_triple => k.matrixWith(storage, dev.caps, q4_layout, .q4_k, 3),
                    .q4_streams => k.matrixWith(storage, dev.caps, q4_layout, .q4_k, q.streams),
                    .q4_raw => k.matrixWith(storage, dev.caps, .{ .lanes = 4, .threads = 128 }, .q4_k, 1),
                    .q80_tiled => ops.q80Tiled(storage, dev.caps, 1),
                    .q80_pair => ops.q80Tiled(storage, dev.caps, 2),
                    .q80_triple => ops.q80Tiled(storage, dev.caps, 3),
                    .q80 => k.matrixWith(storage, dev.caps, .{ .lanes = 4, .threads = 128 }, .q8_0, 1),
                    .q80_raw_pair => k.matrixWith(storage, dev.caps, .{ .lanes = 4, .threads = 128 }, .q8_0, 2),
                    .q80_raw_triple => k.matrixWith(storage, dev.caps, .{ .lanes = 4, .threads = 128 }, .q8_0, 3),
                    .q5 => iq.matrix(storage, dev.caps, .q5_k),
                    .q5_pair => iq.matrixQ5Tile(storage, dev.caps, 2),
                    .q5_triple => iq.matrixQ5Tile(storage, dev.caps, 3),
                    .iq1s => iq.matrix(storage, dev.caps, .iq1_s),
                    .iq1m => iq.matrix(storage, dev.caps, .iq1_m),
                    .iq2xxs => iq.matrix(storage, dev.caps, .iq2_xxs),
                    .iq2xs => iq.matrix(storage, dev.caps, .iq2_xs),
                    .q4_gate => iq.matrixExperts(storage, dev.caps, .q4_k, false),
                    .q5_gate => iq.matrixExperts(storage, dev.caps, .q5_k, false),
                    .iq1s_gate => iq.matrixExperts(storage, dev.caps, .iq1_s, false),
                    .iq1m_gate => iq.matrixExperts(storage, dev.caps, .iq1_m, false),
                    .iq2xxs_gate => iq.matrixExperts(storage, dev.caps, .iq2_xxs, false),
                    .iq2xxs_gate_union => iq.matrixIQ2Union(storage, dev.caps, false),
                    .iq2xxs_gate_mma, .iq2xxs_down_mma, .iq2xxs_gate_mma_panel, .iq2xxs_down_mma_panel, .iq1s_gate_mma_panel, .iq1s_down_mma_panel => unreachable,
                    .iq2xs_gate_union => iq.matrixExpertUnion(storage, dev.caps, .iq2_xs, false),
                    .iq2xs_gate => iq.matrixExperts(storage, dev.caps, .iq2_xs, false),
                    .q4_down => iq.matrixExperts(storage, dev.caps, .q4_k, true),
                    .q5_down => iq.matrixExperts(storage, dev.caps, .q5_k, true),
                    .iq1s_down => iq.matrixExperts(storage, dev.caps, .iq1_s, true),
                    .iq1m_down => iq.matrixExperts(storage, dev.caps, .iq1_m, true),
                    .iq2xxs_down => iq.matrixExperts(storage, dev.caps, .iq2_xxs, true),
                    .iq2xxs_down_union => iq.matrixIQ2Union(storage, dev.caps, true),
                    .iq2xs_down_union => iq.matrixExpertUnion(storage, dev.caps, .iq2_xs, true),
                    .iq2xs_down => iq.matrixExperts(storage, dev.caps, .iq2_xs, true),
                    .f32 => ops.matrixFloat(storage, dev.caps, false),
                    .bf16 => ops.matrixFloat(storage, dev.caps, true),
                    .norm => ops.groupedNorm(storage, dev.caps),
                    .norm_q80 => ops.groupedNormQ80(storage, dev.caps),
                    .norm_q80_tile => ops.groupedNormQ80Tile(storage, dev.caps),
                    .combine_norm_q80 => ops.combinedNormQ80(storage, dev.caps),
                    .low => ops.mixActivation(storage, dev.caps),
                    .low_quant => ops.mixActivationQuant(storage, dev.caps),
                    .mix => ops.mixStreams(storage, dev.caps),
                    .hc_q4_mix => k.matrixQ4Mix4(storage, dev.caps, q4_layout, 1, q.hidden),
                    .hc_q4_mix_pair => k.matrixQ4Mix4(storage, dev.caps, q4_layout, 2, q.hidden),
                    .hc_q4_mix_triple => k.matrixQ4Mix4(storage, dev.caps, q4_layout, 3, q.hidden),
                    .combine => ops.combineStreams(storage, dev.caps),
                    .combine_tile => ops.combineStreamsTile(storage, dev.caps),
                    .combine_panels => ops.combineStreamsContiguous(storage, dev.caps),
                    .merge => ops.mergeExpertsIntoResidual(storage, dev.caps),
                    .merge_tile => if (cpu_runner == null)
                        ops.mergeExpertsTile(storage, dev.caps, true)
                    else
                        ops.mergeExpertsTile(storage, dev.caps, false),
                    .ple_gate => ops.pleGate(storage, dev.caps),
                    .ple_conv => ops.pleConvolution(storage, dev.caps),
                    .ple_conv_to => ops.pleConvolutionTo(storage, dev.caps),
                    .conv => mixers.gdnConvolution(storage, dev.caps),
                    .conv_to => mixers.gdnConvolutionTo(storage, dev.caps),
                    .conv_pair => mixers.gdnConvolutionTile(storage, dev.caps, 2),
                    .conv_triple => mixers.gdnConvolutionTile(storage, dev.caps, 3),
                    .gdn => mixers.gdnStepSigmoid(storage, dev.caps),
                    .gdn_to => mixers.gdnStepSigmoidTo(storage, dev.caps),
                    .gdn_pair => mixers.gdnSigmoidTile(storage, dev.caps, 2),
                    .gdn_triple => mixers.gdnSigmoidTile(storage, dev.caps, 3),
                    .prepare => mixers.prepareAttentionGrouped(storage, dev.caps, q.kv_heads),
                    .prepare_kv => mixers.prepareAttentionKvGrouped(storage, dev.caps, q.kv_heads),
                    .bulk_prepare => mixers.prepareAttentionRows(storage, dev.caps, q.kv_heads, false),
                    .bulk_prepare_kv => mixers.prepareAttentionRows(storage, dev.caps, q.kv_heads, true),
                    .scores => if (tiled_attention) qsa.attentionScoresTiled(storage, dev.caps, 1) else mixers.attentionScoresGrouped(storage, dev.caps, q.kv_heads),
                    .softmax => mixers.attentionSoftmax(storage, dev.caps),
                    .values => mixers.attentionValuesGrouped(storage, dev.caps, q.kv_heads),
                    .argmax_tiles => mixers.greedyArgmax(storage, dev.caps, false),
                    .argmax_final => mixers.greedyArgmax(storage, dev.caps, true),
                    .route_experts => ops.routeExperts(storage, dev.caps),
                    .route_experts_marked => ops.routeExpertsMarked(storage, dev.caps),
                    .clear_expert_marks => ops.clearExpertMarks(storage, dev.caps),
                    .stage_expert_weights => ops.stageExpertWeights(storage, dev.caps),
                    .route_union_pair => if (cpu_runner == null)
                        ops.routeUnion(storage, dev.caps, 2, iq.union_record_bytes, true)
                    else
                        ops.routeUnion(storage, dev.caps, 2, iq.union_record_bytes, false),
                    .route_union_triple => if (cpu_runner == null)
                        ops.routeUnion(storage, dev.caps, 3, iq.union_record_bytes, true)
                    else
                        ops.routeUnion(storage, dev.caps, 3, iq.union_record_bytes, false),
                    .gather_experts => ops.gatherExperts(storage, dev.caps),
                    .cache_route => if (aged_cache) ops.cacheRouteAged(storage, dev.caps, 1) else if (warp_route) ops.cacheRouteWarp(storage, dev.caps, 1, compact_cache) else ops.cacheRoute(storage, dev.caps),
                    .cache_route_pair => if (aged_cache) ops.cacheRouteAged(storage, dev.caps, 2) else if (warp_route) ops.cacheRouteWarp(storage, dev.caps, 2, compact_cache) else ops.cacheRouteTile(storage, dev.caps, 2),
                    .cache_route_triple => if (aged_cache) ops.cacheRouteAged(storage, dev.caps, 3) else if (warp_route) ops.cacheRouteWarp(storage, dev.caps, 3, compact_cache) else ops.cacheRouteTile(storage, dev.caps, 3),
                    .gather_cache => if (compact_cache) ops.gatherCachePacked(storage, dev.caps) else ops.gatherCache(storage, dev.caps),
                    .draft_input => ops.draftInput(storage, dev.caps),
                    .qsa_query => qsa.prepareQuery(storage, dev.caps),
                    .qsa_pool => qsa.poolKey(storage, dev.caps),
                    .qsa_pool_panels => qsa.poolKeyPanels(storage, dev.caps),
                    .qsa_scores => qsa.indexScores(storage, dev.caps),
                    .qsa_select => qsa.selectPages(storage, dev.caps),
                    .qsa_merge => qsa.mergePages(storage, dev.caps),
                    .qsa_order => qsa.orderSelected(storage, dev.caps),
                    .qsa_gather => if (kv_hot < context) qsa.gatherTieredKV(storage, dev.caps) else qsa.gatherKV(storage, dev.caps),
                    .qsa_values => qsa.valuePartials(storage, dev.caps),
                    .qsa_reduce => qsa.reduceValues(storage, dev.caps),
                    .qsa_attn_pair => qsa.attentionScoresTiled(storage, dev.caps, 2),
                    .qsa_attn_triple => qsa.attentionScoresTiled(storage, dev.caps, 3),
                    .qsa_softmax_wide => qsa.attentionSoftmaxWide(storage, dev.caps),
                    .qsa_score_panels => qsa.attentionScorePanels(storage, dev.caps),
                    .qsa_softmax_panels => qsa.attentionSoftmaxPanels(storage, dev.caps),
                    .qsa_value_panels => qsa.attentionValuePanels(storage, dev.caps),
                    .bulk_q4_panels => k.matrixPanelsWith(storage, dev.caps, q4_layout, .q4_k, bulk_panel_tokens, false),
                    .bulk_q5_panels => iq.matrixQ5Panels(storage, dev.caps, dense_expert_tile),
                    .bulk_draft_input => ops.draftInputPanels(storage, dev.caps),
                    .bulk_draft_norm => ops.groupedNormPanels(storage, dev.caps),
                    .bulk_draft_q4_raw => k.matrixPanelsWith(storage, dev.caps, .{.lanes = 4, .threads = 128}, .q4_k, bulk_panel_tokens, false),
                    .bulk_ple_bf16 => ops.matrixFloatPanel(storage, dev.caps, true, 8),
                    .bulk_ple_f32 => ops.matrixFloatPanel(storage, dev.caps, false, 8),
                    .bulk_q4_transpose => k.transposeQ4Activations(storage, dev.caps),
                    .bulk_q4_mma => unreachable,
                    .bulk_norm_q80 => ops.groupedNormQ80Panels(storage, dev.caps),
                    .bulk_q80_panels => ops.q80Panels(storage, dev.caps, bulk_panel_tokens),
                    .bulk_conv => mixers.gdnConvolutionPackedBatch(storage, dev.caps),
                    .bulk_gdn => mixers.gdnSigmoidBatch(storage, dev.caps),
                    .bulk_q4_blocked => iq.matrixQ4Blocked(storage, dev.caps, q4_block),
                    .bulk_q5_blocked => iq.matrixQ5Blocked(storage, dev.caps, q5_block),
                    .tensor_round => tc.roundActivations(storage, dev.caps, false),
                    .tensor_round_joined => tc.roundActivations(storage, dev.caps, true),
                    .tensor_pack => tc.packActivations(storage, dev.caps),
                    .tensor_q4 => tc.dense(storage, dev.caps, .q4_striped, tensor_q4_shape),
                    .tensor_q5 => tc.dense(storage, dev.caps, .q5_k, tensor_q5_shape),
                    .tensor_gdn => mixers.gdnColumnsStaged(storage, dev.caps),
                    .tensor_pack_q8 => tc.packActivationsQ8(storage, dev.caps),
                    .tensor_q8 => tc.denseQ8(storage, dev.caps, tensor_q8_panels),
                    .tensor_plan_clear => tc.planClear(storage, dev.caps),
                    .tensor_plan_count => tc.planCount(storage, dev.caps, tensor_plan),
                    .tensor_plan_layout => tc.planLayout(storage, dev.caps, tensor_plan),
                    .tensor_plan_slots => tc.planSlots(storage, dev.caps, tensor_plan),
                    .tensor_merge => ops.mergeExpertsSplit(storage, dev.caps),
                    .tensor_iq1s_gate => tc.expertGate(storage, dev.caps, .iq1_s, tensor_plan),
                    .tensor_iq1s_down => tc.expertDown(storage, dev.caps, .iq1_s, tensor_plan),
                    .tensor_iq1m_gate => tc.expertGate(storage, dev.caps, .iq1_m, tensor_plan),
                    .tensor_iq1m_down => tc.expertDown(storage, dev.caps, .iq1_m, tensor_plan),
                    .tensor_iq2xxs_gate => tc.expertGate(storage, dev.caps, .iq2_xxs, tensor_plan),
                    .tensor_iq2xxs_down => tc.expertDown(storage, dev.caps, .iq2_xxs, tensor_plan),
                    .tensor_iq2xs_gate => tc.expertGate(storage, dev.caps, .iq2_xs, tensor_plan),
                    .tensor_iq2xs_down => tc.expertDown(storage, dev.caps, .iq2_xs, tensor_plan),
                    .bulk_gdn_prepare => mixers.gdnPreparePacked(storage, dev.caps),
                    .bulk_gdn_columns => mixers.gdnColumnsPacked(storage, dev.caps),
                    .bulk_gdn_normalize => mixers.gdnNormalizePacked(storage, dev.caps),
                    .q5_four => iq.matrixQ5Tile(storage, dev.caps, dense_expert_tile),
                    .route_union_four => ops.routeUnionGroups(storage, dev.caps, dense_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .cache_route_four => if (aged_cache) ops.cacheRouteAged(storage, dev.caps, dense_expert_tile) else ops.cacheRouteWarp(storage, dev.caps, dense_expert_tile, true),
                    .route_union_sixteen => ops.routeUnionGroups(storage, dev.caps, adaptive_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .route_union_eight => ops.routeUnionGroups(storage, dev.caps, large_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .route_union_resident => ops.routeUnionGroups(storage, dev.caps, resident_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .clear_union_grid => ops.clearUnionGrid(storage, dev.caps),
                    .route_union_compact => ops.routeUnionCompact(storage, dev.caps, long_resident_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .route_tensor_compact => ops.routeUnionCompact(storage, dev.caps, long_resident_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_union_resident_long => ops.routeUnionGroups(storage, dev.caps, long_resident_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .route_union_resident_extended => ops.routeUnionGroups(storage, dev.caps, extended_resident_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .route_union_compact_extended => ops.routeUnionCompact(storage, dev.caps, extended_resident_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .route_tensor_compact_extended => ops.routeUnionCompact(storage, dev.caps, extended_resident_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_union_resident_wide => ops.routeUnionGroups(storage, dev.caps, wide_resident_expert_tile, iq.union_targets, iq.union_record_bytes),
                    .route_tensor_four => ops.routeUnionGroups(storage, dev.caps, dense_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_tensor_sixteen => ops.routeUnionGroups(storage, dev.caps, adaptive_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_tensor_eight => ops.routeUnionGroups(storage, dev.caps, large_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_tensor_resident => ops.routeUnionGroups(storage, dev.caps, resident_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_tensor_resident_long => ops.routeUnionGroups(storage, dev.caps, long_resident_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_tensor_resident_extended => ops.routeUnionGroups(storage, dev.caps, extended_resident_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .route_tensor_resident_wide => ops.routeUnionGroups(storage, dev.caps, wide_resident_expert_tile, iq_mma.panel_targets, iq_mma.panel_record_bytes),
                    .cache_route_sixteen => if (aged_cache) ops.cacheRouteAged(storage, dev.caps, adaptive_expert_tile) else ops.cacheRouteSixteen(storage, dev.caps),
                    .cache_route_eight => if (aged_cache) ops.cacheRouteAged(storage, dev.caps, large_expert_tile) else ops.cacheRouteEight(storage, dev.caps),
                    .merge_experts_panel => ops.mergeExpertsContiguous(storage, dev.caps),
                    .iq1s_gate_union => iq.matrixExpertUnion(storage, dev.caps, .iq1_s, false),
                    .iq1m_gate_union => iq.matrixExpertUnion(storage, dev.caps, .iq1_m, false),
                    .iq1s_down_union => iq.matrixExpertUnion(storage, dev.caps, .iq1_s, true),
                    .iq1m_down_union => iq.matrixExpertUnion(storage, dev.caps, .iq1_m, true),
                    .f32_pair => ops.matrixFloatTile(storage, dev.caps, false, 2),
                    .bf16_pair => ops.matrixFloatTile(storage, dev.caps, true, 2),
                    .f32_triple => ops.matrixFloatTile(storage, dev.caps, false, 3),
                    .bf16_triple => ops.matrixFloatTile(storage, dev.caps, true, 3),
                    .iq1s_gate_persistent => if (compact_grid) iq.matrixExpertUnionCompact(storage, dev.caps, .iq1_s, false) else iq.matrixExpertUnionPersistent(storage, dev.caps, .iq1_s, false),
                    .iq1s_down_persistent => if (compact_grid) iq.matrixExpertUnionCompact(storage, dev.caps, .iq1_s, true) else iq.matrixExpertUnionPersistent(storage, dev.caps, .iq1_s, true),
                    .iq1m_gate_persistent => if (compact_grid) iq.matrixExpertUnionCompact(storage, dev.caps, .iq1_m, false) else iq.matrixExpertUnionPersistent(storage, dev.caps, .iq1_m, false),
                    .iq1m_down_persistent => if (compact_grid) iq.matrixExpertUnionCompact(storage, dev.caps, .iq1_m, true) else iq.matrixExpertUnionPersistent(storage, dev.caps, .iq1_m, true),
                    .iq2xxs_gate_persistent => if (compact_grid) iq.matrixExpertUnionCompact(storage, dev.caps, .iq2_xxs, false) else iq.matrixExpertUnionPersistent(storage, dev.caps, .iq2_xxs, false),
                    .iq2xxs_down_persistent => if (compact_grid) iq.matrixExpertUnionCompact(storage, dev.caps, .iq2_xxs, true) else iq.matrixExpertUnionPersistent(storage, dev.caps, .iq2_xxs, true),
                    .iq2xs_gate_persistent => iq.matrixExpertUnionCompact(storage, dev.caps, .iq2_xs, false),
                    .iq2xs_down_persistent => iq.matrixExpertUnionCompact(storage, dev.caps, .iq2_xs, true),
                };
                var compiler = gpu.Work.init(&work.compile_memory);
                const binary = try gpu.compileFor(&.{.sm_120}, &kernel, dev.caps, &compiler, &work.code);
                work.init_stage = .load_program;
                self.programs[i] = try dev.load(&binary);
            }
            work.init_kernel = null;
            work.init_stage = .scratch;

            const pools = context / qsa.pool_width;
            const index_tiles = (pools + qsa.sort_page - 1) / qsa.sort_page * qsa.selected_pools * 8;
            const expert_rows: u64 = if (enable_pair) rows else 1;
            const route_rows: u64 = @max(expert_tile, expert_rows);
            const quant_width = @max(q.wide, route_rows * q.hidden);
            const sizes = [_]u64{ stage_size, q.wide * 4, 64 * 4, q.hidden * 4, aligned(route_rows * (q.experts + 1) * 4), aligned(route_rows * expert_batch * 4), route_rows * q.active_experts * 4, 16, q.vocabulary * 4,
                q.wide * 4, q.wide * 4, q.wide * 4, (q.rank + q.streams) * 4, q.hidden * 4, q.hidden * 4,
                (q.gdn_qkv + q.gdn_inner) * 4, q.gdn_value_heads * 8, kv_width * 4, kv_width * 4, q.attention_heads * q.head_size * 4 * (if (long_context and batched_attention and enable_pair) rows else 1),
                q.attention_heads * (if (long_context) qsa.selected_capacity else context) * 4 * (if (long_context and batched_attention and enable_pair) rows else 1), q.gdn_inner * 4, route_rows * expert_batch * 2 * q.expert_width * 4, route_rows * expert_batch * q.hidden * 4,
                quant_width, quant_width / 32 * 4, quant_width / 256 * 32, route_rows * expert_batch * q.expert_width, route_rows * expert_batch * q.expert_width / 256 * 4, route_rows * expert_batch * q.expert_width / 256 * 32,
                q.wide * 4, q.hidden * 4, q.wide * 4, q.wide * 4, q.wide * 4, ops.ple_history * q.wide * 4,
                q.vocabulary * 4, ((q.vocabulary + mixers.argmax_tile - 1) / mixers.argmax_tile) * 8, if (full_resident and !adaptive) 16 << 20 else 16, route_rows * q.active_experts * 4, (route_rows * q.active_experts + 1) * 4, if (enable_draft) q.wide * 4 else 16, if (enable_pair) q.wide * 8 else 16,
                if (enable_pair) q.wide * 4 else 16, if (enable_pair) 64 * 4 else 16, if (enable_pair) q.hidden * 4 else 16,
                if (enable_pair) q.wide * 4 else 16, if (enable_pair) (rows - 1) * q.wide * 4 else 16, if (enable_draft) rows * q.vocabulary * 4 else 16,
                if (enable_pair) rows * q.wide else 16, if (enable_pair) rows * q.wide / 256 * 4 else 16, if (enable_pair) rows * q.wide / 256 * 32 else 16,
                if (enable_pair) rows * q.hidden * 4 else 16, if (enable_pair) rows * (q.rank + q.streams) * 4 else 16,
                if (enable_pair) rows * (q.gdn_qkv + q.gdn_inner) * 4 else 16, if (enable_pair) rows * q.gdn_value_heads * 8 else 16,
                if (enable_pair) rows * q.gdn_inner * 4 else 16, if (enable_pair) rows * q.hidden * 4 else 16,
                if (enable_pair) rows * q.wide * 4 else 16, if (enable_pair) rows * q.wide * 4 else 16, if (enable_pair) rows * q.wide / 32 * 4 else 16,
                if (enable_draft) (if (bulk_prefill) @as(u64, bulk_rows) else rows) * q.hidden * 4 else 16,
                if (enable_draft) (if (bulk_prefill) @as(u64, bulk_rows) else rows) * 64 * 4 else 16,
                if (enable_chain) q.wide * 4 else 16, if (enable_chain) 64 * 4 else 16, if (enable_chain) q.hidden * 4 else 16, if (enable_chain) q.wide * 4 else 16,
                if (enable_pair) route_rows * q.active_experts * iq.union_record_bytes else 16,
                if (expert_mma and bulk_experts) route_rows * q.active_experts * iq_mma.panel_record_bytes else 16,
                if (cpu_runner != null) expert_rows * (q.hidden * 4 + q.active_experts * 4 + cpu.cpu_experts * q.hidden * 4) else 16,
                64,
                q.indexer_heads * q.indexer_width * 4, q.indexer_heads * q.indexer_width * 4,
                pools * 4, index_tiles, index_tiles, qsa.selected_pools * 4, pools * 256,
                2 * kv_width * 4, 2 * kv_width * qsa.selected_capacity * 4, q.attention_heads * qsa.value_chunks * q.head_size * 4 };
            for (&self.scratch, sizes, 0..) |*buffer, size, i| {
                const slot: Scratch = @enumFromInt(i);
                if (slot == .residual or slot == .pair_residual or slot == .third_residual) continue;
                if (!long_context and i >= @intFromEnum(Scratch.index_raw_query)) continue;
                if (slot == .cpu_stage and cpu_runner == null) continue;
                if (slot == .expert_grids and !compact_grid) continue;
                const on_host = switch (slot) {
                    .upload, .input, .rope, .ple_input, .winner, .logits_host, .pair_input, .pair_rope, .pair_ple_input, .draft_input_host, .draft_rope_host, .third_input, .third_rope, .third_ple_input, .cpu_stage => true,
                    .route, .route_weights, .route_slots => !full_resident,
                    else => false,
                };
                buffer.* = try dev.alloc(aligned(size), if (on_host) .host else .device);
            }
            const residual_rows = expert_rows + if (bulk_prefill) @as(u64, bulk_rows) else 0;
            self.residual_arena = try dev.alloc(residual_rows * q.wide * 4, .device);
            const residual_slots = [_]Scratch{ .residual, .pair_residual, .third_residual };
            for (residual_slots[0..@intCast(expert_rows)], 0..) |slot, row| {
                self.scratch[@intFromEnum(slot)] = view(self.residual_arena, row * q.wide * 4, q.wide * 4);
            }
            if (bulk_prefill) self.bulk_stage = try dev.alloc(@as(u64, bulk_rows) * bulk_stage_stride, .host);
            if (bulk_projections) {
                const sizes_per_token = [_]u64{
                    q.hidden * 4, (q.rank + q.streams) * 4, (q.gdn_qkv + q.gdn_inner) * 4,
                    q.gdn_value_heads * 8, q.gdn_inner * 4, q.hidden * 4,
                    q.wide, q.wide / 256 * 4, q.wide / 256 * 32, if (bulk_mma) q.wide else 0,
                    if (bulk_hc) q.wide * 8 else 0, if (bulk_hc) q.wide / 32 * 4 else 0,
                    if (stage_experts) (q.experts + 1) * 4 else 0,
                    if (stage_experts) q.active_experts * 4 else 0,
                    if (stage_experts) expert_batch * 4 else 0,
                    0,
                };
                for (&self.bulk_scratch, sizes_per_token) |*buffer, bytes| {
                    if (bytes != 0) buffer.* = try dev.alloc(@as(u64, bulk_rows) * bytes, .device);
                }
                if (prompt_panels) self.bulk_scratch[@intFromEnum(BulkScratch.panel_scores)] =
                    try dev.alloc(attention_slice * q.attention_heads * qsa.panel_stride * 4, .device);
            }
            if (self.mirror_kv) {
                work.init_stage = .kv_prefix_arena;
                const mirror_rows: u64 = @min(kv_hot, qsa.selected_capacity);
                self.prefix_stride = mirror_rows * (2 * kv_width * @sizeOf(f32));
                var attention_layers: u64 = @intFromBool(enable_draft);
                for (plan.layers[0..q.trunk_layers]) |layer| {
                    if (!layer.recurrent) attention_layers += 1;
                }
                self.prefix_arena = try self.dev.alloc(self.prefix_stride * attention_layers, .device);
                if (self.prefix_arena.cpu.len != 0) return error.Unsupported;
            }
            work.init_stage = .codebooks;
            for ([_]quant.IqCodebook{ .iq1, .iq2_xxs, .iq2_xs }, 0..) |book, i| {
                const values = work.codebook[0..book.entries()];
                try quant.packIqCodebook(book, values);
                self.grids[i] = try dev.alloc(std.mem.sliceAsBytes(values).len, .device);
                try self.uploadBytes(self.grids[i], std.mem.sliceAsBytes(values));
            }
            if (prompt_tensor) {
                self.tensor_routes = try dev.alloc(aligned(tensor_plan.bytes()), .device);
                for (tensor_formats, &self.tensor_tables) |format, *buffer| {
                    const bytes = std.mem.sliceAsBytes(&work.codebook)[0..format.tableBytes()];
                    tc.table(format, @alignCast(std.mem.bytesAsSlice(u16, bytes)));
                    buffer.* = try dev.alloc(bytes.len, .device);
                    try self.uploadBytes(buffer.*, bytes);
                }
            }
            var remaining = cache_budget;
            var reserved_bytes: u64 = 0;
            if (adaptive) for (plan.layers[0..q.trunk_layers]) |*layer| {
                reserved_bytes += self.expertStride(layer) * q.active_experts;
            };
            if (reserved_bytes > remaining) return error.CacheCapacity;
            var remaining_stride = reserved_bytes / q.active_experts;
            const reserved_rows = if (reserved_bytes * expert_rows <= remaining) expert_rows else 1;
            reserved_bytes *= reserved_rows;
            var layer_budgets: [q.trunk_layers]u64 = @splat(0);
            if (cache_placement == .recurrent) {
                // Spend the full-resident portion on recurrent layers first,
                // where known-token FFNs reuse larger expert panels.
                const floor_slots: u64 = reserved_rows * q.active_experts;
                var extra = remaining - reserved_bytes;
                var flexible_stride = remaining_stride;
                for ([_]bool{ true, false }) |prefer_recurrent| {
                    for (plan.layers[0..q.trunk_layers], 0..) |*layer, i| {
                        if (layer.recurrent != prefer_recurrent) continue;
                        const stride = self.expertStride(layer);
                        const cost = stride * (q.experts - floor_slots);
                        if (cost > extra) continue;
                        layer_budgets[i] = stride * q.experts;
                        extra -= cost;
                        flexible_stride -= stride;
                    }
                }
                for (plan.layers[0..q.trunk_layers], 0..) |*layer, i| {
                    if (layer_budgets[i] != 0) continue;
                    const stride = self.expertStride(layer);
                    const additional: u64 = @min(q.experts - floor_slots, extra / flexible_stride);
                    layer_budgets[i] = stride * (floor_slots + additional);
                    extra -= stride * additional;
                    flexible_stride -= stride;
                }
            }
            var distribute = false;
            for (plan.layers[0..q.trunk_layers], 0..) |layer, i| {
                work.init_layer = i;
                work.init_stage = .layer_dense;
                try self.uploadDense(&self.dense[i], &layer.tensors);
                var layer_budget = if (full_resident) remaining else cache_budget / q.trunk_layers;
                if (adaptive) {
                    const stride = self.expertStride(&layer);
                    const layer_minimum = stride * q.active_experts * reserved_rows;
                    reserved_bytes -= layer_minimum;
                    if (cache_placement == .recurrent) {
                        layer_budget = layer_budgets[i];
                    } else if (cache_placement == .balanced) {
                        // Give every remaining layer a comparable number of
                        // resident experts, accounting for its packed stride.
                        const slots: u64 = @min(q.experts, remaining / remaining_stride);
                        layer_budget = stride * slots;
                        remaining_stride -= stride;
                    } else {
                        if (i >= 21 or remaining - reserved_bytes < stride * q.experts) distribute = true;
                        layer_budget = if (distribute)
                            layer_minimum + (remaining - reserved_bytes - layer_minimum) / (q.trunk_layers - i)
                        else remaining - reserved_bytes;
                    }
                }
                work.init_stage = .layer_experts;
                try self.initCache(&self.cache[i], &layer, layer_budget, full_resident or adaptive, adaptive);
                if ((full_resident or adaptive) and self.cache[i].arena.cpu.len == 0) remaining -= self.cache[i].arena.bytes;
                work.init_stage = .layer_state;
                const state = &self.states[i];
                if (layer.recurrent) {
                    state.recurrent = try dev.alloc(recurrent_bytes, .device);
                    state.convolution = try dev.alloc(conv_bytes, .device);
                    if (enable_pair) {
                        self.tentative_states[i].recurrent = try dev.alloc(recurrent_bytes, .device);
                        self.tentative_states[i].convolution = try dev.alloc(conv_bytes, .device);
                    }
                    if (enable_chain) {
                        self.third_states[i].recurrent = try dev.alloc(recurrent_bytes, .device);
                        self.third_states[i].convolution = try dev.alloc(conv_bytes, .device);
                    }
                } else try self.allocateKv(state);
            }
            work.init_layer = null;
            if (stage_experts) {
                self.stage_experts_active = true;
                var bytes: u64 = 0;
                for (self.cache[0..q.trunk_layers]) |*cache| {
                    if (cache.backing.gpu != 0) bytes = @max(bytes, cache.backing.bytes);
                }
                if (bytes != 0) {
                    self.stage_experts = try self.dev.alloc(bytes, .device);
                    self.expert_marks = try self.dev.alloc(q.experts * 4, .device);
                }
            }
            work.init_stage = .head;
            try self.uploadDense(&self.dense[q.trunk_layers], &.{ plan.output, plan.head_norm, plan.head_down, plan.head_up });
            if (enable_draft) {
                work.init_stage = .draft;
                const draft_layer = &plan.layers[q.trunk_layers];
                try self.uploadDense(&self.dense[q.trunk_layers + 1], &draft_layer.tensors);
                try self.initCache(&self.cache[q.trunk_layers], draft_layer, std.math.maxInt(u64), true, false);
                try self.allocateKv(&self.draft_state);
            }
            work.init_stage = .rope;
            if (long_context) try self.uploadIndexRope();
            work.init_stage = .reset;
            try self.reset();
        }

        pub fn deinit(self: *Self) void {
            for ([_]Buffer{ self.look.buffer, self.look.gathered, self.look.back_buffer }) |one| if (one.gpu != 0) self.dev.free(one);
            self.ple_prefetch.stop();
            self.freeKv(self.draft_state);
            for (self.tentative_states) |state| {
                if (state.recurrent.gpu != 0) self.dev.free(state.recurrent);
                if (state.convolution.gpu != 0) self.dev.free(state.convolution);
            }
            for (self.third_states) |state| {
                if (state.recurrent.gpu != 0) self.dev.free(state.recurrent);
                if (state.convolution.gpu != 0) self.dev.free(state.convolution);
            }
            for (&self.programs) |*program| if (program.*) |*p| self.dev.unload(p);
            if (self.tensor_routes.gpu != 0) self.dev.free(self.tensor_routes);
            for (self.tensor_tables) |buffer| if (buffer.gpu != 0) self.dev.free(buffer);
            for (self.scratch, 0..) |b, i| {
                const slot: Scratch = @enumFromInt(i);
                if (slot == .residual or slot == .pair_residual or slot == .third_residual) continue;
                if (b.gpu != 0) self.dev.free(b);
            }
            if (self.bulk_stage.gpu != 0) self.dev.free(self.bulk_stage);
            if (self.stage_experts.gpu != 0) self.dev.free(self.stage_experts);
            if (self.expert_marks.gpu != 0) self.dev.free(self.expert_marks);
            for (self.bulk_scratch) |buffer| if (buffer.gpu != 0) self.dev.free(buffer);
            if (self.residual_arena.gpu != 0) self.dev.free(self.residual_arena);
            if (self.prefix_arena.gpu != 0) self.dev.free(self.prefix_arena);
            for (self.dense) |b| if (b.gpu != 0) self.dev.free(b);
            for (self.grids) |b| if (b.gpu != 0) self.dev.free(b);
            for (self.cache) |cache| {
                if (cache.arena.gpu != 0) self.dev.free(cache.arena);
                if (cache.backing.gpu != 0) self.dev.free(cache.backing);
                if (cache.metadata.gpu != 0) self.dev.free(cache.metadata);
            }
            for (self.states) |state| {
                if (state.convolution.gpu != 0) self.dev.free(state.convolution);
                if (state.recurrent.gpu != 0) self.dev.free(state.recurrent);
                self.freeKv(state);
            }
        }

        fn buf(self: *Self, name: Scratch) Buffer { return self.scratch[@intFromEnum(name)]; }

        fn allocateKv(self: *Self, state: *State) !void {
            const long_context = self.context > q.indexer_top_k;
            const elements = 2 * kv_width * self.kv_hot;
            self.work.init_stage = .kv_hot;
            state.kv = try self.dev.alloc(if (long_context) elements else elements * 4, .device);
            if (!long_context) return;
            self.work.init_stage = .kv_hot_scales;
            state.kv_scales = try self.dev.alloc(elements / 32 * 4, .device);
            if (self.mirror_kv) {
                if (self.prefix_stride == 0 or self.prefix_next + self.prefix_stride > self.prefix_arena.bytes) return error.ContextCapacity;
                state.prefix_kv = view(self.prefix_arena, self.prefix_next, self.prefix_stride);
                self.prefix_next += self.prefix_stride;
            }
            const host_elements = 2 * kv_width * (self.context - self.kv_hot);
            if (host_elements != 0) {
                self.work.init_stage = .kv_host;
                state.host_kv = try self.dev.alloc(host_elements, .host);
                self.work.init_stage = .kv_host_scales;
                state.host_kv_scales = try self.dev.alloc(host_elements / 32 * 4, .host);
            }
            self.work.init_stage = .kv_index;
            state.index_keys = try self.dev.alloc(qsa.raw_pool_slots * qsa.pool_width * q.indexer_width * 4, .device);
            state.index_pools = try self.dev.alloc(self.context / qsa.pool_width * q.indexer_width * 4, .device);
        }

        fn freeKv(self: *Self, state: State) void {
            for ([_]Buffer{ state.kv, state.kv_scales, state.host_kv, state.host_kv_scales, state.index_keys, state.index_pools }) |buffer| {
                if (buffer.gpu != 0) self.dev.free(buffer);
            }
        }

        fn uploadIndexRope(self: *Self) !void {
            const stage = self.buf(.upload);
            const pools = self.context / qsa.pool_width;
            const bytes = pools * 256;
            if (bytes > stage.cpu.len) return error.StagingCapacity;
            const pairs: []f32 = @alignCast(std.mem.bytesAsSlice(f32, stage.cpu[0..bytes]));
            for (0..pools) |pool| self.fillRope(pairs[pool * 64 ..][0..64], pool * qsa.pool_width);
            self.dev.toDevice(stage, 0, bytes);
            try self.queueCopy(view(stage, 0, bytes), self.buf(.index_rope), bytes);
            try self.flush();
        }
        /// After a lost device: the buffer at or closest below GPU address
        /// `va` (its name, and how far past its start), or null.
        pub const Near = struct { name: []const u8, layer: usize = 0, buffer: Buffer };

        pub fn bufferBelow(self: *const Self, va: u64) ?Near {
            var best: ?Near = null;
            const Pick = struct {
                fn see(at: *?Near, address: u64, name: []const u8, layer: usize, buffer: Buffer) void {
                    if (buffer.bytes == 0 or buffer.gpu > address) return;
                    if (at.*) |b| if (b.buffer.gpu > buffer.gpu) return;
                    at.* = .{ .name = name, .layer = layer, .buffer = buffer };
                }
            };
            for (self.scratch, 0..) |b, i| Pick.see(&best, va, @tagName(@as(Scratch, @enumFromInt(i))), 0, b);
            for (self.bulk_scratch, 0..) |b, i| Pick.see(&best, va, @tagName(@as(BulkScratch, @enumFromInt(i))), 1000, b);
            Pick.see(&best, va, "bulk_stage", 0, self.bulk_stage);
            for (self.weights, 0..) |held, i| Pick.see(&best, va, "weight", i, held.buffer);
            for ([_][]const State{ &self.states, &self.tentative_states, &self.third_states }) |states| for (states, 0..) |state, i| {
                inline for (@typeInfo(State).@"struct".field_names) |name| {
                    if (@TypeOf(@field(state, name)) == Buffer) Pick.see(&best, va, name, i, @field(state, name));
                }
            };
            return best;
        }

        /// The kernels of the last run queued or sent, for a report.
        pub fn lastTags(self: *const Self) []const Kernel {
            return self.work.tags[0..self.count];
        }

        fn add(self: *Self, tag: Kernel, groups: [3]u32, buffers: []const Buffer, words: []const u32) !void {
            if (self.count + self.indirect_count >= @min(self.dev.caps.max_run, self.work.dispatches.len)) try self.flush();
            const i = self.count;
            const bindings = self.work.bindings[i][0..buffers.len];
            const params = self.work.words[i][0..words.len];
            @memcpy(bindings, buffers);
            @memcpy(params, words);
            self.work.dispatches[i] = .{ .prog = &self.programs[@intFromEnum(tag)].?, .groups = groups, .buffers = bindings, .params = params };
            self.work.tags[i] = tag;
            if (self.look.on) self.look.places[i] = .{ .column = self.look.column, .op = self.lookOp(tag) };
            self.count += 1;
        }

        fn addIndirect(self: *Self, tag: Kernel, grid: gpu.Stamp, buffers: []const Buffer, words: []const u32) !void {
            if (self.count + self.indirect_count + 2 > @min(self.dev.caps.max_run, self.work.dispatches.len)) try self.flush();
            try self.add(tag, .{1, 1, 1}, buffers, words);
            self.work.dispatches[self.count - 1].indirect = grid;
            self.indirect_count += 1;
        }

        fn flush(self: *Self) !void {
            if (self.count == 0) return;
            const start = if (self.host_clock) |clock| clock() else 0;
            try self.dev.runWait(self.work.dispatches[0..self.count], timeout);
            if (self.host_clock) |clock| self.stats.gpu_submission_ns += clock() - start;
            self.completeSubmission();
        }

        // ── What happens inside, when it is asked for ──

        /// Measure from the next pass on; `layer`: its scores as well.
        pub fn beginLook(self: *Self, layer: ?u32) !void {
            if (self.look.buffer.gpu == 0) self.look.buffer = try self.dev.alloc(Look.buffer_bytes, .host);
            if (self.look.gathered.gpu == 0) self.look.gathered = try self.dev.alloc(Look.backs_bytes, .device);
            if (self.look.back_buffer.gpu == 0) self.look.back_buffer = try self.dev.alloc(Look.backs_bytes, .host);
            if (!self.look.on and !self.dev.profile(true)) return error.Unsupported;
            self.look.on = true;
            self.look.layer = if (layer != null and layer.? < q.trunk_layers) layer else null;
            self.look.ns = @splat(@splat(0));
            self.look.other_ns = 0;
            self.look.watching_ns = 0;
            self.look.rows = 0;
            self.look.routed = @splat(false);
            self.look.scored = false;
            self.look.guessed = 0;
            self.look.backs = @splat(@splat(.{}));
            self.look.op = .other;
        }
        pub fn endLook(self: *Self) void {
            if (self.look.on and !self.profiling) _ = self.dev.profile(false);
            self.look.on = false;
        }
        /// The dispatches from here on belong to this column.
        fn lookAt(self: *Self, column: usize, op: Look.Op) void {
            self.look.column = @intCast(column);
            self.look.op = op;
        }
        /// A mix begins: which one, its weights say.
        fn lookMix(self: *Self, norm: u16) void {
            const look = &self.look;
            if (!look.on) return;
            look.op = .mix_in;
            if (look.column < Look.head and norm == self.plan.layers[look.column].get(.hc_ffn_norm)) look.op = .mix_again;
        }
        /// It is over: what follows in its layer?
        fn lookMixed(self: *Self, norm: u16) void {
            const look = &self.look;
            if (!look.on) return;
            const layer = if (look.column < Look.head) &self.plan.layers[look.column] else return self.lookAt(look.column, .word);
            look.op = if (norm == layer.get(.hc_attn_norm)) .remember else if (norm == layer.get(.hc_ffn_norm)) .pick else .word;
        }
        fn lookOp(self: *Self, tag: Kernel) Look.Op {
            const look = &self.look;
            switch (tag) {
                .gather_cache, .gather_experts, .stage_expert_weights => return .fetch,
                .cache_route, .cache_route_pair, .cache_route_triple, .cache_route_four, .cache_route_eight, .cache_route_sixteen => return .pick,
                // The scores are done; the experts follow.
                .route_experts, .route_experts_marked => {
                    look.op = .experts;
                    return .pick;
                },
                // Their input, prepared while the scores are worked out.
                .plain => if (look.op == .pick) return .experts,
                else => {},
            }
            return look.op;
        }
        /// Copies what a layer left for `count` words.
        fn lookLayer(self: *Self, i: usize, layer: *const q.Layer, count: u32) !void {
            if (!self.look.on) return;
            const op = self.look.op;
            self.look.op = .watching;
            defer self.look.op = op;
            const to = self.look.buffer;
            const base = i * Look.layer_bytes;
            const cache = &self.cache[i];
            const routed = cache.complete and (count == 1 or supportsExpertTile(cache, self.index.tensors[layer.get(.expert_gate)].ggml_type, self.index.tensors[layer.get(.expert_down)].ggml_type, count));
            self.look.routed[i] = routed;
            var at = base;
            if (routed) {
                const partial = cache.backing.gpu != 0;
                try self.queueCopy(self.buf(if (partial) .selected else .route_slots), view(to, at, Look.chosen_bytes), count * q.active_experts * 4);
                at += Look.chosen_bytes;
                try self.queueCopy(self.buf(.route_weights), view(to, at, Look.weight_bytes), aligned(count * expert_batch * 4));
                at += Look.weight_bytes;
                if (partial) try self.queueCopy(self.buf(.misses), view(to, at, Look.miss_bytes), aligned((@as(u64, @intFromBool(self.compact_cache)) + count * q.active_experts) * 4));
                if (self.look.layer) |wanted| if (wanted == i) {
                    const router = joinWeights(self.weights[layer.get(.router)], self.weights[layer.get(.shared_router)]);
                    // Otherwise one row's scores take the place of another's.
                    self.look.scored = count == 1 or (router != null and (router.?.kind == 0 or router.?.kind == 30));
                    if (self.look.scored) try self.queueCopy(self.buf(.route), view(to, q.trunk_layers * Look.layer_bytes, Look.score_bytes), aligned(count * (q.experts + 1) * 4));
                };
            }
            at = base + Look.chosen_bytes + Look.weight_bytes + Look.miss_bytes;
            const offsets: [3]u32 = switch (count) {
                1 => self.residualOffsets(1),
                2 => self.residualOffsets(2),
                else => self.residualOffsets(3),
            };
            try self.add(.residual_strength, .{ Look.cells / 32, count, 1 }, &.{ self.residual_arena, view(to, at, Look.max_rows * Look.cells * 4) }, &offsets);
            self.look.rows = count;
            if (i + 1 == q.trunk_layers) try self.queueCopy(self.look.gathered, self.look.back_buffer, count * Look.max_backs * Look.back_bytes);
        }
        /// The layers before this one that look back.
        fn backsBefore(self: *const Self, layer: usize) usize {
            var n: usize = 0;
            for (self.plan.layers[0..layer]) |*one| n += @intFromBool(!one.recurrent);
            return n;
        }
        /// Keeps what a word looks back at, once its softmax is done.
        fn lookBack(self: *Self, row: usize, scores: Buffer, pools: ?Buffer, stride: u32, rows: u32, visible: usize) !void {
            const look = &self.look;
            if (!look.on or look.in_block or look.column >= q.trunk_layers or row >= Look.max_rows or rows > qsa.selected_capacity) return;
            const n = self.backsBefore(look.column);
            if (n >= Look.max_backs) return;
            const op = look.op;
            look.op = .watching;
            defer look.op = op;
            // (a binding has to be there; without pools it is not read)
            try self.add(.attention_seen, .{ (rows + 31) / 32, 1, 1 }, &.{ scores, pools orelse scores, view(look.gathered, (row * Look.max_backs + n) * Look.back_bytes, Look.back_bytes) },
                &.{ stride, rows, @intFromBool(pools != null) });
            look.backs[n][row] = .{ .visible = @intCast(visible), .rows = rows };
        }
        /// What a word looked back at in this layer; null: not known.
        pub fn lookedBack(self: *Self, layer: usize, row: usize) ?Look.Back {
            if (self.plan.layers[layer].recurrent or row >= Look.max_rows) return null;
            const n = self.backsBefore(layer);
            if (n >= Look.max_backs or self.look.backs[n][row].rows == 0) return null;
            const reach = self.look.backs[n][row];
            const bytes = self.look.back_buffer.cpu[(row * Look.max_backs + n) * Look.back_bytes ..][0..Look.back_bytes];
            const shares: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, bytes));
            const words: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, bytes));
            return .{ .visible = reach.visible, .shares = shares[0..reach.rows], .pools = if (reach.rows < reach.visible) words[qsa.seen_pools_at..][0..qsa.selected_pools] else null };
        }
        /// What was copied, once the pass is over. Before this: `readLook`.
        pub fn lookRow(self: *Self, layer: usize, row: usize) Look.Row {
            const bytes = self.look.buffer.cpu[layer * Look.layer_bytes ..][0..Look.layer_bytes];
            const words: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, bytes));
            const floats: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, bytes));
            var out: Look.Row = undefined;
            out.chosen = words[row * q.active_experts ..][0..q.active_experts].*;
            out.weights = floats[Look.chosen_bytes / 4 + row * expert_batch ..][0..expert_batch].*;
            out.fetched = 0;
            const misses = words[(Look.chosen_bytes + Look.weight_bytes) / 4 ..];
            const cache = &self.cache[layer];
            if (cache.backing.gpu != 0) {
                if (self.compact_cache) {
                    // How many, then which.
                    for (misses[1..][0..@min(misses[0], Look.max_rows * q.active_experts)]) |one| if (one / q.active_experts == row) {
                        out.fetched |= @as(u32, 1) << @intCast(one % q.active_experts);
                    };
                } else for (misses[row * q.active_experts ..][0..q.active_experts], 0..) |one, i| {
                    if (one != 0) out.fetched |= @as(u32, 1) << @intCast(i);
                }
            }
            out.squares = floats[(Look.chosen_bytes + Look.weight_bytes + Look.miss_bytes) / 4 + row * Look.cells ..][0..Look.cells];
            return out;
        }
        pub fn readLook(self: *Self) void {
            if (self.look.rows != 0) self.dev.fromDevice(self.look.buffer, 0, Look.logits_at);
            if (self.look.guessed != 0) self.dev.fromDevice(self.look.buffer, Look.logits_at, self.look.guessed * Look.logit_bytes);
            if (self.look.rows != 0) self.dev.fromDevice(self.look.back_buffer, 0, self.look.rows * Look.max_backs * Look.back_bytes);
        }
        fn lookLogits(self: *Self, logits: Buffer, count: u32) !void {
            if (!self.look.on) return;
            const op = self.look.op;
            self.look.op = .watching;
            defer self.look.op = op;
            for (0..count) |row| try self.queueCopy(view(logits, row * Look.logit_bytes, Look.logit_bytes), view(self.look.buffer, Look.logits_at + row * Look.logit_bytes, Look.logit_bytes), Look.logit_bytes);
            self.look.guessed = count;
        }
        /// The score of every word as the next one after this row.
        pub fn lookNext(self: *Self, row: usize) []const f32 {
            return @alignCast(std.mem.bytesAsSlice(f32, self.look.buffer.cpu[Look.logits_at + row * Look.logit_bytes ..][0..Look.logit_bytes]));
        }
        /// The scores of the layer that was asked for.
        pub fn lookScores(self: *Self, row: usize) []const f32 {
            const all: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.look.buffer.cpu[q.trunk_layers * Look.layer_bytes ..][0..Look.score_bytes]));
            return all[row * (q.experts + 1) ..][0..q.experts];
        }

        fn completeSubmission(self: *Self) void {
            if (self.look.on) {
                const n = self.dev.dispatchNs(&self.work.ends);
                var previous: u64 = 0;
                for (self.work.ends[0..n], self.look.places[0..n]) |end, place| {
                    const ns = end -| previous;
                    switch (place.op) {
                        .other => self.look.other_ns += ns,
                        .watching => self.look.watching_ns += ns,
                        else => self.look.ns[place.column][@intFromEnum(place.op)] += ns,
                    }
                    previous = @max(previous, end);
                }
            }
            if (self.profiling) {
                const n = self.dev.dispatchNs(&self.work.ends);
                var previous: u64 = 0;
                for (self.work.ends[0..n], self.work.tags[0..n]) |end, tag| {
                    const entry = &self.profile[@intFromEnum(tag)];
                    entry.ns += end -| previous;
                    entry.dispatches += 1;
                    previous = end;
                }
            }
            self.count = 0;
            self.indirect_count = 0;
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

        fn queueCopy(self: *Self, input: Buffer, output: Buffer, bytes: u64) !void {
            const words: u32 = @intCast(bytes / 16);
            try self.add(.copy, k.copyGroups(words), &.{ input, output }, &.{ words, 0, 0 });
        }

        fn uploadBytes(self: *Self, dst: Buffer, bytes: []const u8) !void {
            const stage = self.buf(.upload);
            var offset: usize = 0;
            while (offset < bytes.len) {
                const n = @min(stage.cpu.len, bytes.len - offset);
                const rounded: usize = @intCast(aligned(n));
                @memcpy(stage.cpu[0..n], bytes[offset..][0..n]);
                @memset(stage.cpu[n..rounded], 0);
                self.dev.toDevice(stage, 0, rounded);
                try self.queueCopy(stage, view(dst, offset, rounded), rounded);
                try self.flush();
                offset += n;
            }
        }

        fn zero(self: *Self, dst: Buffer) !void {
            const stage = self.buf(.upload);
            var offset: u64 = 0;
            while (offset < dst.bytes) {
                const n = @min(stage.bytes, dst.bytes - offset);
                @memset(stage.cpu[0..@intCast(n)], 0);
                self.dev.toDevice(stage, 0, n);
                try self.queueCopy(stage, view(dst, offset, n), n);
                try self.flush();
                offset += n;
            }
        }

        pub fn reset(self: *Self) !void {
            self.selectRow(0);
            for (self.states) |state| if (state.recurrent.gpu != 0) {
                try self.zero(state.recurrent);
                try self.zero(state.convolution);
            };
            try self.zero(self.buf(.ple_history));
            if (self.draft_enabled) try self.zero(self.buf(.residual));
            self.position = 0;
            self.previous = @splat(self.plan.ple_eos);
        }

        /// What the model carries along and can not be cut back. The attention
        /// caches are not in it: they are kept by place, but for the ring of
        /// the index's newest keys.
        const max_kept = 3 * q.trunk_layers + 3;
        fn kept(self: *Self, out: *[max_kept]Buffer) []const Buffer {
            var n: usize = 0;
            for (self.states) |state| for ([_]Buffer{ state.recurrent, state.convolution, state.index_keys }) |buffer| {
                if (buffer.gpu == 0) continue;
                out[n] = buffer;
                n += 1;
            };
            out[n] = self.buf(.ple_history);
            n += 1;
            if (self.draft_enabled) for ([_]Buffer{ self.buf(.residual), self.draft_state.index_keys }) |buffer| {
                if (buffer.gpu == 0) continue;
                out[n] = buffer;
                n += 1;
            };
            return out[0..n];
        }
        pub const Place = struct { position: usize = 0, previous: [2]u32 = @splat(0) };

        pub fn stateBytes(self: *Self) usize {
            var all: [max_kept]Buffer = undefined;
            var bytes: u64 = 0;
            for (self.kept(&all)) |buffer| bytes += buffer.bytes;
            return @intCast(bytes);
        }
        /// Copies the state to `out`, `stateBytes` long.
        pub fn saveState(self: *Self, out: []u8) !Place {
            try self.moveState(out, true);
            return .{ .position = self.position, .previous = self.previous };
        }
        /// Takes up a state of this same conversation again.
        pub fn restoreState(self: *Self, from: []u8, place: Place) !void {
            try self.moveState(from, false);
            self.position = place.position;
            self.previous = place.previous;
        }
        fn moveState(self: *Self, bytes: []u8, comptime out: bool) !void {
            self.selectRow(0);
            try self.flush();
            const stage = self.buf(.upload);
            var all: [max_kept]Buffer = undefined;
            const buffers = self.kept(&all);
            var at: usize = 0;
            var first: usize = 0;
            while (first < buffers.len) {
                var used: usize = 0;
                var next = first;
                while (next < buffers.len and used + buffers[next].bytes <= stage.cpu.len) : (next += 1) used += @intCast(buffers[next].bytes);
                if (next == first or used > bytes.len - at) return error.StagingCapacity;
                if (!out) {
                    @memcpy(stage.cpu[0..used], bytes[at..][0..used]);
                    self.dev.toDevice(stage, 0, used);
                }
                var offset: u64 = 0;
                for (buffers[first..next]) |buffer| {
                    const part = view(stage, offset, buffer.bytes);
                    if (out) try self.queueCopy(buffer, part, buffer.bytes) else try self.queueCopy(part, buffer, buffer.bytes);
                    offset += buffer.bytes;
                }
                try self.flush();
                if (out) {
                    self.dev.fromDevice(stage, 0, used);
                    @memcpy(bytes[at..][0..used], stage.cpu[0..used]);
                }
                at += used;
                first = next;
            }
        }

        fn matrixRows(tensor: gguf.TensorInfo) u32 { return if (tensor.dimension_count == 1) 1 else @intCast(tensor.dimensions[1]); }

        fn uploadDense(self: *Self, arena: *Buffer, refs: []const u16) !void {
            var bytes: u64 = 0;
            for (refs) |ref| {
                if (ref == missing) continue;
                const tensor = self.index.tensors[ref];
                if (tensor.dimension_count == 3) continue;
                bytes += aligned(gpuRowBytes(tensor) * matrixRows(tensor));
            }
            arena.* = try self.dev.alloc(bytes, .device);
            self.stats.dense_bytes += bytes;
            var offset: u64 = 0;
            for (refs) |ref| {
                if (ref == missing) continue;
                const tensor = self.index.tensors[ref];
                if (tensor.dimension_count == 3) continue;
                const size = gpuRowBytes(tensor) * matrixRows(tensor);
                const weight_buffer = view(arena.*, offset, aligned(size));
                self.weights[ref] = .{ .buffer = weight_buffer, .kind = if (tensor.ggml_type == 1) 0 else tensor.ggml_type,
                    .width = @intCast(tensor.dimensions[0]), .rows = matrixRows(tensor) };
                const raw = self.source.view(tensor.file_offset, @intCast(tensor.byte_size), 1) orelse return error.ReadFailed;
                if (tensor.ggml_type == 1) {
                    const stage = self.buf(.upload);
                    const values: []f32 = @alignCast(std.mem.bytesAsSlice(f32, stage.cpu[0..@intCast(size)]));
                    try quant.dequantizeGgml(values, raw, 1);
                    self.dev.toDevice(stage, 0, size);
                    try self.queueCopy(stage, weight_buffer, aligned(size));
                    try self.flush();
                } else if (tensor.ggml_type == 12 and matrixRows(tensor) % 16 == 0) {
                    const stage = self.buf(.upload);
                        const blocks: usize = @intCast(tensor.dimensions[0] / 256);
                    const row_bytes = blocks * 144;
                    const tile_bytes = row_bytes * 16;
                    var pos: usize = 0;
                    while (pos < raw.len) {
                        const count = @min(raw.len - pos, stage.cpu.len / tile_bytes * tile_bytes);
                        for (0..count / tile_bytes) |tile| {
                            const original = raw[pos + tile * tile_bytes ..][0..tile_bytes];
                            const dst = stage.cpu[tile * tile_bytes ..][0..tile_bytes];
                            for (0..blocks) |block| for (0..16) |row| {
                                var compact: [144]u8 = undefined;
                                quant.packQ4KCompactLanes(&compact, original[row * row_bytes + block * 144 ..][0..144]);
                                for (0..9) |stripe| @memcpy(dst[block * 144 * 16 + stripe * 256 + row * 16 ..][0..16], compact[stripe * 16 ..][0..16]);
                            };
                        }
                        self.dev.toDevice(stage, 0, count);
                        try self.queueCopy(view(stage, 0, count), view(weight_buffer, pos, count), count);
                        try self.flush();
                        pos += count;
                    }
                } else if (tensor.ggml_type == 8 and tensor.dimensions[0] % 1024 == 0) {
                    const stage = self.buf(.upload);
                    var pos: usize = 0;
                    while (pos < raw.len) {
                        const count = @min(raw.len - pos, stage.cpu.len / 1088 * 1088);
                        for (0..count / 1088) |tile| {
                            const original = raw[pos + tile * 1088 ..][0..1088];
                            const tiled_bytes = stage.cpu[tile * 1088 ..][0..1088];
                            for (0..32) |lane| {
                                @memcpy(tiled_bytes[lane * 2 ..][0..2], original[lane * 34 ..][0..2]);
                                for (0..8) |word| @memcpy(tiled_bytes[64 + word * 128 + lane * 4 ..][0..4], original[lane * 34 + 2 + word * 4 ..][0..4]);
                            }
                        }
                        self.dev.toDevice(stage, 0, count);
                        try self.queueCopy(view(stage, 0, count), view(weight_buffer, pos, count), count);
                        try self.flush();
                        pos += count;
                    }
                } else {
                    if (size != tensor.byte_size) return error.UnsupportedDenseFormat;
                    try self.uploadBytes(weight_buffer, raw);
                }
                offset += aligned(size);
            }
        }

        fn expertStride(self: *Self, layer: *const q.Layer) u64 {
            var stride: u64 = 0;
            for ([_]u16{ layer.get(.expert_gate), layer.get(.expert_up), layer.get(.expert_down) }) |ref| {
                const tensor = self.index.tensors[ref];
                stride += aligned(gpuRowBytes(tensor) * matrixRows(tensor));
            }
            return stride;
        }

        fn initCache(self: *Self, cache: *LayerCache, layer: *const q.Layer, budget: u64, complete: bool, adaptive: bool) !void {
            const refs = [_]u16{ layer.get(.expert_gate), layer.get(.expert_up), layer.get(.expert_down) };
            for (refs, 0..) |ref, i| {
                const tensor = self.index.tensors[ref];
                cache.offsets[i] = cache.stride;
                cache.sizes[i] = gpuRowBytes(tensor) * matrixRows(tensor);
                cache.stride += aligned(cache.sizes[i]);
            }
            cache.complete = complete;
            cache.capacity = if (complete and !adaptive) q.experts else @intCast(@min(q.experts, budget / cache.stride));
            if (cache.capacity < q.active_experts) return error.CacheCapacity;
            const in_host = complete and cache.capacity * cache.stride > budget;
            cache.arena = try self.dev.alloc(cache.capacity * cache.stride, if (in_host) .host else .device);
            self.stats.cache_bytes += cache.arena.bytes;
            if (complete) {
                if (adaptive and cache.capacity < q.experts) {
                    cache.backing = try self.dev.alloc(q.experts * cache.stride, .host);
                    cache.metadata = try self.dev.alloc(2 * q.experts * 4 + 16 + (if (self.aged_cache) @as(u64,q.experts * 4) else 0), .device);
                    const scratch_stage = self.buf(.upload);
                    @memset(scratch_stage.cpu[0..2 * q.experts * 4], 0xff);
                    @memset(scratch_stage.cpu[2 * q.experts * 4 .. cache.metadata.bytes], 0);
                    self.dev.toDevice(scratch_stage, 0, cache.metadata.bytes);
                    try self.queueCopy(view(scratch_stage, 0, cache.metadata.bytes), cache.metadata, cache.metadata.bytes);
                    try self.flush();
                    try self.packExperts(cache, refs, 0, q.experts, cache.backing.cpu);
                    self.dev.toDevice(cache.backing, 0, cache.backing.bytes);
                    return;
                }
                if (in_host) {
                    try self.packExperts(cache, refs, 0, q.experts, cache.arena.cpu);
                    self.dev.toDevice(cache.arena, 0, cache.arena.bytes);
                } else {
                    const stage = self.buf(.upload);
                    const tiles = stage.bytes / cache.stride;
                    if (tiles == 0) return error.StagingCapacity;
                    var expert: usize = 0;
                    while (expert < q.experts) {
                        const count = @min(tiles, q.experts - expert);
                        const bytes = count * cache.stride;
                        try self.packExperts(cache, refs, expert, count, stage.cpu[0..bytes]);
                        self.dev.toDevice(stage, 0, bytes);
                        try self.queueCopy(view(stage, 0, bytes), view(cache.arena, expert * cache.stride, bytes), bytes);
                        try self.flush();
                        expert += count;
                    }
                }
            }
        }

        fn packExperts(self: *Self, cache: *const LayerCache, refs: [3]u16, first: usize, count: usize, output: []u8) !void {
            // Read each GGUF plane in contiguous chunks, then interleave
            // its experts into the destination slots used by the GPU.
            for (refs, 0..) |ref, plane| {
                const tensor = self.index.tensors[ref];
                const raw_size: usize = @intCast(tensor.byte_size / q.experts);
                const plane_offset = tensor.file_offset + first * raw_size;
                const base: usize = @intCast(cache.offsets[plane]);
                if (count == 1) {
                    if (!self.source.read(plane_offset, output[base..][0..raw_size])) return error.ReadFailed;
                    continue;
                }
                const experts_per_read = self.work.expert_read.len / raw_size;
                if (experts_per_read == 0) return error.StagingCapacity;
                var pos: usize = 0;
                while (pos < count) {
                    const chunk = @min(experts_per_read, count - pos);
                    const source = self.work.expert_read[0 .. chunk * raw_size];
                    if (!self.source.read(plane_offset + pos * raw_size, source)) return error.ReadFailed;
                    for (0..chunk) |expert| {
                        const destination: usize = @intCast((pos + expert) * cache.stride + base);
                        @memcpy(output[destination..][0..raw_size], source[expert * raw_size..][0..raw_size]);
                    }
                    pos += chunk;
                }
            }
        }

        fn cacheExperts(self: *Self, layer_index: usize, selected: [q.active_experts]usize) ![q.active_experts]ExpertWeights {
            const cache = &self.cache[layer_index];
            const layer = &self.plan.layers[layer_index];
            const refs = [_]u16{ layer.get(.expert_gate), layer.get(.expert_up), layer.get(.expert_down) };
            const stage = self.buf(.upload);
            var used: u64 = 0;
            var result: [q.active_experts]ExpertWeights = undefined;
            self.age += 1;
            // Protect every hit in the current top-k before choosing victims.
            for (selected) |expert| if (cache.lookup[expert] != missing) { cache.slots[cache.lookup[expert]].age = self.age; };
            for (selected, &result) |expert, *weight| {
                var slot = cache.lookup[expert];
                if (slot == missing) {
                    var victim: usize = 0;
                    for (cache.slots[0..cache.capacity], 0..) |candidate, i| {
                        if (candidate.expert == missing) { victim = i; break; }
                        if (candidate.age < cache.slots[victim].age) victim = i;
                    }
                    if (cache.slots[victim].age == self.age) return error.CacheCapacity;
                    if (cache.slots[victim].expert != missing) cache.lookup[cache.slots[victim].expert] = missing;
                    slot = @intCast(victim);
                    cache.lookup[expert] = slot;
                    cache.slots[slot] = .{ .expert = @intCast(expert), .age = self.age };
                    if (used + cache.stride > stage.bytes) return error.StagingCapacity;
                    try self.packExperts(cache, refs, expert, 1, stage.cpu[@intCast(used)..][0..@intCast(cache.stride)]);
                    try self.queueCopy(view(stage, used, cache.stride), view(cache.arena, slot * cache.stride, cache.stride), cache.stride);
                    used += cache.stride;
                    self.stats.misses += 1;
                    self.stats.uploaded_bytes += cache.stride;
                } else self.stats.hits += 1;
                const gate = self.index.tensors[refs[0]];
                const up = self.index.tensors[refs[1]];
                const down = self.index.tensors[refs[2]];
                if (gate.ggml_type != up.ggml_type or cache.offsets[1] != cache.sizes[0]) return error.UnsupportedExpertPair;
                const base = slot * cache.stride;
                weight.* = .{
                    .gate_up = .{ .buffer = view(cache.arena, base, cache.sizes[0] + cache.sizes[1]), .kind = gate.ggml_type, .width = q.hidden, .rows = 2 * q.expert_width },
                    .down = .{ .buffer = view(cache.arena, base + cache.offsets[2], cache.sizes[2]), .kind = down.ggml_type, .width = q.expert_width, .rows = q.hidden },
                };
            }
            if (used != 0) self.dev.toDevice(stage, 0, used);
            const slot_buffer = self.buf(.route_slots);
            const slot_ids: []u32 = @alignCast(std.mem.bytesAsSlice(u32, slot_buffer.cpu[0..q.active_experts * 4]));
            for (selected, slot_ids) |expert, *slot| slot.* = cache.lookup[expert];
            self.dev.toDevice(slot_buffer, 0, q.active_experts * 4);
            return result;
        }

        fn batchExperts(self: *Self, cache: *const LayerCache, slots: Buffer, weight: Weight, comptime down: bool, output: Buffer, tokens: u32, active_count: u32) !bool {
            const format = lowFormat(weight.kind) orelse return false;
            const tag: Kernel = switch (format) {
                .q4_k => if (down) .q4_down else .q4_gate,
                .q5_k => if (down) .q5_down else .q5_gate,
                .iq1_s => if (down) .iq1s_down else .iq1s_gate,
                .iq1_m => if (down) .iq1m_down else .iq1m_gate,
                .iq2_xxs => if (down) .iq2xxs_down else .iq2xxs_gate,
                .iq2_xs => if (down) .iq2xs_down else .iq2xs_gate,
            };
            const grid = self.grids[switch (format) { .iq2_xxs => 1, .iq2_xs => 2, else => 0 }];
            var groups = iq.groups(weight.rows);
            const shared_tail = tokens > 1 and self.cpu_runner == null;
            const routed_count = tokens * active_count;
            var aq = self.buf(if (down) .expert_aq else .aq);
            var ad = self.buf(if (down) .expert_ad else .ad);
            var sums = self.buf(if (down) .expert_sums else .sums);
            var routed_output = output;
            if (shared_tail) {
                routed_output = view(output, 0, routed_count * weight.rows * 4);
                if (down) {
                    const src_bytes = routed_count * weight.width;
                    aq = view(aq, 0, src_bytes);
                    ad = view(ad, 0, src_bytes / 256 * 4);
                    sums = view(sums, 0, src_bytes / 256 * 32);
                }
            }
            if (tokens > 1 and active_count == q.active_experts) {
                if (expertUnionTag(format, down)) |union_tag| {
                    groups[1] = q.active_experts * tokens;
                    const use_mma = self.expert_mma_active and weight.rows % 16 == 0 and ((format == .iq2_xxs and (tokens > 3 or self.expert_mma_decode)) or (format == .iq1_s and tokens > 3));
                    const panel = use_mma and tokens > 3;
                    const projection = if (panel and format == .iq1_s)
                        (if (down) Kernel.iq1s_down_mma_panel else Kernel.iq1s_gate_mma_panel)
                    else if (panel)
                        (if (down) Kernel.iq2xxs_down_mma_panel else Kernel.iq2xxs_gate_mma_panel)
                    else if (use_mma)
                        (if (down) Kernel.iq2xxs_down_mma else Kernel.iq2xxs_gate_mma)
                    else union_tag;
                    const route_map = self.buf(if (panel) .tensor_union_map else .union_map);
                    const bindings = [_]Buffer{cache.arena, aq, ad, sums, grid, routed_output, route_map};
                    const params = [_]u32{weight.rows, weight.width / 256, @intCast(cache.stride), @intCast(if (down) cache.offsets[2] else 0)};
                    if (self.useCompactExpertGrid(tokens)) {
                        if (use_mma) {
                            try self.addIndirect(projection, .{ .buf = self.expertGrid(panel), .off = if (down) 16 else 0 },
                                &bindings, &params);
                        } else {
                            groups[1] = iq.compact_union_groups;
                            try self.add(persistentExpertKernel(format, down), groups,
                                &(bindings ++ [_]Buffer{self.expertGrid(false)}), &params);
                        }
                        return true;
                    }
                    if (self.persistent_union_active and tokens > 3 and !use_mma and format != .iq2_xs and
                        self.programs[@intFromEnum(Kernel.route_union_compact)] == null) {
                        const records = groups[1];
                        groups[1] = iq.persistent_union_groups;
                        try self.add(persistentExpertKernel(format, down), groups, &bindings, &(params ++ [_]u32{records}));
                        return true;
                    }
                    try self.add(projection, groups, &bindings, &params);
                    return true;
                }
            }
            groups[1] = active_count;
            groups[2] = tokens;
            const gather = cache.complete and cache.arena.cpu.len != 0;
            const flags: u32 = @as(u32, @intFromBool(gather)) | (@as(u32, @intFromBool(shared_tail)) << 1);
            try self.add(tag, groups, &.{ if (gather) self.buf(.gathered) else cache.arena, aq, ad, sums, grid, routed_output, slots },
                &.{ weight.rows, weight.width / 256, @intCast(cache.stride), @intCast(if (down) cache.offsets[2] else 0), flags, q.active_experts });
            return true;
        }

        fn expertUnionTag(format: iq.Format, down: bool) ?Kernel {
            return switch (format) {
                .iq1_s => if (down) .iq1s_down_union else .iq1s_gate_union,
                .iq1_m => if (down) .iq1m_down_union else .iq1m_gate_union,
                .iq2_xs => if (down) .iq2xs_down_union else .iq2xs_gate_union,
                .iq2_xxs => if (down) .iq2xxs_down_union else .iq2xxs_gate_union,
                else => null,
            };
        }

        fn persistentExpertKernel(format: iq.Format, down: bool) Kernel {
            return switch (format) {
                .iq1_s => if (down) .iq1s_down_persistent else .iq1s_gate_persistent,
                .iq1_m => if (down) .iq1m_down_persistent else .iq1m_gate_persistent,
                .iq2_xxs => if (down) .iq2xxs_down_persistent else .iq2xxs_gate_persistent,
                .iq2_xs => if (down) .iq2xs_down_persistent else .iq2xs_gate_persistent,
                else => unreachable,
            };
        }

        fn prepareActivations(self: *Self, input: Buffer, width: u32, kind: u32) !void {
            if (kind == 8) {
                try self.add(.q80_quant, k.q80Groups(width, 1), &.{ input, self.buf(.aq), self.buf(.ad) }, &.{ width, width / 32, 0 });
            } else {
                try self.add(.plain, k.quantGroups(self.dev.caps, .plain, width, 1), &.{ input, input, input, self.buf(.aq), self.buf(.ad), self.buf(.sums) }, &k.quantParams(width, self.plan.epsilon, 0, 0, 0));
            }
        }

        fn quantProject(self: *Self, weight: Weight, aq: Buffer, ad: Buffer, sums: Buffer, output: Buffer) !void {
            if (weight.kind == 8 and weight.width % 1024 == 0) {
                try self.add(.q80_tiled, .{weight.rows, 1, 1}, &.{ weight.buffer, aq, ad, output }, &.{weight.width / 1024});
            } else if (weight.kind == 12 or weight.kind == 8) {
                const format: k.Format = if (weight.kind == 12) .q4_k else .q8_0;
                const blocks = weight.width / @as(u32, if (weight.kind == 12) 256 else 32);
                const params = k.MatrixParams{ .row_bytes = blocks * @as(u32, if (weight.kind == 12) 144 else 34), .blocks = blocks, .rows = weight.rows, .out_stride = weight.rows * 4 };
                const tiled = weight.kind == 12 and weight.rows % 16 == 0;
                const tag: Kernel = if (weight.kind == 8) .q80 else if (tiled) .q4 else .q4_raw;
                try self.add(tag, k.matrixGroupsWith(if (tiled) q4_layout else .{ .lanes = 4, .threads = 128 }, weight.rows), &.{ weight.buffer, aq, ad, sums, output }, &params.words(format));
            } else {
                const tag: Kernel = switch (weight.kind) { 13 => .q5, 16 => .iq2xxs, 17 => .iq2xs, 19 => .iq1s, 29 => .iq1m, else => return error.UnsupportedFormat };
                const grid = switch (tag) { .iq2xxs => self.grids[1], .iq2xs => self.grids[2], else => self.grids[0] };
                try self.add(tag, iq.groups(weight.rows), &.{ weight.buffer, aq, ad, sums, grid, output }, &.{ weight.rows, weight.width / 256 });
            }
        }

        fn projectWeight(self: *Self, weight: Weight, input: Buffer, output: Buffer) !void {
            if (weight.kind == 0 or weight.kind == 30) {
                try self.add(if (weight.kind == 0) .f32 else .bf16, ops.floatMatrixGroups(weight.rows), &.{ weight.buffer, input, output }, &.{ weight.rows, weight.width });
            } else {
                try self.prepareActivations(input, weight.width, weight.kind);
                try self.quantProject(weight, self.buf(.aq), self.buf(.ad), self.buf(.sums), output);
            }
        }

        fn project(self: *Self, ref: u16, input: Scratch, output: Scratch) !void { try self.projectWeight(self.weights[ref], self.buf(input), self.buf(output)); }
        fn w(self: *Self, ref: u16) Buffer { return self.weights[ref].buffer; }

        fn fusedHcMix(self: *Self, weight: Weight, normalized: Buffer, output: Buffer, comptime count: u32) !void {
            const tag: Kernel = switch (count) { 1 => .hc_q4_mix, 2 => .hc_q4_mix_pair, 3 => .hc_q4_mix_triple, else => unreachable };
            const params = k.MatrixParams{.row_bytes=144,.blocks=1,.rows=q.wide,.out_stride=q.hidden*4};
            try self.add(tag,k.matrixGroupsWith(q4_layout,weight.rows),
                &.{weight.buffer,self.buf(.aq),self.buf(.ad),self.buf(.sums),output,normalized}, &params.words(.q4_k));
        }

        fn mix(self: *Self, norm: u16, down: u16, up: u16) !void {
            try self.mixInternal(norm, down, up, false);
        }

        fn mixInternal(self: *Self, norm: u16, down: u16, up: u16, update: bool) !void {
            self.lookMix(norm);
            defer self.lookMixed(norm);
            const weight = self.weights[down];
            const epsilon = [_]u32{@bitCast(self.plan.epsilon)};
            if (weight.kind == 8) {
                const bindings = [_]Buffer{ self.buf(.residual), self.w(norm), self.buf(.normalized), self.buf(.aq), self.buf(.ad) };
                if (update) {
                    const combined = bindings ++ [_]Buffer{ self.buf(.low), self.buf(.block) };
                    try self.add(.combine_norm_q80, .{q.streams, 1, 1}, &combined, &epsilon);
                } else {
                    try self.add(.norm_q80, .{q.streams, 1, 1}, &bindings, &epsilon);
                }
                try self.quantProject(weight, self.buf(.aq), self.buf(.ad), self.buf(.sums), self.buf(.low));
            } else {
                if (update) try self.combine();
                try self.add(.norm, .{ q.streams, 1, 1 }, &.{ self.buf(.residual), self.w(norm), self.buf(.normalized) }, &epsilon);
                try self.projectWeight(weight, self.buf(.normalized), self.buf(.low));
            }
            const up_weight = self.weights[up];
            if (up_weight.kind == 12 and up_weight.width == q.rank) {
                const aq = self.buf(.aq);
                const ad = self.buf(.ad);
                const sums = self.buf(.sums);
                try self.add(.low_quant, .{1, 1, 1}, &.{ self.buf(.low), aq, ad, sums }, &.{});
                if (self.fused_hc_active and up_weight.rows == q.wide) return self.fusedHcMix(up_weight,self.buf(.normalized),self.buf(.mixed),1);
                try self.quantProject(up_weight, aq, ad, sums, self.buf(.gates));
            } else {
                try self.add(.low, ops.groups(q.rank), &.{self.buf(.low)}, &.{});
                try self.project(up, .low, .gates);
            }
            try self.add(.mix, ops.groups(q.hidden), &.{ self.buf(.normalized), self.buf(.gates), self.buf(.mixed) }, &.{});
        }

        fn combine(self: *Self) !void {
            try self.add(.combine, ops.groups(q.wide), &.{ self.buf(.residual), self.buf(.low), self.buf(.block) }, &.{});
        }

        fn residualOffsets(self: *Self, comptime count: u32) [3]u32 {
            self.selectRow(0);
            const slots = [_]Scratch{ .residual, .pair_residual, .third_residual };
            var offsets: [3]u32 = @splat(0);
            for (slots[0..count], 0..) |slot, row| offsets[row] = @intCast(self.buf(slot).gpu - self.residual_arena.gpu);
            return offsets;
        }

        fn combineRows(self: *Self, injection: Buffer, blocks: Buffer, comptime count: u32) !void {
            const offsets = self.residualOffsets(count);
            var groups = ops.groups(q.wide);
            groups[1] = count;
            try self.add(.combine_tile, groups, &.{ self.residual_arena, injection, blocks }, &offsets);
        }

        fn recurrent(self: *Self, layer: *const q.Layer, state: State, tentative: ?State) !void {
            try self.project(layer.get(.qkv_gate), .mixed, .qkv);
            try self.project(layer.get(.beta_alpha), .mixed, .coeff);
            try self.recurrentMix(layer, state, tentative, self.buf(.qkv), self.buf(.coeff), self.buf(.attention));
            try self.project(layer.get(.ssm_out), .attention, .block);
        }

        fn recurrentMix(self: *Self, layer: *const q.Layer, state: State, tentative: ?State, qkv: Buffer, coeff: Buffer, output: Buffer) !void {
            const convolution_groups = .{ q.gdn_qkv / 128, 1, 1 };
            const filters = self.w(layer.get(.ssm_conv));
            if (tentative) |next| {
                try self.add(.conv_to, convolution_groups, &.{ qkv, filters, state.convolution, next.convolution }, &.{});
            } else {
                try self.add(.conv, convolution_groups, &.{ qkv, filters, state.convolution }, &.{});
            }
            const gate = view(qkv, q.gdn_qkv * 4, q.gdn_inner * 4);
            const bindings = [_]Buffer{ qkv, gate, view(coeff, q.gdn_value_heads * 4, q.gdn_value_heads * 4), view(coeff, 0, q.gdn_value_heads * 4), self.w(layer.get(.ssm_a)), self.w(layer.get(.ssm_dt)), self.w(layer.get(.ssm_norm)), state.recurrent, output };
            const params = [_]u32{@bitCast(self.plan.epsilon)};
            if (tentative) |next| {
                const output_bindings = bindings ++ [_]Buffer{next.recurrent};
                try self.add(.gdn_to, .{ q.gdn_value_heads, 1, 1 }, &output_bindings, &params);
            } else {
                try self.add(.gdn, .{ q.gdn_value_heads, 1, 1 }, &bindings, &params);
            }
        }

        /// Padding takes earlier rows' outputs, so what follows reads finite
        /// numbers there. No prompt row reads those rows.
        fn fillPadding(self: *Self, output: Buffer, row_bytes: u64) !void {
            var filled: u64 = self.bulk_live;
            while (filled < self.bulk_rows) {
                const more = @min(filled, self.bulk_rows - filled);
                try self.queueCopy(view(output, 0, more * row_bytes), view(output, filled * row_bytes, more * row_bytes), more * row_bytes);
                filled += more;
            }
        }

        fn recurrentBulk(self: *Self, layer: *const q.Layer, state: State, qkv: Buffer, coeff: Buffer, output: Buffer) !void {
            const gate_bytes = q.gdn_qkv * 4;
            const alpha_bytes = q.gdn_value_heads * 4;
            try self.add(.bulk_conv, .{ q.gdn_qkv / 128, 1, 1 },
                &.{ qkv, self.w(layer.get(.ssm_conv)), state.convolution }, &.{self.bulk_live});
            const epsilon: u32 = @bitCast(self.plan.epsilon);
            const gate = view(qkv, gate_bytes, qkv.bytes - gate_bytes);
            const bindings = [_]Buffer{
                qkv, gate, view(coeff, alpha_bytes, coeff.bytes - alpha_bytes), coeff,
                self.w(layer.get(.ssm_a)), self.w(layer.get(.ssm_dt)), self.w(layer.get(.ssm_norm)), state.recurrent, output,
            };
            const params = [_]u32{ epsilon, self.bulk_live, 2 * alpha_bytes };
            if (!self.prompt_panels_active) return self.add(.bulk_gdn, .{ q.gdn_value_heads, 1, 1 }, &bindings, &params);
            // Nothing reads the raw queries and keys after the convolution.
            try self.add(.bulk_gdn_prepare, .{ q.gdn_qk_heads, self.bulk_rows, 1 }, &.{qkv}, &.{});
            if (self.prompt_tensor_active and self.tensor_parts.recurrent) try self.add(.tensor_gdn, .{ q.gdn_value_heads, 1, 1 }, &bindings, &params)
            else try self.add(.bulk_gdn_columns, .{ q.gdn_value_heads, q.gdn_head_dim / mixers.gdn_column_threads, 1 }, &bindings, &params);
            try self.fillPadding(output, q.gdn_inner * 4);
            try self.add(.bulk_gdn_normalize, .{ q.gdn_value_heads, self.bulk_rows, 1 }, &.{ output, gate, self.w(layer.get(.ssm_norm)) }, &.{epsilon});
        }

        fn recurrentTile(self: *Self, layer: *const q.Layer, index: usize, qkv: Buffer, coeff: Buffer, output: Buffer, comptime count: u32) !void {
            const convolution = self.states[index].convolution;
            const recurrent_state = self.states[index].recurrent;
            const filters = self.w(layer.get(.ssm_conv));
            const gate_offset = q.gdn_qkv * 4;
            const coeff_offset = q.gdn_value_heads * 4;
            const conv_bindings = [_]Buffer{ qkv, filters, convolution, self.tentative_states[index].convolution };
            const gdn_bindings = [_]Buffer{ qkv, view(qkv, gate_offset, qkv.bytes - gate_offset), view(coeff, coeff_offset, coeff.bytes - coeff_offset), coeff, self.w(layer.get(.ssm_a)), self.w(layer.get(.ssm_dt)), self.w(layer.get(.ssm_norm)), recurrent_state, output, self.tentative_states[index].recurrent };
            const params = [_]u32{ @bitCast(self.plan.epsilon), count, q.gdn_value_heads * 8 };
            if (count == 3) {
                try self.add(.conv_triple, .{ q.gdn_qkv / 128, 1, 1 }, &(conv_bindings ++ [_]Buffer{self.third_states[index].convolution}), &.{});
                try self.add(.gdn_triple, .{ q.gdn_value_heads, 1, 1 }, &(gdn_bindings ++ [_]Buffer{self.third_states[index].recurrent}), &params);
            } else {
                try self.add(.conv_pair, .{ q.gdn_qkv / 128, 1, 1 }, &conv_bindings, &.{});
                try self.add(.gdn_pair, .{ q.gdn_value_heads, 1, 1 }, &gdn_bindings, &params);
            }
        }

        fn attention(self: *Self, layer: *const q.Layer, state: State, rope: Buffer, output: bool) !void {
            const q_weight = self.weights[layer.get(.attn_q)];
            const k_weight = self.weights[layer.get(.attn_k)];
            const v_weight = self.weights[layer.get(.attn_v)];
            const qkv = self.buf(.qkv);
            var key = self.buf(.key);
            var value = self.buf(.value);
            try self.prepareActivations(self.buf(.mixed), q.hidden, q_weight.kind);
            const aq = self.buf(.aq);
            const ad = self.buf(.ad);
            const sums = self.buf(.sums);
            if (!output) {
                if (joinWeights(k_weight, v_weight)) |kv_weight| {
                    const key_bytes = k_weight.rows * 4;
                    key = view(qkv, 0, key_bytes);
                    value = view(qkv, key_bytes, v_weight.rows * 4);
                    try self.quantProject(kv_weight, aq, ad, sums, qkv);
                } else {
                    try self.quantProject(k_weight, aq, ad, sums, key);
                    try self.quantProject(v_weight, aq, ad, sums, value);
                }
            } else {
                const qk = joinWeights(q_weight, k_weight);
                if (if (qk) |combined| joinWeights(combined, v_weight) else null) |all| {
                    const q_bytes = q_weight.rows * 4;
                    const k_bytes = k_weight.rows * 4;
                    key = view(qkv, q_bytes, k_bytes);
                    value = view(qkv, q_bytes + k_bytes, v_weight.rows * 4);
                    try self.quantProject(all, aq, ad, sums, qkv);
                } else {
                    try self.quantProject(q_weight, aq, ad, sums, qkv);
                    try self.quantProject(k_weight, aq, ad, sums, key);
                    try self.quantProject(v_weight, aq, ad, sums, value);
                }
            }
            try self.attentionValues(layer, state, rope, self.buf(.mixed), qkv, key, value, self.buf(.attention), output, false);
            if (output) try self.project(layer.get(.attn_out), .attention, .block);
        }

        fn attentionValues(self: *Self, layer: *const q.Layer, state: State, rope: Buffer, mixed: Buffer, qkv: Buffer, key: Buffer, value: Buffer, attention_output: Buffer, output: bool, index_ready: bool) !void {
            const query = self.buf(.query);
            try self.prepareAttention(layer, state, rope, mixed, qkv, key, value, query, output, index_ready);
            if (!output) return;
            try self.evaluateAttention(layer, state, rope, mixed, qkv, query, attention_output);
        }

        fn evaluateAttention(self: *Self, layer: *const q.Layer, state: State, rope: Buffer, mixed: Buffer, qkv: Buffer, query: Buffer, attention_output: Buffer) !void {
            if (state.kv_scales.gpu != 0) {
                const visible: u32 = @intCast(self.position + 1);
                const mirror_stride = self.mirrorStride(state, visible);
                if (mirror_stride != 0) {
                    try self.reduceAttention(query, state.prefix_kv, qkv, attention_output, mirror_stride, visible);
                } else {
                    const rows = try self.indexAttention(layer, state, mixed, rope);
                    try self.reduceAttention(query, self.buf(.kv_compact), qkv, attention_output, qsa.selected_capacity, rows);
                }
            } else try self.reduceAttention(query, state.kv, qkv, attention_output, @intCast(self.context), @intCast(self.position + 1));
        }

        fn mirrorStride(self: *Self, state: State, visible: u32) u32 {
            const rows = @min(self.kv_hot, qsa.selected_capacity);
            return if (self.mirror_active and state.prefix_kv.gpu != 0 and visible <= rows) @intCast(rows) else 0;
        }

        fn prepareAttention(self: *Self, layer: *const q.Layer, state: State, rope: Buffer, mixed: Buffer, qkv: Buffer, key: Buffer, value: Buffer, query: Buffer, output: bool, index_ready: bool) !void {
            const long_context = state.kv_scales.gpu != 0;
            const epsilon: u32 = @bitCast(self.plan.epsilon);
            const cache = if (long_context) self.buf(.kv_token) else state.kv;
            const params = [_]u32{ if (long_context) 1 else @intCast(self.context), if (long_context) 0 else @intCast(self.position), epsilon };
            try self.add(if (output) .prepare else .prepare_kv, .{ if (output) q.attention_heads + q.kv_heads else q.kv_heads, 1, 1 }, &.{ qkv, key, value, self.w(layer.get(.attn_q_norm)), self.w(layer.get(.attn_k_norm)), rope, query, cache }, &params);
            if (long_context) {
                const width = 2 * kv_width;
                const scale_bytes = width / 32 * 4;
                const host_row = self.position >= self.kv_hot;
                const row = if (host_row) self.position - self.kv_hot else self.position;
                const store = if (host_row) state.host_kv else state.kv;
                const scales = if (host_row) state.host_kv_scales else state.kv_scales;
                const bindings = [_]Buffer{ cache, view(store, row * width, width), view(scales, row * scale_bytes, scale_bytes) };
                const quant_params = [_]u32{ width, width / 32, 0 };
                const mirror_stride = self.mirrorStride(state, @intCast(self.position + 1));
                if (mirror_stride != 0) {
                    try self.add(.qsa_quant_mirror, k.q80Groups(width, 1), &(bindings ++ [_]Buffer{state.prefix_kv}),
                        &(quant_params ++ [_]u32{ mirror_stride, @intCast(self.position) }));
                } else try self.add(.q80_quant, k.q80Groups(width, 1), &bindings, &quant_params);
                if (!index_ready) try self.writeIndexKey(layer, state, mixed);
            }
        }

        fn reduceAttention(self: *Self, query: Buffer, cache: Buffer, qkv: Buffer, output: Buffer, stride: u32, rows: u32) !void {
            const params = [_]u32{ stride, rows - 1, @bitCast(self.plan.epsilon) };
            const groups: [3]u32 = if (self.tiled_attention) .{ (rows + qsa.score_rows - 1) / qsa.score_rows, q.kv_heads, 1 } else .{rows, q.attention_heads, 1};
            const scores = self.buf(.scores);
            try self.add(.scores, groups, &.{ query, cache, scores }, &params);
            try self.finishAttention(scores, cache, qkv, output, stride, rows, self.active_row, self.position + 1);
        }

        fn finishAttention(self: *Self, scores: Buffer, cache: Buffer, qkv: Buffer, output: Buffer, stride: u32, rows: u32, row: usize, visible: usize) !void {
            const params = [_]u32{ stride, rows - 1, @bitCast(self.plan.epsilon) };
            try self.add(if (self.wide_softmax and rows > 256) .qsa_softmax_wide else .softmax, .{ q.attention_heads, 1, 1 }, &.{scores}, &params);
            try self.lookBack(row, scores, if (rows < visible) self.buf(.index_selected) else null, stride, rows, visible);
            if (self.context > q.indexer_top_k and rows > 2 * qsa.value_chunk) {
                const tiles = (rows + qsa.value_chunk - 1) / qsa.value_chunk;
                const partials = self.buf(.qsa_partials);
                try self.add(.qsa_values, .{ q.attention_heads, tiles, 1 }, &.{ cache, scores, partials }, &.{ stride, rows });
                try self.add(.qsa_reduce, .{ q.attention_heads, 1, 1 }, &.{ partials, qkv, output }, &.{tiles});
            } else {
                try self.add(.values, .{ q.attention_heads, 1, 1 }, &.{ cache, scores, qkv, output }, &params);
            }
        }

        fn writeIndexKey(self: *Self, layer: *const q.Layer, state: State, mixed: Buffer) !void {
            const visible: u32 = @intCast(self.position + 1);
            const pools = visible / qsa.pool_width;
            const key_bytes = q.indexer_width * 4;
            const epsilon: u32 = @bitCast(self.plan.epsilon);
            const key_slot = self.position % (qsa.raw_pool_slots * qsa.pool_width);
            try self.projectWeight(self.weights[layer.get(.index_k)], mixed, view(state.index_keys, key_slot * key_bytes, key_bytes));
            if (visible % qsa.pool_width == 0) {
                const pool_bytes = qsa.pool_width * key_bytes;
                const raw_pool = view(state.index_keys, ((pools - 1) % qsa.raw_pool_slots) * pool_bytes, pool_bytes);
                try self.add(.qsa_pool, .{ 1, 1, 1 }, &.{ raw_pool, self.w(layer.get(.index_k_norm)), self.buf(.index_rope), state.index_pools }, &.{ pools - 1, epsilon });
            }
        }

        fn indexAttention(self: *Self, layer: *const q.Layer, state: State, mixed: Buffer, rope: Buffer) !u32 {
            const visible: u32 = @intCast(self.position + 1);
            const pools = visible / qsa.pool_width;
            const tail = visible % qsa.pool_width;
            const sparse = pools > qsa.selected_pools;
            if (sparse) {
                const epsilon: u32 = @bitCast(self.plan.epsilon);
                try self.projectWeight(self.weights[layer.get(.index_q)], mixed, self.buf(.index_raw_query));
                try self.add(.qsa_query, .{ q.indexer_heads, 1, 1 }, &.{ self.buf(.index_raw_query), self.w(layer.get(.index_q_norm)), rope, self.buf(.index_query) }, &.{epsilon});
                const score_rows = qsa.indexScoreRows(self.dev.caps);
                try self.add(.qsa_scores, .{ (pools + score_rows - 1) / score_rows, 1, 1 }, &.{ self.buf(.index_query), state.index_pools, self.buf(.index_scores) }, &.{pools});
                var lists = (pools + qsa.sort_page - 1) / qsa.sort_page;
                var source = self.buf(.index_tiles_a);
                var dest = self.buf(.index_tiles_b);
                try self.add(.qsa_select, .{ lists, 1, 1 }, &.{ self.buf(.index_scores), source }, &.{pools});
                while (lists > 1) {
                    const next = (lists + 1) / 2;
                    try self.add(.qsa_merge, .{ next, 1, 1 }, &.{ source, dest }, &.{lists});
                    std.mem.swap(Buffer, &source, &dest);
                    lists = next;
                }
                try self.add(.qsa_order, .{ 1, 1, 1 }, &.{ source, self.buf(.index_selected) }, &.{});
            }
            const rows = if (sparse) q.indexer_top_k + tail else visible;
            try self.gatherAttention(state, sparse, pools, rows);
            return rows;
        }

        fn gatherAttention(self: *Self, state: State, sparse: bool, pools: u32, rows: u32) !void {
            try self.gatherSelected(state, sparse, pools, rows, self.buf(.index_selected), self.buf(.kv_compact));
        }

        fn gatherSelected(self: *Self, state: State, sparse: bool, pools: u32, rows: u32, selected: Buffer, compact: Buffer) !void {
            const gather_rows = qsa.gatherRows(self.dev.caps);
            const groups = .{ (rows + gather_rows - 1) / gather_rows, 2 * q.kv_heads, 1 };
            const bindings = [_]Buffer{ state.kv, state.kv_scales, selected, compact };
            const params = [_]u32{ @intFromBool(sparse), pools, qsa.selected_capacity, rows };
            if (self.kv_hot < self.context) {
                try self.add(.qsa_gather, groups, &(bindings ++ [_]Buffer{ state.host_kv, state.host_kv_scales }), &(params ++ [_]u32{@intCast(self.kv_hot)}));
            } else try self.add(.qsa_gather, groups, &bindings, &params);
        }

        fn projectFloatRows(self: *Self, weight: Weight, input: Buffer, out: Buffer, count: u32, comptime tile: u32) !void {
            const bf16 = weight.kind == 30;
            if (self.bulk_ple_active and count >= bulk_panel_tokens and count % bulk_panel_tokens == 0) {
                const groups: [3]u32 = .{ops.floatMatrixGroups(weight.rows)[0], count / bulk_panel_tokens, 1};
                return self.add(if (bf16) .bulk_ple_bf16 else .bulk_ple_f32, groups,
                    &.{weight.buffer, input, out}, &.{weight.rows, weight.width, weight.width, weight.rows});
            }
            const shared = self.compact_cache and count % tile == 0;
            const tag: Kernel = if (!shared) (if (bf16) .bf16 else .f32)
                else if (tile == 2) (if (bf16) .bf16_pair else .f32_pair)
                else (if (bf16) .bf16_triple else .f32_triple);
            var groups = ops.floatMatrixGroups(weight.rows);
            groups[1] = if (shared) count / tile else count;
            try self.add(tag, groups, &.{ weight.buffer, input, out }, &.{ weight.rows, weight.width });
        }

        fn projectRouter(self: *Self, layer: *const q.Layer, input: Buffer) !void {
            const route = self.buf(.route);
            const router = self.weights[layer.get(.router)];
            const shared_router = self.weights[layer.get(.shared_router)];
            if (joinWeights(router, shared_router)) |joined| {
                try self.projectWeight(joined, input, route);
            } else {
                try self.projectWeight(router, input, view(route, 0, q.experts * 4));
                try self.projectWeight(shared_router, input, view(route, q.experts * 4, 4));
            }
        }

        fn sharedGateUp(self: *Self, layer: *const q.Layer, aq: Buffer, ad: Buffer, sums: Buffer, output: Buffer) !void {
            const shared_gate = self.weights[layer.get(.shared_gate)];
            const shared_up = self.weights[layer.get(.shared_up)];
            if (joinWeights(shared_gate, shared_up)) |shared_pair| {
                try self.quantProject(shared_pair, aq, ad, sums, output);
            } else {
                try self.quantProject(shared_gate, aq, ad, sums, view(output, 0, q.expert_width * 4));
                try self.quantProject(shared_up, aq, ad, sums, view(output, q.expert_width * 4, q.expert_width * 4));
            }
        }

        fn projectExpertDown(self: *Self, down: Weight, i: usize) !void {
            try self.quantProject(down, view(self.buf(.expert_aq), i * q.expert_width, q.expert_width), view(self.buf(.expert_ad), i * q.expert_width / 256 * 4, q.expert_width / 256 * 4), view(self.buf(.expert_sums), i * q.expert_width / 256 * 32, q.expert_width / 256 * 32), view(self.buf(.expert_out), i * q.hidden * 4, q.hidden * 4));
        }

        fn prepareCpuExperts(self: *Self, runner: *cpu.Runner, cache: *const LayerCache, input: Buffer, selected: Buffer, gate_kind: u32, down_kind: u32, count: u32) !void {
            const stage = self.buf(.cpu_stage);
            const input_bytes = count * q.hidden * 4;
            const index_bytes = count * q.active_experts * 4;
            try self.queueCopy(input, view(stage, 0, input_bytes), input_bytes);
            try self.queueCopy(selected, view(stage, input_bytes, index_bytes), index_bytes);
            try self.flush();
            self.dev.fromDevice(stage, 0, input_bytes + index_bytes);
            const values: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, stage.cpu[0..input_bytes]));
            const ids: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, stage.cpu[input_bytes..][0..index_bytes]));
            try runner.prepare(values, ids, cache.backing.cpu, @intCast(cache.stride), @intCast(cache.sizes[0] + cache.sizes[1]), @intCast(cache.offsets[2]), @intCast(cache.sizes[2]), @enumFromInt(gate_kind), @enumFromInt(down_kind), count);
        }

        /// Submit the GPU half, run the CPU half concurrently, and place
        /// the completed host expert rows in the common output tile.
        fn executeCpuExperts(self: *Self, runner: *cpu.Runner, expert_out: Buffer, count: u32) !void {
            const fence = try self.dev.run(self.work.dispatches[0..self.count]);
            runner.run();
            try self.dev.wait(fence, timeout);
            self.completeSubmission();
            const stage = self.buf(.cpu_stage);
            const row_bytes = q.hidden * 4;
            const host_offset = count * (q.hidden * 4 + q.active_experts * 4);
            const output_bytes = count * cpu.cpu_experts * row_bytes;
            for (runner.jobs[0..runner.count], 0..) |*job, i| {
                @memcpy(stage.cpu[host_offset + i * row_bytes ..][0..row_bytes], std.mem.asBytes(&job.output));
            }
            self.dev.toDevice(stage, host_offset, output_bytes);
            for (0..count) |row| {
                const src = host_offset + row * cpu.cpu_experts * row_bytes;
                const dst = (row * expert_batch + q.active_experts - cpu.cpu_experts) * row_bytes;
                try self.queueCopy(view(stage, src, cpu.cpu_experts * row_bytes), view(expert_out, dst, cpu.cpu_experts * row_bytes), cpu.cpu_experts * row_bytes);
            }
        }

        fn feedForward(self: *Self, layer_index: usize, layer: *const q.Layer, input: Buffer, injection: Buffer) !void {
            try self.projectRouter(layer, input);
            const route = self.buf(.route);
            const cache = &self.cache[layer_index];
            if (cache.complete) {
                if (cache.backing.gpu != 0) {
                    try self.add(.route_experts, .{1, 1, 1}, &.{ route, self.buf(.selected), self.buf(.route_weights) }, &.{});
                    try self.add(.cache_route, .{1, 1, 1}, &.{ self.buf(.selected), cache.metadata, self.buf(.route_slots), self.buf(.misses) }, &.{@intCast(cache.capacity)});
                    const groups: [3]u32 = if (self.compact_cache) .{ops.packed_cache_groups, 1, 1} else .{ops.cache_gather_groups, q.active_experts, 1};
                    try self.add(.gather_cache, groups, &.{ cache.backing, cache.arena, self.buf(.selected), self.buf(.route_slots), self.buf(.misses) }, &.{@intCast(cache.stride)});
                } else {
                    try self.add(.route_experts, .{1, 1, 1}, &.{ route, self.buf(.route_slots), self.buf(.route_weights) }, &.{});
                }
                if (cache.arena.cpu.len != 0) {
                    if (cache.stride * q.active_experts > self.buf(.gathered).bytes) return error.StagingCapacity;
                    try self.add(.gather_experts, .{ @intCast((cache.stride + 2047) / 2048), q.active_experts, 1 }, &.{ cache.arena, self.buf(.gathered), self.buf(.route_slots) }, &.{@intCast(cache.stride)});
                    self.stats.misses += q.active_experts;
                    self.stats.uploaded_bytes += q.active_experts * cache.stride;
                } else if (cache.metadata.gpu == 0) {
                    self.stats.hits += q.active_experts;
                }
            } else {
                try self.flush();
                self.dev.fromDevice(route, 0, (q.experts + 1) * 4);
            }
            const route_weights = self.buf(.route_weights);
            const experts = if (cache.complete) resident: {
                const gate = self.index.tensors[layer.get(.expert_gate)];
                const down = self.index.tensors[layer.get(.expert_down)];
                const pair = ExpertWeights{ .gate_up = .{ .kind = gate.ggml_type, .width = q.hidden, .rows = 2 * q.expert_width },
                    .down = .{ .kind = down.ggml_type, .width = q.expert_width, .rows = q.hidden } };
                break :resident @as([q.active_experts]ExpertWeights, @splat(pair));
            } else cached: {
            const values: []f32 = @alignCast(std.mem.bytesAsSlice(f32, route.cpu[0 .. (q.experts + 1) * 4]));
            const weights: []f32 = @alignCast(std.mem.bytesAsSlice(f32, route_weights.cpu[0 .. expert_batch * 4]));
            var selected: [q.active_experts]usize = undefined;
            for (&selected, weights[0..q.active_experts]) |*expert, *score| {
                var best: usize = 0;
                for (values[0..q.experts], 0..) |value, i| if (value > values[best]) { best = i; };
                expert.* = best;
                score.* = values[best];
                values[best] = -std.math.inf(f32);
            }
            const highest = weights[0];
            var total: f32 = 0;
            for (weights[0..q.active_experts]) |*score| { score.* = @exp(score.* - highest); total += score.*; }
            for (weights[0..q.active_experts]) |*score| score.* /= total;
            weights[q.active_experts] = 1.0 / (1.0 + @exp(-values[q.experts]));
            self.dev.toDevice(route_weights, 0, expert_batch * 4);
                break :cached try self.cacheExperts(layer_index, selected);
            };
            try self.prepareActivations(input, q.hidden, experts[0].gate_up.kind);
            const pair = self.buf(.expert_pair);
            if (!try self.batchExperts(cache, self.buf(.route_slots), experts[0].gate_up, false, pair, 1, q.active_experts)) for (experts, 0..) |expert, i| try self.quantProject(expert.gate_up, self.buf(.aq), self.buf(.ad), self.buf(.sums), view(pair, i * 2 * q.expert_width * 4, 2 * q.expert_width * 4));
            const shared_offset = q.active_experts * 2 * q.expert_width * 4;
            const aq = self.buf(.aq);
            const ad = self.buf(.ad);
            const sums = self.buf(.sums);
            try self.sharedGateUp(layer, aq, ad, sums, view(pair, shared_offset, 2 * q.expert_width * 4));
            const swiglu_groups = q.expert_width / @as(u32, if (self.swiglu_block) 256 else 512);
            try self.add(.swiglu, .{ swiglu_groups, expert_batch, 1 }, &.{ pair, pair, pair, self.buf(.expert_aq), self.buf(.expert_ad), self.buf(.expert_sums) }, &k.quantParams(q.expert_width, self.plan.epsilon, 0, q.expert_width * 4, 0));
            const batched_down = try self.batchExperts(cache, self.buf(.route_slots), experts[0].down, true, self.buf(.expert_out), 1, q.active_experts);
            for (if (batched_down) q.active_experts else @as(usize, 0)..expert_batch) |i| {
                const down = if (i == q.active_experts) self.weights[layer.get(.shared_down)] else experts[i].down;
                try self.projectExpertDown(down, i);
            }
            try self.add(.merge, ops.groups(q.hidden), &.{ self.buf(.expert_out), route_weights, self.buf(.residual), injection }, &.{});
        }

        fn supportsExpertTile(cache: *const LayerCache, gate_kind: u32, down_kind: u32, count: u32) bool {
            return cache.complete and cache.capacity >= @min(q.experts, count * q.active_experts) and cache.arena.cpu.len == 0 and
                lowFormat(gate_kind) != null and lowFormat(down_kind) != null;
        }

        fn useCompactExpertGrid(self: *const Self, count: u32) bool {
            return count >= long_resident_expert_tile and self.persistent_union_active and
                self.programs[@intFromEnum(Kernel.route_union_compact)] != null;
        }

        fn expertGrid(self: *Self, tensor: bool) Buffer {
            return view(self.buf(.expert_grids), if (tensor) 32 else 0, 32);
        }

        fn queueExpertRouteMap(self: *Self, tag: Kernel, slots: Buffer, count: u32, tensor: bool) !void {
            const map = self.buf(if (tensor) .tensor_union_map else .union_map);
            const groups: [3]u32 = .{ 1, 1, 1 };
            if (self.useCompactExpertGrid(count)) {
                const dimensions = self.expertGrid(tensor);
                try self.add(.clear_union_grid, .{1, 1, 1}, &.{dimensions},
                    &.{iq.groups(2 * q.expert_width)[0], iq.groups(q.hidden)[0]});
                const compact_tag: Kernel = if (count == extended_resident_expert_tile)
                    (if (tensor) .route_tensor_compact_extended else .route_union_compact_extended)
                else
                    (if (tensor) .route_tensor_compact else .route_union_compact);
                try self.add(compact_tag, groups, &.{ slots, map, dimensions }, &.{});
            } else try self.add(tag, groups, &.{slots, map}, &.{});
        }

        fn pairedFeedForward(self: *Self, layer_index: usize, layer: *const q.Layer, input: Buffer, injection: Buffer, comptime count: u32, bulk_residuals: ?Buffer, prepared: ?ExpertRoutes) !void {
            const input_bytes = q.hidden * 4;
            const inject_bytes = (q.rank + q.streams) * 4;
            const cache = if (prepared) |routes| routes.cache else &self.cache[layer_index];
            const gate = self.index.tensors[layer.get(.expert_gate)];
            const down = self.index.tensors[layer.get(.expert_down)];
            if (!supportsExpertTile(cache, gate.ggml_type, down.ggml_type, count)) {
                if (count > 3) return error.UnsupportedDenseFormat;
                for (0..count) |row| {
                    self.selectRow(row);
                    try self.feedForward(layer_index, layer, view(input, row * input_bytes, input_bytes), view(injection, row * inject_bytes, inject_bytes));
                }
                self.selectRow(0);
                return;
            }
            const route_weights = if (prepared) |routes| routes.weights else self.buf(.route_weights);
            const slots = if (prepared) |routes| routes.slots else self.buf(.route_slots);
            const selected = if (cache.backing.gpu != 0) self.buf(.selected) else slots;
            const hybrid_runner = if (cache.backing.gpu != 0) self.cpu_runner else null;
            const gpu_experts: u32 = if (hybrid_runner != null) q.active_experts - cpu.cpu_experts else q.active_experts;
            const aq = self.buf(.aq);
            const ad = self.buf(.ad);
            const sums = self.buf(.sums);
            // Quantization does not depend on the router. Schedule it before
            // the cache copy so the shared expert can run during the gather.
            try self.add(.plain, k.quantGroups(self.dev.caps, .plain, q.hidden, count), &.{input, input, input, aq, ad, sums},
                &k.quantParams(q.hidden, self.plan.epsilon, 0, 0, 0));
            const router = joinWeights(self.weights[layer.get(.router)], self.weights[layer.get(.shared_router)]);
            if (prepared == null and router != null and (router.?.kind == 0 or router.?.kind == 30)) {
                const weight = router.?;
                try self.projectFloatRows(weight, input, self.buf(.route), count, if (count > 3) 2 else count);
                try self.add(.route_experts, .{1, count, 1}, &.{ self.buf(.route), selected, route_weights }, &.{});
            } else if (prepared == null) {
                for (0..count) |row| {
                    try self.projectRouter(layer, view(input, row * input_bytes, input_bytes));
                    try self.add(.route_experts, .{1, 1, 1}, &.{ self.buf(.route), view(selected, row * q.active_experts * 4, q.active_experts * 4), view(route_weights, row * expert_batch * 4, expert_batch * 4) }, &.{});
                }
            }
            if (cache.backing.gpu != 0) {
                const misses = self.buf(.misses);
                const route_tag: Kernel = switch (count) {
                    2 => .cache_route_pair,
                    3 => .cache_route_triple,
                    dense_expert_tile => .cache_route_four,
                    adaptive_expert_tile => .cache_route_sixteen,
                    large_expert_tile => .cache_route_eight,
                    resident_expert_tile, wide_resident_expert_tile, long_resident_expert_tile, extended_resident_expert_tile => return error.UnsupportedDenseFormat,
                    else => unreachable,
                };
                try self.add(route_tag, .{1, 1, 1}, &.{ selected, cache.metadata, slots, misses }, &.{@intCast(cache.capacity)});
                const groups: [3]u32 = if (self.compact_cache) .{ops.packed_cache_groups, 1, 1} else .{ops.cache_gather_groups, count * q.active_experts, 1};
                try self.add(.gather_cache, groups, &.{ cache.backing, cache.arena, selected, slots, misses }, &.{@intCast(cache.stride)});
            } else self.stats.hits += count * q.active_experts;
            if (hybrid_runner) |runner| {
                try self.prepareCpuExperts(runner, cache, input, selected, gate.ggml_type, down.ggml_type, count);
            } else {
                const gate_format = lowFormat(gate.ggml_type).?;
                const down_format = lowFormat(down.ggml_type).?;
                const tensor_gate = self.expert_mma_active and count > 3 and (gate_format == .iq2_xxs or gate_format == .iq1_s);
                const tensor_down = self.expert_mma_active and count > 3 and (down_format == .iq2_xxs or down_format == .iq1_s);
                if (tensor_gate or tensor_down) {
                    const tensor_route: Kernel = switch (count) {
                        dense_expert_tile => .route_tensor_four,
                        adaptive_expert_tile => .route_tensor_sixteen,
                        large_expert_tile => .route_tensor_eight,
                        resident_expert_tile => .route_tensor_resident,
                        wide_resident_expert_tile => .route_tensor_resident_wide,
                        long_resident_expert_tile => .route_tensor_resident_long,
                        extended_resident_expert_tile => .route_tensor_resident_extended,
                        else => return error.UnsupportedDenseFormat,
                    };
                    try self.queueExpertRouteMap(tensor_route, slots, count, true);
                }
                if ((!tensor_gate and expertUnionTag(gate_format, false) != null) or
                    (!tensor_down and expertUnionTag(down_format, true) != null)) {
                    const union_tag: Kernel = switch (count) {
                        2 => .route_union_pair,
                        3 => .route_union_triple,
                        dense_expert_tile => .route_union_four,
                        adaptive_expert_tile => .route_union_sixteen,
                        large_expert_tile => .route_union_eight,
                        resident_expert_tile => .route_union_resident,
                        wide_resident_expert_tile => .route_union_resident_wide,
                        long_resident_expert_tile => .route_union_resident_long,
                        extended_resident_expert_tile => .route_union_resident_extended,
                        else => unreachable,
                    };
                    try self.queueExpertRouteMap(union_tag, slots, count, false);
                }
            }
            const pair = self.buf(.expert_pair);
            const expert_out = self.buf(.expert_out);
            // Put the shared outputs after the routed rows. Disjoint views
            // let both projections dispatch without a false buffer hazard.
            const shared_tail = self.cpu_runner == null;
            const shared_first: u32 = if (shared_tail) count * q.active_experts else q.active_experts;
            const shared_stride: u32 = if (shared_tail) 1 else expert_batch;
            const gate_weight = Weight{ .kind = gate.ggml_type, .width = q.hidden, .rows = 2 * q.expert_width };
            const down_weight = Weight{ .kind = down.ggml_type, .width = q.expert_width, .rows = q.hidden };
            const shared_pair = joinWeights(self.weights[layer.get(.shared_gate)], self.weights[layer.get(.shared_up)]);
            if (count >= bulk_panel_tokens and shared_tail and shared_pair != null and shared_pair.?.kind == 12 and
                self.programs[@intFromEnum(Kernel.bulk_q4_panels)] != null) {
                const weight = shared_pair.?;
                const params = k.MatrixParams{
                    .row_bytes = weight.width / 256 * 144, .blocks = weight.width / 256,
                    .rows = weight.rows, .out_stride = weight.rows * 4,
                };
                const groups: [3]u32 = .{count / bulk_panel_tokens, k.matrixGroupsWith(q4_layout, weight.rows)[0], 1};
                const tail = view(pair, shared_first * weight.rows * 4, count * weight.rows * 4);
                try self.addQ4Panels(groups, count, &.{weight.buffer, aq, ad, sums, tail}, params);
            } else if (self.prompt_panels_active and count >= bulk_panel_tokens and count % dense_expert_tile == 0 and shared_tail and
                shared_pair != null and shared_pair.?.kind == 13) {
                const weight = shared_pair.?;
                const tail = view(pair, shared_first * weight.rows * 4, count * weight.rows * 4);
                try self.addQ5Panels(count, &.{weight.buffer, aq, ad, sums, self.grids[0], tail},
                    &.{weight.rows, weight.width / 256, weight.width / 256, weight.rows});
            } else if (shared_pair != null and supportsDenseTile(shared_pair.?)) {
                const panel: u32 = @min(count, dense_expert_tile);
                for (0..count / panel) |i| {
                    const row = i * panel;
                    const input_offset = row * q.hidden;
                    const scale_offset = input_offset / 256 * 4;
                    const sums_offset = input_offset / 256 * 32;
                    const offset = (shared_first + row * shared_stride) * 2 * q.expert_width * 4;
                    try self.quantProjectDenseTile(shared_pair.?,
                        view(aq, input_offset, panel * q.hidden),
                        view(ad, scale_offset, panel * q.hidden / 256 * 4),
                        view(sums, sums_offset, panel * q.hidden / 256 * 32),
                        view(pair, offset, ((panel - 1) * shared_stride + 1) * 2 * q.expert_width * 4),
                        shared_stride * 2 * q.expert_width * 4, panel);
                }
            } else {
                for (0..count) |row| {
                    const shared = row * shared_stride + shared_first;
                    try self.sharedGateUp(layer, view(aq, row * q.hidden, q.hidden), view(ad, row * q.hidden / 256 * 4, q.hidden / 256 * 4), view(sums, row * q.hidden / 256 * 32, q.hidden / 256 * 32), view(pair, shared * 2 * q.expert_width * 4, 2 * q.expert_width * 4));
                }
            }
            if (!try self.batchExperts(cache, slots, gate_weight, false, pair, count, gpu_experts)) unreachable;
            const swiglu_groups = q.expert_width / @as(u32, if (hybrid_runner == null and self.swiglu_block) 256 else 512);
            try self.add(if (hybrid_runner != null) .swiglu_hybrid else .swiglu, .{ swiglu_groups, count * (gpu_experts + 1), 1 }, &.{ pair, pair, pair, self.buf(.expert_aq), self.buf(.expert_ad), self.buf(.expert_sums) }, &k.quantParams(q.expert_width, self.plan.epsilon, 0, q.expert_width * 4, 0));
            if (!try self.batchExperts(cache, slots, down_weight, true, expert_out, count, gpu_experts)) unreachable;
            const shared_down = self.weights[layer.get(.shared_down)];
            if (shared_down.kind == 13) {
                const shared_aq = self.buf(.expert_aq);
                const shared_ad = self.buf(.expert_ad);
                const shared_sums = self.buf(.expert_sums);
                if (count >= bulk_panel_tokens and shared_tail and self.programs[@intFromEnum(Kernel.bulk_q5_panels)] != null) {
                    const offset = shared_first * q.expert_width;
                    const bytes = count * q.expert_width;
                    const blocks = q.expert_width / 256;
                    try self.addQ5Panels(count, &.{
                        shared_down.buffer, view(shared_aq, offset, bytes), view(shared_ad, offset / 256 * 4, bytes / 256 * 4),
                        view(shared_sums, offset / 256 * 32, bytes / 256 * 32), self.grids[0],
                        view(expert_out, shared_first * input_bytes, count * input_bytes),
                    }, &.{shared_down.rows, blocks, blocks, q.hidden});
                } else {
                    const panel: u32 = @min(count, dense_expert_tile);
                    const span = (panel - 1) * shared_stride + 1;
                    for (0..count / panel) |i| {
                        const first = shared_first + i * panel * shared_stride;
                        const aq_offset = first * q.expert_width;
                        const ad_offset = aq_offset / 256 * 4;
                        const sums_offset = aq_offset / 256 * 32;
                        const out_offset = first * input_bytes;
                        try self.quantProjectQ5Tile(shared_down,
                            view(shared_aq, aq_offset, span * q.expert_width),
                            view(shared_ad, ad_offset, span * q.expert_width / 256 * 4),
                            view(shared_sums, sums_offset, span * q.expert_width / 256 * 32),
                            view(expert_out, out_offset, span * input_bytes),
                            shared_stride * q.expert_width, shared_stride * input_bytes, panel);
                    }
                }
            }
            if (shared_down.kind != 13) for (0..count) |row| try self.projectExpertDown(shared_down, row * shared_stride + shared_first);
            if (hybrid_runner) |runner| try self.executeCpuExperts(runner, expert_out, count);
            var merge_groups = ops.groups(q.hidden);
            merge_groups[1] = count;
            if (count > 3) {
                try self.add(.merge_experts_panel, merge_groups, &.{ expert_out, route_weights, bulk_residuals.?, injection }, &.{count});
                return;
            }
            const offsets = self.residualOffsets(count);
            const merge_bindings = [_]Buffer{ expert_out, route_weights, self.residual_arena, injection };
            if (shared_tail) {
                try self.add(.merge_tile, merge_groups, &merge_bindings, &(offsets ++ [_]u32{count}));
            } else try self.add(.merge_tile, merge_groups, &merge_bindings, &offsets);
        }

        fn tokenEmbedding(self: *Self, token: u32) !void {
            if (token >= q.vocabulary) return error.InvalidToken;
            const slot = token % token_cache_capacity;
            if (self.work.token_cache_keys[slot] == token) {
                @memcpy(&self.work.token_row, &self.work.token_cache_values[slot]);
                return;
            }
            const start = if (self.host_clock) |clock| clock() else 0;
            defer if (self.host_clock) |clock| {
                const elapsed = clock() - start;
                self.stats.host_lookup_ns += elapsed;
                self.stats.token_lookup_ns += elapsed;
            };
            const tensor = self.index.tensors[self.plan.token_embedding];
            const row_bytes = try quant.ggmlRowBytes(tensor.ggml_type, q.hidden);
            var staging: [q.hidden * 8]u8 = undefined;
            const data = try embeddingRow(self.source, self.buffered_embeddings, tensor.file_offset + @as(u64, token) * row_bytes, row_bytes, &staging);
            try quant.dequantizeGgml(&self.work.token_row, data, tensor.ggml_type);
            @memcpy(&self.work.token_cache_values[slot], &self.work.token_row);
            self.work.token_cache_keys[slot] = token;
        }

        fn loadRope(self: *Self, rope: Buffer, offset: usize) void {
            const pairs: []f32 = @alignCast(std.mem.bytesAsSlice(f32, rope.cpu[offset..][0..64 * 4]));
            self.fillRope(pairs, self.position);
            self.dev.toDevice(rope, offset, 64 * 4);
        }

        fn fillRope(self: *Self, pairs: []f32, position: usize) void {
            for (0..32) |i| {
                const frequency = std.math.pow(f32, self.plan.rope_base, @as(f32, @floatFromInt(2 * i)) / 64);
                const angle = @as(f32, @floatFromInt(position)) / frequency;
                pairs[2 * i] = @cos(angle);
                pairs[2 * i + 1] = @sin(angle);
            }
        }

        pub fn startPlePrefetch(self: *Self) !void {
            const job = &self.ple_prefetch;
            job.source = self.source;
            job.buffered = self.buffered_embeddings;
            job.tensor = self.index.tensors[self.plan.ple_embedding];
            job.row_bytes = try quant.ggmlRowBytes(job.tensor.ggml_type, q.ple_width);
            try job.thread.start(&PlePrefetch.entry, job);
            job.started = true;
            self.ple_prefetch_active = true;
        }

        fn beginPlePrefetch(self: *Self, token: u32, previous: [2]u32) void {
            if (!self.ple_prefetch_active) return;
            const job = &self.ple_prefetch;
            std.debug.assert(job.started and job.state.load(.acquire) == 0);
            job.rows = reference.pleRows(self.plan, token, previous);
            job.count = 0;
            for (job.rows, 0..) |row, i| {
                const slot: usize = @intCast(row % ple_cache_capacity);
                if (self.work.ple_cache_keys[slot] != row) {
                    job.misses[job.count] = i;
                    job.count += 1;
                }
            }
            if (job.count == 0) return;
            job.state.store(1, .release);
            worker.wakeAll(&job.state);
        }

        fn finishPlePrefetch(self: *Self) !void {
            const job = &self.ple_prefetch;
            if (job.state.load(.acquire) == 0) return;
            const start = if (self.host_clock) |clock| clock() else 0;
            defer if (self.host_clock) |clock| { self.stats.host_lookup_ns += clock() - start; };
            job.wait();
            defer job.state.store(0, .release);
            if (job.failure) |err| return err;
            for (job.misses[0..job.count]) |i| {
                const row = job.rows[i];
                const slot: usize = @intCast(row % ple_cache_capacity);
                @memcpy(&self.work.ple_cache_values[slot], job.decoded[i * q.ple_width ..][0..q.ple_width]);
                self.work.ple_cache_keys[slot] = row;
                self.stats.ple_prefetched += 1;
            }
        }

        fn loadPleParallel(self: *Self, scheduler: cpu.Scheduler, reads: *PleReads) !void {
            for (0..reads.rows.len * q.ple_heads) |i| {
                const row = reads.rowAt(i);
                const slot: usize = @intCast(row % ple_cache_capacity);
                if (self.work.ple_cache_keys[slot] == row) {
                    @memcpy(reads.resultAt(i), &self.work.ple_cache_values[slot]);
                    self.stats.ple_hits += 1;
                } else {
                    reads.misses[reads.count] = i;
                    reads.count += 1;
                }
            }
            if (reads.count >= 4) {
                _ = scheduler.run(scheduler.context, @min(7, reads.count - 1), &PleReads.lane, reads);
            } else {
                PleReads.lane(reads, 0, 1);
            }
            for (reads.misses[0..reads.count]) |i| {
                if (reads.errors[i]) |err| return err;
                const row = reads.rowAt(i);
                const slot: usize = @intCast(row % ple_cache_capacity);
                @memcpy(&self.work.ple_cache_values[slot], reads.resultAt(i));
                self.work.ple_cache_keys[slot] = row;
                self.stats.ple_misses += 1;
            }
            if (self.check_ple) {
                var expected: [q.ple_width]f32 = undefined;
                for (0..reads.rows.len * q.ple_heads) |i| {
                    const row = reads.rowAt(i);
                    const raw = reads.source.view(reads.tensor.file_offset + row * reads.row_bytes, reads.row_bytes, 1) orelse return error.ReadFailed;
                    try quant.dequantizeGgml(&expected, raw, reads.tensor.ggml_type);
                    if (!std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.sliceAsBytes(reads.resultAt(i)))) return error.PleReadParity;
                }
            }
        }

        fn preparePleTile(self: *Self, scheduler: cpu.Scheduler, tokens: []const u32, previous_tokens: [2]u32, decoded: *[3][q.hidden]f32) !void {
            const start = if (self.host_clock) |clock| clock() else 0;
            defer if (self.host_clock) |clock| { self.stats.host_lookup_ns += clock() - start; };
            const tensor = self.index.tensors[self.plan.ple_embedding];
            var values: [3][]f32 = undefined;
            var rows: [3][q.ple_heads]u64 = undefined;
            var previous = previous_tokens;
            for (tokens, 0..) |token, i| {
                values[i] = &decoded[i];
                rows[i] = reference.pleRows(self.plan, token, previous);
                previous[1] = previous[0];
                previous[0] = token;
            }
            var reads: PleReads = .{
                .source = self.source, .buffered = self.buffered_embeddings,
                .tensor = tensor, .row_bytes = try quant.ggmlRowBytes(tensor.ggml_type, q.ple_width),
                .rows = rows[0..tokens.len], .values = values[0..tokens.len],
            };
            try self.loadPleParallel(scheduler, &reads);
        }

        const bulk_stage_stride = (q.wide + 64 + q.hidden) * 4;

        fn publishInput(self: *Self, buffer: Buffer, bytes: usize, bulk: bool) void {
            if (bulk) {
                self.dev.toDevice(self.bulk_stage, buffer.gpu - self.bulk_stage.gpu, bytes);
            } else {
                self.dev.toDevice(buffer, 0, bytes);
            }
        }

        fn loadInput(self: *Self, token: u32, previous: [2]u32, prepared_ple: ?[]const f32, bulk: bool) !void {
            try self.tokenEmbedding(token);
            const input = self.buf(.input);
            for (0..q.streams) |stream| @memcpy(input.cpu[stream * q.hidden * 4 ..][0..q.hidden * 4], std.mem.sliceAsBytes(self.work.token_row[0..]));
            self.publishInput(input, q.wide * 4, bulk);
            try self.queueCopy(input, self.buf(.residual), q.wide * 4);
            if (bulk) {
                self.loadRope(self.bulk_stage, @intCast(self.buf(.rope).gpu - self.bulk_stage.gpu));
            } else {
                self.loadRope(self.buf(.rope), 0);
            }
            if (prepared_ple) |values| {
                if (self.check_ple) {
                    const tensor = self.index.tensors[self.plan.ple_embedding];
                    const row_bytes = try quant.ggmlRowBytes(tensor.ggml_type, q.ple_width);
                    var expected: [q.ple_width]f32 = undefined;
                    for (reference.pleRows(self.plan, token, previous), 0..) |row, i| {
                        const raw = self.source.view(tensor.file_offset + row * row_bytes, row_bytes, 1) orelse return error.ReadFailed;
                        try quant.dequantizeGgml(&expected, raw, tensor.ggml_type);
                        if (!std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.sliceAsBytes(values[i * q.ple_width ..][0..q.ple_width]))) return error.PleTileParity;
                    }
                }
                const ple_input = self.buf(.ple_input);
                @memcpy(ple_input.cpu[0 .. q.hidden * 4], std.mem.sliceAsBytes(values));
                self.publishInput(ple_input, q.hidden * 4, bulk);
                return;
            }
            const start = if (self.host_clock) |clock| clock() else 0;
            defer if (self.host_clock) |clock| { self.stats.host_lookup_ns += clock() - start; };
            const ple_tensor = self.index.tensors[self.plan.ple_embedding];
            const ple_bytes = try quant.ggmlRowBytes(ple_tensor.ggml_type, q.ple_width);
            const ple_input = self.buf(.ple_input);
            const values: []f32 = @alignCast(std.mem.bytesAsSlice(f32, ple_input.cpu[0 .. q.hidden * 4]));
            const rows = reference.pleRows(self.plan, token, previous);
            if (self.ple_scheduler) |scheduler| {
                var decoded: [q.hidden]f32 = undefined;
                var reads: PleReads = .{ .source = self.source, .buffered = self.buffered_embeddings, .tensor = ple_tensor, .row_bytes = ple_bytes, .rows = &.{rows}, .values = &.{&decoded} };
                try self.loadPleParallel(scheduler, &reads);
                @memcpy(values, &decoded);
            } else for (rows, 0..) |row, i| {
                const slot: usize = @intCast(row % ple_cache_capacity);
                const cached = &self.work.ple_cache_values[slot];
                if (self.work.ple_cache_keys[slot] == row) {
                    self.stats.ple_hits += 1;
                } else {
                    var staging: [q.ple_width * 8]u8 = undefined;
                    const raw = try embeddingRow(self.source, self.buffered_embeddings, ple_tensor.file_offset + row * ple_bytes, ple_bytes, &staging);
                    try quant.dequantizeGgml(cached, raw, ple_tensor.ggml_type);
                    self.work.ple_cache_keys[slot] = row;
                    self.stats.ple_misses += 1;
                }
                @memcpy(values[i * q.ple_width ..][0..q.ple_width], cached);
            }
            self.publishInput(ple_input, q.hidden * 4, bulk);
        }

        fn ple(self: *Self, layer: *const q.Layer, row: usize) !void {
            try self.project(layer.get(.ple_key), .ple_input, .ple_key);
            try self.project(layer.get(.ple_value), .ple_input, .ple_value);
            try self.applyPle(layer, row, self.buf(.ple_key), self.buf(.ple_value));
        }

        fn applyPle(self: *Self, layer: *const q.Layer, row: usize, key: Buffer, value: Buffer) !void {
            try self.add(.norm, .{ q.streams, 1, 1 }, &.{ key, self.w(layer.get(.ple_norm_key)), self.buf(.normalized) }, &.{@bitCast(self.plan.epsilon)});
            try self.add(.norm, .{ q.streams, 1, 1 }, &.{ self.buf(.residual), self.w(layer.get(.ple_norm_query)), self.buf(.ple_query) }, &.{@bitCast(self.plan.epsilon)});
            try self.add(.ple_gate, .{ q.streams, 1, 1 }, &.{ self.buf(.ple_query), self.buf(.normalized), value, self.buf(.ple_gated) }, &.{});
            try self.add(.norm, .{ q.streams, 1, 1 }, &.{ self.buf(.ple_gated), self.w(layer.get(.ple_norm_conv)), self.buf(.ple_normed) }, &.{@bitCast(self.plan.epsilon)});
            const bindings = [_]Buffer{ self.buf(.residual), self.buf(.ple_gated), self.buf(.ple_normed), self.w(layer.get(.ple_conv)), self.buf(.ple_history) };
            const params = [_]u32{@intCast(self.position % ops.ple_history)};
            if (row != 0) {
                const checkpoint = view(self.buf(.ple_checkpoint), (row - 1) * q.wide * 4, q.wide * 4);
                const output_bindings = bindings ++ [_]Buffer{checkpoint};
                try self.add(.ple_conv_to, ops.groups(q.wide), &output_bindings, &params);
            } else {
                try self.add(.ple_conv, ops.groups(q.wide), &bindings, &params);
            }
        }

        fn stepLayer(self: *Self, layer: *const q.Layer, state: State, i: usize, row: usize) !void {
            if (layer.ple) try self.ple(layer, row);
            try self.mix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up));
            if (layer.recurrent) {
                try self.recurrent(layer, if (row == 2) self.tentative_states[i] else state, self.nextState(i, row));
            } else try self.attention(layer, state, self.buf(.rope), true);
            try self.mixInternal(layer.get(.hc_ffn_norm), layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up), true);
            try self.feedForward(i, layer, self.buf(.mixed), self.buf(.low));
        }

        fn nextState(self: *Self, i: usize, row: usize) ?State {
            return switch (row) { 0 => null, 1 => self.tentative_states[i], 2 => self.third_states[i], else => unreachable };
        }

        fn supportsDenseTile(weight: Weight) bool {
            return weight.kind == 13 or (weight.kind == 12 and weight.rows % 16 == 0);
        }

        fn projectDenseTile(self: *Self, weight: Weight, input: Buffer, output: Buffer, comptime tokens: u32) !void {
            if (!supportsDenseTile(weight)) return error.UnsupportedDenseFormat;
            const aq = self.buf(if (tokens > 2) .draft_aq else .aq);
            const ad = self.buf(if (tokens > 2) .draft_ad else .ad);
            const sums = self.buf(if (tokens > 2) .draft_sums else .sums);
            if (aq.bytes < tokens * weight.width) return error.StagingCapacity;
            try self.add(.plain, k.quantGroups(self.dev.caps, .plain, weight.width, tokens), &.{ input, input, input, aq, ad, sums }, &k.quantParams(weight.width, self.plan.epsilon, 0, 0, 0));
            try self.quantProjectDenseTile(weight, aq, ad, sums, output, weight.rows * 4, tokens);
        }

        fn quantProjectQ5Tile(self: *Self, weight: Weight, aq: Buffer, ad: Buffer, sums: Buffer, output: Buffer, input_stride: u32, output_stride: u32, tokens: u32) !void {
            const tag: Kernel = switch (tokens) {
                2 => .q5_pair,
                3 => .q5_triple,
                dense_expert_tile => .q5_four,
                else => return error.UnsupportedDenseFormat,
            };
            try self.add(tag, iq.groups(weight.rows), &.{ weight.buffer, aq, ad, sums, self.grids[0], output }, &.{ weight.rows, weight.width / 256, input_stride / 256, output_stride / 4 });
        }

        fn quantProjectDenseTile(self: *Self, weight: Weight, aq: Buffer, ad: Buffer, sums: Buffer, output: Buffer, output_stride: u32, comptime tokens: u32) !void {
            if (weight.kind == 13) {
                try self.quantProjectQ5Tile(weight, aq, ad, sums, output, weight.width, output_stride, tokens);
                return;
            }
            const params = k.MatrixParams{
                .row_bytes = weight.width / 256 * 144,
                .blocks = weight.width / 256,
                .rows = weight.rows,
                .out_stride = output_stride,
            };
            try self.add(if (tokens == q.streams) .q4_streams else if (tokens == 3) .q4_triple else .q4_pair, k.matrixGroupsWith(q4_layout, weight.rows), &.{ weight.buffer, aq, ad, sums, output }, &params.words(.q4_k));
        }

        fn pairedMix(self: *Self, norm: u16, down: u16, up: u16, comptime count: u32) !void {
            self.lookMix(norm);
            defer self.lookMixed(norm);
            const down_weight = self.weights[down];
            if (down_weight.kind != 8 or down_weight.width != q.wide) return error.UnsupportedDenseFormat;
            const normalized = self.buf(.pair_normalized);
            const scales = self.buf(.pair_q80_scales);
            const quantized = self.buf(.draft_aq);
            const low = self.buf(.pair_inject);
            const norm_params = [_]u32{@bitCast(self.plan.epsilon)} ++ self.residualOffsets(count);
            try self.add(.norm_q80_tile, .{ q.streams, count, 1 }, &.{ self.residual_arena, self.w(norm), normalized, quantized, scales }, &norm_params);
            try self.add(if (count == 3) .q80_triple else .q80_pair, .{down_weight.rows, 1, 1}, &.{ down_weight.buffer, quantized, scales, low }, &.{ q.wide / 1024, down_weight.rows });
            const gates = self.buf(.pair_gates);
            const aq = self.buf(.aq);
            const ad = self.buf(.ad);
            const sums = self.buf(.sums);
            const up_weight = self.weights[up];
            if (up_weight.kind == 12 and down_weight.rows == q.rank + q.streams) {
                try self.add(.low_quant, .{1, count, 1}, &.{ low, aq, ad, sums }, &.{});
                if (self.fused_hc_active and up_weight.width == q.rank and up_weight.rows == q.wide) return self.fusedHcMix(up_weight,normalized,self.buf(.pair_mixed),count);
                const params = k.MatrixParams{ .row_bytes = up_weight.width / 256 * 144, .blocks = up_weight.width / 256, .rows = up_weight.rows, .out_stride = up_weight.rows * 4 };
                try self.add(if (count == 3) .q4_triple else .q4_pair, k.matrixGroupsWith(q4_layout, up_weight.rows), &.{ up_weight.buffer, aq, ad, sums, gates }, &params.words(.q4_k));
            } else if (up_weight.kind == 8 and down_weight.rows == q.rank) {
                const layout = k.Layout{ .lanes = 4, .threads = 128 };
                var low_groups = ops.groups(q.rank);
                low_groups[1] = count;
                try self.add(.low, low_groups, &.{low}, &.{});
                try self.add(.q80_quant, k.q80Groups(q.rank, count), &.{ low, aq, ad }, &.{ q.rank, q.rank / 32, 0 });
                const params = k.MatrixParams{ .row_bytes = up_weight.width / 32 * 34, .blocks = up_weight.width / 32, .rows = up_weight.rows, .out_stride = up_weight.rows * 4 };
                try self.add(if (count == 3) .q80_raw_triple else .q80_raw_pair, k.matrixGroupsWith(layout, up_weight.rows), &.{ up_weight.buffer, aq, ad, sums, gates }, &params.words(.q8_0));
            } else return error.UnsupportedDenseFormat;
            var groups = ops.groups(q.hidden);
            groups[1] = count;
            try self.add(.mix, groups, &.{ normalized, gates, self.buf(.pair_mixed) }, &.{});
        }

        /// Share the HC and recurrent projection weights across target
        /// rows, with causal PLE and recurrent updates in token order.
        fn pairedRecurrentLayer(self: *Self, layer: *const q.Layer, i: usize, position: usize, comptime count: u32) !void {
            const input_bytes = q.hidden * 4;
            const qkv_bytes = (q.gdn_qkv + q.gdn_inner) * 4;
            const coeff_bytes = q.gdn_value_heads * 8;
            const attention_bytes = q.gdn_inner * 4;
            const mixed = self.buf(.pair_mixed);
            const injection = self.buf(.pair_inject);
            const qkv = self.buf(.pair_qkv);
            const coefficients = self.buf(.pair_coeff);
            const attention_output = self.buf(.pair_attention);
            const blocks = self.buf(.pair_blocks);
            if (layer.ple) {
                for (0..count) |row| {
                    self.position = position + row;
                    self.selectRow(row);
                    try self.ple(layer, row);
                    }
            }
            self.selectRow(0);
            try self.pairedMix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up), count);
            const coeff_weight = self.weights[layer.get(.beta_alpha)];
            if (coeff_weight.kind == 8 and coeff_weight.width == q.hidden) {
                const aq = self.buf(.aq);
                const scales = self.buf(.ad);
                try self.add(.q80_quant, k.q80Groups(q.hidden, count), &.{mixed, aq, scales}, &.{q.hidden, q.hidden / 32, 0});
                try self.add(if (count == 3) .q80_triple else .q80_pair, .{coeff_weight.rows, 1, 1},
                    &.{coeff_weight.buffer, aq, scales, coefficients}, &.{q.hidden / 1024, coeff_weight.rows});
            } else if (coeff_weight.kind == 0 or coeff_weight.kind == 30) {
                try self.projectFloatRows(coeff_weight, mixed, coefficients, count, count);
            } else {
                for (0..count) |row| try self.projectWeight(coeff_weight, view(mixed, row * input_bytes, input_bytes), view(coefficients, row * coeff_bytes, coeff_bytes));
            }
            try self.projectDenseTile(self.weights[layer.get(.qkv_gate)], mixed, qkv, count);
            if (self.dev.caps.shared_bytes >= mixers.gdn_batch_shared_bytes) {
                try self.recurrentTile(layer, i, qkv, coefficients, attention_output, count);
            } else {
                for (0..count) |row| {
                    try self.recurrentMix(layer, if (row == 2) self.tentative_states[i] else self.states[i], self.nextState(i, row),
                        view(qkv, row * qkv_bytes, qkv_bytes), view(coefficients, row * coeff_bytes, coeff_bytes),
                        view(attention_output, row * attention_bytes, attention_bytes));
                }
            }
            try self.projectDenseTile(self.weights[layer.get(.ssm_out)], attention_output, blocks, count);
            try self.combineRows(injection, blocks, count);
            try self.pairedMix(layer.get(.hc_ffn_norm), layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up), count);
            try self.pairedFeedForward(i, layer, mixed, injection, count, null, null);
            self.position = position + count - 1;
        }

        /// Project the target attention rows together, then read the shared
        /// KV cache in causal order so tentative tokens cannot affect earlier rows.
        fn pairedAttentionLayer(self: *Self, layer: *const q.Layer, i: usize, state: State, position: usize, comptime count: u32) !void {
            const query_bytes = 2 * q.attention_heads * q.head_size * 4;
            const kv_bytes = kv_width * 4;
            const qkv_bytes = query_bytes + 2 * kv_bytes;
            const mixed = self.buf(.pair_mixed);
            const injection = self.buf(.pair_inject);
            const qkv = self.buf(.pair_qkv);
            const attention_output = self.buf(.pair_attention);
            const blocks = self.buf(.pair_blocks);
            if (layer.ple) {
                for (0..count) |row| {
                    self.position = position + row;
                    self.selectRow(row);
                    try self.ple(layer, row);
                }
            }
            self.selectRow(0);
            try self.pairedMix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up), count);
            const q_weight = self.weights[layer.get(.attn_q)];
            const k_weight = self.weights[layer.get(.attn_k)];
            const v_weight = self.weights[layer.get(.attn_v)];
            const qk = joinWeights(q_weight, k_weight);
            if (if (qk) |joined| joinWeights(joined, v_weight) else null) |all| {
                try self.projectDenseTile(all, mixed, qkv, count);
            } else {
                const aq = self.buf(.aq);
                const ad = self.buf(.ad);
                const sums = self.buf(.sums);
                try self.add(.plain, k.quantGroups(self.dev.caps, .plain, q.hidden, count), &.{ mixed, mixed, mixed, aq, ad, sums }, &k.quantParams(q.hidden, self.plan.epsilon, 0, 0, 0));
                for ([_]Weight{ q_weight, k_weight, v_weight }, [_]u32{ 0, query_bytes, query_bytes + kv_bytes }) |weight, offset| {
                    try self.quantProjectDenseTile(weight, aq, ad, sums, view(qkv, offset, qkv.bytes - offset), qkv_bytes, count);
                }
            }
            try self.attendProjected(layer, state, position, mixed, qkv, attention_output, false, null, count);
            try self.projectDenseTile(self.weights[layer.get(.attn_out)], attention_output, blocks, count);
            try self.combineRows(injection, blocks, count);
            try self.pairedMix(layer.get(.hc_ffn_norm), layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up), count);
            try self.pairedFeedForward(i, layer, mixed, injection, count, null, null);
            self.position = position + count - 1;
        }

        fn attendProjected(self: *Self, layer: *const q.Layer, state: State, position: usize, mixed: Buffer, qkv: Buffer, attention_output: Buffer, index_ready: bool, prepared_queries: ?Buffer, comptime count: u32) !void {
            const query_bytes = 2 * q.attention_heads * q.head_size * 4;
            const kv_bytes = kv_width * 4;
            const qkv_bytes = query_bytes + 2 * kv_bytes;
            const attention_bytes = q.attention_heads * q.head_size * 4;
            const visible: u32 = @intCast(position + count);
            const pools = visible / qsa.pool_width;
            if (prepared_queries == null and !index_ready and try self.attendTile(layer, state, position, mixed, qkv, attention_output, count)) return;
            const was_block = self.look.in_block;
            self.look.in_block = was_block or index_ready or prepared_queries != null;
            defer self.look.in_block = was_block;
            const share_gather = self.batched_attention and state.kv_scales.gpu != 0 and pools <= qsa.selected_pools;
            if (!share_gather or prepared_queries == null) for (0..count) |row| {
                self.position = position + row;
                self.selectRow(row);
                const projected = view(qkv, row * qkv_bytes, qkv_bytes);
                const input = view(mixed, row * q.hidden * 4, q.hidden * 4);
                if (prepared_queries) |queries| {
                    try self.evaluateAttention(layer, state, self.buf(.rope), input, projected,
                        view(queries, row * attention_bytes, attention_bytes), view(attention_output, row * attention_bytes, attention_bytes));
                } else if (share_gather) {
                    const query = view(self.buf(.query), row * attention_bytes, attention_bytes);
                    try self.prepareAttention(layer, state, self.buf(.rope), input, projected, view(projected, query_bytes, kv_bytes),
                        view(projected, query_bytes + kv_bytes, kv_bytes), query, true, index_ready);
                } else {
                    try self.attentionValues(layer, state, self.buf(.rope), input, projected, view(projected, query_bytes, kv_bytes),
                        view(projected, query_bytes + kv_bytes, kv_bytes), view(attention_output, row * attention_bytes, attention_bytes), true, index_ready);
                }
            };
            if (share_gather) {
                // All pools fit. Unpack the tile's shared keys and values once.
                // Each softmax still sees only its query's causal prefix.
                const mirror_stride = self.mirrorStride(state, visible);
                if (mirror_stride == 0) try self.gatherAttention(state, false, pools, visible);
                const cache = if (mirror_stride != 0) state.prefix_kv else self.buf(.kv_compact);
                const stride = if (mirror_stride != 0) mirror_stride else qsa.selected_capacity;
                const scores = self.buf(.scores);
                const score_bytes = q.attention_heads * stride * 4;
                const groups = .{ (visible + qsa.score_rows - 1) / qsa.score_rows, q.kv_heads, 1 };
                try self.add(if (count == 3) .qsa_attn_triple else .qsa_attn_pair, groups, &.{ prepared_queries orelse self.buf(.query), cache, scores }, &.{ stride, visible - 1, 0 });
                for (0..count) |row| {
                    const projected = view(qkv, row * qkv_bytes, qkv_bytes);
                    try self.finishAttention(view(scores, row * score_bytes, score_bytes), cache, projected, view(attention_output, row * attention_bytes, attention_bytes), stride, @intCast(position + row + 1), row, position + row + 1);
                }
            }
        }

        /// A decode tile's attention with its rows side by side, once each
        /// selects its keys by the index: every row's key, value and index
        /// key are stored first (a row reads only those up to its own), then
        /// each step runs for all rows at once. False: not such a tile, and
        /// nothing queued.
        fn attendTile(self: *Self, layer: *const q.Layer, state: State, position: usize, mixed: Buffer, qkv: Buffer, attention_output: Buffer, comptime count: u32) !bool {
            const query_bytes = 2 * q.attention_heads * q.head_size * 4;
            const kv_bytes = kv_width * 4;
            const qkv_bytes = query_bytes + 2 * kv_bytes;
            const attention_bytes = q.attention_heads * q.head_size * 4;
            const width = 2 * kv_width;
            const scale_bytes = width / 32 * 4;
            const token_bytes = aligned(width * 4);
            const index_q = self.weights[layer.get(.index_q)];
            const index_k = self.weights[layer.get(.index_k)];
            const key_bytes = q.indexer_width * 4;
            const workspace = self.bulkBuf(.hc);
            const query = self.buf(.query);
            const raw_bytes = aligned(count * @as(u64, index_q.rows) * 4);
            const used = count * token_bytes + raw_bytes;
            if (!self.tile_attention or !self.batched_attention or !self.compact_cache or state.kv_scales.gpu == 0 or self.mirror_active or
                (position + 1) / qsa.pool_width <= qsa.selected_pools or
                (index_q.kind != 0 and index_q.kind != 30) or (index_k.kind != 0 and index_k.kind != 30) or
                query.bytes < count * attention_bytes or workspace.bytes < used + self.sparseRowBytes(index_q, position + count)) return false;
            const epsilon: u32 = @bitCast(self.plan.epsilon);
            var ropes: [count]Buffer = undefined;
            for (&ropes, 0..) |*rope, row| {
                self.selectRow(row);
                rope.* = self.buf(.rope);
            }
            self.selectRow(0);
            for (ropes, 0..) |rope, row| {
                const projected = view(qkv, row * qkv_bytes, qkv_bytes);
                try self.add(.prepare, .{ q.attention_heads + q.kv_heads, 1, 1 }, &.{
                    projected, view(projected, query_bytes, kv_bytes), view(projected, query_bytes + kv_bytes, kv_bytes),
                    self.w(layer.get(.attn_q_norm)), self.w(layer.get(.attn_k_norm)), rope,
                    view(query, row * attention_bytes, attention_bytes), view(workspace, row * token_bytes, token_bytes),
                }, &.{ 1, 0, epsilon });
            }
            // One index projection for the tile, unless its ring slots wrap.
            const ring = qsa.raw_pool_slots * qsa.pool_width;
            const slot = position % ring;
            if (slot + count <= ring) {
                try self.projectFloatRows(index_k, mixed, view(state.index_keys, slot * key_bytes, count * key_bytes), count, count);
            } else for (0..count) |row| {
                try self.projectWeight(index_k, view(mixed, row * q.hidden * 4, q.hidden * 4), view(state.index_keys, ((position + row) % ring) * key_bytes, key_bytes));
            }
            const raw = view(workspace, count * token_bytes, raw_bytes);
            try self.projectFloatRows(index_q, mixed, raw, count, count);
            for (0..count) |row| {
                const at = position + row;
                const cold = at >= self.kv_hot;
                const stored = if (cold) at - self.kv_hot else at;
                try self.add(.q80_quant, k.q80Groups(width, 1), &.{
                    view(workspace, row * token_bytes, token_bytes),
                    view(if (cold) state.host_kv else state.kv, stored * width, width),
                    view(if (cold) state.host_kv_scales else state.kv_scales, stored * scale_bytes, scale_bytes),
                }, &.{ width, width / 32, 0 });
            }
            for (0..count) |row| {
                const visible: u32 = @intCast(position + row + 1);
                if (visible % qsa.pool_width != 0) continue;
                const pool = visible / qsa.pool_width - 1;
                const pool_bytes = qsa.pool_width * key_bytes;
                try self.add(.qsa_pool, .{ 1, 1, 1 }, &.{ view(state.index_keys, (pool % qsa.raw_pool_slots) * pool_bytes, pool_bytes),
                    self.w(layer.get(.index_k_norm)), self.buf(.index_rope), state.index_pools }, &.{ pool, epsilon });
            }
            try self.attendSparseRows(layer, state, position, 0, count, raw, &ropes, query, qkv, attention_output, qkv_bytes, view(workspace, used, workspace.bytes - used));
            return true;
        }

        fn targetHead(self: *Self) !void {
            try self.mix(self.plan.head_norm, self.plan.head_down, self.plan.head_up);
            try self.project(self.plan.output, .mixed, .logits);
            try self.lookLogits(self.buf(.logits), 1);
        }

        pub fn step(self: *Self, token: u32, output: bool) !u32 {
            if (self.position >= self.context or token >= q.vocabulary) return error.ContextCapacity;
            try self.loadInput(token, self.previous, null, false);
            for (self.plan.layers[0..q.trunk_layers], self.states, 0..) |*layer, state, i| {
                self.lookAt(i, .lookup);
                try self.stepLayer(layer, state, i, 0);
                try self.lookLayer(i, layer, 1);
            }
            self.lookAt(Look.head, .mix_in);
            self.position += 1;
            self.previous[1] = self.previous[0];
            self.previous[0] = token;
            if (!output) { try self.flush(); return 0; }
            try self.targetHead();
            return self.argmax();
        }

        fn swapRow(self: *Self, row: usize) void {
            std.debug.assert(row > 0 and row < row_slots.len);
            for (row_slots[0], row_slots[row]) |a, b| {
                std.mem.swap(Buffer, &self.scratch[@intFromEnum(a)], &self.scratch[@intFromEnum(b)]);
            }
        }

        const row_slots = [3][4]Scratch{
            .{ .input, .rope, .ple_input, .residual },
            .{ .pair_input, .pair_rope, .pair_ple_input, .pair_residual },
            .{ .third_input, .third_rope, .third_ple_input, .third_residual },
        };

        fn bulkResidual(self: *Self, row: usize) Buffer {
            return view(self.residual_arena, (3 + row) * q.wide * 4, q.wide * 4);
        }

        fn bulkBuf(self: *Self, tag: BulkScratch) Buffer {
            return self.bulk_scratch[@intFromEnum(tag)];
        }

        fn bulkHcGates(self: *Self) Buffer {
            const bytes = self.bulk_rows * q.wide * 4;
            return view(self.bulkBuf(.hc), bytes, bytes);
        }

        fn quantizeBulkRows(self: *Self, width: u32, input: Buffer) !void {
            const aq = self.bulkBuf(.aq);
            const ad = self.bulkBuf(.ad);
            const sums = self.bulkBuf(.sums);
            if (aq.bytes < self.bulk_rows * width) return error.StagingCapacity;
            try self.add(.plain, k.quantGroups(self.dev.caps, .plain, width, self.bulk_rows), &.{ input, input, input, aq, ad, sums }, &k.quantParams(width, self.plan.epsilon, 0, 0, 0));
        }

        fn projectBulkQ4(self: *Self, weight: Weight, input: Buffer, output: Buffer) !void {
            if (weight.kind != 12 or weight.rows % 16 != 0) return error.UnsupportedDenseFormat;
            if (try self.projectTensor(weight, input, output, weight.rows, true)) return;
            try self.quantizeBulkRows(weight.width, input);
            try self.projectBulkQ4Quantized(weight, output);
        }

        fn tensorGrid(self: *const Self, weight: Weight, tokens: u32) ?[3]u32 {
            if (!self.prompt_tensor_active or weight.width % 256 != 0) return null;
            return switch (weight.kind) {
                12 => tensor_q4_shape.grid(weight.rows, tokens),
                13 => tensor_q5_shape.grid(weight.rows, tokens),
                else => null,
            };
        }

        /// A dense product of packed activations; the caller checked the grid.
        fn addTensor(self: *Self, weight: Weight, packed_input: Buffer, output: Buffer, stride: u32, tokens: u32) !void {
            try self.add(if (weight.kind == 12) .tensor_q4 else .tensor_q5, self.tensorGrid(weight, tokens).?,
                &.{ weight.buffer, packed_input, output }, &.{ weight.width / 256, stride });
        }

        /// Project a chunk's f32 rows on the tensor cores, if they take the
        /// weight's shape. `round`: the packed activations are not there yet.
        fn projectTensor(self: *Self, weight: Weight, input: Buffer, output: Buffer, stride: u32, round: bool) !bool {
            const packed_input = self.bulkBuf(.aq);
            if (!self.tensor_parts.dense or self.tensorGrid(weight, self.bulk_rows) == null or packed_input.bytes < @as(u64, self.bulk_rows) * weight.width * 2) return false;
            if (round) try self.add(.tensor_round, .{ weight.width / 256, self.bulk_rows, 1 }, &.{ input, packed_input }, &.{ weight.width / 256, weight.width * 4 });
            try self.addTensor(weight, packed_input, output, stride, self.bulk_rows);
            return true;
        }

        /// A chunk's Q8_0 product; `space` holds the packed activations.
        fn projectBulkQ80(self: *Self, weight: Weight, aq: Buffer, scales: Buffer, output: Buffer, space: Buffer) !void {
            const grid = tc.q8Grid(weight.rows, self.bulk_rows, tensor_q8_panels);
            const bytes = @as(u64, self.bulk_rows) * weight.width * 2;
            if (!self.prompt_tensor_active or !self.tensor_parts.q80 or grid == null or space.bytes < bytes) return self.add(.bulk_q80_panels, .{ weight.rows, self.bulk_rows / bulk_panel_tokens, 1 },
                &.{ weight.buffer, aq, scales, output }, &.{ weight.width / 1024, weight.rows });
            const packed_input = view(space, 0, bytes);
            try self.add(.tensor_pack_q8, .{ weight.width / 256, self.bulk_rows, 1 }, &.{ aq, scales, packed_input }, &.{weight.width / 256});
            try self.add(.tensor_q8, grid.?, &.{ weight.buffer, packed_input, output }, &.{ weight.width / 1024, weight.rows, weight.rows });
        }

        /// Whole row blocks go to the blocked kernel, other shapes to the
        /// one-row panels. Both take these bindings and write these bits.
        fn addQ4Panels(self: *Self, groups: [3]u32, tokens: u32, bindings: []const Buffer, params: k.MatrixParams) !void {
            if (self.prompt_panels_active) if (q4_block.grid(params.rows, tokens)) |grid|
                return self.add(.bulk_q4_blocked, grid, bindings, &params.words(.q4_k));
            try self.add(.bulk_q4_panels, groups, bindings, &params.words(.q4_k));
        }

        fn addQ5Panels(self: *Self, tokens: u32, bindings: []const Buffer, params: []const u32) !void {
            if (self.prompt_panels_active) if (q5_block.grid(params[0], tokens)) |grid|
                return self.add(.bulk_q5_blocked, grid, bindings, params);
            try self.add(.bulk_q5_panels, .{ iq.groups(params[0])[0], tokens / dense_expert_tile, 1 }, bindings, params);
        }

        fn projectBulkQ5Quantized(self: *Self, weight: Weight, output: Buffer, stride: u32) !void {
            if (weight.kind != 13 or weight.width % 256 != 0) return error.UnsupportedDenseFormat;
            try self.addQ5Panels(self.bulk_rows, &.{weight.buffer, self.bulkBuf(.aq), self.bulkBuf(.ad), self.bulkBuf(.sums), self.grids[0], output},
                &.{weight.rows, weight.width / 256, weight.width / 256, stride / 4});
        }

        fn projectBulkQ4Quantized(self: *Self, weight: Weight, output: Buffer) !void {
            const aq = self.bulkBuf(.aq);
            const ad = self.bulkBuf(.ad);
            const sums = self.bulkBuf(.sums);
            const params = k.MatrixParams{
                .row_bytes = weight.width / 256 * 144,
                .blocks = weight.width / 256,
                .rows = weight.rows,
                .out_stride = weight.rows * 4,
            };
            if (self.programs[@intFromEnum(Kernel.bulk_q4_mma)] != null) {
                const transposed = self.bulkBuf(.aq_transposed);
                const words = weight.width * self.bulk_rows / 4;
                try self.add(.bulk_q4_transpose, .{ (words + 127) / 128, 1, 1 }, &.{ aq, transposed }, &.{words});
                const groups = .{ (self.bulk_rows + mma.exact_dual_tokens - 1) / mma.exact_dual_tokens, (weight.rows + mma.exact_dual_rows - 1) / mma.exact_dual_rows, 1 };
                return self.add(.bulk_q4_mma, groups, &.{ weight.buffer, transposed, ad, sums, output }, &.{ weight.rows, params.blocks, self.bulk_rows });
            }
            const groups = .{ self.bulk_rows / bulk_panel_tokens, k.matrixGroupsWith(q4_layout, weight.rows)[0], 1 };
            try self.addQ4Panels(groups, self.bulk_rows, &.{ weight.buffer, aq, ad, sums, output }, params);
        }

        fn bulkMix(self: *Self, norm: u16, down: u16, up: u16) !void {
            try self.bulkMixFrom(norm, down, up, view(self.residual_arena, 3 * q.wide * 4, self.bulk_rows * q.wide * 4));
        }

        fn bulkMixFrom(self: *Self, norm: u16, down: u16, up: u16, residuals: Buffer) !void {
            self.lookMix(norm);
            defer self.lookMixed(norm);
            const down_weight = self.weights[down];
            const up_weight = self.weights[up];
            const stream_bytes = self.bulk_rows * q.wide * 4;
            const storage = self.bulkBuf(.hc);
            const normalized = view(storage, 0, stream_bytes);
            const scales = self.bulkBuf(.q80_scales);
            const injection = self.bulkBuf(.inject);
            const gates = self.bulkHcGates();
            const aq = self.bulkBuf(.aq);
            const ad = self.bulkBuf(.ad);
            const sums = self.bulkBuf(.sums);
            const epsilon = [_]u32{@bitCast(self.plan.epsilon)};
            if (down_weight.kind == 8) {
                try self.add(.bulk_norm_q80, .{ q.streams, self.bulk_rows, 1 }, &.{residuals,self.w(norm),normalized,aq,scales}, &epsilon);
                try self.projectBulkQ80(down_weight, aq, scales, injection, gates);
            } else {
                try self.add(.bulk_draft_norm, .{q.streams,self.bulk_rows,1}, &.{residuals,self.w(norm),normalized}, &epsilon);
                try self.quantizeBulkRows(q.wide, normalized);
                const layout: k.Layout = .{.lanes=4,.threads=128};
                const params = k.MatrixParams{.rows=down_weight.rows,.blocks=q.wide/256,.row_bytes=q.wide/256*144,.out_stride=down_weight.rows*4};
                try self.add(.bulk_draft_q4_raw, .{self.bulk_rows/bulk_panel_tokens,k.matrixGroupsWith(layout,down_weight.rows)[0],1},
                    &.{down_weight.buffer,aq,ad,sums,injection}, &params.words(.q4_k));
            }
            try self.add(.low_quant, .{ 1, self.bulk_rows, 1 }, &.{ injection, aq, ad, sums }, &.{});
            if (self.tensor_parts.dense and self.tensorGrid(up_weight, self.bulk_rows) != null) {
                const bytes = @as(u64, self.bulk_rows) * up_weight.width;
                const packed_input = view(aq, bytes, bytes * 2);
                try self.add(.tensor_pack, .{ up_weight.width / 256, self.bulk_rows, 1 }, &.{ aq, ad, packed_input }, &.{up_weight.width / 256});
                try self.addTensor(up_weight, packed_input, gates, up_weight.rows, self.bulk_rows);
            } else try self.projectBulkQ4Quantized(up_weight, gates);
            var groups = ops.groups(q.hidden);
            groups[1] = self.bulk_rows;
            try self.add(.mix, groups, &.{ normalized, gates, self.bulkBuf(.mixed) }, &.{});
        }

        fn supportsBulkMix(self: *Self, down: u16, up: u16) bool {
            const a = self.weights[down];
            const b = self.weights[up];
            return a.kind == 8 and a.width == q.wide and a.rows == q.rank + q.streams and
                b.kind == 12 and b.width == q.rank and b.rows == q.wide;
        }

        fn supportsBulkRecurrent(self: *Self, layer: *const q.Layer) bool {
            return self.bulk_projections and layer.recurrent and self.dev.caps.shared_bytes >= mixers.gdn_batch_shared_bytes and
                self.weights[layer.get(.hc_attn_down_inject)].kind == 8 and self.weights[layer.get(.hc_ffn_down_inject)].kind == 8 and
                self.weights[layer.get(.hc_attn_up)].kind == 12 and self.weights[layer.get(.hc_ffn_up)].kind == 12 and
                self.weights[layer.get(.qkv_gate)].kind == 12 and self.weights[layer.get(.qkv_gate)].rows % 16 == 0 and
                self.weights[layer.get(.ssm_out)].kind == 12 and self.weights[layer.get(.ssm_out)].rows % 16 == 0;
        }

        /// Preserve the recurrent token order while projecting the complete
        /// prompt chunk in eight-row weight-sharing panels.
        /// Inputs are stable in the caller-owned prompt stage until the
        /// chunk completes. Share each PLE projection weight over eight
        /// tokens, then preserve convolution order and checkpoints.
        fn bulkPle(self: *Self, layer: *const q.Layer, position: usize) !bool {
            if (!layer.ple or !self.bulk_ple_active) return false;
            const key = self.weights[layer.get(.ple_key)];
            const value = self.weights[layer.get(.ple_value)];
            if ((key.kind != 0 and key.kind != 30) or (value.kind != 0 and value.kind != 30)) return false;
            const stride = (q.wide + q.hidden) * 4;
            const output = self.bulkBuf(.qkv);
            const offset = (q.wide + 64) * 4;
            // The stage is host memory and every row group reads all of it.
            // One copy into the HC workspace, idle until the layer's first
            // mix, keeps those reads off the PCIe bus.
            const stage_bytes = self.bulk_rows * bulk_stage_stride;
            const input = if (self.prompt_panels_active and self.bulkBuf(.hc).bytes >= stage_bytes) local: {
                const copied = view(self.bulkBuf(.hc), 0, stage_bytes);
                try self.queueCopy(view(self.bulk_stage, 0, stage_bytes), copied, stage_bytes);
                break :local view(copied, offset, stage_bytes - offset);
            } else view(self.bulk_stage, offset, self.bulk_stage.bytes - offset);
            for ([_]Weight{key,value}, [_]u32{0,q.wide*4}) |weight, out_offset| {
                const groups = .{ops.floatMatrixGroups(weight.rows)[0],self.bulk_rows/8,1};
                try self.add(if (weight.kind == 30) .bulk_ple_bf16 else .bulk_ple_f32,groups,
                    &.{weight.buffer,input,view(output,out_offset,output.bytes-out_offset)},
                    &.{weight.rows,weight.width,bulk_stage_stride/4,stride/4});
            }
            for (0..(self.bulk_live + 2) / 3) |tile| {
                const start = tile * 3;
                self.bindBulkTile(start);
                const live = @min(3, self.bulk_live - start);
                for (0..live) |row| {
                    const base = (start + row) * stride;
                    self.position = position + start + row;
                    self.selectRow(row);
                    try self.applyPle(layer,row,view(output,base,q.wide*4),view(output,base+q.wide*4,q.hidden*4));
                }
                for (1..live) |row| try self.recordPleSlot(position + start + row, row);
            }
            self.selectRow(0);
            self.stats.bulk_ple_layers += 1;
            return true;
        }

        fn bulkRecurrentLayer(self: *Self, layer: *const q.Layer, i: usize, position: usize) !void {
            const hidden_bytes = q.hidden * 4;
            const inject_bytes = (q.rank + q.streams) * 4;
            const qkv_bytes = (q.gdn_qkv + q.gdn_inner) * 4;
            const coeff_bytes = q.gdn_value_heads * 8;
            const attention_bytes = q.gdn_inner * 4;
            const mixed = self.bulkBuf(.mixed);
            const injection = self.bulkBuf(.inject);
            const qkv = self.bulkBuf(.qkv);
            const coefficients = self.bulkBuf(.coeff);
            const attended = self.bulkBuf(.attention);
            const blocks = self.bulkBuf(.blocks);
            const bulk_attn_mix = self.bulk_hc and self.supportsBulkMix(layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up));
            const bulk_ffn_mix = self.bulk_hc and self.supportsBulkMix(layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up));
            const ple_batched = try self.bulkPle(layer, position);
            for (0..self.bulk_rows / 3) |tile| {
                const start = tile * 3;
                self.bindBulkTile(start);
                if (layer.ple and !ple_batched) {
                    for (0..3) |row| {
                        self.position = position + start + row;
                        self.selectRow(row);
                        try self.ple(layer, row);
                    }
                    try self.recordPleSlot(position + start + 1, 1);
                    try self.recordPleSlot(position + start + 2, 2);
                }
                if (!bulk_attn_mix) {
                    self.selectRow(0);
                    try self.pairedMix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up), 3);
                    try self.queueCopy(self.buf(.pair_mixed), view(mixed, start * hidden_bytes, 3 * hidden_bytes), 3 * hidden_bytes);
                    try self.queueCopy(self.buf(.pair_inject), view(injection, start * inject_bytes, 3 * inject_bytes), 3 * inject_bytes);
                }
            }
            self.selectRow(0);
            if (bulk_attn_mix) try self.bulkMix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up));
            const coeff_weight = self.weights[layer.get(.beta_alpha)];
            if (self.bulk_hc and coeff_weight.kind == 8 and coeff_weight.width == q.hidden) {
                const aq = self.bulkBuf(.aq);
                const scales = self.bulkBuf(.q80_scales);
                try self.add(.q80_quant, k.q80Groups(q.hidden, self.bulk_rows), &.{mixed, aq, scales}, &.{q.hidden, q.hidden / 32, 0});
                const used = @as(u64, self.bulk_rows) * q.hidden;
                try self.projectBulkQ80(coeff_weight, aq, scales, coefficients, view(aq, used, aq.bytes - used));
            } else if (coeff_weight.kind == 0 or coeff_weight.kind == 30) {
                try self.projectFloatRows(coeff_weight, mixed, coefficients, self.bulk_rows, 3);
            } else {
                for (0..self.bulk_rows) |row| try self.projectWeight(coeff_weight, view(mixed, row * hidden_bytes, hidden_bytes), view(coefficients, row * coeff_bytes, coeff_bytes));
            }
            try self.projectBulkQ4(self.weights[layer.get(.qkv_gate)], mixed, qkv);
            if (self.bulk_hc) {
                // Every prompt row is known. Keep the live state in the
                // workgroup through the chunk and store it once at the end.
                try self.recurrentBulk(layer, self.states[i], qkv, coefficients, attended);
            } else {
                for (0..self.bulk_rows / 3) |tile| {
                    const start = tile * 3;
                    try self.recurrentTile(layer, i, view(qkv, start * qkv_bytes, 3 * qkv_bytes),
                        view(coefficients, start * coeff_bytes, 3 * coeff_bytes), view(attended, start * attention_bytes, 3 * attention_bytes), 3);
                    std.mem.swap(State, &self.states[i], &self.third_states[i]);
                }
            }
            try self.projectBulkQ4(self.weights[layer.get(.ssm_out)], attended, blocks);
            if (bulk_ffn_mix) {
                try self.combineKnownRows(injection, blocks);
                return self.finishBulkFFN(i, layer, mixed, injection, position);
            }
            for (0..self.bulk_rows / 3) |tile| {
                const start = tile * 3;
                self.bindBulkTile(start);
                self.position = position + start + 2;
                try self.combineRows(view(injection, start * inject_bytes, 3 * inject_bytes), view(blocks, start * hidden_bytes, 3 * hidden_bytes), 3);
                try self.pairedMix(layer.get(.hc_ffn_norm), layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up), 3);
                try self.pairedFeedForward(i, layer, self.buf(.pair_mixed), self.buf(.pair_inject), 3, null, null);
            }
        }

        fn combineKnownRows(self: *Self, injection: Buffer, blocks: Buffer) !void {
            const residuals = view(self.residual_arena, 3 * q.wide * 4, self.bulk_rows * q.wide * 4);
            try self.add(.combine_panels, .{ops.groups(q.wide)[0], self.bulk_rows, 1}, &.{residuals, injection, blocks}, &.{});
        }

        fn finishBulkFFN(self: *Self, i: usize, layer: *const q.Layer, mixed: Buffer, injection: Buffer, position: usize) !void {
            const hidden_bytes = q.hidden * 4;
            const inject_bytes = (q.rank + q.streams) * 4;
            try self.bulkMix(layer.get(.hc_ffn_norm), layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up));
            const gate = self.index.tensors[layer.get(.expert_gate)].ggml_type;
            const down = self.index.tensors[layer.get(.expert_down)].ggml_type;
            if (try self.tensorFeedForward(i, layer, mixed, injection, position)) return;
            if (self.expert_tile >= resident_expert_tile and lowFormat(gate) != null and lowFormat(down) != null) {
                if (try self.stageExpertLayer(i, layer, mixed)) |staged| {
                    if (self.expert_tile >= extended_resident_expert_tile and self.bulk_rows % extended_resident_expert_tile == 0) {
                        return self.bulkExpertFeedForward(i, layer, mixed, injection, position, extended_resident_expert_tile, &staged);
                    }
                    if (self.expert_tile >= long_resident_expert_tile and self.bulk_rows % long_resident_expert_tile == 0) {
                        return self.bulkExpertFeedForward(i, layer, mixed, injection, position, long_resident_expert_tile, &staged);
                    }
                    if (self.expert_tile >= wide_resident_expert_tile and self.bulk_rows % wide_resident_expert_tile == 0) {
                        return self.bulkExpertFeedForward(i, layer, mixed, injection, position, wide_resident_expert_tile, &staged);
                    }
                    return self.bulkExpertFeedForward(i, layer, mixed, injection, position, resident_expert_tile, &staged);
                }
            }
            if (self.expert_tile >= extended_resident_expert_tile and self.bulk_rows % extended_resident_expert_tile == 0 and
                self.cache[i].backing.gpu == 0 and supportsExpertTile(&self.cache[i], gate, down, extended_resident_expert_tile)) {
                return self.bulkExpertFeedForward(i, layer, mixed, injection, position, extended_resident_expert_tile, null);
            }
            if (self.expert_tile >= long_resident_expert_tile and self.bulk_rows % long_resident_expert_tile == 0 and
                self.cache[i].backing.gpu == 0 and supportsExpertTile(&self.cache[i], gate, down, long_resident_expert_tile)) {
                return self.bulkExpertFeedForward(i, layer, mixed, injection, position, long_resident_expert_tile, null);
            }
            if (self.expert_tile >= wide_resident_expert_tile and self.bulk_rows % wide_resident_expert_tile == 0 and
                self.cache[i].backing.gpu == 0 and supportsExpertTile(&self.cache[i], gate, down, wide_resident_expert_tile)) {
                return self.bulkExpertFeedForward(i, layer, mixed, injection, position, wide_resident_expert_tile, null);
            }
            if (self.expert_tile >= resident_expert_tile and self.cache[i].backing.gpu == 0 and supportsExpertTile(&self.cache[i], gate, down, resident_expert_tile)) {
                return self.bulkExpertFeedForward(i, layer, mixed, injection, position, resident_expert_tile, null);
            }
            if (self.expert_tile >= wide_resident_expert_tile and self.bulk_rows % adaptive_expert_tile == 0 and
                self.cache[i].backing.gpu != 0 and supportsExpertTile(&self.cache[i], gate, down, adaptive_expert_tile)) {
                return self.bulkExpertFeedForward(i, layer, mixed, injection, position, adaptive_expert_tile, null);
            }
            if (self.expert_tile >= large_expert_tile and supportsExpertTile(&self.cache[i], gate, down, large_expert_tile)) {
                return self.bulkExpertFeedForward(i, layer, mixed, injection, position, large_expert_tile, null);
            }
            if (self.expert_tile >= dense_expert_tile and supportsExpertTile(&self.cache[i], gate, down, dense_expert_tile)) {
                return self.bulkExpertFeedForward(i, layer, mixed, injection, position, dense_expert_tile, null);
            }
            for (0..self.bulk_rows / 3) |tile| {
                const start = tile * 3;
                self.bindBulkTile(start);
                self.position = position + start + 2;
                try self.pairedFeedForward(i, layer, view(mixed, start * hidden_bytes, 3 * hidden_bytes),
                    view(injection, start * inject_bytes, 3 * inject_bytes), 3, null, null);
            }
        }

        /// The whole chunk's experts at once: routes grouped by expert, so one
        /// decode of an expert's weights serves up to 32 of its tokens.
        fn tensorFeedForward(self: *Self, i: usize, layer: *const q.Layer, mixed: Buffer, injection: Buffer, position: usize) !bool {
            const rows = self.bulk_rows;
            const cache = &self.cache[i];
            if (!self.prompt_tensor_active or !self.tensor_parts.experts or !self.stage_experts_active or self.cpu_runner != null or rows < min_expert_stage_rows or rows > tensor_plan.rows) return false;
            const gate = tensorFormat(self.index.tensors[layer.get(.expert_gate)].ggml_type) orelse return false;
            const down = tensorFormat(self.index.tensors[layer.get(.expert_down)].ggml_type) orelse return false;
            if (cache.offsets[1] != @as(u64, q.expert_width) * (q.hidden / 256) * gate.rawBytes()) return false;
            const shared_pair = joinWeights(self.weights[layer.get(.shared_gate)], self.weights[layer.get(.shared_up)]) orelse return false;
            const shared_down = self.weights[layer.get(.shared_down)];
            if (self.tensorGrid(shared_pair, rows) == null or self.tensorGrid(shared_down, rows) == null) return false;

            // The recurrent and attention projections are done with their
            // rows, and the mix with its streams.
            const slots = (tc.Plan{ .rows = rows }).slotCount();
            const space = self.bulkBuf(.qkv);
            const sizes = [_]u64{ @as(u64, rows) * q.hidden * 2, @as(u64, slots) * q.expert_width * 4, @as(u64, slots) * q.expert_width * 2,
                @as(u64, rows) * q.expert_width * 8, @as(u64, rows) * q.expert_width * 2, @as(u64, rows) * q.hidden * 4 };
            var parts: [sizes.len]Buffer = undefined;
            var used: u64 = 0;
            for (&parts, sizes) |*part, size| {
                if (used + size > space.bytes) return false;
                part.* = view(space, used, size);
                used += size;
            }
            const input, const inner, const inner_packed, const pair, const shared_packed, const shared_out = parts;
            const routed_bytes = @as(u64, rows) * q.active_experts * q.hidden * 4;
            if (self.bulkBuf(.hc).bytes < routed_bytes) return false;
            const routed = view(self.bulkBuf(.hc), 0, routed_bytes);
            const route_slots = self.bulkBuf(.stage_slots);
            const route_weights = self.bulkBuf(.stage_weights);

            const experts: LayerCache = if (cache.backing.gpu != 0)
                try self.stageExpertLayer(i, layer, mixed) orelse return false
            else resident: {
                if (!cache.complete or cache.capacity != q.experts or cache.arena.cpu.len != 0) return false;
                const router = joinWeights(self.weights[layer.get(.router)], self.weights[layer.get(.shared_router)]) orelse return false;
                if (router.kind != 0 and router.kind != 30) return false;
                const logits = self.bulkBuf(.stage_logits);
                try self.projectFloatRows(router, mixed, logits, rows, 2);
                try self.add(.route_experts, .{ 1, rows, 1 }, &.{ logits, route_slots, route_weights }, &.{});
                break :resident cache.*;
            };
            const plan = self.tensor_routes;
            const routes = rows * q.active_experts;
            const route_groups = [3]u32{ (routes + tc.plan_threads - 1) / tc.plan_threads, 1, 1 };
            try self.add(.tensor_plan_clear, .{ 1, 1, 1 }, &.{plan}, &.{});
            try self.add(.tensor_round, .{ q.hidden / 256, rows, 1 }, &.{ mixed, input }, &.{ q.hidden / 256, q.hidden * 4 });
            try self.add(.tensor_plan_count, route_groups, &.{ route_slots, plan }, &.{routes});
            try self.addTensor(shared_pair, input, pair, shared_pair.rows, rows);
            try self.add(.tensor_plan_layout, .{ 1, 1, 1 }, &.{plan}, &.{});
            try self.add(.tensor_round_joined, .{ q.expert_width / 256, rows, 1 }, &.{ pair, shared_packed }, &.{ q.expert_width / 256, q.expert_width * 8 });
            try self.add(.tensor_plan_slots, route_groups, &.{ route_slots, plan }, &.{routes});
            try self.addTensor(shared_down, shared_packed, shared_out, q.hidden, rows);
            const stride: u32 = @intCast(experts.stride);
            const gate_table = self.tensor_tables[@intFromEnum(gate)];
            const down_table = self.tensor_tables[@intFromEnum(down)];
            try self.addIndirect(tensorExpert(gate, false), .{ .buf = plan, .off = tc.Plan.gate_grid },
                &.{ experts.arena, input, gate_table, plan, inner }, &.{ stride, rows - 1 });
            try self.add(.tensor_round, .{ q.expert_width / 256, slots, 1 }, &.{ inner, inner_packed }, &.{ q.expert_width / 256, q.expert_width * 4 });
            try self.addIndirect(tensorExpert(down, true), .{ .buf = plan, .off = tc.Plan.down_grid },
                &.{ experts.arena, inner_packed, down_table, plan, routed }, &.{ stride, @intCast(experts.offsets[2]) });
            const residuals = view(self.residual_arena, 3 * q.wide * 4, rows * q.wide * 4);
            try self.add(.tensor_merge, .{ ops.groups(q.hidden)[0], rows, 1 }, &.{ routed, route_weights, residuals, injection, shared_out }, &.{rows});
            self.position = position + rows - 1;
            self.stats.tensor_expert_layers += 1;
            return true;
        }

        fn supportsBulkAttention(self: *Self, layer: *const q.Layer) bool {
            if (!self.bulk_attention_active or layer.recurrent) return false;
            return self.supportsBulkMix(layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up)) and
                self.supportsBulkMix(layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up)) and
                self.weights[layer.get(.attn_q)].kind == 13 and self.weights[layer.get(.attn_k)].kind == 13 and
                self.weights[layer.get(.attn_v)].kind == 13 and self.weights[layer.get(.attn_out)].kind == 13;
        }

        /// QKV and output projections share weights across the entire known
        /// prompt chunk. KV writes and each indexed-attention decision still
        /// advance in causal order, then the FFN runs over the whole layer.
        fn prefillIndexPools(self: *Self, layer: *const q.Layer, state: State, mixed: Buffer, position: usize) !bool {
            if (!self.bulk_index_active or state.kv_scales.gpu == 0 or position % qsa.pool_width != 0) return false;
            const weight = self.weights[layer.get(.index_k)];
            if (weight.kind != 0 and weight.kind != 30) return false;
            const raw = self.bulkHcGates();
            const groups = .{ops.floatMatrixGroups(weight.rows)[0],self.bulk_rows/8,1};
            try self.add(if (weight.kind == 30) .bulk_ple_bf16 else .bulk_ple_f32,groups,
                &.{weight.buffer,mixed,raw}, &.{weight.rows,weight.width,weight.width,weight.rows});
            const pools = self.bulk_rows/qsa.pool_width;
            try self.add(.qsa_pool_panels, .{pools,1,1}, &.{raw,self.w(layer.get(.index_k_norm)),self.buf(.index_rope),state.index_pools},
                &.{@intCast(position/qsa.pool_width),@bitCast(self.plan.epsilon)});
            // An unfinished pool is completed by the next tokens, from raw keys.
            const open = self.bulk_live % qsa.pool_width;
            if (open != 0) {
                const key_bytes = q.indexer_width * 4;
                const row = self.bulk_live - open;
                const slot = (position + row) % (qsa.raw_pool_slots * qsa.pool_width);
                try self.queueCopy(view(raw, row * key_bytes, open * key_bytes), view(state.index_keys, slot * key_bytes, open * key_bytes), open * key_bytes);
            }
            self.stats.bulk_index_pools += pools;
            return true;
        }

        fn prepareKnownAttention(self: *Self, layer: *const q.Layer, state: State, position: usize, projected: Buffer, key: Buffer, value: Buffer, projection_stride: u32, comptime kv_only: bool) !Buffer {
            const query_bytes = self.bulk_rows * q.attention_heads * q.head_size * 4;
            const kv_width_per_row = 2 * kv_width;
            const scales_per_row = kv_width_per_row / 32 * 4;
            const workspace = self.bulkBuf(.hc);
            // HC has finished and the index pools have consumed their
            // temporary keys. Query and KV rows use disjoint workspace views.
            const queries = view(workspace, 0, query_bytes);
            const kv = view(workspace, query_bytes, self.bulk_rows * kv_width_per_row * 4);
            const rope = view(self.bulk_stage, q.wide * 4, self.bulk_stage.bytes - q.wide * 4);
            const heads = if (kv_only) q.kv_heads else q.attention_heads + q.kv_heads;
            try self.add(if (kv_only) .bulk_prepare_kv else .bulk_prepare,
                .{heads, self.bulk_rows, 1},
                &.{projected, key, value, self.w(layer.get(.attn_q_norm)), self.w(layer.get(.attn_k_norm)), rope, queries, kv},
                &.{projection_stride, bulk_stage_stride, @bitCast(self.plan.epsilon)});
            const hot = @min(self.bulk_rows, self.kv_hot -| position);
            if (hot != 0) {
                try self.add(.q80_quant, k.q80Groups(kv_width_per_row, @intCast(hot)), &.{
                    view(kv, 0, hot * kv_width_per_row * 4),
                    view(state.kv, position * kv_width_per_row, hot * kv_width_per_row),
                    view(state.kv_scales, position * scales_per_row, hot * scales_per_row),
                }, &.{kv_width_per_row, kv_width_per_row / 32, 0});
            }
            const cold = self.bulk_rows - hot;
            if (cold != 0) {
                const offset = position + hot - self.kv_hot;
                try self.add(.q80_quant, k.q80Groups(kv_width_per_row, @intCast(cold)), &.{
                    view(kv, hot * kv_width_per_row * 4, cold * kv_width_per_row * 4),
                    view(state.host_kv, offset * kv_width_per_row, cold * kv_width_per_row),
                    view(state.host_kv_scales, offset * scales_per_row, cold * scales_per_row),
                }, &.{kv_width_per_row, kv_width_per_row / 32, 0});
            }
            return queries;
        }

        /// Attend every dense row of a prompt chunk in slices, after one gather
        /// of the chunk's keys and values. Returns the rows it covered; the
        /// caller runs the rest three at a time.
        fn attendPanels(self: *Self, state: State, position: usize, queries: Buffer, qkv: Buffer, attended: Buffer, qkv_bytes: u32) ![2]usize {
            if (!self.prompt_panels_active or state.kv_scales.gpu == 0) return .{ 0, 0 };
            const attention_bytes = q.attention_heads * q.head_size * 4;
            const narrow = if (self.prompt_tensor_active) 0 else (attention_panel_min_visible - 1) -| position;
            const first = (narrow + 2) / 3 * 3;
            const dense = @min(self.bulk_live, qsa.selected_capacity -| position);
            // The index-selected rows after these need not start on a tile.
            const end = if (self.prompt_tensor_active) dense else dense - dense % 3;
            if (first >= end) return .{ 0, 0 };
            const visible: u32 = @intCast(position + end);
            try self.gatherAttention(state, false, visible / qsa.pool_width, visible);
            const cache = self.buf(.kv_compact);
            const scores = self.bulkBuf(.panel_scores);
            var start = first;
            while (start < end) {
                const rows: u32 = @intCast(@min(attention_slice, end - start));
                const row_visible: u32 = @intCast(position + start + 1);
                const last = row_visible + rows - 2;
                const projected = view(qkv, start * qkv_bytes, rows * qkv_bytes);
                try self.add(.qsa_score_panels, .{ last / qsa.score_panel_keys + 1, q.kv_heads, rows },
                    &.{ view(queries, start * attention_bytes, rows * attention_bytes), cache, scores }, &.{ qsa.selected_capacity, last, qsa.panel_stride });
                try self.add(.qsa_softmax_panels, .{ q.attention_heads, rows, 1 }, &.{scores}, &.{ qsa.panel_stride, row_visible - 1, 0 });
                try self.add(.qsa_value_panels, .{ q.kv_heads, rows, qsa.value_planes },
                    &.{ cache, scores, projected, view(attended, start * attention_bytes, rows * attention_bytes) },
                    &.{ qsa.selected_capacity, row_visible, qkv_bytes, qsa.panel_stride });
                start += rows;
            }
            self.stats.bulk_attention_panel_rows += end - first;
            return .{ first, end };
        }

        /// Attend the rows from `first` on, each over the keys its own index
        /// selects. The steps of a group of rows use disjoint workspaces, so
        /// each step runs for the whole group at once. Returns the first row
        /// covered.
        fn attendSparse(self: *Self, layer: *const q.Layer, state: State, position: usize, first: usize, mixed: Buffer, queries: Buffer, qkv: Buffer, attended: Buffer, qkv_bytes: u32) !usize {
            const rows: usize = self.bulk_live;
            const chunk_rows = self.bulk_rows;
            const index_weight = self.weights[layer.get(.index_q)];
            if (!self.prompt_tensor_active or !self.tensor_parts.attention or first >= rows or state.kv_scales.gpu == 0 or (position + first + 1) / qsa.pool_width <= qsa.selected_pools or
                (index_weight.kind != 0 and index_weight.kind != 30)) return rows;
            const attention_bytes = q.attention_heads * q.head_size * 4;
            const raw_bytes = @as(u64, index_weight.rows) * 4;
            const raw = self.bulkBuf(.blocks);
            if (raw.bytes < chunk_rows * raw_bytes) return rows;
            // The queries stay at the workspace's start; the chunk's keys and
            // values after them are stored by now.
            const workspace = self.bulkBuf(.hc);
            const used = chunk_rows * attention_bytes;
            const space = view(workspace, used, workspace.bytes - used);
            if (space.bytes < self.sparseRowBytes(index_weight, position + rows)) return rows;
            try self.add(if (index_weight.kind == 30) .bulk_ple_bf16 else .bulk_ple_f32, .{ ops.floatMatrixGroups(index_weight.rows)[0], chunk_rows / 8, 1 },
                &.{ index_weight.buffer, mixed, raw }, &.{ index_weight.rows, index_weight.width, index_weight.width, index_weight.rows });
            try self.attendSparseRows(layer, state, position, first, rows, raw, null, queries, qkv, attended, qkv_bytes, space);
            return first;
        }

        fn sparseSizes(index_weight: Weight, visible: usize) [8]u64 {
            const pools_max: u32 = @intCast(visible / qsa.pool_width);
            const tiles_max = @as(u64, (pools_max + qsa.sort_page - 1) / qsa.sort_page) * qsa.selected_pools * 8;
            return .{ 2 * kv_width * qsa.selected_capacity * 4, q.attention_heads * qsa.selected_capacity * 4, q.attention_heads * qsa.value_chunks * q.head_size * 4,
                @as(u64, index_weight.rows) * 4, aligned(@as(u64, pools_max) * 4), aligned(tiles_max), aligned(tiles_max), qsa.selected_pools * 4 };
        }

        /// The workspace one row of attendSparseRows takes.
        fn sparseRowBytes(_: *const Self, index_weight: Weight, visible: usize) u64 {
            var bytes: u64 = 0;
            for (sparseSizes(index_weight, visible)) |size| bytes += aligned(size);
            return bytes;
        }

        /// attendSparse's steps for rows first..rows of a chunk or tile at
        /// `position`, whose keys and values are stored and whose raw index
        /// queries are in `raw`. `ropes`: each row's, or the chunk's stage.
        fn attendSparseRows(self: *Self, layer: *const q.Layer, state: State, position: usize, first: usize, rows: usize, raw: Buffer, ropes: ?[]const Buffer, queries: Buffer, qkv: Buffer, attended: Buffer, qkv_bytes: u32, space: Buffer) !void {
            const index_weight = self.weights[layer.get(.index_q)];
            const attention_bytes = q.attention_heads * q.head_size * 4;
            const raw_bytes = @as(u64, index_weight.rows) * 4;
            const sizes = sparseSizes(index_weight, position + rows);
            const row_bytes = self.sparseRowBytes(index_weight, position + rows);
            const width: usize = @intCast(@min(sparse_group, space.bytes / row_bytes));
            const epsilon: u32 = @bitCast(self.plan.epsilon);
            const Row = struct { compact: Buffer, scores: Buffer, partials: Buffer, query: Buffer, pool_scores: Buffer, tiles: [2]Buffer, selected: Buffer, pools: u32, visible: u32 };
            var start = first;
            while (start < rows) : (start += width) {
                const count = @min(width, rows - start);
                var group: [sparse_group]Row = undefined;
                for (group[0..count], 0..) |*row, i| {
                    var parts: [sizes.len]Buffer = undefined;
                    var at = i * row_bytes;
                    for (&parts, sizes) |*part, size| {
                        part.* = view(space, at, size);
                        at += aligned(size);
                    }
                    const total: u32 = @intCast(position + start + i + 1);
                    const pools = total / qsa.pool_width;
                    row.* = .{ .compact = parts[0], .scores = parts[1], .partials = parts[2], .query = parts[3], .pool_scores = parts[4], .tiles = parts[5..7].*, .selected = parts[7],
                        .pools = pools, .visible = q.indexer_top_k + total % qsa.pool_width };
                }
                const live = group[0..count];
                for (live, start..) |*row, r| try self.add(.qsa_query, .{ q.indexer_heads, 1, 1 },
                    &.{ view(raw, r * raw_bytes, raw_bytes), self.w(layer.get(.index_q_norm)), if (ropes) |own| own[r] else view(self.bulk_stage, r * bulk_stage_stride + q.wide * 4, 64 * 4), row.query }, &.{epsilon});
                const score_rows = qsa.indexScoreRows(self.dev.caps);
                for (live) |*row| try self.add(.qsa_scores, .{ (row.pools + score_rows - 1) / score_rows, 1, 1 }, &.{ row.query, state.index_pools, row.pool_scores }, &.{row.pools});
                for (live) |*row| try self.add(.qsa_select, .{ (row.pools + qsa.sort_page - 1) / qsa.sort_page, 1, 1 }, &.{ row.pool_scores, row.tiles[0] }, &.{row.pools});
                // (rows of one group can differ by a list: each merges its own)
                var merging = true;
                var lists: [sparse_group]u32 = undefined;
                for (live, lists[0..count]) |*row, *n| n.* = (row.pools + qsa.sort_page - 1) / qsa.sort_page;
                while (merging) {
                    merging = false;
                    for (live, lists[0..count]) |*row, *n| {
                        if (n.* <= 1) continue;
                        const next = (n.* + 1) / 2;
                        try self.add(.qsa_merge, .{ next, 1, 1 }, &.{ row.tiles[0], row.tiles[1] }, &.{n.*});
                        std.mem.swap(Buffer, &row.tiles[0], &row.tiles[1]);
                        n.* = next;
                        merging = true;
                    }
                }
                for (live) |*row| try self.add(.qsa_order, .{ 1, 1, 1 }, &.{ row.tiles[0], row.selected }, &.{});
                for (live) |*row| try self.gatherSelected(state, true, row.pools, row.visible, row.selected, row.compact);
                for (live, start..) |*row, r| {
                    const groups: [3]u32 = if (self.tiled_attention) .{ (row.visible + qsa.score_rows - 1) / qsa.score_rows, q.kv_heads, 1 } else .{ row.visible, q.attention_heads, 1 };
                    try self.add(.scores, groups, &.{ view(queries, r * attention_bytes, attention_bytes), row.compact, row.scores }, &.{ qsa.selected_capacity, row.visible - 1, epsilon });
                }
                for (live) |*row| try self.add(if (self.wide_softmax) .qsa_softmax_wide else .softmax, .{ q.attention_heads, 1, 1 }, &.{row.scores}, &.{ qsa.selected_capacity, row.visible - 1, epsilon });
                if (ropes != null) for (live, start..) |*row, r| try self.lookBack(r, row.scores, row.selected, qsa.selected_capacity, row.visible, position + r + 1);
                for (live) |*row| try self.add(.qsa_values, .{ q.attention_heads, (row.visible + qsa.value_chunk - 1) / qsa.value_chunk, 1 }, &.{ row.compact, row.scores, row.partials }, &.{ qsa.selected_capacity, row.visible });
                for (live, start..) |*row, r| try self.add(.qsa_reduce, .{ q.attention_heads, 1, 1 },
                    &.{ row.partials, view(qkv, r * qkv_bytes, qkv_bytes), view(attended, r * attention_bytes, attention_bytes) }, &.{(row.visible + qsa.value_chunk - 1) / qsa.value_chunk});
            }
        }

        fn bulkAttentionLayer(self: *Self, layer: *const q.Layer, i: usize, position: usize) !void {
            const hidden_bytes = q.hidden * 4;
            const query_bytes = 2 * q.attention_heads * q.head_size * 4;
            const kv_bytes = kv_width * 4;
            const qkv_bytes = query_bytes + 2 * kv_bytes;
            const attention_bytes = q.attention_heads * q.head_size * 4;
            const mixed = self.bulkBuf(.mixed);
            const injection = self.bulkBuf(.inject);
            const qkv = self.bulkBuf(.qkv);
            const attended = self.bulkBuf(.attention);
            const blocks = self.bulkBuf(.blocks);
            const ple_batched = try self.bulkPle(layer, position);
            if (layer.ple and !ple_batched) {
                for (0..self.bulk_rows / 3) |tile| {
                    const start = tile * 3;
                    self.bindBulkTile(start);
                    for (0..3) |row| {
                        self.position = position + start + row;
                        self.selectRow(row);
                        try self.ple(layer, row);
                    }
                    try self.recordPleSlot(position + start + 1, 1);
                    try self.recordPleSlot(position + start + 2, 2);
                }
            }
            self.selectRow(0);
            try self.bulkMix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up));
            const q_weight = self.weights[layer.get(.attn_q)];
            const k_weight = self.weights[layer.get(.attn_k)];
            const v_weight = self.weights[layer.get(.attn_v)];
            const on_tensor = self.tensor_parts.dense and self.tensorGrid(q_weight, self.bulk_rows) != null and self.tensorGrid(k_weight, self.bulk_rows) != null and self.tensorGrid(v_weight, self.bulk_rows) != null;
            if (!on_tensor) try self.quantizeBulkRows(q.hidden, mixed);
            const qk = joinWeights(q_weight, k_weight);
            if (if (qk) |joined| joinWeights(joined, v_weight) else null) |all| {
                if (!on_tensor or !try self.projectTensor(all, mixed, qkv, qkv_bytes / 4, true)) try self.projectBulkQ5Quantized(all, qkv, qkv_bytes);
            } else {
                for ([_]Weight{q_weight,k_weight,v_weight},[_]u32{0,query_bytes,query_bytes+kv_bytes}) |weight, offset| {
                    const out = view(qkv, offset, qkv.bytes - offset);
                    if (!on_tensor or !try self.projectTensor(weight, mixed, out, qkv_bytes / 4, offset == 0)) try self.projectBulkQ5Quantized(weight, out, qkv_bytes);
                }
            }
            const index_ready = try self.prefillIndexPools(layer,self.states[i],mixed,position);
            const queries: ?Buffer = if (index_ready and !self.mirror_active)
                try self.prepareKnownAttention(layer, self.states[i], position, qkv, view(qkv, query_bytes, qkv.bytes - query_bytes),
                    view(qkv, query_bytes + kv_bytes, qkv.bytes - query_bytes - kv_bytes), qkv_bytes, false)
                else null;
            const panels: [2]usize = if (queries) |prepared| try self.attendPanels(self.states[i], position, prepared, qkv, attended, qkv_bytes) else .{ 0, 0 };
            const sparse = if (queries) |prepared| try self.attendSparse(layer, self.states[i], position, panels[1], mixed, prepared, qkv, attended, qkv_bytes) else self.bulk_live;
            for (0..(self.bulk_live + 2) / 3) |tile| {
                const start = tile * 3;
                const after = @min(start + 3, self.bulk_live);
                if ((start >= panels[0] and after <= panels[1]) or start >= sparse or (sparse == panels[1] and after > sparse)) continue;
                self.bindBulkTile(start);
                try self.attendProjected(layer,self.states[i],position+start,
                    view(mixed,start*hidden_bytes,3*hidden_bytes),view(qkv,start*qkv_bytes,3*qkv_bytes),
                    view(attended,start*attention_bytes,3*attention_bytes),index_ready,
                    if (queries) |buffer| view(buffer, start * attention_bytes, 3 * attention_bytes) else null, 3);
            }
            self.selectRow(0);
            try self.fillPadding(attended, attention_bytes);
            const output_weight = self.weights[layer.get(.attn_out)];
            if (!try self.projectTensor(output_weight, attended, blocks, q.hidden, true)) {
                try self.quantizeBulkRows(output_weight.width, attended);
                try self.projectBulkQ5Quantized(output_weight, blocks, hidden_bytes);
            }
            try self.combineKnownRows(injection, blocks);
            try self.finishBulkFFN(i,layer,mixed,injection,position);
            self.stats.bulk_attention_layers += 1;
        }

        fn stageExpertLayer(self: *Self, i: usize, layer: *const q.Layer, mixed: Buffer) !?LayerCache {
            const cache = &self.cache[i];
            if (!self.stage_experts_active or self.stage_experts.gpu == 0 or self.bulk_rows < min_expert_stage_rows or cache.backing.gpu == 0) return null;
            const router = joinWeights(self.weights[layer.get(.router)], self.weights[layer.get(.shared_router)]) orelse return null;
            if (router.kind != 0 and router.kind != 30) return null;

            const logits = self.bulkBuf(.stage_logits);
            const destination = view(self.stage_experts, 0, cache.backing.bytes);
            try self.add(.clear_expert_marks, ops.groups(q.experts), &.{self.expert_marks}, &.{});
            try self.projectFloatRows(router, mixed, logits, self.bulk_rows, 2);
            try self.add(.route_experts_marked, .{1, self.bulk_rows, 1},
                &.{ logits, self.bulkBuf(.stage_slots), self.bulkBuf(.stage_weights), self.expert_marks }, &.{});
            const groups: [3]u32 = .{ ops.staged_expert_stripes, q.experts, 1 };
            const params = [_]u32{@intCast(cache.stride)};
            try self.add(.stage_expert_weights, groups,
                &.{cache.arena, cache.backing, destination, self.expert_marks, cache.metadata}, &params);
            return .{ .arena = destination, .capacity = q.experts, .complete = true, .stride = cache.stride, .offsets = cache.offsets, .sizes = cache.sizes };
        }

        fn bulkExpertFeedForward(self: *Self, i: usize, layer: *const q.Layer, mixed: Buffer, injection: Buffer, position: usize, comptime count: u32, staged: ?*const LayerCache) !void {
            const hidden_bytes = q.hidden * 4;
            const inject_bytes = (q.rank + q.streams) * 4;
            for (0..self.bulk_rows / count) |tile| {
                const start = tile * count;
                self.position = position + start + count - 1;
                const residuals = view(self.residual_arena, (3 + start) * q.wide * 4, count * q.wide * 4);
                const prepared: ?ExpertRoutes = if (staged) |cache| .{
                    .cache = cache,
                    .slots = view(self.bulkBuf(.stage_slots), start * q.active_experts * 4, count * q.active_experts * 4),
                    .weights = view(self.bulkBuf(.stage_weights), start * expert_batch * 4, count * expert_batch * 4),
                } else null;
                try self.pairedFeedForward(i, layer, view(mixed, start * hidden_bytes, count * hidden_bytes),
                    view(injection, start * inject_bytes, count * inject_bytes), count, residuals, prepared);
                self.stats.bulk_expert_tiles += 1;
                if (count == large_expert_tile) self.stats.bulk_expert_eight_tiles += 1;
                if (count == adaptive_expert_tile) self.stats.bulk_expert_sixteen_tiles += 1;
                if (count == resident_expert_tile) self.stats.bulk_expert_resident_tiles += 1;
                if (count == wide_resident_expert_tile) self.stats.bulk_expert_resident_wide_tiles += 1;
                if (count == long_resident_expert_tile) self.stats.bulk_expert_resident_long_tiles += 1;
                if (count == extended_resident_expert_tile) self.stats.bulk_expert_resident_extended_tiles += 1;
                if (self.useCompactExpertGrid(count)) self.stats.bulk_expert_compact_tiles += 1;
            }
        }

        fn bindBulkTile(self: *Self, start: usize) void {
            self.selectRow(0);
            for (row_slots, 0..) |slots, row| {
                const offset = (start + row) * bulk_stage_stride;
                self.scratch[@intFromEnum(slots[0])] = view(self.bulk_stage, offset, q.wide * 4);
                self.scratch[@intFromEnum(slots[1])] = view(self.bulk_stage, offset + q.wide * 4, 64 * 4);
                self.scratch[@intFromEnum(slots[2])] = view(self.bulk_stage, offset + (q.wide + 64) * 4, q.hidden * 4);
                self.scratch[@intFromEnum(slots[3])] = self.bulkResidual(start + row);
            }
        }

        /// Known tokens need no rollback. Finish each layer for a full prompt
        /// chunk, committing each three-row recurrent and PLE checkpoint
        /// before the next tile. Draft KV is built from the completed trunk
        /// residuals in causal order.
        /// Change the prompt schedule between independent requests. The
        /// initial plan owns the largest workspace and all needed kernels.
        pub fn selectPromptSchedule(self: *Self, bulk_rows: u32, expert_rows: u32, mirror: bool, tensor: bool, tensor_prefill_only: bool, enable_bulk_attention: bool, enable_bulk_ple: bool, enable_persistent_union: bool, enable_bulk_draft: bool, enable_bulk_index: bool, enable_fused_hc: bool, enable_stage_experts: bool, enable_prompt_panels: bool, enable_prompt_tensor: bool) !void {
            if (self.position != 0 or self.count != 0 or !self.bulk_prefill) return error.Unsupported;
            if (!validBulkRows(bulk_rows) or bulk_rows > self.bulk_capacity) return error.ContextCapacity;
            const tile: u32 = if (expert_rows == 3) 0 else expert_rows;
            if ((tile != 0 and tile != dense_expert_tile and tile != large_expert_tile and tile != resident_expert_tile and tile != wide_resident_expert_tile and tile != long_resident_expert_tile and tile != extended_resident_expert_tile) or tile > self.expert_capacity) return error.Unsupported;
            if ((mirror and !self.mirror_kv) or (tensor and !self.expert_mma) or (enable_bulk_attention and !self.bulk_attention) or (enable_bulk_ple and !self.bulk_ple) or (enable_persistent_union and !self.persistent_union) or (enable_bulk_draft and !self.bulk_draft) or (enable_bulk_index and !self.bulk_index) or (enable_fused_hc and !self.fused_hc) or (enable_prompt_panels and !self.prompt_panels) or (enable_prompt_tensor and !self.prompt_tensor)) return error.Unsupported;
            self.bulk_rows = bulk_rows;
            self.expert_tile = tile;
            self.mirror_active = mirror;
            self.expert_mma_active = tensor;
            self.expert_mma_decode = tensor and !tensor_prefill_only;
            self.bulk_attention_active = enable_bulk_attention;
            self.bulk_ple_active = enable_bulk_ple;
            self.persistent_union_active = enable_persistent_union;
            self.bulk_draft_active = enable_bulk_draft;
            self.bulk_index_active = enable_bulk_index;
            self.prompt_panels_active = enable_prompt_panels;
            self.prompt_tensor_active = enable_prompt_tensor;
            self.fused_hc_active = enable_fused_hc;
            self.stage_experts_active = enable_stage_experts;
        }

        pub fn prefillBulk(self: *Self, tokens: [bulk_prefill_tokens]u32, output: bool) !u32 {
            return self.prefillSpan(&tokens, output);
        }

        pub fn prefillSpan(self: *Self, tokens: []const u32, output: bool) !u32 {
            return self.prefillPadded(tokens, tokens.len, output);
        }

        /// `rows` up to a whole grid. (Not a power of two, so not alignForward.)
        pub fn gridRows(rows: usize) usize {
            return (rows + tensor_grid_rows - 1) / tensor_grid_rows * tensor_grid_rows;
        }

        /// The next chunk for `remaining` prompt tokens: how many it takes, and
        /// the rows they fill. Chunks are even, whole tensor-core grids. The
        /// last is padded where that is cheaper than its end token by token.
        pub fn nextSpan(self: *Self, remaining: usize) ?struct { tokens: usize, rows: usize } {
            const whole = @min(remaining, self.bulk_rows);
            const plain = whole - whole % bulk_prefill_tokens;
            if (plain == 0) return null;
            if (self.bulk_rows % tensor_grid_rows == 0 and remaining >= padding_min_tokens and self.canPad()) {
                const chunks = (remaining + self.bulk_rows - 1) / self.bulk_rows;
                const rows = gridRows((remaining + chunks - 1) / chunks);
                if (rows <= remaining) return .{ .tokens = rows, .rows = rows };
                if (rows - remaining <= padding_worth * (remaining % tensor_grid_rows) and rows <= self.context - self.position) return .{ .tokens = remaining, .rows = rows };
                return .{ .tokens = rows - tensor_grid_rows, .rows = rows - tensor_grid_rows };
            }
            return .{ .tokens = plain, .rows = plain };
        }

        /// Whether every kernel that carries state past a chunk stops at its
        /// last prompt token.
        fn canPad(self: *Self) bool {
            if (!self.prompt_tensor_active or !self.tensor_parts.recurrent or !self.bulk_hc or !self.bulk_ple_active or !self.bulk_index_active or
                self.mirror_active or self.position % qsa.pool_width != 0 or (self.draft_enabled and !self.supportsBulkDraft())) return false;
            for (self.plan.layers[0..q.trunk_layers], self.states[0..q.trunk_layers]) |*layer, state| {
                if (!(if (layer.recurrent) self.supportsBulkRecurrent(layer) else self.supportsBulkAttention(layer) and state.kv_scales.gpu != 0)) return false;
                const floats = if (layer.ple) [_]u16{ layer.get(.ple_key), layer.get(.ple_value) } else if (!layer.recurrent) [_]u16{ layer.get(.index_k), layer.get(.index_k) } else continue;
                for (floats) |tensor| if (self.weights[tensor].kind != 0 and self.weights[tensor].kind != 30) return false;
                if (!layer.recurrent and self.weights[layer.get(.index_k)].kind != 0 and self.weights[layer.get(.index_k)].kind != 30) return false;
            }
            return true;
        }

        pub fn prefillPadded(self: *Self, tokens: []const u32, rows: usize, output: bool) !u32 {
            const position = self.position;
            const scheduled_rows = self.bulk_rows;
            if (!self.bulk_prefill or !self.chain_enabled or tokens.len > rows or rows > scheduled_rows or rows > self.context - position or
                !validBulkRows(@intCast(rows)) or (tokens.len != rows and (tokens.len < 2 or !self.canPad()))) return error.ContextCapacity;
            for (tokens) |token| if (token >= q.vocabulary) return error.ContextCapacity;
            self.bulk_rows = @intCast(rows);
            defer self.bulk_rows = scheduled_rows;
            self.bulk_live = @intCast(tokens.len);
            self.selectRow(0);
            const bulk_draft = self.supportsBulkDraft();
            if (self.draft_enabled and !bulk_draft) try self.queueDraftKv(tokens[0], 0);
            var previous = self.previous;
            {
                var saved: [3][4]Buffer = undefined;
                for (row_slots, &saved) |slots, *buffers| {
                    for (slots, buffers) |slot, *buffer| buffer.* = self.buf(slot);
                }
                defer {
                    self.selectRow(0);
                    for (row_slots, saved) |slots, buffers| {
                        for (slots, buffers) |slot, buffer| self.scratch[@intFromEnum(slot)] = buffer;
                    }
                }
                for (0..rows / 3) |tile| {
                    const start = tile * 3;
                    self.bindBulkTile(start);
                    var inputs: [3]u32 = undefined;
                    for (&inputs, start..) |*token, row| token.* = tokens[@min(row, tokens.len - 1)];
                    try self.stageTileInput(3, inputs, position + start, &previous, true);
                }
                if (rows != tokens.len) previous = .{ tokens[tokens.len - 1], tokens[tokens.len - 2] };
                for (self.plan.layers[0..q.trunk_layers], 0..) |*layer, i| {
                    self.lookAt(i, .lookup);
                    if (self.supportsBulkAttention(layer)) {
                        try self.bulkAttentionLayer(layer,i,position);
                        continue;
                    }
                    if (self.supportsBulkRecurrent(layer)) {
                        try self.bulkRecurrentLayer(layer, i, position);
                        continue;
                    }
                    for (0..rows / 3) |tile| {
                        const start = tile * 3;
                        self.bindBulkTile(start);
                        self.position = position + start + 2;
                        try self.tileLayer(layer, self.states[i], i, position + start, 3);
                        if (layer.ple) {
                            try self.recordPleSlot(position + start + 1, 1);
                            try self.recordPleSlot(position + start + 2, 2);
                        }
                        if (layer.recurrent) std.mem.swap(State, &self.states[i], &self.third_states[i]);
                    }
                }
            }
            const live_residual = self.buf(.residual);
            self.lookAt(Look.guessing, .mix_in);
            if (bulk_draft) {
                try self.prefillDraftKv(position, live_residual);
            } else if (self.draft_enabled) {
                defer self.scratch[@intFromEnum(Scratch.residual)] = live_residual;
                for (1..tokens.len) |row| {
                    self.position = position + row;
                    self.scratch[@intFromEnum(Scratch.residual)] = self.bulkResidual(row - 1);
                    try self.queueDraftKv(tokens[row], row);
                }
            }
            self.position = position + tokens.len;
            self.previous = previous;
            self.lookAt(Look.head, .other);
            try self.queueCopy(self.bulkResidual(tokens.len - 1), live_residual, q.wide * 4);
            if (!output) {
                try self.flush();
                return 0;
            }
            try self.targetHead();
            return self.argmax();
        }

        fn selectRow(self: *Self, row: usize) void {
            if (self.active_row == row) return;
            if (self.active_row != 0) self.swapRow(self.active_row);
            if (row != 0) self.swapRow(row);
            self.active_row = row;
        }

        fn stageTileInput(self: *Self, comptime count: u32, tokens: [count]u32, position: usize, previous: *[2]u32, bulk: bool) !void {
            const batch_ple = self.batched_ple and self.ple_scheduler != null;
            var prepared_ple: [3][q.hidden]f32 = undefined;
            if (batch_ple) try self.preparePleTile(self.ple_scheduler.?, &tokens, previous.*, &prepared_ple);
            for (tokens, 0..) |token, row| {
                self.selectRow(row);
                self.position = position + row;
                try self.loadInput(token, previous.*, if (batch_ple) &prepared_ple[row] else null, bulk);
                previous[1] = previous[0];
                previous[0] = token;
            }
            self.selectRow(0);
        }

        fn tileLayer(self: *Self, layer: *const q.Layer, state: State, i: usize, position: usize, comptime count: u32) !void {
            const paired_hc = self.weights[layer.get(.hc_attn_down_inject)].kind == 8 and self.weights[layer.get(.hc_ffn_down_inject)].kind == 8 and
                self.weights[layer.get(.hc_attn_up)].kind == 12 and self.weights[layer.get(.hc_ffn_up)].kind == 12;
            if (layer.recurrent and paired_hc and
                self.weights[layer.get(.qkv_gate)].kind == 12 and self.weights[layer.get(.ssm_out)].kind == 12)
            {
                try self.pairedRecurrentLayer(layer, i, position, count);
            } else if (!layer.recurrent and paired_hc and
                supportsDenseTile(self.weights[layer.get(.attn_q)]) and supportsDenseTile(self.weights[layer.get(.attn_k)]) and
                supportsDenseTile(self.weights[layer.get(.attn_v)]) and supportsDenseTile(self.weights[layer.get(.attn_out)]))
            {
                try self.pairedAttentionLayer(layer, i, state, position, count);
            } else {
                for (0..count) |row| {
                    self.selectRow(row);
                    self.position = position + row;
                    try self.stepLayer(layer, state, i, row);
                }
                self.selectRow(0);
            }
        }

        fn tileTrunk(self: *Self, comptime count: u32, tokens: [count]u32, position: usize) !void {
            if (!self.pair_enabled or (count == 3 and !self.chain_enabled) or position + count > self.context) return error.ContextCapacity;
            for (tokens) |token| if (token >= q.vocabulary) return error.ContextCapacity;
            var previous = self.previous;
            try self.stageTileInput(count, tokens, position, &previous, false);
            for (self.plan.layers[0..q.trunk_layers], self.states, 0..) |*layer, state, i| {
                self.lookAt(i, .lookup);
                try self.tileLayer(layer, state, i, position, count);
                try self.lookLayer(i, layer, count);
            }
            self.lookAt(Look.head, .mix_in);
        }

        fn recordPleSlot(self: *Self, position: usize, row: usize) !void {
            const offset = (position % ops.ple_history) * q.wide * 4;
            const slot = view(self.buf(.ple_history), offset, q.wide * 4);
            try self.queueCopy(view(self.buf(.ple_checkpoint), (row - 1) * q.wide * 4, q.wide * 4), slot, slot.bytes);
        }

        fn promoteRows(self: *Self, tokens: []const u32, position: usize) void {
            const row = tokens.len - 1;
            self.selectRow(row);
            self.active_row = 0;
            if (row != 0) {
                const next_states = if (row == 1) &self.tentative_states else &self.third_states;
                for (&self.states, next_states) |*live, *next| {
                    if (next.recurrent.gpu != 0) std.mem.swap(State, live, next);
                }
            }
            self.position = position + tokens.len;
            if (tokens.len == 1) {
                self.previous[1] = self.previous[0];
            } else {
                self.previous[1] = tokens[tokens.len - 2];
            }
            self.previous[0] = tokens[row];
        }

        /// Advance two known prompt tokens and catch up draft KV in order.
        pub fn prefillPair(self: *Self, first: u32, second: u32, output: bool) !u32 {
            return self.prefillRows(2, .{ first, second }, output);
        }

        pub fn prefillTriplet(self: *Self, tokens: [3]u32, output: bool) !u32 {
            return self.prefillRows(3, tokens, output);
        }

        fn prefillRows(self: *Self, comptime count: u32, tokens: [count]u32, output: bool) !u32 {
            const position = self.position;
            if (self.draft_enabled) try self.queueDraftKv(tokens[0], 0);
            try self.tileTrunk(count, tokens, position);
            for (1..count) |row| {
                self.selectRow(row - 1);
                self.position = position + row;
                try self.recordPleSlot(self.position, row);
                if (self.draft_enabled) try self.queueDraftKv(tokens[row], row);
            }
            self.promoteRows(&tokens, position);
            if (!output) {
                try self.flush();
                return 0;
            }
            try self.targetHead();
            return self.argmax();
        }

        pub const Verification = struct { token: u32, accepted: bool };
        pub const ChainVerification = struct { token: u32, accepted: usize };

        pub fn verifyPair(self: *Self, first: u32, proposed: u32) !Verification {
            const result = try self.verifyRows(2, .{ first, proposed }, false);
            return .{ .token = result.token, .accepted = result.accepted != 0 };
        }

        pub fn verifyTriplet(self: *Self, first: u32, proposals: [2]u32) !ChainVerification {
            return self.verifyRows(3, .{ first, proposals[0], proposals[1] }, self.lazy_draft_kv);
        }

        pub fn verifyLookupTriplet(self: *Self, first: u32, proposals: [2]u32) !ChainVerification {
            try self.queueDraftKv(first, 0);
            return self.verifyRows(3, .{ first, proposals[0], proposals[1] }, false);
        }

        /// Verify every candidate with a full-vocabulary greedy projection.
        /// Only the longest accepted prefix and its recurrent state commit.
        fn verifyRows(self: *Self, comptime count: u32, tokens: [count]u32, keep_first_draft: bool) !ChainVerification {
            if (!self.draft_enabled) return error.DraftUnavailable;
            const position = self.position;
            try self.tileTrunk(count, tokens, position);
            const results = self.buf(.winner);
            const batched_head = self.weights[self.plan.head_down].kind == 8 and self.weights[self.plan.head_up].kind == 8;
            const head_input = self.buf(if (batched_head) .pair_mixed else .draft_concat);
            if (batched_head) {
                try self.pairedMix(self.plan.head_norm, self.plan.head_down, self.plan.head_up, count);
            } else {
                for (0..count) |row| {
                    self.selectRow(row);
                    try self.mix(self.plan.head_norm, self.plan.head_down, self.plan.head_up);
                    try self.queueCopy(self.buf(.mixed), view(head_input, row * q.hidden * 4, q.hidden * 4), q.hidden * 4);
                }
            }
            self.selectRow(0);
            const logits = self.buf(.pair_logits);
            try self.projectDenseTile(self.weights[self.plan.output], head_input, logits, count);
            for (0..count) |row| try self.queueArgmax(view(logits, row * q.vocabulary * 4, q.vocabulary * 4), view(results, row * 4, 4), q.vocabulary);
            try self.lookLogits(logits, count);
            try self.flush();
            self.dev.fromDevice(results, 0, count * 4);
            var winners: [count]u32 = undefined;
            for (&winners, 0..) |*winner, row| {
                winner.* = std.mem.readInt(u32, results.cpu[row * 4 ..][0..4], .little);
                if (winner.* >= q.vocabulary) return error.InvalidLogits;
            }
            var accepted: usize = 0;
            while (accepted + 1 < count and winners[accepted] == tokens[accepted + 1]) : (accepted += 1) {}
            for (1..accepted + 1) |row| {
                self.selectRow(row - 1);
                self.position = position + row;
                try self.recordPleSlot(self.position, row);
                // The draft's provisional KV can be retained when its token
                // was accepted. Every subsequent token still passes the full target.
                if (!keep_first_draft or row != 1) try self.queueDraftKv(tokens[row], row);
            }
            try self.flush();
            self.promoteRows(tokens[0 .. accepted + 1], position);
            return .{ .token = winners[accepted], .accepted = accepted };
        }

        /// Advance draft attention at the current target position. The input
        /// is the preceding target residual and the token at this position.
        pub fn draft(self: *Self, token: u32, output: bool) !u32 {
            if (output) {
                self.ple_prefetch_token = token;
                self.beginPlePrefetch(token, self.previous);
            }
            errdefer self.finishPlePrefetch() catch {};
            const result = try self.draftFrom(token, output, false, 0);
            try self.finishPlePrefetch();
            if (!output) try self.flush();
            return result;
        }

        fn supportsBulkDraft(self: *Self) bool {
            if (!self.bulk_draft_active) return false;
            const layer = &self.plan.layers[q.trunk_layers];
            const eh = self.weights[layer.get(.draft_eh)];
            const down = self.weights[layer.get(.hc_attn_down_inject)];
            const up = self.weights[layer.get(.hc_attn_up)];
            const key = self.weights[layer.get(.attn_k)];
            const value = self.weights[layer.get(.attn_v)];
            return eh.kind == 12 and eh.width == 2*q.hidden and eh.rows == q.hidden and
                (down.kind == 8 or down.kind == 12) and down.width == q.wide and down.rows == q.rank+q.streams and
                up.kind == 12 and up.width == q.rank and up.rows == q.wide and
                key.kind == 12 and value.kind == 12 and key.width == q.hidden and value.width == q.hidden and
                key.rows == kv_width and value.rows == kv_width;
        }

        /// Only KV is needed for known prompt tokens. The completed trunk
        /// residuals and embeddings are already staged, so reuse the draft
        /// projections across the chunk before causally writing its keys.
        fn prefillDraftKv(self: *Self, position: usize, previous: Buffer) !void {
            const layer = &self.plan.layers[q.trunk_layers];
            const stream_bytes = self.bulk_rows * q.wide * 4;
            // Reuse the dead trunk intermediates. The HC mix consumes the
            // draft residual before the attention projection overwrites QKV.
            const draft_residual = view(self.bulkBuf(.qkv), 0, stream_bytes);
            const concat = view(self.bulkBuf(.hc), 0, stream_bytes * 2);
            const trunk = view(self.residual_arena, 3*q.wide*4, stream_bytes);
            try self.add(.bulk_draft_input, .{1,self.bulk_rows,1},
                &.{trunk,self.bulk_stage,self.w(layer.get(.draft_hnorm)),self.w(layer.get(.draft_enorm)),concat,previous},
                &.{@bitCast(self.plan.epsilon),bulk_stage_stride});
            const eh = self.weights[layer.get(.draft_eh)];
            const streams = self.bulk_rows*q.streams;
            const activation_bytes = streams * eh.width;
            const scale_bytes = activation_bytes / 256 * 4;
            const statistics = self.bulkBuf(.blocks);
            const aq = view(self.bulkBuf(.attention), 0, activation_bytes);
            const ad = view(statistics, 0, scale_bytes);
            const sums = view(statistics, scale_bytes, activation_bytes / 256 * 32);
            try self.add(.plain, k.quantGroups(self.dev.caps,.plain,eh.width,streams),
                &.{concat,concat,concat,aq,ad,sums}, &k.quantParams(eh.width,self.plan.epsilon,0,0,0));
            const params = k.MatrixParams{.rows=eh.rows,.blocks=eh.width/256,.row_bytes=eh.width/256*144,.out_stride=eh.rows*4};
            try self.add(.bulk_q4_panels, .{streams/bulk_panel_tokens,k.matrixGroupsWith(q4_layout,eh.rows)[0],1},
                &.{eh.buffer,aq,ad,sums,draft_residual}, &params.words(.q4_k));
            try self.bulkMixFrom(layer.get(.hc_attn_norm),layer.get(.hc_attn_down_inject),layer.get(.hc_attn_up),draft_residual);
            const mixed = self.bulkBuf(.mixed);
            const projected = self.bulkBuf(.qkv);
            const key = self.weights[layer.get(.attn_k)];
            const value = self.weights[layer.get(.attn_v)];
            const joined = joinWeights(key,value);
            const kv_bytes = kv_width*4;
            const plane_bytes = self.bulk_rows*kv_bytes;
            try self.quantizeBulkRows(q.hidden,mixed);
            if (joined) |kv| {
                try self.projectBulkQ4Quantized(kv,projected);
            } else {
                try self.projectBulkQ4Quantized(key,view(projected,0,plane_bytes));
                try self.projectBulkQ4Quantized(value,view(projected,plane_bytes,plane_bytes));
            }
            const index_ready = try self.prefillIndexPools(layer,self.draft_state,mixed,position);
            if (index_ready and !self.mirror_active) {
                const stride: u32 = if (joined != null) 2 * kv_bytes else kv_bytes;
                const value_offset = if (joined != null) kv_bytes else plane_bytes;
                _ = try self.prepareKnownAttention(layer, self.draft_state, position, projected, projected,
                    view(projected, value_offset, projected.bytes - value_offset), stride, true);
            } else {
                for (0..self.bulk_rows) |row| {
                    self.position = position + row;
                    const key_offset = row * kv_bytes * (if (joined != null) @as(usize, 2) else 1);
                    const value_offset = if (joined != null) key_offset + kv_bytes else plane_bytes + key_offset;
                    const rope = view(self.bulk_stage, row * bulk_stage_stride + q.wide * 4, 64 * 4);
                    try self.prepareAttention(layer, self.draft_state, rope, view(mixed, row * q.hidden * 4, q.hidden * 4), self.buf(.qkv),
                        view(projected, key_offset, kv_bytes), view(projected, value_offset, kv_bytes), self.buf(.query), false, index_ready);
                }
            }
            self.stats.bulk_draft_rows += self.bulk_rows;
        }

        fn queueDraftKv(self: *Self, token: u32, stage: usize) !void {
            _ = try self.draftFrom(token, false, false, stage);
        }

        pub fn draftNext(self: *Self, token: u32) !u32 {
            if (!self.chain_enabled or self.position + 1 >= self.context) return error.DraftUnavailable;
            self.position += 1;
            defer self.position -= 1;
            self.beginPlePrefetch(token, .{self.ple_prefetch_token, self.previous[0]});
            errdefer self.finishPlePrefetch() catch {};
            const result = try self.draftFrom(token, true, true, 0);
            try self.finishPlePrefetch();
            return result;
        }

        fn draftFrom(self: *Self, token: u32, output: bool, from_draft: bool, stage: usize) !u32 {
            if (!self.draft_enabled or self.position >= self.context) return error.DraftUnavailable;
            const layer = &self.plan.layers[q.trunk_layers];
            const looked = .{ self.look.column, self.look.op };
            defer self.lookAt(looked[0], looked[1]);
            self.lookAt(Look.guessing, .mix_in);
            try self.tokenEmbedding(token);
            // Target and draft work can be submitted together. Each pending
            // draft row owns its host embedding and RoPE until the fence.
            const input_stage = self.buf(.draft_input_host);
            const rope_stage = self.buf(.draft_rope_host);
            const input_offset = stage * q.hidden * 4;
            const rope_offset = stage * 64 * 4;
            const input = view(input_stage, input_offset, q.hidden * 4);
            const rope = view(rope_stage, rope_offset, 64 * 4);
            @memcpy(input.cpu[0..q.hidden * 4], std.mem.asBytes(&self.work.token_row));
            self.dev.toDevice(input_stage, input_offset, q.hidden * 4);
            self.loadRope(rope_stage, rope_offset);
            const concat = self.buf(.draft_concat);
            try self.add(.draft_input, .{1, 1, 1}, &.{ self.buf(if (from_draft) .draft_residual else .residual), input, self.w(layer.get(.draft_hnorm)), self.w(layer.get(.draft_enorm)), concat }, &.{@bitCast(self.plan.epsilon)});
            std.mem.swap(Buffer, &self.scratch[@intFromEnum(Scratch.residual)], &self.scratch[@intFromEnum(Scratch.draft_residual)]);
            defer std.mem.swap(Buffer, &self.scratch[@intFromEnum(Scratch.residual)], &self.scratch[@intFromEnum(Scratch.draft_residual)]);
            try self.projectDenseTile(self.weights[layer.get(.draft_eh)], concat, self.buf(.residual), q.streams);
            try self.mix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up));
            try self.attention(layer, self.draft_state, rope, output);
            if (!output) return 0;
            try self.mixInternal(layer.get(.hc_ffn_norm), layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up), true);
            try self.feedForward(q.trunk_layers, layer, self.buf(.mixed), self.buf(.low));
            try self.mix(layer.get(.draft_head_norm), layer.get(.draft_head_down), layer.get(.draft_head_up));
            var head = self.weights[self.plan.output];
            const draft_vocabulary = if (from_draft) self.second_draft_vocabulary orelse self.draft_vocabulary else self.draft_vocabulary;
            if (draft_vocabulary < head.rows) {
                if (head.kind != 12 or draft_vocabulary == 0 or draft_vocabulary % 16 != 0) return error.UnsupportedDenseFormat;
                // A restricted draft vocabulary affects proposal acceptance
                // only. The target still checks every vocabulary row.
                head.rows = draft_vocabulary;
                head.buffer = view(head.buffer, 0, @as(u64, head.rows) * (head.width / 256) * 144);
            }
            try self.projectWeight(head, self.buf(.mixed), self.buf(.logits));
            return self.argmaxRows(head.rows);
        }

        fn queueArgmax(self: *Self, logits: Buffer, winner: Buffer, rows: u32) !void {
            const tiles = (rows + mixers.argmax_tile - 1) / mixers.argmax_tile;
            try self.add(.argmax_tiles, .{ tiles, 1, 1 }, &.{ logits, self.buf(.tiles) }, &.{rows});
            try self.add(.argmax_final, .{ 1, 1, 1 }, &.{ self.buf(.tiles), winner }, &.{tiles});
        }

        fn argmax(self: *Self) !u32 {
            return self.argmaxRows(q.vocabulary);
        }

        fn argmaxRows(self: *Self, rows: u32) !u32 {
            try self.queueArgmax(self.buf(.logits), self.buf(.winner), rows);
            try self.flush();
            const winner = self.buf(.winner);
            self.dev.fromDevice(winner, 0, 4);
            const id = std.mem.readInt(u32, winner.cpu[0..4], .little);
            if (id >= rows) return error.InvalidLogits;
            return id;
        }

        pub fn readStats(self: *Self) !Stats {
            var totals = self.stats;
            const counters = self.buf(.logits_host);
            var bytes: usize = 0;
            for (self.cache, 0..) |cache, layer| {
                totals.layers[layer] = .{.slots = cache.capacity, .device_resident = cache.arena.gpu != 0 and cache.arena.cpu.len == 0};
                if (cache.metadata.gpu == 0) continue;
                try self.queueCopy(view(cache.metadata, 2 * q.experts * 4, 16), view(counters, bytes, 16), 16);
                bytes += 16;
            }
            if (bytes == 0) return totals;
            try self.flush();
            self.dev.fromDevice(counters, 0, bytes);
            bytes = 0;
            for (self.cache, 0..) |cache, layer| {
                if (cache.metadata.gpu == 0) continue;
                const accesses = std.mem.readInt(u32, counters.cpu[bytes + 4 ..][0..4], .little);
                const misses = std.mem.readInt(u32, counters.cpu[bytes + 8 ..][0..4], .little);
                totals.hits += accesses -% misses;
                totals.misses += misses;
                const staged = std.mem.readInt(u32, counters.cpu[bytes + 12 ..][0..4], .little);
                const uploaded = (@as(u64, misses) + staged) * cache.stride;
                totals.uploaded_bytes += uploaded;
                totals.layers[layer].accesses = accesses;
                totals.layers[layer].misses = misses;
                totals.layers[layer].uploaded_bytes = uploaded;
                bytes += 16;
            }
            return totals;
        }

        /// For checks: the negative log likelihood of each next token, and the
        /// likeliest one, for the last chunk's rows. Run before generating.
        pub fn scoreRows(self: *Self, next: []const u32, rows: usize, loss: []f32, best: []u32) !void {
            const live = self.scratch[@intFromEnum(Scratch.residual)];
            defer self.scratch[@intFromEnum(Scratch.residual)] = live;
            for (0..rows) |row| {
                self.scratch[@intFromEnum(Scratch.residual)] = self.bulkResidual(row);
                try self.targetHead();
                const logits = try self.readLogits();
                var top: usize = 0;
                for (logits, 0..) |x, i| if (x > logits[top]) { top = i; };
                var total: f64 = 0;
                for (logits) |x| total += @exp(@as(f64, x) - logits[top]);
                loss[row] = @floatCast(@log(total) + logits[top] - logits[next[row]]);
                best[row] = @intCast(top);
            }
        }

        pub fn readLogits(self: *Self) ![]const f32 {
            const host = self.buf(.logits_host);
            try self.queueCopy(self.buf(.logits), host, q.vocabulary * 4);
            try self.flush();
            self.dev.fromDevice(host, 0, q.vocabulary * 4);
            return @alignCast(std.mem.bytesAsSlice(f32, host.cpu[0 .. q.vocabulary * 4]));
        }
    };
}
