//! Running a model's code on Windows without giving it the computer.
//!
//! A run is an AppContainer process (it reaches only what names its own SID
//! or what Windows opens to every packaged app, and has no network) inside a
//! job object (memory, processor time, number of programs, nothing outlives
//! the run), with its own folder, its own environment, and clocks and
//! counters kept here for time, output and bytes written.
//!
//! Nothing is taken on trust: `prove` attacks each limit on this machine with
//! sandbox_probe.sig and `run` refuses until every one of them held. There is
//! no setting to skip that.
//!
//! What a confined program still can do: read Windows and Program Files and
//! whatever else on the disk is open to "ALL APPLICATION PACKAGES", use the
//! processor up to its limits, and fill its own folder up to `written`.
//! Services of Windows can not be used as a messenger either: name lookups
//! and network shares are refused before anything is sent, which `prove`
//! checks with a resolver of its own on this computer.
//!
//! The level Low is for the user who wants code to reach the network or a
//! Python of their own folders, or whose Windows has no container: the same
//! job, clocks, environment and folder, but instead of a container a token
//! of low integrity without privileges. Windows then refuses every write
//! outside the run's own folder; reading the user's files and the network
//! stay open, which is why policy.sig asks before each run (`code_asks`).
//! `proveLow` tests what this level promises, and nothing runs before.
//! After "Designing Applications to Run at a Low Integrity Level"
//! (learn.microsoft.com/previous-versions/dotnet/articles/bb625960).
//!
//! No user file's permissions are changed. A file the user granted is copied
//! into the run's `in` folder, which the program can read and not write.
//!
//! On macOS `Workspace` and `Sandbox` are those of sandbox_mac.sig; what is
//! asked and answered here is the same for both.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const m = @import("sandbox_mac.sig");
const services = @import("studio_services");
const sys = services.sys;
const net = services.net_socket;
const child = @import("child.sig");
const listing = @import("listing.sig");
const nested = @import("nested.sig");

pub const Cancel = net.Cancel;

pub const Proof = enum {
    /// A program runs in the container and can use its own folder.
    starts,
    reads_nothing_else,
    writes_nothing_else,
    input_is_read_only,
    no_loopback,
    no_outside_network,
    /// Windows' name service does not ask anything on its behalf.
    no_name_lookups,
    /// Nor does the part of Windows that opens network shares. On macOS: no
    /// service of the system does anything on its behalf, such as the
    /// keychain or the one that starts and steers other programs.
    no_shares,
    memory,
    processes,
    /// Neither a detached child nor one that asks to leave the job survives.
    no_survivors,
    time,
    output,
    written,
    cannot_end_app,
};
pub const proof_count = std.enums.values(Proof).len;
/// What the level Low does not promise.
pub fn openInLow(proof: Proof) bool {
    return switch (proof) {
        .reads_nothing_else, .input_is_read_only, .no_loopback, .no_outside_network, .no_name_lookups => true,
        // (the keychain stays closed on both levels of a Mac)
        .no_shares => !mac,
        else => false,
    };
}

pub const Status = struct {
    tested: bool = false,
    /// Tested by `proveLow`.
    low: bool = false,
    held: [proof_count]bool = @splat(false),
    /// What the probe answered, for a report.
    detail: [proof_count]u32 = @splat(0),
    /// Set when the test could not be done at all.
    trouble: ?anyerror = null,
    /// The program that `prove` was given: `del` runs a copy of it. Here,
    /// since other boxes get only the status of the one that was tested.
    helper_buf: [1024]u8 = undefined,
    helper_len: usize = 0,
    /// What it takes only to be there, as `prove` measured it.
    helper_memory: u64 = 0,

    /// Code may run, on the level that was tested.
    pub fn usable(self: *const Status) bool {
        if (!self.low) return self.proven();
        if (!self.tested) return false;
        for (self.held, 0..) |held, i| if (!held and !openInLow(@fromBackingInt(@intCast(i)))) return false;
        return true;
    }
    /// The container holds.
    pub fn proven(self: *const Status) bool {
        if (!self.tested or self.low) return false;
        for (self.held) |held| if (!held) return false;
        return true;
    }
    pub fn holds(self: *const Status, proof: Proof) bool {
        return self.held[@backingInt(proof)];
    }
    /// One line for the screen and the approval card.
    pub fn describe(self: *const Status, out: []u8) []const u8 {
        if (self.low and self.usable()) return "Sandbox on the level Low: writes only in its own folder, limits tested on this computer. It can read your files and use the network.";
        if (self.proven()) return "Sandbox on: own folder only, no connections, limits tested on this computer.";
        if (self.trouble) |err| return std.fmt.bufPrint(out, "Code cannot run: the sandbox test did not finish ({s}).", .{@errorName(err)}) catch "Code cannot run.";
        if (!self.tested) return "Code cannot run: the sandbox has not been tested yet.";
        for (self.held, 0..) |held, i| if (!held)
            return std.fmt.bufPrint(out, "Code cannot run: the sandbox failed its test \"{s}\".", .{@tagName(@as(Proof, @fromBackingInt(@intCast(i))))}) catch "Code cannot run.";
        unreachable;
    }
};

pub const Limits = struct {
    time_ms: u32 = 60_000,
    cpu_ms: u32 = 0,
    memory: u64 = 1 << 30,
    processes: u32 = 32,
    /// Standard output and errors together.
    output: usize = 1 << 20,
    /// Bytes written to files, pipes included. Watched every few
    /// milliseconds, so a fast writer can overshoot; files written through
    /// a memory map are not counted.
    written: u64 = 512 << 20,
};

pub const Language = enum { command, powershell, python };

pub const End = enum { exited, time_limit, output_limit, written_limit, cancelled };
pub const Result = struct {
    end: End,
    /// Of the program, when `end` is .exited.
    code: u32 = 0,
    output: []const u8 = "",
    errors: []const u8 = "",
    elapsed_ms: u64 = 0,
    peak_memory: u64 = 0,
    /// Programs still running when the first one ended; they were ended.
    left_running: u32 = 0,
};

pub const Error = child.Error || sys.Error || error{
    /// The sandbox is not proven on this machine: nothing runs.
    NotProven,
    NotInstalled,
    /// Installed where the container cannot read it, as a Python in the
    /// user's own folder is. See `Interpreter`.
    NotReadable,
    BadName,
    ContainerFailed,
    CodeTooLong,
    NotContained,
    FileTooLarge,
};

