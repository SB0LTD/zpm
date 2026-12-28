//! HTTP(S) requests whose response body arrives in pieces, for downloads and
//! streamed model answers.
//!
//! Built on zpm_http's URL, request and response parsing and the TLS 1.3
//! client (1.2 for servers that know nothing newer); what is new here is that the body is never collected, the transfer
//! can be cancelled from another thread, and credentials are tied to the
//! origin they were given for: a redirect to any other scheme, host or port
//! loses the Authorization header for the rest of the exchange.
const std = @import("std");
const http = @import("zpm_http");
const tlsc = @import("tls_client");
const net = @import("net_socket.sig");
const sys = @import("sys.sig");
const text = @import("text.sig");

pub const Cancel = net.Cancel;
pub const Method = http.Method;
pub const Url = http.url.Url;
/// What `Sink.on_head` is given.
pub const Response = http.Response;

pub const Error = net.Error || error{
    InvalidUrl,
    /// Plain http to a host that is not this computer, or an https page that
    /// redirects to http.
    InsecureUrl,
    InvalidHeader,
    TlsFailed,
    CertificateInvalid,
    /// The connection ended before the promised end of the body.
    Truncated,
    BadResponse,
    UnsupportedEncoding,
    TooManyRedirects,
    HeadTooLarge,
    BodyTooLarge,
    /// A callback asked to end the transfer.
    Stopped,
};

pub const Range = struct {
    start: u64,
    /// Inclusive, as in the header.
    end: ?u64 = null,
};

/// A body that is read while it is sent. `read` gives the bytes from
/// `offset` on; null or 0 before the end of `len` breaks the transfer off.
pub const Source = struct {
    ctx: *anyopaque,
    len: u64,
    read: *const fn (ctx: *anyopaque, offset: u64, out: []u8) ?usize,
};

pub const Options = struct {
    method: Method = .GET,
    url: []const u8,
    /// Extra "Name: value\r\n" lines. They follow redirects, so credentials
    /// are refused here: use `bearer`.
    headers: []const u8 = "",
    /// Sent as "Authorization: Bearer ..." to the origin of `url` only.
    bearer: []const u8 = "",
    /// What stands before it, for services with a word of their own.
    bearer_word: []const u8 = "Bearer",
    /// "name=value", for a service that also wants its token as a cookie. It
    /// goes where `bearer` goes and nowhere else; it needs `bearer`.
    bearer_cookie: []const u8 = "",
    content_type: []const u8 = "",
    body: []const u8 = "",
    /// Instead of `body`, for what does not fit into memory.
    source: ?Source = null,
    user_agent: []const u8 = default_user_agent,
    range: ?Range = null,
    connect_ms: u32 = 15_000,
    /// Longest silence while sending or receiving.
    idle_ms: u32 = 30_000,
    /// Limit for the whole exchange, redirects included. 0 = none.
    total_ms: u32 = 0,
    max_redirects: u8 = 5,
    /// The sink gets a redirect as it is; it is not followed.
    show_redirect: bool = false,
    max_body: u64 = std.math.maxInt(u64),
    /// Permit http:// to hosts other than this computer.
    allow_plain_http: bool = false,
    cancel: ?*const Cancel = null,
    /// Other trust anchors than the built-in list (tests, company proxies).
    roots_fn: ?tlsc.RootsFn = null,
    /// Connects instead of the stream itself, for a caller that checks the
    /// address of every hop. Its cookies go to that address only.
    way: ?Way = null,
    /// Tests: the stand-in for https sites speaks no TLS.
    plain: bool = false,
    /// The caller has made `headers` itself, credentials included, and
    /// follows redirects itself: they are sent as they are, and only they.
    vetted: bool = false,
    /// A packed body comes as it is; the head says how it is packed.
    as_packed: bool = false,
};
pub const Way = struct {
    ctx: *anyopaque,
    connect: *const fn (ctx: *anyopaque, stream: *net.Stream, url: Url) Error!void,
    /// "a=1; b=2" for this address, or nothing.
    cookies: ?*const fn (ctx: *anyopaque, url: Url, out: []u8) []const u8 = null,
};

