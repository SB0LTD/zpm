//! The metadata of a GGUF model file: sizes and settings from config.json,
//! the vocabulary, special tokens and chat template from the tokenizer files.
//!
//! Which keys are written, and how a setting becomes one, follows llama.cpp's
//! converters (conversion/base.py, gguf-py/gguf/vocab.py; MIT License,
//! Copyright (c) 2023-2026 The ggml authors; licence text in quantize.sig).
const std = @import("std");
const catalog = @import("catalog.sig");
const gguf = @import("gguf_header.sig");
const json = @import("json_view.sig");
const map = @import("model_map.sig");
const storage = @import("storage.sig");
const partial = @import("partial_file.sig");
const json_pull = @import("json_pull");

pub const Error = error{ ModelConfigBad, TokenizerMissing, TokenizerBad, TokenizerUnsupported } || map.Error;

/// Parameters as "35B" or "128x1.2B".
pub fn sizeLabel(m: *const map.Map, space: *storage.Storage) storage.Error![]const u8 {
    var shared: u64 = 0;
    var expert: u64 = 0;
    var many: u64 = 0;
    var with: u64 = 0;
    for (m.tensors) |*t| if (std.mem.indexOf(u8, t.name, "_exps.") != null) {
        expert += t.count() / t.dims[2];
        many += t.dims[2];
        with += 1;
    } else {
        shared += t.count();
    };
    const total: f64 = @floatFromInt(shared + expert);
    const scaled, const unit: []const u8 = if (total > 1e12) .{ total * 1e-12, "T" } else if (total > 1e9) .{ total * 1e-9, "B" } else if (total > 1e6) .{ total * 1e-6, "M" } else .{ total * 1e-3, "K" };
    // Two digits at least: 9.0B, 35B.
    const digits: u32 = if (scaled < 0.5) 0 else if (scaled < 9.5) 1 else 2;
    var prefix: []const u8 = "";
    if (with > 0) prefix = try space.print("{d}x", .{many / with});
    const start = prefix.ptr;
    const number = switch (2 - digits) {
        0 => try space.print("{d:.0}{s}", .{ scaled, unit }),
        1 => try space.print("{d:.1}{s}", .{ scaled, unit }),
        else => try space.print("{d:.2}{s}", .{ scaled, unit }),
    };
    return if (prefix.len == 0) number else start[0 .. prefix.len + number.len];
}

const Keys = struct {
    b: *gguf.Builder,
    c: *map.Config,
    name_buf: [128]u8 = undefined,

    fn full(k: *Keys, name: []const u8) []const u8 {
        return std.fmt.bufPrint(&k.name_buf, "{s}.{s}", .{ k.c.arch.name(), name }) catch unreachable;
    }
    fn put(k: *Keys, name: []const u8, v: u64) Error!void {
        k.b.number(k.full(name), u32, std.math.cast(u32, v) orelse return error.ModelConfigBad);
    }
    fn float(k: *Keys, name: []const u8, v: json.Value) Error!void {
        const d = v.float() orelse return error.ModelConfigBad;
        k.b.number(k.full(name), f32, @floatCast(d));
    }
    /// Copies a setting that must be there.
    fn need(k: *Keys, name: []const u8, key: []const u8) Error!void {
        try k.put(name, try k.c.size(key));
    }
    fn take(k: *Keys, name: []const u8, keys: []const []const u8) Error!void {
        for (keys) |key| if (k.c.get(key) != null) return k.need(name, key);
    }
};