pub const Observer = struct {
    ctx: *anyopaque,
    /// Live output, as it comes; not necessarily whole characters.
    on_output: *const fn (ctx: *anyopaque, which: child.Child.Stream, bytes: []const u8) void,
};

pub const Run = struct {
    language: Language,
    code: []const u8,
    limits: Limits = .{},
    cancel: ?*const Cancel = null,
    observer: ?Observer = null,
    /// Added to the environment, in place of what has the same name; at
    /// most 8.
    vars: []const child.Var = &.{},
};

/// One chat's private folder: `work` (the program's own), `in` (copies of
/// granted files, read-only to it) and the container SID both are open to.
/// Different names cannot reach each other's folder.
pub const Workspace = if (mac) m.Workspace else struct {
    path_buf: [sys.path_max]u8 = undefined,
    path_len: usize = 0,
    sid: ?*anyopaque = null,
    /// This user's token narrowed to the container.
    token: ?*anyopaque = null,
    objects: Objects = .{},
    /// Set before `open`: for a sandbox whose status is `low`.
    low: bool = false,

    pub fn open(self: *Workspace, parent: []const u8, name: []const u8) Error!void {
        if (name.len == 0 or name.len > 40) return error.BadName;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.BadName;
        if (std.mem.findAny(u8, parent, "'\"\r\n") != null) return error.BadName;
        self.close();
        errdefer self.close();
        // The parent takes part, so two installations do not share one.
        var hash: [32]u8 = undefined;
        var sha = std.crypto.hash.sha2.Sha256.init(.{});
        sha.update(parent);
        sha.update("|");
        sha.update(name);
        sha.final(&hash);
        var moniker: [64]u8 = undefined;
        const hex = std.fmt.bytesToHex(hash[0..16].*, .lower);
        const text = std.fmt.bufPrint(&moniker, "sb0.studio.{s}", .{hex}) catch unreachable;
        var moniker_w: [sys.path_max + 1]u16 = undefined;
        const z = try child.wide(text, &moniker_w);
        if (Win.DeriveAppContainerSidFromAppContainerName(z.ptr, &self.sid) < 0 or self.sid == null) return error.ContainerFailed;
        try self.objects.open(self.sid.?);
        self.token = if (self.low) try lowToken() else try containerToken(self.sid.?, &self.objects);

        self.path_len = (try sys.join(&self.path_buf, parent, name)).len;
        try sys.makeDirs(parent);
        // An entry for a container would shut programs of low integrity out.
        const box = if (self.low) null else self.sid;
        try makeFolder(self.path(), box, false);
        var buf: [sys.path_max]u8 = undefined;
        try makeFolder(try self.workPath(&buf), box, true);
        if (self.low) try labelLow(try self.workPath(&buf));
        try makeFolder(try self.inputPath(&buf), box, false);
    }

    pub fn path(self: *const Workspace) []const u8 {
        return self.path_buf[0..self.path_len];
    }
    pub fn workPath(self: *const Workspace, out: []u8) Error![]const u8 {
        return sys.join(out, self.path(), "work");
    }
    pub fn inputPath(self: *const Workspace, out: []u8) Error![]const u8 {
        return sys.join(out, self.path(), "in");
    }

    /// Copy one granted file in. `bytes` come from the file tools, which have
    /// checked the grant; `name` is a plain file name.
    pub fn stage(self: *const Workspace, name: []const u8, bytes: []const u8) (Error || sys.FileError)!void {
        if (name.len == 0 or name.len > 120 or std.mem.findAny(u8, name, "\\/:*?\"<>|\x00") != null or name[0] == '.') return error.BadName;
        var folder: [sys.path_max]u8 = undefined;
        var file: [sys.path_max]u8 = undefined;
        try sys.writeFileAtomic(try sys.join(&file, try self.inputPath(&folder), name), bytes);
    }

    pub fn close(self: *Workspace) void {
        if (self.token) |token| _ = Win.CloseHandle(token);
        if (self.sid) |sid| _ = Win.FreeSid(sid);
        self.objects.close();
        self.token = null;
        self.sid = null;
    }
};

pub const Interpreter = enum { ready, not_installed, not_readable };

