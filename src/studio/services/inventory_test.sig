const std = @import("std");
const testing = std.testing;
const inventory = @import("inventory.sig");
const gguf_header = @import("gguf_header.sig");
const net = @import("net_socket.sig");
const sys = @import("sys.sig");
const text = @import("text.sig");
const support = @import("test_support.sig");

var scanner: inventory.Scanner = .{};
var reader: gguf_header.Reader = .{};
var rows: [64]inventory.Model = undefined;
var arena_buf: [64 * 1024]u8 = undefined;
var out: [4096]u8 = undefined;

const Gguf = struct {
    n: usize = 0,
    fn int(self: *Gguf, comptime T: type, v: T) void {
        std.mem.writeInt(T, out[self.n..][0..@sizeOf(T)], v, .little);
        self.n += @sizeOf(T);
    }
    fn str(self: *Gguf, s: []const u8) void {
        self.int(u64, s.len);
        @memcpy(out[self.n..][0..s.len], s);
        self.n += s.len;
    }
    fn key(self: *Gguf, name: []const u8, value: anytype) void {
        self.str(name);
        if (@TypeOf(value) == u32) {
            self.int(u32, 4);
            self.int(u32, value);
        } else {
            self.int(u32, 8);
            self.str(value);
        }
    }
};

/// One F32 tensor of 64 values and one Q8_0 of 64, part `part` of `parts`.
fn make(part: u32, parts: u32) []const u8 {
    var g: Gguf = .{};
    @memcpy(out[0..4], "GGUF");
    g.n = 4;
    g.int(u32, 3);
    g.int(u64, 2);
    g.int(u64, if (parts > 1) 9 else 7);
    // The context length comes before the architecture it belongs to.
    g.key("llama.context_length", @as(u32, 8192));
    g.key("general.architecture", "llama");
    g.key("general.name", "Tiny Test");
    g.key("general.file_type", @as(u32, 7));
    g.key("llama.block_count", @as(u32, 2));
    g.key("tokenizer.chat_template", "{{ messages }}");
    g.str("tokenizer.ggml.tokens");
    g.int(u32, 9);
    g.int(u32, 8);
    g.int(u64, 3);
    for ([_][]const u8{ "a", "", "ccc" }) |s| g.str(s);
    if (parts > 1) {
        g.key("split.no", part - 1);
        g.key("split.count", parts);
    }
    for ([_]struct { []const u8, u32, u64 }{ .{ "one", 0, 0 }, .{ "two", 8, 256 } }) |t| {
        g.str(t[0]);
        g.int(u32, 2);
        g.int(u64, 32);
        g.int(u64, 2);
        g.int(u32, t[1]);
        g.int(u64, t[2]);
    }
    const end = std.mem.alignForward(usize, g.n, 32) + 256 + 68;
    @memset(out[g.n..end], 0);
    return out[0..end];
}

fn find(models: []const inventory.Model, id: []const u8, quant: []const u8) !*const inventory.Model {
    for (models) |*m| if (std.mem.eql(u8, m.id, id) and std.mem.eql(u8, m.quant, quant)) return m;
    std.debug.print("no {s} {s}\n", .{ id, quant });
    for (models) |*m| std.debug.print("  {s} [{s}] {t} {s}\n", .{ m.id, m.quant, m.state, m.path });
    return error.NotListed;
}

test "gguf_header: contents, cut and damaged at every byte" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "a.gguf");
    const whole = make(1, 1);
    for (0..whole.len + 1) |cut| {
        try support.overwrite(path, whole[0..cut]);
        var f = try sys.openRead(path);
        defer f.close();
        const h = reader.read(&f) catch |err| {
            try testing.expect(cut < whole.len and (err == error.Truncated or err == error.NotGguf or err == error.Damaged));
            continue;
        };
        try testing.expectEqualStrings("llama", h.architecture.get());
        try testing.expectEqual(@as(u64, 8192), h.context);
        try testing.expectEqual(@as(u64, 128), h.parameters);
        try testing.expectEqual(@as(u64, whole.len), h.needed.?);
        try testing.expect(h.chat_template and h.blocks == 2 and h.file_type.? == 7);
    }
    // Wild values must end in an answer, not in a crash or a long wait.
    var copy: [4096]u8 = undefined;
    @memcpy(copy[0..whole.len], whole);
    for (0..whole.len - 324) |i| {
        for ([_]u8{ 0xff, 0x80 }) |x| {
            copy[i] ^= x;
            defer copy[i] ^= x;
            try support.overwrite(path, copy[0..whole.len]);
            var f = try sys.openRead(path);
            defer f.close();
            _ = reader.read(&f) catch {};
        }
    }
}

