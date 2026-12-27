//! Compares Whisper on the graphics card with Whisper on the processor, with
//! a real model and a real recording:
//!
//!   whisper_check MODEL.bin RECORDING.wav [--card N] [--language CODE] [--hint TEXT]
//!
//! The first 30 seconds are heard by both. Then both read the same tokens,
//! those the processor's side finds most likely, and each time all their
//! scores are compared. At last both write down up to five minutes of the
//! recording, for the times and to read. Prints PASS or FAIL at the end; a
//! check that compared nothing has failed.
const std = @import("std");
const process = @import("sig_process");
const stt = @import("speech_to_text");
const whisper = @import("whisper_card");
const Pool = @import("task_pool").Pool;
const gen = whisper.gen;

/// Tokens that both read one by one.
const steps = 48;
const Static = struct {
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var words: [4][1024]u8 = undefined;
    var file: stt.File = undefined;
    var card: gen.device.Card = .{};
    var net: whisper.Network = undefined;
    var model: stt.Model = undefined;
    var resampler: stt.sound.Resampler = undefined;
    var transcriber: stt.Transcriber = undefined;
    var samples: [stt.model.WINDOW_SAMPLES + stt.mel.WINDOW]f32 = undefined;
    var want: [51_866]f32 = undefined;
    var texts: [2][64 << 10]u8 = undefined;
    var lengths: [2]usize = .{ 0, 0 };
};

fn ms(from: u64) f64 {
    return @as(f64, @floatFromInt(gen.device.now() - from)) / 1e6;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var given: [4][]const u8 = .{ "", "", "", "" };
    var count: usize = 0;
    var number: u8 = 0;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        var to: usize = count;
        var value = arg;
        if (std.mem.startsWith(u8, arg, "--")) {
            const what = std.meta.stringToEnum(enum { @"--card", @"--language", @"--hint" }, arg) orelse return error.UnknownOption;
            value = try arguments.next() orelse return error.MissingValue;
            if (what == .@"--card") {
                number = try std.fmt.parseInt(u8, value, 10);
                continue;
            }
            to = if (what == .@"--language") 2 else 3;
        } else if (count == 2) return error.TooMany else count += 1;
        if (value.len > Static.words[to].len) return error.TooLong;
        @memcpy(Static.words[to][0..value.len], value);
        given[to] = Static.words[to][0..value.len];
    }
    if (count < 2) {
        std.debug.print("whisper_check MODEL.bin RECORDING.wav [--card N] [--language CODE] [--hint TEXT]\n", .{});
        return 2;
    }
    try Static.pool.start(12);
    defer Static.pool.stop();
    const pool = &Static.pool;
    const map = try gen.mapFile(io, given[0]);
    try Static.file.open(map.memory);
    const s = Static.file.shape;
    std.debug.print("{d} lanes, {d} and {d} layers, {d} bands\n", .{ s.state, s.audio_layers, s.text_layers, s.mels });
    const recording = try gen.mapFile(io, given[1]);
    var source = try stt.sound.Source.open(recording.memory);
    // Five minutes are enough.
    source.frames = @min(source.frames, @as(usize, source.rate) * 300);
    Static.resampler.init(source);

    var from = gen.device.now();
    try Static.model.init(&Static.file, try gen.System.take(try Static.model.bytesNeeded(&Static.file)), pool, null);
    std.debug.print("processor: loaded in {d:.0} ms\n", .{ms(from)});
    const net = &Static.net;
    from = gen.device.now();
    try Static.card.openOne(number);
    defer Static.card.close();
    std.debug.print("{s}: opened in {d:.0} ms\n", .{ Static.card.name, ms(from) });
    from = gen.device.now();
    net.open(&Static.file, pool, &Static.card, &.{}, null, .{}) catch |err| return trouble(err);
    defer net.close();
    std.debug.print("card: loaded in {d:.0} ms, {d} MB of {d} are the model\n", .{ ms(from), net.device.used >> 20, net.device.size >> 20 });

    // ── One window ──
    const before = stt.mel.WINDOW / 2;
    @memset(Static.samples[0..before], 0);
    Static.resampler.read(0, Static.samples[before..]);
    from = gen.device.now();
    try Static.model.hear(&Static.samples, .{});
    const slow = ms(from);
    from = gen.device.now();
    net.hear(&Static.samples, .{}) catch |err| return trouble(net.why orelse err);
    std.debug.print("half a minute heard: processor {d:.0} ms, card {d:.0} ms\n", .{ slow, ms(from) });

    var compared: usize = 0;
    var same: usize = 0;
    var worst: f64 = 0;
    var sum: f64 = 0;
    var times: [2]f64 = .{ 0, 0 };
    const multilingual = s.vocabulary > 51_864;
    const start: u32 = if (multilingual) 50_258 else 50_257;
    const place = stt.transcribe.languageOf(if (given[2].len == 0) "en" else given[2]) orelse return error.UnknownLanguage;
    const more: u32 = if (s.vocabulary > 51_865) 100 else 99;
    const head = [_]u32{ start, start + 1 + @as(u32, @intCast(place)), start + 1 + more + 1 };
    var token: [1]u32 = undefined;
    for (0..steps) |i| {
        // The first tokens together, as most of a text's beginning is read.
        const tokens: []const u32 = if (i != 0) &token else if (multilingual) &head else head[0..1];
        from = gen.device.now();
        const a = try Static.model.next(tokens, .{});
        times[0] += ms(from);
        const want = Static.want[0..a.len];
        @memcpy(want, a);
        from = gen.device.now();
        const got = net.next(tokens, .{}) catch |err| return trouble(net.why orelse err);
        times[1] += ms(from);
        // Without what all scores have in common, which says nothing.
        level(want);
        level(got);
        const off = whisper.apart(got, want);
        worst = @max(worst, off);
        // (what is no number must not pass)
        if (!(off < 1e9)) worst = std.math.inf(f64);
        sum += off;
        compared += 1;
        token[0] = @intCast(std.mem.findMax(f32, want));
        same += @intFromBool(std.mem.findMax(f32, got) == token[0]);
    }
    const mean = sum / @as(f64, @floatFromInt(compared));
    // Products of 16 bits on the card, of 32 with weights of 16 here. A choice
    // between two that are nearly alike may fall to either side.
    const good = compared == steps and worst <= 5e-2 and mean <= 2e-2 and same + 2 >= steps;
    std.debug.print("{d} times all scores: off by {e:.2} (limit 2e-2), at worst {e:.2} (limit 5e-2); the same choice {d} times (at least {d}): {s}\n", .{ compared, mean, worst, same, steps - 2, if (good) "ok" else "WRONG" });
    std.debug.print("a token: processor {d:.1} ms, card {d:.1} ms\n", .{ times[0] / steps, times[1] / steps });

    // ── The recording ──
    var failed = !good;
    for (0..2) |side| {
        Static.transcriber.init(if (side == 0) .of(stt.Model, &Static.model) else .of(whisper.Network, net), &Static.file);
        Static.transcriber.now = &gen.device.now;
        var which = side;
        const r = Static.transcriber.run(&Static.resampler, .{ .language = if (given[2].len == 0) null else place, .hint = given[3] }, .{ .context = &which, .phrase = &phrase, .progress = &progress }, .{}) catch |err| return if (side == 1) trouble(net.why orelse err) else err;
        const text = Static.texts[side][0..Static.lengths[side]];
        std.debug.print("\n{s}: {d} windows, {d} unsure, {d} tokens; hearing {d} ms, writing {d} ms\n{s}\n", .{ if (side == 0) "processor" else "card", r.windows, r.unsure, r.tokens, r.hear_ns / 1_000_000, r.write_ns / 1_000_000, text });
        if (r.windows == 0) failed = true;
    }
    const texts = .{ Static.texts[0][0..Static.lengths[0]], Static.texts[1][0..Static.lengths[1]] };
    const alike = commonWords(texts[0], texts[1]);
    // One other choice may lead to other words after it, so not all of them
    // are asked for.
    const near = alike >= 0.9;
    if (!near) failed = true;
    std.debug.print("\n{d:.1} % of the words are the same (at least 90): {s}\n", .{ alike * 100, if (near) "ok" else "WRONG" });
    std.debug.print("{s}: {d} MB of the card in use at most, {d} set aside\n", .{ if (failed) "FAIL" else "PASS", net.device.peak >> 20, net.device.size >> 20 });
    return @intFromBool(failed);
}
fn trouble(err: anyerror) anyerror {
    var room: [1400]u8 = undefined;
    std.debug.print("{t}: {s}\n", .{ err, Static.card.trouble(&room) });
    return err;
}

