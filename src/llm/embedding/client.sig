//! The app's side of an embedding engine: a child process that is asked and
//! waited for. Made for a service thread, never for the one that draws.
//! `cancel` may come from any thread.
//!
//!     var client: Client = undefined;             // static: about 2 MiB
//!     client.init();
//!     try client.start(.{ .program = "C:\\sbai\\embed_engine.exe", .model = "C:\\models\\multilingual-e5-small" });
//!     try base.setEmbedder(client.embedder(search.Embedder), memory, present, buffers);
//!
//! Windows and macOS (client_mac.sig). No allocator.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.sig");
const windows = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;
const supported = windows or mac;
const Mac = if (mac) @import("client_mac.sig") else struct {
    const Child = struct {};
};

pub const Purpose = protocol.Purpose;

pub const Launch = struct {
    /// Whole path of embed_engine.exe.
    program: []const u8,
    /// Folder with the model's files.
    model: []const u8,
    /// 0: the engine picks, at most half of the processors.
    threads: u32 = 0,
    /// Longest wait for the model to load.
    patience_ms: u32 = 60_000,
};

pub const StartError = error{ Unsupported, BadPath, NotFound, StartFailed, EngineEnded, TimedOut, BadAnswer, LoadFailed };
pub const Error = error{
    NotRunning,
    /// The process is gone: `start` it again.
    EngineEnded,
    TimedOut,
    BadAnswer,
    /// The engine refused or failed; `message()` says why.
    Refused,
    Cancelled,
    TooLong,
    BadText,
};

pub const Info = struct { tokens: u32 = 0, truncated: bool = false };

