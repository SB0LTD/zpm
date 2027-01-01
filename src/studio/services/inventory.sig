//! Models already on this computer, from the app's own folder, the Hugging
//! Face cache, LM Studio, Ollama and folders the user added. Only reads:
//! model files, their headers and configuration. Token files are never
//! opened.
const std = @import("std");
const json = @import("json_pull");
const db_file = @import("db_file");
const sys = @import("sys.sig");
const text = @import("text.sig");
const gguf_name = @import("gguf_name.sig");
const gguf_header = @import("gguf_header.sig");
const Cancel = @import("net_socket.sig").Cancel;

pub const Source = enum { own, hugging_face, lm_studio, ollama, custom };
pub const Format = enum { gguf, safetensors, mlx, lora, unknown };

pub const State = enum {
    complete,
    /// Parts of a split model are missing, or a download has not finished.
    partial,
    /// Shorter than its header asks for, or the header makes no sense.
    damaged,
};

pub const Root = struct {
    path: []const u8,
    source: Source,
    /// Look below the first level. The known layouts always do.
    recursive: bool = true,
    // Results.
    status: enum { ok, missing, denied, partly_read, unreadable } = .ok,
    models: u32 = 0,
};

/// Text lives in the caller's arena.
pub const Model = struct {
    root: u16,
    source: Source,
    format: Format,
    role: gguf_name.Role = .model,
    state: State = .complete,
    /// "owner/name" where the folders say so, else the file's own name.
    id: []const u8,
    /// First file, or the folder for models made of several kinds of files.
    path: []const u8,
    /// File name without split suffix and extension.
    stem: []const u8 = "",
    quant: []const u8 = "",
    architecture: []const u8 = "",
    /// The name the model gives itself.
    name: []const u8 = "",
    /// For adapters: the model they belong to.
    base: []const u8 = "",
    /// Vision or audio projector found next to the model.
    projector: []const u8 = "",
    revision: []const u8 = "",
    context: u64 = 0,
    blocks: u64 = 0,
    parameters: u64 = 0,
    /// All parts together, projector not included.
    size: u64 = 0,
    parts: u32 = 1,
    parts_present: u32 = 0,
    chat_template: bool = false,
    /// It can not write a text by itself, whatever its architecture: it lacks
    /// the part that chooses words, or is one piece of a model for music or
    /// pictures.
    mute: bool = false,
    modified_ms: i64 = 0,
};

pub const Error = error{
    /// More models than rows, or more text than the arena holds: what was
    /// found so far is in the arguments, and is not everything.
    RowsFull,
    TextFull,
    Cancelled,
};

const max_depth = 8;

/// The places other programs keep models in; only those that exist. `out`
/// gets the paths' text. With `person`, a folder of a user, only what is in
/// it: for tests, which never look at the real one.
pub fn defaultRoots(rows: *[6]Root, arena: *text.Arena, person: ?[]const u8) error{TextFull}![]Root {
    var n: usize = 0;
    var home_buf: [sys.path_max]u8 = undefined;
    const home = person orelse (if (@import("builtin").os.tag == .macos) sys.env("HOME", &home_buf) else sys.env("USERPROFILE", &home_buf));
    var a: [sys.path_max]u8 = undefined;
    var b: [sys.path_max]u8 = undefined;
    const hub: ?[]const u8 = if (person != null) null else sys.env("HF_HUB_CACHE", &a) orelse if (sys.env("HF_HOME", &b)) |h| sys.join(&a, h, "hub") catch null else null;
    if (hub) |h| try addRoot(rows, &n, arena, h, .hugging_face);
    if (person == null) if (sys.env("OLLAMA_MODELS", &a)) |o| try addRoot(rows, &n, arena, o, .ollama);
    if (home) |h| {
        for ([_]struct { []const u8, Source }{
            .{ sys.local(".cache\\huggingface\\hub"), .hugging_face },
            .{ sys.local(".lmstudio\\models"), .lm_studio },
            .{ sys.local(".cache\\lm-studio\\models"), .lm_studio },
            .{ sys.local(".ollama\\models"), .ollama },
        }) |known| try addRoot(rows, &n, arena, sys.join(&a, h, known[0]) catch continue, known[1]);
    }
    return rows[0..n];
}

