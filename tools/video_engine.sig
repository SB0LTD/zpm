//! Clips from words and a first picture on an NVIDIA card, as a child
//! process: the protocol of src/core/media_protocol.sig on standard input and
//! output, logs on standard error.
//!
//!   video_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]
//!
//! What it offers stands in its manifest, "video_engine.media.json" beside
//! the program. The `path` of a model is a folder with the files of Wan 2.2
//! TI2V 5B: transformer.gguf, text_encoder.gguf, spiece.model,
//! vae.safetensors and vae.json (the latter's config.json). A model whose id
//! ends in "-fast" also needs fast.safetensors, the LoRA of FastWan, which
//! makes a few steps enough. A path that is not absolute is below --models.
//!
//! The source of a run is a first picture, or a folder of pictures as this
//! engine makes them: then the clip goes on from the last five in it, or
//! redoes what follows its first five.
//!
//! A model with "vace" in its id is Wan 2.1 VACE: transformer.gguf,
//! vae.safetensors and vae.json in a folder of its own; the text encoder and
//! its pieces may lie there, too, or in the folder "wan2.2-ti2v-5b" beside
//! it, as both models read text with the same one. It makes clips with what
//! is on up to three pictures (`references`), or, as workflow "transform",
//! gives a film another look: the source is a folder of pictures, 000001.png
//! and on, and `fps` says how fast they follow each other.
//!
//! "t2v" in an id is Wan 2.1 without that: words alone.
//!
//! A model with "universe" in its id is UniVerse-1, which makes the sound
//! along with the clip, from a first picture. In its folder are vae.safetensors
//! and vae.json of Wan 2.1, listener.safetensors, coder.safetensors and
//! voice.safetensors, and transformer.gguf. This one is made here: if it is
//! missing, original.safetensors, the makers' own file of 28 GB, is made small
//! once, which takes some minutes and 7 GB of the disk.
//!
//! The file of the clip model may also be a .safetensors file of 16 or 32 bits
//! a weight, with Wan's own names or those of diffusers.
//!
//! The result is a folder with a PNG file for each picture, and clip.mp4 with
//! all of them; with sound there is audio.wav, too, and the film has it.
//!
//! --card takes another card than the first, counted from 0.
//!
//! --processor works without a card: for tests with small models, and for
//! those who have hours for a clip.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const process = @import("sig_process");
const media = @import("media_protocol");
const stdio = @import("engine_stdio");
const picture = @import("picture");
const png = @import("png_encode");
const bicubic = @import("resize_bicubic");
const video = @import("video_gen");
const wav = @import("wav");
const Pool = @import("task_pool").Pool;

const gen = video.gen;
const System = gen.System;
const limits = video.pipeline;

var host: stdio.Host = undefined;
var io: std.Io = undefined;
var pool: Pool = .{};
var on_processor = false;
var card_number: u8 = 0;

fn now() u64 {
    return host.nowNs();
}

// ── Lines in and out ────────────────────────────────────────────────────────

var input: [2 * media.max_line]u8 = undefined;
var input_len: usize = 0;
/// A line longer than the protocol allows is being passed over.
var skipping = false;
var input_ended = false;
var words: [2 * media.max_line]u8 = undefined;
var line_out: [64 << 10]u8 = undefined;

fn say(e: media.Event) !void {
    try host.write(try media.writeEvent(&line_out, e));
}
fn fail(id: ?u64, code: media.Code, message: []const u8) !void {
    try say(.{ .@"error" = .{ .id = id, .code = @tagName(code), .message = message } });
}
/// The first whole line there is, moved to `out`. Null: none now.
fn nextLine(out: *[media.max_line]u8, wait: bool) !?[]const u8 {
    while (true) {
        if (std.mem.indexOfScalar(u8, input[0..input_len], '\n')) |end| {
            const good = !skipping and end <= out.len;
            if (good) @memcpy(out[0..end], input[0..end]);
            std.mem.copyForwards(u8, input[0 .. input_len - end - 1], input[end + 1 .. input_len]);
            input_len -= end + 1;
            skipping = false;
            if (good) return std.mem.trim(u8, out[0..end], " \r");
            std.debug.print("video_engine: a line longer than 1 MiB was passed over\n", .{});
            continue;
        }
        if (input_len > out.len) {
            skipping = true;
            input_len = 0;
        }
        if (input_ended) return null;
        const n = if (wait) try host.waitRead(input[input_len..]) else (try host.tryRead(input[input_len..])) orelse return null;
        if (n == 0) input_ended = true;
        input_len += n;
    }
}

/// The run under way. The model asks it, on the main thread and between
/// its layers, whether to stop.
const Job = struct {
    run: *const media.Run,
    cancelled: bool = false,
    /// `quit` came: nothing more is answered.
    leaving: bool = false,
    broken: bool = false,
    told_ns: u64 = 0,

    fn stop(raw: ?*anyopaque) bool {
        const job: *Job = @ptrCast(@alignCast(raw.?));
        job.listen() catch {
            job.broken = true;
        };
        return job.cancelled or job.leaving or job.broken;
    }
    fn listen(job: *Job) !void {
        const S = struct {
            var line: [media.max_line]u8 = undefined;
            var run: media.Run = undefined;
        };
        while (try nextLine(&S.line, false)) |line| {
            if (line.len == 0) continue;
            var room: media.Room = .{ .buf = words[media.max_line..] };
            switch (media.readRequest(line, &S.run, &room) catch continue) {
                .cancel => |id| if (id == job.run.id) {
                    job.cancelled = true;
                },
                .quit => job.leaving = true,
                .run => try fail(S.run.id, .internal, "Another run is not finished."),
            }
        }
    }
    /// At most ten times a second, and at the end.
    fn progress(job: *Job, phase: []const u8, done: u64, total: u64, item: u32) !void {
        const t = now();
        if (done != total and job.told_ns != 0 and t - job.told_ns < 100 * std.time.ns_per_ms) return;
        job.told_ns = t;
        try say(.{ .progress = .{ .id = job.run.id, .phase = phase, .done = done, .total = total, .item = item } });
    }
    fn refuse(job: *const Job, code: media.Code, message: []const u8) anyerror {
        fail(job.run.id, code, message) catch |err| return err;
        return error.Told;
    }
};

// ── The model ───────────────────────────────────────────────────────────────

const Map = std.Io.File.MemoryMap;

/// The files of the model that may be other ones: names in its folder, or
/// whole paths.
const Names = struct {
    text: Text = .{},
    transformer: Text = .{},
    vae: Text = .{},

    const Text = struct {
        buf: [1024]u8 = undefined,
        len: usize = 0,

        fn get(t: *const Text) []const u8 {
            return t.buf[0..t.len];
        }
    };
    /// "" and `usual` alike mean the file that comes with the model.
    fn set(t: *Text, job: *const Job, name: []const u8, usual: []const u8) !void {
        const x = std.mem.trim(u8, if (name.len == 0) usual else name, " \t\"");
        if (x.len == 0 or x.len > t.buf.len) return job.refuse(.unsupported_option, "The name of one of the model's files is too long or empty.");
        @memcpy(t.buf[0..x.len], x);
        t.len = x.len;
    }
    fn of(job: *const Job, o: *const Options) !Names {
        var n: Names = .{};
        try set(&n.text, job, o.encoder_file, "text_encoder.gguf");
        try set(&n.transformer, job, o.transformer_file, "transformer.gguf");
        try set(&n.vae, job, o.vae_file, "vae.safetensors");
        return n;
    }
    fn sum(n: *const Names) u64 {
        var h: std.hash.Wyhash = .init(9);
        inline for (.{ &n.text, &n.transformer, &n.vae }) |t| {
            h.update(t.get());
            h.update(";");
        }
        return h.final();
    }
};

/// Where the text encoder is that the models share.
const text_folder = "wan2.2-ti2v-5b";

/// What a model of the manifest is, by its id.
const Sort = enum {
    fast,
    full,
    /// VACE.
    guided,
    /// Wan 2.1 from words alone.
    older,
    /// UniVerse-1.
    heard,

    fn of(id: []const u8) Sort {
        if (std.mem.indexOf(u8, id, "universe") != null) return .heard;
        if (std.mem.indexOf(u8, id, "t2v") != null) return .older;
        if (std.mem.indexOf(u8, id, "vace") != null) return .guided;
        return if (std.mem.endsWith(u8, id, "-fast")) .fast else .full;
    }
    /// Both sides of a clip are multiples of this.
    fn grid(s: Sort) u32 {
        return if (s.first()) 16 else 32;
    }
    fn pixels(s: Sort) u32 {
        return if (s.first()) 832 * 480 else limits.max_pixels;
    }
    /// Made from Wan 2.1: its text encoder may lie with Wan 2.2.
    fn first(s: Sort) bool {
        return s == .guided or s == .older or s == .heard;
    }
};

