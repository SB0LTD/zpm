//! Declarative partitioning helpers (regression round 2, partitioning lane;
//! Layer 0): PostgreSQL's hash-partition hashing (hashfn.c lookup3,
//! hash_combine64 and the per-type *extended support functions), the
//! compact encoding of a partition's bound values and the range-bound
//! comparisons of partbounds.c (partition_rbound_cmp and
//! partition_rbound_datum_cmp). Allocator-free; no statement state.
const std = @import("std");
const types = @import("types.sig");

/// partbounds.h HASH_PARTITION_SEED.
pub const hash_partition_seed: u64 = 0x7A5B22367996DCFD;

/// A range bound datum's kind; the order compares as PostgreSQL's
/// PartitionRangeDatumKind (MINVALUE < VALUE < MAXVALUE).
pub const RangeKind = enum(u8) { value = 0, minvalue = 1, maxvalue = 2 };

pub fn kindOrder(kind: u8) i8 {
    return switch (kind) {
        1 => -1,
        2 => 1,
        else => 0,
    };
}

/// hashfn.h hash_combine64.
pub fn hashCombine64(a: u64, b: u64) u64 {
    return a ^ (b +% 0x49a0f4dd15e5a8e3 +% (a << 54) +% (a >> 7));
}

inline fn rot(x: u32, k: u5) u32 {
    return std.math.rotl(u32, x, k);
}

const Triple = struct {
    a: u32,
    b: u32,
    c: u32,

    fn mix(t: *Triple) void {
        t.a -%= t.c;
        t.a ^= rot(t.c, 4);
        t.c +%= t.b;
        t.b -%= t.a;
        t.b ^= rot(t.a, 6);
        t.a +%= t.c;
        t.c -%= t.b;
        t.c ^= rot(t.b, 8);
        t.b +%= t.a;
        t.a -%= t.c;
        t.a ^= rot(t.c, 16);
        t.c +%= t.b;
        t.b -%= t.a;
        t.b ^= rot(t.a, 19);
        t.a +%= t.c;
        t.c -%= t.b;
        t.c ^= rot(t.b, 4);
        t.b +%= t.a;
    }

    fn final(t: *Triple) void {
        t.c ^= t.b;
        t.c -%= rot(t.b, 14);
        t.a ^= t.c;
        t.a -%= rot(t.c, 11);
        t.b ^= t.a;
        t.b -%= rot(t.a, 25);
        t.c ^= t.b;
        t.c -%= rot(t.b, 16);
        t.a ^= t.c;
        t.a -%= rot(t.c, 4);
        t.b ^= t.a;
        t.b -%= rot(t.a, 14);
        t.c ^= t.b;
        t.c -%= rot(t.b, 24);
    }

    fn seeded(initial: u32, seed: u64) Triple {
        var t: Triple = .{ .a = initial, .b = initial, .c = initial };
        if (seed != 0) {
            t.a +%= @truncate(seed >> 32);
            t.b +%= @truncate(seed);
            t.mix();
        }
        return t;
    }
};

fn word(k: []const u8) u32 {
    return @as(u32, k[0]) | (@as(u32, k[1]) << 8) | (@as(u32, k[2]) << 16) | (@as(u32, k[3]) << 24);
}

