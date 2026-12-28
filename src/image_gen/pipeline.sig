//! A picture from beginning to end: words, noise, steps, pixels. The caller
//! asks for each step, so that it can tell how far it is, show how the
//! picture comes along and stop.
const std = @import("std");
const device = @import("device.sig");
const nn = @import("nn.sig");
const text = @import("text_encoder.sig");
const transformer = @import("transformer.sig");
const vae = @import("vae.sig");
const lora = @import("lora.sig");
const enlarge = @import("enlarge.sig");
const Cache = @import("step_cache.sig").Cache;
const control = @import("control.sig");
const weights = @import("weights.sig");
const schedule = @import("schedule.sig");
const Device = device.Device;
const Transformer = transformer.Transformer;
pub const Error = nn.Error;

/// Width and height are multiples of this: a token is 2 by 2 places.
pub const grid = 16;
pub const min_side = 256;
pub const max_side = 2048;
/// The model works well up to `usual_pixels`; larger pictures need something
/// to go by.
pub const max_pixels = 2048 * 2048;
pub const usual_pixels = 1536 * 1024;
pub const max_steps = schedule.max_steps;
pub const max_loras = lora.max_files;
/// What the steps make of the time is kept for so many levels.
const kept_times = 22;
const max_places = max_pixels / (vae.factor * vae.factor);
const max_tokens = max_places / 4;
const max_all = max_tokens + 32 + text.max_tokens;
const deep = vae.channels;

const text_room = 320 << 20;
/// Beside the matrices: gains, small matrices, what lasts from step to step.
const small_room = 64 << 20;
/// And for the words to leave out.
const left_room = 20 << 20;
/// Work for the largest picture without giving up matrices for a while.
const most_work = 2300 << 20;
/// Work without which no picture is worth beginning, beside matrices.
const least_work = 1100 << 20;
/// Left to cuBLAS and to the desktop.
pub const spare = 300 << 20;

/// Where the matrices stay between steps.
pub const Keep = enum {
    /// On the card as far as they fit.
    all,
    /// In the files: takes little of the card and more time.
    none,
};

pub const Files = struct {
    text: []const u8,
    transformer: []const u8,
    vae: []const u8,
    /// The model was made for guidance: words for what to leave out are read,
    /// too, and each step looks twice.
    guided: bool = false,
    /// Width and height of what will be made first, so that too little memory
    /// shows before anything is read.
    size: ?[2]u32 = null,
    /// More memory may be asked for than is free: Windows lends the card main
    /// memory then, which is far slower.
    beyond: bool = false,
};

pub const Wish = struct {
    wide: u32,
    high: u32,
    plan: schedule.Plan = .{},
    sampler: Sampler = .euler,
    guidance: Guidance = .{},
    seed: u64 = 0,
    /// So much of another seed's noise is mixed in, 0 to 1.
    variation: f32 = 0,
    variation_seed: u64 = 0,
    /// The picture to start from, -1 to 1, [high][wide][3].
    source: ?[]const f32 = null,
    /// Not `source` itself but the latents of the picture before this one,
    /// enlarged; `source` is still what `light` goes by.
    latents: bool = false,
    /// 1: nothing of the source is left. See `schedule.first`.
    strength: f32 = 1,
    /// Noise to start from, instead of what `strength` says.
    first: ?f32 = null,
    /// The model sees no more than a part of a large picture at a time: at
    /// sizes it was not made for, what it draws is dull. Only for a source
    /// that says what goes where.
    parts: bool = false,
    /// The source's light and colours in the large stay; the model takes a
    /// part of an enlarged picture for a close-up and makes it paler.
    light: bool = false,
    /// Where it may change, [high][wide], 255 for yes. Needs a source.
    mask: ?[]const u8 = null,
    join: Join = .{},
    guide: ?Guide = null,
    /// Not 0: how much a step may differ from the last one to be left out for
    /// the most part; see step_cache.sig. Not together with `parts`.
    cache: f32 = 0,
    cache_memory: []f32 = &.{},
};

/// How strongly the picture is led away from what `readLeft` was given.
pub const Guidance = struct {
    /// 0: not at all, and each step looks once.
    amount: f32 = 0,
    /// See `schedule.guide`.
    rescale: f32 = 0,
    /// The last fifth of the steps goes without: a tenth of the time less.
    short: bool = false,

    /// Whether there is any at step `i` of `n`.
    pub fn at(g: Guidance, i: usize, n: usize) bool {
        return g.amount != 0 and !(g.short and i * 5 >= n * 4);
    }
};

/// A control picture; `guided` must have been called before.
pub const Guide = struct {
    /// As large as the result, -1 to 1, [high][wide][3].
    pixels: []const f32,
    strength: f32 = 1,
    /// The parts of the way on which it counts, 0 to 1.
    from: f32 = 0,
    until: f32 = 1,

    /// Whether it does at step `i` of `n`.
    pub fn at(g: Guide, i: usize, n: usize) bool {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        return g.strength != 0 and t >= g.from - 1e-4 and t < g.until - 1e-4;
    }
};

pub const Sampler = enum {
    /// Straight on.
    euler,
    /// Straight on, and part of the noise is made anew each time.
    euler_a,
    /// The bend of the way so far is taken into account (DPM++ 2M).
    dpm_2m,
    /// The same, and part of the noise is made anew each time.
    dpm_2m_sde,
    /// The bend is taken into account, and what the model sees next also
    /// corrects the step before.
    unipc,

    pub fn renews(s: Sampler) bool {
        return s == .euler_a or s == .dpm_2m_sde;
    }
};

