//! Allocation-free, extent-based, crash-atomic file store over one block
//! window (the SB0 storage capability), shaped exactly for db_file's API:
//! create / exclusive create / open-existing, shared-read opens, append,
//! readAt, length, truncate, sync, rename with atomic replace, publish-new,
//! remove, and per-file writer locks. The namespace is flat: a "path" is an
//! opaque name of at most `name_bytes` bytes (directories do not exist, so
//! directory syncs are implied by every metadata commit).
//!
//! On-media layout (little-endian):
//!   [0, M)        metadata slot 0
//!   [M, 2M)       metadata slot 1
//!   [2M, ...)     data blocks of `block_bytes`, at most `max_blocks`
//! A slot is a 64-byte header (magic, sequence, payload length, geometry and
//! a 64-bit Wyhash checksum of header+payload) followed by one record per
//! named file: name, size and its extents. Commit N writes the slot N & 1.
//! Mount picks the valid slot with the highest sequence, so a torn commit
//! leaves the previous one in force.
//!
//! Crash model: writes that were not followed by a completed flush may be
//! lost or reordered with each other (512-byte sectors are atomic). Every
//! commit is flush(data) -> write(slot) -> flush, so committed metadata only
//! ever names data that reached stable media. Blocks released in memory
//! (truncate/remove/replace) stay unallocatable until the next commit
//! completes: two allocation bitmaps (current state, last committed state)
//! and a block is free only when it is free in both. Data appended after the
//! last commit lies beyond the committed size, so a crash can only drop it.
//!
//! Durability points, mirroring hosted db_file: create of a new name,
//! sync, truncate, rename/replace/publish and remove all commit before they
//! return; append alone does not (like write(2) before fdatasync).
//!
//! Not thread-safe: the owner serializes calls (db_file's SB0 backend holds
//! one lock around every operation).
const std = @import("std");

pub const sector_bytes: u32 = 512;

pub const Config = struct {
    /// Allocation unit. A multiple of 512 dividing io_bytes.
    block_bytes: u32 = 4096,
    /// Data blocks addressable (two bitmaps of max_blocks bits live in the
    /// instance). 1 << 20 blocks of 4 KiB is a 4 GiB window.
    max_blocks: u32 = 1 << 20,
    /// Named files plus unnamed-but-open (replaced or removed) files.
    max_files: u16 = 128,
    max_open: u16 = 64,
    max_extents: u16 = 32,
    name_bytes: u16 = 192,
    /// One metadata slot. Must hold the largest possible table.
    metadata_bytes: u32 = 64 * 1024,
    /// Staging buffer and the largest single device transfer.
    io_bytes: u32 = 64 * 1024,
    /// New extents grow a file by at least this many blocks (and by half
    /// its current allocation, up to max_chunk_blocks).
    min_chunk_blocks: u32 = 16,
    max_chunk_blocks: u32 = 4096,
};

pub const Error = error{
    DeviceReadFailed,
    DeviceWriteFailed,
    DeviceFlushFailed,
    DeviceTooSmall,
    Corrupt,
    NotMounted,
    Failed,
    NotFound,
    AlreadyExists,
    Busy,
    NameTooLong,
    InvalidName,
    TooManyFiles,
    TooManyOpen,
    NoSpace,
    TooManyExtents,
    InvalidHandle,
    NotWritable,
};

pub const OpenMode = struct {
    /// Create the name when absent (a durable commit before returning).
    create: bool = false,
    /// Fail with AlreadyExists when present.
    exclusive: bool = false,
    /// Writable handle holding the file's single writer lock (Busy if held).
    lock: bool = false,
    /// Writable without the lock (sequential export files).
    write: bool = false,
};

pub const magic = [8]u8{ 'S', 'B', '0', 'B', 'F', 'S', 0, 1 };