const Loaded = struct {
    /// Position in the manifest.
    which: ?usize = null,
    how: limits.Keep = .all,
    beyond: bool = false,
    /// Of the files' names; see `Names`.
    files: u64 = 0,
    load_ms: u64 = 0,
    names: Names = .{},
    loras: [limits.max_loras]Map = undefined,
    lora_count: usize = 0,
    lora_memory: ?[]align(4096) u8 = null,
    /// What the run asked for when they were opened.
    lora_text: [4096]u8 = undefined,
    lora_len: usize = 0,
    lora_names: [limits.max_loras]Names.Text = undefined,
    maps: [9]Map = undefined,
    map_count: usize = 0,
    /// For the sound of a clip.
    hearing: ?[]align(4096) u8 = null,
    memory: ?[]align(4096) u8 = null,
    card: bool = false,
    line: bool = false,

    fn map(self: *Loaded, folder: []const u8, name: []const u8) ![]const u8 {
        var full: [4200]u8 = undefined;
        const path = if (std.fs.path.isAbsolute(name)) name else try std.fmt.bufPrint(&full, "{s}" ++ sep ++ "{s}", .{ folder, name });
        self.maps[self.map_count] = gen.mapFile(io, path) catch |err| {
            std.debug.print("video_engine: {s}: {t}\n", .{ path, err });
            return if (err == error.FileNotFound) error.Missing else error.Unreadable;
        };
        self.map_count += 1;
        return self.maps[self.map_count - 1].memory;
    }
    /// The same for a file that may also lie beside the model.
    fn mapShared(self: *Loaded, folder: []const u8, name: []const u8) ![]const u8 {
        return self.map(folder, name) catch |err| {
            if (err != error.Missing or std.fs.path.isAbsolute(name)) return err;
            var room: [4200]u8 = undefined;
            return self.map(try std.fmt.bufPrint(&room, "{s}" ++ sep ++ ".." ++ sep ++ "{s}", .{ folder, text_folder }), name);
        };
    }
    fn drop(self: *Loaded) void {
        self.which = null;
        if (self.line) Static.line.close();
        self.line = false;
        if (self.card) Static.card.close();
        self.card = false;
        if (self.memory) |m| System.give(m);
        self.memory = null;
        if (self.hearing) |m| System.give(m);
        self.hearing = null;
        for (self.maps[0..self.map_count]) |*m| m.destroy(io);
        self.map_count = 0;
        self.freeLoras();
    }
    /// The model no longer uses them.
    fn freeLoras(self: *Loaded) void {
        for (self.loras[0..self.lora_count]) |*m| m.destroy(io);
        self.lora_count = 0;
        self.lora_len = 0;
        if (self.lora_memory) |m| System.give(m);
        self.lora_memory = null;
    }
};

const Static = struct {
    var argv: [32768]u8 = undefined;
    var models: [2048]u8 = undefined;
    var manifest_path: [2048]u8 = undefined;
    var manifest: media.Manifest = undefined;
    var manifest_words: [64 << 10]u8 = undefined;
    var path: [4096]u8 = undefined;
    var card: gen.device.Card = undefined;
    var line: limits.Pipeline = undefined;
    var source: [limits.max_given * limits.max_pixels * 3]f32 = undefined;
    var options: Options = undefined;
    var option_words: [8192]u8 = undefined;
    var lora_words: [16 << 10]u8 = undefined;
    /// Settings beside LoRA files.
    var beside: [256 << 10]u8 = undefined;
    var rgb: [limits.max_pixels * 3]u8 = undefined;
    var rgba: [limits.max_pixels * 4]u8 = undefined;
    var file: [png.maxSize(limits.max_pixels / limits.min_side, limits.min_side) + limits.max_side * 8]u8 = undefined;
    var message: [400]u8 = undefined;
    // For clips with sound.
    var converter: video.convert.Converter = .{};
    var heard: [32 * video.sound.frame_samples]f32 = undefined;
    var samples: [6 * video.movie.Movie.sound_rate]i16 = undefined;
    var sound_file: [wav.fileSize(samples.len)]u8 = undefined;
};
var models_folder: []const u8 = "";
var loaded: Loaded = .{};

fn gigabytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1 << 30);
}

fn trouble() void {
    var words_: [1400]u8 = undefined;
    std.debug.print("video_engine: {s}\n", .{Static.card.trouble(&words_)});
}

/// How the model is to be loaded.
const Load = struct {
    how: limits.Keep,
    names: Names,
    beyond: bool,

    fn of(job: *const Job) !Load {
        const o = &Static.options;
        return .{
            .how = choice(keeps, o.memory) orelse return job.refuse(.unsupported_option, "This model does not know this use of memory."),
            .names = try .of(job, o),
            .beyond = o.anyway,
        };
    }
};

/// Also tells what went wrong.
fn ready(job: *Job, which: usize, load: *const Load) !void {
    const how = load.how;
    const sum = load.names.sum();
    if (loaded.which == which and loaded.how == how and loaded.beyond == load.beyond and loaded.files == sum) return;
    loaded.drop();
    errdefer loaded.drop();
    const from = now();
    const m = &Static.manifest.models.items[which];
    try say(.{ .loading = .{ .fraction = 0 } });
    const folder = if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else std.fmt.bufPrint(&Static.path, "{s}" ++ sep ++ "{s}", .{ models_folder, m.path }) catch return job.refuse(.internal, "The folder's name is too long.");
    var files: limits.Files = undefined;
    files.few = null;
    files.listener = null;
    files.coder = null;
    files.voice = null;
    files.hearing = &.{};
    files.beyond = load.beyond;
    const sort: Sort = .of(m.id);
    loaded.names = load.names;
    if (sort == .heard) try makeSmall(job, folder);
    inline for (.{ "transformer", "text", "pieces", "vae", "config", "few" }, .{ "transformer.gguf", "text_encoder.gguf", "spiece.model", "vae.safetensors", "vae.json", "fast.safetensors" }) |field, name| {
        if (comptime std.mem.eql(u8, field, "few")) {
            if (sort != .fast) break;
        }
        const own = if (@hasField(Names, field)) @field(loaded.names, field).get() else name;
        const shared = comptime std.mem.eql(u8, field, "text") or std.mem.eql(u8, field, "pieces");
        @field(files, field) = (if (shared and sort.first()) loaded.mapShared(folder, own) else loaded.map(folder, own)) catch |err| return job.refuse(if (err == error.Missing) .model_missing else .model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} {s}.", .{ tail(own), if (err == error.Missing) "is missing" else "can not be read" }) catch unreachable);
    }
    if (sort == .heard) {
        inline for (.{ "listener", "coder", "voice" }) |field| {
            const name = field ++ ".safetensors";
            @field(files, field) = loaded.map(folder, name) catch |err| return job.refuse(if (err == error.Missing) .model_missing else .model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} {s}.", .{ name, if (err == error.Missing) "is missing" else "can not be read" }) catch unreachable);
        }
        loaded.hearing = System.take(limits.hearing_bytes) catch return job.refuse(.out_of_memory, "There is not enough memory for the sound of the clip.");
        files.hearing = loaded.hearing.?;
    }
    if (on_processor) {
        loaded.memory = System.take(3 << 30) catch return job.refuse(.out_of_memory, "There is not enough memory.");
    } else {
        Static.card.openOne(card_number) catch |err| {
            if (err == error.Card or err == error.OutOfMemory) trouble();
            return switch (err) {
                error.NoCard => if (card_number != 0) job.refuse(.device_unavailable, "This computer has not so many NVIDIA graphics cards as the chosen number says.") else job.refuse(.device_unavailable, "This model needs an NVIDIA graphics card, and none with a working driver was found."),
                error.NoDriver => job.refuse(.device_unavailable, "This model needs an NVIDIA graphics card, and none with a working driver was found."),
                error.TooOld => job.refuse(.device_unavailable, "This graphics card is too old for the model: it needs a GeForce RTX 30 or later."),
                error.OutOfMemory => job.refuse(.out_of_memory, "There is not enough free memory on the graphics card."),
                error.Card => job.refuse(.device_unavailable, "The graphics card can not be used right now."),
            };
        };
        loaded.card = true;
        std.debug.print("video_engine: {s}\n", .{Static.card.name});
    }
    const line = &Static.line;
    line.open(files, &pool, if (on_processor) null else &Static.card, loaded.memory orelse &.{}, how) catch |err| switch (err) {
        error.OutOfMemory => return tooLittle(job),
        error.Card => {
            trouble();
            return job.refuse(.device_unavailable, "The graphics card can not be used right now.");
        },
        else => return broken(job),
    };
    loaded.line = true;
    const kind: enum { newer, older, guided, heard } = if (line.model.hears) .heard else if (line.model.guides != 0) .guided else if (line.model.deep == 16) .older else .newer;
    if (kind != @as(@TypeOf(kind), switch (sort) {
        .fast, .full => .newer,
        .older => .older,
        .guided => .guided,
        .heard => .heard,
    })) return job.refuse(.model_invalid, "The file of the clip model is one of another kind of Wan.");
    line.d.stop = .{ .context = job, .requested = &Job.stop };
    for (0..limits.Pipeline.check_parts) |i| {
        line.check(i) catch |err| return if (err == error.WrongModel) broken(job) else err;
        try say(.{ .loading = .{ .fraction = @as(f32, @floatFromInt(i + 1)) / limits.Pipeline.check_parts } });
    }
    loaded.which = which;
    loaded.how = how;
    loaded.beyond = load.beyond;
    loaded.files = sum;
    loaded.load_ms = (now() - from) / std.time.ns_per_ms;
    // Those of the run are told once they are in.
    if (Static.options.loras.len == 0) try sayReady();
}

