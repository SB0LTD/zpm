//! Compares each part of the video engine with numbers of the reference
//! implementation, in files that a script outside this repository made with
//! small models of random numbers.
//!
//!   video_check MODEL_FOLDER REFERENCE_FOLDER [--card|--half]
//!   video_check --speed MODEL_FOLDER WIDE HIGH SECONDS STEPS
//!                             makes a clip on the card and tells how long each part
//!                             took; damage in the files is not looked for
//!   video_check --film FILE   reads a film as Windows' player does and
//!                             prints its size and the light of each picture
//!
//! Without --card the processor does all the work, with exact products;
//! with --half it rounds what they read as the card does.
//! Prints a line for each part, and PASS or FAIL at the end.
const std = @import("std");
const process = @import("sig_process");
const video = @import("video_gen");
const Pool = @import("task_pool").Pool;

const gen = video.gen;
const movie = video.movie;
const System = gen.System;
var io: std.Io = undefined;
var pool: Pool = .{};
var card: gen.device.Card = .{};
var encoder: video.text.Encoder = undefined;
var changes: video.files.Changes = .{};
var model: video.transformer.Transformer = .{};
var vae: video.vae.Vae = .{};
var times: [2]video.transformer.Time = .{ .{}, .{} };
var argv: [32768]u8 = undefined;
var bufs: [3][1 << 20]f32 = undefined;
var path_buf: [2048]u8 = undefined;
var folder_bufs: [2][1024]u8 = undefined;
var failed = false;
var half = false;

fn has(folder: []const u8, name: []const u8) bool {
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ folder, name }) catch return false;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

fn reference(folder: []const u8, name: []const u8, out: []f32) ![]f32 {
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.f32", .{ folder, name });
    const bytes = std.Io.Dir.cwd().readFile(io, path, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ path, err });
        return err;
    };
    return out[0 .. bytes.len / 4];
}

/// The length of the difference as a part of the length of the reference.
fn compare(name: []const u8, got: []const f32, want: []const f32, limit: f64) void {
    std.debug.assert(got.len == want.len);
    var off: f64 = 0;
    var whole: f64 = 0;
    for (got, want) |g, w| {
        const d = @as(f64, g) - w;
        off += d * d;
        whole += @as(f64, w) * w;
    }
    const part = @sqrt(off / whole);
    const good = part <= limit;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}

const Pictures = struct {
    out: []f32,
    count: usize = 0,

    fn take(raw: *anyopaque, index: usize, pixels: []const f32) anyerror!void {
        const self: *Pictures = @ptrCast(@alignCast(raw));
        if (index != self.count or (index + 1) * pixels.len > self.out.len) return error.Unexpected;
        @memcpy(self.out[index * pixels.len ..][0..pixels.len], pixels);
        self.count += 1;
    }
};

fn map(folder: []const u8, name: []const u8) ![]const u8 {
    return (try gen.mapFile(io, try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ folder, name }))).memory;
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var folders: [2][]const u8 = undefined;
    var count: usize = 0;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--film")) {
            film(try arguments.next() orelse return 2) catch |err| {
                std.debug.print("{t}: {s}\n", .{ err, movie.trouble });
                return 1;
            };
            return 0;
        } else if (std.mem.eql(u8, arg, "--speed")) {
            const folder = try std.fmt.bufPrint(&folder_bufs[0], "{s}", .{try arguments.next() orelse return 2});
            var n: [4]u32 = undefined;
            for (&n) |*x| x.* = try std.fmt.parseInt(u32, try arguments.next() orelse return 2, 10);
            try pool.start(8);
            defer pool.stop();
            speed(folder, n[0], n[1], n[2], n[3]) catch |err| {
                var words: [1400]u8 = undefined;
                std.debug.print("{t}: {s}: {s}\n{s}\n", .{ err, gen.weights.file_name, gen.weights.misfit, card.trouble(&words) });
                return 1;
            };
            return 0;
        } else if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (std.mem.eql(u8, arg, "--half")) {
            half = true;
        } else if (count < 2) {
            folders[count] = try std.fmt.bufPrint(&folder_bufs[count], "{s}", .{arg});
            count += 1;
        }
    }
    if (count != 2) {
        std.debug.print("video_check MODEL_FOLDER REFERENCE_FOLDER [--card]\n", .{});
        return 2;
    }
    try pool.start(6);
    defer pool.stop();
    run(folders[0], folders[1], on_card) catch |err| {
        std.debug.print("{t}: {s}: {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
        if (on_card) {
            var words: [1400]u8 = undefined;
            std.debug.print("{s}\n", .{card.trouble(&words)});
        }
        failed = true;
    };
    std.debug.print("{s}\n", .{if (failed) "FAIL" else "PASS"});
    return if (failed) 1 else 0;
}

