//! How the reports on what happens inside a model are cut: the same for the
//! card's kernels and for the processor.

/// What a layer hands on is told as the strength of so many cells at most.
pub const cells = 256;
/// Of the text that a layer looks back at: equal parts, each with its share
/// and the places in it that have most.
pub const parts = 32;
pub const tops = 8;
/// Numbers for a part: its share, then place and share of each of its best.
pub const back_words = 1 + 2 * tops;

/// The first word of a part of `len` words and the first after it. With no
/// more words than parts each word is one. As engine_protocol.partOf divides
/// them.
pub inline fn wordsOf(part: u32, len: u32, count: u32) [2]u32 {
    return .{ up(part, len, count), up(part + 1, len, count) };
}
inline fn up(part: u32, len: u32, count: u32) u32 {
    return @intCast((@as(u64, part) * len + count - 1) / count);
}
pub inline fn partsOf(len: u32) u32 {
    return @min(len, parts);
}

test "every word lies in the part that the protocol says" {
    const t = @import("std").testing;
    const protocol = @import("engine_protocol");
    for ([_]u32{ 1, 5, 31, 32, 33, 100, 4097 }) |len| {
        const count = partsOf(len);
        for (0..len) |at| {
            const range = wordsOf(@intCast(protocol.partOf(at, len, parts)), len, count);
            try t.expect(range[0] <= at and at < range[1]);
        }
        try t.expectEqual(len, wordsOf(count - 1, len, count)[1]);
    }
}
