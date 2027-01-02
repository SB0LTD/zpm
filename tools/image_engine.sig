//! Pictures from words on an NVIDIA card, as a child process: the protocol of
//! src/core/media_protocol.sig on standard input and output, logs on
//! standard error.
//!
//!   image_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]
//!
//! What it offers stands in its manifest, "image_engine.media.json" beside
//! the program. The `path` of a model is a folder with transformer.gguf,
//! text_encoder.gguf and vae.safetensors of Z-Image-Turbo. That of a model
//! whose id begins with "sdxl" is one with Stable Diffusion XL in its one
//! file, sd_xl_base_1.0_0.9vae.safetensors, and tokenizer/merges.txt. A run may
//! name other files: of 16 or 32 bits a weight, INT8 with a scale for each row
//! or FP8 (E4M3), and for Z-Image also Q6_K and Q8_0. A path
//! that is not absolute is below --models.
//!
//! Two further models look at a picture and are read anew for each run, on
//! the processor, while the picture model stays loaded: BiRefNet cuts out
//! what is in front (`cutout`), CLIPSeg makes a mask from words (`mask`).
//! Their folders hold model.safetensors, and CLIPSeg's merges.txt too.
//!
//! --card takes another card than the first, counted from 0.
//!
//! --processor works without a card. Z-Image's matrices are multiplied as the
//! file stores them, and main memory is taken as the size needs it. A picture
//! takes many times as long as on a card; how long is told after its first step.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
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
const sd = gen.sdxl;
const max_count = 8;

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

/// The kinds of picture models there are.
const Family = enum { zimage, sdxl };
/// Of the model of this run.
var family: Family = .zimage;
fn familyOf(m: *const media.Model) Family {
    return if (std.mem.startsWith(u8, m.id, "sdxl")) .sdxl else .zimage;
}
/// Width and height are multiples of this.
fn grid() u32 {
    return switch (family) {
        .zimage => limits.grid,
        .sdxl => sd.pipeline.grid,
    };
}
/// The most pixels the model does well.
fn usualPixels() usize {
    return switch (family) {
        .zimage => limits.usual_pixels,
        .sdxl => sd.pipeline.usual_pixels,
    };
}
fn fits(s: Size) bool {
    return switch (family) {
        .zimage => limits.sizeFits(s.wide, s.high),
        .sdxl => sd.pipeline.sizeFits(s.wide, s.high),
    };
}

/// The model that is loaded, of whichever kind: both have the same calls.
const Line = union(Family) {
    zimage: *limits.Pipeline,
    sdxl: *sd.pipeline.Pipeline,

    const Lora = struct { used: u32, others: u32, all: u32, strength: f32, trigger: []const u8 };

    fn device(l: Line) *gen.device.Device {
        return switch (l) {
            inline else => |p| &p.d,
        };
    }
    fn whole(l: Line) u64 {
        return switch (l) {
            inline else => |p| p.whole,
        };
    }
    fn needed(l: Line) u64 {
        return switch (l) {
            inline else => |p| p.needed,
        };
    }
    fn holds(l: Line, size: [2]u32) bool {
        return switch (l) {
            inline else => |p| p.holds(size),
        };
    }
    fn guided(l: Line, bytes: []const u8) gen.nn.Error!void {
        return switch (l) {
            inline else => |p| p.guided(bytes),
        };
    }
    fn close(l: Line) void {
        switch (l) {
            inline else => |p| p.close(),
        }
    }
    fn load(l: Line) gen.nn.Error!bool {
        return switch (l) {
            inline else => |p| p.load(),
        };
    }
    fn part(l: Line) f32 {
        return switch (l) {
            inline else => |p| p.loaded(),
        };
    }
    fn change(l: Line, files: []const []const u8, beside: []const []const u8, strengths: []const f32, bad: *usize) gen.lora.Error!void {
        return switch (l) {
            inline else => |p| p.change(files, beside, strengths, bad),
        };
    }
    /// One of the files that `change` was given.
    fn lora(l: Line, i: usize) Line.Lora {
        return switch (l) {
            .zimage => |p| of(&p.model.changes, i),
            .sdxl => |p| of(&p.net.changes, i),
        };
    }
    fn of(set: anytype, i: usize) Line.Lora {
        const f = &set.files[i];
        return .{ .used = f.used, .others = f.others, .all = f.all, .strength = set.strengths[i], .trigger = f.facts.trigger() };
    }
    /// True: its end was left out.
    fn read(l: Line, text: []const u8, left: bool) (gen.nn.Error || error{ TooLong, NotText })!bool {
        return switch (l) {
            .zimage => |p| if (left) p.readLeft(text) else p.read(text),
            .sdxl => |p| if (left) p.readLeft(text, reading()) else p.read(text, reading()),
        };
    }
    fn begin(l: Line, wish: limits.Wish) gen.nn.Error!void {
        return switch (l) {
            inline else => |p| p.begin(wish),
        };
    }
    fn steps(l: Line) usize {
        return switch (l) {
            inline else => |p| p.steps(),
        };
    }
    fn step(l: Line, i: usize) gen.nn.Error!void {
        return switch (l) {
            inline else => |p| p.step(i),
        };
    }
    fn finish(l: Line, out: []u8) gen.nn.Error!void {
        return switch (l) {
            inline else => |p| p.finish(out),
        };
    }
    fn glance(l: Line, out: []u8) Size {
        switch (l) {
            inline else => |p| {
                const g = p.glance(out);
                return .{ .wide = @intCast(g.wide), .high = @intCast(g.high) };
            },
        }
    }
};
fn current() Line {
    return switch (loaded.family) {
        .zimage => .{ .zimage = &Static.line },
        .sdxl => .{ .sdxl = &Static.xl },
    };
}
/// How the text encoders of the second kind take a prompt.
fn reading() sd.pipeline.Reading {
    const o = &Static.options;
    return .{ .brackets = o.prompt_weights, .skip = @intFromFloat(o.clip_skip), .taught = Static.taught[0..loaded.taught_count] };
}

/// Stable Diffusion XL as it is published.
const whole_xl = "sd_xl_base_1.0_0.9vae.safetensors";

/// The model's three files: names in its folder, or whole paths. One of the
/// second kind has two, the list of its words as `text`.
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
        if (family == .sdxl) {
            try set(&n.transformer, job, o.transformer_file, whole_xl);
            try set(&n.text, job, "", "tokenizer" ++ sep ++ "merges.txt");
            return n;
        }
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

