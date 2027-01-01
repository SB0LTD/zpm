//! Speech with described and copied voices, dialogue and changed words, speech
//! with intensity (sound_engine_teller.sig), music
//! (sound_engine_music.sig), recordings in another voice
//! (sound_engine_voices.sig) and taken apart (sound_engine_stems.sig), sounds
//! and scenes from a description (sound_engine_scenes.sig), songs sung by
//! another voice (sound_engine_singer.sig), recordings in a voice that was
//! trained with RVC (sound_engine_rvc.sig), texts in a dialect of Arabic
//! (sound_engine_dialects.sig), on an NVIDIA card, and speech with feelings
//! (sound_engine_feelings.sig), on the processor, as a child
//! process: the protocol of src/core/media_protocol.sig on standard
//! input and output, logs on standard error.
//!
//!   sound_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]
//!
//! What it offers stands in its manifest, "sound_engine.media.json" beside
//! the program. The `path` of a model is a folder with model.safetensors,
//! audiovae.pth, tokenizer.json and config.json of VoxCPM2, or for music the
//! folder that the file of its part here describes. What stands about
//! a voice there is the description that the model gets. LoRA files lie in
//! the folder "loras" of the model. A path that is not absolute is below
//! --models.
//!
//! --card takes another card than the first, counted from 0. --processor
//! works without one; it is there for tests, a sentence takes many minutes.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const process = @import("sig_process");
const media = @import("media_protocol");
const stdio = @import("engine_stdio");
const wav = @import("wav");
const sound = @import("sound_gen");
const music = @import("sound_engine_music.sig");
const voices = @import("sound_engine_voices.sig");
const stems = @import("sound_engine_stems.sig");
const teller = @import("sound_engine_teller.sig");
const scenes = @import("sound_engine_scenes.sig");
const singer = @import("sound_engine_singer.sig");
const rvc = @import("sound_engine_rvc.sig");
const feelings = @import("sound_engine_feelings.sig");
const dialects = @import("sound_engine_dialects.sig");
const Pool = @import("task_pool").Pool;

pub const gen = sound.gen;
const System = gen.System;
const talk = sound.speaker;
const delivery = sound.delivery;
const Map = std.Io.File.MemoryMap;
const rate = talk.rate;
const frame_values = sound.voice.frame_values;
const max_loras = sound.lora.max_files;
/// Bytes of text one run speaks.
pub const max_prompt = 64 << 10;
/// Seconds of a recording whose words are changed.
const max_edit = 30;
/// Frames of a voice's own first piece that lead the next ones.
const led_by = 100;

var host: stdio.Host = undefined;
pub var io: std.Io = undefined;
pub var pool: Pool = .{};
pub var on_processor = false;
var card_number: u8 = 0;

