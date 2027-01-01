// opentype — a TrueType/OpenType font reader.
// Layer 0: Core. Pure computation: reads the font's bytes in place, no
// allocator, no platform.
//
// cmap (formats 4 and 12), hmtx metrics, glyf outlines (simple and
// composite, quadratic with implied on-curve points), GPOS pair kerning
// (PairPos formats 1 and 2, Extension lookups included); a face's style
// (OS/2 weight and italic) and family name (name table), and the face of a
// family closest to a wanted style. Galaxy's text, its DirectWrite and GDI
// and its EFI loader draw with it; the outline goes to any path the caller
// has (see `outline`).

const std = @import("std");
/// Fonts with cubic outlines, made into what is read here.
pub const cff = @import("cff.sig");

pub const Font = struct {
    data: []const u8,
    /// Where this face begins: 0, but for a collection (.ttc).
    base: u32 = 0,
    units_per_em: u16 = 1000,
    ascender: i16 = 0,
    descender: i16 = 0,
    line_gap: i16 = 0,
    num_glyphs: u16 = 0,
    num_hmetrics: u16 = 0,
    loca_long: bool = false,
    cmap_sub: u32 = 0,
    cmap_format: u16 = 0,
    hmtx: u32 = 0,
    loca: u32 = 0,
    glyf: u32 = 0,
    gpos: u32 = 0,
    kern_lookups: [16]u32 = [_]u32{0} ** 16,
    kern_lookup_count: u32 = 0,

    pub fn init(data: []const u8) ?Font {
        return initAt(data, 0);
    }
    /// Face `index` of a file: a collection (.ttc) has several.
    pub fn initAt(data: []const u8, index: u32) ?Font {
        const base = faceAt(data, index) orelse return null;
        var f = Font{ .data = data, .base = base };
        const n = f.u16at(base + 4);
        var head: u32 = 0;
        var hhea: u32 = 0;
        var maxp: u32 = 0;
        var cmap: u32 = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const rec = base + 12 + 16 * i;
            if (@as(usize, rec) + 16 > data.len) return null;
            const tag = data[rec..][0..4];
            const off = f.u32at(rec + 8);
            if (off > data.len) continue; // (a table outside the file is no table)
            if (std.mem.eql(u8, tag, "head")) head = off;
            if (std.mem.eql(u8, tag, "hhea")) hhea = off;
            if (std.mem.eql(u8, tag, "maxp")) maxp = off;
            if (std.mem.eql(u8, tag, "cmap")) cmap = off;
            if (std.mem.eql(u8, tag, "hmtx")) f.hmtx = off;
            if (std.mem.eql(u8, tag, "loca")) f.loca = off;
            if (std.mem.eql(u8, tag, "glyf")) f.glyf = off;
            if (std.mem.eql(u8, tag, "GPOS")) f.gpos = off;
        }
        if (head == 0 or hhea == 0 or maxp == 0 or cmap == 0 or f.hmtx == 0 or f.loca == 0 or f.glyf == 0) return null;
        f.units_per_em = f.u16at(head + 18);
        f.loca_long = f.i16at(head + 50) != 0;
        f.ascender = f.i16at(hhea + 4);
        f.descender = f.i16at(hhea + 6);
        f.line_gap = f.i16at(hhea + 8);
        f.num_hmetrics = f.u16at(hhea + 34);
        f.num_glyphs = f.u16at(maxp + 4);
        // Prefer a full-repertoire (format 12) subtable, else Unicode BMP (format 4).
        const nsub = f.u16at(cmap + 2);
        var best_score: u32 = 0;
        i = 0;
        while (i < nsub) : (i += 1) {
            const platform = f.u16at(cmap + 4 + 8 * i);
            const encoding = f.u16at(cmap + 6 + 8 * i);
            const off = cmap +| f.u32at(cmap + 8 + 8 * i);
            const format = f.u16at(off);
            const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
            if (!unicode) continue;
            const score: u32 = if (format == 12) 3 else if (format == 4) 2 else 0;
            if (score > best_score) {
                best_score = score;
                f.cmap_sub = off;
                f.cmap_format = format;
            }
        }
        if (best_score == 0) return null;
        f.findKernLookups();
        return f;
    }

    inline fn u8at(f: *const Font, off: u32) u8 {
        return if (off < f.data.len) f.data[off] else 0;
    }
    inline fn u16at(f: *const Font, off: u32) u16 {
        if (@as(usize, off) + 2 > f.data.len) return 0;
        return std.mem.readInt(u16, f.data[off..][0..2], .big);
    }
    inline fn i16at(f: *const Font, off: u32) i16 {
        return @bitCast(f.u16at(off));
    }
    inline fn u32at(f: *const Font, off: u32) u32 {
        if (@as(usize, off) + 4 > f.data.len) return 0;
        return std.mem.readInt(u32, f.data[off..][0..4], .big);
    }

    pub fn glyphIndex(f: *const Font, cp: u32) u16 {
        if (f.cmap_format == 12) {
            // No more groups than the file has room for: a damaged count would lead past u32.
            const room: u32 = @intCast((f.data.len -| f.cmap_sub) / 12);
            const ngroups = @min(f.u32at(f.cmap_sub + 12), room);
            var lo: u32 = 0;
            var hi: u32 = ngroups;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = f.cmap_sub + 16 + mid * 12;
                const start = f.u32at(g);
                const end = f.u32at(g + 4);
                if (cp < start) hi = mid else if (cp > end) lo = mid + 1 else return @truncate(f.u32at(g + 8) +% (cp - start));
            }
            return 0;
        }
        if (cp > 0xffff) return 0;
        const seg_x2 = f.u16at(f.cmap_sub + 6);
        const segs = seg_x2 / 2;
        const ends = f.cmap_sub + 14;
        const starts = ends + seg_x2 + 2;
        const deltas = starts + seg_x2;
        const ranges = deltas + seg_x2;
        var i: u32 = 0;
        while (i < segs) : (i += 1) {
            const end = f.u16at(ends + 2 * i);
            if (cp > end) continue;
            const start = f.u16at(starts + 2 * i);
            if (cp < start) return 0;
            const delta = f.u16at(deltas + 2 * i);
            const range = f.u16at(ranges + 2 * i);
            if (range == 0) return @truncate((cp + delta) & 0xffff);
            const addr = ranges + 2 * i + range + 2 * (cp - start);
            const g = f.u16at(addr);
            return if (g == 0) 0 else g +% delta; // modulo 65536, as the format says
        }
        return 0;
    }

    pub fn advance(f: *const Font, glyph: u16) u16 {
        const idx: u32 = @min(glyph, f.num_hmetrics -| 1);
        return f.u16at(f.hmtx + 4 * idx);
    }

    fn glyphRange(f: *const Font, glyph: u16) ?[2]u32 {
        if (glyph >= f.num_glyphs) return null;
        const g: u32 = glyph;
        const a = if (f.loca_long) f.u32at(f.loca + 4 * g) else @as(u32, f.u16at(f.loca + 2 * g)) * 2;
        const b = if (f.loca_long) f.u32at(f.loca + 4 * g + 4) else @as(u32, f.u16at(f.loca + 2 * g + 2)) * 2;
        if (b <= a) return null;
        return if (@as(usize, f.glyf) + b > f.data.len) null else .{ f.glyf + a, f.glyf + b };
    }

    /// Glyph bounding box in font units (xmin, ymin, xmax, ymax), null if empty.
    pub fn glyphBox(f: *const Font, glyph: u16) ?[4]i16 {
        const r = f.glyphRange(glyph) orelse return null;
        return .{ f.i16at(r[0] + 2), f.i16at(r[0] + 4), f.i16at(r[0] + 6), f.i16at(r[0] + 8) };
    }

    /// Append the glyph outline to `path`. `xf` maps font units to pixels
    /// (y flipped by the caller's transform).
    ///
    /// `path` is a pointer to the caller's path: it has an `xform` field of
    /// `xf`'s type, which the points pass through while the glyph is drawn,
    /// and moveTo, lineTo, quadTo (x, y as f32) and close. `xf`'s type is a
    /// 2x3 matrix (a, b, c, d, tx, ty) whose default value is the identity,
    /// with `mul(m)`: this transform after m.
    pub fn outline(f: *const Font, glyph: u16, path: anytype, xf: anytype, depth: u32) void {
        if (depth > 6) return;
        const r = f.glyphRange(glyph) orelse return;
        const base = r[0];
        const ncont = f.i16at(base);
        if (ncont < 0) return f.composite(base + 10, path, xf, depth);
        const nc: u32 = @intCast(ncont);
        if (nc == 0) return;
        const npts: u32 = @as(u32, f.u16at(base + 10 + 2 * (nc - 1))) + 1;
        const inslen = f.u16at(base + 10 + 2 * nc);
        const flags: u32 = base + 12 + 2 * nc + inslen;
        // The flags say where the x and y coordinates behind them start.
        var p = flags;
        var x_len: u32 = 0;
        var y_len: u32 = 0;
        var i: u32 = 0;
        while (i < npts) {
            if (p >= f.data.len) return;
            const fl = f.u8at(p);
            p += 1;
            var n: u32 = 1;
            if (fl & 8 != 0) {
                n += f.u8at(p);
                p += 1;
            }
            n = @min(n, npts - i);
            i += n;
            x_len += n * coordSize(fl, 2, 16);
            y_len += n * coordSize(fl, 4, 32);
        }
        if (@as(usize, p) + x_len + y_len > f.data.len) return;
        const saved = path.xform;
        path.xform = xf;
        defer path.xform = saved;
        var points = Points{ .f = f, .flag_at = flags, .x_at = p, .y_at = p + x_len };
        var start: u32 = 0;
        var c: u32 = 0;
        while (c < nc) : (c += 1) {
            const end: u32 = f.u16at(base + 10 + 2 * c);
            if (end >= npts or end < start) return;
            emitContour(path, &points, end + 1 - start);
            start = end + 1;
        }
    }

    fn composite(f: *const Font, start: u32, path: anytype, xf: anytype, depth: u32) void {
        var p = start;
        while (true) {
            const fl = f.u16at(p);
            const glyph = f.u16at(p + 2);
            p += 4;
            var dx: f32 = 0;
            var dy: f32 = 0;
            if (fl & 1 != 0) {
                dx = @floatFromInt(f.i16at(p));
                dy = @floatFromInt(f.i16at(p + 2));
                p += 4;
            } else {
                dx = @floatFromInt(@as(i8, @bitCast(f.u8at(p))));
                dy = @floatFromInt(@as(i8, @bitCast(f.u8at(p + 1))));
                p += 2;
            }
            var m = @TypeOf(xf){};
            if (fl & 8 != 0) {
                const s = f2dot14(f.i16at(p));
                m.a = s;
                m.d = s;
                p += 2;
            } else if (fl & 0x40 != 0) {
                m.a = f2dot14(f.i16at(p));
                m.d = f2dot14(f.i16at(p + 2));
                p += 4;
            } else if (fl & 0x80 != 0) {
                m.a = f2dot14(f.i16at(p));
                m.b = f2dot14(f.i16at(p + 2));
                m.c = f2dot14(f.i16at(p + 4));
                m.d = f2dot14(f.i16at(p + 6));
                p += 8;
            }
            if (fl & 2 != 0) { // ARGS_ARE_XY_VALUES
                m.tx = dx;
                m.ty = dy;
            }
            f.outline(glyph, path, xf.mul(m), depth + 1);
            if (fl & 0x20 == 0) break; // MORE_COMPONENTS
        }
    }

    // ── GPOS pair kerning ───────────────────────────────────────────────────

    fn findKernLookups(f: *Font) void {
        if (f.gpos == 0) return;
        const features = f.gpos + f.u16at(f.gpos + 6);
        const lookups = f.gpos + f.u16at(f.gpos + 8);
        const nfeat = f.u16at(features);
        var i: u32 = 0;
        while (i < nfeat) : (i += 1) {
            const rec = features + 2 + 6 * i;
            if (f.u32at(rec) != 0x6b65726e) continue; // kern
            const feat = features + f.u16at(rec + 4);
            const n = f.u16at(feat + 2);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                const li = f.u16at(feat + 4 + 2 * k);
                const lookup = lookups + f.u16at(lookups + 2 + 2 * li);
                var dup = false;
                for (f.kern_lookups[0..f.kern_lookup_count]) |l| dup = dup or l == lookup;
                if (!dup and f.kern_lookup_count < f.kern_lookups.len) {
                    f.kern_lookups[f.kern_lookup_count] = lookup;
                    f.kern_lookup_count += 1;
                }
            }
        }
    }

    fn coverageIndex(f: *const Font, cov: u32, glyph: u16) ?u32 {
        const format = f.u16at(cov);
        const n = f.u16at(cov + 2);
        if (format == 1) {
            var lo: u32 = 0;
            var hi: u32 = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = f.u16at(cov + 4 + 2 * mid);
                if (glyph < g) hi = mid else if (glyph > g) lo = mid + 1 else return mid;
            }
        } else if (format == 2) {
            var lo: u32 = 0;
            var hi: u32 = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const r = cov + 4 + 6 * mid;
                const s = f.u16at(r);
                const e = f.u16at(r + 2);
                if (glyph < s) hi = mid else if (glyph > e) lo = mid + 1 else return @as(u32, f.u16at(r + 4)) + (glyph - s);
            }
        }
        return null;
    }

    fn classOf(f: *const Font, cd: u32, glyph: u16) u16 {
        const format = f.u16at(cd);
        if (format == 1) {
            const first = f.u16at(cd + 2);
            const n = f.u16at(cd + 4);
            if (glyph >= first and glyph < first + n) return f.u16at(cd + 6 + 2 * (glyph - first));
        } else if (format == 2) {
            const n = f.u16at(cd + 2);
            var lo: u32 = 0;
            var hi: u32 = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const r = cd + 4 + 6 * mid;
                const s = f.u16at(r);
                const e = f.u16at(r + 2);
                if (glyph < s) hi = mid else if (glyph > e) lo = mid + 1 else return f.u16at(r + 4);
            }
        }
        return 0;
    }

    fn valueSize(vf: u16) u32 {
        return @as(u32, @popCount(vf & 0xff)) * 2;
    }

    /// X-advance of the first value record (bit 2 = XAdvance), or 0.
    fn xAdvance(f: *const Font, rec: u32, vf: u16) i16 {
        if (vf & 4 == 0) return 0;
        const before: u16 = vf & 3;
        return f.i16at(rec + 2 * @as(u32, @popCount(before)));
    }

    /// Pair kerning in font units (negative tightens).
    pub fn kerning(f: *const Font, left: u16, right: u16) i16 {
        for (f.kern_lookups[0..f.kern_lookup_count]) |lookup| {
            const nsub = f.u16at(lookup + 4);
            var s: u32 = 0;
            while (s < nsub) : (s += 1) {
                // (each subtable of an extension lookup says its own type)
                var ltype = f.u16at(lookup);
                var sub = lookup + f.u16at(lookup + 6 + 2 * s);
                if (ltype == 9) { // Extension
                    ltype = f.u16at(sub + 2);
                    sub = sub +| f.u32at(sub + 4);
                    if (sub >= f.data.len) continue;
                }
                if (ltype != 2) continue;
                const format = f.u16at(sub);
                const cov = sub + f.u16at(sub + 2);
                const vf1 = f.u16at(sub + 4);
                const vf2 = f.u16at(sub + 6);
                const ci = f.coverageIndex(cov, left) orelse continue;
                if (format == 1) {
                    const set = sub + f.u16at(sub + 10 + 2 * ci);
                    const count = f.u16at(set);
                    const rec_size = 2 + valueSize(vf1) + valueSize(vf2);
                    var lo: u32 = 0;
                    var hi: u32 = count;
                    while (lo < hi) {
                        const mid = (lo + hi) / 2;
                        const rec = set + 2 + mid * rec_size;
                        const g = f.u16at(rec);
                        if (right < g) hi = mid else if (right > g) lo = mid + 1 else return f.xAdvance(rec + 2, vf1);
                    }
                } else if (format == 2) {
                    const cd1 = sub + f.u16at(sub + 8);
                    const cd2 = sub + f.u16at(sub + 10);
                    const n2 = f.u16at(sub + 14);
                    const c1 = f.classOf(cd1, left);
                    const c2 = f.classOf(cd2, right);
                    const rec_size = valueSize(vf1) + valueSize(vf2);
                    const rec = sub +| 16 +| (@as(u32, c1) * n2 + c2) *| rec_size;
                    if (rec >= f.data.len) continue;
                    const v = f.xAdvance(rec, vf1);
                    if (v != 0) return v;
                }
            }
        }
        return 0;
    }

    // ── Style and names ─────────────────────────────────────────────────────

    /// The face's style: OS/2 usWeightClass (1-1000, else 400) and whether
    /// fsSelection marks it italic or oblique.
    pub fn style(f: *const Font) Style {
        const os2 = f.part("OS/2") orelse return .{};
        var st = Style{};
        if (os2.len >= 6) {
            const w = std.mem.readInt(u16, os2[4..6], .big);
            if (w >= 1 and w <= 1000) st.weight = w;
        }
        if (os2.len >= 64) st.italic = std.mem.readInt(u16, os2[62..64], .big) & 0x201 != 0;
        return st;
    }

    /// The face's family name into `out`: the typographic family (name 16),
    /// else the family (name 1), from Windows' Unicode records, US English
    /// first; letters past ASCII become '?'. Empty when the font has none.
    pub fn familyName(f: *const Font, out: []u8) []const u8 {
        return nameIn(f.part("name") orelse return out[0..0], &.{ 16, 1 }, out);
    }
    /// One of its tables.
    pub fn part(f: *const Font, tag: *const [4]u8) ?[]const u8 {
        return tableFrom(f.data, f.base, tag);
    }
};

