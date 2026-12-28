//! The folder of a head that guesses ahead: config.json and
//! model.safetensors, named as the makers and vLLM name them (Apache-2.0:
//! models/llama_eagle3.py, models/qwen3_dspark.py; the files of
//! deepseek-ai/dspark_qwen3_4b_block7). The large model's table of words and
//! last matrix are not in it: the head uses those of the model beside it.
const std = @import("std");
const exported = @import("model_export");
const ahead = @import("ahead.sig");
const files = @import("files.sig");
const load = @import("load.sig");
const matrix = @import("matrix.sig");
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;

const Head = ahead.Head(f32);
pub const Error = error{HeadUnsupported} || load.Error;

/// The large model that a head belongs to.
pub const Big = struct { width: usize, vocab: usize, layers: usize };
pub const Plan = struct {
    shape: ahead.Shape,
    /// Which inputs of layers it reads, `Big.layers` for the last output; as
    /// model.sig's `Taps`.
    from: [ahead.most_taps]u16 = undefined,
    /// Turns per place are theta^(-2i / head), unless the file has another
    /// way: then they are those of the large model.
    theta: f64 = 10000,
    as_big: bool = false,

    pub fn taps(p: *const Plan) []const u16 {
        return p.from[0..p.shape.taps];
    }
    /// `big`: the turns of the large model.
    pub fn turns(p: *const Plan, memory: *Memory, big: []const f64) error{NotEnoughMemory}![]const f64 {
        if (p.as_big and big.len > 0) return big;
        const out = try memory.take(f64, p.shape.head / 2);
        for (out, 0..) |*t, i| t.* = std.math.pow(f64, p.theta, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(p.shape.head)));
        return out;
    }
};

/// Which layers a head reads that is made here. `eagle3`: early, in the
/// middle and late, as SafeAILab/EAGLE; `dspark`: five from the second to the
/// third from the end, as DeepSpec chose for Qwen3 (1, 9, 17, 25, 33 of 36).
pub fn chosen(kind: ahead.Kind, layers: usize, out: *[ahead.most_taps]u16) usize {
    switch (kind) {
        .mtp => return 1,
        .eagle3 => {
            out[0..3].* = .{ @intCast(@min(2, layers)), @intCast(layers / 2), @intCast(@max(layers -| 3, 1)) };
            return 3;
        },
        .dspark => {
            // Named there by the layer that made it: one less.
            for (out[0..5], 0..) |*o, i| o.* = @intCast(@min(layers, 2 + i * (layers -| 4) / 4));
            return 5;
        },
    }
}

/// In a GGUF made of a head (../core/export/export_job.sig): its config.json,
/// and which words of the large model it can guess.
pub const config_key = "sbai.head.config";
pub const words_key = "sbai.head.words";
/// The configuration at `path`, a folder or a GGUF; null: there is none.
pub fn configAt(memory: *Memory, path: []const u8) ?[]const u8 {
    var b: [4096]u8 = undefined;
    const boxed = load.Weights.isGguf(path);
    var map = files.Map.open(if (boxed) path else files.join(&b, path, "config.json") catch return null) catch return null;
    defer map.close();
    var text: []const u8 = map.bytes;
    if (boxed) {
        var space: exported.Storage = .init(memory.take(u8, 16 << 20) catch return null);
        const h = exported.gguf.read(map.bytes, map.bytes.len, &space) catch return null;
        text = (h.find(config_key) orelse return null).str() orelse return null;
    }
    const out = memory.take(u8, text.len) catch return null;
    @memcpy(out, text);
    return out;
}