/// How a change and the picture around it come to fit. Chosen by looking at
/// pictures of 512 and 1024 pixels.
pub const Join = struct {
    /// Noise before the first step: a little of the source shows through, so
    /// that what is laid out first already goes on across the mask's edge.
    first: f32 = 0.985,
    /// Levels above `till` are gone through this often.
    rounds: u32 = 2,
    till: f32 = 0.85,
    /// The soft edge: so many places around the mask change, too.
    soft: u32 = 4,
    /// Noise under which the outermost of them do; the inner ones earlier.
    low: f32 = 0.7,
    /// Over so many of them, from outside, the pixels go over to the source's.
    fade: u32 = 1,

    /// The levels with those above `till` as often as `rounds` says.
    pub fn again(j: Join, once: []const f32, out: *[2 * schedule.max_steps + 1]f32) []const f32 {
        var n: usize = 0;
        for (once) |level| for (0..if (level > j.till) j.rounds else 1) |_| {
            if (n == out.len - 1) break;
            out[n] = level;
            n += 1;
        };
        out[n - 1] = 0;
        return out[0..n];
    }
};

/// How a long side is covered by parts of one length, in tokens.
const Cover = CoverOf(grid);
/// The same in units of so many pixels.
pub fn CoverOf(comptime unit: usize) type {
    return struct {
        const Cover_ = @This();

        whole: usize,
        side: usize,
        count: usize,

        pub const most = 1152 / unit;
        /// Two neighbours share at least this.
        const least = 192 / unit;

        pub fn of(whole: usize) Cover_ {
            if (whole <= most) return .{ .whole = whole, .side = whole, .count = 1 };
            const count = std.math.divCeil(usize, whole - least, most - least) catch unreachable;
            return .{ .whole = whole, .side = std.math.divCeil(usize, whole + (count - 1) * least, count) catch unreachable, .count = count };
        }
        pub fn start(c: Cover_, n: usize) usize {
            return if (c.count == 1) 0 else (c.whole - c.side) * n / (c.count - 1);
        }
        /// What part `n` says about token `at` of the whole counts this much; all
        /// parts together 1.
        pub fn weight(c: Cover_, n: usize, at: usize) f32 {
            const from = c.start(n);
            if (at < from or at >= from + c.side) return 0;
            var w: f32 = 1;
            if (n != 0) w = @min(w, ramp(at - from, c.start(n - 1) + c.side - from));
            if (n + 1 != c.count) {
                const next = c.start(n + 1);
                if (at >= next) w = @min(w, 1 - ramp(at - next, from + c.side - next));
            }
            return w;
        }
        /// The outermost quarter does not count: there the model does not see
        /// what follows.
        fn ramp(at: usize, over: usize) f32 {
            const t = (@as(f32, @floatFromInt(at)) + 0.5) / @as(f32, @floatFromInt(over));
            return smooth((t - 0.25) * 2);
        }
    };
}

pub fn sizeFits(wide: u32, high: u32) bool {
    return wide % grid == 0 and high % grid == 0 and wide >= min_side and high >= min_side and wide <= max_side and high <= max_side and @as(u64, wide) * high <= max_pixels;
}

