//! The whole way from a description and lyrics to a song: files, memory,
//! and the stages, each with only its own networks on the card.
//!
//!   song     planner -> reader, conditions -> hints -> painter -> mouth
//!   again,   ear -> reader, conditions -> painter -> mouth, and the old
//!   extend   sound where it is to stay
//!   cover    ear -> hints of the old song -> as a new one
//!
//! Prompts and numbers after ACE-Step 1.5 (MIT License, Copyright (c) 2026
//! ACEStep), acestep/constants.py and acestep/core/generation/handler/.
const std = @import("std");
const gen = @import("image_gen");
const cards = @import("../cards.sig");
const network = @import("../network.sig");
const pth = @import("../pth.sig");
const words = @import("words.sig");
pub const planner = @import("planner.sig");
pub const painter = @import("painter.sig");
pub const stereo = @import("stereo.sig");
pub const path = @import("path.sig");
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;
const latents = stereo.latents;
const wide = painter.wide;

pub const Error = network.Error || planner.Error || pth.Error || words.Error;

pub const rate = stereo.rate;
pub const max_seconds = planner.max_seconds;
pub const min_seconds = planner.min_seconds;
pub const max_rows = max_seconds * stereo.rows_per_second;
/// The painter knows nothing shorter.
const min_rows = 128;
/// What the reader was taught with; longer descriptions are cut.
const text_tokens = 256;
const lyric_tokens = 2048;
pub const max_ranges = 8;
/// Samples over which old sound runs into new one.
const fade_samples = rate / 40;
/// Memory of the card that is left to others.
pub const spare = 200 << 20;
pub const no_words = "[Instrumental]";

const make_text = "Fill the audio semantic mask based on the given conditions:";
const make_again = "Repaint the mask area based on the given conditions:";
const make_hinted = "Generate audio semantic tokens based on the given conditions:";

pub const Files = struct { tokenizer: []const u8, reader: []const u8, painter: []const u8, silence: []const u8, coder: []const u8, planner: []const u8 };
pub const Way = enum { song, again, extend, cover };
/// How much the planner does.
pub const Planning = enum {
    /// The painter has the description only.
    off,
    /// Tempo, key, metre, language and a fuller description.
    fields,
    /// And the song in rough.
    full,
};
pub const Phase = enum { plan, compose, listen, read, paint, sound };
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, Phase, done: u64, total: u64) error{Cancelled}!void,
    fn now(w: Watch, phase: Phase, done: u64, total: u64) Error!void {
        return w.say(w.context, phase, done, total);
    }
};

pub const Wish = struct {
    way: Way = .song,
    caption: []const u8,
    /// `no_words` for music without a voice.
    lyrics: []const u8,
    /// What is known of the song. `seconds`: of a new one.
    fields: planner.Plan,
    planning: Planning = .full,
    /// The planner may write the description anew.
    describe: bool = true,
    guidance: f32 = 2,
    temperature: f32 = 0.85,
    top_p: f32 = 0.9,
    /// 48 kHz, left and right in turn, but for a new song.
    source: []const f32 = &.{},
    /// What is made anew, or added, in samples of the result.
    spans: []const path.Span = &.{},
    /// How long a cover goes along with the old song: 1 all the way.
    along: f32 = 0.8,
    steps: usize = 8,
    shift: f32 = 3,
    method: path.Method = .euler,
    seed: u64 = 0,
};
pub const Made = struct { plan: planner.Plan, words_cut: bool };

/// Samples of the result for one ear.
pub fn lengthOf(w: *const Wish) u64 {
    if (w.way == .song) return @as(u64, w.fields.seconds) * rate;
    var n: u64 = w.source.len / 2;
    for (w.spans) |s| n = @max(n, s.to);
    return n;
}
/// Rows of latents for so many samples: an even number.
fn rowsFor(samples: u64) usize {
    return @intCast(@max(min_rows, std.mem.alignForward(u64, (samples + stereo.hop - 1) / stereo.hop, 2)));
}

const Rows = [max_rows * latents]f32;

