const std = @import("std");
const testing = std.testing;
const http_server = @import("http_server.sig");
const http = @import("http_stream.sig");
const api_keys = @import("api_keys.sig");
const net = @import("net_socket.sig");
const sys = @import("sys.sig");
const worker = @import("worker_thread");

const S = http_server.Server(.{ .connections = 4, .head_bytes = 4096, .body_bytes = 64 * 1024, .max_headers = 16 });
var server: S = .{};
var keys: api_keys.Ring = .{};
var key: [api_keys.key_len]u8 = undefined;
var full_key: [api_keys.key_len]u8 = undefined;
var stream: net.Stream = .{};
var stream2: net.Stream = .{};
var reply_buf: [128 * 1024]u8 = undefined;
var ex: http.Exchange = .{};
var events = std.atomic.Value(u32).init(0);
var streamed = std.atomic.Value(u64).init(0);
var saw_cancel = std.atomic.Value(bool).init(false);

fn health(_: ?*anyopaque, _: *S.Request, res: *S.Response) anyerror!void {
    try res.json(200, "{\"ok\":true}");
}
fn echo(_: ?*anyopaque, req: *S.Request, res: *S.Response) anyerror!void {
    try res.send(200, "text/plain", req.body);
}
fn model(_: ?*anyopaque, req: *S.Request, res: *S.Response) anyerror!void {
    try res.send(200, "text/plain", req.rest);
}
fn sse(_: ?*anyopaque, _: *S.Request, res: *S.Response) anyerror!void {
    try res.beginEvents();
    try res.event("", "{\"a\":1}");
    try res.event("note", "two\nlines\r\nevent: forged");
    try res.event("", "[DONE]");
}
fn broken(_: ?*anyopaque, _: *S.Request, _: *S.Response) anyerror!void {
    return error.Oops;
}
fn halfway(_: ?*anyopaque, _: *S.Request, res: *S.Response) anyerror!void {
    try res.begin(200, "text/plain", null);
    try res.write("part");
    return error.Oops;
}
fn upload(_: ?*anyopaque, req: *S.Request, res: *S.Response) anyerror!void {
    var buf: [1000]u8 = undefined;
    var n: u64 = 0;
    while (true) {
        const got = try req.readBody(&buf);
        if (got == 0) break;
        n += got;
    }
    streamed.store(n, .release);
    try res.json(200, "{}");
}
fn endless(_: ?*anyopaque, req: *S.Request, res: *S.Response) anyerror!void {
    try res.beginEvents();
    while (!req.cancelled()) {
        try res.event("", "tick");
        worker.sleepMicroseconds(2000);
    }
    saw_cancel.store(true, .release);
}
/// Puts its request to another handler, and gives what came back in brackets.
fn inner(ctx: ?*anyopaque, req: *S.Request, res: *S.Response) anyerror!void {
    var buf: [256]u8 = undefined;
    var b: @import("text.sig").Builder = .{ .buf = &buf };
    var r = req.*;
    r.given = "0123456789";
    var out: S.Response = .{ .slot = req.slot, .head_only = false, .keep_alive = false, .http10 = false, .hold = &b };
    try b.put("[");
    try upload(ctx, &r, &out);
    out = .{ .slot = req.slot, .head_only = false, .keep_alive = false, .http10 = false, .hold = &b };
    try sse(ctx, &r, &out);
    try out.finish();
    try b.put("]");
    try res.send(200, "text/plain", b.text());
}
fn observe(_: ?*anyopaque, _: http_server.Event) void {
    _ = events.fetchAdd(1, .acq_rel);
}

const routes = [_]S.Route{
    .{ .method = .GET, .path = "/api/health", .handler = health, .public = true },
    .{ .method = .POST, .path = "/echo", .handler = echo },
    .{ .method = .GET, .path = "/v1/models/*", .handler = model },
    .{ .method = .GET, .path = "/sse", .handler = sse },
    .{ .method = .GET, .path = "/inner", .handler = inner },
    .{ .method = .GET, .path = "/broken", .handler = broken },
    .{ .method = .GET, .path = "/halfway", .handler = halfway },
    .{ .method = .GET, .path = "/endless", .handler = endless },
    .{ .method = .POST, .path = "/upload", .handler = upload, .stream_body = true, .max_body = 1 << 20 },
    .{ .method = .POST, .path = "/admin", .handler = health, .access = .full },
    .{ .method = .POST, .path = "/v1/messages", .handler = echo },
};

