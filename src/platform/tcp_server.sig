//! Bounded nonblocking IPv4/IPv6 TCP sockets for single-threaded servers (Layer 1).
//! Caller-owned receive/send buffers; no allocator and no background threads.
//! The small wait wrapper uses Winsock select or native POSIX poll.
//! The caller-backed wait uses WSAPoll, Linux syscalls or Darwin libSystem.
//! Native SB0 uses the kernel TCP device on the net_obj handle (sb0_abi
//! revision 1, via sb0/sys.sig): sockets are kernel ids, the pollfd-shaped
//! tcp_poll never blocks, so waits park the thread between polls. SB0 has
//! no ephemeral listen (port 0 is BindFailed) and no peek (peerClosed is
//! true once the peer sent FIN, even with unread bytes).
const std = @import("std");
const builtin = @import("builtin");
const win = @import("win32.sig");
const linux = std.os.linux;
const darwin = std.c;
const is_windows = builtin.os.tag == .windows;
const is_sb0 = builtin.os.tag == .sb0;
/// Named module so one file serves every platform module of an SB0 build.
const sb0 = if (builtin.os.tag == .sb0) @import("sb0_sys") else struct {};

pub const Socket = if (is_windows) win.SOCKET else if (is_sb0) i32 else linux.fd_t;
pub const invalid_socket: Socket = if (is_windows) win.INVALID_SOCKET else -1;

/// The Linux CPU that most recently received packets for this socket.
pub fn incomingCpu(socket: Socket) ?usize {
    if (comptime builtin.os.tag != .linux) return null;
    var cpu: i32 = -1;
    var size: linux.socklen_t = @sizeOf(i32);
    const status = linux.getsockopt(socket, linux.SOL.SOCKET, linux.SO.INCOMING_CPU, @ptrCast(&cpu), &size);
    if (linux.errno(status) != .SUCCESS or size != @sizeOf(i32) or cpu < 0) return null;
    return @intCast(cpu);
}
/// Capacity of the legacy stack-backed wait wrapper. Winsock select reserves
/// one additional descriptor for the listener.
pub const max_clients: usize = 63;
pub const WaitDescriptor = if (is_windows) win.WSAPOLLFD else if (is_sb0) sb0.PollItem else if (builtin.os.tag == .macos) darwin.pollfd else linux.pollfd;
pub const Error = error{
    UnsupportedPlatform,
    StartupFailed,
    SocketFailed,
    BindFailed,
    ListenFailed,
    ConfigureFailed,
    AcceptFailed,
    ReceiveFailed,
    SendFailed,
    WaitFailed,
    InvalidSet,
    AddressFailed,
    /// No local interface has the address, or its family is unavailable.
    AddressUnavailable,
};

/// Pair each successful init with deinit; Winsock maintains its own refcount.
pub fn init() Error!void {
    if (is_windows) {
        var data: win.WSADATA = .{};
        if (win.WSAStartup(0x0202, &data) != 0) return error.StartupFailed;
    } else if (builtin.os.tag != .linux and builtin.os.tag != .macos and !is_sb0) return error.UnsupportedPlatform;
}

pub fn deinit() void {
    if (is_windows) _ = win.WSACleanup();
}

