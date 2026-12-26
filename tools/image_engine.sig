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
    how: limits.Keep = .all,
    loras: [limits.max_loras]Map = undefined,
    lora_count: usize = 0,
    /// What the run asked for when they were opened.
    lora_text: [4096]u8 = undefined,
    lora_len: usize = 0,
    guide: ?Map = null,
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
        if (self.guide) |*m| m.destroy(io);
        self.guide = null;
        self.dropLoras();
    }
    /// The model no longer uses them.
    fn dropLoras(self: *Loaded) void {
        for (self.loras[0..self.lora_count]) |*m| m.destroy(io);
        self.lora_count = 0;
        self.lora_len = 0;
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
    /// The picture that is worked on, as it came.
    var whole: [limits.max_pixels * 3]u8 = undefined;
    var whole_mask: [limits.max_pixels]u8 = undefined;
    var far: [limits.max_pixels]u16 = undefined;
    var options: Options = undefined;
    var option_words: [4096]u8 = undefined;
    var lora_words: [16 << 10]u8 = undefined;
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
fn ready(job: *Job, which: usize, how: limits.Keep) !void {
    if (loaded.which == which and loaded.how == how) return;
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
    Static.line.open(files, &pool, if (on_processor) null else &Static.card, loaded.memory orelse &.{}, how) catch |err| switch (err) {
        error.OutOfMemory => {
            const free = if (on_processor) 0 else (Static.card.memory() catch return job.refuse(.out_of_memory, "There is not enough free memory on the graphics card.")).free;
            return job.refuse(.out_of_memory, std.fmt.bufPrint(&Static.message, "The graphics card has {d:.1} GB of memory free, and this model needs {d:.1} GB. Close what else uses it.", .{ gigabytes(free), gigabytes(limits.Pipeline.least_bytes) }) catch unreachable);
        },
        error.Card => {
            trouble();
            return job.refuse(.device_unavailable, "The graphics card can not be used right now.");
        },
        else => return broken(job),
    };
    loaded.line = true;
    Static.line.d.stop = .{ .context = job, .requested = &Job.stop };
    var told: u64 = now();
    while (Static.line.load() catch |err| return if (err == error.WrongModel) broken(job) else err) {
        if (now() - told < 100 * std.time.ns_per_ms) continue;
        told = now();
        try say(.{ .loading = .{ .fraction = Static.line.loaded() } });
    }
    loaded.which = which;
    loaded.how = how;
    try say(.{ .ready = .{ .model = m.id, .load_ms = (now() - from) / std.time.ns_per_ms } });
    if (!on_processor) try say(.{ .note = .{ .id = job.run.id, .text = try whereItIs() } });
}

fn broken(job: *Job) anyerror {
    std.debug.print("image_engine: {s}: {s}\n", .{ gen.weights.file_name, gen.weights.misfit });
    return job.refuse(.model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} is damaged or of another kind. Download it again.", .{gen.weights.file_name}) catch unreachable);
}

/// What was loaded, how, and where it is.
fn whereItIs() ![]const u8 {
    const model = &Static.line.model;
    const all = gen.transformer.blocks;
    const kind = switch (model.blocks[all - 1].qkv.from.kind) {
        .q6_k => "6 bits a weight (Q6_K)",
        .q8_0 => "8 bits a weight (Q8_0)",
        .f32 => "32 bits a weight",
        .f16, .bf16 => "16 bits a weight",
    };
    const taken = gigabytes(Static.line.whole);
    if (model.kept == all) return std.fmt.bufPrint(&Static.message, "Loaded with {s}, all on the graphics card. {d:.1} GB of its memory is set aside.", .{ kind, taken });
    const why = if (loaded.how == .none) "as chosen" else "as the card has too little free memory";
    return std.fmt.bufPrint(&Static.message, "Loaded with {s}. {d} of {d} layers stay on the graphics card, {s}; the others are sent there for each step, which takes longer. {d:.1} GB of its memory is set aside.", .{ kind, model.kept, all, why, taken });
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
            std.fmt.bufPrint(room[used..], "{s}\\loras\\{s}{s}", .{ folder, name, end })) catch return job.refuse(.unsupported_option, "The names of the LoRA files are too long.");
        used += path.len;
        out[count] = .{ .path = path, .strength = strength };
        count += 1;
    }
    return out[0..count];
}

