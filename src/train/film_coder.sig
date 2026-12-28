//! The two models of Wan that prepare clips and captions, from
//! `src/video_gen`: the autoencoder and UMT5-XXL. Both files are only looked
//! at until there is something to work out; then they take the card, and
//! `close` gives it back before the film model comes.
const std = @import("std");
const gen = @import("image_gen");
const video = @import("video_gen");
const Pool = @import("task_pool").Pool;
const files = @import("files.sig");
const picture_coder = @import("picture_coder.sig");
const Size = @import("picture_rows.sig").Size;

/// Left to the desktop.
const spare = 300 << 20;
/// More memory than this does not make the autoencoder faster.
const plenty = 1 << 30;

pub const Coder = struct {
    channels: usize = 0,
    /// Pixels a side for one place of the latents.
    factor: usize = 0,
    word_width: usize = 0,
    most_words: usize = video.text.max_tokens,
    marks: [2]u64 = undefined,

    pool: *Pool = undefined,
    largest: Size = undefined,
    frames: usize = 1,
    /// The autoencoder, its config.json, the text model, its pieces.
    maps: [4]files.Map = @splat(.{}),
    vae: video.vae.Vae = .{},
    encoder: video.text.Encoder = .{},
    card: gen.device.Card = undefined,
    d: gen.device.Device = undefined,
    vae_bytes: u64 = 0,
    awake: bool = false,
    ids: [video.text.max_tokens]u32 = undefined,

    pub const Names = struct { vae: []const u8, vae_config: []const u8, text: []const u8, pieces: []const u8 };

    /// `c` is too large for the stack. After error.WrongModel `gen.weights`
    /// has the file and what is wrong with it.
    pub fn open(c: *Coder, pool: *Pool, names: *const Names) !void {
        c.* = .{ .pool = pool };
        errdefer c.close();
        for (&c.maps, [_][]const u8{ names.vae, names.vae_config, names.text, names.pieces }) |*m, path| m.* = try .open(path);
        c.marks = .{ picture_coder.Coder.markOf(c.maps[0].bytes), picture_coder.Coder.markOf(c.maps[2].bytes) };
        gen.weights.file_name = "vae.safetensors";
        try c.vae.open(c.maps[0].bytes, c.maps[1].bytes);
        gen.weights.file_name = "text_encoder.gguf";
        try c.encoder.open(c.maps[2].bytes);
        gen.weights.file_name = "spiece.model";
        try c.encoder.openPieces(c.maps[3].bytes);
        c.channels = c.vae.deep;
        c.factor = c.vae.factor;
        c.word_width = c.encoder.width;
    }
    /// The largest clips there will be.
    pub fn expect(c: *Coder, largest: Size, frames: usize) void {
        c.largest = largest;
        c.frames = frames;
    }
    pub fn close(c: *Coder) void {
        if (c.awake) {
            c.d.close();
            c.card.close();
            c.awake = false;
        }
        for (&c.maps) |*m| m.close();
    }
    fn wake(c: *Coder) !void {
        if (c.awake) return;
        gen.weights.file_name = "vae.safetensors";
        try c.vae.file.check(c.pool);
        gen.weights.file_name = "text_encoder.gguf";
        try c.encoder.file.check(c.pool);
        try c.card.open();
        errdefer c.card.close();
        var plan: gen.device.Device = .{ .card = &c.card, .pool = c.pool };
        c.vae_bytes = try c.vae.encodeBytes(&plan, c.frames, c.largest.high / c.factor, c.largest.wide / c.factor);
        const need = @max(c.vae_bytes, c.encoder.need(&plan));
        const free = (try c.card.memory()).free -| spare;
        if (free < need) return error.OutOfMemory;
        c.d = try .onCard(c.pool, &c.card, @min(free, need + plenty));
        c.awake = true;
    }

    /// `rgb`: [frame][high][wide][3].
    pub fn clip(c: *Coder, rgb: []const u8, frames: usize, high: usize, wide: usize, out: []f32) !void {
        try c.wake();
        c.d.used = 0;
        try c.vae.encode(&c.d, .{ .bytes = rgb }, frames, high / c.factor, wide / c.factor, c.vae_bytes, .{}, out);
    }
    pub const Words = struct { count: usize, cut: bool };
    pub fn words(c: *Coder, all: []const u8, out: []f32) !Words {
        try c.wake();
        c.d.used = 0;
        const s = c.encoder.split(all, &c.ids);
        try c.encoder.encode(&c.d, s.ids, out[0 .. s.ids.len * c.word_width]);
        return .{ .count = s.ids.len, .cut = s.cut };
    }
};
