//! Whole exports of a small made-up LFM3 model: files are written, read back
//! by the engine's own readers, interrupted, continued and refused.
const std = @import("std");
const testing = std.testing;
const x = @import("model_export");
const core_gguf = @import("gguf");
const core_st = @import("safetensors");
const db = @import("db_file");
const partial = x.partial_file;

const width = 64;
const vocab = 40;

/// Collects tensors and writes them as one safetensors file.
const Builder = struct {
    json: [8192]u8 = undefined,
    json_len: usize = 0,
    data: [1 << 18]f32 = undefined,
    len: usize = 0,

    fn text(b: *Builder, comptime f: []const u8, args: anytype) void {
        b.json_len += (std.fmt.bufPrint(b.json[b.json_len..], f, args) catch unreachable).len;
    }
    fn add(b: *Builder, name: []const u8, shape: []const usize, seed: u64) []f32 {
        var n: usize = 1;
        b.text("{s}\"{s}\":{{\"dtype\":\"F32\",\"shape\":[", .{ if (b.json_len == 0) "{" else ",", name });
        for (shape, 0..) |d, i| {
            n *= d;
            b.text("{s}{d}", .{ if (i == 0) "" else ",", d });
        }
        b.text("],\"data_offsets\":[{d},{d}]}}", .{ b.len * 4, (b.len + n) * 4 });
        const out = b.data[b.len..][0..n];
        b.len += n;
        var s = seed *% 0x9E3779B97F4A7C15 +% 1;
        for (out) |*v| {
            s = s *% 6364136223846793005 +% 1442695040888963407;
            v.* = (@as(f32, @floatFromInt(@as(u32, @truncate(s >> 33)))) / 2147483648.0 - 0.5) * 0.1;
        }
        return out;
    }
    fn save(b: *Builder, path: []const u8) !void {
        b.text("}}", .{});
        while (b.json_len % 8 != 0) b.text(" ", .{});
        if (partial.exists(path)) try db.remove(path);
        var f = try db.File.createExclusive(path);
        defer f.close();
        var size: [8]u8 = undefined;
        std.mem.writeInt(u64, &size, b.json_len, .little);
        try f.appendAll(&size);
        try f.appendAll(b.json[0..b.json_len]);
        try f.appendAll(std.mem.sliceAsBytes(b.data[0..b.len]));
    }
};
fn saveText(path: []const u8, text: []const u8) !void {
    if (partial.exists(path)) try db.remove(path);
    var f = try db.File.createExclusive(path);
    defer f.close();
    try f.appendAll(text);
}

var builder: Builder = undefined;
var kept: struct { q: [width * width]f32, table: [vocab * width]f32, a: [2 * width]f32, b: [width * 2]f32, m: [width]f32 } = undefined;
var work: [220 << 20]u8 = undefined;
var file_bytes: [4 << 20]u8 = undefined;
var core_index: core_gguf.Index(64) = undefined;

const config =
    \\{"architectures":["Lfm3ForCausalLM"],"model_type":"lfm3","hidden_size":64,"num_attention_heads":2,"num_key_value_heads":1,"head_dim":32,
    \\ "intermediate_size":128,"vocab_size":40,"max_position_embeddings":512,"norm_eps":1e-5,"num_hidden_layers":2,"layer_types":["conv","full_attention"],
    \\ "sliding_window":64,"conv_L_cache":3,"torch_dtype":"float32","eos_token_id":3,
    \\ "rope_parameters":{"full_attention":{"rope_type":"default","rope_theta":1000000.0,"partial_rotary_factor":0.5},"sliding_attention":{"rope_type":"default","rope_theta":10000.0}}}
;

const Place = struct {
    tmp: std.testing.TmpDir,
    space: [4096]u8 = undefined,
    used: usize = 0,

    fn path(p: *Place, comptime f: []const u8, args: anytype) []const u8 {
        const s = std.fmt.bufPrint(p.space[p.used..], ".sig-cache/tmp/{s}/" ++ f, .{&p.tmp.sub_path} ++ args) catch unreachable;
        p.used += s.len;
        return s;
    }
};

fn makeModel(p: *Place) ![]const u8 {
    const dir = p.path("model", .{});
    try testing.expect(x.disk.makeFolder(dir));
    const b = &builder;
    b.json_len = 0;
    b.len = 0;
    kept.table = b.add("model.embed_tokens.weight", &.{ vocab, width }, 1)[0 .. vocab * width].*;
    _ = b.add("model.embedding_norm.weight", &.{width}, 2);
    var seed: u64 = 3;
    var buf: [96]u8 = undefined;
    for (0..2) |i| {
        const rows = [_]struct { []const u8, []const usize }{
            .{ "operator_norm", &.{width} },          .{ "ffn_norm", &.{width} },
            .{ "feed_forward.w1", &.{ 128, width } }, .{ "feed_forward.w3", &.{ 128, width } },
            .{ "feed_forward.w2", &.{ width, 128 } },
        };
        const Row = struct { []const u8, []const usize };
        const conv: []const Row = &.{ .{ "conv.conv", &.{ width, 1, 3 } }, .{ "conv.in_proj", &.{ 3 * width, width } }, .{ "conv.out_proj", &.{ width, width } } };
        const attn: []const Row = &.{ .{ "self_attn.q_proj", &.{ 64, width } }, .{ "self_attn.k_proj", &.{ 32, width } }, .{ "self_attn.v_proj", &.{ 32, width } }, .{ "self_attn.out_proj", &.{ width, 64 } } };
        for (rows) |r| {
            _ = b.add(try std.fmt.bufPrint(&buf, "model.layers.{d}.{s}.weight", .{ i, r[0] }), r[1], seed);
            seed += 1;
        }
        for (if (i == 0) conv else attn, 0..) |r, k| {
            const v = b.add(try std.fmt.bufPrint(&buf, "model.layers.{d}.{s}.weight", .{ i, r[0] }), r[1], seed);
            if (i == 1 and k == 0) kept.q = v[0 .. width * width].*;
            seed += 1;
        }
    }
    try b.save(p.path("model/model.safetensors", .{}));
    try saveText(p.path("model/config.json", .{}), config);
    try saveText(p.path("model/tokenizer.json", .{}),
        \\{"added_tokens":[{"id":3,"content":"<|end|>","special":true}],"model":{"type":"BPE","vocab":{"a":0,"b":1,"ab":2},"merges":[["a","b"]]}}
    );
    try saveText(p.path("model/tokenizer_config.json", .{}),
        \\{"eos_token":"<|end|>","chat_template":"{{ x }}"}
    );
    return dir;
}

fn makeAdapter(p: *Place, settings: []const u8, magnitude: bool) ![]const u8 {
    const dir = p.path("adapter", .{});
    try testing.expect(x.disk.makeFolder(dir));
    const b = &builder;
    b.json_len = 0;
    b.len = 0;
    const layer = "base_model.model.model.layers.1.self_attn.q_proj.";
    kept.a = b.add(layer ++ "lora_A.weight", &.{ 2, width }, 90)[0 .. 2 * width].*;
    kept.b = b.add(layer ++ "lora_B.weight", &.{ width, 2 }, 91)[0 .. width * 2].*;
    if (magnitude) {
        const m = b.add(layer ++ "lora_magnitude_vector", &.{width}, 92);
        for (m) |*v| v.* = 1 + @abs(v.*);
        kept.m = m[0..width].*;
    }
    try b.save(p.path("adapter/adapter_model.safetensors", .{}));
    try saveText(p.path("adapter/adapter_config.json", .{}), settings);
    return dir;
}

