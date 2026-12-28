//! What a run on VoxCPM2 needs around the networks that learn: recordings as
//! latents and latents as sound (audiovae.pth), and texts as tokens, from
//! `src/sound`, exactly as they work when the model speaks. As
//! train_speech_coder.sig for Chatterbox.
const std = @import("std");
const sound = @import("sound_gen");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const recording = @import("train_speech_coder.sig").Coder.recording;
const files = train.files;
const flow = train.speech_flow;
const gen = sound.gen;
const vae = sound.coder;
const speaker = sound.speaker;
const cards = sound.cards;

/// Of a recording, with its silence.
const max_seconds = 60;
const max_letters = 4096;
/// Left to the desktop.
const spare = 300 << 20;
/// Changes when the same recording gives other latents than before.
const way = 1;

comptime {
    // Both sides speak of the same model.
    std.debug.assert(flow.latents == vae.latents and flow.frame == sound.voice.frame_values);
    std.debug.assert(flow.per_minute * speaker.frame_in == 60 * vae.rate_in);
}

const Static = struct {
    var card: gen.device.Card = undefined;
    var device: gen.device.Device = undefined;
    var hand: cards.Sound = undefined;
    var parts: sound.pth.File = undefined;
    var coder: vae.Coder = undefined;
    var tokens: sound.tokens.Tokenizer = undefined;
    var ids: [max_letters]u32 = undefined;
    var room: [max_letters * 4]u32 = undefined;
    var text: [16 << 10]u8 = undefined;
    var samples: [max_seconds * vae.rate_in + speaker.frame_in]f32 = undefined;
    var out: [train.speech_flow_run.sample_frames * speaker.frame_out]f32 = undefined;
};

