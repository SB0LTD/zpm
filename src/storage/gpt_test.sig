//! gpt.sig and fat_lookup.sig against bytes other programs wrote: a table
//! made by sgdisk 1.0.10 (GPT fdisk) and a volume laid out as Microsoft's
//! FAT32 specification says.

const std = @import("std");
const block = @import("block.sig");
const gpt = @import("gpt.sig");
const lookup = @import("fat_lookup.sig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A disk whose blocks are zeros but for a few.
const Sparse = struct {
    block_bytes: u32 = 512,
    blocks: u64 = 131072,
    at: [96]u64 = undefined,
    data: [96][4096]u8 = undefined,
    n: usize = 0,
    writes: u32 = 0,

    fn slot(s: *Sparse, lba: u64, make: bool) ?*[4096]u8 {
        for (s.at[0..s.n], 0..) |x, i| {
            if (x == lba) return &s.data[i];
        }
        if (!make) return null;
        s.at[s.n] = lba;
        s.data[s.n] = @splat(0);
        s.n += 1;
        return &s.data[s.n - 1];
    }
    fn read(ctx: *anyopaque, lba: u64, out: []u8) block.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ctx));
        for (0..out.len / s.block_bytes) |i| {
            const o = out[i * s.block_bytes ..][0..s.block_bytes];
            if (s.slot(lba + i, false)) |d| @memcpy(o, d[0..s.block_bytes]) else @memset(o, 0);
        }
    }
    fn write(ctx: *anyopaque, lba: u64, data: []const u8) block.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ctx));
        s.writes += 1;
        for (0..data.len / s.block_bytes) |i| @memcpy(s.slot(lba + i, true).?[0..s.block_bytes], data[i * s.block_bytes ..][0..s.block_bytes]);
    }
    fn flush(_: *anyopaque) block.Error!void {}
    fn disk(s: *Sparse) block.Disk {
        return .{ .ctx = s, .vtable = &.{ .read = read, .write = write, .flush = flush }, .blocks = s.blocks, .block_bytes = s.block_bytes, .max_bytes = 8192 };
    }
    fn put(s: *Sparse, lba: u64, comptime hex: []const u8) void {
        _ = std.fmt.hexToBytes(s.slot(lba, true).?, hex) catch unreachable;
    }
};

// sgdisk -o -U 11223344-5566-4788-99AA-BBCCDDEEFF00
//   -n 1:2048:67583 -t 1:EF00 -u 1:49584C47-1111-4222-8333-444455556666 -c 1:Galaxy
//   -n 2:67584:131038 -t 2:4A3C7D1E-6B2F-4E55-9A47-47414C415859
//   -u 2:01020304-0506-4708-890A-0B0C0D0E0F10 -c 2:"Galaxy data"   (64 MiB)
const PRIMARY = "4546492050415254000001005c000000d448d26c000000000100000000000000ffff0100000000002200000000000000deff010000000000443322116655884799aabbccddeeff00020000000000000080000000800000001c3cf0f6";
const BACKUP = "4546492050415254000001005c0000001184dee200000000ffff01000000000001000000000000002200000000000000deff010000000000443322116655884799aabbccddeeff00dfff01000000000080000000800000001c3cf0f6";
const ENTRY1 = "28732ac11ff8d211ba4b00a0c93ec93b474c58491111224283334444555566660008000000000000ff070100000000000000000000000000470061006c00610078007900";
const ENTRY2 = "1e7d3c4a2f6b554e9a4747414c4158590403020106050847890a0b0c0d0e0f100008010000000000deff0100000000000000000000000000470061006c00610078007900200064006100740061";

fn sgdisk(s: *Sparse) void {
    s.* = .{};
    s.put(1, PRIMARY);
    s.put(131071, BACKUP);
    for ([_]u64{ 2, 131039 }) |lba| {
        s.put(lba, ENTRY1);
        _ = std.fmt.hexToBytes(s.slot(lba, true).?[128..], ENTRY2) catch unreachable;
    }
}

