//! A clip from beginning to end: words, a first picture, noise, steps,
//! pictures. The caller asks for each step, as with image_gen/pipeline.sig.
const std = @import("std");
const gen = @import("image_gen");
const files_ = @import("files.sig");
const text = @import("text.sig");
const transformer = @import("transformer.sig");
const vae = @import("vae.sig");
const schedule = @import("schedule.sig");
const lora = @import("lora.sig");
const Cache = gen.step_cache.Cache;
const device = gen.device;
const weights = gen.weights;
const Device = device.Device;
const Transformer = transformer.Transformer;
pub const Error = files_.Error;

/// Width and height are multiples of this: a token is 2 by 2 places.
pub const grid = vae.factor * transformer.side;
pub const min_side = 128;
pub const max_side = 1280;
pub const max_pixels = vae.Vae.max_pixels;
/// The model knows no other rate.
pub const rate = 24;
/// Five seconds, and the first picture.
pub const max_frames = 121;
pub const max_steps = 50;
const max_latent_frames = 1 + (max_frames - 1) / vae.pictures;
const max_values = max_latent_frames * (max_pixels / (vae.factor * vae.factor)) * vae.max_deep;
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
};

pub fn sizeFits(wide: u32, high: u32) bool {
    return wide % grid == 0 and high % grid == 0 and wide >= min_side and high >= min_side and wide <= max_side and high <= max_side and @as(u64, wide) * high <= max_pixels;
}
/// Main memory for `Wish.cache`.
pub fn cacheBytes(self: *const Pipeline, wish: *const Wish) usize {
    const tokens = @as(usize, 1 + (wish.frames - 1) / vae.pictures) * (wish.high / grid) * (wish.wide / grid);
    const passes: usize = if (wish.guidance != 1) 2 else 1;
    return passes * Cache.floats(tokens * self.model.width) * 4;
}
/// The pictures of a clip nearest to `seconds`, as many as the model can make.
pub fn framesFor(seconds: f64) u32 {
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
            const largest: transformer.Shape = .{ .frames = max_latent_frames, .high = 22, .wide = 40 };
            const model = (if (how == .all) self.model.matrixBytes() else 0) + (128 << 20) + self.model.stepBytes(&count, largest);
            const out = try self.vae.decodeBytes(&count, max_latent_frames, 44, 80) + self.vae.bytes + (128 << 20);
            const all = @max(model, out);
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
        std.debug.assert(sizeFits(wish.wide, wish.high) and wish.frames % vae.pictures == 1 and wish.frames <= max_frames and wish.steps >= 1 and wish.steps <= max_steps and self.said[0].count != 0);
        std.debug.assert((wish.given == 1 or wish.given == max_given) and wish.frames > wish.given);
        self.wish = wish;
        const s: transformer.Shape = .{ .frames = 1 + (wish.frames - 1) / vae.pictures, .high = wish.high / grid, .wide = wish.wide / grid };
        self.shape = s;
        // As many blocks as this size leaves room for.
        self.model.kept = 0;
        const need = self.model.stepBytes(&self.d, s);
        const loaded = self.model.loaded;
        self.work = self.model.keep(&self.d, if (self.how == .all) transformer.max_layers else 0, need);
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
            if (wish.step_cache > 0 and (i == 0 or wish.guidance != 1)) c.memory = all[i * floats ..][0..floats];
        }

        const n = s.places() * self.model.deep;
        const one = n / s.frames;
        self.levels = if (self.few) .few(wish.steps) else .even(wish.steps, wish.shift);
        self.solver = .{ .levels = self.levels, .last = self.last[0..n], .seen = .{ self.seen[0][0..n], self.seen[1][0..n] } };
        gen.schedule.noise(wish.seed, self.x[0..n]);
        if (wish.source) |pixels| {
            weights.file_name = "vae.safetensors";
            const given = self.source[0 .. self.givenLatents() * one];
            const bytes = try self.vae.encodeBytes(&self.d, wish.given, s.high * 2, s.wide * 2);
            try self.clear(bytes);
            try self.vae.encode(&self.d, pixels, wish.given, s.high * 2, s.wide * 2, given);
            for (given) |v| if (!std.math.isFinite(v)) return error.Card;
            @memcpy(self.x[0..given.len], given);
        }
        weights.file_name = "transformer.gguf";
        for (self.words, &self.said, 0..) |to, *said, i| if (!said.there and (i == 0 or wish.guidance != 1)) {
            const w: u64 = self.model.width;
            try self.clear(transformer.words * (self.model.text_width * 8 + w * 8) + 4 * w * (w + self.model.text_width) * 2 + self.model.text0.extra(&self.d) + self.model.text2.extra(&self.d) + (32 << 20));
            try self.model.prompt(&self.d, said.encoded[0 .. said.count * self.encoder.width], to);
            said.there = true;
        };
        self.d.used = self.work;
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

    /// The pictures one after the other.
    pub fn finish(self: *Pipeline, sink: vae.Vae.Sink) anyerror!void {
        const s = self.shape;
        try self.decode(self.x[0 .. s.places() * self.model.deep], s.frames, s.high * 2, s.wide * 2, sink);
    }
    fn decode(self: *Pipeline, latents: []const f32, frames: usize, high: usize, wide: usize, sink: vae.Vae.Sink) anyerror!void {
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
        return .{ .wide = self.shape.wide * vae.factor, .high = self.shape.high * vae.factor };
    }
    /// A picture from the middle of what the last step took for the finished
    /// clip, half as large. Costs about as much as a thirtieth of a clip.
    pub fn glance(self: *Pipeline, sink: vae.Vae.Sink) anyerror!void {
        const s = self.shape;
        const z = self.model.deep;
        const high = s.high * 2;
        const wide = s.wide * 2;
        const from = self.way[s.frames / 2 * high * wide * z ..];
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
    try std.testing.expectEqual(121, framesFor(5));
    try std.testing.expectEqual(49, framesFor(2));
    try std.testing.expectEqual(1, framesFor(0));
    try std.testing.expectEqual(25, framesFor(1.05));
}
