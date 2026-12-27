//! The WebSocket of a page (RFC 6455, the client's side), for one thread that
//! does nothing else. The address is checked as web.sig does, TLS 1.3 and 1.2.
//! Nothing here trusts the other side. No heap.
//!
//! src/net/websocket.sig is for programs that talk to servers of their choice:
//! it waits in its reads, so that nothing can be sent meanwhile, and its masks
//! can be foreseen, which a browser must not allow (RFC 6455, 10.3).
const std = @import("std");
const services = @import("studio_services");
const http = @import("zpm_http");
const tlsc = @import("tls_client");
const web = @import("web.sig");
const web_load = @import("web_load.sig");
const net = services.net_socket;
const http_stream = services.http_stream;
const sys = services.sys;
const text = services.text;
const Sha1 = std.crypto.hash.Sha1;

/// No message from outside is longer.
pub const max_message = 32 << 20;
/// How long the other side may take to say that it closes too, and to take
/// something that was sent.
const patience_ms = 10_000;
const stall_ms = 30_000;

pub const Ask = struct {
    /// With http: for ws:, https: for wss:.
    url: []const u8,
    /// "a, b", or nothing.
    protocols: []const u8 = "",
    agent: []const u8 = http_stream.default_user_agent,
    /// Lines of the request, sent as they are: the origin.
    own: []const u8 = "",
    jar: ?web_load.Jar = null,
    /// Tests: the stand-in for https sites speaks no TLS.
    plain: bool = false,
};
pub const Out = union(enum) {
    text: []const u8,
    binary: []const u8,
    /// `code` 0: none.
    close: struct { code: u16, reason: []const u8 },
};
/// Whoever has the socket. All of it is called on the thread of `run`.
pub const Side = struct {
    ctx: *anyopaque,
    /// Open. Rings when `next` has something, or it was cancelled.
    bell: *net.Bell,
    opened: *const fn (ctx: *anyopaque, protocol: []const u8) void,
    /// Room for so many bytes of a message; what is in it stays. Null: none.
    room: *const fn (ctx: *anyopaque, n: usize) ?[]u8,
    /// A whole message, in that room. It may wait.
    message: *const fn (ctx: *anyopaque, is_text: bool, bytes: []const u8) void,
    /// What is to be sent; good until the next call.
    next: *const fn (ctx: *anyopaque) ?Out,
    sent: *const fn (ctx: *anyopaque, bytes: usize) void,
};
/// Good until the next `run`.
pub const End = struct {
    code: u16,
    reason: []const u8 = "",
    /// Both sides said that they close.
    clean: bool = false,
    /// In words, when it failed.
    why: []const u8 = "",
};

