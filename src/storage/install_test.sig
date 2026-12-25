//! install.sig on a drive in memory that can lose its power after any
//! write, keep only some of what was in its cache, answer with errors,
//! drop or bend writes, and notices every write outside what is allowed.

const std = @import("std");
const block = @import("block.sig");
const gpt = @import("gpt.sig");
const install = @import("install.sig");
const Ed25519 = std.crypto.sign.Ed25519;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const MIB = 1 << 20;
/// A small image and drive (the shipped sizes are checked below).
const SHAPE = install.Shape{ .image_bytes = 1 * MIB, .min_drive_bytes = 5 * MIB };
const DRIVE = 6 * MIB;
const BLOCKS = DRIVE / 512;
const DATA_TYPE = [16]u8{ 0x1e, 0x7d, 0x3c, 0x4a, 0x2f, 0x6b, 0x55, 0x4e, 0x9a, 0x47, 0x47, 0x41, 0x4c, 0x41, 0x58, 0x59 };
const LABEL = "GALAXY     ".*;

const Drive = struct {
    /// What reads see, and what is on the medium: a write reaches the medium
    /// at the next flush, or by chance if the power goes first.
    seen: [DRIVE]u8 = undefined,
    medium: [DRIVE]u8 = undefined,
    dirty: [BLOCKS]bool = undefined,
    writes: u32 = 0,
    flushes: u32 = 0,
    /// The power goes at this write (and nothing answers from then on).
    cut_at: ?u32 = null,
    dark: bool = false,
    /// This write, read or flush fails, with this error.
    write_error: ?struct { u32, block.Error } = null,
    read_error: ?struct { u32, block.Error } = null,
    flush_error: ?u32 = null,
    reads: u32 = 0,
    /// This write is said to be done and is not; or one bit of it is wrong.
    lose_at: ?u32 = null,
    bend_at: ?u32 = null,
    /// This byte of the drive never keeps what is written.
    bad_byte: ?usize = null,
    /// Blocks that may be written (a repair's test).
    allowed: [2]u64 = .{ 0, BLOCKS - 1 },
    outside: u32 = 0,

    fn fill(d: *Drive, seed: u64) void {
        var r = std.Random.DefaultPrng.init(seed);
        r.random().bytes(&d.seen);
        d.settle();
    }
    fn settle(d: *Drive) void {
        @memcpy(&d.medium, &d.seen);
        d.dirty = @splat(false);
        d.writes = 0;
        d.reads = 0;
        d.flushes = 0;
        d.cut_at = null;
        d.dark = false;
        d.write_error = null;
        d.read_error = null;
        d.flush_error = null;
        d.lose_at = null;
        d.bend_at = null;
        d.bad_byte = null;
        d.allowed = .{ 0, BLOCKS - 1 };
        d.outside = 0;
    }
    /// The power comes back: of what was not flushed, some was kept.
    fn powerUp(d: *Drive, seed: u64) void {
        var r = std.Random.DefaultPrng.init(seed);
        for (&d.dirty, 0..) |*x, i| {
            if (x.* and r.random().boolean()) d.medium[i * 512 ..][0..512].* = d.seen[i * 512 ..][0..512].*;
            x.* = false;
        }
        @memcpy(&d.seen, &d.medium);
        d.dark = false;
        d.cut_at = null;
    }

    fn self(ctx: *anyopaque) *Drive {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, lba: u64, out: []u8) block.Error!void {
        const d = self(ctx);
        if (d.dark) return error.Timeout;
        d.reads += 1;
        if (d.read_error) |e| if (e[0] == d.reads) return e[1];
        @memcpy(out, d.seen[@intCast(lba * 512)..][0..out.len]);
    }
    fn write(ctx: *anyopaque, lba: u64, data: []const u8) block.Error!void {
        const d = self(ctx);
        if (d.dark) return error.Timeout;
        d.writes += 1;
        if (d.write_error) |e| if (e[0] == d.writes) return e[1];
        const n = data.len / 512;
        if (lba < d.allowed[0] or lba + n - 1 > d.allowed[1]) d.outside += 1;
        if (d.lose_at != d.writes) {
            @memcpy(d.seen[@intCast(lba * 512)..][0..data.len], data);
            if (d.bad_byte) |x| {
                if (x >= lba * 512 and x < lba * 512 + data.len) d.seen[x] ^= 1;
            }
            if (d.bend_at == d.writes) d.seen[@intCast(lba * 512 + data.len / 2)] ^= 4;
        }
        for (0..n) |i| d.dirty[@intCast(lba + i)] = true;
        if (d.cut_at == d.writes) {
            d.dark = true;
            return error.Timeout;
        }
    }
    fn flush(ctx: *anyopaque) block.Error!void {
        const d = self(ctx);
        if (d.dark) return error.Timeout;
        d.flushes += 1;
        if (d.flush_error == d.flushes) return error.Device;
        for (&d.dirty, 0..) |*x, i| {
            if (x.*) d.medium[i * 512 ..][0..512].* = d.seen[i * 512 ..][0..512].*;
            x.* = false;
        }
    }
    fn disk(d: *Drive) block.Disk {
        return .{ .ctx = d, .vtable = &.{ .read = read, .write = write, .flush = flush }, .blocks = BLOCKS, .block_bytes = 512, .max_bytes = 64 << 10 };
    }
};

const Stick = struct {
    data: [SHAPE.image_bytes]u8 = undefined,
    gone: bool = false,
    /// From this read on, one byte is another.
    turn_at: ?u32 = null,
    reads: u32 = 0,

    fn readAt(ctx: *anyopaque, at: u64, out: []u8) bool {
        const s: *Stick = @ptrCast(@alignCast(ctx));
        s.reads += 1;
        if (s.gone) return false;
        @memcpy(out, s.data[@intCast(at)..][0..out.len]);
        if (s.turn_at) |n| {
            if (s.reads >= n) out[out.len - 1] ^= 1;
        }
        return true;
    }
    fn source(s: *Stick) install.Source {
        return .{ .ctx = s, .bytes = s.data.len, .readAt = readAt };
    }
};

