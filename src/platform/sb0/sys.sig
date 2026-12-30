//! Native SB0 system-call adapter for the hosted-parity platform backends
//! (db_file, tcp_server, entropy, wall_clock, worker_thread, page_region),
//! over the published consolidated ABI `sb0_abi` (abi_v0.sig, revision 1).
//!
//! The only place that knows register conventions and which ABI calls back
//! each backend. A kernel older than revision 1 answers the server calls
//! (TCP device ops, storage flush, entropy_fill, time_wall) with
//! not_supported, which every backend turns into its documented unavailable
//! error, never a fake result.
//!
//! Wired as the named module `sb0_sys` (depending on `sb0_abi`) into every
//! platform module of an SB0 build: a file may belong to one module only.
//! Hosted builds never import it. See tools/check_sb0_platform.sh.
//!
//! Traps go through one global-asm AAPCS64 stub: Sig 0.6.9's aarch64-sb0
//! backend rejects register-pinned inline-asm operands ("invalid constraint
//! '={x0}'"), which also keeps sb0_app's inline svc from building there.
//!
//! No allocator. Every function is a single trap or a fixed-size ring step.
const std = @import("std");
const builtin = @import("builtin");
pub const abi = @import("sb0_abi");

pub const is_sb0 = builtin.os.tag == .sb0;

pub const Handle = abi.Handle;
pub const page_bytes: usize = abi.PAGE_SIZE;
pub const default_net_handle: Handle = 1;
pub const default_storage_handle: Handle = 2;

/// abi.SB0Error, non-exhaustive so an unknown kernel status cannot trap.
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
comptime {
    for (@import("std").enums.values(abi.SB0Error)) |value| {
        if (value == ._max) continue;
        if (@intFromEnum(@field(Status, @tagName(value))) != @intFromEnum(value)) @compileError("SB0Error drift: " ++ @tagName(value));
    }
}

fn opcode(comptime name: abi.SB0OpCode) u16 {
    return @intFromEnum(name);
}
fn device(comptime name: abi.DeviceIoOp) u16 {
    return @intFromEnum(name);
}

pub const Result = struct { value: u64, status: Status, extra: u64 };

const Registers = extern struct { x0: u64 = 0, x1: u64 = 0, x2: u64 = 0 };
/// zpmSb0Trap(opcode, a, b, c, d, out): x8 = opcode, x0..x3 = a..d; stores
/// the kernel's x0..x2 into out.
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

/// zpmSb0CallOnStack(arg, entry, stack_top): calls entry(arg) with SP =
/// stack_top (16-byte aligned), then returns on the caller's stack.
extern fn zpmSb0CallOnStack(usize, *const fn (usize) callconv(.c) void, usize) callconv(.c) void;

