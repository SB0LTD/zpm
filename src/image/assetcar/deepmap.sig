//! deepmap — CoreUI deepmap bitmap decoding: deepmap2 (rendition compression
//! 11, magic "dmp2") and legacy deepmap (compression 10, magic "dmap").
//!
//! Algorithm credit: ported from carfile-go by devcxm
//! (https://github.com/devcxm/carfile-go, codec/deepmap2 and codec/deepmap,
//! MIT License, Copyright (c) 2026 devcxm; notice in THIRD_PARTY.md). On
//! WhatsApp for Mac's four asset catalogs all 880 deepmap2 bitmaps (all four
//! methods, KCBC-chunked and multi-segment forms) decode pixel-identical to
//! an independent Python port, and sampled images check out by eye.
//!
//! Container (little-endian), handed over as the MLEC data after its
//! 16-byte header:
//!
//!   0   u32 version (1)        4  u32 encoding       8  u64 length after 16
//!   16  "dmp2"                 20 u8 method          21 u8 blob version (1)
//!   23  u8 pixel format (1 grey, 2 grey+alpha, 3 colour, 4 colour+alpha,
//!       20 colour+alpha at 16 bits)
//!   24  u16 width              26 u16 height
//!   28  method 1: raw pixels; otherwise u32 descriptor, payload from 32
//!
//! Or a run of KCBC chunks ("KCBC", 8 reserved bytes, u32 rows, u32 length,
//! payload), each payload one container covering `rows` rows.
//!
//! Methods 2 and 3 carry compressed segments: the descriptor is the first
//! segment's length, each later segment is preceded by its u32 length.
//! A segment is an LZFSE stream (starts "bvx") or a bare LZVN stream.
//!
//!   1 raw       pixels as stored
//!   3 lossless  the segments concatenate to the pixels
//!   2 default   each segment covers whole rows and decodes to
//!               alpha[w*rows] (if alpha), predictor[rows],
//!               high bytes[w*rows*rc], low bytes[w*rows*rc]
//!               (rc = colour components excluding alpha), padded to 16.
//!               Each residual is (hi << 8 | lo): magnitude in bits 1..15,
//!               sign in bit 0. Rows are un-predicted (0 none, 1 gradient
//!               select on Y, 2 left, 3 up, 4 average; 16-bit wrap), then
//!               YCoCg-R is inverted to the stored byte order (B,G,R,A for
//!               ARGB). `prev` restarts at zero in every segment.
//!   4 palette   descriptor = count | palette components << 16; payload =
//!               palette (count x bytes-per-pixel), u32 length, one LZ
//!               stream decoding to the planes of the components the
//!               palette does not cover, then one index byte per pixel.
//!
//! Legacy "dmap" has no width/height (they come from the CSI header), its
//! descriptor sits at 24 with the payload at 28, and methods 2-4 split the
//! image into 256x256 tiles in row-major order, one segment per tile;
//! default tiles are padded to a multiple of 8.
//!
//! Output is the rendition's stored pixel layout, tight rows. All working
//! memory is the caller's `scratch` (see `scratchSize`).
//!
//! Layer 0: pure computation, no allocator.

const codec = @import("codec.sig");

pub const Error = codec.Error || error{
    BadDeepmap,
    UnsupportedDeepmap,
    ScratchTooSmall,
    GeometryMismatch,
};

fn le32(b: []const u8, off: usize) u32 {
    return @as(u32, b[off]) | (@as(u32, b[off + 1]) << 8) | (@as(u32, b[off + 2]) << 16) | (@as(u32, b[off + 3]) << 24);
}

fn le16(b: []const u8, off: usize) u16 {
    return @as(u16, b[off]) | (@as(u16, b[off + 1]) << 8);
}

fn is4(b: []const u8, off: usize, comptime m: *const [4]u8) bool {
    return b.len >= off + 4 and b[off] == m[0] and b[off + 1] == m[1] and b[off + 2] == m[2] and b[off + 3] == m[3];
}