var drive: Drive = .{};
var stick: Stick = .{};
var job: install.Job = undefined;
var buffer: [64 << 10]u8 align(4096) = undefined;
var spare: [2]gpt.Table = .{ .{}, .{} };

fn keys(n: u8) Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@as([32]u8, @splat(n))) catch unreachable;
}

/// A new image, and its signature.
fn image(seed: u64) [64]u8 {
    stick.gone = false;
    stick.turn_at = null;
    stick.reads = 0;
    var r = std.Random.DefaultPrng.init(seed);
    r.random().bytes(&stick.data);
    const b = stick.data[0..512];
    std.mem.writeInt(u16, b[11..13], 512, .little);
    std.mem.writeInt(u32, b[32..36], SHAPE.image_bytes / 512, .little);
    b[71..82].* = LABEL;
    b[82..90].* = "FAT32   ".*;
    b[510..512].* = .{ 0x55, 0xaa };
    return sign();
}
fn sign() [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&stick.data, &digest, .{});
    return (keys(1).sign(&digest, null) catch unreachable).toBytes();
}

fn config(kind: install.Kind, signature: [64]u8) install.Config {
    var random: [48]u8 = undefined;
    for (&random, 0..) |*x, i| x.* = @intCast(i * 5 + 1);
    return .{
        .kind = kind,
        .source = stick.source(),
        .signature = signature,
        .public_key = keys(1).public_key.toBytes(),
        .data_type = DATA_TYPE,
        .label = LABEL,
        .random = random,
        .shape = SHAPE,
    };
}

fn run(kind: install.Kind, signature: [64]u8) install.Phase {
    job.start(drive.disk(), config(kind, signature), &buffer);
    var last: u8 = 0;
    var n: u32 = 0;
    while (!job.over()) : (n += 1) {
        std.debug.assert(n < 10000);
        job.step();
        if (!job.over() or job.phase == .done) {
            std.debug.assert(job.percent() >= last and job.percent() <= 100);
            last = job.percent();
        }
    }
    return job.phase;
}

/// Firmware or Galaxy would take this drive for an installed one.
fn looksInstalled() bool {
    const d = drive.disk();
    gpt.read(d, .primary, &spare[0]) catch {
        // (firmware puts a lost primary table back from the backup)
        gpt.read(d, .backup, &spare[0]) catch return false;
    };
    const esp = spare[0].get(0) orelse return false;
    if (esp.first >= BLOCKS) return false;
    const b = drive.medium[@intCast(esp.first * 512)..][0..512];
    return b[510] == 0x55 and b[511] == 0xaa;
}
fn bootPart() []const u8 {
    return drive.medium[install.ESP_FIRST * 512 ..][0..SHAPE.image_bytes];
}
fn dataPart() []const u8 {
    return drive.medium[SHAPE.dataFirst() * 512 ..];
}

test "the pilot build of 2026-12-15: its signature is over its image's digest" {
    // GALAXY/INSTALL.SIG of that stick, the SHA-256 of its INSTALL.IMG and
    // the public key in its signed loader.
    var key: [32]u8 = undefined;
    var digest: [32]u8 = undefined;
    var sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&key, "0bd85692e8ec459a73b3f8cb6592859aa7d87e2d77204e6ade711d1135c1c1d0");
    _ = try std.fmt.hexToBytes(&digest, "4f58c938f8d8efc69fcb77a35aa49e879517e7e90133d4c726dadceeaac7c4f0");
    _ = try std.fmt.hexToBytes(&sig, "f7fe12fd6eccd7e14bacd2d8265c3750b2f068300c75e46c5c81cc9e259284b879662192d0b684e2c41e56b93a759fbc00ff7185436b0f06a2ebf418e6bf8a05");
    try expect(install.signed(digest, sig, key));
    digest[31] ^= 1;
    try expect(!install.signed(digest, sig, key));
    // Its layout, from that kernel: 320 MiB from block 0x800, then data.
    const s = install.Shape{};
    try expectEqual(@as(u64, 0x14000000), s.image_bytes);
    try expectEqual(@as(u64, 0xa07ff), s.espLast());
    try expectEqual(@as(u64, 0xa0800), s.dataFirst());
}

test "an install: the image, a cleared data partition, both tables" {
    const sig = image(1);
    drive.fill(2);
    try expectEqual(install.Phase.done, run(.install, sig));
    try expectEqual(@as(u8, 100), job.percent());
    try expect(std.mem.eql(u8, bootPart(), &stick.data));
    try expect(std.mem.allEqual(u8, dataPart()[0..install.DATA_CLEAR], 0));
    try install.checkLayout(drive.disk(), SHAPE, &DATA_TYPE, &spare[0], &spare[1]);
    // All of it is on the medium.
    for (drive.dirty) |x| try expect(!x);
    const esp = spare[0].get(0).?;
    const data = spare[0].get(1).?;
    try expect(std.mem.eql(u8, esp.unique[0..4], "GLXI"));
    try expectEqual(@as(u64, 2048), esp.first);
    try expectEqual(@as(u64, 4095), esp.last);
    try expectEqual(@as(u64, 4096), data.first);
    try expectEqual(@as(u64, BLOCKS - 34), data.last);
    try expect(!std.mem.eql(u8, &esp.unique, &data.unique));
    try expectEqual(@as(u8, 0xee), drive.medium[450]);
}

