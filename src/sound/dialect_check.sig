//! Compares each part of the engine for Arabic dialects with numbers that
//! tools/dialect_reference.py made from the same files:
//!
//!   dialect_check MODEL_FOLDER REFERENCE_FOLDER [--card] [--files=NAME] [--dialect=NUMBER] [part ...]
//!
//! MODEL_FOLDER holds MSA.safetensors, MSA.txt and vocos.bin (see
//! tools/sound_engine_dialects.sig), or those of another NAME. For ALL,
//! NUMBER says the dialect, as it did to the reference. Without --card the processor does all
//! the work. Prints a line for each result, and PASS or FAIL at the end; a
//! part that compared nothing is a failure. The last part, "make", compares
//! the whole way with the same noise: 8 steps with guidance.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const dialects = sound.dialects;
const letters = dialects.letters;
const painter = dialects.painter;
const sounder = dialects.sounder;

const Part = enum { rows, letters, paint, sound, make };

const most = 1 << 20;
const Static = struct {
    var maker: dialects.Dialects = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [2][most]f32 = undefined;
    var said: [letters.most]u16 = undefined;
};
/// What the reference reads as well.
const words = "مرحبا بكم. كيف الحال؟ abc é";
var io: std.Io = undefined;
var failed = false;
/// Told to the model for all dialects.
var sign: u21 = letters.signOf(0);
/// Comparisons made.
var compared: usize = 0;
var folder: []const u8 = "";

fn reference(name: []const u8, out: []f32) ![]f32 {
    var room: [1200]u8 = undefined;
    const path = try std.fmt.bufPrint(&room, "{s}/{s}.f32", .{ folder, name });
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
    var names: [2][40]u8 = undefined;
    var files: [2][]const u8 = .{ "MSA.safetensors", "MSA.txt" };
    var all = false;
    var count: usize = 0;
    var folders: [2][]const u8 = undefined;
    var wanted: std.EnumSet(Part) = .empty;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (std.mem.cutPrefix(u8, arg, "--files=")) |name| {
            for (&files, &names, [_][]const u8{ "safetensors", "txt" }) |*f, *room, kind| f.* = try std.fmt.bufPrint(room, "{s}.{s}", .{ name, kind });
            all = std.mem.eql(u8, name, "ALL");
        } else if (std.mem.cutPrefix(u8, arg, "--dialect=")) |number| {
            const n = try std.fmt.parseInt(u4, number, 10);
            if (n > 12) return error.UnknownDialect;
            sign = letters.signOf(n);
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
        .painter = try map(folders[0], files[0]),
        .painter_name = files[0],
        .letters = try map(folders[0], files[1]),
        .letters_name = files[1],
        .all = all,
        .sounder = try map(folders[0], dialects.sounder_name),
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

fn check(m: *dialects.Dialects, part: Part, on_card: bool) !void {
    const h = &m.hand;
    const d = &m.device;
    // (16 bits on the card, 32 on the processor)
    const limit: f64 = if (on_card) 3e-2 else 2e-3;
    const bands = painter.bands;
    var unknown: usize = 0;
    const said = Static.said[0..try m.write(words, "", sign, &unknown, &Static.said)];
    switch (part) {
        .rows => {
            const x = try reference("in_sound", &Static.in[0]);
            const heard = Static.got[0 .. sounder.rowsFor(x.len) * bands];
            sounder.listen(d.pool, x, heard);
            try compare("rows", heard, 1e-4);
        },
        .letters => {
            const numbers = Static.got[0..said.len];
            for (numbers, said) |*o, s| o.* = @floatFromInt(s);
            try compare("letters", numbers, 0);
            const n = (try reference("in_noise", &Static.in[0])).len / bands;
            try compare("read", try m.painter.reading(h, said, n, false), limit);
            try compare("unread", try m.painter.reading(h, said, n, true), limit);
        },
        .paint, .make => {
            const mark = d.used;
            defer d.used = mark;
            const steps = 8;
            const given = try reference("rows", &Static.in[0]);
            const x = try reference("in_noise", &Static.in[1]);
            const n = x.len / bands;
            try m.painter.begin(h, given, n, said, steps);
            if (part == .paint) {
                const way = Static.got[0..x.len];
                for ([_]usize{ 0, 5 }, [_][2][]const u8{ .{ "way_0", "free_0" }, .{ "way_5", "free_5" } }) |step, name| {
                    try m.painter.ask(h, x, step, false, way);
                    try compare(name[0], way, limit);
                    try m.painter.ask(h, x, step, true, way);
                    try compare(name[1], way, limit);
                }
                return;
            }
            for (0..steps) |s| try m.painter.advance(h, x, s, 2);
            try compare("made", x, 2 * limit);
        },
        .sound => {
            const given = try reference("rows", &Static.in[0]);
            const n = given.len / bands;
            const waves = Static.got[0 .. n * 2 * sounder.bins];
            try m.sounder.hear(h, given, waves);
            try compare("waves", waves, limit);
            const heard = Static.in[1][0..sounder.soundFor(n)];
            sounder.wavesToSound(waves, heard);
            try compare("sound", heard, 2 * limit);
            // The same waves as the reference's, so only our transform counts.
            sounder.wavesToSound(try reference("waves", &Static.got), heard);
            try compare("sound", heard, 1e-4);
        },
    }
}
