//! Linux multishot TCP receives with caller-owned, reusable buffers.
//! One reactor owns the ring. A borrowed buffer stays out of the kernel's
//! selection set until its bytes have been consumed and it is returned.
const std = @import("std");
const linux = std.os.linux;
const Uring = linux.IoUring;

pub fn Ring(comptime capacity: usize, comptime buffer_count: u16, comptime buffer_size: u32) type {
    if (capacity == 0 or capacity > 8192 or buffer_count == 0 or buffer_count > 32768 or
        !std.math.isPowerOfTwo(buffer_count) or buffer_size == 0 or buffer_size > 0x7fff_ffff)
        @compileError("invalid TCP receive ring dimensions");

    return struct {
        const Self = @This();
        const group = 0;
        const wake_tag: u64 = ~@as(u64, 0);
        const cancel_tag: u64 = 1 << 63;
        const index_mask: u64 = 0x7fff;
        const max_generation: u64 = (cancel_tag - 1) >> 15;
        const Slot = struct {
            generation: u64 = 0,
            receiving: bool = false,
            canceling: bool = false,

            fn token(self: Slot, slot: usize) u64 {
                return self.generation << 15 | slot;
            }
        };
        pub const Buffers = [buffer_count][buffer_size]u8;
        pub const Data = struct { id: u16, bytes: []const u8 };
        pub const Event = struct {
            slot: usize,
            outcome: union(enum) { data: Data, eof, rearm, canceled, failed: linux.E, wake },
        };

        io: Uring,
        buffer_ring: *align(std.heap.page_size_min) linux.io_uring_buf_ring,
        buffers: *Buffers,
        slots: [capacity]Slot = @splat(.{}),
        borrowed: [buffer_count]bool = @splat(false),
        wake_pending: bool = false,
        cooperative: bool = false,
        timed_wait: bool,

        pub fn init(buffers: *Buffers, deferred: bool) !Self {
            return initMode(buffers, if (deferred) .deferred else .interrupting);
        }

        pub const Mode = enum { interrupting, cooperative, deferred };

        pub fn initMode(buffers: *Buffers, mode: Mode) !Self {
            const entries = try std.math.ceilPowerOfTwo(u16, @intCast(capacity * 2 + 1));
            const flags: u32 = switch (mode) {
                .interrupting => 0,
                .cooperative => linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_COOP_TASKRUN | linux.IORING_SETUP_TASKRUN_FLAG,
                .deferred => linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN,
            };
            var io = try Uring.init(entries, flags);
            errdefer io.deinit();
            const probe = try io.get_probe();
            if (!probe.is_supported(.RECV) or !probe.is_supported(.ASYNC_CANCEL))
                return error.SocketOperationsUnsupported;
            // The non-incremental ring works on kernels with provided buffers
            // and multishot receives. Every CQE carries a whole buffer lease.
            const ring = try Uring.setup_buf_ring(io.fd, buffer_count, group, .{ .inc = false });
            Uring.buf_ring_init(ring);
            const mask = Uring.buf_ring_mask(buffer_count);
            for (buffers, 0..) |*buffer, index| {
                const id: u16 = @intCast(index);
                Uring.buf_ring_add(ring, buffer, id, mask, id);
            }
            Uring.buf_ring_advance(ring, buffer_count);
            return .{
                .io = io, .buffer_ring = ring, .buffers = buffers, .cooperative = mode == .cooperative,
                .timed_wait = io.features & linux.IORING_FEAT_EXT_ARG != 0,
            };
        }

        /// The reactor may wait on the mapped queue while the kernel has
        /// nothing to deliver. A cooperative ring advertises task work here
        /// before it has published a completion.
        pub fn ready(self: *Self) bool {
            if (self.io.cq_ready() != 0) return true;
            const flags = @atomicLoad(u32, self.io.sq.flags, .acquire);
            return flags & linux.IORING_SQ_CQ_OVERFLOW != 0 or
                (self.cooperative and flags & linux.IORING_SQ_TASKRUN != 0);
        }

        /// Consume a bounded group directly from the mapped completion
        /// queue. The consumer may release buffers or queue submissions,
        /// but must not drain this queue recursively.
        pub fn consume(self: *Self, limit: u32, consumer: anytype) !u32 {
            if (self.io.sq_ready() != 0) _ = try self.io.submit();
            var available = self.io.cq_ready();
            if (available == 0) {
                if (!self.ready()) return 0;
                _ = try self.io.enter(0, 0, linux.IORING_ENTER_GETEVENTS);
                available = self.io.cq_ready();
            }
            const count = @min(limit, available);
            var head = self.io.cq.head.*;
            for (0..count) |_| {
                const completion = self.io.cq.cqes[head & self.io.cq.mask];
                if (self.convert(completion)) |event| consumer.deliver(event);
                head +%= 1;
            }
            self.io.cq_advance(count);
            return count;
        }

        /// Wait for receive-only reactor turns. Mixed socket interest still
        /// uses poll on the portable socket set and this ring descriptor.
        /// A return value of false asks the caller to use its poll fallback.
        pub fn waitForReady(self: *Self, timeout_ms: u32) !bool {
            if (!self.timed_wait) return false;
            if (self.io.cq_ready() != 0) return true;
            const timeout: linux.kernel_timespec = .{
                .sec = timeout_ms / 1000,
                .nsec = @as(i64, timeout_ms % 1000) * 1000000,
            };
            const args: linux.io_uring_getevents_arg = .{ .sigmask = 0, .sigmask_sz = 0, .pad = 0, .ts = @intFromPtr(&timeout) };
            const rc = linux.syscall6(.io_uring_enter, @intCast(self.io.fd), 0, 1,
                linux.IORING_ENTER_EXT_ARG | linux.IORING_ENTER_GETEVENTS, @intFromPtr(&args), @sizeOf(linux.io_uring_getevents_arg));
            switch (linux.errno(rc)) {
                .SUCCESS, .TIME, .INTR => return true,
                .INVAL, .OPNOTSUPP => {
                    self.timed_wait = false;
                    return false;
                },
                else => return error.ReceiveQueueWaitFailed,
            }
        }

        pub fn reusable(self: *const Self, slot: usize) bool {
            return slot < capacity and !self.slots[slot].receiving and !self.slots[slot].canceling;
        }

        pub fn receive(self: *Self, slot: usize, socket: linux.fd_t) !void {
            if (!self.reusable(slot) or socket < 0) return error.InvalidSocketOperation;
            const sqe = try self.io.get_sqe();
            const state = &self.slots[slot];
            state.generation = (state.generation + 1) & max_generation;
            state.receiving = true;
            sqe.prep_rw(.RECV, socket, 0, 0, 0);
            sqe.flags |= linux.IOSQE_BUFFER_SELECT;
            sqe.ioprio |= linux.IORING_RECV_MULTISHOT;
            sqe.buf_index = group;
            sqe.user_data = state.token(slot);
        }

        /// Arm a reactor-owned eventfd for admission/control alongside TCP.
        /// The caller keeps its counter storage alive through the wake event.
        pub fn armWake(self: *Self, descriptor: linux.fd_t, counter: *u64) !void {
            if (self.wake_pending) return error.WakeAlreadyPending;
            _ = try self.io.read(wake_tag, descriptor, .{ .buffer = std.mem.asBytes(counter) }, 0);
            self.wake_pending = true;
        }

        /// The receive and the cancellation each have a terminal CQE. Keep
        /// the slot and socket until both have been observed.
        pub fn cancel(self: *Self, slot: usize) !bool {
            if (slot >= capacity) return error.InvalidSocketOperation;
            const state = &self.slots[slot];
            if (!state.receiving or state.canceling) return false;
            const token = state.token(slot);
            _ = try self.io.cancel(token | cancel_tag, token, 0);
            state.canceling = true;
            return true;
        }

        /// Submit at most once per batch. If the mapped CQ already holds
        /// work, process it without entering the kernel to wait.
        pub fn drain(self: *Self, scratch: []linux.io_uring_cqe, events: []Event, wait: bool) !usize {
            const room = @min(scratch.len, events.len);
            if (room == 0) return error.InvalidSocketOperation;
            const should_wait = wait and self.io.cq_ready() == 0;
            if (should_wait or self.io.sq_ready() != 0) {
                _ = try self.io.submit_and_wait(@intFromBool(should_wait));
            }
            if (self.io.cq_ready() == 0 and self.cooperative and
                @atomicLoad(u32, self.io.sq.flags, .acquire) & linux.IORING_SQ_TASKRUN != 0)
                _ = try self.io.enter(0, 0, linux.IORING_ENTER_GETEVENTS);
            const count = try self.io.copy_cqes(scratch[0..room], 0);
            var emitted: usize = 0;
            for (scratch[0..count]) |cqe| {
                if (self.convert(cqe)) |event| {
                    events[emitted] = event;
                    emitted += 1;
                }
            }
            return emitted;
        }

        fn convert(self: *Self, cqe: linux.io_uring_cqe) ?Event {
            if (cqe.user_data == wake_tag) {
                if (!self.wake_pending or cqe.res != @sizeOf(u64)) @panic("invalid TCP reactor wake completion");
                self.wake_pending = false;
                return .{ .slot = 0, .outcome = .wake };
            }
            const slot: usize = @intCast(cqe.user_data & index_mask);
            if (slot >= capacity) @panic("invalid TCP receive slot");
            const state = &self.slots[slot];
            if (cqe.user_data & ~cancel_tag != state.token(slot)) @panic("stale TCP receive completion");
            if (cqe.user_data & cancel_tag != 0) {
                if (!state.canceling) @panic("unexpected TCP receive cancellation");
                state.canceling = false;
                return null;
            }
            if (!state.receiving) @panic("unexpected TCP receive completion");
            state.receiving = cqe.flags & linux.IORING_CQE_F_MORE != 0;
            if (cqe.res > 0) {
                const id = cqe.buffer_id() catch @panic("TCP receive has no selected buffer");
                const length: usize = @intCast(cqe.res);
                if (id >= buffer_count or self.borrowed[id] or length > buffer_size) @panic("invalid TCP receive buffer ownership");
                self.borrowed[id] = true;
                return .{ .slot = slot, .outcome = .{ .data = .{ .id = id, .bytes = self.buffers[id][0..length] } } };
            }
            // EOF can include a selected buffer even though it has no data.
            if (cqe.flags & linux.IORING_CQE_F_BUFFER != 0) {
                const id = cqe.buffer_id() catch unreachable;
                if (id >= buffer_count or self.borrowed[id]) @panic("invalid empty TCP receive buffer");
                self.giveBack(id);
            }
            const outcome: @FieldType(Event, "outcome") = if (cqe.res == 0) .eof else switch (cqe.err()) {
                .AGAIN, .INTR, .NOBUFS => .rearm,
                .CANCELED => .canceled,
                else => |code| .{ .failed = code },
            };
            return .{ .slot = slot, .outcome = outcome };
        }

        fn giveBack(self: *Self, id: u16) void {
            Uring.buf_ring_add(self.buffer_ring, &self.buffers[id], id, Uring.buf_ring_mask(buffer_count), 0);
            Uring.buf_ring_advance(self.buffer_ring, 1);
        }

        pub fn release(self: *Self, buffer: Data) void {
            if (buffer.id >= buffer_count or !self.borrowed[buffer.id] or buffer.bytes.ptr != &self.buffers[buffer.id])
                @panic("returning unowned TCP receive buffer");
            self.borrowed[buffer.id] = false;
            self.giveBack(buffer.id);
        }

        pub fn deinit(self: *Self) !void {
            if (self.wake_pending) return error.PendingSocketOperations;
            for (0..capacity) |slot| if (!self.reusable(slot)) return error.PendingSocketOperations;
            for (self.borrowed) |held| if (held) return error.TcpReceiveBufferBorrowed;
            Uring.free_buf_ring(self.io.fd, self.buffer_ring, buffer_count, group);
            self.io.deinit();
        }
    };
}
