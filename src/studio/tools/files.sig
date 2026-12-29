//! The file tools: list, read, search, write, edit and undo, only in shared
//! folders (see paths.sig). Changes are prepared first, with a diff to show,
//! and then committed: the commit refuses when the file is no longer the one
//! the diff was made from. Before every change the old file is copied to
//! the app's own undo folder.
const std = @import("std");
const services = @import("studio_services");
const paths = @import("paths.sig");
const json = @import("json.sig");
const risk = @import("risk.sig");
const Differ = @import("diff.sig").Differ;
const ignore = @import("ignore.sig");
pub const Regex = @import("regex.sig").Regex;
const sys = services.sys;
const text = services.text;
const Handle = paths.Handle;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_file = 16 << 20;
const max_arguments = 1 << 20;

pub const Error = paths.Error || error{ TooBig, NotText, NotUnique, NoMatch, NoChange, Changed, BadArguments, Full, NoSnapshot, OtherChat, OtherFolder, BadPattern };

extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn FlushFileBuffers(Handle) callconv(.winapi) c_int;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetFileInformationByHandleEx(Handle, u32, *anyopaque, u32) callconv(.winapi) c_int;
extern "ntdll" fn NtSetInformationFile(Handle, *paths.IO_STATUS, *const anyopaque, u32, u32) callconv(.winapi) u32;
extern "ntdll" fn NtQuerySecurityObject(Handle, u32, ?*anyopaque, u32, *u32) callconv(.winapi) u32;
extern "ntdll" fn NtSetSecurityObject(Handle, u32, *const anyopaque) callconv(.winapi) u32;

pub const Digest = [32]u8;
pub const Change = struct {
    /// Real path.
    path: []const u8,
    diff: []const u8,
    /// False when the diff was too long to show in full.
    diff_complete: bool,
    added: usize,
    removed: usize,
    /// Null for a new file.
    before: ?Digest,
    after: Digest,
};
pub const Snapshot = struct { id: u64, chat: u64, at_ms: i64, path: []const u8, created: bool };

pub const SearchLimits = struct { hits: usize = 200, files: usize = 50_000, file_bytes: usize = 4 << 20, ms: u64 = 20_000 };
/// How `searchWith` looks.
pub const Search = struct {
    match_case: bool = false,
    /// Compiled from the text; else the text is looked for as it is.
    regex: ?*Regex = null,
    /// Lines to show before and after each hit.
    around: usize = 0,
    /// Also what a .gitignore names, and folders that programs fill.
    all: bool = false,
    limits: SearchLimits = .{},
};
pub const max_around = 10;

