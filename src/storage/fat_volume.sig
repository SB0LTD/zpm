//! FAT16, FAT32 and exFAT volumes: what cameras, phones and other computers
//! put on SD cards and USB sticks. Directories are listed entry by entry;
//! files are read by position; files and folders are created, replaced,
//! moved and deleted. A disk is never formatted or repaired.
//!
//! What a write interrupted half-way leaves: new contents go to free space
//! and are complete, with their allocation, before any directory entry names
//! them, and an old file's space is freed only after its entry is gone. The
//! volume carries its "in use" mark from the first write until `finish`.
//!
//! Formats: Microsoft's "FAT File System Specification" (FAT: General
//! Overview of On-Disk Format, 1.03) and "exFAT file system specification".
const std = @import("std");

pub const Error = error{
    /// The device did not read or write.
    Device,
    /// No FAT16, FAT32 or exFAT volume (`why` says more).
    NotSupported,
    /// The volume contradicts itself.
    Damaged,
    Full,
    Exists,
    NotFound,
    /// A name this format cannot hold.
    BadName,
    ReadOnly,
};

pub const Kind = enum { fat16, fat32, exfat };

/// Memory a volume works in, from the caller; `upcase` is only used by exFAT.
pub const Memory = struct {
    fat: *align(8) [WINDOW]u8,
    bitmap: *align(8) [WINDOW]u8,
    dir: *align(8) [WINDOW]u8,
    upcase: *[65536]u16,
    pub const WINDOW = 32 * 1024;
};
const WINDOW_SECTORS = Memory.WINDOW / 512;

/// Longest name, in UTF-8.
pub const NAME_MAX = 255;

/// Where a file's bytes are.
pub const Data = struct {
    first: u32 = 0,
    size: u64 = 0,
    /// Bytes ever written: the rest up to `size` read as zeros (exFAT).
    valid: u64 = 0,
    /// Its clusters follow each other and no chain names them (exFAT).
    contiguous: bool = false,
};

/// One 32-byte slot of a directory.
pub const Slot = struct {
    cluster: u32 = 0,
    /// Sector within the cluster (within the whole area for FAT16's root).
    sector: u32 = 0,
    entry: u8 = 0,
    /// Clusters passed so far.
    passed: u32 = 0,
};

/// The slots of one file or folder.
pub const Place = struct { at: Slot = .{}, count: u8 = 0 };

pub const Dir = struct {
    data: Data = .{},
    /// Its own entry, and the folder that holds it (exFAT keeps a folder's
    /// size there). Null for the root.
    own: ?Place = null,
    parent: Data = .{},
};

pub const Entry = struct {
    name_buf: [NAME_MAX]u8 = undefined,
    name_len: u16 = 0,
    folder: bool = false,
    read_only: bool = false,
    hidden: bool = false,
    /// Seconds since 1970, in the volume's local time.
    time: i64 = 0,
    data: Data = .{},
    place: Place = .{},

    pub fn name(e: *const Entry) []const u8 {
        return e.name_buf[0..e.name_len];
    }
};

/// Where in a file's chain the last read ended.
pub const Cursor = struct { first: u32 = 0, index: u32 = 0, cluster: u32 = 0 };

