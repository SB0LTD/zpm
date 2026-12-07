//! PostgreSQL v3 frontend (client) for the extended query protocol, with no
//! heap: every connection owns fixed receive and send buffers.
//!
//! Requests are queued with `parse`, `bind`, `execute` and `sync`, sent with
//! `flush`, and answered message by message with `message`, whose body stays
//! valid until the next call. A backend message larger than the receive
//! buffer is `error.MessageTooLarge`; the connection is then unusable.
//!
//! Authentication: trust and cleartext password only (enough for local
//! benchmark servers); every other method is `error.Unsupported`.
//! Transport: blocking IPv4 TCP on Linux, TCP_NODELAY.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const available = builtin.os.tag == .linux;

pub const Error = error{ ConnectFailed, Closed, Protocol, MessageTooLarge, BufferFull, Unsupported, ServerError };

pub const oid_int4: u32 = 23;
pub const oid_int8: u32 = 20;
pub const oid_text: u32 = 25;

/// A bound parameter. Integers are sent in binary, text as text.
pub const Param = union(enum) {
    null,
    int4: i32,
    int8: i64,
    text: []const u8,
};

pub const Message = struct {
    kind: u8,
    body: []const u8,
};

/// The fields of a DataRow body. A null field is `null`.
pub const Fields = struct {
    body: []const u8,
    pos: usize = 2,
    left: u16,

    pub fn init(body: []const u8) Error!Fields {
        if (body.len < 2) return error.Protocol;
        return .{ .body = body, .left = std.mem.readInt(u16, body[0..2], .big) };
    }
    pub fn count(self: Fields) u16 {
        return std.mem.readInt(u16, self.body[0..2], .big);
    }
    /// The next field: `.end` after the last one.
    pub fn next(self: *Fields) Error!Field {
        if (self.left == 0) return .end;
        if (self.pos + 4 > self.body.len) return error.Protocol;
        const len = std.mem.readInt(i32, self.body[self.pos..][0..4], .big);
        self.pos += 4;
        self.left -= 1;
        if (len < 0) return .null;
        const n: usize = @intCast(len);
        if (self.pos + n > self.body.len) return error.Protocol;
        const value = self.body[self.pos..][0..n];
        self.pos += n;
        return .{ .value = value };
    }
};

pub const Field = union(enum) { end, null, value: []const u8 };

/// The message text ('M') and SQLSTATE ('C') of an ErrorResponse body.
pub const ServerNotice = struct {
    code: []const u8 = "",
    text: []const u8 = "",

    pub fn parse(body: []const u8) ServerNotice {
        var out: ServerNotice = .{};
        var i: usize = 0;
        while (i < body.len and body[i] != 0) {
            const tag = body[i];
            const end = std.mem.indexOfScalarPos(u8, body, i + 1, 0) orelse break;
            const value = body[i + 1 .. end];
            if (tag == 'C') out.code = value;
            if (tag == 'M') out.text = value;
            i = end + 1;
        }
        return out;
    }
};

