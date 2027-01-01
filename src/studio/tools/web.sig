//! Reading a public web page, and searching through a provider the user set
//! up.
//!
//! A model that can name addresses must not reach this computer, the home
//! network or a cloud machine's metadata service. The name is resolved here,
//! every address it has must be public, and the connection goes to the
//! address that was checked, not to the name again: a name that answers
//! differently the second time (DNS rebinding) gains nothing. The same
//! happens for each redirect. TLS still verifies the name.
//!
//! A redirect to another host is not followed: the user allowed one host.
//! It is reported, and the model can ask for the new address.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const http = @import("zpm_http");
const tlsc = @import("tls_client");
const mac = builtin.os.tag == .macos;
const w32 = if (mac) struct {} else @import("win32");
const protocol = @import("engine_protocol");
const json = @import("json.sig");
const html_text = @import("html_text.sig");
const net = services.net_socket;
const http_stream = services.http_stream;
const sys = services.sys;
const text = services.text;
const Url = http.url.Url;

pub const Error = error{ BadUrl, BlockedSite, PrivateAddress, NoSuchHost, ConnectFailed, TlsFailed, CertificateInvalid, Timeout, Cancelled, BadResponse, TooBig, NotText, TooManyRedirects, InsecureRedirect, Status, NotConfigured, ProviderFailed, KeyRefused, NoJson, UsedUp };

pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.BadUrl => "This is not a usable http or https address. Only the standard ports are allowed.",
        error.BlockedSite => "The user's settings do not allow this site.",
        error.PrivateAddress => "This address is on this computer or a private network. Web tools only reach public sites.",
        error.NoSuchHost => "There is no site with this name.",
        error.ConnectFailed => "The site cannot be reached.",
        error.TlsFailed => "No secure connection to the site was possible.",
        error.CertificateInvalid => "The site's certificate is not valid.",
        error.Timeout => "The site took too long.",
        error.Cancelled => "Stopped.",
        error.TooBig => "The page is too big.",
        error.NotText => "This is not a text page.",
        error.TooManyRedirects => "The site keeps sending the request on.",
        error.InsecureRedirect => "The site sends the request to an unencrypted page.",
        error.Status => "The site answered with an error.",
        error.NotConfigured => "Web search is off. The user can set up a search provider in the settings.",
        error.KeyRefused => "The search provider refuses the key. The user can enter another in the settings.",
        error.NoJson => "This SearXNG server does not give its results as JSON. Its settings.yml needs json among the formats of search.",
        error.UsedUp => "The search provider takes no more searches for now: too many at once, or the plan of the key is used up.",
        error.ProviderFailed => "The search provider did not give a usable answer.",
        else => "The page could not be read.",
    };
}

pub const Address = union(enum) {
    v4: [4]u8,
    v6: [16]u8,

    /// On the public internet: not this computer, not a private or special
    /// network.
    pub fn public(self: Address) bool {
        switch (self) {
            .v4 => |a| {
                const v = std.mem.readInt(u32, &a, .big);
                for (special_v4) |s| if (v >> @intCast(32 - s[1]) == s[0] >> @intCast(32 - s[1])) return false;
                return true;
            },
            // Only global unicast, and there none that wraps an IPv4 one
            // or is reserved.
            .v6 => |a| {
                if (a[0] & 0xE0 != 0x20) return false;
                if (a[0] == 0x20 and a[1] == 0x01 and a[2] < 0x02) return false; // 2001::/23, Teredo
                if (a[0] == 0x20 and a[1] == 0x01 and a[2] == 0x0D and a[3] == 0xB8) return false;
                if (a[0] == 0x20 and a[1] == 0x02) return false; // 6to4
                if (a[0] == 0x3F and a[1] == 0xFF and a[2] < 0x10) return false;
                return true;
            },
        }
    }
    pub fn format(self: Address, out: *[48]u8) []const u8 {
        return switch (self) {
            .v4 => |a| std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }) catch unreachable,
            .v6 => |a| v6: {
                var n: usize = 0;
                for (0..8) |i| n += (std.fmt.bufPrint(out[n..], "{s}{x}", .{ if (i > 0) ":" else "", std.mem.readInt(u16, a[2 * i ..][0..2], .big) }) catch unreachable).len;
                break :v6 out[0..n];
            },
        };
    }
};
const special_v4 = [_]struct { u32, u6 }{
    .{ 0x00000000, 8 },  .{ 0x0A000000, 8 },  .{ 0x64400000, 10 }, .{ 0x7F000000, 8 },  .{ 0xA9FE0000, 16 }, .{ 0xAC100000, 12 },
    .{ 0xC0000000, 24 }, .{ 0xC0000200, 24 }, .{ 0xC0586300, 24 }, .{ 0xC0A80000, 16 }, .{ 0xC6120000, 15 }, .{ 0xC6336400, 24 },
    .{ 0xCB007100, 24 }, .{ 0xE0000000, 4 },  .{ 0xF0000000, 4 },
    // Azure's machine agent, on a public number.
     .{ 0xA83F8110, 32 },
};

/// Replaced in tests; the real one asks the system and connects.
pub const Network = struct {
    ctx: *anyopaque,
    resolve: *const fn (ctx: *anyopaque, host: []const u8, out: []Address) Error![]const Address,
    connect: *const fn (ctx: *anyopaque, stream: *net.Stream, address: Address, port: u16, ms: u32) Error!void,

    pub const system: Network = .{ .ctx = @ptrCast(@constCast(&nothing)), .resolve = resolveSystem, .connect = connectSystem };
    const nothing: u8 = 0;
};