/// A face's style, as a family's faces are told apart.
pub const Style = struct {
    weight: u16 = 400,
    italic: bool = false,
};

/// The index of the style in `faces` closest to `want`: the nearest
/// weight, an italic mismatch counting as 400 apart; the first of equals.
/// 0 when `faces` is empty.
pub fn closest(faces: []const Style, want: Style) usize {
    var best: usize = 0;
    var best_d: u32 = std.math.maxInt(u32);
    for (faces, 0..) |st, i| {
        var d: u32 = @intCast(@abs(@as(i32, st.weight) - @as(i32, want.weight)));
        if (st.italic != want.italic) d += 400;
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// A table of a font file by its tag, in place; null when it has none or
/// the directory points outside the file.
pub fn table(data: []const u8, tag: *const [4]u8) ?[]const u8 {
    return tableFrom(data, 0, tag);
}
/// How many faces a file has.
pub fn faceCount(data: []const u8) u32 {
    if (data.len < 16 or !std.mem.eql(u8, data[0..4], "ttcf")) return 1;
    return @intCast(@min(std.mem.readInt(u32, data[8..12], .big), (data.len - 12) / 4));
}
fn faceAt(data: []const u8, index: u32) ?u32 {
    if (data.len < 12) return null;
    if (!std.mem.eql(u8, data[0..4], "ttcf")) return if (index == 0) 0 else null;
    if (index >= faceCount(data)) return null;
    const at = std.mem.readInt(u32, data[12 + 4 * @as(usize, index) ..][0..4], .big);
    return if (@as(usize, at) + 12 > data.len) null else at;
}
fn tableFrom(data: []const u8, base: usize, tag: *const [4]u8) ?[]const u8 {
    if (data.len < base + 12) return null;
    const n: usize = std.mem.readInt(u16, data[base + 4 ..][0..2], .big);
    for (0..n) |i| {
        const rec = base + 12 + 16 * i;
        if (rec + 16 > data.len) return null;
        if (!std.mem.eql(u8, data[rec..][0..4], tag)) continue;
        const off: usize = std.mem.readInt(u32, data[rec + 8 ..][0..4], .big);
        const len: usize = std.mem.readInt(u32, data[rec + 12 ..][0..4], .big);
        if (off > data.len or data.len - off < len) return null;
        return data[off..][0..len];
    }
    return null;
}

/// The first of `ids` the name table has (Windows Unicode BMP or full
/// repertoire, US English preferred), as ASCII into `out`.
pub fn nameOf(data: []const u8, ids: []const u16, out: []u8) []const u8 {
    return nameIn(table(data, "name") orelse return out[0..0], ids, out);
}
fn nameIn(t: []const u8, ids: []const u16, out: []u8) []const u8 {
    if (t.len < 6) return out[0..0];
    const count: usize = std.mem.readInt(u16, t[2..4], .big);
    const storage: usize = std.mem.readInt(u16, t[4..6], .big);
    for (ids) |want| {
        var found: ?[]const u8 = null;
        // Apple's own fonts may have only names in the letters of old Macs.
        var old: ?[]const u8 = null;
        for (0..count) |i| {
            const r = 6 + 12 * i;
            if (r + 12 > t.len) break;
            const platform = std.mem.readInt(u16, t[r..][0..2], .big);
            const enc = std.mem.readInt(u16, t[r + 2 ..][0..2], .big);
            const lang = std.mem.readInt(u16, t[r + 4 ..][0..2], .big);
            const id = std.mem.readInt(u16, t[r + 6 ..][0..2], .big);
            const len: usize = std.mem.readInt(u16, t[r + 8 ..][0..2], .big);
            const off: usize = std.mem.readInt(u16, t[r + 10 ..][0..2], .big);
            if (platform == 1 and enc == 0 and lang == 0 and id == want and storage + off + len <= t.len) old = t[storage + off ..][0..len];
            if (platform != 3 or (enc != 1 and enc != 10) or id != want) continue;
            if (storage + off + len > t.len) continue;
            if (found == null or lang == 0x409) found = t[storage + off ..][0..len];
            if (lang == 0x409) break;
        }
        const s = found orelse {
            const plain = old orelse continue;
            for (out[0..@min(out.len, plain.len)], plain[0..@min(out.len, plain.len)]) |*c, x| c.* = if (x >= 0x20 and x < 0x7f) x else '?';
            return out[0..@min(out.len, plain.len)];
        };
        var n: usize = 0;
        var k: usize = 0;
        while (k + 1 < s.len and n < out.len) : (k += 2) {
            const c = std.mem.readInt(u16, s[k..][0..2], .big);
            out[n] = if (c >= 0x20 and c < 0x7F) @intCast(c) else '?';
            n += 1;
        }
        return out[0..n];
    }
    return out[0..0];
}

fn f2dot14(v: i16) f32 {
    return @as(f32, @floatFromInt(v)) / 16384.0;
}

/// Bytes a coordinate takes: `short` is the flag of a one-byte step, `same`
/// that of an unchanged one.
fn coordSize(fl: u8, short: u8, same: u8) u32 {
    return if (fl & short != 0) 1 else if (fl & same != 0) 0 else 2;
}

/// Reads a simple glyph's points one after another. A copy reads on from the
/// same point, so a glyph of any size needs no buffer.
const Points = struct {
    f: *const Font,
    flag_at: u32,
    x_at: u32,
    y_at: u32,
    flag: u8 = 0,
    repeat: u8 = 0,
    x: i16 = 0,
    y: i16 = 0,

    const Point = struct { on: bool, x: f32, y: f32 };

    fn next(p: *Points) Point {
        if (p.repeat > 0) p.repeat -= 1 else {
            p.flag = p.f.u8at(p.flag_at);
            p.flag_at += 1;
            if (p.flag & 8 != 0) {
                p.repeat = p.f.u8at(p.flag_at);
                p.flag_at += 1;
            }
        }
        p.x +%= p.step(&p.x_at, 2, 16);
        p.y +%= p.step(&p.y_at, 4, 32);
        return .{ .on = p.flag & 1 != 0, .x = @floatFromInt(p.x), .y = @floatFromInt(p.y) };
    }

    fn step(p: *const Points, at: *u32, short: u8, same: u8) i16 {
        const from = at.*;
        const size = coordSize(p.flag, short, same);
        at.* += size;
        if (size == 0) return 0;
        if (size == 2) return p.f.i16at(from);
        const d: i16 = p.f.u8at(from);
        return if (p.flag & same != 0) d else -d;
    }
};

/// The next `n` points as a contour → path, handling off-curve runs (implied
/// midpoints). `points` stands behind them afterwards.
fn emitContour(path: anytype, points: *Points, n: u32) void {
    // Start at an on-curve point, or else between the last and the first of
    // the off-curve points.
    const begin = points.*;
    var first: u32 = 0;
    var s: Points.Point = undefined;
    var f0: Points.Point = undefined;
    var found = false;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        s = points.next();
        if (i == 0) f0 = s;
        if (s.on) {
            found = true;
            first = i + 1;
            break;
        }
    }
    if (!found) {
        // (s is the last point; go round from the first one)
        s = .{ .on = true, .x = (f0.x + s.x) / 2, .y = (f0.y + s.y) / 2 };
        first = n;
    }
    path.moveTo(s.x, s.y);
    var ctrl: ?Points.Point = null;
    // To the end of the contour, then from its beginning to the start.
    i = first;
    while (i < n) : (i += 1) curveTo(path, &ctrl, points.next());
    var again = begin;
    i = 0;
    while (i < first) : (i += 1) curveTo(path, &ctrl, again.next());
    if (ctrl) |c| path.quadTo(c.x, c.y, s.x, s.y);
    path.close();
}

fn curveTo(path: anytype, ctrl: *?Points.Point, p: Points.Point) void {
    if (p.on) {
        if (ctrl.*) |c| path.quadTo(c.x, c.y, p.x, p.y) else path.lineTo(p.x, p.y);
        ctrl.* = null;
        return;
    }
    if (ctrl.*) |c| path.quadTo(c.x, c.y, (c.x + p.x) / 2, (c.y + p.y) / 2);
    ctrl.* = p;
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A font of two glyphs written as its tables are laid out: glyph 1 ('A')
/// a triangle, 600 units wide; weight 700, italic; family "Test Sans",
/// typographic family "Test Family". Its length is returned.
fn testFont(buf: []u8) usize {
    @memset(buf, 0);
    const W = struct {
        b: []u8,
        fn u16_(w: @This(), off: usize, v: u16) void {
            std.mem.writeInt(u16, w.b[off..][0..2], v, .big);
        }
        fn i16_(w: @This(), off: usize, v: i16) void {
            std.mem.writeInt(i16, w.b[off..][0..2], v, .big);
        }
        fn u32_(w: @This(), off: usize, v: u32) void {
            std.mem.writeInt(u32, w.b[off..][0..4], v, .big);
        }
        fn name(w: @This(), off: usize, text: []const u8) void {
            for (text, 0..) |c, i| w.u16_(off + 2 * i, c);
        }
    };
    const w = W{ .b = buf };
    const tags = [_]*const [4]u8{ "head", "hhea", "maxp", "cmap", "hmtx", "loca", "glyf", "OS/2", "name" };
    const lens = [_]usize{ 54, 36, 6, 44, 8, 6, 30, 78, 30 + 18 + 22 };
    w.u32_(0, 0x0001_0000);
    w.u16_(4, tags.len);
    var off: usize = 12 + 16 * tags.len;
    var at: [tags.len]usize = undefined;
    for (tags, lens, 0..) |tag, len, i| {
        @memcpy(buf[12 + 16 * i ..][0..4], tag);
        w.u32_(12 + 16 * i + 8, @intCast(off));
        w.u32_(12 + 16 * i + 12, @intCast(len));
        at[i] = off;
        off += (len + 3) & ~@as(usize, 3);
    }
    // head: 1000 units to the em, short loca
    w.u16_(at[0] + 18, 1000);
    // hhea: ascender, descender, two horizontal metrics
    w.i16_(at[1] + 4, 800);
    w.i16_(at[1] + 6, -200);
    w.u16_(at[1] + 34, 2);
    // maxp: two glyphs
    w.u32_(at[2], 0x0000_5000);
    w.u16_(at[2] + 4, 2);
    // cmap: Windows Unicode BMP, format 4: 'A' -> 1, then the 0xFFFF end
    const c = at[3];
    w.u16_(c + 2, 1);
    w.u16_(c + 4, 3);
    w.u16_(c + 6, 1);
    w.u32_(c + 8, 12);
    const sub = c + 12;
    w.u16_(sub, 4);
    w.u16_(sub + 2, 32);
    w.u16_(sub + 6, 4);
    w.u16_(sub + 14, 'A');
    w.u16_(sub + 16, 0xFFFF);
    w.u16_(sub + 20, 'A');
    w.u16_(sub + 22, 0xFFFF);
    w.u16_(sub + 24, @bitCast(@as(i16, 1 - 'A')));
    w.u16_(sub + 26, 1);
    // hmtx: 500 and 600 wide
    w.u16_(at[4], 500);
    w.u16_(at[4] + 4, 600);
    w.i16_(at[4] + 6, 50);
    // loca (halved offsets): glyph 0 empty, glyph 1 the triangle
    w.u16_(at[5] + 4, 15);
    // glyf: one contour of three on-curve points (0,0) (500,0) (250,700)
    const g = at[6];
    w.i16_(g, 1);
    w.i16_(g + 6, 500);
    w.i16_(g + 8, 700);
    w.u16_(g + 10, 2);
    buf[g + 14] = 1;
    buf[g + 15] = 1;
    buf[g + 16] = 1;
    w.i16_(g + 17, 0);
    w.i16_(g + 19, 500);
    w.i16_(g + 21, -250);
    w.i16_(g + 23, 0);
    w.i16_(g + 25, 0);
    w.i16_(g + 27, 700);
    // OS/2: weight 700, italic
    w.u16_(at[7] + 4, 700);
    w.u16_(at[7] + 62, 1);
    // name: family (1) and typographic family (16), US English
    const n = at[8];
    w.u16_(n + 2, 2);
    w.u16_(n + 4, 30);
    for ([_][3]u16{ .{ 1, 18, 0 }, .{ 16, 22, 18 } }, 0..) |r, i| {
        const rec = n + 6 + 12 * i;
        w.u16_(rec, 3);
        w.u16_(rec + 2, 1);
        w.u16_(rec + 4, 0x409);
        w.u16_(rec + 6, r[0]);
        w.u16_(rec + 8, r[1]);
        w.u16_(rec + 10, r[2]);
    }
    w.name(n + 30, "Test Sans");
    w.name(n + 48, "Test Family");
    return off;
}

/// A 2x3 matrix as a caller's path keeps it (the identity by default).
const TestXf = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    tx: f32 = 0,
    ty: f32 = 0,
    fn mul(x: TestXf, m: TestXf) TestXf {
        return .{
            .a = x.a * m.a + x.c * m.b,
            .b = x.b * m.a + x.d * m.b,
            .c = x.a * m.c + x.c * m.d,
            .d = x.b * m.c + x.d * m.d,
            .tx = x.a * m.tx + x.c * m.ty + x.tx,
            .ty = x.b * m.tx + x.d * m.ty + x.ty,
        };
    }
};
/// A path that counts what it is given and keeps the last point.
const TestPath = struct {
    xform: TestXf = .{},
    moves: u32 = 0,
    lines: u32 = 0,
    quads: u32 = 0,
    closes: u32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    fn at(p: *TestPath, x: f32, y: f32) void {
        p.x = p.xform.a * x + p.xform.c * y + p.xform.tx;
        p.y = p.xform.b * x + p.xform.d * y + p.xform.ty;
    }
    fn moveTo(p: *TestPath, x: f32, y: f32) void {
        p.moves += 1;
        p.at(x, y);
    }
    fn lineTo(p: *TestPath, x: f32, y: f32) void {
        p.lines += 1;
        p.at(x, y);
    }
    fn quadTo(p: *TestPath, _: f32, _: f32, x: f32, y: f32) void {
        p.quads += 1;
        p.at(x, y);
    }
    fn close(p: *TestPath) void {
        p.closes += 1;
    }
};

test "a font's glyphs, metrics and outline" {
    var buf: [1024]u8 = undefined;
    const f = Font.init(buf[0..testFont(&buf)]) orelse return error.NotAFont;
    try testing.expectEqual(@as(u16, 1000), f.units_per_em);
    try testing.expectEqual(@as(i16, 800), f.ascender);
    try testing.expectEqual(@as(u16, 1), f.glyphIndex('A'));
    try testing.expectEqual(@as(u16, 0), f.glyphIndex('B'));
    try testing.expectEqual(@as(u16, 600), f.advance(1));
    try testing.expectEqual([4]i16{ 0, 0, 500, 700 }, f.glyphBox(1).?);
    try testing.expect(f.glyphBox(0) == null);
    var path = TestPath{};
    f.outline(1, &path, TestXf{ .a = 0.01, .d = -0.01, .ty = 8 }, 0);
    // (0,0) -> (500,0) -> (250,700) -> back to (0,0), scaled and flipped
    try testing.expectEqual(@as(u32, 1), path.moves);
    try testing.expectEqual(@as(u32, 3), path.lines);
    try testing.expectEqual(@as(u32, 0), path.quads);
    try testing.expectEqual(@as(u32, 1), path.closes);
    try testing.expectApproxEqAbs(@as(f32, 0), path.x, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 8), path.y, 1e-4);
    // the caller's transform is the path's again afterwards
    try testing.expectEqual(@as(f32, 1), path.xform.a);
}

