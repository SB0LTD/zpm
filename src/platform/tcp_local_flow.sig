//! Shared control for authenticated, same-host PostgreSQL socket generations.
//! The kernel tracks delivery order. The reactor owns admission and drains
//! the regular reply before publishing an eligible request.
const std = @import("std");
const linux = std.os.linux;
const Cursor = @import("tcp_local_stream_cursor.sig").Cursor;

pub const port_count = 1 << 16;
pub const Flow = extern struct {
    cursor: Cursor = .{},
    client: u64 = 0,
    backend: u64 = 0,
    client_snd: u32 = 0,
    client_rcv: u32 = 0,
    approved_client: u64 = 0,
    approved_backend: u64 = 0,
    plan_offset: u64 = 0,
    ordered_backend: u64 = 0,
    direct: u64 = 0,

    pub fn admit(self: *Flow, backend: u64, consumed: u64, offset: u64, previous: *u64) bool {
        if (backend == 0 or consumed <= previous.* or consumed >= std.math.maxInt(u64) / 2 or
            self.cursor.observe() != consumed * 2) return false;
        const client = @atomicLoad(u64, &self.client, .acquire);
        if (client == 0 or @atomicLoad(u64, &self.backend, .acquire) != backend or
            @atomicLoad(u64, &self.ordered_backend, .acquire) != backend) return false;
        @atomicStore(u64, &self.plan_offset, offset, .monotonic);
        @atomicStore(u64, &self.approved_client, client, .monotonic);
        @atomicStore(u64, &self.approved_backend, backend, .release);
        return self.cursor.activate(consumed, previous);
    }
};

pub const Registry = struct {
    entries: *[port_count]Flow,

    const map_bytes = port_count * @sizeOf(Flow);
    const mmapable = 1 << 10;
    const Info = extern struct { kind: u32, id: u32, key: u32, value: u32, entries: u32, flags: u32 };

    pub fn create() !i32 {
        const bpf = linux.BPF;
        var attr: bpf.Attr = .{ .map_create = std.mem.zeroes(bpf.MapCreateAttr) };
        attr.map_create.map_type = @intFromEnum(bpf.MapType.array);
        attr.map_create.key_size = 4;
        attr.map_create.value_size = @sizeOf(Flow);
        attr.map_create.max_entries = port_count;
        attr.map_create.map_flags = mmapable;
        const fd = linux.bpf(.map_create, &attr, @sizeOf(bpf.MapCreateAttr));
        if (linux.errno(fd) != .SUCCESS) return error.FlowMapCreateFailed;
        return @intCast(fd);
    }

    pub fn open(fd: i32) !Registry {
        const bpf = linux.BPF;
        var info: Info = std.mem.zeroes(Info);
        var attr: bpf.Attr = .{ .info = .{ .bpf_fd = fd, .info_len = @sizeOf(Info), .info = @intFromPtr(&info) } };
        if (linux.errno(linux.bpf(.obj_get_info_by_fd, &attr, @sizeOf(bpf.InfoAttr))) != .SUCCESS or
            attr.info.info_len < @sizeOf(Info) or info.kind != @intFromEnum(bpf.MapType.array) or
            info.key != 4 or info.value != @sizeOf(Flow) or info.entries != port_count or info.flags != mmapable)
            return error.FlowMapInvalid;
        const address = linux.mmap(null, map_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(address) != .SUCCESS) return error.FlowMapUnavailable;
        return .{ .entries = @ptrFromInt(address) };
    }

    pub fn close(self: Registry) void {
        _ = linux.munmap(@ptrCast(self.entries), map_bytes);
    }
};

test "only the exact live ordered socket can admit the drained exchange" {
    const testing = std.testing;
    var flow: Flow = .{ .backend = 23, .client = 51 };
    var previous: u64 = 0;
    flow.cursor.forward(47);
    try testing.expect(!flow.admit(23, 47, 4096, &previous));
    flow.ordered_backend = 23;
    try testing.expect(!flow.admit(24, 47, 4096, &previous));
    try testing.expect(!flow.admit(23, 46, 4096, &previous));
    try testing.expect(flow.admit(23, 47, 4096, &previous));
    try testing.expectEqual(@as(u64, 51), flow.approved_client);
    try testing.expectEqual(@as(u64, 23), flow.approved_backend);
    flow.cursor.forward(5);
    try testing.expect(!flow.admit(23, 47, 8192, &previous));
    try testing.expect(flow.admit(23, 52, 8192, &previous));
}
