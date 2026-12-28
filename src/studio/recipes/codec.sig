//! The page compressions of Parquet files: Snappy (its raw block form), gzip
//! and Zstandard. The unpacked size is known before, so everything goes
//! straight into the caller's memory. Data comes from strangers: every copy
//! is checked.
const std = @import("std");

pub const Error = error{ Damaged, TooLarge };

/// `gzip` and `zstd` need this much room behind the unpacked bytes: a block
/// is written before its true length is known.
pub const slack: usize = 128 << 10;

/// Snappy, raw block format. `out` must be exactly the unpacked size.
pub fn snappy(in: []const u8, out: []u8) Error!void {
    var i: usize = 0;
    var size: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        if (i == in.len or shift > 28) return error.Damaged;
        const b = in[i];
        i += 1;
        size |= @as(u64, b & 0x7F) << shift;
        if (b & 0x80 == 0) break;
        shift += 7;
    }
    if (size != out.len) return error.Damaged;
    var n: usize = 0;
    while (i < in.len) {
        const tag = in[i];
        i += 1;
        if (tag & 3 == 0) {
            var len: usize = tag >> 2;
            if (len >= 60) {
                const extra = len - 59;
                if (in.len - i < extra) return error.Damaged;
                len = 0;
                for (0..extra) |k| len |= @as(usize, in[i + k]) << @intCast(8 * k);
                i += extra;
            }
            len += 1;
            if (len > in.len - i or len > out.len - n) return error.Damaged;
            @memcpy(out[n..][0..len], in[i..][0..len]);
            i += len;
            n += len;
            continue;
        }
        var len: usize = (tag >> 2) + 1;
        var offset: usize = 0;
        const extra: usize = switch (tag & 3) {
            1 => 1,
            2 => 2,
            else => 4,
        };
        if (in.len - i < extra) return error.Damaged;
        for (0..extra) |k| offset |= @as(usize, in[i + k]) << @intCast(8 * k);
        i += extra;
        if (tag & 3 == 1) {
            len = ((tag >> 2) & 7) + 4;
            offset |= @as(usize, tag >> 5) << 8;
        }
        if (offset == 0 or offset > n or len > out.len - n) return error.Damaged;
        if (offset >= len) {
            @memcpy(out[n..][0..len], out[n - offset ..][0..len]);
        } else for (0..len) |k| {
            out[n + k] = out[n + k - offset];
        }
        n += len;
    }
    if (n != out.len) return error.Damaged;
}

/// One or more gzip members. `room` is the unpacked size and `slack`.
pub fn gzip(in: []const u8, room: []u8, size: usize) Error!void {
    if (room.len < size + slack) return error.TooLarge;
    var reader: std.Io.Reader = .fixed(in);
    var writer: std.Io.Writer = .fixed(room);
    while (reader.bufferedLen() > 0) {
        var d = std.compress.flate.Decompress.init(&reader, .gzip, &.{});
        _ = d.reader.streamRemaining(&writer) catch return error.Damaged;
        if (writer.end > size) return error.Damaged;
    }
    if (writer.end != size) return error.Damaged;
}

pub fn zstd(in: []const u8, room: []u8, size: usize) Error!void {
    if (room.len < size + slack) return error.TooLarge;
    var reader: std.Io.Reader = .fixed(in);
    var writer: std.Io.Writer = .fixed(room);
    var d = std.compress.zstd.Decompress.init(&reader, &.{}, .{ .window_len = 128 << 20 });
    while (true) {
        _ = d.reader.stream(&writer, .unlimited) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.Damaged,
        };
        if (writer.end > size) return error.Damaged;
    }
    if (writer.end != size) return error.Damaged;
}

const testing = std.testing;
test "codec: snappy literals, copies, overlaps and damage" {
    var out: [21]u8 = undefined;
    // "abcd", a copy of 8 from 4 back, "xyz", a copy of 6 from 3 back
    const packed_ = [_]u8{21} ++ .{3 << 2} ++ "abcd".* ++ .{ ((8 - 4) << 2) | 1, 4 } ++ .{2 << 2} ++ "xyz".* ++ .{ ((6 - 1) << 2) | 2, 3, 0 };
    try snappy(&packed_, &out);
    try testing.expectEqualStrings("abcdabcdabcdxyzxyzxyz", &out);
    try testing.expectError(error.Damaged, snappy(packed_[0 .. packed_.len - 1], &out));
    try testing.expectError(error.Damaged, snappy(&packed_, out[0..20]));
    // A copy from before the start.
    try testing.expectError(error.Damaged, snappy(&.{ 5, 0, 'a', 1, 9 }, out[0..5]));
    // Anything at all: no crash.
    var random = std.Random.DefaultPrng.init(3);
    var junk: [64]u8 = undefined;
    for (0..5000) |_| {
        random.random().bytes(&junk);
        junk[0] = 21;
        snappy(&junk, &out) catch {};
    }
}