pub const PixelLayout = struct {
    comps: u8,
    bytes_per_comp: u8,
    alpha: bool,

    pub fn bpp(self: PixelLayout) usize {
        return @as(usize, self.comps) * self.bytes_per_comp;
    }

    /// Residual (colour) components.
    pub fn rc(self: PixelLayout) usize {
        return if (self.alpha) self.comps - 1 else self.comps;
    }

    pub fn of(pixel_format: u8) ?PixelLayout {
        return switch (pixel_format) {
            1 => .{ .comps = 1, .bytes_per_comp = 1, .alpha = false },
            2 => .{ .comps = 2, .bytes_per_comp = 1, .alpha = true },
            3 => .{ .comps = 3, .bytes_per_comp = 1, .alpha = false },
            4 => .{ .comps = 4, .bytes_per_comp = 1, .alpha = true },
            20 => .{ .comps = 4, .bytes_per_comp = 2, .alpha = true },
            else => null,
        };
    }
};

pub const Info = struct {
    legacy: bool,
    method: u8,
    pixel_format: u8,
    layout: PixelLayout,
    /// dmp2 only (legacy containers carry no geometry).
    width: u16,
    height: u16,
};

/// Reads the first container's header (through a KCBC wrapper if any).
pub fn info(src: []const u8) Error!Info {
    const c = if (is4(src, 0, "KCBC")) blk: {
        if (src.len < 20) return error.BadDeepmap;
        const n = le32(src, 16);
        if (n > src.len - 20) return error.BadDeepmap;
        break :blk src[20..][0..n];
    } else src;
    if (c.len < 28) return error.BadDeepmap;
    const legacy = is4(c, 16, "dmap");
    if (!legacy and !is4(c, 16, "dmp2")) return error.BadDeepmap;
    const pf = c[23];
    return .{
        .legacy = legacy,
        .method = c[20],
        .pixel_format = pf,
        .layout = PixelLayout.of(pf) orelse return error.UnsupportedDeepmap,
        .width = if (legacy) 0 else le16(c, 24),
        .height = if (legacy) 0 else le16(c, 26),
    };
}

fn defaultBytes(w: usize, rows: usize, lay: PixelLayout) usize {
    const alpha: usize = if (lay.alpha) w * rows else 0;
    return alpha + rows + 2 * lay.rc() * w * rows;
}

/// Scratch bytes `decode` needs for a `width` x `height` deepmap bitmap.
pub fn scratchSize(width: usize, height: usize, lay: PixelLayout) usize {
    const seg = defaultBytes(width, height, lay) + 32;
    const pal = (1 + (@as(usize, lay.comps)) * lay.bytes_per_comp) * width * height + 32;
    const tile = defaultBytes(256, 256, lay) + 32;
    var need = @max(seg, pal);
    need = @max(need, tile);
    return need + 2 * 3 * @max(width, 256) * 2 + 8;
}

/// Decodes a deepmap (dmp2 or dmap, optionally KCBC-chunked) payload into
/// `dst`: `height` rows of `width` pixels in the stored layout, tight.
pub fn decode(codecs: codec.Codecs, src: []const u8, width: u32, height: u32, dst: []u8, scratch: []u8) Error!PixelLayout {
    const inf = try info(src);
    const row_bytes = @as(usize, width) * inf.layout.bpp();
    if (dst.len < row_bytes * height) return error.OutputTooSmall;
    if (!is4(src, 0, "KCBC")) {
        const rows = try decodeContainer(codecs, src, width, height, dst[0 .. row_bytes * height], scratch);
        if (rows != height) return error.GeometryMismatch;
        return inf.layout;
    }
    var p: usize = 0;
    var rows: usize = 0;
    while (p < src.len) {
        if (src.len - p < 20 or !is4(src, p, "KCBC")) return error.BadDeepmap;
        const chunk_rows = le32(src, p + 12);
        const n = le32(src, p + 16);
        if (n > src.len - p - 20 or chunk_rows == 0 or chunk_rows > height - rows) return error.BadDeepmap;
        const c = src[p + 20 ..][0..n];
        const got = try decodeContainer(codecs, c, width, chunk_rows, dst[rows * row_bytes .. (rows + chunk_rows) * row_bytes], scratch);
        if (got != chunk_rows) return error.GeometryMismatch;
        rows += chunk_rows;
        p += 20 + n;
    }
    if (rows != height) return error.GeometryMismatch;
    return inf.layout;
}

