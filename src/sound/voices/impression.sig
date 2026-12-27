//! How a voice sounds to the teller: a recording to 256 numbers. A small
//! network of three layers that remember (LSTM) hears windows of 1.6 seconds,
//! and what it makes of them is averaged.
//!
//! Layers and names after Chatterbox's voice encoder (MIT License, Copyright
//! (c) 2025 Resemble AI, models/voice_encoder), which its makers adapted from
//! Real-Time-Voice-Cloning (MIT License, Copyright (c) 2019 Corentin Jemine
//! and others); trimming as librosa's effects.trim (ISC License). Written
//! anew here. The way of hearing is that of the paper "Generalized End-to-End
//! Loss for Speaker Verification" (1710.10467).
//!
//! It works on the processor: a recording takes well below a second. No
//! heap: about 7 MB, keep it static.
const std = @import("std");
const gen = @import("image_gen");
const network = @import("../network.sig");
const ears = @import("ears.sig");
const Pool = @import("task_pool").Pool;
pub const Error = network.Error;

pub const values = 256;
const pitches = ears.impression_pitches;
const layers = 3;
/// What goes in, what may be forgotten, what is new, what goes out.
const gates = 4;
/// Rows of a window, and from one to the next: 1.3 windows a second, rounded.
const window = 160;
const step = 77;
pub const max_seconds = 30;
const max_samples = max_seconds * 16_000;
const max_rows = max_samples / 160 + 1;
const max_windows = max_rows / step + 1;

pub const Impression = struct {
    first: [gates * values * pitches]f32 align(32),
    /// Of the second and third layer.
    in: [layers - 1][gates * values * values]f32 align(32),
    back: [layers][gates * values * values]f32 align(32),
    /// Both of the file's together.
    bias: [layers][gates * values]f32,
    last: [values * values]f32 align(32),
    last_bias: [values]f32,

    /// ve.safetensors.
    pub fn open(self: *Impression, bytes: []const u8) Error!void {
        const S = struct {
            var file: network.File = undefined;
        };
        gen.weights.file_name = "ve.safetensors";
        S.file = .{};
        try S.file.open(bytes);
        const f = &S.file;
        const all = gates * values;
        (try f.tensor("lstm.weight_ih_l0", &.{ all, pitches })).read(0, &self.first);
        (try f.tensor("lstm.weight_ih_l1", &.{ all, values })).read(0, &self.in[0]);
        (try f.tensor("lstm.weight_ih_l2", &.{ all, values })).read(0, &self.in[1]);
        inline for (0..layers) |i| {
            const end = comptime std.fmt.comptimePrint("_l{d}", .{i});
            (try f.tensor("lstm.weight_hh" ++ end, &.{ all, values })).read(0, &self.back[i]);
            var other: [all]f32 = undefined;
            (try f.tensor("lstm.bias_ih" ++ end, &.{all})).read(0, &self.bias[i]);
            (try f.tensor("lstm.bias_hh" ++ end, &.{all})).read(0, &other);
            for (&self.bias[i], other) |*x, y| x.* += y;
        }
        (try f.tensor("proj.weight", &.{ values, values })).read(0, &self.last);
        (try f.tensor("proj.bias", &.{values})).read(0, &self.last_bias);
    }

    /// A recording at 16 kHz, of which at most `max_seconds` are heard.
    pub fn of(self: *const Impression, pool: *Pool, recording: []const f32, out: *[values]f32) void {
        const S = struct {
            var rows: [max_rows * pitches]f32 = undefined;
        };
        const x = loud(recording[0..@min(recording.len, max_samples)]);
        const n = ears.impressionCount(x.len);
        const rows = S.rows[0 .. n * pitches];
        ears.impressionRows(pool, x, rows);
        self.know(pool, rows, out);
    }
    /// Rows of ears.impressionRows.
    pub fn know(self: *const Impression, pool: *Pool, rows: []const f32, out: *[values]f32) void {
        const S = struct {
            var parts: [max_windows][values]f32 = undefined;
        };
        const n = @min(max_windows, windows(rows.len / pitches));
        const Job = struct {
            net: *const Impression,
            rows: []const f32,
            pub fn run(j: *const @This(), i: usize) void {
                j.net.hear(j.rows[@min(j.rows.len, i * step * pitches)..], &S.parts[i]);
            }
        };
        pool.each(n, &Job{ .net = self, .rows = rows });
        @memset(out, 0);
        for (S.parts[0..n]) |*p| for (out, p) |*y, v| {
            y.* += v / @as(f32, @floatFromInt(n));
        };
        toOne(out);
    }

    /// One window; silence behind the last row.
    fn hear(self: *const Impression, rows: []const f32, out: *[values]f32) void {
        var said: [layers][values]f32 = @splat(@splat(0));
        var kept: [layers][values]f32 = @splat(@splat(0));
        for (0..window) |t| {
            var row: [pitches]f32 = @splat(0);
            if ((t + 1) * pitches <= rows.len) row = rows[t * pitches ..][0..pitches].*;
            for (0..layers) |i| {
                var y: [gates * values]f32 = undefined;
                for (&y, &self.bias[i], 0..) |*v, b, k| {
                    v.* = b + dot(self.back[i][k * values ..][0..values], &said[i]) + if (i == 0) dot(self.first[k * pitches ..][0..pitches], &row) else dot(self.in[i - 1][k * values ..][0..values], &said[i - 1]);
                }
                for (&said[i], &kept[i], 0..) |*s, *c, k| {
                    c.* = open_(y[values + k]) * c.* + open_(y[k]) * std.math.tanh(y[2 * values + k]);
                    s.* = open_(y[3 * values + k]) * std.math.tanh(c.*);
                }
            }
        }
        for (out, &self.last_bias, 0..) |*v, b, k| v.* = @max(0, b + dot(self.last[k * values ..][0..values], &said[layers - 1]));
        toOne(out);
    }
};

