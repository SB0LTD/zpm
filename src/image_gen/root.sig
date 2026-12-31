//! Pictures from words, on an NVIDIA card: Z-Image-Turbo (Apache-2.0).
//!
//!   text         the prompt's tokens and Qwen3-4B, which reads them
//!   transformer  the picture model
//!   vae          latents to pixels and back
//!   schedule     steps and noise
//!   device       the card, or the processor
//!   whole        products in stored numbers, on the processor
//!   pipeline     all of it together
//!
//! Stable Diffusion XL (CreativeML Open RAIL++-M), in sdxl/, on the same card,
//! autoencoder and samplers:
//!   files        the parts in its one file
//!   words, text  a prompt with weights, and the two text encoders
//!   unet         the picture model
//!   adapter      what follows the edges of another picture
//!   pipeline     all of it together
//!
//! And two nets that look at a picture, on the processor:
//!   cutout       what stands in front (BiRefNet, MIT)
//!   clipseg      where the things are that words name (CLIPSeg, Apache-2.0)
//!   plain        the layers both are made of
const std = @import("std");
pub const kernels = @import("kernels.sig");
pub const tiles = @import("tiles.sig");
pub const device = @import("device.sig");
pub const weights = @import("weights.sig");
pub const nn = @import("nn.sig");
pub const text = @import("text_encoder.sig");
pub const transformer = @import("transformer.sig");
pub const control = @import("control.sig");
pub const outline = @import("outline.sig");
pub const step_cache = @import("step_cache.sig");
pub const enlarge = @import("enlarge.sig");
pub const faces = @import("faces.sig");
pub const vae = @import("vae.sig");
pub const lora = @import("lora.sig");
pub const lora_facts = @import("lora_facts.sig");
pub const lora_part = @import("lora_part.sig");
pub const schedule = @import("schedule.sig");
pub const pipeline = @import("pipeline.sig");
pub const plain = @import("plain.sig");
pub const cutout = @import("cutout.sig");
pub const clip_words = @import("clip_words.sig");
pub const clipseg = @import("clipseg.sig");

pub const sdxl = struct {
    pub const files = @import("sdxl/files.sig");
    pub const words = @import("sdxl/words.sig");
    pub const text = @import("sdxl/text.sig");
    pub const unet = @import("sdxl/unet.sig");
    pub const adapter = @import("sdxl/adapter.sig");
    pub const lora = @import("sdxl/lora.sig");
    pub const schedule = @import("sdxl/schedule.sig");
    pub const pipeline = @import("sdxl/pipeline.sig");
};

const linux = std.os.linux;
const on_linux = @import("builtin").os.tag == .linux;

/// Memory straight from the system: too much for a program's image.
pub const System = struct {
    extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?[*]align(4096) u8;
    extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) i32;

    pub fn take(bytes: usize) error{OutOfMemory}![]align(4096) u8 {
        if (on_linux) {
            const rc = linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
            if (linux.errno(rc) != .SUCCESS) return error.OutOfMemory;
            return @as([*]align(4096) u8, @ptrFromInt(rc))[0..bytes];
        }
        // Reserved and committed, for reading and writing.
        const p = VirtualAlloc(null, bytes, 0x3000, 4) orelse return error.OutOfMemory;
        return p[0..bytes];
    }
    pub fn give(memory: []align(4096) u8) void {
        if (on_linux) {
            _ = linux.munmap(memory.ptr, memory.len);
        } else _ = VirtualFree(memory.ptr, 0, 0x8000);
    }
};

pub fn mapFile(io: std.Io, path: []const u8) !std.Io.File.MemoryMap {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    if (size == 0) return error.Empty;
    // Without `populate` Windows refuses, and all of the file would be read
    // into the heap instead. Linux would not return before all was read.
    return file.createMemoryMap(io, .{ .len = @intCast(size), .protection = .{ .read = true, .write = false }, .populate = !on_linux });
}

test {
    _ = device;
    _ = @import("look.sig");
    _ = @import("lora_part.sig");
    _ = sdxl.files;
    _ = sdxl.words;
    _ = sdxl.text;
    _ = sdxl.unet;
    _ = sdxl.adapter;
    _ = sdxl.lora;
    _ = sdxl.schedule;
    _ = sdxl.pipeline;
    _ = vae;
    _ = schedule;
    _ = pipeline;
    _ = lora;
    _ = lora_facts;
    _ = weights;
    _ = outline;
    _ = step_cache;
    _ = @import("whole.sig");
    _ = @import("nn.sig");
    _ = enlarge;
    _ = faces;
    _ = plain;
    _ = cutout;
    _ = clip_words;
    _ = clipseg;
    _ = @import("tests.sig");
}