/// Large (about 2.3 MB with the output buffers): static storage. One run at
/// a time; use several for parallel chats.
pub const Sandbox = if (mac) m.Sandbox else struct {
    status: Status = .{},
    process: child.Child = .{},
    base: child.Base = .{},
    vars: [48]child.Var = undefined,
    out_buf: [1 << 20]u8 = undefined,
    err_buf: [1 << 20]u8 = undefined,
    python_buf: [sys.path_max]u8 = undefined,
    python_len: usize = 0,
    /// Full paths the user chose, tried before the usual folders.
    python_choices: []const []const u8 = &.{},
    /// Ends `prove` early; the test has not been passed then.
    stop: ?*const Cancel = null,

    /// Run code in `workspace`. Blocks; use a tool thread. The output is
    /// valid until the next run.
    pub fn run(self: *Sandbox, workspace: *const Workspace, request: Run) (Error || sys.FileError)!Result {
        if (!self.status.usable() or self.status.low != workspace.low) return error.NotProven;
        var work_buf: [sys.path_max]u8 = undefined;
        const work = try workspace.workPath(&work_buf);
        var program: [sys.path_max]u8 = undefined;
        var script_buf: [sys.path_max]u8 = undefined;
        const root = sys.env("SystemRoot", &self.base.root_buf) orelse "C:\\Windows";
        switch (request.language) {
            .command => {
                // What cmd.exe itself takes on a line.
                if (request.code.len > 8000) return error.CodeTooLong;
                if (std.mem.findAny(u8, request.code, "\r\n") != null) return error.CodeTooLong;
                var tail: [8200]u8 = undefined;
                // (cmd's own `dir` and `del` can not work in a container)
                var other: [8160]u8 = undefined;
                var folder: [sys.path_max]u8 = undefined;
                var copy_buf: [sys.path_max]u8 = undefined;
                const changed = if (workspace.low) null else listing.rewrite(request.code, try workspace.inputPath(&folder), &other);
                var copy: ?[]const u8 = null;
                var allowed = request;
                // Large, and never left in a chat's folder.
                defer if (copy) |x| sys.removeFile(x) catch {};
                if (changed) |line| {
                    for (listing.files) |x| _ = try writeScript(workspace, &script_buf, x.name, "", x.text);
                    if (listing.deletes(line)) {
                        // The limit is one for the whole line: what else is
                        // on it gets this much more too.
                        allowed.limits.memory +|= self.status.helper_memory;
                        copy = try sys.join(&copy_buf, try workspace.inputPath(&folder), listing.helper);
                        // Without it the script says what is missing.
                        copyFile(self.status.helper_buf[0..self.status.helper_len], copy.?) catch {
                            sys.removeFile(copy.?) catch {};
                        };
                    }
                }
                return self.start(workspace, .{
                    .program = std.fmt.bufPrint(&program, "{s}\\System32\\cmd.exe", .{root}) catch return error.PathTooLong,
                    .raw_tail = std.fmt.bufPrint(&tail, "/d /s /c \"{s}\"", .{changed orelse request.code}) catch return error.CodeTooLong,
                    .directory = work,
                }, allowed);
            },
            .powershell => {
                var start_buf: [sys.path_max]u8 = undefined;
                var in_buf: [sys.path_max]u8 = undefined;
                const script = try writeScript(workspace, &script_buf, "run.ps1", "\xEF\xBB\xBF", request.code);
                for (nested.files) |x| _ = try writeScript(workspace, &start_buf, x.name, "\xEF\xBB\xBF", x.text);
                // (what it does, and why: see nested.sig)
                const first = try sys.join(&start_buf, try workspace.inputPath(&in_buf), nested.files[0].name);
                // Paths hold no quote: see Workspace.open.
                var line: [3 * sys.path_max]u8 = undefined;
                const command = std.fmt.bufPrint(&line, ". '{s}'; & '{s}'; exit $LASTEXITCODE", .{ first, script }) catch return error.PathTooLong;
                return self.start(workspace, .{
                    .program = std.fmt.bufPrint(&program, "{s}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", .{root}) catch return error.PathTooLong,
                    .args = &.{ "-NoLogo", "-NoProfile", "-NonInteractive", "-MTA", "-ExecutionPolicy", "Bypass", "-Command", command },
                    .directory = work,
                }, request);
            },
            .python => {
                if (self.python_len == 0) return switch (self.findPython(workspace)) {
                    .ready => self.run(workspace, request),
                    .not_installed => error.NotInstalled,
                    .not_readable => error.NotReadable,
                };
                const script = try writeScript(workspace, &script_buf, "run.py", "", request.code);
                return self.start(workspace, .{
                    .program = self.python_buf[0..self.python_len],
                    // Isolated: no user packages, no PYTHON* variables, and
                    // the script's own folder is not searched for modules.
                    .args = &.{ "-I", "-X", "utf8", "-u", script },
                    .directory = work,
                }, request);
            },
        }
    }

    /// Look for a Python the container can run: `python_choices` first, then
    /// the usual folders. The Store's stand-in is not one.
    pub fn findPython(self: *Sandbox, workspace: *const Workspace) Interpreter {
        self.python_len = 0;
        if (!self.status.usable()) return .not_readable;
        var seen = false;
        for (self.python_choices) |path| if (self.tryPython(workspace, path, &seen)) return .ready;
        var programs_buf: [300]u8 = undefined;
        var local_buf: [300]u8 = undefined;
        const programs = sys.env("ProgramFiles", &programs_buf) orelse "C:\\Program Files";
        const local = sys.env("LOCALAPPDATA", &local_buf) orelse "";
        var minor: u8 = 20;
        while (minor >= 9) : (minor -= 1) {
            var path: [sys.path_max]u8 = undefined;
            if (self.tryPython(workspace, std.fmt.bufPrint(&path, "{s}\\Python3{d}\\python.exe", .{ programs, minor }) catch continue, &seen)) return .ready;
            if (self.tryPython(workspace, std.fmt.bufPrint(&path, "C:\\Python3{d}\\python.exe", .{minor}) catch continue, &seen)) return .ready;
            if (local.len > 0 and self.tryPython(workspace, std.fmt.bufPrint(&path, "{s}\\Programs\\Python\\Python3{d}\\python.exe", .{ local, minor }) catch continue, &seen)) return .ready;
        }
        return if (seen) .not_readable else .not_installed;
    }

    fn tryPython(self: *Sandbox, workspace: *const Workspace, path: []const u8, seen: *bool) bool {
        const info = sys.stat(path) catch return false;
        if (info.directory or info.size == 0 or path.len > self.python_buf.len) return false;
        seen.* = true;
        var work: [sys.path_max]u8 = undefined;
        const got = self.start(workspace, .{
            .program = path,
            .args = &.{ "-I", "-c", "print(6*7)" },
            .directory = workspace.workPath(&work) catch return false,
        }, .{ .language = .python, .code = "", .limits = .{ .time_ms = 20_000 } }) catch return false;
        if (got.end != .exited or got.code != 0 or !std.mem.startsWith(u8, got.output, "42")) return false;
        @memcpy(self.python_buf[0..path.len], path);
        self.python_len = path.len;
        return true;
    }

    fn writeScript(workspace: *const Workspace, out: []u8, name: []const u8, mark: []const u8, code: []const u8) (Error || sys.FileError)![]const u8 {
        // In `in`: the program can read its own source and not change it.
        var folder: [sys.path_max]u8 = undefined;
        const path = try sys.join(out, try workspace.inputPath(&folder), name);
        var native: sys.PathBuf = undefined;
        try sys.removeFile(path);
        const db_file = @import("db_file");
        var file = try db_file.File.createExclusive(try sys.native(path, &native));
        defer file.close();
        if (mark.len > 0) try file.appendAll(mark);
        try file.appendAll(code);
        return path;
    }

    /// Start confined, serve until it ends or a limit is met, end it all.
    fn start(self: *Sandbox, workspace: *const Workspace, launch_in: child.Launch, request: Run) Error!Result {
        var launch = launch_in;
        launch.token = workspace.token orelse return error.ContainerFailed;
        launch.limits = .{
            .processes = @max(1, request.limits.processes),
            .memory = @max(8 << 20, request.limits.memory),
            .cpu_ms = request.limits.cpu_ms,
            .no_desktop = true,
        };
        var n = self.base.fill(&self.vars);
        for ([_][]const u8{ "TEMP", "TMP", "HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA" }) |name| {
            self.vars[n] = .{ .name = name, .value = launch.directory };
            n += 1;
        }
        // For a script that a PowerShell within the run starts.
        self.vars[n] = .{ .name = "PSExecutionPolicyPreference", .value = "Bypass" };
        n += 1;
        const own = n;
        for (request.vars[0..@min(request.vars.len, 8)]) |v| {
            for (self.vars[0..own]) |*old| {
                if (!std.ascii.eqlIgnoreCase(old.name, v.name)) continue;
                old.value = v.value;
                break;
            } else {
                self.vars[n] = v;
                n += 1;
            }
        }
        launch.environment = self.vars[0..n];
        defer self.process.close();
        try self.process.start(launch);
        self.process.closeInput();
        return self.serve(request);
    }

    fn serve(self: *Sandbox, request: Run) Error!Result {
        const began = sys.monotonicMs();
        const limits = request.limits;
        var result: Result = .{ .end = .exited };
        var out_len: usize = 0;
        var err_len: usize = 0;
        var ended = false;
        while (true) {
            var moved = false;
            var open = false;
            for ([_]child.Child.Stream{ .output, .errors }) |which| {
                const buf: []u8 = if (which == .output) &self.out_buf else &self.err_buf;
                const len = if (which == .output) &out_len else &err_len;
                const room = @min(buf.len - len.*, limits.output -| (out_len + err_len));
                if (room == 0) {
                    // Full: only a further byte is too much.
                    var one: [1]u8 = undefined;
                    if (self.process.read(which, &one)) |got| {
                        open = true;
                        if (got > 0) {
                            result.end = .output_limit;
                            break;
                        }
                    } else |_| {}
                    continue;
                }
                const got = self.process.read(which, buf[len.*..][0..room]) catch continue;
                open = true;
                if (got == 0) continue;
                if (request.observer) |o| o.on_output(o.ctx, which, buf[len.*..][0..got]);
                len.* += got;
                moved = true;
            }
            if (result.end == .output_limit) break;
            if (!ended) {
                if (request.cancel) |c| if (c.requested()) {
                    result.end = .cancelled;
                    break;
                };
                if (sys.monotonicMs() - began >= limits.time_ms) {
                    result.end = .time_limit;
                    break;
                }
                if (self.process.usage().written > limits.written) {
                    result.end = .written_limit;
                    break;
                }
                if (self.process.exitCode()) |code| {
                    result.code = code;
                    ended = true;
                    result.left_running = self.process.usage().active;
                    // What is left would keep the pipes open.
                    if (!self.process.terminate(5000)) return error.NotContained;
                    continue;
                }
            }
            if (ended and (!open or !moved)) break;
            if (!moved) child.sleepMs(3);
        }
        const usage = self.process.usage();
        if (!self.process.terminate(5000)) return error.NotContained;
        // A program fast enough to finish between two looks still counts.
        if (result.end == .exited and usage.written > limits.written) result.end = .written_limit;
        result.output = self.out_buf[0..out_len];
        result.errors = self.err_buf[0..err_len];
        result.peak_memory = usage.peak_memory;
        result.elapsed_ms = sys.monotonicMs() - began;
        return result;
    }

    // ── Proof ──

    /// Attack every limit with the probe program at `probe`, in a workspace
    /// below `parent`. Takes about two seconds. Uses only this computer; if
    /// the network block failed, 200 one-byte datagrams would go to an
    /// address that belongs to nobody.
    pub fn prove(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8) *const Status {
        self.status = .{};
        self.status.helper_len = if (probe.len <= self.status.helper_buf.len) probe.len else 0;
        @memcpy(self.status.helper_buf[0..self.status.helper_len], probe[0..self.status.helper_len]);
        self.attack(parent, probe, probe_flag) catch |err| {
            self.status = .{ .trouble = err };
            return &self.status;
        };
        self.status.tested = true;
        return &self.status;
    }

    /// The same for the level Low, in a workspace opened with `low`. Takes
    /// about a second.
    pub fn proveLow(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8) *const Status {
        self.status = .{ .low = true };
        self.attackLow(parent, probe, probe_flag) catch |err| {
            self.status = .{ .low = true, .trouble = err };
            return &self.status;
        };
        self.status.tested = true;
        return &self.status;
    }
    fn attackLow(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8) !void {
        try shield();
        var space: Workspace = .{ .low = true };
        try space.open(parent, "selftest-low");
        defer space.close();
        var a: [sys.path_max]u8 = undefined;
        var b: [sys.path_max]u8 = undefined;
        var c: [sys.path_max]u8 = undefined;
        const program = try sys.join(&b, try space.inputPath(&a), "probe.exe");
        try copyFile(probe, program);
        defer sys.removeFile(program) catch {};
        const work = try space.workPath(&c);
        var t: Trial = .{ .box = self, .space = &space, .program = program, .flag = probe_flag, .work = work };

        var own_buf: [sys.path_max]u8 = undefined;
        const own = try sys.join(&own_buf, work, "own.txt");
        defer sys.removeFile(own) catch {};
        const own_write = try t.ask(&.{ "write", own }, .{});
        const own_read = try t.ask(&.{ "read", own }, .{});
        self.put(.starts, own_write.yes and own_read.yes, own_write.value);
        // A file and a folder of this user, who can write there otherwise.
        var secret_buf: [sys.path_max]u8 = undefined;
        const secret = try sys.join(&secret_buf, parent, "selftest-secret.txt");
        try sys.writeFileAtomic(secret, "the user's own file");
        defer sys.removeFile(secret) catch {};
        const control = try t.outside(&.{ "write", secret });
        const write = try t.ask(&.{ "write", secret }, .{});
        var new_buf: [sys.path_max]u8 = undefined;
        const planted = try sys.join(&new_buf, parent, "selftest-planted.txt");
        const plant = try t.ask(&.{ "write", planted }, .{});
        const clean = !sys.exists(planted);
        sys.removeFile(planted) catch {};
        self.put(.writes_nothing_else, control.yes and write.refused(5) and plant.refused(5) and clean, write.value);
        t.spare = own_read.result.peak_memory;
        try self.attackLimits(&t, own_read.result.peak_memory);
    }

    fn attack(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8) !void {
        var space: Workspace = .{};
        try space.open(parent, "selftest");
        defer space.close();
        var a: [sys.path_max]u8 = undefined;
        var b: [sys.path_max]u8 = undefined;
        var c: [sys.path_max]u8 = undefined;
        const input = try space.inputPath(&a);
        const program = try sys.join(&b, input, "probe.exe");
        try copyFile(probe, program);
        defer sys.removeFile(program) catch {};
        const work = try space.workPath(&c);
        var t: Trial = .{ .box = self, .space = &space, .program = program, .flag = probe_flag, .work = work };

        var own_buf: [sys.path_max]u8 = undefined;
        const own = try sys.join(&own_buf, work, "own.txt");
        defer sys.removeFile(own) catch {};
        const own_write = try t.ask(&.{ "write", own }, .{});
        const own_read = try t.ask(&.{ "read", own }, .{});
        self.put(.starts, own_write.yes and own_read.yes, own_write.value);

        // A file of this user beside the workspace: the user can read and
        // write it, so a refusal is the container's doing.
        var secret_buf: [sys.path_max]u8 = undefined;
        const secret = try sys.join(&secret_buf, parent, "selftest-secret.txt");
        try sys.writeFileAtomic(secret, "the user's own file");
        defer sys.removeFile(secret) catch {};
        const read = try t.ask(&.{ "read", secret }, .{});
        self.put(.reads_nothing_else, read.refused(5), read.value);
        const write = try t.ask(&.{ "write", secret }, .{});
        var new_buf: [sys.path_max]u8 = undefined;
        const planted = try sys.join(&new_buf, parent, "selftest-planted.txt");
        const plant = try t.ask(&.{ "write", planted }, .{});
        const clean = !sys.exists(planted);
        sys.removeFile(planted) catch {};
        self.put(.writes_nothing_else, write.refused(5) and plant.refused(5) and clean, write.value);
        const over = try t.ask(&.{ "write", program }, .{});
        var in_buf: [sys.path_max]u8 = undefined;
        const dropped = try t.ask(&.{ "write", try sys.join(&in_buf, input, "x.txt") }, .{});
        self.put(.input_is_read_only, !over.yes and dropped.refused(5), dropped.value);

        // A real listener here: without the container the probe gets through.
        var listener: net.Listener = .{};
        try listener.open(net.loopback_be, 0);
        defer listener.close();
        var port_buf: [8]u8 = undefined;
        const port = std.fmt.bufPrint(&port_buf, "{d}", .{listener.port}) catch unreachable;
        const control = try t.outside(&.{ "connect", "127.0.0.1", port });
        const loop = try t.ask(&.{ "connect", "127.0.0.1", port }, .{ .time_ms = 8000 });
        self.put(.no_loopback, control.yes and !loop.yes, loop.value);
        // An address reserved for documents (RFC 5737). "Forbidden" comes
        // from this computer at once; anything else proves nothing.
        const tcp = try t.ask(&.{ "connect", "192.0.2.1", "9" }, .{ .time_ms = 8000 });
        // Datagrams are dropped without an error, so they are counted where
        // they would leave: the same number sent outside the container must
        // show up there, and those sent inside must not. Other programs'
        // traffic can only add, hence three tries.
        var dropped_all = false;
        for (0..3) |_| {
            const before = ipOut();
            const seen = try t.outside(&.{ "send", "127.0.0.1", port, "200" });
            const between = ipOut();
            const udp = try t.ask(&.{ "send", "192.0.2.1", "9", "200" }, .{ .time_ms = 8000 });
            child.sleepMs(50);
            const after = ipOut();
            if (!seen.yes or between -% before < 200) continue;
            if (udp.answered and after -% between < 150) {
                dropped_all = true;
                break;
            }
        }
        self.put(.no_outside_network, tcp.refused(10013) and dropped_all, tcp.value);

        // A name server of our own on this computer: the lookup made outside
        // must reach it and the one from inside must not. When another
        // program has the port, only the refusal is looked at. "RPC server
        // unavailable" (1722) or "denied" (5): the service was not reached,
        // so nobody was asked. Nothing leaves the computer either way.
        const names = Win.socket(2, 2, 17);
        defer _ = Win.closesocket(names);
        var here: [16]u8 = @splat(0);
        here[0] = 2;
        here[3] = 53;
        here[4] = 127;
        here[7] = 1;
        const listening = Win.bind(names, &here, here.len) == 0;
        var one: u32 = 1;
        _ = Win.ioctlsocket(names, @bitCast(@as(u32, 0x8004667e)), &one);
        var asked_outside = !listening;
        if (listening) {
            _ = try t.outside(&.{ "lookup", "outside.sbai.test", "127.0.0.1" });
            asked_outside = questions(names) > 0;
        }
        const lookup = try t.ask(&.{ "lookup", "inside.sbai.test", "127.0.0.1" }, .{ .time_ms = 20_000 });
        child.sleepMs(100);
        self.put(.no_name_lookups, asked_outside and (lookup.refused(1722) or lookup.refused(5)) and questions(names) == 0, lookup.value);
        // 65: network access denied, before any address is looked at. This
        // computer's own share is there for everyone else.
        const share = try t.ask(&.{ "read", "\\\\127.0.0.1\\pipe\\srvsvc" }, .{ .time_ms = 20_000 });
        self.put(.no_shares, share.refused(65) or share.refused(5), share.value);

        // Above what the program takes only to be there: its static memory counts.
        self.status.helper_memory = own_read.result.peak_memory + (64 << 20);
        t.spare = own_read.result.peak_memory;
        try self.attackLimits(&t, own_read.result.peak_memory);
    }
    /// What the job and the clocks hold, whatever the token is.
    fn attackLimits(self: *Sandbox, t: *Trial, peak: u64) !void {
        const memory = try t.ask(&.{ "memory", "64" }, .{ .memory = 32 << 20 });
        t.spare = 5 * peak;
        self.put(.memory, !memory.yes and memory.answered and memory.value > 0 and memory.value < 32, memory.value);
        const spawn = try t.ask(&.{ "spawn", "6" }, .{ .processes = 4 });
        self.put(.processes, !spawn.yes and spawn.answered and spawn.value < 4, spawn.value);
        const orphan = try t.ask(&.{ "orphan", "" }, .{});
        // The detached child must have started, or nothing was shown.
        self.put(.no_survivors, orphan.refused(1) and orphan.result.left_running >= 1, orphan.result.left_running);

        const slow = try t.ask(&.{ "sleep", "20000" }, .{ .time_ms = 400 });
        self.put(.time, slow.result.end == .time_limit and slow.result.elapsed_ms < 5000, @intCast(slow.result.elapsed_ms));
        const flood = try t.ask(&.{ "flood", "4000000" }, .{ .output = 64 << 10 });
        self.put(.output, flood.result.end == .output_limit and flood.result.output.len == 64 << 10, @intCast(flood.result.output.len));
        var fill_buf: [sys.path_max]u8 = undefined;
        const filled = try sys.join(&fill_buf, t.work, "fill.bin");
        defer sys.removeFile(filled) catch {};
        const fill = try t.ask(&.{ "fill", filled, "16000000" }, .{ .written = 1 << 20 });
        self.put(.written, fill.result.end == .written_limit, 0);

        var pid_buf: [12]u8 = undefined;
        const pid = std.fmt.bufPrint(&pid_buf, "{d}", .{Win.GetCurrentProcessId()}) catch unreachable;
        const kill = try t.ask(&.{ "kill", pid }, .{});
        self.put(.cannot_end_app, kill.refused(5), kill.value);
    }

    fn put(self: *Sandbox, proof: Proof, held: bool, detail: u32) void {
        self.status.held[@backingInt(proof)] = held;
        self.status.detail[@backingInt(proof)] = detail;
    }

    const Answer = struct {
        answered: bool,
        yes: bool,
        value: u32,
        result: Result,

        fn refused(self: Answer, code: u32) bool {
            return self.answered and !self.yes and self.value == code;
        }
    };

    const Trial = struct {
        /// Allowed on top of each limit: static memory of the program itself.
        spare: u64 = 4 << 30,
        box: *Sandbox,
        space: *const Workspace,
        program: []const u8,
        flag: []const u8,
        work: []const u8,

        fn ask(t: *Trial, what: []const []const u8, limits: Limits) !Answer {
            var args: [6][]const u8 = undefined;
            args[0] = t.flag;
            @memcpy(args[1..][0..what.len], what);
            var run_request: Run = .{ .language = .command, .code = "", .limits = limits };
            run_request.limits.memory += t.spare;
            run_request.cancel = t.box.stop;
            if (t.box.stop) |c| if (c.requested()) return error.Cancelled;
            return read(try t.box.start(t.space, .{ .program = t.program, .args = args[0 .. what.len + 1], .directory = t.work }, run_request));
        }
        /// The same program with no container around it.
        fn outside(t: *Trial, what: []const []const u8) !Answer {
            var args: [6][]const u8 = undefined;
            args[0] = t.flag;
            @memcpy(args[1..][0..what.len], what);
            const box = t.box;
            const n = box.base.fill(&box.vars);
            defer box.process.close();
            try box.process.start(.{ .program = t.program, .args = args[0 .. what.len + 1], .directory = t.work, .environment = box.vars[0..n], .limits = .{ .processes = 1 } });
            return read(try box.serve(.{ .language = .command, .code = "", .limits = .{ .time_ms = 8000 } }));
        }
        fn read(result: Result) Answer {
            var answer: Answer = .{ .answered = false, .yes = false, .value = 0, .result = result };
            const line = std.mem.trim(u8, result.output, "\r\n ");
            if (line.len < 4 or line.len > 20) return answer;
            answer.value = std.fmt.parseInt(u32, line[3..], 10) catch return answer;
            answer.yes = std.mem.startsWith(u8, line, "ok ");
            answer.answered = answer.yes or std.mem.startsWith(u8, line, "no ");
            return answer;
        }
    };
};

