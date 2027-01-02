//! The music of sound_engine: ACE-Step 1.5 turbo with its small planner.
//! New songs with lyrics or without, parts of a song made anew, longer songs,
//! and other versions of one.
//!
//! The model's `path` is a folder with these of the model's pages:
//!   acestep-v15-turbo/model.safetensors, acestep-v15-turbo/silence_latent.pt,
//!   vae/diffusion_pytorch_model.safetensors,
//!   Qwen3-Embedding-0.6B/model.safetensors and its tokenizer.json,
//!   acestep-5Hz-lm-0.6B/model.safetensors
//!
//! Only one part of the model is on the card at a time, so a run takes its
//! memory at its beginning and gives it back at its end; what stays is the
//! files and the list of words.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const media = @import("media_protocol");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const musician = sound.musician;
const planner = musician.planner;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const choice = engine.choice;
const say = engine.say;
const print = engine.print;
const rate = musician.rate;

/// A song to change is at most so long: it may grow by two minutes.
const max_source_s = 480;
/// A part made anew may reach so far past the end.
const past_end_ms = 30_000;

// (sets itself up when it is opened; with values here it would lie in the program)
var maker: musician.Musician = undefined;

/// 0: open.
const metres = [_]struct { []const u8, u8 }{ .{ "As the planner finds", 0 }, .{ "2/4", 2 }, .{ "3/4", 3 }, .{ "4/4", 4 }, .{ "6/8", 6 } };
const plannings = [_]struct { []const u8, musician.Planning }{ .{ "Full", .full }, .{ "Plan only", .fields }, .{ "Off", .off } };
const methods = [_]struct { []const u8, musician.path.Method }{ .{ "Euler", .euler }, .{ "Heun", .heun }, .{ "New noise each step", .renoise } };
const tongues = [_]struct { []const u8, []const u8 }{
    .{ "As the planner finds", "" }, .{ "English", "en" }, .{ "German", "de" },  .{ "Spanish", "es" },  .{ "French", "fr" },
    .{ "Italian", "it" },            .{ "Portuguese", "pt" }, .{ "Russian", "ru" }, .{ "Hebrew", "he" },   .{ "Arabic", "ar" },
    .{ "Turkish", "tr" },            .{ "Polish", "pl" },     .{ "Hindi", "hi" },   .{ "Japanese", "ja" }, .{ "Korean", "ko" },
    .{ "Chinese", "zh" },
};

