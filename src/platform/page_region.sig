//! One caller-owned OS page reservation. No heap allocator, object allocation,
//! free list or hidden growth: callers define and validate their typed layout.
const std = @import("std");
const builtin = @import("builtin");
const Win = struct {
    extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(?*anyopaque, usize, u32) callconv(.winapi) c_int;
};
const Darwin = struct {
    extern "c" fn mmap(?*anyopaque, usize, c_int, c_int, c_int, i64) ?*anyopaque;
    extern "c" fn munmap(*anyopaque, usize) c_int;
    extern "c" fn madvise(*anyopaque, usize, c_int) c_int;
};
pub const Error = error{ InvalidCapacity, UnsupportedPlatform, MemoryReservationFailed, MemoryReleaseFailed };
pub const Region = struct {
    bytes: []u8 = &.{},

    pub fn view(self: *const Region, comptime T: type, offset: usize, count: usize) Error![]T {
        if (offset > self.bytes.len or count > (self.bytes.len - offset) / @sizeOf(T)) return error.InvalidCapacity;
        const ptr = self.bytes.ptr + offset;
        if (@intFromPtr(ptr) % @alignOf(T) != 0) return error.InvalidCapacity;
        const typed: [*]T = @ptrCast(@alignCast(ptr));
        return typed[0..count];
    }
    pub fn tryClose(self: *Region) Error!void {
        if (self.bytes.len == 0) return;
        if (builtin.os.tag == .windows) {
            if(Win.VirtualFree(self.bytes.ptr, 0, 0x8000)==0) return error.MemoryReleaseFailed;
        } else if (builtin.os.tag == .linux) {
            if(std.os.linux.errno(std.os.linux.munmap(self.bytes.ptr, self.bytes.len))!=.SUCCESS) return error.MemoryReleaseFailed;
        } else if (builtin.os.tag == .macos) {
            if(Darwin.munmap(self.bytes.ptr, self.bytes.len)!=0) return error.MemoryReleaseFailed;
        } else return error.UnsupportedPlatform;
        self.bytes = &.{};
    }
    pub fn close(self:*Region) void { self.tryClose() catch @panic("cannot discard live OS page ownership"); }

    /// Return the whole pages inside [offset, offset + len) to the OS while
    /// keeping the reservation. Their contents become undefined (Linux reads
    /// zeros): callers discard only bytes they will rewrite before reading.
    /// Partial pages at either end are kept. A refused hint changes nothing.
    pub fn discard(self: *const Region, offset: usize, len: usize) Error!void {
        if (offset > self.bytes.len or len > self.bytes.len - offset) return error.InvalidCapacity;
        const page = pageSize();
        if (page == 0) return error.InvalidCapacity;
        const start = (offset + page - 1) / page * page;
        const end = (offset + len) / page * page;
        if (end <= start) return;
        const ptr = self.bytes.ptr + start;
        if (builtin.os.tag == .windows) {
            // MEM_RESET: the pages' contents are no longer of interest.
            if (Win.VirtualAlloc(ptr, end - start, 0x80000, 4) == null) return error.MemoryReleaseFailed;
        } else if (builtin.os.tag == .linux) {
            const rc = std.os.linux.madvise(ptr, end - start, std.os.linux.MADV.DONTNEED);
            if (std.os.linux.errno(rc) != .SUCCESS) return error.MemoryReleaseFailed;
        } else if (builtin.os.tag == .macos) {
            // MADV_FREE (5): reclaimable without a write fault on reuse.
            if (Darwin.madvise(@ptrCast(ptr), end - start, 5) != 0) return error.MemoryReleaseFailed;
        } else return error.UnsupportedPlatform;
    }
};

/// Reads the native page size; this standard-library query does not allocate.
pub fn pageSize() usize { return std.heap.pageSize(); }

pub fn reserve(bytes: usize) Error!Region {
    if (bytes == 0) return error.InvalidCapacity;
    if (builtin.os.tag == .windows) {
        const ptr = Win.VirtualAlloc(null, bytes, 0x3000, 4) orelse return error.MemoryReservationFailed;
        return .{ .bytes = @as([*]u8, @ptrCast(ptr))[0..bytes] };
    } else if (builtin.os.tag == .linux) {
        const rc = std.os.linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.MemoryReservationFailed;
        return .{ .bytes = @as([*]u8, @ptrFromInt(rc))[0..bytes] };
    } else if (builtin.os.tag == .macos) {
        const ptr = Darwin.mmap(null, bytes, 3, 0x1002, -1, 0) orelse return error.MemoryReservationFailed;
        if (@intFromPtr(ptr) == ~@as(usize, 0)) return error.MemoryReservationFailed;
        return .{ .bytes = @as([*]u8, @ptrCast(ptr))[0..bytes] };
    } else return error.UnsupportedPlatform;
}