pub fn Conn(comptime in_bytes: usize, comptime out_bytes: usize) type {
    return struct {
        const Self = @This();

        fd: i32 = -1,
        in: [in_bytes]u8 = undefined,
        start: usize = 0,
        end: usize = 0,
        out: [out_bytes]u8 = undefined,
        out_len: usize = 0,
        /// Transaction status of the last ReadyForQuery ('I', 'T' or 'E').
        status: u8 = 0,
        /// The last ErrorResponse, copied so it outlives the receive buffer.
        last_error: [256]u8 = undefined,
        last_error_len: usize = 0,

        pub fn connect(self: *Self, ipv4: [4]u8, port: u16, user: []const u8, database: []const u8, password: []const u8) Error!void {
            if (!available) return error.Unsupported;
            const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
            if (linux.errno(rc) != .SUCCESS) return error.ConnectFailed;
            self.fd = @intCast(rc);
            const one: c_int = 1;
            _ = linux.setsockopt(self.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&one), @sizeOf(c_int));
            const addr: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ipv4) };
            if (linux.errno(linux.connect(self.fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
                self.close();
                return error.ConnectFailed;
            }
            self.start = 0;
            self.end = 0;
            self.out_len = 0;
            // StartupMessage: length, protocol 3.0, name/value pairs, NUL.
            const at = try self.reserve(8);
            try self.cstr("user");
            try self.cstr(user);
            try self.cstr("database");
            try self.cstr(database);
            try self.cstr("client_encoding");
            try self.cstr("UTF8");
            try self.bytes(&.{0});
            std.mem.writeInt(u32, self.out[at..][0..4], @intCast(self.out_len - at), .big);
            std.mem.writeInt(u32, self.out[at + 4 ..][0..4], 196608, .big);
            try self.flush();
            while (true) {
                const m = try self.message();
                switch (m.kind) {
                    'R' => {
                        if (m.body.len < 4) return error.Protocol;
                        switch (std.mem.readInt(u32, m.body[0..4], .big)) {
                            0 => {},
                            3 => {
                                const p = try self.begin('p');
                                try self.cstr(password);
                                self.finish(p);
                                try self.flush();
                            },
                            else => return error.Unsupported,
                        }
                    },
                    'E' => return error.ServerError,
                    'Z' => return,
                    else => {},
                }
            }
        }

        pub fn close(self: *Self) void {
            if (self.fd < 0) return;
            _ = linux.close(self.fd);
            self.fd = -1;
        }

        /// Queue Terminate, send it and close.
        pub fn terminate(self: *Self) void {
            if (self.fd < 0) return;
            if (self.begin('X')) |at| {
                self.finish(at);
                self.flush() catch {};
            } else |_| {}
            self.close();
        }

        pub fn parse(self: *Self, name: []const u8, sql: []const u8, oids: []const u32) Error!void {
            const at = try self.begin('P');
            try self.cstr(name);
            try self.cstr(sql);
            try self.int16(@intCast(oids.len));
            for (oids) |oid| try self.int32(oid);
            self.finish(at);
        }

        /// Bind the unnamed portal to `statement`. Integers go in binary,
        /// text in text; results come back all-text or all-binary.
        pub fn bind(self: *Self, statement: []const u8, params: []const Param, binary_results: bool) Error!void {
            const at = try self.begin('B');
            try self.cstr("");
            try self.cstr(statement);
            try self.int16(@intCast(params.len));
            for (params) |p| try self.int16(switch (p) {
                .int4, .int8 => 1,
                else => 0,
            });
            try self.int16(@intCast(params.len));
            for (params) |p| switch (p) {
                .null => try self.int32(0xffff_ffff),
                .int4 => |v| {
                    try self.int32(4);
                    try self.int32(@bitCast(v));
                },
                .int8 => |v| {
                    try self.int32(8);
                    const b = try self.reserve(8);
                    std.mem.writeInt(i64, self.out[b..][0..8], v, .big);
                },
                .text => |v| {
                    try self.int32(@intCast(v.len));
                    try self.bytes(v);
                },
            };
            try self.int16(1);
            try self.int16(if (binary_results) 1 else 0);
            self.finish(at);
        }

        /// Execute the unnamed portal, all rows.
        pub fn execute(self: *Self) Error!void {
            const at = try self.begin('E');
            try self.cstr("");
            try self.int32(0);
            self.finish(at);
        }

        pub fn sync(self: *Self) Error!void {
            const at = try self.begin('S');
            self.finish(at);
        }

        /// A simple-protocol Query (for DDL and setup).
        pub fn query(self: *Self, sql: []const u8) Error!void {
            const at = try self.begin('Q');
            try self.cstr(sql);
            self.finish(at);
        }

        pub fn flush(self: *Self) Error!void {
            var sent: usize = 0;
            while (sent < self.out_len) {
                const rc = linux.sendto(self.fd, self.out[sent..self.out_len].ptr, self.out_len - sent, linux.MSG.NOSIGNAL, null, 0);
                switch (linux.errno(rc)) {
                    .SUCCESS => sent += rc,
                    .INTR => {},
                    else => return error.Closed,
                }
            }
            self.out_len = 0;
        }

        /// The next backend message. NoticeResponse and ParameterStatus are
        /// returned like any other; an ErrorResponse is also copied to
        /// `last_error` and ReadyForQuery updates `status`.
        pub fn message(self: *Self) Error!Message {
            try self.fill(5);
            const len = std.mem.readInt(u32, self.in[self.start + 1 ..][0..4], .big);
            if (len < 4) return error.Protocol;
            const total: usize = 1 + @as(usize, len);
            if (total > in_bytes) return error.MessageTooLarge;
            try self.fill(total);
            const m: Message = .{ .kind = self.in[self.start], .body = self.in[self.start + 5 .. self.start + total] };
            self.start += total;
            if (m.kind == 'Z' and m.body.len == 1) self.status = m.body[0];
            if (m.kind == 'E') {
                const n = @min(m.body.len, self.last_error.len);
                @memcpy(self.last_error[0..n], m.body[0..n]);
                self.last_error_len = n;
            }
            return m;
        }

        /// Read through the next ReadyForQuery. `error.ServerError` if an
        /// ErrorResponse came before it (the connection stays usable).
        pub fn drain(self: *Self) Error!void {
            var failed = false;
            while (true) {
                const m = try self.message();
                if (m.kind == 'E') failed = true;
                if (m.kind == 'Z') break;
            }
            if (failed) return error.ServerError;
        }

        pub fn lastError(self: *const Self) ServerNotice {
            return ServerNotice.parse(self.last_error[0..self.last_error_len]);
        }

        // Receive until `need` unread bytes are buffered.
        fn fill(self: *Self, need: usize) Error!void {
            if (self.end - self.start >= need) return;
            if (self.start + need > in_bytes) {
                const left = self.end - self.start;
                std.mem.copyForwards(u8, self.in[0..left], self.in[self.start..self.end]);
                self.start = 0;
                self.end = left;
            }
            while (self.end - self.start < need) {
                const rc = linux.recvfrom(self.fd, self.in[self.end..].ptr, in_bytes - self.end, 0, null, null);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) return error.Closed;
                        self.end += rc;
                    },
                    .INTR => {},
                    else => return error.Closed,
                }
            }
        }

        fn reserve(self: *Self, n: usize) Error!usize {
            if (self.out_len + n > out_bytes) return error.BufferFull;
            const at = self.out_len;
            self.out_len += n;
            return at;
        }
        fn bytes(self: *Self, b: []const u8) Error!void {
            const at = try self.reserve(b.len);
            @memcpy(self.out[at..][0..b.len], b);
        }
        fn cstr(self: *Self, s: []const u8) Error!void {
            try self.bytes(s);
            try self.bytes(&.{0});
        }
        fn int16(self: *Self, v: u16) Error!void {
            const at = try self.reserve(2);
            std.mem.writeInt(u16, self.out[at..][0..2], v, .big);
        }
        fn int32(self: *Self, v: u32) Error!void {
            const at = try self.reserve(4);
            std.mem.writeInt(u32, self.out[at..][0..4], v, .big);
        }
        // Start a frontend message; `finish` writes its length.
        fn begin(self: *Self, kind: u8) Error!usize {
            const at = try self.reserve(5);
            self.out[at] = kind;
            return at;
        }
        fn finish(self: *Self, at: usize) void {
            std.mem.writeInt(u32, self.out[at + 1 ..][0..4], @intCast(self.out_len - at - 1), .big);
        }
    };
}