/// Working storage of about 71 MB, one call at a time: static storage. A
/// result points into it and is good until the next call.
pub const Files = struct {
    shares: paths.Shares = .{},
    /// The app's folder for undo copies; add it with `shares.protect`.
    undo_buf: [sys.path_max]u8 = undefined,
    undo_len: usize = 0,
    cancel: ?*const services.net_socket.Cancel = null,
    /// Whose changes `undo`, `look` and `flip` may touch: this chat's (0: the
    /// user's own on a project page). Null: any, for a caller that has no
    /// chats.
    owner: ?u64 = null,

    a: services.big.Big([max_file + 1]u8) = .{},
    b: services.big.Big([max_file + 1]u8) = .{},
    c: services.big.Big([max_file + 8 * sys.path_max]u8) = .{},
    strings: [4 * max_arguments]u8 = undefined,
    out: [512 << 10]u8 = undefined,
    full: [sys.path_max]u8 = undefined,
    real: [sys.path_max]u8 = undefined,
    differ: Differ = .{},
    rules: ignore.Rules = .{},
    glob: ignore.Glob = .{},
    newest: [200]struct { written: i64, len: usize, name: [sys.path_max]u8 } = undefined,
    order: [200]u16 = undefined,
    /// The change between `prepare` and `commit`, with its own copies.
    pending: struct { ready: bool = false, new: []const u8 = "", chat: u64 = 0, path: [sys.path_max]u8 = undefined, len: usize = 0, real: [sys.path_max]u8 = undefined } = .{},

    pub fn setUndoFolder(self: *Files, path: []const u8) Error!void {
        sys.makeDirs(path) catch return error.IoFailed;
        try self.shares.protect(path);
        if (path.len > self.undo_buf.len) return error.PathTooLong;
        @memcpy(self.undo_buf[0..path.len], path);
        self.undo_len = path.len;
    }

    /// The real path a call is about, for the policy. An error means the
    /// call cannot work: treat it as outside.
    pub fn where(self: *Files, chat: u64, path: []const u8, want: paths.Want, out: *[sys.path_max]u8) Error![]const u8 {
        const place = try self.shares.locate(chat, path, want, &self.full);
        return self.shares.real(place, out);
    }

    // ── Reading ──

    /// Lines with numbers, and what is left.
    pub fn read(self: *Files, chat: u64, path: []const u8, first_line: usize, lines: usize) Error![]const u8 {
        const place = try self.shares.locate(chat, path, .read, &self.full);
        const h = try self.shares.open(place, .file);
        defer paths.close(h);
        const body = try textOf(try load(h, self.a.get()));
        var w: Out = .{ .buf = &self.out };
        var n: usize = 0;
        var at: usize = 0;
        while (at < body.len) {
            const end = std.mem.findScalarPos(u8, body, at, '\n') orelse body.len;
            n += 1;
            if (n >= first_line) {
                if (n - first_line >= lines or !w.fits(end - at + 100)) {
                    w.print("[More from line {d}]\n", .{n});
                    if (n == first_line) return error.TooBig;
                    return w.done();
                }
                w.print("{d}\t", .{n});
                w.put(std.mem.trimEnd(u8, body[at..end], "\r"));
                w.put("\n");
            }
            at = end + 1;
        }
        if (n < first_line) w.print("[The file has {d} lines]\n", .{n});
        return w.done();
    }

    /// The bytes as they are, for an attachment or the sandbox's `in`.
    pub fn bytes(self: *Files, chat: u64, path: []const u8) Error![]const u8 {
        const place = try self.shares.locate(chat, path, .read, &self.full);
        const h = try self.shares.open(place, .file);
        defer paths.close(h);
        return load(h, self.a.get());
    }

    pub fn list(self: *Files, chat: u64, path: []const u8, offset: usize) Error![]const u8 {
        const place = try self.shares.locate(chat, path, .read, &self.full);
        const h = try self.shares.open(place, .folder);
        defer paths.close(h);
        var w: Out = .{ .buf = &self.out };
        var dir: Folder = .{ .handle = h };
        var n: usize = 0;
        while (try dir.next()) |e| : (n += 1) {
            if (n < offset) continue;
            if (n - offset == 1000 or !w.fits(900)) {
                w.print("[More from offset {d}]\n", .{n});
                return w.done();
            }
            w.put(e.name);
            if (e.link) w.put("  (link, not followed)\n") else if (e.folder) w.put("\\\n") else w.print("  {d} bytes\n", .{e.size});
        }
        if (n == 0) w.put("[The folder is empty]\n");
        return w.done();
    }

    /// Text in files below a folder. Places where keys are kept, links and
    /// .git are left out and counted; so is what a .gitignore names.
    pub fn search(self: *Files, chat: u64, path: []const u8, needle: []const u8, pattern: []const u8, match_case: bool, limits: SearchLimits) Error![]const u8 {
        return self.searchWith(chat, path, needle, pattern, .{ .match_case = match_case, .limits = limits });
    }
    pub fn searchWith(self: *Files, chat: u64, path: []const u8, needle: []const u8, pattern: []const u8, how: Search) Error![]const u8 {
        if (needle.len == 0) return error.BadArguments;
        const limits = how.limits;
        const around: usize = @min(how.around, max_around);
        var walk: Walk = undefined;
        try walk.start(self, chat, path, how.all, limits);
        defer walk.end();
        var w: Out = .{ .buf = &self.out };
        var hits: usize = 0;
        files: while (try walk.next()) |e| {
            if (pattern.len > 0 and !like(e.name, pattern)) continue;
            if (!walk.counted()) break;
            if (e.size > limits.file_bytes) {
                walk.skipped += 1;
                continue;
            }
            const h = paths.openBelow(walk.folder(), e.name, .file, .existing) catch {
                walk.skipped += 1;
                continue;
            };
            defer paths.close(h);
            const body = textOf(load(h, self.a.get()) catch {
                walk.skipped += 1;
                continue;
            }) catch continue;
            var near: Near = .{ .out = &w, .name = walk.below(), .body = body, .around = around, .first = hits == 0 };
            var budget: u64 = 400_000_000;
            var at: usize = 0;
            var line: usize = 1;
            while (true) {
                const found = (if (how.regex) |r| findLine(r, body, at, &budget) catch {
                    walk.why = "the regular expression takes too long in a large file";
                    break :files;
                } else find(body, at, needle, how.match_case)) orelse break;
                line += std.mem.count(u8, body[at..found], "\n");
                const start = if (std.mem.findScalarLast(u8, body[0..found], '\n')) |p| p + 1 else 0;
                const end = std.mem.findScalarPos(u8, body, found, '\n') orelse body.len;
                if (hits == limits.hits or !w.fits(1600 * (2 * around + 1))) {
                    walk.why = "the limit of results";
                    break :files;
                }
                hits += 1;
                near.before(line);
                near.show(line, start, end, ':');
                near.until = line + around;
                if (end == body.len) break;
                at = end + 1;
                line += 1;
            }
            near.after();
        }
        if (hits == 0) w.put("[Nothing found]\n");
        walk.report(&w);
        return w.done();
    }

    /// Files whose name or path fits a pattern, the newest first.
    pub fn findNames(self: *Files, chat: u64, path: []const u8, pattern: []const u8, all: bool, limits: SearchLimits) Error![]const u8 {
        self.glob.init(pattern) catch return error.BadPattern;
        var walk: Walk = undefined;
        try walk.start(self, chat, path, all, limits);
        defer walk.end();
        const most: usize = @min(limits.hits, self.newest.len);
        if (most == 0) return error.BadArguments;
        var n: usize = 0;
        var total: usize = 0;
        while (try walk.next()) |e| {
            if (!walk.counted()) break;
            const rest = walk.below();
            if (!self.glob.matches(rest)) continue;
            total += 1;
            // Sorted from the newest on, by what is where: the names stay.
            if (n == most and e.written <= self.newest[self.order[n - 1]].written) continue;
            const slot = if (n < most) n else self.order[n - 1];
            var i = if (n < most) n else n - 1;
            while (i > 0 and self.newest[self.order[i - 1]].written < e.written) : (i -= 1) self.order[i] = self.order[i - 1];
            self.order[i] = @intCast(slot);
            if (n < most) n += 1;
            const to = &self.newest[slot];
            to.written = e.written;
            to.len = rest.len;
            @memcpy(to.name[0..rest.len], rest);
        }
        var w: Out = .{ .buf = &self.out };
        var shown: usize = 0;
        for (self.order[0..n]) |slot| {
            const one = &self.newest[slot];
            if (!w.fits(one.len + 700)) break;
            w.put(one.name[0..one.len]);
            w.put("\n");
            shown += 1;
        }
        if (total == 0) w.put("[No file fits]\n");
        if (total > shown) w.print("[{d} files fit; these are the newest {d}]\n", .{ total, shown });
        walk.report(&w);
        return w.done();
    }

    // ── Changing ──

    /// Get a whole new text ready. Nothing is written yet.
    pub fn prepareWrite(self: *Files, chat: u64, path: []const u8, new: []const u8) Error!Change {
        if (new.len > max_file) return error.TooBig;
        @memcpy(self.c.get()[0..new.len], new);
        const old = try self.current(chat, path);
        return self.ready(old, self.c.get()[0..new.len]);
    }

    /// Get a text ready that is added at the end of a file, on a line of its
    /// own. Without the file it is a new one.
    pub fn prepareAppend(self: *Files, chat: u64, path: []const u8, more: []const u8) Error!Change {
        const found = try self.current(chat, path);
        const old = found orelse "";
        _ = try textOf(old);
        const crlf = std.mem.find(u8, old, "\r\n") != null and std.mem.findScalar(u8, more, '\r') == null;
        // The end of a text is often lost on the way here.
        const gap: []const u8 = if (old.len == 0 or old[old.len - 1] == '\n' or more.len == 0 or more[0] == '\n' or more[0] == '\r') "" else if (std.mem.find(u8, old, "\r\n") != null) "\r\n" else "\n";
        const n = more.len + if (crlf) std.mem.count(u8, more, "\n") else 0;
        if (old.len + gap.len + n > max_file) return error.TooBig;
        const room: []u8 = self.c.get();
        @memcpy(room[0..old.len], old);
        @memcpy(room[old.len..][0..gap.len], gap);
        const rest = room[old.len + gap.len ..][0..n];
        if (crlf) _ = std.mem.replace(u8, more, "\n", "\r\n", rest) else @memcpy(rest, more);
        return self.ready(found, room[0 .. old.len + gap.len + n]);
    }

    /// Get edits ready: a JSON array of {old, new, all}. They apply one after
    /// the other; if one does not fit, none is made.
    pub fn prepareEdit(self: *Files, chat: u64, path: []const u8, edits: []const u8) Error!Change {
        const old = (try self.current(chat, path)) orelse return error.NotFound;
        _ = try textOf(old);
        // Two buffers in turn; the last result ends up in `c`.
        const crlf = std.mem.find(u8, old, "\r\n") != null;
        var now: []const u8 = old;
        var other = false;
        var it: json.Items = .init(edits);
        var any = false;
        while (it.next()) |edit| {
            any = true;
            var used: usize = 0;
            const from = try self.piece(json.get(edit, "old"), crlf, &used);
            const to = try self.piece(json.get(edit, "new"), crlf, &used);
            if (from.len == 0) return error.BadArguments;
            const all = json.getBool(edit, "all") orelse false;
            const count = std.mem.count(u8, now, from);
            if (count == 0) return error.NoMatch;
            // "aa" in "aaa": two places, though they overlap.
            const first = std.mem.find(u8, now, from).?;
            if (!all and std.mem.findPos(u8, now, first + 1, from) != null) return error.NotUnique;
            const n = now.len - count * from.len + count * to.len;
            if (n > max_file) return error.TooBig;
            const room: []u8 = if (other) self.b.get() else self.c.get()[0..max_file];
            _ = std.mem.replace(u8, now, from, to, room);
            now = room[0..n];
            other = !other;
        }
        if (!any) return error.BadArguments;
        if (!other) {
            @memcpy(self.c.get()[0..now.len], now);
            now = self.c.get()[0..now.len];
        }
        return self.ready(old, now);
    }

    /// One string of an edit. In a file with Windows line ends a plain line
    /// end in the edit means that one.
    fn piece(self: *Files, raw: ?[]const u8, crlf: bool, used: *usize) Error![]const u8 {
        const value = json.string(raw orelse return error.BadArguments, self.strings[used.*..]) orelse return error.BadArguments;
        used.* += value.len;
        if (!crlf or std.mem.findScalar(u8, value, '\r') != null) return value;
        const extra = std.mem.count(u8, value, "\n");
        if (extra == 0) return value;
        if (value.len + extra > self.strings.len - used.*) return error.TooBig;
        const out = self.strings[used.*..][0 .. value.len + extra];
        _ = std.mem.replace(u8, value, "\n", "\r\n", out);
        used.* += out.len;
        return out;
    }

    /// Existing content in `a`, null when there is no such file.
    fn current(self: *Files, chat: u64, path: []const u8) Error!?[]const u8 {
        const place = try self.shares.locate(chat, path, .write, &self.full);
        if (place.rest.len == 0) return error.NotAFile;
        @memcpy(self.pending.path[0..place.full.len], place.full);
        self.pending.len = place.full.len;
        self.pending.chat = chat;
        self.pending.ready = false;
        const h = self.shares.open(place, .file) catch |err| return if (err == error.NotFound) null else err;
        defer paths.close(h);
        return try load(h, self.a.get());
    }

    fn ready(self: *Files, old: ?[]const u8, new: []const u8) Error!Change {
        if (old) |o| if (std.mem.eql(u8, o, new)) return error.NoChange;
        self.pending.new = new;
        const place = try self.shares.locate(self.pending.chat, self.pending.path[0..self.pending.len], .write, &self.full);
        const name = try self.shares.real(place, &self.pending.real);
        self.pending.ready = true;
        const shown = std.unicode.utf8ValidateSlice(new) and std.unicode.utf8ValidateSlice(old orelse "");
        const d: Differ.Result = if (shown) self.differ.run(old orelse "", new, &self.out) else .{ .text = "[Not text]\n", .added = 0, .removed = 0, .complete = false };
        return .{
            .path = name,
            .diff = d.text,
            .diff_complete = d.complete,
            .added = d.added,
            .removed = d.removed,
            .before = if (old) |o| digest(o) else null,
            .after = digest(new),
        };
    }

    /// Make the prepared change and return its undo number. `change` is what
    /// the last `prepare` returned.
    pub fn commit(self: *Files, change: Change, now_ms: i64) Error!u64 {
        if (!self.pending.ready) return error.BadArguments;
        self.pending.ready = false;
        // Once more: sharing may have ended while the question was open.
        const place = try self.shares.locate(self.pending.chat, self.pending.path[0..self.pending.len], .write, &self.full);
        if (!std.mem.eql(u8, &digest(self.pending.new), &change.after)) return error.Changed;
        const id = try self.snapshot(place, change, now_ms);
        errdefer self.drop(id);
        try self.put(place, self.pending.new, change.before);
        return id;
    }

    /// Write beside the file and rename over it. `before` is what must be
    /// there now.
    fn put(self: *Files, place: paths.Place, new: []const u8, before: ?Digest) Error!void {
        const root = try paths.Shares.openShare(place);
        defer paths.close(root);
        // Folders on the way are made as needed, one by one, never via links.
        var parent = root;
        defer if (parent != root) paths.close(parent);
        var it = std.mem.splitScalar(u8, place.rest, '\\');
        var name = it.first();
        while (it.next()) |following| {
            const h = try paths.openBelow(parent, name, .folder, if (before == null) .folder_or_new else .existing);
            if (parent != root) paths.close(parent);
            parent = h;
            name = following;
        }
        var security: [8192]u8 align(8) = undefined;
        var has_security = false;
        if (paths.openBelow(parent, name, .file, .existing)) |h| {
            defer paths.close(h);
            const expected = before orelse return error.Changed;
            if (!std.mem.eql(u8, &digest(try load(h, self.b.get())), &expected)) return error.Changed;
            if (try attributes(h) & 1 != 0) return error.ReadOnly;
            var need: u32 = 0;
            if (NtQuerySecurityObject(h, 4, &security, security.len, &need) != 0) return error.AccessDenied;
            has_security = true;
        } else |err| {
            if (err != error.NotFound) return err;
            if (before != null) return error.Changed;
        }
        var temp: [40]u8 = undefined;
        const temp_name = std.fmt.bufPrint(&temp, ".studio-{x:0>16}.tmp", .{sys.randomU64()}) catch unreachable;
        const h = try paths.openBelow(parent, temp_name, .file, .create_new);
        defer paths.close(h);
        errdefer deleteHandle(h) catch {};
        if (has_security) {
            // The new file keeps who may open the old one.
            const control = std.mem.readInt(u16, security[2..4], .little);
            const protected: u32 = if (control & 0x1000 != 0) 0x8000_0000 else 0x2000_0000;
            if (NtSetSecurityObject(h, 4 | protected, &security) != 0) return error.AccessDenied;
        }
        var at: usize = 0;
        while (at < new.len) {
            var n: u32 = 0;
            if (WriteFile(h, new[at..].ptr, @intCast(@min(new.len - at, 1 << 20)), &n, null) == 0) return if (GetLastError() == 112) error.DiskFull else error.IoFailed;
            at += n;
        }
        if (FlushFileBuffers(h) == 0) return error.IoFailed;
        const Rename = extern struct { replace: u8, root: Handle, len: u32, name: [256]u16 };
        var rename: Rename = .{ .replace = @intFromBool(before != null), .root = parent, .len = 0, .name = undefined };
        const n = std.unicode.utf8ToUtf16Le(&rename.name, name) catch return error.BadName;
        rename.len = @intCast(n * 2);
        var io: paths.IO_STATUS = .{};
        paths.check(NtSetInformationFile(h, &io, &rename, @intCast(@offsetOf(Rename, "name") + @max(n, 2) * 2), 10)) catch |err| return if (err == error.Exists) error.Changed else err;
    }

    // ── Undo ──

    fn undoPath(self: *const Files, id: u64, out: *[sys.path_max]u8) Error![]const u8 {
        if (self.undo_len == 0) return error.NoSnapshot;
        var name: [32]u8 = undefined;
        return sys.join(out, self.undo_buf[0..self.undo_len], std.fmt.bufPrint(&name, "{d:0>20}.undo", .{id}) catch unreachable) catch error.PathTooLong;
    }

    fn snapshot(self: *Files, place: paths.Place, change: Change, now_ms: i64) Error!u64 {
        // Time in ms, then room for more in the same ms.
        const id = (@as(u64, @intCast(@max(now_ms, 0))) << 10) | (sys.randomU64() & 1023);
        const old: []const u8 = if (change.before != null) old: {
            const h = try self.shares.open(place, .file);
            defer paths.close(h);
            break :old try load(h, self.a.get());
        } else "";
        if (change.before) |d| if (!std.mem.eql(u8, &digest(old), &d)) return error.Changed;
        // The new text is in `c`; the copy is put together in `b`.
        const room: []u8 = self.b.get();
        var w = json.Writer.init(room);
        w.beginObject();
        w.field("path", change.path);
        w.key("created");
        w.boolean(change.before == null);
        w.key("at");
        w.int(now_ms);
        w.field("chat", &std.fmt.bytesToHex(std.mem.toBytes(self.pending.chat), .lower));
        w.field("root", place.share.path[0..place.share.len]);
        w.field("after", &std.fmt.bytesToHex(change.after, .lower));
        w.endObject();
        w.raw("\n");
        if (w.overflow or old.len > room.len - w.len) return error.TooBig;
        @memcpy(room[w.len..][0..old.len], old);
        var buf: [sys.path_max]u8 = undefined;
        sys.writeFileAtomic(try self.undoPath(id, &buf), room[0 .. w.len + old.len]) catch return error.IoFailed;
        return id;
    }

    fn drop(self: *Files, id: u64) void {
        var buf: [sys.path_max]u8 = undefined;
        sys.removeFile(self.undoPath(id, &buf) catch return) catch {};
    }

    /// Put the file back as it was before change `id`. Refused when anyone
    /// changed it since, or when the folder is not shared for writing now.
    pub fn undo(self: *Files, id: u64) Error!void {
        var buf: [sys.path_max]u8 = undefined;
        const raw = sys.readFile(try self.undoPath(id, &buf), self.c.get()) catch return error.NoSnapshot;
        const line = std.mem.findScalar(u8, raw, '\n') orelse return error.NoSnapshot;
        const head = raw[0..line];
        const old = raw[line + 1 ..];
        var name: [sys.path_max]u8 = undefined;
        const path = json.getString(head, "path", &name) orelse return error.NoSnapshot;
        var hex: [64]u8 = undefined;
        var after: Digest = undefined;
        _ = std.fmt.hexToBytes(&after, json.getString(head, "after", &hex) orelse return error.NoSnapshot) catch return error.NoSnapshot;
        const chat = chatOf(head) orelse return error.NoSnapshot;
        const place = try self.belongs(head, chat, path);
        if (json.getBool(head, "created") orelse return error.NoSnapshot) {
            const root = try paths.Shares.openShare(place);
            defer paths.close(root);
            const h = paths.openToDelete(root, place.rest) catch |err| return if (err == error.NotFound) error.Changed else err;
            defer paths.close(h);
            if (!std.mem.eql(u8, &digest(try load(h, self.a.get())), &after)) return error.Changed;
            try deleteHandle(h);
        } else try self.put(place, old, after);
        self.drop(id);
    }

    /// What undo copy `id` is about, and how its file is now.
    pub const Look = struct {
        path: []const u8,
        /// Not shared for writing now, or it cannot be read.
        closed: bool = false,
        /// What the file held after the change; null: it was removed.
        after: ?Digest,
        /// What it holds once the change is undone; null: it goes away.
        before: ?Digest,
        /// Null: there is no such file.
        now: ?Digest = null,
    };
    pub fn look(self: *Files, id: u64, name: *[sys.path_max]u8) Error!Look {
        var buf: [sys.path_max]u8 = undefined;
        const raw = sys.readFile(try self.undoPath(id, &buf), self.c.get()) catch return error.NoSnapshot;
        const line = std.mem.findScalar(u8, raw, '\n') orelse return error.NoSnapshot;
        const head = raw[0..line];
        var out: Look = .{
            .path = json.getString(head, "path", name) orelse return error.NoSnapshot,
            .after = if (json.getBool(head, "gone") orelse false) null else afterOf(head) orelse return error.NoSnapshot,
            .before = if (json.getBool(head, "created") orelse return error.NoSnapshot) null else digest(raw[line + 1 ..]),
        };
        out.closed = true;
        const place = self.belongs(head, chatOf(head) orelse return error.NoSnapshot, out.path) catch |err| return if (err == error.OtherChat) err else out;
        if (self.shares.open(place, .file)) |h| {
            defer paths.close(h);
            out.now = digest(load(h, self.a.get()) catch return out);
        } else |err| if (err != error.NotFound) return out;
        out.closed = false;
        return out;
    }

    /// `undo` that can itself be undone: the number returned puts the file
    /// back as it is now. `id` is used up.
    pub fn flip(self: *Files, id: u64, now_ms: i64) Error!u64 {
        var buf: [sys.path_max]u8 = undefined;
        const raw = sys.readFile(try self.undoPath(id, &buf), self.c.get()) catch return error.NoSnapshot;
        const line = std.mem.findScalar(u8, raw, '\n') orelse return error.NoSnapshot;
        const head = raw[0..line];
        const old = raw[line + 1 ..];
        var name: [sys.path_max]u8 = undefined;
        const path = json.getString(head, "path", &name) orelse return error.NoSnapshot;
        const after = afterOf(head) orelse return error.NoSnapshot;
        const chat = chatOf(head) orelse return error.NoSnapshot;
        const created = json.getBool(head, "created") orelse return error.NoSnapshot;
        const gone = json.getBool(head, "gone") orelse false;
        const place = try self.belongs(head, chat, path);
        const now: []const u8 = if (gone) "" else now: {
            const h = self.shares.open(place, .file) catch |err| return if (err == error.NotFound) error.Changed else err;
            defer paths.close(h);
            break :now try load(h, self.a.get());
        };
        if (!gone and !std.mem.eql(u8, &digest(now), &after)) return error.Changed;
        // The way back first; without it nothing is touched.
        const back = (@as(u64, @intCast(@max(now_ms, 0))) << 10) | (sys.randomU64() & 1023);
        var w = json.Writer.init(self.b.get());
        w.beginObject();
        w.field("path", path);
        w.key("created");
        w.boolean(gone);
        w.key("gone");
        w.boolean(created);
        w.key("at");
        w.int(now_ms);
        w.field("chat", &std.fmt.bytesToHex(std.mem.toBytes(chat), .lower));
        w.field("root", place.share.path[0..place.share.len]);
        w.field("after", &std.fmt.bytesToHex(digest(old), .lower));
        w.endObject();
        w.raw("\n");
        if (w.overflow or now.len > self.b.get().len - w.len) return error.TooBig;
        @memcpy(self.b.get()[w.len..][0..now.len], now);
        sys.writeFileAtomic(try self.undoPath(back, &buf), self.b.get()[0 .. w.len + now.len]) catch return error.IoFailed;
        errdefer self.drop(back);
        if (created) {
            const root = try paths.Shares.openShare(place);
            defer paths.close(root);
            const h = paths.openToDelete(root, place.rest) catch |err| return if (err == error.NotFound) error.Changed else err;
            defer paths.close(h);
            if (!std.mem.eql(u8, &digest(try load(h, self.a.get())), &after)) return error.Changed;
            try deleteHandle(h);
        } else try self.put(place, old, if (gone) null else after);
        self.drop(id);
        return back;
    }
    fn afterOf(head: []const u8) ?Digest {
        var hex: [64]u8 = undefined;
        var out: Digest = undefined;
        const digits = json.getString(head, "after", &hex) orelse return null;
        if ((std.fmt.hexToBytes(&out, digits) catch return null).len != out.len) return null;
        return out;
    }

    /// Where a change was made, when it was made in the chat that asks and
    /// in the folder that is still shared with it.
    fn belongs(self: *Files, head: []const u8, chat: u64, path: []const u8) Error!paths.Place {
        if (self.owner) |o| if (o != chat) return error.OtherChat;
        const place = try self.shares.locate(chat, path, .write, &self.full);
        var root: [sys.path_max]u8 = undefined;
        // (copies from before folders were noted have none)
        if (json.getString(head, "root", &root)) |was| if (!text.eqlFold(was, place.share.path[0..place.share.len])) return error.OtherFolder;
        return place;
    }
    /// A chat got its lasting number: change `id`, made under the first one,
    /// goes with it.
    pub fn adopt(self: *Files, id: u64, from: u64, to: u64) Error!void {
        var buf: [sys.path_max]u8 = undefined;
        const raw = sys.readFile(try self.undoPath(id, &buf), self.a.get()) catch return error.NoSnapshot;
        const head = raw[0 .. std.mem.findScalar(u8, raw, '\n') orelse return error.NoSnapshot];
        if ((chatOf(head) orelse return error.NoSnapshot) != from) return error.OtherChat;
        const old = std.fmt.bytesToHex(std.mem.toBytes(from), .lower);
        const at = std.mem.find(u8, head, "\"chat\":\"" ++ old) orelse return error.NoSnapshot;
        @memcpy(raw[at + 8 ..][0..16], &std.fmt.bytesToHex(std.mem.toBytes(to), .lower));
        sys.writeFileAtomic(try self.undoPath(id, &buf), raw) catch return error.IoFailed;
    }

    fn chatOf(head: []const u8) ?u64 {
        var hex: [16]u8 = undefined;
        var chat: [8]u8 = undefined;
        _ = std.fmt.hexToBytes(&chat, json.getString(head, "chat", &hex) orelse return null) catch return null;
        return std.mem.bytesToValue(u64, &chat);
    }

    /// The newest changes that can be undone, newest first.
    pub fn snapshots(self: *Files, out: []Snapshot, names: []u8) Error![]Snapshot {
        var n: usize = 0;
        var ids: [256]u64 = undefined;
        const count = self.undoIds(&ids);
        std.mem.sort(u64, ids[0..count], {}, std.sort.desc(u64));
        var used: usize = 0;
        for (ids[0..count]) |id| {
            if (n == out.len) break;
            var buf: [sys.path_max]u8 = undefined;
            const file = sys.readFile(try self.undoPath(id, &buf), self.c.get()) catch continue;
            const head = file[0 .. std.mem.findScalar(u8, file, '\n') orelse continue];
            if (names.len - used < sys.path_max) break;
            const path = json.getString(head, "path", names[used..]) orelse continue;
            used += path.len;
            out[n] = .{ .id = id, .chat = chatOf(head) orelse continue, .at_ms = json.getInt(head, "at") orelse 0, .path = path, .created = json.getBool(head, "created") orelse false };
            n += 1;
        }
        return out[0..n];
    }

    /// Delete undo copies older than `before_ms`.
    pub fn forgetOld(self: *Files, before_ms: i64) void {
        var ids: [256]u64 = undefined;
        while (true) {
            var gone = false;
            for (ids[0..self.undoIds(&ids)]) |id| if (@as(i64, @intCast(id >> 10)) < before_ms) {
                self.drop(id);
                gone = true;
            };
            if (!gone) return;
        }
    }
    fn undoIds(self: *Files, ids: []u64) usize {
        if (self.undo_len == 0) return 0;
        var dir: sys.Dir = .{};
        dir.open(self.undo_buf[0..self.undo_len]) catch return 0;
        defer dir.close();
        var n: usize = 0;
        while (dir.next() catch null) |e| {
            const stem = std.mem.cutSuffix(u8, e.name, ".undo") orelse continue;
            const id = std.fmt.parseInt(u64, stem, 10) catch continue;
            if (n == ids.len) {
                // Full: keep the newest.
                const low = std.mem.findMin(u64, ids);
                if (ids[low] < id) ids[low] = id;
                continue;
            }
            ids[n] = id;
            n += 1;
        }
        return n;
    }
};