/// `Dev`: read(sector, []u8) bool, write(sector, []const u8) bool,
/// flush() bool; 512-byte sectors.
pub fn Volume(comptime Dev: type) type {
    return struct {
        const Self = @This();

        dev: *Dev,
        mem: Memory,
        kind: Kind = .fat32,
        why: []const u8 = "",
        /// First sector and sectors of the volume on the device.
        base: u64 = 0,
        total: u64 = 0,
        spc: u32 = 0,
        fat_at: u64 = 0,
        fat_sectors: u32 = 0,
        fat_copies: u8 = 1,
        data_at: u64 = 0,
        clusters: u32 = 0,
        root: Dir = .{},
        root16_at: u64 = 0,
        root16_sectors: u32 = 0,
        info_at: u64 = 0,
        bitmap: Data = .{},
        label_buf: [36]u8 = undefined,
        label_len: u8 = 0,
        serial: u32 = 0,
        /// The volume said it was not closed properly before.
        was_dirty: bool = false,
        writing: bool = false,
        hint: u32 = 2,

        fat: Window = undefined,
        bits: Window = undefined,
        dir: Window = undefined,

        /// A stretch of sectors kept in memory, with what changed in it.
        const Window = struct {
            buf: *align(8) [Memory.WINDOW]u8,
            /// 0: nothing (sector 0 is never in a window).
            at: u64 = 0,
            sectors: u32 = 0,
            dirty_from: u32 = 0,
            dirty_to: u32 = 0,
        };

        // ── Finding the volume ──────────────────────────────────────────

        /// The first volume on a device of `sectors`, by partition table or
        /// on the bare device. A GPT disk with a partition of type
        /// `leave_alone` is refused as a whole.
        pub fn open(dev: *Dev, sectors: u64, mem: Memory, leave_alone: ?[16]u8, self: *Self) Error!void {
            self.* = .{ .dev = dev, .mem = mem };
            self.fat = .{ .buf = mem.fat };
            self.bits = .{ .buf = mem.bitmap };
            self.dir = .{ .buf = mem.dir };
            self.why = "it holds no format Galaxy reads (FAT16, FAT32 or exFAT)";
            var s: [512]u8 = undefined;
            try self.readRaw(0, &s);
            if (self.boot(&s, 0, sectors)) |_| return self.opened() else |err| if (err != error.NotSupported) return err;
            if (s[510] != 0x55 or s[511] != 0xaa) return error.NotSupported;
            for (0..4) |i| if (s[446 + 16 * i + 4] == 0xee) return self.openGpt(sectors, leave_alone);
            for (0..4) |i| {
                const p = s[446 + 16 * i ..][0..16];
                const at: u64 = rd32(p, 8);
                const n: u64 = rd32(p, 12);
                switch (p[4]) {
                    0x04, 0x06, 0x07, 0x0b, 0x0c, 0x0e => {},
                    else => continue,
                }
                if (at == 0 or n == 0 or at >= sectors) continue;
                var b: [512]u8 = undefined;
                try self.readRaw(at, &b);
                if (self.boot(&b, at, @min(n, sectors - at))) |_| return self.opened() else |err| if (err != error.NotSupported) return err;
            }
            return error.NotSupported;
        }

        fn openGpt(self: *Self, sectors: u64, leave_alone: ?[16]u8) Error!void {
            var h: [512]u8 = undefined;
            try self.readRaw(1, &h);
            const table = rd64(&h, 72);
            const count = rd32(&h, 80);
            const size = rd32(&h, 84);
            if (!std.mem.eql(u8, h[0..8], "EFI PART") or size != 128 or count == 0 or count > 1024 or table < 2 or table >= sectors) return error.NotSupported;
            const basic = [16]u8{ 0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7 };
            var found: [4][2]u64 = undefined;
            var n: usize = 0;
            var s: [512]u8 = undefined;
            for (0..count) |i| {
                if (i % 4 == 0) try self.readRaw(table + i / 4, &s);
                const e = s[(i % 4) * 128 ..][0..128];
                if (leave_alone) |t| if (std.mem.eql(u8, e[0..16], &t)) {
                    self.why = "it is a Galaxy disk";
                    return error.NotSupported;
                };
                const from = rd64(e, 32);
                const to = rd64(e, 40);
                if (n < found.len and std.mem.eql(u8, e[0..16], &basic) and from > 1 and to >= from and to < sectors) {
                    found[n] = .{ from, to - from + 1 };
                    n += 1;
                }
            }
            for (found[0..n]) |p| {
                try self.readRaw(p[0], &s);
                if (self.boot(&s, p[0], p[1])) |_| return self.opened() else |err| if (err != error.NotSupported) return err;
            }
            return error.NotSupported;
        }

        /// Reads a boot sector; NotSupported when it is not one.
        fn boot(self: *Self, b: *const [512]u8, at: u64, sectors: u64) Error!void {
            if (b[510] != 0x55 or b[511] != 0xaa) return error.NotSupported;
            self.base = at;
            if (std.mem.eql(u8, b[3..11], "EXFAT   ")) {
                self.kind = .exfat;
                if (b[108] != 9) {
                    self.why = "its sectors are not 512 bytes";
                    return error.NotSupported;
                }
                if (b[109] > 16 or b[110] < 1 or b[110] > 2) return error.Damaged;
                self.total = rd64(b, 72);
                self.spc = @as(u32, 1) << @intCast(b[109]);
                // (two FATs only on transactional volumes, with their own rules)
                if (b[110] != 1) return error.NotSupported;
                self.fat_copies = 1;
                self.fat_at = at + rd32(b, 80);
                self.fat_sectors = rd32(b, 84);
                self.data_at = at + rd32(b, 88);
                self.clusters = rd32(b, 92);
                self.root = .{ .data = .{ .first = rd32(b, 96) } };
                self.serial = rd32(b, 100);
                self.was_dirty = b[106] & 2 != 0;
            } else {
                const spc = b[13];
                const reserved = rd16(b, 14);
                if (rd16(b, 11) != 512 or spc == 0 or !std.math.isPowerOfTwo(spc) or reserved == 0 or b[16] < 1 or b[16] > 2) return error.NotSupported;
                if (b[0] != 0xeb and b[0] != 0xe9) return error.NotSupported;
                self.spc = spc;
                self.fat_copies = b[16];
                self.fat_at = at + reserved;
                self.fat_sectors = if (rd16(b, 22) != 0) rd16(b, 22) else rd32(b, 36);
                self.total = if (rd16(b, 19) != 0) rd16(b, 19) else rd32(b, 32);
                self.root16_at = self.fat_at + @as(u64, self.fat_sectors) * self.fat_copies;
                self.root16_sectors = (@as(u32, rd16(b, 17)) * 32 + 511) / 512;
                self.data_at = self.root16_at + self.root16_sectors;
                const used = self.data_at - at;
                if (self.fat_sectors == 0 or self.total <= used) return error.NotSupported;
                const n = (self.total - used) / spc;
                if (n > 0x0ffffff4) return error.Damaged;
                self.clusters = @intCast(n);
                if (n < 4085) {
                    self.why = "it is FAT12, which Galaxy does not read";
                    return error.NotSupported;
                }
                if (rd16(b, 22) != 0) {
                    if (n >= 65525) return error.Damaged;
                    self.kind = .fat16;
                    self.serial = rd32(b, 39);
                } else {
                    if (rd16(b, 42) != 0) return error.NotSupported;
                    self.kind = .fat32;
                    self.root = .{ .data = .{ .first = rd32(b, 44) } };
                    self.serial = rd32(b, 67);
                    // (one FAT in use and not the first: nobody makes these)
                    if (b[40] & 0x80 != 0) {
                        if (b[40] & 0xf != 0) return error.NotSupported;
                        self.fat_copies = 1;
                    }
                    const info = rd16(b, 48);
                    if (info != 0 and info != 0xffff and info < reserved) self.info_at = at + info;
                }
            }
            const per: u64 = if (self.kind == .fat16) 256 else 128;
            if (self.total > sectors or self.clusters == 0 or @as(u64, self.fat_sectors) * per < @as(u64, self.clusters) + 2 or
                self.data_at < self.fat_at + @as(u64, self.fat_sectors) * self.fat_copies or
                self.data_at + @as(u64, self.clusters) * self.spc > at + self.total) return error.Damaged;
            if (self.kind != .fat16 and !self.valid(self.root.data.first)) return error.Damaged;
        }

        /// What the root says about the volume.
        fn opened(self: *Self) Error!void {
            self.why = "";
            switch (self.kind) {
                .fat16 => self.was_dirty = try self.link(1) & 0x8000 == 0,
                .fat32 => self.was_dirty = try self.link(1) & 0x08000000 == 0,
                .exfat => {},
            }
            var upcase: Data = .{};
            var walk = self.list(&self.root);
            while (try walk.slot()) |e| {
                if (e[0] == 0) break;
                if (self.kind == .exfat) switch (e[0]) {
                    0x81 => if (e[1] & 1 == 0) {
                        self.bitmap = .{ .first = rd32(e, 20), .size = rd64(e, 24), .valid = rd64(e, 24) };
                    },
                    0x82 => upcase = .{ .first = rd32(e, 20), .size = rd64(e, 24), .valid = rd64(e, 24) },
                    0x83 => {
                        var u: [11]u16 = undefined;
                        const n = @min(e[1], 11);
                        for (u[0..n], 0..) |*c, i| c.* = rd16(e, 2 + 2 * i);
                        self.label_len = @intCast(utf8(u[0..n], &self.label_buf) orelse 0);
                    },
                    else => {},
                } else if (e[0] != 0xe5 and e[11] & 0x3f != 0x0f and e[11] & 0x08 != 0) {
                    const t = std.mem.trimEnd(u8, e[0..11], " ");
                    for (t, 0..) |c, i| self.label_buf[i] = if (c < 0x20 or c > 0x7e) '_' else c;
                    self.label_len = @intCast(t.len);
                }
                if (!try walk.advance()) break;
            }
            if (self.kind != .exfat) return;
            if (self.bitmap.first == 0 or self.bitmap.size < (@as(u64, self.clusters) + 7) / 8 or !self.valid(upcase.first)) return error.Damaged;
            try self.readUpcase(upcase);
        }

        /// exFAT's own table of capital letters: 0xffff and a count stand
        /// for that many letters that are their own capitals.
        fn readUpcase(self: *Self, table: Data) Error!void {
            for (self.mem.upcase, 0..) |*u, i| u.* = @intCast(i);
            if (table.size == 0 or table.size % 2 != 0 or table.size > 131072) return error.Damaged;
            var s: [512]u8 = undefined;
            var cur: Cursor = .{};
            var letter: usize = 0;
            var skip = false;
            var at: u64 = 0;
            while (at < table.size) : (at += 2) {
                if (at % 512 == 0) try self.read(table, at, &s, &cur);
                const v = rd16(&s, @intCast(at % 512));
                if (skip) {
                    letter += v;
                    skip = false;
                } else if (v == 0xffff) {
                    skip = true;
                } else {
                    if (letter > 0xffff) return error.Damaged;
                    self.mem.upcase[letter] = v;
                    letter += 1;
                }
            }
        }

        pub fn label(self: *const Self) []const u8 {
            return self.label_buf[0..self.label_len];
        }
        pub fn clusterBytes(self: *const Self) u64 {
            return @as(u64, self.spc) * 512;
        }
        pub fn bytes(self: *const Self) u64 {
            return @as(u64, self.clusters) * self.clusterBytes();
        }

        // ── Sectors and windows ─────────────────────────────────────────

        fn readRaw(self: *Self, sector: u64, buf: []u8) Error!void {
            if (!self.dev.read(sector, buf)) return error.Device;
        }
        fn writeRaw(self: *Self, sector: u64, buf: []const u8) Error!void {
            if (!self.dev.write(sector, buf)) return error.Device;
        }

        /// The 512 bytes of `sector` in window `w`, which moves there.
        fn load(self: *Self, w: *Window, sector: u64) Error!*[512]u8 {
            if (sector <= self.base or sector >= self.base + self.total) return error.Damaged;
            if (w.at == 0 or sector < w.at or sector >= w.at + w.sectors) {
                try self.store(w);
                const n: u32 = @intCast(@min(WINDOW_SECTORS, self.base + self.total - sector));
                w.at = 0;
                try self.readRaw(sector, w.buf[0 .. @as(usize, n) * 512]);
                w.at = sector;
                w.sectors = n;
            }
            return w.buf[@intCast((sector - w.at) * 512)..][0..512];
        }

        fn changed(w: *Window, sector: u64) void {
            const i: u32 = @intCast(sector - w.at);
            if (w.dirty_from == w.dirty_to) {
                w.dirty_from = i;
                w.dirty_to = i + 1;
            } else {
                w.dirty_from = @min(w.dirty_from, i);
                w.dirty_to = @max(w.dirty_to, i + 1);
            }
        }

        fn store(self: *Self, w: *Window) Error!void {
            if (w.dirty_from == w.dirty_to) return;
            const part = w.buf[@as(usize, w.dirty_from) * 512 .. @as(usize, w.dirty_to) * 512];
            try self.writeRaw(w.at + w.dirty_from, part);
            if (w == &self.fat and self.fat_copies == 2) try self.writeRaw(w.at + w.dirty_from + self.fat_sectors, part);
            w.dirty_from = 0;
            w.dirty_to = 0;
        }

        // ── Clusters ────────────────────────────────────────────────────

        fn valid(self: *const Self, cluster: u32) bool {
            return cluster >= 2 and cluster - 2 < self.clusters;
        }
        fn sectorOf(self: *const Self, cluster: u32) u64 {
            return self.data_at + @as(u64, cluster - 2) * self.spc;
        }

        fn link(self: *Self, cluster: u32) Error!u32 {
            const per: u32 = if (self.kind == .fat16) 256 else 128;
            const s = try self.fatSector(cluster / per);
            return switch (self.kind) {
                .fat16 => rd16(s, (cluster % per) * 2),
                .fat32 => rd32(s, (cluster % per) * 4) & 0x0fffffff,
                .exfat => rd32(s, (cluster % per) * 4),
            };
        }

        /// (the window must not reach into the second copy)
        fn fatSector(self: *Self, i: u32) Error!*[512]u8 {
            const w = &self.fat;
            const sector = self.fat_at + i;
            const s = try self.load(w, sector);
            if (w.at + w.sectors > self.fat_at + self.fat_sectors) w.sectors = @intCast(self.fat_at + self.fat_sectors - w.at);
            return s;
        }

        fn setLink(self: *Self, cluster: u32, value: u32) Error!void {
            const per: u32 = if (self.kind == .fat16) 256 else 128;
            const s = try self.fatSector(cluster / per);
            switch (self.kind) {
                .fat16 => std.mem.writeInt(u16, s[(cluster % per) * 2 ..][0..2], @truncate(value), .little),
                .fat32 => wr32(s, (cluster % per) * 4, (rd32(s, (cluster % per) * 4) & 0xf0000000) | (value & 0x0fffffff)),
                .exfat => wr32(s, (cluster % per) * 4, value),
            }
            changed(&self.fat, self.fat_at + cluster / per);
        }

        /// The cluster after `cluster`, or null at the chain's end.
        fn next(self: *Self, cluster: u32) Error!?u32 {
            const v = try self.link(cluster);
            if (self.valid(v)) return v;
            const end: u32 = switch (self.kind) {
                .fat16 => 0xfff8,
                .fat32 => 0x0ffffff8,
                .exfat => 0xffffffff,
            };
            if (v >= end) return null;
            return error.Damaged;
        }

        fn after(self: *Self, d: Data, cluster: u32) Error!?u32 {
            if (!d.contiguous) return self.next(cluster);
            const count = (d.size + self.clusterBytes() - 1) / self.clusterBytes();
            if (cluster - d.first + 1 >= count) return null;
            if (!self.valid(cluster + 1)) return error.Damaged;
            return cluster + 1;
        }

        fn bitSector(self: *Self, cluster: u32) Error!*[512]u8 {
            // (the bitmap's own clusters follow each other on every volume
            // seen; a chain is followed all the same)
            const byte = (cluster - 2) / 8;
            var c = self.bitmap.first;
            for (0..byte / self.clusterBytes()) |_| c = (try self.next(c)) orelse return error.Damaged;
            if (!self.valid(c)) return error.Damaged;
            return self.load(&self.bits, self.sectorOf(c) + (byte % self.clusterBytes()) / 512);
        }

        fn isFree(self: *Self, cluster: u32) Error!bool {
            if (self.kind != .exfat) return try self.link(cluster) == 0;
            const s = try self.bitSector(cluster);
            const i = cluster - 2;
            return (s[(i / 8) % 512] >> @intCast(i % 8)) & 1 == 0;
        }

        fn setUsed(self: *Self, cluster: u32, used: bool) Error!void {
            if (self.kind != .exfat) return;
            const s = try self.bitSector(cluster);
            const i = cluster - 2;
            const m = @as(u8, 1) << @intCast(i % 8);
            if (used) s[(i / 8) % 512] |= m else s[(i / 8) % 512] &= ~m;
            changed(&self.bits, self.bits.at + (@intFromPtr(s) - @intFromPtr(self.bits.buf)) / 512);
        }

        /// A free cluster, taken as the end of a chain and linked after
        /// `last` (0: a new chain). The one after `last` when it is free.
        fn take(self: *Self, last: u32) Error!u32 {
            var c = if (last != 0) last + 1 else self.hint;
            for (0..self.clusters) |_| {
                if (!self.valid(c)) c = 2;
                if (try self.isFree(c)) {
                    try self.setUsed(c, true);
                    try self.setLink(c, 0xffffffff);
                    if (last != 0) try self.setLink(last, c);
                    self.hint = c + 1;
                    return c;
                }
                c += 1;
            }
            return error.Full;
        }

        fn free(self: *Self, d: Data) Error!void {
            if (d.first == 0) return;
            var c = d.first;
            for (0..self.clusters) |_| {
                if (!self.valid(c)) return error.Damaged;
                const n = try self.after(d, c);
                if (!d.contiguous) try self.setLink(c, 0);
                try self.setUsed(c, false);
                self.hint = @min(self.hint, c);
                c = n orelse return;
            }
            return error.Damaged;
        }

        // ── Reading files ───────────────────────────────────────────────

        /// Fills `out` (whole sectors) from byte `at` (a sector's start);
        /// past the end it is zeros.
        pub fn read(self: *Self, d: Data, at: u64, out: []u8, cur: *Cursor) Error!void {
            std.debug.assert(at % 512 == 0 and out.len % 512 == 0);
            const unit = self.clusterBytes();
            const written = (@min(d.valid, d.size) + 511) / 512 * 512;
            var done: usize = 0;
            while (done < out.len) {
                const pos = at + done;
                if (pos >= written) break;
                const index: u32 = @intCast(pos / unit);
                var c = try self.seek(d, index, cur);
                const start = self.sectorOf(c) + (pos % unit) / 512;
                var n: u64 = unit - pos % unit;
                const want = @min(out.len - done, written - pos);
                // (clusters in a row are one transfer)
                while (n < want) {
                    const following = (try self.after(d, c)) orelse return error.Damaged;
                    if (following != c + 1) break;
                    c = following;
                    cur.* = .{ .first = d.first, .index = cur.index + 1, .cluster = c };
                    n += unit;
                }
                const k: usize = @intCast(@min(n, want));
                try self.readRaw(start, out[done..][0..k]);
                done += k;
            }
            @memset(out[done..], 0);
            const end = @min(d.valid, d.size);
            if (at + done > end and done > 0) @memset(out[@intCast(end - at)..], 0);
        }

        fn seek(self: *Self, d: Data, index: u32, cur: *Cursor) Error!u32 {
            if (!self.valid(d.first)) return error.Damaged;
            if (d.contiguous) {
                const c = @as(u64, d.first) + index;
                if (c > 0xffffffff or !self.valid(@intCast(c))) return error.Damaged;
                cur.* = .{ .first = d.first, .index = index, .cluster = @intCast(c) };
                return @intCast(c);
            }
            if (cur.first != d.first or cur.cluster == 0 or index < cur.index) cur.* = .{ .first = d.first, .index = 0, .cluster = d.first };
            while (cur.index < index) {
                cur.cluster = (try self.next(cur.cluster)) orelse return error.Damaged;
                cur.index += 1;
            }
            return cur.cluster;
        }

        // ── Directories ─────────────────────────────────────────────────

        pub fn list(self: *Self, dir: *const Dir) Walk {
            return .{ .volume = self, .dir = dir.data, .at = .{ .cluster = dir.data.first } };
        }

        pub const Walk = struct {
            volume: *Self,
            dir: Data,
            at: Slot,

            fn sector(w: *const Walk) u64 {
                const v = w.volume;
                return if (w.at.cluster == 0) v.root16_at + w.at.sector else v.sectorOf(w.at.cluster) + w.at.sector;
            }

            fn slot(w: *Walk) Error!?*[32]u8 {
                if (w.at.entry == END) return null;
                const v = w.volume;
                if (if (w.at.cluster == 0) v.kind != .fat16 or w.dir.first != 0 else !v.valid(w.at.cluster)) return error.Damaged;
                const s = try v.load(&v.dir, w.sector());
                return s[@as(usize, w.at.entry) * 32 ..][0..32];
            }

            /// `at.entry` when the directory's last slot has been passed.
            const END = 16;

            /// To the next slot; false after the directory's last.
            fn advance(w: *Walk) Error!bool {
                const v = w.volume;
                if (w.at.entry == END) return false;
                if (w.at.entry < 15) {
                    w.at.entry += 1;
                    return true;
                }
                if (w.at.cluster == 0) {
                    if (w.at.sector + 1 >= v.root16_sectors) return false;
                    w.at = .{ .sector = w.at.sector + 1 };
                    return true;
                }
                if (w.at.sector + 1 < v.spc) {
                    w.at.sector += 1;
                    w.at.entry = 0;
                    return true;
                }
                const n = (try v.after(w.dir, w.at.cluster)) orelse return false;
                // (longer than any directory may be: a loop)
                const limit: u64 = if (v.kind == .exfat) 256 << 20 else 2 << 20;
                if ((@as(u64, w.at.passed) + 1) * v.clusterBytes() > limit) return error.Damaged;
                w.at = .{ .cluster = n, .passed = w.at.passed + 1 };
                return true;
            }

            /// The next file or folder into `out`; false at the end. Entries
            /// that contradict themselves are passed over.
            pub fn next(w: *Walk, out: *Entry) Error!bool {
                return if (w.volume.kind == .exfat) w.nextEx(out) else w.nextFat(out);
            }

            fn nextFat(w: *Walk, out: *Entry) Error!bool {
                var long: [260]u16 = undefined;
                var expect: u8 = 0; // the piece that must come now
                var pieces: u8 = 0;
                var sum: u8 = 0;
                var start = w.at;
                while (try w.slot()) |e| {
                    if (e[0] == 0) return false;
                    const here = w.at;
                    if (e[0] == 0xe5) {
                        pieces = 0;
                    } else if (e[11] & 0x3f == 0x0f) {
                        const n = e[0] & 0x1f;
                        if (e[0] & 0x40 != 0) {
                            pieces = if (n >= 1 and n <= 20) n else 0;
                            expect = n;
                            sum = e[13];
                            start = here;
                        }
                        if (pieces != 0 and n == expect and e[13] == sum and expect > 0) {
                            for (long_at, 0..) |at, i| long[(@as(usize, n) - 1) * 13 + i] = rd16(e, at);
                            expect -= 1;
                        } else pieces = 0;
                    } else if (e[11] & 0x08 != 0) {
                        pieces = 0; // (the label)
                    } else {
                        const whole = pieces != 0 and expect == 0 and sum == shortSum(e[0..11]);
                        const count: u8 = if (whole) pieces + 1 else 1;
                        if (!whole) start = here;
                        out.* = .{
                            .folder = e[11] & 0x10 != 0,
                            .read_only = e[11] & 1 != 0,
                            .hidden = e[11] & 2 != 0,
                            .time = fromDos(rd16(e, 24), rd16(e, 22), 0),
                            .place = .{ .at = start, .count = count },
                        };
                        out.data = .{ .first = rd16(e, 26), .size = rd32(e, 28), .valid = rd32(e, 28) };
                        if (w.volume.kind == .fat32) out.data.first |= @as(u32, rd16(e, 20) & 0x0fff) << 16;
                        var ok = e[0] != '.' and (!out.folder or out.data.first != 0);
                        if (whole) {
                            var n: usize = 0;
                            while (n < @as(usize, pieces) * 13 and long[n] != 0) n += 1;
                            if (utf8(long[0..n], &out.name_buf)) |len| out.name_len = @intCast(len) else ok = false;
                        } else out.name_len = @intCast(shortText(e, &out.name_buf));
                        pieces = 0;
                        if (ok and out.name_len > 0 and usable(out.name())) {
                            if (!try w.advance()) w.at.entry = END;
                            return true;
                        }
                    }
                    if (!try w.advance()) return false;
                }
                return false;
            }

            fn nextEx(w: *Walk, out: *Entry) Error!bool {
                while (try w.slot()) |e| {
                    if (e[0] == 0) return false;
                    if (e[0] == 0x85) {
                        const at = w.at;
                        if (try w.setEx(e.*, out)) {
                            out.place.at = at;
                            return true;
                        }
                        w.at = at; // (not a whole one: on from the next slot)
                    }
                    if (!try w.advance()) return false;
                }
                return false;
            }

            /// The entry set that starts with `file`, the slot `w` is on.
            /// Leaves `w` after it.
            fn setEx(w: *Walk, file: [32]u8, out: *Entry) Error!bool {
                const v = w.volume;
                const more = file[1];
                if (more < 2 or more > 18) return false;
                out.* = .{
                    .folder = file[4] & 0x10 != 0,
                    .read_only = file[4] & 1 != 0,
                    .hidden = file[4] & 2 != 0,
                    .time = fromDos(rd16(&file, 14), rd16(&file, 12), file[21]),
                    .place = .{ .count = more + 1 },
                };
                var sum = setSum(0, &file, true);
                var units: [256]u16 = undefined;
                var chars: usize = 0;
                var got: usize = 0;
                for (1..@as(usize, more) + 1) |i| {
                    if (!try w.advance()) return false;
                    const e = (try w.slot()).?;
                    sum = setSum(sum, e, false);
                    if (i == 1) {
                        if (e[0] != 0xc0) return false;
                        chars = e[3];
                        out.data = .{ .first = rd32(e, 20), .size = rd64(e, 24), .valid = rd64(e, 8), .contiguous = e[1] & 2 != 0 };
                        if (out.data.valid > out.data.size) return false;
                    } else if (e[0] == 0xc1 and got < chars) {
                        for (0..@min(15, chars - got)) |k| units[got + k] = rd16(e, 2 + 2 * k);
                        got += @min(15, chars - got);
                    }
                }
                if (sum != rd16(&file, 2) or chars == 0 or got != chars) return false;
                if (out.data.size > v.bytes() or (out.folder and out.data.first == 0)) return false;
                const n = utf8(units[0..chars], &out.name_buf) orelse return false;
                out.name_len = @intCast(n);
                if (!usable(out.name())) return false;
                if (!try w.advance()) w.at.entry = END;
                return true;
            }
        };

        /// Whether a folder has no entry at all: also none that `next`
        /// passes over (only then may it be removed).
        pub fn isEmpty(self: *Self, dir: *const Dir) Error!bool {
            var walk = self.list(dir);
            while (try walk.slot()) |e| {
                if (e[0] == 0) return true;
                const used = if (self.kind == .exfat) e[0] & 0x80 != 0 else e[0] != 0xe5 and e[0] != '.' and (e[11] & 0x08 == 0 or e[11] & 0x3f == 0x0f);
                if (used) return false;
                if (!try walk.advance()) return true;
            }
            return true;
        }

        /// The entry of `name` in `dir`, capitals or not.
        pub fn find(self: *Self, dir: *const Dir, name: []const u8, out: *Entry) Error!bool {
            var walk = self.list(dir);
            while (try walk.next(out)) if (self.same(out.name(), name)) return true;
            return false;
        }

        fn same(self: *Self, a: []const u8, b: []const u8) bool {
            var x: [NAME_MAX]u16 = undefined;
            var y: [NAME_MAX]u16 = undefined;
            const n = utf16(a, &x) orelse return false;
            const m = utf16(b, &y) orelse return false;
            if (n != m) return false;
            for (x[0..n], y[0..m]) |p, q| if (self.capital(p) != self.capital(q)) return false;
            return true;
        }

        fn capital(self: *const Self, c: u16) u16 {
            if (self.kind == .exfat) return self.mem.upcase[c];
            return switch (c) {
                'a'...'z', 0xe0...0xf6, 0xf8...0xfe, 0x3b1...0x3c1, 0x3c3...0x3c9, 0x430...0x44f => c - 32,
                0x450...0x45f => c - 80,
                0xff => 0x178,
                0x100...0x12f, 0x132...0x137, 0x14a...0x177, 0x460...0x481, 0x48a...0x4bf, 0x4d0...0x52f, 0x1e00...0x1e95, 0x1ea0...0x1eff => c & ~@as(u16, 1),
                else => c,
            };
        }

        // ── Writing ─────────────────────────────────────────────────────

        /// Before the first change: the volume's "in use" mark.
        fn begin(self: *Self) Error!void {
            if (self.writing) return;
            self.writing = true;
            try self.mark(false);
            if (self.info_at == 0) return;
            // (the free count is no longer known: computed by who needs it)
            var s: [512]u8 = undefined;
            try self.readRaw(self.info_at, &s);
            if (rd32(&s, 0) != 0x41615252 or rd32(&s, 484) != 0x61417272) return;
            wr32(&s, 488, 0xffffffff);
            wr32(&s, 492, 0xffffffff);
            try self.writeRaw(self.info_at, &s);
        }

        fn mark(self: *Self, clean: bool) Error!void {
            if (self.was_dirty) return; // (somebody else's mark: left)
            switch (self.kind) {
                .fat16, .fat32 => {
                    const bit: u32 = if (self.kind == .fat16) 0x8000 else 0x08000000;
                    const v = try self.link(1);
                    try self.setLink(1, if (clean) v | bit else v & ~bit);
                    try self.store(&self.fat);
                },
                .exfat => {
                    var s: [512]u8 = undefined;
                    try self.readRaw(self.base, &s);
                    if (clean) s[106] &= ~@as(u8, 2) else s[106] |= 2;
                    s[112] = 0xff; // (percent in use: not known)
                    try self.writeRaw(self.base, &s);
                },
            }
        }

        /// Everything so far onto the device.
        pub fn sync(self: *Self) Error!void {
            try self.store(&self.fat);
            try self.store(&self.bits);
            try self.store(&self.dir);
        }

        /// All changes are done: on the device, and the mark gone.
        pub fn finish(self: *Self) Error!void {
            if (!self.writing) return;
            try self.sync();
            try self.mark(true);
            if (!self.dev.flush()) return error.Device;
            self.writing = false;
        }

        /// New contents, before any entry names them.
        pub const Writer = struct {
            volume: *Self,
            first: u32 = 0,
            last: u32 = 0,
            /// Sectors used of the last cluster.
            filled: u32 = 0,
            size: u64 = 0,

            /// `data`: whole sectors (the end padded by the caller), of which
            /// `counted` bytes belong to the file.
            pub fn add(w: *Writer, data: []const u8, counted: usize) Error!void {
                std.debug.assert(data.len % 512 == 0 and counted <= data.len and w.size % 512 == 0);
                const v = w.volume;
                if (v.kind != .exfat and w.size + counted > 0xffffffff) return error.Full;
                try v.begin();
                var done: usize = 0;
                while (done < data.len) {
                    if (w.last == 0 or w.filled == v.spc) {
                        const c = try v.take(w.last);
                        if (w.first == 0) w.first = c;
                        w.last = c;
                        w.filled = 0;
                    }
                    const at = v.sectorOf(w.last) + w.filled;
                    var n: u64 = @as(u64, v.spc - w.filled) * 512;
                    w.filled = v.spc;
                    // (clusters in a row are one transfer)
                    while (n < data.len - done) {
                        const c = try v.take(w.last);
                        const before = w.last;
                        w.last = c;
                        w.filled = 0;
                        if (c != before + 1) break;
                        w.filled = v.spc;
                        n += v.clusterBytes();
                    }
                    const k: usize = @intCast(@min(n, data.len - done));
                    if (n > data.len - done) w.filled = v.spc - @as(u32, @intCast((n - k) / 512));
                    try v.writeRaw(at, data[done..][0..k]);
                    done += k;
                }
                w.size += counted;
            }

            pub fn result(w: *const Writer) Data {
                return .{ .first = w.first, .size = w.size, .valid = w.size };
            }

            /// Not wanted after all: its space is free again.
            pub fn abandon(w: *Writer) void {
                w.volume.free(.{ .first = w.first }) catch {};
                w.* = .{ .volume = w.volume };
            }
        };

        pub fn writer(self: *Self) Writer {
            return .{ .volume = self };
        }

        /// A new entry for contents already written (`time`: seconds since
        /// 1970 as `Entry.time`). `dir` may grow.
        pub fn create(self: *Self, dir: *Dir, name: []const u8, d: Data, folder: bool, time: i64) Error!Place {
            return self.createBeside(dir, name, d, folder, time, null);
        }

        /// `old`: an entry that may have the same name, as it goes next.
        fn createBeside(self: *Self, dir: *Dir, name: []const u8, d: Data, folder: bool, time: i64, old: ?Place) Error!Place {
            var units: [NAME_MAX]u16 = undefined;
            const n = utf16(name, &units) orelse return error.BadName;
            if (!allowed(units[0..n])) return error.BadName;
            var there: Entry = undefined;
            if (try self.find(dir, name, &there) and !(old != null and std.meta.eql(there.place, old.?))) return error.Exists;
            try self.begin();
            var set: [21][32]u8 = undefined;
            const count = if (self.kind == .exfat) self.buildEx(&set, units[0..n], d, folder, time) else try self.buildFat(&set, dir, units[0..n], d, folder, time);
            const place = try self.room(dir, count);
            try self.sync(); // (contents and allocation before the name)
            try self.put(dir.data, place, set[0..count]);
            try self.store(&self.dir);
            return place;
        }

        /// The entry at `place` names other contents now; the old ones' space
        /// is free after it.
        pub fn replace(self: *Self, dir: *const Dir, place: Place, old: Data, d: Data, time: i64) Error!void {
            try self.begin();
            var set: [21][32]u8 = undefined;
            try self.fetch(dir.data, place, &set);
            self.describe(&set, place.count, d, false, time);
            try self.sync();
            try self.put(dir.data, place, set[0..place.count]);
            try self.store(&self.dir);
            try self.free(old);
        }

        /// The entry goes; with `d`, so does its contents' space.
        pub fn remove(self: *Self, dir: *const Dir, place: Place, d: ?Data) Error!void {
            try self.begin();
            var set: [21][32]u8 = undefined;
            try self.fetch(dir.data, place, &set);
            for (set[0..place.count]) |*e| if (self.kind == .exfat) {
                e[0] &= 0x7f;
            } else {
                e[0] = 0xe5;
            };
            try self.put(dir.data, place, set[0..place.count]);
            try self.store(&self.dir);
            if (d) |old| try self.free(old);
        }

        /// A new, empty folder.
        pub fn makeFolder(self: *Self, dir: *Dir, name: []const u8, time: i64) Error!Dir {
            try self.begin();
            const c = try self.take(0);
            const d = Data{ .first = c, .size = if (self.kind == .exfat) self.clusterBytes() else 0, .valid = if (self.kind == .exfat) self.clusterBytes() else 0 };
            errdefer self.free(.{ .first = c }) catch {};
            try self.clear(c);
            if (self.kind != .exfat) {
                const s = try self.load(&self.dir, self.sectorOf(c));
                for ([_][]const u8{ ".", ".." }, [_]u32{ c, self.nameless(dir.data.first) }, 0..) |dots, first, i| {
                    const e = s[i * 32 ..][0..32];
                    shortEntry(e, "           ".*, first, 0, true, time);
                    @memcpy(e[0..dots.len], dots);
                }
                changed(&self.dir, self.sectorOf(c));
            }
            const place = try self.create(dir, name, d, true, time);
            return .{ .data = d, .own = place, .parent = dir.data };
        }

        /// The same contents under another name or in another folder.
        pub fn move(self: *Self, from: *const Dir, place: Place, to: *Dir, name: []const u8, d: Data, folder: bool, time: i64) Error!Place {
            const there = try self.createBeside(to, name, d, folder, time, if (from.data.first == to.data.first) place else null);
            if (folder and self.kind != .exfat and from.data.first != to.data.first) {
                // (its ".." names the folder above)
                const s = try self.load(&self.dir, self.sectorOf(d.first));
                if (s[32] == '.' and s[33] == '.') {
                    const up = self.nameless(to.data.first);
                    std.mem.writeInt(u16, s[32 + 20 ..][0..2], @truncate(up >> 16), .little);
                    std.mem.writeInt(u16, s[32 + 26 ..][0..2], @truncate(up), .little);
                    changed(&self.dir, self.sectorOf(d.first));
                }
            }
            try self.remove(from, place, null);
            return there;
        }

        /// (the root is written as cluster 0 in "..")
        fn nameless(self: *const Self, first: u32) u32 {
            return if (first == self.root.data.first) 0 else first;
        }

        fn clear(self: *Self, cluster: u32) Error!void {
            // (what the directory window holds of it is out of date)
            try self.store(&self.dir);
            self.dir.at = 0;
            @memset(self.mem.dir, 0);
            var s: u32 = 0;
            while (s < self.spc) {
                const k = @min(self.spc - s, WINDOW_SECTORS);
                try self.writeRaw(self.sectorOf(cluster) + s, self.mem.dir[0 .. @as(usize, k) * 512]);
                s += k;
            }
        }

        /// `count` free slots in a row; the directory grows when it has none.
        fn room(self: *Self, dir: *Dir, count: usize) Error!Place {
            var walk = self.list(dir);
            var run: usize = 0;
            var start: Slot = undefined;
            var ended = false;
            var last = walk.at;
            while (try walk.slot()) |e| {
                last = walk.at;
                if (e[0] == 0) ended = true;
                if (ended or (if (self.kind == .exfat) e[0] & 0x80 == 0 else e[0] == 0xe5)) {
                    if (run == 0) start = walk.at;
                    run += 1;
                    if (run == count) {
                        // (past the old end: the slot after is the new end)
                        if (ended and try walk.advance()) {
                            const z = (try walk.slot()).?;
                            if (z[0] != 0) {
                                z[0] = 0;
                                changed(&self.dir, walk.sector());
                            }
                        }
                        return .{ .at = start, .count = @intCast(count) };
                    }
                } else run = 0;
                if (!try walk.advance()) break;
            }
            if (last.cluster == 0) return error.Full; // (FAT16's root has its size)
            const limit: u64 = if (self.kind == .exfat) 256 << 20 else 2 << 20;
            if ((@as(u64, last.passed) + 3) * self.clusterBytes() > limit) return error.Full;
            if (dir.data.contiguous) {
                // Its clusters get a chain, so that one can be added anywhere.
                for (0..last.passed) |i| {
                    const c = dir.data.first + @as(u32, @intCast(i));
                    try self.setLink(c, c + 1);
                }
                try self.setLink(last.cluster, 0xffffffff);
                dir.data.contiguous = false;
            }
            // (a long name may need two of the smallest clusters)
            while (run < count) : (run += self.spc * 16) {
                const c = try self.take(last.cluster);
                try self.clear(c);
                last = .{ .cluster = c, .passed = last.passed + 1 };
                if (run == 0) start = last;
                if (self.kind == .exfat) dir.data.size += self.clusterBytes();
            }
            dir.data.valid = dir.data.size;
            if (dir.own) |own| if (self.kind == .exfat) {
                try self.store(&self.fat);
                try self.store(&self.bits);
                var set: [21][32]u8 = undefined;
                try self.fetch(dir.parent, own, &set);
                self.describe(&set, own.count, dir.data, true, null);
                try self.put(dir.parent, own, set[0..own.count]);
            };
            return .{ .at = start, .count = @intCast(count) };
        }

        fn fetch(self: *Self, dir: Data, place: Place, set: *[21][32]u8) Error!void {
            var walk = Walk{ .volume = self, .dir = dir, .at = place.at };
            for (0..place.count) |i| {
                if (i > 0 and !try walk.advance()) return error.Damaged;
                set[i] = (try walk.slot()).?.*;
            }
        }

        fn put(self: *Self, dir: Data, place: Place, set: []const [32]u8) Error!void {
            var walk = Walk{ .volume = self, .dir = dir, .at = place.at };
            for (set, 0..) |e, i| {
                if (i > 0 and !try walk.advance()) return error.Damaged;
                (try walk.slot()).?.* = e;
                changed(&self.dir, walk.sector());
            }
        }

        /// Other contents (and time) in an existing entry.
        fn describe(self: *Self, set: *[21][32]u8, count: u8, d: Data, folder: bool, time: ?i64) void {
            if (self.kind == .exfat) {
                streamEntry(&set[1], d);
                if (time) |t| timeEx(&set[0], t, false);
                sealEx(set[0..count]);
                return;
            }
            const e = &set[count - 1];
            std.mem.writeInt(u16, e[20..22], @truncate(d.first >> 16), .little);
            std.mem.writeInt(u16, e[26..28], @truncate(d.first), .little);
            wr32(e, 28, if (folder) 0 else @intCast(d.size));
            if (!folder) e[11] |= 0x20;
            if (time) |t| {
                const stamp = toDos(t);
                std.mem.writeInt(u16, e[22..24], stamp.time, .little);
                std.mem.writeInt(u16, e[24..26], stamp.date, .little);
            }
        }

        fn buildEx(self: *Self, set: *[21][32]u8, name: []const u16, d: Data, folder: bool, time: i64) usize {
            const names = (name.len + 14) / 15;
            const count = 2 + names;
            for (set[0..count]) |*e| e.* = @splat(0);
            set[0][0] = 0x85;
            set[0][1] = @intCast(count - 1);
            set[0][4] = if (folder) 0x10 else 0x20;
            timeEx(&set[0], time, true);
            set[1][0] = 0xc0;
            set[1][3] = @intCast(name.len);
            var hash: u16 = 0;
            for (name) |c| for ([_]u8{ @truncate(self.capital(c)), @truncate(self.capital(c) >> 8) }) |b| {
                hash = std.math.rotr(u16, hash, 1) +% b;
            };
            std.mem.writeInt(u16, set[1][4..6], hash, .little);
            streamEntry(&set[1], d);
            for (0..names) |i| {
                const e = &set[2 + i];
                e[0] = 0xc1;
                for (name[i * 15 .. @min(name.len, i * 15 + 15)], 0..) |c, k| std.mem.writeInt(u16, e[2 + 2 * k ..][0..2], c, .little);
            }
            sealEx(set[0..count]);
            return count;
        }

        fn buildFat(self: *Self, set: *[21][32]u8, dir: *const Dir, name: []const u16, d: Data, folder: bool, time: i64) Error!usize {
            var short: [11]u8 = undefined;
            const exact = shortName(name, &short);
            const pieces = if (exact) 0 else (name.len + 12) / 13;
            if (!exact) try self.alias(dir, &short);
            const sum = shortSum(&short);
            for (0..pieces) |i| {
                const n = pieces - i;
                const e = &set[i];
                e.* = @splat(0);
                e[0] = @as(u8, @intCast(n)) | @as(u8, if (i == 0) 0x40 else 0);
                e[11] = 0x0f;
                e[13] = sum;
                for (long_at, 0..) |at, k| {
                    const j = (n - 1) * 13 + k;
                    std.mem.writeInt(u16, e[at..][0..2], if (j < name.len) name[j] else if (j == name.len) 0 else 0xffff, .little);
                }
            }
            shortEntry(&set[pieces], short, d.first, if (folder) 0 else @intCast(d.size), folder, time);
            return pieces + 1;
        }

        /// `short` made one of a kind in `dir`: its base ends in ~1, ~2, ...
        fn alias(self: *Self, dir: *const Dir, short: *[11]u8) Error!void {
            const base = short.*;
            var used: [128]u8 = @splat(0);
            var top: u32 = 0;
            var walk = self.list(dir);
            while (try walk.slot()) |e| {
                if (e[0] == 0) break;
                if (e[0] != 0xe5 and e[11] & 0x3f != 0x0f) if (std.mem.lastIndexOfScalar(u8, e[0..8], '~')) |t| {
                    const n = std.fmt.parseInt(u32, std.mem.trimEnd(u8, e[t + 1 .. 8], " "), 10) catch 0;
                    if (n > 0 and n < 1_000_000 and std.mem.eql(u8, e[0..11], &numbered(base, n))) {
                        if (n < 1024) used[n / 8] |= @as(u8, 1) << @intCast(n % 8);
                        top = @max(top, n);
                    }
                };
                if (!try walk.advance()) break;
            }
            var n: u32 = 1;
            while (n < 1024 and (used[n / 8] >> @intCast(n % 8)) & 1 != 0) n += 1;
            if (n == 1024) n = @max(top + 1, 1024);
            if (n >= 1_000_000) return error.Full;
            short.* = numbered(base, n);
        }
    };
}

