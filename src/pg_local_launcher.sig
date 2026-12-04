//! Privileged launcher for the experimental host-local PostgreSQL path.
//! Open the scoped attachment before either endpoint creates its sockets.
const std = @import("std");
const linux = std.os.linux;
const bpf = linux.BPF;
const socket = @import("platform/bpf_socket_context.sig");
const Region = @import("platform/bpf_mapped_region_linux.sig").Region;
const Flows = @import("platform/tcp_local_flow.sig").Registry;

const Integer = extern struct { name: u32, info: u32 = 1 << 24, size: u32, bits: u32 };
const Member = extern struct { name: u32, type_id: u32 = 2, bit_offset: u32 };
const Types = extern struct {
    magic: u16 = 0xeb9f,
    version: u8 = 1,
    flags: u8 = 0,
    header_bytes: u32 = 24,
    type_offset: u32 = 0,
    type_bytes: u32 = 68,
    string_offset: u32 = 68,
    string_bytes: u32 = 27,
    key: Integer = .{ .name = 1, .size = 4, .bits = 32 },
    scalar: Integer = .{ .name = 5, .size = 8, .bits = 64 },
    name: u32 = 9,
    info: u32 = (4 << 24) | 2,
    size: u32 = @sizeOf(socket.Identity),
    own: Member = .{ .name = 18, .bit_offset = 0 },
    peer: Member = .{ .name = 22, .bit_offset = 64 },
    strings: [27]u8 = "\x00u32\x00u64\x00Identity\x00own\x00peer\x00".*,
};

fn checked(result: usize) !linux.fd_t {
    if (linux.errno(result) != .SUCCESS) return error.KernelResourceUnavailable;
    return @intCast(result);
}

fn socketStorage() !linux.fd_t {
    const types: Types = .{};
    var attrs: bpf.Attr = .{ .btf_load = std.mem.zeroes(bpf.BtfLoadAttr) };
    attrs.btf_load.btf = @intFromPtr(&types);
    attrs.btf_load.btf_size = @offsetOf(Types, "strings") + types.strings.len;
    const btf_fd = try checked(linux.bpf(.btf_load, &attrs, @sizeOf(bpf.BtfLoadAttr)));
    defer _ = linux.close(btf_fd);
    var map: bpf.Attr = .{ .map_create = std.mem.zeroes(bpf.MapCreateAttr) };
    map.map_create.map_type = @intFromEnum(bpf.MapType.sk_storage);
    map.map_create.key_size = @sizeOf(u32);
    map.map_create.value_size = @sizeOf(socket.Identity);
    map.map_create.map_flags = 1; // The kernel requires BPF_F_NO_PREALLOC here.
    map.map_create.btf_fd = @intCast(btf_fd);
    map.map_create.btf_key_type_id = 1;
    map.map_create.bpf_value_type_id = 3;
    return checked(linux.bpf(.map_create, &map, @sizeOf(bpf.MapCreateAttr)));
}

fn namespace() !u64 {
    const fd = try checked(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(fd);
    var cookie: u64 = 0;
    var length: linux.socklen_t = @sizeOf(u64);
    _ = try checked(linux.getsockopt(fd, linux.SOL.SOCKET, 71, @ptrCast(&cookie), &length));
    if (length != @sizeOf(u64) or cookie == 0) return error.NamespaceUnavailable;
    return cookie;
}

const Bindings = struct {
    sockets: linux.fd_t,
    flows: linux.fd_t,
    storage: linux.fd_t,
    arena: linux.fd_t,
    service: u16,
    namespace: u64,
    stage: linux.fd_t,
    scratch: linux.fd_t,
};

fn instructions(comptime name: []const u8, bindings: Bindings) [@embedFile(name).len / 8]bpf.Insn {
    const image = @embedFile(name);
    var program: [image.len / 8]bpf.Insn = undefined;
    @memcpy(std.mem.asBytes(&program), image);
    var i: usize = 0;
    while (i + 1 < program.len) : (i += 1) {
        if (program[i].code != (bpf.LD | bpf.DW | bpf.IMM)) continue;
        const operand = @as(u64, @as(u32, @bitCast(program[i].imm))) |
            (@as(u64, @as(u32, @bitCast(program[i + 1].imm))) << 32);
        inline for ([_]socket.Resource{ .sockets, .flows, .storage, .arena, .service, .namespace, .stage, .scratch }) |kind| {
            if (operand == kind.operand()) {
                const value: u64 = @intCast(@field(bindings, @tagName(kind)));
                program[i].imm = @bitCast(@as(u32, @truncate(value)));
                program[i + 1].imm = @bitCast(@as(u32, @truncate(value >> 32)));
                if (kind != .service and kind != .namespace) program[i].src = 1; // BPF_PSEUDO_MAP_FD
            }
        }
        i += 1;
    }
    return program;
}

fn attach(sockets: linux.fd_t, program: linux.fd_t, operation: bpf.Cmd) !void {
    var attr: bpf.Attr = .{ .prog_attach = .{
        .target_fd = sockets,
        .attach_bpf_fd = program,
        .attach_type = @intFromEnum(bpf.AttachType.sk_msg_verdict),
        .attach_flags = 0,
        .replace_bpf_fd = 0,
    } };
    _ = try checked(linux.bpf(operation, &attr, @sizeOf(bpf.ProgAttachAttr)));
}

fn transfer(arena: linux.fd_t, flows: linux.fd_t) !void {
    const marker = "ready\n";
    const iov: [1]std.posix.iovec_const = .{.{ .base = marker, .len = marker.len }};
    const Rights = extern struct { header: linux.cmsghdr, fds: [2]linux.fd_t };
    const rights: Rights = .{
        .header = .{ .len = @sizeOf(Rights), .level = linux.SOL.SOCKET, .type = 1 },
        .fds = .{ arena, flows },
    };
    const packet: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &rights, .controllen = @sizeOf(Rights), .flags = 0 };
    if (linux.sendmsg(1, &packet, 0) != marker.len) return error.DescriptorTransferFailed;
}