const Loaded = struct {
    /// Position in the manifest.
    which: ?usize = null,
    family: Family = .zimage,
    how: limits.Keep = .all,
    beyond: bool = false,
    /// Of the files' names; see `Names`.
    files: u64 = 0,
    load_ms: u64 = 0,
    names: Names = .{},
    loras: [limits.max_loras]Map = undefined,
    lora_count: usize = 0,
    /// What the run asked for when they were opened.
    lora_text: [4096]u8 = undefined,
    lora_len: usize = 0,
    lora_names: [limits.max_loras]Names.Text = undefined,
    guide: ?Map = null,
    maps: [3]Map = undefined,
    map_count: usize = 0,
    /// Files of textual inversion that a run uses.
    taught: [sd.words.max_files]Map = undefined,
    taught_count: usize = 0,
    /// For the text encoders of the second kind.
    words: ?[]align(4096) u8 = null,
    card: bool = false,
    line: bool = false,
    /// The picture model of the second kind comes from a file of its own, the
    /// rest from the usual one.
    apart: bool = false,

    fn map(self: *Loaded, folder: []const u8, name: []const u8) ![]const u8 {
        var full: [4200]u8 = undefined;
        const path = if (std.fs.path.isAbsolute(name)) name else try std.fmt.bufPrint(&full, "{s}" ++ sep ++ "{s}", .{ folder, name });
        self.maps[self.map_count] = gen.mapFile(io, path) catch |err| {
            std.debug.print("image_engine: {s}: {t}\n", .{ path, err });
            return if (err == error.FileNotFound) error.Missing else error.Unreadable;
        };
        self.map_count += 1;
        return self.maps[self.map_count - 1].memory;
    }
    fn drop(self: *Loaded) void {
        self.which = null;
        self.apart = false;
        if (self.line) current().close();
        self.line = false;
        if (self.card) Static.card.close();
        self.card = false;
        if (self.words) |m| System.give(m);
        self.words = null;
        self.dropTaught();
        for (self.maps[0..self.map_count]) |*m| m.destroy(io);
        self.map_count = 0;
        if (self.guide) |*m| m.destroy(io);
        self.guide = null;
        self.dropLoras();
    }
    fn dropTaught(self: *Loaded) void {
        for (self.taught[0..self.taught_count]) |*m| m.destroy(io);
        self.taught_count = 0;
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
    /// The same for the second kind; only one of them is loaded.
    var xl: sd.pipeline.Pipeline = undefined;
    var taught: [sd.words.max_files]sd.words.Taught = undefined;
    var taught_names: [sd.words.max_files]Names.Text = undefined;
    var source: [limits.max_pixels * 3]f32 = undefined;
    var mask: [limits.max_pixels]u8 = undefined;
    /// The picture that is worked on, as it came.
    var whole: [limits.max_pixels * 3]u8 = undefined;
    var whole_mask: [limits.max_pixels]u8 = undefined;
    var far: [limits.max_pixels]u16 = undefined;
    var options: Options = undefined;
    var option_words: [8192]u8 = undefined;
    var lora_words: [16 << 10]u8 = undefined;
    /// Settings beside LoRA files.
    var beside: [256 << 10]u8 = undefined;
    /// The names in a file of a model that looks; see `look`.
    var looks: gen.plain.File = .{};
    /// Finds faces; its names lie in its file.
    var net: gen.faces.Net = undefined;
    var net_bytes: [2 << 20]u8 = undefined;
    var net_ready = false;
    /// For `Options.step_cache`, while a run lasts.
    var cache: ?[]align(4096) u8 = null;
    const no_memory: gen.device.Card.Memory = .{ .free = 0, .total = 0 };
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

/// How the model is to be loaded.
const Load = struct {
    how: limits.Keep,
    names: Names,
    beyond: bool,
    /// Of the first picture.
    size: ?[2]u32 = null,

    fn of(job: *const Job) !Load {
        const o = &Static.options;
        return .{
            .how = choice(keeps, o.memory) orelse return job.refuse(.unsupported_option, "The model has no such way to use the memory."),
            .names = try .of(job, o),
            .beyond = o.anyway,
        };
    }
};

/// Also tells what went wrong.
fn ready(job: *Job, which: usize, load: *const Load) !void {
    const how = load.how;
    const sum = load.names.sum();
    if (loaded.which == which and loaded.how == how and loaded.beyond == load.beyond and loaded.files == sum and (load.size == null or current().holds(load.size.?))) return;
    loaded.drop();
    errdefer loaded.drop();
    const from = now();
    const m = &Static.manifest.models.items[which];
    try say(.{ .loading = .{ .fraction = 0 } });
    const folder = if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else std.fmt.bufPrint(&Static.path, "{s}" ++ sep ++ "{s}", .{ models_folder, m.path }) catch return job.refuse(.internal, "The folder's name is too long.");
    var files: gen.pipeline.Files = .{ .text = undefined, .transformer = undefined, .vae = undefined, .guided = m.max_guidance != 0, .size = load.size, .beyond = load.beyond };
    loaded.names = load.names;
    loaded.family = family;
    inline for (.{ "text", "transformer", "vae" }) |field| if (@field(loaded.names, field).len != 0) {
        const name = @field(loaded.names, field).get();
        @field(files, field) = loaded.map(folder, name) catch |err| return job.refuse(if (err == error.Missing) .model_missing else .model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} {s}.", .{ tail(name), if (err == error.Missing) "is missing" else "can not be read" }) catch unreachable);
    };
    var others: ?[]const u8 = null;
    if (family == .sdxl) {
        gen.weights.file_name = "the model's file";
        loaded.apart = sd.files.alone(files.transformer) catch return broken(job);
        if (loaded.apart) others = loaded.map(folder, whole_xl) catch |err| return job.refuse(if (err == error.Missing) .model_missing else .model_invalid, std.fmt.bufPrint(&Static.message, "The file {s} has the picture model alone. The text encoders and the picture coder come from {s} in the model's folder, which {s}.", .{ tail(loaded.names.transformer.get()), whole_xl, if (err == error.Missing) "is missing" else "can not be read" }) catch unreachable);
    }
    if (family == .sdxl) loaded.words = System.take(sd.pipeline.text_bytes) catch return job.refuse(.out_of_memory, "There is not enough memory.");
    if (!on_processor) {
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
        std.debug.print("image_engine: {s}\n", .{Static.card.name});
    }
    const card = if (on_processor) null else &Static.card;
    const line = current();
    (switch (line) {
        .zimage => |p| p.open(files, &pool, card, &.{}, how),
        // (its large tables are those of the other kind, which is not loaded)
        .sdxl => |p| p.open(.{ .model = files.transformer, .others = others, .merges = files.text, .size = load.size, .beyond = load.beyond }, &pool, card, &.{}, .{ .text = loaded.words.?, .pixels = &Static.line.pixels, .far = &Static.line.far }, how),
    }) catch |err| switch (err) {
        error.OutOfMemory => {
            return tooLittle(job);
        },
        error.Card => {
            trouble();
            return job.refuse(.device_unavailable, "The graphics card can not be used right now.");
        },
        else => return broken(job),
    };
    loaded.line = true;
    line.device().stop = .{ .context = job, .requested = &Job.stop };
    var told: u64 = now();
    while (line.load() catch |err| return if (err == error.WrongModel) broken(job) else err) {
        if (now() - told < 100 * std.time.ns_per_ms) continue;
        told = now();
        try say(.{ .loading = .{ .fraction = line.part() } });
    }
    loaded.which = which;
    loaded.how = how;
    loaded.beyond = load.beyond;
    loaded.files = sum;
    loaded.load_ms = (now() - from) / std.time.ns_per_ms;
    try sayReady();
    if (!on_processor) try say(.{ .note = .{ .id = job.run.id, .text = try whereItIs() } });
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
    if (on_processor) return job.refuse(.out_of_memory, "There is not enough main memory for this size. Make the picture smaller, or close what else is open.");
    const have = if (loaded.which == null) (Static.card.memory() catch Static.no_memory).free else current().whole() + limits.spare;
    return job.refuse(.out_of_memory, std.fmt.bufPrint(&Static.message, "This needs {d:.1} GB of the graphics card's memory, and {d:.1} GB can be had. Close what else uses it, make the picture smaller, or let it go on anyway.", .{ gigabytes(current().needed()), gigabytes(have) }) catch unreachable);
}

/// The build in use, for the app to show.
fn sayReady() !void {
    const line = current();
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
    switch (line) {
        .zimage => |p| {
            add(&facts, &w, "Picture model", "{s}, {s}", .{ tail(names.transformer.get()), bits(p.model.blocks[gen.transformer.blocks - 1].qkv.from.kind) });
            add(&facts, &w, "Text encoder", "{s}, {s}", .{ tail(names.text.get()), bits(p.encoder.kind() catch .f32) });
            add(&facts, &w, "Picture coder", "{s}", .{tail(names.vae.get())});
        },
        .sdxl => {
            add(&facts, &w, "Picture model", "{s}, {s}", .{ tail(names.transformer.get()), bits(storedKind()) });
            const from = if (loaded.apart) whole_xl else "the same file";
            add(&facts, &w, "Text encoders", "two, from {s}, on the processor", .{from});
            add(&facts, &w, "Picture coder", "from {s}", .{from});
        },
    }
    if (on_processor) add(&facts, &w, "Runs on", "the processor, {d} threads", .{pool.helpers + 1}) else {
        add(&facts, &w, "Runs on", "{s}", .{Static.card.name});
        const all, const kept = keptOf(line);
        add(&facts, &w, if (line == .sdxl) "Matrices on the card" else "Layers on the card", "{d} of {d}{s}", .{ kept, all, if (kept == all) "" else if (loaded.how == .none) ", as chosen" else ", as more do not fit: the others are sent for each step" });
        add(&facts, &w, "Memory set aside", "{d:.1} GB{s}", .{ gigabytes(line.whole()), if (loaded.beyond) ", more than is free if need be" else "" });
        add(&facts, &w, "Attention", "our own kernels, 16-bit numbers", .{});
    }
    if (loaded.lora_count == 0) add(&facts, &w, "LoRA", "none", .{}) else for (0..loaded.lora_count) |i| {
        if (facts.n == facts.items.len) break;
        add(&facts, &w, "LoRA", "{s} at {d}, {s} the matrices", .{ loaded.lora_names[i].get(), line.lora(i).strength, if (line == .sdxl) "worked into" else "beside" });
    }
    try say(.{ .ready = .{ .model = Static.manifest.models.items[loaded.which.?].id, .load_ms = loaded.load_ms, .facts = facts } });
}
/// How many of the model's matrices there are, and how many stay on the card.
fn keptOf(line: Line) [2]usize {
    switch (line) {
        .zimage => |p| return .{ gen.transformer.blocks, p.model.kept },
        .sdxl => |p| {
            var n: usize = 0;
            for (p.net.slots[0..p.net.slot_count]) |*s| n += @intFromBool(s.at != 0);
            return .{ p.net.slot_count, n };
        },
    }
}
/// What the second kind's file has its matrices in.
fn storedKind() gen.device.Type {
    const x = &Static.xl;
    // The first one that is no convolution: those have 16 bits in all files.
    return for (x.net.slots[0..x.net.slot_count]) |*s| {
        if (s.side == 0) break s.m.from.kind;
    } else .f16;
}
fn bits(kind: gen.device.Type) []const u8 {
    return switch (kind) {
        .q6_k => "6 bits a weight (Q6_K)",
        .q8_0 => "8 bits a weight (Q8_0)",
        .i8 => "8 bits a weight (INT8 with a scale for each row)",
        .f8 => "8 bits a weight (FP8, E4M3)",
        .f8_wide => "8 bits a weight (FP8, E5M2)",
        .f4 => "4 bits a weight (NVFP4)",
        .nf4 => "4 bits a weight (NF4)",
        .u4_halves => "4 bits a weight (INT4)",
        .f32 => "32 bits a weight",
        .f16, .bf16 => "16 bits a weight",
    };
}

fn broken(job: *Job) anyerror {
    std.debug.print("image_engine: {s}: {s}\n", .{ gen.weights.file_name, gen.weights.misfit });
    const own = gen.weights.file_name;
    const names = &loaded.names;
    const name = if (loaded.family == .sdxl) (if (std.mem.eql(u8, own, "merges.txt")) own else if (std.mem.eql(u8, own, "the model's file")) names.transformer.get() else own) else if (std.mem.eql(u8, own, "text_encoder.gguf")) names.text.get() else if (std.mem.eql(u8, own, "transformer.gguf")) names.transformer.get() else if (std.mem.eql(u8, own, "vae.safetensors")) names.vae.get() else own;
    const why = gen.weights.reason;
    gen.weights.reason = "";
    if (why.len != 0) return job.refuse(.model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} can not be used: {s}.", .{ tail(name), why }) catch unreachable);
    return job.refuse(.model_invalid, std.fmt.bufPrint(&Static.message, "The model's file {s} is damaged or of another kind. Download it again.", .{tail(name)}) catch unreachable);
}

/// What was loaded, how, and where it is.
fn whereItIs() ![]const u8 {
    const line = current();
    const all, const kept = keptOf(line);
    const kind = bits(switch (line) {
        .zimage => |p| p.model.blocks[gen.transformer.blocks - 1].qkv.from.kind,
        .sdxl => storedKind(),
    });
    const taken = gigabytes(line.whole());
    if (kept == all) return std.fmt.bufPrint(&Static.message, "Loaded with {s}, all on the graphics card. {d:.1} GB of its memory is set aside.", .{ kind, taken });
    const why = if (loaded.how == .none) "as chosen" else "as the card has too little free memory";
    return std.fmt.bufPrint(&Static.message, "Loaded with {s}. {d} of {d} {s} stay on the graphics card, {s}; the others are sent there for each step, which takes longer. {d:.1} GB of its memory is set aside.", .{ kind, kept, all, if (line == .sdxl) "matrices" else "layers", why, taken });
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

/// Opens what follows another picture, which only some runs need.
fn guided(job: *Job, m: *const media.Model) !void {
    if (loaded.guide != null) return;
    const name = switch (loaded.family) {
        .zimage => "controlnet" ++ sep ++ "union-lite.safetensors",
        .sdxl => "controlnet" ++ sep ++ "canny-adapter.safetensors",
    };
    var room: [4200]u8 = undefined;
    var full: [4400]u8 = undefined;
    const path = std.fmt.bufPrint(&full, "{s}" ++ sep ++ "{s}", .{ try folderOf(job, m, &room), name }) catch return job.refuse(.internal, "The folder's name is too long.");
    loaded.guide = gen.mapFile(io, path) catch |err| {
        std.debug.print("image_engine: {s}: {t}\n", .{ path, err });
        return job.refuse(if (err == error.FileNotFound) .model_missing else .model_invalid, std.fmt.bufPrint(&Static.message, "The file {s} {s}.", .{ name, if (err == error.FileNotFound) "is missing; pictures to go by need it" else "can not be read" }) catch unreachable);
    };
    errdefer {
        loaded.guide.?.destroy(io);
        loaded.guide = null;
    }
    const from = now();
    current().guided(loaded.guide.?.memory) catch |err| return if (err == error.WrongModel) broken(job) else err;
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
    const line = current();
    var bad: usize = 0;
    line.change(&.{}, &.{}, &.{}, &bad) catch unreachable;
    loaded.dropLoras();
    // Without them, whatever happens now.
    errdefer {
        line.change(&.{}, &.{}, &.{}, &bad) catch unreachable;
        loaded.dropLoras();
    }
    var bytes: [limits.max_loras][]const u8 = undefined;
    var beside: [limits.max_loras][]const u8 = undefined;
    var beside_room: []u8 = &Static.beside;
    var strengths: [limits.max_loras]f32 = undefined;
    for (loras, 0..) |l, i| {
        var room: [4400]u8 = undefined;
        var path = l.path;
        loaded.loras[i] = openLora(&path, &room) catch |err| {
            std.debug.print("image_engine: {s}: {t}\n", .{ l.path, err });
            return about(job, .input_invalid, l.path, "can not be opened");
        };
        loaded.lora_count += 1;
        beside[i] = settingsOf(path, beside_room);
        beside_room = beside_room[beside[i].len..];
        bytes[i] = loaded.loras[i].memory;
        strengths[i] = l.strength;
    }
    line.change(bytes[0..loras.len], beside[0..loras.len], strengths[0..loras.len], &bad) catch |err| return switch (err) {
        error.OutOfMemory => job.refuse(.out_of_memory, if (on_processor) "There is not enough main memory for these LoRA files." else "There is not enough free memory on the graphics card for these LoRA files."),
        error.Damaged => about(job, .input_invalid, loras[bad].path, "is damaged"),
        error.NotForThis => about(job, .input_invalid, loras[bad].path, "holds nothing for this model: it is no LoRA, or one for another model"),
        error.OtherKind => about(job, .input_invalid, loras[bad].path, "is of a kind this engine can not use (one with a core for convolutions, turned matrices or plain differences, or a very large one)"),
        else => err,
    };
    while (try line.load()) {}
    if (loras.len != 0) std.debug.print("image_engine: {d} LoRA files in {d} ms, {d} MB, {d} matrices kept\n", .{ loras.len, (now() - from) / std.time.ns_per_ms, (line.whole() -| line.device().size) >> 20, keptOf(line)[1] });
    for (loras, 0..) |l, i| {
        const f = line.lora(i);
        if (f.others != 0) try say(.{ .note = .{ .id = job.run.id, .text = try std.fmt.bufPrint(&Static.message, "The LoRA {s} also changes parts this engine leaves as they are ({d} of {d} tensors).", .{ short(l.path), f.others, f.all }) } });
    }
    if (loras.len != 0) {
        // What is in use now, and on what of the model.
        var w: std.Io.Writer = .fixed(&Static.message);
        for (loras, 0..) |l, i| {
            const before = w.end;
            w.print("{s}{s} at {d} ({d} matrices)", .{ if (i == 0) "In use: " else ", ", short(l.path), l.strength, line.lora(i).used }) catch {
                w.end = before;
                break;
            };
        }
        try say(.{ .note = .{ .id = job.run.id, .text = w.buffered() } });
    }
    for (loras, loaded.lora_names[0..loras.len]) |l, *n| {
        const name = short(l.path);
        @memcpy(n.buf[0..name.len], name);
        n.len = name.len;
    }
    @memcpy(loaded.lora_text[0..all.len], all);
    loaded.lora_len = all.len;
    try sayReady();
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
    for (0..loaded.lora_count) |i| {
        const words_ = current().lora(i).trigger;
        if (words_.len == 0 or std.ascii.findIgnoreCase(job.run.prompt, words_) != null) continue;
        try say(.{ .note = .{ .id = job.run.id, .text = try std.fmt.bufPrint(&Static.message, "A LoRA in use was taught with \"{s}\". Words that are not in the text can not call it.", .{words_}) } });
    }
}

/// Opens those files of textual inversion, in the folder "embeddings" beside
/// the model, whose name stands in one of the run's texts.
fn embeddings(job: *Job, m: *const media.Model) !void {
    loaded.dropTaught();
    if (loaded.family != .sdxl or !Static.options.embeddings) return;
    var folder_buf: [4200]u8 = undefined;
    var full: [4400]u8 = undefined;
    const folder = std.fmt.bufPrint(&full, "{s}" ++ sep ++ "embeddings", .{try folderOf(job, m, &folder_buf)}) catch return job.refuse(.internal, "The folder's name is too long.");
    const dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const texts = [_][]const u8{ job.run.prompt, job.run.negative, Static.options.face_words };
    var files = dir.iterate();
    while (files.next(io) catch null) |entry| {
        const end = ".safetensors";
        if (!std.ascii.endsWithIgnoreCase(entry.name, end)) continue;
        const word = entry.name[0 .. entry.name.len - end.len];
        const said = for (texts) |text| {
            if (sd.words.find(text, word) != null) break true;
        } else false;
        if (!said) continue;
        const n = loaded.taught_count;
        if (n == loaded.taught.len) return job.refuse(.unsupported_option, std.fmt.comptimePrint("At most {d} embeddings can be used together.", .{sd.words.max_files}));
        const kept = &Static.taught_names[n];
        if (word.len > kept.buf.len) continue;
        @memcpy(kept.buf[0..word.len], word);
        kept.len = word.len;
        var room: [4800]u8 = undefined;
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{s}", .{ folder, entry.name }) catch continue;
        loaded.taught[n] = gen.mapFile(io, path) catch |err| {
            std.debug.print("image_engine: {s}: {t}\n", .{ path, err });
            return job.refuse(.input_invalid, std.fmt.bufPrint(&Static.message, "The embedding {s} can not be opened.", .{tail(entry.name)}) catch unreachable);
        };
        Static.taught[n].open(loaded.taught[n].memory, kept.get()) catch |err| {
            loaded.taught[n].destroy(io);
            // Its name may be a plain word here: the text is read without it.
            try say(.{ .note = .{ .id = job.run.id, .text = std.fmt.bufPrint(&Static.message, "The embedding {s} {s}. Its name is read as a word.", .{ tail(entry.name), if (err == error.Damaged) "is damaged" else "is made for another model" }) catch unreachable } });
            continue;
        };
        loaded.taught_count = n + 1;
    }
    if (loaded.taught_count == 0) return;
    var w: std.Io.Writer = .fixed(&Static.message);
    for (Static.taught_names[0..loaded.taught_count], 0..) |*name, i| {
        const before = w.end;
        w.print("{s}{s}", .{ if (i == 0) "Embeddings in use: " else ", ", name.get() }) catch {
            w.end = before;
            break;
        };
    }
    try say(.{ .note = .{ .id = job.run.id, .text = w.buffered() } });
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
    /// 0: the same; otherwise see `Plan.shift_large`.
    shift_large: f64 = 0,
    /// For a model with guidance: see `limits.Guidance`.
    rescale: f64 = 0,
    fast_guidance: bool = false,
    /// Of the second kind: see `sdxl.pipeline.Reading`. `embeddings`: files
    /// whose name stands in a text are used.
    clip_skip: f64 = 1,
    prompt_weights: bool = true,
    embeddings: bool = true,
    sampler: []const u8 = "",
    schedule: []const u8 = "",
    variation: f64 = 0,
    variation_seed: f64 = 0,
    /// `create`: made this much larger in a second pass.
    larger: f64 = 1,
    /// How much of the enlarged picture is drawn anew.
    redraw: f64 = 0.4,
    /// How it is enlarged, and the steps of that pass; 0: as many.
    larger_by: []const u8 = "",
    larger_steps: f64 = 0,
    /// Faces are found in the finished picture and drawn anew, enlarged.
    faces: bool = false,
    face_redraw: f64 = 0.5,
    /// How sure one must be, 0 to 1, and its least side in pixels.
    face_sure: f64 = 0.6,
    face_least: f64 = 24,
    face_steps: f64 = 0,
    /// What stands there; none: the prompt.
    face_words: []const u8 = "",
    /// `inpaint`: only the marked place, enlarged.
    closer: bool = false,
    /// Files that change the model a little; see readLoras.
    loras: []const u8 = "",
    memory: []const u8 = "",
    /// Other files than those that come with the model.
    transformer_file: []const u8 = "",
    encoder_file: []const u8 = "",
    vae_file: []const u8 = "",
    /// Larger pictures than were tried, and more memory than is free.
    anyway: bool = false,
    /// See limits.Wish.cache; 0: none.
    step_cache: f64 = 0,
    /// `reference`: what is taken from the picture, how much it counts and
    /// on which part of the way.
    guide: []const u8 = "",
    guide_strength: f64 = 0.8,
    guide_from: f64 = 0,
    guide_until: f64 = 1,
    /// `mask`: how sure a place must be that it is what the words say.
    mask_sure: f64 = 0.4,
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
const samplers = [_]struct { []const u8, limits.Sampler }{ .{ "Euler", .euler }, .{ "Euler a", .euler_a }, .{ "DPM++ 2M", .dpm_2m }, .{ "DPM++ 2M SDE", .dpm_2m_sde }, .{ "UniPC 2M", .unipc } };
const ways = [_]struct { []const u8, Way }{ .{ "Bicubic", .bicubic }, .{ "Lanczos", .lanczos }, .{ "In the latents", .latents } };
const keeps = [_]struct { []const u8, limits.Keep }{ .{ "Automatic", .all }, .{ "Low", .none } };
const guides = [_]struct { []const u8, gen.outline.Kind }{ .{ "Edges", .edges }, .{ "Lines of a drawing", .drawing }, .{ "Light and dark", .grey }, .{ "Ready made", .as_it_is } };
const spreads = [_]struct { []const u8, gen.schedule.Plan.Spread }{ .{ "Even", .even }, .{ "Karras", .karras }, .{ "Exponential", .exponential }, .{ "More at both ends", .ends } };

/// The first is the usual one.
fn choice(list: anytype, name: []const u8) ?@TypeOf(list[0][1]) {
    if (name.len == 0) return list[0][1];
    for (list) |x| if (std.mem.eql(u8, x[0], name)) return x[1];
    return null;
}

const Way = enum { bicubic, lanczos, latents };

const Rect = struct { x: u32, y: u32, wide: u32, high: u32 };

/// What is to be done, after all has been looked at.
const Work = struct {
    /// What the model paints.
    size: Size,
    wish: limits.Wish,
    /// A second pass on an enlarged picture.
    larger: ?Size = null,
    way: Way = .bicubic,
    larger_steps: u32 = 0,
    redraw: f32 = 0,
    faces: bool = false,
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
    family = familyOf(m);
    if (r.workflow == .cutout or r.workflow == .mask) return look(job, m);
    if (r.load_only) {
        try readOptions(job, m);
        const o = &Static.options;
        const load: Load = try .of(job);
        var loras: [limits.max_loras]Lora = undefined;
        _ = try readLoras(job, o.loras, "", &loras, &Static.lora_words);
        try ready(job, which, &load);
        return changed(job, m);
    }
    // Everything that can be wrong with the run first: loading takes time.
    const guidance = r.guidance orelse m.guidance;
    if (m.max_guidance == 0) {
        if (guidance != 0) return job.refuse(.unsupported_option, "This model has no guidance setting.");
    } else if (!(guidance >= 0 and guidance <= m.max_guidance)) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "This model's guidance lies between 0 and {d}.", .{m.max_guidance}) catch unreachable);
    // Papers count from 1 for the second kind: there 1 is none.
    const amount = if (family == .sdxl) @max(0, guidance - 1) else guidance;
    if (amount == 0 and std.mem.trim(u8, r.negative, " \r\n\t").len != 0) return job.refuse(.unsupported_option, if (m.max_guidance == 0) "This model does not take words for what to leave out." else if (family == .sdxl) "Words for what to leave out need guidance above 1." else "Words for what to leave out need guidance above 0.");
    if (r.negative.len > gen.text.max_prompt / 2) return job.refuse(.input_too_large, "The text for what to leave out is too long.");
    const guided_by: usize = if (r.workflow == .reference) 1 else 0;
    if (r.references.n > guided_by) return job.refuse(.unsupported_option, if (guided_by == 1) "This model takes one picture to go by." else "This model does not take further pictures.");
    if (r.references.n < guided_by) return job.refuse(.input_invalid, "There is no picture to go by.");
    try readOptions(job, m);
    const o = &Static.options;
    var wish: limits.Wish = .{ .wide = 0, .high = 0, .variation_seed = 0 };
    if (!(o.shift >= 1 and o.shift <= gen.schedule.max_shift)) return job.refuse(.unsupported_option, "The shift lies between 1 and 100.");
    if (o.shift_large != 0 and !(o.shift_large >= 1 and o.shift_large <= gen.schedule.max_shift)) return job.refuse(.unsupported_option, "The shift for large pictures lies between 1 and 100, or is 0 for none.");
    if (!(o.rescale >= 0 and o.rescale <= 1)) return job.refuse(.unsupported_option, "How far guidance is evened out lies between 0 and 1.");
    if (amount == 0 and (o.rescale != 0 or o.fast_guidance)) return job.refuse(.unsupported_option, if (family == .sdxl) "A setting for guidance needs guidance above 1." else "A setting for guidance needs guidance above 0.");
    if (!(o.clip_skip >= 1 and o.clip_skip <= sd.pipeline.max_skip and o.clip_skip == @trunc(o.clip_skip))) return job.refuse(.unsupported_option, std.fmt.comptimePrint("Clip skip is a whole number from 1 to {d}.", .{sd.pipeline.max_skip}));
    wish.guidance = .{ .amount = @floatCast(amount), .rescale = @floatCast(o.rescale), .short = o.fast_guidance };
    if (!(o.variation >= 0 and o.variation <= 1)) return job.refuse(.unsupported_option, "The variation lies between 0 and 1.");
    if (!(o.variation_seed >= 0 and o.variation_seed <= 0x1p53)) return job.refuse(.unsupported_option, "The variation's seed is a whole number.");
    if (!(o.larger >= 1 and o.larger <= 4)) return job.refuse(.unsupported_option, "The picture can be made 1 to 4 times as large.");
    if (!(o.redraw > 0 and o.redraw <= 1)) return job.refuse(.unsupported_option, "How much is drawn anew lies above 0 and is at most 1.");
    const way = choice(ways, o.larger_by) orelse return job.refuse(.unsupported_option, "The model has no such way to enlarge.");
    const most_own: f64 = @floatFromInt(@min(limits.max_steps, m.max_steps));
    inline for (.{ o.larger_steps, o.face_steps }) |x| if (!(x >= 0 and x <= most_own and x == @trunc(x))) return job.refuse(.unsupported_option, "The steps of a further pass are a whole number, not above the model's most.");
    if (!(o.face_redraw > 0 and o.face_redraw <= 1)) return job.refuse(.unsupported_option, "How much of a face is drawn anew lies above 0 and is at most 1.");
    if (!(o.face_sure >= 0.1 and o.face_sure <= 1)) return job.refuse(.unsupported_option, "How sure a face must be lies between 0.1 and 1.");
    if (!(o.face_least >= 0 and o.face_least <= limits.max_side)) return job.refuse(.unsupported_option, "The least side of a face lies between 0 and 2048 pixels.");
    if (o.face_words.len > gen.text.max_prompt / 2) return job.refuse(.input_too_large, "The text for the faces is too long.");
    if (o.faces) switch (r.workflow) {
        .create, .transform, .reference => try facesReady(job, m),
        else => return job.refuse(.unsupported_option, "Faces are drawn anew in new and changed pictures only."),
    };
    if (o.larger != 1 and r.workflow != .create) return job.refuse(.unsupported_option, "The second pass that makes a picture larger is only for new pictures.");
    if (o.closer and r.workflow != .inpaint) return job.refuse(.unsupported_option, "Working on the marked place alone needs a marked place.");
    if (!(o.guide_strength >= 0 and o.guide_strength <= 2)) return job.refuse(.unsupported_option, "The picture to go by counts 0 to 2.");
    if (!(o.guide_from >= 0 and o.guide_from < o.guide_until and o.guide_until <= 1)) return job.refuse(.unsupported_option, "The part of the way on which the picture counts lies between 0 and 1, and its end after its beginning.");
    const outline = choice(guides, o.guide) orelse return job.refuse(.unsupported_option, "The model has no such way to go by a picture.");
    if (family == .sdxl and outline == .grey) return job.refuse(.unsupported_option, "This model goes by edges, not by light and dark.");
    wish.variation = @floatCast(o.variation);
    wish.variation_seed = @intFromFloat(o.variation_seed);
    wish.sampler = choice(samplers, o.sampler) orelse return job.refuse(.unsupported_option, "The model has no such sampler.");
    var load: Load = try .of(job);
    if (!(o.step_cache >= 0 and o.step_cache <= 1)) return job.refuse(.unsupported_option, "How much a step may differ to be left out lies between 0 and 1.");
    wish.plan = .{ .steps = if (r.steps == 0) m.steps else r.steps, .shift = @floatCast(o.shift), .shift_large = @floatCast(o.shift_large), .spread = choice(spreads, o.schedule) orelse return job.refuse(.unsupported_option, "The model has no such schedule.") };
    const most_steps = @min(limits.max_steps, m.max_steps);
    if (wish.plan.steps > most_steps) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "This model takes at most {d} steps.", .{most_steps}) catch unreachable);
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
    var todo: Work = .{ .size = .{ .wide = if (r.width == 0) 1024 else r.width, .high = if (r.height == 0) 1024 else r.height }, .wish = wish, .redraw = @floatCast(o.redraw), .way = way, .larger_steps = @intFromFloat(o.larger_steps), .faces = o.faces };
    switch (r.workflow) {
        .create, .transform, .reference => {
            const most = if (o.anyway) limits.max_pixels else @min(limits.max_pixels, if (m.max_pixels == 0) usualPixels() else m.max_pixels);
            if (!fits(todo.size) or todo.size.count() > most) return job.refuse(.unsupported_option, std.fmt.bufPrint(&Static.message, "This model makes pictures with sides of {d} to {d} pixels in steps of {d}, and at most {d} pixels in all.", .{ limits.min_side, limits.max_side, grid(), most }) catch unreachable);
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
                // The adapter for SDXL was taught with edges seen from afar.
                if (family == .sdxl and outline == .edges) gen.outline.makeBroad(outline, rgb, todo.size.wide, &Static.source) else gen.outline.make(outline, rgb, todo.size.wide, &Static.source);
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
    load.size = .{ todo.size.wide, todo.size.high };
    try ready(job, which, &load);
    if (o.step_cache != 0) {
        // Of the larger of the passes that the model sees whole.
        const n = limits.Pipeline.cacheFloats(todo.size.wide, todo.size.high, todo.wish.guidance.amount != 0);
        Static.cache = System.take(@max(n, limits.Pipeline.cacheFloats(1536, 1088, todo.wish.guidance.amount != 0)) * 4) catch return job.refuse(.out_of_memory, "There is not enough main memory for leaving out steps.");
        todo.wish.cache = @floatCast(o.step_cache);
        todo.wish.cache_memory = std.mem.bytesAsSlice(f32, Static.cache.?);
    }
    defer if (Static.cache) |c| {
        System.give(c);
        Static.cache = null;
    };
    try changed(job, m);
    try tellWords(job);
    try embeddings(job, m);
    if (todo.wish.guide) |g| {
        try guided(job, m);
        // What was found in the picture, to look at while the first step runs.
        if (r.preview and outline != .as_it_is) {
            for (0..todo.size.count()) |i| {
                for (0..3) |c| Static.rgba[i * 4 + c] = @intFromFloat(@round((g.pixels[i * 3 + c] + 1) * 127.5));
                Static.rgba[i * 4 + 3] = 255;
            }
            var path: [2048]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "preview-guide.png", .{r.out}) catch return job.refuse(.internal, "The folder's name is too long.");
            try save(job, name, todo.size.wide, todo.size.high);
            try say(.{ .preview = .{ .id = r.id, .item = 1, .path = name } });
        }
    }
    if (cropped) try say(.{ .note = .{ .id = r.id, .text = "The picture had another shape: its edges were left out." } });
    make(job, &todo) catch |err| switch (err) {
        error.OutOfMemory => {
            const told = tooLittle(job);
            loaded.drop();
            return told;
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

// ── Looking at a picture ────────────────────────────────────────────────────

/// Tells how far it is after each layer, and whether to stop.
const Watcher = struct {
    job: *Job,
    total: u32,

    fn ask(raw: ?*anyopaque, done: u32) bool {
        const x: *Watcher = @ptrCast(@alignCast(raw.?));
        x.job.progress("looking", @min(done, x.total), x.total, 1) catch {
            x.job.broken = true;
        };
        return Job.stop(x.job);
    }
};

fn look(job: *Job, m: *const media.Model) !void {
    const r = job.run;
    if (r.load_only) return job.refuse(.unsupported_option, "This model is small and is read for each run. There is nothing to load ahead.");
    if (r.count != 1) return job.refuse(.unsupported_option, "This model makes one result at a time.");
    try readOptions(job, m);
    const limit = Static.options.mask_sure;
    if (!(limit >= 0.05 and limit <= 0.95)) return job.refuse(.unsupported_option, "How sure a place must be lies between 0.05 and 0.95.");
    var room: [gen.clipseg.max_things]gen.clipseg.Thing = undefined;
    const things: []const gen.clipseg.Thing = if (r.workflow == .cutout) &.{} else gen.clipseg.split(r.prompt, &room) orelse return job.refuse(.unsupported_option, std.fmt.comptimePrint("At most {d} things can be looked for at a time.", .{gen.clipseg.max_things}));
    if (r.workflow == .mask and things.len == 0) return job.refuse(.input_invalid, "There are no words that say what to look for.");
    if (r.source.len == 0) return job.refuse(.input_invalid, "There is no picture to look at.");
    const own = try open(job, r.source, "The picture", null, null, &.{}, null);
    if (own.count() > limits.max_pixels or own.wide > 1 << 14 or own.high > 1 << 14) return job.refuse(.input_too_large, "The picture is larger than this model can work on. Make it smaller first.");
    const rgb = Static.whole[0 .. own.count() * 3];
    _ = try open(job, r.source, "The picture", null, own, rgb, null);

    var folder_room: [4200]u8 = undefined;
    const folder = try folderOf(job, m, &folder_room);
    var file = try part(job, folder, "model.safetensors");
    defer file.destroy(io);
    Static.looks.open(file.memory) catch |err| return lookFailed(job, err);
    const side: usize = if (r.workflow == .cutout) gen.cutout.side else gen.clipseg.side;
    const need: usize = if (r.workflow == .cutout) gen.cutout.work_bytes else gen.clipseg.work_bytes;
    const memory = System.take(need + own.count() * 2 + own.high * side * 3 + (32 << 20)) catch return job.refuse(.out_of_memory, "There is not enough memory to look at the picture.");
    defer System.give(memory);
    var watcher: Watcher = .{ .job = job, .total = if (r.workflow == .cutout) gen.cutout.layers else gen.clipseg.layers(things.len) };
    var w: gen.plain.Worker = .{ .pool = &pool, .memory = memory, .watch = .{ .context = &watcher, .ask = &Watcher.ask } };
    try job.progress("looking", 0, watcher.total, 1);
    const from = now();
    const image = w.map(side, side, 3) catch |err| return lookFailed(job, err);
    {
        const mark = w.used;
        defer w.used = mark;
        const small = w.takeOf(u8, side * side * 3) catch |err| return lookFailed(job, err);
        const work_ = w.takeOf(u8, gen.plain.resizeRoom(3, own.high, side)) catch |err| return lookFailed(job, err);
        gen.plain.resize(.bilinear, 3, rgb, own.high, own.wide, small, side, side, work_);
        gen.plain.normalised(small, image.x);
    }
    const mask = Static.whole_mask[0..own.count()];
    // (room for all the names there can be)
    var words_: [gen.clipseg.max_things * (gen.clip_words.max_text + 64)]u8 = undefined;
    var said: std.Io.Writer = .fixed(&words_);
    if (r.workflow == .cutout) {
        cutOut(&w, image, own, mask) catch |err| return lookFailed(job, err);
        var most: u8 = 0;
        for (mask) |v| most = @max(most, v);
        for (0..own.count()) |i| Static.rgba[i * 4 ..][0..4].* = rgb[i * 3 ..][0..3].* ++ [1]u8{mask[i]};
        if (most < 128) said.writeAll("Nothing in this picture stands out from the rest: next to nothing is left of it.") catch unreachable;
    } else {
        var merges = try part(job, folder, "merges.txt");
        defer merges.destroy(io);
        const any = fromWords(job, &w, merges.memory, image, own, things, @floatCast(limit), mask, &said) catch |err| return lookFailed(job, err);
        if (!any) return say(.{ .note = .{ .id = r.id, .text = said.buffered() } });
        for (mask, 0..) |v, i| Static.rgba[i * 4 ..][0..4].* = .{ v, v, v, 255 };
    }
    std.debug.print("image_engine: {s} in {d} ms, at most {d} MB\n", .{ m.id, (now() - from) / std.time.ns_per_ms, w.peak >> 20 });
    var path: [2048]u8 = undefined;
    const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "1.png", .{r.out}) catch return job.refuse(.internal, "The folder's name is too long.");
    try save(job, name, own.wide, own.high);
    if (said.end != 0) try say(.{ .note = .{ .id = r.id, .text = said.buffered() } });
    try say(.{ .result = .{ .id = r.id, .item = 1, .kind = .image, .path = name } });
}
fn part(job: *const Job, folder: []const u8, comptime name: []const u8) !Map {
    var full: [4400]u8 = undefined;
    const path = std.fmt.bufPrint(&full, "{s}" ++ sep ++ "{s}", .{ folder, name }) catch return job.refuse(.internal, "The folder's name is too long.");
    return gen.mapFile(io, path) catch |err| return job.refuse(if (err == error.FileNotFound) .model_missing else .model_invalid, if (err == error.FileNotFound) "The model's file " ++ name ++ " is missing." else "The model's file " ++ name ++ " can not be read.");
}
fn lookFailed(job: *const Job, err: anyerror) anyerror {
    return switch (err) {
        error.WrongModel => {
            std.debug.print("image_engine: {s}\n", .{gen.weights.misfit});
            return job.refuse(.model_invalid, "The model's files are damaged or of another kind. Download them again.");
        },
        error.OutOfMemory => job.refuse(.out_of_memory, "There is not enough memory to look at the picture."),
        else => err,
    };
}
/// How much of each pixel belongs to what is in front, 0 to 255.
fn cutOut(w: *gen.plain.Worker, image: gen.plain.Map, own: Size, out: []u8) !void {
    const side = gen.cutout.side;
    const alpha = try w.take(side * side);
    try gen.cutout.run(w, &Static.looks, image, alpha);
    const bytes = try w.takeOf(u8, side * side);
    for (alpha, bytes) |a, *b| b.* = @intFromFloat(std.math.clamp(a, 0, 1) * 255);
    const work_ = try w.takeOf(u8, gen.plain.resizeRoom(1, side, own.wide));
    gen.plain.resize(.bicubic, 1, bytes, side, side, out, own.high, own.wide, work_);
}
/// 255 where one of the things is. `said`: which ones were found. False:
/// none.
fn fromWords(job: *const Job, w: *gen.plain.Worker, merges: []const u8, image: gen.plain.Map, own: Size, things: []const gen.clipseg.Thing, limit: f32, out: []u8, said: *std.Io.Writer) !bool {
    const net = gen.clipseg;
    const dictionary: gen.clip_words.Words = try .open(w, merges);
    var ids: [gen.clip_words.max_tokens]u32 = undefined;
    // A mistake in the words is told before the picture is looked at.
    for (things) |t| {
        const got = dictionary.tokens(t.text, &ids) orelse return job.refuse(.input_invalid, "The name of a thing is too long or has damaged letters.");
        if (got.cut) return job.refuse(.input_too_large, "The name of a thing is longer than the model reads.");
    }
    const seen = try net.see(w, &Static.looks, image);
    @memset(out, 0);
    const least: u8 = @intFromFloat(@round(limit * 255));
    var any = false;
    var missed: [net.max_things][]const u8 = undefined;
    var missed_n: usize = 0;
    for (things) |t| {
        const mark = w.used;
        defer w.used = mark;
        const count = dictionary.tokens(t.text, &ids).?.count;
        var meaning: net.Meaning = undefined;
        try net.understand(w, &Static.looks, ids[0..count], &meaning);
        const sure = try w.take(net.places);
        try net.find(w, &Static.looks, &seen, &meaning, sure);
        var most: f32 = 0;
        for (sure) |v| most = @max(most, v);
        const areas = try net.keepAreas(sure, limit, t.most, w);
        std.debug.print("image_engine: {s}: at most {d:.2} sure, {d} areas\n", .{ t.text, most, areas.found });
        if (areas.kept == 0) {
            missed[missed_n] = t.text;
            missed_n += 1;
            continue;
        }
        said.print("{s}{s}", .{ if (any) ", " else "Found: ", t.text }) catch {};
        if (areas.kept != areas.found) said.print(" ({d} of {d} places)", .{ areas.kept, areas.found }) catch {} else if (areas.found > 1) said.print(" ({d} places)", .{areas.found}) catch {};
        any = true;
        const bytes = try w.takeOf(u8, net.places);
        for (sure, bytes) |v, *b| b.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        const big = try w.takeOf(u8, own.count());
        gen.plain.resize(.bilinear, 1, bytes, net.side, net.side, big, own.high, own.wide, try w.takeOf(u8, gen.plain.resizeRoom(1, net.side, own.wide)));
        for (big, out) |v, *to| if (v >= least) {
            to.* = 255;
        };
    }
    for (missed[0..missed_n], 0..) |text, i| said.print("{s}{s}", .{ if (i != 0) ", " else if (any) ". Not found: " else "Not found: ", text }) catch {};
    said.writeAll(".") catch {};
    return any;
}

fn floats(from: []const u8, to: []f32) void {
    for (from, to[0..from.len]) |b, *x| x.* = @as(f32, @floatFromInt(b)) / 127.5 - 1;
}
fn onGrid(x: u32) u32 {
    return @max(limits.min_side, (x + grid() - 1) / grid() * grid());
}
/// Noise that hides what an enlarged picture lacks, by how much of it is to
/// be drawn anew.
fn redrawn(share: f32) f32 {
    return switch (family) {
        .zimage => 0.25 + 0.7 * share,
        .sdxl => sd.schedule.levelAt(share),
    };
}
/// Steps of a pass that begins with so much noise.
fn stepsFrom(plan: gen.schedule.Plan, size: Size, first: f32) usize {
    var room: [gen.schedule.max_steps + 1]f32 = undefined;
    return switch (family) {
        .zimage => plan.sized(size.count() / (limits.grid * limits.grid)).from(first, &room),
        .sdxl => sd.schedule.levels(plan, 1, first, &room),
    }.len - 1;
}

fn enlarged(job: *Job, from: Size, times: f64) !Size {
    var to: [2]f64 = undefined;
    const unit: f64 = @floatFromInt(grid());
    for (&to, [_]u32{ from.wide, from.high }) |*x, side| x.* = @round(@as(f64, @floatFromInt(side)) * times / unit) * unit;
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
    if (!fits(todo.size) or todo.size.count() > usualPixels()) return job.refuse(.input_too_large, "The result would be larger than this model can make.");
    todo.cut = .{ .x = 0, .y = 0, .wide = end.wide, .high = end.high };
    for (0..todo.size.high) |y| for (0..todo.size.wide) |x| {
        const inside = x >= r.left and x < r.left + own.wide and y >= r.top and y < r.top + own.high;
        const i = y * todo.size.wide + x;
        Static.mask[i] = if (inside or x >= end.wide or y >= end.high) 0 else 255;
        const from = (@min(y -| r.top, own.high - 1) * @as(usize, own.wide) + @min(x -| r.left, own.wide - 1)) * 3;
        floats(Static.whole[from..][0..3], Static.source[i * 3 ..][0..3]);
    };
}

/// The place from `low` to `high`, marked in `Static.whole_mask`, enlarged
/// with what is around it, as the picture to work on. False: it is large
/// enough as it is; with `always` only if it would have to be made smaller.
fn enlargePlace(job: *Job, todo: *Work, low: [2]u32, high: [2]u32, always: bool) !bool {
    const own = todo.whole;
    // The place and as much around it as shows where it belongs.
    const around = @max(64, @max(high[0] - low[0], high[1] - low[1]));
    const x = low[0] -| around;
    const y = low[1] -| around;
    const box: Rect = .{ .x = x, .y = y, .wide = @min(own.wide, high[0] + around) - x, .high = @min(own.high, high[1] + around) - y };
    const share = @sqrt(1024 * 1024 / (@as(f64, @floatFromInt(box.wide)) * @as(f64, @floatFromInt(box.high))));
    if (always and share < 0.8) return false;
    const grown = std.math.clamp(share, 1, 4);
    // A large place gains nothing, and all of the picture tells more.
    if (!always and grown < 1.5 and own.count() <= usualPixels()) return false;
    var side: [2]u32 = undefined;
    const unit: f64 = @floatFromInt(grid());
    for (&side, [_]u32{ box.wide, box.high }) |*to, from| to.* = @intFromFloat(std.math.clamp(@round(@as(f64, @floatFromInt(from)) * grown / unit) * unit, limits.min_side, limits.max_side));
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
    return true;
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
    if (closer and try enlargePlace(job, todo, low, high, false)) return;
    todo.size = .{ .wide = onGrid(own.wide), .high = onGrid(own.high) };
    if (!fits(todo.size) or todo.size.count() > usualPixels()) return job.refuse(.input_too_large, "The picture is larger than this model can work on as a whole. Make it smaller first, or work on the marked place alone.");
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

/// A finished picture, larger, as the source of a second pass.
fn grow(job: *const Job, in: []const u8, from: Size, to: Size, way: Way) !void {
    if (way != .lanczos) {
        const big = Static.file[0 .. to.count() * 3];
        try scale(job, in, from, big, to);
        return floats(big, &Static.source);
    }
    const memory = System.take((from.count() + @as(usize, from.high) * to.wide) * 3 * 4) catch return job.refuse(.out_of_memory, "There is not enough memory to change the size of the picture.");
    defer System.give(memory);
    const all = std.mem.bytesAsSlice(f32, memory);
    const own = all[0..in.len];
    floats(in, own);
    const out = Static.source[0 .. to.count() * 3];
    gen.enlarge.resize(.lanczos, 3, own, from.high, from.wide, out, to.high, to.wide, all[in.len..]);
    for (out) |*x| x.* = std.math.clamp(x.*, -1, 1);
}

const faces_file = "faces" ++ sep ++ "face_detection_yunet_2023mar.onnx";
/// Opens the net that finds faces, once.
fn facesReady(job: *const Job, m: *const media.Model) !void {
    if (Static.net_ready) return;
    var room: [4200]u8 = undefined;
    var full: [4400]u8 = undefined;
    const path = std.fmt.bufPrint(&full, "{s}" ++ sep ++ "{s}", .{ try folderOf(job, m, &room), faces_file }) catch return job.refuse(.internal, "The folder's name is too long.");
    var map = gen.mapFile(io, path) catch |err| return job.refuse(if (err == error.FileNotFound) .model_missing else .model_invalid, if (err == error.FileNotFound) "The file " ++ faces_file ++ " is missing; faces are found with it." else "The file " ++ faces_file ++ " can not be read.");
    defer map.destroy(io);
    if (map.memory.len > Static.net_bytes.len) return job.refuse(.model_invalid, "The file " ++ faces_file ++ " is of another kind.");
    const bytes = Static.net_bytes[0..map.memory.len];
    @memcpy(bytes, map.memory);
    Static.net.open(bytes) catch |err| return job.refuse(.model_invalid, if (err == error.Damaged) "The file " ++ faces_file ++ " is damaged." else "The file " ++ faces_file ++ " is of another kind.");
    Static.net_ready = true;
}

/// Faces in RGB pixels. The net knows those of 10 to 300 pixels, so it looks
/// at the picture in two sizes.
fn findFaces(job: *const Job, rgb: []const u8, size: Size, sure: f32, out: *[gen.faces.max_faces]gen.faces.Face) ![]gen.faces.Face {
    const memory = System.take(gen.faces.work_bytes) catch return job.refuse(.out_of_memory, "There is not enough memory to look for faces.");
    defer System.give(memory);
    var count: usize = 0;
    const long: f64 = @floatFromInt(@max(size.wide, size.high));
    for ([_]f64{ gen.faces.max_input, gen.faces.max_input / 2 }) |side| {
        const k = @min(1, side / long);
        const small: Size = .{ .wide = @max(32, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(size.wide)) * k)))), .high = @max(32, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(size.high)) * k)))) };
        const in = Static.file[0 .. small.count() * 3];
        try scale(job, rgb, size, in, small);
        var found: [gen.faces.max_faces]gen.faces.Face = undefined;
        const some = Static.net.find(in, small.wide, small.high, sure, memory, &found) catch |err| {
            std.debug.print("image_engine: faces: {t}\n", .{err});
            Static.net_ready = false;
            return job.refuse(.model_invalid, "The file " ++ faces_file ++ " is of another kind.");
        };
        const across = @as(f32, @floatFromInt(size.wide)) / @as(f32, @floatFromInt(small.wide));
        const down = @as(f32, @floatFromInt(size.high)) / @as(f32, @floatFromInt(small.high));
        for (some) |f| count = gen.faces.add(out, count, .{ .x = f.x * across, .y = f.y * down, .wide = f.wide * across, .high = f.high * down, .sure = f.sure });
        if (k == 1) break;
    }
    return out[0..count];
}