fn folderOf(job: *const Job, m: *const media.Model, room: []u8) ![]const u8 {
    return if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else std.fmt.bufPrint(room, "{s}\\{s}", .{ models_folder, m.path }) catch return job.refuse(.internal, "The folder's name is too long.");
}

/// Opens the control model, which only some runs need.
fn guided(job: *Job, m: *const media.Model) !void {
    if (loaded.guide != null) return;
    const name = "controlnet\\union-lite.safetensors";
    var room: [4200]u8 = undefined;
    var full: [4400]u8 = undefined;
    const path = std.fmt.bufPrint(&full, "{s}\\{s}", .{ try folderOf(job, m, &room), name }) catch return job.refuse(.internal, "The folder's name is too long.");
    loaded.guide = gen.mapFile(io, path) catch |err| {
        std.debug.print("image_engine: {s}: {t}\n", .{ path, err });
        return job.refuse(if (err == error.FileNotFound) .model_missing else .model_invalid, if (err == error.FileNotFound) "The file " ++ name ++ " is missing; pictures to go by need it." else "The file " ++ name ++ " can not be read.");
    };
    errdefer {
        loaded.guide.?.destroy(io);
        loaded.guide = null;
    }
    const from = now();
    Static.line.guided(loaded.guide.?.memory) catch |err| return if (err == error.WrongModel) broken(job) else err;
    std.debug.print("image_engine: the control model was opened in {d} ms\n", .{(now() - from) / std.time.ns_per_ms});
}

/// The LoRA files the run asks for, unless they are in use already.
fn changed(job: *Job, m: *const media.Model) !void {
    const all = Static.options.loras;
    if (std.mem.eql(u8, all, loaded.lora_text[0..loaded.lora_len])) return;
    var folder_buf: [4200]u8 = undefined;
    const folder = try folderOf(job, m, &folder_buf);
    var list: [limits.max_loras]Lora = undefined;
    const loras = try readLoras(job, all, folder, &list, &Static.lora_words);
    const from = now();
    const line = &Static.line;
    var bad: usize = 0;
    line.change(&.{}, &.{}, &bad) catch unreachable;
    loaded.dropLoras();
    // Without them, whatever happens now.
    errdefer {
        line.change(&.{}, &.{}, &bad) catch unreachable;
        loaded.dropLoras();
    }
    var bytes: [limits.max_loras][]const u8 = undefined;
    var strengths: [limits.max_loras]f32 = undefined;
    for (loras, 0..) |l, i| {
        loaded.loras[i] = gen.mapFile(io, l.path) catch |err| {
            std.debug.print("image_engine: {s}: {t}\n", .{ l.path, err });
            return about(job, .input_invalid, l.path, "can not be opened");
        };
        loaded.lora_count += 1;
        bytes[i] = loaded.loras[i].memory;
        strengths[i] = l.strength;
    }
    line.change(bytes[0..loras.len], strengths[0..loras.len], &bad) catch |err| return switch (err) {
        error.OutOfMemory => job.refuse(.out_of_memory, "There is not enough free memory on the graphics card for these LoRA files."),
        error.Damaged => about(job, .input_invalid, loras[bad].path, "is damaged"),
        error.NotForThis => about(job, .input_invalid, loras[bad].path, "holds nothing for this model: it is no LoRA, or one for another model"),
        error.OtherKind => about(job, .input_invalid, loras[bad].path, "is of a kind this engine can not use (LoKr, LoHa, DoRA or a very large one)"),
        else => err,
    };
    while (try line.load()) {}
    if (loras.len != 0) std.debug.print("image_engine: {d} LoRA files in {d} ms, {d} MB, {d} blocks kept\n", .{ loras.len, (now() - from) / std.time.ns_per_ms, (line.whole - line.d.size) >> 20, line.model.kept });
    for (loras, line.model.changes.files[0..loras.len]) |l, *f| if (f.others != 0) {
        try say(.{ .note = .{ .id = job.run.id, .text = try std.fmt.bufPrint(&Static.message, "The LoRA {s} also changes parts this engine leaves as they are ({d} of {d} tensors).", .{ short(l.path), f.others, f.all }) } });
    };
    @memcpy(loaded.lora_text[0..all.len], all);
    loaded.lora_len = all.len;
}
fn short(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    return name[0..@min(name.len, 120)];
}
fn about(job: *Job, code: media.Code, path: []const u8, comptime what: []const u8) anyerror {
    return job.refuse(code, std.fmt.bufPrint(&Static.message, "The LoRA {s} " ++ what ++ ".", .{short(path)}) catch unreachable);
}

