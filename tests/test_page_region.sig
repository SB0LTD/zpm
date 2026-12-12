const std = @import("std");
const pages = @import("page_region");
fn check(ok: bool) !void { if (!ok) return error.PageRegionFailed; }
pub fn main() !void {
    var region = try pages.reserve(1024 * 1024);
    defer region.close();
    const words = try region.view(u64, 0, 1024);
    for (words, 0..) |*word, i| word.* = i;
    const tail = try region.view(u8, region.bytes.len - 1, 1);
    tail[0] = 197;
    try check(words[999] == 999 and region.bytes[region.bytes.len - 1] == 197);
    if (region.view(u64, 1, 1)) |_| return error.AlignmentAccepted else |err| try check(err == error.InvalidCapacity);
    if (region.view(u64, region.bytes.len - 4, 1)) |_| return error.OverflowAccepted else |err| try check(err == error.InvalidCapacity);
    if (region.view(u8, 1, ~@as(usize, 0))) |_| return error.OverflowAccepted else |err| try check(err == error.InvalidCapacity);
    region.close(); region.close();
    try check(region.bytes.len == 0);

    // A large committed region: on Linux it starts on a huge-page boundary
    // (MADV_HUGEPAGE), keeps exactly the requested length, and behaves like
    // any region (writes, discard, release). Small regions and the opt-out
    // keep native pages.
    const big = pages.huge_region_threshold + 12345 * 4096;
    var huge = try pages.reserveFor(big, .committed);
    try check(huge.bytes.len == big);
    const linux = @import("builtin").os.tag == .linux;
    try check(pages.hugeEligible(big) == linux);
    if (linux) try check(@intFromPtr(huge.bytes.ptr) % pages.huge_page_bytes == 0);
    huge.bytes[0] = 1;
    huge.bytes[big / 2] = 2;
    huge.bytes[big - 1] = 3;
    try check(huge.bytes[0] == 1 and huge.bytes[big / 2] == 2 and huge.bytes[big - 1] == 3);
    try huge.discard(0, pages.huge_page_bytes);
    try check(huge.bytes[big - 1] == 3);
    huge.close();
    try check(!pages.hugeEligible(pages.huge_region_threshold - 1));
    pages.transparent_huge_pages = false;
    try check(!pages.hugeEligible(big));
    var plain = try pages.reserveFor(big, .committed);
    plain.bytes[big - 1] = 4;
    try check(plain.bytes[big - 1] == 4);
    plain.close();
    pages.transparent_huge_pages = true;

    // Resident bytes and minor faults: a fresh region has no resident page,
    // each written page is one, a discard returns them, and the fault count
    // grows with them. A tiny vector measures in many chunks.
    if (pages.resident_tracking) {
        const page = pages.pageSize();
        var sparse = try pages.reserve(64 * page);
        defer sparse.close();
        var vec: [3]u8 = undefined;
        try check(pages.residentBytes(&sparse, 0, sparse.bytes.len, &vec).? == 0);
        const before = pages.minorFaults(.thread).?;
        const process_before = pages.minorFaults(.process).?;
        for ([_]usize{ 0, 5, 6, 63 }) |at| sparse.bytes[at * page + 7] = 1;
        try check(pages.residentBytes(&sparse, 0, sparse.bytes.len, &vec).? == 4 * page);
        try check(pages.residentBytes(&sparse, 5 * page + 1, page, &vec).? == 2 * page);
        try check(pages.residentBytes(&sparse, 7 * page, 50 * page, &vec).? == 0);
        try check(pages.minorFaults(.thread).? >= before + 4);
        try check(pages.minorFaults(.process).? >= process_before + 4);
        try sparse.discard(0, 32 * page);
        try check(pages.residentBytes(&sparse, 0, sparse.bytes.len, &vec).? == page);
        try check(pages.residentBytes(&sparse, 0, sparse.bytes.len + 1, &vec) == null);
    } else {
        var vec: [1]u8 = undefined;
        try check(pages.residentBytes(&region, 0, 0, &vec) == null and pages.minorFaults(.process) == null);
    }
    std.debug.print("page-region: mapping, bounds, alignment, huge-page regions, resident bytes, faults and idempotent release passed\n", .{});
}