/// An IPv4 or IPv6 host address. IPv4 occupies bytes[0..4]. Text forms are
/// bounded (max_text bytes) and need no allocation.
pub const Address = struct {
    family: Family = .ipv4,
    bytes: [16]u8 = @splat(0),
    /// IPv6 zone (interface index) for link-local addresses; 0 otherwise.
    scope_id: u32 = 0,

    pub const Family = enum { ipv4, ipv6 };
    /// "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255%4294967295"
    pub const max_text = 56;
    pub const any_ipv4: Address = .ipv4(.{ 0, 0, 0, 0 });
    pub const loopback_ipv4: Address = .ipv4(.{ 127, 0, 0, 1 });
    pub const any_ipv6: Address = .ipv6(@splat(0));
    pub const loopback_ipv6: Address = .ipv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 });

    pub fn ipv4(octets: [4]u8) Address {
        var bytes: [16]u8 = @splat(0);
        bytes[0..4].* = octets;
        return .{ .family = .ipv4, .bytes = bytes };
    }

    pub fn ipv6(bytes: [16]u8) Address {
        return .{ .family = .ipv6, .bytes = bytes };
    }

    pub fn eql(a: Address, b: Address) bool {
        return a.family == b.family and a.scope_id == b.scope_id and
            std.mem.eql(u8, a.bytes[0..a.byteLen()], b.bytes[0..b.byteLen()]);
    }

    fn byteLen(self: Address) usize {
        return if (self.family == .ipv4) 4 else 16;
    }

    /// The IPv4 address an IPv4-mapped IPv6 address (::ffff:a.b.c.d) carries,
    /// as reported for IPv4 peers of a dual-stack listener.
    pub fn ipv4Mapped(self: Address) ?[4]u8 {
        if (self.family != .ipv6) return null;
        const prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
        if (!std.mem.eql(u8, self.bytes[0..12], &prefix)) return null;
        return self.bytes[12..16].*;
    }

    /// 127.0.0.0/8, ::1 and IPv4-mapped 127.0.0.0/8.
    pub fn isLoopback(self: Address) bool {
        if (self.family == .ipv4) return self.bytes[0] == 127;
        if (self.ipv4Mapped()) |octets| return octets[0] == 127;
        return std.mem.eql(u8, &self.bytes, &loopback_ipv6.bytes);
    }

    /// 0.0.0.0 or :: (every local address of the family).
    pub fn isUnspecified(self: Address) bool {
        for (self.bytes[0..self.byteLen()]) |byte| if (byte != 0) return false;
        return true;
    }

    /// Dotted IPv4, or IPv6 with at most one "::", an optional trailing
    /// dotted IPv4 and an optional numeric "%zone". Square brackets are
    /// accepted around IPv6. Host names are not resolved here.
    pub fn parse(text: []const u8) ?Address {
        var body = text;
        if (body.len >= 2 and body[0] == '[' and body[body.len - 1] == ']') body = body[1 .. body.len - 1];
        if (std.mem.indexOfScalar(u8, body, ':') == null) {
            if (body.len != text.len) return null;
            return .ipv4(parseIpv4(body) orelse return null);
        }
        var scope: u32 = 0;
        if (std.mem.indexOfScalar(u8, body, '%')) |at| {
            const zone = body[at + 1 ..];
            if (zone.len == 0 or zone.len > 10) return null;
            scope = std.fmt.parseInt(u32, zone, 10) catch return null;
            body = body[0..at];
        }
        var result: Address = .ipv6(parseIpv6(body) orelse return null);
        result.scope_id = scope;
        return result;
    }

    fn parseIpv4(text: []const u8) ?[4]u8 {
        var octets: [4]u8 = undefined;
        var part: usize = 0;
        var start: usize = 0;
        var index: usize = 0;
        while (index <= text.len) : (index += 1) {
            if (index != text.len and text[index] != '.') {
                if (text[index] < '0' or text[index] > '9') return null;
                continue;
            }
            const digits = text[start..index];
            if (part == 4 or digits.len == 0 or digits.len > 3 or (digits.len > 1 and digits[0] == '0')) return null;
            const value = std.fmt.parseInt(u16, digits, 10) catch return null;
            if (value > 255) return null;
            octets[part] = @intCast(value);
            part += 1;
            start = index + 1;
        }
        return if (part == 4) octets else null;
    }

    fn parseIpv6(text: []const u8) ?[16]u8 {
        if (text.len < 2) return null;
        var groups: [8]u16 = @splat(0);
        var count: usize = 0;
        var gap: ?usize = null;
        var index: usize = 0;
        if (std.mem.startsWith(u8, text, "::")) {
            gap = 0;
            index = 2;
        } else if (text[0] == ':') return null;
        while (index < text.len) {
            const end = std.mem.indexOfScalarPos(u8, text, index, ':') orelse text.len;
            const piece = text[index..end];
            if (piece.len == 0) return null;
            if (end == text.len and std.mem.indexOfScalar(u8, piece, '.') != null) {
                if (count > 6) return null;
                const octets = parseIpv4(piece) orelse return null;
                groups[count] = (@as(u16, octets[0]) << 8) | octets[1];
                groups[count + 1] = (@as(u16, octets[2]) << 8) | octets[3];
                count += 2;
                break;
            }
            if (piece.len > 4 or count == 8) return null;
            groups[count] = std.fmt.parseInt(u16, piece, 16) catch return null;
            count += 1;
            if (end == text.len) break;
            if (end + 1 < text.len and text[end + 1] == ':') {
                if (gap != null) return null;
                gap = count;
                index = end + 2;
            } else {
                if (end + 1 == text.len) return null;
                index = end + 1;
            }
        }
        if (gap) |at| {
            if (count == 8) return null;
            const tail = count - at;
            var moved: usize = 0;
            while (moved < tail) : (moved += 1) groups[7 - moved] = groups[count - 1 - moved];
            for (groups[at .. 8 - tail]) |*group| group.* = 0;
        } else if (count != 8) return null;
        var bytes: [16]u8 = undefined;
        for (groups, 0..) |group, slot| {
            bytes[slot * 2] = @intCast(group >> 8);
            bytes[slot * 2 + 1] = @truncate(group);
        }
        return bytes;
    }

    /// Dotted IPv4, or RFC 5952 IPv6 (lowercase, longest zero run as "::",
    /// IPv4-mapped as ::ffff:a.b.c.d) with "%zone" when scoped.
    pub fn format(self: Address, buffer: []u8) error{NoSpaceLeft}![]const u8 {
        if (self.family == .ipv4)
            return std.fmt.bufPrint(buffer, "{d}.{d}.{d}.{d}", .{ self.bytes[0], self.bytes[1], self.bytes[2], self.bytes[3] });
        var writer: FixedText = .{ .buffer = buffer };
        if (self.ipv4Mapped()) |octets| {
            try writer.print("::ffff:{d}.{d}.{d}.{d}", .{ octets[0], octets[1], octets[2], octets[3] });
        } else {
            var groups: [8]u16 = undefined;
            for (&groups, 0..) |*group, slot| group.* = (@as(u16, self.bytes[slot * 2]) << 8) | self.bytes[slot * 2 + 1];
            var best_start: usize = 8;
            var best_len: usize = 0;
            var slot: usize = 0;
            while (slot < 8) {
                if (groups[slot] != 0) {
                    slot += 1;
                    continue;
                }
                const start = slot;
                while (slot < 8 and groups[slot] == 0) slot += 1;
                if (slot - start > best_len) {
                    best_start = start;
                    best_len = slot - start;
                }
            }
            if (best_len < 2) best_start = 8;
            slot = 0;
            while (slot < 8) {
                if (slot == best_start) {
                    try writer.print("::", .{});
                    slot += best_len;
                    continue;
                }
                if (slot != 0 and slot != best_start + best_len) try writer.print(":", .{});
                try writer.print("{x}", .{groups[slot]});
                slot += 1;
            }
        }
        if (self.scope_id != 0) try writer.print("%{d}", .{self.scope_id});
        return buffer[0..writer.end];
    }
};

