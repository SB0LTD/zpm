//! Compares each part of the video engine with numbers of the reference
//! implementation, in files that a script outside this repository made with
//! small models of random numbers.
//!
//!   video_check MODEL_FOLDER REFERENCE_FOLDER [--card|--half]
//!                             (a folder of VACE's files is checked as such, up to a
//!                             whole clip of three steps that follows a film and pictures;
//!                             with heard_film.f32, voice_in.f32 or listen_ids.f32 among the
//!                             numbers, UniVerse-1's row for the sound, its decoder and its
//!                             listener are: see tools/universe_reference.py)
//!   video_check --speed MODEL_FOLDER WIDE HIGH SECONDS STEPS
//!                             makes a clip on the card and tells how long each part
//!                             took; damage in the files is not looked for. The last
//!                             of several steps and a short clip's decoding are timed
//!                             kernel by kernel, which makes them slower
//!   video_check --film FILE   reads a film as Windows' player does and
//!                             prints its size and the light of each picture
//!
//! Without --card the processor does all the work, with exact products;
//! with --half it rounds what they read as the card does.
//! Prints a line for each part, and PASS or FAIL at the end.
const std = @import("std");
const process = @import("sig_process");
const video = @import("video_gen");
const Pool = @import("task_pool").Pool;

const gen = video.gen;
const movie = video.movie;
const System = gen.System;
var io: std.Io = undefined;
var pool: Pool = .{};
var card: gen.device.Card = .{};
var encoder: video.text.Encoder = undefined;
var changes: video.files.Changes = .{};
var model: video.transformer.Transformer = .{};
var vae: video.vae.Vae = .{};
var times: [2]video.transformer.Time = .{ .{}, .{} };
var argv: [32768]u8 = undefined;
var bufs: [3][1 << 20]f32 = undefined;
var path_buf: [2048]u8 = undefined;
var folder_bufs: [2][1024]u8 = undefined;
var failed = false;
var half = false;

fn has(folder: []const u8, name: []const u8) bool {
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ folder, name }) catch return false;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

fn reference(folder: []const u8, name: []const u8, out: []f32) ![]f32 {
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.f32", .{ folder, name });
    const bytes = std.Io.Dir.cwd().readFile(io, path, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ path, err });
        return err;
    };
    return out[0 .. bytes.len / 4];
}

/// The folder itself, or that of Wan 2.2 beside it, as the engine looks for
/// the text encoder.
fn textFolder(folder: []const u8) ![]const u8 {
    const S = struct {
        var buf: [1200]u8 = undefined;
    };
    return if (has(folder, "text_encoder.gguf")) folder else std.fmt.bufPrint(&S.buf, "{s}/../wan2.2-ti2v-5b", .{folder});
}

/// The length of the difference as a part of the length of the reference.
fn compare(name: []const u8, got: []const f32, want: []const f32, limit: f64) void {
    if (got.len != want.len or got.len == 0) {
        failed = true;
        std.debug.print("{s}: {d} numbers, wanted {d}: WRONG\n", .{ name, got.len, want.len });
        return;
    }
    var off: f64 = 0;
    var whole: f64 = 0;
    for (got, want) |g, w| {
        const d = @as(f64, g) - w;
        off += d * d;
        whole += @as(f64, w) * w;
    }
    const part = @sqrt(off / whole);
    const good = part <= limit;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}

/// What a part of the real model may be off by. Its products read 16 bits,
/// and how far that carries depends on the weights: so the script beside the
/// reference also ran the original in bf16 and wrote down how far that is
/// from the original in 32 bits (NAME_yard.f32, one number). Two roundings of
/// the same kind lie up to about sqrt(2) of that apart. Without such a file, or
/// with exact products: `usual`.
fn allowed(refs: []const u8, name: []const u8, on_card: bool, usual: f64) !f64 {
    if (!on_card and !half) return usual;
    var file: [64]u8 = undefined;
    var it: [2]f32 = undefined;
    if (!has(refs, try std.fmt.bufPrint(&file, "{s}_yard.f32", .{name}))) return usual;
    const yard = try reference(refs, try std.fmt.bufPrint(&file, "{s}_yard", .{name}), &it);
    // A yardstick that long would let mistakes through.
    if (yard.len != 1 or !(yard[0] > 0) or yard[0] > 0.2) {
        std.debug.print("{s}_yard holds no measure: WRONG\n", .{name});
        failed = true;
        return usual;
    }
    std.debug.print("{s}: the original in 16 bits is off by {e:.2}\n", .{ name, yard[0] });
    return @max(usual, 1.5 * @as(f64, yard[0]));
}