// ── Pictures in ─────────────────────────────────────────────────────────────

const Size = struct {
    wide: u32,
    high: u32,

    fn count(s: Size) usize {
        return @as(usize, s.wide) * s.high;
    }
    fn is(s: Size, o: Size) bool {
        return s.wide == o.wide and s.high == o.high;
    }
};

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

/// The manifest's own options.
const Options = struct {
    shift: f64 = 3,
    sampler: []const u8 = "",
    schedule: []const u8 = "",
    variation: f64 = 0,
    variation_seed: f64 = 0,
    /// `create`: made this much larger in a second pass.
    larger: f64 = 1,
    /// How much of the enlarged picture is drawn anew.
    redraw: f64 = 0.4,
    /// `inpaint`: only the marked place, enlarged.
    closer: bool = false,
    /// Files that change the model a little; see readLoras.
    loras: []const u8 = "",
    memory: []const u8 = "",
    /// `reference`: what is taken from the picture, how much it counts and
    /// on which part of the way.
    guide: []const u8 = "",
    guide_strength: f64 = 0.8,
    guide_from: f64 = 0,
    guide_until: f64 = 1,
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
const samplers = [_]struct { []const u8, limits.Sampler }{ .{ "Euler", .euler }, .{ "Euler a", .euler_a }, .{ "DPM++ 2M", .dpm_2m } };
const keeps = [_]struct { []const u8, limits.Keep }{ .{ "Automatic", .all }, .{ "Low", .none } };
const guides = [_]struct { []const u8, gen.outline.Kind }{ .{ "Edges", .edges }, .{ "Lines of a drawing", .drawing }, .{ "Light and dark", .grey }, .{ "Ready made", .as_it_is } };
const spreads = [_]struct { []const u8, gen.schedule.Plan.Spread }{ .{ "Even", .even }, .{ "More at both ends", .ends } };

/// The first is the usual one.
fn choice(list: anytype, name: []const u8) ?@TypeOf(list[0][1]) {
    if (name.len == 0) return list[0][1];
    for (list) |x| if (std.mem.eql(u8, x[0], name)) return x[1];
    return null;
}

const Rect = struct { x: u32, y: u32, wide: u32, high: u32 };

/// What is to be done, after all has been looked at.
const Work = struct {
    /// What the model paints.
    size: Size,
    wish: limits.Wish,
    /// A second pass on an enlarged picture.
    larger: ?Size = null,
    redraw: f32 = 0,
    /// The part of the painted picture that is the result; null: all.
    cut: ?Rect = null,
    /// The part of `Static.whole` that is worked on.
    close: ?Rect = null,
    whole: Size = .{ .wide = 0, .high = 0 },
};

fn work(job: *Job) !void {
    const r = job.run;
    const which = for (Static.manifest.models.slice(), 0..) |*m, i| {
        if (std.mem.eql(u8, m.id, r.model)) break i;
    } else return job.refuse(.unsupported_option, "This engine has no such model.");
    const m = &Static.manifest.models.items[which];
    if (r.task != .image or !m.can(.image) or !m.does(r.workflow)) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.load_only) {
        const o = &Static.options;
        o.* = .{};
        var room: media.Room = .{ .buf = &Static.option_words };
        if (r.options.json.len != 0) media.shape.parse(Options, o, r.options.json, &room) catch return job.refuse(.unsupported_option, "One of the model's own settings can not be read.");
        return ready(job, which, choice(keeps, o.memory) orelse return job.refuse(.unsupported_option, "The model has no such way to use the memory."));
    }
    // Everything that can be wrong with the run first: loading takes time.
    if (std.mem.trim(u8, r.negative, " \r\n\t").len != 0) return job.refuse(.unsupported_option, "This model does not take words for what to leave out.");
    if (r.guidance) |g| if (g != 0) return job.refuse(.unsupported_option, "This model has no guidance setting.");
    const guided_by: usize = if (r.workflow == .reference) 1 else 0;
    if (r.references.n > guided_by) return job.refuse(.unsupported_option, if (guided_by == 1) "This model takes one picture to go by." else "This model does not take further pictures.");
    if (r.references.n < guided_by) return job.refuse(.input_invalid, "There is no picture to go by.");
    const o = &Static.options;
    o.* = .{};
    if (r.options.json.len != 0) {
        var room: media.Room = .{ .buf = &Static.option_words };
        media.shape.parse(Options, o, r.options.json, &room) catch return job.refuse(.unsupported_option, "One of the model's own settings can not be read.");
        if (!known(r.options.json)) return job.refuse(.unsupported_option, "This model does not have one of the settings that were sent.");
    }
    var wish: limits.Wish = .{ .wide = 0, .high = 0, .variation_seed = 0 };
    if (!(o.shift >= 1 and o.shift <= 12)) return job.refuse(.unsupported_option, "The shift lies between 1 and 12.");
    if (!(o.variation >= 0 and o.variation <= 1)) return job.refuse(.unsupported_option, "The variation lies between 0 and 1.");
    if (!(o.variation_seed >= 0 and o.variation_seed <= 0x1p53)) return job.refuse(.unsupported_option, "The variation's seed is a whole number.");
    if (!(o.larger >= 1 and o.larger <= 4)) return job.refuse(.unsupported_option, "The picture can be made 1 to 4 times as large.");
    if (!(o.redraw > 0 and o.redraw <= 1)) return job.refuse(.unsupported_option, "How much is drawn anew lies above 0 and is at most 1.");
    if (o.larger != 1 and r.workflow != .create) return job.refuse(.unsupported_option, "The second pass that makes a picture larger is only for new pictures.");
    if (o.closer and r.workflow != .inpaint) return job.refuse(.unsupported_option, "Working on the marked place alone needs a marked place.");
    if (!(o.guide_strength >= 0 and o.guide_strength <= 2)) return job.refuse(.unsupported_option, "The picture to go by counts 0 to 2.");
    if (!(o.guide_from >= 0 and o.guide_from < o.guide_until and o.guide_until <= 1)) return job.refuse(.unsupported_option, "The part of the way on which the picture counts lies between 0 and 1, and its end after its beginning.");
    const outline = choice(guides, o.guide) orelse return job.refuse(.unsupported_option, "The model has no such way to go by a picture.");
    wish.variation = @floatCast(o.variation);
    wish.variation_seed = @intFromFloat(o.variation_seed);
    wish.sampler = choice(samplers, o.sampler) orelse return job.refuse(.unsupported_option, "The model has no such sampler.");
    const how = choice(keeps, o.memory) orelse return job.refuse(.unsupported_option, "The model has no such way to use the memory.");
    wish.plan = .{ .steps = if (r.steps == 0) limits.usual_steps else r.steps, .shift = @floatCast(o.shift), .spread = choice(spreads, o.schedule) orelse return job.refuse(.unsupported_option, "The model has no such schedule.") };
    if (wish.plan.steps > limits.max_steps) return job.refuse(.unsupported_option, std.fmt.comptimePrint("This model takes at most {d} steps.", .{limits.max_steps}));
    if (r.count == 0 or r.count > max_count) return job.refuse(.unsupported_option, std.fmt.comptimePrint("This engine makes 1 to {d} pictures at a time.", .{max_count}));
    if (std.mem.trim(u8, r.prompt, " \r\n\t").len == 0 and (r.workflow == .create or r.workflow == .inpaint or r.workflow == .reference)) return job.refuse(.input_invalid, "There are no words that say what to make.");
    if (r.prompt.len > gen.text.max_prompt / 2) return job.refuse(.input_too_large, "The text is too long for a picture.");
    if (r.workflow != .create and r.workflow != .reference) {
        if (r.source.len == 0) return job.refuse(.input_invalid, "There is no picture to start from.");
        const s = r.strength orelse if (r.workflow == .transform) m.strength else 1;
        if (!(s > 0 and s <= 1)) return job.refuse(.unsupported_option, "The strength lies above 0 and is at most 1.");
        wish.strength = @floatCast(s);
        wish.source = &Static.source;
    }
    if (r.workflow == .inpaint and r.mask.len == 0) return job.refuse(.input_invalid, "The place to change is not marked.");
    var cropped = false;
    var todo: Work = .{ .size = .{ .wide = if (r.width == 0) 1024 else r.width, .high = if (r.height == 0) 1024 else r.height }, .wish = wish, .redraw = @floatCast(o.redraw) };
    switch (r.workflow) {
        .create, .transform, .reference => {
            const most = @min(limits.max_pixels, if (m.max_pixels == 0) limits.usual_pixels else m.max_pixels);
            if (!limits.sizeFits(todo.size.wide, todo.size.high) or todo.size.count() > most) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "This model makes pictures with sides of {d} to {d} pixels in steps of {d}, and at most {d} pixels in all.", .{ limits.min_side, limits.max_side, limits.grid, most }) catch unreachable);
            if (r.workflow == .create and o.larger > 1) {
                todo.larger = try enlarged(job, todo.size, o.larger);
            }
            if (r.workflow == .transform) {
                _ = try open(job, r.source, "The picture", null, todo.size, Static.rgba[0 .. todo.size.count() * 3], &cropped);
                floats(Static.rgba[0 .. todo.size.count() * 3], &Static.source);
            }
            if (r.workflow == .reference) {
                const rgb = Static.rgba[0 .. todo.size.count() * 3];
                _ = try open(job, r.references.items[0], "The picture to go by", null, todo.size, rgb, &cropped);
                gen.outline.make(outline, rgb, todo.size.wide, &Static.source);
                floats(rgb, &Static.source);
                if (o.guide_strength != 0) todo.wish.guide = .{ .pixels = Static.source[0..rgb.len], .strength = @floatCast(o.guide_strength), .from = @floatCast(o.guide_from), .until = @floatCast(o.guide_until) };
            }
        },
        .upscale => {
            const from = try open(job, r.source, "The picture", null, null, &.{}, null);
            const s = r.scale orelse 2;
            if (!(s >= 1 and s <= 8)) return job.refuse(.unsupported_option, "A picture can be made 1 to 8 times as large.");
            todo.size = try enlarged(job, from, s);
            // Its whole, so its shape may give way by some pixels.
            _ = try open(job, r.source, "The picture", null, todo.size, Static.rgba[0 .. todo.size.count() * 3], null);
            floats(Static.rgba[0 .. todo.size.count() * 3], &Static.source);
            todo.wish.first = redrawn(todo.redraw);
            todo.wish.parts = true;
            todo.wish.light = true;
        },
        .inpaint, .extend => {
            const own = try open(job, r.source, "The picture", null, null, &.{}, null);
            if (own.count() > limits.max_pixels or own.wide > 1 << 14 or own.high > 1 << 14) return job.refuse(.input_too_large, "The picture is larger than this model can work on. Make it smaller first.");
            todo.whole = own;
            _ = try open(job, r.source, "The picture", null, own, Static.whole[0 .. own.count() * 3], null);
            if (r.workflow == .extend) try extension(job, &todo) else try marked(job, &todo, o.closer);
            todo.wish.mask = &Static.mask;
        },
        else => unreachable,
    }
    todo.wish.wide = todo.size.wide;
    todo.wish.high = todo.size.high;
    // A mistake in the list is told before anything is loaded.
    var loras: [limits.max_loras]Lora = undefined;
    _ = try readLoras(job, Static.options.loras, "", &loras, &Static.lora_words);
    try ready(job, which, how);
    try changed(job, m);
    if (todo.wish.guide) |g| {
        try guided(job, m);
        // What was found in the picture, to look at while the first step runs.
        if (r.preview and outline != .as_it_is) {
            for (0..todo.size.count()) |i| {
                for (0..3) |c| Static.rgba[i * 4 + c] = @intFromFloat(@round((g.pixels[i * 3 + c] + 1) * 127.5));
                Static.rgba[i * 4 + 3] = 255;
            }
            var path: [2048]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{s}\\preview-guide.png", .{r.out}) catch return job.refuse(.internal, "The folder's name is too long.");
            try save(job, name, todo.size.wide, todo.size.high);
            try say(.{ .preview = .{ .id = r.id, .item = 1, .path = name } });
        }
    }
    if (cropped) try say(.{ .note = .{ .id = r.id, .text = "The picture had another shape: its edges were left out." } });
    make(job, &todo) catch |err| switch (err) {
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
            const told = broken(job);
            loaded.drop();
            return told;
        },
        else => return err,
    };
}