/// Everything about the model except its file type and vocabulary.
pub fn writeModel(b: *gguf.Builder, c: *map.Config, m: *const map.Map, files: *catalog.Catalog, name: []const u8, sampling: ?json.Value, space: *storage.Storage) Error!void {
    var k = Keys{ .b = b, .c = c };
    b.string("general.architecture", c.arch.name());
    b.string("general.type", "model");
    if (sampling) |s| {
        if (s.get("top_k")) |v| if (v.int()) |n| if (std.math.cast(i32, n)) |x| b.number("general.sampling.top_k", i32, x);
        if (s.get("top_p")) |v| if (v.float()) |x| b.number("general.sampling.top_p", f32, @floatCast(x));
        if (s.get("min_p")) |v| if (v.float()) |x| b.number("general.sampling.min_p", f32, @floatCast(x));
        if (s.get("temperature")) |v| if (v.float()) |x| b.number("general.sampling.temp", f32, @floatCast(x));
        if (s.get("repetition_penalty")) |v| if (v.float()) |x| b.number("general.sampling.penalty_repeat", f32, @floatCast(x));
    }
    b.string("general.name", name);
    b.string("general.size_label", try sizeLabel(m, space));

    const layers = try c.layers();
    try k.put("block_count", m.blocks);
    try k.take("context_length", &.{"max_position_embeddings"});
    try k.need("embedding_length", "hidden_size");
    try k.take("feed_forward_length", &.{"intermediate_size"});
    try k.need("attention.head_count", "num_attention_heads");
    const kv: i32 = @intCast(try c.valueHeads());
    if (c.arch == .lfm3) {
        b.array(k.full("attention.head_count_kv"), .i32, layers);
        for (0..layers) |i| b.value(i32, if (std.mem.eql(u8, c.layerType(i) orelse "", "conv")) 0 else kv);
    } else try k.put("attention.head_count_kv", @intCast(kv));

    c.trouble = "rope_parameters";
    const rope = c.rope();
    const full = if (rope) |r| r.get("full_attention") orelse r else null;
    if (full) |r| if (r.get("rope_type") orelse r.get("type")) |t| {
        const linear = t.is("linear");
        if (r.get("factor")) |factor| if (linear or t.is("yarn")) {
            b.string(k.full("rope.scaling.type"), if (linear) "linear" else "yarn");
            try k.float("rope.scaling.factor", factor);
            if (!linear) {
                const original = r.get("original_max_position_embeddings") orelse c.get("original_max_position_embeddings") orelse return error.ModelConfigBad;
                try k.put("rope.scaling.original_context_length", std.math.cast(u64, original.int() orelse return error.ModelConfigBad) orelse return error.ModelConfigBad);
                for ([_][2][]const u8{ .{ "extrapolation_factor", "yarn_ext_factor" }, .{ "attention_factor", "yarn_attn_factor" }, .{ "beta_fast", "yarn_beta_fast" }, .{ "beta_slow", "yarn_beta_slow" } }) |x| if (r.get(x[0])) |v| {
                    var buf: [64]u8 = undefined;
                    try k.float(std.fmt.bufPrint(&buf, "rope.scaling.{s}", .{x[1]}) catch unreachable, v);
                };
            }
        };
        // "llama3" and "longrope" go into the file as tables of numbers.
        if (!linear and !t.is("yarn") and !t.is("default") and !(t.is("mrope") and c.arch.mixed()) and !(t.is("llama3") and c.arch == .llama) and !((t.is("longrope") or t.is("su")) and c.arch == .phi3)) return error.ModelUnsupported;
    };
    const section = if (rope) |r| r.get("mrope_section") else null;
    if (section != null or c.arch.mixed()) {
        var parts = [4]i32{ 11, 11, 10, 0 };
        if (section) |s| {
            parts = @splat(0);
            var it = s.items();
            for (&parts) |*p| p.* = std.math.cast(i32, (it.next() orelse break).int() orelse return error.ModelConfigBad) orelse return error.ModelConfigBad;
        }
        b.numbers(k.full("rope.dimension_sections"), i32, &parts);
    }
    const theta = (if (full) |r| r.get("rope_theta") else null) orelse c.get("rope_theta");
    if (theta) |v| try k.float("rope.freq_base", v);
    if (rope) |r| if (r.get("sliding_attention")) |s| if (s.get("rope_theta")) |v| try k.float("rope.freq_base_swa", v);
    if (c.arch == .gemma3 and c.get("rope_parameters") == null) try k.float("rope.freq_base_swa", c.get("rope_local_base_freq").?);
    c.trouble = "rms_norm_eps";
    if (c.any(&.{ "rms_norm_eps", "norm_eps" })) |v| try k.float("attention.layer_norm_rms_epsilon", v);
    try k.take("expert_count", &.{ "num_local_experts", "num_experts" });
    try k.take("expert_used_count", &.{"num_experts_per_tok"});
    if (c.get("head_dim") != null) {
        try k.need("attention.key_length", "head_dim");
        try k.need("attention.value_length", "head_dim");
    }
    switch (c.arch) {
        .lfm3 => {
            try k.need("rope.dimension_count", "head_dim");
            b.array(k.full("attention.sliding_window_pattern"), .boolean, layers);
            for (0..layers) |i| b.raw(&.{@intFromBool(std.mem.eql(u8, c.layerType(i) orelse "", "sliding_attention"))});
            try k.need("attention.sliding_window", "sliding_window");
            try k.need("shortconv.l_cache", "conv_L_cache");
        },
        .qwen35, .qwen4exp => {
            try k.take("expert_feed_forward_length", &.{"moe_intermediate_size"});
            try k.take("expert_shared_feed_forward_length", &.{"shared_expert_intermediate_size"});
            if (m.extra > 0) try k.put("nextn_predict_layers", m.extra);
            try k.need("ssm.conv_kernel", "linear_conv_kernel_dim");
            try k.need("ssm.state_size", "linear_key_head_dim");
            try k.need("ssm.group_count", "linear_num_key_heads");
            try k.need("ssm.time_step_rank", "linear_num_value_heads");
            try k.put("ssm.inner_size", try c.size("linear_value_head_dim") * try c.size("linear_num_value_heads"));
            if (c.get("layer_types") != null) {
                b.array(k.full("attention.recurrent_layers"), .boolean, m.blocks);
                for (0..m.blocks) |i| b.raw(&.{@intFromBool(i < layers and try c.isLinear(i))});
            }
            try k.put("full_attention_interval", try c.sizeOr("full_attention_interval", 4));
            const heads = try c.size("num_attention_heads");
            if (heads == 0) return error.ModelConfigBad;
            const head: f64 = @floatFromInt(try c.sizeOr("head_dim", try c.size("hidden_size") / heads));
            const share = (if (rope) |r| r.get("partial_rotary_factor") else null) orelse c.get("partial_rotary_factor");
            const turning = head * (if (share) |v| v.float() orelse return error.ModelConfigBad else 0.25);
            if (!(turning >= 0 and turning <= head)) return error.ModelConfigBad;
            try k.put("rope.dimension_count", @intFromFloat(turning));
        },
        .llama, .qwen2, .qwen3 => {},
        .qwen2moe, .qwen3moe => {
            try k.need("expert_feed_forward_length", "moe_intermediate_size");
            try k.take("expert_shared_feed_forward_length", &.{"shared_expert_intermediate_size"});
        },
        .granite, .granitemoe => for ([_][2][]const u8{ .{ "embedding_scale", "embedding_multiplier" }, .{ "residual_scale", "residual_multiplier" }, .{ "attention.scale", "attention_multiplier" }, .{ "logit_scale", "logits_scaling" } }) |x| {
            // (left out, each is 1, which is not what files without it mean)
            try k.float(x[0], c.get(x[1]) orelse .{ .raw = "1" });
        },
        .phi3 => {
            try k.put("rope.dimension_count", try c.turned());
            if (c.get("sliding_window")) |v| if ((v.int() orelse 0) > 0) try k.need("attention.sliding_window", "sliding_window");
            if (c.ropeIs("longrope") or c.ropeIs("su")) {
                const made_for = c.get("original_max_position_embeddings") orelse rope.?.get("original_max_position_embeddings") orelse return error.ModelConfigBad;
                const from = std.math.cast(u32, made_for.int() orelse return error.ModelConfigBad) orelse return error.ModelConfigBad;
                if (from < 2) return error.ModelConfigBad;
                try k.put("rope.scaling.original_context_length", from);
                const times = @as(f64, @floatFromInt(try c.size("max_position_embeddings"))) / @as(f64, @floatFromInt(from));
                const gain = if (rope.?.get("attention_factor")) |v| v.float() orelse return error.ModelConfigBad else if (times <= 1) @as(f64, 1) else @sqrt(1 + @log(times) / @log(@as(f64, @floatFromInt(from))));
                b.number(k.full("rope.scaling.attn_factor"), f32, @floatCast(gain));
            }
        },
        .gemma2, .gemma3 => {
            try k.need("attention.sliding_window", "sliding_window");
            if (c.arch == .gemma2) for ([_][3][]const u8{ .{ "attn_logit_softcapping", "attn_logit_softcapping", "50" }, .{ "final_logit_softcapping", "final_logit_softcapping", "30" } }) |x| {
                // "null" means none, nothing at all means as usual.
                const v: json.Value = c.text.get(x[1]) orelse .{ .raw = if (named(c.text, x[1])) "0" else x[2] };
                try k.float(x[0], v);
            };
        },
    }
    if (c.arch.paired()) {
        try k.need("vocab_size", "vocab_size");
        try k.put("rope.dimension_count", try c.head());
    }
    if (c.arch == .qwen4exp) try writeQwen4(&k, m, files, layers, space);
}

