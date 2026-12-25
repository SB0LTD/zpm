//! Opens the source of a recipe: a table file, a dataset on the Hub,
//! documents, or repositories on GitHub. Documents and repositories are
//! first written as rows into `source.jsonl` in a folder the app gives;
//! that file is whole or not there. Table files and Hub datasets are read
//! where they are.
//!
//! Blocks while it reads: use a thread. `note` then says what is wrong, in
//! words for the user, never with a key in them.
const std = @import("std");
const json = @import("json_pull");
const worker = @import("worker_thread");
const services = @import("studio_services");
const know = @import("studio_knowledge");
const rows = @import("rows.sig");
const source = @import("source.sig");
const dataset = @import("dataset.sig");
const recipe = @import("recipe.sig");
const runner = @import("runner.sig");
const writer = @import("writer.sig");
const validate = @import("validate.sig");
const ops = @import("ops.sig");
const sys = services.sys;
const http = services.http_stream;
const Cancel = http.Cancel;
const Value = rows.Value;

pub const max_files = 1000;

/// The client's response, whose module is not one of ours.
const Head = blk: {
    const F = @typeInfo(@typeInfo(@FieldType(http.Sink, "on_head")).optional.child).pointer.child;
    break :blk @typeInfo(@typeInfo(F).@"fn".param_types[1].?).pointer.child;
};

pub const Memory = struct {
    data: dataset.Memory,
    /// A whole document, or an answer of a server.
    file: []u8,
    extract: know.extract.Work,
    doc: know.doc.Memory,
    chunks: []know.chunk.Chunk,
    /// One row on its way.
    row: []u8,
};
pub const Size = struct {
    window: usize = 1 << 20,
    cell: usize = 4 << 20,
    pages: usize = 64 << 20,
    file: usize = 64 << 20,
    scratch: usize = 64 << 20,
    text: usize = 32 << 20,
    blocks: usize = 1 << 18,
    doc_pages: usize = 1 << 14,
    chunks: usize = 1 << 17,
    pdf_objects: usize = 1 << 17,
    pdf_bytes: usize = 32 << 20,
};
pub fn Storage(comptime size: Size) type {
    return struct {
        data: dataset.Storage(size.window, size.cell, size.pages) = undefined,
        file: [size.file]u8 = undefined,
        extract: know.extract.Storage(size.scratch, size.pdf_objects, size.pdf_bytes) = undefined,
        doc: know.doc.Storage(size.text, size.blocks, size.doc_pages) = undefined,
        chunks: [size.chunks]know.chunk.Chunk = undefined,
        row: [size.cell]u8 = undefined,

        pub fn memory(s: *@This()) Memory {
            return .{ .data = s.data.memory(), .file = &s.file, .extract = s.extract.work(), .doc = s.doc.memory(), .chunks = &s.chunks, .row = &s.row };
        }
    };
}

pub const Options = struct {
    /// Where `source.jsonl` goes; made when it is not there.
    folder: []const u8,
    cancel: *Cancel,
    /// The key itself, not its name.
    token: []const u8 = "",
    hub: []const u8 = services.hub.default_base,
    github: []const u8 = "https://api.github.com",
    /// Use a `source.jsonl` that is already there: to go on with a run.
    again: bool = false,
};

pub const Error = error{
    /// See `note`.
Failed, Cancelled };

pub const Progress = struct { what: []const u8, done: u64, total: u64, rows: u64, waiting_s: u32 };