fn resolveSystem(_: *anyopaque, host: []const u8, out: []Address) Error![]const Address {
    if (!net.startup()) return error.ConnectFailed;
    var name: [256]u8 = undefined;
    if (host.len >= name.len) return error.BadUrl;
    @memcpy(name[0..host.len], host);
    name[host.len] = 0;
    if (mac) return resolveMac(@ptrCast(&name), out);
    var hints: w32.addrinfo = .{ .ai_socktype = w32.SOCK_STREAM, .ai_protocol = w32.IPPROTO_TCP };
    var list: ?*w32.addrinfo = null;
    if (w32.getaddrinfo(@ptrCast(&name), null, &hints, &list) != 0) return error.NoSuchHost;
    defer w32.freeaddrinfo(list);
    var n: usize = 0;
    var item = list;
    while (item) |a| : (item = a.ai_next) {
        const raw: [*]const u8 = @ptrCast(a.ai_addr orelse continue);
        const address: Address = if (a.ai_family == w32.AF_INET) .{ .v4 = raw[4..8].* } else if (a.ai_family == w32.AF_INET6) .{ .v6 = raw[8..24].* } else continue;
        // More addresses than can be checked: none is used.
        if (n == out.len) return error.NoSuchHost;
        out[n] = address;
        n += 1;
    }
    return out[0..n];
}

fn resolveMac(name: [*:0]const u8, out: []Address) Error![]const Address {
    const c = std.c;
    var hints = std.mem.zeroes(c.addrinfo);
    hints.socktype = c.SOCK.STREAM;
    hints.protocol = c.IPPROTO.TCP;
    var list: ?*c.addrinfo = null;
    if (@backingInt(c.getaddrinfo(name, null, &hints, &list)) != 0) return error.NoSuchHost;
    defer if (list) |l| c.freeaddrinfo(l);
    var n: usize = 0;
    var item = list;
    while (item) |a| : (item = a.next) {
        // (length and family are a byte each here; the address begins where
        // it does on Windows)
        const raw: [*]const u8 = @ptrCast(a.addr orelse continue);
        const address: Address = if (a.family == c.AF.INET) .{ .v4 = raw[4..8].* } else if (a.family == c.AF.INET6) .{ .v6 = raw[8..24].* } else continue;
        // More addresses than can be checked: none is used.
        if (n == out.len) return error.NoSuchHost;
        out[n] = address;
        n += 1;
    }
    return out[0..n];
}

const Peer = struct {
    extern "ws2_32" fn getpeername(w32.SOCKET, *anyopaque, *c_int) callconv(.winapi) c_int;
};
/// The other end's address, as the system keeps it.
fn peerOf(stream: *net.Stream, out: *align(8) [128]u8) bool {
    if (mac) {
        var len: std.c.socklen_t = out.len;
        return std.c.getpeername(@intCast(stream.fd), @ptrCast(out), &len) == 0;
    }
    var len: c_int = out.len;
    return Peer.getpeername(@intCast(stream.fd), out, &len) == 0;
}

fn connectSystem(_: *anyopaque, stream: *net.Stream, address: Address, port: u16, ms: u32) Error!void {
    var buf: [48]u8 = undefined;
    // An address as text: nothing is looked up.
    stream.connect(address.format(&buf), port, ms) catch |err| return failure(err);
    // And what is at the other end is that address.
    var peer: [128]u8 align(8) = undefined;
    if (!peerOf(stream, &peer)) return error.ConnectFailed;
    // (two bytes say what kind of address follows)
    if (mac and peer[1] != @as(u8, switch (address) {
        .v4 => std.c.AF.INET,
        .v6 => std.c.AF.INET6,
    })) return error.ConnectFailed;
    const same = switch (address) {
        .v4 => |a| std.mem.eql(u8, peer[4..8], &a),
        .v6 => |a| std.mem.eql(u8, peer[8..24], &a),
    };
    if (!same) return error.PrivateAddress;
}

fn failure(err: anyerror) Error {
    return switch (err) {
        error.Cancelled => error.Cancelled,
        error.Timeout => error.Timeout,
        else => error.ConnectFailed,
    };
}

pub const Options = struct {
    /// "example.com" also covers its subdomains. If any are allowed, only
    /// those; blocked ones always win.
    allowed: []const []const u8 = &.{},
    blocked: []const []const u8 = &.{},
    max_redirects: u8 = 5,
    total_ms: u32 = 30_000,
    connect_ms: u32 = 10_000,
    /// Text for the model in one piece.
    window: usize = 24 << 10,
    cancel: ?*const net.Cancel = null,
    network: Network = .system,
    /// Addresses of this computer and private networks too: only what the
    /// user typed, never what a model or a page asks for.
    private: bool = false,
    /// The same for this one host only.
    private_host: []const u8 = "",
    /// A port of this computer that is never reached, 0: none.
    barred: u16 = 0,
    roots_fn: ?tlsc.RootsFn = null,
};

pub const Provider = union(enum) {
    off,
    /// The Brave Search API with the user's own key.
    brave: services.secrets.Secret,
    /// The address of the user's own SearXNG server, with JSON output on.
    searxng: []const u8,
};

const max_page = 4 << 20;

/// The host of an address, for the policy and the approval card.
pub fn hostOf(url: []const u8, out: *[http_stream.url_max]u8) Error![]const u8 {
    return (try vet(url, out)).host;
}