/// What kind of head a configuration is of; null: it is a whole model.
pub fn kindOf(text: []const u8) ?ahead.Kind {
    var names = Json.parse(text).get("architectures").items();
    const name = (names.next() orelse return null).word();
    if (std.mem.indexOf(u8, name, "Eagle3") != null) return .eagle3;
    if (std.mem.indexOf(u8, name, "DSpark") != null) return .dspark;
    return null;
}
fn count(v: Json, key: []const u8, usual: usize) usize {
    return std.math.cast(usize, v.get(key).int() orelse return usual) orelse 0;
}
/// Reads the configuration of a head for this model; `why` says what is wrong
/// with it.
pub fn plan(text: []const u8, big: Big, why: *[]const u8) Error!Plan {
    const c = Json.parse(text);
    const kind = kindOf(text) orelse {
        why.* = "it is no head of the kinds EAGLE-3 or DSpark";
        return error.HeadUnsupported;
    };
    const heads = count(c, "num_attention_heads", 0);
    const width = count(c, "hidden_size", 0);
    if (heads == 0 or width != big.width or count(c, "vocab_size", 0) != big.vocab) {
        why.* = "it was made for another model";
        return error.HeadUnsupported;
    }
    var p: Plan = .{ .shape = .{
        .kind = kind,
        .width = width,
        .layers = count(c, "num_hidden_layers", 1),
        .heads = heads,
        .groups = count(c, "num_key_value_heads", heads),
        .head = count(c, "head_dim", width / heads),
        .inner = count(c, "intermediate_size", 0),
        .eps = c.get("rms_norm_eps").float() orelse 1e-6,
        .qk_norm = kind == .dspark,
        .words = count(c, "draft_vocab_size", big.vocab),
        .vocab = big.vocab,
        .rank = if (kind == .dspark) count(c, "markov_rank", 0) else 0,
        .block = count(c, "block_size", 7),
        .mask = @intCast(@min(count(c, "mask_token_id", 0), big.vocab)),
    } };
    const s = &p.shape;
    if (s.groups == 0 or s.heads % s.groups != 0 or s.head == 0 or s.head % 2 != 0 or s.inner == 0 or s.words == 0 or s.words > big.vocab or s.layers == 0 or s.layers > ahead.most_layers) return error.ConfigBroken;
    const odd = c.get("attention_bias").yes(false) or c.get("norm_before_residual").yes(false) or c.get("norm_before_fc").yes(false) or c.get("fc_norm").yes(false) or c.get("eagle_config").get("norm_before_fc").yes(false);
    if (odd or (kind == .eagle3 and s.layers != 1)) {
        why.* = "it has parts that EAGLE-3 and DSpark have not in their first form";
        return error.HeadUnsupported;
    }
    if (kind == .dspark and (s.rank == 0 or s.block == 0 or s.block > ahead.most_ahead or s.mask == big.vocab or !c.get("enable_confidence_head").yes(true) or !c.get("confidence_head_with_markov").yes(true) or s.words != big.vocab)) {
        why.* = "it lacks the parts with which DSpark guesses";
        return error.HeadUnsupported;
    }
    const by_input = c.get("eagle_config").get("eagle_aux_hidden_state_layer_ids");
    const list = if (kind == .eagle3 and by_input.isArray()) by_input else c.get("target_layer_ids");
    if (list.isArray()) {
        var it = list.items();
        s.taps = 0;
        while (it.next()) |x| {
            const layer = std.math.cast(usize, x.int() orelse return error.ConfigBroken) orelse return error.ConfigBroken;
            const at = if (list.raw.ptr == by_input.raw.ptr) layer else layer + 1;
            if (s.taps == ahead.most_taps or at > big.layers) return error.ConfigBroken;
            p.from[s.taps] = @intCast(at);
            s.taps += 1;
        }
        if (s.taps == 0) return error.ConfigBroken;
    } else s.taps = chosen(kind, big.layers, &p.from);
    const new = c.get("rope_parameters");
    p.theta = new.get("rope_theta").float() orelse c.get("rope_theta").float() orelse 10000;
    if (!(p.theta > 1)) return error.ConfigBroken;
    const way = if (new.get("rope_type").isString()) new.get("rope_type") else c.get("rope_scaling").get("rope_type");
    p.as_big = way.isString() and !way.is("default");
    return p;
}

