//! Compression of large stored values (docs/SQL_COMPRESSION.md): the two
//! methods PostgreSQL offers for a column, pglz and the LZ4 block format,
//! written from their public format descriptions. Nothing here allocates:
//! the caller gives the output, and the compressors keep their match tables
//! on the stack. The decompressors check every length and offset against
//! both buffers, so damaged input is an error and never an overrun.
//!
//! A stored compressed value is PostgreSQL's payload of one: four bytes
//! little-endian, the raw length in the low 30 bits and the method in the
//! high two, then the method's own data.

const std = @import("std");
const mem = std.mem;

/// The numbers PostgreSQL stores in a value (ToastCompressionId).
pub const Method = enum(u2) {
    pglz = 0,
    lz4 = 1,
    _,

    /// pg_attribute.attcompression's letter.
    pub fn letter(self: Method) u8 {
        return switch (self) {
            .pglz => 'p',
            .lz4 => 'l',
            _ => 0,
        };
    }

    pub fn fromLetter(byte: u8) ?Method {
        return switch (byte) {
            'p' => .pglz,
            'l' => .lz4,
            else => null,
        };
    }

    pub fn name(self: Method) []const u8 {
        return switch (self) {
            .pglz => "pglz",
            .lz4 => "lz4",
            _ => "",
        };
    }

    /// The method a COMPRESSION clause names (already lower case).
    pub fn parse(text: []const u8) ?Method {
        if (mem.eql(u8, text, "pglz")) return .pglz;
        if (mem.eql(u8, text, "lz4")) return .lz4;
        return null;
    }
};

pub const Error = error{CorruptCompressedData};

pub const header_bytes: usize = 4;
pub const max_raw_bytes: usize = (1 << 30) - 1;
/// Values below this are never worth a method's overhead (pglz's
/// PGLZ_strategy_default min_input_size).
pub const min_raw_bytes: usize = 32;

/// The room a compressed value may take to be kept: at least a quarter
/// smaller than the value itself (pglz's own rule; used for both methods,
/// because every read pays for unpacking).
pub fn acceptable(raw_len: usize) usize {
    return raw_len - raw_len / 4;
}

/// Compresses `raw` with `method` into `out`, header first. Null: the
/// result does not fit `out`, or the value cannot be compressed at all.
pub fn pack(method: Method, raw: []const u8, out: []u8) ?usize {
    if (raw.len < min_raw_bytes or raw.len > max_raw_bytes or out.len <= header_bytes) return null;
    const body = out[header_bytes..];
    const len = switch (method) {
        .pglz => pglzCompress(raw, body),
        .lz4 => lz4Compress(raw, body),
        _ => null,
    } orelse return null;
    mem.writeInt(u32, out[0..4], @as(u32, @intCast(raw.len)) | (@as(u32, @intFromEnum(method)) << 30), .little);
    return header_bytes + len;
}

pub const Header = struct { raw_len: usize, method: Method };

/// What a stored compressed value says of itself.
pub fn header(stored: []const u8) Error!Header {
    if (stored.len <= header_bytes) return error.CorruptCompressedData;
    const word = mem.readInt(u32, stored[0..4], .little);
    const method: Method = @enumFromInt(@as(u2, @truncate(word >> 30)));
    if (method != .pglz and method != .lz4) return error.CorruptCompressedData;
    return .{ .raw_len = word & max_raw_bytes, .method = method };
}

/// Restores a stored compressed value into `out`, which the caller sized
/// from header(): exactly raw_len bytes.
pub fn unpack(stored: []const u8, out: []u8) Error!void {
    const head = try header(stored);
    if (out.len != head.raw_len) return error.CorruptCompressedData;
    const body = stored[header_bytes..];
    switch (head.method) {
        .pglz => try pglzDecompress(body, out),
        .lz4 => try lz4Decompress(body, out),
        _ => return error.CorruptCompressedData,
    }
}

/// `len` bytes from `distance` back in `out` to `at`. The ranges may
/// overlap: the bytes repeat with period `distance`.
fn copyMatch(out: []u8, at: usize, distance: usize, len: usize) void {
    if (distance >= len) {
        @memcpy(out[at..][0..len], out[at - distance ..][0..len]);
        return;
    }
    if (distance == 1) {
        @memset(out[at..][0..len], out[at - 1]);
        return;
    }
    for (0..len) |i| out[at + i] = out[at - distance + i];
}

/// Equal bytes at `a` and `b` (a < b) before `end`.
fn matchLength(raw: []const u8, a: usize, b: usize, end: usize) usize {
    var len: usize = 0;
    while (b + len + 8 <= end) {
        const x = mem.readInt(u64, raw[a + len ..][0..8], .little);
        const y = mem.readInt(u64, raw[b + len ..][0..8], .little);
        const differs = x ^ y;
        if (differs != 0) return len + (@ctz(differs) >> 3);
        len += 8;
    }
    while (b + len < end and raw[a + len] == raw[b + len]) len += 1;
    return len;
}

