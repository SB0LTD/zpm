//! Kokoro speech on the host: parity with the reference, speed, WAV files.
//! Host I/O only maps files, owns threads and writes output.
//!
//!   kokoro-run phonemes <language> <lines.txt> <out.txt> [raw]
//!   kokoro-run speak <model.safetensors> <language> <voice.bin> <threads> <text.txt> <out.wav> [speed] [seconds a piece]
//!   kokoro-run compare <model.safetensors> <voice.bin> <threads> <oracle.safetensors>
const std = @import("std");
const process = @import("sig_process");
const kokoro = @import("tts_kokoro");
const safetensors = @import("safetensors");
const wav = @import("wav");
const worker = @import("worker_thread");

const nn = kokoro.nn;
const model = kokoro.model;

var work_memory: [256 << 20]u8 align(64) = undefined;
var tensors: [600]safetensors.TensorInfo = undefined;
var oracle_tensors: [600]safetensors.TensorInfo = undefined;
var pool: Pool = .{};
var out: *std.Io.Writer = undefined;

/// Spin-then-sleep workers claiming chunks from a counter; see lfm3_run.
const Pool = struct {
    threads: [63]worker.Thread = @splat(.{}),
    count: usize = 0,
    task: ?*const nn.Task = null,
    stopping: bool = false,
    generation: std.atomic.Value(u32) align(64) = .init(0),
    next: std.atomic.Value(u64) align(64) = .init(0),
    done: std.atomic.Value(u32) align(64) = .init(0),

    fn start(self: *Pool, workers: usize) !void {
        self.count = workers;
        for (self.threads[0..workers]) |*thread| try thread.start(&workerMain, self);
    }
    fn stop(self: *Pool) void {
        self.stopping = true;
        _ = self.generation.fetchAdd(1, .seq_cst);
        worker.wakeAll(&self.generation);
        for (self.threads[0..self.count]) |*thread| thread.join() catch {};
    }
    fn parallel(self: *Pool) nn.Parallel {
        return if (self.count == 0) .{} else .{ .context = self, .dispatch = &dispatch };
    }
    fn dispatch(context: *anyopaque, task: *const nn.Task) void {
        const self: *Pool = @ptrCast(@alignCast(context));
        self.task = task;
        self.done.store(0, .monotonic);
        self.next.store(@as(u64, task.count) << 32, .release);
        _ = self.generation.fetchAdd(1, .seq_cst);
        worker.wakeAll(&self.generation);
        self.drain();
        while (self.done.load(.acquire) != task.count) std.atomic.spinLoopHint();
    }
    fn drain(self: *Pool) void {
        while (true) {
            const claim = self.next.fetchAdd(1, .acq_rel);
            const i: u32 = @truncate(claim);
            if (i >= claim >> 32) return;
            const task = self.task.?;
            task.execute(task.context, i, i + 1);
            _ = self.done.fetchAdd(1, .release);
        }
    }
    fn workerMain(raw: ?*anyopaque) void {
        const self: *Pool = @ptrCast(@alignCast(raw.?));
        var seen: u32 = 0;
        while (true) {
            var spins: u32 = 0;
            while (self.generation.load(.acquire) == seen) {
                spins += 1;
                if (spins < 20_000) std.atomic.spinLoopHint() else worker.waitForChange(&self.generation, seen, 50);
            }
            seen = self.generation.load(.acquire);
            if (self.stopping) return;
            self.drain();
        }
    }
};

const Arguments = struct {
    iterator: process.Argv_Iterator,
    storage: [32768]u8 = undefined,
    used: usize = 0,

    fn next(self: *Arguments) ![]const u8 {
        const raw = try self.iterator.next() orelse return error.MissingArgument;
        if (raw.len > self.storage.len - self.used) return error.ArgumentTooLong;
        const kept = self.storage[self.used..][0..raw.len];
        @memcpy(kept, raw);
        self.used += raw.len;
        return kept;
    }
};

fn mapFile(io: std.Io, path: []const u8) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    // Kept to the end of the program.
    const mapping = try file.createMemoryMap(io, .{ .len = @intCast(size), .protection = .{ .read = true, .write = false }, .populate = false });
    return mapping.memory;
}

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}
fn seconds(from: i96, to: i96) f64 {
    return @as(f64, @floatFromInt(to - from)) / 1e9;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var argv_buffer: [32768]u8 = undefined;
    var arguments: Arguments = .{ .iterator = process.Argv_Iterator.init(init.minimal.args.vector, &argv_buffer) };
    _ = try arguments.next();
    var output_buffer: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &output_buffer);
    out = &writer.interface;
    defer out.flush() catch {};
    const mode = try arguments.next();
    if (std.mem.eql(u8, mode, "compare")) return compare(io, &arguments);
    if (std.mem.eql(u8, mode, "speak")) return speak(io, &arguments);
    if (std.mem.eql(u8, mode, "phonemes")) return writePhonemes(io, &arguments);
    return error.UnknownMode;
}

fn floatsOf(view: safetensors.TensorView) nn.Weights {
    return .{ .bytes = view.data, .half = view.info.dtype == .bf16 };
}

