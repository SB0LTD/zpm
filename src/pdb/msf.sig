//! The container of a PDB: numbered streams, cut into blocks of one file.
//!
//! Block 0 says where everything is. Of every 4096 blocks, blocks 1 and 2 are the two maps of free
//! blocks. Then come the block map (where the directory is), the directory (the sizes and blocks of
//! the streams) and the streams, each block after the other.

const std = @import("std");
const cv = @import("cv.sig");

pub const Error = error{ NoSpace, TooLarge, Internal };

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

/// Writes one stream from the front.
pub const Stream = struct {
    file: []u8,
    first: u32,
    size: u32,
    n: u32 = 0,

    pub fn bytes(s: *Stream, all: []const u8) Error!void {
        if (all.len > s.size - s.n) return error.Internal;
        var left = all;
        while (left.len > 0) {
            const in_block = s.n % block_size;
            const len: u32 = @intCast(@min(left.len, block_size - in_block));
            const at = @as(usize, usable(s.first + s.n / block_size)) * block_size + in_block;
            @memcpy(s.file[at..][0..len], left[0..len]);
            left = left[len..];
            s.n += len;
        }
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
    }
};

pub const File = struct {
    l: *const Layout,
    buf: []u8,

    /// `buf`: `fileSize` bytes. Writes everything but the streams.
    pub fn init(l: *const Layout, buf: []u8) Error!File {
        if (buf.len < l.fileSize()) return error.NoSpace;
        const f: File = .{ .l = l, .buf = buf[0..l.fileSize()] };
        @memset(f.buf, 0);
        @memcpy(f.buf[0..magic.len], magic);
        cv.put(u32, f.buf, 32, block_size);
        cv.put(u32, f.buf, 36, 1); // the map in use
        cv.put(u32, f.buf, 40, l.num_blocks);
        cv.put(u32, f.buf, 44, l.directory_bytes);
        cv.put(u32, f.buf, 48, 0);
        cv.put(u32, f.buf, 52, usable(1));

        f.freeMaps();

        const map = f.buf[@as(usize, usable(1)) * block_size ..][0..block_size];
        const directory_blocks = blocks(l.directory_bytes);
        for (0..directory_blocks) |i| {
            cv.put(u32, map, 4 * i, usable(Layout.directory_first + @as(u32, @intCast(i))));
        }

        var d: Stream = .{ .file = f.buf, .first = Layout.directory_first, .size = l.directory_bytes };
        try d.u32_(@intCast(l.sizes.len));
        for (l.sizes) |x| try d.u32_(x);
        for (l.sizes, l.firsts) |x, first| {
            for (0..blocks(x)) |i| try d.u32_(usable(first + @as(u32, @intCast(i))));
        }
        try d.done();
        return f;
    }

    pub fn stream(f: *const File, i: usize) Stream {
        return .{ .file = f.buf, .first = f.l.firsts[i], .size = f.l.sizes[i] };
    }

    /// A set bit is a free block. The maps' blocks, one per interval, are one long map.
    fn freeMaps(f: *const File) void {
        const used = f.l.num_blocks;
        var interval: u32 = 0;
        while (interval * block_size + 2 < used) : (interval += 1) {
            const base = @as(usize, interval) * block_size;
            @memset(f.buf[(base + 1) * block_size ..][0 .. 2 * block_size], 0xff);
            const now = f.buf[(base + 1) * block_size ..][0..block_size];
            const first_bit = @as(u64, interval) * block_size * 8;
            if (first_bit >= used) continue;
            const n: usize = @intCast(@min(used - first_bit, block_size * 8));
            @memset(now[0 .. n / 8], 0);
            if (n % 8 != 0) now[n / 8] = @as(u8, 0xff) << @intCast(n % 8);
        }
    }
};

test "blocks go around the maps of free blocks" {
    try std.testing.expectEqual(0, usable(0));
    try std.testing.expectEqual(3, usable(1));
    try std.testing.expectEqual(4095, usable(4093));
    try std.testing.expectEqual(4096, usable(4094));
    try std.testing.expectEqual(4099, usable(4095));
}