fn level(x: []f32) void {
    var sum: f64 = 0;
    for (x) |v| sum += v;
    const mean: f32 = @floatCast(sum / @as(f64, @floatFromInt(x.len)));
    for (x) |*v| v.* -= mean;
}

fn phrase(raw: *anyopaque, _: u64, _: u64, text: []const u8) error{Sink}!void {
    const side = @as(*usize, @ptrCast(@alignCast(raw))).*;
    const n = &Static.lengths[side];
    if (n.* + text.len + 1 > Static.texts[side].len) return error.Sink;
    @memcpy(Static.texts[side][n.*..][0..text.len], text);
    Static.texts[side][n.* + text.len] = '\n';
    n.* += text.len + 1;
}
fn progress(_: *anyopaque, _: u64, _: u64) error{Sink}!void {}

/// The longest run of words that both have in the same order, as a part of
/// the longer text. At most 2048 words count.
fn commonWords(a: []const u8, b: []const u8) f64 {
    const most = 2048;
    const S = struct {
        var words: [2][most][]const u8 = undefined;
        var line: [most + 1]u16 = undefined;
    };
    var n: [2]usize = .{ 0, 0 };
    for ([_][]const u8{ a, b }, 0..) |text, side| {
        var it = std.mem.tokenizeAny(u8, text, " \n");
        while (it.next()) |word| {
            if (n[side] == most) break;
            S.words[side][n[side]] = word;
            n[side] += 1;
        }
    }
    const longer = @max(n[0], n[1]);
    // Two empty texts are a recording without speech: nothing was compared.
    if (longer == 0) return 0;
    @memset(&S.line, 0);
    for (S.words[0][0..n[0]]) |x| {
        var corner: u16 = 0;
        for (S.words[1][0..n[1]], 1..) |y, j| {
            const above = S.line[j];
            S.line[j] = if (std.mem.eql(u8, x, y)) corner + 1 else @max(above, S.line[j - 1]);
            corner = above;
        }
    }
    return @as(f64, @floatFromInt(S.line[n[1]])) / @as(f64, @floatFromInt(longer));
}

test "whisper check: words in common" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 1), commonWords("a b c", "a b\nc"));
    try t.expectEqual(@as(f64, 0.75), commonWords("a x c d", "a b c d"));
    try t.expectEqual(@as(f64, 0.5), commonWords("a b", "b"));
    try t.expectEqual(@as(f64, 0), commonWords("", ""));
}
