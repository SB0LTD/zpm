//! Speech with intensity of sound_engine: a text said by a copied voice or
//! the model's own, from calm to strong, with Chatterbox's speech models,
//! one for English and one for 23 languages.
//!
//! The model's `path` is a folder with files of ResembleAI/chatterbox:
//! s3gen.safetensors, ve.safetensors, conds.pt, and
//!   English       t3_cfg.safetensors, tokenizer.json
//!   23 languages  t3_mtl23ls_v3.safetensors (or _v2),
//!                 grapheme_mtl_merged_expanded_v1.json, Cangjie5_TC.json
//! Which of both a model is, its description says: one with `languages` is
//! the second. The app asks for the speaker's consent before it keeps a
//! voice.
//!
//! A recording can be said again the voice's own way (task `convert`): its
//! words, which the run brings as `prompt`, are spoken anew, so that pace,
//! pauses and melody are those of the voice. sound_engine_voices.sig keeps
//! those of the recording.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const media = @import("media_protocol");
const wav = @import("wav");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const speech = sound.speech;
const converter = sound.converter;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const say = engine.say;
const print = engine.print;
const rate = speech.rate;

const usual_repetition = 1.2;
const max_cast = sound.script.max_speakers;
/// Seconds of a voice's recording that are used.
const voice_seconds = speech.impression.max_seconds;

// (sets itself up when it is opened; with values here it would lie in the program)
var speaker: speech.Speech = undefined;
var cast_voices: [max_cast]speech.Voice = undefined;
var voice_high: [voice_seconds * rate]f32 = undefined;
var voice_low: [voice_seconds * sound.sound_in.RATE]f32 = undefined;
var samples: [speech.max_samples]f32 = undefined;
var altered: [2 * speech.max_samples + rate]f32 = undefined;

