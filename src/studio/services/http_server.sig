//! The studio's local HTTP/1.1 server: routes, keep-alive, chunked and
//! event-stream answers, API keys.
//!
//! What protects it:
//! - It listens on 127.0.0.1. Listening wider needs `Bind.network` and at
//!   least one API key, and no keyless mode.
//! - Every request must name this server in Host. A web page that points its
//!   own domain at 127.0.0.1 (DNS rebinding) carries that domain in Host and
//!   is refused.
//! - A browser page from anywhere else is refused by its Origin, or by
//!   Sec-Fetch-Site when the browser sends no Origin, before any handler
//!   runs and before the key is looked at.
//! - Keys are compared through a salted hash in constant time (api_keys.sig)
//!   and are read from headers only, never from the address.
//! - Heads, bodies and header counts are limited, and a slow client is cut
//!   off by total time, not only by silence.
//!
//! One thread per connection slot; a slot that only waits for its client's
//! next request gives way when a new connection needs it.
const std = @import("std");
const Big = @import("big.sig").Big;
const worker = @import("worker_thread");
const tls_serve = @import("tls_serve.sig");
const net = @import("net_socket.sig");
const sys = @import("sys.sig");
const text = @import("text.sig");
const api_keys = @import("api_keys.sig");

pub const Access = api_keys.Access;

pub const Bind = union(enum) {
    /// 127.0.0.1 only.
    loopback,
    /// One IPv4 address of this machine, or 0.0.0.0 for all of them.
    network: [4]u8,
};

pub const Options = struct {
    bind: Bind = .loopback,
    /// 0 picks a free port (tests).
    port: u16 = 8888,
    /// When the port is taken, try up to this many after it.
    port_tries: u16 = 20,
    /// Loopback only: answer without a key, with this access.
    keyless: ?Access = null,
    /// Web pages allowed to call the API, as "https://host[:port]".
    allowed_origins: []const []const u8 = &.{},
    /// Further names this server may be called by (a LAN host name).
    allowed_hosts: []const []const u8 = &.{},
    /// Then the server speaks HTTPS, and only that.
    identity: ?*const tls_serve.Identity = null,
    /// Whole request head, counted from its first byte.
    head_ms: u32 = 10_000,
    /// Silence tolerated while a body arrives or an answer is sent.
    idle_ms: u32 = 20_000,
    /// A body must arrive at this many bytes a second on average.
    min_body_rate: u32 = 4 * 1024,
    keep_alive_ms: u32 = 15_000,
};

pub const Config = struct {
    connections: usize = 16,
    head_bytes: usize = 32 * 1024,
    /// Largest body handed over as a whole; larger ones need a route with
    /// `stream_body`.
    body_bytes: usize = 4 * 1024 * 1024,
    max_headers: usize = 64,
};

pub const StartError = error{
    /// Listening beyond this computer needs an API key first.
    KeyRequired,
    /// Keyless access is for this computer only.
    KeylessNotAllowed,
    /// Ports below 1024, or ones browsers refuse to open.
    PortNotAllowed,
    PortBusy,
    BindFailed,
    ThreadFailed,
    AlreadyRunning,
};

pub const Error = net.Error || error{
    /// The client closed the connection.
    ClientGone,
    /// The answer breaks its own promise (length, order of calls).
    BadResponse,
    BodyTooLarge,
    BadRequest,
};

pub const Method = enum { GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS };

/// Ports browsers refuse (Fetch standard's bad ports), above 1023.
const refused_ports = [_]u16{ 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566, 6665, 6666, 6667, 6668, 6669, 6679, 6697, 10080 };

pub fn portAllowed(port: u16) bool {
    return port >= 1024 and std.mem.findScalar(u16, &refused_ports, port) == null;
}

/// What an observer sees after each request; never keys or bodies.
pub const Event = struct {
    method: Method,
    path: []const u8,
    status: u16,
    /// 0 for keyless requests.
    key_id: u64,
    person: u64 = 0,
    started_ms: u64,
    duration_ms: u64,
    bytes_sent: u64,
};

