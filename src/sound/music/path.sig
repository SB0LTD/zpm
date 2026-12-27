//! The way from noise to a song's latents, step by step, on this processor:
//! the networks only say which way to go (painter.sig, `way`).
//!
//! At time t a song is t parts noise and 1 - t parts song; the network says
//! noise less song. After ACE-Step 1.5 (MIT License, Copyright (c) 2026
//! ACEStep), modeling_acestep_v15_turbo.py, generate_audio. Its correction
//! of each step is "DCW" for flow matching (acestep/models/common/
//! dcw_primitives.py, there after AMAP-ML/DCW), here with the Haar wavelet
//! written out.
const std = @import("std");
const gen = @import("image_gen");
const brain = @import("../brain.sig");

pub const latents = 64;
pub const max_steps = 20;
pub const Method = enum {
    /// Straight on.
    euler,
    /// Twice asked for each step but the last, the middle of both taken.
    heun,
    /// To the end at once, and back with new noise.
    renoise,
};
pub const Wish = struct {
    steps: usize = 8,
    /// Above 1, more of the steps are spent where there is much noise.
    shift: f32 = 3,
    method: Method = .euler,
    seed: u64 = 0,
    /// How far the low and the high parts of a step are pushed on.
    low: f32 = 0.05,
    high: f32 = 0.02,
};
/// Parts of a song that stay as they are.
pub const Kept = struct {
    clean: []const f32,
    /// For each row: made anew.
    fresh: []const bool,
};
/// Rows over which old and new run into each other at the end.
pub const fade_rows = 12;

/// The times of the steps, and 0 behind them, rounded as the model's code
/// does.
pub fn times(steps: usize, shift: f32, out: *[max_steps + 1]f32) []f32 {
    for (out[0..steps], 0..) |*t, i| {
        const x = 1 - @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        t.* = brain.r(shift * x / (1 + (shift - 1) * x));
    }
    out[steps] = 0;
    return out[0 .. steps + 1];
}

/// Room for a song's rows.
pub const Room = struct { way: []f32, again: []f32, ahead: []f32, noise: []f32 };

/// Fills x. `network.way(step, x, t, out)` asks the network, and may stop.
pub fn walk(network: anytype, x: []f32, room: Room, wish: Wish, kept: ?Kept) !void {
    std.debug.assert(wish.steps >= 1 and wish.steps <= max_steps and x.len % (2 * latents) == 0);
    gen.schedule.noise(wish.seed, room.noise);
    @memcpy(x, room.noise);
    var all: [max_steps + 1]f32 = undefined;
    const ts = times(wish.steps, wish.shift, &all);
    // (half of them, to the nearest, ties to even)
    const held = wish.steps / 2 + @as(usize, if (wish.steps % 4 == 3) 1 else 0);
    for (ts[0..wish.steps], ts[1..], 0..) |t, next, i| {
        try network.way(i, x, t, room.way);
        if (next == 0) {
            for (x, room.way) |*a, v| a.* -= v * t;
        } else {
            // What the song would be from here, kept in `ahead`.
            const ahead = room.ahead;
            for (x, room.way, ahead) |a, v, *b| b.* = a - v * t;
            switch (wish.method) {
                .euler => for (x, room.way) |*a, v| {
                    a.* -= v * (t - next);
                },
                .heun => {
                    for (x, room.way) |*a, v| a.* -= v * (t - next);
                    try network.way(i, x, next, room.again);
                    for (x, room.way, room.again) |*a, v, w| a.* += (v - w) * (t - next) / 2;
                },
                .renoise => {
                    gen.schedule.noise(std.hash.Wyhash.hash(wish.seed, std.mem.asBytes(&@as(u64, i))), room.again);
                    for (x, ahead, room.again) |*a, b, n| a.* = next * n + (1 - next) * b;
                },
            }
            push(x, ahead, t * wish.low, (1 - t) * wish.high);
        }
        if (kept) |k| if (i < held) for (k.fresh, 0..) |fresh, row| {
            if (fresh) continue;
            for (0..latents) |c| x[row * latents + c] = next * room.noise[row * latents + c] + (1 - next) * k.clean[row * latents + c];
        };
    }
    if (kept) |k| for (k.fresh, 0..) |_, row| {
        const part = blend(k.fresh, row, fade_rows);
        for (x[row * latents ..][0..latents], k.clean[row * latents ..][0..latents]) |*a, b| a.* = part * a.* + (1 - part) * b;
    };
}

/// x further away from y, the slow part of it (what two rows that follow
/// each other have in common) and the quick one (what they have not) each by
/// its own factor.
fn push(x: []f32, y: []const f32, low: f32, high: f32) void {
    var row: usize = 0;
    while (row < x.len) : (row += 2 * latents) for (0..latents) |c| {
        const a = &x[row + c];
        const b = &x[row + latents + c];
        const da = a.* - y[row + c];
        const db = b.* - y[row + latents + c];
        const common = (da + db) / 2 * low;
        const other = (da - db) / 2 * high;
        a.* += common + other;
        b.* += common - other;
    };
}