var a: Sparse = undefined;
var b: Sparse = undefined;
var t: gpt.Table = .{};
var u: gpt.Table = .{};

test "sgdisk's table reads, and the same table written here is the same bytes" {
    sgdisk(&a);
    try gpt.read(a.disk(), .primary, &t);
    try gpt.read(a.disk(), .backup, &u);
    try expect(gpt.same(&t, &u));
    try expectEqual(@as(u32, 2), t.used());
    try expectEqual(@as(u64, 2048), t.get(0).?.first);
    try expectEqual(@as(u64, 131038), t.get(1).?.last);
    try expect(std.mem.eql(u8, &t.get(0).?.type, &gpt.ESP_TYPE));

    var made: gpt.Table = .{};
    made.disk_guid = t.disk_guid;
    made.set(0, t.get(0).?, "Galaxy");
    made.set(1, t.get(1).?, "Galaxy data");
    b = .{};
    try gpt.writeBackup(b.disk(), &made);
    try gpt.writePrimary(b.disk(), &made);
    for ([_]u64{ 1, 2, 3, 33, 131038, 131039, 131040, 131070, 131071 }) |lba| {
        var x: [512]u8 = undefined;
        var y: [512]u8 = undefined;
        try a.disk().read(lba, &x);
        try b.disk().read(lba, &y);
        try expect(std.mem.eql(u8, &x, &y));
    }
    // The protective MBR: one 0xEE partition from block 1, the whole disk.
    var mbr: [512]u8 = undefined;
    try b.disk().read(0, &mbr);
    try expectEqual(@as(u8, 0xee), mbr[450]);
    try expectEqual(@as(u32, 1), std.mem.readInt(u32, mbr[454..458], .little));
    try expectEqual(@as(u32, 131071), std.mem.readInt(u32, mbr[458..462], .little));
    try expectEqual(@as(u16, 0xaa55), std.mem.readInt(u16, mbr[510..512], .little));
}

test "every byte of the header and of the used entries is covered" {
    for (0..gpt.HEADER_BYTES) |i| {
        sgdisk(&a);
        a.slot(1, false).?[i] ^= 0x10;
        try expect(std.meta.isError(gpt.read(a.disk(), .primary, &t)));
        try gpt.read(a.disk(), .backup, &t);
    }
    for (0..256) |i| {
        sgdisk(&a);
        a.slot(2, false).?[i] ^= 1;
        try expectError(error.BadEntries, gpt.read(a.disk(), .primary, &t));
    }
}

/// The primary header changed at `at`, its checksum made good again.
fn bend(at: usize, value: u64, comptime bytes: usize) void {
    const h = a.slot(1, false).?;
    if (bytes == 8) std.mem.writeInt(u64, h[at..][0..8], value, .little) else std.mem.writeInt(u32, h[at..][0..4], @intCast(value), .little);
    std.mem.writeInt(u32, h[16..20], 0, .little);
    std.mem.writeInt(u32, h[16..20], std.hash.Crc32.hash(h[0..92]), .little);
}
fn bendEntry(at: usize, value: u64) void {
    const e = a.slot(2, false).?;
    std.mem.writeInt(u64, e[at..][0..8], value, .little);
    var all: [gpt.ENTRIES_BYTES]u8 = @splat(0);
    @memcpy(all[0..512], e[0..512]);
    bend(88, std.hash.Crc32.hash(&all), 4);
}

