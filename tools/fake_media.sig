//! A media engine without a model, for testing an app against
//! media_protocol and as the example of an engine's loop. Its pictures are
//! test patterns, its sounds tones, its transcripts say that they are made
//! up. No app may offer it to a user.
//!
//! What it does with a run is in the prompt; for tasks without a prompt, in
//! the file name of the source:
//!
//!   (anything)      a pattern or a tone that depends on the words and seed
//!   slow            steps ten times as long
//!   note            a note beside the result
//!   fail            ends with the error "out_of_memory"
//!   amiss           a note and an error of the studio's own picture engine,
//!                   with names and numbers in them, for their translations
//!   refuse          ends with the error "refused"
//!   damaged         a file of the model is damaged, and which
//!   unreadable      one of them is, but it is not said which
//!   crash           the engine faults in the middle
//!   deaf            does not listen to a cancel
//!   stray           a result outside the folder of the run
//!   silence         a transcript without a word
//!
//! With a feeling to speak with, it says in a note which.
//!
//! It knows two options of the studio's own picture engine: with "anyway" a
//! run that would "fail" goes on, and "memory", "loras" and
//! "transformer_file" stand in what it says of the loaded model. A model with
//! "universe" in its id begins with a picture and makes the sound along with
//! it, as the studio's own does. "--card N" is the card it names there.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const sep = if (mac) "/" else "\\";
const media = @import("media_protocol");
const stdio = @import("engine_stdio");
const png = @import("png_encode");
const files = @import("db_file");

const max_side = 1024;
var host: stdio.Host = undefined;
const step_ms: u32 = 15;

// ── Lines in and out ────────────────────────────────────────────────────────

var input: [2 * media.max_line]u8 = undefined;
var input_len: usize = 0;
var input_ended = false;
var words: [2 * media.max_line]u8 = undefined;
var line_out: [64 << 10]u8 = undefined;

fn say(e: media.Event) !void {
    try host.write(try media.writeEvent(&line_out, e));
}
/// The first whole line there is, moved to `out`. Null: none now.
fn nextLine(out: []u8, wait: bool) !?[]const u8 {
    while (true) {
        if (std.mem.indexOfScalar(u8, input[0..input_len], '\n')) |end| {
            if (end > out.len) return error.LineTooLong;
            @memcpy(out[0..end], input[0..end]);
            std.mem.copyForwards(u8, input[0 .. input_len - end - 1], input[end + 1 .. input_len]);
            input_len -= end + 1;
            return std.mem.trim(u8, out[0..end], " \r");
        }
        if (input_ended) return null;
        const n = if (wait) try host.waitRead(input[input_len..]) else (try host.tryRead(input[input_len..])) orelse return null;
        if (n == 0) input_ended = true;
        input_len += n;
    }
}

var peeked: [media.max_line]u8 = undefined;
/// Between two steps: is this run cancelled, or everything over?
fn stopped(id: u64) !bool {
    // A run that arrives now is a mistake of the app: one at a time.
    while (try nextLine(&peeked, false)) |line| {
        if (line.len == 0) continue;
        var room: media.Room = .{ .buf = words[media.max_line..] };
        var other: media.Run = undefined;
        switch (media.readRequest(line, &other, &room) catch continue) {
            .cancel => |x| if (x == id) return true,
            .quit => std.process.exit(0),
            .run => try say(.{ .@"error" = .{ .id = other.id, .code = "internal", .message = "Another run is not finished." } }),
        }
    }
    return false;
}

// ── Files ───────────────────────────────────────────────────────────────────

