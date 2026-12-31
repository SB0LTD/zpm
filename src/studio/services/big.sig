//! Memory for large buffers that most runs never need: asked for at the first
//! use, then kept until the program ends. A `Big` in a state costs one
//! pointer until then. The size is fixed and known; nothing is allocated twice.
const std = @import("std");
const on_windows = @import("builtin").os.tag == .windows;

/// Told how many megabytes there were none of; it ends the program. An app
/// with a window sets one that says so to its user.
pub var short: *const fn (megabytes: usize) noreturn = plain;

fn plain(megabytes: usize) noreturn {
    std.debug.panic("no memory for {d} MB", .{megabytes});
}

/// `.{}` and all zero are empty. The `T` is zero at first. For any thread.
pub fn Big(comptime T: type) type {
    return struct {
        at: std.atomic.Value(?*T) = .init(null),

        pub fn get(b: *@This()) *T {
            if (b.at.load(.acquire)) |p| return p;
            const p: *T = if (on_windows)
                @ptrCast(@alignCast(VirtualAlloc(null, @sizeOf(T), 0x3000, 4) orelse short(@sizeOf(T) >> 20)))
            else
                @ptrCast((mapped(@sizeOf(T)) orelse short(@sizeOf(T) >> 20)).ptr);
            const other = b.at.cmpxchgStrong(null, p, .acq_rel, .acquire) orelse return p;
            if (on_windows) _ = VirtualFree(p, 0, 0x8000) else std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(p)))[0..@sizeOf(T)]);
            return other.?;
        }
        /// Without asking for memory: null when it was never used.
        pub fn there(b: *const @This()) ?*T {
            return b.at.load(.acquire);
        }
    };
}
/// Linux: pages that are taken as they are touched, and zero until then.
fn mapped(size: usize) ?[]align(std.heap.page_size_min) u8 {
    return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch null;
}
extern "kernel32" fn VirtualAlloc(at: ?*anyopaque, size: usize, kind: u32, protect: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn VirtualFree(at: *anyopaque, size: usize, kind: u32) callconv(.winapi) i32;

test "a big part comes at its first use and stays" {
    const S = struct {
        var big: Big([5 << 20]u8) = .{};
    };
    try std.testing.expect(@sizeOf(@TypeOf(S.big)) == 8 and S.big.there() == null);
    S.big.get()[9] = 3;
    try std.testing.expectEqual(3, S.big.get()[9]);
    try std.testing.expectEqual(0, S.big.there().?[(5 << 20) - 1]);
}