/// Large (about 6 MB besides its memory): static storage.
pub const Source = struct {
    mem: Memory,
    data: dataset.Dataset = undefined,
    file: source.File = .{},
    remote: source.Remote = undefined,
    exchange: http.Exchange = .{},
    out: writer.FileSink = .{},
    parts: [max_files]Part = undefined,
    n_parts: usize = 0,
    part: usize = 0,
    names: rows.Arena = undefined,
    names_buf: [128 << 10]u8 = undefined,
    note_buf: [300]u8 = undefined,
    note_len: usize = 0,
    /// Documents or items that could not be read; the first is in `note`.
    left_out: u32 = 0,
    total: u64 = 0,
    print: u64 = 0,
    token: []const u8 = "",
    cancel: *Cancel = undefined,
    mutex: worker.Mutex = .{},
    progress: Progress = .{ .what = "", .done = 0, .total = 0, .rows = 0, .waiting_s = 0 },
    limit: Limit = .{},

    const Part = struct { url: []const u8, name: []const u8, size: u64, first: u64 = 0, count: u64 = 0 };
    const Limit = struct { remaining: ?u64 = null, reset: ?i64 = null, after: ?u64 = null };

    pub fn note(s: *const Source) []const u8 {
        return s.note_buf[0..s.note_len];
    }
    fn fail(s: *Source, comptime fmt: []const u8, args: anytype) Error {
        var w: std.Io.Writer = .fixed(&s.note_buf);
        w.print(fmt, args) catch {};
        s.note_len = rows.cut(w.buffered(), s.note_buf.len).len;
        return error.Failed;
    }
    pub fn now(s: *Source) Progress {
        s.mutex.lock();
        defer s.mutex.unlock();
        return s.progress;
    }
    fn tell(s: *Source, what: []const u8, done: u64, total: u64) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        s.progress.what = what;
        s.progress.done = done;
        s.progress.total = total;
    }

    pub fn close(s: *Source) void {
        s.file.close();
    }

    pub fn open(s: *Source, r: *const recipe.Recipe, o: Options) Error!void {
        const i = r.source() orelse return s.fail("The recipe has no source.", .{});
        s.note_len = 0;
        s.left_out = 0;
        s.n_parts = 0;
        s.part = 0;
        s.token = o.token;
        s.cancel = o.cancel;
        s.names = .{ .buf = &s.names_buf };
        s.progress = .{ .what = "", .done = 0, .total = 0, .rows = 0, .waiting_s = 0 };
        switch (r.all()[i].kind) {
            .source_file => {
                const path = r.text(i, "path", &s.names) catch return s.fail("The path is too long.", .{});
                try s.openFile(path);
            },
            .source_hub => try s.openHub(r, i, o),
            .source_documents, .source_github => {
                var b: [sys.path_max]u8 = undefined;
                sys.makeDirs(o.folder) catch return s.fail("The folder for the source cannot be made.", .{});
                const path = sys.join(&b, o.folder, "source.jsonl") catch return s.fail("The path is too long.", .{});
                if (!o.again or !sys.exists(path)) {
                    s.out.open(path) catch return s.fail("The rows of the source cannot be written.", .{});
                    (if (r.all()[i].kind == .source_documents) s.documents(r, i) else s.github(r, i, o)) catch |err| {
                        s.out.abandon();
                        return err;
                    };
                    s.out.finish() catch return s.fail("The rows of the source cannot be written. Is the disk full?", .{});
                }
                try s.openFile(path);
            },
            else => unreachable,
        }
        if (s.total == 0) return s.fail("The source has no rows.", .{});
    }

    /// Any table file, for a preview too.
    pub fn openFile(s: *Source, path: []const u8) Error!void {
        s.file.close();
        s.file.open(path) catch return s.fail("The file cannot be opened: {s}", .{path});
        s.data.open(s.file.source(), sys.baseName(path), .{}, s.mem.data) catch |err| return s.dataFault(err);
        s.tell("Counting rows", 0, 0);
        s.total = s.data.count(s.cancel) catch |err| return s.dataFault(err);
        const st = sys.stat(path) catch return s.fail("The file cannot be opened: {s}", .{path});
        var h = std.hash.Wyhash.init(st.size);
        h.update(sys.baseName(path));
        // Rows we wrote ourselves may be written again the same.
        if (!std.mem.eql(u8, sys.baseName(path), "source.jsonl")) h.update(std.mem.asBytes(&st.modified_ms));
        s.print = h.final();
        s.n_parts = 0;
    }
    fn dataFault(s: *Source, err: anyerror) Error {
        if (err == error.Cancelled) return error.Cancelled;
        if (s.n_parts > 0 and s.remote.failure != null) return s.fail("The dataset cannot be loaded: {t}.", .{s.remote.failure.?});
        return s.fail("{s}", .{dataset.explain(err)});
    }

    pub fn feed(s: *Source) runner.Feed {
        return .{ .ctx = s, .total = s.total, .print = s.print, .read = read };
    }
    fn read(ctx: *anyopaque, i: u64, out: []u8) error{ Failed, TooLarge }![]const u8 {
        const s: *Source = @ptrCast(@alignCast(ctx));
        var at = i;
        if (s.n_parts > 0) {
            const k = for (s.parts[0..s.n_parts], 0..) |p, k| {
                if (i < p.first + p.count) break k;
            } else return error.Failed;
            if (k != s.part) s.openPart(k) catch return error.Failed;
            at -= s.parts[k].first;
        }
        if (s.data.at != at) s.data.seek(at) catch return error.Failed;
        const got = s.data.next(out) catch |err| return if (err == error.RowTooLarge) error.TooLarge else error.Failed;
        return got orelse error.Failed;
    }

    /// Names of the columns, as a JSON list for the source's "columns".
    pub fn columnsText(s: *const Source, out: []u8) error{TextFull}![]const u8 {
        var w = json.Writer.init(out);
        w.beginArray();
        for (s.data.columns()) |c| w.string(c.name);
        w.endArray();
        return if (w.overflow) error.TextFull else w.bytes();
    }

    // ── The Hub ─────────────────────────────────────────────────────────────

    fn openHub(s: *Source, r: *const recipe.Recipe, i: usize, o: Options) Error!void {
        const long = "The settings of the source are too long.";
        const id = r.text(i, "dataset", &s.names) catch return s.fail(long, .{});
        const subset = r.text(i, "subset", &s.names) catch return s.fail(long, .{});
        const split = r.text(i, "split", &s.names) catch return s.fail(long, .{});
        const revision = r.text(i, "revision", &s.names) catch return s.fail(long, .{});
        s.tell("Looking up the dataset", 0, 0);
        var client: services.hub.Client = .{ .exchange = &s.exchange, .buffer = s.mem.file[0 .. s.mem.file.len / 2], .base = o.hub, .token = s.token, .cancel = s.cancel };
        const S = struct {
            var files: [20_000]services.hub.File = undefined; // (one source is opened at a time)
            var lock: worker.Mutex = .{};
        };
        S.lock.lock();
        defer S.lock.unlock();
        var arena: services.text.Arena = .{ .buf = s.mem.file[s.mem.file.len / 2 ..] };
        const files = client.files(.dataset, id, revision, &S.files, &arena) catch |err| return switch (err) {
            error.Cancelled => error.Cancelled,
            error.NotFound => s.fail("There is no dataset \"{s}\", or it is private and needs a token.", .{id}),
            else => s.fail("The dataset cannot be loaded. {s}", .{client.detail.message()}),
        };
        const found = choose(files, subset, split);
        if (found.n == 0) return s.fail("No data files of the split \"{s}\" were found{s}{s}. Look at the files of the dataset, and try the version refs/convert/parquet.", .{ split, if (subset.len > 0) " in the subset " else "", subset });
        if (found.subsets) return s.fail("This dataset has several subsets. Write the name of one, such as \"{s}\".", .{found.example});
        var h = std.hash.Wyhash.init(0);
        var url: [http.url_max]u8 = undefined;
        var first: u64 = 0;
        for (files) |f| {
            if (!found.takes(f.path, subset, split)) continue;
            if (s.n_parts == s.parts.len) return s.fail("The dataset has more than {d} files in this split.", .{max_files});
            s.parts[s.n_parts] = .{
                .url = s.names.add(client.fileUrl(.dataset, id, revision, f.path, &url) catch return s.fail(long, .{})) catch return s.fail("The dataset has too many files.", .{}),
                .name = s.names.add(sys.baseName(f.path)) catch return s.fail("The dataset has too many files.", .{}),
                .size = f.size,
            };
            h.update(f.path);
            h.update(std.mem.asBytes(&f.size));
            s.n_parts += 1;
        }
        for (s.parts[0..s.n_parts], 0..) |*p, k| {
            s.tell("Counting rows", k, s.n_parts);
            try s.openPart(k);
            p.first = first;
            p.count = s.data.count(s.cancel) catch |err| return s.dataFault(err);
            first += p.count;
        }
        s.total = first;
        s.print = h.final();
    }
    fn openPart(s: *Source, k: usize) Error!void {
        const p = &s.parts[k];
        s.part = max_files;
        s.remote.open(&s.exchange, p.url, p.size, s.token, s.cancel) catch return s.fail("The address of the dataset is not valid.", .{});
        s.data.open(s.remote.source(), p.name, .{}, s.mem.data) catch |err| return s.dataFault(err);
        s.part = k;
    }

    // ── Documents ───────────────────────────────────────────────────────────

    fn documents(s: *Source, r: *const recipe.Recipe, i: usize) Error!void {
        const size: u32 = @intCast(r.integer(i, "size"));
        const overlap: u32 = @intCast(r.integer(i, "overlap"));
        var n: u64 = 0;
        var it = r.get(i, "paths").items();
        while (it.next()) |_| n += 1;
        it = r.get(i, "paths").items();
        var k: u64 = 0;
        while (it.next()) |v| : (k += 1) {
            if (s.cancel.requested()) return error.Cancelled;
            s.tell("Reading documents", k, n);
            var b: [sys.path_max]u8 = undefined;
            const path = json.unescape(v.escaped() orelse "", &b) orelse return s.fail("A path is too long.", .{});
            s.document(path, size, overlap) catch |err| {
                if (err == error.Cancelled) return error.Cancelled;
                // One bad file does not take the others with it.
                s.left_out += 1;
                if (s.left_out == 1) _ = s.fail("{s}: {s}", .{ sys.baseName(path), switch (err) {
                    error.CannotRead => "The file cannot be opened.",
                    error.TooManyChunks => "The document makes too many pieces. Make them longer.",
                    error.TooLarge => "The file is too large.",
                    error.WriteFailed => "The rows cannot be written.",
                    else => |e| know.extract.explain(@errorCast(e)),
                } }) catch {};
                if (err == error.WriteFailed) return error.Failed;
            };
        }
        if (s.progress.rows == 0) return if (s.left_out > 0) error.Failed else s.fail("The documents have no text.", .{});
    }
    fn document(s: *Source, path: []const u8, size: u32, overlap: u32) (know.extract.Error || error{ CannotRead, TooManyChunks, WriteFailed })!void {
        const bytes = sys.readFile(path, s.mem.file) catch |err| return if (err == error.BufferTooSmall) error.TooLarge else error.CannotRead;
        var doc: know.doc.Doc = .init(s.mem.doc);
        _ = try know.extract.read(sys.baseName(path), bytes, .{}, s.mem.extract, &doc);
        for (try know.chunk.split(&doc, .{ .max = size, .min = size / 4, .overlap = overlap }, s.mem.chunks), 1..) |c, n| {
            var w = json.Writer.init(s.mem.row);
            w.beginObject();
            w.field("text", doc.text()[c.start..c.end]);
            w.field("file", sys.baseName(path));
            w.key("piece");
            w.int(@intCast(n));
            w.endObject();
            if (w.overflow) return error.TooLarge;
            try s.put(&w);
        }
    }
    fn put(s: *Source, w: *const json.Writer) error{WriteFailed}!void {
        const k = s.out.sink();
        try k.write(k.ctx, w.bytes());
        try k.write(k.ctx, "\n");
        s.mutex.lock();
        s.progress.rows += 1;
        s.mutex.unlock();
    }

    // ── GitHub ──────────────────────────────────────────────────────────────

    fn github(s: *Source, r: *const recipe.Recipe, i: usize, o: Options) Error!void {
        const want = r.integer(i, "items");
        const with = r.flag(i, "comments");
        const most = r.integer(i, "comment_limit");
        var n: u64 = 0;
        var it = r.get(i, "repositories").items();
        while (it.next()) |_| n += 1;
        it = r.get(i, "repositories").items();
        var k: u64 = 0;
        while (it.next()) |v| : (k += 1) {
            var b: [200]u8 = undefined;
            const repo = validate.repository(json.unescape(v.escaped() orelse "", &b) orelse "") orelse return s.fail("A repository is not written as owner/name.", .{});
            s.tell("Reading repositories", k, n);
            for ([_]Item{ .issue, .pull, .commit }, [_][]const u8{ "issues", "pulls", "commits" }) |kind, field| {
                if (r.flag(i, field)) try s.items(o, repo, kind, want, if (with) most else 0);
            }
        }
    }
    const Item = enum { issue, pull, commit };

    fn items(s: *Source, o: Options, repo: []const u8, kind: Item, want: u64, comments: u64) Error!void {
        // Issues and pull requests come in one list; what is not wanted is
        // passed over, up to a bound.
        const part = 4;
        const list = s.mem.file[0 .. s.mem.file.len / part * (part - 1)];
        const talk = s.mem.file[list.len..];
        var got: u64 = 0;
        var page: u64 = 1;
        while (got < want and page <= 200) : (page += 1) {
            var url: [600]u8 = undefined;
            const path = std.fmt.bufPrint(&url, "{s}/repos/{s}/{s}per_page=100&page={d}", .{ o.github, repo, if (kind == .commit) "commits?" else "issues?state=all&", page }) catch return s.fail("A repository's name is too long.", .{});
            const body = try s.ask(path, list, repo);
            var it = (Value{ .raw = body }).items();
            var seen: usize = 0;
            while (it.next()) |x| : (seen += 1) {
                if (got == want) break;
                const pull = x.get("pull_request").kind() == .object;
                if (kind != .commit and pull != (kind == .pull)) continue;
                var w = json.Writer.init(s.mem.row);
                w.beginObject();
                w.field("repository", repo);
                w.field("kind", @tagName(kind));
                if (kind == .commit) {
                    const c = x.get("commit");
                    copy(&w, "id", x.get("sha"));
                    copy(&w, "text", c.get("message"));
                    copy(&w, "author", c.get("author").get("name"));
                    copy(&w, "date", c.get("author").get("date"));
                } else {
                    copy(&w, "number", x.get("number"));
                    copy(&w, "title", x.get("title"));
                    copy(&w, "text", x.get("body"));
                    copy(&w, "author", x.get("user").get("login"));
                    copy(&w, "date", x.get("created_at"));
                    copy(&w, "state", x.get("state"));
                    w.key("labels");
                    w.beginArray();
                    var l = x.get("labels").items();
                    while (l.next()) |y| if (y.get("name").kind() == .string) w.raw(y.get("name").raw);
                    w.endArray();
                    w.key("comments");
                    w.beginArray();
                    if (comments > 0 and (x.get("comments").int(u64) orelse 0) > 0) {
                        const p2 = std.fmt.bufPrint(&url, "{s}/repos/{s}/issues/{d}/comments?per_page={d}", .{ o.github, repo, x.get("number").int(u64) orelse 0, @min(100, comments) }) catch return s.fail("A repository's name is too long.", .{});
                        var c = (Value{ .raw = try s.ask(p2, talk, repo) }).items();
                        var m: u64 = 0;
                        while (c.next()) |y| : (m += 1) {
                            if (m == comments) break;
                            w.beginObject();
                            copy(&w, "author", y.get("user").get("login"));
                            copy(&w, "text", y.get("body"));
                            w.endObject();
                        }
                    }
                    w.endArray();
                }
                w.endObject();
                got += 1;
                if (w.overflow) {
                    s.left_out += 1;
                    if (s.left_out == 1) _ = s.fail("{s}: an entry is too long and was left out.", .{repo}) catch {};
                    continue;
                }
                s.put(&w) catch return s.fail("The rows cannot be written.", .{});
            }
            if (seen < 100) break;
        }
    }
    fn copy(w: *json.Writer, key: []const u8, v: Value) void {
        w.key(key);
        w.raw(if (v.kind() == .missing) "null" else v.raw);
    }

    /// One answer; waits when GitHub says that it was asked too often.
    fn ask(s: *Source, url: []const u8, out: []u8, repo: []const u8) Error![]const u8 {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (s.cancel.requested()) return error.Cancelled;
            s.limit = .{};
            var into: Page = .{ .s = s, .body = .{ .out = out } };
            const got = s.exchange.run(.{
                .url = url,
                .bearer = s.token,
                .headers = "Accept: application/vnd.github+json\r\nX-GitHub-Api-Version: 2022-11-28\r\n",
                .cancel = s.cancel,
                .total_ms = 120_000,
            }, .{ .ctx = &into, .on_head = Page.head, .on_data = Page.data }) catch |err| {
                if (err == error.Cancelled) return error.Cancelled;
                if (into.body.len == out.len) return s.fail("{s}: GitHub's answer is too large.", .{repo});
                if (tries < 3) {
                    try s.wait(@as(u64, 1) << @intCast(tries));
                    continue;
                }
                return s.fail("{s}: GitHub cannot be reached ({t}).", .{ repo, err });
            };
            const l = s.limit;
            const limited = got.status == 429 or (got.status == 403 and (l.remaining == 0 or l.after != null));
            if (limited) {
                const until: u64 = if (l.after) |a| a else if (l.reset) |t| @intCast(@max(1, t - sys.unixSeconds() + 1)) else 60;
                if (tries > 20 or until > 2 * 3600) return s.fail("GitHub allows no more requests for {d} minutes. A token allows more.", .{until / 60});
                try s.wait(until);
                continue;
            }
            switch (got.status) {
                200 => {},
                401 => return s.fail("GitHub does not accept the token.", .{}),
                404 => return s.fail("There is no repository \"{s}\", or it is private and needs a token.", .{repo}),
                409 => return "[]", // an empty repository has no commits
                500...599 => if (tries < 3) {
                    try s.wait(@as(u64, 1) << @intCast(tries));
                    continue;
                } else return s.fail("{s}: GitHub answers with an error ({d}).", .{ repo, got.status }),
                else => return s.fail("{s}: GitHub answers with an error ({d}).", .{ repo, got.status }),
            }
            const body = into.body.body();
            if (!rows.valid(body) or Value.of(body).kind() != .list) return s.fail("{s}: GitHub's answer cannot be read.", .{repo});
            return body;
        }
    }
    const Page = struct {
        s: *Source,
        body: http.Collector,
        fn head(ctx: *anyopaque, h: *const Head) bool {
            const p: *Page = @ptrCast(@alignCast(ctx));
            const n = struct {
                fn of(v: ?[]const u8) ?u64 {
                    return services.text.parseU64(v orelse return null);
                }
            };
            p.s.limit = .{ .remaining = n.of(h.header("x-ratelimit-remaining")), .reset = if (n.of(h.header("x-ratelimit-reset"))) |t| @intCast(@min(t, 1 << 40)) else null, .after = n.of(h.header("retry-after")) };
            return true;
        }
        fn data(ctx: *anyopaque, bytes: []const u8) bool {
            const p: *Page = @ptrCast(@alignCast(ctx));
            return http.Collector.onData(&p.body, bytes);
        }
    };
    fn wait(s: *Source, seconds: u64) Error!void {
        const end = sys.monotonicMs() + seconds * 1000;
        while (true) {
            const t = sys.monotonicMs();
            s.mutex.lock();
            s.progress.waiting_s = if (t >= end) 0 else @intCast(@min(1 << 30, (end - t + 999) / 1000));
            s.mutex.unlock();
            if (t >= end) return;
            if (s.cancel.requested()) return error.Cancelled;
            worker.sleepMicroseconds(@as(u64, @min(50, end - t)) * 1000);
        }
    }
};

