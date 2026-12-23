//! Bounded outgoing IPv4 TCP connections (Layer 1): one nonblocking connect
//! with a deadline, for probes and small clients (a server health check).
//! The socket it returns is a tcp_server socket: nonblocking, TCP_NODELAY,
//! and used with tcp_server's send, recv, waitMasked and close.
const std = @import("std");
const builtin = @import("builtin");
// Named module (not a relative file): one tcp_server module per program.
const tcp = @import("tcp_server");
const linux = std.os.linux;
const darwin = std.c;
const is_windows = builtin.os.tag == .windows;

pub const Socket = tcp.Socket;

pub const Error = error{ UnsupportedPlatform, SocketFailed, ConfigureFailed, ConnectFailed, ConnectTimedOut, WaitFailed };

fn networkPort(value: u16) u16 {
    return if (builtin.cpu.arch.endian() == .little) @byteSwap(value) else value;
}

/// Connect to `address`:`port` within `timeout_ms`. Refused, unreachable and
/// reset connections are ConnectFailed; no answer in time is ConnectTimedOut.
/// Windows callers pair this with tcp_server.init/deinit (Winsock startup).
pub fn connect(address: [4]u8, port: u16, timeout_ms: u32) Error!Socket {
    // SB0 ABI revision 1 TCP is passive open only (listen/accept).
    if (comptime builtin.os.tag == .sb0) return error.UnsupportedPlatform;
    const fd = try open();
    errdefer tcp.close(fd);
    const started = try begin(fd, address, port);
    if (!started) try settle(fd, timeout_ms);
    const enabled: c_int = 1;
    if (is_windows) {
        if (win.setsockopt(fd, win.IPPROTO_TCP, win.TCP_NODELAY, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
    } else if (builtin.os.tag == .linux) {
        if (linux.errno(linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&enabled), @sizeOf(c_int))) != .SUCCESS)
            return error.ConfigureFailed;
    } else {
        if (darwin.setsockopt(fd, darwin.IPPROTO.TCP, darwin.TCP.NODELAY, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
    }
    return fd;
}

fn open() Error!Socket {
    if (is_windows) {
        const fd = win.socket(win.AF_INET, win.SOCK_STREAM, win.IPPROTO_TCP);
        if (fd == tcp.invalid_socket) return error.SocketFailed;
        var enabled: c_ulong = 1;
        if (win.ioctlsocket(fd, win.FIONBIO, &enabled) != 0) {
            tcp.close(fd);
            return error.ConfigureFailed;
        }
        return fd;
    } else if (builtin.os.tag == .linux) {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        return @intCast(rc);
    } else if (builtin.os.tag == .macos) {
        const fd = darwin.socket(darwin.AF.INET, darwin.SOCK.STREAM, darwin.IPPROTO.TCP);
        if (fd < 0) return error.SocketFailed;
        errdefer tcp.close(fd);
        const flags = darwin.fcntl(fd, darwin.F.GETFL);
        if (flags < 0) return error.ConfigureFailed;
        const nonblock: c_int = @bitCast(@as(darwin.O, .{ .NONBLOCK = true }));
        if (darwin.fcntl(fd, darwin.F.SETFL, flags | nonblock) < 0) return error.ConfigureFailed;
        if (darwin.fcntl(fd, darwin.F.SETFD, @as(c_int, darwin.FD_CLOEXEC)) < 0) return error.ConfigureFailed;
        const enabled: c_int = 1;
        if (darwin.setsockopt(fd, darwin.SOL.SOCKET, darwin.SO.NOSIGPIPE, &enabled, @sizeOf(c_int)) != 0) return error.ConfigureFailed;
        return fd;
    } else return error.UnsupportedPlatform;
}

/// True when connected at once; false when the connect is in progress.
fn begin(fd: Socket, address: [4]u8, port: u16) Error!bool {
    if (is_windows) {
        const addr: win.sockaddr_in = .{ .sin_port = networkPort(port), .sin_addr = @bitCast(address) };
        if (win.connect(fd, &addr, @sizeOf(win.sockaddr_in)) == 0) return true;
        const code = win.WSAGetLastError();
        if (code == win.WSAEWOULDBLOCK or code == win.WSAEINPROGRESS) return false;
        return error.ConnectFailed;
    } else if (builtin.os.tag == .linux) {
        const addr: linux.sockaddr.in = .{ .port = networkPort(port), .addr = @bitCast(address) };
        while (true) {
            switch (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) {
                .SUCCESS => return true,
                .INPROGRESS, .AGAIN => return false,
                .INTR => continue,
                else => return error.ConnectFailed,
            }
        }
    } else {
        const addr: darwin.sockaddr.in = .{ .port = networkPort(port), .addr = @bitCast(address) };
        if (darwin.connect(fd, @ptrCast(&addr), @sizeOf(darwin.sockaddr.in)) == 0) return true;
        return switch (darwin.errno(@as(c_int, -1))) {
            .INPROGRESS, .AGAIN, .INTR => false,
            else => error.ConnectFailed,
        };
    }
}

/// Wait for the connect to finish, then read its outcome (SO_ERROR).
fn settle(fd: Socket, timeout_ms: u32) Error!void {
    const sockets = [1]Socket{fd};
    var readable = [1]bool{false};
    var writable = [1]bool{true};
    // An interrupted wait reports no readiness: wait again for the rest.
    var remaining = timeout_ms;
    while (true) {
        const before = monotonicMs();
        _ = tcp.waitMasked(tcp.invalid_socket, &sockets, &readable, &writable, remaining) catch return error.WaitFailed;
        if (readable[0] or writable[0]) break;
        const spent = monotonicMs() -| before;
        if (spent >= remaining) return error.ConnectTimedOut;
        remaining -= @intCast(spent);
        readable[0] = false;
        writable[0] = true;
    }
    var pending: c_int = 0;
    if (is_windows) {
        var size: c_int = @sizeOf(c_int);
        if (win.getsockopt(fd, win.SOL_SOCKET, win.SO_ERROR, &pending, &size) != 0) return error.ConnectFailed;
    } else if (builtin.os.tag == .linux) {
        var size: linux.socklen_t = @sizeOf(c_int);
        if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&pending), &size)) != .SUCCESS) return error.ConnectFailed;
    } else {
        var size: darwin.socklen_t = @sizeOf(c_int);
        if (darwin.getsockopt(fd, darwin.SOL.SOCKET, darwin.SO.ERROR, &pending, &size) != 0) return error.ConnectFailed;
    }
    if (pending != 0) return error.ConnectFailed;
}

