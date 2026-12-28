//! A knowledge base: documents in one file on disk, their passages in an
//! index in memory. Add, update when a file changed, remove, search, cite.
//!
//! On disk (a `record_log`) a document is its text, its layout (passages,
//! pages, section names) and, written last, a description that makes it
//! count: a crash in between leaves the state before. The index is made
//! again from the texts when a base is opened, so it can never disagree.
//!
//! One caller at a time. All memory is the caller's or of fixed size.
const std = @import("std");
const services = @import("studio_services");
const fulltext = @import("fulltext");
const json = @import("json_pull");
const document = @import("doc.sig");
const extract = @import("extract.sig");
const chunking = @import("chunk.sig");
const search_ = @import("search.sig");
const words = @import("words.sig");
const values = @import("json_value.sig");
const sys = services.sys;

pub const Config = struct {
    max_documents: u32 = 10_240,
    /// Passages, and room for replaced ones until the next rebuild.
    max_passages: u32 = 1 << 17,
    terms: u32 = 1 << 19,
    term_bytes: u32 = 8 << 20,
    postings: u32 = 24 << 20,
};

/// A small base, for a chat's own attachments.
pub const small: Config = .{ .max_documents = 256, .max_passages = 1 << 13, .terms = 1 << 16, .term_bytes = 1 << 20, .postings = 2 << 20 };

/// Working memory for one document at a time; bases may share it.
pub const Buffers = struct {
    /// The whole file as it is on disk.
    file: []u8,
    doc: document.Memory,
    /// `work.scratch` must be larger than `doc.text`.
    work: extract.Work,
    chunks: []chunking.Chunk,
};

pub const Stage = enum(u8) { reading, extracting, splitting, indexing, embedding, saving, done, _ };

pub const Event = struct {
    stage: Stage,
    /// Name of the document.
    name: []const u8,
    done: u32 = 0,
    /// 0 when not known.
    total: u32 = 0,
};

pub const Events = struct {
    ctx: *anyopaque,
    /// False stops the work; what was finished stays.
    call: *const fn (ctx: *anyopaque, e: Event) bool,
};

pub const Error = extract.Error || services.record_log.Error || search_.Error || error{
    /// No room for more documents, passages or words.
    BaseFull,
    TooManyChunks,
    NoSuchDocument,
    NoSuchFile,
    FileUnreadable,
    BuffersTooSmall,
};

pub fn explain(err: Error) []const u8 {
    return switch (err) {
        error.Busy => "The knowledge base is open in another program.",
        error.NewerFormat => "The knowledge base was written by a newer version of the program.",
        error.Full, error.BaseFull => "The knowledge base is full.",
        error.TooManyChunks => "The document is too long for a knowledge base.",
        error.DiskFailed => "The disk could not be written or read.",
        error.PathTooLong => "The path is too long.",
        error.NoSuchDocument => "This document is no longer in the knowledge base.",
        error.NoSuchFile => "The file no longer exists.",
        error.FileUnreadable => "The file could not be opened.",
        error.BuffersTooSmall => "There is not enough working memory for this document.",
        error.NoEmbeddingEngine => "Search by meaning needs an embedding model, and none is available. Search by words works.",
        error.EmbeddingFailed => "The embedding model failed.",
        error.EmptyQuery => "The question contains no words to search for.",
        else => |e| extract.explain(@errorCast(e)),
    };
}

pub const Outcome = struct {
    kind: enum { added, updated, unchanged, duplicate },
    id: u64,
    notes: document.Notes = .{},
    format: extract.Format = .text,
    passages: u32 = 0,
    text_bytes: u32 = 0,
    /// Pages of each kind that gave no text.
    scan_pages: u32 = 0,
    unreadable_pages: u32 = 0,
};

pub const AddOptions = struct {
    chunk: chunking.Options = .{},
    extract: extract.Options = .{},
    told: ?Told = null,
    events: ?Events = null,
    /// The full path when the document is a file to be watched for changes.
    path: []const u8 = "",
    size: u64 = 0,
    modified_ms: i64 = 0,
    folder: u64 = 0,
    /// Take the place of this document.
    replace: ?u64 = null,
    /// Read and cut a known document again although it did not change, for
    /// other `chunk` options.
    force: bool = false,
};

/// Words for files that hold none: the program looks at them.
pub const Told = struct {
    ctx: *anyopaque,
    /// The kind of a file of this name when `words` knows it; else null.
    takes: *const fn (ctx: *anyopaque, name: []const u8) ?extract.Format,
    /// Markdown about the file, written into `out`.
    words: *const fn (ctx: *anyopaque, path: []const u8, size: u64, modified_ms: i64, out: []u8) extract.Error![]const u8,
};

pub const Entry = struct {
    id: u64,
    rev: u32,
    live: bool = true,
    /// For folders: met in the present walk.
    seen: bool = false,
    hash: [32]u8,
    path_hash: u64,
    size: u64,
    modified_ms: i64,
    folder: u64,
    text_len: u32,
    /// Its passages stand in the index one after another.
    first: u32 = 0,
    count: u32 = 0,
};

pub const Info = struct {
    name: []const u8,
    path: []const u8,
    title: []const u8,
    format: extract.Format,
    unit: document.Unit,
    notes: document.Notes,
    size: u64,
    pages: u32,
    passages: u32,
    text_bytes: u32,
    added_ms: i64,
    updated_ms: i64,
};

