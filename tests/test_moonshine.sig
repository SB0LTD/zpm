//! The Moonshine runner against transformers on a small random model, plus its
//! kernels, tokenizer, streaming and limits. Needs no downloaded file.
const std = @import("std");
const ms = @import("moonshine");
const reference = @import("moonshine_reference.sig");
const kernels = ms.kernels;

const mini = ms.Config{
    .hidden = 32,
    .heads = 4,
    .feed_forward = 64,
    .encoder_layers = 2,
    .decoder_layers = 2,
    .vocabulary = 64,
    .positions = 128,
    .rotary = 6,
    .windows = &.{ .{ .left = 6, .right = 3 }, .{ .left = 4, .right = 0 } },
};
const Engine = ms.Engine(mini);
const Weights = ms.WeightsOf(mini);
const file align(64) = @embedFile("fixtures/moonshine/mini.safetensors").*;
const wanted = reference.view(u32, @embedFile("fixtures/moonshine/mini.tokens"));

var checks: usize = 0;
fn check(ok: bool) !void {
    checks += 1;
    if (!ok) return error.MoonshineContractFailed;
}
fn expectError(wanted_error: anyerror, result: anytype) !void {
    if (result) |_| return error.ErrorExpected else |e| if (e != wanted_error) return e;
    checks += 1;
}

var pcm_storage: [17000]f32 = undefined;
var memory: [Engine.stateBytes(2)]u8 align(64) = undefined;
var other_memory: [Engine.stateBytes(1)]u8 align(64) = undefined;
var packed_memory: [Weights.packed_bytes]u8 align(64) = undefined;
var damaged: [file.len]u8 align(64) = undefined;

pub fn main(init: std.process.Init) !void {
    const pcm = reference.samples(@embedFile("fixtures/moonshine/mini.pcm"), &pcm_storage);
    const worst = try layers(pcm);
    try kernelsMatchScalar();
    try transcripts(pcm);
    try limits(pcm);
    try badFiles();
    try words();
    var line: [160]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "PASS Moonshine: {d} checks, {d} reference values, largest relative error {e:.1}\n", .{ checks, Compare.checked, worst }));
}

const Compare = reference.Reference(mini, 1, 1);
fn layers(pcm: []const f32) !f32 {
    const forced = [_]u32{ 5, 9, 33, 60, 7, 7, 12, 41, 3, 20, 18, 55 };
    const worst = try Compare.compare(&file, pcm, &forced, reference.view(f32, @embedFile("fixtures/moonshine/mini.ref")));
    try check(worst < 1e-5);
    try check(Compare.checked == 3 * 52 * 32 + 3 * 13 * 64);
    return worst;
}

fn transcripts(pcm: []const f32) !void {
    const float = try Weights.fromSafetensors(&file);
    try Weights.pack(&file, &packed_memory, .{});
    const small = try Weights.fromPacked(&packed_memory);
    // A saved copy made by threads is the same file.
    var again: [Weights.packed_bytes]u8 align(64) = undefined;
    @memset(&again, 0xaa);
    try Weights.pack(&file, &again, reference.Shuffled.parallel());
    try check(std.mem.eql(u8, &again, &packed_memory));

    for ([_]*const Weights{ &float, &small }, 0..) |weights, which| {
        var ear = try Engine.init(weights, null, &memory, .{ .max_seconds = 2, .stop_loops = false });
        var out: [0]u8 = undefined;
        _ = try ear.transcribe(pcm, &out);
        if (which == 0) try check(reference.sameWords(ear.tokens(), wanted));
        var whole: [32]u32 = undefined;
        const count = ear.tokens().len;
        try check(count > 0 and count <= 7);
        @memcpy(whole[0..count], ear.tokens());
        // Any cut of the stream, any thread split and any number of partial
        // texts on the way give the same bits.
        for ([_]usize{ 1, 79, 80, 161, 333, 1280, 5000, pcm.len }) |chunk| for ([_]bool{ false, true }) |partials| {
            var live = try Engine.init(weights, null, &memory, .{ .max_seconds = 2, .stop_loops = false, .parallel = reference.Shuffled.parallel() });
            live.start();
            var at: usize = 0;
            var turn: usize = 0;
            while (at < pcm.len) : (turn += 1) {
                const n = @min(chunk, pcm.len - at);
                try live.feed(pcm[at..][0..n]);
                at += n;
                if (partials and turn % (4000 / chunk + 1) == 0) _ = try live.partial(&out);
            }
            _ = try live.finish(&out);
            try check(reference.sameWords(live.tokens(), whole[0..count]));
        };
        // i16 input is the same audio.
        ear.start();
        const bytes = @embedFile("fixtures/moonshine/mini.pcm");
        var integers: [17000]i16 = undefined;
        for (integers[0..pcm.len], 0..) |*to, i| to.* = std.mem.readInt(i16, bytes[2 * i ..][0..2], .little);
        try ear.feedI16(integers[0..pcm.len]);
        _ = try ear.finish(&out);
        try check(reference.sameWords(ear.tokens(), whole[0..count]));
    }
}

