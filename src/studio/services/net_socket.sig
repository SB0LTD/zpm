//! Cancellable TCP streams for the studio's client and server.
//!
//! Every wait is a poll in short slices that also looks at the cancel flag and
//! the clocks, so another thread stops a transfer by setting a flag. No thread
//! ever closes a socket another one is using.
const std = @import("std");
const on_windows = @import("builtin").os.tag == .windows;
/// Linux has the same calls under the same names.
const w32 = if (on_windows) @import("win32") else @import("net_linux.sig");
const tlsc = @import("tls_client");
const sys = @import("sys.sig");
const tls_serve = @import("tls_serve.sig");

pub const Error = error{ Cancelled, Timeout, DnsFailed, ConnectFailed, SendFailed, RecvFailed };

/// Set from any thread; checked by the transfer at least every 50 ms.
pub const Cancel = struct {
    flag: std.atomic.Value(u32) = .init(0),

    pub fn request(self: *Cancel) void {
        self.flag.store(1, .release);
    }
    pub fn reset(self: *Cancel) void {
        self.flag.store(0, .release);
    }
    pub fn requested(self: *const Cancel) bool {
        return self.flag.load(.acquire) != 0;
    }
};

const slice_ms: u64 = 50;

pub fn startup() bool {
    if (!on_windows) return true;
    // Winsock counts these; the process keeps it loaded until it exits.
    const once = struct {
        var done = std.atomic.Value(bool).init(false);
    };
    if (once.done.load(.acquire)) return true;
    var data: w32.WSADATA = .{};
    if (w32.WSAStartup(0x0202, &data) != 0) return false;
    once.done.store(true, .release);
    return true;
}

extern "kernel32" fn SetHandleInformation(usize, u32, u32) callconv(.winapi) c_int;

/// Non-blocking, no Nagle delay, never inherited by engine processes.
pub fn configure(fd: w32.SOCKET) bool {
    var on: c_ulong = 1;
    // (on Linux all but the delay is said when a socket is made)
    if (on_windows) if (w32.ioctlsocket(fd, w32.FIONBIO, &on) != 0) return false;
    const one: c_int = 1;
    _ = w32.setsockopt(fd, w32.IPPROTO_TCP, w32.TCP_NODELAY, @ptrCast(&one), @sizeOf(c_int));
    if (on_windows) _ = SetHandleInformation(fd, 1, 0);
    return true;
}

