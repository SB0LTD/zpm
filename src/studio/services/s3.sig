//! Reading from Amazon S3 and stores that speak like it: the list of a
//! bucket and one object into a file. Requests are signed (Signature
//! Version 4); the secret key itself is never sent.
const std = @import("std");
const http = @import("http_stream.sig");
const text = @import("text.sig");
const sys = @import("sys.sig");
const db_file = @import("db_file");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha = std.crypto.hash.sha2.Sha256;

pub const Error = error{
    InvalidPlace,
    /// The keys are not known, or the time of this computer is wrong.
    Refused,
    /// These keys may not read there.
    NotAllowed,
    /// No such bucket or object.
    NotFound,
    /// The bucket is in another region.
    OtherRegion,
    Busy,
    Unreachable,
    TimedOut,
    Cancelled,
    BadAnswer,
    AnswerTooLarge,
    RowsFull,
    TextFull,
    /// The disk, not the store.
    FileFailed,
};
pub const Place = struct {
    bucket: []const u8,
    region: []const u8 = "us-east-1",
    /// "https://host[:port]" of another store; empty: Amazon.
    endpoint: []const u8 = "",
    key: []const u8,
    secret: []const u8,
    /// With keys for a while only.
    session: []const u8 = "",
};
pub const Object = struct { name: []const u8, size: u64 };

/// Why this can not be a place, or null.
pub fn problem(p: *const Place) ?[]const u8 {
    if (p.bucket.len < 3 or p.bucket.len > 63) return "The name of a bucket has 3 to 63 letters.";
    for (p.bucket) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '.') return "The name of a bucket has small letters, digits, - and dots.";
    if (std.mem.find(u8, p.bucket, "..") != null or !std.ascii.isAlphanumeric(p.bucket[0])) return "The name of a bucket has small letters, digits, - and dots.";
    if (p.region.len == 0 or p.region.len > 40) return "A region is a word such as us-east-1.";
    for (p.region) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return "A region is a word such as us-east-1.";
    for (p.key) |c| if (!std.ascii.isAlphanumeric(c)) return "An access key has letters and digits only.";
    if (p.key.len < 3 or p.key.len > 128) return "The access key is missing.";
    if (p.secret.len == 0 or p.secret.len > 200) return "The secret key is missing.";
    for (p.session) |c| if (c <= ' ' or c >= 0x7f) return "The session token has signs that it can not have.";
    if (p.endpoint.len != 0) {
        var host: [http.url_max]u8 = undefined;
        const u = http.parseUrl(p.endpoint, &host) catch return "The address begins with https:// and ends after the name.";
        if (u.scheme != .https and !std.mem.eql(u8, u.host, "127.0.0.1") and !std.mem.eql(u8, u.host, "localhost")) return "The address has to begin with https://";
        const after = std.mem.findPos(u8, p.endpoint, 0, "://").? + 3;
        if (std.mem.findAny(u8, p.endpoint[after..], "/?") != null) return "The address ends after the name: no folder and no question mark.";
    }
    return null;
}