/// Whether a setting is written down, even as null.
fn named(v: json.Value, key: []const u8) bool {
    var it = v.members();
    while (it.next()) |m| if (std.mem.eql(u8, m.key, key)) return true;
    return false;
}

/// The tokens of a block of a model that writes whole blocks, as its name or
/// path tells: "-b32".
pub fn blockLength(name: []const u8) ?usize {
    var at = name.len;
    while (at > 1) {
        at -= 1;
        if (name[at] != 'b' and name[at] != 'B') continue;
        // (a folder called "b8" says nothing)
        if (std.ascii.isAlphanumeric(name[at - 1]) or name[at - 1] == '/' or name[at - 1] == '\\') continue;
        const from = at + 1;
        var end = from;
        while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
        if (end < name.len and std.ascii.isAlphanumeric(name[end])) continue;
        const length = std.fmt.parseInt(usize, name[from..end], 10) catch continue;
        if (length >= 2 and length <= 64 and std.math.isPowerOfTwo(length)) return length;
    }
    return null;
}

/// The same for SDAR, whose settings do not say it: once it is in the file,
/// the file may get another name.
pub fn blockSize(c: *const map.Config, folder: []const u8) ?u32 {
    const kind = c.get("model_type") orelse return null;
    if (!kind.is("sdar")) return null;
    if (c.any(&.{ "block_size", "block_length" })) |v| if (v.int()) |n| if (n > 1 and n <= 1 << 16) return @intCast(n);
    return @intCast(blockLength(folder) orelse return null);
}

