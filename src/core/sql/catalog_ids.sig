//! Additional catalog identifier types (Layer 0): pg_lsn and xid8, after
//! PostgreSQL's pg_lsn.c and xid8funcs.c.
//!
//! pg_lsn (OID 3220) is a 64-bit WAL position written as two hexadecimal
//! halves `X/Y` of one to eight digits each, with nothing else around them
//! (22P02 otherwise). Output is `%X/%X` (upper case, no zero padding).
//! xid8 (OID 5069) is a 64-bit full transaction id. Its input is
//! uint64in_subr: strtou64 with base 0 (decimal, 0x hex or 0 octal),
//! leading and trailing whitespace allowed, an optional sign (a negative
//! value wraps modulo 2^64, as strtoull does), 22003 on overflow and 22P02
//! otherwise. Output is unsigned decimal. Both compare as unsigned 64-bit
//! integers.
const std = @import("std");
const types = @import("types.sig");
const Error = types.Error;

fn hexDigit(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

/// pg_lsn_in_internal.
pub fn parseLsn(input: []const u8) Error!u64 {
    var at: usize = 0;
    var high: u64 = 0;
    while (at < input.len and at < 9) : (at += 1) {
        const digit = hexDigit(input[at]) orelse break;
        high = (high << 4) | digit;
    }
    const high_len = at;
    if (high_len < 1 or high_len > 8 or at == input.len or input[at] != '/') return error.InvalidTextRepresentation;
    at += 1;
    const start = at;
    var low: u64 = 0;
    while (at < input.len and at - start < 9) : (at += 1) {
        const digit = hexDigit(input[at]) orelse break;
        low = (low << 4) | digit;
    }
    const low_len = at - start;
    if (low_len < 1 or low_len > 8 or at != input.len) return error.InvalidTextRepresentation;
    return (high << 32) | low;
}

fn hexText(value: u32, buffer: []u8) usize {
    const digits = "0123456789ABCDEF";
    var scratch: [8]u8 = undefined;
    var index: usize = scratch.len;
    var rest = value;
    while (true) {
        index -= 1;
        scratch[index] = digits[rest & 15];
        rest >>= 4;
        if (rest == 0) break;
    }
    @memcpy(buffer[0 .. scratch.len - index], scratch[index..]);
    return scratch.len - index;
}

/// pg_lsn_out: `%X/%X` (at most 17 bytes).
pub fn formatLsn(value: u64, buffer: []u8) []const u8 {
    var at = hexText(@truncate(value >> 32), buffer);
    buffer[at] = '/';
    at += 1;
    at += hexText(@truncate(value), buffer[at..]);
    return buffer[0..at];
}

fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
}

/// xid8in (uint64in_subr with strtou64(s, &end, 0)).
pub fn parseXid8(input: []const u8) Error!u64 {
    var at: usize = 0;
    while (at < input.len and space(input[at])) at += 1;
    var negative = false;
    if (at < input.len and (input[at] == '+' or input[at] == '-')) {
        negative = input[at] == '-';
        at += 1;
    }
    var base: u64 = 10;
    if (at + 1 < input.len and input[at] == '0' and (input[at + 1] == 'x' or input[at + 1] == 'X') and
        at + 2 < input.len and hexDigit(input[at + 2]) != null)
    {
        base = 16;
        at += 2;
    } else if (at < input.len and input[at] == '0') base = 8;
    const start = at;
    var value: u64 = 0;
    var overflow = false;
    while (at < input.len) : (at += 1) {
        const digit = hexDigit(input[at]) orelse break;
        if (digit >= base) break;
        const shifted = @mulWithOverflow(value, base);
        const added = @addWithOverflow(shifted[0], digit);
        if (shifted[1] != 0 or added[1] != 0) overflow = true;
        value = added[0];
    }
    if (at == start) return error.InvalidTextRepresentation;
    if (overflow) return error.NumericValueOutOfRange;
    while (at < input.len and space(input[at])) at += 1;
    if (at != input.len) return error.InvalidTextRepresentation;
    return if (negative) 0 -% value else value;
}

/// xidin (uint32in_subr: strtoul(s, &end, 0) on a 64-bit unsigned long):
/// a value that is neither a uint32 nor an int32 once converted is out of
/// range; negatives wrap.
pub fn parseXid(input: []const u8) Error!u32 {
    const value = try parseXid8(input);
    if (value <= 0xffffffff) return @intCast(value);
    const signed: i64 = @bitCast(value);
    if (signed >= -2147483648 and signed < 0) return @truncate(value);
    return error.NumericValueOutOfRange;
}