pub const Pipeline = struct {
    d: Device = undefined,
    encoder: text.Encoder = .{},
    model: Transformer = .{},
    vae: vae.Vae = .{},
    beside: control.Control = .{},
    has_beside: bool = false,
    beside_now: [control.layers]transformer.Turned = undefined,

    // On the device.
    encoded: u64 = 0,
    words: u64 = 0,
    turned: u64 = 0,
    /// The same for what to leave out; 0: the model takes none.
    left_words: u64 = 0,
    left_turned: u64 = 0,
    /// Where work starts.
    work: u64 = 0,
    /// All of the device's memory; LoRA files take from its end.
    whole: u64 = 0,
    /// Work that must fit beside the matrices that are kept.
    room: u64 = least_work,
    /// What was asked for when OutOfMemory came, all in all.
    needed: u64 = 0,
    /// For the words, and for those to leave out.
    caches: [2]Cache = @splat(.{}),
    how: Keep = .all,
    /// The files were looked through for damage.
    checked: bool = false,

    ids: [text.max_tokens]u32 = undefined,
    id_count: usize = 0,
    left_count: usize = 0,
    shape: Transformer.Shape = .{ .high = 0, .wide = 0, .words = 0 },

    /// What the model sees at a time: all, or parts.
    seen: Transformer.Shape = .{ .high = 0, .wide = 0, .words = 0 },
    down: Cover = undefined,
    across: Cover = undefined,
    cells: [max_cells * 3]f32 = undefined,
    part_x: [Cover.most * Cover.most * transformer.patch]f32 = undefined,
    part_way: [Cover.most * Cover.most * transformer.patch]f32 = undefined,

    wish: Wish = .{ .wide = 0, .high = 0 },
    /// With a mask, high levels are gone through more than once.
    level_room: [2 * schedule.max_steps + 1]f32 = undefined,
    levels: []const f32 = &.{},
    times: [kept_times]Transformer.Time = undefined,
    time_levels: [kept_times]f32 = @splat(-1),
    time_next: usize = 0,
    redraws: u32 = 0,
    /// Steps of UniPC since it began, at most 2.
    known: usize = 0,
    /// [token][2][2][channel], as the transformer takes them.
    x: [max_places * deep]f32 = undefined,
    way: [max_places * deep]f32 = undefined,
    noise: [max_places * deep]f32 = undefined,
    source: [max_places * deep]f32 = undefined,
    /// Noise under which a place may change.
    free: [max_places]f32 = undefined,
    far: [max_pixels]u16 = undefined,
    /// What the last step took for the finished picture.
    before: [max_places * deep]f32 = undefined,
    /// And the step before that.
    older: [max_places * deep]f32 = undefined,
    /// The way with the words to leave out.
    left: [max_places * deep]f32 = undefined,
    plain: [max_places * deep]f32 = undefined,
    /// The control picture, as the source.
    guide: [max_places * deep]f32 = undefined,
    pixels: [max_pixels * 3]f32 = undefined,

    /// Card memory without which the smallest picture can not be made.
    pub const least_bytes = small_room + least_work + spare;

    /// Memory on the card that a picture needs at most beside what stays, one
    /// that the model sees as a whole, with as many words as can be.
    pub fn workBytes(self: *const Pipeline, d: *const Device, wide: u32, high: u32) u64 {
        const s: Transformer.Shape = .{ .high = high / vae.factor / 2, .wide = wide / vae.factor / 2, .words = text.max_tokens };
        return @max(self.model.stepBytes(d, s), vae.Vae.decodeBytes(d, high / vae.factor, wide / vae.factor));
    }
    /// Whether the card's memory that was taken is enough for such a picture.
    pub fn holds(self: *const Pipeline, size: [2]u32) bool {
        return self.d.card == null or self.d.base + self.d.size - self.model.first >= self.workBytes(&self.d, size[0], size[1]);
    }
    /// Lets matrices give way until `bytes` of work fit, and brings them back
    /// when less is enough again.
    fn makeRoom(self: *Pipeline, bytes: u64) Error!void {
        self.needed = self.model.first - self.d.base + bytes + spare;
        if (self.d.card == null) return if (self.d.size - self.work < bytes) error.OutOfMemory else {};
        const room = @max(least_work, bytes);
        if (self.d.size - self.work >= bytes and room >= self.room) return;
        self.room = room;
        self.settle();
        if (self.d.size - self.work < bytes) {
            self.room = least_work;
            self.settle();
            return error.OutOfMemory;
        }
        while (try self.load()) {}
    }

    /// Looks at the files and takes the card's memory; `load` does the rest.
    /// Without a card and without `memory` the processor takes what it needs.
    pub fn open(self: *Pipeline, files: Files, pool: anytype, card: ?*device.Card, memory: []align(4096) u8, how: Keep) Error!void {
        self.id_count = 0;
        self.left_count = 0;
        self.time_levels = @splat(-1);
        self.time_next = 0;
        self.encoder = .{};
        self.model = .{};
        self.vae = .{};
        self.has_beside = false;
        self.how = how;
        self.room = least_work;
        self.model.cache = null;
        self.checked = false;
        weights.file_name = "transformer.gguf";
        try self.model.open(files.transformer);
        weights.file_name = "text_encoder.gguf";
        try self.encoder.open(files.text);
        weights.file_name = "vae.safetensors";
        try self.vae.open(files.vae);
        if (card) |c| {
            const free = (try c.memory()).free;
            const own: u64 = small_room + @as(u64, if (files.guided) left_room else 0);
            const probe: Device = .{ .card = c, .pool = pool };
            const kept = self.model.kept;
            self.model.kept = 0;
            const work = if (files.size) |s| @max(least_work, self.workBytes(&probe, s[0], s[1])) else least_work;
            self.model.kept = kept;
            self.needed = own + work + spare;
            if (free < self.needed and !files.beyond) return error.OutOfMemory;
            const all = (if (how == .all) self.model.matrixBytes() else 0) + own + @max(most_work, work);
            const got = if (files.beyond) all else @min(free - spare, all);
            errdefer self.needed = got + spare;
            self.d = try .onCard(pool, c, got);
        } else self.d = if (memory.len == 0) try .reserving(pool) else .onProcessor(pool, memory);
        errdefer self.d.close();
        self.encoded = try self.d.take(text.max_tokens * text.width * 4);
        self.words = try self.d.take(text.max_tokens * transformer.width * 4);
        self.turned = try self.d.take(max_all * transformer.lanes / 2 * 8);
        self.left_words = 0;
        self.left_turned = 0;
        if (files.guided) {
            self.left_words = try self.d.take(text.max_tokens * transformer.width * 4);
            self.left_turned = try self.d.take(max_all * transformer.lanes / 2 * 8);
        }
        weights.file_name = "transformer.gguf";
        try self.model.place(&self.d);
        self.whole = self.d.size;
        self.settle();
    }
    /// The file of the control model; it stays open until `close`.
    pub fn guided(self: *Pipeline, bytes: []const u8) Error!void {
        weights.file_name = "union-lite.safetensors";
        try self.beside.open(bytes);
        try self.beside.file.check(self.d.pool);
        self.has_beside = true;
    }
    fn settle(self: *Pipeline) void {
        self.work = self.model.keep(&self.d, if (self.how == .all) transformer.blocks else 0, self.room);
        self.d.used = self.work;
    }

    /// The LoRA files to use from now on, in place of those before; `load`
    /// brings back what had to give way. The files stay open. With an error
    /// there are none, and `bad` is the one it was about.
    pub fn change(self: *Pipeline, files: []const []const u8, beside: []const []const u8, strengths: []const f32, bad: *usize) lora.Error!void {
        const set = &self.model.changes;
        self.time_levels = @splat(-1);
        self.id_count = 0;
        self.left_count = 0;
        errdefer self.unchange();
        self.unchange();
        for (files, beside, strengths, 0..) |f, settings, s, i| {
            bad.* = i;
            try set.files[i].open(f, settings);
            set.strengths[i] = s;
        }
        set.count = files.len;
        const bytes = set.bytesOn(&self.d);
        if (self.d.base + self.whole - self.model.first < bytes + least_work) return error.OutOfMemory;
        // At the end, where matrices give way first.
        self.d.size = std.mem.alignBackward(u64, self.whole - bytes, 256);
        try self.d.back(self.d.size, self.whole - self.d.size);
        self.settle();
        try set.place(&self.d, self.d.base + self.d.size, &self.model.blocks, bad);
        self.model.changed();
    }
    fn unchange(self: *Pipeline) void {
        self.model.changes.count = 0;
        self.model.changes.part_count = 0;
        self.model.changed();
        self.d.size = self.whole;
        self.settle();
    }
    pub fn close(self: *Pipeline) void {
        self.d.close();
    }
    /// Another part of the matrices. False: all are there.
    pub fn load(self: *Pipeline) Error!bool {
        weights.file_name = "transformer.gguf";
        const more = try self.model.load(&self.d, !self.checked);
        if (more) try self.d.breathe();
        return more;
    }
    pub fn loaded(self: *const Pipeline) f32 {
        return self.model.part();
    }

    /// Makes room for `bytes` of work, if need be where matrices were.
    fn clear(self: *Pipeline, bytes: u64) Error!void {
        self.d.used = self.work;
        if (self.d.size - self.work >= bytes) return;
        self.needed = self.model.first -| self.d.base + bytes + spare;
        if (self.d.card == null or bytes > self.d.base + self.d.size - self.model.first) return error.OutOfMemory;
        self.d.used = std.mem.alignBackward(u64, self.d.size - bytes, 256);
        self.model.yield(&self.d, self.d.base + self.d.used);
    }
    fn back(self: *Pipeline) Error!void {
        self.d.used = self.work;
        while (try self.load()) {}
    }

    /// Reads the prompt. True: it was too long, its end was left out.
    pub fn read(self: *Pipeline, prompt: []const u8) (Error || error{ TooLong, NotText })!bool {
        self.id_count = 0;
        const t = try self.take(prompt, self.turned, self.words);
        self.id_count = t.count;
        return t.cut;
    }
    /// The same for what to leave out; without words the model is led away
    /// from its picture of nothing in particular.
    pub fn readLeft(self: *Pipeline, prompt: []const u8) (Error || error{ TooLong, NotText })!bool {
        std.debug.assert(self.left_words != 0);
        self.left_count = 0;
        const t = try self.take(prompt, self.left_turned, self.left_words);
        self.left_count = t.count;
        return t.cut;
    }
    fn take(self: *Pipeline, prompt: []const u8, turned: u64, words: u64) (Error || error{ TooLong, NotText })!struct { count: usize, cut: bool } {
        const t = try self.encoder.tokens(prompt, &self.ids);
        if (!self.checked) {
            weights.file_name = "text_encoder.gguf";
            try self.encoder.file.check(self.d.pool);
            weights.file_name = "transformer.gguf";
            try self.model.checkRest(self.d.pool);
            weights.file_name = "vae.safetensors";
            try self.vae.file.check(self.d.pool);
            self.checked = true;
        }
        try self.clear(text_room);
        try self.encoder.run(&self.d, self.ids[0..t.count], self.encoded);
        try self.back();
        // The words' own layers know nothing of the picture.
        self.shape = .{ .high = 0, .wide = 0, .words = t.count };
        try Transformer.turnsTo(&self.d, self.shape, turned);
        try self.model.prompt(&self.d, self.encoded, self.shape, turned, words);
        self.d.used = self.work;
        return .{ .count = t.count, .cut = t.cut };
    }

    /// Starts a picture; `read` was called before. The wish's slices stay
    /// until the picture is finished.
    pub fn begin(self: *Pipeline, wish: Wish) Error!void {
        std.debug.assert(sizeFits(wish.wide, wish.high) and wish.plan.steps >= 1 and wish.plan.steps <= max_steps and self.id_count != 0);
        std.debug.assert(wish.guidance.amount == 0 or self.left_count != 0);
        self.wish = wish;
        const before = self.shape;
        const high = wish.high / vae.factor;
        const wide = wish.wide / vae.factor;
        self.shape = .{ .high = high / 2, .wide = wide / 2, .words = self.id_count };
        self.down = .of(high / 2);
        self.across = .of(wide / 2);
        self.seen = self.shape;
        if (wish.parts) {
            self.seen.high = self.down.side;
            self.seen.wide = self.across.side;
        }
        self.d.used = self.work;
        self.known = 0;
        const plan = wish.plan.sized(self.shape.tokens());
        var widest = self.seen;
        if (wish.guidance.amount != 0) widest.words = @max(widest.words, self.left_count);
        // One matrix is unpacked beside, once some have to give way.
        try self.makeRoom(self.model.stepBytes(&self.d, widest) + @as(u64, transformer.hidden * transformer.width) + @as(u64, if (wish.guide != null) control.Control.stepBytes(widest) else 0));
        for (&self.caches, 0..) |*c, i| {
            const each = wish.cache_memory.len / 2;
            c.* = .{ .limit = wish.cache, .memory = if (wish.guidance.amount == 0) wish.cache_memory else wish.cache_memory[i * each ..][0..each] };
        }
        self.redraws = 0;
        const start = if (wish.source == null) 1 else wish.first orelse schedule.first(wish.strength, @as(u64, wish.wide) * wish.high);
        if (wish.mask != null) {
            var room: [schedule.max_steps + 1]f32 = undefined;
            const once = plan.from(@min(wish.join.first, start), &room);
            self.levels = wish.join.again(once, &self.level_room);
        } else {
            self.levels = plan.from(start, self.level_room[0 .. schedule.max_steps + 1]);
        }
        const n = high * wide * deep;
        schedule.noise(wish.seed, self.noise[0..n]);
        if (wish.variation != 0) schedule.blend(self.noise[0..n], wish.variation_seed, wish.variation);
        if (wish.source) |pixels| {
            if (wish.latents) {
                const old = [2]usize{ before.high * 2, before.wide * 2 };
                const count = old[0] * old[1] * deep;
                toPlaces(self.x[0..count], self.before[0..count], old[0], old[1]);
                enlarge.resize(.bicubic, deep, self.before[0..count], old[0], old[1], self.plain[0..n], high, wide, &self.older);
            } else {
                const room = vae.Vae.encodeBytes(&self.d, high, wide);
                try self.clear(room);
                try self.vae.encode(&self.d, pixels, high, wide, self.plain[0..n]);
                try self.back();
            }
            toTokens(self.plain[0..n], self.source[0..n], high, wide);
        }
        if (wish.guide) |g| {
            std.debug.assert(self.has_beside and self.seen.tokens() == self.shape.tokens());
            try self.clear(vae.Vae.encodeBytes(&self.d, high, wide));
            try self.vae.encode(&self.d, g.pixels, high, wide, self.plain[0..n]);
            try self.back();
            toTokens(self.plain[0..n], self.guide[0..n], high, wide);
        }
        if (wish.mask) |m| {
            const far = self.far[0 .. high * wide];
            freed(m, wish.wide, wish.join, far, self.plain[0 .. high * wide]);
            for (0..high) |y| for (0..wide) |x| {
                self.free[(y / 2 * (wide / 2) + x / 2) * 4 + (y % 2) * 2 + x % 2] = self.plain[y * wide + x];
            };
        }
        const first = self.levels[0];
        for (self.x[0..n], self.noise[0..n], 0..) |*x, z, i| x.* = if (wish.source != null) first * z + (1 - first) * self.source[i] else z;
        try Transformer.turnsTo(&self.d, self.seen, self.turned);
        if (wish.guidance.amount != 0) {
            var beside = self.seen;
            beside.words = self.left_count;
            try Transformer.turnsTo(&self.d, beside, self.left_turned);
        }
    }

    /// One look of the model at x, with the words or with those to leave out.
    fn guess(self: *Pipeline, i: usize, time: *const Transformer.Time, left: bool, out: []f32) Error!void {
        const n = out.len;
        const turned = if (left) self.left_turned else self.turned;
        const words = if (left) self.left_words else self.words;
        var p = self.seen;
        if (left) p.words = self.left_count;
        self.d.used = self.work;
        self.model.cache = if (self.wish.cache != 0 and !self.wish.parts) &self.caches[@intFromBool(left)] else null;
        defer self.model.cache = null;
        if (self.seen.tokens() == self.shape.tokens()) {
            var beside: ?control.Control.Run = null;
            if (self.wish.guide) |g| if (g.at(i, self.steps())) {
                Transformer.turnAll(self.d.pool, &self.beside.blocks, &time.embedded, null, &self.beside_now);
                beside = .{ .control = &self.beside, .latents = self.guide[0..n], .strength = g.strength, .now = &self.beside_now };
            };
            return self.model.step(&self.d, self.x[0..n], p, time, turned, words, if (beside) |*b| b else null, out);
        }
        const one = transformer.patch;
        const wide = self.shape.wide;
        const count = p.tokens() * one;
        @memset(out, 0);
        for (0..self.down.count) |v| for (0..self.across.count) |u| {
            const top = self.down.start(v);
            const start = self.across.start(u);
            for (0..p.high) |y| @memcpy(self.part_x[y * p.wide * one ..][0 .. p.wide * one], self.x[((top + y) * wide + start) * one ..][0 .. p.wide * one]);
            self.d.used = self.work;
            try self.model.step(&self.d, self.part_x[0..count], p, time, turned, words, null, self.part_way[0..count]);
            for (0..p.high) |y| for (0..p.wide) |x| {
                const w = self.down.weight(v, top + y) * self.across.weight(u, start + x);
                for (out[((top + y) * wide + start + x) * one ..][0..one], self.part_way[(y * p.wide + x) * one ..][0..one]) |*sum, d| sum.* += w * d;
            };
        };
    }

    /// Main memory for `Wish.cache_memory`, in numbers.
    pub fn cacheFloats(wide: u32, high: u32, both: bool) usize {
        const s: Transformer.Shape = .{ .high = high / vae.factor / 2, .wide = wide / vae.factor / 2, .words = text.max_tokens };
        return Cache.floats(s.all() * transformer.width) * @as(usize, if (both) 2 else 1);
    }
    pub fn steps(self: *const Pipeline) usize {
        return self.levels.len - 1;
    }

    pub fn step(self: *Pipeline, i: usize) Error!void {
        const n = self.shape.tokens() * transformer.patch;
        const level = self.levels[i];
        const time = for (&self.times, self.time_levels) |*t, l| {
            if (l == level) break t;
        } else blk: {
            const at = self.time_next;
            self.time_next = (at + 1) % self.times.len;
            try self.model.time(self.d.pool, 1 - @as(f64, level), &self.times[at]);
            self.time_levels[at] = level;
            break :blk &self.times[at];
        };
        try self.guess(i, time, false, self.way[0..n]);
        const guidance = self.wish.guidance;
        if (guidance.at(i, self.steps())) {
            try self.guess(i, time, true, self.left[0..n]);
            schedule.guide(self.way[0..n], self.left[0..n], guidance.amount, guidance.rescale);
        }
        self.advance(i);
    }

    /// The rest of a step, once `way` leads from x to the finished picture as
    /// the model sees it. Nothing here needs the model.
    pub fn advance(self: *Pipeline, i: usize) void {
        const n = self.shape.tokens() * transformer.patch;
        (Walk{
            .sampler = self.wish.sampler,
            .seed = self.wish.seed,
            .levels = self.levels,
            .deep = deep,
            .free = if (self.wish.mask != null) &self.free else null,
            .redraws = &self.redraws,
            .known = &self.known,
            .x = self.x[0..n],
            .way = self.way[0..n],
            .noise = self.noise[0..n],
            .source = self.source[0..n],
            .before = self.before[0..n],
            .older = self.older[0..n],
            .plain = self.plain[0..n],
        }).step(i);
    }

    /// The finished picture, RGBA.
    pub fn finish(self: *Pipeline, out: []u8) Error!void {
        const high = self.shape.high * 2;
        const wide = self.shape.wide * 2;
        const n = high * wide * deep;
        toPlaces(self.x[0..n], self.plain[0..n], high, wide);
        const room = vae.Vae.decodeBytes(&self.d, high, wide);
        try self.clear(room);
        const count = @as(usize, self.wish.wide) * self.wish.high;
        try self.vae.decode(&self.d, self.plain[0..n], high, wide, self.pixels[0 .. count * 3]);
        try self.back();
        try toPicture(self.pixels[0 .. count * 3], &self.wish, &self.far, &self.cells, out);
    }

    /// What the last step took for the finished picture, two pixels a side for
    /// each place, RGBA. Costs no work of the card.
    pub fn glance(self: *const Pipeline, out: []u8) struct { wide: usize, high: usize } {
        const high = self.shape.high * 2;
        const wide = self.shape.wide * 2;
        for (0..high) |y| for (0..wide) |x| {
            var in: [9 * deep]f32 = undefined;
            for (0..9) |k| {
                const v = std.math.clamp(y + k / 3, 1, high) - 1;
                const u = std.math.clamp(x + k % 3, 1, wide) - 1;
                const at = (v / 2 * (wide / 2) + u / 2) * 4 + (v % 2) * 2 + u % 2;
                in[k * deep ..][0..deep].* = self.before[at * deep ..][0..deep].*;
            }
            const four = look.colours(&in);
            for (0..4) |k| {
                const o = out[((y * 2 + k / 2) * wide * 2 + x * 2 + k % 2) * 4 ..][0..4];
                o[3] = 255;
                for (o[0..3], four[k * 3 ..][0..3]) |*p, v| p.* = @intFromFloat(@round((std.math.clamp(v, -1, 1) + 1) * 127.5));
            }
        };
        return .{ .wide = wide * 2, .high = high * 2 };
    }
};