/// A place in a document. Offsets are bytes of the document's text; those on
/// a page count from the start of that page.
pub const Citation = struct {
    document: u64,
    passage: u32,
    start: u32,
    end: u32,
    unit: document.Unit,
    /// Counted from 1; null for documents without pages.
    page: ?u32,
    last_page: ?u32,
    page_start: u32,
    /// On the last page.
    page_end: u32,
};

pub const Result = struct {
    citation: Citation,
    score: f32,
    keyword_score: f32,
    similarity: ?f32,
    /// How much of the question stands in it, see `search.Hit`.
    share: f32 = 0,
};

pub const Results = struct { items: []Result, used: search_.Mode, ignored_words: u32 };

pub const Passage = struct {
    name: []const u8,
    title: []const u8,
    /// "Chapter > Section", may be empty.
    section: []const u8,
    /// Name of the sheet, may be empty.
    page_name: []const u8,
    /// Column names of a CSV or TSV file, when the passage lacks them.
    columns: []const u8,
    text: []const u8,
};

const Rec = enum(u8) { base = 1, meta, text, layout, vectors, folder };

const Header = extern struct { chunks: u32, pages: u32, paths: u32, version: u32 };
const Span = extern struct { start: u32, end: u32 };

pub const Status = struct {
    documents: u32,
    passages: u32,
    /// Passages with a vector of the present engine.
    embedded: u32,
    /// Documents whose vectors came from another engine.
    stale_vectors: u32,
    /// Search by meaning is possible now.
    semantic: bool,
    /// Texts that were damaged on disk and are not in the index.
    damaged: u32,
};

