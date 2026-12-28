//! Qwen4-35B-A3B mixed-expert decoder schema. The split GGUF index keeps all
//! tensor offsets in a single logical byte address space.
const std = @import("std");
const gguf = @import("gguf");

pub const hidden = 2048;
pub const streams = 4;
pub const wide = hidden * streams;
pub const rank = 256;
pub const experts = 256;
pub const active_experts = 8;
pub const expert_width = 512;
pub const trunk_layers = 40;
pub const layer_count = 41;
pub const vocabulary = 248320;
pub const gdn_qk_heads = 16;
pub const gdn_value_heads = 32;
pub const gdn_head_dim = 128;
pub const gdn_qkv = 8192;
pub const gdn_inner = 4096;
pub const attention_heads = 16;
pub const kv_heads = 2;
pub const head_size = 256;
pub const ple_heads = 16;
pub const ple_width = 128;
pub const ple_ngram = 3;
pub const ple_conv_kernel = 4;
pub const indexer_heads = 4;
pub const indexer_width = 128;
pub const indexer_top_k = 2048;

pub const Error = gguf.Error || error{ UnsupportedArchitecture, UnsupportedConfiguration, MissingTensor, InvalidTensorShape, TensorCapacity };
const missing = std.math.maxInt(u16);

pub const Field = enum {
    hc_attn_norm, hc_attn_down_inject, hc_attn_up, hc_ffn_norm, hc_ffn_down_inject, hc_ffn_up,
    router, shared_router, expert_gate, expert_up, expert_down, shared_gate, shared_up, shared_down,
    qkv_gate, beta_alpha, ssm_a, ssm_dt, ssm_conv, ssm_norm, ssm_out,
    attn_q, attn_k, attn_v, attn_q_norm, attn_k_norm, attn_out, index_q, index_k, index_q_norm, index_k_norm,
    ple_key, ple_value, ple_norm_key, ple_norm_query, ple_norm_conv, ple_conv,
    draft_eh, draft_enorm, draft_hnorm, draft_head_norm, draft_head_down, draft_head_up,
};

pub const Layer = struct {
    tensors: [@typeInfo(Field).@"enum".field_names.len]u16 = @splat(missing),
    recurrent: bool = false,
    compress_ratio: u32 = 0,
    ple: bool = false,

    pub fn get(self: *const Layer, field: Field) u16 { return self.tensors[@intFromEnum(field)]; }
};

pub const Plan = struct {
    token_embedding: u16 = missing,
    output: u16 = missing,
    head_norm: u16 = missing,
    head_down: u16 = missing,
    head_up: u16 = missing,
    ple_embedding: u16 = missing,
    ple_multipliers: [ple_ngram]u64 = @splat(0),
    ple_offsets: [ple_heads]u64 = @splat(0),
    ple_sizes: [ple_heads]u64 = @splat(0),
    rope_sections: [4]u32 = @splat(0),
    epsilon: f32 = 0,
    rope_base: f32 = 0,
    ple_eos: u32 = 0,
    layers: [layer_count]Layer = @splat(.{}),
};

const Spec = struct { field: Field, name: []const u8, shape: []const u64 };