fn save(path: []const u8, bytes: []const u8) !void {
    var f = try files.File.createExclusive(path);
    defer f.close();
    try f.appendAll(bytes);
}
const Px = struct {
    var rgba: [max_side * max_side * 4]u8 = undefined;
    var out: [max_side * max_side * 4 + (1 << 17)]u8 = undefined;
};
/// What looking at a picture gives: with `things` a black mask with a white
/// field for each but "unicorn", else a pattern that is there in a disc in
/// the middle only, with a soft edge. False: nothing was found.
fn looked(path: []const u8, side: u32, things: ?[]const u8, said: *std.Io.Writer) !bool {
    const rgba = Px.rgba[0 .. @as(usize, side) * side * 4];
    for (0..side) |y| for (0..side) |x| {
        const p = rgba[(y * side + x) * 4 ..][0..4];
        const dx = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(side)) - 0.5;
        const dy = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(side)) - 0.5;
        p.* = if (things != null) .{ 0, 0, 0, 255 } else .{ 220, 120, 40, @intFromFloat(std.math.clamp((0.35 - @sqrt(dx * dx + dy * dy)) * 20, 0, 1) * 255) };
    };
    var n: usize = 0;
    if (things) |all| {
        var it = std.mem.tokenizeScalar(u8, all, ',');
        while (it.next()) |raw| {
            const thing = std.mem.trim(u8, raw, " ");
            if (thing.len == 0) continue;
            const none = std.mem.startsWith(u8, thing, "unicorn");
            try said.print("{s}: {s}. ", .{ if (none) "Not found" else "Found", thing });
            if (none) continue;
            const left = side / 8 + (n % 3) * side / 4;
            for (side / 4..side / 2) |y| @memset(rgba[(y * side + left) * 4 ..][0 .. side / 5 * 4], 255);
            n += 1;
        }
        if (n == 0) return false;
    }
    try save(path, Px.out[0..try png.encodeRGBA(rgba, side, side, &Px.out)]);
    return true;
}
/// `k`: how far the picture is, 0 to 1; `shift` moves it (frames).
fn pattern(path: []const u8, w: u32, h: u32, prompt: []const u8, seed: u64, k: f32, shift: f32) !void {
    var random = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(seed, prompt));
    const r = random.random();
    var spots: [6][6]f32 = undefined;
    for (&spots) |*s| for (s) |*v| {
        v.* = r.float(f32);
    };
    for (0..h) |y| for (0..w) |x| {
        const u = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(w));
        const v = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(h));
        var c = [3]f32{ 0.10, 0.08 + 0.10 * v, 0.20 + 0.1 * u };
        for (spots) |s| {
            const dx = u - s[0] - 0.12 * @sin(shift + s[2] * 6);
            const dy = v - s[1] - 0.12 * @cos(shift + s[3] * 6);
            const g = @exp(-(dx * dx + dy * dy) * (12 + 40 * s[2]));
            c[0] += g * s[3];
            c[1] += g * s[4];
            c[2] += g * s[5];
        }
        const noise = (1 - k) * (r.float(f32) - 0.5);
        const p = Px.rgba[(y * w + x) * 4 ..][0..4];
        for (c, p[0..3]) |a, *b| b.* = @intFromFloat(std.math.clamp(a * k + 0.4 * (1 - k) + noise, 0, 1) * 255);
        p[3] = 255;
    };
    const n = try png.encodeRGBA(Px.rgba[0 .. @as(usize, w) * h * 4], w, h, &Px.out);
    try save(path, Px.out[0..n]);
}
const rate = 24000;
/// A row of notes, one for each word.
fn tone(path: []const u8, ms: u64, text: []const u8, seed: u64) !void {
    const n: usize = @intCast(ms * rate / 1000);
    if (44 + n * 2 > Px.out.len) return error.TooLong;
    const b = &Px.out;
    b[0..44].* = "RIFF....WAVEfmt ................data....".* ++ [4]u8{ 0, 0, 0, 0 };
    std.mem.writeInt(u32, b[4..8], @intCast(36 + n * 2), .little);
    inline for (.{ .{ 16, 16 }, .{ 24, rate }, .{ 28, rate * 2 }, .{ 40, @as(u32, @intCast(n * 2)) } }) |x| std.mem.writeInt(u32, b[x[0]..][0..4], x[1], .little);
    inline for (.{ .{ 20, 1 }, .{ 22, 1 }, .{ 32, 2 }, .{ 34, 16 } }) |x| std.mem.writeInt(u16, b[x[0]..][0..2], x[1], .little);
    @memcpy(b[36..40], "data");
    const note = rate * 3 / 10;
    for (0..n) |i| {
        const at = i / note;
        const pitch = 180 + @as(f32, @floatFromInt(std.hash.Wyhash.hash(seed +% at, text) % 300));
        const in: f32 = @floatFromInt(i % note);
        const loud = @min(1, in / 400) * @exp(-in / 3500);
        std.mem.writeInt(i16, b[44 + i * 2 ..][0..2], @intFromFloat(@sin(in * pitch * std.math.tau / rate) * loud * 16000), .little);
    }
    try save(path, b[0 .. 44 + n * 2]);
}

