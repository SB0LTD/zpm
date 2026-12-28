//! Finds what each of the eight feelings does to a voice of ZONOS3-Mini, from
//! recordings, and writes it as feelings.safetensors, which
//! sound_engine_feelings.sig speaks with. As src/sound/feelings/found.safetensors
//! it is built into the engine:
//!
//!   feelings_tool MODEL_FOLDER LIST.tsv OUT.safetensors [--about TEXT] [--threads N]
//!
//! A line of the list is "speaker TAB feeling TAB file.wav". A feeling is
//! happy, angry, sad, afraid, disgusted, melancholic, surprised, calm or
//! neutral. Of each speaker the recordings with a feeling are held against
//! the neutral ones, so each needs some of these. Lines that begin with "#"
//! are passed over. tools/feelings_list.py makes a list of collections with
//! free licences and of recordings that our own speech engine made.
//!
//! --about: where the recordings came from, kept in the file. Works on the
//! processor; the model's own ready directions are not read: they come from
//! recordings that may not be used in business.
//!
//! It tells for each feeling how many speakers there were, how long its
//! direction is, and how often it was heard rightly from speakers that were
//! left out. Around 0.11 would be chance.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const actor = sound.actor;
const feelings = actor.feelings;
const finder = sound.finder;
const delivery = sound.delivery;
const heard_rate = actor.impression.rate;
const voice_seconds = actor.impression.max_seconds;

const Static = struct {
    var argv: [32768]u8 = undefined;
    var words: [4][2048]u8 = undefined;
    var pool: Pool = .{};
    var file: actor.thinker.File = .{};
    var ears: actor.impression.Impression = undefined;
    var all: finder.Finder = undefined;
    var heard: [voice_seconds * heard_rate]f32 = undefined;
    var directions: feelings.Directions = .{};
    /// Names of the speakers, one after another.
    var names: [256 << 10]u8 = undefined;
    var name_at: [finder.max_speakers + 1]u32 = undefined;
    var out: [feelings.Directions.file_values * 4 + 8192]u8 = undefined;
};
var io: std.Io = undefined;
var speakers: usize = 0;