/// The matrices of `folder` into `head`, whose `make` has run, and the words
/// that it knows.
pub fn fill(head: *Head, memory: *Memory, folder: []const u8, why: *[]const u8) Error!void {
    const w = &(try memory.take(load.Weights, 1))[0];
    w.* = .{};
    defer w.close();
    try w.open(memory, folder);
    return fillFrom(head, memory, w, why);
}
pub fn fillFrom(head: *Head, memory: *Memory, w: *const load.Weights, why: *[]const u8) Error!void {
    for (head.params) |*p| {
        var b: [120]u8 = undefined;
        const own = "layers.0.";
        const from: matrix.Rows(f32) = if (w.header) |*h| blk: {
            const t = w.named(p.name) orelse {
                why.* = p.name;
                return error.WeightMissing;
            };
            if (t.dims[0] * t.rows() != p.w.len or (t.n_dims == 2 and t.dims[0] != p.cols)) {
                why.* = p.name;
                return error.WeightShape;
            }
            break :blk .{ .ptr = w.maps[0].bytes.ptr + @as(usize, @intCast(h.data + t.offset)), .stride = p.w.len, .kind = switch (t.type) {
                .bf16 => .bf16,
                .f16 => .f16,
                .f32 => .real,
                else => {
                    why.* = p.name;
                    return error.ModelUnsupported;
                },
            } };
        } else blk: {
            const view = w.find(p.name) orelse other: {
                if (!std.mem.startsWith(u8, p.name, own)) break :other null;
                break :other w.find(std.fmt.bufPrint(&b, "midlayer.{s}", .{p.name[own.len..]}) catch unreachable);
            } orelse {
                why.* = p.name;
                return error.WeightMissing;
            };
            if (view.info.size != p.w.len or (view.info.n_dims == 2 and view.info.shape[1] != p.cols)) {
                why.* = p.name;
                return error.WeightShape;
            }
            break :blk .{ .ptr = view.data.ptr, .stride = p.w.len, .kind = switch (view.info.dtype) {
                .bf16 => .bf16,
                .f16 => .f16,
                .f32 => .real,
                else => {
                    why.* = p.name;
                    return error.ModelUnsupported;
                },
            } };
        };
        const got = from.part(0, 0, p.w);
        if (got.ptr != @as([*]align(1) const f32, @ptrCast(p.w.ptr))) for (p.w, got) |*o, x| {
            o.* = x;
        };
    }
    const s = &head.shape;
    if (s.words == s.vocab) return;
    if (w.header) |*h| {
        const ids = try memory.take(u32, s.words);
        const k = h.find(words_key) orelse return error.WeightsBroken;
        var it = k.items() orelse return error.WeightsBroken;
        if (it.count != s.words) return error.WeightsBroken;
        for (ids) |*o| {
            const id = it.nextUnsigned() orelse return error.WeightsBroken;
            if (id >= s.vocab) return error.WeightsBroken;
            o.* = @intCast(id);
        }
        head.ids = ids;
        return;
    }
    const far = w.find("d2t") orelse {
        why.* = "d2t";
        return error.WeightMissing;
    };
    if (far.info.dtype != .i64 or far.info.size != s.words) {
        why.* = "d2t";
        return error.WeightShape;
    }
    const ids = try memory.take(u32, s.words);
    for (ids, 0..) |*o, i| {
        const id = @as(i64, @intCast(i)) +% std.mem.readInt(i64, far.data[i * 8 ..][0..8], .little);
        if (id < 0 or id >= s.vocab) return error.WeightsBroken;
        o.* = @intCast(id);
    }
    head.ids = ids;
}

