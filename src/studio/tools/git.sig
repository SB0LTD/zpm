//! Status, differences, history, staging and commits of a local repository,
//! through the installed git.
//!
//! A repository is somebody else's data, and git can be told by it to start
//! programs: hooks, monitors, filters, diff and merge drivers, signing. None
//! is started: those switches are overridden on every call, and a repository
//! whose own configuration names a program is refused with the reason. The
//! user's own configuration is used as usual. No network is reached.
//!
//! Paths reach git as plain names, never as options or patterns.
const std = @import("std");
const services = @import("studio_services");
const child_mod = @import("child.sig");
const paths = @import("paths.sig");
const risk = @import("risk.sig");
const sys = services.sys;
const text = services.text;

pub const Error = paths.Error || error{
    NoGit,
    NotARepository,
    /// See `Git.setting`.
    StartsPrograms,
    NotTrusted,
    NoIdentity,
    NothingToCommit,
    Locked,
    Timeout,
    Cancelled,
    TooBig,
    Failed,
    BadArguments,
};

pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.NoGit => "Git is not installed.",
        error.NotARepository => "This folder is not a git repository.",
        error.StartsPrograms => "This repository's own settings would start programs, so it is not opened.",
        error.NotTrusted => "Git does not trust this folder: it belongs to another user.",
        error.NoIdentity => "Git does not know your name and e-mail. Set them for this repository.",
        error.NothingToCommit => "There is nothing to commit in the chosen files.",
        error.Locked => "Another git program is working in this repository.",
        error.Timeout => "Git took too long.",
        error.TooBig => "Git's answer is too big.",
        error.Failed => "Git reported an error.",
        else => paths.explain(err),
    };
}

pub const Options = struct {
    timeout_ms: u32 = 60_000,
    cancel: ?*const services.net_socket.Cancel = null,
};

pub const Change = struct {
    path: []const u8,
    /// The old name of a renamed file.
    from: []const u8 = "",
    /// As git's letters: M, A, D, R, C, U, '.' for none, '?' not tracked.
    staged: u8,
    unstaged: u8,
    /// Looks like a place for keys: not chosen by default.
    secret: bool,
    /// Above 50 MB: not chosen by default.
    large: bool,

    pub fn chosen(self: *const Change) bool {
        return !self.secret and !self.large and self.staged != 'U' and self.unstaged != 'U';
    }
};
pub const Status = struct {
    branch: []const u8 = "",
    ahead: u32 = 0,
    behind: u32 = 0,
    changes: []const Change = &.{},
    /// There were more changes than fit.
    complete: bool = true,
};
pub const Commit = struct { id: []const u8, author: []const u8, at: i64, parents: []const u8, subject: []const u8 };

pub const max_changes = 5000;
const max_file: u64 = 50 << 20;

