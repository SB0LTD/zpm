//! codec — the compression back ends an Assets.car reader needs, behind a
//! small interface.
//!
//! LZFSE and LZVN live in their own zpm module (`src/compress/`). This reader
//! calls them through `Codecs`, two plain `decode(src, dst) !usize` function
//! pointers, so the catalog code does not depend on any one implementation
//! and a caller can plug in whichever decoder it links. Without them, the
//! reader still handles LZFSE streams made only of stored (`bvx-`) blocks,
//! and reports `error.CodecMissing` for anything else.
//!
//! DEFLATE comes from zpm's own `inflate` (raw DEFLATE, zlib and gzip framing
//! are stripped here).
//!
//! Layer 0: pure computation, no allocator, no platform dependency.

const inflate = @import("inflate");

pub const Error = error{
    /// The compressed stream is malformed.
    Corrupt,
    /// `dst` is too small for the decoded bytes.
    OutputTooSmall,
    /// The stream needs a codec the caller did not supply.
    CodecMissing,
};

/// Decodes all of `src` into the front of `dst`; returns the byte count.
pub const DecodeFn = *const fn (src: []const u8, dst: []u8) Error!usize;

pub const Codecs = struct {
    /// A whole LZFSE stream: `bvx2`/`bvx1`/`bvxn`/`bvx-` blocks ending in
    /// `bvx$`. Matches may reach into earlier blocks' output, so the decoder
    /// must write every block into the one `dst`.
    lzfse: ?DecodeFn = null,
    /// A bare LZVN stream (no block header), ended by the EOS opcode 0x06.
    lzvn: ?DecodeFn = null,
};

const magic_end: u32 = 0x24787662; // "bvx$"
const magic_raw: u32 = 0x2d787662; // "bvx-"
const magic_v1: u32 = 0x31787662; // "bvx1"
const magic_v2: u32 = 0x32787662; // "bvx2"
const magic_lzvn: u32 = 0x6e787662; // "bvxn"

fn le32(b: []const u8, off: usize) u32 {
    return @as(u32, b[off]) | (@as(u32, b[off + 1]) << 8) | (@as(u32, b[off + 2]) << 16) | (@as(u32, b[off + 3]) << 24);
}

/// True when `src` starts with an LZFSE block magic.
pub fn isLzfse(src: []const u8) bool {
    if (src.len < 4) return false;
    const m = le32(src, 0);
    return m == magic_end or m == magic_raw or m == magic_v1 or m == magic_v2 or m == magic_lzvn;
}

/// Walks the LZFSE block headers and sums their decoded sizes without
/// decoding. Returns null if a header is malformed.
pub fn lzfseDecodedSize(src: []const u8) ?usize {
    var p: usize = 0;
    var total: usize = 0;
    while (true) {
        if (src.len - p < 4) return null;
        const m = le32(src, p);
        switch (m) {
            magic_end => return total,
            magic_raw => {
                if (src.len - p < 8) return null;
                const n = le32(src, p + 4);
                if (src.len - p - 8 < n) return null;
                total += n;
                p += 8 + n;
            },
            magic_lzvn => {
                if (src.len - p < 12) return null;
                const n = le32(src, p + 4);
                const payload = le32(src, p + 8);
                if (src.len - p - 12 < payload) return null;
                total += n;
                p += 12 + payload;
            },
            magic_v2 => {
                if (src.len - p < 32) return null;
                const n = le32(src, p + 4);
                const f0 = le64(src, p + 8);
                const f1 = le64(src, p + 16);
                const f2 = le64(src, p + 24);
                const header: u64 = f2 & 0xffff_ffff;
                const lit: u64 = (f0 >> 20) & 0xfffff;
                const lmd: u64 = (f1 >> 40) & 0xfffff;
                const size = header + lit + lmd;
                if (size > src.len - p) return null;
                total += n;
                p += @intCast(size);
            },
            magic_v1 => {
                // v1 header: magic, n_raw, n_payload_bytes... (uncompressed
                // frequency tables); the payload sizes sit at fixed offsets.
                if (src.len - p < 48) return null;
                const n = le32(src, p + 4);
                const n_lit_payload = le32(src, p + 20);
                const n_lmd_payload = le32(src, p + 24);
                const size: u64 = 772 + @as(u64, n_lit_payload) + n_lmd_payload;
                if (size > src.len - p) return null;
                total += n;
                p += @intCast(size);
            },
            else => return null,
        }
    }
}

fn le64(b: []const u8, off: usize) u64 {
    return @as(u64, le32(b, off)) | (@as(u64, le32(b, off + 4)) << 32);
}

