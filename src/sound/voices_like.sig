//! Who speaks in recordings, as the 192 numbers by which the engine that
//! changes voices knows a speaker:
//!
//!   voices_like MODEL_FOLDER LIST.txt OUT.f32 [--card]
//!
//! LIST has the path of a WAV file in each line; OUT gets their numbers, 192
//! in 32 bits for each, in the same order. The first ten seconds of a file
//! count. How alike two are is the cosine between them. tools/voices_crowd.py
//! and the studio's docs/ui/voices_measure.py use it.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const converter = sound.converter;
const values = converter.likeness.values;

const most_files = 16384;
/// Ten seconds at 16 kHz, and the least: a fifth of one.
const most = converter.max_voice * converter.frame_in;
const least = 3200;
const Static = struct {
    var maker: converter.Converter = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var paths: [3][1024]u8 = undefined;
    var list: [4 << 20]u8 = undefined;
    var resampler: sound.sound_in.Resampler = undefined;
    var low: [most]f32 = undefined;
    var out: [most_files * values]f32 = undefined;
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var on_card = false;
    var given: [3][]const u8 = undefined;
    var count: usize = 0;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
            continue;
        }
        if (count == given.len) return error.TooManyArguments;
        if (arg.len > Static.paths[count].len) return error.PathTooLong;
        @memcpy(Static.paths[count][0..arg.len], arg);
        given[count] = Static.paths[count][0..arg.len];
        count += 1;
    }
    if (count != given.len) return error.MissingArguments;
    const list = try std.Io.Dir.cwd().readFile(io, given[1], &Static.list);
    if (list.len == Static.list.len) return error.ListTooLong;
    try Static.pool.start(12);
    defer Static.pool.stop();
    var room: [1400]u8 = undefined;
    const map = try gen.mapFile(io, try std.fmt.bufPrint(&room, "{s}/s3gen.safetensors", .{given[0]}));
    const m = &Static.maker;
    m.* = .{};
    try m.read(map.memory);
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(@intCast(try m.need(&Static.pool, false)));
    try m.begin(&Static.pool, if (on_card) &Static.card else null, memory, null, .{});
    defer m.end();
    var n: usize = 0;
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    while (lines.next()) |path| : (n += 1) {
        if (n == most_files) return error.TooManyFiles;
        one(io, m, path, Static.out[n * values ..][0..values]) catch |err| {
            std.debug.print("{s}: {t}\n", .{ path, err });
            return err;
        };
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = given[2], .data = std.mem.sliceAsBytes(Static.out[0 .. n * values]) });
    std.debug.print("{d} recordings\n", .{n});
    return 0;
}
fn one(io: std.Io, m: *converter.Converter, path: []const u8, out: *[values]f32) !void {
    var map = try gen.mapFile(io, path);
    defer map.destroy(io);
    const source = try sound.sound_in.Source.open(map.memory);
    Static.resampler.init(source);
    // (silence behind one that is too short)
    const low = Static.low[0..std.math.clamp(source.samples(), least, most)];
    Static.resampler.read(0, low);
    try m.who(low, out);
}
