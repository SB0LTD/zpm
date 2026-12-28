//! What a page of a browser or a preview asks for: any method, any kind of
//! answer, redirects followed, each hop checked as web.sig does (its header
//! says why). Packed answers are unpacked. For one thread at a time; the
//! caller gives the rooms. `Stream` gives an answer on as it comes. No heap.
const std = @import("std");
const services = @import("studio_services");
const http = @import("zpm_http");
const inflate = @import("inflate");
const web = @import("web.sig");
const http_stream = services.http_stream;
const sys = services.sys;
const text = services.text;
const Url = http.url.Url;

pub const Error = web.Error || error{ BadMethod, BadHeader, Damaged, Truncated, Stopped, Elsewhere };
pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.BadMethod => "This way of asking is not supported.",
        error.BadHeader => "A header of the request is not allowed.",
        error.Damaged => "The answer is damaged.",
        error.Elsewhere => "It was sent on to another site, which had not agreed to it.",
        error.Truncated => "The connection ended before the answer was whole.",
        error.TooBig => "The answer is too big.",
        error.BadUrl => "This is not a usable web address.",
        error.BlockedSite => "This site is blocked.",
        error.PrivateAddress => "This address is on this computer or a private network. Pages only reach public sites.",
        else => web.explain(err),
    };
}

/// Cookies, kept by the caller. Called on the thread of `run`.
pub const Jar = struct {
    ctx: *anyopaque,
    /// "a=1; b=2" for this address, or nothing.
    get: *const fn (ctx: *anyopaque, url: Url, out: []u8) []const u8,
    /// The value of one Set-Cookie header.
    put: *const fn (ctx: *anyopaque, url: Url, line: []const u8) void,
};
pub const Ask = struct {
    method: []const u8 = "GET",
    url: []const u8,
    /// "Name: value" lines; those that are the caller's affair are left out.
    headers: []const u8 = "",
    body: []const u8 = "",
    agent: []const u8 = http_stream.default_user_agent,
    /// Sent as they are, after those of `headers`.
    own: []const u8 = "",
    /// Only for `Stream`: the origin of who asks ("https://a.test"), or
    /// "null". Another one than that is told it, as browsers do.
    from: []const u8 = "",
    /// Only for `Stream`: what it asks for needs the consent of another site,
    /// so it is not sent on to one.
    stay: bool = false,
    /// A packed answer is welcome.
    packs: bool = true,
    jar: ?Jar = null,
    /// Tests: the stand-in for https sites speaks no TLS.
    plain: bool = false,
};
pub const Got = struct {
    status: u16,
    /// Where it came from in the end, without a fragment.
    url: []const u8,
    /// "Name: value\r\n" lines, without those of the transport and cookies.
    headers: []const u8,
    body: []const u8,
};
pub const Rooms = struct {
    /// The answer as it comes, and unpacked.
    raw: []u8,
    /// Room of `n` bytes for the unpacked answer, or null.
    out: *const fn (ctx: *anyopaque, n: usize) ?[]u8,
    ctx: *anyopaque,
    /// `raw` is only an address so far: called before its first `n` bytes are
    /// used. False: there is no memory.
    grow: ?*const fn (ctx: *anyopaque, n: usize) bool = null,
};

/// Headers a page may not set, or that are of no use to it.
fn withheld(name: []const u8) bool {
    if (name.len >= 4 and text.eqlFold(name[0..4], "sec-")) return true;
    if (name.len >= 6 and text.eqlFold(name[0..6], "proxy-")) return true;
    for ([_][]const u8{ "host", "content-length", "transfer-encoding", "connection", "keep-alive", "te", "trailer", "upgrade", "expect", "cookie", "cookie2", "origin", "referer", "user-agent", "accept-encoding", "via", "date", "dnt" }) |x| if (text.eqlFold(name, x)) return true;
    return false;
}
/// Ports that speak something else than HTTP.
pub fn badPort(p: u16) bool {
    if (p == 80 or p == 443) return false;
    if (p < 1024) return true;
    for ([_]u16{ 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6379, 6566, 6665, 6666, 6667, 6668, 6669, 6679, 6697, 10080, 11211 }) |x| if (p == x) return true;
    return false;
}

