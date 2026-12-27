//! The whole way from words to sound: files, memory, voices, pieces of a
//! text, and what to do when a piece goes wrong.
const std = @import("std");
const gen = @import("image_gen");
const json = @import("json_pull");
const cards = @import("cards.sig");
const network = @import("network.sig");
const coder = @import("coder.sig");
const pth = @import("pth.sig");
const Tokenizer = @import("tokens.sig").Tokenizer;
const text = @import("text.sig");
const Lora = @import("lora.sig").Lora;
const brain = @import("brain.sig");
pub const voice = @import("voice.sig");
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;

pub const Error = network.Error || error{ BadTokenizer, TooMany, NotTorch, Refused, NotText, TooLong };

pub const rate = coder.rate_out;
const frame_values = voice.frame_values;
/// Samples of a frame, read and made.
pub const frame_in = voice.rows * coder.hop_in;
pub const frame_out = voice.rows * coder.hop_out;
pub const frames_per_second = 6.25;
/// Of a voice's recording so much is used.
pub const max_reference = 30 * coder.rate_in / frame_in + 1;
/// A piece ends here at the latest, whatever the model says.
pub const max_frames = 1024;
/// More frames than this for a word's token means that the model lost its way
/// (VoxCPM, Apache-2.0: retry_badcase_ratio_threshold).
const usual_frames = 6;
const tries = 3;
/// Decoded before the first new frame, so that it goes on smoothly.
const context_frames = 3;
/// Marks of the model, from its tokenizer_config.json.
const audio_start = 101;
const reference_start = 103;
const reference_end = 104;
/// Numbers of the model that are read at the start: all but the words' table.
const all_values = 2_139_600_000;
/// Memory of the card that is left to others.
pub const spare = 200 << 20;

pub const Files = struct { tokenizer: []const u8, config: []const u8, model: []const u8, coder: []const u8 };
pub const Way = enum { automatic, sixteen, eight };

/// Asks whether to go on; told how far it is.
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, done: u64, total: u64) error{Cancelled}!void,
};

/// How the voice is to be.
pub const Manner = struct {
    /// A description, or how to speak.
    style: []const u8 = "",
    /// Frames of a recording: its colour is taken.
    colour: []const f32 = &.{},
    /// Frames of a recording and its words: the piece goes on from there.
    said: []const f32 = &.{},
    words: []const u8 = "",
};
pub const Wish = struct {
    seed: u64 = 0,
    steps: usize = 10,
    guidance: f32 = 2,
    /// How strong the noise is that a frame is made of.
    temperature: f32 = 1,
    /// Frames at most; 0: as many as the text needs.
    most: u64 = 0,
};
pub const Said = struct {
    /// [frame][values], until the next piece.
    frames: []const f32,
    /// The model said itself that the text ends there.
    sure: bool,
    /// It was stopped by `Wish.most`.
    cut: bool,
    seed: u64,
};