test "a collection: two faces in one file" {
    var one: [1024]u8 = undefined;
    const n = testFont(&one);
    // The list, then the face's own table of tables moved to 20; the tables
    // are found from the start of the file, so each place moves with them.
    var all: [1100]u8 = @splat(0);
    all[0..4].* = "ttcf".*;
    std.mem.writeInt(u32, all[8..12], 2, .big);
    std.mem.writeInt(u32, all[12..16], 20, .big);
    std.mem.writeInt(u32, all[16..20], 20, .big);
    @memcpy(all[20..][0..n], one[0..n]);
    for (0..std.mem.readInt(u16, one[4..6], .big)) |i| {
        const at = all[20 + 12 + 16 * i + 8 ..][0..4];
        std.mem.writeInt(u32, at, std.mem.readInt(u32, at, .big) + 20, .big);
    }
    const data = all[0 .. n + 20];
    try testing.expectEqual(@as(u32, 2), faceCount(data));
    const f = Font.initAt(data, 1) orelse return error.NotAFont;
    const alone = Font.init(one[0..n]).?;
    try testing.expectEqual(alone.glyphIndex('A'), f.glyphIndex('A'));
    try testing.expectEqual(alone.glyphBox(1), f.glyphBox(1));
    try testing.expectEqual(alone.style(), f.style());
    try testing.expect(Font.initAt(data, 2) == null and Font.initAt(one[0..n], 1) == null);
    var a: [40]u8 = undefined;
    var b: [40]u8 = undefined;
    try testing.expectEqualStrings(alone.familyName(&a), f.familyName(&b));
}