/// Watches an export; may ask it to stop after some bytes.
const Seen = struct {
    outputs: u32 = 0,
    notes: u32 = 0,
    done: u64 = 0,
    total: u64 = 0,
    stop_at: u64 = std.math.maxInt(u64),
    fn watcher(s: *Seen) x.job.Watcher {
        return .{ .context = s, .report = &report, .note = &note, .output = &output, .stop = &stop };
    }
    fn report(raw: *anyopaque, e: *const x.job.Event) void {
        const s: *Seen = @ptrCast(@alignCast(raw));
        s.done = e.done;
        s.total = e.total;
    }
    fn note(raw: *anyopaque, _: []const u8) void {
        const s: *Seen = @ptrCast(@alignCast(raw));
        s.notes += 1;
    }
    fn output(raw: *anyopaque, _: []const u8, _: u64, _: bool) void {
        const s: *Seen = @ptrCast(@alignCast(raw));
        s.outputs += 1;
    }
    fn stop(raw: *anyopaque) bool {
        const s: *Seen = @ptrCast(@alignCast(raw));
        return s.done >= s.stop_at;
    }
};
fn runJob(o: x.job.Options, seen: *Seen) !void {
    var space = x.Storage.init(&work);
    var j = x.job.Job.init(o, &space, seen.watcher());
    j.run() catch |err| {
        try testing.expect(x.job.describe(err).len > 10);
        return err;
    };
}

fn load(path: []const u8) ![]u8 {
    var f = try db.File.openReadShared(path);
    defer f.close();
    const n = try partial.readAll(&f, 0, &file_bytes);
    try testing.expect(n < file_bytes.len);
    return file_bytes[0..n];
}
fn readAt(context: *const anyopaque, offset: u64, out: []u8) bool {
    const base: [*]const u8 = @ptrCast(context);
    @memcpy(out, base[@intCast(offset)..][0..out.len]);
    return true;
}
/// Opens a file with the engine's strict reader.
fn openCore(path: []const u8) ![]u8 {
    const bytes = try load(path);
    try core_gguf.parse(64, .{ .context = bytes.ptr, .size = bytes.len, .read_at = &readAt }, &core_index);
    return bytes;
}
fn tensorOf(bytes: []const u8, name: []const u8) ![]const u8 {
    const t = core_index.find(name) orelse return error.TensorNotFound;
    const kind = x.quantize.Type.fromRaw(t.ggml_type).?;
    const start: usize = @intCast(t.file_offset);
    const rows = @max(1, t.dimensions[1]) * @max(1, t.dimensions[2]);
    return bytes[start..][0..@intCast(try kind.rowBytes(t.dimensions[0]) * rows)];
}

test "export: GGUF in two types, whole and split, read by the engine's reader" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const source = try makeModel(&p);
    const out = p.path("out", .{});
    var seen = Seen{};
    try runJob(.{ .source = source, .output = out, .name = "tiny", .qualities = &.{ .f32, .q8_0 } }, &seen);
    try testing.expectEqual(@as(u32, 2), seen.outputs);
    try testing.expectEqual(seen.total, seen.done);
    var bytes = try openCore(p.path("out/tiny-F32.gguf", .{}));
    try testing.expectEqualStrings("lfm3", core_index.summary.architectureSlice());
    try testing.expectEqual(@as(u64, 2), core_index.summary.block_count);
    try testing.expectEqual(@as(u64, vocab), core_index.summary.tokenizer_tokens.count);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&kept.q), try tensorOf(bytes, "blk.1.attn_q.weight"));
    const freqs = std.mem.bytesAsSlice(f32, try tensorOf(bytes, "rope_freqs.weight"));
    try testing.expect(freqs.len == 16 and freqs[7] == 1 and freqs[8] == 1e30);
    bytes = try openCore(p.path("out/tiny-Q8_0.gguf", .{}));
    var row: [width]f32 = undefined;
    try x.quantize.decodeRow(.q8_0, (try tensorOf(bytes, "blk.1.attn_q.weight"))[0..68], &row);
    for (row, kept.q[0..width]) |a, b| try testing.expectApproxEqAbs(b, a, 0.0005);

    // The same tensors again in files of at most 60 kB.
    const before = seen.outputs;
    try runJob(.{ .source = source, .output = out, .name = "parts", .qualities = &.{.f16}, .split_bytes = 60_000 }, &seen);
    const parts = seen.outputs - before;
    try testing.expect(parts > 1);
    var c = x.catalog.Catalog{};
    defer c.close();
    var space = x.Storage.init(&work);
    try c.openGguf(p.path("out/parts-F16-00001-of-{d:0>5}.gguf", .{parts}), 1 << 20, &space);
    try testing.expect(c.files.len == parts and c.find("blk.0.shortconv.conv.weight") != null);
    try testing.expectError(error.OutputExists, runJob(.{ .source = source, .output = out, .name = "tiny", .qualities = &.{.f32} }, &seen));
    // Again from the file itself; already rounded weights are refused.
    try runJob(.{ .source = p.path("out/tiny-F32.gguf", .{}), .output = out, .name = "again", .qualities = &.{.q8_0} }, &seen);
    _ = try openCore(p.path("out/again-Q8_0.gguf", .{}));
    try testing.expectError(error.AlreadyQuantized, runJob(.{ .source = p.path("out/again-Q8_0.gguf", .{}), .output = out, .name = "twice", .qualities = &.{.q4_0} }, &seen));
    // Rows of 64 do not fit blocks of 256: the wider small type is used, so no
    // importance is asked for.
    try runJob(.{ .source = source, .output = out, .name = "iq", .qualities = &.{.iq2_xxs} }, &seen);
}

test "export: cancel leaves nothing, a cut-off file is continued" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const source = try makeModel(&p);
    const out = p.path("out", .{});
    var seen = Seen{ .stop_at = 20_000 };
    const o = x.job.Options{ .source = source, .output = out, .name = "tiny", .qualities = &.{.f16} };
    const name = p.path("out/tiny-F16.gguf", .{});
    const half = p.path("out/tiny-F16.gguf.partial", .{});
    try testing.expectError(error.Cancelled, runJob(o, &seen));
    try testing.expect(!partial.exists(name) and !partial.exists(half));

    // A program that dies closes its files and removes nothing.
    var f = partial.Partial{};
    const key: [32]u8 = @splat(7);
    const sizes = [_]u64{ 5, 3, 4 };
    var scratch: [64]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try f.open(name, &key, &sizes, .{}, &scratch));
    try f.write("head1");
    try f.write("abc");
    try f.write("xy");
    f.close();
    try testing.expectEqual(@as(usize, 2), try f.open(name, &key, &sizes, .{}, &scratch));
    try testing.expectError(error.SectionSize, f.write("12345"));
    try f.write("1234");
    try f.seal();
    try f.publish();
    try testing.expectEqualStrings("head1abc1234", try load(name));
    // Damage in the first section means starting there again; another job's
    // file is not continued.
    try testing.expectEqual(@as(usize, 0), try f.open(name, &key, &sizes, .{ .replace = true }, &scratch));
    try f.write("head1");
    try f.write("abc");
    f.close();
    {
        try db.remove(half);
        var g = try db.File.createExclusive(half);
        defer g.close();
        try g.appendAll("hEad1abc");
    }
    try testing.expectEqual(@as(usize, 0), try f.open(name, &key, &sizes, .{ .replace = true }, &scratch));
    try f.write("head1");
    f.close();
    const other: [32]u8 = @splat(8);
    try testing.expectEqual(@as(usize, 0), try f.open(name, &other, &sizes, .{ .replace = true }, &scratch));
    f.discard();
    try testing.expect(!partial.exists(half));
}

fn expectMerged(got: []const f32, scale: f32, dora: bool) !void {
    for (0..width) |i| {
        var want: [width]f32 = undefined;
        var sum: f64 = 0;
        for (&want, 0..) |*v, k| {
            v.* = kept.q[i * width + k] + scale * (kept.b[i * 2] * kept.a[k] + kept.b[i * 2 + 1] * kept.a[width + k]);
            sum += v.* * v.*;
        }
        for (want, got[i * width ..][0..width]) |w, g| {
            const full = if (dora) w * kept.m[i] / @as(f32, @floatCast(@sqrt(sum))) else w;
            try testing.expectApproxEqAbs(full, g, 1e-5);
        }
    }
}

