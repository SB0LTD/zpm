//! Putting files into a repository of one's own on the Hugging Face hub:
//! the repository is made when it is not there, large files go to the hub's
//! store in the way of Git LFS (whole or in parts), and one commit at the
//! end makes all of them visible together. Until then others see nothing.
//!
//! What the store has already is not sent again, so a second try after a
//! broken connection goes on with the file that was cut.
//!
//! ModelScope is a hub with requests of its own: its repository is asked for
//! and made at other addresses, the names decide what goes into its store,
//! and its commit is one JSON object. They are written from ModelScope's
//! public client, github.com/modelscope/modelscope_hub (Apache-2.0):
//! `_openapi.py`, `_legacy_api.py`, `_upload.py` and `constants.py`.
const std = @import("std");
const json = @import("json_pull");
const http = @import("http_stream.sig");
const hub = @import("hub.sig");
const text = @import("text.sig");
const sys = @import("sys.sig");
const hashing = @import("hashing.sig");

pub const Error = hub.Error || error{
    /// A file could not be read, or changed on the way.
    FileFailed,
    /// The hub wants this file inside the commit, and it does not fit there.
    FileTooLarge,
    /// The hub's store did not take the bytes.
    StoreRefused,
    NothingToSend,
};

/// `path` is where it goes in the repository. With `text` there is no file
/// on the disk: these are its words.
pub const File = struct {
    path: []const u8,
    from: []const u8 = "",
    text: ?[]const u8 = null,
    /// Left out when the repository is there already.
    if_new: bool = false,
};
pub const Stage = enum { repository, reading, sending, finishing };
pub const Progress = struct {
    ctx: ?*anyopaque = null,
    /// `done` of `total` bytes of the file `index` in this stage.
    say: *const fn (ctx: ?*anyopaque, stage: Stage, index: usize, done: u64, total: u64) void,
};
pub const Options = struct {
    kind: hub.Kind,
    owner: []const u8,
    name: []const u8,
    /// Of a new repository. One that is there stays as it is.
    private: bool = true,
    message: []const u8 = "Upload files",
    files: []const File,
    progress: ?Progress = null,
};

