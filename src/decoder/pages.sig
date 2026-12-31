//! What Linux is told of the pages of a mapped file: read these soon, let go
//! of those, hold these. Windows is told in engine.sig, and reads a whole file
//! ahead when it is mapped; here all but `span` does nothing there.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const here = builtin.os.tag == .linux;

/// The system reads no more ahead for one call than the disk takes at once.
const step = 512 << 10;

/// Begins to read them from the disk and does not wait for them.
pub fn soon(bytes: []const u8) void {
    if (comptime !here) return;
    if (bytes.len == 0) return;
    const page = std.heap.pageSize();
    const end = @intFromPtr(bytes.ptr) + bytes.len;
    var at = std.mem.alignBackward(usize, @intFromPtr(bytes.ptr), page);
    while (at < end) : (at += step) _ = linux.madvise(@ptrFromInt(at), @min(step, end - at), linux.MADV.WILLNEED);
}

/// They no longer count as this program's memory; the system keeps them as
/// long as nobody needs the room. Only for pages of a file that is mapped to
/// read: others would lose what stands in them.
pub fn drop(bytes: []const u8) void {
    if (comptime !here) return;
    const s = span(@intFromPtr(bytes.ptr), bytes.len, std.heap.pageSize());
    if (s.len > 0) _ = linux.madvise(@ptrFromInt(s.at), s.len, linux.MADV.DONTNEED);
}

/// Asks that so many bytes more may be held in memory. In a container the
/// bound is often a few megabytes, unless it was started with another.
pub fn allowHeld(bytes: usize) void {
    if (comptime !here) return;
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.MEMLOCK, &limit)) != .SUCCESS) return;
    const want = limit.cur +| bytes +| (64 << 20);
    const more: linux.rlimit = .{ .cur = want, .max = @max(limit.max, want) };
    if (linux.errno(linux.setrlimit(.MEMLOCK, &more)) == .SUCCESS) return;
    // Without the right to raise the bound itself: up to it.
    limit.cur = @min(limit.max, want);
    _ = linux.setrlimit(.MEMLOCK, &limit);
}
/// Reads them and keeps them in memory. False: the system does not let them.
pub fn hold(bytes: []const u8) bool {
    if (comptime !here) return false;
    return bytes.len == 0 or linux.errno(linux.mlock(bytes.ptr, bytes.len)) == .SUCCESS;
}

const Span = struct { at: usize, len: usize };
/// The whole pages among these bytes.
fn span(from: usize, len: usize, page: usize) Span {
    const at = std.mem.alignForward(usize, from, page);
    const end = std.mem.alignBackward(usize, from + len, page);
    return .{ .at = at, .len = end -| at };
}

test "only whole pages are let go" {
    const t = std.testing;
    try t.expectEqual(Span{ .at = 8192, .len = 4096 }, span(4097, 8191, 4096));
    try t.expectEqual(Span{ .at = 4096, .len = 8192 }, span(4096, 8192, 4096));
    try t.expectEqual(@as(usize, 0), span(4097, 4000, 4096).len);
    try t.expectEqual(@as(usize, 0), span(4096, 0, 4096).len);
    // Advice changes nothing of what stands there.
    const S = struct {
        const bytes: [20000]u8 = @splat(7);
    };
    soon(&S.bytes);
    try t.expect(S.bytes[0] == 7 and S.bytes[19999] == 7);
}