/// Decodes one container into `dst` (rows x row_bytes); returns rows made.
fn decodeContainer(codecs: codec.Codecs, c: []const u8, width: u32, rows: u32, dst: []u8, scratch: []u8) Error!usize {
    if (c.len < 28) return error.BadDeepmap;
    const declared = @as(u64, le32(c, 8)) | (@as(u64, le32(c, 12)) << 32);
    if (declared > c.len - 16) return error.BadDeepmap;
    const end: usize = @intCast(16 + declared);
    if (is4(c, 16, "dmap")) return decodeLegacy(codecs, c[0..end], width, rows, dst, scratch);
    if (!is4(c, 16, "dmp2") or le32(c, 0) != 1) return error.BadDeepmap;
    const method = c[20];
    if (c[21] != 1) return error.UnsupportedDeepmap;
    const lay = PixelLayout.of(c[23]) orelse return error.UnsupportedDeepmap;
    const w: usize = le16(c, 24);
    const h: usize = le16(c, 26);
    if (w != width or w == 0 or h == 0) return error.GeometryMismatch;
    const row_bytes = w * lay.bpp();
    switch (method) {
        1 => {
            const px = c[28..end];
            if (px.len != row_bytes * h or px.len > dst.len) return error.GeometryMismatch;
            @memcpy(dst[0..px.len], px);
            return h;
        },
        2, 3, 4 => {},
        else => return error.UnsupportedDeepmap,
    }
    if (end < 32) return error.BadDeepmap;
    const desc = le32(c, 28);
    const payload = c[32..end];
    switch (method) {
        3 => {
            var segs = Segments{ .rest = payload, .next_len = desc };
            var o: usize = 0;
            while (try segs.next()) |s| {
                o += try codec.lzfseOrLzvn(codecs, s, dst[o..]);
            }
            if (o % row_bytes != 0) return error.BadDeepmap;
            return o / row_bytes;
        },
        2 => {
            var segs = Segments{ .rest = payload, .next_len = desc };
            const work = try Work.split(scratch, w);
            var made: usize = 0;
            while (try segs.next()) |s| {
                const n = try codec.lzfseOrLzvn(codecs, s, work.seg);
                const per = (if (lay.alpha) w else 0) + 1 + 2 * lay.rc() * w;
                const seg_rows = n / per;
                if (seg_rows == 0 or n - seg_rows * per >= 16) return error.BadDeepmap;
                if ((made + seg_rows) * row_bytes > dst.len) return error.GeometryMismatch;
                try reconstruct(work.seg[0..n], w, seg_rows, lay, dst[made * row_bytes ..], row_bytes, work.prev, work.cur);
                made += seg_rows;
            }
            return made;
        },
        4 => {
            if (h > rows or row_bytes * h > dst.len) return error.GeometryMismatch;
            const count = desc & 0xffff;
            const pal_comps = desc >> 16;
            if (count == 0 or count > 256 or pal_comps == 0 or pal_comps > lay.comps) return error.BadDeepmap;
            const pal_bytes = count * lay.bpp();
            if (payload.len < pal_bytes + 4) return error.BadDeepmap;
            const enc_len = le32(payload, pal_bytes);
            if (enc_len > payload.len - pal_bytes - 4) return error.BadDeepmap;
            const enc = payload[pal_bytes + 4 ..][0..enc_len];
            const npx = w * h;
            const plane_bytes = npx * (lay.comps - pal_comps) * lay.bytes_per_comp;
            const need = plane_bytes + npx;
            if (scratch.len < need) return error.ScratchTooSmall;
            const n = try codec.lzfseOrLzvn(codecs, enc, scratch[0..need]);
            if (n != need) return error.BadDeepmap;
            try expandPalette(payload[0..pal_bytes], scratch[0..need], npx, pal_comps, lay, dst, w * lay.bpp(), w);
            return h;
        },
        else => unreachable,
    }
}