// ── Pieces of the formats ───────────────────────────────────────────────────

fn rd16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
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

/// Where a long name's 13 characters sit in their slot.
const long_at = [13]u8{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };

fn shortSum(name: *const [11]u8) u8 {
    var s: u8 = 0;
    for (name) |c| s = std.math.rotr(u8, s, 1) +% c;
    return s;
}

fn setSum(before: u16, e: *const [32]u8, first: bool) u16 {
    var s = before;
    for (e, 0..) |b, i| {
        if (first and (i == 2 or i == 3)) continue;
        s = std.math.rotr(u16, s, 1) +% b;
    }
    return s;
}

fn sealEx(set: [][32]u8) void {
    var s: u16 = 0;
    for (set, 0..) |*e, i| s = setSum(s, e, i == 0);
    std.mem.writeInt(u16, set[0][2..4], s, .little);
}

fn streamEntry(e: *[32]u8, d: Data) void {
    e[1] = if (d.first != 0 and d.contiguous) 3 else 1;
    std.mem.writeInt(u64, e[8..16], d.valid, .little);
    wr32(e, 20, d.first);
    std.mem.writeInt(u64, e[24..32], d.size, .little);
}

fn timeEx(e: *[32]u8, time: i64, all: bool) void {
    const t = toDos(time);
    for ([_]usize{ 8, 12, 16 }) |at| {
        if (at == 8 and !all) continue;
        std.mem.writeInt(u16, e[at..][0..2], t.time, .little);
        std.mem.writeInt(u16, e[at + 2 ..][0..2], t.date, .little);
    }
    if (all) e[20] = 0;
    e[21] = 0;
}

