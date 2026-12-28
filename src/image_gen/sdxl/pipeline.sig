//! A picture by Stable Diffusion XL from beginning to end. The calls are
//! those of image_gen/pipeline.sig, and so is the wish; what is said about it
//! there holds here, too, unless a word says otherwise.
const std = @import("std");
const device = @import("../device.sig");
const nn = @import("../nn.sig");
const plain = @import("../plain.sig");
const weights = @import("../weights.sig");
const clip = @import("../clip_words.sig");
const common = @import("../pipeline.sig");
const noises = @import("../schedule.sig");
const enlarge = @import("../enlarge.sig");
const vae = @import("../vae.sig");
const files_ = @import("files.sig");
const words = @import("words.sig");
const text = @import("text.sig");
const unet = @import("unet.sig");
const adapters = @import("adapter.sig");
const lora = @import("lora.sig");
const schedule = @import("schedule.sig");
const Device = device.Device;
pub const Error = nn.Error;
pub const Wish = common.Wish;
pub const Keep = common.Keep;

/// Width and height are multiples of this: the picture is halved twice on
/// its way through the model.
pub const grid = vae.factor * unet.step_side;
pub const min_side = common.min_side;
pub const max_side = common.max_side;
pub const max_pixels = common.max_pixels;
/// Made for 1024 x 1024 and other shapes with as many pixels.
pub const usual_pixels = 1216 * 1024;
pub const max_steps = schedule.max_steps;
pub const max_loras = lora.max_files;
const deep = unet.deep;
const max_places = max_pixels / (vae.factor * vae.factor);
const max_words = words.max_pieces * words.length;
const Cover = common.CoverOf(grid);

/// Beside the matrices: gains, biases, the words.
const small_room = 32 << 20;
const least_work = 800 << 20;
const most_work = 1900 << 20;
/// Of the processor's memory: the dictionary and the text encoders' work.
pub const text_bytes = text.work_bytes + (8 << 20);

pub const Files = struct {
    /// sd_xl_base_1.0_0.9vae.safetensors, or another build of the same parts.
    model: []const u8,
    /// The first of these, if `model` has the picture model alone.
    others: ?[]const u8 = null,
    /// tokenizer/merges.txt
    merges: []const u8,
    size: ?[2]u32 = null,
    beyond: bool = false,
};
/// Room that every family of models needs, but only one at a time.
pub const Room = struct {
    text: []align(4096) u8,
    pixels: *[max_pixels * 3]f32,
    far: *[max_pixels]u16,
};
/// How a prompt is read.
pub const Reading = struct {
    /// Whether brackets are weights; see words.sig.
    brackets: bool = true,
    /// Which layer of the text encoders is read, counted from the last, up to
    /// `max_skip`: "clip skip". The model was made with 2; 1 is taken as that.
    skip: u32 = 1,
    taught: []const words.Taught = &.{},
};
pub const max_skip = text.max_skip;

/// A prompt as the model takes it.
const Said = struct {
    count: usize = 0,
    /// On the device, in the products' kind.
    at: u64 = 0,
    pooled: [text.pooled_wide]f32 = undefined,
    label: [text.pooled_wide]f32 = undefined,
};

pub fn sizeFits(wide: u32, high: u32) bool {
    return wide % grid == 0 and high % grid == 0 and common.sizeFits(wide, high);
}

