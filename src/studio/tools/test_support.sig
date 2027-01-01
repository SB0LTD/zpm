//! Test only: a private temp folder and a loopback server that answers as
//! the test tells it.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const worker = @import("worker_thread");
const sys = services.sys;
const net = services.net_socket;
const mac = builtin.os.tag == .macos;
const mark = if (mac) "/studio-tools-" else "\\studio-tools-";

/// A path in a test, or what is said about one, with this system's slash.
pub inline fn os(comptime path: []const u8) []const u8 {
    return if (mac) Slashed(path).path else path;
}
fn Slashed(comptime of: []const u8) type {
    return struct {
        const path: []const u8 = &turned;
        const turned = blk: {
            @setEvalBranchQuota(20_000);
            var out: [of.len]u8 = of[0..of.len].*;
            std.mem.replaceScalar(u8, &out, '\\', '/');
            break :blk out;
        };
    };
}

pub const Temp = struct {
    buf: [sys.path_max]u8 = undefined,
    len: usize = 0,

    pub fn init(self: *Temp) !void {
        const base = sys.env("STUDIO_TOOLS_TMP", &self.buf) orelse try sys.tempDir(&self.buf);
        const tail = try std.fmt.bufPrint(self.buf[base.len..], mark ++ "{x}", .{sys.randomU64()});
        self.len = base.len + tail.len;
        try sys.makeDirs(self.path());
        // The long real name, as the tools report paths.
        var full: [sys.path_max]u8 = undefined;
        const f = try sys.fullPath(self.path(), &full);
        @memcpy(self.buf[0..f.len], f);
        self.len = f.len;
        if (mac) {
            // The folder for these is behind a link.
            var z: [sys.path_max + 1]u8 = @splat(0);
            @memcpy(z[0..self.len], self.path());
            var real: [1024]u8 = undefined;
            const r = std.mem.span(std.c.realpath(@ptrCast(&z), &real) orelse return error.NotFound);
            @memcpy(self.buf[0..r.len], r);
            self.len = r.len;
        }
    }
    pub fn path(self: *const Temp) []const u8 {
        return self.buf[0..self.len];
    }
    pub fn sub(self: *const Temp, out: []u8, name: []const u8) []const u8 {
        const p = sys.join(out, self.path(), name) catch unreachable;
        if (mac) std.mem.replaceScalar(u8, out[0..p.len], '\\', '/');
        return p;
    }
    pub fn folder(self: *const Temp, name: []const u8) !void {
        var buf: [sys.path_max]u8 = undefined;
        try sys.makeDirs(self.sub(&buf, name));
    }
    pub fn write(self: *const Temp, name: []const u8, bytes: []const u8) !void {
        var buf: [sys.path_max]u8 = undefined;
        const p = self.sub(&buf, name);
        try sys.makeDirs(sys.dirName(p));
        try sys.writeFileAtomic(p, bytes);
    }
    /// A script that can be started.
    pub fn program(self: *const Temp, name: []const u8, bytes: []const u8) !void {
        try self.write(name, bytes);
        if (mac) try self.allow(name, 0o755);
    }
    /// Only on a Mac: who may do what with a file.
    pub fn allow(self: *const Temp, name: []const u8, mode: u16) !void {
        var z: [sys.path_max + 1]u8 = @splat(0);
        _ = self.sub(z[0..sys.path_max], name);
        if (std.c.chmod(@ptrCast(&z), mode) != 0) return error.AccessDenied;
    }
    pub fn read(self: *const Temp, name: []const u8, out: []u8) ![]const u8 {
        var buf: [sys.path_max]u8 = undefined;
        return sys.readFile(self.sub(&buf, name), out);
    }
    /// Only ever our own folder; links are removed, not entered.
    pub fn deinit(self: *Temp) void {
        if (std.mem.find(u8, self.path(), mark) != null) wipe(self.path(), 0);
    }
};

fn wipe(path: []const u8, depth: usize) void {
    if (depth > 12) return;
    var dir: sys.Dir = .{};
    dir.open(path) catch return;
    while (dir.next() catch null) |e| {
        var buf: [sys.path_max]u8 = undefined;
        const p = sys.join(&buf, path, e.name) catch continue;
        if (e.directory) {
            if (e.reparse) sys.removeEmptyDir(p) catch {} else wipe(p, depth + 1);
        } else {
            clearReadOnly(p);
            sys.removeFile(p) catch {};
        }
    }
    dir.close();
    sys.removeEmptyDir(path) catch {};
}

extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) c_int;
fn clearReadOnly(path: []const u8) void {
    // (on a Mac the folder decides whether a file in it may go)
    if (mac) return;
    var w: [sys.path_max + 1]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(w[0..sys.path_max], path) catch return;
    w[n] = 0;
    _ = SetFileAttributesW(@ptrCast(&w), 0x80);
}

pub const Conn = struct {
    stream: net.Stream = .{},
    buf: [64 * 1024]u8 = undefined,
    have: usize = 0,
    head_len: usize = 0,

    pub fn head(self: *const Conn) []const u8 {
        return self.buf[0..self.head_len];
    }
    pub fn body(self: *const Conn) []const u8 {
        return self.buf[self.head_len..self.have];
    }
    pub fn is(self: *const Conn, start: []const u8) bool {
        return std.mem.startsWith(u8, self.head(), start);
    }
    pub fn header(self: *const Conn, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.head(), "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }
    pub fn send(self: *Conn, bytes: []const u8) void {
        self.stream.writeAll(bytes) catch {};
    }
    pub fn print(self: *Conn, comptime fmt: []const u8, args: anytype) void {
        var out: [16 * 1024]u8 = undefined;
        self.send(std.fmt.bufPrint(&out, fmt, args) catch unreachable);
    }
    pub fn reply(self: *Conn, status: []const u8, kind: []const u8, text: []const u8) void {
        self.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n", .{ status, kind, text.len });
        self.send(text);
    }
};

pub const Server = struct {
    listener: net.Listener = .{},
    handler: *const fn (server: *Server, conn: *Conn) void = undefined,
    stop: net.Cancel = .{},
    hits: std.atomic.Value(u32) = .init(0),
    threads: [3]worker.Thread = @splat(.{}),
    conns: [3]Conn = @splat(.{}),
    slots: [3]Slot = undefined,
    const Slot = struct { server: *Server, index: usize };

    pub fn start(self: *Server, handler: *const fn (server: *Server, conn: *Conn) void) !void {
        self.stop.reset();
        self.hits.store(0, .release);
        self.handler = handler;
        try self.listener.open(net.loopback_be, 0);
        for (&self.threads, 0..) |*t, i| {
            self.slots[i] = .{ .server = self, .index = i };
            try t.start(serve, &self.slots[i]);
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

    fn serve(raw: ?*anyopaque) void {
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
            var need: usize = 0;
            while (conn.have < conn.buf.len) {
                if (conn.head_len > 0 and conn.have - conn.head_len >= need) break;
                const n = conn.stream.read(conn.buf[conn.have..]) catch break;
                if (n == 0) break;
                conn.have += n;
                if (conn.head_len == 0) if (std.mem.find(u8, conn.buf[0..conn.have], "\r\n\r\n")) |at| {
                    conn.head_len = at + 4;
                    need = std.fmt.parseInt(usize, conn.header("content-length") orelse "0", 10) catch 0;
                };
            }
            if (conn.head_len > 0) {
                _ = self.hits.fetchAdd(1, .acq_rel);
                self.handler(self, conn);
            }
            conn.stream.closeGently(300);
        }
    }
};