const Segments = struct {
    rest: []const u8,
    next_len: u32,
    started: bool = false,

    fn next(s: *Segments) Error!?[]const u8 {
        if (s.started) {
            if (s.rest.len == 0) return null;
            if (s.rest.len < 4) return error.BadDeepmap;
            s.next_len = le32(s.rest, 0);
            s.rest = s.rest[4..];
        }
        s.started = true;
        if (s.next_len == 0 or s.next_len > s.rest.len) return error.BadDeepmap;
        const seg = s.rest[0..s.next_len];
        s.rest = s.rest[s.next_len..];
        return seg;
    }
};

/// Scratch split: segment buffer, then two i16 rows of width x 3.
const Work = struct {
    seg: []u8,
    prev: []i16,
    cur: []i16,

    fn split(scratch: []u8, w: usize) Error!Work {
        const row_bytes = w * 3 * 2;
        if (scratch.len < 2 * row_bytes + 8) return error.ScratchTooSmall;
        // Rows at the end, 2-aligned.
        var rows_at = scratch.len - 2 * row_bytes;
        const addr = @intFromPtr(scratch.ptr) + rows_at;
        if (addr & 1 != 0) rows_at -= 1;
        const rows_ptr: [*]i16 = @ptrCast(@alignCast(scratch.ptr + rows_at));
        return .{
            .seg = scratch[0..rows_at],
            .prev = rows_ptr[0 .. w * 3],
            .cur = rows_ptr[w * 3 .. w * 6],
        };
    }
};

/// Rebuilds `rows` rows of a default-method block into `dst` (row stride
/// `stride`, `w` pixels wide).
fn reconstruct(src: []const u8, w: usize, rows: usize, lay: PixelLayout, dst: []u8, stride: usize, prev_in: []i16, cur_in: []i16) Error!void {
    const npx = w * rows;
    const rc = lay.rc();
    const alpha_len: usize = if (lay.alpha) npx else 0;
    if (src.len < alpha_len + rows + 2 * rc * npx) return error.BadDeepmap;
    const alpha = src[0..alpha_len];
    const preds = src[alpha_len..][0..rows];
    const hi = src[alpha_len + rows ..][0 .. rc * npx];
    const lo = src[alpha_len + rows + rc * npx ..][0 .. rc * npx];
    var prev = prev_in[0 .. w * 3];
    var cur = cur_in[0 .. w * 3];
    @memset(prev, 0);
    const bpp = lay.bpp();
    for (0..rows) |y| {
        @memset(cur, 0);
        var i = y * w * rc;
        for (0..w) |x| {
            for (0..rc) |c| {
                const e: u16 = (@as(u16, hi[i]) << 8) | lo[i];
                i += 1;
                const mag: i16 = @intCast(e >> 1);
                cur[x * 3 + c] = if (e & 1 != 0) -%mag else mag;
            }
        }
        unpredict(cur, prev, preds[y]) catch return error.BadDeepmap;
        const out = dst[y * stride ..][0 .. w * bpp];
        const arow = alpha[y * w .. if (lay.alpha) (y + 1) * w else y * w];
        if (rc == 1) {
            for (0..w) |x| {
                if (lay.alpha) {
                    out[x * 2] = @truncate(@as(u16, @bitCast(cur[x * 3])));
                    out[x * 2 + 1] = arow[x];
                } else out[x] = @truncate(@as(u16, @bitCast(cur[x * 3])));
            }
        } else {
            for (0..w) |x| {
                const yv: i32 = cur[x * 3];
                const co: i32 = @as(i16, @bitCast(@as(u16, @bitCast(cur[x * 3 + 1])) << 1));
                const cg: i32 = @as(i16, @bitCast(@as(u16, @bitCast(cur[x * 3 + 2])) << 1));
                const t: i32 = wrap16(yv - @divTrunc(cg, 2));
                const g: i32 = wrap16(t + cg);
                const b: i32 = wrap16(t - @divTrunc(co, 2));
                const r: i32 = wrap16(b + co);
                if (lay.bytes_per_comp == 1) {
                    const o = out[x * bpp ..];
                    o[0] = @truncate(@as(u32, @bitCast(r)));
                    o[1] = @truncate(@as(u32, @bitCast(g)));
                    o[2] = @truncate(@as(u32, @bitCast(b)));
                    if (lay.alpha) o[3] = arow[x];
                } else {
                    // 16-bit extended range: 0..512 maps to 0..10000. Same
                    // channel order as the (verified) 8-bit path.
                    const o = out[x * 8 ..];
                    put16(o, 0, wide(r));
                    put16(o, 2, wide(g));
                    put16(o, 4, wide(b));
                    put16(o, 6, @intCast((@as(u32, arow[x]) * 10000 + 127) / 255));
                }
            }
        }
        const t = prev;
        prev = cur;
        cur = t;
    }
}