const Pictures = struct {
    out: []f32,
    count: usize = 0,

    fn take(raw: *anyopaque, index: usize, pixels: []const f32) anyerror!void {
        const self: *Pictures = @ptrCast(@alignCast(raw));
        if (index != self.count or (index + 1) * pixels.len > self.out.len) return error.Unexpected;
        @memcpy(self.out[index * pixels.len ..][0..pixels.len], pixels);
        self.count += 1;
    }
};

fn map(folder: []const u8, name: []const u8) ![]const u8 {
    return (try gen.mapFile(io, try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ folder, name }))).memory;
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var folders: [2][]const u8 = undefined;
    var count: usize = 0;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--film")) {
            film(try arguments.next() orelse return 2) catch |err| {
                std.debug.print("{t}: {s}\n", .{ err, movie.trouble });
                return 1;
            };
            return 0;
        } else if (std.mem.eql(u8, arg, "--speed")) {
            const folder = try std.fmt.bufPrint(&folder_bufs[0], "{s}", .{try arguments.next() orelse return 2});
            var n: [4]u32 = undefined;
            for (&n) |*x| x.* = try std.fmt.parseInt(u32, try arguments.next() orelse return 2, 10);
            try pool.start(8);
            defer pool.stop();
            speed(folder, n[0], n[1], n[2], n[3]) catch |err| {
                var words: [1400]u8 = undefined;
                std.debug.print("{t}: {s}: {s}\n{s}\n", .{ err, gen.weights.file_name, gen.weights.misfit, card.trouble(&words) });
                return 1;
            };
            return 0;
        } else if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (std.mem.eql(u8, arg, "--half")) {
            half = true;
        } else if (count < 2) {
            folders[count] = try std.fmt.bufPrint(&folder_bufs[count], "{s}", .{arg});
            count += 1;
        }
    }
    if (count != 2) {
        std.debug.print("video_check MODEL_FOLDER REFERENCE_FOLDER [--card]\n", .{});
        return 2;
    }
    try pool.start(6);
    defer pool.stop();
    run(folders[0], folders[1], on_card) catch |err| {
        std.debug.print("{t}: {s}: {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
        if (on_card) {
            var words: [1400]u8 = undefined;
            std.debug.print("{s}\n", .{card.trouble(&words)});
        }
        failed = true;
    };
    std.debug.print("{s}\n", .{if (failed) "FAIL" else "PASS"});
    return if (failed) 1 else 0;
}

