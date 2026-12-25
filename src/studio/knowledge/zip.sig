//! Reading ZIP files that nobody vouches for, and writing plain ones.
//!
//! The central directory is what counts. Every size is checked against the
//! file, unpacked data against its stated size and checksum, and all
//! unpacking together against `budget`: entries that overlap or repeat cannot
//! make more than that. Names are only compared, never used as paths.
const std = @import("std");
const inflate = @import("inflate");

pub const Error = error{
    NotZip,
    ZipDamaged,
    ZipEncrypted,
    /// Compressed with something else than deflate.
    ZipMethod,
    /// Unpacks to more than allowed.
    ZipTooLarge,
    TooManyEntries,
    BufferTooSmall,
};

pub const max_entries: usize = 65_535;

pub const Entry = struct {
    name: []const u8,
    method: u16,
    flags: u16,
    crc: u32,
    packed_size: u64,
    size: u64,
    /// Of the local header, from the start of the file.
    offset: u64,

    pub fn isFolder(e: Entry) bool {
        return std.mem.endsWith(u8, e.name, "/");
    }
};

fn int(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

pub const Archive = struct {
    data: []const u8,
    directory: []const u8,
    count: usize,
    /// Bytes before the archive, such as a picture in front of it.
    base: u64,
    /// Bytes that may still be unpacked.
    budget: u64,

    /// `budget`: how much all entries read may unpack to together.
    pub fn open(data: []const u8, budget: u64) Error!Archive {
        if (data.len < 22) return error.NotZip;
        const from = data.len -| (65_535 + 22);
        var at = data.len - 22;
        while (true) : (at -= 1) {
            if (int(u32, data, at) == 0x06054b50 and at + 22 + int(u16, data, at + 20) <= data.len) break;
            if (at == from) return error.NotZip;
        }
        var count: u64 = int(u16, data, at + 10);
        var size: u64 = int(u32, data, at + 12);
        var offset: u64 = int(u32, data, at + 16);
        var end: u64 = at;
        if (count == 0xFFFF or size == 0xFFFF_FFFF or offset == 0xFFFF_FFFF) {
            // The 64-bit record stands before its locator.
            if (at >= 20 + 56 and int(u32, data, at - 20) == 0x07064b50) {
                const e = findRecord64(data, at - 20) orelse return error.ZipDamaged;
                count = int(u64, data, e + 32);
                size = int(u64, data, e + 40);
                offset = int(u64, data, e + 48);
                end = e;
            }
        }
        if (size > end) return error.ZipDamaged;
        const start = end - size;
        if (offset > start) return error.ZipDamaged;
        if (count > max_entries) return error.TooManyEntries;
        const self: Archive = .{ .data = data, .directory = data[@intCast(start)..@intCast(end)], .count = @intCast(count), .base = start - offset, .budget = budget };
        // Walk it once, so that `next` cannot fail later.
        var it = self.iterator();
        for (0..self.count) |_| _ = try it.read() orelse return error.ZipDamaged;
        return self;
    }

    fn findRecord64(data: []const u8, locator: usize) ?usize {
        var at = locator - 56;
        const from = locator -| 4096;
        while (true) : (at -= 1) {
            if (int(u32, data, at) == 0x06064b50) return at;
            if (at == from) return null;
        }
    }

    pub const Iterator = struct {
        dir: []const u8,
        base: u64,
        i: usize = 0,
        left: usize,

        pub fn next(it: *Iterator) ?Entry {
            return it.read() catch null;
        }

        fn read(it: *Iterator) Error!?Entry {
            if (it.left == 0) return null;
            const d = it.dir[it.i..];
            if (d.len < 46 or int(u32, d, 0) != 0x02014b50) return error.ZipDamaged;
            const name_len: usize = int(u16, d, 28);
            const extra_len: usize = int(u16, d, 30);
            const total = 46 + name_len + extra_len + int(u16, d, 32);
            if (total > d.len) return error.ZipDamaged;
            var e: Entry = .{
                .name = d[46..][0..name_len],
                .flags = int(u16, d, 8),
                .method = int(u16, d, 10),
                .crc = int(u32, d, 16),
                .packed_size = int(u32, d, 20),
                .size = int(u32, d, 24),
                .offset = int(u32, d, 42),
            };
            var extra = d[46 + name_len ..][0..extra_len];
            while (extra.len >= 4) {
                const n: usize = int(u16, extra, 2);
                if (n > extra.len - 4) break;
                var field = extra[4..][0..n];
                if (int(u16, extra, 0) == 1) inline for (.{ "size", "packed_size", "offset" }) |f| {
                    if (@field(e, f) == 0xFFFF_FFFF and field.len >= 8) {
                        @field(e, f) = int(u64, field, 0);
                        field = field[8..];
                    }
                };
                extra = extra[4 + n ..];
            }
            e.offset +|= it.base;
            it.i += total;
            it.left -= 1;
            return e;
        }
    };

    pub fn iterator(self: *const Archive) Iterator {
        return .{ .dir = self.directory, .base = self.base, .left = self.count };
    }

    pub fn find(self: *const Archive, name: []const u8) ?Entry {
        var it = self.iterator();
        while (it.next()) |e| if (std.ascii.eqlIgnoreCase(e.name, name)) return e;
        return null;
    }

    /// The entry's bytes as they are in the file.
    pub fn rawBytes(self: *const Archive, e: Entry) Error![]const u8 {
        if (e.flags & 1 != 0) return error.ZipEncrypted;
        if (e.offset > self.data.len or self.data.len - e.offset < 30) return error.ZipDamaged;
        const h = self.data[@intCast(e.offset)..];
        if (int(u32, h, 0) != 0x04034b50) return error.ZipDamaged;
        const start = 30 + @as(usize, int(u16, h, 26)) + int(u16, h, 28);
        if (start > h.len or e.packed_size > h.len - start) return error.ZipDamaged;
        return h[start..][0..@intCast(e.packed_size)];
    }

    pub fn extract(self: *Archive, e: Entry, out: []u8) Error![]u8 {
        const raw = try self.rawBytes(e);
        if (e.size > self.budget) return error.ZipTooLarge;
        // Deflate cannot do better than 1032 to 1.
        if (e.size / 1100 > e.packed_size) return error.ZipDamaged;
        if (e.size > out.len) return error.BufferTooSmall;
        const to = out[0..@intCast(e.size)];
        self.budget -= e.size;
        switch (e.method) {
            0 => {
                if (raw.len != to.len) return error.ZipDamaged;
                @memcpy(to, raw);
            },
            8 => {
                var state = inflate.Inflate.init();
                const r = state.decompress(raw, to) catch return error.ZipDamaged;
                if (r.out_produced != to.len) return error.ZipDamaged;
            },
            else => return error.ZipMethod,
        }
        if (std.hash.Crc32.hash(to) != e.crc) return error.ZipDamaged;
        return to;
    }
};

/// Writes entries one after another into `buf`; the names are written again
/// at the end from the entries themselves.
pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    count: usize = 0,

    /// Stored without compression.
    pub fn add(self: *Writer, name: []const u8, data: []const u8) Error!void {
        try self.addPacked(name, data, .{ .name = name, .method = 0, .flags = 0, .crc = std.hash.Crc32.hash(data), .packed_size = data.len, .size = data.len, .offset = 0 });
    }

    /// Bytes taken as they are from another archive (`Archive.rawBytes`).
    pub fn addPacked(self: *Writer, name: []const u8, raw: []const u8, e: Entry) Error!void {
        if (name.len > 0xFFFF or raw.len >= 0xFFFF_FFFF or e.size >= 0xFFFF_FFFF or self.count == max_entries) return error.ZipTooLarge;
        if (30 + name.len + raw.len > self.buf.len - self.len) return error.BufferTooSmall;
        const h = self.buf[self.len..][0..30];
        @memset(h, 0);
        std.mem.writeInt(u32, h[0..4], 0x04034b50, .little);
        std.mem.writeInt(u16, h[4..6], 20, .little);
        // Names are UTF-8.
        std.mem.writeInt(u16, h[6..8], 0x800, .little);
        std.mem.writeInt(u16, h[8..10], e.method, .little);
        // 1 January 1980: archives of the same content are the same.
        std.mem.writeInt(u16, h[12..14], 0x21, .little);
        std.mem.writeInt(u32, h[14..18], e.crc, .little);
        std.mem.writeInt(u32, h[18..22], @intCast(raw.len), .little);
        std.mem.writeInt(u32, h[22..26], @intCast(e.size), .little);
        std.mem.writeInt(u16, h[26..28], @intCast(name.len), .little);
        @memcpy(self.buf[self.len + 30 ..][0..name.len], name);
        @memcpy(self.buf[self.len + 30 + name.len ..][0..raw.len], raw);
        self.len += 30 + name.len + raw.len;
        self.count += 1;
    }

    pub fn finish(self: *Writer) Error![]const u8 {
        const start = self.len;
        var at: usize = 0;
        for (0..self.count) |_| {
            const name_len: usize = int(u16, self.buf, at + 26);
            const total = 30 + name_len + int(u32, self.buf, at + 18);
            if (46 + name_len > self.buf.len - self.len) return error.BufferTooSmall;
            const d = self.buf[self.len..][0 .. 46 + name_len];
            @memset(d, 0);
            std.mem.writeInt(u32, d[0..4], 0x02014b50, .little);
            d[4] = 20;
            @memcpy(d[6..32], self.buf[at + 4 ..][0..26]);
            std.mem.writeInt(u32, d[42..46], @intCast(at), .little);
            @memcpy(d[46..], self.buf[at + 30 ..][0..name_len]);
            self.len += d.len;
            at += total;
        }
        if (22 > self.buf.len - self.len or self.len >= 0xFFFF_FFFF) return error.BufferTooSmall;
        const e = self.buf[self.len..][0..22];
        @memset(e, 0);
        std.mem.writeInt(u32, e[0..4], 0x06054b50, .little);
        std.mem.writeInt(u16, e[8..10], @intCast(self.count), .little);
        std.mem.writeInt(u16, e[10..12], @intCast(self.count), .little);
        std.mem.writeInt(u32, e[12..16], @intCast(self.len - start), .little);
        std.mem.writeInt(u32, e[16..20], @intCast(start), .little);
        self.len += 22;
        return self.buf[0..self.len];
    }
};