test "a bad image or signature: not one write, for an install and a repair" {
    inline for (.{ install.Kind.install, install.Kind.repair }) |kind| {
        const cases = enum { bit, first, sig, key, label, sectors, length, gone };
        inline for (comptime std.enums.values(cases)) |c| {
            var sig = image(3);
            drive.fill(4);
            var want: install.Why = .signature;
            switch (c) {
                .bit => stick.data[SHAPE.image_bytes - 1] ^= 1,
                .first => stick.data[5] ^= 1,
                .sig => sig[10] ^= 1,
                .key => {},
                .label => {
                    stick.data[71] = 'X';
                    sig = sign();
                    want = .image;
                },
                .sectors => {
                    stick.data[33] ^= 1;
                    sig = sign();
                    want = .image;
                },
                .length => want = .image,
                .gone => {
                    stick.gone = true;
                    want = .source;
                },
            }
            var cfg = config(kind, sig);
            if (c == .key) cfg.public_key = keys(2).public_key.toBytes();
            if (c == .length) cfg.source.bytes -= 512;
            job.start(drive.disk(), cfg, &buffer);
            while (!job.over()) job.step();
            try expectEqual(install.Phase.failed, job.phase);
            try expectEqual(want, job.why);
            try expect(!job.touched);
            try expectEqual(@as(u32, 0), drive.writes);
        }
    }
}

test "the power goes at every write of an install: never half an installation that looks whole" {
    const sig = image(5);
    drive.fill(6);
    try expectEqual(install.Phase.done, run(.install, sig));
    const total = drive.writes;
    try expect(total > 700);
    var finished: u32 = 0;
    // (every write where the order matters, every fifth of the long runs)
    var n: u32 = 1;
    while (n <= total) : (n += if (n > 8 and n + 40 < total) 5 else 1) {
        // The drive held another installation: its tables and boot files.
        drive.fill(n);
        _ = image(7);
        const old = sign();
        try expectEqual(install.Phase.done, run(.install, old));
        _ = image(5);
        drive.settle();
        drive.cut_at = n;
        try expectEqual(install.Phase.failed, run(.install, sig));
        try expect(job.touched);
        drive.powerUp(n);
        if (looksInstalled()) {
            const whole = std.mem.eql(u8, bootPart(), &stick.data) and std.mem.allEqual(u8, dataPart()[0..install.DATA_CLEAR], 0);
            // (or nothing of it reached the medium: the old one, whole)
            const before = n <= 512 and install_unbegun();
            try expect(whole or before);
            if (whole) finished += 1;
        }
        // And it can be started again.
        if (n % 50 == 0) try expectEqual(install.Phase.done, run(.install, sig));
    }
    // Only in the last few writes can it be whole already.
    try expect(finished >= 1 and finished < 40);
}

/// The boot partition of the installation before (image 7) is whole.
fn install_unbegun() bool {
    _ = image(7);
    defer _ = image(5);
    return std.mem.eql(u8, bootPart(), &stick.data);
}

test "a repair: only the boot partition, and the power going at every write" {
    const old = image(8);
    drive.fill(9);
    try expectEqual(install.Phase.done, run(.install, old));
    // The owner's files.
    var r = std.Random.DefaultPrng.init(10);
    r.random().bytes(drive.seen[SHAPE.dataFirst() * 512 .. (BLOCKS - 33) * 512]);
    drive.settle();
    var before: [32]u8 = undefined;
    var after: [32]u8 = undefined;
    outsideDigest(&before);

    const sig = image(11);
    drive.allowed = .{ install.ESP_FIRST, SHAPE.espLast() };
    try expectEqual(install.Phase.done, run(.repair, sig));
    try expect(std.mem.eql(u8, bootPart(), &stick.data));
    try expectEqual(@as(u32, 0), drive.outside);
    outsideDigest(&after);
    try expect(std.mem.eql(u8, &before, &after));
    const total = drive.writes;

    for (1..total + 1) |n| {
        _ = image(8);
        drive.settle();
        try expectEqual(install.Phase.done, run(.repair, old));
        _ = image(11);
        drive.settle();
        drive.allowed = .{ install.ESP_FIRST, SHAPE.espLast() };
        drive.cut_at = @intCast(n);
        try expectEqual(install.Phase.failed, run(.repair, sig));
        try expect(job.touched);
        drive.powerUp(n);
        // Whole, or not a file system: never a mixture that starts.
        if (looksInstalled()) {
            const new = std.mem.eql(u8, bootPart(), &stick.data);
            _ = image(8);
            const same = std.mem.eql(u8, bootPart(), &stick.data);
            _ = image(11);
            try expect(new or (same and n == 1));
        }
        // It is still ours, so it can be repaired.
        try expectEqual(install.Phase.done, run(.repair, sig));
        try expectEqual(@as(u32, 0), drive.outside);
        outsideDigest(&after);
        try expect(std.mem.eql(u8, &before, &after));
    }
}
fn outsideDigest(out: *[32]u8) void {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(drive.medium[0 .. install.ESP_FIRST * 512]);
    h.update(dataPart());
    h.final(out);
}

test "a repair of anything but this layout: refused, not one write" {
    const sig = image(12);
    const Case = enum { blank, primary, backup, primary_gone, mark, moved, third, data_type, guid, short };
    for (std.enums.values(Case)) |c| {
        drive.fill(13);
        try expectEqual(install.Phase.done, run(.install, sig));
        var t: gpt.Table = .{};
        try gpt.read(drive.disk(), .primary, &t);
        var write = true;
        var esp = t.get(0).?;
        var data = t.get(1).?;
        switch (c) {
            .blank => {
                drive.fill(14);
                write = false;
            },
            .primary => {
                drive.seen[512 + 60] ^= 1;
                write = false;
            },
            .backup => {
                drive.seen[DRIVE - 512 + 60] ^= 1;
                write = false;
            },
            .primary_gone => {
                @memset(drive.seen[0..34 * 512], 0);
                write = false;
            },
            .mark => {
                esp.unique[0] = 'X';
                t.set(0, esp, "Galaxy");
            },
            .moved => {
                esp.first += 2048 / 8;
                t.set(0, esp, "Galaxy");
            },
            .third => {
                data.last -= 100;
                t.set(1, data, "Galaxy data");
                t.set(2, .{ .type = @splat(9), .unique = @splat(8), .first = data.last + 1, .last = data.last + 100 }, "Other");
            },
            .data_type => {
                data.type[3] ^= 1;
                t.set(1, data, "Galaxy data");
            },
            .guid => {
                // (both tables good, but not the same one)
                t.disk_guid[0] ^= 1;
                try gpt.writeBackup(drive.disk(), &t);
                write = false;
            },
            .short => {
                data.last -= 8;
                t.set(1, data, "Galaxy data");
            },
        }
        if (write) {
            try gpt.writeBackup(drive.disk(), &t);
            try gpt.writePrimary(drive.disk(), &t);
        }
        drive.settle();
        try expectEqual(install.Phase.failed, run(.repair, sig));
        try expectEqual(install.Why.layout, job.why);
        try expect(!job.touched);
        try expectEqual(@as(u32, 0), drive.writes);
    }
}