/// The makers' file of the clip model with sound becomes one of a quarter of
/// its size, once. Its place in the names is taken by the new file.
fn makeSmall(job: *Job, folder: []const u8) !void {
    const own = loaded.names.transformer.get();
    const theirs = "original.safetensors";
    var room: [2][4200]u8 = undefined;
    const to = (if (std.fs.path.isAbsolute(own)) std.fmt.bufPrint(&room[0], "{s}", .{own}) else std.fmt.bufPrint(&room[0], "{s}" ++ sep ++ "{s}", .{ folder, own })) catch return job.refuse(.internal, "The folder's name is too long.");
    if (std.Io.Dir.cwd().access(io, to, .{})) |_| return else |_| {}
    const from = std.fmt.bufPrint(&room[1], "{s}" ++ sep ++ "{s}", .{ folder, theirs }) catch return job.refuse(.internal, "The folder's name is too long.");
    var map = gen.mapFile(io, from) catch return; // `ready` says which file is missing
    defer map.destroy(io);
    const start = now();
    try say(.{ .note = .{ .id = job.run.id, .text = "The model's file of 28 GB is made small first, only this once: that takes some minutes and 7 GB of the disk. The large one is not needed after that." } });
    const Making = struct {
        job: *Job,
        failed: ?anyerror = null,
        fn done(raw: ?*anyopaque, bytes: u64, all: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.job.progress("preparing", bytes >> 20, all >> 20, 1) catch |err| {
                self.failed = err;
            };
            return self.failed == null and !Job.stop(self.job);
        }
    };
    var making: Making = .{ .job = job };
    const memory = System.take(video.convert.work_bytes) catch return job.refuse(.out_of_memory, "There is not enough memory.");
    defer System.give(memory);
    gen.weights.file_name = theirs;
    const c = &Static.converter;
    c.open(map.memory) catch return broken(job);
    c.run(to, &pool, memory, .{ .context = &making, .done = &Making.done }) catch |err| switch (err) {
        error.Cancelled => return making.failed orelse error.Cancelled,
        error.WrongModel => return broken(job),
        else => {
            std.debug.print("video_engine: {s}: {t}\n", .{ to, err });
            return job.refuse(.no_space, "The small file of the model can not be written: it needs 7 GB of free space on the disk.");
        },
    };
    std.debug.print("video_engine: made {s} in {d} ms, {d} MB\n", .{ to, (now() - start) / std.time.ns_per_ms, c.length() >> 20 });
}

/// At most 60 letters of a file's name, from its end.
fn tail(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    var from = name.len -| 60;
    // Not from the middle of a letter.
    while (from < name.len and name[from] & 0xc0 == 0x80) from += 1;
    return name[from..];
}
fn tooLittle(job: *Job) anyerror {
    if (on_processor) return job.refuse(.out_of_memory, "There is not enough memory for this size and length on the processor. Make the clip smaller or shorter.");
    const have = if (loaded.which == null) (Static.card.memory() catch return job.refuse(.out_of_memory, "There is not enough free memory on the graphics card.")).free else Static.line.d.size + limits.spare;
    return job.refuse(.out_of_memory, std.fmt.bufPrint(&Static.message, "This needs {d:.1} GB of the graphics card's memory, and {d:.1} GB can be had. Close what else uses it, make the clip smaller or shorter, or let it go on anyway.", .{ gigabytes(Static.line.needed), gigabytes(have) }) catch unreachable);
}

/// The build in use, for the app to show.
fn sayReady() !void {
    const line = &Static.line;
    const Facts = @FieldType(media.Event.Ready, "facts");
    var facts: Facts = .{};
    var room: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&room);
    const add = struct {
        fn one(to: *Facts, out: *std.Io.Writer, name: []const u8, comptime form: []const u8, x: anytype) void {
            const start = out.end;
            out.print(form, x) catch {
                out.end = start;
                return;
            };
            to.add(.{ .name = name, .value = out.buffered()[start..] }) catch return;
        }
    }.one;
    const names = &loaded.names;
    add(&facts, &w, "Clip model", "{s}, {s}{s}", .{ tail(names.transformer.get()), bits(line.model.blocks[line.model.layers - 1].own.q.matrix.from.kind), if (line.few) ", changed for few steps" else "" });
    add(&facts, &w, "Text encoder", "{s}", .{tail(names.text.get())});
    add(&facts, &w, "Picture coder", "{s}", .{tail(names.vae.get())});
    if (line.model.hears) add(&facts, &w, "Sound", "made along with the clip, on the processor", .{});
    if (on_processor) add(&facts, &w, "Runs on", "the processor: a clip can take hours", .{}) else {
        add(&facts, &w, "Runs on", "{s}", .{Static.card.name});
        add(&facts, &w, "Layers on the card", "{s}", .{if (loaded.how == .none) "none, as chosen: they are sent for each step" else "as many as the size of the clip leaves room for"});
        add(&facts, &w, "Memory set aside", "{d:.1} GB{s}", .{ gigabytes(line.d.size), if (loaded.beyond) ", more than is free if need be" else "" });
        add(&facts, &w, "Attention", "our own kernels, 16-bit numbers", .{});
    }
    if (loaded.lora_count == 0) add(&facts, &w, "LoRA", "none", .{}) else for (line.changed.strengths[0..loaded.lora_count], 0..) |x, i| {
        if (facts.n == facts.items.len) break;
        add(&facts, &w, "LoRA", "{s} at {d}, added when a layer is used", .{ loaded.lora_names[i].get(), x });
    }
    try say(.{ .ready = .{ .model = Static.manifest.models.items[loaded.which.?].id, .load_ms = loaded.load_ms, .facts = facts } });
}
fn bits(kind: gen.device.Type) []const u8 {
    return switch (kind) {
        .q6_k => "6 bits a weight (Q6_K)",
        .q8_0 => "8 bits a weight (Q8_0)",
        .f32 => "32 bits a weight",
        .f16, .bf16 => "16 bits a weight",
        .i8 => "8 bits a weight (INT8 with a scale for each row)",
        .f8 => "8 bits a weight (FP8, E4M3)",
        .f8_wide => "8 bits a weight (FP8, E5M2)",
        .f4 => "4 bits a weight (NVFP4)",
        .nf4 => "4 bits a weight (NF4)",
        .u4_halves => "4 bits a weight (INT4)",
    };
}

fn broken(job: *Job) anyerror {
    std.debug.print("video_engine: {s}: {s}\n", .{ gen.weights.file_name, gen.weights.misfit });
    const own = gen.weights.file_name;
    const names = &loaded.names;
    const name = if (std.mem.eql(u8, own, "text_encoder.gguf")) names.text.get() else if (std.mem.eql(u8, own, "transformer.gguf")) names.transformer.get() else if (std.mem.eql(u8, own, "vae.safetensors")) names.vae.get() else own;
    return job.refuse(.model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} is damaged or of another kind. Download it again.", .{tail(name)}) catch unreachable);
}

const Lora = struct { path: []const u8, strength: f32 };

/// "file.safetensors 0.8; other 1": files with or without a folder, each with
/// a strength, 1 if none is said.
fn readLoras(job: *Job, all: []const u8, folder: []const u8, out: *[limits.max_loras]Lora, room: []u8) ![]const Lora {
    var count: usize = 0;
    var used: usize = 0;
    var each = std.mem.tokenizeAny(u8, all, ";\r\n");
    while (each.next()) |raw| {
        var name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) continue;
        var strength: f32 = 1;
        if (std.mem.lastIndexOfAny(u8, name, " \t|")) |cut| if (std.fmt.parseFloat(f32, name[cut + 1 ..])) |x| {
            strength = x;
            name = std.mem.trimEnd(u8, name[0..cut], " \t|");
        } else |_| {};
        name = std.mem.trim(u8, name, "\"");
        if (!(strength >= -2 and strength <= 2)) return job.refuse(.unsupported_option, "The strength of a LoRA lies between -2 and 2.");
        if (strength == 0) continue;
        if (count == out.len) return job.refuse(.unsupported_option, std.fmt.comptimePrint("At most {d} LoRA files can be used together.", .{limits.max_loras}));
        const end = if (std.ascii.endsWithIgnoreCase(name, ".safetensors")) "" else ".safetensors";
        const path = (if (std.fs.path.isAbsolute(name))
            std.fmt.bufPrint(room[used..], "{s}{s}", .{ name, end })
        else
            std.fmt.bufPrint(room[used..], "{s}" ++ sep ++ "loras" ++ sep ++ "{s}{s}", .{ folder, name, end })) catch return job.refuse(.unsupported_option, "The names of the LoRA files are too long.");
        used += path.len;
        out[count] = .{ .path = path, .strength = strength };
        count += 1;
    }
    return out[0..count];
}

