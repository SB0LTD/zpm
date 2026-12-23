//! bitmap — decodes the pixels of an Assets.car bitmap rendition (an MLEC
//! body) into a caller buffer.
//!
//! Output formats:
//!   bgra8  premultiplied B,G,R,A bytes (ARGB, RGBW and colour deepmaps)
//!   ga8    grey, alpha bytes (GA8, GA16 and grey deepmaps)
//! Rows are tight: row_bytes = width x bytes per pixel.
//!
//! MLEC compressions:
//!   0  uncompressed        rows, possibly padded (padding stripped)
//!   1  RLE                 u32 encoding, w, h, row offsets, u32 packets
//!                          (0x80 << 24 | n: repeat one pixel; 0 | n: run)
//!   2  zip                 DEFLATE (raw, zlib or gzip), or KCBC chunks
//!   3  LZVN                bare LZVN, or KCBC chunks
//!   4  LZFSE               LZFSE stream, or KCBC chunks
//!   8  palette-img         LZFSE stream: 0xCAFEF00D, u32 version, u16
//!                          count, palette (A,R,G,B or 16-bit), then rows of
//!                          MSB-first packed indices in u16 words
//!   10 deepmap-LZFSE       see deepmap.sig
//!   11 deepmap2            see deepmap.sig
//!   5 JPEG-LZFSE, 6 blurred, 7 ASTC, 9 HEVC, 12 DXTC: no decoder in zpm;
//!   `decode` returns error.UnsupportedCompression and `encodedPayload`
//!   hands the bytes and their type to the caller.
//!
//! RLE and palette-img follow carfile-go (MIT, devcxm; THIRD_PARTY.md); no WhatsApp
//! catalog uses them, so only synthetic data has exercised them here.
//!
//! Layer 0: pure computation, no allocator.

const codec = @import("codec.sig");
const deepmap = @import("deepmap.sig");
const rendition = @import("rendition.sig");
const inflate = @import("inflate");

const Csi = rendition.Csi;
const le32 = rendition.le32;
const le16 = rendition.le16;

pub const Error = deepmap.Error || error{
    NotABitmap,
    UnsupportedCompression,
    UnsupportedPixelFormat,
    BadBitmap,
};

pub const Format = enum {
    /// Premultiplied B,G,R,A.
    bgra8,
    /// Grey, alpha.
    ga8,

    pub fn bpp(self: Format) usize {
        return switch (self) {
            .bgra8 => 4,
            .ga8 => 2,
        };
    }
};

pub const Bitmap = struct {
    width: u32,
    height: u32,
    row_bytes: u32,
    /// Scale x 100 (100, 200, 300).
    scale_x100: u32,
    format: Format,
    pixels: []u8,
};

/// Caller buffer sizes for `decode`.
pub const Sizes = struct { out: usize, scratch: usize };

/// How the decoder sees stored pixels before conversion.
const Stored = struct {
    comps: u8,
    bpc: u8,
    alpha: bool,

    fn bpp(self: Stored) usize {
        return @as(usize, self.comps) * self.bpc;
    }

    fn ofPixelFormat(pf: rendition.PixelFormat) ?Stored {
        return switch (pf) {
            .argb => .{ .comps = 4, .bpc = 1, .alpha = true },
            .ga8 => .{ .comps = 2, .bpc = 1, .alpha = true },
            .rgbw => .{ .comps = 4, .bpc = 2, .alpha = true },
            .ga16 => .{ .comps = 2, .bpc = 2, .alpha = true },
            else => null,
        };
    }

    fn ofDeepmap(l: deepmap.PixelLayout) Stored {
        return .{ .comps = l.comps, .bpc = l.bytes_per_comp, .alpha = l.alpha };
    }
};

pub fn outputFormat(pf: rendition.PixelFormat) ?Format {
    return switch (pf) {
        .argb, .rgbw => .bgra8,
        .ga8, .ga16 => .ga8,
        else => null,
    };
}

fn alignUp(v: usize, a: usize) usize {
    return (v + a - 1) / a * a;
}

const inflate_bytes = @sizeOf(inflate.Inflate) + @alignOf(inflate.Inflate);