const FixedText = struct {
    buffer: []u8,
    end: usize = 0,
    fn print(self: *FixedText, comptime layout: []const u8, values: anytype) error{NoSpaceLeft}!void {
        const text = try std.fmt.bufPrint(self.buffer[self.end..], layout, values);
        self.end += text.len;
    }
};

/// An address and TCP port, as bound or connected.
pub const Endpoint = struct {
    address: Address,
    port: u16,

    /// "a.b.c.d:port" or "[ipv6]:port".
    pub const max_text = Address.max_text + 8;

    pub fn format(self: Endpoint, buffer: []u8) error{NoSpaceLeft}![]const u8 {
        if (self.address.family == .ipv4) {
            const host = try self.address.format(buffer);
            const tail = try std.fmt.bufPrint(buffer[host.len..], ":{d}", .{self.port});
            return buffer[0 .. host.len + tail.len];
        }
        if (buffer.len < 2) return error.NoSpaceLeft;
        buffer[0] = '[';
        const host = try self.address.format(buffer[1..]);
        const tail = try std.fmt.bufPrint(buffer[1 + host.len ..], "]:{d}", .{self.port});
        return buffer[0 .. 1 + host.len + tail.len];
    }
};

pub const ListenOptions = struct {
    /// IPv6 listeners accept only IPv6 (IPV6_V6ONLY). False makes "::" a
    /// dual-stack listener whose IPv4 peers appear IPv4-mapped; it then
    /// conflicts with an IPv4 listener on the same port.
    ipv6_only: bool = true,
};

const In4 = if (is_windows) win.sockaddr_in else if (builtin.os.tag == .macos) darwin.sockaddr.in else linux.sockaddr.in;
const In6 = if (is_windows) win.sockaddr_in6 else if (builtin.os.tag == .macos) darwin.sockaddr.in6 else linux.sockaddr.in6;
const SocketAddress = extern union { v4: In4, v6: In6 };
const family_ipv4: c_int = if (is_windows) win.AF_INET else if (builtin.os.tag == .macos) darwin.AF.INET else linux.AF.INET;
const family_ipv6: c_int = if (is_windows) win.AF_INET6 else if (builtin.os.tag == .macos) darwin.AF.INET6 else linux.AF.INET6;

fn socketAddress(address: Address, port: u16, storage: *SocketAddress) u32 {
    if (address.family == .ipv4) {
        const octets: [4]u8 = address.bytes[0..4].*;
        storage.* = .{ .v4 = if (is_windows)
            .{ .sin_port = networkPort(port), .sin_addr = @bitCast(octets) }
        else
            .{ .port = networkPort(port), .addr = @bitCast(octets) } };
        return @sizeOf(In4);
    }
    storage.* = .{ .v6 = .{ .port = networkPort(port), .flowinfo = 0, .addr = address.bytes, .scope_id = address.scope_id } };
    return @sizeOf(In6);
}

fn decodeAddress(storage: *const SocketAddress) Error!Endpoint {
    const family: c_int = if (is_windows) storage.v4.sin_family else storage.v4.family;
    if (family == family_ipv4) {
        const port = if (is_windows) storage.v4.sin_port else storage.v4.port;
        const raw: u32 = if (is_windows) storage.v4.sin_addr else storage.v4.addr;
        return .{ .address = .ipv4(@bitCast(raw)), .port = networkPort(port) };
    }
    if (family != family_ipv6) return error.AddressFailed;
    var address: Address = .ipv6(storage.v6.addr);
    address.scope_id = storage.v6.scope_id;
    return .{ .address = address, .port = networkPort(storage.v6.port) };
}

/// Listen on the exact IPv4 address supplied by the application. Port 0 asks
/// the OS for an ephemeral port; use localPort to retrieve it.
pub fn listen(address: [4]u8, port: u16) Error!Socket {
    return listenOn(.ipv4(address), port, .{});
}