/// About 5.5 MB, one call at a time: static storage. Results point into it
/// and are good until the next call.
pub const Git = struct {
    program: [sys.path_max]u8 = undefined,
    program_len: usize = 0,
    root: [sys.path_max]u8 = undefined,
    root_len: usize = 0,
    /// Tests: leave the user's and the system's git settings out.
    isolated: bool = false,
    child: child_mod.Child = .{},
    out: [4 << 20]u8 = undefined,
    out_len: usize = 0,
    err: [4096]u8 = undefined,
    err_len: usize = 0,
    changes: [max_changes]Change = undefined,
    commits: [500]Commit = undefined,
    input: [256 << 10]u8 = undefined,
    setting_buf: [200]u8 = undefined,
    /// The configuration entry that made a repository refused.
    setting: []const u8 = "",

    /// Look in the places where Git for Windows installs itself; a git.exe
    /// in a project folder or on the PATH is never taken.
    pub fn find(self: *Git) Error!void {
        inline for (.{ .{ "ProgramFiles", "\\Git\\cmd\\git.exe" }, .{ "ProgramW6432", "\\Git\\cmd\\git.exe" }, .{ "ProgramFiles(x86)", "\\Git\\cmd\\git.exe" }, .{ "LOCALAPPDATA", "\\Programs\\Git\\cmd\\git.exe" } }) |place| {
            var base: [400]u8 = undefined;
            if (sys.env(place[0], &base)) |b| {
                const p = std.fmt.bufPrint(&self.program, "{s}" ++ place[1], .{b}) catch return error.PathTooLong;
                if (sys.exists(p)) {
                    self.program_len = p.len;
                    return;
                }
            }
        }
        return error.NoGit;
    }

    /// `folder`: a real path the user shared. It must be the top of the
    /// repository; one further up is not used.
    pub fn open(self: *Git, folder: []const u8, opts: Options) Error!void {
        if (self.program_len == 0) try self.find();
        self.root_len = 0;
        if (folder.len > self.root.len) return error.PathTooLong;
        @memcpy(self.root[0..folder.len], folder);
        self.root_len = folder.len;
        errdefer self.root_len = 0;
        var dot: [sys.path_max]u8 = undefined;
        const st = sys.stat(sys.join(&dot, folder, ".git") catch return error.PathTooLong) catch return error.NotARepository;
        if (st.reparse) return error.Link;
        try self.checkConfig(opts);
    }

    /// Reading the settings starts nothing.
    fn checkConfig(self: *Git, opts: Options) Error!void {
        try self.run(&.{ "config", "--list", "--show-scope", "--includes", "-z" }, "", opts);
        var it = std.mem.splitScalar(u8, self.out[0..self.out_len], 0);
        while (it.next()) |scope| {
            const entry = it.next() orelse break;
            if (!std.mem.eql(u8, scope, "local") and !std.mem.eql(u8, scope, "worktree")) continue;
            const end = std.mem.findScalar(u8, entry, '\n') orelse entry.len;
            if (!startsProgram(entry[0..end], if (end < entry.len) entry[end + 1 ..] else "")) continue;
            const n = @min(end, self.setting_buf.len);
            @memcpy(self.setting_buf[0..n], entry[0..n]);
            self.setting = self.setting_buf[0..n];
            return error.StartsPrograms;
        }
    }

    pub fn status(self: *Git, opts: Options) Error!Status {
        try self.checkConfig(opts);
        try self.run(&.{ "--no-optional-locks", "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--ignore-submodules=dirty" }, "", opts);
        var s: Status = .{};
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, self.out[0..self.out_len], 0);
        while (it.next()) |line| {
            if (line.len < 2) continue;
            if (std.mem.cutPrefix(u8, line, "# branch.head ")) |b| s.branch = b;
            if (std.mem.cutPrefix(u8, line, "# branch.ab ")) |ab| {
                var parts = std.mem.tokenizeAny(u8, ab, " +-");
                s.ahead = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
                s.behind = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
            }
            // Fields before the path, by kind of line.
            const skip: usize = switch (line[0]) {
                '1' => 8,
                '2' => 9,
                'u' => 10,
                '?' => 1,
                else => continue,
            };
            var path = line;
            for (0..skip) |_| path = path[(std.mem.findScalar(u8, path, ' ') orelse return error.Failed) + 1 ..];
            const from = if (line[0] == '2') it.next() orelse "" else "";
            if (n == max_changes) {
                s.complete = false;
                break;
            }
            var full: [sys.path_max]u8 = undefined;
            const p = self.absolute(path, &full);
            self.changes[n] = .{
                .path = path,
                .from = from,
                .staged = if (line[0] == '?') '?' else if (line[0] == 'u') 'U' else line[2],
                .unstaged = if (line[0] == '?') '?' else if (line[0] == 'u') 'U' else line[3],
                .secret = p == null or secret(p.?),
                .large = if (p) |f| (if (sys.stat(f)) |st| st.size > max_file else |_| false) else false,
            };
            n += 1;
        }
        s.changes = self.changes[0..n];
        return s;
    }

    /// One file, or all with an empty path. Files git does not track yet
    /// have no difference here.
    pub fn diff(self: *Git, path: []const u8, staged: bool, opts: Options) Error![]const u8 {
        try self.checkConfig(opts);
        if (path.len > 0) try vet(path);
        const args = [_][]const u8{ "--no-optional-locks", "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=dirty", if (staged) "--cached" else "--no-relative", "--", path };
        try self.run(args[0 .. args.len - @intFromBool(path.len == 0)], "", opts);
        return self.out[0..self.out_len];
    }

    pub fn log(self: *Git, skip: usize, count: usize, opts: Options) Error![]const Commit {
        try self.checkConfig(opts);
        var a: [40]u8 = undefined;
        var b: [40]u8 = undefined;
        const max = @min(count, self.commits.len);
        self.run(&.{ "log", "-z", "--no-show-signature", "--no-color", "--no-ext-diff", "--format=%H%x1f%an%x1f%at%x1f%P%x1f%s", std.fmt.bufPrint(&a, "--skip={d}", .{skip}) catch unreachable, std.fmt.bufPrint(&b, "--max-count={d}", .{max}) catch unreachable, "HEAD", "--" }, "", opts) catch |err| {
            // A repository without a commit has no HEAD.
            if (err == error.Failed and std.mem.find(u8, self.err[0..self.err_len], "bad revision 'HEAD'") != null) return &.{};
            return err;
        };
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, self.out[0..self.out_len], 0);
        while (it.next()) |line| {
            var f = std.mem.splitScalar(u8, line, 0x1f);
            if (n == self.commits.len) break;
            self.commits[n] = .{ .id = f.next() orelse continue, .author = f.next() orelse continue, .at = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch 0, .parents = f.next() orelse continue, .subject = f.rest() };
            n += 1;
        }
        return self.commits[0..n];
    }

    /// One commit with its difference, by its full number.
    pub fn show(self: *Git, id: []const u8, opts: Options) Error![]const u8 {
        if (id.len != 40 and id.len != 64) return error.BadArguments;
        for (id) |c| if (!std.ascii.isHex(c)) return error.BadArguments;
        try self.checkConfig(opts);
        try self.run(&.{ "show", "--no-show-signature", "--no-ext-diff", "--no-textconv", "--no-color", "--format=medium", id, "--" }, "", opts);
        return self.out[0..self.out_len];
    }

    pub fn stage(self: *Git, list: []const []const u8, opts: Options) Error!void {
        try self.checkConfig(opts);
        try self.run(&.{ "add", "--all", "--pathspec-from-file=-", "--pathspec-file-nul" }, try self.names(list), opts);
    }
    pub fn unstage(self: *Git, list: []const []const u8, opts: Options) Error!void {
        try self.checkConfig(opts);
        try self.run(&.{ "reset", "--quiet", "--pathspec-from-file=-", "--pathspec-file-nul" }, try self.names(list), opts);
    }

    pub const Identity = struct { name: []const u8, email: []const u8 };

    /// Commit these files as they are now, and nothing else that may be
    /// staged. Returns the new commit's number.
    pub fn commit(self: *Git, message: []const u8, list: []const []const u8, who: ?Identity, opts: Options) Error![]const u8 {
        if (std.mem.trim(u8, message, " \t\r\n").len == 0 or message.len > 24_000 or std.mem.findScalar(u8, message, 0) != null) return error.BadArguments;
        try self.stage(list, opts);
        const input = try self.names(list);
        var m: [24_100]u8 = undefined;
        var a: [300]u8 = undefined;
        var b: [300]u8 = undefined;
        var args: [16][]const u8 = undefined;
        var n: usize = 0;
        if (who) |w| {
            for (w.name) |c| if (c < 0x20) return error.BadArguments;
            for (w.email) |c| if (c < 0x20) return error.BadArguments;
            args[0] = "-c";
            args[1] = std.fmt.bufPrint(&a, "user.name={s}", .{w.name}) catch return error.BadArguments;
            args[2] = "-c";
            args[3] = std.fmt.bufPrint(&b, "user.email={s}", .{w.email}) catch return error.BadArguments;
            n = 4;
        }
        for ([_][]const u8{ "commit", "--quiet", "--no-verify", "--no-gpg-sign", "--cleanup=whitespace", "--no-status", "--only", "--pathspec-from-file=-", "--pathspec-file-nul", std.fmt.bufPrint(&m, "--message={s}", .{message}) catch return error.BadArguments }) |arg| {
            args[n] = arg;
            n += 1;
        }
        try self.run(args[0..n], input, opts);
        try self.run(&.{ "rev-parse", "--verify", "HEAD" }, "", opts);
        return std.mem.trim(u8, self.out[0..self.out_len], "\r\n");
    }

    /// What git last said about an error, for the user.
    pub fn trouble(self: *const Git) []const u8 {
        return std.mem.trim(u8, text.utf8Prefix(self.err[0..self.err_len], 600), " \r\n");
    }

    fn names(self: *Git, list: []const []const u8) Error![]const u8 {
        if (list.len == 0) return error.BadArguments;
        var n: usize = 0;
        for (list) |path| {
            try vet(path);
            if (n + path.len + 1 > self.input.len) return error.TooBig;
            @memcpy(self.input[n..][0..path.len], path);
            self.input[n + path.len] = 0;
            n += path.len + 1;
        }
        return self.input[0..n];
    }

    fn absolute(self: *const Git, path: []const u8, out: *[sys.path_max]u8) ?[]const u8 {
        const p = std.fmt.bufPrint(out, "{s}\\{s}", .{ self.root[0..self.root_len], path }) catch return null;
        std.mem.replaceScalar(u8, p, '/', '\\');
        return p;
    }

    fn run(self: *Git, args: []const []const u8, input: []const u8, opts: Options) Error!void {
        if (self.root_len == 0) return error.NotARepository;
        const root = self.root[0..self.root_len];
        var all: [64][]const u8 = undefined;
        var n: usize = 0;
        for ([_][]const u8{
            "--literal-pathspecs", "--no-pager",
            "-c",                  "core.hooksPath=NUL",
            "-c",                  "core.fsmonitor=false",
            "-c",                  "core.untrackedCache=false",
            "-c",                  "core.quotePath=false",
            "-c",                  "protocol.allow=never",
            "-c",                  "gc.auto=0",
            "-c",                  "maintenance.auto=false",
            "-c",                  "submodule.recurse=false",
            "-c",                  "credential.interactive=false",
        }) |a| {
            all[n] = a;
            n += 1;
        }
        for (args) |a| {
            all[n] = a;
            n += 1;
        }
        var base: child_mod.Base = .{};
        var vars: [40]child_mod.Var = undefined;
        var v = base.fill(&vars);
        var home: [400]u8 = undefined;
        var programs: [400]u8 = undefined;
        for ([_]child_mod.Var{
            // Looking for a repository ends at the folder itself.
            .{ .name = "GIT_CEILING_DIRECTORIES", .value = sys.dirName(root) },
            .{ .name = "GIT_TERMINAL_PROMPT", .value = "0" },
            .{ .name = "GIT_NO_LAZY_FETCH", .value = "1" },
            .{ .name = "GIT_EDITOR", .value = ":" },
            .{ .name = "GIT_PAGER", .value = "cat" },
            .{ .name = "GCM_INTERACTIVE", .value = "never" },
            .{ .name = "LC_ALL", .value = "C.UTF-8" },
        }) |e| {
            vars[v] = e;
            v += 1;
        }
        if (self.isolated) {
            vars[v] = .{ .name = "GIT_CONFIG_GLOBAL", .value = "NUL" };
            vars[v + 1] = .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" };
            v += 2;
        } else if (sys.env("USERPROFILE", &home)) |h| {
            vars[v] = .{ .name = "USERPROFILE", .value = h };
            vars[v + 1] = .{ .name = "HOME", .value = h };
            v += 2;
        }
        if (sys.env("ProgramData", &programs)) |p| {
            vars[v] = .{ .name = "ProgramData", .value = p };
            v += 1;
        }
        self.out_len = 0;
        self.err_len = 0;
        self.child.start(.{ .program = self.program[0..self.program_len], .args = all[0..n], .directory = root, .environment = vars[0..v], .limits = .{ .memory = 2 << 30, .processes = 32 } }) catch |err| return switch (err) {
            error.NotFound => error.NoGit,
            error.CommandTooLong, error.EnvironmentTooLong => error.TooBig,
            else => error.Failed,
        };
        // Nothing it started outlives this.
        defer self.child.close();
        const until = sys.monotonicMs() + opts.timeout_ms;
        var sent: usize = 0;
        if (input.len == 0) self.child.closeInput();
        var open_out = true;
        var open_err = true;
        while (open_out or open_err) {
            var moved: usize = 0;
            if (sent < input.len) {
                const k = self.child.write(input[sent..]) catch input.len - sent;
                sent += k;
                moved += k;
                if (sent == input.len) self.child.closeInput();
            }
            if (open_out) {
                if (self.out_len == self.out.len) return error.TooBig;
                if (self.child.read(.output, self.out[self.out_len..])) |k| {
                    self.out_len += k;
                    moved += k;
                } else |_| open_out = false;
            }
            if (open_err) {
                var rest: [1024]u8 = undefined;
                const full = self.err_len == self.err.len;
                if (self.child.read(.errors, if (full) &rest else self.err[self.err_len..])) |k| {
                    if (!full) self.err_len += k;
                    moved += k;
                } else |_| open_err = false;
            }
            if (opts.cancel) |c| if (c.requested()) return error.Cancelled;
            if (sys.monotonicMs() >= until) return error.Timeout;
            if (moved == 0) child_mod.sleepMs(1);
        }
        if (!self.child.waitExit(5000)) return error.Timeout;
        if (self.child.exitCode() == 0) return;
        const said = self.err[0..self.err_len];
        const table = [_]struct { []const u8, Error }{
            .{ "dubious ownership", error.NotTrusted },
            .{ "not a git repository", error.NotARepository },
            .{ "Please tell me who you are", error.NoIdentity },
            .{ "unable to auto-detect email", error.NoIdentity },
            .{ "empty ident name", error.NoIdentity },
            .{ ".lock': File exists", error.Locked },
        };
        for (table) |t| if (std.mem.find(u8, said, t[0]) != null) return t[1];
        if (self.child.exitCode() == 1) for (args) |a| if (std.mem.eql(u8, a, "commit") and said.len == 0) return error.NothingToCommit;
        return error.Failed;
    }
};

