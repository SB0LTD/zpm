const std = @import("std");
const testing = std.testing;
const http = @import("http_stream.sig");
const support = @import("test_support.sig");
const sys = @import("sys.sig");
const worker = @import("worker_thread");

var ex: http.Exchange = .{};
var server: support.Server = .{};
var other: support.Server = .{};
var seen_auth = std.atomic.Value(u32).init(0);
var body_buf: [256 * 1024]u8 = undefined;
var big: [200_000]u8 = undefined;

fn handler(s: *support.Server, c: *support.Conn) void {
    if (c.header("authorization") != null) _ = seen_auth.fetchAdd(1, .acq_rel);
    if (c.is("GET /plain")) return c.ok("hello");
    if (c.is("GET /big")) return c.file(&big);
    if (c.is("GET /cut")) return c.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nshort");
    if (c.is("GET /chunkcut")) return c.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n");
    if (c.is("GET /badchunk")) return c.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nhello\r\n0\r\n\r\n");
    if (c.is("GET /hugechunk")) return c.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nfffffffffffffffff\r\n");
    if (c.is("GET /chunked")) {
        for ("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;x=1\r\nhello\r\n1\r\n \r\n5\r\nworld\r\n0\r\nT: 1\r\n\r\n") |b| c.send(&.{b});
        return;
    }
    if (c.is("GET /close")) return c.send("HTTP/1.1 200 OK\r\n\r\nto the end");
    if (c.is("GET /gzip")) return c.send("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 1\r\n\r\nx");
    if (c.is("GET /twolengths")) return c.send("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nxx");
    if (c.is("GET /garbage")) return c.send("not http at all\r\n\r\n");
    if (c.is("GET /interim")) return c.send("HTTP/1.1 103 Early Hints\r\nLink: x\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    if (c.is("GET /silent")) {
        c.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nx");
        while (!s.stop.requested() and !c.stream.peerGone()) worker.sleepMicroseconds(5000);
        return;
    }
    if (c.is("GET /drip")) {
        c.send("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n");
        while (!s.stop.requested() and !c.stream.peerGone()) {
            c.send("x");
            worker.sleepMicroseconds(5000);
        }
        return;
    }
    if (c.is("GET /relative")) return c.send("HTTP/1.1 302 Found\r\nLocation: /plain\r\nContent-Length: 3\r\n\r\nxxx");
    if (c.is("GET /loop")) return c.send("HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\n\r\n");
    if (c.is("GET /away")) return c.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/plain\r\nContent-Length: 0\r\n\r\n", .{other.listener.port});
    if (c.is("GET /back")) return c.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/bounce\r\nContent-Length: 0\r\n\r\n", .{other.listener.port});
    if (c.is("GET /public")) return c.send("HTTP/1.1 302 Found\r\nLocation: http://example.com/\r\nContent-Length: 0\r\n\r\n");
    if (c.is("POST /echo")) return c.ok(c.readBody());
    if (c.is("GET /sse")) return c.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: one\n\nevent: x\r\ndata: two\r\ndata: lines\r\n\r\n");
    c.send("HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\n\r\nnope");
}
var other_auth = std.atomic.Value(u32).init(0);
fn otherHandler(_: *support.Server, c: *support.Conn) void {
    if (c.header("authorization") != null) _ = other_auth.fetchAdd(1, .acq_rel);
    if (c.is("GET /bounce")) return c.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/plain\r\nContent-Length: 0\r\n\r\n", .{server.listener.port});
    c.ok("other");
}

fn get(path: []const u8, opts: http.Options, out: *http.Collector) http.Error!http.Result {
    var url: [256]u8 = undefined;
    var o = opts;
    o.url = server.url(&url, path);
    out.* = .{ .out = &body_buf };
    return ex.run(o, out.sink());
}