const common = [_]Spec{
    .{ .field = .hc_attn_norm, .name = "hc_attn_norm.weight", .shape = &.{wide} },
    .{ .field = .hc_attn_down_inject, .name = "hc_attn_down_inject.weight", .shape = &.{wide, rank + streams} },
    .{ .field = .hc_attn_up, .name = "hc_attn_up.weight", .shape = &.{rank, wide} },
    .{ .field = .hc_ffn_norm, .name = "hc_ffn_norm.weight", .shape = &.{wide} },
    .{ .field = .hc_ffn_down_inject, .name = "hc_ffn_down_inject.weight", .shape = &.{wide, rank + streams} },
    .{ .field = .hc_ffn_up, .name = "hc_ffn_up.weight", .shape = &.{rank, wide} },
    .{ .field = .router, .name = "ffn_gate_inp.weight", .shape = &.{hidden, experts} },
    .{ .field = .shared_router, .name = "ffn_gate_inp_shexp.weight", .shape = &.{hidden} },
    .{ .field = .expert_gate, .name = "ffn_gate_exps.weight", .shape = &.{hidden, expert_width, experts} },
    .{ .field = .expert_up, .name = "ffn_up_exps.weight", .shape = &.{hidden, expert_width, experts} },
    .{ .field = .expert_down, .name = "ffn_down_exps.weight", .shape = &.{expert_width, hidden, experts} },
    .{ .field = .shared_gate, .name = "ffn_gate_shexp.weight", .shape = &.{hidden, expert_width} },
    .{ .field = .shared_up, .name = "ffn_up_shexp.weight", .shape = &.{hidden, expert_width} },
    .{ .field = .shared_down, .name = "ffn_down_shexp.weight", .shape = &.{expert_width, hidden} },
};

const recurrent = [_]Spec{
    .{ .field = .qkv_gate, .name = "attn_qkv_gate.weight", .shape = &.{hidden, gdn_qkv + gdn_inner} },
    .{ .field = .beta_alpha, .name = "ssm_beta_alpha.weight", .shape = &.{hidden, 2 * gdn_value_heads} },
    .{ .field = .ssm_a, .name = "ssm_a", .shape = &.{gdn_value_heads} },
    .{ .field = .ssm_dt, .name = "ssm_dt.bias", .shape = &.{gdn_value_heads} },
    .{ .field = .ssm_conv, .name = "ssm_conv1d.weight", .shape = &.{4, gdn_qkv} },
    .{ .field = .ssm_norm, .name = "ssm_norm.weight", .shape = &.{gdn_head_dim} },
    .{ .field = .ssm_out, .name = "ssm_out.weight", .shape = &.{gdn_inner, hidden} },
};

const attention = [_]Spec{
    .{ .field = .attn_q, .name = "attn_q.weight", .shape = &.{hidden, 2 * attention_heads * head_size} },
    .{ .field = .attn_k, .name = "attn_k.weight", .shape = &.{hidden, kv_heads * head_size} },
    .{ .field = .attn_v, .name = "attn_v.weight", .shape = &.{hidden, kv_heads * head_size} },
    .{ .field = .attn_q_norm, .name = "attn_q_norm.weight", .shape = &.{head_size} },
    .{ .field = .attn_k_norm, .name = "attn_k_norm.weight", .shape = &.{head_size} },
    .{ .field = .attn_out, .name = "attn_output.weight", .shape = &.{attention_heads * head_size, hidden} },
    .{ .field = .index_q, .name = "indexer.q_proj.weight", .shape = &.{hidden, indexer_heads * indexer_width} },
    .{ .field = .index_k, .name = "indexer.k_proj.weight", .shape = &.{hidden, indexer_width} },
    .{ .field = .index_q_norm, .name = "indexer.q_norm.weight", .shape = &.{indexer_width} },
    .{ .field = .index_k_norm, .name = "indexer.k_norm.weight", .shape = &.{indexer_width} },
};

const ple = [_]Spec{
    .{ .field = .ple_key, .name = "ple_key.weight", .shape = &.{hidden, wide} },
    .{ .field = .ple_value, .name = "ple_value.weight", .shape = &.{hidden, hidden} },
    .{ .field = .ple_norm_key, .name = "ple_norm_key.weight", .shape = &.{wide} },
    .{ .field = .ple_norm_query, .name = "ple_norm_query.weight", .shape = &.{wide} },
    .{ .field = .ple_norm_conv, .name = "ple_norm_conv.weight", .shape = &.{wide} },
    .{ .field = .ple_conv, .name = "ple_conv1d.weight", .shape = &.{ple_conv_kernel, wide} },
};

