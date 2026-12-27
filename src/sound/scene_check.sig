//! Compares each part of the engine for scenes and sounds with numbers that
//! tools/scene_reference.py made from the same files:
//!
//!   scene_check MODEL_FOLDER REFERENCE_FOLDER [--card] [part ...]
//!
//! Without --card the processor does all the work. Prints a line for each
//! result, and PASS or FAIL at the end; a part that compared nothing is a
//! failure. The last part, "make", needs no reference: a scene of ten seconds
//! is made twice with the same seed, and as REFERENCE_FOLDER/made.f32 it can
//! be heard (16 kHz, one channel, numbers of 32 bits).
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const scenes = sound.scenes;
const reader = scenes.reader;
const painter = scenes.painter;
const sounder = scenes.sounder;

const Part = enum { words, read, adapt, levels, paint, sound, make };

const most = 1 << 20;
const Static = struct {
    var maker: scenes.Maker = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [2][most]f32 = undefined;
    var ids: [reader.max_tokens]u32 = undefined;
    var text: [16 << 10]u8 = undefined;
    var made: [2][scenes.max_samples]f32 = undefined;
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
    m.read(.{
        .painter = map(folders[0], "dit_Q8_0.gguf") catch try map(folders[0], "dit.gguf"),
        .reader = try map(folders[0], "t5_encoder.gguf"),
        .sounder = try map(folders[0], "vocoder.gguf"),
        .pieces = try map(folders[0], "spiece.model"),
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

fn check(m: *scenes.Maker, part: Part, on_card: bool) !void {
    const h = &m.hand;
    const d = &m.device;
    // (16 bits on the card, 32 on the processor)
    const limit: f64 = if (on_card) 3e-2 else 2e-3;
    switch (part) {
        .words => {
            const ids = try pieces(m);
            const want = try reference("ids", &Static.want);
            var same: usize = 0;
            for (0..@min(ids.len, want.len)) |k| {
                if (@as(f32, @floatFromInt(ids[k])) != want[k]) break;
                same += 1;
            }
            const good = same == want.len and ids.len == want.len;
            compared += 1;
            if (!good) failed = true;
            std.debug.print("ids: {d} of {d}, the first {d} the same: {s}\n", .{ ids.len, want.len, same, if (good) "ok" else "WRONG" });
        },
        .read => {
            const ids = try pieces(m);
            const x = Static.got[0 .. ids.len * reader.wide];
            try m.reader.read(d, ids, x);
            try compare("read", x, limit);
        },
        .adapt => {
            const x = try reference("read", &Static.in[0]);
            const seconds = try m.painter.adapt(h, x);
            try compare("described", x, limit);
            try compare("seconds", &.{seconds}, limit);
        },
        .levels => {
            const steps = 25;
            var x: [steps + 1]f32 = undefined;
            for (&x, 0..) |*v, i| v.* = painter.level(i, steps);
            try compare("levels", &x, 1e-6);
        },
        .paint => {
            const mark = d.used;
            defer d.used = mark;
            const text = try reference("described", &Static.in[1]);
            try m.painter.begin(h, text, 25);
            const x = try reference("in_noise", &Static.in[0]);
            const way = Static.got[0 .. 2 * x.len];
            try m.painter.ask(h, x, 0, way);
            try compare("way_0", way, limit);
            try m.painter.ask(h, x, 17, way);
            try compare("way_17", way, limit);
            try m.painter.advance(h, x, 0, 5, way);
            try compare("next_0", x, limit);
        },
        .sound => {
            const x = try reference("in_latents", &Static.in[0]);
            const n = x.len / painter.latent;
            const waves = Static.got[0 .. n * 2 * 2 * sounder.bins];
            try m.sounder.hear(h, x, waves);
            try compare("waves", waves, limit);
            const heard = Static.in[1][0 .. n * sounder.frame];
            sounder.wavesToSound(waves, heard);
            try compare("sound", heard, 2 * limit);
            // The same waves as the reference's, so only our transform counts.
            sounder.wavesToSound(try reference("waves", &Static.got), heard);
            try compare("sound", heard, 1e-4);
        },
        .make => {
            const words: scenes.Words = .{
                .caption = "A woman calls her dog in a quiet yard while it barks twice.",
                .speaker = "a cheerful young woman",
                .said = "Come here, Bruno!",
                .sounds = "loud barking",
                .place = "a quiet yard with a few birds",
            };
            var made: [2]scenes.Made = undefined;
            for (&made, &Static.made) |*x, *room| {
                const from = gen.device.now();
                x.* = try m.make(&.{ .words = words, .seconds = 10, .seed = 11 }, null, room);
                std.debug.print("made {d:.2} s of sound in {d} ms; the model found {d:.2} s right\n", .{ @as(f64, @floatFromInt(x.sound.len)) / scenes.rate, (gen.device.now() - from) / 1_000_000, x.seconds });
            }
            compared += 1;
            var loud: f64 = 0;
            for (made[0].sound) |x| loud += @as(f64, x) * x;
            loud = @sqrt(loud / @as(f64, @floatFromInt(made[0].sound.len)));
            const same = std.mem.eql(f32, made[0].sound, made[1].sound);
            const good = made[0].sound.len == 10 * scenes.rate and loud > 0.002 and loud < 0.5 and made[0].seconds > 1 and made[0].seconds < 30 and same;
            if (!good) failed = true;
            std.debug.print("made: loudness {d:.3}, the second time the same: {}: {s}\n", .{ loud, same, if (good) "ok" else "WRONG" });
            var room: [1200]u8 = undefined;
            const file = try std.Io.Dir.cwd().createFile(io, try pathOf("made.f32", &room), .{});
            defer file.close(io);
            try file.writePositionalAll(io, std.mem.sliceAsBytes(made[0].sound), 0);
        },
    }
}
fn pieces(m: *scenes.Maker) ![]const u32 {
    var room: [1200]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io, try pathOf("in_text.txt", &room), &Static.text);
    return m.reader.split(text, &Static.ids).ids;
}
