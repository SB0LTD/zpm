//! The kernels and layers on the processor, with numbers worked out another
//! way: by Python's math for single values, by plain loops for products.
const std = @import("std");
const gen = @import("image_gen");
const cards = @import("cards.sig");
const kernels = @import("kernels.sig");
const network = @import("network.sig");
const Lora = @import("lora.sig").Lora;
const Pool = @import("task_pool").Pool;
const Args = kernels.Args;
const t = std.testing;

const Place = struct {
    /// Without helpers: the caller does all the work.
    var pool: Pool = .{};
    var memory: [48 << 20]u8 align(4096) = undefined;
    var device: gen.device.Device = undefined;
    var sound: cards.Sound = undefined;

    fn open() !void {
        device = .onProcessor(&pool, &memory);
        try sound.open(&device);
    }
    fn take(comptime T: type, n: usize) ![]T {
        const p = try device.take(n * @sizeOf(T));
        return @as([*]T, @ptrFromInt(p))[0..n];
    }
};
fn at(x: anytype) u64 {
    return @intFromPtr(x.ptr);
}
fn fill(out: []f32, seed: u64, by: f32) void {
    gen.schedule.noise(seed, out);
    for (out) |*x| x.* *= by;
}
fn near(want: []const f32, got: []const f32, limit: f64) !void {
    try t.expectEqual(want.len, got.len);
    var off: f64 = 0;
    var all: f64 = 0;
    for (want, got) |a, b| {
        off += (@as(f64, a) - b) * (@as(f64, a) - b);
        all += @as(f64, a) * a;
    }
    if (!(@sqrt(off) <= limit * @sqrt(all))) {
        std.debug.print("off by {e} of the length, {e} allowed\n", .{ @sqrt(off / all), limit });
        return error.TestUnexpectedResult;
    }
}

