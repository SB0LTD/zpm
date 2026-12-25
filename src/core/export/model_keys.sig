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
    const kv = std.math.cast(i32, try c.size("num_key_value_heads")) orelse return error.ModelConfigBad;
    if (c.arch == .lfm3) {
        b.array(k.full("attention.head_count_kv"), .i32, layers);
        for (0..layers) |i| b.value(i32, if (std.mem.eql(u8, c.layerType(i) orelse "", "conv")) 0 else kv);
    } else try k.put("attention.head_count_kv", @intCast(kv));

    c.trouble = "rope_parameters";
    const rope = c.any(&.{ "rope_parameters", "rope_scaling" });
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
        if (!linear and !t.is("yarn") and !t.is("default") and !t.is("mrope")) return error.ModelUnsupported;
    };
    const section = if (rope) |r| r.get("mrope_section") else null;
    if (section != null or c.arch != .lfm3) {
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
    }
    if (c.arch == .qwen4exp) try writeQwen4(&k, m, files, layers, space);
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
            if (id >= n) return error.TokenizerBad;
            const word = (t.get("content") orelse return error.TokenizerBad).str(space) catch return error.TokenizerBad;
            const special = if (t.get("special")) |v| v.boolean() orelse false else false;
            kinds[id] = if (special or looksSpecial(word)) 3 else 4;
            tokens[id] = if (kinds[id] == 4) try spaced(word, space) else word;
        }
    }
    for (tokens, kinds, 0..) |*t, *kind, i| if (kind.* == 0) {
        t.* = try space.print("[PAD{d}]", .{i});
        kind.* = 5;
    };
    b.string("tokenizer.ggml.model", "gpt2");
    b.string("tokenizer.ggml.pre", switch (c.arch) {
        .lfm3 => "lfm2",
        .qwen35 => "qwen35",
        .qwen4exp => if (ignore_merges) "qwen4" else "qwen35",
    });
    b.array("tokenizer.ggml.tokens", .string, n);
    for (tokens) |t| b.text(t);
    b.numbers("tokenizer.ggml.token_type", i32, kinds);
    if (model.get("merges")) |merges| if (merges.count() > 0) {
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
    if (file.get("normalizer")) |x| if (x.get("type")) |t| if (t.is("NFC")) b.boolean("tokenizer.ggml.normalizer.nfc", true);
    if (config) |x| if (x.get("clean_up_tokenization_spaces")) |v| if (v.boolean()) |on| b.boolean("tokenizer.ggml.clean_spaces", on);
}

test "model_keys: merges and special looks" {
    var bytes: [256]u8 = undefined;
    var s = storage.Storage.init(&bytes);
    try std.testing.expectEqualStrings("a b", try mergeText(json.Value.parse("\"a b\"").?, &s));
    try std.testing.expectEqualStrings("\u{120}x y", try mergeText(json.Value.parse("[\" x\", \"y\"]").?, &s));
    try std.testing.expect(looksSpecial("<|im_end|>") and !looksSpecial("<think>"));
    try std.testing.expectEqualStrings(" a", try spaced("\u{2581}a", &s));
}