/// What happens between two looks of a model, whichever it is: from noisy
/// latents x = (1 - level) picture + level noise and the way to the picture
/// to the next x.
pub const Walk = struct {
    sampler: Sampler,
    seed: u64,
    levels: []const f32,
    /// Numbers of a place.
    deep: usize,
    /// For each place the noise under which it may change; null: all may.
    free: ?[]const f32,
    /// See `Go.upAgain`.
    exploding: bool = false,
    redraws: *u32,
    /// Steps of UniPC since it began, at most 2.
    known: *usize,
    x: []f32,
    way: []const f32,
    noise: []f32,
    source: []const f32,
    /// The picture as the model saw it a step ago, and two.
    before: []f32,
    older: []f32,
    plain: []f32,

    /// The rest of a step, once `way` leads from x to the finished picture as
    /// the model sees it. Nothing here needs the model.
    pub fn step(self: Walk, i: usize) void {
        const level = self.levels[i];
        const next = self.levels[i + 1];
        // The same level again: the finished picture as the model sees it,
        // with the source where nothing changes, under other noise. So the
        // two sides come to know each other.
        const again = next == level;
        const masked = self.free != null;
        const fresh = self.sampler.renews() and next != 0;
        if (again or fresh) {
            self.redraws.* += 1;
            const seed = self.seed +% @as(u64, self.redraws.*) *% 0x9e3779b97f4a7c15;
            schedule.noise(seed, if (again) self.noise else self.plain);
        }
        if (self.sampler == .unipc) {
            if (!again) return self.unify(i, masked);
            // What it knew no longer lies on one way.
            self.known.* = 0;
        }
        const sampler: Sampler = if (self.sampler == .unipc) .euler else self.sampler;
        const go: Go = if (sampler == .euler_a and self.exploding) .upAgain(level, next) else .of(sampler, if (i == 0) level else self.levels[i - 1], level, next);
        for (self.x, self.way, self.before, 0..) |*x, w, *before, k| {
            const kept = masked and level > self.free.?[k / self.deep];
            const clean = if (kept) self.source[k] else x.* + level * w;
            x.* = if (kept or again)
                (1 - next) * clean + next * self.noise[k]
            else
                go.x * x.* + go.clean * clean + go.before * before.* + if (fresh) go.noise * self.plain[k] else 0;
            before.* = clean;
        }
    }

    /// A step of UniPC. `plain` keeps the picture before the last step.
    fn unify(self: Walk, i: usize, masked: bool) void {
        const level = self.levels[i];
        const next = self.levels[i + 1];
        const last = if (self.known.* > 0) self.levels[i - 1] else 0;
        const again: ?schedule.UniPc.Again = if (self.known.* > 0) schedule.UniPc.correct(if (self.known.* > 1) self.levels[i - 2] else 0, last, level) else null;
        const go: schedule.UniPc.Next = schedule.UniPc.predict(last, level, next);
        for (self.x, self.way, self.before, self.older, self.plain, 0..) |*x, w, *before, *older, *start, k| {
            const kept = masked and level > self.free.?[k / self.deep];
            const now = if (kept) self.source[k] else x.* + level * w;
            const here = if (again) |a| if (kept) x.* else a.last * start.* + a.now * now + a.before * before.* + a.older * older.* else x.*;
            x.* = if (kept) (1 - next) * now + next * self.noise[k] else go.x * here + go.now * now + go.before * before.*;
            start.* = here;
            older.* = before.*;
            before.* = now;
        }
        self.known.* = @min(2, self.known.* + 1);
    }

    /// The next x as a sum of this one, the finished picture as the model
    /// sees it now and as it saw it a step ago, and fresh noise.
    pub const Go = struct {
        x: f32,
        clean: f32,
        before: f32 = 0,
        noise: f32 = 0,

        pub fn of(sampler: Sampler, last: f32, level: f32, next: f32) Go {
            const plain: Go = .{ .x = next / level, .clean = 1 - next / level };
            if (next == 0) return plain;
            switch (sampler) {
                .euler => return plain,
                .unipc => unreachable,
                .euler_a => {
                    // Further down than wanted, and up again with new noise.
                    const down = next * next / level;
                    const up = (1 - next) / (1 - down);
                    return .{ .x = up * down / level, .clean = up * (1 - down / level), .noise = @sqrt(@max(0, next * next - down * down * up * up)) };
                },
                .dpm_2m, .dpm_2m_sde => {
                    // How much the way so far bends, for the second order.
                    const bend = if (last >= 1 or last <= level) 0 else (side(next) - side(level)) / (side(level) - side(last)) / 2;
                    if (sampler == .dpm_2m) {
                        const amount = 1 - next / level;
                        return .{ .x = plain.x, .clean = amount * (1 + bend), .before = -amount * bend };
                    }
                    // SDE-DPM-Solver++(2M) of Lu et al., "DPM-Solver++",
                    // as in diffusers; `down` is e to the -h.
                    const down = (1 - level) * next / (level * (1 - next));
                    const amount = (1 - next) * (1 - down * down);
                    return .{ .x = plain.x * down, .clean = amount * (1 + bend), .before = -amount * bend, .noise = next * @sqrt(1 - down * down) };
                },
            }
        }
        /// euler_a for a model whose noise is added to the picture as it is:
        /// Karras et al.'s sigma is l / (1 - l) here, and all is divided by
        /// 1 + sigma. As diffusers' EulerAncestralDiscreteScheduler.
        fn upAgain(level: f32, next: f32) Go {
            const from = @as(f64, level) / (1 - @as(f64, level));
            const to = @as(f64, next) / (1 - @as(f64, next));
            // Straight on to `down`, and up from there with new noise.
            const down = to * to / from;
            const up = @sqrt(@max(0, to * to - down * down));
            return .{
                .x = @floatCast(down / from * (1 + from) / (1 + to)),
                .clean = @floatCast((1 - down / from) / (1 + to)),
                .noise = @floatCast(up / (1 + to)),
            };
        }
        fn side(l: f32) f32 {
            return @log((1 - l) / l);
        }
    };
};