pub fn now() u64 {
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

pub fn say(e: media.Event) !void {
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
            std.debug.print("sound_engine: a line longer than 1 MiB was passed over\n", .{});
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

/// The run under way. The networks ask it, on the main thread and between
/// their layers, whether to stop.
pub const Job = struct {
    run: *const media.Run,
    /// Which of `count` results is made.
    item: u32 = 1,
    cancelled: bool = false,
    /// `quit` came: nothing more is answered.
    leaving: bool = false,
    broken: bool = false,
    told_ns: u64 = 0,

    pub fn stop(raw: ?*anyopaque) bool {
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
    pub fn progress(job: *Job, phase: []const u8, done: u64, total: u64) !void {
        const t = now();
        if (done != total and job.told_ns != 0 and t - job.told_ns < 100 * std.time.ns_per_ms) return;
        job.told_ns = t;
        try say(.{ .progress = .{ .id = job.run.id, .phase = phase, .done = done, .total = total, .item = job.item } });
    }
    pub fn refuse(job: *const Job, code: media.Code, message: []const u8) anyerror {
        fail(job.run.id, code, message) catch |err| return err;
        return error.Told;
    }
};

// ── The model ───────────────────────────────────────────────────────────────

pub const Loaded = struct {
    /// Position in the manifest.
    which: ?usize = null,
    load_ms: u64 = 0,
    loras: [max_loras]Map = undefined,
    lora_count: usize = 0,
    /// What the run asked for when they were opened.
    lora_text: [2400]u8 = undefined,
    lora_len: usize = 0,
    maps: [6]Map = undefined,
    map_count: usize = 0,
    memory: ?[]align(4096) u8 = null,
    card: bool = false,
    speaker: bool = false,
    /// The converter of sound_engine_voices.sig.
    voices: bool = false,
    /// The separator of sound_engine_stems.sig.
    stems: bool = false,
    /// The speech of sound_engine_teller.sig.
    teller: bool = false,
    /// The sounds of sound_engine_scenes.sig.
    scenes: bool = false,
    /// The songs of sound_engine_singer.sig.
    singer: bool = false,
    /// The trained voices of sound_engine_rvc.sig.
    rvc: bool = false,
    /// The speech of sound_engine_feelings.sig.
    feelings: bool = false,
    /// The Arabic of sound_engine_dialects.sig.
    dialects: bool = false,

    pub fn drop(self: *Loaded) void {
        self.which = null;
        if (self.speaker) Static.speaker.close();
        self.speaker = false;
        if (self.voices) voices.close();
        self.voices = false;
        if (self.stems) stems.close();
        self.stems = false;
        if (self.teller) teller.close();
        self.teller = false;
        if (self.scenes) scenes.close();
        self.scenes = false;
        if (self.singer) singer.close();
        self.singer = false;
        if (self.rvc) rvc.close();
        self.rvc = false;
        if (self.feelings) feelings.close();
        self.feelings = false;
        if (self.dialects) dialects.close();
        self.dialects = false;
        if (self.card) Static.card.close();
        self.card = false;
        if (self.memory) |m| System.give(m);
        self.memory = null;
        for (self.maps[0..self.map_count]) |*m| m.destroy(io);
        self.map_count = 0;
        for (self.loras[0..self.lora_count]) |*m| m.destroy(io);
        self.lora_count = 0;
        self.lora_len = 0;
    }
};

/// Latents of a recording.
const Clip = [talk.max_reference * frame_values]f32;

pub const Static = struct {
    var argv: [32768]u8 = undefined;
    var models: [2048]u8 = undefined;
    var manifest_path: [2048]u8 = undefined;
    pub var manifest: media.Manifest = undefined;
    var manifest_words: [64 << 10]u8 = undefined;
    var path: [4096]u8 = undefined;
    pub var card: gen.device.Card = undefined;
    var speaker: sound.speaker.Speaker = undefined;
    pub var options: Options = undefined;
    var option_words: [8192]u8 = undefined;
    /// The settings beside a LoRA file.
    var beside: [64 << 10]u8 = undefined;
    var resampler: sound.sound_in.Resampler = undefined;
    var colours: [media_cast]Clip = undefined;
    var said: [media_cast]Clip = undefined;
    /// A piece as it was made, and after its speed was changed.
    var samples: [talk.max_frames * talk.frame_out]f32 = undefined;
    var altered: [2 * talk.max_frames * talk.frame_out]f32 = undefined;
    /// The recording that is changed, and what becomes of it.
    var source: [(max_edit + 1) * rate]f32 = undefined;
    var result: [(max_edit + 1) * rate + 2 * talk.max_frames * talk.frame_out]f32 = undefined;
    var message: [400]u8 = undefined;
    pub const no_memory: gen.device.Card.Memory = .{ .free = 0, .total = 0 };
};
const media_cast = sound.script.max_speakers;
var models_folder: []const u8 = "";
pub var loaded: Loaded = .{};

pub fn gigabytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1 << 30);
}
pub fn trouble() void {
    var room: [1400]u8 = undefined;
    std.debug.print("sound_engine: {s}\n", .{Static.card.trouble(&room)});
}
pub fn print(comptime form: []const u8, x: anytype) []const u8 {
    return std.fmt.bufPrint(&Static.message, form, x) catch "The engine failed.";
}
/// At most 60 letters of a file's name, from its end.
fn tail(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    var from = name.len -| 60;
    // Not from the middle of a letter.
    while (from < name.len and name[from] & 0xc0 == 0x80) from += 1;
    return name[from..];
}

/// Maps files of a model's folder into memory. `loaded` keeps them.
pub fn openFiles(job: *const Job, folder: []const u8, names: []const []const u8, bytes: [][]const u8) !void {
    for (names, bytes) |name, *b| {
        var room: [4200]u8 = undefined;
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{s}", .{ folder, name }) catch return job.refuse(.internal, "The folder's name is too long.");
        loaded.maps[loaded.map_count] = gen.mapFile(io, path) catch |err| {
            std.debug.print("sound_engine: {s}: {t}\n", .{ path, err });
            return if (err == error.FileNotFound) job.refuse(.model_missing, print("The model's file {s} is missing.", .{name})) else job.refuse(.model_invalid, print("The model's file {s} can not be read.", .{name}));
        };
        b.* = loaded.maps[loaded.map_count].memory;
        loaded.map_count += 1;
    }
}
pub fn folderOf(job: *const Job, which: usize) ![]const u8 {
    const m = &Static.manifest.models.items[which];
    return if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else std.fmt.bufPrint(&Static.path, "{s}" ++ sep ++ "{s}", .{ models_folder, m.path }) catch return job.refuse(.internal, "The folder's name is too long.");
}
/// Opens the card; `loaded` keeps it.
pub fn openCard(job: *const Job) !void {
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
}
/// Whether to take 8 bits: by the user's word, or as the memory allows.
pub fn eightBits(job: *const Job, way: talk.Way, large: u64, small: u64) !bool {
    const free = (Static.card.memory() catch Static.no_memory).free -| talk.spare;
    std.debug.print("sound_engine: {s}, {d} MB can be had; 16 bits need {d}, 8 bits {d}\n", .{ Static.card.name, free >> 20, large >> 20, small >> 20 });
    const eight = way == .eight or (way == .automatic and large > free);
    const need = if (eight) small else large;
    if (need > free) return job.refuse(.out_of_memory, if (eight)
        print("This needs {d:.1} GB of the graphics card's memory, and {d:.1} GB can be had. Close what else uses it, such as a chat model.", .{ gigabytes(need), gigabytes(free) })
    else
        print("With 16 bits this needs {d:.1} GB of the graphics card's memory, and {d:.1} GB can be had. With 8 bits it needs {d:.1} GB.", .{ gigabytes(need), gigabytes(free), gigabytes(small) }));
    return eight;
}

/// Loads what the run needs, if it is not there. Also tells what went wrong.
fn ready(job: *Job, which: usize) !void {
    const o = &Static.options;
    const way = choice(memories, o.memory) orelse return job.refuse(.unsupported_option, "The model has no such way to use the memory.");
    const loras = std.mem.trim(u8, o.loras, " ;\r\n\t");
    if (loaded.which == which and std.mem.eql(u8, loras, loaded.lora_text[0..loaded.lora_len]) and (way == .automatic or (way == .eight) == Static.speaker.eight)) return;
    loaded.drop();
    errdefer loaded.drop();
    const from = now();
    const folder = try folderOf(job, which);
    var bytes: [4][]const u8 = undefined;
    try openFiles(job, folder, &.{ "tokenizer.json", "config.json", "model.safetensors", "audiovae.pth" }, &bytes);
    try openLoras(job, loras, folder, &Static.speaker.lora, Static.manifest.models.items[which].id, sound.voice.Voice.shapeOf);
    try say(.{ .loading = .{ .fraction = 0 } });

    // How much it needs is known before a byte is sent.
    const s = &Static.speaker;
    const large = s.need(&pool, false);
    const small = s.need(&pool, true);
    var eight = way == .eight;
    if (on_processor) {
        loaded.memory = System.take(@intCast(if (eight) small.whole else large.whole)) catch return job.refuse(.out_of_memory, "There is not enough memory for this model.");
    } else {
        try openCard(job);
        eight = try eightBits(job, way, large.whole, small.whole);
    }
    s.open(.{ .tokenizer = bytes[0], .config = bytes[1], .model = bytes[2], .coder = bytes[3] }, &pool, if (on_processor) null else &Static.card, loaded.memory orelse &.{}, eight) catch |err| return unloaded(job, err);
    loaded.speaker = true;
    s.device.stop = .{ .context = job, .requested = &Job.stop };
    var tell: Tell = .{ .job = job, .loading = true };
    s.load(.{ .context = &tell, .say = &Tell.say }) catch |err| return unloaded(job, err);
    keepLoras(loras);
    loaded.which = which;
    loaded.load_ms = (now() - from) / std.time.ns_per_ms;
    try sayReady();
    if (way == .automatic and eight) try say(.{ .note = .{ .id = job.run.id, .text = "The graphics card has too little free memory for the model as it was made, so its numbers were shortened to 8 bits." } });
}
fn unloaded(job: *Job, err: anyerror) anyerror {
    switch (err) {
        error.Cancelled => return err,
        error.Card => {
            trouble();
            return job.refuse(.device_unavailable, "The graphics card can not be used right now.");
        },
        // Something else took it meanwhile.
        error.OutOfMemory => return job.refuse(.out_of_memory, print("This needs {d:.1} GB of memory, and so much can not be had now.", .{gigabytes(Static.speaker.whole)})),
        else => {
            std.debug.print("sound_engine: {t}: {s}: {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
            return job.refuse(.model_invalid, print("The model's file {s} is damaged or of another kind. Download it again.", .{gen.weights.file_name}));
        },
    }
}

/// The build in use, for the app to show.
fn sayReady() !void {
    const s = &Static.speaker;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    var room: [2][64]u8 = undefined;
    const list = [_]media.Event.Fact{
        .{ .name = "Runs on", .value = if (on_processor) "the processor, for tests" else Static.card.name },
        .{ .name = "Numbers", .value = if (s.eight) "8 bits, shortened while loading" else "16 bits, as the model was made" },
        .{ .name = "Memory set aside", .value = std.fmt.bufPrint(&room[0], "{d:.1} GB", .{gigabytes(s.whole)}) catch unreachable },
        .{ .name = "LoRA", .value = if (s.lora.n == 0) "none" else std.fmt.bufPrint(&room[1], "{d}, added while loading", .{s.lora.n}) catch unreachable },
    };
    for (list) |x| facts.add(x) catch unreachable;
    try say(.{ .ready = .{ .model = Static.manifest.models.items[loaded.which.?].id, .load_ms = loaded.load_ms, .facts = facts } });
}

/// "name 0.8; other 1": files with or without a folder, or folders as the
/// model's own trainer or sbai's writes them, each with a strength, 1 if none
/// is said. `own`: what this model is called in adapters; `known`: its
/// matrices.
pub fn openLoras(job: *Job, all: []const u8, folder: []const u8, l: *sound.lora.Lora, own: []const u8, comptime shapeOf: fn ([]const u8) ?[2]u64) !void {
    l.n = 0;
    if (all.len > loaded.lora_text.len) return job.refuse(.unsupported_option, "The names of the LoRA files are too long.");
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
        if (l.n == max_loras) return job.refuse(.unsupported_option, std.fmt.comptimePrint("At most {d} LoRA files can be used together.", .{max_loras}));
        const end = ".safetensors";
        if (std.ascii.endsWithIgnoreCase(name, end)) name = name[0 .. name.len - end.len];
        var room: [4200]u8 = undefined;
        const base = (if (std.fs.path.isAbsolute(name)) std.fmt.bufPrint(&room, "{s}", .{name}) else std.fmt.bufPrint(&room, "{s}" ++ sep ++ "loras" ++ sep ++ "{s}", .{ folder, name })) catch return job.refuse(.unsupported_option, "The names of the LoRA files are too long.");
        const map = try openLora(job, base, name);
        loaded.loras[loaded.lora_count] = map;
        loaded.lora_count += 1;
        l.open(map.memory, settingsOf(base), strength, own, shapeOf) catch |err| return switch (err) {
            error.TaughtToOther => job.refuse(.unsupported_option, print("The LoRA {s} was taught to {s} and does not suit {s}. Choose that model, or take the LoRA off the list.", .{ tail(name), nameOf(sound.lora.Lora.taughtTo(map.memory).?), nameOf(own) })),
            error.NotForThis => job.refuse(.unsupported_option, print("The LoRA {s} was made for another model.", .{tail(name)})),
            else => job.refuse(.model_invalid, print("The LoRA {s} is damaged.", .{tail(name)})),
        };
    }
}
/// What the app calls a model; for one that is not here, what the file says.
fn nameOf(id: []const u8) []const u8 {
    for (Static.manifest.models.slice()) |*m| if (std.mem.eql(u8, m.id, id)) return m.name;
    return id[0..@min(id.len, 60)];
}
/// Which of them are in the model that was just loaded.
pub fn keepLoras(text: []const u8) void {
    @memcpy(loaded.lora_text[0..text.len], text);
    loaded.lora_len = text.len;
}
/// NAME.safetensors, or NAME\lora_weights.safetensors, or a folder of PEFT's.
fn openLora(job: *Job, base: []const u8, name: []const u8) !Map {
    for ([_][]const u8{ ".safetensors", sep ++ "lora_weights.safetensors", sep ++ "adapter_model.safetensors" }) |end| {
        var room: [4400]u8 = undefined;
        return gen.mapFile(io, std.fmt.bufPrint(&room, "{s}{s}", .{ base, end }) catch continue) catch continue;
    }
    return job.refuse(.model_missing, print("The LoRA {s} is not there.", .{tail(name)}));
}
/// lora_config.json or adapter_config.json in the folder of the file, or in
/// the folder of that name.
fn settingsOf(base: []const u8) []const u8 {
    for ([_][]const u8{ base, std.fs.path.dirname(base) orelse base }) |folder| for ([_][]const u8{ "lora_config.json", "adapter_config.json" }) |file| {
        var room: [4400]u8 = undefined;
        const path = std.fmt.bufPrint(&room, "{s}" ++ sep ++ "{s}", .{ folder, file }) catch continue;
        const got = std.Io.Dir.cwd().readFile(io, path, &Static.beside) catch continue;
        // Cut off: not all of it was read.
        if (got.len < Static.beside.len) return got;
    };
    return "";
}

// ── The model's own settings ────────────────────────────────────────────────

pub const Options = struct {
    style: []const u8 = "",
    copy: []const u8 = "",
    memory: []const u8 = "",
    loras: []const u8 = "",
    steps: ?f64 = null,
    guidance: ?f64 = null,
    temperature: ?f64 = null,
    /// Seconds; 0: as long as the text needs.
    longest: ?f64 = null,
    /// Half tones.
    pitch: ?f64 = null,
    /// How fast changed words are spoken.
    pace: ?f64 = null,
    // Music.
    planning: []const u8 = "",
    describe: ?bool = null,
    sung: []const u8 = "",
    key: []const u8 = "",
    metre: []const u8 = "",
    method: []const u8 = "",
    /// Beats a minute; 0: open.
    tempo: ?f64 = null,
    shift: ?f64 = null,
    // Changed voices.
    match: ?bool = null,
    similarity: ?f64 = null,
    clarity: ?f64 = null,
    /// Lengths of the recording.
    length: ?f64 = null,
    /// Which of the voices that nobody has; 0: the run's seed says it.
    made_voice: ?f64 = null,
    // Recordings taken apart.
    overlap: ?bool = null,
    piece: []const u8 = "",
    // Speech with intensity.
    intensity: ?f64 = null,
    top_p: ?f64 = null,
    min_p: ?f64 = null,
    repetition: ?f64 = null,
    // Scenes and sounds: what else is heard.
    scene: []const u8 = "",
    speaker: []const u8 = "",
    sounds: []const u8 = "",
    background: []const u8 = "",
    place: []const u8 = "",
    // Voices trained with RVC: their files, and how they are used.
    voice_model: []const u8 = "",
    voice_index: []const u8 = "",
    blend: ?f64 = null,
    protect: ?f64 = null,
    envelope: ?f64 = null,
    speaker_number: ?f64 = null,
    // Arabic.
    dialect: []const u8 = "",
};
const Copy = enum { automatic, exactly, colour, instructed };
const copies = [_]struct { []const u8, Copy }{ .{ "Automatic", .automatic }, .{ "Exactly, with its words", .exactly }, .{ "Only the sound of the voice", .colour }, .{ "By instruction", .instructed } };
pub const memories = [_]struct { []const u8, talk.Way }{ .{ "Automatic", .automatic }, .{ "16 bits", .sixteen }, .{ "8 bits", .eight } };
/// The first one if nothing was said.
pub fn choice(list: anytype, name: []const u8) ?@TypeOf(list[0][1]) {
    if (name.len == 0) return list[0][1];
    return for (list) |x| {
        if (std.mem.eql(u8, x[0], name)) break x[1];
    } else null;
}
fn optionOf(m: *const media.Model, id: []const u8) ?*const media.Option {
    return for (m.options.slice()) |*o| {
        if (std.mem.eql(u8, o.id, id)) break o;
    } else null;
}
fn readOptions(job: *Job, m: *const media.Model) !void {
    const o = &Static.options;
    o.* = .{};
    const json = job.run.options.json;
    if (json.len != 0) {
        var room: media.Room = .{ .buf = &Static.option_words };
        media.shape.parse(Options, o, json, &room) catch return job.refuse(.unsupported_option, "One of the model's own settings can not be read.");
        if (!known(m, json)) return job.refuse(.unsupported_option, "This model does not have one of the settings that were sent.");
    }
    // What was not sent is as the description says.
    inline for (comptime std.meta.fieldNames(Options)) |name| if (@FieldType(Options, name) == ?f64) {
        const own = optionOf(m, name);
        const x = &@field(o, name);
        if (x.* == null) {
            x.* = if (own) |y| y.usual else null;
        } else if (own) |y| if (!(x.*.? >= y.min and x.*.? <= y.max)) return job.refuse(.unsupported_option, print("{s} lies between {d} and {d}.", .{ y.name, y.min, y.max }));
    };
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
        if (optionOf(m, object[start + 1 .. end]) == null) return false;
    }
    return true;
}
/// Times as high for so many half tones.
pub fn higher(half_tones: f64) f64 {
    return std.math.pow(f64, 2, half_tones / 12);
}
fn wish(seed: u64) talk.Wish {
    const o = &Static.options;
    const usual: talk.Wish = .{};
    return .{
        .seed = seed,
        .steps = if (o.steps) |x| @intFromFloat(@max(1, @min(x, sound.brain.max_steps))) else usual.steps,
        .guidance = if (o.guidance) |x| @floatCast(x) else usual.guidance,
        .temperature = if (o.temperature) |x| @floatCast(x) else usual.temperature,
    };
}

