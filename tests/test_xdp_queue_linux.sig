//! Live AF_XDP contract. Run only on a disposable veth in a private network
//! namespace. Its peer sends numbered private Ethernet frames and waits for
//! each echoed frame before sending the next.
const std = @import("std");
const linux = std.os.linux;
const bpf = linux.BPF;
const xdp = @import("xdp_queue");
const tcp = @import("net_tcp");
const ip = @import("net_ipv4");

const Queue = xdp.Queue(16);
var memory: [Queue.memory_bytes]u8 align(std.heap.page_size_min) = undefined;

fn attach(queue: *const Queue, ifindex: u32) !linux.fd_t {
    const sockets = try bpf.map_create(.xskmap, 4, 4, 1);
    defer _ = linux.close(sockets);
    const key: u32 = 0;
    try bpf.map_update_elem(sockets, std.mem.asBytes(&key), std.mem.asBytes(&queue.fd), 0);

    const Insn = bpf.Insn;
    const insns = [_]Insn{
        Insn.ldx(.word, .r2, .r1, 16), // xdp_md.rx_queue_index
        Insn.ld_map_fd1(.r1, sockets),
        Insn.ld_map_fd2(sockets),
        Insn.mov(.r3, 2), // XDP_PASS when the map has no queue entry
        Insn.call(.redirect_map),
        Insn.exit(),
    };
    var verifier: [16384]u8 = @splat(0);
    var log: bpf.Log = .{ .level = 1, .buf = &verifier };
    const code = bpf.prog_load(.xdp, &insns, &log, "GPL", 0, @intFromEnum(bpf.AttachType.xdp)) catch |err| {
        std.debug.print("{s}\n", .{verifier[0 .. std.mem.indexOfScalar(u8, &verifier, 0) orelse verifier.len]});
        return err;
    };
    defer _ = linux.close(code);
    var request: bpf.Attr = .{ .link_create = .{
        .prog_fd = code,
        .target_fd = @bitCast(ifindex),
        .attach_type = @intFromEnum(bpf.AttachType.xdp),
        .flags = 1 << 1, // XDP_FLAGS_SKB_MODE for the disposable veth
    } };
    const result = linux.bpf(.link_create, &request, @sizeOf(bpf.LinkCreateAttr));
    if (linux.errno(result) != .SUCCESS) {
        std.debug.print("XDP link error {s}\n", .{@tagName(linux.errno(result))});
        return error.XdpAttachFailed;
    }
    return @intCast(result);
}

fn flush(queue: *const Queue) !void {
    for (0..10000) |_| if (try queue.flush()) return;
    return error.TransmitTimeout;
}

fn ethernetEcho(queue: *Queue, count: u32) !void {
    _ = linux.write(1, "ready\n", 6);
    var seen: u32 = 0;
    var rx_empty: usize = 0;
    while (seen != count) {
        const packet = (try queue.receive()) orelse {
            rx_empty += 1;
            if (!try queue.wait(2000)) return error.ReceiveTimeout;
            continue;
        };
        defer queue.releaseReceived() catch @panic("invalid RX ownership");
        if (packet.len < 60 or !std.mem.eql(u8, packet[12..14], &.{ 0x88, 0xb5 })) continue;
        if (std.mem.readInt(u32, packet[14..18], .big) != seen) return error.PacketOrderMismatch;
        if (queue.receive()) |_| return error.DuplicateBorrow else |err| {
            if (err != error.PacketStillBorrowed) return err;
        }

        var reply: [60]u8 = undefined;
        @memcpy(reply[0..6], packet[6..12]);
        @memcpy(reply[6..12], packet[0..6]);
        @memcpy(reply[12..], packet[12..60]);
        if (!try queue.send(&reply)) return error.UnexpectedTransmitBackpressure;
        try flush(queue);
        seen += 1;
    }
    std.debug.print("verified {d} ordered frames, {d} empty observations\n", .{ seen, rx_empty });
}

