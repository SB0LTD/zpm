//! Runs a text engine as a child process and speaks engine_protocol with it.
//! Windows and macOS; elsewhere `start` says so.
//!
//! The app's thread never waits: `send` copies into a fixed buffer, `poll`
//! takes from a fixed ring. Threads here do the reading and writing. When
//! the app falls behind, the ring fills, reading stops, and the engine waits
//! at its pipe: no event is ever dropped. On Windows the child sits in a job
//! object, so it ends with the app however the app ends. On macOS it is ended
//! with its process group; an app that dies closes its input, and end of input
//! means exit.
//!
//!     var engine: Process = undefined;   // static: about 7 MiB
//!     engine.init();
//!     try engine.start(.{ .program = "C:\\sbai\\engine.exe", .args = &.{...} });
//!     while (engine.poll()) |event| switch (event) { ... };
//!     try engine.send(.{ .generate = ... });
//!     engine.stop(2000);
//!
//! Linux engines start through wsl.exe. Ending that closes the engine's
//! input, and end of input means exit.
//!
//! Layer 1. No allocator.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("engine_protocol");
const worker = @import("worker_thread");
const on_mac = @import("engine_process_mac.sig");

pub const Launch = struct {
    /// The program, as UTF-8. Never looked up on the PATH.
    program: []const u8,
    args: []const []const u8 = &.{},
    /// Where it runs; null: where the app does.
    directory: ?[]const u8 = null,
    /// Start a Linux program through wsl.exe. The program, and arguments
    /// that are whole Windows paths, are given as Linux sees them.
    wsl: ?Wsl = null,
};
pub const Wsl = struct {
    /// Null: the default distribution.
    distribution: ?[]const u8 = null,
};

pub const How = enum {
    /// Exit code 0.
    finished,
    /// Another code: the engine ended itself.
    failed,
    /// It faulted or panicked. Windows ends such a program with the fault's
    /// code, a panic with 3; through WSL and on macOS the code is 128 and the
    /// signal.
    crashed,
    /// `stop` or `kill` ended it, or it closed its output and stayed.
    killed,
};
pub const Exit = struct {
    code: u32,
    how: How,
    /// Whether quit had been asked for.
    asked: bool,
};

pub const Event = union(enum) {
    engine: protocol.Event,
    /// The engine wrote something that is not the protocol: why.
    bad_line: []const u8,
    /// Always the last one.
    exited: Exit,
};

pub const StartError = error{ Unsupported, AlreadyRunning, BadPath, CommandTooLong, EnvironmentTooLong, NotFound, StartFailed };
pub const SendError = error{ NotRunning, OutgoingFull, TooLong, BadText, BadJson };

const windows = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;
const ring_slots = 256;
const slot_text = 16 << 10;
/// Kept free for cancel and quit, which must always fit.
const reserve = 256;

