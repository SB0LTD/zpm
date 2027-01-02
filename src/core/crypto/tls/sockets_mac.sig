//! TCP sockets of macOS under the names and types that `win32` gives
//! Winsock's, so that the code above is the same for both: a program picks
//! one of the two by its system. libc only.
//!
//! A socket here is a descriptor, widened. Every one is closed in programs
//! that are started, and writing to a peer that left is an error, never a
//! signal. Calls that a signal interrupted are made again.
const std = @import("std");
const c = std.c;

pub const SOCKET = usize;
pub const INVALID_SOCKET: SOCKET = ~@as(SOCKET, 0);
pub const SOCKET_ERROR: c_int = -1;

pub const AF_INET: c_int = 2;
pub const AF_INET6: c_int = 30;
pub const SOCK_STREAM: c_int = 1;
pub const IPPROTO_TCP: c_int = 6;
pub const SOL_SOCKET: c_int = 0xffff;
pub const SO_REUSEADDR: c_int = 0x0004;
pub const SO_SNDTIMEO: c_int = 0x1005;
pub const SO_RCVTIMEO: c_int = 0x1006;
pub const SO_ERROR: c_int = 0x1007;
pub const TCP_NODELAY: c_int = 1;
pub const FIONBIO: c_long = 1;
pub const SD_BOTH: c_int = 2;

/// What `WSAGetLastError` answers here: errno's numbers.
pub const WSAEWOULDBLOCK: c_int = 35;
pub const WSAEINPROGRESS: c_int = 36;
pub const WSAECONNRESET: c_int = 54;
pub const EACCES: c_int = 13;
pub const EADDRINUSE: c_int = 48;
pub const ECONNREFUSED: c_int = 61;

pub const SOCKET_POLL = struct {
    pub const IN: i16 = 0x001;
    pub const OUT: i16 = 0x004;
    pub const ERR: i16 = 0x008;
    pub const HUP: i16 = 0x010;
    pub const NVAL: i16 = 0x020;
};
pub const WSAPOLLFD = extern struct { fd: SOCKET, events: i16, revents: i16 };

/// <netinet/in.h>: here the length comes first.
pub const sockaddr_in = extern struct {
    sin_len: u8 = @sizeOf(sockaddr_in),
    sin_family: u8 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: u32 = 0,
    sin_zero: [8]u8 = @splat(0),
};
/// <netdb.h>; the same on both processors.
pub const addrinfo = extern struct {
    ai_flags: c_int = 0,
    ai_family: c_int = 0,
    ai_socktype: c_int = 0,
    ai_protocol: c_int = 0,
    ai_addrlen: c.socklen_t = 0,
    ai_canonname: ?[*:0]u8 = null,
    ai_addr: ?*sockaddr_in = null,
    ai_next: ?*addrinfo = null,
};
/// SO_RCVTIMEO and SO_SNDTIMEO take this, not milliseconds.
pub const Timeout = extern struct {
    sec: i64,
    usec: i32,
    pub fn of(ms: u32) Timeout {
        return .{ .sec = ms / 1000, .usec = @intCast((ms % 1000) * 1000) };
    }
};
comptime {
    std.debug.assert(@sizeOf(sockaddr_in) == 16 and @sizeOf(addrinfo) == 48 and @sizeOf(Timeout) == 16);
}

const C = struct {
    extern "c" fn getaddrinfo(?[*:0]const u8, ?[*:0]const u8, ?*const addrinfo, *?*addrinfo) c_int;
    extern "c" fn freeaddrinfo(*addrinfo) void;
};

fn descriptor(s: SOCKET) c_int {
    return std.math.cast(c_int, s) orelse -1;
}
fn interrupted() bool {
    return c._errno().* == 4;
}

pub fn WSAGetLastError() c_int {
    return c._errno().*;
}
pub fn htons(v: u16) u16 {
    return std.mem.nativeToBig(u16, v);
}
pub fn ntohs(v: u16) u16 {
    return std.mem.bigToNative(u16, v);
}

