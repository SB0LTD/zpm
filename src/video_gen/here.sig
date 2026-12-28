//! Matrices of a model's file that are worked with on the processor: few
//! rows go through them, so the time goes into reading the numbers, and those
//! lie in main memory anyway. The parts of the clip model that hear and speak
//! are of this kind (joint.sig, lyrics.sig).
const std = @import("std");
const gen = @import("image_gen");
const files = @import("files.sig");
const plain = gen.plain;
const weights = gen.weights;
pub const Worker = plain.Worker;
pub const Map = plain.Map;
pub const Error = plain.Error;

/// The numbers from `from` on, unfolded; `from` and `out.len` lie on whole
/// blocks of what the file has.
pub fn unfold(t: *const weights.Tensor, from: usize, out: []f32) void {
    switch (t.kind) {
        .f32 => @memcpy(std.mem.sliceAsBytes(out), t.bytes[from * 4 ..][0 .. out.len * 4]),
        .bf16 => for (out, 0..) |*x, i| {
            x.* = @bitCast(@as(u32, std.mem.readInt(u16, t.bytes[(from + i) * 2 ..][0..2], .little)) << 16);
        },
        .q8_0 => {
            var at: usize = 0;
            while (at < out.len) : (at += 32) {
                const block = t.bytes[(from + at) / 32 * 34 ..][0..34];
                const scale: @Vector(32, f32) = @splat(@as(f16, @bitCast(std.mem.readInt(u16, block[0..2], .little))));
                const whole: @Vector(32, i8) = @bitCast(block[2..34].*);
                out[at..][0..32].* = @as(@Vector(32, f32), @floatFromInt(whole)) * scale;
            }
        },
        else => t.read(from, out),
    }
}

/// A matrix [outputs][inputs] and a row that is added to its result.
pub const Dense = struct {
    matrix: weights.Tensor = .{},
    bias: ?weights.Tensor = null,
    outputs: usize = 0,
    inputs: usize = 0,

    pub fn open(file: *const files.Gguf, name: []const u8, outputs: usize, inputs: usize, biased: bool) weights.Error!Dense {
        var full: weights.Name = .{};
        var self: Dense = .{ .outputs = outputs, .inputs = inputs };
        self.matrix = try file.tensor(try full.of("{s}.weight", .{name}), &.{ outputs, inputs });
        if (biased) self.bias = try file.tensor(try full.of("{s}.bias", .{name}), &.{outputs});
        return self;
    }

    /// out[row] = in[row] . matrix + bias. Both maps have the same rows.
    pub fn apply(self: *const Dense, w: *Worker, in: Map, out: Map) Error!void {
        std.debug.assert(in.c == self.inputs and out.c == self.outputs and in.h * in.w == out.h * out.w);
        const Job = struct {
            d: *const Dense,
            in: Map,
            out: Map,
            const each = 16;
            pub fn run(j: *const @This(), part: usize, rows: []f32) void {
                const first = part * each;
                const n = @min(each, j.d.outputs - first);
                const long = j.d.inputs;
                unfold(&j.d.matrix, first * long, rows[0 .. n * long]);
                const count = j.in.h * j.in.w;
                var shift: [each]f32 = @splat(0);
                if (j.d.bias) |*b| b.read(first, shift[0..n]);
                for (0..count) |i| @memcpy(j.out.x[i * j.out.c + first ..][0..n], shift[0..n]);
                plain.dots(j.out.x.ptr + first, j.out.c, j.in.x.ptr, long, count, rows.ptr, long, n, long);
            }
        };
        const job: Job = .{ .d = self, .in = in, .out = out };
        try w.share((self.outputs + Job.each - 1) / Job.each, Job.each * self.inputs, &job);
    }
};