test "export: a model that chooses among options says how, in a GGUF and in a folder" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const source = try makeModel(&p);
    const out = p.path("out", .{});
    const ask = "{{ state }}";
    const note = "{\"decision\":1,\"type\":\"openjev\",\"temperature\":{\"choice\":1.5,\"score\":1,\"noul\":0.75}}";
    var seen = Seen{};
    try saveText(p.path("model/sbai-decision.json", .{}), note);
    // Without its template it cannot be asked.
    const o: x.job.Options = .{ .source = source, .output = out, .name = "d", .qualities = &.{.f32}, .replace = true };
    try testing.expectError(error.MissingFile, runJob(o, &seen));
    try testing.expect(x.disk.makeFolder(p.path("model/additional_chat_templates", .{})));
    try saveText(p.path("model/additional_chat_templates/systemone.jinja", .{}), ask);
    try runJob(o, &seen);
    const bytes = try load(p.path("out/d-F32.gguf", .{}));
    var space = x.Storage.init(&work);
    const h = try x.gguf.read(bytes, bytes.len, &space);
    try testing.expectEqualStrings("openjev", h.find("lfm3.decision.type").?.str().?);
    try testing.expectEqual(1.5, h.find("lfm3.decision.temperature.choice").?.float().?);
    try testing.expectEqual(0.75, h.find("lfm3.decision.temperature.noul").?.float().?);
    try testing.expectEqualStrings(ask, h.find("tokenizer.chat_template.systemone").?.str().?);
    try testing.expectEqualStrings(note, h.find("sbai.decision").?.str().?);
    var it = h.find("tokenizer.chat_templates").?.items().?;
    try testing.expectEqualStrings("systemone", it.nextStr().?);
    try testing.expect(it.nextStr() == null);
    try runJob(.{ .source = source, .output = p.path("whole", .{}), .name = "d", .method = .merged, .weights = .f32 }, &seen);
    try testing.expectEqualStrings(ask, try load(p.path("whole/additional_chat_templates/systemone.jinja", .{})));
    try testing.expectEqualStrings(note, try load(p.path("whole/sbai-decision.json", .{})));
}

test "export: adapters merged into safetensors and GGUF, and as GGUF" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const source = try makeModel(&p);
    const out = p.path("out", .{});
    var seen = Seen{};
    const Case = struct { []const u8, f32, bool };
    for ([_]Case{
        .{ "{\"peft_type\":\"LORA\",\"r\":2,\"lora_alpha\":6,\"base_model_name_or_path\":\"org/model\"}", 3, false },
        .{ "{\"peft_type\":\"LORA\",\"r\":2,\"lora_alpha\":6,\"use_rslora\":true}", 6.0 / @sqrt(2.0), false },
        .{ "{\"peft_type\":\"LORA\",\"r\":8,\"lora_alpha\":6,\"rank_pattern\":{\"q_proj\":2},\"alpha_pattern\":{\"q_proj\":4}}", 2, false },
        .{ "{\"peft_type\":\"LORA\",\"r\":2,\"lora_alpha\":6,\"use_dora\":true}", 3, true },
    }) |case| {
        const adapter = try makeAdapter(&p, case[0], case[2]);
        try runJob(.{ .source = source, .adapter = adapter, .output = out, .name = "m", .method = .merged, .weights = .f32, .replace = true }, &seen);
        const bytes = try load(p.path("out/model.safetensors", .{}));
        var infos: [64]core_st.TensorInfo = undefined;
        const index = try core_st.Index.parse(bytes, &infos);
        const view = index.view("model.layers.1.self_attn.q_proj.weight").?;
        var got: [width * width]f32 = undefined;
        for (&got, 0..) |*g, i| g.* = try view.floatAt(i);
        try expectMerged(&got, case[1], case[2]);
        try runJob(.{ .source = source, .adapter = adapter, .output = out, .name = "m", .qualities = &.{.f32}, .replace = true }, &seen);
        const whole = try openCore(p.path("out/m-F32.gguf", .{}));
        const q: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(whole, "blk.1.attn_q.weight"));
        for (q, 0..) |v, i| got[i] = v;
        try expectMerged(&got, case[1], case[2]);

        const alone = x.job.Options{ .source = source, .adapter = adapter, .output = out, .name = "m", .method = .adapter_gguf, .qualities = &.{.f32}, .replace = true };
        if (case[2]) {
            try testing.expectError(error.AdapterNotForGguf, runJob(alone, &seen));
        } else {
            // Rank and alpha of the file must give the same change.
            try runJob(alone, &seen);
            const file = try openCore(p.path("out/m-lora-F32.gguf", .{}));
            const a: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(file, "blk.1.attn_q.weight.lora_a"));
            const b: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(file, "blk.1.attn_q.weight.lora_b"));
            for (a, kept.a) |v, w| try testing.expectEqual(w, v);
            for (b, kept.b) |v, w| try testing.expectApproxEqAbs(w * case[1], v * 6.0 / 2.0, 1e-6);
        }
    }
    try testing.expect(std.mem.indexOf(u8, try load(p.path("out/config.json", .{})), "\"torch_dtype\":\"float32\"") != null);

    // A model that makes vectors keeps how it does so.
    try testing.expect(x.disk.makeFolder(p.path("model/1_Pooling", .{})));
    const how = "{\"pooling_mode_cls_token\":false,\"pooling_mode_lasttoken\":true}";
    try saveText(p.path("model/1_Pooling/config.json", .{}), how);
    try runJob(.{ .source = source, .output = out, .name = "v", .method = .merged, .weights = .f32, .replace = true }, &seen);
    try testing.expectEqualStrings(how, try load(p.path("out/1_Pooling/config.json", .{})));
    try runJob(.{ .source = source, .output = out, .name = "v", .qualities = &.{.f32} }, &seen);
    // (the number of its type, then 3: the last word)
    try testing.expectEqualSlices(u8, &.{ 4, 0, 0, 0, 3, 0, 0, 0 }, (try keyBytes(try load(p.path("out/v-F32.gguf", .{})), "lfm3.pooling_type"))[0..8]);
}

/// A llama with biases, long context and a table for both ends; `split` is
/// how its tokenizer splits text.
fn makeLlama(p: *Place, split: []const u8) ![]const u8 {
    const dir = p.path("llama", .{});
    try testing.expect(x.disk.makeFolder(dir));
    const b = &builder;
    b.json_len = 0;
    b.len = 0;
    _ = b.add("model.embed_tokens.weight", &.{ vocab, width }, 1);
    _ = b.add("lm_head.weight", &.{ vocab, width }, 2);
    _ = b.add("model.norm.weight", &.{width}, 3);
    const Row = struct { []const u8, []const usize };
    const rows = [_]Row{
        .{ "input_layernorm.weight", &.{width} },            .{ "post_attention_layernorm.weight", &.{width} },
        .{ "self_attn.q_proj.weight", &.{ 64, width } },     .{ "self_attn.k_proj.weight", &.{ 32, width } },
        .{ "self_attn.v_proj.weight", &.{ 32, width } },     .{ "self_attn.o_proj.weight", &.{ width, 64 } },
        .{ "self_attn.q_proj.bias", &.{64} },                .{ "mlp.gate_proj.weight", &.{ 128, width } },
        .{ "mlp.up_proj.weight", &.{ 128, width } },         .{ "mlp.down_proj.weight", &.{ width, 128 } },
    };
    var buf: [96]u8 = undefined;
    for (0..2) |i| for (rows, 0..) |r, k| {
        const v = b.add(try std.fmt.bufPrint(&buf, "model.layers.{d}.{s}", .{ i, r[0] }), r[1], 10 * i + k + 4);
        if (i == 1 and k == 2) kept.q = v[0 .. width * width].*;
        if (i == 1 and k == 6) kept.m = v[0..width].*;
    };
    try b.save(p.path("llama/model.safetensors", .{}));
    try saveText(p.path("llama/config.json", .{}),
        \\{"architectures":["LlamaForCausalLM"],"hidden_size":64,"num_attention_heads":2,"num_key_value_heads":1,"head_dim":null,"hidden_act":"silu",
        \\ "intermediate_size":128,"vocab_size":40,"max_position_embeddings":512,"rms_norm_eps":1e-5,"num_hidden_layers":2,"tie_word_embeddings":true,
        \\ "rope_theta":10000.0,"rope_scaling":{"rope_type":"llama3","factor":8.0,"low_freq_factor":1.0,"high_freq_factor":4.0,"original_max_position_embeddings":64}}
    );
    var text: [2048]u8 = undefined;
    try saveText(p.path("llama/tokenizer.json", .{}), try std.fmt.bufPrint(&text,
        \\{{"added_tokens":[{{"id":0,"content":"<unk>","special":true}},{{"id":1,"content":"<s>","special":true}}],{s},
        \\ "post_processor":{{"type":"TemplateProcessing","single":[{{"SpecialToken":{{"id":"<s>"}}}},{{"Sequence":{{"id":"A"}}}}]}},
        \\ "model":{{"type":"BPE","unk_token":"<unk>","byte_fallback":true,"vocab":{{"<unk>":0,"<s>":1,"<0x0A>":2,"ab":3,"abc":4,"a":5,"b":6,"c":7}},"merges":["a b","ab c"]}}}}
    , .{split}));
    return dir;
}
fn keyBytes(bytes: []const u8, name: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, bytes, name) orelse return error.KeyMissing;
    return bytes[at + name.len ..];
}