// ---- LZ4 block format (lz4_Block_format.md) ------------------------------

const lz4_min_match: usize = 4;
/// The last five bytes of a block are literals, and no match starts in its
/// last twelve.
const lz4_last_literals: usize = 5;
const lz4_match_margin: usize = 12;
const lz4_max_distance: usize = 65535;
const lz4_table_bits = 12;

fn lz4Hash(word: u32) usize {
    return (word *% 2654435761) >> (32 - lz4_table_bits);
}

const Sink = struct {
    out: []u8,
    at: usize = 0,

    fn byte(self: *Sink, value: u8) bool {
        if (self.at >= self.out.len) return false;
        self.out[self.at] = value;
        self.at += 1;
        return true;
    }

    fn bytes(self: *Sink, value: []const u8) bool {
        if (value.len > self.out.len - self.at) return false;
        @memcpy(self.out[self.at..][0..value.len], value);
        self.at += value.len;
        return true;
    }

    /// What a length of 15 or more adds after its token.
    fn extended(self: *Sink, len: usize) bool {
        var rest = len;
        while (rest >= 255) : (rest -= 255) if (!self.byte(255)) return false;
        return self.byte(@intCast(rest));
    }

    /// One sequence; `match_len` 0 writes the block's last literals.
    fn sequence(self: *Sink, literals: []const u8, distance: usize, match_len: usize) bool {
        const extra = if (match_len == 0) 0 else match_len - lz4_min_match;
        const high: usize = @min(literals.len, 15);
        const low: usize = @min(extra, 15);
        const token = (high << 4) | low;
        if (!self.byte(@intCast(token))) return false;
        if (literals.len >= 15 and !self.extended(literals.len - 15)) return false;
        if (!self.bytes(literals)) return false;
        if (match_len == 0) return true;
        if (!self.byte(@truncate(distance)) or !self.byte(@truncate(distance >> 8))) return false;
        return extra < 15 or self.extended(extra - 15);
    }
};

/// One LZ4 block of `raw` in `out`; null when it does not fit.
pub noinline fn lz4Compress(raw: []const u8, out: []u8) ?usize {
    if (raw.len > max_raw_bytes) return null;
    // Positions are kept plus one; zero is an empty slot.
    var table: [1 << lz4_table_bits]u32 = @splat(0);
    var sink: Sink = .{ .out = out };
    var anchor: usize = 0;
    if (raw.len > lz4_match_margin) {
        const last_start = raw.len - lz4_match_margin;
        const match_end = raw.len - lz4_last_literals;
        var at: usize = 0;
        var misses: usize = 0;
        while (at <= last_start) {
            const word = mem.readInt(u32, raw[at..][0..4], .little);
            const slot = &table[lz4Hash(word)];
            const candidate: usize = slot.*;
            slot.* = @intCast(at + 1);
            if (candidate == 0 or at - (candidate - 1) > lz4_max_distance or
                mem.readInt(u32, raw[candidate - 1 ..][0..4], .little) != word)
            {
                // Data without matches is passed over faster and faster.
                misses += 1;
                at += 1 + (misses >> 6);
                continue;
            }
            misses = 0;
            var from = candidate - 1;
            var start = at;
            while (from > 0 and start > anchor and raw[from - 1] == raw[start - 1]) {
                from -= 1;
                start -= 1;
            }
            const len = matchLength(raw, from, start, match_end);
            if (!sink.sequence(raw[anchor..start], start - from, len)) return null;
            at = start + len;
            anchor = at;
            if (at >= 2 and at - 2 <= last_start) {
                table[lz4Hash(mem.readInt(u32, raw[at - 2 ..][0..4], .little))] = @intCast(at - 1);
            }
        }
    }
    if (!sink.sequence(raw[anchor..], 0, 0)) return null;
    return sink.at;
}

fn lz4Length(source: []const u8, at: *usize, first: usize, limit: usize) Error!usize {
    var len = first;
    if (first != 15) return len;
    while (true) {
        if (at.* >= source.len) return error.CorruptCompressedData;
        const more = source[at.*];
        at.* += 1;
        len += more;
        // Bounded by the output: a run of 255s cannot wrap the sum.
        if (len > limit) return error.CorruptCompressedData;
        if (more != 255) return len;
    }
}

