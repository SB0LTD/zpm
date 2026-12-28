//! A clip from beginning to end: words, a first picture, noise, steps,
//! pictures. The caller asks for each step, as with image_gen/pipeline.sig.
//!
//! With VACE's files (transformer.sig) a clip also follows a film, or shows
//! what is on some pictures. As Wan's own wan_vace.py does it: everything in
//! the clip is to be made, so what stays of the film is an even grey, and the
//! pictures lie in front of the clip as frames of their own, which are made
//! along with it and thrown away.
//!
//! With UniVerse-1's files it makes the sound along with the clip (joint.sig):
//! both rows have a noise, a schedule and a solver of their own.
const std = @import("std");
const gen = @import("image_gen");
const files_ = @import("files.sig");
const text = @import("text.sig");
const transformer = @import("transformer.sig");
const vae = @import("vae.sig");
const schedule = @import("schedule.sig");
const lora = @import("lora.sig");
const joint = @import("joint.sig");
const lyrics = @import("lyrics.sig");
const sound = @import("sound.sig");
const convert = @import("convert.sig");
const plain_layers = gen.plain;
const Cache = gen.step_cache.Cache;
const device = gen.device;
const weights = gen.weights;
const Device = device.Device;
const Transformer = transformer.Transformer;
pub const Error = files_.Error;

pub const min_side = 128;
pub const max_side = 1280;
pub const max_pixels = vae.Vae.max_pixels;
/// Five seconds at 24 pictures a second, and the first picture.
const usual_frames = 121;
/// Five seconds of the model that makes sound, at 25.
pub const max_frames = 125;
pub const max_steps = 50;
/// Pictures of what things look like. Each takes as much work as four
/// pictures of the clip.
pub const max_looks = 3;
const max_latent_frames = 1 + (max_frames - 1) / vae.pictures;
const usual_latent_frames = 1 + (usual_frames - 1) / vae.pictures;
/// Of Wan 2.2. The older coder has four times the places, but a quarter of
/// the channels, and VACE's clips have fewer than half the pixels.
const max_values = max_latent_frames * (max_pixels / (16 * 16)) * vae.max_deep;
/// The largest clip of VACE, in tokens.
const largest_guided: transformer.Shape = .{ .frames = usual_latent_frames + max_looks, .high = 30, .wide = 52 };
comptime {
    std.debug.assert(largest_guided.places() * 2 * transformer.guide_latents <= max_values);
}
const max_text_values = text.max_tokens * text.max_width;

/// Pictures a clip may begin with: the first one, or five to go on from.
pub const max_given = 5;
const max_given_latents = 1 + (max_given - 1) / vae.pictures;
pub const max_loras = lora.max_files;

/// Left free on the card, as the screen may hang on it, too.
pub const spare = 400 << 20;

pub const Keep = enum { all, none };

pub const Files = struct {
    transformer: []const u8,
    text: []const u8,
    pieces: []const u8,
    vae: []const u8,
    config: []const u8,
    /// Changes that make a few steps enough (FastWan).
    few: ?[]const u8 = null,
    /// Only for a model that makes sound: UMT5 as ACE-Step has it (base, a
    /// safetensors file), and the two halves of the sound's decoder.
    listener: ?[]const u8 = null,
    coder: ?[]const u8 = null,
    voice: ?[]const u8 = null,
    /// `hearing_bytes` of main memory for it.
    hearing: []align(4096) u8 = &.{},
    /// More memory may be asked for than is free: Windows lends the card main
    /// memory then, which is far slower.
    beyond: bool = false,
};

pub const Wish = struct {
    wide: u32,
    high: u32,
    /// 1 + 4 n
    frames: u32,
    steps: u32,
    /// 1: without. Otherwise `read` was called for what to leave out, too.
    guidance: f32 = 1,
    /// Noise is spent earlier or later; only for the full model.
    shift: f32 = 5,
    seed: u64 = 0,
    /// The pictures it begins with, -1 to 1, [picture][high][wide][3].
    source: ?[]const f32 = null,
    /// 1, or 5: then the clip goes on from them. Wan's own code gives one;
    /// ComfyUI's Wan22ImageToVideoLatent gives any number the same way.
    given: u32 = 1,
    /// Layers are left out when a step says nearly the same as the last:
    /// 0 never. Only with `cacheBytes` of `cache`.
    step_cache: f32 = 0,
    cache: []align(4096) u8 = &.{},

    // Only for VACE.
    /// What the clip follows: `frames` pictures of its size as bytes, white
    /// lines on black or another control picture. Null: nothing.
    film: ?[]const u8 = null,
    /// Pictures of its size one after the other, at most `max_looks`: what
    /// is on them is to be in the clip.
    looks: []const u8 = &.{},
    /// How closely both are followed; 1: as taught.
    hold: f32 = 1,
    looked: ?Looked = null,

    // Only for a model that makes sound; `listen` was called before.
    /// How closely the sound follows what was said about it; 1: one pass
    /// less, if `guidance` is 1, too.
    sound_guidance: f32 = 5,
    /// As `shift`, for the sound.
    sound_shift: f32 = 15,

    /// Told the pictures of the film that were looked at, and how many there
    /// are in all.
    pub const Looked = struct {
        context: ?*anyopaque,
        done: *const fn (?*anyopaque, pictures: usize, all: usize) void,
    };
    /// Whether every step looks twice: once without what was asked for.
    pub fn twice(w: *const Wish, hears: bool) bool {
        return w.guidance != 1 or (hears and w.sound_guidance != 1);
    }
    fn lookCount(w: *const Wish) usize {
        return w.looks.len / (@as(usize, w.wide) * w.high * 3);
    }
};