test "a table with good checksums and bad contents is refused" {
    const heads = [_]struct { usize, u64, usize }{
        .{ 24, 2, 8 }, // it says it is elsewhere
        .{ 32, 131000, 8 }, // the backup is not at the end
        .{ 40, 131039, 8 }, // no usable blocks
        .{ 48, 131071, 8 }, // usable blocks over the backup
        .{ 72, 34, 8 }, // entries in the usable range
        .{ 72, 1, 8 }, // over the header
        .{ 72, std.math.maxInt(u64), 8 },
        .{ 80, 129, 4 },
        .{ 80, 0, 4 },
        .{ 84, 256, 4 },
        .{ 12, 91, 4 },
        .{ 12, 513, 4 },
    };
    inline for (heads) |h| {
        sgdisk(&a);
        bend(h[0], h[1], h[2]);
        try expectError(error.BadHeader, gpt.read(a.disk(), .primary, &t));
    }
    const entries = [_]struct { usize, u64 }{
        .{ 32, 33 }, // starts in the table
        .{ 40, 131039 }, // ends in the backup
        .{ 40, 2047 }, // ends before it starts
        .{ 40, 67584 }, // over the next one
        .{ 128 + 32, 67583 },
    };
    for (entries) |e| {
        sgdisk(&a);
        bendEntry(e[0], e[1]);
        try expectError(error.BadEntries, gpt.read(a.disk(), .primary, &t));
    }
}

test "blocks of 4096 bytes, and disks too small or odd" {
    a = .{ .block_bytes = 4096, .blocks = 16384 };
    t.clear();
    const g = try gpt.Geometry.of(a.disk());
    // (UEFI 5.3: 16 KiB of entries is four blocks: 6 is the first usable)
    try expectEqual(@as(u64, 6), g.firstUsable());
    try expectEqual(@as(u64, 16384 - 6), g.lastUsable());
    try expectEqual(@as(u64, 256), g.alignBlocks());
    t.disk_guid = gpt.randomGuid(@splat(0x5a));
    t.set(0, .{ .type = gpt.ESP_TYPE, .unique = @splat(7), .first = 256, .last = 511 }, "x");
    try gpt.writeBackup(a.disk(), &t);
    try gpt.writePrimary(a.disk(), &t);
    try gpt.read(a.disk(), .primary, &t);
    try gpt.read(a.disk(), .backup, &u);
    try expect(gpt.same(&t, &u));
    try expectEqual(@as(u64, 256), t.get(0).?.first);

    a = .{ .block_bytes = 1024 };
    try expectError(error.BlockSize, gpt.read(a.disk(), .primary, &t));
    a = .{ .blocks = 4000 };
    try expectError(error.TooSmall, gpt.read(a.disk(), .primary, &t));
    a = .{};
    try expectError(error.NoTable, gpt.read(a.disk(), .primary, &t));
}

test "a random GUID says it is one" {
    const g = gpt.randomGuid(@splat(0xff));
    // (in disk order the version is in byte 7, the variant in byte 8)
    try expectEqual(@as(u8, 0x4f), g[7]);
    try expectEqual(@as(u8, 0xbf), g[8]);
}

// ── A file on a FAT32 volume ────────────────────────────────────────────────

fn w(d: []u8, at: usize, comptime T: type, v: T) void {
    std.mem.writeInt(T, d[at..][0..@sizeOf(T)], v, .little);
}