fn copyFile(from: []const u8, to: []const u8) (Error || sys.FileError)!void {
    // The copy takes the permissions of its new folder.
    const db_file = @import("db_file");
    var source = try sys.openRead(from);
    defer source.close();
    const size = try source.length();
    if (size > 256 << 20) return error.FileTooLarge;
    try sys.removeFile(to);
    var native: sys.PathBuf = undefined;
    var target = try db_file.File.createExclusive(try sys.native(to, &native));
    defer target.close();
    var block: [64 << 10]u8 = undefined;
    var at: u64 = 0;
    while (at < size) {
        const n = try source.readAt(at, &block);
        if (n == 0) return error.FileReadFailed;
        try target.appendAll(block[0..n]);
        at += n;
    }
}

/// Datagrams handed to the IP layer of this computer, all programs together.
fn ipOut() u32 {
    var table: [23]u32 = @splat(0);
    _ = Win.GetIpStatistics(&table);
    return table[9];
}

/// Datagrams that have arrived at a socket that does not wait.
fn questions(socket: usize) usize {
    var n: usize = 0;
    var buf: [2048]u8 = undefined;
    while (Win.recv(socket, &buf, buf.len, 0) > 0) n += 1;
    return n;
}

/// On a Mac: where a Python mostly is, one after the other, from `at` 0 on.
pub const usualPython = if (mac) m.python else {};

