//! Executable loopback contracts; does not rely on compiler test discovery.
const std = @import("std");
const builtin = @import("builtin");
const tcp = @import("tcp_server");
const linux = std.os.linux;
const windows = builtin.os.tag == .windows;
const Win = struct {
    const Address = extern struct { family: u16 = 2, port: u16, addr: u32, zero: [8]u8 = @splat(0) };
    extern "ws2_32" fn socket(c_int, c_int, c_int) callconv(.c) usize;
    extern "ws2_32" fn connect(usize, *const anyopaque, c_int) callconv(.c) c_int;
    extern "ws2_32" fn getsockopt(usize, c_int, c_int, *c_int, *c_int) callconv(.c) c_int;
    extern "ws2_32" fn setsockopt(usize, c_int, c_int, *const c_int, c_int) callconv(.c) c_int;
    extern "ws2_32" fn bind(usize, *const anyopaque, c_int) callconv(.c) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.c) c_int;
    const Address6 = extern struct { family: u16 = 23, port: u16, flowinfo: u32 = 0, addr: [16]u8, scope_id: u32 = 0 };
};
var assertions: usize = 0;
var report_io: std.Io = undefined;
var phase: []const u8 = "startup";

fn check(value: bool) !void {
    assertions += 1;
    if (!value) {
        var buffer: [256]u8 = undefined;
        const report = std.fmt.bufPrint(&buffer, "{{\"suite\":\"tcp_server\",\"pass\":false,\"assertion\":{d},\"phase\":\"{s}\"}}\n", .{ assertions, phase }) catch return error.TcpContractFailed;
        std.Io.File.stderr().writeStreamingAll(report_io, report) catch {};
        return error.TcpContractFailed;
    }
}

fn wirePort(port: u16) u16 {
    return if (builtin.cpu.arch.endian() == .little) @byteSwap(port) else port;
}

/// Blocking client connect to an IPv4 or IPv6 endpoint.
fn connectTo(endpoint: tcp.Endpoint) !tcp.Socket {
    if (endpoint.address.family == .ipv4) return connectAddress(endpoint.address.bytes[0..4].*, endpoint.port);
    const bytes = endpoint.address.bytes;
    if (windows) {
        const fd = Win.socket(23, 1, 6);
        if (fd == tcp.invalid_socket) return error.ClientSocketFailed;
        errdefer tcp.close(fd);
        const addr: Win.Address6 = .{ .port = wirePort(endpoint.port), .addr = bytes };
        if (Win.connect(fd, @ptrCast(&addr), @sizeOf(Win.Address6)) != 0) return error.ClientConnectFailed;
        return fd;
    } else if (builtin.os.tag == .macos) {
        const fd = std.c.socket(std.c.AF.INET6, std.c.SOCK.STREAM, std.c.IPPROTO.TCP);
        if (fd < 0) return error.ClientSocketFailed;
        errdefer tcp.close(fd);
        const addr: std.c.sockaddr.in6 = .{ .port = wirePort(endpoint.port), .flowinfo = 0, .addr = bytes, .scope_id = 0 };
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in6)) != 0) return error.ClientConnectFailed;
        return fd;
    } else {
        const rc = linux.socket(linux.AF.INET6, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
        if (linux.errno(rc) != .SUCCESS) return error.ClientSocketFailed;
        const fd: tcp.Socket = @intCast(rc);
        errdefer tcp.close(fd);
        const addr: linux.sockaddr.in6 = .{ .port = wirePort(endpoint.port), .flowinfo = 0, .addr = bytes, .scope_id = 0 };
        if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in6))) != .SUCCESS) return error.ClientConnectFailed;
        return fd;
    }
}

fn connect(port: u16) !tcp.Socket {
    return connectAddress(.{ 127, 0, 0, 1 }, port);
}