// ── Runs ────────────────────────────────────────────────────────────────────

/// What the networks tell while they work, as lines for the app.
const Tell = struct {
    job: *Job,
    loading: bool = false,
    phase: []const u8 = "speaking",
    /// A part of `total` is being made.
    from: u64 = 0,
    part: u64 = 1,
    total: u64 = 1,

    fn say(raw: *anyopaque, done: u64, all: u64) error{Cancelled}!void {
        const t: *Tell = @ptrCast(@alignCast(raw));
        t.tell(done, all) catch {
            t.job.broken = true;
            return error.Cancelled;
        };
    }
    fn tell(t: *Tell, done: u64, all: u64) !void {
        if (!t.loading) return t.job.progress(t.phase, @min(t.total, t.from + t.part * done / @max(1, all)), t.total);
        const time = now();
        if (time - t.job.told_ns < 100 * std.time.ns_per_ms) return;
        t.job.told_ns = time;
        try host.write(try media.writeEvent(&line_out, .{ .loading = .{ .fraction = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(@max(1, all))) } }));
    }
    fn watch(t: *Tell) talk.Watch {
        return .{ .context = t, .say = &Tell.say };
    }
};

fn work(job: *Job) !void {
    const r = job.run;
    const which = for (Static.manifest.models.slice(), 0..) |*m, i| {
        if (std.mem.eql(u8, m.id, r.model)) break i;
    } else return job.refuse(.unsupported_option, "This engine has no such model.");
    const m = &Static.manifest.models.items[which];
    if (!m.can(r.task) or r.workflow != .create) return job.refuse(.unsupported_option, "This model can not do this.");
    try readOptions(job, m);
    if (feelings.isOne(m)) return feelings.work(job, which);
    if (r.feeling) |*f| if (!f.none()) return job.refuse(.unsupported_option, "This model does not speak with chosen feelings.");
    if (scenes.isOne(m)) return scenes.work(job, which);
    if (singer.isOne(m)) return singer.work(job, which);
    if (rvc.isOne(m)) return rvc.work(job, which);
    if (dialects.isOne(m)) return dialects.work(job, which);
    if (r.task == .music) return music.work(job, which);
    if (r.task == .convert and !m.present_words) return voices.work(job, which);
    if (r.task == .separate) return stems.work(job, which);
    if (teller.isOne(m)) return teller.work(job, which);
    if (r.load_only) return ready(job, which);
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    if (r.language.len != 0) return job.refuse(.unsupported_option, "This model finds the language in the text by itself.");
    if (r.prompt.len > max_prompt or r.voice_text.len > max_prompt / 8) return job.refuse(.input_too_large, "The text is too long for one recording.");
    switch (r.task) {
        .speech => try speak(job, which),
        .edit_speech => try edit(job, which),
        else => return job.refuse(.unsupported_option, "This model can not do this."),
    }
}