/// About 200 KB, pinned.
pub const Socket = struct {
    line: web.Line = .{},
    side: Side = undefined,
    in: [16 << 10]u8 = undefined,
    out: [16 << 10]u8 = undefined,
    /// A record of TLS is read as a whole: only between two of them can be
    /// said that nothing is there. How much is left of this one.
    record: [5]u8 = undefined,
    record_n: usize = 0,
    record_left: usize = 0,
    /// While it opens it waits; then it never does between records.
    waits: bool = true,
    empty: bool = false,

    // The frame that comes in.
    head: [10]u8 = undefined,
    head_n: usize = 0,
    in_frame: bool = false,
    last: bool = false,
    op: u4 = 0,
    left: u64 = 0,
    word: [125]u8 = undefined,
    word_n: usize = 0,
    /// The message it belongs to; 0: none has begun.
    kind: u4 = 0,
    size: usize = 0,
    /// A pong that is owed.
    pong: ?u8 = null,
    pong_word: [125]u8 = undefined,

    /// In the middle of a frame of ours: no other may begin.
    middle: bool = false,
    /// Until when the other side has to have closed too.
    closing: ?u64 = null,
    patience: u32 = patience_ms,
    /// More was read than could be looked at in one go.
    more: bool = false,
    protocol: [200]u8 = undefined,
    protocol_n: usize = 0,
    reason: [125]u8 = undefined,
    said: [160]u8 = undefined,
    why: []const u8 = "",

    /// Opens it, and carries messages until it ends.
    pub fn run(s: *Socket, a: Ask, o: web.Options, side: Side) End {
        defer s.line.close();
        s.fresh(side);
        const after = s.open(a, o) catch |err| {
            if (o.cancel) |c| if (c.requested()) return .{ .code = 1006 };
            return .{ .code = 1006, .why = if (s.why.len > 0) s.why else if (err == error.CertificateInvalid) http_stream.certificateText(s.line.trouble, s.said[0..96]) else web_load.explain(err) };
        };
        side.opened(side.ctx, s.protocol[0..s.protocol_n]);
        s.line.stream.deadline_ms = 0;
        s.line.stream.idle_ms = stall_ms;
        s.waits = false;
        // Messages may have come right behind the answer.
        if (s.take(after)) |e| return e;
        return s.talk();
    }
    fn fresh(s: *Socket, side: Side) void {
        s.side = side;
        s.record_n = 0;
        s.record_left = 0;
        s.waits = true;
        s.empty = false;
        s.head_n = 0;
        s.in_frame = false;
        s.kind = 0;
        s.size = 0;
        s.pong = null;
        s.middle = false;
        s.closing = null;
        s.more = false;
        s.protocol_n = 0;
        s.why = "";
    }

    /// The bytes that came behind the answer.
    fn open(s: *Socket, a: Ask, o: web.Options) web_load.Error![]const u8 {
        const l = &s.line;
        const until = sys.monotonicMs() + o.total_ms;
        l.stream.cancel = o.cancel;
        l.stream.idle_ms = o.total_ms;
        l.stream.deadline_ms = until;
        var host: [http_stream.url_max]u8 = undefined;
        const url = http_stream.parseUrl(a.url, &host) catch return error.BadUrl;
        if (web_load.badPort(url.port)) return error.BadUrl;
        // (they go into the request as they are)
        for (a.protocols) |c| if (c < ' ' or c >= 0x7F) return error.BadHeader;
        var at = url;
        if (a.plain) at.scheme = .http;
        try l.open(at, o, until);
        if (l.secure) l.conn.transport = .{ .ctx = s, .readFn = tlsRead, .writeFn = tlsWrite };

        var nonce: [16]u8 = undefined;
        sys.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        var w: std.Io.Writer = .fixed(&l.request);
        s.request(&w, a, url, &key) catch return error.TooBig;
        try l.write(w.buffered());

        var n: usize = 0;
        const end = while (true) {
            if (http.response.headerEnd(l.head[0..n])) |end| break end;
            if (n == l.head.len) return error.TooBig;
            const k = (s.read(l.head[n..]) catch return s.failure(o)) orelse 0;
            if (k == 0) return s.failure(o);
            n += k;
        };
        var r: http.Response = .{};
        http.response.parseHead(l.head[0..end], &r) catch return error.BadResponse;
        if (a.jar) |j| {
            var i: usize = 0;
            while (r.headers.getNth("set-cookie", i)) |v| : (i += 1) j.put(j.ctx, url, v);
        }
        if (r.status != 101) {
            s.why = std.fmt.bufPrint(&s.said, "The site takes no WebSocket here (it answered with {d}).", .{r.status}) catch "";
            return error.BadResponse;
        }
        s.why = "The site's answer is not that of a WebSocket.";
        if (!text.eqlFold(r.header("upgrade") orelse "", "websocket") or !has(r.header("connection") orelse "", "upgrade")) return error.BadResponse;
        var hash: [Sha1.digest_length]u8 = undefined;
        var h = Sha1.init(.{});
        h.update(&key);
        h.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        h.final(&hash);
        var want: [28]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&want, &hash);
        if (!std.mem.eql(u8, r.header("sec-websocket-accept") orelse "", &want)) return error.BadResponse;
        s.why = "The site uses an extension that nobody asked for.";
        if ((r.header("sec-websocket-extensions") orelse @as([]const u8, "")).len > 0) return error.BadResponse;
        s.why = "The site speaks none of the protocols that the page asked for.";
        const spoken = r.header("sec-websocket-protocol") orelse "";
        if (spoken.len > s.protocol.len or (a.protocols.len > 0) != (spoken.len > 0)) return error.BadResponse;
        if (spoken.len > 0) {
            var it = std.mem.splitScalar(u8, a.protocols, ',');
            while (it.next()) |x| {
                if (std.mem.eql(u8, std.mem.trim(u8, x, " "), spoken)) break;
            } else return error.BadResponse;
            @memcpy(s.protocol[0..spoken.len], spoken);
            s.protocol_n = spoken.len;
        }
        s.why = "";
        return l.head[end..n];
    }
    fn request(_: *Socket, w: *std.Io.Writer, a: Ask, url: http_stream.Url, key: *const [24]u8) !void {
        const six = std.mem.findScalar(u8, url.host, ':') != null;
        try w.print("GET {s} HTTP/1.1\r\nHost: {s}{s}{s}", .{ url.path_query, if (six) "[" else "", url.host, if (six) "]" else "" });
        if (url.port != @as(u16, if (url.scheme == .https) 443 else 80)) try w.print(":{d}", .{url.port});
        try w.print("\r\nUser-Agent: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nCache-Control: no-cache\r\nPragma: no-cache\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n{s}", .{ a.agent, key, a.own });
        if (a.protocols.len > 0) try w.print("Sec-WebSocket-Protocol: {s}\r\n", .{a.protocols});
        if (a.jar) |j| {
            var b: [8 << 10]u8 = undefined;
            const c = j.get(j.ctx, url, &b);
            if (c.len > 0) try w.print("Cookie: {s}\r\n", .{c});
        }
        try w.writeAll("\r\n");
    }
    fn failure(s: *Socket, o: web.Options) web_load.Error {
        if (o.cancel) |c| if (c.requested()) return error.Cancelled;
        if (s.line.stream.failure) |f| if (f == error.Timeout) return error.Timeout;
        return error.Truncated;
    }

    fn talk(s: *Socket) End {
        while (true) {
            if (s.gone()) |e| return e;
            if (s.hear()) |e| return e;
            if (s.pong) |n| {
                s.pong = null;
                const word = s.pong_word;
                if (s.say(10, word[0..n])) |e| return e;
            }
            var idle = !s.more;
            if (s.closing) |t| {
                if (sys.monotonicMs() >= t) return .{ .code = 1006, .why = "The other side did not say that it closes too." };
            } else if (s.side.next(s.side.ctx)) |x| {
                idle = false;
                switch (x) {
                    .text => |b| if (s.say(1, b)) |e| return e else s.side.sent(s.side.ctx, b.len),
                    .binary => |b| if (s.say(2, b)) |e| return e else s.side.sent(s.side.ctx, b.len),
                    .close => |c| {
                        var b: [125]u8 = undefined;
                        std.mem.writeInt(u16, b[0..2], c.code, .big);
                        const reason = text.utf8Prefix(c.reason, 123);
                        @memcpy(b[2..][0..reason.len], reason);
                        s.closing = sys.monotonicMs() + s.patience;
                        if (s.say(8, if (c.code == 0) "" else b[0 .. 2 + reason.len])) |e| return e;
                    },
                }
            }
            if (idle) _ = s.side.bell.wait(&s.line.stream, false, if (s.closing != null) 100 else 1000);
        }
    }
    fn gone(s: *Socket) ?End {
        return if (s.line.stream.cancelled()) .{ .code = 1006 } else null;
    }
    fn broke(s: *Socket) End {
        return .{ .code = 1006, .why = if (s.line.stream.cancelled()) "" else "The connection broke off." };
    }

    /// Reads what is there, and only that.
    fn hear(s: *Socket) ?End {
        s.more = false;
        for (0..16) |_| {
            const n = (s.read(&s.in) catch return s.broke()) orelse return null;
            if (n == 0) return s.broke();
            if (s.take(s.in[0..n])) |e| return e;
        }
        s.more = true;
        return null;
    }
    /// 0: it has ended. Null: nothing is there now.
    fn read(s: *Socket, out: []u8) error{Broken}!?usize {
        const l = &s.line;
        if (!l.secure) {
            if (!s.waits) return l.stream.readNow(out) catch return error.Broken;
            return l.stream.read(out) catch return error.Broken;
        }
        while (true) {
            s.empty = false;
            const n = l.conn.read(out) catch |err| {
                if (err == error.Closed) return 0;
                if (s.empty) return null;
                return error.Broken;
            };
            // (a record may be empty)
            if (n > 0) return n;
        }
    }
    fn tlsRead(ctx: *anyopaque, out: []u8) tlsc.tls.Error!usize {
        const s: *Socket = @ptrCast(@alignCast(ctx));
        const stream = &s.line.stream;
        if (!s.waits and s.record_n == 0 and s.record_left == 0 and !stream.readable()) {
            s.empty = true;
            return error.Io;
        }
        const want = @min(out.len, if (s.record_left > 0) s.record_left else s.record.len - s.record_n);
        const n = stream.read(out[0..want]) catch return error.Io;
        if (s.record_left > 0) {
            s.record_left -= n;
        } else {
            @memcpy(s.record[s.record_n..][0..n], out[0..n]);
            s.record_n += n;
            if (s.record_n == s.record.len) {
                s.record_left = std.mem.readInt(u16, s.record[3..5], .big);
                s.record_n = 0;
            }
        }
        return n;
    }
    fn tlsWrite(ctx: *anyopaque, bytes: []const u8) tlsc.tls.Error!void {
        const s: *Socket = @ptrCast(@alignCast(ctx));
        s.line.stream.writeAll(bytes) catch return error.Io;
    }

    /// Bytes from the other side, cut anywhere.
    fn take(s: *Socket, bytes: []const u8) ?End {
        var b = bytes;
        while (b.len > 0) {
            if (!s.in_frame) {
                s.head[s.head_n] = b[0];
                s.head_n += 1;
                b = b[1..];
                if (s.head_n < 2) continue;
                const need: usize = switch (s.head[1] & 127) {
                    126 => 4,
                    127 => 10,
                    else => 2,
                };
                if (s.head_n < need) continue;
                if (s.begin()) |e| return e;
            }
            const k: usize = @intCast(@min(b.len, s.left));
            if (k > 0) {
                if (s.op >= 8) {
                    @memcpy(s.word[s.word_n..][0..k], b[0..k]);
                    s.word_n += k;
                } else {
                    const to = s.side.room(s.side.ctx, s.size + k) orelse return s.fail(1009, "A message is too large.");
                    @memcpy(to[s.size..][0..k], b[0..k]);
                    s.size += k;
                }
                s.left -= k;
                b = b[k..];
            }
            if (s.left > 0) continue;
            s.in_frame = false;
            s.head_n = 0;
            if (s.finish()) |e| return e;
        }
        return null;
    }
    /// The head of a frame is there.
    fn begin(s: *Socket) ?End {
        const h = &s.head;
        s.last = h[0] & 0x80 != 0;
        s.op = @truncate(h[0]);
        s.left = switch (h[1] & 127) {
            126 => std.mem.readInt(u16, h[2..4], .big),
            127 => std.mem.readInt(u64, h[2..10], .big),
            else => |n| n,
        };
        if (h[0] & 0x70 != 0) return s.fail(1002, "The site uses an extension that nobody asked for.");
        if (h[1] & 0x80 != 0) return s.fail(1002, "The site sent a masked frame.");
        switch (s.op) {
            0 => if (s.kind == 0) return s.fail(1002, "The site went on with a message that had not begun."),
            1, 2 => {
                if (s.kind != 0) return s.fail(1002, "The site began a message inside of another one.");
                s.kind = s.op;
                s.size = 0;
            },
            8, 9, 10 => {
                if (!s.last or s.left > 125) return s.fail(1002, "The site sent a control frame that is too long.");
                s.word_n = 0;
            },
            else => return s.fail(1002, "The site sent a frame of an unknown kind."),
        }
        if (s.op < 8 and s.left > max_message - s.size) return s.fail(1009, "A message is longer than 32 MB.");
        s.in_frame = true;
        return null;
    }
    /// A frame is whole.
    fn finish(s: *Socket) ?End {
        const word = s.word[0..s.word_n];
        switch (s.op) {
            8 => {
                if (word.len == 1) return s.fail(1002, "The site closed with half a number.");
                const code: u16 = if (word.len == 0) 1005 else std.mem.readInt(u16, word[0..2], .big);
                if (word.len > 0 and !sendable(code)) return s.fail(1002, "The site closed with a number that means nothing.");
                const reason = if (word.len > 2) word[2..] else "";
                if (!std.unicode.utf8ValidateSlice(reason)) return s.fail(1007, "The site closed with a text that is not UTF-8.");
                @memcpy(s.reason[0..reason.len], reason);
                if (s.closing == null and !s.middle) _ = s.say(8, word);
                return .{ .code = code, .reason = s.reason[0..reason.len], .clean = true };
            },
            // (only the newest has to be answered)
            9 => {
                @memcpy(s.pong_word[0..word.len], word);
                s.pong = @intCast(word.len);
            },
            10 => {},
            else => if (s.last) {
                const all: []const u8 = if (s.size == 0) "" else (s.side.room(s.side.ctx, s.size) orelse return s.fail(1009, "A message is too large."))[0..s.size];
                if (s.kind == 1 and !std.unicode.utf8ValidateSlice(all)) return s.fail(1007, "The site sent a text that is not UTF-8.");
                s.side.message(s.side.ctx, s.kind == 1, all);
                s.kind = 0;
                s.size = 0;
            },
        }
        return null;
    }
    /// What a frame may close with.
    fn sendable(code: u16) bool {
        return (code >= 1000 and code <= 1014 and code != 1004 and code != 1005 and code != 1006) or (code >= 3000 and code < 5000);
    }
    /// The other side does not keep to the rules: it is told, and that is all.
    fn fail(s: *Socket, code: u16, why: []const u8) End {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, code, .big);
        if (!s.middle and s.closing == null) _ = s.say(8, &b);
        return .{ .code = 1006, .why = why };
    }

    /// Sends one frame, and reads while the other side does not take it: two
    /// that both only send would wait for each other for ever.
    fn say(s: *Socket, op: u8, bytes: []const u8) ?End {
        s.middle = true;
        defer s.middle = false;
        var key: [4]u8 = undefined;
        sys.random(&key);
        s.out[0] = 0x80 | op;
        var n: usize = 2;
        if (bytes.len < 126) {
            s.out[1] = 0x80 | @as(u8, @intCast(bytes.len));
        } else if (bytes.len < 1 << 16) {
            s.out[1] = 0x80 | 126;
            std.mem.writeInt(u16, s.out[2..4], @intCast(bytes.len), .big);
            n = 4;
        } else {
            s.out[1] = 0x80 | 127;
            std.mem.writeInt(u64, s.out[2..10], bytes.len, .big);
            n = 10;
        }
        s.out[n..][0..4].* = key;
        n += 4;
        var at: usize = 0;
        while (true) {
            const k = @min(bytes.len - at, s.out.len - n);
            for (s.out[n..][0..k], bytes[at..][0..k], at..) |*to, c, i| to.* = c ^ key[i & 3];
            const until = sys.monotonicMs() + stall_ms;
            while (true) {
                if (s.gone()) |e| return e;
                const ready = s.side.bell.wait(&s.line.stream, true, 1000);
                if (ready.write) break;
                if (ready.read) if (s.hear()) |e| return e;
                if (sys.monotonicMs() >= until) return .{ .code = 1006, .why = "The other side takes nothing any more." };
            }
            s.line.write(s.out[0 .. n + k]) catch return s.broke();
            at += k;
            n = 0;
            if (at == bytes.len) return null;
        }
    }
};
/// "keep-alive, Upgrade" has "upgrade".
fn has(list: []const u8, word: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |x| if (text.eqlFold(std.mem.trim(u8, x, " \t"), word)) return true;
    return false;
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const support = @import("test_support.sig");
const nap = @import("child.sig").sleepMs;

/// Keeps what comes, and sends what it was given.
const Keeper = struct {
    bell: net.Bell = .{},
    sends: []const Out = &.{},
    at: usize = 0,
    /// It closes when so many messages came.
    enough: usize = 100,
    b: [200_000]u8 = undefined,
    msg: [100_000]u8 = undefined,
    log: [4000]u8 = undefined,
    log_n: usize = 0,
    messages: usize = 0,
    out: u64 = 0,

    fn side(k: *Keeper) Side {
        return .{ .ctx = k, .bell = &k.bell, .opened = opened, .room = room, .message = message, .next = next, .sent = sent };
    }
    fn of(ctx: *anyopaque) *Keeper {
        return @ptrCast(@alignCast(ctx));
    }
    fn note(k: *Keeper, comptime f: []const u8, args: anytype) void {
        k.log_n += (std.fmt.bufPrint(k.log[k.log_n..], f, args) catch return).len;
    }
    fn opened(ctx: *anyopaque, protocol: []const u8) void {
        of(ctx).note("open {s};", .{protocol});
    }
    fn room(ctx: *anyopaque, n: usize) ?[]u8 {
        const k = of(ctx);
        return if (n > k.msg.len) null else k.msg[0..n];
    }
    fn message(ctx: *anyopaque, is_text: bool, bytes: []const u8) void {
        const k = of(ctx);
        k.messages += 1;
        if (bytes.len < 40) k.note("{s} {s};", .{ if (is_text) "text" else "bytes", bytes }) else k.note("{d} {d};", .{ bytes.len, bytes[bytes.len - 1] });
    }
    fn next(ctx: *anyopaque) ?Out {
        const k = of(ctx);
        if (k.at < k.sends.len) {
            k.at += 1;
            return k.sends[k.at - 1];
        }
        if (k.messages < k.enough) return null;
        k.enough = 1000;
        return .{ .close = .{ .code = 3000, .reason = "done" } };
    }
    fn sent(ctx: *anyopaque, n: usize) void {
        of(ctx).out += n;
    }
    fn told(k: *const Keeper) []const u8 {
        return k.log[0..k.log_n];
    }
};

test "web socket: frames cut anywhere, and those that break the rules" {
    const S = struct {
        var s: Socket = .{};
        var k: Keeper = .{};
        /// Nothing is sent: it stands in the middle of a frame of its own.
        fn feed(bytes: []const u8, step: usize) ?End {
            k = .{};
            s.fresh(k.side());
            s.middle = true;
            var i: usize = 0;
            while (i < bytes.len) : (i += step) if (s.take(bytes[i..@min(bytes.len, i + step)])) |e| return e;
            return null;
        }
        fn wrong(bytes: []const u8, why: []const u8) !void {
            for ([_]usize{ 1, 1000 }) |step| {
                const e = feed(bytes, step) orelse return error.TestUnexpectedResult;
                errdefer std.debug.print("{s}\n", .{e.why});
                try testing.expect(e.code == 1006 and !e.clean and std.mem.find(u8, e.why, why) != null);
            }
        }
    };
    // A message in three frames with a ping between them, an empty one, one
    // with a long length, and the end.
    const good = "\x01\x03p\xc3\xa4\x89\x01?\x00\x00\x80\x02rs" ++ "\x82\x00" ++ "\x81\x7e\x00\x02hi" ++ "\x88\x06\x0b\xb8done";
    for ([_]usize{ 1, 2, 3, 1000 }) |step| {
        const e = S.feed(good, step).?;
        try testing.expectEqualStrings("text p\u{E4}rs;bytes ;text hi;", S.k.told());
        try testing.expect(e.code == 3000 and e.clean and e.why.len == 0 and S.s.pong.? == 1 and S.s.pong_word[0] == '?');
        try testing.expectEqualStrings("done", e.reason);
    }
    try testing.expect(S.feed("\x88\x00", 1).?.code == 1005);
    try testing.expect(S.feed("\x81\x05hel", 1) == null);
    try S.wrong("\xc1\x01a", "extension");
    try S.wrong("\x81\x81abcda", "masked");
    try S.wrong("\x83\x01a", "unknown");
    try S.wrong("\x80\x01a", "not begun");
    try S.wrong("\x01\x01a\x81\x01b", "inside");
    try S.wrong("\x09\x01a", "control");
    try S.wrong("\x89\x7e\x00\x80", "control");
    try S.wrong("\x88\x01a", "half");
    try S.wrong("\x88\x02\x03\xed", "means nothing"); // 1005
    try S.wrong("\x88\x03\x03\xe8\xff", "UTF-8");
    try S.wrong("\x81\x01\xff", "UTF-8");
    // Lengths that no memory has, also added to what is there already.
    try S.wrong("\x82\x7f\xff\xff\xff\xff\xff\xff\xff\xff", "longer than");
    try S.wrong("\x02\x01a\x80\x7f\xff\xff\xff\xff\xff\xff\xff\xff", "longer than");
    try S.wrong("\x82\x7f\x00\x00\x00\x00\x02\x00\x00\x01", "longer than");
}

fn accept(c: *support.Conn, extra: []const u8) void {
    var h = Sha1.init(.{});
    h.update(c.header("sec-websocket-key") orelse "");
    h.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var hash: [Sha1.digest_length]u8 = undefined;
    h.final(&hash);
    var b: [28]u8 = undefined;
    c.print("HTTP/1.1 101 Go\r\nUpgrade: WebSocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: {s}\r\n{s}\r\n", .{ std.base64.standard.Encoder.encode(&b, &hash), extra });
}
fn exactly(c: *support.Conn, out: []u8) bool {
    var n: usize = 0;
    while (n < out.len) {
        const k = c.stream.read(out[n..]) catch return false;
        if (k == 0) return false;
        n += k;
    }
    return true;
}
fn site(server: *support.Server, c: *support.Conn) void {
    if (c.is("GET /echo ")) {
        if (c.header("origin") == null or c.header("sec-websocket-extensions") != null) return c.reply("403 No", "text/plain", "no");
        accept(c, "Sec-WebSocket-Protocol: echo\r\n");
        while (true) {
            var h: [2]u8 = undefined;
            if (!exactly(c, &h) or h[1] & 0x80 == 0) return;
            var size: usize = h[1] & 127;
            var ext: [8]u8 = undefined;
            if (size == 126) {
                if (!exactly(c, ext[0..2])) return;
                size = std.mem.readInt(u16, ext[0..2], .big);
            } else if (size == 127) {
                if (!exactly(c, &ext)) return;
                size = @intCast(std.mem.readInt(u64, &ext, .big));
            }
            var key: [4]u8 = undefined;
            // (the room of the request is free now)
            if (!exactly(c, &key) or size > c.buf.len or !exactly(c, c.buf[0..size])) return;
            for (c.buf[0..size], 0..) |*x, i| x.* ^= key[i & 3];
            if (size < 126) c.send(&.{ h[0], @intCast(size) }) else {
                c.send(&.{ h[0], 126 });
                std.mem.writeInt(u16, ext[0..2], @intCast(size), .big);
                c.send(ext[0..2]);
            }
            c.send(c.buf[0..size]);
            if (h[0] & 15 == 8) return;
        }
    }
    if (c.is("GET /early ")) {
        accept(c, "");
        return c.send("\x81\x02hi\x88\x02\x03\xe8");
    }
    if (c.is("GET /liar ")) return c.send("HTTP/1.1 101 Go\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n");
    if (c.is("GET /other ")) return accept(c, "Sec-WebSocket-Protocol: other\r\n");
    if (c.is("GET /packed ")) return accept(c, "Sec-WebSocket-Extensions: permessage-deflate\r\n");
    if (c.is("GET /drop ")) return accept(c, "");
    if (c.is("GET /mute ")) {
        accept(c, "");
        while (!server.stop.requested() and !c.stream.peerGone()) {
            var b: [1000]u8 = undefined;
            _ = c.stream.readNow(&b) catch return;
            nap(5);
        }
        return;
    }
    if (c.is("GET /moved ")) return c.send("HTTP/1.1 302 Found\r\nLocation: http://192.168.1.1/\r\nContent-Length: 0\r\n\r\n");
    c.reply("404 No", "text/plain", "no");
}

test "web socket: a conversation, and servers that do not keep to the rules" {
    const S = struct {
        var server: support.Server = .{};
        var s: Socket = .{ .patience = 200 };
        var k: Keeper = .{};
        var cancel: net.Cancel = .{};
        var many: [60_000]u8 = @splat(7);

        fn resolve(_: *anyopaque, host: []const u8, out: []web.Address) web.Error![]const web.Address {
            out[0] = .{ .v4 = if (std.mem.startsWith(u8, host, "home.")) .{ 192, 168, 1, 1 } else .{ 93, 184, 215, 14 } };
            return out[0..1];
        }
        fn dial(_: *anyopaque, stream: *net.Stream, _: web.Address, _: u16, ms: u32) web.Error!void {
            stream.connect("127.0.0.1", server.listener.port, ms) catch return error.ConnectFailed;
        }
        fn go(url: []const u8, protocols: []const u8, sends: []const Out, enough: usize) End {
            const bell = k.bell;
            k = .{ .bell = bell, .sends = sends, .enough = enough };
            return s.run(.{ .url = url, .protocols = protocols, .own = "Origin: http://a.test\r\n", .plain = true }, .{ .network = .{ .ctx = &server, .resolve = resolve, .connect = dial }, .cancel = &cancel }, k.side());
        }
        fn later(_: ?*anyopaque) void {
            nap(100);
            cancel.request();
            k.bell.ring();
        }
    };
    try testing.expect(S.k.bell.open());
    defer S.k.bell.close();
    try S.server.start(site);
    defer S.server.finish();

    var e = S.go("https://a.test/echo", "other, echo", &.{ .{ .text = "p\u{E4}rs" }, .{ .binary = &S.many }, .{ .text = "" } }, 3);
    try testing.expectEqualStrings("open echo;text p\u{E4}rs;60000 7;text ;", S.k.told());
    try testing.expect(e.code == 3000 and e.clean and S.k.out == 60_005);
    try testing.expectEqualStrings("done", e.reason);
    // What comes right behind the answer
    e = S.go("http://a.test/early", "", &.{}, 100);
    try testing.expectEqualStrings("open ;text hi;", S.k.told());
    try testing.expect(e.code == 1000 and e.clean);

    const bad = [_][3][]const u8{
        .{ "http://a.test/liar", "", "not that of a WebSocket" },
        .{ "http://a.test/other", "echo", "none of the protocols" },
        .{ "http://a.test/other", "", "none of the protocols" },
        .{ "http://a.test/drop", "echo", "none of the protocols" },
        .{ "http://a.test/packed", "", "extension" },
        .{ "http://a.test/none", "", "404" },
        // (nobody goes on to somewhere else)
        .{ "http://a.test/moved", "", "302" },
        .{ "http://home.test/echo", "echo", "private network" },
        .{ "http://a.test:25/echo", "echo", "address" },
        .{ "http://a.test/echo", "echo\r\nX: y", "header" },
    };
    for (bad) |x| {
        e = S.go(x[0], x[1], &.{}, 100);
        errdefer std.debug.print("{s}: {s}\n", .{ x[0], e.why });
        try testing.expect(e.code == 1006 and !e.clean and S.k.log_n == 0 and std.mem.find(u8, e.why, x[2]) != null);
    }
    e = S.go("http://a.test/drop", "", &.{}, 100);
    try testing.expect(e.code == 1006 and !e.clean and std.mem.find(u8, e.why, "broke off") != null);
    // One that never says that it closes; and one that the page leaves.
    e = S.go("http://a.test/mute", "", &.{.{ .close = .{ .code = 1000, .reason = "" } }}, 100);
    try testing.expect(e.code == 1006 and !e.clean and std.mem.find(u8, e.why, "closes too") != null);
    var t: @import("worker_thread").Thread = .{};
    try t.start(S.later, null);
    const began = sys.monotonicMs();
    e = S.go("http://a.test/mute", "", &.{}, 100);
    t.join() catch {};
    try testing.expect(e.code == 1006 and e.why.len == 0 and sys.monotonicMs() - began < 900);
}
