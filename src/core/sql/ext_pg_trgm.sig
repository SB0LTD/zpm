//! pg_trgm (B11 wave 7, functions lane; extension 1.6 subset, Layer 0):
//! trigrams as contrib/pg_trgm's generate_trgm makes them (words of
//! alphanumeric characters under C.UTF-8, lower-cased, padded with two
//! spaces before and one after; a trigram with a multibyte character is
//! the low three bytes of the CRC-32 of its bytes), show_trgm, similarity,
//! the % operator (pg_trgm.similarity_threshold) and <-> (1 -
//! similarity). word_similarity and strict_word_similarity are not
//! provided (0A000).
//!
//! Trigram sets live in caller buffers of `max_trigrams` entries: a value
//! that has more trigrams is 54000 (program_limit_exceeded).
const std = @import("std");
const types = @import("types.sig");
const unicode_case = @import("unicode_case.sig");
const Error = types.Error;

pub const Trigram = [3]u8;

/// Trigrams one value may have (two words of one character make four).
pub const max_trigrams: usize = 1024;
/// Bytes of one padded, lower-cased word.
const max_word_bytes: usize = 1024;

/// CMPTRGM: bytes compared as (signed) chars.
fn order(a: *const Trigram, b: *const Trigram) i8 {
    for (a, b) |x, y| {
        const sx: i8 = @bitCast(x);
        const sy: i8 = @bitCast(y);
        if (sx != sy) return if (sx < sy) -1 else 1;
    }
    return 0;
}

fn decodeAt(text: []const u8, at: usize, width: *usize) u32 {
    const lead = text[at];
    const length: usize = if (lead < 0x80) 1 else if (lead >> 5 == 0x6) 2 else if (lead >> 4 == 0xe) 3 else if (lead >> 3 == 0x1e) 4 else 1;
    if (at + length > text.len or length == 1) {
        width.* = 1;
        return lead;
    }
    var cp: u32 = switch (length) {
        2 => lead & 0x1f,
        3 => lead & 0x0f,
        else => lead & 0x07,
    };
    for (text[at + 1 ..][0 .. length - 1]) |byte| cp = (cp << 6) | (byte & 0x3f);
    width.* = length;
    return cp;
}

fn encode(cp: u32, out: []u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xc0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3f));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xe0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3f));
        out[2] = @intCast(0x80 | (cp & 0x3f));
        return 3;
    }
    out[0] = @intCast(0xf0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3f));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3f));
    out[3] = @intCast(0x80 | (cp & 0x3f));
    return 4;
}

const Word = struct {
    bytes: [max_word_bytes]u8 = undefined,
    len: usize = 0,
    /// Start of each character.
    starts: [max_word_bytes]u16 = undefined,
    chars: usize = 0,

    fn push(self: *Word, cp: u32) Error!void {
        if (self.len + 4 > self.bytes.len) return error.ProgramLimitExceeded;
        self.starts[self.chars] = @intCast(self.len);
        self.chars += 1;
        self.len += encode(cp, self.bytes[self.len..]);
    }
};

/// PostgreSQL's legacy CRC-32 (pg_crc.h COMP_LEGACY_CRC32): the reflected
/// CRC-32 table applied in the non-reflected direction.
const crc_table = blk: {
    @setEvalBranchQuota(10000);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*slot, index| {
        var c: u32 = index;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xEDB88320 else c >> 1;
        slot.* = c;
    }
    break :blk table;
};

fn legacyCrc(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFFFFFF;
    for (bytes) |byte| crc = crc_table[@as(u8, @truncate(crc >> 24)) ^ byte] ^ (crc << 8);
    return crc ^ 0xFFFFFFFF;
}

fn addTrigram(out: []Trigram, count: *usize, bytes: []const u8) Error!void {
    if (count.* == out.len) return error.ProgramLimitExceeded;
    if (bytes.len == 3) {
        @memcpy(&out[count.*], bytes);
    } else {
        const crc = legacyCrc(bytes);
        out[count.*] = .{ @truncate(crc), @truncate(crc >> 8), @truncate(crc >> 16) };
    }
    count.* += 1;
}