test "export: a llama: rotated pairs, slow waves, scores" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const out = p.path("out", .{});
    var seen = Seen{};
    const spaced = "\"normalizer\":{\"type\":\"Sequence\",\"normalizers\":[{\"type\":\"Prepend\",\"prepend\":\"_\"}]}";
    const source = try makeLlama(&p, spaced);
    const q = kept.q;
    const bias = kept.m;
    try runJob(.{ .source = source, .output = out, .name = "l", .qualities = &.{.f32} }, &seen);
    const bytes = try openCore(p.path("out/l-F32.gguf", .{}));
    try testing.expectEqualStrings("llama", core_index.summary.architectureSlice());
    // The table is used at both ends, whatever else is in the file.
    try testing.expect(core_index.find("output.weight") == null and core_index.find("token_embd.weight") != null);
    const got: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(bytes, "blk.1.attn_q.weight"));
    const shift: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(bytes, "blk.1.attn_q.bias"));
    for (0..width) |row| {
        // Halves of a head become neighbours.
        const from = row / 32 * 32 + (row % 32) / 2 + (row % 2) * 16;
        for (0..width) |k| try testing.expectEqual(q[from * width + k], got[row * width + k]);
        try testing.expectEqual(bias[from], shift[row]);
    }
    const waves: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(bytes, "rope_freqs.weight"));
    try testing.expect(waves.len == 16 and waves[0] == 1 and waves[15] == 8);
    const scores: []align(1) const f32 = std.mem.bytesAsSlice(f32, (try keyBytes(bytes, "tokenizer.ggml.scores"))[16..][0 .. 8 * 4]);
    for (scores, [_]f32{ 0, 0, 0, 0, -1, -2, -3, -4 }) |a, b| try testing.expectEqual(b, a);
    const kinds: []align(1) const i32 = std.mem.bytesAsSlice(i32, (try keyBytes(bytes, "tokenizer.ggml.token_type"))[16..][0 .. 8 * 4]);
    for (kinds, [_]i32{ 2, 3, 6, 1, 1, 1, 1, 1 }) |a, b| try testing.expectEqual(b, a);
    for ([_][]const u8{ "add_space_prefix", "add_bos_token" }) |k| try testing.expectEqual(@as(u8, 1), (try keyBytes(bytes, k))[4]);
    try testing.expectEqual(@as(u8, 0), (try keyBytes(bytes, "add_eos_token"))[4]);

    // Its adapter alone follows the same order.
    const adapter = try makeAdapter(&p, "{\"peft_type\":\"LORA\",\"r\":2,\"lora_alpha\":2}", false);
    try runJob(.{ .source = source, .adapter = adapter, .output = out, .name = "l", .method = .adapter_gguf, .qualities = &.{.f32} }, &seen);
    const file = try openCore(p.path("out/l-lora-F32.gguf", .{}));
    const half: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(file, "blk.1.attn_q.weight.lora_b"));
    try testing.expectEqual(kept.b[2 * 16], half[2 * 1]);
    try testing.expectEqual(kept.b[2 * 32 + 1], half[2 * 32 + 1]);
}

test "export: which rule splits a text" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const out = p.path("out", .{});
    var seen = Seen{};
    const source = try makeLlama(&p, "\"normalizer\":null");
    const vocabulary = "\"model\":{\"type\":\"BPE\",\"vocab\":{\"a\":0,\"b\":1,\"ab\":2},\"merges\":[\"a b\"]}}";
    const end = "{\"type\":\"ByteLevel\",\"add_prefix_space\":false,\"use_regex\":";
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "{\"pre_tokenizer\":" ++ end ++ "true}," ++ vocabulary, "gpt-2" },
        .{ "{\"pre_tokenizer\":{\"type\":\"Sequence\",\"pretokenizers\":[{\"type\":\"Digits\",\"individual_digits\":true}," ++ end ++ "true}]}," ++ vocabulary, "smollm" },
        .{ "{\"pre_tokenizer\":{\"type\":\"Sequence\",\"pretokenizers\":[{\"type\":\"Split\",\"pattern\":{\"Regex\":\"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\\\r\\\\n\\\\p{L}\\\\p{N}]?\\\\p{L}+|\\\\p{N}{1,3}| ?[^\\\\s\\\\p{L}\\\\p{N}]+[\\\\r\\\\n]*|\\\\s*[\\\\r\\\\n]+|\\\\s+(?!\\\\S)|\\\\s+\"}}," ++ end ++ "false}]}," ++ vocabulary, "llama-bpe" },
        .{ "{\"pre_tokenizer\":{\"type\":\"Sequence\",\"pretokenizers\":[{\"type\":\"Split\",\"pattern\":{\"Regex\":\"x\"}}," ++ end ++ "false}]}," ++ vocabulary, null },
        .{ "{" ++ vocabulary, null },
    }) |case| {
        try saveText(p.path("llama/tokenizer.json", .{}), case[0]);
        const o = x.job.Options{ .source = source, .output = out, .name = "l", .qualities = &.{.f32}, .replace = true };
        if (case[1]) |name| {
            try runJob(o, &seen);
            const bytes = try openCore(p.path("out/l-F32.gguf", .{}));
            try testing.expectEqualStrings(name, (try keyBytes(bytes, "tokenizer.ggml.pre"))[12..][0..name.len]);
        } else try testing.expectError(error.TokenizerUnsupported, runJob(o, &seen));
    }
}