pub fn Base(comptime c: Config) type {
    const cap: fulltext.Capacity = .{ .terms = c.terms, .term_bytes = c.term_bytes, .docs = c.max_passages, .postings = c.postings, .columns = 2 };
    const index_bytes = fulltext.bytes(cap) catch @compileError("bad base size");
    const records = std.math.ceilPowerOfTwoAssert(usize, @as(usize, c.max_documents) * 4 + 64);
    return struct {
        const Self = @This();
        const Slot = struct { doc: u32, chunk: chunking.Chunk };
        const top_n = 64;

        log: services.record_log.Log(records),
        index_memory: [index_bytes]u8 align(16),
        index: fulltext.Index,
        slots: [c.max_passages]Slot,
        docs: [c.max_documents]Entry,
        doc_count: u32,
        next_passage: i64,
        damaged: u32,
        embedder: ?search_.Embedder,
        vectors: search_.Vectors,
        stale: u32,
        totals: [c.max_passages]f32,
        best: [c.max_passages]f32,
        key_buf: [40]u8,
        meta_buf: [16 * 1024]u8,

        /// `self` may be plain zeroed or undefined memory.
        pub fn open(self: *Self, path: []const u8, b: Buffers) Error!void {
            self.log = .{};
            self.doc_count = 0;
            self.next_passage = 1;
            self.damaged = 0;
            self.embedder = null;
            self.vectors = .{};
            self.stale = 0;
            self.index = fulltext.Index.init(&self.index_memory, cap) catch unreachable;
            try self.log.open(path);
            errdefer self.log.close();
            for (0..self.log.len) |i| {
                const e = self.log.entries[i];
                if (!e.live or e.kind != @backingInt(Rec.meta)) continue;
                var kb: [services.record_log.max_key]u8 = undefined;
                const id_text = try self.log.readKey(&e, &kb);
                const id = std.fmt.parseInt(u64, id_text, 16) catch continue;
                const v = self.readMeta(id) catch |err| switch (err) {
                    error.Damaged => {
                        self.damaged += 1;
                        continue;
                    },
                    else => return err,
                };
                if (self.doc_count == c.max_documents) return error.BaseFull;
                var hash: [32]u8 = @splat(0);
                _ = services.hashing.parseHex(v.get("sha256").escaped() orelse "", &hash);
                var pb: [sys.path_max]u8 = undefined;
                var a: values.Arena = .{ .buf = &pb };
                self.docs[self.doc_count] = .{
                    .id = id,
                    .rev = v.get("rev").int(u32) orelse 0,
                    .hash = hash,
                    .path_hash = pathHash(a.string(v.get("path")) catch ""),
                    .size = v.get("size").int(u64) orelse 0,
                    .modified_ms = v.get("modified_ms").int(i64) orelse 0,
                    .folder = parseId(v.get("folder")),
                    .text_len = v.get("text").int(u32) orelse 0,
                };
                self.doc_count += 1;
            }
            try self.dropOrphans();
            try self.rebuild(b);
        }

        pub fn close(self: *Self) void {
            if (self.log.wantsCompaction()) self.log.compact() catch {};
            self.log.close();
        }

        // ── Description of the base ──

        pub fn setInfo(self: *Self, name: []const u8, description: []const u8) Error!void {
            var w = json.Writer.init(&self.meta_buf);
            w.beginObject();
            w.field("name", name);
            w.field("description", description);
            w.endObject();
            if (w.overflow) return error.TooLarge;
            try self.log.append(.{ .kind = @backingInt(Rec.base), .key = "base", .parts = &.{w.bytes()} });
        }

        pub fn info(self: *Self, out: []u8) Error!struct { name: []const u8, description: []const u8 } {
            const e = self.log.find(@backingInt(Rec.base), "base") orelse return .{ .name = "", .description = "" };
            const v = values.Value.of(try self.log.read(e, &self.meta_buf));
            var a: values.Arena = .{ .buf = out };
            return .{ .name = try a.string(v.get("name")), .description = try a.string(v.get("description")) };
        }

        pub fn status(self: *const Self) Status {
            var n: u32 = 0;
            for (self.docs[0..self.doc_count]) |d| n += @intFromBool(d.live);
            return .{
                .documents = n,
                .passages = self.index.liveDocuments(),
                .embedded = self.vectors.count,
                .stale_vectors = self.stale,
                .semantic = self.embedder != null and self.vectors.count > 0,
                .damaged = self.damaged,
            };
        }

        // ── Documents ──

        /// Live and dead ones; check `live`.
        pub fn entries(self: *Self) []Entry {
            return self.docs[0..self.doc_count];
        }

        pub fn entry(self: *Self, id: u64) ?*Entry {
            for (self.entries()) |*d| if (d.live and d.id == id) return d;
            return null;
        }

        pub fn entryOfPath(self: *Self, path: []const u8) ?*Entry {
            const h = pathHash(path);
            if (h == 0) return null;
            for (self.entries()) |*d| if (d.live and d.path_hash == h) return d;
            return null;
        }

        /// `out` holds the names and lives as long as the result is used.
        pub fn document_(self: *Self, id: u64, out: []u8) Error!Info {
            const v = try self.readMeta(id);
            var a: values.Arena = .{ .buf = out };
            return .{
                .name = try a.string(v.get("name")),
                .path = try a.string(v.get("path")),
                .title = try a.string(v.get("title")),
                .format = @fromBackingInt(@intCast(v.get("format").int(u8) orelse 0)),
                .unit = @fromBackingInt(@intCast(v.get("unit").int(u8) orelse 0)),
                .notes = @bitCast(v.get("notes").int(u16) orelse 0),
                .size = v.get("size").int(u64) orelse 0,
                .pages = v.get("pages").int(u32) orelse 0,
                .passages = v.get("passages").int(u32) orelse 0,
                .text_bytes = v.get("text").int(u32) orelse 0,
                .added_ms = v.get("added_ms").int(i64) orelse 0,
                .updated_ms = v.get("updated_ms").int(i64) orelse 0,
            };
        }

        /// The whole text; small documents can be given to the model whole.
        pub fn readText(self: *Self, id: u64, out: []u8) Error![]const u8 {
            const d = self.entry(id) orelse return error.NoSuchDocument;
            return self.log.read(self.log.find(@backingInt(Rec.text), self.key(d.id, d.rev)) orelse return error.Damaged, out);
        }

        /// Read a file from disk and add it, or bring it up to date.
        pub fn addFile(self: *Self, path: []const u8, options: AddOptions, b: Buffers) Error!Outcome {
            var full_buf: [sys.path_max]u8 = undefined;
            const full = sys.fullPath(path, &full_buf) catch return error.PathTooLong;
            const name = sys.baseName(full);
            if (extract.isSecret(name)) return error.SecretFile;
            const seen: ?extract.Format = if (options.told) |t| t.takes(t.ctx, name) else null;
            if (seen == null) _ = try extract.formatOfName(name);
            const st = sys.stat(full) catch |err| return if (err == error.NotFound) error.NoSuchFile else error.FileUnreadable;
            if (st.directory) return error.UnsupportedFormat;
            if (self.entryOfPath(full)) |d| if (d.size == st.size and d.modified_ms == st.modified_ms and options.replace == null and !options.force) {
                return .{ .kind = .unchanged, .id = d.id, .passages = d.count, .text_bytes = d.text_len };
            };
            if (seen == null and st.size > b.file.len) return error.TooLarge;
            try tell(options.events, .{ .stage = .reading, .name = name });
            const bytes = if (seen == null) sys.readFile(full, b.file) catch return error.FileUnreadable else try options.told.?.words(options.told.?.ctx, full, st.size, st.modified_ms, b.file);
            var o = options;
            o.path = full;
            o.size = st.size;
            o.modified_ms = st.modified_ms;
            o.extract.told = seen;
            return self.addBytes(name, bytes, o, b);
        }

        /// Add a document from memory. With a path that is known already, or
        /// `replace`, the document is brought up to date and keeps its id.
        pub fn addBytes(self: *Self, name: []const u8, bytes: []const u8, options: AddOptions, b: Buffers) Error!Outcome {
            // (of the file itself, also when `bytes` are only words about it)
            const size: u64 = if (options.extract.told != null) options.size else bytes.len;
            var hash: [32]u8 = undefined;
            hashOf(bytes, &hash) catch return error.DiskFailed;
            const old: ?*Entry = if (options.replace) |id| (self.entry(id) orelse return error.NoSuchDocument) else self.entryOfPath(options.path);
            for (self.entries()) |*d| if (d.live and std.mem.eql(u8, &d.hash, &hash)) {
                if (old == null) return .{ .kind = .duplicate, .id = d.id, .passages = d.count, .text_bytes = d.text_len };
                if (old == d) {
                    if (options.force) break;
                    // Only the date changed.
                    d.modified_ms = options.modified_ms;
                    d.size = size;
                    try self.touch(d);
                    return .{ .kind = .unchanged, .id = d.id, .passages = d.count, .text_bytes = d.text_len };
                }
            };
            const place = old orelse blk: {
                for (self.entries()) |*d| if (!d.live) break :blk d;
                if (self.doc_count == c.max_documents) return error.BaseFull;
                break :blk &self.docs[self.doc_count];
            };

            try tell(options.events, .{ .stage = .extracting, .name = name });
            var d = document.Doc.init(b.doc);
            var pages: PageEvents = .{ .events = options.events, .name = name };
            var eo = options.extract;
            eo.path = options.path;
            if (options.events != null and eo.progress == null) eo.progress = .{ .ctx = &pages, .call = PageEvents.call };
            const format = try extract.read(name, bytes, eo, b.work, &d);
            try tell(options.events, .{ .stage = .splitting, .name = name });
            const chunks = try chunking.split(&d, options.chunk, b.chunks);
            const layout = try makeLayout(&d, chunks, b.work.scratch);

            // Into the index first: that is where room may lack.
            var e: Entry = .{
                .id = if (old) |o| o.id else self.newId(),
                .rev = if (old) |o| o.rev +% 1 else 1,
                .hash = hash,
                .path_hash = pathHash(options.path),
                .size = size,
                .modified_ms = options.modified_ms,
                .folder = options.folder,
                .text_len = @intCast(d.len),
            };
            const at: u32 = @intCast(place - &self.docs[0]);
            // The layout stays in front of the scratch memory.
            var rest = b;
            rest.work.scratch = b.work.scratch[layout.len..];
            self.indexDoc(&e, at, d.title(), d.text(), layout, name, options.events) catch |err| switch (err) {
                error.BaseFull => {
                    // Old versions take room until the index is made anew.
                    if (self.index.deadPostings() == 0 and self.index.slotCount() == self.index.liveDocuments()) return err;
                    try self.rebuild(rest);
                    try self.indexDoc(&e, at, d.title(), d.text(), layout, name, options.events);
                },
                else => return err,
            };
            {
                errdefer self.unindex(&e);
                try tell(options.events, .{ .stage = .saving, .name = name });
                try self.save(&e, name, options, format, &d, chunks.len, layout, old);
            }
            const was: ?Entry = if (old) |o| o.* else null;
            place.* = e;
            if (at == self.doc_count) self.doc_count += 1;
            if (was) |*o| {
                var gone = o.*;
                self.unindex(&gone);
                self.dropTexts(gone.id, gone.rev);
            }
            if (self.log.wantsCompaction()) self.log.compact() catch {};
            var out: Outcome = .{
                .kind = if (old == null) .added else .updated,
                .id = e.id,
                .notes = d.notes,
                .format = format,
                .passages = e.count,
                .text_bytes = e.text_len,
            };
            for (d.pages()) |p| {
                if (p.status == .scan) out.scan_pages += 1;
                if (p.status == .unreadable) out.unreadable_pages += 1;
            }
            tell(options.events, .{ .stage = .done, .name = name }) catch {};
            return out;
        }

        pub fn remove(self: *Self, id: u64) Error!void {
            const d = self.entry(id) orelse return error.NoSuchDocument;
            var kb: [16]u8 = undefined;
            // The description goes first: without it the rest is no document.
            try self.log.append(.{ .kind = @backingInt(Rec.meta), .key = idText(id, &kb), .delete = true });
            self.dropTexts(d.id, d.rev);
            self.unindex(d);
            d.live = false;
        }

        // ── Search ──

        pub fn search(self: *Self, question: []const u8, options: search_.Options, query_vector: []f32, out: []Result) Error!Results {
            var keyword: [top_n]search_.Hit = undefined;
            var hits: [top_n]search_.Hit = undefined;
            const found = try search_.search(&self.index, &self.vectors, self.embedder, query_vector, question, options, .{
                .total = &self.totals,
                .best = &self.best,
                .keyword = &keyword,
            }, hits[0..@min(out.len, hits.len)]);
            for (found.hits, out[0..found.hits.len]) |h, *r| r.* = .{
                .citation = try self.cite(h.slot),
                .score = h.score,
                .keyword_score = h.keyword_score,
                .similarity = h.similarity,
                .share = h.share,
            };
            return .{ .items = out[0..found.hits.len], .used = found.used, .ignored_words = found.ignored_words };
        }

        fn cite(self: *Self, slot: u32) Error!Citation {
            const s = self.slots[slot];
            const d = &self.docs[s.doc];
            var r: Citation = .{
                .document = d.id,
                .passage = slot - d.first,
                .start = s.chunk.start,
                .end = s.chunk.end,
                .unit = .none,
                .page = null,
                .last_page = null,
                .page_start = s.chunk.start,
                .page_end = s.chunk.end,
            };
            if (s.chunk.page == document.none) return r;
            const l = try self.layoutOf(d);
            r.unit = @fromBackingInt(@intCast(@as(u8, @truncate(l.h.version >> 8))));
            r.page = s.chunk.page + 1;
            r.last_page = s.chunk.last_page + 1;
            r.page_start = r.start -| (try self.pageOf(l, s.chunk.page)).start;
            r.page_end = r.end -| (try self.pageOf(l, s.chunk.last_page)).start;
            return r;
        }

        /// What a citation points at, for the model and for the screen.
        pub fn passage(self: *Self, cited: Citation, out: []u8) Error!Passage {
            const d = self.entry(cited.document) orelse return error.NoSuchDocument;
            if (cited.start > cited.end or cited.end > d.text_len) return error.NoSuchDocument;
            var a: values.Arena = .{ .buf = out };
            var r: Passage = undefined;
            const header: Span = blk: {
                const v = try self.readMeta(d.id);
                r.name = try a.string(v.get("name"));
                r.title = try a.string(v.get("title"));
                break :blk .{ .start = v.get("header_start").int(u32) orelse 0, .end = v.get("header_end").int(u32) orelse 0 };
            };
            r.section = "";
            r.page_name = "";
            r.columns = "";
            const l = try self.layoutOf(d);
            if (cited.passage < l.h.chunks) {
                var span: Span = undefined;
                try self.part(l.e, l.spans + cited.passage * @sizeOf(Span), std.mem.asBytes(&span));
                if (span.start <= span.end and span.end <= l.h.paths) r.section = try self.partInto(&a, l.e, l.paths + span.start, span.end - span.start);
            }
            const text = self.log.find(@backingInt(Rec.text), self.key(d.id, d.rev)) orelse return error.Damaged;
            if (cited.page) |p| if (p >= 1 and p <= l.h.pages) {
                const page = try self.pageOf(l, p - 1);
                if (page.name_start <= page.name_end and page.name_end <= d.text_len) r.page_name = try self.partInto(&a, text, page.name_start, page.name_end - page.name_start);
            };
            if (header.start < header.end and header.end <= cited.start) r.columns = try self.partInto(&a, text, header.start, header.end - header.start);
            r.text = try self.partInto(&a, text, cited.start, cited.end - cited.start);
            return r;
        }

        // ── Vectors, for the day there is an engine ──

        /// Use `e` from now on (null: none). `memory` must hold
        /// `max_passages` rows. Vectors made by it earlier are loaded.
        pub fn setEmbedder(self: *Self, e: ?search_.Embedder, memory: []f32, present: []bool, b: Buffers) Error!void {
            self.embedder = null;
            self.vectors = .{};
            self.stale = 0;
            const engine = e orelse return;
            if (memory.len < @as(usize, c.max_passages) * engine.dimension or present.len < c.max_passages) return error.BuffersTooSmall;
            @memset(present, false);
            self.vectors = .{ .values = memory, .present = present, .dimension = engine.dimension };
            self.embedder = engine;
            for (self.entries()) |*d| if (d.live) try self.loadVectors(d, b.work.scratch);
        }

        fn loadVectors(self: *Self, d: *const Entry, scratch: []u8) Error!void {
            const engine = self.embedder orelse return;
            const rec = self.log.find(@backingInt(Rec.vectors), self.key(d.id, d.rev)) orelse return;
            const raw = self.log.read(rec, scratch) catch |err| switch (err) {
                // Can be made again.
                error.Damaged => return,
                else => return err,
            };
            const n = 32 + @as(usize, d.count) * engine.dimension * 4;
            if (raw.len != n or !std.mem.eql(u8, raw[0..32], &engineId(engine))) {
                self.stale += 1;
                return;
            }
            const all = std.mem.bytesAsSlice(f32, raw[32..]);
            for (0..d.count) |i| {
                const row = self.vectors.row(@intCast(d.first + i));
                for (row, all[i * engine.dimension ..][0..engine.dimension]) |*o, x| o.* = x;
                self.vectors.present[d.first + i] = true;
                self.vectors.count += 1;
            }
        }

        /// Give every document without vectors of the present engine its own.
        /// Can be stopped and called again.
        pub fn embedMissing(self: *Self, events: ?Events, b: Buffers) Error!void {
            const engine = self.embedder orelse return error.NoEmbeddingEngine;
            for (self.entries()) |*d| {
                if (!d.live or d.count == 0 or self.vectors.present[d.first]) continue;
                const text = try self.readText(d.id, b.doc.text);
                for (0..d.count) |i| {
                    try tell(events, .{ .stage = .embedding, .name = "", .done = @intCast(i), .total = d.count });
                    const slot: u32 = @intCast(d.first + i);
                    const ch = self.slots[slot].chunk;
                    const row = self.vectors.row(slot);
                    try engine.embed(engine.ctx, .passage, text[ch.start..ch.end], row);
                    try search_.normalize(row);
                }
                const all = self.vectors.values[@as(usize, d.first) * engine.dimension ..][0 .. @as(usize, d.count) * engine.dimension];
                const had = self.log.find(@backingInt(Rec.vectors), self.key(d.id, d.rev)) != null;
                try self.log.append(.{ .kind = @backingInt(Rec.vectors), .key = self.key(d.id, d.rev), .parts = &.{ &engineId(engine), std.mem.sliceAsBytes(all) } });
                if (had) self.stale -|= 1;
                @memset(self.vectors.present[d.first..][0..d.count], true);
                self.vectors.count += d.count;
            }
        }

        // ── Linked folders: only the records; the work is in folders.sig ──

        pub fn addFolder(self: *Self, path: []const u8) Error!u64 {
            const id = self.newId();
            var w = json.Writer.init(&self.meta_buf);
            w.beginObject();
            w.field("path", path);
            w.endObject();
            if (w.overflow) return error.TooLarge;
            var kb: [16]u8 = undefined;
            try self.log.append(.{ .kind = @backingInt(Rec.folder), .key = idText(id, &kb), .parts = &.{w.bytes()} });
            return id;
        }

        pub fn folderPath(self: *Self, id: u64, out: []u8) Error![]const u8 {
            var kb: [16]u8 = undefined;
            const e = self.log.find(@backingInt(Rec.folder), idText(id, &kb)) orelse return error.NoSuchDocument;
            var a: values.Arena = .{ .buf = out };
            return a.string(values.Value.of(try self.log.read(e, &self.meta_buf)).get("path"));
        }

        pub fn folders(self: *Self, out: []u64) Error![]u64 {
            var n: usize = 0;
            for (self.log.entries[0..self.log.len]) |*e| {
                if (!e.live or e.kind != @backingInt(Rec.folder)) continue;
                var kb: [services.record_log.max_key]u8 = undefined;
                if (n == out.len) return error.Full;
                out[n] = std.fmt.parseInt(u64, try self.log.readKey(e, &kb), 16) catch continue;
                n += 1;
            }
            return out[0..n];
        }

        /// Forget the folder and what came from it. The files stay.
        pub fn unlinkFolder(self: *Self, id: u64) Error!void {
            for (self.entries()) |*d| if (d.live and d.folder == id) try self.remove(d.id);
            var kb: [16]u8 = undefined;
            try self.log.append(.{ .kind = @backingInt(Rec.folder), .key = idText(id, &kb), .delete = true });
        }

        // ── Inside ──

        fn key(self: *Self, id: u64, rev: u32) []const u8 {
            return std.fmt.bufPrint(&self.key_buf, "{x:0>16}-{x}", .{ id, rev }) catch unreachable;
        }

        fn newId(self: *Self) u64 {
            while (true) {
                const id = sys.randomU64();
                if (id != 0 and self.entry(id) == null) return id;
            }
        }

        fn readMeta(self: *Self, id: u64) Error!values.Value {
            var kb: [16]u8 = undefined;
            const e = self.log.find(@backingInt(Rec.meta), idText(id, &kb)) orelse return error.NoSuchDocument;
            const raw = try self.log.read(e, &self.meta_buf);
            return if (values.valid(raw)) values.Value.of(raw) else error.Damaged;
        }

        /// The date of a file that did not really change.
        fn touch(self: *Self, d: *const Entry) Error!void {
            const v = try self.readMeta(d.id);
            var out: [16 * 1024]u8 = undefined;
            var w = json.Writer.init(&out);
            w.beginObject();
            var it = v.members();
            while (it.next()) |m| {
                w.key(m.key);
                if (std.mem.eql(u8, m.key, "modified_ms")) w.int(d.modified_ms) else w.raw(m.value.raw);
            }
            w.endObject();
            if (w.overflow) return error.TooLarge;
            var kb: [16]u8 = undefined;
            try self.log.append(.{ .kind = @backingInt(Rec.meta), .key = idText(d.id, &kb), .parts = &.{w.bytes()}, .sync = false });
        }

        fn save(self: *Self, e: *const Entry, name: []const u8, o: AddOptions, format: extract.Format, d: *const document.Doc, passages: usize, layout: []const u8, old: ?*const Entry) Error!void {
            var added = sys.unixMs();
            const now = added;
            if (old) |x| if (self.readMeta(x.id)) |v| {
                added = v.get("added_ms").int(i64) orelse now;
            } else |_| {};
            errdefer self.dropTexts(e.id, e.rev);
            try self.log.append(.{ .kind = @backingInt(Rec.text), .key = self.key(e.id, e.rev), .parts = &.{d.text()}, .sync = false });
            try self.log.append(.{ .kind = @backingInt(Rec.layout), .key = self.key(e.id, e.rev), .parts = &.{layout}, .sync = false });
            var w = json.Writer.init(&self.meta_buf);
            w.beginObject();
            w.key("rev");
            w.int(e.rev);
            w.field("name", name);
            w.field("path", o.path);
            w.field("title", d.title());
            var hb: [64]u8 = undefined;
            w.field("sha256", services.hashing.hex(&e.hash, &hb));
            var fb: [16]u8 = undefined;
            w.field("folder", idText(e.folder, &fb));
            const numbers = .{
                .{ "size", @as(i64, @intCast(e.size)) },   .{ "modified_ms", e.modified_ms },
                .{ "added_ms", added },                    .{ "updated_ms", now },
                .{ "format", @backingInt(format) },        .{ "unit", @backingInt(d.unit) },
                .{ "notes", @as(u16, @bitCast(d.notes)) }, .{ "text", d.len },
                .{ "header_start", d.header_start },       .{ "header_end", d.header_end },
                .{ "pages", d.page_count },                .{ "passages", passages },
            };
            inline for (numbers) |x| {
                w.key(x[0]);
                w.int(@intCast(x[1]));
            }
            w.endObject();
            if (w.overflow) return error.TooLarge;
            var kb: [16]u8 = undefined;
            try self.log.append(.{ .kind = @backingInt(Rec.meta), .key = idText(e.id, &kb), .parts = &.{w.bytes()} });
        }

        fn dropTexts(self: *Self, id: u64, rev: u32) void {
            for ([_]Rec{ .text, .layout, .vectors }) |k| {
                const name = self.key(id, rev);
                // Left behind at worst until the base is opened again.
                if (self.log.find(@backingInt(k), name) != null) self.log.append(.{ .kind = @backingInt(k), .key = name, .delete = true, .sync = false }) catch {};
            }
        }

        /// Texts whose description never came or has gone.
        fn dropOrphans(self: *Self) Error!void {
            // A damaged description may still be mended: then nothing goes.
            if (self.damaged > 0 or self.log.report.damaged > 0) return;
            for (0..self.log.len) |i| {
                const e = self.log.entries[i];
                if (!e.live or e.kind < @backingInt(Rec.text) or e.kind > @backingInt(Rec.vectors)) continue;
                var kb: [services.record_log.max_key]u8 = undefined;
                const name = try self.log.readKey(&e, &kb);
                if (name.len < 18) continue;
                const id = std.fmt.parseInt(u64, name[0..16], 16) catch continue;
                const rev = std.fmt.parseInt(u32, name[17..], 16) catch continue;
                if (self.entry(id)) |d| if (d.rev == rev) continue;
                try self.log.append(.{ .kind = e.kind, .key = name, .delete = true, .sync = false });
            }
        }

        fn unindex(self: *Self, d: *Entry) void {
            for (0..d.count) |i| {
                const slot: u32 = @intCast(d.first + i);
                if (self.vectors.present.len > slot and self.vectors.present[slot]) {
                    self.vectors.present[slot] = false;
                    self.vectors.count -= 1;
                }
                if (self.index.isLive(slot)) _ = self.index.removeDocument(self.index.idOf(slot));
            }
            d.count = 0;
        }

        /// Everything into a new index, without what was replaced.
        pub fn rebuild(self: *Self, b: Buffers) Error!void {
            self.index.clear();
            self.vectors.count = 0;
            if (self.vectors.present.len > 0) @memset(self.vectors.present, false);
            self.stale = 0;
            for (self.entries(), 0..) |*d, i| {
                if (!d.live) continue;
                d.count = 0;
                self.loadDoc(d, @intCast(i), b) catch |err| switch (err) {
                    error.Damaged => {
                        self.damaged += 1;
                        d.count = 0;
                    },
                    error.BufferTooSmall => return error.BuffersTooSmall,
                    else => return err,
                };
            }
        }

        fn loadDoc(self: *Self, d: *Entry, at: u32, b: Buffers) Error!void {
            const scratch = b.work.scratch;
            const text = try self.log.read(self.log.find(@backingInt(Rec.text), self.key(d.id, d.rev)) orelse return error.Damaged, scratch);
            const layout = try self.log.read(self.log.find(@backingInt(Rec.layout), self.key(d.id, d.rev)) orelse return error.Damaged, scratch[text.len..]);
            d.text_len = @intCast(text.len);
            var tb: [1024]u8 = undefined;
            var a: values.Arena = .{ .buf = &tb };
            const title = a.string((try self.readMeta(d.id)).get("title")) catch "";
            try self.indexDoc(d, at, title, text, layout, "", null);
            try self.loadVectors(d, scratch);
        }

        fn indexDoc(self: *Self, d: *Entry, at: u32, title: []const u8, text: []const u8, layout: []const u8, name: []const u8, events: ?Events) Error!void {
            const l = try parseLayout(layout, text.len);
            d.first = self.index.slotCount();
            d.count = 0;
            errdefer self.unindex(d);
            for (0..l.chunks.len) |i| {
                if (i % 64 == 0) try tell(events, .{ .stage = .indexing, .name = name, .done = @intCast(i), .total = @intCast(l.chunks.len) });
                const ch = l.chunks[i];
                const span = l.spans[i];
                const slot = search_.addPassage(&self.index, self.next_passage, text[ch.start..ch.end], &.{ title, l.paths[span.start..span.end] }) catch |err| switch (err) {
                    error.IndexFull => return error.BaseFull,
                    else => unreachable,
                };
                self.next_passage += 1;
                self.slots[slot] = .{ .doc = at, .chunk = ch };
                d.count += 1;
            }
        }

        const Layout = struct { e: *const services.record_log.Entry, h: Header, spans: u32, pages: u32, paths: u32 };

        fn layoutOf(self: *Self, d: *const Entry) Error!Layout {
            const e = self.log.find(@backingInt(Rec.layout), self.key(d.id, d.rev)) orelse return error.Damaged;
            var h: Header = undefined;
            try self.part(e, 0, std.mem.asBytes(&h));
            const spans = @sizeOf(Header) + @as(u64, h.chunks) * @sizeOf(chunking.Chunk);
            const pages = spans + @as(u64, h.chunks) * @sizeOf(Span);
            const paths = pages + @as(u64, h.pages) * @sizeOf(document.Page);
            if (paths + h.paths != e.value_len) return error.Damaged;
            return .{ .e = e, .h = h, .spans = @intCast(spans), .pages = @intCast(pages), .paths = @intCast(paths) };
        }

        fn pageOf(self: *Self, l: Layout, page: u32) Error!document.Page {
            if (page >= l.h.pages) return error.Damaged;
            var p: document.Page = undefined;
            try self.part(l.e, l.pages + page * @sizeOf(document.Page), std.mem.asBytes(&p));
            return p;
        }

        fn part(self: *Self, e: *const services.record_log.Entry, at: u32, out: []u8) Error!void {
            if ((try self.log.readPart(e, at, out)).len != out.len) return error.Damaged;
        }

        fn partInto(self: *Self, a: *values.Arena, e: *const services.record_log.Entry, at: u32, len: u32) Error![]const u8 {
            if (len > a.buf.len - a.len) return error.TextFull;
            const out = a.buf[a.len..][0..len];
            try self.part(e, at, out);
            a.len += len;
            return out;
        }
    };
}

