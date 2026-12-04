//! Contiguous caller-owned pages backed by a Linux BPF array. A BPF lookup
//! of an array key reads the same page as the process's MAP_SHARED mapping.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const bpf = linux.BPF;

const mmapable = 1 << 10;
// The first implementation uses 4 KiB pages on x86-64.
pub const page_bytes = 4096;

pub const Region = struct {
    bytes: []align(page_bytes) u8,

    const Info = extern struct {
        map_type: u32 = 0,
        id: u32 = 0,
        key_bytes: u32 = 0,
        value_bytes: u32 = 0,
        entries: u32 = 0,
        flags: u32 = 0,
    };

    /// The caller owns the descriptor. The kernel preallocates the charged
    /// memory when this succeeds. Budget it before requesting the map.
    pub fn create(bytes: usize) !linux.fd_t {
        if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const pages = try pageCount(bytes);
        var attr: bpf.Attr = .{ .map_create = std.mem.zeroes(bpf.MapCreateAttr) };
        attr.map_create.map_type = @intFromEnum(bpf.MapType.array);
        attr.map_create.key_size = @sizeOf(u32);
        attr.map_create.value_size = page_bytes;
        attr.map_create.max_entries = pages;
        attr.map_create.map_flags = mmapable;
        const fd = linux.bpf(.map_create, &attr, @sizeOf(bpf.MapCreateAttr));
        if (linux.errno(fd) != .SUCCESS) return error.MapCreationFailed;
        return @intCast(fd);
    }

    /// Map only a correctly shaped, unmodified backing descriptor.
    /// This mapping owns no descriptor and never frees the caller's file.
    pub fn open(fd: linux.fd_t, bytes: usize) !Region {
        if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const pages = try pageCount(bytes);
        var info: Info = .{};
        var attr: bpf.Attr = .{ .info = .{ .bpf_fd = fd, .info_len = @sizeOf(Info), .info = @intFromPtr(&info) } };
        if (linux.errno(linux.bpf(.obj_get_info_by_fd, &attr, @sizeOf(bpf.InfoAttr))) != .SUCCESS or
            attr.info.info_len < @sizeOf(Info) or info.map_type != @intFromEnum(bpf.MapType.array) or
            info.key_bytes != @sizeOf(u32) or info.value_bytes != page_bytes or info.entries != pages or
            info.flags != mmapable) return error.IncompatibleMap;
        const address = linux.mmap(null, @as(usize, pages) * page_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(address) != .SUCCESS) return error.MapUnavailable;
        const base: [*]align(page_bytes) u8 = @ptrFromInt(address);
        return .{ .bytes = base[0..bytes] };
    }

    pub fn close(self: Region) !void {
        if (linux.errno(linux.munmap(self.bytes.ptr, self.bytes.len)) != .SUCCESS) return error.UnmapFailed;
    }

    /// Validate and convert a borrowed span into an arena-relative address.
    /// The consumer can use division and remainder to find its BPF map page
    /// and in-page offset. A span may cross a page boundary.
    pub fn offsetOf(self: Region, span: []const u8) ?usize {
        const base = @intFromPtr(self.bytes.ptr);
        const start = @intFromPtr(span.ptr);
        if (start < base or start - base > self.bytes.len) return null;
        const offset = start - base;
        if (span.len > self.bytes.len - offset) return null;
        return offset;
    }
};

fn pageCount(bytes: usize) !u32 {
    if (bytes == 0) return error.InvalidSize;
    const pages = std.math.divCeil(usize, bytes, page_bytes) catch return error.InvalidSize;
    return std.math.cast(u32, pages) orelse error.InvalidSize;
}

test "map size rounds once without overflow" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 1), try pageCount(1));
    try testing.expectEqual(@as(u32, 2), try pageCount(page_bytes + 1));
    try testing.expectError(error.InvalidSize, pageCount(0));
    try testing.expectError(error.InvalidSize, pageCount(std.math.maxInt(usize)));
}
