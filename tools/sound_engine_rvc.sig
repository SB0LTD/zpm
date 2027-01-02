//! Recordings of sound_engine in the voice of a file made with RVC.
//!
//! The model's `path` is a folder with pytorch_model.bin of
//! lengyue233/content-vec-best as content-vec-best.bin, and rmvpe.pt, which
//! may also lie in the folder of SoulX-Singer beside it. The voice is a file
//! of the user's, NAME.pth as RVC writes it ("assets/weights"), and if there
//! is one its index, added_IVF....index; a name without a folder is looked
//! for in the folder "voices" beside the model's files. None is shipped.
//!
//! It wants one voice alone: a song with music goes through one of the
//! separators first.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const media = @import("media_protocol");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const changer = sound.changer;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const Map = std.Io.File.MemoryMap;
const say = engine.say;
const print = engine.print;

// (sets itself up when it is opened; with values here it would lie in the program)
var maker: changer.Changer = undefined;
/// The user's two files. They stay open while they are used.
var voice_file: Opened = .{};
var index_file: Opened = .{};
var index: changer.index.Index = undefined;

const Opened = struct {
    map: ?Map = null,
    path: [4200]u8 = undefined,
    n: usize = 0,

    fn close(o: *Opened) void {
        if (o.map) |*m| m.destroy(engine.io);
        o.map = null;
        o.n = 0;
    }
    fn is(o: *const Opened, path: []const u8) bool {
        return o.map != null and std.mem.eql(u8, o.path[0..o.n], path);
    }
    fn open(o: *Opened, path: []const u8) !void {
        o.close();
        o.map = try gen.mapFile(engine.io, path);
        @memcpy(o.path[0..path.len], path);
        o.n = path.len;
    }
    fn bytes(o: *const Opened) []const u8 {
        return o.map.?.memory;
    }
};

pub fn isOne(m: *const media.Model) bool {
    return std.mem.eql(u8, m.id, "rvc");
}
/// Before the card is closed.
pub fn close() void {
    maker.end();
    voice_file.close();
    index_file.close();
}

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    const o = &Static.options;
    if (r.task != .convert) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.load_only) return ready(job, which);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    if (r.ranges.n != 0) return job.refuse(.unsupported_option, "This model changes the whole recording.");
    if (r.cast.n != 0) return job.refuse(.unsupported_option, "This model gives the whole recording one voice.");
    if (r.voice.len != 0 or r.voice_file.len != 0) return job.refuse(.unsupported_option, "This model speaks only with voices trained for it. Name the voice's file among the options.");
    if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to change.");
    var rooms: [2][4200]u8 = undefined;
    const folder = try engine.folderOf(job, which);
    const voice = try pathOf(job, folder, o.voice_model, ".pth", &rooms[0]) orelse return job.refuse(.input_invalid, "Name the voice's file, one that RVC has written, as C:\\Files\\anna.pth.");
    const like = try pathOf(job, folder, o.voice_index, ".index", &rooms[1]);
    const ask: changer.Ask = .{
        .shift = @floatCast(o.pitch orelse 0),
        .blend = @floatCast(o.blend orelse 0),
        .protect = @floatCast(o.protect orelse 0.33),
        .envelope = @floatCast(o.envelope orelse 0.25),
        .seed = r.seed,
    };
    if (ask.blend > 0 and like == null) return job.refuse(.unsupported_option, "To blend, name the voice's index file as well, or set the blend to 0.");
    var source = try engine.Recording.open(job, r.source);
    defer source.close();
    if (source.seconds() > changer.max_seconds) return job.refuse(.input_too_large, std.fmt.comptimePrint("The recording has at most {d} minutes.", .{changer.max_seconds / 60}));
    if (source.seconds() < 0.5) return job.refuse(.input_invalid, "The recording is too short.");

    try ready(job, which);
    try takeVoice(job, voice);
    const form = maker.form.?;
    const who: u64 = @intFromFloat(@max(0, @round(o.speaker_number orelse 0)));
    if (who >= form.speakers) return job.refuse(.unsupported_option, print("This voice's file has {d} speakers, counted from 0.", .{form.speakers}));
    maker.speaker(who) catch |err| return failed(job, err);
    if (ask.blend > 0) try takeIndex(job, like.?, form.said);
    if (!form.pitched and ask.shift != 0) try note(job, "This voice was trained without pitch, so it can not be moved.");

    const from = source.source.rate;
    const frames = source.source.frames;
    const low_n = delivery.raisedLength(frames, from, changer.rate);
    // (a little more than ten minutes would be a row too many)
    const heard: usize = @min(low_n, changer.max_rows * changer.frame);
    const rows = changer.Changer.count(heard);
    const hop: usize = @intCast(form.hop());
    const room_n = changer.Changer.roomFor(low_n);
    const memory = System.take((low_n + room_n + rows * hop) * 4) catch return job.refuse(.out_of_memory, "There is not enough memory for a recording of this length.");
    defer System.give(memory);
    const all = std.mem.bytesAsSlice(f32, memory);
    const low = delivery.atRate(&source, frames, from, changer.rate, all[0..low_n]);
    var top: f32 = 0;
    for (low) |v| top = @max(top, @abs(v));
    if (top < 1e-4) return job.refuse(.input_invalid, "The recording is silent.");
    const made = all[low_n + room_n ..][0 .. rows * hop];
    var tell: Tell = .{ .job = job };
    _ = maker.change(&ask, all[0..heard], all[low_n..][0..room_n], if (ask.blend > 0) &index else null, .{ .context = &tell, .say = &Tell.say }, made) catch |err| return failed(job, err);

    var output: engine.Output = undefined;
    try output.begin(job, "voice");
    defer output.leave();
    output.rate = form.rate();
    try output.add(made[0..@min(made.len, delivery.raisedLength(frames, from, form.rate()))]);
    try output.end(false);
}
fn note(job: *const Job, text: []const u8) !void {
    try say(.{ .note = .{ .id = job.run.id, .text = text } });
}