// ── Runs ────────────────────────────────────────────────────────────────────

const Way = enum { slow, note, fail, amiss, refuse, damaged, unreadable, crash, deaf, stray, silence, audible, tell };
fn asked(r: *const media.Run, w: Way) bool {
    const text = if (r.prompt.len != 0) r.prompt else if (std.mem.lastIndexOfAny(u8, r.source, "\\/")) |i| r.source[i + 1 ..] else r.source;
    var it = std.mem.tokenizeAny(u8, text, " .,-_\n");
    while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, @tagName(w))) return true;
    return false;
}

/// A value of the run's own options, as it stands there; empty: none. Enough
/// for the ones above, whose texts have no quotation marks.
fn option(r: *const media.Run, comptime id: []const u8) []const u8 {
    const name = "\"" ++ id ++ "\":";
    const at = std.mem.find(u8, r.options.json, name) orelse return "";
    const rest = r.options.json[at + name.len ..];
    if (rest.len != 0 and rest[0] == '"') return rest[1 .. std.mem.findScalarPos(u8, rest, 1, '"') orelse return ""];
    return rest[0 .. std.mem.findAny(u8, rest, ",}") orelse rest.len];
}

/// Whether the model makes sound along with the clip.
fn hears(r: *const media.Run) bool {
    return r.task == .video and std.mem.find(u8, r.model, "universe") != null;
}
/// What came of the fields that only sound has, in words.
fn tell(r: *const media.Run) !void {
    const S = struct {
        var out: [4000]u8 = undefined;
    };
    var b: std.Io.Writer = .fixed(&S.out);
    try b.print("way {t}, singing {}, lyrics {d}", .{ r.music_way, !r.instrumental, r.lyrics.len });
    for (r.ranges.slice()) |x| try b.print(", part {d} to {d}", .{ x.from, x.to });
    for (r.cast.slice(), 1..) |*x, i| try b.print(", speaker {d} {s}", .{ i, if (x.voice_file.len != 0) "copied" else if (x.voice.len != 0) x.voice else "any" });
    if (r.source.len != 0) try b.writeAll(", with a source");
    if (r.seconds) |x| try b.print(", {d} s", .{x});
    if (r.strength) |x| try b.print(", change {d}", .{x});
    if (r.task == .edit_speech) try b.print(", now: {s}", .{r.voice_text});
    if (r.task == .convert) try b.print(", voice {s}, language {s}, says {s}, options {s}", .{ if (r.voice_file.len != 0) "copied" else r.voice, r.language, r.prompt, r.options.json });
    if (option(r, "dialect").len != 0) try b.print(", dialect {s}, its words: {s}", .{ option(r, "dialect"), r.voice_text });
    if (r.speed) |x| try b.print(", speed {d}", .{x});
    inline for (.{ "shift", "sound_shift", "sounds", "speech", "speech_language" }) |id| if (option(r, id).len != 0) try b.print(", {s} {s}", .{ id, option(r, id) });
    try say(.{ .note = .{ .id = r.id, .text = b.buffered() } });
}

fn refuse(r: *const media.Run, code: media.Code, message: []const u8) anyerror {
    say(.{ .@"error" = .{ .id = r.id, .code = @tagName(code), .message = message } }) catch |err| return err;
    return error.Told;
}