/// Listen on an IPv4 or IPv6 address (unspecified = every local address of
/// that family). Windows sets SO_EXCLUSIVEADDRUSE: no other socket can bind
/// the port's address while this listener exists, not even with
/// SO_REUSEADDR or a more specific address. Linux and macOS set SO_REUSEADDR
/// (a restart may bind over TIME_WAIT); a second live listener on the same
/// address and port still fails. BindFailed means the address is in use;
/// AddressUnavailable means no local interface has it, or the address
/// family (IPv6) is not available on this host.
pub fn listenOn(address: Address, port: u16, options: ListenOptions) Error!Socket {
    var storage: SocketAddress = undefined;
    const size = socketAddress(address, port, &storage);
    const family = if (address.family == .ipv4) family_ipv4 else family_ipv6;
    const v6only: c_int = @intFromBool(options.ipv6_only);
    if (is_windows) {
        const fd = win.socket(family, win.SOCK_STREAM, win.IPPROTO_TCP);
        if (fd == invalid_socket) return if (win.WSAGetLastError() == 10047) error.AddressUnavailable else error.SocketFailed;
        errdefer close(fd);
        try nonblocking(fd);
        const exclusive: c_int = 1;
        if (win.setsockopt(fd, win.SOL_SOCKET, win.SO_EXCLUSIVEADDRUSE, &exclusive, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
        if (address.family == .ipv6 and win.setsockopt(fd, win.IPPROTO_IPV6, win.IPV6_V6ONLY, &v6only, @sizeOf(c_int)) != 0)
            return error.ConfigureFailed;
        if (win.bind(fd, @ptrCast(&storage), @intCast(size)) != 0)
            return if (win.WSAGetLastError() == 10049) error.AddressUnavailable else error.BindFailed;
        if (win.listen(fd, 128) != 0) return error.ListenFailed;
        return fd;
    } else if (builtin.os.tag == .linux) {
        const rc = linux.socket(@intCast(family), linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AFNOSUPPORT => return error.AddressUnavailable,
            else => return error.SocketFailed,
        }
        const fd: Socket = @intCast(rc);
        errdefer close(fd);
        const enabled: c_int = 1;
        if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&enabled), @sizeOf(c_int))) != .SUCCESS)
            return error.ConfigureFailed;
        if (address.family == .ipv6 and linux.errno(linux.setsockopt(fd, linux.IPPROTO.IPV6, linux.IPV6.V6ONLY, @ptrCast(&v6only), @sizeOf(c_int))) != .SUCCESS)
            return error.ConfigureFailed;
        switch (linux.errno(linux.bind(fd, @ptrCast(&storage), size))) {
            .SUCCESS => {},
            .ADDRNOTAVAIL => return error.AddressUnavailable,
            else => return error.BindFailed,
        }
        if (linux.errno(linux.listen(fd, 128)) != .SUCCESS) return error.ListenFailed;
        return fd;
    } else if (builtin.os.tag == .macos) {
        const fd = darwin.socket(@intCast(family), darwin.SOCK.STREAM, darwin.IPPROTO.TCP);
        if (fd < 0) return if (darwin.errno(fd) == .AFNOSUPPORT) error.AddressUnavailable else error.SocketFailed;
        errdefer close(fd);
        try nonblocking(fd);
        const enabled: c_int = 1;
        if (darwin.setsockopt(fd, darwin.SOL.SOCKET, darwin.SO.REUSEADDR, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
        if (address.family == .ipv6 and darwin.setsockopt(fd, darwin.IPPROTO.IPV6, darwin.IPV6.V6ONLY, &v6only, @sizeOf(c_int)) != 0)
            return error.ConfigureFailed;
        if (darwin.bind(fd, @ptrCast(&storage), size) != 0)
            return if (darwin.errno(@as(c_int, -1)) == .ADDRNOTAVAIL) error.AddressUnavailable else error.BindFailed;
        if (darwin.listen(fd, 128) != 0) return error.ListenFailed;
        return fd;
    } else if (is_sb0) {
        // The SB0 ABI revision 1 TCP device is IPv4 only.
        if (address.family != .ipv4) return error.AddressUnavailable;
        return switch (sb0.tcpListen(address.bytes[0..4].*, port, 128)) {
            .ok => |id| sb0Id(id) orelse error.SocketFailed,
            .would_block => error.ListenFailed,
            .failed => |status| switch (status) {
                .not_supported => error.UnsupportedPlatform,
                // invalid_argument: port 0 (the SB0 ABI has no ephemeral listen).
                .already_exists, .resource_busy, .permission_denied, .invalid_argument => error.BindFailed,
                .quota_exceeded, .out_of_memory => error.SocketFailed,
                else => error.ListenFailed,
            },
        };
    } else return error.UnsupportedPlatform;
}

/// Kernel ids are small non-negative integers; anything else is a broken reply.
fn sb0Id(value: u64) ?Socket {
    return if (value <= 0x7fffffff) @intCast(value) else null;
}

pub fn localPort(fd: Socket) Error!u16 {
    return (try localEndpoint(fd)).port;
}

/// The address and port a socket is bound to (a listener's actual address).
pub fn localEndpoint(fd: Socket) Error!Endpoint {
    return socketName(fd, false);
}

/// The connected peer's address and port.
pub fn peerEndpoint(fd: Socket) Error!Endpoint {
    return socketName(fd, true);
}

fn socketName(fd: Socket, peer: bool) Error!Endpoint {
    var storage: SocketAddress = std.mem.zeroes(SocketAddress);
    if (is_windows) {
        var size: c_int = @sizeOf(SocketAddress);
        const rc = if (peer) win.getpeername(fd, @ptrCast(&storage), &size) else win.getsockname(fd, @ptrCast(&storage), &size);
        if (rc != 0) return error.AddressFailed;
    } else if (builtin.os.tag == .linux) {
        var size: linux.socklen_t = @sizeOf(SocketAddress);
        const rc = if (peer) linux.getpeername(fd, @ptrCast(&storage), &size) else linux.getsockname(fd, @ptrCast(&storage), &size);
        if (linux.errno(rc) != .SUCCESS) return error.AddressFailed;
    } else if (builtin.os.tag == .macos) {
        var size: darwin.socklen_t = @sizeOf(SocketAddress);
        const rc = if (peer) darwin.getpeername(fd, @ptrCast(&storage), &size) else darwin.getsockname(fd, @ptrCast(&storage), &size);
        if (rc != 0) return error.AddressFailed;
    } else if (is_sb0) {
        const endpoints = sb0.tcpEndpoints(fd) orelse return error.AddressFailed;
        const ip = if (peer) endpoints.remote_ip else endpoints.local_ip;
        const port = if (peer) endpoints.remote_port else endpoints.local_port;
        if (port == 0) return error.AddressFailed;
        return .{ .address = .ipv4(ip), .port = port };
    } else return error.UnsupportedPlatform;
    return decodeAddress(&storage);
}

/// The connected peer's IPv4 address (network byte order), or null when
/// the socket has no IPv4 peer or the query fails.
pub fn peerIpv4(fd: Socket) ?[4]u8 {
    if (fd == invalid_socket) return null;
    if (is_windows) {
        var addr: win.sockaddr_in = .{};
        var size: c_int = @sizeOf(win.sockaddr_in);
        if (WinPeer.getpeername(fd, &addr, &size) != 0 or addr.sin_family != win.AF_INET) return null;
        return @bitCast(addr.sin_addr);
    } else if (builtin.os.tag == .linux) {
        var addr: linux.sockaddr.in = .{ .port = 0, .addr = 0 };
        var size: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getpeername(fd, @ptrCast(&addr), &size)) != .SUCCESS or addr.family != linux.AF.INET) return null;
        return @bitCast(addr.addr);
    } else if (builtin.os.tag == .macos) {
        var addr: darwin.sockaddr.in = .{ .port = 0, .addr = 0 };
        var size: darwin.socklen_t = @sizeOf(darwin.sockaddr.in);
        if (darwin.getpeername(fd, @ptrCast(&addr), &size) != 0 or addr.family != darwin.AF.INET) return null;
        return @bitCast(addr.addr);
    } else if (is_sb0) {
        return sb0.tcpPeerIpv4(fd);
    }
    return null;
}
const WinPeer = struct {
    extern "ws2_32" fn getpeername(win.SOCKET, *win.sockaddr_in, *c_int) callconv(.winapi) c_int;
};

