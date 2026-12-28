//! Speech with feelings of sound_engine: a text said by a copied or a ready
//! voice, happy, angry, sad, afraid, disgusted, melancholic, surprised or
//! calm, as sliders say, as another recording sounds, or as a text tells.
//! ZONOS3-Mini on the processor; no graphics card is needed.
//!
//! The model's `path` is a folder with
//!   model.safetensors, tokenizer.json        Zyphra/ZONOS3-Mini (Apache-2.0)
//!   zac-1-decoder-keep2_plain.safetensors    Zyphra/ZAC-1 (Apache-2.0)
//!   voices/NAME.safetensors                  Zyphra/ZONOS3-Mini-transformers
//!                                            (Apache-2.0), for ready voices
//!   meaning/model.safetensors, meaning/sentencepiece.bpe.model
//!                                            intfloat/multilingual-e5-small
//!                                            (MIT), for feelings from a text
//! What the feelings do to a voice stands in feelings.safetensors, which
//! feelings_tool.sig makes: beside the program as
//! sound_engine.feelings.safetensors, or in that folder.
const std = @import("std");
const media = @import("media_protocol");
const wav = @import("wav");
const sound = @import("sound_gen");
const e5 = @import("text_vectors");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const actor = sound.actor;
const feelings = actor.feelings;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const say = engine.say;
const print = engine.print;
const rate = actor.rate;

const max_cast = sound.script.max_speakers;
const heard_rate = actor.impression.rate;
const voice_seconds = actor.impression.max_seconds;
const memory_bytes = std.mem.alignForward(usize, actor.room_bytes + e5.layer_bytes, 4096);
const kinds = feelings.count + 1;
const each = feelings.examples[0].len;

var player: actor.Actor = undefined;
var directions: feelings.Directions = .{};
var directed = false;
var cast_voices: [max_cast]actor.Voice = undefined;
var heard: [voice_seconds * heard_rate]f32 = undefined;
var samples: [actor.max_samples]f32 = undefined;
var altered: [2 * actor.max_samples + rate]f32 = undefined;
/// Meanings of texts, once they are asked for.
var meaning: struct {
    ready: bool = false,
    model: e5.Model = undefined,
    work: e5.Work = undefined,
    judge: feelings.Judge(e5.dimension, kinds, each) = undefined,
} = .{};

comptime {
    // The app's names and the engine's are the same, in the same order.
    for (media.Feeling.names, @typeInfo(feelings.Feeling).@"enum".field_names) |a, b| if (!std.mem.eql(u8, a, b)) @compileError("feelings in another order");
}