/// One of the voices of a run.
const Who = struct {
    style: []const u8 = "",
    colour: []const f32 = &.{},
    said: []const f32 = &.{},
    words: []const u8 = "",
};

/// A recording from a file. The map stays open while it is read.
pub const Recording = struct {
    map: Map,
    source: sound.sound_in.Source,

    pub fn open(job: *const Job, path: []const u8) !Recording {
        var map = gen.mapFile(io, path) catch return job.refuse(.input_invalid, "The recording can not be opened.");
        errdefer map.destroy(io);
        const source = sound.sound_in.Source.open(map.memory) catch |err| return job.refuse(.input_invalid, switch (err) {
            error.Empty => "The recording is empty.",
            error.Unsupported => "The recording is a WAV file of a kind this engine can not read.",
            else => "The recording is not a WAV file.",
        });
        return .{ .map = map, .source = source };
    }
    pub fn close(self: *Recording) void {
        self.map.destroy(io);
    }
    pub fn seconds(self: *const Recording) f64 {
        return @as(f64, @floatFromInt(self.source.frames)) / @as(f64, @floatFromInt(self.source.rate));
    }
    /// For `delivery.atRate`.
    pub fn at(self: *const Recording, i: i64) f32 {
        if (i < 0 or i >= self.source.frames) return 0;
        const n = self.source.info.frameBytes();
        return self.source.info.mono(self.source.data[@as(usize, @intCast(i)) * n ..][0..n]);
    }
};
pub fn filled(text: []const u8) bool {
    return std.mem.trim(u8, text, " \r\n\t").len != 0;
}