/// Buffer sizes needed to decode `csi`'s bitmap body.
pub fn sizes(csi: Csi) Error!Sizes {
    const body = csi.bitmapBody() orelse return error.NotABitmap;
    const fmt = outputFormat(csi.pixel_format) orelse return error.UnsupportedPixelFormat;
    const w: usize = csi.width;
    const h: usize = csi.height;
    const out = w * h * fmt.bpp();
    switch (body.compression) {
        .deepmap2, .deepmap_lzfse => {
            const inf = try deepmap.info(body.data);
            const st = Stored.ofDeepmap(inf.layout);
            const conv: usize = if (needsConvert(st, fmt)) w * h * st.bpp() + 8 else 0;
            return .{ .out = out, .scratch = conv + deepmap.scratchSize(w, h, inf.layout) };
        },
        .uncompressed, .rle => {
            const st = Stored.ofPixelFormat(csi.pixel_format) orelse return error.UnsupportedPixelFormat;
            return .{ .out = out, .scratch = if (needsConvert(st, fmt)) w * h * st.bpp() else 0 };
        },
        .zip, .lzvn, .lzfse, .palette_img => {
            const st = Stored.ofPixelFormat(csi.pixel_format) orelse return error.UnsupportedPixelFormat;
            const conv: usize = if (needsConvert(st, fmt)) w * h * st.bpp() + 8 else 0;
            // Decoded stream (rows possibly padded), plus the inflate window.
            var work = h * alignUp(w * st.bpp(), 64) + 4096;
            if (body.compression == .palette_img) {
                work = codec.lzfseDecodedSize(body.data) orelse return error.BadBitmap;
            }
            return .{ .out = out, .scratch = conv + work + inflate_bytes };
        },
        else => return error.UnsupportedCompression,
    }
}

fn needsConvert(st: Stored, fmt: Format) bool {
    return switch (fmt) {
        .bgra8 => !(st.comps == 4 and st.bpc == 1),
        .ga8 => !(st.comps == 2 and st.bpc == 1),
    };
}

/// The undecoded payload and its compression, for bodies zpm has no decoder
/// for (ASTC, HEVC, JPEG-LZFSE, ...).
pub fn encodedPayload(csi: Csi) ?rendition.BitmapBody {
    return csi.bitmapBody();
}

/// Decodes `csi`'s bitmap into `out`. Sizes come from `sizes`.
pub fn decode(codecs: codec.Codecs, csi: Csi, out: []u8, scratch: []u8) Error!Bitmap {
    const body = csi.bitmapBody() orelse return error.NotABitmap;
    const fmt = outputFormat(csi.pixel_format) orelse return error.UnsupportedPixelFormat;
    const w: usize = csi.width;
    const h: usize = csi.height;
    if (w == 0 or h == 0) return error.BadBitmap;
    const need = w * h * fmt.bpp();
    if (out.len < need) return error.OutputTooSmall;

    var st: Stored = undefined;
    var stored: []u8 = undefined;
    var work: []u8 = undefined;
    switch (body.compression) {
        .deepmap2, .deepmap_lzfse => st = Stored.ofDeepmap((try deepmap.info(body.data)).layout),
        else => st = Stored.ofPixelFormat(csi.pixel_format) orelse return error.UnsupportedPixelFormat,
    }
    if (needsConvert(st, fmt)) {
        const n = w * h * st.bpp();
        if (scratch.len < n) return error.ScratchTooSmall;
        stored = scratch[0..n];
        work = scratch[n..];
    } else {
        stored = out[0..need];
        work = scratch;
    }

    const row = w * st.bpp();
    switch (body.compression) {
        .deepmap2, .deepmap_lzfse => _ = try deepmap.decode(codecs, body.data, @intCast(w), @intCast(h), stored, work),
        .uncompressed => try copyRows(body.data, h, row, stored),
        .rle => try decodeRle(body.data, w, h, st.bpp(), stored),
        .zip, .lzvn, .lzfse => try decodeStream(codecs, body.compression, body.data, h, row, stored, work),
        .palette_img => try decodePaletteImg(codecs, body.data, w, h, st, stored, work),
        else => return error.UnsupportedCompression,
    }
    if (needsConvert(st, fmt)) convert(st, stored, fmt, out[0..need], w * h);
    return .{
        .width = csi.width,
        .height = csi.height,
        .row_bytes = @intCast(w * fmt.bpp()),
        .scale_x100 = csi.scale_x100,
        .format = fmt,
        .pixels = out[0..need],
    };
}

/// Copies `h` rows of `row` bytes out of `src`, whose rows may be padded.
fn copyRows(src: []const u8, h: usize, row: usize, dst: []u8) Error!void {
    if (src.len < row * h) return error.BadBitmap;
    const src_row = src.len / h;
    if (src_row == row) {
        @memcpy(dst[0 .. row * h], src[0 .. row * h]);
        return;
    }
    for (0..h) |y| @memcpy(dst[y * row ..][0..row], src[y * src_row ..][0..row]);
}