fn floats(from: []const u8, to: []f32) void {
    for (from, to[0..from.len]) |b, *x| x.* = @as(f32, @floatFromInt(b)) / 127.5 - 1;
}
fn onGrid(x: u32) u32 {
    return @max(limits.min_side, (x + limits.grid - 1) / limits.grid * limits.grid);
}
/// Noise that hides what an enlarged picture lacks, by how much of it is to
/// be drawn anew.
fn redrawn(share: f32) f32 {
    return 0.25 + 0.7 * share;
}

fn enlarged(job: *Job, from: Size, times: f64) !Size {
    var to: [2]f64 = undefined;
    for (&to, [_]u32{ from.wide, from.high }) |*x, side| x.* = @round(@as(f64, @floatFromInt(side)) * times / limits.grid) * limits.grid;
    if (to[0] > limits.max_side or to[1] > limits.max_side) return job.refuse(.input_too_large, std.fmt.bufPrint(&Static.message, "The result would have {d:.0} x {d:.0} pixels, and this model makes at most {d} on a side. Choose a smaller factor.", .{ to[0], to[1], limits.max_side }) catch unreachable);
    if (to[0] < limits.min_side or to[1] < limits.min_side) return job.refuse(.input_invalid, std.fmt.comptimePrint("The result would be too small for this model: it needs at least {d} pixels on a side.", .{limits.min_side}));
    return .{ .wide = @intFromFloat(to[0]), .high = @intFromFloat(to[1]) };
}