var verifier: [1024 * 1024]u8 = @splat(0);

fn load(comptime name: []const u8, kind: bpf.ProgType, bindings: Bindings, flags: u32) !linux.fd_t {
    const program = instructions(name, bindings);
    var log: bpf.Log = .{ .level = 1, .buf = &verifier };
    return bpf.prog_load(kind, &program, &log, "GPL", 0, flags) catch |err| {
        _ = linux.write(2, name ++ "\n", name.len + 1);
        _ = linux.write(2, &verifier, std.mem.indexOfScalar(u8, &verifier, 0) orelse verifier.len);
        return err;
    };
}

pub fn main(init: std.process.Init.Minimal) !void {
    const args = init.args.vector;
    if (args.len != 4) return error.ExpectedCgroupPortAndArenaBytes;
    const port = try std.fmt.parseInt(u16, std.mem.span(args[2]), 10);
    if (port == 0) return error.InvalidPort;
    const bytes = try std.fmt.parseInt(usize, std.mem.span(args[3]), 10);
    const cgroup = try checked(linux.openat(linux.AT.FDCWD, args[1], .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0));
    defer _ = linux.close(cgroup);
    const arena = try Region.create(bytes);
    defer _ = linux.close(arena);
    const flows = try Flows.create();
    defer _ = linux.close(flows);
    const storage = try socketStorage();
    defer _ = linux.close(storage);
    const sockets = try bpf.map_create(.sockhash, 8, 4, 2 * @import("platform/tcp_local_flow.sig").port_count);
    defer _ = linux.close(sockets);
    const stage = try bpf.map_create(.prog_array, 4, 4, 3);
    defer _ = linux.close(stage);
    const scratch = try bpf.map_create(.percpu_array, 4, @sizeOf(@import("db/pg_local_key.sig").KernelRead), 1);
    defer _ = linux.close(scratch);
    const bindings: Bindings = .{
        .sockets = sockets, .flows = flows, .storage = storage, .arena = arena, .service = port,
        .namespace = try namespace(), .stage = stage, .scratch = scratch,
    };
    const ops = try load("pg_local_sock_ops.bin", .sock_ops, bindings, 0);
    defer _ = linux.close(ops);
    const execution = try load("pg_local_execution.bin", .sk_msg, bindings, 2);
    defer _ = linux.close(execution);
    try bpf.map_update_elem(stage, std.mem.asBytes(&@as(u32, 0)), std.mem.asBytes(&execution), 0);
    const copy = try load("pg_local_text.bin", .sk_msg, bindings, 2);
    defer _ = linux.close(copy);
    try bpf.map_update_elem(stage, std.mem.asBytes(&@as(u32, 1)), std.mem.asBytes(&copy), 0);
    const transmission = try load("pg_local_transmission.bin", .sk_msg, bindings, 2);
    defer _ = linux.close(transmission);
    try bpf.map_update_elem(stage, std.mem.asBytes(&@as(u32, 2)), std.mem.asBytes(&transmission), 0);
    const verdict = try load("pg_local_message.bin", .sk_msg, bindings, 2); // BPF_F_ANY_ALIGNMENT on x86-64
    defer _ = linux.close(verdict);
    try attach(sockets, verdict, .prog_attach);
    defer attach(sockets, verdict, .prog_detach) catch {};
    var attrs: bpf.Attr = .{ .link_create = .{
        .prog_fd = ops, .target_fd = cgroup, .attach_type = @intFromEnum(bpf.AttachType.cgroup_sock_ops), .flags = 0,
    } };
    const link = try checked(linux.bpf(.link_create, &attrs, @sizeOf(bpf.LinkCreateAttr)));
    defer _ = linux.close(link);
    try transfer(arena, flows);
    var unused: [1]u8 = undefined;
    while (true) {
        const count = linux.read(0, &unused, unused.len);
        switch (linux.errno(count)) {
            .SUCCESS => if (count == 0) return,
            .INTR => continue,
            else => return error.ControlPipeFailed,
        }
    }
}