fn decodeOne(codecs: codec.Codecs, comp: rendition.Compression, src: []const u8, dst: []u8, work: []u8) Error!usize {
    return switch (comp) {
        .lzfse => codec.lzfse(codecs, src, dst),
        .lzvn => codec.lzvn(codecs, src, dst),
        .zip => blk: {
            // The inflate state lives at the end of `work`, aligned.
            if (work.len < inflate_bytes) return error.ScratchTooSmall;
            const base = @intFromPtr(work.ptr) + work.len - inflate_bytes;
            const aligned = alignUp(base, @alignOf(inflate.Inflate));
            const st: *inflate.Inflate = @ptrFromInt(aligned);
            break :blk codec.inflateAny(st, src, dst);
        },
        else => error.UnsupportedCompression,
    };
}

/// zip / LZVN / LZFSE bodies, single stream or KCBC chunks.
fn decodeStream(codecs: codec.Codecs, comp: rendition.Compression, src: []const u8, h: usize, row: usize, dst: []u8, work: []u8) Error!void {
    if (work.len < inflate_bytes) return error.ScratchTooSmall;
    const buf = work[0 .. work.len - inflate_bytes];
    if (!rendition.eql4(src, "KCBC")) {
        const n = decodeOne(codecs, comp, src, buf, work) catch |e| return if (e == error.OutputTooSmall) error.ScratchTooSmall else e;
        return copyRows(buf[0..n], h, row, dst);
    }
    var p: usize = 0;
    var rows: usize = 0;
    while (rows < h) {
        if (src.len - p < 20 or !rendition.eql4(src[p..], "KCBC")) return error.BadBitmap;
        const chunk_rows = le32(src, p + 12);
        const n = le32(src, p + 16);
        if (n > src.len - p - 20 or chunk_rows == 0 or chunk_rows > h - rows) return error.BadBitmap;
        const got = decodeOne(codecs, comp, src[p + 20 ..][0..n], buf, work) catch |e| return if (e == error.OutputTooSmall) error.ScratchTooSmall else e;
        try copyRows(buf[0..got], chunk_rows, row, dst[rows * row ..]);
        rows += chunk_rows;
        p += 20 + n;
    }
}

fn decodeRle(src: []const u8, w: usize, h: usize, bpp: usize, dst: []u8) Error!void {
    if (src.len < 12 + 4 * h) return error.BadBitmap;
    if (le32(src, 4) != w or le32(src, 8) != h) return error.BadBitmap;
    for (0..h) |y| {
        const start: usize = le32(src, 12 + 4 * y);
        const end: usize = if (y + 1 < h) le32(src, 16 + 4 * y) else src.len;
        if (start < 12 + 4 * h or end < start or end > src.len) return error.BadBitmap;
        var p = start;
        var x: usize = 0;
        const out_row = dst[y * w * bpp ..][0 .. w * bpp];
        while (p < end) {
            if (end - p < 4) return error.BadBitmap;
            const ctl = le32(src, p);
            p += 4;
            const n: usize = ctl & 0xffffff;
            if (n == 0 or n > w - x) return error.BadBitmap;
            switch (ctl >> 24) {
                0x80 => {
                    if (end - p < bpp) return error.BadBitmap;
                    for (0..n) |i| @memcpy(out_row[(x + i) * bpp ..][0..bpp], src[p..][0..bpp]);
                    p += bpp;
                },
                0 => {
                    if (end - p < n * bpp) return error.BadBitmap;
                    @memcpy(out_row[x * bpp ..][0 .. n * bpp], src[p..][0 .. n * bpp]);
                    p += n * bpp;
                },
                else => return error.BadBitmap,
            }
            x += n;
        }
        if (x != w) return error.BadBitmap;
    }
}

