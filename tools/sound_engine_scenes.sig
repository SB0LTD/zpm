//! Sounds and scenes of sound_engine, from their description: a sound effect,
//! or somebody who says a text in a place with its sounds and music, with
//! Dasheng-AudioGen. At most ten seconds, one channel, 16 kHz; the voice is
//! described, not copied.
//!
//! The model's `path` is a folder with dit_Q8_0.gguf (or the larger
//! dit.gguf), t5_encoder.gguf and vocoder.gguf of
//! audiohacking/dasheng-audiogen-GGUF, and spiece.model of
//! google/flan-t5-large.
//!
//! For the music page the description is the prompt; for the speech page the
//! prompt is what is said, and the options tell of the scene.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const media = @import("media_protocol");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const scenes = sound.scenes;
const Job = engine.Job;
const Static = engine.Static;
const say = engine.say;
const print = engine.print;

// (sets itself up when it is opened; with values here it would lie in the program)
var maker: scenes.Maker = undefined;
var samples: [scenes.max_samples]f32 = undefined;

pub fn isOne(m: *const media.Model) bool {
    return std.mem.startsWith(u8, m.id, "dasheng-audiogen");
}
/// Before the card is closed.
pub fn close() void {
    maker.end();
}

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const m = &Static.manifest.models.items[which];
    const o = &Static.options;
    if (r.task != .music and r.task != .speech) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.load_only) return ready(job, which);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count == 0 or r.count > m.max_count) return job.refuse(.unsupported_option, print("At most {d} results a run.", .{m.max_count}));
    if (r.negative.len != 0) return job.refuse(.unsupported_option, "This model takes no list of what to avoid.");
    if (r.voice.len != 0 or r.voice_file.len != 0 or r.cast.n != 0) return job.refuse(.unsupported_option, "This model speaks with a described voice, not with a chosen one.");
    if (r.source.len != 0 or r.ranges.n != 0) return job.refuse(.unsupported_option, "This model takes no recording.");
    if (r.language.len != 0 and !std.mem.eql(u8, r.language, "en")) return job.refuse(.unsupported_option, "This model speaks English only.");
    if ((r.speed orelse 1) != 1) return job.refuse(.unsupported_option, "This model has no speed to choose.");
    if (r.prompt.len > m.max_text) return job.refuse(.input_too_large, print("The text has at most {d} characters.", .{m.max_text}));
    const speech = r.task == .speech;
    if (!engine.filled(r.prompt)) return job.refuse(.input_invalid, if (speech) "There is no text to speak." else "Say what shall be heard.");
    if (!speech and r.music_way != .effect) return job.refuse(.unsupported_option, "This model makes sound effects, not songs.");
    if (engine.filled(r.lyrics)) return job.refuse(.unsupported_option, "A sound effect has no lyrics.");
    var ask: scenes.Ask = .{
        .words = .{ .sounds = o.sounds, .music = o.background, .place = o.place },
        .steps = @intFromFloat(o.steps orelse 25),
        .guidance = @floatCast(o.guidance orelse 5),
    };
    if (speech) {
        ask.words.said = r.prompt;
        ask.words.speaker = o.speaker;
        ask.words.caption = if (engine.filled(o.scene)) o.scene else "A person is speaking.";
    } else ask.words.caption = r.prompt;
    if (r.seconds) |x| {
        if (!(x >= m.min_seconds and x <= m.max_seconds)) return job.refuse(.unsupported_option, print("A sound lasts between {d} and {d} seconds.", .{ m.min_seconds, m.max_seconds }));
        ask.seconds = @floatCast(x);
    } else if (!speech) ask.seconds = @floatCast(m.seconds);

    try ready(job, which);
    var tell: Tell = .{ .job = job };
    var output: engine.Output = undefined;
    for (0..r.count) |i| {
        job.item = @intCast(i + 1);
        ask.seed = r.seed +% i;
        const got = maker.make(&ask, .{ .context = &tell, .say = &Tell.say }, &samples) catch |err| return failed(job, err);
        if (i == 0) {
            if (got.unknown != 0) try note(job, "Some letters are unknown to the model and were left out. It reads English.");
            if (ask.seconds == 0 and got.seconds > scenes.max_seconds) try note(job, print("The model finds {d:.0} seconds right for this, and can make {d}. Shorten the text.", .{ got.seconds, scenes.max_seconds }));
            if (got.cut) try note(job, "The words are longer than the model can read. Their end was left out.");
        }
        const base = if (speech) "scene" else "sound";
        var name: [24]u8 = undefined;
        try output.begin(job, if (i == 0) base else std.fmt.bufPrint(&name, "{s}-{d}", .{ base, i + 1 }) catch unreachable);
        defer output.leave();
        output.rate = scenes.rate;
        try output.add(got.sound);
        try output.endWith(ask.seed, got.cut);
    }
}
fn note(job: *const Job, text: []const u8) !void {
    try say(.{ .note = .{ .id = job.run.id, .text = text } });
}

