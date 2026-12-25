//! GUID partition tables (UEFI specification 2.10, chapter 5): read and
//! checked in full before anything in them is believed, and built for a
//! whole disk. Blocks of 512 and of 4096 bytes. No writes happen here
//! except in `writeBackup` and `writePrimary`.
//!
//! A table is read into the caller's `Table`; everything is little-endian
//! on the disk, GUIDs as their first three fields little-endian too (the
//! constants below are already in disk order).

const std = @import("std");
const block = @import("block.sig");

/// An EFI System Partition: C12A7328-F81F-11D2-BA4B-00A0C93EC93B.
pub const ESP_TYPE = [16]u8{ 0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b };

pub const ENTRY_BYTES = 128;
pub const ENTRIES = 128;
pub const ENTRIES_BYTES = ENTRIES * ENTRY_BYTES;
pub const HEADER_BYTES = 92;
/// Partitions start and end on 1 MiB, whatever the disk's blocks are.
pub const ALIGN_BYTES: u64 = 1 << 20;
pub const MAX_BLOCK = 4096;

pub const Error = block.Error || error{
    /// Blocks that are not 512 or 4096 bytes.
    BlockSize,
    /// Too few blocks for a table at each end.
    TooSmall,
    /// No "EFI PART" where a header belongs.
    NoTable,
    /// A checksum, a location or a size that is wrong.
    BadHeader,
    BadEntries,
};

/// Where the parts of a table are on a disk of `blocks` blocks.
pub const Geometry = struct {
    blocks: u64,
    block_bytes: u32,

    pub fn of(d: block.Disk) Error!Geometry {
        if (d.block_bytes != 512 and d.block_bytes != 4096) return error.BlockSize;
        const g = Geometry{ .blocks = d.blocks, .block_bytes = d.block_bytes };
        // (both tables and one aligned mebibyte at each end)
        if (d.blocks < 4 * g.alignBlocks()) return error.TooSmall;
        return g;
    }
    pub fn entryBlocks(g: Geometry) u64 {
        return ENTRIES_BYTES / g.block_bytes;
    }
    pub fn firstUsable(g: Geometry) u64 {
        return 2 + g.entryBlocks();
    }
    pub fn lastUsable(g: Geometry) u64 {
        return g.blocks - 2 - g.entryBlocks();
    }
    pub fn alignBlocks(g: Geometry) u64 {
        return ALIGN_BYTES / g.block_bytes;
    }
    fn headerLba(g: Geometry, which: Which) u64 {
        return if (which == .primary) 1 else g.blocks - 1;
    }
    /// Where this file puts the entries (a foreign primary table may have
    /// them elsewhere).
    pub fn entriesLba(g: Geometry, which: Which) u64 {
        return if (which == .primary) 2 else g.blocks - 1 - g.entryBlocks();
    }
};

pub const Which = enum { primary, backup };

pub const Entry = struct {
    type: [16]u8,
    unique: [16]u8,
    first: u64,
    /// The last block, itself included.
    last: u64,
    attributes: u64 = 0,

    pub fn blocks(e: Entry) u64 {
        return e.last - e.first + 1;
    }
};

