//! Which tensors a GGUF file of a model has and which checkpoint tensors they
//! are made of, for the model families our engines run.
//!
//! Names, layouts and the reordering of value heads follow the converters of
//! llama.cpp (conversion/qwen.py, qwen4exp.py, lfm3.py; MIT License, Copyright
//! (c) 2023-2026 The ggml authors; the licence text is in quantize.sig), so
//! other programs can read the files too.
const std = @import("std");
const catalog = @import("catalog.sig");
const convert = @import("convert.sig");
const json = @import("json_view.sig");
const mix = @import("mix.sig");
const storage = @import("storage.sig");
const Out = convert.Out;

pub const Arch = enum {
    qwen35,
    qwen4exp,
    lfm3,
    llama,
    qwen2,
    qwen3,
    qwen2moe,
    qwen3moe,
    granite,
    granitemoe,
    phi3,
    gemma2,
    gemma3,

    pub fn name(a: Arch) []const u8 {
        return @tagName(a);
    }
    /// Attention and a gated feed-forward part, or experts, in every layer.
    pub fn plain(a: Arch) bool {
        return a != .qwen35 and a != .qwen4exp and a != .lfm3;
    }
    /// Files that hold queries and keys with the turned pairs side by side.
    pub fn paired(a: Arch) bool {
        return a == .llama or a == .granite or a == .granitemoe;
    }
    pub fn gemma(a: Arch) bool {
        return a == .gemma2 or a == .gemma3;
    }
    /// The families with linear attention layers.
    pub fn mixed(a: Arch) bool {
        return a == .qwen35 or a == .qwen4exp;
    }
};

pub const Error = error{
    ModelConfigBad,
    ModelUnsupported,
    ModelQuantized,
    ModelTensorMissing,
    ModelTensorUnknown,
    ModelShapeWrong,
} || storage.Error || catalog.Error;

pub const Config = struct {
    root: json.Value,
    text: json.Value,
    arch: Arch,
    /// Name of the setting or tensor that stopped the work.
    trouble: []const u8 = "",

    pub fn read(source: []const u8, trouble: *[]const u8) Error!Config {
        const root = json.Value.parse(source) orelse return error.ModelConfigBad;
        const text = root.get("text_config") orelse root.get("lfm") orelse root;
        trouble.* = "architectures";
        var label: []const u8 = "";
        if (root.get("architectures")) |list| {
            var it = list.items();
            if (it.next()) |first| label = first.word() orelse "";
        }
        if (label.len == 0) label = (root.get("model_type") orelse return error.ModelConfigBad).word() orelse return error.ModelConfigBad;
        trouble.* = label;
        const known = [_]struct { []const u8, Arch }{
            .{ "Qwen3_5ForConditionalGeneration", .qwen35 },    .{ "Qwen3_5ForCausalLM", .qwen35 },
            .{ "Qwen3_5TextModel", .qwen35 },                   .{ "qwen3_5", .qwen35 },
            .{ "Qwen4ExpForConditionalGeneration", .qwen4exp }, .{ "Qwen4ExpForCausalLM", .qwen4exp },
            .{ "Qwen4MoeForConditionalGeneration", .qwen4exp }, .{ "Qwen4MoeForCausalLM", .qwen4exp },
            .{ "Qwen4ForConditionalGeneration", .qwen4exp },    .{ "Qwen4ForCausalLM", .qwen4exp },
            .{ "Lfm3ForCausalLM", .lfm3 },                      .{ "Lfm3VlForConditionalGeneration", .lfm3 },
            .{ "Lfm3OmniForConditionalGeneration", .lfm3 },     .{ "Lfm3AudioForConditionalGeneration", .lfm3 },
            .{ "LlamaForCausalLM", .llama },                    .{ "llama", .llama },
            .{ "MistralForCausalLM", .llama },                  .{ "mistral", .llama },
            // Mixtral files are those of a llama with experts.
            .{ "MixtralForCausalLM", .llama },                  .{ "mixtral", .llama },
            .{ "Qwen2MoeForCausalLM", .qwen2moe },              .{ "qwen2_moe", .qwen2moe },
            .{ "Qwen3MoeForCausalLM", .qwen3moe },              .{ "qwen3_moe", .qwen3moe },
            .{ "GraniteMoeForCausalLM", .granitemoe },          .{ "granitemoe", .granitemoe },
            .{ "Qwen2ForCausalLM", .qwen2 },                    .{ "qwen2", .qwen2 },
            .{ "Qwen3ForCausalLM", .qwen3 },                    .{ "qwen3", .qwen3 },
            .{ "MixtralForCausalLM", .llama },                  .{ "mixtral", .llama },
            .{ "Qwen3MoeForCausalLM", .qwen3moe },              .{ "qwen3_moe", .qwen3moe },
            .{ "GraniteForCausalLM", .granite },                .{ "granite", .granite },
            .{ "GraniteMoeForCausalLM", .granitemoe },          .{ "granitemoe", .granitemoe },
            .{ "Phi3ForCausalLM", .phi3 },                      .{ "phi3", .phi3 },
            .{ "Gemma2ForCausalLM", .gemma2 },                  .{ "gemma2", .gemma2 },
            .{ "Gemma3ForCausalLM", .gemma3 },                  .{ "gemma3_text", .gemma3 },
            .{ "Gemma3ForConditionalGeneration", .gemma3 },     .{ "gemma3", .gemma3 },
            // The same layers; it writes in blocks, which its token for a blank tells.
            .{ "SDARForCausalLM", .qwen3 },                     .{ "sdar", .qwen3 },
        };
        const arch = for (known) |k| {
            if (std.mem.eql(u8, k[0], label)) break k[1];
        } else return error.ModelUnsupported;
        var c = Config{ .root = root, .text = text, .arch = arch };
        if (c.get("quantization_config") != null) {
            trouble.* = "quantization_config";
            return error.ModelQuantized;
        }
        return c;
    }
    pub fn get(c: *const Config, key: []const u8) ?json.Value {
        return c.text.get(key) orelse c.root.get(key) orelse c.usual(key);
    }
    /// What a file may leave out, because it is as usual with its kind
    /// (configuration_gemma2.py and configuration_gemma3.py of transformers,
    /// Apache License 2.0).
    fn usual(c: *const Config, key: []const u8) ?json.Value {
        if (!c.arch.gemma()) return null;
        if (std.mem.eql(u8, key, "tie_word_embeddings")) return .{ .raw = "true" };
        if (std.mem.eql(u8, key, "sliding_window")) return .{ .raw = "4096" };
        if (std.mem.eql(u8, key, "query_pre_attn_scalar")) return .{ .raw = "256" };
        if (std.mem.eql(u8, key, "rms_norm_eps")) return .{ .raw = "1e-6" };
        if (std.mem.eql(u8, key, "head_dim")) return .{ .raw = "256" };
        if (c.arch != .gemma3) return null;
        for ([_][2][]const u8{
            .{ "vocab_size", "262208" },          .{ "num_attention_heads", "8" },    .{ "num_key_value_heads", "4" },
            .{ "rope_theta", "1000000" },       .{ "rope_local_base_freq", "10000" },
            .{ "max_position_embeddings", "131072" }, .{ "sliding_window_pattern", "6" },
        }) |x| if (std.mem.eql(u8, key, x[0])) return .{ .raw = x[1] };
        return null;
    }
    /// The first of several names a setting goes by.
    pub fn any(c: *const Config, keys: []const []const u8) ?json.Value {
        for (keys) |k| if (c.get(k)) |v| return v;
        return null;
    }
    pub fn size(c: *Config, key: []const u8) Error!u64 {
        c.trouble = key;
        const v = (c.get(key) orelse return error.ModelConfigBad).int() orelse return error.ModelConfigBad;
        if (v < 0 or v > 1 << 40) return error.ModelConfigBad;
        return @intCast(v);
    }
    pub fn sizeOr(c: *Config, key: []const u8, other: u64) Error!u64 {
        return if (c.get(key) == null) other else c.size(key);
    }
    pub fn layers(c: *Config) Error!u32 {
        const n = try c.size("num_hidden_layers");
        if (n == 0 or n > 4096) return error.ModelConfigBad;
        return @intCast(n);
    }
    /// Key and value heads; without the setting, as many as there are heads.
    pub fn valueHeads(c: *Config) Error!u32 {
        const n = try c.size(if (c.get("num_key_value_heads") != null) "num_key_value_heads" else "num_attention_heads");
        return std.math.cast(u31, n) orelse error.ModelConfigBad;
    }
    /// Numbers per head.
    pub fn head(c: *Config) Error!u64 {
        if (c.get("head_dim") != null) return c.size("head_dim");
        const width = try c.size("hidden_size");
        const n = try c.size("num_attention_heads");
        if (n == 0 or width % n != 0) return error.ModelConfigBad;
        return width / n;
    }
    /// A count of heads, never zero.
    pub fn headCount(c: *Config, key: []const u8) Error!u64 {
        const n = try c.size(key);
        return if (n == 0) error.ModelConfigBad else n;
    }
    /// How many numbers of a head turn with their place.
    pub fn turned(c: *Config) Error!u64 {
        const all = try c.head();
        const v = c.get("partial_rotary_factor") orelse return all;
        c.trouble = "partial_rotary_factor";
        const share = v.float() orelse return error.ModelConfigBad;
        if (!(share > 0 and share <= 1)) return error.ModelConfigBad;
        return @intFromFloat(@as(f64, @floatFromInt(all)) * share);
    }
    /// Rotation settings; older files keep the base elsewhere.
    pub fn rope(c: *const Config) ?json.Value {
        return c.any(&.{ "rope_parameters", "rope_scaling" });
    }
    pub fn ropeIs(c: *const Config, kind: []const u8) bool {
        const r = c.rope() orelse return false;
        const t = r.get("rope_type") orelse r.get("type") orelse return false;
        return t.is(kind);
    }
    /// The kind of layer `i`, if the file names them.
    pub fn layerType(c: *const Config, i: usize) ?[]const u8 {
        var it = (c.get("layer_types") orelse return null).items();
        var k: usize = 0;
        while (it.next()) |v| : (k += 1) if (k == i) return v.word();
        return null;
    }
    pub fn isLinear(c: *Config, i: usize) Error!bool {
        if (c.layerType(i)) |t| return std.mem.eql(u8, t, "linear_attention");
        const every = try c.sizeOr("full_attention_interval", 4);
        return every == 0 or (i + 1) % every != 0;
    }
};