fn wrap16(v: i32) i32 {
    return @as(i16, @truncate(v));
}

fn wide(v: i32) u16 {
    if (v < 0) return 0;
    if (v >= 512) return 10000;
    return @intCast((@as(u32, @intCast(v)) * 10000 + 256) / 512);
}

fn put16(b: []u8, off: usize, v: u16) void {
    b[off] = @truncate(v);
    b[off + 1] = @truncate(v >> 8);
}

fn unpredict(row: []i16, prev: []const i16, pred: u8) error{BadPredictor}!void {
    switch (pred) {
        0 => {},
        1 => {
            for (0..3) |c| row[c] +%= prev[c];
            var i: usize = 3;
            while (i < row.len) : (i += 3) {
                const left: i32 = row[i - 3];
                const up: i32 = prev[i];
                const ul: i32 = prev[i - 3];
                const use_up = @abs(up - ul) > @abs(left - ul);
                for (0..3) |c| row[i + c] +%= if (use_up) prev[i + c] else row[i - 3 + c];
            }
        },
        2 => {
            for (3..row.len) |i| row[i] +%= row[i - 3];
        },
        3 => {
            for (row, prev) |*r, p| r.* +%= p;
        },
        4 => {
            for (0..3) |c| row[c] +%= prev[c];
            for (3..row.len) |i| {
                var s: i32 = @as(i32, row[i - 3]) + prev[i] + 1;
                if (s < 0) s += 1;
                row[i] +%= @as(i16, @truncate(s >> 1));
            }
        },
        else => return error.BadPredictor,
    }
}

/// Palette expansion of a `npx`-pixel tile: `data` = planes then indices.
fn expandPalette(pal: []const u8, data: []const u8, npx: usize, pal_comps: usize, lay: PixelLayout, dst: []u8, stride: usize, w: usize) Error!void {
    const bpp = lay.bpp();
    const count = pal.len / bpp;
    const sep = lay.comps - pal_comps;
    const bpc = lay.bytes_per_comp;
    const idx = data[npx * sep * bpc ..][0..npx];
    for (idx, 0..) |ix, i| {
        if (ix >= count) return error.BadDeepmap;
        const o = dst[(i / w) * stride + (i % w) * bpp ..][0..bpp];
        @memcpy(o, pal[@as(usize, ix) * bpp ..][0..bpp]);
        for (0..sep) |c| {
            const s = c * npx * bpc + i * bpc;
            @memcpy(o[(pal_comps + c) * bpc ..][0..bpc], data[s..][0..bpc]);
        }
    }
}