/// Linux's stable kernel identity for this socket, across file descriptor
/// reuse. Other platforms and unavailable socket options have no cookie.
pub fn socketCookie(fd: Socket) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    var cookie: u64 = 0;
    var size: linux.socklen_t = @sizeOf(u64);
    const so_cookie = 57;
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, so_cookie, @ptrCast(&cookie), &size);
    if (linux.errno(rc) != .SUCCESS or size != @sizeOf(u64) or cookie == 0) return null;
    return cookie;
}

pub const LocalFlowRegistry = if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64)
    @import("tcp_local_flow.sig").Registry
else
    void;

/// null means the accept queue is empty. Accepted sockets are nonblocking,
/// have TCP_NODELAY enabled, and must be closed by the caller.
pub fn accept(listener: Socket) Error!?Socket {
    while (true) {
        if (is_windows) {
            const fd = win.accept(listener, null, null);
            if (fd == invalid_socket) {
                const code = win.WSAGetLastError();
                if (code == win.WSAEWOULDBLOCK) return null;
                if (code == 10004 or code == 10053) continue; // WSAEINTR, WSAECONNABORTED
                return error.AcceptFailed;
            }
            errdefer close(fd);
            try nonblocking(fd);
            const enabled: c_int = 1;
            if (win.setsockopt(fd, win.IPPROTO_TCP, win.TCP_NODELAY, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
            return fd;
        } else if (builtin.os.tag == .linux) {
            const rc = linux.accept4(listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .AGAIN => return null,
                .INTR, .CONNABORTED => continue,
                else => return error.AcceptFailed,
            }
            const fd: Socket = @intCast(rc);
            errdefer close(fd);
            const enabled: c_int = 1;
            if (linux.errno(linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&enabled), @sizeOf(c_int))) != .SUCCESS)
                return error.ConfigureFailed;
            return fd;
        } else if (builtin.os.tag == .macos) {
            const fd = darwin.accept(listener, null, null);
            if (fd < 0) {
                switch (darwin.errno(fd)) {
                    .AGAIN => return null,
                    .INTR, .CONNABORTED => continue,
                    else => return error.AcceptFailed,
                }
            }
            errdefer close(fd);
            try nonblocking(fd);
            const enabled: c_int = 1;
            if (darwin.setsockopt(fd, darwin.IPPROTO.TCP, darwin.TCP.NODELAY, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
            return fd;
        } else if (is_sb0) {
            // Kernel connections are nonblocking and send without Nagle delay.
            return switch (sb0.tcpAccept(listener)) {
                .ok => |id| sb0Id(id) orelse error.AcceptFailed,
                .would_block => null,
                .failed => |status| if (status == .interrupted) continue else error.AcceptFailed,
            };
        } else return error.UnsupportedPlatform;
    }
}

/// null means would-block; zero means an orderly peer shutdown when buf is
/// nonempty. Empty buffers return zero without probing the connection.
pub fn recv(fd: Socket, buf: []u8) Error!?usize {
    if (buf.len == 0) return 0;
    while (true) {
        if (is_windows) {
            const rc = win.recv(fd, buf.ptr, @intCast(@min(buf.len, 0x7fffffff)), 0);
            if (rc >= 0) return @intCast(rc);
            const code = win.WSAGetLastError();
            if (code == win.WSAEWOULDBLOCK) return null;
            if (code == 10004) continue;
            return error.ReceiveFailed;
        } else if (builtin.os.tag == .linux) {
            const rc = linux.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => return rc,
                .AGAIN => return null,
                .INTR => continue,
                else => return error.ReceiveFailed,
            }
        } else if (builtin.os.tag == .macos) {
            const rc = darwin.recv(fd, buf.ptr, buf.len, 0);
            if (rc >= 0) return @intCast(rc);
            switch (darwin.errno(rc)) {
                .AGAIN => return null,
                .INTR => continue,
                else => return error.ReceiveFailed,
            }
        } else if (is_sb0) {
            return switch (sb0.tcpRead(fd, buf)) {
                .ok => |n| if (n <= buf.len) @intCast(n) else error.ReceiveFailed,
                .would_block => null,
                .failed => |status| if (status == .interrupted) continue else error.ReceiveFailed,
            };
        } else return error.UnsupportedPlatform;
    }
}

/// May send fewer bytes than requested. null means would-block. Linux uses
/// MSG_NOSIGNAL and Darwin sockets have SO_NOSIGPIPE, preventing termination
/// when a disconnected peer is written to.
pub fn send(fd: Socket, buf: []const u8) Error!?usize {
    if (buf.len == 0) return 0;
    while (true) {
        if (is_windows) {
            const rc = win.send(fd, buf.ptr, @intCast(@min(buf.len, 0x7fffffff)), 0);
            if (rc >= 0) return @intCast(rc);
            const code = win.WSAGetLastError();
            if (code == win.WSAEWOULDBLOCK) return null;
            if (code == 10004) continue;
            return error.SendFailed;
        } else if (builtin.os.tag == .linux) {
            const rc = linux.sendto(fd, buf.ptr, buf.len, linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => return rc,
                .AGAIN => return null,
                .INTR => continue,
                else => return error.SendFailed,
            }
        } else if (builtin.os.tag == .macos) {
            const rc = darwin.send(fd, buf.ptr, buf.len, 0);
            if (rc >= 0) return @intCast(rc);
            switch (darwin.errno(rc)) {
                .AGAIN => return null,
                .INTR => continue,
                else => return error.SendFailed,
            }
        } else if (is_sb0) {
            return switch (sb0.tcpWrite(fd, buf)) {
                .ok => |n| if (n <= buf.len) @intCast(n) else error.SendFailed,
                .would_block => null,
                .failed => |status| if (status == .interrupted) continue else error.SendFailed,
            };
        } else return error.UnsupportedPlatform;
    }
}

/// Whether the peer has closed its sending side, or reset the connection,
/// with no unread byte left: a one-byte peek (nonblocking, nothing
/// consumed) returns zero or a reset. A would-block or unread data is
/// "open", so a client that pipelined more requests before closing is not
/// treated as gone until they are read. For execution checkpoints of a
/// running statement; one system call, so callers rate-limit it.
pub fn peerClosed(fd: Socket) bool {
    if (fd == invalid_socket) return true;
    var byte: [1]u8 = undefined;
    if (is_windows) {
        const peek: c_int = 2; // MSG_PEEK
        const rc = win.recv(fd, &byte, 1, peek);
        if (rc == 0) return true;
        if (rc > 0) return false;
        const code = win.WSAGetLastError();
        // WSAENETRESET, WSAECONNABORTED, WSAECONNRESET, WSAESHUTDOWN.
        return code == 10052 or code == 10053 or code == win.WSAECONNRESET or code == 10058;
    } else if (builtin.os.tag == .linux) {
        const rc = linux.recvfrom(fd, &byte, 1, linux.MSG.PEEK | linux.MSG.DONTWAIT, null, null);
        return switch (linux.errno(rc)) {
            .SUCCESS => rc == 0,
            .AGAIN, .INTR => false,
            else => true,
        };
    } else if (builtin.os.tag == .macos) {
        const rc = darwin.recv(fd, &byte, 1, darwin.MSG.PEEK | darwin.MSG.DONTWAIT);
        if (rc == 0) return true;
        if (rc > 0) return false;
        return switch (darwin.errno(rc)) {
            .AGAIN, .INTR => false,
            else => true,
        };
    } else if (is_sb0) {
        // The SB0 TCP device has no peek: a peer that finished sending
        // (FIN) or a gone connection counts as closed even with unread bytes.
        _ = &byte;
        const events = sb0.tcpEvents(fd) orelse return true;
        return events.peer_closed or events.hangup or events.invalid;
    }
    return false;
}

pub fn close(fd: Socket) void {
    if (fd == invalid_socket) return;
    if (is_windows) {
        _ = win.closesocket(fd);
    } else if (builtin.os.tag == .linux) {
        // Do not retry close on EINTR: Linux has already released the fd.
        _ = linux.close(fd);
    } else if (builtin.os.tag == .macos) {
        // A retry could close a descriptor reused by another operation.
        _ = darwin.close(fd);
    } else if (is_sb0) {
        sb0.tcpClose(fd);
    }
}

/// Wait with fixed-size stack storage. Returns listener readiness. Invalid
/// socket entries are ignored. readable and writable must match clients.len.
/// writable is an input/output mask: request write readiness only for sockets
/// with pending output; all active sockets are monitored for reads/errors.
/// EINTR returns no readiness promptly so the application can check shutdown.
pub fn wait(listener: Socket, clients: []const Socket, readable: []bool, writable: []bool, timeout_ms: u32) Error!bool {
    if (clients.len > max_clients or clients.len != readable.len or clients.len != writable.len) return error.InvalidSet;
    @memset(readable, true);
    return waitMasked(listener, clients, readable, writable, timeout_ms);
}

/// Like wait, with readable also an input/output interest mask. Disable read
/// interest while a connection has a pending response to apply TCP backpressure
/// without a busy loop on its already-buffered next request. Error/hangup events
/// may still mark a socket readable so a disconnected client can be released.
pub fn waitMasked(listener: Socket, clients: []const Socket, readable: []bool, writable: []bool, timeout_ms: u32) Error!bool {
    if (clients.len > max_clients or clients.len != readable.len or clients.len != writable.len) return error.InvalidSet;
    if (is_windows) {
        var reads: win.fd_set = .{};
        var writes: win.fd_set = .{};
        var errors: win.fd_set = .{};
        if (listener != invalid_socket) add(&reads, listener);
        for (clients, readable, writable) |fd, wants_read, wants_write| {
            if (fd == invalid_socket) continue;
            if (wants_read) add(&reads, fd);
            add(&errors, fd);
            if (wants_write) add(&writes, fd);
        }
        @memset(readable, false);
        @memset(writable, false);
        if (reads.fd_count == 0 and writes.fd_count == 0 and errors.fd_count == 0) return error.InvalidSet;
        var timeout: win.timeval = .{ .tv_sec = @intCast(timeout_ms / 1000), .tv_usec = @intCast((timeout_ms % 1000) * 1000) };
        const rc = win.select(0, &reads, &writes, &errors, &timeout);
        if (rc == win.SOCKET_ERROR) {
            if (win.WSAGetLastError() == 10004) return false;
            return error.WaitFailed;
        }
        for (clients, readable, writable) |fd, *r, *w| {
            if (fd == invalid_socket) continue;
            r.* = contains(&reads, fd) or contains(&errors, fd);
            w.* = contains(&writes, fd);
        }
        return listener != invalid_socket and contains(&reads, listener);
    }
    var descriptors: [max_clients + 1]WaitDescriptor = undefined;
    return waitMaskedWithScratch(listener, clients, readable, writable, timeout_ms, &descriptors);
}

/// The caller supplies at least clients.len + 1 native descriptors, including
/// a slot for the listener. Interest and readiness follow waitMasked. Socket,
/// mask and scratch memory must be disjoint. The caller owns the socket set
/// throughout the wait. Hosted Windows needs at least one valid descriptor.
pub fn waitMaskedWithScratch(listener: Socket, clients: []const Socket, readable: []bool, writable: []bool, timeout_ms: u32, scratch: []WaitDescriptor) Error!bool {
    if (clients.len != readable.len or clients.len != writable.len or
        clients.len >= std.math.maxInt(u32) or scratch.len <= clients.len) return error.InvalidSet;
    if (comptime !is_windows and builtin.os.tag != .linux and builtin.os.tag != .macos and !is_sb0) return error.UnsupportedPlatform;
    const Poll = if (is_windows) win.SOCKET_POLL else if (is_sb0) sb0.POLL else if (builtin.os.tag == .macos) darwin.POLL else linux.POLL;
    // Winsock's priority band is the exceptional condition monitored by the
    // small select wrapper. It also supplies interest on write-blocked sockets.
    const priority: i16 = if (is_windows) win.SOCKET_POLL.RDBAND else 0;
    const descriptors = scratch[0 .. clients.len + 1];
    descriptors[0] = .{ .fd = listener, .events = Poll.IN, .revents = 0 };
    var has_socket = listener != invalid_socket;
    for (clients, readable, writable, descriptors[1..]) |fd, wants_read, wants_write, *item| {
        has_socket = has_socket or fd != invalid_socket;
        const events = @as(i16, if (wants_read) Poll.IN else 0) | @as(i16, if (wants_write) Poll.OUT else 0) | priority;
        item.* = .{ .fd = fd, .events = events, .revents = 0 };
    }
    @memset(readable, false);
    @memset(writable, false);
    const timeout: i32 = @intCast(@min(timeout_ms, 0x7fffffff));
    if (is_windows) {
        if (!has_socket) return error.InvalidSet;
        if (win.WSAPoll(descriptors.ptr, @intCast(descriptors.len), timeout) == win.SOCKET_ERROR) {
            if (win.WSAGetLastError() == 10004) return false;
            return error.WaitFailed;
        }
    } else if (is_sb0) {
        // Parks between non-blocking polls; slots with fd -1 come back clear.
        switch (sb0.tcpPoll(descriptors, @intCast(timeout))) {
            .ok, .would_block => {},
            .failed => |status| if (status == .interrupted or status == .timeout) return false else return error.WaitFailed,
        }
    } else if (builtin.os.tag == .linux) {
        const rc = linux.poll(descriptors.ptr, descriptors.len, timeout);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => return false,
            else => return error.WaitFailed,
        }
    } else if (darwin.poll(descriptors.ptr, @intCast(descriptors.len), timeout) < 0) {
        if (darwin.errno(@as(c_int, -1)) == .INTR) return false;
        return error.WaitFailed;
    }
    for (readable, writable, descriptors[1..]) |*r, *w, descriptor| {
        if (descriptor.fd == invalid_socket) continue;
        r.* = descriptor.revents & (Poll.IN | Poll.ERR | Poll.HUP | Poll.NVAL | priority) != 0;
        w.* = descriptor.revents & Poll.OUT != 0;
    }
    return listener != invalid_socket and descriptors[0].revents & Poll.IN != 0;
}

