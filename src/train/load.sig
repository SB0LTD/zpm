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
const files = @import("files.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

pub const F = f32;
pub const Error = error{ ConfigBroken, ModelUnsupported, WeightsBroken, WeightMissing, WeightShape, TooManyWeights, NothingToTrain, OtherBase } || files.Error || @import("memory.sig").Error;

pub const Modules = std.EnumSet(model.Module);
pub const Adapter = struct {
    rank: usize,
    alpha: f64,
    kind: enum { lora, dora, pissa, loftq } = .lora,
    /// The strength is alpha over the root of the rank (rsLoRA).
    root: bool = false,
    modules: Modules = .full,
    /// The table of words and the last layer learn as a whole beside it.
    table: bool = false,
    out: bool = false,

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
        for ([_][]const u8{ "rank_pattern", "alpha_pattern", "megatron_config", "layer_replication", "trainable_token_indices" }) |name| {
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
        why.* = "the adapter does not name its base model";
        const base = c.get("base_model_name_or_path");
        e.base = base.text(try memory.take(u8, base.raw.len + 1)) catch return error.ConfigBroken;
        why.* = "the adapter's weights are not readable";
        try e.weights.add(try files.join(&b, folder, "adapter_model.safetensors"), try memory.take(safetensors.TensorInfo, most_tensors));
        for (std.enums.values(model.Module)) |m| for (e.weights.index[0..e.weights.count]) |*i| for (i.tensors) |*t| {
            var x: [40]u8 = undefined;
            if (std.mem.indexOf(u8, t.name, std.fmt.bufPrint(&x, ".{t}.lora_A.", .{m}) catch unreachable) != null) e.adapter.modules.insert(m);
        };
        e.adapter.table = e.weights.has("base_model.model.model.embed_tokens.weight");
        e.adapter.out = e.weights.has("base_model.model.lm_head.weight");
        why.* = "";
    }
    pub fn close(e: *Earlier) void {
        e.weights.close();
        e.config.close();
    }
};
pub const Want = struct {
    /// Null: every weight learns.
    adapter: ?Adapter,
    /// Frozen matrices are packed to 4 bits.
    four_bits: bool = false,
    /// Only its vectors are wanted: the last matrix is left out.
    vectors: bool = false,
    seed: u64 = 0,
    /// The adapter goes on from here; `adapter` is its own.
    earlier: ?*const Earlier = null,
};

/// The kinds of models that can be taught, as their own files name them.
pub const Kind = enum { llama, mistral, qwen2, qwen3 };

pub const Config = struct {
    shape: model.Shape,
    kind: Kind,
    /// Longest text the model was made for.
    context: usize,
    theta: f64,
    stretch: ?struct { factor: f64, low: f64, high: f64, from: f64 } = null,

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
        why.* = "this kind of model cannot be trained yet; Llama, Mistral, Qwen2 and Qwen3 can";
        const kind = std.meta.stringToEnum(Kind, s.arch) orelse return error.ModelUnsupported;
        if (s.key("expert_count")) |k| if ((k.unsigned() orelse 0) > 0) return error.ModelUnsupported;
        why.* = "its way of stretching the context is not supported";
        if (s.key("rope.scaling.type")) |k| if (!std.mem.eql(u8, k.str() orelse "", "none")) return error.ModelUnsupported;
        why.* = "the GGUF file lacks a size, or one makes no sense";
        const heads = try s.whole("attention.head_count", null);
        const width = try s.whole("embedding_length", null);
        const table = w.boxes("model.embed_tokens.weight") orelse return error.WeightMissing;
        const out: Config = .{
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
                .inner = try s.whole("feed_forward_length", null),
                .eps = s.real("attention.layer_norm_rms_epsilon", 1e-6),
                .qk_norm = kind == .qwen3,
                .tied = w.boxes("lm_head.weight") == null,
            },
        };
        try out.check();
        why.* = "";
        return out;
    }
    fn check(c: *const Config) Error!void {
        const s = &c.shape;
        if (s.head % 2 != 0 or s.head > 4096 or s.heads % s.groups != 0 or s.layers > 1024 or s.heads > 4096 or s.vocab > 1 << 24 or s.width > 1 << 17 or s.inner > 1 << 20) return error.ConfigBroken;
        if (!(c.theta > 1)) return error.ConfigBroken;
    }

    /// `why` says what is not supported, for people.
    pub fn read(text: []const u8, why: *[]const u8) Error!Config {
        const c = Json.parse(text);
        why.* = "config.json is not readable";
        if (!c.isObject()) return error.ConfigBroken;
        why.* = "this kind of model cannot be trained yet; Llama, Mistral, Qwen2 and Qwen3 can";
        const kind = std.meta.stringToEnum(Kind, c.get("model_type").word()) orelse return error.ModelUnsupported;
        why.* = "its activation is not SiLU";
        if (c.get("hidden_act").there() and !c.get("hidden_act").is("silu")) return error.ModelUnsupported;
        why.* = "it looks at a moving window only";
        // Mistral turns the window on by giving its size.
        if (if (kind == .mistral) c.get("sliding_window").there() else c.get("use_sliding_window").yes(false)) return error.ModelUnsupported;
        why.* = "its weights are already compressed; choose the original model";
        if (c.get("quantization_config").there()) return error.ModelUnsupported;
        why.* = "biases in its feed-forward part are not supported";
        if (c.get("mlp_bias").yes(false)) return error.ModelUnsupported;
        why.* = "config.json lacks a size, or one makes no sense";
        const heads = try size(c, "num_attention_heads", null);
        const width = try size(c, "hidden_size", null);
        var out: Config = .{
            .kind = kind,
            .context = try size(c, "max_position_embeddings", 2048),
            .theta = c.get("rope_theta").float() orelse 10000,
            .shape = .{
                .vocab = try size(c, "vocab_size", null),
                .width = width,
                .layers = try size(c, "num_hidden_layers", null),
                .heads = heads,
                .groups = try size(c, "num_key_value_heads", heads),
                .head = try size(c, "head_dim", width / heads),
                .inner = try size(c, "intermediate_size", null),
                .eps = c.get("rms_norm_eps").float() orelse 1e-6,
                .qk_norm = kind == .qwen3,
                .tied = c.get("tie_word_embeddings").yes(false),
            },
        };
        // Newer files keep the turns in one object, older ones in two places.
        const new = c.get("rope_parameters");
        if (new.get("rope_theta").float()) |t| out.theta = t;
        try out.check();
        const rope = if (new.there()) new else c.get("rope_scaling");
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
        } else if (type_name.there() and !type_name.is("default")) {
            why.* = "its way of stretching the context is not supported";
            return error.ModelUnsupported;
        }
        why.* = "";
        return out;
    }
    fn size(c: Json, name: []const u8, usual: ?usize) Error!usize {
        const v = c.get(name);
        if (!v.there()) return usual orelse error.ConfigBroken;
        const x = v.int() orelse return error.ConfigBroken;
        return if (x < 1 or x > 1 << 40) error.ConfigBroken else @intCast(x);
    }
    pub fn turn(c: *const Config, i: usize) f64 {
        const t = std.math.pow(f64, c.theta, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(c.shape.head)));
        const x = c.stretch orelse return t;
        const wave = 2 * std.math.pi / t;
        if (wave < x.from / x.high) return t;
        if (wave > x.from / x.low) return t / x.factor;
        const smooth = (x.from / wave - x.low) / (x.high - x.low);
        return (1 - smooth) * t / x.factor + smooth * t;
    }
};

