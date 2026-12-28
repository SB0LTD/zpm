//! Which code comes next: drawn among those that fit best, what was just
//! heard less likely again. The order of the steps is that of
//! src/zonos3/tts/sampler.py in https://github.com/Zyphra/ZONOS3-Mini (MIT
//! License, Copyright (c) 2026 Zyphra, Inc.), the usual numbers those of its
//! registries/generation.json. The dice are our own.
const std = @import("std");
const thinker = @import("thinker.sig");

pub const Wish = struct {
    temperature: f32 = 0.75,
    /// Only so many of the best.
    top: usize = 80,
    /// Only as many as have this share together.
    mass: f32 = 0.69,
    /// Codes of the last rows count less by this; 1: they do not.
    penalty: f32 = 2.4,
    window: usize = 96,
    /// The first books only.
    penalised: usize = 6,
};
const most_top = 256;

pub const Dice = struct {
    state: u64,
    pub fn of(seed: u64) Dice {
        return .{ .state = seed };
    }
    /// 0 up to 1 (Steele, Lea and Flood's SplitMix64).
    pub fn roll(d: *Dice) f32 {
        d.state +%= 0x9e3779b97f4a7c15;
        var z = d.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z ^= z >> 31;
        return @as(f32, @floatFromInt(z >> 40)) * 0x1p-24;
    }
};

/// One code of book `b`. `fits` is changed; `said` are the rows so far.
pub fn draw(fits: *[thinker.book]f32, b: usize, said: []const [thinker.books]u16, w: *const Wish, dice: *Dice) u16 {
    if (b < w.penalised and w.penalty > 1) {
        var once: std.StaticBitSet(thinker.codes) = .initEmpty();
        for (said[said.len -| w.window..]) |*row| {
            const code = row[b];
            if (code >= thinker.codes or once.isSet(code)) continue;
            once.set(code);
            fits[code] = if (fits[code] > 0) fits[code] / w.penalty else fits[code] * w.penalty;
        }
    }
    // The best ones, the best first. (`nothing` is never said.)
    var ids: [most_top]u16 = undefined;
    var share: [most_top]f32 = undefined;
    const top: usize = std.math.clamp(w.top, 1, most_top);
    var n: usize = 0;
    for (fits[0..thinker.nothing], 0..) |x, id| {
        if (n == top and !(x > share[n - 1])) continue;
        var at = if (n == top) n - 1 else n;
        while (at > 0 and x > share[at - 1]) : (at -= 1) {
            share[at] = share[at - 1];
            ids[at] = ids[at - 1];
        }
        share[at] = x;
        ids[at] = @intCast(id);
        if (n < top) n += 1;
    }
    if (w.temperature <= 0) return ids[0];
    const best = share[0];
    var sum: f32 = 0;
    for (share[0..n]) |*x| {
        x.* = @exp((x.* - best) / w.temperature);
        sum += x.*;
    }
    // Those behind the wanted share fall away; the first always stays.
    var before: f32 = 0;
    var kept: usize = 0;
    for (share[0..n]) |x| {
        if (kept != 0 and before > w.mass * sum) break;
        before += x;
        kept += 1;
    }
    var left = dice.roll() * before;
    for (share[0..kept], ids[0..kept]) |x, id| {
        left -= x;
        if (left < 0) return id;
    }
    return ids[kept - 1];
}

test "feelings chooser: the best, the share and what was just said" {
    const t = std.testing;
    const S = struct {
        var fits: [thinker.book]f32 = undefined;
    };
    var dice: Dice = .of(1);
    @memset(&S.fits, -20);
    S.fits[7] = 10;
    S.fits[4000] = 9;
    S.fits[thinker.nothing] = 15;
    try t.expectEqual(@as(u16, 7), draw(&S.fits, 0, &.{}, &.{ .temperature = 0 }, &dice));
    // e^(-1/.75) of the best is 0.26: the first alone has 0.79 of all.
    for (0..50) |_| try t.expectEqual(@as(u16, 7), draw(&S.fits, 0, &.{}, &.{}, &dice));
    var seen: [2]bool = @splat(false);
    for (0..200) |_| seen[@intFromBool(draw(&S.fits, 0, &.{}, &.{ .mass = 0.95 }, &dice) == 4000)] = true;
    try t.expect(seen[0] and seen[1]);
    var said: [2][thinker.books]u16 = @splat(@splat(7));
    // Twice said counts once.
    try t.expectEqual(@as(u16, 4000), draw(&S.fits, 0, &said, &.{ .temperature = 0 }, &dice));
    try t.expectApproxEqAbs(@as(f32, 10.0 / 2.4), S.fits[7], 1e-5);
    // Later books are free.
    S.fits[7] = 10;
    try t.expectEqual(@as(u16, 7), draw(&S.fits, 6, &said, &.{ .temperature = 0 }, &dice));
}