pub const Client = struct {
    child: Mac.Child,
    process: ?Handle,
    job: ?Handle,
    input: ?Handle,
    output: ?Handle,
    errors: ?Handle,
    timer: ?Handle,
    running: bool,
    next_id: u64,
    dimension: u32,
    max_tokens: u32,
    max_texts: u32,
    /// Texts so far whose end had no part in the vector.
    truncated: u64,
    cancelled: std.atomic.Value(bool),
    /// Longest silence of the engine while it works.
    patience_ms: u32,
    name_buffer: [128]u8,
    name_len: usize,
    said: [512]u8,
    said_len: usize,
    /// The last it wrote on its error stream.
    heard: [4096]u8,
    heard_len: usize,
    lines: protocol.Lines(1 << 16),
    events: protocol.EventStore,
    line: [protocol.max_line]u8,

    pub fn init(self: *Client) void {
        self.child = .{};
        self.process = null;
        self.job = null;
        self.input = null;
        self.output = null;
        self.errors = null;
        self.heard_len = 0;
        self.timer = null;
        self.running = false;
        self.next_id = 1;
        self.dimension = 0;
        self.truncated = 0;
        self.cancelled = .init(false);
        self.patience_ms = 30_000;
        self.name_len = 0;
        self.said_len = 0;
    }

    /// Starts the engine and waits until its model is loaded.
    pub fn start(self: *Client, launch: Launch) StartError!void {
        if (!supported) return error.Unsupported;
        self.stop();
        self.lines.reset();
        self.said_len = 0;
        self.truncated = 0;
        self.cancelled.store(false, .release);
        errdefer self.close();
        try self.spawn(launch);
        self.running = true;
        while (true) switch (self.wait(launch.patience_ms, false) catch |err| return switch (err) {
            error.TimedOut => error.TimedOut,
            error.EngineEnded => error.EngineEnded,
            else => error.BadAnswer,
        }) {
            .loading => {},
            .ready => |r| {
                if (r.dimension == 0 or r.dimension > protocol.max_dimension or r.max_texts == 0 or r.model.len == 0 or r.model.len > self.name_buffer.len) return error.BadAnswer;
                self.dimension = r.dimension;
                self.max_tokens = r.max_tokens;
                self.max_texts = @min(r.max_texts, protocol.max_texts);
                @memcpy(self.name_buffer[0..r.model.len], r.model);
                self.name_len = r.model.len;
                return;
            },
            .failed => |f| {
                self.say(f.message);
                return error.LoadFailed;
            },
            else => return error.BadAnswer,
        };
    }

    /// The model and what else decides its vectors.
    pub fn name(self: *const Client) []const u8 {
        return self.name_buffer[0..self.name_len];
    }
    /// What the engine said last about a failure.
    pub fn message(self: *const Client) []const u8 {
        return self.said[0..self.said_len];
    }

    /// What the engine wrote on its error stream since the last call, the end
    /// of it when it is much. It lasts until the client is used again.
    pub fn takeErrors(self: *Client) []const u8 {
        if (!supported) return "";
        self.drain();
        defer self.heard_len = 0;
        return self.heard[0..self.heard_len];
    }
    /// An engine whose error stream nobody reads would stop when it is full.
    fn drain(self: *Client) void {
        if (comptime mac) {
            while (true) {
                self.makeRoom();
                const n = Mac.Child.read(self.child.errors, self.heard[self.heard_len..]) orelse return;
                if (n == 0) return;
                self.heard_len += n;
            }
        }
        const pipe = self.errors orelse return;
        while (true) {
            var ready: u32 = 0;
            if (Win.PeekNamedPipe(pipe, null, 0, null, &ready, null) == 0 or ready == 0) return;
            self.makeRoom();
            var n: u32 = 0;
            if (Win.ReadFile(pipe, self.heard[self.heard_len..].ptr, @intCast(self.heard.len - self.heard_len), &n, null) == 0) return;
            self.heard_len += n;
        }
    }
    fn makeRoom(self: *Client) void {
        if (self.heard_len != self.heard.len) return;
        const half = self.heard.len / 2;
        std.mem.copyForwards(u8, self.heard[0..half], self.heard[half..]);
        self.heard_len = half;
    }

    /// Vectors of several texts, row by row in `out`; as many texts as there
    /// are, sent in groups the engine takes. `infos` is empty or one a text.
    pub fn embedMany(self: *Client, purpose: Purpose, texts: []const []const u8, out: []f32, infos: []Info) Error!void {
        if (!supported or !self.running) return error.NotRunning;
        std.debug.assert(out.len == texts.len * self.dimension);
        self.cancelled.store(false, .release);
        var at: usize = 0;
        while (at < texts.len) {
            // JSON writes a byte as six at worst.
            var bytes: usize = 256;
            var n: usize = 0;
            while (n < self.max_texts and at + n < texts.len) : (n += 1) {
                const more = texts[at + n].len * 6 + 4;
                if (bytes + more > self.line.len) break;
                bytes += more;
            }
            if (n == 0) return error.TooLong;
            try self.group(purpose, texts[at..][0..n], out[at * self.dimension ..][0 .. n * self.dimension], if (infos.len == 0) &.{} else infos[at..][0..n]);
            at += n;
        }
    }

    fn group(self: *Client, purpose: Purpose, texts: []const []const u8, out: []f32, infos: []Info) Error!void {
        const id = self.next_id;
        self.next_id += 1;
        const line = protocol.writeRequest(&self.line, .{ .embed = .{ .id = id, .purpose = purpose, .texts = texts } }) catch |err| return switch (err) {
            error.Full => error.TooLong,
            error.BadText => error.BadText,
        };
        try self.write(line);
        var got: usize = 0;
        var told = false;
        while (true) {
            const event = self.wait(self.patience_ms, !told) catch |err| {
                if (err != error.Cancelled) {
                    // Whatever it says later would answer the wrong question.
                    self.close();
                    return err;
                }
                told = true;
                var small: [64]u8 = undefined;
                try self.write(protocol.writeRequest(&small, .{ .cancel = id }) catch unreachable);
                continue;
            };
            switch (event) {
                .vector => |v| {
                    if (v.id != id or v.index != got or got == texts.len) return self.broken();
                    protocol.decodeVector(v.data, out[got * self.dimension ..][0..self.dimension]) catch return self.broken();
                    if (infos.len != 0) infos[got] = .{ .tokens = v.tokens, .truncated = v.truncated };
                    if (v.truncated) self.truncated += 1;
                    got += 1;
                },
                .done => |d| {
                    if (d.id != id) return self.broken();
                    if (d.reason == .cancelled) return error.Cancelled;
                    return if (got == texts.len) {} else self.broken();
                },
                .failed => |f| {
                    self.say(f.message);
                    if (f.id == null or f.id.? != id) return self.broken();
                    return error.Refused;
                },
                else => return self.broken(),
            }
        }
    }

    /// Ends the `embedMany` or `embed` under way with error.Cancelled.
    pub fn cancel(self: *Client) void {
        self.cancelled.store(true, .release);
    }

    /// As `Embedder`, the type of knowledge/search.sig, wants it. The client
    /// must be started, and stay where it is.
    pub fn embedder(self: *Client, comptime Embedder: type) Embedder {
        const Adapter = struct {
            fn embed(ctx: *anyopaque, purpose: Embedder.Purpose, text: []const u8, out: []f32) error{EmbeddingFailed}!void {
                const client: *Client = @ptrCast(@alignCast(ctx));
                const p: Purpose = switch (purpose) {
                    .passage => .passage,
                    .query => .query,
                };
                if (out.len != client.dimension) return error.EmbeddingFailed;
                client.embedMany(p, &.{text}, out, &.{}) catch return error.EmbeddingFailed;
            }
        };
        return .{ .ctx = self, .name = self.name(), .dimension = self.dimension, .embed = &Adapter.embed };
    }

    /// Asks the engine to end, waits a moment, ends it.
    pub fn stop(self: *Client) void {
        if (!supported) return;
        if (self.running) {
            self.write(protocol.writeRequest(&self.line, .quit) catch unreachable) catch {};
            if (mac) self.child.leave(1000) else if (self.process) |p| _ = Win.WaitForSingleObject(p, 1000);
        }
        self.close();
    }

    fn broken(self: *Client) Error {
        self.close();
        return error.BadAnswer;
    }
    fn say(self: *Client, text: []const u8) void {
        self.said_len = @min(text.len, self.said.len);
        @memcpy(self.said[0..self.said_len], text[0..self.said_len]);
    }

    /// Whatever is left of the process ends with its job.
    fn close(self: *Client) void {
        if (!supported) return;
        self.drain();
        if (comptime mac) {
            self.child.end();
            self.running = false;
            return;
        }
        for ([_]*?Handle{ &self.input, &self.output, &self.errors, &self.timer, &self.job, &self.process }) |slot| {
            if (slot.*) |h| _ = Win.CloseHandle(h);
            slot.* = null;
        }
        self.running = false;
    }

    fn write(self: *Client, bytes: []const u8) Error!void {
        if (comptime mac) {
            if (self.child.input < 0) return error.NotRunning;
            if (self.child.write(bytes)) return;
            self.close();
            return error.EngineEnded;
        }
        var rest = bytes;
        while (rest.len > 0) {
            var n: u32 = 0;
            if (Win.WriteFile(self.input orelse return error.NotRunning, rest.ptr, @intCast(rest.len), &n, null) == 0) {
                self.close();
                return error.EngineEnded;
            }
            rest = rest[n..];
        }
    }

    /// The next event; its texts last until the next call.
    fn wait(self: *Client, patience_ms: u32, may_cancel: bool) Error!protocol.Event {
        const from = now();
        while (true) {
            while (self.lines.next()) |item| switch (item) {
                .line => |line| {
                    if (std.mem.trim(u8, line, " \r").len == 0) continue;
                    return protocol.decodeEvent(line, &self.events) catch |err| switch (err) {
                        error.UnknownEvent => continue,
                        else => return error.BadAnswer,
                    };
                },
                .too_long => return error.BadAnswer,
            };
            self.drain();
            const space = self.lines.space();
            // On a Mac what is there is taken at once.
            var ready: u32 = 0;
            if (mac) {
                ready = @intCast(Mac.Child.read(self.child.output, space) orelse return error.EngineEnded);
            } else if (Win.PeekNamedPipe(self.output.?, null, 0, null, &ready, null) == 0) return error.EngineEnded;
            if (ready == 0) {
                if (may_cancel and self.cancelled.swap(false, .acq_rel)) return error.Cancelled;
                if (now() - from > patience_ms) return error.TimedOut;
                self.pause();
                continue;
            }
            if (mac) {
                self.lines.commit(ready);
                continue;
            }
            var n: u32 = 0;
            if (Win.ReadFile(self.output.?, space.ptr, @intCast(space.len), &n, null) == 0) return error.EngineEnded;
            self.lines.commit(n);
        }
    }

    /// Half a millisecond. `Sleep` would take up to sixteen, more than a
    /// question needs.
    fn pause(self: *Client) void {
        if (comptime mac) return self.child.pause();
        const due: i64 = -5000;
        if (self.timer) |t| if (Win.SetWaitableTimer(t, &due, 0, null, null, 0) != 0) {
            _ = Win.WaitForSingleObject(t, 20);
            return;
        };
        Win.Sleep(1);
    }

    fn spawn(self: *Client, launch: Launch) StartError!void {
        if (comptime mac) return self.child.start(launch.program, std.mem.trimEnd(u8, launch.model, "/"), launch.threads);
        var application: [1024]u16 = undefined;
        if (launch.program.len == 0 or launch.program.len >= application.len) return error.BadPath;
        const length = std.unicode.utf8ToUtf16Le(&application, launch.program) catch return error.BadPath;
        application[length] = 0;
        // Quotes cannot be in Windows paths; a backslash before the closing
        // one would hide it.
        const model = std.mem.trimEnd(u8, launch.model, "\\/");
        for ([_][]const u8{ launch.program, model }) |p| if (std.mem.findAny(u8, p, "\"\x00") != null) return error.BadPath;
        var narrow: [4096]u8 = undefined;
        const text = std.fmt.bufPrint(&narrow, "\"{s}\" --model \"{s}\" --threads {d}", .{ launch.program, model, launch.threads }) catch return error.BadPath;
        var command: [4097]u16 = undefined;
        const units = std.unicode.utf8ToUtf16Le(&command, text) catch return error.BadPath;
        command[units] = 0;

        // Null before Windows 10 1803: `pause` then sleeps.
        self.timer = Win.CreateWaitableTimerExW(null, null, 2, 0x1f0003);
        self.job = Win.CreateJobObjectW(null, null) orelse return error.StartFailed;
        var limits: Win.JobLimits = std.mem.zeroes(Win.JobLimits);
        // Gone with the last handle to the job; no crash dialog either.
        limits.flags = 0x2000 | 0x400;
        if (Win.SetInformationJobObject(self.job.?, 9, &limits, @sizeOf(Win.JobLimits)) == 0) return error.StartFailed;
        var child: [3]?Handle = .{ null, null, null };
        defer for (child) |h| if (h) |x| {
            _ = Win.CloseHandle(x);
        };
        if (Win.CreatePipe(&child[0], &self.input, null, 1 << 16) == 0) return error.StartFailed;
        if (Win.CreatePipe(&self.output, &child[1], null, 1 << 20) == 0) return error.StartFailed;
        if (Win.CreatePipe(&self.errors, &child[2], null, 1 << 16) == 0) return error.StartFailed;
        for (child) |h| if (Win.SetHandleInformation(h.?, 1, 1) == 0) return error.StartFailed;
        // Only these three pass to the child.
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
        // Suspended until in the job, no window, below normal priority: the
        // app and what the user does come first.
        const flags = 0x00000004 | 0x08000000 | 0x00080000 | 0x00004000;
        if (Win.CreateProcessW(@ptrCast(&application), @ptrCast(&command), null, null, 1, flags, null, null, &info, &made) == 0)
            return switch (Win.GetLastError()) {
                2, 3 => error.NotFound,
                else => error.StartFailed,
            };
        defer _ = Win.CloseHandle(made.thread);
        self.process = made.process;
        if (Win.AssignProcessToJobObject(self.job.?, made.process) == 0 or Win.ResumeThread(made.thread) == std.math.maxInt(u32)) {
            _ = Win.TerminateProcess(made.process, 1);
            return error.StartFailed;
        }
    }
};