/// Loads the model, if it is not there.
fn ready(job: *Job, which: usize) !void {
    const stop: @FieldType(gen.device.Device, "stop") = .{ .context = job, .requested = &Job.stop };
    if (engine.loaded.which == which) {
        // (each run has its own job)
        maker.device.stop = stop;
        return;
    }
    engine.loaded.drop();
    errdefer engine.loaded.drop();
    const from = engine.now();
    const folder = try engine.folderOf(job, which);
    var bytes: [4][]const u8 = undefined;
    try engine.openFiles(job, folder, &.{ painterOf(folder), "t5_encoder.gguf", "vocoder.gguf", "spiece.model" }, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    maker.read(.{ .painter = bytes[0], .reader = bytes[1], .sounder = bytes[2], .pieces = bytes[3] }) catch |err| return failed(job, err);
    const need = maker.need(&engine.pool, !engine.on_processor) catch |err| return failed(job, err);
    maker.whole = need;
    if (engine.on_processor) {
        engine.loaded.memory = System.take(@intCast(need)) catch return job.refuse(.out_of_memory, "There is not enough memory for this model.");
    } else {
        try engine.openCard(job);
        const Memory = gen.device.Card.Memory;
        const free = (Static.card.memory() catch Memory{ .free = 0, .total = 0 }).free -| sound.speaker.spare;
        std.debug.print("sound_engine: {s}, {d} MB can be had; {d} needed\n", .{ Static.card.name, free >> 20, need >> 20 });
        if (need > free) return job.refuse(.out_of_memory, print("This needs {d:.1} GB of the graphics card's memory, and {d:.1} GB can be had. Close what else uses it, such as a chat model.", .{ engine.gigabytes(need), engine.gigabytes(free) }));
    }
    var tell: Tell = .{ .job = job };
    maker.begin(&engine.pool, if (engine.on_processor) null else &Static.card, engine.loaded.memory orelse &.{}, .{ .context = &tell, .say = &Tell.say }, stop) catch |err| return failed(job, err);
    engine.loaded.scenes = true;
    engine.loaded.which = which;
    engine.loaded.load_ms = (engine.now() - from) / std.time.ns_per_ms;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    var text: [64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (engine.on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&text, "{d:.1} GB", .{engine.gigabytes(need)}) catch unreachable },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = Static.manifest.models.items[which].id, .load_ms = engine.loaded.load_ms, .facts = facts } });
}
/// The network as the studio fetches it, in 8 bits, or as its makers left it.
fn painterOf(folder: []const u8) []const u8 {
    const names = [_][]const u8{ "dit_Q8_0.gguf", "dit.gguf" };
    for (names) |name| {
        var room: [4200]u8 = undefined;
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{s}", .{ folder, name }) catch continue;
        std.Io.Dir.cwd().access(engine.io, path, .{}) catch continue;
        return name;
    }
    return names[0];
}

/// Tells what went wrong.
fn failed(job: *Job, err: anyerror) anyerror {
    switch (err) {
        error.Cancelled, error.Told => return err,
        error.OutOfMemory => return job.refuse(.out_of_memory, print("This needs {d:.1} GB of memory, and so much can not be had now.", .{engine.gigabytes(maker.whole)})),
        error.TooLong => return job.refuse(.input_too_large, "The description is too long."),
        error.NotSound => return job.refuse(.internal, "The model made no sound of this. Try another seed or less guidance."),
        error.Card => {
            if (!engine.on_processor) engine.trouble();
            // (the next run begins anew)
            engine.loaded.drop();
            return job.refuse(.device_unavailable, "The graphics card failed while it worked. Try again.");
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

    fn say(raw: *anyopaque, phase: scenes.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(phase, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, phase: scenes.Phase, done: u64, total: u64) !void {
        if (phase != .load) return t.job.progress(switch (phase) {
            .load => unreachable,
            .read => "reading",
            .paint => "making",
            .sound => "making sound",
        }, done, total);
        const time = engine.now();
        if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
        t.job.told_ns = time;
        return engine.say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, total))) } });
    }
};