pub const Pipeline = struct {
    d: Device = undefined,
    parts: files_.Parts = .{},
    net: unet.Unet = .{},
    /// What follows another picture, after `guided`.
    adapter: adapters.Adapter = .{},
    has_adapter: bool = false,
    /// What it saw in that picture; it lies where work starts.
    extra: ?unet.Extra = null,
    extra_bytes: u64 = 0,
    room: Room = undefined,
    dictionary: clip.Words = undefined,
    worker: plain.Worker = undefined,
    /// For the words, and for those to leave out.
    said: [2]Said = @splat(.{}),

    /// Where work starts.
    work: u64 = 0,
    whole: u64 = 0,
    /// Work that must fit beside the matrices that are kept.
    wanted: u64 = least_work,
    needed: u64 = 0,
    how: Keep = .all,
    checked: bool = false,

    high: usize = 0,
    wide: usize = 0,
    /// What the model sees at a time, in units of `grid`.
    down: Cover = undefined,
    across: Cover = undefined,
    wish: Wish = .{ .wide = 0, .high = 0 },
    level_room: [2 * max_steps + 1]f32 = undefined,
    levels: []const f32 = &.{},
    redraws: u32 = 0,
    known: usize = 0,
    now: unet.Time = undefined,
    /// What a latent of one place looks like: each of the four, and nothing.
    colours: [deep + 1][3]f32 = undefined,

    /// [place][channel]
    x: [max_places * deep]f32 = undefined,
    seen: [max_places * deep]f32 = undefined,
    way: [max_places * deep]f32 = undefined,
    left: [max_places * deep]f32 = undefined,
    noise: [max_places * deep]f32 = undefined,
    source: [max_places * deep]f32 = undefined,
    before: [max_places * deep]f32 = undefined,
    older: [max_places * deep]f32 = undefined,
    plain: [max_places * deep]f32 = undefined,
    part_x: [part_numbers]f32 = undefined,
    part_way: [part_numbers]f32 = undefined,
    free: [max_places]f32 = undefined,
    cells: [common.max_cells * 3]f32 = undefined,
    encoded: [max_words * text.wide]f32 = undefined,

    const part_numbers = Cover.most * Cover.most * unet.step_side * unet.step_side * deep;

    fn workBytes(self: *const Pipeline, d: *const Device, wide: u32, high: u32) u64 {
        const h = high / vae.factor;
        const w = wide / vae.factor;
        return @max(self.net.stepBytes(d, h, w), vae.Vae.decodeBytes(d, h, w));
    }
    pub fn holds(self: *const Pipeline, size: [2]u32) bool {
        return self.d.card == null or self.d.base + self.d.size - self.net.first >= self.workBytes(&self.d, size[0], size[1]);
    }

    /// `memory`: for the processor alone, in place of a card's; without any it
    /// takes what it needs.
    pub fn open(self: *Pipeline, files: Files, pool: anytype, card: ?*device.Card, memory: []align(4096) u8, room: Room, how: Keep) Error!void {
        self.said = @splat(.{});
        self.how = how;
        self.room = room;
        self.wanted = least_work;
        self.checked = false;
        self.net.changes.count = 0;
        self.has_adapter = false;
        self.extra = null;
        self.extra_bytes = 0;
        weights.file_name = "merges.txt";
        self.worker = .{ .pool = pool, .memory = room.text };
        self.dictionary = try .open(&self.worker, files.merges);
        weights.file_name = "the model's file";
        try self.parts.open(files.model, files.others);
        if (card) |c| {
            const free = (try c.memory()).free;
            const probe: Device = .{ .card = c, .pool = pool, .operand = .f16 };
            const work = if (files.size) |s| @max(least_work, self.workBytes(&probe, s[0], s[1])) else least_work;
            self.needed = small_room + work + common.spare;
            if (free < self.needed and !files.beyond) return error.OutOfMemory;
            const all = (if (how == .all) unet.Unet.matrixBytes(&self.parts.unet) else 0) + small_room + @max(most_work, work);
            const got = if (files.beyond) all else @min(free - common.spare, all);
            errdefer self.needed = got + common.spare;
            self.d = try .onCard(pool, c, got);
            // What the model is published in; its heads are too narrow for bf16.
            self.d.operand = .f16;
        } else self.d = if (memory.len == 0) try .reserving(pool) else .onProcessor(pool, memory);
        errdefer self.d.close();
        for (&self.said) |*s| s.at = try self.d.take(max_words * text.wide * device.width(self.d.operand));
        try self.net.place(&self.d, &self.parts.unet);
        self.whole = self.d.size;
        self.settle();
    }
    /// The file of the net that follows another picture; it stays open until
    /// `close`.
    pub fn guided(self: *Pipeline, bytes: []const u8) Error!void {
        weights.file_name = "canny-adapter.safetensors";
        self.has_adapter = false;
        try self.adapter.open(bytes);
        try self.adapter.file.check(self.d.pool);
        self.has_adapter = true;
    }
    pub fn close(self: *Pipeline) void {
        self.d.close();
    }
    fn settle(self: *Pipeline) void {
        self.work = self.net.keep(&self.d, self.how == .all, self.wanted);
        self.d.used = self.work;
    }
    pub fn load(self: *Pipeline) Error!bool {
        weights.file_name = "the model's file";
        return self.net.load(&self.d, !self.checked);
    }
    pub fn loaded(self: *const Pipeline) f32 {
        return self.net.part();
    }

    /// Lets matrices give way until `bytes` of work fit, and brings them back
    /// when less is enough again.
    fn makeRoom(self: *Pipeline, bytes: u64) Error!void {
        self.needed = self.net.first - self.d.base + bytes + common.spare;
        if (self.d.card == null) return if (self.d.size - self.work < bytes) error.OutOfMemory else {};
        const wanted = @max(least_work, bytes);
        if (self.d.size - self.work >= bytes and wanted >= self.wanted) return;
        self.wanted = wanted;
        self.settle();
        if (self.d.size - self.work < bytes) {
            self.wanted = least_work;
            self.settle();
            return error.OutOfMemory;
        }
        while (try self.load()) {}
    }
    /// Makes room for `bytes` of work, if need be where matrices were.
    fn clear(self: *Pipeline, bytes: u64) Error!void {
        self.d.used = self.work;
        if (self.d.size - self.work >= bytes) return;
        self.needed = self.net.first -| self.d.base + bytes + common.spare;
        if (self.d.card == null or bytes > self.d.base + self.d.size - self.net.first) return error.OutOfMemory;
        self.d.used = std.mem.alignBackward(u64, self.d.size - bytes, 256);
        self.net.yield(&self.d, self.d.base + self.d.used);
    }
    fn back(self: *Pipeline) Error!void {
        self.d.used = self.work;
        while (try self.load()) {}
    }

    /// The LoRA files to use from now on; `load` makes the matrices they
    /// change. The files stay open. With an error there are none.
    pub fn change(self: *Pipeline, files: []const []const u8, beside: []const []const u8, strengths: []const f32, bad: *usize) lora.Error!void {
        const set = &self.net.changes;
        for (&self.said) |*s| s.count = 0;
        // Those of the files before, and then those of the new ones.
        self.net.touched();
        set.count = 0;
        for (files, beside, strengths, 0..) |f, settings, s, i| {
            bad.* = i;
            try set.files[i].open(&self.parts, f, settings);
            set.strengths[i] = s;
        }
        set.count = files.len;
        self.net.changed(self.d.pool);
    }

    // ── Words ───────────────────────────────────────────────────────────────

    fn stopped(context: ?*anyopaque, _: u32) bool {
        const self: *const Pipeline = @ptrCast(@alignCast(context.?));
        return self.d.stop.now();
    }
    pub const ReadError = Error || error{ TooLong, NotText };
    /// Reads the prompt. True: it was too long, its end was left out.
    pub fn read(self: *Pipeline, prompt: []const u8, how: Reading) ReadError!bool {
        return self.take(&self.said[0], prompt, how, false);
    }
    /// The same for what to leave out. Without words the model gets nothing
    /// at all to read, as it was trained.
    pub fn readLeft(self: *Pipeline, prompt: []const u8, how: Reading) ReadError!bool {
        return self.take(&self.said[1], prompt, how, std.mem.trim(u8, prompt, " \t\r\n").len == 0);
    }
    fn take(self: *Pipeline, said: *Said, prompt: []const u8, how: Reading, nothing: bool) ReadError!bool {
        said.count = 0;
        if (prompt.len > words.max_text) return error.TooLong;
        if (!std.unicode.utf8ValidateSlice(prompt)) return error.NotText;
        const p = words.read(&self.dictionary, how.taught, prompt, how.brackets) orelse return error.TooLong;
        if (!self.checked) {
            weights.file_name = "the model's file";
            try self.parts.small.check(self.d.pool);
            try self.parts.large.check(self.d.pool);
            try self.parts.vae.file.check(self.d.pool);
            try self.net.checkRest(self.d.pool);
            try self.learnColours();
            self.checked = true;
        }
        const count = p.count * words.length;
        const out = self.encoded[0 .. count * text.wide];
        if (nothing) {
            @memset(out, 0);
            @memset(&said.pooled, 0);
        } else {
            self.worker.watch = .{ .context = self, .ask = &stopped };
            const encoder: text.Encoder = .{ .w = &self.worker, .parts = &self.parts, .changes = &self.net.changes, .taught = how.taught };
            try encoder.run(&p, @max(text.usual_skip, how.skip), out, &said.pooled);
            for ([_]*const plain.File{ &self.parts.small, &self.parts.large }) |f| for (f.index.tensors) |*t| {
                if (f.index.view(t.name)) |v| device.Pages.done(v.data);
            };
        }
        self.d.used = self.work;
        const raw = try self.d.take(out.len * 4);
        try self.d.put(raw, std.mem.sliceAsBytes(out));
        try self.d.run(.convert, out.len, .{ .p = .{ raw, said.at, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(self.d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.d.breathe();
        self.d.used = self.work;
        said.count = count;
        return p.cut;
    }

    /// What each latent does to the colour of a picture, seen from plain ones
    /// that the decoder paints: for glances on the way.
    fn learnColours(self: *Pipeline) Error!void {
        const side = 8;
        var latents: [side * side * deep]f32 = undefined;
        const pixels = side * side * vae.factor * vae.factor;
        const out = self.room.pixels[0 .. pixels * 3];
        self.colours = @splat(@splat(0));
        for (0..2 * deep + 1) |k| {
            const by: f32 = if (k == 2 * deep) 0 else if (k % 2 == 0) 1 else -1;
            for (&latents, 0..) |*x, i| x.* = if (i % deep == k / 2) by else 0;
            self.d.used = self.work;
            try self.parts.vae.decode(&self.d, &latents, side, side, out);
            var sum: [3]f64 = @splat(0);
            for (out, 0..) |v, i| sum[i % 3] += v;
            for (&self.colours[k / 2], sum) |*c, s| c.* += @floatCast(s / pixels * if (by == 0) @as(f64, 1) else by * 0.5);
        }
        self.d.used = self.work;
    }

    // ── A picture ───────────────────────────────────────────────────────────

    pub fn begin(self: *Pipeline, wish: Wish) Error!void {
        self.extra = null;
        self.extra_bytes = if (wish.guide == null) 0 else adapters.Adapter.bytesFor(wish.high / vae.factor, wish.wide / vae.factor);
        try self.prepare(wish);
        const g = wish.guide orelse return;
        self.d.used = self.work;
        self.extra = try self.adapter.run(&self.d, g.pixels, self.high, self.wide, g.strength);
    }
    fn prepare(self: *Pipeline, wish: Wish) Error!void {
        std.debug.assert(sizeFits(wish.wide, wish.high) and wish.plan.steps >= 1 and wish.plan.steps <= max_steps and self.said[0].count != 0);
        std.debug.assert((wish.guidance.amount == 0 or self.said[1].count != 0) and (wish.guide == null or (self.has_adapter and !wish.parts)));
        const old = [2]usize{ self.high, self.wide };
        self.wish = wish;
        self.high = wish.high / vae.factor;
        self.wide = wish.wide / vae.factor;
        const high = self.high;
        const wide = self.wide;
        self.down = .of(wish.high / grid);
        self.across = .of(wish.wide / grid);
        if (!wish.parts) {
            self.down = .{ .whole = self.down.whole, .side = self.down.whole, .count = 1 };
            self.across = .{ .whole = self.across.whole, .side = self.across.whole, .count = 1 };
        }
        const seen_high: u32 = @intCast(self.down.side * grid);
        const seen_wide: u32 = @intCast(self.across.side * grid);
        self.d.used = self.work;
        const own = if (wish.guide == null) 0 else adapters.Adapter.workBytes(&self.d, high, wide);
        try self.makeRoom(@max(own, self.net.stepBytes(&self.d, seen_high / vae.factor, seen_wide / vae.factor)) + self.extra_bytes);
        for (&self.said) |*s| if (s.count != 0) self.net.label(&s.pooled, seen_high, seen_wide, &s.label);
        self.redraws = 0;
        self.known = 0;

        var once: [max_steps + 1]f32 = undefined;
        const strength = if (wish.source == null) 1 else wish.strength;
        const levels = schedule.levels(wish.plan, strength, if (wish.source == null) null else wish.first, &once);
        if (wish.mask != null) {
            self.levels = wish.join.again(levels, &self.level_room);
        } else {
            @memcpy(self.level_room[0..levels.len], levels);
            self.levels = self.level_room[0..levels.len];
        }

        const n = high * wide * deep;
        noises.noise(wish.seed, self.noise[0..n]);
        if (wish.variation != 0) noises.blend(self.noise[0..n], wish.variation_seed, wish.variation);
        const first = self.levels[0];
        const pixels = wish.source orelse {
            // As much noise as if nothing were under it.
            const s = schedule.sigmaOf(first);
            const by: f32 = @floatCast(@sqrt(1 + s * s) / (1 + s));
            for (self.x[0..n], self.noise[0..n]) |*x, z| x.* = by * z;
            return;
        };
        if (wish.latents) {
            enlarge.resize(.bicubic, deep, self.before[0 .. old[0] * old[1] * deep], old[0], old[1], self.source[0..n], high, wide, &self.older);
        } else {
            try self.clear(vae.Vae.encodeBytes(&self.d, high, wide));
            try self.parts.vae.encode(&self.d, pixels, high, wide, self.source[0..n]);
            try self.back();
        }
        if (wish.mask) |m| common.freed(m, wish.wide, wish.join, self.room.far[0 .. high * wide], self.free[0 .. high * wide]);
        for (self.x[0..n], self.noise[0..n], self.source[0..n]) |*x, z, s| x.* = first * z + (1 - first) * s;
    }
    pub fn steps(self: *const Pipeline) usize {
        return self.levels.len - 1;
    }

    /// The noise the model sees in `seen`, at a trained time.
    fn guess(self: *Pipeline, time: f64, said: *const Said, more: ?unet.Extra, out: []f32) Error!void {
        const unit = unet.step_side;
        self.net.time(self.d.pool, time, &said.label, &self.now);
        if (self.down.count == 1 and self.across.count == 1) {
            self.d.used = self.work + self.extra_bytes;
            return self.net.step(&self.d, self.seen[0..out.len], self.high, self.wide, &self.now, said.at, said.count, if (more) |*e| e else null, out);
        }
        const high = self.down.side * unit;
        const wide = self.across.side * unit;
        const line = wide * deep;
        @memset(out, 0);
        for (0..self.down.count) |v| for (0..self.across.count) |u| {
            const top = self.down.start(v) * unit;
            const start = self.across.start(u) * unit;
            for (0..high) |y| @memcpy(self.part_x[y * line ..][0..line], self.seen[((top + y) * self.wide + start) * deep ..][0..line]);
            self.d.used = self.work;
            try self.net.step(&self.d, self.part_x[0 .. high * line], high, wide, &self.now, said.at, said.count, null, self.part_way[0 .. high * line]);
            for (0..high) |y| for (0..wide) |x| {
                const by = self.down.weight(v, (top + y) / unit) * self.across.weight(u, (start + x) / unit);
                for (out[((top + y) * self.wide + start + x) * deep ..][0..deep], self.part_way[(y * wide + x) * deep ..][0..deep]) |*sum, e| sum.* += by * e;
            };
        };
    }

    pub fn step(self: *Pipeline, i: usize) Error!void {
        const n = self.high * self.wide * deep;
        const sigma = schedule.sigmaOf(self.levels[i]);
        const time = schedule.timeOf(self.levels[i]);
        // The model wants numbers as large at every level.
        const by: f32 = @floatCast((1 + sigma) / @sqrt(1 + sigma * sigma));
        for (self.seen[0..n], self.x[0..n]) |*s, x| s.* = by * x;
        const more: ?unet.Extra = if (self.wish.guide) |g| (if (g.at(i, self.steps())) self.extra else null) else null;
        try self.guess(time, &self.said[0], more, self.way[0..n]);
        const guidance = self.wish.guidance;
        if (guidance.at(i, self.steps())) {
            try self.guess(time, &self.said[1], more, self.left[0..n]);
            noises.guide(self.way[0..n], self.left[0..n], guidance.amount, guidance.rescale);
        }
        // From the noise in it to the way to the picture: with X = (1 + s) x
        // and the picture X - s e, it is (picture - x) (1 + s) / s.
        const whole: f32 = @floatCast(1 + sigma);
        for (self.way[0..n], self.x[0..n]) |*w, x| w.* = whole * (x - w.*);
        self.advance(i);
    }
    /// The rest of a step. Nothing here needs the model.
    pub fn advance(self: *Pipeline, i: usize) void {
        const n = self.high * self.wide * deep;
        (common.Walk{
            .sampler = self.wish.sampler,
            .seed = self.wish.seed,
            .levels = self.levels,
            .deep = deep,
            .free = if (self.wish.mask != null) &self.free else null,
            .exploding = true,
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
        const n = self.high * self.wide * deep;
        @memcpy(self.plain[0..n], self.x[0..n]);
        try self.clear(vae.Vae.decodeBytes(&self.d, self.high, self.wide));
        const pixels = self.room.pixels[0 .. @as(usize, self.wish.wide) * self.wish.high * 3];
        try self.parts.vae.decode(&self.d, self.plain[0..n], self.high, self.wide, pixels);
        try self.back();
        try common.toPicture(pixels, &self.wish, self.room.far, &self.cells, out);
    }

    /// What the last step took for the finished picture, two pixels a side for
    /// each place, RGBA.
    pub fn glance(self: *const Pipeline, out: []u8) struct { wide: usize, high: usize } {
        const wide = self.wide * 2;
        const high = self.high * 2;
        for (0..high) |y| for (0..wide) |x| {
            // The place, and those next to it on this pixel's side.
            const v = y / 2;
            const u = x / 2;
            const below = if (y % 2 == 0) v -| 1 else @min(v + 1, self.high - 1);
            const beside = if (x % 2 == 0) u -| 1 else @min(u + 1, self.wide - 1);
            const o = out[(y * wide + x) * 4 ..][0..4];
            o[3] = 255;
            var latent: [deep]f32 = undefined;
            for (&latent, 0..) |*l, c| {
                const near = self.before[(v * self.wide + u) * deep + c] * 0.75 + self.before[(v * self.wide + beside) * deep + c] * 0.25;
                const far = self.before[(below * self.wide + u) * deep + c] * 0.75 + self.before[(below * self.wide + beside) * deep + c] * 0.25;
                l.* = near * 0.75 + far * 0.25;
            }
            for (o[0..3], 0..) |*p, k| {
                var sum = self.colours[deep][k];
                for (latent, self.colours[0..deep]) |l, colour| sum += l * colour[k];
                p.* = @intFromFloat(@round((std.math.clamp(sum, -1, 1) + 1) * 127.5));
            }
        };
        return .{ .wide = wide, .high = high };
    }
};