fn begin(options: http_server.Options) !void {
    keys.len = 0;
    _ = try keys.create("test", .inference, null, &key);
    _ = try keys.create("owner", .full, null, &full_key);
    var o = options;
    o.port = 0;
    server.observer = observe;
    try server.start(o, &routes, &keys, null);
}

/// Send raw bytes on a fresh connection and read until the server closes.
/// "@H" becomes the right Host line and "@K" a good key line.
fn talk(comptime request: []const u8) ![]const u8 {
    try stream.connect("127.0.0.1", server.port(), 2000);
    defer stream.close();
    stream.idle_ms = 3000;
    var it = std.mem.splitScalar(u8, request, '@');
    try stream.writeAll(it.next().?);
    while (it.next()) |part| {
        var line: [128]u8 = undefined;
        try stream.writeAll(if (part[0] == 'H')
            try std.fmt.bufPrint(&line, "Host: 127.0.0.1:{d}\r\n", .{server.port()})
        else if (part[0] == 'K') try std.fmt.bufPrint(&line, "Authorization: Bearer {s}\r\n", .{key}) else unreachable);
        try stream.writeAll(part[1..]);
    }
    return readReply(&stream);
}
fn readReply(s: *net.Stream) ![]const u8 {
    var n: usize = 0;
    while (true) {
        const got = s.read(reply_buf[n..]) catch break;
        if (got == 0) break;
        n += got;
    }
    return reply_buf[0..n];
}
fn status(reply: []const u8) u16 {
    if (reply.len < 12) return 0;
    return std.fmt.parseInt(u16, reply[9..12], 10) catch 0;
}
fn expectStatus(comptime want: u16, comptime request: []const u8) !void {
    const got = try talk(request);
    if (status(got) != want) {
        std.debug.print("want {d}, got: {s}\n", .{ want, got });
        return error.WrongStatus;
    }
}

