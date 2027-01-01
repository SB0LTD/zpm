//! Commands that run as the person: in their folder, with their PATH, their
//! network and their rights. Nothing here confines a command; policy.sig says
//! which ones are asked first. See sandbox.sig for code that is confined.
//!
//! What is kept: the whole tree of programs ends with the command, at a stop
//! and at the time limit; no window opens; there is no input to wait for; and
//! the environment holds nothing of the app's own.
//!
//! On macOS there is one shell, the system's zsh. It goes by the name `.bash`
//! here, in the rules and in the settings: the two read a command alike but
//! for what risk_real.sig knows of zsh. It starts as a login shell, with the
//! PATH that a window of Terminal would have.
const std = @import("std");
const builtin = @import("builtin");
const mac = builtin.os.tag == .macos;
const services = @import("studio_services");
const child = @import("child.sig");
const sandbox = @import("sandbox.sig");
const real = @import("risk_real.sig");
const sys = services.sys;
const text = services.text;

pub const Kind = real.Shell;
pub const Cancel = sandbox.Cancel;
pub const Var = child.Var;

/// `NoShell`: that shell is not on this computer. `OneLine`: cmd.exe reads
/// one line only and would leave out the rest.
pub const Error = child.Error || error{ NoShell, OneLine };

pub fn explain(err: Error) []const u8 {
    return switch (err) {
        error.NoShell => if (mac) "This shell is not on this Mac. Commands run in zsh." else "This shell was not found on this computer. bash needs Git for Windows.",
        error.OneLine => "cmd takes one line. Join the commands with &&, or use powershell.",
        error.CommandTooLong => "The command is too long.",
        error.EnvironmentTooLong => "The environment of this user is too large to pass on.",
        error.NotFound, error.BadPath => "The folder or the shell was not found.",
        error.NotAllowed => if (mac) "macOS did not allow it." else "Windows did not allow it.",
        error.StartFailed => "The command could not be started.",
    };
}