fn shortEntry(e: *[32]u8, name: [11]u8, first: u32, size: u32, folder: bool, time: i64) void {
    const t = toDos(time);
    e.* = @splat(0);
    e[0..11].* = name;
    e[11] = if (folder) 0x10 else 0x20;
    for ([_]usize{ 14, 22 }) |at| std.mem.writeInt(u16, e[at..][0..2], t.time, .little);
    for ([_]usize{ 16, 18, 24 }) |at| std.mem.writeInt(u16, e[at..][0..2], t.date, .little);
    std.mem.writeInt(u16, e[20..22], @truncate(first >> 16), .little);
    std.mem.writeInt(u16, e[26..28], @truncate(first), .little);
    wr32(e, 28, size);
}

fn shortText(e: *const [32]u8, out: []u8) usize {
    var n: usize = 0;
    const base = std.mem.trimEnd(u8, e[0..8], " ");
    const ext = std.mem.trimEnd(u8, e[8..11], " ");
    for (base, 0..) |c, i| {
        out[n] = shortLetter(if (i == 0 and c == 0x05) 0xe5 else c, e[12] & 0x08 != 0);
        n += 1;
    }
    if (ext.len > 0) {
        out[n] = '.';
        n += 1;
        for (ext) |c| {
            out[n] = shortLetter(c, e[12] & 0x10 != 0);
            n += 1;
        }
    }
    return n;
}
fn shortLetter(c: u8, small: bool) u8 {
    if (c >= 0x80 or c < 0x20) return '_'; // (an old code page's letter)
    return if (small) std.ascii.toLower(c) else c;
}

