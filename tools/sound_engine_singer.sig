//! Songs of sound_engine sung again by another voice, with SoulX-Singer.
//!
//! The model's `path` is a folder with model-svc.pt of
//! Soul-AILab/SoulX-Singer, rmvpe/rmvpe.pt of
//! Soul-AILab/SoulX-Singer-Preprocess as rmvpe.pt, and model.safetensors of openai/whisper-base
//! as whisper-base.safetensors. If model-svc.pt is not there, the file for
//! few steps, model-svc-mf.pt, is taken.
//!
//! It wants the singer alone: a song with music goes through one of the
//! separators first. The voice is a recording of its own, up to half a
//! minute of which is used; the app asks for the singer's consent before it
//! keeps one, as for a copied voice.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const media = @import("media_protocol");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const singer = sound.singer;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const say = engine.say;
const print = engine.print;
const rate = singer.rate;
const low_rate = sound.sound_in.RATE;

/// Rows of the voice's recording that are needed: one second.
const least_voice = singer.per_second;
const names = [_][]const u8{ "model-svc.pt", "model-svc-mf.pt" };
/// More steps gain nothing with the second one.
const most_quick = 8;

// (sets itself up when it is opened; with values here it would lie in the program)
var maker: singer.Singer = undefined;
var voice_high: [singer.max_voice * singer.frame_out]f32 = undefined;
var voice_low: [singer.max_voice * singer.frame_in]f32 = undefined;

pub fn isOne(m: *const media.Model) bool {
    return std.mem.startsWith(u8, m.id, "soulx-singer");
}
/// Before the card is closed.
pub fn close() void {
    maker.end();
}

/// Sound that lies in memory, silence around it.
const Whole = struct {
    x: []const f32,
    pub fn at(w: @This(), i: i64) f32 {
        return if (i < 0 or i >= w.x.len) 0 else w.x[@intCast(i)];
    }
};

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const o = &Static.options;
    if (r.task != .convert) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.load_only) return ready(job, which);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    if (r.ranges.n != 0) return job.refuse(.unsupported_option, "This model changes the whole recording.");
    if (r.cast.n != 0) return job.refuse(.unsupported_option, "This model gives the whole recording one voice.");
    if (r.voice.len != 0) return job.refuse(.unsupported_option, "This model has no voices of its own. Choose a saved one.");
    if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to change.");
    if (r.voice_file.len == 0) return job.refuse(.input_invalid, "Choose the voice that shall sing it.");
    var ask: singer.Ask = .{ .seed = r.seed, .match = o.match orelse true };
    if (o.pitch) |x| ask.shift = @intFromFloat(@round(std.math.clamp(x, -36, 36)));
    if (o.guidance) |x| ask.guidance = @floatCast(@max(0, x));
    var source = try engine.Recording.open(job, r.source);
    defer source.close();
    if (source.seconds() > singer.max_seconds) return job.refuse(.input_too_large, std.fmt.comptimePrint("The recording has at most {d} minutes.", .{singer.max_seconds / 60}));
    if (source.seconds() < 0.5) return job.refuse(.input_invalid, "The recording is too short.");
    const led = try readVoice(job, r.voice_file);

    const from = source.source.rate;
    const frames = source.source.frames;
    const length = delivery.raisedLength(frames, from, rate);
    // (half a sample more than ten minutes would be a row too many)
    const rows: usize = @min(singer.max_rows, singer.Singer.count(length));
    const low_n = delivery.raisedLength(frames, from, low_rate);
    const room_n = singer.Singer.roomFor(low_n);
    const memory = System.take((low_n + room_n + rows * singer.frame_out) * 4) catch return job.refuse(.out_of_memory, "There is not enough memory for a recording of this length.");
    defer System.give(memory);
    const all = std.mem.bytesAsSlice(f32, memory);
    const low = delivery.atRate(&source, frames, from, low_rate, all[0..low_n]);
    const room = all[low_n..][0..room_n];
    const made = all[low_n + room_n ..][0 .. rows * singer.frame_out];

    try ready(job, which);
    const quick = maker.quick();
    const usual: f64 = if (quick) 4 else 32;
    ask.steps = @intFromFloat(@round(std.math.clamp(o.steps orelse usual, 1, @as(f64, if (quick) most_quick else singer.max_steps))));
    if (quick) try note(job, print("This is the model's file for few steps: it works with {d}, and without guidance.", .{ask.steps}));
    var tell: Tell = .{ .job = job };
    const got = maker.sing(&ask, .{ voice_high[0 .. led * singer.frame_out], voice_low[0 .. led * singer.frame_in] }, low, room, .{ .context = &tell, .say = &Tell.say }, made) catch |err| return switch (err) {
        error.VoiceSilent => job.refuse(.input_invalid, "Nobody sings or speaks clearly in the voice's recording."),
        error.SongSilent => job.refuse(.input_invalid, "No voice was found in the recording."),
        else => failed(job, err),
    };
    if (got.shift != 0) try note(job, print("The song's middle is at {d:.0} Hz, the voice's at {d:.0} Hz: moved by {d} half tones.", .{ got.song, got.voice, got.shift }));
    var output: engine.Output = undefined;
    try output.begin(job, "song");
    defer output.leave();
    output.rate = rate;
    try output.add(made[0..@min(made.len, length)]);
    try output.end(false);
}
fn note(job: *const Job, text: []const u8) !void {
    try say(.{ .note = .{ .id = job.run.id, .text = text } });
}