pub const Musician = struct {
    device: Device = undefined,
    sound: cards.Sound = undefined,
    words: words.Words = undefined,
    file: struct { reader: network.File = .{}, painter: network.File = .{}, coder: network.File = .{}, planner: network.File = .{} } = .{},
    silent: pth.File = undefined,
    eight: bool = false,

    planner: planner.Planner = .{},
    reader: painter.Reader = .{},
    conditions: painter.Conditions = .{},
    hints: painter.Hints = .{},
    painter: painter.Painter = .{},
    mouth: stereo.Mouth = .{},
    ear: stereo.Ear = .{},

    silence: Rows = undefined,
    clean: Rows = undefined,
    context: Rows = undefined,
    x: Rows = undefined,
    room: [4]Rows = undefined,
    fresh: [max_rows]bool = undefined,
    codes: [max_seconds * planner.per_second]u32 = undefined,
    ids: [painter.max_text + lyric_tokens + words.max_text]u32 = undefined,
    said: [lyric_tokens * painter.Reader.size]f32 = undefined,
    /// What is looked at: with hints, and without.
    look: [2][painter.max_conditions * wide]f32 = undefined,
    looked: [2]usize = .{ 0, 0 },
    colour: [wide]f32 = undefined,

    /// Checks the files; nothing is put on the card yet.
    pub fn open(self: *Musician, files: Files) Error!void {
        gen.weights.file_name = "tokenizer.json";
        try self.words.open(files.tokenizer);
        gen.weights.file_name = "silence_latent.pt";
        try self.silent.open(files.silence);
        const quiet = self.silent.find("") orelse return gen.weights.wrong("not one tensor", .{});
        // [1][latent][time]
        if (quiet.kind != .f32 or quiet.dims != 3 or quiet.shape[0] != 1 or quiet.shape[1] != latents or quiet.shape[2] < max_rows) return gen.weights.wrong("not {d} latents of {d} rows", .{ latents, max_rows });
        const numbers: gen.weights.Tensor = .{ .bytes = quiet.bytes, .kind = .f32, .values = quiet.values };
        for (0..latents) |c| {
            var line: [max_rows]f32 = undefined;
            numbers.read(c * quiet.shape[2], &line);
            for (line, 0..) |v, row| self.silence[row * latents + c] = v;
        }
        const parts = .{ .{ "Qwen3-Embedding-0.6B/model.safetensors", "reader" }, .{ "acestep-v15-turbo/model.safetensors", "painter" }, .{ "vae/diffusion_pytorch_model.safetensors", "coder" }, .{ "acestep-5Hz-lm-0.6B/model.safetensors", "planner" } };
        inline for (parts) |p| {
            gen.weights.file_name = p[0];
            try @field(self.file, p[1]).open(@field(files, p[1]));
        }
        // One name of each tells whether it is the file it should be.
        gen.weights.file_name = parts[0][0];
        _ = try self.file.reader.tensor("norm.weight", &.{painter.Reader.size});
        gen.weights.file_name = parts[1][0];
        _ = try self.file.painter.tensor("decoder.norm_out.weight", &.{wide});
        gen.weights.file_name = parts[2][0];
        _ = try self.file.coder.tensor("decoder.conv1.weight_v", &.{ 2048, latents, 7 });
        gen.weights.file_name = parts[3][0];
        _ = try self.file.planner.tensor("model.norm.weight", &.{planner.wide});
    }

    // ── Memory ──────────────────────────────────────────────────────────

    pub const Stage = enum { plan, read, conditions, hints, paint, mouth, ear };
    /// What a stage is measured by.
    pub const Size = struct {
        /// Tokens a line of the planner has room for, and of its prompt.
        places: u64 = 0,
        prompt: u64 = 0,
        text: u64 = painter.max_text,
        lyrics: u64 = lyric_tokens,
        rows: u64 = 0,
        listens: bool = false,
    };
    fn sizeOf(self: *Musician, w: *const Wish) Error!Size {
        var size: Size = .{
            .rows = rowsFor(lengthOf(w)),
            .listens = w.way == .cover,
            .text = text_tokens + 1,
            // (a little more, as the planner may name the language)
            .lyrics = @min(lyric_tokens, try self.lyricsOf(w.lyrics, w.fields.language.get()) + 8),
        };
        if (w.way == .song and w.planning != .off) {
            size.prompt = try self.planner.count(&self.words, w.caption, w.lyrics) + 8;
            // The planner reads its own description too.
            size.prompt += 640;
            size.places = planner.Planner.placesFor(size.prompt, if (w.planning == .full) w.fields.seconds else 0);
        }
        return size;
    }
    /// Loads a stage's networks behind what is there, or (`count`) only
    /// takes the memory for them.
    pub fn put(self: *Musician, stage: Stage, s: *const cards.Sound, size: Size, eight: bool, count: bool, say: ?*Told) Error!void {
        var l: network.Loader = .{ .s = s, .file = undefined, .count = count };
        if (say) |t| {
            l.context = t;
            l.say = &Told.values;
        }
        switch (stage) {
            .plan => {
                gen.weights.file_name = "acestep-5Hz-lm-0.6B/model.safetensors";
                l.file = &self.file.planner;
                try self.planner.load(&l, &self.words, size.places);
            },
            .read => {
                gen.weights.file_name = "Qwen3-Embedding-0.6B/model.safetensors";
                l.file = &self.file.reader;
                try self.reader.load(&l, false);
            },
            .conditions, .hints, .paint => {
                gen.weights.file_name = "acestep-v15-turbo/model.safetensors";
                l.file = &self.file.painter;
                switch (stage) {
                    .conditions => try self.conditions.load(&l),
                    .hints => try self.hints.load(&l, size.listens),
                    else => try self.painter.load(&l, size.rows, size.text + size.lyrics + 1, eight),
                }
            },
            .mouth, .ear => {
                gen.weights.file_name = "vae/diffusion_pytorch_model.safetensors";
                if (stage == .mouth) try self.mouth.load(s, &self.file.coder, count) else try self.ear.load(s, &self.file.coder, count);
            },
        }
        if (!count) try s.d.breathe();
    }
    /// The device's memory for the largest stage of this wish.
    pub fn need(self: *Musician, pool: *Pool, w: *const Wish, eight: bool) Error!u64 {
        const size = try self.sizeOf(w);
        var most: u64 = 0;
        for (std.enums.values(Stage)) |stage| {
            if (!uses(w, stage)) continue;
            // Counted by going through the same steps without a file.
            var d: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
            const s: cards.Sound = .{ .d = &d };
            try self.put(stage, &s, size, eight, true, null);
            const work = switch (stage) {
                .plan => self.planner.bytes(size.prompt),
                .read => self.reader.bytes(size.text),
                .conditions => self.conditions.bytes(@max(size.lyrics, size.text)),
                .hints => self.hints.bytes(),
                .paint => self.painter.bytes(size.text + size.lyrics + 1),
                .mouth, .ear => stereo.bytes(),
            };
            most = @max(most, d.used + @max(work, network.Loader.room));
        }
        return most + (8 << 20);
    }
    fn uses(w: *const Wish, stage: Stage) bool {
        return switch (stage) {
            .plan => w.way == .song and w.planning != .off,
            .hints => w.way == .cover or (w.way == .song and w.planning == .full),
            .ear => w.way != .song,
            .read, .conditions, .paint, .mouth => true,
        };
    }

    /// Takes the memory for this wish. `memory`: for the processor.
    pub fn begin(self: *Musician, pool: *Pool, card: ?*Card, memory: []align(4096) u8, w: *const Wish, eight: bool) Error!void {
        const whole = try self.need(pool, w, eight);
        self.eight = eight;
        self.device = if (card) |c| try .onCard(pool, c, whole) else blk: {
            if (memory.len < whole) return error.OutOfMemory;
            break :blk .onProcessor(pool, memory);
        };
        errdefer self.device.close();
        try self.sound.open(&self.device);
    }
    pub fn end(self: *Musician) void {
        self.sound.close();
        self.device.close();
    }

    // ── A song ──────────────────────────────────────────────────────────

    /// out: `lengthOf` samples for each ear, left and right in turn.
    pub fn make(self: *Musician, w: *const Wish, out: []f32, watch: Watch) Error!Made {
        std.debug.assert(out.len == 2 * lengthOf(w));
        const d = &self.device;
        const s = &self.sound;
        const size = try self.sizeOf(w);
        const rows: usize = @intCast(size.rows);
        const n = rows * latents;
        var made: Made = .{ .plan = w.fields, .words_cut = false };
        made.plan.seconds = @intCast((lengthOf(w) + rate / 2) / rate);
        const start = d.used;
        defer d.used = start;
        var told: Told = .{ .watch = watch };

        // What stands in for the song: silence, or what is there of it.
        const context = self.context[0..n];
        @memcpy(context, self.silence[0..n]);
        var instruction: []const u8 = make_text;
        var switches = w.steps;
        switch (w.way) {
            .song => if (w.planning != .off) {
                told.start(.plan, 1_330_000_000);
                try self.put(.plan, s, size, false, false, &told);
                const wish: planner.Wish = .{ .caption = w.caption, .lyrics = w.lyrics, .plan = made.plan, .describe = w.describe, .guidance = w.guidance, .temperature = w.temperature, .top_p = w.top_p, .seed = w.seed };
                told.phase = .plan;
                made.plan = try self.planner.settle(s, &wish, .{ .context = &told, .say = &Told.steps });
                if (w.planning == .full) {
                    told.phase = .compose;
                    const codes = self.codes[0..made.plan.seconds * planner.per_second];
                    try self.planner.compose(s, &wish, &made.plan, codes, .{ .context = &told, .say = &Told.steps });
                    d.used = start;
                    told.start(.read, 0);
                    try self.put(.hints, s, size, false, false, null);
                    try self.hints.say(s, codes, context[0 .. codes.len * painter.together * latents]);
                    instruction = make_hinted;
                }
                d.used = start;
            },
            .again, .extend, .cover => {
                try self.listen(w, size, watch);
                d.used = start;
                if (w.way == .cover) {
                    try self.put(.hints, s, size, false, false, null);
                    // Five rows a sound; silence fills the last one.
                    const sounds = (rows + painter.together - 1) / painter.together;
                    const whole = sounds * painter.together * latents;
                    const codes = self.codes[0..sounds];
                    const old = self.room[0][0..@min(whole, self.room[0].len)];
                    @memcpy(old[0..n], self.clean[0..n]);
                    @memcpy(old[n..], self.silence[0 .. old.len - n]);
                    try self.hints.listen(s, old, codes);
                    try self.hints.say(s, codes, old);
                    @memcpy(context, old[0..n]);
                    instruction = make_hinted;
                    switches = @intFromFloat(@as(f32, @floatFromInt(w.steps)) * std.math.clamp(w.along, 0, 1) + 1e-3);
                    d.used = start;
                } else {
                    instruction = make_again;
                    @memcpy(context, self.clean[0..n]);
                    @memset(self.fresh[0..rows], false);
                    for (w.spans) |span| {
                        const from: usize = @intCast(@min(rows, span.from / stereo.hop));
                        const to: usize = @intCast(@min(rows, (span.to + stereo.hop - 1) / stereo.hop));
                        @memset(self.fresh[from..to], true);
                        @memcpy(context[from * latents .. to * latents], self.silence[from * latents .. to * latents]);
                    }
                }
            },
        }

        // The description and the lyrics.
        try watch.now(.read, 0, 1);
        const second = w.way == .cover and switches < w.steps;
        try self.words_(w, &made, size, &.{ instruction, make_text }, if (second) 2 else 1);
        d.used = start;
        try watch.now(.read, 1, 1);

        told.start(.paint, 0);
        try self.put(.paint, s, size, self.eight, false, null);
        const x = self.x[0..n];
        var asks: Asks = .{ .m = self, .rows = n, .switches = switches, .total = if (w.method == .heun) 2 * w.steps - 1 else w.steps, .watch = watch };
        const kept: ?path.Kept = if (w.way == .again or w.way == .extend) .{ .clean = self.clean[0..n], .fresh = self.fresh[0..rows] } else null;
        try path.walk(&asks, x, .{ .way = self.room[0][0..n], .again = self.room[1][0..n], .ahead = self.room[2][0..n], .noise = self.room[3][0..n] }, .{ .steps = w.steps, .shift = w.shift, .method = w.method, .seed = w.seed }, kept);
        d.used = start;

        for (x) |v| if (!std.math.isFinite(v)) return error.Card;
        try self.put(.mouth, s, size, false, false, null);
        const need_rows = (out.len / 2 + stereo.hop - 1) / stereo.hop;
        var at: usize = 0;
        while (at < need_rows) : (at += stereo.piece) {
            const from = at -| stereo.around;
            const to = @min(rows, at + stereo.piece + stereo.around);
            const part = out[at * stereo.hop * 2 .. @min(out.len, (at + stereo.piece) * stereo.hop * 2)];
            try self.mouth.say(s, x[from * latents .. to * latents], at - from, part);
            try watch.now(.sound, @min(need_rows, at + stereo.piece), need_rows);
            try d.breathe();
        }
        // Louder than a file can hold: all of it softer.
        var peak: f32 = 0;
        for (out) |v| peak = @max(peak, @abs(v));
        if (peak > 1) for (out) |*v| {
            v.* /= peak;
        };
        if (kept != null) path.splice(out, w.source, w.spans, fade_samples);
        return made;
    }

    /// The source to `clean`, with silence behind its end.
    fn listen(self: *Musician, w: *const Wish, size: Size, watch: Watch) Error!void {
        const S = struct {
            var part: [(stereo.piece + 2 * stereo.around) * stereo.hop * 2]f32 = undefined;
        };
        const rows: usize = @intCast(size.rows);
        const s = &self.sound;
        @memcpy(self.clean[0 .. rows * latents], self.silence[0 .. rows * latents]);
        try self.put(.ear, s, size, false, false, null);
        const there = @min(rows, (w.source.len / 2 + stereo.hop - 1) / stereo.hop);
        const line = stereo.hop * 2;
        var at: usize = 0;
        while (at < there) : (at += stereo.piece) {
            const from = at -| stereo.around;
            const to = @min(there, at + stereo.piece + stereo.around);
            const x = S.part[0 .. (to - from) * line];
            @memset(x, 0);
            const some = w.source[from * line .. @min(w.source.len, to * line)];
            @memcpy(x[0..some.len], some);
            try self.ear.hear(s, x, at - from, self.clean[at * latents .. @min(there, at + stereo.piece) * latents]);
            try watch.now(.listen, @min(there, at + stereo.piece), there);
            try self.device.breathe();
        }
    }

    /// Conditions for each instruction to `look`.
    fn words_(self: *Musician, w: *const Wish, made: *Made, size: Size, instructions: []const []const u8, n: usize) Error!void {
        const d = &self.device;
        const s = &self.sound;
        const start = d.used;
        var text: [2]usize = undefined;
        // Of all of them first what the reader does.
        const S = struct {
            var texts: [2][(text_tokens + 1) * painter.Reader.size]f32 = undefined;
        };
        try self.put(.read, s, size, false, false, null);
        for (0..n) |i| {
            const ids = try self.textOf(instructions[i], w, &made.plan);
            text[i] = ids.len;
            try self.reader.read(s, ids, S.texts[i][0 .. ids.len * painter.Reader.size]);
        }
        var lyrics: usize = @intCast(try self.lyricsOf(w.lyrics, made.plan.language.get()));
        made.words_cut = lyrics > size.lyrics;
        lyrics = @min(lyrics, @as(usize, @intCast(size.lyrics)));
        self.reader.look(self.ids[0..lyrics], self.said[0 .. lyrics * painter.Reader.size]);
        d.used = start;

        try self.put(.conditions, s, size, false, false, null);
        try self.conditions.listen(s, self.silence[0 .. 750 * latents], &self.colour);
        const first = &self.look[0];
        try self.conditions.sing(s, self.said[0 .. lyrics * painter.Reader.size], first[0 .. lyrics * wide]);
        @memcpy(first[lyrics * wide ..][0..wide], &self.colour);
        const shared = (lyrics + 1) * wide;
        for (0..n) |i| {
            if (i != 0) @memcpy(self.look[i][0..shared], first[0..shared]);
            try self.conditions.describe(s, S.texts[i][0 .. text[i] * painter.Reader.size], self.look[i][shared..][0 .. text[i] * wide]);
            self.looked[i] = shared + text[i] * wide;
        }
        if (n == 1) self.looked[1] = 0;
    }
    /// The description's tokens, in `ids`; the caption is cut until all fits.
    fn textOf(self: *Musician, instruction: []const u8, w: *const Wish, plan: *const planner.Plan) Error![]const u32 {
        var caption = if (plan.caption.len != 0) plan.caption.get() else w.caption;
        while (true) {
            var bpm: [16]u8 = undefined;
            var metre: [8]u8 = undefined;
            var l: planner.Line = .{ .words = &self.words, .ids = &self.ids };
            try l.text("# Instruction\n{s}\n\n# Caption\n{s}\n\n# Metas\n- bpm: {s}\n- timesignature: {s}\n- keyscale: {s}\n- duration: {d} seconds\n", .{
                instruction,
                caption,
                if (plan.bpm) |x| std.fmt.bufPrint(&bpm, "{d}", .{x}) catch unreachable else "N/A",
                if (plan.metre) |x| std.fmt.bufPrint(&metre, "{d}", .{x}) catch unreachable else "N/A",
                if (plan.key.len != 0) plan.key.get() else "N/A",
                plan.seconds,
            });
            try l.mark(words.text_end);
            try l.text("\n", .{});
            if (l.n <= text_tokens) {
                // (the reader's own mark at the end of every text)
                try l.mark(words.text_end);
                return l.get();
            }
            if (caption.len == 0) return error.TooLong;
            // At least a tenth less, to the end of a word if there is one.
            var len = @min(caption.len * 9 / 10, caption.len * text_tokens / l.n);
            while (len != 0 and caption[len] & 0xc0 == 0x80) len -= 1;
            caption = caption[0 .. std.mem.lastIndexOfScalar(u8, caption[0..len], ' ') orelse len];
        }
    }
    /// The lyrics' tokens, in `ids`; how many.
    fn lyricsOf(self: *Musician, lyrics: []const u8, language: []const u8) Error!u64 {
        var l: planner.Line = .{ .words = &self.words, .ids = &self.ids };
        try l.text("# Languages\n{s}\n\n# Lyric\n{s}", .{ if (language.len != 0) language else "unknown", lyrics });
        try l.mark(words.text_end);
        try l.mark(words.text_end);
        return l.n;
    }
};