pub const Observer = struct {
    ctx: *anyopaque,
    /// New output as it comes: whole characters, lines ended by \n. An
    /// empty piece now and then while nothing comes: a chance to show what
    /// was held back.
    on_output: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

pub const Run = struct {
    kind: Kind,
    command: []const u8,
    /// Where it starts: a real, absolute path.
    folder: []const u8,
    time_ms: u32 = 120_000,
    /// How much of the output `Result.output` holds at most, the line about
    /// the missing middle included. From 1 KB to `output_max`.
    keep: usize = 30_000,
    /// Names of variables that the command does not get.
    hidden: []const []const u8 = &.{},
    /// Nor any variable with one of these texts in its value, such as the
    /// app's data folder.
    hidden_values: []const []const u8 = &.{},
    cancel: ?*const Cancel = null,
    observer: ?Observer = null,
};

pub const End = enum { exited, time_limit, cancelled };

pub const Result = struct {
    end: End,
    /// 0 unless it ended by itself.
    code: u32,
    /// Both streams in the order they were written; valid until the next run.
    output: []const u8,
    /// All there was, in bytes.
    total: u64,
    ms: u64,
};

pub const output_max = 256 << 10;
/// The person's variables with these beginnings are the app's own.
const own_prefixes = [_][]const u8{ "SBAI_", "STUDIO_" };
/// Holds the line for bash, whose own reading of a command line is not that
/// of other programs. It is gone before the line runs.
const line_var = "shell_command_line";

/// About 1.1 MB: static or caller-owned storage. One command at a time.
pub const Shell = struct {
    child: child.Child = .{},
    environment: Environment = .{},
    program: [sys.path_max]u8 = undefined,
    cleaner: Cleaner = .{},
    store: Store = .{},
    line: [16 << 10]u8 = undefined,
    raw: [16 << 10]u8 = undefined,

    pub fn run(self: *Shell, r: Run) Error!Result {
        const began = sys.monotonicMs();
        if (r.kind == .cmd and std.mem.findAny(u8, std.mem.trim(u8, r.command, " \r\n"), "\r\n") != null) return error.OneLine;
        self.environment.take(r.hidden, r.hidden_values);
        const program = find(r.kind, &self.environment, &self.program) orelse return error.NoShell;
        if (!mac) self.environment.set("NoDefaultCurrentDirectoryInExePath", "1");
        // Nothing can answer, so nothing should wait for an answer.
        self.environment.set("GIT_TERMINAL_PROMPT", "0");
        self.environment.set("GCM_INTERACTIVE", "never");
        if (self.environment.get("PYTHONIOENCODING") == null) self.environment.set("PYTHONIOENCODING", "utf-8");
        if (r.kind == .bash and !mac) self.environment.set(line_var, r.command);
        self.cleaner = .{};
        self.store.begin(r.keep);
        try self.start(program, r);
        defer self.child.close();
        self.child.closeInput();
        return self.serve(r, began);
    }

    fn start(self: *Shell, program: []const u8, r: Run) Error!void {
        var launch: child.Launch = .{ .program = program, .directory = r.folder, .environment = self.environment.list(), .joined = true };
        const command = std.mem.trim(u8, r.command, " \r\n");
        switch (r.kind) {
            .bash => {
                if (mac) {
                    // One argument stays one here, so it goes as it is.
                    launch.args = &.{ "-lc", command };
                    return self.child.start(launch);
                }
                launch.args = &.{ "-c", "__line=$" ++ line_var ++ "; unset " ++ line_var ++ "; eval \"$__line\"" };
                return self.child.start(launch);
            },
            .powershell => {
                // Its own -Command answers 0 or 1; the last program's code
                // says more.
                const all = std.fmt.bufPrint(&self.line, "try {{ [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false }} catch {{ }}; $ProgressPreference = 'SilentlyContinue'; $global:LASTEXITCODE = 0\n{s}\n$__good = $?; if ($LASTEXITCODE) {{ exit $LASTEXITCODE }} elseif (-not $__good) {{ exit 1 }}", .{command}) catch return error.CommandTooLong;
                launch.args = &.{ "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned", "-Command", all };
                return self.child.start(launch);
            },
            .cmd => {
                // Everything between the first and the last quote is the line.
                launch.raw_tail = std.fmt.bufPrint(&self.line, "/d /s /c \"{s}\"", .{command}) catch return error.CommandTooLong;
                return self.child.start(launch);
            },
        }
    }

    fn serve(self: *Shell, r: Run, began: u64) Result {
        const until = began + r.time_ms;
        var end: End = .exited;
        var held: usize = 0;
        var wait: u32 = 1;
        // When the first program was seen to have ended, and since when
        // nothing more came.
        var ended: ?u64 = null;
        var quiet: ?u64 = null;
        while (true) {
            const n = self.child.read(.output, self.raw[held..]) catch break;
            const now = sys.monotonicMs();
            if (n > 0) {
                held = self.take(held + n, false, r.observer);
                quiet = null;
                wait = 1;
            }
            if (ended == null and self.child.exitCode() != null) ended = now;
            if (ended) |since| {
                // Something it started still holds the pipe: it ends now.
                if (n == 0 and quiet == null) quiet = now;
                if (now - since >= 3000 or (quiet != null and now - quiet.? >= 300)) break;
            }
            if (r.cancel) |c| if (c.requested()) {
                end = .cancelled;
                break;
            };
            if (now >= until) {
                end = .time_limit;
                break;
            }
            if (n == 0) {
                if (r.observer) |o| o.on_output(o.ctx, "");
                child.sleepMs(wait);
                wait = @min(wait * 2, 16);
            }
        }
        // The pipe can close a moment before the program ends.
        if (end == .exited) while (!self.child.waitExit(20)) {
            if (r.cancel) |c| if (c.requested()) {
                end = .cancelled;
                break;
            };
            if (sys.monotonicMs() >= until) {
                end = .time_limit;
                break;
            }
        };
        const code: u32 = if (end == .exited) self.child.exitCode() orelse 0 else 0;
        _ = self.child.terminate(5000);
        // What was in the pipe when it ended.
        if (end != .exited) while (self.child.read(.output, self.raw[held..]) catch null) |n| {
            if (n == 0) break;
            held = self.take(held + n, false, r.observer);
        };
        _ = self.take(held, true, r.observer);
        return .{ .end = end, .code = code, .output = self.store.finish(), .total = self.store.total, .ms = sys.monotonicMs() - began };
    }

    /// Takes the first `n` bytes of `raw`; what is left of a character that
    /// is not whole yet stays there, and its length is returned.
    fn take(self: *Shell, n: usize, last: bool, observer: ?Observer) usize {
        const part = if (last) 0 else unfinished(self.raw[0..n]);
        const got = self.cleaner.clean(self.raw[0 .. n - part]);
        if (got.len > 0) {
            self.store.put(got);
            if (observer) |o| o.on_output(o.ctx, got);
        }
        std.mem.copyForwards(u8, self.raw[0..part], self.raw[n - part .. n]);
        return part;
    }
};

/// The sentence for the model about how a command ended.
pub fn outcome(r: *const Result, limit_ms: u32, out: []u8) []const u8 {
    return switch (r.end) {
        .exited => std.fmt.bufPrint(out, "Exit code {d}.", .{r.code}) catch "",
        .time_limit => std.fmt.bufPrint(out, "Ended by the time limit of {d} seconds. For something that runs longer use background or a larger number of seconds.", .{limit_ms / 1000}) catch "",
        .cancelled => "Stopped by the user.",
    };
}

// ── The shells ──────────────────────────────────────────────────────────────

/// Where the shell is, null when there is none.
pub fn find(kind: Kind, environment: *const Environment, out: *[sys.path_max]u8) ?[]const u8 {
    if (mac) {
        if (kind != .bash) return null;
        const path = std.fmt.bufPrint(out, "/bin/zsh", .{}) catch return null;
        return if (sys.exists(path)) path else null;
    }
    const root = environment.get("SystemRoot") orelse "C:\\Windows";
    switch (kind) {
        .cmd => return there(out, root, "System32\\cmd.exe"),
        .powershell => {
            if (environment.get("ProgramFiles")) |p| if (there(out, p, "PowerShell\\7\\pwsh.exe")) |x| return x;
            var it = std.mem.splitScalar(u8, environment.get("PATH") orelse "", ';');
            while (it.next()) |raw| {
                const folder = usable(raw, root) orelse continue;
                if (there(out, folder, "pwsh.exe")) |x| return x;
            }
            return there(out, root, "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
        },
        // Only that of Git for Windows: the bash.exe in System32 is another
        // system with other files.
        .bash => {
            for ([_]struct { []const u8, []const u8 }{ .{ "ProgramFiles", "Git" }, .{ "ProgramW6432", "Git" }, .{ "ProgramFiles(x86)", "Git" }, .{ "LOCALAPPDATA", "Programs\\Git" } }) |place| {
                var buf: [sys.path_max]u8 = undefined;
                const folder = sys.join(&buf, environment.get(place[0]) orelse continue, place[1]) catch continue;
                if (gitBash(folder, out)) |x| return x;
            }
            var it = std.mem.splitScalar(u8, environment.get("PATH") orelse "", ';');
            while (it.next()) |raw| {
                // Git\cmd, Git\bin, Git\usr\bin, Git\mingw64\bin
                var folder = usable(raw, root) orelse continue;
                for (0..2) |_| {
                    folder = sys.dirName(folder);
                    if (folder.len < 3) break;
                    if (gitBash(folder, out)) |x| return x;
                }
            }
            return null;
        },
    }
}
fn gitBash(folder: []const u8, out: *[sys.path_max]u8) ?[]const u8 {
    if (there(out, folder, "cmd\\git.exe") == null) return null;
    return there(out, folder, "bin\\bash.exe");
}
fn there(out: *[sys.path_max]u8, folder: []const u8, name: []const u8) ?[]const u8 {
    const path = sys.join(out, folder, name) catch return null;
    return if (sys.exists(path)) path else null;
}
/// A folder of the PATH that may hold a shell: absolute, on a drive, and not
/// one of Windows' own or of its store's stand-ins.
fn usable(raw: []const u8, root: []const u8) ?[]const u8 {
    const folder = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \""), "\\/");
    if (folder.len < 3 or folder[1] != ':' or !std.ascii.isAlphabetic(folder[0])) return null;
    if (folder.len >= root.len and text.eqlFold(folder[0..root.len], root)) return null;
    if (text.findFold(folder, "\\WindowsApps") != null) return null;
    return folder;
}