fn speak(job: *Job, which: usize) !void {
    const r = job.run;
    const m = &Static.manifest.models.items[which];
    const o = &Static.options;
    // Everything that can be wrong with the run first: loading takes time.
    if (!filled(r.prompt)) return job.refuse(.input_invalid, "There is no text to speak.");
    if (r.source.len != 0 or r.ranges.n != 0) return job.refuse(.unsupported_option, "Speaking a text takes no recording to change.");
    const speed = r.speed orelse 1;
    if (!(speed >= m.min_speed and speed <= m.max_speed)) return job.refuse(.unsupported_option, print("The speed lies between {d} and {d}.", .{ m.min_speed, m.max_speed }));
    const copy = choice(copies, o.copy) orelse return job.refuse(.unsupported_option, "The model has no such way to copy a voice.");
    const cast_n = @max(1, r.cast.n);
    if (cast_n > @min(m.max_cast, media_cast) and r.cast.n != 0) return job.refuse(.unsupported_option, "This model has not so many speakers.");
    const speakers = sound.script.speakers(r.prompt);
    if (r.cast.n != 0 and speakers > cast_n) return job.refuse(.input_invalid, print("The text has a speaker {d}, but only {d} voices were chosen.", .{ speakers, cast_n }));

    var cast: [media_cast]media.Speaker = @splat(.{});
    if (r.cast.n == 0) cast[0] = .{ .voice = r.voice, .voice_file = r.voice_file, .voice_text = r.voice_text } else @memcpy(cast[0..cast_n], r.cast.slice());
    var who: [media_cast]Who = @splat(.{});
    var styles: [media_cast][4096]u8 = undefined;
    var files: [media_cast]?Recording = @splat(null);
    defer for (&files) |*f| if (f.*) |*x| x.close();
    var ways: [media_cast]Copy = @splat(.colour);
    for (cast[0..cast_n], who[0..cast_n], styles[0..cast_n], files[0..cast_n], ways[0..cast_n]) |*c, *w, *room, *f, *way| {
        var description: []const u8 = "";
        if (c.voice.len != 0) {
            if (c.voice_file.len != 0) return job.refuse(.unsupported_option, "A speaker has one voice: a named one or a recording.");
            description = for (m.voices.slice()) |*v| {
                if (std.mem.eql(u8, v.id, c.voice)) break v.about;
            } else return job.refuse(.unsupported_option, "This model has no such voice.");
        }
        const both = description.len != 0 and filled(o.style);
        w.style = std.fmt.bufPrint(room, "{s}{s}{s}", .{ description, if (both) ", " else "", o.style }) catch return job.refuse(.input_too_large, "The description is too long.");
        if (c.voice_file.len == 0) continue;
        f.* = try Recording.open(job, c.voice_file);
        const long = f.*.?.seconds() > 30;
        way.* = copy;
        switch (copy) {
            .automatic => way.* = if (filled(c.voice_text) and !filled(o.style) and !long) .exactly else .colour,
            .exactly => {
                if (!filled(c.voice_text)) return job.refuse(.input_invalid, "To copy a voice exactly the words of its recording are needed. Add them, or copy only the sound of the voice.");
                if (filled(o.style)) return job.refuse(.unsupported_option, "A voice that is copied exactly keeps its own way to speak. Choose \"By instruction\" for another one.");
                if (long) return job.refuse(.input_too_large, "To copy a voice exactly its recording has at most 30 seconds.");
            },
            .colour => {},
            .instructed => if (!filled(o.style)) return job.refuse(.input_invalid, "Say how the copied voice shall speak."),
        }
    }

    var output: Output = undefined;
    try output.begin(job, "speech");
    defer output.leave();
    try ready(job, which);
    const s = &Static.speaker;
    for (cast[0..cast_n], who[0..cast_n], files[0..cast_n], ways[0..cast_n], 0..) |*c, *w, *f, way, i| if (f.*) |*x| {
        try job.progress("listening", i, cast_n);
        Static.resampler.init(x.source);
        w.colour = try s.listen(&Static.resampler, x.source.samples(), false, &Static.colours[i]);
        if (way == .exactly) {
            w.said = try s.listen(&Static.resampler, x.source.samples(), true, &Static.said[i]);
            w.words = c.voice_text;
        }
        if (x.seconds() > 30) try say(.{ .note = .{ .id = r.id, .text = "Of the voice's recording the first 30 seconds were used." } });
        if (copy == .automatic and way == .colour and filled(c.voice_text) and filled(o.style)) try say(.{ .note = .{ .id = r.id, .text = "As there is a style, only the sound of the voice was taken from its recording, not its way to speak." } });
    };

    const pitch = higher(o.pitch orelse 0);
    // Frames that may still be made.
    var left: ?u64 = null;
    if (o.longest) |x| if (x > 0) {
        left = @intFromFloat(@max(1, @floor(x * speed * talk.frames_per_second)));
    };
    var doubtful: u32 = 0;
    var cut = false;
    var number: u64 = 0;
    var tell: Tell = .{ .job = job, .total = r.prompt.len };
    var turns: sound.script.Turns = .{ .text = r.prompt };
    var alone: ?sound.script.Turn = .{ .speaker = 1, .text = r.prompt };
    all: while (if (r.cast.n != 0) turns.next() else alone) |turn| {
        alone = null;
        const w = &who[turn.speaker - 1];
        var cutter: sound.text.Cutter = .of(turn.text);
        while (cutter.next()) |piece| : (number += 1) {
            if (left) |n| if (n == 0) {
                cut = true;
                break :all;
            };
            tell.from = @intFromPtr(piece.text.ptr) - @intFromPtr(r.prompt.ptr);
            tell.part = piece.text.len;
            var what = wish(r.seed +% number);
            what.most = left orelse 0;
            const got = s.say(piece.text, .{ .style = w.style, .colour = w.colour, .said = w.said, .words = w.words }, what, tell.watch()) catch |err| return switch (err) {
                error.TooLong => job.refuse(.input_too_large, "The recording's words and a sentence of the text are too long together."),
                error.NotText => job.refuse(.input_invalid, "The text has letters that can not be read."),
                else => err,
            };
            const frames = got.frames.len / frame_values;
            doubtful += @intFromBool(!got.sure and !got.cut);
            if (left) |*n| n.* -= @min(n.*, frames);
            var heard = delivery.trim(try s.play(w.said, got.frames, &Static.samples), rate / 25);
            // A voice without a recording stays the same for the whole text.
            if (w.colour.len == 0) {
                const kept = got.frames[0..@min(got.frames.len, led_by * frame_values)];
                @memcpy(Static.colours[turn.speaker - 1][0..kept.len], kept);
                w.colour = Static.colours[turn.speaker - 1][0..kept.len];
            }
            if (speed != 1 or pitch != 1) heard = delivery.alter(heard, rate, speed, pitch, &Static.altered);
            try output.add(heard);
            if (got.cut) {
                cut = true;
                break :all;
            }
            try output.silence(@as(usize, piece.pause_ms) * rate / 1000);
        }
    }
    if (output.at == wav.HEADER_BYTES) return job.refuse(.input_invalid, "There is nothing in the text that can be spoken.");
    if (doubtful != 0) try say(.{ .note = .{ .id = r.id, .text = print("{d} of the text's pieces may be spoken wrongly: listen to them, or try another seed.", .{doubtful}) } });
    try output.end(cut);
}