/// The whole path of a file the user named; null: none was named.
fn pathOf(job: *const Job, folder: []const u8, raw: []const u8, comptime end: []const u8, room: *[4200]u8) !?[]const u8 {
    const name = std.mem.trim(u8, raw, " \t\r\n\"");
    if (name.len == 0) return null;
    const more = if (std.ascii.endsWithIgnoreCase(name, end)) "" else end;
    return (if (std.fs.path.isAbsolute(name))
        std.fmt.bufPrint(room, "{s}{s}", .{ name, more })
    else
        std.fmt.bufPrint(room, "{s}" ++ sep ++ "voices" ++ sep ++ "{s}{s}", .{ folder, name, more })) catch return job.refuse(.unsupported_option, "The name of the voice's file is too long.");
}
/// At most 60 letters from the end of a file's name.
fn tail(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    var from = name.len -| 60;
    while (from < name.len and name[from] & 0xc0 == 0x80) from += 1;
    return name[from..];
}
/// Loads the voice, if it is not there.
fn takeVoice(job: *Job, path: []const u8) !void {
    if (maker.form != null and voice_file.is(path)) return;
    maker.form = null;
    voice_file.open(path) catch |err| {
        std.debug.print("sound_engine: {s}: {t}\n", .{ path, err });
        return job.refuse(.input_invalid, print("The voice's file {s} can not be opened.", .{tail(path)}));
    };
    gen.weights.file_name = tail(voice_file.path[0..voice_file.n]);
    maker.voice(voice_file.bytes()) catch |err| switch (err) {
        error.Cancelled, error.Card, error.OutOfMemory => return failed(job, err),
        else => {
            std.debug.print("sound_engine: {t}: {s}: {s}\n", .{ err, path, gen.weights.misfit });
            return job.refuse(.input_invalid, print("{s} is no voice of RVC that this engine knows: {s}.", .{ tail(path), gen.weights.misfit }));
        },
    };
}
fn takeIndex(job: *Job, path: []const u8, wide: u64) !void {
    if (!index_file.is(path)) {
        index_file.open(path) catch |err| {
            std.debug.print("sound_engine: {s}: {t}\n", .{ path, err });
            return job.refuse(.input_invalid, print("The index {s} can not be opened.", .{tail(path)}));
        };
        index.open(index_file.bytes()) catch |err| {
            index_file.close();
            return job.refuse(.input_invalid, switch (err) {
                error.Empty => "This index is empty: of the two files that training writes, take the one whose name begins with \"added\".",
                else => print("{s} is no index of RVC, or it is damaged.", .{tail(path)}),
            });
        };
    }
    if (index.wide != wide) return job.refuse(.input_invalid, "The index belongs to another voice: one is of RVC's version 1, the other of version 2.");
}

/// Loads what every voice needs, if it is not there.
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
    var bytes: [2][]const u8 = undefined;
    try engine.openFiles(job, folder, &.{ changer.said_name, pitchIn(folder) }, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    maker.read(.{ .said = bytes[0], .pitch = bytes[1] }) catch |err| return failed(job, err);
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
    engine.loaded.rvc = true;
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
/// What finds the pitch may lie in the folder of SoulX-Singer.
fn pitchIn(folder: []const u8) []const u8 {
    const other = ".." ++ sep ++ "soulx-singer" ++ sep ++ changer.pitch_name;
    for ([_][]const u8{ changer.pitch_name, other }) |name| {
        var room: [4300]u8 = undefined;
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{s}", .{ folder, name }) catch continue;
        std.Io.Dir.cwd().access(engine.io, path, .{}) catch continue;
        return name;
    }
    return changer.pitch_name;
}

/// Tells what went wrong.
fn failed(job: *Job, err: anyerror) anyerror {
    switch (err) {
        error.Cancelled, error.Told => return err,
        error.OutOfMemory => return job.refuse(.out_of_memory, print("This needs {d:.1} GB of memory, and so much can not be had now.", .{engine.gigabytes(maker.whole)})),
        error.NotSound => return job.refuse(.internal, "The voice's file made no sound out of this recording. It may be damaged."),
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

    fn say(raw: *anyopaque, phase: changer.Phase, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(phase, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, phase: changer.Phase, done: u64, total: u64) !void {
        const name = switch (phase) {
            .load => {
                const time = engine.now();
                if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
                t.job.told_ns = time;
                return engine.say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, total))) } });
            },
            .listen => "listening",
            .change => "changing the voice",
        };
        return t.job.progress(name, done, total);
    }
};
