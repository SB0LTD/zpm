//! Native SB0 system-call adapter for the hosted-parity platform backends
//! (db_file, tcp_server, entropy, wall_clock, worker_thread, page_region).
//!
//! The ONLY place that knows opcode numbers, register conventions and wire
//! layouts. Everything in the existing consolidated v0 ABI (process_info,
//! queues, threads, time_now, debug_print) mirrors galaxy src/abi/sb0_v0.sig.
//! The `pending` group is the server-parity extension the ABI lane is
//! publishing in zpm as src/platform/sb0/abi_v0.sig; until it lands these
//! numbers are this adapter's proposal, and a kernel without them answers
//! `not_supported`, which every backend turns into its documented
//! unavailable error (never a fake result).
//!
//! Wired as the named module `sb0_sys` into every platform module of an SB0
//! build (a file may belong to only one module); hosted builds never import
//! it. See tools/check_sb0_platform.sh for the wiring.
//!
//! No allocator. Every function is a single trap or a fixed-size ring step.
const builtin = @import("builtin");

pub const is_sb0 = builtin.os.tag == .sb0;

pub const Handle = u32;
pub const page_bytes: usize = 4096;

/// SB0Error (CQE low 16 bits / x1 after a trap).
pub const Status = enum(u32) {
    success = 0,
    invalid_handle = 1,
    permission_denied = 2,
    out_of_memory = 3,
    invalid_argument = 4,
    resource_busy = 5,
    not_found = 6,
    already_exists = 7,
    timeout = 8,
    queue_full = 9,
    queue_empty = 10,
    would_block = 11,
    interrupted = 12,
    not_supported = 13,
    quota_exceeded = 14,
    generation_mismatch = 15,
    fault = 16,
    _,
};

pub const op = struct {
    pub const process_exit: u16 = 0x0000;
    pub const process_info: u16 = 0x0001;
    pub const memobj_create: u16 = 0x0100;
    pub const memobj_map: u16 = 0x0101;
    pub const memobj_unmap: u16 = 0x0102;
    pub const queue_create: u16 = 0x0200;
    pub const queue_map: u16 = 0x0201;
    pub const queue_submit: u16 = 0x0202;
    pub const thread_create: u16 = 0x0400;
    pub const thread_exit: u16 = 0x0401;
    pub const thread_join: u16 = 0x0402;
    pub const thread_yield: u16 = 0x0403;
    pub const thread_sleep_until: u16 = 0x0406;
    pub const time_now: u16 = 0x0800;
    pub const debug_print: u16 = 0x0f00;

    /// Server-parity extension (pending in the ABI lane).
    pub const pending = struct {
        /// x0 = destination, x1 = length (<= 256): fills every byte from the
        /// kernel CSPRNG or fails. x0 = bytes written.
        pub const entropy_fill: u16 = 0x0804;
        /// x0 = microseconds since 1970-01-01 UTC (signed in u64).
        pub const time_wall: u16 = 0x0805;
        /// x0 = IPv4 address (network order bytes in the low 32 bits),
        /// x1 = port (0: kernel-assigned), x2 = backlog. x0 = listener id.
        pub const tcp_listen: u16 = 0x0a00;
        /// x0 = listener id. x0 = connection id, or would_block.
        pub const tcp_accept: u16 = 0x0a01;
        /// x0 = id, x1 = buffer, x2 = length. x0 = bytes (0 = orderly EOF),
        /// or would_block. x3 = 1 peeks without consuming.
        pub const tcp_read: u16 = 0x0a02;
        /// x0 = id, x1 = buffer, x2 = length. x0 = bytes accepted, or would_block.
        pub const tcp_write: u16 = 0x0a03;
        /// x0 = id (listener or connection).
        pub const tcp_close: u16 = 0x0a04;
        /// x0 = PollItem array, x1 = count, x2 = timeout ms. x0 = ready count.
        /// Blocks only the calling thread.
        pub const tcp_poll: u16 = 0x0a05;
        /// x0 = id. x0 = local port.
        pub const tcp_local_port: u16 = 0x0a06;
    };
};

/// Storage device-queue operations (SQE.opcode on the storage handle).
pub const storage_op = struct {
    pub const read_at: u16 = 0x0030;
    pub const metadata: u16 = 0x0031;
    pub const write_at: u16 = 0x0032;
    /// Pending: every completed write_at reaches stable media before this
    /// completes (a device cache flush / FUA barrier).
    pub const flush: u16 = 0x0033;
};

pub const default_storage_handle: Handle = 2;