/// Two connected stream sockets that never leave the process, both
/// nonblocking and usable with send, recv, waitMasked and close (bytes
/// written to one are read from the other). Linux and macOS: an AF_UNIX
/// socketpair. Windows (no socketpair): a loopback TCP connection accepted
/// from a listener on an ephemeral port. SB0: DeviceIoOp.tcp_pair (ABI
/// revision 2; an older kernel gives UnsupportedPlatform). Windows callers
/// pair this with init/deinit.
pub fn pair() Error![2]Socket {
    if (is_windows) {
        const loopback: [4]u8 = .{ 127, 0, 0, 1 };
        const listener = try listen(loopback, 0);
        defer close(listener);
        var storage: SocketAddress = undefined;
        const size = socketAddress(.ipv4(loopback), try localPort(listener), &storage);
        // A blocking connect to a listening loopback socket completes from
        // the backlog at once; the socket turns nonblocking afterwards.
        const sender = win.socket(win.AF_INET, win.SOCK_STREAM, win.IPPROTO_TCP);
        if (sender == invalid_socket) return error.SocketFailed;
        errdefer close(sender);
        if (win.connect(sender, @ptrCast(&storage), @intCast(size)) != 0) return error.SocketFailed;
        try nonblocking(sender);
        const enabled: c_int = 1;
        if (win.setsockopt(sender, win.IPPROTO_TCP, win.TCP_NODELAY, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
        const sender_port = try localPort(sender);
        // This pair's own connection; a stranger that found the ephemeral
        // port first is closed.
        var tries: usize = 0;
        while (tries < 500) : (tries += 1) {
            var none_read = [1]bool{false};
            var none_write = [1]bool{false};
            if (!try waitMasked(listener, &.{invalid_socket}, &none_read, &none_write, 10)) continue;
            const accepted = (try accept(listener)) orelse continue;
            const peer = peerEndpoint(accepted) catch {
                close(accepted);
                continue;
            };
            if (peer.port != sender_port) {
                close(accepted);
                continue;
            }
            return .{ accepted, sender };
        }
        return error.AcceptFailed;
    } else if (builtin.os.tag == .linux) {
        var fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS)
            return error.SocketFailed;
        return fds;
    } else if (builtin.os.tag == .macos) {
        var fds: [2]c_int = undefined;
        if (darwin.socketpair(darwin.AF.UNIX, darwin.SOCK.STREAM, 0, &fds) != 0) return error.SocketFailed;
        errdefer {
            close(fds[0]);
            close(fds[1]);
        }
        try nonblocking(fds[0]);
        try nonblocking(fds[1]);
        return fds;
    } else if (is_sb0) {
        return switch (sb0.tcpPair()) {
            .ok => |ids| .{ ids[0], ids[1] },
            .failed => |status| switch (status) {
                .not_supported => error.UnsupportedPlatform,
                else => error.SocketFailed,
            },
        };
    } else return error.UnsupportedPlatform;
}

/// A wakeup one thread delivers to another that waits in waitMasked (the
/// self-pipe pattern over `pair`): the waiting thread passes `receiver` as
/// the wait's listener, which reports ready once notify ran. Wakeups
/// coalesce: notify sends a byte only when none is pending; drain reads
/// what was sent, then clears that, so a notify after drain always wakes
/// the next wait.
/// A wakeup carries no data: the woken thread re-checks its own state after
/// drain. No allocation; two sockets per waker.
pub const Waker = struct {
    receiver: Socket = invalid_socket,
    sender: Socket = invalid_socket,
    pending: std.atomic.Value(bool) = .init(false),

    pub fn open(self: *Waker) Error!void {
        const ends = try pair();
        self.* = .{ .receiver = ends[0], .sender = ends[1] };
    }

    pub fn close(self: *Waker) void {
        if (self.sender != invalid_socket) tcp_close(self.sender);
        if (self.receiver != invalid_socket) tcp_close(self.receiver);
        self.* = .{};
    }

    pub fn opened(self: *const Waker) bool {
        return self.receiver != invalid_socket;
    }

    /// Any thread. At most one byte is in flight, so the send cannot find
    /// the buffer full; a failed send leaves the waiter to its timeout.
    pub fn notify(self: *Waker) void {
        if (self.sender == invalid_socket) return;
        if (self.pending.swap(true, .seq_cst)) return;
        _ = send(self.sender, "w") catch {};
    }

    /// The waiting thread, after its wait reported `receiver` ready. Reads
    /// first, then clears `pending`: clearing first would let a notify
    /// between the two set `pending` and have its byte read here, leaving
    /// `pending` set with no byte, so every later notify would be skipped.
    /// In this order a notify that still sees `pending` set ran before the
    /// clear, and the caller's state check after drain sees its change.
    pub fn drain(self: *Waker) void {
        if (self.receiver == invalid_socket) return;
        var buffer: [16]u8 = undefined;
        while (true) {
            const received = (recv(self.receiver, &buffer) catch break) orelse break;
            if (received == 0) break;
        }
        self.pending.store(false, .seq_cst);
    }
};

const tcp_close = close;

fn nonblocking(fd: Socket) Error!void {
    if (is_windows) {
        var enabled: c_ulong = 1;
        if (win.ioctlsocket(fd, win.FIONBIO, &enabled) != 0) return error.ConfigureFailed;
    } else if (builtin.os.tag == .macos) {
        const flags = darwin.fcntl(fd, darwin.F.GETFL);
        if (flags < 0) return error.ConfigureFailed;
        const nonblock: c_int = @bitCast(@as(darwin.O, .{ .NONBLOCK = true }));
        if (darwin.fcntl(fd, darwin.F.SETFL, flags | nonblock) < 0) return error.ConfigureFailed;
        if (darwin.fcntl(fd, darwin.F.SETFD, @as(c_int, darwin.FD_CLOEXEC)) < 0) return error.ConfigureFailed;
        const enabled: c_int = 1;
        if (darwin.setsockopt(fd, darwin.SOL.SOCKET, darwin.SO.NOSIGPIPE, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
    }
}

fn add(set: *win.fd_set, fd: Socket) void {
    set.fd_array[set.fd_count] = fd;
    set.fd_count += 1;
}

fn contains(set: *const win.fd_set, fd: Socket) bool {
    for (set.fd_array[0..set.fd_count]) |value| if (value == fd) return true;
    return false;
}

fn networkPort(value: u16) u16 {
    return if (builtin.cpu.arch.endian() == .little) @byteSwap(value) else value;
}