/// For each place of the latents the noise under which it may change. A place
/// changes if any of its pixels may, and those around it the later the
/// farther they are.
pub fn freed(mask: []const u8, wide: usize, join: Join, far: []u16, out: []f32) void {
    const across = wide / vae.factor;
    @memset(far, 60000);
    for (mask, 0..) |m, i| if (m != 0) {
        far[i / wide / vae.factor * across + (i % wide) / vae.factor] = 0;
    };
    distances(far, across);
    const soft: f32 = @floatFromInt(join.soft);
    for (far, out) |f, *o| {
        const d = @as(f32, @floatFromInt(f)) / 3;
        o.* = if (d == 0) 2 else if (d > soft) -1 else 1 - (1 - join.low) * d / soft;
    }
}

/// What a model painted, as the wish wants it, to RGBA. `far` and `cells` are
/// room to work in.
pub fn toPicture(pixels: []f32, wish: *const Wish, far: []u16, cells: []f32, out: []u8) Error!void {
    // Damaged numbers must not pass for a picture.
    for (pixels) |v| if (std.math.isNan(v)) return error.Card;
    if (wish.light) sameLight(pixels, wish.source.?[0..pixels.len], wish.wide, cells);
    if (wish.mask) |m| keepSource(pixels, wish, m, far);
    for (0..pixels.len / 3) |i| {
        for (pixels[i * 3 ..][0..3], out[i * 4 ..][0..3]) |v, *o| o.* = @intFromFloat(@round((std.math.clamp(v, -1, 1) + 1) * 127.5));
        out[i * 4 + 3] = 255;
    }
}

