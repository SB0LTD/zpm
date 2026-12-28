//! Recordings taken apart by sound_engine: the voice and the rest with Kim's
//! Mel-Band RoFormer, or voice, drums, bass and other with Mini-BS-RoFormer.
//!
//! The model's `path` is a folder with MelBandRoformer.ckpt of
//! KimberleyJSN/melbandroformer; a model whose id ends in "-four" has
//! model.safetensors of HiDolen/Mini-BS-RoFormer-18M in it. The results are
//! as long as the recording, at 44.1 kHz, with one channel if it has one.
//! The recording is read and the results are written while it goes on, so
//! its length costs time and room on the disk, and no memory.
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
var change: delivery.Change = undefined;

/// Seconds the network looks at together, as the option "piece" names them.
const pieces = [_]struct { []const u8, usize }{ .{ "4 s", 4 }, .{ "6 s", 6 }, .{ "8 s", 8 }, .{ "12 s", 12 }, .{ "16 s", 16 } };
comptime {
    for (pieces, separator.lengths) |x, y| std.debug.assert(x[1] == y);
}
/// Samples of a piece; null: there is no such length. Without a word 8
/// seconds, with which both networks were taught.
fn pieceOf(name: []const u8) ?usize {
    if (name.len == 0) return separator.whole_piece;
    return for (pieces) |x| {
        if (std.mem.eql(u8, x[0], name)) break x[1] * rate;
    } else null;
}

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
    alone: bool,
    /// Samples louder than a file can hold.
    over: u64 = 0,
    failed: ?anyerror = null,

    const max_results = 5;
    var some: [2 * 8192]f32 = undefined;

    /// The bits come in their order, so each is written behind the last one.
    fn take(raw: *anyopaque, part: usize, _: usize, made: [2][]const f32, heard: [2][]const f32) error{Cancelled}!void {
        const s: *Sink = @ptrCast(@alignCast(raw));
        s.write(&s.outputs[part], made, null) catch |err| return s.stop(err);
        // Whatever is not the voice, so that both together are the recording.
        if (s.n > s.parts) s.write(&s.outputs[s.parts], made, heard) catch |err| return s.stop(err);
    }
    fn stop(s: *Sink, err: anyerror) error{Cancelled} {
        s.failed = err;
        return error.Cancelled;
    }
    /// `made`, or what it leaves of `heard`.
    fn write(s: *Sink, to: *engine.Output, made: [2][]const f32, heard: ?[2][]const f32) !void {
        var done: usize = 0;
        while (done < made[0].len) {
            const n: usize = @min(some.len / 2, made[0].len - done);
            const wide: usize = if (s.alone) 1 else 2;
            for (0..n) |i| {
                var l = made[0][done + i];
                var r = made[1][done + i];
                if (heard) |x| {
                    l = x[0][done + i] - l;
                    r = x[1][done + i] - r;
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
/// The file at the network's rate, read where the separator is at work.
const Reading = struct {
    file: *const engine.Recording,
    alone: bool,

    fn read(raw: *anyopaque, from: usize, out: [2][]f32) void {
        const r: *Reading = @ptrCast(@alignCast(raw));
        change.fill(&Channel{ .file = r.file, .which = 0 }, from, out[0]);
        if (r.alone) @memcpy(out[1], out[0]) else change.fill(&Channel{ .file = r.file, .which = 1 }, from, out[1]);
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
    if (file.seconds() > separator.max_seconds) return job.refuse(.input_too_large, std.fmt.comptimePrint("The recording has at most {d} hours.", .{separator.max_seconds / 3600}));
    if (file.seconds() < 0.1) return job.refuse(.input_invalid, "The recording is too short.");
    const alone = file.source.info.channels == 1;
    try ready(job, which);
    change.init(file.source.rate, rate);
    var reading: Reading = .{ .file = &file, .alone = alone };
    const recording: separator.Recording = .{ .context = &reading, .samples = delivery.raisedLength(file.source.frames, file.source.rate, rate), .read = &Reading.read };

    const parts = maker.former.c.parts;
    var sink: Sink = .{ .job = job, .parts = parts.len, .alone = alone };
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
    maker.split(recording, if (Static.options.overlap orelse false) separator.more_overlap else separator.usual_overlap, .{ .context = &tell, .say = &Tell.say }, .{ .context = &sink, .take = &Sink.take }) catch |err| return sink.failed orelse failed(job, err);
    if (sink.over != 0) try say(.{ .note = .{ .id = r.id, .text = print("{d} samples were louder than a file can hold and were cut to that. A softer recording avoids it.", .{sink.over}) } });
    for (results[0..count], 1..) |*x, item| {
        job.item = @intCast(item);
        const out = &sink.outputs[x.part];
        out.part = x.name;
        try out.end(false);
    }
}

/// Loads the model, if it is not there or was loaded for shorter pieces.
fn ready(job: *Job, which: usize) !void {
    const piece = pieceOf(Static.options.piece) orelse return job.refuse(.unsupported_option, "The model has no pieces of this length.");
    const stop: @FieldType(gen.device.Device, "stop") = .{ .context = job, .requested = &Job.stop };
    if (engine.loaded.which == which and maker.fit(piece)) {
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
    maker.piece = piece;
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
    var text: [2][64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (engine.on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&text[0], "{d:.1} GB", .{engine.gigabytes(need)}) catch unreachable },
        .{ .name = "Pieces of at most", .value = std.fmt.bufPrint(&text[1], "{d} s", .{piece / rate}) catch unreachable },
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