test "model_keys: the length of a block" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 32), blockLength("SDAR-1.7B-Chat-b32"));
    try t.expectEqual(@as(?usize, 16), blockLength("C:\\models\\SDAR-4B-Chat-b16-Q4_K_M.gguf"));
    try t.expectEqual(@as(?usize, 32), blockLength("hub/models--JetLM--SDAR-1.7B-Chat-b32/snapshots/2c83b16d"));
    try t.expectEqual(@as(?usize, 8), blockLength("SDAR 1.7B Chat B8"));
    for ([_][]const u8{ "", "b", "SDAR-4B-Chat", "a-b3", "a-b128", "a-b32x", "ab32", "b16", "C:\\b8\\SDAR-4B-Chat", "/b8/x" }) |name| try t.expectEqual(@as(?usize, null), blockLength(name));
    var trouble: []const u8 = "";
    const plain = try map.Config.read("{\"architectures\": [\"SDARForCausalLM\"], \"model_type\": \"sdar\"}", &trouble);
    try t.expectEqual(@as(?u32, 32), blockSize(&plain, "x/SDAR-b32"));
    try t.expectEqual(@as(?u32, null), blockSize(&plain, "x/SDAR"));
    const says = try map.Config.read("{\"architectures\": [\"SDARForCausalLM\"], \"model_type\": \"sdar\", \"block_size\": 16}", &trouble);
    try t.expectEqual(@as(?u32, 16), blockSize(&says, "x/SDAR-b32"));
    const other = try map.Config.read("{\"architectures\": [\"Qwen3ForCausalLM\"], \"model_type\": \"qwen3\"}", &trouble);
    try t.expectEqual(@as(?u32, null), blockSize(&other, "x/Qwen3-b32"));
}

fn writeQwen4(k: *Keys, m: *const map.Map, files: *catalog.Catalog, layers: u32, space: *storage.Storage) Error!void {
    const c = k.c;
    const b = k.b;
    try k.need("hyper_connection.count", "hc_count");
    try k.need("hyper_connection.low_rank", "hc_lowrank");
    try k.need("attention.indexer.head_count", "indexer_n_heads");
    try k.need("attention.indexer.key_length", "indexer_head_dim");
    try k.need("attention.indexer.top_k", "indexer_budget");
    const ratio = std.math.cast(i32, try c.size("indexer_compress_ratio")) orelse return error.ModelConfigBad;
    b.array(k.full("attention.compress_ratios"), .i32, m.blocks);
    for (0..m.blocks) |i| b.value(i32, if (i < layers and try c.isLinear(i)) 0 else ratio);
    const ids = c.get("ple_layer_ids") orelse return;
    if (ids.count() == 0) return;
    c.trouble = "ple_layer_ids";
    b.array(k.full("ple.layers"), .i32, ids.count());
    var it = ids.items();
    while (it.next()) |v| b.value(i32, std.math.cast(i32, (v.int() orelse return error.ModelConfigBad) - 1) orelse return error.ModelConfigBad);
    try k.need("ple.ngram_size", "ngram_size");
    try k.need("ple.heads_per_ngram", "heads_per_ngram");
    try k.need("ple.conv_kernel", "ple_conv_kernel_size");
    c.trouble = "eos_token_id";
    var eos = c.get("eos_token_id") orelse return error.ModelConfigBad;
    if (eos.isArray()) {
        var list = eos.items();
        while (list.next()) |v| eos = v;
    }
    try k.put("ple.eos_token_id", std.math.cast(u64, eos.int() orelse return error.ModelConfigBad) orelse return error.ModelConfigBad);
    try k.take("ple.image_token_id", &.{"image_token_id"});
    if (m.ngram_width != 0) try k.put("embedding_length_per_layer_input", m.ngram_width);
    // Hash constants are whole numbers past what a float can hold.
    for ([_][2][]const u8{ .{ "ple.layer_multipliers", "ple_embedding.layer_multipliers" }, .{ "ple.head_offsets", "ple_embedding.ngram_heads_offsets" }, .{ "ple.head_vocab_sizes", "ple_embedding.ngram_heads_vocab_sizes" } }) |x| {
        c.trouble = x[1];
        const index = for (files.tensors, 0..) |*t, i| {
            if (std.mem.endsWith(u8, t.name, x[1])) break i;
        } else return error.ModelTensorMissing;
        const t = &files.tensors[index];
        if (t.type != .i64 or t.count() > 1 << 20) return error.ModelShapeWrong;
        const bytes = try space.take(u8, @intCast(t.bytes));
        try files.read(@intCast(index), 0, bytes);
        b.array(k.full(x[0]), .u64, t.count());
        b.raw(bytes);
    }
}