comptime {
    if (is_sb0 and builtin.cpu.arch == .aarch64) {
        asm (
            \\.global zpmSb0CallOnStack
            \\.type zpmSb0CallOnStack, %function
            \\.p2align 2
            \\zpmSb0CallOnStack:
            \\  stp x29, x30, [sp, #-16]!
            \\  mov x29, sp
            \\  mov x3, sp
            \\  sub x2, x2, #16
            \\  mov sp, x2
            \\  str x3, [sp]
            \\  blr x1
            \\  ldr x3, [sp]
            \\  mov sp, x3
            \\  ldp x29, x30, [sp], #16
            \\  ret
        );
    }
}

/// Run `entry(arg)` on caller-owned stack memory (e.g. a page_region
/// reservation) instead of the kernel's process stack, which Galaxy caps at
/// 16 MiB. Returns when entry returns. No guard page: size it like a worker.
pub fn callOnStack(stack: []u8, arg: usize, entry: *const fn (usize) callconv(.c) void) void {
    if (comptime !is_sb0 or builtin.cpu.arch != .aarch64) return entry(arg);
    const top = (@intFromPtr(stack.ptr) + stack.len) & ~@as(usize, 15);
    zpmSb0CallOnStack(arg, entry, top);
}

pub fn trap(code: u16, a: u64, b: u64, c: u64, d: u64) Result {
    if (comptime !is_sb0 or builtin.cpu.arch != .aarch64) return .{ .value = 0, .status = .not_supported, .extra = 0 };
    var out: Registers = .{};
    zpmSb0Trap(code, a, b, c, d, &out);
    return .{ .value = out.x0, .status = @enumFromInt(@as(u32, @truncate(out.x1))), .extra = out.x2 };
}

pub fn debugPrint(message: []const u8) void {
    _ = trap(opcode(.debug_print), @intFromPtr(message.ptr), message.len, 0, 0);
}

pub fn yield() void {
    _ = trap(opcode(.thread_yield), 0, 0, 0, 0);
}

pub fn processExit(code: u64) noreturn {
    _ = trap(opcode(.process_exit), code, 0, 0, 0);
    while (true) yield();
}

// ── Boot handoff block and time ──────────────────────────────────────────

var cached_bhb: usize = 0;

/// The process's BHB (process_info x0), or null on a broken handoff.
pub fn bhb() ?*const volatile abi.BootHandoffBlock {
    var address = @atomicLoad(usize, &cached_bhb, .monotonic);
    if (address == 0) {
        const info = trap(opcode(.process_info), 0, 0, 0, 0);
        if (info.status != .success or info.value == 0) return null;
        address = @intCast(info.value);
        const block: *const volatile abi.BootHandoffBlock = @ptrFromInt(address);
        if (block.magic != abi.BHB_MAGIC) return null;
        @atomicStore(usize, &cached_bhb, address, .monotonic);
    }
    return @ptrFromInt(address);
}

/// Revision 1: the launcher's argument block (NUL-terminated strings, in
/// order; e.g. APP.MFT `arg=` lines), or empty when none was given or the
/// kernel predates revision 1. null: the BHB names a block larger than
/// MAX_ARGS_BYTES or at address 0 (a broken handoff).
pub fn arguments() ?[]const u8 {
    const block = bhb() orelse return &.{};
    if (block.abi_revision < 1 or block.args_size == 0) return &.{};
    if (block.args_base == 0 or block.args_size > abi.MAX_ARGS_BYTES) return null;
    const first: [*]const u8 = @ptrFromInt(block.args_base);
    return first[0..block.args_size];
}

/// Revision-1 feature bits the kernel announced (zero before revision 1).
pub fn features() abi.Feature {
    const block = bhb() orelse return .{};
    return @bitCast(block.feature_flags);
}

/// Ticks per second of time_now; 0 without a BHB.
pub fn timerFrequency() u64 {
    const block = bhb() orelse return 0;
    return block.timer_freq_hz;
}

pub fn ticks() u64 {
    return trap(opcode(.time_now), 0, 0, 0, 0).value;
}

/// ticks * scale / freq without 128-bit division (no compiler-rt helper).
fn scaleTicks(value: u64, scale: u64, freq: u64) u64 {
    const whole = value / freq;
    const rest = value % freq;
    return whole *| scale +| (rest *| scale) / freq;
}

/// Monotonic nanoseconds since boot; 0 when the BHB has no timer frequency.
pub fn monotonicNs() u64 {
    const freq = timerFrequency();
    if (freq == 0) return 0;
    return scaleTicks(ticks(), 1_000_000_000, freq);
}

pub fn ticksFromMs(ms: u64) u64 {
    const freq = timerFrequency();
    if (freq == 0) return 0;
    return scaleTicks(ms, freq, 1000);
}

pub fn sleepUntil(deadline_ticks: u64) void {
    _ = trap(opcode(.thread_sleep_until), deadline_ticks, 0, 0, 0);
}

/// Park the caller for a bounded backoff step: a few yields first, then
/// sleeps of 50 us doubling to 1 ms (state lives in `step`, start at 0).
/// Returns false once `deadline` (ticks) has passed.
pub fn backoff(step: *u64, deadline: u64) bool {
    const per_ms = ticksFromMs(1);
    if (step.* < 4 or per_ms == 0) {
        step.* += 1;
        yield();
        return per_ms == 0 or ticks() < deadline;
    }
    const now = ticks();
    if (now >= deadline) return false;
    const pause = @min(@max(per_ms / 20, 1) << @intCast(@min(step.* - 4, 5)), per_ms);
    step.* += 1;
    sleepUntil(@min(now +| pause, deadline));
    return true;
}

/// UTC microseconds since the Unix epoch from time_wall (ns), or null.
pub fn wallMicros() ?i64 {
    const r = trap(opcode(.time_wall), 0, 0, 0, 0);
    if (r.status != .success or r.value == 0) return null;
    return @intCast(r.value / 1000);
}

/// Fill from the kernel CSPRNG. false: unavailable (never partial).
pub fn entropyFill(out: []u8) bool {
    var done: usize = 0;
    while (done < out.len) {
        const count = @min(out.len - done, abi.MAX_ENTROPY_FILL);
        const r = trap(opcode(.entropy_fill), @intFromPtr(out.ptr + done), count, 0, 0);
        if (r.status == .interrupted) continue;
        if (r.status != .success or r.value != count) return false;
        done += count;
    }
    return true;
}

// ── Threads ──────────────────────────────────────────────────────────────

pub const ThreadParams = abi.ThreadParams;
/// Kernel limits for native thread stacks (galaxy sb0_native_threads).
pub const min_thread_stack: u64 = 64 * 1024;
pub const max_thread_stack: u64 = 8 * 1024 * 1024;

pub fn threadCreate(params: *const ThreadParams) ?Handle {
    const r = trap(opcode(.thread_create), @intFromPtr(params), 0, 0, 0);
    if (r.status != .success or r.value == 0) return null;
    return @intCast(r.value);
}

/// Waits without a deadline. true once the thread has exited.
pub fn threadJoin(handle: Handle) bool {
    while (true) {
        const r = trap(opcode(.thread_join), handle, 0, 0, 0);
        if (r.status == .interrupted) continue;
        return r.status == .success;
    }
}

pub fn threadExit(code: u64) noreturn {
    _ = trap(opcode(.thread_exit), code, 0, 0, 0);
    while (true) yield();
}

// ── Memory objects ───────────────────────────────────────────────────────

/// Bytes this process holds in memory objects (mapAnonymous minus unmap):
/// machine_resources subtracts them from the heap the kernel serves them from.
var mapped_bytes: std.atomic.Value(u64) = .init(0);

pub fn mappedBytes() u64 {
    return mapped_bytes.load(.monotonic);
}

/// memobj_create(x0 = bytes, x1 = MemObjFlags{readable, writable}) then
/// memobj_map(x0 = memobj, x1 = 0: kernel-chosen address, x2 = MapFlags
/// {guard_below, guard_above}) -> x0 = address. Galaxy serves memory
/// objects from the process heap (zero-filled); a kernel that answers
/// not_supported gives null, and page_region uses its static arena.
pub fn mapAnonymous(bytes: usize) ?[*]u8 {
    const flags: u32 = @bitCast(abi.MemObjFlags{ .readable = true, .writable = true });
    const created = trap(opcode(.memobj_create), bytes, flags, 0, 0);
    if (created.status != .success or created.value == 0) return null;
    const map_flags: u32 = @bitCast(abi.MapFlags{ .guard_below = true, .guard_above = true });
    const mapped = trap(opcode(.memobj_map), created.value, 0, map_flags, 0);
    if (mapped.status != .success or mapped.value == 0) {
        _ = trap(opcode(.handle_close), created.value, 0, 0, 0);
        return null;
    }
    _ = mapped_bytes.fetchAdd(bytes, .monotonic);
    return @ptrFromInt(mapped.value);
}

pub fn unmap(address: [*]u8, bytes: usize) bool {
    if (trap(opcode(.memobj_unmap), @intFromPtr(address), bytes, 0, 0).status != .success) return false;
    _ = mapped_bytes.fetchSub(bytes, .monotonic);
    return true;
}

// ── Device queues ────────────────────────────────────────────────────────

/// One synchronous device queue (the kernel completes each submission
/// before queue_submit returns). Not thread-safe: the owner serializes.
pub const DeviceQueue = struct {
    device: Handle,
    submission: Handle,
    sq_header: *volatile abi.RingHeader,
    sq_entries: [*]volatile abi.SQE,
    cq_header: *volatile abi.RingHeader,
    cq_entries: [*]volatile abi.CQE,

    pub fn init(handle: Handle, depth: u32) ?DeviceQueue {
        const created = trap(opcode(.queue_create), depth, 0, handle, 0);
        if (created.status != .success) return null;
        const sq = trap(opcode(.queue_map), created.value, 0, 0, 0);
        if (sq.status != .success) return null;
        const cq = trap(opcode(.queue_map), created.extra, 0, 0, 0);
        if (cq.status != .success) return null;
        return .{
            .device = handle,
            .submission = @intCast(created.value),
            .sq_header = @ptrFromInt(sq.value),
            .sq_entries = @ptrFromInt(sq.extra),
            .cq_header = @ptrFromInt(cq.value),
            .cq_entries = @ptrFromInt(cq.extra),
        };
    }

    /// status, result, and the device flags (CQE.flags high 16 bits).
    pub const Completion = struct { status: Status, result: i64, flags: u16 };

    pub fn submit(self: *DeviceQueue, code: u16, params: [5]u64) Completion {
        const index = self.sq_header.tail & self.sq_header.mask;
        self.sq_entries[index] = .{ .opcode = code, .handle = self.device, .param = params };
        barrier();
        self.sq_header.tail +%= 1;
        barrier();
        const submitted = trap(opcode(.queue_submit), self.submission, 1, 0, 0);
        if (submitted.status != .success) return .{ .status = submitted.status, .result = 0, .flags = 0 };
        barrier();
        const at = self.cq_header.head & self.cq_header.mask;
        const done = self.cq_entries[at];
        self.cq_header.head +%= 1;
        return .{ .status = @enumFromInt(done.flags & 0xffff), .result = done.result, .flags = @truncate(done.flags >> 16) };
    }
};

fn barrier() void {
    if (comptime is_sb0 and builtin.cpu.arch == .aarch64) asm volatile ("dmb ish" ::: .{ .memory = true });
}

/// A spin gate that yields the CPU while another thread holds it.
const Gate = struct {
    word: u32 = 0,
    fn lock(self: *Gate) void {
        while (@cmpxchgWeak(u32, &self.word, 0, 1, .acquire, .monotonic) != null) yield();
    }
    fn unlock(self: *Gate) void {
        @atomicStore(u32, &self.word, 0, .release);
    }
};

/// The delegated storage window as a block_fs device: 512-byte aligned,
/// at most `max_transfer` bytes per operation, plus the revision-1 durable
/// barrier. A window without StorageFlags.flush cannot promise durability:
/// flush then fails and block_fs refuses every commit (fail closed).
pub const StorageDevice = struct {
    queue: DeviceQueue,
    size_bytes: u64,
    sector_bytes: u32,
    max_transfer: u32,
    flags: abi.StorageFlags,
    pub const Error = error{ DeviceUnavailable, DeviceReadFailed, DeviceWriteFailed, DeviceFlushFailed };

    pub fn open(handle: Handle) Error!StorageDevice {
        var queue = DeviceQueue.init(handle, 8) orelse return error.DeviceUnavailable;
        var meta: abi.StorageMetadata = .{};
        const r = queue.submit(device(.metadata), .{ @intFromPtr(&meta), @sizeOf(abi.StorageMetadata), 0, 0, 0 });
        if (r.status != .success or meta.read_only != 0 or meta.block_size == 0 or meta.block_size > 512 or 512 % meta.block_size != 0)
            return error.DeviceUnavailable;
        return .{
            .queue = queue,
            .size_bytes = meta.block_count * meta.block_size,
            .sector_bytes = meta.block_size,
            .max_transfer = @max(meta.max_transfer_bytes, 512),
            .flags = meta.flags,
        };
    }
    pub fn read(self: *StorageDevice, offset: u64, out: []u8) Error!void {
        const r = self.queue.submit(device(.read_at), .{ offset, @intFromPtr(out.ptr), out.len, 0, 0 });
        if (r.status != .success) return error.DeviceReadFailed;
    }
    pub fn write(self: *StorageDevice, offset: u64, bytes: []const u8) Error!void {
        const r = self.queue.submit(device(.write_at), .{ offset, @intFromPtr(bytes.ptr), bytes.len, 0, 0 });
        if (r.status != .success) return error.DeviceWriteFailed;
    }
    pub fn flush(self: *StorageDevice) Error!void {
        if (!self.flags.flush) return error.DeviceFlushFailed;
        const r = self.queue.submit(device(.flush), .{ 0, 0, 0, 0, 0 });
        if (r.status != .success) return error.DeviceFlushFailed;
    }
};

// ── TCP device (revision 1, on the net_obj handle) ───────────────────────

/// tcp_poll slot, bit-identical to abi.TcpPollEntry, shaped like a POSIX
/// pollfd (`fd` = id, -1 = unused) so tcp_server's generic poll loop fills
/// and reads it unchanged.
pub const PollItem = extern struct { fd: i32, events: i16, revents: i16 };
/// TcpEvents bits under pollfd names.
pub const POLL = struct {
    pub const IN: i16 = 1 << 0; // readable
    pub const OUT: i16 = 1 << 1; // writable
    pub const ERR: i16 = 1 << 2; // peer_closed
    pub const HUP: i16 = 1 << 3; // hangup
    pub const NVAL: i16 = 1 << 4; // invalid
    pub const PRI: i16 = 0;
};
comptime {
    if (@sizeOf(PollItem) != @sizeOf(abi.TcpPollEntry) or @offsetOf(PollItem, "revents") != @offsetOf(abi.TcpPollEntry, "revents"))
        @compileError("PollItem must match TcpPollEntry");
    const bits: u16 = @bitCast(abi.TcpEvents{ .readable = true, .writable = true, .peer_closed = true, .hangup = true, .invalid = true });
    if (bits != 0x1f) @compileError("TcpEvents bit drift");
}

pub const TcpResult = union(enum) { ok: u64, would_block, failed: Status };

var tcp_gate: Gate = .{};
var tcp_queue: ?DeviceQueue = null;

fn tcpSubmit(code: u16, params: [5]u64) DeviceQueue.Completion {
    tcp_gate.lock();
    defer tcp_gate.unlock();
    if (tcp_queue == null) {
        tcp_queue = DeviceQueue.init(default_net_handle, 8) orelse return .{ .status = .not_supported, .result = 0, .flags = 0 };
    }
    return tcp_queue.?.submit(code, params);
}

fn tcpResult(r: DeviceQueue.Completion) TcpResult {
    return switch (r.status) {
        .success => .{ .ok = @bitCast(r.result) },
        .would_block => .would_block,
        else => .{ .failed = r.status },
    };
}

/// Port must be 1-65535 (the ABI has no ephemeral listen).
pub fn tcpListen(address: [4]u8, port: u16, backlog: u32) TcpResult {
    const local: u32 = @as(u32, address[0]) | (@as(u32, address[1]) << 8) | (@as(u32, address[2]) << 16) | (@as(u32, address[3]) << 24);
    return tcpResult(tcpSubmit(device(.tcp_listen), .{ port, @min(backlog, abi.TCP_MAX_BACKLOG), local, 0, 0 }));
}
pub fn tcpAccept(listener: i32) TcpResult {
    return tcpResult(tcpSubmit(device(.tcp_accept), .{ @as(u32, @bitCast(listener)), 0, 0, 0, 0 }));
}
/// ok(0) is the peer's FIN after every byte was read.
pub fn tcpRead(id: i32, out: []u8) TcpResult {
    const r = tcpSubmit(device(.tcp_read), .{ @as(u32, @bitCast(id)), @intFromPtr(out.ptr), out.len, 0, 0 });
    if (r.status == .success and r.result == 0) {
        const flags: abi.TcpFlags = @bitCast(r.flags);
        if (!flags.fin) return .would_block;
    }
    return tcpResult(r);
}
pub fn tcpWrite(id: i32, bytes: []const u8) TcpResult {
    return tcpResult(tcpSubmit(device(.tcp_write), .{ @as(u32, @bitCast(id)), @intFromPtr(bytes.ptr), bytes.len, 0, 0 }));
}
/// Revision 2: a connected in-process pair of connection ids.
pub fn tcpPair() union(enum) { ok: [2]i32, failed: Status } {
    var ids: [2]u32 = .{ 0, 0 };
    const r = tcpSubmit(device(.tcp_pair), .{ @intFromPtr(&ids), 0, 0, 0, 0 });
    if (r.status != .success) return .{ .failed = r.status };
    if (ids[0] == 0 or ids[1] == 0) return .{ .failed = .invalid_argument };
    return .{ .ok = .{ @bitCast(ids[0]), @bitCast(ids[1]) } };
}
pub fn tcpClose(id: i32) void {
    _ = tcpSubmit(device(.tcp_close), .{ @as(u32, @bitCast(id)), 0, 0, 0, 0 });
}
pub fn tcpLocalPort(id: i32) TcpResult {
    var endpoints: abi.TcpEndpoints = .{};
    const r = tcpSubmit(device(.tcp_peer), .{ @as(u32, @bitCast(id)), @intFromPtr(&endpoints), 0, 0, 0 });
    if (r.status != .success) return .{ .failed = r.status };
    return .{ .ok = endpoints.local_port };
}

/// Both ends of a listener or connection, or null when the query fails.
pub fn tcpEndpoints(id: i32) ?abi.TcpEndpoints {
    var endpoints: abi.TcpEndpoints = .{};
    const r = tcpSubmit(device(.tcp_peer), .{ @as(u32, @bitCast(id)), @intFromPtr(&endpoints), 0, 0, 0 });
    if (r.status != .success) return null;
    return endpoints;
}

/// The remote IPv4 address of a connection (network byte order).
pub fn tcpPeerIpv4(id: i32) ?[4]u8 {
    var endpoints: abi.TcpEndpoints = .{};
    const r = tcpSubmit(device(.tcp_peer), .{ @as(u32, @bitCast(id)), @intFromPtr(&endpoints), 0, 0, 0 });
    if (r.status != .success or endpoints.remote_port == 0) return null;
    return endpoints.remote_ip;
}

/// One non-blocking tcp_poll pass over `items` (chunks of TCP_MAX_POLL).
/// Unused slots (fd -1) are cleared afterwards. ok = slots in use with
/// nonzero revents.
fn tcpPollOnce(items: []PollItem) TcpResult {
    var done: usize = 0;
    while (done < items.len) {
        const n = @min(items.len - done, abi.TCP_MAX_POLL);
        const r = tcpSubmit(device(.tcp_poll), .{ @intFromPtr(items[done..].ptr), n, 0, 0, 0 });
        if (r.status != .success) return .{ .failed = r.status };
        done += n;
    }
    var ready: u64 = 0;
    for (items) |*item| {
        if (item.fd < 0) item.revents = 0 else if (item.revents != 0) ready += 1;
    }
    return .{ .ok = ready };
}

/// tcp_poll until something is ready or `timeout_ms` passes, parking the
/// thread between passes (the ABI's poll never blocks).
pub fn tcpPoll(items: []PollItem, timeout_ms: u32) TcpResult {
    const deadline = ticks() +| ticksFromMs(timeout_ms);
    var step: u64 = 0;
    while (true) {
        const result = tcpPollOnce(items);
        switch (result) {
            .ok => |ready| if (ready != 0 or timeout_ms == 0) return result,
            else => return result,
        }
        if (!backoff(&step, deadline)) return .{ .ok = 0 };
    }
}

/// Readiness of one id without consuming bytes.
pub fn tcpEvents(id: i32) ?abi.TcpEvents {
    var item = [1]PollItem{.{ .fd = id, .events = POLL.IN | POLL.ERR, .revents = 0 }};
    return switch (tcpPollOnce(&item)) {
        .ok => @bitCast(@as(u16, @bitCast(item[0].revents))),
        else => null,
    };
}
