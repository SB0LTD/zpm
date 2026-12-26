//! Clips from words and a first picture on an NVIDIA card, as a child
//! process: the protocol of src/core/media_protocol.sig on standard input and
//! output, logs on standard error.
//!
//!   video_engine [--manifest FILE] [--models FOLDER] [--threads N] [--processor]
//!
//! What it offers stands in its manifest, "video_engine.media.json" beside
//! the program. The `path` of a model is a folder with the files of Wan 2.2
//! TI2V 5B: transformer.gguf, text_encoder.gguf, spiece.model,
//! vae.safetensors and vae.json (the latter's config.json). A model whose id
//! ends in "-fast" also needs fast.safetensors, the LoRA of FastWan, which
//! makes a few steps enough. A path that is not absolute is below --models.
//!
//! The result is a folder with a PNG file for each picture, and clip.mp4 with
//! all of them.
//!
//! --processor works without a card. It is there for tests with small models.
const std = @import("std");
const process = @import("sig_process");
const media = @import("media_protocol");
const stdio = @import("engine_stdio");
const picture = @import("picture");
const png = @import("png_encode");
const bicubic = @import("resize_bicubic");
const video = @import("video_gen");
const Pool = @import("task_pool").Pool;

const gen = video.gen;
const System = gen.System;
const limits = video.pipeline;

var host: stdio.Host = undefined;
var io: std.Io = undefined;
var pool: Pool = .{};
var on_processor = false;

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

