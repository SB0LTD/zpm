//! Texts of sound_engine said in a dialect of Arabic by a copied voice, with
//! the models of Habibi-TTS.
//!
//! The model's `path` is a folder with, for each dialect that is wanted, two
//! files of SWivid/Habibi-TTS under other names, and one for all:
//!   MSA.safetensors, MSA.txt   Specialized/MSA/model_200000.safetensors, vocab.txt
//!   SAU                        Specialized/SAU/model_200000.safetensors, vocab.txt
//!   EGY, ALG, IRQ, MAR, UAE    Specialized/.../model_100000.safetensors, vocab.txt
//!   ALL                        Unified/model_200000.safetensors, vocab.txt
//!   vocos.bin                  pytorch_model.bin of charactr/vocos-mel-24khz
//!
//! ALL speaks every dialect, told which one by a sign before the text; it is
//! also taken for a dialect whose own files are not here. Its makers' page has
//! them under CC BY-NC-SA 4.0: not for commercial use.
//! The app asks for the speaker's consent before it keeps a voice.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const media = @import("media_protocol");
const wav = @import("wav");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const dialects = sound.dialects;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const say = engine.say;
const print = engine.print;
const rate = dialects.rate;

const Files = enum { MSA, EGY, ALG, IRQ, MAR, SAU, UAE, ALL };
const Dialect = struct {
    files: Files,
    /// For ALL: its number there (utils.py of Habibi-TTS, dialect_id_map).
    number: u4,
};
/// As the model's description calls them.
const names = [_]struct { []const u8, Dialect }{
    .{ "Standard Arabic", .{ .files = .MSA, .number = 1 } },
    .{ "Egyptian", .{ .files = .EGY, .number = 6 } },
    .{ "Algerian", .{ .files = .ALG, .number = 4 } },
    .{ "Iraqi", .{ .files = .IRQ, .number = 5 } },
    .{ "Moroccan", .{ .files = .MAR, .number = 7 } },
    .{ "Saudi", .{ .files = .SAU, .number = 2 } },
    .{ "Emirati", .{ .files = .UAE, .number = 3 } },
    .{ "Omani", .{ .files = .ALL, .number = 8 } },
    .{ "Tunisian", .{ .files = .ALL, .number = 9 } },
    .{ "Levantine", .{ .files = .ALL, .number = 10 } },
    .{ "Sudanese", .{ .files = .ALL, .number = 11 } },
    .{ "Libyan", .{ .files = .ALL, .number = 12 } },
    .{ "As the voice speaks", .{ .files = .ALL, .number = 0 } },
};
/// Two pieces are blended over so many samples.
const lap = rate * 15 / 100;

// (sets itself up when it is opened; with values here it would lie in the program)
var maker: dialects.Dialects = undefined;
var there: Files = .MSA;
var voice: [(dialects.max_voice + 1) * rate]f32 = undefined;
var samples: [dialects.max_samples]f32 = undefined;
var altered: [2 * dialects.max_samples + rate]f32 = undefined;
/// The end of what is made so far, and the piece behind it.
var joined: [lap + 2 * dialects.max_samples + rate]f32 = undefined;

