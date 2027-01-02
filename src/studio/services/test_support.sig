//! Test-only: a loopback server whose handler writes raw bytes, so it can be
//! slow, cut off, wrong or dishonest on purpose; and private temp folders.
const std = @import("std");
const net = @import("net_socket.sig");
const sys = @import("sys.sig");
const text = @import("text.sig");
const worker = @import("worker_thread");
const db_file = @import("db_file");

pub const Conn = struct {
    stream: net.Stream = .{},
    buf: [16 * 1024]u8 = undefined,
    head_len: usize = 0,
    have: usize = 0,

    pub fn head(self: *const Conn) []const u8 {
        return self.buf[0..self.head_len];
    }
    /// "GET /path"
    pub fn is(self: *const Conn, start: []const u8) bool {
        return std.mem.startsWith(u8, self.head(), start);
    }
    pub fn target(self: *const Conn) []const u8 {
        var it = std.mem.splitScalar(u8, self.head(), ' ');
        _ = it.next();
        return it.next() orelse "";
    }
    pub fn header(self: *const Conn, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.head(), "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (text.eqlFold(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }
    /// The first byte of a "Range: bytes=N-" request.
    pub fn rangeStart(self: *const Conn) ?u64 {
        const v = std.mem.cutPrefix(u8, self.header("range") orelse return null, "bytes=") orelse return null;
        return text.parseU64(v[0 .. std.mem.findScalar(u8, v, '-') orelse return null]);
    }
    /// The request body, read to its Content-Length.
    pub fn readBody(self: *Conn) []const u8 {
        const len: usize = @intCast(text.parseU64(self.header("content-length") orelse "0") orelse 0);
        while (self.have - self.head_len < len and self.have < self.buf.len) {
            const n = self.stream.read(self.buf[self.have..]) catch break;
            if (n == 0) break;
            self.have += n;
        }
        return self.buf[self.head_len..self.have];
    }
    pub fn send(self: *Conn, bytes: []const u8) void {
        self.stream.writeAll(bytes) catch {};
    }
    pub fn print(self: *Conn, comptime fmt: []const u8, args: anytype) void {
        var out: [8192]u8 = undefined;
        self.send(std.fmt.bufPrint(&out, fmt, args) catch unreachable);
    }
    /// A plain 200 answer.
    pub fn ok(self: *Conn, body: []const u8) void {
        self.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{body.len});
        self.send(body);
    }
    /// Honest file server: 200, or 206 from the asked offset.
    pub fn file(self: *Conn, body: []const u8) void {
        const at = self.rangeStart() orelse return self.ok(body);
        if (at >= body.len) return self.print("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{d}\r\nContent-Length: 0\r\n\r\n", .{body.len});
        self.print("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\n\r\n", .{ at, body.len - 1, body.len, body.len - at });
        self.send(body[@intCast(at)..]);
    }
};

