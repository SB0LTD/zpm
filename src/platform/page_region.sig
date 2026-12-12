//! One caller-owned OS page reservation. No heap allocator, object allocation,
//! free list or hidden growth: callers define and validate their typed layout.
//! Native SB0 maps a kernel memory object (memobj_create + memobj_map; Galaxy
//! serves them from the process heap the BHB names). A kernel without memory
//! objects leaves only an optional static page arena in .bss
//! (sb0/page_arena.sig), sized by the root's `sb0_page_arena_bytes` (default
//! 0: none, since .bss counts against the SB0X image size cap).
const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
const is_sb0 = builtin.os.tag == .sb0;
const Sb0Pages = if (is_sb0) struct {
    const sys = @import("sb0_sys");
    const arenas = @import("sb0/page_arena.sig");
    pub const arena_bytes: usize = if (@hasDecl(root, "sb0_page_arena_bytes")) root.sb0_page_arena_bytes else 0;
    // Zero-initialized: SB0X places it in .bss (an `undefined` array would be
    // file-backed and grow the image by its full size).
    var storage: [arena_bytes]u8 align(arenas.page_bytes) = @splat(0);
    var arena: arenas.PageArena(256) = .{ .base = &storage, .pages = arena_bytes / arenas.page_bytes };

    fn reserve(bytes: usize) Error!Region {
        const rounded = std.mem.alignForward(usize, bytes, arenas.page_bytes);
        if (sys.mapAnonymous(rounded)) |ptr| return .{ .bytes = ptr[0..bytes] };
        const run = arena.reserve(bytes) orelse return error.MemoryReservationFailed;
        return .{ .bytes = run };
    }
    fn release(bytes: []u8) Error!void {
        if (arena.owns(bytes.ptr)) {
            if (!arena.release(bytes.ptr)) return error.MemoryReleaseFailed;
            return;
        }
        if (!sys.unmap(bytes.ptr, std.mem.alignForward(usize, bytes.len, arenas.page_bytes))) return error.MemoryReleaseFailed;
    }
} else struct {};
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
        } else if (is_sb0) {
            try Sb0Pages.release(self.bytes);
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
        } else if (is_sb0) {
            // No discard operation: a refused hint keeps the pages as they are.
        } else return error.UnsupportedPlatform;
    }
};

/// Whether residentBytes and minorFaults answer here (Linux). Elsewhere a
/// caller that charges only part of a region cannot measure the rest and
/// must charge all of it.
pub const resident_tracking = builtin.os.tag == .linux;

/// Bytes of [offset, offset + len) of `region` backed by memory now, in
/// whole pages (a partial page at either end counts whole). `vec` is the
/// caller's scratch, one byte per page of a chunk; any length of at least
/// one byte works, longer means fewer system calls. Null where
/// resident_tracking is false or the kernel refuses.
pub fn residentBytes(region: *const Region, offset: usize, len: usize, vec: []u8) ?usize {
    if (comptime !resident_tracking) return null;
    if (offset > region.bytes.len or len > region.bytes.len - offset or vec.len == 0) return null;
    const page = pageSize();
    if (page == 0) return null;
    var start = offset / page * page;
    const end = std.mem.alignForward(usize, offset + len, page);
    var pages_resident: usize = 0;
    while (start < end) {
        const count = @min(vec.len, (end - start) / page);
        const rc = std.os.linux.mincore(region.bytes.ptr + start, count * page, vec.ptr);
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        for (vec[0..count]) |state| pages_resident += state & 1;
        start += count * page;
    }
    return pages_resident * page;
}

pub const FaultScope = enum { thread, process };

/// Minor page faults so far of the calling thread or the whole process: a
/// page of an anonymous region becomes resident only through one, so no
/// new faults means no new resident pages. One fault may map up to
/// huge_page_bytes (transparent huge pages). Null where resident_tracking
/// is false.
pub fn minorFaults(scope: FaultScope) ?u64 {
    if (comptime !resident_tracking) return null;
    var usage: std.os.linux.rusage = undefined;
    const who: i32 = switch (scope) { .thread => std.os.linux.rusage.THREAD, .process => std.os.linux.rusage.SELF };
    if (std.os.linux.errno(std.os.linux.getrusage(who, &usage)) != .SUCCESS) return null;
    return @intCast(@max(usage.minflt, 0));
}

