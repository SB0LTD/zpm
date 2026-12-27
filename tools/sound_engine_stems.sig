//! Recordings taken apart by sound_engine: the voice and the rest with Kim's
//! Mel-Band RoFormer, or voice, drums, bass and other with Mini-BS-RoFormer.
//!
//! The model's `path` is a folder with MelBandRoformer.ckpt of
//! KimberleyJSN/melbandroformer; a model whose id ends in "-four" has
//! model.safetensors of HiDolen/Mini-BS-RoFormer-18M in it. The results are
//! as long as the recording, at 44.1 kHz, with one channel if it has one.
const std = @import("std");
const media = @import("media_protocol");
const sound = @import("sound_gen");
const engine = @import("sound_engine.sig");
const gen = sound.gen;
const System = gen.System;
const separator = sound.separator;
const delivery = sound.delivery;
const Job = engine.Job;
const Static = engine.Static;
const say = engine.say;
const print = engine.print;
const rate = separator.rate;

// (sets itself up when it is opened; with values here it would lie in the program)
var maker: separator.Separator = undefined;
/// The separator's room on this side.
var here: ?[]align(4096) u8 = null;

/// Before the card is closed.
pub fn close() void {
    maker.end();
    giveRoom();
}
fn giveRoom() void {
    if (here) |x| System.give(x);
    here = null;
}

/// The results in the order they are told, by their place in the model.
const Result = struct { name: []const u8, part: usize };
const Sink = struct {
    job: *Job,
    /// By the model's part; behind them what is left when the voice is gone.
    outputs: [max_results]engine.Output = undefined,
    n: usize = 0,
    parts: usize,
    sound: [2][]const f32,
    alone: bool,
    /// Samples louder than a file can hold.
    over: u64 = 0,
    failed: ?anyerror = null,

    const max_results = 5;
    var some: [2 * 8192]f32 = undefined;

    fn take(raw: *anyopaque, part: usize, from: usize, left: []const f32, right: []const f32) error{Cancelled}!void {
        const s: *Sink = @ptrCast(@alignCast(raw));
        s.write(part, from, left, right, false) catch |err| return s.stop(err);
        // Whatever is not the voice, so that both together are the recording.
        if (s.n > s.parts) s.write(part, from, left, right, true) catch |err| return s.stop(err);
    }
    fn stop(s: *Sink, err: anyerror) error{Cancelled} {
        s.failed = err;
        return error.Cancelled;
    }
    fn write(s: *Sink, part: usize, from: usize, left: []const f32, right: []const f32, rest: bool) !void {
        const to = &s.outputs[if (rest) s.parts else part];
        var done: usize = 0;
        while (done < left.len) {
            const n: usize = @min(some.len / 2, left.len - done);
            const wide: usize = if (s.alone) 1 else 2;
            for (0..n) |i| {
                var l = left[done + i];
                var r = right[done + i];
                if (rest) {
                    l = s.sound[0][from + done + i] - l;
                    r = s.sound[1][from + done + i] - r;
                }
                if (s.alone) {
                    some[i] = (l + r) / 2;
                } else {
                    some[2 * i] = l;
                    some[2 * i + 1] = r;
                }
            }
            for (some[0 .. n * wide]) |x| s.over += @intFromBool(@abs(x) > 1);
            try to.add(some[0 .. n * wide]);
            done += n;
        }
    }
};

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