const PageEvents = struct {
    events: ?Events,
    name: []const u8,

    fn call(ctx: *anyopaque, done: u32, total: u32) bool {
        const self: *PageEvents = @ptrCast(@alignCast(ctx));
        tell(self.events, .{ .stage = .extracting, .name = self.name, .done = done, .total = total }) catch return false;
        return true;
    }
};

fn tell(events: ?Events, e: Event) error{Cancelled}!void {
    if (events) |x| if (!x.call(x.ctx, e)) return error.Cancelled;
}

fn hashOf(bytes: []const u8, out: *[32]u8) !void {
    var h = try services.hashing.Hasher.init(.sha256);
    defer h.deinit();
    try h.update(bytes);
    _ = try h.final(out);
}

fn engineId(e: search_.Embedder) [32]u8 {
    var out: [32]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], e.dimension, .little);
    std.mem.writeInt(u64, out[4..12], std.hash.Wyhash.hash(1, e.name), .little);
    std.mem.writeInt(u64, out[12..20], std.hash.Wyhash.hash(2, e.name), .little);
    return out;
}

fn idText(id: u64, out: *[16]u8) []const u8 {
    return std.fmt.bufPrint(out, "{x:0>16}", .{id}) catch unreachable;
}

fn parseId(v: values.Value) u64 {
    return std.fmt.parseInt(u64, v.escaped() orelse return 0, 16) catch 0;
}