test "a drive that errs or lies never ends as installed" {
    const sig = image(15);
    drive.fill(16);
    try expectEqual(install.Phase.done, run(.install, sig));
    const total = drive.writes;
    const flushes = drive.flushes;
    const reads = drive.reads;

    // An error at a write: said, and never done.
    var n: u32 = 1;
    while (n <= total) : (n += 37) {
        drive.fill(17);
        drive.write_error = .{ n, error.Device };
        try expectEqual(install.Phase.failed, run(.install, sig));
        try expectEqual(install.Why.drive_write, job.why);
        try expect(job.touched);
        drive.powerUp(1);
        try expect(!looksInstalled());
    }
    // A flush that fails.
    for (1..flushes + 1) |k| {
        drive.fill(18);
        drive.flush_error = @intCast(k);
        try expectEqual(install.Phase.failed, run(.install, sig));
        try expectEqual(install.Why.drive_write, job.why);
    }
    // A read that fails (an install reads only what it wrote).
    for (1..reads + 1) |k| {
        drive.fill(19);
        drive.read_error = .{ @intCast(k), error.Device };
        try expectEqual(install.Phase.failed, run(.install, sig));
        try expectEqual(install.Why.drive_read, job.why);
    }
    // The first write refused: nothing was changed.
    drive.fill(20);
    drive.write_error = .{ 1, error.ReadOnly };
    try expectEqual(install.Phase.failed, run(.install, sig));
    try expect(!job.touched);

    // Writes lost, or kept with a bit wrong, after the clearing: found.
    const first_copy = 512 + 256;
    const copies = SHAPE.image_bytes / buffer.len;
    n = first_copy + 1;
    while (n <= total) : (n += 1) {
        const kind = n - first_copy;
        inline for (.{ true, false }) |lose| {
            drive.fill(21);
            if (lose) drive.lose_at = n else drive.bend_at = n;
            const end = run(.install, sig);
            if (kind <= copies + 1) {
                try expectEqual(install.Phase.failed, end);
                try expectEqual(install.Why.mismatch, job.why);
                drive.powerUp(2);
                try expect(!looksInstalled());
            } else if (end == .done) {
                // (the protective MBR is all that is not read back)
                try install.checkLayout(drive.disk(), SHAPE, &DATA_TYPE, &spare[0], &spare[1]);
            }
        }
    }
    // (the first block, then the tables: entries and header at the end, the
    // protective MBR, entries and header at the start)
    try expectEqual(first_copy + copies + 1 + 5, total);
}

test "a source that changes after it was verified is caught before the tables" {
    const sig = image(22);
    drive.fill(23);
    // (the verify pass is image / buffer reads)
    stick.turn_at = SHAPE.image_bytes / buffer.len + 3;
    try expectEqual(install.Phase.failed, run(.install, sig));
    try expectEqual(install.Why.mismatch, job.why);
    drive.powerUp(3);
    try expect(!looksInstalled());
}

test "a drive that is part of a RAID or LVM volume: refused, not one write" {
    // Where each one's documentation puts it, on 6 MiB (12288 blocks).
    const cases = [_]struct { install.Member, usize, []const u8 }{
        .{ .intel_raid, 6290432, "Intel Raid ISM Cfg Sig. 1.3.00" },
        .{ .linux_raid, 6225920, "\xfc\x4e\x2b\xa9" },
        .{ .linux_raid, 6225920, "\xa9\x2b\x4e\xfc" },
        .{ .linux_raid, 6283264, "\xfc\x4e\x2b\xa9\x01" },
        .{ .linux_raid, 0, "\xfc\x4e\x2b\xa9\x01" },
        .{ .linux_raid, 4096, "\xfc\x4e\x2b\xa9\x01" },
        .{ .lvm, 512, "LABELONE\x01\x00\x00\x00\x00\x00\x00\x00abcd\x20\x00\x00\x00LVM2 001" },
        .{ .lvm, 1536, "LABELONE\x03\x00\x00\x00\x00\x00\x00\x00abcd\x20\x00\x00\x00LVM2 001" },
    };
    const sig = image(26);
    for (cases) |c| {
        drive.fill(27);
        @memcpy(drive.seen[c[1]..][0..c[2].len], c[2]);
        drive.settle();
        try expectEqual(@as(?install.Member, c[0]), try install.memberOf(drive.disk()));
        try expectEqual(install.Phase.failed, run(.install, sig));
        try expectEqual(install.Why.member, job.why);
        try expect(!job.touched);
        try expectEqual(@as(u32, 0), drive.writes);
        // (one byte off, it is not one)
        drive.seen[c[1] + 2] ^= 1;
        try expectEqual(@as(?install.Member, null), try install.memberOf(drive.disk()));
    }
    // Cannot be told: not taken either.
    drive.fill(28);
    drive.read_error = .{ 1, error.Device };
    try expectEqual(install.Phase.failed, run(.install, sig));
    try expectEqual(install.Why.drive_read, job.why);
    try expectEqual(@as(u32, 0), drive.writes);
    // An installed Galaxy is not one.
    drive.fill(29);
    try expectEqual(install.Phase.done, run(.install, sig));
    try expectEqual(@as(?install.Member, null), try install.memberOf(drive.disk()));
}