const Loaded = struct {
    /// Position in the manifest.
    which: ?usize = null,
    how: limits.Keep = .all,
    maps: [6]Map = undefined,
    map_count: usize = 0,
    memory: ?[]align(4096) u8 = null,
    card: bool = false,
    line: bool = false,

    fn map(self: *Loaded, folder: []const u8, name: []const u8) ![]const u8 {
        var full: [4200]u8 = undefined;
        const path = try std.fmt.bufPrint(&full, "{s}\\{s}", .{ folder, name });
        self.maps[self.map_count] = gen.mapFile(io, path) catch |err| {
            std.debug.print("video_engine: {s}: {t}\n", .{ path, err });
            return if (err == error.FileNotFound) error.Missing else error.Unreadable;
        };
        self.map_count += 1;
        return self.maps[self.map_count - 1].memory;
    }
    fn drop(self: *Loaded) void {
        self.which = null;
        if (self.line) Static.line.close();
        self.line = false;
        if (self.card) Static.card.close();
        self.card = false;
        if (self.memory) |m| System.give(m);
        self.memory = null;
        for (self.maps[0..self.map_count]) |*m| m.destroy(io);
        self.map_count = 0;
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
    var source: [limits.max_pixels * 3]f32 = undefined;
    var options: Options = undefined;
    var option_words: [4096]u8 = undefined;
    var rgb: [limits.max_pixels * 3]u8 = undefined;
    var rgba: [limits.max_pixels * 4]u8 = undefined;
    var file: [png.maxSize(limits.max_pixels / limits.min_side, limits.min_side) + limits.max_side * 8]u8 = undefined;
    var message: [320]u8 = undefined;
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

/// Also tells what went wrong.
fn ready(job: *Job, which: usize, how: limits.Keep) !void {
    if (loaded.which == which and loaded.how == how) return;
    loaded.drop();
    errdefer loaded.drop();
    const from = now();
    const m = &Static.manifest.models.items[which];
    try say(.{ .loading = .{ .fraction = 0 } });
    const folder = if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else std.fmt.bufPrint(&Static.path, "{s}\\{s}", .{ models_folder, m.path }) catch return job.refuse(.internal, "The folder's name is too long.");
    var files: limits.Files = undefined;
    files.few = null;
    inline for (.{ "transformer", "text", "pieces", "vae", "config", "few" }, .{ "transformer.gguf", "text_encoder.gguf", "spiece.model", "vae.safetensors", "vae.json", "fast.safetensors" }) |field, name| {
        if (comptime std.mem.eql(u8, field, "few")) {
            if (!std.mem.endsWith(u8, m.id, "-fast")) break;
        }
        @field(files, field) = loaded.map(folder, name) catch |err| return switch (err) {
            error.Missing => job.refuse(.model_missing, "The model's file " ++ name ++ " is missing."),
            else => job.refuse(.model_invalid, "The model's file " ++ name ++ " can not be read."),
        };
    }
    if (on_processor) {
        loaded.memory = System.take(3 << 30) catch return job.refuse(.out_of_memory, "There is not enough memory.");
    } else {
        Static.card.open() catch |err| {
            if (err == error.Card or err == error.OutOfMemory) trouble();
            return switch (err) {
                error.NoDriver, error.NoCard => job.refuse(.device_unavailable, "This model needs an NVIDIA graphics card, and none with a working driver was found."),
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
        error.OutOfMemory => {
            const free = if (on_processor) 0 else (Static.card.memory() catch return job.refuse(.out_of_memory, "There is not enough free memory on the graphics card.")).free;
            return job.refuse(.out_of_memory, std.fmt.bufPrint(&Static.message, "The graphics card has only {d:.1} GB of memory free. Close what else uses it.", .{gigabytes(free)}) catch unreachable);
        },
        error.Card => {
            trouble();
            return job.refuse(.device_unavailable, "The graphics card can not be used right now.");
        },
        else => return broken(job),
    };
    loaded.line = true;
    line.d.stop = .{ .context = job, .requested = &Job.stop };
    for (0..limits.Pipeline.check_parts) |i| {
        line.check(i) catch |err| return if (err == error.WrongModel) broken(job) else err;
        try say(.{ .loading = .{ .fraction = @as(f32, @floatFromInt(i + 1)) / limits.Pipeline.check_parts } });
    }
    loaded.which = which;
    loaded.how = how;
    try say(.{ .ready = .{ .model = m.id, .load_ms = (now() - from) / std.time.ns_per_ms } });
}

fn broken(job: *Job) anyerror {
    std.debug.print("video_engine: {s}: {s}\n", .{ gen.weights.file_name, gen.weights.misfit });
    return job.refuse(.model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} is damaged or of another kind. Download it again.", .{gen.weights.file_name}) catch unreachable);
}

// ── Pictures in ─────────────────────────────────────────────────────────────

const Size = struct { wide: u32, high: u32 };

/// The picture in `path` as RGB of the wanted size: its middle, in the
/// wanted shape. True: something of it was left out.
fn open(job: *const Job, path: []const u8, comptime what: []const u8, to: Size, out: []u8) !bool {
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
    if (@as(u64, wide) * to.high > @as(u64, high) * to.wide) {
        wide = @max(1, @as(u64, high) * to.wide / to.high);
    } else high = @max(1, @as(u64, wide) * to.high / to.wide);
    // A pixel or two are not worth a word.
    const cropped = size.wide - wide > size.wide / 50 or size.high - high > size.high / 50;
    const need = std.mem.alignForward(usize, p.work_bytes, 64);
    const memory = System.take(need + bicubic.workBytes(wide, high, to.wide, to.high)) catch return job.refuse(.out_of_memory, "There is not enough memory to open the picture.");
    defer System.give(memory);
    const rgb = picture.decode(map.memory, &p, memory[0..need]) catch |err| return switch (err) {
        error.UnsupportedKind => job.refuse(.input_invalid, what ++ " is a PNG or JPEG of a kind this engine can not read."),
        else => job.refuse(.input_invalid, what ++ " is damaged."),
    };
    const left = (size.wide - wide) / 2;
    const top = (size.high - high) / 2;
    for (0..high) |y| std.mem.copyForwards(u8, rgb[y * wide * 3 ..][0 .. wide * 3], rgb[((top + y) * size.wide + left) * 3 ..][0 .. wide * 3]);
    try bicubic.resize(rgb[0 .. wide * high * 3], wide, high, out, to.wide, to.high, @alignCast(memory[need..]));
    return cropped;
}

// ── Runs ────────────────────────────────────────────────────────────────────

/// The manifest's own options.
const Options = struct {
    memory: []const u8 = "",
};
/// Whether every member of an object without inner ones is an option; the
/// parser passes over others.
fn known(object: []const u8) bool {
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
    }
    return true;
}
const keeps = [_]struct { []const u8, limits.Keep }{ .{ "Automatic", .all }, .{ "Low", .none } };

fn work(job: *Job) !void {
    const r = job.run;
    const which = for (Static.manifest.models.slice(), 0..) |*m, i| {
        if (std.mem.eql(u8, m.id, r.model)) break i;
    } else return job.refuse(.unsupported_option, "This engine has no such model.");
    const m = &Static.manifest.models.items[which];
    const few = std.mem.endsWith(u8, m.id, "-fast");
    if (r.task != .video or !m.can(.video) or r.workflow != .create) return job.refuse(.unsupported_option, "This model can not do this.");
    // Everything that can be wrong with the run first: loading takes time.
    if (r.references.n != 0) return job.refuse(.unsupported_option, "This model does not take further pictures.");
    if (r.mask.len != 0) return job.refuse(.unsupported_option, "This model can not change a part of a picture.");
    if (r.end_image.len != 0) return job.refuse(.unsupported_option, "This model does not take a last picture.");
    if (r.count != 1) return job.refuse(.unsupported_option, "This model makes one clip at a time.");
    const o = &Static.options;
    o.* = .{};
    if (r.options.json.len != 0) {
        var room: media.Room = .{ .buf = &Static.option_words };
        media.shape.parse(Options, o, r.options.json, &room) catch return job.refuse(.unsupported_option, "One of the model's own settings can not be read.");
        if (!known(r.options.json)) return job.refuse(.unsupported_option, "This model does not have one of the settings that were sent.");
    }
    const how = if (o.memory.len == 0) keeps[0][1] else for (keeps) |k| {
        if (std.mem.eql(u8, k[0], o.memory)) break k[1];
    } else return job.refuse(.unsupported_option, "This model does not know this use of memory.");
    const negative = std.mem.trim(u8, r.negative, " \r\n\t");
    var guidance = r.guidance orelse m.guidance;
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
    if (r.fps) |f| if (f != limits.rate) return job.refuse(.unsupported_option, std.fmt.comptimePrint("This model makes {d} pictures a second.", .{limits.rate}));
    const seconds = r.seconds orelse m.seconds;
    if (!(seconds >= m.min_seconds and seconds <= m.max_seconds) or limits.framesFor(seconds) > limits.max_frames) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "A clip of this model lasts {d} to {d} seconds.", .{ m.min_seconds, m.max_seconds }) catch unreachable);
    const size: Size = .{ .wide = if (r.width == 0) m.width else r.width, .high = if (r.height == 0) m.height else r.height };
    if (!limits.sizeFits(size.wide, size.high) or size.wide < m.min_side or size.high < m.min_side or @as(u64, size.wide) * size.high > m.max_pixels) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "Both sides must be multiples of {d} from {d} on, with at most {d} x {d} pixels in all.", .{ limits.grid, m.min_side, 1280, m.max_pixels / 1280 }) catch unreachable);
    var wish: limits.Wish = .{ .wide = size.wide, .high = size.high, .frames = limits.framesFor(seconds), .steps = steps, .guidance = @floatCast(guidance), .seed = r.seed };
    var cropped = false;
    if (r.source.len != 0) {
        const n = @as(usize, size.wide) * size.high * 3;
        cropped = try open(job, r.source, "The first picture", size, Static.rgb[0..n]);
        for (Static.rgb[0..n], Static.source[0..n]) |b, *x| x.* = @as(f32, @floatFromInt(b)) / 127.5 - 1;
        wish.source = Static.source[0..n];
    }
    try ready(job, which, how);
    if (cropped) try say(.{ .note = .{ .id = r.id, .text = "The first picture had another shape: its edges were left out." } });
    make(job, wish, negative) catch |err| switch (err) {
        error.OutOfMemory => {
            loaded.drop();
            return job.refuse(.out_of_memory, "There is not enough free memory on the graphics card for this size and length.");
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
        else => return err,
    };
}