fn connectAddress(octets: [4]u8, port: u16) !tcp.Socket {
    const wire_port = wirePort(port);
    const address: u32 = @bitCast(octets);
    if (windows) {
        const fd = Win.socket(2, 1, 6);
        if (fd == tcp.invalid_socket) return error.ClientSocketFailed;
        errdefer tcp.close(fd);
        const addr: Win.Address = .{ .port = wire_port, .addr = address };
        if (Win.connect(fd, @ptrCast(&addr), @sizeOf(Win.Address)) != 0) return error.ClientConnectFailed;
        return fd;
    } else if (builtin.os.tag == .macos) {
        const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, std.c.IPPROTO.TCP);
        if (fd < 0) return error.ClientSocketFailed;
        errdefer tcp.close(fd);
        const addr: std.c.sockaddr.in = .{ .port = wire_port, .addr = address };
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) return error.ClientConnectFailed;
        // send() must remain safe even after a peer's close, including clients
        // used by the native backend contract rather than accepted sockets.
        const enabled: c_int = 1;
        if (std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &enabled, @sizeOf(c_int)) != 0) return error.ClientSocketFailed;
        return fd;
    } else {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
        if (linux.errno(rc) != .SUCCESS) return error.ClientSocketFailed;
        const fd: tcp.Socket = @intCast(rc);
        errdefer tcp.close(fd);
        const addr: linux.sockaddr.in = .{ .port = wire_port, .addr = address };
        if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.ClientConnectFailed;
        return fd;
    }
}

fn ready(listener: tcp.Socket, sockets: []const tcp.Socket, read: []bool, write: []bool) !bool {
    return tcp.wait(listener, sockets, read, write, 1000);
}

fn noDelay(fd: tcp.Socket) !void {
    phase = "accepted socket flags";
    var value: c_int = 0;
    if (windows) {
        var len: c_int = @sizeOf(c_int);
        try check(Win.getsockopt(fd, 6, 1, &value, &len) == 0);
    } else if (builtin.os.tag == .macos) {
        var len: std.c.socklen_t = @sizeOf(c_int);
        try check(std.c.getsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &value, &len) == 0);
        var no_signal: c_int = 0;
        len = @sizeOf(c_int);
        try check(std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &no_signal, &len) == 0 and no_signal == 1);
        const status = std.c.fcntl(fd, std.c.F.GETFL);
        const nonblock: c_int = @bitCast(@as(std.c.O, .{ .NONBLOCK = true }));
        try check(status >= 0 and status & nonblock != 0);
        try check(std.c.fcntl(fd, std.c.F.GETFD) & std.c.FD_CLOEXEC != 0);
    } else {
        var len: linux.socklen_t = @sizeOf(c_int);
        try check(linux.errno(linux.getsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&value), &len)) == .SUCCESS);
    }
    // Darwin returns the nonzero TF_NODELAY flag (currently 0x4), whereas
    // Winsock and Linux normalize this boolean socket option to 1. Verify the
    // enabled state, then exercise both transitions on Darwin so accepting its
    // native boolean representation cannot conceal a missing setsockopt call.
    try check(if (builtin.os.tag == .macos) value != 0 else value == 1);
    if (builtin.os.tag == .macos) {
        phase = "TCP_NODELAY transitions";
        const disabled: c_int = 0;
        try check(std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &disabled, @sizeOf(c_int)) == 0);
        var len: std.c.socklen_t = @sizeOf(c_int);
        value = -1;
        try check(std.c.getsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &value, &len) == 0);
        try check(value == 0);
        const enabled: c_int = 1;
        try check(std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &enabled, @sizeOf(c_int)) == 0);
        len = @sizeOf(c_int);
        try check(std.c.getsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &value, &len) == 0);
        try check(value != 0);
    }
}