/// Names of files are the same in either case.
fn pathHash(path: []const u8) u64 {
    if (path.len == 0) return 0;
    var h = std.hash.Wyhash.init(0);
    for (path) |c| h.update(&.{if (c == '/') '\\' else std.ascii.toLower(c)});
    return h.final() | 1;
}

fn makeLayout(d: *const document.Doc, chunks: []const chunking.Chunk, out: []u8) Error![]const u8 {
    const spans_at = @sizeOf(Header) + chunks.len * @sizeOf(chunking.Chunk);
    const pages_at = spans_at + chunks.len * @sizeOf(Span);
    const paths_at = pages_at + d.pages().len * @sizeOf(document.Page);
    if (paths_at > out.len) return error.BuffersTooSmall;
    @memcpy(out[@sizeOf(Header)..spans_at], std.mem.sliceAsBytes(chunks));
    @memcpy(out[pages_at..paths_at], std.mem.sliceAsBytes(d.pages()));
    var len: usize = 0;
    var span: Span = .{ .start = 0, .end = 0 };
    for (chunks, 0..) |ch, i| {
        if (i == 0 or ch.section != chunks[i - 1].section) {
            const room = out[paths_at + len ..];
            if (room.len < 512) return error.BuffersTooSmall;
            const p = d.path(ch.section, room[0..512]);
            span = .{ .start = @intCast(len), .end = @intCast(len + p.len) };
            len += p.len;
        }
        @memcpy(out[spans_at + i * @sizeOf(Span) ..][0..@sizeOf(Span)], std.mem.asBytes(&span));
    }
    const h: Header = .{ .chunks = @intCast(chunks.len), .pages = @intCast(d.pages().len), .paths = @intCast(len), .version = 1 | (@as(u32, @backingInt(d.unit)) << 8) };
    @memcpy(out[0..@sizeOf(Header)], std.mem.asBytes(&h));
    return out[0 .. paths_at + len];
}