const Steps = struct {
    job: *Job,
    done: u64 = 0,
    total: u64,
    failed: ?anyerror = null,

    /// After each layer: a step can take a minute.
    fn told(raw: ?*anyopaque, _: usize, _: usize) void {
        const self: *Steps = @ptrCast(@alignCast(raw.?));
        self.done += 1;
        self.job.progress("making", self.done, self.total, 1) catch |err| {
            self.failed = err;
        };
    }
};

fn make(job: *Job, wish: limits.Wish, negative: []const u8) !void {
    const r = job.run;
    const line = &Static.line;
    line.d.stop = .{ .context = job, .requested = &Job.stop };
    try job.progress("reading", 0, 0, 1);
    var from = now();
    var cut = try line.read(0, r.prompt);
    if (wish.guidance != 1) cut = try line.read(1, negative) or cut;
    std.debug.print("video_engine: read {d} pieces in {d} ms\n", .{ line.said[0].count, (now() - from) / std.time.ns_per_ms });
    if (cut) try say(.{ .note = .{ .id = r.id, .text = "The text is longer than the model reads: its end was left out." } });
    job.told_ns = 0;
    try job.progress("making", 0, 0, 1);
    from = now();
    try line.begin(wish);
    while (try line.load()) {}
    std.debug.print("video_engine: began in {d} ms; {d} of {d} layers stay on the card\n", .{ (now() - from) / std.time.ns_per_ms, line.model.kept, line.model.layers });
    if (loaded.how == .all and !on_processor and line.model.kept < line.model.layers) try say(.{ .note = .{ .id = r.id, .text = try std.fmt.bufPrint(&Static.message, "{d} of {d} layers stay on the graphics card at this size; the others are sent there for each step, which takes longer.", .{ line.model.kept, line.model.layers }) } });
    from = now();
    const passes: u64 = if (wish.guidance != 1) 2 else 1;
    var steps: Steps = .{ .job = job, .total = wish.steps * passes * line.model.layers };
    for (0..wish.steps) |i| {
        const start = now();
        const before = .{ line.d.waited, line.d.copied };
        try line.step(i, .{ .context = &steps, .done = &Steps.told });
        if (steps.failed) |err| return err;
        std.debug.print("video_engine: step {d}: {d} ms; waited for the card {d}, copied {d}\n", .{ i + 1, (now() - start) / std.time.ns_per_ms, (line.d.waited - before[0]) / std.time.ns_per_ms, (line.d.copied - before[1]) / std.time.ns_per_ms });
        if (r.preview and i + 1 < wish.steps) {
            var path: [2048]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{s}\\preview-{d:0>2}.png", .{ r.out, i + 1 }) catch return job.refuse(.internal, "The folder's name is too long.");
            var one: Preview = .{ .job = job, .path = name, .size = line.glanceSize() };
            try line.glance(.{ .context = &one, .take = &Preview.take });
            try say(.{ .preview = .{ .id = r.id, .item = 1, .path = name } });
        }
    }
    const made = now();
    var folder: [2048]u8 = undefined;
    const out = std.fmt.bufPrint(&folder, "{s}\\1", .{r.out}) catch return job.refuse(.internal, "The folder's name is too long.");
    std.Io.Dir.cwd().createDir(io, out, .default_dir) catch |err| {
        std.debug.print("video_engine: {s}: {t}\n", .{ out, err });
        return job.refuse(.internal, "The folder for the clip can not be made.");
    };
    var clip: Clip = .{ .job = job, .folder = out, .wide = wish.wide, .high = wish.high, .total = wish.frames };
    defer if (clip.movie) |*x| x.drop();
    var path: [2048]u8 = undefined;
    const name = std.fmt.bufPrint(&path, "{s}\\clip.mp4", .{out}) catch return job.refuse(.internal, "The folder's name is too long.");
    clip.movie = .{};
    clip.movie.?.open(name, wish.wide, wish.high, limits.rate) catch |err| try clip.without(err);
    job.told_ns = 0;
    try job.progress("decoding", 0, wish.frames, 1);
    try line.finish(.{ .context = &clip, .take = &Clip.take });
    if (clip.movie) |*x| x.finish() catch |err| try clip.without(err);
    std.debug.print("video_engine: {d}x{d}, {d} pictures: {d} steps in {d} ms, decoded and written in {d} ms ({d} for files), at most {d} MB\n", .{ wish.wide, wish.high, wish.frames, wish.steps, (made - from) / std.time.ns_per_ms, (now() - made) / std.time.ns_per_ms, clip.files_ns / std.time.ns_per_ms, line.d.peak >> 20 });
    try say(.{ .result = .{ .id = r.id, .item = 1, .kind = .frames, .path = out, .seed = wish.seed, .fps = limits.rate, .frames = wish.frames } });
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
        const name = std.fmt.bufPrint(&path, "{s}\\{d:0>6}.png", .{ self.folder, index + 1 }) catch return self.job.refuse(.internal, "The folder's name is too long.");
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
        const name = std.fmt.bufPrint(&path, "{s}\\clip.mp4", .{self.folder}) catch return;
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
    var wide: [1024]u16 = undefined;
    const n = GetModuleFileNameW(null, &wide, wide.len);
    if (n == 0 or n == wide.len) return error.NoPath;
    var name: [3 * 1024]u8 = undefined;
    const path = name[0..std.unicode.wtf16LeToWtf8(&name, wide[0..n])];
    return std.fmt.bufPrint(out, "{s}.media.json", .{if (std.ascii.endsWithIgnoreCase(path, ".exe")) path[0 .. path.len - 4] else path});
}

fn usage() u8 {
    std.debug.print("video_engine [--manifest FILE] [--models FOLDER] [--threads N] [--processor]\n", .{});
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
        const name = std.meta.stringToEnum(enum { @"--manifest", @"--models", @"--threads", @"--processor" }, raw) orelse return usage();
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
            .@"--threads" => threads = std.fmt.parseInt(usize, value, 10) catch return usage(),
        }
    }
    readManifest(if (manifest_path.len != 0) manifest_path else try besideProgram(&Static.manifest_path)) catch |err| {
        std.debug.print("video_engine: the manifest: {t}\n", .{err});
        try fail(null, .internal, "The engine's description can not be read.");
        return 1;
    };
    const half = @max(1, (std.Thread.getCpuCount() catch 2) / 2);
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