/// Outside the soft edge stand the source's own pixels.
fn keepSource(pixels: []f32, wish: *const Wish, m: []const u8, whole_far: []u16) void {
    const wide: usize = wish.wide;
    const count = wide * wish.high;
    const far = whole_far[0..count];
    for (far, m[0..count]) |*f, x| f.* = if (x != 0) 0 else 60000;
    distances(far, wide);
    const join = wish.join;
    const reach: f32 = @floatFromInt(@max(1, join.soft * vae.factor));
    const fade: f32 = @floatFromInt(std.math.clamp(join.fade, 1, @max(1, join.soft)) * vae.factor);
    for (far, 0..) |f, i| {
        const from_mask = @as(f32, @floatFromInt(f)) / 3;
        const wide_part = smooth(from_mask / reach);
        const part = smooth((from_mask - reach) / fade + 1);
        for (pixels[i * 3 ..][0..3], wish.source.?[i * 3 ..][0..3]) |*p, s| {
            if (from_mask >= reach) {
                p.* = s;
                continue;
            }
            var v = std.math.clamp(p.*, -1, 1);
            // Small differences, as in a sky, go over slowly; large ones
            // are things, and a slow change would make them glassy.
            v += wide_part * std.math.clamp(s - v, -small, small);
            p.* = v + part * (s - v);
        }
    }
}
const small = 10.0 / 127.5;