const Comparison = struct {
    oracle: *const safetensors.Index,
    item: usize,

    fn see(raw: ?*anyopaque, name: []const u8, signal: nn.Signal) void {
        const self: *Comparison = @ptrCast(@alignCast(raw.?));
        var buffer: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&buffer, "{d}.{s}", .{ self.item, name }) catch return;
        const view = self.oracle.view(key) orelse return;
        const straight = view.info.shape[0] == signal.rows and view.info.shape[1] == signal.cols;
        if (!straight and (view.info.shape[0] != signal.cols or view.info.shape[1] != signal.rows)) {
            out.print("{s}: shape {d}x{d}, want {d}x{d}\n", .{ key, signal.rows, signal.cols, view.info.shape[0], view.info.shape[1] }) catch {};
            return;
        }
        const reference = floatsOf(view);
        var difference: f64 = 0;
        var power: f64 = 0;
        for (0..signal.rows) |t| for (signal.row(t)[0..signal.cols], 0..) |x, c| {
            const want: f64 = reference.at(if (straight) t * signal.cols + c else c * signal.rows + t);
            difference += (want - x) * (want - x);
            power += want * want;
        };
        if (std.mem.eql(u8, name, "source")) {
            // Magnitudes, then phases: compared as complex numbers.
            difference = 0;
            power = 0;
            const half = signal.cols / 2;
            for (0..signal.rows) |t| for (0..half) |c| {
                const x = signal.row(t);
                const m: f64 = reference.at(c * signal.rows + t);
                const p: f64 = reference.at((half + c) * signal.rows + t);
                const re = m * @cos(p) - x[c] * @cos(x[half + c]);
                const im = m * @sin(p) - x[c] * @sin(x[half + c]);
                difference += re * re + im * im;
                power += m * m;
            };
        }
        out.print("  {s}: relative error {e:.2}\n", .{ key, @sqrt(difference / power) }) catch {};
        // The phase in the source is the angle of rounding noise wherever the
        // sound has no pitch: any value is right, so the rest of the network
        // is measured on the reference's own.
        if (std.mem.eql(u8, name, "source")) for (0..signal.rows) |t| {
            for (signal.row(t)[0..signal.cols], 0..) |*x, c| x.* = reference.at(if (straight) t * signal.cols + c else c * signal.rows + t);
        };
    }
};

fn compare(io: std.Io, arguments: *Arguments) !void {
    const index = try safetensors.Index.parse(try mapFile(io, try arguments.next()), &tensors);
    const voice: nn.Weights = .{ .bytes = try mapFile(io, try arguments.next()), .half = false };
    const threads = try std.fmt.parseInt(usize, try arguments.next(), 10);
    const oracle = try safetensors.Index.parse(try mapFile(io, try arguments.next()), &oracle_tensors);
    try pool.start(threads - 1);
    defer pool.stop();
    var arena: nn.Arena = .{ .bytes = &work_memory };
    const net: nn.Net = .{ .index = &index, .isa = kokoro.kernels.Isa.detect(), .arena = &arena, .parallel = pool.parallel() };
    try out.print("isa {t}\n", .{net.isa});
    for (0..100) |item| {
        var buffer: [32]u8 = undefined;
        const ids = oracle.view(try std.fmt.bufPrint(&buffer, "{d}.ids", .{item})) orelse break;
        const audio = oracle.view(try std.fmt.bufPrint(&buffer, "{d}.audio", .{item})).?;
        var tokens: [512]u16 = undefined;
        for (tokens[0..ids.info.size], 0..) |*token, i| token.* = @intCast(std.mem.readInt(u32, ids.data[i * 4 ..][0..4], .little));
        var style: model.Style = undefined;
        // The reference picks the row by the phoneme string's length.
        const row = ids.info.size - 2 - 1;
        voice.copy(row * 256, &style.timbre);
        voice.copy(row * 256 + 128, &style.prosody);
        var comparison: Comparison = .{ .oracle = &oracle, .item = item };
        arena = .{ .bytes = &work_memory };
        const t0 = now(io);
        const samples = try model.synthesize(&net, tokens[0..ids.info.size], &style, .{ .max_frames = 1200, .noise = false }, .{ .context = &comparison, .see = Comparison.see });
        const t1 = now(io);
        const reference = floatsOf(audio);
        var difference: f64 = 0;
        var power: f64 = 0;
        for (samples[0..@min(samples.len, audio.info.size)], 0..) |x, i| {
            const want: f64 = reference.at(i);
            difference += (want - x) * (want - x);
            power += want * want;
        }
        const length = @as(f64, @floatFromInt(samples.len)) / model.SAMPLE_RATE;
        try out.print("{d}: {d} tokens, {d} samples (want {d}), audio error {e:.2}, {d:.2} s sound in {d:.3} s, rtf {d:.3}, peak {d} KB\n", .{ item, ids.info.size, samples.len, audio.info.size, @sqrt(difference / power), length, seconds(t0, t1), seconds(t0, t1) / length, arena.peak / 1024 });
        try out.flush();
    }
}