/// Latency histogram: 64 power-of-two octaves of nanoseconds, each split
/// into 32 linear steps (worst-case error about 3%). Fixed size, mergeable.
pub const Histogram = struct {
    const steps = 32;
    counts: [64 * steps]u64 = [_]u64{0} ** (64 * steps),
    n: u64 = 0,
    sum_ns: u64 = 0,
    min_ns: u64 = std.math.maxInt(u64),
    max_ns: u64 = 0,

    fn bucket(ns: u64) usize {
        if (ns < steps) return @intCast(ns);
        const octave: usize = 63 - @as(usize, @clz(ns));
        const shift: u6 = @intCast(octave - 5);
        const step: usize = @intCast((ns >> shift) - steps);
        return (octave - 4) * steps + step;
    }
    fn lower(index: usize) u64 {
        if (index < steps) return index;
        const octave = index / steps + 4;
        const step = index % steps;
        const shift: u6 = @intCast(octave - 5);
        return @as(u64, steps + step) << shift;
    }

    pub fn record(self: *Histogram, ns: u64) void {
        self.counts[bucket(ns)] += 1;
        self.n += 1;
        self.sum_ns += ns;
        self.min_ns = @min(self.min_ns, ns);
        self.max_ns = @max(self.max_ns, ns);
    }
    pub fn merge(self: *Histogram, other: *const Histogram) void {
        for (&self.counts, other.counts) |*a, b| a.* += b;
        self.n += other.n;
        self.sum_ns += other.sum_ns;
        self.min_ns = @min(self.min_ns, other.min_ns);
        self.max_ns = @max(self.max_ns, other.max_ns);
    }
    /// The lower bound of the bucket holding quantile `q` (0..1).
    pub fn quantile(self: *const Histogram, q: f64) u64 {
        if (self.n == 0) return 0;
        const rank: u64 = @intFromFloat(@floor(q * @as(f64, @floatFromInt(self.n - 1))));
        var seen: u64 = 0;
        for (self.counts, 0..) |c, i| {
            seen += c;
            if (seen > rank) return @max(lower(i), self.min_ns);
        }
        return self.max_ns;
    }
    pub fn mean(self: *const Histogram) u64 {
        return if (self.n == 0) 0 else self.sum_ns / self.n;
    }
};
