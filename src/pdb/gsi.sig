//! The indexes of the symbols a debugger looks up by name (globals and publics) or by address
//! (publics).

const std = @import("std");
const cv = @import("cv.sig");
const hash = @import("hash.sig");
const msf = @import("msf.sig");

const buckets = 4096;
/// One bit per bucket, and one word more.
const bitmap_words = buckets / 32 + 1;
const row_size = 8;
/// What the bucket offsets count with: the size of a row in the memory of a 32-bit reader.
const row_memory = 12;

pub const Entry = struct {
    /// Of the record in the symbol stream.
    offset: u32,
    bucket: u32,
};

/// The name of a symbol that has a place in these indexes.
pub fn nameOf(record: []const u8) ?[]const u8 {
    if (record.len < 4) return null;
    const at: usize = switch (cv.get(u16, record, 2)) {
        cv.S.pub32, cv.S.procref, cv.S.lprocref, cv.S.dataref => 14,
        cv.S.gdata32, cv.S.ldata32, cv.S.gthread32, cv.S.lthread32, cv.S.gmandata, cv.S.lmandata => 14,
        cv.S.udt, cv.S.coboludt => 8,
        cv.S.constant, cv.S.manconstant => c: {
            if (record.len < 8) return null;
            break :c 8 + (cv.numberSize(record[8..]) catch return null);
        },
        else => return null,
    };
    if (at > record.len) return null;
    return std.mem.sliceTo(record[at..], 0);
}

pub fn recordAt(symbols: []const u8, offset: u32) []const u8 {
    return symbols[offset..][0 .. @as(usize, cv.get(u16, symbols, offset)) + 2];
}

/// How many records there are in `symbols`.
pub fn count(symbols: []const u8) error{Invalid}!usize {
    var n: usize = 0;
    var at: usize = 0;
    while (at < symbols.len) : (n += 1) {
        if (symbols.len - at < 4) return error.Invalid;
        const len = @as(usize, cv.get(u16, symbols, at)) + 2;
        if (len < 4 or len % 4 != 0 or len > symbols.len - at) return error.Invalid;
        at += len;
    }
    return n;
}

pub const Index = struct {
    entries: []Entry,

    /// Lists the records of `symbols[from..to]`, each content once. `entries`: room for all.
    pub fn init(symbols: []const u8, from: usize, to: usize, entries: []Entry) error{ Invalid, NoSpace }!Index {
        var n: usize = 0;
        var at = from;
        _ = try count(symbols[from..to]);
        while (at < to) {
            const record = recordAt(symbols, @intCast(at));
            const name = nameOf(record) orelse return error.Invalid;
            if (n == entries.len) return error.NoSpace;
            entries[n] = .{ .offset = @intCast(at), .bucket = hash.string(name) % buckets };
            n += 1;
            at += record.len;
        }
        std.mem.sortUnstable(Entry, entries[0..n], symbols, before);
        var kept: usize = 0;
        for (entries[0..n]) |e| {
            if (kept > 0 and sameRecord(symbols, entries[kept - 1], e)) continue;
            entries[kept] = e;
            kept += 1;
        }
        return .{ .entries = entries[0..kept] };
    }
    fn sameRecord(symbols: []const u8, a: Entry, b: Entry) bool {
        return std.mem.eql(u8, recordAt(symbols, a.offset), recordAt(symbols, b.offset));
    }
    /// By bucket, then the order in which readers expect the names of one: shorter ones first,
    /// then by letters without case. Equal records end up next to each other.
    fn before(symbols: []const u8, a: Entry, b: Entry) bool {
        if (a.bucket != b.bucket) return a.bucket < b.bucket;
        const x = recordAt(symbols, a.offset);
        const y = recordAt(symbols, b.offset);
        const xn = nameOf(x).?;
        const yn = nameOf(y).?;
        if (xn.len != yn.len) return xn.len < yn.len;
        const fold = ascii(xn) and ascii(yn);
        for (xn, yn) |p, q| {
            const pl = if (fold) std.ascii.toLower(p) else p;
            const ql = if (fold) std.ascii.toLower(q) else q;
            if (pl != ql) return pl < ql;
        }
        return switch (std.mem.order(u8, x, y)) {
            .lt => true,
            .gt => false,
            .eq => a.offset < b.offset,
        };
    }
    fn ascii(x: []const u8) bool {
        for (x) |c| if (c >= 0x80) return false;
        return true;
    }

    fn usedBuckets(x: *const Index) usize {
        var n: usize = 0;
        for (x.entries, 0..) |e, i| n += @intFromBool(i == 0 or x.entries[i - 1].bucket != e.bucket);
        return n;
    }
    pub fn size(x: *const Index) u64 {
        return 16 + row_size * @as(u64, x.entries.len) + 4 * (bitmap_words + @as(u64, x.usedBuckets()));
    }
    pub fn write(x: *const Index, w: *msf.Stream) msf.Error!void {
        try w.u32_(0xffff_ffff);
        try w.u32_(0xeffe_0000 + 19990810);
        try w.u32_(@intCast(row_size * x.entries.len));
        try w.u32_(@intCast(4 * (bitmap_words + x.usedBuckets())));
        for (x.entries) |e| {
            try w.u32_(e.offset + 1);
            try w.u32_(1); // uses
        }
        var bitmap: [bitmap_words]u32 = @splat(0);
        for (x.entries) |e| bitmap[e.bucket / 32] |= @as(u32, 1) << @intCast(e.bucket % 32);
        for (bitmap) |b| try w.u32_(b);
        for (x.entries, 0..) |e, i| {
            if (i == 0 or x.entries[i - 1].bucket != e.bucket) try w.u32_(@intCast(row_memory * i));
        }
    }
};

const publics_header = 28;

pub fn publicsSize(x: *const Index) u64 {
    return publics_header + x.size() + 4 * @as(u64, x.entries.len);
}
/// `by_address`: room for one number per entry.
pub fn writePublics(x: *const Index, symbols: []const u8, sections: u32, by_address: []u32, w: *msf.Stream) msf.Error!void {
    if (by_address.len < x.entries.len) return error.NoSpace;
    try w.u32_(@intCast(x.size()));
    try w.u32_(@intCast(4 * x.entries.len));
    try w.zeros(8); // thunks
    try w.zeros(8);
    try w.u32_(sections);
    try x.write(w);
    const all = by_address[0..x.entries.len];
    for (all, x.entries) |*to, e| to.* = e.offset;
    std.mem.sortUnstable(u32, all, symbols, lowerAddress);
    for (all) |offset| try w.u32_(offset);
    try w.done();
}
fn lowerAddress(symbols: []const u8, a: u32, b: u32) bool {
    const sa = cv.get(u16, symbols, a + 12);
    const sb = cv.get(u16, symbols, b + 12);
    if (sa != sb) return sa < sb;
    const oa = cv.get(u32, symbols, a + 8);
    const ob = cv.get(u32, symbols, b + 8);
    if (oa != ob) return oa < ob;
    return a < b;
}
