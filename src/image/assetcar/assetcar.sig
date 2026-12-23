//! assetcar — Apple asset catalog (Assets.car) reader in pure Sig.
//!
//! Zero-copy over the mapped file, no allocator: every slice points into the
//! caller's bytes or into buffers the caller passes in.
//!
//!   const cat = try assetcar.Catalog.open(file_bytes);
//!   const r = (try cat.lookup("ic_send", .{ .scale = 2, .appearance = .dark })) orelse ...;
//!   const sz = try assetcar.sizes(&cat, r);          // out / scratch bytes
//!   const content = try assetcar.render(&cat, codecs, r, out[0..sz.out], scratch[0..sz.scratch]);
//!   switch (content) {
//!       .bitmap => |b| ... // premultiplied BGRA8 or grey+alpha, b.width x b.height @ b.scale_x100
//!       .data => |d| ...   // SVG / PDF / JSON / JPEG / HEIF bytes for other code
//!       ...
//!   }
//!
//! Files:
//!   bom.sig        BOM store: blocks, named variables, B-trees
//!   car.sig        CAR tables, facets, appearances, trait matching, index
//!   rendition.sig  CSI header, TLVs (slices, metrics, internal links), bodies
//!   bitmap.sig     MLEC bodies: raw, RLE, zip, LZVN, LZFSE, palette-img,
//!                  KCBC, deepmap; conversion; atlas crop
//!   deepmap.sig    deepmap2 / legacy deepmap
//!   codec.sig      LZFSE / LZVN interface (`Codecs`), DEFLATE framing
//!
//! LZFSE and LZVN come from the caller through `Codecs` (zpm's
//! `src/compress/` provides both); see codec.sig.
//!
//! Layer 0: pure computation.

pub const bom = @import("bom.sig");
pub const car = @import("car.sig");
pub const rendition = @import("rendition.sig");
pub const bitmap = @import("bitmap.sig");
pub const deepmap = @import("deepmap.sig");
pub const codec = @import("codec.sig");

pub const Catalog = car.Catalog;
pub const Traits = car.Traits;
pub const Appearance = car.Appearance;
pub const Direction = car.Direction;
pub const Idiom = car.Idiom;
pub const Attr = car.Attr;
pub const Rendition = car.Rendition;
pub const Index = car.Index;
pub const IndexEntry = car.IndexEntry;
pub const Codecs = codec.Codecs;
pub const Bitmap = bitmap.Bitmap;
pub const Format = bitmap.Format;
pub const Sizes = bitmap.Sizes;
pub const Csi = rendition.Csi;

pub const Error = car.Error || bitmap.Error || error{ BrokenLink, NoContent };

pub const DataKind = enum { svg, pdf, jpeg, heif, data };

pub const Data = struct {
    kind: DataKind,
    /// Uniform type identifier for DATA renditions ("public.json").
    uti: ?[]const u8,
    bytes: []const u8,
};

pub const Content = union(enum) {
    /// Decoded pixels in the caller's `out`.
    bitmap: Bitmap,
    /// Raw payload: zero-copy, or decompressed into `out`.
    data: Data,
    color: rendition.Color,
    /// Pixels zpm cannot decode (ASTC, HEVC, JPEG-LZFSE, blurred, DXTC):
    /// the compression id and its bytes, for another decoder.
    encoded: rendition.BitmapBody,
    /// A rendition with nothing to draw (multisize set, gradient, layer
    /// stack, icon group...); read its CSI directly.
    other,
};

fn dataKind(pf: rendition.PixelFormat) DataKind {
    return switch (pf) {
        .svg => .svg,
        .pdf => .pdf,
        .jpeg => .jpeg,
        .heif => .heif,
        else => .data,
    };
}

fn isUndecodable(c: rendition.Compression) bool {
    return switch (c) {
        .uncompressed, .rle, .zip, .lzvn, .lzfse, .palette_img, .deepmap_lzfse, .deepmap2 => false,
        else => true,
    };
}

/// Buffer sizes `render` needs for `r` (zero for zero-copy content).
pub fn sizes(cat: *const Catalog, r: Rendition) Error!Sizes {
    const csi = r.csi;
    if (csi.internalLink()) |link| {
        const atlas = (try cat.linkTarget(link)) orelse return error.BrokenLink;
        const a = try bitmap.sizes(atlas.csi);
        const fmt = bitmap.outputFormat(atlas.csi.pixel_format) orelse return error.UnsupportedPixelFormat;
        return .{ .out = @as(usize, link.rect.w) * link.rect.h * fmt.bpp(), .scratch = a.out + a.scratch + 16 };
    }
    switch (csi.bodyKind()) {
        .bitmap => {
            const b = csi.bitmapBody().?;
            if (isUndecodable(b.compression)) return .{ .out = 0, .scratch = 0 };
            return bitmap.sizes(csi);
        },
        .raw_data => {
            const raw = csi.rawBody().?;
            if (!raw.compressed) return .{ .out = 0, .scratch = 0 };
            return .{ .out = codec.lzfseDecodedSize(raw.data) orelse return error.Corrupt, .scratch = 0 };
        },
        else => return .{ .out = 0, .scratch = 0 },
    }
}