pub fn isOne(m: *const media.Model) bool {
    return std.mem.startsWith(u8, m.id, "chatterbox");
}
/// Before the card is closed.
pub fn close() void {
    speaker.end();
}

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const m = &Static.manifest.models.items[which];
    const o = &Static.options;
    const again = r.task == .convert;
    if (r.task != .speech and !again) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.load_only) return ready(job, which);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    if (!engine.filled(r.prompt)) return job.refuse(.input_invalid, if (again) "To say a recording again in the voice's own way, its words are needed." else "There is no text to speak.");
    if (r.prompt.len > engine.max_prompt) return job.refuse(.input_too_large, "The text is too long for one recording.");
    if (again) {
        if (r.ranges.n != 0) return job.refuse(.unsupported_option, "This model changes the whole recording.");
        if (r.cast.n != 0) return job.refuse(.unsupported_option, "This model gives the whole recording one voice.");
        if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to change.");
        // Only its words are needed, but it has to be one.
        var source = try engine.Recording.open(job, r.source);
        source.close();
    } else if (r.source.len != 0 or r.ranges.n != 0) return job.refuse(.unsupported_option, "Speaking a text takes no recording to change.");
    const speed = r.speed orelse 1;
    if (!(speed >= m.min_speed and speed <= m.max_speed)) return job.refuse(.unsupported_option, print("The speed lies between {d} and {d}.", .{ m.min_speed, m.max_speed }));
    const many = m.languages.n != 0;
    if (r.language.len != 0 and !(if (many) speech.letters.known(r.language) else std.mem.eql(u8, r.language, "en"))) return job.refuse(.unsupported_option, "This model does not speak this language.");
    const cast_n = @max(1, r.cast.n);
    if (r.cast.n > @min(m.max_cast, max_cast)) return job.refuse(.unsupported_option, "This model has not so many speakers.");
    const speakers = sound.script.speakers(r.prompt);
    if (r.cast.n != 0 and speakers > cast_n) return job.refuse(.input_invalid, print("The text has a speaker {d}, but only {d} voices were chosen.", .{ speakers, cast_n }));
    var cast: [max_cast]media.Speaker = @splat(.{});
    if (r.cast.n == 0) cast[0] = .{ .voice = r.voice, .voice_file = r.voice_file } else @memcpy(cast[0..cast_n], r.cast.slice());
    for (cast[0..cast_n]) |*c| {
        if (c.voice.len == 0) continue;
        if (c.voice_file.len != 0) return job.refuse(.unsupported_option, "A speaker has one voice: a named one or a recording.");
        for (m.voices.slice()) |*v| {
            if (std.mem.eql(u8, v.id, c.voice)) break;
        } else return job.refuse(.unsupported_option, "This model has no such voice.");
    }

    var output: engine.Output = undefined;
    try output.begin(job, if (again) "voice" else "speech");
    defer output.leave();
    output.rate = rate;
    try ready(job, which);
    for (cast[0..cast_n], cast_voices[0..cast_n], 0..) |*c, *v, i| {
        try job.progress("listening", i, cast_n);
        if (c.voice_file.len == 0) {
            const map = &engine.loaded.maps[own_voice];
            speaker.own(map.memory, v) catch |err| return failed(job, err);
        } else try copy(job, c.voice_file, v);
    }

    const ask: speech.teller.Ask = .{
        .intensity = @floatCast(o.intensity orelse 0.5),
        .guidance = @floatCast(o.guidance orelse 0.5),
        .temperature = @floatCast(o.temperature orelse 0.8),
        .least = @floatCast(o.min_p orelse 0.05),
        .top = @floatCast(o.top_p orelse 1),
        // (the usual one of a version is its own: teller.sig)
        .again = if (o.repetition) |x| if (x == usual_repetition) null else @floatCast(x) else null,
        .seed = r.seed,
    };
    const pitch = engine.higher(o.pitch orelse 0);
    // Seconds that may still be made; 0: as many as the text needs.
    const longest = o.longest orelse 0;
    var left: usize = if (longest > 0) @intFromFloat(@max(1, longest * rate)) else std.math.maxInt(usize);
    var cut = false;
    var endless: u32 = 0;
    var empty: u32 = 0;
    var doubt: speech.letters.Doubt = .{};
    var guessed = false;
    var number: u64 = 0;
    var tell: Tell = .{ .job = job, .total = r.prompt.len };
    const watch: converter.Watch = .{ .context = &tell, .say = &Tell.say };
    var turns: sound.script.Turns = .{ .text = r.prompt };
    var alone: ?sound.script.Turn = .{ .speaker = 1, .text = r.prompt };
    all: while (if (r.cast.n != 0) turns.next() else alone) |turn| {
        alone = null;
        const language: []const u8 = if (!many) "" else if (r.language.len != 0) r.language else speech.letters.guess(turn.text);
        guessed = guessed or (many and r.language.len == 0 and std.mem.eql(u8, language, "en"));
        const more = speech.letters.Doubt.of(turn.text, language);
        doubt.bare_hebrew = doubt.bare_hebrew or more.bare_hebrew;
        doubt.kanji = doubt.kanji or more.kanji;
        var cutter: sound.text.Cutter = .of(turn.text);
        while (cutter.next()) |piece| : (number += 1) {
            tell.from = @intFromPtr(piece.text.ptr) - @intFromPtr(r.prompt.ptr);
            tell.part = piece.text.len;
            var own = ask;
            own.seed = r.seed +% number *% 0x9e3779b97f4a7c15;
            const got = speaker.say(&cast_voices[turn.speaker - 1], piece.text, language, &own, watch, &samples) catch |err| return failed(job, err);
            endless += @intFromBool(got.endless);
            var heard = delivery.trim(got.sound, rate / 25);
            if (heard.len == 0) {
                empty += 1;
                continue;
            }
            if (speed != 1 or pitch != 1) heard = delivery.alter(heard, rate, speed, pitch, &altered);
            const some = @min(left, heard.len);
            try output.add(heard[0..some]);
            left -= some;
            if (some < heard.len or left == 0) {
                cut = true;
                break :all;
            }
            const pause = @min(left, @as(usize, piece.pause_ms) * rate / 1000);
            try output.silence(pause);
            left -= pause;
        }
    }
    if (output.at == wav.HEADER_BYTES) return job.refuse(.input_invalid, "There is nothing in the text that can be spoken.");
    if (guessed) try note(job, "No language was chosen, so the text was read as English. Choose its language for the right sounds.");
    if (doubt.bare_hebrew) try note(job, "The Hebrew text has no vowel signs. The model reads it better with them.");
    if (doubt.kanji) try note(job, "The model can not read Chinese characters in Japanese: write those words in hiragana or katakana.");
    if (empty != 0) try note(job, print("{d} of the text's pieces were left silent: try another seed.", .{empty}));
    if (endless != 0) try note(job, print("{d} of the text's pieces did not come to an end by themselves: listen to them, or try another seed.", .{endless}));
    try output.end(cut);
}
fn note(job: *const Job, text: []const u8) !void {
    try say(.{ .note = .{ .id = job.run.id, .text = text } });
}

/// A voice's recording without the silence at its start, at both rates.
fn copy(job: *Job, path: []const u8, v: *speech.Voice) !void {
    var file = try engine.Recording.open(job, path);
    defer file.close();
    const from = file.source.rate;
    const heard = delivery.trim(delivery.atRate(&file, @min(file.source.frames, voice_seconds * @as(usize, from)), from, rate, &voice_high), rate / 20);
    const n: usize = @min(converter.max_voice, heard.len / converter.frame_out);
    if (n < converter.min_voice) return job.refuse(.input_invalid, "The voice's recording is too short: it needs at least one second of speech, and ten are best.");
    const Whole = struct {
        x: []const f32,
        pub fn at(w: @This(), i: i64) f32 {
            return if (i < 0 or i >= w.x.len) 0 else w.x[@intCast(i)];
        }
    };
    const low = delivery.atRate(Whole{ .x = heard }, heard.len, rate, sound.sound_in.RATE, &voice_low);
    speaker.learn(heard[0 .. n * converter.frame_out], low[0 .. n * converter.frame_in], low, v) catch |err| return failed(job, err);
}