pub const Client = struct {
    exchange: *http.Exchange,
    place: Place,
    /// Answers of the store.
    buffer: []u8,
    cancel: ?*const http.Cancel = null,
    len: usize = 0,
    status: u16 = 0,
    file: ?*db_file.File = null,
    file_failed: bool = false,
    got: u64 = 0,
    size: u64 = 0,
    progress: ?*const fn (ctx: ?*anyopaque, done: u64, total: u64) void = null,
    progress_ctx: ?*anyopaque = null,

    /// Objects whose names begin with `prefix`, as many as fit into `rows`;
    /// `more` says whether there are others.
    pub fn list(self: *Client, prefix: []const u8, rows: []Object, names: *text.Arena, more: *bool) Error![]Object {
        var n: usize = 0;
        more.* = false;
        var next_buf: [1200]u8 = undefined;
        var next: []const u8 = "";
        while (true) {
            var query_buf: [8000]u8 = undefined;
            var q: text.Builder = .{ .buf = &query_buf };
            // (in the order of their names, as the signature wants them)
            if (next.len != 0) {
                q.put("continuation-token=") catch return error.InvalidPlace;
                q.encoded(next, false) catch return error.InvalidPlace;
                q.put("&") catch return error.InvalidPlace;
            }
            q.put("list-type=2&max-keys=1000&prefix=") catch return error.InvalidPlace;
            q.encoded(prefix, false) catch return error.InvalidPlace;
            try self.ask("", q.text());
            const body = self.buffer[0..self.len];
            if (std.mem.find(u8, body, "<ListBucketResult") == null) return error.BadAnswer;
            var rest: []const u8 = body;
            while (element(rest, "Contents")) |x| {
                rest = x.after;
                const size = text.parseU64((element(x.inner, "Size") orelse return error.BadAnswer).inner) orelse return error.BadAnswer;
                const raw = (element(x.inner, "Key") orelse return error.BadAnswer).inner;
                if (n == rows.len) {
                    more.* = true;
                    return rows[0..n];
                }
                var name_buf: [1100]u8 = undefined;
                const name = plain(raw, &name_buf) orelse return error.BadAnswer;
                rows[n] = .{ .size = size, .name = names.add(name) catch {
                    more.* = true;
                    return rows[0..n];
                } };
                n += 1;
            }
            const cut = element(body, "IsTruncated") orelse return rows[0..n];
            if (!std.mem.eql(u8, cut.inner, "true")) return rows[0..n];
            next = plain((element(body, "NextContinuationToken") orelse return error.BadAnswer).inner, &next_buf) orelse return error.BadAnswer;
        }
    }

    /// One object into the open, empty `file`.
    pub fn fetch(self: *Client, name: []const u8, file: *db_file.File, size: u64) Error!void {
        self.file = file;
        self.file_failed = false;
        self.got = 0;
        self.size = size;
        defer self.file = null;
        try self.ask(name, "");
        if (self.got != size) return error.BadAnswer;
    }

    fn ask(self: *Client, name: []const u8, query: []const u8) Error!void {
        if (problem(&self.place) != null) return error.InvalidPlace;
        const p = &self.place;
        var base_buf: [400]u8 = undefined;
        // Names with dots do not fit into Amazon's certificate as a part of
        // the host; others are asked the newer way.
        const in_path = p.endpoint.len != 0 or std.mem.findScalar(u8, p.bucket, '.') != null;
        const base = if (p.endpoint.len != 0) p.endpoint else (if (in_path) std.fmt.bufPrint(&base_buf, "https://s3.{s}.amazonaws.com", .{p.region}) else std.fmt.bufPrint(&base_buf, "https://{s}.s3.{s}.amazonaws.com", .{ p.bucket, p.region })) catch return error.InvalidPlace;
        var path_buf: [4096]u8 = undefined;
        var path: text.Builder = .{ .buf = &path_buf };
        path.put("/") catch unreachable;
        if (in_path) {
            path.put(p.bucket) catch return error.InvalidPlace;
            if (name.len != 0) path.put("/") catch return error.InvalidPlace;
        }
        path.encoded(name, true) catch return error.InvalidPlace;

        var date: [16]u8 = undefined;
        stamp(@intCast(@max(0, sys.unixSeconds())), &date);
        const host = base[std.mem.find(u8, base, "://").? + 3 ..];
        var word_buf: [700]u8 = undefined;
        const word = authorization(p, host, path.text(), query, &date, &word_buf) orelse return error.InvalidPlace;
        var url_buf: [http.url_max]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "{s}{s}{s}{s}", .{ base, path.text(), if (query.len != 0) "?" else "", query }) catch return error.InvalidPlace;
        var head_buf: [6000]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buf, "x-amz-content-sha256: UNSIGNED-PAYLOAD\r\nx-amz-date: {s}\r\n{s}{s}{s}", .{ &date, if (p.session.len != 0) "x-amz-security-token: " else "", p.session, if (p.session.len != 0) "\r\n" else "" }) catch return error.InvalidPlace;
        self.len = 0;
        self.status = 0;
        _ = self.exchange.run(.{
            .url = url,
            .headers = head,
            .bearer_word = "AWS4-HMAC-SHA256",
            .bearer = word,
            .cancel = self.cancel,
            // The signature is for this address and no other.
            .show_redirect = true,
        }, .{ .ctx = self, .on_head = onHead, .on_data = onData }) catch |err| return switch (err) {
            error.Stopped => if (self.file_failed) error.FileFailed else error.AnswerTooLarge,
            error.Cancelled => error.Cancelled,
            error.Timeout => error.TimedOut,
            error.InvalidUrl, error.InsecureUrl, error.InvalidHeader => error.InvalidPlace,
            error.DnsFailed, error.ConnectFailed, error.SendFailed, error.RecvFailed, error.Truncated, error.TlsFailed, error.CertificateInvalid => error.Unreachable,
            else => error.BadAnswer,
        };
        if (self.status == 200) return;
        const code = if (element(self.buffer[0..self.len], "Code")) |c| c.inner else "";
        if (self.status / 100 == 3 or std.mem.eql(u8, code, "AuthorizationHeaderMalformed")) return error.OtherRegion;
        return switch (self.status) {
            403 => if (std.mem.eql(u8, code, "AccessDenied")) error.NotAllowed else error.Refused,
            400, 401 => error.Refused,
            404 => error.NotFound,
            429, 500...599 => error.Busy,
            else => error.BadAnswer,
        };
    }
    fn onHead(ctx: *anyopaque, head: *const http.Response) bool {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.status = head.status;
        return true;
    }
    fn onData(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (self.file) |f| if (self.status == 200) {
            if (self.got + bytes.len > self.size) return false;
            f.appendAll(bytes) catch {
                self.file_failed = true;
                return false;
            };
            self.got += bytes.len;
            if (self.progress) |say| say(self.progress_ctx, self.got, self.size);
            return true;
        };
        if (bytes.len > self.buffer.len - self.len) return false;
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        return true;
    }
};

