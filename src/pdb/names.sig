//! The table of strings that lines and files point into: `/names`.

const std = @import("std");
const hash = @import("hash.sig");
const msf = @import("msf.sig");

pub const Error = error{NoSpace};

pub const Names = struct {
    /// The strings with their final zeros; the empty one is the first.
    bytes: []u8,
    n: u32 = 1,
    count: u32 = 0,
    /// Offsets of strings, 0: free. It goes into the file as it is.
    slots: []u32,

    pub fn init(bytes: []u8, slots: []u32) Error!Names {
        if (bytes.len == 0 or slots.len == 0) return error.NoSpace;
        bytes[0] = 0;
        @memset(slots, 0);
        return .{ .bytes = bytes, .slots = slots };
    }
    pub fn fits(t: *const Names, len: usize) bool {
        return t.fitsAll(1, len + 1);
    }
    /// Whether `count` strings that have `len` bytes with their zeros have room.
    pub fn fitsAll(t: *const Names, count: usize, len: usize) bool {
        return len <= t.bytes.len - t.n and (@as(usize, t.count) + count) * 4 <= t.slots.len * 3;
    }
    pub fn grow(t: *Names, bytes: []u8, slots: []u32) Error!void {
        if (bytes.len < t.n or slots.len <= t.count) return error.NoSpace;
        @memcpy(bytes[0..t.n], t.bytes[0..t.n]);
        @memset(slots, 0);
        for (t.slots) |offset| if (offset != 0) {
            var at = hash.string(t.get(offset)) % slots.len;
            while (slots[at] != 0) at = (at + 1) % slots.len;
            slots[at] = offset;
        };
        t.bytes = bytes;
        t.slots = slots;
    }
    pub fn get(t: *const Names, offset: u32) []const u8 {
        return std.mem.sliceTo(t.bytes[offset..t.n], 0);
    }
    /// The offset of the string.
    pub fn add(t: *Names, x: []const u8) Error!u32 {
        const s = std.mem.sliceTo(x, 0);
        if (s.len == 0) return 0;
        var at = hash.string(s) % t.slots.len;
        while (t.slots[at] != 0) : (at = (at + 1) % t.slots.len) {
            if (std.mem.eql(u8, t.get(t.slots[at]), s)) return t.slots[at];
        }
        if (!t.fits(s.len)) return error.NoSpace;
        const offset = t.n;
        @memcpy(t.bytes[offset..][0..s.len], s);
        t.bytes[offset + s.len] = 0;
        t.n += @intCast(s.len + 1);
        t.count += 1;
        t.slots[at] = offset;
        return offset;
    }

    pub fn streamSize(t: *const Names) u64 {
        return 12 + padded(t.n) + 4 + 4 * @as(u64, t.slots.len) + 4;
    }
    fn padded(n: u32) u64 {
        return (@as(u64, n) + 3) & ~@as(u64, 3);
    }
    pub fn write(t: *const Names, w: *msf.Stream) msf.Error!void {
        try w.u32_(0xeffe_effe);
        try w.u32_(1); // the hash
        try w.u32_(@intCast(padded(t.n)));
        try w.bytes(t.bytes[0..t.n]);
        try w.alignZero(4);
        try w.u32_(@intCast(t.slots.len));
        for (t.slots) |x| try w.u32_(x);
        try w.u32_(t.count);
        try w.done();
    }
};