/// Where conds.pt stands among the files.
const own_voice = 0;

/// Loads the model, if it is not there.
fn ready(job: *Job, which: usize) !void {
    const stop: @FieldType(gen.device.Device, "stop") = .{ .context = job, .requested = &Job.stop };
    const loras = std.mem.trim(u8, Static.options.loras, " ;\r\n\t");
    if (engine.loaded.which == which and std.mem.eql(u8, loras, engine.loaded.lora_text[0..engine.loaded.lora_len])) {
        // (each run has its own job)
        speaker.maker.device.stop = stop;
        return;
    }
    engine.loaded.drop();
    errdefer engine.loaded.drop();
    const from = engine.now();
    const folder = try engine.folderOf(job, which);
    const many = Static.manifest.models.items[which].languages.n != 0;
    var bytes: [6][]const u8 = @splat("");
    var second = false;
    try engine.openFiles(job, folder, &.{ "conds.pt", "s3gen.safetensors", "ve.safetensors" }, bytes[0..3]);
    if (many) {
        try engine.openFiles(job, folder, &.{ "grapheme_mtl_merged_expanded_v1.json", "Cangjie5_TC.json" }, bytes[3..5]);
        const name = newest(folder);
        second = std.mem.eql(u8, name, second_name);
        try engine.openFiles(job, folder, &.{name}, bytes[5..6]);
    } else {
        try engine.openFiles(job, folder, &.{"tokenizer.json"}, bytes[3..4]);
        try engine.openFiles(job, folder, &.{"t3_cfg.safetensors"}, bytes[5..6]);
    }
    try say(.{ .loading = .{ .fraction = 0 } });
    speaker.read(.{ .painter = bytes[1], .impression = bytes[2], .letters = bytes[3], .chinese = bytes[4], .teller = bytes[5], .second = second }) catch |err| return failed(job, err);
    try engine.openLoras(job, loras, folder, &speaker.lora, if (many) "chatterbox-multilingual" else "chatterbox", speech.teller.Teller.shapeOf);
    const need = speaker.need(&engine.pool, !engine.on_processor) catch |err| return failed(job, err);
    speaker.maker.whole = need;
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
    speaker.begin(&engine.pool, if (engine.on_processor) null else &Static.card, engine.loaded.memory orelse &.{}, .{ .context = &tell, .say = &Tell.say }, stop) catch |err| return failed(job, err);
    engine.loaded.teller = true;
    engine.keepLoras(loras);
    engine.loaded.which = which;
    engine.loaded.load_ms = (engine.now() - from) / std.time.ns_per_ms;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    var text: [2][64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (engine.on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&text[0], "{d:.1} GB", .{engine.gigabytes(need)}) catch unreachable },
        .{ .name = "LoRA", .value = if (speaker.lora.n == 0) "none" else std.fmt.bufPrint(&text[1], "{d}, added while loading", .{speaker.lora.n}) catch unreachable },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = Static.manifest.models.items[which].id, .load_ms = engine.loaded.load_ms, .facts = facts } });
}
const second_name = "t3_mtl23ls_v2.safetensors";
/// The makers keep two versions of the network for 23 languages, and draw
/// the numbers of each in another way (teller.sig).
fn newest(folder: []const u8) []const u8 {
    const names = [_][]const u8{ "t3_mtl23ls_v3.safetensors", second_name };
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
        error.OutOfMemory => return job.refuse(.out_of_memory, print("This needs {d:.1} GB of memory, and so much can not be had now.", .{engine.gigabytes(speaker.maker.whole)})),
        error.NotText => return job.refuse(.input_invalid, "The text has letters that can not be read."),
        error.TooLong => return job.refuse(.input_too_large, "A sentence of the text is too long."),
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
    /// A piece of `total` letters is being made.
    from: u64 = 0,
    part: u64 = 1,
    total: u64 = 1,

    fn say(raw: *anyopaque, phase: converter.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(phase, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, phase: converter.Phase, done: u64, total: u64) !void {
        // Of a piece's time the words take the most.
        const share: [2]u64 = switch (phase) {
            .load => {
                const time = engine.now();
                if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
                t.job.told_ns = time;
                return engine.say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, total))) } });
            },
            .listen => return,
            .tell => .{ 0, 80 },
            .paint => .{ 80, 15 },
            .speak => .{ 95, 5 },
        };
        const all = @max(1, total);
        const now = share[0] * all + share[1] * done;
        return t.job.progress("speaking", @min(t.total, t.from + t.part * now / (100 * all)), t.total);
    }
};
