//! Changed voices of sound_engine: a recording said again by another voice,
//! with Chatterbox's converter.
//!
//! The model's `path` is a folder with s3gen.safetensors of
//! ResembleAI/chatterbox. The voice is a recording of its own, one to ten
//! seconds of which are used; the app asks for the speaker's consent before
//! it keeps one, as for a copied voice.
const std = @import("std");
const media = @import("media_protocol");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const converter = sound.converter;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const say = engine.say;
const print = engine.print;
const rate = converter.rate;

/// Seconds of the voice's recording that are looked through for its start.
const voice_seconds = 30;
/// The least change of pitch that is worth the work, in half tones.
const least_shift = 0.1;

// (sets itself up when it is opened; with values here it would lie in the program)
var maker: converter.Converter = undefined;
var resampler: sound.sound_in.Resampler = undefined;
var voice: converter.Voice = undefined;
var voice_sound: [voice_seconds * rate]f32 = undefined;
var voice_low: [converter.max_voice * converter.frame_in]f32 = undefined;
var numbers: [converter.max_frames + 1]u16 = undefined;

/// Before the card is closed.
pub fn close() void {
    maker.end();
}

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const o = &Static.options;
    if (r.load_only) return ready(job, which);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    if (r.ranges.n != 0) return job.refuse(.unsupported_option, "This model changes the whole recording.");
    if (r.cast.n != 0) return job.refuse(.unsupported_option, "This model gives the whole recording one voice.");
    if (r.voice.len != 0) return job.refuse(.unsupported_option, "This model has no voices of its own. Choose a saved one.");
    if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to change.");
    if (r.voice_file.len == 0) return job.refuse(.input_invalid, "Choose the voice that shall say it.");
    var source = try engine.Recording.open(job, r.source);
    defer source.close();
    if (source.seconds() > converter.max_seconds) return job.refuse(.input_too_large, std.fmt.comptimePrint("The recording has at most {d} minutes.", .{converter.max_seconds / 60}));
    const samples = source.source.samples();
    if (samples < converter.frame_in * 5) return job.refuse(.input_invalid, "The recording is too short.");
    const n = try readVoice(job, r.voice_file);
    const high = voice_sound[0 .. n * converter.frame_out];
    const low = voice_low[0 .. n * converter.frame_in];

    var output: engine.Output = undefined;
    try ready(job, which);
    const frames = converter.Converter.framesOf(samples);
    // Rows, pitch twice, sound, and the sound once more if its pitch is moved.
    const rows_n = frames * converter.flow.rows_each;
    const values = rows_n * (converter.ears.pitches + 2) + 2 * frames * converter.frame_out;
    const memory = System.take(values * 4) catch return job.refuse(.out_of_memory, "There is not enough memory for a recording of this length.");
    defer System.give(memory);
    var rest: []f32 = std.mem.bytesAsSlice(f32, memory);
    const Part = struct {
        fn of(all: *[]f32, size: usize) []f32 {
            defer all.* = all.*[size..];
            return all.*[0..size];
        }
    };
    const rows = Part.of(&rest, rows_n * converter.ears.pitches);
    const hz = Part.of(&rest, rows_n);
    const room = Part.of(&rest, rows_n);
    const made = Part.of(&rest, frames * converter.frame_out);

    var tell: Tell = .{ .job = job };
    const watch: converter.Watch = .{ .context = &tell, .say = &Tell.say };
    maker.learn(high, low, &voice) catch |err| return failed(job, err);
    resampler.init(source.source);
    const heard = maker.listen(&resampler, samples, watch, &numbers) catch |err| return failed(job, err);
    maker.paint(&voice, heard, &.{ .guidance = @floatCast(o.guidance orelse 0.7), .steps = @intFromFloat(@round(o.steps orelse 10)), .seed = r.seed }, watch, rows) catch |err| return failed(job, err);
    maker.pitch(rows, hz) catch |err| return failed(job, err);
    maker.speak(rows, hz, r.seed, watch, made) catch |err| return failed(job, err);

    var shift = o.pitch orelse 0;
    if (o.match orelse false) {
        const own = converter.throat.middle(hz, room);
        const most = converter.max_voice * converter.flow.rows_each;
        var target_hz: [most]f32 = undefined;
        var target_room: [most]f32 = undefined;
        const target_n = voice.n * converter.flow.rows_each;
        maker.pitch(voice.rows[0 .. target_n * converter.ears.pitches], target_hz[0..target_n]) catch |err| return failed(job, err);
        const target = converter.throat.middle(target_hz[0..target_n], target_room[0..target_n]);
        if (own > 0 and target > 0) {
            const by = std.math.clamp(12 * std.math.log2(@as(f64, target) / own), -24, 24);
            shift += by;
            try say(.{ .note = .{ .id = r.id, .text = print("The voice speaks at {d:.0} Hz, the result at {d:.0} Hz: moved by {d:.1} half tones.", .{ target, own, by }) } });
        } else try say(.{ .note = .{ .id = r.id, .text = "One of the two recordings has no clear pitch, so it was not matched." } });
    }
    // As long as the recording: the last frame is only partly there.
    const length = @min(made.len, delivery.raisedLength(samples, sound.sound_in.RATE, rate));
    var result: []const f32 = made[0..length];
    if (@abs(shift) >= least_shift) {
        try job.progress("moving the pitch", 0, 1);
        result = delivery.alter(result, rate, 1, std.math.pow(f64, 2, shift / 12), rest);
        try job.progress("moving the pitch", 1, 1);
    }
    try output.begin(job, "voice");
    defer output.leave();
    output.rate = rate;
    try output.add(result);
    try output.end(false);
}