fn limits(pcm: []const f32) !void {
    const weights = try Weights.fromSafetensors(&file);
    var out: [64]u8 = undefined;
    try expectError(error.MemoryTooSmall, Engine.init(&weights, null, memory[0 .. memory.len - 64], .{ .max_seconds = 2 }));
    try expectError(error.BadLength, Engine.init(&weights, null, &memory, .{ .max_seconds = 0 }));
    // 128 positions are 2.56 s.
    try expectError(error.BadLength, Engine.init(&weights, null, &memory, .{ .max_seconds = 3 }));
    var ear = try Engine.init(&weights, null, &other_memory, .{ .max_seconds = 1 });
    try expectError(error.NotStarted, ear.feed(pcm[0..80]));
    try expectError(error.NotStarted, ear.partial(&out));
    try expectError(error.NotStarted, ear.finish(&out));
    ear.start();
    try expectError(error.AudioTooLong, ear.feed(pcm[0..16001]));
    try expectError(error.InvalidSample, ear.feed(&.{ 0, std.math.nan(f32) }));
    try expectError(error.InvalidSample, ear.feed(&.{std.math.inf(f32)}));
    // Nothing of the refused audio stayed: a full second still fits.
    try ear.feed(pcm[0..16000]);
    try expectError(error.AudioTooLong, ear.feed(pcm[0..1]));
    _ = try ear.finish(&out);
    try check(ear.tokens().len <= 7);
    try expectError(error.NotStarted, ear.feed(pcm[0..1]));

    // Silence, less than a frame, one frame, nothing.
    const silence: [16000]f32 = @splat(0);
    for ([_]usize{ 0, 1, 79, 80, 81, 321, 16000 }) |n| {
        ear.start();
        _ = try ear.partial(&out);
        try check(ear.tokens().len == 0);
        try ear.feed(silence[0..n]);
        _ = try ear.finish(&out);
        if (n < 80) try check(ear.tokens().len == 0);
        // ceil(n / 16000 * 6.5)
        try check(ear.tokens().len <= (n * 13 + 31999) / 32000);
    }
    // A recording longer than the limit is cut and keeps going.
    _ = try ear.transcribe(pcm, &out);
    try check(ear.state.phase == .done and ear.state.samples < 16000);
}

fn badFiles() !void {
    @memcpy(&damaged, &file);
    for ([_]usize{ 0, 7, 8, 100, 9000, file.len - 1 }) |n| try check(std.meta.isError(Weights.fromSafetensors(damaged[0..n])));
    // One shape changed: 64 rows become 65.
    const at = std.mem.indexOf(u8, &damaged, "\"proj_out.weight\"").?;
    const shape = std.mem.indexOfPos(u8, &damaged, at, "[64,").?;
    damaged[shape + 2] = '5';
    try check(std.meta.isError(Weights.fromSafetensors(&damaged)));
    damaged[shape + 2] = '4';
    // The same bytes, turned on their side.
    const other = std.mem.indexOf(u8, &damaged, "\"model.decoder.layers.0.mlp.fc2.weight\"").?;
    const turned = std.mem.indexOfPos(u8, &damaged, other, "[32,64]").?;
    @memcpy(damaged[turned..][0..7], "[64,32]");
    try expectError(error.UnexpectedShape, Weights.fromSafetensors(&damaged));
    @memcpy(damaged[turned..][0..7], "[32,64]");
    // An infinite weight.
    const last = damaged[file.len - 4 ..][0..4];
    const kept = last.*;
    std.mem.writeInt(u32, last, 0x7f800000, .little);
    try expectError(error.NotFinite, Weights.pack(&damaged, &packed_memory, .{}));
    last.* = kept;
    // Another model's file.
    const bigger = comptime blk: {
        var c = mini;
        c.decoder_layers = 3;
        break :blk c;
    };
    try expectError(error.MissingTensor, ms.WeightsOf(bigger).fromSafetensors(&file));

    try Weights.pack(&file, &packed_memory, .{});
    try expectError(error.PackedTooSmall, Weights.pack(&file, packed_memory[0 .. packed_memory.len - 1], .{}));
    try expectError(error.PackedTooSmall, Weights.fromPacked(packed_memory[0 .. packed_memory.len - 1]));
    try expectError(error.WrongModel, ms.WeightsOf(bigger).fromPacked(&packed_memory));
    try expectError(error.NotPacked, Weights.fromPacked(packed_memory[0..32]));
    packed_memory[0] ^= 1;
    try expectError(error.NotPacked, Weights.fromPacked(&packed_memory));
}