/// The picture with room around it, and what is new marked as to be changed.
fn extension(job: *Job, todo: *Work) !void {
    const r = job.run;
    const own = todo.whole;
    inline for (.{ r.left, r.top, r.right, r.bottom }) |x| if (x > limits.max_side) return job.refuse(.input_too_large, "The result would be larger than this model can make.");
    if (r.left + r.top + r.right + r.bottom == 0) return job.refuse(.input_invalid, "There is no side to extend.");
    const end: Size = .{ .wide = own.wide + r.left + r.right, .high = own.high + r.top + r.bottom };
    todo.size = .{ .wide = onGrid(end.wide), .high = onGrid(end.high) };
    if (!limits.sizeFits(todo.size.wide, todo.size.high) or todo.size.count() > limits.usual_pixels) return job.refuse(.input_too_large, "The result would be larger than this model can make.");
    todo.cut = .{ .x = 0, .y = 0, .wide = end.wide, .high = end.high };
    for (0..todo.size.high) |y| for (0..todo.size.wide) |x| {
        const inside = x >= r.left and x < r.left + own.wide and y >= r.top and y < r.top + own.high;
        const i = y * todo.size.wide + x;
        Static.mask[i] = if (inside or x >= end.wide or y >= end.high) 0 else 255;
        const from = (@min(y -| r.top, own.high - 1) * @as(usize, own.wide) + @min(x -| r.left, own.wide - 1)) * 3;
        floats(Static.whole[from..][0..3], Static.source[i * 3 ..][0..3]);
    };
}