const Plain = struct { []const u8, []const u64, x.quantize.Type };
/// Two layers, the second with four experts of which a token gets one. Every
/// byte of a tensor is another one than its neighbours.
fn makeExperts(path: []const u8, arch: []const u8) !void {
    return makeExpertsOf(path, arch, &.{
        .{ "token_embd.weight", &.{ 32, 8 }, .f16 },
        .{ "blk.0.ffn_up.weight", &.{ 32, 64 }, .q8_0 },
        .{ "blk.1.ffn_gate_inp.weight", &.{ 32, 4 }, .f32 },
        .{ "blk.1.ffn_gate_exps.weight", &.{ 32, 6, 4 }, .q8_0 },
        .{ "blk.1.ffn_up_exps.weight", &.{ 32, 6, 4 }, .q4_0 },
        .{ "blk.1.ffn_down_exps.weight", &.{ 64, 3, 4 }, .q8_0 },
        .{ "output_norm.weight", &.{32}, .f32 },
    });
}
fn makeExpertsOf(path: []const u8, arch: []const u8, tensors: []const Plain) !void {
    var head: [4096]u8 = undefined;
    var b = x.gguf.Builder.init(&head);
    b.string("general.architecture", arch);
    b.string("general.size_label", "4x1M");
    var name: [64]u8 = undefined;
    for ([_][]const u8{ "block_count", "expert_count", "expert_used_count" }, [_]u32{ 2, 4, 1 }) |k, v| b.number(try std.fmt.bufPrint(&name, "{s}.{s}", .{ arch, k }), u32, v);
    b.number("general.file_type", u32, 7);
    try savePlain(path, &b, tensors);
}
/// The importance matrix of such a model, as llama.cpp writes it.
fn makeMatrix(path: []const u8, experts: u64) !void {
    var head: [4096]u8 = undefined;
    var b = x.gguf.Builder.init(&head);
    b.string("general.type", "imatrix");
    b.number("imatrix.chunk_count", u32, 9);
    try savePlain(path, &b, &.{
        .{ "blk.0.ffn_up.weight.in_sum2", &.{32}, .f32 },
        .{ "blk.0.ffn_up.weight.counts", &.{1}, .f32 },
        .{ "blk.1.ffn_gate_inp.weight.in_sum2", &.{32}, .f32 },
        .{ "blk.1.ffn_gate_inp.weight.counts", &.{1}, .f32 },
        .{ "blk.1.ffn_up_exps.weight.in_sum2", &.{ 32, experts }, .f32 },
        .{ "blk.1.ffn_up_exps.weight.counts", &.{ 1, experts }, .f32 },
    });
}
fn savePlain(path: []const u8, b: *x.gguf.Builder, tensors: []const Plain) !void {
    var at: u64 = 0;
    for (tensors) |t| {
        var info: x.gguf.TensorInfo = .{ .name = t[0], .n_dims = @intCast(t[1].len), .type = t[2], .offset = at };
        for (t[1], 0..) |d, i| info.dims[i] = d;
        b.tensor(&info);
        at += std.mem.alignForward(u64, try info.byteSize(), 32);
    }
    if (partial.exists(path)) try db.remove(path);
    var f = try db.File.createExclusive(path);
    defer f.close();
    try f.appendAll(try b.finish());
    const data = file_bytes[0..@intCast(at)];
    for (data, 0..) |*c, i| c.* = @truncate((i *% 0x9E3779B1) >> 13);
    // Numbers that are none would be refused, also as the scale of a block,
    // which may begin at any even place.
    for (data) |*c| c.* &= 0xbf;
    for (std.mem.bytesAsSlice([4]u8, data)) |*w| w[3] = 0x3d;
    try f.appendAll(data);
}
/// Every tensor of `after` against the one in `before`: those of experts hold
/// the parts that stay, all others are the same.
fn expectKept(before: []const u8, after: []const u8, tensors: []const []const u8, parts: []const []const u8, stay: []const u32) !void {
    const Old = struct {
        var bytes: [64 << 10]u8 = undefined;
    };
    for ([_][]const []const u8{ tensors, parts }, [_]bool{ true, false }) |names, whole| for (names) |n| {
        const t = try tensorOf(try openCore(before), n);
        const old = Old.bytes[0..t.len];
        @memcpy(old, t);
        const now = try tensorOf(try openCore(after), n);
        if (whole) {
            try testing.expectEqualSlices(u8, old, now);
            continue;
        }
        const each = old.len / 4;
        try testing.expectEqual(stay.len * each, now.len);
        for (stay, 0..) |e, k| try testing.expectEqualSlices(u8, old[e * each ..][0..each], now[k * each ..][0..each]);
    };
}
test "export: a GGUF whose header is longer than the first piece read of it" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const path = p.path("long.gguf", .{});
    const S = struct {
        var bytes: [3 << 20]u8 = undefined;
        var room: [16 << 20]u8 align(16) = undefined;
    };
    // One key of text and no tensors; real vocabularies are as long.
    var w: std.Io.Writer = .fixed(&S.bytes);
    const long = S.bytes.len - 100;
    try w.writeAll("GGUF");
    try w.writeInt(u32, 3, .little);
    try w.writeInt(u64, 0, .little);
    try w.writeInt(u64, 1, .little);
    try w.writeInt(u64, 4, .little);
    try w.writeAll("long");
    try w.writeInt(u32, 8, .little);
    try w.writeInt(u64, long, .little);
    try w.splatByteAll('a', long);
    try saveText(path, w.buffered());
    var space = x.Storage.init(&S.room);
    var c: x.catalog.Catalog = .{};
    try c.openGguf(path, 128 << 20, &space);
    defer c.close();
    try testing.expectEqual(@as(usize, long), c.gguf.?.find("long").?.str().?.len);
}
test "export: experts left out of a GGUF, the others as they were" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const out = p.path("out", .{});
    try testing.expect(x.disk.makeFolder(out));
    const source = p.path("m.gguf", .{});
    const note = p.path("experts.json", .{});
    try makeExperts(source, "qwen3moe");
    var seen = Seen{};
    var o: x.job.Options = .{ .source = source, .output = out, .name = "m-3", .qualities = &.{.q4_0}, .leave_out = 25, .plan_only = true };
    try runJob(o, &seen);
    try testing.expectEqual(@as(u32, 1), seen.outputs);
    const planned = seen.total;
    o.plan_only = false;
    try testing.expectError(error.ExpertReport, runJob(o, &seen));

    var kept_ones = [_]u32{ 0, 2, 3 };
    var scores = [_]f64{ 2, 0.5, 1, 3 };
    var tokens: [4]u64 = @splat(1);
    var layers = [_]x.experts.Layer{.{ .layer = 1, .kept = &kept_ones, .scores = &scores, .tokens = &tokens }};
    var report: x.experts.Report = .{ .made = .{ .bytes = (try load(source)).len }, .experts = 4, .used = 1, .stay = 3, .layers = &layers };
    var room: [128 << 10]u8 align(16) = undefined;
    var space = x.Storage.init(&room);
    // Of another file, or of another layer.
    report.made.bytes += 1;
    try saveText(note, try report.write(&space));
    o.expert_report = note;
    try testing.expectError(error.ExpertReport, runJob(o, &seen));
    report.made.bytes -= 1;
    layers[0].layer = 0;
    try saveText(note, try report.write(&space));
    try testing.expectError(error.ExpertReport, runJob(o, &seen));
    layers[0].layer = 1;
    try saveText(note, try report.write(&space));
    o.name = "M";
    try testing.expectError(error.SameName, runJob(o, &seen));
    o.name = "m-3";
    try runJob(o, &seen);

    const names = [_][]const u8{ "token_embd.weight", "blk.0.ffn_up.weight", "output_norm.weight", "blk.1.ffn_gate_inp.weight", "blk.1.ffn_gate_exps.weight", "blk.1.ffn_up_exps.weight", "blk.1.ffn_down_exps.weight" };
    const Old = struct {
        var bytes: [7][8192]u8 = undefined;
    };
    var sizes: [7]usize = undefined;
    const before = try openCore(source);
    for (names, &sizes, &Old.bytes) |n, *size, *to| {
        const t = try tensorOf(before, n);
        size.* = t.len;
        @memcpy(to[0..t.len], t);
    }
    const now = try openCore(p.path("out/m-3.gguf", .{}));
    try testing.expectEqual(planned, now.len);
    for (names, sizes, &Old.bytes, 0..) |n, size, *old, i| {
        const t = try tensorOf(now, n);
        if (i < 3) {
            try testing.expectEqualSlices(u8, old[0..size], t);
            continue;
        }
        const each = size / 4;
        try testing.expectEqual(3 * each, t.len);
        for (kept_ones, 0..) |e, k| try testing.expectEqualSlices(u8, old[e * each ..][0..each], t[k * each ..][0..each]);
    }
    space = x.Storage.init(&work);
    const h = try x.gguf.read(now, now.len, &space);
    try testing.expectEqual(@as(?u64, 3), h.find("qwen3moe.expert_count").?.unsigned());
    try testing.expectEqual(@as(?u64, 1), h.find("qwen3moe.expert_used_count").?.unsigned());
    try testing.expectEqual(@as(?u64, 7), h.find("general.file_type").?.unsigned());
    // It says how many experts of which size there are, which is no longer so.
    try testing.expect(h.find("general.size_label") == null);

    // Three of four and one each: with 75 one stays, 20 takes none.
    o.plan_only = true;
    o.expert_report = null;
    o.leave_out = 75;
    try runJob(o, &seen);
    o.leave_out = 20;
    try testing.expectError(error.TooFewExperts, runJob(o, &seen));
    o.leave_out = 25;
    try makeExperts(source, "deepseek2");
    try testing.expectError(error.NoExperts, runJob(o, &seen));
    o.source = out;
    try testing.expectError(error.NoExperts, runJob(o, &seen));
}