// ── Which files of a dataset ────────────────────────────────────────────────

const split_words = [_][]const u8{ "train", "test", "validation", "valid", "val", "dev", "eval", "evaluation" };

const Choice = struct {
    n: usize = 0,
    parquet: bool = false,
    /// No file names a split: all of them are "train".
    unnamed: bool = false,
    subsets: bool = false,
    example: []const u8 = "",

    fn takes(c: *const Choice, path: []const u8, subset: []const u8, split: []const u8) bool {
        const f = dataset.formatOf(path) orelse return false;
        if (f == .text or !isData(path) or (c.parquet and f != .parquet)) return false;
        if (subset.len > 0 and !hasPart(path, subset)) return false;
        return if (c.unnamed) std.mem.eql(u8, split, "train") else namesSplit(path, split);
    }
};

/// Datasets name their files by custom: a split's word in the name or the
/// folder, and a folder for each subset. The description at the top of the
/// dataset's page can say otherwise; it is not read.
fn choose(files: []const services.hub.File, subset: []const u8, split: []const u8) Choice {
    var c: Choice = .{ .unnamed = true };
    for (files) |f| {
        if (!isData(f.path)) continue;
        if (dataset.formatOf(f.path) == .parquet) c.parquet = true;
        for (split_words) |w| if (namesSplit(f.path, w)) {
            c.unnamed = false;
        };
    }
    var folder: ?[]const u8 = null;
    for (files) |f| if (c.takes(f.path, subset, split)) {
        c.n += 1;
        if (subset.len > 0) continue;
        // One split in several folders: those are subsets.
        var top = sys.dirName(f.path);
        if (std.mem.eql(u8, sys.baseName(top), split)) top = sys.dirName(top);
        if (folder) |x| {
            if (!std.mem.eql(u8, x, top)) {
                c.subsets = true;
                c.example = sys.baseName(top);
            }
        } else folder = top;
    };
    return c;
}
fn isData(path: []const u8) bool {
    const f = dataset.formatOf(path) orelse return false;
    if (f == .text) return false;
    const base = sys.baseName(path);
    for ([_][]const u8{ "dataset_infos.json", "dataset_info.json", "config.json", "state.json", "package.json" }) |n| if (std.mem.eql(u8, base, n)) return false;
    return base[0] != '.' and path[0] != '.';
}
/// `word` as a whole part of the path: between /, -, _ and dots.
fn namesSplit(path: []const u8, word: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, path, at, word)) |k| : (at = k + 1) {
        const before = k == 0 or std.mem.findScalar(u8, "/-_.", path[k - 1]) != null;
        const e = k + word.len;
        if (before and (e == path.len or std.mem.findScalar(u8, "/-_.", path[e]) != null)) return true;
    }
    return false;
}
fn hasPart(path: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |p| if (std.mem.eql(u8, p, name) or (std.mem.startsWith(u8, p, name) and p.len > name.len and std.mem.findScalar(u8, "-_.", p[name.len]) != null)) return true;
    return false;
}