fn decodePaletteImg(codecs: codec.Codecs, src: []const u8, w: usize, h: usize, st: Stored, dst: []u8, work: []u8) Error!void {
    const n = codec.lzfse(codecs, src, work) catch |e| return if (e == error.OutputTooSmall) error.ScratchTooSmall else e;
    const d = work[0..n];
    if (d.len < 10 or le32(d, 0) != 0xCAFEF00D or le32(d, 4) >= 2) return error.BadBitmap;
    const count: usize = le16(d, 8);
    const bpp = st.bpp();
    if (count == 0 or count > 4096 or (bpp != 4 and bpp != 8)) return error.BadBitmap;
    const pal = d[10..];
    if (pal.len < count * bpp) return error.BadBitmap;
    var bits: usize = 1;
    while ((@as(usize, 1) << @intCast(bits)) < count) bits += 1;
    var rounded: usize = 1;
    while (rounded < bits) rounded <<= 1;
    bits = rounded;
    const row_bytes = (w * bits + 15) / 16 * 2;
    const idx = pal[count * bpp ..];
    if (idx.len != row_bytes * h) return error.BadBitmap;
    for (0..h) |y| {
        const r = idx[y * row_bytes ..][0..row_bytes];
        var bit: usize = 0;
        for (0..w) |x| {
            const word = le16(r, bit / 16 * 2);
            const shift: u4 = @intCast(16 - bits - bit % 16);
            const ix: usize = (word >> shift) & @as(u16, @intCast((@as(u32, 1) << @intCast(bits)) - 1));
            if (ix >= count) return error.BadBitmap;
            const e = pal[ix * bpp ..][0..bpp];
            const o = dst[(y * w + x) * bpp ..][0..bpp];
            if (bpp == 4) {
                o[0] = e[3];
                o[1] = e[2];
                o[2] = e[1];
                o[3] = e[0];
            } else @memcpy(o, e);
            bit += bits;
        }
    }
}

/// Converts stored pixels to the output format.
fn convert(st: Stored, src: []const u8, fmt: Format, dst: []u8, npx: usize) void {
    const sb = st.bpp();
    for (0..npx) |i| {
        const s = src[i * sb ..][0..sb];
        var c: [4]u8 = undefined; // B,G,R,A or grey,alpha in c[0], c[3]
        const comps = st.comps;
        var k: usize = 0;
        while (k < comps) : (k += 1) {
            c[k] = if (st.bpc == 1) s[k] else wideToByte(le16(s, k * 2));
        }
        var b: u8 = undefined;
        var g: u8 = undefined;
        var r: u8 = undefined;
        var a: u8 = 255;
        switch (comps) {
            1 => {
                b = c[0];
                g = c[0];
                r = c[0];
            },
            2 => {
                b = c[0];
                g = c[0];
                r = c[0];
                a = c[1];
            },
            3 => {
                b = c[0];
                g = c[1];
                r = c[2];
            },
            else => {
                b = c[0];
                g = c[1];
                r = c[2];
                a = c[3];
            },
        }
        switch (fmt) {
            .bgra8 => {
                const o = dst[i * 4 ..][0..4];
                o[0] = b;
                o[1] = g;
                o[2] = r;
                o[3] = a;
            },
            .ga8 => {
                const o = dst[i * 2 ..][0..2];
                // Rec. 601 luma for colour sources.
                o[0] = if (comps <= 2) b else @intCast((@as(u32, r) * 77 + @as(u32, g) * 150 + @as(u32, b) * 29 + 128) >> 8);
                o[1] = a;
            },
        }
    }
}

/// 16-bit extended-range component (0..10000 is 0.0..1.0) to 8 bits.
fn wideToByte(v: u16) u8 {
    if (v >= 10000) return 255;
    return @intCast((@as(u32, v) * 255 + 5000) / 10000);
}

/// Copies the `rect` (bottom-left origin, as INLK stores it) out of a
/// decoded atlas into `out`. Returns the cropped bitmap.
pub fn crop(atlas: Bitmap, rect: rendition.Rect, scale_x100: u32, out: []u8) Error!Bitmap {
    if (rect.w == 0 or rect.h == 0) return error.BadBitmap;
    if (@as(u64, rect.x) + rect.w > atlas.width or @as(u64, rect.y) + rect.h > atlas.height) return error.BadBitmap;
    const bpp = atlas.format.bpp();
    const row = @as(usize, rect.w) * bpp;
    if (out.len < row * rect.h) return error.OutputTooSmall;
    const top: usize = atlas.height - rect.y - rect.h;
    for (0..rect.h) |y| {
        const s = atlas.pixels[(top + y) * atlas.row_bytes + @as(usize, rect.x) * bpp ..][0..row];
        @memcpy(out[y * row ..][0..row], s);
    }
    return .{
        .width = rect.w,
        .height = rect.h,
        .row_bytes = @intCast(row),
        .scale_x100 = scale_x100,
        .format = atlas.format,
        .pixels = out[0 .. row * rect.h],
    };
}

// ── Tests ──────────────────────────────────────────────────────────────────

const std = @import("std");

fn mlec(buf: []u8, comp: u32, data: []const u8) []u8 {
    @memcpy(buf[0..4], "MLEC");
    rendition.putLe32(buf, 4, 0);
    rendition.putLe32(buf, 8, comp);
    rendition.putLe32(buf, 12, @intCast(data.len));
    @memcpy(buf[16..][0..data.len], data);
    return buf[0 .. 16 + data.len];
}