pub const Stream = struct {
    fd: w32.SOCKET = w32.INVALID_SOCKET,
    cancel: ?*const Cancel = null,
    /// Longest silence tolerated in one wait. 0 waits for ever.
    idle_ms: u32 = 30_000,
    /// Absolute monotonicMs() limit for the whole exchange. 0 = none.
    deadline_ms: u64 = 0,
    /// Why the last call failed; TLS reports every such failure as plain "Io".
    failure: ?Error = null,
    /// On a server with a certificate: everything goes through it.
    secure: ?*tls_serve.Layer = null,
    r_off: usize = 0,
    r_len: usize = 0,
    rbuf: [64 * 1024]u8 = undefined,

    /// Resolve and connect. IPv4 addresses are tried first. Name resolution
    /// itself cannot be interrupted; everything after it can.
    pub fn connect(self: *Stream, host: []const u8, port: u16, connect_ms: u32) Error!void {
        self.r_off = 0;
        self.r_len = 0;
        self.failure = null;
        if (!startup()) return error.ConnectFailed;
        if (self.cancelled()) return error.Cancelled;
        var host_z: [256]u8 = undefined;
        if (host.len == 0 or host.len >= host_z.len) return error.DnsFailed;
        @memcpy(host_z[0..host.len], host);
        host_z[host.len] = 0;
        var port_z: [8]u8 = undefined;
        const digits = std.fmt.bufPrint(port_z[0..7], "{d}", .{port}) catch unreachable;
        port_z[digits.len] = 0;
        var hints: w32.addrinfo = .{ .ai_socktype = w32.SOCK_STREAM, .ai_protocol = w32.IPPROTO_TCP };
        var list: ?*w32.addrinfo = null;
        if (w32.getaddrinfo(@ptrCast(&host_z), @ptrCast(&port_z), &hints, &list) != 0 or list == null) return error.DnsFailed;
        defer w32.freeaddrinfo(list);
        const limit = sys.monotonicMs() + connect_ms;
        const each = @max(connect_ms / 3, 1000);
        for ([_]c_int{ w32.AF_INET, w32.AF_INET6 }) |family| {
            var item = list;
            while (item) |a| : (item = a.ai_next) {
                if (a.ai_family != family) continue;
                const now = sys.monotonicMs();
                if (now >= limit) return error.Timeout;
                if (try self.tryAddress(a, @min(limit, now + each))) return;
            }
        }
        return if (sys.monotonicMs() >= limit) error.Timeout else error.ConnectFailed;
    }

    fn tryAddress(self: *Stream, a: *const w32.addrinfo, until: u64) Error!bool {
        const addr = a.ai_addr orelse return false;
        const fd = w32.socket(a.ai_family, a.ai_socktype, a.ai_protocol);
        if (fd == w32.INVALID_SOCKET) return false;
        var keep = false;
        defer if (!keep) {
            _ = w32.closesocket(fd);
        };
        if (!configure(fd)) return false;
        if (w32.connect(fd, addr, @intCast(a.ai_addrlen)) != 0) {
            const code = w32.WSAGetLastError();
            if (code != w32.WSAEWOULDBLOCK and code != w32.WSAEINPROGRESS) return false;
            while (true) {
                if (self.cancelled()) return error.Cancelled;
                const now = sys.monotonicMs();
                if (now >= until) return false;
                const ms: u64 = @min(slice_ms, until - now);
                if (on_windows) {
                    // select, not WSAPoll: older Windows never reports a refused
                    // connection through WSAPoll.
                    var ready: w32.fd_set = .{ .fd_count = 1 };
                    var bad: w32.fd_set = .{ .fd_count = 1 };
                    ready.fd_array[0] = fd;
                    bad.fd_array[0] = fd;
                    var tv: w32.timeval = .{ .tv_usec = @intCast(ms * 1000) };
                    const n = w32.select(0, null, &ready, &bad, &tv);
                    if (n < 0 or bad.fd_count != 0) return false;
                    if (ready.fd_count != 0) break;
                } else switch (w32.connecting(fd, ms)) {
                    .going => {},
                    .there => break,
                    .failed => return false,
                }
            }
        }
        self.fd = fd;
        keep = true;
        return true;
    }

    pub fn cancelled(self: *const Stream) bool {
        const c = self.cancel orelse return false;
        return c.requested();
    }

    fn fail(self: *Stream, err: Error) Error {
        self.failure = err;
        return err;
    }

    fn wait(self: *Stream, events: i16) Error!void {
        const started = sys.monotonicMs();
        while (true) {
            if (self.cancelled()) return self.fail(error.Cancelled);
            const now = sys.monotonicMs();
            var ms: u64 = slice_ms;
            if (self.idle_ms != 0) {
                const limit = started + self.idle_ms;
                if (now >= limit) return self.fail(error.Timeout);
                ms = @min(ms, limit - now);
            }
            if (self.deadline_ms != 0) {
                if (now >= self.deadline_ms) return self.fail(error.Timeout);
                ms = @min(ms, self.deadline_ms - now);
            }
            var item: [1]w32.WSAPOLLFD = .{.{ .fd = self.fd, .events = events, .revents = 0 }};
            const n = w32.WSAPoll(&item, 1, @intCast(ms));
            if (n < 0) return self.fail(if (events == w32.SOCKET_POLL.OUT) error.SendFailed else error.RecvFailed);
            // Errors and hang-ups are reported by the recv or send that follows.
            if (n > 0) return;
        }
    }

    /// Some bytes, or 0 when the peer closed its side.
    pub fn read(self: *Stream, out: []u8) Error!usize {
        if (out.len == 0) return 0;
        return if (self.secure) |x| x.read(self, out) else self.readRaw(out);
    }
    /// As they are on the wire.
    pub fn readRaw(self: *Stream, out: []u8) Error!usize {
        if (out.len == 0) return 0;
        if (self.r_off == self.r_len) {
            // Large reads skip the internal buffer.
            if (out.len >= self.rbuf.len) return self.receive(out);
            self.r_off = 0;
            self.r_len = 0;
            self.r_len = try self.receive(&self.rbuf);
            if (self.r_len == 0) return 0;
        }
        const n = @min(out.len, self.r_len - self.r_off);
        @memcpy(out[0..n], self.rbuf[self.r_off..][0..n]);
        self.r_off += n;
        return n;
    }

    fn receive(self: *Stream, out: []u8) Error!usize {
        // The clocks count even while the peer keeps sending.
        if (self.cancelled()) return self.fail(error.Cancelled);
        if (self.deadline_ms != 0 and sys.monotonicMs() >= self.deadline_ms) return self.fail(error.Timeout);
        while (true) {
            const n = w32.recv(self.fd, out.ptr, @intCast(@min(out.len, 1 << 30)), 0);
            if (n >= 0) return @intCast(n);
            if (w32.WSAGetLastError() != w32.WSAEWOULDBLOCK) return self.fail(error.RecvFailed);
            try self.wait(w32.SOCKET_POLL.IN);
        }
    }

    /// What is there already; null: nothing, 0: the peer closed its side.
    pub fn readNow(self: *Stream, out: []u8) Error!?usize {
        if (self.buffered() > 0) return try self.readRaw(out);
        const n = w32.recv(self.fd, out.ptr, @intCast(@min(out.len, 1 << 30)), 0);
        if (n >= 0) return @as(usize, @intCast(n));
        return if (w32.WSAGetLastError() == w32.WSAEWOULDBLOCK) null else error.RecvFailed;
    }

    pub fn writeAll(self: *Stream, bytes: []const u8) Error!void {
        return if (self.secure) |x| x.write(self, bytes) else self.writeRaw(bytes);
    }
    pub fn writeRaw(self: *Stream, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            if (self.cancelled()) return self.fail(error.Cancelled);
            if (self.deadline_ms != 0 and sys.monotonicMs() >= self.deadline_ms) return self.fail(error.Timeout);
            const n = w32.send(self.fd, rest.ptr, @intCast(@min(rest.len, 1 << 20)), 0);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                continue;
            }
            if (w32.WSAGetLastError() != w32.WSAEWOULDBLOCK) return self.fail(error.SendFailed);
            try self.wait(w32.SOCKET_POLL.OUT);
        }
    }

    /// Whether a read would find something now: bytes, or the end.
    pub fn readable(self: *Stream) bool {
        return self.buffered() > 0 or self.look(false).read;
    }
    fn look(self: *Stream, write: bool) Bell.Ready {
        var item: [1]w32.WSAPOLLFD = .{.{ .fd = self.fd, .events = w32.SOCKET_POLL.IN | (if (write) w32.SOCKET_POLL.OUT else 0), .revents = 0 }};
        const n = w32.WSAPoll(&item, 1, 0);
        const got = if (n > 0) item[0].revents else 0;
        // (a failed look is found by the read that follows)
        return .{ .read = n < 0 or self.buffered() > 0 or got & ~w32.SOCKET_POLL.OUT != 0, .write = got & w32.SOCKET_POLL.OUT != 0 };
    }

    pub fn buffered(self: *const Stream) usize {
        return self.r_len - self.r_off;
    }

    /// Whether the peer has closed or reset the connection (unread bytes
    /// count as alive). Never blocks and consumes nothing.
    pub fn peerGone(self: *Stream) bool {
        if (self.fd == w32.INVALID_SOCKET) return true;
        if (self.secure) |x| return x.gone(self);
        if (self.buffered() > 0) return false;
        var byte: [1]u8 = undefined;
        const n = w32.recv(self.fd, &byte, 1, 2); // MSG_PEEK
        if (n > 0) return false;
        if (n == 0) return true;
        return w32.WSAGetLastError() != w32.WSAEWOULDBLOCK;
    }

    /// End our side and give the peer a moment to read what was sent. Closing
    /// with unread input would reset the connection and could destroy it.
    pub fn closeGently(self: *Stream, linger_ms: u32) void {
        if (self.fd == w32.INVALID_SOCKET) return;
        if (self.secure) |x| x.goodbye(self);
        _ = w32.shutdown(self.fd, 1);
        const until = sys.monotonicMs() + linger_ms;
        var left: usize = 1 << 20;
        while (left > 0) {
            const now = sys.monotonicMs();
            if (now >= until or self.cancelled()) break;
            var item: [1]w32.WSAPOLLFD = .{.{ .fd = self.fd, .events = w32.SOCKET_POLL.IN, .revents = 0 }};
            if (w32.WSAPoll(&item, 1, @intCast(@min(slice_ms, until - now))) <= 0) continue;
            const n = w32.recv(self.fd, &self.rbuf, @intCast(self.rbuf.len), 0);
            if (n <= 0) break;
            left -|= @intCast(n);
        }
        self.close();
    }

    pub fn close(self: *Stream) void {
        if (self.fd != w32.INVALID_SOCKET) _ = w32.closesocket(self.fd);
        self.fd = w32.INVALID_SOCKET;
        if (self.secure) |x| x.reset();
        self.secure = null;
        self.r_off = 0;
        self.r_len = 0;
    }

    /// The seam the TLS client reads and writes through.
    pub fn tlsTransport(self: *Stream) tlsc.Transport {
        return .{ .ctx = self, .readFn = tlsRead, .writeFn = tlsWrite };
    }
    fn tlsRead(ctx: *anyopaque, out: []u8) tlsc.tls.Error!usize {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        return self.read(out) catch error.Io;
    }
    fn tlsWrite(ctx: *anyopaque, bytes: []const u8) tlsc.tls.Error!void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.writeAll(bytes) catch return error.Io;
    }
};

