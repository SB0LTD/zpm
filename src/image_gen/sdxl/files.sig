//! The parts of Stable Diffusion XL (Podell et al., "SDXL: Improving Latent
//! Diffusion Models for High-Resolution Image Synthesis", 2023) in the one
//! file that Stability AI publishes them in.
const weights = @import("../weights.sig");
const plain = @import("../plain.sig");
const Vae = @import("../vae.sig").Vae;

/// With scales beside the matrices there are three tensors for one.
pub const UnetFile = weights.SafetensorsOf(3400);

const in_unet = "model.diffusion_model.";
const in_small = "conditioner.embedders.0.transformer.text_model.";
const in_large = "conditioner.embedders.1.model.";
const in_vae = "first_stage_model.";

/// The names of the whole file; needed while it is opened only.
var whole: weights.SafetensorsOf(4400) = .{};

pub const Parts = struct {
    unet: UnetFile = .{},
    /// The text encoders: CLIP ViT-L and OpenCLIP ViT-bigG.
    small: plain.File = .{},
    large: plain.File = .{},
    vae: Vae = .{},

    /// The bytes stay as long as this is used. `others`: where all but the
    /// picture model is, if `bytes` has that alone.
    pub fn open(self: *Parts, bytes: []const u8, others: ?[]const u8) weights.Error!void {
        try whole.open(bytes);
        const index = &whole.index;
        try self.unet.openPart(index, if (whole.has(in_unet)) in_unet else "");
        if (others) |o| try whole.open(o);
        try self.small.openPart(index, in_small);
        try self.large.openPart(index, in_large);
        try self.vae.openWithin(index, in_vae);
    }
};

/// Whether a file has the picture model and no text encoders, as builds of 8
/// bits a weight come.
pub fn alone(bytes: []const u8) weights.Error!bool {
    try whole.open(bytes);
    return whole.has("input_blocks.0.0.") or (whole.has(in_unet) and !whole.has("conditioner."));
}

/// The place of a tensor in its file's list.
pub fn placeOf(file: anytype, name: []const u8) weights.Error!u16 {
    const info = file.index.find(name) orelse return weights.wrong("{s} is not in the file", .{name});
    return @intCast((@intFromPtr(info) - @intFromPtr(file.index.tensors.ptr)) / @sizeOf(@TypeOf(info.*)));
}