fn addRoot(rows: []Root, n: *usize, arena: *text.Arena, path: []const u8, source: Source) error{TextFull}!void {
    for (rows[0..n.*]) |r| if (text.eqlFold(r.path, path)) return;
    if (n.* == rows.len or !(sys.stat(path) catch return).directory) return;
    rows[n.*] = .{ .path = try arena.add(path), .source = source };
    n.* += 1;
}

/// About 700 KB: static or caller-owned storage. One scan at a time.
pub const Scanner = struct {
    header: gguf_header.Reader = .{},
    scratch: [512 * 1024]u8 = undefined,
    rows: []Model = &.{},
    n: usize = 0,
    arena: *text.Arena = undefined,
    cancel: ?*const Cancel = null,
    root: *Root = undefined,
    root_index: u16 = 0,
    path_buf: [sys.path_max]u8 = undefined,
    /// Bytes of the current path up to the folder ids are relative to.
    base_len: usize = 0,
    /// Set inside a Hugging Face repo.
    repo: []const u8 = "",
    revision: []const u8 = "",
    repo_first: usize = 0,
    count: usize = 0,

    /// Fill `rows`. `count` rows are valid even when an error comes back.
    /// A place that cannot be read is noted on its root and passed over.
    pub fn scan(self: *Scanner, roots: []Root, rows: []Model, arena: *text.Arena, cancel: ?*const Cancel) Error![]Model {
        self.rows = rows;
        self.n = 0;
        self.count = 0;
        self.arena = arena;
        self.cancel = cancel;
        defer self.count = self.n;
        for (roots, 0..) |*root, i| {
            root.status = .ok;
            root.models = 0;
            self.root = root;
            self.root_index = @intCast(i);
            self.repo = "";
            self.revision = "";
            const path = std.mem.trimEnd(u8, root.path, "\\/");
            if (path.len < 2 or path.len > sys.path_max - 300) {
                root.status = .unreadable;
                continue;
            }
            const s = sys.stat(path) catch |err| {
                root.status = switch (err) {
                    error.NotFound => .missing,
                    error.AccessDenied => .denied,
                    else => .unreadable,
                };
                continue;
            };
            if (!s.directory) {
                root.status = .unreadable;
                continue;
            }
            @memcpy(self.path_buf[0..path.len], path);
            self.base_len = path.len;
            const first = self.n;
            switch (root.source) {
                .ollama => try self.ollama(path.len),
                // The user may name the folder of one downloaded model itself.
                else => {
                    const name = sys.baseName(path);
                    if (std.mem.startsWith(u8, name, "models--")) try self.hubRepo(path.len, name["models--".len..]) else try self.folder(path.len, 0);
                },
            }
            self.pairProjectors(first);
            self.findPieces(first);
            for (rows[first..self.n]) |*m| root.models += @intFromBool(m.role == .model);
        }
        return rows[0..self.n];
    }

    // ── Folders of files ──

    fn step(self: *Scanner) Error!void {
        if (self.cancel) |c| if (c.requested()) return error.Cancelled;
    }

    /// Append a name to the current path; null when it gets too long.
    fn down(self: *Scanner, len: usize, name: []const u8) ?usize {
        if (len + 1 + name.len > self.path_buf.len - 64) {
            self.trouble(error.PathTooLong);
            return null;
        }
        self.path_buf[len] = sys.separator;
        @memcpy(self.path_buf[len + 1 ..][0..name.len], name);
        return len + 1 + name.len;
    }

    fn trouble(self: *Scanner, err: anyerror) void {
        if (err != error.NotFound) self.root.status = .partly_read;
    }

    fn folder(self: *Scanner, len: usize, depth: u8) Error!void {
        try self.step();
        var dir: sys.Dir = .{};
        dir.open(self.path_buf[0..len]) catch |err| {
            if (depth == 0) self.root.status = if (err == error.AccessDenied) .denied else .unreadable else self.trouble(err);
            return;
        };
        defer dir.close();
        const first = self.n;
        var tensors: Weights = .{};
        while (dir.next() catch |err| blk: {
            self.trouble(err);
            break :blk null;
        }) |e| {
            const sub = self.down(len, e.name) orelse continue;
            if (e.directory) {
                if (std.mem.startsWith(u8, e.name, "models--") and (depth == 0 or self.repo.len == 0)) {
                    if (depth == 0 and !self.root.recursive and self.root.source == .custom) continue;
                    try self.hubRepo(sub, e.name["models--".len..]);
                    continue;
                }
                if (self.root.source == .hugging_face and self.repo.len == 0) continue; // locks, shared blobs
                // Linked folders could lead in circles or show a model twice.
                if (e.reparse or e.name[0] == '.' or depth == max_depth or (self.root.source == .custom and !self.root.recursive)) continue;
                try self.folder(sub, depth + 1);
            } else try self.file(len, sub, e, first, &tensors);
        }
        if (tensors.files > 0 or tensors.adapter) try self.weightFolder(len, &tensors);
    }

    fn file(self: *Scanner, dir_len: usize, len: usize, e: sys.Dir.Entry, first: usize, tensors: *Weights) Error!void {
        const name = e.name;
        if (gguf_name.isGguf(name) or gguf_name.isTable(name)) return self.ggufFile(dir_len, len, name, e, first, false);
        if (endsFold(name, ".gguf.part") or (endsFold(name, ".gguf_file.part") and gguf_name.isTable(name[0 .. name.len - 5]))) return self.ggufFile(dir_len, len, name[0 .. name.len - 5], e, first, true);
        if (endsFold(name, ".safetensors")) {
            tensors.files += 1;
            const size = self.fileSize(len, e) orelse return;
            tensors.size += size;
            tensors.modified_ms = @max(tensors.modified_ms, e.modified_ms);
            if (gguf_name.splitSuffix(name[0 .. name.len - ".safetensors".len])) |s| {
                tensors.parts = @max(tensors.parts, s.parts);
                tensors.parts_present += 1;
            }
            if (!self.safetensorsWhole(len, size)) tensors.damaged = true;
        } else if (endsFold(name, ".safetensors.part")) {
            tensors.files += 1;
            tensors.partial = true;
        } else if (text.eqlFold(name, "config.json")) {
            tensors.config = true;
        } else if (text.eqlFold(name, "adapter_config.json")) {
            tensors.adapter = true;
        } else if (text.eqlFold(name, "chat_template.jinja") or text.eqlFold(name, "chat_template.json")) {
            tensors.template = true;
        } else if (text.eqlFold(name, "tokenizer_config.json")) tensors.tokenizer = true;
    }

    /// The size of the file itself: the cache links names to files kept
    /// elsewhere, and a listing gives the link's size.
    fn fileSize(self: *Scanner, len: usize, e: sys.Dir.Entry) ?u64 {
        if (!e.reparse) return e.size;
        var f = sys.openRead(self.path_buf[0..len]) catch |err| {
            self.trouble(err);
            return null;
        };
        defer f.close();
        return f.length() catch null;
    }

    fn row(self: *Scanner, m: Model) Error!*Model {
        if (self.n == self.rows.len) return error.RowsFull;
        self.rows[self.n] = m;
        self.n += 1;
        return &self.rows[self.n - 1];
    }

    /// "owner/name" from the folders below the root, else `fallback`.
    fn identify(self: *Scanner, dir_len: usize, fallback: []const u8) Error![]const u8 {
        if (self.repo.len > 0) return self.repo;
        const below = std.mem.trimStart(u8, self.path_buf[@min(self.base_len, dir_len)..dir_len], &.{sys.separator});
        if (below.len == 0) return self.arena.add(fallback);
        var end = std.mem.findScalar(u8, below, sys.separator) orelse return self.arena.add(below);
        end = std.mem.findScalarPos(u8, below, end + 1, sys.separator) orelse below.len;
        const id = try self.arena.add(below[0..end]);
        std.mem.replaceScalar(u8, @constCast(id), sys.separator, '/');
        return id;
    }

    fn ggufFile(self: *Scanner, dir_len: usize, len: usize, name: []const u8, e: sys.Dir.Entry, first: usize, unfinished: bool) Error!void {
        const parsed = gguf_name.parse(self.path_buf[0 .. dir_len + 1 + name.len]) orelse return;
        if (parsed.role == .imatrix) return;
        const size = self.fileSize(len, e) orelse {
            // A link to a blob that is not there (any more).
            return;
        };
        const known = for (self.rows[first..self.n]) |*m| {
            if (m.format == .gguf and m.parts == parsed.parts and std.mem.eql(u8, m.stem, parsed.stem) and std.mem.eql(u8, sys.dirName(m.path), self.path_buf[0..dir_len])) break m;
        } else null;
        // Another root or an older snapshot that shows the same file.
        if (known == null) for (self.rows[0..self.n], 0..) |*m, i| {
            if (text.eqlFold(m.path, self.path_buf[0..len])) return;
            if (self.repo.len > 0 and i >= self.repo_first and i < first and m.parts == parsed.parts and std.mem.eql(u8, m.stem, parsed.stem) and std.mem.eql(u8, m.quant, parsed.quant)) return;
        };
        const m = known orelse try self.row(.{
            .root = self.root_index,
            .source = self.root.source,
            .format = .gguf,
            .role = parsed.role,
            .id = try self.identify(dir_len, parsed.stem),
            .path = try self.arena.add(self.path_buf[0..len]),
            .stem = try self.arena.add(parsed.stem),
            .quant = try self.arena.add(parsed.quant),
            .parts = parsed.parts,
            .revision = self.revision,
            .state = if (parsed.parts > 1) .partial else .complete,
        });
        m.size += size;
        m.modified_ms = @max(m.modified_ms, e.modified_ms);
        if (unfinished) {
            m.state = .partial;
            return;
        }
        m.parts_present += 1;
        if (parsed.part == 1 and known != null) m.path = try self.arena.add(self.path_buf[0..len]);
        try self.readHeader(m, self.path_buf[0..len], size, parsed.part == 1);
        if (m.parts > 1 and m.parts_present == m.parts and m.state == .partial) m.state = .complete;
    }

    fn readHeader(self: *Scanner, m: *Model, path: []const u8, size: u64, main: bool) Error!void {
        var f = sys.openRead(path) catch |err| return self.trouble(err);
        defer f.close();
        const h = self.header.read(&f) catch |err| {
            if (err == error.ReadFailed) self.trouble(err) else if (err != error.UnsupportedVersion) m.state = .damaged;
            return;
        };
        m.parameters +|= h.parameters;
        if (h.needed) |needed| if (size < needed) {
            m.state = .damaged;
        };
        // A renamed part shows here: the file knows its own number.
        if (h.parts != m.parts and h.parts > 1) m.state = if (m.parts == 1) .partial else .damaged;
        if (!main) return;
        m.architecture = try self.arena.add(h.architecture.get());
        m.name = try self.arena.add(h.name.get());
        m.context = h.context;
        m.blocks = h.blocks;
        m.chat_template = h.chat_template;
        m.mute = h.vectors;
        if (m.quant.len == 0) if (h.file_type) |t| {
            m.quant = try self.arena.add(gguf_name.fileTypeLabel(t));
        };
    }

    /// Give each model the projector next to it, or in the folder above
    /// (quantizations often have folders of their own).
    fn pairProjectors(self: *Scanner, first: usize) void {
        const rows = self.rows[first..self.n];
        for (rows) |*m| {
            if (m.role != .model or m.format != .gguf or m.projector.len > 0) continue;
            const here = sys.dirName(m.path);
            var best: u8 = 0;
            for (rows) |*p| {
                if (p.role != .projector or p.state != .complete) continue;
                const there = sys.dirName(p.path);
                // At the root itself files of many models may lie together.
                const loose = there.len <= self.base_len and self.repo.len == 0;
                if (loose and !std.mem.eql(u8, p.id, m.id) and !sharesName(m.stem, p.stem)) continue;
                const near: u8 = if (std.mem.eql(u8, here, there)) 4 else if (std.mem.eql(u8, sys.dirName(here), there) and !loose) 2 else continue;
                const score = near + @intFromBool(text.eqlFold(p.quant, "F16") or text.eqlFold(p.quant, "BF16"));
                if (score > best) {
                    best = score;
                    m.projector = p.path;
                }
            }
        }
    }

    /// A folder "vae" says that the folders beside it make one model for
    /// music or pictures together: what reads its descriptions is an ordinary
    /// language model by its file, but nobody can talk with it.
    fn findPieces(self: *Scanner, first: usize) void {
        const rows = self.rows[first..self.n];
        for (rows) |*vae| {
            if (vae.format != .safetensors or !text.eqlFold(sys.baseName(vae.path), "vae")) continue;
            for (rows) |*m| if (m.format == .safetensors and text.eqlFold(sys.dirName(m.path), sys.dirName(vae.path))) {
                m.mute = true;
            };
        }
    }

    // ── Folders of safetensors ──

    const Weights = struct {
        files: u32 = 0,
        size: u64 = 0,
        parts: u32 = 1,
        parts_present: u32 = 0,
        modified_ms: i64 = 0,
        config: bool = false,
        adapter: bool = false,
        template: bool = false,
        tokenizer: bool = false,
        partial: bool = false,
        damaged: bool = false,
    };

    /// The header's length must fit, and every tensor must end inside the
    /// file. Headers too large for the scratch space are checked for length
    /// only.
    fn safetensorsWhole(self: *Scanner, len: usize, size: u64) bool {
        var f = sys.openRead(self.path_buf[0..len]) catch |err| {
            self.trouble(err);
            return true;
        };
        defer f.close();
        var head: [8]u8 = undefined;
        if ((f.readAt(0, &head) catch return true) != 8) return false;
        const n = std.mem.readInt(u64, &head, .little);
        if (n < 2 or n > size -| 8) return false;
        if (n > self.scratch.len) return true;
        const bytes = self.scratch[0..@intCast(n)];
        if ((f.readAt(8, bytes) catch return true) != n or bytes[0] != '{') return false;
        // "data_offsets":[a,b] in each entry: the largest b is the end.
        var end: u64 = 0;
        var at: usize = 0;
        while (std.mem.findPos(u8, bytes, at, "\"data_offsets\"")) |i| {
            const close = std.mem.findScalarPos(u8, bytes, i, ']') orelse return false;
            const comma = std.mem.findScalarPos(u8, bytes[0..close], i, ',') orelse return false;
            end = @max(end, text.parseU64(std.mem.trim(u8, bytes[comma + 1 .. close], " \r\n\t")) orelse return false);
            at = close;
        }
        return end <= size - 8 - n;
    }

    fn weightFolder(self: *Scanner, len: usize, w: *const Weights) Error!void {
        // Loose safetensors files without a configuration (image models,
        // projections) are not something the studio can name or run.
        if (!w.config and !w.adapter) return;
        for (self.rows[0..self.n]) |*m| if (text.eqlFold(m.path, self.path_buf[0..len])) return;
        if (self.repo.len > 0) for (self.rows[self.repo_first..self.n]) |*m| {
            if (m.format != .gguf and !std.mem.eql(u8, m.revision, self.revision)) return;
        };
        const m = try self.row(.{
            .root = self.root_index,
            .source = self.root.source,
            .format = if (w.adapter) .lora else .safetensors,
            .id = try self.identify(len, sys.baseName(self.path_buf[0..len])),
            .path = try self.arena.add(self.path_buf[0..len]),
            .revision = self.revision,
            .size = w.size,
            .parts = w.parts,
            .parts_present = if (w.parts > 1) w.parts_present else w.files,
            .modified_ms = w.modified_ms,
            .chat_template = w.template,
        });
        if (w.files == 0 or w.partial or (w.parts > 1 and w.parts_present < w.parts)) m.state = .partial;
        if (w.damaged) m.state = .damaged;
        if (self.small(len, if (w.adapter) "adapter_config.json" else "config.json")) |config| try self.readConfig(m, config, 0);
        if (!m.chat_template and w.tokenizer) if (self.small(len, "tokenizer_config.json")) |config| {
            m.chat_template = std.mem.find(u8, config, "\"chat_template\"") != null;
        };
    }

    /// A small file in the current folder; null when missing or too large.
    fn small(self: *Scanner, len: usize, name: []const u8) ?[]const u8 {
        const sub = self.down(len, name) orelse return null;
        return sys.readFile(self.path_buf[0..sub], &self.scratch) catch null;
    }

    fn readConfig(self: *Scanner, m: *Model, config: []const u8, depth: u8) Error!void {
        var r = json.Reader.init(config);
        if (r.next().kind != .begin_object) {
            m.state = .damaged;
            return;
        }
        while (true) {
            const k = r.next();
            if (k.kind != .string) {
                if (k.kind != .end_object) m.state = .damaged;
                return;
            }
            const key = r.str(k);
            const v = r.next();
            const is = std.mem.eql;
            if (v.kind == .string) {
                if (is(u8, key, "model_type") and m.architecture.len == 0) m.architecture = try self.jsonText(r.str(v));
                if (is(u8, key, "base_model_name_or_path") and m.format == .lora) m.base = try self.jsonText(r.str(v));
                if ((is(u8, key, "torch_dtype") or is(u8, key, "dtype")) and m.quant.len == 0) m.quant = try self.jsonText(r.str(v));
            } else if (v.kind == .number) {
                if (is(u8, key, "max_position_embeddings")) m.context = @max(m.context, text.parseU64(r.str(v)) orelse 0);
                if (is(u8, key, "num_hidden_layers")) m.blocks = @max(m.blocks, text.parseU64(r.str(v)) orelse 0);
            }
            const from = v.start;
            const end = r.skip(v) orelse {
                m.state = .damaged;
                return;
            };
            // "Qwen3Model" is the body of a model, "Qwen3ForCausalLM" all of it.
            if (v.kind == .begin_array and depth == 0 and is(u8, key, "architectures")) {
                const names = config[from..end];
                m.mute = std.mem.find(u8, names, "\"") != null and std.mem.find(u8, names, "LM") == null and std.mem.find(u8, names, "ConditionalGeneration") == null;
            }
            if (v.kind == .begin_object and depth == 0) {
                const inner = config[from..end];
                if (is(u8, key, "text_config")) try self.readConfig(m, inner, 1);
                // MLX conversions write "quantization", others
                // "quantization_config".
                const mlx = is(u8, key, "quantization");
                if (mlx) m.format = .mlx;
                if (mlx or is(u8, key, "quantization_config")) {
                    var q = json.Reader.init(inner);
                    _ = q.next();
                    if (q.findKey(if (mlx) "bits" else "quant_method")) |t| {
                        var label: [32]u8 = undefined;
                        const s = q.str(t);
                        if (t.kind == .number and s.len < 4) m.quant = try self.arena.add(std.fmt.bufPrint(&label, "{s}bit", .{s}) catch unreachable);
                        if (t.kind == .string) m.quant = try self.jsonText(s);
                    }
                }
            }
        }
    }

    fn jsonText(self: *Scanner, raw: []const u8) Error![]const u8 {
        return self.arena.addJson(raw) catch |err| if (err == error.TextFull) error.TextFull else "";
    }

    // ── The Hugging Face cache ──

    /// models--owner--name/{refs/main, snapshots/<revision>/...}
    fn hubRepo(self: *Scanner, len: usize, name: []const u8) Error!void {
        try self.step();
        var id_buf: [256]u8 = undefined;
        if (name.len == 0 or name.len > id_buf.len) return;
        const size = std.mem.replacementSize(u8, name, "--", "/");
        _ = std.mem.replace(u8, name, "--", "/", id_buf[0..size]);
        self.repo = try self.arena.add(id_buf[0..size]);
        self.repo_first = self.n;
        const base = self.base_len;
        defer {
            self.repo = "";
            self.revision = "";
            self.base_len = base;
        }
        // The current revision first; files that only an older one has are
        // still usable and follow.
        var ref: [128]u8 = undefined;
        var main: []const u8 = "";
        if (self.down(len, sys.local("refs\\main"))) |p| {
            main = std.mem.trim(u8, sys.readFile(self.path_buf[0..p], &ref) catch "", " \r\n");
            for (main) |c| if (!std.ascii.isAlphanumeric(c)) {
                main = "";
                break;
            };
        }
        const snapshots = self.down(len, "snapshots") orelse return;
        if (main.len > 0) if (self.down(snapshots, main)) |p| if (sys.exists(self.path_buf[0..p])) {
            self.revision = try self.arena.add(main);
            self.base_len = p;
            const first = self.n;
            try self.folder(p, 1);
            self.pairProjectors(first);
        };
        _ = self.down(len, "snapshots");
        var dir: sys.Dir = .{};
        if (dir.open(self.path_buf[0..snapshots])) {
            defer dir.close();
            while (dir.next() catch null) |e| {
                if (!e.directory or std.mem.eql(u8, e.name, main)) continue;
                const p = self.down(snapshots, e.name) orelse continue;
                self.revision = try self.arena.add(e.name);
                self.base_len = p;
                const first = self.n;
                try self.folder(p, 1);
                self.pairProjectors(first);
            }
        } else |err| self.trouble(err);
        // Downloads that never finished leave "<hash>.incomplete" blobs, with
        // no hint which file they were to become.
        const blobs = self.down(len, "blobs") orelse return;
        var unfinished: Dangling = .{};
        var blob_dir: sys.Dir = .{};
        blob_dir.open(self.path_buf[0..blobs]) catch return;
        defer blob_dir.close();
        while (blob_dir.next() catch null) |e| if (std.mem.endsWith(u8, e.name, ".incomplete")) {
            unfinished.size += e.size;
            unfinished.count += 1;
            unfinished.modified_ms = @max(unfinished.modified_ms, e.modified_ms);
        };
        if (unfinished.count > 0) _ = try self.row(.{
            .root = self.root_index,
            .source = self.root.source,
            .format = .unknown,
            .state = .partial,
            .id = self.repo,
            .path = try self.arena.add(self.path_buf[0..len]),
            .size = unfinished.size,
            .modified_ms = unfinished.modified_ms,
        });
    }
    const Dangling = struct { size: u64 = 0, count: u32 = 0, modified_ms: i64 = 0 };

    // ── Ollama ──

    /// manifests/<registry>/<owner>/<model>/<tag> name the blobs.
    fn ollama(self: *Scanner, len: usize) Error!void {
        const top = self.down(len, "manifests") orelse return;
        if (!sys.exists(self.path_buf[0..top])) return;
        try self.manifests(len, top, top, 0);
    }

    fn manifests(self: *Scanner, root_len: usize, top: usize, len: usize, depth: u8) Error!void {
        try self.step();
        var dir: sys.Dir = .{};
        dir.open(self.path_buf[0..len]) catch |err| return self.trouble(err);
        defer dir.close();
        while (dir.next() catch |err| blk: {
            self.trouble(err);
            break :blk null;
        }) |e| {
            const sub = self.down(len, e.name) orelse continue;
            if (e.directory) {
                if (depth < 6 and !e.reparse) try self.manifests(root_len, top, sub, depth + 1);
            } else if (depth >= 2) try self.manifest(root_len, top, len, sub, e);
        }
    }

    fn manifest(self: *Scanner, root_len: usize, top: usize, dir_len: usize, len: usize, e: sys.Dir.Entry) Error!void {
        // "registry.ollama.ai/library/llama3" + "8b" reads "llama3:8b".
        var id_buf: [sys.path_max]u8 = undefined;
        var model = self.path_buf[top + 1 .. dir_len];
        for ([_][]const u8{ sys.local("registry.ollama.ai\\library\\"), sys.local("registry.ollama.ai\\") }) |usual| {
            if (std.mem.startsWith(u8, model, usual)) {
                model = model[usual.len..];
                break;
            }
        }
        const id = std.fmt.bufPrint(&id_buf, "{s}:{s}", .{ model, e.name }) catch return;
        std.mem.replaceScalar(u8, id, sys.separator, '/');
        const body = sys.readFile(self.path_buf[0..len], &self.scratch) catch |err| return self.trouble(err);
        var m: Model = .{ .root = self.root_index, .source = .ollama, .format = .gguf, .id = "", .path = "", .modified_ms = e.modified_ms, .parts_present = 1 };
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return self.trouble(error.Damaged);
        const layers = r.findKey("layers") orelse return self.trouble(error.Damaged);
        if (layers.kind != .begin_array) return self.trouble(error.Damaged);
        var model_blob: ?[]const u8 = null;
        while (true) {
            const t = r.next();
            if (t.kind != .begin_object) break;
            const raw = r.raw(t) orelse return self.trouble(error.Damaged);
            const kind = member(raw, "mediaType") orelse continue;
            const digest = member(raw, "digest") orelse continue;
            const size = text.parseU64(member(raw, "size") orelse "") orelse continue;
            const is_model = std.mem.endsWith(u8, kind, "image.model");
            const is_projector = std.mem.endsWith(u8, kind, "image.projector");
            if (std.mem.endsWith(u8, kind, "image.template")) m.chat_template = true;
            if (!is_model and !is_projector) continue;
            const hex = std.mem.cutPrefix(u8, digest, "sha256:") orelse continue;
            var hash: [32]u8 = undefined;
            // Also keeps anything but a hash out of the path.
            if (!@import("hashing.sig").parseHex(hex, &hash)) continue;
            var name: [80]u8 = undefined;
            var path: [sys.path_max]u8 = undefined;
            const blob = sys.join(&path, self.path_buf[0..root_len], std.fmt.bufPrint(&name, sys.local("blobs\\sha256-{s}"), .{hex}) catch continue) catch continue;
            const here = if (sys.stat(blob)) |s| s.size == size else |_| false;
            if (is_model) {
                m.size = size;
                m.path = try self.arena.add(blob);
                if (here) model_blob = m.path else {
                    m.state = .partial;
                    m.parts_present = 0;
                }
            } else if (here) m.projector = try self.arena.add(blob);
        }
        if (m.path.len == 0) return;
        m.id = try self.arena.add(id);
        const template = m.chat_template;
        if (model_blob) |p| try self.readHeader(&m, p, m.size, true);
        m.chat_template = m.chat_template or template;
        _ = try self.row(m);
    }
};

/// A string or number member of a JSON object, raw.
fn member(object: []const u8, key: []const u8) ?[]const u8 {
    var r = json.Reader.init(object);
    if (r.next().kind != .begin_object) return null;
    const t = r.findKey(key) orelse return null;
    return if (t.kind == .string or t.kind == .number) r.str(t) else null;
}

fn endsFold(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and text.eqlFold(s[s.len - suffix.len ..], suffix);
}

/// "gemma-3-4b-it-Q4_K_M" and "mmproj-gemma-3-4b-it-f16" belong together.
fn sharesName(model: []const u8, projector: []const u8) bool {
    const quant = gguf_name.quantLabel(model);
    const bare = std.mem.trimEnd(u8, if (quant.len > 0 and std.mem.endsWith(u8, model, quant)) model[0 .. model.len - quant.len] else model, "-_.");
    return bare.len >= 3 and text.findFold(projector, bare) != null;
}
