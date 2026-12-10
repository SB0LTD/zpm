//! Bounded nonblocking IPv4 TCP sockets for single-threaded servers (Layer 1).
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

/// Listen on the exact IPv4 address supplied by the application. Port 0 asks
/// the OS for an ephemeral port; use localPort to retrieve it.
pub fn listen(address: [4]u8, port: u16) Error!Socket {
    if (is_windows) {
        const fd = win.socket(win.AF_INET, win.SOCK_STREAM, win.IPPROTO_TCP);
        if (fd == invalid_socket) return error.SocketFailed;
        errdefer close(fd);
        try nonblocking(fd);
        var addr: win.sockaddr_in = .{ .sin_port = networkPort(port), .sin_addr = @bitCast(address) };
        if (win.bind(fd, &addr, @sizeOf(win.sockaddr_in)) != 0) return error.BindFailed;
        if (win.listen(fd, 128) != 0) return error.ListenFailed;
        return fd;
    } else if (builtin.os.tag == .linux) {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: Socket = @intCast(rc);
        errdefer close(fd);
        const enabled: c_int = 1;
        if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&enabled), @sizeOf(c_int))) != .SUCCESS)
            return error.ConfigureFailed;
        const addr: linux.sockaddr.in = .{ .port = networkPort(port), .addr = @bitCast(address) };
        if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.BindFailed;
        if (linux.errno(linux.listen(fd, 128)) != .SUCCESS) return error.ListenFailed;
        return fd;
    } else if (builtin.os.tag == .macos) {
        const fd = darwin.socket(darwin.AF.INET, darwin.SOCK.STREAM, darwin.IPPROTO.TCP);
        if (fd < 0) return error.SocketFailed;
        errdefer close(fd);
        try nonblocking(fd);
        const enabled: c_int = 1;
        if (darwin.setsockopt(fd, darwin.SOL.SOCKET, darwin.SO.REUSEADDR, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
        const addr: darwin.sockaddr.in = .{ .port = networkPort(port), .addr = @bitCast(address) };
        if (darwin.bind(fd, @ptrCast(&addr), @sizeOf(darwin.sockaddr.in)) != 0) return error.BindFailed;
        if (darwin.listen(fd, 128) != 0) return error.ListenFailed;
        return fd;
    } else if (is_sb0) {
        return switch (sb0.tcpListen(address, port, 128)) {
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
    if (is_windows) {
        var addr: win.sockaddr_in = .{};
        var size: c_int = @sizeOf(win.sockaddr_in);
        if (win.getsockname(fd, &addr, &size) != 0) return error.AddressFailed;
        return networkPort(addr.sin_port);
    } else if (builtin.os.tag == .linux) {
        var addr: linux.sockaddr.in = .{ .port = 0, .addr = 0 };
        var size: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&addr), &size)) != .SUCCESS) return error.AddressFailed;
        return networkPort(addr.port);
    } else if (builtin.os.tag == .macos) {
        var addr: darwin.sockaddr.in = .{ .port = 0, .addr = 0 };
        var size: darwin.socklen_t = @sizeOf(darwin.sockaddr.in);
        if (darwin.getsockname(fd, @ptrCast(&addr), &size) != 0) return error.AddressFailed;
        return networkPort(addr.port);
    } else if (is_sb0) {
        return switch (sb0.tcpLocalPort(fd)) {
            .ok => |port| if (port != 0 and port <= 0xffff) @intCast(port) else error.AddressFailed,
            else => error.AddressFailed,
        };
    } else return error.UnsupportedPlatform;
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
