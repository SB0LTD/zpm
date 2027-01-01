//! Texts to vectors on the CPU, as a child process: src/llm/embedding's
//! protocol on standard input and output, logs on standard error.
//!
//!   embed_engine --model FOLDER [--threads N]
//!
//! FOLDER holds model.safetensors and sentencepiece.bpe.model of
//! multilingual-e5-small (MIT). At most half of the processors work, and at
//! most 16: --threads can only ask for fewer; the default is 8.
//!
//! Texts of one request share the threads; a text alone is cut up among them.
const std = @import("std");
const process = @import("sig_process");
const embedding = @import("embedding");
const stdio = @import("engine_stdio");
const Pool = @import("task_pool").Pool;
const protocol = embedding.protocol;
const e5 = embedding.e5;

/// Name and version of what decides the vectors: other vectors are not
/// comparable, and knowledge bases make theirs again.
const model_name = "multilingual-e5-small/f32/1";
const most_threads = 16;

var model: e5.Model = undefined;
var layers: [e5.layer_bytes]u8 align(64) = undefined;
var works: [most_threads]e5.Work = undefined;
var pool: Pool = .{};
var host: stdio.Host = undefined;
var lines: protocol.Lines(protocol.max_line) = undefined;
var store: protocol.Store = undefined;
var out_line: [protocol.max_line]u8 = undefined;
var vectors: [protocol.max_texts][e5.dimension]f32 = undefined;
var results: [protocol.max_texts]e5.Result = undefined;

fn send(event: protocol.Event) !void {
    try host.write(try protocol.writeEvent(&out_line, event));
}
fn refuse(id: ?u64, code: []const u8, message: []const u8) !void {
    try send(.{ .failed = .{ .id = id, .code = code, .message = message } });
}

fn mapFile(io: std.Io, folder: []const u8, name: []const u8) ![]align(std.heap.page_size_min) const u8 {
    var buffer: [2048]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ folder, name });
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        std.debug.print("{s}: {t}\n", .{ path, err });
        return err;
    };
    defer file.close(io);
    // Kept to the end of the program.
    const mapping = try file.createMemoryMap(io, .{ .len = @intCast(try file.length(io)), .protection = .{ .read = true, .write = false }, .populate = false });
    return mapping.memory;
}

/// The request under way. Only the main thread reads the input: between the
/// layers of its own part of the work it looks for a `cancel`.
const Job = struct {
    id: u64,
    purpose: protocol.Purpose,
    texts: []const []const u8,
    next: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    /// `quit` came: finish nothing, answer nothing.
    leaving: bool = false,
    broken: bool = false,

    /// One thread, until there are no texts left.
    pub fn run(self: *const Job, part: usize) void {
        const job: *Job = @constCast(self);
        while (!job.stop.load(.acquire)) {
            const i = job.next.fetchAdd(1, .monotonic);
            if (i >= job.texts.len) return;
            job.one(&works[part], i, null);
        }
    }
    fn one(job: *Job, w: *e5.Work, i: usize, helpers: ?*Pool) void {
        const purpose: e5.Purpose = switch (job.purpose) {
            .passage => .passage,
            .query => .query,
        };
        results[i] = model.embed(w, purpose, job.texts[i], &vectors[i], helpers, .{ .context = job, .requested = &stopped }) catch |err| {
            if (err == error.NotFinite) job.failed.store(true, .release);
            job.stop.store(true, .release);
            return;
        };
    }

    threadlocal var is_main = false;

    fn stopped(raw: ?*anyopaque) bool {
        const job: *Job = @ptrCast(@alignCast(raw.?));
        if (is_main) job.listen() catch {
            job.broken = true;
            job.stop.store(true, .release);
        };
        return job.stop.load(.acquire);
    }

    /// What arrived since: a cancel or an end; anything else has to wait its
    /// turn, and is told so.
    fn listen(job: *Job) !void {
        if (ended) return;
        while (true) {
            while (lines.next()) |item| switch (item) {
                .too_long => try refuse(null, protocol.code.line_too_long, "The request is longer than 1 MiB."),
                .line => |line| {
                    if (blank(line)) continue;
                    // The store holds the texts being worked on; a cancel and
                    // a quit do not touch it, an embed must not.
                    const Peek = struct {
                        var store: protocol.Store = undefined;
                    };
                    const request = protocol.decodeRequest(line, &Peek.store) catch |err| {
                        try refuse(protocol.idOf(line), protocol.code.bad_request, @errorName(err));
                        continue;
                    };
                    switch (request) {
                        .cancel => |id| if (id == job.id) job.stop.store(true, .release),
                        .quit => {
                            job.leaving = true;
                            job.stop.store(true, .release);
                        },
                        .embed => |e| try refuse(e.id, protocol.code.busy, "Another request is under way."),
                    }
                },
            };
            const n = try host.tryRead(lines.space()) orelse return;
            if (n == 0) {
                // This request was read before the end, so it is finished.
                ended = true;
                return;
            }
            lines.commit(n);
        }
    }
};