/// How much of the new there is at a place: all where it is fresh, and less
/// and less in so many places beside.
fn blend(fresh: []const bool, at: usize, fade: usize) f32 {
    if (fresh[at]) return 1;
    for (1..fade + 1) |far| {
        if ((far <= at and fresh[at - far]) or (at + far < fresh.len and fresh[at + far])) {
            // (at the song's ends the way is shorter)
            return 1 - @as(f32, @floatFromInt(far)) / @as(f32, @floatFromInt(fade + 1));
        }
    }
    return 0;
}

/// A part of the source, in samples of one ear.
pub const Span = struct { from: u64, to: u64 };
/// The song as it was, where it was to stay: out and source are left and
/// right in turn. The source may be shorter.
pub fn splice(out: []f32, source: []const f32, spans: []const Span, fade: u64) void {
    for (0..source.len / 2) |i| {
        var part: f32 = 0;
        for (spans) |s| {
            const far: u64 = if (i < s.from) s.from - i else if (i >= s.to) i - s.to + 1 else 0;
            if (far <= fade) part = @max(part, 1 - @as(f32, @floatFromInt(far)) / @as(f32, @floatFromInt(fade + 1)));
        }
        for (0..2) |ear| {
            const x = &out[2 * i + ear];
            x.* = part * x.* + (1 - part) * source[2 * i + ear];
        }
    }
}

test "music path: times" {
    const t = std.testing;
    var room: [max_steps + 1]f32 = undefined;
    // The model's own list for 8 steps and shift 3.
    const want = [_]f32{ 1, 0.9545454545454546, 0.9, 0.8333333333333334, 0.75, 0.6428571428571429, 0.5, 0.3, 0 };
    for (want, times(8, 3, &room)) |a, b| try t.expectApproxEqRel(a, b, 0.004);
    for ([_]f32{ 1, 0.5, 0 }, times(2, 1, &room)) |a, b| try t.expectEqual(a, b);
}
test "music path: a network that knows the song finds it" {
    const S = struct {
        const n = 40 * latents;
        var song: [n]f32 = undefined;
        var clean: [n]f32 = undefined;
        var x: [n]f32 = undefined;
        var r: [4][n]f32 = undefined;
        var fresh: [40]bool = @splat(false);
        var asked: usize = 0;
        pub fn way(_: @This(), _: usize, at: []const f32, t: f32, out: []f32) error{Cancelled}!void {
            asked += 1;
            // Noise less song, from x = t noise + (1 - t) song.
            for (out, at, song) |*v, a, b| v.* = (a - b) / t;
        }
    };
    const t = std.testing;
    gen.schedule.noise(7, &S.song);
    gen.schedule.noise(8, &S.clean);
    const room: Room = .{ .way = &S.r[0], .again = &S.r[1], .ahead = &S.r[2], .noise = &S.r[3] };
    for ([_]Method{ .euler, .heun, .renoise }, [_]usize{ 5, 9, 5 }) |method, asks| {
        S.asked = 0;
        try walk(S{}, &S.x, room, .{ .steps = 5, .method = method, .seed = 3 }, null);
        try t.expectEqual(asks, S.asked);
        for (S.song, S.x) |a, b| try t.expectApproxEqAbs(a, b, 1e-4);
    }
    // Rows 20 to 30 anew.
    @memset(S.fresh[20..30], true);
    try walk(S{}, &S.x, room, .{ .steps = 8 }, .{ .clean = &S.clean, .fresh = &S.fresh });
    for ([_]usize{ 0, 7, 25, 20, 29 }) |row| {
        const want = if (S.fresh[row]) &S.song else &S.clean;
        for (0..latents) |c| try t.expectApproxEqAbs(want[row * latents + c], S.x[row * latents + c], 1e-4);
    }
    // Beside it, 12 of 13 parts are new.
    try t.expectApproxEqAbs((12 * S.song[19 * latents] + S.clean[19 * latents]) / 13, S.x[19 * latents], 1e-4);
}
test "music path: slow and quick parts" {
    var x: [2 * latents]f32 = @splat(0);
    const y: [2 * latents]f32 = @splat(0);
    x[0] = 3;
    x[latents] = 1;
    // Haar: low (3 + 1) / sqrt 2, high (3 - 1) / sqrt 2; back with 1.5 and 1.1
    // times these: (4 * 1.5 +- 2 * 1.1) / 2.
    push(&x, &y, 0.5, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 4.1), x[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.9), x[latents], 1e-6);
}
test "music path: old sound around a new part" {
    var out: [20]f32 = @splat(1);
    const old: [16]f32 = @splat(0);
    splice(&out, &old, &.{.{ .from = 3, .to = 5 }}, 1);
    for ([_]f32{ 0, 0, 0.5, 1, 1, 0.5, 0, 0, 1, 1 }, 0..) |want, i| {
        try std.testing.expectApproxEqAbs(want, out[2 * i], 1e-6);
        try std.testing.expectApproxEqAbs(want, out[2 * i + 1], 1e-6);
    }
}