pub fn isOne(m: *const media.Model) bool {
    return std.mem.startsWith(u8, m.id, "habibi");
}
/// Before the card is closed.
pub fn close() void {
    maker.end();
}

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const m = &Static.manifest.models.items[which];
    const o = &Static.options;
    if (r.task != .speech) return job.refuse(.unsupported_option, "This model can not do this.");
    const dialect = engine.choice(names, o.dialect) orelse return job.refuse(.unsupported_option, "The model does not speak this dialect.");
    if (r.load_only) return ready(job, which, dialect);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    if (!engine.filled(r.prompt)) return job.refuse(.input_invalid, "There is no text to speak.");
    if (r.prompt.len > engine.max_prompt) return job.refuse(.input_too_large, "The text is too long for one recording.");
    if (r.source.len != 0 or r.ranges.n != 0) return job.refuse(.unsupported_option, "Speaking a text takes no recording to change.");
    if (r.cast.n != 0) return job.refuse(.unsupported_option, "This model has not so many speakers.");
    if (r.language.len != 0 and !std.mem.eql(u8, r.language, "ar")) return job.refuse(.unsupported_option, "This model does not speak this language.");
    if (r.voice.len != 0) return job.refuse(.unsupported_option, "This model has no voices of its own. Choose a saved one.");
    if (r.voice_file.len == 0) return job.refuse(.input_invalid, "This model speaks with the voice of a recording: choose a saved voice.");
    if (!engine.filled(r.voice_text)) return job.refuse(.input_invalid, "This model needs the words that are said in the voice's recording.");
    const speed = r.speed orelse 1;
    if (!(speed >= m.min_speed and speed <= m.max_speed)) return job.refuse(.unsupported_option, print("The speed lies between {d} and {d}.", .{ m.min_speed, m.max_speed }));
    var room: [2048]u8 = undefined;
    const words = dialects.Dialects.wordsOf(r.voice_text, &room) catch return job.refuse(.input_too_large, "The words of the voice's recording are too long.");
    const led = try readVoice(job, r.voice_file);

    var output: engine.Output = undefined;
    try output.begin(job, "speech");
    defer output.leave();
    output.rate = rate;
    try ready(job, which, dialect);
    try job.progress("listening", 0, 1);
    maker.listen(led);

    var ask: dialects.Ask = .{ .speed = speed, .sign = dialects.letters.signOf(dialect.number) };
    if (o.steps) |x| ask.steps = @intFromFloat(@round(std.math.clamp(x, 1, dialects.max_steps)));
    if (o.guidance) |x| ask.guidance = @floatCast(@max(0, x));
    const pitch = engine.higher(o.pitch orelse 0);
    const seconds = @as(f64, @floatFromInt(led.len)) / rate;
    var pieces: dialects.letters.Pieces = .{ .text = r.prompt, .most = dialects.letters.pieceFor(words.len, seconds, dialects.whole_seconds, speed) };
    var tell: Tell = .{ .job = job, .total = r.prompt.len };
    var unknown: usize = 0;
    var number: u64 = 0;
    // Samples of `joined` that wait for the next piece.
    var n: usize = 0;
    while (pieces.next()) |piece| : (number += 1) {
        tell.from = @intFromPtr(piece.ptr) - @intFromPtr(r.prompt.ptr);
        tell.part = piece.len;
        ask.seed = r.seed +% number *% 0x9e3779b97f4a7c15;
        const made = maker.say(words, piece, &ask, &unknown, .{ .context = &tell, .say = &Tell.say }, &samples) catch |err| return failed(job, err);
        const heard = if (pitch == 1) made else delivery.alter(made, rate, 1, pitch, &altered);
        n = delivery.join(&joined, n, heard, lap);
        const over = n -| lap;
        try output.add(joined[0..over]);
        std.mem.copyForwards(f32, joined[0 .. n - over], joined[over..n]);
        n -= over;
    }
    try output.add(joined[0..n]);
    if (output.at == wav.HEADER_BYTES) return job.refuse(.input_invalid, "There is nothing in the text that can be spoken.");
    if (unknown != 0) try note(job, print("{d} letters of the text are not known to the model and were not spoken. It reads Arabic letters best.", .{unknown}));
    try output.end(false);
}
fn note(job: *const Job, text: []const u8) !void {
    try say(.{ .note = .{ .id = job.run.id, .text = text } });
}

/// The voice's recording without the silence at its ends, and a moment of
/// silence behind it.
fn readVoice(job: *const Job, path: []const u8) ![]const f32 {
    var file = try engine.Recording.open(job, path);
    defer file.close();
    // (its words must be all of what is heard, so nothing can be cut off)
    if (file.seconds() > dialects.max_voice + 0.5) return job.refuse(.input_too_large, std.fmt.comptimePrint("For this model the voice's recording has at most {d} seconds. Save a shorter one with its words.", .{dialects.max_voice}));
    const S = struct {
        var all: [(dialects.max_voice + 1) * rate]f32 = undefined;
    };
    const heard = delivery.trim(delivery.atRate(&file, file.source.frames, file.source.rate, rate, &S.all), rate / 20);
    if (heard.len < rate) return job.refuse(.input_invalid, "The voice's recording is too short: it needs at least one second of speech, and ten are best.");
    const n: usize = @min(heard.len, voice.len - rate / 20);
    @memcpy(voice[0..n], heard[0..n]);
    @memset(voice[n..][0 .. rate / 20], 0);
    return voice[0 .. n + rate / 20];
}