fn run(models: []const u8, refs: []const u8, on_card: bool) !void {
    const size = 1 << 30;
    if (on_card) try card.open();
    var d: gen.device.Device = if (on_card) try .onCard(&pool, &card, size) else .onProcessor(&pool, try System.take(size));
    defer d.close();
    if (half) d.operand = .bf16;
    const exact: f64 = if (on_card or half) 1.5e-2 else 1e-5;
    // Its scores are not made smaller before the exponent, so rounding shows more.
    const loud = if (on_card or half) 2 * exact else exact;
    const a = &bufs[0];
    const b = &bufs[1];
    const c = &bufs[2];
    if (has(refs, "heard_film.f32") or has(refs, "voice_in.f32") or has(refs, "listen_ids.f32")) {
        if (has(refs, "heard_film.f32")) try heard(&d, models, refs, exact);
        if (has(refs, "voice_in.f32")) try voiced(models, refs);
        if (has(refs, "listen_ids.f32")) try listened(&d, models, refs, loud);
        return;
    }
    if (has(refs, "vace_in.f32")) {
        try guided(&d, models, refs, on_card, exact);
        try coder(&d, models, refs, 8, 12, exact);
        d.used = 0;
        // What it works out in between is not rounded with --half.
        if (!half) try clip(models, refs, on_card, exact);
        return;
    }
    {
        for ([_]usize{ 1, 2, 3, 9 }) |steps| {
            var x: [256]f32 = undefined;
            var k: [256]f32 = undefined;
            _ = try reference(refs, "uni_in", &x);
            _ = try reference(refs, "uni_k", &k);
            var name: [16]u8 = undefined;
            const t = try reference(refs, try std.fmt.bufPrint(&name, "uni_t{d}", .{steps}), a);
            var solver: video.schedule.UniPc = .{ .levels = .even(steps, 5), .last = b[0..256], .seen = .{ b[256..512], b[512..768] } };
            if (!std.mem.eql(f32, t, solver.levels.times[0..steps])) {
                std.debug.print("the times of {d} steps are {any}, wanted {any}\n", .{ steps, solver.levels.times[0..steps], t });
                failed = true;
            }
            for (0..steps) |i| {
                var flow: [256]f32 = undefined;
                for (&flow, x, k) |*f, v, w| f.* = w * @sin(solver.levels.times[i] / 200) + 0.3 * v;
                solver.step(i, &x, &flow);
            }
            compare("steps", &x, try reference(refs, try std.fmt.bufPrint(&name, "uni_{d}", .{steps}), a), 2e-4);
        }
    }
    {
        gen.weights.file_name = "text_encoder.gguf";
        try encoder.open(try map(models, "text_encoder.gguf"));
        try encoder.openPieces(try map(models, "spiece.model"));
        var ids: [video.text.max_tokens]u32 = undefined;
        const s = encoder.split("The red\nfox walks", &ids);
        // "T" "h" "e" after a space, then whole pieces.
        const want = [_]u32{ 98, 4 + 'T' - 33, 4 + 'h' - 33, 4 + 'e' - 33, 100, 101, 102, 4 + 's' - 33, 1 };
        if (!std.mem.eql(u32, s.ids, &want) or s.cut) {
            std.debug.print("pieces: {any}, wanted {any}\n", .{ s.ids, want });
            failed = true;
        }
        for (0..199) |i| ids[i] = @intCast((i * 37 + 5) % 320);
        ids[199] = 1;
        const n = 200 * encoder.width;
        d.peak = d.used;
        try encoder.encode(&d, ids[0..200], a[0..n]);
        if (d.peak > encoder.need(&d)) {
            std.debug.print("text: {d} bytes, {d} expected\n", .{ d.peak, encoder.need(&d) });
            failed = true;
        }
        compare("text", a[0..n], try reference(refs, "text_out", b), loud);
    }
    for (0..3) |round| {
        // Kept, sent each time, and with changes.
        gen.weights.file_name = "transformer.gguf";
        // References from the whole model come without changes.
        if (round == 2 and !has(refs, "fast.safetensors")) break;
        if (round == 2) try changes.open(try map(refs, "fast.safetensors"));
        try model.open(try map(models, "transformer.gguf"), if (round == 2) &changes else null);
        d.used = 0;
        const words = try d.take(model.promptBytes(&d));
        try model.place(&d);
        if (round == 2 and changes.used != changes.count()) {
            std.debug.print("{d} of {d} changes were used\n", .{ changes.used, changes.count() });
            failed = true;
        }
        const s: video.transformer.Shape = .{ .frames = 3, .high = 4, .wide = 6 };
        d.used = model.keep(&d, if (round == 1) 1 else 40, model.stepBytes(&d, s));
        while (try model.load(&d)) {}
        const text = try reference(refs, "text_out", b);
        try model.prompt(&d, text, words);
        const x = try reference(refs, "dit_in", b);
        model.time(&pool, 757, &times[0]);
        model.time(&pool, 0, &times[1]);
        const from = d.used;
        d.peak = from;
        const turned = try video.transformer.Transformer.turns(&d, s);
        if (round == 0) {
            try model.step(&d, x, s, &times[0], &times[1], 0, turned, words, .{}, c[0..x.len]);
            compare("one time", c[0..x.len], try reference(refs, "dit_plain", a), try allowed(refs, "dit_plain", on_card, exact));
        }
        try model.step(&d, x, s, &times[0], &times[1], s.picture(), turned, words, .{}, c[0..x.len]);
        const name: []const u8 = if (round == 2) "dit_lora" else "dit_still";
        compare(([_][]const u8{ "first picture given", "sent each time", "with changes" })[round], c[0..x.len], try reference(refs, name, a), try allowed(refs, name, on_card, exact));
        if (d.peak - from > model.stepBytes(&d, s)) {
            std.debug.print("a step took {d} bytes, {d} expected\n", .{ d.peak - from, model.stepBytes(&d, s) });
            failed = true;
        }
        d.used = 0;
        times = .{ .{}, .{} };
    }
    try coder(&d, models, refs, 4, 6, exact);
}

