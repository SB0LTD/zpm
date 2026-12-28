//! Random numbers by address: the same key and place give the same number,
//! in any order and on any thread, so a run that goes on from a checkpoint
//! needs no state of a generator.
const std = @import("std");

pub inline fn mix(key: u64, at: u64) u64 {
    var x = key ^ ((at +% 0x9e3779b97f4a7c15) *% 0xff51afd7ed558ccd);
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}
/// A key for one use out of the seed and what tells it apart.
pub fn keyOf(seed: u64, parts: []const u64) u64 {
    var k = mix(0x5b2a1f0c3d4e6978, seed);
    for (parts) |p| k = mix(k, p);
    return k;
}
/// 0 up to, not with, 1.
pub inline fn unit(key: u64, at: u64) f64 {
    return @as(f64, @floatFromInt(mix(key, at) >> 11)) * 0x1p-53;
}
/// Puts `list` in an order that only the key decides.
pub fn shuffle(comptime T: type, key: u64, list: []T) void {
    var i = list.len;
    while (i > 1) : (i -= 1) {
        const j: usize = @intCast((@as(u128, mix(key, i)) * i) >> 64);
        std.mem.swap(T, &list[i - 1], &list[j]);
    }
}

test "random: spread, order" {
    var sum: f64 = 0;
    var square: f64 = 0;
    for (0..100_000) |i| {
        const x = unit(7, i);
        sum += x;
        square += x * x;
    }
    try std.testing.expectApproxEqAbs(0.5, sum / 1e5, 5e-3);
    try std.testing.expectApproxEqAbs(1.0 / 3.0, square / 1e5, 5e-3);
    var list: [50]u8 = undefined;
    for (&list, 0..) |*x, i| x.* = @intCast(i);
    shuffle(u8, 3, &list);
    var seen: u64 = 0;
    for (list) |x| seen |= @as(u64, 1) << @intCast(x);
    try std.testing.expect(@popCount(seen) == 50 and list[0] + list[1] != 1);
}