test "drives it does not take, and giving up in time" {
    const sig = image(24);
    drive.fill(25);
    const cases = [_]struct { install.Why, *const fn (*block.Disk) void }{
        .{ .removable, struct {
            fn f(d: *block.Disk) void {
                d.removable = true;
            }
        }.f },
        .{ .block_size, struct {
            fn f(d: *block.Disk) void {
                d.block_bytes = 4096;
                d.blocks /= 8;
            }
        }.f },
        .{ .too_small, struct {
            fn f(d: *block.Disk) void {
                d.blocks = SHAPE.min_drive_bytes / 512 - 1;
            }
        }.f },
    };
    for (cases) |c| {
        var d = drive.disk();
        c[1](&d);
        try expectEqual(@as(?install.Why, c[0]), install.refusal(d, SHAPE));
        job.start(d, config(.install, sig), &buffer);
        while (!job.over()) job.step();
        try expectEqual(c[0], job.why);
        try expect(!job.touched);
        try expectEqual(@as(u32, 0), drive.writes);
    }
    try expectEqual(@as(?install.Why, null), install.refusal(drive.disk(), SHAPE));

    // Cancelled while it checks the image; not once it writes.
    job.start(drive.disk(), config(.install, sig), &buffer);
    job.step();
    try expect(job.cancel());
    job.step();
    try expectEqual(install.Phase.cancelled, job.phase);
    try expectEqual(@as(u32, 0), drive.writes);
    job.start(drive.disk(), config(.install, sig), &buffer);
    while (!job.touched) job.step();
    try expect(!job.cancel());
    while (!job.over()) job.step();
    try expectEqual(install.Phase.done, job.phase);
}

// ── A repair keeps the owner's small files ──────────────────────────────────

const WIFI = "WIFI    KEY";
const NV = "NV      TXT";
const TRIED = "NVTRIED TXT";
const KEEP = [_]install.Keep{
    .{ .name = WIFI.*, .bytes = 4096, .exact = true },
    .{ .name = NV.*, .bytes = 512 },
    .{ .name = TRIED.*, .bytes = 512 },
};
const Entry = struct { name: *const [11]u8, data: []const u8, size: ?u32 = null };

/// A FAT32 volume of 1 MiB (the specification's fields; a cluster is one
/// block, two FATs of 16 blocks from block 32, data from block 64): GALAXY
/// with `files`, a file's clusters `stride` apart from `first`, over
/// whatever `fill` left in the free ones.
fn volume(v: *[SHAPE.image_bytes]u8, fill: u8, first: u32, stride: u32, files: []const Entry) void {
    @memset(v, 0);
    if (fill != 0) @memset(v[64 * 512 ..], fill);
    std.mem.writeInt(u16, v[11..13], 512, .little);
    v[13] = 1;
    std.mem.writeInt(u16, v[14..16], 32, .little);
    v[16] = 2;
    std.mem.writeInt(u32, v[32..36], 2048, .little);
    std.mem.writeInt(u32, v[36..40], 16, .little);
    std.mem.writeInt(u32, v[44..48], 2, .little);
    v[71..82].* = LABEL;
    v[82..90].* = "FAT32   ".*;
    v[510..512].* = .{ 0x55, 0xaa };
    for ([_]u32{ 2, 3 }) |c| {
        link(v, c, 0x0fffffff);
        @memset(v[(62 + c) * 512 ..][0..512], 0);
    }
    dirent(v, 2, 0, "GALAXY     ", 0x08, 0, 0);
    dirent(v, 2, 1, "GALAXY     ", 0x10, 3, 0);
    var cl = first;
    for (files, 0..) |f, i| {
        dirent(v, 3, i, f.name, 0x20, cl, f.size orelse @intCast(f.data.len));
        var at: usize = 0;
        while (at < f.data.len) : (at += 512) {
            const n = @min(512, f.data.len - at);
            @memcpy(v[(62 + cl) * 512 ..][0..n], f.data[at..][0..n]);
            link(v, cl, if (at + 512 < f.data.len) cl + stride else 0x0fffffff);
            cl += stride;
        }
    }
}
fn link(v: *[SHAPE.image_bytes]u8, c: u32, to: u32) void {
    for (0..2) |k| std.mem.writeInt(u32, v[(32 + k * 16) * 512 + c * 4 ..][0..4], to, .little);
}
fn dirent(v: *[SHAPE.image_bytes]u8, dir: u32, i: usize, name: *const [11]u8, attr: u8, cl: u32, size: u32) void {
    const e = v[(62 + dir) * 512 + i * 32 ..][0..32];
    @memset(e, 0);
    e[0..11].* = name.*;
    e[11] = attr;
    std.mem.writeInt(u16, e[26..28], @intCast(cl), .little);
    std.mem.writeInt(u32, e[28..32], size, .little);
}

const NETWORKS = ("47616c617879 " ++ "a1" ** 32 ++ "\n") ++ " " ** (4096 - 78);
const SWITCH = "keep 5\r\n";
const RECORD = "keep 5\n" ++ " " ** 505;
const BLANK_KEY = " " ** 4096;
const BLANK_TEXT = " " ** 512;
const OLD = [_]Entry{ .{ .name = NV, .data = SWITCH }, .{ .name = WIFI, .data = NETWORKS }, .{ .name = TRIED, .data = RECORD } };

var expected: [SHAPE.image_bytes]u8 = undefined;
var plain: [SHAPE.image_bytes]u8 = undefined;

