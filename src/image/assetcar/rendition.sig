//! rendition — the CSI header, TLV list and body containers of one
//! Assets.car rendition. Zero-copy views over the rendition's value block.
//!
//! CSI header (little-endian, magic stored "ISTC"):
//!
//!   0   "ISTC"            4   u32 version (1)    8  u32 flags
//!   12  u32 width          16  u32 height        20 u32 scale x 100
//!   24  u32 pixel format (FourCC, stored reversed: "ARGB" is bytes BGRA)
//!   28  u32 color space (low 4 bits)             32 u32 modification time
//!   36  u16 layout         38  u16 reserved      40 char name[128]
//!   168 u32 TLV length     172 u32 bitmap count  176 u32 reserved
//!   180 u32 bitmap length[bitmap count]
//!   ... TLV records (u32 type, u32 length, value), then the body.
//!
//! Flags, as read from the data: bit 2 vector-derived, bits 3-4 the template
//! rendering mode (0 original, 1 template, 2 default; matches every
//! WhatsApp rendition: tinted glyphs are 1, app icons 0), bit 6 set on
//! direction-mirrorable arrows, bit 8 on vector-preserving renditions.
//! (Other readers call bits 4-7 the "bitmap encoding"; the data says the
//! template mode reading is the useful one.)
//!
//! TLV types handled: 0x3E9 slices, 0x3EB metrics (alignment insets),
//! 0x3EC blend mode + opacity, 0x3ED UTI, 0x3EE EXIF orientation,
//! 0x3F2 internal link (INLK) into a packed atlas. Others stay reachable
//! through `tlvs()`.
//!
//! Bodies (stored FourCCs are reversed on disk):
//!   MLEC ("CELM") compressed bitmap: u32 flags, u32 compression, u32 length
//!   DWAR ("RAWD") raw data: u32 flags (1 = LZFSE-compressed), u32 length
//!   RLOC ("COLR") color: u32 version, u32 color space, u32 n, f64 x n
//!   MSIS ("SISM") multisize image set: u32 version, u32 count, entries
//!   GGRA ("ARGG") gradient
//!   (no body)     internal link: pixels live in a ZZZZPackedAsset atlas
//!
//! Layer 0: pure computation, no allocator.

pub const Error = error{ NotCsi, Truncated };

pub fn le32(b: []const u8, off: usize) u32 {
    return @as(u32, b[off]) | (@as(u32, b[off + 1]) << 8) | (@as(u32, b[off + 2]) << 16) | (@as(u32, b[off + 3]) << 24);
}

pub fn le16(b: []const u8, off: usize) u16 {
    return @as(u16, b[off]) | (@as(u16, b[off + 1]) << 8);
}

pub fn le64(b: []const u8, off: usize) u64 {
    return @as(u64, le32(b, off)) | (@as(u64, le32(b, off + 4)) << 32);
}

/// A FourCC as the CSI header stores it (`fourcc("ARGB")`).
pub fn fourcc(comptime s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | s[3];
}

pub const PixelFormat = enum(u32) {
    argb = fourcc("ARGB"), // 8-bit premultiplied, bytes B,G,R,A
    ga8 = fourcc("GA8 "), // 8-bit grey + alpha
    ga16 = fourcc("GA16"),
    rgbw = fourcc("RGBW"), // 16-bit extended range, B,G,R,A
    rgb5 = fourcc("RGB5"),
    data = fourcc("DATA"),
    jpeg = fourcc("JPEG"),
    heif = fourcc("HEIF"),
    svg = fourcc("SVG "),
    pdf = fourcc("PDF "),
    none = 0,
    _,
};

/// CSI layout values (CoreUI's `kCoreThemeLayout...`).
pub const Layout = struct {
    pub const vector: u16 = 9;
    pub const one_part_fixed: u16 = 10;
    pub const one_part_tile: u16 = 11;
    pub const one_part_scale: u16 = 12;
    pub const data: u16 = 1000;
    pub const external_link: u16 = 1001;
    pub const layer_stack: u16 = 1002;
    pub const internal_reference: u16 = 1003;
    pub const packed_image: u16 = 1004;
    pub const named_content: u16 = 1005;
    pub const thinning_placeholder: u16 = 1006;
    pub const texture: u16 = 1007;
    pub const texture_image: u16 = 1008;
    pub const color: u16 = 1009;
    pub const multisize_image_set: u16 = 1010;
    pub const layer_reference: u16 = 1011;
    pub const content_rendition: u16 = 1012;
    pub const recognition_object: u16 = 1013;
    pub const symbol: u16 = 1017; // SF Symbol-style vector glyph (SVG body)
    pub const icon_image_stack: u16 = 1019;
    pub const icon_group: u16 = 1020;
    pub const named_gradient: u16 = 1021;
};