fn open_(x: f32) f32 {
    return 1 / (1 + @exp(-x));
}
pub fn dot(a: []const f32, b: []const f32) f32 {
    const Eight = @Vector(8, f32);
    var sum: Eight = @splat(0);
    var i: usize = 0;
    while (i + 8 <= a.len) : (i += 8) sum += @as(Eight, a[i..][0..8].*) * @as(Eight, b[i..][0..8].*);
    return @reduce(.Add, sum);
}
fn toOne(x: *[values]f32) void {
    var sum: f64 = 0;
    for (x) |v| sum += @as(f64, v) * v;
    const by: f32 = @floatCast(1 / @max(1e-12, @sqrt(sum)));
    for (x) |*v| v.* *= by;
}

/// How many windows are heard; one more if most of it is there.
fn windows(rows: usize) usize {
    const all = (rows + step) -| window;
    const n = all / step;
    // (rest + window - step) / window >= 0.8
    return if (n == 0 or 10 * (all % step + window - step) >= 8 * window) n + 1 else n;
}

/// Without what is 20 dB below the loudest place at both ends, looked at in
/// frames of 2048 samples.
fn loud(x: []const f32) []const f32 {
    const frame = 2048;
    const hop = 512;
    const Power = struct {
        fn at(y: []const f32, i: usize) f64 {
            const middle = i * hop;
            var sum: f64 = 0;
            for (y[middle -| frame / 2..@min(y.len, middle + frame / 2)]) |v| sum += @as(f64, v) * v;
            return sum;
        }
    };
    const n = x.len / hop + 1;
    var most: f64 = 0;
    for (0..n) |i| most = @max(most, Power.at(x, i));
    if (most <= 0) return x;
    var first: usize = 0;
    while (Power.at(x, first) <= most * 0.01) first += 1;
    var last = n - 1;
    while (Power.at(x, last) <= most * 0.01) last -= 1;
    return x[@min(x.len, first * hop)..@min(x.len, (last + 1) * hop)];
}

test "voices: windows of an impression" {
    const t = std.testing;
    // By hand from the rule: (rows - 83) / 77, and one more from 45 left on.
    for ([_]usize{ 1, 83, 160, 204, 205, 237, 1001 }, [_]usize{ 1, 1, 1, 1, 2, 2, 12 }) |rows, n| try t.expectEqual(n, windows(rows));
    try t.expect(windows(max_rows) <= max_windows);
    const S = struct {
        var x: [16_000]f32 = undefined;
    };
    @memset(&S.x, 0);
    for (S.x[6000..9000], 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.3);
    const y = loud(&S.x);
    const from = (@intFromPtr(y.ptr) - @intFromPtr(&S.x)) / 4;
    // Frames whose middle is within 1024 samples of the sound, or nearly so.
    try t.expect(from >= 4976 and from <= 6000 and from % 512 == 0);
    try t.expect(from + y.len >= 9000 and from + y.len <= 10024 + 512);
    @memset(&S.x, 0);
    try t.expectEqual(S.x.len, loud(&S.x).len);
}