test "a face's style and family name" {
    var buf: [1024]u8 = undefined;
    const f = Font.init(buf[0..testFont(&buf)]) orelse return error.NotAFont;
    try testing.expectEqual(Style{ .weight = 700, .italic = true }, f.style());
    var name: [64]u8 = undefined;
    try testing.expectEqualStrings("Test Family", f.familyName(&name));
    try testing.expectEqualStrings("Test Sans", nameOf(f.data, &.{1}, &name));
    try testing.expectEqualStrings("", nameOf(f.data, &.{4}, &name));
    try testing.expect(table(f.data, "GSUB") == null);
    try testing.expectEqual(@as(usize, 78), table(f.data, "OS/2").?.len);
    // a font without OS/2 and name: regular, no name
    try testing.expectEqual(Style{}, (Font{ .data = buf[0..12] }).style());
}

test "the face closest to a wanted style" {
    const faces = [_]Style{ .{ .weight = 400 }, .{ .weight = 600 }, .{ .weight = 700 }, .{ .weight = 400, .italic = true } };
    try testing.expectEqual(@as(usize, 0), closest(&faces, .{}));
    try testing.expectEqual(@as(usize, 2), closest(&faces, .{ .weight = 800 }));
    try testing.expectEqual(@as(usize, 1), closest(&faces, .{ .weight = 600 }));
    try testing.expectEqual(@as(usize, 3), closest(&faces, .{ .weight = 500, .italic = true }));
    try testing.expectEqual(@as(usize, 0), closest(&.{}, .{}));
}