pub fn digest(data: []const u8) Digest {
    var out: Digest = undefined;
    Sha256.hash(data, &out, .{});
    return out;
}

fn load(h: Handle, out: *[max_file + 1]u8) Error![]const u8 {
    return loadInto(h, out);
}

/// The whole file; it must be smaller than `out`.
pub fn loadInto(h: Handle, out: []u8) Error![]const u8 {
    if (try paths.size(h) >= out.len) return error.TooBig;
    var at: usize = 0;
    while (true) {
        var n: u32 = 0;
        if (ReadFile(h, out[at..].ptr, @intCast(@min(out.len - at, 1 << 20)), &n, null) == 0) return error.IoFailed;
        if (n == 0) return out[0..at];
        at += n;
        if (at == out.len) return error.TooBig;
    }
}

fn textOf(raw: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, raw[0..@min(raw.len, 8192)], 0) != null or !std.unicode.utf8ValidateSlice(raw)) return error.NotText;
    return raw;
}

const Basic = extern struct { times: [4]i64 = @splat(0), attributes: u32 = 0 };
fn attributes(h: Handle) Error!u32 {
    var info: Basic = .{};
    if (GetFileInformationByHandleEx(h, 0, &info, @sizeOf(Basic)) == 0) return error.IoFailed;
    return info.attributes;
}
fn deleteHandle(h: Handle) Error!void {
    var io: paths.IO_STATUS = .{};
    const yes: u8 = 1;
    try paths.check(NtSetInformationFile(h, &io, &yes, 1, 13));
}

