//! Experimental single-owner TCP listener over a dedicated AF_XDP interface.
//! The interface address and directly connected Ethernet peer are assigned
//! by the caller. This backend owns packet delivery and uses ZPM's TCP state
//! machine for stream ordering and timers.
const std = @import("std");
const linux = std.os.linux;
const bpf = linux.BPF;
const tcp = @import("net_tcp");
const ipv4 = @import("net_ipv4");
const xdp = @import("xdp_queue");
const kernel = @import("tcp_kernel");

pub const Socket = kernel.Socket;
pub const invalid_socket = kernel.invalid_socket;
pub const WaitDescriptor = kernel.WaitDescriptor;
pub const Error = kernel.Error;
pub const max_clients = kernel.max_clients;
const Queue = xdp.Queue(256);
const ethernet_size = 14;
const max_batch = 32;
const timer_interval_us = 1000;

const Configuration = struct {
    ifindex: u32,
    address: [4]u8,
    mac: [6]u8,
    peer_mac: [6]u8,
    mode: xdp.Mode,
    connection_slots: usize,
};

var config: ?Configuration = null;
var queue: ?Queue = null;
var link: linux.fd_t = -1;
var memory: [Queue.memory_bytes]u8 align(std.heap.page_size_min) = undefined;
var connection_slots: [tcp.MAX_CONNECTIONS]tcp.Connection = undefined;
var receive_windows: [tcp.BIG_WINDOWS][tcp.RECV_BUF_SIZE]u8 = undefined;
var send_windows: [tcp.BIG_SENDS][tcp.BIG_SEND_SIZE]u8 = undefined;
var worker_state: tcp.WorkerState = undefined;
var listener: Socket = invalid_socket;
var accepted: ?u8 = null;
var next_tick: u64 = 0;
var output: [ipv4.MAX_PACKET_SIZE]u8 = undefined;
var emit_error = false;

fn parseOctets(comptime length: usize, value: []const u8, separator: u8, base: u8) ![length]u8 {
    var parts = std.mem.splitScalar(u8, value, separator);
    var bytes: [length]u8 = undefined;
    for (&bytes) |*byte| byte.* = try std.fmt.parseInt(u8, parts.next() orelse return error.InvalidXdpLink, base);
    if (parts.next() != null) return error.InvalidXdpLink;
    return bytes;
}

/// Dedicated interface index, IPv4 address, local MAC, peer MAC, mode.
pub fn configureLink(value: []const u8, slots: usize) ![4]u8 {
    var parts = std.mem.splitScalar(u8, value, ',');
    const selected: Configuration = .{
        .ifindex = try std.fmt.parseInt(u32, parts.next() orelse return error.InvalidXdpLink, 10),
        .address = try parseOctets(4, parts.next() orelse return error.InvalidXdpLink, '.', 10),
        .mac = try parseOctets(6, parts.next() orelse return error.InvalidXdpLink, ':', 16),
        .peer_mac = try parseOctets(6, parts.next() orelse return error.InvalidXdpLink, ':', 16),
        .mode = std.meta.stringToEnum(xdp.Mode, parts.next() orelse return error.InvalidXdpLink) orelse
            return error.InvalidXdpLink,
        .connection_slots = slots,
    };
    if (parts.next() != null or selected.ifindex == 0 or ipv4.isZero(selected.address) or
        selected.mac[0] & 1 != 0 or selected.peer_mac[0] & 1 != 0 or
        slots < 2 or slots > connection_slots.len) return error.InvalidXdpLink;
    config = selected;
    return selected.address;
}

fn attach(q: *const Queue, c: Configuration) !linux.fd_t {
    const sockets = try bpf.map_create(.xskmap, 4, 4, 1);
    defer _ = linux.close(sockets);
    const index: u32 = 0;
    try bpf.map_update_elem(sockets, std.mem.asBytes(&index), std.mem.asBytes(&q.fd), 0);
    // Pass other EtherTypes to the kernel. The dedicated IPv4 interface is
    // reserved for this stack. The queue fallback is XDP_PASS as well.
    const Insn = bpf.Insn;
    const eth_ipv4 = std.mem.nativeToBig(u16, 0x0800);
    const code = [_]Insn{
        Insn.ldx(.word, .r2, .r1, 0),
        Insn.ldx(.word, .r3, .r1, 4),
        Insn.mov(.r4, .r2),
        Insn.add(.r4, ethernet_size),
        Insn.jgt(.r4, .r3, 8),
        Insn.ldx(.half_word, .r0, .r2, 12),
        Insn.jne(.r0, @as(i32, eth_ipv4), 6),
        Insn.ldx(.word, .r2, .r1, 16),
        Insn.ld_map_fd1(.r1, sockets),
        Insn.ld_map_fd2(sockets),
        Insn.mov(.r3, 2),
        Insn.call(.redirect_map),
        Insn.exit(),
        Insn.mov(.r0, 2),
        Insn.exit(),
    };
    var verifier: [8192]u8 = @splat(0);
    var log: bpf.Log = .{ .level = 1, .buf = &verifier };
    const program = bpf.prog_load(.xdp, &code, &log, "GPL", 0, @intFromEnum(bpf.AttachType.xdp)) catch |err| {
        _ = linux.write(2, &verifier, std.mem.indexOfScalar(u8, &verifier, 0) orelse verifier.len);
        return err;
    };
    defer _ = linux.close(program);
    var request: bpf.Attr = .{ .link_create = .{
        .prog_fd = program,
        .target_fd = @bitCast(c.ifindex),
        .attach_type = @intFromEnum(bpf.AttachType.xdp),
        .flags = if (c.mode == .copy) 1 << 1 else 1 << 2,
    } };
    const result = linux.bpf(.link_create, &request, @sizeOf(bpf.LinkCreateAttr));
    if (linux.errno(result) != .SUCCESS) return error.XdpAttachFailed;
    return @intCast(result);
}