test "export: experts of small types stay to the byte" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const out = p.path("out", .{});
    const source = p.path("m.gguf", .{});
    const note = p.path("experts.json", .{});
    const to = p.path("out/s.gguf", .{});
    try testing.expect(x.disk.makeFolder(out));
    var kept_ones = [_]u32{ 1, 3 };
    var scores = [_]f64{ 1, 5, 2, 3 };
    var tokens: [4]u64 = @splat(1);
    var layers = [_]x.experts.Layer{.{ .layer = 1, .kept = &kept_ones, .scores = &scores, .tokens = &tokens }};
    var report: x.experts.Report = .{ .experts = 4, .used = 1, .stay = 2, .layers = &layers };
    var room: [128 << 10]u8 align(16) = undefined;
    const T = x.quantize.Type;
    // The third is the router's, which some files hold in a small type too.
    for ([_][3]T{ .{ .q8_0, .q8_0, .q8_0 }, .{ .q6_k, .q8_0, .f32 }, .{ .q5_k, .q6_k, .f16 }, .{ .q4_k, .q5_k, .q4_0 }, .{ .q4_0, .q4_k, .bf16 }, .{ .q3_k, .q2_k, .q6_k }, .{ .iq4_xs, .q5_1, .f32 } }) |of| {
        try makeExpertsOf(source, "granitemoe", &.{
            .{ "token_embd.weight", &.{ 256, 8 }, of[0] },
            .{ "blk.1.ffn_gate_inp.weight", &.{ 256, 4 }, of[2] },
            .{ "blk.1.ffn_gate_exps.weight", &.{ 256, 5, 4 }, of[0] },
            .{ "blk.1.ffn_up_exps.weight", &.{ 256, 5, 4 }, of[1] },
            .{ "blk.1.ffn_down_exps.weight", &.{ 512, 3, 4 }, of[1] },
        });
        report.made.bytes = (try load(source)).len;
        var space = x.Storage.init(&room);
        try saveText(note, try report.write(&space));
        var seen = Seen{};
        try runJob(.{ .source = source, .output = out, .name = "s", .leave_out = 50, .expert_report = note, .replace = true }, &seen);
        try expectKept(source, to, &.{"token_embd.weight"}, &.{ "blk.1.ffn_gate_inp.weight", "blk.1.ffn_gate_exps.weight", "blk.1.ffn_up_exps.weight", "blk.1.ffn_down_exps.weight" }, &kept_ones);
    }
}

test "export: an importance matrix loses the same experts" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const out = p.path("out", .{});
    const source = p.path("m.gguf", .{});
    const note = p.path("experts.json", .{});
    const matrix = p.path("m.imatrix", .{});
    try testing.expect(x.disk.makeFolder(out));
    try makeExperts(source, "qwen3moe");
    var kept_ones = [_]u32{ 0, 1, 3 };
    var scores = [_]f64{ 2, 1, 0.5, 3 };
    var tokens: [4]u64 = @splat(1);
    var layers = [_]x.experts.Layer{.{ .layer = 1, .kept = &kept_ones, .scores = &scores, .tokens = &tokens }};
    var report: x.experts.Report = .{ .made = .{ .bytes = (try load(source)).len }, .experts = 4, .used = 1, .stay = 3, .layers = &layers };
    var room: [128 << 10]u8 align(16) = undefined;
    var space = x.Storage.init(&room);
    try saveText(note, try report.write(&space));
    var seen = Seen{};
    var o: x.job.Options = .{ .source = source, .output = out, .name = "m-3", .leave_out = 25, .expert_report = note, .importance = matrix };
    // The old form, and one of another model: nothing is written.
    try saveText(matrix, "\x01\x00\x00\x00 this is not a GGUF file at all");
    try testing.expectError(error.ImportanceOld, runJob(o, &seen));
    try makeMatrix(matrix, 5);
    try testing.expectError(error.ImportanceSize, runJob(o, &seen));
    const model = p.path("out/m-3.gguf", .{});
    try testing.expect(!partial.exists(model) and seen.outputs == 0);
    try makeMatrix(matrix, 4);
    o.plan_only = true;
    try runJob(o, &seen);
    try testing.expectEqual(@as(u32, 2), seen.outputs);
    o.plan_only = false;
    try runJob(o, &seen);
    try testing.expectEqual(@as(u32, 4), seen.outputs);
    try testing.expect(partial.exists(model));
    const cut = p.path("out/m-3.imatrix.gguf", .{});
    try expectKept(matrix, cut, &.{ "blk.0.ffn_up.weight.in_sum2", "blk.0.ffn_up.weight.counts", "blk.1.ffn_gate_inp.weight.in_sum2", "blk.1.ffn_gate_inp.weight.counts" }, &.{ "blk.1.ffn_up_exps.weight.in_sum2", "blk.1.ffn_up_exps.weight.counts" }, &kept_ones);
    // It serves the smaller model.
    space = x.Storage.init(&work);
    var m: x.imatrix.Matrix = .{};
    try m.open(cut, &space);
    defer m.close();
    var values: [3 * 32]f32 = undefined;
    try testing.expect((try m.get("blk.1.ffn_up_exps.weight", &values)) != null);
    try testing.expectEqual(@as(?u32, 9), m.chunks);
}