fn backpressure(listener: tcp.Socket, port: u16) !void {
    phase = "backpressure connect";
    const client = try connect(port);
    defer tcp.close(client);
    var empty: [0]bool = .{};
    try check(try ready(listener, &.{}, &empty, &empty));
    const accepted = (try tcp.accept(listener)) orelse return error.AcceptNotReady;
    defer tcp.close(accepted);
    const data: [65536]u8 = @splat(0x5a);
    var saw_backpressure = false;
    var total: usize = 0;
    for (0..2048) |_| {
        phase = "backpressure fill";
        const sent = (try tcp.send(accepted, &data)) orelse {
            saw_backpressure = true;
            break;
        };
        try check(sent > 0 and sent <= data.len);
        total += sent;
    }
    try check(saw_backpressure and total > 0);
    // Buffer pressure is local to this connection; the accept queue remains
    // usable and the reactor must still return promptly when another connects.
    const other_client = try connect(port);
    defer tcp.close(other_client);
    var read: [1]bool = .{false};
    var write: [1]bool = .{true};
    phase = "backpressure accept fairness";
    // Readiness is for any requested descriptor: the pressured writer can
    // become writable before Darwin reports the newly connected listener.
    // Retain write interest and the original total 1s deadline, rather than
    // requiring both events to occur in a single poll wakeup.
    const accept_deadline = std.Io.Timestamp.now(report_io, .awake).toMilliseconds() + 1000;
    var accept_ready = false;
    while (true) {
        const remaining = accept_deadline - std.Io.Timestamp.now(report_io, .awake).toMilliseconds();
        if (remaining <= 0) break;
        write[0] = true;
        if (try tcp.wait(listener, &.{accepted}, &read, &write, @intCast(remaining))) {
            accept_ready = true;
            break;
        }
    }
    try check(accept_ready);
    const other = (try tcp.accept(listener)) orelse return error.AcceptNotReady;
    defer tcp.close(other);
    try check((try tcp.send(other_client, "x")) == 1);
    var buf: [1]u8 = undefined;
    var other_read: [1]bool = .{false};
    var other_write: [1]bool = .{false};
    phase = "backpressure peer readability";
    const read_deadline = std.Io.Timestamp.now(report_io, .awake).toMilliseconds() + 1000;
    while (true) {
        const remaining = read_deadline - std.Io.Timestamp.now(report_io, .awake).toMilliseconds();
        if (remaining <= 0) break;
        _ = try tcp.wait(listener, &.{other}, &other_read, &other_write, @intCast(remaining));
        if (other_read[0]) break;
    }
    try check(other_read[0]);
    phase = "backpressure peer payload";
    try check((try tcp.recv(other, &buf)) == 1 and buf[0] == 'x');
}

fn largeWait(listener: tcp.Socket, port: u16) !void {
    const active = 70;
    const high = active;
    var sockets: [active + 2]tcp.Socket = @splat(tcp.invalid_socket);
    defer for (&sockets) |fd| tcp.close(fd);
    var peers: [active]tcp.Socket = @splat(tcp.invalid_socket);
    defer for (&peers) |fd| tcp.close(fd);
    var empty: [0]bool = .{};
    phase = "large poll accept";
    for (&peers, sockets[1 .. active + 1]) |*peer, *accepted| {
        peer.* = try connect(port);
        if (!try ready(listener, &.{}, &empty, &empty)) return error.AcceptNotReady;
        accepted.* = (try tcp.accept(listener)) orelse return error.AcceptNotReady;
    }
    var scratch: [sockets.len + 1]tcp.WaitDescriptor = undefined;
    var read: [sockets.len]bool = @splat(true);
    var write: [sockets.len]bool = @splat(false);

    phase = "large poll insufficient scratch";
    if (tcp.waitMaskedWithScratch(listener, &sockets, &read, &write, 0, scratch[0..sockets.len])) |_|
        return error.InvalidSetAccepted
    else |err| try check(err == error.InvalidSet);
    try check(read[high] and !write[high]);

    phase = "large poll timeout";
    const start = std.Io.Timestamp.now(report_io, .awake).toMilliseconds();
    try check(!try tcp.waitMaskedWithScratch(listener, &sockets, &read, &write, 15, &scratch));
    try check(std.Io.Timestamp.now(report_io, .awake).toMilliseconds() - start >= 5);
    for (read, write) |r, w| try check(!r and !w);

    phase = "large poll masked input and high write";
    try check((try tcp.send(peers[active - 1], "z")) == 1);
    write[high] = true;
    try check(!try tcp.waitMaskedWithScratch(listener, &sockets, &read, &write, 1000, &scratch));
    try check(!read[high] and write[high]);
    @memset(&read, true);
    @memset(&write, false);
    phase = "large poll high read";
    try check(!try tcp.waitMaskedWithScratch(listener, &sockets, &read, &write, 1000, &scratch));
    for (read, write, 0..) |r, w, index| try check(r == (index == high) and !w);
    var bytes: [1]u8 = undefined;
    try check((try tcp.recv(sockets[high], &bytes)) == 1 and bytes[0] == 'z');

    phase = "large poll listener readiness";
    const joining = try connect(port);
    defer tcp.close(joining);
    @memset(&read, false);
    try check(try tcp.waitMaskedWithScratch(listener, &sockets, &read, &write, 1000, &scratch));
    const joined = (try tcp.accept(listener)) orelse return error.AcceptNotReady;
    tcp.close(joined);

    phase = "large poll high peer EOF";
    tcp.close(peers[active - 1]);
    peers[active - 1] = tcp.invalid_socket;
    read[high] = true;
    try check(!try tcp.waitMaskedWithScratch(listener, &sockets, &read, &write, 1000, &scratch));
    try check(read[high] and (try tcp.recv(sockets[high], &bytes)) == 0);

    phase = "large poll high invalid descriptor event";
    const closed = sockets[high];
    tcp.close(closed);
    sockets[high] = tcp.invalid_socket;
    var stale = sockets;
    stale[high] = closed;
    @memset(&read, false);
    read[high] = true;
    try check(!try tcp.waitMaskedWithScratch(listener, &stale, &read, &write, 1000, &scratch));
    try check(read[high] and !read[0] and !read[active + 1]);
}