/// Says nothing about the user, the machine or the project.
pub const default_user_agent = "Mozilla/5.0 (compatible; studio-client/1.0)";

/// Where the response goes. `on_head` sees the final response's status and
/// headers before any body byte; the header slices live until it returns.
/// Returning false from either ends the transfer with error.Stopped.
pub const Sink = struct {
    ctx: *anyopaque,
    on_head: ?*const fn (ctx: *anyopaque, head: *const http.Response) bool = null,
    on_data: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
};

pub const Result = struct {
    status: u16 = 0,
    /// Body bytes delivered.
    body_bytes: u64 = 0,
    redirects: u8 = 0,
    /// False when the server marked no end of the body: it closed the
    /// connection, and a cut-off body looks the same as a whole one.
    length_known: bool = true,
    /// The credentials given in `Options.bearer` reached the last hop.
    authorized: bool = false,
};

/// What error.CertificateInvalid means this time, in plain words.
pub fn certificateText(trouble: ?tlsc.CertTrouble, out: *[96]u8) []const u8 {
    const t = trouble orelse return "The site could not prove that its certificate is its own.";
    switch (t.why) {
        .expired, .not_yet => {
            if (t.date < 0 or t.date > 253402300799) return "The certificate of this site is not valid.";
            const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
            const s: std.time.epoch.EpochSeconds = .{ .secs = @intCast(t.date) };
            const day = s.getEpochDay().calculateYearDay();
            const month = day.calculateMonthDay();
            const at = 3 * (@as(usize, month.month.numeric()) - 1);
            return std.fmt.bufPrint(out, "The certificate of this site {s} {d} {s} {d}.", .{
                if (t.why == .expired) "ran out on" else "is not good before",
                @as(u32, month.day_index) + 1,
                months[at..][0..3],
                day.year,
            }) catch unreachable;
        },
        .other_name => return "The certificate of this site is for another name.",
        .untrusted => return "The certificate of this site is from nobody this computer trusts.",
        .other => return "The certificate of this site is not valid.",
    }
}

pub const url_max = http.MAX_URL_BYTES;
const max_record = 16384 + 256;

fn hostIsLoopback(host: []const u8) bool {
    if (text.eqlFold(host, "localhost") or std.mem.eql(u8, host, "::1")) return true;
    // 127.0.0.0/8, in plain dotted form only.
    var parts = std.mem.splitScalar(u8, host, '.');
    var n: usize = 0;
    while (parts.next()) |part| : (n += 1) {
        const v = text.parseU64(part) orelse return false;
        if (v > 255 or (n == 0 and v != 127)) return false;
    }
    return n == 4;
}

/// Parse and vet an address: no spaces or control bytes (they would end up in
/// the request line), no user name or password, no fragment.
pub fn parseUrl(raw: []const u8, host_buf: *[url_max]u8) Error!Url {
    if (raw.len == 0 or raw.len > url_max) return error.InvalidUrl;
    for (raw) |c| if (c <= ' ' or c >= 0x7f or c == '#' or c == '\\') return error.InvalidUrl;
    // (Url.parse itself would overflow on text shorter than "://".)
    const authority = (std.mem.find(u8, raw, "://") orelse return error.InvalidUrl) + 3;
    const u = Url.parse(raw, host_buf) catch return error.InvalidUrl;
    for (u.host) |c| if (c == '@' or c == '/' or c == '%' or c == ',') return error.InvalidUrl;
    const end = std.mem.findAnyPos(u8, raw, authority, "/?") orelse raw.len;
    if (std.mem.findScalar(u8, raw[authority..end], '@') != null) return error.InvalidUrl;
    return u;
}

pub fn sameOrigin(a: Url, b: Url) bool {
    return a.scheme == b.scheme and a.port == b.port and text.eqlFold(a.host, b.host);
}