test "http_stream: bodies, framing and faults" {
    support.fill(&big, 7);
    try server.start(handler, null);
    defer server.finish();
    var c: http.Collector = undefined;
    const base: http.Options = .{ .url = "", .idle_ms = 3000 };

    var r = try get("/plain", base, &c);
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqualStrings("hello", c.body());
    r = try get("/big", base, &c);
    try testing.expectEqualSlices(u8, &big, c.body());
    var ranged = base;
    ranged.range = .{ .start = 150_000 };
    r = try get("/big", ranged, &c);
    try testing.expectEqual(@as(u16, 206), r.status);
    try testing.expectEqualSlices(u8, big[150_000..], c.body());
    r = try get("/chunked", base, &c);
    try testing.expectEqualStrings("hello world", c.body());
    r = try get("/close", base, &c);
    try testing.expectEqualStrings("to the end", c.body());
    try testing.expect(!r.length_known);
    r = try get("/interim", base, &c);
    try testing.expectEqualStrings("ok", c.body());
    r = try get("/missing", base, &c);
    try testing.expectEqual(@as(u16, 404), r.status);

    try testing.expectError(error.Truncated, get("/cut", base, &c));
    try testing.expectError(error.Truncated, get("/chunkcut", base, &c));
    try testing.expectError(error.BadResponse, get("/badchunk", base, &c));
    try testing.expectError(error.BadResponse, get("/hugechunk", base, &c));
    try testing.expectError(error.UnsupportedEncoding, get("/gzip", base, &c));
    try testing.expectError(error.BadResponse, get("/twolengths", base, &c));
    try testing.expectError(error.BadResponse, get("/garbage", base, &c));
    var small = base;
    small.max_body = 4;
    try testing.expectError(error.BodyTooLarge, get("/plain", small, &c));
    try testing.expectError(error.BodyTooLarge, get("/chunked", small, &c));

    var post = base;
    post.method = .POST;
    post.body = "{\"a\":1}";
    post.content_type = "application/json";
    r = try get("/echo", post, &c);
    try testing.expectEqualStrings("{\"a\":1}", c.body());
}

fn cancelSoon(raw: ?*anyopaque) void {
    const cancel: *http.Cancel = @ptrCast(@alignCast(raw.?));
    worker.sleepMicroseconds(150_000);
    cancel.request();
}

test "http_stream: silence, deadline and cancel" {
    try server.start(handler, null);
    defer server.finish();
    var c: http.Collector = undefined;
    var t0 = sys.monotonicMs();
    try testing.expectError(error.Timeout, get("/silent", .{ .url = "", .idle_ms = 200 }, &c));
    try testing.expect(sys.monotonicMs() - t0 < 1500);
    // Bytes keep coming, so only the total limit ends this one.
    t0 = sys.monotonicMs();
    try testing.expectError(error.Timeout, get("/drip", .{ .url = "", .idle_ms = 5000, .total_ms = 300 }, &c));
    try testing.expect(sys.monotonicMs() - t0 < 1500);
    var cancel: http.Cancel = .{};
    var thread: worker.Thread = .{};
    try thread.start(cancelSoon, &cancel);
    t0 = sys.monotonicMs();
    try testing.expectError(error.Cancelled, get("/silent", .{ .url = "", .idle_ms = 10_000, .cancel = &cancel }, &c));
    try testing.expect(sys.monotonicMs() - t0 < 1000);
    try thread.join();
    try testing.expectError(error.Cancelled, get("/plain", .{ .url = "", .cancel = &cancel }, &c));
}

test "http_stream: redirects keep credentials at home" {
    try server.start(handler, null);
    defer server.finish();
    try other.start(otherHandler, null);
    defer other.finish();
    var c: http.Collector = undefined;
    const base: http.Options = .{ .url = "", .bearer = "secret-token", .idle_ms = 3000 };
    seen_auth.store(0, .release);
    other_auth.store(0, .release);
    var r = try get("/relative", base, &c);
    try testing.expectEqualStrings("hello", c.body());
    try testing.expect(r.authorized);
    try testing.expectEqual(@as(u32, 2), seen_auth.load(.acquire));
    r = try get("/away", base, &c);
    try testing.expectEqualStrings("other", c.body());
    try testing.expect(!r.authorized);
    try testing.expectEqual(@as(u32, 0), other_auth.load(.acquire));
    // Away and back again: the token stays dropped.
    seen_auth.store(0, .release);
    r = try get("/back", base, &c);
    try testing.expectEqualStrings("hello", c.body());
    try testing.expectEqual(@as(u8, 2), r.redirects);
    try testing.expectEqual(@as(u32, 1), seen_auth.load(.acquire));
    try testing.expectEqual(@as(u32, 0), other_auth.load(.acquire));
    try testing.expectError(error.TooManyRedirects, get("/loop", base, &c));
    try testing.expectError(error.InsecureUrl, get("/public", base, &c));
}