pub const Speaker = struct {
    device: Device = undefined,
    sound: cards.Sound = undefined,
    model: voice.Voice = .{},
    coder: coder.Coder = .{},
    tokenizer: Tokenizer = undefined,
    file: network.File = .{},
    parts: pth.File = undefined,
    lora: Lora = .{},
    factors: [network.lanes / 2]f32 = undefined,
    eight: bool = false,
    /// Bytes of the device it takes, and the matrices of these.
    whole: u64 = 0,
    kept: u64 = 0,
    ids: [voice.max_read]u32 = undefined,
    room: [voice.max_read * 4]u32 = undefined,
    line: [64 << 10]u8 = undefined,
    frames: [max_frames * frame_values]f32 = undefined,
    samples: [max_reference * frame_in]f32 = undefined,

    const Need = struct { kept: u64, whole: u64 };
    /// The device's memory for the model and its work.
    pub fn need(self: *Speaker, pool: *Pool, eight: bool) Need {
        // Counted by going through the same steps without a file.
        var d: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        const s: cards.Sound = .{ .d = &d };
        var l: network.Loader = .{ .s = &s, .file = &self.file, .count = true };
        const factors: [network.lanes / 2]f32 = @splat(1);
        self.model.load(&l, eight, voice.max_places, &factors) catch unreachable;
        self.coder.load(&s, null, true) catch unreachable;
        const work = @max(self.model.bytes(voice.max_read), network.Loader.room, coder.Coder.bytes(coder.piece));
        return .{ .kept = d.used, .whole = d.used + work + (4 << 20) };
    }

    /// Checks the files and takes the memory; `load` does the long part.
    /// `memory`: for the processor. OutOfMemory: `whole` says what it needs.
    pub fn open(self: *Speaker, files: Files, pool: *Pool, card: ?*Card, memory: []align(4096) u8, eight: bool) Error!void {
        // (the LoRA files are opened before and stay)
        self.eight = eight;
        const n = self.need(pool, eight);
        self.whole = n.whole;
        self.kept = n.kept;
        gen.weights.file_name = "tokenizer.json";
        try self.tokenizer.open(files.tokenizer);
        gen.weights.file_name = "config.json";
        const factors = try factorsOf(files.config);
        gen.weights.file_name = "audiovae.pth";
        try self.parts.open(files.coder);
        gen.weights.file_name = "model.safetensors";
        try self.file.open(files.model);
        self.device = if (card) |c| try .onCard(pool, c, self.whole) else blk: {
            if (memory.len < self.whole) return error.OutOfMemory;
            break :blk .onProcessor(pool, memory);
        };
        errdefer self.device.close();
        try self.sound.open(&self.device);
        self.factors = factors;
    }
    pub fn load(self: *Speaker, watch: Watch) Error!void {
        const Told = struct {
            watch: Watch,
            fn say(raw: *anyopaque, values: u64) error{Cancelled}!void {
                const t: *@This() = @ptrCast(@alignCast(raw));
                try t.watch.say(t.watch.context, @min(values, all_values), all_values);
            }
        };
        var told: Told = .{ .watch = watch };
        gen.weights.file_name = "audiovae.pth";
        // First, as it is quick and tells soon whether the file is whole.
        try self.coder.load(&self.sound, &self.parts, false);
        gen.weights.file_name = "model.safetensors";
        var l: network.Loader = .{ .s = &self.sound, .file = &self.file, .lora = if (self.lora.n == 0) null else &self.lora, .context = &told, .say = &Told.say };
        try self.model.load(&l, self.eight, voice.max_places, &self.factors);
    }
    pub fn close(self: *Speaker) void {
        self.sound.close();
        self.device.close();
    }

    /// "short_factor" of the language model, which the turns are divided by.
    fn factorsOf(config: []const u8) Error![network.lanes / 2]f32 {
        var out: [network.lanes / 2]f32 = undefined;
        const wrong = gen.weights.wrong;
        var r = json.Reader.init(config);
        if (r.next().kind != .begin_object) return wrong("no object", .{});
        for ([_][]const u8{ "lm_config", "rope_scaling" }) |name| {
            const inside = r.findKey(name) orelse return wrong("no {s}", .{name});
            if (inside.kind != .begin_object) return wrong("no {s}", .{name});
        }
        const list = r.findKey("short_factor") orelse return wrong("no short_factor", .{});
        if (list.kind != .begin_array) return wrong("no short_factor", .{});
        for (&out) |*x| {
            const v = r.next();
            if (v.kind != .number) return wrong("too few factors", .{});
            x.* = std.fmt.parseFloat(f32, r.str(v)) catch return wrong("a factor", .{});
            if (!(x.* > 0.1 and x.* < 1000)) return wrong("a factor", .{});
        }
        return out;
    }

    // ── Recordings ──────────────────────────────────────────────────────

    /// Frames of latents of a sound at 16 kHz from any source with
    /// `read(start, out)`. Silence fills the last frame, in front if the
    /// words go on after it, otherwise behind.
    pub fn listen(self: *Speaker, source: anytype, there: usize, before: bool, out: []f32) Error![]f32 {
        const used: usize = @min(there, self.samples.len);
        const whole = std.mem.alignForward(usize, used, frame_in);
        const gap = if (before) whole - used else 0;
        const all = self.samples[0..whole];
        @memset(all, 0);
        source.read(0, all[gap..][0..used]);
        const n = whole / frame_in;
        const rows = out[0 .. n * frame_values];
        try self.coder.listen(&self.sound);
        const some = coder.piece * coder.hop_in;
        var at: usize = 0;
        while (at < whole) : (at += some) {
            const end = @min(whole, at + some);
            try self.coder.encode(&self.sound, all[at..end], rows[at / coder.hop_in * coder.latents .. end / coder.hop_in * coder.latents]);
            try self.device.breathe();
        }
        return rows;
    }

    /// Frames as sound: [frame_out] samples each. `before` is what they go
    /// on from, not heard itself.
    pub fn play(self: *Speaker, before: []const f32, frames: []const f32, out: []f32) Error![]f32 {
        const Static = struct {
            var piece: [coder.piece * coder.hop_out]f32 = undefined;
        };
        try self.coder.speak(&self.sound);
        const lead: usize = @min(before.len / frame_values, context_frames);
        if (lead != 0) try self.coder.decode(&self.sound, before[before.len - lead * frame_values ..], Static.piece[0 .. lead * frame_out]);
        const some = coder.piece * coder.latents;
        var at: usize = 0;
        while (at < frames.len) : (at += some) {
            const end = @min(frames.len, at + some);
            try self.coder.decode(&self.sound, frames[at..end], out[at / coder.latents * coder.hop_out .. end / coder.latents * coder.hop_out]);
            try self.device.breathe();
        }
        return out[0 .. frames.len / coder.latents * coder.hop_out];
    }

    // ── Words ───────────────────────────────────────────────────────────

    pub fn count(self: *Speaker, words: []const u8) Error!usize {
        return (try self.tokenizer.encode(words, &self.ids, &self.room)).len;
    }

    /// Speaks a piece of text. The frames stay until the next piece.
    pub fn say(self: *Speaker, words: []const u8, how: Manner, wish: Wish, watch: Watch) Error!Said {
        const m = &self.model;
        const target = try self.count(text.line("", words, &self.line) orelse return error.TooLong);
        if (target == 0) return error.NotText;
        // The words of a recording come first; a style has no place then.
        const going_on = how.said.len != 0;
        const first = (if (going_on) text.line("", how.words, &self.line) else text.line(how.style, words, &self.line)) orelse return error.TooLong;
        var used = first.len;
        if (going_on) {
            const rest = text.line("", words, self.line[used + 1 ..]) orelse return error.TooLong;
            // A blank between them, except where the writing has none.
            if (first.len != 0 and first[first.len - 1] < 0x80) {
                self.line[used] = ' ';
                used += 1 + rest.len;
            } else {
                std.mem.copyForwards(u8, self.line[used..][0..rest.len], rest);
                used += rest.len;
            }
        }
        const got = try self.tokenizer.encode(self.line[0..used], self.ids[2 .. self.ids.len - 1], &self.room);
        var n: usize = 0;
        var parts: [5]voice.Part = undefined;
        if (how.colour.len != 0) {
            self.ids[0] = reference_start;
            self.ids[1] = reference_end;
            parts[0] = .{ .words = self.ids[0..1] };
            parts[1] = .{ .sound = how.colour };
            // (the mark and the text's tokens lie side by side)
            n = 2;
        }
        const end = got.len + 2;
        self.ids[end] = audio_start;
        parts[n] = .{ .words = self.ids[if (n == 0) 2 else 1 .. end + 1] };
        n += 1;
        if (going_on) {
            parts[n] = .{ .sound = how.said };
            n += 1;
        }
        const read = end + (how.colour.len + how.said.len) / frame_values;
        if (read > voice.max_read) return error.TooLong;

        try m.prepare(wish.steps);
        const natural = target * usual_frames + 10;
        var limit: usize = @min(natural, max_frames, voice.max_places - read - 1);
        const cuts = wish.most != 0 and wish.most < limit;
        if (cuts) limit = @intCast(wish.most);
        var seed = wish.seed;
        var turn: usize = 0;
        while (true) : (turn += 1) {
            try m.read(parts[0..n]);
            var made: usize = 0;
            var sure = false;
            while (made < limit) {
                var noise: [frame_values]f32 = undefined;
                noiseOf(seed, made, &noise);
                for (&noise) |*x| x.* *= wish.temperature;
                const ends = try m.paint(&noise, wish.guidance, self.frames[made * frame_values ..][0..frame_values]);
                made += 1;
                try watch.say(watch.context, made, limit);
                try self.device.breathe();
                // (never within the first ones)
                if (ends and made > 3) {
                    sure = true;
                    break;
                }
                if (made < limit) try m.follow();
            }
            if (sure or cuts or turn + 1 == tries) return .{ .frames = self.frames[0 .. made * frame_values], .sure = sure, .cut = cuts and !sure, .seed = seed };
            seed +%= 1;
        }
    }
    /// Each frame has its own noise, whatever came before it.
    fn noiseOf(seed: u64, frame: usize, out: *[frame_values]f32) void {
        gen.schedule.noise(std.hash.Wyhash.hash(seed, std.mem.asBytes(&@as(u64, frame))), out);
    }
};