/// 13 pictures of 64 by 96 pixels, and the four latents of them.
fn coder(d: *gen.device.Device, models: []const u8, refs: []const u8, high: usize, wide: usize, exact: f64) !void {
    const a = &bufs[0];
    const b = &bufs[1];
    const c = &bufs[2];
    const size = d.size;
    defer d.size = size;
    gen.weights.file_name = "vae.safetensors";
    try vae.open(try map(models, "vae.safetensors"), try map(models, "vae.json"));
    const z = try reference(refs, "dec_in", a);
    const want = try reference(refs, "dec_out", b);
    const need = try vae.decodeBytes(d, 4, high, wide);
    // With no byte to spare, then with all weights kept.
    for ([_]u64{ need, size }) |bytes| {
        d.size = bytes;
        var got: Pictures = .{ .out = c[0..want.len] };
        try vae.decode(d, z, 4, high, wide, need, .{ .context = &got, .take = &Pictures.take });
        if (got.count != 13) failed = true;
        compare("latents to pictures", c[0..want.len], want, exact);
    }
    const p = try reference(refs, "enc_in", a);
    const back = try reference(refs, "enc_out", b);
    const least = try vae.encodeBytes(d, 13, high, wide);
    for ([_]u64{ least, size }) |bytes| {
        d.size = bytes;
        try vae.encode(d, .{ .numbers = p }, 13, high, wide, least, .{}, c[0..back.len]);
        compare("pictures to latents", c[0..back.len], back, exact);
    }
}

/// VACE's network: one look at a picture to go by and three more frames.
fn guided(d: *gen.device.Device, models: []const u8, refs: []const u8, on_card: bool, exact: f64) !void {
    const a = &bufs[0];
    const b = &bufs[1];
    const c = &bufs[2];
    const S = struct {
        var guide: [1 << 16]f32 = undefined;
        var text: [1 << 20]f32 = undefined;
    };
    const s: video.transformer.Shape = .{ .frames = 4, .high = 4, .wide = 6 };
    gen.weights.file_name = "transformer.gguf";
    for (0..2) |round| {
        try model.open(try map(models, "transformer.gguf"), null);
        if (model.guides == 0) return error.WrongModel;
        d.used = 0;
        const words = try d.take(model.promptBytes(d));
        try model.place(d);
        d.used = model.keep(d, if (round == 1) 1 else model.together(), model.stepBytes(d, s));
        while (try model.load(d)) {}
        try model.prompt(d, try reference(refs, "vace_text", &S.text), words);
        const x = try reference(refs, "vace_in", b);
        const guide = try reference(refs, "vace_guide", &S.guide);
        model.time(&pool, 757, &times[0]);
        model.time(&pool, 0, &times[1]);
        const from = d.used;
        d.peak = from;
        const turned = try video.transformer.Transformer.turns(d, s);
        for ([_]f32{ 1, 0.4 }, [_][]const u8{ "vace_out", "vace_soft" }) |strength, name| {
            try model.step(d, x, s, &times[0], &times[1], 0, turned, words, .{ .guide = .{ .latents = guide, .looks = 1, .strength = strength } }, c[0..x.len]);
            compare(if (round == 0) "both rows of layers" else "sent each time", c[0..x.len], try reference(refs, name, a), try allowed(refs, name, on_card, exact));
        }
        if (d.peak - from > model.stepBytes(d, s)) {
            std.debug.print("a step took {d} bytes, {d} expected\n", .{ d.peak - from, model.stepBytes(d, s) });
            failed = true;
        }
        times = .{ .{}, .{} };
    }
    d.used = 0;
}