pub const TemplateMode = enum(u2) { original = 0, template = 1, automatic = 2, _ };

pub const Tlv = struct {
    pub const slices: u32 = 0x3E9;
    pub const metrics: u32 = 0x3EB;
    pub const blend: u32 = 0x3EC;
    pub const uti: u32 = 0x3ED;
    pub const exif_orientation: u32 = 0x3EE;
    pub const internal_link: u32 = 0x3F2;
};

pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

/// Alignment insets from the metrics TLV, in pixels.
pub const Insets = struct { top: u32, left: u32, bottom: u32, right: u32 };

pub const Metrics = struct {
    insets: Insets,
    width: u32,
    height: u32,
};

/// An INLK record: this rendition's pixels are `rect` inside the packed
/// atlas named by `key` (u16 attribute, u16 value pairs, 0/0-terminated).
/// `rect` has a bottom-left origin, as CoreGraphics does.
pub const InternalLink = struct {
    rect: Rect,
    layout: u16,
    key: []const u8,

    /// Value of `attr` in the link key, or 0.
    pub fn keyValue(self: InternalLink, attr: u16) u16 {
        var p: usize = 0;
        while (p + 4 <= self.key.len) : (p += 4) {
            const a = le16(self.key, p);
            const v = le16(self.key, p + 2);
            if (a == 0 and v == 0) break;
            if (a == attr) return v;
        }
        return 0;
    }
};

pub const BodyKind = enum {
    none,
    /// MLEC: compressed bitmap.
    bitmap,
    /// DWAR: raw data (SVG, PDF, JPEG, HEIF, JSON, ...), maybe LZFSE'd.
    raw_data,
    color,
    multisize_set,
    gradient,
    unknown,
};

pub const Compression = enum(u32) {
    uncompressed = 0,
    rle = 1,
    zip = 2,
    lzvn = 3,
    lzfse = 4,
    jpeg_lzfse = 5,
    blurred = 6,
    astc = 7,
    palette_img = 8,
    hevc = 9,
    deepmap_lzfse = 10,
    deepmap2 = 11,
    dxtc = 12,
    _,
};