test "zip: write, read back, prefix, limits, damage" {
    const testing = std.testing;
    var buf: [2048]u8 = undefined;
    // Bytes in front, as in a picture that is an archive too.
    const front = "\xFF\xD8 picture";
    @memcpy(buf[0..front.len], front);
    var w: Writer = .{ .buf = buf[front.len..] };
    try w.add("a.txt", "hello");
    try w.add("dir/b.txt", "");
    const n = (try w.finish()).len;
    const file = buf[0 .. front.len + n];
    var a = try Archive.open(file, 8);
    var out: [64]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), a.count);
    try testing.expectEqualStrings("hello", try a.extract(a.find("A.TXT").?, &out));
    try testing.expectError(error.ZipTooLarge, a.extract(a.find("a.txt").?, &out));
    try testing.expectError(error.BufferTooSmall, blk: {
        var b = try Archive.open(file, 100);
        break :blk b.extract(b.find("a.txt").?, out[0..3]);
    });
    file[front.len + 36] ^= 1;
    a = try Archive.open(file, 100);
    try testing.expectError(error.ZipDamaged, a.extract(a.find("a.txt").?, &out));
    try testing.expectError(error.NotZip, Archive.open("PK\x03\x04 something that is no archive", 100));
    file[front.len + 36] ^= 1;
    var random = std.Random.DefaultPrng.init(3);
    var copy: [2048]u8 = undefined;
    for (0..20_000) |_| {
        const c = copy[0..file.len];
        @memcpy(c, file);
        for (0..3) |_| c[random.random().uintLessThan(usize, c.len)] = random.random().int(u8);
        var x = Archive.open(c, 1000) catch continue;
        var it = x.iterator();
        while (it.next()) |e| _ = x.extract(e, &out) catch continue;
    }
}