fn run(models: []const u8, refs: []const u8, on_card: bool) !void {
    const size = 1 << 30;
    if (on_card) try card.open();
    var d: gen.device.Device = if (on_card) try .onCard(&pool, &card, size) else .onProcessor(&pool, try System.take(size));
    defer d.close();
    if (half) d.operand = .bf16;
    const exact: f64 = if (on_card or half) 1.5e-2 else 1e-5;
    // Its scores are not made smaller before the exponent, so rounding shows more.
    const loud = if (on_card or half) 2 * exact else exact;
    const a = &bufs[0];
    const b = &bufs[1];
    const c = &bufs[2];
    {
        for ([_]usize{ 1, 2, 3, 9 }) |steps| {
            var x: [256]f32 = undefined;
            var k: [256]f32 = undefined;
            _ = try reference(refs, "uni_in", &x);
            _ = try reference(refs, "uni_k", &k);
            var name: [16]u8 = undefined;
            const t = try reference(refs, try std.fmt.bufPrint(&name, "uni_t{d}", .{steps}), a);
            var solver: video.schedule.UniPc = .{ .levels = .even(steps, 5), .last = b[0..256], .seen = .{ b[256..512], b[512..768] } };
            if (!std.mem.eql(f32, t, solver.levels.times[0..steps])) {
                std.debug.print("the times of {d} steps are {any}, wanted {any}\n", .{ steps, solver.levels.times[0..steps], t });
                failed = true;
            }
            for (0..steps) |i| {
                var flow: [256]f32 = undefined;
                for (&flow, x, k) |*f, v, w| f.* = w * @sin(solver.levels.times[i] / 200) + 0.3 * v;
                solver.step(i, &x, &flow);
            }
            compare("steps", &x, try reference(refs, try std.fmt.bufPrint(&name, "uni_{d}", .{steps}), a), 2e-4);
        }
    }
    {
        gen.weights.file_name = "text_encoder.gguf";
        try encoder.open(try map(models, "text_encoder.gguf"));
        try encoder.openPieces(try map(models, "spiece.model"));
        var ids: [video.text.max_tokens]u32 = undefined;
        const s = encoder.split("The red\nfox walks", &ids);
        // "T" "h" "e" after a space, then whole pieces.
        const want = [_]u32{ 98, 4 + 'T' - 33, 4 + 'h' - 33, 4 + 'e' - 33, 100, 101, 102, 4 + 's' - 33, 1 };
        if (!std.mem.eql(u32, s.ids, &want) or s.cut) {
            std.debug.print("pieces: {any}, wanted {any}\n", .{ s.ids, want });
            failed = true;
        }
        for (0..199) |i| ids[i] = @intCast((i * 37 + 5) % 320);
        ids[199] = 1;
        const n = 200 * encoder.width;
        d.peak = d.used;
        try encoder.encode(&d, ids[0..200], a[0..n]);
        if (d.peak > encoder.need(&d)) {
            std.debug.print("text: {d} bytes, {d} expected\n", .{ d.peak, encoder.need(&d) });
            failed = true;
        }
        compare("text", a[0..n], try reference(refs, "text_out", b), loud);
    }
    for (0..3) |round| {
        // Kept, sent each time, and with changes.
        gen.weights.file_name = "transformer.gguf";
        // References from the whole model come without changes.
        if (round == 2 and !has(refs, "fast.safetensors")) break;
        if (round == 2) try changes.open(try map(refs, "fast.safetensors"));
        try model.open(try map(models, "transformer.gguf"), if (round == 2) &changes else null);
        d.used = 0;
        const words = try d.take(model.promptBytes(&d));
        try model.place(&d);
        if (round == 2 and changes.used != changes.count()) {
            std.debug.print("{d} of {d} changes were used\n", .{ changes.used, changes.count() });
            failed = true;
        }
        const s: video.transformer.Shape = .{ .frames = 3, .high = 4, .wide = 6 };
        d.used = model.keep(&d, if (round == 1) 1 else 40, model.stepBytes(&d, s));
        while (try model.load(&d)) {}
        const text = try reference(refs, "text_out", b);
        try model.prompt(&d, text, words);
        const x = try reference(refs, "dit_in", b);
        model.time(&pool, 757, &times[0]);
        model.time(&pool, 0, &times[1]);
        const from = d.used;
        d.peak = from;
        const turned = try video.transformer.Transformer.turns(&d, s);
        if (round == 0) {
            try model.step(&d, x, s, &times[0], &times[1], 0, turned, words, .{}, c[0..x.len]);
            compare("one time", c[0..x.len], try reference(refs, "dit_plain", a), exact);
        }
        try model.step(&d, x, s, &times[0], &times[1], s.picture(), turned, words, .{}, c[0..x.len]);
        compare(([_][]const u8{ "first picture given", "sent each time", "with changes" })[round], c[0..x.len], try reference(refs, if (round == 2) "dit_lora" else "dit_still", a), exact);
        if (d.peak - from > model.stepBytes(&d, s)) {
            std.debug.print("a step took {d} bytes, {d} expected\n", .{ d.peak - from, model.stepBytes(&d, s) });
            failed = true;
        }
        d.used = 0;
        times = .{ .{}, .{} };
    }
    {
        gen.weights.file_name = "vae.safetensors";
        try vae.open(try map(models, "vae.safetensors"), try map(models, "vae.json"));
        const z = try reference(refs, "dec_in", a);
        const want = try reference(refs, "dec_out", b);
        const need = try vae.decodeBytes(&d, 4, 4, 6);
        // With no byte to spare, then with all weights kept.
        for ([_]u64{ need, size }) |bytes| {
            d.size = bytes;
            var got: Pictures = .{ .out = c[0..want.len] };
            try vae.decode(&d, z, 4, 4, 6, need, .{ .context = &got, .take = &Pictures.take });
            if (got.count != 13) failed = true;
            compare("latents to pictures", c[0..want.len], want, exact);
        }
        const p = try reference(refs, "enc_in", a);
        const back = try reference(refs, "enc_out", b);
        d.size = try vae.encodeBytes(&d, 13, 4, 6);
        try vae.encode(&d, p, 13, 4, 6, c[0..back.len]);
        compare("pictures to latents", c[0..back.len], back, exact);
        d.size = size;
    }
}