// ── The environment ─────────────────────────────────────────────────────────

/// The person's variables without those of the app. About 110 KB.
pub const Environment = struct {
    buf: [96 << 10]u8 = undefined,
    used: usize = 0,
    vars: [600]Var = undefined,
    n: usize = 0,

    pub fn list(self: *const Environment) []const Var {
        return self.vars[0..self.n];
    }
    /// Any case on Windows, as Windows has it.
    pub fn get(self: *const Environment, name: []const u8) ?[]const u8 {
        for (self.vars[0..self.n]) |v| if (sameVar(v.name, name)) return v.value;
        return null;
    }

    pub fn take(self: *Environment, hidden: []const []const u8, hidden_values: []const []const u8) void {
        self.used = 0;
        self.n = 0;
        if (mac) return self.takeMac(hidden, hidden_values);
        const block = GetEnvironmentStringsW() orelse return;
        defer _ = FreeEnvironmentStringsW(block);
        var at: usize = 0;
        while (block[at] != 0) {
            var end = at;
            while (block[end] != 0) end += 1;
            self.add(block[at..end], hidden, hidden_values);
            at = end + 1;
        }
    }
    /// The same on a Mac, where a program started from the Dock knows little:
    /// the PATH comes from the login shell, and text is UTF-8.
    fn takeMac(self: *Environment, hidden: []const []const u8, hidden_values: []const []const u8) void {
        const all = _NSGetEnviron().*;
        var i: usize = 0;
        while (all[i]) |entry| : (i += 1) self.addText(std.mem.span(entry), hidden, hidden_values);
        self.set("PATH", child.loginPath());
        if (self.get("LANG") == null and self.get("LC_ALL") == null) self.set("LANG", "en_US.UTF-8");
        // No window, no colours, nobody at the keys.
        self.set("TERM", "dumb");
    }
    fn addText(self: *Environment, entry: []const u8, hidden: []const []const u8, hidden_values: []const []const u8) void {
        if (self.n == self.vars.len or entry.len > self.buf.len - self.used or !std.unicode.utf8ValidateSlice(entry)) return;
        @memcpy(self.buf[self.used..][0..entry.len], entry);
        self.keep(entry.len, hidden, hidden_values);
    }
    /// One "NAME=value". What does not fit, or is no text, is left out.
    fn add(self: *Environment, entry: []const u16, hidden: []const []const u8, hidden_values: []const []const u8) void {
        if (self.n == self.vars.len or entry.len * 3 > self.buf.len - self.used) return;
        const len = std.unicode.utf16LeToUtf8(self.buf[self.used..], entry) catch return;
        self.keep(len, hidden, hidden_values);
    }
    /// The next `len` bytes of the buffer are an entry.
    fn keep(self: *Environment, len: usize, hidden: []const []const u8, hidden_values: []const []const u8) void {
        const both = self.buf[self.used..][0..len];
        // "=C:=C:\x" is how cmd.exe remembers the folder of a drive.
        const cut = std.mem.findScalar(u8, both, '=') orelse return;
        if (cut == 0) return;
        const v: Var = .{ .name = both[0..cut], .value = both[cut + 1 ..] };
        for (own_prefixes) |p| if (std.ascii.startsWithIgnoreCase(v.name, p)) return;
        for (hidden) |h| if (std.ascii.eqlIgnoreCase(v.name, h)) return;
        for (hidden_values) |h| if (h.len > 0 and text.findFold(v.value, h) != null) return;
        self.used += len;
        self.vars[self.n] = v;
        self.n += 1;
    }
    /// `value` must stay valid as long as the list is used.
    pub fn set(self: *Environment, name: []const u8, value: []const u8) void {
        for (self.vars[0..self.n]) |*v| if (sameVar(v.name, name)) {
            v.value = value;
            return;
        };
        if (self.n == self.vars.len) return;
        self.vars[self.n] = .{ .name = name, .value = value };
        self.n += 1;
    }
};