fn run(r: *const media.Run) !void {
    const steps: u32 = if (r.steps == 0) 8 else @min(r.steps, 100);
    const count = @max(1, r.count);
    if (r.task == .image or r.task == .video) if (r.width > max_side or r.height > max_side) return refuse(r, .unsupported_option, "This engine makes pictures up to 1024 pixels wide and high.");
    for ([_][]const u8{ r.source, r.mask, r.end_image, r.voice_file }) |path| if (path.len != 0) {
        // A video goes on from a folder of pictures, too.
        const clip = r.task == .video and std.mem.eql(u8, path, r.source) and !std.ascii.endsWithIgnoreCase(path, ".png") and !std.ascii.endsWithIgnoreCase(path, ".jpg");
        var fifth: [1200]u8 = undefined;
        const file = if (clip) try std.fmt.bufPrint(&fifth, "{s}" ++ sep ++ "000005.png", .{path}) else path;
        if (clip and r.workflow != .transform) try say(.{ .note = .{ .id = r.id, .text = if (std.mem.startsWith(u8, option(r, "keep"), "Redo")) "Begins with the first five pictures." else "Goes on from the last five pictures." } });
        var f = files.File.openReadOnly(file) catch return refuse(r, .input_invalid, "An input file can not be read.");
        f.close();
    };
    if (hears(r) and r.source.len == 0) return refuse(r, .input_invalid, "This model begins with a picture: give the first one.");
    var path: [1200]u8 = undefined;
    if (r.task == .video and r.workflow == .transform) {
        const n = pictures(r.source);
        if (n < 5 or n > 121 or n % 4 != 1) return refuse(r, .input_invalid, "The film must have 5 to 121 pictures, four at a time and one.");
        try say(.{ .note = .{ .id = r.id, .text = try std.fmt.bufPrint(&path, "Follows {d} pictures, with {d} to go by.", .{ n, r.references.slice().len }) } });
        for (1..6) |i| {
            host.sleepMs(step_ms);
            if (try stopped(r.id)) return error.Stopped;
            try say(.{ .progress = .{ .id = r.id, .phase = "looking", .done = @intCast(i), .total = 5, .item = 1 } });
        }
    }
    for (1..count + 1) |item| {
        for (1..steps + 1) |step| {
            host.sleepMs(if (asked(r, .slow)) step_ms * 10 else step_ms);
            if (!asked(r, .deaf) and try stopped(r.id)) return error.Stopped;
            try say(.{ .progress = .{ .id = r.id, .phase = "making", .done = step, .total = steps, .item = @intCast(item) } });
            if (step == steps / 2) {
                if (asked(r, .fail) and !std.mem.eql(u8, option(r, "anyway"), "true")) return refuse(r, .out_of_memory, "The graphics card has too little memory for this size.");
                if (asked(r, .amiss)) {
                    try say(.{ .note = .{ .id = r.id, .text = "The LoRA dog.safetensors also changes parts this engine leaves as they are (12 of 240 tensors)." } });
                    return refuse(r, .input_invalid, "The LoRA cat.safetensors is damaged.");
                }
                if (asked(r, .refuse)) return refuse(r, .refused, "");
                if (asked(r, .damaged)) return refuse(r, .model_invalid, "The model's file vae.safetensors is damaged or of another kind. Download it again.");
                if (asked(r, .unreadable)) return refuse(r, .model_invalid, "The model's files are damaged or of another kind. Download them again.");
                if (asked(r, .crash)) {
                    std.debug.print("scripted: a fault in the middle of the run\n", .{});
                    @as(*allowzero volatile u8, @ptrFromInt(0)).* = 1;
                }
                if (asked(r, .tell)) try tell(r);
                if (asked(r, .note)) try say(.{ .note = .{ .id = r.id, .text = "A note from the engine: this is a test." } });
            }
            if (r.preview and (r.task == .image or r.task == .video) and step % 3 == 0 and step < steps) {
                const p = try std.fmt.bufPrint(&path, "{s}" ++ sep ++ "preview-{d}-{d:0>4}.png", .{ r.out, item, step });
                try pattern(p, 256, @max(16, 256 * @max(1, r.height) / @max(1, r.width)), r.prompt, r.seed + item - 1, @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps)), 0);
                try say(.{ .preview = .{ .id = r.id, .item = @intCast(item), .path = p } });
            }
        }
        try one(r, @intCast(item), &path);
    }
}
/// Of a film in a folder.
fn pictures(folder: []const u8) u32 {
    var buf: [1200]u8 = undefined;
    var n: u32 = 0;
    while (n < 1000) : (n += 1) {
        const p = std.fmt.bufPrint(&buf, "{s}" ++ sep ++ "{d:0>6}.png", .{ folder, n + 1 }) catch return n;
        var f = files.File.openReadOnly(p) catch return n;
        f.close();
    }
    return n;
}
fn one(r: *const media.Run, item: u32, path: *[1200]u8) !void {
    const seed = r.seed + item - 1;
    const out = if (asked(r, .stray)) if (mac) "/tmp/sbai-stray" else "C:\\sbai-stray" else r.out;
    switch (r.task) {
        .image => {
            var w: u32 = if (r.width == 0) 512 else r.width;
            var h: u32 = if (r.height == 0) 512 else r.height;
            if (r.workflow == .upscale) {
                w = 1024;
                h = 768;
            }
            const p = try std.fmt.bufPrint(path, "{s}" ++ sep ++ "{d}.png", .{ out, item });
            if (r.workflow == .cutout or r.workflow == .mask) {
                var said_: [1200]u8 = undefined;
                var said: std.Io.Writer = .fixed(&said_);
                const any = try looked(p, 512, if (r.workflow == .mask) r.prompt else null, &said);
                if (said.end != 0) try say(.{ .note = .{ .id = r.id, .text = std.mem.trimEnd(u8, said.buffered(), " ") } });
                if (any) try say(.{ .result = .{ .id = r.id, .item = item, .kind = .image, .path = p } });
                return;
            }
            if (!asked(r, .stray)) try pattern(p, w, h, r.prompt, seed, 1, 0);
            try say(.{ .result = .{ .id = r.id, .item = item, .kind = .image, .path = p, .seed = seed } });
        },
        .video => {
            const fps = r.fps orelse 12;
            const follows = r.workflow == .transform;
            const n: u32 = if (follows) pictures(r.source) else @intFromFloat(@min(60, @max(1, (r.seconds orelse 2) * fps)));
            const wide: u32 = @min(320, @max(64, r.width));
            // (one that follows a film has its shape)
            const high: u32 = if (follows) @max(16, wide * r.height / @max(1, r.width)) else @min(240, @max(64, r.height));
            for (0..n) |i| {
                if (i % 4 == 0 and try stopped(r.id)) return error.Stopped;
                const p = try std.fmt.bufPrint(path, "{s}" ++ sep ++ "{d:0>6}.png", .{ out, i + 1 });
                try pattern(p, wide, high, r.prompt, seed, 1, @as(f32, @floatFromInt(i)) * 0.12);
            }
            // Some engines make the sound along with the pictures.
            if (asked(r, .audible) or hears(r)) try tone(try std.fmt.bufPrint(path, "{s}" ++ sep ++ "audio.wav", .{out}), n * 1000 / @as(u64, @intFromFloat(fps)), r.prompt, seed);
            try say(.{ .result = .{ .id = r.id, .item = item, .kind = .frames, .path = out, .seed = seed, .fps = fps, .frames = n } });
        },
        .transcribe => {
            if (asked(r, .silence)) return;
            const lines = [_][]const u8{ if (r.translate) "This translation is made up." else "This transcript is made up.", "The test engine does not listen.", "It only says that a sound was given." };
            for (lines, 0..) |x, i| {
                host.sleepMs(step_ms);
                if (try stopped(r.id)) return error.Stopped;
                try say(.{ .text = .{ .id = r.id, .from_ms = i * 1500, .to_ms = i * 1500 + 1400, .speaker = if (!r.speakers) "" else if (i == 1) "2" else "1", .text = x } });
            }
            // For the app's tests to see that it came.
            if (r.hint.len != 0) try say(.{ .note = .{ .id = r.id, .text = r.hint } });
        },
        .separate => for ([_][]const u8{ "vocals", "rest" }, 1..) |name, i| {
            const p = try std.fmt.bufPrint(path, "{s}" ++ sep ++ "{s}.wav", .{ out, name });
            try tone(p, 3000, name, seed);
            try say(.{ .result = .{ .id = r.id, .item = @intCast(i), .kind = .audio, .path = p, .seed = seed, .name = name } });
        },
        .speech, .music, .convert, .edit_speech => {
            var n: u64 = 1;
            for (r.prompt) |ch| n += @intFromBool(ch == ' ');
            const speed = r.speed orelse 1;
            const ms: u64 = if (r.seconds) |s| @intFromFloat(@min(60, s) * 1000) else @intFromFloat(@as(f64, @floatFromInt(@as(u64, @min(n, 100)) * 300)) / speed);
            const p = try std.fmt.bufPrint(path, "{s}" ++ sep ++ "{d}.wav", .{ out, item });
            try tone(p, ms, r.prompt, seed);
            try say(.{ .result = .{ .id = r.id, .item = item, .kind = .audio, .path = p, .seed = seed, .cut = n > 100 } });
            // (for the app's tests to see what came)
            if (r.feeling) |*f| {
                if (f.problem()) |x| return refuse(r, .input_invalid, x);
                var words_: [2400]u8 = undefined;
                var b: std.Io.Writer = .fixed(&words_);
                try b.print("Feeling by {t}, strength {d}", .{ f.way, f.strength });
                for (media.Feeling.names, f.mix()) |name, x| if (x != 0) try b.print(", {s} {d}", .{ name, x });
                if (f.text.len != 0) try b.print(", text: {s}", .{f.text});
                if (f.file.len != 0) {
                    var file = files.File.openReadOnly(f.file) catch return refuse(r, .input_invalid, "An input file can not be read.");
                    file.close();
                    try b.writeAll(", with a recording");
                }
                try say(.{ .note = .{ .id = r.id, .text = b.buffered() } });
            }
        },
    }
}