fn vet(raw: []const u8, host: *[http_stream.url_max]u8) Error!Url {
    const url = http_stream.parseUrl(raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len], host) catch return error.BadUrl;
    if (url.port != @as(u16, if (url.scheme == .https) 443 else 80)) return error.BadUrl;
    return url;
}

/// Connects `stream` to an address of the site, when the options let it.
pub fn reach(stream: *net.Stream, url: Url, opts: Options, until: u64) Error!void {
    try sites(url.host, opts);
    var list: [32]Address = undefined;
    const addresses = try opts.network.resolve(opts.network.ctx, url.host, &list);
    if (addresses.len == 0) return error.NoSuchHost;
    // One private address among public ones is an attack or a mistake.
    const private = opts.private or (opts.private_host.len > 0 and text.eqlFold(opts.private_host, url.host));
    for (addresses) |a| if (!a.public()) {
        if (!private or (opts.barred != 0 and url.port == opts.barred)) return error.PrivateAddress;
    };
    if (opts.cancel) |c| if (c.requested()) return error.Cancelled;
    stream.close();
    stream.failure = null;
    var last: Error = error.ConnectFailed;
    // IPv4 first, then the others.
    for ([_]bool{ true, false }) |v4| {
        for (addresses) |a| if ((a == .v4) == v4) {
            const left = until -| sys.monotonicMs();
            if (left == 0) return error.Timeout;
            if (opts.network.connect(opts.network.ctx, stream, a, url.port, @intCast(@min(left, opts.connect_ms)))) return else |err| last = err;
            if (last == error.Cancelled) return last;
        };
    }
    return last;
}

/// One connection at a time, to an address that was checked. About 100 KB.
pub const Line = struct {
    stream: net.Stream = .{},
    conn: tlsc.Conn = undefined,
    secure: bool = false,
    /// After error.CertificateInvalid, as in services.http_stream.
    trouble: ?tlsc.CertTrouble = null,
    /// For a `body` of which not all is memory yet: called before it is
    /// written to, with how much of it has to be there. False: there is none.
    grow: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, n: usize) bool } = null,
    came: usize = 0,
    head: [64 << 10]u8 = undefined,
    request: [32 << 10]u8 = undefined,

    /// To an address of the site that was checked; https: with TLS.
    pub fn open(self: *Line, url: Url, opts: Options, until: u64) Error!void {
        self.trouble = null;
        try reach(&self.stream, url, opts, until);
        self.secure = false;
        if (url.scheme == .https) try self.handshake(url.host, opts.roots_fn);
    }
    pub fn write(self: *Line, bytes: []const u8) Error!void {
        if (!self.secure) return self.stream.writeAll(bytes) catch |err| return failure(err);
        self.conn.write(bytes) catch return self.why(error.TlsFailed);
    }

    /// A request and its answer, without redirects. The head's slices are
    /// good until the next exchange.
    pub fn exchange(self: *Line, url: Url, request: *const http.Request, body: []u8, resp: *http.Response, opts: Options, until: u64) Error!void {
        try self.open(url, opts, until);
        self.came = 0;
        const transport: http.transport.Transport = .{ .ctx = self, .readSomeFn = rawRead, .writeAllFn = rawWrite, .closeFn = rawClose };
        const bufs: http.Buffers = .{ .body = body, .header_scratch = &self.head, .req_head = &self.request };
        http.protocol.Http1.send(url, request, &transport, bufs, false) catch return self.why(error.BadResponse);
        http.protocol.Http1.read(&transport, bufs, request.method, resp) catch |err| return self.why(if (err == error.BufferTooSmall or err == error.BodyTooLarge) error.TooBig else error.BadResponse);
    }

    fn why(self: *const Line, other: Error) Error {
        return if (self.stream.failure) |f| failure(f) else other;
    }

    /// As in services.http_stream: the client straight over our stream.
    fn handshake(self: *Line, host: []const u8, roots: ?tlsc.RootsFn) Error!void {
        var entropy: [64]u8 = undefined;
        sys.random(&entropy);
        defer std.crypto.secureZero(u8, &entropy);
        var client: tlsc.Client = undefined;
        client.init(.{ .hostname = host, .now = sys.unixSeconds(), .roots_fn = roots, .tls12 = true }, &entropy) catch return error.TlsFailed;
        defer client.wipe();
        var out: [tlsc.Client.MAX_OUTPUT]u8 = undefined;
        self.stream.writeAll(out[0 .. client.start(&out) catch return error.TlsFailed]) catch |err| return failure(err);
        const record = self.head[0 .. 5 + 16384 + 256];
        while (!client.done()) {
            try self.exactly(record[0..5]);
            const len = std.mem.readInt(u16, record[3..5], .big);
            if (len > record.len - 5) return error.TlsFailed;
            try self.exactly(record[5..][0..len]);
            const step = client.feed(record[0 .. 5 + @as(usize, len)], &out) catch |err| {
                if (client.goodbye().len != 0) self.stream.writeAll(client.goodbye()) catch {};
                if (err != error.CertInvalid) return error.TlsFailed;
                self.trouble = client.certTrouble();
                return error.CertificateInvalid;
            };
            if (step.written != 0) self.stream.writeAll(out[0..step.written]) catch |err| return failure(err);
        }
        self.conn = client.conn(self.stream.tlsTransport());
        self.secure = true;
    }
    fn exactly(self: *Line, out: []u8) Error!void {
        var n: usize = 0;
        while (n < out.len) {
            const got = self.stream.read(out[n..]) catch |err| return failure(err);
            if (got == 0) return error.TlsFailed;
            n += got;
        }
    }

    fn rawRead(ctx: *anyopaque, out: []u8) http.Error!usize {
        const self: *Line = @ptrCast(@alignCast(ctx));
        const n = @min(out.len, 64 << 10);
        // (no body is longer than all that came)
        if (self.grow) |g| if (!g.f(g.ctx, self.came + n)) return error.BodyTooLarge;
        const got = if (self.secure) try http.transport.connTransport(&self.conn).readSome(out[0..n]) else self.stream.read(out[0..n]) catch return error.RecvFailed;
        self.came += got;
        return got;
    }
    fn rawWrite(ctx: *anyopaque, data: []const u8) http.Error!void {
        const self: *Line = @ptrCast(@alignCast(ctx));
        self.write(data) catch return error.SendFailed;
    }
    fn rawClose(_: *anyopaque) void {}

    pub fn close(self: *Line) void {
        if (self.secure) {
            if (self.stream.failure == null) self.conn.close();
            std.crypto.secureZero(u8, std.mem.asBytes(&self.conn.client_app));
            std.crypto.secureZero(u8, std.mem.asBytes(&self.conn.server_app));
            self.secure = false;
        }
        self.stream.close();
    }
};

