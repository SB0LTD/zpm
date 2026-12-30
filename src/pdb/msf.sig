//! The container of a PDB: numbered streams, cut into blocks of one file.
//!
//! Block 0 says where everything is. Of every 4096 blocks, blocks 1 and 2 are the two maps of free
//! blocks. Then come the block map (where the directory is), the directory (the sizes and blocks of
//! the streams) and the streams, each block after the other.

const std = @import("std");
const cv = @import("cv.sig");

pub const Error = error{ NoSpace, TooLarge, Internal, WriteFailed };

pub const block_size = 4096;
pub const magic = "Microsoft C/C++ MSF 7.00\r\n\x1aDS\x00\x00\x00";
/// A stream number for "there is none".
pub const no_stream = 0xffff;

/// The number in the file of the `k`th block that is not a map of free blocks.
fn usable(k: u32) u32 {
    const interval = k / (block_size - 2);
    const at = k % (block_size - 2);
    return interval * block_size + if (at == 0) 0 else at + 2;
}

fn blocks(bytes: u64) u32 {
    return @intCast((bytes + block_size - 1) / block_size);
}

pub const Layout = struct {
    sizes: []const u32,
    /// The first block of each stream, counted without the maps of free blocks.
    firsts: []const u32,
    directory_bytes: u32,
    num_blocks: u32,

    const directory_first = 2;

    pub fn fileSize(l: *const Layout) usize {
        return @as(usize, l.num_blocks) * block_size;
    }
};

/// Where streams of these sizes go. `firsts`: room for one number per stream.
pub fn plan(sizes: []const u32, firsts: []u32) Error!Layout {
    if (firsts.len < sizes.len) return error.NoSpace;
    if (sizes.len >= no_stream) return error.TooLarge;
    var total: u64 = 0;
    for (sizes) |x| total += blocks(x);
    // The reader in std multiplies blocks and their size in 32 bits.
    if (total > 0xf_0000) return error.TooLarge;
    const directory_bytes: u32 = @intCast(4 + 4 * sizes.len + 4 * total);
    // The list of the directory's blocks is one block.
    if (blocks(directory_bytes) > block_size / 4) return error.TooLarge;
    var next: u32 = Layout.directory_first + blocks(directory_bytes);
    for (sizes, firsts[0..sizes.len]) |x, *first| {
        first.* = next;
        next += blocks(x);
    }
    // An interval that is begun has its maps.
    const last = usable(next - 1);
    const num_blocks = if (last % block_size == 0 and last != 0) last + 3 else last + 1;
    return .{
        .sizes = sizes,
        .firsts = firsts[0..sizes.len],
        .directory_bytes = directory_bytes,
        .num_blocks = num_blocks,
    };
}

