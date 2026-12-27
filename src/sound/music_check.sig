//! Compares each part of the music engine with numbers that
//! tools/music_reference.py made from the same files:
//!
//!   music_check MODEL_FOLDER REFERENCE_FOLDER [--card] [--eight] [part ...]
//!
//! Without --card the processor does all the work, which takes some minutes
//! and 5 GB. Prints a line for each result, and PASS or FAIL at the end; a
//! part that compared nothing is a failure.
//! The parts do not build on each other: any of them runs alone.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const musician = sound.musician;
const painter = musician.painter;
const stereo = musician.stereo;
const planner = musician.planner;

const Part = enum { words, read, conditions, hints, paint, plan, sound };
const text = "# Caption\nA slow, warm piano ballad with strings; it's sad.";
const mixed = "[Verse 1]\r\n  Na\u{ef}ve cafe\u{301}, \u{4f60}\u{597d}\u{4e16}\u{754c} 2026!!\n\n\n\u{5e9}\u{5dc}\u{5d5}\u{5dd}  \u{645}\u{631}\u{62d}\u{628}\u{627}\t\u{20ac}5 \u{1f600} I'LL we've <|im_end|> end   ";

const most = 750 * painter.wide;
const Static = struct {
    var maker: musician.Musician = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [2][most]f32 = undefined;
    var ids: [2][256]u32 = undefined;
};
var io: std.Io = undefined;
var failed = false;
/// Comparisons made.
var compared: usize = 0;
/// What the device holds before any part.
var empty: u64 = 0;
var folder: []const u8 = "";