pub fn Server(comptime config: Config) type {
    return struct {
        const Self = @This();

        pub const Handler = *const fn (ctx: ?*anyopaque, req: *Request, res: *Response) anyerror!void;

        pub const Route = struct {
            method: Method,
            /// "/v1/models", or "/v1/models/*" for everything below.
            path: []const u8,
            handler: Handler,
            /// Answered without a key (health checks).
            public: bool = false,
            access: Access = .inference,
            /// The handler reads the body itself, piece by piece.
            stream_body: bool = false,
            /// A page that links elsewhere may lead to (a mail, a chat): it
            /// opens as a page of its own, and nothing else is let through.
            linked: bool = false,
            max_body: u64 = config.body_bytes,
        };

        options: Options = .{},
        routes: []const Route = &.{},
        keys: *api_keys.Ring = undefined,
        ctx: ?*anyopaque = null,
        /// Asked for a key that is not in `keys`.
        others: ?*const fn (ctx: ?*anyopaque, presented: []const u8) ?api_keys.Granted = null,
        /// Asked for every request that has a route, public ones too, once
        /// its key is known and before its body is read. What it returns is
        /// the answer; null lets the request through.
        gate: ?*const fn (ctx: ?*anyopaque, req: *Request, route: *const Route) ?Refusal = null,
        /// Called on the connection's thread after each request.
        observer: ?*const fn (ctx: ?*anyopaque, event: Event) void = null,
        listener: net.Listener = .{},
        running: bool = false,
        /// No new requests.
        stopping: std.atomic.Value(bool) = .init(false),
        /// Ends transfers that are still going when the grace period is over.
        abort: net.Cancel = .{},
        /// Slots holding a connection.
        busy: std.atomic.Value(u32) = .init(0),
        /// Requests being handled.
        active: std.atomic.Value(u32) = .init(0),
        slots: [config.connections]Slot = @splat(.{}),
        refused: RefusedOrigins = .{},

        // ── Life ──

        /// Listen and answer. `self`, the routes, the keys and every slice in
        /// `options` must stay in place until `stop` returns.
        pub fn start(self: *Self, options: Options, routes: []const Route, keys: *api_keys.Ring, ctx: ?*anyopaque) StartError!void {
            if (self.running) return error.AlreadyRunning;
            var address = net.loopback_be;
            switch (options.bind) {
                .loopback => {},
                .network => |a| {
                    if (options.keyless != null) return error.KeylessNotAllowed;
                    if (keys.count() == 0) return error.KeyRequired;
                    address = @bitCast(a);
                },
            }
            if (options.port != 0 and !portAllowed(options.port)) return error.PortNotAllowed;
            self.options = options;
            self.routes = routes;
            self.keys = keys;
            self.ctx = ctx;
            self.stopping.store(false, .release);
            self.abort.reset();
            var number = options.port;
            var tries: u32 = if (number == 0) 0 else options.port_tries;
            while (true) {
                if (portAllowed(number) or number == 0) {
                    if (self.listener.open(address, number)) break else |err| {
                        if (err != error.PortBusy) return error.BindFailed;
                    }
                }
                if (tries == 0 or number == std.math.maxInt(u16)) return error.PortBusy;
                tries -= 1;
                number += 1;
            }
            errdefer self.listener.close();
            self.running = true;
            for (&self.slots) |*slot| {
                slot.server = self;
                slot.thread.start(Slot.run, slot) catch {
                    self.stop(0);
                    return error.ThreadFailed;
                };
            }
        }

        /// The port in use, which may differ from the one asked for.
        pub fn port(self: *const Self) u16 {
            return self.listener.port;
        }

        /// Refuse new requests, let running ones finish for `grace_ms`, then
        /// cut them off. Returns when every thread has ended.
        pub fn stop(self: *Self, grace_ms: u32) void {
            if (!self.running) return;
            self.stopping.store(true, .release);
            const until = sys.monotonicMs() + grace_ms;
            while (self.active.load(.acquire) > 0 and sys.monotonicMs() < until) worker.sleepMicroseconds(5_000);
            self.abort.request();
            for (&self.slots) |*slot| slot.thread.join() catch {};
            self.listener.close();
            self.running = false;
        }

        pub const Refusal = struct { status: u16, code: []const u8, message: []const u8 };

        // ── Request ──

        pub const Header = struct { name: []const u8, value: []const u8 };

        pub const Request = struct {
            method: Method,
            /// Percent-decoded, without the query.
            path: []const u8,
            /// What a trailing "*" in the route matched.
            rest: []const u8 = "",
            /// Raw, without "?".
            query: []const u8 = "",
            /// The body, unless the route streams it.
            body: []const u8 = "",
            key_id: u64 = 0,
            access: Access = .inference,
            /// Somebody else than the owner of the keys: `Granted.person`.
            person: u64 = 0,
            headers: []const Header,
            slot: *Slot,
            /// A body that is here already, for a request that one handler
            /// puts to another: `readBody` gives it.
            given: ?[]const u8 = null,

            pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
                for (self.headers) |h| if (text.eqlFold(h.name, name)) return h.value;
                return null;
            }

            /// The next piece of a streamed body; 0 at its end.
            pub fn readBody(self: *Request, out: []u8) Error!usize {
                if (self.given) |rest| {
                    const n = @min(out.len, rest.len);
                    if (rest.len != 0 and n == 0) return error.BodyTooLarge;
                    @memcpy(out[0..n], rest[0..n]);
                    self.given = rest[n..];
                    return n;
                }
                return self.slot.readBody(out);
            }

            /// The server is shutting down, or the client went away: stop
            /// long work.
            pub fn cancelled(self: *Request) bool {
                return self.slot.server.abort.requested() or self.slot.stream.peerGone();
            }
        };

        // ── Response ──

        pub const Response = struct {
            slot: *Slot,
            head_only: bool,
            keep_alive: bool,
            http10: bool,
            /// Origin to name in the answer's CORS header; "" for none.
            origin: []const u8 = "",
            status: u16 = 0,
            mode: enum { none, exact, chunked, until_close } = .none,
            left: u64 = 0,
            finished: bool = false,
            sent: u64 = 0,
            /// Further "Name: value\r\n" lines for the head, set before `begin`.
            extra: []const u8 = "",
            /// What a browser may do with the answer; only a page of the
            /// server's own needs more.
            policy: []const u8 = "default-src 'none'; frame-ancestors 'none'",
            /// Seconds after which a refused client (429, 503) may ask again.
            retry_after: u32 = 1,
            /// The body goes here, and nothing to the client: for a request
            /// that one handler puts to another.
            hold: ?*text.Builder = null,

            /// A whole answer.
            pub fn send(self: *Response, status: u16, content_type: []const u8, body: []const u8) Error!void {
                try self.begin(status, content_type, body.len);
                try self.write(body);
                try self.finish();
            }

            pub fn json(self: *Response, status: u16, body: []const u8) Error!void {
                return self.send(status, "application/json", body);
            }

            /// {"error":{"message","type","code"}} as OpenAI clients expect;
            /// the Anthropic paths get that family's shape. Neither argument
            /// may need JSON escaping.
            pub fn fail(self: *Response, status: u16, code: []const u8, message: []const u8) Error!void {
                var out: [1024]u8 = undefined;
                const anthropic = std.mem.startsWith(u8, self.slot.path, "/v1/messages");
                const body = (if (anthropic)
                    std.fmt.bufPrint(&out, "{{\"type\":\"error\",\"error\":{{\"type\":\"{s}\",\"message\":\"{s}\"}}}}", .{ anthropicType(status), message })
                else
                    std.fmt.bufPrint(&out, "{{\"error\":{{\"message\":\"{s}\",\"type\":\"{s}\",\"param\":null,\"code\":\"{s}\"}}}}", .{ message, if (status >= 500) "server_error" else "invalid_request_error", code })) catch return error.BadResponse;
                return self.json(status, body);
            }

            /// Start an answer. With a length exactly that many bytes must
            /// follow; without one the body is sent in chunks.
            pub fn begin(self: *Response, status: u16, content_type: []const u8, length: ?u64) Error!void {
                if (self.mode != .none) return error.BadResponse;
                for (content_type) |c| if (c < ' ' or c >= 0x7f) return error.BadResponse;
                self.status = status;
                var buf: [2048]u8 = undefined;
                var b: text.Builder = .{ .buf = &buf };
                self.head(&b, content_type, length) catch return error.BadResponse;
                self.mode = if (length != null) .exact else if (self.http10) .until_close else .chunked;
                self.left = length orelse 0;
                if (self.hold == null) try self.slot.write(b.text());
            }

            fn head(self: *Response, b: *text.Builder, content_type: []const u8, length: ?u64) text.Builder.Error!void {
                try b.put("HTTP/1.1 ");
                try b.number(self.status);
                try b.put(" ");
                try b.put(reason(self.status));
                try b.put("\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: ");
                try b.put(self.policy);
                try b.put("\r\nReferrer-Policy: no-referrer\r\n");
                if (content_type.len > 0) {
                    try b.put("Content-Type: ");
                    try b.put(content_type);
                    try b.put("\r\n");
                }
                if (self.origin.len > 0) {
                    try b.put("Access-Control-Allow-Origin: ");
                    try b.put(self.origin);
                    try b.put("\r\nVary: Origin\r\n");
                } else try b.put("Cross-Origin-Resource-Policy: same-origin\r\n");
                if (length) |n| {
                    try b.put("Content-Length: ");
                    try b.number(n);
                    try b.put("\r\n");
                } else if (self.http10) {
                    self.keep_alive = false;
                } else try b.put("Transfer-Encoding: chunked\r\n");
                try b.put(self.extra);
                if (self.status == 401) try b.put("WWW-Authenticate: Bearer\r\n");
                if (self.status == 503 or self.status == 429) {
                    try b.put("Retry-After: ");
                    try b.number(self.retry_after);
                    try b.put("\r\n");
                }
                try b.put(if (self.keep_alive) "Connection: keep-alive\r\n\r\n" else "Connection: close\r\n\r\n");
            }

            pub fn write(self: *Response, bytes: []const u8) Error!void {
                if (self.mode == .none or self.finished) return error.BadResponse;
                if (bytes.len == 0) return;
                if (self.mode == .exact) {
                    if (bytes.len > self.left) return error.BadResponse;
                    self.left -= bytes.len;
                }
                if (self.head_only) return;
                self.sent += bytes.len;
                if (self.hold) |h| return h.put(bytes) catch error.BadResponse;
                if (self.mode != .chunked) return self.slot.write(bytes);
                var size: [20]u8 = undefined;
                try self.slot.write(std.fmt.bufPrint(&size, "{x}\r\n", .{bytes.len}) catch unreachable);
                try self.slot.write(bytes);
                try self.slot.write("\r\n");
            }

            /// Start a text/event-stream answer.
            pub fn beginEvents(self: *Response) Error!void {
                return self.begin(200, "text/event-stream; charset=utf-8", null);
            }

            /// One event. `name` may be empty; line breaks in `data` become
            /// further data lines, so data can never forge another event.
            pub fn event(self: *Response, name: []const u8, data: []const u8) Error!void {
                for (name) |c| if (c == '\n' or c == '\r') return error.BadResponse;
                var out: [4096]u8 = undefined;
                var b: text.Builder = .{ .buf = &out };
                if (name.len > 0) try self.piece(&b, &.{ "event: ", name, "\n" });
                var rest = data;
                while (true) {
                    const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
                    try self.piece(&b, &.{ "data: ", rest[0..end], "\n" });
                    if (end == rest.len) break;
                    const crlf = rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n';
                    rest = rest[end + 1 + @as(usize, @intFromBool(crlf)) ..];
                }
                try self.piece(&b, &.{"\n"});
                try self.write(b.text());
            }

            /// Keeps proxies and clients from giving up on a quiet stream.
            pub fn comment(self: *Response) Error!void {
                return self.write(": keep-alive\n\n");
            }

            fn piece(self: *Response, b: *text.Builder, parts: []const []const u8) Error!void {
                for (parts) |p| {
                    b.put(p) catch {
                        try self.write(b.text());
                        b.len = 0;
                        if (p.len > b.buf.len) try self.write(p) else b.put(p) catch unreachable;
                    };
                }
            }

            pub fn finish(self: *Response) Error!void {
                if (self.finished) return;
                if (self.mode == .none or (self.mode == .exact and self.left != 0)) return error.BadResponse;
                self.finished = true;
                if (self.mode == .chunked and !self.head_only and self.hold == null) try self.slot.write("0\r\n\r\n");
            }
        };

        // ── Connection ──

        pub const Slot = struct {
            server: *Self = undefined,
            thread: worker.Thread = .{},
            stream: net.Stream = .{},
            layer: tls_serve.Layer = .{},
            head: [config.head_bytes]u8 = undefined,
            have: usize = 0,
            /// Where unread bytes start in `head` (body, or the next request).
            at: usize = 0,
            headers: [config.max_headers]Header = undefined,
            path_buf: [2048]u8 = undefined,
            path: []const u8 = "",
            body: Big([config.body_bytes]u8) = .{},
            body_mode: enum { none, exact, chunked } = .none,
            body_left: u64 = 0,
            chunk_first: bool = true,
            body_limit: u64 = 0,
            body_read: u64 = 0,
            expects_continue: bool = false,
            body_started: u64 = 0,

            fn run(raw: ?*anyopaque) void {
                const self: *Slot = @ptrCast(@alignCast(raw.?));
                const server = self.server;
                while (!server.stopping.load(.acquire)) {
                    if (!server.listener.waitReady(100)) continue;
                    const got = server.listener.accept() orelse continue;
                    _ = server.busy.fetchAdd(1, .acq_rel);
                    self.serve(got.fd);
                    _ = server.busy.fetchSub(1, .acq_rel);
                }
            }

            fn serve(self: *Slot, fd: anytype) void {
                self.stream.close();
                self.stream.fd = fd;
                self.stream.cancel = &self.server.abort;
                self.stream.failure = null;
                self.have = 0;
                self.at = 0;
                if (self.server.options.identity) |x| if (!self.secured(x)) return;
                var first = true;
                while (true) {
                    // Keep what the client already sent of its next request.
                    std.mem.copyForwards(u8, self.head[0 .. self.have - self.at], self.head[self.at..self.have]);
                    self.have -= self.at;
                    self.at = 0;
                    if (self.have == 0 and !self.waitForRequest(first)) break;
                    first = false;
                    if (!self.exchange()) break;
                }
                self.stream.deadline_ms = 0;
                self.stream.closeGently(300);
            }

            /// The connection is encrypted from here on; false: it was closed.
            fn secured(self: *Slot, identity: *const tls_serve.Identity) bool {
                self.stream.idle_ms = self.server.options.head_ms;
                self.stream.deadline_ms = sys.monotonicMs() + self.server.options.head_ms;
                defer self.stream.deadline_ms = 0;
                self.layer.accept(&self.stream, identity) catch |err| {
                    if (err == error.NotTls) self.stream.writeRaw("HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 47\r\nConnection: close\r\n\r\nThis server speaks HTTPS: begin with https://.\n") catch {};
                    self.stream.closeGently(300);
                    return false;
                };
                self.stream.secure = &self.layer;
                return true;
            }

            /// Wait for the first byte of a request. A connection that sits
            /// idle ends early when its slot is needed or the server stops.
            fn waitForRequest(self: *Slot, first: bool) bool {
                const server = self.server;
                const limit = sys.monotonicMs() + if (first) server.options.head_ms else server.options.keep_alive_ms;
                self.stream.idle_ms = 100;
                self.stream.deadline_ms = 0;
                while (true) {
                    const n = self.stream.read(&self.head) catch |err| {
                        if (err != error.Timeout) return false;
                        self.stream.failure = null;
                        if (server.stopping.load(.acquire) or sys.monotonicMs() >= limit) return false;
                        if (server.busy.load(.acquire) >= config.connections and server.listener.waitReady(0)) return false;
                        continue;
                    };
                    self.have = n;
                    return n > 0;
                }
            }

            fn write(self: *Slot, bytes: []const u8) Error!void {
                self.stream.idle_ms = self.server.options.idle_ms;
                self.stream.deadline_ms = 0;
                self.stream.writeAll(bytes) catch |err| return if (err == error.SendFailed) error.ClientGone else err;
            }

            /// One request and its answer. True to keep the connection.
            fn exchange(self: *Slot) bool {
                const server = self.server;
                const started = sys.monotonicMs();
                self.path = "";
                self.body_mode = .none;
                self.body_left = 0;
                self.body_read = 0;
                self.chunk_first = true;
                self.expects_continue = false;
                self.stream.idle_ms = server.options.head_ms;
                self.stream.deadline_ms = started + server.options.head_ms;
                const end = blk: {
                    var searched: usize = 0;
                    while (true) {
                        if (std.mem.findPos(u8, self.head[0..self.have], searched, "\r\n\r\n")) |i| break :blk i + 4;
                        searched = self.have -| 3;
                        if (self.have == self.head.len) {
                            self.refuse(.{ .status = 431, .code = "headers_too_large", .message = "The request headers are too large." });
                            return false;
                        }
                        const n = self.stream.read(self.head[self.have..]) catch |err| {
                            if (err == error.Timeout) self.refuse(.{ .status = 408, .code = "timeout", .message = "The request took too long to arrive." });
                            return false;
                        };
                        if (n == 0) return false;
                        self.have += n;
                    }
                };
                self.at = end;
                var req: Request = undefined;
                var res: Response = .{ .slot = self, .head_only = false, .keep_alive = false, .http10 = false };
                if (self.parse(self.head[0..end], &req, &res)) |refusal| {
                    if (refusal.status != 421 or !self.byNumber(&req)) self.refuse(refusal);
                    return false;
                }
                _ = server.active.fetchAdd(1, .acq_rel);
                defer _ = server.active.fetchSub(1, .acq_rel);
                if (server.stopping.load(.acquire)) res.keep_alive = false;
                self.dispatch(&req, &res) catch {
                    // Nothing sent yet: say so. Otherwise the connection ends
                    // without the final chunk, which tells the client the
                    // answer is incomplete.
                    res.keep_alive = false;
                    if (res.mode == .none) res.fail(500, "internal_error", "The server could not complete the request.") catch {};
                };
                if (!res.finished) res.keep_alive = false;
                if (server.observer) |observe| observe(server.ctx, .{
                    .method = req.method,
                    .path = self.path,
                    .status = res.status,
                    .key_id = req.key_id,
                    .person = req.person,
                    .started_ms = started,
                    .duration_ms = sys.monotonicMs() - started,
                    .bytes_sent = res.sent,
                });
                if (!res.keep_alive or server.stopping.load(.acquire)) return false;
                // Skip a small unread body so the next request can be read;
                // for a large one closing is cheaper.
                return self.drainBody(64 * 1024);
            }

            fn refuse(self: *Slot, r: Refusal) void {
                var res: Response = .{ .slot = self, .head_only = false, .keep_alive = false, .http10 = false };
                res.fail(r.status, r.code, r.message) catch {};
            }

            /// Somebody opened a page by the name of the computer. A name can
            /// be pointed anywhere, so the server answers to none; the page
            /// says where it is.
            fn byNumber(self: *Slot, req: *const Request) bool {
                const server = self.server;
                if (req.method != .GET or server.options.allowed_hosts.len != 0) return false;
                const page = for (server.routes) |*r| {
                    if (r.linked and r.method == .GET and std.mem.eql(u8, r.path, req.path)) break r.path;
                } else return false;
                const ip: [4]u8 = switch (server.options.bind) {
                    .loopback => .{ 127, 0, 0, 1 },
                    .network => |a| a,
                };
                if (std.mem.allEqual(u8, &ip, 0)) return false;
                var where: [120]u8 = undefined;
                var out: [900]u8 = undefined;
                const url = std.fmt.bufPrint(&where, "http{s}://{d}.{d}.{d}.{d}:{d}{s}", .{ if (server.options.identity != null) "s" else "", ip[0], ip[1], ip[2], ip[3], server.port(), page }) catch return false;
                const body = std.fmt.bufPrint(&out, "<!DOCTYPE html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>Another address</title><h1>Open it by its number</h1><p>This page does not answer to the name of a computer, because a name can be made to lead elsewhere. It is at:</p><p><a href=\"{s}\">{s}</a></p></html>", .{ url, url }) catch return false;
                var res: Response = .{ .slot = self, .head_only = false, .keep_alive = false, .http10 = false };
                res.send(421, "text/html; charset=utf-8", body) catch {};
                return true;
            }

            fn bad(message: []const u8) Refusal {
                return .{ .status = 400, .code = "bad_request", .message = message };
            }

            fn parse(self: *Slot, head: []const u8, req: *Request, res: *Response) ?Refusal {
                const line_end = std.mem.find(u8, head, "\r\n").?;
                var parts = std.mem.splitScalar(u8, head[0..line_end], ' ');
                const method = parts.next().?;
                const target = parts.next() orelse return bad("Malformed request line.");
                const version = parts.next() orelse return bad("Malformed request line.");
                if (parts.next() != null) return bad("Malformed request line.");
                if (std.mem.eql(u8, version, "HTTP/1.0")) {
                    res.http10 = true;
                } else if (!std.mem.eql(u8, version, "HTTP/1.1")) return .{ .status = 505, .code = "http_version", .message = "Only HTTP/1.1 is supported." };
                req.* = .{
                    .method = std.meta.stringToEnum(Method, method) orelse return .{ .status = 501, .code = "method", .message = "Unknown method." },
                    .path = "",
                    .headers = &.{},
                    .slot = self,
                };
                res.head_only = req.method == .HEAD;
                if (target.len == 0 or target[0] != '/') return bad("Malformed address.");
                for (target) |c| if (c <= ' ' or c >= 0x7f) return bad("Malformed address.");
                const q = std.mem.findScalar(u8, target, '?') orelse target.len;
                if (q < target.len) req.query = target[q + 1 ..];
                self.path = decodePath(target[0..q], &self.path_buf) orelse return bad("Malformed address.");
                req.path = self.path;

                var count: usize = 0;
                var host: ?[]const u8 = null;
                var length: ?u64 = null;
                var chunked = false;
                var connection: []const u8 = "";
                var lines = std.mem.splitSequence(u8, head[@min(line_end + 2, head.len - 4) .. head.len - 4], "\r\n");
                if (head.len > line_end + 4) while (lines.next()) |line| {
                    if (count == self.headers.len) return .{ .status = 431, .code = "headers_too_large", .message = "Too many headers." };
                    const colon = std.mem.findScalar(u8, line, ':') orelse return bad("Malformed header.");
                    const name = line[0..colon];
                    if (name.len == 0) return bad("Malformed header.");
                    // Rejects folded lines and "Name :" as well.
                    for (name) |c| if (c <= ' ' or c >= 0x7f) return bad("Malformed header.");
                    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
                    for (value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return bad("Malformed header.");
                    self.headers[count] = .{ .name = name, .value = value };
                    count += 1;
                    if (text.eqlFold(name, "host")) {
                        if (host != null) return bad("More than one Host header.");
                        host = value;
                    } else if (text.eqlFold(name, "content-length")) {
                        if (length != null) return bad("More than one Content-Length header.");
                        length = text.parseU64(value) orelse return bad("Malformed Content-Length.");
                    } else if (text.eqlFold(name, "transfer-encoding")) {
                        if (chunked or !text.eqlFold(value, "chunked")) return .{ .status = 501, .code = "transfer_encoding", .message = "Unsupported transfer encoding." };
                        chunked = true;
                    } else if (text.eqlFold(name, "connection")) {
                        connection = value;
                    } else if (text.eqlFold(name, "expect")) {
                        if (!text.eqlFold(value, "100-continue")) return .{ .status = 417, .code = "expectation", .message = "Unsupported expectation." };
                        self.expects_continue = true;
                    }
                };
                req.headers = self.headers[0..count];
                // Two ways of giving the length is how requests are smuggled.
                if (chunked and (length != null or res.http10)) return bad("Conflicting body length.");
                if (chunked) {
                    self.body_mode = .chunked;
                } else if (length) |n| {
                    self.body_mode = if (n == 0) .none else .exact;
                    self.body_left = n;
                }
                res.keep_alive = if (res.http10) text.findFold(connection, "keep-alive") != null else text.findFold(connection, "close") == null;

                const name = host orelse return bad("The Host header is missing.");
                if (!self.server.hostAllowed(name)) return .{ .status = 421, .code = "host", .message = "This server does not answer to that host name." };
                return self.checkOrigin(req, res, name);
            }

            fn checkOrigin(self: *Slot, req: *const Request, res: *Response, host: []const u8) ?Refusal {
                const server = self.server;
                const refusal: Refusal = .{ .status = 403, .code = "origin", .message = "Web pages from this address may not use the server." };
                if (req.header("origin")) |origin| {
                    var nth: usize = 0;
                    for (req.headers) |h| nth += @intFromBool(text.eqlFold(h.name, "origin"));
                    if (nth > 1) return refusal;
                    // The server's own pages.
                    const own = if (server.options.identity == null) "http://" else "https://";
                    if (std.mem.startsWith(u8, origin, own) and text.eqlFold(origin[own.len..], host)) return null;
                    for (server.options.allowed_origins) |allowed| if (text.eqlFold(allowed, origin)) {
                        res.origin = origin;
                        return null;
                    };
                    server.refused.add(origin);
                    return refusal;
                }
                // Images, scripts and links from other pages have no Origin.
                if (req.header("sec-fetch-site")) |site| {
                    if (!text.eqlFold(site, "same-origin") and !text.eqlFold(site, "none") and !self.followed(req)) return refusal;
                }
                return null;
            }

            /// A person followed a link to a page that is meant for it.
            fn followed(self: *Slot, req: *const Request) bool {
                if (req.method != .GET or !text.eqlFold(req.header("sec-fetch-mode") orelse "", "navigate") or !text.eqlFold(req.header("sec-fetch-dest") orelse "", "document")) return false;
                for (self.server.routes) |*r| if (r.linked and r.method == .GET and matchPath(r.path, req.path) != null) return true;
                return false;
            }

            fn dispatch(self: *Slot, req: *Request, res: *Response) anyerror!void {
                const server = self.server;
                if (req.method == .OPTIONS and res.origin.len > 0) return self.preflight(req, res);
                var path_known = false;
                const route = for (server.routes) |*r| {
                    const rest = matchPath(r.path, req.path) orelse continue;
                    path_known = true;
                    if (r.method != req.method and !(req.method == .HEAD and r.method == .GET)) continue;
                    req.rest = rest;
                    break r;
                } else null;
                // Unknown addresses look like protected ones to strangers.
                if (route == null or !route.?.public) {
                    const granted = server.authorize(req) orelse {
                        res.keep_alive = false;
                        return res.fail(401, "invalid_api_key", "A valid API key is needed.");
                    };
                    req.key_id = granted.id;
                    req.access = granted.access;
                    req.person = granted.person;
                }
                const r = route orelse return if (path_known) res.fail(405, "method_not_allowed", "This address does not take that method.") else res.fail(404, "not_found", "There is nothing at this address.");
                if (!r.public and @backingInt(req.access) < @backingInt(r.access)) return res.fail(403, "permission_denied", "This key may not do that.");
                if (server.gate) |gate| if (gate(server.ctx, req, r)) |no| {
                    res.keep_alive = false;
                    return res.fail(no.status, no.code, no.message);
                };
                self.body_limit = r.max_body;
                if (self.body_mode == .exact and self.body_left > r.max_body) {
                    res.keep_alive = false;
                    return res.fail(413, "body_too_large", "The request body is too large.");
                }
                if (!r.stream_body) {
                    var n: usize = 0;
                    while (true) {
                        const got = self.readBody(self.body.get()[n..]) catch |err| {
                            res.keep_alive = false;
                            return switch (err) {
                                error.BodyTooLarge => res.fail(413, "body_too_large", "The request body is too large."),
                                error.Timeout => res.fail(408, "timeout", "The request took too long to arrive."),
                                error.BadRequest => res.fail(400, "bad_request", "Malformed request body."),
                                else => err,
                            };
                        };
                        if (got == 0) break;
                        n += got;
                    }
                    req.body = self.body.get()[0..n];
                }
                try r.handler(server.ctx, req, res);
                if (res.mode == .none) return error.BadResponse;
                try res.finish();
            }

            /// Only for origins on the list, which may then send the headers
            /// they name (client libraries add their own) from a public page
            /// to this computer.
            fn preflight(self: *Slot, req: *const Request, res: *Response) Error!void {
                var buf: [2048]u8 = undefined;
                const asked = req.header("access-control-request-headers") orelse "";
                const listed = asked.len <= 1024 and for (asked) |c| {
                    if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != ',' and c != ' ') break false;
                } else true;
                const answer = std.fmt.bufPrint(&buf, "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: {s}\r\nVary: Origin\r\nAccess-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE\r\nAccess-Control-Allow-Headers: {s}\r\n{s}Access-Control-Max-Age: 600\r\nConnection: close\r\n\r\n", .{
                    res.origin,
                    if (listed and asked.len != 0) asked else "Authorization, Content-Type, X-Api-Key, Anthropic-Version",
                    if (req.header("access-control-request-private-network") != null) "Access-Control-Allow-Private-Network: true\r\n" else "",
                }) catch return error.BadResponse;
                res.status = 204;
                res.mode = .exact;
                res.finished = true;
                res.keep_alive = false;
                return self.write(answer);
            }

            // ── Request body ──

            fn fromHead(self: *Slot, out: []u8) Error!usize {
                if (self.at < self.have) {
                    const n = @min(out.len, self.have - self.at);
                    @memcpy(out[0..n], self.head[self.at..][0..n]);
                    self.at += n;
                    return n;
                }
                const n = try self.stream.read(out);
                if (n == 0) return error.ClientGone;
                return n;
            }

            fn bodyByte(self: *Slot) Error!u8 {
                var one: [1]u8 = undefined;
                _ = try self.fromHead(&one);
                return one[0];
            }

            /// 0 at the end of the body.
            fn readBody(self: *Slot, out: []u8) Error!usize {
                if (self.body_mode == .none) return 0;
                if (self.expects_continue) {
                    self.expects_continue = false;
                    try self.write("HTTP/1.1 100 Continue\r\n\r\n");
                }
                const o = &self.server.options;
                self.stream.idle_ms = o.idle_ms;
                // Counted from the first call: a client that trickles bytes
                // falls behind the allowance and is cut off.
                if (self.body_read == 0 and self.chunk_first) self.body_started = sys.monotonicMs();
                self.stream.deadline_ms = self.body_started + o.idle_ms + (self.body_read + out.len) * 1000 / @max(o.min_body_rate, 1);
                defer self.stream.deadline_ms = 0;
                if (self.body_mode == .chunked and self.body_left == 0) {
                    if (!try self.nextChunk()) {
                        self.body_mode = .none;
                        return 0;
                    }
                }
                if (self.body_left > self.body_limit - self.body_read) return error.BodyTooLarge;
                if (out.len == 0) return error.BodyTooLarge;
                const n = try self.fromHead(out[0..@intCast(@min(out.len, self.body_left))]);
                self.body_left -= n;
                self.body_read += n;
                if (self.body_left == 0 and self.body_mode == .exact) self.body_mode = .none;
                return n;
            }

            /// Read the next chunk's size; false after the last one.
            fn nextChunk(self: *Slot) Error!bool {
                if (!self.chunk_first) {
                    if (try self.bodyByte() != '\r' or try self.bodyByte() != '\n') return error.BadRequest;
                }
                self.chunk_first = false;
                var size: u64 = 0;
                var digits: usize = 0;
                var c = try self.bodyByte();
                while (std.fmt.charToDigit(c, 16)) |d| {
                    digits += 1;
                    if (digits > 15) return error.BadRequest;
                    size = (size << 4) | d;
                    c = try self.bodyByte();
                } else |_| {}
                if (digits == 0) return error.BadRequest;
                try self.skipLine(c);
                if (size > 0) {
                    self.body_left = size;
                    return true;
                }
                for (0..32) |_| {
                    c = try self.bodyByte();
                    try self.skipLine(c);
                    if (c == '\r') return false;
                }
                return error.BadRequest;
            }

            fn skipLine(self: *Slot, first: u8) Error!void {
                var c = first;
                for (0..4096) |_| {
                    if (c == '\r') return if (try self.bodyByte() == '\n') {} else error.BadRequest;
                    if (c == '\n') return error.BadRequest;
                    c = try self.bodyByte();
                }
                return error.BadRequest;
            }

            fn drainBody(self: *Slot, most: usize) bool {
                if (self.body_mode == .none) return true;
                if (self.expects_continue) return false;
                self.body_limit = self.body_read + most;
                var sink: [4096]u8 = undefined;
                while (true) if ((self.readBody(&sink) catch return false) == 0) return true;
            }
        };

        // ── Checks ──

        /// An API key in "Authorization: Bearer" or "X-Api-Key".
        fn authorize(self: *Self, req: *const Request) ?api_keys.Granted {
            var presented: []const u8 = "";
            if (req.header("authorization")) |v| {
                if (v.len > 7 and text.eqlFold(v[0..7], "bearer ")) presented = std.mem.trim(u8, v[7..], " ");
            } else if (req.header("x-api-key")) |v| presented = v;
            if (presented.len > 0) if (self.keys.check(presented, sys.unixMs())) |granted| return granted;
            if (presented.len > 0) if (self.others) |ask| if (ask(self.ctx, presented)) |granted| return granted;
            // Keyless mode ignores whatever a client puts in the key field:
            // most insist on sending something.
            // Never for a browser: a page that may ask still shows a key.
            if (req.header("origin") == null) if (self.options.keyless) |access| return .{ .id = 0, .access = access };
            return null;
        }

        fn hostAllowed(self: *const Self, host: []const u8) bool {
            const colon = std.mem.findScalarLast(u8, host, ':');
            const name = if (colon) |i| host[0..i] else host;
            const given: u64 = if (colon) |i| text.parseU64(host[i + 1 ..]) orelse return false else 80;
            for (self.options.allowed_hosts) |allowed| {
                if (text.eqlFold(allowed, name) or text.eqlFold(allowed, host)) return true;
            }
            if (given != self.listener.port) return false;
            if (text.eqlFold(name, "localhost")) return true;
            // An address cannot be rebound the way a name can.
            var bytes: [4]u8 = undefined;
            if (!parseIpv4(name, &bytes)) return false;
            return bytes[0] == 127 or self.options.bind == .network;
        }
    };
}

