//! Pictures from words on an NVIDIA card, as a child process: the protocol of
//! src/core/media_protocol.sig on standard input and output, logs on
//! standard error.
//!
//!   image_engine [--manifest FILE] [--models FOLDER] [--threads N] [--processor]
//!
//! What it offers stands in its manifest, "image_engine.media.json" beside
//! the program. The `path` of a model is a folder with transformer.gguf,
//! text_encoder.gguf and vae.safetensors of Z-Image-Turbo. A path that is not
//! absolute is below --models.
//!
//! --processor works without a card. It is there for tests: a small picture
//! takes minutes.
const std = @import("std");
const process = @import("sig_process");
const media = @import("media_protocol");
const stdio = @import("engine_stdio");
const picture = @import("picture");
const png = @import("png_encode");
const bicubic = @import("resize_bicubic");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;

const System = gen.System;
const limits = gen.pipeline;
const max_count = 8;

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
            std.debug.print("image_engine: a line longer than 1 MiB was passed over\n", .{});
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
    maps: [3]Map = undefined,
    map_count: usize = 0,
    memory: ?[]align(4096) u8 = null,
    card: bool = false,
    line: bool = false,

    fn map(self: *Loaded, folder: []const u8, name: []const u8) ![]const u8 {
        var full: [4200]u8 = undefined;
        const path = try std.fmt.bufPrint(&full, "{s}\\{s}", .{ folder, name });
        self.maps[self.map_count] = gen.mapFile(io, path) catch |err| {
            std.debug.print("image_engine: {s}: {t}\n", .{ path, err });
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
    var line: gen.pipeline.Pipeline = undefined;
    var source: [limits.max_pixels * 3]f32 = undefined;
    var mask: [limits.max_pixels]u8 = undefined;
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
    std.debug.print("image_engine: {s}\n", .{Static.card.trouble(&words_)});
}

/// Also tells what went wrong.
fn ready(job: *Job, which: usize) !void {
    if (loaded.which == which) return;
    loaded.drop();
    errdefer loaded.drop();
    const from = now();
    const m = &Static.manifest.models.items[which];
    try say(.{ .loading = .{ .fraction = 0 } });
    const folder = if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else std.fmt.bufPrint(&Static.path, "{s}\\{s}", .{ models_folder, m.path }) catch return job.refuse(.internal, "The folder's name is too long.");
    var files: gen.pipeline.Files = undefined;
    inline for (.{ "text", "transformer", "vae" }, .{ "text_encoder.gguf", "transformer.gguf", "vae.safetensors" }) |field, name| {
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
        std.debug.print("image_engine: {s}\n", .{Static.card.name});
    }
    Static.line.open(files, &pool, if (on_processor) null else &Static.card, loaded.memory orelse &.{}) catch |err| switch (err) {
        error.OutOfMemory => {
            const free = if (on_processor) 0 else (Static.card.memory() catch return job.refuse(.out_of_memory, "There is not enough free memory on the graphics card.")).free;
            return job.refuse(.out_of_memory, std.fmt.bufPrint(&Static.message, "The graphics card has {d:.1} GB of memory free, and this model needs {d:.1} GB. Close what else uses it.", .{ gigabytes(free), gigabytes(Static.line.leastBytes()) }) catch unreachable);
        },
        error.Card => {
            trouble();
            return job.refuse(.device_unavailable, "The graphics card can not be used right now.");
        },
        else => {
            std.debug.print("image_engine: {t}: {s}\n", .{ err, gen.weights.misfit });
            return job.refuse(.model_invalid, "The model's files are damaged or of another kind.");
        },
    };
    loaded.line = true;
    Static.line.d.stop = .{ .context = job, .requested = &Job.stop };
    var told: u64 = now();
    while (try Static.line.load()) {
        if (now() - told < 100 * std.time.ns_per_ms) continue;
        told = now();
        try say(.{ .loading = .{ .fraction = Static.line.loaded() } });
    }
    loaded.which = which;
    try say(.{ .ready = .{ .model = m.id, .load_ms = (now() - from) / std.time.ns_per_ms } });
}

// ── Pictures in ─────────────────────────────────────────────────────────────

const Size = struct { wide: u32, high: u32 };

/// The picture in `path` as RGB of the wanted size: its middle, in the
/// wanted shape. With `like`, the picture must have exactly this size.
fn open(job: *const Job, path: []const u8, comptime what: []const u8, like: ?Size, want: ?Size, out: []u8, cropped: ?*bool) !Size {
    var map = gen.mapFile(io, path) catch return job.refuse(.input_invalid, what ++ " can not be opened.");
    defer map.destroy(io);
    const p = picture.examine(map.memory) catch |err| return switch (err) {
        error.TooLarge => job.refuse(.input_too_large, what ++ " is too large."),
        error.UnsupportedKind => job.refuse(.input_invalid, what ++ " is a PNG or JPEG of a kind this engine can not read."),
        error.UnknownFormat => job.refuse(.input_invalid, what ++ " is not a PNG or JPEG file."),
        else => job.refuse(.input_invalid, what ++ " is damaged."),
    };
    const size: Size = .{ .wide = @intCast(p.width()), .high = @intCast(p.height()) };
    if (like) |l| if (l.wide != size.wide or l.high != size.high) return job.refuse(.input_invalid, what ++ " does not have the size of the picture.");
    const to = want orelse return size;
    // The largest part from the middle with the wanted shape.
    var wide: usize = size.wide;
    var high: usize = size.high;
    if (@as(u64, wide) * to.high > @as(u64, high) * to.wide) {
        wide = @max(1, @as(u64, high) * to.wide / to.high);
    } else high = @max(1, @as(u64, wide) * to.high / to.wide);
    // A pixel or two are not worth a word.
    if (cropped) |c| c.* = size.wide - wide > size.wide / 50 or size.high - high > size.high / 50;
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
    return size;
}

// ── Runs ────────────────────────────────────────────────────────────────────

fn work(job: *Job) !void {
    const r = job.run;
    const which = for (Static.manifest.models.slice(), 0..) |*m, i| {
        if (std.mem.eql(u8, m.id, r.model)) break i;
    } else return job.refuse(.unsupported_option, "This engine has no such model.");
    const m = &Static.manifest.models.items[which];
    if (r.task != .image or !m.can(.image) or !m.does(r.workflow)) return job.refuse(.unsupported_option, "This model can not do this.");
    // Everything that can be wrong with the run first: loading takes time.
    if (std.mem.trim(u8, r.negative, " \r\n\t").len != 0) return job.refuse(.unsupported_option, "This model does not take words for what to leave out.");
    if (r.guidance) |g| if (g != 0) return job.refuse(.unsupported_option, "This model has no guidance setting.");
    if (r.references.n != 0) return job.refuse(.unsupported_option, "This model does not take further pictures.");
    if (r.options.json.len != 0 and !std.mem.eql(u8, r.options.json, "{}")) return job.refuse(.unsupported_option, "This model has no further options.");
    const steps = if (r.steps == 0) limits.usual_steps else r.steps;
    if (steps > limits.max_steps) return job.refuse(.unsupported_option, std.fmt.comptimePrint("This model takes at most {d} steps.", .{limits.max_steps}));
    if (r.count == 0 or r.count > max_count) return job.refuse(.unsupported_option, std.fmt.comptimePrint("This engine makes 1 to {d} pictures at a time.", .{max_count}));
    if (std.mem.trim(u8, r.prompt, " \r\n\t").len == 0 and r.workflow != .transform) return job.refuse(.input_invalid, "There are no words that say what to make.");
    if (r.prompt.len > gen.text.max_prompt / 2) return job.refuse(.input_too_large, "The text is too long for a picture.");
    var size: Size = .{ .wide = if (r.width == 0) 1024 else r.width, .high = if (r.height == 0) 1024 else r.height };
    var strength: f32 = 1;
    if (r.workflow != .create) {
        if (r.source.len == 0) return job.refuse(.input_invalid, "There is no picture to start from.");
        const s = r.strength orelse if (r.workflow == .inpaint) 1 else m.strength;
        if (!(s > 0 and s <= 1)) return job.refuse(.unsupported_option, "The strength lies above 0 and is at most 1.");
        strength = @floatCast(s);
    }
    var before: Size = undefined;
    if (r.workflow == .inpaint) {
        if (r.mask.len == 0) return job.refuse(.input_invalid, "The place to change is not marked.");
        before = try open(job, r.source, "The picture", null, null, &.{}, null);
        _ = try open(job, r.mask, "The mask", before, null, &.{}, null);
        // The nearest size the model can make.
        size = .{ .wide = (before.wide + limits.grid / 2) / limits.grid * limits.grid, .high = (before.high + limits.grid / 2) / limits.grid * limits.grid };
        if (!limits.sizeFits(size.wide, size.high)) return job.refuse(if (@min(size.wide, size.high) < limits.min_side) .input_invalid else .input_too_large, "The picture's size is not one this model can work on. Resize it first.");
    }
    if (!limits.sizeFits(size.wide, size.high)) return job.refuse(.unsupported_option, std.fmt.comptimePrint("This model makes pictures with sides of {d} to {d} pixels in steps of {d}, and at most {d} pixels in all.", .{ limits.min_side, limits.max_side, limits.grid, limits.max_pixels }));
    const count = @as(usize, size.wide) * size.high;
    var cropped = false;
    if (r.workflow != .create) {
        _ = try open(job, r.source, "The picture", null, size, Static.rgba[0 .. count * 3], &cropped);
        for (Static.source[0 .. count * 3], Static.rgba[0 .. count * 3]) |*x, b| x.* = @as(f32, @floatFromInt(b)) / 127.5 - 1;
    }
    if (r.workflow == .inpaint) {
        _ = try open(job, r.mask, "The mask", before, size, Static.rgba[0 .. count * 3], null);
        var any = false;
        for (Static.mask[0..count], 0..) |*x, i| {
            const c = Static.rgba[i * 3 ..][0..3];
            x.* = if (@as(u32, c[0]) + c[1] + c[2] >= 3 * 128) 255 else 0;
            any = any or x.* != 0;
        }
        if (!any) return job.refuse(.input_invalid, "The place to change is not marked.");
    }
    try ready(job, which);
    if (cropped) try say(.{ .note = .{ .id = r.id, .text = "The picture had another shape: its edges were left out." } });
    make(job, size, steps, strength) catch |err| switch (err) {
        error.OutOfMemory => {
            loaded.drop();
            return job.refuse(.out_of_memory, "There is not enough free memory on the graphics card for this size.");
        },
        error.Card => {
            trouble();
            loaded.drop();
            return job.refuse(.device_unavailable, "The graphics card stopped working on this picture.");
        },
        error.WrongModel => {
            std.debug.print("image_engine: {s}\n", .{gen.weights.misfit});
            loaded.drop();
            return job.refuse(.model_invalid, "The model's files are damaged or of another kind.");
        },
        else => return err,
    };
}

fn make(job: *Job, size: Size, steps: u32, strength: f32) !void {
    const r = job.run;
    const line = &Static.line;
    line.d.stop = .{ .context = job, .requested = &Job.stop };
    try job.progress("reading", 0, 0, 1);
    const read_from = now();
    const cut = line.read(r.prompt) catch |err| return switch (err) {
        error.TooLong => job.refuse(.input_too_large, "The text is too long for a picture."),
        error.NotText => job.refuse(.input_invalid, "The text has damaged letters."),
        else => err,
    };
    std.debug.print("image_engine: read {d} tokens in {d} ms\n", .{ line.id_count, (now() - read_from) / std.time.ns_per_ms });
    if (cut) try say(.{ .note = .{ .id = r.id, .text = "The text is longer than the model reads: its end was left out." } });
    var path: [2048]u8 = undefined;
    for (0..r.count) |i| {
        const item: u32 = @intCast(i + 1);
        const seed = r.seed +% i;
        const from = now();
        try line.begin(.{
            .wide = size.wide,
            .high = size.high,
            .steps = steps,
            .seed = seed,
            .source = if (r.workflow == .create) null else &Static.source,
            .strength = strength,
            .mask = if (r.workflow == .inpaint) &Static.mask else null,
        });
        const all = line.steps();
        try job.progress("making", 0, all, item);
        for (0..all) |s| {
            const start = now();
            const before = .{ line.d.waited, line.d.copied };
            try line.step(s);
            const whole = now() - start;
            const card_ns = line.d.waited - before[0];
            const copy_ns = line.d.copied - before[1];
            std.debug.print("image_engine: step {d}: {d} ms; waited for the card {d}, copied {d}, processor {d}\n", .{ s + 1, whole / std.time.ns_per_ms, card_ns / std.time.ns_per_ms, copy_ns / std.time.ns_per_ms, (whole -| card_ns -| copy_ns) / std.time.ns_per_ms });
            try job.progress("making", s + 1, all, item);
            if (r.preview and s + 1 < all) {
                const g = line.glance(s, &Static.rgba);
                const name = std.fmt.bufPrint(&path, "{s}\\preview-{d}-{d:0>2}.png", .{ r.out, item, s + 1 }) catch return job.refuse(.internal, "The folder's name is too long.");
                try save(job, name, g.wide, g.high);
                try say(.{ .preview = .{ .id = r.id, .item = item, .path = name } });
            }
        }
        const made = now();
        job.told_ns = 0;
        try job.progress("decoding", 0, 0, item);
        try line.finish(&Static.rgba);
        const name = std.fmt.bufPrint(&path, "{s}\\{d}.png", .{ r.out, item }) catch return job.refuse(.internal, "The folder's name is too long.");
        try save(job, name, size.wide, size.high);
        std.debug.print("image_engine: {d}x{d}, {d} steps in {d} ms, decoded in {d} ms, at most {d} MB\n", .{ size.wide, size.high, all, (made - from) / std.time.ns_per_ms, (now() - made) / std.time.ns_per_ms, line.d.peak >> 20 });
        try say(.{ .result = .{ .id = r.id, .item = item, .kind = .image, .path = name, .seed = seed } });
    }
}

fn save(job: *const Job, path: []const u8, wide: usize, high: usize) !void {
    const n = try png.encodeRGBA(&Static.rgba, wide, high, &Static.file);
    const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
        std.debug.print("image_engine: {s}: {t}\n", .{ path, err });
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
            std.debug.print("image_engine: a line was not understood: {t}\n", .{err});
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
                std.debug.print("image_engine: {t}\n", .{err});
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
    std.debug.print("image_engine [--manifest FILE] [--models FOLDER] [--threads N] [--processor]\n", .{});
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
        std.debug.print("image_engine: the manifest: {t}\n", .{err});
        try fail(null, .internal, "The engine's description can not be read.");
        return 1;
    };
    const half = @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    try pool.start(@min(if (threads == 0) 8 else threads, half, 16));
    defer pool.stop();
    defer loaded.drop();
    serve() catch |err| {
        // The app is gone: nobody to tell.
        std.debug.print("image_engine: {t}\n", .{err});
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
        std.debug.print("image_engine: {s}\n", .{p});
        return error.BadManifest;
    }
}