fn sameVar(a: []const u8, b: []const u8) bool {
    return if (mac) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

// ── The output ──────────────────────────────────────────────────────────────

/// How many bytes at the end begin a character that is not whole yet.
fn unfinished(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= @min(3, bytes.len)) : (back += 1) {
        const c = bytes[bytes.len - back];
        if (c & 0xc0 == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(c) catch return 0;
        return if (need > back) back else 0;
    }
    return 0;
}

/// Makes text of what programs write: UTF-8 as it is, other lines from the
/// console's code page; colours and other signs for a terminal are dropped.
const Cleaner = struct {
    state: enum { text, escape, sequence, title, title_escape } = .text,
    /// A carriage return came; whether it was half a line end shows next.
    returned: bool = false,
    wide: [16 << 10]u16 = undefined,
    line: [48 << 10]u8 = undefined,
    out: [64 << 10]u8 = undefined,
    n: usize = 0,

    /// At most 16 KB. Valid until the next call.
    fn clean(self: *Cleaner, bytes: []const u8) []const u8 {
        self.n = 0;
        var at: usize = 0;
        while (at < bytes.len) {
            const end = if (std.mem.findScalarPos(u8, bytes, at, '\n')) |k| k + 1 else bytes.len;
            const line = bytes[at..end];
            self.keep(if (std.unicode.utf8ValidateSlice(line)) line else self.translate(line));
            at = end;
        }
        return self.out[0..self.n];
    }
    fn translate(self: *Cleaner, line: []const u8) []const u8 {
        if (mac) return self.mend(line);
        // 1: the code page of consoles.
        const units = MultiByteToWideChar(1, 0, line.ptr, @intCast(line.len), &self.wide, self.wide.len);
        if (units <= 0) return "";
        const len = std.unicode.utf16LeToUtf8(&self.line, self.wide[0..@intCast(units)]) catch return "";
        return self.line[0..len];
    }
    /// What is no UTF-8 becomes the sign for that, a byte each: a Mac has no
    /// other code page that programs write in.
    fn mend(self: *Cleaner, line: []const u8) []const u8 {
        var n: usize = 0;
        var at: usize = 0;
        while (at < line.len) {
            const len = std.unicode.utf8ByteSequenceLength(line[at]) catch 0;
            const good = len != 0 and at + len <= line.len and std.unicode.utf8ValidateSlice(line[at..][0..len]);
            const part: []const u8 = if (good) line[at..][0..len] else "\u{fffd}";
            if (part.len > self.line.len - n) break;
            @memcpy(self.line[n..][0..part.len], part);
            n += part.len;
            at += if (good) len else 1;
        }
        return self.line[0..n];
    }
    fn keep(self: *Cleaner, line: []const u8) void {
        for (line) |c| switch (self.state) {
            .text => {
                if (c == 0x1b) {
                    self.state = .escape;
                    continue;
                }
                if (c == '\r') {
                    self.returned = true;
                    continue;
                }
                if (self.returned) {
                    self.returned = false;
                    // A progress line written over itself: a line each.
                    if (c != '\n') self.put('\n');
                }
                if (c >= 0x20 or c == '\n' or c == '\t') self.put(c);
            },
            .escape => self.state = switch (c) {
                '[' => .sequence,
                ']' => .title,
                else => .text,
            },
            .sequence => if (c >= 0x40 and c <= 0x7e) {
                self.state = .text;
            },
            .title => if (c == 7 or c == '\n') {
                self.state = .text;
            } else if (c == 0x1b) {
                self.state = .title_escape;
            },
            .title_escape => self.state = .text,
        };
    }
    fn put(self: *Cleaner, c: u8) void {
        if (self.n == self.out.len) return;
        self.out[self.n] = c;
        self.n += 1;
    }
};

/// Keeps the beginning and the end of a long text.
const Store = struct {
    head: [output_max / 4]u8 = undefined,
    tail: [output_max]u8 = undefined,
    out: [output_max + 200]u8 = undefined,
    head_max: usize = 0,
    tail_max: usize = 0,
    total: u64 = 0,

    fn begin(self: *Store, keep: usize) void {
        // Room for the line about what is missing.
        const all = std.math.clamp(keep, 1024, output_max) - 100;
        self.head_max = all / 4;
        self.tail_max = all - self.head_max;
        self.total = 0;
    }
    fn put(self: *Store, bytes: []const u8) void {
        for (bytes) |c| {
            if (self.total < self.head_max) self.head[@intCast(self.total)] = c else self.tail[@intCast((self.total - self.head_max) % self.tail_max)] = c;
            self.total += 1;
        }
    }
    fn finish(self: *Store) []const u8 {
        if (self.total <= self.head_max) return self.head[0..@intCast(self.total)];
        const behind = self.total - self.head_max;
        const whole = behind <= self.tail_max;
        var n: usize = if (whole) self.head_max else self.head_max - unfinished(self.head[0..self.head_max]);
        @memcpy(self.out[0..n], self.head[0..n]);
        var from: u64 = if (whole) 0 else behind - self.tail_max;
        if (!whole) {
            // The end begins with a whole character too.
            while (from < behind and self.tail[@intCast(from % self.tail_max)] & 0xc0 == 0x80) from += 1;
            const note = std.fmt.bufPrint(self.out[n..], "\n[{d} bytes of the output are left out here]\n", .{self.head_max - n + from}) catch unreachable;
            n += note.len;
        }
        while (from < behind) : (from += 1) {
            self.out[n] = self.tail[@intCast(from % self.tail_max)];
            n += 1;
        }
        return self.out[0..n];
    }
};

extern "c" fn _NSGetEnviron() *[*:null]?[*:0]u8;
extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]const u16;
extern "kernel32" fn FreeEnvironmentStringsW(block: [*]const u16) callconv(.winapi) i32;
extern "kernel32" fn MultiByteToWideChar(page: u32, flags: u32, from: [*]const u8, from_len: i32, to: ?[*]u16, to_len: i32) callconv(.winapi) i32;
extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) i32;

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const support = @import("test_support.sig");