fn folderOf(job: *const Job, m: *const media.Model, room: []u8) ![]const u8 {
    return if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else std.fmt.bufPrint(room, "{s}" ++ sep ++ "{s}", .{ models_folder, m.path }) catch return job.refuse(.internal, "The folder's name is too long.");
}

/// The LoRA files the run asks for, unless they are in use already.
fn changed(job: *Job, m: *const media.Model) !void {
    const all = Static.options.loras;
    if (std.mem.eql(u8, all, loaded.lora_text[0..loaded.lora_len])) return;
    if (all.len > loaded.lora_text.len) return job.refuse(.unsupported_option, "The names of the LoRA files are too long.");
    var folder_buf: [4200]u8 = undefined;
    const folder = try folderOf(job, m, &folder_buf);
    var list: [limits.max_loras]Lora = undefined;
    const loras = try readLoras(job, all, folder, &list, &Static.lora_words);
    const from = now();
    const line = &Static.line;
    var bad: usize = 0;
    try dropLoras();
    // Without them, whatever happens now.
    errdefer dropLoras() catch loaded.drop();
    var bytes: [limits.max_loras][]const u8 = undefined;
    var beside: [limits.max_loras][]const u8 = undefined;
    var beside_room: []u8 = &Static.beside;
    var strengths: [limits.max_loras]f32 = undefined;
    for (loras, 0..) |l, i| {
        var room: [4400]u8 = undefined;
        var path = l.path;
        loaded.loras[i] = openLora(&path, &room) catch |err| {
            std.debug.print("video_engine: {s}: {t}\n", .{ l.path, err });
            return about(job, .input_invalid, l.path, "can not be opened");
        };
        loaded.lora_count += 1;
        beside[i] = settingsOf(path, beside_room);
        beside_room = beside_room[beside[i].len..];
        bytes[i] = loaded.loras[i].memory;
        strengths[i] = l.strength;
    }
    const n = loras.len;
    const need = line.opened(bytes[0..n], beside[0..n], strengths[0..n], &bad) catch |err| return loraFailed(job, err, loras[bad].path);
    if (need != 0) loaded.lora_memory = System.take(@intCast(need)) catch return job.refuse(.out_of_memory, "There is not enough main memory for these LoRA files.");
    line.change(loaded.lora_memory orelse &.{}, &bad) catch |err| return loraFailed(job, err, if (n == 0) "" else loras[bad].path);
    if (n != 0) std.debug.print("video_engine: {d} LoRA files in {d} ms, {d} MB\n", .{ n, (now() - from) / std.time.ns_per_ms, need >> 20 });
    for (loras, line.changed.files[0..n]) |l, *f| if (f.others != 0) {
        try say(.{ .note = .{ .id = job.run.id, .text = try std.fmt.bufPrint(&Static.message, "The LoRA {s} also changes parts this engine leaves as they are ({d} of {d} tensors).", .{ short(l.path), f.others, f.all }) } });
    };
    for (loras, loaded.lora_names[0..n]) |l, *x| {
        const name = short(l.path);
        @memcpy(x.buf[0..name.len], name);
        x.len = name.len;
    }
    @memcpy(loaded.lora_text[0..all.len], all);
    loaded.lora_len = all.len;
    try sayReady();
}
/// The model as it is.
fn dropLoras() !void {
    if (loaded.lora_count == 0) return;
    // (nothing of them is read here)
    const back = Static.line.plain();
    loaded.freeLoras();
    return back;
}
fn loraFailed(job: *Job, err: anyerror, path: []const u8) anyerror {
    return switch (err) {
        error.OutOfMemory => job.refuse(.out_of_memory, "There is not enough free memory on the graphics card for these LoRA files."),
        error.Damaged => about(job, .input_invalid, path, "is damaged"),
        error.NotForThis => if (Sort.of(job.run.model) == .older) about(job, .input_invalid, path, "holds nothing for this model: it is no LoRA, or one for another model") else about(job, .input_invalid, path, "holds nothing for this model: it is no LoRA, or one for another model. This one is Wan 2.2 5B, and most LoRAs for Wan are for its 14B models"),
        error.OtherKind => about(job, .input_invalid, path, "is of a kind this engine can not use (one with a core for convolutions, turned matrices or plain differences, or a very large one)"),
        else => err,
    };
}
/// The file, or the one in a folder of that name. `path` becomes its own.
fn openLora(path: *[]const u8, room: []u8) !Map {
    return gen.mapFile(io, path.*) catch |err| {
        const end = ".safetensors";
        const folder = path.*[0 .. path.len - end.len];
        for (whole_names) |name| {
            const other = std.fmt.bufPrint(room, "{s}" ++ sep ++ "{s}", .{ folder, name }) catch return err;
            const map = gen.mapFile(io, other) catch continue;
            path.* = other;
            return map;
        }
        return err;
    };
}
/// As diffusers, our own trainer and PEFT call it: the folder has the name.
const whole_names = [_][]const u8{ "pytorch_lora_weights.safetensors", "adapter_model.safetensors" };

/// The settings in the same folder, for a file that has them there; "": none.
fn settingsOf(path: []const u8, out: []u8) []const u8 {
    const name = std.fs.path.basename(path);
    const file = if (std.ascii.eqlIgnoreCase(name, whole_names[0])) "about.json" else if (std.ascii.eqlIgnoreCase(name, whole_names[1])) "adapter_config.json" else return "";
    var room: [4400]u8 = undefined;
    const full = std.fmt.bufPrint(&room, "{s}{s}", .{ path[0 .. path.len - name.len], file }) catch return "";
    const got = std.Io.Dir.cwd().readFile(io, full, out) catch return "";
    // Cut off: not all of it was read.
    return if (got.len == out.len) "" else got;
}

/// The words the files in use were taught with, unless the prompt has them.
fn tellWords(job: *const Job) !void {
    for (Static.line.changed.files[0..loaded.lora_count]) |*f| {
        const words_ = f.facts.trigger();
        if (words_.len == 0 or std.ascii.findIgnoreCase(job.run.prompt, words_) != null) continue;
        try say(.{ .note = .{ .id = job.run.id, .text = try std.fmt.bufPrint(&Static.message, "A LoRA in use was taught with \"{s}\". Words that are not in the text can not call it.", .{words_}) } });
    }
}

/// The name to tell: of the file, or of its folder where all files are called
/// the same. A run of our own trainer has its result one deeper.
fn short(path: []const u8) []const u8 {
    var name = std.fs.path.basename(path);
    for (whole_names) |same| if (std.ascii.eqlIgnoreCase(name, same)) {
        var folder = std.fs.path.dirname(path) orelse break;
        if (std.ascii.eqlIgnoreCase(std.fs.path.basename(folder), "result")) folder = std.fs.path.dirname(folder) orelse folder;
        name = std.fs.path.basename(folder);
        break;
    };
    return name[0..@min(name.len, 120)];
}
fn about(job: *Job, code: media.Code, path: []const u8, comptime what: []const u8) anyerror {
    return job.refuse(code, std.fmt.bufPrint(&Static.message, "The LoRA {s} " ++ what ++ ".", .{short(path)}) catch unreachable);
}

// ── Pictures in ─────────────────────────────────────────────────────────────

const Size = struct { wide: u32, high: u32 };
/// Another shape than wanted: only the middle is used, or all of it with
/// white beside it.
const Fit = enum { middle, all };