/// xid8out: unsigned decimal (at most 20 bytes).
pub fn formatXid8(value: u64, buffer: []u8) []const u8 {
    var scratch: [20]u8 = undefined;
    var index: usize = scratch.len;
    var rest = value;
    while (true) {
        index -= 1;
        scratch[index] = @intCast('0' + rest % 10);
        rest /= 10;
        if (rest == 0) break;
    }
    @memcpy(buffer[0 .. scratch.len - index], scratch[index..]);
    return buffer[0 .. scratch.len - index];
}

// ---- pg_snapshot / txid_snapshot (xid8funcs.c) -------------------------
//
// A snapshot value is its canonical text `xmin:xmax:xip,xip,...` (the
// in-progress ids ascending, duplicates dropped), held in a text cell.

/// strtou64(s, &end, 10) as parse_snapshot reads each id: leading
/// whitespace and a sign, digits; ids above INT64_MAX are refused (the
/// FullTransactionId range the input admits).
fn snapshotId(input: []const u8, at: *usize) Error!u64 {
    var index = at.*;
    while (index < input.len and space(input[index])) index += 1;
    var negative = false;
    if (index < input.len and (input[index] == '+' or input[index] == '-')) {
        negative = input[index] == '-';
        index += 1;
    }
    const start = index;
    var value: u64 = 0;
    while (index < input.len and input[index] >= '0' and input[index] <= '9') : (index += 1) {
        const shifted = @mulWithOverflow(value, 10);
        const added = @addWithOverflow(shifted[0], input[index] - '0');
        if (shifted[1] != 0 or added[1] != 0) return error.InvalidTextRepresentation;
        value = added[0];
    }
    if (index == start) {
        // No digits: strtou64 returns 0 and leaves the cursor.
        return 0;
    }
    at.* = index;
    if (negative) value = 0 -% value;
    if (value > 0x7fffffffffffffff) return error.InvalidTextRepresentation;
    return value;
}

/// parse_snapshot: the canonical text of snapshot `input` into `out`
/// (22P02 for a malformed one: invalid ids, xmax before xmin, ids outside
/// [xmin, xmax) or out of order).
pub fn canonicalSnapshot(input: []const u8, out: []u8) Error![]const u8 {
    var at: usize = 0;
    const xmin = try snapshotId(input, &at);
    if (at >= input.len or input[at] != ':') return error.InvalidTextRepresentation;
    at += 1;
    const xmax = try snapshotId(input, &at);
    if (at >= input.len or input[at] != ':') return error.InvalidTextRepresentation;
    at += 1;
    if (xmin == 0 or xmax == 0 or xmax < xmin) return error.InvalidTextRepresentation;
    var length: usize = 0;
    try putSnapshotId(out, &length, xmin);
    try putSnapshotByte(out, &length, ':');
    try putSnapshotId(out, &length, xmax);
    try putSnapshotByte(out, &length, ':');
    var last: u64 = 0;
    var count: usize = 0;
    while (at < input.len) {
        const before = at;
        const value = try snapshotId(input, &at);
        _ = before;
        if (value < xmin or value >= xmax or value < last) return error.InvalidTextRepresentation;
        if (count == 0 or value != last) {
            if (count != 0) try putSnapshotByte(out, &length, ',');
            try putSnapshotId(out, &length, value);
            count += 1;
        }
        last = value;
        if (at < input.len and input[at] == ',') {
            at += 1;
        } else if (at < input.len) return error.InvalidTextRepresentation;
    }
    return out[0..length];
}

fn putSnapshotByte(out: []u8, length: *usize, byte: u8) Error!void {
    if (length.* == out.len) return error.TextCapacity;
    out[length.*] = byte;
    length.* += 1;
}

fn putSnapshotId(out: []u8, length: *usize, value: u64) Error!void {
    var scratch: [20]u8 = undefined;
    const text = formatXid8(value, &scratch);
    if (text.len > out.len - length.*) return error.TextCapacity;
    @memcpy(out[length.*..][0..text.len], text);
    length.* += text.len;
}