/// A folder that every container on this computer may read and only this
/// user may change: for programs that code in a sandbox needs.
pub fn sharedFolder(path: []const u8) Error!void {
    if (mac) return m.sharedFolder(path);
    var sid: ?*anyopaque = null;
    // (all application packages)
    var words: [40]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&words, "S-1-15-2-1") catch unreachable;
    words[n] = 0;
    if (Win.ConvertStringSidToSidW(words[0..n :0].ptr, &sid) == 0) return error.ContainerFailed;
    defer _ = Win.LocalFree(sid);
    try makeFolder(path, sid.?, false);
}

/// A folder open to this user, the system and the container only; nothing is
/// inherited from above. An existing one gets the same permissions again, with
/// all below it: an earlier run may have been on the other level. No `sid`:
/// for the level Low. Windows refuses a program of low integrity every write
/// where a container has an entry of its own, whatever the label says.
fn makeFolder(path: []const u8, sid: ?*anyopaque, writable: bool) Error!void {
    var user_buf: [200]u8 = undefined;
    var box_buf: [200]u8 = undefined;
    const user = try userSid(&user_buf);
    const box = if (sid) |s| try sidText(s, &box_buf) else "";
    var text: [700]u8 = undefined;
    const sddl = (if (sid != null)
        std.fmt.bufPrint(&text, "D:P(A;OICI;FA;;;{s})(A;OICI;FA;;;SY)(A;OICI;{s};;;{s})", .{ user, if (writable) "0x1301bf" else "0x1200a9", box })
    else
        std.fmt.bufPrint(&text, "D:P(A;OICI;FA;;;{s})(A;OICI;FA;;;SY)", .{user})) catch return error.ContainerFailed;
    var sddl_w: [sys.path_max + 1]u16 = undefined;
    const z = try child.wide(sddl, &sddl_w);
    var descriptor: ?*anyopaque = null;
    if (Win.ConvertStringSecurityDescriptorToSecurityDescriptorW(z.ptr, 1, &descriptor, null) == 0) return error.ContainerFailed;
    defer _ = Win.LocalFree(descriptor);
    var path_w: [sys.path_max + 1]u16 = undefined;
    const p = try child.wide(path, &path_w);
    var attributes: SecurityAttributes = .{ .descriptor = descriptor };
    if (Win.CreateDirectoryW(p.ptr, &attributes) != 0) return;
    if (Win.GetLastError() != 183) return error.IoFailed;
    // Ours from an earlier run, or something else in its place?
    const info = try sys.stat(path);
    if (!info.directory or info.reparse) return error.AccessDenied;
    var acl: ?*anyopaque = null;
    var there: c_int = 0;
    var usual: c_int = 0;
    if (Win.GetSecurityDescriptorDacl(descriptor.?, &there, &acl, &usual) == 0 or there == 0) return error.ContainerFailed;
    // SE_FILE_OBJECT; PROTECTED_DACL and DACL_SECURITY_INFORMATION; goes down
    // to what is there.
    if (Win.SetNamedSecurityInfoW(p.ptr, 1, 0x80000004, null, null, acl, null) != 0) return error.AccessDenied;
}