/// Reads the native page size; this standard-library query does not allocate.
pub fn pageSize() usize { return if (is_sb0) 4096 else std.heap.pageSize(); }

/// Transparent huge pages for large, fully committed regions (Linux).
/// A process may turn them off before it reserves (the application's
/// opt-out); other platforms have no unprivileged equivalent and ignore it.
pub var transparent_huge_pages: bool = true;
/// Regions at least this large (and fully charged, see Hint) are aligned to
/// huge_page_bytes and advised MADV_HUGEPAGE.
pub const huge_region_threshold: usize = 64 * 1024 * 1024;
pub const huge_page_bytes: usize = 2 * 1024 * 1024;

pub const Hint = enum {
    /// Native pages only.
    default,
    /// The caller's charge covers the whole reservation (resident memory can
    /// reach it without exceeding the budget), so huge pages may back it.
    committed,
};

/// Whether reserveFor(bytes, .committed) asks for huge pages here.
pub fn hugeEligible(bytes: usize) bool {
    return builtin.os.tag == .linux and transparent_huge_pages and bytes >= huge_region_threshold;
}

pub fn reserve(bytes: usize) Error!Region {
    return reserveFor(bytes, .default);
}

pub const bpf_mapping_supported = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64;

/// Borrow the BPF map descriptor and own only this virtual mapping.
pub fn mapBpf(fd: i32, bytes: usize) Error!Region {
    if (comptime !bpf_mapping_supported) return error.UnsupportedPlatform;
    const native = @import("bpf_mapped_region_linux.sig");
    if (pageSize() != native.page_bytes) return error.UnsupportedPlatform;
    const mapped = native.Region.open(fd, bytes) catch return error.MemoryReservationFailed;
    return .{ .bytes = mapped.bytes };
}

/// Like reserve. A .committed region of at least huge_region_threshold bytes
/// on Linux starts on a huge_page_bytes boundary and is advised
/// MADV_HUGEPAGE, so the kernel can back it with 2 MiB pages under the
/// distribution default THP mode `madvise` (no privilege needed): random
/// point reads over a multi-gigabyte store then miss the TLB far less. The
/// alignment slack is unmapped again at once; the region keeps exactly
/// `bytes` of address space and never more resident memory than that.
pub fn reserveFor(bytes: usize, hint: Hint) Error!Region {
    if (bytes == 0) return error.InvalidCapacity;
    if (builtin.os.tag == .linux and hint == .committed and hugeEligible(bytes)) return reserveHuge(bytes);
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
    } else if (is_sb0) {
        return Sb0Pages.reserve(bytes);
    } else return error.UnsupportedPlatform;
}

fn reserveHuge(bytes: usize) Error!Region {
    const linux = std.os.linux;
    const page = pageSize();
    const length = std.mem.alignForward(usize, bytes, page);
    const span = @addWithOverflow(length, huge_page_bytes);
    if (span[1] != 0) return error.InvalidCapacity;
    const rc = linux.mmap(null, span[0], .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(rc) != .SUCCESS) return error.MemoryReservationFailed;
    const start = std.mem.alignForward(usize, rc, huge_page_bytes);
    // Return the unaligned head and the tail beyond the region at once.
    if (start != rc) _ = linux.munmap(@ptrFromInt(rc), start - rc);
    const end = start + length;
    if (rc + span[0] != end) _ = linux.munmap(@ptrFromInt(end), rc + span[0] - end);
    // A kernel without THP refuses the hint: the region stays usable.
    _ = linux.madvise(@ptrFromInt(start), length, linux.MADV.HUGEPAGE);
    return .{ .bytes = @as([*]u8, @ptrFromInt(start))[0..bytes] };
}