/// Each face in the picture in `Static.rgba` once more, enlarged, and back
/// into it with a soft edge.
fn fixFaces(job: *Job, todo: *const Work, made: limits.Wish, size: Size, drawn: *Drawn, last: bool) !void {
    const o = &Static.options;
    const line = current();
    const count = size.count();
    var room: [gen.faces.max_faces]gen.faces.Face = undefined;
    @memcpy(Static.whole[0 .. count * 3], threes(count));
    const found = try findFaces(job, Static.whole[0 .. count * 3], size, @floatCast(o.face_sure), &room);
    var done: usize = 0;
    var left: usize = 0;
    for (found, 0..) |f, n| {
        // Grown by 10 pixels, inside the picture.
        const reach = 10;
        const low = [2]u32{ @intFromFloat(@max(0, f.x - reach)), @intFromFloat(@max(0, f.y - reach)) };
        const high = [2]u32{ @intFromFloat(std.math.clamp(f.x + f.wide + reach, 0, @as(f32, @floatFromInt(size.wide)))), @intFromFloat(std.math.clamp(f.y + f.high + reach, 0, @as(f32, @floatFromInt(size.high)))) };
        if (@as(f64, @min(f.wide, f.high)) < o.face_least or low[0] >= high[0] or low[1] >= high[1]) {
            left += 1;
            continue;
        }
        if (done == 0 and o.face_words.len != 0) _ = try readWords(job, o.face_words);
        @memset(Static.whole_mask[0..count], 0);
        for (low[1]..high[1]) |y| @memset(Static.whole_mask[y * size.wide + low[0] .. y * size.wide + high[0]], 255);
        var wish = todo.wish;
        wish.seed = made.seed +% n +% 1;
        wish.variation = 0;
        wish.guide = null;
        wish.source = &Static.source;
        wish.mask = &Static.mask;
        wish.strength = @floatCast(o.face_redraw);
        wish.first = null;
        wish.parts = false;
        wish.light = false;
        wish.join = .{ .soft = 1 };
        if (o.face_steps != 0) wish.plan.steps = @intFromFloat(o.face_steps);
        var one: Work = .{ .size = size, .wish = wish, .whole = size };
        if (!try enlargePlace(job, &one, low, high, true)) {
            left += 1;
            continue;
        }
        one.wish.wide = one.size.wide;
        one.wish.high = one.size.high;
        drawn.all = 0;
        try draw(job, one.wish, drawn);
        try putBack(job, &one, one.close.?);
        @memcpy(Static.whole[0 .. count * 3], threes(count));
        done += 1;
    }
    if (done != 0 and !last and o.face_words.len != 0) _ = try readWords(job, job.run.prompt);
    // `threes` moved the colours together.
    for (0..count) |i| Static.rgba[i * 4 ..][0..4].* = Static.whole[i * 3 ..][0..3].* ++ [1]u8{255};
    std.debug.print("image_engine: {d} faces found, {d} drawn anew, at most {d} MB\n", .{ found.len, done, line.device().peak >> 20 });
    try say(.{ .note = .{ .id = job.run.id, .text = if (found.len == 0) "No face was found." else if (left == 0) try std.fmt.bufPrint(&Static.message, "Faces drawn anew: {d}.", .{done}) else try std.fmt.bufPrint(&Static.message, "Faces drawn anew: {d}. Too small or large enough, so left as they were: {d}.", .{ done, left }) } });
}