pub const Process = struct {
    const Slot = struct { event: Event, text: [slot_text]u8 };

    running: bool,
    /// Started through WSL.
    linux: bool,
    job: ?Win.Handle,
    process: ?Win.Handle,
    input: ?Win.Handle,
    output: ?Win.Handle,
    errors: ?Win.Handle,
    /// On macOS, instead of the handles above.
    child: if (mac) on_mac.Child else void,
    threads: [4]worker.Thread,

    lock: worker.Mutex,
    /// Changes when an event arrives: an app may wait on it between polls.
    arrived: worker.Signal,
    freed: worker.Signal,
    outgoing_changed: worker.Signal,
    closing: std.atomic.Value(bool),
    killed: std.atomic.Value(bool),

    ring: [ring_slots]Slot,
    head: usize,
    tail: usize,
    holding: bool,
    /// Lines of kinds this app does not know, which it may ignore.
    unknown_events: std.atomic.Value(u32),

    outgoing: [protocol.max_line + (1 << 20)]u8,
    outgoing_len: usize,
    outgoing_broken: bool,
    quit_asked: bool,
    /// Where `send` writes a line before it is known to fit.
    line: [protocol.max_line + 1]u8,

    lines: protocol.Lines(protocol.max_line + 2),
    decoded: [protocol.max_line]u8,

    error_tail: [16 << 10]u8,
    error_total: u64,

    command: [32 << 10]u16,
    environment: [64 << 10]u16,

    pub fn init(self: *Process) void {
        self.running = false;
        self.linux = false;
        self.job = null;
        self.process = null;
        self.input = null;
        self.output = null;
        self.errors = null;
        self.child = if (mac) .{} else {};
        self.threads = .{ .{}, .{}, .{}, .{} };
        self.lock = .{};
        self.arrived = .{};
        self.freed = .{};
        self.outgoing_changed = .{};
        self.clear();
    }

    fn clear(self: *Process) void {
        self.closing = .init(false);
        self.killed = .init(false);
        self.head = 0;
        self.tail = 0;
        self.holding = false;
        self.unknown_events = .init(0);
        self.outgoing_len = 0;
        self.outgoing_broken = false;
        self.quit_asked = false;
        self.lines.reset();
        self.error_total = 0;
    }

    /// Start the engine. What it was before must have been stopped.
    pub fn start(self: *Process, launch: Launch) StartError!void {
        if (mac) return self.startMac(launch);
        if (!windows) return error.Unsupported;
        if (self.running) return error.AlreadyRunning;
        self.clear();
        self.linux = launch.wsl != null;
        errdefer self.closeHandles();

        var application: [1024]u16 = undefined;
        const environment = try self.prepare(launch, &application);
        var directory: [1024]u16 = undefined;
        const where: ?[*:0]const u16 = if (launch.directory) |path| try wide(path, &directory) else null;

        self.job = Win.CreateJobObjectW(null, null) orelse return error.StartFailed;
        var limits: Win.JobLimits = std.mem.zeroes(Win.JobLimits);
        // Gone with the last handle to the job; no crash dialog either.
        limits.flags = 0x2000 | 0x400;
        if (Win.SetInformationJobObject(self.job.?, 9, &limits, @sizeOf(Win.JobLimits)) == 0) return error.StartFailed;

        var child: [3]?Win.Handle = .{ null, null, null };
        defer for (child) |handle| if (handle) |h| {
            _ = Win.CloseHandle(h);
        };
        if (Win.CreatePipe(&child[0], &self.input, null, 1 << 16) == 0) return error.StartFailed;
        if (Win.CreatePipe(&self.output, &child[1], null, 1 << 16) == 0) return error.StartFailed;
        if (Win.CreatePipe(&self.errors, &child[2], null, 1 << 16) == 0) return error.StartFailed;
        for (child) |handle| if (Win.SetHandleInformation(handle.?, 1, 1) == 0) return error.StartFailed;

        // Only these three handles pass to the child, whatever else the app
        // has open: a pipe end held by a stranger would never close.
        var attributes: [256]u8 align(16) = undefined;
        var size: usize = attributes.len;
        if (Win.InitializeProcThreadAttributeList(&attributes, 1, 0, &size) == 0) return error.StartFailed;
        defer Win.DeleteProcThreadAttributeList(&attributes);
        if (Win.UpdateProcThreadAttribute(&attributes, 0, 0x00020002, @ptrCast(&child), @sizeOf(@TypeOf(child)), null, null) == 0) return error.StartFailed;
        var info: Win.StartupInfo = std.mem.zeroes(Win.StartupInfo);
        info.size = @sizeOf(Win.StartupInfo);
        info.flags = 0x100;
        info.handles = child;
        info.attributes = &attributes;
        var made: Win.ProcessInformation = undefined;
        // Suspended until it is in the job: it could start others first.
        const flags = 0x00000004 | 0x08000000 | 0x00080000 | 0x00000400;
        if (Win.CreateProcessW(@ptrCast(&application), @ptrCast(&self.command), null, null, 1, flags, environment, where, &info, &made) == 0)
            return switch (Win.GetLastError()) {
                2, 3 => error.NotFound,
                else => error.StartFailed,
            };
        defer _ = Win.CloseHandle(made.thread);
        self.process = made.process;
        errdefer _ = Win.TerminateProcess(made.process, 1);
        if (Win.AssignProcessToJobObject(self.job.?, made.process) == 0) return error.StartFailed;
        for (&child) |*handle| {
            _ = Win.CloseHandle(handle.*.?);
            handle.* = null;
        }

        const entries = [_]worker.Entry{ readOutput, readErrors, writeInput, watch };
        for (&self.threads, entries, 0..) |*thread, entry, started| {
            thread.start(entry, self) catch {
                self.closing.store(true, .release);
                _ = Win.TerminateJobObject(self.job.?, 1);
                self.wake();
                for (self.threads[0..started]) |*running| running.join() catch {};
                return error.StartFailed;
            };
        }
        if (Win.ResumeThread(made.thread) == std.math.maxInt(u32)) {
            self.running = true;
            self.stop(0);
            return error.StartFailed;
        }
        self.running = true;
    }

    fn startMac(self: *Process, launch: Launch) StartError!void {
        if (launch.wsl != null) return error.Unsupported;
        if (self.running) return error.AlreadyRunning;
        self.clear();
        self.linux = false;
        try self.child.start(launch.program, launch.args, launch.directory, std.mem.sliceAsBytes(&self.command));
        const entries = [_]worker.Entry{ watch, readOutput, readErrors, writeInput };
        for (&self.threads, entries, 0..) |*thread, entry, started| {
            thread.start(entry, self) catch {
                self.closing.store(true, .release);
                self.child.end();
                if (started == 0) self.child.reap();
                self.wake();
                for (self.threads[0..started]) |*running| running.join() catch {};
                self.child.close();
                return error.StartFailed;
            };
        }
        self.running = true;
    }

    fn prepare(self: *Process, launch: Launch, application: *[1024]u16) StartError!?*const anyopaque {
        var command: CommandLine = .{ .out = &self.command };
        const wsl = launch.wsl orelse {
            _ = try wide(launch.program, application);
            try command.add(launch.program);
            for (launch.args) |arg| try command.add(arg);
            try command.end();
            return null;
        };
        const tail = std.unicode.utf8ToUtf16LeStringLiteral("\\wsl.exe");
        const len = Win.GetSystemDirectoryW(application, 1024 - tail.len - 1);
        if (len == 0 or len >= 1024 - tail.len - 1) return error.StartFailed;
        @memcpy(application[len..][0..tail.len], tail);
        application[len + tail.len] = 0;
        try command.add("wsl.exe");
        if (wsl.distribution) |name| {
            try command.add("-d");
            try command.add(name);
        }
        try command.add("-e");
        var path: [4096]u8 = undefined;
        try command.add(toWslPath(launch.program, &path) catch return error.BadPath);
        for (launch.args) |arg| try command.add(if (isWindowsPath(arg)) toWslPath(arg, &path) catch return error.BadPath else arg);
        try command.end();

        // wsl.exe writes its own errors as UTF-16 unless asked not to.
        const own = Win.GetEnvironmentStringsW() orelse return error.StartFailed;
        defer _ = Win.FreeEnvironmentStringsW(own);
        var n: usize = 0;
        while (own[n] != 0) while (true) {
            n += 1;
            if (own[n - 1] == 0) break;
        };
        const extra = std.unicode.utf8ToUtf16LeStringLiteral("WSL_UTF8=1");
        if (n + extra.len + 2 > self.environment.len) return error.EnvironmentTooLong;
        @memcpy(self.environment[0..extra.len], extra);
        self.environment[extra.len] = 0;
        @memcpy(self.environment[extra.len + 1 ..][0..n], own[0..n]);
        self.environment[extra.len + 1 + n] = 0;
        return &self.environment;
    }

    /// The next event, or null. Its text stays valid until the next `poll`.
    pub fn poll(self: *Process) ?Event {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.holding) {
            self.head += 1;
            self.holding = false;
            self.freed.notify();
        }
        if (self.head == self.tail) return null;
        self.holding = true;
        return self.ring[self.head % ring_slots].event;
    }

    /// Queue a request; the engine gets it when it reads. Never waits.
    pub fn send(self: *Process, request: protocol.Request) SendError!void {
        const line = protocol.writeRequest(&self.line, request) catch |err| return switch (err) {
            error.Full => error.TooLong,
            error.BadText => error.BadText,
            error.BadJson => error.BadJson,
        };
        const small = request != .generate;
        self.lock.lock();
        defer self.lock.unlock();
        if (!self.running or self.outgoing_broken or self.quit_asked) return error.NotRunning;
        if (line.len + @as(usize, if (small) 0 else reserve) > self.outgoing.len - self.outgoing_len) return error.OutgoingFull;
        @memcpy(self.outgoing[self.outgoing_len..][0..line.len], line);
        self.outgoing_len += line.len;
        if (request == .quit) self.quit_asked = true;
        self.outgoing_changed.notify();
    }

    pub fn cancel(self: *Process, id: u64) SendError!void {
        return self.send(.{ .cancel = id });
    }

    /// Ask it to end; `exited` follows. Its input closes after this.
    pub fn quit(self: *Process) SendError!void {
        return self.send(.quit);
    }

    /// End it now. What it wrote before is still delivered, then `exited`.
    pub fn kill(self: *Process) void {
        if (!(windows or mac) or !self.running) return;
        self.end();
    }

    /// Ask it to end, wait at most `grace_ms`, end it, and let go of it.
    /// Events not polled yet are gone. `start` may follow.
    pub fn stop(self: *Process, grace_ms: u32) void {
        if (!(windows or mac) or !self.running) return;
        self.quit() catch {};
        // A full ring must not keep the engine from leaving.
        self.closing.store(true, .release);
        self.wake();
        const still = if (mac) !self.child.wait(grace_ms) else Win.WaitForSingleObject(self.process.?, grace_ms) != 0;
        if (still) self.kill();
        for (&self.threads) |*thread| thread.join() catch {};
        self.closeHandles();
        self.running = false;
        self.head = self.tail;
        self.holding = false;
    }

    /// The end of what the engine wrote to its log, for a report. `out`
    /// gets the last bytes that fit; whole lines are not promised.
    pub fn errorTail(self: *Process, out: []u8) []const u8 {
        self.lock.lock();
        defer self.lock.unlock();
        const len: usize = @intCast(@min(self.error_total, self.error_tail.len, out.len));
        for (out[0..len], self.error_total - len..) |*byte, at| byte.* = self.error_tail[@intCast(at % self.error_tail.len)];
        return out[0..len];
    }

    fn wake(self: *Process) void {
        self.freed.notify();
        self.outgoing_changed.notify();
    }

    fn closeHandles(self: *Process) void {
        if (mac) return self.child.close();
        for ([_]*?Win.Handle{ &self.input, &self.output, &self.errors, &self.process, &self.job }) |slot| {
            if (slot.*) |handle| _ = Win.CloseHandle(handle);
            slot.* = null;
        }
    }

    // ── Threads ──

    fn of(raw: ?*anyopaque) *Process {
        return @ptrCast(@alignCast(raw.?));
    }

    fn readOutput(raw: ?*anyopaque) void {
        if (!windows and !mac) return;
        const self = of(raw);
        while (true) {
            while (self.lines.next()) |item| switch (item) {
                .line => |line| self.take(line),
                .too_long => self.push(.{ .bad_line = "LineTooLong" }),
            };
            const space = self.lines.space();
            if (mac) {
                const got = self.child.read(self.child.output, space);
                if (got == 0) break;
                self.lines.commit(got);
                continue;
            }
            var n: u32 = 0;
            if (Win.ReadFile(self.output.?, space.ptr, @intCast(space.len), &n, null) == 0) break;
            self.lines.commit(n);
        }
        if (self.lines.unfinished()) self.push(.{ .bad_line = "Unfinished" });
        // An engine that closed its output has nothing more to say.
        var code: u32 = 0;
        if (mac) {
            if (!self.child.wait(3000)) self.end();
            _ = self.child.wait(null);
            code = self.child.code;
        } else {
            if (Win.WaitForSingleObject(self.process.?, 3000) != 0) self.end();
            _ = Win.WaitForSingleObject(self.process.?, 0xffffffff);
            _ = Win.GetExitCodeProcess(self.process.?, &code);
        }
        self.lock.lock();
        const asked = self.quit_asked;
        self.lock.unlock();
        self.push(.{ .exited = .{
            .code = code,
            .asked = asked,
            .how = if (self.killed.load(.acquire)) .killed else if (code == 0) .finished else if (self.faulted(code)) .crashed else .failed,
        } });
    }

    fn faulted(self: *const Process, code: u32) bool {
        if (mac) return self.child.signalled;
        return if (self.linux) code > 128 and code < 160 else code == 3 or code >= 0x80000000;
    }

    fn end(self: *Process) void {
        self.killed.store(true, .release);
        if (mac) return self.child.end();
        _ = Win.TerminateJobObject(self.job.?, 1);
    }

    fn take(self: *Process, line: []const u8) void {
        const event = protocol.decodeEvent(line, &self.decoded) catch |err| {
            if (err == error.UnknownEvent) {
                _ = self.unknown_events.fetchAdd(1, .monotonic);
            } else self.push(.{ .bad_line = @errorName(err) });
            return;
        };
        if (event != .delta) return self.push(.{ .engine = event });
        var delta = event.delta;
        while (delta.text.len > slot_text) {
            var cut: usize = slot_text;
            while (delta.text[cut] & 0xc0 == 0x80) cut -= 1;
            self.push(.{ .engine = .{ .delta = .{ .id = delta.id, .channel = delta.channel, .text = delta.text[0..cut] } } });
            delta.text = delta.text[cut..];
        }
        self.push(.{ .engine = .{ .delta = delta } });
    }

    /// Waits while the ring is full.
    fn push(self: *Process, event: Event) void {
        while (true) {
            const epoch = self.freed.epoch.load(.acquire);
            if (self.closing.load(.acquire)) return;
            self.lock.lock();
            const full = self.tail - self.head == ring_slots;
            self.lock.unlock();
            if (!full) break;
            self.freed.wait(epoch, 1000);
        }
        // The slot is this thread's alone until the tail moves.
        const slot = &self.ring[self.tail % ring_slots];
        var used: usize = 0;
        slot.event = event;
        const fits = switch (slot.event) {
            .bad_line, .exited => true,
            .engine => |*inner| switch (inner.*) {
                inline .delta, .block => |*part| keep(slot, &used, &part.text),
                .ready => |*ready| all: {
                    var whole = keep(slot, &used, &ready.model);
                    inline for (.{ "card", "cache_type", "load", "rounded" }) |name| whole = keep(slot, &used, &@field(ready, name)) and whole;
                    if (ready.draft) |*draft| whole = keep(slot, &used, &draft.name) and whole;
                    for (ready.cards.all[0..ready.cards.len]) |*card| whole = keep(slot, &used, &card.name) and whole;
                    for (ready.adapters.all[0..ready.adapters.len]) |*adapter| whole = keep(slot, &used, &adapter.name) and whole;
                    for (ready.notes.all[0..ready.notes.len]) |*note| {
                        whole = keep(slot, &used, &note.code) and whole;
                        whole = keep(slot, &used, &note.reason) and whole;
                        switch (note.value) {
                            .number => {},
                            .name => |*name| whole = keep(slot, &used, name) and whole,
                        }
                    }
                    inline for (.{ "columns", "ops", "without" }) |name| whole = keep(slot, &used, &@field(ready.look, name)) and whole;
                    break :all whole;
                },
                .look => |*seen| all: {
                    var whole = keep(slot, &used, &seen.text);
                    inline for (.{ "times", "experts", "shares", "fetched", "strength", "back", "earlier", "spread", "next", "scores", "values" }) |name| whole = keep(slot, &used, &@field(seen, name)) and whole;
                    break :all whole;
                },
                .failed => |*failed| both: {
                    const a = keep(slot, &used, &failed.code);
                    break :both keep(slot, &used, &failed.message) and a;
                },
                else => true,
            },
        };
        self.lock.lock();
        self.tail += 1;
        self.lock.unlock();
        self.arrived.notify();
        if (!fits) self.push(.{ .bad_line = "TextTooLong" });
    }

    /// Text over the slot is cut, and the event after this one says so.
    fn keep(slot: *Slot, used: *usize, text: *[]const u8) bool {
        const whole = text.*;
        var len = @min(whole.len, slot.text.len - used.*);
        if (len < whole.len) while (len > 0 and whole[len] & 0xc0 == 0x80) {
            len -= 1;
        };
        const out = slot.text[used.*..][0..len];
        @memcpy(out, whole[0..len]);
        used.* += len;
        text.* = out;
        return len == whole.len;
    }

    fn readErrors(raw: ?*anyopaque) void {
        if (!windows and !mac) return;
        const self = of(raw);
        var bytes: [4096]u8 = undefined;
        while (true) {
            var n: u32 = 0;
            if (mac) {
                n = @intCast(self.child.read(self.child.errors, &bytes));
                if (n == 0) return;
            } else if (Win.ReadFile(self.errors.?, &bytes, bytes.len, &n, null) == 0) return;
            self.lock.lock();
            defer self.lock.unlock();
            for (bytes[0..n]) |byte| {
                self.error_tail[@intCast(self.error_total % self.error_tail.len)] = byte;
                self.error_total += 1;
            }
        }
    }

    fn writeInput(raw: ?*anyopaque) void {
        if (!windows and !mac) return;
        const self = of(raw);
        var bytes: [32 << 10]u8 = undefined;
        while (true) {
            const epoch = self.outgoing_changed.epoch.load(.acquire);
            self.lock.lock();
            const n = @min(self.outgoing_len, bytes.len);
            @memcpy(bytes[0..n], self.outgoing[0..n]);
            std.mem.copyForwards(u8, &self.outgoing, self.outgoing[n..self.outgoing_len]);
            self.outgoing_len -= n;
            const last = self.quit_asked or self.outgoing_broken;
            self.lock.unlock();
            if (n == 0) {
                if (last) break;
                self.outgoing_changed.wait(epoch, 1000);
                continue;
            }
            if (mac) {
                if (!self.child.write(bytes[0..n])) self.breakInput();
                continue;
            }
            var done: usize = 0;
            while (done < n) {
                var written: u32 = 0;
                if (Win.WriteFile(self.input.?, bytes[done..].ptr, @intCast(n - done), &written, null) == 0) {
                    self.breakInput();
                    break;
                }
                done += written;
            }
        }
        self.breakInput();
        if (mac) return self.child.closeInput();
        _ = Win.CloseHandle(self.input.?);
        self.input = null;
    }

    fn breakInput(self: *Process) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.outgoing_broken = true;
        self.outgoing_len = 0;
    }

    /// Once the engine is gone, so is everything it started: anything left
    /// would hold the pipes open and the end would never be seen.
    fn watch(raw: ?*anyopaque) void {
        if (!windows and !mac) return;
        const self = of(raw);
        if (mac) self.child.reap() else {
            _ = Win.WaitForSingleObject(self.process.?, 0xffffffff);
            _ = Win.TerminateJobObject(self.job.?, 1);
        }
        self.breakInput();
        self.outgoing_changed.notify();
    }
};

