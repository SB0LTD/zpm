//! Mach-O files for several processors ("universal", "fat"): a table and one complete file for each
//! processor. The files are objects, programs or whole static libraries.

const std = @import("std");

pub const Error = error{
    /// The table points outside of the file, or the file is not one of these.
    InvalidUniversal,
};

/// One file of several.
pub const Slice = struct {
    /// `CPU_TYPE_*` and `CPU_SUBTYPE_*`; the highest byte of the second has flags.
    cpu_type: u32,
    cpu_subtype: u32,
    data: []const u8,
};

/// Java classes start with the same four bytes; their next number is 45 at least.
const max_slices = 42;

pub fn is(data: []const u8) bool {
    if (data.len < 8) return false;
    return switch (std.mem.readInt(u32, data[0..4], .big)) {
        0xcafebabe, 0xcafebabf => std.mem.readInt(u32, data[4..8], .big) <= max_slices,
        else => false,
    };
}

pub const Iterator = struct {
    data: []const u8,
    wide: bool,
    index: usize = 0,
    count: usize,

    pub fn init(data: []const u8) Error!Iterator {
        if (!is(data)) return error.InvalidUniversal;
        const it: Iterator = .{
            .data = data,
            .wide = data[3] == 0xbf,
            .count = std.mem.readInt(u32, data[4..8], .big),
        };
        if (8 + it.count * it.entrySize() > data.len) return error.InvalidUniversal;
        return it;
    }

    fn entrySize(it: *const Iterator) usize {
        return if (it.wide) 32 else 20;
    }

    pub fn next(it: *Iterator) Error!?Slice {
        if (it.index == it.count) return null;
        const e = it.data[8 + it.index * it.entrySize() ..][0..it.entrySize()];
        it.index += 1;
        const off: u64 = if (it.wide) std.mem.readInt(u64, e[8..16], .big) else std.mem.readInt(u32, e[8..12], .big);
        const len: u64 = if (it.wide) std.mem.readInt(u64, e[16..24], .big) else std.mem.readInt(u32, e[12..16], .big);
        if (off > it.data.len or len > it.data.len - off) return error.InvalidUniversal;
        return .{
            .cpu_type = std.mem.readInt(u32, e[0..4], .big),
            .cpu_subtype = std.mem.readInt(u32, e[4..8], .big),
            .data = it.data[@intCast(off)..][0..@intCast(len)],
        };
    }
};

/// The file for one processor. Without one of exactly that subtype the first of the type does.
pub fn find(data: []const u8, cpu_type: u32, cpu_subtype: ?u32) Error!?[]const u8 {
    var it: Iterator = try .init(data);
    var other: ?[]const u8 = null;
    while (try it.next()) |slice| {
        if (slice.cpu_type != cpu_type) continue;
        if (cpu_subtype == null or slice.cpu_subtype & 0xff_ffff == cpu_subtype.? & 0xff_ffff) return slice.data;
        if (other == null) other = slice.data;
    }
    return other;
}

test "slices" {
    const file = "\xca\xfe\xba\xbe" ++ "\x00\x00\x00\x02" ++
        "\x01\x00\x00\x07" ++ "\x00\x00\x00\x03" ++ "\x00\x00\x00\x30" ++ "\x00\x00\x00\x03" ++ "\x00\x00\x00\x00" ++
        "\x01\x00\x00\x0c" ++ "\x80\x00\x00\x02" ++ "\x00\x00\x00\x33" ++ "\x00\x00\x00\x02" ++ "\x00\x00\x00\x00" ++
        "x86a6";
    try std.testing.expect(is(file));
    try std.testing.expect(std.mem.eql(u8, (try find(file, 0x0100_0007, null)).?, "x86"));
    try std.testing.expect(std.mem.eql(u8, (try find(file, 0x0100_000c, 0)).?, "a6"));
    try std.testing.expect(try find(file, 12, null) == null);
    for (0..file.len) |n| {
        var it = Iterator.init(file[0..n]) catch continue;
        while (it.next() catch null) |_| {}
    }
    try std.testing.expect(!is("\xca\xfe\xba\xbe\x00\x00\x00\x34"));
}