/// A canonical snapshot's fields.
pub const Snapshot = struct {
    xmin: u64,
    xmax: u64,
    /// The in-progress ids, comma separated.
    xip: []const u8,

    pub fn of(text: []const u8) Snapshot {
        var at: usize = 0;
        const xmin = snapshotId(text, &at) catch 0;
        at += 1;
        const xmax = snapshotId(text, &at) catch 0;
        at += 1;
        return .{ .xmin = xmin, .xmax = xmax, .xip = if (at <= text.len) text[at..] else "" };
    }

    /// The next in-progress id after cursor `at` (start at 0).
    pub fn nextXip(self: *const Snapshot, at: *usize) ?u64 {
        if (at.* >= self.xip.len) return null;
        const value = snapshotId(self.xip, at) catch return null;
        if (at.* < self.xip.len and self.xip[at.*] == ',') at.* += 1;
        return value;
    }

    /// is_visible_fxid: committed before the snapshot (below xmin, or
    /// below xmax and not in progress).
    pub fn visible(self: *const Snapshot, xid: u64) bool {
        if (xid < self.xmin) return true;
        if (xid >= self.xmax) return false;
        var at: usize = 0;
        while (self.nextXip(&at)) |value| {
            if (value == xid) return false;
            if (value > xid) break;
        }
        return true;
    }
};

test "pg_snapshot input" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("12:16:14", try canonicalSnapshot("12:16:14,14", &buffer));
    try std.testing.expectEqualStrings("12:13:", try canonicalSnapshot("12:13:", &buffer));
    try std.testing.expectError(error.InvalidTextRepresentation, canonicalSnapshot("31:12:", &buffer));
    try std.testing.expectError(error.InvalidTextRepresentation, canonicalSnapshot("0:1:", &buffer));
    try std.testing.expectError(error.InvalidTextRepresentation, canonicalSnapshot("12:13:0", &buffer));
    try std.testing.expectError(error.InvalidTextRepresentation, canonicalSnapshot("12:16:14,13", &buffer));
    try std.testing.expectError(error.InvalidTextRepresentation, canonicalSnapshot("1:9223372036854775808:3", &buffer));
    const snap = Snapshot.of("12:20:13,15,18");
    try std.testing.expect(snap.visible(11) and !snap.visible(13) and snap.visible(14) and !snap.visible(20));
}

// ---- tid (tid.c) ----------------------------------------------------------

/// strtoul(text, &end, 10) on a 64-bit unsigned long: leading whitespace,
/// an optional sign (a negative value wraps), decimal digits. `end` is the
/// first byte not read, or 0 (the start) when there are no digits.
fn strtoul10(text: []const u8, end: *usize, overflow: *bool) u64 {
    var at: usize = 0;
    while (at < text.len and space(text[at])) at += 1;
    var negative = false;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) {
        negative = text[at] == '-';
        at += 1;
    }
    const start = at;
    var value: u64 = 0;
    while (at < text.len and text[at] >= '0' and text[at] <= '9') : (at += 1) {
        const shifted = @mulWithOverflow(value, 10);
        const added = @addWithOverflow(shifted[0], text[at] - '0');
        if (shifted[1] != 0 or added[1] != 0) overflow.* = true;
        value = added[0];
    }
    if (at == start) {
        end.* = 0;
        return 0;
    }
    end.* = at;
    if (overflow.*) return std.math.maxInt(u64);
    return if (negative) 0 -% value else value;
}

/// tidin: `(block,offset)`; a cell holds block << 16 | offset.
pub fn parseTid(input: []const u8) Error!u64 {
    var coord: [2]usize = undefined;
    var found: usize = 0;
    var at: usize = 0;
    while (at < input.len and found < 2 and input[at] != ')') : (at += 1) {
        if (input[at] == ',' or (input[at] == '(' and found == 0)) {
            coord[found] = at + 1;
            found += 1;
        }
    }
    if (found < 2) return error.InvalidTextRepresentation;
    var overflow = false;
    var end: usize = 0;
    const block_text = input[coord[0]..];
    const block = strtoul10(block_text, &end, &overflow);
    if (overflow or end >= block_text.len or block_text[end] != ',') return error.InvalidTextRepresentation;
    const truncated: u32 = @truncate(block);
    const widened: i32 = @bitCast(truncated);
    if (block != truncated and block != @as(u64, @bitCast(@as(i64, widened)))) return error.InvalidTextRepresentation;
    const offset_text = input[coord[1]..];
    const offset = strtoul10(offset_text, &end, &overflow);
    if (overflow or end >= offset_text.len or offset_text[end] != ')' or offset > 0xffff) return error.InvalidTextRepresentation;
    return (@as(u64, truncated) << 16) | offset;
}

/// tidout: `(%u,%u)` (at most 18 bytes).
pub fn formatTid(value: u64, buffer: []u8) []const u8 {
    buffer[0] = '(';
    var at: usize = 1;
    at += formatXid8(value >> 16, buffer[at..]).len;
    buffer[at] = ',';
    at += 1;
    at += formatXid8(value & 0xffff, buffer[at..]).len;
    buffer[at] = ')';
    return buffer[0 .. at + 1];
}