/// The configuration of a head; `big` is that of the large model, from which
/// the turns and the ends come as they are written there.
pub fn writeConfig(w: *std.Io.Writer, p: *const Plan, layers: usize, big: []const u8) std.Io.Writer.Error!void {
    const s = &p.shape;
    try w.print("{{\"architectures\":[\"{s}\"],\"model_type\":\"{s}\",\"num_hidden_layers\":{d},\"num_target_layers\":{d},\"hidden_size\":{d},\"intermediate_size\":{d},\"num_attention_heads\":{d},\"num_key_value_heads\":{d},\"head_dim\":{d},\"hidden_act\":\"silu\",\"attention_bias\":false,\"attention_dropout\":0.0,\"tie_word_embeddings\":false,\"vocab_size\":{d}", .{
        if (s.kind == .eagle3) "LlamaForCausalLMEagle3" else "Qwen3DSparkModel",
        if (s.kind == .eagle3) "llama" else "qwen3",
        s.layers,
        layers,
        s.width,
        s.inner,
        s.heads,
        s.groups,
        s.head,
        s.vocab,
    });
    if (s.kind == .eagle3) {
        try w.print(",\"draft_vocab_size\":{d},\"eagle_config\":{{\"use_aux_hidden_state\":true,\"eagle_aux_hidden_state_layer_ids\":[", .{s.words});
        for (p.taps(), 0..) |x, i| try w.print("{s}{d}", .{ if (i > 0) "," else "", x });
        try w.writeAll("]}");
    } else {
        try w.print(",\"block_size\":{d},\"markov_head_type\":\"vanilla\",\"markov_rank\":{d},\"mask_token_id\":{d},\"enable_confidence_head\":true,\"confidence_head_with_markov\":true,\"use_sliding_window\":false,\"layer_types\":[", .{ s.block, s.rank, s.mask });
        for (0..s.layers) |i| try w.print("{s}\"full_attention\"", .{if (i > 0) "," else ""});
        try w.writeAll("],\"target_layer_ids\":[");
        for (p.taps(), 0..) |x, i| try w.print("{s}{d}", .{ if (i > 0) "," else "", x - 1 });
        try w.writeByte(']');
    }
    const c = Json.parse(big);
    for ([_][]const u8{ "rms_norm_eps", "rope_theta", "rope_scaling", "rope_parameters", "max_position_embeddings", "bos_token_id", "eos_token_id", "pad_token_id", "initializer_range" }) |key| {
        const v = c.get(key);
        if (v.there()) try w.print(",\"{s}\":{s}", .{ key, v.raw });
    }
    try w.writeByte('}');
}

/// The folder `real` with the head in it; 16-bit numbers.
pub fn save(head: *const Head, memory: *Memory, real: []const u8, name: []const u8, config: []const u8, less: bool) Error!void {
    const s = &head.shape;
    const list = try memory.take(files.Tensor, head.params.len + 2);
    var need: u64 = 32 << 20;
    for (list[0..head.params.len], head.params) |*t, *p| {
        t.* = .{ .name = p.name, .kind = .BF16, .shape = .{ p.rows, p.cols }, .numbers = p.w };
        // The one matrix with one row keeps both sizes.
        if (p.rows == 1 and !std.mem.eql(u8, p.name, "confidence_head.proj.weight")) {
            t.shape = .{ p.cols, 0 };
            t.dims = 1;
            // Qwen3.5 stores how far its norms are from one.
            if (less) t.less = 1;
        }
        need += t.size();
    }
    var n = head.params.len;
    if (head.ids.len > 0) {
        const far = try memory.take(i64, s.words);
        for (far, head.ids, 0..) |*o, id, i| o.* = @as(i64, id) - @as(i64, @intCast(i));
        const known = try memory.take(u8, s.vocab);
        for (head.ids) |id| known[id] = 1;
        list[n] = .{ .name = "d2t", .kind = .I64, .shape = .{ s.words, 0 }, .dims = 1, .bytes = std.mem.sliceAsBytes(far) };
        list[n + 1] = .{ .name = "t2d", .kind = .BOOL, .shape = .{ s.vocab, 0 }, .dims = 1, .bytes = known };
        n += 2;
    }
    var f: files.Folder = .{};
    try f.begin(real, need);
    errdefer f.drop();
    try files.writeTensors(&f, name, list[0..n], try memory.take(u8, 4096 + n * 300));
    if (config.len > 0) try f.file("config.json", config);
    try f.finish();
}