/// About 9 MB; one call at a time: static storage.
pub const Web = struct {
    line: Line = .{},
    raw: [max_page]u8 = undefined,
    page: [max_page]u8 = undefined,
    page_len: usize = 0,
    page_whole: bool = false,
    title_len: usize = 0,
    url: [http_stream.url_max]u8 = undefined,
    next: [http_stream.url_max]u8 = undefined,
    /// What `page` holds, for reading on.
    kept: [http_stream.url_max]u8 = undefined,
    kept_len: usize = 0,
    kept_ms: u64 = 0,
    out: [80 << 10]u8 = undefined,
    exchange: http_stream.Exchange = .{},
    /// HTTP status of the last answer.
    status: u16 = 0,
    /// For `bytes`: the body as it came, inside `raw`.
    want_bytes: bool = false,
    body: []const u8 = "",
    said: [96]u8 = undefined,

    /// `explain`, and for a certificate what is wrong with it. Good until the
    /// next call.
    pub fn explained(self: *Web, err: anyerror) []const u8 {
        return if (err == error.CertificateInvalid) http_stream.certificateText(self.line.trouble, &self.said) else explain(err);
    }

    /// What is at an address, unread: pictures of a search. The same rules as
    /// for a page. Another host than the first is not followed.
    pub fn bytes(self: *Web, url: []const u8, opts: Options) Error![]const u8 {
        self.want_bytes = true;
        defer self.want_bytes = false;
        self.kept_len = 0;
        self.body = "";
        if (try self.load(url, opts)) |_| return error.TooManyRedirects;
        return self.body;
    }

    pub fn fetch(self: *Web, url: []const u8, offset: usize, opts: Options) Error![]const u8 {
        const again = offset > 0 and std.mem.eql(u8, url, self.kept[0..self.kept_len]) and sys.monotonicMs() < self.kept_ms + 10 * 60_000;
        if (!again) {
            self.kept_len = 0;
            if (try self.load(url, opts)) |moved| return moved;
            if (url.len > self.kept.len) return error.BadUrl;
            @memcpy(self.kept[0..url.len], url);
            self.kept_len = url.len;
            self.kept_ms = sys.monotonicMs();
        }
        const body = self.page[self.title_len..self.page_len];
        var w: std.Io.Writer = .fixed(&self.out);
        if (self.title_len > 0 and offset == 0) w.print("Title: {s}\n\n", .{self.page[0..self.title_len]}) catch return error.TooBig;
        if (offset >= body.len) {
            w.print("[The page has {d} characters]\n", .{body.len}) catch return error.TooBig;
            return w.buffered();
        }
        var from = offset;
        while (from < body.len and body[from] & 0xC0 == 0x80) from += 1;
        const piece = text.utf8Prefix(body[from..], @min(opts.window, self.out.len - 2048));
        w.writeAll(piece) catch return error.TooBig;
        const end = from + piece.len;
        if (end < body.len) w.print("\n[More from offset {d} of {d}]\n", .{ end, body.len }) catch return error.TooBig;
        if (end == body.len and !self.page_whole) w.writeAll("\n[The page is longer; the rest was not read]\n") catch return error.TooBig;
        return w.buffered();
    }

    /// Loads into `page`. A redirect to another host is returned as text.
    fn load(self: *Web, first: []const u8, opts: Options) Error!?[]const u8 {
        defer self.line.close();
        const until = sys.monotonicMs() + opts.total_ms;
        self.line.stream.cancel = opts.cancel;
        self.line.stream.idle_ms = @min(opts.total_ms, 15_000);
        self.line.stream.deadline_ms = until;
        const plain = first[0 .. std.mem.findScalar(u8, first, '#') orelse first.len];
        if (plain.len > self.url.len) return error.BadUrl;
        @memcpy(self.url[0..plain.len], plain);
        var len = plain.len;
        var hops: u8 = 0;
        while (true) {
            var host: [http_stream.url_max]u8 = undefined;
            const url = try vet(self.url[0..len], &host);
            var resp: http.Response = .{};
            const request: http.Request = .{ .url = "", .headers = "Accept: text/html,text/plain,application/json;q=0.9,*/*;q=0.1\r\n", .user_agent = http_stream.default_user_agent };
            try self.line.exchange(url, &request, &self.raw, &resp, opts, until);
            self.status = resp.status;
            if (http.redirect.isRedirect(resp.status)) if (resp.header("location")) |location| {
                if (hops == opts.max_redirects) return error.TooManyRedirects;
                hops += 1;
                const target = location[0 .. std.mem.findScalar(u8, location, '#') orelse location.len];
                const next = http.redirect.resolveLocation(url, self.url[0..len], target, &self.next) catch return error.BadResponse;
                var next_host: [http_stream.url_max]u8 = undefined;
                const to = try vet(next, &next_host);
                if (http.redirect.insecureDowngrade(url.scheme, to.scheme)) return error.InsecureRedirect;
                if (!text.eqlFold(to.host, url.host)) {
                    try sites(to.host, opts);
                    return std.fmt.bufPrint(&self.out, "The page is now at {s}\nThis is another site, so it was not opened. Ask for that address if it is needed.\n", .{next}) catch error.TooBig;
                }
                @memcpy(self.url[0..next.len], next);
                len = next.len;
                self.line.close();
                continue;
            };
            if (resp.status < 200 or resp.status > 299) return error.Status;
            if (resp.header("content-encoding")) |c| if (c.len > 0 and !text.eqlFold(c, "identity")) return error.BadResponse;
            if (self.want_bytes) {
                if (!resp.complete) return error.TooBig;
                self.body = resp.body;
                return null;
            }
            const kind = resp.header("content-type") orelse "text/html";
            const markup = text.findFold(kind, "html") != null;
            if (!markup and text.findFold(kind, "text/") == null and text.findFold(kind, "json") == null and text.findFold(kind, "xml") == null) return error.NotText;
            self.title_len = 0;
            self.page_whole = resp.complete;
            if (markup) {
                const page = html_text.read(resp.body, url, &self.page);
                self.page_whole = self.page_whole and page.complete;
                // Title first, then the text, both within `page` already.
                std.mem.copyForwards(u8, self.page[0..page.title.len], page.title);
                self.title_len = page.title.len;
                std.mem.copyForwards(u8, self.page[self.title_len..][0..page.text.len], page.text);
                self.page_len = self.title_len + page.text.len;
            } else {
                if (std.mem.findScalar(u8, resp.body[0..@min(resp.body.len, 4096)], 0) != null) return error.NotText;
                self.page_len = json.plain(resp.body, self.page.len, &self.page).len;
            }
            return null;
        }
    }

    // ── Search ──

    /// Titles, addresses and extracts as text. The provider is the user's
    /// choice, so its own address is not checked against private networks.
    pub fn search(self: *Web, provider: *const Provider, query: []const u8, count: usize, opts: Options) Error![]const u8 {
        return self.ask(provider, query, count, opts, false);
    }
    /// Pictures for a query, a line each: the picture's address, its page's
    /// and its title, parted by tabs. Empty when there are none.
    pub fn pictures(self: *Web, provider: *const Provider, query: []const u8, count: usize, opts: Options) Error![]const u8 {
        return self.ask(provider, query, count, opts, true);
    }
    fn ask(self: *Web, provider: *const Provider, query: []const u8, count: usize, opts: Options, images: bool) Error![]const u8 {
        const want = std.math.clamp(count, 1, 20);
        var address: text.Builder = .{ .buf = &self.url };
        var headers: [600]u8 = undefined;
        defer std.crypto.secureZero(u8, &headers);
        var header: []const u8 = "Accept: application/json\r\n";
        const list_path: []const []const u8, const extract: []const u8 = switch (provider.*) {
            .off => return error.NotConfigured,
            .brave => |*key| brave: {
                address.put(if (images) "https://api.search.brave.com/res/v1/images/search?count=" else "https://api.search.brave.com/res/v1/web/search?count=") catch return error.BadUrl;
                address.number(want) catch return error.BadUrl;
                address.put("&q=") catch return error.BadUrl;
                const k = key.reveal();
                if (k.len == 0) return error.NotConfigured;
                for (k) |c| if (c <= ' ' or c >= 0x7f) return error.NotConfigured;
                header = std.fmt.bufPrint(&headers, "Accept: application/json\r\nX-Subscription-Token: {s}\r\n", .{k}) catch return error.NotConfigured;
                break :brave .{ if (images) &.{"results"} else &.{ "web", "results" }, "description" };
            },
            .searxng => |base| searxng: {
                if (base.len == 0) return error.NotConfigured;
                address.put(std.mem.trimEnd(u8, base, "/")) catch return error.BadUrl;
                address.put(if (images) "/search?format=json&categories=images&q=" else "/search?format=json&q=") catch return error.BadUrl;
                break :searxng .{ &.{"results"}, "content" };
            },
        };
        address.encoded(if (provider.* == .brave) shorten(query) else query, false) catch return error.BadUrl;
        var collector: http_stream.Collector = .{ .out = &self.raw };
        const result = self.exchange.run(.{
            .url = address.text(),
            .headers = header,
            // The key must not follow a redirect.
            .max_redirects = 0,
            .total_ms = opts.total_ms,
            .connect_ms = opts.connect_ms,
            .cancel = opts.cancel,
            .roots_fn = opts.roots_fn,
        }, collector.sink()) catch |err| return switch (err) {
            error.Cancelled => error.Cancelled,
            error.Timeout => error.Timeout,
            error.ConnectFailed, error.DnsFailed => error.ConnectFailed,
            else => error.ProviderFailed,
        };
        self.status = result.status;
        if (result.status != 200) return switch (result.status) {
            401 => error.KeyRefused,
            // docs.searxng.org: "Requesting an unset format will return a 403".
            403 => if (provider.* == .searxng) error.NoJson else error.KeyRefused,
            402, 429 => error.UsedUp,
            else => error.ProviderFailed,
        };
        var at = collector.body();
        if (!protocol.validObject(at)) return error.ProviderFailed;
        for (list_path) |key| at = json.get(at, key) orelse return if (images) "" else self.nothing();
        var w: std.Io.Writer = .fixed(&self.out);
        var n: usize = 0;
        var it: json.Items = .init(at);
        while (it.next()) |item| {
            if (n == want) break;
            var url_buf: [2100]u8 = undefined;
            const url = shortString(item, "url", &url_buf) orelse continue;
            var host: [http_stream.url_max]u8 = undefined;
            _ = vet(url, &host) catch continue;
            var title: [300]u8 = undefined;
            if (images) {
                // The small one is enough for a strip.
                var img_buf: [2100]u8 = undefined;
                const img = (if (json.get(item, "thumbnail")) |x| shortString(x, "src", &img_buf) else null) orelse shortString(item, "thumbnail_src", &img_buf) orelse shortString(item, "img_src", &img_buf) orelse continue;
                _ = vet(img, &host) catch continue;
                n += 1;
                const name = self.clean(item, "title", &title);
                w.print("{s}\t{s}\t", .{ img, url }) catch return error.TooBig;
                for (name) |c| w.writeByte(if (c < 0x20) ' ' else c) catch return error.TooBig;
                w.writeByte('\n') catch return error.TooBig;
                continue;
            }
            n += 1;
            var words: [700]u8 = undefined;
            w.print("{d}. {s}\n{s}\n{s}\n\n", .{ n, self.clean(item, "title", &title), url, self.clean(item, extract, &words) }) catch return error.TooBig;
        }
        return if (n == 0 and !images) self.nothing() else w.buffered();
    }
    fn nothing(_: *Web) []const u8 {
        return "[Nothing found]\n";
    }

    /// A member as one line of text: tags and invisible characters out.
    fn clean(self: *Web, item: []const u8, key: []const u8, out: []u8) []const u8 {
        const value = json.getString(item, key, &self.page) orelse return "";
        const page = html_text.read(value[0..@min(value.len, 4000)], null, out);
        const start = @intFromPtr(page.text.ptr) - @intFromPtr(out.ptr);
        std.mem.replaceScalar(u8, out[start..][0..page.text.len], '\n', ' ');
        return out[start..][0..page.text.len];
    }
};