pub const Map = struct {
    tensors: []Out,
    /// Layers of the file, the extra prediction layers included.
    blocks: u32,
    /// Extra prediction layers (MTP) in the file.
    extra: u32 = 0,
    /// Row length of the n-gram table, or 0.
    ngram_width: u64 = 0,
    /// Source tensors left out: vision and sound towers, position caches.
    skipped: u32 = 0,
    trouble: []const u8 = "",
};

const Mapper = struct {
    files: *const catalog.Catalog,
    config: *Config,
    space: *storage.Storage,
    used: []bool,
    outs: []Out,
    n: usize = 0,
    prefix: []const u8 = "",
    trouble: []const u8 = "",
    buf: [512]u8 = undefined,

    fn find(m: *Mapper, comptime format: []const u8, args: anytype) ?u32 {
        const name = std.fmt.bufPrint(&m.buf, format, args) catch return null;
        return m.files.find(name);
    }
    fn missing(m: *Mapper, comptime format: []const u8, args: anytype) Error {
        m.trouble = try m.space.print(format, args);
        return error.ModelTensorMissing;
    }
    fn push(m: *Mapper, out: Out) Error!*Out {
        if (m.n == m.outs.len) return error.WorkspaceFull;
        m.outs[m.n] = out;
        m.outs[m.n].name = try m.space.copy(out.name);
        m.n += 1;
        return &m.outs[m.n - 1];
    }
    fn pieces(m: *Mapper, list: []const convert.Piece) Error![]const convert.Piece {
        const own = try m.space.take(convert.Piece, list.len);
        @memcpy(own, list);
        return own;
    }
    fn whole(m: *Mapper, tensor: u32, order: convert.Order) convert.Piece {
        m.used[tensor] = true;
        return .{ .tensor = tensor, .rows = m.files.tensors[tensor].rows(), .order = order };
    }
    /// One output that is one source tensor; dimensions of size one between
    /// the others go away when `flat`.
    fn one(m: *Mapper, name: []const u8, tensor: u32, order: convert.Order, flat: bool) Error!*Out {
        const t = &m.files.tensors[tensor];
        var out = Out{ .name = name, .n_dims = 0, .pieces = try m.pieces(&.{m.whole(tensor, order)}) };
        var d = t.n_dims;
        while (d > 0) {
            d -= 1;
            if (flat and t.shape[d] == 1) continue;
            if (out.n_dims == 4) {
                m.trouble = t.name;
                return error.ModelShapeWrong;
            }
            out.dims[out.n_dims] = t.shape[d];
            out.n_dims += 1;
        }
        if (out.n_dims == 0) out.n_dims = 1;
        return m.push(out);
    }

    /// The plain case: `from` under the layer's source prefix becomes `to`.
    fn move(m: *Mapper, to: []const u8, prefix: []const u8, from: []const u8) Error!bool {
        var any = false;
        for ([_][]const u8{ ".weight", ".bias" }) |ending| {
            const t = m.find("{s}{s}{s}", .{ prefix, from, ending }) orelse continue;
            var name: [128]u8 = undefined;
            const flat = std.mem.indexOf(u8, from, "conv") != null and m.files.tensors[t].n_dims > 2;
            const out = try m.one(std.fmt.bufPrint(&name, "{s}{s}", .{ to, ending }) catch return error.WorkspaceFull, t, .{}, flat);
            if (ending[1] == 'w' and (m.config.arch.mixed() or m.config.arch.gemma()) and centred(from)) out.change = .plus_one;
            any = true;
        }
        return any;
    }
    /// Norm weights that are stored as the distance from one.
    fn centred(module: []const u8) bool {
        if (std.mem.eql(u8, module, "linear_attn.norm")) return false;
        return std.mem.endsWith(u8, module, "norm") or std.mem.startsWith(u8, module, "ple.norm_") or std.mem.startsWith(u8, module, "mtp.pre_fc_norm") or std.mem.startsWith(u8, module, "pre_fc_norm");
    }
    fn maybe(m: *Mapper, layer: u32, prefix: []const u8, table: []const [2][]const u8) Error!void {
        var name: [96]u8 = undefined;
        for (table) |row| _ = try m.move(std.fmt.bufPrint(&name, "blk.{d}.{s}", .{ layer, row[0] }) catch unreachable, prefix, row[1]);
    }
    fn need(m: *Mapper, layer: u32, prefix: []const u8, table: []const [2][]const u8) Error!void {
        var name: [96]u8 = undefined;
        for (table) |row| if (!try m.move(std.fmt.bufPrint(&name, "blk.{d}.{s}", .{ layer, row[0] }) catch unreachable, prefix, row[1])) {
            return m.missing("{s}{s}.weight", .{ prefix, row[1] });
        };
    }
    fn must(m: *Mapper, prefix: []const u8, from: []const u8) Error!u32 {
        return m.find("{s}{s}", .{ prefix, from }) orelse m.missing("{s}{s}", .{ prefix, from });
    }

    /// Two matrices with the same input written as one, first over second.
    fn stack(m: *Mapper, layer: u32, to: []const u8, first: convert.Piece, second: convert.Piece) Error!void {
        const a = &m.files.tensors[first.tensor];
        const b = &m.files.tensors[second.tensor];
        if (a.n_dims != 2 or b.n_dims != 2 or a.shape[1] != b.shape[1]) {
            m.trouble = b.name;
            return error.ModelShapeWrong;
        }
        var name: [96]u8 = undefined;
        _ = try m.push(.{
            .name = std.fmt.bufPrint(&name, "blk.{d}.{s}.weight", .{ layer, to }) catch unreachable,
            .dims = .{ a.shape[1], first.rows + second.rows, 1, 1 },
            .n_dims = 2,
            .pieces = try m.pieces(&.{ first, second }),
        });
    }

    /// The gated delta net layer both Qwen families share. `merged` writes
    /// the matrices that read the same input as one.
    fn linear(m: *Mapper, layer: u32, prefix: []const u8, merged: bool) Error!void {
        const c = m.config;
        const keys = try c.size("linear_num_key_heads");
        const values = try c.size("linear_num_value_heads");
        const key_dim = try c.size("linear_key_head_dim");
        const value_dim = try c.size("linear_value_head_dim");
        if (keys == 0 or values % keys != 0 or value_dim == 0) return error.ModelConfigBad;
        const start = 2 * keys * key_dim;
        const wide = convert.Order{ .keys = keys, .per_key = values / keys, .head = value_dim };
        const after = convert.Order{ .start = start, .keys = keys, .per_key = values / keys, .head = value_dim };
        const single = convert.Order{ .keys = keys, .per_key = values / keys, .head = 1 };
        const qkv = try m.must(prefix, "linear_attn.in_proj_qkv.weight");
        const z = try m.must(prefix, "linear_attn.in_proj_z.weight");
        const a = try m.must(prefix, "linear_attn.in_proj_a.weight");
        const b = try m.must(prefix, "linear_attn.in_proj_b.weight");
        const conv = try m.must(prefix, "linear_attn.conv1d.weight");
        const out = try m.must(prefix, "linear_attn.out_proj.weight");
        const log = try m.must(prefix, "linear_attn.A_log");
        const step = try m.must(prefix, "linear_attn.dt_bias");
        for ([_]struct { u32, u64 }{
            .{ qkv, start + values * value_dim },  .{ z, values * value_dim }, .{ a, values }, .{ b, values },
            .{ conv, start + values * value_dim },
        }) |x| if (m.files.tensors[x[0]].shape[0] != x[1] or m.files.tensors[x[0]].n_dims < 2) {
            m.trouble = m.files.tensors[x[0]].name;
            return error.ModelShapeWrong;
        };
        for ([_]struct { u32, u64 }{ .{ log, values }, .{ step, values }, .{ out, values * value_dim } }) |x| if (m.files.tensors[x[0]].cols() != x[1]) {
            m.trouble = m.files.tensors[x[0]].name;
            return error.ModelShapeWrong;
        };
        var name: [96]u8 = undefined;
        if (merged) {
            try m.stack(layer, "attn_qkv_gate", m.whole(qkv, after), m.whole(z, wide));
            try m.stack(layer, "ssm_beta_alpha", m.whole(b, single), m.whole(a, single));
        } else {
            _ = try m.one(std.fmt.bufPrint(&name, "blk.{d}.attn_qkv.weight", .{layer}) catch unreachable, qkv, after, false);
            _ = try m.one(std.fmt.bufPrint(&name, "blk.{d}.attn_gate.weight", .{layer}) catch unreachable, z, wide, false);
            _ = try m.one(std.fmt.bufPrint(&name, "blk.{d}.ssm_beta.weight", .{layer}) catch unreachable, b, single, false);
            _ = try m.one(std.fmt.bufPrint(&name, "blk.{d}.ssm_alpha.weight", .{layer}) catch unreachable, a, single, false);
        }
        _ = try m.one(std.fmt.bufPrint(&name, "blk.{d}.ssm_conv1d.weight", .{layer}) catch unreachable, conv, after, true);
        (try m.one(std.fmt.bufPrint(&name, "blk.{d}.ssm_out.weight", .{layer}) catch unreachable, out, .{}, false)).columns = wide;
        const s = try m.one(std.fmt.bufPrint(&name, "blk.{d}.ssm_a", .{layer}) catch unreachable, log, .{}, false);
        s.columns = single;
        s.change = .minus_exp;
        (try m.one(std.fmt.bufPrint(&name, "blk.{d}.ssm_dt.bias", .{layer}) catch unreachable, step, .{}, false)).columns = single;
        try m.need(layer, prefix, &.{.{ "ssm_norm", "linear_attn.norm" }});
    }

    fn qwenLayer(m: *Mapper, layer: u32, prefix: []const u8, is_linear: bool, merged: bool) Error!void {
        if (is_linear) return m.linear(layer, prefix, merged);
        try m.need(layer, prefix, &.{ .{ "attn_q", "self_attn.q_proj" }, .{ "attn_k", "self_attn.k_proj" }, .{ "attn_v", "self_attn.v_proj" }, .{ "attn_output", "self_attn.o_proj" } });
        try m.maybe(layer, prefix, &.{ .{ "attn_q_norm", "self_attn.q_norm" }, .{ "attn_k_norm", "self_attn.k_norm" }, .{ "attn_gate", "self_attn.gate_proj" } });
    }

    fn qwen35(m: *Mapper, layers: u32, extra: u32) Error!void {
        if (!try m.move("output_norm", m.prefix, "norm")) return m.missing("{s}norm.weight", .{m.prefix});
        for (0..layers + extra) |i| {
            const layer: u32 = @intCast(i);
            const prefix = if (i < layers) try m.space.print("{s}layers.{d}.", .{ m.prefix, i }) else try m.space.print("{s}layers.{d}.", .{ m.mtp(), i - layers });
            try m.need(layer, prefix, &.{ .{ "attn_norm", "input_layernorm" }, .{ "post_attention_norm", "post_attention_layernorm" }, .{ "ffn_gate", "mlp.gate_proj" }, .{ "ffn_up", "mlp.up_proj" }, .{ "ffn_down", "mlp.down_proj" } });
            try m.qwenLayer(layer, prefix, i < layers and try m.config.isLinear(i), false);
        }
        if (extra > 0) try m.need(layers, m.mtp(), &.{ .{ "nextn.eh_proj", "fc" }, .{ "nextn.enorm", "pre_fc_norm_embedding" }, .{ "nextn.hnorm", "pre_fc_norm_hidden" }, .{ "nextn.shared_head_norm", "norm" } });
    }

    fn mtp(m: *Mapper) []const u8 {
        return if (m.find("model.mtp.layers.0.input_layernorm.weight", .{}) != null or m.find("model.mtp.layers.0.self_attn.q_proj.weight", .{}) != null) "model.mtp." else "mtp.";
    }

    fn hyper(m: *Mapper, layer: u32, prefix: []const u8, from: []const u8, to: []const u8) Error!void {
        var name: [64]u8 = undefined;
        var source: [64]u8 = undefined;
        for ([_][2][]const u8{ .{ "norm", "hc_norm" }, .{ "up", "input_mix_weight_up" } }) |x| {
            try m.need(layer, prefix, &.{.{
                std.fmt.bufPrint(&name, "{s}_{s}", .{ to, x[0] }) catch unreachable,
                std.fmt.bufPrint(&source, "{s}.{s}", .{ from, x[1] }) catch unreachable,
            }});
        }
        const down = m.find("{s}{s}.input_mix_weight_down.weight", .{ prefix, from }) orelse return m.missing("{s}{s}.input_mix_weight_down.weight", .{ prefix, from });
        const inject = m.find("{s}{s}.block_inject_weight.weight", .{ prefix, from }) orelse return m.missing("{s}{s}.block_inject_weight.weight", .{ prefix, from });
        try m.stack(layer, std.fmt.bufPrint(&name, "{s}_down_inject", .{to}) catch unreachable, m.whole(down, .{}), m.whole(inject, .{}));
    }

    /// Per-expert matrices become one tensor with the experts as third size.
    /// `own` names the parts of an expert, and the matrices that hold gate and
    /// up of all experts and what leads back of all.
    fn experts(m: *Mapper, layer: u32, prefix: []const u8, own: struct {
        at: []const u8 = "mlp.experts",
        gate: []const u8 = "gate_proj",
        up: []const u8 = "up_proj",
        down: []const u8 = "down_proj",
        both: []const u8 = "mlp.experts.gate_up_proj",
        back: []const u8 = "mlp.experts.down_proj",
    }) Error!void {
        var name: [96]u8 = undefined;
        const Kind = struct { []const u8, []const u8 };
        if (m.find("{s}{s}", .{ prefix, own.both }) orelse m.find("{s}{s}.weight", .{ prefix, own.both })) |both| {
            const t = &m.files.tensors[both];
            if (t.n_dims != 3 or t.shape[1] % 2 != 0) {
                m.trouble = t.name;
                return error.ModelShapeWrong;
            }
            m.used[both] = true;
            const half = t.shape[1] / 2;
            for ([_][]const u8{ "ffn_gate_exps", "ffn_up_exps" }, 0..) |to, k| {
                const parts = try m.space.take(convert.Piece, @intCast(t.shape[0]));
                for (parts, 0..) |*p, e| p.* = .{ .tensor = both, .first = (2 * e + k) * half, .rows = half };
                _ = try m.push(.{ .name = std.fmt.bufPrint(&name, "blk.{d}.{s}.weight", .{ layer, to }) catch unreachable, .dims = .{ t.shape[2], half, t.shape[0], 1 }, .n_dims = 3, .pieces = parts });
            }
            const down = m.find("{s}{s}", .{ prefix, own.back }) orelse m.find("{s}{s}.weight", .{ prefix, own.back }) orelse return m.missing("{s}{s}.weight", .{ prefix, own.back });
            _ = try m.one(std.fmt.bufPrint(&name, "blk.{d}.ffn_down_exps.weight", .{layer}) catch unreachable, down, .{}, false);
            return;
        }
        for ([_]Kind{ .{ "ffn_gate_exps", own.gate }, .{ "ffn_up_exps", own.up }, .{ "ffn_down_exps", own.down } }) |kind| {
            const to = std.fmt.bufPrint(&name, "blk.{d}.{s}.weight", .{ layer, kind[0] }) catch unreachable;
            if (m.find("{s}{s}.{s}", .{ prefix, own.at, kind[1] }) orelse m.find("{s}{s}.{s}.weight", .{ prefix, own.at, kind[1] })) |t| {
                _ = try m.one(to, t, .{}, false);
                continue;
            }
            m.config.trouble = "num_experts";
            const n = (m.config.any(&.{ "num_local_experts", "num_experts" }) orelse return error.ModelConfigBad).int() orelse return error.ModelConfigBad;
            if (n < 1 or n > 65536) return error.ModelConfigBad;
            const parts = try m.space.take(convert.Piece, @intCast(n));
            for (parts, 0..) |*p, e| {
                const t = m.find("{s}{s}.{d}.{s}.weight", .{ prefix, own.at, e, kind[1] }) orelse return m.missing("{s}{s}.{d}.{s}.weight", .{ prefix, own.at, e, kind[1] });
                p.* = m.whole(t, .{});
                const first = &m.files.tensors[parts[0].tensor];
                if (m.files.tensors[t].n_dims != 2 or !std.mem.eql(u64, first.dims(), m.files.tensors[t].dims())) {
                    m.trouble = m.files.tensors[t].name;
                    return error.ModelShapeWrong;
                }
            }
            const first = &m.files.tensors[parts[0].tensor];
            _ = try m.push(.{ .name = to, .dims = .{ first.shape[1], first.shape[0], parts.len, 1 }, .n_dims = 3, .pieces = parts });
        }
    }

    fn qwen4(m: *Mapper, layers: u32, extra: u32) Error!void {
        const heads = try m.config.size("indexer_n_heads") * try m.config.size("indexer_head_dim");
        for (0..layers + extra) |i| {
            const layer: u32 = @intCast(i);
            const prefix = if (i < layers) try m.space.print("{s}layers.{d}.", .{ m.prefix, i }) else try m.space.print("{s}layers.{d}.", .{ m.mtp(), i - layers });
            try m.hyper(layer, prefix, "attn_hyper_connection", "hc_attn");
            try m.hyper(layer, prefix, "mlp_hyper_connection", "hc_ffn");
            const is_linear = i < layers and try m.config.isLinear(i);
            try m.qwenLayer(layer, prefix, is_linear, true);
            if (!is_linear) {
                const qk = try m.must(prefix, "self_attn.indexer.index_qk_proj.weight");
                const t = &m.files.tensors[qk];
                if (t.n_dims != 2 or t.shape[0] <= heads) {
                    m.trouble = t.name;
                    return error.ModelShapeWrong;
                }
                m.used[qk] = true;
                var name: [96]u8 = undefined;
                _ = try m.push(.{ .name = std.fmt.bufPrint(&name, "blk.{d}.indexer.q_proj.weight", .{layer}) catch unreachable, .dims = .{ t.shape[1], heads, 1, 1 }, .n_dims = 2, .pieces = try m.pieces(&.{.{ .tensor = qk, .rows = heads }}) });
                _ = try m.push(.{ .name = std.fmt.bufPrint(&name, "blk.{d}.indexer.k_proj.weight", .{layer}) catch unreachable, .dims = .{ t.shape[1], t.shape[0] - heads, 1, 1 }, .n_dims = 2, .pieces = try m.pieces(&.{.{ .tensor = qk, .first = heads, .rows = t.shape[0] - heads }}) });
                try m.need(layer, prefix, &.{ .{ "indexer.q_norm", "self_attn.indexer.q_layernorm" }, .{ "indexer.k_norm", "self_attn.indexer.k_layernorm" } });
            }
            if (m.find("{s}mlp.gate.weight", .{prefix}) != null) {
                try m.need(layer, prefix, &.{.{ "ffn_gate_inp", "mlp.gate" }});
                try m.experts(layer, prefix, .{});
                try m.maybe(layer, prefix, &.{ .{ "ffn_gate_inp_shexp", "mlp.shared_expert_gate" }, .{ "ffn_gate_shexp", "mlp.shared_expert.gate_proj" }, .{ "ffn_up_shexp", "mlp.shared_expert.up_proj" }, .{ "ffn_down_shexp", "mlp.shared_expert.down_proj" } });
            } else try m.need(layer, prefix, &.{ .{ "ffn_gate", "mlp.gate_proj" }, .{ "ffn_up", "mlp.up_proj" }, .{ "ffn_down", "mlp.down_proj" } });
            try m.maybe(layer, prefix, &.{ .{ "ple_key", "ple.key_proj" }, .{ "ple_value", "ple.value_proj" }, .{ "ple_norm_key", "ple.norm_key" }, .{ "ple_norm_query", "ple.norm_query" }, .{ "ple_norm_conv", "ple.norm_conv" }, .{ "ple_conv1d", "ple.conv1d" } });
        }
        for ([_][2][]const u8{ .{ "output_hc_norm", "hyper_connection_mixer.hc_norm" }, .{ "output_hc_down", "hyper_connection_mixer.input_mix_weight_down" }, .{ "output_hc_up", "hyper_connection_mixer.input_mix_weight_up" } }) |x| {
            if (!try m.move(x[0], m.prefix, x[1])) return m.missing("{s}{s}.weight", .{ m.prefix, x[1] });
        }
        if (extra > 0) {
            const p = m.mtp();
            const e = try m.must(p, "fc_embedding.weight");
            const h = try m.must(p, "fc_hidden.weight");
            const te = &m.files.tensors[e];
            const th = &m.files.tensors[h];
            if (te.n_dims != 2 or th.n_dims != 2 or te.shape[0] != th.shape[0]) {
                m.trouble = th.name;
                return error.ModelShapeWrong;
            }
            var name: [96]u8 = undefined;
            _ = m.whole(h, .{});
            _ = try m.push(.{ .name = std.fmt.bufPrint(&name, "blk.{d}.nextn.eh_proj.weight", .{layers}) catch unreachable, .dims = .{ te.shape[1] + th.shape[1], te.shape[0], 1, 1 }, .n_dims = 2, .pieces = try m.pieces(&.{m.whole(e, .{})}), .beside = h });
            try m.need(layers, p, &.{ .{ "nextn.enorm", "pre_fc_norm_embedding" }, .{ "nextn.hnorm", "pre_fc_norm_hidden" }, .{ "nextn.hc_head_norm", "hyper_connection_mixer.hc_norm" }, .{ "nextn.hc_head_down", "hyper_connection_mixer.input_mix_weight_down" }, .{ "nextn.hc_head_up", "hyper_connection_mixer.input_mix_weight_up" } });
        }
    }

    /// The n-gram table comes in numbered parts, in any file order.
    fn ngrams(m: *Mapper) Error!u64 {
        var parts: usize = 0;
        for (m.files.tensors) |t| if (shardOf(t.name) != null) {
            parts += 1;
        };
        if (parts == 0) return 0;
        const list_ = try m.space.take(convert.Piece, parts);
        const seen = try m.space.take(bool, parts);
        @memset(seen, false);
        var width: u64 = 0;
        var rows: u64 = 0;
        for (m.files.tensors, 0..) |*t, i| {
            const k = shardOf(t.name) orelse continue;
            m.trouble = t.name;
            if (k >= parts or seen[k]) return error.ModelTensorMissing;
            if (t.n_dims != 2 or (width != 0 and t.shape[1] != width)) return error.ModelShapeWrong;
            seen[k] = true;
            width = t.shape[1];
            rows += t.shape[0];
            list_[k] = m.whole(@intCast(i), .{});
        }
        if (try m.config.sizeOr("split_ngram_parts", parts) != parts) return error.ModelTensorMissing;
        _ = try m.push(.{ .name = "per_layer_token_embd.weight", .dims = .{ width, rows, 1, 1 }, .n_dims = 2, .pieces = list_ });
        return width;
    }
    fn shardOf(name: []const u8) ?usize {
        const mark = ".ngram_embedding.shard_";
        const at = std.mem.indexOf(u8, name, mark) orelse return null;
        const tail = name[at + mark.len ..];
        return std.fmt.parseInt(usize, tail[0 .. std.mem.indexOfScalar(u8, tail, '.') orelse tail.len], 10) catch null;
    }

    /// Queries or keys, whose rotated pairs llama files keep side by side.
    fn paired(m: *Mapper, layer: u32, to: []const u8, prefix: []const u8, from: []const u8, heads: u64, head: u64) Error!void {
        const order = convert.Order{ .keys = 2, .per_key = head / 2, .head = 1, .block = head };
        const t = try m.must(prefix, from);
        const s = &m.files.tensors[t];
        if (s.n_dims != 2 or head == 0 or head % 2 != 0 or s.shape[0] != heads * head) {
            m.trouble = s.name;
            return error.ModelShapeWrong;
        }
        var name: [96]u8 = undefined;
        _ = try m.one(std.fmt.bufPrint(&name, "blk.{d}.{s}.weight", .{ layer, to }) catch unreachable, t, order, false);
        const b = m.find("{s}{s}bias", .{ prefix, from[0 .. from.len - "weight".len] }) orelse return;
        if (m.files.tensors[b].count() != heads * head) {
            m.trouble = m.files.tensors[b].name;
            return error.ModelShapeWrong;
        }
        (try m.one(std.fmt.bufPrint(&name, "blk.{d}.{s}.bias", .{ layer, to }) catch unreachable, b, .{}, false)).columns = order;
    }

    fn plain(m: *Mapper, layers: u32) Error!void {
        const c = m.config;
        const act = if (c.arch.gemma()) c.any(&.{ "hidden_activation", "hidden_act" }) else c.get("hidden_act");
        if (act) |v| if (v.word()) |word| if (if (c.arch.gemma()) !std.mem.eql(u8, word, "gelu_pytorch_tanh") else !std.mem.eql(u8, word, "silu") and !std.mem.eql(u8, word, "swish")) {
            c.trouble = "hidden_act";
            return error.ModelUnsupported;
        };
        try m.asOthers(layers);
        if (!try m.move("output_norm", m.prefix, "norm")) return m.missing("{s}norm.weight", .{m.prefix});
        for (0..layers) |i| {
            const layer: u32 = @intCast(i);
            const prefix = try m.space.print("{s}layers.{d}.", .{ m.prefix, i });
            if (c.arch == .phi3) {
                try m.need(layer, prefix, &.{
                    .{ "attn_norm", "input_layernorm" },         .{ "attn_qkv", "self_attn.qkv_proj" }, .{ "attn_output", "self_attn.o_proj" },
                    .{ "ffn_norm", "post_attention_layernorm" }, .{ "ffn_up", "mlp.gate_up_proj" },     .{ "ffn_down", "mlp.down_proj" },
                });
                continue;
            }
            if (c.arch.paired()) {
                try m.paired(layer, "attn_q", prefix, "self_attn.q_proj.weight", try c.size("num_attention_heads"), try c.head());
                try m.paired(layer, "attn_k", prefix, "self_attn.k_proj.weight", try c.valueHeads(), try c.head());
            } else try m.need(layer, prefix, &.{ .{ "attn_q", "self_attn.q_proj" }, .{ "attn_k", "self_attn.k_proj" } });
            if (c.arch == .qwen3 or c.arch == .qwen3moe or c.arch == .gemma3) try m.need(layer, prefix, &.{ .{ "attn_q_norm", "self_attn.q_norm" }, .{ "attn_k_norm", "self_attn.k_norm" } });
            try m.need(layer, prefix, &.{ .{ "attn_norm", "input_layernorm" }, .{ "attn_v", "self_attn.v_proj" }, .{ "attn_output", "self_attn.o_proj" } });
            if (c.arch.gemma()) {
                try m.need(layer, prefix, &.{ .{ "post_attention_norm", "post_attention_layernorm" }, .{ "ffn_norm", "pre_feedforward_layernorm" }, .{ "post_ffw_norm", "post_feedforward_layernorm" } });
            } else try m.need(layer, prefix, &.{.{ "ffn_norm", "post_attention_layernorm" }});
            if (m.find("{s}block_sparse_moe.router.layer.weight", .{prefix}) != null) {
                try m.need(layer, prefix, &.{.{ "ffn_gate_inp", "block_sparse_moe.router.layer" }});
                try m.experts(layer, prefix, .{ .both = "block_sparse_moe.input_linear", .back = "block_sparse_moe.output_linear" });
            } else if (m.find("{s}block_sparse_moe.gate.weight", .{prefix}) != null) {
                try m.need(layer, prefix, &.{.{ "ffn_gate_inp", "block_sparse_moe.gate" }});
                try m.experts(layer, prefix, .{ .at = "block_sparse_moe.experts", .gate = "w1", .up = "w3", .down = "w2" });
            } else if ((c.arch == .qwen2moe or c.arch == .qwen3moe) and m.find("{s}mlp.gate.weight", .{prefix}) != null) {
                try m.need(layer, prefix, &.{.{ "ffn_gate_inp", "mlp.gate" }});
                try m.experts(layer, prefix, .{});
                if (c.arch == .qwen2moe) try m.need(layer, prefix, &.{ .{ "ffn_gate_inp_shexp", "mlp.shared_expert_gate" }, .{ "ffn_gate_shexp", "mlp.shared_expert.gate_proj" }, .{ "ffn_up_shexp", "mlp.shared_expert.up_proj" }, .{ "ffn_down_shexp", "mlp.shared_expert.down_proj" } });
            } else try m.need(layer, prefix, &.{ .{ "ffn_gate", "mlp.gate_proj" }, .{ "ffn_up", "mlp.up_proj" }, .{ "ffn_down", "mlp.down_proj" } });
        }
        if (c.arch == .phi3) return m.longTurns();
        if (c.arch != .llama or !c.ropeIs("llama3")) return;
        const rope = c.rope().?;
        const values = try m.space.take(f32, @intCast(try c.head() / 2));
        c.trouble = "rope_parameters";
        var given: [4]f64 = undefined;
        for (&given, [_][]const u8{ "factor", "low_freq_factor", "high_freq_factor", "original_max_position_embeddings" }) |*g, key| {
            const v = rope.get(key) orelse c.get(key) orelse return error.ModelConfigBad;
            g.* = v.float() orelse return error.ModelConfigBad;
            if (!(g.* > 0)) return error.ModelConfigBad;
        }
        const base = if (rope.get("rope_theta") orelse c.get("rope_theta")) |v| v.float() orelse return error.ModelConfigBad else 10000;
        if (!(given[2] > given[1])) return error.ModelConfigBad;
        for (values, 0..) |*v, k| v.* = stretch(given, base, @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(values.len)));
        _ = try m.push(.{ .name = "rope_freqs.weight", .dims = .{ values.len, 1, 1, 1 }, .n_dims = 1, .values = values });
    }

    /// What programs that run such files take for granted, and what config.json
    /// may say otherwise.
    fn asOthers(m: *Mapper, layers: u32) Error!void {
        const c = m.config;
        if (c.arch == .qwen3moe) if (c.get("norm_topk_prob")) |v| {
            c.trouble = "norm_topk_prob";
            if (!(v.boolean() orelse false)) return error.ModelUnsupported;
        };
        if (!c.arch.gemma()) return;
        c.trouble = "query_pre_attn_scalar";
        const asked = c.get("query_pre_attn_scalar").?.float() orelse return error.ModelConfigBad;
        // (the largest of either kind differs from the others)
        const large = layers == @as(u32, if (c.arch == .gemma2) 46 else 62);
        const taken = if (large) try c.size("hidden_size") / try c.headCount("num_attention_heads") else try c.head();
        if (asked != @as(f64, @floatFromInt(taken))) return error.ModelUnsupported;
        c.trouble = "layer_types";
        const every: usize = if (c.arch == .gemma2) 2 else 6;
        if (c.arch == .gemma3 and c.get("layer_types") == null and try c.size("sliding_window_pattern") != every) return error.ModelUnsupported;
        for (0..layers) |i| if (c.layerType(i)) |t| {
            if (std.mem.eql(u8, t, "sliding_attention") != ((i + 1) % every != 0)) return error.ModelUnsupported;
        };
        c.trouble = "";
    }

    /// The factors by which Phi-3 slows its turns, for texts up to the length
    /// it was first made for and for longer ones.
    fn longTurns(m: *Mapper) Error!void {
        const c = m.config;
        if (!c.ropeIs("longrope") and !c.ropeIs("su")) return;
        const rope = c.rope().?;
        c.trouble = "rope_scaling";
        for ([_][2][]const u8{ .{ "rope_factors_long.weight", "long_factor" }, .{ "rope_factors_short.weight", "short_factor" } }) |x| {
            const list = rope.get(x[1]) orelse return error.ModelConfigBad;
            const values = try m.space.take(f32, list.count());
            if (values.len != try c.turned() / 2) return error.ModelConfigBad;
            var it = list.items();
            for (values) |*v| {
                v.* = @floatCast((it.next() orelse return error.ModelConfigBad).float() orelse return error.ModelConfigBad);
                if (!(v.* > 0)) return error.ModelConfigBad;
            }
            _ = try m.push(.{ .name = x[0], .dims = .{ values.len, 1, 1, 1 }, .n_dims = 1, .values = values });
        }
        c.trouble = "";
    }

    /// How much slower a pair turns in the "llama3" scaling: long waves by the
    /// whole factor, short ones not at all, those between by a blend.
    fn stretch(given: [4]f64, base: f64, share: f64) f32 {
        const factor, const low, const high, const context = given;
        const turns = context / (2 * std.math.pi * std.math.pow(f64, base, share));
        if (turns > high) return 1;
        if (turns < low) return @floatCast(factor);
        const blend = (turns - low) / (high - low);
        return @floatCast(1 / ((1 - blend) / factor + blend));
    }

    fn lfm(m: *Mapper, layers: u32) Error!void {
        if (!try m.move("output_norm", m.prefix, "embedding_norm") and !try m.move("output_norm", m.prefix, "norm")) return m.missing("{s}embedding_norm.weight", .{m.prefix});
        for (0..layers) |i| {
            const layer: u32 = @intCast(i);
            const prefix = try m.space.print("{s}layers.{d}.", .{ m.prefix, i });
            try m.need(layer, prefix, &.{ .{ "attn_norm", "operator_norm" }, .{ "ffn_norm", "ffn_norm" } });
            try m.maybe(layer, prefix, &.{ .{ "post_attention_norm", "post_operator_norm" }, .{ "post_ffw_norm", "post_ffn_norm" } });
            var name: [96]u8 = undefined;
            for ([_][3][]const u8{ .{ "ffn_gate", "feed_forward.w1", "feed_forward.gate_proj" }, .{ "ffn_down", "feed_forward.w2", "feed_forward.down_proj" }, .{ "ffn_up", "feed_forward.w3", "feed_forward.up_proj" } }) |x| {
                const to = std.fmt.bufPrint(&name, "blk.{d}.{s}", .{ layer, x[0] }) catch unreachable;
                if (!try m.move(to, prefix, x[1]) and !try m.move(to, prefix, x[2])) return m.missing("{s}{s}.weight", .{ prefix, x[1] });
            }
            const kind = m.config.layerType(i) orelse {
                m.config.trouble = "layer_types";
                return error.ModelConfigBad;
            };
            if (std.mem.eql(u8, kind, "conv")) {
                try m.need(layer, prefix, &.{ .{ "shortconv.conv", "conv.conv" }, .{ "shortconv.in_proj", "conv.in_proj" }, .{ "shortconv.out_proj", "conv.out_proj" } });
            } else {
                try m.need(layer, prefix, &.{ .{ "attn_q", "self_attn.q_proj" }, .{ "attn_k", "self_attn.k_proj" }, .{ "attn_v", "self_attn.v_proj" } });
                const to = std.fmt.bufPrint(&name, "blk.{d}.attn_output", .{layer}) catch unreachable;
                if (!try m.move(to, prefix, "self_attn.out_proj") and !try m.move(to, prefix, "self_attn.o_proj")) return m.missing("{s}self_attn.out_proj.weight", .{prefix});
                try m.maybe(layer, prefix, &.{ .{ "attn_gate", "self_attn.gate_proj" }, .{ "attn_q_norm", "self_attn.q_layernorm" }, .{ "attn_k_norm", "self_attn.k_layernorm" }, .{ "attn_q_norm", "self_attn.q_norm" }, .{ "attn_k_norm", "self_attn.k_norm" } });
            }
        }
        // Rotation covers a part of each head on the global layers: the pairs
        // left alone get an endless wavelength.
        const head = try m.config.size("head_dim");
        m.config.trouble = "rope_parameters";
        const rope = m.config.get("rope_parameters") orelse return error.ModelConfigBad;
        const full = rope.get("full_attention") orelse return error.ModelConfigBad;
        const share = if (full.get("partial_rotary_factor")) |v| v.float() orelse return error.ModelConfigBad else 1.0;
        if (!(share > 0 and share <= 1) or head < 2) return error.ModelConfigBad;
        const turning: usize = @as(usize, @intFromFloat(share * @as(f64, @floatFromInt(head)))) / 2;
        if (turning == 0) return error.ModelConfigBad;
        const values = try m.space.take(f32, @intCast(head / 2));
        for (values, 0..) |*v, k| v.* = if (k < turning) 1.0 else 1e30;
        _ = try m.push(.{ .name = "rope_freqs.weight", .dims = .{ values.len, 1, 1, 1 }, .n_dims = 1, .values = values });
    }
};