const T = struct {
    var shell: Shell = .{};
    var seen: [256]u8 = undefined;
    var seen_len: usize = 0;
    var cancel: Cancel = .{};
    fn hear(_: *anyopaque, bytes: []const u8) void {
        const n = @min(bytes.len, seen.len - seen_len);
        @memcpy(seen[seen_len..][0..n], bytes[0..n]);
        seen_len += n;
    }
    fn stop(_: *anyopaque, bytes: []const u8) void {
        if (bytes.len > 0) cancel.request();
    }
};

test "shell: long output keeps its beginning and its end" {
    const s = &T.shell.store;
    s.begin(1024);
    s.put("short");
    try testing.expectEqualStrings("short", s.finish());
    s.begin(1024);
    s.put("a" ** 900);
    try testing.expectEqualStrings("a" ** 900, s.finish());
    s.begin(1024);
    s.put("first ");
    for (0..2000) |_| s.put("\u{5d0}");
    s.put(" last");
    const got = s.finish();
    try testing.expect(got.len <= 1024 and std.unicode.utf8ValidateSlice(got));
    try testing.expect(std.mem.startsWith(u8, got, "first ") and std.mem.endsWith(u8, got, " last"));
    // The number is exact.
    const mark = std.mem.find(u8, got, "\n[").?;
    const end = std.mem.findPos(u8, got, mark, "]\n").?;
    const digits = got[mark + 2 .. std.mem.findScalarPos(u8, got, mark + 2, ' ').?];
    const missing = try std.fmt.parseInt(u64, digits, 10);
    try testing.expectEqual(s.total, missing + got.len - (end + 2 - mark));
}