/// The picture in `path` as RGB of the wanted size. True: something of it was
/// left out.
fn open(job: *const Job, path: []const u8, comptime what: []const u8, to: Size, fit: Fit, out: []u8) !bool {
    var map = gen.mapFile(io, path) catch return job.refuse(.input_invalid, what ++ " can not be opened.");
    defer map.destroy(io);
    const p = picture.examine(map.memory) catch |err| return switch (err) {
        error.TooLarge => job.refuse(.input_too_large, what ++ " is too large."),
        error.UnsupportedKind => job.refuse(.input_invalid, what ++ " is a PNG or JPEG of a kind this engine can not read."),
        error.UnknownFormat => job.refuse(.input_invalid, what ++ " is not a PNG or JPEG file."),
        else => job.refuse(.input_invalid, what ++ " is damaged."),
    };
    const size: Size = .{ .wide = @intCast(p.width()), .high = @intCast(p.height()) };
    // The largest part from the middle with the wanted shape.
    var wide: usize = size.wide;
    var high: usize = size.high;
    var small: Size = to;
    if (fit == .all) {
        if (@as(u64, wide) * to.high > @as(u64, high) * to.wide) {
            small.high = @intCast(@max(1, @as(u64, high) * to.wide / wide));
        } else small.wide = @intCast(@max(1, @as(u64, wide) * to.high / high));
    } else if (@as(u64, wide) * to.high > @as(u64, high) * to.wide) {
        wide = @max(1, @as(u64, high) * to.wide / to.high);
    } else high = @max(1, @as(u64, wide) * to.high / to.wide);
    // A pixel or two are not worth a word.
    const cropped = size.wide - wide > size.wide / 50 or size.high - high > size.high / 50;
    const need = std.mem.alignForward(usize, p.work_bytes, 64);
    const memory = System.take(need + bicubic.workBytes(wide, high, small.wide, small.high)) catch return job.refuse(.out_of_memory, "There is not enough memory to open the picture.");
    defer System.give(memory);
    const rgb = picture.decode(map.memory, &p, memory[0..need]) catch |err| return switch (err) {
        error.UnsupportedKind => job.refuse(.input_invalid, what ++ " is a PNG or JPEG of a kind this engine can not read."),
        else => job.refuse(.input_invalid, what ++ " is damaged."),
    };
    const left = (size.wide - wide) / 2;
    const top = (size.high - high) / 2;
    for (0..high) |y| std.mem.copyForwards(u8, rgb[y * wide * 3 ..][0 .. wide * 3], rgb[((top + y) * size.wide + left) * 3 ..][0 .. wide * 3]);
    const got = @as(usize, small.wide) * small.high * 3;
    try bicubic.resize(rgb[0 .. wide * high * 3], wide, high, out[0..got], small.wide, small.high, @alignCast(memory[need..]));
    if (got != out.len) {
        // Moved to its place from the end on: the lines only get longer.
        const line = @as(usize, small.wide) * 3;
        const whole = @as(usize, to.wide) * 3;
        const above = (to.high - small.high) / 2;
        const beside = (to.wide - small.wide) / 2 * 3;
        var y: usize = to.high;
        while (y != 0) {
            y -= 1;
            const place = out[y * whole ..][0..whole];
            const own = y >= above and y < above + small.high;
            if (own) std.mem.copyBackwards(u8, place[beside..][0..line], out[(y - above) * line ..][0..line]);
            // (what is above it is still needed, but not on this line)
            if (own) {
                @memset(place[0..beside], 255);
                @memset(place[beside + line ..], 255);
            } else @memset(place, 255);
        }
    }
    return cropped;
}

// ── Runs ────────────────────────────────────────────────────────────────────

/// The manifest's own options.
const Options = struct {
    memory: []const u8 = "",
    transformer_file: []const u8 = "",
    encoder_file: []const u8 = "",
    vae_file: []const u8 = "",
    loras: []const u8 = "",
    anyway: bool = false,
    step_cache: f64 = 0,
    shift: f64 = 5,
    /// Only for clips with sound: the same for the sound, how closely it
    /// follows the words about it, what is heard and what is said.
    sound_shift: f64 = 15,
    sound_guidance: f64 = 5,
    sounds: []const u8 = "",
    speech: []const u8 = "",
    speech_language: []const u8 = "",
    /// Which pictures of a clip stay when the source is one.
    keep: []const u8 = "",
    /// VACE: what is taken from a film, and how closely it is followed.
    guide: []const u8 = "",
    hold: f64 = 1,
};
fn optionOf(m: *const media.Model, id: []const u8) ?*const media.Option {
    return for (m.options.slice()) |*o| {
        if (std.mem.eql(u8, o.id, id)) break o;
    } else null;
}
/// What the run asks for, and for the rest what the description says is
/// usual.
fn readOptions(job: *Job, m: *const media.Model) !void {
    const o = &Static.options;
    o.* = .{};
    const info = @typeInfo(Options).@"struct";
    inline for (info.field_names, info.field_types) |name, T| if (optionOf(m, name)) |own| switch (T) {
        f64 => @field(o, name) = own.usual,
        bool => @field(o, name) = own.usual != 0,
        else => if (own.kind == .choice and own.usual >= 0 and own.usual < @as(f64, @floatFromInt(own.choices.n))) {
            @field(o, name) = own.choices.items[@intFromFloat(own.usual)];
        },
    };
    const json = job.run.options.json;
    if (json.len == 0) return;
    var room: media.Room = .{ .buf = &Static.option_words };
    media.shape.parse(Options, o, json, &room) catch return job.refuse(.unsupported_option, "One of the model's own settings can not be read.");
    if (!known(m, json)) return job.refuse(.unsupported_option, "This model does not have one of the settings that were sent.");
}
/// Whether every member of an object without inner ones is an option of this
/// model; the parser passes over others.
fn known(m: *const media.Model, object: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, object, i, '"')) |start| {
        var end = start + 1;
        while (end < object.len and object[end] != '"') end += if (object[end] == '\\') 2 else 1;
        if (end >= object.len) return false;
        i = end + 1;
        while (i < object.len and std.ascii.isWhitespace(object[i])) i += 1;
        if (i == object.len or object[i] != ':') continue;
        for (std.meta.fieldNames(Options)) |name| {
            if (std.mem.eql(u8, name, object[start + 1 .. end])) break;
        } else return false;
        if (optionOf(m, object[start + 1 .. end]) == null) return false;
    }
    return true;
}
/// The first is the usual one.
fn choice(list: anytype, name: []const u8) ?@TypeOf(list[0][1]) {
    if (name.len == 0) return list[0][1];
    for (list) |x| if (std.mem.eql(u8, x[0], name)) return x[1];
    return null;
}

const keeps = [_]struct { []const u8, limits.Keep }{ .{ "Automatic", .all }, .{ "Low", .none } };
const ends = [_]struct { []const u8, enum { last, first } }{ .{ "Go on from its last five pictures", .last }, .{ "Redo what follows its first five", .first } };

const Outline = gen.outline.Kind;
const guides = [_]struct { []const u8, Outline }{ .{ "Edges", .edges }, .{ "Lines of a drawing", .drawing }, .{ "Light and dark", .grey }, .{ "Ready made", .as_it_is } };
/// The first: as the letters say.
fn languageOf(name: []const u8, speech: []const u8) ?*const video.lyrics.Language {
    if (name.len == 0 or std.mem.eql(u8, name, "Automatic")) return video.lyrics.language("auto", speech);
    return for (&video.lyrics.languages) |*l| {
        if (std.mem.eql(u8, l.name, name)) break l;
    } else null;
}
/// A film with fewer pictures shows no movement.
const min_film = 5;

