//! The two models of Z-Image that prepare pictures and captions, from
//! `src/image_gen`: the autoencoder and Qwen3-4B. Both files are only looked
//! at until there is something to work out; then they take the card, and
//! `close` gives it back before the picture model comes.
const std = @import("std");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
const files = @import("files.sig");
const Size = @import("picture_rows.sig").Size;

/// Work of the text model, whatever the caption.
const text_room = 340 << 20;
/// Left to the desktop.
const spare = 300 << 20;
/// Longer captions are cut before they are read: the model takes 512 tokens.
const most_text = 5000;

pub const Coder = struct {
    channels: usize = gen.vae.channels,
    factor: usize = gen.vae.factor,
    word_width: usize = gen.text.width,
    most_words: usize = gen.text.max_tokens,
    marks: [2]u64 = undefined,

    pool: *Pool = undefined,
    /// The largest picture there will be.
    largest: Size = undefined,
    maps: [2]files.Map = .{ .{}, .{} },
    vae: gen.vae.Vae = .{},
    encoder: gen.text.Encoder = .{},
    card: gen.device.Card = undefined,
    d: gen.device.Device = undefined,
    awake: bool = false,
    ids: [gen.text.max_tokens]u32 = undefined,

    /// `c` is too large for the stack. After error.WrongModel `gen.weights`
    /// has the file and what is wrong with it.
    pub fn open(c: *Coder, pool: *Pool, vae: []const u8, text: []const u8, largest: Size) !void {
        c.* = .{ .pool = pool, .largest = largest };
        errdefer c.close();
        for (&c.maps, &c.marks, [_][]const u8{ vae, text }) |*m, *mark, path| {
            m.* = try .open(path);
            mark.* = markOf(m.bytes);
        }
        gen.weights.file_name = "vae.safetensors";
        try c.vae.open(c.maps[0].bytes);
        gen.weights.file_name = "text_encoder.gguf";
        try c.encoder.open(c.maps[1].bytes);
    }
    pub fn close(c: *Coder) void {
        if (c.awake) {
            c.d.close();
            c.card.close();
            c.awake = false;
        }
        for (&c.maps) |*m| m.close();
    }
    /// Size, both ends and places between them: enough to tell files of
    /// models apart without reading gigabytes.
    pub fn markOf(bytes: []const u8) u64 {
        var h: std.hash.Wyhash = .init(bytes.len);
        const piece = 64 << 10;
        for (0..32) |i| {
            const from = (bytes.len -| piece) / 31 * i;
            h.update(bytes[from..@min(bytes.len, from + piece)]);
        }
        h.update(bytes[bytes.len -| piece..]);
        return h.final();
    }
    fn wake(c: *Coder) !void {
        if (c.awake) return;
        gen.weights.file_name = "vae.safetensors";
        try c.vae.file.check(c.pool);
        gen.weights.file_name = "text_encoder.gguf";
        try c.encoder.file.check(c.pool);
        try c.card.open();
        errdefer c.card.close();
        const plan: gen.device.Device = .{ .pool = c.pool };
        const need = @max(text_room, gen.vae.Vae.encodeBytes(&plan, c.largest.high / c.factor, c.largest.wide / c.factor));
        if ((try c.card.memory()).free < need + spare) return error.OutOfMemory;
        c.d = try .onCard(c.pool, &c.card, need);
        c.awake = true;
    }

    pub fn picture(c: *Coder, rgb: []const f32, high: usize, wide: usize, out: []f32) !void {
        try c.wake();
        c.d.used = 0;
        try c.vae.encode(&c.d, rgb, high / c.factor, wide / c.factor, out);
    }
    /// Latents to pixels, on the processor: the card is full of the model that
    /// learns.
    pub const Painter = struct {
        map: files.Map = .{},
        vae: gen.vae.Vae = .{},

        pub fn open(p: *Painter, path: []const u8) !void {
            p.map = try .open(path);
            gen.weights.file_name = "vae.safetensors";
            try p.vae.open(p.map.bytes);
        }
        pub fn close(p: *Painter) void {
            p.map.close();
        }
        /// `latents` is changed. `out`: [8 high][8 wide][3], about -1 to 1.
        pub fn paint(p: *Painter, pool: *Pool, latents: []f32, high: usize, wide: usize, out: []f32) !void {
            const plan: gen.device.Device = .{ .pool = pool, .operand = .f32 };
            const room = try gen.System.take(std.mem.alignForward(usize, @intCast(gen.vae.Vae.decodeBytes(&plan, high, wide)), 4096));
            defer gen.System.give(room);
            var d: gen.device.Device = .onProcessor(pool, room);
            defer d.close();
            try p.vae.decode(&d, latents, high, wide, out);
        }
    };
    pub const Words = struct { count: usize, cut: bool };
    pub fn words(c: *Coder, all: []const u8, out: []f32) !Words {
        try c.wake();
        c.d.used = 0;
        var end: usize = @min(all.len, most_text);
        // Not in the middle of a letter.
        while (end < all.len and end > 0 and all[end] & 0xc0 == 0x80) end -= 1;
        const t = try c.encoder.tokens(all[0..end], &c.ids);
        const at = try c.d.take(t.count * c.word_width * 4);
        try c.encoder.run(&c.d, c.ids[0..t.count], at);
        try c.d.get(std.mem.sliceAsBytes(out[0 .. t.count * c.word_width]), at);
        return .{ .count = t.count, .cut = t.cut or end < all.len };
    }
};

/// The two models that have this shape. Their files look alike; only the name
/// tells which one it is.
pub const Which = enum {
    base,
    turbo,
    unknown,

    pub fn of(path: []const u8) Which {
        if (std.ascii.findIgnoreCase(path, "turbo") != null) return .turbo;
        if (std.ascii.findIgnoreCase(path, "z-image") != null or std.ascii.findIgnoreCase(path, "z_image") != null) return .base;
        return .unknown;
    }
    /// For the log, before the first step.
    pub fn warning(w: Which) ?[]const u8 {
        return switch (w) {
            .base => null,
            .turbo => "This is Z-Image-Turbo, which was shortened to 8 steps. It learns worse than the full Z-Image: its makers do not mean it to be trained further, and pictures may lose sharpness. For good results train with Tongyi-MAI/Z-Image.",
            .unknown => "The name of this model does not tell whether it is the full Z-Image or the shortened Turbo. The shortened one learns worse.",
        };
    }
};

test "the shortened model is told from the full one" {
    const t = std.testing;
    try t.expectEqual(Which.turbo, Which.of("C:/Models/z-image-turbo"));
    try t.expectEqual(Which.base, Which.of("C:/Models/Z-Image/transformer"));
    try t.expect(Which.base.warning() == null and Which.turbo.warning() != null and Which.of("x").warning() != null);
}