/// tcp_poll item: the same shape as a POSIX pollfd so tcp_server's generic
/// poll loop fills and reads it unchanged.
pub const PollItem = extern struct { fd: i32, events: i16, revents: i16 };
pub const POLL = struct {
    pub const IN: i16 = 0x001;
    pub const PRI: i16 = 0x002;
    pub const OUT: i16 = 0x004;
    pub const ERR: i16 = 0x008;
    pub const HUP: i16 = 0x010;
    pub const NVAL: i16 = 0x020;
};

pub const ThreadParams = extern struct {
    entry: u64 = 0,
    arg: u64 = 0,
    stack_size: u64 = 0,
    tls_size: u64 = 0,
    priority: u8 = 128,
    _reserved: [7]u8 = @splat(0),
};
/// Kernel limits for native thread stacks (galaxy sb0_native_threads).
pub const min_thread_stack: u64 = 64 * 1024;
pub const max_thread_stack: u64 = 8 * 1024 * 1024;

pub const StorageMetadata = extern struct {
    block_size: u32 = 512,
    read_only: u32 = 1,
    block_count: u64 = 0,
    max_transfer_bytes: u32 = 64 * 1024,
    _reserved: [3]u32 = @splat(0),
};

pub const Result = struct { value: u64, status: Status, extra: u64 };

const Registers = extern struct { x0: u64 = 0, x1: u64 = 0, x2: u64 = 0 };
/// zpmSb0Trap(opcode, a, b, c, d, out): x8 = opcode, x0..x3 = a..d; stores
/// the kernel's x0..x2 into out. A plain AAPCS64 function (the SB0 backend
/// accepts global asm, not register-pinned inline asm operands).
extern fn zpmSb0Trap(u64, u64, u64, u64, u64, *Registers) callconv(.c) void;