test "export: safetensors in 8 and 4 bits, read back" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const source = try makeLlama(&p, "\"normalizer\":null");
    const q = kept.q;
    const whole = try x.small_formats.largest(&q);
    const matrix = p.path("largest.gguf", .{});
    {
        // What goes into the matrices, as tools/expert_check.sig writes it.
        var head: [8192]u8 = undefined;
        var b = x.gguf.Builder.init(&head);
        b.string("general.type", "imatrix");
        const names = [_][]const u8{ "attn_q", "attn_k", "attn_v", "attn_output", "ffn_gate", "ffn_up", "ffn_down" };
        const Names = struct {
            var room: [28][64]u8 = undefined;
        };
        var list: [28]Plain = undefined;
        for (0..2) |i| for (names, 0..) |name, k| {
            const at = 2 * (i * names.len + k);
            list[at] = .{ try std.fmt.bufPrint(&Names.room[at], "blk.{d}.{s}.weight.in_sum2", .{ i, name }), &.{1}, .f32 };
            list[at + 1] = .{ try std.fmt.bufPrint(&Names.room[at + 1], "blk.{d}.{s}.weight.in_max", .{ i, name }), &.{ 1, 1 }, .f32 };
        };
        try savePlain(matrix, &b, &list);
    }
    var seen = Seen{};
    for (std.enums.values(x.small_formats.Kind)) |k| {
        const out = p.path("small-{s}", .{k.label()});
        var o: x.job.Options = .{ .source = source, .output = out, .name = "s", .method = .merged, .small = k };
        if (k.measured()) {
            try testing.expectError(error.MeasureNeeded, runJob(o, &seen));
            o.plan_only = true;
            try testing.expectError(error.MeasureNeeded, runJob(o, &seen));
            o.matrix_later = true;
            try runJob(o, &seen);
            o.importance = matrix;
        }
        o.plan_only = true;
        try runJob(o, &seen);
        const planned = seen.total;
        o.plan_only = false;
        try runJob(o, &seen);
        try testing.expectEqual(planned, seen.done);

        var space = x.Storage.init(&work);
        var c: x.catalog.Catalog = .{};
        try c.openFolder(out, &space);
        // The last matrix is as it was, and all scales of one kind are there.
        try testing.expect(std.mem.eql(u8, c.tensors[c.find("lm_head.weight").?].kind, "F32"));
        const fits = k.fits(width);
        try testing.expectEqual(fits, c.find("model.layers.1.self_attn.q_proj.weight_scale") != null);
        try testing.expect(c.find("model.layers.1.mlp.down_proj.weight_scale") != null);
        try testing.expectEqual(k == .nvfp4, c.find("model.layers.1.mlp.up_proj.input_global_scale") != null);
        if (k.scales() == .fp8) {
            // The three that vLLM joins have one scale of all scales.
            var numbers: [2][4]u8 = undefined;
            for ([_][]const u8{ "q", "v" }, &numbers) |name, *to| try c.read(c.find(try space.print("model.layers.0.self_attn.{s}_proj.weight_global_scale", .{name})).?, 0, to);
            try testing.expectEqualSlices(u8, &numbers[0], &numbers[1]);
        }
        try c.unpack(k, &space);
        const at = c.find("model.layers.1.self_attn.q_proj.weight").?;
        try testing.expect(c.tensors[at].type == .f32);
        var back: [width * width]f32 = undefined;
        try c.read(at, 0, std.mem.sliceAsBytes(&back));
        const wide: f32 = switch (k.codes()) {
            .fp8 => 0.065,
            .int8, .packed8 => 0.012,
            .packed4 => 0.08,
            .fp4 => 0.27,
        };
        for (q, back) |a, b| try testing.expectApproxEqAbs(a, b, whole * wide);
        // From the middle of a row, too.
        var some: [100]f32 = undefined;
        try c.read(at, 4 * (3 * width + 17), std.mem.sliceAsBytes(&some));
        try testing.expectEqualSlices(f32, back[3 * width + 17 ..][0..100], &some);
        c.close();

        // The exporter opens it again only when it is allowed.
        const to = p.path("again-{s}", .{k.label()});
        var again: x.job.Options = .{ .source = out, .output = to, .name = "s", .qualities = &.{.f32} };
        try testing.expectError(error.ModelQuantized, runJob(again, &seen));
        again.requantize = true;
        try runJob(again, &seen);
        const bytes = try openCore(p.path("again-{s}/s-F32.gguf", .{k.label()}));
        const down: []align(1) const f32 = std.mem.bytesAsSlice(f32, try tensorOf(bytes, "blk.1.ffn_down.weight"));
        try testing.expectEqual(width * 128, down.len);
        again.method = .merged;
        again.output = p.path("plain-{s}", .{k.label()});
        try runJob(again, &seen);
        c = .{};
        try c.openFolder(again.output, &space);
        try testing.expect(c.find("model.layers.1.mlp.down_proj.weight_scale") == null and c.tensors[c.find("model.layers.1.mlp.down_proj.weight").?].type == .bf16);
        c.close();
        try testing.expect(std.mem.indexOf(u8, try load(p.path("plain-{s}/config.json", .{k.label()})), "quantization_config") == null);
    }
}

test "export: experts left out of safetensors, one by one and all in one" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const note = p.path("experts.json", .{});
    var seen = Seen{};
    for ([_]bool{ false, true }) |together| {
        const dir = p.path("crowd-{d}", .{@intFromBool(together)});
        try testing.expect(x.disk.makeFolder(dir));
        const b = &builder;
        b.json_len = 0;
        b.len = 0;
        _ = b.add("model.embed_tokens.weight", &.{ vocab, width }, 1);
        _ = b.add("model.norm.weight", &.{width}, 3);
        const Row = struct { []const u8, []const usize };
        const rows = [_]Row{
            .{ "input_layernorm.weight", &.{width} },       .{ "post_attention_layernorm.weight", &.{width} },
            .{ "self_attn.q_proj.weight", &.{ 64, width } }, .{ "self_attn.k_proj.weight", &.{ 64, width } },
            .{ "self_attn.v_proj.weight", &.{ 64, width } }, .{ "self_attn.o_proj.weight", &.{ width, 64 } },
        };
        var buf: [96]u8 = undefined;
        for (rows, 0..) |r, i| _ = b.add(try std.fmt.bufPrint(&buf, "model.layers.0.{s}", .{r[0]}), r[1], i + 4);
        const Old = struct {
            var router: [4 * width]f32 = undefined;
            var up: [4][32 * width]f32 = undefined;
        };
        if (together) {
            @memcpy(&Old.router, b.add("model.layers.0.block_sparse_moe.router.layer.weight", &.{ 4, width }, 20));
            const all = b.add("model.layers.0.block_sparse_moe.input_linear.weight", &.{ 4, 64, width }, 21);
            for (&Old.up, 0..) |*to, e| @memcpy(to, all[(2 * e + 1) * 32 * width ..][0 .. 32 * width]);
            _ = b.add("model.layers.0.block_sparse_moe.output_linear.weight", &.{ 4, width, 32 }, 22);
        } else {
            @memcpy(&Old.router, b.add("model.layers.0.mlp.gate.weight", &.{ 4, width }, 20));
            for ([_][]const u8{ "self_attn.q_norm", "self_attn.k_norm" }) |name| _ = b.add(try std.fmt.bufPrint(&buf, "model.layers.0.{s}.weight", .{name}), &.{32}, 23);
            for (0..4) |e| for ([_][]const u8{ "gate", "up", "down" }, 0..) |name, i| {
                const v = b.add(try std.fmt.bufPrint(&buf, "model.layers.0.mlp.experts.{d}.{s}_proj.weight", .{ e, name }), if (i == 2) &.{ width, 32 } else &.{ 32, width }, 30 + 3 * e + i);
                if (i == 1) @memcpy(&Old.up[e], v);
            };
        }
        const file = p.path("crowd-{d}/model.safetensors", .{@intFromBool(together)});
        try b.save(file);
        var text: [1024]u8 = undefined;
        try saveText(p.path("crowd-{d}/config.json", .{@intFromBool(together)}), try std.fmt.bufPrint(&text,
            \\{{"architectures":["{s}"],"hidden_size":64,"num_attention_heads":2,"num_key_value_heads":2,"head_dim":32,"hidden_act":"silu","intermediate_size":32,
            \\ "moe_intermediate_size":32,"vocab_size":40,"max_position_embeddings":512,"rms_norm_eps":1e-5,"num_hidden_layers":1,"tie_word_embeddings":true,
            \\ "{s}":4,"num_experts_per_tok":2,"rope_theta":10000.0}}
        , .{ if (together) "GraniteMoeForCausalLM" else "Qwen3MoeForCausalLM", if (together) "num_local_experts" else "num_experts" }));

        var kept_ones = [_]u32{ 0, 2, 3 };
        var scores = [_]f64{ 2, 0.5, 1, 3 };
        var tokens: [4]u64 = @splat(1);
        var layers = [_]x.experts.Layer{.{ .layer = 0, .kept = &kept_ones, .scores = &scores, .tokens = &tokens }};
        const report: x.experts.Report = .{ .made = .{ .bytes = (try load(file)).len }, .experts = 4, .used = 2, .stay = 3, .layers = &layers };
        var space = x.Storage.init(&work);
        try saveText(note, try report.write(&space));
        const out = p.path("fewer-{d}", .{@intFromBool(together)});
        var o: x.job.Options = .{ .source = dir, .output = out, .name = "s", .method = .merged, .leave_out = 25 };
        try testing.expectError(error.ExpertReport, runJob(o, &seen));
        o.expert_report = note;
        try runJob(o, &seen);
        o.leave_out = 75;
        try testing.expectError(error.TooFewExperts, runJob(o, &seen));

        space = x.Storage.init(&work);
        var c: x.catalog.Catalog = .{};
        try c.openFolder(out, &space);
        defer c.close();
        const router = c.find(if (together) "model.layers.0.block_sparse_moe.router.layer.weight" else "model.layers.0.mlp.gate.weight").?;
        try testing.expectEqualSlices(u64, &.{ 3, width }, c.tensors[router].dims());
        var row: [3 * width]f32 = undefined;
        try c.read(router, 0, std.mem.sliceAsBytes(&row));
        var up: [32 * width]f32 = undefined;
        for (kept_ones, 0..) |e, i| {
            try testing.expectEqualSlices(f32, Old.router[e * width ..][0..width], row[i * width ..][0..width]);
            if (together) {
                try c.read(c.find("model.layers.0.block_sparse_moe.input_linear.weight").?, (2 * i + 1) * up.len * 4, std.mem.sliceAsBytes(&up));
            } else try c.read(c.find(try space.print("model.layers.0.mlp.experts.{d}.up_proj.weight", .{i})).?, 0, std.mem.sliceAsBytes(&up));
            try testing.expectEqualSlices(f32, &Old.up[e], &up);
        }
        try testing.expect(c.find("model.layers.0.mlp.experts.3.up_proj.weight") == null);
        try testing.expect(std.mem.indexOf(u8, try load(p.path("fewer-{d}/config.json", .{@intFromBool(together)})), if (together) "\"num_local_experts\":3" else "\"num_experts\":3") != null);
    }
}