pub const Server = struct {
    listener: net.Listener = .{},
    handler: *const fn (server: *Server, conn: *Conn) void = undefined,
    ctx: ?*anyopaque = null,
    stop: net.Cancel = .{},
    hits: std.atomic.Value(u32) = .init(0),
    threads: [4]worker.Thread = @splat(.{}),
    conns: [4]Conn = @splat(.{}),
    slots: [4]Slot = undefined,
    const Slot = struct { server: *Server, index: usize };

    pub fn start(self: *Server, handler: *const fn (server: *Server, conn: *Conn) void, ctx: ?*anyopaque) !void {
        self.stop.reset();
        self.hits.store(0, .release);
        self.handler = handler;
        self.ctx = ctx;
        try self.listener.open(net.loopback_be, 0);
        for (&self.threads, 0..) |*t, i| {
            self.slots[i] = .{ .server = self, .index = i };
            try t.start(run, &self.slots[i]);
        }
    }

    pub fn finish(self: *Server) void {
        self.stop.request();
        for (&self.threads) |*t| t.join() catch {};
        self.listener.close();
    }

    pub fn url(self: *const Server, out: []u8, path: []const u8) []const u8 {
        return std.fmt.bufPrint(out, "http://127.0.0.1:{d}{s}", .{ self.listener.port, path }) catch unreachable;
    }

    pub fn count(self: *const Server) u32 {
        return self.hits.load(.acquire);
    }

    fn run(raw: ?*anyopaque) void {
        const slot: *Slot = @ptrCast(@alignCast(raw.?));
        const self = slot.server;
        const conn = &self.conns[slot.index];
        while (!self.stop.requested()) {
            if (!self.listener.waitReady(20)) continue;
            const got = self.listener.accept() orelse continue;
            conn.stream.close();
            conn.stream.fd = got.fd;
            conn.stream.cancel = &self.stop;
            conn.stream.failure = null;
            conn.head_len = 0;
            conn.have = 0;
            while (conn.have < conn.buf.len) {
                const n = conn.stream.read(conn.buf[conn.have..]) catch break;
                if (n == 0) break;
                conn.have += n;
                if (std.mem.find(u8, conn.buf[0..conn.have], "\r\n\r\n")) |at| {
                    conn.head_len = at + 4;
                    break;
                }
            }
            if (conn.head_len > 0) {
                _ = self.hits.fetchAdd(1, .acq_rel);
                self.handler(self, conn);
            }
            conn.stream.closeGently(500);
        }
    }
};

/// A fresh folder under the user's temp folder.
pub const Temp = struct {
    buf: [sys.path_max]u8 = undefined,
    len: usize = 0,

    pub fn init(self: *Temp) !void {
        const base = try sys.tempDir(&self.buf);
        const tail = try std.fmt.bufPrint(self.buf[base.len..], sys.local("\\studio-svc-{x}"), .{sys.randomU64()});
        self.len = base.len + tail.len;
        try sys.makeDirs(self.path());
    }
    pub fn path(self: *const Temp) []const u8 {
        return self.buf[0..self.len];
    }
    /// The tests write names with backslashes, whatever the system.
    pub fn sub(self: *const Temp, out: []u8, name: []const u8) []const u8 {
        const p = sys.join(out, self.path(), name) catch unreachable;
        if (sys.separator != '\\') std.mem.replaceScalar(u8, out[self.len..p.len], '\\', sys.separator);
        return p;
    }
    pub fn write(self: *const Temp, name: []const u8, bytes: []const u8) !void {
        var buf: [sys.path_max]u8 = undefined;
        const p = self.sub(&buf, name);
        try sys.makeDirs(sys.dirName(p));
        try overwrite(p, bytes);
    }
    /// Remove everything below; only ever called on our own folder.
    pub fn deinit(self: *Temp) void {
        if (std.mem.find(u8, self.path(), sys.local("\\studio-svc-")) == null) return;
        wipe(self.path(), 0);
    }
};

pub fn overwrite(path: []const u8, bytes: []const u8) !void {
    try sys.removeFile(path);
    var nb: sys.PathBuf = undefined;
    var f = try db_file.File.createExclusive(try sys.native(path, &nb));
    defer f.close();
    try f.appendAll(bytes);
}

fn wipe(path: []const u8, depth: usize) void {
    if (depth > 12) return;
    var dir: sys.Dir = .{};
    dir.open(path) catch return;
    while (dir.next() catch null) |e| {
        var buf: [sys.path_max]u8 = undefined;
        const p = sys.join(&buf, path, e.name) catch continue;
        if (e.directory) {
            if (e.reparse) sys.removeEmptyDir(p) catch {} else wipe(p, depth + 1);
        } else sys.removeFile(p) catch {};
    }
    dir.close();
    sys.removeEmptyDir(path) catch {};
}

/// Repeatable filler bytes.
pub fn fill(out: []u8, seed: u64) void {
    var x = seed | 1;
    for (out) |*b| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        b.* = @truncate(x >> 32);
    }
}