/// Legacy dmap: 256x256 tiles, one segment each, geometry from the caller.
fn decodeLegacy(codecs: codec.Codecs, c: []const u8, width: u32, height: u32, dst: []u8, scratch: []u8) Error!usize {
    if (c.len < 28) return error.BadDeepmap;
    const method = c[20];
    const lay = PixelLayout.of(c[23]) orelse return error.UnsupportedDeepmap;
    const w: usize = width;
    const h: usize = height;
    const bpp = lay.bpp();
    const stride = w * bpp;
    if (dst.len < stride * h) return error.OutputTooSmall;
    if (method == 1) {
        if (c.len - 28 != stride * h) return error.GeometryMismatch;
        @memcpy(dst[0 .. stride * h], c[28..]);
        return h;
    }
    var pal: []const u8 = &.{};
    var pal_comps: usize = 0;
    var segs: Segments = undefined;
    switch (method) {
        2, 3 => segs = .{ .rest = c[28..], .next_len = le32(c, 24) },
        4 => {
            const desc = le32(c, 24);
            const count: usize = desc & 0xffff;
            pal_comps = desc >> 16;
            if (pal_comps == 0) pal_comps = lay.rc();
            if (count == 0 or count > 256 or pal_comps > lay.comps) return error.BadDeepmap;
            const pal_bytes = count * bpp;
            if (c.len < 28 + pal_bytes + 4) return error.BadDeepmap;
            pal = c[28..][0..pal_bytes];
            segs = .{ .rest = c[28 + pal_bytes + 4 ..], .next_len = le32(c, 28 + pal_bytes) };
        },
        else => return error.UnsupportedDeepmap,
    }
    const work = try Work.split(scratch, 256);
    var ty: usize = 0;
    while (ty < h) : (ty += 256) {
        const th = @min(256, h - ty);
        var tx: usize = 0;
        while (tx < w) : (tx += 256) {
            const tw = @min(256, w - tx);
            const s = (try segs.next()) orelse return error.BadDeepmap;
            const tile_dst = dst[ty * stride + tx * bpp ..];
            switch (method) {
                3 => {
                    const need = tw * th * bpp;
                    if (work.seg.len < need) return error.ScratchTooSmall;
                    const n = try codec.lzfseOrLzvn(codecs, s, work.seg[0..need]);
                    if (n != need) return error.BadDeepmap;
                    for (0..th) |r| @memcpy(tile_dst[r * stride ..][0 .. tw * bpp], work.seg[r * tw * bpp ..][0 .. tw * bpp]);
                },
                2 => {
                    const need = (defaultBytes(tw, th, lay) + 7) & ~@as(usize, 7);
                    if (work.seg.len < need) return error.ScratchTooSmall;
                    const n = try codec.lzfseOrLzvn(codecs, s, work.seg[0..need]);
                    if (n != need) return error.BadDeepmap;
                    try reconstruct(work.seg[0..n], tw, th, lay, tile_dst, stride, work.prev, work.cur);
                },
                4 => {
                    const npx = tw * th;
                    const need = npx * (1 + (lay.comps - pal_comps) * lay.bytes_per_comp);
                    if (work.seg.len < need) return error.ScratchTooSmall;
                    const n = try codec.lzfseOrLzvn(codecs, s, work.seg[0..need]);
                    if (n != need) return error.BadDeepmap;
                    try expandPalette(pal, work.seg[0..need], npx, pal_comps, lay, tile_dst, stride, tw);
                },
                else => unreachable,
            }
        }
    }
    if (segs.rest.len != 0) return error.BadDeepmap;
    return h;
}

// ── Tests ──────────────────────────────────────────────────────────────────
//
// Vectors: synthetic containers with stored-block LZFSE segments (so no
// codec is needed); expected pixels from an independent Python port of
// carfile-go's decoder, the same one that decoded every WhatsApp deepmap.