/// A client that pipelines a request and closes: the close shows only once
/// the request is read, and reading it is unaffected.
fn peerClosedBehindInput(listener: tcp.Socket, port: u16) !void {
    phase = "peer close behind unread input";
    const client = try connect(port);
    var read: [1]bool = .{false};
    var write: [1]bool = .{false};
    var none_read: [0]bool = .{};
    var none_write: [0]bool = .{};
    _ = try ready(listener, &.{}, &none_read, &none_write);
    const accepted = (try tcp.accept(listener)) orelse return error.AcceptNotReady;
    defer tcp.close(accepted);
    try check((try tcp.send(client, "abc")) == 3);
    tcp.close(client);
    _ = try ready(listener, &.{accepted}, &read, &write);
    try check(read[0]);
    try check(!tcp.peerClosed(accepted));
    var buf: [8]u8 = undefined;
    try check((try tcp.recv(accepted, &buf)) == 3 and std.mem.eql(u8, buf[0..3], "abc"));
    // The close travels behind the data and can land after the read (seen
    // on macOS runners): wait for the socket to turn readable again first.
    var waits: usize = 0;
    while (!tcp.peerClosed(accepted) and waits < 5) : (waits += 1) {
        read[0] = true;
        write[0] = false;
        _ = try ready(listener, &.{accepted}, &read, &write);
    }
    try check(tcp.peerClosed(accepted));
}

fn parsed(text: []const u8, expected: []const u8) !void {
    const address = tcp.Address.parse(text) orelse return error.TcpContractFailed;
    var buffer: [tcp.Address.max_text]u8 = undefined;
    try check(std.mem.eql(u8, try address.format(&buffer), expected));
    try check(tcp.Address.eql(tcp.Address.parse(expected).?, address));
}

/// Accept one connection from a client of `endpoint` and return the peer
/// address the server observed.
fn acceptFrom(listener: tcp.Socket, endpoint: tcp.Endpoint) !tcp.Endpoint {
    const client = try connectTo(endpoint);
    defer tcp.close(client);
    var none: [0]bool = .{};
    try check(try ready(listener, &.{}, &none, &none));
    const accepted = (try tcp.accept(listener)) orelse return error.AcceptNotReady;
    defer tcp.close(accepted);
    try check((try tcp.localEndpoint(accepted)).port == (try tcp.localPort(listener)));
    return tcp.peerEndpoint(accepted);
}