/// The splitting rules other programs know by name.
const rules = [_][2][]const u8{
    .{ "qwen2", "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+" },
    .{ "llama-bpe", "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+" },
    .{ "tekken", "[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]*[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]+|[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]+[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]*|\\p{N}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n/]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+" },
};

/// The name of the rule a tokenizer splits its text by, or null.
fn ruleOf(file: json.Value, space: *storage.Storage) Error!?[]const u8 {
    const pre = file.get("pre_tokenizer") orelse return null;
    var list = (pre.get("pretokenizers") orelse json.Value{ .raw = "" }).items();
    var one: ?json.Value = if (pre.has("pretokenizers")) list.next() else pre;
    var name: ?[]const u8 = null;
    var bytes = false;
    while (one) |p| : (one = list.next()) {
        const kind = p.get("type") orelse return null;
        if (bytes) return null;
        if (kind.is("ByteLevel")) {
            bytes = true;
            const splits = if (p.get("use_regex")) |v| v.boolean() orelse true else true;
            if (p.get("add_prefix_space")) |v| if (v.boolean() orelse false) return null;
            // Its own rule comes on top of the digits only.
            const digits = if (name) |n| std.mem.eql(u8, n, "smollm") else false;
            if (splits and name == null) name = "gpt-2" else if (splits != digits) return null;
        } else if (name != null) {
            return null;
        } else if (kind.is("Digits")) {
            if (!((p.get("individual_digits") orelse return null).boolean() orelse false)) return null;
            name = "smollm";
        } else if (kind.is("Split")) {
            const text = ((p.get("pattern") orelse return null).get("Regex") orelse return null).str(space) catch return null;
            name = for (rules) |r| {
                if (std.mem.eql(u8, text, r[1])) break r[0];
            } else return null;
        } else return null;
    }
    return if (bytes) name else null;
}

/// Whether a text gets a space before its first word.
fn leadingSpace(file: json.Value) bool {
    if (file.get("pre_tokenizer")) |p| if (p.get("type")) |t| if (t.is("Metaspace")) {
        if (p.get("prepend_scheme")) |s| return !s.is("never");
        return if (p.get("add_prefix_space")) |v| v.boolean() orelse true else true;
    };
    const n = file.get("normalizer") orelse return false;
    var list = (n.get("normalizers") orelse json.Value{ .raw = "" }).items();
    var one: ?json.Value = if (n.has("normalizers")) list.next() else n;
    while (one) |x| : (one = list.next()) if (x.get("type")) |t| if (t.is("Prepend")) return true;
    return false;
}

/// What a tokenizer with scores needs. The merges tell which joined word goes
/// first; that order is the score.
fn writeScores(b: *gguf.Builder, model: json.Value, tokens: []const []const u8, kinds: []i32, space: *storage.Storage) Error!void {
    const mark = space.mark();
    defer space.release(mark);
    const scores = try space.take(f32, tokens.len);
    @memset(scores, 0);
    const merges = model.get("merges") orelse return error.TokenizerBad;
    const Slot = struct { hash: u64 = 0, id: u32 = 0 };
    const slots = try space.take(Slot, std.math.ceilPowerOfTwo(usize, tokens.len * 2 + 2) catch return error.WorkspaceFull);
    @memset(slots, .{});
    for (tokens, 0..) |t, id| {
        const hash = std.hash.Wyhash.hash(0, t) | 1;
        var at: usize = @intCast(hash & (slots.len - 1));
        while (slots[at].hash != 0) at = (at + 1) & (slots.len - 1);
        slots[at] = .{ .hash = hash, .id = @intCast(id) };
    }
    const done = try space.take(bool, tokens.len);
    @memset(done, false);
    var rank: f32 = 0;
    var it = merges.items();
    while (it.next()) |m| {
        const inner = space.mark();
        defer space.release(inner);
        const pair = try mergeText(m, space);
        const gap = std.mem.indexOfScalar(u8, pair, ' ') orelse return error.TokenizerBad;
        const word = try space.print("{s}{s}", .{ pair[0..gap], pair[gap + 1 ..] });
        const hash = std.hash.Wyhash.hash(0, word) | 1;
        var at: usize = @intCast(hash & (slots.len - 1));
        const id = while (slots[at].hash != 0) : (at = (at + 1) & (slots.len - 1)) {
            if (slots[at].hash == hash and std.mem.eql(u8, tokens[slots[at].id], word)) break slots[at].id;
        } else return error.TokenizerBad;
        if (done[id]) continue;
        done[id] = true;
        scores[id] = -rank;
        rank += 1;
    }
    // Single letters are never joined from others: they come last.
    for (tokens, kinds, scores, done) |t, *kind, *score, joined| {
        if (kind.* == 5) score.* = -1000;
        if (kind.* != 1 or joined) continue;
        if (t.len == 6 and std.mem.startsWith(u8, t, "<0x") and t[5] == '>') {
            kind.* = 6;
            continue;
        }
        score.* = -rank;
        rank += 1;
    }
    b.numbers("tokenizer.ggml.scores", f32, scores);
}

