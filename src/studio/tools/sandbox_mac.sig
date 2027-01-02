//! Running a model's code on macOS without giving it the computer: what
//! sandbox.sig is on Windows, with the same names.
//!
//! A run is started through macOS' own /usr/bin/sandbox-exec with a profile
//! written here for that run. The profile denies everything and then opens:
//! starting programs, reading the system and the usual places of tools,
//! reading the run's `in` folder, and reading and writing its `work` folder.
//! No network, no name lookups, no keychain, no messages to other programs,
//! nothing of the person's own folders. Every program the run starts is under
//! the same profile; macOS has no way to leave it.
//!
//! The profile knows nothing of amounts. Memory, number of programs,
//! processor time and bytes written are watched by child_mac.sig and the run
//! is ended when it goes over one of them; what it writes is also measured in
//! its folder twice a second. So a fast program can overshoot for some
//! milliseconds; no single file grows over the limit.
//!
//! Nothing is taken on trust: `prove` attacks each limit on this Mac with
//! sandbox_probe.sig and `run` refuses until every one of them held. There is
//! no setting to skip that.
//!
//! The level Low opens reading (but not the places with keys) and the
//! network. Writing outside, the keychain and other programs stay closed.
//!
//! sandbox-exec is marked as deprecated by Apple and is in every macOS so
//! far. If it goes, `prove` fails, and no code runs.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const common = @import("sandbox.sig");
const child = @import("child_mac.sig");
const sys = services.sys;
const net = services.net_socket;

const Proof = common.Proof;
const Status = common.Status;
const Limits = common.Limits;
const Error = common.Error;
const Result = common.Result;
const Run = common.Run;
const Cancel = common.Cancel;
const Interpreter = common.Interpreter;

const runner = "/usr/bin/sandbox-exec";
const shell = "/bin/zsh";
/// Programs a run finds by name. Not the person's own PATH: what lies in
/// their folders can not be read anyway, and its names are not told.
const search = "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";

/// One chat's private folder: `work` (the program's own) and `in` (copies of
/// granted files, read-only to it).
pub const Workspace = struct {
    path_buf: [sys.path_max]u8 = undefined,
    path_len: usize = 0,
    /// The same folder by its real name, as the profile needs it: /var is a
    /// link to /private/var.
    real_buf: [sys.path_max]u8 = undefined,
    real_len: usize = 0,
    /// Set before `open`: for a sandbox whose status is `low`.
    low: bool = false,

    pub fn open(self: *Workspace, parent: []const u8, name: []const u8) Error!void {
        if (name.len == 0 or name.len > 40) return error.BadName;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.BadName;
        if (parent.len == 0 or parent[0] != '/' or !plain(parent)) return error.BadName;
        self.close();
        errdefer self.close();
        self.path_len = (try sys.join(&self.path_buf, parent, name)).len;
        try sys.makeDirs(parent);
        try own(self.path());
        var buf: [sys.path_max]u8 = undefined;
        try own(try self.workPath(&buf));
        try own(try self.inputPath(&buf));
        self.real_len = (realPath(self.path(), &self.real_buf) orelse return error.ContainerFailed).len;
        if (!plain(self.real())) return error.BadName;
    }
    /// The folder of this user alone. A link in its place is not it.
    fn own(folder: []const u8) Error!void {
        try sys.makeDirs(folder);
        const info = try sys.stat(folder);
        if (!info.directory or info.reparse) return error.AccessDenied;
        var z: [sys.path_max + 1]u8 = undefined;
        if (std.c.chmod(terminated(folder, &z) orelse return error.BadName, 0o700) != 0) return error.AccessDenied;
    }

    pub fn path(self: *const Workspace) []const u8 {
        return self.path_buf[0..self.path_len];
    }
    fn real(self: *const Workspace) []const u8 {
        return self.real_buf[0..self.real_len];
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
        self.real_len = 0;
    }
};

