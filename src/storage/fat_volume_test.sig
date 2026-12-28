const std = @import("std");
const fat = @import("fat_volume.sig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A disk in memory that refuses what a card would refuse, and can lose its
/// power after a number of written sectors.
const Disk = struct {
    data: []u8,
    writes: u64 = 0,
    stop_after: ?u64 = null,
    flushes: u32 = 0,

    pub fn read(d: *Disk, sector: u64, buf: []u8) bool {
        if (buf.len == 0 or buf.len % 512 != 0 or sector * 512 + buf.len > d.data.len) return false;
        @memcpy(buf, d.data[@intCast(sector * 512)..][0..buf.len]);
        return true;
    }
    pub fn write(d: *Disk, sector: u64, buf: []const u8) bool {
        if (buf.len == 0 or buf.len % 512 != 0 or sector * 512 + buf.len > d.data.len) return false;
        for (0..buf.len / 512) |i| {
            if (d.stop_after) |n| if (d.writes >= n) return false;
            @memcpy(d.data[@as(usize, @intCast(sector + i)) * 512 ..][0..512], buf[i * 512 ..][0..512]);
            d.writes += 1;
        }
        return true;
    }
    pub fn flush(d: *Disk) bool {
        d.flushes += 1;
        return true;
    }
};
const Volume = fat.Volume(Disk);

var store: [40 << 20]u8 = undefined;
var shadow: [2 << 20]u8 = undefined;
var win: [3][fat.Memory.WINDOW]u8 align(8) = undefined;
var upcase: [65536]u16 = undefined;
const mem = fat.Memory{ .fat = &win[0], .bitmap = &win[1], .dir = &win[2], .upcase = &upcase };
var disk: Disk = undefined;
var vol: Volume = undefined;
const T0 = 1766577600; // 2025-12-24 12:00

fn w16(at: usize, v: u16) void {
    std.mem.writeInt(u16, store[at..][0..2], v, .little);
}
fn w32(at: usize, v: u32) void {
    std.mem.writeInt(u32, store[at..][0..4], v, .little);
}
fn w64(at: usize, v: u64) void {
    std.mem.writeInt(u64, store[at..][0..8], v, .little);
}

const Shape = enum { fat16, fat32, exfat };

/// Formats sectors `at`.. of `store` as the specifications say. Returns the
/// volume's sectors.
fn format(shape: Shape, at: usize) usize {
    const b = at * 512;
    @memset(&store, 0);
    @memcpy(store[b..][0..3], &[_]u8{ 0xeb, 0x3c, 0x90 });
    w16(b + 510, 0xaa55);
    if (shape == .exfat) {
        // 4096 clusters of 1 KiB: FAT at 32 (33 sectors), clusters at 72.
        const total = 72 + 4096 * 2;
        @memcpy(store[b + 3 ..][0..8], "EXFAT   ");
        w64(b + 72, total);
        w32(b + 80, 32);
        w32(b + 84, 33);
        w32(b + 88, 72);
        w32(b + 92, 4096);
        w32(b + 96, 4);
        w32(b + 100, 0x1234abcd);
        w16(b + 104, 0x100);
        store[b + 108] = 9;
        store[b + 109] = 1;
        store[b + 110] = 1;
        const f = b + 32 * 512;
        w32(f, 0xfffffff8);
        w32(f + 4, 0xffffffff);
        for (2..5) |c| w32(f + c * 4, 0xffffffff); // bitmap, capitals, root
        const heap = b + 72 * 512;
        store[heap] = 0x07;
        // Capitals: a-z, the rest their own.
        const up = heap + 1024;
        w16(up, 0xffff);
        w16(up + 2, 'a');
        for (0..26) |i| w16(up + 4 + i * 2, @intCast('A' + i));
        w16(up + 56, 0xffff);
        w16(up + 58, 0xffff - 'z');
        const root = heap + 2048;
        store[root] = 0x83;
        store[root + 1] = 4;
        for ("Reis", 0..) |c, i| w16(root + 2 + i * 2, c);
        store[root + 32] = 0x81;
        w32(root + 32 + 20, 2);
        w64(root + 32 + 24, 512);
        store[root + 64] = 0x82;
        w32(root + 64 + 20, 3);
        w64(root + 64 + 24, 60);
        return total;
    }
    const f32_ = shape == .fat32;
    const spc: u32 = 1;
    const clusters: u32 = if (f32_) 66000 else 5000;
    const reserved: u32 = if (f32_) 32 else 1;
    const fats: u32 = if (f32_) 516 else 20;
    const roots: u32 = if (f32_) 0 else 32;
    const total = reserved + 2 * fats + roots + clusters * spc;
    w16(b + 11, 512);
    store[b + 13] = @intCast(spc);
    w16(b + 14, @intCast(reserved));
    store[b + 16] = 2;
    w16(b + 17, @intCast(roots * 16));
    w32(b + 32, total);
    store[b + 21] = 0xf8;
    if (f32_) {
        w32(b + 36, fats);
        w32(b + 44, 2);
        w16(b + 48, 1);
        w32(b + 512, 0x41615252);
        w32(b + 512 + 484, 0x61417272);
        w32(b + 512 + 488, clusters - 1);
        w16(b + 512 + 510, 0xaa55);
    } else w16(b + 22, @intCast(fats));
    for (0..2) |k| {
        const f = b + (reserved + k * fats) * 512;
        if (f32_) {
            w32(f, 0x0ffffff8);
            w32(f + 4, 0x0fffffff);
            w32(f + 8, 0x0fffffff);
        } else w32(f, 0xfffffff8);
    }
    const root = b + (reserved + 2 * fats) * 512;
    @memcpy(store[root..][0..11], "CAMERA     ");
    store[root + 11] = 8;
    return total;
}

fn mount(shape: Shape) !void {
    const n = format(shape, 0);
    disk = .{ .data = store[0 .. n * 512] };
    try again();
}
fn again() !void {
    try Volume.open(&disk, disk.data.len / 512, mem, null, &vol);
}

fn pattern(buf: []u8, seed: u32) void {
    for (buf, 0..) |*b, i| b.* = @truncate((i *% 131 +% seed *% 17) ^ (i >> 9));
}

fn writeFile(dir: *fat.Dir, name: []const u8, size: usize, seed: u32) !fat.Place {
    var w = vol.writer();
    errdefer w.abandon();
    var buf: [4096]u8 = undefined;
    var done: usize = 0;
    while (done < size) {
        const k = @min(buf.len, size - done);
        @memset(&buf, 0);
        for (buf[0..k], done..) |*b, i| b.* = @truncate((i *% 131 +% seed *% 17) ^ (i >> 9));
        try w.add(buf[0..std.mem.alignForward(usize, k, 512)], k);
        done += k;
    }
    return vol.create(dir, name, w.result(), false, T0);
}

fn checkFile(e: *const fat.Entry, size: usize, seed: u32) !void {
    try expectEqual(@as(u64, size), e.data.size);
    var cur: fat.Cursor = .{};
    var got: [4096]u8 = undefined;
    var want: [4096]u8 = undefined;
    var at: usize = 0;
    while (at < size) : (at += got.len) {
        try vol.read(e.data, at, &got, &cur);
        const k = @min(got.len, size - at);
        for (want[0..k], at..) |*b, i| b.* = @truncate((i *% 131 +% seed *% 17) ^ (i >> 9));
        @memset(want[k..], 0);
        try std.testing.expectEqualSlices(u8, &want, &got);
    }
}

/// Clusters in use as the volume says, and as its files need: both must agree.
fn lost() !i64 {
    var used: i64 = 0;
    const b = vol.base * 512;
    for (2..vol.clusters + 2) |c| {
        const f: usize = @intCast(vol.fat_at * 512);
        const in_use = switch (vol.kind) {
            .fat16 => std.mem.readInt(u16, store[f + c * 2 ..][0..2], .little) != 0,
            .fat32 => std.mem.readInt(u32, store[f + c * 4 ..][0..4], .little) != 0,
            .exfat => (store[@intCast(b + 72 * 512 + (c - 2) / 8)] >> @intCast((c - 2) % 8)) & 1 != 0,
        };
        if (in_use) used += 1;
    }
    used -= switch (vol.kind) {
        .fat16 => 0,
        .fat32 => try chain(vol.root.data),
        .exfat => 2 + try chain(vol.root.data),
    };
    return used - try needs(&vol.root, 0);
}
fn chain(d: fat.Data) !i64 {
    const unit = vol.clusterBytes();
    if (d.first == 0) return 0;
    if (d.contiguous) return @intCast((d.size + unit - 1) / unit);
    var n: i64 = 1;
    var c = d.first;
    while (true) {
        const f: usize = @intCast(vol.fat_at * 512);
        c = if (vol.kind == .fat16) std.mem.readInt(u16, store[f + c * 2 ..][0..2], .little) else std.mem.readInt(u32, store[f + c * 4 ..][0..4], .little) & 0x0fffffff;
        if (c >= 0xfff8) return n;
        if (c < 2) return error.BrokenChain;
        n += 1;
    }
}
fn needs(dir: *const fat.Dir, depth: usize) !i64 {
    var n: i64 = 0;
    var walk = vol.list(dir);
    var e: fat.Entry = undefined;
    while (try walk.next(&e)) {
        const own = try chain(e.data);
        const unit = vol.clusterBytes();
        if (!e.folder) try expectEqual(@as(i64, @intCast((e.data.size + unit - 1) / unit)), own);
        n += own;
        if (e.folder and depth < 4) n += try needs(&.{ .data = e.data, .own = e.place, .parent = dir.data }, depth + 1);
    }
    return n;
}
fn copiesAgree() !void {
    if (vol.fat_copies != 2) return;
    const n = vol.fat_sectors * 512;
    const f: usize = @intCast(vol.fat_at * 512);
    try expect(std.mem.eql(u8, store[f..][0..n], store[f + n ..][0..n]));
}

test "opening and listing write nothing; labels and sizes are read" {
    for ([_]Shape{ .fat16, .fat32, .exfat }, [_][]const u8{ "CAMERA", "CAMERA", "Reis" }) |s, name| {
        try mount(s);
        try expectEqual(@as(usize, @backingInt(s)), @backingInt(vol.kind));
        try std.testing.expectEqualStrings(name, vol.label());
        var e: fat.Entry = undefined;
        var walk = vol.list(&vol.root);
        try expect(!try walk.next(&e) and !try walk.next(&e));
        try vol.finish();
        try expect(disk.writes == 0 and !vol.was_dirty);
    }
}

test "files and folders: made, read back, replaced, moved, deleted, nothing lost" {
    for ([_]Shape{ .fat16, .fat32, .exfat }) |s| {
        try mount(s);
        errdefer std.debug.print("on {t}\n", .{s});
        const sizes = [_]usize{ 0, 1, 511, 512, 513, 1024, 5000, 40000, 300_000 };
        const names = [_][]const u8{ "EMPTY.TXT", "one byte.bin", "a.tar.gz", "Straße in Köln.jpg", "数据.txt", "🙂 smile.png", "UPPER lower.MiXeD", ".hidden", "a rather long file name that needs many slots of the directory, more than one sector of them with luck - and then some more to go past it, until nobody reads on, 0123456789 0123456789 0123456789 0123456789 0123456789 0123456789 0123456789.dat" };
        for (sizes, names, 0..) |size, name, i| _ = try writeFile(&vol.root, name, size, @intCast(i));
        var sub = try vol.makeFolder(&vol.root, "Photos 2025", T0);
        for (0..70) |i| {
            var b: [40]u8 = undefined;
            _ = try writeFile(&sub, try std.fmt.bufPrint(&b, "Holiday picture {d}.jpeg", .{i}), 700 + i, @intCast(i));
        }
        try vol.finish();
        try expect(disk.flushes == 1);
        // On a fresh look, everything is there.
        try again();
        try expect(!vol.was_dirty);
        var e: fat.Entry = undefined;
        for (sizes, names, 0..) |size, name, i| {
            try expect(try vol.find(&vol.root, name, &e));
            try std.testing.expectEqualStrings(name, e.name());
            try expectEqual(@as(i64, T0), e.time);
            try checkFile(&e, size, @intCast(i));
        }
        try expect(try vol.find(&vol.root, "photos 2025", &e) and e.folder);
        sub = .{ .data = e.data, .own = e.place, .parent = vol.root.data };
        var walk = vol.list(&sub);
        var n: usize = 0;
        while (try walk.next(&e)) : (n += 1) try checkFile(&e, 700 + n, @intCast(n));
        try expectEqual(@as(usize, 70), n);
        try expectEqual(@as(i64, 0), try lost());
        try copiesAgree();

        // Replaced, moved, renamed in capitals only, deleted.
        try expect(try vol.find(&vol.root, "a.tar.gz", &e));
        var w = vol.writer();
        var buf: [1024]u8 = undefined;
        pattern(&buf, 99);
        @memset(buf[700..], 0);
        try w.add(&buf, 700);
        try vol.replace(&vol.root, e.place, e.data, w.result(), T0 + 60);
        try expect(try vol.find(&vol.root, "a.tar.gz", &e) and e.data.size == 700 and e.time == T0 + 60);
        _ = try vol.move(&vol.root, e.place, &sub, "moved.gz", e.data, false, e.time);
        try expect(!try vol.find(&vol.root, "a.tar.gz", &e));
        try expect(try vol.find(&sub, "moved.gz", &e) and e.data.size == 700);
        try expect(try vol.find(&vol.root, "one byte.bin", &e));
        _ = try vol.move(&vol.root, e.place, &vol.root, "One Byte.BIN", e.data, false, e.time);
        try expect(try vol.find(&vol.root, "one byte.bin", &e));
        try std.testing.expectEqualStrings("One Byte.BIN", e.name());
        try expectError(error.Exists, vol.create(&vol.root, "ONE BYTE.bin", .{}, false, T0));
        var other = try vol.makeFolder(&vol.root, "Other", T0);
        const inner = try vol.makeFolder(&sub, "inner", T0);
        _ = try vol.move(&sub, inner.own.?, &other, "inner", inner.data, true, T0);
        for (0..70) |i| {
            var b: [40]u8 = undefined;
            try expect(try vol.find(&sub, try std.fmt.bufPrint(&b, "holiday picture {d}.jpeg", .{i}), &e));
            try vol.remove(&sub, e.place, e.data);
        }
        try expect(try vol.isEmpty(&inner) and !try vol.isEmpty(&sub) and !try vol.isEmpty(&vol.root));
        try vol.finish();
        try again();
        try expectEqual(@as(i64, 0), try lost());
        try copiesAgree();
        try expect(try vol.find(&vol.root, "Other", &e));
        other = .{ .data = e.data, .own = e.place, .parent = vol.root.data };
        try expect(try vol.find(&other, "INNER", &e) and e.folder);
        if (vol.kind != .exfat) {
            const at: usize = @intCast((vol.data_at + e.data.first - 2) * 512);
            try std.testing.expectEqualStrings(".          ", store[at..][0..11]);
            try std.testing.expectEqualStrings("..         ", store[at + 32 ..][0..11]);
            try expectEqual(@as(u16, @truncate(other.data.first)), std.mem.readInt(u16, store[at + 32 + 26 ..][0..2], .little));
        }
    }
}

test "short names are one of a kind" {
    try mount(.fat32);
    for (0..12) |i| {
        var b: [40]u8 = undefined;
        _ = try writeFile(&vol.root, try std.fmt.bufPrint(&b, "long name {d}.text", .{i}), 1, 0);
    }
    try vol.finish();
    var seen: [12][11]u8 = undefined;
    var n: usize = 0;
    var at: usize = @intCast(vol.data_at * 512 + 32);
    // (the root's first clusters follow each other: nothing else was made)
    while (n < 12) : (at += 32) {
        const cluster = (at - @as(usize, @intCast(vol.data_at * 512))) / 512;
        _ = cluster;
        const e = store[at..][0..32];
        if (e[11] != 0x20 or e[0] == 0xe5 or !std.mem.eql(u8, e[8..11], "TEX")) continue;
        for (seen[0..n]) |s| try expect(!std.mem.eql(u8, &s, e[0..11]));
        seen[n] = e[0..11].*;
        n += 1;
    }
    try std.testing.expectEqualStrings("LONGNA~1TEX", &seen[0]);
}

test "names a card cannot hold are refused" {
    try mount(.exfat);
    for ([_][]const u8{ "", "a:b", "what?", "x/y", "dot.", "space ", "tab\t", "\xff\xfe", "n" ** 256 }) |name| {
        try expectError(error.BadName, vol.create(&vol.root, name, .{}, false, T0));
    }
    try expect(disk.writes == 0);
    _ = try vol.create(&vol.root, "n" ** 255, .{}, false, T0);
}

test "a full card says so and loses nothing" {
    for ([_]Shape{ .fat16, .exfat }) |s| {
        try mount(s);
        _ = try writeFile(&vol.root, "first", 3000, 5);
        try expectError(error.Full, writeFile(&vol.root, "too big", 6 << 20, 1));
        try vol.finish();
        try again();
        try expectEqual(@as(i64, 0), try lost());
        var e: fat.Entry = undefined;
        try expect(try vol.find(&vol.root, "first", &e) and !try vol.find(&vol.root, "too big", &e));
        try checkFile(&e, 3000, 5);
    }
}

test "power lost at any write: old or new contents whole, the other files untouched" {
    for ([_]Shape{ .fat16, .exfat }) |s| {
        try mount(s);
        _ = try writeFile(&vol.root, "stays.txt", 9000, 1);
        _ = try writeFile(&vol.root, "changes.txt", 6000, 2);
        try vol.finish();
        const size = @min(disk.data.len, shadow.len);
        // (what the test touches lies in the first part)
        @memcpy(shadow[0..size], store[0..size]);
        var cut: u64 = 0;
        var done = false;
        while (!done) : (cut += 1) {
            @memcpy(store[0..size], shadow[0..size]);
            disk.writes = 0;
            disk.stop_after = null;
            try again();
            disk.stop_after = cut;
            done = blk: {
                change() catch |err| {
                    try expectEqual(error.Device, err);
                    break :blk false;
                };
                break :blk true;
            };
            disk.stop_after = null;
            try again();
            var e: fat.Entry = undefined;
            // (not marked "in use": then nothing has begun, or all is done)
            if (!vol.was_dirty) {
                if (cut > 0) try expect(try vol.find(&vol.root, "new one.txt", &e));
                try expectEqual(@as(i64, 0), try lost());
            }
            try expect(try vol.find(&vol.root, "stays.txt", &e));
            try checkFile(&e, 9000, 1);
            try expect(try vol.find(&vol.root, "changes.txt", &e));
            if (e.data.size == 6000) try checkFile(&e, 6000, 2) else try checkFile(&e, 8000, 3);
            if (try vol.find(&vol.root, "new one.txt", &e)) {
                try checkFile(&e, 2000, 4);
                try expectEqual(@as(i64, if (s == .fat16) 4 else 2), try chain(e.data));
            }
        }
        try expect(cut > 20);
    }
}
fn change() !void {
    // (first: in clusters nothing used before, whose chain must be there)
    _ = try writeFile(&vol.root, "new one.txt", 2000, 4);
    var e: fat.Entry = undefined;
    if (!try vol.find(&vol.root, "changes.txt", &e)) return error.NotFound;
    var w = vol.writer();
    var buf: [8192]u8 = @splat(0);
    for (buf[0..8000], 0..) |*b, i| b.* = @truncate((i *% 131 +% 3 *% 17) ^ (i >> 9));
    try w.add(&buf, 8000);
    try vol.replace(&vol.root, e.place, e.data, w.result(), T0);
    try vol.finish();
}

test "partition tables: MBR, GPT, and a Galaxy disk left alone" {
    var n = format(.fat16, 64);
    disk = .{ .data = store[0 .. (64 + n + 40) * 512] };
    store[446 + 4] = 0x06;
    w32(446 + 8, 64);
    w32(446 + 12, @intCast(n));
    w16(510, 0xaa55);
    try again();
    try expectEqual(@as(u64, 64), vol.base);

    n = format(.exfat, 128);
    disk = .{ .data = store[0 .. (128 + n + 40) * 512] };
    store[446 + 4] = 0xee;
    w32(446 + 8, 1);
    w16(510, 0xaa55);
    @memcpy(store[512..][0..8], "EFI PART");
    w64(512 + 72, 2);
    w32(512 + 80, 128);
    w32(512 + 84, 128);
    const other = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    @memcpy(store[1024..][0..16], &other);
    w64(1024 + 32, 40);
    w64(1024 + 40, 100);
    // EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, as it lies on disk
    @memcpy(store[1024 + 128 ..][0..16], &[16]u8{ 0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7 });
    w64(1024 + 128 + 32, 128);
    w64(1024 + 128 + 40, 128 + n - 1);
    try again();
    try expect(vol.base == 128 and vol.kind == .exfat);
    try expectError(error.NotSupported, Volume.open(&disk, disk.data.len / 512, mem, other, &vol));
    try std.testing.expectEqualStrings("it is a Galaxy disk", vol.why);
    try expectEqual(@as(u64, 0), disk.writes);
}

test "nonsense on the card never does more than an error" {
    var rng = std.Random.DefaultPrng.init(7);
    const random = rng.random();
    for ([_]Shape{ .fat16, .exfat }) |s| {
        try mount(s);
        var sub = try vol.makeFolder(&vol.root, "folder", T0);
        _ = try writeFile(&sub, "a file with a name.txt", 5000, 1);
        _ = try writeFile(&vol.root, "b", 5000, 1);
        try vol.finish();
        const size = @min(disk.data.len, shadow.len);
        @memcpy(shadow[0..size], store[0..size]);
        const hot: usize = @intCast((vol.data_at + 40) * 512);
        for (0..3000) |_| {
            @memcpy(store[0..hot], shadow[0..hot]);
            for (0..random.intRangeAtMost(usize, 1, 12)) |_| {
                const at = if (random.boolean()) random.uintLessThan(usize, 512) else random.uintLessThan(usize, hot);
                store[at] = random.int(u8);
            }
            again() catch continue;
            // (reading what is there, then a change, which may fail)
            _ = visit(&vol.root, 0) catch {};
            _ = writeFile(&vol.root, "new", 3000, 1) catch {};
            vol.finish() catch {};
        }
    }
}
fn visit(dir: *const fat.Dir, depth: usize) !void {
    var walk = vol.list(dir);
    var e: fat.Entry = undefined;
    var n: usize = 0;
    while (try walk.next(&e)) : (n += 1) {
        if (n > 200) return;
        if (e.folder) {
            if (depth < 3) visit(&.{ .data = e.data, .own = e.place, .parent = dir.data }, depth + 1) catch {};
            continue;
        }
        var cur: fat.Cursor = .{};
        var buf: [4096]u8 = undefined;
        vol.read(e.data, 0, &buf, &cur) catch {};
        vol.read(e.data, e.data.size / 512 * 512, &buf, &cur) catch {};
    }
}

test "the biggest FAT32 file is one byte less than 4 GiB" {
    try mount(.fat32);
    var w = vol.writer();
    w.size = 0xfffffe00;
    const zero: [512]u8 = @splat(0);
    try expectError(error.Full, w.add(&zero, 512));
}
