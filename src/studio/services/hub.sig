//! Hugging Face public API: search, one repository, its files, its card, and
//! the access token check. Answers go into caller rows and a caller text
//! store; nothing is cached or written to disk here.
//!
//! Failures are told apart so the screen can offer the right action: no
//! token, refused token, gated (never asked / waiting / turned down), private
//! or missing, rate limited, offline, too slow. Server messages never contain
//! our request headers, and `Detail` never holds the token.
const std = @import("std");
const json = @import("json_pull");
const http = @import("http_stream.sig");
const text = @import("text.sig");
const gguf_name = @import("gguf_name.sig");

pub const Error = error{
    /// The repository is gated and no token is set.
    TokenRequired,
    /// The Hub refused the token itself.
    TokenRejected,
    /// Gated, and this account has not asked for access.
    GatedNotRequested,
    /// Access was requested and awaits the authors.
    GatedPending,
    /// The authors turned the request down, or the account is not on the list.
    GatedDenied,
    /// Missing, or private and invisible to this account: the Hub does not say which.
    NotFoundOrPrivate,
    /// The repository is there but not this revision or file.
    NotFound,
    /// Taken down by the Hub.
    Disabled,
    RateLimited,
    ServerError,
    /// No name resolution: most likely no network.
    Offline,
    Unreachable,
    TimedOut,
    TlsFailed,
    Cancelled,
    /// The answer does not fit the buffer given to `Client`.
    AnswerTooLarge,
    /// `rows` is full or the text store is.
    RowsFull,
    TextFull,
    BadAnswer,
    InvalidRepoId,
    InvalidRequest,
};

/// More about the last failure.
pub const Detail = struct {
    status: u16 = 0,
    /// Seconds the server asked us to wait (rate limits).
    retry_after_s: u32 = 0,
    message_buf: [240]u8 = undefined,
    message_len: usize = 0,

    /// The server's explanation, cut to fit; may be empty.
    pub fn message(self: *const Detail) []const u8 {
        return self.message_buf[0..self.message_len];
    }
};

pub const Kind = enum { model, dataset };
pub const Gate = enum { none, automatic, manual };
pub const Sort = enum { trending, downloads, likes, created, modified };

pub const Query = struct {
    search: []const u8 = "",
    author: []const u8 = "",
    /// Hub tags; all must match ("gguf", "text-generation", "license:mit",
    /// "modality:audio", "size_categories:1K<n<10K").
    filters: []const []const u8 = &.{},
    sort: Sort = .trending,
    ascending: bool = false,
    limit: u16 = 48,
};

pub const Repo = struct {
    id: []const u8,
    downloads: u64 = 0,
    likes: u64 = 0,
    created_s: ?i64 = null,
    modified_s: ?i64 = null,
    gate: Gate = .none,
    private: bool = false,
    /// The commit the default branch points at.
    commit: []const u8 = "",
    pipeline: []const u8 = "",
    library: []const u8 = "",
    license: []const u8 = "",
    base_model: []const u8 = "",
    /// Newline-separated.
    tags: []const u8 = "",
    parameters: ?u64 = null,
    context_length: ?u64 = null,
    architecture: []const u8 = "",
    gguf: bool = false,
    safetensors: bool = false,
    mlx: bool = false,

    pub fn hasTag(self: *const Repo, tag: []const u8) bool {
        var it = std.mem.splitScalar(u8, self.tags, '\n');
        while (it.next()) |t| if (text.eqlFold(t, tag)) return true;
        return false;
    }
};

pub const Digest = union(enum) {
    none,
    /// SHA-256 of the contents (large files).
    sha256: [32]u8,
    /// Git blob id: SHA-1 over "blob <size>\x00" and the contents (small files).
    git_sha1: [20]u8,
};

pub const File = struct {
    path: []const u8,
    size: u64,
    digest: Digest = .none,
    /// The hub's own scan calls it unsafe (`Client.markUnsafe`).
    flagged: bool = false,
};

/// Where the next page starts; `more` is false on the last one.
pub const Page = struct {
    url: [2048]u8 = undefined,
    len: usize = 0,

    pub fn more(self: *const Page) bool {
        return self.len > 0;
    }
};

pub const Identity = struct {
    /// Account name.
    name: []const u8,
};

pub const RepoRef = struct { kind: Kind, id: []const u8 };

/// Accepts "owner/name", "name", and pasted Hub page addresses.
pub fn parseRepoRef(input: []const u8) ?RepoRef {
    var s = std.mem.trim(u8, input, " \t\r\n\"'");
    var kind: Kind = .model;
    for ([_][]const u8{ "https://", "http://" }) |scheme| {
        if (std.mem.startsWith(u8, s, scheme)) s = s[scheme.len..];
    }
    for ([_][]const u8{ "www.huggingface.co/", "huggingface.co/", "hf.co/" }) |host| {
        if (std.mem.startsWith(u8, s, host)) s = s[host.len..];
    }
    if (std.mem.startsWith(u8, s, "datasets/")) {
        kind = .dataset;
        s = s["datasets/".len..];
    }
    if (std.mem.findAny(u8, s, "?#")) |i| s = s[0..i];
    // Keep owner/name; drop "/tree/main" and the like.
    var slashes: usize = 0;
    for (s, 0..) |c, i| if (c == '/') {
        slashes += 1;
        if (slashes == 2) {
            s = s[0..i];
            break;
        }
    };
    return if (validRepoId(s)) .{ .kind = kind, .id = s } else null;
}