/// Milliseconds of a clock that never goes back.
fn now() u64 {
    return if (mac) Mac.now() else Win.GetTickCount64();
}

const Handle = *anyopaque;
const Win = struct {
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
    extern "kernel32" fn CreatePipe(*?Handle, *?Handle, ?*anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(Handle, u32, u32) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) c_int;
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?*anyopaque) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetInformationJobObject(Handle, u32, *const anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) c_int;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) c_int;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW([*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, c_int, u32, ?*const anyopaque, ?[*:0]const u16, *StartupInfo, *ProcessInformation) callconv(.winapi) c_int;
    extern "kernel32" fn ResumeThread(Handle) callconv(.winapi) u32;
    extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
    extern "kernel32" fn PeekNamedPipe(Handle, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn CreateWaitableTimerExW(?*anyopaque, ?*anyopaque, u32, u32) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetWaitableTimer(Handle, *const i64, i32, ?*anyopaque, ?*anyopaque, c_int) callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
};

test "a program that is not there, and one that never started" {
    if (!supported) return error.SkipZigTest;
    if (mac) _ = Mac;
    const Static = struct {
        var client: Client = undefined;
    };
    Static.client.init();
    try std.testing.expectError(error.NotFound, Static.client.start(.{ .program = if (windows) "C:\\no\\such\\engine.exe" else "/no/such/engine", .model = if (windows) "C:\\x" else "/x" }));
    var out: [0]f32 = undefined;
    try std.testing.expectError(error.NotRunning, Static.client.embedMany(.query, &.{}, &out, &.{}));
    Static.client.stop();
}
