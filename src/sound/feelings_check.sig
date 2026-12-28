//! Compares each part of the speech with feelings with numbers that
//! tools/feelings_reference.py made from the same files:
//!
//!   feelings_check MODEL_FOLDER REFERENCE_FOLDER [part ...]
//!
//! Prints a line for each result, and PASS or FAIL at the end; a part that
//! compared nothing is a failure. The last part, "say", needs no reference:
//! the reference's voice speaks a sentence twice with the same seed; as
//! REFERENCE_FOLDER/said.f32 it can be heard (44.1 kHz, one channel, numbers
//! of 32 bits). With a feelings.safetensors in the model's folder it is
//! spoken once more with each feeling, as said_happy.f32 and so on.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const actor = sound.actor;
const ears = sound.converter.ears;
const thinker = actor.thinker;
const books = thinker.books;

const Part = enum { hear, letters, next, play, say };
const most = 1 << 20;
const Static = struct {
    var player: actor.Actor = undefined;
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var in: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var texts: [16 << 10]u8 = undefined;
    var ids: [actor.letters.max_text]u32 = undefined;
    var directions: actor.feelings.Directions = .{};
    var said: [2][actor.max_samples]f32 = undefined;
};
var io: std.Io = undefined;
var failed = false;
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
    // (written so that what is no number fails)
    const good = part <= limit and whole > 0;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var count: usize = 0;
    var folders: [2][]const u8 = undefined;
    var wanted: std.EnumSet(Part) = .empty;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (count < 2) {
            if (arg.len > Static.folders[0].len) return error.PathTooLong;
            @memcpy(Static.folders[count][0..arg.len], arg);
            folders[count] = Static.folders[count][0..arg.len];
            count += 1;
        } else wanted.insert(std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart);
    }
    if (count < 2) return error.MissingFolders;
    folder = folders[1];
    try Static.pool.start(8);
    defer Static.pool.stop();
    const memory = try gen.System.take(actor.room_bytes);
    const from = gen.device.now();
    Static.player.open(.{
        .thinker = try map(folders[0], "model.safetensors"),
        .letters = try map(folders[0], "tokenizer.json"),
        .sounder = try map(folders[0], "zac-1-decoder-keep2_plain.safetensors"),
    }, &Static.pool, memory) catch |err| return trouble(err);
    std.debug.print("loaded in {d} ms, {d} MB set aside\n", .{ (gen.device.now() - from) / 1_000_000, actor.room_bytes >> 20 });
    for (std.enums.values(Part)) |part| {
        if (wanted.count() != 0 and !wanted.contains(part)) continue;
        const start = gen.device.now();
        const before = compared;
        check(folders[0], part) catch |err| return trouble(err);
        if (compared == before) {
            failed = true;
            std.debug.print("{t}: nothing was compared: WRONG\n", .{part});
        }
        std.debug.print("  {t}: {d} ms\n", .{ part, (gen.device.now() - start) / 1_000_000 });
    }
    if (compared == 0) failed = true;
    std.debug.print("{s}: {d} comparisons\n", .{ if (failed) "FAIL" else "PASS", compared });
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
    std.debug.print("{t}: {s} {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
    return err;
}
fn likeness() !actor.Voice {
    const x = try reference("likeness", &Static.in);
    if (x.len != thinker.likeness) return error.BadReference;
    return x[0..thinker.likeness].*;
}