pub const Publisher = struct {
    exchange: *http.Exchange,
    base: []const u8 = "https://huggingface.co",
    token: []const u8,
    cancel: ?*const http.Cancel = null,
    /// The commit; small files are inside it. Some megabytes.
    commit: []u8,
    /// Answers, and lists of parts. A few megabytes for the largest files.
    answer: []u8,
    /// For reading files.
    block: []u8,
    /// The repository was there before.
    existed: bool = false,
    status: u16 = 0,
    message_buf: [240]u8 = undefined,
    message_len: usize = 0,
    answer_len: usize = 0,
    tag: [200]u8 = undefined,
    tag_len: usize = 0,

    /// The server's own words about the last failure; may be empty.
    pub fn message(self: *const Publisher) []const u8 {
        return self.message_buf[0..self.message_len];
    }

    pub fn run(self: *Publisher, o: Options) Error!void {
        if (o.files.len == 0) return error.NothingToSend;
        if (self.token.len == 0) return error.TokenRequired;
        if (!nameOk(o.owner) or !nameOk(o.name)) return error.InvalidRepoId;
        for (o.files) |f| if (!pathOk(f.path)) return error.InvalidRequest;
        report(o, .repository, 0, 0, 0);
        self.existed = false;
        if (hub.modelScope(self.base)) return self.scopeRun(o);
        try self.make(o);
        var ops: text.Builder = .{ .buf = self.commit };
        ops.put("{\"key\":\"header\",\"value\":{\"summary\":") catch return error.FileTooLarge;
        string(&ops, o.message) catch return error.FileTooLarge;
        ops.put(",\"description\":\"\"}}\n") catch return error.FileTooLarge;
        for (o.files, 0..) |*f, i| if (!f.if_new or !self.existed) try self.one(o, f, i, &ops);
        report(o, .finishing, o.files.len, 0, 0);
        var buf: [1024]u8 = undefined;
        const at = try self.api(&buf, o, "/commit/main");
        _ = try self.ask(.POST, at, ops.text(), "application/x-ndjson", "", true);
    }

    fn report(o: Options, stage: Stage, index: usize, done: u64, total: u64) void {
        if (o.progress) |p| p.say(p.ctx, stage, index, done, total);
    }
    fn api(self: *const Publisher, buf: []u8, o: Options, end: []const u8) Error![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/api/{s}s/{s}/{s}{s}", .{ self.base, @tagName(o.kind), o.owner, o.name, end }) catch error.InvalidRequest;
    }

    fn make(self: *Publisher, o: Options) Error!void {
        var url: [600]u8 = undefined;
        var body: [600]u8 = undefined;
        const at = std.fmt.bufPrint(&url, "{s}/api/repos/create", .{self.base}) catch return error.InvalidRequest;
        // (names are checked: nothing in them needs escaping)
        const words = std.fmt.bufPrint(&body, "{{\"type\":\"{s}\",\"name\":\"{s}\",\"organization\":\"{s}\",\"private\":{}}}", .{ @tagName(o.kind), o.name, o.owner, o.private }) catch return error.InvalidRepoId;
        if (self.ask(.POST, at, words, "application/json", "", true)) |_| {} else |err| {
            // It is there already.
            if (self.status != 409) return err;
            self.existed = true;
        }
    }

    const Source = struct {
        file: ?@import("db_file").File = null,
        words: []const u8 = "",
        /// Where this request begins in the file.
        from: u64 = 0,
        failed: bool = false,
        o: Options,
        index: usize,
        total: u64,

        fn read(ctx: *anyopaque, offset: u64, out: []u8) ?usize {
            const s: *Source = @ptrCast(@alignCast(ctx));
            report(s.o, .sending, s.index, s.from + offset, s.total);
            return s.bytes(s.from + offset, out);
        }
        fn bytes(s: *Source, at: u64, out: []u8) ?usize {
            if (s.file) |*f| return f.readAt(at, out) catch {
                s.failed = true;
                return null;
            };
            if (at > s.words.len) return null;
            const n = @min(out.len, s.words.len - @as(usize, @intCast(at)));
            @memcpy(out[0..n], s.words[@intCast(at)..][0..n]);
            return n;
        }
    };

    /// Opens the file and counts its number; `sample` gets how it begins.
    fn digest(self: *Publisher, f: *const File, source: *Source, oid: *[64]u8, sample: *[512]u8) Error!usize {
        if (f.text) |words| {
            source.words = words;
            source.total = words.len;
        } else {
            source.file = sys.openRead(f.from) catch return error.FileFailed;
            source.total = source.file.?.length() catch return error.FileFailed;
        }
        var hasher = hashing.Hasher.init(.sha256) catch return error.FileFailed;
        var done: u64 = 0;
        var sample_len: usize = 0;
        while (done < source.total) {
            if (self.cancel) |c| if (c.requested()) {
                hasher.deinit();
                return error.Cancelled;
            };
            report(source.o, .reading, source.index, done, source.total);
            const n = source.bytes(done, self.block[0..@intCast(@min(self.block.len, source.total - done))]) orelse 0;
            if (n == 0) {
                hasher.deinit();
                return error.FileFailed;
            }
            if (done == 0) {
                sample_len = @min(n, sample.len);
                @memcpy(sample[0..sample_len], self.block[0..sample_len]);
            }
            hasher.update(self.block[0..n]) catch return error.FileFailed;
            done += n;
        }
        var raw: [32]u8 = undefined;
        _ = hashing.hex(hasher.final(&raw) catch return error.FileFailed, oid);
        return sample_len;
    }

    fn one(self: *Publisher, o: Options, f: *const File, index: usize, ops: *text.Builder) Error!void {
        var source: Source = .{ .o = o, .index = index, .total = 0 };
        defer if (source.file) |*x| x.close();
        var oid: [64]u8 = undefined;
        var sample: [512]u8 = undefined;
        const sample_len = try self.digest(f, &source, &oid, &sample);

        // The hub says which files belong into its store.
        var url: [1024]u8 = undefined;
        var body: [4096]u8 = undefined;
        var b: text.Builder = .{ .buf = &body };
        preupload(&b, f.path, sample[0..sample_len], source.total) catch return error.InvalidRequest;
        const said = try self.ask(.POST, try self.api(&url, o, "/preupload/main"), b.text(), "application/json", "", true);
        const stored = uploadMode(said) orelse return error.BadAnswer;
        if (!stored) return self.inside(f, &source, ops);
        try self.store(o, &source, &oid);
        ops.put("{\"key\":\"lfsFile\",\"value\":{\"path\":") catch return error.FileTooLarge;
        string(ops, f.path) catch return error.FileTooLarge;
        ops.put(",\"algo\":\"sha256\",\"oid\":\"") catch return error.FileTooLarge;
        ops.put(&oid) catch return error.FileTooLarge;
        ops.put("\",\"size\":") catch return error.FileTooLarge;
        ops.number(source.total) catch return error.FileTooLarge;
        ops.put("}}\n") catch return error.FileTooLarge;
    }

    /// A small file: its bytes are in the commit.
    fn inside(self: *Publisher, f: *const File, source: *Source, ops: *text.Builder) Error!void {
        const all = try self.loaded(source);
        ops.put("{\"key\":\"file\",\"value\":{\"path\":") catch return error.FileTooLarge;
        string(ops, f.path) catch return error.FileTooLarge;
        ops.put(",\"encoding\":\"base64\",\"content\":\"") catch return error.FileTooLarge;
        base64(ops, all) catch return error.FileTooLarge;
        ops.put("\"}}\n") catch return error.FileTooLarge;
    }
    fn loaded(self: *Publisher, source: *Source) Error![]const u8 {
        if (source.total > self.block.len) return error.FileTooLarge;
        const size: usize = @intCast(source.total);
        var have: usize = 0;
        while (have < size) {
            const n = source.bytes(have, self.block[have..size]) orelse 0;
            if (n == 0) return error.FileFailed;
            have += n;
        }
        return self.block[0..size];
    }

    // ── ModelScope ──

    fn scopeRun(self: *Publisher, o: Options) Error!void {
        var url: [1024]u8 = undefined;
        // Is it there? Of a private one only its owner hears so.
        const about = std.fmt.bufPrint(&url, "{s}/api/v1/{s}s/{s}/{s}", .{ self.base, @tagName(o.kind), o.owner, o.name }) catch return error.InvalidRequest;
        if (self.scopeAsk(.GET, about, "")) |_| self.existed = true else |err| {
            if (err != error.NotFoundOrPrivate) return err;
            var body: [600]u8 = undefined;
            const at = std.fmt.bufPrint(&url, "{s}/openapi/v1/{s}s", .{ self.base, @tagName(o.kind) }) catch return error.InvalidRequest;
            // (names are checked: nothing in them needs escaping)
            const words = std.fmt.bufPrint(&body, "{{\"owner\":\"{s}\",\"repo_name\":\"{s}\",\"visibility\":\"{s}\"}}", .{ o.owner, o.name, if (o.private) "private" else "public" }) catch return error.InvalidRepoId;
            _ = try self.scopeAsk(.POST, at, words);
        }
        var ops: text.Builder = .{ .buf = self.commit };
        ops.put("{\"commit_message\":") catch return error.FileTooLarge;
        string(&ops, o.message) catch return error.FileTooLarge;
        ops.put(",\"actions\":[") catch return error.FileTooLarge;
        var first = true;
        for (o.files, 0..) |*f, i| if (!f.if_new or !self.existed) {
            if (!first) ops.put(",") catch return error.FileTooLarge;
            first = false;
            try self.scopeOne(o, f, i, &ops);
        };
        if (first) return error.NothingToSend;
        ops.put("]}") catch return error.FileTooLarge;
        report(o, .finishing, o.files.len, 0, 0);
        const at = std.fmt.bufPrint(&url, "{s}/api/v1/repos/{s}s/{s}/{s}/commit/master", .{ self.base, @tagName(o.kind), o.owner, o.name }) catch return error.InvalidRequest;
        _ = try self.scopeAsk(.POST, at, ops.text());
    }

    fn scopeOne(self: *Publisher, o: Options, f: *const File, index: usize, ops: *text.Builder) Error!void {
        var source: Source = .{ .o = o, .index = index, .total = 0 };
        defer if (source.file) |*x| x.close();
        var oid: [64]u8 = undefined;
        var sample: [512]u8 = undefined;
        _ = try self.digest(f, &source, &oid, &sample);
        const stored = scopeStored(o.kind, f.path, source.total);
        if (stored) try self.scopeStore(o, &source, &oid);
        ops.put("{\"action\":\"create\",\"path\":") catch return error.FileTooLarge;
        string(ops, f.path) catch return error.FileTooLarge;
        ops.put(if (stored) ",\"type\":\"lfs\",\"size\":" else ",\"type\":\"normal\",\"size\":") catch return error.FileTooLarge;
        ops.number(source.total) catch return error.FileTooLarge;
        ops.put(",\"sha256\":\"") catch return error.FileTooLarge;
        if (stored) {
            ops.put(&oid) catch return error.FileTooLarge;
            ops.put("\",\"content\":\"\",\"encoding\":\"\"}") catch return error.FileTooLarge;
        } else {
            ops.put("\",\"content\":\"") catch return error.FileTooLarge;
            base64(ops, try self.loaded(&source)) catch return error.FileTooLarge;
            ops.put("\",\"encoding\":\"base64\"}") catch return error.FileTooLarge;
        }
    }

    fn scopeStore(self: *Publisher, o: Options, source: *Source, oid: *const [64]u8) Error!void {
        var url: [1024]u8 = undefined;
        var body: [256]u8 = undefined;
        const at = std.fmt.bufPrint(&url, "{s}/api/v1/repos/{s}s/{s}/{s}/info/lfs/objects/batch", .{ self.base, @tagName(o.kind), o.owner, o.name }) catch return error.InvalidRequest;
        const words = std.fmt.bufPrint(&body, "{{\"operation\":\"upload\",\"objects\":[{{\"oid\":\"{s}\",\"size\":{d}}}]}}", .{ oid, source.total }) catch unreachable;
        const said = try self.scopeAsk(.POST, at, words);
        var to: [http.url_max]u8 = undefined;
        const href = switch (scopePlan(said, oid)) {
            .there => return,
            .bad => return error.BadAnswer,
            .send => |x| json.unescape(x, &to) orelse return error.BadAnswer,
        };
        source.from = 0;
        source.failed = false;
        const trusted = self.ownStore(href);
        var cookie: [4200]u8 = undefined;
        defer std.crypto.secureZero(u8, &cookie);
        const answer = self.send(.{
            .method = .PUT,
            .url = href,
            .source = .{ .ctx = source, .len = source.total, .read = Source.read },
            .bearer = if (trusted) self.token else "",
            .bearer_cookie = if (trusted) try self.session(&cookie) else "",
            .cancel = self.cancel,
            .idle_ms = 120_000,
        }) catch |err| return if (source.failed) error.FileFailed else err;
        if (self.status / 100 != 2 or !scopeGood(answer)) {
            self.note(answer);
            return error.StoreRefused;
        }
    }
    /// ModelScope's own store wants the token too. An address elsewhere
    /// carries its own right to write, and never sees it.
    fn ownStore(self: *const Publisher, url: []const u8) bool {
        var a: [http.url_max]u8 = undefined;
        var c: [http.url_max]u8 = undefined;
        const to = http.parseUrl(url, &a) catch return false;
        const from = http.parseUrl(self.base, &c) catch return false;
        if (http.sameOrigin(to, from)) return true;
        if (to.scheme != .https or from.scheme != .https) return false;
        for ([_][]const u8{ "modelscope.cn", "modelscope.ai" }) |own| if (within(from.host, own) and within(to.host, own)) return true;
        return false;
    }
    fn session(self: *const Publisher, buf: []u8) Error![]const u8 {
        return std.fmt.bufPrint(buf, "m_session_id={s}", .{self.token}) catch error.InvalidRequest;
    }
    /// Its older addresses know the token from a cookie, the newer ones from
    /// the usual header; both are sent, as its own client does.
    fn scopeAsk(self: *Publisher, method: http.Method, url: []const u8, body: []const u8) Error![]const u8 {
        var cookie: [4200]u8 = undefined;
        defer std.crypto.secureZero(u8, &cookie);
        const said = try self.send(.{
            .method = method,
            .url = url,
            .content_type = if (body.len != 0) "application/json" else "",
            .body = body,
            .bearer = self.token,
            .bearer_cookie = try self.session(&cookie),
            .cancel = self.cancel,
            .idle_ms = 120_000,
        });
        // A refusal may come with the status 200 and `Success` false.
        if (self.status / 100 == 2 and scopeGood(said)) return said;
        self.note(said);
        return switch (self.status) {
            401 => error.TokenRejected,
            403 => error.GatedDenied,
            404, 410 => error.NotFoundOrPrivate,
            429 => error.RateLimited,
            500...599 => error.ServerError,
            else => error.InvalidRequest,
        };
    }

    const lfs = "application/vnd.git-lfs+json";
    fn store(self: *Publisher, o: Options, source: *Source, oid: *const [64]u8) Error!void {
        var url: [1024]u8 = undefined;
        var body: [512]u8 = undefined;
        const at = std.fmt.bufPrint(&url, "{s}/{s}{s}/{s}.git/info/lfs/objects/batch", .{ self.base, if (o.kind == .dataset) "datasets/" else "", o.owner, o.name }) catch return error.InvalidRequest;
        const words = std.fmt.bufPrint(&body, "{{\"operation\":\"upload\",\"transfers\":[\"basic\",\"multipart\"],\"objects\":[{{\"oid\":\"{s}\",\"size\":{d}}}],\"hash_algo\":\"sha256\",\"ref\":{{\"name\":\"refs/heads/main\"}}}}", .{ oid, source.total }) catch unreachable;
        const said = try self.ask(.POST, at, words, lfs, "Accept: " ++ lfs ++ "\r\n", true);
        // The answer stays; what the store says goes behind it.
        const whole = self.answer;
        defer self.answer = whole;
        self.answer = whole[said.len..];

        const plan = readPlan(said) orelse return error.BadAnswer;
        const href = plan.href orelse return; // it has the file
        var to: [http.url_max]u8 = undefined;
        if (plan.chunk == 0) {
            const target = json.unescape(href, &to) orelse return error.BadAnswer;
            try self.put(target, source, 0, source.total);
        } else {
            // Each part has an address of its own, and gives a mark back.
            const parts = (source.total + plan.chunk - 1) / plan.chunk;
            const marks = self.answer[0 .. self.answer.len / 2];
            const rest = self.answer[self.answer.len / 2 ..];
            var list: text.Builder = .{ .buf = marks };
            self.answer = rest;
            list.put("{\"oid\":\"") catch return error.AnswerTooLarge;
            list.put(oid) catch return error.AnswerTooLarge;
            list.put("\",\"parts\":[") catch return error.AnswerTooLarge;
            var i: u64 = 0;
            while (i < parts) : (i += 1) {
                const part = partOf(said, i + 1) orelse return error.BadAnswer;
                const target = json.unescape(part, &to) orelse return error.BadAnswer;
                const from = i * plan.chunk;
                try self.put(target, source, from, @min(plan.chunk, source.total - from));
                if (self.tag_len == 0) return error.StoreRefused;
                if (i != 0) list.put(",") catch return error.AnswerTooLarge;
                list.put("{\"partNumber\":") catch return error.AnswerTooLarge;
                list.number(i + 1) catch return error.AnswerTooLarge;
                list.put(",\"etag\":") catch return error.AnswerTooLarge;
                string(&list, self.tag[0..self.tag_len]) catch return error.AnswerTooLarge;
                list.put("}") catch return error.AnswerTooLarge;
            }
            list.put("]}") catch return error.AnswerTooLarge;
            const target = json.unescape(href, &to) orelse return error.BadAnswer;
            _ = try self.ask(.POST, target, list.text(), lfs, "Accept: " ++ lfs ++ "\r\n", false);
        }
        if (plan.verify) |v| {
            const target = json.unescape(v, &to) orelse return error.BadAnswer;
            const again = std.fmt.bufPrint(&body, "{{\"oid\":\"{s}\",\"size\":{d}}}", .{ oid, source.total }) catch unreachable;
            // The token goes to the hub only, wherever that address leads.
            var a: [http.url_max]u8 = undefined;
            var c: [http.url_max]u8 = undefined;
            const own = http.sameOrigin(http.parseUrl(target, &a) catch return error.BadAnswer, http.parseUrl(self.base, &c) catch return error.InvalidRequest);
            _ = try self.ask(.POST, target, again, lfs, "Accept: " ++ lfs ++ "\r\n", own);
        }
    }

    /// Bytes of the file to an address of the store, which carries its own
    /// right to write: the token stays here.
    fn put(self: *Publisher, url: []const u8, source: *Source, from: u64, len: u64) Error!void {
        source.from = from;
        defer source.from = 0;
        source.failed = false;
        _ = self.send(.{
            .method = .PUT,
            .url = url,
            .source = .{ .ctx = source, .len = len, .read = Source.read },
            .cancel = self.cancel,
            .idle_ms = 60_000,
        }) catch |err| return if (source.failed) error.FileFailed else err;
        if (self.status / 100 != 2) return error.StoreRefused;
    }

    fn ask(self: *Publisher, method: http.Method, url: []const u8, body: []const u8, content: []const u8, headers: []const u8, with_token: bool) Error![]const u8 {
        const said = try self.send(.{
            .method = method,
            .url = url,
            .headers = headers,
            .content_type = content,
            .body = body,
            .bearer = if (with_token) self.token else "",
            .cancel = self.cancel,
            // A commit with many files takes the hub a while.
            .idle_ms = 120_000,
        });
        if (self.status / 100 == 2) return said;
        self.note(said);
        return switch (self.status) {
            401 => error.TokenRejected,
            403 => error.GatedDenied,
            404, 410 => error.NotFoundOrPrivate,
            429 => error.RateLimited,
            500...599 => error.ServerError,
            else => error.InvalidRequest,
        };
    }
    fn send(self: *Publisher, o: http.Options) Error![]const u8 {
        self.status = 0;
        self.answer_len = 0;
        self.message_len = 0;
        self.tag_len = 0;
        _ = self.exchange.run(o, .{ .ctx = self, .on_head = onHead, .on_data = onData }) catch |err| return switch (err) {
            error.Stopped => error.AnswerTooLarge,
            error.Cancelled => error.Cancelled,
            error.Timeout => error.TimedOut,
            error.DnsFailed => error.Offline,
            error.ConnectFailed, error.SendFailed, error.RecvFailed, error.Truncated => error.Unreachable,
            error.TlsFailed, error.CertificateInvalid => error.TlsFailed,
            error.InvalidUrl, error.InsecureUrl, error.InvalidHeader => error.InvalidRequest,
            else => error.BadAnswer,
        };
        return self.answer[0..self.answer_len];
    }
    fn onHead(ctx: *anyopaque, head: *const http.Response) bool {
        const self: *Publisher = @ptrCast(@alignCast(ctx));
        self.status = head.status;
        if (head.header("etag")) |t| if (t.len <= self.tag.len) {
            @memcpy(self.tag[0..t.len], t);
            self.tag_len = t.len;
        };
        return true;
    }
    fn onData(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *Publisher = @ptrCast(@alignCast(ctx));
        if (bytes.len > self.answer.len - self.answer_len) return false;
        @memcpy(self.answer[self.answer_len..][0..bytes.len], bytes);
        self.answer_len += bytes.len;
        return true;
    }
    /// {"error":"..."}, never with our token in it.
    fn note(self: *Publisher, body: []const u8) void {
        // ModelScope writes "Message", its newer addresses "message".
        const e = member(body, "error") orelse member(body, "Message") orelse member(body, "message") orelse return;
        var out: [512]u8 = undefined;
        const said = json.unescape(text.utf8Prefix(e, 512), &out) orelse return;
        if (std.mem.find(u8, said, self.token) != null) return;
        const cut = text.utf8Prefix(said, self.message_buf.len);
        @memcpy(self.message_buf[0..cut.len], cut);
        self.message_len = cut.len;
    }
};