const Parsed = struct { chunks: []align(1) const chunking.Chunk, spans: []align(1) const Span, paths: []const u8 };

fn parseLayout(raw: []const u8, text_len: usize) error{Damaged}!Parsed {
    if (raw.len < @sizeOf(Header)) return error.Damaged;
    const h = std.mem.bytesToValue(Header, raw[0..@sizeOf(Header)]);
    const spans_at = @sizeOf(Header) + @as(u64, h.chunks) * @sizeOf(chunking.Chunk);
    const pages_at = spans_at + @as(u64, h.chunks) * @sizeOf(Span);
    const paths_at = pages_at + @as(u64, h.pages) * @sizeOf(document.Page);
    if (h.version & 0xFF != 1 or paths_at + h.paths != raw.len) return error.Damaged;
    const p: Parsed = .{
        .chunks = std.mem.bytesAsSlice(chunking.Chunk, raw[@sizeOf(Header)..@intCast(spans_at)]),
        .spans = std.mem.bytesAsSlice(Span, raw[@intCast(spans_at)..@intCast(pages_at)]),
        .paths = raw[@intCast(paths_at)..],
    };
    for (p.chunks) |c| {
        if (c.start >= c.end or c.end > text_len) return error.Damaged;
        if (c.page != document.none and (c.page >= h.pages or c.last_page >= h.pages)) return error.Damaged;
    }
    for (p.spans) |s| if (s.start > s.end or s.end > h.paths) return error.Damaged;
    return p;
}

test {
    _ = @import("base_test.sig");
}