fn film(path: []const u8) !void {
    const Check = struct {
        fn good(result: i32) !void {
            if (result < 0) {
                std.debug.print("0x{x:0>8}\n", .{@as(u32, @bitCast(result))});
                return error.Unreadable;
            }
        }
    };
    const good = Check.good;
    const f: *const movie.Foundation = try .get();
    var name: [2048:0]u16 = undefined;
    const n = try std.unicode.wtf8ToWtf16Le(&name, path);
    name[n] = 0;
    var made: ?*movie.Object = null;
    try good(f.MFCreateSourceReaderFromURL(&name, null, &made));
    const reader = made.?;
    defer reader.release();
    const first: u32 = 0xffff_fffc;
    var want: ?*movie.Object = null;
    try good(f.MFCreateMediaType(&want));
    defer want.?.release();
    try good(want.?.call(24, .{ &movie.keys.major, &movie.video }));
    try good(want.?.call(24, .{ &movie.keys.subtype, &movie.nv12 }));
    try good(reader.call(7, .{ first, @as(?*u32, null), want.? }));
    var got: ?*movie.Object = null;
    try good(reader.call(6, .{ first, &got }));
    defer got.?.release();
    var size: u64 = 0;
    var rate: u64 = 0;
    try good(got.?.call(8, .{ &movie.keys.frame_size, &size }));
    try good(got.?.call(8, .{ &movie.keys.frame_rate, &rate }));
    const wide: usize = @intCast(size >> 32);
    const high: usize = @as(u32, @truncate(size));
    std.debug.print("{d} x {d}, {d} / {d}\n", .{ wide, high, rate >> 32, rate & 0xffff_ffff });
    while (true) {
        var stream: u32 = 0;
        var flags: u32 = 0;
        var at: i64 = 0;
        var sample: ?*movie.Object = null;
        try good(reader.call(9, .{ first, @as(u32, 0), &stream, &flags, &at, &sample }));
        if (sample) |x| {
            defer x.release();
            var buffer: ?*movie.Object = null;
            // ConvertToContiguousBuffer
            try good(x.call(41, .{&buffer}));
            defer buffer.?.release();
            var bytes: ?[*]u8 = null;
            var len: u32 = 0;
            try good(buffer.?.call(3, .{ &bytes, @as(?*u32, null), &len }));
            if (len < wide * high * 3 / 2) return error.Unreadable;
            var sum: u64 = 0;
            for (bytes.?[0 .. wide * high]) |v| sum += v;
            std.debug.print("{d} {d:.2}\n", .{ at, @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(wide * high)) });
            _ = buffer.?.call(4, .{});
        }
        const end = 2;
        if (flags & end != 0) return;
    }
}