fn wide(text: []const u8, out: *[1024]u16) error{BadPath}![*:0]const u16 {
    // UTF-16 never takes more units than UTF-8 takes bytes.
    if (text.len == 0 or text.len >= out.len or std.mem.indexOfScalar(u8, text, 0) != null) return error.BadPath;
    const len = std.unicode.utf8ToUtf16Le(out, text) catch return error.BadPath;
    out[len] = 0;
    return @ptrCast(out);
}

/// Arguments joined the way Windows programs take them apart again.
const CommandLine = struct {
    out: *[32 << 10]u16,
    len: usize = 0,

    fn add(self: *CommandLine, arg: []const u8) StartError!void {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.BadPath;
        if (self.len != 0) try self.put(' ');
        const quote = arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\n\x0b\"") != null;
        if (quote) try self.put('"');
        var view = (std.unicode.Utf8View.init(arg) catch return error.BadPath).iterator();
        var slashes: usize = 0;
        while (view.nextCodepoint()) |cp| {
            if (cp == '\\') {
                slashes += 1;
                try self.put('\\');
                continue;
            }
            // Before a quote every backslash counts double.
            if (cp == '"') for (0..slashes + 1) |_| try self.put('\\');
            slashes = 0;
            if (cp >= 0x10000) {
                try self.put(@intCast(0xd800 + ((cp - 0x10000) >> 10)));
                try self.put(@intCast(0xdc00 + ((cp - 0x10000) & 0x3ff)));
            } else try self.put(@intCast(cp));
        }
        if (quote) {
            for (0..slashes) |_| try self.put('\\');
            try self.put('"');
        }
    }
    fn put(self: *CommandLine, unit: u16) StartError!void {
        // Windows takes 32,767 units, the last one zero.
        if (self.len == self.out.len - 2) return error.CommandTooLong;
        self.out[self.len] = unit;
        self.len += 1;
    }
    fn end(self: *CommandLine) StartError!void {
        self.out[self.len] = 0;
    }
};