pub const Coder = struct {
    pub const rate = vae.rate_out;
    mark: u64 = 0,
    pool: *Pool = undefined,
    on_processor: bool = false,
    letters_file: files.Map = .{},
    sound_file: files.Map = .{},
    awake: bool = false,
    with_card: bool = false,
    memory: ?[]align(4096) u8 = null,

    /// After error.WrongModel `gen.weights` has the file and what is wrong
    /// with it.
    pub fn open(c: *Coder, pool: *Pool, f: *const train.speech_flow_run.Files, on_processor: bool) !void {
        c.* = .{ .pool = pool, .on_processor = on_processor };
        errdefer c.close();
        c.letters_file = try .open(f.letters);
        c.sound_file = try .open(f.sound);
        gen.weights.file_name = std.fs.path.basename(f.letters);
        Static.tokens.open(c.letters_file.bytes) catch |e| return gen.weights.wrong("{t}", .{e});
        gen.weights.file_name = std.fs.path.basename(f.sound);
        Static.parts.open(c.sound_file.bytes) catch |e| return gen.weights.wrong("{t}", .{e});
        // Size and some places: enough to tell files of models apart.
        const bytes = c.sound_file.bytes;
        var h: std.hash.Wyhash = .init(way + bytes.len);
        const piece = 64 << 10;
        for (0..32) |i| {
            const from = (bytes.len -| piece) / 31 * i;
            h.update(bytes[from..@min(bytes.len, from + piece)]);
        }
        // What the ear makes of them hangs on the model.
        var map = try files.Map.open(f.model);
        defer map.close();
        h.update(map.bytes[map.bytes.len -| piece..]);
        c.mark = h.final();
    }
    pub fn close(c: *Coder) void {
        c.sleep();
        c.letters_file.close();
        c.sound_file.close();
    }
    fn sleep(c: *Coder) void {
        if (c.awake) {
            Static.hand.close();
            Static.device.close();
        }
        c.awake = false;
        if (c.with_card) Static.card.close();
        c.with_card = false;
        if (c.memory) |m| gen.System.give(m);
        c.memory = null;
    }
    fn wake(c: *Coder) !void {
        if (c.awake) return;
        errdefer c.sleep();
        if (!c.on_processor) {
            if (Static.card.open()) |_| {
                c.with_card = true;
            } else |e| switch (e) {
                error.NoDriver, error.NoCard, error.TooOld => {},
                else => |x| return x,
            }
        }
        // Counted by going through the same steps without a file.
        var dry: gen.device.Device = .{ .pool = c.pool, .base = 4096, .size = 1 << 50 };
        const counted: cards.Sound = .{ .d = &dry };
        Static.coder = .{};
        try Static.coder.load(&counted, null, true);
        const need = dry.used + vae.Coder.bytes(vae.piece) + (4 << 20);
        if (c.with_card) {
            if ((try Static.card.memory()).free < need + spare) return error.OutOfMemory;
            Static.device = try .onCard(c.pool, &Static.card, need);
        } else {
            c.memory = try gen.System.take(std.mem.alignForward(usize, @intCast(need), 4096));
            Static.device = .onProcessor(c.pool, c.memory.?);
        }
        {
            errdefer Static.device.close();
            try Static.hand.open(&Static.device);
        }
        c.awake = true;
        gen.weights.file_name = "audiovae.pth";
        Static.coder = .{};
        try Static.coder.load(&Static.hand, &Static.parts, false);
    }

    /// The tokens of a text, as `Speaker.say` makes them. The model finds the
    /// language itself.
    pub fn letters(_: *Coder, text: []const u8, _: []const u8, out: []u32) ![]const u32 {
        const line = sound.text.line("", text, &Static.text) orelse return error.LongText;
        const got = Static.tokens.encode(line, &Static.ids, &Static.room) catch |e| return switch (e) {
            error.TooLong => error.LongText,
            error.NotText => error.NotText,
        };
        if (got.len == 0) return error.NoText;
        if (got.len > out.len) return error.LongText;
        @memcpy(out[0..got.len], got);
        return out[0..got.len];
    }

    /// The frames of a recording without the silence at its ends; the last
    /// one is filled with silence.
    pub fn hear(c: *Coder, path: []const u8, out: []f32) ![]const f32 {
        var map = try files.Map.open(path);
        defer map.close();
        const all = try recording(map.bytes, vae.rate_in, Static.samples[0 .. max_seconds * vae.rate_in]);
        if (all.len == 0) return error.Silent;
        if (all.len < vae.rate_in) return error.TooShort;
        const n = (all.len + speaker.frame_in - 1) / speaker.frame_in;
        if (n * flow.frame > out.len) return error.TooLong;
        try c.wake();
        const whole = Static.samples[0 .. n * speaker.frame_in];
        // (what is left after the silence at the start lies further on)
        std.mem.copyForwards(f32, whole[0..all.len], all);
        @memset(whole[all.len..], 0);
        const s = &Static.hand;
        try Static.coder.listen(s);
        const some = vae.piece * vae.hop_in;
        var at: usize = 0;
        while (at < whole.len) : (at += some) {
            const end: usize = @min(whole.len, at + some);
            try Static.coder.encode(s, whole[at..end], out[at / vae.hop_in * vae.latents .. end / vae.hop_in * vae.latents]);
            try Static.device.breathe();
        }
        return out[0 .. n * flow.frame];
    }
    /// Frames as sound.
    pub fn speak(c: *Coder, frames: []const f32) ![]const f32 {
        const n = frames.len / vae.latents * vae.hop_out;
        std.debug.assert(n <= Static.out.len);
        c.wake() catch |e| {
            if (e != error.OutOfMemory or c.on_processor) return e;
            // The networks that learn have the card.
            c.on_processor = true;
            try c.wake();
        };
        const s = &Static.hand;
        try Static.coder.speak(s);
        const some = vae.piece * vae.latents;
        var at: usize = 0;
        while (at < frames.len) : (at += some) {
            const end: usize = @min(frames.len, at + some);
            try Static.coder.decode(s, frames[at..end], Static.out[at / vae.latents * vae.hop_out .. end / vae.latents * vae.hop_out]);
            try Static.device.breathe();
        }
        return Static.out[0..n];
    }
};
