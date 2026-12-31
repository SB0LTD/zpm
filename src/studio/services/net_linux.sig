//! The socket calls of `net_socket.sig` on Linux, under the names and with
//! the results that Windows gives them, so that one text serves both. System
//! calls, except for the names of hosts, which libc looks up.
//! Every socket made here is non-blocking and closed in child processes.
const std = @import("std");
const linux = std.os.linux;

pub const SOCKET = i32;
pub const INVALID_SOCKET: SOCKET = -1;
pub const AF_INET = linux.AF.INET;
pub const AF_INET6 = linux.AF.INET6;
pub const SOCK_STREAM = linux.SOCK.STREAM;
pub const IPPROTO_TCP = 6;
pub const TCP_NODELAY = 1;
pub const SOL_SOCKET = 1;
/// SO_REUSEADDR: a port whose last connections are still fading can be taken
/// again. Two listeners on one port are refused all the same.
pub const SO_EXCLUSIVEADDRUSE = 2;
const SO_ERROR = 4;
pub const WSAEWOULDBLOCK = @as(c_int, 11);
pub const WSAEINPROGRESS = @as(c_int, 115);
pub const SOCKET_POLL = struct {
    pub const IN: i16 = 0x1;
    pub const OUT: i16 = 0x4;
};
pub const WSAPOLLFD = linux.pollfd;

pub const sockaddr_in = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: u32 = 0,
    sin_zero: [8]u8 = @splat(0),
};
pub const addrinfo = extern struct {
    ai_flags: c_int = 0,
    ai_family: c_int = 0,
    ai_socktype: c_int = 0,
    ai_protocol: c_int = 0,
    ai_addrlen: u32 = 0,
    ai_addr: ?*sockaddr_in = null,
    ai_canonname: ?[*:0]u8 = null,
    ai_next: ?*addrinfo = null,
};
pub extern "c" fn getaddrinfo(?[*:0]const u8, ?[*:0]const u8, ?*const addrinfo, *?*addrinfo) c_int;
const free = @extern(*const fn (*addrinfo) callconv(.c) void, .{ .name = "freeaddrinfo" });
pub fn freeaddrinfo(list: ?*addrinfo) void {
    if (list) |x| free(x);
}

threadlocal var last: c_int = 0;
pub fn WSAGetLastError() c_int {
    return last;
}
/// The result, or -1 and what went wrong for `WSAGetLastError`.
fn result(rc: usize) c_int {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return @intCast(rc);
    last = @intCast(@backingInt(e));
    return -1;
}

pub fn socket(family: c_int, kind: c_int, protocol: c_int) SOCKET {
    return result(linux.socket(@intCast(family), @as(u32, @intCast(kind)) | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, @intCast(protocol)));
}
pub fn closesocket(fd: SOCKET) c_int {
    return result(linux.close(fd));
}
pub fn bind(fd: SOCKET, address: *const sockaddr_in, len: c_int) c_int {
    return result(linux.bind(fd, @ptrCast(@alignCast(address)), @intCast(len)));
}
pub fn listen(fd: SOCKET, backlog: c_int) c_int {
    return result(linux.listen(fd, @intCast(backlog)));
}
pub fn getsockname(fd: SOCKET, address: *sockaddr_in, len: *c_int) c_int {
    var n: linux.socklen_t = @intCast(len.*);
    const rc = result(linux.getsockname(fd, @ptrCast(@alignCast(address)), &n));
    len.* = @intCast(n);
    return rc;
}
pub fn accept(fd: SOCKET, address: *sockaddr_in, len: *c_int) SOCKET {
    while (true) {
        var n: linux.socklen_t = @intCast(len.*);
        const got = result(linux.accept4(fd, @ptrCast(@alignCast(address)), &n, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC));
        if (got >= 0 or last != interrupted) return got;
    }
}
pub fn connect(fd: SOCKET, address: *const sockaddr_in, len: c_int) c_int {
    return result(linux.connect(fd, address, @intCast(len)));
}
/// How a connection that `connect` began is getting on, after at most `ms`.
pub fn connecting(fd: SOCKET, ms: u64) enum { going, there, failed } {
    var item: [1]WSAPOLLFD = .{.{ .fd = fd, .events = SOCKET_POLL.OUT, .revents = 0 }};
    if (WSAPoll(&item, 1, @intCast(ms)) <= 0) return .going;
    var problem: c_int = 0;
    var len: linux.socklen_t = @sizeOf(c_int);
    if (result(linux.getsockopt(fd, SOL_SOCKET, SO_ERROR, @ptrCast(&problem), &len)) != 0 or problem != 0) return .failed;
    return .there;
}
const interrupted = 4;
pub fn recv(fd: SOCKET, out: [*]u8, len: c_int, flags: u32) c_int {
    while (true) {
        const n = result(linux.recvfrom(fd, out, @intCast(len), flags, null, null));
        if (n >= 0 or last != interrupted) return n;
    }
}
/// A peer that is gone is an error and no signal.
pub fn send(fd: SOCKET, bytes: [*]const u8, len: c_int, flags: u32) c_int {
    while (true) {
        const n = result(linux.sendto(fd, bytes, @intCast(len), flags | linux.MSG.NOSIGNAL, null, 0));
        if (n >= 0 or last != interrupted) return n;
    }
}
pub fn shutdown(fd: SOCKET, how: c_int) c_int {
    return result(linux.shutdown(fd, how));
}
pub fn setsockopt(fd: SOCKET, level: c_int, name: c_int, value: *const anyopaque, len: c_int) c_int {
    return result(linux.setsockopt(fd, level, @intCast(name), @ptrCast(value), @intCast(len)));
}
/// 0 also when a signal came: whoever waits looks again.
pub fn WSAPoll(items: [*]WSAPOLLFD, count: u32, ms: c_int) c_int {
    const n = result(linux.poll(items, count, ms));
    return if (n < 0 and last == interrupted) 0 else n;
}