pub fn init() Error!void {
    const selected = config orelse return kernel.init();
    worker_state = tcp.WorkerState.init(connection_slots[0..selected.connection_slots], &receive_windows, &send_windows) catch
        return error.StartupFailed;
    worker_state.short_reply_ack_us = timer_interval_us;
    queue = Queue.open(&memory, selected.ifindex, 0, selected.mode) catch return error.StartupFailed;
    errdefer {
        queue.?.close();
        queue = null;
    }
    link = attach(&queue.?, selected) catch return error.StartupFailed;
    var entropy: [8]u8 = undefined;
    if (linux.getrandom(&entropy, entropy.len, 0) != entropy.len) {
        _ = linux.close(link);
        link = -1;
        return error.StartupFailed;
    }
    tcp.selectWorkerState(&worker_state);
    tcp.seed(@bitCast(entropy));
    next_tick = 0;
    emit_error = false;
}

pub fn deinit() void {
    if (queue) |*q| {
        _ = linux.close(link);
        q.close();
        tcp.selectWorkerState(null);
        queue = null;
        config = null;
        link = -1;
        listener = invalid_socket;
        accepted = null;
    } else kernel.deinit();
}

pub fn listen(address: [4]u8, port: u16) Error!Socket {
    if (queue == null) return kernel.listen(address, port);
    if (listener != invalid_socket or port == 0 or !ipv4.ipEqual(address, config.?.address))
        return error.BindFailed;
    listener = tcp.listen(address, port, @intCast(config.?.connection_slots - 1)) orelse return error.ListenFailed;
    return listener;
}

pub fn localPort(socket: Socket) Error!u16 {
    if (queue == null) return kernel.localPort(socket);
    const port = tcp.localPort(@intCast(socket));
    return if (port == 0) error.AddressFailed else port;
}

pub fn incomingCpu(socket: Socket) ?usize {
    return if (queue == null) kernel.incomingCpu(socket) else null;
}

fn admit() void {
    if (accepted != null or listener == invalid_socket) return;
    if (tcp.accept(@intCast(listener))) |handle| {
        tcp.setNoDelay(handle, true);
        accepted = handle;
    }
}

pub fn accept(socket: Socket) Error!?Socket {
    if (queue == null) return kernel.accept(socket);
    if (socket != listener) return error.AcceptFailed;
    if (accepted == null) try pump();
    admit();
    const handle = accepted orelse return null;
    accepted = null;
    return handle;
}

fn emit(packet: []const u8) void {
    var frame: [ethernet_size + ipv4.MAX_PACKET_SIZE]u8 = undefined;
    const c = config.?;
    @memcpy(frame[0..6], &c.peer_mac);
    @memcpy(frame[6..12], &c.mac);
    frame[12..14].* = .{ 8, 0 };
    @memcpy(frame[ethernet_size..][0..packet.len], packet);
    const bytes = frame[0 .. ethernet_size + packet.len];
    const q = &queue.?;
    if (!(q.send(bytes) catch {
        emit_error = true;
        return;
    })) {
        _ = q.flush() catch {
            emit_error = true;
            return;
        };
        if (!(q.send(bytes) catch {
            emit_error = true;
            return;
        })) {
            // TCP already tracks this packet as sent and will retransmit it.
            return;
        }
    }
}

fn flush() Error!void {
    if (emit_error) return error.SendFailed;
    _ = queue.?.flush() catch return error.SendFailed;
}

pub fn send(socket: Socket, bytes: []const u8) Error!?usize {
    if (queue == null) return kernel.send(socket, bytes);
    if (bytes.len == 0) return 0;
    const handle: u8 = @intCast(socket);
    if (tcp.isClosed(handle)) return error.SendFailed;
    const sent = tcp.send(handle, bytes);
    var burst: usize = 0;
    while (burst < max_batch) : (burst += 1) {
        const count = tcp.generatePacket(handle, &output) orelse break;
        emit(output[0..count]);
    }
    if (emit_error) return error.SendFailed;
    return if (sent == 0) null else sent;
}