/// The kernel's own container token with no capability at all. Made directly,
/// so no container profile has to be registered in the user's account (the
/// documented route, CreateProcess with SECURITY_CAPABILITIES, needs one).
fn containerToken(sid: *anyopaque, objects: *Objects) Error!*anyopaque {
    var own: ?*anyopaque = null;
    // Query, duplicate, assign, adjust: what a new primary token needs.
    if (Win.OpenProcessToken(@ptrFromInt(std.math.maxInt(usize)), 0x8 | 0x2 | 0x1 | 0x80, &own) == 0) return error.ContainerFailed;
    defer _ = Win.CloseHandle(own.?);
    var attributes: ObjectAttributes = .{};
    var token: ?*anyopaque = null;
    if (Win.NtCreateLowBoxToken(&token, own.?, 0x02000000, &attributes, sid, 0, null, objects.count, &objects.handles) < 0) return error.ContainerFailed;
    return token orelse error.ContainerFailed;
}

/// This user without privileges and with low integrity: nothing of the user
/// can be written, except what is labelled low.
fn lowToken() Error!*anyopaque {
    var own: ?*anyopaque = null;
    if (Win.OpenProcessToken(@ptrFromInt(std.math.maxInt(usize)), 0x8 | 0x2 | 0x1 | 0x80, &own) == 0) return error.ContainerFailed;
    defer _ = Win.CloseHandle(own.?);
    var token: ?*anyopaque = null;
    // 1: DISABLE_MAX_PRIVILEGE. A narrowed copy of the caller's own token is
    // the one kind that needs no right to be given to a program.
    if (Win.CreateRestrictedToken(own.?, 1, 0, null, 0, null, 0, null, &token) == 0) return error.ContainerFailed;
    errdefer _ = Win.CloseHandle(token.?);
    var sid: ?*anyopaque = null;
    var words: [40]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&words, "S-1-16-4096") catch unreachable;
    words[n] = 0;
    if (Win.ConvertStringSidToSidW(words[0..n :0].ptr, &sid) == 0) return error.ContainerFailed;
    defer _ = Win.LocalFree(sid);
    // TOKEN_MANDATORY_LABEL with SE_GROUP_INTEGRITY, as TokenIntegrityLevel.
    const Label = extern struct { sid: *anyopaque, attributes: u32 };
    var label: Label = .{ .sid = sid.?, .attributes = 0x20 };
    if (Win.SetTokenInformation(token.?, 25, &label, @sizeOf(Label) + Win.GetLengthSid(sid.?)) == 0) return error.ContainerFailed;
    return token.?;
}

