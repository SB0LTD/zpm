//! Out-of-line SQL values (Layer 0; B12 wave 7, value-heap lane).
//! Design: docs/SQL_VALUE_HEAP.md.
//!
//! A bounded, caller-owned arena of 16-byte-aligned blocks. A block is a
//! 16-byte header followed by its payload: units u32 (block size in 16-byte
//! units, header included), len u32 (payload bytes; the free-list link while
//! free), epoch u32 (the statement epoch that allocated it), state u32 (a
//! magic, the used bit, the mark bit and, for a compressed payload, the
//! packed bit with its padding). Blocks never move: a value's
//! handle is the address of its payload.
//!
//! Allocation bumps the high-water mark while it fits, then takes the first
//! fit from segregated free lists (one per power of two of the size in
//! units), splitting a larger block. Reclamation is mark and sweep, driven by
//! the owner (the Database marks every row version's values): `sweep` frees
//! every used block that is neither marked nor allocated in the current
//! epoch, coalesces neighbours, rebuilds the free lists and lowers the
//! high-water mark over a free tail. Nothing allocates; nothing here reads
//! client bytes other than the payloads it copies.
const types = @import("types.sig");
const Error = types.Error;

pub const unit: usize = 16;
pub const header_bytes: usize = 16;
const magic: u32 = 0x5648_0000;
const magic_mask: u32 = 0xffff_0000;
const used_bit: u32 = 1;
const mark_bit: u32 = 2;
/// The payload is a compressed value (compression.sig); the bits above
/// count the zero bytes that follow it.
const packed_bit: u32 = 4;
const padding_shift: u5 = 4;
/// The most zero bytes a compressed payload may be filled up with.
pub const max_padding: usize = 0xfff;
/// Size classes: class k holds free blocks of [2^k, 2^(k+1)) units.
const class_count: usize = 33;
/// The largest heap the u32 unit offsets address (64 GiB).
pub const max_units: usize = 0xffff_fff0;

pub const Stats = struct {
    capacity: usize = 0,
    high: usize = 0,
    used_blocks: usize = 0,
    used_bytes: usize = 0,
    free_bytes: usize = 0,
    collections: u64 = 0,
    freed_blocks: u64 = 0,
};

fn read32(bytes: []const u8, at: usize) u32 {
    return @as(u32, bytes[at]) | (@as(u32, bytes[at + 1]) << 8) | (@as(u32, bytes[at + 2]) << 16) | (@as(u32, bytes[at + 3]) << 24);
}

fn write32(bytes: []u8, at: usize, value: u32) void {
    bytes[at] = @truncate(value);
    bytes[at + 1] = @truncate(value >> 8);
    bytes[at + 2] = @truncate(value >> 16);
    bytes[at + 3] = @truncate(value >> 24);
}

fn classOf(units: usize) usize {
    var class: usize = 0;
    var size = units;
    while (size > 1 and class + 1 < class_count) : (class += 1) size >>= 1;
    return class;
}

/// Units of a block holding `len` payload bytes (header included).
pub fn unitsFor(len: usize) ?usize {
    const total = @addWithOverflow(len, header_bytes + unit - 1);
    if (total[1] != 0) return null;
    const units = total[0] / unit;
    return if (units > max_units) null else units;
}