test "shell: output becomes plain text" {
    const c = &T.shell.cleaner;
    c.* = .{};
    try testing.expectEqualStrings("red\nline\n10%\n20%", c.clean("\x1b[31mred\x1b[0m\r\nline\n10%\r20%"));
    c.* = .{};
    try testing.expectEqualStrings("", c.clean("\x1b]0;a title"));
    try testing.expectEqualStrings("x", c.clean("\x07x"));
    // A byte that is no UTF-8 is one character of the console's code page.
    c.* = .{};
    const got = c.clean("a\x81b\n\u{5d0}\n");
    try testing.expect(std.unicode.utf8ValidateSlice(got) and std.mem.endsWith(u8, got, "b\n\u{5d0}\n"));
    try testing.expectEqual(@as(usize, 1), unfinished("a\xd7"));
    try testing.expectEqual(@as(usize, 0), unfinished("a\xd7\x90"));
    try testing.expectEqual(@as(usize, 2), unfinished("\xe2\x82"));
    try testing.expectEqual(@as(usize, 0), unfinished("\x90\x90\x90\x90"));
}

test "shell: the app's own variables stay here" {
    if (mac) return error.SkipZigTest;
    const e = &T.shell.environment;
    e.used = 0;
    e.n = 0;
    const w = std.unicode.utf8ToUtf16LeStringLiteral;
    for ([_][]const u16{ w("Path=C:\\a;C:\\b"), w("SBAI_API_KEY=x"), w("studio_probe=x"), w("SECRET=x"), w("DATA=C:\\Users\\me\\AppData\\Local\\sbai\\x"), w("=C:=C:\\x"), w("EMPTY=") }) |entry|
        e.add(entry, &.{"secret"}, &.{"c:\\users\\me\\appdata\\local\\sbai"});
    try testing.expectEqual(@as(usize, 2), e.n);
    try testing.expectEqualStrings("C:\\a;C:\\b", e.get("PATH").?);
    try testing.expectEqualStrings("", e.get("Empty").?);
    e.set("PATH", "C:\\c");
    e.set("NEW", "1");
    try testing.expectEqualStrings("C:\\c", e.get("Path").?);
    try testing.expectEqual(@as(usize, 3), e.n);
}