test "a head's configuration, there and back, and that of the makers" {
    const t = std.testing;
    var b: [2000]u8 = undefined;
    var why: []const u8 = "";
    for ([_]ahead.Kind{ .eagle3, .dspark }) |kind| {
        var p: Plan = .{ .shape = .{ .kind = kind, .width = 64, .layers = if (kind == .dspark) 3 else 1, .heads = 4, .groups = 2, .head = 16, .inner = 128, .eps = 1e-6, .words = if (kind == .eagle3) 100 else 500, .vocab = 500, .rank = if (kind == .dspark) 8 else 0, .block = 4, .mask = 499 } };
        p.shape.taps = chosen(kind, 36, &p.from);
        var w: std.Io.Writer = .fixed(&b);
        try writeConfig(&w, &p, 36, "{\"rope_theta\":1000000,\"rms_norm_eps\":1e-06,\"rope_scaling\":{\"rope_type\":\"llama3\"}}");
        const back = try plan(w.buffered(), .{ .width = 64, .vocab = 500, .layers = 36 }, &why);
        try t.expect(back.shape.kind == kind and back.shape.layers == p.shape.layers and back.shape.words == p.shape.words and back.shape.rank == p.shape.rank and back.shape.qk_norm == (kind == .dspark));
        try t.expectEqualSlices(u16, p.taps(), back.taps());
        try t.expect(back.theta == 1e6 and back.as_big and back.shape.eps == 1e-6);
        try t.expectError(error.HeadUnsupported, plan(w.buffered(), .{ .width = 32, .vocab = 500, .layers = 36 }, &why));
    }
    // As deepseek-ai/dspark_qwen3_4b_block7 has it, as far as it is read.
    const theirs =
        \\{"architectures":["Qwen3DSparkModel"],"attention_bias":false,"block_size":7,"confidence_head_with_markov":true,"enable_confidence_head":true,"head_dim":128,"hidden_size":2560,"intermediate_size":9728,"markov_rank":256,"mask_token_id":151669,"num_attention_heads":32,"num_hidden_layers":5,"num_key_value_heads":8,"rms_norm_eps":1e-06,"rope_parameters":{"rope_theta":1000000,"rope_type":"default"},"target_layer_ids":[1,9,17,25,33],"vocab_size":151936}
    ;
    const p = try plan(theirs, .{ .width = 2560, .vocab = 151936, .layers = 36 }, &why);
    var from: [ahead.most_taps]u16 = undefined;
    try t.expectEqualSlices(u16, from[0..chosen(.dspark, 36, &from)], p.taps());
    try t.expect(!p.as_big and p.shape.block == 7 and p.shape.rank == 256 and p.shape.layers == 5);
    try t.expect(kindOf("{\"architectures\":[\"Qwen3ForCausalLM\"]}") == null);
}
test "a head on the disk is the same again" {
    const t = std.testing;
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        var memory: Memory = .{};
        var heads: [2]Head = undefined;
    };
    try S.pool.start(1);
    defer S.pool.stop();
    defer S.memory.close();
    const dir = "train-head-test";
    if (files.exists(dir)) try files.removeFolder(dir);
    defer files.removeFolder(dir) catch {};
    const none = [_]f32{0};
    for (&S.heads, 0..) |*h, i| {
        h.* = .{ .shape = .{ .kind = .eagle3, .width = 8, .heads = 2, .groups = 1, .head = 4, .inner = 6, .eps = 1e-6, .taps = 3, .words = 3, .vocab = 9 }, .pool = &S.pool, .table = .of(&none, 8), .big_out = .of(&none, 8), .turns = &.{ 1, 0.1 } };
        try h.make(&S.memory, 4 + i);
    }
    S.heads[0].ids = &.{ 1, 4, 8 };
    for (S.heads[0].params) |*p| for (p.w) |*x| {
        // Numbers that 16 bits hold.
        x.* = @bitCast(@as(u32, @bitCast(x.*)) & 0xffff0000);
    };
    try save(&S.heads[0], &S.memory, dir, "model.safetensors", "{}", false);
    var why: []const u8 = "";
    try fill(&S.heads[1], &S.memory, dir, &why);
    for (S.heads[0].params, S.heads[1].params) |*a, *b| try t.expectEqualSlices(f32, a.w, b.w);
    try t.expectEqualSlices(u32, S.heads[0].ids, S.heads[1].ids);
}