/// A table read and checked, or one being built.
pub const Table = struct {
    disk_guid: [16]u8 = @splat(0),
    first_usable: u64 = 0,
    last_usable: u64 = 0,
    count: u32 = ENTRIES,
    entries: [ENTRIES_BYTES]u8 align(8) = @splat(0),

    pub fn clear(t: *Table) void {
        t.* = .{};
    }

    /// Entry `i`, null when it is unused.
    pub fn get(t: *const Table, i: usize) ?Entry {
        if (i >= t.count) return null;
        const e = t.entries[i * ENTRY_BYTES ..][0..ENTRY_BYTES];
        if (std.mem.allEqual(u8, e[0..16], 0)) return null;
        return .{
            .type = e[0..16].*,
            .unique = e[16..32].*,
            .first = rd64(e, 32),
            .last = rd64(e, 40),
            .attributes = rd64(e, 48),
        };
    }

    pub fn set(t: *Table, i: usize, e: Entry, name: []const u8) void {
        const b = t.entries[i * ENTRY_BYTES ..][0..ENTRY_BYTES];
        @memset(b, 0);
        b[0..16].* = e.type;
        b[16..32].* = e.unique;
        wr64(b, 32, e.first);
        wr64(b, 40, e.last);
        wr64(b, 48, e.attributes);
        for (name[0..@min(name.len, 36)], 0..) |c, k| b[56 + k * 2] = c;
    }

    /// How many partitions it has.
    pub fn used(t: *const Table) u32 {
        var n: u32 = 0;
        for (0..t.count) |i| {
            if (t.get(i) != null) n += 1;
        }
        return n;
    }
};

/// Read one of a disk's two tables into `t` and check it: signature, size,
/// checksums, its own place and the other's, the usable range, and every
/// partition inside that range and apart from the others.
pub fn read(d: block.Disk, which: Which, t: *Table) Error!void {
    const g = try Geometry.of(d);
    t.clear();
    var raw: [MAX_BLOCK]u8 align(8) = undefined;
    const h = raw[0..g.block_bytes];
    const at = g.headerLba(which);
    try d.read(at, h);
    if (!std.mem.eql(u8, h[0..8], "EFI PART")) return error.NoTable;
    const size = rd32(h, 12);
    if (size < HEADER_BYTES or size > g.block_bytes) return error.BadHeader;
    const crc = rd32(h, 16);
    wr32(h, 16, 0);
    if (std.hash.Crc32.hash(h[0..size]) != crc) return error.BadHeader;
    if (rd32(h, 8) != 0x00010000 or rd64(h, 24) != at) return error.BadHeader;
    // (the backup belongs in the last block; an image written to a larger
    // disk has it earlier, which is not a table this code wrote)
    if (rd64(h, 32) != g.headerLba(if (which == .primary) .backup else .primary)) return error.BadHeader;
    t.first_usable = rd64(h, 40);
    t.last_usable = rd64(h, 48);
    t.disk_guid = h[56..72].*;
    const entries_at = rd64(h, 72);
    const count = rd32(h, 80);
    if (rd32(h, 84) != ENTRY_BYTES or count == 0 or count > ENTRIES) return error.BadHeader;
    t.count = count;
    if (t.first_usable < 2 or t.first_usable > t.last_usable or t.last_usable >= g.blocks - 1) return error.BadHeader;
    const n = (@as(u64, count) * ENTRY_BYTES + g.block_bytes - 1) / g.block_bytes;
    if (which == .primary) {
        if (entries_at < 2 or entries_at > g.blocks - n or entries_at + n > t.first_usable) return error.BadHeader;
    } else {
        if (entries_at <= t.last_usable or entries_at > g.blocks - 1 or entries_at + n > g.blocks - 1) return error.BadHeader;
    }
    try readRun(d, entries_at, t.entries[0..@intCast(n * g.block_bytes)]);
    if (std.hash.Crc32.hash(t.entries[0 .. count * ENTRY_BYTES]) != rd32(h, 88)) return error.BadEntries;
    @memset(t.entries[count * ENTRY_BYTES ..], 0);
    for (0..count) |i| {
        const e = t.get(i) orelse continue;
        if (e.first < t.first_usable or e.first > e.last or e.last > t.last_usable) return error.BadEntries;
        for (0..i) |k| {
            const o = t.get(k) orelse continue;
            if (e.first <= o.last and o.first <= e.last) return error.BadEntries;
        }
    }
}

/// Both tables say the same.
pub fn same(a: *const Table, b: *const Table) bool {
    return a.count == b.count and a.first_usable == b.first_usable and a.last_usable == b.last_usable and
        std.mem.eql(u8, &a.disk_guid, &b.disk_guid) and std.mem.eql(u8, &a.entries, &b.entries);
}

