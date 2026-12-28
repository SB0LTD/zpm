//! A model's folder made ready to learn: `config.json` and safetensors, in
//! one file or many. Frozen weights stay in the mapped files or are packed to
//! 4 bits; adapters and weights that learn are 32 bit.
const std = @import("std");
const safetensors = @import("safetensors");
const quantize = @import("model_export").quantize;
const gguf = @import("model_export").gguf;
const Storage = @import("model_export").Storage;
const starts = @import("starts.sig");
const Pool = @import("task_pool").Pool;
const Json = @import("json.sig").Value;
const model = @import("model.sig");
const eyes = @import("eyes.sig");
const delta = @import("delta.sig");
const experts = @import("experts.sig");
const files = @import("files.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

pub const F = f32;
pub const Error = error{ ConfigBroken, ModelUnsupported, WeightsBroken, WeightMissing, WeightShape, TooManyWeights, NothingToTrain, OtherBase } || files.Error || @import("memory.sig").Error;

pub const Modules = std.EnumSet(model.Module);
pub const Parts = std.EnumSet(eyes.Part);
pub const Adapter = struct {
    rank: usize,
    alpha: f64,
    /// Of the eyes' blocks; the layers of the words have `modules`.
    parts: Parts = .empty,
    kind: enum { lora, dora, pissa, loftq } = .lora,
    /// The strength is alpha over the root of the rank (rsLoRA).
    root: bool = false,
    modules: Modules = .full,
    /// The table of words and the last layer learn as a whole beside it.
    table: bool = false,
    out: bool = false,
    /// That of the experts' own adapters; 0: `rank`. Their strength is the
    /// same as that of the others.
    expert_rank: usize = 0,

    pub fn ofExperts(a: *const Adapter) usize {
        return if (a.expert_rank == 0) a.rank else a.expert_rank;
    }
    pub fn scale(a: *const Adapter) f64 {
        const rank: f64 = @floatFromInt(a.rank);
        return a.alpha / if (a.root) @sqrt(rank) else rank;
    }
};
/// An adapter that learned before, in PEFT's files.
pub const Earlier = struct {
    adapter: Adapter = .{ .rank = 0, .alpha = 0, .modules = .empty },
    weights: Weights = .{},
    config: files.Map = .{},
    /// The model it belongs to, as its files name it.
    base: []const u8 = "",

    pub fn open(e: *Earlier, memory: *Memory, folder: []const u8, why: *[]const u8) Error!void {
        var b: [4096]u8 = undefined;
        why.* = "the adapter's files are not whole";
        e.config = try files.Map.open(try files.join(&b, folder, "adapter_config.json"));
        const c = Json.parse(e.config.bytes);
        why.* = "this kind of adapter cannot be trained on; LoRA and DoRA can";
        if (!c.get("peft_type").is("LORA")) return error.ModelUnsupported;
        for ([_][]const u8{ "megatron_config", "layer_replication", "trainable_token_indices" }) |name| {
            const v = c.get(name);
            var any = v.members();
            if (v.there() and !v.is("null") and !std.mem.eql(u8, v.raw, "null") and any.next() != null) return error.ModelUnsupported;
        }
        for ([_][]const u8{ "fan_in_fan_out", "lora_bias" }) |name| if (c.get(name).yes(false)) return error.ModelUnsupported;
        if (c.get("bias").there() and !c.get("bias").is("none")) return error.ModelUnsupported;
        why.* = "the adapter does not say its rank and strength";
        const rank = c.get("r").int() orelse return error.ConfigBroken;
        if (rank < 1 or rank > 4096) return error.ConfigBroken;
        e.adapter.rank = @intCast(rank);
        e.adapter.alpha = c.get("lora_alpha").float() orelse return error.ConfigBroken;
        e.adapter.root = c.get("use_rslora").yes(false);
        if (c.get("use_dora").yes(false)) e.adapter.kind = .dora;
        // The experts may have another rank, as it is written here: the same
        // for all of them, and of the same strength.
        why.* = "this adapter has different ranks in different layers, which cannot be trained on";
        var ranks = c.get("rank_pattern").members();
        while (ranks.next()) |m| {
            const own = m.value.int() orelse return error.ConfigBroken;
            if (!ofExpert(m.key.word()) or own < 1 or own > rank or (e.adapter.expert_rank != 0 and e.adapter.expert_rank != own)) return error.ModelUnsupported;
            e.adapter.expert_rank = @intCast(own);
        }
        var alphas = c.get("alpha_pattern").members();
        while (alphas.next()) |m| {
            var x = e.adapter;
            x.rank = x.ofExperts();
            x.alpha = m.value.float() orelse return error.ConfigBroken;
            if (!ofExpert(m.key.word()) or @abs(x.scale() - e.adapter.scale()) > 1e-6 * e.adapter.scale()) return error.ModelUnsupported;
        }
        if (e.adapter.expert_rank != 0 and !c.get("alpha_pattern").isObject()) return error.ModelUnsupported;
        why.* = "the adapter does not name its base model";
        const base = c.get("base_model_name_or_path");
        e.base = base.text(try memory.take(u8, base.raw.len + 1)) catch return error.ConfigBroken;
        why.* = "the adapter's weights are not readable";
        try e.weights.add(try files.join(&b, folder, "adapter_model.safetensors"), try memory.take(safetensors.TensorInfo, most_tensors));
        for ([_]struct { []const u8, []const model.Module }{
            .{ ".qkv_proj.lora_A.", &.{ .q_proj, .k_proj, .v_proj } }, .{ ".gate_up_proj.lora_A.", &.{ .gate_proj, .up_proj } },
            .{ ".w1.lora_A.", &.{.gate_proj} },                        .{ ".w3.lora_A.", &.{.up_proj} },
            .{ ".w2.lora_A.", &.{.down_proj} },                        .{ ".gate.lora_A.", &.{.gate_proj} },
            .{ ".up.lora_A.", &.{.up_proj} },                          .{ ".down.lora_A.", &.{.down_proj} },
        }) |x| for (e.weights.index[0..e.weights.count]) |*i| for (i.tensors) |*t| if (std.mem.indexOf(u8, t.name, x[0]) != null) {
            for (x[1]) |m| e.adapter.modules.insert(m);
            break;
        };
        for (std.enums.values(model.Module)) |m| for (e.weights.index[0..e.weights.count]) |*i| for (i.tensors) |*t| {
            var x: [40]u8 = undefined;
            if (std.mem.indexOf(u8, t.name, std.fmt.bufPrint(&x, ".{t}.lora_A.", .{m}) catch unreachable) != null) e.adapter.modules.insert(m);
        };
        for (std.enums.values(eyes.Part)) |p| for (e.weights.index[0..e.weights.count]) |*i| for (i.tensors) |*t| {
            var x: [40]u8 = undefined;
            if (std.mem.indexOf(u8, t.name, std.fmt.bufPrint(&x, ".{t}.lora_A.", .{p}) catch unreachable) != null) e.adapter.parts.insert(p);
        };
        e.adapter.table = e.weights.has("base_model.model.model.embed_tokens.weight");
        e.adapter.out = e.weights.has("base_model.model.lm_head.weight");
        why.* = "";
    }
    /// A name for a matrix that only experts have in a model made of them.
    fn ofExpert(name: []const u8) bool {
        for (expert_names) |set| for (set) |x| if (std.mem.eql(u8, x, name)) return true;
        return false;
    }
    pub fn close(e: *Earlier) void {
        e.weights.close();
        e.config.close();
    }
};
/// What the files call the three matrices of an expert: Qwen3-MoE, Mixtral,
/// and Granite, whose files keep all experts in two matrices.
pub const expert_names = [_][3][]const u8{ .{ "gate_proj", "up_proj", "down_proj" }, .{ "w1", "w3", "w2" }, .{ "gate", "up", "down" } };
pub const Want = struct {
    /// Null: every weight learns.
    adapter: ?Adapter,
    /// Frozen matrices are packed: q4_0 or q8_0.
    small: ?quantize.Type = null,
    /// Only its vectors are wanted: the last matrix is left out.
    vectors: bool = false,
    /// The caller can teach Qwen3.5, which not every way of a run can yet.
    states: bool = false,
    /// Squares of the largest picture; 0: the eyes are left out.
    squares: usize = 0,
    seed: u64 = 0,
    /// There will be so many adapters, see `another`.
    adapters: usize = 1,
    /// The adapter goes on from here; `adapter` is its own.
    earlier: ?*const Earlier = null,
    /// The adapters on experts may have so many numbers. When they would have
    /// more, their rank is 8 or 4 instead, if `lower` says so.
    expert_numbers: usize = std.math.maxInt(usize),
    lower: bool = false,
    /// The longest text; models that turn long texts otherwise ask for it.
    longest: usize = 0,
};

/// The kinds of models that can be taught, as their own files name them.
pub const Kind = enum {
    llama,
    mistral,
    qwen2,
    qwen3,
    qwen3_5,
    granite,
    granitemoe,
    mixtral,
    qwen3_moe,
    phi3,
    gemma2,
    gemma3,
    gemma3_text,

    pub fn isGemma(k: Kind) bool {
        return k == .gemma2 or k.isGemma3();
    }
    pub fn isGemma3(k: Kind) bool {
        return k == .gemma3 or k == .gemma3_text;
    }
    /// Which of `expert_names` its files use.
    pub fn expertNames(k: Kind) [3][]const u8 {
        return expert_names[
            switch (k) {
                .mixtral => 1,
                .granitemoe => 2,
                else => 0,
            }
        ];
    }
};

const other_kind = "this kind of model cannot be trained yet; Llama, Mistral, Mixtral, Qwen2, Qwen3, Qwen3-MoE, Qwen3.5, Granite, Phi-3 and Gemma 2/3 can";
pub const Config = struct {
    shape: model.Shape,
    kind: Kind,
    /// Longest text the model was made for.
    context: usize,
    theta: f64,
    /// How many numbers of a head are turned; 0: all.
    turned: usize = 0,
    /// The layers that have a state.
    states: std.StaticBitSet(1024) = .empty,
    /// A model that sees.
    eyes: ?eyes.Shape = null,
    stretch: ?struct { factor: f64, low: f64, high: f64, from: f64 } = null,
    /// By how much each pair turns slower, for texts up to `from` tokens and
    /// for longer ones (LongRoPE).
    long: ?struct { by: [2][most_pairs]f32, count: usize, from: usize } = null,
    /// All turns are slower by this.
    slower: f64 = 1,
    /// What was turned is also multiplied with this.
    turn_gain: f64 = 1,
    /// The layers that see a window only, and the turns that they have when
    /// those are others.
    near: std.StaticBitSet(1024) = .empty,
    near_theta: f64 = 0,
    const most_pairs = 256;

    /// Of a GGUF file: what its names begin with.
    pub fn ofGguf(h: *const gguf.Header, w: *const Weights, why: *[]const u8) Error!Config {
        const By = struct {
            h: *const gguf.Header,
            arch: []const u8,
            fn key(s: @This(), name: []const u8) ?*const gguf.Key {
                var b: [200]u8 = undefined;
                return s.h.find(std.fmt.bufPrint(&b, "{s}.{s}", .{ s.arch, name }) catch return null);
            }
            fn whole(s: @This(), name: []const u8, usual: ?usize) Error!usize {
                const v = (s.key(name) orelse return usual orelse error.ConfigBroken).unsigned() orelse return error.ConfigBroken;
                return if (v < 1 or v > 1 << 40) error.ConfigBroken else @intCast(v);
            }
            fn real(s: @This(), name: []const u8, usual: f64) f64 {
                return (s.key(name) orelse return usual).float() orelse usual;
            }
        };
        why.* = "the GGUF file does not say what it is";
        const s: By = .{ .h = h, .arch = (h.find("general.architecture") orelse return error.ConfigBroken).str() orelse return error.ConfigBroken };
        why.* = other_kind;
        const many = if (s.key("expert_count")) |k| k.unsigned() orelse 0 else 0;
        const kind: Kind = if (std.mem.eql(u8, s.arch, "qwen3moe")) .qwen3_moe else if (std.mem.eql(u8, s.arch, "gemma3")) .gemma3_text else if (std.mem.eql(u8, s.arch, "llama") and many > 0) .mixtral else std.meta.stringToEnum(Kind, s.arch) orelse return error.ModelUnsupported;
        const made = kind == .mixtral or kind == .qwen3_moe or kind == .granitemoe;
        if (kind == .qwen3_5 or made != (many > 0)) return error.ModelUnsupported;
        why.* = "its way of stretching the context is not supported";
        const stretched = if (s.key("rope.scaling.type")) |k| k.str() orelse "" else "none";
        const linear = std.mem.eql(u8, stretched, "linear") and kind.isGemma3();
        if (!std.mem.eql(u8, stretched, "none") and !linear and !std.mem.eql(u8, stretched, "longrope")) return error.ModelUnsupported;
        why.* = "the GGUF file lacks a size, or one makes no sense";
        const heads = try s.whole("attention.head_count", null);
        const width = try s.whole("embedding_length", null);
        const table = w.boxes("model.embed_tokens.weight") orelse return error.WeightMissing;
        var out: Config = .{
            .kind = kind,
            .context = try s.whole("context_length", 2048),
            .theta = s.real("rope.freq_base", 10000),
            .shape = .{
                .vocab = std.math.cast(usize, table.dims[1]) orelse return error.ConfigBroken,
                .width = width,
                .layers = try s.whole("block_count", null),
                .heads = heads,
                .groups = try s.whole("attention.head_count_kv", heads),
                .head = try s.whole("attention.key_length", width / heads),
                .inner = if (made) try s.whole("expert_feed_forward_length", try s.whole("feed_forward_length", 1)) else try s.whole("feed_forward_length", null),
                .eps = s.real("attention.layer_norm_rms_epsilon", 1e-6),
                .qk_norm = kind == .qwen3 or kind == .qwen3_moe or kind.isGemma3(),
                .tied = w.boxes("lm_head.weight") == null,
            },
        };
        if (made) {
            out.shape.experts = try s.whole("expert_count", null);
            out.shape.used = try s.whole("expert_used_count", null);
        }
        if (kind == .granite or kind == .granitemoe) {
            out.shape.word_gain = s.real("embedding_scale", 1);
            out.shape.half_gain = s.real("residual_scale", 1);
            out.shape.look_gain = s.real("attention.scale", 0);
            out.shape.score_gain = 1 / s.real("logit_scale", 1);
        }
        if (kind.isGemma()) {
            // The file does not say what the scores of attention are divided
            // by: the largest of each kind take the width of a head as if the
            // heads shared the model's.
            const largest = out.shape.layers == @as(usize, if (kind == .gemma2) 46 else 62);
            out.soft(if (largest) @floatFromInt(width / heads) else @floatFromInt(out.shape.head));
            if (kind == .gemma2) {
                out.shape.look_cap = s.real("attn_logit_softcapping", 50);
                out.shape.score_cap = s.real("final_logit_softcapping", 30);
            }
            out.shape.window = try s.whole("attention.sliding_window", if (kind == .gemma2) 4096 else null);
            out.windows(if (kind == .gemma2) 2 else 6);
            if (kind.isGemma3()) out.near_theta = 10000;
            if (linear) out.slower = s.real("rope.scaling.factor", 1);
        }
        if (kind == .phi3) {
            out.turned = try s.whole("rope.dimension_count", out.shape.head);
            out.turn_gain = s.real("rope.scaling.attn_factor", 1);
            if (std.mem.eql(u8, stretched, "longrope") or w.named("rope_factors_long.weight") != null) {
                out.long = .{ .by = undefined, .count = out.turned / 2, .from = try s.whole("rope.scaling.original_context_length", 4096) };
                for ([_][]const u8{ "rope_factors_short.weight", "rope_factors_long.weight" }, &out.long.?.by) |name, *to| {
                    const t = w.named(name) orelse return error.WeightMissing;
                    if (t.type != .f32 or t.dims[0] != out.long.?.count or out.long.?.count > most_pairs) return error.ConfigBroken;
                    const by: [*]align(1) const f32 = @ptrCast(w.maps[0].bytes.ptr + @as(usize, @intCast(h.data + t.offset)));
                    @memcpy(to[0..out.long.?.count], by[0..out.long.?.count]);
                }
            }
        }
        try out.check();
        why.* = "";
        return out;
    }
    /// What all of Gemma do: `by` is what the scores of attention are divided
    /// by the root of.
    fn soft(c: *Config, by: f64) void {
        c.shape.bend = .gelu;
        c.shape.word_gain = @sqrt(@as(f64, @floatFromInt(c.shape.width)));
        c.shape.look_gain = 1 / @sqrt(by);
    }
    /// Every so many layers one sees all, the others a window.
    fn windows(c: *Config, every: usize) void {
        for (0..@min(c.shape.layers, 1024)) |l| if ((l + 1) % every != 0) c.near.set(l);
    }
    fn check(c: *const Config) Error!void {
        const s = &c.shape;
        if (s.head % 2 != 0 or s.head > 4096 or s.heads % s.groups != 0 or s.layers > 1024 or s.heads > 4096 or s.vocab > 1 << 24 or s.width > 1 << 17 or s.inner > 1 << 20) return error.ConfigBroken;
        if (s.experts > 0 and (s.used == 0 or s.used > s.experts or s.used > experts.most_used or s.experts > 1024)) return error.ConfigBroken;
        if (!(s.look_gain >= 0 and s.half_gain != 0 and s.word_gain != 0 and std.math.isFinite(s.score_gain) and c.slower >= 1)) return error.ConfigBroken;
        if (c.turned > s.head or c.turned % 2 != 0) return error.ConfigBroken;
        if (!(c.theta > 1)) return error.ConfigBroken;
    }

    /// `why` says what is not supported, for people.
    pub fn read(text: []const u8, why: *[]const u8) Error!Config {
        const all = Json.parse(text);
        why.* = "config.json is not readable";
        if (!all.isObject()) return error.ConfigBroken;
        why.* = other_kind;
        const name = all.get("model_type");
        const kind: Kind = if (name.is("qwen3_5_text")) .qwen3_5 else std.meta.stringToEnum(Kind, name.word()) orelse return error.ModelUnsupported;
        // Models that see keep what is about words in a part of its own.
        const c = if ((kind == .qwen3_5 or kind == .gemma3) and all.get("text_config").isObject()) all.get("text_config") else all;
        const soft_act = kind.isGemma();
        why.* = if (soft_act) "its layers are of a form that is not known here" else "its activation is not SiLU";
        const act = if (soft_act) c.get("hidden_activation") else c.get("hidden_act");
        if (act.there() and act.word().len > 0 and !act.is(if (soft_act) "gelu_pytorch_tanh" else "silu")) return error.ModelUnsupported;
        why.* = "its layers are of a form that is not known here";
        if ((kind == .qwen2 or kind == .qwen3 or kind == .qwen3_moe) and c.get("use_sliding_window").yes(false)) return error.ModelUnsupported;
        why.* = "its weights are already compressed; choose the original model";
        if (c.get("quantization_config").there() or all.get("quantization_config").there()) return error.ModelUnsupported;
        why.* = "biases in its feed-forward part are not supported";
        if (c.get("mlp_bias").yes(false)) return error.ModelUnsupported;
        why.* = "config.json lacks a size, or one makes no sense";
        // The files of Gemma leave out what is as usual with it.
        const g3 = kind.isGemma3();
        const heads = try size(c, "num_attention_heads", if (g3) 8 else null);
        const width = try size(c, "hidden_size", null);
        const made = kind == .mixtral or kind == .qwen3_moe or kind == .granitemoe;
        var out: Config = .{
            .kind = kind,
            .context = try size(c, "max_position_embeddings", if (g3) 131_072 else 2048),
            .theta = c.get("rope_theta").float() orelse @as(f64, if (g3) 1_000_000 else 10000),
            .shape = .{
                .vocab = try size(c, "vocab_size", if (g3) 262_208 else null),
                .width = width,
                .layers = try size(c, "num_hidden_layers", null),
                .heads = heads,
                .groups = try size(c, "num_key_value_heads", if (g3) 4 else heads),
                .head = try size(c, "head_dim", if (g3) 256 else width / heads),
                .inner = try size(c, if (kind == .qwen3_moe) "moe_intermediate_size" else "intermediate_size", null),
                .eps = c.get("rms_norm_eps").float() orelse 1e-6,
                .qk_norm = kind == .qwen3 or kind == .qwen3_5 or kind == .qwen3_moe or g3,
                .gated = kind == .qwen3_5,
                .tied = c.get("tie_word_embeddings").yes(all.get("tie_word_embeddings").yes(soft_act)),
            },
        };
        // Newer files keep the turns in one object, older ones in two places.
        const new = c.get("rope_parameters");
        if (new.get("rope_theta").float()) |t| out.theta = t;
        if (made) {
            out.shape.experts = try size(c, if (kind == .qwen3_moe) "num_experts" else "num_local_experts", null);
            out.shape.used = try size(c, "num_experts_per_tok", null);
        }
        if (kind == .qwen3_moe) {
            why.* = "its layers are of a form that is not known here";
            var plain = c.get("mlp_only_layers").items();
            if (plain.next() != null or try size(c, "decoder_sparse_step", 1) != 1 or !c.get("norm_topk_prob").yes(false)) return error.ModelUnsupported;
        }
        why.* = "config.json lacks a size, or one makes no sense";
        if (kind == .granite or kind == .granitemoe) {
            out.shape.word_gain = c.get("embedding_multiplier").float() orelse 1;
            out.shape.half_gain = c.get("residual_multiplier").float() orelse 1;
            out.shape.look_gain = c.get("attention_multiplier").float() orelse 1;
            out.shape.score_gain = 1 / (c.get("logits_scaling").float() orelse 1);
        }
        // These see a window in every layer once the file gives its size.
        if (kind == .mistral or kind == .mixtral or kind == .phi3) if (c.get("sliding_window").int()) |n| {
            if (n < 1) return error.ConfigBroken;
            if (n < out.context) {
                out.shape.window = @intCast(n);
                for (0..@min(out.shape.layers, 1024)) |l| out.near.set(l);
            }
        };
        if (kind == .phi3) {
            const share = c.get("partial_rotary_factor").float() orelse 1;
            if (!(share > 0 and share <= 1)) return error.ConfigBroken;
            out.turned = @intFromFloat(@as(f64, @floatFromInt(out.shape.head)) * share);
        }
        if (soft_act) {
            out.soft(c.get("query_pre_attn_scalar").float() orelse 256);
            out.shape.look_cap = c.get("attn_logit_softcapping").float() orelse @as(f64, if (kind == .gemma2 and !c.get("attn_logit_softcapping").there()) 50 else 0);
            out.shape.score_cap = c.get("final_logit_softcapping").float() orelse @as(f64, if (kind == .gemma2 and !c.get("final_logit_softcapping").there()) 30 else 0);
            out.shape.window = try size(c, "sliding_window", 4096);
            why.* = "it reads texts in both directions";
            if (c.get("use_bidirectional_attention").yes(false)) return error.ModelUnsupported;
            why.* = "config.json lacks a size, or one makes no sense";
            var types = c.get("layer_types").items();
            var l: usize = 0;
            while (types.next()) |x| : (l += 1) {
                if (l >= @min(out.shape.layers, 1024) or (!x.is("sliding_attention") and !x.is("full_attention"))) return error.ConfigBroken;
                if (x.is("sliding_attention")) out.near.set(l);
            }
            if (l == 0) out.windows(if (kind == .gemma2) 2 else try size(c, "sliding_window_pattern", 6)) else if (l != out.shape.layers) return error.ConfigBroken;
            if (g3) out.near_theta = c.get("rope_local_base_freq").float() orelse 10000;
            // Newer files give the turns of both kinds of layers.
            if (new.get("full_attention").isObject()) {
                if (new.get("full_attention").get("rope_theta").float()) |t| out.theta = t;
                if (new.get("sliding_attention").get("rope_theta").float()) |t| out.near_theta = if (t == out.theta) 0 else t;
            }
        }
        try out.check();
        if (kind == .qwen3_5) try out.mix(all, c, new);
        const rope = if (new.get("full_attention").isObject()) new.get("full_attention") else if (new.there()) new else c.get("rope_scaling");
        const type_name = if (rope.get("rope_type").there()) rope.get("rope_type") else rope.get("type");
        if (type_name.is("llama3")) {
            out.stretch = .{
                .factor = rope.get("factor").float() orelse return error.ConfigBroken,
                .low = rope.get("low_freq_factor").float() orelse return error.ConfigBroken,
                .high = rope.get("high_freq_factor").float() orelse return error.ConfigBroken,
                .from = rope.get("original_max_position_embeddings").float() orelse return error.ConfigBroken,
            };
            const x = out.stretch.?;
            if (!(x.factor >= 1 and x.low > 0 and x.high > x.low and x.from > 0)) return error.ConfigBroken;
        } else if (type_name.is("linear")) {
            out.slower = rope.get("factor").float() orelse return error.ConfigBroken;
            try out.check();
        } else if (type_name.is("longrope")) {
            // As transformers does: the gain follows from how far the text is
            // stretched, when the file does not give it.
            const from = c.get("original_max_position_embeddings").int() orelse rope.get("original_max_position_embeddings").int() orelse @as(i64, @intCast(out.context));
            if (from < 2) return error.ConfigBroken;
            const factor = if (c.get("original_max_position_embeddings").there()) @as(f64, @floatFromInt(out.context)) / @as(f64, @floatFromInt(from)) else rope.get("factor").float() orelse 1;
            out.turn_gain = rope.get("attention_factor").float() orelse if (factor <= 1) @as(f64, 1) else @sqrt(1 + @log(factor) / @log(@as(f64, @floatFromInt(from))));
            out.long = .{ .by = undefined, .count = out.turning() / 2, .from = @intCast(from) };
            for ([_][]const u8{ "short_factor", "long_factor" }, &out.long.?.by) |own, *to| {
                var n: usize = 0;
                var it = rope.get(own).items();
                while (it.next()) |x| : (n += 1) {
                    if (n == most_pairs) return error.ConfigBroken;
                    to[n] = @floatCast(x.float() orelse return error.ConfigBroken);
                    if (!(to[n] > 0)) return error.ConfigBroken;
                }
                if (n != out.long.?.count) return error.ConfigBroken;
            }
        } else if (type_name.there() and !type_name.is("default")) {
            why.* = "its way of stretching the context is not supported";
            return error.ModelUnsupported;
        }
        why.* = "";
        return out;
    }
    /// What Qwen3.5 has beside the others. `c`: the part about words.
    fn mix(out: *Config, all: Json, c: Json, rope: Json) Error!void {
        const s = &out.shape;
        const share = rope.get("partial_rotary_factor").float() orelse c.get("partial_rotary_factor").float() orelse 1;
        if (!(share > 0 and share <= 1)) return error.ConfigBroken;
        out.turned = @intFromFloat(@as(f64, @floatFromInt(s.head)) * share);
        if (out.turned == 0 or out.turned % 2 != 0) return error.ConfigBroken;
        // The pairs take the axes in turn: other shares are another model.
        const pairs = out.turned / 2;
        var axis: usize = 0;
        var sections = rope.get("mrope_section").items();
        while (sections.next()) |x| : (axis += 1) if (axis > 2 or x.int() != @as(i64, @intCast((pairs + 2 - axis) / 3))) return error.ConfigBroken;
        s.delta = .{
            .keys = try size(c, "linear_num_key_heads", 16),
            .key = try size(c, "linear_key_head_dim", 128),
            .values = try size(c, "linear_num_value_heads", 32),
            .value = try size(c, "linear_value_head_dim", 128),
            .kernel = try size(c, "linear_conv_kernel_dim", 4),
        };
        const e = &s.delta;
        if (e.values % e.keys != 0 or e.values > 1024 or e.key > delta.most_side or e.value > delta.most_side or e.kernel > 64) return error.ConfigBroken;
        const types = c.get("layer_types");
        var i: usize = 0;
        var it = types.items();
        while (it.next()) |x| : (i += 1) {
            if (i >= s.layers) return error.ConfigBroken;
            if (x.is("linear_attention")) out.states.set(i) else if (!x.is("full_attention")) return error.ConfigBroken;
        }
        if (types.there() and i != s.layers) return error.ConfigBroken;
        if (!types.there()) for (0..s.layers) |l| if ((l + 1) % 4 != 0) out.states.set(l);
        const v = all.get("vision_config");
        if (!v.isObject()) return;
        if (try size(v, "spatial_merge_size", 2) != 2 or try size(v, "in_channels", 3) != 3 or try size(v, "temporal_patch_size", 2) != 2) return error.ConfigBroken;
        if (v.get("hidden_act").there() and !v.get("hidden_act").is("gelu_pytorch_tanh")) return error.ConfigBroken;
        var deep = v.get("deepstack_visual_indexes").items();
        if (deep.next() != null) return error.ConfigBroken;
        const places = try size(v, "num_position_embeddings", 2304);
        const own: eyes.Shape = .{
            .patch = try size(v, "patch_size", 16),
            .width = try size(v, "hidden_size", null),
            .layers = try size(v, "depth", null),
            .heads = try size(v, "num_heads", null),
            .inner = try size(v, "intermediate_size", null),
            .side = std.math.sqrt(places),
            .out = try size(v, "out_hidden_size", null),
            .theta = v.get("rope_parameters").get("rope_theta").float() orelse 10000,
        };
        if (own.side * own.side != places or own.width % own.heads != 0 or own.head() % 4 != 0 or own.width > eyes.most_width or own.out != s.width or own.out > 4 * own.width or own.layers > 1024 or own.inner > 1 << 20 or own.patch > 64) return error.ConfigBroken;
        out.eyes = own;
    }
    fn size(c: Json, name: []const u8, usual: ?usize) Error!usize {
        const v = c.get(name);
        if (!v.there()) return usual orelse error.ConfigBroken;
        const x = v.int() orelse return error.ConfigBroken;
        return if (x < 1 or x > 1 << 40) error.ConfigBroken else @intCast(x);
    }
    /// The numbers of a head that are turned.
    fn turning(c: *const Config) usize {
        return if (c.turned == 0) c.shape.head else c.turned;
    }
    fn turnBy(theta: f64, i: usize, turning_: usize) f64 {
        return std.math.pow(f64, theta, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(turning_)));
    }
    /// The turns of the layers that see a window only.
    pub fn nearTurn(c: *const Config, i: usize) f64 {
        return turnBy(c.near_theta, i, c.turning());
    }
    /// The numbers that adapters of this rank on the experts have.
    pub fn expertNumbers(c: *const Config, modules: Modules, rank: usize) usize {
        const s = &c.shape;
        var n: usize = 0;
        for ([_]model.Module{ .gate_proj, .up_proj, .down_proj }) |m| n += @intFromBool(modules.contains(m));
        return n * (s.width + s.inner) *| rank *| s.experts *| s.layers;
    }
    pub fn turn(c: *const Config, i: usize) f64 {
        const t = turnBy(c.theta, i, c.turning()) / c.slower;
        const x = c.stretch orelse return t;
        const wave = 2 * std.math.pi / t;
        if (wave < x.from / x.high) return t;
        if (wave > x.from / x.low) return t / x.factor;
        const smooth = (x.from / wave - x.low) / (x.high - x.low);
        return (1 - smooth) * t / x.factor + smooth * t;
    }
};

