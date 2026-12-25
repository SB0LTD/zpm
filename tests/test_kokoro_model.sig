//! The published Kokoro-82M against its reference implementation
//! (fixtures/kokoro/manifest.json has sources and licences). Set KOKORO_DIR
//! to a folder with model.safetensors, af_heart.bin, am_michael.bin and
//! en-us.kokorolang; without it the contract says so and passes.
const std = @import("std");
const kokoro = @import("tts_kokoro");
const safetensors = @import("safetensors");

const nn = kokoro.nn;
const model = kokoro.model;
const language_hash = "6d268608046ed00a78cc625e46225a3372d6ed650c2746ed3f34a5eaa3b2a47d";
const model_hash = "235a936cbf762c07625543eec9f76af08bb401151534e692307ecc3ce80c5818";
const voices = [2][2][]const u8{
    .{ "af_heart.bin", "d583ccff3cdca2f7fae535cb998ac07e9fcb90f09737b9a41fa2734ec44a8f0b" },
    .{ "am_michael.bin", "1d1f21dd8da39c30705cd4c75d039d265e9bc4a2a93ed09bc9e1b1225eb95ba1" },
};
/// Sentences of words.tsv that come out exactly as misaki has them. The rest
/// differ where our word classes do ("the rebels rebel"); spaCy is larger.
const same_sentences = 273;

var files: [180 << 20]u8 align(64) = undefined;
var files_used: usize = 0;
var work: [kokoro.workBytes(.{ .max_seconds = 8 })]u8 align(64) = undefined;
var engine: kokoro.Engine = undefined;
var reference_tensors: [16]safetensors.TensorInfo = undefined;
var first_sound: [8 * kokoro.SAMPLE_RATE]f32 = undefined;

fn load(init: std.process.Init, folder: []const u8, name: []const u8, digest: []const u8) ![]const u8 {
    var path: [1024]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, try std.fmt.bufPrint(&path, "{s}/{s}", .{ folder, name }), files[files_used..]);
    files_used = std.mem.alignForward(usize, files_used + bytes.len, 64);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), digest)) return error.WrongFile;
    return bytes;
}

/// Runs the parts of a task last to first: they must not lean on each other.
const Backwards = struct {
    var used: usize = 0;
    fn dispatch(_: *anyopaque, task: *const nn.Task) void {
        var i = task.count;
        while (i > 0) {
            i -= 1;
            task.execute(task.context, i, i + 1);
        }
        used += 1;
    }
    fn parallel() nn.Parallel {
        return .{ .context = &used, .dispatch = &dispatch };
    }
};

fn wordsMatch() !usize {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("fixtures/kokoro/words.tsv"), '\n');
    var same: usize = 0;
    while (lines.next()) |line| {
        const tab = std.mem.findScalar(u8, line, '\t').?;
        var folded_buffer: [512]u8 = undefined;
        var folded: kokoro.normalize.Out = .{ .bytes = &folded_buffer };
        kokoro.normalize.fold(line[0..tab], &folded);
        var printed: [1024]u8 = undefined;
        const got = kokoro.phonemes.print(try engine.pronounce(folded.items(), &work), &printed);
        same += @intFromBool(std.mem.eql(u8, std.mem.trim(u8, got, " "), line[tab + 1 ..]));
    }
    return same;
}

const Pitch = struct {
    want: safetensors.TensorView,
    worst: f64 = 0,
    seen: bool = false,

    fn see(raw: ?*anyopaque, name: []const u8, signal: nn.Signal) void {
        if (!std.mem.eql(u8, name, "curves")) return;
        const self: *Pitch = @ptrCast(@alignCast(raw.?));
        self.seen = signal.rows == self.want.info.size;
        if (self.seen) for (0..signal.rows) |t| {
            // Hertz; a hundredth is far below what an ear can tell.
            self.worst = @max(self.worst, @abs(signal.row(t)[0] - (self.want.floatAt(t) catch return)));
        };
    }
};

fn level(samples: []const f32, first: usize, slope: bool) f64 {
    var sum: f64 = 0;
    for (samples[first..][0..model.FRAME], first..) |x, i| {
        const d: f64 = if (slope) x - (if (i == 0) 0 else samples[i - 1]) else x;
        sum += d * d;
    }
    return @sqrt(sum / model.FRAME);
}

const seeds = 6;

const Listener = struct {
    samples: usize = 0,
    loudest: u16 = 0,
    stop_after: usize = std.math.maxInt(usize),
    fn write(raw: ?*anyopaque, samples: []const i16) bool {
        const self: *Listener = @ptrCast(@alignCast(raw.?));
        self.samples += samples.len;
        for (samples) |x| self.loudest = @max(self.loudest, @abs(x));
        return samples.len <= kokoro.MAX_CHUNK and self.samples < self.stop_after;
    }
    fn sink(self: *Listener) kokoro.Sink {
        return .{ .context = self, .write = write };
    }
};