/// For a thread that waits for bytes and for a word from other threads at
/// once, without looking again and again.
pub const Bell = if (on_windows) EventBell else CountBell;
const EventBell = struct {
    word: ?*anyopaque = null,
    bytes: ?*anyopaque = null,

    pub const Ready = BellReady;

    /// False: Windows has nothing left for it.
    pub fn open(self: *Bell) bool {
        // (the word is taken by the wait that hears it)
        if (self.word == null) self.word = CreateEventW(null, 0, 0, null);
        if (self.bytes == null) self.bytes = CreateEventW(null, 1, 0, null);
        return self.word != null and self.bytes != null;
    }
    pub fn close(self: *Bell) void {
        for ([_]*?*anyopaque{ &self.word, &self.bytes }) |h| if (h.*) |x| {
            _ = CloseHandle(x);
            h.* = null;
        };
    }
    /// From any thread. Not lost when nobody waits yet.
    pub fn ring(self: *const Bell) void {
        if (self.word) |h| _ = SetEvent(h);
    }
    /// Until something can be read, or with `write` something be written, or
    /// it rang, or `ms` are over. Encrypted streams: what was decrypted
    /// already is not known here.
    pub fn wait(self: *Bell, s: *Stream, write: bool, ms: u32) Ready {
        _ = ResetEvent(self.bytes.?);
        // FD_READ, FD_CLOSE, and FD_WRITE; asked anew each time, it also
        // tells of what is there already.
        _ = WSAEventSelect(s.fd, self.bytes, if (write) 0x23 else 0x21);
        const now = s.look(write);
        if (now.read or now.write) return now;
        const both = [2]*anyopaque{ self.word.?, self.bytes.? };
        _ = WaitForMultipleObjects(2, &both, 0, ms);
        return s.look(write);
    }
};
const BellReady = struct { read: bool, write: bool };
/// The same on Linux, over an eventfd.
const CountBell = struct {
    fd: i32 = -1,

    const linux = std.os.linux;
    pub const Ready = BellReady;

    pub fn open(self: *CountBell) bool {
        if (self.fd >= 0) return true;
        const made = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(made) != .SUCCESS) return false;
        self.fd = @intCast(made);
        return true;
    }
    pub fn close(self: *CountBell) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }
    pub fn ring(self: *const CountBell) void {
        const one: u64 = 1;
        if (self.fd >= 0) _ = linux.write(self.fd, std.mem.asBytes(&one), @sizeOf(u64));
    }
    pub fn wait(self: *CountBell, s: *Stream, write: bool, ms: u32) Ready {
        const now = s.look(write);
        if (now.read or now.write) return now;
        var both: [2]w32.WSAPOLLFD = .{
            .{ .fd = self.fd, .events = w32.SOCKET_POLL.IN, .revents = 0 },
            .{ .fd = s.fd, .events = w32.SOCKET_POLL.IN | (if (write) w32.SOCKET_POLL.OUT else 0), .revents = 0 },
        };
        _ = w32.WSAPoll(&both, both.len, @intCast(@min(ms, std.math.maxInt(i32))));
        var count: u64 = 0;
        if (both[0].revents != 0) _ = linux.read(self.fd, std.mem.asBytes(&count), @sizeOf(u64));
        return s.look(write);
    }
};
extern "kernel32" fn CreateEventW(?*anyopaque, c_int, c_int, ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SetEvent(*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn ResetEvent(*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const *anyopaque, c_int, u32) callconv(.winapi) u32;
extern "ws2_32" fn WSAEventSelect(w32.SOCKET, ?*anyopaque, c_long) callconv(.winapi) c_int;

/// A listening socket bound to one IPv4 address (network byte order) and
/// owned exclusively: no other program can bind the same port over it.
pub const Listener = struct {
    fd: w32.SOCKET = w32.INVALID_SOCKET,
    port: u16 = 0,

    pub fn open(self: *Listener, address_be: u32, port: u16) error{ BindFailed, PortBusy }!void {
        if (!startup()) return error.BindFailed;
        const fd = w32.socket(w32.AF_INET, w32.SOCK_STREAM, w32.IPPROTO_TCP);
        if (fd == w32.INVALID_SOCKET) return error.BindFailed;
        errdefer _ = w32.closesocket(fd);
        const one: c_int = 1;
        if (w32.setsockopt(fd, w32.SOL_SOCKET, w32.SO_EXCLUSIVEADDRUSE, @ptrCast(&one), @sizeOf(c_int)) != 0) return error.BindFailed;
        if (!configure(fd)) return error.BindFailed;
        var addr: w32.sockaddr_in = .{ .sin_port = std.mem.nativeToBig(u16, port), .sin_addr = address_be };
        if (w32.bind(fd, &addr, @sizeOf(w32.sockaddr_in)) != 0) {
            const code = w32.WSAGetLastError();
            // WSAEACCES (reserved or exclusively held), WSAEADDRINUSE.
            if (!on_windows) return if (code == 98) error.PortBusy else error.BindFailed; // EADDRINUSE
            return if (code == 10013 or code == 10048) error.PortBusy else error.BindFailed;
        }
        if (w32.listen(fd, if (on_windows) 64 else 512) != 0) return error.BindFailed;
        var len: c_int = @sizeOf(w32.sockaddr_in);
        if (w32.getsockname(fd, &addr, &len) != 0) return error.BindFailed;
        self.* = .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.sin_port) };
    }

    pub const Accepted = struct { fd: w32.SOCKET, address_be: u32 };

    /// A waiting connection, or null when there is none.
    pub fn accept(self: *const Listener) ?Accepted {
        var addr: w32.sockaddr_in = .{};
        var len: c_int = @sizeOf(w32.sockaddr_in);
        const fd = w32.accept(self.fd, &addr, &len);
        if (fd == w32.INVALID_SOCKET) return null;
        if (!configure(fd)) {
            _ = w32.closesocket(fd);
            return null;
        }
        return .{ .fd = fd, .address_be = addr.sin_addr };
    }

    /// Wait up to `ms` for a connection to be ready to accept.
    pub fn waitReady(self: *const Listener, ms: u32) bool {
        var item: [1]w32.WSAPOLLFD = .{.{ .fd = self.fd, .events = w32.SOCKET_POLL.IN, .revents = 0 }};
        return w32.WSAPoll(&item, 1, @intCast(ms)) > 0;
    }

    pub fn close(self: *Listener) void {
        if (self.fd != w32.INVALID_SOCKET) _ = w32.closesocket(self.fd);
        self.fd = w32.INVALID_SOCKET;
    }
};

/// 127.0.0.1 in network byte order.
pub const loopback_be: u32 = std.mem.nativeToBig(u32, 0x7f000001);