/// `folder` holds tokenizer.json; a second folder, when given, is asked first.
pub fn writeTokenizer(b: *gguf.Builder, c: *map.Config, first: ?[]const u8, folder: []const u8, trouble: *[]const u8, space: *storage.Storage) Error!void {
    var home = folder;
    var path = try space.print("{s}/tokenizer.json", .{folder});
    if (first) |f| {
        const own = try space.print("{s}/tokenizer.json", .{f});
        if (partial.exists(own)) {
            home = f;
            path = own;
        }
    }
    if (!partial.exists(path)) {
        home = try space.print("{s}/tokenizer-compat", .{folder});
        path = try space.print("{s}/tokenizer.json", .{home});
    }
    trouble.* = path;
    const text = catalog.readText(path, space) catch |err| return if (err == error.MissingFile) error.TokenizerMissing else err;
    const file = json.Value.parse(text) orelse return error.TokenizerBad;
    const model = file.get("model") orelse return error.TokenizerBad;
    if (model.get("type")) |t| if (!t.is("BPE")) return error.TokenizerUnsupported;
    const ignore_merges = if (model.get("ignore_merges")) |v| v.boolean() orelse false else false;

    const n: usize = @intCast(try c.size("vocab_size"));
    const tokens = try space.take([]const u8, n);
    const kinds = try space.take(i32, n);
    @memset(tokens, "");
    @memset(kinds, 0);
    var vocab = (model.get("vocab") orelse return error.TokenizerBad).members();
    while (vocab.next()) |m| {
        const id = std.math.cast(usize, m.value.int() orelse return error.TokenizerBad) orelse return error.TokenizerBad;
        if (id >= n) return error.TokenizerBad;
        tokens[id] = try unescaped(m.key, space);
        kinds[id] = 1;
    }
    const added = file.get("added_tokens");
    if (added) |list| {
        var it = list.items();
        while (it.next()) |t| {
            const id = std.math.cast(usize, (t.get("id") orelse return error.TokenizerBad).int() orelse return error.TokenizerBad) orelse return error.TokenizerBad;
            // (Gemma 3 lists a token for pictures behind the model's own table)
            if (id >= n) if (c.arch == .gemma3) continue else return error.TokenizerBad;
            const word = (t.get("content") orelse return error.TokenizerBad).str(space) catch return error.TokenizerBad;
            const special = if (t.get("special")) |v| v.boolean() orelse false else false;
            kinds[id] = if (special or looksSpecial(word)) 3 else 4;
            tokens[id] = if (kinds[id] == 4) try spaced(word, space) else word;
        }
    }
    // Some name their newest tokens only here.
    if (catalog.readText(try space.print("{s}/tokenizer_config.json", .{home}), space)) |raw| {
        if (json.Value.parse(raw)) |x| if (x.get("added_tokens_decoder")) |list| {
            var it = list.members();
            while (it.next()) |m| {
                const id = std.fmt.parseInt(usize, m.key, 10) catch continue;
                if (id >= n or kinds[id] != 0) continue;
                const word = tokenText(m.value, space) orelse continue;
                const special = if (m.value.get("special")) |v| v.boolean() orelse false else false;
                kinds[id] = if (special or looksSpecial(word)) 3 else 4;
                tokens[id] = word;
            }
        };
    } else |err| if (err != error.MissingFile) return err;
    for (tokens, kinds, 0..) |*t, *kind, i| if (kind.* == 0) {
        t.* = try space.print("[PAD{d}]", .{i});
        kind.* = 5;
    };
    // Words with byte tokens beside them are the older kind, with scores.
    const scored = c.arch.plain() and if (model.get("byte_fallback")) |v| v.boolean() orelse false else false;
    b.string("tokenizer.ggml.model", if (scored) "llama" else "gpt2");
    b.string("tokenizer.ggml.pre", switch (c.arch) {
        .lfm3 => "lfm2",
        .qwen35 => "qwen35",
        .qwen4exp => if (ignore_merges) "qwen4" else "qwen35",
        .llama, .qwen2, .qwen3, .qwen2moe, .qwen3moe, .granite, .granitemoe, .phi3, .gemma2, .gemma3 => if (scored) "default" else try ruleOf(file, space) orelse {
            trouble.* = "pre_tokenizer";
            return error.TokenizerUnsupported;
        },
    });
    if (scored) {
        if (model.get("unk_token")) |u| if (u.word()) |word| for (tokens, kinds) |t, *kind| if (std.mem.eql(u8, t, word)) {
            kind.* = 2;
        };
        try writeScores(b, model, tokens, kinds, space);
        b.boolean("tokenizer.ggml.add_space_prefix", leadingSpace(file));
    }
    b.array("tokenizer.ggml.tokens", .string, n);
    for (tokens) |t| b.text(t);
    b.numbers("tokenizer.ggml.token_type", i32, kinds);
    if (model.get("merges")) |merges| if (!scored and merges.count() > 0) {
        b.array("tokenizer.ggml.merges", .string, merges.count());
        var it = merges.items();
        while (it.next()) |m| {
            const mark = space.mark();
            defer space.release(mark);
            b.text(try mergeText(m, space));
        }
    };
    try writeSpecial(b, c, file, added, home, folder, space);
}