const Patience = struct {
    left: usize,
    fn requested(raw: ?*anyopaque) bool {
        const self: *Patience = @ptrCast(@alignCast(raw.?));
        if (self.left == 0) return true;
        self.left -= 1;
        return false;
    }
};

pub fn main(init: std.process.Init) !void {
    const out = std.Io.File.stdout();
    const folder = init.environ_map.get("KOKORO_DIR") orelse
        return out.writeStreamingAll(init.io, "SKIP Kokoro model: KOKORO_DIR is not set, the published model was not tested\n");
    try engine.init(try load(init, folder, "model.safetensors", model_hash), try load(init, folder, "en-us.kokorolang", language_hash));
    var voice: [2]kokoro.Voice = undefined;
    for (&voice, voices) |*to, file| to.* = try .parse(try load(init, folder, file[0], file[1]));

    const same = try wordsMatch();
    if (same < same_sentences) {
        std.debug.print("{d} sentences match\n", .{same});
        return error.WrongPhonemes;
    }

    // Two phrases against the reference: how long each sound is and its pitch
    // (exact), and how loud the result is, frame by frame. The source holds
    // noise, so loudness is a mean over seeds, held to the seeds' own spread.
    const fixture = @embedFile("fixtures/kokoro/speech.safetensors");
    var storage: [fixture.len]u8 align(8) = fixture.*;
    const reference = try safetensors.Index.parse(&storage, &reference_tensors);
    var most_memory: usize = 0;
    var worst_pitch: f64 = 0;
    var worst_level: f64 = 0;
    var values: usize = 0;
    var squares: f64 = 0;
    var sums: f64 = 0;
    var count: f64 = 0;
    for (voice, 0..) |v, n| {
        var key: [16]u8 = undefined;
        const ids = reference.view(try std.fmt.bufPrint(&key, "{d}.tokens", .{n})).?;
        const levels = reference.view(try std.fmt.bufPrint(&key, "{d}.levels", .{n})).?;
        const spread = reference.view(try std.fmt.bufPrint(&key, "{d}.spread", .{n})).?;
        var pitch: Pitch = .{ .want = reference.view(try std.fmt.bufPrint(&key, "{d}.pitch", .{n})).? };
        var tokens: [128]u16 = undefined;
        for (tokens[0..ids.info.size], 0..) |*token, i| token.* = ids.data[i * 4];
        const style = v.style(ids.info.size - 2);
        const settings: model.Settings = .{ .max_frames = 320, .noise = false };

        var arena: nn.Arena = .{ .bytes = &work };
        var net: nn.Net = .{ .index = &engine.weights, .isa = engine.isa, .arena = &arena };
        const samples = try model.synthesize(&net, tokens[0..ids.info.size], &style, settings, .{ .context = &pitch, .see = Pitch.see });
        if (!pitch.seen or samples.len * 2 != levels.info.size * model.FRAME) return error.WrongLength;
        worst_pitch = @max(worst_pitch, pitch.worst);
        var loudest: f64 = 0;
        for (0..levels.info.size) |i| loudest = @max(loudest, try levels.floatAt(i));
        const kept = first_sound[0..samples.len];
        @memcpy(kept, samples);
        var means: [2 * 320]f64 = @splat(0);
        for (0..seeds) |seed| {
            arena = .{ .bytes = &work };
            const noisy = try model.synthesize(&net, tokens[0..ids.info.size], &style, .{ .max_frames = 320, .seed = seed }, .{});
            for (means[0..levels.info.size], 0..) |*mean, i| mean.* += level(noisy, i / 2 * model.FRAME, i % 2 == 1) / seeds;
        }
        for (means[0..levels.info.size], 0..) |mean, i| {
            const off = mean - try levels.floatAt(i);
            const usual = try spread.floatAt(i) * @sqrt(1.0 / 32.0 + 1.0 / @as(f64, seeds)) + 1e-5;
            worst_level = @max(worst_level, @abs(off) / loudest);
            squares += (off / usual) * (off / usual);
            sums += off / usual;
            count += 1;
        }
        values += levels.info.size + pitch.want.info.size;

        // The same samples to the bit when the work is split, and nearly the
        // same from the plain kernels.
        arena = .{ .bytes = &work };
        net.parallel = Backwards.parallel();
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(kept), std.mem.sliceAsBytes(try model.synthesize(&net, tokens[0..ids.info.size], &style, settings, .{})))) return error.SplitWorkDiffers;
        if (n == 0) {
            arena = .{ .bytes = &work };
            net.isa = .portable;
            const plain = try model.synthesize(&net, tokens[0..ids.info.size], &style, settings, .{});
            for (0..plain.len / model.FRAME) |f| {
                if (@abs(level(plain, f * model.FRAME, false) - level(kept, f * model.FRAME, false)) > 0.02 * loudest) return error.PlainKernelsDiffer;
            }
        }
    }
    // Off by no more than chance allows: about 1 and 0, less in silent frames.
    if (worst_pitch > 0.01 or worst_level > 0.01 or squares / count > 1.5 or @abs(sums / count) > 0.2) {
        std.debug.print("pitch off by {e:.2} Hz, loudness by {e:.2}, {d:.2} and {d:.2} deviations\n", .{ worst_pitch, worst_level, squares / count, sums / count });
        return error.SoundDiffers;
    }
    if (Backwards.used == 0) return error.WorkNeverSplit;

    // `workBytes` covers what pieces of every length take.
    for ([_]usize{ 1, 60, 120, 510 }) |length| {
        var tokens: [512]u16 = @splat(kokoro.phonemes.of('A'));
        for (0..length) |i| if (i % 3 == 1) {
            tokens[i] = kokoro.phonemes.of('t');
        };
        tokens[0] = 0;
        tokens[length + 1] = 0;
        var arena: nn.Arena = .{ .bytes = &work };
        const net: nn.Net = .{ .index = &engine.weights, .isa = engine.isa, .arena = &arena };
        const samples = model.synthesize(&net, tokens[0 .. length + 2], &voice[0].style(length), .{ .speed = 2, .max_frames = 320 }, .{}) catch |err| switch (err) {
            error.TooLong => continue,
            else => return err,
        };
        most_memory = @max(most_memory, arena.peak);
        const frames = samples.len / model.FRAME;
        const bound = kokoro.workBytes(.{ .max_seconds = 0 }) + (frames -| 160) * (352 << 10);
        if (arena.peak - (320 - frames) * model.FRAME * 4 > bound) {
            std.debug.print("{d} sounds, {d} frames took {d} bytes\n", .{ length, frames, arena.peak });
            return error.MemoryBoundWrong;
        }
    }

    // Whole texts, in the least memory and at both ends of the speed range.
    const text = "Dr. Zylqor paid $4.25 at 3:45 PM, because everybody in the building had waited for him since the morning. Done!";
    var lengths: [3]usize = undefined;
    for (&lengths, [_]f32{ kokoro.MIN_SPEED, 1, kokoro.MAX_SPEED }) |*length, speed| {
        var listener: Listener = .{};
        const stats = try engine.speak(text, voice[0], .{ .speed = speed }, work[0..kokoro.workBytes(.{ .max_seconds = 4 })], .{}, listener.sink(), .{});
        if (stats.samples != listener.samples or stats.pieces < 3 or listener.loudest < 3000) return error.PoorSpeech;
        length.* = listener.samples;
    }
    if (lengths[0] * 2 < lengths[1] * 3 or lengths[1] * 2 < lengths[2] * 3) return error.SpeedIgnored;

    // Stopped by the listener, by the caller at any point, and usable after.
    var impatient: Listener = .{ .stop_after = 5000 };
    if (engine.speak("Hello there.", voice[1], .{}, &work, .{}, impatient.sink(), .{}) != error.Cancelled) return error.NotStopped;
    for ([_]usize{ 0, 1, 30, 100 }) |left| {
        var patience: Patience = .{ .left = left };
        var listener: Listener = .{};
        if (engine.speak("Hello there.", voice[1], .{}, &work, .{}, listener.sink(), .{ .context = &patience, .requested = Patience.requested }) != error.Cancelled) return error.NotStopped;
        if (listener.samples != 0) return error.SoundAfterCancel;
    }
    var listener: Listener = .{};
    for ([_][]const u8{ "", " \n - ... \u{1f600} ", "?" }) |silent| {
        if ((try engine.speak(silent, voice[1], .{}, &work, .{}, listener.sink(), .{})).samples != 0) return error.SoundFromNothing;
    }
    if (engine.speak("\xff", voice[1], .{}, &work, .{}, listener.sink(), .{}) != error.InvalidText) return error.BadTextTaken;
    if (engine.speak("Hi.", voice[1], .{ .speed = std.math.nan(f32) }, &work, .{}, listener.sink(), .{}) != error.InvalidSpeed) return error.BadSpeedTaken;

    var line: [300]u8 = undefined;
    try out.writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "PASS Kokoro model: {d} of 284 sentences pronounced as misaki does; {d} values of pitch and loudness, pitch off by at most {e:.1} Hz, loudness by {d:.2}% of the loudest; at most {d} MB of work memory\n", .{ same, values, worst_pitch, worst_level * 100, most_memory >> 20 }));
}