/// The voice's recording without the silence at its start, at both rates.
/// Returns its frames of 40 ms.
fn readVoice(job: *const Job, path: []const u8) !usize {
    var file = try engine.Recording.open(job, path);
    defer file.close();
    const from = file.source.rate;
    const all = delivery.atRate(&file, @min(file.source.frames, voice_seconds * @as(usize, from)), from, rate, &voice_sound);
    const heard = delivery.trim(all, rate / 20);
    const n = @min(converter.max_voice, heard.len / converter.frame_out);
    if (n < converter.min_voice) return job.refuse(.input_invalid, "The voice's recording is too short: it needs at least one second of speech, and ten are best.");
    std.mem.copyForwards(f32, voice_sound[0 .. @as(usize, n) * converter.frame_out], heard[0 .. @as(usize, n) * converter.frame_out]);
    const Whole = struct {
        x: []const f32,
        pub fn at(w: @This(), i: i64) f32 {
            return if (i < 0 or i >= w.x.len) 0 else w.x[@intCast(i)];
        }
    };
    const high = voice_sound[0 .. @as(usize, n) * converter.frame_out];
    _ = delivery.atRate(Whole{ .x = high }, high.len, rate, sound.sound_in.RATE, voice_low[0 .. @as(usize, n) * converter.frame_in]);
    return n;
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
    var bytes: [1][]const u8 = undefined;
    try engine.openFiles(job, try engine.folderOf(job, which), &.{"s3gen.safetensors"}, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    maker = .{};
    maker.read(bytes[0]) catch |err| return failed(job, err);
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
    engine.loaded.voices = true;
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

/// Tells what went wrong.
fn failed(job: *Job, err: anyerror) anyerror {
    switch (err) {
        error.Cancelled, error.Told => return err,
        error.OutOfMemory => return job.refuse(.out_of_memory, print("This needs {d:.1} GB of memory, and so much can not be had now.", .{engine.gigabytes(maker.whole)})),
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

    fn say(raw: *anyopaque, phase: converter.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(phase, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, phase: converter.Phase, done: u64, total: u64) !void {
        const name = switch (phase) {
            .load => {
                const time = engine.now();
                if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
                t.job.told_ns = time;
                return engine.say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, total))) } });
            },
            .listen => "listening",
            .tell => "speaking",
            .paint => "making",
            .speak => "making sound",
        };
        return t.job.progress(name, done, total);
    }
};
