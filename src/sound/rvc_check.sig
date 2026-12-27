//! Compares each part of the engine for voices of RVC with numbers that
//! tools/rvc_reference.py made from the same files:
//!
//!   rvc_check MODEL_FOLDER VOICE.pth REFERENCE_FOLDER [--card] [part ...]
//!
//! MODEL_FOLDER holds content-vec-best.bin and rmvpe.pt. Without --card the
//! processor does all the work. Prints a line for each result, and PASS or
//! FAIL at the end; a part that compared nothing is a failure. The last part,
//! "make", needs no reference: a made-up melody of 34 seconds goes all the
//! way twice with the same seed, in two pieces, and as
//! REFERENCE_FOLDER/made.f32 it can be heard (at the voice's rate, one
//! channel, numbers of 32 bits). It is a buzz and nobody's voice, so it
//! proves the way and the pitch, not the beauty. If the reference folder has
//! an index (voice.index), that is compared and used for the song as well.
//! rvc_reference.py --make makes voices of every form to compare with.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const changer = sound.changer;
const way = changer.way;
const said = changer.said;
const pitch = sound.singer.pitch;

const Part = enum { sound_only, said, index, way, throat, make };

const most = 1 << 20;
const song_rows = 34 * changer.per_second;
/// Rows of 3 * 128 and 2 * 256 numbers.
const room_most = (song_rows + 32) * 896;
const Static = struct {
    var maker: changer.Changer = undefined;
    var card: gen.device.Card = .{};
    var index: changer.index.Index = undefined;
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [3][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [2][most]f32 = undefined;
    var room: [room_most]f32 = undefined;
    var song: [song_rows * changer.frame]f32 = undefined;
    var made: [2][song_rows * changer.throat.max_hop]f32 = undefined;
};
var io: std.Io = undefined;
var failed = false;
/// Comparisons made.
var compared: usize = 0;
var folder: []const u8 = "";
/// The voice's index, if the reference has one.
var like: ?*const changer.index.Index = null;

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
    var folders: [3][]const u8 = undefined;
    var wanted: std.EnumSet(Part) = .empty;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (count < 3) {
            if (arg.len > Static.folders[0].len) return error.PathTooLong;
            @memcpy(Static.folders[count][0..arg.len], arg);
            folders[count] = Static.folders[count][0..arg.len];
            count += 1;
        } else wanted.insert(std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart);
    }
    if (count < 3) return error.MissingFolders;
    folder = folders[2];
    try Static.pool.start(12);
    defer Static.pool.stop();
    const m = &Static.maker;
    m.read(.{ .said = try map(folders[0], changer.said_name), .pitch = try map(folders[0], changer.pitch_name) }) catch |err| return trouble(err);
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    const need = m.need(&Static.pool, on_card) catch |err| return trouble(err);
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(@intCast(need));
    const from = gen.device.now();
    m.begin(&Static.pool, if (on_card) &Static.card else null, memory, null, .{}) catch |err| return trouble(err);
    defer m.end();
    gen.weights.file_name = folders[1];
    const voice = gen.mapFile(io, folders[1]) catch |err| {
        std.debug.print("{s}: {t}\n", .{ folders[1], err });
        return err;
    };
    m.voice(voice.memory) catch |err| return trouble(err);
    m.speaker(0) catch |err| return trouble(err);
    const form = m.form.?;
    std.debug.print("the voice: {d} Hz, {d} speakers, {d} numbers a row, steps {any}, with pitch: {}\n", .{ form.rate(), form.speakers, form.said, form.steps[0..form.stages], form.pitched });
    var room: [1200]u8 = undefined;
    const beside = try pathOf("voice.index", &room);
    if (gen.mapFile(io, beside)) |file| {
        try Static.index.open(file.memory);
        if (Static.index.wide != form.said) return error.IndexOfAnotherVoice;
        like = &Static.index;
        std.debug.print("the index: {d} rows in {d} lists\n", .{ Static.index.count, Static.index.lists });
    } else |err| if (err != error.FileNotFound) {
        std.debug.print("{s}: {t}\n", .{ beside, err });
        return err;
    }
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
        if (part == .index and like == null and wanted.count() == 0) {
            std.debug.print("  index: left out, the voice has none beside it\n", .{});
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

fn check(m: *changer.Changer, part: Part, on_card: bool) !void {
    const h = &m.hand;
    const form = m.form.?;
    // (16 bits on the card, 32 on the processor)
    const limit: f64 = if (on_card) 3e-2 else 2e-3;
    switch (part) {
        .sound_only => {
            const low = try reference("in_low", &Static.in[0]);
            const cleared = Static.got[0..low.len];
            @memcpy(cleared, low);
            changer.clear(cleared);
            try compare("clear", cleared, 1e-5);
            const loud = try reference("in_loud", &Static.in[1]);
            changer.louden(low, loud, 480, 0.25);
            try compare("louder", loud, 1e-4);
        },
        .said => {
            const x = try reference("clear", &Static.in[0]);
            const n = said.count(x.len);
            try m.said.hear(h, x, said.wide, Static.got[0 .. n * said.wide]);
            try compare("said", Static.got[0 .. n * said.wide], limit);
            try m.said.hear(h, x, said.narrow, Static.got[0 .. n * said.narrow]);
            try compare("early", Static.got[0 .. n * said.narrow], limit);
        },
        .index => if (like) |rows| {
            const x = try reference("in_plain", &Static.in[0]);
            if (x.len % rows.wide != 0) return error.BadReference;
            rows.blend(&Static.pool, x, 0.75);
            try compare("mixed", x, 1e-4);
        },
        .way => {
            const told = try reference("in_told", &Static.in[0]);
            const hz = try reference("in_hz", &Static.in[1]);
            var steps: [1000]u8 = undefined;
            for (hz, steps[0..hz.len], Static.got[0..hz.len]) |v, *s, *y| {
                s.* = changer.coarse(v);
                y.* = @floatFromInt(s.*);
            }
            try compare("steps", Static.got[0..hz.len], 1e-9);
            const n = hz.len * way.wide;
            const mean = Static.got[0..n];
            const spread = Static.got[n..][0..n];
            try m.way.read(h, told, steps[0..hz.len], mean, spread);
            try compare("mean", mean, limit);
            try compare("spread", spread, limit);
            const x = try reference("in_noisy", &Static.in[0]);
            try m.way.back(h, x);
            try compare("way", x, limit);
        },
        .throat => {
            const x = try reference("in_way", &Static.in[0]);
            const source = try reference("in_source", &Static.in[1]);
            const out = Static.got[0..source.len];
            try m.throat.make(h, x, source, out);
            try compare("sound", out, limit);
        },
        .make => {
            const hop: usize = @intCast(form.hop());
            const room = Static.room[0..changer.Changer.roomFor(Static.song.len)];
            var pieces: usize = 0;
            for (&Static.made) |*out| {
                const from = gen.device.now();
                // (the way there changes the song itself)
                buzz(&Static.song, changer.rate, 165);
                pieces = try m.change(&.{ .shift = 12, .blend = if (like != null) 0.75 else 0, .seed = 11 }, &Static.song, room, like, null, out[0 .. song_rows * hop]);
                std.debug.print("made {d} s in {d} pieces in {d} ms\n", .{ song_rows / changer.per_second, pieces, (gen.device.now() - from) / 1_000_000 });
            }
            compared += 1;
            const made = Static.made[0][0 .. song_rows * hop];
            var loud: f64 = 0;
            for (made) |x| loud += @as(f64, x) * x;
            loud = @sqrt(loud / @as(f64, @floatFromInt(made.len)));
            const same = std.mem.eql(f32, made, Static.made[1][0..made.len]);
            const good = pieces == 2 and loud > 0.002 and loud < 0.7 and same;
            if (!good) failed = true;
            std.debug.print("made: loudness {d:.3}, the second time the same: {}: {s}\n", .{ loud, same, if (good) "ok" else "WRONG" });
            // How high it is in the end, for whoever reads this.
            const again = sound.delivery.atRate(Whole{ .x = made }, made.len, form.rate(), changer.rate, &Static.song);
            const hz = Static.got[0..pitch.Pitch.count(again.len)];
            try m.pitch.hear(h, again, room, .{}, hz);
            std.debug.print("made: at {d:.1} Hz in the middle, {s}\n", .{ sound.singer.middle(hz, &Static.want), if (form.pitched) "about 330 asked for of a real voice" else "this voice takes no pitch" });
            var path: [1200]u8 = undefined;
            const file = try std.Io.Dir.cwd().createFile(io, try pathOf("made.f32", &path), .{});
            defer file.close(io);
            try file.writePositionalAll(io, std.mem.sliceAsBytes(made), 0);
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