comptime {
    if (is_sb0 and builtin.cpu.arch == .aarch64) {
        asm (
            \\.global zpmSb0Trap
            \\.type zpmSb0Trap, %function
            \\.p2align 2
            \\zpmSb0Trap:
            \\  mov x9, x5
            \\  mov x8, x0
            \\  mov x0, x1
            \\  mov x1, x2
            \\  mov x2, x3
            \\  mov x3, x4
            \\  svc #0
            \\  str x0, [x9]
            \\  str x1, [x9, #8]
            \\  str x2, [x9, #16]
            \\  ret
        );
    }
}

pub fn trap(opcode: u16, a: u64, b: u64, c: u64, d: u64) Result {
    if (comptime !is_sb0 or builtin.cpu.arch != .aarch64) return .{ .value = 0, .status = .not_supported, .extra = 0 };
    var out: Registers = .{};
    zpmSb0Trap(opcode, a, b, c, d, &out);
    return .{ .value = out.x0, .status = @enumFromInt(@as(u32, @truncate(out.x1))), .extra = out.x2 };
}

pub fn debugPrint(message: []const u8) void {
    _ = trap(op.debug_print, @intFromPtr(message.ptr), message.len, 0, 0);
}

pub fn yield() void {
    _ = trap(op.thread_yield, 0, 0, 0, 0);
}

// ── Boot handoff block and time ──────────────────────────────────────────

const BhbPrefix = extern struct {
    magic: u32,
    version: u16,
    flags: u16,
    process_id: u32,
    parent_id: u32,
    stack_base: u64,
    stack_size: u64,
    heap_base: u64,
    heap_size: u64,
    image_base: u64,
    image_size: u64,
    timer_freq_hz: u64,
    boot_timestamp_ticks: u64,
};
const bhb_magic: u32 = 0x53423048;

var cached_freq: u64 = 0;

/// Ticks per second of time_now, from the BHB (process_info x0).
pub fn timerFrequency() u64 {
    const known = @atomicLoad(u64, &cached_freq, .monotonic);
    if (known != 0) return known;
    const info = trap(op.process_info, 0, 0, 0, 0);
    if (info.status != .success or info.value == 0) return 0;
    const bhb: *const volatile BhbPrefix = @ptrFromInt(info.value);
    if (bhb.magic != bhb_magic) return 0;
    const freq = bhb.timer_freq_hz;
    @atomicStore(u64, &cached_freq, freq, .monotonic);
    return freq;
}

pub fn ticks() u64 {
    return trap(op.time_now, 0, 0, 0, 0).value;
}

/// Monotonic nanoseconds since boot; 0 when the BHB has no timer frequency.
pub fn monotonicNs() u64 {
    const freq = timerFrequency();
    if (freq == 0) return 0;
    const now = ticks();
    return @intCast((@as(u128, now) * 1_000_000_000) / freq);
}

pub fn ticksFromMs(ms: u64) u64 {
    const freq = timerFrequency();
    if (freq == 0) return 0;
    return @intCast(@min((@as(u128, ms) * freq) / 1000, ~@as(u64, 0)));
}

pub fn sleepUntil(deadline_ticks: u64) void {
    _ = trap(op.thread_sleep_until, deadline_ticks, 0, 0, 0);
}

pub fn wallMicros() ?i64 {
    const r = trap(op.pending.time_wall, 0, 0, 0, 0);
    if (r.status != .success) return null;
    return @bitCast(r.value);
}

/// Fill from the kernel entropy source. false: unavailable (never partial).
pub fn entropyFill(out: []u8) bool {
    var done: usize = 0;
    while (done < out.len) {
        const count = @min(out.len - done, 256);
        const r = trap(op.pending.entropy_fill, @intFromPtr(out.ptr + done), count, 0, 0);
        if (r.status == .interrupted) continue;
        if (r.status != .success or r.value != count) return false;
        done += count;
    }
    return true;
}

// ── Threads ──────────────────────────────────────────────────────────────

pub fn threadCreate(params: *const ThreadParams) ?Handle {
    const r = trap(op.thread_create, @intFromPtr(params), 0, 0, 0);
    if (r.status != .success or r.value == 0) return null;
    return @intCast(r.value);
}

/// Waits without a deadline. true once the thread has exited.
pub fn threadJoin(handle: Handle) bool {
    while (true) {
        const r = trap(op.thread_join, handle, 0, 0, 0);
        if (r.status == .interrupted) continue;
        return r.status == .success;
    }
}

pub fn threadExit(code: u64) noreturn {
    _ = trap(op.thread_exit, code, 0, 0, 0);
    while (true) {
        yield();
    }
}

// ── Memory objects ───────────────────────────────────────────────────────

/// memobj_create(x0 = bytes, x1 = MemObjFlags{readable, writable}) then
/// memobj_map(x0 = handle, x1 = 0 (kernel-chosen address), x2 = MapFlags
/// {guard_below, guard_above}). null when the kernel has no memory objects.
pub fn mapAnonymous(bytes: usize) ?[*]u8 {
    const flags: u64 = 0b11; // readable | writable
    const created = trap(op.memobj_create, bytes, flags, 0, 0);
    if (created.status != .success or created.value == 0) return null;
    const mapped = trap(op.memobj_map, created.value, 0, 0b110, 0);
    if (mapped.status != .success or mapped.value == 0) return null;
    return @ptrFromInt(mapped.value);
}

pub fn unmap(address: [*]u8, bytes: usize) bool {
    return trap(op.memobj_unmap, @intFromPtr(address), bytes, 0, 0).status == .success;
}

// ── Storage device queue ─────────────────────────────────────────────────

const SQE = extern struct {
    opcode: u16 = 0,
    flags: u16 = 0,
    handle: Handle = 0,
    user_data: u64 = 0,
    param: [5]u64 = @splat(0),
    _reserved: [8]u8 = @splat(0),
};
const CQE = extern struct { user_data: u64 = 0, result: i64 = 0, flags: u32 = 0, _reserved: u32 = 0 };
const RingHeader = extern struct {
    head: u32 align(64) = 0,
    _pad_head: [60]u8 = @splat(0),
    tail: u32 align(64) = 0,
    _pad_tail: [60]u8 = @splat(0),
    mask: u32 = 0,
    depth: u32 = 0,
    flags: u32 = 0,
    _reserved: u32 = 0,
};

/// One synchronous device queue (the kernel completes each submission before
/// queue_submit returns, as app_v1.DeviceQueue assumes). Not thread-safe:
/// the owner serializes access.
pub const DeviceQueue = struct {
    device: Handle,
    submission: Handle,
    sq_header: *volatile RingHeader,
    sq_entries: [*]volatile SQE,
    cq_header: *volatile RingHeader,
    cq_entries: [*]volatile CQE,

    pub fn init(device: Handle, depth: u32) ?DeviceQueue {
        const created = trap(op.queue_create, depth, 0, device, 0);
        if (created.status != .success) return null;
        const sq = trap(op.queue_map, created.value, 0, 0, 0);
        if (sq.status != .success) return null;
        const cq = trap(op.queue_map, created.extra, 0, 0, 0);
        if (cq.status != .success) return null;
        return .{
            .device = device,
            .submission = @intCast(created.value),
            .sq_header = @ptrFromInt(sq.value),
            .sq_entries = @ptrFromInt(sq.extra),
            .cq_header = @ptrFromInt(cq.value),
            .cq_entries = @ptrFromInt(cq.extra),
        };
    }

    pub const Completion = struct { status: Status, result: i64 };

    pub fn submit(self: *DeviceQueue, opcode: u16, params: [5]u64) Completion {
        const index = self.sq_header.tail & self.sq_header.mask;
        self.sq_entries[index] = .{ .opcode = opcode, .handle = self.device, .param = params };
        barrier();
        self.sq_header.tail +%= 1;
        barrier();
        const submitted = trap(op.queue_submit, self.submission, 1, 0, 0);
        if (submitted.status != .success) return .{ .status = submitted.status, .result = 0 };
        barrier();
        const at = self.cq_header.head & self.cq_header.mask;
        const done = self.cq_entries[at];
        self.cq_header.head +%= 1;
        return .{ .status = @enumFromInt(done.flags & 0xffff), .result = done.result };
    }
};

fn barrier() void {
    if (comptime is_sb0 and builtin.cpu.arch == .aarch64) asm volatile ("dmb ish" ::: .{ .memory = true });
}

/// The delegated storage window as a block_fs device: 512-byte aligned,
/// at most `max_transfer` bytes per operation, plus a stable-media flush.
pub const StorageDevice = struct {
    queue: DeviceQueue,
    size_bytes: u64,
    sector_bytes: u32,
    max_transfer: u32,
    pub const Error = error{ DeviceUnavailable, DeviceReadFailed, DeviceWriteFailed, DeviceFlushFailed };

    pub fn open(handle: Handle) Error!StorageDevice {
        var queue = DeviceQueue.init(handle, 8) orelse return error.DeviceUnavailable;
        var meta: StorageMetadata = .{};
        const r = queue.submit(storage_op.metadata, .{ @intFromPtr(&meta), @sizeOf(StorageMetadata), 0, 0, 0 });
        if (r.status != .success or meta.read_only != 0 or meta.block_size == 0) return error.DeviceUnavailable;
        return .{
            .queue = queue,
            .size_bytes = @as(u64, meta.block_count) * meta.block_size,
            .sector_bytes = meta.block_size,
            .max_transfer = @max(meta.max_transfer_bytes, meta.block_size),
        };
    }
    pub fn read(self: *StorageDevice, offset: u64, out: []u8) Error!void {
        const r = self.queue.submit(storage_op.read_at, .{ offset, @intFromPtr(out.ptr), out.len, 0, 0 });
        if (r.status != .success) return error.DeviceReadFailed;
    }
    pub fn write(self: *StorageDevice, offset: u64, bytes: []const u8) Error!void {
        const r = self.queue.submit(storage_op.write_at, .{ offset, @intFromPtr(bytes.ptr), bytes.len, 0, 0 });
        if (r.status != .success) return error.DeviceWriteFailed;
    }
    pub fn flush(self: *StorageDevice) Error!void {
        const r = self.queue.submit(storage_op.flush, .{ 0, 0, 0, 0, 0 });
        if (r.status != .success) return error.DeviceFlushFailed;
    }
};

// ── TCP (pending) ────────────────────────────────────────────────────────

pub const TcpResult = union(enum) { ok: u64, would_block, failed: Status };

fn tcpResult(r: Result) TcpResult {
    return switch (r.status) {
        .success => .{ .ok = r.value },
        .would_block => .would_block,
        else => .{ .failed = r.status },
    };
}

pub fn tcpListen(address: [4]u8, port: u16, backlog: u32) TcpResult {
    return tcpResult(trap(op.pending.tcp_listen, @as(u32, @bitCast(address)), port, backlog, 0));
}
pub fn tcpAccept(listener: i32) TcpResult {
    return tcpResult(trap(op.pending.tcp_accept, @intCast(listener), 0, 0, 0));
}
pub fn tcpRead(id: i32, out: []u8, peek: bool) TcpResult {
    return tcpResult(trap(op.pending.tcp_read, @intCast(id), @intFromPtr(out.ptr), out.len, @intFromBool(peek)));
}
pub fn tcpWrite(id: i32, bytes: []const u8) TcpResult {
    return tcpResult(trap(op.pending.tcp_write, @intCast(id), @intFromPtr(bytes.ptr), bytes.len, 0));
}
pub fn tcpClose(id: i32) void {
    _ = trap(op.pending.tcp_close, @intCast(id), 0, 0, 0);
}
pub fn tcpPoll(items: []PollItem, timeout_ms: u32) TcpResult {
    return tcpResult(trap(op.pending.tcp_poll, @intFromPtr(items.ptr), items.len, timeout_ms, 0));
}
pub fn tcpLocalPort(id: i32) TcpResult {
    return tcpResult(trap(op.pending.tcp_local_port, @intCast(id), 0, 0, 0));
}

comptime {
    if (@sizeOf(SQE) != 64 or @sizeOf(CQE) != 24 or @sizeOf(ThreadParams) != 40 or
        @sizeOf(StorageMetadata) != 32 or @sizeOf(PollItem) != 8) @compileError("SB0 wire layout drift");
}
