//! Allocator-free, single-sequence Qwen4 text reference. It reads selected
//! experts and PLE rows directly from the mapped shards. Short contexts fit
//! entirely in QSA's selected-token budget, so attention can use the existing
//! dense gated attention oracle without dropping any visible positions.
const std = @import("std");
const gguf = @import("gguf");
const q4 = @import("qwen4_plan");
const quant = @import("quantized_linear");
const gdn = @import("qwen35_gdn");
const attn = @import("qwen35_attn");

const recurrent_count = 30;
const attention_count = 10;
const ple_history = (q4.ple_conv_kernel - 1) * q4.ple_ngram + 1;
const gdn_state_size = q4.gdn_value_heads * q4.gdn_head_dim * q4.gdn_head_dim;
const kv_width = q4.kv_heads * q4.head_size;

pub fn Work(comptime context: usize) type {
    if (context == 0 or context > q4.indexer_top_k) @compileError("Qwen4 short-context reference capacity");
    return struct {
        residual: [q4.wide]f32 = undefined,
        normed: [q4.wide]f32 = undefined,
        gate: [q4.wide]f32 = undefined,
        low: [q4.rank + q4.streams]f32 = undefined,
        injection: [q4.streams]f32 = undefined,
        mixed: [q4.hidden]f32 = undefined,
        block: [q4.hidden]f32 = undefined,
        row: [q4.wide * 4]u8 = undefined,
        gamma: [q4.wide]f32 = undefined,
        filters: [q4.gdn_qkv * 4]f32 = undefined,
        projected: [q4.gdn_qkv + q4.gdn_inner]f32 = undefined,
        coeff: [q4.gdn_value_heads * 2]f32 = undefined,
        a: [q4.gdn_value_heads]f32 = undefined,
        dt: [q4.gdn_value_heads]f32 = undefined,
        head_norm: [q4.head_size]f32 = undefined,
        key_norm: [q4.head_size]f32 = undefined,
        query: [q4.attention_heads * q4.head_size]f32 = undefined,
        key: [kv_width]f32 = undefined,
        value: [kv_width]f32 = undefined,
        attention_out: [q4.attention_heads * q4.head_size]f32 = undefined,
        expert_scores: [q4.experts]f32 = undefined,
        expert_gate: [q4.expert_width]f32 = undefined,
        expert_up: [q4.expert_width]f32 = undefined,
        expert_out: [q4.hidden]f32 = undefined,
        ple_input: [q4.hidden]f32 = undefined,
        ple_value: [q4.hidden]f32 = undefined,
        ple_gated: [q4.wide]f32 = undefined,
        ple_state: [ple_history][q4.wide]f32 = undefined,
        recurrent: [recurrent_count][gdn_state_size]f32 = undefined,
        convolution: [recurrent_count][q4.gdn_qkv * 4]f32 = undefined,
        kv: [attention_count][2 * kv_width * context]f32 = undefined,
        logits: [q4.vocabulary]f32 = undefined,
    };
}

const Error = gguf.Error || quant.Error || gdn.Error || attn.Error || error{ InvalidTensor, ReadFailed, ContextCapacity, InvalidToken, StateCapacity };

fn sigmoid(x: f32) f32 { return 1.0 / (1.0 + @exp(-x)); }

fn normalize(output: []f32, input: []const f32, weight: []const f32, eps: f32) void {
    var sum: f64 = 0;
    for (input) |x| sum += @as(f64, x) * x;
    const inv: f32 = @floatCast(1.0 / @sqrt(sum / @as(f64, @floatFromInt(input.len)) + eps));
    for (output, input, weight) |*dst, x, w| dst.* = x * inv * w;
}