fn work(job: *Job) !void {
    const r = job.run;
    const which = for (Static.manifest.models.slice(), 0..) |*m, i| {
        if (std.mem.eql(u8, m.id, r.model)) break i;
    } else return job.refuse(.unsupported_option, "This engine has no such model.");
    const m = &Static.manifest.models.items[which];
    const sort: Sort = .of(m.id);
    const few = sort == .fast;
    const restyle = r.workflow == .transform and sort == .guided;
    if (r.task != .video or !m.can(.video) or !m.does(r.workflow) or (r.workflow != .create and !restyle)) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.load_only) {
        try readOptions(job, m);
        const load: Load = try .of(job);
        var loras: [limits.max_loras]Lora = undefined;
        _ = try readLoras(job, Static.options.loras, "", &loras, &Static.lora_words);
        try ready(job, which, &load);
        return changed(job, m);
    }
    // Everything that can be wrong with the run first: loading takes time.
    if (r.references.n != 0 and sort != .guided) return job.refuse(.unsupported_option, "This model does not take further pictures.");
    if (r.references.n > @min(m.max_references, limits.max_looks)) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "This model takes at most {d} pictures to go by.", .{@min(m.max_references, limits.max_looks)}) catch unreachable);
    if (sort == .guided and restyle != (r.source.len != 0)) return job.refuse(.unsupported_option, if (restyle) "To give a film another look, a film is needed." else "This model does not begin with a picture. Give the picture as a reference.");
    if (sort == .older and r.source.len != 0) return job.refuse(.unsupported_option, "This model makes clips from words alone.");
    if (sort == .heard and !isPicture(r.source)) return job.refuse(.unsupported_option, "This model needs a first picture to begin with.");
    if (r.mask.len != 0) return job.refuse(.unsupported_option, "This model can not change a part of a picture.");
    if (r.end_image.len != 0) return job.refuse(.unsupported_option, "This model does not take a last picture.");
    if (r.count != 1) return job.refuse(.unsupported_option, "This model makes one clip at a time.");
    try readOptions(job, m);
    const o = &Static.options;
    const load: Load = try .of(job);
    const keep = choice(ends, o.keep) orelse return job.refuse(.unsupported_option, "This model does not know which pictures of the clip to keep.");
    if (!(o.shift >= 1 and o.shift <= 20)) return job.refuse(.unsupported_option, "The shift lies between 1 and 20.");
    if (!(o.sound_shift >= 1 and o.sound_shift <= 20)) return job.refuse(.unsupported_option, "The shift of the sound lies between 1 and 20.");
    if (!(o.sound_guidance >= 1 and o.sound_guidance <= 15)) return job.refuse(.unsupported_option, "How closely the sound follows its words lies between 1 and 15.");
    const speech = std.mem.trim(u8, o.speech, " \r\n\t");
    const language = languageOf(o.speech_language, speech) orelse return job.refuse(.unsupported_option, "This model does not speak this language.");
    const guide = choice(guides, o.guide) orelse return job.refuse(.unsupported_option, "This model does not know what to take from the film.");
    if (!(o.hold >= 0 and o.hold <= 2)) return job.refuse(.unsupported_option, "How closely the film is followed lies between 0 and 2.");
    if (!(o.step_cache >= 0 and o.step_cache <= 0.5)) return job.refuse(.unsupported_option, "How much a step may differ to be left out lies between 0 and 0.5.");
    {
        var loras: [limits.max_loras]Lora = undefined;
        _ = try readLoras(job, o.loras, "", &loras, &Static.lora_words);
    }
    const negative = std.mem.trim(u8, r.negative, " \r\n\t");
    var guidance = r.guidance orelse m.guidance;
    if (sort == .heard and negative.len != 0) return job.refuse(.unsupported_option, "This model does not take words for what to leave out.");
    if (few) {
        if (negative.len != 0) return job.refuse(.unsupported_option, "This model does not take words for what to leave out.");
        if (guidance != 0) return job.refuse(.unsupported_option, "This model has no guidance setting.");
        guidance = 1;
    } else {
        if (!(guidance >= 1 and guidance <= m.max_guidance)) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "The guidance lies between 1 and {d}.", .{m.max_guidance}) catch unreachable);
        if (guidance == 1 and negative.len != 0) return job.refuse(.unsupported_option, "With a guidance of 1 the words for what to leave out do nothing.");
    }
    const steps = if (r.steps == 0) m.steps else r.steps;
    if (steps > m.max_steps or steps > limits.max_steps) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "This model takes at most {d} steps.", .{@min(m.max_steps, limits.max_steps)}) catch unreachable);
    const usual_rate: f64 = if (m.fps.n == 0) 24 else m.fps.items[0];
    const rate_wanted = r.fps orelse usual_rate;
    if (restyle) {
        if (!(rate_wanted >= 1 and rate_wanted <= 60) or rate_wanted != @round(rate_wanted)) return job.refuse(.unsupported_option, "A film to follow has 1 to 60 pictures a second, a whole number.");
    } else if (std.mem.indexOfScalar(f64, m.fps.slice(), rate_wanted) == null and rate_wanted != usual_rate) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "This model makes {d} pictures a second.", .{usual_rate}) catch unreachable);
    const rate: u32 = @intFromFloat(rate_wanted);
    if (rate == 0 or rate > 60) return job.refuse(.internal, "The engine's description names an impossible rate.");
    const seconds = r.seconds orelse m.seconds;
    if (!restyle and (!(seconds >= m.min_seconds and seconds <= m.max_seconds) or limits.framesFor(seconds, rate_wanted) > limits.max_frames)) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "A clip of this model lasts {d} to {d} seconds.", .{ m.min_seconds, m.max_seconds }) catch unreachable);
    const size: Size = .{ .wide = if (r.width == 0) m.width else r.width, .high = if (r.height == 0) m.height else r.height };
    const pixels = @min(sort.pixels(), m.max_pixels);
    if (!limits.sizeFits(size.wide, size.high, sort.grid()) or size.wide < m.min_side or size.high < m.min_side or @as(u64, size.wide) * size.high > pixels) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "Both sides must be multiples of {d} from {d} on, with at most {d} x {d} pixels in all.", .{ sort.grid(), m.min_side, m.max_side, pixels / m.max_side }) catch unreachable);
    var frames: u32 = if (restyle) 0 else limits.framesFor(seconds, rate_wanted);
    var film_pictures: usize = 0;
    if (restyle) {
        film_pictures = try countPictures(job, r.source, limits.max_frames + 4);
        if (film_pictures < min_film) return job.refuse(.input_invalid, std.fmt.comptimePrint("The film has too few pictures: at least {d} are needed, as 000001.png and on.", .{min_film}));
        const most: usize = @min(film_pictures, limits.max_frames);
        frames = @intCast(1 + (most - 1) / 4 * 4);
    }
    var wish: limits.Wish = .{ .wide = size.wide, .high = size.high, .frames = frames, .hold = @floatCast(o.hold), .steps = steps, .guidance = @floatCast(guidance), .seed = r.seed, .shift = @floatCast(o.shift), .step_cache = @floatCast(o.step_cache), .sound_shift = @floatCast(o.sound_shift), .sound_guidance = @floatCast(o.sound_guidance) };
    var cropped = false;
    var film_memory: ?[]align(4096) u8 = null;
    defer if (film_memory) |x| System.give(x);
    if (sort == .guided) {
        const n = @as(usize, size.wide) * size.high * 3;
        const looks: usize = r.references.n;
        const film: usize = if (restyle) frames else 0;
        const work_bytes = std.mem.alignForward(usize, gen.outline.workValues(n / 3) * 4, 4096);
        film_memory = System.take(work_bytes + (looks + film) * n + 1) catch return job.refuse(.out_of_memory, "There is not enough memory for the pictures of the film.");
        const values: []f32 = @alignCast(std.mem.bytesAsSlice(f32, film_memory.?[0..work_bytes]));
        const all = film_memory.?[work_bytes..];
        for (r.references.slice(), 0..) |path, i| _ = try open(job, path, "A picture to go by", size, .all, all[i * n ..][0..n]);
        wish.looks = all[0 .. looks * n];
        for (0..film) |i| {
            if (Job.stop(job)) return error.Cancelled;
            var room: [4200]u8 = undefined;
            const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{d:0>6}.png", .{ r.source, i + 1 }) catch return job.refuse(.input_invalid, "The folder of the film has too long a name.");
            const to = all[(looks + i) * n ..][0..n];
            cropped = try open(job, path, "A picture of the film", size, .middle, to);
            gen.outline.make(guide, to, size.wide, values);
            try job.progress("reading", i + 1, film, 1);
        }
        if (restyle) wish.film = all[looks * n ..][0 .. film * n];
    } else if (r.source.len != 0) {
        const n = @as(usize, size.wide) * size.high * 3;
        const single = isPicture(r.source);
        if (single) cropped = try open(job, r.source, "The first picture", size, .middle, Static.rgb[0..n]) else wish.given = limits.max_given;
        const from: usize = if (single) 0 else try fromClip(job, r.source, keep);
        for (0..wish.given) |i| {
            if (!single) {
                var room: [4200]u8 = undefined;
                const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{d:0>6}.png", .{ r.source, from + i }) catch return job.refuse(.input_invalid, "The folder of the clip has too long a name.");
                cropped = try open(job, path, "A picture of the clip", size, .middle, Static.rgb[0..n]);
            }
            for (Static.rgb[0..n], Static.source[i * n ..][0..n]) |b, *x| x.* = @as(f32, @floatFromInt(b)) / 127.5 - 1;
        }
        wish.source = Static.source[0 .. wish.given * n];
    }
    // Before the work, which takes minutes; an empty folder does not stay.
    var folder: [2048]u8 = undefined;
    const out = std.fmt.bufPrint(&folder, "{s}" ++ sep ++ "1", .{r.out}) catch return job.refuse(.internal, "The folder's name is too long.");
    std.Io.Dir.cwd().createDir(io, out, .default_dir) catch |err| {
        std.debug.print("video_engine: {s}: {t}\n", .{ out, err });
        return job.refuse(.internal, "The folder for the clip can not be made.");
    };
    errdefer std.Io.Dir.cwd().deleteDir(io, out) catch {};
    try ready(job, which, &load);
    try changed(job, m);
    try tellWords(job);
    if (film_pictures > wish.frames) try say(.{ .note = .{ .id = r.id, .text = try std.fmt.bufPrint(&Static.message, "The first {d} pictures of the film are used, {d:.1} seconds: this model makes 5, 9, 13 and so on, at most {d}.", .{ wish.frames, @as(f64, @floatFromInt(wish.frames)) / @as(f64, @floatFromInt(rate)), limits.max_frames }) } });
    if (cropped) try say(.{ .note = .{ .id = r.id, .text = if (restyle) "The film had another shape: its edges were left out." else if (wish.given == 1) "The first picture had another shape: its edges were left out." else "The clip had another shape: its edges were left out." } });
    if (wish.given != 1) try say(.{ .note = .{ .id = r.id, .text = if (keep == .last) "The new clip begins with the last five pictures of the other one and goes on from there." else "The new clip begins with the first five pictures of the other one; what follows is new." } });
    if (on_processor) try say(.{ .note = .{ .id = r.id, .text = "The processor makes this clip: it can take hours." } });
    var cache: ?[]align(4096) u8 = null;
    defer if (cache) |x| System.give(x);
    if (wish.step_cache > 0) {
        const need = limits.cacheBytes(&Static.line, &wish);
        cache = System.take(need) catch return job.refuse(.out_of_memory, std.fmt.bufPrint(&Static.message, "To leave out steps, {d:.1} GB of main memory are needed at this size, and there is less. Set it to 0 or make the clip smaller.", .{gigabytes(need)}) catch unreachable);
        wish.cache = cache.?;
    }
    if (sort == .heard) {
        hear(job, std.mem.trim(u8, o.sounds, " \r\n\t"), language, speech) catch |err| return failed(job, err);
    }
    make(job, wish, rate, negative, out) catch |err| return failed(job, err);
}
fn isPicture(path: []const u8) bool {
    return for ([_][]const u8{ ".png", ".jpg", ".jpeg" }) |end| {
        if (std.ascii.endsWithIgnoreCase(path, end)) break true;
    } else false;
}
/// What is heard in the clip, and what is said.
fn hear(job: *Job, sounds: []const u8, language: *const video.lyrics.Language, speech: []const u8) !void {
    const line = &Static.line;
    line.d.stop = .{ .context = job, .requested = &Job.stop };
    try job.progress("reading", 0, 0, 1);
    switch (try line.listen(sounds, language, speech)) {
        .none => {},
        .long => return job.refuse(.unsupported_option, "What is said is too long: the clip lasts five seconds, and the model reads about twenty words."),
        .figures => return job.refuse(.unsupported_option, "In this language the model can not read figures. Write the numbers of what is said as words."),
        .letters => return job.refuse(.unsupported_option, "The model reads this language only in Latin letters. Write what is said as it sounds, for example \"ni hao\"."),
    }
}
/// For a clip that was begun: the model is dropped where it may be broken.
fn failed(job: *Job, why: anyerror) anyerror {
    switch (why) {
        error.OutOfMemory => {
            const told = tooLittle(job);
            loaded.drop();
            return told;
        },
        error.Card => {
            trouble();
            loaded.drop();
            return job.refuse(.device_unavailable, "The graphics card stopped working on this clip.");
        },
        error.WrongModel => {
            const told = broken(job);
            loaded.drop();
            return told;
        },
        else => return why,
    }
}