pub fn isOne(m: *const media.Model) bool {
    return m.feelings;
}
pub fn close() void {
    directed = false;
    meaning.ready = false;
}

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const m = &Static.manifest.models.items[which];
    const o = &Static.options;
    if (r.task != .speech) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.load_only) return ready(job, which);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    if (!engine.filled(r.prompt)) return job.refuse(.input_invalid, "There is no text to speak.");
    if (r.prompt.len > engine.max_prompt) return job.refuse(.input_too_large, "The text is too long for one recording.");
    if (r.source.len != 0 or r.ranges.n != 0) return job.refuse(.unsupported_option, "Speaking a text takes no recording to change.");
    if (r.language.len != 0) return job.refuse(.unsupported_option, "This model finds the language in the text by itself.");
    const speed = r.speed orelse 1;
    if (!(speed >= m.min_speed and speed <= m.max_speed)) return job.refuse(.unsupported_option, print("The speed lies between {d} and {d}.", .{ m.min_speed, m.max_speed }));
    const cast_n = @max(1, r.cast.n);
    if (r.cast.n > @min(m.max_cast, max_cast)) return job.refuse(.unsupported_option, "This model has not so many speakers.");
    const speakers = sound.script.speakers(r.prompt);
    if (r.cast.n != 0 and speakers > cast_n) return job.refuse(.input_invalid, print("The text has a speaker {d}, but only {d} voices were chosen.", .{ speakers, cast_n }));
    var cast: [max_cast]media.Speaker = @splat(.{});
    if (r.cast.n == 0) cast[0] = .{ .voice = r.voice, .voice_file = r.voice_file } else @memcpy(cast[0..cast_n], r.cast.slice());
    for (cast[0..cast_n]) |*c| {
        if (c.voice.len == 0) {
            if (c.voice_file.len != 0) continue;
            if (m.voices.n == 0) return job.refuse(.input_invalid, "This model needs a voice: choose one, or a recording to copy.");
            c.voice = m.voices.items[0].id;
        }
        if (c.voice_file.len != 0) return job.refuse(.unsupported_option, "A speaker has one voice: a named one or a recording.");
        for (m.voices.slice()) |*v| {
            if (std.mem.eql(u8, v.id, c.voice)) break;
        } else return job.refuse(.unsupported_option, "This model has no such voice.");
        // (it becomes a file's name)
        for (c.voice) |x| if (!std.ascii.isAlphanumeric(x)) return job.refuse(.unsupported_option, "This model has no such voice.");
    }
    if (r.feeling) |*f| if (f.problem()) |text| return job.refuse(.input_invalid, text);
    const feeling: ?*const media.Feeling = if (r.feeling) |*f| (if (f.none()) null else f) else null;

    var output: engine.Output = undefined;
    try output.begin(job, "speech");
    defer output.leave();
    output.rate = rate;
    try ready(job, which);
    if (feeling != null) try direct(job, which);
    for (cast[0..cast_n], cast_voices[0..cast_n], 0..) |*c, *v, i| {
        try job.progress("listening", i, cast_n);
        if (c.voice_file.len == 0) try own(job, which, c.voice, v) else try copy(job, c.voice_file, v, "The voice's recording is too short: it needs at least one second of speech, and ten are best.");
    }

    // How much of each feeling; for a text of its own, turn by turn.
    var mix: feelings.Mix = @splat(0);
    var by_words = false;
    if (feeling) |f| switch (f.way) {
        .mixer => for (&mix, f.mix()) |*x, y| {
            x.* = @floatCast(y);
        },
        .recording => {
            var other: actor.Voice = undefined;
            try copy(job, f.file, &other, "The recording of the feeling is too short: it needs at least one second of speech.");
            directions.hear(&other, &mix);
            const best = strongest(&mix);
            if (mix[best] < least) try note(job, "No feeling is heard in the recording: the voice speaks nearly as it is.") else try note(job, print("Heard in the recording: {s}, {d:.0} in 100 sure.", .{ media.Feeling.names[best], 100 * mix[best] }));
        },
        .text => {
            try understand(job, which);
            by_words = !engine.filled(f.text);
            if (!by_words) {
                try judge(job, f.text, &mix);
                const best = strongest(&mix);
                if (mix[best] < least) try note(job, "The text of the feeling tells none: the voice speaks nearly as it is.") else try note(job, print("Read in the text: {s}, {d:.0} in 100 sure.", .{ media.Feeling.names[best], 100 * mix[best] }));
            }
        },
    };

    const ask: actor.Ask = .{ .wish = .{ .temperature = @floatCast(o.temperature orelse 0.75) } };
    const pitch = engine.higher(o.pitch orelse 0);
    // Seconds that may still be made; 0: as many as the text needs.
    const longest = o.longest orelse 0;
    var left: usize = if (longest > 0) @intFromFloat(@max(1, longest * rate)) else std.math.maxInt(usize);
    var cut = false;
    var endless: u32 = 0;
    var empty: u32 = 0;
    var number: u64 = 0;
    var tell: Tell = .{ .job = job, .total = r.prompt.len };
    const watch: actor.Watch = .{ .context = &tell, .say = &Tell.say };
    const stop: gen.device.Stop = .{ .context = job, .requested = &Job.stop };
    var turns: sound.script.Turns = .{ .text = r.prompt };
    var alone: ?sound.script.Turn = .{ .speaker = 1, .text = r.prompt };
    all: while (if (r.cast.n != 0) turns.next() else alone) |turn| {
        alone = null;
        if (by_words) try judge(job, turn.text, &mix);
        var voice = cast_voices[turn.speaker - 1];
        if (feeling) |f| directions.move(&cast_voices[turn.speaker - 1], &mix, @floatCast(f.strength), &voice);
        var cutter: sound.text.Cutter = .of(turn.text);
        while (cutter.next()) |piece| : (number += 1) {
            tell.from = @intFromPtr(piece.text.ptr) - @intFromPtr(r.prompt.ptr);
            tell.part = piece.text.len;
            var one = ask;
            one.seed = r.seed +% number *% 0x9e3779b97f4a7c15;
            const got = player.say(&voice, piece.text, &one, watch, stop, &samples) catch |err| return failed(job, err);
            endless += @intFromBool(got.endless);
            var spoken = delivery.trim(got.sound, rate / 25);
            if (spoken.len == 0) {
                empty += 1;
                continue;
            }
            if (speed != 1 or pitch != 1) spoken = delivery.alter(spoken, rate, speed, pitch, &altered);
            const some = @min(left, spoken.len);
            try output.add(spoken[0..some]);
            left -= some;
            if (some < spoken.len or left == 0) {
                cut = true;
                break :all;
            }
            const pause = @min(left, @as(usize, piece.pause_ms) * rate / 1000);
            try output.silence(pause);
            left -= pause;
        }
    }
    if (output.at == wav.HEADER_BYTES) return job.refuse(.input_invalid, "There is nothing in the text that can be spoken.");
    if (std.mem.indexOfAny(u8, r.prompt, "0123456789") != null) try note(job, "The model reads numbers best when they are written as words.");
    if (empty != 0) try note(job, print("{d} of the text's pieces were left silent: try another seed.", .{empty}));
    if (endless != 0) try note(job, print("{d} of the text's pieces did not come to an end by themselves: listen to them, or try another seed.", .{endless}));
    try output.end(cut);
}
/// Less than this of 1 is as good as none.
const least = 0.15;
fn strongest(mix: *const feelings.Mix) usize {
    return std.mem.indexOfMax(f32, mix);
}
fn note(job: *const Job, text: []const u8) !void {
    try say(.{ .note = .{ .id = job.run.id, .text = text } });
}