/// A path as `status` gives it: below the repository, no part special, and
/// nothing in git's own folder.
fn vet(path: []const u8) Error!void {
    if (path.len == 0 or path.len > 900) return error.BadName;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (!paths.validName(part)) return error.BadName;
        if (text.eqlFold(part, ".git") or text.eqlFold(part, "git~1")) return error.Protected;
    }
}

fn secret(path: []const u8) bool {
    if (risk.ofPath(path) != .none) return true;
    const name = sys.baseName(path);
    for ([_][]const u8{ "secret", "password", "credential", "private_key", "apikey", "api_key" }) |w| if (text.findFold(name, w) != null) return true;
    for ([_][]const u8{ ".pem", ".key", ".jks", ".keystore", ".der" }) |e| if (name.len > e.len and text.eqlFold(name[name.len - e.len ..], e)) return true;
    return false;
}

/// Settings of a repository that make git start something, look elsewhere,
/// or read more settings. Section names and the last part are lower case in
/// git's list.
fn startsProgram(key: []const u8, value: []const u8) bool {
    const eql = std.mem.eql;
    const first = key[0 .. std.mem.findScalar(u8, key, '.') orelse key.len];
    const last = key[if (std.mem.findScalarLast(u8, key, '.')) |d| d + 1 else 0..];
    const is = struct {
        fn f(word: []const u8, comptime list: []const []const u8) bool {
            for (list) |l| if (eql(u8, word, l)) return true;
            return false;
        }
    }.f;
    if (eql(u8, key, "core.fsmonitor")) return !is(value, &.{ "", "true", "false", "0", "1", "yes", "no", "on", "off" });
    if (eql(u8, first, "core")) return is(last, &.{ "hookspath", "sshcommand", "editor", "pager", "askpass", "gitproxy", "alternaterefscommand", "worktree", "attributesfile" });
    if (is(first, &.{ "filter", "include", "includeif", "gpg", "credential", "pager", "sequence", "interactive", "man", "browser", "difftool", "mergetool", "hook", "trace2" })) return true;
    if (eql(u8, first, "diff") or eql(u8, first, "merge")) return is(last, &.{ "external", "command", "textconv", "driver", "tool" });
    if (eql(u8, first, "remote")) return is(last, &.{ "uploadpack", "receivepack", "vcs" });
    if (eql(u8, first, "trailer")) return is(last, &.{ "command", "cmd" });
    return is(key, &.{ "uploadpack.packobjectshook", "ssh.variant" });
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const support = @import("test_support.sig");
var git: Git = .{ .isolated = true };
const quick: Options = .{ .timeout_ms = 30_000 };
const me: Git.Identity = .{ .name = "Test Person", .email = "test@example.invalid" };

fn begin(temp: *support.Temp) !void {
    git.find() catch return error.SkipZigTest;
    try temp.init();
    try temp.folder("repo");
    var buf: [sys.path_max]u8 = undefined;
    const p = temp.sub(&buf, "repo");
    @memcpy(git.root[0..p.len], p);
    git.root_len = p.len;
    try git.run(&.{ "init", "--quiet", "--initial-branch=main", "--template=" }, "", quick);
    try git.open(p, quick);
}

test "git: status, stage, commit, log, diff" {
    var temp: support.Temp = .{};
    try begin(&temp);
    defer temp.deinit();
    try testing.expectEqual(@as(usize, 0), (try git.log(0, 10, quick)).len);
    try temp.write("repo\\a.txt", "one\n");
    try temp.write("repo\\sub\\\u{5d0} b.txt", "two\n");
    try temp.write("repo\\.env", "KEY=1\n");
    try temp.write("repo\\-c", "not an option\n");
    var s = try git.status(quick);
    try testing.expectEqualStrings("main", s.branch);
    try testing.expectEqual(@as(usize, 4), s.changes.len);
    for (s.changes) |c| try testing.expectEqual(!std.mem.eql(u8, c.path, ".env"), c.chosen());
    try testing.expectError(error.NoIdentity, git.commit("x", &.{"a.txt"}, null, quick));
    const id = try git.commit("First: \"quoted\" & %PATH%\n\nBody", &.{ "a.txt", "sub/\u{5d0} b.txt", "-c" }, me, quick);
    try testing.expectEqual(@as(usize, 40), id.len);
    s = try git.status(quick);
    try testing.expect(s.changes.len == 1 and std.mem.eql(u8, s.changes[0].path, ".env"));
    const log = try git.log(0, 10, quick);
    try testing.expectEqualStrings("First: \"quoted\" & %PATH%", log[0].subject);
    try testing.expectEqualStrings("Test Person", log[0].author);

    try temp.write("repo\\a.txt", "one\nmore\n");
    try testing.expect(std.mem.endsWith(u8, try git.diff("a.txt", false, quick), " one\n+more\n"));
    try git.stage(&.{"a.txt"}, quick);
    try testing.expect((try git.diff("a.txt", false, quick)).len == 0 and (try git.diff("", true, quick)).len > 0);
    try git.unstage(&.{"a.txt"}, quick);
    try testing.expect((try git.diff("", true, quick)).len == 0);
    // Something staged earlier stays out of a commit of other files.
    try git.stage(&.{".env"}, quick);
    _ = try git.commit("Second", &.{"a.txt"}, me, quick);
    s = try git.status(quick);
    try testing.expect(s.changes.len == 1 and s.changes[0].staged == 'A');
    try testing.expectError(error.NothingToCommit, git.commit("Again", &.{"a.txt"}, me, quick));
    var number: [40]u8 = undefined;
    @memcpy(&number, (try git.log(0, 1, quick))[0].id);
    try testing.expect(std.mem.find(u8, try git.show(&number, quick), "+more") != null);
    try testing.expectError(error.BadArguments, git.show("--output=C:\\x", quick));
}

test "git: names that are options, patterns or elsewhere" {
    var temp: support.Temp = .{};
    try begin(&temp);
    defer temp.deinit();
    try temp.write("repo\\a.txt", "one\n");
    try temp.write("outside.txt", "x\n");
    for ([_][]const u8{ "../outside.txt", ".git/config", ".GIT/hooks/x", "a.txt\x00b", "", "/a.txt", "C:/x", "a\\b", "x/../a.txt" }) |p| {
        try testing.expect(std.meta.isError(git.stage(&.{p}, quick)));
        if (p.len > 0) try testing.expect(std.meta.isError(git.diff(p, false, quick)));
    }
    // No pattern: there is no file called ":(glob)*".
    try testing.expect(std.meta.isError(git.stage(&.{"[a].txt"}, quick)));
    try testing.expect((try git.status(quick)).changes[0].staged == '?');
    var buf: [sys.path_max]u8 = undefined;
    try temp.folder("repo\\inner");
    try testing.expectError(error.NotARepository, git.open(temp.sub(&buf, "repo\\inner"), quick));
}

test "git: a repository cannot start programs" {
    var temp: support.Temp = .{};
    try begin(&temp);
    defer temp.deinit();
    var out: [64 << 10]u8 = undefined;
    var config: [8 << 10]u8 = undefined;
    const plain = try temp.read("repo\\.git\\config", &config);
    // Hooks lie in wait but are not run.
    for ([_][]const u8{ "pre-commit", "commit-msg", "post-commit", "prepare-commit-msg", "post-index-change", "reference-transaction" }) |hook| {
        var name: [100]u8 = undefined;
        try temp.write(try std.fmt.bufPrint(&name, "repo\\.git\\hooks\\{s}", .{hook}), "#!/bin/sh\necho ran >> \"$(git rev-parse --show-toplevel)/ran.txt\"\n");
    }
    try temp.write("repo\\a.txt", "one\n");
    _ = try git.commit("With hooks", &.{"a.txt"}, me, quick);
    _ = try git.status(quick);
    try testing.expect(!sys.exists(temp.sub(&config, "repo\\ran.txt")));
    // They would run if they were let: the check above means something.
    try temp.write("repo\\a.txt", "two\n");
    try git.run(&.{ "-c", "core.hooksPath=.git/hooks", "-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "--quiet", "--all", "--message=x" }, "", quick);
    try testing.expect(sys.exists(temp.sub(&config, "repo\\ran.txt")));
    const again = try temp.read("repo\\.git\\config", &config);
    try testing.expect(again.len == plain.len);
    const bad = [_][]const u8{
        "[core]\n\tfsmonitor = echo ran > ran.txt\n",             "[filter \"x\"]\n\tclean = echo ran\n",
        "[diff \"x\"]\n\ttextconv = echo ran\n",                  "[include]\n\tpath = ../../elsewhere\n",
        "[core]\n\thooksPath = ../evil\n",                        "[core]\n\tworktree = C:/Windows\n",
        "[includeIf \"gitdir:**\"]\n\tpath = x\n",                "[merge \"x\"]\n\tdriver = echo ran\n",
        "[credential \"https://a\"]\n\thelper = \"!echo ran\"\n", "[gpg]\n\tprogram = echo\n",
        "[CORE]\n\tSshCommand = echo ran\n",
    };
    for (bad) |b| {
        errdefer std.debug.print("{s}\n", .{b});
        try temp.write("repo\\.git\\config", try std.fmt.bufPrint(&out, "{s}{s}", .{ again, b }));
        try testing.expectError(error.StartsPrograms, git.status(quick));
        try testing.expectError(error.StartsPrograms, git.commit("x", &.{"a.txt"}, me, quick));
        try testing.expect(git.setting.len > 0);
    }
    try temp.write("repo\\.git\\config", again);
    _ = try git.status(quick);
}