/// hashfn.c hash_bytes_extended (little-endian byte order).
pub fn hashBytesExtended(key: []const u8, seed: u64) u64 {
    var k = key;
    var t = Triple.seeded(0x9e3779b9 +% @as(u32, @truncate(key.len)) +% 3923095, seed);
    while (k.len >= 12) {
        t.a +%= word(k[0..4]);
        t.b +%= word(k[4..8]);
        t.c +%= word(k[8..12]);
        t.mix();
        k = k[12..];
    }
    const len = k.len;
    if (len >= 11) t.c +%= @as(u32, k[10]) << 24;
    if (len >= 10) t.c +%= @as(u32, k[9]) << 16;
    if (len >= 9) t.c +%= @as(u32, k[8]) << 8;
    if (len >= 8) t.b +%= @as(u32, k[7]) << 24;
    if (len >= 7) t.b +%= @as(u32, k[6]) << 16;
    if (len >= 6) t.b +%= @as(u32, k[5]) << 8;
    if (len >= 5) t.b +%= k[4];
    if (len >= 4) t.a +%= @as(u32, k[3]) << 24;
    if (len >= 3) t.a +%= @as(u32, k[2]) << 16;
    if (len >= 2) t.a +%= @as(u32, k[1]) << 8;
    if (len >= 1) t.a +%= k[0];
    t.final();
    return (@as(u64, t.b) << 32) | t.c;
}

/// hashfn.c hash_bytes_uint32_extended.
pub fn hashUint32Extended(k: u32, seed: u64) u64 {
    var t = Triple.seeded(0x9e3779b9 +% 4 +% 3923095, seed);
    t.a +%= k;
    t.final();
    return (@as(u64, t.b) << 32) | t.c;
}

/// hashint8extended.
pub fn hashInt8Extended(value: i64, seed: u64) u64 {
    const bits: u64 = @bitCast(value);
    var lohalf: u32 = @truncate(bits);
    const hihalf: u32 = @truncate(bits >> 32);
    lohalf ^= if (value >= 0) hihalf else ~hihalf;
    return hashUint32Extended(lohalf, seed);
}

/// hashfloat8extended (hashfloat4extended widens first).
pub fn hashFloat8Extended(value: f64, seed: u64) u64 {
    if (value == 0) return seed;
    const normalized: f64 = if (std.math.isNan(value)) std.math.nan(f64) else value;
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, @bitCast(normalized), .little);
    return hashBytesExtended(&bytes, seed);
}

/// bpchar's significant length (bcTruelen): trailing spaces dropped.
pub fn bpcharTrue(bytes: []const u8) []const u8 {
    var len = bytes.len;
    while (len > 0 and bytes[len - 1] == ' ') len -= 1;
    return bytes[0..len];
}