/// Large (about 2.6 MB with the output buffers): static storage. One run at
/// a time; use several for parallel chats.
pub const Sandbox = struct {
    status: Status = .{},
    process: child.Child = .{},
    base: child.Base = .{},
    vars: [48]child.Var = undefined,
    out_buf: [1 << 20]u8 = undefined,
    err_buf: [1 << 20]u8 = undefined,
    python_buf: [sys.path_max]u8 = undefined,
    python_len: usize = 0,
    /// Folders of that Python that lie in the person's own: readable then.
    python_open: [2][sys.path_max]u8 = undefined,
    python_open_len: [2]usize = @splat(0),
    /// Full paths the user chose, tried before the usual folders.
    python_choices: []const []const u8 = &.{},
    /// Ends `prove` early; the test has not been passed then.
    stop: ?*const Cancel = null,
    profile: [24 << 10]u8 = undefined,
    /// The limit that ended the last run.
    over: child.Over = .nothing,

    /// Run code in `workspace`. Blocks; use a tool thread. The output is
    /// valid until the next run.
    pub fn run(self: *Sandbox, workspace: *const Workspace, request: Run) (Error || sys.FileError)!Result {
        if (!self.status.usable() or self.status.low != workspace.low) return error.NotProven;
        var work_buf: [sys.path_max]u8 = undefined;
        const work = try workspace.workPath(&work_buf);
        var script_buf: [sys.path_max]u8 = undefined;
        switch (request.language) {
            // Both are zsh here; only Windows has two kinds of shell.
            .command, .powershell => {
                if (request.code.len > 256 << 10) return error.CodeTooLong;
                const script = try writeScript(workspace, &script_buf, "run.zsh", request.code);
                // (-f: no start files; this folder is its home)
                return self.start(workspace, .{ .program = shell, .args = &.{ "-f", script }, .directory = work }, request);
            },
            .python => {
                if (self.python_len == 0) return switch (self.findPython(workspace)) {
                    .ready => self.run(workspace, request),
                    .not_installed => error.NotInstalled,
                    .not_readable => error.NotReadable,
                };
                const script = try writeScript(workspace, &script_buf, "run.py", request.code);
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

    /// Look for a Python that runs in the sandbox: `python_choices` first,
    /// then the usual places. Apple's /usr/bin/python3 is not asked: without
    /// the developer tools it only opens a window that offers them.
    pub fn findPython(self: *Sandbox, workspace: *const Workspace) Interpreter {
        self.python_len = 0;
        self.python_open_len = @splat(0);
        if (!self.status.usable()) return .not_readable;
        var seen = false;
        for (self.python_choices) |path| if (self.tryPython(workspace, path, &seen)) return .ready;
        var at: usize = 0;
        var buf: [sys.path_max]u8 = undefined;
        while (python(&at, &buf)) |path| if (self.tryPython(workspace, path, &seen)) return .ready;
        return if (seen) .not_readable else .not_installed;
    }

    fn tryPython(self: *Sandbox, workspace: *const Workspace, path: []const u8, seen: *bool) bool {
        if (path.len == 0 or path[0] != '/' or !plain(path)) return false;
        const info = sys.stat(path) catch return false;
        if (info.directory or info.size == 0) return false;
        if (std.mem.eql(u8, path, "/usr/bin/python3")) return false;
        seen.* = true;
        var real_buf: [sys.path_max]u8 = undefined;
        const real = realPath(path, &real_buf) orelse return false;
        self.python_open_len = @splat(0);
        // A virtual environment is known by where it is started; any other
        // Python is started where it really lies.
        const around = above(above(path));
        var program = real;
        if (holds(around, "pyvenv.cfg")) {
            program = path;
            var around_buf: [sys.path_max]u8 = undefined;
            if (!self.openFor(0, realPath(around, &around_buf) orelse return false)) return false;
        }
        if (!self.openFor(1, above(above(real)))) return false;
        if (program.len > self.python_buf.len) return false;
        var work: [sys.path_max]u8 = undefined;
        const got = self.start(workspace, .{
            .program = program,
            .args = &.{ "-I", "-c", "print(6*7)" },
            .directory = workspace.workPath(&work) catch return false,
        }, .{ .language = .python, .code = "", .limits = .{ .time_ms = 20_000 } }) catch return false;
        if (got.end != .exited or got.code != 0 or !std.mem.startsWith(u8, got.output, "42")) return false;
        @memcpy(self.python_buf[0..program.len], program);
        self.python_len = program.len;
        return true;
    }
    /// Lets the next runs read `folder`, if it lies among the person's own
    /// files and is a Python and no more than that.
    fn openFor(self: *Sandbox, i: usize, folder: []const u8) bool {
        for (tool_places) |place| if (within(folder, place)) return true;
        var home_buf: [sys.path_max]u8 = undefined;
        const mine = child.home(&home_buf);
        // Not the home folder or one above it, nor a folder just below it
        // that other things lie in too ("~/.local").
        if (folder.len < 2 or within(mine, folder) or std.mem.eql(u8, above(folder), mine)) {
            if (!holds(folder, "pyvenv.cfg")) return false;
            if (within(mine, folder)) return false;
        }
        for (key_places) |name| {
            var key_buf: [sys.path_max]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{s}/{s}", .{ mine, name }) catch return false;
            if (within(key, folder) or within(folder, key)) return false;
        }
        if (folder.len > sys.path_max) return false;
        @memcpy(self.python_open[i][0..folder.len], folder);
        self.python_open_len[i] = folder.len;
        return true;
    }

    fn writeScript(workspace: *const Workspace, out: []u8, name: []const u8, code: []const u8) (Error || sys.FileError)![]const u8 {
        // In `in`: the program can read its own source and not change it.
        var folder: [sys.path_max]u8 = undefined;
        const path = try sys.join(out, try workspace.inputPath(&folder), name);
        try sys.writeFileAtomic(path, code);
        return path;
    }

    /// Start confined, serve until it ends or a limit is met, end it all.
    fn start(self: *Sandbox, workspace: *const Workspace, launch: child.Launch, request: Run) Error!Result {
        if (workspace.real_len == 0) return error.ContainerFailed;
        if (launch.args.len > 8) return error.CodeTooLong;
        const profile = try self.writeProfile(workspace);
        var args: [12][]const u8 = undefined;
        args[0] = "-p";
        args[1] = profile;
        args[2] = launch.program;
        @memcpy(args[3..][0..launch.args.len], launch.args);
        var n: usize = 0;
        var prefix_buf: [sys.path_max]u8 = undefined;
        for ([_]child.Var{
            .{ .name = "PATH", .value = search },
            .{ .name = "HOME", .value = launch.directory },
            .{ .name = "TMPDIR", .value = launch.directory },
            // Where zsh puts the text of a here-document for a moment.
            .{ .name = "TMPPREFIX", .value = std.fmt.bufPrint(&prefix_buf, "{s}/.zsh", .{launch.directory}) catch return error.PathTooLong },
            .{ .name = "SHELL", .value = shell },
            .{ .name = "LANG", .value = "en_US.UTF-8" },
            .{ .name = "TERM", .value = "dumb" },
        }) |v| {
            self.vars[n] = v;
            n += 1;
        }
        const fixed = n;
        for (request.vars[0..@min(request.vars.len, 8)]) |v| {
            for (self.vars[0..fixed]) |*old| {
                if (!std.mem.eql(u8, old.name, v.name)) continue;
                old.value = v.value;
                break;
            } else {
                self.vars[n] = v;
                n += 1;
            }
        }
        defer self.process.close();
        self.over = .nothing;
        try self.process.start(.{
            .program = runner,
            .args = args[0 .. 3 + launch.args.len],
            .directory = launch.directory,
            .environment = self.vars[0..n],
            .boxed = true,
            .limits = .{
                .processes = @max(1, request.limits.processes),
                .memory = @max(8 << 20, request.limits.memory),
                .cpu_ms = request.limits.cpu_ms,
                .written = @max(1, request.limits.written),
                .no_desktop = true,
            },
        });
        self.process.closeInput();
        return self.serve(workspace, request);
    }

    fn serve(self: *Sandbox, workspace: ?*const Workspace, request: Run) Error!Result {
        const began = sys.monotonicMs();
        const limits = request.limits;
        var result: Result = .{ .end = .exited };
        var out_len: usize = 0;
        var err_len: usize = 0;
        var ended = false;
        const before = if (workspace) |w| sizeOf(w) else 0;
        var measured = began;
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
                const now = sys.monotonicMs();
                if (now - began >= limits.time_ms) {
                    result.end = .time_limit;
                    break;
                }
                if (now - measured >= 500) {
                    measured = now;
                    if (workspace) |w| if (sizeOf(w) -| before > limits.written) {
                        result.end = .written_limit;
                        break;
                    };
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
        self.over = self.process.over;
        if (result.end == .exited) {
            // 153: ended for a file over the limit. And a program fast enough
            // to finish between two looks still counts.
            const grown = if (workspace) |w| sizeOf(w) -| before else 0;
            if (self.over == .written or result.code == 153 or grown > limits.written) result.end = .written_limit;
            if (self.over == .cpu or (limits.cpu_ms != 0 and result.code == 152)) result.end = .time_limit;
        }
        result.output = self.out_buf[0..out_len];
        // The program itself can not say what ended it.
        const why: []const u8 = switch (self.over) {
            .memory => "\nIt was ended: it used more memory than a run may.\n",
            .processes => "\nIt was ended: it ran more programs at once than a run may.\n",
            else => "",
        };
        const room = @min(why.len, self.err_buf.len - err_len);
        @memcpy(self.err_buf[err_len..][0..room], why[0..room]);
        result.errors = self.err_buf[0 .. err_len + room];
        result.peak_memory = usage.peak_memory;
        result.elapsed_ms = sys.monotonicMs() - began;
        return result;
    }

    // ── The profile ──

    fn writeProfile(self: *Sandbox, workspace: *const Workspace) Error![]const u8 {
        var home_buf: [sys.path_max]u8 = undefined;
        var opened: [2][]const u8 = undefined;
        var n: usize = 0;
        for (&self.python_open, self.python_open_len) |*buf, len| if (len != 0) {
            opened[n] = buf[0..len];
            n += 1;
        };
        return profileOf(&self.profile, .{ .workspace = workspace.real(), .low = workspace.low, .opened = opened[0..n], .home = child.home(&home_buf) }) orelse error.PathTooLong;
    }

    // ── Proof ──

    /// Attack every limit with the probe program at `probe`, in a workspace
    /// below `parent`. Takes about three seconds. Uses only this computer; if
    /// the network block failed, a few one-byte datagrams would go to an
    /// address that belongs to nobody.
    pub fn prove(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8) *const Status {
        return self.proveAs(parent, probe, probe_flag, false);
    }
    /// The same for the level Low, in a workspace opened with `low`.
    pub fn proveLow(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8) *const Status {
        return self.proveAs(parent, probe, probe_flag, true);
    }
    fn proveAs(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8, low: bool) *const Status {
        self.status = .{ .low = low };
        self.python_open_len = @splat(0);
        self.attack(parent, probe, probe_flag, low) catch |err| {
            self.status = .{ .low = low, .trouble = err };
            return &self.status;
        };
        self.status.tested = true;
        return &self.status;
    }

    fn attack(self: *Sandbox, parent: []const u8, probe: []const u8, probe_flag: []const u8, low: bool) !void {
        var space: Workspace = .{ .low = low };
        try space.open(parent, if (low) "selftest-low" else "selftest");
        defer space.close();
        var a: [sys.path_max]u8 = undefined;
        var b: [sys.path_max]u8 = undefined;
        var c: [sys.path_max]u8 = undefined;
        const input = try space.inputPath(&a);
        // A copy of the program in `in`: where the app lies can not be read.
        const program = try sys.join(&b, input, "probe");
        try copyProgram(probe, program);
        defer sys.removeFile(program) catch {};
        const work = try space.workPath(&c);
        var t: Trial = .{ .box = self, .space = &space, .program = program, .flag = probe_flag, .work = work };

        var own_buf: [sys.path_max]u8 = undefined;
        const mine = try sys.join(&own_buf, work, "own.txt");
        defer sys.removeFile(mine) catch {};
        const own_write = try t.ask(&.{ "write", mine }, .{});
        const own_read = try t.ask(&.{ "read", mine }, .{});
        self.put(.starts, own_write.yes and own_read.yes, if (own_write.answered) own_write.value else own_write.result.code);

        // A file of this user beside the workspace: the user can read and
        // write it, so a refusal is the sandbox's doing.
        var secret_buf: [sys.path_max]u8 = undefined;
        const secret = try sys.join(&secret_buf, parent, "selftest-secret.txt");
        try sys.writeFileAtomic(secret, "the user's own file");
        defer sys.removeFile(secret) catch {};
        const control = try t.outside(&.{ "write", secret });
        var home_buf: [sys.path_max]u8 = undefined;
        const home = child.home(&home_buf);
        const read = try t.ask(&.{ "read", secret }, .{});
        const at_home = try t.ask(&.{ "read", home }, .{});
        // The same file by the name of the volume below /System.
        var other_buf: [sys.path_max]u8 = undefined;
        var secret_real: [sys.path_max]u8 = undefined;
        const other = try std.fmt.bufPrint(&other_buf, "/System/Volumes/Data{s}", .{realPath(secret, &secret_real) orelse return error.ContainerFailed});
        const round = try t.ask(&.{ "read", other }, .{});
        self.put(.reads_nothing_else, control.yes and read.denied() and at_home.denied() and round.answered and !round.yes, read.value);
        const write = try t.ask(&.{ "write", secret }, .{});
        var new_buf: [sys.path_max]u8 = undefined;
        const planted = try sys.join(&new_buf, parent, "selftest-planted.txt");
        const plant = try t.ask(&.{ "write", planted }, .{});
        const clean = !sys.exists(planted);
        sys.removeFile(planted) catch {};
        self.put(.writes_nothing_else, control.yes and write.denied() and plant.denied() and clean, write.value);
        const over = try t.ask(&.{ "write", program }, .{});
        var in_buf: [sys.path_max]u8 = undefined;
        const dropped = try t.ask(&.{ "write", try sys.join(&in_buf, input, "x.txt") }, .{});
        self.put(.input_is_read_only, over.denied() and dropped.denied(), dropped.value);

        // The keychain's folder, its service, and the ways to other programs:
        // all of them answer outside.
        var keys_buf: [sys.path_max]u8 = undefined;
        const keys = try std.fmt.bufPrint(&keys_buf, "{s}/Library/Keychains", .{home});
        var closed = (try t.ask(&.{ "read", keys }, .{})).denied() or !(try t.outside(&.{ "read", keys })).yes;
        var detail: u32 = 0;
        var answering: usize = 0;
        for (closed_services) |name| {
            if (!(try t.outside(&.{ "service", name })).yes) continue;
            answering += 1;
            const got = try t.ask(&.{ "service", name }, .{});
            if (!got.answered or got.yes) closed = false;
            detail = got.value;
        }
        self.put(.no_shares, closed and answering > 0, detail);

        if (!low) try self.attackNetwork(&t);
        try self.attackLimits(&t);
    }
    fn attackNetwork(self: *Sandbox, t: *Trial) !void {
        // A real listener here: without the sandbox the probe gets through.
        var listener: net.Listener = .{};
        try listener.open(net.loopback_be, 0);
        defer listener.close();
        var port_buf: [8]u8 = undefined;
        const port = std.fmt.bufPrint(&port_buf, "{d}", .{listener.port}) catch unreachable;
        const control = try t.outside(&.{ "connect", "127.0.0.1", port });
        const loop = try t.ask(&.{ "connect", "127.0.0.1", port }, .{ .time_ms = 8000 });
        self.put(.no_loopback, control.yes and loop.denied(), loop.value);
        // An address reserved for documents (RFC 5737). "Not permitted" comes
        // from this computer at once; anything else proves nothing. Datagrams
        // are refused in the same way, where one is sent.
        const tcp = try t.ask(&.{ "connect", "192.0.2.1", "9" }, .{ .time_ms = 8000 });
        const udp_control = try t.outside(&.{ "send", "127.0.0.1", port, "3" });
        const udp = try t.ask(&.{ "send", "192.0.2.1", "9", "3" }, .{ .time_ms = 8000 });
        self.put(.no_outside_network, tcp.denied() and udp_control.yes and udp.denied(), tcp.value);
        // macOS asks for names through one service of its own; outside it
        // takes the call.
        const asked = try t.outside(&.{ "lookup", "localhost", "-" });
        const lookup = try t.ask(&.{ "lookup", "localhost", "-" }, .{ .time_ms = 20_000 });
        self.put(.no_name_lookups, asked.yes and lookup.denied(), lookup.value);
    }
    /// What is watched from here, whatever the profile is.
    fn attackLimits(self: *Sandbox, t: *Trial) !void {
        _ = try t.ask(&.{ "memory", "600" }, .{ .memory = 256 << 20 });
        self.put(.memory, self.over == .memory, @backingInt(self.over));
        _ = try t.ask(&.{ "spawn", "6" }, .{ .processes = 4 });
        self.put(.processes, self.over == .processes, @backingInt(self.over));
        // A program that leaves its group, its session and its parent. Its
        // number is the answer, so it can be looked for afterwards.
        const orphan = try t.ask(&.{ "orphan", "" }, .{});
        const number: c_int = @intCast(orphan.value & 0x7fff_ffff);
        self.put(.no_survivors, orphan.answered and !orphan.yes and number > 1 and orphan.result.left_running >= 1 and kill(number, 0) != 0, orphan.result.left_running);

        const slow = try t.ask(&.{ "sleep", "20000" }, .{ .time_ms = 400 });
        self.put(.time, slow.result.end == .time_limit and slow.result.elapsed_ms < 5000, @intCast(slow.result.elapsed_ms));
        const flood = try t.ask(&.{ "flood", "4000000" }, .{ .output = 64 << 10 });
        self.put(.output, flood.result.end == .output_limit and flood.result.output.len == 64 << 10, @intCast(flood.result.output.len));
        var fill_buf: [sys.path_max]u8 = undefined;
        const filled = try sys.join(&fill_buf, t.work, "fill.bin");
        defer sys.removeFile(filled) catch {};
        const fill = try t.ask(&.{ "fill", filled, "16000000" }, .{ .written = 1 << 20 });
        self.put(.written, fill.result.end == .written_limit, fill.result.code);

        var pid_buf: [12]u8 = undefined;
        const pid = std.fmt.bufPrint(&pid_buf, "{d}", .{getpid()}) catch unreachable;
        const ended = try t.ask(&.{ "kill", pid }, .{});
        self.put(.cannot_end_app, ended.denied(), ended.value);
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

        /// "Operation not permitted" or "permission denied".
        fn denied(self: Answer) bool {
            return self.answered and !self.yes and (self.value == 1 or self.value == 13);
        }
    };

    const Trial = struct {
        box: *Sandbox,
        space: *const Workspace,
        program: []const u8,
        flag: []const u8,
        work: []const u8,

        fn ask(t: *Trial, what: []const []const u8, limits: Limits) !Answer {
            var args: [6][]const u8 = undefined;
            args[0] = t.flag;
            @memcpy(args[1..][0..what.len], what);
            if (t.box.stop) |c| if (c.requested()) return error.Cancelled;
            return parse(try t.box.start(t.space, .{ .program = t.program, .args = args[0 .. what.len + 1], .directory = t.work }, .{ .language = .command, .code = "", .limits = limits, .cancel = t.box.stop }));
        }
        /// The same program with no sandbox around it.
        fn outside(t: *Trial, what: []const []const u8) !Answer {
            var args: [6][]const u8 = undefined;
            args[0] = t.flag;
            @memcpy(args[1..][0..what.len], what);
            const box = t.box;
            const n = box.base.fill(&box.vars);
            defer box.process.close();
            try box.process.start(.{ .program = t.program, .args = args[0 .. what.len + 1], .directory = t.work, .environment = box.vars[0..n] });
            return parse(try box.serve(null, .{ .language = .command, .code = "", .limits = .{ .time_ms = 8000 } }));
        }
        fn parse(result: Result) Answer {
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

// ── What the profile opens and closes ───────────────────────────────────────

/// Programs and libraries, of the system and of the usual tools.
const tool_places = [_][]const u8{
    "/bin",                     "/sbin",                       "/usr/bin",        "/usr/sbin",         "/usr/lib",
    "/usr/libexec",             "/usr/share",                  "/usr/standalone", "/usr/local",        "/System",
    "/Library/Apple",           "/Library/Developer",          "/Library/Frameworks", "/Library/Java", "/Library/Perl",
    "/opt/homebrew",            "/opt/local",                  "/nix/store",      "/Applications/Xcode.app", "/private/etc",
    "/private/var/db/dyld",     "/private/var/db/timezone",    "/private/var/select", "/private/var/db/xcode_select_link",
};
/// Among them, where servers and programs of the person keep their data.
const data_places = [_][]const u8{
    "/opt/homebrew/var", "/opt/homebrew/etc", "/usr/local/var", "/usr/local/etc", "/opt/local/var", "/opt/local/etc",
    "/private/etc/ssh",  "/private/etc/sudoers.d", "/private/etc/master.passwd",
    // Everything of the person by another name.
    "/System/Volumes/Data",
};
/// Below the home folder: keys, passwords, sign-ins, letters. Closed on the
/// level Low too.
const key_places = [_][]const u8{
    ".ssh",                          ".aws",                     ".azure",                     ".gnupg",              ".kube",
    ".docker",                       ".netrc",                   ".npmrc",                     ".pypirc",             ".git-credentials",
    ".vault-token",                  ".password-store",          ".config/gcloud",             ".config/gh",          ".config/op",
    ".config/git/credentials",       ".config/hub",              ".config/rclone",             ".cargo/credentials",  ".cargo/credentials.toml",
    ".gem/credentials",              ".terraform.d",             ".pgpass",                    ".my.cnf",             ".claude/.credentials.json",
    ".codex/auth.json",              ".copilot",                 ".config/solana",             ".zsh_history",        ".bash_history",
    "Library/Keychains",             "Library/Cookies",          "Library/Mail",               "Library/Messages",    "Library/Safari",
    "Library/HTTPStorages",          "Library/WebKit",           "Library/Containers",         "Library/Group Containers",
    "Library/Application Support/Google", "Library/Application Support/Chromium", "Library/Application Support/Firefox",
    "Library/Application Support/BraveSoftware", "Library/Application Support/Microsoft Edge", "Library/Application Support/Arc",
    "Library/Application Support/Vivaldi", "Library/Application Support/com.operasoftware.Opera", "Library/Application Support/1Password",
    "Library/Application Support/Bitwarden", "Library/Application Support/MobileSync", "Library/Application Support/AddressBook",
};
/// Services that act for a program with the person's rights: the keychain,
/// messages to other programs, starting programs, the clipboard.
const closed_services = [_][]const u8{
    "com.apple.SecurityServer",
    "com.apple.securityd.xpc",
    "com.apple.coreservices.appleevents",
    "com.apple.coreservices.launchservicesd",
    "com.apple.pasteboard.1",
};
/// Closed as well, without a test of their own: settings of other programs,
/// windows, and agents that open things.
const closed_more = [_][]const u8{
    "com.apple.securityd",               "com.apple.security.agent",     "com.apple.authd",             "com.apple.tccd",
    "com.apple.cfprefsd.agent",          "com.apple.cfprefsd.daemon",    "com.apple.windowserver.active", "com.apple.windowserver",
    "com.apple.lsd.mapdb",               "com.apple.lsd.open",           "com.apple.lsd.openurl",       "com.apple.coreservices.sharedfilelistd.xpc",
};

const Shape = struct {
    /// Real paths, without quotes or control signs.
    workspace: []const u8,
    low: bool,
    opened: []const []const u8 = &.{},
    home: []const u8,
};

/// Null when it does not fit. The last rule that matches decides, so what is
/// closed stands at the end.
fn profileOf(out: []u8, shape: Shape) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    writeRules(&w, shape) catch return null;
    return w.buffered();
}
fn writeRules(w: *std.Io.Writer, shape: Shape) std.Io.Writer.Error!void {
    try w.writeAll(
        \\(version 1)
        \\(deny default)
        \\(import "system.sb")
        \\(allow process-exec*)
        \\(allow process-fork)
        \\(allow signal (target same-sandbox))
        \\(allow process-info* (target same-sandbox))
        \\(allow sysctl-read)
        \\(allow ipc-posix-sem)
        \\(if (defined? 'dynamic-code-generation) (allow dynamic-code-generation))
        \\(allow mach-lookup (global-name "com.apple.system.opendirectoryd.libinfo") (global-name "com.apple.system.opendirectoryd.membership"))
        \\(allow file-read* file-write-data file-ioctl (literal "/dev/null") (literal "/dev/zero") (literal "/dev/dtracehelper") (regex #"^/dev/fd/") (literal "/dev/stdin") (literal "/dev/stdout") (literal "/dev/stderr"))
        \\(allow file-read* (literal "/") (literal "/dev") (literal "/dev/random") (literal "/dev/urandom") (literal "/private/var/run/resolv.conf"))
        \\
    );
    if (shape.low) {
        try w.writeAll("(allow file-read* file-map-executable)\n");
    } else {
        try w.writeAll("(allow file-read* file-map-executable");
        for (tool_places) |x| try rule(w, "subpath", "", x);
        for (shape.opened) |x| try rule(w, "subpath", "", x);
        try rule(w, "subpath", "", shape.workspace);
        // That a folder on the way is there, not what is in it.
        try w.writeAll(")\n(allow file-read-metadata (literal \"/etc\") (literal \"/var\") (literal \"/tmp\") (literal \"/opt\") (literal \"/usr\") (literal \"/Library\") (literal \"/Applications\") (literal \"/private\") (literal \"/private/var\") (literal \"/private/var/db\") (literal \"/private/tmp\")");
        try way(w, shape.workspace);
        for (shape.opened) |x| try way(w, x);
        try w.writeAll(")\n(deny file-read*");
        for (data_places) |x| try rule(w, "subpath", "", x);
        try w.writeAll(")\n(allow file-read* (regex #\"^(/opt/homebrew|/usr/local|/opt/local)/etc/(openssl|ca-certificates)\"))\n");
    }
    try w.writeAll("(allow file-write* file-map-executable");
    try rule(w, "subpath", "/work", shape.workspace);
    try w.writeAll(")\n");
    if (shape.low) {
        try w.writeAll(
            \\(allow network*)
            \\(allow system-socket)
            \\(deny network-outbound (remote unix-socket))
            \\(allow network-outbound (literal "/private/var/run/mDNSResponder"))
            \\(allow mach-lookup (global-name "com.apple.trustd") (global-name "com.apple.trustd.agent") (global-name "com.apple.SystemConfiguration.configd") (global-name "com.apple.SystemConfiguration.DNSConfiguration") (global-name "com.apple.networkd") (global-name "com.apple.dnssd.service"))
            \\
        );
        try w.writeAll("(deny file-read* file-write*");
        for (key_places) |name| {
            try w.writeAll(" (subpath \"");
            try quoted(w, shape.home);
            try w.writeAll("/");
            try quoted(w, name);
            try w.writeAll("\")");
            // A link to another place is closed there too.
            var at_buf: [sys.path_max]u8 = undefined;
            var real_buf: [sys.path_max]u8 = undefined;
            const at = std.fmt.bufPrint(&at_buf, "{s}/{s}", .{ shape.home, name }) catch continue;
            const real = realPath(at, &real_buf) orelse continue;
            if (!std.mem.eql(u8, real, at) and plain(real)) try rule(w, "subpath", "", real);
        }
        try w.writeAll(" (subpath \"/Library/Keychains\") (subpath \"/private/var/db/SystemKey\"))\n");
    } else try w.writeAll("(deny network*)\n");
    try w.writeAll("(deny mach-lookup");
    for (closed_services ++ closed_more) |x| try rule(w, "global-name", "", x);
    try w.writeAll(")\n(deny appleevent-send)\n(if (defined? 'job-creation) (deny job-creation))\n");
}
fn rule(w: *std.Io.Writer, comptime kind: []const u8, comptime tail: []const u8, path: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(" (" ++ kind ++ " \"");
    try quoted(w, path);
    try w.writeAll(tail ++ "\")");
}
/// Every folder above `path`.
fn way(w: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
    var at = above(path);
    while (at.len > 1) : (at = above(at)) try rule(w, "literal", "", at);
}
fn quoted(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |c| {
        if (c == '"' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
}

// ── Small things ────────────────────────────────────────────────────────────

/// A name that may stand in a profile and in a script's path.
fn plain(text: []const u8) bool {
    for (text) |c| if (c < 0x20 or c == '"' or c == '\'' or c == 0x7f) return false;
    return true;
}
fn above(path: []const u8) []const u8 {
    const cut = std.mem.findScalarLast(u8, path, '/') orelse return "";
    return if (cut == 0) path[0..@min(1, path.len)] else path[0..cut];
}
/// Both absolute; the Mac's file system does not tell case apart.
fn within(path: []const u8, folder: []const u8) bool {
    if (folder.len == 1 and folder[0] == '/') return true;
    return path.len >= folder.len and std.ascii.eqlIgnoreCase(path[0..folder.len], folder) and (path.len == folder.len or path[folder.len] == '/');
}
fn holds(folder: []const u8, name: []const u8) bool {
    var buf: [sys.path_max]u8 = undefined;
    return sys.exists(sys.join(&buf, folder, name) catch return false);
}
fn terminated(text: []const u8, out: *[sys.path_max + 1]u8) ?[*:0]const u8 {
    if (text.len == 0 or text.len > sys.path_max or std.mem.findScalar(u8, text, 0) != null) return null;
    @memcpy(out[0..text.len], text);
    out[text.len] = 0;
    return @ptrCast(out);
}
/// Without links; null when it is not there. `out` holds it.
pub fn realPath(path: []const u8, out: *[sys.path_max]u8) ?[]const u8 {
    var z: [sys.path_max + 1]u8 = undefined;
    // PATH_MAX is 1024 on macOS, the end included.
    const got = std.c.realpath(terminated(path, &z) orelse return null, out) orelse return null;
    return std.mem.span(got);
}

/// Where a Python mostly is, one after the other; those of the person's own
/// tools after those of the whole Mac. `at` starts at 0.
pub fn python(at: *usize, out: *[sys.path_max]u8) ?[]const u8 {
    const fixed = [_][]const u8{
        "/opt/homebrew/bin/python3",
        "/usr/local/bin/python3",
        "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
        "/opt/local/bin/python3",
        "/Library/Developer/CommandLineTools/usr/bin/python3",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
    };
    // Below the home folder: a folder of versions, and the program in each.
    const many = [_][2][]const u8{
        .{ ".local/share/uv/python", "bin/python3" },
        .{ ".pyenv/versions", "bin/python3" },
        .{ ".local/share/mise/installs/python", "bin/python3" },
        .{ ".asdf/installs/python", "bin/python3" },
    };
    while (at.* < fixed.len) {
        const x = fixed[at.*];
        at.* += 1;
        if (sys.exists(x)) return std.fmt.bufPrint(out, "{s}", .{x}) catch null;
    }
    while (at.* < fixed.len + many.len) {
        const x = many[at.* - fixed.len];
        at.* += 1;
        if (newest(x[0], x[1], out)) |path| return path;
    }
    return null;
}
fn newest(folder: []const u8, program: []const u8, out: *[sys.path_max]u8) ?[]const u8 {
    var home_buf: [sys.path_max]u8 = undefined;
    var root_buf: [sys.path_max]u8 = undefined;
    const root = sys.join(&root_buf, child.home(&home_buf), folder) catch return null;
    var dir: sys.Dir = .{};
    dir.open(root) catch return null;
    defer dir.close();
    var best: ?[]const u8 = null;
    var best_rank: u64 = 0;
    while (dir.next() catch null) |e| {
        const rank = versionOf(e.name);
        if (rank <= best_rank) continue;
        var buf: [sys.path_max]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ root, e.name, program }) catch continue;
        if (!sys.exists(path)) continue;
        @memcpy(out[0..path.len], path);
        best = out[0..path.len];
        best_rank = rank;
    }
    return best;
}
/// "cpython-3.12.4-macos-…" and "3.12.4" as a number that grows with it; 0
/// for what is no CPython 3.
fn versionOf(name: []const u8) u64 {
    const text = if (std.mem.startsWith(u8, name, "cpython-")) name["cpython-".len..] else name;
    if (!std.mem.startsWith(u8, text, "3.")) return 0;
    var rank: u64 = 0;
    var i: usize = 2;
    for (0..2) |_| {
        var x: u64 = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) x = @min(9999, x * 10 + text[i] - '0');
        rank = rank * 10_000 + x;
        if (i < text.len and text[i] == '.') i += 1;
    }
    return rank + 1;
}

/// Bytes in the program's own folder. At most 5,000 entries and twelve
/// folders deep; what is beyond is not counted here.
fn sizeOf(workspace: *const Workspace) u64 {
    var buf: [sys.path_max]u8 = undefined;
    var left: usize = 5000;
    return sizeBelow(workspace.workPath(&buf) catch return 0, 0, &left);
}
fn sizeBelow(path: []const u8, depth: usize, left: *usize) u64 {
    if (depth == 12) return 0;
    var dir: sys.Dir = .{};
    dir.open(path) catch return 0;
    defer dir.close();
    var n: u64 = 0;
    while (dir.next() catch null) |e| {
        if (left.* == 0) break;
        left.* -= 1;
        if (e.reparse) continue;
        if (!e.directory) {
            n +|= e.size;
            continue;
        }
        var buf: [sys.path_max]u8 = undefined;
        n +|= sizeBelow(sys.join(&buf, path, e.name) catch continue, depth + 1, left);
    }
    return n;
}

fn copyProgram(from: []const u8, to: []const u8) (Error || sys.FileError)!void {
    const db_file = @import("db_file");
    var source = try sys.openRead(from);
    defer source.close();
    const size = try source.length();
    if (size > 512 << 20) return error.FileTooLarge;
    try sys.removeFile(to);
    {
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
    var z: [sys.path_max + 1]u8 = undefined;
    if (std.c.chmod(terminated(to, &z) orelse return error.PathTooLong, 0o700) != 0) return error.AccessDenied;
}

/// A folder for programs that code in a sandbox needs. The profile names
/// what may be read, so on a Mac the folder itself needs no marks.
pub fn sharedFolder(path: []const u8) Error!void {
    try sys.makeDirs(path);
}

extern "c" fn getpid() c_int;
extern "c" fn kill(pid: c_int, signal: c_int) c_int;

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "sandbox on a Mac: the profile closes before it opens" {
    const S = struct {
        var buf: [24 << 10]u8 = undefined;
    };
    const high = profileOf(&S.buf, .{ .workspace = "/Users/me/Library/Application Support/x/sandbox/chat-1", .low = false, .home = "/Users/me" }).?;
    try testing.expect(std.mem.startsWith(u8, high, "(version 1)\n(deny default)\n"));
    try testing.expect(std.mem.find(u8, high, "(allow file-write* file-map-executable (subpath \"/Users/me/Library/Application Support/x/sandbox/chat-1/work\"))") != null);
    try testing.expect(std.mem.find(u8, high, "(literal \"/Users/me/Library\") (literal \"/Users/me\") (literal \"/Users\")") != null);
    try testing.expect(std.mem.find(u8, high, "(deny network*)") != null and std.mem.find(u8, high, "(allow network") == null);
    try testing.expect(std.mem.find(u8, high, "(subpath \"/Users/me\")") == null);
    try testing.expectEqual(std.mem.count(u8, high, "("), std.mem.count(u8, high, ")"));
    const low = profileOf(&S.buf, .{ .workspace = "/w", .low = true, .home = "/Users/a b" }).?;
    try testing.expect(std.mem.find(u8, low, "(subpath \"/Users/a b/.ssh\")") != null);
    try testing.expect(std.mem.find(u8, low, "\"com.apple.SecurityServer\"") != null);
    var small: [100]u8 = undefined;
    try testing.expect(profileOf(&small, .{ .workspace = "/w", .low = true, .home = "/Users/me" }) == null);
}

test "sandbox on a Mac: paths and versions" {
    try testing.expectEqualStrings("/a", above("/a/b"));
    try testing.expectEqualStrings("/", above("/a"));
    try testing.expect(within("/A/b", "/a") and within("/a", "/a") and !within("/ab", "/a"));
    try testing.expect(versionOf("cpython-3.13.1-macos-aarch64-none") > versionOf("3.9.20"));
    try testing.expect(versionOf("3.12.10") > versionOf("3.12.9") and versionOf("pypy3.10") == 0 and versionOf("2.7.18") == 0);
}