/// What the hub allows in the name of an owner or repository.
pub fn nameOk(name: []const u8) bool {
    if (name.len == 0 or name.len > 96) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    if (std.mem.findScalar(u8, "-.", name[0]) != null or std.mem.findScalar(u8, "-.", name[name.len - 1]) != null) return false;
    return std.mem.find(u8, name, "--") == null and std.mem.find(u8, name, "..") == null and !std.mem.endsWith(u8, name, ".git");
}
fn pathOk(path: []const u8) bool {
    if (path.len == 0 or path.len > 500 or path[0] == '/' or !std.unicode.utf8ValidateSlice(path)) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |x| if (x.len == 0 or std.mem.eql(u8, x, ".") or std.mem.eql(u8, x, "..") or std.mem.eql(u8, x, ".git")) return false;
    for (path) |c| if (c < ' ' or c == '\\') return false;
    return true;
}

/// A JSON string with its quotes.
pub fn string(b: *text.Builder, s: []const u8) text.Builder.Error!void {
    try b.put("\"");
    for (s) |c| switch (c) {
        '"' => try b.put("\\\""),
        '\\' => try b.put("\\\\"),
        '\n' => try b.put("\\n"),
        0...9, 11...31 => {
            var hex: [6]u8 = undefined;
            try b.put(std.fmt.bufPrint(&hex, "\\u{x:0>4}", .{c}) catch unreachable);
        },
        else => try b.put(&.{c}),
    };
    try b.put("\"");
}
fn base64(b: *text.Builder, bytes: []const u8) text.Builder.Error!void {
    var at: usize = 0;
    var out: [1024]u8 = undefined;
    while (at < bytes.len) {
        const n = @min(bytes.len - at, 768);
        try b.put(std.base64.standard.Encoder.encode(&out, bytes[at..][0..n]));
        at += n;
    }
}
fn preupload(b: *text.Builder, path: []const u8, sample: []const u8, size: u64) text.Builder.Error!void {
    try b.put("{\"files\":[{\"path\":");
    try string(b, path);
    try b.put(",\"sample\":\"");
    try base64(b, sample);
    try b.put("\",\"size\":");
    try b.number(size);
    try b.put("}]}");
}
/// True: into the store.
fn uploadMode(body: []const u8) ?bool {
    var r = json.Reader.init(body);
    if (r.next().kind != .begin_object) return null;
    if ((r.findKey("files") orelse return null).kind != .begin_array) return null;
    if (r.next().kind != .begin_object) return null;
    const m = r.findKey("uploadMode") orelse return null;
    return m.kind == .string and std.mem.eql(u8, r.str(m), "lfs");
}