/// Walks an open folder by its handle.
const Folder = struct {
    handle: Handle,
    buf: [16 << 10]u8 align(8) = undefined,
    at: ?usize = null,
    started: bool = false,
    name: [1024]u8 = undefined,

    const Entry = struct { name: []const u8, folder: bool, link: bool, size: u64, written: i64 };

    fn next(self: *Folder) Error!?Entry {
        while (true) {
            const at = self.at orelse {
                if (GetFileInformationByHandleEx(self.handle, if (self.started) 10 else 11, &self.buf, self.buf.len) == 0)
                    return if (GetLastError() == 18) null else error.IoFailed;
                self.started = true;
                self.at = 0;
                continue;
            };
            // FILE_ID_BOTH_DIR_INFO
            const step = std.mem.readInt(u32, self.buf[at..][0..4], .little);
            const written = std.mem.readInt(i64, self.buf[at + 24 ..][0..8], .little);
            const size = std.mem.readInt(u64, self.buf[at + 40 ..][0..8], .little);
            const attr = std.mem.readInt(u32, self.buf[at + 56 ..][0..4], .little);
            const len = std.mem.readInt(u32, self.buf[at + 60 ..][0..4], .little);
            const wide: []align(1) const u16 = @ptrCast(self.buf[at + 104 ..][0..len]);
            self.at = if (step == 0) null else at + step;
            var copy: [256]u16 = undefined;
            if (wide.len > copy.len) continue;
            @memcpy(copy[0..wide.len], wide);
            // A name that is not valid Unicode cannot be asked for either.
            const n = std.unicode.utf16LeToUtf8(&self.name, copy[0..wide.len]) catch continue;
            const name = self.name[0..n];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return .{ .name = name, .folder = attr & 0x10 != 0, .link = attr & 0x400 != 0 and isLink(std.mem.readInt(u32, self.buf[at + 64 ..][0..4], .little)), .size = size, .written = written };
        }
    }
    /// The tag is in the EaSize field. Name surrogates point elsewhere;
    /// others (cloud files, compression) are the file itself.
    fn isLink(tag: u32) bool {
        return tag & 0x2000_0000 != 0 or tag == 0;
    }
};

