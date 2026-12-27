//! Memory for one export job, cut from a buffer the caller owns. Pieces are
//! handed out in order and given back only all together or down to a mark.
const std = @import("std");

pub const Error = error{WorkspaceFull};

pub const Storage = struct {
    bytes: []u8,
    used: usize = 0,

    pub fn init(bytes: []u8) Storage {
        return .{ .bytes = bytes };
    }
    pub fn take(s: *Storage, comptime T: type, count: usize) Error![]T {
        const base = @intFromPtr(s.bytes.ptr);
        const start = std.mem.alignForward(usize, base + s.used, @alignOf(T)) - base;
        const size = std.math.mul(usize, count, @sizeOf(T)) catch return error.WorkspaceFull;
        if (start > s.bytes.len or size > s.bytes.len - start) return error.WorkspaceFull;
        s.used = start + size;
        const ptr: [*]T = @ptrCast(@alignCast(s.bytes.ptr + start));
        return ptr[0..count];
    }
    pub fn copy(s: *Storage, text: []const u8) Error![]const u8 {
        const out = try s.take(u8, text.len);
        @memcpy(out, text);
        return out;
    }
    pub fn print(s: *Storage, comptime format: []const u8, args: anytype) Error![]const u8 {
        const out = std.fmt.bufPrint(s.bytes[s.used..], format, args) catch return error.WorkspaceFull;
        s.used += out.len;
        return out;
    }
    /// What is left, to fill directly; `keep` what was used of it.
    pub fn rest(s: *Storage) []u8 {
        return s.bytes[s.used..];
    }
    pub fn keep(s: *Storage, count: usize) []u8 {
        const out = s.bytes[s.used..][0..count];
        s.used += count;
        return out;
    }
    pub fn mark(s: *const Storage) usize {
        return s.used;
    }
    pub fn release(s: *Storage, to: usize) void {
        s.used = to;
    }
};

test "storage: aligned pieces, a visible end, release" {
    var bytes: [64]u8 = undefined;
    var s = Storage.init(&bytes);
    _ = try s.copy("abc");
    const at = s.mark();
    const words = try s.take(u64, 3);
    try std.testing.expect(@intFromPtr(words.ptr) % 8 == 0);
    try std.testing.expectError(error.WorkspaceFull, s.take(u64, 9));
    s.release(at);
    try std.testing.expectEqualStrings("n=5", try s.print("n={d}", .{5}));
    try std.testing.expectError(error.WorkspaceFull, s.take(u64, std.math.maxInt(usize)));
}