pub const Load = struct {
    line: web.Line = .{},
    url: [http_stream.url_max]u8 = undefined,
    next: [http_stream.url_max]u8 = undefined,
    send: [24 << 10]u8 = undefined,
    heads: [64 << 10]u8 = undefined,
    unpack: inflate.Inflate = undefined,

    /// `explain`, and for a certificate what is wrong with it.
    pub fn explained(l: *const Load, err: anyerror, out: *[96]u8) []const u8 {
        return if (err == error.CertificateInvalid) http_stream.certificateText(l.line.trouble, out) else explain(err);
    }

    pub fn run(l: *Load, a: Ask, rooms: Rooms, o: web.Options) Error!Got {
        defer l.line.close();
        const until = sys.monotonicMs() + o.total_ms;
        l.line.grow = if (rooms.grow) |f| .{ .ctx = rooms.ctx, .f = f } else null;
        l.line.stream.cancel = o.cancel;
        l.line.stream.idle_ms = @min(o.total_ms, 20_000);
        l.line.stream.deadline_ms = until;
        var method = std.meta.stringToEnum(http.Method, a.method) orelse return error.BadMethod;
        var body = a.body;
        const first = a.url[0 .. std.mem.findScalar(u8, a.url, '#') orelse a.url.len];
        if (first.len > l.url.len) return error.BadUrl;
        @memcpy(l.url[0..first.len], first);
        var len = first.len;
        var hops: u8 = 0;
        while (true) {
            var host: [http_stream.url_max]u8 = undefined;
            const url = http_stream.parseUrl(l.url[0..len], &host) catch return error.BadUrl;
            if (badPort(url.port)) return error.BadUrl;
            var h: text.Builder = .{ .buf = &l.send };
            var home_host: [http_stream.url_max]u8 = undefined;
            const home = http_stream.parseUrl(first, &home_host) catch return error.BadUrl;
            headersOf(&h, a, url, body.len == 0 and a.body.len != 0, !http_stream.sameOrigin(home, url), "") catch return error.TooBig;
            if (body.len == 0 and (method == .POST or method == .PUT or method == .PATCH)) h.put("Content-Length: 0\r\n") catch return error.TooBig;
            const request: http.Request = .{ .url = "", .method = method, .headers = h.text(), .body = body, .user_agent = a.agent };
            var resp: http.Response = .{};
            var at = url;
            if (a.plain) at.scheme = .http;
            try l.line.exchange(at, &request, rooms.raw, &resp, o, until);
            if (a.jar) |j| {
                var i: usize = 0;
                while (resp.headers.getNth("set-cookie", i)) |v| : (i += 1) j.put(j.ctx, url, v);
            }
            if (http.redirect.isRedirect(resp.status)) if (resp.header("location")) |location| {
                if (hops == o.max_redirects) return error.TooManyRedirects;
                hops += 1;
                const target = location[0 .. std.mem.findScalar(u8, location, '#') orelse location.len];
                const next = http.redirect.resolveLocation(url, l.url[0..len], target, &l.next) catch return error.BadResponse;
                var next_host: [http_stream.url_max]u8 = undefined;
                const to = http_stream.parseUrl(next, &next_host) catch return error.BadUrl;
                if (http.redirect.insecureDowngrade(url.scheme, to.scheme)) return error.InsecureRedirect;
                const change = http.redirect.rewriteMethod(method, resp.status);
                method = change.method;
                if (change.drop_body) body = "";
                @memcpy(l.url[0..next.len], next);
                len = next.len;
                l.line.close();
                continue;
            };
            var w: std.Io.Writer = .fixed(&l.heads);
            for (resp.headers.items[0..resp.headers.len]) |p| {
                if (hidden(p.name)) continue;
                w.print("{s}: {s}\r\n", .{ p.name, p.value }) catch break;
            }
            const packing = resp.header("content-encoding") orelse "";
            const out = if (packing.len == 0 or text.eqlFold(packing, "identity") or resp.body.len == 0) resp.body else try l.unpacked(packing, resp.body, rooms);
            return .{ .status = resp.status, .url = l.url[0..len], .headers = w.buffered(), .body = out };
        }
    }
    fn hidden(name: []const u8) bool {
        for ([_][]const u8{ "set-cookie", "set-cookie2", "transfer-encoding", "content-encoding", "content-length", "connection", "keep-alive" }) |x| if (text.eqlFold(name, x)) return true;
        return false;
    }
    fn unpacked(l: *Load, how: []const u8, b: []const u8, rooms: Rooms) Error![]const u8 {
        const gzip = text.eqlFold(how, "gzip") or text.eqlFold(how, "x-gzip");
        if (!gzip and !text.eqlFold(how, "deflate")) return error.BadResponse;
        var in = b;
        // The size stands at the end of a gzip file; else a guess that grows.
        var want: usize = b.len * 6 + (64 << 10);
        if (gzip) {
            if (b.len < 18) return error.Damaged;
            in = b[gzipHead(b) orelse return error.Damaged ..];
            want = std.mem.readInt(u32, b[b.len - 4 ..][0..4], .little);
            // (deflate makes nothing more than 1032 times smaller)
            if (want > b.len * 1032) return error.Damaged;
        } else if (b.len > 2 and b[0] & 0x0F == 8 and std.mem.readInt(u16, b[0..2], .big) % 31 == 0) in = b[2..];
        while (true) {
            const out = rooms.out(rooms.ctx, want) orelse return error.TooBig;
            l.unpack = .init();
            const r = l.unpack.decompress(in, out[0..want]) catch |err| {
                if (err != error.OutputFull or gzip) return error.Damaged;
                want *= 4;
                continue;
            };
            return out[0..r.out_produced];
        }
    }
};
fn headersOf(h: *text.Builder, a: Ask, url: Url, body_gone: bool, moved: bool, origin: []const u8) !void {
    var accept = false;
    var it = std.mem.splitScalar(u8, a.headers, '\n');
    while (it.next()) |raw| {
        const one = std.mem.trim(u8, raw, " \r\t");
        const colon = std.mem.findScalar(u8, one, ':') orelse continue;
        const name = std.mem.trim(u8, one[0..colon], " ");
        if (name.len == 0 or withheld(name)) continue;
        if (body_gone and text.eqlFold(name, "content-type")) continue;
        // What was meant for one site is not for another.
        if (moved and text.eqlFold(name, "authorization")) continue;
        const ok = for (one) |c| {
            if (c < ' ' or c == 0x7F) break false;
        } else true;
        if (!ok) continue;
        if (text.eqlFold(name, "accept")) accept = true;
        try h.put(one);
        try h.put("\r\n");
    }
    if (!accept) try h.put("Accept: */*\r\n");
    try h.put(a.own);
    if (origin.len > 0) {
        try h.put("Origin: ");
        try h.put(origin);
        try h.put("\r\n");
    }
    try h.put(if (a.packs) "Accept-Encoding: gzip, deflate\r\n" else "Accept-Encoding: identity\r\n");
    if (a.jar) |j| {
        var b: [8 << 10]u8 = undefined;
        const c = j.get(j.ctx, url, &b);
        if (c.len > 0) {
            try h.put("Cookie: ");
            try h.put(c);
            try h.put("\r\n");
        }
    }
}
fn gzipHead(b: []const u8) ?usize {
    if (b[0] != 0x1F or b[1] != 0x8B or b[2] != 8) return null;
    const flags = b[3];
    var i: usize = 10;
    if (flags & 4 != 0) {
        if (b.len < i + 2) return null;
        i += 2 + std.mem.readInt(u16, b[i..][0..2], .little);
    }
    for ([_]u8{ 8, 16 }) |f| if (flags & f != 0) {
        if (i > b.len) return null;
        i = (std.mem.findScalarPos(u8, b, i, 0) orelse return null) + 1;
    };
    if (flags & 2 != 0) i += 2;
    return if (i + 8 <= b.len) i else null;
}