/// A volume at block 2048: 2 blocks a cluster, 32 reserved, two tables of
/// 600 blocks; the root's folder GALAXY in its second cluster.
fn volume(s: *Sparse) void {
    s.* = .{ .blocks = 400000 };
    const h = s.slot(2048, true).?;
    w(h, 11, u16, 512);
    h[13] = 2;
    w(h, 14, u16, 32);
    h[16] = 2;
    w(h, 32, u32, 150000);
    w(h, 36, u32, 600);
    w(h, 44, u32, 2);
    @memcpy(h[71..82], "GALAXY     ");
    @memcpy(h[82..90], "FAT32   ");
    w(h, 510, u16, 0xaa55);
    const fat = 2048 + 32;
    const data = fat + 1200;
    const f = s.slot(fat, true).?;
    w(f, 8, u32, 9); // the root goes on in cluster 9
    w(f, 36, u32, 0x0fffffff);
    w(f, 12, u32, 0x0fffffff);
    // The root's first cluster is full of other names; the label comes first.
    for (0..2) |k| {
        const r = s.slot(data + k, true).?;
        for (0..16) |i| {
            @memcpy(r[i * 32 ..][0..11], "OTHER   TXT");
            r[i * 32 + 11] = 0x20;
        }
    }
    const first = s.slot(data, true).?;
    @memcpy(first[0..11], "GALAXY     ");
    first[11] = 0x08;
    const r = s.slot(data + 14, true).?; // cluster 9
    @memcpy(r[0..11], "GALAXY     ");
    r[11] = 0x10;
    w(r, 26, u16, 3);
    const g = s.slot(data + 2, true).?; // cluster 3: the folder
    @memcpy(g[0..11], "LOGS       ");
    g[11] = 0x10;
    w(g, 26, u16, 4);
    const l = s.slot(data + 4, true).?; // cluster 4
    @memcpy(l[0..11], "BOOT    TXT");
    l[0] = 0xe5; // (deleted)
    l[11] = 0x20;
    @memcpy(l[32..43], "BOOT    TXT");
    l[43] = 0x20;
    // 2026-12-25 13:47:58
    w(l, 32 + 24, u16, ((2026 - 1980) << 9) | (12 << 5) | 25);
    w(l, 32 + 22, u16, (13 << 11) | (47 << 5) | 29);
    w(l, 32 + 26, u16, 77);
    w(l, 32 + 28, u32, 1234);
}

const BOOT_TXT = [_][11]u8{ "GALAXY     ".*, "LOGS       ".*, "BOOT    TXT".* };

test "a file's time on a FAT32 volume" {
    volume(&a);
    const v = try lookup.Volume.open(a.disk(), 2048, 2048 + 150000 - 1);
    try expect(std.mem.eql(u8, &v.label, "GALAXY     "));
    const f = (try v.find(&BOOT_TXT, false)).?;
    try expectEqual(@as(u32, 1234), f.size);
    try expectEqual(@as(u32, 77), f.cluster);
    // (date -u -d '2026-12-25 13:47:58' +%s, less 1980-01-01's 315532800)
    try expectEqual(@as(?i64, 1798206478 - 315532800), lookup.seconds(f.modified));
    try expectEqual(@as(?lookup.File, null), try v.find(&.{ "GALAXY     ".*, "NONE       ".* }, false));
    // A chain that never ends ends here.
    w(a.slot(2048 + 32, false).?, 36, u32, 2);
    try expectEqual(@as(?lookup.File, null), try v.find(&.{"NONE       ".*}, false));
    // A volume larger than its partition is not opened.
    try expectError(error.NotFat32, lookup.Volume.open(a.disk(), 2048, 2048 + 149998));
    a.slot(2048, false).?[510] = 0;
    try expectError(error.NotFat32, lookup.Volume.open(a.disk(), 2048, 400000 - 1));
}

test "times against the calendar" {
    const epoch = 315532800;
    // date -u -d ... +%s
    const cases = [_]struct { [6]u32, i64 }{
        .{ .{ 1980, 1, 1, 0, 0, 0 }, 315532800 },
        .{ .{ 1980, 3, 1, 0, 0, 0 }, 320716800 },
        .{ .{ 2024, 2, 29, 23, 59, 58 }, 1709251198 },
        .{ .{ 2025, 1, 1, 0, 0, 0 }, 1735689600 },
        .{ .{ 2100, 2, 28, 0, 0, 0 }, 4107456000 },
        .{ .{ 2100, 3, 1, 0, 0, 0 }, 4107542400 },
        .{ .{ 2101, 1, 1, 0, 0, 0 }, 4133980800 },
    };
    for (cases) |c| try expectEqual(@as(?i64, c[1] - epoch), lookup.civil(c[0][0], c[0][1], c[0][2], c[0][3], c[0][4], c[0][5]));
    try expectEqual(@as(?i64, null), lookup.seconds(0));
}