/// All files below a folder, one after the other. Links, .git and places for
/// keys are left out and counted, ignored and built folders too unless they
/// are asked for; a folder that is named itself is always looked into.
const Walk = struct {
    files: *Files,
    stack: [24]struct { dir: Folder, len: usize },
    depth: usize,
    /// Lengths of the shared folder's path and of the start's.
    share: usize,
    base: usize,
    len: usize,
    until: u64,
    limits: SearchLimits,
    all: bool,
    seen: usize,
    skipped: usize,
    ignored: usize,
    why: ?[]const u8,

    fn start(self: *Walk, f: *Files, chat: u64, path: []const u8, all: bool, limits: SearchLimits) Error!void {
        const place = try f.shares.locate(chat, path, .read, &f.full);
        const base = try f.shares.real(place, &f.real);
        self.files = f;
        self.depth = 0;
        self.share = place.share.len;
        self.base = base.len;
        self.len = base.len;
        self.until = sys.monotonicMs() + limits.ms;
        self.limits = limits;
        self.all = all;
        self.seen = 0;
        self.skipped = 0;
        self.ignored = 0;
        self.why = null;
        f.rules.reset();
        if (!all) {
            // The rules of the folders above, from the shared one down.
            const root = try paths.Shares.openShare(place);
            defer paths.close(root);
            const rest = base[@min(self.share + 1, base.len)..];
            var at: usize = 0;
            while (at < rest.len) {
                self.readRules(root, rest[0..at], if (at == 0) 0 else at + 1);
                at = std.mem.findScalarPos(u8, rest, at + 1, '\\') orelse rest.len;
            }
        }
        self.stack[0] = .{ .dir = .{ .handle = try f.shares.open(place, .folder) }, .len = base.len };
        self.depth = 1;
        if (!all) self.readRules(self.stack[0].dir.handle, "", self.base - self.share);
    }
    fn end(self: *Walk) void {
        for (self.stack[0..self.depth]) |*s| paths.close(s.dir.handle);
        self.depth = 0;
    }
    /// `at`: where paths in this folder begin, below the shared one.
    fn readRules(self: *Walk, root: Handle, below_root: []const u8, at: usize) void {
        const rules = &self.files.rules;
        var name: [sys.path_max]u8 = undefined;
        const p = std.fmt.bufPrint(&name, "{s}{s}.gitignore", .{ below_root, if (below_root.len == 0) "" else "\\" }) catch return rules.enter(at, 0);
        const h = paths.openBelow(root, p, .file, .existing) catch return rules.enter(at, 0);
        defer paths.close(h);
        const body = loadInto(h, rules.room()) catch {
            rules.missed = true;
            return rules.enter(at, 0);
        };
        rules.enter(at, body.len);
    }
    /// The folder the last file is in.
    fn folder(self: *const Walk) Handle {
        return self.stack[self.depth - 1].dir.handle;
    }
    /// The last file's path below the start.
    fn below(self: *const Walk) []const u8 {
        return self.files.real[@min(self.base + 1, self.len)..self.len];
    }
    /// One more file is looked at; false at the limit.
    fn counted(self: *Walk) bool {
        self.seen += 1;
        if (self.seen > self.limits.files) self.why = "the limit of files";
        return self.why == null;
    }

    fn next(self: *Walk) Error!?Folder.Entry {
        const f = self.files;
        while (self.depth > 0) {
            const top = &self.stack[self.depth - 1];
            const e = (try top.dir.next()) orelse {
                paths.close(top.dir.handle);
                self.depth -= 1;
                if (!self.all) f.rules.leave();
                continue;
            };
            if (f.cancel) |c| if (c.requested()) {
                self.why = "stopped";
                return null;
            };
            if (sys.monotonicMs() > self.until) {
                self.why = "the time limit";
                return null;
            }
            const len = top.len + 1 + e.name.len;
            if (len > f.real.len) {
                self.skipped += 1;
                continue;
            }
            f.real[top.len] = '\\';
            @memcpy(f.real[top.len + 1 .. len], e.name);
            const full = f.real[0..len];
            if (e.link or text.eqlFold(e.name, ".git") or risk.ofPath(full) != .none or std.meta.isError(f.shares.notGuarded(full))) {
                self.skipped += 1;
                continue;
            }
            if (!self.all and ((e.folder and ignore.isBuilt(e.name)) or f.rules.ignored(full[self.share + 1 ..], e.folder))) {
                self.ignored += 1;
                continue;
            }
            if (!e.folder) {
                self.len = len;
                return e;
            }
            if (self.depth == self.stack.len) {
                self.skipped += 1;
                continue;
            }
            const h = paths.openBelow(top.dir.handle, e.name, .folder, .existing) catch {
                self.skipped += 1;
                continue;
            };
            self.stack[self.depth] = .{ .dir = .{ .handle = h }, .len = len };
            self.depth += 1;
            if (!self.all) self.readRules(h, "", len - self.share);
        }
        return null;
    }

    /// What was not looked at.
    fn report(self: *const Walk, w: *Out) void {
        if (self.why) |reason| w.print("[Not complete: {s}]\n", .{reason});
        if (self.skipped > 0) w.print("[{d} files or folders left out: links, .git, places for keys, or not readable]\n", .{self.skipped});
        if (self.ignored > 0) w.print("[{d} ignored or built files or folders left out; all looks into them too]\n", .{self.ignored});
        if (self.files.rules.missed and !self.all) w.put("[A .gitignore has more rules than are followed here]\n");
    }
};