pub const Csi = struct {
    bytes: []const u8,
    version: u32,
    flags: u32,
    width: u32,
    height: u32,
    /// Scale x 100 (200 = @2x). 0 for scale-independent (vector, data).
    scale_x100: u32,
    pixel_format: PixelFormat,
    color_space: u32,
    layout: u16,
    name: []const u8,
    tlv: []const u8,
    body: []const u8,

    pub fn parse(b: []const u8) Error!Csi {
        if (b.len < 184 or !eql4(b[0..4], "ISTC")) return error.NotCsi;
        const tlv_len: u64 = le32(b, 168);
        const nbitmaps: u64 = le32(b, 172);
        const tlv_start: u64 = 180 + nbitmaps * 4;
        if (tlv_start + tlv_len > b.len) return error.Truncated;
        var name_len: usize = 0;
        while (name_len < 128 and b[40 + name_len] != 0) name_len += 1;
        const tlv_end: usize = @intCast(tlv_start + tlv_len);
        return .{
            .bytes = b,
            .version = le32(b, 4),
            .flags = le32(b, 8),
            .width = le32(b, 12),
            .height = le32(b, 16),
            .scale_x100 = le32(b, 20),
            .pixel_format = @enumFromInt(le32(b, 24)),
            .color_space = le32(b, 28) & 0xf,
            .layout = le16(b, 36),
            .name = b[40..][0..name_len],
            .tlv = b[@intCast(tlv_start)..tlv_end],
            .body = b[tlv_end..],
        };
    }

    pub fn isVector(self: Csi) bool {
        return self.flags & 0x4 != 0;
    }

    pub fn templateMode(self: Csi) TemplateMode {
        return @enumFromInt(@as(u2, @truncate(self.flags >> 3)));
    }

    /// Set on images marked to mirror under right-to-left layout.
    pub fn isFlippable(self: Csi) bool {
        return self.flags & 0x40 != 0;
    }

    pub fn tlvs(self: Csi) TlvIterator {
        return .{ .bytes = self.tlv, .pos = 0 };
    }

    pub fn findTlv(self: Csi, t: u32) ?[]const u8 {
        var it = self.tlvs();
        while (it.next()) |rec| {
            if (rec.type == t) return rec.value;
        }
        return null;
    }

    /// The slice rects (count, then x,y,w,h each). Returns the count stored
    /// into `out`.
    pub fn slices(self: Csi, out: []Rect) usize {
        const v = self.findTlv(Tlv.slices) orelse return 0;
        if (v.len < 4) return 0;
        const n = le32(v, 0);
        var i: usize = 0;
        while (i < n and i < out.len and 4 + 16 * (i + 1) <= v.len) : (i += 1) {
            const o = 4 + 16 * i;
            out[i] = .{ .x = le32(v, o), .y = le32(v, o + 4), .w = le32(v, o + 8), .h = le32(v, o + 12) };
        }
        return i;
    }

    /// First metrics record: edge bottom-left (w = left, h = bottom), edge
    /// top-right (w = right, h = top), image size (w, h). Field order is
    /// CoreUI's CUIMetrics as published in ThemeEngine's headers; no WhatsApp
    /// rendition carries non-zero insets to confirm it against.
    pub fn metrics(self: Csi) ?Metrics {
        const v = self.findTlv(Tlv.metrics) orelse return null;
        if (v.len < 28 or le32(v, 0) == 0) return null;
        return .{
            .insets = .{ .left = le32(v, 4), .bottom = le32(v, 8), .right = le32(v, 12), .top = le32(v, 16) },
            .width = le32(v, 20),
            .height = le32(v, 24),
        };
    }

    pub fn opacity(self: Csi) f32 {
        const v = self.findTlv(Tlv.blend) orelse return 1.0;
        if (v.len < 8) return 1.0;
        return @bitCast(le32(v, 4));
    }

    pub fn blendMode(self: Csi) u32 {
        const v = self.findTlv(Tlv.blend) orelse return 0;
        return if (v.len >= 4) le32(v, 0) else 0;
    }

    pub fn exifOrientation(self: Csi) u32 {
        const v = self.findTlv(Tlv.exif_orientation) orelse return 1;
        return if (v.len >= 4) le32(v, 0) else 1;
    }

    /// The uniform type identifier of a data rendition ("public.json").
    pub fn uti(self: Csi) ?[]const u8 {
        const v = self.findTlv(Tlv.uti) orelse return null;
        if (v.len < 8) return null;
        const n = le32(v, 0);
        if (n > v.len - 8) return null;
        var s = v[8..][0..n];
        while (s.len > 0 and s[s.len - 1] == 0) s = s[0 .. s.len - 1];
        return s;
    }

    pub fn internalLink(self: Csi) ?InternalLink {
        const v = self.findTlv(Tlv.internal_link) orelse return null;
        if (v.len < 30 or !eql4(v[0..4], "KLNI")) return null;
        const klen = le32(v, 26);
        if (klen > v.len - 30) return null;
        return .{
            .rect = .{ .x = le32(v, 8), .y = le32(v, 12), .w = le32(v, 16), .h = le32(v, 20) },
            .layout = le16(v, 24),
            .key = v[30..][0..klen],
        };
    }

    pub fn bodyKind(self: Csi) BodyKind {
        if (self.body.len < 4) return .none;
        const m = self.body[0..4];
        if (eql4(m, "MLEC")) return .bitmap;
        if (eql4(m, "DWAR")) return .raw_data;
        if (eql4(m, "RLOC")) return .color;
        if (eql4(m, "SISM")) return .multisize_set;
        if (eql4(m, "ARGG")) return .gradient;
        return .unknown;
    }

    /// The MLEC container of a bitmap rendition. When the data is KCBC
    /// chunks (MLEC flags bit 0), the u32 at 12 counts chunks, not bytes,
    /// and the data runs to the end of the body.
    pub fn bitmapBody(self: Csi) ?BitmapBody {
        if (self.bodyKind() != .bitmap or self.body.len < 16) return null;
        const len = le32(self.body, 12);
        const rest = self.body[16..];
        const chunked = eql4(rest, "KCBC");
        return .{
            .flags = le32(self.body, 4),
            .compression = @enumFromInt(le32(self.body, 8)),
            .data = if (chunked) rest else rest[0..@min(len, rest.len)],
        };
    }

    /// The DWAR container: payload bytes and whether they are LZFSE'd.
    pub fn rawBody(self: Csi) ?RawBody {
        if (self.bodyKind() != .raw_data or self.body.len < 12) return null;
        const len = le32(self.body, 8);
        const avail = self.body.len - 12;
        return .{ .compressed = le32(self.body, 4) & 1 != 0, .data = self.body[12..][0..@min(len, avail)] };
    }

    /// A COLR body: color space id and up to 4 components.
    pub fn color(self: Csi) ?Color {
        if (self.bodyKind() != .color or self.body.len < 16) return null;
        const n = le32(self.body, 12);
        var c: Color = .{ .color_space = le32(self.body, 8) & 0xff, .count = 0, .components = .{ 0, 0, 0, 0 } };
        var i: usize = 0;
        while (i < n and i < 4 and 16 + 8 * (i + 1) <= self.body.len) : (i += 1) {
            c.components[i] = @bitCast(le64(self.body, 16 + 8 * i));
        }
        c.count = @intCast(i);
        return c;
    }

    /// SISM entries: (width, height, index, idiom) per size. Layout read
    /// from the data; the meaning of the two u16s is inferred.
    pub fn multisizeEntry(self: Csi, i: usize) ?MultisizeEntry {
        if (self.bodyKind() != .multisize_set or self.body.len < 12) return null;
        const n = le32(self.body, 8);
        if (i >= n) return null;
        const o = 12 + 12 * i;
        if (o + 12 > self.body.len) return null;
        return .{ .width = le32(self.body, o), .height = le32(self.body, o + 4), .index = le16(self.body, o + 8), .idiom = le16(self.body, o + 10) };
    }
};

