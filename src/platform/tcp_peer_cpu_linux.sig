//! Read-only sender-CPU hints from the scoped same-host socket shortcut.
const std = @import("std");
const linux = std.os.linux;
const bpf = linux.BPF;
const entries = 1 << 16;
const bytes = entries * @sizeOf(u64);
const mmapable = 1 << 10;

pub const PeerCpus = struct {
    data: *const [entries]u64,

    pub fn create() !linux.fd_t {
        var request: bpf.Attr = .{ .map_create = std.mem.zeroes(bpf.MapCreateAttr) };
        request.map_create.map_type = @intFromEnum(bpf.MapType.array);
        request.map_create.key_size = @sizeOf(u32);
        request.map_create.value_size = @sizeOf(u64);
        request.map_create.max_entries = entries;
        request.map_create.map_flags = mmapable;
        const fd = linux.bpf(.map_create, &request, @sizeOf(bpf.MapCreateAttr));
        if (linux.errno(fd) != .SUCCESS) return error.PeerCpuMapCreationFailed;
        return @intCast(fd);
    }

    pub fn open(fd: linux.fd_t) !PeerCpus {
        const Info = extern struct {
            map_type: u32 = 0, id: u32 = 0, key_size: u32 = 0,
            value_size: u32 = 0, max_entries: u32 = 0, flags: u32 = 0,
        };
        if (fd <= 2) return error.InvalidPeerCpuMap;
        var info: Info = .{};
        var request: bpf.Attr = .{ .info = .{ .bpf_fd = fd, .info_len = @sizeOf(Info), .info = @intFromPtr(&info) } };
        if (linux.errno(linux.bpf(.obj_get_info_by_fd, &request, @sizeOf(bpf.InfoAttr))) != .SUCCESS or
            request.info.info_len < @sizeOf(Info) or info.map_type != @intFromEnum(bpf.MapType.array) or
            info.key_size != @sizeOf(u32) or info.value_size != @sizeOf(u64) or info.max_entries != entries or
            info.flags & mmapable == 0) return error.InvalidPeerCpuMap;
        const address = linux.mmap(null, bytes, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(address) != .SUCCESS) return error.InvalidPeerCpuMap;
        return .{ .data = @ptrFromInt(address) };
    }

    pub fn close(self: PeerCpus) void {
        _ = linux.munmap(@ptrCast(self.data), bytes);
    }

    pub fn mostRecent(self: PeerCpus, peer_port: u16) ?usize {
        const sample = @atomicLoad(u64, &self.data[peer_port], .acquire);
        return if (sample == 0) null else std.math.cast(usize, sample - 1);
    }
};