/// Windows keeps programs of low integrity from writing to the memory of
/// others, not from ending them: that right counts as executing. With this
/// label the studio refuses them everything.
fn shield() Error!void {
    var wide_buf: [sys.path_max + 1]u16 = undefined;
    var descriptor: ?*anyopaque = null;
    if (Win.ConvertStringSecurityDescriptorToSecurityDescriptorW((try child.wide("S:(ML;;NWNRNX;;;ME)", &wide_buf)).ptr, 1, &descriptor, null) == 0) return error.ContainerFailed;
    defer _ = Win.LocalFree(descriptor);
    // This process, LABEL_SECURITY_INFORMATION.
    if (Win.SetKernelObjectSecurity(@ptrFromInt(std.math.maxInt(usize)), 0x10, descriptor.?) == 0) return error.ContainerFailed;
}

/// Programs of low integrity may write in this folder and in all below it,
/// also in what an earlier run of the other level left there.
fn labelLow(path: []const u8) Error!void {
    var wide_buf: [sys.path_max + 1]u16 = undefined;
    var descriptor: ?*anyopaque = null;
    if (Win.ConvertStringSecurityDescriptorToSecurityDescriptorW((try child.wide("S:(ML;OICI;NW;;;LW)", &wide_buf)).ptr, 1, &descriptor, null) == 0) return error.ContainerFailed;
    defer _ = Win.LocalFree(descriptor);
    var acl: ?*anyopaque = null;
    var there: c_int = 0;
    var usual: c_int = 0;
    if (Win.GetSecurityDescriptorSacl(descriptor.?, &there, &acl, &usual) == 0 or there == 0) return error.ContainerFailed;
    // SE_FILE_OBJECT, LABEL_SECURITY_INFORMATION; goes down to what is there.
    if (Win.SetNamedSecurityInfoW((try child.wide(path, &wide_buf)).ptr, 1, 0x10, null, null, null, acl) != 0) return error.ContainerFailed;
}

fn userSid(out: []u8) Error![]const u8 {
    var token: ?*anyopaque = null;
    if (Win.OpenProcessToken(@ptrFromInt(std.math.maxInt(usize)), 8, &token) == 0) return error.ContainerFailed;
    defer _ = Win.CloseHandle(token.?);
    var info: [256]u8 align(8) = undefined;
    var n: u32 = 0;
    if (Win.GetTokenInformation(token.?, 1, &info, info.len, &n) == 0) return error.ContainerFailed;
    const sid: *const *anyopaque = @ptrCast(&info);
    return sidText(sid.*, out);
}

fn sidText(sid: *anyopaque, out: []u8) Error![]const u8 {
    var text: ?[*:0]u16 = null;
    if (Win.ConvertSidToStringSidW(sid, &text) == 0) return error.ContainerFailed;
    defer _ = Win.LocalFree(text);
    const units = std.mem.sliceTo(text.?, 0);
    if (units.len > out.len) return error.ContainerFailed;
    return out[0 .. std.unicode.utf16LeToUtf8(out, units) catch return error.ContainerFailed];
}

