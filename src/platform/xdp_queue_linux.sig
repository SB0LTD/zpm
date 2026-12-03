//! One AF_XDP queue pair with caller-owned packet memory. An interface
//! administrator installs the XDP redirect program separately. The queue
//! belongs to a single worker and must be closed before recycling its memory.
const std = @import("std");
const linux = std.os.linux;

pub const chunk_size = 2048;
pub const Mode = enum { copy, zero_copy };

// The original UMEM registration ABI is sufficient for aligned chunks.
// Requesting exactly its size avoids newer tail fields for TX metadata.
const UmemRegistration = extern struct {
    address: u64,
    length: u64,
    chunk: u32,
    headroom: u32,
};

fn check(result: usize) !usize {
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        .ACCES, .PERM => error.PermissionDenied,
        .OPNOTSUPP, .AFNOSUPPORT, .NOSYS => error.XdpUnsupported,
        .NOMEM, .NOBUFS => error.SystemResources,
        .BUSY => error.QueueInUse,
        else => error.XdpOperationFailed,
    };
}

fn option(fd: linux.fd_t, name: u32, value: anytype) !void {
    _ = try check(linux.setsockopt(fd, linux.SOL.XDP, name, @ptrCast(value), @sizeOf(@TypeOf(value.*))));
}

fn getOption(fd: linux.fd_t, name: u32, result: anytype) !void {
    var size: linux.socklen_t = @sizeOf(@TypeOf(result.*));
    _ = try check(linux.getsockopt(fd, linux.SOL.XDP, name, @ptrCast(result), &size));
    if (size != @sizeOf(@TypeOf(result.*))) return error.XdpUnsupported;
}

fn Ring(comptime Entry: type, comptime depth: u32) type {
    return struct {
        const Self = @This();
        const mask = depth - 1;

        memory: []u8,
        producer: *u32,
        consumer: *u32,
        flags: *u32,
        entries: *[depth]Entry,

        fn open(fd: linux.fd_t, offset: linux.off_t, layout: linux.xdp_ring_offset) !Self {
            // The descriptor area follows the cache-separated index words.
            const indices_end = std.math.add(u64, @max(layout.producer, layout.consumer, layout.flags), @sizeOf(u32)) catch
                return error.InvalidRingLayout;
            if (layout.desc < indices_end or
                layout.producer % @alignOf(u32) != 0 or
                layout.consumer % @alignOf(u32) != 0 or
                layout.flags % @alignOf(u32) != 0 or
                layout.desc % @alignOf(Entry) != 0) return error.InvalidRingLayout;
            const length = std.math.add(usize, std.math.cast(usize, layout.desc) orelse return error.InvalidRingLayout,
                @sizeOf(Entry) * depth) catch return error.InvalidRingLayout;
            const address = try check(linux.mmap(null, length, .{ .READ = true, .WRITE = true },
                .{ .TYPE = .SHARED }, fd, offset));
            const memory = @as([*]u8, @ptrFromInt(address))[0..length];
            return .{
                .memory = memory,
                .producer = @ptrCast(@alignCast(memory.ptr + @as(usize, @intCast(layout.producer)))),
                .consumer = @ptrCast(@alignCast(memory.ptr + @as(usize, @intCast(layout.consumer)))),
                .flags = @ptrCast(@alignCast(memory.ptr + @as(usize, @intCast(layout.flags)))),
                .entries = @ptrCast(@alignCast(memory.ptr + @as(usize, @intCast(layout.desc)))),
            };
        }

        fn close(self: Self) void {
            _ = linux.munmap(self.memory.ptr, self.memory.len);
        }

        fn readable(self: Self) ?u32 {
            const head = @atomicLoad(u32, self.consumer, .monotonic);
            return if (head == @atomicLoad(u32, self.producer, .acquire)) null else head;
        }

        fn writable(self: Self) ?u32 {
            const tail = @atomicLoad(u32, self.producer, .monotonic);
            return if (tail -% @atomicLoad(u32, self.consumer, .acquire) >= depth) null else tail;
        }

        fn get(self: Self, at: u32) Entry {
            return self.entries[at & mask];
        }

        fn consume(self: Self, at: u32) void {
            @atomicStore(u32, self.consumer, at +% 1, .release);
        }

        fn publish(self: Self, at: u32, entry: Entry) void {
            self.entries[at & mask] = entry;
            @atomicStore(u32, self.producer, at +% 1, .release);
        }

        fn needsWake(self: Self) bool {
            return @atomicLoad(u32, self.flags, .acquire) & 1 != 0;
        }
    };
}