/// Address text, wildcard and IPv6 listeners, the reported bound address
/// and Windows exclusive binding. Returns whether IPv6 was exercised.
fn addressing() !bool {
    phase = "address text";
    try parsed("0.0.0.0", "0.0.0.0");
    try parsed("192.168.10.200", "192.168.10.200");
    try parsed("::", "::");
    try parsed("::1", "::1");
    try parsed("[::1]", "::1");
    try parsed("2001:0db8:0000:0000:0000:ff00:0042:8329", "2001:db8::ff00:42:8329");
    try parsed("2001:db8:0:1:0:0:0:1", "2001:db8:0:1::1");
    try parsed("1:0:0:2:0:0:0:3", "1:0:0:2::3");
    try parsed("1:2:3:4:5:6:7:0", "1:2:3:4:5:6:7:0");
    try parsed("1::", "1::");
    try parsed("::ffff:192.0.2.1", "::ffff:192.0.2.1");
    try parsed("fe80::1%7", "fe80::1%7");
    for ([_][]const u8{ "", "1.2.3", "1.2.3.4.5", "256.0.0.1", "01.2.3.4", "1..2.3", "[1.2.3.4]", "1::2::3", ":1::", "1:2:3:4:5:6:7:8:9",
        "12345::", "g::", "::1%", "1:2:3:4:5:6:7::8", "localhost", "*", "1:2:3:4:5:6:7:1.2.3.4", "1:", "1:2:3:4:5:6:7" }) |bad|
        try check(tcp.Address.parse(bad) == null);
    try check(tcp.Address.loopback_ipv4.isLoopback() and tcp.Address.parse("127.8.9.10").?.isLoopback());
    try check(tcp.Address.loopback_ipv6.isLoopback() and tcp.Address.parse("::ffff:127.0.0.1").?.isLoopback());
    try check(!tcp.Address.any_ipv4.isLoopback() and !tcp.Address.any_ipv6.isLoopback() and !tcp.Address.parse("10.0.0.1").?.isLoopback());
    try check(tcp.Address.any_ipv4.isUnspecified() and tcp.Address.any_ipv6.isUnspecified() and !tcp.Address.loopback_ipv6.isUnspecified());
    try check(std.mem.eql(u8, &(tcp.Address.parse("::ffff:10.1.2.3").?.ipv4Mapped().?), &[_]u8{ 10, 1, 2, 3 }));
    var text: [tcp.Endpoint.max_text]u8 = undefined;
    try check(std.mem.eql(u8, try (tcp.Endpoint{ .address = .loopback_ipv6, .port = 5432 }).format(&text), "[::1]:5432"));
    try check(std.mem.eql(u8, try (tcp.Endpoint{ .address = .loopback_ipv4, .port = 0 }).format(&text), "127.0.0.1:0"));
    var small: [4]u8 = undefined;
    if (tcp.Address.parse("2001:db8::1").?.format(&small)) |_| return error.TcpContractFailed else |_| {}

    phase = "wildcard IPv4 listener";
    const wildcard = try tcp.listenOn(.any_ipv4, 0, .{});
    defer tcp.close(wildcard);
    const bound = try tcp.localEndpoint(wildcard);
    try check(bound.address.eql(.any_ipv4) and bound.port != 0);
    const seen = try acceptFrom(wildcard, .{ .address = .loopback_ipv4, .port = bound.port });
    try check(seen.address.eql(.loopback_ipv4) and seen.port != 0);
    // Windows (exclusive address use) and Linux refuse a more specific
    // listener under a live wildcard; BSD SO_REUSEADDR permits it.
    if (builtin.os.tag != .macos) {
        phase = "specific bind under a wildcard listener";
        if (tcp.listenOn(.loopback_ipv4, bound.port, .{})) |stolen| {
            tcp.close(stolen);
            return error.DuplicateBindAccepted;
        } else |err| try check(err == error.BindFailed);
    }
    if (windows) {
        phase = "exclusive address use";
        var value: c_int = 0;
        var len: c_int = @sizeOf(c_int);
        try check(Win.getsockopt(wildcard, 0xffff, ~@as(c_int, 4), &value, &len) == 0 and value == 1);
        // Without SO_EXCLUSIVEADDRUSE a SO_REUSEADDR socket could bind the
        // exact address and port of a live listener and take its connections.
        const intruder = Win.socket(2, 1, 6);
        try check(intruder != tcp.invalid_socket);
        defer tcp.close(intruder);
        const reuse: c_int = 1;
        try check(Win.setsockopt(intruder, 0xffff, 4, &reuse, @sizeOf(c_int)) == 0);
        const any: Win.Address = .{ .port = wirePort(bound.port), .addr = 0 };
        try check(Win.bind(intruder, @ptrCast(&any), @sizeOf(Win.Address)) != 0);
        const code = Win.WSAGetLastError();
        try check(code == 10048 or code == 10013);
    }

    phase = "IPv6 availability";
    const v6 = tcp.listenOn(.loopback_ipv6, 0, .{}) catch |err| {
        // Hosts without IPv6 (some containers) report it explicitly.
        try check(err == error.AddressUnavailable);
        return false;
    };
    defer tcp.close(v6);
    phase = "IPv6 loopback listener";
    const v6_bound = try tcp.localEndpoint(v6);
    try check(v6_bound.address.eql(.loopback_ipv6) and v6_bound.port != 0);
    try check(std.mem.startsWith(u8, try v6_bound.format(&text), "[::1]:"));
    try check((try acceptFrom(v6, v6_bound)).address.eql(.loopback_ipv6));
    phase = "IPv6 duplicate bind";
    if (tcp.listenOn(.loopback_ipv6, v6_bound.port, .{})) |duplicate| {
        tcp.close(duplicate);
        return error.DuplicateBindAccepted;
    } else |err| try check(err == error.BindFailed);

    phase = "IPv6-only wildcard beside the IPv4 wildcard";
    // PostgreSQL's listen_addresses = '*' shape: 0.0.0.0 and :: on one port.
    const v6_any = try tcp.listenOn(.any_ipv6, bound.port, .{ .ipv6_only = true });
    defer tcp.close(v6_any);
    try check((try tcp.localEndpoint(v6_any)).address.eql(.any_ipv6));
    try check((try acceptFrom(v6_any, .{ .address = .loopback_ipv6, .port = bound.port })).address.eql(.loopback_ipv6));
    try check((try acceptFrom(wildcard, .{ .address = .loopback_ipv4, .port = bound.port })).address.eql(.loopback_ipv4));

    phase = "dual-stack wildcard";
    const dual = try tcp.listenOn(.any_ipv6, 0, .{ .ipv6_only = false });
    defer tcp.close(dual);
    const dual_port = try tcp.localPort(dual);
    const mapped = try acceptFrom(dual, .{ .address = .loopback_ipv4, .port = dual_port });
    try check(mapped.address.family == .ipv6 and mapped.address.isLoopback());
    try check(std.mem.eql(u8, &(mapped.address.ipv4Mapped() orelse return error.TcpContractFailed), &[_]u8{ 127, 0, 0, 1 }));
    try check((try acceptFrom(dual, .{ .address = .loopback_ipv6, .port = dual_port })).address.eql(.loopback_ipv6));
    // BSD SO_REUSEADDR rules are looser; Windows and Linux reserve both families.
    if (builtin.os.tag != .macos) {
        phase = "dual-stack wildcard holds the IPv4 port";
        if (tcp.listenOn(.any_ipv4, dual_port, .{})) |stolen| {
            tcp.close(stolen);
            return error.DuplicateBindAccepted;
        } else |err| try check(err == error.BindFailed);
    }
    return true;
}