fn emitTcp(queue: *Queue, packet: []const u8) !void {
    var frame: [1514]u8 = undefined;
    const prefix = [_]u8{ 2, 0, 0, 0, 0, 17, 2, 0, 0, 0, 0, 16, 8, 0 };
    @memcpy(frame[0..14], &prefix);
    @memcpy(frame[14..][0..packet.len], packet);
    if (!try queue.send(frame[0 .. 14 + packet.len])) return error.UnexpectedTransmitBackpressure;
}

fn tcpEcho(queue: *Queue, count: u32) !void {
    const address = [4]u8{ 10, 66, 0, 2 };
    var entropy: [8]u8 = undefined;
    if (linux.getrandom(&entropy, entropy.len, 0) != entropy.len) return error.EntropyUnavailable;
    tcp.seed(@bitCast(entropy));
    const listener = tcp.listen(address, 15432, tcp.MAX_CONNECTIONS - 1) orelse return error.ListenFailed;
    var active: [tcp.MAX_CONNECTIONS]bool = @splat(false);
    var accepted: usize = 0;
    var echoed: usize = 0;
    var reply: [1500]u8 = undefined;
    var stream: [1024]u8 = undefined;
    const reading = linux.CLOCK.MONOTONIC;
    _ = linux.write(1, "ready\n", 6);

    while (echoed < count) {
        const frame = (try queue.receive()) orelse {
            if (!try queue.wait(2000)) return error.ReceiveTimeout;
            continue;
        };
        defer queue.releaseReceived() catch @panic("invalid RX ownership");
        if (frame.len < 14 or !std.mem.eql(u8, frame[12..14], &.{ 8, 0 })) continue;
        const packet = frame[14..];
        const header = ip.Header.parse(packet) orelse continue;
        if (header.protocol != ip.PROTO_TCP or header.isFragment() or !ip.ipEqual(header.dst_ip, address)) continue;
        const body = header.payload(packet) orelse continue;
        var now: linux.timespec = undefined;
        if (linux.clock_gettime(reading, &now) != 0) return error.ClockFailed;
        tcp.setClock(@as(u64, @intCast(now.sec)) * 1000000 + @as(u64, @intCast(now.nsec)) / 1000);
        if (tcp.processSegment(body, header.src_ip, header.dst_ip, &reply)) |length|
            try emitTcp(queue, reply[0..length]);
        while (tcp.accept(listener)) |handle| {
            active[handle] = true;
            accepted += 1;
            tcp.setNoDelay(handle, true);
        }
        for (&active, 0..) |*live, slot| {
            if (!live.*) continue;
            const handle: u8 = @intCast(slot);
            const available = @min(tcp.writable(handle), stream.len);
            const n = tcp.recv(handle, stream[0..available]);
            if (n != 0) {
                if (tcp.send(handle, stream[0..n]) != n) return error.UnexpectedTcpBackpressure;
                echoed += n;
            }
            if (tcp.eof(handle)) tcp.close(handle);
            while (tcp.generatePacket(handle, &reply)) |length| try emitTcp(queue, reply[0..length]);
            if (tcp.isClosed(handle)) live.* = false;
        }
        try flush(queue);
    }
    std.debug.print("verified {d} TCP bytes across {d} accepted connections\n", .{ echoed, accepted });
}

pub fn main(init: std.process.Init.Minimal) !void {
    if (init.args.vector.len != 4) return error.ExpectedInterfaceIndexModeAndCount;
    const ifindex = try std.fmt.parseInt(u32, std.mem.span(init.args.vector[1]), 10);
    const mode = std.mem.span(init.args.vector[2]);
    const count = try std.fmt.parseInt(u32, std.mem.span(init.args.vector[3]), 10);
    var queue = try Queue.open(&memory, ifindex, 0, .copy);
    defer queue.close();
    const link = try attach(&queue, ifindex);
    defer _ = linux.close(link);
    if (std.mem.eql(u8, mode, "ethernet")) return ethernetEcho(&queue, count);
    if (std.mem.eql(u8, mode, "tcp")) return tcpEcho(&queue, count);
    return error.InvalidMode;
}