pub fn validRepoId(id: []const u8) bool {
    if (id.len == 0 or id.len > 193) return false;
    var parts = std.mem.splitScalar(u8, id, '/');
    var n: usize = 0;
    while (parts.next()) |part| : (n += 1) {
        if (part.len == 0 or part.len > 96 or part[0] == '.' or part[0] == '-' or part[part.len - 1] == '.' or part[part.len - 1] == '-') return false;
        for (part, 0..) |c, i| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
            if (i > 0 and c == '.' and part[i - 1] == '.') return false;
        }
    }
    return n <= 2;
}

fn validRevision(rev: []const u8) bool {
    if (rev.len == 0 or rev.len > 128 or std.mem.find(u8, rev, "..") != null) return false;
    for (rev) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_./", c) == null) return false;
    return true;
}

pub const default_base = "https://huggingface.co";
pub const scope_base = "https://modelscope.cn";
/// Whether this address is ModelScope, which speaks its own way.
pub fn modelScope(base: []const u8) bool {
    return text.findFold(base, "modelscope") != null;
}

/// Why an address can not stand in for the Hub; null when it can. Plain http
/// is only for this computer: the exchange refuses it elsewhere as well.
pub fn addressProblem(address: []const u8) ?[]const u8 {
    var host: [http.url_max]u8 = undefined;
    if (address.len > 300) return "This address is too long.";
    const authority = (std.mem.find(u8, address, "://") orelse return "Begin with https://.") + 3;
    if (std.mem.findScalar(u8, address[authority..], '@') != null) return "The address must have no user name or password.";
    if (std.mem.findAny(u8, address, "?#") != null) return "The address must have no ? and no #.";
    const u = http.parseUrl(address, &host) catch return "This is not a web address.";
    if (u.host.len == 0) return "This is not a web address.";
    if (u.scheme == .https) return null;
    if (text.eqlFold(u.host, "localhost") or std.mem.eql(u8, u.host, "127.0.0.1")) return null;
    return "Use https://. Plain http is only for this computer.";
}
test "addresses that can stand in for the Hub" {
    for ([_][]const u8{ "https://hub.example.com", "https://a.b/models", "http://127.0.0.1:9000", "http://localhost" }) |ok| try std.testing.expectEqual(null, addressProblem(ok));
    for ([_][]const u8{ "", "hub.example.com", "ftp://a.b", "http://hub.example.com", "https://me:pw@a.b", "https://a.b?x=1", "https://", "https://a b" }) |bad| try std.testing.expect(addressProblem(bad) != null);
}