fn marked(job: *Job, todo: *Work, closer: bool) !void {
    const own = todo.whole;
    _ = try open(job, job.run.mask, "The mask", own, own, Static.rgba[0 .. own.count() * 3], null);
    var low: [2]u32 = .{ own.wide, own.high };
    var high: [2]u32 = .{ 0, 0 };
    for (0..own.high) |y| for (0..own.wide) |x| {
        const c = Static.rgba[(y * own.wide + x) * 3 ..][0..3];
        const on = @as(u32, c[0]) + c[1] + c[2] >= 3 * 128;
        Static.whole_mask[y * own.wide + x] = if (on) 255 else 0;
        if (on) for ([_]usize{ x, y }, 0..) |v, k| {
            low[k] = @min(low[k], @as(u32, @intCast(v)));
            high[k] = @max(high[k], @as(u32, @intCast(v)) + 1);
        };
    };
    if (high[0] == 0) return job.refuse(.input_invalid, "The place to change is not marked.");
    if (closer) enlarge: {
        // The place and as much around it as shows where it belongs.
        const around = @max(64, @max(high[0] - low[0], high[1] - low[1]));
        const x = low[0] -| around;
        const y = low[1] -| around;
        const box: Rect = .{ .x = x, .y = y, .wide = @min(own.wide, high[0] + around) - x, .high = @min(own.high, high[1] + around) - y };
        const grown = std.math.clamp(@sqrt(1024 * 1024 / (@as(f64, @floatFromInt(box.wide)) * @as(f64, @floatFromInt(box.high)))), 1, 4);
        // A large place gains nothing, and all of the picture tells more.
        if (grown < 1.5 and own.count() <= limits.usual_pixels) break :enlarge;
        var side: [2]u32 = undefined;
        for (&side, [_]u32{ box.wide, box.high }) |*to, from| to.* = @intFromFloat(std.math.clamp(@round(@as(f64, @floatFromInt(from)) * grown / limits.grid) * limits.grid, limits.min_side, limits.max_side));
        todo.size = .{ .wide = side[0], .high = side[1] };
        todo.close = box;
        // The soft edge is as wide in the picture as without.
        todo.wish.join.soft = @intFromFloat(@round(@as(f64, @floatFromInt(todo.wish.join.soft)) * grown));
        const n = @as(usize, box.wide) * box.high;
        for (0..box.high) |v| @memcpy(Static.rgba[v * box.wide * 3 ..][0 .. box.wide * 3], Static.whole[((box.y + v) * own.wide + box.x) * 3 ..][0 .. box.wide * 3]);
        const big = Static.file[0 .. todo.size.count() * 3];
        try scale(job, Static.rgba[0 .. n * 3], .{ .wide = box.wide, .high = box.high }, big, todo.size);
        floats(big, &Static.source);
        for (0..todo.size.high) |v| for (0..todo.size.wide) |u| {
            Static.mask[v * todo.size.wide + u] = Static.whole_mask[(box.y + v * box.high / todo.size.high) * own.wide + box.x + u * box.wide / todo.size.wide];
        };
        return;
    }
    todo.size = .{ .wide = onGrid(own.wide), .high = onGrid(own.high) };
    if (!limits.sizeFits(todo.size.wide, todo.size.high) or todo.size.count() > limits.usual_pixels) return job.refuse(.input_too_large, "The picture is larger than this model can work on as a whole. Make it smaller first, or work on the marked place alone.");
    todo.cut = .{ .x = 0, .y = 0, .wide = own.wide, .high = own.high };
    for (0..todo.size.high) |y| for (0..todo.size.wide) |x| {
        const from = @min(y, own.high - 1) * @as(usize, own.wide) + @min(x, own.wide - 1);
        const i = y * todo.size.wide + x;
        floats(Static.whole[from * 3 ..][0..3], Static.source[i * 3 ..][0..3]);
        Static.mask[i] = if (x < own.wide and y < own.high) Static.whole_mask[from] else 0;
    };
}