pub fn work(job: *Job, which: usize) !void {
    const r = job.run;
    if (r.load_only) return ready(job, which);
    // Everything that can be wrong with the run first: loading takes time.
    if (r.count > 1) return job.refuse(.unsupported_option, "One set of results a run.");
    if (r.ranges.n != 0) return job.refuse(.unsupported_option, "This model takes the whole recording apart.");
    if (r.cast.n != 0 or r.voice.len != 0 or r.voice_file.len != 0) return job.refuse(.unsupported_option, "Taking a recording apart needs no voice.");
    if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to take apart.");
    var file = try engine.Recording.open(job, r.source);
    defer file.close();
    if (file.seconds() > separator.max_seconds) return job.refuse(.input_too_large, std.fmt.comptimePrint("The recording has at most {d} minutes.", .{separator.max_seconds / 60}));
    if (file.seconds() < 0.1) return job.refuse(.input_invalid, "The recording is too short.");
    const from = file.source.rate;
    const n = delivery.raisedLength(file.source.frames, from, rate);
    const alone = file.source.info.channels == 1;
    const memory = System.take(n * 4 * @as(usize, if (alone) 1 else 2)) catch return job.refuse(.out_of_memory, "There is not enough memory for a recording of this length.");
    defer System.give(memory);
    const all = std.mem.bytesAsSlice(f32, memory);
    var both: [2][]const f32 = undefined;
    for (&both, 0..) |*x, ear| x.* = if (ear == 1 and alone) both[0] else delivery.atRate(&Channel{ .file = &file, .which = ear }, file.source.frames, from, rate, all[ear * n ..][0..n]);
    try ready(job, which);

    const parts = maker.former.c.parts;
    var sink: Sink = .{ .job = job, .parts = parts.len, .sound = both, .alone = alone };
    defer for (sink.outputs[0..sink.n]) |*x| x.leave();
    var results: [Sink.max_results]Result = undefined;
    var count: usize = 0;
    for (parts) |part| {
        try sink.outputs[sink.n].begin(job, @tagName(part));
        sink.n += 1;
    }
    // The voice first, as in the enumeration.
    for (std.enums.values(separator.Part)) |part| if (std.mem.indexOfScalar(separator.Part, parts, part)) |place| {
        results[count] = .{ .name = @tagName(part), .part = place };
        count += 1;
    };
    if (parts.len == 1) {
        try sink.outputs[sink.n].begin(job, "rest");
        results[count] = .{ .name = "rest", .part = sink.n };
        sink.n += 1;
        count += 1;
    }
    for (sink.outputs[0..sink.n]) |*x| {
        x.rate = rate;
        x.channels = if (alone) 1 else 2;
    }
    var tell: Tell = .{ .job = job };
    maker.split(both, if (Static.options.overlap orelse false) separator.more_overlap else separator.usual_overlap, .{ .context = &tell, .say = &Tell.say }, .{ .context = &sink, .take = &Sink.take }) catch |err| return sink.failed orelse failed(job, err);
    if (sink.over != 0) try say(.{ .note = .{ .id = r.id, .text = print("{d} samples were louder than a file can hold and were cut to that. A softer recording avoids it.", .{sink.over}) } });
    for (results[0..count], 1..) |*x, item| {
        job.item = @intCast(item);
        const out = &sink.outputs[x.part];
        out.part = x.name;
        try out.end(false);
    }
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
    // (what `drop` gives back only once the model is there)
    errdefer if (!engine.loaded.stems) giveRoom();
    const from = engine.now();
    const id = Static.manifest.models.items[which].id;
    const model: separator.Model = if (std.mem.endsWith(u8, id, "-four")) .four else .voice;
    var bytes: [1][]const u8 = undefined;
    try engine.openFiles(job, try engine.folderOf(job, which), &.{separator.former.Config.of(model).file}, &bytes);
    try say(.{ .loading = .{ .fraction = 0 } });
    maker = .{};
    maker.read(model, bytes[0]) catch |err| return failed(job, err);
    const need = maker.need(&engine.pool, !engine.on_processor) catch |err| return failed(job, err);
    maker.whole = need;
    const room = System.take(maker.needHere()) catch return job.refuse(.out_of_memory, "There is not enough memory for this model.");
    here = room;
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
    maker.begin(&engine.pool, if (engine.on_processor) null else &Static.card, engine.loaded.memory orelse &.{}, room, .{ .context = &tell, .say = &Tell.say }, stop) catch |err| return failed(job, err);
    engine.loaded.stems = true;
    engine.loaded.which = which;
    engine.loaded.load_ms = (engine.now() - from) / std.time.ns_per_ms;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    var text: [64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (engine.on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&text, "{d:.1} GB", .{engine.gigabytes(need)}) catch unreachable },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = id, .load_ms = engine.loaded.load_ms, .facts = facts } });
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

const Tell = struct {
    job: *Job,

    fn say(raw: *anyopaque, loading: bool, done: u64, total: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(loading, done, total) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, loading: bool, done: u64, total: u64) !void {
        if (!loading) return t.job.progress("taking apart", done, total);
        const time = engine.now();
        if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
        t.job.told_ns = time;
        try engine.say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, total))) } });
    }
};
