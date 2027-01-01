//! The memory of a run: pieces from the operating system up to a limit set at
//! the start, given back all together. No heap.
const std = @import("std");
const builtin = @import("builtin");
const page_region = @import("page_region");

pub const Error = error{NotEnoughMemory};

const small_bytes = 1 << 20;

pub const Memory = struct {
    regions: [2048]page_region.Region = undefined,
    count: usize = 0,
    /// Bytes this run may use in all, and has.
    limit: u64 = std.math.maxInt(u64),
    used: u64 = 0,
    /// Small pieces share regions.
    small: []u8 = &.{},

    /// Zeroed, aligned to 64 bytes.
    pub fn take(m: *Memory, comptime T: type, n: usize) Error![]T {
        if (n == 0) return &.{};
        const bytes = std.math.mul(usize, n, @sizeOf(T)) catch return error.NotEnoughMemory;
        if (bytes > small_bytes / 4) return @as([*]T, @ptrCast(@alignCast((try m.region(bytes)).ptr)))[0..n];
        const whole = std.mem.alignForward(usize, bytes, 64);
        if (m.small.len < whole) m.small = try m.region(small_bytes);
        const out = m.small[0..bytes];
        m.small = m.small[whole..];
        return @as([*]T, @ptrCast(@alignCast(out.ptr)))[0..n];
    }
    fn region(m: *Memory, bytes: usize) Error![]u8 {
        if (m.count == m.regions.len or m.used + bytes > m.limit) return error.NotEnoughMemory;
        m.regions[m.count] = page_region.reserve(bytes) catch return error.NotEnoughMemory;
        m.used += bytes;
        m.count += 1;
        return m.regions[m.count - 1].bytes;
    }
    pub fn close(m: *Memory) void {
        while (m.count > 0) {
            m.count -= 1;
            m.regions[m.count].close();
        }
        m.* = .{ .limit = m.limit };
    }
};

const Win = struct {
    const Status = extern struct { size: u32, load: u32, total: u64, free: u64, total_page: u64, free_page: u64, total_virtual: u64, free_virtual: u64, extended: u64 };
    const Counters = extern struct { size: u32, faults: u32, peak_working: usize, working: usize, a: usize, b: usize, c: usize, d: usize, page_file: usize, peak_page_file: usize };
    extern "kernel32" fn GlobalMemoryStatusEx(*Status) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
    extern "kernel32" fn K32GetProcessMemoryInfo(*anyopaque, *Counters, u32) callconv(.winapi) c_int;
};
/// (mach/vm_statistics.h; pages are counted)
const Mac = struct {
    const Pages = extern struct { free: u32, active: u32, inactive: u32, wired: u32, counters: [9]u64, purgeable: u32, speculative: u32, moved: [4]u64, compressor: u32, throttled: u32, external: u32, internal: u32, uncompressed: u64 };
    extern "c" fn host_statistics64(u32, c_int, *Pages, *u32) c_int;
    extern "c" fn mach_port_deallocate(u32, u32) c_int;
    fn free() ?u64 {
        const host = std.c.mach_host_self();
        defer _ = mach_port_deallocate(std.c.mach_task_self(), host);
        var p: Pages = undefined;
        var n: u32 = @sizeOf(Pages) / 4;
        if (host_statistics64(host, 4, &p, &n) != 0 or n < @sizeOf(Pages) / 4) return null;
        // What files have in memory goes as soon as somebody needs the room.
        return (@as(u64, p.free) + p.purgeable + p.external) * std.heap.pageSize();
    }
};
/// Bytes that programs can still have without moving others out; null when
/// the system does not say.
pub fn free() ?u64 {
    if (comptime builtin.os.tag == .macos) return Mac.free();
    if (builtin.os.tag != .windows) return null;
    var s: Win.Status = undefined;
    s.size = @sizeOf(Win.Status);
    return if (Win.GlobalMemoryStatusEx(&s) == 0) null else @min(s.free, s.free_page);
}
/// The most this process had in memory at one time, mapped files included.
pub fn peak() ?u64 {
    if (comptime builtin.os.tag == .macos) {
        var r: std.c.rusage = undefined;
        // (bytes here, not kilobytes)
        return if (std.c.getrusage(std.c.rusage.SELF, &r) == 0) @intCast(@max(0, r.maxrss)) else null;
    }
    if (builtin.os.tag != .windows) return null;
    var c: Win.Counters = undefined;
    c.size = @sizeOf(Win.Counters);
    return if (Win.K32GetProcessMemoryInfo(Win.GetCurrentProcess(), &c, c.size) == 0) null else c.peak_working;
}

test "memory: what the system says" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return error.SkipZigTest;
    try std.testing.expect(free().? > 1 << 20 and peak().? > 1 << 20);
}
test "memory: pieces, a limit" {
    const S = struct {
        var m: Memory = .{ .limit = 8 << 20 };
    };
    defer S.m.close();
    const a = try S.m.take(f32, 3);
    const b = try S.m.take(u64, 5);
    try std.testing.expect(a[2] == 0 and b[4] == 0 and @intFromPtr(b.ptr) % 64 == 0);
    _ = try S.m.take(u8, 6 << 20);
    try std.testing.expectError(error.NotEnoughMemory, S.m.take(u8, 6 << 20));
}
