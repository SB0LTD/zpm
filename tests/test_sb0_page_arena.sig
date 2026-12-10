//! SB0 page arena contracts on the host: page-aligned zeroed runs, first fit
//! into released gaps, exact release only, table and capacity limits, and
//! concurrent reserve/release from several threads.
const std = @import("std");
const arenas = @import("sb0_page_arena");

var assertions: usize = 0;
fn check(ok: bool, what: []const u8) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("page arena contract failed: {s}\n", .{what});
        return error.PageArenaContract;
    }
}

const page = arenas.page_bytes;
var backing: [64 * page]u8 align(page) = @splat(0xaa);

pub fn main() !void {
    var arena = arenas.PageArena(8).init(&backing);
    const a = arena.reserve(1) orelse return error.PageArenaContract;
    try check(a.len == 1 and @intFromPtr(a.ptr) % page == 0, "rounded, aligned run");
    try check(a.ptr == &backing, "first fit starts at the base");
    a[0] = 9;
    const b = arena.reserve(3 * page + 1) orelse return error.PageArenaContract;
    try check(b.ptr == backing[page..].ptr and b[0] == 0 and b[b.len - 1] == 0, "next run is zeroed after the first");
    const c = arena.reserve(2 * page) orelse return error.PageArenaContract;
    try check(c.ptr == backing[5 * page ..].ptr, "third run follows");
    try check(arena.release(b.ptr), "release a live run");
    try check(!arena.release(b.ptr), "double release refused");
    try check(!arena.release(c.ptr + 1), "interior pointer refused");
    const d = arena.reserve(2 * page) orelse return error.PageArenaContract;
    try check(d.ptr == backing[page..].ptr and d[0] == 0, "reuse of a released gap, zeroed");
    try check(arena.reserve(60 * page) == null, "capacity respected");
    const e = arena.reserve(57 * page) orelse return error.PageArenaContract;
    try check(e.ptr == backing[7 * page ..].ptr, "tail run");
    try check(arena.used_pages == 1 + 2 + 2 + 57, "page accounting");
    for ([_][]u8{ a, c, d, e }) |run| try check(arena.release(run.ptr), "release all");
    try check(arena.used_pages == 0 and arena.len == 0, "empty after release");
    var many: [8][]u8 = undefined;
    for (&many) |*run| run.* = arena.reserve(page) orelse return error.PageArenaContract;
    try check(arena.reserve(page) == null, "table limit");
    for (many) |run| try check(arena.release(run.ptr), "release table");
    // Concurrent churn.
    const Churn = struct {
        fn run(shared: *arenas.PageArena(8), failures: *std.atomic.Value(u32)) void {
            for (0..2000) |i| {
                const run_bytes = (i % 3 + 1) * page;
                const got = shared.reserve(run_bytes) orelse continue;
                for (got) |byte| if (byte != 0) {
                    _ = failures.fetchAdd(1, .monotonic);
                    break;
                };
                @memset(got, 0x5c);
                if (!shared.release(got.ptr)) _ = failures.fetchAdd(1, .monotonic);
            }
        }
    };
    var failures: std.atomic.Value(u32) = .init(0);
    var workers: [4]std.Thread = undefined;
    for (&workers) |*worker| worker.* = try std.Thread.spawn(.{}, Churn.run, .{ &arena, &failures });
    for (workers) |worker| worker.join();
    try check(failures.load(.monotonic) == 0 and arena.len == 0, "concurrent runs are disjoint and zeroed");
    std.debug.print("sb0 page arena contract: {d} assertions passed\n", .{assertions});
}