/// Writes a file from its first byte to its last: nothing of it is kept in memory. The streams go
/// in the order of their numbers.
pub const File = struct {
    l: *const Layout,
    w: *std.Io.Writer,
    /// Bytes written.
    pos: usize = 0,
    /// How many streams have begun.
    begun: usize = 0,

    /// Writes what is before the streams.
    pub fn init(l: *const Layout, w: *std.Io.Writer) Error!File {
        var f: File = .{ .l = l, .w = w };
        var head: [56]u8 = @splat(0);
        head[0..magic.len].* = magic.*;
        cv.put(u32, &head, 32, block_size);
        cv.put(u32, &head, 36, 1); // the map in use
        cv.put(u32, &head, 40, l.num_blocks);
        cv.put(u32, &head, 44, l.directory_bytes);
        cv.put(u32, &head, 48, 0);
        cv.put(u32, &head, 52, usable(1));
        try f.put(&head);
        try f.endBlock();

        const directory_blocks = blocks(l.directory_bytes);
        for (0..directory_blocks) |i| try f.number(usable(Layout.directory_first + @as(u32, @intCast(i))));
        try f.endBlock();

        try f.number(@intCast(l.sizes.len));
        for (l.sizes) |x| try f.number(x);
        for (l.sizes, l.firsts) |x, first| {
            for (0..blocks(x)) |i| try f.number(usable(first + @as(u32, @intCast(i))));
        }
        try f.endBlock();
        return f;
    }

    /// Starts stream `i`. All before it have to be `done`.
    pub fn stream(f: *File, i: usize) Error!Stream {
        if (i != f.begun or i >= f.l.sizes.len) return error.Internal;
        f.begun += 1;
        if (f.l.sizes[i] > 0) {
            try f.skipMaps();
            if (f.pos != @as(usize, usable(f.l.firsts[i])) * block_size) return error.Internal;
        }
        return .{ .f = f, .size = f.l.sizes[i] };
    }

    /// After the last stream.
    pub fn finish(f: *File) Error!void {
        // An interval that is begun has its maps.
        try f.skipMaps();
        if (f.begun != f.l.sizes.len or f.pos != f.l.fileSize()) return error.Internal;
    }

    fn number(f: *File, x: u32) Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, x, .little);
        try f.put(&b);
    }
    fn put(f: *File, all: []const u8) Error!void {
        var left = all;
        while (left.len > 0) {
            try f.skipMaps();
            // Up to the next maps.
            const interval = block_size * block_size;
            const at = f.pos % interval;
            const len = @min(left.len, if (at < block_size) block_size - at else interval + block_size - at);
            try f.w.writeAll(left[0..len]);
            f.pos += len;
            left = left[len..];
        }
    }
    fn endBlock(f: *File) Error!void {
        const len = (block_size - f.pos % block_size) % block_size;
        try f.w.splatByteAll(0, len);
        f.pos += len;
    }

    /// Writes the maps of free blocks if this is where they are. A set bit is a free block. The
    /// maps' blocks, one per interval, are one long map; the second map is not in use.
    fn skipMaps(f: *File) Error!void {
        if (f.pos % (block_size * block_size) != block_size) return;
        const interval = f.pos / (block_size * block_size);
        var map: [block_size]u8 = @splat(0xff);
        const first_bit = @as(u64, interval) * block_size * 8;
        if (first_bit < f.l.num_blocks) {
            const n: usize = @intCast(@min(f.l.num_blocks - first_bit, block_size * 8));
            @memset(map[0 .. n / 8], 0);
            if (n % 8 != 0) map[n / 8] = @as(u8, 0xff) << @intCast(n % 8);
        }
        try f.w.writeAll(&map);
        try f.w.splatByteAll(0xff, block_size);
        f.pos += 2 * block_size;
    }
};

/// One stream, from the front.
pub const Stream = struct {
    f: *File,
    size: u32,
    n: u32 = 0,

    pub fn bytes(s: *Stream, all: []const u8) Error!void {
        if (all.len > s.size - s.n) return error.Internal;
        try s.f.put(all);
        s.n += @intCast(all.len);
    }
    pub fn int(s: *Stream, comptime Int: type, x: Int) Error!void {
        var b: [@sizeOf(Int)]u8 = undefined;
        std.mem.writeInt(Int, &b, x, .little);
        try s.bytes(&b);
    }
    pub fn u16_(s: *Stream, x: u16) Error!void {
        try s.int(u16, x);
    }
    pub fn u32_(s: *Stream, x: u32) Error!void {
        try s.int(u32, x);
    }
    pub fn str(s: *Stream, x: []const u8) Error!void {
        try s.bytes(x);
        try s.bytes(&.{0});
    }
    pub fn zeros(s: *Stream, len: usize) Error!void {
        const some: [64]u8 = @splat(0);
        var left = len;
        while (left > 0) {
            const now = @min(left, some.len);
            try s.bytes(some[0..now]);
            left -= now;
        }
    }
    pub fn alignZero(s: *Stream, to: u32) Error!void {
        try s.zeros((to - (s.n % to)) % to);
    }
    /// Every byte of the stream has to be written: its size was promised to the directory.
    pub fn done(s: *const Stream) Error!void {
        if (s.n != s.size) return error.Internal;
        try s.f.endBlock();
    }
};

test "blocks go around the maps of free blocks" {
    try std.testing.expectEqual(0, usable(0));
    try std.testing.expectEqual(3, usable(1));
    try std.testing.expectEqual(4095, usable(4093));
    try std.testing.expectEqual(4096, usable(4094));
    try std.testing.expectEqual(4099, usable(4095));
}