/// `name` as 8.3 in `out`: true when that says all of it (capitals, no odd
/// characters), else the base for a numbered one.
fn shortName(name: []const u16, out: *[11]u8) bool {
    out.* = @splat(' ');
    var exact = true;
    var dot = name.len;
    for (name, 0..) |c, i| if (c == '.' and i > 0) {
        dot = i;
    };
    var n: usize = 0;
    for (name[0..dot]) |c| {
        const s = shortChar(c, &exact) orelse continue;
        if (n == 8) {
            exact = false;
            break;
        }
        out[n] = s;
        n += 1;
    }
    if (n == 0) {
        out[0] = '_';
        exact = false;
    }
    if (dot < name.len) {
        n = 8;
        for (name[dot + 1 ..]) |c| {
            const s = shortChar(c, &exact) orelse continue;
            if (n == 11) {
                exact = false;
                break;
            }
            out[n] = s;
            n += 1;
        }
        if (n == 8) exact = false;
    }
    return exact;
}
fn shortChar(c: u16, exact: *bool) ?u8 {
    switch (c) {
        'A'...'Z', '0'...'9', '$', '%', '\'', '-', '_', '@', '~', '`', '!', '(', ')', '{', '}', '^', '#', '&' => return @intCast(c),
        'a'...'z' => {
            exact.* = false;
            return @intCast(c - 32);
        },
        ' ', '.' => {
            exact.* = false;
            return null;
        },
        else => {
            exact.* = false;
            return '_';
        },
    }
}