/// The lines around the hits of one file. No line is shown twice, and `--`
/// stands where some were passed over.
const Near = struct {
    out: *Out,
    name: []const u8,
    body: []const u8,
    around: usize,
    first: bool,
    /// The next line that was not shown.
    at: usize = 0,
    line: usize = 1,
    /// The last line to show after the hit before.
    until: usize = 0,

    fn show(self: *Near, line: usize, from: usize, to: usize, mark: u8) void {
        self.out.print("{s}{c}{d}{c} ", .{ self.name, mark, line, mark });
        const raw = std.mem.trimEnd(u8, self.body[from..to], " \t\r");
        // With lines around it, how far in a line begins says something.
        self.out.put(text.utf8Prefix(if (self.around > 0) raw else std.mem.trimStart(u8, raw, " \t"), 300));
        self.out.put("\n");
        self.at = @min(to + 1, self.body.len);
        self.line = line + 1;
    }
    fn step(self: *Near, visible: bool) bool {
        if (self.at >= self.body.len) return false;
        const to = std.mem.findScalarPos(u8, self.body, self.at, '\n') orelse self.body.len;
        if (visible) self.show(self.line, self.at, to, '-') else {
            self.at = @min(to + 1, self.body.len);
            self.line += 1;
        }
        return true;
    }
    fn after(self: *Near) void {
        while (self.line <= self.until and self.step(true)) {}
    }
    /// Up to the hit in `line`.
    fn before(self: *Near, line: usize) void {
        if (self.around == 0) return;
        while (self.line <= self.until and self.line < line and self.step(true)) {}
        const from = line -| self.around;
        const gap = self.line < from or self.until == 0;
        while (self.line < from and self.step(false)) {}
        if (gap and !self.first) self.out.put("--\n");
        self.first = false;
        while (self.line < line and self.step(true)) {}
    }
};