fn unescaped(raw: []const u8, space: *storage.Storage) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    return json_pull.unescape(raw, try space.take(u8, raw.len)) orelse error.TokenizerBad;
}

/// "a b", with spaces inside the halves written as U+0120.
fn mergeText(m: json.Value, space: *storage.Storage) Error![]const u8 {
    if (m.isString()) return m.str(space) catch error.TokenizerBad;
    var halves: [2][]const u8 = undefined;
    var it = m.items();
    for (&halves) |*h| h.* = (it.next() orelse return error.TokenizerBad).str(space) catch return error.TokenizerBad;
    if (it.next() != null) return error.TokenizerBad;
    const out = try space.take(u8, 2 * (halves[0].len + halves[1].len) + 1);
    var len: usize = 0;
    for (halves, 0..) |h, i| {
        if (i == 1) {
            out[len] = ' ';
            len += 1;
        }
        for (h) |ch| if (ch == ' ') {
            out[len..][0..2].* = "\u{120}".*;
            len += 2;
        } else {
            out[len] = ch;
            len += 1;
        };
    }
    return out[0..len];
}

fn looksSpecial(t: []const u8) bool {
    for ([_][]const u8{ "<pad>", "<mask>", "<2mass>", "[@BOS@]" }) |x| if (std.mem.eql(u8, t, x)) return true;
    return (std.mem.startsWith(u8, t, "<|") and std.mem.endsWith(u8, t, "|>")) or
        (std.mem.startsWith(u8, t, "<\u{ff5c}") and std.mem.endsWith(u8, t, "\u{ff5c}>")) or
        (std.mem.startsWith(u8, t, "<unused") and std.mem.endsWith(u8, t, ">"));
}
fn spaced(t: []const u8, space: *storage.Storage) Error![]const u8 {
    if (std.mem.indexOf(u8, t, "\u{2581}") == null) return t;
    const out = try space.take(u8, t.len);
    var len: usize = 0;
    var i: usize = 0;
    while (i < t.len) {
        if (std.mem.startsWith(u8, t[i..], "\u{2581}")) {
            out[len] = ' ';
            i += 3;
        } else {
            out[len] = t[i];
            i += 1;
        }
        len += 1;
    }
    return out[0..len];
}

const Special = struct { []const u8, []const u8 };
const specials = [_]Special{ .{ "bos", "bos" }, .{ "eos", "eos" }, .{ "unk", "unknown" }, .{ "sep", "seperator" }, .{ "pad", "padding" }, .{ "mask", "mask" } };

/// A token given as text, or as an object with its text.
fn tokenText(v: ?json.Value, space: *storage.Storage) ?[]const u8 {
    const value = v orelse return null;
    if (value.isString()) return value.str(space) catch null;
    return (value.get("content") orelse return null).str(space) catch null;
}