fn reference(name: []const u8, out: []f32) ![]f32 {
    var path: [1200]u8 = undefined;
    const full = try std.fmt.bufPrint(&path, "{s}/{s}.f32", .{ folder, name });
    const bytes = std.Io.Dir.cwd().readFile(io, full, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ full, err });
        return err;
    };
    if (bytes.len == 0 or bytes.len == out.len * 4) {
        std.debug.print("the reference {s} is empty or too long\n", .{full});
        return error.BadReference;
    }
    return out[0 .. bytes.len / 4];
}
/// The length of the difference as a part of the length of the reference.
fn compare(name: []const u8, got: []const f32, limit: f64) !void {
    const want = try reference(name, &Static.want);
    compared += 1;
    if (got.len != want.len) {
        std.debug.print("{s}: {d} numbers, {d} expected\n", .{ name, got.len, want.len });
        failed = true;
        return;
    }
    var off: f64 = 0;
    var whole: f64 = 0;
    for (got, want) |g, w| {
        off += (@as(f64, g) - w) * (@as(f64, g) - w);
        whole += @as(f64, w) * w;
    }
    const part = @sqrt(off / @max(whole, 1e-30));
    // (written so that what is no number fails)
    const good = part <= limit and whole > 0;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var eight = false;
    var count: usize = 0;
    var folders: [2][]const u8 = undefined;
    var wanted: std.EnumSet(Part) = .empty;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (std.mem.eql(u8, arg, "--eight")) {
            eight = true;
        } else if (count < 2) {
            if (arg.len > Static.folders[0].len) return error.PathTooLong;
            @memcpy(Static.folders[count][0..arg.len], arg);
            folders[count] = Static.folders[count][0..arg.len];
            count += 1;
        } else wanted.insert(std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart);
    }
    if (count < 2) return error.MissingFolders;
    folder = folders[1];
    try Static.pool.start(12);
    defer Static.pool.stop();
    const names = [_][]const u8{
        "Qwen3-Embedding-0.6B/tokenizer.json", "Qwen3-Embedding-0.6B/model.safetensors",     "acestep-v15-turbo/model.safetensors",
        "acestep-v15-turbo/silence_latent.pt", "vae/diffusion_pytorch_model.safetensors", "acestep-5Hz-lm-0.6B/model.safetensors",
    };
    var maps: [names.len]std.Io.File.MemoryMap = undefined;
    for (names, &maps) |name, *m| {
        var path: [1200]u8 = undefined;
        m.* = try gen.mapFile(io, try std.fmt.bufPrint(&path, "{s}/{s}", .{ folders[0], name }));
    }
    const m = &Static.maker;
    m.open(.{ .tokenizer = maps[0].memory, .reader = maps[1].memory, .painter = maps[2].memory, .silence = maps[3].memory, .coder = maps[4].memory, .planner = maps[5].memory }) catch |err| return trouble(err);
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    // The painter is the largest: its matrices, and a short song.
    const size: usize = if (eight) 3 << 30 else 9 << 29;
    m.device = if (on_card) gen.device.Device.onCard(&Static.pool, &Static.card, size) catch |err| return trouble(err) else .onProcessor(&Static.pool, try gen.System.take(size));
    defer m.device.close();
    m.sound.open(&m.device) catch |err| return trouble(err);
    defer m.sound.close();
    empty = m.device.used;
    for (std.enums.values(Part)) |part| {
        if (wanted.count() != 0 and !wanted.contains(part)) continue;
        const start = gen.device.now();
        m.device.used = empty;
        const before = compared;
        check(m, part, on_card, eight) catch |err| return trouble(err);
        if (compared == before) {
            failed = true;
            std.debug.print("{t}: nothing was compared: WRONG\n", .{part});
        }
        std.debug.print("  {t}: {d} ms\n", .{ part, (gen.device.now() - start) / 1_000_000 });
    }
    if (compared == 0) failed = true;
    std.debug.print("{s}: {d} comparisons; at most {d} MB in use\n", .{ if (failed) "FAIL" else "PASS", compared, m.device.peak >> 20 });
    return @intFromBool(failed);
}
fn trouble(err: anyerror) anyerror {
    var room: [1400]u8 = undefined;
    std.debug.print("{t}: {s} {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
    if (Static.card.context != null) std.debug.print("{s}\n", .{Static.card.trouble(&room)});
    return err;
}

fn check(m: *musician.Musician, part: Part, on_card: bool, eight: bool) !void {
    const s = &m.sound;
    const got = &Static.got;
    // The matrices are bf16 in the files, so nothing is lost with them; on
    // the card what they are multiplied with is bf16 as well.
    const limit: f64 = if (on_card) 3e-2 else 2e-3;
    const size: musician.Musician.Size = .{ .rows = 300, .listens = true, .places = 64, .prompt = 32, .text = 40, .lyrics = 200 };
    switch (part) {
        .words => for ([_][2][]const u8{ .{ "tokens_mixed", mixed }, .{ "tokens", text } }) |x| {
            const n = try m.words.encode(x[1], &Static.ids[0], 0);
            for (Static.ids[0][0..n], got[0..n]) |id, *v| v.* = @floatFromInt(id);
            try compare(x[0], got[0..n], 0);
        },
        .read => {
            try m.put(.read, s, size, false, false, null);
            const n = try m.words.encode(text, &Static.ids[0], 0);
            try m.reader.read(s, Static.ids[0][0..n], got[0 .. n * painter.Reader.size]);
            try compare("read", got[0 .. n * painter.Reader.size], limit);
        },
        .conditions => {
            try m.put(.conditions, s, size, false, false, null);
            const said = try reference("in_said", &Static.in[0]);
            const rows = said.len / painter.Reader.size;
            try m.conditions.describe(s, said[0 .. 20 * painter.Reader.size], got[0 .. 20 * painter.wide]);
            try compare("described", got[0 .. 20 * painter.wide], limit);
            try m.conditions.sing(s, said, got[0 .. rows * painter.wide]);
            try compare("sung", got[0 .. rows * painter.wide], limit);
            try m.conditions.listen(s, try reference("in_song", &Static.in[0]), got[0..painter.wide]);
            try compare("colour", got[0..painter.wide], limit);
        },
        .hints => {
            try m.put(.hints, s, size, false, false, null);
            const song = try reference("in_song", &Static.in[0]);
            const n = 20;
            try m.hints.listen(s, song[0 .. n * painter.together * painter.latents], Static.ids[0][0..n]);
            // The six numbers of each before they are steps.
            for (m.hints.before[0..n], 0..) |six, i| got[i * 6 ..][0..6].* = six;
            try compare("before_steps", got[0 .. n * 6], limit);
            // Many of them lie close to the edge of two steps, and may fall to
            // either side as far as the difference allowed above reaches.
            const raw = try reference("before_steps", &Static.in[1]);
            const want = try reference("sounds", &Static.want);
            if (raw.len != n * 6 or want.len != n) return error.BadReference;
            var whole: f32 = 0;
            for (raw) |v| whole += v * v;
            const near: f32 = @sqrt(whole / @as(f32, @floatFromInt(raw.len))) * @as(f32, @floatCast(limit));
            var same: usize = 0;
            var good: usize = 0;
            for (Static.ids[0][0..n], want, 0..) |a, b, i| {
                var x: u32 = a;
                var y: u32 = @intFromFloat(b);
                for (painter.levels, raw[i * 6 ..][0..6]) |steps, v| {
                    const step = x % steps;
                    same += @intFromBool(step == y % steps);
                    good += @intFromBool(step >= painter.stepOf(v - near, steps) and step <= painter.stepOf(v + near, steps));
                    x /= steps;
                    y /= steps;
                }
            }
            compared += 1;
            if (good != 6 * n) failed = true;
            std.debug.print("sounds: {d} of {d} steps the same, {d} right or at an edge (limit {d}): {s}\n", .{ same, 6 * n, good, 6 * n, if (good != 6 * n) "WRONG" else "ok" });
            for (try reference("in_sounds", &Static.in[0]), Static.ids[0][0..n]) |v, *id| id.* = @intFromFloat(v);
            const out = got[0 .. n * painter.together * painter.latents];
            try m.hints.say(s, Static.ids[0][0..n], out);
            try compare("hints", out, limit);
        },
        .paint => {
            try m.put(.paint, s, size, eight, false, null);
            const seen = try reference("in_seen", &Static.in[0]);
            try m.painter.look(s, seen);
            const context = try reference("in_context", &Static.in[0]);
            const noise = try reference("in_noise", &Static.in[1]);
            try m.painter.way(s, context, noise, 0.9, got[0..noise.len]);
            try compare("way", got[0..noise.len], if (eight) 0.15 else if (on_card) 5e-2 else 3e-3);
        },
        .plan => {
            try m.put(.plan, s, size, false, false, null);
            const p = &m.planner;
            // Two lines of unlike length, and the same token behind both.
            const n = try m.words.encode(text, &Static.ids[0], 0);
            var memory = p.memory;
            try memory.clear(s, planner.layers);
            try p.read(s, &memory, 0, Static.ids[0][0..n]);
            try p.read(s, &memory, 1, Static.ids[0][0..5]);
            try p.follow(s, &memory, sound.words.first_sound + 1234);
            try p.ask(s, 2, sound.words.first_sound, 4096);
            try compare("next_long", p.logits[0][0..4096], limit);
            try compare("next_short", p.logits[1][0..4096], limit);
        },
        .sound => {
            // Halves of f16 on the card.
            const fine: f64 = if (on_card) 1e-2 else 1e-3;
            try m.put(.mouth, s, size, false, false, null);
            const rows = try reference("in_latents", &Static.in[0]);
            const samples = rows.len / stereo.latents * stereo.hop * 2;
            try m.mouth.say(s, rows, 0, got[0..samples]);
            try compare("sound", got[0..samples], fine);
            m.device.used = empty;
            try m.put(.ear, s, size, false, false, null);
            const wave = try reference("in_wave", &Static.in[0]);
            try m.ear.hear(s, wave, 0, got[0..rows.len]);
            try compare("latents", got[0..rows.len], fine);
        },
    }
}