pub const Client = struct {
    exchange: *http.Exchange,
    /// Holds one whole answer; a page of 48 rows needs up to about 2 MB
    /// because the Hub includes chat templates in GGUF facts.
    buffer: []u8,
    /// Hub or mirror address without a trailing slash.
    base: []const u8 = default_base,
    token: []const u8 = "",
    cancel: ?*const http.Cancel = null,
    connect_ms: u32 = 10_000,
    idle_ms: u32 = 15_000,
    total_ms: u32 = 60_000,
    detail: Detail = .{},
    next_len: usize = 0,
    next_buf: [2048]u8 = undefined,
    /// The last search answer as it came, inside `buffer`: for `readSearch`.
    last: []const u8 = "",
    /// The last body was longer than the buffer.
    cut: bool = false,

    /// ModelScope answers other questions than the hub and its copies do.
    fn scope(self: *const Client) bool {
        return modelScope(self.base);
    }

    fn branch(self: *const Client, revision: []const u8) []const u8 {
        return if (self.scope() and std.mem.eql(u8, revision, "main")) "master" else revision;
    }

    // ── Search ──

    pub fn search(self: *Client, kind: Kind, query: Query, rows: []Repo, arena: *text.Arena, page: *Page) Error![]Repo {
        if (query.limit == 0 or query.limit > 1000) return error.InvalidRequest;
        var url_buf: [4096]u8 = undefined;
        var b: text.Builder = .{ .buf = &url_buf };
        if (self.scope()) return self.scopeSearch(&b, kind, query, 1, rows, arena, page);
        self.searchUrl(&b, kind, query) catch return error.InvalidRequest;
        return self.searchAt(b.text(), rows, arena, page);
    }

    /// The rows after `page`. Call only while `page.more()`.
    pub fn searchNext(self: *Client, rows: []Repo, arena: *text.Arena, page: *Page) Error![]Repo {
        if (!page.more()) return rows[0..0];
        const here = page.*;
        return self.searchAt(here.url[0..here.len], rows, arena, page);
    }

    fn searchUrl(self: *const Client, b: *text.Builder, kind: Kind, query: Query) text.Builder.Error!void {
        try b.put(self.base);
        try b.put(if (kind == .model) "/api/models?limit=" else "/api/datasets?limit=");
        try b.number(query.limit);
        try b.put("&sort=");
        try b.put(switch (query.sort) {
            .trending => "trendingScore",
            .downloads => "downloads",
            .likes => "likes",
            .created => "createdAt",
            .modified => "lastModified",
        });
        try b.put(if (query.ascending) "&direction=1" else "&direction=-1");
        if (query.search.len > 0) {
            try b.put("&search=");
            try b.encoded(query.search, false);
        }
        if (query.author.len > 0) {
            try b.put("&author=");
            try b.encoded(query.author, false);
        }
        for (query.filters) |f| {
            try b.put("&filter=");
            try b.encoded(f, false);
        }
        try expand(b, kind);
    }

    fn expand(b: *text.Builder, kind: Kind) text.Builder.Error!void {
        const both = [_][]const u8{ "downloads", "likes", "createdAt", "lastModified", "gated", "private", "sha", "tags" };
        for (both) |f| try expandOne(b, f);
        if (kind == .model) {
            for ([_][]const u8{ "pipeline_tag", "library_name", "gguf", "safetensors" }) |f| try expandOne(b, f);
        }
    }
    fn expandOne(b: *text.Builder, field: []const u8) text.Builder.Error!void {
        try b.put("&expand%5B%5D=");
        try b.put(field);
    }

    fn searchAt(self: *Client, url: []const u8, rows: []Repo, arena: *text.Arena, page: *Page) Error![]Repo {
        self.last = "";
        const body = try self.get(url, false);
        const out = try readSearch(body, rows, arena);
        if (self.scope()) self.scopeNext(url, out.len);
        self.takePage(page);
        self.last = body;
        return out;
    }
    /// The rows of a search answer that was kept.
    pub fn readSearch(body: []const u8, rows: []Repo, arena: *text.Arena) Error![]Repo {
        var r = json.Reader.init(body);
        var first = r.next();
        // ModelScope: {"data":{"models":[...]}}.
        if (first.kind == .begin_object) {
            first = r.findKey("data") orelse return error.BadAnswer;
            if (first.kind != .begin_object) return error.BadAnswer;
            first = r.findKey(if (std.mem.find(u8, body, "\"datasets\"") != null and std.mem.find(u8, body, "\"models\"") == null) "datasets" else "models") orelse return error.BadAnswer;
        }
        if (first.kind != .begin_array) return error.BadAnswer;
        var n: usize = 0;
        while (true) {
            const t = r.next();
            if (t.kind == .end_array) break;
            if (t.kind != .begin_object) return error.BadAnswer;
            if (n == rows.len) return error.RowsFull;
            rows[n] = try readRepo(&r, arena);
            n += 1;
        }
        return rows[0..n];
    }

    // ── One repository ──

    pub fn repo(self: *Client, kind: Kind, id: []const u8, arena: *text.Arena) Error!Repo {
        var url_buf: [2048]u8 = undefined;
        if (self.scope()) {
            var a = try self.repoUrl(&url_buf, "/openapi/v1", kind, id);
            var q = json.Reader.init(try self.get(a.text(), false));
            if (q.next().kind != .begin_object) return error.BadAnswer;
            const data = q.findKey("data") orelse return error.BadAnswer;
            if (data.kind != .begin_object) return error.BadAnswer;
            var out = try readRepo(&q, arena);
            // (it has branches here, "master" being the usual one)
            out.commit = "master";
            return out;
        }
        var b = try self.repoUrl(&url_buf, "/api", kind, id);
        b.put("?") catch return error.InvalidRequest;
        expand(&b, kind) catch return error.InvalidRequest;
        const body = try self.get(b.text(), false);
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return error.BadAnswer;
        return readRepo(&r, arena);
    }

    fn repoUrl(self: *const Client, buf: []u8, prefix: []const u8, kind: Kind, id: []const u8) Error!text.Builder {
        if (!validRepoId(id)) return error.InvalidRepoId;
        var b: text.Builder = .{ .buf = buf };
        b.put(self.base) catch return error.InvalidRequest;
        // "/.": the kind is named, without anything before it.
        if (!std.mem.eql(u8, prefix, "/.")) b.put(prefix) catch return error.InvalidRequest;
        // Pages of models have no prefix; the API always names the kind.
        b.put(if (kind == .dataset) "/datasets/" else if (prefix.len > 0) "/models/" else "/") catch return error.InvalidRequest;
        b.put(id) catch return error.InvalidRequest;
        return b;
    }

    /// Every file of `revision` with size and digest. Pass a commit id (see
    /// `Repo.commit`) so a later download cannot mix two versions.
    pub fn files(self: *Client, kind: Kind, id: []const u8, revision: []const u8, rows: []File, arena: *text.Arena) Error![]File {
        if (!validRevision(revision)) return error.InvalidRequest;
        var url_buf: [2048]u8 = undefined;
        if (self.scope()) return self.scopeFiles(&url_buf, kind, id, revision, rows, arena);
        var b = try self.repoUrl(&url_buf, "/api", kind, id);
        b.put("/tree/") catch return error.InvalidRequest;
        b.encoded(revision, false) catch return error.InvalidRequest;
        b.put("?recursive=true&limit=1000") catch return error.InvalidRequest;
        var page: Page = .{};
        var n: usize = 0;
        var url = b.text();
        var here: Page = undefined;
        var rounds: usize = 0;
        while (true) {
            const body = try self.get(url, false);
            var r = json.Reader.init(body);
            if (r.next().kind != .begin_array) return error.BadAnswer;
            while (true) {
                const t = r.next();
                if (t.kind == .end_array) break;
                if (t.kind != .begin_object) return error.BadAnswer;
                const file = try readFile(&r, arena) orelse continue;
                if (n == rows.len) return error.RowsFull;
                rows[n] = file;
                n += 1;
            }
            self.takePage(&page);
            if (!page.more()) return rows[0..n];
            rounds += 1;
            if (rounds > 1000) return error.BadAnswer; // a server that never ends
            here = page;
            url = here.url[0..here.len];
        }
    }

    /// Asks for what the hub's scan of the repository found and marks those
    /// files. Hubs that scan nothing say nothing: then none is marked.
    pub fn markUnsafe(self: *Client, kind: Kind, id: []const u8, rows: []File) Error!void {
        if (self.scope()) return;
        var url_buf: [2048]u8 = undefined;
        var b = try self.repoUrl(&url_buf, "/api", kind, id);
        b.put("?securityStatus=true") catch return error.InvalidRequest;
        readIssues(try self.get(b.text(), false), rows);
    }
    pub fn readIssues(body: []const u8, rows: []File) void {
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return;
        const status = r.findKey("securityRepoStatus") orelse return;
        if (status.kind != .begin_object) return;
        const list = r.findKey("filesWithIssues") orelse return;
        if (list.kind != .begin_array) return;
        while (true) {
            const t = r.next();
            if (t.kind != .begin_object) return;
            var path_buf: [1024]u8 = undefined;
            var path: []const u8 = "";
            var bad = false;
            while (true) {
                const k = r.next();
                if (k.kind == .end_object) break;
                if (k.kind != .string) return;
                const key = r.str(k);
                const v = r.next();
                if (v.kind == .string and std.mem.eql(u8, key, "path")) path = json.unescape(r.str(v), &path_buf) orelse "";
                // ("suspicious" and "caution" are guesses, and stay a matter
                // of the page of the repository)
                if (v.kind == .string and std.mem.eql(u8, key, "level")) bad = std.mem.eql(u8, r.str(v), "unsafe");
                _ = r.skip(v) orelse return;
            }
            if (bad) for (rows) |*f| if (path.len != 0 and std.mem.eql(u8, f.path, path)) {
                f.flagged = true;
            };
        }
    }

    pub const Card = struct { text: []const u8, truncated: bool };

    /// The repository's README.md. `truncated` is set when it was longer than
    /// `out`; error.NotFound means the repository has no card.
    pub fn card(self: *Client, kind: Kind, id: []const u8, revision: []const u8, out: []u8) Error!Card {
        if (!validRevision(revision)) return error.InvalidRequest;
        var url_buf: [2048]u8 = undefined;
        var b = try self.repoUrl(&url_buf, if (self.scope()) "/." else "", kind, id);
        b.put(if (self.scope()) "/resolve/" else "/raw/") catch return error.InvalidRequest;
        b.encoded(self.branch(revision), false) catch return error.InvalidRequest;
        b.put("/README.md") catch return error.InvalidRequest;
        const whole = self.buffer;
        defer self.buffer = whole;
        self.buffer = out;
        const body = try self.get(b.text(), true);
        const truncated = self.cut;
        return .{ .text = if (truncated) text.utf8Prefix(body, body.len - @min(body.len, 3)) else body, .truncated = truncated };
    }

    /// Address of a file's contents, for the download manager.
    pub fn fileUrl(self: *const Client, kind: Kind, id: []const u8, revision: []const u8, path: []const u8, out: []u8) Error![]const u8 {
        if (!validRevision(revision)) return error.InvalidRequest;
        var b = try self.repoUrl(out, if (self.scope()) "/." else "", kind, id);
        b.put("/resolve/") catch return error.InvalidRequest;
        b.encoded(self.branch(revision), false) catch return error.InvalidRequest;
        b.put("/") catch return error.InvalidRequest;
        b.encoded(path, true) catch return error.InvalidRequest;
        return b.text();
    }

    fn scopeSearch(self: *Client, b: *text.Builder, kind: Kind, query: Query, number: u32, rows: []Repo, arena: *text.Arena, page: *Page) Error![]Repo {
        writeScope(self.base, b, kind, query, number) catch return error.InvalidRequest;
        return self.searchAt(b.text(), rows, arena, page);
    }
    fn writeScope(base: []const u8, b: *text.Builder, kind: Kind, query: Query, number: u32) text.Builder.Error!void {
        try b.put(base);
        try b.put(if (kind == .model) "/openapi/v1/models?page_number=" else "/openapi/v1/datasets?page_number=");
        try b.number(number);
        // At most 50.
        try b.put("&page_size=");
        try b.number(@min(query.limit, 50));
        try b.put("&sort=");
        try b.put(switch (query.sort) {
            .trending => "default",
            .downloads => "downloads",
            .likes => "likes",
            .created, .modified => "last_modified",
        });
        // It has no mark for formats that every repository carries: the word
        // is in the names.
        const gguf = for (query.filters) |f| {
            if (text.eqlFold(f, "gguf")) break true;
        } else false;
        if (query.search.len > 0 or gguf) {
            try b.put("&search=");
            try b.encoded(query.search, false);
            if (gguf and text.findFold(query.search, "gguf") == null) {
                if (query.search.len > 0) try b.put("%20");
                try b.put("GGUF");
            }
        }
        if (query.author.len > 0) {
            try b.put("&owner=");
            try b.encoded(query.author, false);
        }
    }
    /// The address of the page after this one, when this one was full.
    fn scopeNext(self: *Client, url: []const u8, got: usize) void {
        self.next_len = 0;
        const number_at = (std.mem.find(u8, url, "page_number=") orelse return) + "page_number=".len;
        const number_end = std.mem.findScalarPos(u8, url, number_at, '&') orelse return;
        const size_at = (std.mem.find(u8, url, "page_size=") orelse return) + "page_size=".len;
        const size_end = std.mem.findScalarPos(u8, url, size_at, '&') orelse return;
        const number = text.parseU64(url[number_at..number_end]) orelse return;
        const size = text.parseU64(url[size_at..size_end]) orelse return;
        // It gives out 3000 at most.
        if (got < size or (number + 1) * size > 3000) return;
        const out = std.fmt.bufPrint(&self.next_buf, "{s}{d}{s}", .{ url[0..number_at], number + 1, url[number_end..] }) catch return;
        self.next_len = out.len;
    }
    fn scopeFiles(self: *Client, url: []u8, kind: Kind, id: []const u8, revision: []const u8, rows: []File, arena: *text.Arena) Error![]File {
        var b = try self.repoUrl(url, "/api/v1", kind, id);
        b.put(if (kind == .model) "/repo/files?Recursive=true&Revision=" else "/repo/tree?Recursive=true&PageSize=500&Revision=") catch return error.InvalidRequest;
        b.encoded(revision, false) catch return error.InvalidRequest;
        return readScopeFiles(try self.get(b.text(), false), rows, arena);
    }
    /// {"Data":{"Files":[{"Path","Type","Size","Sha256"}]}}
    pub fn readScopeFiles(body: []const u8, rows: []File, arena: *text.Arena) Error![]File {
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return error.BadAnswer;
        const data = r.findKey("Data") orelse return error.BadAnswer;
        if (data.kind != .begin_object) return error.BadAnswer;
        const list = r.findKey("Files") orelse return error.BadAnswer;
        if (list.kind != .begin_array) return error.BadAnswer;
        var n: usize = 0;
        while (true) {
            const t = r.next();
            if (t.kind == .end_array) return rows[0..n];
            if (t.kind != .begin_object) return error.BadAnswer;
            var out: File = .{ .path = "", .size = 0 };
            var folder = false;
            while (true) {
                const k = r.next();
                if (k.kind == .end_object) break;
                if (k.kind != .string) return error.BadAnswer;
                const key = r.str(k);
                const v = r.next();
                if (std.mem.eql(u8, key, "Path") and v.kind == .string) {
                    out.path = arena.addJson(r.str(v)) catch |err| return mapText(err);
                } else if (std.mem.eql(u8, key, "Type") and v.kind == .string) {
                    folder = std.mem.eql(u8, r.str(v), "tree");
                } else if (std.mem.eql(u8, key, "Size")) {
                    out.size = numberOf(&r, v) orelse return error.BadAnswer;
                } else if (std.mem.eql(u8, key, "Sha256") and v.kind == .string) {
                    var sum: [32]u8 = undefined;
                    if (@import("hashing.sig").parseHex(r.str(v), &sum)) out.digest = .{ .sha256 = sum };
                }
                _ = r.skip(v) orelse return error.BadAnswer;
            }
            if (folder) continue;
            if (out.path.len == 0) return error.BadAnswer;
            if (n == rows.len) return error.RowsFull;
            rows[n] = out;
            n += 1;
        }
    }

    /// Ask who the token belongs to. TokenRejected when the Hub refuses it.
    pub fn whoami(self: *Client, arena: *text.Arena) Error!Identity {
        if (self.token.len == 0) return error.TokenRequired;
        var url_buf: [2048]u8 = undefined;
        var b: text.Builder = .{ .buf = &url_buf };
        b.put(self.base) catch return error.InvalidRequest;
        b.put("/api/whoami-v2") catch return error.InvalidRequest;
        const body = try self.get(b.text(), false);
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return error.BadAnswer;
        const name = r.findKey("name") orelse return error.BadAnswer;
        if (name.kind != .string) return error.BadAnswer;
        return .{ .name = arena.addJson(r.str(name)) catch |err| return mapText(err) };
    }

    // ── Transport and errors ──

    const Receiver = struct {
        client: *Client,
        status: u16 = 0,
        len: usize = 0,
        allow_cut: bool,
        code: enum { none, gated, repo_missing, entry_missing, revision_missing, disabled } = .none,

        fn onHead(ctx: *anyopaque, head: *const @import("zpm_http").Response) bool {
            const self: *Receiver = @ptrCast(@alignCast(ctx));
            self.status = head.status;
            const c = self.client;
            if (head.header("x-error-code")) |code| {
                self.code = if (text.eqlFold(code, "GatedRepo")) .gated else if (text.eqlFold(code, "RepoNotFound")) .repo_missing else if (text.eqlFold(code, "EntryNotFound")) .entry_missing else if (text.eqlFold(code, "RevisionNotFound")) .revision_missing else if (text.eqlFold(code, "DisabledRepo")) .disabled else .none;
            }
            if (head.header("x-error-message")) |m| c.note(m);
            if (head.header("retry-after")) |v| c.detail.retry_after_s = @intCast(@min(text.parseU64(v) orelse 0, 86_400));
            if (head.status == 200) if (head.header("link")) |link| {
                if (nextLink(link)) |url| if (url.len <= c.next_buf.len and c.sameBase(url)) {
                    @memcpy(c.next_buf[0..url.len], url);
                    c.next_len = url.len;
                };
            };
            return true;
        }
        fn onData(ctx: *anyopaque, bytes: []const u8) bool {
            const self: *Receiver = @ptrCast(@alignCast(ctx));
            const out = self.client.buffer;
            const n = @min(bytes.len, out.len - self.len);
            @memcpy(out[self.len..][0..n], bytes[0..n]);
            self.len += n;
            if (n == bytes.len) return true;
            self.client.cut = true;
            return false;
        }
    };

    fn note(self: *Client, message: []const u8) void {
        const m = text.utf8Prefix(message, self.detail.message_buf.len);
        // Never repeat a secret, even if a server were to echo it.
        if (self.token.len > 0 and std.mem.find(u8, message, self.token) != null) return;
        @memcpy(self.detail.message_buf[0..m.len], m);
        self.detail.message_len = m.len;
    }

    fn sameBase(self: *const Client, url: []const u8) bool {
        var a_buf: [http.url_max]u8 = undefined;
        var b_buf: [http.url_max]u8 = undefined;
        const a = http.parseUrl(self.base, &a_buf) catch return false;
        const b = http.parseUrl(url, &b_buf) catch return false;
        return http.sameOrigin(a, b);
    }

    fn takePage(self: *Client, page: *Page) void {
        page.len = self.next_len;
        @memcpy(page.url[0..self.next_len], self.next_buf[0..self.next_len]);
    }

    fn get(self: *Client, url: []const u8, allow_cut: bool) Error![]const u8 {
        self.detail = .{};
        self.next_len = 0;
        self.cut = false;
        var rx: Receiver = .{ .client = self, .allow_cut = allow_cut };
        _ = self.exchange.run(.{
            .url = url,
            .bearer = self.token,
            .headers = "Accept: application/json, text/plain, */*\r\n",
            .connect_ms = self.connect_ms,
            .idle_ms = self.idle_ms,
            .total_ms = self.total_ms,
            .cancel = self.cancel,
        }, .{ .ctx = &rx, .on_head = Receiver.onHead, .on_data = Receiver.onData }) catch |err| switch (err) {
            // Our own stop: the buffer is full. An error page may be cut.
            error.Stopped => if (rx.status == 200 and !allow_cut) return error.AnswerTooLarge,
            error.Cancelled => return error.Cancelled,
            error.Timeout => return error.TimedOut,
            error.DnsFailed => return error.Offline,
            error.ConnectFailed, error.SendFailed, error.RecvFailed, error.Truncated => return error.Unreachable,
            error.TlsFailed, error.CertificateInvalid => return error.TlsFailed,
            error.InvalidUrl, error.InsecureUrl, error.InvalidHeader => return error.InvalidRequest,
            else => return error.BadAnswer,
        };
        self.detail.status = rx.status;
        const body = self.buffer[0..rx.len];
        if (rx.status == 200) return body;
        if (self.detail.message_len == 0) self.noteBody(body);
        return self.classify(rx.status, rx.code);
    }

    /// {"error":"..."} bodies when there was no message header.
    fn noteBody(self: *Client, body: []const u8) void {
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return;
        const e = r.findKey("error") orelse return;
        if (e.kind != .string) return;
        const raw = text.utf8Prefix(r.str(e), 512);
        var out: [512]u8 = undefined;
        self.note(json.unescape(raw, &out) orelse return);
    }

    fn classify(self: *const Client, status: u16, code: anytype) Error {
        const message = self.detail.message();
        if (status == 429) return error.RateLimited;
        if (status >= 500) return error.ServerError;
        if (code == .disabled) return error.Disabled;
        if (code == .gated) {
            if (self.token.len == 0) return error.TokenRequired;
            if (text.findFold(message, "awaiting") != null) return error.GatedPending;
            if (text.findFold(message, "rejected") != null or text.findFold(message, "denied") != null) return error.GatedDenied;
            // "... you are not in the authorized list. Visit ... to ask for access."
            if (text.findFold(message, "ask for access") != null or text.findFold(message, "request access") != null) return error.GatedNotRequested;
            return error.GatedDenied;
        }
        if (code == .entry_missing or code == .revision_missing) return error.NotFound;
        if (code == .repo_missing) return error.NotFoundOrPrivate;
        // To anonymous callers the Hub answers 401, without a code, for
        // repositories that are missing or private.
        if (status == 401) return if (self.token.len == 0) error.NotFoundOrPrivate else error.TokenRejected;
        if (status == 403) return error.GatedDenied;
        if (status == 404 or status == 410) return error.NotFoundOrPrivate;
        return error.BadAnswer;
    }
};