var loaded: u64 = 0;
fn load(r: *const media.Run) !void {
    const memory = if (option(r, "memory").len == 0) "Automatic" else option(r, "memory");
    const loras = if (option(r, "loras").len == 0) "none" else option(r, "loras");
    // The same as last time: it is there. (0 is nothing.)
    var h = std.hash.Wyhash.init(7);
    for ([_][]const u8{ r.model, memory, loras, option(r, "transformer_file") }) |x| {
        h.update(x);
        h.update("\n");
    }
    const now = h.final() | 1;
    if (now == loaded) return;
    for (0..5) |i| {
        try say(.{ .loading = .{ .fraction = @as(f64, @floatFromInt(i)) / 5 } });
        host.sleepMs(step_ms);
    }
    loaded = now;
    var e: media.Event = .{ .ready = .{ .model = r.model, .load_ms = step_ms * 5 } };
    const facts = &e.ready.facts;
    // (the names of the graphics cards in --ui-test)
    facts.add(.{ .name = "Runs on", .value = if (card() == 0) "Test graphics card" else "Best graphics card" }) catch unreachable;
    facts.add(.{ .name = "Memory", .value = memory }) catch unreachable;
    facts.add(.{ .name = "LoRA", .value = loras }) catch unreachable;
    if (option(r, "transformer_file").len != 0) facts.add(.{ .name = "Model file", .value = option(r, "transformer_file") }) catch unreachable;
    facts.add(.{ .name = "Attention", .value = "asked for a kind that this test engine does not have, so it uses the usual one" }) catch unreachable;
    try say(e);
}
extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
/// The number behind "--card"; without one 0.
fn card() u8 {
    if (comptime @import("builtin").os.tag == .macos) {
        const C = struct {
            extern "c" fn _NSGetArgc() *c_int;
            extern "c" fn _NSGetArgv() *[*][*:0]u8;
        };
        const args = C._NSGetArgv().*[0..@intCast(C._NSGetArgc().*)];
        for (args, 1..) |a, i| if (i < args.len and std.mem.eql(u8, std.mem.span(a), "--card")) {
            const c = args[i][0];
            return if (c >= '0' and c <= '9') c - '0' else 0;
        };
        return 0;
    }
    const line = std.mem.span(GetCommandLineW());
    const name = std.unicode.utf8ToUtf16LeStringLiteral("--card ");
    const at = std.mem.find(u16, line, name) orelse return 0;
    if (at + name.len >= line.len) return 0;
    const c = line[at + name.len];
    return if (c >= '0' and c <= '9') @intCast(c - '0') else 0;
}

pub fn main() u8 {
    work() catch |err| {
        std.debug.print("fake_media: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}
fn work() !void {
    host = try .open();
    const S = struct {
        var line: [media.max_line]u8 = undefined;
        var r: media.Run = undefined;
    };
    while (try nextLine(&S.line, true)) |line| {
        if (line.len == 0) continue;
        var room: media.Room = .{ .buf = words[0..media.max_line] };
        switch (media.readRequest(line, &S.r, &room) catch |err| {
            std.debug.print("fake_media: a line was not understood: {s}\n", .{@errorName(err)});
            continue;
        }) {
            // Finished already.
            .cancel => continue,
            .quit => return,
            .run => {},
        }
        const from = host.nowNs();
        // (what only looks at a picture leaves the loaded model alone)
        if (S.r.workflow != .cutout and S.r.workflow != .mask) try load(&S.r);
        var cancelled = false;
        if (!S.r.load_only) run(&S.r) catch |err| switch (err) {
            error.Told => continue,
            error.Stopped => cancelled = true,
            else => return err,
        };
        try say(.{ .done = .{ .id = S.r.id, .cancelled = cancelled, .ms = (host.nowNs() - from) / std.time.ns_per_ms } });
    }
}
