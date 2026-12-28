//! Changed voices of sound_engine: a recording said again by another voice,
//! with Chatterbox's converter.
//!
//! The model's `path` is a folder with s3gen.safetensors of
//! ResembleAI/chatterbox. The voice is a recording of its own, one to ten
//! seconds of which are used; the app asks for the speaker's consent before
//! it keeps one, as for a copied voice.
//!
//! The voice "nobody" is made up (nobody.sig): the recording's speaker shall
//! not be known by it. How alike the result still is to them is measured with
//! the model's own ear and said.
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
const nobody = converter.nobody;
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

/// The voice that nobody has, in the description.
const hidden_id = "nobody";
/// So many made-up voices are tried on a part of the recording at most.
const max_tries = 12;
/// The part by which voices are compared, in frames of 40 ms.
const compared = converter.max_voice;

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
    if (r.voice.len != 0 and !std.mem.eql(u8, r.voice, hidden_id)) return job.refuse(.unsupported_option, "This model has no such voice.");
    if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to change.");
    const hidden = r.voice.len != 0;
    if (hidden and r.voice_file.len != 0) return job.refuse(.unsupported_option, "A speaker has one voice: a named one or a recording.");
    if (!hidden and r.voice_file.len == 0) return job.refuse(.input_invalid, "Choose the voice that shall say it.");
    const which_voice: u64 = @intFromFloat(@max(0, @round(o.made_voice orelse 0)));
    if (!hidden and which_voice != 0) return job.refuse(.unsupported_option, "Only a made-up voice has a number. Set it back to 0.");
    if (hidden and (o.match orelse false)) return job.refuse(.unsupported_option, "A made-up voice has no recording whose pitch could be matched. Move the pitch by hand instead.");
    var source = try engine.Recording.open(job, r.source);
    defer source.close();
    if (source.seconds() > converter.max_seconds) return job.refuse(.input_too_large, std.fmt.comptimePrint("The recording has at most {d} minutes.", .{converter.max_seconds / 60}));
    const samples = source.source.samples();
    if (samples < converter.frame_in * 5) return job.refuse(.input_invalid, "The recording is too short.");
    const n = if (hidden) 0 else try readVoice(job, r.voice_file);
    const ask: converter.Ask = .{
        .guidance = @floatCast(o.guidance orelse 0.7),
        .similarity = @floatCast(o.similarity orelse 1),
        .clarity = @floatCast(o.clarity orelse 1),
        .length = std.math.clamp(o.length orelse 1, converter.least_length, converter.most_length),
        .steps = @intFromFloat(@round(std.math.clamp(o.steps orelse 10, 1, converter.flow.max_steps))),
        .seed = r.seed,
    };

    var output: engine.Output = undefined;
    try ready(job, which);
    const frames = converter.Converter.framesOf(samples);
    // Rows, pitch twice, sound, and the sound once more if its pitch is moved.
    const rows_n = converter.rowsOf(frames, ask.length);
    const values = rows_n * (converter.ears.pitches + 2 + 2 * converter.throat.frame);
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
    const made = Part.of(&rest, rows_n * converter.throat.frame);

    var tell: Tell = .{ .job = job };
    const watch: converter.Watch = .{ .context = &tell, .say = &Tell.say };
    if (!hidden) maker.learn(voice_sound[0 .. n * converter.frame_out], voice_low[0 .. n * converter.frame_in], &voice) catch |err| return failed(job, err);
    resampler.init(source.source);
    const heard = maker.listen(&resampler, samples, watch, &numbers) catch |err| return failed(job, err);
    // Where the speaker is heard best: there the voices are compared.
    var place: Place = .{};
    var speaker: [converter.likeness.values]f32 = undefined;
    var there = false;
    if (hidden) {
        place = loudest(samples);
        const part = voice_low[0 .. place.n * converter.frame_in];
        resampler.read(place.from * converter.frame_in, part);
        var top: f32 = 0;
        for (part) |x| top = @max(top, @abs(x));
        if (top < 1e-4) return job.refuse(.input_invalid, "The recording is silent.");
        maker.who(part, &speaker) catch |err| return failed(job, err);
        tell.trying = true;
        there = try makeUp(job, if (which_voice != 0) which_voice else r.seed, &speaker, heard, place, &ask, watch, rows, hz, made);
        tell.trying = false;
    }
    // (a short recording was painted whole while trying)
    if (!there) {
        maker.paint(&voice, heard, &ask, watch, rows) catch |err| return failed(job, err);
        maker.pitch(rows, hz) catch |err| return failed(job, err);
        maker.speak(rows, hz, r.seed, watch, made) catch |err| return failed(job, err);
    }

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
    const whole: f64 = @floatFromInt(delivery.raisedLength(samples, sound.sound_in.RATE, rate));
    const length: usize = @min(made.len, @as(usize, @intFromFloat(@round(whole * ask.length))));
    var result: []const f32 = made[0..length];
    if (@abs(shift) >= least_shift) {
        try job.progress("moving the pitch", 0, 1);
        result = delivery.alter(result, rate, 1, std.math.pow(f64, 2, shift / 12), rest);
        try job.progress("moving the pitch", 1, 1);
    }
    if (hidden) {
        const start: usize = @min(result.len, converter.rowsOf(place.from, ask.length) * converter.throat.frame);
        const now = likeness(result[start..], &speaker) catch |err| return failed(job, err);
        try say(.{ .note = .{ .id = r.id, .text = if (now < nobody.same)
            print("Compared with the speaker of the recording, the new voice has a likeness of {d:.2}. From {d:.2} on, two recordings count as the same person. The words and the way of speaking are still theirs.", .{ now, nobody.same })
        else
            print("The new voice is still too much like the speaker of the recording: a likeness of {d:.2}, and from {d:.2} on two recordings count as the same person. Try another made-up voice or another pitch.", .{ now, nobody.same }) } });
    }
    try output.begin(job, "voice");
    defer output.leave();
    output.rate = rate;
    try output.add(result);
    try output.end(false);
}