/// Both sides are multiples of `grid`: 32 for Wan 2.2, 16 for 2.1.
pub fn sizeFits(wide: u32, high: u32, grid: u32) bool {
    return wide % grid == 0 and high % grid == 0 and wide >= min_side and high >= min_side and wide <= max_side and high <= max_side and @as(u64, wide) * high <= max_pixels;
}
/// Main memory for `Wish.cache`.
pub fn cacheBytes(self: *const Pipeline, wish: *const Wish) usize {
    const tokens = self.shapeOf(wish).tokens();
    const passes: usize = if (wish.twice(self.model.hears)) 2 else 1;
    return passes * Cache.floats(tokens * self.model.width) * 4;
}
/// Main memory for `Files.hearing`: what a clip listens to in every layer, and
/// work; when the clip is done the sound is made in it.
pub const hearing_bytes = @max(sound.memory_bytes, (512 << 20) + joint.Tower.work_bytes);
/// Samples in a second, and for one frame of latents, of the sound.
pub const sound_rate = sound.rate;

/// The pictures of a clip nearest to `seconds`, as many as the model can make.
pub fn framesFor(seconds: f64, rate: f64) u32 {
    const turns: u32 = @intFromFloat(@round(seconds * rate / vae.pictures));
    return 1 + vae.pictures * turns;
}