/// Changes words of a recording, or how a part of it is spoken. What is not
/// marked stays as it was, sample for sample at 48 kHz.
fn edit(job: *Job, which: usize) !void {
    const r = job.run;
    const m = &Static.manifest.models.items[which];
    const o = &Static.options;
    if (r.cast.n != 0 or r.voice.len != 0 or r.voice_file.len != 0) return job.refuse(.unsupported_option, "Changed words are spoken with the voice of the recording.");
    if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to change.");
    if (r.ranges.n > m.max_ranges) return job.refuse(.unsupported_option, print("At most {d} parts can be changed together.", .{m.max_ranges}));
    const changed = sound.text.change(r.voice_text, r.prompt);
    const new_words = changed.was.len != 0 or changed.now.len != 0;
    const pace = o.pace orelse 1;
    const pitch = higher(o.pitch orelse 0);
    if (!new_words and pace == 1 and pitch == 1) return job.refuse(.input_invalid, "Nothing was changed: write other words, or choose another speed or pitch.");
    if (new_words) {
        if (!filled(r.voice_text)) return job.refuse(.input_invalid, "Write also what the recording says now: the change is found by comparing both.");
        if (r.ranges.n > 1) return job.refuse(.unsupported_option, "Words can be changed in one marked part at a time.");
        if (changed.now.len == 0 and r.ranges.n == 0) return job.refuse(.input_invalid, "To take words away, mark the part where they are spoken.");
    }
    var file = try Recording.open(job, r.source);
    defer file.close();
    if (file.seconds() > max_edit) return job.refuse(.input_too_large, std.fmt.comptimePrint("The recording has at most {d} seconds.", .{max_edit}));
    const old = delivery.atRate(&file, file.source.frames, file.source.rate, rate, &Static.source);

    // The parts in samples, in order and apart.
    var parts: [8][2]usize = undefined;
    for (r.ranges.slice(), parts[0..r.ranges.n], 0..) |x, *p, i| {
        const from = place(x.from);
        const to = @min(old.len, place(x.to));
        if (from > to or (from == to and !new_words) or (i != 0 and from < parts[i - 1][1])) return job.refuse(.input_invalid, "A marked part is empty, lies outside the recording or over another one.");
        p.* = .{ @intCast(from), @intCast(to) };
    }
    var n: usize = 0;
    const out = &Static.result;
    const lap = rate / 100;
    var sure = true;
    var output: Output = undefined;
    try output.begin(job, "edited");
    defer output.leave();
    if (!new_words) {
        // Nothing marked: all of it.
        if (r.ranges.n == 0) parts[0] = .{ 0, old.len };
        const some = parts[0..@max(1, r.ranges.n)];
        var at: usize = 0;
        for (some, 0..) |p, i| {
            try job.progress("changing", i, some.len);
            n = delivery.join(out, n, old[at - @min(at, lap) .. p[0]], if (at == 0) 0 else lap);
            // (a little more on both sides, which the joins take away again)
            const from = p[0] - @min(p[0], lap);
            n = delivery.join(out, n, delivery.alter(old[from..p[1]], rate, pace, pitch, &Static.altered), if (p[0] == 0) 0 else lap);
            at = p[1];
        }
        n = delivery.join(out, n, old[at - @min(at, lap) ..], if (at == 0) 0 else lap);
    } else if (changed.now.len == 0) {
        n = delivery.join(out, 0, old[0..parts[0][0]], 0);
        n = delivery.join(out, n, old[parts[0][1]..], lap);
    } else {
        try ready(job, which);
        const s = &Static.speaker;
        try job.progress("listening", 0, 1);
        Static.resampler.init(file.source);
        const there = file.source.samples();
        var how: talk.Manner = .{ .colour = try s.listen(&Static.resampler, there, false, &Static.colours[0]) };
        const marked = r.ranges.n != 0;
        // The new words go on from what is said before them.
        const lead = if (marked) parts[0][0] / (rate / sound.sound_in.RATE) else there;
        const words_before = if (marked) changed.before else r.voice_text;
        if (words_before.len != 0 and lead >= sound.sound_in.RATE / 2) {
            how.said = try s.listen(&Static.resampler, lead, true, &Static.said[0]);
            how.words = words_before;
        }
        var tell: Tell = .{ .job = job, .total = 100, .part = 100 };
        const got = s.say(if (marked) changed.now else r.prompt, how, wish(r.seed), tell.watch()) catch |err| return switch (err) {
            error.TooLong => job.refuse(.input_too_large, "The text is too long for one recording."),
            error.NotText => job.refuse(.input_invalid, "The text has letters that can not be read."),
            else => err,
        };
        sure = got.sure;
        // Silence at the ends would tear the sentence apart.
        const spoken = delivery.trim(try s.play(how.said, got.frames, &Static.samples), if (marked) rate / 50 else rate / 10);
        const heard = delivery.alter(spoken, rate, pace, pitch, &Static.altered);
        const is = delivery.loudness(heard);
        if (is > 0) {
            const by = std.math.clamp(delivery.loudness(old) / is, 0.5, 2);
            for (heard) |*x| x.* *= by;
        }
        if (marked) {
            n = delivery.join(out, 0, old[0..parts[0][0]], 0);
            n = delivery.join(out, n, heard, lap);
            n = delivery.join(out, n, old[parts[0][1]..], lap);
        } else {
            n = delivery.join(out, 0, heard, 0);
            try say(.{ .note = .{ .id = r.id, .text = "No part was marked, so the whole text was spoken again. Mark the part to change to keep the rest as it was." } });
        }
    }
    try output.add(out[0..n]);
    if (!sure) try say(.{ .note = .{ .id = r.id, .text = "The new words may be spoken wrongly: listen to them, or try another seed." } });
    try output.end(false);
}