/// The new image in the stick, signed; `expected`: the same volume had it
/// been made with the owner's files in it.
fn newImage(wifi: []const u8, nv: []const u8, tried: []const u8) [64]u8 {
    _ = image(30);
    const kernel = "kernel " ** 300;
    volume(&stick.data, 0, 4, 1, &.{ .{ .name = "KERNEL  ELF", .data = kernel }, .{ .name = TRIED, .data = BLANK_TEXT }, .{ .name = NV, .data = BLANK_TEXT }, .{ .name = WIFI, .data = BLANK_KEY } });
    volume(&expected, 0, 4, 1, &.{ .{ .name = "KERNEL  ELF", .data = kernel }, .{ .name = TRIED, .data = tried }, .{ .name = NV, .data = nv }, .{ .name = WIFI, .data = wifi } });
    @memcpy(&plain, &stick.data);
    return sign();
}
const NV_KEPT = SWITCH ++ " " ** (512 - SWITCH.len);

/// The drive as an installation with `old` as its boot partition.
fn oldDrive(old: *const [SHAPE.image_bytes]u8) void {
    drive.allowed = .{ 0, BLOCKS - 1 };
    @memcpy(drive.seen[install.ESP_FIRST * 512 ..][0..SHAPE.image_bytes], old);
    drive.settle();
    drive.allowed = .{ install.ESP_FIRST, SHAPE.espLast() };
}
var old_volume: [SHAPE.image_bytes]u8 = undefined;

fn repair(signature: [64]u8) install.Phase {
    var c = config(.repair, signature);
    c.keep = &KEEP;
    job.start(drive.disk(), c, &buffer);
    while (!job.over()) job.step();
    return job.phase;
}
fn prepare() !void {
    const sig = image(31);
    drive.fill(32);
    try expectEqual(install.Phase.done, run(.install, sig));
}
/// The secret is nowhere in the job's memory.
fn forgotten() bool {
    return std.mem.indexOf(u8, std.mem.asBytes(&job), "a1a1a1a1") == null and std.mem.indexOf(u8, &buffer, "a1a1a1a1") == null;
}

test "a repair keeps the owner's files, in the new volume's own places" {
    try prepare();
    const sig = newImage(NETWORKS, NV_KEPT, RECORD);
    // (in pieces on the old volume, and its free clusters not empty)
    volume(&old_volume, 0xf6, 40, 3, &OLD);
    oldDrive(&old_volume);
    var before: [32]u8 = undefined;
    var after: [32]u8 = undefined;
    outsideDigest(&before);
    try expectEqual(install.Phase.done, repair(sig));
    try expect(std.mem.eql(u8, bootPart(), &expected));
    try expectEqual(@as(usize, 3), job.keptCount());
    try expectEqual(@as(usize, 0), job.left());
    try expect(forgotten());
    try expectEqual(@as(u32, 0), drive.outside);
    outsideDigest(&after);
    try expect(std.mem.eql(u8, &before, &after));
    // Again, and from blank ones: nothing to keep, nothing left behind.
    try expectEqual(install.Phase.done, repair(sig));
    try expect(std.mem.eql(u8, bootPart(), &expected));
    oldDrive(&plain);
    try expectEqual(install.Phase.done, repair(sig));
    try expect(std.mem.eql(u8, bootPart(), &plain));
    try expectEqual(@as(usize, 0), job.keptCount() + job.left());
    // An install keeps nothing of what was on the drive.
    oldDrive(&old_volume);
    drive.allowed = .{ 0, BLOCKS - 1 };
    var c = config(.install, sig);
    c.keep = &KEEP;
    job.start(drive.disk(), c, &buffer);
    while (!job.over()) job.step();
    try expectEqual(install.Phase.done, job.phase);
    try expect(std.mem.eql(u8, bootPart(), &plain));
}

/// What the system an install is run from has of the owner's.
const Home = struct {
    wifi: ?[]const u8,
    fn read(ctx: *anyopaque, name: *const [11]u8, out: []u8) bool {
        const h: *const Home = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, name, WIFI)) return false;
        const d = h.wifi orelse return false;
        std.debug.assert(d.len == out.len);
        @memcpy(out, d);
        return true;
    }
};
fn installFrom(h: *Home, signature: [64]u8) install.Phase {
    var c = config(.install, signature);
    c.keep = KEEP[0..1];
    c.bring = .{ .ctx = h, .readFile = Home.read };
    job.start(drive.disk(), c, &buffer);
    while (!job.over()) job.step();
    return job.phase;
}

test "a repair brings the owner's networks where the drive has none, and only there" {
    const OTHER = ("47616c617879 " ++ "b2" ** 32 ++ "\n") ++ " " ** (4096 - 78);
    const Case = struct { on_drive: []const u8, wifi: ?[]const u8, after: []const u8, brought: usize };
    for ([_]Case{
        .{ .on_drive = BLANK_KEY, .wifi = NETWORKS, .after = NETWORKS, .brought = 1 },
        .{ .on_drive = OTHER, .wifi = NETWORKS, .after = OTHER, .brought = 0 },
        .{ .on_drive = BLANK_KEY, .wifi = BLANK_KEY, .after = BLANK_KEY, .brought = 0 },
        .{ .on_drive = BLANK_KEY, .wifi = null, .after = BLANK_KEY, .brought = 0 },
        .{ .on_drive = BLANK_KEY, .wifi = "\x01" ** 4096, .after = BLANK_KEY, .brought = 0 },
    }) |k| {
        try prepare();
        const sig = newImage(k.after, NV_KEPT, RECORD);
        volume(&old_volume, 0, 40, 1, &.{ .{ .name = NV, .data = SWITCH }, .{ .name = WIFI, .data = k.on_drive }, .{ .name = TRIED, .data = RECORD } });
        oldDrive(&old_volume);
        var h = Home{ .wifi = k.wifi };
        var c = config(.repair, sig);
        c.keep = &KEEP;
        c.bring = .{ .ctx = &h, .readFile = Home.read };
        job.start(drive.disk(), c, &buffer);
        while (!job.over()) job.step();
        try expectEqual(install.Phase.done, job.phase);
        try expect(std.mem.eql(u8, bootPart(), &expected));
        try expectEqual(k.brought, job.brought);
        try expectEqual(@as(usize, 0), job.left());
        try expectEqual(@as(u32, 0), drive.outside);
        try expect(forgotten());
    }
    // An old volume that does not read: as before, nothing from elsewhere.
    try prepare();
    const sig = newImage(BLANK_KEY, BLANK_TEXT, BLANK_TEXT);
    @memset(&old_volume, 0x55);
    oldDrive(&old_volume);
    var h = Home{ .wifi = NETWORKS };
    var c = config(.repair, sig);
    c.keep = &KEEP;
    c.bring = .{ .ctx = &h, .readFile = Home.read };
    job.start(drive.disk(), c, &buffer);
    while (!job.over()) job.step();
    try expectEqual(install.Phase.done, job.phase);
    try expect(std.mem.eql(u8, bootPart(), &plain) and job.brought == 0);
}