/// Where an answer goes that comes bit by bit. Called on the thread of `run`;
/// false ends it with error.Stopped.
pub const Flow = struct {
    ctx: *anyopaque,
    /// Once, before any bytes.
    head: *const fn (ctx: *anyopaque, h: Head) bool,
    data: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
};
/// Good during the call only.
pub const Head = struct {
    status: u16,
    /// Where it is in the end.
    url: []const u8,
    /// As in `Got`.
    headers: []const u8,
    /// The `Origin` that the site there was told; empty: it is the asker's own.
    origin: []const u8,
};

/// Like `Load`, but an answer is given on as it comes, for as long as it
/// takes. Silence ends it only until its head is there. About 450 KB, pinned.
pub const Stream = struct {
    ex: http_stream.Exchange = .{},
    url: [http_stream.url_max]u8 = undefined,
    url_n: usize = 0,
    next: [http_stream.url_max]u8 = undefined,
    send: [24 << 10]u8 = undefined,
    heads: [64 << 10]u8 = undefined,
    jar: ?Jar = null,
    options: web.Options = .{},
    until: u64 = 0,
    flow: Flow = undefined,
    /// Of the request that runs: its address, and the origin it told.
    place: Url = undefined,
    origin: []const u8 = "",
    /// Why a callback ended it.
    fault: ?Error = null,
    /// It goes on at `next`, so many letters.
    onward: ?usize = null,
    status: u16 = 0,
    how: enum { plain, gzip, deflate } = .plain,
    /// The head of a packed answer, until it is whole.
    first: [2 << 10]u8 = undefined,
    first_n: usize = 0,
    unpack: ?inflate.Flow = null,
    out: [32 << 10]u8 = undefined,

    pub fn explained(s: *const Stream, err: anyerror, out: *[96]u8) []const u8 {
        return if (err == error.CertificateInvalid) http_stream.certificateText(s.ex.trouble, out) else explain(err);
    }

    pub fn run(s: *Stream, a: Ask, o: web.Options, flow: Flow) Error!void {
        s.jar = a.jar;
        s.options = o;
        s.flow = flow;
        var method = std.meta.stringToEnum(http.Method, a.method) orelse return error.BadMethod;
        var body = a.body;
        const start = a.url[0 .. std.mem.findScalar(u8, a.url, '#') orelse a.url.len];
        if (start.len > s.url.len) return error.BadUrl;
        @memcpy(s.url[0..start.len], start);
        s.url_n = start.len;
        var home_host: [http_stream.url_max]u8 = undefined;
        const home = http_stream.parseUrl(start, &home_host) catch return error.BadUrl;
        // Sent from one foreign site to another, it no longer says whose it is.
        var tainted = false;
        var hops: u8 = 0;
        while (true) {
            var host: [http_stream.url_max]u8 = undefined;
            const url = http_stream.parseUrl(s.url[0..s.url_n], &host) catch return error.BadUrl;
            if (badPort(url.port)) return error.BadUrl;
            s.place = url;
            s.origin = if (a.from.len == 0 or (!tainted and isOf(url, a.from))) "" else if (tainted) "null" else a.from;
            s.fault = null;
            s.onward = null;
            s.how = .plain;
            s.first_n = 0;
            s.unpack = null;
            s.until = sys.monotonicMs() + o.total_ms;
            var h: text.Builder = .{ .buf = &s.send };
            headersOf(&h, a, url, body.len == 0 and a.body.len != 0, !http_stream.sameOrigin(home, url), if (s.origin.len > 0) s.origin else if (method != .GET and method != .HEAD) a.from else "") catch return error.TooBig;
            if (body.len == 0 and (method == .POST or method == .PUT or method == .PATCH)) h.put("Content-Length: 0\r\n") catch return error.TooBig;
            if (s.ex.run(.{
                .method = method,
                .url = s.url[0..s.url_n],
                .headers = h.text(),
                .vetted = true,
                .as_packed = true,
                .show_redirect = true,
                .allow_plain_http = true,
                .body = body,
                .user_agent = a.agent,
                .idle_ms = o.total_ms,
                .cancel = o.cancel,
                .roots_fn = o.roots_fn,
                .way = .{ .ctx = s, .connect = connect },
                .plain = a.plain,
            }, .{ .ctx = s, .on_head = onHead, .on_data = onData })) |_| {
                // (an answer without a body has nothing to unpack)
                if (s.how != .plain and (if (s.unpack) |*u| u.at != .end else s.first_n > 0)) return error.Damaged;
                return;
            } else |err| {
                const n = s.onward orelse return s.fault orelse meaning(err);
                if (hops == o.max_redirects) return error.TooManyRedirects;
                hops += 1;
                var next_host: [http_stream.url_max]u8 = undefined;
                const to = http_stream.parseUrl(s.next[0..n], &next_host) catch return error.BadUrl;
                if (http.redirect.insecureDowngrade(url.scheme, to.scheme)) return error.InsecureRedirect;
                if (!http_stream.sameOrigin(url, to)) {
                    if (a.stay) return error.Elsewhere;
                    if (s.origin.len > 0) tainted = true;
                }
                const change = http.redirect.rewriteMethod(method, s.status);
                method = change.method;
                if (change.drop_body) body = "";
                @memcpy(s.url[0..n], s.next[0..n]);
                s.url_n = n;
            }
        }
    }
    fn isOf(url: Url, origin: []const u8) bool {
        var host: [http_stream.url_max]u8 = undefined;
        return http_stream.sameOrigin(http_stream.parseUrl(origin, &host) catch return false, url);
    }
    fn meaning(err: http_stream.Error) Error {
        return switch (err) {
            error.Cancelled => error.Cancelled,
            error.Timeout => error.Timeout,
            error.DnsFailed => error.NoSuchHost,
            error.ConnectFailed => error.ConnectFailed,
            error.SendFailed, error.RecvFailed, error.Truncated => error.Truncated,
            error.InvalidUrl => error.BadUrl,
            error.InvalidHeader => error.BadHeader,
            error.TlsFailed => error.TlsFailed,
            error.CertificateInvalid => error.CertificateInvalid,
            error.HeadTooLarge, error.BodyTooLarge => error.TooBig,
            error.Stopped => error.Stopped,
            else => error.BadResponse,
        };
    }
    fn connect(ctx: *anyopaque, stream: *services.net_socket.Stream, url: Url) http_stream.Error!void {
        const s: *Stream = @ptrCast(@alignCast(ctx));
        // (until its head is there; a site could send that letter by letter)
        stream.deadline_ms = s.until;
        web.reach(stream, url, s.options, s.until) catch |err| {
            s.fault = err;
            return error.ConnectFailed;
        };
    }
    fn onHead(ctx: *anyopaque, r: *const http.Response) bool {
        const s: *Stream = @ptrCast(@alignCast(ctx));
        s.status = r.status;
        if (s.jar) |j| {
            var i: usize = 0;
            while (r.headers.getNth("set-cookie", i)) |v| : (i += 1) j.put(j.ctx, s.place, v);
        }
        if (http.redirect.isRedirect(r.status)) if (r.header("location")) |location| {
            const target = location[0 .. std.mem.findScalar(u8, location, '#') orelse location.len];
            const to = http.redirect.resolveLocation(s.place, s.url[0..s.url_n], target, &s.next) catch {
                s.fault = error.BadResponse;
                return false;
            };
            s.onward = to.len;
            return false;
        };
        var w: std.Io.Writer = .fixed(&s.heads);
        for (r.headers.items[0..r.headers.len]) |p| {
            if (Load.hidden(p.name)) continue;
            w.print("{s}: {s}\r\n", .{ p.name, p.value }) catch break;
        }
        const packing = r.header("content-encoding") orelse "";
        if (packing.len > 0 and !text.eqlFold(packing, "identity")) {
            if (text.eqlFold(packing, "gzip") or text.eqlFold(packing, "x-gzip")) {
                s.how = .gzip;
            } else if (text.eqlFold(packing, "deflate")) {
                s.how = .deflate;
            } else {
                s.fault = error.BadResponse;
                return false;
            }
        }
        // From here on it may be silent for as long as it likes.
        s.ex.stream.idle_ms = 0;
        s.ex.stream.deadline_ms = 0;
        return s.flow.head(s.flow.ctx, .{ .status = r.status, .url = s.url[0..s.url_n], .headers = w.buffered(), .origin = s.origin });
    }
    fn onData(ctx: *anyopaque, bytes: []const u8) bool {
        const s: *Stream = @ptrCast(@alignCast(ctx));
        if (s.how == .plain) return s.flow.data(s.flow.ctx, bytes);
        var rest = bytes;
        if (s.unpack == null) {
            const k = @min(rest.len, s.first.len - s.first_n);
            @memcpy(s.first[s.first_n..][0..k], rest[0..k]);
            s.first_n += k;
            rest = rest[k..];
            const b = s.first[0..s.first_n];
            const found = if (s.how == .gzip) gzipStart(b) else zlibStart(b);
            const skip = (found catch return s.damaged()) orelse return if (b.len == s.first.len) s.damaged() else true;
            s.unpack = .{};
            if (!s.give(b[skip..])) return false;
        }
        return s.give(rest);
    }
    fn give(s: *Stream, bytes: []const u8) bool {
        s.unpack.?.feed(bytes, &s.out, .{ .ctx = s.flow.ctx, .f = s.flow.data }) catch |err| {
            if (err != error.OutputFull) return s.damaged();
            s.fault = error.Stopped;
            return false;
        };
        return true;
    }
    fn damaged(s: *Stream) bool {
        s.fault = error.Damaged;
        return false;
    }
};
/// Where the packed bytes of a gzip file begin; null: its head is not whole.
fn gzipStart(b: []const u8) error{Damaged}!?usize {
    for ([_]u8{ 0x1F, 0x8B, 8 }, 0..) |c, i| if (i < b.len and b[i] != c) return error.Damaged;
    if (b.len < 10) return null;
    var i: usize = 10;
    if (b[3] & 4 != 0) {
        if (b.len < i + 2) return null;
        i += 2 + std.mem.readInt(u16, b[i..][0..2], .little);
    }
    for ([_]u8{ 8, 16 }) |f| if (b[3] & f != 0) {
        if (i > b.len) return null;
        i = (std.mem.findScalarPos(u8, b, i, 0) orelse return null) + 1;
    };
    if (b[3] & 2 != 0) i += 2;
    return if (i <= b.len) i else null;
}
/// "deflate" is mostly zlib, and from some servers without its two bytes.
fn zlibStart(b: []const u8) error{Damaged}!?usize {
    if (b.len < 2) return null;
    return if (b[0] & 0x0F == 8 and std.mem.readInt(u16, b[0..2], .big) % 31 == 0) 2 else 0;
}