/// A recording's voice, without the silence at its start.
fn copy(job: *Job, path: []const u8, v: *actor.Voice, short: []const u8) !void {
    var file = try engine.Recording.open(job, path);
    defer file.close();
    const from = file.source.rate;
    const x = delivery.trim(delivery.atRate(&file, @min(file.source.frames, voice_seconds * @as(usize, from)), from, heard_rate, &heard), heard_rate / 20);
    if (x.len < heard_rate) return job.refuse(.input_invalid, short);
    player.learn(x, v) catch |err| return failed(job, err);
}
/// One of the voices that come with the model.
fn own(job: *Job, which: usize, name: []const u8, v: *actor.Voice) !void {
    const S = struct {
        // (messages name it, also after this)
        var file: [96]u8 = undefined;
    };
    const file = std.fmt.bufPrint(&S.file, "voices\\{s}.safetensors", .{name}) catch return job.refuse(.unsupported_option, "This model has no such voice.");
    var room: [4200]u8 = undefined;
    const path = std.fmt.bufPrint(&room, "{s}\\{s}", .{ try engine.folderOf(job, which), file }) catch return job.refuse(.internal, "The folder's name is too long.");
    var map = gen.mapFile(engine.io, path) catch |err| return if (err == error.FileNotFound) job.refuse(.model_missing, print("The model's file {s} is missing.", .{file})) else job.refuse(.model_invalid, print("The model's file {s} can not be read.", .{file}));
    defer map.destroy(engine.io);
    gen.weights.file_name = file;
    var tensors: gen.weights.SafetensorsOf(8) = .{};
    tensors.open(map.memory) catch |err| return failed(job, err);
    const t = tensors.tensor("embedding", &.{v.len}) catch |err| return failed(job, err);
    @memcpy(v, actor.numbers.plain(t) catch |err| return failed(job, err));
}

/// What the feelings do to a voice.
fn direct(job: *Job, which: usize) !void {
    if (directed) return;
    const name = "feelings.safetensors";
    var room: [4200]u8 = undefined;
    var map = found: {
        if (engine.beside(&room, "." ++ name)) |path| {
            if (gen.mapFile(engine.io, path)) |x| break :found x else |err| if (err != error.FileNotFound) return job.refuse(.model_invalid, print("The model's file {s} can not be read.", .{name}));
        } else |_| {}
        const path = std.fmt.bufPrint(&room, "{s}\\{s}", .{ try engine.folderOf(job, which), name }) catch return job.refuse(.internal, "The folder's name is too long.");
        break :found gen.mapFile(engine.io, path) catch |err| return if (err == error.FileNotFound) job.refuse(.model_missing, print("The model's file {s} is missing.", .{name})) else job.refuse(.model_invalid, print("The model's file {s} can not be read.", .{name}));
    };
    defer map.destroy(engine.io);
    gen.weights.file_name = name;
    directions.read(map.memory) catch |err| return failed(job, err);
    directed = true;
}