/// Addresses as they stand in the answer, still escaped.
const Plan = struct { href: ?[]const u8 = null, chunk: u64 = 0, verify: ?[]const u8 = null };
fn readPlan(body: []const u8) ?Plan {
    var p: Plan = .{};
    const object = firstObject(body) orelse return null;
    // The store has it: there is nothing to do.
    var actions = object;
    if ((actions.findKey("actions") orelse return p).kind != .begin_object) return p;
    var verify = actions;
    if (verify.findKey("verify")) |v| if (v.kind == .begin_object) if (verify.findKey("href")) |h| if (h.kind == .string) {
        p.verify = verify.str(h);
    };
    if ((actions.findKey("upload") orelse return p).kind != .begin_object) return null;
    var upload = actions;
    const h = upload.findKey("href") orelse return null;
    if (h.kind != .string) return null;
    p.href = upload.str(h);
    var header = actions;
    if (header.findKey("header")) |x| if (x.kind == .begin_object) if (header.findKey("chunk_size")) |c| {
        p.chunk = text.parseU64(header.str(c)) orelse return null;
        if (p.chunk == 0) return null;
    };
    return p;
}
/// The address of a part; they are numbered from 1 with leading zeros.
fn partOf(body: []const u8, number: u64) ?[]const u8 {
    var r = firstObject(body) orelse return null;
    for ([_][]const u8{ "actions", "upload", "header" }) |name| if ((r.findKey(name) orelse return null).kind != .begin_object) return null;
    while (true) {
        const k = r.next();
        if (k.kind != .string) return null;
        const key = r.str(k);
        const v = r.next();
        if (v.kind == .string and key.len != 0) if (text.parseU64(key)) |n| if (n == number) return r.str(v);
        _ = r.skip(v) orelse return null;
    }
}
fn firstObject(body: []const u8) ?json.Reader {
    var r = json.Reader.init(body);
    if (r.next().kind != .begin_object) return null;
    if ((r.findKey("objects") orelse return null).kind != .begin_array) return null;
    if (r.next().kind != .begin_object) return null;
    return r;
}