pub fn isWindowsPath(text: []const u8) bool {
    if (text.len >= 3 and std.ascii.isAlphabetic(text[0]) and text[1] == ':' and (text[2] == '\\' or text[2] == '/')) return true;
    return std.mem.startsWith(u8, text, "\\\\");
}

/// A path as Linux under WSL sees it: C:\a b\c is /mnt/c/a b/c, and
/// \\wsl.localhost\Distro\home is /home. A Linux path stays as it is.
pub fn toWslPath(path: []const u8, out: []u8) error{ BadPath, PathTooLong }![]const u8 {
    if (path.len == 0) return error.BadPath;
    if (path[0] == '/') {
        if (path.len > out.len) return error.PathTooLong;
        @memcpy(out[0..path.len], path);
        return out[0..path.len];
    }
    var rest = path;
    if (std.mem.startsWith(u8, rest, "\\\\?\\")) rest = rest[4..];
    var n: usize = 0;
    if (rest.len >= 3 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and (rest[2] == '\\' or rest[2] == '/')) {
        if (out.len < 6) return error.PathTooLong;
        @memcpy(out[0..5], "/mnt/");
        out[5] = std.ascii.toLower(rest[0]);
        n = 6;
        rest = rest[2..];
    } else {
        const share = for ([_][]const u8{ "\\\\wsl.localhost\\", "\\\\wsl$\\" }) |prefix| {
            if (std.ascii.startsWithIgnoreCase(rest, prefix)) break prefix;
        } else return error.BadPath;
        rest = rest[share.len..];
        rest = rest[std.mem.indexOfScalar(u8, rest, '\\') orelse return error.BadPath ..];
    }
    if (rest.len > out.len - n) return error.PathTooLong;
    for (rest, out[n..][0..rest.len]) |c, *to| to.* = if (c == '\\') '/' else c;
    return out[0 .. n + rest.len];
}