/// The sorted, distinct trigrams of `text` (generate_trgm).
pub fn generate(text: []const u8, out: []Trigram, control: ?*types.ExecutionControl) Error!usize {
    var count: usize = 0;
    var word: Word = .{};
    var at: usize = 0;
    while (at <= text.len) {
        var width: usize = 1;
        const cp: ?u32 = if (at < text.len) decodeAt(text, at, &width) else null;
        const word_char = if (cp) |value| unicode_case.isAlnum(value) else false;
        if (word_char) {
            if (word.chars == 0) {
                try word.push(' ');
                try word.push(' ');
            }
            try word.push(unicode_case.toLower(cp.?));
        } else if (word.chars != 0) {
            try word.push(' ');
            if (control) |active| try active.checkpoint();
            var index: usize = 0;
            while (index + 3 <= word.chars) : (index += 1) {
                const start = word.starts[index];
                const end = if (index + 3 < word.chars) word.starts[index + 3] else word.len;
                try addTrigram(out, &count, word.bytes[start..end]);
            }
            word = .{};
        }
        if (cp == null) break;
        at += width;
    }
    // Sort in place (heapsort, O(n log n) with no extra storage) and drop
    // duplicates.
    heapSort(out[0..count]);
    var unique: usize = 0;
    for (out[0..count]) |item| {
        if (unique != 0 and order(&out[unique - 1], &item) == 0) continue;
        out[unique] = item;
        unique += 1;
    }
    return unique;
}

fn siftDown(items: []Trigram, start: usize, end: usize) void {
    var root = start;
    while (2 * root + 1 < end) {
        var child = 2 * root + 1;
        if (child + 1 < end and order(&items[child], &items[child + 1]) < 0) child += 1;
        if (order(&items[root], &items[child]) >= 0) return;
        std.mem.swap(Trigram, &items[root], &items[child]);
        root = child;
    }
}

fn heapSort(items: []Trigram) void {
    if (items.len < 2) return;
    var start = items.len / 2;
    while (start > 0) {
        start -= 1;
        siftDown(items, start, items.len);
    }
    var end = items.len;
    while (end > 1) {
        end -= 1;
        std.mem.swap(Trigram, &items[0], &items[end]);
        siftDown(items, 0, end);
    }
}

/// cnt_sml: common trigrams over the union (float4).
pub fn similarity(a: []const Trigram, b: []const Trigram) f32 {
    if (a.len == 0 or b.len == 0) return 0;
    var i: usize = 0;
    var j: usize = 0;
    var common: usize = 0;
    while (i < a.len and j < b.len) {
        const cmp = order(&a[i], &b[j]);
        if (cmp < 0) {
            i += 1;
        } else if (cmp > 0) {
            j += 1;
        } else {
            common += 1;
            i += 1;
            j += 1;
        }
    }
    const numerator: f32 = @floatFromInt(common);
    const denominator: f32 = @floatFromInt(a.len + b.len - common);
    return numerator / denominator;
}

/// show_trgm's element text: printable trigrams (ASCII letters, digits
/// and spaces) as themselves, others as 0x%06x.
pub fn showText(trigram: *const Trigram, out: *[8]u8) []const u8 {
    var printable = true;
    for (trigram) |c| printable = printable and c < 0x80 and (std.ascii.isAlphanumeric(c) or c == ' ');
    if (printable) {
        @memcpy(out[0..3], trigram);
        return out[0..3];
    }
    const value = (@as(u32, trigram[0]) << 16) | (@as(u32, trigram[1]) << 8) | trigram[2];
    return std.fmt.bufPrint(out, "0x{x:0>6}", .{value}) catch out[0..0];
}

/// The default of pg_trgm.similarity_threshold.
pub const default_threshold: f64 = 0.3;