/// "c# minor", "Am" or "Bb" as the model writes keys. Null: no key.
fn keyOf(text: []const u8, out: []u8) ?[]const u8 {
    const all = std.mem.trim(u8, text, " \t\r\n");
    if (all.len == 0) return null;
    const tone = std.ascii.toUpper(all[0]);
    var rest = all[1..];
    var sign: []const u8 = "";
    for ([_][]const u8{ "#", "b", "\u{266f}", "\u{266d}" }) |x| if (std.mem.startsWith(u8, rest, x)) {
        sign = x;
        rest = rest[x.len..];
        break;
    };
    rest = std.mem.trim(u8, rest, " \t");
    const minor = std.mem.eql(u8, rest, "m") or std.ascii.eqlIgnoreCase(rest, "min") or std.ascii.eqlIgnoreCase(rest, "minor");
    const major = rest.len == 0 or std.mem.eql(u8, rest, "M") or std.ascii.eqlIgnoreCase(rest, "maj") or std.ascii.eqlIgnoreCase(rest, "major");
    if (!minor and !major) return null;
    const key = std.fmt.bufPrint(out, "{c}{s} {s}", .{ tone, sign, if (minor) "minor" else "major" }) catch return null;
    return if (planner.isKey(key)) key else null;
}

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const m = &Static.manifest.models.items[which];
    const o = &Static.options;
    // Everything that can be wrong with the run first: loading takes time.
    const memory = choice(engine.memories, o.memory) orelse return job.refuse(.unsupported_option, "The model has no such way to use the memory.");
    if (r.load_only) return ready(job, which);
    if (r.count == 0 or r.count > m.max_count) return job.refuse(.unsupported_option, print("At most {d} results a run.", .{m.max_count}));
    if (r.negative.len != 0) return job.refuse(.unsupported_option, "This model takes no list of what to avoid.");
    if (r.voice.len != 0 or r.voice_file.len != 0 or r.cast.n != 0) return job.refuse(.unsupported_option, "This model can not sing with a chosen voice.");
    if (r.prompt.len > m.max_text or r.lyrics.len > 16 << 10) return job.refuse(.input_too_large, "The description or the lyrics are too long.");

    var w: musician.Wish = .{ .caption = std.mem.trim(u8, r.prompt, " \r\n\t"), .lyrics = musician.no_words, .fields = .{ .seconds = 0 } };
    w.way = switch (r.music_way) {
        .song => .song,
        .again => .again,
        .extend => .extend,
        .cover => .cover,
        .effect => return job.refuse(.unsupported_option, "This model makes songs, not sound effects."),
    };
    if (engine.filled(r.lyrics) and !r.instrumental) w.lyrics = std.mem.trim(u8, r.lyrics, " \r\n\t");
    if (w.way == .song and w.caption.len == 0) return job.refuse(.input_invalid, "Say what the song shall sound like.");
    w.planning = choice(plannings, o.planning) orelse return job.refuse(.unsupported_option, "The model has no such way to plan.");
    w.describe = o.describe orelse true;
    w.method = choice(methods, o.method) orelse return job.refuse(.unsupported_option, "The model has no such sampler.");
    w.steps = @intFromFloat(o.steps orelse 8);
    w.shift = @floatCast(o.shift orelse 3);
    w.guidance = @floatCast(o.guidance orelse 2);
    w.temperature = @floatCast(o.temperature orelse 0.85);
    const metre = choice(metres, o.metre) orelse return job.refuse(.unsupported_option, "The model has no such metre.");
    if (metre != 0) w.fields.metre = metre;
    w.fields.language.set(choice(tongues, o.sung) orelse return job.refuse(.unsupported_option, "The model has no such language to choose."));
    if (o.tempo) |x| if (x > 0) {
        // (the slider has a place below the slowest one for "open")
        w.fields.bpm = @intFromFloat(@round(std.math.clamp(x, planner.min_bpm, planner.max_bpm)));
    };
    if (engine.filled(o.key)) {
        var buf: [32]u8 = undefined;
        w.fields.key.set(keyOf(o.key, &buf) orelse return job.refuse(.unsupported_option, "A key is a letter from A to G, perhaps with # or b, and major or minor: C# minor."));
    }

    var spans: [musician.max_ranges]musician.path.Span = undefined;
    var source: Source = .{};
    defer source.close();
    if (w.way == .song) {
        if (r.source.len != 0 or r.ranges.n != 0) return job.refuse(.unsupported_option, "A new song takes no recording. Choose another way to use one.");
        const seconds = r.seconds orelse m.seconds;
        if (!(seconds >= m.min_seconds and seconds <= m.max_seconds)) return job.refuse(.unsupported_option, print("A song lasts between {d} and {d} seconds.", .{ m.min_seconds, m.max_seconds }));
        w.fields.seconds = @intFromFloat(@round(seconds));
    } else {
        if (r.source.len == 0) return job.refuse(.input_invalid, "There is no song to work on.");
        if (w.way != .again and r.ranges.n != 0) return job.refuse(.unsupported_option, "Only parts that are made anew are marked.");
        try source.open(job, r.source);
        w.source = source.both;
        const there: u64 = w.source.len / 2;
        switch (w.way) {
            .song => unreachable,
            .cover => {
                // Low stays close: the old song leads for longer.
                const change = r.strength orelse m.strength;
                if (!(change >= 0 and change <= 1)) return job.refuse(.unsupported_option, "The change lies between 0 and 1.");
                w.along = @floatCast(1 - change * change);
            },
            .extend => {
                const more = r.seconds orelse 20;
                if (!(more >= 1 and more <= 120)) return job.refuse(.unsupported_option, "A song grows by at most 120 seconds at a time.");
                spans[0] = .{ .from = there, .to = there + @as(u64, @intFromFloat(@round(more * rate))) };
                w.spans = spans[0..1];
            },
            .again => {
                if (r.ranges.n == 0) return job.refuse(.input_invalid, "Mark the part that shall be made anew.");
                for (r.ranges.slice(), 0..) |x, i| {
                    if (x.from >= x.to or x.to > there * 1000 / rate + past_end_ms + 1000 or (i != 0 and x.from < r.ranges.items[i - 1].to)) return job.refuse(.input_invalid, "A marked part is empty, lies outside the song or over another one.");
                    spans[i] = .{ .from = x.from * rate / 1000, .to = x.to * rate / 1000 };
                }
                // (a new end begins where the old one is, without a gap)
                const last = &spans[r.ranges.n - 1];
                if (last.to > there) last.from = @min(last.from, there);
                w.spans = spans[0..r.ranges.n];
            },
        }
    }

    var output: engine.Output = undefined;
    try ready(job, which);
    const large = maker.need(&engine.pool, &w, false) catch |err| return failed(job, err, 0);
    const small = maker.need(&engine.pool, &w, true) catch |err| return failed(job, err, 0);
    var eight = memory == .eight;
    if (!engine.on_processor) eight = try engine.eightBits(job, memory, large, small);
    const need = if (eight) small else large;
    var room: ?[]align(4096) u8 = null;
    defer if (room) |x| System.give(x);
    if (engine.on_processor) room = System.take(@intCast(need)) catch return job.refuse(.out_of_memory, "There is not enough memory for this model.");
    const length: usize = @intCast(musician.lengthOf(&w));
    const made = System.take(length * 2 * 4) catch return job.refuse(.out_of_memory, "There is not enough memory for a song of this length.");
    defer System.give(made);
    const samples = std.mem.bytesAsSlice(f32, made);

    maker.begin(&engine.pool, if (engine.on_processor) null else &Static.card, room orelse &.{}, &w, eight) catch |err| return failed(job, err, need);
    defer maker.end();
    maker.device.stop = .{ .context = job, .requested = &Job.stop };
    if (memory == .automatic and eight) try say(.{ .note = .{ .id = r.id, .text = "The graphics card has too little free memory for the model as it was made, so its largest part was shortened to 8 bits." } });
    var tell: Tell = .{ .job = job };
    for (0..r.count) |i| {
        job.item = @intCast(i + 1);
        w.seed = r.seed +% i;
        const got = maker.make(&w, samples, .{ .context = &tell, .say = &Tell.say }) catch |err| return failed(job, err, need);
        if (got.words_cut and i == 0) try say(.{ .note = .{ .id = r.id, .text = "The lyrics are longer than the model can read. Their end was left out." } });
        if (w.way == .song and w.planning != .off) try say(.{ .note = .{ .id = r.id, .text = planText(&got.plan, job.item, r.count) } });
        var name: [24]u8 = undefined;
        try output.begin(job, if (i == 0) "song" else std.fmt.bufPrint(&name, "song-{d}", .{i + 1}) catch unreachable);
        defer output.leave();
        output.channels = 2;
        try output.add(samples);
        try output.endWith(w.seed, got.words_cut);
    }
}
fn planText(p: *const planner.Plan, item: u32, all: u32) []const u8 {
    var head: [24]u8 = undefined;
    const what = if (all == 1) "Planned" else std.fmt.bufPrint(&head, "Planned, {d}", .{item}) catch unreachable;
    return print("{s}: {d} beats a minute, {s}, {s}, language {s}.", .{ what, p.bpm orelse 0, p.key.get(), for (metres) |x| {
        if (x[1] != 0 and x[1] == p.metre) break x[0];
    } else "4/4", p.language.get() });
}