/// pair() carries bytes both ways; a Waker wakes a waitMasked at once,
/// coalesces repeated notifies into one wakeup and is quiet once drained.
fn pairAndWakerContract() !void {
    phase = "pair";
    const ends = try tcp.pair();
    defer tcp.close(ends[0]);
    defer tcp.close(ends[1]);
    try check(((try tcp.send(ends[1], "ping")) orelse 0) == 4);
    var buffer: [8]u8 = undefined;
    var got: usize = 0;
    var spins: usize = 0;
    while (got < 4 and spins < 100) : (spins += 1) {
        got += (try tcp.recv(ends[0], buffer[got..])) orelse {
            var r = [1]bool{true};
            var w = [1]bool{false};
            _ = try tcp.waitMasked(tcp.invalid_socket, &.{ends[0]}, &r, &w, 10);
            continue;
        };
    }
    try check(got == 4 and std.mem.eql(u8, buffer[0..4], "ping"));
    try check(((try tcp.send(ends[0], "ok")) orelse 0) == 2);
    phase = "waker";
    var waker: tcp.Waker = .{};
    try waker.open();
    defer waker.close();
    try check(waker.opened());
    var readable = [1]bool{false};
    var writable = [1]bool{false};
    try check(!try tcp.waitMasked(waker.receiver, &.{tcp.invalid_socket}, &readable, &writable, 20));
    waker.notify();
    waker.notify();
    waker.notify();
    var woke = false;
    spins = 0;
    while (!woke and spins < 100) : (spins += 1) woke = try tcp.waitMasked(waker.receiver, &.{tcp.invalid_socket}, &readable, &writable, 50);
    try check(woke);
    waker.drain();
    try check(!try tcp.waitMasked(waker.receiver, &.{tcp.invalid_socket}, &readable, &writable, 20));
    waker.notify();
    woke = false;
    spins = 0;
    while (!woke and spins < 100) : (spins += 1) woke = try tcp.waitMasked(waker.receiver, &.{tcp.invalid_socket}, &readable, &writable, 50);
    try check(woke);
    waker.drain();
    try wakerRaceContract();
}