/// The header of `t` as one block (`out`), for either end of the disk.
pub fn header(g: Geometry, t: *const Table, which: Which, out: []u8) void {
    std.debug.assert(out.len == g.block_bytes);
    @memset(out, 0);
    @memcpy(out[0..8], "EFI PART");
    wr32(out, 8, 0x00010000);
    wr32(out, 12, HEADER_BYTES);
    wr64(out, 24, g.headerLba(which));
    wr64(out, 32, g.headerLba(if (which == .primary) .backup else .primary));
    wr64(out, 40, g.firstUsable());
    wr64(out, 48, g.lastUsable());
    out[56..72].* = t.disk_guid;
    wr64(out, 72, g.entriesLba(which));
    wr32(out, 80, ENTRIES);
    wr32(out, 84, ENTRY_BYTES);
    wr32(out, 88, std.hash.Crc32.hash(&t.entries));
    wr32(out, 16, std.hash.Crc32.hash(out[0..HEADER_BYTES]));
}

/// The protective MBR: one partition of type 0xEE over the whole disk, so
/// that a program that knows no GPT sees no free space.
pub fn protectiveMbr(g: Geometry, out: []u8) void {
    std.debug.assert(out.len == g.block_bytes);
    @memset(out, 0);
    const p = out[446..462];
    p[1..4].* = .{ 0x00, 0x02, 0x00 };
    p[4] = 0xee;
    p[5..8].* = .{ 0xff, 0xff, 0xff };
    wr32(p, 8, 1);
    wr32(p, 12, @intCast(@min(g.blocks - 1, 0xffffffff)));
    out[510] = 0x55;
    out[511] = 0xaa;
}

/// The backup table at the disk's end, then a flush.
pub fn writeBackup(d: block.Disk, t: *const Table) Error!void {
    const g = try Geometry.of(d);
    var raw: [MAX_BLOCK]u8 align(8) = undefined;
    const b = raw[0..g.block_bytes];
    try writeRun(d, g.entriesLba(.backup), &t.entries);
    header(g, t, .backup, b);
    try d.write(g.headerLba(.backup), b);
    try d.flush();
}

/// The protective MBR and the primary entries, a flush, and last the one
/// block that makes the disk partitioned: the primary header.
pub fn writePrimary(d: block.Disk, t: *const Table) Error!void {
    const g = try Geometry.of(d);
    var raw: [MAX_BLOCK]u8 align(8) = undefined;
    const b = raw[0..g.block_bytes];
    protectiveMbr(g, b);
    try d.write(0, b);
    try writeRun(d, g.entriesLba(.primary), &t.entries);
    try d.flush();
    header(g, t, .primary, b);
    try d.write(1, b);
    try d.flush();
}

/// A transfer of any length, in pieces the disk takes.
pub fn readRun(d: block.Disk, lba: u64, out: []u8) block.Error!void {
    var done: usize = 0;
    while (done < out.len) {
        const n = @min(out.len - done, d.max_bytes);
        try d.read(lba + done / d.block_bytes, out[done..][0..n]);
        done += n;
    }
}
pub fn writeRun(d: block.Disk, lba: u64, data: []const u8) block.Error!void {
    var done: usize = 0;
    while (done < data.len) {
        const n = @min(data.len - done, d.max_bytes);
        try d.write(lba + done / d.block_bytes, data[done..][0..n]);
        done += n;
    }
}

/// 16 random bytes as a version 4 GUID, in disk order.
pub fn randomGuid(random: [16]u8) [16]u8 {
    var g = random;
    g[7] = (g[7] & 0x0f) | 0x40;
    g[8] = (g[8] & 0x3f) | 0x80;
    return g;
}

fn rd32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}
fn rd64(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, b[at..][0..8], .little);
}
fn wr32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}
fn wr64(b: []u8, at: usize, v: u64) void {
    std.mem.writeInt(u64, b[at..][0..8], v, .little);
}
