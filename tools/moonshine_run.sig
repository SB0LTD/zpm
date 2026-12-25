//! Moonshine speech recognition on the host: the packed model file, texts of
//! WAV files and speed. Host I/O only maps files, owns threads and prints.
//!
//!   moonshine-run pack <model.safetensors> <output>
//!   moonshine-run text <model.safetensors | packed file> <tokenizer.json> <threads> <chunk ms | 0> <wav>...
//!
//! `text` reads 16 kHz mono 16 bit WAV files of up to ten minutes; past
//! 30 seconds the recognizer cuts them at quiet spots. A safetensors model
//! runs in f32, a packed one in int8. With a chunk length the audio is fed in such pieces
//! and a partial text is made every 0.5 s.
const std = @import("std");
const process = @import("sig_process");
const worker = @import("worker_thread");
const moonshine = @import("moonshine");

/// The model loses words in pieces much longer than this.
const max_seconds = 30;
var recording: [600 * 16000]f32 = undefined;
var packed_memory: [moonshine.packed_bytes]u8 align(64) = undefined;
var memory: [moonshine.stateBytes(max_seconds)]u8 align(64) = undefined;
var index: moonshine.TokenIndex = .{};
var pool: Pool = .{};

/// Spin-then-sleep workers claiming parts from a counter; see lfm3_run.
const Pool = struct {
    threads: [63]worker.Thread = @splat(.{}),
    count: usize = 0,
    task: ?*const moonshine.Task = null,
    stopping: bool = false,
    generation: std.atomic.Value(u32) align(64) = .init(0),
    next: std.atomic.Value(u64) align(64) = .init(0),
    done: std.atomic.Value(u32) align(64) = .init(0),

    fn start(self: *Pool, workers: usize) !void {
        if (workers > self.threads.len) return error.TooManyThreads;
        for (self.threads[0..workers]) |*thread| {
            try thread.start(&workerMain, self);
            self.count += 1;
        }
    }
    fn stop(self: *Pool) void {
        self.stopping = true;
        _ = self.generation.fetchAdd(1, .seq_cst);
        worker.wakeAll(&self.generation);
        for (self.threads[0..self.count]) |*thread| thread.join() catch {};
    }
    fn parallel(self: *Pool) moonshine.Parallel {
        return if (self.count == 0) .{} else .{ .context = self, .dispatch = &dispatch };
    }
    fn dispatch(context: *anyopaque, task: *const moonshine.Task) void {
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

    fn optional(self: *Arguments) !?[]const u8 {
        const raw = try self.iterator.next() orelse return null;
        if (raw.len > self.storage.len - self.used) return error.ArgumentTooLong;
        const kept = self.storage[self.used..][0..raw.len];
        @memcpy(kept, raw);
        self.used += raw.len;
        return kept;
    }
    fn next(self: *Arguments) ![]const u8 {
        return try self.optional() orelse error.MissingArgument;
    }
};

const Mapping = std.Io.File.MemoryMap;
fn mapFile(io: std.Io, path: []const u8) !Mapping {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    return file.createMemoryMap(io, .{ .len = @intCast(try file.length(io)), .protection = .{ .read = true, .write = false }, .populate = false });
}

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}
fn seconds(from: i96, to: i96) f64 {
    return @as(f64, @floatFromInt(to - from)) / 1e9;
}

/// The samples of a 16 kHz mono 16 bit PCM file.
fn wavSamples(bytes: []const u8) ![]align(1) const i16 {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWav;
    var at: usize = 12;
    var right_format = false;
    while (bytes.len - at >= 8) {
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        const body = bytes[at + 8 ..][0..@min(size, bytes.len - at - 8)];
        if (std.mem.eql(u8, bytes[at..][0..4], "fmt ") and body.len >= 16)
            right_format = std.mem.eql(u8, body[0..8], &.{ 1, 0, 1, 0, 0x80, 0x3e, 0, 0 }) and body[14] == 16;
        if (std.mem.eql(u8, bytes[at..][0..4], "data")) {
            if (!right_format) return error.Not16kMonoPcm16;
            return @ptrCast(body[0 .. body.len / 2 * 2]);
        }
        at = @min(bytes.len, at + 8 + body.len + size % 2);
    }
    return error.NotWav;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var argv_buffer: [32768]u8 = undefined;
    var arguments: Arguments = .{ .iterator = process.Argv_Iterator.init(init.minimal.args.vector, &argv_buffer) };
    _ = try arguments.next();
    const mode = try arguments.next();
    if (std.mem.eql(u8, mode, "pack")) {
        const model = try mapFile(io, try arguments.next());
        try moonshine.Weights.pack(model.memory, &packed_memory, .{});
        return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try arguments.next(), .data = &packed_memory });
    }
    if (!std.mem.eql(u8, mode, "text")) return error.UnknownMode;

    var output_buffer: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &output_buffer);
    const out = &writer.interface;
    defer out.flush() catch {};

    const model = try mapFile(io, try arguments.next());
    const vocabulary = try mapFile(io, try arguments.next());
    const threads = try std.fmt.parseInt(usize, try arguments.next(), 10);
    const chunk = try std.fmt.parseInt(usize, try arguments.next(), 10) * 16;
    try pool.start(threads -| 1);
    defer pool.stop();
    const weights = moonshine.Weights.fromPacked(@alignCast(model.memory)) catch |e| switch (e) {
        error.NotPacked => try moonshine.Weights.fromSafetensors(model.memory),
        else => return e,
    };
    const words = try moonshine.Tokenizer.init(vocabulary.memory, &index);
    var ear = try moonshine.Recognizer.init(&weights, &words, &memory, .{ .max_seconds = max_seconds, .parallel = pool.parallel() });
    var audio: f64 = 0;
    var spent: f64 = 0;
    var partials: usize = 0;
    var partial_time: f64 = 0;
    var text: [16384]u8 = undefined;
    while (try arguments.optional()) |path| {
        var file = try mapFile(io, path);
        defer file.destroy(io);
        const pcm = try wavSamples(file.memory);
        const begun = now(io);
        const said = if (chunk == 0) whole: {
            if (pcm.len > recording.len) return error.RecordingTooLong;
            for (recording[0..pcm.len], pcm) |*to, x| to.* = @as(f32, @floatFromInt(x)) / 32768;
            break :whole try ear.transcribe(recording[0..pcm.len], &text);
        } else live: {
            ear.start();
            var at: usize = 0;
            var since: usize = 0;
            while (at < pcm.len) {
                var block: [16000]i16 = undefined;
                const n = @min(@min(chunk, block.len), pcm.len - at);
                @memcpy(block[0..n], pcm[at..][0..n]);
                try ear.feedI16(block[0..n]);
                at += n;
                since += n;
                if (since < 8000) continue;
                since = 0;
                const from = now(io);
                _ = try ear.partial(&text);
                partial_time += seconds(from, now(io));
                partials += 1;
            }
            break :live try ear.finish(&text);
        };
        spent += seconds(begun, now(io));
        audio += @as(f64, @floatFromInt(pcm.len)) / 16000;
        try out.print("{s}\t{s}\n", .{ std.fs.path.stem(path), said });
    }
    try out.print("#\t{d:.1} s of audio in {d:.2} s, {d:.4} of real time", .{ audio, spent, spent / audio });
    if (partials > 0) try out.print("; {d} partial texts, {d:.1} ms each", .{ partials, partial_time * 1000 / @as(f64, @floatFromInt(partials)) });
    try out.writeAll("\n");
}