pub const Pipeline = struct {
    d: Device = undefined,
    encoder: text.Encoder = .{},
    changes: files_.Changes = .{},
    few: bool = false,
    model: Transformer = .{},
    vae: vae.Vae = .{},
    how: Keep = .all,
    changed: lora.Set = .{},
    caches: [2]Cache = .{ .{}, .{} },
    /// What the last refusal for memory would have needed of the card.
    needed: u64 = 0,

    // On the device.
    words: [2]u64 = .{ 0, 0 },
    /// Where work starts.
    work: u64 = 0,

    /// What to show, and what to leave out, as the text encoder read them.
    said: [2]Said = .{ .{}, .{} },

    wish: Wish = .{ .wide = 0, .high = 0, .frames = 1, .steps = 1 },
    shape: transformer.Shape = .{ .frames = 0, .high = 0, .wide = 0 },
    levels: schedule.Levels = .{},
    solver: schedule.UniPc = undefined,
    now: transformer.Time = .{},
    still: transformer.Time = .{},
    /// [frame][y][x][channel]
    x: [max_values]f32 = undefined,
    way: [max_values]f32 = undefined,
    other: [max_values]f32 = undefined,
    last: [max_values]f32 = undefined,
    seen: [2][max_values]f32 = undefined,
    source: [max_given_latents * (max_values / max_latent_frames)]f32 = undefined,
    /// [frame][y][x][32]; see Transformer.Guide.
    guide: [max_values]f32 = undefined,
    /// Latents of an even grey for the size of `grey_shape`, which every clip
    /// of VACE wants: they take as long as those of a film. A shorter clip's
    /// are the beginning of a longer one's, as nothing looks ahead.
    grey: [max_values / 2]f32 = undefined,
    grey_shape: transformer.Shape = .{ .frames = 0, .high = 0, .wide = 0 },

    tower: joint.Tower = .{},
    listener: text.Encoder = .{},
    listener_names: [16 << 10]u8 = undefined,
    listener_index: weights.SafetensorsOf(400) = .{},
    voice: sound.Voice = .{},
    pieces: lyrics.Pieces = .{},
    hear: Hear = .{},

    /// The sound of a clip while it is made.
    const Hear = struct {
        worker: plain_layers.Worker = undefined,
        /// What is heard around, as the listener read it, and what is said.
        about: [joint.max_about * 1024]f32 = undefined,
        about_count: usize = 0,
        said: [lyrics.max_pieces]u32 = undefined,
        said_count: usize = 0,
        passes: [2]joint.Pass = .{ .{}, .{ .alone = true } },
        /// Memory of `passes`; work starts behind it.
        mark: usize = 0,
        now: joint.Time = .{},
        levels: schedule.Levels = .{},
        solver: schedule.UniPc = undefined,
        x: Row = undefined,
        way: Row = undefined,
        other: Row = undefined,
        last: Row = undefined,
        seen: [2]Row = undefined,

        const Row = [max_latent_frames * sound.values]f32;
    };

    const Said = struct {
        ids: [text.max_tokens]u32 = undefined,
        /// 0: nothing was read.
        count: usize = 0,
        encoded: [max_text_values]f32 = undefined,
        /// It is on the device, made ready for the transformer.
        there: bool = false,
    };

    /// Looks at the files and takes the card's memory; `load` does the rest.
    pub fn open(self: *Pipeline, files: Files, pool: anytype, card: ?*device.Card, memory: []align(4096) u8, how: Keep) Error!void {
        for (&self.said) |*s| {
            s.count = 0;
            s.there = false;
        }
        self.now.t = std.math.nan(f32);
        self.still.t = std.math.nan(f32);
        self.grey_shape = .{ .frames = 0, .high = 0, .wide = 0 };
        self.how = how;
        self.few = files.few != null;
        weights.file_name = "fast.safetensors";
        if (files.few) |f| try self.changes.open(f);
        weights.file_name = "transformer.gguf";
        try self.model.open(files.transformer, if (self.few) &self.changes else null);
        weights.file_name = "text_encoder.gguf";
        try self.encoder.open(files.text);
        if (self.encoder.width != self.model.text_width) return weights.wrong("it reads {d} numbers a word, and the transformer wants {d}", .{ self.encoder.width, self.model.text_width });
        weights.file_name = "spiece.model";
        try self.encoder.openPieces(files.pieces);
        weights.file_name = "vae.safetensors";
        try self.vae.open(files.vae, files.config);
        if (self.model.hears) try self.openHearing(files, pool);
        if (self.vae.deep != self.model.deep) {
            weights.file_name = "vae.safetensors";
            return weights.wrong("it makes {d} channels, and the transformer wants {d}", .{ self.vae.deep, self.model.deep });
        }
        if (card) |c| {
            const free = (try c.memory()).free;
            self.needed = spare + (1 << 30);
            if (free < self.needed and !files.beyond) return error.OutOfMemory;
            // `run` is not called with this one: it only counts.
            var count: Device = .{ .card = c, .pool = pool };
            const guided = self.model.guides != 0;
            // Wan 2.1: half as many pixels, but a finer grid.
            const older = self.grid() == 16;
            const largest: transformer.Shape = if (guided) largest_guided else if (older) .{ .frames = max_latent_frames, .high = 30, .wide = 52 } else .{ .frames = usual_latent_frames, .high = 22, .wide = 40 };
            const stays: u64 = if (older) 288 << 20 else 128 << 20;
            const model = (if (how == .all) self.model.matrixBytes() else 0) + stays + self.model.stepBytes(&count, largest);
            const high = largest.high * 2;
            const wide = largest.wide * 2;
            var pixels = try self.vae.decodeBytes(&count, if (older and !guided) max_latent_frames else usual_latent_frames, high, wide);
            if (guided) pixels = @max(pixels, try self.vae.encodeBytes(&count, usual_frames, high, wide));
            const all = @max(model, pixels + self.vae.bytes + stays);
            const got = std.mem.alignBackward(u64, if (files.beyond) all else @min(free - spare, all), 256);
            errdefer self.needed = got + spare;
            self.d = try .onCard(pool, c, got);
        } else self.d = .onProcessor(pool, memory);
        errdefer self.d.close();
        for (&self.words) |*w| w.* = try self.d.take(self.model.promptBytes(&self.d));
        weights.file_name = "transformer.gguf";
        try self.model.place(&self.d);
        self.work = self.d.used;
    }
    pub fn close(self: *Pipeline) void {
        self.d.close();
    }

    /// What only a model that makes sound has.
    fn openHearing(self: *Pipeline, given: Files, pool: anytype) Error!void {
        weights.file_name = "transformer.gguf";
        try self.tower.open(&self.model.file);
        weights.file_name = "listener.safetensors";
        try self.listener_index.open(given.listener orelse return weights.wrong("this model makes sound, too, and needs the file that reads what is heard", .{}));
        try self.listener.file.openOther(&self.listener_index.index, &self.listener_names, convert.umt5Name);
        try self.listener.opened();
        if (self.listener.width != self.tower.about_width or self.listener.width > 1024) return weights.wrong("it reads {d} numbers a word, and the transformer wants {d}", .{ self.listener.width, self.tower.about_width });
        weights.file_name = "spiece.model";
        try self.listener.openPieces(given.pieces);
        try self.voice.open(given.coder orelse return weights.wrong("this model makes sound, too, and needs the sound's coder", .{}), given.voice orelse return weights.wrong("this model makes sound, too, and needs the sound's voice", .{}));
        self.pieces.open();
        std.debug.assert(given.hearing.len >= hearing_bytes);
        self.hear.worker = .{ .pool = pool, .memory = given.hearing, .watch = .{ .context = self, .ask = &stopped } };
        self.hear.about_count = 0;
        self.hear.now.t = std.math.nan(f32);
        self.tower.soon();
    }
    fn stopped(raw: ?*anyopaque, _: u32) bool {
        const self: *const Pipeline = @ptrCast(@alignCast(raw.?));
        return self.d.stop.now();
    }

    /// Reads what is heard in the clip, and what is said there in the
    /// language `spoken`. Only for a model that makes sound. Not `none`: the
    /// words can not be used, see lyrics.Trouble.
    pub fn listen(self: *Pipeline, sounds: []const u8, spoken: *const lyrics.Language, speech: []const u8) Error!lyrics.Trouble {
        const h = &self.hear;
        const got = self.pieces.encode(spoken, speech, &h.said);
        if (got.trouble != .none) return got.trouble;
        h.said_count = got.ids.len;
        // As the reference: these words mean that there is nothing to hear.
        const nothing = for ([_][]const u8{ "no ambient", "none" }) |s| {
            if (std.ascii.findIgnoreCase(sounds, s) != null) break true;
        } else false;
        var ids: [text.max_tokens]u32 = undefined;
        const s = self.listener.split(if (nothing) "" else sounds, &ids);
        const n: usize = @min(s.ids.len, joint.max_about);
        // The end is marked, also of what was cut off.
        ids[n - 1] = s.ids[s.ids.len - 1];
        weights.file_name = "listener.safetensors";
        h.about_count = 0;
        try self.clear(self.listener.need(&self.d));
        const out = h.about[0 .. n * self.listener.width];
        try self.listener.encode(&self.d, ids[0..n], out);
        self.d.used = self.work;
        for (out) |v| if (!std.math.isFinite(v)) return error.Card;
        h.about_count = n;
        return .none;
    }

    /// Frames of the sound's latents: as many as the film has.
    fn hearBegin(self: *Pipeline, wish: *const Wish) Error!void {
        const h = &self.hear;
        std.debug.assert(h.about_count != 0 and wish.source != null and wish.given == 1);
        const w = &h.worker;
        w.used = 0;
        weights.file_name = "transformer.gguf";
        const floats = self.tower.passFloats(h.about_count + h.said_count);
        const passes: usize = if (wish.twice(true)) 2 else 1;
        for (h.passes[0..passes]) |*p| {
            p.offered = try w.take(floats);
            p.given = try w.take(floats);
        }
        h.mark = w.used;
        for (h.passes[0..passes]) |*p| try self.tower.ready(w, h.about[0 .. h.about_count * self.listener.width], h.said[0..h.said_count], p);
        const n = self.shape.frames * sound.values;
        h.levels = .twice(wish.steps, wish.sound_shift);
        h.solver = .{ .levels = h.levels, .last = h.last[0..n], .seen = .{ h.seen[0][0..n], h.seen[1][0..n] } };
        // Another noise than the film's.
        gen.schedule.noise(wish.seed +% 0x9e3779b97f4a7c15, h.x[0..n]);
    }

    /// Makes room for `bytes` of work, if need be where matrices were.
    fn clear(self: *Pipeline, bytes: u64) Error!void {
        self.d.used = self.work;
        if (self.d.size - self.work >= bytes) return;
        if (self.d.card == null or bytes > self.d.base + self.d.size - self.model.first) {
            self.needed = self.model.first - self.d.base + bytes + spare;
            return error.OutOfMemory;
        }
        self.d.used = std.mem.alignBackward(u64, self.d.size - bytes, 256);
        self.model.yield(&self.d, self.d.base + self.d.used);
    }
    fn room(self: *const Pipeline) u64 {
        return self.d.base + self.d.size - self.model.first;
    }

    /// Other LoRA files, or other strengths; none: the model as it is. `bad`:
    /// the file an error is about. First `opened`, then `change` with as many
    /// bytes as it said. After an error: `plain`.
    pub fn opened(self: *Pipeline, bytes: []const []const u8, beside: []const []const u8, strengths: []const f32, bad: *usize) lora.Error!u64 {
        lora.Set.off(&self.model);
        self.changed.open(&self.model, bytes, beside, strengths, bad) catch |err| {
            self.changed.count = 0;
            return err;
        };
        return self.changed.need(&self.model, self.d.operand);
    }
    pub fn change(self: *Pipeline, memory: []u8, bad: *usize) lora.Error!void {
        errdefer {
            lora.Set.off(&self.model);
            self.changed.count = 0;
        }
        try self.changed.put(&self.model, self.d.pool, self.d.operand, memory, bad);
        try self.renew();
    }
    /// The model as it is, without the user's files.
    pub fn plain(self: *Pipeline) Error!void {
        lora.Set.off(&self.model);
        self.changed.count = 0;
        try self.renew();
    }
    fn renew(self: *Pipeline) Error!void {
        // What was worked out with the old ones.
        self.now.t = std.math.nan(f32);
        self.still.t = std.math.nan(f32);
        for (&self.said) |*s| s.there = false;
        weights.file_name = "transformer.gguf";
        try self.clear(self.model.last.extra(&self.d) + (1 << 20));
        try self.model.last.unpackTo(&self.d, self.model.last_weight);
        try self.d.breathe();
        self.d.used = self.work;
    }

    pub const check_parts = 3;
    /// Looks through a third of the files for damage.
    pub fn check(self: *Pipeline, part: usize) Error!void {
        const pool = self.d.pool;
        switch (part) {
            0 => {
                weights.file_name = "text_encoder.gguf";
                try self.encoder.file.check(pool);
            },
            1 => {
                weights.file_name = "transformer.gguf";
                try self.model.file.check(pool);
            },
            2 => {
                weights.file_name = "vae.safetensors";
                try self.vae.file.check(pool);
                weights.file_name = "fast.safetensors";
                if (self.few) try self.changes.check(pool);
                if (self.model.hears) {
                    weights.file_name = "listener.safetensors";
                    try self.listener.file.check(pool);
                    weights.file_name = "coder.safetensors";
                    try self.voice.coder.check(pool);
                    weights.file_name = "voice.safetensors";
                    try self.voice.voice.check(pool);
                }
            },
            else => unreachable,
        }
        try self.d.breathe();
    }

    /// Reads what to show (0) or to leave out (1). True: it was too long,
    /// its end was left out. The same words again cost nothing.
    pub fn read(self: *Pipeline, which: u1, prompt: []const u8) Error!bool {
        const said = &self.said[which];
        var ids: [text.max_tokens]u32 = undefined;
        const s = self.encoder.split(prompt, &ids);
        if (said.count == s.ids.len and std.mem.eql(u32, said.ids[0..said.count], s.ids)) return s.cut;
        said.count = 0;
        said.there = false;
        weights.file_name = "text_encoder.gguf";
        try self.clear(self.encoder.need(&self.d));
        try self.encoder.encode(&self.d, s.ids, &said.encoded);
        for (said.encoded[0 .. s.ids.len * self.encoder.width]) |v| if (!std.math.isFinite(v)) return error.Card;
        @memcpy(said.ids[0..s.ids.len], s.ids);
        said.count = s.ids.len;
        return s.cut;
    }

    /// Starts a clip; `read` was called before. Then `load` until it has
    /// nothing more to do, then the steps.
    pub fn begin(self: *Pipeline, wish: Wish) Error!void {
        std.debug.assert(sizeFits(wish.wide, wish.high, self.grid()) and wish.frames % vae.pictures == 1 and wish.frames <= max_frames and wish.steps >= 1 and wish.steps <= max_steps and self.said[0].count != 0);
        std.debug.assert((wish.given == 1 or wish.given == max_given) and wish.frames > wish.given);
        std.debug.assert(if (self.model.guides != 0) wish.source == null and wish.lookCount() <= max_looks and self.shapeOf(&wish).tokens() <= largest_guided.tokens() else wish.film == null and wish.looks.len == 0);
        self.wish = wish;
        const s = self.shapeOf(&wish);
        self.shape = s;
        // As many blocks as this size leaves room for.
        self.model.kept = 0;
        const need = self.model.stepBytes(&self.d, s);
        const loaded = self.model.loaded;
        self.work = self.model.keep(&self.d, if (self.how == .all) self.model.together() else 0, need);
        std.debug.assert(self.d.card == null or self.model.loaded == @min(loaded, self.model.kept));
        self.d.used = self.work;
        if (self.d.size - self.work < need) {
            self.needed = self.work + need + spare;
            return error.OutOfMemory;
        }
        for (&self.caches, 0..) |*c, i| {
            const floats = Cache.floats(s.tokens() * self.model.width);
            const all = std.mem.bytesAsSlice(f32, wish.cache);
            c.* = .{ .limit = wish.step_cache };
            if (wish.step_cache > 0 and (i == 0 or wish.twice(self.model.hears))) c.memory = all[i * floats ..][0..floats];
        }

        const n = s.places() * self.model.deep;
        const one = n / s.frames;
        self.levels = if (self.few) .few(wish.steps) else if (self.model.hears) .twice(wish.steps, wish.shift) else .even(wish.steps, wish.shift);
        self.solver = .{ .levels = self.levels, .last = self.last[0..n], .seen = .{ self.seen[0][0..n], self.seen[1][0..n] } };
        gen.schedule.noise(wish.seed, self.x[0..n]);
        if (wish.source) |pixels| {
            weights.file_name = "vae.safetensors";
            const given = self.source[0 .. self.givenLatents() * one];
            const bytes = try self.vae.encodeBytes(&self.d, wish.given, s.high * 2, s.wide * 2);
            try self.clear(bytes);
            try self.vae.encode(&self.d, .{ .numbers = pixels }, wish.given, s.high * 2, s.wide * 2, bytes, .{}, given);
            for (given) |v| if (!std.math.isFinite(v)) return error.Card;
            @memcpy(self.x[0..given.len], given);
        }
        if (self.model.guides != 0) try self.look(&wish);
        if (self.model.hears) try self.hearBegin(&wish);
        weights.file_name = "transformer.gguf";
        for (self.words, &self.said, 0..) |to, *said, i| if (!said.there and (i == 0 or wish.twice(self.model.hears))) {
            const w: u64 = self.model.width;
            try self.clear(transformer.words * (self.model.text_width * 8 + w * 8) + 4 * w * (w + self.model.text_width) * 2 + self.model.text0.extra(&self.d) + self.model.text2.extra(&self.d) + (32 << 20));
            try self.model.prompt(&self.d, said.encoded[0 .. said.count * self.encoder.width], to);
            said.there = true;
        };
        self.d.used = self.work;
    }

    /// Both sides of a clip are multiples of this.
    pub fn grid(self: *const Pipeline) u32 {
        return @intCast(self.vae.factor * transformer.side);
    }
    fn shapeOf(self: *const Pipeline, wish: *const Wish) transformer.Shape {
        return .{ .frames = wish.lookCount() + 1 + (wish.frames - 1) / vae.pictures, .high = wish.high / self.grid(), .wide = wish.wide / self.grid() };
    }

    const Looking = struct {
        by: ?Wish.Looked,
        before: usize = 0,
        all: usize,

        fn told(raw: ?*anyopaque, pictures: usize) void {
            const l: *const Looking = @ptrCast(@alignCast(raw.?));
            if (l.by) |b| b.done(b.context, l.before + pictures, l.all);
        }
    };
    /// Latents of the film and of the pictures, as VACE reads them.
    fn look(self: *Pipeline, wish: *const Wish) Error!void {
        const s = self.shape;
        const deep = transformer.guide_latents;
        const picture = s.picture() * transformer.side * transformer.side;
        const looks = wish.lookCount();
        const pixels = @as(usize, wish.wide) * wish.high * 3;
        const clip = s.frames - looks;
        const known = self.grey_shape.high == s.high and self.grey_shape.wide == s.wide and self.grey_shape.frames >= clip;
        var l: Looking = .{ .by = wish.looked, .all = looks + (if (wish.film == null) 0 else wish.frames) + (if (known) 0 else wish.frames) };
        const Put = struct {
            /// Half of the numbers of the frames from `first` on.
            fn one(out: []f32, first: usize, places: usize, from: ?[]const f32, half: usize, count: usize) void {
                for (0..count * places) |i| {
                    const to = out[(first * places + i) * 2 * deep + half * deep ..][0..deep];
                    if (from) |x| @memcpy(to, x[i * deep ..][0..deep]) else @memset(to, 0);
                }
            }
        };
        for (0..looks) |i| {
            try self.looked(.{ .bytes = wish.looks[i * pixels ..][0..pixels] }, 1, &l, self.other[0 .. picture * deep]);
            Put.one(&self.guide, i, picture, self.other[0 .. picture * deep], 0, 1);
            Put.one(&self.guide, i, picture, null, 1, 1);
        }
        const out = self.other[0 .. clip * picture * deep];
        const grey = self.grey[0..out.len];
        if (!known) {
            self.grey_shape.frames = 0;
            try self.looked(.nothing, wish.frames, &l, grey);
            self.grey_shape = .{ .frames = clip, .high = s.high, .wide = s.wide };
        }
        Put.one(&self.guide, looks, picture, grey, 0, clip);
        if (wish.film) |f| try self.looked(.{ .bytes = f[0 .. wish.frames * pixels] }, wish.frames, &l, out);
        Put.one(&self.guide, looks, picture, if (wish.film == null) grey else out, 1, clip);
    }
    fn looked(self: *Pipeline, from: vae.Vae.From, frames: usize, l: *Looking, out: []f32) Error!void {
        weights.file_name = "vae.safetensors";
        const high = self.shape.high * 2;
        const wide = self.shape.wide * 2;
        const need = try self.vae.encodeBytes(&self.d, frames, high, wide);
        const more = if (frames > 1 and self.d.card != null) self.vae.bytes + (1 << 20) else 0;
        try self.clear(@max(need, @min(need + more, self.room())));
        try self.vae.encode(&self.d, from, frames, high, wide, need, .{ .context = l, .done = &Looking.told }, out);
        self.d.used = self.work;
        for (out) |v| if (!std.math.isFinite(v)) return error.Card;
        l.before += frames;
    }

    fn givenLatents(self: *const Pipeline) usize {
        return if (self.wish.source == null) 0 else 1 + (self.wish.given - 1) / vae.pictures;
    }

    /// Another part of the matrices. False: all are there.
    pub fn load(self: *Pipeline) Error!bool {
        weights.file_name = "transformer.gguf";
        const more = try self.model.load(&self.d);
        if (more) try self.d.breathe();
        return more;
    }

    pub fn step(self: *Pipeline, i: usize, told: Transformer.Told) Error!void {
        while (try self.load()) {}
        if (self.model.hears) return self.stepHeard(i, told);
        const n = self.shape.places() * self.model.deep;
        const one = n / self.shape.frames;
        const given = self.givenLatents();
        const still: usize = given * self.shape.picture();
        var tell = told;
        self.model.time(self.d.pool, self.levels.times[i], &self.now);
        self.model.time(self.d.pool, 0, &self.still);
        self.d.used = self.work;
        const turned = try Transformer.turns(&self.d, self.shape);
        const x = self.x[0..n];
        const way = self.way[0..n];
        if (self.model.guides != 0) tell.guide = .{
            .latents = self.guide[0 .. self.shape.places() * 2 * transformer.guide_latents],
            .looks = self.wish.lookCount(),
            .strength = self.wish.hold,
        };
        if (self.wish.step_cache > 0) tell.cache = &self.caches[0];
        try self.model.step(&self.d, x, self.shape, &self.now, &self.still, still, turned, self.words[0], tell, way);
        if (self.wish.guidance != 1) {
            const other = self.other[0..n];
            if (self.wish.step_cache > 0) tell.cache = &self.caches[1];
            try self.model.step(&self.d, x, self.shape, &self.now, &self.still, still, turned, self.words[1], tell, other);
            for (way, other) |*w, o| w.* = o + self.wish.guidance * (w.* - o);
        }
        self.d.used = self.work;
        if (self.few) {
            // Each step's noise is its own.
            gen.schedule.noise(self.wish.seed +% (@as(u64, i) + 1) *% 0x9e3779b97f4a7c15, self.other[0..n]);
            schedule.leap(&self.levels, i, x, way, self.other[0..n]);
        } else self.solver.step(i, x, way);
        // What was given stays.
        if (still != 0) {
            @memcpy(x[0 .. given * one], self.source[0 .. given * one]);
            @memcpy(way[0 .. given * one], self.source[0 .. given * one]);
        }
    }

    /// A step of the film and of its sound.
    fn stepHeard(self: *Pipeline, i: usize, told: Transformer.Told) Error!void {
        const h = &self.hear;
        const n = self.shape.places() * self.model.deep;
        const one = n / self.shape.frames;
        const m = self.shape.frames * sound.values;
        self.model.time(self.d.pool, self.levels.times[i], &self.now);
        h.worker.used = h.mark;
        try self.tower.time(&h.worker, h.levels.times[i], &h.now);
        self.d.used = self.work;
        const turned = try Transformer.turns(&self.d, self.shape);
        const x = self.x[0..n];
        const way = self.way[0..n];
        const other = self.other[0..n];
        const passes: usize = if (self.wish.twice(true)) 2 else 1;
        for (h.passes[0..passes], self.words[0..passes], ([_][]f32{ way, other })[0..passes], ([_][]f32{ h.way[0..m], h.other[0..m] })[0..passes]) |*pass, words, out, sound_out| {
            var tell = told;
            var beside: joint.Turned = .{ .tower = &self.tower, .pass = pass, .w = &h.worker, .now = &h.now, .latents = h.x[0..m], .out = sound_out };
            tell.beside = &beside;
            // Without what was asked for there is no first picture either.
            if (pass.alone) @memset(x[0..one], 0);
            defer @memcpy(x[0..one], self.source[0..one]);
            try self.model.step(&self.d, x, self.shape, &self.now, &self.now, 0, turned, words, tell, out);
        }
        if (passes == 2) {
            for (way, other) |*w, o| w.* = o + self.wish.guidance * (w.* - o);
            for (h.way[0..m], h.other[0..m]) |*w, o| w.* = o + self.wish.sound_guidance * (w.* - o);
        }
        self.d.used = self.work;
        self.solver.step(i, x, way);
        h.solver.step(i, h.x[0..m], h.way[0..m]);
        @memcpy(x[0..one], self.source[0..one]);
        @memcpy(way[0..one], self.source[0..one]);
    }

    /// Samples that `speak` makes, `sound_rate` in a second; 0: the model
    /// makes no sound.
    pub fn samples(self: *const Pipeline) usize {
        return if (self.model.hears) self.shape.frames * sound.frame_samples else 0;
    }
    /// The finished clip's sound, between -1 and 1. It needs the memory of
    /// what the clip listened to: no step may follow before `begin`.
    pub fn speak(self: *Pipeline, out: []f32) Error!void {
        const h = &self.hear;
        h.worker.used = 0;
        for (h.x[0 .. self.shape.frames * sound.values]) |v| if (!std.math.isFinite(v)) return error.Card;
        weights.file_name = "coder.safetensors";
        try self.voice.decode(&h.worker, h.x[0 .. self.shape.frames * sound.values], self.shape.frames, out);
        for (out) |v| if (!std.math.isFinite(v)) return weights.wrong("the sound came out broken", .{});
    }

    /// The pictures one after the other.
    pub fn finish(self: *Pipeline, sink: vae.Vae.Sink) anyerror!void {
        const s = self.shape;
        const all = s.places() * self.model.deep;
        const looks = self.wish.lookCount();
        try self.decode(self.x[all / s.frames * looks .. all], s.frames - looks, s.high * 2, s.wide * 2, sink);
    }
    pub fn decode(self: *Pipeline, latents: []const f32, frames: usize, high: usize, wide: usize, sink: vae.Vae.Sink) anyerror!void {
        weights.file_name = "vae.safetensors";
        const need = try self.vae.decodeBytes(&self.d, frames, high, wide);
        // Weights that stay save time, unless there is only one turn.
        const more = if (frames > 1 and self.d.card != null) self.vae.bytes + (1 << 20) else 0;
        try self.clear(@max(need, @min(need + more, self.room())));
        for (latents) |v| if (!std.math.isFinite(v)) return error.Card;
        try self.vae.decode(&self.d, latents, frames, high, wide, need, sink);
        self.d.used = self.work;
    }

    pub const Size = struct { wide: usize, high: usize };
    pub fn glanceSize(self: *const Pipeline) Size {
        return .{ .wide = self.shape.wide * self.vae.factor, .high = self.shape.high * self.vae.factor };
    }
    /// A picture from the middle of what the last step took for the finished
    /// clip, half as large. Costs about as much as a thirtieth of a clip.
    pub fn glance(self: *Pipeline, sink: vae.Vae.Sink) anyerror!void {
        const s = self.shape;
        const z = self.model.deep;
        const high = s.high * 2;
        const wide = s.wide * 2;
        const looks = self.wish.lookCount();
        const from = self.way[(looks + (s.frames - looks) / 2) * high * wide * z ..];
        const small = self.other[0 .. s.picture() * z];
        for (0..s.high) |y| for (0..s.wide) |x| for (0..z) |c| {
            var sum: f32 = 0;
            for ([_]usize{ 0, 1, wide, wide + 1 }) |o| sum += from[(y * 2 * wide + x * 2 + o) * z + c];
            small[(y * s.wide + x) * z + c] = sum / 4;
        };
        try self.decode(small, 1, s.high, s.wide, sink);
    }
};

test "lengths" {
    try std.testing.expectEqual(121, framesFor(5, 24));
    try std.testing.expectEqual(49, framesFor(2, 24));
    try std.testing.expectEqual(1, framesFor(0, 24));
    try std.testing.expectEqual(25, framesFor(1.05, 24));
    try std.testing.expectEqual(81, framesFor(5, 16));
    try std.testing.expectEqual(125, framesFor(5, 25));
}
