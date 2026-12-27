//! The Hub and GitHub, played by a small server on this computer.
const std = @import("std");
const services = @import("studio_services");
const worker = @import("worker_thread");
const rows = @import("rows.sig");
const recipe = @import("recipe.sig");
const sources = @import("sources.sig");
const net = services.net_socket;
const sys = services.sys;
const testing = std.testing;

const data = "{\"q\":\"a\"}\n{\"q\":\"b\"}\n{\"q\":\"c\"}\n";

const Server = struct {
    listener: net.Listener = .{},
    stop: net.Cancel = .{},
    thread: worker.Thread = .{},
    hits: u32 = 0,
    token_seen: bool = false,

    fn start(s: *Server) !void {
        s.* = .{};
        try s.listener.open(net.loopback_be, 0);
        try s.thread.start(run, s);
    }
    fn finish(s: *Server) void {
        s.stop.request();
        s.thread.join() catch {};
        s.listener.close();
    }
    fn run(raw: ?*anyopaque) void {
        const s: *Server = @ptrCast(@alignCast(raw.?));
        while (!s.stop.requested()) {
            if (!s.listener.waitReady(20)) continue;
            const got = s.listener.accept() orelse continue;
            var stream: net.Stream = .{ .fd = got.fd, .cancel = &s.stop };
            var buf: [8192]u8 = undefined;
            var n: usize = 0;
            while (n < buf.len and std.mem.find(u8, buf[0..n], "\r\n\r\n") == null) {
                const k = stream.read(buf[n..]) catch break;
                if (k == 0) break;
                n += k;
            }
            if (n > 0) s.answer(&stream, buf[0..n]);
            stream.closeGently(500);
        }
    }
    fn answer(s: *Server, stream: *net.Stream, head: []const u8) void {
        s.hits += 1;
        if (std.mem.find(u8, head, "Bearer tok") != null) s.token_seen = true;
        var it = std.mem.splitScalar(u8, head, ' ');
        _ = it.next();
        const target = it.next() orelse "";
        const has = struct {
            fn f(t: []const u8, p: []const u8) bool {
                return std.mem.find(u8, t, p) != null;
            }
        }.f;
        if (has(target, "/tree/")) return send(stream, "200 OK", "", "[{\"type\":\"file\",\"path\":\"train-0.jsonl\",\"size\":30},{\"type\":\"file\",\"path\":\"train-1.jsonl\",\"size\":30},{\"type\":\"file\",\"path\":\"README.md\",\"size\":5}]");
        if (has(target, "/resolve/")) return send(stream, "206 Partial Content", "Content-Range: bytes 0-29/30\r\n", data);
        if (has(target, "/comments")) return send(stream, "200 OK", "", "[{\"user\":{\"login\":\"u2\"},\"body\":\"me \\\"too\\\"\"},{\"user\":{\"login\":\"u3\"},\"body\":\"third\"}]");
        if (has(target, "/issues?")) {
            // The first time the limit is reached.
            if (s.hits == 1) return send(stream, "403 Forbidden", "x-ratelimit-remaining: 0\r\nretry-after: 1\r\n", "{}");
            return send(stream, "200 OK", "", "[{\"number\":7,\"title\":\"T\",\"body\":\"B\",\"user\":{\"login\":\"u1\"},\"created_at\":\"2024-01-01T00:00:00Z\",\"state\":\"open\",\"labels\":[{\"name\":\"bug\"}],\"comments\":2},{\"number\":8,\"title\":\"P\",\"body\":null,\"user\":null,\"pull_request\":{},\"comments\":0}]");
        }
        send(stream, "404 Not Found", "", "{}");
    }
    fn send(stream: *net.Stream, status: []const u8, more: []const u8, body: []const u8) void {
        var out: [4096]u8 = undefined;
        stream.writeAll(std.fmt.bufPrint(&out, "HTTP/1.1 {s}\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ status, more, body.len, body }) catch unreachable) catch {};
    }
};

const S = struct {
    var server: Server = .{};
    var mem: sources.Storage(.{ .window = 1 << 16, .cell = 1 << 16, .pages = 0, .file = 1 << 20, .scratch = 1024, .text = 1024, .blocks = 16, .doc_pages = 4, .chunks = 16, .pdf_objects = 16, .pdf_bytes = 1024 }) = undefined;
    var s: sources.Source = undefined;
    var from: recipe.Storage(4, 1 << 14, 0) = undefined;
    var r: recipe.Recipe = undefined;
    var cancel: net.Cancel = .{};
    var out: [1 << 16]u8 = undefined;
};

test "net: a dataset on the Hub in two files" {
    try S.server.start();
    defer S.server.finish();
    var url: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{S.server.listener.port});
    S.r.init(S.from.memory());
    const i = try S.r.add(.source_hub, 0, 0);
    try S.r.set(i, "dataset", "\"o/d\"");
    S.s = .{ .mem = S.mem.memory() };
    S.s.open(&S.r, .{ .folder = "", .cancel = &S.cancel, .hub = base, .token = "tok" }) catch |err| {
        std.debug.print("{s}\n", .{S.s.note()});
        return err;
    };
    const f = S.s.feed();
    try testing.expectEqual(@as(u64, 6), f.total);
    for ([_]u64{ 4, 0, 5, 2 }, [_][]const u8{ "b", "a", "c", "c" }) |at, want| try testing.expect(rows.get(try f.read(f.ctx, at, &S.out), "q").is(want));
    try testing.expect(S.server.token_seen);
    try S.r.set(i, "split", "\"test\"");
    try testing.expectError(error.Failed, S.s.open(&S.r, .{ .folder = "", .cancel = &S.cancel, .hub = base }));
    try testing.expect(std.mem.find(u8, S.s.note(), "\"test\"") != null);
}

test "net: issues, pull requests and their comments, with a wait at the limit" {
    try S.server.start();
    defer S.server.finish();
    var url: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{S.server.listener.port});
    var b: [sys.path_max]u8 = undefined;
    var d: [sys.path_max]u8 = undefined;
    const folder = try std.fmt.bufPrint(&d, "{s}\\recipe-net-{x}", .{ sys.env("STUDIO_TOOLS_TMP", &b) orelse try sys.tempDir(&b), sys.randomU64() });
    defer {
        S.s.close();
        sys.removeFile(sys.join(&b, folder, "source.jsonl") catch unreachable) catch {};
        sys.removeEmptyDir(folder) catch {};
    }
    S.r.init(S.from.memory());
    const i = try S.r.add(.source_github, 0, 0);
    try S.r.set(i, "repositories", "[\"https://github.com/o/r\"]");
    try S.r.set(i, "comment_limit", "1");
    S.s = .{ .mem = S.mem.memory() };
    const t0 = sys.monotonicMs();
    S.s.open(&S.r, .{ .folder = folder, .cancel = &S.cancel, .github = base }) catch |err| {
        std.debug.print("{s}\n", .{S.s.note()});
        return err;
    };
    try testing.expect(sys.monotonicMs() - t0 >= 1000);
    const f = S.s.feed();
    try testing.expectEqual(@as(u64, 2), f.total);
    const x = try f.read(f.ctx, 0, &S.out);
    try testing.expect(rows.get(x, "kind").is("issue") and rows.get(x, "number").int(u8) == 7);
    try testing.expectEqualStrings("[{\"author\":\"u2\",\"text\":\"me \\\"too\\\"\"}]", rows.get(x, "comments").raw);
    try testing.expect(rows.get(try f.read(f.ctx, 1, &S.out), "kind").is("pull"));
    try S.r.set(i, "commits", "true");
    S.s.close();
    try testing.expectError(error.Failed, S.s.open(&S.r, .{ .folder = folder, .cancel = &S.cancel, .github = base }));
    try testing.expect(std.mem.find(u8, S.s.note(), "no repository") != null);
}
