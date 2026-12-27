//! What a page of a browser or a preview asks for: any method, any kind of
//! answer, redirects followed, each hop checked as web.sig does (its header
//! says why). Packed answers are unpacked. For one thread at a time; the
//! caller gives the rooms. No heap.
const std = @import("std");
const services = @import("studio_services");
const http = @import("zpm_http");
const inflate = @import("inflate");
const web = @import("web.sig");
const http_stream = services.http_stream;
const sys = services.sys;
const text = services.text;
const Url = http.url.Url;

pub const Error = web.Error || error{ BadMethod, BadHeader, Damaged };
pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.BadMethod => "This way of asking is not supported.",
        error.BadHeader => "A header of the request is not allowed.",
        error.Damaged => "The answer is damaged.",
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
};

/// Headers a page may not set, or that are of no use to it.
fn withheld(name: []const u8) bool {
    if (name.len >= 4 and text.eqlFold(name[0..4], "sec-")) return true;
    if (name.len >= 6 and text.eqlFold(name[0..6], "proxy-")) return true;
    for ([_][]const u8{ "host", "content-length", "transfer-encoding", "connection", "keep-alive", "te", "trailer", "upgrade", "expect", "cookie", "cookie2", "origin", "referer", "user-agent", "accept-encoding", "via", "date", "dnt" }) |x| if (text.eqlFold(name, x)) return true;
    return false;
}
/// Ports that speak something else than HTTP.
fn badPort(p: u16) bool {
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
            l.headers(&h, a, url, body.len == 0 and a.body.len != 0, !http_stream.sameOrigin(home, url)) catch return error.TooBig;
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
    fn headers(_: *Load, h: *text.Builder, a: Ask, url: Url, body_gone: bool, moved: bool) !void {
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
        try h.put("Accept-Encoding: gzip, deflate\r\n");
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