/// One request at a time. Large (about 300 KB of buffers) and pinned: keep it
/// in static or caller-owned storage and reuse it for the next request.
pub const Exchange = struct {
    stream: net.Stream = .{},
    conn: tlsc.Conn = undefined,
    secure: bool = false,
    /// After error.CertificateInvalid: what is wrong with it, for
    /// `certificateText`. Null: the site did not prove that it is its own.
    trouble: ?tlsc.CertTrouble = null,
    head_buf: [64 * 1024]u8 = undefined,
    request_buf: [24 * 1024]u8 = undefined,
    header_buf: [8 * 1024]u8 = undefined,
    data_buf: [64 * 1024]u8 = undefined,
    url_buf: [url_max]u8 = undefined,
    next_buf: [url_max]u8 = undefined,
    /// Header bytes of the body already read together with the head.
    left_off: usize = 0,
    left_end: usize = 0,

    /// Perform the request, following redirects. Response bodies of the
    /// redirects themselves are never shown to the sink.
    pub fn run(self: *Exchange, opts: Options, sink: Sink) Error!Result {
        try checkHeaders(opts);
        defer self.close();
        defer std.crypto.secureZero(u8, &self.request_buf);
        defer std.crypto.secureZero(u8, &self.header_buf);
        self.stream.cancel = opts.cancel;
        self.stream.idle_ms = opts.idle_ms;
        self.stream.deadline_ms = if (opts.total_ms == 0) 0 else sys.monotonicMs() + opts.total_ms;

        var origin_host: [url_max]u8 = undefined;
        const origin = try parseUrl(opts.url, &origin_host);
        @memcpy(self.url_buf[0..opts.url.len], opts.url);
        var url_len = opts.url.len;
        var method = opts.method;
        var body = opts.body;
        var with_source = true;
        var authorized = opts.bearer.len > 0;
        var result: Result = .{};
        while (true) {
            var host_buf: [url_max]u8 = undefined;
            const url = try parseUrl(self.url_buf[0..url_len], &host_buf);
            if (url.scheme == .http and !opts.allow_plain_http and !hostIsLoopback(url.host)) return error.InsecureUrl;
            // Once lost the credentials do not come back, even if a later
            // redirect returns to the first host.
            if (!sameOrigin(origin, url)) authorized = false;
            result.authorized = authorized;

            try self.open(url, opts);
            try self.send(url, opts, method, body, authorized, if (with_source) opts.source else null);
            var resp: http.Response = undefined;
            try self.readHead(&resp);
            result.status = resp.status;

            if (http.redirect.isRedirect(resp.status) and !opts.show_redirect) {
                if (resp.header("location")) |location| {
                    if (result.redirects >= opts.max_redirects) return error.TooManyRedirects;
                    const hash = std.mem.findScalar(u8, location, '#') orelse location.len;
                    const next = http.redirect.resolveLocation(url, self.url_buf[0..url_len], location[0..hash], &self.next_buf) catch return error.BadResponse;
                    var next_host: [url_max]u8 = undefined;
                    const target = parseUrl(next, &next_host) catch return error.BadResponse;
                    if (http.redirect.insecureDowngrade(url.scheme, target.scheme)) return error.InsecureUrl;
                    const change = http.redirect.rewriteMethod(method, resp.status);
                    method = change.method;
                    if (change.drop_body) {
                        body = "";
                        with_source = false;
                    }
                    @memcpy(self.url_buf[0..next.len], next);
                    url_len = next.len;
                    result.redirects += 1;
                    self.close();
                    continue;
                }
            }
            if (sink.on_head) |on_head| if (!on_head(sink.ctx, &resp)) return error.Stopped;
            try self.deliver(&resp, method, opts, sink, &result);
            return result;
        }
    }

    fn checkHeaders(opts: Options) Error!void {
        for (opts.bearer) |c| if (c <= ' ' or c >= 0x7f) return error.InvalidHeader;
        for (opts.bearer_cookie) |c| if (c <= ' ' or c >= 0x7f or c == ';' or c == ',') return error.InvalidHeader;
        for (opts.bearer_word) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidHeader;
        if (opts.vetted) return;
        var lines = std.mem.splitSequence(u8, opts.headers, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
            for ([_][]const u8{ "authorization", "cookie", "proxy-authorization", "host", "content-length", "transfer-encoding", "accept-encoding" }) |name| {
                if (text.eqlFold(line[0..colon], name)) return error.InvalidHeader;
            }
        }
    }

    fn open(self: *Exchange, url: Url, opts: Options) Error!void {
        self.close();
        self.trouble = null;
        var connect_ms = opts.connect_ms;
        if (self.stream.deadline_ms != 0) {
            const left = self.stream.deadline_ms -| sys.monotonicMs();
            if (left == 0) return error.Timeout;
            connect_ms = @intCast(@min(connect_ms, left));
        }
        if (opts.way) |v| try v.connect(v.ctx, &self.stream, url) else try self.stream.connect(url.host, url.port, connect_ms);
        self.secure = false;
        if (url.scheme == .https and !opts.plain) try self.handshake(url.host, opts);
    }

    /// The TLS client run directly over the stream with its own fresh random
    /// bytes: the convenience wrapper keeps them in a process-wide pool that
    /// two threads could race for.
    fn handshake(self: *Exchange, host: []const u8, opts: Options) Error!void {
        var entropy: [64]u8 = undefined;
        sys.random(&entropy);
        defer std.crypto.secureZero(u8, &entropy);
        var client: tlsc.Client = undefined;
        client.init(.{ .hostname = host, .now = sys.unixSeconds(), .roots_fn = opts.roots_fn, .tls12 = true }, &entropy) catch return error.TlsFailed;
        defer client.wipe();
        var out: [tlsc.Client.MAX_OUTPUT]u8 = undefined;
        const hello = client.start(&out) catch return error.TlsFailed;
        try self.stream.writeAll(out[0..hello]);
        const record = self.head_buf[0 .. 5 + max_record];
        while (!client.done()) {
            try self.readExact(record[0..5]);
            const len = std.mem.readInt(u16, record[3..5], .big);
            if (len > max_record) return error.TlsFailed;
            try self.readExact(record[5..][0..len]);
            const step = client.feed(record[0 .. 5 + @as(usize, len)], &out) catch |err| {
                // The server is told why, if it can still be told.
                if (client.goodbye().len != 0) self.stream.writeAll(client.goodbye()) catch {};
                if (err != error.CertInvalid) return error.TlsFailed;
                self.trouble = client.certTrouble();
                return error.CertificateInvalid;
            };
            if (step.written != 0) try self.stream.writeAll(out[0..step.written]);
        }
        self.conn = client.conn(self.stream.tlsTransport());
        self.secure = true;
    }

    fn readExact(self: *Exchange, out: []u8) Error!void {
        var done: usize = 0;
        while (done < out.len) {
            const n = try self.stream.read(out[done..]);
            if (n == 0) return error.TlsFailed;
            done += n;
        }
    }

    fn send(self: *Exchange, url: Url, opts: Options, method: Method, body: []const u8, authorized: bool, source: ?Source) Error!void {
        var extra: text.Builder = .{ .buf = &self.header_buf };
        if (!opts.vetted) extra.put(opts.headers) catch return error.HeadTooLarge;
        if (authorized) {
            extra.put("Authorization: ") catch return error.HeadTooLarge;
            extra.put(opts.bearer_word) catch return error.HeadTooLarge;
            extra.put(" ") catch return error.HeadTooLarge;
            extra.put(opts.bearer) catch return error.HeadTooLarge;
            extra.put("\r\n") catch return error.HeadTooLarge;
            if (opts.bearer_cookie.len != 0) {
                extra.put("Cookie: ") catch return error.HeadTooLarge;
                extra.put(opts.bearer_cookie) catch return error.HeadTooLarge;
                extra.put("\r\n") catch return error.HeadTooLarge;
            }
        }
        if (opts.way) |v| if (v.cookies) |f| {
            var jar: [4 << 10]u8 = undefined;
            defer std.crypto.secureZero(u8, &jar);
            const list = f(v.ctx, url, &jar);
            for (list) |c| if (c < ' ' or c == 0x7f) return error.InvalidHeader;
            if (list.len > 0) {
                extra.put("Cookie: ") catch return error.HeadTooLarge;
                extra.put(list) catch return error.HeadTooLarge;
                extra.put("\r\n") catch return error.HeadTooLarge;
            }
        };
        if (opts.range) |r| {
            extra.put("Range: bytes=") catch return error.HeadTooLarge;
            extra.number(r.start) catch return error.HeadTooLarge;
            extra.put("-") catch return error.HeadTooLarge;
            if (r.end) |end| extra.number(end) catch return error.HeadTooLarge;
            extra.put("\r\n") catch return error.HeadTooLarge;
        }
        if (source) |x| {
            extra.put("Content-Length: ") catch return error.HeadTooLarge;
            extra.number(x.len) catch return error.HeadTooLarge;
            extra.put("\r\n") catch return error.HeadTooLarge;
        } else if (body.len == 0 and (method == .POST or method == .PUT or method == .PATCH)) {
            extra.put("Content-Length: 0\r\n") catch return error.HeadTooLarge;
        }
        const head = http.request.serializeHead(&self.request_buf, url, .{
            .method = method,
            .url = "",
            .headers = if (opts.vetted) opts.headers else extra.text(),
            .content_type = opts.content_type,
            .body = body,
            .user_agent = opts.user_agent,
        }, false) catch |err| return switch (err) {
            error.BufferTooSmall => error.HeadTooLarge,
            else => error.InvalidHeader,
        };
        try self.write(head);
        if (source) |x| {
            var at: u64 = 0;
            while (at < x.len) {
                // (the answer has not begun: this buffer is free)
                const n = x.read(x.ctx, at, self.data_buf[0..@intCast(@min(self.data_buf.len, x.len - at))]) orelse return error.Stopped;
                if (n == 0) return error.Stopped;
                try self.write(self.data_buf[0..n]);
                at += n;
            }
        } else if (body.len > 0) try self.write(body);
    }

    fn write(self: *Exchange, bytes: []const u8) Error!void {
        if (!self.secure) return self.stream.writeAll(bytes);
        self.conn.write(bytes) catch return self.stream.failure orelse error.TlsFailed;
    }

    fn readRaw(self: *Exchange, out: []u8) Error!usize {
        if (!self.secure) return self.stream.read(out);
        while (true) {
            const n = self.conn.read(out) catch |err| {
                if (err == error.Closed) return 0;
                if (self.stream.failure) |f| return f;
                // The TCP stream ended without TLS's own end marker.
                return if (err == error.Io) error.Truncated else error.TlsFailed;
            };
            // An empty TLS record is not the end of the stream.
            if (n > 0) return n;
            if (self.stream.cancelled()) return error.Cancelled;
        }
    }

    fn readHead(self: *Exchange, resp: *http.Response) Error!void {
        var have: usize = 0;
        while (true) {
            if (http.response.headerEnd(self.head_buf[0..have])) |end| {
                resp.* = .{};
                http.response.parseHead(self.head_buf[0..end], resp) catch |err| return switch (err) {
                    error.BufferTooSmall => error.HeadTooLarge,
                    else => error.BadResponse,
                };
                if (resp.status < 100) return error.BadResponse;
                if (resp.status < 200) {
                    // Interim answers (100, 103) come before the real one.
                    if (resp.status == 101) return error.BadResponse;
                    std.mem.copyForwards(u8, self.head_buf[0 .. have - end], self.head_buf[end..have]);
                    have -= end;
                    continue;
                }
                self.left_off = end;
                self.left_end = have;
                return;
            }
            if (have == self.head_buf.len) return error.HeadTooLarge;
            const n = try self.readRaw(self.head_buf[have..]);
            if (n == 0) return if (have == 0) error.Truncated else error.BadResponse;
            have += n;
        }
    }

    /// Body bytes: first those read along with the head, then the wire.
    fn readBody(self: *Exchange, out: []u8) Error!usize {
        if (self.left_off < self.left_end) {
            const n = @min(out.len, self.left_end - self.left_off);
            @memcpy(out[0..n], self.head_buf[self.left_off..][0..n]);
            self.left_off += n;
            return n;
        }
        return self.readRaw(out);
    }

    fn deliver(self: *Exchange, resp: *const http.Response, method: Method, opts: Options, sink: Sink, result: *Result) Error!void {
        const max_body = opts.max_body;
        // `resp` points into head_buf, which nothing below overwrites.
        if (method == .HEAD or resp.status == 204 or resp.status == 304) return;
        if (!opts.as_packed) if (resp.header("content-encoding")) |coding| {
            if (coding.len > 0 and !text.eqlFold(coding, "identity")) return error.UnsupportedEncoding;
        };
        if (resp.header("transfer-encoding")) |coding| {
            if (!text.eqlFold(coding, "chunked")) return error.UnsupportedEncoding;
            return self.deliverChunked(max_body, sink, result);
        }
        if (resp.header("content-length")) |raw| {
            const total = text.parseU64(raw) orelse return error.BadResponse;
            var nth: usize = 1;
            while (resp.headers.getNth("content-length", nth)) |other| : (nth += 1) {
                if (!std.mem.eql(u8, other, raw)) return error.BadResponse;
            }
            if (total > max_body) return error.BodyTooLarge;
            return self.deliverExact(total, max_body, sink, result);
        }
        result.length_known = false;
        while (true) {
            const n = try self.readBody(&self.data_buf);
            if (n == 0) return;
            try emit(self.data_buf[0..n], max_body, sink, result);
        }
    }

    fn emit(bytes: []const u8, max_body: u64, sink: Sink, result: *Result) Error!void {
        if (bytes.len > max_body - result.body_bytes) return error.BodyTooLarge;
        result.body_bytes += bytes.len;
        if (!sink.on_data(sink.ctx, bytes)) return error.Stopped;
    }

    fn deliverExact(self: *Exchange, total: u64, max_body: u64, sink: Sink, result: *Result) Error!void {
        var left = total;
        while (left > 0) {
            const n = try self.readBody(self.data_buf[0..@intCast(@min(left, self.data_buf.len))]);
            if (n == 0) return error.Truncated;
            left -= n;
            try emit(self.data_buf[0..n], max_body, sink, result);
        }
    }

    fn byte(self: *Exchange) Error!u8 {
        var one: [1]u8 = undefined;
        if (try self.readBody(&one) == 0) return error.Truncated;
        return one[0];
    }

    /// The rest of a line, discarded, up to and including CRLF.
    fn endLine(self: *Exchange, first: u8, limit: usize) Error!void {
        var c = first;
        var left = limit;
        while (c != '\r') {
            if (c == '\n' or left == 0) return error.BadResponse;
            left -= 1;
            c = try self.byte();
        }
        if (try self.byte() != '\n') return error.BadResponse;
    }

    fn deliverChunked(self: *Exchange, max_body: u64, sink: Sink, result: *Result) Error!void {
        while (true) {
            var size: u64 = 0;
            var digits: usize = 0;
            var c = try self.byte();
            while (std.fmt.charToDigit(c, 16)) |d| {
                if (size > std.math.maxInt(u64) >> 4) return error.BadResponse;
                size = (size << 4) | d;
                digits += 1;
                c = try self.byte();
            } else |_| {}
            if (digits == 0 or digits > 16) return error.BadResponse;
            if (c != '\r' and c != ';' and c != ' ' and c != '\t') return error.BadResponse;
            try self.endLine(c, 1024); // chunk extensions are ignored
            if (size == 0) break;
            if (size > max_body - result.body_bytes) return error.BodyTooLarge;
            try self.deliverExact(size, max_body, sink, result);
            if (try self.byte() != '\r' or try self.byte() != '\n') return error.BadResponse;
        }
        // Trailer lines until the empty one.
        var lines: usize = 0;
        while (lines < 64) : (lines += 1) {
            const c = try self.byte();
            try self.endLine(c, 8192);
            if (c == '\r') return;
        }
        return error.BadResponse;
    }

    fn close(self: *Exchange) void {
        if (self.secure) {
            // Waiting to say goodbye must not outlast a cancel or a deadline.
            if (self.stream.failure == null) self.conn.close();
            std.crypto.secureZero(u8, std.mem.asBytes(&self.conn.client_app));
            std.crypto.secureZero(u8, std.mem.asBytes(&self.conn.server_app));
            self.secure = false;
        }
        self.stream.close();
        self.left_off = 0;
        self.left_end = 0;
    }
};