/// The sample of a time; times past any recording are all the same.
fn place(ms: u64) u64 {
    const most: u64 = (max_edit + 1) * 1000;
    return @as(u64, @min(ms, most)) * rate / 1000;
}

/// The result as a WAV file, written while it grows.
pub const Output = struct {
    job: *const Job,
    /// With two, samples are left and right in turn.
    channels: u16 = 1,
    rate: u32 = rate,
    file: std.Io.File,
    open: bool,
    at: u64,
    name: []const u8,
    /// Which of several results it is: "vocals".
    part: []const u8 = "",
    /// Holds `name`: an output stays where it was begun.
    path: [2048]u8 = undefined,

    var pcm: [16 << 10]i16 = undefined;

    pub fn begin(self: *Output, job: *const Job, name: []const u8) !void {
        const full = std.fmt.bufPrint(&self.path, "{s}" ++ sep ++ "{s}.wav", .{ job.run.out, name }) catch return job.refuse(.internal, "The folder's name is too long.");
        const file = std.Io.Dir.cwd().createFile(io, full, .{ .exclusive = true }) catch |err| {
            std.debug.print("sound_engine: {s}: {t}\n", .{ full, err });
            return job.refuse(.internal, "The recording can not be written.");
        };
        self.job = job;
        self.channels = 1;
        self.rate = rate;
        self.file = file;
        self.at = wav.HEADER_BYTES;
        self.name = full;
        self.part = "";
        self.open = true;
    }
    /// Still open here means refused or stopped: nothing half made stays.
    pub fn leave(self: *Output) void {
        if (!self.open) return;
        self.file.close(io);
        self.open = false;
        std.Io.Dir.cwd().deleteFile(io, self.name) catch {};
    }
    pub fn add(self: *Output, x: []const f32) !void {
        var done: usize = 0;
        while (done < x.len) {
            const k = @min(pcm.len, x.len - done);
            for (x[done..][0..k], pcm[0..k]) |v, *y| y.* = @intFromFloat(@round(std.math.clamp(v, -1, 1) * 32767));
            try self.put(pcm[0..k]);
            done += k;
        }
    }
    pub fn silence(self: *Output, samples: usize) !void {
        var left = samples;
        while (left != 0) {
            const k = @min(pcm.len, left);
            @memset(pcm[0..k], 0);
            try self.put(pcm[0..k]);
            left -= k;
        }
    }
    fn put(self: *Output, x: []const i16) !void {
        self.file.writePositionalAll(io, std.mem.sliceAsBytes(x), self.at) catch return self.job.refuse(.no_space, "The recording can not be written: the disk may be full.");
        self.at += x.len * 2;
    }
    pub fn end(self: *Output, cut: bool) !void {
        return self.endWith(self.job.run.seed, cut);
    }
    pub fn endWith(self: *Output, seed: u64, cut: bool) !void {
        var header: [wav.HEADER_BYTES]u8 = undefined;
        _ = try wav.write(&header, .{ .sample_rate = self.rate, .channels = self.channels }, &.{});
        std.mem.writeInt(u32, header[4..8], @intCast(self.at - 8), .little);
        std.mem.writeInt(u32, header[40..44], @intCast(self.at - wav.HEADER_BYTES), .little);
        self.file.writePositionalAll(io, &header, 0) catch return self.job.refuse(.no_space, "The recording can not be written.");
        self.file.close(io);
        self.open = false;
        try say(.{ .result = .{ .id = self.job.run.id, .item = self.job.item, .kind = .audio, .path = self.name, .seed = seed, .name = self.part, .cut = cut } });
    }
};

