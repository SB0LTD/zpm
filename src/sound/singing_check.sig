//! Compares each part of the engine for songs in another voice with numbers
//! that tools/singing_reference.py made from the same files:
//!
//!   singing_check MODEL_FOLDER REFERENCE_FOLDER [--card] [part ...]
//!
//! Without --card the processor does all the work. Prints a line for each
//! result, and PASS or FAIL at the end; a part that compared nothing is a
//! failure. The last part, "make", needs no reference: a made-up melody of 34
//! seconds in two pieces goes all the way twice with the same seed, and as
//! REFERENCE_FOLDER/made.f32 it can be heard (24 kHz, one channel, numbers of
//! 32 bits). It is a buzz and no singer, so it proves the way and the pitch,
//! not the beauty.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const singer = sound.singer;
const rows = singer.rows;
const content = singer.content;
const painter = singer.painter;
const sounder = singer.sounder;

const Part = enum { rows, pitch, words, paint, sound, make };

const most = 1 << 20;
const voice_rows = 5 * singer.per_second;
const song_rows = 34 * singer.per_second;
/// For 34 seconds: 100 rows each of 3 * 128 and 2 * 256 numbers.
const room_most = (song_rows * 2 + 32) * 896;
const Static = struct {
    var maker: singer.Singer = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [2][most]f32 = undefined;
    var filters: [rows.paint_filters]f32 = undefined;
    var room: [room_most]f32 = undefined;
    var voice: [2][voice_rows * singer.frame_out]f32 = undefined;
    var song: [song_rows * singer.frame_in]f32 = undefined;
    var made: [2][song_rows * singer.frame_out]f32 = undefined;
};
var io: std.Io = undefined;
var failed = false;
/// Comparisons made.
var compared: usize = 0;
var folder: []const u8 = "";