fn kernelsMatchScalar() !void {
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    // Integer products are exact, extremes included.
    const rows = 3;
    const cols = 1600;
    var weights: [rows * cols]i8 = undefined;
    for (&weights, 0..) |*w, i| w.* = if (i < cols) (if (i % 3 == 0) -127 else 127) else r.intRangeAtMost(i8, -127, 127);
    const scales = [rows]f32{ 1, 1, 0.5 };
    const matrix = kernels.Matrix{ .rows = rows, .cols = cols, .bytes = &weights, .scales = &scales };
    const count = 7;
    var bytes: [count * cols]i8 = undefined;
    for (&bytes, 0..) |*x, i| x.* = if (i < 2 * cols) (if (i % 3 == 0) 127 else -127) else r.intRangeAtMost(i8, -127, 127);
    var ones: [count]f32 = @splat(1);
    var output: [count * rows]f32 = undefined;
    kernels.product(.{}, &matrix, null, .{ .count = count, .cols = cols, .float = undefined, .bytes = &bytes, .scales = &ones }, &output);
    for (0..count) |i| for (0..rows) |k| {
        var sum: i64 = 0;
        for (weights[k * cols ..][0..cols], bytes[i * cols ..][0..cols]) |w, x| sum += @as(i64, w) * x;
        try check(output[i * rows + k] == @as(f32, @floatFromInt(sum)) * scales[k]);
    };
    // Quantizing: within half a step, peak at 127, zeros stay zero.
    var values: [64]f32 = undefined;
    for (&values) |*x| x.* = r.floatNorm(f32);
    var small: [64]i8 = undefined;
    const scale = kernels.quantize(&values, &small, 64);
    var peak: u8 = 0;
    for (values, small) |x, q| {
        try check(@abs(x - @as(f32, @floatFromInt(q)) * scale) <= scale * 0.50001);
        peak = @max(peak, @abs(q));
    }
    try check(peak == 127);
    const zeros: [64]f32 = @splat(0);
    try check(kernels.quantize(&zeros, &small, 64) == 0);
    for (small) |q| try check(q == 0);

    // Functions against f64.
    var x: f64 = -30;
    while (x < 30) : (x += 0.0371) {
        const at: f32 = @floatCast(x);
        const e = kernels.exp(@splat(at))[0];
        try check(@abs(e / @exp(@as(f64, at)) - 1) < 3e-7);
        var one: [8]f32 = @splat(at);
        kernels.silu(&one);
        const s = @as(f64, at) / (1 + @exp(-@as(f64, at)));
        try check(@abs(one[3] - s) <= 4e-7 * @abs(s) + 1e-9);
        one = @splat(at);
        kernels.gelu(&one);
        try check(@abs(one[5] - at * normal(at)) < 2e-7 * @max(1, @abs(x)) + 1e-7);
    }
    // Softmax of lengths that do not fill a vector.
    for (1..20) |n| {
        var scores: [20]f32 = undefined;
        for (scores[0..n]) |*s| s.* = r.floatNorm(f32) * 9;
        var sum: f64 = 0;
        var expected: [20]f64 = undefined;
        for (scores[0..n], expected[0..n]) |s, *to| {
            to.* = @exp(@as(f64, s));
            sum += to.*;
        }
        kernels.softmax(scores[0..n]);
        for (scores[0..n], expected[0..n]) |s, to| try check(@abs(s - to / sum) < 5e-7);
    }
}
/// Normal distribution function by its series, in f64.
fn normal(at: f32) f64 {
    const x: f64 = at;
    if (x > 7) return 1;
    if (x < -7) return 0;
    var term = x;
    var sum = x;
    var n: f64 = 1;
    while (@abs(term) > 1e-18) : (n += 1) {
        term *= x * x / (2 * n + 1);
        sum += term;
    }
    return 0.5 + sum * @exp(-x * x / 2) / @sqrt(2 * std.math.pi);
}