test "shell: only folders of the person's may name a shell" {
    if (mac) return error.SkipZigTest;
    try testing.expect(usable("C:\\Windows\\System32", "C:\\WINDOWS") == null);
    try testing.expect(usable("C:\\Users\\me\\AppData\\Local\\Microsoft\\WindowsApps\\", "C:\\Windows") == null);
    try testing.expect(usable("tools", "C:\\Windows") == null and usable("", "C:\\Windows") == null and usable("\\\\server\\x", "C:\\Windows") == null);
    try testing.expectEqualStrings("D:\\Git\\cmd", usable("\"D:\\Git\\cmd\\\"", "C:\\Windows").?);
    T.shell.environment.take(&.{}, &.{});
    var out: [sys.path_max]u8 = undefined;
    if (find(.bash, &T.shell.environment, &out)) |path| {
        try testing.expect(text.findFold(path, "\\System32\\") == null and std.mem.endsWith(u8, path, "\\bin\\bash.exe"));
    }
    try testing.expect(find(.cmd, &T.shell.environment, &out) != null and find(.powershell, &T.shell.environment, &out) != null);
}

test "shell: bytes that are no text, on a Mac" {
    const c = &T.shell.cleaner;
    c.* = .{};
    try testing.expectEqualStrings("a\u{fffd}b\u{5d0}\u{fffd}", c.mend("a\x81b\u{5d0}\xe2"));
}