fn scale(job: *const Job, in: []const u8, from: Size, out: []u8, to: Size) !void {
    if (from.is(to)) return @memcpy(out, in);
    const memory = System.take(bicubic.workBytes(from.wide, from.high, to.wide, to.high)) catch return job.refuse(.out_of_memory, "There is not enough memory to change the size of the picture.");
    defer System.give(memory);
    try bicubic.resize(in, from.wide, from.high, out, to.wide, to.high, @alignCast(memory));
}

/// The colours of RGBA pixels, moved together at the front.
fn threes(count: usize) []u8 {
    for (0..count) |i| Static.rgba[i * 3 ..][0..3].* = Static.rgba[i * 4 ..][0..3].*;
    return Static.rgba[0 .. count * 3];
}

fn make(job: *Job, todo: *const Work) !void {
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
    for (0..r.count) |i| {
        const item: u32 = @intCast(i + 1);
        var wish = todo.wish;
        wish.seed = r.seed +% i;
        var drawn: Drawn = .{ .item = item };
        if (todo.larger) |_| {
            var room: [gen.schedule.max_steps + 1]f32 = undefined;
            drawn.all = wish.plan.from(redrawn(todo.redraw), &room).len - 1;
        }
        try draw(job, wish, &drawn);
        var size = todo.size;
        if (todo.larger) |to| {
            const big = Static.file[0 .. to.count() * 3];
            try scale(job, threes(size.count()), size, big, to);
            floats(big, &Static.source);
            wish.wide = to.wide;
            wish.high = to.high;
            wish.source = &Static.source;
            wish.first = redrawn(todo.redraw);
            wish.parts = true;
            wish.light = true;
            drawn.all = 0;
            try draw(job, wish, &drawn);
            size = to;
        }
        if (todo.cut) |c| {
            for (0..c.high) |y| std.mem.copyForwards(u8, Static.rgba[y * c.wide * 4 ..][0 .. c.wide * 4], Static.rgba[((c.y + y) * size.wide + c.x) * 4 ..][0 .. c.wide * 4]);
            size = .{ .wide = c.wide, .high = c.high };
        }
        if (todo.close) |box| {
            try putBack(job, todo, box);
            size = todo.whole;
        }
        var path: [2048]u8 = undefined;
        const name = std.fmt.bufPrint(&path, "{s}\\{d}.png", .{ r.out, item }) catch return job.refuse(.internal, "The folder's name is too long.");
        try save(job, name, size.wide, size.high);
        try say(.{ .result = .{ .id = r.id, .item = item, .kind = .image, .path = name, .seed = wish.seed } });
    }
}