test "http_server: answers, limits and malformed requests" {
    try begin(.{ .head_ms = 3000 });
    defer server.stop(500);
    try expectStatus(200, "GET /api/health HTTP/1.1\r\n@HConnection: close\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, try talk("GET /v1/models/o%2Fr:Q4 HTTP/1.1\r\n@H@KConnection: close\r\n\r\n"), "\r\n\r\no/r:Q4"));
    // Chunked request body, split oddly, and two requests in one packet.
    const two = try talk("POST /echo HTTP/1.1\r\n@H@KTransfer-Encoding: chunked\r\n\r\n3;e=1\r\nabc\r\n2\r\nde\r\n0\r\nX: y\r\n\r\nPOST /echo HTTP/1.1\r\n@H@KConnection: close\r\nContent-Length: 3\r\n\r\nxyz");
    try testing.expect(std.mem.find(u8, two, "\r\n\r\nabcde") != null and std.mem.endsWith(u8, two, "xyz"));
    // HEAD has the headers and no body.
    const head = try talk("HEAD /api/health HTTP/1.1\r\n@HConnection: close\r\n\r\n");
    try testing.expect(std.mem.find(u8, head, "Content-Length: 11\r\n") != null and std.mem.endsWith(u8, head, "\r\n\r\n"));
    try testing.expect(std.mem.find(u8, head, "X-Frame-Options: DENY") != null);
    try expectStatus(200, "GET /api/health HTTP/1.0\r\n@H\r\n");
    try expectStatus(404, "GET /nope HTTP/1.1\r\n@H@KConnection: close\r\n\r\n");
    try expectStatus(405, "GET /echo HTTP/1.1\r\n@H@KConnection: close\r\n\r\n");
    try expectStatus(400, "GET /api/health HTTP/1.1\r\nConnection: close\r\n\r\n");
    try expectStatus(400, "GET /api/health HTTP/1.1\r\n@H@H\r\n");
    try expectStatus(400, "GET http://x/ HTTP/1.1\r\n@H\r\n");
    try expectStatus(400, "GET /a/%2e%2e/b HTTP/1.1\r\n@H\r\n");
    try expectStatus(400, "GET /%00 HTTP/1.1\r\n@H\r\n");
    try expectStatus(400, "GET /%zz HTTP/1.1\r\n@H\r\n");
    try expectStatus(400, "GET /% HTTP/1.1\r\n@H\r\n");
    try expectStatus(400, "GET /api/health HTTP/1.1\r\n@HX-A : 1\r\n\r\n");
    try expectStatus(400, "GET /api/health HTTP/1.1\r\n@HX-A: 1\r\n folded\r\n\r\n");
    try expectStatus(400, "POST /echo HTTP/1.1\r\n@H@KContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n");
    try expectStatus(400, "POST /echo HTTP/1.1\r\n@H@KContent-Length: 3\r\nContent-Length: 3\r\n\r\nabc");
    try expectStatus(400, "POST /echo HTTP/1.1\r\n@H@KContent-Length: +3\r\n\r\nabc");
    try expectStatus(400, "POST /echo HTTP/1.1\r\n@H@KTransfer-Encoding: chunked\r\n\r\nzz\r\n");
    try expectStatus(501, "POST /echo HTTP/1.1\r\n@H@KTransfer-Encoding: gzip\r\n\r\n");
    try expectStatus(501, "BREW /echo HTTP/1.1\r\n@H\r\n");
    try expectStatus(505, "GET /echo HTTP/2.0\r\n@H\r\n");
    try expectStatus(413, "POST /echo HTTP/1.1\r\n@H@KContent-Length: 65537\r\n\r\n");
    try expectStatus(413, "POST /echo HTTP/1.1\r\n@H@KTransfer-Encoding: chunked\r\n\r\nfffff\r\n");
    try expectStatus(431, "GET /api/health HTTP/1.1\r\n@HX-A: " ++ "a" ** 5000 ++ "\r\n\r\n");
    try expectStatus(431, "GET /api/health HTTP/1.1\r\n@H" ++ "X-A: 1\r\n" ** 20 ++ "\r\n");
    try expectStatus(500, "GET /broken HTTP/1.1\r\n@H@K\r\n");
    // An answer that failed half way has no final chunk.
    const half = try talk("GET /halfway HTTP/1.1\r\n@H@K\r\n");
    try testing.expect(std.mem.endsWith(u8, half, "4\r\npart\r\n"));
    // Continue is granted only to a request that will be read.
    const cont = try talk("POST /echo HTTP/1.1\r\n@H@KExpect: 100-continue\r\nConnection: close\r\nContent-Length: 2\r\n\r\nhi");
    try testing.expect(std.mem.startsWith(u8, cont, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200"));
    try expectStatus(401, "POST /echo HTTP/1.1\r\n@HExpect: 100-continue\r\nContent-Length: 2\r\n\r\n");
}

test "http_server: keys, hosts and origins" {
    try begin(.{ .allowed_origins = &.{"https://ok.example"} });
    defer server.stop(500);
    try expectStatus(401, "POST /echo HTTP/1.1\r\n@HContent-Length: 0\r\n\r\n");
    try expectStatus(401, "POST /echo HTTP/1.1\r\n@HAuthorization: Bearer sk-sbai-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\r\nContent-Length: 0\r\n\r\n");
    try expectStatus(401, "GET /unknown?key=x HTTP/1.1\r\n@H\r\n");
    const shape = try talk("POST /v1/messages HTTP/1.1\r\n@HContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.find(u8, shape, "{\"type\":\"error\"") != null);
    try expectStatus(403, "POST /admin HTTP/1.1\r\n@H@KConnection: close\r\nContent-Length: 0\r\n\r\n");
    // DNS rebinding: right address, somebody else's name.
    try expectStatus(421, "GET /api/health HTTP/1.1\r\nHost: evil.example\r\n\r\n");
    try expectStatus(421, "GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n");
    try expectStatus(421, "GET /api/health HTTP/1.1\r\nHost: 10.0.0.1\r\n\r\n");
    // Pages of other sites, with and without a key.
    try expectStatus(403, "GET /api/health HTTP/1.1\r\n@HOrigin: https://evil.example\r\n\r\n");
    try expectStatus(403, "POST /echo HTTP/1.1\r\n@H@KOrigin: null\r\nContent-Length: 0\r\n\r\n");
    try expectStatus(403, "GET /api/health HTTP/1.1\r\n@HSec-Fetch-Site: cross-site\r\n\r\n");
    try expectStatus(403, "GET /api/health HTTP/1.1\r\n@HSec-Fetch-Site: same-site\r\n\r\n");
    try expectStatus(403, "OPTIONS /echo HTTP/1.1\r\n@HOrigin: https://evil.example\r\n\r\n");
    // A request line and nothing else.
    try expectStatus(400, "GET /api/health HTTP/1.1\r\n\r\n");
    var origin: [256]u8 = undefined;
    try testing.expectEqualStrings("https://evil.example", server.refused.get(0, &origin));
    const allowed = try talk("GET /api/health HTTP/1.1\r\n@HOrigin: https://ok.example\r\nSec-Fetch-Site: cross-site\r\nConnection: close\r\n\r\n");
    try testing.expectEqual(@as(u16, 200), status(allowed));
    try testing.expect(std.mem.find(u8, allowed, "Access-Control-Allow-Origin: https://ok.example\r\n") != null);
    try expectStatus(204, "OPTIONS /echo HTTP/1.1\r\n@HOrigin: https://ok.example\r\nAccess-Control-Request-Method: POST\r\n\r\n");
    // The other header, through our own client.
    var url: [64]u8 = undefined;
    var hdr: [96]u8 = undefined;
    var c: http.Collector = .{ .out = &reply_buf };
    const r = try ex.run(.{ .method = .POST, .url = try std.fmt.bufPrint(&url, "http://localhost:{d}/admin", .{server.port()}), .headers = try std.fmt.bufPrint(&hdr, "X-Api-Key: {s}\r\n", .{full_key}) }, c.sink());
    try testing.expectEqual(@as(u16, 200), r.status);
}

test "http_server: keyless is for programs, not for pages" {
    try begin(.{ .allowed_origins = &.{"https://ok.example"}, .keyless = .inference });
    defer server.stop(500);
    try expectStatus(200, "POST /echo HTTP/1.1\r\n@HConnection: close\r\nContent-Length: 0\r\n\r\n");
    try expectStatus(401, "POST /echo HTTP/1.1\r\n@HOrigin: https://ok.example\r\nContent-Length: 0\r\n\r\n");
    try expectStatus(200, "POST /echo HTTP/1.1\r\n@H@KOrigin: https://ok.example\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
    try expectStatus(403, "POST /admin HTTP/1.1\r\n@HConnection: close\r\nContent-Length: 0\r\n\r\n");
}

test "http_server: what may be opened" {
    var none: api_keys.Ring = .{};
    try testing.expectError(error.KeyRequired, server.start(.{ .bind = .{ .network = .{ 0, 0, 0, 0 } }, .port = 0 }, &routes, &none, null));
    try testing.expectError(error.PortNotAllowed, server.start(.{ .port = 80 }, &routes, &none, null));
    try testing.expectError(error.PortNotAllowed, server.start(.{ .port = 6667 }, &routes, &none, null));
    _ = try none.create("k", .full, null, &full_key);
    try testing.expectError(error.KeylessNotAllowed, server.start(.{ .bind = .{ .network = .{ 0, 0, 0, 0 } }, .port = 0, .keyless = .inference }, &routes, &none, null));
    // A taken port moves on to the next.
    var taken: net.Listener = .{};
    try taken.open(net.loopback_be, 0);
    defer taken.close();
    if (http_server.portAllowed(taken.port) and taken.port < 65_000) {
        try testing.expectError(error.PortBusy, server.start(.{ .port = taken.port, .port_tries = 0 }, &routes, &none, null));
        try server.start(.{ .port = taken.port, .keyless = .inference }, &routes, &none, null);
        defer server.stop(100);
        try testing.expect(server.port() > taken.port);
        try expectStatus(200, "POST /echo HTTP/1.1\r\n@HAuthorization: Bearer whatever\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
        try expectStatus(403, "POST /admin HTTP/1.1\r\n@HConnection: close\r\nContent-Length: 0\r\n\r\n");
    }
}

const Got = struct {
    n: usize = 0,
    fn on(ctx: *anyopaque, e: http.SseEvent) bool {
        const self: *Got = @ptrCast(@alignCast(ctx));
        const want = [_]http.SseEvent{ .{ .name = "message", .data = "{\"a\":1}", .id = "" }, .{ .name = "note", .data = "two\nlines\nevent: forged", .id = "" }, .{ .name = "message", .data = "[DONE]", .id = "" } };
        if (self.n >= want.len or !std.mem.eql(u8, e.name, want[self.n].name) or !std.mem.eql(u8, e.data, want[self.n].data)) return false;
        self.n += 1;
        return true;
    }
};

test "http_server: event stream and streamed upload" {
    try begin(.{});
    defer server.stop(500);
    var url: [64]u8 = undefined;
    var c: http.Collector = .{ .out = &reply_buf };
    var r = try ex.run(.{ .url = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/sse", .{server.port()}), .bearer = &key }, c.sink());
    try testing.expectEqual(@as(u16, 200), r.status);
    var buf: [256]u8 = undefined;
    var parser: http.SseParser = .{ .buf = &buf };
    var got: Got = .{};
    try parser.feed(c.body(), .{ .ctx = &got, .on_event = Got.on });
    try testing.expectEqual(@as(usize, 3), got.n);
    c = .{ .out = &reply_buf };
    const big = struct {
        var bytes: [500_000]u8 = @splat('u');
    };
    r = try ex.run(.{ .method = .POST, .url = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/upload", .{server.port()}), .bearer = &key, .body = &big.bytes }, c.sink());
    try testing.expectEqual(@as(u64, 500_000), streamed.load(.acquire));
}

test "http_server: slow clients, idle slots, shutdown" {
    try begin(.{ .head_ms = 400, .idle_ms = 400, .keep_alive_ms = 60_000 });
    // A head that never ends, dripped so there is never silence.
    try stream.connect("127.0.0.1", server.port(), 2000);
    stream.idle_ms = 3000;
    const t0 = sys.monotonicMs();
    for ("GET /api/health") |b| { // 15 x 30 ms, just past the limit
        stream.writeAll(&.{b}) catch break;
        worker.sleepMicroseconds(30_000);
        if (stream.peerGone()) break;
    }
    const reply = try readReply(&stream);
    stream.close();
    try testing.expectEqual(@as(u16, 408), status(reply));
    try testing.expect(sys.monotonicMs() - t0 < 2500);
    // A body that stops half way.
    try expectStatus(408, "POST /echo HTTP/1.1\r\n@H@KContent-Length: 10\r\n\r\nabc");
    // Four idle connections hold every slot; a fifth still gets served.
    var idle: [4]net.Stream = undefined;
    for (&idle) |*s| {
        s.* = .{};
        try s.connect("127.0.0.1", server.port(), 2000);
        var req: [128]u8 = undefined;
        try s.writeAll(try std.fmt.bufPrint(&req, "GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{server.port()}));
        try testing.expect(try s.read(&req) > 0);
    }
    try expectStatus(200, "GET /api/health HTTP/1.1\r\n@HConnection: close\r\n\r\n");
    for (&idle) |*s| s.close();
    // A client that leaves ends the work done for it.
    saw_cancel.store(false, .release);
    for (0..2) |round| {
        try stream2.connect("127.0.0.1", server.port(), 2000);
        var req: [256]u8 = undefined;
        try stream2.writeAll(try std.fmt.bufPrint(&req, "GET /endless HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ server.port(), key }));
        _ = try stream2.read(&req);
        if (round == 1) break;
        stream2.close();
        const until = sys.monotonicMs() + 2000;
        while (server.active.load(.acquire) > 0 and sys.monotonicMs() < until) worker.sleepMicroseconds(5000);
        try testing.expectEqual(@as(u32, 0), server.active.load(.acquire));
    }
    // Shutdown with that second stream still running.
    const t1 = sys.monotonicMs();
    server.stop(200);
    try testing.expect(sys.monotonicMs() - t1 < 2000);
    try testing.expect(events.load(.acquire) > 0);
    stream2.close();
    try testing.expectError(error.ConnectFailed, stream.connect("127.0.0.1", server.port(), 1500));
}

test "http_server: one handler asks another, and the client sees only the one answer" {
    try begin(.{});
    defer server.stop(500);
    streamed.store(0, .release);
    const got = try talk("GET /inner HTTP/1.1\r\n@H@KConnection: close\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\n[{}data: {\"a\":1}\n\nevent: note\ndata: two\ndata: lines\ndata: event: forged\n\ndata: [DONE]\n\n]"));
    try testing.expectEqual(1, std.mem.count(u8, got, "HTTP/1.1 "));
    try testing.expectEqual(10, streamed.load(.acquire));
}

test "http_server: with a certificate of the user's own" {
    const tls_serve = @import("tls_serve.sig");
    const tlsc = @import("tls_client");
    const T = struct {
        var id: tls_serve.Identity = .{};
        var cert: [8192]u8 = undefined;
        var secret: [1024]u8 = undefined;
        var record: [5 + (1 << 14) + 256]u8 = undefined;
        var out: [tlsc.Client.MAX_OUTPUT]u8 = undefined;
        fn roots(all: []tlsc.Cert) usize {
            return tlsc.parseRootsDer(&.{&tlsc.test_pki.root_der}, all);
        }
        fn exactly(to: []u8) !void {
            var n: usize = 0;
            while (n < to.len) {
                const got = try stream.read(to[n..]);
                if (got == 0) return error.Closed;
                n += got;
            }
        }
    };
    const files = tls_serve.testFiles(&T.cert, &T.secret);
    try T.id.load(files[0], files[1]);
    try begin(.{ .identity = &T.id });
    defer server.stop(500);
    // Plain words get a plain answer that says why.
    try expectStatus(400, "GET /api/health HTTP/1.1\r\n@H\r\n");

    try stream.connect("127.0.0.1", server.port(), 2000);
    defer stream.close();
    stream.idle_ms = 3000;
    var random: [64]u8 = undefined;
    sys.random(&random);
    var client: tlsc.Client = undefined;
    // (inside the days of the made-up authority)
    try client.init(.{ .hostname = "tls.galaxy.test", .now = 1790812800, .roots_fn = T.roots }, &random);
    defer client.wipe();
    const hello = try client.start(&T.out);
    try stream.writeAll(T.out[0..hello]);
    while (!client.done()) {
        try T.exactly(T.record[0..5]);
        const len = std.mem.readInt(u16, T.record[3..5], .big);
        try T.exactly(T.record[5..][0..len]);
        const step = try client.feed(T.record[0 .. 5 + @as(usize, len)], &T.out);
        if (step.written != 0) try stream.writeAll(T.out[0..step.written]);
    }
    var conn = client.conn(stream.tlsTransport());
    // Two requests on one connection, the second one longer than a record.
    var line: [400]u8 = undefined;
    for ([_]usize{ 5, 40_000 }) |size| {
        const head = try std.fmt.bufPrint(&line, "POST /echo HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n", .{ server.port(), key, size });
        try conn.write(head);
        var left = size;
        const words: [1000]u8 = @splat('w');
        while (left != 0) {
            const n = @min(left, words.len);
            try conn.write(words[0..n]);
            left -= n;
        }
        var n: usize = 0;
        while (true) {
            n += try conn.read(reply_buf[n..]);
            const at = (std.mem.find(u8, reply_buf[0..n], "\r\n\r\n") orelse continue) + 4;
            if (n - at == size) break;
        }
        try testing.expectEqual(200, status(reply_buf[0..n]));
        try testing.expectEqual(size, std.mem.count(u8, reply_buf[0..n], "w"));
    }
}