test "export: refusals name their reason" {
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const source = try makeModel(&p);
    const out = p.path("out", .{});
    var seen = Seen{};
    var o = x.job.Options{ .source = source, .output = out, .name = "m", .qualities = &.{.f32} };
    o.output = "a/../b";
    try testing.expectError(error.PathGoesUp, runJob(o, &seen));
    o.output = out;
    o.name = "a/b";
    try testing.expectError(error.BadName, runJob(o, &seen));
    o.name = "m";
    o.adapter = try makeAdapter(&p, "{\"peft_type\":\"LORA\",\"r\":4,\"lora_alpha\":6}", false);
    try testing.expectError(error.AdapterRankWrong, runJob(o, &seen));
    _ = try makeAdapter(&p, "{\"peft_type\":\"IA3\"}", false);
    try testing.expectError(error.AdapterKindUnsupported, runJob(o, &seen));
    _ = try makeAdapter(&p, "{\"peft_type\":\"LORA\",\"r\":2,\"lora_alpha\":6,\"init_lora_weights\":\"pissa\"}", false);
    try testing.expectError(error.AdapterFeatureUnsupported, runJob(o, &seen));
    _ = try makeAdapter(&p, "{\"peft_type\":\"LORA\",\"r\":2,\"lora_alpha\":6}", true);
    try testing.expectError(error.AdapterHalfMissing, runJob(o, &seen));
    o.adapter = null;
    try saveText(p.path("model/config.json", .{}), "{\"architectures\":[\"Lfm3ForCausalLM\"],\"quantization_config\":{\"load_in_4bit\":true}}");
    try testing.expectError(error.ModelQuantized, runJob(o, &seen));
    try saveText(p.path("model/config.json", .{}), "{\"architectures\":[\"MambaForCausalLM\"]}");
    try testing.expectError(error.ModelUnsupported, runJob(o, &seen));
    o.source = out;
    try testing.expectError(error.NoModelFiles, runJob(o, &seen));
}

test "export: a GGUF for AMD's neural processor, read back row by row" {
    const npu = x.q4nx;
    var p = Place{ .tmp = testing.tmpDir(.{}) };
    defer p.tmp.cleanup();
    const source = p.path("small.gguf", .{});
    const out = p.path("npu", .{});
    const S = struct {
        var tiles: [2 * npu.tile_bytes]u8 = undefined;
        var other: [1 << 20]u8 = undefined;
    };
    for ([_][]const u8{ "llama", "qwen2", "lfm2" }) |arch| {
        const family = npu.Family.of(arch).?;
        const lfm = family == .lfm2;
        const tensors = [_]Plain{
            .{ "token_embd.weight", &.{ 288, 64 }, .q8_0 },
            .{ if (lfm) "token_embd_norm.weight" else "output_norm.weight", &.{288}, .f32 },
            .{ "blk.0.attn_norm.weight", &.{288}, .f32 },
            .{ "blk.0.attn_q.weight", &.{ 288, 64 }, .q4_1 },
            .{ "blk.0.attn_v.weight", &.{ 288, 32 }, .q4_0 },
            .{ "blk.0.ffn_up.weight", &.{ 288, 96 }, .bf16 },
        };
        {
            var head: [4096]u8 = undefined;
            var b = x.gguf.Builder.init(&head);
            b.string("general.architecture", arch);
            b.number("llama.embedding_length", u32, 64);
            b.number("llama.attention.head_count", u32, 2);
            try savePlain(source, &b, &tensors);
        }
        var seen = Seen{};
        const o = x.job.Options{ .source = source, .output = out, .name = "x", .method = .npu, .replace = true };
        try runJob(o, &seen);
        try testing.expect(seen.outputs == 1 and seen.done == seen.total);
        const planned = seen.total;
        var again = o;
        again.plan_only = true;
        try runJob(again, &seen);
        try testing.expectEqual(planned, seen.total);

        var space = x.Storage.init(&S.other);
        var old = x.catalog.Catalog{};
        defer old.close();
        try old.openGguf(source, 1 << 16, &space);
        var new = x.catalog.Catalog{};
        defer new.close();
        try new.openList(&.{p.path("npu/model.q4nx", .{})}, &space);
        try testing.expectEqual(tensors.len + 1, new.tensors.len);
        const table = new.tensors[new.find(family.table()).?];
        try testing.expect(std.mem.eql(u8, table.kind, "BF16") and std.mem.eql(u64, table.dims(), &.{ 64, 288 }));
        for (0..tensors.len + 1) |i| {
            const tied = i == tensors.len;
            const from = &old.tensors[if (tied) 0 else i];
            var room: [96]u8 = undefined;
            const index = new.find(if (tied) "lm_head.weight" else family.name(from.name, &room).?).?;
            const to = &new.tensors[index];
            if (!std.mem.eql(u8, to.kind, "I8")) continue;
            const signed = family.signed(tied);
            const shape = family.padded(from.name, .{ from.rows(), from.cols() });
            try testing.expect(to.shape[1] == 5120 and to.bytes == npu.matrixBytes(shape));
            const long: usize = @intCast(try from.type.?.rowBytes(288));
            for (0..@intCast(shape[0])) |r| {
                try new.read(index, r / 32 * S.tiles.len, &S.tiles);
                var back: [288]f32 = undefined;
                const widest = npu.unpackRow(&S.tiles, r % 32, signed, &back);
                if (r >= from.rows()) {
                    try testing.expect(std.mem.allEqual(f32, &back, 0));
                    continue;
                }
                var bytes: [288 * 4]u8 = undefined;
                try old.read(if (tied) 0 else @intCast(i), (if (family.swaps(from.name)) npu.swapped(r, 32) else r) * long, bytes[0..long]);
                var here: [288]f32 = undefined;
                try x.quantize.decodeRow(from.type.?, bytes[0..long], &here);
                try testing.expect(npu.close(&here, &back, widest));
            }
        }
    }
    // Models that are laid out in another way are refused, and so are folders.
    var seen = Seen{};
    try makeExpertsOf(source, "gemma3", &.{.{ "token_embd.weight", &.{ 32, 32 }, .f32 }});
    try testing.expectError(error.NotForNpu, runJob(.{ .source = source, .output = out, .name = "x", .method = .npu, .replace = true }, &seen));
    try testing.expectError(error.NpuFromGguf, runJob(.{ .source = out, .output = out, .name = "x", .method = .npu }, &seen));
}