fn serve() !void {
    const S = struct {
        var line: [media.max_line]u8 = undefined;
        var run: media.Run = undefined;
    };
    while (try nextLine(&S.line, true)) |line| {
        if (line.len == 0) continue;
        var room: media.Room = .{ .buf = words[0..media.max_line] };
        switch (media.readRequest(line, &S.run, &room) catch |err| {
            std.debug.print("sound_engine: a line was not understood: {t}\n", .{err});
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
                std.debug.print("sound_engine: {t}\n", .{err});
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
    return beside(out, ".media.json");
}
/// The program's own path with another ending.
pub fn beside(out: []u8, ending: []const u8) ![]const u8 {
    if (comptime @import("builtin").os.tag == .macos) {
        var own: [std.fs.max_path_bytes]u8 = undefined;
        return std.fmt.bufPrint(out, "{s}{s}", .{own[0..try std.process.executablePath(io, &own)], ending});
    }
    var wide: [1024]u16 = undefined;
    const n = GetModuleFileNameW(null, &wide, wide.len);
    if (n == 0 or n == wide.len) return error.NoPath;
    var name: [3 * 1024]u8 = undefined;
    const path = name[0..std.unicode.wtf16LeToWtf8(&name, wide[0..n])];
    return std.fmt.bufPrint(out, "{s}{s}", .{ if (std.ascii.endsWithIgnoreCase(path, ".exe")) path[0 .. path.len - 4] else path, ending });
}

fn usage() u8 {
    std.debug.print("sound_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]\n", .{});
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
        std.debug.print("sound_engine: the manifest: {t}\n", .{err});
        try fail(null, .internal, "The engine's description can not be read.");
        return 1;
    };
    const half = @import("task_pool").fast() orelse @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    try pool.start(@min(if (threads == 0) 8 else threads, half, 16));
    defer pool.stop();
    defer loaded.drop();
    serve() catch |err| {
        // The app is gone: nobody to tell.
        std.debug.print("sound_engine: {t}\n", .{err});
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
        std.debug.print("sound_engine: {s}\n", .{p});
        return error.BadManifest;
    }
}