/// A part of the recording, in frames of 40 ms.
const Place = struct { from: usize = 0, n: usize = 0 };
/// The loudest ten seconds of the recording, or all of a shorter one.
fn loudest(samples: usize) Place {
    const frames = samples / converter.frame_in;
    if (frames <= compared) return .{ .n = frames };
    const S = struct {
        var second: [sound.sound_in.RATE]f32 = undefined;
        var power: [converter.max_seconds + 1]f64 = undefined;
    };
    const per = sound.sound_in.RATE / converter.frame_in;
    const seconds: usize = @min(S.power.len, frames / per);
    for (S.power[0..seconds], 0..) |*p, i| {
        resampler.read(i * S.second.len, &S.second);
        p.* = 0;
        for (S.second) |x| p.* += @as(f64, x) * x;
    }
    return .{ .from = loudestOf(S.power[0..seconds], compared / per) * per, .n = compared };
}
/// Where the `n` neighbours with the largest sum begin.
fn loudestOf(power: []const f64, n: usize) usize {
    var best: usize = 0;
    var most: f64 = -1;
    for (0..power.len + 1 - n) |i| {
        var sum: f64 = 0;
        for (power[i..][0..n]) |p| sum += p;
        if (sum > most) {
            most = sum;
            best = i;
        }
    }
    return best;
}
/// How alike the first ten seconds of a sound at the result's rate are to a
/// speaker.
fn likeness(x: []const f32, speaker: *const [converter.likeness.values]f32) !f32 {
    const some = x[0..@min(x.len, compared * converter.frame_out)];
    var low = delivery.atRate(Samples{ .x = some }, some.len, rate, sound.sound_in.RATE, &voice_low);
    // (a fifth of a second is the least that is listened to)
    if (low.len < 3200) {
        @memset(voice_low[low.len..3200], 0);
        low = voice_low[0..3200];
    }
    var now: [converter.likeness.values]f32 = undefined;
    try maker.who(low, &now);
    return nobody.alike(&now, speaker);
}
/// Puts a voice into `voice` that nobody has and that does not sound like the
/// speaker when it says a part of the recording; if none of a few does, the
/// one that is least like them. The rest is room for the trial. True: the
/// part was all of the recording, and the room holds the result.
fn makeUp(job: *Job, seed: u64, speaker: *const [converter.likeness.values]f32, heard: []const u16, place: Place, ask: *const converter.Ask, watch: converter.Watch, rows: []f32, hz: []f32, made: []f32) !bool {
    // (a last frame that is only partly there belongs to it)
    const part = if (heard.len <= place.n + 1) heard else heard[place.from..@min(heard.len, place.from + place.n)];
    const n = converter.rowsOf(part.len, ask.length);
    const some = rows[0 .. n * converter.ears.pitches];
    var next: usize = 0;
    var best: usize = 0;
    var least: f32 = 2;
    for (0..max_tries) |_| {
        const taken = maker.makeUp(seed, speaker, next, &voice);
        maker.paint(&voice, part, ask, watch, some) catch |err| return failed(job, err);
        maker.pitch(some, hz[0..n]) catch |err| return failed(job, err);
        maker.speak(some, hz[0..n], ask.seed, watch, made[0 .. n * converter.throat.frame]) catch |err| return failed(job, err);
        const now = likeness(made[0 .. n * converter.throat.frame], speaker) catch |err| return failed(job, err);
        std.debug.print("sound_engine: made-up voice {d}: likeness {d:.3}\n", .{ taken, now });
        if (now < nobody.strangers) return part.len == heard.len;
        if (now < least) {
            least = now;
            best = taken;
        }
        next = taken + 1;
    }
    _ = maker.makeUp(seed, speaker, best, &voice);
    return false;
}
/// For `delivery.atRate`.
const Samples = struct {
    x: []const f32,
    pub fn at(w: @This(), i: i64) f32 {
        return if (i < 0 or i >= w.x.len) 0 else w.x[@intCast(i)];
    }
};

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
    const high = voice_sound[0 .. @as(usize, n) * converter.frame_out];
    _ = delivery.atRate(Samples{ .x = high }, high.len, rate, sound.sound_in.RATE, voice_low[0 .. @as(usize, n) * converter.frame_in]);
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
    /// A made-up voice says a part first.
    trying: bool = false,

    fn say(raw: *anyopaque, phase: converter.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(phase, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, phase: converter.Phase, done: u64, total: u64) !void {
        const name = if (t.trying and phase != .load) "trying a made-up voice" else switch (phase) {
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