test "inventory: every layout" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    const one = make(1, 1);
    // Own folder.
    try temp.write("own\\org\\repo\\model-Q8_0.gguf", one);
    try temp.write("own\\org\\repo\\UD-Q4_K_XL\\model-UD-Q4_K_XL.gguf", one);
    try temp.write("own\\org\\repo\\mmproj-F16.gguf", one);
    try temp.write("own\\org\\repo\\imatrix.gguf", one);
    try temp.write("own\\org\\repo\\engram\\model-engram-Q5_1.gguf_file", one);
    try temp.write("own\\org\\repo\\engram\\model-engram-BF16.gguf_file.part", one[0..100]);
    try temp.write("own\\org\\repo\\engram\\other.gguf_file", one);
    try temp.write("own\\org\\repo\\model-Q2_K.gguf.part", one[0..100]);
    try temp.write("own\\org\\repo\\model-Q2_K.gguf.part.idx", "x");
    try temp.write("own\\org\\cut\\cut-Q8_0.gguf", one[0 .. one.len - 1]);
    try temp.write("own\\loose.gguf", one);
    try temp.write("own\\org\\st\\config.json", "{\"model_type\":\"qwen3\",\"text_config\":{\"max_position_embeddings\":4096},\"torch_dtype\":\"bfloat16\"}");
    const tensors = "\x3a\x00\x00\x00\x00\x00\x00\x00{\"t\":{\"dtype\":\"U8\",\"shape\":[4],\"data_offsets\":[0,4]}}     abcd";
    try temp.write("own\\org\\st\\model-00001-of-00002.safetensors", tensors);
    try temp.write("own\\org\\st\\model-00002-of-00002.safetensors", tensors);
    try temp.write("own\\org\\mlx\\config.json", "{\"model_type\":\"llama\",\"quantization\":{\"group_size\":64,\"bits\":4}}");
    try temp.write("own\\org\\mlx\\model.safetensors", tensors[0 .. tensors.len - 1]);
    try temp.write("own\\org\\lora\\adapter_config.json", "{\"base_model_name_or_path\":\"org\\/base\"}");
    try temp.write("own\\org\\lora\\adapter_model.safetensors", tensors);
    // Hugging Face cache, with an older snapshot.
    try temp.write("hf\\models--o--n\\refs\\main", "bbbb");
    try temp.write("hf\\models--o--n\\snapshots\\aaaa\\n-Q8_0.gguf", one);
    try temp.write("hf\\models--o--n\\snapshots\\aaaa\\n-F16.gguf", one);
    try temp.write("hf\\models--o--n\\snapshots\\bbbb\\n-Q8_0.gguf", one);
    try temp.write("hf\\models--o--n\\blobs\\1234.incomplete", "123");
    try temp.write("hf\\blobs\\zz\\ignored.gguf", one);
    // Ollama.
    const hash = "ab" ** 32;
    try temp.write("ol\\blobs\\sha256-" ++ hash, one);
    var manifest: [512]u8 = undefined;
    try temp.write("ol\\manifests\\registry.ollama.ai\\library\\tiny\\1b", try std.fmt.bufPrint(&manifest, "{{\"schemaVersion\":2,\"layers\":[{{\"mediaType\":\"application/vnd.ollama.image.model\",\"digest\":\"sha256:{s}\",\"size\":{d}}},{{\"mediaType\":\"application/vnd.ollama.image.template\",\"digest\":\"sha256:{s}\",\"size\":5}}]}}", .{ hash, one.len, hash }));
    try temp.write("ol\\manifests\\registry.ollama.ai\\me\\gone\\latest", "{\"layers\":[{\"mediaType\":\"application/vnd.ollama.image.model\",\"digest\":\"sha256:" ++ "cd" ** 32 ++ "\",\"size\":9}]}");
    try temp.write("ol\\manifests\\registry.ollama.ai\\me\\evil\\latest", "{\"layers\":[{\"mediaType\":\"application/vnd.ollama.image.model\",\"digest\":\"sha256:..\\\\..\\\\x\",\"size\":9}]}");
    // Custom, not recursive; its part files last as `make` reuses its buffer.
    var size: u64 = 0;
    for ([_]u32{ 1, 3, 2 }) |p| {
        var name: [64]u8 = undefined;
        const bytes = make(p, 3);
        size += bytes.len;
        try temp.write(try std.fmt.bufPrint(&name, "lm\\pub\\big\\big-Q8_0-{d:0>5}-of-00003.gguf", .{p}), bytes);
        if (p != 2) try temp.write(try std.fmt.bufPrint(&name, "lm\\pub\\gap\\gap-Q8_0-{d:0>5}-of-00003.gguf", .{p}), bytes);
    }
    try temp.write("cu\\top.gguf", make(1, 1));
    try temp.write("cu\\sub\\deep.gguf", make(1, 1));
    try temp.write("cu\\junk.gguf", "not a model");

    var paths: [6][sys.path_max]u8 = undefined;
    var roots = [_]inventory.Root{
        .{ .path = temp.sub(&paths[0], "own"), .source = .own },
        .{ .path = temp.sub(&paths[1], "hf"), .source = .hugging_face },
        .{ .path = temp.sub(&paths[2], "ol"), .source = .ollama },
        .{ .path = temp.sub(&paths[3], "lm"), .source = .lm_studio },
        .{ .path = temp.sub(&paths[4], "cu"), .source = .custom, .recursive = false },
        .{ .path = temp.sub(&paths[5], "nowhere"), .source = .custom },
    };
    var arena: text.Arena = .{ .buf = &arena_buf };
    const got = try scanner.scan(&roots, &rows, &arena, null);
    const q8 = try find(got, "org/repo", "Q8_0");
    try testing.expect(q8.state == .complete and q8.context == 8192 and q8.chat_template and q8.parameters == 128);
    try testing.expectEqualStrings("Tiny Test", q8.name);
    try testing.expect(std.mem.endsWith(u8, q8.projector, "mmproj-F16.gguf"));
    const ud = try find(got, "org/repo", "UD-Q4_K_XL");
    try testing.expect(std.mem.endsWith(u8, ud.projector, "mmproj-F16.gguf"));
    try testing.expectEqual(inventory.State.partial, (try find(got, "org/repo", "Q2_K")).state);
    const table = try find(got, "org/repo", "Q5_1");
    try testing.expect(table.role == .table and table.state == .complete and std.mem.endsWith(u8, table.path, sys.local("engram\\model-engram-Q5_1.gguf_file")));
    const coming = try find(got, "org/repo", "BF16");
    try testing.expect(coming.role == .table and coming.state == .partial);
    try testing.expectEqual(inventory.State.damaged, (try find(got, "org/cut", "Q8_0")).state);
    const loose = try find(got, "loose", "Q8_0");
    try testing.expect(loose.projector.len == 0);
    const st = try find(got, "org/st", "bfloat16");
    try testing.expect(st.format == .safetensors and st.state == .complete and st.parts == 2 and st.context == 4096);
    const mlx = try find(got, "org/mlx", "4bit");
    try testing.expect(mlx.format == .mlx and mlx.state == .damaged);
    const lora = try find(got, "org/lora", "");
    try testing.expect(lora.format == .lora);
    try testing.expectEqualStrings("org/base", lora.base);
    try testing.expectEqualStrings("bbbb", (try find(got, "o/n", "Q8_0")).revision);
    try testing.expectEqualStrings("aaaa", (try find(got, "o/n", "F16")).revision);
    const dangling = try find(got, "o/n", "");
    try testing.expect(dangling.state == .partial and dangling.format == .unknown);
    const ol = try find(got, "tiny:1b", "Q8_0");
    try testing.expect(ol.state == .complete and ol.chat_template and ol.context == 8192);
    try testing.expectEqual(inventory.State.partial, (try find(got, "me/gone:latest", "")).state);
    const big = try find(got, "pub/big", "Q8_0");
    try testing.expect(big.state == .complete and big.parts == 3 and big.size == size and big.parameters == 384);
    try testing.expect(std.mem.endsWith(u8, big.path, "00001-of-00003.gguf"));
    const gap = try find(got, "pub/gap", "Q8_0");
    try testing.expect(gap.state == .partial and gap.parts_present == 2);
    _ = try find(got, "top", "Q8_0");
    try testing.expectEqual(inventory.State.damaged, (try find(got, "junk", "")).state);
    try testing.expect(roots[5].status == .missing and roots[4].status == .ok and roots[4].models == 2);
    try testing.expectEqual(@as(usize, 20), got.len);

    // Full buffers and cancelling are errors, with what was found so far.
    var few: [3]inventory.Model = undefined;
    arena.clear();
    try testing.expectError(error.RowsFull, scanner.scan(&roots, &few, &arena, null));
    try testing.expectEqual(@as(usize, 3), scanner.count);
    var small: text.Arena = .{ .buf = arena_buf[0..100] };
    try testing.expectError(error.TextFull, scanner.scan(&roots, &rows, &small, null));
    var cancel: net.Cancel = .{};
    cancel.request();
    try testing.expectError(error.Cancelled, scanner.scan(&roots, &rows, &arena, &cancel));
}