const Win = struct {
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
};

/// The Winsock calls this file makes (win32.sig belongs to tcp_server's module).
const win = struct {
    const SOCKET = usize;
    const AF_INET: c_int = 2;
    const SOCK_STREAM: c_int = 1;
    const IPPROTO_TCP: c_int = 6;
    const SOL_SOCKET: c_int = 0xFFFF;
    const SO_ERROR: c_int = 0x1007;
    const TCP_NODELAY: c_int = 0x0001;
    const FIONBIO: c_long = @bitCast(@as(c_ulong, 0x8004667E));
    const WSAEWOULDBLOCK: c_int = 10035;
    const WSAEINPROGRESS: c_int = 10036;
    const sockaddr_in = extern struct {
        sin_family: i16 = AF_INET,
        sin_port: u16 = 0,
        sin_addr: u32 = 0,
        sin_zero: [8]u8 = @splat(0),
    };
    extern "ws2_32" fn socket(c_int, c_int, c_int) callconv(.winapi) SOCKET;
    extern "ws2_32" fn connect(SOCKET, *const sockaddr_in, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(SOCKET, c_int, c_int, *const anyopaque, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockopt(SOCKET, c_int, c_int, *anyopaque, *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(SOCKET, c_long, *c_ulong) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
};

fn monotonicMs() u64 {
    if (is_windows) return Win.GetTickCount64();
    if (builtin.os.tag == .linux) {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1000000;
    }
    var ts: darwin.timespec = undefined;
    _ = darwin.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1000000;
}
