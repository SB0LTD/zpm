//! What is on a drive, for a person about to erase it: read from its
//! partition table, or its first blocks when it has none. Only reads, and
//! only says what the table says: nothing on the partitions is opened.

const std = @import("std");
const block = @import("block.sig");
const gpt = @import("gpt.sig");

pub const Contents = packed struct {
    /// An installed Windows (its reserved or recovery partition, and a boot
    /// partition), or an old one (an active NTFS partition).
    windows: bool = false,
    linux: bool = false,
    macos: bool = false,
    galaxy: bool = false,
    /// A partition of files that Windows, macOS and Linux all read.
    files: bool = false,
    /// Something is there, and nothing above says what.
    unknown: bool = false,

    /// "Windows and Linux are on it".
    pub fn text(c: Contents, out: []u8) []const u8 {
        const names = [_]struct { bool, []const u8 }{ .{ c.galaxy, "Galaxy" }, .{ c.windows, "Windows" }, .{ c.linux, "Linux" }, .{ c.macos, "macOS" } };
        var n: usize = 0;
        for (names) |x| n += @intFromBool(x[0]);
        if (n == 0) return if (c.files) "Files are on it" else if (c.unknown) "Something unknown is on it" else "It is empty";
        var at: usize = 0;
        var i: usize = 0;
        for (names) |x| if (x[0]) {
            for ([_][]const u8{ if (i == 0) "" else if (i + 1 == n) " and " else ", ", x[1] }) |s| {
                if (at + s.len > out.len) return out[0..at];
                @memcpy(out[at..][0..s.len], s);
                at += s.len;
            }
            i += 1;
        };
        const end = if (n == 1) " is on it" else " are on it";
        if (at + end.len > out.len) return out[0..at];
        @memcpy(out[at..][0..end.len], end);
        return out[0 .. at + end.len];
    }
};

/// A partition type as sgdisk and the specification write it, in the
/// table's byte order (the first three groups little endian).
fn guid(comptime s: *const [36]u8) [16]u8 {
    @setEvalBranchQuota(4000);
    var hex: [32]u8 = undefined;
    var n: usize = 0;
    for (s) |c| if (c != '-') {
        hex[n] = c;
        n += 1;
    };
    var b: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&b, &hex) catch unreachable;
    std.mem.reverse(u8, b[0..4]);
    std.mem.reverse(u8, b[4..6]);
    std.mem.reverse(u8, b[6..8]);
    return b;
}

const WINDOWS = [_][16]u8{
    guid("E3C9E316-0B5C-4DB8-817D-F92DF00215AE"), // Microsoft reserved
    guid("DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"), // Windows recovery
    guid("AF9B60A0-1431-4F62-BC68-3311714A69AD"), // dynamic disk
    guid("5808C8AA-7E8F-42E0-85D2-E1E90434CFB3"),
    guid("E75CAF8F-F680-4CEE-AFA3-B001E56EFC2D"), // Storage Spaces
};
const FILES = guid("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"); // basic data
const LINUX = [_][16]u8{
    guid("0FC63DAF-8483-4772-8E79-3D69D8477DE4"), // file system
    guid("0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"), // swap
    guid("E6D6D379-F507-44C2-A23C-238F2A3DF928"), // LVM
    guid("A19D880F-05FC-4D3B-A006-743F0F84911E"), // RAID
    guid("CA7D7CCB-63ED-4C53-861C-1742536059CC"), // LUKS
    guid("4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709"), // root, x86-64
    guid("933AC7E1-2EB4-4F13-B844-0E14E2AEF915"), // home
    guid("BC13C2FF-59E6-4262-A352-B275FD6F7172"), // boot
};
const MACOS = [_][16]u8{
    guid("7C3457EF-0000-11AA-AA11-00306543ECAC"), // APFS
    guid("48465300-0000-11AA-AA11-00306543ECAC"), // HFS+
    guid("426F6F74-0000-11AA-AA11-00306543ECAC"), // boot
    guid("53746F72-6167-11AA-AA11-00306543ECAC"), // Core Storage
};

fn among(t: [16]u8, list: []const [16]u8) bool {
    for (list) |x| if (std.mem.eql(u8, &x, &t)) return true;
    return false;
}

/// Read what drive `d` holds. `galaxy`: the type of Galaxy's data partition.
/// `t` is room for the table.
pub fn of(d: block.Disk, galaxy: *const [16]u8, t: *gpt.Table) block.Error!Contents {
    for ([_]gpt.Which{ .primary, .backup }) |which| {
        if (gpt.read(d, which, t)) return fromTable(t, galaxy) else |e| switch (e) {
            error.Timeout, error.Device, error.Range, error.ReadOnly => |x| return x,
            else => {},
        }
    }
    var b: [gpt.MAX_BLOCK]u8 align(8) = undefined;
    const s = b[0..d.block_bytes];
    try d.read(0, s);
    if (s[510] == 0x55 and s[511] == 0xaa) if (fromMbr(s[446..510])) |c| return c;
    // No table: empty only when the blocks file systems and volumes keep
    // their marks in are (the farthest of them, ZFS's, within 256 KiB).
    const n = @min(d.blocks, (256 << 10) / d.block_bytes);
    for (0..@intCast(n)) |i| {
        try d.read(i, s);
        if (!std.mem.allEqual(u8, s, 0)) return .{ .unknown = true };
    }
    return .{};
}

fn fromTable(t: *const gpt.Table, galaxy: *const [16]u8) Contents {
    var c: Contents = .{};
    var esp = false;
    var other = false;
    for (0..t.count) |i| {
        const e = t.get(i) orelse continue;
        if (std.mem.eql(u8, &e.type, galaxy)) c.galaxy = true //
        else if (std.mem.eql(u8, &e.type, &gpt.ESP_TYPE)) esp = true //
        else if (among(e.type, &WINDOWS)) c.windows = true //
        else if (among(e.type, &LINUX)) c.linux = true //
        else if (among(e.type, &MACOS)) c.macos = true //
        else if (std.mem.eql(u8, &e.type, &FILES)) c.files = true //
        else other = true;
    }
    // (Windows puts its reserved partition on every drive it prepares: with
    // no boot partition beside it, only files)
    if (c.windows and !esp) {
        c.windows = false;
        c.files = true;
    }
    c.unknown = other or (esp and !c.galaxy and !c.windows and !c.linux and !c.macos);
    return c;
}

/// The four entries of a table from before GPT; null when they are not one
/// (a file system's own first block ends in the same two bytes).
fn fromMbr(p: *const [64]u8) ?Contents {
    var c: Contents = .{};
    var any = false;
    for (0..4) |i| {
        const e = p[i * 16 ..][0..16];
        if (e[0] & 0x7f != 0) return null;
        if (e[4] == 0) continue;
        any = true;
        switch (e[4]) {
            0x07 => if (e[0] == 0x80) {
                c.windows = true;
            } else {
                c.files = true;
            },
            0x27, 0x42 => c.windows = true,
            0x82, 0x83, 0x85, 0x88, 0x8e, 0xfd => c.linux = true,
            0xa8, 0xab, 0xaf => c.macos = true,
            0x01, 0x04, 0x06, 0x0b, 0x0c, 0x0e => c.files = true,
            else => c.unknown = true, // (0xee: a GPT that cannot be read)
        }
    }
    return if (any) c else null;
}

test {
    _ = @import("contents_test.sig");
}