/// 20130524T000000Z
fn stamp(seconds: u64, out: *[16]u8) void {
    const s: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = s.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = s.getDaySeconds();
    _ = std.fmt.bufPrint(out, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ day.year, month.month.numeric(), month.day_index + 1, clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute() }) catch unreachable;
}
/// What follows "AWS4-HMAC-SHA256" in the header.
fn authorization(p: *const Place, host: []const u8, path: []const u8, query: []const u8, date: *const [16]u8, out: []u8) ?[]const u8 {
    const names = if (p.session.len != 0) "host;x-amz-content-sha256;x-amz-date;x-amz-security-token" else "host;x-amz-content-sha256;x-amz-date";
    var sum: [32]u8 = undefined;
    var h = Sha.init(.{});
    for ([_][]const u8{ "GET\n", path, "\n", query, "\nhost:", host, "\nx-amz-content-sha256:UNSIGNED-PAYLOAD\nx-amz-date:", date, "\n" }) |x| h.update(x);
    if (p.session.len != 0) for ([_][]const u8{ "x-amz-security-token:", p.session, "\n" }) |x| h.update(x);
    for ([_][]const u8{ "\n", names, "\nUNSIGNED-PAYLOAD" }) |x| h.update(x);
    h.final(&sum);
    var words: [300]u8 = undefined;
    const digits = std.fmt.bytesToHex(sum, .lower);
    const day = date[0..8];
    const to_sign = std.fmt.bufPrint(&words, "AWS4-HMAC-SHA256\n{s}\n{s}/{s}/s3/aws4_request\n{s}", .{ date, day, p.region, &digits }) catch return null;
    var first: [204]u8 = undefined;
    defer std.crypto.secureZero(u8, &first);
    var k: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &k);
    Hmac.create(&k, day, std.fmt.bufPrint(&first, "AWS4{s}", .{p.secret}) catch return null);
    for ([_][]const u8{ p.region, "s3", "aws4_request" }) |x| {
        const last = k;
        Hmac.create(&k, x, &last);
    }
    Hmac.create(&sum, to_sign, &k);
    const signature = std.fmt.bytesToHex(sum, .lower);
    return std.fmt.bufPrint(out, "Credential={s}/{s}/{s}/s3/aws4_request,SignedHeaders={s},Signature={s}", .{ p.key, day, p.region, names, &signature }) catch null;
}

