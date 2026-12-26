//! Proof runs for the embedding engine, against real models. Not a product.
//!
//!   embed_check tokens  <folder> <text>...
//!   embed_check vectors <folder> <lines.txt> <out.f32>       token ids to stdout
//!   embed_check speed   <engine.exe> <folder> <threads>
//!   embed_check search  <engine.exe> <folder> <corpus.txt>
//!
//! A corpus file has lines `P<tab>language<tab>passage` and
//! `Q<tab>language<tab>number of the right passage, from 0<tab>question`.
const std = @import("std");
const process = @import("sig_process");
const embedding = @import("embedding");
const search = @import("knowledge_search");
const fulltext = @import("fulltext");
const e5 = embedding.e5;

var model: e5.Model = undefined;
var layers: [e5.layer_bytes]u8 align(64) = undefined;
var work: e5.Work = undefined;
var client: embedding.client.Client = undefined;
var argv_buffer: [32768]u8 = undefined;
var text_buffer: [1 << 20]u8 = undefined;
var out: *std.Io.Writer = undefined;

fn map(io: std.Io, folder: []const u8, name: []const u8) ![]const u8 {
    var buffer: [2048]u8 = undefined;
    const file = try std.Io.Dir.cwd().openFile(io, try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ folder, name }), .{});
    return (try file.createMemoryMap(io, .{ .len = @intCast(try file.length(io)), .protection = .{ .read = true, .write = false }, .populate = false })).memory;
}
fn load(io: std.Io, folder: []const u8) !void {
    try model.init(try map(io, folder, "model.safetensors"), try map(io, folder, "sentencepiece.bpe.model"), &layers);
}
fn now(io: std.Io) f64 {
    return @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds)) / 1e9;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var writer_buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &writer_buffer);
    out = &writer.interface;
    defer out.flush() catch {};
    var storage: [16384]u8 = undefined;
    var args: [64][]const u8 = undefined;
    var count: usize = 0;
    var used: usize = 0;
    var it = process.Argv_Iterator.init(init.minimal.args.vector, &argv_buffer);
    while (try it.next()) |a| {
        @memcpy(storage[used..][0..a.len], a);
        args[count] = storage[used..][0..a.len];
        used += a.len;
        count += 1;
    }
    const mode = args[1];
    if (std.mem.eql(u8, mode, "tokens")) {
        try load(io, args[2]);
        for (args[3..count]) |text| {
            const ids, const cut = model.tokenize(&work, text);
            try out.print("{any}{s}\n", .{ ids, if (cut) " cut" else "" });
        }
    } else if (std.mem.eql(u8, mode, "vectors")) {
        try load(io, args[2]);
        const file = try std.Io.Dir.cwd().createFile(io, args[4], .{});
        var lines = std.mem.tokenizeAny(u8, try std.Io.Dir.cwd().readFile(io, args[3], &text_buffer), "\r\n");
        while (lines.next()) |line| {
            var vector: [e5.dimension]f32 = undefined;
            const from = now(io);
            const r = try model.embed(&work, .passage, line, &vector, null, .{});
            std.debug.print("{d} tokens, {d:.1} ms on one thread\n", .{ r.tokens, (now(io) - from) * 1e3 });
            try out.print("{any}\n", .{work.tokens[0..r.tokens]});
            try file.writeStreamingAll(io, std.mem.sliceAsBytes(&vector));
        }
    } else if (std.mem.eql(u8, mode, "speed")) {
        try speed(io, args[2], args[3], try std.fmt.parseInt(u32, args[4], 10));
    } else if (std.mem.eql(u8, mode, "search")) {
        try compare(io, args[2], args[3], args[4]);
    } else return error.UnknownMode;
}

const sentence = "The committee reviewed the annual budget and found that spending on road repair had grown faster than planned, mostly because of the hard winter. ";
const hebrew = "הוועדה בחנה את התקציב השנתי ומצאה שההוצאות על תיקון כבישים גדלו מהר מן המתוכנן, בעיקר בגלל החורף הקשה. ";