const most_files = 200;
/// A Qwen3-MoE of 48 layers with 128 experts has 18,867, an adapter for it two
/// for each matrix.
const most_tensors = 40_000;
/// The files of a model; they stay open as long as it learns.
pub const Weights = struct {
    maps: [most_files]files.Map = @splat(.{}),
    index: [most_files]safetensors.Index = undefined,
    count: usize = 0,
    /// The one file is a GGUF.
    header: ?gguf.Header = null,
    /// Its norms are called as in Gemma, which has one behind each half.
    around: bool = false,

    pub fn isGguf(path: []const u8) bool {
        return path.len > 5 and std.ascii.eqlIgnoreCase(path[path.len - 5 ..], ".gguf");
    }
    /// `folder` may be a GGUF file.
    pub fn open(w: *Weights, memory: *Memory, folder: []const u8) Error!void {
        var b: [4096]u8 = undefined;
        if (isGguf(folder)) {
            w.maps[0] = try files.Map.open(folder);
            w.count = 1;
            var space: Storage = .init(try memory.take(u8, 16 << 20));
            w.header = gguf.read(w.maps[0].bytes, w.maps[0].bytes.len, &space) catch return error.WeightsBroken;
            return;
        }
        const room = try memory.take(safetensors.TensorInfo, most_tensors);
        const single = try files.join(&b, folder, "model.safetensors");
        if (files.exists(single)) return w.add(single, room);
        var list = try files.Map.open(try files.join(&b, folder, "model.safetensors.index.json"));
        defer list.close();
        const map = Json.parse(list.bytes).get("weight_map");
        if (!map.isObject()) return error.WeightsBroken;
        var names: [most_files][]const u8 = undefined;
        var n: usize = 0;
        var left = room;
        var it = map.members();
        next: while (it.next()) |m| {
            const name = m.value.word();
            for (names[0..n]) |known| if (std.mem.eql(u8, known, name)) continue :next;
            // A plain name: the list must not lead out of the folder.
            if (name.len == 0 or name[0] == '.' or std.mem.indexOfAny(u8, name, "/\\:") != null) return error.WeightsBroken;
            if (n == most_files) return error.TooManyWeights;
            names[n] = name;
            n += 1;
            try w.add(try files.join(&b, folder, name), left);
            left = left[w.index[w.count - 1].tensors.len..];
        }
        if (n == 0) return error.WeightsBroken;
    }
    fn add(w: *Weights, path: []const u8, room: []safetensors.TensorInfo) Error!void {
        w.maps[w.count] = try files.Map.open(path);
        w.count += 1;
        w.index[w.count - 1] = safetensors.Index.parse(w.maps[w.count - 1].bytes, room) catch |e| return if (e == error.CapacityExceeded) error.TooManyWeights else error.WeightsBroken;
    }
    pub fn close(w: *Weights) void {
        for (w.maps[0..w.count]) |*m| m.close();
        w.count = 0;
        w.header = null;
    }
    pub fn has(w: *const Weights, name: []const u8) bool {
        return w.find(name) != null or w.boxes(name) != null;
    }
    /// The tensor of a GGUF that has this name in the original files.
    fn boxes(w: *const Weights, name: []const u8) ?*const gguf.TensorInfo {
        const h = if (w.header) |*x| x else return null;
        var b: [160]u8 = undefined;
        const own = w.ownName(name, &b) orelse return null;
        for (h.tensors) |*t| if (std.mem.eql(u8, t.name, own)) return t;
        return null;
    }
    /// A tensor of a GGUF by its own name.
    pub fn named(w: *const Weights, own: []const u8) ?*const gguf.TensorInfo {
        for ((w.header orelse return null).tensors) |*t| if (std.mem.eql(u8, t.name, own)) return t;
        return null;
    }
    fn ownName(w: *const Weights, name: []const u8, b: *[160]u8) ?[]const u8 {
        const ends = [_][2][]const u8{ .{ "model.embed_tokens.weight", "token_embd.weight" }, .{ "lm_head.weight", "output.weight" }, .{ "model.norm.weight", "output_norm.weight" } };
        for (ends) |e| if (std.mem.eql(u8, name, e[0])) return e[1];
        const start = "model.layers.";
        if (!std.mem.startsWith(u8, name, start)) return null;
        const dot = std.mem.indexOfScalarPos(u8, name, start.len, '.') orelse return null;
        const last = std.mem.lastIndexOfScalar(u8, name, '.').?;
        if (last <= dot) return null;
        const parts = [_][2][]const u8{
            .{ "self_attn.q_proj", "attn_q" },      .{ "self_attn.k_proj", "attn_k" },           .{ "self_attn.v_proj", "attn_v" },      .{ "self_attn.o_proj", "attn_output" },
            .{ "mlp.gate_proj", "ffn_gate" },       .{ "mlp.up_proj", "ffn_up" },                .{ "mlp.down_proj", "ffn_down" },       .{ "input_layernorm", "attn_norm" },
            .{ "self_attn.q_norm", "attn_q_norm" }, .{ "post_attention_layernorm", if (w.around) "post_attention_norm" else "ffn_norm" }, .{ "self_attn.k_norm", "attn_k_norm" },
            .{ "self_attn.qkv_proj", "attn_qkv" },  .{ "pre_feedforward_layernorm", "ffn_norm" },          .{ "post_feedforward_layernorm", "post_ffw_norm" },
            .{ "mlp.gate_up_proj", "ffn_up" },      .{ "mlp.gate", "ffn_gate_inp" },                       .{ "block_sparse_moe.gate", "ffn_gate_inp" },
            .{ "block_sparse_moe.router.layer", "ffn_gate_inp" },
        };
        for (parts) |p| if (std.mem.eql(u8, name[dot + 1 .. last], p[0])) return std.fmt.bufPrint(b, "blk.{s}.{s}{s}", .{ name[start.len..dot], p[1], name[last..] }) catch null;
        return null;
    }
    /// Models that were stored without a last matrix leave out the first part
    /// of the names.
    pub fn find(w: *const Weights, name: []const u8) ?safetensors.TensorView {
        if (w.exact(name)) |v| return v;
        var b: [200]u8 = undefined;
        if (w.exact(bareName(name, &b) orelse return null)) |v| return v;
        const inner = wordsName(name, &b) orelse return null;
        if (w.exact(inner)) |v| return v;
        // The files of Gemma 3 have the two words the other way round.
        if (!std.mem.startsWith(u8, name, "model.")) return null;
        return w.exact(std.fmt.bufPrint(&b, "language_model.{s}", .{name}) catch return null);
    }
    /// In models that see, the names about words have a word more.
    fn wordsName(name: []const u8, b: *[200]u8) ?[]const u8 {
        const before = if (std.mem.startsWith(u8, name, "base_model.model.")) "base_model.model.".len else 0;
        const rest = name[before..];
        if (!std.mem.startsWith(u8, rest, "model.") or std.mem.startsWith(u8, rest, "model.visual.")) return null;
        return std.fmt.bufPrint(b, "{s}model.language_model.{s}", .{ name[0..before], rest["model.".len..] }) catch null;
    }
    /// The name without "model.", after what stands before it in adapters.
    fn bareName(name: []const u8, b: *[200]u8) ?[]const u8 {
        const before = if (std.mem.startsWith(u8, name, "base_model.model.")) "base_model.model.".len else 0;
        if (!std.mem.startsWith(u8, name[before..], "model.")) return null;
        return std.fmt.bufPrint(b, "{s}{s}", .{ name[0..before], name[before + "model.".len ..] }) catch null;
    }
    fn exact(w: *const Weights, name: []const u8) ?safetensors.TensorView {
        for (w.index[0..w.count]) |*i| if (i.view(name)) |v| return v;
        return null;
    }
};