fn pathOf(name: []const u8, out: *[1200]u8) ![]const u8 {
    return std.fmt.bufPrint(out, "{s}/{s}", .{ folder, name });
}
fn reference(name: []const u8, out: []f32) ![]f32 {
    var room: [1200]u8 = undefined;
    var full: [200]u8 = undefined;
    const path = try pathOf(try std.fmt.bufPrint(&full, "{s}.f32", .{name}), &room);
    const bytes = std.Io.Dir.cwd().readFile(io, path, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ path, err });
        return err;
    };
    if (bytes.len == 0 or bytes.len == out.len * 4) {
        std.debug.print("the reference {s} is empty or too long\n", .{path});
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
    // (written so that what is no number fails; a reference of zeros says
    // nothing)
    const good = part <= limit and whole > 0;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var count: usize = 0;
    var folders: [2][]const u8 = undefined;
    var wanted: std.EnumSet(Part) = .empty;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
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
    const m = &Static.maker;
    var name: []const u8 = "model-svc.pt";
    const bytes = map(folders[0], name) catch other: {
        name = "model-svc-mf.pt";
        break :other try map(folders[0], name);
    };
    m.read(.{
        .singer = bytes,
        .singer_name = name,
        .words = try map(folders[0], singer.words_name),
        .pitch = try map(folders[0], singer.pitch_name),
    }) catch |err| return trouble(err);
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    const need = m.need(&Static.pool, on_card) catch |err| return trouble(err);
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(@intCast(need));
    const from = gen.device.now();
    m.begin(&Static.pool, if (on_card) &Static.card else null, memory, null, .{}) catch |err| return trouble(err);
    defer m.end();
    const d = &m.device;
    const stays = d.used;
    std.debug.print("loaded in {d} ms: {d} MB of weights, {d} MB set aside\n", .{ (gen.device.now() - from) / 1_000_000, stays >> 20, need >> 20 });
    d.peak = stays;
    for (std.enums.values(Part)) |part| {
        if (wanted.count() != 0 and !wanted.contains(part)) continue;
        if (part == .make and !on_card and wanted.count() == 0) {
            std.debug.print("  make: left out, it takes many minutes on the processor; name it to have it\n", .{});
            continue;
        }
        const start = gen.device.now();
        const before = compared;
        check(m, part, on_card) catch |err| return trouble(err);
        if (compared == before) {
            failed = true;
            std.debug.print("{t}: nothing was compared: WRONG\n", .{part});
        }
        if (d.used != stays) {
            failed = true;
            std.debug.print("{t}: memory was not given back: WRONG\n", .{part});
        }
        std.debug.print("  {t}: {d} ms\n", .{ part, (gen.device.now() - start) / 1_000_000 });
    }
    if (compared == 0) failed = true;
    std.debug.print("{s}: {d} comparisons; at most {d} MB in use beside what stays\n", .{ if (failed) "FAIL" else "PASS", compared, (d.peak - stays) >> 20 });
    return @intFromBool(failed);
}
fn map(model: []const u8, name: []const u8) ![]const u8 {
    var path: [1200]u8 = undefined;
    const full = try std.fmt.bufPrint(&path, "{s}/{s}", .{ model, name });
    const m = gen.mapFile(io, full) catch |err| {
        std.debug.print("{s}: {t}\n", .{ full, err });
        return err;
    };
    return m.memory;
}
fn trouble(err: anyerror) anyerror {
    var room: [1400]u8 = undefined;
    std.debug.print("{t}: {s} {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
    if (Static.card.context != null) std.debug.print("{s}\n", .{Static.card.trouble(&room)});
    return err;
}

fn check(m: *singer.Singer, part: Part, on_card: bool) !void {
    const h = &m.hand;
    const d = &m.device;
    // (16 bits on the card, 32 on the processor)
    const limit: f64 = if (on_card) 3e-2 else 2e-3;
    switch (part) {
        .rows => {
            const low = try reference("in_low", &Static.in[0]);
            const high = try reference("in_high", &Static.in[1]);
            const tones = Static.got[0 .. rows.toneCount(low.len) * rows.tone_bands];
            rows.tones(d.pool, low, 0, tones);
            try compare("tones", tones, 1e-4);
            const words = Static.got[0 .. rows.wordCount(low.len) * rows.word_bands];
            rows.words(d.pool, low, words);
            try compare("words", words, 1e-4);
            const paints = Static.got[0 .. rows.paintCount(high.len) * rows.paint_bands];
            (try m.singer_file.tensor("mel.model.mel_basis", &.{ rows.paint_bands, rows.paint_filters / rows.paint_bands })).read(0, &Static.filters);
            rows.paints(d.pool, high, &Static.filters, paints);
            try compare("paints", paints, 1e-4);
        },
        .pitch => {
            const tones = try reference("tones", &Static.want);
            const n = tones.len / rows.tone_bands;
            const all = (n + 31) / 32 * 32;
            const picture = Static.in[1][0 .. all * rows.tone_bands];
            @memset(picture, 0);
            @memcpy(picture[0..tones.len], tones);
            const seen = Static.got[0 .. 3 * picture.len];
            try m.pitch.see(h, picture, seen);
            try compare("seen", seen, limit);
            const low = try reference("in_low", &Static.in[0]);
            const hz = Static.got[0..n];
            try m.pitch.hear(h, low, &Static.room, .{}, hz);
            try heights(hz);
        },
        .words => {
            const low = try reference("in_low", &Static.in[0]);
            // Four rows more than there is sound: they stay zeros.
            const out = Static.got[0 .. (content.Content.count(low.len) + 4) * content.wide];
            try m.content.hear(h, low, out);
            try compare("content", out, limit);
        },
        .paint => {
            const mark = d.used;
            defer d.used = mark;
            const steps: usize = if (m.quick()) 4 else 32;
            const heard = try reference("in_heard", &Static.in[0]);
            const noise = try reference("in_noise", &Static.in[1]);
            const all = heard.len / content.wide;
            const k = noise.len / rows.paint_bands;
            const led = all - k;
            try m.painter.begin(h, heard, steps);
            {
                const given = Static.got[0 .. all * 1024];
                try d.get(std.mem.sliceAsBytes(given), m.painter.given);
                try compare("given", given, limit);
            }
            // (heard is with the device now)
            const both = Static.in[0][0 .. all * rows.paint_bands];
            @memcpy(both[0 .. led * rows.paint_bands], (try reference("paints", &Static.want))[0 .. led * rows.paint_bands]);
            @memcpy(both[led * rows.paint_bands ..], noise);
            const way = Static.got[0 .. 2 * noise.len];
            inline for (.{ "way_0", "way_1" }, 0..) |name, i| {
                const step = i * (steps / 2 + 1);
                try m.painter.ask(h, both, step, true, led, way[0..noise.len]);
                try m.painter.ask(h, noise, step, false, 0, way[noise.len..]);
                try compare(name, way, limit);
            }
            try m.painter.advance(h, both[0 .. led * rows.paint_bands], noise, 0, 2);
            try compare("next_0", noise, limit);
        },
        .sound => {
            const n = 16;
            const paints = try reference("paints", &Static.in[0]);
            const waves = Static.got[0 .. n * 2 * sounder.bins];
            try m.sounder.hear(h, paints[8 * rows.paint_bands ..][0 .. n * rows.paint_bands], waves);
            try compare("waves", waves, limit);
            const heard = Static.in[1][0 .. n * sounder.step];
            sounder.wavesToSound(waves, heard);
            try compare("sound", heard, 2 * limit);
            // The same waves as the reference's, so only our transform counts.
            sounder.wavesToSound(try reference("waves", &Static.got), heard);
            try compare("sound", heard, 1e-4);
        },
        .make => {
            // The voice around 330 Hz, the song around 165: an octave lower.
            buzz(&Static.voice[0], singer.rate, 330);
            buzz(&Static.voice[1], sound.sound_in.RATE, 330);
            const low = Static.voice[1][0 .. voice_rows * singer.frame_in];
            buzz(&Static.song, sound.sound_in.RATE, 165);
            const room = Static.room[0..singer.Singer.roomFor(Static.song.len)];
            var made: [2]singer.Made = undefined;
            for (&made, &Static.made) |*x, *out| {
                const from = gen.device.now();
                const ask: singer.Ask = .{ .steps = if (m.quick()) 4 else 32, .seed = 11 };
                x.* = try m.sing(&ask, .{ &Static.voice[0], low }, &Static.song, room, null, out);
                std.debug.print("made {d} s in {d} pieces in {d} ms: the song at {d:.1} Hz, the voice at {d:.1} Hz, moved by {d}\n", .{ song_rows / singer.per_second, x.pieces, (gen.device.now() - from) / 1_000_000, x.song, x.voice, x.shift });
            }
            compared += 1;
            var loud: f64 = 0;
            for (Static.made[0]) |x| loud += @as(f64, x) * x;
            loud = @sqrt(loud / @as(f64, @floatFromInt(Static.made[0].len)));
            const same = std.mem.eql(f32, &Static.made[0], &Static.made[1]);
            const good = made[0].pieces == 2 and made[0].shift == 12 and loud > 0.002 and loud < 0.7 and same;
            if (!good) failed = true;
            std.debug.print("made: loudness {d:.3}, the second time the same: {}: {s}\n", .{ loud, same, if (good) "ok" else "WRONG" });
            // How high it is sung in the end, for whoever reads this.
            const again = sound.delivery.atRate(Whole{ .x = &Static.made[0] }, Static.made[0].len, singer.rate, sound.sound_in.RATE, &Static.song);
            const hz = Static.got[0..song_rows];
            try m.pitchOf(again, room, .{}, hz);
            std.debug.print("made: sung at {d:.1} Hz in the middle, {d:.1} asked for\n", .{ singer.middle(hz, &Static.want), made[0].song * 2 });
            var path: [1200]u8 = undefined;
            const file = try std.Io.Dir.cwd().createFile(io, try pathOf("made.f32", &path), .{});
            defer file.close(io);
            try file.writePositionalAll(io, std.mem.sliceAsBytes(&Static.made[0]), 0);
        },
    }
}
const Whole = struct {
    x: []const f32,
    pub fn at(w: @This(), i: i64) f32 {
        return if (i < 0 or i >= w.x.len) 0 else w.x[@intCast(i)];
    }
};
/// Notes of a second each with short pauses, and a longer one after 20 s.
fn buzz(x: []f32, rate: u32, hz: f64) void {
    const r: f64 = @floatFromInt(rate);
    var turns: f64 = 0;
    for (x, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / r;
        const note: f64 = @floor(@mod(t, 5));
        const now = hz * std.math.pow(f64, 2, (note - 2 + 0.3 * @sin(std.math.tau * 5 * t)) / 12);
        turns = @mod(turns + now / r, 1);
        var sum: f64 = 0;
        for (1..13) |k| sum += @sin(std.math.tau * turns * @as(f64, @floatFromInt(k))) / @as(f64, @floatFromInt(k));
        const inside = @mod(t, 1);
        const open = @min(1, @min(inside, 0.95 - inside) * 50);
        v.* = @floatCast(if (inside > 0.95 or (t > 20 and t < 20.6)) 0 else 0.2 * sum * open);
    }
}
/// Heights in Hz: both sides must hear a voice in the same rows, but for two
/// that lie just at the limit, and then the same height.
fn heights(got: []const f32) !void {
    const want = try reference("heights", &Static.want);
    compared += 1;
    var other: usize = 0;
    var sung: usize = 0;
    var off: f32 = 0;
    if (got.len == want.len) for (got, want) |g, w| {
        if ((g > 0) != (w > 0)) {
            other += 1;
        } else if (w > 0) {
            sung += 1;
            off = @max(off, @abs(g / w - 1));
        }
    };
    // (a tenth of a half tone is 0.0058)
    const good = got.len == want.len and sung * 2 > want.len and other <= 2 and off < 5e-3;
    if (!good) failed = true;
    std.debug.print("heights: {d} of {d} rows, {d} with a voice, {d} only on one side, off by {e:.2}: {s}\n", .{ got.len, want.len, sung, other, off, if (good) "ok" else "WRONG" });
}