/// Produces `r`'s content. `out` and `scratch` must be at least `sizes`.
pub fn render(cat: *const Catalog, codecs: Codecs, r: Rendition, out: []u8, scratch: []u8) Error!Content {
    const csi = r.csi;
    if (csi.internalLink()) |link| {
        const atlas = (try cat.linkTarget(link)) orelse return error.BrokenLink;
        const a = try bitmap.sizes(atlas.csi);
        if (scratch.len < a.out + a.scratch) return error.ScratchTooSmall;
        const decoded = try bitmap.decode(codecs, atlas.csi, scratch[0..a.out], scratch[a.out..]);
        return .{ .bitmap = try bitmap.crop(decoded, link.rect, csi.scale_x100, out) };
    }
    switch (csi.bodyKind()) {
        .bitmap => {
            const b = csi.bitmapBody().?;
            if (isUndecodable(b.compression)) return .{ .encoded = b };
            return .{ .bitmap = try bitmap.decode(codecs, csi, out, scratch) };
        },
        .raw_data => {
            const raw = csi.rawBody().?;
            var bytes = raw.data;
            if (raw.compressed) {
                const n = try codec.lzfse(codecs, raw.data, out);
                bytes = out[0..n];
            }
            return .{ .data = .{ .kind = dataKind(csi.pixel_format), .uti = csi.uti(), .bytes = bytes } };
        },
        .color => return .{ .color = csi.color() orelse return error.NoContent },
        else => return .other,
    }
}

test {
    _ = bom;
    _ = car;
    _ = rendition;
    _ = bitmap;
    _ = deepmap;
    _ = codec;
}

// ── Tests ──────────────────────────────────────────────────────────────────

const std = @import("std");

test "render resolves an internal link through its packed atlas" {
    const S = struct {
        var buf: [64 * 1024]u8 = undefined;
        var csi_a: [512]u8 = undefined;
        var csi_l: [512]u8 = undefined;
        var body: [64]u8 = undefined;
        var scratch: [4096]u8 = undefined;
    };
    var t = car.TestCar.init(&S.buf);
    t.addFacet("dot", 5);
    // 2x2 GA8 atlas, uncompressed. Rows top to bottom: (1,2) then (3,4).
    const px = "\x01\xff\x02\xff\x03\xff\x04\xff";
    @memcpy(S.body[0..4], "MLEC");
    rendition.putLe32(&S.body, 4, 0);
    rendition.putLe32(&S.body, 8, 0);
    rendition.putLe32(&S.body, 12, px.len);
    @memcpy(S.body[16..][0..px.len], px);
    t.addRendition(.{ 0, 1, 0, 0, 0, 9, 181, 1 }, rendition.buildCsi(&S.csi_a, .{
        .name = "ZZZZPackedAsset-1.0.1-gamut0",
        .width = 2,
        .height = 2,
        .pixel_format = rendition.fourcc("GA8 "),
        .layout = rendition.Layout.packed_image,
        .body = S.body[0 .. 16 + px.len],
    }));
    // Link: x=1, y=0 (bottom row), 1x1 -> the pixel "4".
    const link = "\xf2\x03\x00\x00\x32\x00\x00\x00" ++ "KLNI" ++ "\x00" ** 4 ++ "\x01\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++ "\x0c\x00" ++ "\x14\x00\x00\x00" ++
        "\x01\x00\x09\x00\x02\x00\xb5\x00\x08\x00\x01\x00\x0c\x00\x01\x00\x00\x00\x00\x00";
    t.addRendition(.{ 0, 1, 0, 0, 5, 85, 181, 0 }, rendition.buildCsi(&S.csi_l, .{
        .name = "dot.png",
        .width = 1,
        .height = 1,
        .pixel_format = rendition.fourcc("GA8 "),
        .layout = rendition.Layout.internal_reference,
        .tlv = link,
    }));
    const cat = try Catalog.open(t.finish());
    const r = (try cat.lookup("dot", .{ .scale = 1, .idioms = &.{} })).?;
    const sz = try sizes(&cat, r);
    try std.testing.expectEqual(@as(usize, 2), sz.out);
    var out: [2]u8 = undefined;
    const content = try render(&cat, .{}, r, &out, S.scratch[0..sz.scratch]);
    try std.testing.expectEqualSlices(u8, "\x04\xff", content.bitmap.pixels);
    try std.testing.expectEqual(Format.ga8, content.bitmap.format);
}
