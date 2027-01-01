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
const builtin = @import("builtin");
const services = @import("studio_services");
const child_mod = @import("child.sig");
const paths = @import("paths.sig");
const risk = @import("risk.sig");
const sys = services.sys;
const text = services.text;
const mac = builtin.os.tag == .macos;
/// A file that is always empty, for settings that must lead nowhere.
const nowhere = if (mac) "/dev/null" else "NUL";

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
    /// Changes in the files would be lost by a switch.
    WouldLose,
    /// The other side has commits this one has not.
    Diverged,
    /// Other than what the user was asked about.
    NotAsAsked,
    /// Only https, ssh and folders are used.
    BadRemote,
    NoLogin,
    /// See `Git.setting`.
    OwnNetwork,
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
        error.NotFound => "There is no such commit or branch, or git does not know the file.",
        error.Timeout => "Git took too long.",
        error.TooBig => "Git's answer is too big.",
        error.Failed => "Git reported an error.",
        error.WouldLose => "Changes in your files would be lost. Commit or discard them first.",
        error.Diverged => "Both sides have commits the other has not. Put them together with git yourself; nothing was changed.",
        error.NotAsAsked => "The branch or its remote changed after you were asked. Nothing was sent.",
        error.BadRemote => "Only https, ssh and folder addresses are used for remotes.",
        error.OwnNetwork => "This repository has network settings of its own, which could send your login elsewhere. Use git itself for this one.",
        error.NoLogin => "The remote wants a login. Sign in with git once, then try again.",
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
pub const Branch = struct {
    name: []const u8,
    /// Such as origin/main; empty: only here.
    upstream: []const u8,
    current: bool,
};
/// Where a branch would go. Shown to the user as it is, then given back to
/// `push`, which refuses when anything of it is not so any more.
pub const Target = struct {
    remote: []const u8,
    branch: []const u8,
    /// Without a name or password that stands in it.
    address: []const u8,
    /// The full number of the commit.
    commit: []const u8,
    /// Commits that go along; null: the branch is new there.
    ahead: ?u32,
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
    branch_list: [500]Branch = undefined,
    /// `Target`, and nothing else.
    target_buf: [4096]u8 = undefined,
    input: [256 << 10]u8 = undefined,
    setting_buf: [200]u8 = undefined,
    /// The configuration entry that made a repository refused.
    setting: []const u8 = "",

    /// Look in the places where Git for Windows installs itself; a git.exe
    /// in a project folder or on the PATH is never taken.
    pub fn find(self: *Git) Error!void {
        if (mac) return self.findMac();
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

    /// Apple's first, which only the system can change, then Homebrew's.
    /// /usr/bin/git is not git: it looks for Apple's tools and, when there
    /// are none, opens a window that offers to install them. So the git in
    /// those tools is started itself, and /usr/bin/git never.
    fn findMac(self: *Git) Error!void {
        // What `xcode-select -p` prints is where this link leads.
        var link: [700]u8 = undefined;
        const n = std.c.readlink("/var/db/xcode_select_link", &link, link.len);
        if (n > 0 and n < link.len and link[0] == '/' and try self.take(link[0..@intCast(n)])) return;
        for ([_][]const u8{ "/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools" }) |tools| if (try self.take(tools)) return;
        for ([_][]const u8{ "/opt/homebrew", "/usr/local" }) |place| {
            const p = std.fmt.bufPrint(&self.program, "{s}/bin/git", .{place}) catch return error.PathTooLong;
            if (!sys.exists(p)) continue;
            self.program_len = p.len;
            return;
        }
        return error.NoGit;
    }
    fn take(self: *Git, tools: []const u8) Error!bool {
        const p = std.fmt.bufPrint(&self.program, "{s}/usr/bin/git", .{std.mem.trimEnd(u8, tools, "/")}) catch return error.PathTooLong;
        if (!sys.exists(p)) return false;
        self.program_len = p.len;
        return true;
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

    /// A new, empty repository in `folder`, which has none, and open it.
    /// Nothing of the user's template folder goes into it.
    pub fn create(self: *Git, folder: []const u8, opts: Options) Error!void {
        if (self.program_len == 0) try self.find();
        if (folder.len > self.root.len) return error.PathTooLong;
        var dot: [sys.path_max]u8 = undefined;
        if (sys.exists(sys.join(&dot, folder, ".git") catch return error.PathTooLong)) return error.Exists;
        @memcpy(self.root[0..folder.len], folder);
        self.root_len = folder.len;
        errdefer self.root_len = 0;
        try self.run(&.{ "init", "--quiet", "--initial-branch=main", "--template=" }, "", opts);
        try self.open(folder, opts);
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

    /// The differences between two commits, or from one to the files as they
    /// are now when `to` is empty (`staged`: to what is staged).
    pub fn diffBetween(self: *Git, from: []const u8, to: []const u8, path: []const u8, staged: bool, opts: Options) Error![]const u8 {
        if (path.len > 0) try vet(path);
        if (staged and to.len != 0) return error.BadArguments;
        try self.checkConfig(opts);
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        // Git itself only ever gets the full numbers.
        const first = try self.commitOf(from, &a, opts);
        const second: []const u8 = if (to.len != 0) try self.commitOf(to, &b, opts) else if (staged) "--cached" else "--no-relative";
        // (an option goes before the commit, a second commit after it)
        const args = [_][]const u8{ "--no-optional-locks", "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=dirty", if (to.len != 0) first else second, if (to.len != 0) second else first, "--", path };
        try self.run(args[0 .. args.len - @intFromBool(path.len == 0)], "", opts);
        return self.out[0..self.out_len];
    }

    /// The full number of the commit that a name stands for: a branch, a
    /// tag, a number, HEAD, each with ~2 or ^ behind it. `error.NotFound`:
    /// there is none.
    pub fn commitOf(self: *Git, name: []const u8, out: *[64]u8, opts: Options) Error![]const u8 {
        if (!validCommit(name)) return error.BadName;
        var b: [260]u8 = undefined;
        self.run(&.{ "rev-parse", "--verify", "--quiet", std.fmt.bufPrint(&b, "{s}^{{commit}}", .{name}) catch return error.BadName }, "", opts) catch |err| return if (err == error.Failed) error.NotFound else err;
        const id = self.firstLine();
        if (id.len != 40 and id.len != 64) return error.Failed;
        for (id) |c| if (!std.ascii.isHex(c)) return error.Failed;
        @memcpy(out[0..id.len], id);
        return out[0..id.len];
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

    // ── Branches and remotes ──

    pub fn branches(self: *Git, opts: Options) Error![]const Branch {
        try self.checkConfig(opts);
        try self.run(&.{ "for-each-ref", "--sort=-committerdate", "--count=500", "--format=%(HEAD)%09%(refname:lstrip=2)%09%(upstream:lstrip=2)", "refs/heads/" }, "", opts);
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, self.out[0..self.out_len], '\n');
        while (it.next()) |line| {
            var f = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), '\t');
            const head = f.next() orelse continue;
            const name = f.next() orelse continue;
            if (n == self.branch_list.len) break;
            self.branch_list[n] = .{ .name = name, .upstream = f.rest(), .current = std.mem.eql(u8, head, "*") };
            n += 1;
        }
        return self.branch_list[0..n];
    }

    /// To another branch, or to a new one from here. Changes in the files
    /// come along; where they can not, nothing happens.
    pub fn switchTo(self: *Git, name: []const u8, new: bool, opts: Options) Error!void {
        if (!validBranch(name)) return error.BadName;
        try self.checkConfig(opts);
        const args = [_][]const u8{ "switch", "--quiet", "--no-guess", "--no-recurse-submodules", if (new) "--create" else name, name };
        self.run(args[0 .. args.len - @intFromBool(!new)], "", opts) catch |err| {
            if (std.mem.find(u8, self.trouble(), "would be overwritten") != null) return error.WouldLose;
            return err;
        };
    }

    pub const Went = enum { made, made_and_there, there };
    /// A branch for the work: made when there is none of this name, at
    /// `from` (a commit, or a branch) or here, and switched to when `go`.
    /// Nothing of the files is lost; where that can not be, nothing happens.
    pub fn branchTo(self: *Git, name: []const u8, from: []const u8, go: bool, opts: Options) Error!Went {
        if (!validBranch(name)) return error.BadName;
        try self.checkConfig(opts);
        var b: [260]u8 = undefined;
        const there = if (self.run(&.{ "rev-parse", "--verify", "--quiet", std.fmt.bufPrint(&b, "refs/heads/{s}", .{name}) catch return error.BadName }, "", opts)) true else |err| if (err == error.Failed) false else return err;
        if (there) {
            if (from.len != 0 or !go) return error.Exists;
            try self.switchTo(name, false, opts);
            return .there;
        }
        var id: [64]u8 = undefined;
        const start = if (from.len != 0) try self.commitOf(from, &id, opts) else "";
        if (!go) {
            const args = [_][]const u8{ "branch", "--quiet", "--no-track", name, start };
            try self.run(args[0 .. args.len - @intFromBool(start.len == 0)], "", opts);
            return .made;
        }
        const args = [_][]const u8{ "switch", "--quiet", "--no-guess", "--no-recurse-submodules", "--no-track", "--create", name, start };
        self.run(args[0 .. args.len - @intFromBool(start.len == 0)], "", opts) catch |err| {
            if (std.mem.find(u8, self.trouble(), "would be overwritten") != null) return error.WouldLose;
            return err;
        };
        return .made_and_there;
    }

    /// A second folder of this repository on a branch of its own (what git
    /// calls a worktree). `folder` must not be there yet.
    pub fn addCopy(self: *Git, folder: []const u8, branch: []const u8, new: bool, opts: Options) Error!void {
        if (!validBranch(branch)) return error.BadName;
        if (sys.exists(folder)) return error.Exists;
        try self.checkConfig(opts);
        const args = [_][]const u8{ "worktree", "add", "--quiet", "--no-guess-remote", "-b", branch, "--", folder };
        const old = [_][]const u8{ "worktree", "add", "--quiet", "--no-guess-remote", "--", folder, branch };
        try self.run(if (new) &args else &old, "", opts);
    }
    /// Whether the open folder is such a second one.
    pub fn isCopy(self: *const Git) bool {
        var dot: [sys.path_max]u8 = undefined;
        const st = sys.stat(sys.join(&dot, self.root[0..self.root_len], ".git") catch return false) catch return false;
        return !st.directory;
    }
    /// Remove the open folder, which `addCopy` made. Its commits stay in the
    /// repository; `error.WouldLose` when something in it is not committed.
    pub fn removeCopy(self: *Git, opts: Options) Error!void {
        if (!self.isCopy()) return error.BadArguments;
        try self.checkConfig(opts);
        var folder: [sys.path_max]u8 = undefined;
        const n = self.root_len;
        @memcpy(folder[0..n], self.root[0..n]);
        try self.run(&.{ "--no-optional-locks", "status", "--porcelain=v2", "--untracked-files=all" }, "", opts);
        if (self.out_len != 0) return error.WouldLose;
        try self.run(&.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }, "", opts);
        const common = self.firstLine();
        if (!std.mem.endsWith(u8, common, "/.git")) return error.NotARepository;
        // Git can not remove the folder it stands in.
        const main_ = common[0 .. common.len - "/.git".len];
        @memcpy(self.root[0..main_.len], main_);
        self.root_len = main_.len;
        if (!mac) std.mem.replaceScalar(u8, self.root[0..main_.len], '/', '\\');
        try self.checkConfig(opts);
        self.run(&.{ "worktree", "remove", "--", folder[0..n] }, "", opts) catch |err| {
            if (std.mem.find(u8, self.trouble(), "modified or untracked") != null) return error.WouldLose;
            return err;
        };
    }

    /// The text of a file in the last commit, as it would stand in the
    /// folder. `error.NotFound`: git does not know it.
    pub fn committed(self: *Git, path: []const u8, opts: Options) Error![]const u8 {
        try vet(path);
        try self.checkConfig(opts);
        var b: [1000]u8 = undefined;
        self.run(&.{ "cat-file", "--filters", std.fmt.bufPrint(&b, "HEAD:{s}", .{path}) catch return error.BadName }, "", opts) catch |err| return if (err == error.Failed) error.NotFound else err;
        return self.out[0..self.out_len];
    }

    /// What a push of the present branch would do. Nothing is sent.
    pub fn target(self: *Git, opts: Options) Error!Target {
        try self.checkConfig(opts);
        var b: text.Builder = .{ .buf = &self.target_buf };
        const Mark = struct {
            fn add(to: *text.Builder, s: []const u8) Error![]const u8 {
                const from = to.text().len;
                to.put(s) catch return error.TooBig;
                return to.text()[from..];
            }
        };
        if (self.run(&.{ "config", "--show-scope", "-z", "--get-regexp", "^http\\." }, "", opts)) {
            var it = std.mem.splitScalar(u8, self.out[0..self.out_len], 0);
            while (it.next()) |scope| {
                const entry = it.next() orelse break;
                if (!std.mem.eql(u8, scope, "local") and !std.mem.eql(u8, scope, "worktree")) continue;
                const n = @min(std.mem.findScalar(u8, entry, '\n') orelse entry.len, self.setting_buf.len);
                @memcpy(self.setting_buf[0..n], entry[0..n]);
                self.setting = self.setting_buf[0..n];
                return error.OwnNetwork;
            }
        } else |err| if (err != error.Failed) return err;
        self.run(&.{ "symbolic-ref", "--quiet", "--short", "HEAD" }, "", opts) catch |err| return if (err == error.Failed) error.BadArguments else err;
        const branch = try Mark.add(&b, self.firstLine());
        if (!validBranch(branch)) return error.BadName;
        try self.run(&.{ "rev-parse", "--verify", "HEAD" }, "", opts);
        const commit_ = try Mark.add(&b, self.firstLine());
        var key: [300]u8 = undefined;
        const remote = if (self.run(&.{ "config", "--get", std.fmt.bufPrint(&key, "branch.{s}.remote", .{branch}) catch return error.BadName }, "", opts)) self.firstLine() else |err| if (err == error.Failed) one: {
            // None is set: the only one there is, or origin.
            try self.run(&.{"remote"}, "", opts);
            var it = std.mem.tokenizeAny(u8, self.out[0..self.out_len], "\r\n");
            const first = it.next() orelse return error.BadRemote;
            var name = first;
            var many = false;
            while (it.next()) |x| {
                many = true;
                if (std.mem.eql(u8, x, "origin")) name = x;
            }
            if (many and !std.mem.eql(u8, name, "origin")) return error.BadRemote;
            break :one name;
        } else return err;
        if (!validBranch(remote)) return error.BadRemote;
        const kept = try Mark.add(&b, remote);
        const address = try Mark.add(&b, try self.addressOf(kept, true, opts));
        var range: [600]u8 = undefined;
        const there = std.fmt.bufPrint(&range, "refs/remotes/{s}/{s}..HEAD", .{ kept, branch }) catch return error.BadName;
        const ahead: ?u32 = if (self.run(&.{ "rev-list", "--count", there, "--" }, "", opts)) std.fmt.parseInt(u32, self.firstLine(), 10) catch null else |err| if (err == error.Failed) null else return err;
        return .{ .remote = kept, .branch = branch, .address = address, .commit = commit_, .ahead = ahead };
    }
    /// The one address of a remote, after git's own rules for rewriting it,
    /// without what stands before an @ in it.
    fn addressOf(self: *Git, remote: []const u8, push_: bool, opts: Options) Error![]const u8 {
        const args = [_][]const u8{ "remote", "get-url", "--all", "--push", remote };
        self.run(if (push_) &args else &.{ "remote", "get-url", "--all", remote }, "", opts) catch |err| return if (err == error.Failed) error.BadRemote else err;
        const raw = self.firstLine();
        // More than one address: the card could only name one.
        if (std.mem.findAny(u8, std.mem.trim(u8, self.out[0..self.out_len], "\r\n"), "\r\n") != null) return error.BadRemote;
        return cleanAddress(raw) orelse error.BadRemote;
    }

    /// Send one commit of one branch. Never by force, never tags, and only if
    /// everything is still as in `t`: that is what the user said yes to.
    pub fn push(self: *Git, t: Target, opts: Options) Error!void {
        if (!validBranch(t.branch) or !validBranch(t.remote) or t.commit.len < 40) return error.BadArguments;
        for (t.commit) |c| if (!std.ascii.isHex(c)) return error.BadArguments;
        var asked: [4096]u8 = undefined;
        const before = std.fmt.bufPrint(&asked, "{s}\n{s}\n{s}\n{s}", .{ t.remote, t.branch, t.address, t.commit }) catch return error.TooBig;
        const is = try self.target(opts);
        var now: [4096]u8 = undefined;
        if (!std.mem.eql(u8, before, std.fmt.bufPrint(&now, "{s}\n{s}\n{s}\n{s}", .{ is.remote, is.branch, is.address, is.commit }) catch return error.TooBig)) return error.NotAsAsked;
        var ref: [600]u8 = undefined;
        const spec = std.fmt.bufPrint(&ref, "{s}:refs/heads/{s}", .{ is.commit, is.branch }) catch return error.TooBig;
        const kind = kindOf(is.address);
        // Hooks of a folder that receives would run on this computer.
        const local = [_][]const u8{"--receive-pack=git -c core.hooksPath=" ++ nowhere ++ " -c core.fsmonitor=false receive-pack"};
        try self.travel(kind, &.{ "push", "--quiet", "--no-verify", "--no-signed", "--recurse-submodules=no", "--no-follow-tags", if (kind == .file) local[0] else "--no-force", is.remote, spec }, opts);
        // What is there is known now; a new branch follows it from here on.
        var up: [600]u8 = undefined;
        self.run(&.{ "rev-parse", "--verify", "--quiet", std.fmt.bufPrint(&up, "refs/remotes/{s}/{s}", .{ is.remote, is.branch }) catch return }, "", opts) catch return;
        self.run(&.{ "branch", "--quiet", std.fmt.bufPrint(&up, "--set-upstream-to={s}/{s}", .{ is.remote, is.branch }) catch return, is.branch }, "", opts) catch {};
    }

    /// Learn what is at the remote of the present branch. No file changes.
    pub fn fetch(self: *Git, opts: Options) Error!void {
        const t = try self.target(opts);
        const kind = kindOf(try self.addressOf(t.remote, false, opts));
        try self.travel(kind, &.{ "fetch", "--quiet", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", if (kind == .file) "--upload-pack=git -c core.hooksPath=" ++ nowhere ++ " -c core.fsmonitor=false upload-pack" else "--no-auto-maintenance", t.remote }, opts);
    }
    /// Fetch, then go forward to what is there. Where both sides have
    /// commits of their own nothing changes.
    pub fn update(self: *Git, opts: Options) Error!void {
        try self.fetch(opts);
        self.run(&.{ "merge", "--quiet", "--ff-only", "--no-verify", "--no-gpg-sign", "@{upstream}" }, "", opts) catch |err| {
            const said = self.trouble();
            if (std.mem.find(u8, said, "would be overwritten") != null) return error.WouldLose;
            if (std.mem.find(u8, said, "ast-forward") != null or std.mem.find(u8, said, "iverg") != null) return error.Diverged;
            return err;
        };
    }

    const Kind = enum { https, ssh, file };
    fn travel(self: *Git, kind: Kind, args: []const []const u8, opts: Options) Error!void {
        var all: [24][]const u8 = undefined;
        all[0] = "-c";
        // (over the "never" that every call has)
        all[1] = switch (kind) {
            .https => "protocol.https.allow=always",
            .ssh => "protocol.ssh.allow=always",
            .file => "protocol.file.allow=always",
        };
        @memcpy(all[2..][0..args.len], args);
        self.run(all[0 .. args.len + 2], "", opts) catch |err| {
            const said = self.trouble();
            for ([_][]const u8{ "could not read Username", "could not read Password", "Authentication failed", "Permission denied (publickey", "terminal prompts disabled" }) |w| if (std.mem.find(u8, said, w) != null) return error.NoLogin;
            for ([_][]const u8{ "non-fast-forward", "fetch first", "[rejected]" }) |w| if (std.mem.find(u8, said, w) != null) return error.Diverged;
            return err;
        };
    }
    fn firstLine(self: *const Git) []const u8 {
        const all = std.mem.trimStart(u8, self.out[0..self.out_len], "\r\n");
        return all[0 .. std.mem.findAny(u8, all, "\r\n") orelse all.len];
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
        const p = std.fmt.bufPrint(out, "{s}" ++ paths.sep_text ++ "{s}", .{ self.root[0..self.root_len], path }) catch return null;
        if (!mac) std.mem.replaceScalar(u8, p, '/', '\\');
        return p;
    }

    fn run(self: *Git, args: []const []const u8, input: []const u8, opts: Options) Error!void {
        if (self.root_len == 0) return error.NotARepository;
        const root = self.root[0..self.root_len];
        var all: [64][]const u8 = undefined;
        var n: usize = 0;
        for ([_][]const u8{
            "--literal-pathspecs", "--no-pager",
            "-c",                  "core.hooksPath=" ++ nowhere,
            "-c",                  "core.fsmonitor=false",
            // (or a commit would carry the name of the computer)
            "-c",                  "user.useConfigOnly=true",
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
        var user: [200]u8 = undefined;
        var scratch: [400]u8 = undefined;
        for ([_]child_mod.Var{
            // Looking for a repository ends at the folder itself.
            .{ .name = "GIT_CEILING_DIRECTORIES", .value = sys.dirName(root) },
            .{ .name = "GIT_TERMINAL_PROMPT", .value = "0" },
            .{ .name = "GIT_NO_LAZY_FETCH", .value = "1" },
            .{ .name = "GIT_EDITOR", .value = ":" },
            .{ .name = "GIT_PAGER", .value = "cat" },
            .{ .name = "GCM_INTERACTIVE", .value = "never" },
            .{ .name = "LC_ALL", .value = if (mac) "C" else "C.UTF-8" },
        }) |e| {
            vars[v] = e;
            v += 1;
        }
        if (self.isolated) {
            vars[v] = .{ .name = "GIT_CONFIG_GLOBAL", .value = nowhere };
            vars[v + 1] = .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" };
            v += 2;
        } else if (mac) {
            // The user's settings, the keychain, and the keys ssh has open.
            const passed = [_]struct { []const u8, ?[]const u8 }{
                .{ "HOME", sys.env("HOME", &home) },
                .{ "SSH_AUTH_SOCK", sys.env("SSH_AUTH_SOCK", &programs) },
                .{ "USER", sys.env("USER", &user) },
                .{ "TMPDIR", sys.env("TMPDIR", &scratch) },
            };
            for (passed) |e| if (e[1]) |value| {
                vars[v] = .{ .name = e[0], .value = value };
                v += 1;
            };
        } else if (sys.env("USERPROFILE", &home)) |h| {
            vars[v] = .{ .name = "USERPROFILE", .value = h };
            vars[v + 1] = .{ .name = "HOME", .value = h };
            v += 2;
        }
        if (!mac) if (sys.env("ProgramData", &programs)) |p| {
            vars[v] = .{ .name = "ProgramData", .value = p };
            v += 1;
        };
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
                const k = self.child.write(input[sent..]) catch (input.len - sent);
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
            .{ "auto-detection is disabled", error.NoIdentity },
            .{ ".lock': File exists", error.Locked },
        };
        for (table) |t| if (std.mem.find(u8, said, t[0]) != null) return t[1];
        if (self.child.exitCode() == 1) for (args) |a| if (std.mem.eql(u8, a, "commit") and said.len == 0) return error.NothingToCommit;
        return error.Failed;
    }
};

/// Stricter than git: letters, digits and a few signs, never one that could
/// be an option, a range or a number of a commit's parent.
pub fn validBranch(name: []const u8) bool {
    if (name.len == 0 or name.len > 200) return false;
    if (std.mem.eql(u8, name, "HEAD") or std.mem.find(u8, name, "..") != null or std.mem.find(u8, name, "//") != null) return false;
    for (name) |c| if (c < 0x80 and !std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_./+#", c) == null) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| if (part.len == 0 or part[0] == '.' or part[0] == '-' or part[part.len - 1] == '.' or std.mem.endsWith(u8, part, ".lock")) return false;
    return true;
}

/// A name of a commit that can not be an option, a range, a search or a
/// path: a branch, tag or number, or HEAD, with ~N and ^ behind it.
pub fn validCommit(name: []const u8) bool {
    var base = name;
    while (base.len > 1) {
        const last = base[base.len - 1];
        if (last == '^' or last == '~') {
            base = base[0 .. base.len - 1];
            continue;
        }
        const digits = std.mem.trimEnd(u8, base, "0123456789");
        if (digits.len == base.len or digits.len < 2 or digits[digits.len - 1] != '~' or base.len - digits.len > 6) break;
        base = digits[0 .. digits.len - 1];
    }
    return std.mem.eql(u8, base, "HEAD") or validBranch(base);
}

/// An address to show: https without a name or password in it, ssh, or a
/// folder. Null: a kind that is not used, such as one that starts a program.
fn cleanAddress(raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > 1500 or raw[0] == '-') return null;
    for (raw) |c| if (c < 0x20 or c == 0x7f) return null;
    if (std.mem.find(u8, raw, "::") != null) return null;
    if (std.mem.find(u8, raw, "://")) |i| {
        const scheme = raw[0..i];
        if (text.eqlFold(scheme, "file")) return raw;
        if (!text.eqlFold(scheme, "https") and !text.eqlFold(scheme, "ssh")) return null;
        const rest = raw[i + 3 ..];
        const end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
        // (the scheme is shown by the panel that shows the address)
        if (std.mem.findScalarLast(u8, rest[0..end], '@')) |at| if (text.eqlFold(scheme, "https")) return rest[at + 1 ..];
        return raw;
    }
    return raw;
}
fn kindOf(address: []const u8) Git.Kind {
    if (std.mem.find(u8, address, "://")) |i| return if (text.eqlFold(address[0..i], "ssh")) .ssh else if (text.eqlFold(address[0..i], "file")) .file else .https;
    if (address.len > 2 and address[1] == ':' and std.ascii.isAlphabetic(address[0])) return .file;
    if (std.mem.findAny(u8, address, "/\\")) |slash| {
        if (slash == 0 or address[0] == '.') return .file;
        const colon = std.mem.findScalar(u8, address, ':') orelse return .https;
        return if (colon < slash) .ssh else .https;
    }
    return if (std.mem.findScalar(u8, address, ':') != null) .ssh else .file;
}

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
        // (on a Mac a backslash and a colon are letters like any other)
        const plain = mac and (std.mem.eql(u8, p, "a\\b") or std.mem.eql(u8, p, "C:/x"));
        if (p.len > 0 and !plain) try testing.expect(std.meta.isError(git.diff(p, false, quick)));
    }
    // No pattern: there is no file called ":(glob)*".
    try testing.expect(std.meta.isError(git.stage(&.{"[a].txt"}, quick)));
    try testing.expect((try git.status(quick)).changes[0].staged == '?');
    var buf: [sys.path_max]u8 = undefined;
    try temp.folder("repo\\inner");
    try testing.expectError(error.NotARepository, git.open(temp.sub(&buf, "repo\\inner"), quick));
}

test "git: a second folder for a branch" {
    var temp: support.Temp = .{};
    try begin(&temp);
    defer temp.deinit();
    try temp.write("repo\\a.txt", "one\n");
    _ = try git.commit("First", &.{"a.txt"}, me, quick);
    var buf: [sys.path_max]u8 = undefined;
    const copy = temp.sub(&buf, "copy");
    try testing.expectError(error.BadName, git.addCopy(copy, "--force", true, quick));
    try git.addCopy(copy, "other", true, quick);
    try testing.expectError(error.Exists, git.addCopy(copy, "third", true, quick));
    try testing.expect(!git.isCopy());
    try testing.expectError(error.BadArguments, git.removeCopy(quick));
    try git.open(copy, quick);
    try testing.expect(git.isCopy());
    try testing.expectEqualStrings("other", (try git.status(quick)).branch);
    try temp.write("copy\\new.txt", "x");
    try testing.expectError(error.WouldLose, git.removeCopy(quick));
    try testing.expect(sys.exists(temp.sub(&buf, "copy\\new.txt")));
    try git.open(temp.sub(&buf, "copy"), quick);
    _ = try git.commit("Second", &.{"new.txt"}, me, quick);
    try git.removeCopy(quick);
    try testing.expect(!sys.exists(temp.sub(&buf, "copy")) and sys.exists(temp.sub(&buf, "repo\\a.txt")));
    try testing.expectEqual(@as(usize, 2), (try git.branches(quick)).len);
}

test "git: branches, and changes that a switch would lose" {
    var temp: support.Temp = .{};
    try begin(&temp);
    defer temp.deinit();
    try temp.write("repo\\a.txt", "one\n");
    _ = try git.commit("First", &.{"a.txt"}, me, quick);
    try git.switchTo("work/new", true, quick);
    try temp.write("repo\\a.txt", "two\n");
    _ = try git.commit("Second", &.{"a.txt"}, me, quick);
    var list = try git.branches(quick);
    // (two commits within one second have no order)
    const newest: usize = if (list[0].current) 0 else 1;
    try testing.expect(list.len == 2 and list[newest].current and std.mem.eql(u8, list[newest].name, "work/new"));
    try temp.write("repo\\a.txt", "not committed\n");
    try testing.expectError(error.WouldLose, git.switchTo("main", false, quick));
    try testing.expectEqualStrings("two\n", try git.committed("a.txt", quick));
    try temp.write("repo\\a.txt", "two\n");
    try git.switchTo("main", false, quick);
    list = try git.branches(quick);
    for (list) |b| try testing.expectEqual(std.mem.eql(u8, b.name, "main"), b.current);
    try testing.expectError(error.NotFound, git.committed("none.txt", quick));
    for ([_][]const u8{ "", "-f", "--discard-changes", "a..b", "a b", "HEAD", "x/-y", "a~1", "@{-1}", "x.lock", ".x", "a:b", "a\\b" }) |bad| try testing.expectError(error.BadName, git.switchTo(bad, false, quick));
}

test "git: a branch from somewhere, and what lies between commits" {
    var temp: support.Temp = .{};
    try begin(&temp);
    defer temp.deinit();
    try temp.write("repo\\a.txt", "one\n");
    _ = try git.commit("First", &.{"a.txt"}, me, quick);
    var first: [40]u8 = undefined;
    @memcpy(&first, (try git.log(0, 1, quick))[0].id);
    try temp.write("repo\\a.txt", "two\n");
    try temp.write("repo\\b.txt", "b\n");
    _ = try git.commit("Second", &.{ "a.txt", "b.txt" }, me, quick);

    try testing.expect(std.mem.find(u8, try git.diffBetween("HEAD~1", "HEAD", "", false, quick), "+two") != null);
    try testing.expect(std.mem.find(u8, try git.diffBetween(first[0..10], "main", "b.txt", false, quick), "+two") == null);
    try testing.expect(std.mem.find(u8, try git.diffBetween("HEAD", "HEAD^", "a.txt", false, quick), "+one") != null);
    try temp.write("repo\\a.txt", "three\n");
    try testing.expect(std.mem.find(u8, try git.diffBetween(&first, "", "", false, quick), "+three") != null);
    try testing.expect(std.mem.find(u8, try git.diffBetween(&first, "", "", true, quick), "+three") == null);
    try testing.expectError(error.NotFound, git.diffBetween("nothing", "", "", false, quick));
    try testing.expectError(error.BadArguments, git.diffBetween("HEAD", "main", "", true, quick));
    for ([_][]const u8{ "", "--output=x", "-p", "HEAD..main", "main:a.txt", ":/First", "HEAD@{1}", "a b", "^", "~1", "HEAD^{tree}", "HEAD^!", "*" }) |bad| try testing.expectError(error.BadName, git.diffBetween(bad, "", "", false, quick));

    // Only made; then gone to, with the change that is not committed.
    try testing.expectEqual(Git.Went.made, try git.branchTo("later", "", false, quick));
    try testing.expectEqualStrings("main", (try git.status(quick)).branch);
    try testing.expectError(error.Exists, git.branchTo("later", "HEAD", true, quick));
    try testing.expectEqual(Git.Went.there, try git.branchTo("later", "", true, quick));
    var s = try git.status(quick);
    try testing.expect(std.mem.eql(u8, s.branch, "later") and s.changes.len == 1);
    // From an older commit it would write over that change: nothing happens.
    try testing.expectError(error.WouldLose, git.branchTo("old", &first, true, quick));
    s = try git.status(quick);
    try testing.expectEqualStrings("later", s.branch);
    try testing.expectEqual(@as(usize, 2), (try git.branches(quick)).len);
    try temp.write("repo\\a.txt", "two\n");
    try testing.expectEqual(Git.Went.made_and_there, try git.branchTo("old", "HEAD~1", true, quick));
    try testing.expectEqualStrings("one\n", try git.committed("a.txt", quick));
    for ([_][]const u8{ "", "-D", "--force", "HEAD", "a..b" }) |bad| try testing.expectError(error.BadName, git.branchTo(bad, "", true, quick));
    try testing.expectError(error.BadName, git.branchTo("fine", "--orphan", true, quick));

    // No hook of the repository runs on the way.
    for ([_][]const u8{ "post-checkout", "reference-transaction", "post-index-change" }) |hook| {
        var name: [100]u8 = undefined;
        try temp.program(try std.fmt.bufPrint(&name, "repo\\.git\\hooks\\{s}", .{hook}), "#!/bin/sh\necho ran >> \"$(git rev-parse --show-toplevel)/ran.txt\"\n");
    }
    _ = try git.branchTo("third", "main", true, quick);
    var buf: [sys.path_max]u8 = undefined;
    try testing.expect(!sys.exists(temp.sub(&buf, "repo\\ran.txt")));
}

test "git: push goes only where the user was told, runs no hook, and never by force" {
    var temp: support.Temp = .{};
    try begin(&temp);
    defer temp.deinit();
    try temp.folder("there.git");
    try temp.folder("elsewhere.git");
    var buf: [sys.path_max]u8 = undefined;
    const there = temp.sub(&buf, "there.git");
    var buf2: [sys.path_max]u8 = undefined;
    const elsewhere = temp.sub(&buf2, "elsewhere.git");
    try git.run(&.{ "init", "--quiet", "--bare", "--initial-branch=main", "--template=", there }, "", quick);
    try git.run(&.{ "init", "--quiet", "--bare", "--initial-branch=main", "--template=", elsewhere }, "", quick);
    // The hook of the folder that receives would run here.
    try temp.program("there.git\\hooks\\pre-receive", "#!/bin/sh\necho ran > ran.txt\n");
    try temp.write("repo\\a.txt", "one\n");
    _ = try git.commit("First", &.{"a.txt"}, me, quick);
    try testing.expectError(error.BadRemote, git.target(quick));
    try git.run(&.{ "remote", "add", "origin", there }, "", quick);
    var t = try git.target(quick);
    try testing.expectEqualStrings("origin", t.remote);
    try testing.expectEqualStrings("main", t.branch);
    try testing.expect(t.ahead == null);
    var kept: Kept = .of(t);
    try git.push(kept.target(), quick);
    var ran: [sys.path_max]u8 = undefined;
    try testing.expect(!sys.exists(temp.sub(&ran, "there.git\\ran.txt")));
    try testing.expectEqual(@as(?u32, 0), (try git.target(quick)).ahead);
    // Asked about one address, one commit: with another nothing goes.
    try temp.write("repo\\a.txt", "two\n");
    _ = try git.commit("Second", &.{"a.txt"}, me, quick);
    try testing.expectError(error.NotAsAsked, git.push(kept.target(), quick));
    t = try git.target(quick);
    try testing.expectEqual(@as(?u32, 1), t.ahead);
    kept = .of(t);
    try git.run(&.{ "remote", "set-url", "--push", "origin", elsewhere }, "", quick);
    try testing.expectError(error.NotAsAsked, git.push(kept.target(), quick));
    try git.run(&.{ "config", "--unset", "remote.origin.pushurl" }, "", quick);
    // Rewritten here: refused there, and explained.
    try git.run(&.{ "update-ref", "refs/remotes/origin/main", "HEAD" }, "", quick);
    try git.push(kept.target(), quick);
    try git.run(&.{ "reset", "--quiet", "--hard", "HEAD~1" }, "", quick);
    try temp.write("repo\\a.txt", "other\n");
    _ = try git.commit("Other", &.{"a.txt"}, me, quick);
    kept = .of(try git.target(quick));
    try testing.expectError(error.Diverged, git.push(kept.target(), quick));
    try testing.expectError(error.Diverged, git.update(quick));
    try git.run(&.{ "reset", "--quiet", "--hard", "HEAD~1" }, "", quick);
    try git.update(quick);
    var small: [100]u8 = undefined;
    try testing.expectEqualStrings("two", std.mem.trim(u8, try temp.read("repo\\a.txt", &small), "\r\n"));
    for ([_][]const u8{ "ext::sh -c x", "http://example.invalid/x", "-x", "git://example.invalid/x" }) |bad| {
        try git.run(&.{ "config", "remote.origin.url", bad }, "", quick);
        try testing.expectError(error.BadRemote, git.target(quick));
    }
    try git.run(&.{ "config", "remote.origin.url", "https://name:secret@example.invalid/x.git" }, "", quick);
    try testing.expectEqualStrings("example.invalid/x.git", (try git.target(quick)).address);
    try git.run(&.{ "config", "http.sslVerify", "false" }, "", quick);
    try testing.expectError(error.OwnNetwork, git.target(quick));
}
const Kept = struct {
    b: [4][300]u8 = undefined,
    n: [4]usize = undefined,
    ahead: ?u32 = null,
    fn of(t: Target) Kept {
        var k: Kept = .{ .ahead = t.ahead };
        for ([_][]const u8{ t.remote, t.branch, t.address, t.commit }, 0..) |x, i| {
            @memcpy(k.b[i][0..x.len], x);
            k.n[i] = x.len;
        }
        return k;
    }
    fn target(k: *const Kept) Target {
        return .{ .remote = k.b[0][0..k.n[0]], .branch = k.b[1][0..k.n[1]], .address = k.b[2][0..k.n[2]], .commit = k.b[3][0..k.n[3]], .ahead = k.ahead };
    }
};
test "git: which address is what" {
    try testing.expectEqual(Git.Kind.ssh, kindOf("git@github.com:a/b.git"));
    try testing.expectEqual(Git.Kind.ssh, kindOf("ssh://git@x/y"));
    try testing.expectEqual(Git.Kind.https, kindOf("https://github.com/a/b"));
    try testing.expectEqual(Git.Kind.https, kindOf(cleanAddress("https://t@github.com/a/b").?));
    try testing.expectEqual(Git.Kind.file, kindOf("C:/x/y.git"));
    try testing.expectEqual(Git.Kind.file, kindOf("../y"));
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
        try temp.program(try std.fmt.bufPrint(&name, "repo\\.git\\hooks\\{s}", .{hook}), "#!/bin/sh\necho ran >> \"$(git rev-parse --show-toplevel)/ran.txt\"\n");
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
        "[core]\n\thooksPath = ../evil\n",                        if (mac) "[core]\n\tworktree = /private/tmp\n" else "[core]\n\tworktree = C:/Windows\n",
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