const Header = extern struct {
    magic: [8]u8,
    sequence: u64,
    payload_bytes: u32,
    file_count: u32,
    block_bytes: u32,
    _reserved0: u32 = 0,
    total_blocks: u64,
    data_base: u64,
    checksum: u64,
    _reserved1: [8]u8 = @splat(0),
};
comptime {
    if (@sizeOf(Header) != 64) @compileError("block_fs header must be 64 bytes");
}

const Extent = extern struct { start: u32, count: u32 };

/// Fixed record prefix: name length, extent count, reserved, size.
const record_prefix_bytes = 16;

fn align8(value: usize) usize {
    return (value + 7) & ~@as(usize, 7);
}

pub fn BlockFs(comptime Device: type, comptime config: Config) type {
    if (config.block_bytes % sector_bytes != 0 or config.io_bytes % config.block_bytes != 0 or
        config.metadata_bytes % sector_bytes != 0 or config.io_bytes < config.block_bytes)
        @compileError("block_fs geometry must be sector aligned");
    if (config.max_open > 256 or config.max_files > 0xffff or config.max_blocks % 64 != 0)
        @compileError("block_fs table limits");
    const largest_table = @sizeOf(Header) + @as(usize, config.max_files) *
        (record_prefix_bytes + align8(config.name_bytes) + @as(usize, config.max_extents) * @sizeOf(Extent));
    if (largest_table > config.metadata_bytes) @compileError("metadata slot cannot hold a full file table");

    return struct {
        const Self = @This();
        pub const cfg = config;
        const words = config.max_blocks / 64;

        const Inode = struct {
            used: bool = false,
            /// 0 with used = an unnamed file kept alive by open handles.
            name_len: u16 = 0,
            name: [config.name_bytes]u8 = @splat(0),
            size: u64 = 0,
            extent_count: u16 = 0,
            extents: [config.max_extents]Extent = @splat(.{ .start = 0, .count = 0 }),
            open_count: u16 = 0,
            locked: bool = false,
            /// Last partially filled sector, so appends need no read.
            tail_offset: u64 = 0,
            tail_valid: bool = false,
            tail: [sector_bytes]u8 = @splat(0),

            fn nameSlice(self: *const Inode) []const u8 {
                return self.name[0..self.name_len];
            }
            fn allocatedBlocks(self: *const Inode) u64 {
                var total: u64 = 0;
                for (self.extents[0..self.extent_count]) |e| total += e.count;
                return total;
            }
        };

        const OpenFile = struct {
            in_use: bool = false,
            inode: u16 = 0,
            writable: bool = false,
            locking: bool = false,
            generation: u32 = 0,
            /// Sequential cursor (StreamFile-style readers).
            position: u64 = 0,
        };

        device: ?*Device = null,
        mounted: bool = false,
        /// A failed commit or flush: in-memory state may differ from media.
        /// Every later mutation fails until the store is mounted again.
        failed: bool = false,
        sequence: u64 = 0,
        data_base: u64 = 0,
        total_blocks: u32 = 0,
        transfer: u32 = 0,
        inodes: [config.max_files]Inode = @splat(.{}),
        opens: [config.max_open]OpenFile = @splat(.{}),
        current: [words]u64 = @splat(0),
        committed: [words]u64 = @splat(0),
        // Zero defaults keep a static instance in .bss on SB0X.
        staging: [config.io_bytes]u8 align(64) = @splat(0),
        meta: [config.metadata_bytes]u8 align(64) = @splat(0),
        /// Completed commits since mount (tests and diagnostics).
        commits: u64 = 0,

        // ── Mount / format ────────────────────────────────────────────

        /// Load the newest valid metadata slot. A window that has never held
        /// this format (no magic in either slot, or only a torn first commit)
        /// is formatted. Two damaged slots past the first commit are Corrupt.
        pub fn mount(self: *Self, device: *Device) Error!void {
            self.reset();
            self.device = device;
            self.transfer = @min(config.io_bytes, @as(u32, @intCast(@max(device.max_transfer, sector_bytes))) / sector_bytes * sector_bytes);
            const slot_area = 2 * @as(u64, config.metadata_bytes);
            const data_base = std.mem.alignForward(u64, slot_area, config.block_bytes);
            if (device.size_bytes < data_base + config.block_bytes) return error.DeviceTooSmall;
            self.data_base = data_base;
            self.total_blocks = @intCast(@min((device.size_bytes - data_base) / config.block_bytes, config.max_blocks));

            var best: ?u1 = null;
            var best_sequence: u64 = 0;
            var any_magic = false;
            var torn_after_first = false;
            for ([_]u1{ 0, 1 }) |slot| {
                const state = try self.readSlot(slot);
                switch (state) {
                    .empty => {},
                    .torn => |sequence| {
                        any_magic = true;
                        if (sequence > 1) torn_after_first = true;
                    },
                    .valid => |sequence| {
                        any_magic = true;
                        if (best == null or sequence > best_sequence) {
                            best = slot;
                            best_sequence = sequence;
                        }
                    },
                }
            }
            if (best) |slot| {
                _ = try self.readSlot(slot);
                try self.load();
                self.sequence = best_sequence;
                @memcpy(&self.committed, &self.current);
                self.mounted = true;
                return;
            }
            if (any_magic and torn_after_first) return error.Corrupt;
            // Never formatted, or the very first commit was torn: nothing
            // was ever durable here.
            self.mounted = true;
            self.sequence = 0;
            try self.commit();
        }

        fn reset(self: *Self) void {
            self.mounted = false;
            self.failed = false;
            self.sequence = 0;
            self.commits = 0;
            for (&self.inodes) |*inode| inode.* = .{};
            for (&self.opens) |*entry| entry.* = .{};
            @memset(&self.current, 0);
            @memset(&self.committed, 0);
        }

        const SlotState = union(enum) { empty, torn: u64, valid: u64 };

        /// Reads a slot into `meta` and classifies it.
        fn readSlot(self: *Self, slot: u1) Error!SlotState {
            const base = @as(u64, slot) * config.metadata_bytes;
            try self.deviceRead(base, self.meta[0..sector_bytes]);
            const header = std.mem.bytesToValue(Header, self.meta[0..@sizeOf(Header)]);
            if (!std.mem.eql(u8, &header.magic, &magic)) return .empty;
            const total = @as(u64, @sizeOf(Header)) + header.payload_bytes;
            if (total > config.metadata_bytes or header.block_bytes != config.block_bytes or
                header.data_base != self.data_base) return .{ .torn = header.sequence };
            const span = std.mem.alignForward(u64, total, sector_bytes);
            if (span > sector_bytes) try self.deviceRead(base + sector_bytes, self.meta[sector_bytes..@intCast(span)]);
            if (checksum(self.meta[0..@intCast(total)]) != header.checksum) return .{ .torn = header.sequence };
            return .{ .valid = header.sequence };
        }

        fn checksum(bytes: []const u8) u64 {
            var hasher = std.hash.Wyhash.init(0x5342_3042_4653_0001);
            hasher.update(bytes[0..48]);
            hasher.update(&[_]u8{0} ** 8);
            hasher.update(bytes[56..]);
            return hasher.final();
        }

        /// Parse `meta` (already checksum-verified) into the inode table.
        fn load(self: *Self) Error!void {
            const header = std.mem.bytesToValue(Header, self.meta[0..@sizeOf(Header)]);
            if (header.file_count > config.max_files) return error.Corrupt;
            var at: usize = @sizeOf(Header);
            const end: usize = @sizeOf(Header) + header.payload_bytes;
            var index: usize = 0;
            while (index < header.file_count) : (index += 1) {
                if (end - at < record_prefix_bytes) return error.Corrupt;
                const name_len = std.mem.readInt(u16, self.meta[at..][0..2], .little);
                const extent_count = std.mem.readInt(u16, self.meta[at + 2 ..][0..2], .little);
                const size = std.mem.readInt(u64, self.meta[at + 8 ..][0..8], .little);
                at += record_prefix_bytes;
                if (name_len == 0 or name_len > config.name_bytes or extent_count > config.max_extents) return error.Corrupt;
                const need = align8(name_len) + @as(usize, extent_count) * @sizeOf(Extent);
                if (end - at < need) return error.Corrupt;
                const inode = &self.inodes[index];
                inode.* = .{ .used = true, .name_len = name_len, .size = size, .extent_count = extent_count };
                @memcpy(inode.name[0..name_len], self.meta[at..][0..name_len]);
                at += align8(name_len);
                for (inode.extents[0..extent_count]) |*extent| {
                    extent.* = .{
                        .start = std.mem.readInt(u32, self.meta[at..][0..4], .little),
                        .count = std.mem.readInt(u32, self.meta[at + 4 ..][0..4], .little),
                    };
                    at += @sizeOf(Extent);
                    if (extent.count == 0 or extent.start >= self.total_blocks or
                        extent.count > self.total_blocks - extent.start) return error.Corrupt;
                    if (!self.rangeFree(extent.start, extent.count, &self.current)) return error.Corrupt;
                    self.setRange(&self.current, extent.start, extent.count, true);
                }
                if (size > inode.allocatedBlocks() * config.block_bytes) return error.Corrupt;
                for (self.inodes[0..index]) |*other| {
                    if (std.mem.eql(u8, other.nameSlice(), inode.nameSlice())) return error.Corrupt;
                }
            }
            if (at != end) return error.Corrupt;
        }

        // ── Commit ────────────────────────────────────────────────────

        /// flush(data) -> write the alternate slot -> flush. Completed commits
        /// release blocks freed since the previous one.
        pub fn commit(self: *Self) Error!void {
            if (!self.mounted) return error.NotMounted;
            if (self.failed) return error.Failed;
            errdefer self.failed = true;
            self.device.?.flush() catch return error.DeviceFlushFailed;
            const sequence = self.sequence + 1;
            var at: usize = @sizeOf(Header);
            var count: u32 = 0;
            for (&self.inodes) |*inode| {
                if (!inode.used or inode.name_len == 0) continue;
                std.mem.writeInt(u16, self.meta[at..][0..2], inode.name_len, .little);
                std.mem.writeInt(u16, self.meta[at + 2 ..][0..2], inode.extent_count, .little);
                std.mem.writeInt(u32, self.meta[at + 4 ..][0..4], 0, .little);
                std.mem.writeInt(u64, self.meta[at + 8 ..][0..8], inode.size, .little);
                at += record_prefix_bytes;
                @memcpy(self.meta[at..][0..inode.name_len], inode.nameSlice());
                @memset(self.meta[at + inode.name_len .. at + align8(inode.name_len)], 0);
                at += align8(inode.name_len);
                for (inode.extents[0..inode.extent_count]) |extent| {
                    std.mem.writeInt(u32, self.meta[at..][0..4], extent.start, .little);
                    std.mem.writeInt(u32, self.meta[at + 4 ..][0..4], extent.count, .little);
                    at += @sizeOf(Extent);
                }
                count += 1;
            }
            const header: Header = .{
                .magic = magic,
                .sequence = sequence,
                .payload_bytes = @intCast(at - @sizeOf(Header)),
                .file_count = count,
                .block_bytes = config.block_bytes,
                .total_blocks = self.total_blocks,
                .data_base = self.data_base,
                .checksum = 0,
            };
            @memcpy(self.meta[0..@sizeOf(Header)], std.mem.asBytes(&header));
            const span: usize = @intCast(std.mem.alignForward(u64, at, sector_bytes));
            @memset(self.meta[at..span], 0);
            const sum = checksum(self.meta[0..at]);
            std.mem.writeInt(u64, self.meta[48..56], sum, .little);
            const base = @as(u64, @intCast(sequence & 1)) * config.metadata_bytes;
            var done: usize = 0;
            while (done < span) {
                const n = @min(span - done, self.transfer);
                self.device.?.write(base + done, self.meta[done..][0..n]) catch return error.DeviceWriteFailed;
                done += n;
            }
            self.device.?.flush() catch return error.DeviceFlushFailed;
            self.sequence = sequence;
            self.commits += 1;
            @memcpy(&self.committed, &self.current);
        }

        // ── Names and handles ─────────────────────────────────────────

        fn validName(name: []const u8) Error!void {
            if (name.len == 0) return error.InvalidName;
            if (name.len > config.name_bytes) return error.NameTooLong;
            for (name) |byte| if (byte == 0) return error.InvalidName;
        }

        fn find(self: *Self, name: []const u8) ?u16 {
            for (&self.inodes, 0..) |*inode, index| {
                if (inode.used and inode.name_len != 0 and std.mem.eql(u8, inode.nameSlice(), name)) return @intCast(index);
            }
            return null;
        }

        pub fn exists(self: *Self, name: []const u8) bool {
            return self.find(name) != null;
        }

        fn encode(index: usize, generation: u32) i32 {
            return @intCast((@as(u32, generation & 0x7fffff) << 8) | @as(u32, @intCast(index)));
        }

        fn openOf(self: *Self, handle: i32) Error!*OpenFile {
            if (handle < 0) return error.InvalidHandle;
            const raw: u32 = @intCast(handle);
            const index = raw & 0xff;
            if (index >= config.max_open) return error.InvalidHandle;
            const entry = &self.opens[index];
            if (!entry.in_use or (entry.generation & 0x7fffff) != raw >> 8) return error.InvalidHandle;
            return entry;
        }

        fn inodeOf(self: *Self, handle: i32) Error!*Inode {
            const entry = try self.openOf(handle);
            return &self.inodes[entry.inode];
        }

        pub fn open(self: *Self, name: []const u8, mode: OpenMode) Error!i32 {
            if (!self.mounted) return error.NotMounted;
            try validName(name);
            const slot = for (&self.opens, 0..) |*open_file, index| {
                if (!open_file.in_use) break index;
            } else return error.TooManyOpen;
            var index: u16 = undefined;
            if (self.find(name)) |found| {
                if (mode.exclusive) return error.AlreadyExists;
                if (mode.lock and self.inodes[found].locked) return error.Busy;
                index = found;
            } else {
                if (!mode.create) return error.NotFound;
                if (self.failed) return error.Failed;
                index = for (&self.inodes, 0..) |*inode, at| {
                    if (!inode.used) break @intCast(at);
                } else return error.TooManyFiles;
                const inode = &self.inodes[index];
                inode.* = .{ .used = true, .name_len = @intCast(name.len) };
                @memcpy(inode.name[0..name.len], name);
                self.commit() catch |err| {
                    inode.* = .{};
                    return err;
                };
            }
            const inode = &self.inodes[index];
            inode.open_count += 1;
            if (mode.lock) inode.locked = true;
            const open_file = &self.opens[slot];
            open_file.* = .{ .in_use = true, .inode = index, .locking = mode.lock, .writable = mode.lock or mode.write, .generation = open_file.generation +% 1 };
            return encode(slot, open_file.generation);
        }

        pub fn close(self: *Self, handle: i32) Error!void {
            const open_file = try self.openOf(handle);
            const inode = &self.inodes[open_file.inode];
            if (open_file.locking) inode.locked = false;
            inode.open_count -= 1;
            open_file.in_use = false;
            if (inode.name_len == 0 and inode.open_count == 0) self.release(inode);
        }

        fn release(self: *Self, inode: *Inode) void {
            for (inode.extents[0..inode.extent_count]) |extent| self.setRange(&self.current, extent.start, extent.count, false);
            inode.* = .{};
        }

        pub fn length(self: *Self, handle: i32) Error!u64 {
            return (try self.inodeOf(handle)).size;
        }

        pub fn position(self: *Self, handle: i32) Error!*u64 {
            return &(try self.openOf(handle)).position;
        }

        /// Durable: commits every pending size/extent change of every file.
        pub fn sync(self: *Self, handle: i32) Error!void {
            _ = try self.openOf(handle);
            try self.commit();
        }

        /// Atomic rename. replace = false refuses an existing target
        /// (publishNew); true replaces it (replaceAtomic). A replaced or
        /// removed file stays readable through handles already open on it.
        pub fn rename(self: *Self, from: []const u8, to: []const u8, replace: bool) Error!void {
            if (!self.mounted) return error.NotMounted;
            if (self.failed) return error.Failed;
            try validName(from);
            try validName(to);
            const source = self.find(from) orelse return error.NotFound;
            if (std.mem.eql(u8, from, to)) return;
            if (self.find(to)) |target| {
                if (!replace) return error.AlreadyExists;
                self.unname(&self.inodes[target]);
            }
            const inode = &self.inodes[source];
            inode.name_len = @intCast(to.len);
            @memcpy(inode.name[0..to.len], to);
            try self.commit();
        }

        pub fn remove(self: *Self, name: []const u8) Error!void {
            if (!self.mounted) return error.NotMounted;
            if (self.failed) return error.Failed;
            try validName(name);
            const index = self.find(name) orelse return error.NotFound;
            self.unname(&self.inodes[index]);
            try self.commit();
        }

        fn unname(self: *Self, inode: *Inode) void {
            if (inode.open_count == 0) self.release(inode) else inode.name_len = 0;
        }

        // ── Data ──────────────────────────────────────────────────────

        const Location = struct { device_offset: u64, contiguous: u64 };

        fn locate(self: *Self, inode: *const Inode, offset: u64) Location {
            var base: u64 = 0;
            for (inode.extents[0..inode.extent_count]) |extent| {
                const bytes = @as(u64, extent.count) * config.block_bytes;
                if (offset < base + bytes) return .{
                    .device_offset = self.data_base + @as(u64, extent.start) * config.block_bytes + (offset - base),
                    .contiguous = base + bytes - offset,
                };
                base += bytes;
            }
            unreachable;
        }

        pub fn readAt(self: *Self, handle: i32, offset: u64, out: []u8) Error!usize {
            const inode = try self.inodeOf(handle);
            if (offset >= inode.size or out.len == 0) return 0;
            const total: usize = @intCast(@min(out.len, inode.size - offset));
            var done: usize = 0;
            while (done < total) {
                const at = offset + done;
                const sector = at & ~@as(u64, sector_bytes - 1);
                const head: usize = @intCast(at - sector);
                const where = self.locate(inode, sector);
                const span: usize = @intCast(@min(where.contiguous, self.transfer));
                const want = @min(total - done, span - head);
                const read_bytes: usize = @intCast(std.mem.alignForward(u64, head + want, sector_bytes));
                try self.deviceRead(where.device_offset, self.staging[0..read_bytes]);
                @memcpy(out[done..][0..want], self.staging[head..][0..want]);
                done += want;
            }
            return total;
        }

        pub fn append(self: *Self, handle: i32, bytes: []const u8) Error!void {
            const open_file = try self.openOf(handle);
            if (!open_file.writable) return error.NotWritable;
            if (self.failed) return error.Failed;
            const inode = &self.inodes[open_file.inode];
            if (bytes.len == 0) return;
            try self.ensureCapacity(inode, inode.size + bytes.len);
            var source = bytes;
            while (source.len != 0) {
                const at = inode.size;
                const sector = at & ~@as(u64, sector_bytes - 1);
                const head: usize = @intCast(at - sector);
                const where = self.locate(inode, sector);
                const span: usize = @intCast(@min(where.contiguous, self.transfer));
                const n = @min(source.len, span - head);
                if (head != 0) {
                    if (inode.tail_valid and inode.tail_offset == sector) {
                        @memcpy(self.staging[0..head], inode.tail[0..head]);
                    } else try self.deviceRead(where.device_offset, self.staging[0..sector_bytes]);
                }
                @memcpy(self.staging[head..][0..n], source[0..n]);
                const filled = head + n;
                const padded: usize = @intCast(std.mem.alignForward(u64, filled, sector_bytes));
                @memset(self.staging[filled..padded], 0);
                self.device.?.write(where.device_offset, self.staging[0..padded]) catch {
                    inode.tail_valid = false;
                    return error.DeviceWriteFailed;
                };
                inode.size = at + n;
                if (filled % sector_bytes != 0) {
                    inode.tail_offset = sector + padded - sector_bytes;
                    @memcpy(&inode.tail, self.staging[padded - sector_bytes .. padded]);
                    inode.tail_valid = true;
                } else inode.tail_valid = false;
                source = source[n..];
            }
        }

        /// Shrinking releases whole blocks past the new end and commits
        /// before returning. Growing appends zeros (not durable until sync).
        pub fn truncate(self: *Self, handle: i32, size: u64) Error!void {
            const open_file = try self.openOf(handle);
            if (!open_file.writable) return error.NotWritable;
            if (self.failed) return error.Failed;
            const inode = &self.inodes[open_file.inode];
            if (size > inode.size) {
                const zeros = [_]u8{0} ** sector_bytes;
                while (inode.size < size) try self.append(handle, zeros[0..@intCast(@min(size - inode.size, zeros.len))]);
                return;
            }
            inode.size = size;
            inode.tail_valid = false;
            var keep: u64 = (size + config.block_bytes - 1) / config.block_bytes;
            var count: u16 = 0;
            for (inode.extents[0..inode.extent_count]) |*extent| {
                if (keep >= extent.count) {
                    keep -= extent.count;
                    count += 1;
                    continue;
                }
                const kept: u32 = @intCast(keep);
                self.setRange(&self.current, extent.start + kept, extent.count - kept, false);
                extent.count = kept;
                keep = 0;
                if (kept != 0) count += 1;
            }
            inode.extent_count = count;
            try self.commit();
        }

        // ── Allocation ────────────────────────────────────────────────

        fn ensureCapacity(self: *Self, inode: *Inode, size: u64) Error!void {
            const have = inode.allocatedBlocks();
            const blocks_needed = (size + config.block_bytes - 1) / config.block_bytes;
            if (blocks_needed <= have) return;
            if (blocks_needed > self.total_blocks) return error.NoSpace;
            const need: u32 = @intCast(blocks_needed - have);
            const growth: u32 = @intCast(std.math.clamp(have / 2, config.min_chunk_blocks, config.max_chunk_blocks));
            const want = @max(need, growth);
            const saved_count = inode.extent_count;
            const saved_last: u32 = if (saved_count == 0) 0 else inode.extents[saved_count - 1].count;
            var remaining = need;
            var wanted = want;
            errdefer {
                // Roll back every block taken by this call.
                var index = inode.extent_count;
                while (index > saved_count) {
                    index -= 1;
                    const extent = inode.extents[index];
                    self.setRange(&self.current, extent.start, extent.count, false);
                }
                inode.extent_count = saved_count;
                if (saved_count != 0) {
                    const last = &inode.extents[saved_count - 1];
                    if (last.count > saved_last) self.setRange(&self.current, last.start + saved_last, last.count - saved_last, false);
                    last.count = saved_last;
                }
            }
            // 1. Grow the last extent in place.
            if (inode.extent_count != 0) {
                const last = &inode.extents[inode.extent_count - 1];
                const end = last.start + last.count;
                const run = self.freeRunAt(end, wanted);
                if (run != 0) {
                    self.setRange(&self.current, end, run, true);
                    last.count += run;
                    remaining -|= run;
                    wanted -|= run;
                }
            }
            if (remaining == 0) return;
            // 2. One run holding the whole growth, or at least what is needed.
            if (self.findRun(wanted) orelse self.findRun(remaining)) |start| {
                const take = if (self.freeRunAt(start, wanted) >= wanted) wanted else remaining;
                try self.addExtent(inode, start, take);
                return;
            }
            // 3. Fragmented window: first-fit pieces.
            while (remaining != 0) {
                const start = self.findRun(1) orelse return error.NoSpace;
                const take = self.freeRunAt(start, remaining);
                try self.addExtent(inode, start, take);
                remaining -= take;
            }
        }

        fn addExtent(self: *Self, inode: *Inode, start: u32, count: u32) Error!void {
            if (inode.extent_count == config.max_extents) return error.TooManyExtents;
            self.setRange(&self.current, start, count, true);
            inode.extents[inode.extent_count] = .{ .start = start, .count = count };
            inode.extent_count += 1;
        }

        fn isFree(self: *const Self, block: u32) bool {
            const word = block / 64;
            const bit = @as(u64, 1) << @intCast(block % 64);
            return (self.current[word] | self.committed[word]) & bit == 0;
        }

        /// Free blocks starting exactly at `start`, at most `limit`.
        fn freeRunAt(self: *const Self, start: u32, limit: u32) u32 {
            var count: u32 = 0;
            while (count < limit and start + count < self.total_blocks and self.isFree(start + count)) count += 1;
            return count;
        }

        /// First block of the first free run of at least `length` blocks.
        fn findRun(self: *const Self, wanted: u32) ?u32 {
            if (wanted == 0 or wanted > self.total_blocks) return null;
            var block: u32 = 0;
            var run: u32 = 0;
            while (block < self.total_blocks) {
                const word = block / 64;
                if (block % 64 == 0 and (self.current[word] | self.committed[word]) == ~@as(u64, 0)) {
                    run = 0;
                    block += 64;
                    continue;
                }
                if (self.isFree(block)) {
                    run += 1;
                    if (run == wanted) return block + 1 - wanted;
                } else run = 0;
                block += 1;
            }
            return null;
        }

        fn rangeFree(self: *const Self, start: u32, count: u32, map: *const [words]u64) bool {
            _ = self;
            var block = start;
            while (block < start + count) : (block += 1) {
                if (map[block / 64] & (@as(u64, 1) << @intCast(block % 64)) != 0) return false;
            }
            return true;
        }

        fn setRange(self: *Self, map: *[words]u64, start: u32, count: u32, value: bool) void {
            _ = self;
            var block = start;
            while (block < start + count) : (block += 1) {
                const bit = @as(u64, 1) << @intCast(block % 64);
                if (value) map[block / 64] |= bit else map[block / 64] &= ~bit;
            }
        }

        fn deviceRead(self: *Self, offset: u64, out: []u8) Error!void {
            var done: usize = 0;
            while (done < out.len) {
                const n = @min(out.len - done, self.transfer);
                self.device.?.read(offset + done, out[done..][0..n]) catch return error.DeviceReadFailed;
                done += n;
            }
        }

        // ── Inspection (tests, diagnostics) ───────────────────────────

        /// The name of the index-th named file, in table order.
        pub fn nameAt(self: *const Self, index: usize) ?[]const u8 {
            var seen: usize = 0;
            for (&self.inodes) |*inode| {
                if (!inode.used or inode.name_len == 0) continue;
                if (seen == index) return inode.nameSlice();
                seen += 1;
            }
            return null;
        }

        /// Structural check: extents in bounds and disjoint, the current
        /// bitmap equals their union, sizes within allocations.
        pub fn check(self: *const Self) bool {
            var seen: [words]u64 = @splat(0);
            for (&self.inodes) |*inode| {
                if (!inode.used) continue;
                if (inode.size > inode.allocatedBlocks() * config.block_bytes) return false;
                for (inode.extents[0..inode.extent_count]) |extent| {
                    if (extent.count == 0 or extent.start + extent.count > self.total_blocks) return false;
                    if (!self.rangeFree(extent.start, extent.count, &seen)) return false;
                    var block = extent.start;
                    while (block < extent.start + extent.count) : (block += 1) seen[block / 64] |= @as(u64, 1) << @intCast(block % 64);
                }
            }
            return std.mem.eql(u64, &seen, &self.current);
        }
    };
}