const Hearing = struct {
    var converter: video.convert.Converter = .{};
    var tower: video.joint.Tower = .{};
    var now: video.joint.Time = .{};
    var text: [2][16 * 64]f32 = undefined;
    var about: [16 * 1024]f32 = undefined;
    var sound: [32 * video.sound.values]f32 = undefined;
    var said_out: [32 * video.sound.values]f32 = undefined;
    var index: gen.weights.SafetensorsOf(400) = .{};
    var names: [16 << 10]u8 = undefined;
    var voice: video.sound.Voice = .{};
};
/// Both rows of layers in both passes, from the makers' own kind of file:
/// first with all its numbers, then as the engine makes it small.
fn heard(d: *gen.device.Device, models: []const u8, refs: []const u8, exact: f64) !void {
    const H = Hearing;
    const a = &bufs[0];
    const b = &bufs[1];
    const c = &bufs[2];
    const s: video.transformer.Shape = .{ .frames = 4, .high = 4, .wide = 6 };
    const memory = try System.take(video.joint.Tower.work_bytes + video.convert.work_bytes);
    defer System.give(memory);
    var w: gen.plain.Worker = .{ .pool = &pool, .memory = memory };
    const x = try reference(refs, "heard_film", b);
    const about = try reference(refs, "heard_about", &H.about);
    const sound = try reference(refs, "heard_sound", &H.sound);
    var numbers: [video.lyrics.max_pieces]f32 = undefined;
    var said: [video.lyrics.max_pieces]u32 = undefined;
    const ids = try reference(refs, "heard_said", &numbers);
    for (ids, said[0..ids.len]) |v, *to| to.* = @intFromFloat(v);
    for ([_]bool{ true, false }) |whole| {
        gen.weights.file_name = "original.safetensors";
        H.converter.whole = whole;
        try H.converter.open(try map(models, "original.safetensors"));
        const name = if (whole) "whole.gguf" else "small.gguf";
        var to: [1200]u8 = undefined;
        const path = try std.fmt.bufPrint(&to, "{s}/{s}", .{ models, name });
        if (!has(models, name)) try H.converter.run(path, &pool, memory[0..video.convert.work_bytes], .{});
        const limit = if (whole) exact else @max(exact, 3e-2);
        gen.weights.file_name = name;
        try model.open(try map(models, name), null);
        if (!model.hears) return error.WrongModel;
        try H.tower.open(&model.file);
        w.used = 0;
        d.used = 0;
        var words: [2]u64 = undefined;
        for (&words) |*p| p.* = try d.take(model.promptBytes(d));
        try model.place(d);
        d.used = model.keep(d, 40, model.stepBytes(d, s));
        while (try model.load(d)) {}
        for (words, [_][]const u8{ "heard_text", "heard_less" }, &H.text) |p, file, *room| try model.prompt(d, try reference(refs, file, room), p);
        times = .{ .{}, .{} };
        model.time(&pool, 757, &times[0]);
        H.now = .{};
        try H.tower.time(&w, 757, &H.now);
        const turned = try video.transformer.Transformer.turns(d, s);
        const one = x.len / s.frames;
        for (words, [_]bool{ false, true }) |p, alone| {
            const mark = w.used;
            defer w.used = mark;
            var pass: video.joint.Pass = .{ .alone = alone };
            const floats = H.tower.passFloats(about.len / H.tower.about_width + ids.len);
            pass.offered = try w.take(floats);
            pass.given = try w.take(floats);
            try H.tower.ready(&w, about, said[0..ids.len], &pass);
            const out = H.said_out[0..sound.len];
            var beside: video.joint.Turned = .{ .tower = &H.tower, .pass = &pass, .w = &w, .now = &H.now, .latents = sound, .out = out };
            if (alone) @memset(x[0..one], 0);
            const from = d.used;
            d.peak = from;
            try model.step(d, x, s, &times[0], &times[0], 0, turned, p, .{ .beside = &beside }, c[0..x.len]);
            const end: []const u8 = if (alone) "alone" else "asked";
            var file: [32]u8 = undefined;
            compare(if (whole) "film, with sound" else "film, small numbers", c[0..x.len], try reference(refs, try std.fmt.bufPrint(&file, "heard_film_{s}", .{end}), a), limit);
            compare(if (whole) "sound" else "sound, small numbers", out, try reference(refs, try std.fmt.bufPrint(&file, "heard_sound_{s}", .{end}), a), @max(limit, 1e-4));
            if (d.peak - from > model.stepBytes(d, s)) {
                std.debug.print("a step took {d} bytes, {d} expected\n", .{ d.peak - from, model.stepBytes(d, s) });
                failed = true;
            }
        }
        // (the next round needs the first picture again)
        _ = try reference(refs, "heard_film", b);
    }
    d.used = 0;
}
/// Latents to sound, with the real weights.
fn voiced(models: []const u8, refs: []const u8) !void {
    const H = Hearing;
    const memory = try System.take(video.sound.memory_bytes);
    defer System.give(memory);
    var w: gen.plain.Worker = .{ .pool = &pool, .memory = memory };
    try H.voice.open(try map(models, "coder.safetensors"), try map(models, "voice.safetensors"));
    const z = try reference(refs, "voice_in", &bufs[0]);
    const frames = z.len / video.sound.values;
    const out = bufs[2][0 .. frames * video.sound.frame_samples];
    try H.voice.decode(&w, z, frames, out);
    compare("latents to sound", out, try reference(refs, "voice_out", &bufs[1]), 2e-3);
}
/// What reads the words about the sound, out of a file of transformers.
fn listened(d: *gen.device.Device, models: []const u8, refs: []const u8, limit: f64) !void {
    const H = Hearing;
    gen.weights.file_name = "listener.safetensors";
    try H.index.open(try map(models, "listener.safetensors"));
    try encoder.file.openOther(&H.index.index, &H.names, video.convert.umt5Name);
    try encoder.opened();
    const numbers = try reference(refs, "listen_ids", &bufs[0]);
    var ids: [video.text.max_tokens]u32 = undefined;
    for (numbers, ids[0..numbers.len]) |v, *to| to.* = @intFromFloat(v);
    d.used = 0;
    const out = bufs[2][0 .. numbers.len * encoder.width];
    try encoder.encode(d, ids[0..numbers.len], out);
    compare("words about the sound", out, try reference(refs, "listen_out", &bufs[1]), limit);
}