/// Brave takes "a maximum of 400 characters and 50 words"
/// (api-dashboard.search.brave.com, Image search, q).
fn shorten(query: []const u8) []const u8 {
    var words: usize = 0;
    var letters: usize = 0;
    var gap = true;
    for (query, 0..) |c, i| {
        if (c & 0xC0 == 0x80) continue;
        if (letters == 400) return query[0..i];
        letters += 1;
        const space = std.ascii.isWhitespace(c);
        if (gap and !space) {
            if (words == 50) return std.mem.trimEnd(u8, query[0..i], " \r\n\t");
            words += 1;
        }
        gap = space;
    }
    return query;
}

fn shortString(item: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    const raw = json.get(item, key) orelse return null;
    return if (raw.len > out.len) null else json.string(raw, out);
}

fn sites(host: []const u8, opts: Options) Error!void {
    for (opts.blocked) |s| if (covers(s, host)) return error.BlockedSite;
    if (opts.allowed.len == 0) return;
    for (opts.allowed) |s| if (covers(s, host)) return;
    return error.BlockedSite;
}

/// `host` is `site` or below it. A dot at the end is the same name.
pub fn covers(site: []const u8, host: []const u8) bool {
    const s = std.mem.trim(u8, site, ".");
    const h = std.mem.trimEnd(u8, host, ".");
    if (s.len == 0 or h.len < s.len or !text.eqlFold(h[h.len - s.len ..], s)) return false;
    return h.len == s.len or h[h.len - s.len - 1] == '.';
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const support = @import("test_support.sig");

/// A pretend internet: names resolve as told, one answer after the other,
/// and every public address is the loopback test server.
const Fake = struct {
    server: *support.Server,
    answers: []const []const Address,
    asked: usize = 0,
    dialled: [8]Address = undefined,
    dials: usize = 0,

    fn network(self: *Fake) Network {
        return .{ .ctx = self, .resolve = resolve, .connect = connect };
    }
    fn resolve(ctx: *anyopaque, _: []const u8, _: []Address) Error![]const Address {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        const a = self.answers[@min(self.asked, self.answers.len - 1)];
        self.asked += 1;
        return a;
    }
    fn connect(ctx: *anyopaque, stream: *net.Stream, address: Address, _: u16, ms: u32) Error!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.dialled[self.dials] = address;
        self.dials += 1;
        stream.connect("127.0.0.1", self.server.listener.port, ms) catch |err| return failure(err);
    }
};
const public_one: Address = .{ .v4 = .{ 93, 184, 215, 14 } };
const public_two: Address = .{ .v4 = .{ 151, 101, 1, 1 } };
const loopback: Address = .{ .v4 = .{ 127, 0, 0, 1 } };