fn speed(io: std.Io, engine: []const u8, folder: []const u8, threads: u32) !void {
    client.init();
    var from = now(io);
    try client.start(.{ .program = engine, .model = folder, .threads = threads });
    defer client.stop();
    try out.print("{s}: ready after {d:.2} s, {d} numbers\n", .{ client.name(), now(io) - from, client.dimension });
    const Room = struct {
        var texts: [256][2000]u8 = undefined;
        var slices: [256][]const u8 = undefined;
        var vectors: [256 * e5.dimension]f32 = undefined;
        var infos: [256]embedding.client.Info = undefined;
    };
    for ([_][]const u8{ sentence, hebrew }, [_][]const u8{ "English", "Hebrew" }) |piece, language| for ([_]usize{ 500, 2000 }) |size| {
        for (&Room.texts, &Room.slices) |*t, *s| {
            var n: usize = 0;
            while (n + piece.len <= size) : (n += piece.len) @memcpy(t[n..][0..piece.len], piece);
            s.* = t[0..n];
        }
        from = now(io);
        try client.embedMany(.passage, &Room.slices, &Room.vectors, &Room.infos);
        const many = now(io) - from;
        from = now(io);
        const alone = 40;
        for (0..alone) |i| try client.embedMany(.passage, Room.slices[i..][0..1], Room.vectors[0..e5.dimension], &.{});
        const single = now(io) - from;
        try out.print("{s}, {d} bytes = {d} tokens{s}: {d:.1} passages/s in batches, {d:.1} one by one\n", .{ language, Room.slices[0].len, Room.infos[0].tokens, if (Room.infos[0].truncated) " (cut)" else "", 256 / many, alone / single });
    };
    from = now(io);
    for (0..100) |_| try client.embedMany(.query, &.{"how much was spent on roads"}, Room.vectors[0..e5.dimension], &.{});
    try out.print("a question: {d:.2} ms\n", .{(now(io) - from) * 10});
    // A cancel in the middle of a large batch, from another thread.
    const Canceller = struct {
        fn go(raw: ?*anyopaque) void {
            _ = raw;
            @import("worker_thread").sleepMicroseconds(100_000);
            client.cancel();
        }
    };
    var thread: @import("worker_thread").Thread = .{};
    try thread.start(&Canceller.go, null);
    from = now(io);
    const result = client.embedMany(.passage, &Room.slices, &Room.vectors, &.{});
    try thread.join();
    try out.print("cancelled after 100 ms: {any}, back after {d:.0} ms, ", .{ result, (now(io) - from) * 1e3 });
    try client.embedMany(.query, &.{"still there?"}, Room.vectors[0..e5.dimension], &.{});
    try out.print("and works on\n", .{});
}

const cap: fulltext.Capacity = .{ .terms = 1 << 14, .term_bytes = 1 << 18, .docs = 1024, .postings = 1 << 18, .columns = 2 };

fn compare(io: std.Io, engine: []const u8, folder: []const u8, path: []const u8) !void {
    const S = struct {
        var mem: [fulltext.bytes(cap) catch unreachable]u8 align(16) = undefined;
        var total: [1024]f32 = undefined;
        var best: [1024]f32 = undefined;
        var keyword: [64]search.Hit = undefined;
        var semantic: [64]search.Hit = undefined;
        var values: [1024 * e5.dimension]f32 = undefined;
        var present: [1024]bool = @splat(false);
        var hits: [64]search.Hit = undefined;
    };
    client.init();
    try client.start(.{ .program = engine, .model = folder });
    defer client.stop();
    const embedder = client.embedder(search.Embedder);
    const corpus = try std.Io.Dir.cwd().readFile(io, path, &text_buffer);
    var index = try fulltext.Index.init(&S.mem, cap);
    var vectors: search.Vectors = .{ .values = &S.values, .present = &S.present, .dimension = e5.dimension };
    var lines = std.mem.tokenizeAny(u8, corpus, "\r\n");
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        if (!std.mem.eql(u8, f.next().?, "P")) continue;
        _ = f.next();
        const text = f.next().?;
        const slot = try search.addPassage(&index, index.slotCount(), text, &.{});
        var v: [e5.dimension]f32 = undefined;
        try embedder.embed(embedder.ctx, .passage, text, &v);
        try vectors.set(slot, &v);
    }
    try out.print("{d} passages\n", .{index.slotCount()});
    const modes = [_]search.Mode{ .keywords, .semantic, .hybrid };
    for ([_][]const u8{ "en", "he", "x" }) |language| {
        var first: [3]usize = @splat(0);
        var three: [3]usize = @splat(0);
        var reciprocal: [3]f64 = @splat(0);
        var n: usize = 0;
        var least_right: f32 = 1;
        var wrong: f64 = 0;
        lines.reset();
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            if (!std.mem.eql(u8, f.next().?, "Q") or !std.mem.eql(u8, f.next().?, language)) continue;
            const right = try std.fmt.parseInt(u32, f.next().?, 10);
            const question = f.next().?;
            n += 1;
            var ranks: [3]usize = @splat(0);
            for (modes, 0..) |mode, m| {
                var q: [e5.dimension]f32 = undefined;
                const found = try search.search(&index, &vectors, embedder, &q, question, .{ .mode = mode }, .{ .total = &S.total, .best = &S.best, .keyword = &S.keyword, .semantic = &S.semantic }, &S.hits);
                for (found.hits, 1..) |h, rank| {
                    if (h.slot == right) ranks[m] = rank;
                    if (m == 1) {
                        if (h.slot == right) least_right = @min(least_right, h.similarity.?);
                    }
                }
                if (m == 1) wrong += if (found.hits[0].slot == right) found.hits[1].similarity.? else found.hits[0].similarity.?;
                if (ranks[m] == 1) first[m] += 1;
                if (ranks[m] >= 1 and ranks[m] <= 3) three[m] += 1;
                if (ranks[m] > 0) reciprocal[m] += 1 / @as(f64, @floatFromInt(ranks[m]));
            }
            try out.print("  {any} {s}\n", .{ ranks, question });
        }
        if (n == 0) continue;
        for (modes, 0..) |mode, m| try out.print("{s} {t}: right passage first {d}/{d}, in the first three {d}/{d}, mean reciprocal rank {d:.3}\n", .{ language, mode, first[m], n, three[m], n, reciprocal[m] / @as(f64, @floatFromInt(n)) });
        try out.print("{s}: least similarity of a right passage {d:.3}, mean of the best wrong one {d:.3}\n", .{ language, least_right, wrong / @as(f64, @floatFromInt(n)) });
    }
}
