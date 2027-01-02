//! Speech to text, on an NVIDIA card where there is one, and text to speech
//! on the CPU, as a child process: the protocol of src/core/media_protocol.sig
//! on standard input and output, logs on standard error.
//!
//!   speech_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]
//!
//! What it offers stands in its manifest, "speech_engine.media.json" beside
//! the program. A model that transcribes has a Whisper file in whisper.cpp's
//! format as its `path`; a model that speaks a folder with talker.sb0m,
//! codec.sb0m and tokenizer.gguf of Qwen3-TTS. A path that is not absolute is
//! below --models. One model is in memory at a time.
//!
//! Speech is written down on the first card, or on the one that --card says,
//! counted from 0. Without a card that can do it or with too little free
//! memory there, the processor does it, as it always does with --processor;
//! then no card is even opened. `ready` says where the model is.
//!
//! At most half of the processors work, and at most 16; the default is 8.
const std = @import("std");
/// Between folders and files.
const sep = std.fs.path.sep_str;
const process = @import("sig_process");
const media = @import("media_protocol");
const stdio = @import("engine_stdio");
const wav = @import("wav");
const stt = @import("speech_to_text");
const tts = @import("qwen_speech");
const whisper = @import("whisper_card");
const Pool = @import("task_pool").Pool;

const most_threads = 16;
/// Bytes of text one run reads aloud.
const max_prompt = 64 << 10;
/// Memory of the card that is left to others.
const spare = 512 << 20;

var host: stdio.Host = undefined;
var io: std.Io = undefined;
var pool: Pool = .{};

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
            std.debug.print("speech_engine: a line longer than 1 MiB was passed over\n", .{});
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
const Job = struct {
    run: *const media.Run,
    cancelled: bool = false,
    /// `quit` came: nothing more is answered.
    leaving: bool = false,
    broken: bool = false,
    told_ns: u64 = 0,
    /// Words of this run went out.
    told_words: bool = false,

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
    fn progress(job: *Job, phase: []const u8, done: u64, total: u64) !void {
        const t = now();
        if (done != total and job.told_ns != 0 and t - job.told_ns < 100 * std.time.ns_per_ms) return;
        job.told_ns = t;
        try say(.{ .progress = .{ .id = job.run.id, .phase = phase, .done = done, .total = total, .item = 1 } });
    }
    fn refuse(job: *const Job, code: media.Code, message: []const u8) anyerror {
        fail(job.run.id, code, message) catch |err| return err;
        return error.Told;
    }
};

// ── Models ──────────────────────────────────────────────────────────────────

const Map = std.Io.File.MemoryMap;

fn mapFile(path: []const u8) !Map {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    if (size == 0) return error.Empty;
    // Without `populate` Windows refuses, and the whole file would be read into
    // the heap instead.
    return file.createMemoryMap(io, .{ .len = @intCast(size), .protection = .{ .read = true, .write = false }, .populate = true });
}

/// Memory for a whole model, straight from the system: too much for the
/// program's image.
const System = struct {
    extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?[*]align(4096) u8;
    extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) i32;

    fn take(bytes: usize) error{OutOfMemory}![]align(4096) u8 {
        if (comptime @import("builtin").os.tag == .macos) {
            const m = std.c.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
            if (m == std.c.MAP_FAILED) return error.OutOfMemory;
            return @as([*]align(4096) u8, @ptrCast(@alignCast(m)))[0..bytes];
        }
        // Reserved and committed, for reading and writing.
        const p = VirtualAlloc(null, bytes, 0x3000, 4) orelse return error.OutOfMemory;
        return p[0..bytes];
    }
    fn give(memory: []align(4096) u8) void {
        if (comptime @import("builtin").os.tag == .macos) {
            _ = std.c.munmap(@ptrCast(@alignCast(memory.ptr)), memory.len);
            return;
        }
        _ = VirtualFree(memory.ptr, 0, 0x8000);
    }
};