/// The address marked rel="next" in a Link header.
fn nextLink(header: []const u8) ?[]const u8 {
    var rest = header;
    while (std.mem.findScalar(u8, rest, '<')) |open| {
        const close = std.mem.findScalarPos(u8, rest, open, '>') orelse return null;
        const url = rest[open + 1 .. close];
        const end = std.mem.findScalarPos(u8, rest, close, '<') orelse rest.len;
        if (text.findFold(rest[close..end], "rel=\"next\"") != null) return url;
        rest = rest[end..];
    }
    return null;
}

fn mapText(err: anyerror) Error {
    return if (err == error.TextFull) error.TextFull else error.BadAnswer;
}

fn numberOf(r: *const json.Reader, t: json.Token) ?u64 {
    return if (t.kind == .number) text.parseU64(r.str(t)) else null;
}

/// The members of a repository object whose `{` was just read.
fn readRepo(r: *json.Reader, arena: *text.Arena) Error!Repo {
    var out: Repo = .{ .id = "" };
    while (true) {
        const k = r.next();
        if (k.kind == .end_object) break;
        if (k.kind != .string) return error.BadAnswer;
        const key = r.str(k);
        const v = r.next();
        if (std.mem.eql(u8, key, "id") and v.kind == .string) {
            out.id = arena.addJson(r.str(v)) catch |err| return mapText(err);
        } else if (std.mem.eql(u8, key, "sha") and v.kind == .string) {
            out.commit = arena.addJson(r.str(v)) catch |err| return mapText(err);
        } else if (std.mem.eql(u8, key, "pipeline_tag") and v.kind == .string) {
            out.pipeline = arena.addJson(r.str(v)) catch |err| return mapText(err);
        } else if (std.mem.eql(u8, key, "library_name") and v.kind == .string) {
            out.library = arena.addJson(r.str(v)) catch |err| return mapText(err);
        } else if (std.mem.eql(u8, key, "downloads")) {
            out.downloads = numberOf(r, v) orelse 0;
        } else if (std.mem.eql(u8, key, "likes")) {
            out.likes = numberOf(r, v) orelse 0;
        } else if ((std.mem.eql(u8, key, "createdAt") or std.mem.eql(u8, key, "created_at")) and v.kind == .string) {
            out.created_s = text.parseIsoTime(r.str(v));
        } else if ((std.mem.eql(u8, key, "lastModified") or std.mem.eql(u8, key, "last_modified")) and v.kind == .string) {
            out.modified_s = text.parseIsoTime(r.str(v));
        } else if (std.mem.eql(u8, key, "private")) {
            out.private = v.kind == .true_;
        } else if (std.mem.eql(u8, key, "gated")) {
            // false, "auto" or "manual".
            if (v.kind == .string) out.gate = if (std.mem.eql(u8, r.str(v), "manual")) .manual else .automatic;
            if (v.kind == .true_) out.gate = .automatic;
        } else if (std.mem.eql(u8, key, "tags") and v.kind == .begin_array) {
            try readTags(r, arena, &out);
            continue;
        } else if (std.mem.eql(u8, key, "gguf") and v.kind == .begin_object) {
            out.gguf = true;
            try readFacts(r, arena, &out);
            continue;
        } else if (std.mem.eql(u8, key, "safetensors") and v.kind == .begin_object) {
            out.safetensors = true;
            try readFacts(r, arena, &out);
            continue;
        }
        _ = r.skip(v) orelse return error.BadAnswer;
    }
    if (!validRepoId(out.id)) return error.BadAnswer;
    return out;
}