test "a truncated or foreign file is no font" {
    var buf: [1024]u8 = undefined;
    const n = testFont(&buf);
    try testing.expect(Font.init(buf[0..11]) == null);
    try testing.expect(Font.init("not a font at all, really") == null);
    // a directory pointing past the end
    try testing.expect(table(buf[0 .. n / 2], "name") == null);
}

/// Writes big-endian numbers one after another.
const TestBytes = struct {
    buf: []u8,
    n: usize = 0,
    fn u8_(w: *TestBytes, v: u8) void {
        w.buf[w.n] = v;
        w.n += 1;
    }
    fn u16_(w: *TestBytes, vs: []const u16) void {
        for (vs) |v| {
            std.mem.writeInt(u16, w.buf[w.n..][0..2], v, .big);
            w.n += 2;
        }
    }
    fn u32_(w: *TestBytes, v: u32) void {
        std.mem.writeInt(u32, w.buf[w.n..][0..4], v, .big);
        w.n += 4;
    }
};

test "kerning in every subtable of an extension lookup" {
    var buf: [256]u8 = @splat(0);
    var w = TestBytes{ .buf = &buf };
    // GPOS lookup of type 9 at byte 8, three subtables, each a pointer to a
    // PairPos of one pair: (1, 2) by -10, (3, 4) by -20, (5, 6) by -30.
    w.n = 8;
    w.u16_(&.{ 9, 0, 3, 12, 20, 28 });
    for (0..3) |i| {
        w.u16_(&.{ 1, 2 });
        w.u32_(@intCast(24 + 28 * i - 8 * i));
    }
    for ([_][3]u16{ .{ 1, 2, 10 }, .{ 3, 4, 20 }, .{ 5, 6, 30 } }) |p| {
        // PairPos 1: coverage at 18, one set at 12; the pair, its value
        w.u16_(&.{ 1, 18, 4, 0, 1, 12, 1, p[1], 0 -% p[2], 1, 1, p[0], 0, 0 });
    }
    var f = Font{ .data = &buf };
    f.kern_lookups[0] = 8;
    f.kern_lookup_count = 1;
    try testing.expectEqual(@as(i16, -10), f.kerning(1, 2));
    try testing.expectEqual(@as(i16, -20), f.kerning(3, 4));
    try testing.expectEqual(@as(i16, -30), f.kerning(5, 6));
    try testing.expectEqual(@as(i16, 0), f.kerning(1, 4));
}