/// The place that was worked on enlarged, back in the picture. It goes over
/// into what was there within the soft edge.
fn putBack(job: *const Job, todo: *const Work, box: Rect) !void {
    const own = todo.whole;
    const small = Static.file[0 .. @as(usize, box.wide) * box.high * 3];
    try scale(job, threes(todo.size.count()), todo.size, small, .{ .wide = box.wide, .high = box.high });
    const far = Static.far[0..own.count()];
    for (far, Static.whole_mask[0..own.count()]) |*f, x| f.* = if (x != 0) 0 else 60000;
    limits.distances(far, own.wide);
    const edge = @as(f32, @floatFromInt(todo.wish.join.soft * gen.vae.factor * box.wide)) / @as(f32, @floatFromInt(todo.size.wide));
    for (0..own.high) |y| for (0..own.wide) |x| {
        const i = y * own.wide + x;
        var c = Static.whole[i * 3 ..][0..3].*;
        const share = 1 - limits.smooth(@as(f32, @floatFromInt(far[i])) / 3 / edge);
        if (share > 0 and x >= box.x and x < box.x + box.wide and y >= box.y and y < box.y + box.high) {
            for (&c, small[((y - box.y) * box.wide + x - box.x) * 3 ..][0..3]) |*was, new| was.* = @intFromFloat(@round(@as(f32, @floatFromInt(was.*)) * (1 - share) + @as(f32, @floatFromInt(new)) * share));
        }
        Static.rgba[i * 4 ..][0..4].* = .{ c[0], c[1], c[2], 255 };
    };
}

const Drawn = struct {
    item: u32,
    /// Steps done, and how many follow after this pass.
    done: usize = 0,
    all: usize = 0,
};

/// One pass of the model; the picture is in `Static.rgba`.
fn draw(job: *Job, wish: limits.Wish, drawn: *Drawn) !void {
    const r = job.run;
    const line = &Static.line;
    const item = drawn.item;
    const from = now();
    // A large picture takes a moment to read.
    if (drawn.done == 0) try job.progress("making", 0, 0, item);
    try line.begin(wish);
    const own = line.steps();
    const all = drawn.done + own + drawn.all;
    var path: [2048]u8 = undefined;
    for (0..own) |s| {
        const start = now();
        const before = .{ line.d.waited, line.d.copied };
        try line.step(s);
        drawn.done += 1;
        const whole = now() - start;
        const card_ns = line.d.waited - before[0];
        const copy_ns = line.d.copied - before[1];
        std.debug.print("image_engine: step {d}: {d} ms; waited for the card {d}, copied {d}, processor {d}\n", .{ drawn.done, whole / std.time.ns_per_ms, card_ns / std.time.ns_per_ms, copy_ns / std.time.ns_per_ms, (whole -| card_ns -| copy_ns) / std.time.ns_per_ms });
        try job.progress("making", drawn.done, all, item);
        if (r.preview and drawn.done < all) {
            const g = line.glance(&Static.rgba);
            const name = std.fmt.bufPrint(&path, "{s}\\preview-{d}-{d:0>2}.png", .{ r.out, item, drawn.done }) catch return job.refuse(.internal, "The folder's name is too long.");
            try save(job, name, g.wide, g.high);
            try say(.{ .preview = .{ .id = r.id, .item = item, .path = name } });
        }
    }
    const made = now();
    job.told_ns = 0;
    try job.progress(if (drawn.all == 0) "decoding" else "enlarging", 0, 0, item);
    try line.finish(&Static.rgba);
    std.debug.print("image_engine: {d}x{d}, {d} steps in {d} ms, decoded in {d} ms, at most {d} MB\n", .{ wish.wide, wish.high, own, (made - from) / std.time.ns_per_ms, (now() - made) / std.time.ns_per_ms, line.d.peak >> 20 });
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