fn readTags(r: *json.Reader, arena: *text.Arena, out: *Repo) Error!void {
    const start = arena.len;
    while (true) {
        const t = r.next();
        if (t.kind == .end_array) break;
        if (t.kind != .string) return error.BadAnswer;
        if (arena.len > start) _ = arena.add("\n") catch return error.TextFull;
        const tag = arena.addJson(r.str(t)) catch |err| return mapText(err);
        if (std.mem.startsWith(u8, tag, "license:")) out.license = tag["license:".len..];
        // "base_model:owner/name"; "base_model:quantized:owner/name" repeats it.
        if (std.mem.startsWith(u8, tag, "base_model:") and out.base_model.len == 0) {
            const base = tag["base_model:".len..];
            out.base_model = if (std.mem.findScalar(u8, base, ':')) |i| base[i + 1 ..] else base;
        }
        if (text.eqlFold(tag, "gguf")) out.gguf = true;
        if (text.eqlFold(tag, "safetensors")) out.safetensors = true;
        if (text.eqlFold(tag, "mlx")) out.mlx = true;
    }
    out.tags = arena.buf[start..arena.len];
}

/// "gguf" and "safetensors" summaries: parameter total, and for GGUF the
/// architecture and native context.
fn readFacts(r: *json.Reader, arena: *text.Arena, out: *Repo) Error!void {
    while (true) {
        const k = r.next();
        if (k.kind == .end_object) return;
        if (k.kind != .string) return error.BadAnswer;
        const v = r.next();
        const key = r.str(k);
        if (std.mem.eql(u8, key, "total")) {
            if (numberOf(r, v)) |n| out.parameters = n;
        } else if (std.mem.eql(u8, key, "context_length")) {
            out.context_length = numberOf(r, v);
        } else if (std.mem.eql(u8, key, "architecture") and v.kind == .string) {
            out.architecture = arena.addJson(r.str(v)) catch |err| return mapText(err);
        }
        _ = r.skip(v) orelse return error.BadAnswer;
    }
}