var g2p_work: kokoro.g2p.Workspace = .{};
var network_tensors: [80]safetensors.TensorInfo = undefined;

/// One output line per input line; `raw` skips the rewriting of times, dates
/// and the like, which the reference does not do.
fn writePhonemes(io: std.Io, arguments: *Arguments) !void {
    const language = try kokoro.table.Pack.open(try mapFile(io, try arguments.next()));
    const lines_text = try mapFile(io, try arguments.next());
    const path = try arguments.next();
    const raw = if (arguments.next()) |_| true else |_| false;
    const network = try safetensors.Index.parse(language.network, &network_tensors);
    var arena: nn.Arena = .{ .bytes = &work_memory };
    const net: nn.Net = .{ .index = &network, .isa = kokoro.kernels.Isa.detect(), .arena = &arena };
    const speller: kokoro.g2p.Speller = .{ .lexicon = .{ .words = language.words }, .classes = language.classes, .net = &net };
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [8192]u8 = undefined;
    var to = file.writer(io, &buffer);
    var lines = std.mem.splitScalar(u8, lines_text, '\n');
    const t0 = now(io);
    var count: usize = 0;
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;
        count += 1;
        var folded_buffer: [8192]u8 = undefined;
        var rewritten_buffer: [32768]u8 = undefined;
        var folded: kokoro.normalize.Out = .{ .bytes = &folded_buffer };
        kokoro.normalize.fold(line, &folded);
        var rewritten: kokoro.normalize.Out = .{ .bytes = &rewritten_buffer };
        kokoro.normalize.rewrite(folded.items(), &rewritten);
        var sentences: kokoro.normalize.Sentences = .{ .text = if (raw) folded.items() else rewritten.items() };
        var first = true;
        while (if (raw) (if (first) folded.items() else null) else sentences.next()) |sentence| {
            var sounds: kokoro.lexicon.Sounds = .{};
            try speller.sentence(&g2p_work, sentence[0..@min(sentence.len, kokoro.g2p.MAX_SENTENCE)], &sounds);
            var utf8: [8192]u8 = undefined;
            if (!first) try to.interface.writeByte(' ');
            first = false;
            try to.interface.writeAll(std.mem.trim(u8, kokoro.phonemes.print(sounds.from(0), &utf8), " "));
        }
        try to.interface.writeByte('\n');
    }
    try to.interface.flush();
    try out.print("{d} lines in {d:.3} s\n", .{ count, seconds(t0, now(io)) });
}

var engine: kokoro.Engine = undefined;
var recording: [600 * kokoro.SAMPLE_RATE]i16 = undefined;
var wav_file: [wav.fileSize(recording.len)]u8 = undefined;

const Recorder = struct {
    io: std.Io,
    started: i96,
    first: ?i96 = null,
    count: usize = 0,

    fn write(raw: ?*anyopaque, samples: []const i16) bool {
        const self: *Recorder = @ptrCast(@alignCast(raw.?));
        if (self.first == null) self.first = now(self.io);
        if (samples.len > recording.len - self.count) return false;
        @memcpy(recording[self.count..][0..samples.len], samples);
        self.count += samples.len;
        return true;
    }
};

fn speak(io: std.Io, arguments: *Arguments) !void {
    try engine.init(try mapFile(io, try arguments.next()), try mapFile(io, try arguments.next()));
    const voice = try kokoro.Voice.parse(try mapFile(io, try arguments.next()));
    const threads = try std.fmt.parseInt(usize, try arguments.next(), 10);
    var text = try mapFile(io, try arguments.next());
    const path = try arguments.next();
    const speed = if (arguments.next()) |word| try std.fmt.parseFloat(f32, word) else |_| 1;
    const limit = if (arguments.next()) |word| try std.fmt.parseInt(usize, word, 10) else |_| 8;
    const size = kokoro.workBytes(.{ .max_seconds = limit });
    if (size > work_memory.len) return error.PiecesTooLong;
    try pool.start(threads - 1);
    defer pool.stop();
    var recorder: Recorder = .{ .io = io, .started = now(io) };
    var pieces: usize = 0;
    while (text.len > 0) {
        const part = kokoro.splitText(text);
        const stats = try engine.speak(text[0..part], voice, .{ .speed = speed }, work_memory[0..size], pool.parallel(), .{ .context = &recorder, .write = Recorder.write }, .{});
        pieces += stats.pieces;
        text = text[part..];
    }
    const spent = seconds(recorder.started, now(io));
    const length = @as(f64, @floatFromInt(recorder.count)) / kokoro.SAMPLE_RATE;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, try wav.write(&wav_file, .{ .sample_rate = kokoro.SAMPLE_RATE }, recording[0..recorder.count]));
    try out.print("{d:.2} s of speech in {d} pieces, {d:.3} s, rtf {d:.3}, first sound after {d:.3} s, work memory {d} MB\n", .{ length, pieces, spent, spent / length, if (recorder.first) |first| seconds(recorder.started, first) else 0, size >> 20 });
}