fn writeSpecial(b: *gguf.Builder, c: *map.Config, file: json.Value, added: ?json.Value, home: []const u8, folder: []const u8, space: *storage.Storage) Error!void {
    const config: ?json.Value = blk: {
        const text = catalog.readText(try space.print("{s}/tokenizer_config.json", .{home}), space) catch |err| switch (err) {
            error.MissingFile => break :blk null,
            else => return err,
        };
        break :blk json.Value.parse(text) orelse return error.TokenizerBad;
    };
    var words: [specials.len]?[]const u8 = @splat(null);
    if (config) |x| for (&words, specials) |*w, s| {
        w.* = tokenText(x.get(try space.print("{s}_token", .{s[0]})), space);
    };
    // Whether the text starts or ends with a token by itself.
    var add: [2]?bool = @splat(null);
    if (file.get("post_processor")) |post| {
        var it = (post.get("processors") orelse json.Value{ .raw = "" }).items();
        var one: ?json.Value = if (post.has("processors")) it.next() else post;
        while (one) |p| : (one = if (post.has("processors")) it.next() else null) {
            const kind = p.get("type") orelse continue;
            if (kind.is("ByteLevel")) {
                for (&add) |*a| if (a.* == null) {
                    a.* = false;
                };
            } else if (kind.is("TemplateProcessing")) {
                const single = p.get("single") orelse continue;
                const n = single.count();
                if (n < 2) continue;
                var parts = single.items();
                var i: usize = 0;
                while (parts.next()) |part| : (i += 1) {
                    if (i != 0 and i != n - 1) continue;
                    const token = tokenText((part.get("SpecialToken") orelse continue).get("id"), space) orelse continue;
                    const which: usize = if (i == 0) 0 else 1;
                    if (words[which] == null) words[which] = token;
                    add[which] = std.mem.eql(u8, words[which].?, token);
                }
            }
        }
    }
    for (specials, words) |s, word| {
        var id: ?i64 = null;
        if (word) |w| if (added) |list| {
            var it = list.items();
            while (it.next()) |t| {
                const mark = space.mark();
                defer space.release(mark);
                const content = tokenText(t.get("content"), space) orelse continue;
                if (std.mem.eql(u8, content, w)) {
                    id = (t.get("id") orelse continue).int();
                    break;
                }
            }
        };
        if (id == null) if (c.root.get(try space.print("{s}_token_id", .{s[0]})) orelse c.text.get(try space.print("{s}_token_id", .{s[0]}))) |v| {
            id = v.int();
        };
        if (id) |i| b.number(try space.print("tokenizer.ggml.{s}_token_id", .{s[1]}), u32, std.math.cast(u32, i) orelse continue);
    }
    for ([_][]const u8{ "bos", "eos" }, &add) |name, *a| {
        if (a.* == null) if (config) |x| if (x.get(try space.print("add_{s}_token", .{name}))) |v| {
            a.* = v.boolean();
        };
        // Said aloud, because programs disagree about what silence means.
        if (a.* == null and c.arch.plain()) a.* = false;
        if (a.*) |v| b.boolean(try space.print("tokenizer.ggml.add_{s}_token", .{name}), v);
    }
    const template: ?[]const u8 = catalog.readText(try space.print("{s}/chat_template.jinja", .{home}), space) catch
        catalog.readText(try space.print("{s}/chat_template.jinja", .{folder}), space) catch blk: {
        if (catalog.readText(try space.print("{s}/chat_template.json", .{home}), space)) |text| {
            if (json.Value.parse(text)) |v| if (v.get("chat_template")) |t| break :blk t.str(space) catch null;
        } else |_| {}
        const t = (config orelse break :blk null).get("chat_template") orelse break :blk null;
        if (t.isString()) break :blk t.str(space) catch null;
        // A list of named templates: take the default one.
        var it = t.items();
        while (it.next()) |x| if (x.get("name")) |n| if (n.is("default")) {
            break :blk tokenText(x.get("template"), space);
        };
        break :blk null;
    };
    if (template) |t| b.string("tokenizer.chat_template", t);
    try writeDecision(b, c, home, space);
    if (file.get("normalizer")) |x| if (x.get("type")) |t| if (t.is("NFC")) b.boolean("tokenizer.ggml.normalizer.nfc", true);
    if (config) |x| if (x.get("clean_up_tokenization_spaces")) |v| if (v.boolean()) |on| b.boolean("tokenizer.ggml.clean_spaces", on);
}

pub const decision_note = "sbai-decision.json";
pub const decision_folder = "additional_chat_templates";
pub const decision_template = decision_folder ++ "/systemone.jinja";

/// A model that chooses among options: how it is asked, and how its answer is
/// read. The keys are llama.cpp's; sbai's TRAINING.md describes them.
fn writeDecision(b: *gguf.Builder, c: *map.Config, home: []const u8, space: *storage.Storage) Error!void {
    const note = catalog.readText(try space.print("{s}/{s}", .{ home, decision_note }), space) catch |err| return if (err == error.MissingFile) {} else err;
    c.trouble = decision_note;
    const v = json.Value.parse(note) orelse return error.ModelConfigBad;
    const template = try catalog.readText(try space.print("{s}/{s}", .{ home, decision_template }), space);
    const arch = c.arch.name();
    b.string(try space.print("{s}.decision.type", .{arch}), (v.get("type") orelse return error.ModelConfigBad).word() orelse return error.ModelConfigBad);
    for ([_][]const u8{ "choice", "score", "noul" }) |name| {
        const t = ((v.get("temperature") orelse break).get(name) orelse continue).float() orelse return error.ModelConfigBad;
        if (!(t > 0)) return error.ModelConfigBad;
        b.number(try space.print("{s}.decision.temperature.{s}", .{ arch, name }), f32, @floatCast(t));
    }
    b.array("tokenizer.chat_templates", .string, 1);
    b.text("systemone");
    b.string("tokenizer.chat_template.systemone", template);
    b.string("sbai.decision", note);
    c.trouble = "";
}

test "model_keys: merges and special looks" {
    var bytes: [256]u8 = undefined;
    var s = storage.Storage.init(&bytes);
    try std.testing.expectEqualStrings("a b", try mergeText(json.Value.parse("\"a b\"").?, &s));
    try std.testing.expectEqualStrings("\u{120}x y", try mergeText(json.Value.parse("[\" x\", \"y\"]").?, &s));
    try std.testing.expect(looksSpecial("<|im_end|>") and !looksSpecial("<think>"));
    try std.testing.expectEqualStrings(" a", try spaced("\u{2581}a", &s));
}