pub const Loaded = struct {
    weights: Weights = .{},
    config: Config = undefined,
    model: model.Model(F) = undefined,
    params: []model.Param(F) = &.{},
    count: usize = 0,
    memory: *Memory = undefined,
    pool: *Pool = undefined,
    want: Want = undefined,
    /// Its names lack "model."; what is written has the same.
    bare: bool = false,
    /// Its names have "language_model." behind it.
    sees: bool = false,
    /// What went wrong, for people: a reason or the name of a weight.
    why: []const u8 = "",
    why_room: [200]u8 = undefined,

    /// `l` must stay where it is; `close` also after an error. Weights for 4
    /// bits are only looked up, and there is no room for gradients yet: see
    /// `here`.
    pub fn open(l: *Loaded, memory: *Memory, pool: *Pool, folder: []const u8, want: Want) Error!void {
        l.memory = memory;
        l.pool = pool;
        l.want = want;
        var b: [4096]u8 = undefined;
        l.why = "the GGUF file is not readable";
        try l.weights.open(memory, folder);
        if (l.weights.header) |*h| {
            l.config = try Config.ofGguf(h, &l.weights, &l.why);
            l.weights.around = l.config.kind.isGemma();
            if (want.adapter == null) return l.blame("all weights can only learn from the original model{s}", "", error.ModelUnsupported);
        } else {
            var config = try files.Map.open(try files.join(&b, folder, "config.json"));
            defer config.close();
            l.config = try Config.read(config.bytes, &l.why);
        }
        const s_kind = l.config.kind == .qwen3_5;
        if (s_kind and !want.states) return l.blame(other_kind ++ "{s}", "", error.ModelUnsupported);
        if ((s_kind or l.config.kind == .gemma3) and want.adapter == null) return l.blame("of this kind of model only adapters can learn{s}", "", error.ModelUnsupported);
        // Its layers with a state have matrices of their own in the place of
        // those for attention: who wants the ones wants the others.
        if (s_kind and want.earlier == null) {
            const own = &l.want.adapter.?.modules;
            for ([_]model.Module{ .q_proj, .k_proj, .v_proj, .o_proj }) |m| if (own.contains(m)) {
                for ([_]model.Module{ .in_proj_qkv, .in_proj_z, .in_proj_a, .in_proj_b, .out_proj }) |x| own.insert(x);
                break;
            };
        }
        if (want.vectors) l.config.shape.tied = true;
        l.bare = l.weights.header == null and l.weights.exact("embed_tokens.weight") != null;
        l.sees = l.weights.header == null and (l.weights.exact("model.language_model.embed_tokens.weight") != null or l.weights.exact("language_model.model.embed_tokens.weight") != null);
        const s = &l.config.shape;
        const full = want.adapter == null;
        const sight = if (want.squares > 0) l.config.eyes else null;
        if (want.squares > 0 and sight == null) return l.blame("this model cannot see: it takes no pictures{s}", "", error.ModelUnsupported);
        l.params = try memory.take(model.Param(F), 8 + s.layers * 3 * (model.module_count + 4) * want.adapters + s.layers * (1 + s.experts * 9) + if (sight) |e| e.layers * 3 * eyes.part_count else 0);
        l.model = .{ .shape = s.*, .pool = pool };
        if (want.adapter) |a| {
            if (a.rank == 0 or (a.modules.count() == 0 and (sight == null or a.parts.count() == 0))) return error.NothingToTrain;
            const alone = l.config.kind == .phi3 or s.experts > 0;
            if (alone and want.adapters > 1) {
                l.why = "of this kind of model only one adapter can learn at a time";
                return error.ModelUnsupported;
            }
            if (l.config.kind == .phi3 and (a.kind == .pissa or a.kind == .loftq)) {
                l.why = "this start of an adapter is not for this kind of model";
                return error.ModelUnsupported;
            }
            if (s.experts > 0 and want.earlier == null and want.lower) {
                const own = &l.want.adapter.?;
                for ([_]usize{ a.rank, 8, 4 }) |r| if (r <= a.rank) {
                    own.expert_rank = r;
                    if (l.config.expertNumbers(a.modules, r) <= want.expert_numbers) break;
                };
            }
            l.model.rank = a.rank;
            l.model.scale = @floatCast(a.scale());
            if (s.experts > 0) {
                l.model.expert_rank = l.want.adapter.?.ofExperts();
                l.model.expert_scale = l.model.scale;
            }
        }
        const turns = try memory.take(f64, l.config.turning() / 2);
        for (turns, 0..) |*t, i| t.* = l.config.turn(i);
        if (l.weights.header) |*h| for (h.tensors) |*t| if (std.mem.eql(u8, t.name, "rope_freqs.weight")) {
            // By how much each pair turns slower.
            if (t.type != .f32 or t.dims[0] != turns.len) return l.blame("the weight {s} is not readable", t.name, error.WeightsBroken);
            const by: [*]align(1) const f32 = @ptrCast(l.weights.maps[0].bytes.ptr + @as(usize, @intCast(h.data + t.offset)));
            for (turns, by[0..turns.len]) |*x, y| x.* /= y;
        };
        if (l.config.long) |*x| for (turns, x.by[@intFromBool(want.longest > x.from)][0..turns.len]) |*t, by| {
            t.* /= by;
        };
        l.model.turns = turns;
        l.model.turn_gain = l.config.turn_gain;
        if (l.config.near_theta > 0) {
            const near = try memory.take(f64, turns.len);
            for (near, 0..) |*t, i| t.* = l.config.nearTurn(i);
            l.model.near_turns = near;
        }
        l.model.table = try l.matrix("model.embed_tokens.weight", s.vocab, s.width, full or want.adapter.?.table or (s.tied and want.adapter.?.out), null);
        // Some files keep a table of their own although the config says tied.
        if (!s.tied) l.model.out = try l.matrix("lm_head.weight", s.vocab, s.width, full or want.adapter.?.out, null);
        l.model.last = try l.norm("model.norm.weight", s.width);
        l.model.layers = try memory.take(model.Layer(F), s.layers);
        for (l.model.layers, 0..) |*x, i| try l.layer(x, i);
        if (sight) |*e| try l.eyesOf(e);
        l.model.params = l.params[0..l.count];
        if (want.earlier) |e| {
            var all: usize = 0;
            for (e.weights.index[0..e.weights.count]) |*i| all += i.tensors.len;
            if (all != l.count) return l.blame("the adapter has parts that this model lacks, or that cannot learn here{s}", "", error.OtherBase);
        }
        l.why = "";
    }
    pub fn close(l: *Loaded) void {
        l.weights.close();
    }
    /// One more adapter for the same matrices, plain LoRA, with the start that
    /// it has when it is alone. Its parameters come behind the others in the
    /// same order.
    pub fn another(l: *Loaded, rank: usize, seed: u64) Error!void {
        const first = l.want;
        defer l.want = first;
        l.want.adapter.?.rank = rank;
        l.want.seed = seed;
        for (l.model.layers, 0..) |*x, i| for (&x.linear, std.enums.values(model.Module)) |*o, m| if (o.a != model.no_param) {
            var own = o.*;
            try l.adapterFor(&own, i, m, true);
        };
        l.model.params = l.params[0..l.count];
    }
    /// The processor does the work: packs what is to have 4 bits, and makes
    /// room for the gradients.
    pub fn here(l: *Loaded) Error!void {
        for (l.model.params) |*p| p.g = try l.memory.take(F, p.w.len);
        for (l.model.layers) |*x| {
            var all = x.all();
            while (all.next()) |o| switch (o.weight) {
                .param => {},
                .packed_rows => |p| if (p.bytes.len == 0) {
                    const to = try l.memory.take(u8, o.out * (o.in / 32 * p.type.blockBytes()));
                    if (!pack(l.pool, o.source.?, o.out, o.in, p.type, to)) {
                        l.why = not_numbers;
                        return error.WeightsBroken;
                    }
                    o.weight.packed_rows.bytes = to;
                },
                .plain => |r| if (r.more != null) {
                    const to = try l.memory.take(u16, o.out * o.in);
                    l.pool.each(o.out, &Half{ .from = r, .cols = o.in, .to = to });
                    o.weight.plain = .{ .ptr = @ptrCast(to.ptr), .stride = o.in, .kind = .bf16 };
                },
            };
        }
    }
    /// Works out what the adapters begin with where that hangs on the model.
    /// `stop` is asked between the matrices; true ends it, and so the run.
    pub fn begin(l: *Loaded, context: *anyopaque, stop: *const fn (*anyopaque, done: usize, total: usize) bool) Error!bool {
        const a = l.want.adapter orelse return true;
        if (l.want.earlier != null or a.kind == .lora) return true;
        var out: usize = 0;
        var in: usize = 0;
        var total: usize = 0;
        for (l.model.layers) |*x| {
            var all = x.all();
            while (all.next()) |o| if (o.a != model.no_param) {
                out = @max(out, o.out);
                in = @max(in, o.in);
                total += 1;
            };
        }
        if (l.model.eyes) |e| for (e.blocks) |*x| for (&x.linear) |*o| if (o.a != model.no_param) {
            if (a.kind != .dora) return l.blame("this start of an adapter is not for the layers that see{s}", "", error.NothingToTrain);
            var bad: std.atomic.Value(bool) = .init(false);
            l.pool.each(o.out, &Row{ .from = o.weight.plain, .cols = o.in, .small = false, .what = .dora, .to = &.{}, .lengths = l.params[o.length].w, .bad = &bad });
            if (bad.load(.acquire)) {
                l.why = not_numbers;
                return error.WeightsBroken;
            }
        };
        const whole = a.kind != .dora;
        const room = try l.memory.take(F, if (whole) out * in else 0);
        if (a.rank > starts.most_rank) return l.blame("this start of an adapter takes ranks up to 512{s}", "", error.NothingToTrain);
        var finder = try starts.Finder.init(l.memory, l.pool, if (whole) out else 1, if (whole) in else 1, if (whole) a.rank else 1);
        var done: usize = 0;
        for (l.model.layers, 0..) |*x, i| {
            var all = x.all();
            var m: usize = 0;
            while (all.next()) |o| : (m += 1) {
                if (o.a == model.no_param) continue;
                const rank = l.model.rankOf(o);
                if (stop(context, done, total)) return false;
                done += 1;
                const small = o.weight == .packed_rows and o.weight.packed_rows.bytes.len == 0;
                const from = switch (o.weight) {
                    .plain => |r| r,
                    .packed_rows => o.source.?,
                    .param => continue,
                };
                var bad: std.atomic.Value(bool) = .init(false);
                l.pool.each(o.out, &Row{ .from = from, .cols = o.in, .small = if (small) o.weight.packed_rows.type else null, .what = a.kind, .to = room, .lengths = if (a.kind == .dora) l.params[o.length].w[o.first..][0..o.out] else &.{}, .bad = &bad });
                if (bad.load(.acquire)) {
                    l.why = not_numbers;
                    return error.WeightsBroken;
                }
                if (!whole) continue;
                const wa = l.params[o.a].w;
                const wb = l.params[o.b].w;
                finder.find(room[0 .. o.out * o.in], o.out, o.in, rank, random.keyOf(l.want.seed, &.{ 0x57a7, i, m }), wa, wb);
                const by: F = @floatCast(1 / @sqrt(a.scale()));
                for (wa) |*v| v.* *= by;
                for (wb) |*v| v.* *= by;
                // The result is written as what was learned beyond this.
                const a0 = try l.memory.take(F, wa.len);
                const b0 = try l.memory.take(F, wb.len);
                @memcpy(a0, wa);
                for (b0, wb) |*v, w| v.* = -w;
                const low = &(try l.memory.take(matrixes.Low(F), 1))[0];
                low.* = .{ .a = a0, .b = b0, .rank = rank, .cols = o.in, .scale = l.model.scale };
                o.start = low;
                // A direction that is not there can still learn, as in LoRA.
                for (0..rank) |k| if (M.sumProduct(wa[k * o.in ..][0..o.in], wa[k * o.in ..][0..o.in]) == 0) {
                    const top = 1 / @sqrt(@as(f64, @floatFromInt(o.in)));
                    for (wa[k * o.in ..][0..o.in], 0..) |*v, at| v.* = @floatCast((random.unit(random.keyOf(l.want.seed, &.{ 0x10ad, i, m, k }), at) * 2 - 1) * top);
                };
                if (a.kind == .loftq) continue;
                if (o.weight == .packed_rows) {
                    o.source.?.more = low;
                    o.weight.packed_rows.bytes = &.{};
                } else o.weight.plain.more = low;
            }
        }
        return true;
    }
    const Row = struct {
        from: matrixes.Rows(F),
        cols: usize,
        small: ?quantize.Type,
        what: @FieldType(Adapter, "kind"),
        to: []F,
        lengths: []F,
        bad: *std.atomic.Value(bool),
        pub fn run(s: *const Row, row: usize) void {
            var total: f64 = 0;
            var at: usize = 0;
            while (at < s.cols) : (at += 256) {
                var x: [256]F = undefined;
                var small: [256]F = undefined;
                const n: usize = @min(256, s.cols - at);
                const got = s.from.part(row, at, x[0..n]);
                for (x[0..n], got) |*o, y| o.* = y;
                if (s.small) |kind| if (s.what != .pissa) {
                    var bytes: [256 / 32 * 34]u8 = undefined;
                    const part = bytes[0 .. n / 32 * kind.blockBytes()];
                    quantize.encodeRow(kind, x[0..n], part, null, null) catch return s.bad.store(true, .release);
                    model.unpackRow(kind, part, small[0..n]);
                    for (x[0..n], small[0..n]) |*o, y| o.* = if (s.what == .loftq) o.* - y else y;
                };
                for (x[0..n]) |v| total += @as(f64, v) * v;
                if (s.lengths.len == 0) @memcpy(s.to[row * s.cols + at ..][0..n], x[0..n]);
            }
            if (!std.math.isFinite(total)) s.bad.store(true, .release);
            if (s.lengths.len > 0) s.lengths[row] = @floatCast(@max(@sqrt(total), 1e-12));
        }
    };
    pub const not_numbers = "a weight holds something that is not a number";

    const Half = struct {
        from: matrixes.Rows(F),
        cols: usize,
        to: []u16,
        pub fn run(s: *const Half, row: usize) void {
            var at: usize = 0;
            while (at < s.cols) : (at += 256) {
                var x: [256]F = undefined;
                const n: usize = @min(256, s.cols - at);
                for (s.to[row * s.cols + at ..][0..n], s.from.part(row, at, x[0..n])) |*o, v| o.* = files.brain(v);
            }
        }
    };

    fn layer(l: *Loaded, x: *model.Layer(F), i: usize) Error!void {
        x.* = .{};
        const s = &l.config.shape;
        const state = l.config.states.isSet(i);
        var b: [160]u8 = undefined;
        const kind = l.config.kind;
        x.near = l.config.near.isSet(i);
        if (kind == .phi3) {
            try l.joined(x, i, "self_attn", "qkv_proj", &.{ .q_proj, .k_proj, .v_proj });
            try l.joined(x, i, "mlp", "gate_up_proj", &.{ .gate_proj, .up_proj });
        }
        for (&x.linear, std.enums.values(model.Module)) |*o, m| {
            const size = s.sizeOf(m, state);
            if (size[0] == 0 or o.out != 0) continue;
            const part = partOf(m);
            o.* = .{ .out = size[0], .in = size[1] };
            o.weight = try l.matrix(name(&b, "model.layers.{d}.{s}.{t}.weight", .{ i, part, m }), size[0], size[1], l.want.adapter == null, if (l.want.small != null) &o.source else null);
            const bias = name(&b, "model.layers.{d}.{s}.{t}.bias", .{ i, part, m });
            if (l.weights.has(bias)) {
                const v = try l.vector(bias, size[0]);
                o.bias = v.gain;
                o.bias_param = v.param;
            }
            if (l.want.adapter) |*a| try l.adapterFor(o, i, m, a.modules.contains(m));
        }
        x.first = try l.norm(name(&b, "model.layers.{d}.input_layernorm.weight", .{i}), s.width);
        x.second = try l.norm(name(&b, "model.layers.{d}.{s}.weight", .{ i, if (kind.isGemma()) "pre_feedforward_layernorm" else "post_attention_layernorm" }), s.width);
        if (kind.isGemma()) {
            x.after[0] = try l.norm(name(&b, "model.layers.{d}.post_attention_layernorm.weight", .{i}), s.width);
            x.after[1] = try l.norm(name(&b, "model.layers.{d}.post_feedforward_layernorm.weight", .{i}), s.width);
        }
        if (s.experts > 0) try l.expertsOf(x, i);
        if (state) x.still = .{
            .sums = try l.numbers(name(&b, "model.layers.{d}.linear_attn.conv1d.weight", .{i}), s.delta.mixed() * s.delta.kernel),
            .rate = try l.numbers(name(&b, "model.layers.{d}.linear_attn.A_log", .{i}), s.delta.values),
            .step = try l.numbers(name(&b, "model.layers.{d}.linear_attn.dt_bias", .{i}), s.delta.values),
            .gain = try l.numbers(name(&b, "model.layers.{d}.linear_attn.norm.weight", .{i}), s.delta.value),
        };
        if (!s.qk_norm or state) return;
        x.q = try l.norm(name(&b, "model.layers.{d}.self_attn.q_norm.weight", .{i}), s.head);
        x.k = try l.norm(name(&b, "model.layers.{d}.self_attn.k_norm.weight", .{i}), s.head);
    }
    /// Matrices that the file keeps as one, the first of them on top. They
    /// learn as one: with one `a`, and the same dropout.
    fn joined(l: *Loaded, x: *model.Layer(F), i: usize, part: []const u8, own: []const u8, modules: []const model.Module) Error!void {
        const s = &l.config.shape;
        var b: [160]u8 = undefined;
        var all: model.Linear(F) = .{ .in = s.width };
        var chosen = false;
        for (modules) |m| {
            all.out += s.sizeOf(m, false)[0];
            if (l.want.adapter) |*a| chosen = chosen or a.modules.contains(m);
        }
        const which = name(&b, "model.layers.{d}.{s}.{s}.weight", .{ i, part, own });
        const full = l.want.adapter == null;
        if (full) all.weight = try l.matrix(which, all.out, all.in, true, null);
        const from = if (full) undefined else try l.view(&l.weights, which, all.out, all.in, 2);
        if (l.want.adapter != null) {
            var c: [160]u8 = undefined;
            try l.adapterOf(&all, name(&c, "base_model.model.model.layers.{d}.{s}.{s}", .{ i, part, own }), chosen, random.keyOf(l.want.seed, &.{ 0x10ad, i, @backingInt(modules[0]) }));
        }
        var first: usize = 0;
        for (modules) |m| {
            const o = &x.linear[@backingInt(m)];
            o.* = all;
            o.out = s.sizeOf(m, false)[0];
            o.first = first;
            o.like = modules[0];
            if (!full) {
                var rows = from;
                rows.above += first;
                o.weight = l.frozen(rows, o.out, o.in, if (l.want.small != null) &o.source else null);
            }
            if (all.now.len > 0) o.now = all.now[first..][0..o.out];
            first += o.out;
        }
    }
    /// The router and the experts of a layer.
    fn expertsOf(l: *Loaded, x: *model.Layer(F), i: usize) Error!void {
        const s = &l.config.shape;
        const kind = l.config.kind;
        const full = l.want.adapter == null;
        const part = if (kind == .qwen3_moe) "mlp" else "block_sparse_moe";
        var b: [160]u8 = undefined;
        x.router = .{ .out = s.experts, .in = s.width, .exact = true };
        x.router.weight = try l.matrix(name(&b, "model.layers.{d}.{s}.{s}.weight", .{ i, part, if (kind == .granitemoe) "router.layer" else "gate" }), s.experts, s.width, full, null);
        x.experts = try l.memory.take(experts.Expert(F), s.experts);
        for (x.experts) |*e| e.* = .{};
        // Files that keep the matrices of all experts as one.
        const boxed = l.weights.header != null;
        var all: [3]matrixes.Rows(F) = undefined;
        var learned: [2]u32 = undefined;
        if (boxed) {
            for (&all, [_][]const u8{ "gate", "up", "down" }, 0..) |*o, which, k| {
                const size = expertSize(s, k);
                o.* = try l.stacked(name(&b, "blk.{d}.ffn_{s}_exps.weight", .{ i, which }), s.experts, size[0], size[1]);
            }
        } else if (kind == .granitemoe) {
            const in = name(&b, "model.layers.{d}.block_sparse_moe.input_linear.weight", .{i});
            all[0] = try l.stacked(in, s.experts, 2 * s.inner, s.width);
            if (full) learned[0] = try l.stack(in, all[0], s.experts, 2 * s.inner, s.width);
            const out = name(&b, "model.layers.{d}.block_sparse_moe.output_linear.weight", .{i});
            all[2] = try l.stacked(out, s.experts, s.width, s.inner);
            if (full) learned[1] = try l.stack(out, all[2], s.experts, s.width, s.inner);
        }
        const names = kind.expertNames();
        for (x.experts, 0..) |*e, n| for (&e.linear, [_]model.Module{ .gate_proj, .up_proj, .down_proj }, names, 0..) |*o, m, own, k| {
            const size = expertSize(s, k);
            o.* = .{ .out = size[0], .in = size[1], .expert = true };
            const small = if (l.want.small != null) &o.source else null;
            if (boxed) {
                all[k].above = n * size[0];
                o.weight = l.frozen(all[k], size[0], size[1], small);
            } else if (kind == .granitemoe) {
                // In one matrix all rows that gate and then the others.
                const row = if (k == 2) n * s.width else (2 * n + k) * s.inner;
                if (full) {
                    o.weight = .{ .param = learned[k / 2] };
                    o.first = row;
                } else {
                    var rows = all[k / 2 * 2];
                    rows.above = row;
                    o.weight = l.frozen(rows, size[0], size[1], small);
                }
            } else o.weight = try l.matrix(name(&b, "model.layers.{d}.{s}.experts.{d}.{s}.weight", .{ i, part, n, own }), size[0], size[1], full, small);
            if (l.want.adapter) |*a| try l.adapterOf(o, name(&b, "base_model.model.model.layers.{d}.{s}.experts.{d}.{s}", .{ i, part, n, own }), a.modules.contains(m), random.keyOf(l.want.seed, &.{ 0xe64e, i, n, k }));
        };
    }
    fn expertSize(s: *const model.Shape, part: usize) [2]usize {
        return if (part == 2) .{ s.width, s.inner } else .{ s.inner, s.width };
    }
    /// Matrices of one size behind each other; `above` chooses among them.
    fn stacked(l: *Loaded, which: []const u8, count: usize, rows: usize, cols: usize) Error!matrixes.Rows(F) {
        const wrong = "the weight {s} has another size than the model says";
        if (l.weights.header) |*h| {
            const t = l.weights.named(which) orelse return l.blame("the weight {s} is missing", which, error.WeightMissing);
            if (t.n_dims != 3 or t.dims[0] != cols or t.dims[1] != rows or t.dims[2] != count) return l.blame(wrong, which, error.WeightShape);
            if (t.type != .f32 and t.type != .f16 and t.type != .bf16 and !t.type.quantized()) return l.blame("the weight {s} is stored in a way that cannot be read", which, error.ModelUnsupported);
            return boxedRows(&l.weights, h, t, cols, 0);
        }
        const v = l.weights.find(which) orelse return l.blame("the weight {s} is missing", which, error.WeightMissing);
        const i = v.info;
        if (i.n_dims != 3 or i.shape[0] != count or i.shape[1] != rows or i.shape[2] != cols) return l.blame(wrong, which, error.WeightShape);
        return .{ .ptr = v.data.ptr, .stride = cols, .kind = switch (i.dtype) {
            .bf16 => .bf16,
            .f16 => .f16,
            .f32 => .real,
            else => return l.blame("the weight {s} is not made of 16 or 32 bit numbers", which, error.ModelUnsupported),
        } };
    }
    /// All of them learn.
    fn stack(l: *Loaded, which: []const u8, from: matrixes.Rows(F), count: usize, rows: usize, cols: usize) Error!u32 {
        const at = try l.param(which, count * rows, cols);
        l.params[at].stack = count;
        l.pool.each(count * rows, &Copy{ .from = from, .cols = cols, .to = l.params[at].w });
        return at;
    }
    fn boxedRows(w: *const Weights, h: *const gguf.Header, t: *const gguf.TensorInfo, cols: usize, pairs: usize) matrixes.Rows(F) {
        return .{ .ptr = w.maps[0].bytes.ptr + @as(usize, @intCast(h.data + t.offset)), .stride = cols, .pairs = pairs, .type = t.type, .kind = switch (t.type) {
            .f32 => .real,
            .f16 => .f16,
            .bf16 => .bf16,
            else => .boxed,
        } };
    }
    /// Where a layer has the matrix, in the names of the files.
    fn partOf(m: model.Module) []const u8 {
        return switch (m) {
            .q_proj, .k_proj, .v_proj, .o_proj => "self_attn",
            .gate_proj, .up_proj, .down_proj => "mlp",
            else => "linear_attn",
        };
    }
    fn adapterFor(l: *Loaded, o: *model.Linear(F), i: usize, m: model.Module, chosen: bool) Error!void {
        var b: [160]u8 = undefined;
        try l.adapterOf(o, name(&b, "base_model.model.model.layers.{d}.{s}.{t}", .{ i, partOf(m), m }), chosen, random.keyOf(l.want.seed, &.{ 0x10ad, i, @backingInt(m) }));
    }
    /// `start`: the matrix's name in the adapter's files.
    fn adapterOf(l: *Loaded, o: *model.Linear(F), start: []const u8, chosen: bool, key: u64) Error!void {
        const a = &l.want.adapter.?;
        const rank = if (o.expert) a.ofExperts() else a.rank;
        var b: [160]u8 = undefined;
        const a_name = name(&b, "{s}.lora_A.weight", .{start});
        if (!(if (l.want.earlier) |e| e.weights.has(a_name) else chosen)) return;
        o.a = try l.param(a_name, rank, o.in);
        const top = 1 / @sqrt(@as(f64, @floatFromInt(o.in)));
        if (l.want.earlier == null) for (l.params[o.a].w, 0..) |*w, at| {
            w.* = @floatCast((random.unit(key, at) * 2 - 1) * top);
        };
        o.b = try l.param(name(&b, "{s}.lora_B.weight", .{start}), o.out, rank);
        l.params[o.b].group = .second_factor;
        if (a.kind == .dora) {
            o.length = try l.param(name(&b, "{s}.lora_magnitude_vector", .{start}), 1, o.out);
            l.params[o.length].decay = false;
            o.now = try l.memory.take(F, o.out);
        }
        const e = l.want.earlier orelse return;
        for ([_]u32{ o.a, o.b, o.length }) |at| if (at != model.no_param) {
            const q = &l.params[at];
            l.pool.each(q.rows, &Copy{ .from = try l.view(&e.weights, q.name, q.rows, q.cols, if (at == o.length) 1 else 2), .cols = q.cols, .to = q.w });
        };
    }
    /// A tensor of any shape as `n` numbers.
    fn numbers(l: *Loaded, which: []const u8, n: usize) Error![]F {
        const v = l.weights.find(which) orelse return l.blame("the weight {s} is missing", which, error.WeightMissing);
        var all: usize = 1;
        for (v.info.shape[0..v.info.n_dims]) |x| all *= x;
        if (all != n) return l.blame("the weight {s} has another size than the model says", which, error.WeightShape);
        const from: matrixes.Rows(F) = .{ .ptr = v.data.ptr, .stride = n, .kind = switch (v.info.dtype) {
            .bf16 => .bf16,
            .f16 => .f16,
            .f32 => .real,
            else => return l.blame("the weight {s} is not made of 16 or 32 bit numbers", which, error.ModelUnsupported),
        } };
        const to = try l.memory.take(F, n);
        Copy.run(&.{ .from = from, .cols = n, .to = to }, 0);
        return to;
    }
    fn centre(l: *Loaded, comptime f: []const u8, args: anytype, n: usize) Error!eyes.Centre(F) {
        var b: [160]u8 = undefined;
        return .{ .gain = try l.numbers(name(&b, f ++ ".weight", args), n), .bias = try l.numbers(name(&b, f ++ ".bias", args), n) };
    }
    /// A matrix of the eyes; it does not learn itself.
    fn dense(l: *Loaded, comptime f: []const u8, args: anytype, size: [2]usize) Error!model.Linear(F) {
        var b: [160]u8 = undefined;
        return .{
            .out = size[0],
            .in = size[1],
            .weight = .{ .plain = try l.view(&l.weights, name(&b, f ++ ".weight", args), size[0], size[1], 2) },
            .bias = try l.numbers(name(&b, f ++ ".bias", args), size[0]),
        };
    }
    fn eyesOf(l: *Loaded, s: *const eyes.Shape) Error!void {
        const e = &(try l.memory.take(eyes.Eyes(F), 1))[0];
        e.* = .{ .shape = s.*, .most = l.want.squares };
        // The sum over two pictures of a film: for a still one they are alike.
        const w = s.width;
        const half = s.patch * s.patch;
        const both = try l.numbers("model.visual.patch_embed.proj.weight", w * 2 * s.dots());
        const one = try l.memory.take(F, w * s.dots());
        for (0..w * 3) |i| for (one[i * half ..][0..half], both[2 * i * half ..][0..half], both[(2 * i + 1) * half ..][0..half]) |*o, x, y| {
            o.* = x + y;
        };
        e.patch = .{ .out = w, .in = s.dots(), .weight = .{ .plain = .of(one.ptr, s.dots()) }, .bias = try l.numbers("model.visual.patch_embed.proj.bias", w) };
        e.places = try l.view(&l.weights, "model.visual.pos_embed.weight", s.side * s.side, w, 2);
        e.blocks = try l.memory.take(eyes.Block(F), s.layers);
        for (e.blocks, 0..) |*x, i| {
            x.* = .{};
            x.first = try l.centre("model.visual.blocks.{d}.norm1", .{i}, w);
            x.second = try l.centre("model.visual.blocks.{d}.norm2", .{i}, w);
            for (&x.linear, std.enums.values(eyes.Part)) |*o, part| {
                const where = switch (part) {
                    .qkv, .proj => "attn",
                    else => "mlp",
                };
                o.* = try l.dense("model.visual.blocks.{d}.{s}.{t}", .{ i, where, part }, s.sizeOf(part));
                var b: [160]u8 = undefined;
                if (l.want.adapter) |*a| try l.adapterOf(o, name(&b, "base_model.model.model.visual.blocks.{d}.{s}.{t}", .{ i, where, part }), a.parts.contains(part), random.keyOf(l.want.seed, &.{ 0xe7e5, i, @backingInt(part) }));
            }
        }
        e.last = try l.centre("model.visual.merger.norm", .{}, w);
        e.join = try l.dense("model.visual.merger.linear_fc1", .{}, .{ 4 * w, 4 * w });
        e.give = try l.dense("model.visual.merger.linear_fc2", .{}, .{ s.out, 4 * w });
        l.model.eyes = e;
    }
    fn name(b: *[160]u8, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(b, f, args) catch unreachable;
    }
    fn blame(l: *Loaded, comptime f: []const u8, which: []const u8, e: Error) Error {
        l.why = std.fmt.bufPrint(&l.why_room, f, .{which}) catch which;
        return e;
    }
    pub fn view(l: *Loaded, w: *const Weights, which: []const u8, rows: usize, cols: usize, dims: u8) Error!matrixes.Rows(F) {
        const own = w == &l.weights;
        if (w.boxes(which)) |t| {
            if (t.n_dims != dims or t.dims[0] != cols or (dims == 2 and t.dims[1] != rows)) return if (own) l.blame("the weight {s} has another size than the model says", which, error.WeightShape) else l.blame("{s} has another size", which, error.OtherBase);
            const h = &w.header.?;
            const s = &l.config.shape;
            const turned = (l.config.kind == .llama or l.config.kind == .mixtral or l.config.kind == .granite or l.config.kind == .granitemoe) and (std.mem.endsWith(u8, which, "q_proj.weight") or std.mem.endsWith(u8, which, "k_proj.weight"));
            // Mistral's files call themselves llama as well, and turn alike.
            if (t.type != .f32 and t.type != .f16 and t.type != .bf16 and !t.type.quantized()) return l.blame("the weight {s} is stored in a way that cannot be read", which, error.ModelUnsupported);
            return boxedRows(w, h, t, cols, if (turned) s.head else 0);
        }
        const v = w.find(which) orelse return l.blame("the weight {s} is missing", which, error.WeightMissing);
        const i = v.info;
        const right = if (dims == 1) i.n_dims == 1 and i.shape[0] == cols else i.n_dims == 2 and i.shape[0] == rows and i.shape[1] == cols;
        if (!right) return if (own) l.blame("the weight {s} has another size than the model says", which, error.WeightShape) else l.blame("{s} has another size", which, error.OtherBase);
        return .{ .ptr = v.data.ptr, .stride = cols, .kind = switch (i.dtype) {
            .bf16 => .bf16,
            .f16 => .f16,
            .f32 => .real,
            else => return l.blame("the weight {s} is not made of 16 or 32 bit numbers", which, error.ModelUnsupported),
        } };
    }
    fn param(l: *Loaded, which: []const u8, rows: usize, cols: usize) Error!u32 {
        var b: [200]u8 = undefined;
        const own = if (l.bare) Weights.bareName(which, &b) orelse which else if (l.sees) Weights.wordsName(which, &b) orelse which else which;
        const text = try l.memory.take(u8, own.len);
        @memcpy(text, own);
        const n = std.math.mul(usize, rows, cols) catch return error.NotEnoughMemory;
        l.params[l.count] = .{ .name = text, .rows = rows, .cols = cols, .w = try l.memory.take(F, n) };
        l.count += 1;
        return @intCast(l.count - 1);
    }
    fn matrix(l: *Loaded, which: []const u8, rows: usize, cols: usize, learns: bool, small: ?*?matrixes.Rows(F)) Error!model.Weight(F) {
        const from = try l.view(&l.weights, which, rows, cols, 2);
        if (learns) {
            var b: [160]u8 = undefined;
            // Whole weights in an adapter have its way of naming.
            const at = try l.param(if (l.want.adapter == null) which else name(&b, "base_model.model.{s}", .{which}), rows, cols);
            const own = if (l.want.earlier) |e| try l.view(&e.weights, l.params[at].name, rows, cols, 2) else from;
            l.pool.each(rows, &Copy{ .from = own, .cols = cols, .to = l.params[at].w });
            l.params[at].words = std.mem.indexOf(u8, which, "layers.") == null;
            if (std.mem.eql(u8, which, "model.embed_tokens.weight")) l.params[at].group = .table;
            return .{ .param = at };
        }
        return l.frozen(from, rows, cols, small);
    }
    /// A matrix that does not learn, in 4 bits when `small` is given.
    fn frozen(l: *Loaded, from: matrixes.Rows(F), rows: usize, cols: usize, small: ?*?matrixes.Rows(F)) model.Weight(F) {
        _ = l;
        if (small) |source| if (cols % 32 == 0) {
            source.* = from;
            // Already as it is wanted.
            const kind = l.want.small.?;
            const line = cols / 32 * kind.blockBytes();
            if (from.kind == .boxed and from.type == kind and from.pairs == 0) return .{ .packed_rows = .{ .type = kind, .bytes = @alignCast(from.ptr[from.above * line ..][0 .. rows * line]) } };
            return .{ .packed_rows = .{ .type = kind, .bytes = &.{} } };
        };
        return .{ .plain = from };
    }
    fn vector(l: *Loaded, which: []const u8, n: usize) Error!model.Norm(F) {
        const from = try l.view(&l.weights, which, 1, n, 1);
        // These store how far their norms are from one; the makers of GGUF
        // files add it.
        const less = l.weights.header == null and (l.config.kind == .qwen3_5 or l.config.kind.isGemma()) and std.mem.endsWith(u8, which, "norm.weight");
        if (l.want.adapter == null) {
            const at = try l.param(which, 1, n);
            l.params[at].decay = false;
            Copy.run(&.{ .from = from, .cols = n, .to = l.params[at].w }, 0);
            if (less) for (l.params[at].w) |*x| {
                x.* += 1;
            };
            l.params[at].less = less;
            return .{ .param = at };
        }
        const to = try l.memory.take(F, n);
        Copy.run(&.{ .from = from, .cols = n, .to = to }, 0);
        if (less) for (to) |*x| {
            x.* += 1;
        };
        return .{ .gain = to };
    }
    const norm = vector;
    const Copy = struct {
        from: matrixes.Rows(F),
        cols: usize,
        to: []F,
        pub fn run(c: *const Copy, row: usize) void {
            const out = c.to[row * c.cols ..][0..c.cols];
            const got = c.from.part(row, 0, out);
            if (c.from.kind == .real) for (out, got) |*o, x| {
                o.* = x;
            };
        }
    };
    const matrixes = @import("matrix.sig");
    const M = matrixes.Matrix(F);
};

