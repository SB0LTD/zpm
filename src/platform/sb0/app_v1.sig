//! ZPM SB0 application SDK v1.
//!
//! This module is the reusable userspace side of the consolidated SB0 ABI.
//! `sb0_abi` is ZPM's src/platform/sb0/abi_v0.sig (build.sig module
//! `sb0_abi`); applications retain no allocator or platform implementation
//! dependency.
//!
//! 1.1 adds the ABI revision 1 wrappers: Tcp (listen/accept/read/write/
//! shutdown/close/poll/peer on the net_obj handle), Storage.flush, entropy
//! and the UTC wall clock. Check `features()` before using them: a kernel
//! of revision 0 answers not_supported.

const sb0 = @import("sb0_abi");

pub const VERSION = "1.1.0";
pub const VERSION_MAJOR: u16 = 1;
pub const VERSION_MINOR: u16 = 1;
pub const VERSION_PATCH: u16 = 0;
pub const REQUIRED_ABI_VERSION: u16 = 0;
/// The ABI revision the server wrappers below need (TCP, flush, entropy,
/// wall clock).
pub const SERVER_ABI_REVISION: u16 = 1;

pub const DEFAULT_NET_HANDLE: sb0.Handle = 1;
pub const DEFAULT_STORAGE_HANDLE: sb0.Handle = 2;
pub const DEFAULT_QUEUE_DEPTH: u32 = 8;

pub const InitError = error{
    QueueCreateFailed,
    SubmissionMapFailed,
    CompletionMapFailed,
};

pub const SvcResult = extern struct { r0: u64, r1: u64, r2: u64 };

/// One trap: opcode in x8, arguments in x0-x2, results x0 (value), x1
/// (SB0Error) and x2 (extra). Through a global-assembly gate: the SB0
/// backend takes no register-named inline constraints (zpmSb0AppTrap's
/// name is unique so the SDK links beside other SB0 platform modules).
pub fn svc(opcode: sb0.SB0OpCode, x0: u64, x1: u64, x2: u64) SvcResult {
    var out: SvcResult = .{ .r0 = 0, .r1 = 0, .r2 = 0 };
    _ = zpmSb0AppTrap(@intFromEnum(opcode), x0, x1, x2, &out);
    return out;
}

extern fn zpmSb0AppTrap(op: u64, a0: u64, a1: u64, a2: u64, out: *SvcResult) callconv(.c) u64;