const cell = 32;
pub const max_cells = (max_side / cell) * (max_side / cell);

/// Adds to `pixels` what they differ from `from` by on average over cells,
/// without a step from one cell to the next.
fn sameLight(pixels: []f32, from: []const f32, wide: usize, cells: []f32) void {
    const high = pixels.len / 3 / wide;
    const across = (wide + cell - 1) / cell;
    const down = (high + cell - 1) / cell;
    const c = cells[0 .. across * down * 3];
    @memset(c, 0);
    for (0..high) |y| for (0..wide) |x| {
        const i = (y * wide + x) * 3;
        for (c[(y / cell * across + x / cell) * 3 ..][0..3], pixels[i..][0..3], from[i..][0..3]) |*sum, p, s| sum.* += s - p;
    };
    for (0..down) |v| for (0..across) |u| {
        const n: f32 = @floatFromInt(@as(usize, @min(cell, high - v * cell)) * @min(cell, wide - u * cell));
        for (c[(v * across + u) * 3 ..][0..3]) |*sum| sum.* /= n;
    };
    for (0..high) |y| {
        const v = between(y, down);
        for (0..wide) |x| {
            const u = between(x, across);
            for (pixels[(y * wide + x) * 3 ..][0..3], 0..) |*p, k| {
                const top = c[(v.a * across + u.a) * 3 + k] * (1 - u.t) + c[(v.a * across + u.b) * 3 + k] * u.t;
                const low = c[(v.b * across + u.a) * 3 + k] * (1 - u.t) + c[(v.b * across + u.b) * 3 + k] * u.t;
                p.* += top * (1 - v.t) + low * v.t;
            }
        }
    }
}
/// The two cells whose centres a pixel lies between.
fn between(x: usize, count: usize) struct { a: usize, b: usize, t: f32 } {
    const at = (@as(f32, @floatFromInt(x)) + 0.5) / cell - 0.5;
    if (at <= 0) return .{ .a = 0, .b = 0, .t = 0 };
    const a = @min(count - 1, @as(usize, @intFromFloat(at)));
    return .{ .a = a, .b = @min(count - 1, a + 1), .t = at - @as(f32, @floatFromInt(a)) };
}

test "light comes from the source, detail stays" {
    var pixels: [80 * 48 * 3]f32 = undefined;
    var from: [80 * 48 * 3]f32 = undefined;
    for (&pixels, &from, 0..) |*p, *s, i| {
        const detail: f32 = if ((i / 3) % 2 == 0) 0.1 else -0.1;
        p.* = 0.2 + detail;
        s.* = 0.5;
    }
    var cells: [3 * 2 * 3]f32 = undefined;
    sameLight(&pixels, &from, 80, &cells);
    for (pixels, 0..) |p, i| try std.testing.expectApproxEqAbs(@as(f32, if ((i / 3) % 2 == 0) 0.6 else 0.4), p, 1e-5);
}

