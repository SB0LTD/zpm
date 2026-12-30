//! The hashes that PDB files are indexed with.

const std = @import("std");
const cv = @import("cv.sig");

/// Of names: the same for upper and lower case.
pub fn string(x: []const u8) u32 {
    var h: u32 = 0;
    var at: usize = 0;
    while (x.len - at >= 4) : (at += 4) h ^= cv.get(u32, x, at);
    if (x.len - at >= 2) {
        h ^= cv.get(u16, x, at);
        at += 2;
    }
    if (at < x.len) h ^= x[at];
    h |= 0x2020_2020;
    h ^= h >> 11;
    return h ^ (h >> 16);
}

const table: [256]u32 = t: {
    @setEvalBranchQuota(10_000);
    var all: [256]u32 = undefined;
    for (&all, 0..) |*x, i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xedb8_8320 else c >> 1;
        x.* = c;
    }
    break :t all;
};

/// Of whole records: a CRC-32 that starts at 0 and is not inverted.
pub fn buffer(x: []const u8) u32 {
    var c: u32 = 0;
    for (x) |b| c = (c >> 8) ^ table[(c ^ b) & 0xff];
    return c;
}

test string {
    try std.testing.expectEqual(string("Main.Start"), string("main.sTART"));
    // 0x20202020 folded by hand: ^ 0x00040404, ^ 0x00002024
    try std.testing.expectEqual(0x2024_0400, string(""));
}
test buffer {
    // The CRC of a text is the same as the usual one's, except for start and end.
    var x: [9]u8 = "123456789".*;
    for (x[0..4]) |*b| b.* ^= 0xff;
    try std.testing.expectEqual(0xcbf4_3926, ~buffer(&x));
}
