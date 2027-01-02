//! Cancellable TCP streams for the studio's client and server.
//!
//! Every wait is a poll in short slices that also looks at the cancel flag and
//! the clocks, so another thread stops a transfer by setting a flag. No thread
//! ever closes a socket another one is using.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const tlsc = @import("tls_client");
/// The system's sockets; on macOS under the same names.
const w32 = if (mac) tlsc.sockets_mac else @import("win32");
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

/// A connection or listener of the system, and none.
pub const Socket = w32.SOCKET;
pub const no_socket: Socket = w32.INVALID_SOCKET;

pub fn startup() bool {
    if (mac) return true;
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

/// Non-blocking, no Nagle delay, never inherited by engine processes (on
/// macOS no socket is, from its first moment on).
pub fn configure(fd: w32.SOCKET) bool {
    var on: c_ulong = 1;
    if (w32.ioctlsocket(fd, w32.FIONBIO, &on) != 0) return false;
    const one: c_int = 1;
    _ = w32.setsockopt(fd, w32.IPPROTO_TCP, w32.TCP_NODELAY, @ptrCast(&one), @sizeOf(c_int));
    if (!mac) _ = SetHandleInformation(fd, 1, 0);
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
                if (mac) {
                    var pending = false;
                    if (w32.connected(fd, @intCast(ms), &pending)) break;
                    if (pending) continue;
                    return false;
                }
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
    fn look(self: *Stream, write: bool) Found {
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

const Found = struct { read: bool, write: bool };

/// A pipe to itself: a byte in it is the word.
const MacBell = struct {
    hear: c_int = -1,
    say: c_int = -1,

    const c = std.c;
    pub const Ready = Found;

    pub fn open(self: *MacBell) bool {
        if (self.hear >= 0) return true;
        var ends: [2]c_int = undefined;
        if (c.pipe(&ends) != 0) return false;
        self.hear = ends[0];
        self.say = ends[1];
        const at_once: c_int = @bitCast(@as(c.O, .{ .NONBLOCK = true }));
        for (ends) |fd| if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0 or c.fcntl(fd, c.F.SETFL, at_once) < 0) {
            self.close();
            return false;
        };
        return true;
    }
    pub fn close(self: *MacBell) void {
        for ([_]*c_int{ &self.hear, &self.say }) |fd| {
            if (fd.* >= 0) _ = c.close(fd.*);
            fd.* = -1;
        }
    }
    /// (a full pipe has word enough; both ends are ours, so no signal)
    pub fn ring(self: *const MacBell) void {
        if (self.say >= 0) _ = c.write(self.say, "!", 1);
    }
    pub fn wait(self: *MacBell, s: *Stream, write: bool, ms: u32) Ready {
        const now = s.look(write);
        if (now.read or now.write) return now;
        const start = sys.monotonicMs();
        // (a poll may end with nothing there; waiting is not over then)
        while (true) {
            const spent = sys.monotonicMs() - start;
            if (spent >= ms and ms > 0) return now;
            var both = [2]c.pollfd{
                .{ .fd = self.hear, .events = c.POLL.IN, .revents = 0 },
                .{ .fd = std.math.cast(c_int, s.fd) orelse -1, .events = if (write) c.POLL.IN | c.POLL.OUT else c.POLL.IN, .revents = 0 },
            };
            _ = c.poll(&both, 2, @intCast(@min(ms - spent, 0x7fffffff)));
            if (both[0].revents != 0) {
                var heard: [64]u8 = undefined;
                while (c.read(self.hear, &heard, heard.len) == heard.len) {}
                break;
            }
            const then = s.look(write);
            if (then.read or then.write or ms == 0) return then;
        }
        return s.look(write);
    }
};

/// For a thread that waits for bytes and for a word from other threads at
/// once, without looking again and again.
pub const Bell = if (mac) MacBell else struct {
    word: ?*anyopaque = null,
    bytes: ?*anyopaque = null,

    pub const Ready = Found;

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
        if (mac) return self.openMac(address_be, port);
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
            return if (code == 10013 or code == 10048) error.PortBusy else error.BindFailed;
        }
        if (w32.listen(fd, 64) != 0) return error.BindFailed;
        var len: c_int = @sizeOf(w32.sockaddr_in);
        if (w32.getsockname(fd, &addr, &len) != 0) return error.BindFailed;
        self.* = .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.sin_port) };
    }

    /// Without SO_REUSEADDR a port stays taken for half a minute after the
    /// last program on it ended; with it, the port of a living one could be
    /// bound too. So it is only used when nobody answers there.
    fn openMac(self: *Listener, address_be: u32, port: u16) error{ BindFailed, PortBusy }!void {
        const fd = w32.socket(w32.AF_INET, w32.SOCK_STREAM, w32.IPPROTO_TCP);
        if (fd == w32.INVALID_SOCKET) return error.BindFailed;
        errdefer _ = w32.closesocket(fd);
        if (!configure(fd)) return error.BindFailed;
        var addr: w32.sockaddr_in = .{ .sin_port = std.mem.nativeToBig(u16, port), .sin_addr = address_be };
        if (w32.bind(fd, &addr, @sizeOf(w32.sockaddr_in)) != 0) {
            const code = w32.WSAGetLastError();
            if (code == w32.EACCES) return error.PortBusy;
            if (code != w32.EADDRINUSE) return error.BindFailed;
            if (!nobodyAt(if (address_be == 0) loopback_be else address_be, port)) return error.PortBusy;
            const one: c_int = 1;
            if (w32.setsockopt(fd, w32.SOL_SOCKET, w32.SO_REUSEADDR, &one, @sizeOf(c_int)) != 0) return error.BindFailed;
            if (w32.bind(fd, &addr, @sizeOf(w32.sockaddr_in)) != 0) return error.PortBusy;
        }
        if (w32.listen(fd, 64) != 0) return error.BindFailed;
        var len: c_int = @sizeOf(w32.sockaddr_in);
        if (w32.getsockname(fd, &addr, &len) != 0) return error.BindFailed;
        self.* = .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.sin_port) };
    }
    fn nobodyAt(address_be: u32, port: u16) bool {
        const fd = w32.socket(w32.AF_INET, w32.SOCK_STREAM, w32.IPPROTO_TCP);
        if (fd == w32.INVALID_SOCKET) return false;
        defer _ = w32.closesocket(fd);
        if (!configure(fd)) return false;
        const addr: w32.sockaddr_in = .{ .sin_port = std.mem.nativeToBig(u16, port), .sin_addr = address_be };
        if (w32.connect(fd, &addr, @sizeOf(w32.sockaddr_in)) == 0) return false;
        const code = w32.WSAGetLastError();
        if (code != w32.WSAEINPROGRESS) return code == w32.ECONNREFUSED;
        var item: [1]w32.WSAPOLLFD = .{.{ .fd = fd, .events = w32.SOCKET_POLL.OUT, .revents = 0 }};
        return w32.WSAPoll(&item, 1, 500) > 0 and w32.pendingError(fd) == w32.ECONNREFUSED;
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

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

/// One connection through a listener on this computer.
fn testPair(listener: *Listener, near: *Stream, far: *Stream) !void {
    try near.connect("127.0.0.1", listener.port, 2000);
    try testing.expect(listener.waitReady(2000));
    far.fd = (listener.accept() orelse return error.NothingCame).fd;
}

test "net_socket on macOS: a bell, a peer that left, a port used again" {
    if (!mac) return error.SkipZigTest;
    const S = struct {
        var near: Stream = .{};
        var far: Stream = .{};
    };
    var listener: Listener = .{};
    try listener.open(loopback_be, 0);
    const port = listener.port;
    var second: Listener = .{};
    try testing.expectError(error.PortBusy, second.open(loopback_be, port));
    // (the second one asked whether somebody answers there)
    while (listener.waitReady(200)) _ = w32.closesocket((listener.accept() orelse break).fd);
    try testPair(&listener, &S.near, &S.far);
    defer S.near.close();
    defer S.far.close();

    var bell: Bell = .{};
    try testing.expect(bell.open());
    defer bell.close();
    bell.ring();
    var t = sys.monotonicMs();
    try testing.expect(!bell.wait(&S.near, false, 5000).read);
    try testing.expect(sys.monotonicMs() - t < 2000);
    t = sys.monotonicMs(); // it was heard: the next wait waits
    try testing.expect(!bell.wait(&S.near, false, 100).read);
    try testing.expect(sys.monotonicMs() - t >= 90);
    try testing.expect(bell.wait(&S.near, true, 1000).write);
    try S.far.writeAll("hello");
    try testing.expect(bell.wait(&S.near, false, 1000).read);
    var got: [8]u8 = undefined;
    try testing.expectEqualStrings("hello", got[0..try S.near.read(&got)]);

    // Writing to a side that is gone is an error, not the end of the program.
    S.far.close();
    try testing.expectEqual(0, try S.near.read(&got));
    try testing.expect(S.near.peerGone());
    const until = sys.monotonicMs() + 2000;
    while (S.near.writeAll("into the void")) |_| {
        try testing.expect(sys.monotonicMs() < until);
    } else |err| try testing.expectEqual(error.SendFailed, err);

    // Our side closed first, so the port is still remembered; it is free.
    listener.close();
    try second.open(loopback_be, port);
    second.close();
}