/// A font whose glyph 0 is what the caller writes after `at` bytes.
fn testGlyph(buf: []const u8, len: usize) Font {
    // (long loca at 0: the glyph starts at byte 8)
    return .{ .data = buf[0..len], .loca_long = true, .num_glyphs = 1, .loca = 0, .glyf = 8 };
}

test "a glyph of more than 512 points" {
    const points = 1400;
    var buf: [8192]u8 = @splat(0);
    var w = TestBytes{ .buf = &buf, .n = 8 };
    // Two contours of 700 points each on a line, x + 1 each time, y once 5.
    w.u16_(&.{ 2, 0, 0, 0, 0, points / 2 - 1, points - 1, 0 });
    // on the curve, x a positive byte, y unchanged; repeated
    var left: usize = points;
    while (left > 0) {
        const n = @min(left, 256);
        w.u8_(1 | 2 | 16 | 32 | 8);
        w.u8_(@intCast(n - 1));
        left -= n;
    }
    for (0..points) |_| w.u8_(1);
    std.mem.writeInt(u32, buf[4..8], @intCast(w.n - 8), .big);
    var path = TestPath{};
    testGlyph(&buf, w.n).outline(0, &path, TestXf{}, 0);
    try testing.expectEqual(@as(u32, 2), path.moves);
    try testing.expectEqual(@as(u32, points), path.lines);
    try testing.expectEqual(@as(u32, 2), path.closes);
    // back at the second contour's first point
    try testing.expectEqual(@as(f32, points / 2 + 1), path.x);
}