/// 000001.png, 000002.png and so on in a folder, at most `most`.
fn countPictures(job: *const Job, folder: []const u8, most: usize) !usize {
    var n: usize = 0;
    var room: [4200]u8 = undefined;
    while (n < most) : (n += 1) {
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{d:0>6}.png", .{ folder, n + 1 }) catch return job.refuse(.input_invalid, "The folder of the clip has too long a name.");
        std.Io.Dir.cwd().access(io, path, .{}) catch break;
    }
    return n;
}
/// The first of the five pictures that stay, counted from 1.
fn fromClip(job: *const Job, folder: []const u8, keep: @TypeOf(ends[0][1])) !usize {
    const n = try countPictures(job, folder, 100_000);
    if (n < limits.max_given) return job.refuse(.input_invalid, std.fmt.comptimePrint("To go on from a clip, a folder with at least {d} of its pictures is needed.", .{limits.max_given}));
    return if (keep == .first) 1 else n - limits.max_given + 1;
}

const Steps = struct {
    job: *Job,
    /// Layers of the passes before this one.
    before: u64 = 0,
    total: u64,
    failed: ?anyerror = null,

    /// After each layer: a step can take a minute.
    fn told(raw: ?*anyopaque, layer: usize, layers: usize) void {
        const self: *Steps = @ptrCast(@alignCast(raw.?));
        const done = self.before + layer;
        if (layer == layers) self.before = done;
        self.job.progress("making", done, self.total, 1) catch |err| {
            self.failed = err;
        };
    }
};

/// The clip model's picture coder goes through the film before the first step.
const Looking = struct {
    job: *Job,
    failed: ?anyerror = null,

    fn told(raw: ?*anyopaque, pictures: usize, all: usize) void {
        const self: *Looking = @ptrCast(@alignCast(raw.?));
        self.job.progress("looking", pictures, all, 1) catch |err| {
            self.failed = err;
        };
    }
};

fn make(job: *Job, asked: limits.Wish, rate: u32, negative: []const u8, out: []const u8) !void {
    var looking: Looking = .{ .job = job };
    var wish = asked;
    wish.looked = .{ .context = &looking, .done = &Looking.told };
    const r = job.run;
    const line = &Static.line;
    line.d.stop = .{ .context = job, .requested = &Job.stop };
    try job.progress("reading", 0, 0, 1);
    var from = now();
    var cut = try line.read(0, r.prompt);
    if (wish.twice(line.model.hears)) cut = try line.read(1, negative) or cut;
    std.debug.print("video_engine: read {d} pieces in {d} ms\n", .{ line.said[0].count, (now() - from) / std.time.ns_per_ms });
    if (cut) try say(.{ .note = .{ .id = r.id, .text = "The text is longer than the model reads: its end was left out." } });
    job.told_ns = 0;
    try job.progress("making", 0, 0, 1);
    from = now();
    try line.begin(wish);
    if (looking.failed) |err| return err;
    while (try line.load()) {}
    // The steps count anew.
    job.told_ns = 0;
    std.debug.print("video_engine: began in {d} ms; {d} of {d} layers stay on the card\n", .{ (now() - from) / std.time.ns_per_ms, line.model.kept, line.model.together() });
    if (loaded.how == .all and !on_processor and line.model.kept < line.model.together()) try say(.{ .note = .{ .id = r.id, .text = try std.fmt.bufPrint(&Static.message, "{d} of {d} layers stay on the graphics card at this size; the others are sent there for each step, which takes longer.", .{ line.model.kept, line.model.together() }) } });
    from = now();
    const passes: u64 = if (wish.twice(line.model.hears)) 2 else 1;
    var steps: Steps = .{ .job = job, .total = wish.steps * passes * line.model.layers };
    for (0..wish.steps) |i| {
        const start = now();
        const before = .{ line.d.waited, line.d.copied };
        try line.step(i, .{ .context = &steps, .done = &Steps.told });
        if (steps.failed) |err| return err;
        std.debug.print("video_engine: step {d}: {d} ms; waited for the card {d}, copied {d}\n", .{ i + 1, (now() - start) / std.time.ns_per_ms, (line.d.waited - before[0]) / std.time.ns_per_ms, (line.d.copied - before[1]) / std.time.ns_per_ms });
        if (r.preview and i + 1 < wish.steps) {
            var path: [2048]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "preview-{d:0>2}.png", .{ r.out, i + 1 }) catch return job.refuse(.internal, "The folder's name is too long.");
            var one: Preview = .{ .job = job, .path = name, .size = line.glanceSize() };
            try line.glance(.{ .context = &one, .take = &Preview.take });
            try say(.{ .preview = .{ .id = r.id, .item = 1, .path = name } });
        }
    }
    if (wish.step_cache > 0) {
        const c = &line.caches[0];
        try say(.{ .note = .{ .id = r.id, .text = try std.fmt.bufPrint(&Static.message, "{d} of {d} steps were left out for the most part.", .{ c.skipped, c.skipped + c.ran }) } });
    }
    const made = now();
    var clip: Clip = .{ .job = job, .folder = out, .wide = wish.wide, .high = wish.high, .total = wish.frames };
    defer if (clip.movie) |*x| x.drop();
    var path: [2048]u8 = undefined;
    const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "clip.mp4", .{out}) catch return job.refuse(.internal, "The folder's name is too long.");
    clip.movie = .{};
    var sound: []const i16 = &.{};
    if (line.model.hears) {
        try job.progress("sounding", 0, 0, 1);
        const start = now();
        const heard = Static.heard[0..line.samples()];
        try line.speak(heard);
        // As long as the pictures.
        const n: usize = @min(Static.samples.len, @as(usize, wish.frames) * video.movie.Movie.sound_rate / rate);
        video.sound.resample(heard, limits.sound_rate, video.movie.Movie.sound_rate, video.sound.highest, Static.samples[0..n]);
        sound = Static.samples[0..n];
        const bytes = try wav.write(&Static.sound_file, .{ .sample_rate = video.movie.Movie.sound_rate, .channels = 1 }, sound);
        var other: [2048]u8 = undefined;
        const to = std.fmt.bufPrint(&other, "{s}" ++ sep ++ "audio.wav", .{out}) catch return job.refuse(.internal, "The folder's name is too long.");
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = to, .data = bytes }) catch return job.refuse(.no_space, "The sound can not be written: the disk may be full.");
        std.debug.print("video_engine: the sound took {d} ms\n", .{(now() - start) / std.time.ns_per_ms});
    }
    clip.movie.?.open(name, wish.wide, wish.high, rate, sound) catch |err| try clip.without(err);
    job.told_ns = 0;
    try job.progress("decoding", 0, wish.frames, 1);
    try line.finish(.{ .context = &clip, .take = &Clip.take });
    if (clip.movie) |*x| x.finish() catch |err| try clip.without(err);
    std.debug.print("video_engine: {d}x{d}, {d} pictures: {d} steps in {d} ms, decoded and written in {d} ms ({d} for files), at most {d} MB\n", .{ wish.wide, wish.high, wish.frames, wish.steps, (made - from) / std.time.ns_per_ms, (now() - made) / std.time.ns_per_ms, clip.files_ns / std.time.ns_per_ms, line.d.peak >> 20 });
    try say(.{ .result = .{ .id = r.id, .item = 1, .kind = .frames, .path = out, .seed = wish.seed, .fps = @floatFromInt(rate), .frames = wish.frames } });
}