var line: video.pipeline.Pipeline = undefined;

fn speed(folder: []const u8, wide: u32, high: u32, seconds: u32, steps: u32) !void {
    const now = gen.device.now;
    const ms = std.time.ns_per_ms;
    try card.open();
    var from = now();
    try line.open(.{
        .transformer = try map(folder, "transformer.gguf"),
        .text = try map(folder, "text_encoder.gguf"),
        .pieces = try map(folder, "spiece.model"),
        .vae = try map(folder, "vae.safetensors"),
        .config = try map(folder, "vae.json"),
        .few = map(folder, "fast.safetensors") catch null,
    }, &pool, &card, &.{}, .all);
    defer line.close();
    std.debug.print("opened in {d} ms, {d} MB of the card taken\n", .{ (now() - from) / ms, line.d.size >> 20 });
    from = now();
    _ = try line.read(0, "a red fox walks through the snow");
    std.debug.print("read in {d} ms\n", .{(now() - from) / ms});
    from = now();
    try line.begin(.{ .wide = wide, .high = high, .frames = video.pipeline.framesFor(@floatFromInt(seconds)), .steps = steps, .source = bufs2[0 .. @as(usize, wide) * high * 3] });
    std.debug.print("began in {d} ms, {d} of {d} layers kept, a step needs {d} MB\n", .{ (now() - from) / ms, line.model.kept, line.model.layers, line.model.stepBytes(&line.d, line.shape) >> 20 });
    from = now();
    while (try line.load()) {}
    std.debug.print("loaded in {d} ms\n", .{(now() - from) / ms});
    for (0..steps) |i| {
        from = now();
        const copied = line.d.copied;
        try line.step(i, .{});
        std.debug.print("step in {d} ms, {d} for copies\n", .{ (now() - from) / ms, (line.d.copied - copied) / ms });
    }
    const Sink = struct {
        fn take(_: *anyopaque, _: usize, _: []const f32) anyerror!void {}
    };
    var nothing: u8 = 0;
    from = now();
    try line.glance(.{ .context = &nothing, .take = &Sink.take });
    std.debug.print("a preview in {d} ms\n", .{(now() - from) / ms});
    from = now();
    const need = try line.vae.decodeBytes(&line.d, line.shape.frames, line.shape.high * 2, line.shape.wide * 2);
    try line.finish(.{ .context = &nothing, .take = &Sink.take });
    std.debug.print("decoded in {d} ms, needs {d} MB; {d} layers have to be sent again\n", .{ (now() - from) / ms, need >> 20, line.model.kept - line.model.loaded });
}
var bufs2: [video.pipeline.max_pixels * 3]f32 = @splat(0);