pub const BitmapBody = struct {
    flags: u32,
    compression: Compression,
    data: []const u8,
};

pub const RawBody = struct {
    compressed: bool,
    data: []const u8,
};

pub const Color = struct {
    color_space: u32,
    count: u8,
    components: [4]f64,
};

pub const MultisizeEntry = struct { width: u32, height: u32, index: u16, idiom: u16 };

pub const TlvRecord = struct { type: u32, value: []const u8 };

pub const TlvIterator = struct {
    bytes: []const u8,
    pos: usize,

    pub fn next(it: *TlvIterator) ?TlvRecord {
        if (it.bytes.len - it.pos < 8) return null;
        const t = le32(it.bytes, it.pos);
        const n = le32(it.bytes, it.pos + 4);
        if (n > it.bytes.len - it.pos - 8) return null;
        const v = it.bytes[it.pos + 8 ..][0..n];
        it.pos += 8 + n;
        return .{ .type = t, .value = v };
    }
};

pub fn eql4(a: []const u8, comptime b: *const [4]u8) bool {
    return a.len >= 4 and a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

// ── Test builder ───────────────────────────────────────────────────────────

pub fn putLe32(b: []u8, off: usize, v: u32) void {
    b[off] = @truncate(v);
    b[off + 1] = @truncate(v >> 8);
    b[off + 2] = @truncate(v >> 16);
    b[off + 3] = @truncate(v >> 24);
}

pub fn putLe16(b: []u8, off: usize, v: u16) void {
    b[off] = @truncate(v);
    b[off + 1] = @truncate(v >> 8);
}

pub const CsiSpec = struct {
    name: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    scale_x100: u32 = 100,
    pixel_format: u32 = fourcc("ARGB"),
    layout: u16 = Layout.one_part_scale,
    flags: u32 = 0,
    tlv: []const u8 = "",
    body: []const u8 = "",
};

/// Writes a CSI rendition into `out` (tests and tools); returns its bytes.
pub fn buildCsi(out: []u8, spec: CsiSpec) []u8 {
    @memset(out[0..184], 0);
    @memcpy(out[0..4], "ISTC");
    putLe32(out, 4, 1);
    putLe32(out, 8, spec.flags);
    putLe32(out, 12, spec.width);
    putLe32(out, 16, spec.height);
    putLe32(out, 20, spec.scale_x100);
    putLe32(out, 24, spec.pixel_format);
    putLe16(out, 36, spec.layout);
    @memcpy(out[40..][0..spec.name.len], spec.name);
    putLe32(out, 168, @intCast(spec.tlv.len));
    putLe32(out, 172, 1);
    putLe32(out, 180, @intCast(spec.body.len));
    @memcpy(out[184..][0..spec.tlv.len], spec.tlv);
    @memcpy(out[184 + spec.tlv.len ..][0..spec.body.len], spec.body);
    return out[0 .. 184 + spec.tlv.len + spec.body.len];
}

// ── Tests ──────────────────────────────────────────────────────────────────

const std = @import("std");

test "CSI header, TLVs and internal link" {
    // Bytes copied in shape from a WhatsApp internal-reference rendition.
    const slices = "\xe9\x03\x00\x00\x14\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x00" ** 8 ++ "\x18\x00\x00\x00\x18\x00\x00\x00";
    const metrics = "\xeb\x03\x00\x00\x1c\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x02\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x05\x00\x00\x00" ++ "\x18\x00\x00\x00\x18\x00\x00\x00";
    const link = "\xf2\x03\x00\x00\x32\x00\x00\x00" ++ "KLNI" ++ "\x00" ** 4 ++ "\x02\x00\x00\x00\x3e\x00\x00\x00\x18\x00\x00\x00\x18\x00\x00\x00" ++ "\x0c\x00" ++ "\x14\x00\x00\x00" ++
        "\x01\x00\x09\x00\x02\x00\xb5\x00\x08\x00\x1f\x00\x0c\x00\x01\x00\x00\x00\x00\x00";
    const blend = "\xec\x03\x00\x00\x08\x00\x00\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x3f";
    var buf: [512]u8 = undefined;
    const b = buildCsi(&buf, .{
        .name = "ic_send.svg",
        .width = 24,
        .height = 24,
        .pixel_format = fourcc("GA8 "),
        .layout = Layout.internal_reference,
        .flags = 0x114,
        .tlv = slices ++ metrics ++ link ++ blend,
    });
    const c = try Csi.parse(b);
    try std.testing.expectEqualStrings("ic_send.svg", c.name);
    try std.testing.expectEqual(PixelFormat.ga8, c.pixel_format);
    try std.testing.expectEqual(TemplateMode.automatic, c.templateMode());
    try std.testing.expect(c.isVector());
    var r: [4]Rect = undefined;
    try std.testing.expectEqual(@as(usize, 1), c.slices(&r));
    try std.testing.expectEqual(@as(u32, 24), r[0].h);
    const m = c.metrics().?;
    try std.testing.expectEqual(Insets{ .left = 2, .bottom = 3, .right = 4, .top = 5 }, m.insets);
    const l = c.internalLink().?;
    try std.testing.expectEqual(Rect{ .x = 2, .y = 62, .w = 24, .h = 24 }, l.rect);
    try std.testing.expectEqual(@as(u16, 12), l.layout);
    try std.testing.expectEqual(@as(u16, 31), l.keyValue(8));
    try std.testing.expectEqual(@as(u16, 9), l.keyValue(1));
    try std.testing.expectEqual(@as(f32, 0.5), c.opacity());
    try std.testing.expectEqual(BodyKind.none, c.bodyKind());
}

test "body containers" {
    var buf: [512]u8 = undefined;
    const raw = "DWAR\x00\x00\x00\x00\x05\x00\x00\x00<svg>";
    const c = try Csi.parse(buildCsi(&buf, .{ .pixel_format = fourcc("SVG "), .layout = Layout.vector, .body = raw }));
    try std.testing.expectEqualStrings("<svg>", c.rawBody().?.data);
    try std.testing.expect(!c.rawBody().?.compressed);

    const colr = "RLOC\x01\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00" ++ "\x00\x00\x00\x00\x00\x00\xe0\x3f" ++ "\x00\x00\x00\x00\x00\x00\xf0\x3f";
    var buf2: [512]u8 = undefined;
    const c2 = try Csi.parse(buildCsi(&buf2, .{ .pixel_format = 0, .layout = Layout.color, .body = colr }));
    const col = c2.color().?;
    try std.testing.expectEqual(@as(u8, 2), col.count);
    try std.testing.expectEqual(@as(f64, 0.5), col.components[0]);

    try std.testing.expectError(error.NotCsi, Csi.parse("nope"));
}
