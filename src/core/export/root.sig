//! Model export: safetensors and GGUF in, GGUF or safetensors out, with LoRA
//! merging and quantization. See `export_job.sig` for the whole job.
pub const job = @import("export_job.sig");
pub const quantize = @import("quantize.sig");
pub const mix = @import("mix.sig");
pub const gguf = @import("gguf_header.sig");
pub const lora = @import("lora.sig");
pub const catalog = @import("catalog.sig");
pub const disk = @import("disk.sig");
pub const experts = @import("experts.sig");
pub const imatrix = @import("imatrix.sig");
pub const small_formats = @import("small_formats.sig");
pub const q4nx = @import("q4nx.sig");
pub const json = @import("json_view.sig");
pub const Storage = @import("storage.sig").Storage;
pub const partial_file = @import("partial_file.sig");
pub const blockLength = @import("model_keys.sig").blockLength;

/// How many experts the layers of a model have by its config.json, and how
/// many a token goes to; 0: none, or not in a way that they can be left out.
pub fn expertsOf(text: []const u8) struct { u32, u32 } {
    var trouble: []const u8 = "";
    const c = @import("model_map.sig").Config.read(text, &trouble) catch return .{ 0, 0 };
    if (!experts.knows(c.arch.name())) return .{ 0, 0 };
    const all = (c.any(&.{ "num_local_experts", "num_experts" }) orelse return .{ 0, 0 }).int() orelse 0;
    const used = (c.get("num_experts_per_tok") orelse return .{ 0, 0 }).int() orelse 0;
    return if (all < 1 or used < 1 or all > 65536 or used > all) .{ 0, 0 } else .{ @intCast(all), @intCast(used) };
}

test {
    _ = job;
    _ = quantize;
    _ = mix;
    _ = gguf;
    _ = lora;
    _ = catalog;
    _ = disk;
    _ = experts;
    _ = @import("convert.sig");
    _ = imatrix;
    _ = @import("json_view.sig");
    _ = @import("model_keys.sig");
    _ = @import("model_map.sig");
    _ = partial_file;
    _ = small_formats;
    _ = q4nx;
    _ = @import("storage.sig");
}