test "loads: gzip heads and ports" {
    const t = std.testing;
    // "hello hello hello hello\n", with a name in the head.
    const packed_ = "\x1f\x8b\x08\x08\x00\x00\x00\x00\x02\x03a.txt\x00\xcb\x48\xcd\xc9\xc9\x57\xc8\x40\x27\xb9\x00\x00\x88\x59\x0b\x18\x00\x00\x00";
    const S = struct {
        var l: Load = .{};
        var room: [1 << 17]u8 = undefined;
        fn out(_: *anyopaque, n: usize) ?[]u8 {
            return if (n <= room.len) &room else null;
        }
    };
    var none: u8 = 0;
    const rooms: Rooms = .{ .raw = &.{}, .out = S.out, .ctx = &none };
    try t.expectEqualStrings("hello hello hello hello\n", try S.l.unpacked("gzip", packed_, rooms));
    try t.expectEqualStrings("hello hello hello hello\n", try S.l.unpacked("deflate", packed_[16 .. packed_.len - 8], rooms));
    try t.expectError(error.Damaged, S.l.unpacked("gzip", packed_[0..20], rooms));
    try t.expect(badPort(25) and badPort(6667) and !badPort(8080) and !badPort(443));
    try t.expect(withheld("Sec-Fetch-Mode") and withheld("COOKIE") and !withheld("X-Id"));
}