const draft = [_]Spec{
    .{ .field = .draft_eh, .name = "nextn.eh_proj.weight", .shape = &.{2 * hidden, hidden} },
    .{ .field = .draft_enorm, .name = "nextn.enorm.weight", .shape = &.{hidden} },
    .{ .field = .draft_hnorm, .name = "nextn.hnorm.weight", .shape = &.{wide} },
    .{ .field = .draft_head_norm, .name = "nextn.hc_head_norm.weight", .shape = &.{wide} },
    .{ .field = .draft_head_down, .name = "nextn.hc_head_down.weight", .shape = &.{wide, rank} },
    .{ .field = .draft_head_up, .name = "nextn.hc_head_up.weight", .shape = &.{rank, wide} },
};

fn tensorIndex(index: anytype, name: []const u8, shape: []const u64) Error!u16 {
    for (index.tensors[0..index.tensor_count], 0..) |tensor, i| {
        if (!std.mem.eql(u8, tensor.nameSlice(), name)) continue;
        if (i >= missing) return error.TensorCapacity;
        if (!std.mem.eql(u64, tensor.dimensions[0..tensor.dimension_count], shape)) return error.InvalidTensorShape;
        return @intCast(i);
    }
    return error.MissingTensor;
}

fn bindLayer(index: anytype, layer: *Layer, position: usize, specs: []const Spec) Error!void {
    for (specs) |spec| {
        var buffer: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "blk.{d}.{s}", .{ position, spec.name }) catch return error.InvalidTensorShape;
        layer.tensors[@intFromEnum(spec.field)] = try tensorIndex(index, name, spec.shape);
    }
}

fn number(source: gguf.Source, key: []const u8, wanted: u64) Error!void {
    const value = (try gguf.metadataNumber(source, key)) orelse return error.UnsupportedConfiguration;
    if (value != @as(f64, @floatFromInt(wanted))) return error.UnsupportedConfiguration;
}

fn array(source: gguf.Source, key: []const u8, count: u64) Error!gguf.ArrayRef {
    const result = (try gguf.metadataArray(source, key)) orelse return error.UnsupportedConfiguration;
    if (result.count != count) return error.UnsupportedConfiguration;
    return result;
}