/// Collects a small body into caller memory (JSON answers).
pub const Collector = struct {
    out: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn sink(self: *Collector) Sink {
        return .{ .ctx = self, .on_data = onData };
    }
    pub fn onData(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        if (bytes.len > self.out.len - self.len) {
            self.overflow = true;
            return false;
        }
        @memcpy(self.out[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        return true;
    }
    pub fn body(self: *const Collector) []const u8 {
        return self.out[0..self.len];
    }
};

// ── Server-sent events ──────────────────────────────────────────────────────

pub const SseEvent = struct {
    /// "message" unless the server named it.
    name: []const u8,
    data: []const u8,
    id: []const u8,
};

pub const SseHandler = struct {
    ctx: *anyopaque,
    /// False ends the parse with error.Stopped.
    on_event: *const fn (ctx: *anyopaque, event: SseEvent) bool,
};

/// Incremental text/event-stream parser: bytes may be split anywhere. `buf`
/// bounds one event (its data plus the line being read).
pub const SseParser = struct {
    buf: []u8,
    data_len: usize = 0,
    line_len: usize = 0,
    has_data: bool = false,
    after_cr: bool = false,
    at_start: bool = true,
    name: [64]u8 = undefined,
    name_len: usize = 0,
    id: [128]u8 = undefined,
    id_len: usize = 0,
    /// Reconnection delay the server asked for.
    retry_ms: ?u64 = null,

    pub const Error = error{ EventTooLarge, Stopped };

    pub fn feed(self: *SseParser, bytes: []const u8, handler: SseHandler) SseParser.Error!void {
        for (bytes) |c| {
            if (self.after_cr) {
                self.after_cr = false;
                if (c == '\n') continue; // CRLF is one line end
            }
            if (c == '\n' or c == '\r') {
                self.after_cr = c == '\r';
                try self.endLine(handler);
                continue;
            }
            if (self.data_len + self.line_len >= self.buf.len) return error.EventTooLarge;
            self.buf[self.data_len + self.line_len] = c;
            self.line_len += 1;
        }
    }

    fn endLine(self: *SseParser, handler: SseHandler) SseParser.Error!void {
        var line = self.buf[self.data_len..][0..self.line_len];
        self.line_len = 0;
        if (self.at_start) {
            self.at_start = false;
            if (std.mem.startsWith(u8, line, "\xEF\xBB\xBF")) line = line[3..];
        }
        if (line.len == 0) {
            defer {
                self.data_len = 0;
                self.has_data = false;
                self.name_len = 0;
            }
            if (!self.has_data) return;
            // The last newline belongs to the framing, not the data.
            const event: SseEvent = .{
                .name = if (self.name_len == 0) "message" else self.name[0..self.name_len],
                .data = self.buf[0..self.data_len -| 1],
                .id = self.id[0..self.id_len],
            };
            if (!handler.on_event(handler.ctx, event)) return error.Stopped;
            return;
        }
        if (line[0] == ':') return;
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        const field = line[0..colon];
        var value: []const u8 = if (colon < line.len) line[colon + 1 ..] else "";
        if (value.len > 0 and value[0] == ' ') value = value[1..];
        if (std.mem.eql(u8, field, "data")) {
            if (self.data_len + value.len + 1 > self.buf.len) return error.EventTooLarge;
            std.mem.copyForwards(u8, self.buf[self.data_len..][0..value.len], value);
            self.buf[self.data_len + value.len] = '\n';
            self.data_len += value.len + 1;
            self.has_data = true;
        } else if (std.mem.eql(u8, field, "event")) {
            if (value.len > self.name.len) return error.EventTooLarge;
            @memcpy(self.name[0..value.len], value);
            self.name_len = value.len;
        } else if (std.mem.eql(u8, field, "id")) {
            if (std.mem.findScalar(u8, value, 0) != null) return;
            if (value.len > self.id.len) return error.EventTooLarge;
            @memcpy(self.id[0..value.len], value);
            self.id_len = value.len;
        } else if (std.mem.eql(u8, field, "retry")) {
            if (text.parseU64(value)) |ms| self.retry_ms = ms;
        }
    }
};