pub fn Queue(comptime depth: u32) type {
    if (depth == 0 or depth > 65536 or !std.math.isPowerOfTwo(depth)) @compileError("invalid AF_XDP ring depth");
    return struct {
        const Self = @This();
        const PacketRing = Ring(linux.xdp_desc, depth);
        const MemoryRing = Ring(u64, depth);
        const tx_first = @as(usize, depth) * chunk_size;

        pub const memory_bytes = 2 * tx_first;
        pub const Memory = []align(std.heap.page_size_min) u8;

        fd: linux.fd_t,
        memory: Memory,
        rx: PacketRing,
        tx: PacketRing,
        fill: MemoryRing,
        completion: MemoryRing,
        tx_free: [depth]u32 = undefined,
        tx_live: [depth]bool = @splat(false),
        tx_free_len: u32 = depth,
        borrowed: ?u32 = null,
        returned: [depth]u64 = undefined,
        returned_len: u32 = 0,

        /// Copy mode is useful on virtual interfaces. Zero-copy mode requires
        /// a compatible NIC and fails if the kernel cannot honor it.
        pub fn open(memory: Memory, ifindex: u32, queue: u32, mode: Mode) !Self {
            if (memory.len != memory_bytes or ifindex == 0) return error.InvalidQueueMemory;
            const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.XDP,
                linux.SOCK.RAW | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
            errdefer _ = linux.close(fd);
            const registration: UmemRegistration = .{
                .address = @intFromPtr(memory.ptr), .length = memory.len,
                .chunk = chunk_size, .headroom = 0,
            };
            try option(fd, linux.XDP.UMEM_REG, &registration);
            try option(fd, linux.XDP.UMEM_FILL_RING, &depth);
            try option(fd, linux.XDP.UMEM_COMPLETION_RING, &depth);
            try option(fd, linux.XDP.RX_RING, &depth);
            try option(fd, linux.XDP.TX_RING, &depth);
            var layout: linux.xdp_mmap_offsets = undefined;
            try getOption(fd, linux.XDP.MMAP_OFFSETS, &layout);
            const rx = try PacketRing.open(fd, linux.XDP.PGOFF_RX_RING, layout.rx);
            errdefer rx.close();
            const tx = try PacketRing.open(fd, linux.XDP.PGOFF_TX_RING, layout.tx);
            errdefer tx.close();
            const fill = try MemoryRing.open(fd, linux.XDP.UMEM_PGOFF_FILL_RING, layout.fr);
            errdefer fill.close();
            const completion = try MemoryRing.open(fd, linux.XDP.UMEM_PGOFF_COMPLETION_RING, layout.cr);
            errdefer completion.close();
            const endpoint: linux.sockaddr.xdp = .{
                .flags = linux.XDP.USE_NEED_WAKEUP | @as(u16, switch (mode) {
                    .copy => linux.XDP.COPY,
                    .zero_copy => linux.XDP.ZEROCOPY,
                }),
                .ifindex = ifindex, .queue_id = queue, .shared_umem_fd = 0,
            };
            _ = try check(linux.bind(fd, @ptrCast(&endpoint), @sizeOf(@TypeOf(endpoint))));
            var self: Self = .{ .fd = fd, .memory = memory, .rx = rx, .tx = tx, .fill = fill, .completion = completion };
            for (0..depth) |index| {
                self.tx_free[index] = @intCast(index);
                fill.entries[index] = index * chunk_size;
            }
            @atomicStore(u32, fill.producer, depth, .release);
            return self;
        }

        pub fn close(self: *Self) void {
            _ = linux.close(self.fd);
            self.rx.close();
            self.tx.close();
            self.fill.close();
            self.completion.close();
            self.* = undefined;
        }

        /// The packet is borrowed until releaseReceived. An empty receive
        /// is a shared-memory index check and performs no system call.
        pub fn receive(self: *Self) !?[]const u8 {
            if (self.borrowed != null) return error.PacketStillBorrowed;
            self.refill();
            const head = self.rx.readable() orelse return null;
            const descriptor = self.rx.get(head);
            if (descriptor.addr >= tx_first or descriptor.options != 0 or descriptor.len == 0 or
                descriptor.len > chunk_size - descriptor.addr % chunk_size) return error.InvalidDescriptor;
            const at: usize = @intCast(descriptor.addr);
            self.borrowed = head;
            return self.memory[at..][0..descriptor.len];
        }

        pub fn releaseReceived(self: *Self) !void {
            const head = self.borrowed orelse return error.NoBorrowedPacket;
            const address = self.rx.get(head).addr;
            const base = address - address % chunk_size;
            self.rx.consume(head);
            self.borrowed = null;
            if (self.fill.writable()) |tail| {
                self.fill.publish(tail, base);
            } else {
                // The driver may delay publishing its fill consumer while
                // batching. Keep the reclaimed buffer until space is visible.
                if (self.returned_len == depth) return error.InvalidDescriptor;
                self.returned[self.returned_len] = base;
                self.returned_len += 1;
            }
        }

        fn refill(self: *Self) void {
            while (self.returned_len != 0) {
                const tail = self.fill.writable() orelse return;
                self.returned_len -= 1;
                self.fill.publish(tail, self.returned[self.returned_len]);
            }
        }

        fn reclaim(self: *Self) !void {
            while (self.completion.readable()) |head| {
                const address = self.completion.get(head);
                if (address < tx_first or address >= memory_bytes or address % chunk_size != 0)
                    return error.InvalidDescriptor;
                const slot: u32 = @intCast((address - tx_first) / chunk_size);
                if (!self.tx_live[slot] or self.tx_free_len == depth) return error.InvalidDescriptor;
                self.tx_live[slot] = false;
                self.tx_free[self.tx_free_len] = slot;
                self.tx_free_len += 1;
                self.completion.consume(head);
            }
        }

        /// Queues one packet, returning false when the ring is backpressured.
        /// A worker can publish several packets before notifying the driver.
        pub fn send(self: *Self, packet: []const u8) !bool {
            if (packet.len == 0 or packet.len > chunk_size) return error.InvalidPacketSize;
            try self.reclaim();
            if (self.tx_free_len == 0) return false;
            const tail = self.tx.writable() orelse return false;
            self.tx_free_len -= 1;
            const slot = self.tx_free[self.tx_free_len];
            const at = tx_first + @as(usize, slot) * chunk_size;
            @memcpy(self.memory[at..][0..packet.len], packet);
            self.tx_live[slot] = true;
            self.tx.publish(tail, .{ .addr = at, .len = @intCast(packet.len), .options = 0 });
            return true;
        }

        /// An interrupted or busy driver leaves queued packets owned by the
        /// kernel. The worker retries notification, never the packet.
        pub fn flush(self: *const Self) !bool {
            if (@atomicLoad(u32, self.tx.producer, .monotonic) == @atomicLoad(u32, self.tx.consumer, .acquire) or
                !self.tx.needsWake()) return true;
            const result = linux.sendto(self.fd, "", 0, linux.MSG.DONTWAIT, null, 0);
            switch (linux.errno(result)) {
                .AGAIN, .INTR, .BUSY, .NOBUFS => return false,
                else => _ = try check(result),
            }
            return true;
        }

        /// Use a zero timeout to kick an exhausted fill queue without
        /// parking a busy worker, or wait in the kernel when idle.
        pub fn wait(self: *const Self, timeout_ms: i32) !bool {
            if (timeout_ms == 0 and !self.fill.needsWake()) return self.rx.readable() != null;
            var descriptor: [1]linux.pollfd = .{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
            const result = linux.poll(&descriptor, 1, timeout_ms);
            if (linux.errno(result) == .INTR) return false;
            _ = try check(result);
            if (descriptor[0].revents & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0)
                return error.XdpOperationFailed;
            return descriptor[0].revents & linux.POLL.IN != 0;
        }
    };
}