test "inventory: what can not write by itself, whatever its architecture" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    const tensors = "\x3a\x00\x00\x00\x00\x00\x00\x00{\"t\":{\"dtype\":\"U8\",\"shape\":[4],\"data_offsets\":[0,4]}}     abcd";
    inline for (.{
        .{ "whole", "{\"architectures\":[\"Qwen3ForCausalLM\"],\"model_type\":\"qwen3\"}" },
        .{ "sees", "{\"architectures\":[\"Qwen3_5ForConditionalGeneration\"],\"model_type\":\"qwen3\"}" },
        .{ "unnamed", "{\"architectures\":[],\"model_type\":\"qwen3\"}" },
        .{ "body", "{\"architectures\":[\"Qwen3Model\"],\"model_type\":\"qwen3\"}" },
        .{ "music\\planner", "{\"architectures\":[\"Qwen3ForCausalLM\"],\"model_type\":\"qwen3\"}" },
        .{ "music\\vae", "{}" },
    }) |x| {
        try temp.write("m\\" ++ x[0] ++ "\\config.json", x[1]);
        try temp.write("m\\" ++ x[0] ++ "\\model.safetensors", tensors);
    }
    var path: [sys.path_max]u8 = undefined;
    var roots = [_]inventory.Root{.{ .path = temp.sub(&path, "m"), .source = .own }};
    var arena: text.Arena = .{ .buf = &arena_buf };
    const got = try scanner.scan(&roots, &rows, &arena, null);
    try testing.expectEqual(@as(usize, 6), got.len);
    for (got) |*m| {
        const name = sys.baseName(m.path);
        const mute = text.eqlFold(name, "body") or text.eqlFold(name, "planner") or text.eqlFold(name, "vae");
        try testing.expectEqual(mute, m.mute);
    }
}

test "inventory: the folder of one downloaded model, named by the user" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    try temp.write("models--o--n\\refs\\main", "bbbb");
    try temp.write("models--o--n\\snapshots\\bbbb\\n-Q8_0-no-mtp.gguf", make(1, 1));
    var path: [sys.path_max]u8 = undefined;
    var roots = [_]inventory.Root{.{ .path = temp.sub(&path, "models--o--n"), .source = .custom }};
    var arena: text.Arena = .{ .buf = &arena_buf };
    const got = try scanner.scan(&roots, &rows, &arena, null);
    try testing.expect((try find(got, "o/n", "Q8_0")).role == .model);
}