/// Bind the shipped experimental 35B-A3B geometry. Unsupported Qwen4
/// variants return an error before any execution-state storage is allocated.
pub fn bind(source: gguf.Source, index: anytype, out: *Plan) Error!void {
    const summary = &index.summary;
    if (!std.mem.eql(u8, summary.architectureSlice(), "qwen4exp")) return error.UnsupportedArchitecture;
    if (summary.embedding_length != hidden or summary.block_count != layer_count or summary.head_count != attention_heads or
        summary.head_count_kv != kv_heads or summary.attention_key_length != head_size or summary.attention_value_length != head_size or
        summary.ssm_state_size != gdn_head_dim or summary.ssm_group_count != gdn_qk_heads or summary.ssm_time_step_rank != gdn_value_heads or
        summary.ssm_inner_size != gdn_inner or summary.ssm_conv_kernel != 4 or summary.rope_dimension_count != 64 or
        !(summary.rms_norm_epsilon > 0) or !(summary.rope_frequency_base > 0)) return error.UnsupportedConfiguration;
    try number(source, "qwen4exp.expert_count", experts);
    try number(source, "qwen4exp.expert_used_count", active_experts);
    try number(source, "qwen4exp.expert_feed_forward_length", expert_width);
    try number(source, "qwen4exp.expert_shared_feed_forward_length", expert_width);
    try number(source, "qwen4exp.hyper_connection.count", streams);
    try number(source, "qwen4exp.hyper_connection.low_rank", rank);
    try number(source, "qwen4exp.nextn_predict_layers", 1);
    try number(source, "qwen4exp.attention.indexer.head_count", indexer_heads);
    try number(source, "qwen4exp.attention.indexer.key_length", indexer_width);
    try number(source, "qwen4exp.attention.indexer.top_k", indexer_top_k);
    try number(source, "qwen4exp.embedding_length_per_layer_input", ple_width);
    try number(source, "qwen4exp.ple.ngram_size", ple_ngram);
    try number(source, "qwen4exp.ple.heads_per_ngram", ple_heads / (ple_ngram - 1));
    try number(source, "qwen4exp.ple.conv_kernel", ple_conv_kernel);
    out.* = .{ .epsilon = summary.rms_norm_epsilon, .rope_base = summary.rope_frequency_base };
    const eos = (try gguf.metadataNumber(source, "qwen4exp.ple.eos_token_id")) orelse return error.UnsupportedConfiguration;
    if (eos < 0 or eos >= vocabulary or eos != @floor(eos)) return error.UnsupportedConfiguration;
    out.ple_eos = @intFromFloat(eos);
    out.token_embedding = try tensorIndex(index, "token_embd.weight", &.{hidden, vocabulary});
    out.output = try tensorIndex(index, "output.weight", &.{hidden, vocabulary});
    out.head_norm = try tensorIndex(index, "output_hc_norm.weight", &.{wide});
    out.head_down = try tensorIndex(index, "output_hc_down.weight", &.{wide, rank});
    out.head_up = try tensorIndex(index, "output_hc_up.weight", &.{rank, wide});
    const multipliers = try array(source, "qwen4exp.ple.layer_multipliers", ple_ngram);
    const offsets = try array(source, "qwen4exp.ple.head_offsets", ple_heads);
    const sizes = try array(source, "qwen4exp.ple.head_vocab_sizes", ple_heads);
    const rope = try array(source, "qwen4exp.rope.dimension_sections", 4);
    const recurrence = try array(source, "qwen4exp.attention.recurrent_layers", layer_count);
    const compression = try array(source, "qwen4exp.attention.compress_ratios", layer_count);
    const ple_layers = try array(source, "qwen4exp.ple.layers", 1);
    const ple_layer = try gguf.arrayUnsigned(source, ple_layers, 0);
    if (ple_layer >= trunk_layers) return error.UnsupportedConfiguration;
    for (&out.ple_multipliers, 0..) |*value, i| value.* = try gguf.arrayUnsigned(source, multipliers, i);
    var total: u64 = 0;
    for (&out.ple_offsets, &out.ple_sizes, 0..) |*offset, *size, i| {
        offset.* = try gguf.arrayUnsigned(source, offsets, i);
        size.* = try gguf.arrayUnsigned(source, sizes, i);
        if (offset.* != total or size.* == 0) return error.UnsupportedConfiguration;
        total = std.math.add(u64, total, size.*) catch return error.UnsupportedConfiguration;
    }
    const ple_table = index.find("per_layer_token_embd.weight") orelse return error.MissingTensor;
    if (ple_table.dimension_count != 2 or ple_table.dimensions[0] != ple_width or ple_table.dimensions[1] < total) return error.InvalidTensorShape;
    out.ple_embedding = try tensorIndex(index, "per_layer_token_embd.weight", ple_table.dimensions[0..2]);
    var rope_total: u64 = 0;
    for (&out.rope_sections, 0..) |*section, i| {
        const value = try gguf.arrayUnsigned(source, rope, i);
        if (value > 32) return error.UnsupportedConfiguration;
        section.* = @intCast(value);
        rope_total += value;
    }
    if (rope_total != 32) return error.UnsupportedConfiguration;
    for (&out.layers, 0..) |*layer, i| {
        const is_recurrent = try gguf.arrayUnsigned(source, recurrence, i);
        const ratio = try gguf.arrayUnsigned(source, compression, i);
        if (is_recurrent > 1 or (if (is_recurrent == 1) ratio != 0 else ratio != 4)) return error.UnsupportedConfiguration;
        layer.recurrent = is_recurrent == 1;
        layer.compress_ratio = @intCast(ratio);
        layer.ple = i == ple_layer;
        try bindLayer(index, layer, i, &common);
        try bindLayer(index, layer, i, if (layer.recurrent) &recurrent else &attention);
        if (layer.ple) try bindLayer(index, layer, i, &ple);
        if (i == trunk_layers) try bindLayer(index, layer, i, &draft);
    }
}