/// The input has ended.
var ended = false;

fn blank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r").len == 0;
}

/// False: time to leave.
fn embed(job: *Job) !bool {
    const from = host.nowNs();
    if (job.texts.len == 1) {
        job.one(&works[0], 0, &pool);
    } else pool.each(@min(pool.helpers + 1, job.texts.len), job);
    if (job.broken) return error.HostWrite;
    if (job.leaving) return false;
    if (job.failed.load(.acquire)) {
        try refuse(job.id, protocol.code.engine_failed, "The model gave numbers that are not finite.");
        return true;
    }
    var count: u32 = 0;
    var tokens: u64 = 0;
    const cancelled = job.stop.load(.acquire);
    if (!cancelled) for (job.texts, 0..) |_, i| {
        var data: [protocol.max_data]u8 = undefined;
        try send(.{ .vector = .{
            .id = job.id,
            .index = @intCast(i),
            .tokens = @intCast(results[i].tokens),
            .truncated = results[i].truncated,
            .data = protocol.encodeVector(&data, &vectors[i]),
        } });
        count += 1;
        tokens += results[i].tokens;
    };
    try send(.{ .done = .{ .id = job.id, .count = count, .tokens = tokens, .ms = (host.nowNs() - from) / std.time.ns_per_ms, .reason = if (cancelled) .cancelled else .stop } });
    return true;
}

fn serve() !void {
    while (true) {
        while (lines.next()) |item| switch (item) {
            .too_long => try refuse(null, protocol.code.line_too_long, "The request is longer than 1 MiB."),
            .line => |line| {
                if (blank(line)) continue;
                const request = protocol.decodeRequest(line, &store) catch |err| {
                    try refuse(protocol.idOf(line), protocol.code.bad_request, @errorName(err));
                    continue;
                };
                switch (request) {
                    .quit => return,
                    // Its request is done already.
                    .cancel => {},
                    .embed => |e| {
                        var job: Job = .{ .id = e.id, .purpose = e.purpose, .texts = e.texts };
                        if (!try embed(&job)) return;
                    },
                }
            },
        };
        if (ended) return;
        const n = try host.waitRead(lines.space());
        if (n == 0) return;
        lines.commit(n);
    }
}

pub fn main(init: std.process.Init) !u8 {
    host = try .open();
    lines.reset();
    Job.is_main = true;
    var folder: ?[]const u8 = null;
    var threads: usize = 0;
    const Static = struct {
        var argv: [32768]u8 = undefined;
        var kept: [2048]u8 = undefined;
    };
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |name| {
        const is_model = std.mem.eql(u8, name, "--model");
        if (!is_model and !std.mem.eql(u8, name, "--threads")) return usage();
        const value = try arguments.next() orelse return usage();
        if (is_model) {
            if (value.len > Static.kept.len) return usage();
            @memcpy(Static.kept[0..value.len], value);
            folder = Static.kept[0..value.len];
        } else threads = std.fmt.parseInt(usize, value, 10) catch return usage();
    }
    const half = @import("task_pool").fast() orelse @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    threads = @min(if (threads == 0) 8 else threads, half, most_threads);

    const from = host.nowNs();
    try send(.{ .loading = 0 });
    load(init.io, folder orelse return usage()) catch |err| {
        var buffer: [256]u8 = undefined;
        try refuse(null, protocol.code.load_failed, std.fmt.bufPrint(&buffer, "The embedding model could not be loaded: {t}.", .{err}) catch "The embedding model could not be loaded.");
        return 1;
    };
    try pool.start(threads);
    defer pool.stop();
    try send(.{ .ready = .{
        .model = model_name,
        .dimension = e5.dimension,
        .max_tokens = e5.max_tokens,
        .max_texts = protocol.max_texts,
        .threads = @intCast(threads),
        .load_ms = (host.nowNs() - from) / std.time.ns_per_ms,
    } });
    serve() catch |err| {
        // The app is gone: nobody to tell.
        std.debug.print("embed_engine: {t}\n", .{err});
        return 1;
    };
    return 0;
}

fn load(io: std.Io, folder: []const u8) !void {
    try model.init(try mapFile(io, folder, "model.safetensors"), try mapFile(io, folder, "sentencepiece.bpe.model"), &layers);
}

fn usage() u8 {
    std.debug.print("embed_engine --model FOLDER [--threads N]\n", .{});
    return 2;
}