const Found = struct { kind: json.Kind, words: []const u8 };
/// A member of the object that the answer is; nothing when it is no object.
fn find(body: []const u8, key: []const u8) ?Found {
    var r = json.Reader.init(body);
    if (r.next().kind != .begin_object) return null;
    const v = r.findKey(key) orelse return null;
    return .{ .kind = v.kind, .words = r.str(v) };
}
fn member(body: []const u8, key: []const u8) ?[]const u8 {
    const x = find(body, key) orelse return null;
    return if (x.kind == .string) x.words else null;
}
fn within(host: []const u8, domain: []const u8) bool {
    if (host.len == domain.len) return text.eqlFold(host, domain);
    return host.len > domain.len and host[host.len - domain.len - 1] == '.' and text.eqlFold(host[host.len - domain.len ..], domain);
}
/// No refusal in the answer. An empty one, as stores give, is fine.
fn scopeGood(body: []const u8) bool {
    for ([_][]const u8{ "Success", "success" }) |key| if (find(body, key)) |x| if (x.kind == .false_) return false;
    if (find(body, "Code")) |x| if ((x.kind == .number or x.kind == .string) and !std.mem.eql(u8, x.words, "200")) return false;
    return true;
}
/// What ModelScope wants in its store: large files and these kinds. What it
/// reads itself has to stay in the commit, whatever its size.
fn scopeStored(kind: hub.Kind, path: []const u8, size: u64) bool {
    const name = path[if (std.mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0..];
    for ([_][]const u8{ "README.md", ".gitattributes", ".gitignore", "configuration.json", "configuration.yaml", "configuration.yml", "dataset_infos.json", "config.json", ".msc", ".mdl" }) |x| if (text.eqlFold(name, x)) return false;
    if (size > 64 << 10) return true;
    const of_model = [_][]const u8{ ".7z", ".arrow", ".bin", ".bz2", ".ckpt", ".ftz", ".gz", ".h5", ".joblib", ".mlmodel", ".model", ".msgpack", ".npy", ".npz", ".onnx", ".ot", ".parquet", ".pb", ".pickle", ".pkl", ".pt", ".pth", ".rar", ".safetensors", ".tar", ".tflite", ".tgz", ".wasm", ".xz", ".zip", ".zst" };
    const of_dataset = [_][]const u8{ ".7z", ".aac", ".arrow", ".audio", ".bmp", ".bin", ".bz2", ".flac", ".ftz", ".gif", ".gz", ".h5", ".jack", ".jpeg", ".jpg", ".png", ".jsonl", ".joblib", ".lz4", ".msgpack", ".npy", ".npz", ".ot", ".parquet", ".pb", ".pickle", ".pcm", ".pkl", ".raw", ".rar", ".sam", ".tar", ".tgz", ".wasm", ".wav", ".webm", ".webp", ".zip", ".zst", ".tiff", ".mp3", ".mp4", ".ogg" };
    const list: []const []const u8 = if (kind == .dataset) &of_dataset else &of_model;
    const end = name[std.mem.findScalarLast(u8, name, '.') orelse return false ..];
    for (list) |x| if (text.eqlFold(end, x)) return true;
    return false;
}
/// The address stands as in the answer, still escaped. A file that the
/// answer leaves out, or names without an action, is in the store already.
const ScopePlan = union(enum) { there, bad, send: []const u8 };
fn scopePlan(body: []const u8, oid: []const u8) ScopePlan {
    var r = json.Reader.init(body);
    if (r.next().kind != .begin_object) return .bad;
    if ((r.findKey("Data") orelse return .bad).kind != .begin_object) return .bad;
    if ((r.findKey("objects") orelse return .bad).kind != .begin_array) return .bad;
    while (true) {
        const x = r.next();
        if (x.kind == .end_array) return .there;
        if (x.kind != .begin_object) return .bad;
        var one = r;
        var actions = r;
        const id = one.findKey("oid") orelse return .bad;
        if (id.kind == .string and std.mem.eql(u8, one.str(id), oid)) {
            const a = actions.findKey("actions") orelse return .there;
            if (a.kind != .begin_object) return .there;
            const u = actions.findKey("upload") orelse return .there;
            if (u.kind != .begin_object) return .bad;
            const h = actions.findKey("href") orelse return .bad;
            return if (h.kind == .string and actions.str(h).len != 0) .{ .send = actions.str(h) } else .bad;
        }
        _ = r.skip(x) orelse return .bad;
    }
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
test "hub_publish: names, paths and what the store answers" {
    for ([_][]const u8{ "a", "my-model.v2", "A_b" }) |x| try testing.expect(nameOk(x));
    for ([_][]const u8{ "", "-a", "a.", "a--b", "a..b", "a b", "a/b", "x.git" }) |x| try testing.expect(!nameOk(x));
    try testing.expect(pathOk("data/train.jsonl"));
    for ([_][]const u8{ "", "/a", "a//b", "../a", "a\\b", ".git/config" }) |x| try testing.expect(!pathOk(x));
    try testing.expectEqual(true, uploadMode("{\"files\":[{\"path\":\"a\",\"uploadMode\":\"lfs\"}]}").?);
    try testing.expectEqual(false, uploadMode("{\"files\":[{\"path\":\"a\",\"uploadMode\":\"regular\"}]}").?);
    const there = readPlan("{\"objects\":[{\"oid\":\"x\",\"size\":1}]}").?;
    try testing.expectEqual(null, there.href);
    const basic = readPlan("{\"objects\":[{\"actions\":{\"upload\":{\"href\":\"https://s/1\"},\"verify\":{\"href\":\"https://h/v\"}}}]}").?;
    try testing.expectEqualStrings("https://s/1", basic.href.?);
    try testing.expectEqualStrings("https://h/v", basic.verify.?);
    try testing.expectEqual(0, basic.chunk);
    const many = "{\"objects\":[{\"actions\":{\"upload\":{\"header\":{\"chunk_size\":\"5\",\"00001\":\"https://s/a\",\"00002\":\"https://s/b\"},\"href\":\"https://h/done\"}}}]}";
    try testing.expectEqual(5, readPlan(many).?.chunk);
    try testing.expectEqualStrings("https://s/b", partOf(many, 2).?);
    try testing.expectEqual(null, partOf(many, 3));
}

const support = @import("test_support.sig");
const Seen = struct {
    var server: support.Server = .{};
    var ex: http.Exchange = .{};
    var commit: [64 << 10]u8 = undefined;
    var answer: [64 << 10]u8 = undefined;
    var block: [4096]u8 = undefined;
    var body: [8192]u8 = undefined;
    var body_len: usize = 0;
    var parts: [64]u8 = undefined;
    var parts_len: usize = 0;
    var token_at_store = false;
    fn handler(s: *support.Server, c: *support.Conn) void {
        const words = c.readBody();
        const good = std.mem.eql(u8, c.header("authorization") orelse "", "Bearer hf_x");
        if (c.is("PUT /part/")) {
            if (c.header("authorization") != null) token_at_store = true;
            @memcpy(parts[parts_len..][0..words.len], words);
            parts_len += words.len;
            return c.print("HTTP/1.1 200 OK\r\nETag: \"m{s}\"\r\nContent-Length: 0\r\n\r\n", .{c.target()["/part/".len..]});
        }
        if (c.is("POST /done")) return c.ok("{}");
        if (!good) return c.send("HTTP/1.1 401 X\r\nContent-Length: 31\r\n\r\n{\"error\":\"Invalid credentials\"}");
        if (c.is("POST /api/repos/create")) return c.send("HTTP/1.1 409 Conflict\r\nContent-Length: 2\r\n\r\n{}");
        if (c.is("POST /api/datasets/me/set/preupload/main")) return c.ok(if (std.mem.find(u8, words, "README") != null) "{\"files\":[{\"path\":\"README.md\",\"uploadMode\":\"regular\"}]}" else "{\"files\":[{\"path\":\"data\",\"uploadMode\":\"lfs\"}]}");
        if (c.is("POST /datasets/me/set.git/info/lfs/objects/batch")) {
            var out: [600]u8 = undefined;
            const p = s.listener.port;
            return c.ok(std.fmt.bufPrint(&out, "{{\"objects\":[{{\"actions\":{{\"upload\":{{\"href\":\"http://127.0.0.1:{d}/done\",\"header\":{{\"chunk_size\":\"6\",\"00001\":\"http://127.0.0.1:{d}/part/1\",\"00002\":\"http://127.0.0.1:{d}/part/2\"}}}}}}}}]}}", .{ p, p, p }) catch unreachable);
        }
        if (c.is("POST /api/datasets/me/set/commit/main")) {
            body_len = @min(words.len, body.len);
            @memcpy(body[0..body_len], words[0..body_len]);
            return c.ok("{\"commitUrl\":\"x\"}");
        }
        c.send("HTTP/1.1 404 X\r\nContent-Length: 0\r\n\r\n");
    }
};
test "hub_publish: a dataset in parts and its card in one commit" {
    try Seen.server.start(Seen.handler, null);
    defer Seen.server.finish();
    var url: [64]u8 = undefined;
    var p: Publisher = .{ .exchange = &Seen.ex, .base = Seen.server.url(&url, ""), .token = "hf_x", .commit = &Seen.commit, .answer = &Seen.answer, .block = &Seen.block };
    const files = [_]File{ .{ .path = "README.md", .text = "# Hi" }, .{ .path = "data/train.jsonl", .text = "0123456789" } };
    try p.run(.{ .kind = .dataset, .owner = "me", .name = "set", .files = &files, .message = "a \"b\"" });
    try testing.expectEqualStrings("0123456789", Seen.parts[0..Seen.parts_len]);
    try testing.expect(!Seen.token_at_store);
    const said = Seen.body[0..Seen.body_len];
    try testing.expect(std.mem.startsWith(u8, said, "{\"key\":\"header\",\"value\":{\"summary\":\"a \\\"b\\\"\""));
    try testing.expect(std.mem.find(u8, said, "\"content\":\"IyBIaQ==\"") != null);
    // SHA-256 of "0123456789"
    try testing.expect(std.mem.find(u8, said, "\"oid\":\"84d89877f0d4041efb6bf91a16f0248f2fd573e6af05c19f96bedb9f882f7882\",\"size\":10") != null);
    p.token = "hf_y";
    try testing.expectError(error.TokenRejected, p.run(.{ .kind = .dataset, .owner = "me", .name = "set", .files = &files }));
}

test "hub_publish: what ModelScope keeps in its store, and its answers" {
    try testing.expect(scopeStored(.model, "a/model.safetensors", 10));
    try testing.expect(!scopeStored(.model, "tokenizer.json", 10));
    try testing.expect(scopeStored(.model, "tokenizer.json", (64 << 10) + 1));
    try testing.expect(!scopeStored(.model, "readme.md", 1 << 20));
    try testing.expect(scopeStored(.dataset, "data/train.jsonl", 3));
    try testing.expect(!scopeStored(.model, "data/train.jsonl", 3));
    try testing.expect(scopeGood(""));
    try testing.expect(scopeGood("{\"Code\":200,\"Success\":true}"));
    try testing.expect(!scopeGood("{\"Code\":10010205001,\"Success\":false}"));
    const there = "{\"Code\":200,\"Data\":{\"objects\":[]}}";
    try testing.expect(scopePlan(there, "ab") == .there);
    const wanted = "{\"Data\":{\"objects\":[{\"oid\":\"cd\",\"size\":1},{\"oid\":\"ab\",\"actions\":{\"upload\":{\"href\":\"https://s/1\"}}}]}}";
    try testing.expectEqualStrings("https://s/1", scopePlan(wanted, "ab").send);
    try testing.expect(scopePlan(wanted, "cd") == .there);
    try testing.expect(scopePlan("{\"Data\":{\"objects\":[{\"oid\":\"ab\",\"actions\":{\"upload\":{}}}]}}", "ab") == .bad);
    try testing.expect(within("lfs.modelscope.cn", "modelscope.cn"));
    try testing.expect(!within("evilmodelscope.cn", "modelscope.cn"));
}

const Scope = struct {
    var server: support.Server = .{};
    var made: bool = false;
    var sent: [64]u8 = undefined;
    var sent_len: usize = 0;
    var body: [8192]u8 = undefined;
    var body_len: usize = 0;
    fn handler(s: *support.Server, c: *support.Conn) void {
        const words = c.readBody();
        const good = std.mem.eql(u8, c.header("authorization") orelse "", "Bearer ms-x") and std.mem.eql(u8, c.header("cookie") orelse "", "m_session_id=ms-x");
        if (!good) return c.send("HTTP/1.1 401 X\r\nContent-Length: 25\r\n\r\n{\"Message\":\"unknown key\"}");
        if (c.is("GET /modelscope/api/v1/datasets/me/set ")) return if (made) c.ok("{\"Code\":200,\"Data\":{}}") else c.send("HTTP/1.1 404 X\r\nContent-Length: 0\r\n\r\n");
        if (c.is("POST /modelscope/openapi/v1/datasets ")) {
            made = std.mem.eql(u8, words, "{\"owner\":\"me\",\"repo_name\":\"set\",\"visibility\":\"private\"}");
            return c.ok("{\"success\":true,\"data\":{}}");
        }
        if (c.is("POST /modelscope/api/v1/repos/datasets/me/set/info/lfs/objects/batch ")) {
            var out: [400]u8 = undefined;
            const oid = member(words[std.mem.find(u8, words, "[{").? + 1 ..], "oid").?;
            return c.ok(std.fmt.bufPrint(&out, "{{\"Code\":200,\"Success\":true,\"Data\":{{\"objects\":[{{\"oid\":\"{s}\",\"actions\":{{\"upload\":{{\"href\":\"http://127.0.0.1:{d}/blob\"}}}}}}]}}}}", .{ oid, s.listener.port }) catch unreachable);
        }
        if (c.is("PUT /blob ")) {
            sent_len = @min(words.len, sent.len);
            @memcpy(sent[0..sent_len], words[0..sent_len]);
            return c.ok("{\"Code\":200}");
        }
        if (c.is("POST /modelscope/api/v1/repos/datasets/me/set/commit/master ")) {
            body_len = @min(words.len, body.len);
            @memcpy(body[0..body_len], words[0..body_len]);
            return c.ok("{\"Code\":200,\"Success\":true,\"Data\":{}}");
        }
        c.send("HTTP/1.1 404 X\r\nContent-Length: 0\r\n\r\n");
    }
};
test "hub_publish: a dataset on ModelScope" {
    try Scope.server.start(Scope.handler, null);
    defer Scope.server.finish();
    var url: [64]u8 = undefined;
    var p: Publisher = .{ .exchange = &Seen.ex, .base = Scope.server.url(&url, "/modelscope"), .token = "ms-x", .commit = &Seen.commit, .answer = &Seen.answer, .block = &Seen.block };
    const files = [_]File{ .{ .path = "README.md", .text = "# Hi", .if_new = true }, .{ .path = "data/train.jsonl", .text = "0123456789" } };
    try p.run(.{ .kind = .dataset, .owner = "me", .name = "set", .files = &files, .message = "Up" });
    try testing.expect(!p.existed);
    try testing.expectEqualStrings("0123456789", Scope.sent[0..Scope.sent_len]);
    try testing.expectEqualStrings("{\"commit_message\":\"Up\",\"actions\":[{\"action\":\"create\",\"path\":\"README.md\",\"type\":\"normal\",\"size\":4,\"sha256\":\"\",\"content\":\"IyBIaQ==\",\"encoding\":\"base64\"},{\"action\":\"create\",\"path\":\"data/train.jsonl\",\"type\":\"lfs\",\"size\":10,\"sha256\":\"84d89877f0d4041efb6bf91a16f0248f2fd573e6af05c19f96bedb9f882f7882\",\"content\":\"\",\"encoding\":\"\"}]}", Scope.body[0..Scope.body_len]);
    // The second time the page stays as it is.
    try p.run(.{ .kind = .dataset, .owner = "me", .name = "set", .files = &files, .message = "Up" });
    try testing.expect(p.existed);
    try testing.expect(std.mem.find(u8, Scope.body[0..Scope.body_len], "README") == null);
    p.token = "ms-y";
    try testing.expectError(error.TokenRejected, p.run(.{ .kind = .dataset, .owner = "me", .name = "set", .files = &files }));
    try testing.expectEqualStrings("unknown key", p.message());
}