test "shell: on a Mac, zsh runs it in the folder" {
    if (!mac) return error.SkipZigTest;
    const e = &T.shell.environment;
    e.used = 0;
    e.n = 0;
    for ([_][]const u8{ "PATH=/a:/b", "SBAI_API_KEY=x", "studio_probe=x", "SECRET=x", "DATA=/Users/me/Library/x/y", "EMPTY=", "path=/c" }) |entry|
        e.addText(entry, &.{"secret"}, &.{"/users/me/library/x"});
    try testing.expectEqual(@as(usize, 3), e.n);
    try testing.expectEqualStrings("/a:/b", e.get("PATH").?);

    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    try temp.write("here.txt", "");
    _ = setenv("SBAI_TEST_SECRET", "hidden-value", 1);
    defer _ = unsetenv("SBAI_TEST_SECRET");
    T.seen_len = 0;
    var r = try T.shell.run(.{ .kind = .bash, .command = "x='a \"b\" \\ c'; echo \"$x\"; echo two >&2; ls\necho \"[$SBAI_TEST_SECRET]\"; [[ -n $ZSH_VERSION ]] && echo zsh; exit 7", .folder = temp.path(), .observer = .{ .ctx = &T.shell, .on_output = T.hear } });
    try testing.expect(r.end == .exited and r.code == 7);
    try testing.expect(std.mem.endsWith(u8, r.output, "a \"b\" \\ c\ntwo\nhere.txt\n[]\nzsh\n"));
    // Empty input: what asks gets nothing and goes on.
    r = try T.shell.run(.{ .kind = .bash, .command = "sort", .folder = temp.path(), .time_ms = 20_000 });
    try testing.expect(r.end == .exited and r.code == 0);
    try testing.expectError(error.NotFound, T.shell.run(.{ .kind = .bash, .command = "echo a", .folder = "/no/such/folder" }));
    try testing.expectError(error.NoShell, T.shell.run(.{ .kind = .powershell, .command = "1", .folder = temp.path() }));
    r = try T.shell.run(.{ .kind = .bash, .command = "echo begun; sleep 60", .folder = temp.path(), .time_ms = 3000 });
    try testing.expect(r.end == .time_limit and r.ms < 20_000);
    T.cancel.reset();
    r = try T.shell.run(.{ .kind = .bash, .command = "echo begun; sleep 60", .folder = temp.path(), .cancel = &T.cancel, .observer = .{ .ctx = &T.shell, .on_output = T.stop } });
    try testing.expect(r.end == .cancelled and r.ms < 20_000);
    // What it leaves behind ends with it, and does not hold it up.
    r = try T.shell.run(.{ .kind = .bash, .command = "sleep 60 & echo done", .folder = temp.path(), .time_ms = 60_000 });
    try testing.expect(r.end == .exited and r.ms < 30_000);
    try testing.expectEqual(@as(u32, 0), T.shell.child.usage().active);
}
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "shell: runs in the folder, joins both streams, and tells the code" {
    if (mac) return error.SkipZigTest;
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    try temp.write("here.txt", "");
    _ = SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("SBAI_TEST_SECRET"), std.unicode.utf8ToUtf16LeStringLiteral("hidden-value"));
    defer _ = SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("SBAI_TEST_SECRET"), null);
    T.seen_len = 0;
    var r = try T.shell.run(.{ .kind = .cmd, .command = "echo one& echo two 1>&2& dir /b& echo [%SBAI_TEST_SECRET%]& exit 7", .folder = temp.path(), .observer = .{ .ctx = &T.shell, .on_output = T.hear } });
    try testing.expect(r.end == .exited and r.code == 7);
    try testing.expectEqualStrings("one\ntwo \nhere.txt\n[%SBAI_TEST_SECRET%]\n", r.output);
    try testing.expectEqualStrings(r.output, T.seen[0..T.seen_len]);
    // Empty input: what asks gets nothing and goes on.
    r = try T.shell.run(.{ .kind = .cmd, .command = "sort", .folder = temp.path(), .time_ms = 20_000 });
    try testing.expect(r.end == .exited and r.output.len == 0);
    try testing.expectError(error.OneLine, T.shell.run(.{ .kind = .cmd, .command = "echo a\necho b", .folder = temp.path() }));
    try testing.expectError(error.NotFound, T.shell.run(.{ .kind = .cmd, .command = "echo a", .folder = "C:\\no\\such\\folder" }));

    r = try T.shell.run(.{ .kind = .powershell, .command = "Write-Output \"a 'b' \u{5d0}\"\ncmd /c exit 5", .folder = temp.path(), .time_ms = 60_000 });
    try testing.expectEqualStrings("a 'b' \u{5d0}\n", r.output);
    try testing.expectEqual(@as(u32, 5), r.code);

    T.shell.environment.take(&.{}, &.{});
    var out: [sys.path_max]u8 = undefined;
    if (find(.bash, &T.shell.environment, &out) == null) return;
    r = try T.shell.run(.{ .kind = .bash, .command = "x='a \"b\" \\ c'; echo \"$x\"; ls; echo \"[$" ++ line_var ++ "]\"; exit 3", .folder = temp.path(), .time_ms = 60_000 });
    try testing.expectEqualStrings("a \"b\" \\ c\nhere.txt\n[]\n", r.output);
    try testing.expectEqual(@as(u32, 3), r.code);
}

test "shell: the time limit and a stop end the whole tree" {
    if (mac) return error.SkipZigTest;
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    // The ping is a child of the shell and holds the pipe.
    var r = try T.shell.run(.{ .kind = .cmd, .command = "echo begun& ping -n 60 127.0.0.1 >nul", .folder = temp.path(), .time_ms = 700 });
    try testing.expect(r.end == .time_limit and r.ms < 20_000);
    try testing.expectEqualStrings("begun\n", r.output);
    T.cancel.reset();
    r = try T.shell.run(.{ .kind = .cmd, .command = "echo begun& ping -n 60 127.0.0.1 >nul", .folder = temp.path(), .cancel = &T.cancel, .observer = .{ .ctx = &T.shell, .on_output = T.stop } });
    try testing.expect(r.end == .cancelled and r.ms < 20_000);
    // What it leaves behind ends with it, and does not hold it up.
    r = try T.shell.run(.{ .kind = .cmd, .command = "start /b ping -n 60 127.0.0.1& echo done", .folder = temp.path(), .time_ms = 60_000 });
    try testing.expect(r.end == .exited and r.ms < 30_000);
    try testing.expectEqual(@as(u32, 0), T.shell.child.usage().active);
}