const std = @import("std");

const argb_default_src = "\x01\x00\x00\x00\x04\x00\x00\x00\xec\x00\x00\x00\x00\x00\x00\x00\x64\x6d\x70\x32\x02\x01\x0a\x04\x05\x00\x03\x00\x7c\x00\x00\x00\x62\x76\x78\x2d\x70\x00\x00\x00\xa5\x4d\xca\x18\x25\x30\xbb\x1d\x6d\x13\x2c\xde\xd6\x23\x7b\x01\x04\x00\x01\x02\x01\x01\x02\x01\x00\x02\x01\x02\x02\x00\x01\x00\x01\x02\x01\x00\x01\x01\x01\x01\x02\x00\x02\x00\x01\x02\x02\x00\x00\x01\x02\x01\x02\x01\x00\x01\x01\x01\x00\x01\x02\x01\x00\xa1\x10\x0c\xe1\x2e\x5d\x91\x50\xdb\x44\x56\xd4\xf5\x95\xfb\x1c\x49\x09\x02\x33\xfa\x69\x38\x1e\x22\xe7\x87\x4e\x38\xd9\xa2\x93\x08\xd9\x2a\xdf\xb5\xa0\xe8\x12\x2a\x60\x56\x48\x8c\x00\x00\x00\x00\x62\x76\x78\x24\x5c\x00\x00\x00\x62\x76\x78\x2d\x50\x00\x00\x00\x99\x7f\x5c\x7c\x29\x99\xfd\xaf\xe5\x93\x02\x03\x01\x01\x01\x01\x01\x00\x01\x01\x01\x02\x01\x02\x02\x00\x00\x00\x01\x02\x01\x01\x01\x00\x01\x01\x01\x00\x02\x01\x00\x00\xc5\x69\xc0\x00\x09\x64\x23\x90\x06\x09\xbb\x1e\x3c\x2a\x60\x74\xa0\x4a\x4e\xcd\x9b\x31\x72\xd5\xdd\x22\x46\x38\x13\xbe\x00\x00\x00\x00\x00\x00\x00\x00\x62\x76\x78\x24";
const argb_default_want = "\xb2\xb6\xa2\xa5\x87\x18\x49\x4d\x54\xe3\xc6\xca\x37\x6f\x53\x18\xf0\x78\xa0\x25\x20\xc0\x58\x30\x40\xeb\xee\xbb\x23\x43\xfb\x1d\x0e\xa8\x6e\x6d\xae\x4c\xfe\x13\x84\x55\x16\x2c\x18\x25\xee\xde\x82\x9a\xe2\xd6\xee\x39\xc4\x23\x89\x71\x41\x7b\x8a\xfe\xf2\x99\x54\xb0\xc4\x7f\x08\xa2\xe8\x5c\x18\xad\xb2\x7c\x1b\xfb\x8b\x29\x6f\x5d\x37\x99\xe2\x8a\x1e\xfd\x93\xa0\x01\xaf\x18\xe2\x90\xe5\x4f\xf6\xd1\x93";
const ga8_default_src = "\x01\x00\x00\x00\x04\x00\x00\x00\x4c\x00\x00\x00\x00\x00\x00\x00\x64\x6d\x70\x32\x02\x01\x0a\x02\x04\x00\x03\x00\x3c\x00\x00\x00\x62\x76\x78\x2d\x30\x00\x00\x00\xb1\x0b\xec\xb5\x56\x3b\xfc\x1e\x6f\x93\x42\x7e\x03\x01\x04\x00\x00\x01\x01\x01\x01\x00\x02\x00\x01\x01\x02\xd6\xc8\xa0\xb5\x05\x3e\xde\x0c\x21\x41\x18\x0e\x00\x00\x00\x00\x00\x00\x00\x00\x00\x62\x76\x78\x24";
const ga8_default_want = "\x6b\xb1\x64\x0b\xd0\xec\x26\xb5\xe9\x56\x88\x3b\x3f\xfc\x2c\x1e\xd9\x6f\x91\x93\xf4\x42\x97\x7e";
const argb_palette_src = "\x01\x00\x00\x00\x04\x00\x00\x00\x38\x00\x00\x00\x00\x00\x00\x00\x64\x6d\x70\x32\x04\x01\x0a\x04\x03\x00\x02\x00\x03\x00\x03\x00\x0a\x14\x1e\x00\x28\x32\x3c\x00\x46\x50\x5a\x00\x18\x00\x00\x00\x62\x76\x78\x2d\x0c\x00\x00\x00\xff\x80\x00\x07\x09\x0b\x00\x01\x02\x02\x01\x00\x62\x76\x78\x24";
const argb_palette_want = "\x0a\x14\x1e\xff\x28\x32\x3c\x80\x46\x50\x5a\x00\x46\x50\x5a\x07\x28\x32\x3c\x09\x0a\x14\x1e\x0b";
const ga8_lossless_src = "\x01\x00\x00\x00\x04\x00\x00\x00\x3c\x00\x00\x00\x00\x00\x00\x00\x64\x6d\x70\x32\x03\x01\x0a\x02\x02\x00\x04\x00\x14\x00\x00\x00\x62\x76\x78\x2d\x08\x00\x00\x00\x00\x01\x02\x03\x04\x05\x06\x07\x62\x76\x78\x24\x14\x00\x00\x00\x62\x76\x78\x2d\x08\x00\x00\x00\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x62\x76\x78\x24";
const ga8_lossless_want = "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f";
const kcbc_raw_src = "\x4b\x43\x42\x43\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x20\x00\x00\x00\x01\x00\x00\x00\x04\x00\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00\x64\x6d\x70\x32\x01\x01\x0a\x04\x01\x00\x01\x00\x01\x02\x03\x04\x4b\x43\x42\x43\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x24\x00\x00\x00\x01\x00\x00\x00\x04\x00\x00\x00\x14\x00\x00\x00\x00\x00\x00\x00\x64\x6d\x70\x32\x01\x01\x0a\x04\x01\x00\x02\x00\x05\x06\x07\x08\x09\x0a\x0b\x0c";
const kcbc_raw_want = "\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c";