/// A notifier thread advances a counter and notifies, many times, while
/// this thread waits, drains and re-checks. A wait that times out while the
/// counter moved past what was seen is a lost wakeup (the waiter would sleep
/// out its timeout with work pending).
fn wakerRaceContract() !void {
    phase = "waker race";
    const Shared = struct {
        waker: tcp.Waker = .{},
        counter: std.atomic.Value(u64) = .init(0),
        done: std.atomic.Value(bool) = .init(false),
        fn notifier(shared: *@This()) void {
            var round: u64 = 0;
            while (round < 20000) : (round += 1) {
                _ = shared.counter.fetchAdd(1, .seq_cst);
                shared.waker.notify();
                if (round % 64 == 0) std.Thread.yield() catch {};
            }
            shared.done.store(true, .seq_cst);
            shared.waker.notify();
        }
    };
    var shared: Shared = .{};
    try shared.waker.open();
    defer shared.waker.close();
    const thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, Shared.notifier, .{&shared});
    defer thread.join();
    var seen: u64 = 0;
    var r = [1]bool{false};
    var w = [1]bool{false};
    while (true) {
        const now = shared.counter.load(.seq_cst);
        if (now != seen) {
            seen = now;
            continue;
        }
        if (shared.done.load(.seq_cst) and shared.counter.load(.seq_cst) == seen) break;
        const woke = try tcp.waitMasked(shared.waker.receiver, &.{tcp.invalid_socket}, &r, &w, 2000);
        if (woke) {
            shared.waker.drain();
            continue;
        }
        // Timed out: nothing may have changed since the last check.
        try check(shared.counter.load(.seq_cst) == seen and !(shared.done.load(.seq_cst) and seen != 20000));
    }
    try check(seen == 20000);
}