// ── Tests: a server that is every site ──────────────────────────────────────
const support = @import("test_support.sig");
const Site = struct {
    server: support.Server = .{},
    fn network(s: *Site) web.Network {
        return .{ .ctx = s, .resolve = resolve, .connect = dial };
    }
    fn resolve(_: *anyopaque, host: []const u8, out: []web.Address) web.Error![]const web.Address {
        out[0] = .{ .v4 = if (std.mem.startsWith(u8, host, "home.")) .{ 192, 168, 1, 1 } else .{ 93, 184, 215, 14 } };
        return out[0..1];
    }
    fn dial(ctx: *anyopaque, stream: *services.net_socket.Stream, _: web.Address, _: u16, ms: u32) web.Error!void {
        const s: *Site = @ptrCast(@alignCast(ctx));
        stream.connect("127.0.0.1", s.server.listener.port, ms) catch return error.ConnectFailed;
    }
};
const nap = @import("child.sig").sleepMs;
fn slow(server: *support.Server, c: *support.Conn) void {
    const begin = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nSet-Cookie: a=b\r\nTransfer-Encoding: chunked\r\n";
    if (c.is("GET /gzip ")) {
        c.send(begin ++ "Content-Encoding: gzip\r\n\r\n");
        c.send("1b\r\n\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x0a\x4a\x49\x2c\x49\xb4\x52\xc8\xcf\x4b\xe5\xe2\x02\x00\x00\x00\xff\xff\r\n");
        nap(60);
        return c.send("11\r\n\x4b\x01\x33\x4b\xca\xf3\xb9\xb8\x00\xa2\x0d\x4a\x3f\x16\x00\x00\x00\r\n0\r\n\r\n");
    }
    if (c.is("GET /cut ")) return c.send("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc");
    if (c.is("GET /home ")) return c.send("HTTP/1.1 302 Found\r\nLocation: http://home.test/\r\nContent-Length: 0\r\n\r\n");
    if (c.is("GET /away ")) return c.send("HTTP/1.1 302 Found\r\nLocation: http://b.test/there\r\nContent-Length: 0\r\n\r\n");
    if (c.is("GET /there ")) return c.send("HTTP/1.1 302 Found\r\nLocation: http://c.test/end\r\nContent-Length: 0\r\n\r\n");
    if (c.is("GET /ever ")) {
        c.send(begin ++ "\r\n");
        while (!server.stop.requested() and !c.stream.peerGone()) {
            c.send("1\r\nx\r\n");
            nap(5);
        }
        return;
    }
    var b: [200]u8 = undefined;
    c.reply("200 OK", "text/plain", std.fmt.bufPrint(&b, "{s} {s}", .{ c.header("origin") orelse "none", c.header("authorization") orelse "none" }) catch "?");
}