/// The first <name>..</name>, which has no attributes in these answers.
fn element(xml: []const u8, comptime name: []const u8) ?struct { inner: []const u8, after: []const u8 } {
    const from = (std.mem.find(u8, xml, "<" ++ name ++ ">") orelse return null) + name.len + 2;
    const end = std.mem.findPos(u8, xml, from, "</" ++ name ++ ">") orelse return null;
    return .{ .inner = xml[from..end], .after = xml[end..] };
}
fn plain(raw: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        var c = raw[i];
        var used: usize = 1;
        if (c == '&') for ([_]struct { []const u8, u8 }{ .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' }, .{ "&#39;", '\'' }, .{ "&#34;", '"' } }) |x| if (std.mem.startsWith(u8, raw[i..], x[0])) {
            c = x[1];
            used = x[0].len;
        };
        if (n == out.len) return null;
        out[n] = c;
        n += 1;
        i += used;
    }
    return out[0..n];
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const example: Place = .{ .bucket = "examplebucket", .key = "AKIAIOSFODNN7EXAMPLE", .secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY" };
test "s3: signatures as another program makes them" {
    var out: [700]u8 = undefined;
    const host = "examplebucket.s3.us-east-1.amazonaws.com";
    const a = authorization(&example, host, "/", "list-type=2&max-keys=1000&prefix=data%2Fa%20b", "20130524T000000Z", &out).?;
    try testing.expectEqualStrings("Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,SignedHeaders=host;x-amz-content-sha256;x-amz-date,Signature=5f4fb4f3c001068723038b28b7aa226a63238dce6fc33774dd1d9710c0cc696b", a);
    var p = example;
    p.session = "tok";
    const b = authorization(&p, host, "/data/a%20b.csv", "", "20130524T000000Z", &out).?;
    try testing.expect(std.mem.endsWith(u8, b, "x-amz-security-token,Signature=2d8cbf94338948d48f1dd5d4875c9a52603dc3e3f79642997caa3b3245c450fa"));
    var date: [16]u8 = undefined;
    stamp(1369353600, &date);
    try testing.expectEqualStrings("20130524T000000Z", &date);
}
test "s3: which places there can be" {
    try testing.expectEqual(null, problem(&example));
    var p = example;
    p.endpoint = "http://127.0.0.1:9000";
    try testing.expectEqual(null, problem(&p));
    for ([_][]const u8{ "http://store.example", "https://store.example/a", "store.example" }) |x| {
        p.endpoint = x;
        try testing.expect(problem(&p) != null);
    }
    p = example;
    for ([_][]const u8{ "", "ab", "A-bucket", "a..b", "a/b", "-ab" }) |x| {
        p.bucket = x;
        try testing.expect(problem(&p) != null);
    }
}
const support = @import("test_support.sig");
const Seen = struct {
    var server: support.Server = .{};
    var ex: http.Exchange = .{};
    var buffer: [16 << 10]u8 = undefined;
    fn handler(_: *support.Server, c: *support.Conn) void {
        if (!std.mem.startsWith(u8, c.header("authorization") orelse "", "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/")) return c.send("HTTP/1.1 403 X\r\nContent-Length: 0\r\n\r\n");
        if (c.is("GET /examplebucket?continuation-token=n%2F1&list-type=2")) return c.ok("<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>c.csv</Key><Size>7</Size></Contents></ListBucketResult>");
        if (c.is("GET /examplebucket?list-type=2&max-keys=1000&prefix=a%2F ")) return c.ok("<?xml version=\"1.0\"?><ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>n/1</NextContinuationToken><Contents><Key>a &amp; b.jsonl</Key><Size>12</Size></Contents></ListBucketResult>");
        const no = "<Error><Code>AccessDenied</Code></Error>";
        c.print("HTTP/1.1 403 X\r\nContent-Length: {d}\r\n\r\n{s}", .{ no.len, no });
    }
};
test "s3: the list, page by page" {
    try Seen.server.start(Seen.handler, null);
    defer Seen.server.finish();
    var url: [64]u8 = undefined;
    var c: Client = .{ .exchange = &Seen.ex, .buffer = &Seen.buffer, .place = example };
    c.place.endpoint = Seen.server.url(&url, "");
    var rows: [4]Object = undefined;
    var store: [200]u8 = undefined;
    var names: text.Arena = .{ .buf = &store };
    var more = true;
    const got = try c.list("a/", &rows, &names, &more);
    try testing.expectEqual(2, got.len);
    try testing.expect(!more);
    try testing.expectEqualStrings("a & b.jsonl", got[0].name);
    try testing.expectEqual(7, got[1].size);
    try testing.expectError(error.NotAllowed, c.list("other", &rows, &names, &more));
}