/// A whole clip of VACE from given noise: 13 pictures of 128 by 128 after a
/// film, with two pictures to go by, in three steps with guidance.
fn clip(models: []const u8, refs: []const u8, on_card: bool, exact: f64) !void {
    const a = &bufs[0];
    const b = &bufs[1];
    const side = 128;
    const picture_bytes = side * side * 3;
    const S = struct {
        var film: [13 * picture_bytes]u8 = undefined;
        var looks: [2 * picture_bytes]u8 = undefined;

        fn bytes(from: []const f32, to: []u8) !void {
            if (from.len != to.len) return error.Unexpected;
            for (from, to) |x, *y| y.* = @intFromFloat(x);
        }
    };
    try S.bytes(try reference(refs, "clip_film", a), &S.film);
    try S.bytes(try reference(refs, "clip_looks", a), &S.looks);
    const words = try textFolder(models);
    const memory: []align(4096) u8 = if (on_card) &.{} else try System.take(3 << 30);
    defer if (!on_card) System.give(memory);
    try line.open(.{
        .transformer = try map(models, "transformer.gguf"),
        .text = try map(words, "text_encoder.gguf"),
        .pieces = try map(words, "spiece.model"),
        .vae = try map(models, "vae.safetensors"),
        .config = try map(models, "vae.json"),
    }, &pool, if (on_card) &card else null, memory, .all);
    defer line.close();
    for (&line.said, [_][]const u8{ "vace_text", "vace_less" }) |*said, name| {
        const x = try reference(refs, name, a);
        said.count = x.len / line.model.text_width;
        said.there = false;
        @memcpy(said.encoded[0..x.len], x);
    }
    try line.begin(.{ .wide = side, .high = side, .frames = 13, .steps = 3, .guidance = 4, .shift = 16, .film = &S.film, .looks = &S.looks });
    const guide = try reference(refs, "clip_guide", b);
    compare("film and pictures as the network reads them", line.guide[0..guide.len], guide, exact);
    const noise = try reference(refs, "clip_noise", a);
    if (noise.len != line.shape.places() * line.model.deep) return error.Unexpected;
    @memcpy(line.x[0..noise.len], noise);
    for (0..3) |i| try line.step(i, .{});
    // Each step works on what the last one said.
    compare("three steps", line.x[0..noise.len], try reference(refs, "clip_out", a), try allowed(refs, "clip_out", on_card, 4 * exact));
}