test "sources: which files of a dataset" {
    const t = std.testing;
    const F = services.hub.File;
    const c = struct {
        fn f(comptime paths: []const []const u8, subset: []const u8, split: []const u8) Choice {
            var files: [paths.len]F = undefined;
            for (paths, &files) |p, *x| x.* = .{ .path = p, .size = 1 };
            return choose(&files, subset, split);
        }
    }.f;
    try t.expectEqual(@as(usize, 2), c(&.{ "README.md", "data/train-00000-of-00002.parquet", "data/train-00001-of-00002.parquet", "data/test-00000-of-00001.parquet" }, "", "train").n);
    try t.expectEqual(@as(usize, 1), c(&.{ "alpaca.json", "dataset_infos.json", ".gitattributes" }, "", "train").n);
    try t.expectEqual(@as(usize, 0), c(&.{"alpaca.json"}, "", "test").n);
    const two = c(&.{ "en/train.jsonl", "de/train.jsonl" }, "", "train");
    try t.expect(two.subsets and two.n == 2);
    try t.expectEqual(@as(usize, 1), c(&.{ "en/train.jsonl", "de/train.jsonl" }, "de", "train").n);
    try t.expect(!c(&.{ "default/train/0000.parquet", "default/train/0001.parquet", "default/test/0000.parquet" }, "", "train").subsets);
    try t.expectEqual(@as(usize, 1), c(&.{ "a/train.csv", "a/train.parquet" }, "", "train").n);
}