pub const Heap = struct {
    bytes: []u8 = &.{},
    /// High-water mark in units: blocks cover [0, high).
    high: usize = 0,
    /// Free-list heads per class: block unit offset + 1 (0: empty).
    heads: [class_count]u32 = @splat(0),
    /// Statement epoch; blocks of the current epoch survive every sweep.
    epoch: u32 = 1,
    /// Largest payload one value may have (54000 beyond it).
    max_value: usize = 0,
    used_blocks: usize = 0,
    used_units: usize = 0,
    collections: u64 = 0,
    freed_blocks: u64 = 0,
    /// A contiguous reservation [reserve_at, reserve_end) in units that
    /// takeReserved carves (change-record replay; see reserve).
    reserve_at: usize = 0,
    reserve_end: usize = 0,

    /// Binds caller-owned memory (16-byte aligned, at most 64 GiB). An empty
    /// slice disables the heap. Rebinding drops every block.
    pub fn bind(self: *Heap, bytes: []u8, max_value: usize) Error!void {
        if (bytes.len != 0) {
            if (@intFromPtr(bytes.ptr) % unit != 0) return error.InvalidParameterValue;
            if (bytes.len / unit > max_units or bytes.len < 2 * unit or max_value == 0) return error.InvalidParameterValue;
        }
        self.* = .{ .bytes = bytes[0 .. bytes.len - bytes.len % unit], .max_value = max_value };
    }

    pub inline fn enabled(self: *const Heap) bool {
        return self.bytes.len != 0;
    }

    /// Whether any block is in use (values may be referenced).
    pub inline fn holdsValues(self: *const Heap) bool {
        return self.used_blocks != 0;
    }

    fn capacityUnits(self: *const Heap) usize {
        return self.bytes.len / unit;
    }

    /// Whether `ptr` is a payload address inside this heap.
    pub fn contains(self: *const Heap, ptr: [*]const u8) bool {
        if (self.bytes.len == 0) return false;
        const start = @intFromPtr(self.bytes.ptr);
        const address = @intFromPtr(ptr);
        return address >= start + header_bytes and address < start + self.high * unit;
    }

    /// Whether `payload` is exactly one used block's value (a handle this
    /// heap returned), not merely bytes inside the heap.
    pub fn owns(self: *const Heap, payload: []const u8) bool {
        if (!self.contains(payload.ptr)) return false;
        const offset = @intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr) - header_bytes;
        if (offset % unit != 0) return false;
        const h = self.headerConst(offset / unit);
        const state = read32(h, 12);
        return state & magic_mask == magic and state & used_bit != 0 and read32(h, 4) == payload.len;
    }

    /// A stored value's identity: the unit its payload starts at. Blocks do
    /// not move, so it stays the value's while the value lives. Null for
    /// bytes that are no value of this heap.
    pub fn identity(self: *const Heap, payload: []const u8) ?u32 {
        if (!self.owns(payload)) return null;
        return @intCast((@intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr)) / unit);
    }

    /// The next statement epoch: blocks of earlier epochs become collectable
    /// once no version marks them.
    pub fn advance(self: *Heap) void {
        self.epoch +%= 1;
        if (self.epoch == 0) self.epoch = 1;
    }

    /// Records that `payload`, a value alloc or takeReserved just gave, holds
    /// a compressed value followed by `padding` zero bytes. The block says
    /// so for as long as it lives; the cell that refers to it does not.
    pub fn setPacked(self: *Heap, payload: []const u8, padding: usize) void {
        const at = (@intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr)) / unit - 1;
        const h = self.header(at);
        write32(h, 12, read32(h, 12) | packed_bit | (@as(u32, @intCast(padding)) << padding_shift));
    }

    /// The compressed value `payload` is, without the bytes it was filled up
    /// with; null for every other value, stored here or not.
    pub fn packedValue(self: *const Heap, payload: []const u8) ?[]const u8 {
        if (!self.owns(payload)) return null;
        const at = (@intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr)) / unit - 1;
        const state = read32(self.headerConst(at), 12);
        if (state & packed_bit == 0) return null;
        return payload[0 .. payload.len - ((state & ~magic_mask) >> padding_shift)];
    }

    /// Shortens the value `payload` (one alloc just gave) to `len` bytes and
    /// gives the rest of its block back.
    pub fn shrink(self: *Heap, payload: []u8, len: usize) []u8 {
        const at = (@intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr)) / unit - 1;
        const h = self.header(at);
        const units: usize = read32(h, 0);
        const keep = unitsFor(len).?;
        write32(h, 4, @intCast(len));
        // A remainder too small for a value stays in the block.
        if (units - keep >= 2) {
            write32(h, 0, @intCast(keep));
            self.used_units -= units - keep;
            if (at + units == self.high) self.high = at + keep else self.setFree(at + keep, units - keep);
        }
        return payload[0..len];
    }

    /// Gives back a value alloc just gave and nothing refers to.
    pub fn discard(self: *Heap, payload: []const u8) void {
        const at = (@intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr)) / unit - 1;
        const units: usize = read32(self.header(at), 0);
        self.used_blocks -= 1;
        self.used_units -= units;
        if (at + units == self.high) self.high = at else self.setFree(at, units);
    }

    fn header(self: *Heap, at: usize) []u8 {
        return self.bytes[at * unit ..][0..header_bytes];
    }

    fn headerConst(self: *const Heap, at: usize) []const u8 {
        return self.bytes[at * unit ..][0..header_bytes];
    }

    fn setUsed(self: *Heap, at: usize, units: usize, len: usize) []u8 {
        const h = self.header(at);
        write32(h, 0, @intCast(units));
        write32(h, 4, @intCast(len));
        write32(h, 8, self.epoch);
        write32(h, 12, magic | used_bit);
        self.used_blocks += 1;
        self.used_units += units;
        return self.bytes[at * unit + header_bytes ..][0..len];
    }

    fn setFree(self: *Heap, at: usize, units: usize) void {
        const h = self.header(at);
        write32(h, 0, @intCast(units));
        write32(h, 8, 0);
        write32(h, 12, magic);
        const class = classOf(units);
        write32(h, 4, self.heads[class]);
        self.heads[class] = @intCast(at + 1);
    }

    fn unlink(self: *Heap, class: usize, at: usize, previous: ?usize) void {
        const next = read32(self.headerConst(at), 4);
        if (previous) |prior| write32(self.header(prior), 4, next) else self.heads[class] = next;
    }

    /// A block for `len` payload bytes without collecting, or null.
    pub fn alloc(self: *Heap, len: usize) ?[]u8 {
        if (self.bytes.len == 0 or len > self.max_value) return null;
        const units = unitsFor(len) orelse return null;
        if (self.capacityUnits() - self.high >= units) {
            const at = self.high;
            self.high += units;
            return self.setUsed(at, units, len);
        }
        var class = classOf(units);
        while (class < class_count) : (class += 1) {
            var link = self.heads[class];
            var previous: ?usize = null;
            while (link != 0) {
                const at: usize = link - 1;
                const size: usize = read32(self.headerConst(at), 0);
                if (size >= units) {
                    self.unlink(class, at, previous);
                    // A remainder too small for a value stays in the block.
                    if (size - units < 2) return self.setUsed(at, size, len);
                    self.setFree(at + units, size - units);
                    return self.setUsed(at, units, len);
                }
                previous = at;
                link = read32(self.headerConst(at), 4);
            }
        }
        return null;
    }

    /// Marks the block whose payload `payload` is (a handle from this heap).
    pub fn mark(self: *Heap, payload: []const u8) void {
        if (!self.contains(payload.ptr)) return;
        const offset = @intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr) - header_bytes;
        if (offset % unit != 0) return;
        const h = self.header(offset / unit);
        const state = read32(h, 12);
        if (state & magic_mask != magic or state & used_bit == 0) return;
        write32(h, 12, state | mark_bit);
    }

    /// Frees every used block that is unmarked and older than the current
    /// epoch, clears the marks, coalesces free neighbours and rebuilds the
    /// free lists. The caller marked every live value first.
    pub fn sweep(self: *Heap) void {
        // An open reservation's unused part becomes an ordinary free block.
        self.release();
        self.heads = @splat(0);
        self.collections += 1;
        var at: usize = 0;
        var run_start: ?usize = null;
        while (at < self.high) {
            const h = self.header(at);
            const units: usize = read32(h, 0);
            const state = read32(h, 12);
            var free = state & used_bit == 0;
            if (!free) {
                const keep = state & mark_bit != 0 or read32(h, 8) == self.epoch;
                if (keep) {
                    write32(h, 12, state & ~mark_bit);
                } else {
                    free = true;
                    self.used_blocks -= 1;
                    self.used_units -= units;
                    self.freed_blocks += 1;
                    write32(h, 12, magic);
                }
            }
            if (free) {
                if (run_start == null) run_start = at;
            } else if (run_start) |start| {
                self.setFree(start, at - start);
                run_start = null;
            }
            at += units;
        }
        // A free tail returns to the bump region.
        if (run_start) |start| self.high = start;
        self.reserve_at = 0;
        self.reserve_end = 0;
    }

    /// Reserves one contiguous extent for `units` units so that takeReserved
    /// cannot fail until the reservation is used or released. The caller
    /// collects and retries when this returns false.
    pub fn reserve(self: *Heap, units: usize) bool {
        self.release();
        if (units == 0) return true;
        const capacity = self.capacityUnits();
        if (capacity - self.high >= units) {
            self.reserve_at = self.high;
            self.reserve_end = self.high + units;
            self.high += units;
            return true;
        }
        var class = classOf(units);
        while (class < class_count) : (class += 1) {
            var link = self.heads[class];
            var previous: ?usize = null;
            while (link != 0) {
                const at: usize = link - 1;
                const size: usize = read32(self.headerConst(at), 0);
                if (size >= units) {
                    self.unlink(class, at, previous);
                    self.reserve_at = at;
                    self.reserve_end = at + size;
                    return true;
                }
                previous = at;
                link = read32(self.headerConst(at), 4);
            }
        }
        return false;
    }

    /// A block carved from the open reservation, or null when it does not
    /// fit (the caller sized the reservation with unitsFor of each value).
    pub fn takeReserved(self: *Heap, len: usize) ?[]u8 {
        if (len > self.max_value) return null;
        const units = unitsFor(len) orelse return null;
        if (self.reserve_end - self.reserve_at < units) return null;
        const at = self.reserve_at;
        self.reserve_at += units;
        return self.setUsed(at, units, len);
    }

    /// Returns the unused part of a reservation to the free lists.
    pub fn release(self: *Heap) void {
        if (self.reserve_end == 0) return;
        if (self.reserve_end > self.reserve_at) {
            if (self.reserve_end == self.high) {
                self.high = self.reserve_at;
            } else self.setFree(self.reserve_at, self.reserve_end - self.reserve_at);
        }
        self.reserve_at = 0;
        self.reserve_end = 0;
    }

    pub fn stats(self: *const Heap) Stats {
        const capacity = self.bytes.len;
        return .{
            .capacity = capacity,
            .high = self.high * unit,
            .used_blocks = self.used_blocks,
            .used_bytes = self.used_units * unit,
            .free_bytes = capacity - self.used_units * unit,
            .collections = self.collections,
            .freed_blocks = self.freed_blocks,
        };
    }
};