fn numbered(base: [11]u8, n: u32) [11]u8 {
    var out = base;
    var b: [8]u8 = undefined;
    const tail = std.fmt.bufPrint(&b, "~{d}", .{n}) catch unreachable;
    const len = @min(std.mem.trimEnd(u8, base[0..8], " ").len, 8 - tail.len);
    @memset(out[0..8], ' ');
    @memcpy(out[0..len], base[0..len]);
    @memcpy(out[len..][0..tail.len], tail);
    return out;
}

/// Names Windows would take: the strictest of those who read the card.
fn allowed(name: []const u16) bool {
    if (name.len == 0 or name[name.len - 1] == ' ' or name[name.len - 1] == '.') return false;
    for (name) |c| switch (c) {
        0...31, '"', '*', '/', ':', '<', '>', '?', '\\', '|' => return false,
        else => {},
    };
    return true;
}

/// A name that can be a name here.
fn usable(name: []const u8) bool {
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| if (c == 0 or c == '/') return false;
    return name.len > 0;
}

/// UTF-16 to UTF-8; null when it does not fit (or a half character).
fn utf8(units: []const u16, out: []u8) ?usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        var c: u21 = units[i];
        if (c >= 0xd800 and c < 0xe000) {
            if (c >= 0xdc00 or i + 1 == units.len or units[i + 1] & 0xfc00 != 0xdc00) return null;
            c = 0x10000 + ((c - 0xd800) << 10) + (units[i + 1] - 0xdc00);
            i += 1;
        }
        const len = std.unicode.utf8CodepointSequenceLength(c) catch return null;
        if (n + len > out.len) return null;
        n += std.unicode.utf8Encode(c, out[n..][0..len]) catch return null;
    }
    return n;
}