/// One entry of a tree listing whose `{` was just read; null for folders.
fn readFile(r: *json.Reader, arena: *text.Arena) Error!?File {
    var out: File = .{ .path = "", .size = 0 };
    var is_file = false;
    var have_size = false;
    var oid: ?[20]u8 = null;
    while (true) {
        const k = r.next();
        if (k.kind == .end_object) break;
        if (k.kind != .string) return error.BadAnswer;
        const key = r.str(k);
        const v = r.next();
        if (std.mem.eql(u8, key, "type") and v.kind == .string) {
            is_file = std.mem.eql(u8, r.str(v), "file");
        } else if (std.mem.eql(u8, key, "path") and v.kind == .string) {
            out.path = arena.addJson(r.str(v)) catch |err| return mapText(err);
        } else if (std.mem.eql(u8, key, "size")) {
            out.size = numberOf(r, v) orelse return error.BadAnswer;
            have_size = true;
        } else if (std.mem.eql(u8, key, "oid") and v.kind == .string) {
            var id: [20]u8 = undefined;
            if (@import("hashing.sig").parseHex(r.str(v), &id)) oid = id;
        } else if (std.mem.eql(u8, key, "lfs") and v.kind == .begin_object) {
            while (true) {
                const lk = r.next();
                if (lk.kind == .end_object) break;
                if (lk.kind != .string) return error.BadAnswer;
                const lv = r.next();
                if (std.mem.eql(u8, r.str(lk), "oid") and lv.kind == .string) {
                    var sum: [32]u8 = undefined;
                    const raw = r.str(lv);
                    const hex = std.mem.cutPrefix(u8, raw, "sha256:") orelse raw;
                    if (@import("hashing.sig").parseHex(hex, &sum)) out.digest = .{ .sha256 = sum };
                } else if (std.mem.eql(u8, r.str(lk), "size")) {
                    out.size = numberOf(r, lv) orelse return error.BadAnswer;
                }
                _ = r.skip(lv) orelse return error.BadAnswer;
            }
            continue;
        }
        _ = r.skip(v) orelse return error.BadAnswer;
    }
    if (!is_file) return null;
    if (out.path.len == 0 or !have_size) return error.BadAnswer;
    // For large files `oid` names the pointer, not the contents.
    if (out.digest == .none) if (oid) |id| {
        out.digest = .{ .git_sha1 = id };
    };
    return out;
}