fn expectDecode(src: []const u8, w: u32, h: u32, want: []const u8) !void {
    var dst: [256]u8 = undefined;
    var scratch: [16384]u8 = undefined;
    const lay = try decode(.{}, src, w, h, &dst, &scratch);
    const n = @as(usize, w) * h * lay.bpp();
    try std.testing.expectEqualSlices(u8, want, dst[0..n]);
}

test "deepmap2 default method: two segments, all predictors, YCoCg" {
    try expectDecode(argb_default_src, 5, 5, argb_default_want);
    try expectDecode(ga8_default_src, 4, 3, ga8_default_want);
}

test "deepmap2 palette, lossless and KCBC-chunked raw" {
    try expectDecode(argb_palette_src, 3, 2, argb_palette_want);
    try expectDecode(ga8_lossless_src, 2, 4, ga8_lossless_want);
    try expectDecode(kcbc_raw_src, 1, 3, kcbc_raw_want);
}

test "deepmap2 rejects wrong geometry and bad magic" {
    var dst: [256]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    try std.testing.expectError(error.GeometryMismatch, decode(.{}, argb_default_src, 5, 4, &dst, &scratch));
    try std.testing.expectError(error.GeometryMismatch, decode(.{}, argb_default_src, 6, 5, &dst, &scratch));
    var bad: [argb_palette_src.len]u8 = argb_palette_src.*;
    bad[16] = 'x';
    try std.testing.expectError(error.BadDeepmap, decode(.{}, &bad, 3, 2, &dst, &scratch));
    try std.testing.expectEqual(@as(u8, 4), (try info(argb_palette_src)).method);
}
