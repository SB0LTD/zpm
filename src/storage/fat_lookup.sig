//! Finds a file on a FAT32 volume and says when it was last written: enough
//! to tell a boot partition apart from another. Reads only, a block at a
//! time, bounded (a looped or endless chain ends). Microsoft's FAT32 File
//! System Specification 1.03 is the reference.

const std = @import("std");
const block = @import("block.sig");

pub const Error = block.Error || error{
    /// No FAT32 volume with this disk's block size there.
    NotFat32,
};

pub const File = struct {
    cluster: u32,
    size: u32,
    /// The date and time of the last write as FAT keeps them: the date in
    /// the high half, the time in the low one (seconds()).
    modified: u32,
};

const MAX_CLUSTERS = 64;

pub const Volume = struct {
    disk: block.Disk,
    first: u64,
    per_cluster: u32,
    fat_at: u64,
    data_at: u64,
    root: u32,
    clusters: u32,
    label: [11]u8,

    /// The volume in the partition's blocks `first` to `last`.
    pub fn open(d: block.Disk, first: u64, last: u64) Error!Volume {
        var raw: [4096]u8 align(8) = undefined;
        if (d.block_bytes > raw.len) return error.NotFat32;
        const b = raw[0..d.block_bytes];
        if (last < first) return error.NotFat32;
        try d.read(first, b);
        if (b[510] != 0x55 or b[511] != 0xaa or rd16(b, 11) != d.block_bytes) return error.NotFat32;
        if (!std.mem.eql(u8, b[82..87], "FAT32")) return error.NotFat32;
        const per = b[13];
        const reserved = rd16(b, 14);
        const fats = b[16];
        const total = rd32(b, 32);
        const fat_blocks = rd32(b, 36);
        if (per == 0 or !std.math.isPowerOfTwo(per) or reserved == 0 or fats == 0 or fat_blocks == 0) return error.NotFat32;
        const data = @as(u64, reserved) + @as(u64, fats) * fat_blocks;
        if (total > last - first + 1 or data >= total) return error.NotFat32;
        const clusters: u64 = (total - data) / per;
        if (clusters + 2 > @as(u64, fat_blocks) * d.block_bytes / 4 or clusters > 0x0ffffff5) return error.NotFat32;
        return .{
            .disk = d,
            .first = first,
            .per_cluster = per,
            .fat_at = first + reserved,
            .data_at = first + data,
            .root = rd32(b, 44),
            .clusters = @intCast(clusters),
            .label = b[71..82].*,
        };
    }

    /// The file (or folder) at `path`, each part as FAT stores it: eight
    /// and three characters, padded with spaces.
    pub fn find(v: *const Volume, path: []const [11]u8, folder: bool) Error!?File {
        var dir = v.root;
        for (path, 0..) |*name, i| {
            const e = try v.entry(dir, name, folder or i + 1 < path.len) orelse return null;
            if (i + 1 == path.len) return e;
            dir = e.cluster;
        }
        return null;
    }

    fn entry(v: *const Volume, dir: u32, name: *const [11]u8, folder: bool) Error!?File {
        var raw: [4096]u8 align(8) = undefined;
        const b = raw[0..v.disk.block_bytes];
        var cl = dir;
        for (0..MAX_CLUSTERS) |_| {
            if (cl < 2 or cl - 2 >= v.clusters) return null;
            for (0..v.per_cluster) |s| {
                try v.disk.read(v.data_at + @as(u64, cl - 2) * v.per_cluster + s, b);
                var at: usize = 0;
                while (at < b.len) : (at += 32) {
                    const e = b[at..][0..32];
                    if (e[0] == 0) return null;
                    // (deleted, a long name, the volume's label)
                    if (e[0] == 0xe5 or e[11] & 0x08 != 0) continue;
                    if ((e[11] & 0x10 != 0) != folder) continue;
                    if (!std.mem.eql(u8, e[0..11], name)) continue;
                    return .{
                        .cluster = (@as(u32, rd16(e, 20)) << 16) | rd16(e, 26),
                        .size = rd32(e, 28),
                        .modified = (@as(u32, rd16(e, 24)) << 16) | rd16(e, 22),
                    };
                }
            }
            cl = try v.nextOf(cl, b);
        }
        return null;
    }

    /// The FAT's entry for `cl`, read into `b`.
    fn nextOf(v: *const Volume, cl: u32, b: []u8) Error!u32 {
        const off = @as(u64, cl) * 4;
        try v.disk.read(v.fat_at + off / b.len, b);
        return rd32(b, @intCast(off % b.len)) & 0x0fffffff;
    }
};

/// Where a file's blocks are, counted from the volume's first: one entry
/// of `out` for each block its size needs. Null when it does not fit `out`
/// or its chain is not whole.
pub fn blocksOf(v: *const Volume, f: File, out: []u32) Error!?usize {
    var raw: [4096]u8 align(8) = undefined;
    const b = raw[0..v.disk.block_bytes];
    const need = (@as(usize, f.size) + b.len - 1) / b.len;
    if (need > out.len) return null;
    var cl = f.cluster;
    var n: usize = 0;
    while (n < need) {
        if (cl < 2 or cl - 2 >= v.clusters) return null;
        for (0..v.per_cluster) |s| {
            if (n == need) break;
            out[n] = @intCast(v.data_at - v.first + @as(u64, cl - 2) * v.per_cluster + s);
            n += 1;
        }
        if (n < need) cl = try v.nextOf(cl, b);
    }
    return n;
}

/// No file has the last `n` blocks of the partition that ends at `last`
/// (blocks past the last cluster are nobody's).
pub fn tailFree(v: *const Volume, last: u64, n: u64) Error!bool {
    var raw: [4096]u8 align(8) = undefined;
    const b = raw[0..v.disk.block_bytes];
    const from = last + 1 - n;
    if (from < v.data_at) return false;
    var cl: u64 = (from - v.data_at) / v.per_cluster + 2;
    while (cl < @as(u64, v.clusters) + 2) : (cl += 1) {
        if (try v.nextOf(@intCast(cl), b) != 0) return false;
    }
    return true;
}

/// A FAT date and time as seconds from 1980 (to compare with another: no
/// time zone in it), or null when it is not a date.
pub fn seconds(modified: u32) ?i64 {
    const date = modified >> 16;
    const time = modified & 0xffff;
    return civil(1980 + (date >> 9), (date >> 5) & 15, date & 31, time >> 11, (time >> 5) & 63, (time & 31) * 2);
}

/// The same for a clock's fields.
pub fn civil(year: u32, month: u32, day: u32, hour: u32, minute: u32, second: u32) ?i64 {
    if (year < 1980 or year > 2107 or month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    // Days before each month, then the leap days since 1980 (every fourth
    // year up to 2107 but 2100).
    const before = [12]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    const y = year - 1980;
    var days: i64 = @as(i64, y) * 365 + (y + 3) / 4 + before[month - 1] + day - 1;
    if (year > 2100) days -= 1;
    if (month > 2 and year % 4 == 0 and year != 2100) days += 1;
    return ((days * 24 + hour) * 60 + minute) * 60 + second;
}

fn rd16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn rd32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}