/// Turns pairs of numbers by where a row stands: two numbers of `lanes` each,
/// cos and sin. How the pairs go with the angles is the model's own.
pub const Turn = struct {
    cos: [128]f32,
    sin: [128]f32,

    /// As Llama and Wan do it: lanes 2 k and 2 k + 1 by the angle k.
    pub fn paired(place: usize, theta: f64) Turn {
        var t: Turn = undefined;
        for (0..64) |k| {
            const angle = @as(f64, @floatFromInt(place)) / std.math.pow(f64, theta, @as(f64, @floatFromInt(2 * k)) / 128);
            for (0..2) |i| {
                t.cos[2 * k + i] = @floatCast(@cos(angle));
                t.sin[2 * k + i] = @floatCast(@sin(angle));
            }
        }
        return t;
    }
    /// As ACE-Step does it: its table has the 64 angles twice, one after the
    /// other, but the lanes are taken in pairs, so lane l goes by the angle
    /// l mod 64.
    pub fn twice(place: usize, theta: f64) Turn {
        var t: Turn = undefined;
        for (0..128) |l| {
            const angle = @as(f64, @floatFromInt(place)) / std.math.pow(f64, theta, @as(f64, @floatFromInt(2 * (l % 64))) / 128);
            t.cos[l] = @floatCast(@cos(angle));
            t.sin[l] = @floatCast(@sin(angle));
        }
        return t;
    }
    /// All heads of a row.
    pub fn apply(t: *const Turn, row: []f32) void {
        var at: usize = 0;
        while (at < row.len) : (at += 128) {
            const x = row[at..][0..128];
            var l: usize = 0;
            while (l < 128) : (l += 2) {
                const a = x[l];
                const b = x[l + 1];
                x[l] = a * t.cos[l] - b * t.sin[l];
                x[l + 1] = b * t.cos[l + 1] + a * t.sin[l + 1];
            }
        }
    }
};

/// Each row by the root of its mean square, then times `gain` if there is one.
pub fn rms(m: Map, eps: f32, gain: ?[]const f32) void {
    for (0..m.h * m.w) |i| {
        const x = m.x[i * m.c ..][0..m.c];
        var sum: f64 = 0;
        for (x) |v| sum += @as(f64, v) * v;
        const by: f32 = @floatCast(1 / @sqrt(sum / @as(f64, @floatFromInt(m.c)) + eps));
        if (gain) |g| {
            for (x, g) |*v, s| v.* *= by * s;
        } else for (x) |*v| v.* *= by;
    }
}
/// Each row less its mean, by its spread.
pub fn evened(m: Map, eps: f32) void {
    for (0..m.h * m.w) |i| {
        const x = m.x[i * m.c ..][0..m.c];
        var sum: f64 = 0;
        for (x) |v| sum += v;
        const middle: f32 = @floatCast(sum / @as(f64, @floatFromInt(m.c)));
        var off: f64 = 0;
        for (x) |v| off += @as(f64, v - middle) * (v - middle);
        const by: f32 = @floatCast(1 / @sqrt(off / @as(f64, @floatFromInt(m.c)) + eps));
        for (x) |*v| v.* = (v.* - middle) * by;
    }
}
/// Each row times 1 + scale, plus shift.
pub fn moved(m: Map, shift: []const f32, scale: []const f32) void {
    for (0..m.h * m.w) |i| for (m.x[i * m.c ..][0..m.c], shift, scale) |*v, b, s| {
        v.* = v.* * (1 + s) + b;
    };
}
/// Adds each row of `from`, times `gate` if there is one.
pub fn joined(to: Map, from: Map, gate: ?[]const f32) void {
    std.debug.assert(to.x.len == from.x.len);
    if (gate) |g| {
        for (0..to.h * to.w) |i| for (to.x[i * to.c ..][0..to.c], from.x[i * to.c ..][0..to.c], g) |*v, x, y| {
            v.* += x * y;
        };
    } else for (to.x, from.x) |*v, x| v.* += x;
}