/// Opens the files and the card, if they are not.
fn ready(job: *Job, which: usize) !void {
    if (engine.loaded.which == which) return;
    engine.loaded.drop();
    errdefer engine.loaded.drop();
    const from = engine.now();
    var bytes: [6][]const u8 = undefined;
    try engine.openFiles(job, try engine.folderOf(job, which), &.{
        "Qwen3-Embedding-0.6B" ++ sep ++ "tokenizer.json", "Qwen3-Embedding-0.6B" ++ sep ++ "model.safetensors",       "acestep-v15-turbo" ++ sep ++ "model.safetensors",
        "acestep-v15-turbo" ++ sep ++ "silence_latent.pt", "vae" ++ sep ++ "diffusion_pytorch_model.safetensors", "acestep-5Hz-lm-0.6B" ++ sep ++ "model.safetensors",
    }, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    maker.open(.{ .tokenizer = bytes[0], .reader = bytes[1], .painter = bytes[2], .silence = bytes[3], .coder = bytes[4], .planner = bytes[5] }) catch |err| return failed(job, err, 0);
    if (!engine.on_processor) try engine.openCard(job);
    engine.loaded.which = which;
    engine.loaded.load_ms = (engine.now() - from) / std.time.ns_per_ms;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (engine.on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Memory", .value = "one part of the model at a time, taken for each run" },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = Static.manifest.models.items[which].id, .load_ms = engine.loaded.load_ms, .facts = facts } });
}

fn failed(job: *Job, err: anyerror, need: u64) anyerror {
    switch (err) {
        error.Cancelled, error.Told => return err,
        error.TooLong => return job.refuse(.input_too_large, "The description and the lyrics are too long for this model."),
        error.NotText => return job.refuse(.input_invalid, "The text has letters that can not be read."),
        error.OutOfMemory => return job.refuse(.out_of_memory, print("This needs {d:.1} GB of memory, and so much can not be had now.", .{engine.gigabytes(need)})),
        error.Card => {
            if (!engine.on_processor) engine.trouble();
            return job.refuse(.device_unavailable, "The graphics card failed while it worked. Try again; the other choice of 16 or 8 bits may help.");
        },
        else => {
            std.debug.print("sound_engine: {t}: {s}: {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
            return job.refuse(.model_invalid, print("The model's file {s} is damaged or of another kind. Download it again.", .{gen.weights.file_name}));
        },
    }
}

/// What the stages tell while they work, as lines for the app.
const Tell = struct {
    job: *Job,

    fn say(raw: *anyopaque, phase: musician.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.job.progress(switch (phase) {
            .plan => "planning",
            .compose => "composing",
            .listen => "listening",
            .read => "reading",
            .paint => "making",
            .sound => "making sound",
        }, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
};

/// A recording at 48 kHz, left and right in turn; one channel goes to both.
const Source = struct {
    memory: ?[]align(4096) u8 = null,
    both: []f32 = &.{},

    fn open(self: *Source, job: *const Job, path: []const u8) !void {
        var file = try engine.Recording.open(job, path);
        defer file.close();
        if (file.seconds() > max_source_s) return job.refuse(.input_too_large, std.fmt.comptimePrint("The song has at most {d} seconds.", .{max_source_s}));
        const from = file.source.rate;
        const n = delivery.raisedLength(file.source.frames, from, rate);
        const memory = System.take(n * 3 * 4) catch return job.refuse(.out_of_memory, "There is not enough memory for a song of this length.");
        self.memory = memory;
        const all = std.mem.bytesAsSlice(f32, memory);
        self.both = all[0 .. 2 * n];
        const one = all[2 * n ..];
        for (0..2) |ear| {
            const channel: Channel = .{ .file = &file, .which = @min(ear, file.source.info.channels - 1) };
            for (delivery.atRate(&channel, file.source.frames, from, rate, one), 0..) |x, i| self.both[2 * i + ear] = x;
        }
    }
    fn close(self: *Source) void {
        if (self.memory) |x| System.give(x);
        self.* = .{};
    }
    const Channel = struct {
        file: *const engine.Recording,
        which: usize,
        pub fn at(c: *const Channel, i: i64) f32 {
            const s = &c.file.source;
            if (i < 0 or i >= s.frames) return 0;
            const n = s.info.frameBytes();
            return s.info.sample(s.data[@as(usize, @intCast(i)) * n ..][0..n], c.which);
        }
    };
};

test "music engine: keys as people write them" {
    var buf: [32]u8 = undefined;
    const t = std.testing;
    for ([_][2][]const u8{ .{ "c# minor", "C# minor" }, .{ " Am ", "A minor" }, .{ "Bb", "Bb major" }, .{ "F Major", "F major" }, .{ "bbm", "Bb minor" } }) |x| try t.expectEqualStrings(x[1], keyOf(x[0], &buf).?);
    for ([_][]const u8{ "", "H", "C dorian", "12" }) |x| try t.expect(keyOf(x, &buf) == null);
}