/// Rows to 4 or 8 bits; false when there is something that is not a number.
pub fn pack(pool: *Pool, from: @import("matrix.sig").Rows(F), rows: usize, cols: usize, kind: quantize.Type, to: []u8) bool {
    const Job = struct {
        from: @TypeOf(from),
        cols: usize,
        kind: quantize.Type,
        to: []u8,
        bad: *std.atomic.Value(bool),
        pub fn run(p: *const @This(), row: usize) void {
            var at: usize = 0;
            while (at < p.cols) : (at += 256) {
                var x: [256]F = undefined;
                const n: usize = @min(256, p.cols - at);
                const got = p.from.part(row, at, x[0..n]);
                if (p.from.kind == .real) for (x[0..n], got) |*o, y| {
                    o.* = y;
                };
                const size = p.kind.blockBytes();
                quantize.encodeRow(p.kind, x[0..n], p.to[(row * p.cols + at) / 32 * size ..][0 .. n / 32 * size], null, null) catch p.bad.store(true, .release);
            }
        }
    };
    var bad: std.atomic.Value(bool) = .init(false);
    pool.each(rows, &Job{ .from = from, .cols = cols, .kind = kind, .to = to, .bad = &bad });
    return !bad.load(.acquire);
}

test "config: what is taken, what is refused with a reason" {
    const t = std.testing;
    var why: []const u8 = "";
    const good = "{\"model_type\":\"llama\",\"hidden_size\":64,\"num_attention_heads\":4,\"num_key_value_heads\":2,\"num_hidden_layers\":2,\"intermediate_size\":96,\"vocab_size\":50";
    const c = try Config.read(good ++ ",\"rope_scaling\":{\"rope_type\":\"llama3\",\"factor\":8.0,\"low_freq_factor\":1.0,\"high_freq_factor\":4.0,\"original_max_position_embeddings\":8192}}", &why);
    try t.expect(c.shape.head == 16 and c.shape.groups == 2 and !c.shape.tied and c.turn(0) == 1);
    // Slow turns are slowed by the whole factor.
    const far: Config = .{ .kind = .llama, .context = 1, .theta = 1e9, .shape = c.shape, .stretch = c.stretch };
    try t.expectApproxEqRel(std.math.pow(f64, 1e9, -14.0 / 16.0) / 8, far.turn(7), 1e-12);
    const newer = try Config.read(good ++ ",\"rope_parameters\":{\"rope_type\":\"default\",\"rope_theta\":5000}}", &why);
    try t.expect(newer.theta == 5000 and newer.stretch == null);
    try t.expectError(error.ModelUnsupported, Config.read(good ++ ",\"rope_scaling\":{\"type\":\"yarn\",\"factor\":2}}", &why));
    try t.expect(why.len > 0);
    try t.expectError(error.ModelUnsupported, Config.read(good ++ ",\"quantization_config\":{}}", &why));
    try t.expectError(error.ModelUnsupported, Config.read("{\"model_type\":\"mamba\"}", &why));
    try t.expectError(error.ConfigBroken, Config.read("{\"model_type\":\"llama\",\"hidden_size\":64}", &why));
    try t.expectError(error.ConfigBroken, Config.read("no", &why));
    const sees = "{\"model_type\":\"qwen3_5\",\"tie_word_embeddings\":true,\"text_config\":{\"hidden_size\":64,\"num_attention_heads\":4,\"num_key_value_heads\":2,\"head_dim\":32,\"num_hidden_layers\":5,\"intermediate_size\":96,\"vocab_size\":50,\"rope_parameters\":{\"rope_type\":\"default\",\"rope_theta\":100,\"partial_rotary_factor\":0.25,\"mrope_section\":[2,1,1]}}," ++
        "\"vision_config\":{\"depth\":2,\"hidden_size\":48,\"num_heads\":3,\"intermediate_size\":80,\"out_hidden_size\":64,\"num_position_embeddings\":36}}";
    const both = try Config.read(sees, &why);
    try t.expect(both.shape.gated and both.shape.tied and both.turned == 8 and both.eyes.?.side == 6 and both.shape.delta.mixed() == 2 * 16 * 128 + 32 * 128);
    try t.expect(both.states.isSet(2) and !both.states.isSet(3) and both.states.isSet(4));
    try t.expectApproxEqRel(0.1, both.turn(2), 1e-12);
}
test "a folder comes in: frozen, packed, learning, and in two files" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
        var one: Loaded = .{};
        var header: [16 << 10]u8 = undefined;
    };
    try S.pool.start(3);
    defer S.pool.stop();
    defer S.memory.close();
    const dir = "train-load-test";
    if (files.exists(dir)) try files.removeFolder(dir);
    defer files.removeFolder(dir) catch {};

    const w = 32;
    const names = [_]struct { []const u8, usize, usize }{
        .{ "model.embed_tokens.weight", 20, w },              .{ "model.norm.weight", 1, w },
        .{ "model.layers.0.input_layernorm.weight", 1, w },   .{ "model.layers.0.post_attention_layernorm.weight", 1, w },
        .{ "model.layers.0.self_attn.q_proj.weight", w, w },  .{ "model.layers.0.self_attn.k_proj.weight", 16, w },
        .{ "model.layers.0.self_attn.v_proj.weight", 16, w }, .{ "model.layers.0.self_attn.o_proj.weight", w, w },
        .{ "model.layers.0.self_attn.q_proj.bias", 1, w },    .{ "model.layers.0.mlp.gate_proj.weight", 64, w },
        .{ "model.layers.0.mlp.up_proj.weight", 64, w },      .{ "model.layers.0.mlp.down_proj.weight", w, 64 },
    };
    var tensors: [names.len]files.Tensor = undefined;
    for (&tensors, names, 0..) |*o, n, i| {
        const x = try S.memory.take(f32, n[1] * n[2]);
        for (x, 0..) |*v, at| v.* = @floatCast(if (n[1] == 1) 1 else (random.unit(i, at) - 0.5) * 0.5);
        o.* = .{ .name = n[0], .shape = if (n[1] == 1) .{ n[2], 0 } else .{ n[1], n[2] }, .dims = if (n[1] == 1) 1 else 2, .kind = if (i % 3 == 0) .F32 else .BF16, .numbers = x };
    }
    const config = "{\"model_type\":\"qwen2\",\"hidden_size\":32,\"num_attention_heads\":4,\"num_key_value_heads\":2,\"num_hidden_layers\":1,\"intermediate_size\":64,\"vocab_size\":20,\"tie_word_embeddings\":true}";
    const line: model.Line = .{ .tokens = &.{ 1, 5, 9, 3 }, .segments = &.{.{ .start = 0, .end = 4 }}, .targets = &.{ 5, 9, 3, -1 } };
    var losses: [5]f64 = undefined;
    const all: Want = .{ .adapter = null };
    const never = struct {
        fn stop(_: *anyopaque, _: usize, _: usize) bool {
            return false;
        }
    }.stop;
    const lora: Adapter = .{ .rank = 4, .alpha = 8 };
    for (&losses, [_]Want{ all, .{ .adapter = lora }, .{ .adapter = lora, .small = .q4_0 }, .{ .adapter = lora, .small = .q8_0 }, all }, 0..) |*loss, want, i| {
        if (i == 0 or i == 4) {
            var f: files.Folder = .{};
            try f.begin(dir, 0);
            try f.file("config.json", config);
            if (i == 0) try files.writeTensors(&f, "model.safetensors", &tensors, &S.header) else {
                try files.writeTensors(&f, "a.safetensors", tensors[0..5], &S.header);
                try files.writeTensors(&f, "b.safetensors", tensors[5..], &S.header);
                try f.file("model.safetensors.index.json", "{\"weight_map\":{\"x\":\"a.safetensors\",\"y\":\"b.safetensors\",\"z\":\"a.safetensors\"}}");
            }
            try f.finish();
        }
        S.one = .{};
        defer S.one.close();
        try S.one.open(&S.memory, &S.pool, dir, want);
        try S.one.here();
        try t.expectEqual(if (want.adapter == null) names.len else @as(usize, 14), S.one.count);
        try S.one.model.prepare(&S.memory, 4, .on, true, false);
        loss.* = try S.one.model.loss(&line);
        try t.expectEqual(loss.*, try S.one.model.train(&line, &.{ .scale = 1 }));
        var moved: f64 = 0;
        for (S.one.model.params) |p| for (p.g) |g| {
            moved += @abs(g);
        };
        try t.expect(moved > 0);
    }
    // A fresh adapter changes nothing, 4 bits a little, two files nothing.
    try t.expectApproxEqAbs(losses[0], losses[1], 1e-5);
    try t.expect(losses[2] != losses[1]);
    try t.expectApproxEqAbs(losses[1], losses[2], 0.2);
    try t.expect(losses[3] != losses[1] and @abs(losses[3] - losses[1]) < @abs(losses[2] - losses[1]));
    try t.expectEqual(losses[0], losses[4]);

    // The other kinds: DoRA begins as LoRA in 4 bits, the starts mend it.
    for ([_]@FieldType(Adapter, "kind"){ .dora, .loftq, .pissa }) |kind| {
        S.one = .{};
        defer S.one.close();
        var a = lora;
        a.kind = kind;
        a.rank = 8;
        try S.one.open(&S.memory, &S.pool, dir, .{ .adapter = a, .small = .q4_0 });
        try t.expect(try S.one.begin(&S.one, never));
        try S.one.here();
        try S.one.model.prepare(&S.memory, 4, .on, true, false);
        S.one.model.renew();
        const loss = try S.one.model.loss(&line);
        try t.expectEqual(loss, try S.one.model.train(&line, &.{ .scale = 1 }));
        if (kind == .dora) try t.expectApproxEqAbs(losses[2], loss, 1e-5) else {
            // Rounded weight and adapter together are nearer than it alone.
            const x = &S.one.model.layers[0].linear[0];
            const from = tensors[4].numbers;
            var off: [2]f64 = @splat(0);
            for (0..w) |row| {
                var alone: [w]f32 = undefined;
                var part: [18]u8 = undefined;
                try quantize.encodeRow(.q4_0, from[row * w ..][0..w], &part, null, null);
                model.unpackRow(.q4_0, &part, @as([]f32, &alone));
                var both: [w]f32 = undefined;
                model.unpackRow(.q4_0, x.weight.packed_rows.bytes[row * 18 ..][0..18], @as([]f32, &both));
                for (0..a.rank) |r| @import("matrix.sig").Matrix(f32).add(&both, S.one.params[x.a].w[r * w ..][0..w], S.one.params[x.b].w[row * a.rank + r] * S.one.model.scale);
                for (from[row * w ..][0..w], alone, both) |v, y, z| {
                    off[0] += (v - y) * (v - y);
                    off[1] += (v - z) * (v - z);
                }
            }
            try t.expect(off[1] < 0.8 * off[0]);
            for (S.one.model.layers[0].linear) |o| if (o.a != model.no_param) try t.expect(o.start != null);
        }
        for (S.one.model.params) |p| {
            var moved: f64 = 0;
            // B is still nothing there.
            if (kind == .dora and std.mem.endsWith(u8, p.name, "lora_A.weight")) continue;
            for (p.g) |g| moved += @abs(g);
            try t.expect(moved > 0);
        }
    }

    // What is wrong has a name, and a list cannot lead elsewhere.
    for ([_][]const u8{ "{\"weight_map\":{\"x\":\"../a.safetensors\"}}", "{\"weight_map\":{\"x\":\"a.safetensors\"}}" }, [_]Error{ error.WeightsBroken, error.WeightMissing }) |index, want| {
        var f: files.Folder = .{};
        try f.begin(dir, 0);
        try f.file("config.json", config);
        try files.writeTensors(&f, "a.safetensors", tensors[0..5], &S.header);
        try f.file("model.safetensors.index.json", index);
        try f.finish();
        S.one = .{};
        defer S.one.close();
        try t.expectError(want, S.one.open(&S.memory, &S.pool, dir, all));
        if (want == error.WeightMissing) try t.expectEqualStrings("the weight model.layers.0.self_attn.k_proj.weight is missing", S.one.why);
    }
}
test "config: experts, Phi-3 and Gemma" {
    const t = std.testing;
    var why: []const u8 = "";
    const sizes = "\"hidden_size\":64,\"num_attention_heads\":4,\"num_key_value_heads\":2,\"num_hidden_layers\":3,\"intermediate_size\":96,\"vocab_size\":50";
    const m = try Config.read("{\"model_type\":\"mixtral\",\"num_local_experts\":8,\"num_experts_per_tok\":2,\"sliding_window\":null," ++ sizes ++ "}", &why);
    try t.expect(m.shape.experts == 8 and m.shape.used == 2 and m.shape.inner == 96 and m.shape.window == 0);
    const q = try Config.read("{\"model_type\":\"qwen3_moe\",\"num_experts\":16,\"num_experts_per_tok\":4,\"moe_intermediate_size\":32,\"norm_topk_prob\":true,\"decoder_sparse_step\":1,\"mlp_only_layers\":[]," ++ sizes ++ "}", &why);
    try t.expect(q.shape.experts == 16 and q.shape.inner == 32 and q.shape.qk_norm);
    try t.expectError(error.ModelUnsupported, Config.read("{\"model_type\":\"qwen3_moe\",\"num_experts\":16,\"num_experts_per_tok\":4,\"moe_intermediate_size\":32,\"norm_topk_prob\":true,\"mlp_only_layers\":[1]," ++ sizes ++ "}", &why));
    try t.expectError(error.ConfigBroken, Config.read("{\"model_type\":\"mixtral\",\"num_local_experts\":2,\"num_experts_per_tok\":3," ++ sizes ++ "}", &why));
    const g = try Config.read("{\"model_type\":\"granitemoe\",\"num_local_experts\":4,\"num_experts_per_tok\":2,\"embedding_multiplier\":12.0,\"residual_multiplier\":0.22,\"attention_multiplier\":0.015625,\"logits_scaling\":8.0," ++ sizes ++ "}", &why);
    try t.expect(g.shape.word_gain == 12 and g.shape.half_gain == 0.22 and g.shape.looks() == 0.015625 and g.shape.score_gain == 0.125);
    // Rows that a layer with experts lacks, and theirs.
    try t.expectEqual([2]usize{ 0, 0 }, g.shape.sizeOf(.gate_proj, false));
    const p = try Config.read("{\"model_type\":\"phi3\",\"sliding_window\":10,\"max_position_embeddings\":64,\"original_max_position_embeddings\":16,\"rope_scaling\":{\"type\":\"longrope\",\"short_factor\":[1,1,1,1,1,1,1,1],\"long_factor\":[1,2,3,4,5,6,7,8]}," ++ sizes ++ "}", &why);
    try t.expect(p.shape.window == 10 and p.near.isSet(0) and p.near.isSet(2) and p.long.?.from == 16 and p.long.?.by[1][7] == 8);
    try t.expectApproxEqRel(@sqrt(1 + @log(4.0) / @log(16.0)), p.turn_gain, 1e-12);
    const two = try Config.read("{\"model_type\":\"gemma2\",\"head_dim\":32,\"query_pre_attn_scalar\":64,\"sliding_window\":8," ++ sizes ++ "}", &why);
    try t.expect(two.shape.tied and two.shape.bend == .gelu and two.shape.word_gain == 8 and two.shape.looks() == 0.125 and two.shape.look_cap == 50 and two.shape.score_cap == 30);
    try t.expect(two.near.isSet(0) and !two.near.isSet(1) and two.near.isSet(2));
    const three = try Config.read("{\"model_type\":\"gemma3_text\",\"head_dim\":32,\"query_pre_attn_scalar\":256,\"sliding_window\":512," ++ sizes ++ "}", &why);
    try t.expect(three.shape.qk_norm and three.shape.look_cap == 0 and three.shape.score_cap == 0 and three.near_theta == 10000 and three.theta == 1_000_000);
}
test "the same numbers in the files of Llama and Phi-3, of Mixtral and Granite" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
        var one: Loaded = .{};
        var header: [16 << 10]u8 = undefined;
        fn write(dir: []const u8, config: []const u8, tensors: []const files.Tensor) !void {
            var f: files.Folder = .{};
            try f.begin(dir, 0);
            try f.file("config.json", config);
            try files.writeTensors(&f, "model.safetensors", tensors, &header);
            try f.finish();
        }
    };
    try S.pool.start(3);
    defer S.pool.stop();
    defer S.memory.close();
    const dir = "train-load-kinds-test";
    if (files.exists(dir)) try files.removeFolder(dir);
    defer files.removeFolder(dir) catch {};
    const w = 32;
    const line: model.Line = .{ .tokens = &.{ 1, 5, 9, 3 }, .segments = &.{.{ .start = 0, .end = 4 }}, .targets = &.{ 5, 9, 3, -1 } };
    const fill = struct {
        fn of(key: u64, n: usize) ![]f32 {
            const x = try S.memory.take(f32, n);
            for (x, 0..) |*v, at| v.* = @floatCast((random.unit(key, at) - 0.5) * 0.5);
            return x;
        }
        fn both(parts: []const []const f32) ![]f32 {
            var n: usize = 0;
            for (parts) |x| n += x.len;
            const out = try S.memory.take(f32, n);
            n = 0;
            for (parts) |x| {
                @memcpy(out[n..][0..x.len], x);
                n += x.len;
            }
            return out;
        }
    };
    const ones = try S.memory.take(f32, w);
    @memset(ones, 1);
    const common = [_]files.Tensor{
        .{ .name = "model.embed_tokens.weight", .shape = .{ 20, w }, .numbers = try fill.of(1, 20 * w) },
        .{ .name = "model.norm.weight", .shape = .{ w, 0 }, .dims = 1, .numbers = ones },
        .{ .name = "model.layers.0.input_layernorm.weight", .shape = .{ w, 0 }, .dims = 1, .numbers = ones },
        .{ .name = "model.layers.0.post_attention_layernorm.weight", .shape = .{ w, 0 }, .dims = 1, .numbers = ones },
        .{ .name = "model.layers.0.self_attn.o_proj.weight", .shape = .{ w, w }, .numbers = try fill.of(2, w * w) },
    };
    const q = try fill.of(3, w * w);
    const k = try fill.of(4, 16 * w);
    const v = try fill.of(5, 16 * w);
    const heads = [_]files.Tensor{
        .{ .name = "model.layers.0.self_attn.q_proj.weight", .shape = .{ w, w }, .numbers = q },
        .{ .name = "model.layers.0.self_attn.k_proj.weight", .shape = .{ 16, w }, .numbers = k },
        .{ .name = "model.layers.0.self_attn.v_proj.weight", .shape = .{ 16, w }, .numbers = v },
    };
    const sizes = "\"hidden_size\":32,\"num_attention_heads\":4,\"num_key_value_heads\":2,\"num_hidden_layers\":1,\"intermediate_size\":64,\"vocab_size\":20,\"tie_word_embeddings\":true";

    // Phi-3 keeps q, k and v as one matrix, and gate and up.
    const g = try fill.of(6, 64 * w);
    const u = try fill.of(7, 64 * w);
    const down: files.Tensor = .{ .name = "model.layers.0.mlp.down_proj.weight", .shape = .{ w, 64 }, .numbers = try fill.of(8, 64 * w) };
    const llama = common ++ heads ++ [_]files.Tensor{
        .{ .name = "model.layers.0.mlp.gate_proj.weight", .shape = .{ 64, w }, .numbers = g },
        .{ .name = "model.layers.0.mlp.up_proj.weight", .shape = .{ 64, w }, .numbers = u },
        down,
    };
    const phi = common ++ [_]files.Tensor{
        .{ .name = "model.layers.0.self_attn.qkv_proj.weight", .shape = .{ 64, w }, .numbers = try fill.both(&.{ q, k, v }) },
        .{ .name = "model.layers.0.mlp.gate_up_proj.weight", .shape = .{ 128, w }, .numbers = try fill.both(&.{ g, u }) },
        down,
    };
    // Four experts of 64: Mixtral has three matrices for each, Granite two for
    // all.
    var mixtral: [common.len + heads.len + 1 + 12]files.Tensor = undefined;
    @memcpy(mixtral[0 .. common.len + heads.len], &(common ++ heads));
    const route = try fill.of(9, 4 * w);
    mixtral[common.len + heads.len] = .{ .name = "model.layers.0.block_sparse_moe.gate.weight", .shape = .{ 4, w }, .numbers = route };
    var in: [8][]const f32 = undefined;
    var out: [4][]const f32 = undefined;
    for (0..4) |e| for ([_][]const u8{ "w1", "w3", "w2" }, 0..) |own, part| {
        const x = try fill.of(20 + e * 3 + part, 64 * w);
        if (part == 2) out[e] = x else in[2 * e + part] = x;
        const text = try S.memory.take(u8, 100);
        mixtral[common.len + heads.len + 1 + e * 3 + part] = .{ .name = try std.fmt.bufPrint(text, "model.layers.0.block_sparse_moe.experts.{d}.{s}.weight", .{ e, own }), .shape = if (part == 2) .{ w, 64 } else .{ 64, w }, .numbers = x };
    };
    const stacks = common ++ heads ++ [_]files.Tensor{
        .{ .name = "model.layers.0.block_sparse_moe.router.layer.weight", .shape = .{ 4, w }, .numbers = route },
        .{ .name = "model.layers.0.block_sparse_moe.input_linear.weight", .shape = .{ 4 * 128, w }, .stack = 4, .numbers = try fill.both(&in) },
        .{ .name = "model.layers.0.block_sparse_moe.output_linear.weight", .shape = .{ 4 * w, 64 }, .stack = 4, .numbers = try fill.both(&out) },
    };
    const made = ",\"num_local_experts\":4,\"num_experts_per_tok\":2,";
    const gains = "\"embedding_multiplier\":1,\"residual_multiplier\":1,\"attention_multiplier\":0.35355339059327373,\"logits_scaling\":1,";
    const pairs = [2][2]struct { []const u8, []const files.Tensor }{
        .{ .{ "{\"model_type\":\"llama\"," ++ sizes ++ "}", &llama }, .{ "{\"model_type\":\"phi3\"," ++ sizes ++ "}", &phi } },
        .{ .{ "{\"model_type\":\"mixtral\"" ++ made ++ sizes ++ "}", &mixtral }, .{ "{\"model_type\":\"granitemoe\"" ++ made ++ gains ++ sizes ++ "}", &stacks } },
    };
    const lora: Adapter = .{ .rank = 16, .alpha = 16 };
    for (pairs, 0..) |pair, which| for ([_]Want{ .{ .adapter = null }, .{ .adapter = lora }, .{ .adapter = lora, .small = .q4_0, .expert_numbers = 20_000, .lower = true } }, 0..) |want, how| {
        var losses: [2]f64 = undefined;
        var squares: [2]f64 = undefined;
        for (pair, &losses, &squares) |x, *loss, *square| {
            try S.write(dir, x[0], x[1]);
            S.one = .{};
            defer S.one.close();
            try S.one.open(&S.memory, &S.pool, dir, want);
            try S.one.here();
            // 12 matrices of 96 numbers for each rank: 18432 numbers with 16.
            if (which == 1 and how == 2) try t.expectEqual(16, S.one.model.expert_rank);
            try S.one.model.prepare(&S.memory, 4, .on, true, false);
            loss.* = try S.one.model.train(&line, &.{ .scale = 1 });
            square.* = 0;
            for (S.one.model.params) |*p| for (p.g) |d| {
                square.* += @as(f64, d) * d;
            };
        }
        try t.expectApproxEqAbs(losses[0], losses[1], 1e-5);
        // All weights learn the same, whoever names them.
        if (how == 0) try t.expectApproxEqRel(squares[0], squares[1], 1e-4);
    };
    S.one = .{};
    defer S.one.close();
    try S.one.open(&S.memory, &S.pool, dir, .{ .adapter = lora, .expert_numbers = 10_000, .lower = true });
    try t.expect(S.one.model.expert_rank == 8 and S.one.model.rank == 16 and S.one.model.expert_scale == S.one.model.scale);
}