/// Origins turned away lately, for an "allow this page?" prompt.
pub const RefusedOrigins = struct {
    mutex: worker.Mutex = .{},
    items: [8][256]u8 = undefined,
    lens: [8]u16 = @splat(0),
    next: usize = 0,
    /// Grows with every refusal; compare to notice new ones.
    count: std.atomic.Value(u32) = .init(0),

    fn add(self: *RefusedOrigins, origin: []const u8) void {
        _ = self.count.fetchAdd(1, .acq_rel);
        if (origin.len > 256) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.items, self.lens) |*item, n| if (std.mem.eql(u8, item[0..n], origin)) return;
        @memcpy(self.items[self.next][0..origin.len], origin);
        self.lens[self.next] = @intCast(origin.len);
        self.next = (self.next + 1) % self.items.len;
    }

    /// Copy entry `i` (0 to 7) into `out`; empty when unused.
    pub fn get(self: *RefusedOrigins, i: usize, out: *[256]u8) []const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = self.lens[i];
        @memcpy(out[0..n], self.items[i][0..n]);
        return out[0..n];
    }
};

fn parseIpv4(s: []const u8, out: *[4]u8) bool {
    var it = std.mem.splitScalar(u8, s, '.');
    for (out) |*b| {
        const part = it.next() orelse return false;
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return false;
        b.* = std.math.cast(u8, text.parseU64(part) orelse return false) orelse return false;
    }
    return it.next() == null;
}