/// Vision, sound and helper tensors that a text model file does not hold.
fn leftOut(arch: Arch, full: []const u8) bool {
    const n = if (std.mem.startsWith(u8, full, "model.")) full["model.".len..] else full;
    for ([_][]const u8{ "mlp", "vit.", "connector.", "merger.", "multi_modal_projector." }) |p| if (std.mem.startsWith(u8, n, p)) return true;
    for ([_][]const u8{ "visual.", "vision.", "audio.", "talker.", "vision_", "audio_", "projector.", "patch_embed", "rotary_emb.inv_freq", "ple_embedding.layer_multipliers", "ple_embedding.ngram_heads_offsets", "ple_embedding.ngram_heads_vocab_sizes" }) |p| if (std.mem.indexOf(u8, n, p) != null) return true;
    if (arch == .lfm3) for ([_][]const u8{ "encoder.", "codebook_embedding.", "depth_embeddings.", "depth_linear.", "depthformer.", "mask_embedding", "depth_decoder." }) |p| if (std.mem.startsWith(u8, n, p)) return true;
    return false;
}

/// Works out every tensor of the GGUF file, in file order. `trouble` names
/// the tensor or setting behind an error.
pub fn build(files: *const catalog.Catalog, config: *Config, drop_extra: bool, trouble: *[]const u8, space: *storage.Storage) Error!Map {
    var m = Mapper{ .files = files, .config = config, .space = space, .used = try space.take(bool, files.tensors.len), .outs = try space.take(Out, files.tensors.len * 2 + 4) };
    @memset(m.used, false);
    errdefer trouble.* = if (m.trouble.len != 0) m.trouble else config.trouble;
    const layers = try config.layers();
    if (config.get("layer_types")) |t| if (t.count() != layers) {
        config.trouble = "layer_types";
        return error.ModelConfigBad;
    };
    m.prefix = for ([_][]const u8{ "model.language_model.", "language_model.model.", "language_model.", "model.", "lfm.model.", "lfm.", "" }) |p| {
        if (m.find("{s}embed_tokens.weight", .{p}) != null) break p;
    } else return m.missing("model.embed_tokens.weight", .{});
    _ = try m.move("token_embd", m.prefix, "embed_tokens");
    const table = &m.outs[0];
    if (table.dims[0] != try config.size("hidden_size") or table.dims[1] != try config.size("vocab_size")) {
        m.trouble = "embed_tokens.weight";
        return error.ModelShapeWrong;
    }
    const tied = config.arch.plain() and if (config.get("tie_word_embeddings")) |v| v.boolean() orelse false else false;
    // A tied model reads its tokens' table, whatever else the file holds.
    if (tied) {
        if (m.find("lm_head.weight", .{})) |t| m.used[t] = true;
    } else for ([_][]const u8{ "", "model.", "language_model.", "lfm." }) |p| if (try m.move("output", p, "lm_head")) break;

    // Prediction layers count when their tensors are there.
    var extra: u32 = 0;
    if (config.arch.mixed()) {
        while (m.find("{s}layers.{d}.self_attn.q_proj.weight", .{ m.mtp(), extra }) != null) extra += 1;
    }
    const has_extra = extra > 0;
    if (drop_extra) extra = 0;
    var width: u64 = 0;
    switch (config.arch) {
        .qwen35 => try m.qwen35(layers, extra),
        .qwen4exp => {
            try m.qwen4(layers, extra);
            width = try m.ngrams();
        },
        .lfm3 => try m.lfm(layers),
        .llama, .qwen2, .qwen3, .qwen2moe, .qwen3moe, .granite, .granitemoe, .phi3, .gemma2, .gemma3 => try m.plain(layers),
    }
    var skipped: u32 = 0;
    for (files.tensors, m.used) |*t, used| if (!used) {
        const extra_part = has_extra and drop_extra and (std.mem.startsWith(u8, t.name, "mtp.") or std.mem.startsWith(u8, t.name, "model.mtp."));
        if (!extra_part and !leftOut(config.arch, t.name)) {
            m.trouble = t.name;
            return error.ModelTensorUnknown;
        }
        skipped += 1;
    };
    const outs = m.outs[0..m.n];
    std.mem.sortUnstable(Out, outs, {}, struct {
        fn less(_: void, a: Out, b: Out) bool {
            return mix.before(a.name, b.name);
        }
    }.less);
    for (outs[1..], outs[0 .. outs.len - 1]) |*b, *a| if (std.mem.eql(u8, a.name, b.name)) {
        m.trouble = a.name;
        return error.ModelTensorUnknown;
    };
    return .{ .tensors = outs, .blocks = layers + extra, .extra = extra, .ngram_width = width, .skipped = skipped };
}