pub fn main(init: std.process.Init) !void {
    report_io = init.io;
    try tcp.init();
    defer tcp.deinit();
    try pairAndWakerContract();
    const listener = try tcp.listen(.{ 127, 0, 0, 1 }, 0);
    defer tcp.close(listener);
    const port = try tcp.localPort(listener);
    try check(port != 0);
    if (tcp.listen(.{ 127, 0, 0, 1 }, port)) |duplicate| {
        tcp.close(duplicate);
        return error.DuplicateBindAccepted;
    } else |err| try check(err == error.BindFailed);
    try check(try tcp.accept(listener) == null);
    var no_read: [0]bool = .{};
    var no_write: [0]bool = .{};
    try check(!try tcp.wait(listener, &.{}, &no_read, &no_write, 0));
    const client = try connect(port);
    var client_closed = false;
    defer if (!client_closed) tcp.close(client);
    try check(try ready(listener, &.{}, &no_read, &no_write));
    const accepted = (try tcp.accept(listener)) orelse return error.AcceptNotReady;
    defer tcp.close(accepted);
    try noDelay(accepted);
    phase = "initial readiness";
    try check(try tcp.accept(listener) == null);
    var buf: [64]u8 = undefined;
    try check(try tcp.recv(accepted, &buf) == null);
    var read: [2]bool = .{ false, false };
    var write: [2]bool = .{ true, true };
    try check(!try ready(listener, &.{ accepted, tcp.invalid_socket }, &read, &write));
    try check(!read[0] and !read[1] and write[0] and !write[1]);
    try check((try tcp.send(client, "hello")) == 5);
    var masked_read: [1]bool = .{false};
    var masked_write: [1]bool = .{false};
    phase = "read interest masking";
    try check(!try tcp.waitMasked(listener, &.{accepted}, &masked_read, &masked_write, 0));
    try check(!masked_read[0] and !masked_write[0]);
    masked_read[0] = true;
    try check(!try tcp.waitMasked(listener, &.{accepted}, &masked_read, &masked_write, 1000));
    try check(masked_read[0] and !masked_write[0]);
    write = .{ false, false };
    phase = "bidirectional bytes";
    try check(!try ready(listener, &.{ accepted, tcp.invalid_socket }, &read, &write));
    try check(read[0] and !read[1]);
    try check((try tcp.recv(accepted, &buf)) == 5);
    try check(std.mem.eql(u8, buf[0..5], "hello"));
    try check((try tcp.send(accepted, "world")) == 5);
    try check((try tcp.recv(client, &buf)) == 5);
    try check(std.mem.eql(u8, buf[0..5], "world"));
    try check((try tcp.send(accepted, "")) == 0);
    try check((try tcp.recv(accepted, buf[0..0])) == 0);
    phase = "peer open";
    try check(!tcp.peerClosed(accepted));
    try check((try tcp.send(client, "q")) == 1);
    write = .{ false, false };
    _ = try ready(listener, &.{ accepted, tcp.invalid_socket }, &read, &write);
    // Unread input is not a close and is not consumed.
    try check(!tcp.peerClosed(accepted));
    try check((try tcp.recv(accepted, &buf)) == 1 and buf[0] == 'q');
    try check(tcp.peerClosed(tcp.invalid_socket));
    // Both interfaces reject mismatched and over-capacity readiness sets.
    phase = "invalid readiness sets";
    if (tcp.wait(listener, &.{accepted}, &no_read, &no_write, 0)) |_| {
        return error.InvalidSetAccepted;
    } else |err| try check(err == error.InvalidSet);
    var many: [tcp.max_clients + 1]tcp.Socket = @splat(tcp.invalid_socket);
    var many_read: [tcp.max_clients + 1]bool = @splat(false);
    var many_write: [tcp.max_clients + 1]bool = @splat(false);
    if (tcp.wait(listener, &many, &many_read, &many_write, 0)) |_| {
        return error.InvalidSetAccepted;
    } else |err| try check(err == error.InvalidSet);
    tcp.close(client);
    client_closed = true;
    phase = "peer EOF";
    write = .{ false, false };
    _ = try ready(listener, &.{ accepted, tcp.invalid_socket }, &read, &write);
    try check(read[0]);
    phase = "peer close seen without consuming input";
    try check(tcp.peerClosed(accepted));
    try check(tcp.peerClosed(accepted));
    try check((try tcp.recv(accepted, &buf)) == 0);
    try peerClosedBehindInput(listener, port);
    tcp.close(tcp.invalid_socket);
    try backpressure(listener, port);
    try largeWait(listener, port);
    const ipv6 = try addressing();
    var report_buf: [160]u8 = undefined;
    const report = try std.fmt.bufPrint(&report_buf, "{{\"suite\":\"tcp_server\",\"pass\":true,\"assertions\":{d},\"ipv6\":{}}}\n", .{ assertions, ipv6 });
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