test "a contour of off-curve points only starts between its last and first" {
    var buf: [128]u8 = @splat(0);
    var w = TestBytes{ .buf = &buf, .n = 8 };
    // A square of control points: a round shape through the middle of each
    // side. (0,0) (100,0) (100,100) (0,100)
    w.u16_(&.{ 1, 0, 0, 0, 0, 3, 0 });
    for (0..4) |_| w.u8_(0);
    w.u16_(&.{ 0, 100, 0, 0 -% @as(u16, 100) });
    w.u16_(&.{ 0, 0, 100, 0 });
    std.mem.writeInt(u32, buf[4..8], @intCast(w.n - 8), .big);
    const Trace = struct {
        xform: TestXf = .{},
        at: [8][4]f32 = undefined,
        n: usize = 0,
        fn add(p: *@This(), v: [4]f32) void {
            p.at[p.n] = v;
            p.n += 1;
        }
        fn moveTo(p: *@This(), x: f32, y: f32) void {
            p.add(.{ -1, -1, x, y });
        }
        fn lineTo(p: *@This(), x: f32, y: f32) void {
            p.add(.{ -2, -2, x, y });
        }
        fn quadTo(p: *@This(), cx: f32, cy: f32, x: f32, y: f32) void {
            p.add(.{ cx, cy, x, y });
        }
        fn close(_: *@This()) void {}
    };
    var path = Trace{};
    testGlyph(&buf, w.n).outline(0, &path, TestXf{}, 0);
    try testing.expectEqualSlices([4]f32, &.{
        .{ -1, -1, 0, 50 },
        .{ 0, 0, 50, 0 },
        .{ 100, 0, 100, 50 },
        .{ 100, 100, 50, 100 },
        .{ 0, 100, 0, 50 },
    }, path.at[0..path.n]);
}

test {
    _ = cff;
}