test "loads: an answer bit by bit" {
    const t = std.testing;
    const Heard = struct {
        b: [4096]u8 = undefined,
        n: usize = 0,
        times: usize = 0,
        first: u64 = 0,
        last: u64 = 0,
        most: usize = 4096,
        status: u16 = 0,
        origin: [40]u8 = undefined,
        origin_n: usize = 0,
        fn head(ctx: *anyopaque, h: Head) bool {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            g.status = h.status;
            @memcpy(g.origin[0..h.origin.len], h.origin);
            g.origin_n = h.origin.len;
            return (std.ascii.findIgnoreCase(h.headers, "set-cookie") == null and std.ascii.findIgnoreCase(h.headers, "content-type") != null) or h.headers.len == 0;
        }
        fn data(ctx: *anyopaque, bytes: []const u8) bool {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            g.last = sys.monotonicMs();
            if (g.times == 0) g.first = g.last;
            g.times += 1;
            if (g.n + bytes.len > g.most) return false;
            @memcpy(g.b[g.n..][0..bytes.len], bytes);
            g.n += bytes.len;
            return true;
        }
    };
    const S = struct {
        var site: Site = .{};
        var stream: Stream = .{};
        var got: Heard = .{};
        var stay = false;
        fn get(url: []const u8, o: web.Options) Error!void {
            got = .{ .most = got.most };
            var opts = o;
            opts.network = site.network();
            return stream.run(.{ .url = url, .from = "http://a.test", .stay = stay, .headers = "Authorization: x\n" }, opts, .{ .ctx = &got, .head = Heard.head, .data = Heard.data });
        }
    };
    try S.site.server.start(slow);
    defer S.site.server.finish();
    // Packed, with a pause: the first part is there before the second is sent.
    try S.get("http://a.test/gzip", .{});
    try t.expectEqualStrings("data: one\n\ndata: two\n\n", S.got.b[0..S.got.n]);
    try t.expect(S.got.times >= 2 and S.got.last - S.got.first >= 40 and S.got.origin_n == 0);
    // The own site is not told who asks, others are; after two of them nobody
    // knows. What was meant for one site is not for another.
    try S.get("http://a.test/x", .{});
    try t.expectEqualStrings("none x", S.got.b[0..S.got.n]);
    try S.get("http://b.test/x", .{});
    try t.expectEqualStrings("http://a.test x", S.got.b[0..S.got.n]);
    try t.expectEqualStrings("http://a.test", S.got.origin[0..S.got.origin_n]);
    try S.get("http://a.test/away", .{});
    try t.expectEqualStrings("null none", S.got.b[0..S.got.n]);
    try t.expectError(error.PrivateAddress, S.get("http://a.test/home", .{}));
    try t.expectError(error.PrivateAddress, S.get("http://a.test/home", .{ .private_host = "a.test" }));
    S.stay = true;
    try t.expectError(error.Elsewhere, S.get("http://a.test/away", .{}));
    S.stay = false;
    try t.expectError(error.TooManyRedirects, S.get("http://a.test/away", .{ .max_redirects = 1 }));
    try t.expectError(error.Truncated, S.get("http://a.test/cut", .{}));
    // One that never ends goes on until nobody wants more.
    S.got.most = 5;
    try t.expectError(error.Stopped, S.get("http://a.test/ever", .{}));
    try t.expectEqual(200, S.got.status);
}