test "sound kernels: single values" {
    var x = [4]f32{ 0.5, -2.25, 40, 7.3 };
    const alpha = [4]f32{ 1, 3.7, 0.2, 25 };
    var y: [4]f32 = undefined;
    for (0..4) |i| kernels.list.snake(@intCast(i), .{ .p = .{ at(x[0..]), at(@constCast(alpha[0..])), at(y[0..]), 0, 0, 0 }, .n = .{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    for ([4]f32{ 0.729848847, -2.03538621, 44.8941487, 7.3032189 }, y) |a, b| try t.expectApproxEqAbs(a, b, 1e-5);
    // Sine squared is good over the whole range a sound may have.
    var one = [1]f32{0};
    const unit = [1]f32{1};
    var k: f32 = -300;
    while (k < 300) : (k += 0.37) {
        one[0] = k;
        kernels.list.snake(0, .{ .p = .{ at(one[0..]), at(@constCast(unit[0..])), at(y[0..1]), 0, 0, 0 }, .n = .{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        const s = @sin(@as(f64, k));
        try t.expectApproxEqAbs(@as(f64, k) + s * s, y[0], 6e-5);
    }
    var both = [2]f32{ 0.5, 2 };
    kernels.list.gate(0, .{ .p = .{ at(both[0..]), at(y[0..]), 0, 0, 0, 0 }, .n = .{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    try t.expectApproxEqAbs(@as(f32, 0.622459331), y[0], 1e-6);
    var z = [6]f32{ -3, -0.1, 0.02, 0.07, 0.6, 5 };
    for (0..6) |i| kernels.list.steps(@intCast(i), .{ .p = .{ at(z[0..]), at(z[0..]), 0, 0, 0, 0 }, .f = .{ 9, 0 } });
    for ([6]f32{ -1, -0.111111111, 0, 0.111111111, 0.555555556, 1 }, z) |a, b| try t.expectApproxEqAbs(a, b, 1e-6);
}

test "sound kernels: the guided step" {
    const w = 4;
    var said: [2 * 2 * w]f32 = undefined;
    var x: [2 * w]f32 = @splat(1);
    fill(&said, 3, 1);
    var both: f64 = 0;
    var own: f64 = 1e-8;
    for (0..2) |token| for (0..w) |c| {
        const with: f64 = said[2 * token * w + c];
        const without: f64 = said[(2 * token + 1) * w + c];
        both += with * without;
        own += without * without;
    };
    for (0..2 * w) |i| kernels.list.guided(@intCast(i), .{ .p = .{ at(said[0..]), at(x[0..]), 0, 0, 0, 0 }, .n = .{ 2 * w, w, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ 2, 0.25 } });
    for (x, 0..) |got, i| {
        const token = i / w;
        const with: f64 = said[2 * token * w + i % w];
        const without: f64 = said[(2 * token + 1) * w + i % w] * both / own;
        try t.expectApproxEqAbs(1 - 0.25 * (2 * with - without), @as(f64, got), 1e-5);
    }
}

test "sound: products of 16 and 8 bits" {
    try Place.open();
    const d = &Place.device;
    const s = &Place.sound;
    const rows = 2;
    const columns = 40;
    const inner = 64;
    const x = try Place.take(f32, rows * inner);
    const w = try Place.take(f32, columns * inner);
    fill(x, 1, 1);
    fill(w, 2, 0.05);
    var want: [rows * columns]f32 = undefined;
    for (0..rows) |r| for (0..columns) |c| {
        var sum: f64 = 0;
        for (0..inner) |k| sum += @as(f64, x[r * inner + k]) * w[c * inner + k];
        want[r * columns + c] = @floatCast(sum);
    };
    const x16 = try Place.take(u16, x.len);
    const w16 = try Place.take(u16, w.len);
    for (x, x16) |a, *b| b.* = kernels.toBrain(a);
    for (w, w16) |a, *b| b.* = kernels.toBrain(a);
    const whole = try Place.take(i8, w.len);
    const factors = try Place.take(u16, w.len / kernels.group);
    try s.run(.squeeze, factors.len, .{ .p = .{ at(w16), at(whole), at(factors), 0, 0, 0 }, .n = .{ 2, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    const back = try Place.take(f32, w.len);
    try s.run(.widen, w.len, .{ .p = .{ at(whole), at(factors), at(back), 0, 0, 0 } });
    try near(w, back, 0.01);
    const got = try Place.take(f32, want.len);
    d.operand = .bf16;
    const plain: network.Matrix = .{ .outputs = columns, .inputs = inner, .line = inner, .place = at(w16) };
    try plain.apply(s, at(x16), rows, at(got));
    try near(&want, got, 0.01);
    const small: network.Matrix = .{ .outputs = columns, .inputs = inner, .line = inner, .kind = .eight, .place = at(whole), .factors = at(factors) };
    try small.apply(s, at(x16), rows, at(got));
    try near(&want, got, 0.02);
    // Half of the inputs, and as 32 bits.
    d.operand = .f32;
    const part = plain.some(32, 32);
    try part.apply(s, at(x) + 32 * 4, 1, at(got));
    for (0..columns) |c| {
        var sum: f64 = 0;
        for (32..inner) |k| sum += @as(f64, x[k]) * w[c * inner + k];
        want[c] = @floatCast(sum);
    }
    try near(want[0..columns], got[0..columns], 0.01);
}

/// A layer as the model's, but narrow, with made-up numbers.
fn layered(layers: usize) !network.Stack {
    const width = 64;
    const hidden = 32;
    var x: network.Stack = .{ .n = layers, .width = width, .hidden = hidden };
    const gain = try Place.take(f32, width);
    for (gain, 0..) |*g, i| g.* = 1 + @as(f32, @floatFromInt(i)) / 128;
    x.norm = at(gain);
    const Make = struct {
        fn matrix(outputs: u64, inputs: u64, seed: u64) !network.Matrix {
            const w = try Place.take(u16, outputs * inputs);
            var line: [2048]f32 = undefined;
            for (0..outputs) |o| {
                fill(line[0..inputs], seed * 10_000 + o, 1 / @sqrt(@as(f32, @floatFromInt(inputs))));
                for (line[0..inputs], w[o * inputs ..][0..inputs]) |a, *b| b.* = kernels.toBrain(a);
            }
            return .{ .outputs = outputs, .inputs = inputs, .line = inputs, .place = at(w) };
        }
    };
    for (x.layers[0..layers], 0..) |*l, i| l.* = .{
        .first = at(gain),
        .second = at(gain),
        .qkv = try Make.matrix(2560, width, 10 * i + 1),
        .out = try Make.matrix(width, 2048, 10 * i + 2),
        .both = try Make.matrix(2 * hidden, width, 10 * i + 3),
        .down = try Make.matrix(width, hidden, 10 * i + 4),
    };
    return x;
}

test "sound: tokens one by one give what all at once give" {
    try Place.open();
    const d = &Place.device;
    const s = &Place.sound;
    const tokens = 7;
    const net = try layered(2);
    const turns = try Place.take(f32, tokens * network.lanes);
    for (0..tokens) |i| for (0..64) |k| {
        const angle = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(1 + k));
        turns[(i * 64 + k) * 2] = @cos(angle);
        turns[(i * 64 + k) * 2 + 1] = @sin(angle);
    };
    const start = try Place.take(f32, tokens * 64);
    fill(start, 5, 1);
    for ([_]gen.device.Type{ .f32, .bf16 }) |kind| {
        const mark = d.used;
        defer d.used = mark;
        d.operand = kind;
        const all = try Place.take(f32, start.len);
        @memcpy(all, start);
        var first: network.Memory = try .take(s, 2, tokens + 1);
        try net.run(s, at(all), .{ .tokens = tokens, .causal = true, .memory = &first, .turns = at(turns) });
        try t.expectEqual(@as(u64, tokens), first.used);
        // Three together, the others one at a time.
        const each = try Place.take(f32, start.len);
        @memcpy(each, start);
        var second: network.Memory = try .take(s, 2, tokens + 1);
        try net.run(s, at(each), .{ .tokens = 3, .causal = true, .memory = &second, .turns = at(turns) });
        for (3..tokens) |i| try net.run(s, at(each[i * 64 ..]), .{ .tokens = 1, .memory = &second, .turns = at(turns) + i * network.lanes * 4 });
        try near(all, each, if (kind == .f32) 1e-5 else 0.03);
        // Two lines side by side do not see each other: [token][line].
        const pair = try Place.take(f32, 2 * start.len);
        for (0..tokens) |i| {
            @memcpy(pair[2 * i * 64 ..][0..64], start[i * 64 ..][0..64]);
            fill(pair[(2 * i + 1) * 64 ..][0..64], 77 + i, 3);
        }
        try net.run(s, at(pair), .{ .tokens = tokens, .lines = 2, .causal = true, .turns = at(turns) });
        for (0..tokens) |i| try near(all[i * 64 ..][0..64], pair[2 * i * 64 ..][0..64], if (kind == .f32) 1e-5 else 0.03);
    }
}

test "sound: a LoRA file is added to a matrix" {
    try Place.open();
    const s = &Place.sound;
    // down [1][8] of ones, up [32][1] = 0, 1, 2 ...; rank 1, alpha 2.
    const S = struct {
        var bytes: [1024]u8 align(8) = undefined;
        var lora: Lora = .{};
        fn known(name: []const u8) ?[2]u64 {
            return if (std.mem.eql(u8, name, "a.b")) .{ 32, 8 } else null;
        }
        fn other(_: []const u8) ?[2]u64 {
            return null;
        }
    };
    const head = "{\"a.b.lora_A\":{\"dtype\":\"F32\",\"shape\":[1,8],\"data_offsets\":[0,32]},\"a.b.lora_B\":{\"dtype\":\"F32\",\"shape\":[32,1],\"data_offsets\":[32,160]}}".*;
    const n = std.mem.alignForward(usize, head.len, 8);
    std.mem.writeInt(u64, S.bytes[0..8], n, .little);
    @memset(S.bytes[8..][0..n], ' ');
    @memcpy(S.bytes[8..][0..head.len], &head);
    var numbers: [40]f32 = @splat(1);
    for (numbers[8..], 0..) |*x, i| x.* = @floatFromInt(i);
    @memcpy(S.bytes[8 + n ..][0..160], std.mem.asBytes(&numbers));
    const file = S.bytes[0 .. 8 + n + 160];
    S.lora = .{};
    try t.expectError(error.NotForThis, S.lora.open(file, "", 1, "x", S.other));
    try S.lora.open(file, "{\"lora_config\":{\"r\":1,\"alpha\":2}}", 0.5, "x", S.known);
    try t.expect(S.lora.changes("a.b") and !S.lora.changes("a.c"));
    const w = try Place.take(f32, 32 * 8);
    @memset(w, 10);
    try S.lora.add(s, "a.b", at(w), 32, 8);
    for (w, 0..) |x, i| try t.expectApproxEqAbs(10 + @as(f32, @floatFromInt(i / 8)), x, 1e-5);
}

test "sound: a LoRA file with PEFT's names" {
    const S = struct {
        var bytes: [1024]u8 align(8) = undefined;
        var lora: Lora = .{};
        const known = @import("voices/teller.sig").Teller.shapeOf;
        fn file(comptime head: []const u8, size: usize) []const u8 {
            const n = std.mem.alignForward(usize, head.len, 8);
            std.mem.writeInt(u64, bytes[0..8], n, .little);
            @memset(bytes[8..], ' ');
            @memcpy(bytes[8..][0..head.len], head);
            @memset(bytes[8 + n ..][0..size], 0);
            return bytes[0 .. 8 + n + size];
        }
    };
    // (smaller than the model's: only the names count)
    const down = "\"base_model.model.tfmr.layers.3.mlp.down_proj.lora_A.weight\":{\"dtype\":\"F32\",\"shape\":[1,8],\"data_offsets\":[0,32]}";
    const up = "\"base_model.model.tfmr.layers.3.mlp.down_proj.lora_B.weight\":{\"dtype\":\"F32\",\"shape\":[8,1],\"data_offsets\":[32,64]}";
    const more = "\"base_model.model.tfmr.layers.3.mlp.down_proj.lora_magnitude_vector\":{\"dtype\":\"F32\",\"shape\":[8],\"data_offsets\":[64,96]}";
    const O = struct {
        fn small(name: []const u8) ?[2]u64 {
            return if (S.known(name) != null) .{ 8, 8 } else null;
        }
    };
    S.lora = .{};
    try S.lora.open(S.file("{" ++ down ++ "," ++ up ++ "}", 64), "", 1, "chatterbox", O.small);
    try t.expect(S.lora.changes("tfmr.layers.3.mlp.down_proj") and !S.lora.changes("tfmr.layers.2.mlp.down_proj"));
    // Of the right names and the wrong sizes, half of a pair, and with DoRA's lengths.
    S.lora = .{};
    try t.expectError(error.NotForThis, S.lora.open(S.file("{" ++ down ++ "," ++ up ++ "}", 64), "", 1, "chatterbox", S.known));
    try t.expectError(error.Damaged, S.lora.open(S.file("{" ++ down ++ "}", 32), "", 1, "chatterbox", O.small));
    try t.expectError(error.NotForThis, S.lora.open(S.file("{" ++ down ++ "," ++ up ++ "," ++ more ++ "}", 96), "", 1, "chatterbox", O.small));
    // One that says what it was taught to: the shapes alone would not tell.
    const own = "{\"__metadata__\":{\"format\":\"pt\",\"sbai_model\":\"chatterbox\"}," ++ down ++ "," ++ up ++ "}";
    try t.expectEqualStrings("chatterbox", Lora.taughtTo(S.file(own, 64)).?);
    try t.expectError(error.TaughtToOther, S.lora.open(S.file(own, 64), "", 1, "chatterbox-multilingual", O.small));
    try S.lora.open(S.file(own, 64), "", 1, "chatterbox", O.small);
    try t.expect(S.lora.n == 1 and Lora.taughtTo(S.file("{" ++ down ++ "}", 32)) == null);
    try t.expectEqual([2]u64{ 4096, 1024 }, S.known("tfmr.layers.29.mlp.up_proj").?);
    try t.expectEqual([2]u64{ 1024, 1024 }, S.known("tfmr.layers.0.self_attn.q_proj").?);
    try t.expect(S.known("tfmr.layers.30.self_attn.q_proj") == null and S.known("base_lm.layers.0.self_attn.q_proj") == null);
}

test "sound: the memory that is asked for" {
    const S = struct {
        var speaker: @import("speaker.sig").Speaker = undefined;
        var pool: Pool = .{};
    };
    S.speaker.file = .{};
    const full = S.speaker.need(&S.pool, false);
    const small = S.speaker.need(&S.pool, true);
    // 2.14 thousand million numbers of 16 bits less the coder's, and the rest.
    try t.expect(full.kept > 4200 << 20 and full.whole < 5300 << 20);
    try t.expect(small.whole < 3900 << 20 and small.kept + (1400 << 20) < full.kept);
}