/// True: its end was left out.
fn readWords(job: *const Job, text: []const u8) !bool {
    return current().read(text, false) catch |err| return switch (err) {
        error.TooLong => job.refuse(.input_too_large, "The text is too long for a picture."),
        error.NotText => job.refuse(.input_invalid, "The text has damaged letters."),
        else => err,
    };
}

/// Whether the user knows how long this run takes.
var told_time = false;

fn make(job: *Job, todo: *const Work) !void {
    told_time = false;
    // What the processor needed is given back when the run is over.
    defer if (on_processor and loaded.line) {
        const d = current().device();
        d.used = switch (current()) {
            inline else => |p| p.work,
        };
        d.rest();
    };
    const r = job.run;
    const line = current();
    line.device().stop = .{ .context = job, .requested = &Job.stop };
    try job.progress("reading", 0, 0, 1);
    const read_from = now();
    const cut = try readWords(job, r.prompt);
    std.debug.print("image_engine: read {d} tokens in {d} ms\n", .{ switch (line) {
        .zimage => |p| p.id_count,
        .sdxl => |p| p.said[0].count,
    }, (now() - read_from) / std.time.ns_per_ms });
    if (cut) try say(.{ .note = .{ .id = r.id, .text = "The text is longer than the model reads: its end was left out." } });
    if (todo.wish.guidance.amount != 0) {
        const short_ = line.read(r.negative, true) catch |err| return switch (err) {
            error.TooLong => job.refuse(.input_too_large, "The text for what to leave out is too long."),
            error.NotText => job.refuse(.input_invalid, "The text for what to leave out has damaged letters."),
            else => err,
        };
        if (short_) try say(.{ .note = .{ .id = r.id, .text = "The text for what to leave out is longer than the model reads: its end was left out." } });
    }
    for (0..r.count) |i| {
        const item: u32 = @intCast(i + 1);
        var wish = todo.wish;
        wish.seed = r.seed +% i;
        var drawn: Drawn = .{ .item = item };
        if (todo.larger) |to| {
            var plan = wish.plan;
            if (todo.larger_steps != 0) plan.steps = todo.larger_steps;
            drawn.all = stepsFrom(plan, to, redrawn(todo.redraw));
        }
        try draw(job, wish, &drawn);
        var size = todo.size;
        if (todo.larger) |to| {
            try grow(job, threes(size.count()), size, to, todo.way);
            if (todo.larger_steps != 0) wish.plan.steps = todo.larger_steps;
            wish.latents = todo.way == .latents;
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
        if (todo.faces) try fixFaces(job, todo, wish, size, &drawn, i + 1 == r.count);
        var path: [2048]u8 = undefined;
        const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "{d}.png", .{ r.out, item }) catch return job.refuse(.internal, "The folder's name is too long.");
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
    told_cache: ?u32 = null,
};

/// One pass of the model; the picture is in `Static.rgba`.
fn draw(job: *Job, wish: limits.Wish, drawn: *Drawn) !void {
    const r = job.run;
    const line = current();
    const d = line.device();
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
        const before = .{ d.waited, d.copied };
        try line.step(s);
        drawn.done += 1;
        const whole = now() - start;
        const card_ns = d.waited - before[0];
        const copy_ns = d.copied - before[1];
        std.debug.print("image_engine: step {d}: {d} ms; waited for the card {d}, copied {d}, processor {d}\n", .{ drawn.done, whole / std.time.ns_per_ms, card_ns / std.time.ns_per_ms, copy_ns / std.time.ns_per_ms, (whole -| card_ns -| copy_ns) / std.time.ns_per_ms });
        try job.progress("making", drawn.done, all, item);
        if (on_processor and !told_time and drawn.done < all) {
            told_time = true;
            const left = whole * (all - drawn.done) / std.time.ns_per_s;
            try say(.{ .note = .{ .id = r.id, .text = if (left < 90) try std.fmt.bufPrint(&Static.message, "The processor takes {d} seconds for a step. The other steps of this picture take about {d} seconds.", .{ whole / std.time.ns_per_s, left }) else try std.fmt.bufPrint(&Static.message, "The processor takes {d} seconds for a step. The other steps of this picture take about {d} minutes.", .{ whole / std.time.ns_per_s, (left + 30) / 60 }) } });
        }
        if (r.preview and drawn.done < all) {
            const g = line.glance(&Static.rgba);
            const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "preview-{d}-{d:0>2}.png", .{ r.out, item, drawn.done }) catch return job.refuse(.internal, "The folder's name is too long.");
            try save(job, name, g.wide, g.high);
            try say(.{ .preview = .{ .id = r.id, .item = item, .path = name } });
        }
    }
    const made = now();
    job.told_ns = 0;
    try job.progress(if (drawn.all == 0) "decoding" else "enlarging", 0, 0, item);
    try line.finish(&Static.rgba);
    if (line == .zimage and wish.cache != 0 and !wish.parts) {
        const c = &Static.line.caches[0];
        std.debug.print("image_engine: {d} of {d} steps left out for the most part\n", .{ c.skipped, own });
        if (drawn.told_cache != c.skipped) try say(.{ .note = .{ .id = r.id, .text = try std.fmt.bufPrint(&Static.message, "Steps left out for the most part: {d} of {d}.", .{ c.skipped, own }) } });
        drawn.told_cache = c.skipped;
    }
    std.debug.print("image_engine: {d}x{d}, {d} steps in {d} ms, decoded in {d} ms, at most {d} MB\n", .{ wish.wide, wish.high, own, (made - from) / std.time.ns_per_ms, (now() - made) / std.time.ns_per_ms, d.peak >> 20 });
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
    std.debug.print("image_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]\n", .{});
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
        std.debug.print("image_engine: the manifest: {t}\n", .{err});
        try fail(null, .internal, "The engine's description can not be read.");
        return 1;
    };
    const half = @import("task_pool").fast() orelse @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    const usual: usize = if (on_processor) 16 else 8;
    try pool.start(@min(if (threads != 0) threads else usual, half, 16));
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