/// The start of the next line that holds a match.
fn findLine(r: *Regex, body: []const u8, from: usize, budget: *u64) error{TooMuch}!?usize {
    var at = from;
    while (at < body.len) {
        const to = std.mem.findScalarPos(u8, body, at, '\n') orelse body.len;
        if (try r.matches(std.mem.trimEnd(u8, body[at..to], "\r"), budget)) return at;
        at = to + 1;
    }
    return null;
}
fn find(body: []const u8, from: usize, needle: []const u8, match_case: bool) ?usize {
    if (match_case) return std.mem.findPos(u8, body, from, needle);
    return if (text.findFold(body[from..], needle)) |at| from + at else null;
}

/// * and ?, any case.
pub fn like(name: []const u8, pattern: []const u8) bool {
    var n: usize = 0;
    var p: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = n;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))) {
            p += 1;
            n += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

const Out = struct {
    buf: []u8,
    len: usize = 0,
    over: bool = false,

    fn fits(self: *const Out, n: usize) bool {
        return n + 400 <= self.buf.len - self.len;
    }
    fn put(self: *Out, data: []const u8) void {
        if (data.len > self.buf.len - self.len) {
            self.over = true;
            return;
        }
        @memcpy(self.buf[self.len..][0..data.len], data);
        self.len += data.len;
    }
    fn print(self: *Out, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch {
            self.over = true;
            return;
        };
        self.len += t.len;
    }
    fn done(self: *const Out) Error![]const u8 {
        return if (self.over) error.Full else self.buf[0..self.len];
    }
};