test "engine_process on macOS: events, the end, and what was said on the side" {
    if (!mac) return error.SkipZigTest;
    _ = on_mac;
    const testing = std.testing;
    const S = struct {
        var p: Process = undefined;
        fn next() !Event {
            for (0..100) |_| {
                const epoch = p.arrived.epoch.load(.acquire);
                if (p.poll()) |e| return e;
                p.arrived.wait(epoch, 100);
            }
            return error.NothingCame;
        }
    };
    S.p.init();
    try testing.expectError(error.NotFound, S.p.start(.{ .program = "/no/such/engine" }));
    // It answers once it was written to, and ends in its own way.
    const script = "echo aside >&2; echo '{\"ev\":\"loading\",\"fraction\":0.5}'; read line; echo nonsense; exit 3";
    try S.p.start(.{ .program = "/bin/sh", .args = &.{ "-c", script } });
    try testing.expectError(error.AlreadyRunning, S.p.start(.{ .program = "/bin/sh" }));
    try testing.expectEqual(0.5, (try S.next()).engine.loading);
    try S.p.cancel(1);
    try testing.expect(try S.next() == .bad_line);
    const e = (try S.next()).exited;
    try testing.expect(e.code == 3 and e.how == .failed and !e.asked);
    S.p.stop(1000);
    var tail: [32]u8 = undefined;
    try testing.expectEqualStrings("aside\n", S.p.errorTail(&tail));
    try testing.expectError(error.NotRunning, S.p.cancel(1));

    try S.p.start(.{ .program = "/bin/sh", .args = &.{ "-c", "kill -SEGV $$" } });
    try testing.expectEqual(How.crashed, (try S.next()).exited.how);
    S.p.stop(0);
    // One that listens to nobody.
    try S.p.start(.{ .program = "/bin/sleep", .args = &.{"60"} });
    S.p.kill();
    try testing.expectEqual(How.killed, (try S.next()).exited.how);
    S.p.stop(0);
}