test "an install brings the owner's networks along; without them it is as ever" {
    const sig = newImage(NETWORKS, BLANK_TEXT, BLANK_TEXT);
    const Case = struct { wifi: ?[]const u8, kept: usize, left: usize };
    for ([_]Case{
        .{ .wifi = NETWORKS, .kept = 1, .left = 0 },
        .{ .wifi = BLANK_KEY, .kept = 0, .left = 0 },
        .{ .wifi = null, .kept = 0, .left = 1 },
        .{ .wifi = "\x01" ** 4096, .kept = 0, .left = 1 },
    }) |k| {
        drive.fill(33);
        var h = Home{ .wifi = k.wifi };
        try expectEqual(install.Phase.done, installFrom(&h, sig));
        try expectEqual(k.kept, job.keptCount());
        try expectEqual(k.left, job.left());
        try expect(std.mem.eql(u8, bootPart(), if (k.kept == 1) &expected else &plain));
        try install.checkLayout(drive.disk(), SHAPE, &DATA_TYPE, &spare[0], &spare[1]);
        for (drive.dirty) |x| try expect(!x);
        try expect(forgotten());
    }
    // An image with no place for them: installed all the same.
    const other = image(34);
    drive.fill(35);
    var h = Home{ .wifi = NETWORKS };
    try expectEqual(install.Phase.done, installFrom(&h, other));
    try expectEqual(@as(usize, 1), job.left());
    try expect(std.mem.eql(u8, bootPart(), &stick.data));
    try expect(forgotten());
}

test "a kept file of the wrong size, or damaged, is left behind and the others kept" {
    const Case = enum { short_key, long_key, no_key, long_switch, damaged_switch, no_switch };
    for (std.enums.values(Case)) |c| {
        try prepare();
        const key_kept = switch (c) {
            .short_key, .long_key, .no_key => false,
            else => true,
        };
        const sig = newImage(if (key_kept) NETWORKS else BLANK_KEY, if (key_kept) BLANK_TEXT else NV_KEPT, RECORD);
        volume(&old_volume, 0, 40, 1, switch (c) {
            .short_key => &.{ .{ .name = NV, .data = SWITCH }, .{ .name = WIFI, .data = NETWORKS[0..512] }, .{ .name = TRIED, .data = RECORD } },
            .long_key => &.{ .{ .name = NV, .data = SWITCH }, .{ .name = WIFI, .data = NETWORKS ++ NETWORKS }, .{ .name = TRIED, .data = RECORD } },
            .no_key => &.{ .{ .name = NV, .data = SWITCH }, .{ .name = TRIED, .data = RECORD } },
            .long_switch => &.{ .{ .name = NV, .data = "keep" ** 129 }, .{ .name = WIFI, .data = NETWORKS }, .{ .name = TRIED, .data = RECORD } },
            .damaged_switch => &.{ .{ .name = NV, .data = "keep\x01\x02" }, .{ .name = WIFI, .data = NETWORKS }, .{ .name = TRIED, .data = RECORD } },
            .no_switch => &.{ .{ .name = WIFI, .data = NETWORKS }, .{ .name = TRIED, .data = RECORD } },
        });
        oldDrive(&old_volume);
        try expectEqual(install.Phase.done, repair(sig));
        try expect(std.mem.eql(u8, bootPart(), &expected));
        try expectEqual(@as(usize, if (c == .no_switch) 0 else 1), job.left());
        try expectEqual(@as(usize, 2), job.keptCount());
    }
}

test "an old volume that cannot be read is still repaired, without its files, and says so" {
    const Case = enum { boot_block, all, folder, root, chain, chain_loop, fat, unreadable };
    for (std.enums.values(Case)) |c| {
        try prepare();
        const sig = newImage(BLANK_KEY, BLANK_TEXT, BLANK_TEXT);
        volume(&old_volume, 0, 40, 1, &.{.{ .name = WIFI, .data = NETWORKS }});
        switch (c) {
            .boot_block => @memset(old_volume[0..512], 0xff),
            .all => @memset(&old_volume, 0xa5),
            .folder => @memset(old_volume[64 * 512 ..][0..512], 0),
            .root => std.mem.writeInt(u32, old_volume[44..48], 0x0ffffff0, .little),
            .chain => link(&old_volume, 43, 0),
            .chain_loop => link(&old_volume, 40, 0x0ffffff0),
            .fat => @memset(old_volume[32 * 512 .. 64 * 512], 0xff),
            .unreadable => {},
        }
        oldDrive(&old_volume);
        // (both tables are read first: 4 reads or more; then the volume)
        var reads: u32 = 0;
        if (c == .unreadable) {
            var j2 = drive.disk();
            j2.removable = false;
            try install.checkLayout(j2, SHAPE, &DATA_TYPE, &spare[0], &spare[1]);
            reads = drive.reads;
            drive.reads = 0;
            drive.read_error = .{ reads + 1, error.Device };
        }
        try expectEqual(install.Phase.done, repair(sig));
        try expect(std.mem.eql(u8, bootPart(), &expected));
        try expectEqual(@as(usize, 1), job.left());
        try expectEqual(@as(usize, 0), job.keptCount());
    }
}