/// Asks the painter, with what is to be looked at in this step.
const Asks = struct {
    m: *Musician,
    rows: usize,
    switches: usize,
    total: usize,
    watch: Watch,
    looks: ?usize = null,
    done: usize = 0,

    pub fn way(a: *Asks, step: usize, x: []const f32, t: f32, out: []f32) Error!void {
        const m = a.m;
        // A cover leaves the old song after a while.
        const which: usize = @intFromBool(step >= a.switches);
        if (a.looks != which) {
            try m.painter.look(&m.sound, m.look[which][0..m.looked[which]]);
            a.looks = which;
        }
        try m.painter.way(&m.sound, if (which == 0) m.context[0..a.rows] else m.silence[0..a.rows], x, t, out);
        a.done += 1;
        try a.watch.now(.paint, a.done, a.total);
    }
};

const Told = struct {
    watch: Watch,
    phase: Phase = .plan,
    total: u64 = 0,

    fn start(t: *Told, phase: Phase, total: u64) void {
        t.phase = phase;
        t.total = total;
    }
    fn values(raw: *anyopaque, n: u64) error{Cancelled}!void {
        const t: *Told = @ptrCast(@alignCast(raw));
        if (t.total != 0) return t.watch.say(t.watch.context, t.phase, @min(n, t.total), t.total);
    }
    fn steps(raw: *anyopaque, done: u64, total: u64) error{Cancelled}!void {
        const t: *Told = @ptrCast(@alignCast(raw));
        return t.watch.say(t.watch.context, t.phase, done, total);
    }
};

test "musician: lengths" {
    const t = std.testing;
    var w: Wish = .{ .caption = "", .lyrics = "", .fields = .{ .seconds = 61 } };
    try t.expectEqual(@as(u64, 61 * 48_000), lengthOf(&w));
    // 61 seconds are 1525 rows: one more, as two make a token.
    try t.expectEqual(@as(usize, 1526), rowsFor(lengthOf(&w)));
    var some: [2 * 4000]f32 = @splat(0);
    w.way = .extend;
    w.source = &some;
    w.spans = &.{.{ .from = 4000, .to = 100_000 }};
    try t.expectEqual(@as(u64, 100_000), lengthOf(&w));
    try t.expectEqual(@as(usize, 128), rowsFor(100_000));
}