test "model_map: which models" {
    var trouble: []const u8 = "";
    const c = try Config.read("{\"architectures\": [\"Qwen3_5ForConditionalGeneration\"], \"text_config\": {\"num_hidden_layers\": 4}, \"num_hidden_layers\": 9}", &trouble);
    var copy = c;
    try std.testing.expectEqual(@as(u32, 4), try copy.layers());
    try std.testing.expect(!try copy.isLinear(3) and try copy.isLinear(2));
    try std.testing.expectError(error.ModelUnsupported, Config.read("{\"architectures\": [\"MambaForCausalLM\"]}", &trouble));
    try std.testing.expectEqualStrings("MambaForCausalLM", trouble);
    try std.testing.expectError(error.ModelQuantized, Config.read("{\"model_type\": \"qwen3_5\", \"quantization_config\": {}}", &trouble));
    try std.testing.expectEqual(Arch.qwen3, (try Config.read("{\"architectures\": [\"SDARForCausalLM\"], \"model_type\": \"sdar\"}", &trouble)).arch);
    try std.testing.expect(leftOut(.qwen35, "model.visual.blocks.0.attn.qkv.weight") and !leftOut(.qwen35, "model.layers.0.mlp.up_proj.weight"));
    var llama = try Config.read("{\"architectures\": [\"MistralForCausalLM\"], \"hidden_size\": 64, \"num_attention_heads\": 4, \"head_dim\": null}", &trouble);
    try std.testing.expect(llama.arch == .llama and try llama.head() == 16 and try llama.valueHeads() == 4);
}
test "model_map: models of experts, Phi-3 and Gemma" {
    const t = std.testing;
    var trouble: []const u8 = "";
    for ([_]struct { []const u8, Arch }{ .{ "MixtralForCausalLM", .llama }, .{ "Qwen2MoeForCausalLM", .qwen2moe }, .{ "Qwen3MoeForCausalLM", .qwen3moe }, .{ "GraniteMoeForCausalLM", .granitemoe }, .{ "Phi3ForCausalLM", .phi3 }, .{ "Gemma2ForCausalLM", .gemma2 }, .{ "Gemma3ForConditionalGeneration", .gemma3 } }) |x| {
        var b: [100]u8 = undefined;
        try t.expectEqual(x[1], (try Config.read(try std.fmt.bufPrint(&b, "{{\"architectures\": [\"{s}\"]}}", .{x[0]}), &trouble)).arch);
    }
    // Gemma's files leave out what is as usual, and may still say it.
    var gemma = try Config.read("{\"model_type\": \"gemma3\", \"text_config\": {\"hidden_size\": 2560, \"rope_local_base_freq\": 20000}}", &trouble);
    try t.expect(try gemma.head() == 256 and try gemma.valueHeads() == 4 and gemma.get("rope_local_base_freq").?.int().? == 20000);
    try t.expect(gemma.get("tie_word_embeddings").?.boolean().?);
    var phi = try Config.read("{\"model_type\": \"phi3\", \"hidden_size\": 64, \"num_attention_heads\": 4, \"partial_rotary_factor\": 0.75}", &trouble);
    try t.expect(try phi.turned() == 12);
}
test "model_map: llama3 rotation" {
    const given = [4]f64{ 32, 1, 4, 8192 };
    try std.testing.expectEqual(@as(f32, 1), Mapper.stretch(given, 500000, 0));
    try std.testing.expectEqual(@as(f32, 32), Mapper.stretch(given, 500000, 31.0 / 32.0));
    const between = Mapper.stretch(given, 500000, 17.0 / 32.0);
    try std.testing.expect(between > 1 and between < 32);
}