fn film(path: []const u8) !void {
    const Check = struct {
        fn good(result: i32) !void {
            if (result < 0) {
                std.debug.print("0x{x:0>8}\n", .{@as(u32, @bitCast(result))});
                return error.Unreadable;
            }
        }
    };
    const good = Check.good;
    const f: *const movie.Foundation = try .get();
    var name: [2048:0]u16 = undefined;
    const n = try std.unicode.wtf8ToWtf16Le(&name, path);
    name[n] = 0;
    var made: ?*movie.Object = null;
    try good(f.MFCreateSourceReaderFromURL(&name, null, &made));
    const reader = made.?;
    defer reader.release();
    const first: u32 = 0xffff_fffc;
    var want: ?*movie.Object = null;
    try good(f.MFCreateMediaType(&want));
    defer want.?.release();
    try good(want.?.call(24, .{ &movie.keys.major, &movie.video }));
    try good(want.?.call(24, .{ &movie.keys.subtype, &movie.nv12 }));
    try good(reader.call(7, .{ first, @as(?*u32, null), want.? }));
    var got: ?*movie.Object = null;
    try good(reader.call(6, .{ first, &got }));
    defer got.?.release();
    var size: u64 = 0;
    var rate: u64 = 0;
    try good(got.?.call(8, .{ &movie.keys.frame_size, &size }));
    try good(got.?.call(8, .{ &movie.keys.frame_rate, &rate }));
    const wide: usize = @intCast(size >> 32);
    const high: usize = @as(u32, @truncate(size));
    std.debug.print("{d} x {d}, {d} / {d}\n", .{ wide, high, rate >> 32, rate & 0xffff_ffff });
    while (true) {
        var stream: u32 = 0;
        var flags: u32 = 0;
        var at: i64 = 0;
        var sample: ?*movie.Object = null;
        try good(reader.call(9, .{ first, @as(u32, 0), &stream, &flags, &at, &sample }));
        if (sample) |x| {
            defer x.release();
            var buffer: ?*movie.Object = null;
            // ConvertToContiguousBuffer
            try good(x.call(41, .{&buffer}));
            defer buffer.?.release();
            var bytes: ?[*]u8 = null;
            var len: u32 = 0;
            try good(buffer.?.call(3, .{ &bytes, @as(?*u32, null), &len }));
            if (len < wide * high * 3 / 2) return error.Unreadable;
            var sum: u64 = 0;
            for (bytes.?[0 .. wide * high]) |v| sum += v;
            std.debug.print("{d} {d:.2}\n", .{ at, @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(wide * high)) });
            _ = buffer.?.call(4, .{});
        }
        const end = 2;
        if (flags & end != 0) return;
    }
}

var line: video.pipeline.Pipeline = undefined;