/// Heads of `lanes` numbers look at `keys`; q, k and v come as rows of all
/// heads, `out` too. On all threads.
pub fn attend(w: *Worker, q: Map, k: Map, v: Map, lanes: usize, out: Map) Error!void {
    const Job = struct {
        q: Map,
        k: Map,
        v: Map,
        out: Map,
        lanes: usize,
        pub fn run(j: *const @This(), part: usize, scores: []f32) void {
            const heads = j.q.c / j.lanes;
            const row = part / heads;
            const at = (part % heads) * j.lanes;
            const by = 1 / @sqrt(@as(f32, @floatFromInt(j.lanes)));
            const asked = j.q.x[row * j.q.c + at ..][0..j.lanes];
            for (scores[0..j.k.w], 0..) |*s, i| {
                var sum: f32 = 0;
                for (asked, j.k.x[i * j.k.c + at ..][0..j.lanes]) |a, b| sum += a * b;
                s.* = sum * by;
            }
            plain.softmax(scores[0..j.k.w]);
            const to = j.out.x[row * j.out.c + at ..][0..j.lanes];
            @memset(to, 0);
            for (scores[0..j.k.w], 0..) |s, i| plain.add(to, j.v.x[i * j.v.c + at ..][0..j.lanes], s);
        }
    };
    const job: Job = .{ .q = q, .k = k, .v = v, .out = out, .lanes = lanes };
    try w.share(q.w * (q.c / lanes), k.w, &job);
}

test "eight bits, sixteen and thirty-two unfold alike" {
    var bytes: [68]u8 = @splat(0);
    std.mem.writeInt(u16, bytes[34..36], @bitCast(@as(f16, 0.5)), .little);
    bytes[36] = 4;
    bytes[67] = @bitCast(@as(i8, -3));
    var out: [32]f32 = undefined;
    unfold(&.{ .bytes = &bytes, .kind = .q8_0, .values = 64 }, 32, &out);
    try std.testing.expectEqual(@as(f32, 2), out[0]);
    try std.testing.expectEqual(@as(f32, -1.5), out[31]);
    var half: [8]u8 = @splat(0);
    std.mem.writeInt(u16, half[2..4], 0x3fc0, .little);
    unfold(&.{ .bytes = &half, .kind = .bf16, .values = 4 }, 1, out[0..1]);
    try std.testing.expectEqual(@as(f32, 1.5), out[0]);
}

test "two ways to turn" {
    var row: [128]f32 = @splat(0);
    row[2] = 1;
    row[66] = 1;
    var other = row;
    Turn.paired(3, 10000).apply(&row);
    Turn.twice(3, 1e6).apply(&other);
    const near = std.testing.expectApproxEqAbs;
    try near(@cos(3 / std.math.pow(f32, 10000, 1.0 / 64.0)), row[2], 1e-6);
    try near(@sin(3 / std.math.pow(f32, 10000, 1.0 / 64.0)), row[3], 1e-6);
    // Lane 2 has angle 2, not 1; lane 66 the same one.
    try near(@cos(3 / std.math.pow(f32, 1e6, 2.0 / 64.0)), other[2], 1e-6);
    try near(other[2], other[66], 0);
    // Its partner goes by the angle after.
    try near(@sin(3 / std.math.pow(f32, 1e6, 3.0 / 64.0)), other[3], 1e-6);
}

test "a look with two heads" {
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        var memory: [1 << 14]u8 align(4096) = undefined;
    };
    var w: Worker = .{ .pool = &S.pool, .memory = &S.memory };
    var q = [_]f32{ 1, 0, 0, 0 };
    var k = [_]f32{ 100, 0, 0, 0, -100, 0, 0, 0 };
    var v = [_]f32{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var out: [4]f32 = undefined;
    try attend(&w, .{ .h = 1, .w = 1, .c = 4, .x = &q }, .{ .h = 1, .w = 2, .c = 4, .x = &k }, .{ .h = 1, .w = 2, .c = 4, .x = &v }, 2, .{ .h = 1, .w = 1, .c = 4, .x = &out });
    // The first head sees the first alone, the second both alike.
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 5, 6 }, &out);
}