// ── Quantizations ───────────────────────────────────────────────────────────

pub const Quant = struct {
    /// As in the file name ("UD-Q4_K_XL"); empty when the name has none.
    label: []const u8,
    role: gguf_name.Role,
    /// Folder and stem shared by the parts.
    folder: []const u8,
    stem: []const u8,
    size: u64,
    parts: u32,
    parts_present: u32,

    /// Every part is listed. An incomplete one must not be offered.
    pub fn complete(self: *const Quant) bool {
        return self.parts == self.parts_present;
    }
};

pub const no_group: u16 = std.math.maxInt(u16);

/// Group the GGUF files of a listing: the parts of a split file become one
/// row, and projectors, draft models and importance matrices keep their role.
/// `group_of[i]` names the row of `files[i]`, or `no_group`.
pub fn groupQuants(files: []const File, rows: []Quant, group_of: []u16) error{RowsFull}![]Quant {
    if (group_of.len < files.len) return error.RowsFull;
    var n: usize = 0;
    for (files, 0..) |file, i| {
        group_of[i] = no_group;
        const name = gguf_name.parse(file.path) orelse continue;
        const folder = if (std.mem.findScalarLast(u8, file.path, '/')) |at| file.path[0..at] else "";
        const g = for (rows[0..n], 0..) |*q, at| {
            if (q.parts == name.parts and std.mem.eql(u8, q.stem, name.stem) and std.mem.eql(u8, q.folder, folder)) break at;
        } else blk: {
            if (n == rows.len or n == no_group) return error.RowsFull;
            rows[n] = .{ .label = name.quant, .role = name.role, .folder = folder, .stem = name.stem, .size = 0, .parts = name.parts, .parts_present = 0 };
            n += 1;
            break :blk n - 1;
        };
        // A listing that names a part twice must not look complete.
        const repeated = for (files[0..i], group_of[0..i]) |earlier, of| {
            if (of == g and gguf_name.parse(earlier.path).?.part == name.part) break true;
        } else false;
        if (repeated) continue;
        rows[g].size += file.size;
        rows[g].parts_present += 1;
        group_of[i] = @intCast(g);
    }
    return rows[0..n];
}