/// Hash the preceding text tokens into the 16 independent PLE tables. EOS
/// cuts off older predecessors, including the missing sequence prefix.
pub fn pleRows(plan: *const q4.Plan, token: u32, previous: [2]u32) [q4.ple_heads]u64 {
    const last = previous[0];
    const older = if (last == plan.ple_eos) plan.ple_eos else previous[1];
    var hash = (@as(u64, token) *% plan.ple_multipliers[0]) ^ (@as(u64, last) *% plan.ple_multipliers[1]);
    var result: [q4.ple_heads]u64 = undefined;
    for (0..2) |group| {
        if (group == 1) hash ^= @as(u64, older) *% plan.ple_multipliers[2];
        for (0..q4.ple_heads / 2) |i| {
            const index = group * (q4.ple_heads / 2) + i;
            result[index] = hash % plan.ple_sizes[index] + plan.ple_offsets[index];
        }
    }
    return result;
}

pub fn Executor(comptime tensor_capacity: usize, comptime context: usize) type {
    return struct {
        const Self = @This();
        source: gguf.Source,
        index: *const gguf.Index(tensor_capacity),
        plan: *const q4.Plan,
        work: *Work(context),
        position: usize = 0,
        previous: [2]u32 = @splat(0),

        pub fn reset(self: *Self) void {
            @memset(std.mem.asBytes(&self.work.recurrent), 0);
            @memset(std.mem.asBytes(&self.work.convolution), 0);
            @memset(std.mem.asBytes(&self.work.ple_state), 0);
            self.position = 0;
            self.previous = @splat(self.plan.ple_eos);
        }

        fn readRow(self: *Self, ref: u16, row: u64, output: []f32) Error!void {
            if (ref >= self.index.tensor_count) return error.InvalidTensor;
            const tensor = self.index.tensors[ref];
            if (output.len != tensor.dimensions[0]) return error.InvalidTensor;
            const row_bytes = try quant.ggmlRowBytes(tensor.ggml_type, output.len);
            if (row >= tensor.byte_size / row_bytes) return error.InvalidTensor;
            const offset = tensor.file_offset + row * row_bytes;
            const bytes = self.source.view(offset, row_bytes, 1) orelse bytes: {
                if (row_bytes > self.work.row.len) return error.InvalidTensor;
                if (!self.source.read(offset, self.work.row[0..row_bytes])) return error.ReadFailed;
                break :bytes self.work.row[0..row_bytes];
            };
            try quant.dequantizeGgml(output, bytes, tensor.ggml_type);
        }

        fn load(self: *Self, ref: u16, output: []f32) Error!void {
            if (ref >= self.index.tensor_count) return error.InvalidTensor;
            const tensor = self.index.tensors[ref];
            const width: usize = @intCast(tensor.dimensions[0]);
            if (output.len % width != 0) return error.InvalidTensor;
            const rows = output.len / width;
            const bytes = try quant.ggmlRowBytes(tensor.ggml_type, width);
            if (tensor.byte_size != @as(u64, rows) * bytes) return error.InvalidTensor;
            if (self.source.view(tensor.file_offset, @intCast(tensor.byte_size), 1)) |span| {
                return try quant.dequantizeGgml(output, span, tensor.ggml_type);
            }
            for (0..rows) |row| try self.readRow(ref, row, output[row * width ..][0..width]);
        }

        fn matvec(self: *Self, ref: u16, input: []const f32, output: []f32, expert_index: usize) Error!void {
            if (ref >= self.index.tensor_count) return error.InvalidTensor;
            const tensor = self.index.tensors[ref];
            if (tensor.dimensions[0] != input.len or tensor.dimensions[1] != output.len) return error.InvalidTensor;
            if (tensor.dimension_count == 3) {
                if (expert_index >= tensor.dimensions[2]) return error.InvalidTensor;
            } else if (tensor.dimension_count != 2 or expert_index != 0) return error.InvalidTensor;
            const row_bytes = try quant.ggmlRowBytes(tensor.ggml_type, input.len);
            const bytes = row_bytes * output.len;
            const offset = tensor.file_offset + @as(u64, expert_index) * bytes;
            if (self.source.view(offset, bytes, 1)) |span| {
                for (output, 0..) |*value, row| value.* = try quant.dotGgml(span[row * row_bytes ..][0..row_bytes], input, tensor.ggml_type);
            } else {
                if (row_bytes > self.work.row.len) return error.InvalidTensor;
                for (output, 0..) |*value, row| {
                    if (!self.source.read(offset + row * row_bytes, self.work.row[0..row_bytes])) return error.ReadFailed;
                    value.* = try quant.dotGgml(self.work.row[0..row_bytes], input, tensor.ggml_type);
                }
            }
        }

        fn mix(self: *Self, norm: u16, down: u16, up: u16, inject: bool) Error!void {
            const w = self.work;
            try self.load(norm, &w.gamma);
            for (0..q4.streams) |stream| {
                const at = stream * q4.hidden;
                normalize(w.normed[at..][0..q4.hidden], w.residual[at..][0..q4.hidden], w.gamma[at..][0..q4.hidden], self.plan.epsilon);
            }
            const rows: usize = if (inject) q4.rank + q4.streams else q4.rank;
            try self.matvec(down, &w.normed, w.low[0..rows], 0);
            if (inject) for (&w.injection, w.low[q4.rank..]) |*dst, value| { dst.* = value / q4.streams; };
            for (w.low[0..q4.rank]) |*value| value.* = gdn.silu(value.* / q4.streams);
            try self.matvec(up, w.low[0..q4.rank], &w.gate, 0);
            @memset(&w.mixed, 0);
            for (0..q4.streams) |stream| {
                const at = stream * q4.hidden;
                for (&w.mixed, w.normed[at..][0..q4.hidden], w.gate[at..][0..q4.hidden]) |*dst, x, gate| dst.* += x * sigmoid(gate);
            }
            for (&w.mixed) |*value| value.* /= q4.streams;
        }

        fn combine(self: *Self) void {
            const w = self.work;
            for (0..q4.streams) |stream| {
                const scale = 2 * sigmoid(w.injection[stream]);
                for (w.residual[stream * q4.hidden ..][0..q4.hidden], &w.block) |*dst, x| dst.* += scale * x;
            }
        }

        fn recurrent(self: *Self, layer: *const q4.Layer, slot: usize) Error!void {
            const w = self.work;
            try self.matvec(layer.get(.qkv_gate), &w.mixed, &w.projected, 0);
            try self.matvec(layer.get(.beta_alpha), &w.mixed, &w.coeff, 0);
            try self.load(layer.get(.ssm_conv), &w.filters);
            try gdn.conv1dSilu(w.projected[0..q4.gdn_qkv], &w.filters, &w.convolution[slot], w.projected[0..q4.gdn_qkv]);
            try self.load(layer.get(.ssm_a), &w.a);
            try self.load(layer.get(.ssm_dt), &w.dt);
            try self.load(layer.get(.ssm_norm), w.head_norm[0..q4.gdn_head_dim]);
            const qk = q4.gdn_qk_heads * q4.gdn_head_dim;
            try gdn.stepWithGate(.{ .kq_heads = q4.gdn_qk_heads, .v_heads = q4.gdn_value_heads, .head_dim = q4.gdn_head_dim },
                w.projected[0..qk], w.projected[qk..][0..qk], w.projected[2 * qk ..][0..q4.gdn_inner],
                w.projected[q4.gdn_qkv..], w.coeff[q4.gdn_value_heads..], w.coeff[0..q4.gdn_value_heads],
                &w.a, &w.dt, w.head_norm[0..q4.gdn_head_dim], self.plan.epsilon, &w.recurrent[slot], &w.attention_out, .sigmoid);
            try self.matvec(layer.get(.ssm_out), &w.attention_out, &w.block, 0);
        }

        fn attention(self: *Self, layer: *const q4.Layer, slot: usize) Error!void {
            const w = self.work;
            try self.matvec(layer.get(.attn_q), &w.mixed, w.projected[0..2 * q4.attention_heads * q4.head_size], 0);
            for (0..q4.attention_heads) |head| {
                const at = head * q4.head_size;
                @memcpy(w.query[at..][0..q4.head_size], w.projected[2 * at ..][0..q4.head_size]);
                @memcpy(w.gate[at..][0..q4.head_size], w.projected[2 * at + q4.head_size ..][0..q4.head_size]);
            }
            try self.matvec(layer.get(.attn_k), &w.mixed, &w.key, 0);
            try self.matvec(layer.get(.attn_v), &w.mixed, &w.value, 0);
            try self.load(layer.get(.attn_q_norm), &w.head_norm);
            try self.load(layer.get(.attn_k_norm), &w.key_norm);
            try attn.step(.{ .head_count = q4.attention_heads, .kv_head_count = q4.kv_heads, .head_dim = q4.head_size, .rope_dim = 64 },
                &w.query, &w.key, &w.value, w.gate[0..w.query.len], &w.head_norm, &w.key_norm,
                self.plan.epsilon, self.plan.rope_base, &w.kv[slot], context, self.position, &w.attention_out);
            try self.matvec(layer.get(.attn_out), &w.attention_out, &w.block, 0);
        }

        fn feedForward(self: *Self, layer: *const q4.Layer) Error!void {
            const w = self.work;
            try self.matvec(layer.get(.router), &w.mixed, &w.expert_scores, 0);
            var selected: [q4.active_experts]usize = undefined;
            var weights: [q4.active_experts]f32 = undefined;
            for (&selected, &weights) |*index, *weight| {
                var best: usize = 0;
                for (w.expert_scores, 0..) |score, i| if (score > w.expert_scores[best]) { best = i; };
                index.* = best;
                weight.* = w.expert_scores[best];
                w.expert_scores[best] = -std.math.inf(f32);
            }
            const highest = weights[0];
            var sum: f32 = 0;
            for (&weights) |*weight| { weight.* = @exp(weight.* - highest); sum += weight.*; }
            @memset(&w.block, 0);
            for (selected, weights) |expert_index, weight| {
                try self.expert(layer.get(.expert_gate), layer.get(.expert_up), layer.get(.expert_down), expert_index);
                for (&w.block, &w.expert_out) |*dst, value| dst.* += (weight / sum) * value;
            }
            try self.load(layer.get(.shared_router), w.gamma[0..q4.hidden]);
            var shared: f32 = 0;
            for (w.gamma[0..q4.hidden], &w.mixed) |a, b| shared += a * b;
            try self.expert(layer.get(.shared_gate), layer.get(.shared_up), layer.get(.shared_down), 0);
            const gate = sigmoid(shared);
            for (&w.block, &w.expert_out) |*dst, value| dst.* += gate * value;
        }

        fn expert(self: *Self, gate: u16, up: u16, down: u16, selected: usize) Error!void {
            const w = self.work;
            try self.matvec(gate, &w.mixed, &w.expert_gate, selected);
            try self.matvec(up, &w.mixed, &w.expert_up, selected);
            for (&w.expert_up, &w.expert_gate) |*dst, value| dst.* *= gdn.silu(value);
            try self.matvec(down, &w.expert_up, &w.expert_out, selected);
        }

        fn applyPle(self: *Self, layer: *const q4.Layer, token: u32) Error!void {
            const w = self.work;
            for (pleRows(self.plan, token, self.previous), 0..) |row, i| {
                try self.readRow(self.plan.ple_embedding, row, w.ple_input[i * q4.ple_width ..][0..q4.ple_width]);
            }
            try self.matvec(layer.get(.ple_key), &w.ple_input, &w.gate, 0);
            try self.matvec(layer.get(.ple_value), &w.ple_input, &w.ple_value, 0);
            try self.load(layer.get(.ple_norm_key), &w.gamma);
            for (0..q4.streams) |stream| {
                const at = stream * q4.hidden;
                normalize(w.gate[at..][0..q4.hidden], w.gate[at..][0..q4.hidden], w.gamma[at..][0..q4.hidden], self.plan.epsilon);
            }
            try self.load(layer.get(.ple_norm_query), &w.gamma);
            for (0..q4.streams) |stream| {
                const at = stream * q4.hidden;
                const query = w.normed[at..][0..q4.hidden];
                normalize(query, w.residual[at..][0..q4.hidden], w.gamma[at..][0..q4.hidden], self.plan.epsilon);
                var dot: f32 = 0;
                for (query, w.gate[at..][0..q4.hidden]) |a, b| dot += a * b;
                dot /= @sqrt(@as(f32, q4.hidden));
                const mag = @sqrt(@max(@abs(dot), 1.0e-6));
                const gate = sigmoid(if (dot < 0) -mag else if (dot > 0) mag else 0);
                for (w.ple_gated[at..][0..q4.hidden], &w.ple_value) |*dst, value| dst.* = gate * value;
            }
            try self.load(layer.get(.ple_norm_conv), &w.gamma);
            const slot = self.position % ple_history;
            for (0..q4.streams) |stream| {
                const at = stream * q4.hidden;
                normalize(w.ple_state[slot][at..][0..q4.hidden], w.ple_gated[at..][0..q4.hidden], w.gamma[at..][0..q4.hidden], self.plan.epsilon);
            }
            try self.load(layer.get(.ple_conv), &w.filters);
            for (&w.residual, &w.ple_gated, 0..) |*dst, value, channel| {
                var conv: f32 = 0;
                for (0..q4.ple_conv_kernel) |tap| {
                    const delay = (q4.ple_conv_kernel - 1 - tap) * q4.ple_ngram;
                    if (self.position >= delay) conv += w.ple_state[(self.position - delay) % ple_history][channel] * w.filters[channel * q4.ple_conv_kernel + tap];
                }
                dst.* += value + gdn.silu(conv);
            }
        }

        pub fn step(self: *Self, token: u32, logits: bool) Error![]const f32 {
            if (self.position >= context) return error.ContextCapacity;
            if (token >= q4.vocabulary) return error.InvalidToken;
            const w = self.work;
            try self.readRow(self.plan.token_embedding, token, w.residual[0..q4.hidden]);
            for (1..q4.streams) |stream| @memcpy(w.residual[stream * q4.hidden ..][0..q4.hidden], w.residual[0..q4.hidden]);
            var recurrent_slot: usize = 0;
            var attention_slot: usize = 0;
            for (self.plan.layers[0..q4.trunk_layers]) |*layer| {
                if (layer.ple) try self.applyPle(layer, token);
                try self.mix(layer.get(.hc_attn_norm), layer.get(.hc_attn_down_inject), layer.get(.hc_attn_up), true);
                if (layer.recurrent) {
                    if (recurrent_slot >= recurrent_count) return error.StateCapacity;
                    try self.recurrent(layer, recurrent_slot);
                    recurrent_slot += 1;
                } else {
                    if (attention_slot >= attention_count) return error.StateCapacity;
                    try self.attention(layer, attention_slot);
                    attention_slot += 1;
                }
                self.combine();
                try self.mix(layer.get(.hc_ffn_norm), layer.get(.hc_ffn_down_inject), layer.get(.hc_ffn_up), true);
                try self.feedForward(layer);
                self.combine();
            }
            self.previous[1] = self.previous[0];
            self.previous[0] = token;
            self.position += 1;
            if (!logits) return &.{};
            try self.mix(self.plan.head_norm, self.plan.head_down, self.plan.head_up, false);
            try self.matvec(self.plan.output, &w.mixed, &w.logits, 0);
            return &w.logits;
        }
    };
}