pub fn recv(socket: Socket, bytes: []u8) Error!?usize {
    if (queue == null) return kernel.recv(socket, bytes);
    if (bytes.len == 0) return 0;
    const handle: u8 = @intCast(socket);
    const received = tcp.recv(handle, bytes);
    return if (received != 0 or tcp.eof(handle)) received else null;
}

pub fn close(socket: Socket) void {
    if (queue == null) return kernel.close(socket);
    if (socket == invalid_socket) return;
    const handle: u8 = @intCast(socket);
    if (socket == listener) {
        if (accepted) |pending| tcp.abort(pending);
        accepted = null;
        listener = invalid_socket;
    }
    tcp.close(handle);
    if (tcp.generatePacket(handle, &output)) |count| {
        emit(output[0..count]);
        flush() catch {};
    }
}

pub fn peerClosed(socket: Socket) bool {
    if (queue == null) return kernel.peerClosed(socket);
    return tcp.eof(@intCast(socket));
}

fn pump() Error!void {
    const q = &queue.?;
    var now: linux.timespec = undefined;
    if (linux.clock_gettime(.MONOTONIC, &now) != 0) return error.WaitFailed;
    const micros = @as(u64, @intCast(now.sec)) * 1000000 + @as(u64, @intCast(now.nsec)) / 1000;
    tcp.setClock(micros);
    for (0..max_batch) |_| {
        const frame = (q.receive() catch |err| {
            std.debug.print("AF_XDP receive ring: {s}\n", .{@errorName(err)});
            return error.ReceiveFailed;
        }) orelse break;
        processFrame(frame);
        q.releaseReceived() catch |err| {
            std.debug.print("AF_XDP receive buffer release: {s}\n", .{@errorName(err)});
            return error.ReceiveFailed;
        };
    }
    if (micros >= next_tick) {
        tcp.tick(micros, &output, &emit);
        next_tick = micros + timer_interval_us;
    }
    try flush();
}

fn processFrame(frame: []const u8) void {
    if (frame.len < ethernet_size or !std.mem.eql(u8, frame[12..14], &.{ 8, 0 })) return;
    const c = config.?;
    if (!std.mem.eql(u8, frame[0..6], &c.mac) or !std.mem.eql(u8, frame[6..12], &c.peer_mac)) return;
    const bytes = frame[ethernet_size..];
    const header = ipv4.Header.parse(bytes) orelse return;
    if (header.protocol != ipv4.PROTO_TCP or header.isFragment() or !ipv4.ipEqual(header.dst_ip, c.address)) return;
    const payload = header.payload(bytes) orelse return;
    if (tcp.processSegment(payload, header.src_ip, header.dst_ip, &output)) |count| emit(output[0..count]);
}

fn ready(socket: Socket, sockets: []const Socket, read: []const bool, write: []const bool) bool {
    if (socket != invalid_socket) {
        admit();
        if (accepted != null) return true;
    }
    for (sockets, read, write) |fd, rd, wr| {
        if (fd == invalid_socket) continue;
        const handle: u8 = @intCast(fd);
        if ((rd and (tcp.hasData(handle) or tcp.eof(handle))) or (wr and tcp.writable(handle) != 0))
            return true;
    }
    return false;
}

pub fn waitMasked(socket: Socket, sockets: []const Socket, read: []bool, write: []bool, timeout_ms: u32) Error!bool {
    if (queue == null) return kernel.waitMasked(socket, sockets, read, write, timeout_ms);
    if (sockets.len != read.len or sockets.len != write.len) return error.InvalidSet;
    try pump();
    if (timeout_ms != 0 and !ready(socket, sockets, read, write)) {
        _ = queue.?.wait(1) catch return error.WaitFailed;
        try pump();
    }
    for (sockets, read, write) |fd, *rd, *wr| {
        if (fd == invalid_socket) {
            rd.* = false;
            wr.* = false;
            continue;
        }
        const handle: u8 = @intCast(fd);
        rd.* = rd.* and (tcp.hasData(handle) or tcp.eof(handle));
        wr.* = wr.* and tcp.writable(handle) != 0;
    }
    if (socket != invalid_socket) admit();
    return socket != invalid_socket and accepted != null;
}

pub fn waitMaskedWithScratch(socket: Socket, sockets: []const Socket, read: []bool, write: []bool, timeout_ms: u32, scratch: []WaitDescriptor) Error!bool {
    if (queue == null) return kernel.waitMaskedWithScratch(socket, sockets, read, write, timeout_ms, scratch);
    return waitMasked(socket, sockets, read, write, timeout_ms);
}