/// The model of meanings, and what its examples look like to it.
fn understand(job: *Job, which: usize) !void {
    if (meaning.ready) return;
    var bytes: [2][]const u8 = undefined;
    const before = engine.loaded.map_count;
    errdefer while (engine.loaded.map_count > before) {
        engine.loaded.map_count -= 1;
        engine.loaded.maps[engine.loaded.map_count].destroy(engine.io);
    };
    try engine.openFiles(job, try engine.folderOf(job, which), &.{ "meaning\\model.safetensors", "meaning\\sentencepiece.bpe.model" }, &bytes);
    // (behind what the player uses)
    const all: []u8 = engine.loaded.memory.?;
    const rest = all[std.mem.alignForward(usize, actor.room_bytes, 64)..];
    meaning.model.init(bytes[0], bytes[1], @alignCast(rest)) catch |err| {
        std.debug.print("sound_engine: meaning: {t}\n", .{err});
        return job.refuse(.model_invalid, print("The model's file {s} is damaged or of another kind. Download it again.", .{"meaning\\model.safetensors"}));
    };
    for (&meaning.judge.examples, &feelings.examples, 0..) |*rows, *texts, k| {
        try job.progress("listening", k, kinds);
        for (rows, texts) |*row, text| _ = meaning.model.embed(&meaning.work, .query, text, row, &engine.pool, cancel(job)) catch |err| return unread(job, err);
    }
    meaning.judge.learn();
    std.debug.print("sound_engine: {d} of {d} examples are found by the others, at {d}\n", .{ meaning.judge.right, kinds * each, meaning.judge.warmth });
    meaning.ready = true;
}
fn cancel(job: *Job) e5.Cancel {
    return .{ .context = job, .requested = &Job.stop };
}
/// How much of each feeling a text tells.
fn judge(job: *Job, text: []const u8, mix: *feelings.Mix) !void {
    var row: [e5.dimension]f32 = undefined;
    _ = meaning.model.embed(&meaning.work, .query, text, &row, &engine.pool, cancel(job)) catch |err| return unread(job, err);
    var share: [kinds]f32 = undefined;
    meaning.judge.judge(&row, &share);
    mix.* = share[0..feelings.count].*;
    var room: [80]u8 = undefined;
    std.debug.print("sound_engine: a text with {s}\n", .{feelings.told(mix, &room)});
}
fn unread(job: *const Job, err: anyerror) anyerror {
    if (err == error.Cancelled) return err;
    return job.refuse(.model_invalid, print("The model's file {s} is damaged or of another kind. Download it again.", .{"meaning\\model.safetensors"}));
}

/// Loads the model, if it is not there.
fn ready(job: *Job, which: usize) !void {
    if (engine.loaded.which == which) return;
    engine.loaded.drop();
    errdefer engine.loaded.drop();
    const from = engine.now();
    const folder = try engine.folderOf(job, which);
    var bytes: [3][]const u8 = undefined;
    try engine.openFiles(job, folder, &.{ "model.safetensors", "tokenizer.json", "zac-1-decoder-keep2_plain.safetensors" }, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    engine.loaded.memory = System.take(memory_bytes) catch return job.refuse(.out_of_memory, "There is not enough memory for this model.");
    player.open(.{ .thinker = bytes[0], .letters = bytes[1], .sounder = bytes[2] }, &engine.pool, engine.loaded.memory.?) catch |err| return failed(job, err);
    engine.loaded.feelings = true;
    engine.loaded.which = which;
    engine.loaded.load_ms = (engine.now() - from) / std.time.ns_per_ms;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    var text: [64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = "the processor" },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&text, "{d:.1} GB", .{engine.gigabytes(memory_bytes)}) catch unreachable },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = Static.manifest.models.items[which].id, .load_ms = engine.loaded.load_ms, .facts = facts } });
}

/// Tells what went wrong.
fn failed(job: *Job, err: anyerror) anyerror {
    switch (err) {
        error.Cancelled, error.Told => return err,
        error.NotText => return job.refuse(.input_invalid, "The text has letters that can not be read."),
        error.TooLong => return job.refuse(.input_too_large, "A sentence of the text is too long."),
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

    fn say(raw: *anyopaque, phase: actor.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        // Of a piece's time the words take the most.
        const all = @max(1, total);
        const at = switch (phase) {
            .tell => 80 * done,
            .speak => 80 * all + 20 * done,
        };
        t.job.progress("speaking", @min(t.total, t.from + t.part * at / (100 * all)), t.total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
};