var vocabulary_file: [1 << 20]u8 = undefined;
var token_index: ms.TokenIndex = .{};
fn words() !void {
    var out: [256]u8 = undefined;
    for ([_]bool{ true, false }) |json| {
        var w = std.Io.Writer.fixed(&vocabulary_file);
        if (json) try w.writeAll("{\"added_tokens\": [], \"model\": {\"type\": \"BPE\", \"vocab\": {");
        for (0..32000) |i| {
            var piece: [32]u8 = undefined;
            const text = if (i < 3) ([3][]const u8{ "<unk>", "<s>", "</s>" })[i] else if (i < 259)
                try std.fmt.bufPrint(&piece, "<0x{X:0>2}>", .{i - 3})
            else if (i == 300)
                (if (json) "\\u2581Caf\\u00e9\\\"\\ud83d\\ude00" else "\u{2581}Caf\u{e9}\"\u{1f600}")
            else if (i == 301) "\u{2581}\u{2581}b" else if (i == 302) "l" ** 130 else try std.fmt.bufPrint(&piece, "\u{2581}w{d}", .{i});
            if (json) {
                try w.print("{s}\"{s}\": {d}", .{ if (i == 0) "\n " else ", ", text, i });
            } else {
                if (text.len < 128) try w.writeByte(@intCast(text.len)) else try w.writeAll(&.{ @intCast(128 + text.len % 128), @intCast(text.len / 128) });
                try w.writeAll(text);
            }
        }
        if (json) try w.writeAll("}, \"merges\": []}}");
        const source = w.buffered();
        const tokens = try ms.Tokenizer.init(source, &token_index);
        const cases = [_]struct { []const u32, []const u8 }{
            .{ &.{}, "" },
            .{ &.{ 1, 300, 31999, 2 }, "Caf\u{e9}\"\u{1f600} w31999" },
            // Control tokens have no text; only one leading space goes.
            .{ &.{ 32000, 301, 32767, 0 }, " b" },
            .{ &.{302}, "l" ** 130 },
            // Bytes: a whole character, across a control token, then broken ones.
            .{ &.{ 400, 3 + 0xc3, 3 + 0xa9 }, "w400\u{e9}" },
            .{ &.{ 3 + 0xe2, 2, 3 + 0x82, 3 + 0xac, 400 }, "\u{20ac} w400" },
            .{ &.{ 3 + 0xe2, 3 + 0x82, 400 }, "\u{fffd}\u{fffd} w400" },
            .{ &.{ 3 + 0xed, 3 + 0xa0, 3 + 0x80 }, "\u{fffd}\u{fffd}\u{fffd}" },
        };
        for (cases) |case| try check(std.mem.eql(u8, try tokens.decode(case[0], &out), case[1]));
        try expectError(error.OutputTooSmall, tokens.decode(&.{302}, out[0..129]));
        try expectError(error.OutputTooSmall, tokens.decode(&.{3 + 0xff}, out[0..2]));
        for ([_]usize{ 0, 1, 5, 60, 5000, source.len / 2, source.len - 400 }) |n|
            try expectError(error.BadTokenizer, ms.Tokenizer.init(source[0..n], &token_index));
    }
    try expectError(error.BadTokenizer, ms.Tokenizer.init("{\"vocab\": {\"a\": 5, \"b\": 5}}", &token_index));
    try expectError(error.BadTokenizer, ms.Tokenizer.init(&(@as([40000]u8, @splat(0))), &token_index));
}