const look = @import("look.sig");

/// 0 to 1 without a bend at the ends.
pub fn smooth(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

/// From each place to the nearest that is 0, in thirds of a place: steps to
/// the side count 3, across 4.
pub fn distances(far: []u16, wide: usize) void {
    const high = far.len / wide;
    for (0..high) |y| for (0..wide) |x| {
        const f = &far[y * wide + x];
        if (x != 0) f.* = @min(f.*, far[y * wide + x - 1] + 3);
        if (y == 0) continue;
        const above = far[(y - 1) * wide ..][0..wide];
        f.* = @min(f.*, above[x] + 3);
        if (x != 0) f.* = @min(f.*, above[x - 1] + 4);
        if (x + 1 != wide) f.* = @min(f.*, above[x + 1] + 4);
    };
    for (0..high) |v| for (0..wide) |u| {
        const y = high - 1 - v;
        const x = wide - 1 - u;
        const f = &far[y * wide + x];
        if (x + 1 != wide) f.* = @min(f.*, far[y * wide + x + 1] + 3);
        if (v == 0) continue;
        const under = far[(y + 1) * wide ..][0..wide];
        f.* = @min(f.*, under[x] + 3);
        if (x + 1 != wide) f.* = @min(f.*, under[x + 1] + 4);
        if (x != 0) f.* = @min(f.*, under[x - 1] + 4);
    };
}

fn toTokens(places: []const f32, out: []f32, high: usize, wide: usize) void {
    for (0..high) |y| for (0..wide) |x| {
        const at = (y / 2 * (wide / 2) + x / 2) * 4 + (y % 2) * 2 + x % 2;
        out[at * deep ..][0..deep].* = places[(y * wide + x) * deep ..][0..deep].*;
    };
}
fn toPlaces(tokens: []const f32, out: []f32, high: usize, wide: usize) void {
    for (0..high) |y| for (0..wide) |x| {
        const at = (y / 2 * (wide / 2) + x / 2) * 4 + (y % 2) * 2 + x % 2;
        out[(y * wide + x) * deep ..][0..deep].* = tokens[at * deep ..][0..deep].*;
    };
}

test "places and tokens" {
    var a: [4 * 6 * deep]f32 = undefined;
    for (&a, 0..) |*x, i| x.* = @floatFromInt(i);
    var b: [a.len]f32 = undefined;
    var c: [a.len]f32 = undefined;
    toTokens(&a, &b, 4, 6);
    // Second token, its third place: line 1, column 2.
    try std.testing.expectEqual(a[(1 * 6 + 2) * deep], b[(1 * 4 + 2) * deep]);
    toPlaces(&b, &c, 4, 6);
    try std.testing.expectEqualSlices(f32, &a, &c);
}

test "sizes" {
    try std.testing.expect(sizeFits(1024, 1024) and sizeFits(2048, 2048) and sizeFits(256, 256));
    try std.testing.expect(!sizeFits(1000, 1024) and !sizeFits(240, 512) and !sizeFits(2064, 512));
}

test "how far it is to the mask" {
    var far: [7 * 9]u16 = @splat(60000);
    far[3 * 9 + 4] = 0;
    distances(&far, 9);
    for (0..7) |y| for (0..9) |x| {
        const down = if (y > 3) y - 3 else 3 - y;
        const side = if (x > 4) x - 4 else 4 - x;
        try std.testing.expectEqual(3 * @max(down, side) + @min(down, side), far[y * 9 + x]);
    };
}

test "samplers keep a finished picture and its noise in step" {
    // Whatever the way of going, x = (1 - level) * picture + level * noise
    // must hold for a model that is always right.
    for (std.enums.values(Sampler)) |sampler| for ([_]bool{ false, true }) |exploding| {
        if (sampler == .unipc or (exploding and sampler != .euler_a)) continue;
        const go: Walk.Go = if (exploding) .upAgain(0.8, 0.6) else .of(sampler, 0.9, 0.8, 0.6);
        const picture = 2.0;
        const noise = -1.0;
        const got = go.x * (0.2 * picture + 0.8 * noise) + (go.clean + go.before) * picture;
        const left = @sqrt(0.6 * 0.6 - go.noise * go.noise);
        try std.testing.expectApproxEqAbs(0.4 * picture + left * noise, got, 1e-5);
    };
    try std.testing.expectEqual(0, Walk.Go.of(.dpm_2m, 0.5, 0.3, 0).x);
    // UniPC, from the start on, where there is nothing but noise.
    for ([_][3]f32{ .{ 0, 1, 0.8 }, .{ 1, 0.9, 0.8 }, .{ 0.9, 0.8, 0.6 }, .{ 0.8, 0.6, 0 } }) |l| {
        const go = schedule.UniPc.predict(l[0], l[1], l[2]);
        try std.testing.expectApproxEqAbs(1 - l[2], go.x * (1 - l[1]) + go.now + go.before, 1e-5);
        try std.testing.expectApproxEqAbs(l[2], go.x * l[1], 1e-6);
    }
    for ([_][3]f32{ .{ 0, 1, 0.8 }, .{ 0, 0.8, 0.6 }, .{ 1, 0.9, 0.8 }, .{ 0.9, 0.8, 0.6 } }) |l| {
        const back = schedule.UniPc.correct(l[0], l[1], l[2]);
        try std.testing.expectApproxEqAbs(1 - l[2], back.last * (1 - l[1]) + back.now + back.before + back.older, 1e-5);
        try std.testing.expectApproxEqAbs(l[2], back.last * l[1], 1e-6);
    }
}

test "parts cover a side and count 1 together" {
    for (min_side / grid..max_side / grid + 1) |whole| {
        const c: Cover = .of(whole);
        try std.testing.expect(c.side <= Cover.most and c.start(c.count - 1) + c.side == whole);
        for (0..whole) |at| {
            var sum: f32 = 0;
            for (0..c.count) |n| sum += c.weight(n, at);
            try std.testing.expectApproxEqAbs(1, sum, 1e-5);
        }
    }
}
