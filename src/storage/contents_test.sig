//! contents.sig against tables made by sgdisk's and sfdisk's own type codes.

const std = @import("std");
const block = @import("block.sig");
const gpt = @import("gpt.sig");
const contents = @import("contents.sig");
const expectEqualStrings = std.testing.expectEqualStrings;

const GALAXY = [16]u8{ 0x1e, 0x7d, 0x3c, 0x4a, 0x2f, 0x6b, 0x55, 0x4e, 0x9a, 0x47, 0x47, 0x41, 0x4c, 0x41, 0x58, 0x59 };
var mem: [4 << 20]u8 = undefined;
var bytes: u32 = 512;
var writes: u32 = 0;
var dead = false;
var table: gpt.Table = .{};

fn read(_: *anyopaque, lba: u64, out: []u8) block.Error!void {
    if (dead) return error.Timeout;
    @memcpy(out, mem[@intCast(lba * bytes)..][0..out.len]);
}
fn write(_: *anyopaque, lba: u64, data: []const u8) block.Error!void {
    writes += 1;
    @memcpy(mem[@intCast(lba * bytes)..][0..data.len], data);
}
fn flush(_: *anyopaque) block.Error!void {}
fn disk() block.Disk {
    return .{ .ctx = &mem, .vtable = &.{ .read = read, .write = write, .flush = flush }, .blocks = mem.len / bytes, .block_bytes = bytes, .max_bytes = 65536 };
}
fn says(want: []const u8) !void {
    writes = 0;
    var b: [64]u8 = undefined;
    try expectEqualStrings(want, (try contents.of(disk(), &GALAXY, &table)).text(&b));
    try std.testing.expectEqual(@as(u32, 0), writes);
}

// The types' bytes on the medium, as `sgdisk -t N:CODE` writes them.
const ESP = "28732ac11ff8d211ba4b00a0c93ec93b"; // EF00
const MSR = "16e3c9e35c0bb84d817df92df00215ae"; // 0C01
const DATA = "a2a0d0ebe5b9334487c068b6b72699c7"; // 0700
const RECOVERY = "a4bb94ded106404da16abfd50179d6ac"; // 2700
const EXT = "af3dc60f838472478e793d69d8477de4"; // 8300
const SWAP = "6dfd5706aba4c44384e50933c84b4f4f"; // 8200
const APFS = "ef57347c0000aa11aa1100306543ecac"; // AF0A
const BSD = "b47c6e51cf6ed6118ff800022d09712b"; // A503

fn make(types: []const []const u8) !void {
    @memset(&mem, 0);
    const d = disk();
    const g = try gpt.Geometry.of(d);
    var t: gpt.Table = .{ .disk_guid = @splat(9), .first_usable = g.firstUsable(), .last_usable = g.lastUsable() };
    for (types, 0..) |h, i| {
        var ty: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&ty, h);
        t.set(i, .{ .type = ty, .unique = @splat(@intCast(i + 1)), .first = g.firstUsable() + i * 8, .last = g.firstUsable() + i * 8 + 7 }, "x");
    }
    try gpt.writeBackup(d, &t);
    try gpt.writePrimary(d, &t);
}

test "what is on a drive with a GPT, with both block sizes" {
    for ([_]u32{ 512, 4096 }) |b| {
        bytes = b;
        try make(&.{ ESP, MSR, DATA, RECOVERY });
        try says("Windows is on it");
        try make(&.{ ESP, MSR, DATA, EXT, SWAP });
        try says("Windows and Linux are on it");
        try make(&.{ ESP, EXT });
        try says("Linux is on it");
        try make(&.{ ESP, APFS });
        try says("macOS is on it");
        try make(&.{ ESP, MSR, EXT, APFS });
        try says("Windows, Linux and macOS are on it");
        try make(&.{ ESP, "1e7d3c4a2f6b554e9a4747414c415859" });
        try says("Galaxy is on it");
        // A drive Windows only keeps files on.
        try make(&.{ MSR, DATA });
        try says("Files are on it");
        try make(&.{DATA});
        try says("Files are on it");
        try make(&.{BSD});
        try says("Something unknown is on it");
        // (a boot partition alone says nothing about what it starts)
        try make(&.{ESP});
        try says("Something unknown is on it");
        try make(&.{});
        try says("It is empty");
    }
    bytes = 512;
    // The first table gone: the backup tells.
    try make(&.{ ESP, EXT });
    @memset(mem[512..1024], 0);
    try says("Linux is on it");
    // Both gone, the protective entry still there: not "empty".
    @memset(mem[mem.len - 512 ..], 0);
    try says("Something unknown is on it");
}

fn mbr(entries: []const [2]u8) void {
    @memset(&mem, 0);
    for (entries, 0..) |e, i| {
        mem[446 + i * 16] = e[0];
        mem[446 + i * 16 + 4] = e[1];
    }
    mem[510] = 0x55;
    mem[511] = 0xaa;
}

test "what is on a drive with an old table, or none" {
    bytes = 512;
    mbr(&.{ .{ 0x80, 0x07 }, .{ 0, 0x07 } });
    try says("Windows is on it");
    mbr(&.{ .{ 0x80, 0x83 }, .{ 0, 0x82 } });
    try says("Linux is on it");
    mbr(&.{.{ 0, 0x0c }});
    try says("Files are on it");
    mbr(&.{.{ 0, 0xa5 }});
    try says("Something unknown is on it");
    // Nothing at all.
    @memset(&mem, 0);
    try says("It is empty");
    // ext4 on the whole drive: its mark is 1080 bytes in, after zeros.
    mem[1080] = 0x53;
    mem[1081] = 0xef;
    try says("Something unknown is on it");
    // btrfs: 64 KiB and 64 bytes in.
    @memset(&mem, 0);
    @memcpy(mem[65536 + 64 ..][0..8], "_BHRfS_M");
    try says("Something unknown is on it");
    // NTFS on the whole drive: its first block ends as a table does.
    mbr(&.{.{ 0x33, 0x41 }});
    @memcpy(mem[3..7], "NTFS");
    try says("Something unknown is on it");
    dead = true;
    defer dead = false;
    try std.testing.expectError(error.Timeout, contents.of(disk(), &GALAXY, &table));
}