fn toBytes(from: []const f32, to: []u8) void {
    for (from, to[0..from.len]) |v, *b| b.* = @intFromFloat(@round((std.math.clamp(v, -1, 1) + 1) * 127.5));
}

const Preview = struct {
    job: *Job,
    path: []const u8,
    size: limits.Pipeline.Size,

    fn take(raw: *anyopaque, _: usize, pixels: []const f32) anyerror!void {
        const self: *Preview = @ptrCast(@alignCast(raw));
        toBytes(pixels, &Static.rgb);
        try save(self.job, self.path, self.size.wide, self.size.high);
    }
};

const Clip = struct {
    job: *Job,
    folder: []const u8,
    wide: u32,
    high: u32,
    total: u32,
    movie: ?video.movie.Movie = null,
    files_ns: u64 = 0,

    fn take(raw: *anyopaque, index: usize, pixels: []const f32) anyerror!void {
        const self: *Clip = @ptrCast(@alignCast(raw));
        const start = now();
        toBytes(pixels, &Static.rgb);
        var path: [2048]u8 = undefined;
        const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "{d:0>6}.png", .{ self.folder, index + 1 }) catch return self.job.refuse(.internal, "The folder's name is too long.");
        try save(self.job, name, self.wide, self.high);
        if (self.movie) |*m| m.add(Static.rgb[0..pixels.len]) catch |err| try self.without(err);
        self.files_ns += now() - start;
        try self.job.progress("decoding", index + 1, self.total, 1);
    }
    /// The pictures are the result; the film beside them is an extra.
    fn without(self: *Clip, why: video.movie.Error) !void {
        std.debug.print("video_engine: no film: {t}: {s}\n", .{ why, video.movie.trouble });
        self.movie.?.drop();
        self.movie = null;
        // Half a file must not pass for a film.
        var path: [2048]u8 = undefined;
        const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "clip.mp4", .{self.folder}) catch return;
        std.Io.Dir.cwd().deleteFile(io, name) catch {};
        try say(.{ .note = .{ .id = self.job.run.id, .text = if (why == error.NoEncoder) "Windows has no encoder for this film: only the single pictures were written." else "The film could not be written: only the single pictures were." } });
    }
};

/// The picture in `Static.rgb`.
fn save(job: *const Job, path: []const u8, wide: usize, high: usize) !void {
    for (0..wide * high) |i| Static.rgba[i * 4 ..][0..4].* = Static.rgb[i * 3 ..][0..3].* ++ .{255};
    const n = try png.encodeRGBA(&Static.rgba, wide, high, &Static.file);
    const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
        std.debug.print("video_engine: {s}: {t}\n", .{ path, err });
        return job.refuse(if (err == error.NoSpaceLeft) .no_space else .internal, "The picture can not be written.");
    };
    defer file.close(io);
    file.writePositionalAll(io, Static.file[0..n], 0) catch return job.refuse(.no_space, "The picture can not be written: the disk may be full.");
}

fn serve() !void {
    const S = struct {
        var line: [media.max_line]u8 = undefined;
        var run: media.Run = undefined;
    };
    while (try nextLine(&S.line, true)) |line| {
        if (line.len == 0) continue;
        var room: media.Room = .{ .buf = words[0..media.max_line] };
        switch (media.readRequest(line, &S.run, &room) catch |err| {
            std.debug.print("video_engine: a line was not understood: {t}\n", .{err});
            continue;
        }) {
            .cancel => continue,
            .quit => return,
            .run => {},
        }
        const from = now();
        var job: Job = .{ .run = &S.run };
        work(&job) catch |err| switch (err) {
            error.Told => continue,
            error.Cancelled => {
                if (job.leaving) return;
                if (job.broken) return error.HostRead;
            },
            error.HostWrite, error.HostRead => return err,
            else => {
                std.debug.print("video_engine: {t}\n", .{err});
                try fail(S.run.id, .internal, "The engine failed.");
                continue;
            },
        };
        try say(.{ .done = .{ .id = S.run.id, .cancelled = job.cancelled, .ms = (now() - from) / std.time.ns_per_ms } });
    }
}

extern "kernel32" fn GetModuleFileNameW(?*anyopaque, [*]u16, u32) callconv(.winapi) u32;

/// The program's own path with another end.
fn besideProgram(out: []u8) ![]const u8 {
    if (comptime @import("builtin").os.tag == .macos) {
        var own: [std.fs.max_path_bytes]u8 = undefined;
        return std.fmt.bufPrint(out, "{s}.media.json", .{own[0..try std.process.executablePath(io, &own)]});
    }
    var wide: [1024]u16 = undefined;
    const n = GetModuleFileNameW(null, &wide, wide.len);
    if (n == 0 or n == wide.len) return error.NoPath;
    var name: [3 * 1024]u8 = undefined;
    const path = name[0..std.unicode.wtf16LeToWtf8(&name, wide[0..n])];
    return std.fmt.bufPrint(out, "{s}.media.json", .{if (std.ascii.endsWithIgnoreCase(path, ".exe")) path[0 .. path.len - 4] else path});
}

fn usage() u8 {
    std.debug.print("video_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]\n", .{});
    return 2;
}

pub fn main(init: std.process.Init) !u8 {
    host = try .open();
    io = init.io;
    var threads: usize = 0;
    var manifest_path: []const u8 = "";
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |raw| {
        const name = std.meta.stringToEnum(enum { @"--manifest", @"--models", @"--threads", @"--card", @"--processor" }, raw) orelse return usage();
        if (name == .@"--processor") {
            on_processor = true;
            continue;
        }
        const value = try arguments.next() orelse return usage();
        if (value.len > Static.models.len) return usage();
        switch (name) {
            .@"--manifest" => {
                @memcpy(Static.manifest_path[0..value.len], value);
                manifest_path = Static.manifest_path[0..value.len];
            },
            .@"--models" => {
                @memcpy(Static.models[0..value.len], value);
                models_folder = Static.models[0..value.len];
            },
            .@"--processor" => unreachable,
            .@"--card" => card_number = std.fmt.parseInt(u8, value, 10) catch return usage(),
            .@"--threads" => threads = std.fmt.parseInt(usize, value, 10) catch return usage(),
        }
    }
    readManifest(if (manifest_path.len != 0) manifest_path else try besideProgram(&Static.manifest_path)) catch |err| {
        std.debug.print("video_engine: the manifest: {t}\n", .{err});
        try fail(null, .internal, "The engine's description can not be read.");
        return 1;
    };
    const half = @import("task_pool").fast() orelse @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    try pool.start(@min(if (threads == 0) 8 else threads, half, 16));
    defer pool.stop();
    defer loaded.drop();
    serve() catch |err| {
        // The app is gone: nobody to tell.
        std.debug.print("video_engine: {t}\n", .{err});
        return 1;
    };
    return 0;
}

fn readManifest(path: []const u8) !void {
    var map = try gen.mapFile(io, path);
    defer map.destroy(io);
    var room: media.Room = .{ .buf = &Static.manifest_words };
    try media.readManifest(&Static.manifest, map.memory, &room);
    if (Static.manifest.problem()) |p| {
        std.debug.print("video_engine: {s}\n", .{p});
        return error.BadManifest;
    }
}