const Win = struct {
    const Handle = *anyopaque;
    const StartupInfo = extern struct {
        size: u32,
        reserved: ?*anyopaque,
        desktop: ?*anyopaque,
        title: ?*anyopaque,
        place: [7]u32,
        flags: u32,
        show: u16,
        reserved_size: u16,
        reserved_bytes: ?*anyopaque,
        handles: [3]?Handle,
        attributes: ?*anyopaque,
    };
    const ProcessInformation = extern struct { process: Handle, thread: Handle, process_id: u32, thread_id: u32 };
    /// JOBOBJECT_EXTENDED_LIMIT_INFORMATION; only the flags are used.
    const JobLimits = extern struct { times: [2]i64, flags: u32, rest: [15]u64 };
    comptime {
        if (windows and @sizeOf(usize) == 8) {
            if (@sizeOf(JobLimits) != 144 or @offsetOf(JobLimits, "flags") != 16) @compileError("JOBOBJECT_EXTENDED_LIMIT_INFORMATION");
            if (@sizeOf(StartupInfo) != 112) @compileError("STARTUPINFOEXW");
        }
    }
    extern "kernel32" fn CreatePipe(*?Handle, *?Handle, ?*anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(Handle, u32, u32) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) c_int;
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?*anyopaque) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetInformationJobObject(Handle, u32, *const anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) c_int;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) c_int;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW([*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, c_int, u32, ?*const anyopaque, ?[*:0]const u16, *StartupInfo, *ProcessInformation) callconv(.winapi) c_int;
    extern "kernel32" fn ResumeThread(Handle) callconv(.winapi) u32;
    extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(Handle, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]const u16;
    extern "kernel32" fn FreeEnvironmentStringsW([*]const u16) callconv(.winapi) c_int;
};