/// Decodes an LZFSE stream with the caller's codec, or alone when the
/// stream holds only stored blocks.
pub fn lzfse(codecs: Codecs, src: []const u8, dst: []u8) Error!usize {
    if (codecs.lzfse) |f| return f(src, dst);
    var p: usize = 0;
    var o: usize = 0;
    while (true) {
        if (src.len - p < 4) return error.Corrupt;
        const m = le32(src, p);
        if (m == magic_end) return o;
        if (m != magic_raw) return error.CodecMissing;
        if (src.len - p < 8) return error.Corrupt;
        const n = le32(src, p + 4);
        if (src.len - p - 8 < n) return error.Corrupt;
        if (dst.len - o < n) return error.OutputTooSmall;
        @memcpy(dst[o..][0..n], src[p + 8 ..][0..n]);
        o += n;
        p += 8 + n;
    }
}

/// Decodes a bare LZVN stream with the caller's codec.
pub fn lzvn(codecs: Codecs, src: []const u8, dst: []u8) Error!usize {
    if (codecs.lzvn) |f| return f(src, dst);
    return error.CodecMissing;
}

/// Decodes either an LZFSE stream (by magic) or a bare LZVN stream. Deepmap
/// segments use both.
pub fn lzfseOrLzvn(codecs: Codecs, src: []const u8, dst: []u8) Error!usize {
    if (isLzfse(src)) return lzfse(codecs, src, dst);
    return lzvn(codecs, src, dst);
}

/// Inflates DEFLATE data in any of its three framings: gzip (1f 8b), zlib
/// (CMF/FLG with a valid check), or raw. `state` is the 32 KiB window; keep
/// it off the stack in small-stack contexts.
pub fn inflateAny(state: *inflate.Inflate, src: []const u8, dst: []u8) Error!usize {
    var body = src;
    if (src.len >= 18 and src[0] == 0x1f and src[1] == 0x8b and src[2] == 8) {
        // gzip: fixed 10-byte header, then optional fields by FLG bits.
        const flg = src[3];
        var p: usize = 10;
        if (flg & 4 != 0) { // FEXTRA
            if (src.len - p < 2) return error.Corrupt;
            p += 2 + (@as(usize, src[p]) | (@as(usize, src[p + 1]) << 8));
        }
        if (flg & 8 != 0) p = skipCString(src, p) orelse return error.Corrupt; // FNAME
        if (flg & 16 != 0) p = skipCString(src, p) orelse return error.Corrupt; // FCOMMENT
        if (flg & 2 != 0) p += 2; // FHCRC
        if (p >= src.len) return error.Corrupt;
        body = src[p..];
    } else if (src.len >= 2 and src[0] & 0x0f == 8 and ((@as(u16, src[0]) << 8) | src[1]) % 31 == 0) {
        if (src[1] & 0x20 != 0) return error.Corrupt; // preset dictionary
        body = src[2..];
    }
    state.* = inflate.Inflate.init();
    const r = state.decompress(body, dst) catch |e| return switch (e) {
        error.OutputFull => error.OutputTooSmall,
        else => error.Corrupt,
    };
    return r.out_produced;
}

fn skipCString(src: []const u8, start: usize) ?usize {
    var p = start;
    while (p < src.len) : (p += 1) {
        if (src[p] == 0) return p + 1;
    }
    return null;
}

// ── Tests ──────────────────────────────────────────────────────────────────

const std = @import("std");

test "stored-only LZFSE decodes without a codec" {
    const stream = "bvx-\x05\x00\x00\x00hello" ++ "bvx-\x03\x00\x00\x00abc" ++ "bvx$";
    var dst: [16]u8 = undefined;
    const n = try lzfse(.{}, stream, &dst);
    try std.testing.expectEqualStrings("helloabc", dst[0..n]);
    try std.testing.expectEqual(@as(?usize, 8), lzfseDecodedSize(stream));
    try std.testing.expectError(error.CodecMissing, lzfse(.{}, "bvxn\x01\x00\x00\x00\x01\x00\x00\x00\x06bvx$", &dst));
    try std.testing.expectError(error.CodecMissing, lzvn(.{}, "\x06", &dst));
}

test "inflate accepts zlib, gzip and raw framing" {
    // "abc" deflated with a stored block, in three framings.
    const raw = "\x01\x03\x00\xfc\xffabc";
    const zlib = "\x78\x01" ++ raw ++ "\x02\x4d\x01\x27";
    const gzip = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03" ++ raw ++ "\xc2\x41\x24\x35\x03\x00\x00\x00";
    const S = struct {
        var st: inflate.Inflate = undefined;
    };
    var dst: [8]u8 = undefined;
    for ([_][]const u8{ raw, zlib, gzip }) |s| {
        const n = try inflateAny(&S.st, s, &dst);
        try std.testing.expectEqualStrings("abc", dst[0..n]);
    }
}