/// Those of the dialect, or those for all if only they are here.
fn filesFor(folder: []const u8, dialect: Dialect) Files {
    return if (!isHere(folder, dialect.files) and isHere(folder, .ALL)) .ALL else dialect.files;
}
fn isHere(folder: []const u8, files: Files) bool {
    for ([_][]const u8{ "safetensors", "txt" }) |kind| {
        var room: [4200]u8 = undefined;
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{t}.{s}", .{ folder, files, kind }) catch return false;
        std.Io.Dir.cwd().access(engine.io, path, .{}) catch return false;
    }
    return true;
}

/// Loads the model, if it is not there.
fn ready(job: *Job, which: usize, dialect: Dialect) !void {
    const stop: @FieldType(gen.device.Device, "stop") = .{ .context = job, .requested = &Job.stop };
    const folder = try engine.folderOf(job, which);
    const from_files = filesFor(folder, dialect);
    if (engine.loaded.which == which and there == from_files) {
        // (each run has its own job)
        maker.device.stop = stop;
        return;
    }
    engine.loaded.drop();
    errdefer engine.loaded.drop();
    const from = engine.now();
    // (their names are told when something is wrong with them)
    const Names = struct {
        var file: [2][32]u8 = undefined;
    };
    const files = [_][]const u8{
        std.fmt.bufPrint(&Names.file[0], "{t}.safetensors", .{from_files}) catch unreachable,
        std.fmt.bufPrint(&Names.file[1], "{t}.txt", .{from_files}) catch unreachable,
        dialects.sounder_name,
    };
    var bytes: [3][]const u8 = undefined;
    try engine.openFiles(job, folder, &files, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    maker.read(.{ .painter = bytes[0], .painter_name = files[0], .letters = bytes[1], .letters_name = files[1], .sounder = bytes[2], .all = from_files == .ALL }) catch |err| return failed(job, err);
    const need = maker.need(&engine.pool, !engine.on_processor) catch |err| return failed(job, err);
    maker.whole = need;
    if (engine.on_processor) {
        engine.loaded.memory = System.take(@intCast(need)) catch return job.refuse(.out_of_memory, "There is not enough memory for this model.");
    } else {
        try engine.openCard(job);
        const free = (Static.card.memory() catch Static.no_memory).free -| sound.speaker.spare;
        std.debug.print("sound_engine: {s}, {d} MB can be had; {d} needed\n", .{ Static.card.name, free >> 20, need >> 20 });
        if (need > free) return job.refuse(.out_of_memory, print("This needs {d:.1} GB of the graphics card's memory, and {d:.1} GB can be had. Close what else uses it, such as a chat model.", .{ engine.gigabytes(need), engine.gigabytes(free) }));
    }
    var tell: Tell = .{ .job = job };
    maker.begin(&engine.pool, if (engine.on_processor) null else &Static.card, engine.loaded.memory orelse &.{}, .{ .context = &tell, .say = &Tell.say }, stop) catch |err| return failed(job, err);
    engine.loaded.dialects = true;
    engine.loaded.which = which;
    there = from_files;
    engine.loaded.load_ms = (engine.now() - from) / std.time.ns_per_ms;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    var text: [64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (engine.on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&text, "{d:.1} GB", .{engine.gigabytes(need)}) catch unreachable },
        .{ .name = "File", .value = files[0] },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = Static.manifest.models.items[which].id, .load_ms = engine.loaded.load_ms, .facts = facts } });
}

/// Tells what went wrong.
fn failed(job: *Job, err: anyerror) anyerror {
    switch (err) {
        error.Cancelled, error.Told => return err,
        error.TooLong => return job.refuse(.input_too_large, "The recording's words and a sentence of the text are too long together."),
        error.NotText => return job.refuse(.input_invalid, "The text has letters that can not be read."),
        error.OutOfMemory => return job.refuse(.out_of_memory, print("This needs {d:.1} GB of memory, and so much can not be had now.", .{engine.gigabytes(maker.whole)})),
        error.NotSound => return job.refuse(.internal, "The model lost its way and made no sound. Try another seed or less guidance."),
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
    /// A part of `total` letters is being said.
    from: u64 = 0,
    part: u64 = 1,
    total: u64 = 1,

    fn say(raw: *anyopaque, phase: dialects.Phase, done: u64, all: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(phase, done, all) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, phase: dialects.Phase, done: u64, all: u64) !void {
        if (phase == .paint) return t.job.progress("speaking", @min(t.total, t.from + t.part * done / @max(1, all)), t.total);
        const time = engine.now();
        if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
        t.job.told_ns = time;
        try engine.say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, all))) } });
    }
};