fn utf16(text: []const u8, out: *[NAME_MAX]u16) ?usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
        if (i + len > text.len) return null;
        const c = std.unicode.utf8Decode(text[i..][0..len]) catch return null;
        i += len;
        const units: usize = if (c >= 0x10000) 2 else 1;
        if (n + units > out.len) return null;
        if (units == 2) {
            out[n] = @intCast(0xd800 + ((c - 0x10000) >> 10));
            out[n + 1] = @intCast(0xdc00 + ((c - 0x10000) & 0x3ff));
        } else out[n] = @intCast(c);
        n += units;
    }
    return n;
}

/// Seconds since 1970 from a DOS date and time; `zone`: exFAT's quarter
/// hours from UTC (bit 7: given), 0 for local time.
fn fromDos(date: u16, time: u16, zone: u8) i64 {
    const month = (date >> 5) & 0xf;
    const day = date & 0x1f;
    if (month < 1 or month > 12 or day < 1) return 0;
    const secs = daysTo(1980 + @as(i64, date >> 9), month, day) * 86400 +
        @as(i64, time >> 11) * 3600 + @as(i64, (time >> 5) & 0x3f) * 60 + @as(i64, time & 0x1f) * 2;
    if (zone & 0x80 == 0) return secs;
    const quarters: i64 = @as(i7, @bitCast(@as(u7, @truncate(zone))));
    return secs - quarters * 900;
}

fn toDos(t: i64) struct { date: u16, time: u16 } {
    const first = 315532800; // 1980
    const last = 4354819198; // 2107-12-31 23:59:58
    const secs = @min(@max(t, first), last);
    const day = std.math.divFloor(i64, secs, 86400) catch unreachable;
    // (Howard Hinnant's civil_from_days)
    const z = day + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    const s = secs - day * 86400;
    return .{
        .date = @intCast(((y - 1980) << 9) | (m << 5) | d),
        .time = @intCast((@divFloor(s, 3600) << 11) | (@divFloor(@mod(s, 3600), 60) << 5) | @divFloor(@mod(s, 60), 2)),
    };
}

fn daysTo(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}

test {
    _ = @import("fat_volume_test.sig");
}
