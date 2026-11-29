//! PostgreSQL's legacy CRC-32 (pg_crc.h INIT/COMP/FIN_LEGACY_CRC32; B11
//! wave 7, functions lane, Layer 0): the reflected CRC-32 table applied
//! in the non-reflected direction. pg_trgm hashes multibyte trigrams with
//! it and tsquery operands carry it (QueryOperand.valcrc, which orders
//! tsquery values).

const table = blk: {
    @setEvalBranchQuota(10000);
    var entries: [256]u32 = undefined;
    for (&entries, 0..) |*slot, index| {
        var c: u32 = index;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xEDB88320 else c >> 1;
        slot.* = c;
    }
    break :blk entries;
};

pub fn legacyCrc32(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFFFFFF;
    for (bytes) |byte| crc = table[@as(u8, @truncate(crc >> 24)) ^ byte] ^ (crc << 8);
    return crc ^ 0xFFFFFFFF;
}
