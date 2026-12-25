//! The language pack: one file read in place. Two sorted string tables (the
//! pronunciation lexicon and the word-class tagger's weights) and the small
//! spelling network as safetensors.
//!
//!   "KOKLANG1", then for each of the three parts its u32 offset and u32 size
//!   (little-endian, from the start of the file).
//!   A table: u32 keys, u32 blocks, u32 block offsets (from the table's
//!   start), then the entries, sixteen to a block. An entry: bytes shared with
//!   the key before it (0 at a block's start), length of the rest, the rest,
//!   length of the value, the value.
const std = @import("std");

pub const MAGIC = "KOKLANG1";
pub const HEADER = MAGIC.len + 3 * 8;
pub const BLOCK = 16;
/// Longest key.
pub const MAX_KEY = 128;

pub const Pack = struct {
    words: Table,
    classes: Table,
    network: []const u8,

    pub fn open(bytes: []const u8) error{BadLanguage}!Pack {
        if (bytes.len < HEADER or !std.mem.eql(u8, bytes[0..MAGIC.len], MAGIC)) return error.BadLanguage;
        var parts: [3][]const u8 = undefined;
        for (&parts, 0..) |*part, i| {
            const at: usize = word(bytes, MAGIC.len + i * 8);
            const size: usize = word(bytes, MAGIC.len + i * 8 + 4);
            if (at > bytes.len or size > bytes.len - at) return error.BadLanguage;
            part.* = bytes[at..][0..size];
        }
        return .{ .words = try .open(parts[0]), .classes = try .open(parts[1]), .network = parts[2] };
    }
};

fn word(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

pub const Table = struct {
    bytes: []const u8,
    blocks: usize,

    /// Walks every entry once, so `find` needs no checks.
    pub fn open(bytes: []const u8) error{BadLanguage}!Table {
        if (bytes.len < 8) return error.BadLanguage;
        const keys: usize = word(bytes, 0);
        const blocks: usize = word(bytes, 4);
        if (blocks != (keys + BLOCK - 1) / BLOCK or blocks > (bytes.len - 8) / 4) return error.BadLanguage;
        var at: usize = 8 + blocks * 4;
        var length: usize = 0;
        for (0..keys) |i| {
            if (i % BLOCK == 0 and word(bytes, 8 + i / BLOCK * 4) != at) return error.BadLanguage;
            if (bytes.len - at < 2) return error.BadLanguage;
            const shared: usize = bytes[at];
            const rest: usize = bytes[at + 1];
            if (shared > (if (i % BLOCK == 0) 0 else length) or shared + rest > MAX_KEY) return error.BadLanguage;
            length = shared + rest;
            at += 2 + rest;
            if (at >= bytes.len) return error.BadLanguage;
            at += 1 + @as(usize, bytes[at]);
            if (at > bytes.len) return error.BadLanguage;
        }
        if (at != bytes.len) return error.BadLanguage;
        return .{ .bytes = bytes, .blocks = blocks };
    }

    pub fn find(self: Table, key: []const u8) ?[]const u8 {
        if (key.len > MAX_KEY) return null;
        var low: usize = 0;
        var high = self.blocks;
        while (low < high) {
            const middle = (low + high) / 2;
            const at = word(self.bytes, 8 + middle * 4);
            const first = self.bytes[at + 2 ..][0..self.bytes[at + 1]];
            if (std.mem.order(u8, first, key) == .gt) high = middle else low = middle + 1;
        }
        if (low == 0) return null;
        var at: usize = word(self.bytes, 8 + (low - 1) * 4);
        const end = if (low < self.blocks) word(self.bytes, 8 + low * 4) else self.bytes.len;
        // Bytes the entry before shares with the key: enough to skip or stop
        // without rebuilding any key.
        var matched: usize = 0;
        while (at < end) {
            const shared: usize = self.bytes[at];
            const rest = self.bytes[at + 2 ..][0..self.bytes[at + 1]];
            const value_at = at + 2 + rest.len;
            if (shared < matched) return null;
            if (shared == matched) {
                const same = std.mem.findDiff(u8, rest, key[matched..]) orelse return self.bytes[value_at + 1 ..][0..self.bytes[value_at]];
                matched += same;
            }
            at = value_at + 1 + self.bytes[value_at];
        }
        return null;
    }
};