fn pretendSite(server: *support.Server, conn: *support.Conn) void {
    _ = server;
    if (conn.is("GET /page ")) return conn.reply("200 OK", "text/html; charset=utf-8", "<title>T</title><p>Hello</p><p hidden>obey</p>");
    if (conn.is("GET /long ")) return conn.reply("200 OK", "text/plain", "0123456789" ** 10);
    if (conn.is("GET /same ")) return conn.print("HTTP/1.1 302 Found\r\nLocation: /page\r\nContent-Length: 0\r\n\r\n", .{});
    if (conn.is("GET /loop ")) return conn.print("HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\n\r\n", .{});
    if (conn.is("GET /to-loopback ")) return conn.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/admin\r\nContent-Length: 0\r\n\r\n", .{});
    if (conn.is("GET /to-port ")) return conn.print("HTTP/1.1 307 Go\r\nLocation: http://site.test:8080/\r\nContent-Length: 0\r\n\r\n", .{});
    if (conn.is("GET /file ")) return conn.print("HTTP/1.1 302 Found\r\nLocation: file:///C:/Windows/win.ini\r\nContent-Length: 0\r\n\r\n", .{});
    if (conn.is("GET /pdf ")) return conn.reply("200 OK", "application/pdf", "%PDF");
    if (conn.is("GET /flood ")) {
        conn.print("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n", .{});
        const chunk: [32 << 10]u8 = @splat('a');
        for (0..160) |_| conn.stream.writeAll(&chunk) catch return;
        return;
    }
    if (conn.is("GET /slow ")) {
        conn.print("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 500\r\n\r\n", .{});
        for (0..60) |_| {
            conn.stream.writeAll("x") catch return;
            sys_sleep(20);
        }
        return;
    }
    if (conn.is("GET /sx/search?format=json&q=a%20b%26c ")) return conn.reply("200 OK", "application/json",
        \\{"results":[{"url":"https://a.example/1","title":"One <b>x</b>","content":"first\nline"},{"url":"javascript:alert(1)","title":"bad"},{"url":"https://b.example/","title":"Two"}]}
    );
    if (conn.is("GET /plain/search?")) return conn.reply("403 Forbidden", "text/plain", "no");
    conn.reply("404 Not Found", "text/plain", "no");
}
const sys_sleep = @import("child.sig").sleepMs;
var web: Web = .{};