pub fn Bounds(comptime config: types.Config) type {
    const V = types.Values(config);
    return struct {
        /// The type-specific extended hash of a non-NULL key value (the
        /// default hash operator class of its type), or null when the type
        /// has none here.
        pub fn hashCell(cell: *const V.Cell, data_type: types.DataType, seed: u64) ?u64 {
            switch (cell.*) {
                .integer => |value| return switch (data_type) {
                    .integer, .money, .timestamp, .timestamptz, .time, .pg_lsn, .xid8 => hashInt8Extended(value, seed),
                    .boolean, .pg_internal_char => hashUint32Extended(@bitCast(@as(i32, @truncate(value))), seed),
                    else => hashUint32Extended(@bitCast(@as(i32, @truncate(value))), seed),
                },
                .boolean => |value| return hashUint32Extended(@intFromBool(value), seed),
                .date => |value| return hashUint32Extended(@bitCast(value), seed),
                .timestamp, .timestamptz, .time, .money => |value| return hashInt8Extended(value, seed),
                .float8 => |value| return hashFloat8Extended(value, seed),
                .float4 => |value| return hashFloat8Extended(value, seed),
                .text, .bytea => |*text| return hashBytesExtended(text.slice(), seed),
                .bpchar => |*text| return hashBytesExtended(bpcharTrue(text.slice()), seed),
                .uuid => |*value| return hashBytesExtended(std.mem.asBytes(value), seed),
                else => return null,
            }
        }

        /// Appends a value to an encoded bound: its tag, then the payload
        /// (text-like payloads as a u16 length and bytes). False when it
        /// does not fit.
        pub fn encode(data: []u8, len: *u16, cell: *const V.Cell) bool {
            var at: usize = len.*;
            if (at + 1 > data.len) return false;
            data[at] = @intFromEnum(@as(V.CellTag, cell.*));
            at += 1;
            switch (cell.*) {
                .null_value => {},
                inline else => |payload| {
                    if (@TypeOf(payload) == V.Text) {
                        const bytes = payload.slice();
                        if (bytes.len > V.Text.inline_capacity or at + 2 + bytes.len > data.len) return false;
                        std.mem.writeInt(u16, data[at..][0..2], @intCast(bytes.len), .little);
                        @memcpy(data[at + 2 ..][0..bytes.len], bytes);
                        at += 2 + bytes.len;
                    } else {
                        const raw = std.mem.asBytes(&payload);
                        if (at + raw.len > data.len) return false;
                        @memcpy(data[at..][0..raw.len], raw);
                        at += raw.len;
                    }
                },
            }
            len.* = @intCast(at);
            return true;
        }

        /// The value encoded at `at.*`; advances past it.
        pub fn decode(data: []const u8, at: *usize) V.Cell {
            const tag: V.CellTag = @enumFromInt(data[at.*]);
            at.* += 1;
            switch (tag) {
                .null_value => return .null_value,
                inline else => |known| {
                    const Payload = @FieldType(V.Cell, @tagName(known));
                    if (Payload == V.Text) {
                        const n = std.mem.readInt(u16, data[at.*..][0..2], .little);
                        var text: V.Text = .{ .len = n };
                        @memcpy(text.bytes[0..n], data[at.* + 2 ..][0..n]);
                        at.* += 2 + n;
                        return @unionInit(V.Cell, @tagName(known), text);
                    } else {
                        var payload: Payload = undefined;
                        @memcpy(std.mem.asBytes(&payload), data[at.*..][0..@sizeOf(Payload)]);
                        at.* += @sizeOf(Payload);
                        return @unionInit(V.Cell, @tagName(known), payload);
                    }
                },
            }
        }

        /// partition_rbound_cmp: bound 1 (datums, kinds, lower?) against
        /// bound 2; an exclusive bound is the smaller of two equal ones.
        pub fn rangeBoundCompare(datums1: []const V.Cell, kinds1: []const u8, lower1: bool, datums2: []const V.Cell, kinds2: []const u8, lower2: bool) i8 {
            var cmp: i8 = 0;
            for (datums1, kinds1, datums2, kinds2) |*d1, k1, *d2, k2| {
                const o1 = kindOrder(k1);
                const o2 = kindOrder(k2);
                if (o1 < o2) return -1;
                if (o1 > o2) return 1;
                if (o1 != 0) break;
                cmp = V.compare(d1, d2);
                if (cmp != 0) break;
            }
            if (cmp == 0 and lower1 != lower2) cmp = if (lower1) 1 else -1;
            return cmp;
        }

        /// The key column that decides rangeBoundCompare (the absolute
        /// value partition_rbound_cmp returns, from 1).
        pub fn rangeBoundColumn(datums1: []const V.Cell, kinds1: []const u8, datums2: []const V.Cell, kinds2: []const u8) usize {
            var column: usize = 0;
            for (datums1, kinds1, datums2, kinds2) |*d1, k1, *d2, k2| {
                column += 1;
                if (kindOrder(k1) != kindOrder(k2) or kindOrder(k1) != 0) break;
                if (V.compare(d1, d2) != 0) break;
            }
            return column;
        }

        /// partition_rbound_datum_cmp: a bound against a key tuple.
        pub fn rangeDatumCompare(datums: []const V.Cell, kinds: []const u8, key: []const V.Cell) i8 {
            for (datums, kinds, key) |*d, kind, *k| {
                if (kind == @intFromEnum(RangeKind.minvalue)) return -1;
                if (kind == @intFromEnum(RangeKind.maxvalue)) return 1;
                const cmp = V.compare(d, k);
                if (cmp != 0) return cmp;
            }
            return 0;
        }
    };
}