fn usage() u8 {
    std.debug.print("feelings_tool MODEL_FOLDER LIST.tsv OUT.safetensors [--about TEXT] [--threads N]\n", .{});
    return 2;
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var given: [3][]const u8 = undefined;
    var n: usize = 0;
    var about: []const u8 = "";
    var threads: usize = 8;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |x| {
        if (std.mem.eql(u8, x, "--threads")) {
            threads = std.fmt.parseInt(usize, try arguments.next() orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, x, "--about")) {
            const text = try arguments.next() orelse return usage();
            if (text.len > Static.words[3].len) return usage();
            @memcpy(Static.words[3][0..text.len], text);
            about = Static.words[3][0..text.len];
        } else {
            if (n == given.len or x.len > Static.words[0].len) return usage();
            @memcpy(Static.words[n][0..x.len], x);
            given[n] = Static.words[n][0..x.len];
            n += 1;
        }
    }
    if (n != given.len) return usage();
    try Static.pool.start(std.math.clamp(threads, 1, 16));
    defer Static.pool.stop();

    var path: [2200]u8 = undefined;
    var model = try gen.mapFile(io, try std.fmt.bufPrint(&path, "{s}/model.safetensors", .{given[0]}));
    defer model.destroy(io);
    const memory = try gen.System.take(actor.impression.room_bytes);
    defer gen.System.give(memory);
    open(model.memory, memory) catch |err| {
        std.debug.print("model.safetensors: {t}: {s}\n", .{ err, gen.weights.misfit });
        return 1;
    };
    var list = try gen.mapFile(io, given[1]);
    defer list.destroy(io);

    const f = &Static.all;
    f.n = 0;
    f.speakers = 0;
    var bad: usize = 0;
    var lines = std.mem.tokenizeAny(u8, list.memory, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const speaker = parts.next().?;
        const feeling = parts.next() orelse "";
        const file = parts.next() orelse "";
        const kind: usize = if (std.mem.eql(u8, feeling, "neutral")) finder.none else if (std.meta.stringToEnum(feelings.Feeling, feeling)) |x| @intFromEnum(x) else {
            std.debug.print("no such feeling: {s}\n", .{line});
            return 1;
        };
        var voice: feelings.Voice = undefined;
        listen(file, &voice) catch |err| {
            std.debug.print("left out, {t}: {s}\n", .{ err, file });
            bad += 1;
            continue;
        };
        f.add(&voice, kind, try numberOf(speaker)) catch |err| {
            std.debug.print("{t}: at most {d} recordings of {d} speakers\n", .{ err, finder.max_recordings, finder.max_speakers });
            return 1;
        };
        if (f.n % 100 == 0) std.debug.print("{d} recordings\r", .{f.n});
    }
    std.debug.print("{d} recordings of {d} speakers, {d} left out\n", .{ f.n, speakers, bad });
    var missing: usize = 0;
    const found = f.find(&Static.directions, &missing) catch |err| {
        if (err == error.NoSpeakers) std.debug.print("no speaker is both neutral and {t}\n", .{@as(feelings.Feeling, @enumFromInt(missing))}) else std.debug.print("{t}\n", .{err});
        return 1;
    };
    for (0..finder.kinds) |k| {
        const share = if (found.heard[k] == 0) 0 else @as(f64, @floatFromInt(found.right[k])) / @as(f64, @floatFromInt(found.heard[k]));
        if (k == finder.none) {
            std.debug.print("neutral: heard rightly {d:.2} of {d}\n", .{ share, found.heard[k] });
            continue;
        }
        const way = &Static.directions.way[k];
        std.debug.print("{t}: {d} speakers, length {d:.3}, heard rightly {d:.2} of {d}\n", .{ @as(feelings.Feeling, @enumFromInt(k)), found.speakers[k], @sqrt(actor.numbers.dot(way, way)), share, found.heard[k] });
    }
    std.debug.print("as sure as {d}\n", .{found.sure});
    const bytes = try Static.directions.write(about, &Static.out);
    const out = try std.Io.Dir.cwd().createFile(io, given[2], .{});
    defer out.close(io);
    try out.writePositionalAll(io, bytes, 0);
    std.debug.print("{s}: {d} bytes\n", .{ given[2], bytes.len });
    return 0;
}
fn open(bytes: []const u8, memory: []align(4096) u8) !void {
    try Static.file.open(bytes);
    try Static.ears.open(&Static.file, &Static.pool, memory);
}
fn listen(path: []const u8, voice: *feelings.Voice) !void {
    var map = try gen.mapFile(io, path);
    defer map.destroy(io);
    const Source = struct {
        in: sound.sound_in.Source,
        pub fn at(self: *const @This(), i: i64) f32 {
            if (i < 0 or i >= self.in.frames) return 0;
            const size = self.in.info.frameBytes();
            return self.in.info.mono(self.in.data[@as(usize, @intCast(i)) * size ..][0..size]);
        }
    };
    const source: Source = .{ .in = try .open(map.memory) };
    const from = source.in.rate;
    const x = delivery.trim(delivery.atRate(&source, @min(source.in.frames, voice_seconds * @as(usize, from)), from, heard_rate, &Static.heard), heard_rate / 20);
    if (x.len < heard_rate / 2) return error.TooShort;
    try Static.ears.listen(x, voice);
}
/// The speaker's place in the names, a new one at their end.
fn numberOf(name: []const u8) !usize {
    if (speakers == 0) Static.name_at[0] = 0;
    for (0..speakers) |i| if (std.mem.eql(u8, name, Static.names[Static.name_at[i]..Static.name_at[i + 1]])) return i;
    const at = Static.name_at[speakers];
    if (speakers == finder.max_speakers or at + name.len > Static.names.len) return error.TooManySpeakers;
    @memcpy(Static.names[at..][0..name.len], name);
    speakers += 1;
    Static.name_at[speakers] = @intCast(at + name.len);
    return speakers - 1;
}
