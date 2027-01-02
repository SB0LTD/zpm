//! The file tools: list, read, search, write, edit and undo, only in shared
//! folders (see paths.sig). Changes are prepared first, with a diff to show,
//! and then committed: the commit refuses when the file is no longer the one
//! the diff was made from. Before every change the old file is copied to
//! the app's own undo folder.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const paths = @import("paths.sig");
const json = @import("json.sig");
const Differ = @import("diff.sig").Differ;
const ignore = @import("ignore.sig");
const finder = @import("search.sig");
pub const Regex = @import("regex.sig").Regex;
const sys = services.sys;
const text = services.text;
const Handle = paths.Handle;
const Sha256 = std.crypto.hash.sha2.Sha256;
const mac = builtin.os.tag == .macos;
const m = if (mac) @import("files_mac.sig") else struct {};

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

pub const SearchLimits = struct {
    /// Lines shown, or names.
    hits: usize = 200,
    /// Of the text with the hits, so that the notes still fit into the
    /// 16,000 that a chat keeps of a result when nothing else is set.
    bytes: usize = 13_000,
    files: usize = 1_000_000,
    /// Larger ones are left out; at most 4 MB.
    file_bytes: usize = 4 << 20,
    ms: u64 = 20_000,
};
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
    /// 0: as many as fit the computer, at most `most_threads` of search.sig.
    /// The answer is the same with any number.
    threads: usize = 0,
};
/// What the last search did, for measuring.
pub const Searched = struct { files: usize = 0, bytes: u64 = 0, ms: u64 = 0, threads: usize = 0, complete: bool = true };
pub const max_around = 10;

/// Working storage of about 71 MB and 20 MB for searching, one call at a
/// time: static storage. A result points into it and is good until the next
/// call.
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
    work: services.big.Big(finder.Work) = .{},
    searched: Searched = .{},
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
        var dir: @import("walk.sig").Folder = .{ .handle = h };
        var n: usize = 0;
        while (try dir.next()) |e| : (n += 1) {
            if (n < offset) continue;
            if (n - offset == 1000 or !w.fits(900)) {
                w.print("[More from offset {d}]\n", .{n});
                return w.done();
            }
            w.put(e.name);
            if (e.link) w.put("  (link, not followed)\n") else if (e.folder) w.put(paths.sep_text ++ "\n") else w.print("  {d} bytes\n", .{e.size});
        }
        if (n == 0) w.put("[The folder is empty]\n");
        return w.done();
    }

    /// Text in files below a folder, hits grouped by file (search.sig). Places
    /// where keys are kept, links and .git are left out and counted; so is
    /// what a .gitignore names.
    pub fn search(self: *Files, chat: u64, path: []const u8, needle: []const u8, pattern: []const u8, match_case: bool, limits: SearchLimits) Error![]const u8 {
        return self.searchWith(chat, path, needle, pattern, .{ .match_case = match_case, .limits = limits });
    }
    pub fn searchWith(self: *Files, chat: u64, path: []const u8, needle: []const u8, pattern: []const u8, how: Search) Error![]const u8 {
        return finder.run(self, chat, path, needle, pattern, how);
    }

    /// Files whose name or path fits a pattern, the newest first.
    pub fn findNames(self: *Files, chat: u64, path: []const u8, pattern: []const u8, all: bool, limits: SearchLimits) Error![]const u8 {
        self.glob.init(pattern) catch return error.BadPattern;
        const walk = &self.work.get().walk;
        const most: usize = @min(limits.hits, self.newest.len);
        if (most == 0) return error.BadArguments;
        try walk.start(self, chat, path, all, limits);
        // (what the walk writes next goes over the name)
        var last: [sys.path_max]u8 = undefined;
        var last_len: usize = 0;
        var n: usize = 0;
        var total: usize = 0;
        while (walk.next() catch |err| {
            walk.end();
            return err;
        }) |e| {
            if (!walk.counted()) break;
            const rest = walk.below();
            @memcpy(last[0..rest.len], rest);
            last_len = rest.len;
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
        const at = walk.point();
        const cut_by = walk.why;
        walk.end();
        var w: Out = .{ .buf = &self.out };
        // First: the end of a long result may be cut off.
        if (cut_by) |why| walk.unfinished(&w, chat, path, why, walk.seen, last[0..last_len], at);
        var shown: usize = 0;
        for (self.order[0..n]) |slot| {
            const one = &self.newest[slot];
            if (!w.fits(one.len + 700) or (shown > 0 and w.len + one.len > limits.bytes)) break;
            w.put(one.name[0..one.len]);
            w.put("\n");
            shown += 1;
        }
        if (total == 0) w.put(if (cut_by == null) "[No file fits]\n" else "[No file fits among those]\n");
        if (total > shown) w.print("[{d} files fit; these are the newest {d}]\n", .{ total, shown });
        walk.report(&w, at.counts);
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
        if (mac) return m.put(self, place, new, before);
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
            try self.takeAway(place, after);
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
            try self.takeAway(place, after);
        } else try self.put(place, old, if (gone) null else after);
        self.drop(id);
        return back;
    }
    /// Delete a file that still holds `after`.
    fn takeAway(self: *Files, place: paths.Place, after: Digest) Error!void {
        if (mac) return m.remove(self, place, after);
        const root = try paths.Shares.openShare(place);
        defer paths.close(root);
        const h = paths.openToDelete(root, place.rest) catch |err| return if (err == error.NotFound) error.Changed else err;
        defer paths.close(h);
        if (!std.mem.eql(u8, &digest(try load(h, self.a.get())), &after)) return error.Changed;
        try deleteHandle(h);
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
        if (mac) {
            n = @intCast(try paths.read(h, out[at..][0..@min(out.len - at, 1 << 20)]));
        } else if (ReadFile(h, out[at..].ptr, @intCast(@min(out.len - at, 1 << 20)), &n, null) == 0) return error.IoFailed;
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

/// Text put together in a buffer. `over`: something did not fit and is not
/// there.
pub const Out = struct {
    buf: []u8,
    len: usize = 0,
    over: bool = false,

    pub fn fits(self: *const Out, n: usize) bool {
        return n + 400 <= self.buf.len - self.len;
    }
    pub fn put(self: *Out, data: []const u8) void {
        if (data.len > self.buf.len - self.len) {
            self.over = true;
            return;
        }
        @memcpy(self.buf[self.len..][0..data.len], data);
        self.len += data.len;
    }
    pub fn print(self: *Out, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch {
            self.over = true;
            return;
        };
        self.len += t.len;
    }
    pub fn done(self: *const Out) Error![]const u8 {
        return if (self.over) error.Full else self.buf[0..self.len];
    }
};

test {
    if (mac) _ = m;
}
