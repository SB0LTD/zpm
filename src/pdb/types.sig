//! The tables of type records and id records: each record once, found by its content.

const std = @import("std");
const cv = @import("cv.sig");
const hash = @import("hash.sig");
const msf = @import("msf.sig");

pub const Error = error{ NoSpace, TooLong, Invalid };

pub const Table = struct {
    /// The records, one after the other.
    bytes: []u8,
    n: usize = 0,
    /// Where each record starts, and a hash of it.
    starts: []u32,
    hashes: []u32,
    count: u32 = 0,
    /// The number of a record plus one, or 0; the length is a power of two.
    slots: []u32,

    pub fn init(bytes: []u8, starts: []u32, hashes: []u32, slots: []u32) Table {
        @memset(slots, 0);
        return .{ .bytes = bytes, .starts = starts, .hashes = hashes, .slots = slots };
    }
    /// Whether another record of this size has room.
    pub fn fits(t: *const Table, len: usize) bool {
        return len <= t.bytes.len - t.n and t.count < t.starts.len and t.count < t.hashes.len and
            (@as(usize, t.count) + 1) * 4 <= t.slots.len * 3;
    }
    /// Moves to larger memory. The old memory is the caller's again.
    pub fn grow(t: *Table, bytes: []u8, starts: []u32, hashes: []u32, slots: []u32) Error!void {
        if (bytes.len < t.n or starts.len < t.count or hashes.len < t.count or slots.len <= t.count)
            return error.NoSpace;
        @memcpy(bytes[0..t.n], t.bytes[0..t.n]);
        @memcpy(starts[0..t.count], t.starts[0..t.count]);
        @memcpy(hashes[0..t.count], t.hashes[0..t.count]);
        @memset(slots, 0);
        for (hashes[0..t.count], 0..) |h, i| {
            var at = h & (slots.len - 1);
            while (slots[at] != 0) at = (at + 1) & (slots.len - 1);
            slots[at] = @intCast(i + 1);
        }
        t.* = .{ .bytes = bytes, .n = t.n, .starts = starts, .hashes = hashes, .count = t.count, .slots = slots };
    }

    /// The index of the record, which has its length in front. A record that is there already
    /// keeps its index.
    pub fn add(t: *Table, rec: []const u8) Error!u32 {
        if (rec.len < 4 or rec.len % 4 != 0 or cv.get(u16, rec, 0) != rec.len - 2) return error.Invalid;
        const h: u32 = @truncate(std.hash.Wyhash.hash(0, rec));
        var at = h & (t.slots.len - 1);
        while (t.slots[at] != 0) : (at = (at + 1) & (t.slots.len - 1)) {
            const i = t.slots[at] - 1;
            if (t.hashes[i] == h and std.mem.eql(u8, t.record(i), rec)) return cv.first_index + i;
        }
        if (!t.fits(rec.len)) return error.NoSpace;
        const i = t.count;
        @memcpy(t.bytes[t.n..][0..rec.len], rec);
        t.starts[i] = @intCast(t.n);
        t.hashes[i] = h;
        t.slots[at] = i + 1;
        t.n += rec.len;
        t.count += 1;
        return cv.first_index + i;
    }
    /// By number, from 0.
    pub fn record(t: *const Table, i: u32) []const u8 {
        const start = t.starts[i];
        return t.bytes[start..][0 .. @as(usize, cv.get(u16, t.bytes, start)) + 2];
    }
    /// By index; null: a basic type, or none.
    pub fn get(t: *const Table, type_index: u32) ?[]const u8 {
        if (type_index < cv.first_index or type_index - cv.first_index >= t.count) return null;
        return t.record(type_index - cv.first_index);
    }

    // The streams: the table itself and what is needed to look things up in it.

    pub fn streamSize(t: *const Table) u64 {
        return header_size + @as(u64, t.n);
    }
    pub fn hashStreamSize(t: *const Table) u64 {
        return 4 * @as(u64, t.count) + 8 * @as(u64, t.marks());
    }
    /// How many records are listed with their offset: the first one of every 8 KiB.
    fn marks(t: *const Table) u32 {
        var n: u32 = 0;
        for (0..t.count) |i| n += @intFromBool(t.marked(i));
        return n;
    }
    fn marked(t: *const Table, i: usize) bool {
        return i == 0 or t.starts[i] / mark_every != t.starts[i - 1] / mark_every;
    }

    pub fn write(t: *const Table, w: *msf.Stream, hash_stream: u16) msf.Error!void {
        try w.u32_(20040203);
        try w.u32_(header_size);
        try w.u32_(cv.first_index);
        try w.u32_(cv.first_index + t.count);
        try w.u32_(@intCast(t.n));
        try w.u16_(hash_stream);
        try w.u16_(msf.no_stream);
        try w.u32_(4); // bytes per hash
        try w.u32_(buckets);
        try w.u32_(0);
        try w.u32_(4 * t.count);
        try w.u32_(4 * t.count);
        try w.u32_(8 * t.marks());
        try w.u32_(4 * t.count + 8 * t.marks());
        try w.u32_(0); // types that were moved to the front of their bucket
        try w.bytes(t.bytes[0..t.n]);
        try w.done();
    }
    pub fn writeHashes(t: *const Table, w: *msf.Stream) msf.Error!void {
        for (0..t.count) |i| try w.u32_(lookupHash(t.record(@intCast(i))) % buckets);
        for (0..t.count) |i| if (t.marked(i)) {
            try w.u32_(cv.first_index + @as(u32, @intCast(i)));
            try w.u32_(t.starts[i]);
        };
        try w.done();
    }
};

const header_size = 56;
const mark_every = 8 << 10;
const buckets = 0x3ffff;

/// Debuggers find structs, unions and enums by name; a forward reference and everything else by
/// the whole record.
fn lookupHash(rec: []const u8) u32 {
    const name_at: usize = switch (cv.get(u16, rec, 2)) {
        cv.LF.class, cv.LF.structure, cv.LF.interface => 20,
        cv.LF.@"union" => 12,
        cv.LF.@"enum" => 16,
        // By the bytes of the type it is about.
        cv.LF.udt_src_line, cv.LF.udt_mod_src_line => return if (rec.len >= 8) hash.string(rec[4..8]) else 0,
        else => return hash.buffer(rec),
    };
    if (rec.len <= name_at) return hash.buffer(rec);
    const property = cv.get(u16, rec, 6);
    if (property & cv.Property.forward != 0) return hash.buffer(rec);
    var names = rec[name_at..];
    if (cv.get(u16, rec, 2) != cv.LF.@"enum") {
        const number_size = cv.numberSize(names) catch return hash.buffer(rec);
        names = names[number_size..];
    }
    const len = std.mem.indexOfScalar(u8, names, 0) orelse return hash.buffer(rec);
    const name = names[0..len];
    const has_unique = property & cv.Property.unique_name != 0;
    if (has_unique and nameless(name)) return hash.buffer(rec);
    if (property & cv.Property.scoped == 0) return hash.string(name);
    if (!has_unique) return hash.buffer(rec);
    const unique = names[len + 1 ..];
    const unique_len = std.mem.indexOfScalar(u8, unique, 0) orelse return hash.buffer(rec);
    return hash.string(unique[0..unique_len]);
}
fn nameless(name: []const u8) bool {
    return std.mem.eql(u8, name, "<unnamed-tag>") or std.mem.eql(u8, name, "__unnamed") or
        std.mem.endsWith(u8, name, "::<unnamed-tag>") or std.mem.endsWith(u8, name, "::__unnamed");
}