/// The voice's recording without the silence at its start, at both rates.
/// Returns its rows.
fn readVoice(job: *const Job, path: []const u8) !usize {
    var file = try engine.Recording.open(job, path);
    defer file.close();
    const from = file.source.rate;
    const seconds = singer.max_voice / singer.per_second;
    const all = delivery.atRate(&file, @min(file.source.frames, seconds * @as(usize, from)), from, rate, &voice_high);
    const heard = delivery.trim(all, rate / 20);
    const n: usize = @min(singer.max_voice, heard.len / singer.frame_out);
    if (n < least_voice) return job.refuse(.input_invalid, "The voice's recording is too short: it needs at least one second, and ten to thirty are best.");
    const high = voice_high[0 .. n * singer.frame_out];
    std.mem.copyForwards(f32, high, heard[0..high.len]);
    _ = delivery.atRate(Whole{ .x = high }, high.len, rate, low_rate, voice_low[0 .. n * singer.frame_in]);
    return n;
}

fn fileOf(folder: []const u8) []const u8 {
    for (names) |name| {
        var room: [4200]u8 = undefined;
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{s}", .{ folder, name }) catch continue;
        std.Io.Dir.cwd().access(engine.io, path, .{}) catch continue;
        return name;
    }
    return names[0];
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
    const name = fileOf(folder);
    var bytes: [3][]const u8 = undefined;
    try engine.openFiles(job, folder, &.{ name, singer.words_name, singer.pitch_name }, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    maker.read(.{ .singer = bytes[0], .singer_name = name, .words = bytes[1], .pitch = bytes[2] }) catch |err| return failed(job, err);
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
    engine.loaded.singer = true;
    engine.loaded.which = which;
    engine.loaded.load_ms = (engine.now() - from) / std.time.ns_per_ms;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    var text: [64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (engine.on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&text, "{d:.1} GB", .{engine.gigabytes(need)}) catch unreachable },
        .{ .name = "File", .value = name },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = Static.manifest.models.items[which].id, .load_ms = engine.loaded.load_ms, .facts = facts } });
}

/// Tells what went wrong.
fn failed(job: *Job, err: anyerror) anyerror {
    switch (err) {
        error.Cancelled, error.Told => return err,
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

    fn say(raw: *anyopaque, phase: singer.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(phase, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, phase: singer.Phase, done: u64, total: u64) !void {
        const name = switch (phase) {
            .load => {
                const time = engine.now();
                if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
                t.job.told_ns = time;
                return engine.say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, total))) } });
            },
            .listen => "listening",
            .paint => "singing",
            .sound => "making sound",
        };
        return t.job.progress(name, done, total);
    }
};