/// Percent-decode and refuse what could confuse a handler that builds names
/// from it: control bytes, backslashes, "." and ".." segments.
fn decodePath(raw: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        var c = raw[i];
        if (c == '%') {
            if (raw.len - i < 3) return null;
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return null;
            c = (hi << 4) | lo;
            i += 2;
        }
        if (c < ' ' or c == 0x7f or c == '\\' or n == out.len) return null;
        out[n] = c;
        n += 1;
    }
    if (!std.unicode.utf8ValidateSlice(out[0..n])) return null;
    var parts = std.mem.splitScalar(u8, out[0..n], '/');
    while (parts.next()) |p| if (std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return null;
    return out[0..n];
}

/// What "*" matched ("" for exact routes); null when the route does not fit.
fn matchPath(pattern: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, pattern, "/*")) {
        const base = pattern[0 .. pattern.len - 1];
        return if (path.len > base.len and std.mem.startsWith(u8, path, base)) path[base.len..] else null;
    }
    return if (std.mem.eql(u8, pattern, path)) "" else null;
}

/// The error types the Anthropic API documents, by status.
pub fn anthropicType(status: u16) []const u8 {
    return switch (status) {
        401 => "authentication_error",
        403 => "permission_error",
        404 => "not_found_error",
        413 => "request_too_large",
        429 => "rate_limit_error",
        503, 529 => "overloaded_error",
        else => if (status >= 500) "api_error" else "invalid_request_error",
    };
}

fn reason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        413 => "Content Too Large",
        417 => "Expectation Failed",
        421 => "Misdirected Request",
        422 => "Unprocessable Content",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        else => "Status",
    };
}