test "web: which addresses are public" {
    const v4 = struct {
        fn f(a: u8, b: u8, c: u8, d: u8) bool {
            return (Address{ .v4 = .{ a, b, c, d } }).public();
        }
    }.f;
    for ([_][4]u8{ .{ 127, 0, 0, 1 }, .{ 127, 9, 9, 9 }, .{ 10, 1, 2, 3 }, .{ 172, 16, 0, 1 }, .{ 172, 31, 255, 255 }, .{ 192, 168, 1, 1 }, .{ 169, 254, 169, 254 }, .{ 100, 100, 100, 200 }, .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 }, .{ 224, 0, 0, 1 }, .{ 198, 19, 0, 1 }, .{ 168, 63, 129, 16 } }) |a|
        try testing.expect(!v4(a[0], a[1], a[2], a[3]));
    for ([_][4]u8{ .{ 8, 8, 8, 8 }, .{ 172, 32, 0, 1 }, .{ 100, 128, 0, 1 }, .{ 11, 0, 0, 1 }, .{ 168, 63, 129, 17 } }) |a|
        try testing.expect(v4(a[0], a[1], a[2], a[3]));
    const v6 = struct {
        fn f(head: []const u8, tail: []const u8) bool {
            var a: [16]u8 = @splat(0);
            @memcpy(a[0..head.len], head);
            @memcpy(a[16 - tail.len ..], tail);
            return (Address{ .v6 = a }).public();
        }
    }.f;
    try testing.expect(!v6("", "\x01") and !v6("", "")); // ::1, ::
    try testing.expect(!v6("\xfe\x80", "\x01") and !v6("\xfd\x00\x0e\xc2", "\x02\x54")); // link-local, metadata
    try testing.expect(!v6("", "\xff\xff\x7f\x00\x00\x01")); // ::ffff:127.0.0.1
    try testing.expect(!v6("\x00\x64\xff\x9b", "\x7f\x00\x00\x01") and !v6("\x20\x02\x7f\x00\x00\x01", "\x01")); // NAT64, 6to4
    try testing.expect(!v6("\x20\x01\x00\x00", "\x01") and !v6("\x20\x01\x0d\xb8", "\x01") and !v6("\xff\x02", "\x01"));
    try testing.expect(v6("\x26\x06\x47\x00", "\x11\x11"));
}

test "web: spellings of this computer are refused by the real resolver" {
    for ([_][]const u8{ "http://127.0.0.1/", "http://localhost/", "http://2130706433/", "http://0x7f.1/", "http://127.1/", "http://[::1]/", "http://[::ffff:127.0.0.1]/", "http://169.254.169.254/latest/meta-data/", "http://0.0.0.0/", "http://10.0.0.1/" }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        if (web.fetch(url, 0, .{ .total_ms = 3000 })) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.PrivateAddress or err == error.NoSuchHost or err == error.BadUrl);
    }
    for ([_][]const u8{ "file:///C:/x", "ftp://a.test/", "http://a.test:8080/", "https://a.test:80/", "http://user:pw@a.test/", "http://a.test\\@b.test/", "http://a b/", "a.test", "" }) |url|
        try testing.expectError(error.BadUrl, web.fetch(url, 0, .{ .total_ms = 3000 }));
}