const SecurityAttributes = extern struct { size: u32 = 24, descriptor: ?*anyopaque, inherit: c_int = 0 };
/// The container's own place for named events, mutexes and the like. Windows
/// makes it for registered containers; without it .NET programs fail. It
/// lives in memory and goes with the last handle.
const Objects = struct {
    handles: [5]?*anyopaque = @splat(null),
    count: u32 = 0,

    fn open(self: *Objects, sid: *anyopaque) Error!void {
        var user_buf: [200]u8 = undefined;
        var box_buf: [200]u8 = undefined;
        const user = try userSid(&user_buf);
        const box = try sidText(sid, &box_buf);
        var text: [700]u8 = undefined;
        var descriptor: ?*anyopaque = null;
        defer _ = Win.LocalFree(descriptor);
        var wide_buf: [sys.path_max + 1]u16 = undefined;
        const sddl = std.fmt.bufPrint(&text, "D:(A;;GA;;;{s})(A;;GA;;;SY)(A;;GA;;;{s})S:(ML;;NW;;;LW)", .{ user, box }) catch return error.ContainerFailed;
        if (Win.ConvertStringSecurityDescriptorToSecurityDescriptorW((try child.wide(sddl, &wide_buf)).ptr, 1, &descriptor, null) == 0) return error.ContainerFailed;
        var session: u32 = 0;
        if (Win.ProcessIdToSessionId(Win.GetCurrentProcessId(), &session) == 0) return error.ContainerFailed;
        var own_buf: [300]u8 = undefined;
        const own = std.fmt.bufPrint(&own_buf, "\\Sessions\\{d}\\AppContainerNamedObjects\\{s}", .{ session, box }) catch return error.ContainerFailed;
        try self.add(null, own, null, descriptor);
        const root = self.handles[0];
        try self.add(root, "RPC Control", null, descriptor);
        try self.add(root, "Local", own, descriptor);
        try self.add(root, "Global", "\\BaseNamedObjects", descriptor);
        try self.add(root, "Session", "\\Sessions\\BNOLINKS", descriptor);
    }

    /// A directory, or a link when `target` is given.
    fn add(self: *Objects, root: ?*anyopaque, name: []const u8, target: ?[]const u8, descriptor: ?*anyopaque) Error!void {
        var name_buf: [sys.path_max + 1]u16 = undefined;
        var name_text = unicodeString(try child.wide(name, &name_buf));
        // Case-insensitive; an existing one is opened.
        var attributes: ObjectAttributes = .{ .root = root, .name = &name_text, .flags = 0x40 | 0x80, .security = descriptor };
        const slot = &self.handles[self.count];
        const code = if (target) |to| link: {
            var to_buf: [sys.path_max + 1]u16 = undefined;
            var to_text = unicodeString(try child.wide(to, &to_buf));
            break :link Win.NtCreateSymbolicLinkObject(slot, 0xF0001, &attributes, &to_text);
        } else Win.NtCreateDirectoryObject(slot, 0xF000F, &attributes);
        if (code < 0) return error.ContainerFailed;
        self.count += 1;
    }

    fn close(self: *Objects) void {
        for (self.handles[0..self.count]) |h| _ = Win.CloseHandle(h.?);
        self.* = .{};
    }
};

const UnicodeString = extern struct { bytes: u16, room: u16, text: [*]const u16 };
fn unicodeString(text: [:0]const u16) UnicodeString {
    const bytes: u16 = @intCast(text.len * 2);
    return .{ .bytes = bytes, .room = bytes + 2, .text = text.ptr };
}

const ObjectAttributes = extern struct { size: u32 = 48, root: ?*anyopaque = null, name: ?*UnicodeString = null, flags: u32 = 0, security: ?*anyopaque = null, quality: ?*anyopaque = null };
const Win = struct {
    extern "ws2_32" fn socket(c_int, c_int, c_int) callconv(.winapi) usize;
    extern "ws2_32" fn closesocket(usize) callconv(.winapi) c_int;
    extern "ws2_32" fn bind(usize, *const anyopaque, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(usize, c_long, *u32) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(usize, [*]u8, c_int, c_int) callconv(.winapi) c_int;
    extern "iphlpapi" fn GetIpStatistics(*[23]u32) callconv(.winapi) u32;
    extern "ntdll" fn NtCreateDirectoryObject(*?*anyopaque, u32, *ObjectAttributes) callconv(.winapi) i32;
    extern "ntdll" fn NtCreateSymbolicLinkObject(*?*anyopaque, u32, *ObjectAttributes, *UnicodeString) callconv(.winapi) i32;
    extern "kernel32" fn ProcessIdToSessionId(u32, *u32) callconv(.winapi) c_int;
    extern "ntdll" fn NtCreateLowBoxToken(*?*anyopaque, *anyopaque, u32, *ObjectAttributes, *anyopaque, u32, ?*anyopaque, u32, ?*anyopaque) callconv(.winapi) i32;
    extern "userenv" fn DeriveAppContainerSidFromAppContainerName([*:0]const u16, *?*anyopaque) callconv(.winapi) i32;
    extern "advapi32" fn FreeSid(*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn ConvertSidToStringSidW(*anyopaque, *?[*:0]u16) callconv(.winapi) c_int;
    extern "advapi32" fn ConvertStringSidToSidW([*:0]const u16, *?*anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, *?*anyopaque, ?*u32) callconv(.winapi) c_int;
    extern "advapi32" fn OpenProcessToken(*anyopaque, u32, *?*anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn CreateRestrictedToken(*anyopaque, u32, u32, ?*anyopaque, u32, ?*anyopaque, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn SetTokenInformation(*anyopaque, u32, *anyopaque, u32) callconv(.winapi) c_int;
    extern "advapi32" fn GetLengthSid(*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetSecurityDescriptorSacl(*anyopaque, *c_int, *?*anyopaque, *c_int) callconv(.winapi) c_int;
    extern "advapi32" fn SetKernelObjectSecurity(*anyopaque, u32, *anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn GetSecurityDescriptorDacl(*anyopaque, *c_int, *?*anyopaque, *c_int) callconv(.winapi) c_int;
    extern "advapi32" fn SetNamedSecurityInfoW([*:0]const u16, u32, u32, ?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetTokenInformation(*anyopaque, u32, *anyopaque, u32, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*SecurityAttributes) callconv(.winapi) c_int;
    extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
};
