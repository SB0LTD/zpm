//! All files below a shared folder, one after the other, for the search in
//! files and the search for names. The order is the folder's own, so the
//! same question goes the same way each time; two kinds of folder come last
//! because the time may end before all is seen: those right below the start
//! that begin with a dot, and copies (worktrees) of a repository that was
//! seen already.
//!
//! Everything is opened below an open folder with links refused (paths.sig).
//! Links, .git and places for keys are left out and counted, and so is what
//! a .gitignore names and what programs fill, unless it is asked for. A
//! folder that is named itself is always looked into.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const paths = @import("paths.sig");
const risk = @import("risk.sig");
const ignore = @import("ignore.sig");
const files = @import("files.sig");
const sys = services.sys;
const text = services.text;
const Handle = paths.Handle;
const Files = files.Files;
const Error = files.Error;
const Out = files.Out;

extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetFileInformationByHandleEx(Handle, u32, *anyopaque, u32) callconv(.winapi) c_int;

/// Reads an open folder by its handle.
pub const Folder = if (builtin.os.tag == .macos) @import("walk_mac.sig").Folder else struct {
    handle: Handle,
    buf: [16 << 10]u8 align(8) = undefined,
    at: ?usize = null,
    started: bool = false,
    name: [1024]u8 = undefined,

    pub const Entry = struct { name: []const u8, folder: bool, link: bool, size: u64, written: i64 };

    pub fn next(self: *@This()) Error!?Entry {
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

/// Why not everything was looked at.
pub const Why = enum {
    time,
    files,
    results,
    stopped,

    fn words(self: Why) []const u8 {
        return switch (self) {
            .time => "the time limit",
            .files => "the limit of files",
            .results => "there are more results than are shown",
            .stopped => "stopped by the user",
        };
    }
};

/// What was left out so far.
pub const Counts = struct {
    /// Links, .git, places for keys, not readable.
    skipped: usize = 0,
    /// By a .gitignore, or built by programs.
    ignored: usize = 0,
    /// Over the limit of size.
    big: usize = 0,
};
/// Where a walk is. A search on several threads is behind its walk, and
/// tells how far it got itself.
pub const Point = struct {
    counts: Counts = .{},
    /// Of the notes: how many there were, and which put off folder it is in.
    notes: usize = 0,
    turn: ?usize = null,
};

const no_repo = std.math.maxInt(u16);
/// Repositories are looked for this deep; `.claude\worktrees\x` in one that
/// is right below the start is five.
const repo_depth = 6;

/// About 480 KB, on a Mac 1.7 MB: static storage. It uses the rules and the path buffers of
/// `files`, so there is one walk at a time.
pub const Walk = struct {
    files: *Files,
    /// The shared folder, open until `end`.
    root: Handle,
    stack: [24]struct { dir: Folder, len: usize },
    depth: usize,
    /// Lengths of the shared folder's path and of the start's.
    share: usize,
    base: usize,
    len: usize,
    until: u64,
    limits: files.SearchLimits,
    all: bool,
    /// Only what is right in the start, its folders too.
    flat: bool,
    seen: usize,
    counts: Counts,
    why: ?Why,

    /// Folders to say something about: repositories, and those put off.
    notes: [600]Note,
    notes_n: usize,
    names: [64 << 10]u8,
    names_len: usize,
    repos: [200]struct { key: u64, n: u32 },
    repos_n: usize,
    /// The one that is walked now.
    turn: ?usize,

    /// The path below the start is `len` bytes at `at` of `names`.
    const Note = struct { repo: u16, dot: bool, late: bool, done: bool, at: u32, len: u16 };

    /// After an error there is nothing to `end`.
    pub fn start(self: *Walk, f: *Files, chat: u64, path: []const u8, all: bool, limits: files.SearchLimits) Error!void {
        self.notes_n = 0;
        self.names_len = 0;
        self.repos_n = 0;
        self.flat = false;
        try self.open(f, chat, path, all, limits);
        _ = self.meet(self.stack[0].dir.handle, self.base);
    }
    fn open(self: *Walk, f: *Files, chat: u64, path: []const u8, all: bool, limits: files.SearchLimits) Error!void {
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
        self.counts = .{};
        self.why = null;
        self.turn = null;
        f.rules.missed = false;
        self.root = try paths.Shares.openShare(place);
        errdefer paths.close(self.root);
        self.begin(try f.shares.open(place, .folder), base.len);
    }
    /// Go into an open folder as the first one; its path is the first `len`
    /// bytes of `real`.
    fn begin(self: *Walk, h: Handle, len: usize) void {
        const f = self.files;
        const missed = f.rules.missed;
        f.rules.reset();
        f.rules.missed = missed;
        self.stack[0] = .{ .dir = .{ .handle = h }, .len = len };
        self.depth = 1;
        if (self.all) return;
        // The rules of the folders above, from the shared one down.
        const rest = f.real[@min(self.share + 1, len)..len];
        var at: usize = 0;
        while (at < rest.len) {
            self.readRules(self.root, rest[0..at], if (at == 0) 0 else at + 1);
            at = std.mem.findScalarPos(u8, rest, at + 1, paths.sep) orelse rest.len;
        }
        self.readRules(h, "", len - self.share);
    }
    pub fn end(self: *Walk) void {
        for (self.stack[0..self.depth]) |*s| paths.close(s.dir.handle);
        self.depth = 0;
        paths.close(self.root);
    }
    /// `at`: where paths in this folder begin, below the shared one.
    fn readRules(self: *Walk, root: Handle, below_root: []const u8, at: usize) void {
        const rules = &self.files.rules;
        var name: [sys.path_max]u8 = undefined;
        const p = std.fmt.bufPrint(&name, "{s}{s}.gitignore", .{ below_root, if (below_root.len == 0) "" else paths.sep_text }) catch return rules.enter(at, 0);
        const h = paths.openBelow(root, p, .file, .existing) catch return rules.enter(at, 0);
        defer paths.close(h);
        const body = files.loadInto(h, rules.room()) catch {
            rules.missed = true;
            return rules.enter(at, 0);
        };
        rules.enter(at, body.len);
    }
    /// The last file's path below the start.
    pub fn below(self: *const Walk) []const u8 {
        return self.files.real[@min(self.base + 1, self.len)..self.len];
    }
    /// The same below the shared folder, to open it from `root`.
    pub fn belowRoot(self: *const Walk) []const u8 {
        return self.files.real[@min(self.share + 1, self.len)..self.len];
    }
    pub fn point(self: *const Walk) Point {
        return .{ .counts = self.counts, .notes = self.notes_n, .turn = self.turn };
    }
    /// One more file is looked at; false at the limit.
    pub fn counted(self: *Walk) bool {
        if (self.seen == self.limits.files) {
            self.why = .files;
            return false;
        }
        self.seen += 1;
        return true;
    }

    pub fn next(self: *Walk) Error!?Folder.Entry {
        const f = self.files;
        while (true) {
            if (self.depth == 0) {
                if (self.flat or !self.nextLate()) return null;
            }
            const top = &self.stack[self.depth - 1];
            const got: ?Folder.Entry = top.dir.next() catch |err| lost: {
                // One folder that can not be read does not end the walk.
                if (self.depth == 1 and self.turn == null) return err;
                self.counts.skipped += 1;
                break :lost null;
            };
            const e = got orelse {
                paths.close(top.dir.handle);
                self.depth -= 1;
                if (!self.all) f.rules.leave();
                continue;
            };
            if (f.cancel) |c| if (c.requested()) {
                self.why = .stopped;
                return null;
            };
            if (sys.monotonicMs() > self.until) {
                self.why = .time;
                return null;
            }
            const len = top.len + 1 + e.name.len;
            if (len > f.real.len) {
                self.counts.skipped += 1;
                continue;
            }
            f.real[top.len] = paths.sep;
            @memcpy(f.real[top.len + 1 .. len], e.name);
            const full = f.real[0..len];
            if (e.link or text.eqlFold(e.name, ".git") or risk.ofPath(full) != .none or std.meta.isError(f.shares.notGuarded(full))) {
                self.counts.skipped += 1;
                continue;
            }
            if (!self.all and ((e.folder and ignore.isBuilt(e.name)) or f.rules.ignored(full[self.share + 1 ..], e.folder))) {
                self.counts.ignored += 1;
                continue;
            }
            if (!e.folder or self.flat) {
                self.len = len;
                return e;
            }
            if (self.depth == self.stack.len) {
                self.counts.skipped += 1;
                continue;
            }
            if (self.depth == 1 and self.turn == null and e.name[0] == '.' and self.note(no_repo, true, true, len)) continue;
            const h = paths.openBelow(top.dir.handle, e.name, .folder, .existing) catch {
                self.counts.skipped += 1;
                continue;
            };
            if (self.depth <= repo_depth and self.meet(h, len)) {
                paths.close(h);
                continue;
            }
            self.stack[self.depth] = .{ .dir = .{ .handle = h }, .len = len };
            self.depth += 1;
            if (!self.all) self.readRules(h, "", len - self.share);
        }
    }

    // ── Last ──

    /// Note a folder; false when there is no more room.
    fn note(self: *Walk, repo: u16, dot: bool, late: bool, len: usize) bool {
        const name = self.files.real[@min(self.base + 1, len)..len];
        if (self.notes_n == self.notes.len or name.len > self.names.len - self.names_len) return false;
        @memcpy(self.names[self.names_len..][0..name.len], name);
        self.notes[self.notes_n] = .{ .repo = repo, .dot = dot, .late = late, .done = false, .at = @intCast(self.names_len), .len = @intCast(name.len) };
        self.notes_n += 1;
        self.names_len += name.len;
        return true;
    }
    fn nameOf(self: *const Walk, one: Note) []const u8 {
        return self.names[one.at..][0..one.len];
    }
    /// Does a repository or a worktree of one begin in this folder? True
    /// when it is a copy of one seen before and is put off. What .git says
    /// is only compared, never opened or shown.
    fn meet(self: *Walk, h: Handle, len: usize) bool {
        var own = false;
        var key: u64 = 0;
        if (paths.openBelow(h, ".git", .file, .existing)) |g| {
            defer paths.close(g);
            var buf: [1200]u8 = undefined;
            const body = std.mem.trim(u8, files.loadInto(g, &buf) catch return false, " \t\r\n");
            key = keyOf(repositoryOf(body) orelse return false, "");
        } else |err| {
            // There is a folder with this name: the repository itself.
            if (err != error.NotAFile) return false;
            own = true;
            key = keyOf(self.files.real[0..len], "/.git");
        }
        const repo = for (self.repos[0..self.repos_n], 0..) |r, i| {
            if (r.key == key) break i;
        } else new: {
            if (self.repos_n == self.repos.len) return false;
            self.repos[self.repos_n] = .{ .key = key, .n = 0 };
            self.repos_n += 1;
            break :new self.repos_n - 1;
        };
        // While copies are walked nothing is put off any more.
        const last = if (self.turn) |t| !self.notes[t].dot else false;
        const late = !own and !last and self.repos[repo].n > 0;
        if (!self.note(@intCast(repo), false, late, len)) return false;
        self.repos[repo].n += 1;
        return late;
    }
    /// "gitdir: C:/x/.git/worktrees/name" in a worktree: C:/x/.git. A
    /// submodule has another place and is no copy.
    fn repositoryOf(body: []const u8) ?[]const u8 {
        const to = std.mem.cutPrefix(u8, body, "gitdir: ") orelse return null;
        const at = std.mem.findLast(u8, to, "/worktrees/") orelse return null;
        return to[0..at];
    }
    fn keyOf(path: []const u8, tail: []const u8) u64 {
        var h: std.hash.Wyhash = .init(0);
        for ([_][]const u8{ path, tail }) |part| for (part) |c| {
            const one = [1]u8{if (c == '\\') '/' else std.ascii.toLower(c)};
            h.update(&one);
        };
        return h.final();
    }

    /// Go into the next folder that was put off: first those with a dot.
    fn nextLate(self: *Walk) bool {
        const f = self.files;
        for ([_]bool{ true, false }) |dot| {
            for (self.notes[0..self.notes_n], 0..) |*one, i| {
                if (!one.late or one.done or one.dot != dot) continue;
                one.done = true;
                self.turn = i;
                // (the start of the path is still there)
                const len = self.base + 1 + one.len;
                f.real[self.base] = paths.sep;
                @memcpy(f.real[self.base + 1 .. len], self.nameOf(one.*));
                const h = paths.openBelow(self.root, f.real[self.share + 1 .. len], .folder, .existing) catch {
                    self.counts.skipped += 1;
                    continue;
                };
                self.begin(h, len);
                // A copy among those with a dot waits for the others.
                if (dot and self.meet(h, len)) {
                    self.end_();
                    continue;
                }
                return true;
            }
        }
        return false;
    }
    fn end_(self: *Walk) void {
        paths.close(self.stack[0].dir.handle);
        self.depth = 0;
    }

    // ── What is said about it ──

    /// That not everything was looked at, how far it got, what is missing,
    /// and how to ask for less. Comes after `end`; `chat` and `path` are
    /// those of the start, `last` the last file, not in a buffer of `files`.
    pub fn unfinished(self: *Walk, w: *Out, chat: u64, path: []const u8, why: Why, looked: usize, last: []const u8, at: Point) void {
        w.print("[Not complete: {s}. {d} files were looked at", .{ why.words(), looked });
        if (last.len > 0) w.print(", as far as {s}", .{last});
        w.put(".");
        if (why != .stopped) {
            var names: Names = .{ .out = w, .before = " Not looked into yet: ", .most = 12 };
            if (at.turn == null) self.after(&names, chat, path, last, at.notes);
            const dots = if (at.turn) |t| self.notes[t].dot else true;
            for ([_]bool{ true, false }) |dot| for (self.notes[0..at.notes], 0..) |one, i| {
                if (!one.late or one.dot != dot) continue;
                if (at.turn) |t| if ((dot and !dots) or (dot == dots and i <= t)) continue;
                names.add(self.nameOf(one));
            };
            names.end(".");
        }
        w.put(switch (why) {
            .results => " To see the others give a longer text, one folder in path, or file names in name, such as *.md.]\n",
            .time, .files => " To get through give one folder in path.]\n",
            .stopped => "]\n",
        });
    }
    /// The folders right in the start that come after the one `last` is in.
    fn after(self: *Walk, names: *Names, chat: u64, path: []const u8, last: []const u8, notes: usize) void {
        const missed = self.files.rules.missed;
        defer self.files.rules.missed = missed;
        var limits = self.limits;
        limits.ms = 1000;
        self.flat = true;
        self.open(self.files, chat, path, self.all, limits) catch return;
        defer self.end();
        const top = last[0 .. std.mem.findScalar(u8, last, paths.sep) orelse last.len];
        var passed = last.len == 0;
        while (self.next() catch null) |e| {
            if (!passed) {
                passed = std.mem.eql(u8, e.name, top);
                continue;
            }
            if (!e.folder) continue;
            const known = for (self.notes[0..notes]) |one| {
                if (one.late and std.mem.eql(u8, self.nameOf(one), e.name)) break true;
            } else false;
            if (!known) names.add(e.name);
        }
    }
    /// Folders that hold the same repository. `n`: how many notes count.
    pub fn copies(self: *const Walk, w: *Out, n: usize) void {
        var lines: usize = 0;
        for (0..self.repos_n) |repo| {
            var members: usize = 0;
            for (self.notes[0..n]) |one| members += @intFromBool(one.repo == repo);
            if (members < 2) continue;
            lines += 1;
            if (lines > 5) continue;
            var names: Names = .{ .out = w, .before = "[Copies of one repository: ", .most = 6 };
            for (self.notes[0..n]) |one| if (one.repo == repo) names.add(if (one.len == 0) "the folder itself" else self.nameOf(one));
            names.end("]\n");
        }
        if (lines > 5) w.print("[{d} more repositories have copies here]\n", .{lines - 5});
        if (lines > 0) w.put("[Copies have mostly the same files and are looked into last. Give one of them in path to look only there.]\n");
    }
    /// What was left out on the way.
    pub fn report(self: *const Walk, w: *Out, counts: Counts) void {
        if (counts.skipped > 0) w.print("[{d} files or folders left out: links, .git, places for keys, or not readable]\n", .{counts.skipped});
        if (counts.big > 0) w.print("[{d} files left out: larger than {d} KB]\n", .{ counts.big, self.limits.file_bytes >> 10 });
        if (counts.ignored > 0) w.print("[{d} ignored or built files or folders left out; all looks into them too]\n", .{counts.ignored});
        if (self.files.rules.missed and !self.all) w.put("[A .gitignore has more rules than are followed here]\n");
    }
};

/// "before a, b, c and 4 more"
const Names = struct {
    out: *Out,
    before: []const u8,
    most: usize,
    n: usize = 0,

    fn add(self: *Names, name: []const u8) void {
        self.n += 1;
        if (self.n > self.most) return;
        self.out.put(if (self.n == 1) self.before else ", ");
        self.out.put(name);
    }
    fn end(self: *Names, tail: []const u8) void {
        if (self.n == 0) return;
        if (self.n > self.most) self.out.print(" and {d} more", .{self.n - self.most});
        self.out.put(tail);
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "walk: worktrees of one repository are known by where .git points" {
    try testing.expectEqualStrings("C:/x/.git", Walk.repositoryOf("gitdir: C:/x/.git/worktrees/b").?);
    try testing.expect(Walk.repositoryOf("gitdir: ../.git/modules/b") == null);
    try testing.expect(Walk.repositoryOf("ref: refs/heads/main") == null);
    try testing.expectEqual(Walk.keyOf("C:\\X", "/.git"), Walk.keyOf("c:/x/.git", ""));
    try testing.expect(Walk.keyOf("c:/x", "/.git") != Walk.keyOf("c:/y", "/.git"));
}

test "walk: names are listed up to a number" {
    var buf: [1000]u8 = undefined;
    var w: Out = .{ .buf = &buf };
    var names: Names = .{ .out = &w, .before = "In: ", .most = 2 };
    names.end(".");
    for ([_][]const u8{ "a", "b", "c", "d" }) |n| names.add(n);
    names.end(".");
    try testing.expectEqualStrings("In: a, b and 2 more.", try w.done());
}

test {
    if (builtin.os.tag == .macos) _ = @import("walk_mac.sig");
}