test "http_stream: what is wrong with a certificate, in words" {
    var out: [96]u8 = undefined;
    try testing.expectEqualStrings("The certificate of this site ran out on 12 Apr 2015.", http.certificateText(.{ .why = .expired, .date = 1428883199 }, &out));
    try testing.expectEqualStrings("The certificate of this site is not good before 1 Jan 2026.", http.certificateText(.{ .why = .not_yet, .date = 1767225600 }, &out));
    try testing.expectEqualStrings("The certificate of this site is for another name.", http.certificateText(.{ .why = .other_name }, &out));
    try testing.expectEqualStrings("The certificate of this site is from nobody this computer trusts.", http.certificateText(.{ .why = .untrusted }, &out));
    try testing.expectEqualStrings("The site could not prove that its certificate is its own.", http.certificateText(null, &out));
}

test "http_stream: refused inputs never reach the network" {
    var c: http.Collector = .{ .out = &body_buf };
    const s = c.sink();
    for ([_][]const u8{ "http://example.com/", "http://127.0.0.1.evil.test/", "http://127.1/" }) |url| {
        try testing.expectError(error.InsecureUrl, ex.run(.{ .url = url }, s));
    }
    for ([_][]const u8{ "ftp://x/", "https://a b/", "https://x/\r\nEvil: 1", "https://user@x/", "https://x/#f", "x", "https://" }) |url| {
        try testing.expectError(error.InvalidUrl, ex.run(.{ .url = url }, s));
    }
    try testing.expectError(error.InvalidHeader, ex.run(.{ .url = "http://127.0.0.1:1/", .headers = "authorization: x\r\n" }, s));
    try testing.expectError(error.InvalidHeader, ex.run(.{ .url = "http://127.0.0.1:1/", .headers = "X: 1\r\nCookie: x\r\n" }, s));
    try testing.expectError(error.InvalidHeader, ex.run(.{ .url = "http://127.0.0.1:1/", .bearer = "a\r\nX: 1" }, s));
}

const Events = struct {
    text: [512]u8 = undefined,
    len: usize = 0,
    fn on(ctx: *anyopaque, e: http.SseEvent) bool {
        const self: *Events = @ptrCast(@alignCast(ctx));
        const s = std.fmt.bufPrint(self.text[self.len..], "[{s}|{s}|{s}]", .{ e.name, e.data, e.id }) catch return false;
        self.len += s.len;
        return true;
    }
};

test "http_stream: event stream parsing at every split" {
    const input = "\xEF\xBB\xBFdata: a\n\n: note\nid: 7\nevent: tool\ndata:b\r\ndata: c\r\n\r\ndata\n\nevent: lost\n\nretry: 250\rdata: \xD7\xA9\r\rdata: unfinished";
    const want = "[message|a|][tool|b\nc|7][message||7][message|\xD7\xA9|7]";
    for (1..input.len) |step| {
        var buf: [32]u8 = undefined;
        var p: http.SseParser = .{ .buf = &buf };
        var got: Events = .{};
        var at: usize = 0;
        while (at < input.len) : (at += step) try p.feed(input[at..@min(input.len, at + step)], .{ .ctx = &got, .on_event = Events.on });
        try testing.expectEqualStrings(want, got.text[0..got.len]);
        try testing.expectEqual(@as(?u64, 250), p.retry_ms);
    }
    var tiny: [8]u8 = undefined;
    var p: http.SseParser = .{ .buf = &tiny };
    var got: Events = .{};
    try testing.expectError(error.EventTooLarge, p.feed("data: 123456789\n\n", .{ .ctx = &got, .on_event = Events.on }));
}