const Loaded = struct {
    /// Position in the manifest.
    which: ?usize = null,
    maps: [3]Map = undefined,
    map_count: usize = 0,
    memory: ?[]align(4096) u8 = null,
    /// Bytes the model has, wherever it is.
    bytes: u64 = 0,
    load_ms: u64 = 0,
    /// The card is open; the network is on it.
    card: bool = false,
    on_card: bool = false,

    fn dropCard(self: *Loaded) void {
        if (self.on_card) Static.net.close();
        self.on_card = false;
        if (self.card) Static.card.close();
        self.card = false;
    }
    fn map(self: *Loaded, path: []const u8) ![]const u8 {
        self.maps[self.map_count] = mapFile(path) catch |err| {
            std.debug.print("speech_engine: {s}: {t}\n", .{ path, err });
            return if (err == error.FileNotFound) error.Missing else error.Unreadable;
        };
        self.map_count += 1;
        return self.maps[self.map_count - 1].memory;
    }
    fn drop(self: *Loaded) void {
        self.which = null;
        self.dropCard();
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
    var file: stt.File = undefined;
    var model: stt.Model = undefined;
    var card: whisper.gen.device.Card = .{};
    var net: whisper.Network = undefined;
    var transcriber: stt.Transcriber = undefined;
    var resampler: stt.sound.Resampler = undefined;
    var speaker: tts.Speaker = undefined;
    var samples: [tts.max_frames * tts.FRAME]f32 = undefined;
    var pcm: [tts.max_frames * tts.FRAME]i16 = undefined;
};
var models_folder: []const u8 = "";
var loaded: Loaded = .{};
var card_number: u8 = 0;
/// By the user's word, or because the card failed.
var on_processor = false;
/// Why the processor does what a card could do, for the user.
var why: []const u8 = "";

fn told(_: *anyopaque, fraction: f32) void {
    // The app being gone shows at the next line that matters.
    say(.{ .loading = .{ .fraction = fraction } }) catch {};
}

/// Whisper on the card. False: it is for the processor to do.
fn onCard(job: *Job) !bool {
    if (on_processor) return false;
    const card = &Static.card;
    card.openOne(card_number) catch |err| {
        // Without a card nothing is wrong.
        if (err == error.Card or err == error.OutOfMemory) {
            trouble(err);
            why = "The graphics card can not be used right now, so the processor writes this down. That takes longer.";
        } else std.debug.print("speech_engine: no card: {t}\n", .{err});
        return false;
    };
    loaded.card = true;
    errdefer loaded.dropCard();
    const need = try Static.net.need(&Static.file, &pool, true);
    const free = if (card.memory()) |m| m.free else |_| 0;
    std.debug.print("speech_engine: {s}, {d} MB free, {d} MB needed\n", .{ card.name, free >> 20, need >> 20 });
    if (need + spare > free) {
        loaded.dropCard();
        why = "The graphics card has too little free memory for this, so the processor writes it down. That takes longer.";
        return false;
    }
    var nothing: u8 = 0;
    Static.net.open(&Static.file, &pool, card, &.{}, .{ .context = &nothing, .say = &told }, .{ .context = job, .requested = &Job.stop }) catch |err| switch (err) {
        error.Card, error.OutOfMemory => {
            trouble(err);
            loaded.dropCard();
            why = "The graphics card can not be used right now, so the processor writes this down. That takes longer.";
            return false;
        },
        else => return err,
    };
    loaded.on_card = true;
    loaded.bytes = need;
    return true;
}
/// What the card said, for the log.
fn trouble(err: anyerror) void {
    var room: [1400]u8 = undefined;
    std.debug.print("speech_engine: the card: {t}: {s}\n", .{ err, Static.card.trouble(&room) });
}

fn load(job: *Job, which: usize) !void {
    if (loaded.which == which) return;
    loaded.drop();
    why = "";
    errdefer loaded.drop();
    const from = now();
    const m = &Static.manifest.models.items[which];
    try say(.{ .loading = .{ .fraction = 0 } });
    const path = if (std.fs.path.isAbsolute(m.path) or models_folder.len == 0) m.path else try std.fmt.bufPrint(&Static.path, "{s}" ++ sep ++ "{s}", .{ models_folder, m.path });
    if (m.can(.transcribe)) {
        try Static.file.open(try loaded.map(path));
        if (try onCard(job)) {
            Static.transcriber.init(.of(whisper.Network, &Static.net), &Static.file);
        } else {
            loaded.bytes = try Static.model.bytesNeeded(&Static.file);
            loaded.memory = try System.take(@intCast(loaded.bytes));
            var nothing: u8 = 0;
            try Static.model.init(&Static.file, loaded.memory.?, &pool, .{ .context = &nothing, .say = &told });
            Static.transcriber.init(.of(stt.Model, &Static.model), &Static.file);
        }
    } else {
        var name: [4200]u8 = undefined;
        const need = try Static.speaker.open(.{
            .talker = try loaded.map(try std.fmt.bufPrint(&name, "{s}" ++ sep ++ "talker.sb0m", .{path})),
            .codec = try loaded.map(try std.fmt.bufPrint(&name, "{s}" ++ sep ++ "codec.sb0m", .{path})),
            .tokenizer = try loaded.map(try std.fmt.bufPrint(&name, "{s}" ++ sep ++ "tokenizer.gguf", .{path})),
        });
        loaded.memory = try System.take(need);
        loaded.bytes = need;
        try say(.{ .loading = .{ .fraction = 0.5 } });
        try Static.speaker.init(loaded.memory.?, &pool);
    }
    loaded.which = which;
    var room: [32]u8 = undefined;
    var facts: @FieldType(media.Event.Ready, "facts") = .{};
    facts.add(.{ .name = "Runs on", .value = if (loaded.on_card) Static.card.name else "the processor" }) catch unreachable;
    facts.add(.{ .name = "Memory set aside", .value = try std.fmt.bufPrint(&room, "{d:.1} GB", .{@as(f64, @floatFromInt(loaded.bytes)) / (1 << 30)}) }) catch unreachable;
    try say(.{ .ready = .{ .model = m.id, .load_ms = (now() - from) / std.time.ns_per_ms, .facts = facts } });
    if (why.len != 0) try say(.{ .note = .{ .id = job.run.id, .text = why } });
}

// ── Runs ────────────────────────────────────────────────────────────────────

fn work(job: *Job) !void {
    const r = job.run;
    const which = for (Static.manifest.models.slice(), 0..) |*m, i| {
        if (std.mem.eql(u8, m.id, r.model)) break i;
    } else return job.refuse(.unsupported_option, "This engine has no such model.");
    const m = &Static.manifest.models.items[which];
    if (!m.can(r.task) or r.workflow != .create) return job.refuse(.unsupported_option, "This model can not do this.");
    if (r.count > 1) return job.refuse(.unsupported_option, "One result a run.");
    var o: Options = .{};
    if (r.options.json.len != 0 and !std.mem.eql(u8, r.options.json, "{}")) {
        if (r.task != .speech or m.options.n == 0) return job.refuse(.unsupported_option, "This model has no further options.");
        var none: [0]u8 = .{};
        var room: media.Room = .{ .buf = &none };
        media.shape.parse(Options, &o, r.options.json, &room) catch return job.refuse(.unsupported_option, "One of the model's own settings can not be read.");
        if (!(o.temperature >= 0 and o.temperature <= 1.5)) return job.refuse(.unsupported_option, "The temperature lies between 0 and 1.5.");
        if (!(o.top_k >= 1 and o.top_k <= 50)) return job.refuse(.unsupported_option, "top_k lies between 1 and 50.");
        if (!(o.top_p >= 0.05 and o.top_p <= 1)) return job.refuse(.unsupported_option, "top_p lies between 0.05 and 1.");
        if (!(o.repetition >= 1 and o.repetition <= 2)) return job.refuse(.unsupported_option, "The penalty for repetition lies between 1 and 2.");
        if (!(o.most_tokens >= 0 and o.most_tokens <= 8192)) return job.refuse(.unsupported_option, "The most tokens lie between 0 and 8192.");
    }
    if (r.language.len != 0 and !offers(m, r.language)) return job.refuse(.unsupported_option, "This model does not know this language.");
    // Everything that can be wrong with the run first: loading takes time.
    switch (r.task) {
        .transcribe => {
            if (r.speakers) return job.refuse(.unsupported_option, "This model does not tell speakers apart.");
            if (r.hint.len != 0 and m.max_hint == 0) return job.refuse(.unsupported_option, "This model takes no hint.");
            if ((std.unicode.utf8CountCodepoints(r.hint) catch r.hint.len) > m.max_hint) return job.refuse(.input_too_large, "The hint is too long for this model.");
            if (r.translate and !m.translates) return job.refuse(.unsupported_option, cannot_translate);
            if (r.source.len == 0) return job.refuse(.input_invalid, "There is no recording to read.");
            var map = mapFile(r.source) catch return job.refuse(.input_invalid, "The recording can not be opened.");
            defer map.destroy(io);
            const source = stt.sound.Source.open(map.memory) catch |err| return job.refuse(.input_invalid, switch (err) {
                error.Empty => "The recording is empty.",
                error.Unsupported => "The recording is a WAV file of a kind this engine can not read.",
                else => "The recording is not a WAV file.",
            });
            try ready(job, which);
            transcribe(job, m, source) catch |err| {
                if (err != error.Failed) return err;
                // Not again on this card; what was not told yet is made anew.
                trouble(Static.net.why orelse err);
                on_processor = true;
                loaded.drop();
                if (job.told_words) return job.refuse(.device_unavailable, "The graphics card stopped in the middle. Start again: the processor does it then.");
                try ready(job, which);
                try say(.{ .note = .{ .id = r.id, .text = "The graphics card stopped, so the processor writes this down. That takes longer." } });
                try transcribe(job, m, source);
            };
        },
        .speech => {
            if (r.voice_file.len != 0 or r.voice_text.len != 0) return job.refuse(.unsupported_option, "This engine does not copy voices.");
            if (r.speed) |s| if (s != 1) return job.refuse(.unsupported_option, "This model has one speed only.");
            const voice = if (r.voice.len == 0) &tts.voices.all[0] else for (&tts.voices.all) |*v| {
                if (std.mem.eql(u8, v.id, r.voice)) break v;
            } else return job.refuse(.unsupported_option, "This model has no such voice.");
            if (std.mem.trim(u8, r.prompt, " \r\n\t").len == 0) return job.refuse(.input_invalid, "There is no text to read.");
            if (r.prompt.len > max_prompt) return job.refuse(.input_too_large, "The text is too long for one recording.");
            const heard = tts.languageIn(r.prompt) catch return job.refuse(.unsupported_option, "The text is in letters this model can not read aloud.");
            const language = if (r.language.len == 0) heard orelse 0 else tts.languageOf(r.language) orelse return job.refuse(.unsupported_option, "This model does not know this language.");
            if (!offers(m, tts.languages[language].code)) return job.refuse(.unsupported_option, "This model does not read this language aloud well enough.");
            try ready(job, which);
            if (r.language.len == 0 and heard == null) try say(.{ .note = .{ .id = r.id, .text = "No language was chosen: the text is read as English." } });
            Static.speaker.talking.temperature = @floatCast(o.temperature);
            Static.speaker.talking.top_k = @intFromFloat(o.top_k);
            Static.speaker.talking.top_p = @floatCast(o.top_p);
            Static.speaker.talking.repetition = @floatCast(o.repetition);
            try speak(job, voice, language, @intFromFloat(o.most_tokens));
        },
        else => return job.refuse(.unsupported_option, "This model can not do this."),
    }
}

/// What a model that speaks has beside the usual settings.
const Options = struct {
    temperature: f64 = tts.usual_temperature,
    /// Of 80 ms each; 0: as many as the text needs.
    most_tokens: f64 = 0,
    top_k: f64 = 50,
    top_p: f64 = 1,
    repetition: f64 = 1.05,
};

const cannot_translate = "This model writes down what is said in its own language. It does not translate.";

/// A manifest without languages leaves them open.
fn offers(m: *const media.Model, language: []const u8) bool {
    for (m.languages.slice()) |l| if (std.mem.eql(u8, l, language)) return true;
    return m.languages.n == 0;
}

fn ready(job: *Job, which: usize) !void {
    load(job, which) catch |err| {
        std.debug.print("speech_engine: {t}\n", .{err});
        return switch (err) {
            error.HostWrite, error.Cancelled => err,
            error.Missing => job.refuse(.model_missing, "Files of the model are missing."),
            error.OutOfMemory => job.refuse(.out_of_memory, "There is not enough memory for this model."),
            else => job.refuse(.model_invalid, "The model's files are damaged or of another kind."),
        };
    };
}

const Writer = struct {
    fn phrase(raw: *anyopaque, from_ms: u64, to_ms: u64, text: []const u8) error{Sink}!void {
        const job: *Job = @ptrCast(@alignCast(raw));
        job.told_words = true;
        say(.{ .text = .{ .id = job.run.id, .from_ms = from_ms, .to_ms = to_ms, .text = text } }) catch return error.Sink;
    }
    fn progress(raw: *anyopaque, done: u64, all: u64) error{Sink}!void {
        const job: *Job = @ptrCast(@alignCast(raw));
        job.progress("listening", done, all) catch return error.Sink;
    }
};

fn transcribe(job: *Job, m: *const media.Model, source: stt.sound.Source) !void {
    Static.resampler.init(source);
    // A model of one language does not find it out by itself.
    const code = if (job.run.language.len != 0) job.run.language else if (m.languages.n == 1) m.languages.items[0] else "";
    const language = stt.transcribe.languageOf(code);
    if (code.len != 0 and language == null) return job.refuse(.unsupported_option, "This model does not know this language.");
    if (!Static.transcriber.multilingual() and language != null and language != stt.transcribe.languageOf("en")) return job.refuse(.unsupported_option, "This model knows English only.");
    // (the file may be another one than the description names)
    if (job.run.translate and !Static.transcriber.translates()) return job.refuse(.unsupported_option, cannot_translate);
    const s = try Static.transcriber.run(&Static.resampler, .{ .language = language, .hint = job.run.hint, .english = job.run.translate }, .{ .context = job, .phrase = &Writer.phrase, .progress = &Writer.progress }, .{ .context = job, .requested = &Job.stop });
    if (s.hint_cut) try say(.{ .note = .{ .id = job.run.id, .text = "The hint is longer than the model can keep in mind: its end was not used." } });
    if (s.unsure != 0) {
        var text: [160]u8 = undefined;
        try say(.{ .note = .{ .id = job.run.id, .text = try std.fmt.bufPrint(&text, "The model was unsure about {d} of {d} parts of the recording; words may be wrong or missing there.", .{ s.unsure, s.windows }) } });
    }
}

fn fits(speaker: *tts.Speaker, piece: []const u8) bool {
    return (speaker.encode(piece, &speaker.tokens) catch return false) <= 45;
}

fn speak(job: *Job, voice: *const tts.voices.Voice, language: usize, most: usize) !void {
    const r = job.run;
    var path: [2048]u8 = undefined;
    const name = std.fmt.bufPrint(&path, "{s}" ++ sep ++ "speech.wav", .{r.out}) catch return job.refuse(.internal, "The folder's name is too long.");
    const file = std.Io.Dir.cwd().createFile(io, name, .{ .exclusive = true }) catch |err| {
        std.debug.print("speech_engine: {s}: {t}\n", .{ name, err });
        return job.refuse(.internal, "The recording can not be written.");
    };
    var open = true;
    defer if (open) file.close(io);
    var at: u64 = wav.HEADER_BYTES;
    var doubtful: u32 = 0;
    var cutter: tts.pieces.Cutter = .{ .text = r.prompt };
    try job.progress("speaking", 0, r.prompt.len);
    var i: u64 = 0;
    var made: usize = 0;
    var cut = false;
    while (cutter.next(&Static.speaker, fits)) |piece| : (i += 1) {
        if (!tts.pieces.spoken(piece.text)) continue;
        const room = if (most == 0) tts.max_frames else @min(tts.max_frames, most - made);
        if (room == 0) {
            cut = true;
            break;
        }
        const s = try tts.say(&Static.speaker, piece.text, language, voice, r.seed +% i, Static.samples[0 .. room * tts.FRAME], .{ .context = job, .requested = &Job.stop });
        doubtful += @intFromBool(!s.sure);
        made += s.frames;
        const n = s.frames * tts.FRAME;
        tts.level(Static.samples[0..n]);
        for (Static.samples[0..n], Static.pcm[0..n]) |x, *y| y.* = @intFromFloat(@round(x * 32767));
        try write(job, file, &at, Static.pcm[0..n]);
        const pause = Static.pcm[0 .. piece.pause_ms * tts.RATE / 1000];
        @memset(pause, 0);
        try write(job, file, &at, pause);
        try job.progress("speaking", cutter.at, r.prompt.len);
    }
    if (at == wav.HEADER_BYTES) return job.refuse(.input_invalid, "There is nothing in the text that can be read aloud.");
    var header: [wav.HEADER_BYTES]u8 = undefined;
    _ = try wav.write(&header, .{ .sample_rate = tts.RATE }, &.{});
    std.mem.writeInt(u32, header[4..8], @intCast(at - 8), .little);
    std.mem.writeInt(u32, header[40..44], @intCast(at - wav.HEADER_BYTES), .little);
    file.writePositionalAll(io, &header, 0) catch return job.refuse(.no_space, "The recording can not be written.");
    file.close(io);
    open = false;
    if (doubtful != 0) {
        var text: [160]u8 = undefined;
        try say(.{ .note = .{ .id = r.id, .text = try std.fmt.bufPrint(&text, "{d} of the text's pieces may be spoken wrongly: listen to them, or try another seed.", .{doubtful}) } });
    }
    try say(.{ .result = .{ .id = r.id, .kind = .audio, .path = name, .seed = r.seed, .cut = cut or (most != 0 and made >= most) } });
}
fn write(job: *const Job, file: std.Io.File, at: *u64, pcm: []const i16) !void {
    file.writePositionalAll(io, std.mem.sliceAsBytes(pcm), at.*) catch return job.refuse(.no_space, "The recording can not be written: the disk may be full.");
    at.* += pcm.len * 2;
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
            std.debug.print("speech_engine: a line was not understood: {t}\n", .{err});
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
            error.HostWrite, error.HostRead, error.Sink => return err,
            else => {
                std.debug.print("speech_engine: {t}\n", .{err});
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
    std.debug.print("speech_engine [--manifest FILE] [--models FOLDER] [--threads N] [--card N] [--processor]\n", .{});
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
        std.debug.print("speech_engine: the manifest: {t}\n", .{err});
        try fail(null, .internal, "The engine's description can not be read.");
        return 1;
    };
    const half = @import("task_pool").fast() orelse @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    try pool.start(@min(if (threads == 0) 8 else threads, half, most_threads));
    defer pool.stop();
    defer loaded.drop();
    serve() catch |err| {
        // The app is gone: nobody to tell.
        std.debug.print("speech_engine: {t}\n", .{err});
        return 1;
    };
    return 0;
}

fn readManifest(path: []const u8) !void {
    var map = try mapFile(path);
    defer map.destroy(io);
    var room: media.Room = .{ .buf = &Static.manifest_words };
    try media.readManifest(&Static.manifest, map.memory, &room);
    if (Static.manifest.problem()) |p| {
        std.debug.print("speech_engine: {s}\n", .{p});
        return error.BadManifest;
    }
}