/// Not inherited, no SIGPIPE. A failure closes it.
fn prepared(fd: c_int) SOCKET {
    if (fd < 0) return INVALID_SOCKET;
    const one: c_int = 1;
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0 or
        c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int)) != 0)
    {
        _ = c.close(fd);
        return INVALID_SOCKET;
    }
    return @intCast(fd);
}
pub fn socket(family: c_int, kind: c_int, protocol: c_int) SOCKET {
    return prepared(c.socket(@intCast(family), @intCast(kind), @intCast(protocol)));
}
pub fn accept(s: SOCKET, from: ?*sockaddr_in, len: ?*c_int) SOCKET {
    while (true) {
        const fd = c.accept(descriptor(s), @ptrCast(from), @ptrCast(len));
        if (fd < 0 and interrupted()) continue;
        return prepared(fd);
    }
}
pub fn closesocket(s: SOCKET) c_int {
    return c.close(descriptor(s));
}
pub fn shutdown(s: SOCKET, how: c_int) c_int {
    return c.shutdown(descriptor(s), how);
}
pub fn bind(s: SOCKET, to: *const sockaddr_in, len: c_int) c_int {
    return c.bind(descriptor(s), @ptrCast(to), @intCast(len));
}
pub fn listen(s: SOCKET, waiting: c_int) c_int {
    return c.listen(descriptor(s), @intCast(waiting));
}
/// An interrupted one goes on by itself: it reads as in progress.
pub fn connect(s: SOCKET, to: *const sockaddr_in, len: c_int) c_int {
    const got = c.connect(descriptor(s), @ptrCast(to), @intCast(len));
    if (got != 0 and interrupted()) c._errno().* = WSAEINPROGRESS;
    return got;
}
pub fn getsockname(s: SOCKET, out: *sockaddr_in, len: *c_int) c_int {
    return c.getsockname(descriptor(s), @ptrCast(out), @ptrCast(len));
}
pub fn getpeername(s: SOCKET, out: *sockaddr_in, len: *c_int) c_int {
    return c.getpeername(descriptor(s), @ptrCast(out), @ptrCast(len));
}
pub fn setsockopt(s: SOCKET, level: c_int, name: c_int, value: *const anyopaque, len: c_int) c_int {
    return c.setsockopt(descriptor(s), level, @intCast(name), value, @intCast(len));
}
pub fn getsockopt(s: SOCKET, level: c_int, name: c_int, value: *anyopaque, len: *c_int) c_int {
    return c.getsockopt(descriptor(s), level, @intCast(name), value, @ptrCast(len));
}
/// Only FIONBIO: whether calls return at once instead of waiting.
pub fn ioctlsocket(s: SOCKET, what: c_long, on: *c_ulong) c_int {
    if (what != FIONBIO) return -1;
    const fd = descriptor(s);
    const now = c.fcntl(fd, c.F.GETFL);
    if (now < 0) return -1;
    const bit: c_int = @bitCast(@as(c.O, .{ .NONBLOCK = true }));
    return if (c.fcntl(fd, c.F.SETFL, if (on.* != 0) now | bit else now & ~bit) < 0) -1 else 0;
}
pub fn recv(s: SOCKET, out: [*]u8, len: c_int, flags: c_int) c_int {
    while (true) {
        const n = c.recv(descriptor(s), out, @intCast(len), flags);
        if (n < 0 and interrupted()) continue;
        return @intCast(n);
    }
}
pub fn send(s: SOCKET, bytes: [*]const u8, len: c_int, flags: c_int) c_int {
    while (true) {
        const n = c.send(descriptor(s), bytes, @intCast(len), @intCast(flags));
        if (n < 0 and interrupted()) continue;
        return @intCast(n);
    }
}
/// At most 16 at once. An interrupted wait reads as one that ran out.
pub fn WSAPoll(items: [*]WSAPOLLFD, count: c_ulong, ms: c_int) c_int {
    var own: [16]c.pollfd = undefined;
    if (count > own.len) return -1;
    const n: usize = @intCast(count);
    for (items[0..n], own[0..n]) |*from, *to| to.* = .{ .fd = descriptor(from.fd), .events = from.events, .revents = 0 };
    const got = c.poll(&own, @intCast(n), ms);
    if (got < 0) return if (interrupted()) 0 else -1;
    for (items[0..n], own[0..n]) |*to, *from| to.revents = from.revents;
    return got;
}
pub fn getaddrinfo(host: ?[*:0]const u8, port: ?[*:0]const u8, hints: ?*const addrinfo, out: *?*addrinfo) c_int {
    return C.getaddrinfo(host, port, hints, out);
}
pub fn freeaddrinfo(list: ?*addrinfo) void {
    if (list) |l| C.freeaddrinfo(l);
}

/// Waits until a connection that was begun is there. False: it failed, or
/// `ms` are over (`pending` tells which).
pub fn connected(s: SOCKET, ms: u32, pending: *bool) bool {
    pending.* = false;
    var item: [1]WSAPOLLFD = .{.{ .fd = s, .events = SOCKET_POLL.OUT, .revents = 0 }};
    const n = WSAPoll(&item, 1, @intCast(ms));
    if (n == 0) pending.* = true;
    if (n <= 0) return false;
    return pendingError(s) == 0;
}
/// The error a socket holds for the next that asks; 0: none.
pub fn pendingError(s: SOCKET) c_int {
    var err: c_int = 0;
    var len: c_int = @sizeOf(c_int);
    return if (getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len) != 0) -1 else err;
}