/// Restores one LZ4 block that must fill `out` exactly.
pub fn lz4Decompress(source: []const u8, out: []u8) Error!void {
    var at: usize = 0;
    var written: usize = 0;
    while (true) {
        if (at >= source.len) return error.CorruptCompressedData;
        const token = source[at];
        at += 1;
        const literals = try lz4Length(source, &at, token >> 4, out.len);
        if (literals > source.len - at or literals > out.len - written) return error.CorruptCompressedData;
        @memcpy(out[written..][0..literals], source[at..][0..literals]);
        at += literals;
        written += literals;
        // The block ends after the literals of its last sequence.
        if (at == source.len) {
            if (written != out.len) return error.CorruptCompressedData;
            return;
        }
        if (source.len - at < 2) return error.CorruptCompressedData;
        const distance: usize = mem.readInt(u16, source[at..][0..2], .little);
        at += 2;
        if (distance == 0 or distance > written) return error.CorruptCompressedData;
        const len = lz4_min_match + try lz4Length(source, &at, token & 15, out.len);
        if (len > out.len - written) return error.CorruptCompressedData;
        copyMatch(out, written, distance, len);
        written += len;
    }
}

// ---- pglz (the format PostgreSQL's pg_lzcompress.c describes) -------------
//
// A control byte leads up to eight items, its lowest bit the first one's:
// 0 is a literal byte; 1 is a back reference of two bytes, the high four
// bits of the offset and length - 3 in the first, the low eight bits of the
// offset in the second. A length nibble of 15 adds a third byte, the
// length - 18.

const pglz_min_match: usize = 3;
const pglz_max_match: usize = 273;
const pglz_max_distance: usize = 4095;
const pglz_window: usize = 4096;
const pglz_chain: usize = 24;

fn pglzHash(raw: []const u8, at: usize) usize {
    const word = @as(u32, raw[at]) | (@as(u32, raw[at + 1]) << 8) | (@as(u32, raw[at + 2]) << 16);
    return ((word << 8) *% 2654435761) >> 20;
}

/// pglz data of `raw` in `out`; null when it does not fit.
pub noinline fn pglzCompress(raw: []const u8, out: []u8) ?usize {
    if (raw.len > max_raw_bytes) return null;
    // Newest position of each hash, and the one before it for each position
    // of the window; both plus one, zero for none.
    var heads: [4096]u32 = @splat(0);
    var previous: [pglz_window]u32 = undefined;
    var sink: Sink = .{ .out = out };
    var at: usize = 0;
    while (at < raw.len) {
        const control_at = sink.at;
        if (!sink.byte(0)) return null;
        var control: u8 = 0;
        for (0..8) |item| {
            if (at >= raw.len) break;
            const end = @min(raw.len, at + pglz_max_match);
            var best: usize = 0;
            var best_from: usize = 0;
            if (at + pglz_min_match <= raw.len) {
                var candidate: usize = heads[pglzHash(raw, at)];
                var tries: usize = 0;
                while (candidate != 0 and tries < pglz_chain) : (tries += 1) {
                    const from = candidate - 1;
                    if (from >= at or at - from > pglz_max_distance) break;
                    const len = matchLength(raw, from, at, end);
                    if (len > best) {
                        best = len;
                        best_from = from;
                        if (at + len == end) break;
                    }
                    const before: usize = previous[from & (pglz_window - 1)];
                    // Chains run backwards only; a slot reused since ends one.
                    if (before >= candidate) break;
                    candidate = before;
                }
            }
            var taken: usize = 1;
            if (best >= pglz_min_match) {
                const distance = at - best_from;
                control |= @as(u8, 1) << @intCast(item);
                const nibble: usize = @min(best - pglz_min_match, 15);
                if (!sink.byte(@intCast(((distance >> 4) & 0xf0) | nibble)) or !sink.byte(@truncate(distance))) return null;
                if (nibble == 15 and !sink.byte(@intCast(best - 18))) return null;
                taken = best;
            } else if (!sink.byte(raw[at])) return null;
            for (at..at + taken) |position| {
                if (position + pglz_min_match > raw.len) break;
                const head = &heads[pglzHash(raw, position)];
                previous[position & (pglz_window - 1)] = head.*;
                head.* = @intCast(position + 1);
            }
            at += taken;
        }
        out[control_at] = control;
    }
    return sink.at;
}

/// Restores pglz data that must fill `out` exactly.
pub fn pglzDecompress(source: []const u8, out: []u8) Error!void {
    var at: usize = 0;
    var written: usize = 0;
    while (at < source.len and written < out.len) {
        var control = source[at];
        at += 1;
        for (0..8) |_| {
            if (at >= source.len or written >= out.len) break;
            if (control & 1 == 0) {
                out[written] = source[at];
                written += 1;
                at += 1;
            } else {
                if (source.len - at < 2) return error.CorruptCompressedData;
                const first: usize = source[at];
                const distance = ((first & 0xf0) << 4) | source[at + 1];
                var len = (first & 0x0f) + pglz_min_match;
                at += 2;
                if (len == 18) {
                    if (at >= source.len) return error.CorruptCompressedData;
                    len += source[at];
                    at += 1;
                }
                if (distance == 0 or distance > written or len > out.len - written) return error.CorruptCompressedData;
                copyMatch(out, written, distance, len);
                written += len;
            }
            control >>= 1;
        }
    }
    if (written != out.len or at != source.len) return error.CorruptCompressedData;
}