test "the power goes at every write of a repair, twice: the next one still has the files" {
    try prepare();
    const sig = newImage(NETWORKS, NV_KEPT, RECORD);
    volume(&old_volume, 0, 40, 3, &OLD);
    oldDrive(&old_volume);
    try expectEqual(install.Phase.done, repair(sig));
    const total = drive.writes;
    try expect(total > 50);
    for (1..total + 1) |n| {
        for ([_]u32{ 0, 1, 7, 30, 36, 45, total - 4 }) |again| {
            oldDrive(&old_volume);
            drive.cut_at = @intCast(n);
            try expectEqual(install.Phase.failed, repair(sig));
            try expect(job.touched and forgotten());
            drive.powerUp(n * 8 + again);
            // What starts is a whole volume with the files, old or new.
            if (looksInstalled()) {
                const body = SHAPE.image_bytes - install.COPY_BYTES;
                try expect(std.mem.eql(u8, bootPart()[0..body], expected[0..body]) or
                    std.mem.eql(u8, bootPart()[0..body], old_volume[0..body]));
            }
            if (again > 0) {
                drive.writes = 0;
                drive.cut_at = again;
                // (with the copy there already it writes less: it may end
                // before that write)
                const end = repair(sig);
                try expectEqual(if (drive.dark) install.Phase.failed else .done, end);
                drive.powerUp(n * 8 + again + 1);
            }
            try expectEqual(install.Phase.done, repair(sig));
            try expectEqual(@as(usize, 3), job.keptCount());
            try expect(std.mem.eql(u8, bootPart(), &expected));
            try expectEqual(@as(u32, 0), drive.outside);
        }
    }
}

test "a damaged copy is not used: every bit of it is covered" {
    try prepare();
    const sig = newImage(BLANK_KEY, BLANK_TEXT, BLANK_TEXT);
    volume(&old_volume, 0, 40, 3, &OLD);
    const at = install.ESP_FIRST * 512 + SHAPE.image_bytes - install.COPY_BYTES;
    // (the head's names and sum, then the files' blocks)
    for ([_]usize{ 9, 16, 27, 500, 512 + 20, 512 * 9, 512 * 32 + 511 }) |x| {
        oldDrive(&old_volume);
        drive.cut_at = 33 + 1 + 3;
        try expectEqual(install.Phase.failed, repair(sig));
        drive.powerUp(1);
        try expect(std.mem.eql(u8, drive.seen[at..][0..8], "GLXKEEP1"));
        drive.seen[at + x] ^= 1;
        drive.settle();
        drive.allowed = .{ install.ESP_FIRST, SHAPE.espLast() };
        try expectEqual(install.Phase.done, repair(sig));
        try expect(std.mem.eql(u8, bootPart(), &expected));
        try expectEqual(@as(usize, 0), job.keptCount());
        try expectEqual(@as(usize, 1), job.left());
    }
}

test "no room for the copy: the old volume's last blocks used, or the new one's" {
    // Used in the old one: it is ended first, and the files are kept.
    try prepare();
    var sig = newImage(NETWORKS, NV_KEPT, RECORD);
    volume(&old_volume, 0, 40, 1, &OLD);
    link(&old_volume, 2048 - 62 - 1, 0x0fffffff);
    oldDrive(&old_volume);
    drive.cut_at = 2;
    try expectEqual(install.Phase.failed, repair(sig));
    drive.powerUp(1);
    try expect(!looksInstalled());
    oldDrive(&old_volume);
    try expectEqual(install.Phase.done, repair(sig));
    try expect(std.mem.eql(u8, bootPart(), &expected));
    // Used in the new one, with zeros or with something: no copy is made.
    for ([_]u8{ 0, 9 }) |x| {
        sig = newImage(NETWORKS, NV_KEPT, RECORD);
        for ([_]*[SHAPE.image_bytes]u8{ &stick.data, &expected }) |v| {
            link(v, 2048 - 62 - 1, 0x0fffffff);
            v[v.len - 1] = x;
        }
        sig = sign();
        volume(&old_volume, 0, 40, 1, &OLD);
        oldDrive(&old_volume);
        try expectEqual(install.Phase.done, repair(sig));
        try expect(!job.copied);
        try expect(std.mem.eql(u8, bootPart(), &expected));
        try expectEqual(@as(usize, 3), job.keptCount());
    }
}

test "a drive that errs or lies in a repair that keeps files: never done and wrong" {
    try prepare();
    const sig = newImage(NETWORKS, NV_KEPT, RECORD);
    volume(&old_volume, 0, 40, 1, &OLD);
    oldDrive(&old_volume);
    try expectEqual(install.Phase.done, repair(sig));
    const total = drive.writes;
    for (1..total + 1) |n| for (0..3) |kind| {
        oldDrive(&old_volume);
        switch (kind) {
            0 => drive.lose_at = @intCast(n),
            1 => drive.bend_at = @intCast(n),
            else => drive.write_error = .{ @intCast(n), error.Device },
        }
        const end = repair(sig);
        if (kind == 2) try expectEqual(install.Phase.failed, end);
        if (end == .done) try expect(std.mem.eql(u8, bootPart(), &expected));
    };
    // One byte of the kept networks, in their new place.
    const where = std.mem.indexOf(u8, &expected, NETWORKS[0..78]).?;
    oldDrive(&old_volume);
    drive.bad_byte = install.ESP_FIRST * 512 + where + 20;
    try expectEqual(install.Phase.failed, repair(sig));
    try expectEqual(install.Why.mismatch, job.why);
    drive.powerUp(1);
    try expect(!looksInstalled());
}