const most_files = 200;
const most_tensors = 20_000;
/// The files of a model; they stay open as long as it learns.
pub const Weights = struct {
    maps: [most_files]files.Map = @splat(.{}),
    index: [most_files]safetensors.Index = undefined,
    count: usize = 0,
    /// The one file is a GGUF.
    header: ?gguf.Header = null,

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
        const own = ownName(name, &b) orelse return null;
        for (h.tensors) |*t| if (std.mem.eql(u8, t.name, own)) return t;
        return null;
    }
    fn ownName(name: []const u8, b: *[160]u8) ?[]const u8 {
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
            .{ "self_attn.q_norm", "attn_q_norm" }, .{ "post_attention_layernorm", "ffn_norm" }, .{ "self_attn.k_norm", "attn_k_norm" },
        };
        for (parts) |p| if (std.mem.eql(u8, name[dot + 1 .. last], p[0])) return std.fmt.bufPrint(b, "blk.{s}.{s}{s}", .{ name[start.len..dot], p[1], name[last..] }) catch null;
        return null;
    }
    /// Models that were stored without a last matrix leave out the first part
    /// of the names.
    fn find(w: *const Weights, name: []const u8) ?safetensors.TensorView {
        if (w.exact(name)) |v| return v;
        var b: [200]u8 = undefined;
        return w.exact(bareName(name, &b) orelse return null);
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
            if (want.adapter == null) return l.blame("all weights can only learn from the original model{s}", "", error.ModelUnsupported);
        } else {
            var config = try files.Map.open(try files.join(&b, folder, "config.json"));
            defer config.close();
            l.config = try Config.read(config.bytes, &l.why);
        }
        if (want.vectors) l.config.shape.tied = true;
        l.bare = l.weights.header == null and l.weights.exact("embed_tokens.weight") != null;
        const s = &l.config.shape;
        const full = want.adapter == null;
        l.params = try memory.take(model.Param(F), 8 + s.layers * 3 * (model.module_count + 4));
        l.model = .{ .shape = s.*, .pool = pool };
        if (want.adapter) |a| {
            if (a.rank == 0 or a.modules.count() == 0) return error.NothingToTrain;
            l.model.rank = a.rank;
            l.model.scale = @floatCast(a.scale());
        }
        const turns = try memory.take(f64, s.head / 2);
        for (turns, 0..) |*t, i| t.* = l.config.turn(i);
        if (l.weights.header) |*h| for (h.tensors) |*t| if (std.mem.eql(u8, t.name, "rope_freqs.weight")) {
            // By how much each pair turns slower.
            if (t.type != .f32 or t.dims[0] != turns.len) return l.blame("the weight {s} is not readable", t.name, error.WeightsBroken);
            const by: [*]align(1) const f32 = @ptrCast(l.weights.maps[0].bytes.ptr + @as(usize, @intCast(h.data + t.offset)));
            for (turns, by[0..turns.len]) |*x, y| x.* /= y;
        };
        l.model.turns = turns;
        l.model.table = try l.matrix("model.embed_tokens.weight", s.vocab, s.width, full or want.adapter.?.table or s.tied and want.adapter.?.out, null);
        // Some files keep a table of their own although the config says tied.
        if (!s.tied) l.model.out = try l.matrix("lm_head.weight", s.vocab, s.width, full or want.adapter.?.out, null);
        l.model.last = try l.norm("model.norm.weight", s.width);
        l.model.layers = try memory.take(model.Layer(F), s.layers);
        for (l.model.layers, 0..) |*x, i| try l.layer(x, i);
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
    /// The processor does the work: packs what is to have 4 bits, and makes
    /// room for the gradients.
    pub fn here(l: *Loaded) Error!void {
        for (l.model.params) |*p| p.g = try l.memory.take(F, p.w.len);
        for (l.model.layers) |*x| for (&x.linear) |*o| switch (o.weight) {
            .param => {},
            .packed_rows => |p| if (p.bytes.len == 0) {
                const to = try l.memory.take(u8, o.out * (o.in / 32 * 18));
                if (!pack(l.pool, o.source.?, o.out, o.in, to)) {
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
    /// Works out what the adapters begin with where that hangs on the model.
    /// `stop` is asked between the matrices; true ends it, and so the run.
    pub fn begin(l: *Loaded, context: *anyopaque, stop: *const fn (*anyopaque, done: usize, total: usize) bool) Error!bool {
        const a = l.want.adapter orelse return true;
        if (l.want.earlier != null or a.kind == .lora) return true;
        var out: usize = 0;
        var in: usize = 0;
        var total: usize = 0;
        for (l.model.layers) |*x| for (&x.linear) |*o| if (o.a != model.no_param) {
            out = @max(out, o.out);
            in = @max(in, o.in);
            total += 1;
        };
        const whole = a.kind != .dora;
        const room = try l.memory.take(F, if (whole) out * in else 0);
        if (a.rank > starts.most_rank) return l.blame("this start of an adapter takes ranks up to 512{s}", "", error.NothingToTrain);
        var finder = try starts.Finder.init(l.memory, l.pool, if (whole) out else 1, if (whole) in else 1, if (whole) a.rank else 1);
        var done: usize = 0;
        for (l.model.layers, 0..) |*x, i| for (&x.linear, 0..) |*o, m| {
            if (o.a == model.no_param) continue;
            if (stop(context, done, total)) return false;
            done += 1;
            const small = o.weight == .packed_rows and o.weight.packed_rows.bytes.len == 0;
            const from = switch (o.weight) {
                .plain => |r| r,
                .packed_rows => o.source.?,
                .param => continue,
            };
            var bad: std.atomic.Value(bool) = .init(false);
            l.pool.each(o.out, &Row{ .from = from, .cols = o.in, .small = small, .what = a.kind, .to = room, .lengths = if (a.kind == .dora) l.params[o.length].w else &.{}, .bad = &bad });
            if (bad.load(.acquire)) {
                l.why = not_numbers;
                return error.WeightsBroken;
            }
            if (!whole) continue;
            const wa = l.params[o.a].w;
            const wb = l.params[o.b].w;
            finder.find(room[0 .. o.out * o.in], o.out, o.in, a.rank, random.keyOf(l.want.seed, &.{ 0x57a7, i, m }), wa, wb);
            const by: F = @floatCast(1 / @sqrt(a.scale()));
            for (wa) |*v| v.* *= by;
            for (wb) |*v| v.* *= by;
            // The result is written as what was learned beyond this.
            const a0 = try l.memory.take(F, wa.len);
            const b0 = try l.memory.take(F, wb.len);
            @memcpy(a0, wa);
            for (b0, wb) |*v, w| v.* = -w;
            const low = &(try l.memory.take(matrixes.Low(F), 1))[0];
            low.* = .{ .a = a0, .b = b0, .rank = a.rank, .cols = o.in, .scale = l.model.scale };
            o.start = low;
            // A direction that is not there can still learn, as in LoRA.
            for (0..a.rank) |k| if (M.sumProduct(wa[k * o.in ..][0..o.in], wa[k * o.in ..][0..o.in]) == 0) {
                const top = 1 / @sqrt(@as(f64, @floatFromInt(o.in)));
                for (wa[k * o.in ..][0..o.in], 0..) |*v, at| v.* = @floatCast((random.unit(random.keyOf(l.want.seed, &.{ 0x10ad, i, m, k }), at) * 2 - 1) * top);
            };
            if (a.kind == .loftq) continue;
            if (o.weight == .packed_rows) {
                o.source.?.more = low;
                o.weight.packed_rows.bytes = &.{};
            } else o.weight.plain.more = low;
        };
        return true;
    }
    const Row = struct {
        from: matrixes.Rows(F),
        cols: usize,
        small: bool,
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
                const n = @min(256, s.cols - at);
                const got = s.from.part(row, at, x[0..n]);
                for (x[0..n], got) |*o, y| o.* = y;
                if (s.small and s.what != .pissa) {
                    var bytes: [256 / 32 * 18]u8 = undefined;
                    const part = bytes[0 .. n / 32 * 18];
                    quantize.encodeRow(.q4_0, x[0..n], part, null, null) catch return s.bad.store(true, .release);
                    model.unpackRow(.q4_0, part, small[0..n]);
                    for (x[0..n], small[0..n]) |*o, y| o.* = if (s.what == .loftq) o.* - y else y;
                }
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
                const n = @min(256, s.cols - at);
                for (s.to[row * s.cols + at ..][0..n], s.from.part(row, at, x[0..n])) |*o, v| o.* = files.brain(v);
            }
        }
    };

    fn layer(l: *Loaded, x: *model.Layer(F), i: usize) Error!void {
        x.* = .{};
        const s = &l.config.shape;
        const wide = s.heads * s.head;
        const narrow = s.groups * s.head;
        var b: [160]u8 = undefined;
        for (&x.linear, std.enums.values(model.Module)) |*o, m| {
            const size: [2]usize = switch (m) {
                .q_proj => .{ wide, s.width },
                .k_proj, .v_proj => .{ narrow, s.width },
                .o_proj => .{ s.width, wide },
                .gate_proj, .up_proj => .{ s.inner, s.width },
                .down_proj => .{ s.width, s.inner },
            };
            const part = switch (m) {
                .q_proj, .k_proj, .v_proj, .o_proj => "self_attn",
                else => "mlp",
            };
            o.* = .{ .out = size[0], .in = size[1] };
            o.weight = try l.matrix(name(&b, "model.layers.{d}.{s}.{t}.weight", .{ i, part, m }), size[0], size[1], l.want.adapter == null, if (l.want.four_bits) &o.source else null);
            const bias = name(&b, "model.layers.{d}.{s}.{t}.bias", .{ i, part, m });
            if (l.weights.has(bias)) {
                const v = try l.vector(bias, size[0]);
                o.bias = v.gain;
                o.bias_param = v.param;
            }
            const a_name = name(&b, "base_model.model.model.layers.{d}.{s}.{t}.lora_A.weight", .{ i, part, m });
            if (l.want.adapter) |a| if (if (l.want.earlier) |e| e.weights.has(a_name) else a.modules.contains(m)) {
                o.a = try l.param(a_name, a.rank, size[1]);
                const p = &l.params[o.a];
                const key = random.keyOf(l.want.seed, &.{ 0x10ad, i, @backingInt(m) });
                const top = 1 / @sqrt(@as(f64, @floatFromInt(size[1])));
                if (l.want.earlier == null) for (p.w, 0..) |*w, at| {
                    w.* = @floatCast((random.unit(key, at) * 2 - 1) * top);
                };
                o.b = try l.param(name(&b, "base_model.model.model.layers.{d}.{s}.{t}.lora_B.weight", .{ i, part, m }), size[0], a.rank);
                l.params[o.b].group = .second_factor;
                if (a.kind == .dora) {
                    o.length = try l.param(name(&b, "base_model.model.model.layers.{d}.{s}.{t}.lora_magnitude_vector", .{ i, part, m }), 1, size[0]);
                    l.params[o.length].decay = false;
                    o.now = try l.memory.take(F, size[0]);
                }
                if (l.want.earlier) |e| for ([_]u32{ o.a, o.b, o.length }) |at| if (at != model.no_param) {
                    const q = &l.params[at];
                    l.pool.each(q.rows, &Copy{ .from = try l.view(&e.weights, q.name, q.rows, q.cols, if (at == o.length) 1 else 2), .cols = q.cols, .to = q.w });
                };
            };
        }
        x.first = try l.norm(name(&b, "model.layers.{d}.input_layernorm.weight", .{i}), s.width);
        x.second = try l.norm(name(&b, "model.layers.{d}.post_attention_layernorm.weight", .{i}), s.width);
        if (!s.qk_norm) return;
        x.q = try l.norm(name(&b, "model.layers.{d}.self_attn.q_norm.weight", .{i}), s.head);
        x.k = try l.norm(name(&b, "model.layers.{d}.self_attn.k_norm.weight", .{i}), s.head);
    }
    fn name(b: *[160]u8, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(b, f, args) catch unreachable;
    }
    fn blame(l: *Loaded, comptime f: []const u8, which: []const u8, e: Error) Error {
        l.why = std.fmt.bufPrint(&l.why_room, f, .{which}) catch which;
        return e;
    }
    fn view(l: *Loaded, w: *const Weights, which: []const u8, rows: usize, cols: usize, dims: u8) Error!matrixes.Rows(F) {
        const own = w == &l.weights;
        if (w.boxes(which)) |t| {
            if (t.n_dims != dims or t.dims[0] != cols or dims == 2 and t.dims[1] != rows) return if (own) l.blame("the weight {s} has another size than the model says", which, error.WeightShape) else l.blame("{s} has another size", which, error.OtherBase);
            const h = &w.header.?;
            const s = &l.config.shape;
            const turned = l.config.kind == .llama and (std.mem.endsWith(u8, which, "q_proj.weight") or std.mem.endsWith(u8, which, "k_proj.weight"));
            // Mistral's files call themselves llama as well, and turn alike.
            if (t.type != .f32 and t.type != .f16 and t.type != .bf16 and !t.type.quantized()) return l.blame("the weight {s} is stored in a way that cannot be read", which, error.ModelUnsupported);
            return .{ .ptr = w.maps[0].bytes.ptr + @as(usize, @intCast(h.data + t.offset)), .stride = cols, .pairs = if (turned) s.head else 0, .type = t.type, .kind = switch (t.type) {
                .f32 => .real,
                .f16 => .f16,
                .bf16 => .bf16,
                else => .boxed,
            } };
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
        const own = if (l.bare) Weights.bareName(which, &b) orelse which else which;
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
        if (small) |source| if (cols % 32 == 0) {
            source.* = from;
            // Already as it is wanted.
            if (from.kind == .boxed and from.type == .q4_0 and from.pairs == 0) return .{ .packed_rows = .{ .type = .q4_0, .bytes = @alignCast(from.ptr[0 .. rows * (cols / 32 * 18)]) } };
            return .{ .packed_rows = .{ .type = .q4_0, .bytes = &.{} } };
        };
        return .{ .plain = from };
    }
    fn vector(l: *Loaded, which: []const u8, n: usize) Error!model.Norm(F) {
        const from = try l.view(&l.weights, which, 1, n, 1);
        if (l.want.adapter == null) {
            const at = try l.param(which, 1, n);
            l.params[at].decay = false;
            Copy.run(&.{ .from = from, .cols = n, .to = l.params[at].w }, 0);
            return .{ .param = at };
        }
        const to = try l.memory.take(F, n);
        Copy.run(&.{ .from = from, .cols = n, .to = to }, 0);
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

/// Rows to 4 bits; false when there is something that is not a number.
pub fn pack(pool: *Pool, from: @import("matrix.sig").Rows(F), rows: usize, cols: usize, to: []u8) bool {
    const Job = struct {
        from: @TypeOf(from),
        cols: usize,
        row: usize,
        to: []u8,
        bad: *std.atomic.Value(bool),
        pub fn run(p: *const @This(), row: usize) void {
            var at: usize = 0;
            while (at < p.cols) : (at += 256) {
                var x: [256]F = undefined;
                const n = @min(256, p.cols - at);
                const got = p.from.part(row, at, x[0..n]);
                if (p.from.kind == .real) for (x[0..n], got) |*o, y| {
                    o.* = y;
                };
                quantize.encodeRow(.q4_0, x[0..n], p.to[row * p.row + at / 32 * 18 ..][0 .. n / 32 * 18], null, null) catch p.bad.store(true, .release);
            }
        }
    };
    var bad: std.atomic.Value(bool) = .init(false);
    pool.each(rows, &Job{ .from = from, .cols = cols, .row = cols / 32 * 18, .to = to, .bad = &bad });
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
    var losses: [4]f64 = undefined;
    const all: Want = .{ .adapter = null };
    const never = struct {
        fn stop(_: *anyopaque, _: usize, _: usize) bool {
            return false;
        }
    }.stop;
    const lora: Adapter = .{ .rank = 4, .alpha = 8 };
    for (&losses, [_]Want{ all, .{ .adapter = lora }, .{ .adapter = lora, .four_bits = true }, all }, 0..) |*loss, want, i| {
        if (i == 0 or i == 3) {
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
    try t.expectEqual(losses[0], losses[3]);

    // The other kinds: DoRA begins as LoRA in 4 bits, the starts mend it.
    for ([_]@FieldType(Adapter, "kind"){ .dora, .loftq, .pissa }) |kind| {
        S.one = .{};
        defer S.one.close();
        var a = lora;
        a.kind = kind;
        a.rank = 8;
        try S.one.open(&S.memory, &S.pool, dir, .{ .adapter = a, .four_bits = true });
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
            for (S.one.model.layers[0].linear) |o| try t.expect(o.start != null);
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
