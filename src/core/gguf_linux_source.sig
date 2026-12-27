//! Read-only Linux GGUF mapping. The OS owns all storage.
const std = @import("std");
const linux = std.os.linux;
const gguf = @import("gguf");

/// Advise page-aligned interior pages of a mapped tensor about random access.
pub fn adviseRandom(bytes: []const u8) bool {
    const page = 4096;
    const address = @intFromPtr(bytes.ptr);
    const start = std.mem.alignForward(usize, address, page);
    const end = std.mem.alignBackward(usize, address + bytes.len, page);
    if (start >= end) return true;
    return linux.madvise(@ptrFromInt(start), end - start, linux.MADV.RANDOM) == 0;
}

pub const Mapping = struct {
    bytes: []align(4096) const u8,
    fd: linux.fd_t,

    pub fn open(path: [*:0]const u8) !Mapping {
        const fd: isize = @bitCast(linux.open(path, .{ .ACCMODE = .RDONLY }, 0));
        if (fd < 0) return error.OpenFailed;
        errdefer _ = linux.close(@intCast(fd));
        const end: isize = @bitCast(linux.lseek(@intCast(fd), 0, linux.SEEK.END));
        if (end <= 0) return error.EmptyModel;
        const ptr: isize = @bitCast(linux.mmap(null, @intCast(end), .{ .READ = true }, .{ .TYPE = .PRIVATE }, @intCast(fd), 0));
        if (ptr < 0) return error.MapFailed;
        const base: [*]align(4096) const u8 = @ptrFromInt(@as(usize, @intCast(ptr)));
        return .{ .bytes = base[0..@intCast(end)], .fd = @intCast(fd) };
    }

    pub fn close(self: Mapping) void {
        _ = linux.munmap(@constCast(self.bytes.ptr), self.bytes.len);
        _ = linux.close(self.fd);
    }

    pub fn source(self: *const Mapping) gguf.Source {
        return .{ .context = self, .size = self.bytes.len, .read_at = readAt, .map_at = mapAt };
    }

    /// Borrow this mapping's descriptor for caller-buffered reads.
    pub fn preadSource(self: *const Mapping) gguf.Source {
        return .{ .context = self, .size = self.bytes.len, .read_at = preadAt };
    }

    fn readAt(ctx: *const anyopaque, offset: u64, output: []u8) bool {
        const self: *const Mapping = @ptrCast(@alignCast(ctx));
        if (output.len < 64 << 10) {
            @memcpy(output, self.bytes[@intCast(offset)..][0..output.len]);
            return true;
        }
        // WSL can batch a large read on a Windows-backed mount instead of
        // servicing a page fault for each uncached page in a bulk tensor.
        return preadAt(ctx, offset, output);
    }

    fn preadAt(ctx: *const anyopaque, offset: u64, output: []u8) bool {
        const self: *const Mapping = @ptrCast(@alignCast(ctx));
        const min_retry_bytes = 64 << 10;
        var limit = output.len;
        var written: usize = 0;
        while (written < output.len) {
            const chunk = @min(output.len - written, limit);
            const result: isize = @bitCast(linux.pread(self.fd, output[written..].ptr, chunk, @intCast(offset + written)));
            if (result == -@as(isize, @intFromEnum(linux.E.INTR))) continue;
            // Windows-backed WSL mounts can exhaust read buffers during a
            // large pread. Retry that range in smaller caller-owned slices.
            if (result == -@as(isize, @intFromEnum(linux.E.NOMEM)) and chunk > min_retry_bytes) {
                limit = @max(chunk / 2, min_retry_bytes);
                continue;
            }
            if (result <= 0) return false;
            written += @intCast(result);
        }
        return true;
    }

    fn mapAt(ctx: *const anyopaque, offset: u64, length: usize, alignment: usize) ?[*]const u8 {
        const self: *const Mapping = @ptrCast(@alignCast(ctx));
        const span = self.bytes[@intCast(offset)..][0..length];
        if (@intFromPtr(span.ptr) & (alignment - 1) != 0) return null;
        return span.ptr;
    }
};

