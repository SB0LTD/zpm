//! Voices that nobody has: a likeness (likeness.sig) drawn from the whole
//! crowd of voices, for recordings whose speaker shall not be known. The same
//! seed draws the same ones, in the same order.
//!
//! What the crowd is like is in crowd.f32, 192 numbers in 32 bits a line: the
//! mean of many people's directions first, then the ways in which they differ
//! most, each as long as they differ there. tools/voices_crowd.py makes it from
//! free recordings; nobody's own numbers are in it. While the file is empty
//! the network's own last layer says what there is to know: it moves and
//! scales every number so that over all the people it was taught with the
//! mean is 0 and the spread 1.
const std = @import("std");
const gen = @import("image_gen");
const values = @import("likeness.sig").values;

/// Two recordings that are at least this much alike count as one person's.
/// Measured with this network on 876 recordings of the 146 people in
/// LibriSpeech's dev and test sets: of a thousand pairs by one person only one
/// is less alike (their mean is 0.85).
pub const same = 0.47;
/// Two recordings by two people are this much alike in the middle, measured
/// there too. A made-up voice is good when it is no more like the speaker.
pub const strangers = 0.37;
/// A made-up voice is taken when it is less alike than this: well below, for
/// what is painted from it comes a little closer to the recording again.
const far = 0.1;
const draws = 64;

const crowd = @embedFile("crowd.f32");
const line = values * 4;
const lines = crowd.len / line;
comptime {
    if (crowd.len % line != 0 or lines == 1) @compileError("crowd.f32 is damaged");
}
fn number(row: usize, i: usize) f32 {
    return @bitCast(std.mem.readInt(u32, crowd[row * line + i * 4 ..][0..4], .little));
}

/// Everybody's voice, less long than one person's.
pub fn mean() [values]f32 {
    var out: [values]f32 = @splat(0);
    if (lines != 0) for (&out, 0..) |*x, i| {
        x.* = number(0, i);
    };
    return out;
}
/// How alike two are: 1 the same direction, 0 nothing in common.
pub fn alike(a: *const [values]f32, b: *const [values]f32) f32 {
    var both: f64 = 0;
    var one: f64 = 0;
    var other: f64 = 0;
    for (a, b) |x, y| {
        both += @as(f64, x) * y;
        one += @as(f64, x) * x;
        other += @as(f64, y) * y;
    }
    return @floatCast(both / @max(1e-12, @sqrt(one * other)));
}
/// The draw with this number.
fn draw(seed: u64, n: usize, out: *[values]f32) void {
    var chance: [values]f32 = undefined;
    gen.schedule.noise((seed ^ 0x6e6f_626f_6479) +% (@as(u64, n) + 1) *% 0x9e3779b97f4a7c15, &chance);
    if (lines == 0) out.* = chance else {
        out.* = mean();
        for (1..@min(lines, values + 1)) |row| for (out, 0..) |*x, i| {
            x.* += chance[row - 1] * number(row, i);
        };
    }
}
/// The first draw from `first` on that is far from `from`; if none of many
/// is, the furthest. Returns its number.
pub fn away(seed: u64, from: *const [values]f32, first: usize, out: *[values]f32) usize {
    var best = first;
    var least: f32 = 2;
    for (first..first + draws) |n| {
        draw(seed, n, out);
        const now = alike(out, from);
        if (now < far) return n;
        if (now < least) {
            least = now;
            best = n;
        }
    }
    draw(seed, best, out);
    return best;
}

const t = std.testing;
test "voices: a made-up voice is far from the speaker, the same for a seed and another for another" {
    var speaker: [values]f32 = undefined;
    gen.schedule.noise(5, &speaker);
    var a: [values]f32 = undefined;
    var b: [values]f32 = undefined;
    const first = away(7, &speaker, 0, &a);
    try t.expect(alike(&a, &speaker) < same);
    try t.expectEqual(first, away(7, &speaker, 0, &b));
    try t.expectEqualSlices(f32, &a, &b);
    // The next one, and one of another seed.
    try t.expect(away(7, &speaker, first + 1, &b) > first);
    try t.expect(alike(&a, &b) < 0.99);
    _ = away(8, &speaker, 0, &b);
    try t.expect(alike(&a, &b) < 0.99);
    // Away also from one who happens to be the first draw.
    draw(9, 0, &speaker);
    try t.expect(away(9, &speaker, 0, &b) != 0);
    try t.expect(alike(&b, &speaker) < 0.9);
}
test "voices: likeness is a matter of direction" {
    var a: [values]f32 = @splat(0);
    var b: [values]f32 = @splat(0);
    a[3] = 2;
    b[3] = 5;
    try t.expectApproxEqAbs(@as(f32, 1), alike(&a, &b), 1e-6);
    b[3] = 0;
    b[4] = 1;
    try t.expectApproxEqAbs(@as(f32, 0), alike(&a, &b), 1e-6);
    a[4] = -2;
    a[3] = 0;
    try t.expectApproxEqAbs(@as(f32, -1), alike(&a, &b), 1e-6);
}