fn check(model: []const u8, part: Part) !void {
    const p = &Static.player;
    switch (part) {
        .hear => {
            const low = try reference("in_low", &Static.in);
            for (Static.got[0..low.len], low) |*y, x| y.* = x * 32768;
            const n = ears.likenessCount(low.len) * ears.pitches;
            const high = Static.said[0][0..n];
            ears.kaldiRows(&Static.pool, Static.got[0..low.len], .hamming, high);
            try compare("rows", high, 1e-3);
            var who: actor.Voice = undefined;
            try p.learn(low, &who);
            try compare("likeness", &who, 5e-3);
            try p.impression.know(try reference("rows", &Static.in), &who);
            try compare("likeness", &who, 2e-3);
        },
        .letters => {
            var room: [1200]u8 = undefined;
            const all = try std.Io.Dir.cwd().readFile(io, try pathOf("in_texts.txt", &room), &Static.texts);
            var each = std.mem.splitScalar(u8, all, '\n');
            var i: usize = 0;
            while (each.next()) |line| : (i += 1) {
                const ids = try p.letters.encode(line, &Static.ids);
                var name: [32]u8 = undefined;
                const want = try reference(try std.fmt.bufPrint(&name, "letters_{d}", .{i}), &Static.want);
                var same: usize = 0;
                for (0..@min(ids.len, want.len)) |k| {
                    if (@as(f32, @floatFromInt(ids[k])) != want[k]) break;
                    same += 1;
                }
                const good = same == want.len and ids.len == want.len;
                compared += 1;
                if (!good) failed = true;
                std.debug.print("letters {d}: {d} of {d}, the first {d} the same: {s}\n", .{ i, ids.len, want.len, same, if (good) "ok" else "WRONG" });
            }
        },
        .next => {
            const who = try likeness();
            const ids = try reference("in_ids", &Static.in);
            for (ids, Static.ids[0..ids.len]) |x, *y| y.* = @intFromFloat(x);
            p.lead(&who, Static.ids[0..ids.len]);
            const follows = try reference("in_follows", &Static.in);
            var name: [32]u8 = undefined;
            for (0..follows.len / books + 1) |i| {
                p.thinker.next(&p.fits);
                // (the weights are bf16 in the file: nothing is shortened here)
                try compare(try std.fmt.bufPrint(&name, "next_{d}", .{i}), &p.fits, 1e-2);
                if (i == follows.len / books) break;
                var row: [books]u16 = undefined;
                for (&row, follows[i * books ..][0..books]) |*y, x| y.* = @intFromFloat(x);
                p.thinker.read(thinker.no_word, &row);
            }
        },
        .play => {
            const x = try reference("in_codes", &Static.in);
            const n = x.len / books;
            for (p.codes[0..n], 0..) |*row, r| for (row, x[r * books ..][0..books]) |*y, v| {
                y.* = @intFromFloat(v);
            };
            try compare("sound", try p.sounder.play(p.codes[0..n], null, &Static.said[0]), 5e-3);
        },
        .say => {
            const who = try likeness();
            const text = "The river was quiet that morning, and nobody spoke.";
            var made: [2]actor.Actor.Said = undefined;
            for (&made, &Static.said) |*m, *room| {
                const from = gen.device.now();
                m.* = try p.say(&who, text, &.{ .seed = 11 }, null, null, room);
                std.debug.print("said {d:.2} s of sound in {d} ms\n", .{ @as(f64, @floatFromInt(m.sound.len)) / actor.rate, (gen.device.now() - from) / 1_000_000 });
            }
            const seconds = @as(f64, @floatFromInt(made[0].sound.len)) / actor.rate;
            compared += 1;
            const good = !made[0].endless and seconds > 1.5 and seconds < 10 and std.mem.eql(f32, made[0].sound, made[1].sound);
            if (!good) failed = true;
            std.debug.print("said: {d:.2} s, the second time the same: {}: {s}\n", .{ seconds, std.mem.eql(f32, made[0].sound, made[1].sound), if (good) "ok" else "WRONG" });
            try keep("said.f32", made[0].sound);
            const found = map(model, "feelings.safetensors") catch return std.debug.print("(no directions of feelings to speak with)\n", .{});
            try Static.directions.read(found);
            for (std.enums.values(actor.feelings.Feeling), 0..) |feeling, i| {
                var mix: actor.feelings.Mix = @splat(0);
                mix[i] = 1;
                var voice: actor.Voice = undefined;
                Static.directions.move(&who, &mix, 0.7, &voice);
                const one = try p.say(&voice, text, &.{ .seed = 11 }, null, null, &Static.said[1]);
                compared += 1;
                if (one.endless) failed = true;
                std.debug.print("said {t}: {d:.2} s: {s}\n", .{ feeling, @as(f64, @floatFromInt(one.sound.len)) / actor.rate, if (one.endless) "WRONG, no end" else "ok" });
                var file: [40]u8 = undefined;
                try keep(try std.fmt.bufPrint(&file, "said_{t}.f32", .{feeling}), one.sound);
            }
        },
    }
}
fn keep(name: []const u8, x: []const f32) !void {
    var room: [1200]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, try pathOf(name, &room), .{});
    defer file.close(io);
    try file.writePositionalAll(io, std.mem.sliceAsBytes(x), 0);
}