comptime {
    if (@import("builtin").cpu.arch == .aarch64) {
        asm (
            \\.global zpmSb0AppTrap
            \\.type zpmSb0AppTrap, %function
            \\.p2align 2
            \\zpmSb0AppTrap:
            \\  mov x9, x4
            \\  mov x8, x0
            \\  mov x0, x1
            \\  mov x1, x2
            \\  mov x2, x3
            \\  svc #0
            \\  stp x0, x1, [x9]
            \\  str x2, [x9, #16]
            \\  mov x0, x1
            \\  ret
        );
    }
}

pub fn debugPrint(message: []const u8) void {
    _ = svc(.debug_print, @intFromPtr(message.ptr), message.len, 0);
}

pub fn yield() void {
    _ = svc(.thread_yield, 0, 0, 0);
}

fn statusOf(raw: u64) sb0.SB0Error {
    return if (raw > 0xffff) .fault else @enumFromInt(@as(u16, @truncate(raw)));
}

/// The process's Boot Handoff Block (read-only, mapped for its lifetime).
pub fn bootHandoff() ?*const sb0.BootHandoffBlock {
    const info = svc(.process_info, 0, 0, 0);
    if (info.r1 != 0 or info.r0 == 0) return null;
    return @ptrFromInt(info.r0);
}

/// What the kernel implements, from the Boot Handoff Block.
pub fn features() sb0.Feature {
    const bhb = bootHandoff() orelse return .{};
    return @bitCast(bhb.feature_flags);
}

/// The additive ABI revision the kernel implements (0: before revision 1).
pub fn abiRevision() u16 {
    const bhb = bootHandoff() orelse return 0;
    return bhb.abi_revision;
}

/// The app's arguments (revision 1): NUL-terminated strings in order.
pub const Args = struct {
    block: []const u8,
    pos: usize = 0,

    pub fn next(self: *Args) ?[]const u8 {
        if (self.pos >= self.block.len) return null;
        const rest = self.block[self.pos..];
        var end: usize = 0;
        while (end < rest.len and rest[end] != 0) end += 1;
        self.pos += end + 1;
        return rest[0..end];
    }
};

/// The launcher's arguments, or null when none were given (use defaults).
pub fn args() ?Args {
    const bhb = bootHandoff() orelse return null;
    if (bhb.args_size == 0 or bhb.args_base == 0 or bhb.args_size > sb0.MAX_ARGS_BYTES) return null;
    const p: [*]const u8 = @ptrFromInt(bhb.args_base);
    return .{ .block = p[0..@intCast(bhb.args_size)] };
}

/// Fill `buffer` from the kernel CSPRNG (any length; split into
/// MAX_ENTROPY_FILL requests).
pub fn entropyFill(buffer: []u8) sb0.SB0Error {
    var done: usize = 0;
    while (done < buffer.len) {
        const chunk: usize = @intCast(@min(buffer.len - done, sb0.MAX_ENTROPY_FILL));
        const result = svc(.entropy_fill, @intFromPtr(buffer.ptr + done), chunk, 0);
        const st = statusOf(result.r1);
        if (st != .success) return st;
        if (result.r0 != chunk) return .fault;
        done += chunk;
    }
    return .success;
}

pub const WallTime = struct {
    /// Nanoseconds since 1970-01-01T00:00:00Z.
    unix_ns: u64,
    source: sb0.WallClockSource,
};

/// UTC wall-clock time, or null when the kernel has no dated clock.
pub fn timeWall() ?WallTime {
    const result = svc(.time_wall, 0, 0, 0);
    if (result.r1 != 0) return null;
    return .{ .unix_ns = result.r0, .source = @enumFromInt(result.r2) };
}

/// Monotonic counter ticks (BootHandoffBlock.timer_freq_hz per second).
pub fn timeNow() u64 {
    return svc(.time_now, 0, 0, 0).r0;
}

/// Sleep for `ticks` monotonic counter ticks (other threads run meanwhile).
pub fn sleepTicks(ticks: u64) void {
    _ = svc(.time_sleep, ticks, 0, 0);
}

pub const DeviceQueue = struct {
    device_handle: sb0.Handle,
    submission_handle: sb0.Handle,
    submission_header: *volatile sb0.RingHeader,
    submission_entries: [*]volatile sb0.SQE,
    completion_header: *volatile sb0.RingHeader,
    completion_entries: [*]volatile sb0.CQE,

    pub fn init(device_handle: sb0.Handle, depth: u32) InitError!DeviceQueue {
        const created = svc(.queue_create, depth, 0, device_handle);
        if (created.r1 != 0) return error.QueueCreateFailed;
        const submission_handle: sb0.Handle = @intCast(created.r0);
        const completion_handle: sb0.Handle = @intCast(created.r2);

        const submission = svc(.queue_map, submission_handle, 0, 0);
        if (submission.r1 != 0) return error.SubmissionMapFailed;
        const completion = svc(.queue_map, completion_handle, 0, 0);
        if (completion.r1 != 0) return error.CompletionMapFailed;

        return .{
            .device_handle = device_handle,
            .submission_handle = submission_handle,
            .submission_header = @ptrFromInt(submission.r0),
            .submission_entries = @ptrFromInt(submission.r2),
            .completion_header = @ptrFromInt(completion.r0),
            .completion_entries = @ptrFromInt(completion.r2),
        };
    }

    pub fn submit(self: *DeviceQueue, opcode: sb0.DeviceIoOp, params: [5]u64) sb0.CQE {
        const submission_index = self.submission_header.tail & self.submission_header.mask;
        self.submission_entries[submission_index] = .{
            .opcode = @intFromEnum(opcode),
            .handle = self.device_handle,
            .param = params,
        };
        releaseBarrier();
        self.submission_header.tail +%= 1;
        releaseBarrier();
        _ = svc(.queue_submit, self.submission_handle, 1, 0);
        acquireBarrier();
        const completion_index = self.completion_header.head & self.completion_header.mask;
        const result = self.completion_entries[completion_index];
        self.completion_header.head +%= 1;
        return result;
    }
};

pub const Network = struct {
    queue: DeviceQueue,

    pub fn init(device_handle: sb0.Handle) InitError!Network {
        return .{ .queue = try DeviceQueue.init(device_handle, DEFAULT_QUEUE_DEPTH) };
    }

    pub fn bind(self: *Network, port: u16, max_connections: u16) sb0.SB0Error {
        const result = self.queue.submit(.net_bind, .{ port, max_connections, 0, 0, 0 });
        return sb0.completionStatus(result.flags);
    }

    pub fn poll(self: *Network, events: []sb0.NetEvent) u32 {
        const result = self.queue.submit(.net_poll, .{
            @intFromPtr(events.ptr), events.len, 0, 0, 0,
        });
        if (sb0.completionStatus(result.flags) != .success) return 0;
        return @intCast(@as(u64, @bitCast(result.result)));
    }

    pub fn readStream(
        self: *Network,
        connection_id: u32,
        stream_id: u64,
        output: []u8,
    ) struct { bytes: u32, flags: sb0.NetStreamFlags, status: sb0.SB0Error } {
        const result = self.queue.submit(.net_stream_read, .{
            connection_id, stream_id, @intFromPtr(output.ptr), output.len, 0,
        });
        const status = sb0.completionStatus(result.flags);
        return .{
            .bytes = if (status == .success) @intCast(@as(u64, @bitCast(result.result))) else 0,
            .flags = @bitCast(@as(u16, @truncate(result.flags >> 16))),
            .status = status,
        };
    }

    pub fn writeStream(
        self: *Network,
        connection_id: u32,
        stream_id: u64,
        bytes: []const u8,
        fin: bool,
    ) u32 {
        const flags: sb0.NetWriteFlags = .{ .fin = fin };
        const result = self.queue.submit(.net_stream_write, .{
            connection_id, stream_id, @intFromPtr(bytes.ptr), bytes.len, @bitCast(flags),
        });
        if (sb0.completionStatus(result.flags) != .success) return 0;
        return @intCast(@as(u64, @bitCast(result.result)));
    }
};

pub const Storage = struct {
    queue: DeviceQueue,

    pub fn init(device_handle: sb0.Handle) InitError!Storage {
        return .{ .queue = try DeviceQueue.init(device_handle, DEFAULT_QUEUE_DEPTH) };
    }

    pub fn metadata(self: *Storage, output: *sb0.StorageMetadata) sb0.SB0Error {
        const result = self.queue.submit(.metadata, .{
            @intFromPtr(output), @sizeOf(sb0.StorageMetadata), 0, 0, 0,
        });
        return sb0.completionStatus(result.flags);
    }

    pub fn readAt(self: *Storage, offset: u64, output: []u8) sb0.SB0Error {
        const result = self.queue.submit(.read_at, .{
            offset, @intFromPtr(output.ptr), output.len, 0, 0,
        });
        return sb0.completionStatus(result.flags);
    }

    pub fn writeAt(self: *Storage, offset: u64, bytes: []const u8) sb0.SB0Error {
        const result = self.queue.submit(.write_at, .{
            offset, @intFromPtr(bytes.ptr), bytes.len, 0, 0,
        });
        return sb0.completionStatus(result.flags);
    }

    /// Durable barrier: every write that completed before it is on stable
    /// media once this returns success (revision 1).
    pub fn flush(self: *Storage) sb0.SB0Error {
        const result = self.queue.submit(.flush, .{ 0, 0, 0, 0, 0 });
        return sb0.completionStatus(result.flags);
    }
};

/// TCP server sockets over the net_obj handle (ABI revision 1). Ids are
/// opaque; every call is non-blocking (would_block: poll, then sleep or
/// yield). One Tcp (one queue) per thread: DeviceQueue is not shared.
pub const Tcp = struct {
    queue: DeviceQueue,

    pub const Id = struct { id: u32 = 0, status: sb0.SB0Error };
    pub const Io = struct { bytes: usize = 0, status: sb0.SB0Error, flags: sb0.TcpFlags = .{} };

    pub fn init(device_handle: sb0.Handle) InitError!Tcp {
        return .{ .queue = try DeviceQueue.init(device_handle, DEFAULT_QUEUE_DEPTH) };
    }

    /// Listen on `port` (local_ip all zero: every address). backlog 0: the
    /// kernel default.
    pub fn listen(self: *Tcp, port: u16, backlog: u16, local_ip: [4]u8) Id {
        const ip: u64 = @as(u32, @bitCast(local_ip));
        const result = self.queue.submit(.tcp_listen, .{ port, backlog, ip, 0, 0 });
        return idOf(result);
    }

    /// The next connection of a listener (would_block: none yet).
    pub fn accept(self: *Tcp, listener: u32, peer_out: ?*sb0.TcpEndpoints) Id {
        const result = self.queue.submit(.tcp_accept, .{
            listener, if (peer_out) |p| @intFromPtr(p) else 0, 0, 0, 0,
        });
        return idOf(result);
    }

    /// Bytes received (bytes 0 + flags.fin: the peer finished).
    pub fn read(self: *Tcp, connection: u32, output: []u8) Io {
        const result = self.queue.submit(.tcp_read, .{
            connection, @intFromPtr(output.ptr), output.len, 0, 0,
        });
        return ioOf(result);
    }

    /// Queue bytes to send; fewer than asked is normal.
    pub fn write(self: *Tcp, connection: u32, bytes: []const u8) Io {
        const result = self.queue.submit(.tcp_write, .{
            connection, @intFromPtr(bytes.ptr), bytes.len, 0, 0,
        });
        return ioOf(result);
    }

    /// Stop sending (FIN after queued bytes); reading continues.
    pub fn shutdownWrite(self: *Tcp, connection: u32) sb0.SB0Error {
        const result = self.queue.submit(.tcp_shutdown, .{
            connection, @intFromEnum(sb0.TcpShutdown.write), 0, 0, 0,
        });
        return sb0.completionStatus(result.flags);
    }

    /// Close a connection (orderly, or RST with abort) or a listener.
    pub fn close(self: *Tcp, id: u32, abort: bool) sb0.SB0Error {
        const flags: sb0.TcpCloseFlags = .{ .abort = abort };
        const result = self.queue.submit(.tcp_close, .{ id, @bitCast(flags), 0, 0, 0 });
        return sb0.completionStatus(result.flags);
    }

    /// Fill every entry's revents; returns how many have any.
    pub fn poll(self: *Tcp, entries: []sb0.TcpPollEntry) Io {
        const result = self.queue.submit(.tcp_poll, .{
            @intFromPtr(entries.ptr), entries.len, 0, 0, 0,
        });
        return ioOf(result);
    }

    /// Both endpoints of a connection (a listener: its local one).
    pub fn peer(self: *Tcp, id: u32, output: *sb0.TcpEndpoints) sb0.SB0Error {
        const result = self.queue.submit(.tcp_peer, .{ id, @intFromPtr(output), 0, 0, 0 });
        return sb0.completionStatus(result.flags);
    }

    fn idOf(result: sb0.CQE) Id {
        const st = sb0.completionStatus(result.flags);
        return .{ .id = if (st == .success) @truncate(@as(u64, @bitCast(result.result))) else 0, .status = st };
    }

    fn ioOf(result: sb0.CQE) Io {
        const st = sb0.completionStatus(result.flags);
        return .{
            .bytes = if (st == .success) @intCast(@as(u64, @bitCast(result.result))) else 0,
            .status = st,
            .flags = @bitCast(@as(u16, @truncate(result.flags >> 16))),
        };
    }
};

fn releaseBarrier() void {
    asm volatile ("dmb ishst" ::: .{ .memory = true });
}

fn acquireBarrier() void {
    asm volatile ("dmb ishld" ::: .{ .memory = true });
}