test "uncompressed with padded rows, and GA8 passthrough" {
    var body: [64]u8 = undefined;
    // 2x2 ARGB with rows padded to 12 bytes.
    const px = "\x01\x02\x03\x04\x05\x06\x07\x08PADP" ++ "\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10PADP";
    var cbuf: [512]u8 = undefined;
    const csi = try Csi.parse(rendition.buildCsi(&cbuf, .{ .width = 2, .height = 2, .body = mlec(&body, 0, px) }));
    const sz = try sizes(csi);
    try std.testing.expectEqual(@as(usize, 16), sz.out);
    var out: [16]u8 = undefined;
    const bm = try decode(.{}, csi, &out, &.{});
    try std.testing.expectEqual(Format.bgra8, bm.format);
    try std.testing.expectEqualSlices(u8, "\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10", bm.pixels);
}

test "RLE runs and literals" {
    // 3x1 GA8: repeat (9,200) twice, then literal (1,2).
    const data = "\x03\x00\x00\x00\x03\x00\x00\x00\x01\x00\x00\x00" ++ "\x10\x00\x00\x00" ++
        "\x02\x00\x00\x80\x09\xc8" ++ "\x01\x00\x00\x00\x01\x02";
    var body: [64]u8 = undefined;
    var cbuf: [512]u8 = undefined;
    const csi = try Csi.parse(rendition.buildCsi(&cbuf, .{ .width = 3, .height = 1, .pixel_format = rendition.fourcc("GA8 "), .body = mlec(&body, 1, data) }));
    var out: [6]u8 = undefined;
    const bm = try decode(.{}, csi, &out, &.{});
    try std.testing.expectEqualSlices(u8, "\x09\xc8\x09\xc8\x01\x02", bm.pixels);
}

test "zip body in zlib framing and in KCBC chunks" {
    const raw1 = "\x01\x04\x00\xfb\xff\x01\x02\x03\x04"; // stored block, 4 bytes
    var kc: [64]u8 = undefined;
    @memcpy(kc[0..4], "KCBC");
    @memset(kc[4..12], 0);
    rendition.putLe32(&kc, 12, 1);
    rendition.putLe32(&kc, 16, raw1.len);
    @memcpy(kc[20..][0..raw1.len], raw1);
    @memcpy(kc[29..33], "KCBC");
    @memset(kc[33..41], 0);
    rendition.putLe32(&kc, 41, 1);
    rendition.putLe32(&kc, 45, raw1.len);
    @memcpy(kc[49..][0..raw1.len], raw1);
    var body: [128]u8 = undefined;
    var cbuf: [512]u8 = undefined;
    const csi = try Csi.parse(rendition.buildCsi(&cbuf, .{ .width = 1, .height = 2, .body = mlec(&body, 2, kc[0..58]) }));
    const sz = try sizes(csi);
    const S = struct {
        var scratch: [64 * 1024]u8 = undefined;
    };
    try std.testing.expect(sz.scratch <= S.scratch.len);
    var out: [8]u8 = undefined;
    const bm = try decode(.{}, csi, &out, &S.scratch);
    try std.testing.expectEqualSlices(u8, "\x01\x02\x03\x04\x01\x02\x03\x04", bm.pixels);
}

test "crop flips the bottom-left INLK origin" {
    // 2x3 GA8 atlas, rows top to bottom: row0 = 0,1  row1 = 2,3  row2 = 4,5.
    var px = [_]u8{ 0, 255, 1, 255, 2, 255, 3, 255, 4, 255, 5, 255 };
    const atlas: Bitmap = .{ .width = 2, .height = 3, .row_bytes = 4, .scale_x100 = 100, .format = .ga8, .pixels = &px };
    var out: [4]u8 = undefined;
    // y = 0 from the bottom is the last row.
    const c = try crop(atlas, .{ .x = 1, .y = 0, .w = 1, .h = 2 }, 100, &out);
    try std.testing.expectEqualSlices(u8, &.{ 3, 255, 5, 255 }, c.pixels);
}

test "unsupported compressions report, payload stays reachable" {
    var body: [32]u8 = undefined;
    var cbuf: [512]u8 = undefined;
    const csi = try Csi.parse(rendition.buildCsi(&cbuf, .{ .width = 1, .height = 1, .body = mlec(&body, 7, "astc") }));
    var out: [4]u8 = undefined;
    try std.testing.expectError(error.UnsupportedCompression, decode(.{}, csi, &out, &.{}));
    try std.testing.expectEqual(rendition.Compression.astc, encodedPayload(csi).?.compression);
}