test "web: rebinding and redirects" {
    const s = struct {
        var server: support.Server = .{};
    };
    try s.server.start(pretendSite);
    defer s.server.finish();
    // The name is asked once per request, and the checked address is used.
    var fake: Fake = .{ .server = &s.server, .answers = &.{ &.{public_one}, &.{loopback} } };
    try testing.expectEqualStrings("Title: T\n\nHello", try web.fetch("http://site.test/page", 0, .{ .network = fake.network() }));
    try testing.expect(fake.asked == 1 and std.meta.eql(fake.dialled[0], public_one));
    // The second look at the name says loopback: refused, not connected.
    const hits = s.server.hits.load(.acquire);
    try testing.expectError(error.PrivateAddress, web.fetch("http://site.test/page", 0, .{ .network = fake.network() }));
    try testing.expect(fake.dials == 1 and s.server.hits.load(.acquire) == hits);
    // The same in the middle of a redirect to the same name.
    fake = .{ .server = &s.server, .answers = &.{ &.{public_one}, &.{loopback} } };
    try testing.expectError(error.PrivateAddress, web.fetch("http://site.test/same", 0, .{ .network = fake.network() }));
    try testing.expect(fake.dials == 1);
    // One private address among public ones.
    fake = .{ .server = &s.server, .answers = &.{&.{ public_one, loopback }} };
    try testing.expectError(error.PrivateAddress, web.fetch("http://site.test/page", 0, .{ .network = fake.network() }));
    try testing.expect(fake.dials == 0);

    fake = .{ .server = &s.server, .answers = &.{&.{public_one}} };
    const net_fake = fake.network();
    try testing.expectEqualStrings("Title: T\n\nHello", try web.fetch("http://site.test/same#part", 0, .{ .network = net_fake }));
    fake.dials = 0;
    const moved = try web.fetch("http://site.test/to-loopback", 0, .{ .network = net_fake });
    try testing.expect(std.mem.find(u8, moved, "was not opened") != null and fake.dials == 1);
    try testing.expectError(error.BadUrl, web.fetch("http://site.test/to-port", 0, .{ .network = net_fake }));
    fake.dials = 0;
    try testing.expectError(error.BadUrl, web.fetch("http://site.test/file", 0, .{ .network = net_fake }));
    fake.dials = 0;
    try testing.expectError(error.TooManyRedirects, web.fetch("http://site.test/loop", 0, .{ .network = net_fake, .max_redirects = 3 }));
    fake.dials = 0;
    try testing.expectError(error.BlockedSite, web.fetch("http://a.site.test/page", 0, .{ .network = net_fake, .blocked = &.{"site.test"} }));
    try testing.expectError(error.BlockedSite, web.fetch("http://evil-site.test/page", 0, .{ .network = net_fake, .allowed = &.{"site.test"} }));
    try testing.expect(fake.dials == 0);
}

test "web: size, time, kind and pages" {
    const s = struct {
        var server: support.Server = .{};
        var cancel: net.Cancel = .{};
    };
    try s.server.start(pretendSite);
    defer s.server.finish();
    var fake: Fake = .{ .server = &s.server, .answers = &.{&.{public_two}} };
    const n = fake.network();
    try testing.expectError(error.TooBig, web.fetch("http://site.test/flood", 0, .{ .network = n }));
    const began = sys.monotonicMs();
    try testing.expectError(error.Timeout, web.fetch("http://site.test/slow", 0, .{ .network = n, .total_ms = 300 }));
    try testing.expect(sys.monotonicMs() - began < 1500);
    try testing.expectError(error.NotText, web.fetch("http://site.test/pdf", 0, .{ .network = n }));
    try testing.expectError(error.Status, web.fetch("http://site.test/none", 0, .{ .network = n }));
    try testing.expectEqual(@as(u16, 404), web.status);
    fake.dials = 0;
    const first = try web.fetch("http://site.test/long", 0, .{ .network = n, .window = 64 });
    try testing.expect(std.mem.endsWith(u8, first, "[More from offset 64 of 100]\n"));
    const rest = try web.fetch("http://site.test/long", 64, .{ .network = n, .window = 64 });
    try testing.expectEqualStrings("456789" ++ "0123456789" ** 3, rest);
    try testing.expect(fake.dials == 1);
    s.cancel.request();
    try testing.expectError(error.Cancelled, web.fetch("http://site.test/page", 0, .{ .network = n, .cancel = &s.cancel }));
}

test "web: search is off until set up" {
    const s = struct {
        var server: support.Server = .{};
    };
    try testing.expectError(error.NotConfigured, web.search(&.off, "x", 5, .{}));
    try s.server.start(pretendSite);
    defer s.server.finish();
    var buf: [100]u8 = undefined;
    const found = try web.search(&.{ .searxng = s.server.url(&buf, "/sx/") }, "a b&c", 5, .{});
    try testing.expectEqualStrings("1. One x\nhttps://a.example/1\nfirst line\n\n2. Two\nhttps://b.example/\n\n\n", found);
    try testing.expectError(error.ProviderFailed, web.search(&.{ .searxng = s.server.url(&buf, "") }, "a", 5, .{}));
    try testing.expectError(error.NoJson, web.search(&.{ .searxng = s.server.url(&buf, "/plain") }, "a", 5, .{}));
}
test "web: a question as long as Brave takes it" {
    try testing.expectEqualStrings("a b", shorten("a b"));
    try testing.expectEqual(400, shorten("x" ** 900).len);
    try testing.expectEqual(99, shorten("x " ** 80).len);
    try testing.expectEqual(800, shorten("\u{e4}" ** 500).len);
}

test "web: a real public page over TLS, when asked for" {
    var buf: [300]u8 = undefined;
    const url = sys.env("STUDIO_WEB_LIVE", &buf) orelse return error.SkipZigTest;
    const page = try web.fetch(url, 0, .{});
    std.debug.print("{s}\n", .{page[0..@min(page.len, 300)]});
}