fn speed(folder: []const u8, wide: u32, high: u32, seconds: u32, steps: u32) !void {
    const now = gen.device.now;
    const ms = std.time.ns_per_ms;
    try card.open();
    var from = now();
    const words = try textFolder(folder);
    try line.open(.{
        .transformer = try map(folder, "transformer.gguf"),
        .text = try map(words, "text_encoder.gguf"),
        .pieces = try map(words, "spiece.model"),
        .vae = try map(folder, "vae.safetensors"),
        .config = try map(folder, "vae.json"),
        .few = map(folder, "fast.safetensors") catch null,
    }, &pool, &card, &.{}, .all);
    defer line.close();
    std.debug.print("opened in {d} ms, {d} MB of the card taken\n", .{ (now() - from) / ms, line.d.size >> 20 });
    from = now();
    _ = try line.read(0, "a red fox walks through the snow");
    std.debug.print("read in {d} ms\n", .{(now() - from) / ms});
    from = now();
    const vace = line.model.guides != 0;
    const frames = video.pipeline.framesFor(@floatFromInt(seconds), if (vace) 16 else 24);
    if (!video.pipeline.sizeFits(wide, high, line.grid()) or frames > video.pipeline.max_frames) return error.Unexpected;
    const pixels = @as(usize, wide) * high * 3;
    const film_bytes: ?[]align(4096) u8 = if (vace) try System.take(frames * pixels) else null;
    defer if (film_bytes) |x| System.give(x);
    // A white line that moves.
    if (film_bytes) |x| for (0..frames) |f| for (0..high) |y| @memset(x[f * pixels + (y * wide + (wide / 4 + 2 * f) % (wide - 4)) * 3 ..][0..9], 255);
    const wish: video.pipeline.Wish = if (vace) .{ .wide = wide, .high = high, .frames = frames, .steps = steps, .guidance = 1, .shift = 16, .film = film_bytes.? } else .{ .wide = wide, .high = high, .frames = frames, .steps = steps, .source = bufs2[0..pixels] };
    try line.begin(wish);
    std.debug.print("began in {d} ms, {d} of {d} layers kept, a step needs {d} MB\n", .{ (now() - from) / ms, line.model.kept, line.model.together(), line.model.stepBytes(&line.d, line.shape) >> 20 });
    if (vace) {
        from = now();
        try line.begin(wish);
        std.debug.print("a second clip of this size began in {d} ms\n", .{(now() - from) / ms});
    }
    from = now();
    while (try line.load()) {}
    std.debug.print("loaded in {d} ms\n", .{(now() - from) / ms});
    for (0..steps) |i| {
        from = now();
        const copied = line.d.copied;
        const apart = steps > 1 and i + 1 == steps;
        var spent: gen.device.Device.Spent = .{};
        if (apart) line.d.spent = &spent;
        defer line.d.spent = null;
        try line.step(i, .{});
        const whole = now() - from;
        std.debug.print("step in {d} ms, {d} for copies{s}\n", .{ whole / ms, (line.d.copied - copied) / ms, if (apart) ", with a wait after each kernel" else "" });
        if (apart) parts(&spent, whole, line.d.copied - copied);
    }
    const Sink = struct {
        fn take(_: *anyopaque, _: usize, _: []const f32) anyerror!void {}
    };
    var nothing: u8 = 0;
    from = now();
    try line.glance(.{ .context = &nothing, .take = &Sink.take });
    std.debug.print("a preview in {d} ms\n", .{(now() - from) / ms});
    from = now();
    const need = try line.vae.decodeBytes(&line.d, line.shape.frames, line.shape.high * 2, line.shape.wide * 2);
    try line.finish(.{ .context = &nothing, .take = &Sink.take });
    std.debug.print("decoded in {d} ms, needs {d} MB; {d} layers have to be sent again\n", .{ (now() - from) / ms, need >> 20, line.model.kept - line.model.loaded });
    {
        // Three of the latents: the first turn, one that keeps weights, one
        // that has them.
        var spent: gen.device.Device.Spent = .{};
        const some = @min(3, line.shape.frames);
        const one = line.shape.places() / line.shape.frames * line.model.deep;
        const copied = line.d.copied;
        const waited = line.d.waited;
        line.d.spent = &spent;
        defer line.d.spent = null;
        from = now();
        try line.decode(line.x[0 .. some * one], some, line.shape.high * 2, line.shape.wide * 2, .{ .context = &nothing, .take = &Sink.take });
        const whole = now() - from;
        std.debug.print("{d} pictures decoded in {d} ms, with a wait after each kernel; {d} for fetching them\n", .{ 1 + (@as(usize, some) - 1) * video.vae.pictures, whole / ms, (line.d.waited - waited) / ms });
        parts(&spent, whole, line.d.copied - copied);
    }
}

/// Where the time went, the kernels that took a hundredth of it or more one
/// by one. For products also how many multiply-adds a second, in 10^12.
fn parts(spent: *const gen.device.Device.Spent, whole: u64, copied: u64) void {
    const ms = std.time.ns_per_ms;
    const tiled = std.enums.values(gen.kernels.Tile);
    const plain = std.enums.values(gen.kernels.Kernel);
    var known = copied;
    var rest: u64 = 0;
    for (tiled, spent.tiles, spent.sums, spent.calls[plain.len..]) |k, ns, sums, calls| if (calls != 0) {
        known += ns;
        std.debug.print("  {t}: {d} ms, {d} times, {d:.1} T a second\n", .{ k, ns / ms, calls, @as(f64, @floatFromInt(sums)) / @as(f64, @floatFromInt(@max(ns, 1))) / 1000 });
    };
    for (plain, spent.kernels, spent.calls[0..plain.len]) |k, ns, calls| if (calls != 0) {
        known += ns;
        if (ns * 100 >= whole) std.debug.print("  {t}: {d} ms, {d} times\n", .{ k, ns / ms, calls }) else rest += ns;
    };
    std.debug.print("  other kernels: {d} ms; copies to the card: {d} ms; neither: {d} ms\n", .{ rest / ms, copied / ms, (whole -| known) / ms });
}
var bufs2: [video.pipeline.max_pixels * 3]f32 = @splat(0);