const T = struct {
    var mem: Storage(.{ .window = 1 << 16, .cell = 1 << 17, .pages = 1 << 20, .file = 1 << 20, .scratch = 1 << 20, .text = 1 << 20, .blocks = 4096, .doc_pages = 64, .chunks = 4096, .pdf_objects = 256, .pdf_bytes = 1 << 16 }) = undefined;
    var s: Source = undefined;
    var from: recipe.Storage(4, 1 << 14, 0) = undefined;
    var r: recipe.Recipe = undefined;
    var cancel: Cancel = .{};
    var out: [1 << 17]u8 = undefined;
    var folder: [sys.path_max]u8 = undefined;
    fn dir() ![]const u8 {
        var b: [sys.path_max]u8 = undefined;
        const t = sys.env("STUDIO_TOOLS_TMP", &b) orelse try sys.tempDir(&b);
        return std.fmt.bufPrint(&folder, "{s}\\recipe-source-{x}", .{ t, sys.randomU64() });
    }
    fn clean(d: []const u8, names: []const []const u8) void {
        var b: [sys.path_max]u8 = undefined;
        for (names) |n| sys.removeFile(sys.join(&b, d, n) catch return) catch {};
        sys.removeEmptyDir(d) catch {};
    }
};

test "sources: documents become rows, and bad files are named" {
    const t = std.testing;
    const d = try T.dir();
    try sys.makeDirs(d);
    defer T.clean(d, &.{ "a.txt", "b.md", "c.rtf", "source.jsonl" });
    var b: [sys.path_max]u8 = undefined;
    try sys.writeFileAtomic(try sys.join(&b, d, "a.txt"), "First words here. " ** 20);
    try sys.writeFileAtomic(try sys.join(&b, d, "b.md"), "# Head\n\nSome \"text\".");
    try sys.writeFileAtomic(try sys.join(&b, d, "c.rtf"), "{\\rtf1 x}");
    T.r.init(T.from.memory());
    const i = try T.r.add(.source_documents, 0, 0);
    var l: [4096]u8 = undefined;
    var w = json.Writer.init(&l);
    w.beginArray();
    for ([_][]const u8{ "a.txt", "c.rtf", "b.md" }) |n| w.string(try sys.join(&b, d, n));
    w.endArray();
    try T.r.set(i, "paths", w.bytes());
    try T.r.set(i, "size", "100");
    try T.r.set(i, "overlap", "20");
    T.s = .{ .mem = T.mem.memory() };
    T.s.open(&T.r, .{ .folder = d, .cancel = &T.cancel }) catch |err| {
        std.debug.print("{s}\n", .{T.s.note()});
        return err;
    };
    defer T.s.close();
    try t.expectEqual(@as(u32, 1), T.s.left_out);
    try t.expect(std.mem.find(u8, T.s.note(), "c.rtf") != null);
    try t.expectEqualStrings("[\"text\",\"file\",\"piece\"]", try T.s.columnsText(&l));
    const f = T.s.feed();
    try t.expect(f.total >= 5);
    const last = try f.read(f.ctx, f.total - 1, &T.out);
    try t.expect(rows.get(last, "file").is("b.md"));
    const first = try f.read(f.ctx, 0, &T.out);
    try t.expect(rows.get(first, "piece").int(u8) == 1 and rows.get(first, "text").escaped().?.len <= 100);
}