test "files the hub calls unsafe are marked" {
    var rows = [_]File{ .{ .path = "a.gguf", .size = 1 }, .{ .path = "b/c.bin", .size = 1 }, .{ .path = "d.bin", .size = 1 } };
    Client.readIssues("{\"id\":\"x/y\",\"securityRepoStatus\":{\"scansDone\":true,\"filesWithIssues\":[{\"path\":\"b\\/c.bin\",\"level\":\"unsafe\"},{\"level\":\"suspicious\",\"path\":\"d.bin\"}]}}", &rows);
    try std.testing.expect(!rows[0].flagged and rows[1].flagged and !rows[2].flagged);
    for ([_][]const u8{ "", "[]", "{}", "{\"securityRepoStatus\":null}", "{\"securityRepoStatus\":{\"filesWithIssues\":[1" }) |raw| Client.readIssues(raw, rows[0..1]);
    try std.testing.expect(!rows[0].flagged);
}

test "ModelScope: its addresses and its answers" {
    var b_: [600]u8 = undefined;
    var b: text.Builder = .{ .buf = &b_ };
    try Client.writeScope("https://modelscope.cn", &b, .model, .{ .search = "small one", .filters = &.{"gguf"}, .limit = 48, .sort = .likes }, 2);
    try std.testing.expectEqualStrings("https://modelscope.cn/openapi/v1/models?page_number=2&page_size=48&sort=likes&search=small%20one%20GGUF", b.text());
    var c: Client = .{ .exchange = undefined, .buffer = &.{}, .base = "https://modelscope.cn" };
    c.scopeNext(b.text(), 48);
    try std.testing.expect(std.mem.find(u8, c.next_buf[0..c.next_len], "page_number=3&page_size=48&") != null);
    c.scopeNext(b.text(), 47);
    try std.testing.expectEqual(0, c.next_len);
    var url: [200]u8 = undefined;
    try std.testing.expectEqualStrings("https://modelscope.cn/models/a/b/resolve/master/x%20y.gguf", try c.fileUrl(.model, "a/b", "main", "x y.gguf", &url));
    var room: [500]u8 = undefined;
    var arena: text.Arena = .{ .buf = &room };
    var files: [4]File = undefined;
    const got = try Client.readScopeFiles("{\"Code\":200,\"Data\":{\"Files\":[{\"Path\":\"d\",\"Type\":\"tree\",\"Size\":0},{\"Path\":\"d/m.gguf\",\"Type\":\"blob\",\"Size\":7,\"Sha256\":\"" ++ "ab" ** 32 ++ "\"}]}}", &files, &arena);
    try std.testing.expectEqual(1, got.len);
    try std.testing.expect(got[0].digest == .sha256 and got[0].size == 7);
    var rows: [3]Repo = undefined;
    const found = try Client.readSearch("{\"success\":true,\"data\":{\"total_count\":1,\"models\":[{\"id\":\"a/b-GGUF\",\"downloads\":5,\"likes\":2,\"last_modified\":\"2026-01-02T00:00:00Z\",\"tags\":[\"gguf\"]}]}}", &rows, &arena);
    try std.testing.expectEqual(5, found[0].downloads);
}
