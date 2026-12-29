// opentype — a TrueType/OpenType font reader.
// Layer 0: Core. Pure computation: reads the font's bytes in place, no
// allocator, no platform.
//
// cmap (formats 4 and 12), hmtx metrics, glyf outlines (simple and
// composite, quadratic with implied on-curve points), GPOS pair kerning
// (PairPos formats 1 and 2, Extension lookups included), GSUB ligatures
// (LigatureSubst of the ccmp, liga, clig and rlig features, Extension
// lookups included: what joins an emoji sequence into one glyph); colour bitmap
// glyphs (CBLC/CBDT, PNG images: Noto Color Emoji's kind; a font of
// bitmaps alone, with no glyf table, is read too); a face's style
// (OS/2 weight and italic) and family name (name table), and the face of a
// family closest to a wanted style. Galaxy's text, its DirectWrite and GDI
// and its EFI loader draw with it; the outline goes to any path the caller
// has (see `outline`).

const std = @import("std");

pub const Font = struct {
    data: []const u8,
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
    cblc: u32 = 0,
    cbdt: u32 = 0,
    kern_lookups: [16]u32 = [_]u32{0} ** 16,
    kern_lookup_count: u32 = 0,
    gsub: u32 = 0,
    lig_lookups: [16]u32 = [_]u32{0} ** 16,
    lig_lookup_count: u32 = 0,

    pub fn init(data: []const u8) ?Font {
        var f = Font{ .data = data };
        if (data.len < 12) return null;
        const n = f.u16at(4);
        var head: u32 = 0;
        var hhea: u32 = 0;
        var maxp: u32 = 0;
        var cmap: u32 = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const rec = 12 + 16 * i;
            if (rec + 16 > data.len) return null;
            const tag = data[rec..][0..4];
            const off = f.u32at(rec + 8);
            if (std.mem.eql(u8, tag, "head")) head = off;
            if (std.mem.eql(u8, tag, "hhea")) hhea = off;
            if (std.mem.eql(u8, tag, "maxp")) maxp = off;
            if (std.mem.eql(u8, tag, "cmap")) cmap = off;
            if (std.mem.eql(u8, tag, "hmtx")) f.hmtx = off;
            if (std.mem.eql(u8, tag, "loca")) f.loca = off;
            if (std.mem.eql(u8, tag, "glyf")) f.glyf = off;
            if (std.mem.eql(u8, tag, "GPOS")) f.gpos = off;
            if (std.mem.eql(u8, tag, "GSUB")) f.gsub = off;
            if (std.mem.eql(u8, tag, "CBLC")) f.cblc = off;
            if (std.mem.eql(u8, tag, "CBDT")) f.cbdt = off;
        }
        const outlines = f.loca != 0 and f.glyf != 0;
        const bitmaps = f.cblc != 0 and f.cbdt != 0;
        if (!outlines) {
            f.loca = 0;
            f.glyf = 0;
        }
        if (!bitmaps) {
            f.cblc = 0;
            f.cbdt = 0;
        }
        if (head == 0 or hhea == 0 or maxp == 0 or cmap == 0 or f.hmtx == 0 or !(outlines or bitmaps)) return null;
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
            const off = cmap + f.u32at(cmap + 8 + 8 * i);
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
        f.findLigatureLookups();
        return f;
    }

    inline fn u16at(f: *const Font, off: u32) u16 {
        if (off + 2 > f.data.len) return 0;
        return std.mem.readInt(u16, f.data[off..][0..2], .big);
    }
    inline fn i16at(f: *const Font, off: u32) i16 {
        return @bitCast(f.u16at(off));
    }
    inline fn u32at(f: *const Font, off: u32) u32 {
        if (off + 4 > f.data.len) return 0;
        return std.mem.readInt(u32, f.data[off..][0..4], .big);
    }

    pub fn glyphIndex(f: *const Font, cp: u32) u16 {
        if (f.cmap_format == 12) {
            const ngroups = f.u32at(f.cmap_sub + 12);
            var lo: u32 = 0;
            var hi: u32 = ngroups;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = f.cmap_sub + 16 + mid * 12;
                const start = f.u32at(g);
                const end = f.u32at(g + 4);
                if (cp < start) hi = mid else if (cp > end) lo = mid + 1 else return @truncate(f.u32at(g + 8) + (cp - start));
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
            return if (g == 0) 0 else @truncate((g + delta) & 0xffff);
        }
        return 0;
    }

    pub fn advance(f: *const Font, glyph: u16) u16 {
        const idx: u32 = @min(glyph, f.num_hmetrics -| 1);
        return f.u16at(f.hmtx + 4 * idx);
    }

    fn glyphRange(f: *const Font, glyph: u16) ?[2]u32 {
        if (glyph >= f.num_glyphs or f.loca == 0) return null;
        const g: u32 = glyph;
        const a = if (f.loca_long) f.u32at(f.loca + 4 * g) else @as(u32, f.u16at(f.loca + 2 * g)) * 2;
        const b = if (f.loca_long) f.u32at(f.loca + 4 * g + 4) else @as(u32, f.u16at(f.loca + 2 * g + 2)) * 2;
        if (b <= a) return null;
        return .{ f.glyf + a, f.glyf + b };
    }

    /// True when the font has colour bitmap glyphs (CBLC/CBDT).
    pub fn hasBitmaps(f: *const Font) bool {
        return f.cblc != 0;
    }

    /// A colour bitmap glyph: its PNG image, the strike's pixels per em,
    /// and where the image goes, in the strike's pixels: `bearing_x` right
    /// of the glyph origin, `bearing_y` (its top) above the baseline.
    pub const Bitmap = struct {
        png: []const u8,
        ppem: u8,
        width: u8,
        height: u8,
        bearing_x: i8,
        bearing_y: i8,
    };

    /// Glyph `glyph`'s colour bitmap from the strike nearest `ppem` (the
    /// next larger one, else the largest); null when the font has none
    /// for it. Index subtable formats 1 to 5, image formats 17, 18, 19.
    pub fn bitmapGlyph(f: *const Font, glyph: u16, ppem: u32) ?Bitmap {
        if (f.cblc == 0) return null;
        const n = f.u32at(f.cblc + 4);
        var best: ?u32 = null;
        var best_ppem: u32 = 0;
        var i: u32 = 0;
        while (i < n and i < 64) : (i += 1) {
            const rec = f.cblc + 8 + 48 * i;
            const first = f.u16at(rec + 40);
            const last = f.u16at(rec + 42);
            if (glyph < first or glyph > last) continue;
            const p: u32 = f.u8at(rec + 45);
            const better = if (best == null) true else if (best_ppem < ppem) p > best_ppem else (p >= ppem and p < best_ppem);
            if (better) {
                best = rec;
                best_ppem = p;
            }
        }
        const rec = best orelse return null;
        const arr = f.cblc + f.u32at(rec);
        const nsub = f.u32at(rec + 8);
        var k: u32 = 0;
        while (k < nsub) : (k += 1) {
            const e = arr + 8 * k;
            const first = f.u16at(e);
            const last = f.u16at(e + 2);
            if (glyph < first or glyph > last) continue;
            const sub = arr + f.u32at(e + 4);
            const index_format = f.u16at(sub);
            const image_format = f.u16at(sub + 2);
            const image_base = f.cbdt + f.u32at(sub + 4);
            const g: u32 = glyph - first;
            var off: u32 = 0;
            var end: u32 = 0;
            var big: u32 = 0; // (format 2 and 5: the metrics all glyphs share)
            switch (index_format) {
                1 => {
                    off = f.u32at(sub + 8 + 4 * g);
                    end = f.u32at(sub + 8 + 4 * g + 4);
                },
                3 => {
                    off = f.u16at(sub + 8 + 2 * g);
                    end = f.u16at(sub + 8 + 2 * g + 2);
                },
                2 => {
                    const size = f.u32at(sub + 8);
                    off = size * g;
                    end = off + size;
                    big = sub + 12;
                },
                4 => {
                    const count = f.u32at(sub + 8);
                    var j: u32 = 0;
                    while (j < count) : (j += 1) {
                        const pr = sub + 12 + 4 * j;
                        if (f.u16at(pr) == glyph) {
                            off = f.u16at(pr + 2);
                            end = f.u16at(pr + 6);
                            break;
                        }
                    } else return null;
                },
                5 => {
                    const size = f.u32at(sub + 8);
                    const count = f.u32at(sub + 20);
                    var j: u32 = 0;
                    while (j < count) : (j += 1) {
                        if (f.u16at(sub + 24 + 2 * j) == glyph) break;
                    } else return null;
                    off = size * j;
                    end = off + size;
                    big = sub + 12;
                },
                else => return null,
            }
            if (end <= off) return null;
            const at = image_base + off;
            var bm = Bitmap{ .png = &.{}, .ppem = @intCast(best_ppem), .width = 0, .height = 0, .bearing_x = 0, .bearing_y = 0 };
            var data_at: u32 = 0;
            switch (image_format) {
                17 => {
                    bm.height = f.u8at(at);
                    bm.width = f.u8at(at + 1);
                    bm.bearing_x = @bitCast(f.u8at(at + 2));
                    bm.bearing_y = @bitCast(f.u8at(at + 3));
                    data_at = at + 5;
                },
                18 => {
                    bm.height = f.u8at(at);
                    bm.width = f.u8at(at + 1);
                    bm.bearing_x = @bitCast(f.u8at(at + 2));
                    bm.bearing_y = @bitCast(f.u8at(at + 3));
                    data_at = at + 8;
                },
                19 => {
                    if (big == 0) return null;
                    bm.height = f.u8at(big);
                    bm.width = f.u8at(big + 1);
                    bm.bearing_x = @bitCast(f.u8at(big + 2));
                    bm.bearing_y = @bitCast(f.u8at(big + 3));
                    data_at = at;
                },
                else => return null,
            }
            const len = f.u32at(data_at);
            const from: usize = data_at + 4;
            if (from + len > f.data.len) return null;
            bm.png = f.data[from .. from + len];
            return bm;
        }
        return null;
    }

    inline fn u8at(f: *const Font, off: u32) u8 {
        if (off >= f.data.len) return 0;
        return f.data[off];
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
        if (npts > 512) return;
        const inslen = f.u16at(base + 10 + 2 * nc);
        var p: u32 = base + 12 + 2 * nc + inslen;
        var flags: [512]u8 = undefined;
        var xs: [512]i16 = undefined;
        var ys: [512]i16 = undefined;
        var i: u32 = 0;
        while (i < npts) {
            const fl = f.data[p];
            p += 1;
            flags[i] = fl;
            i += 1;
            if (fl & 8 != 0) {
                var rep = f.data[p];
                p += 1;
                while (rep > 0 and i < npts) : (rep -= 1) {
                    flags[i] = fl;
                    i += 1;
                }
            }
        }
        var v: i16 = 0;
        i = 0;
        while (i < npts) : (i += 1) {
            const fl = flags[i];
            if (fl & 2 != 0) {
                const d: i16 = f.data[p];
                p += 1;
                v += if (fl & 16 != 0) d else -d;
            } else if (fl & 16 == 0) {
                v +%= f.i16at(p);
                p += 2;
            }
            xs[i] = v;
        }
        v = 0;
        i = 0;
        while (i < npts) : (i += 1) {
            const fl = flags[i];
            if (fl & 4 != 0) {
                const d: i16 = f.data[p];
                p += 1;
                v += if (fl & 32 != 0) d else -d;
            } else if (fl & 32 == 0) {
                v +%= f.i16at(p);
                p += 2;
            }
            ys[i] = v;
        }
        const saved = path.xform;
        path.xform = xf;
        defer path.xform = saved;
        var start: u32 = 0;
        var c: u32 = 0;
        while (c < nc) : (c += 1) {
            const end: u32 = f.u16at(base + 10 + 2 * c);
            emitContour(path, flags[start .. end + 1], xs[start .. end + 1], ys[start .. end + 1]);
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
                dx = @floatFromInt(@as(i8, @bitCast(f.data[p])));
                dy = @floatFromInt(@as(i8, @bitCast(f.data[p + 1])));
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
            if (!std.mem.eql(u8, f.data[rec..][0..4], "kern")) continue;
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

    /// The GSUB lookups of the features that join glyphs as text is set
    /// (ccmp, liga, clig, rlig), in lookup-list order, as a shaper applies
    /// them (16 at most).
    pub fn findLigatureLookups(f: *Font) void {
        f.lig_lookup_count = 0;
        if (f.gsub == 0) return;
        const features = f.gsub + f.u16at(f.gsub + 6);
        const lookups = f.gsub + f.u16at(f.gsub + 8);
        const nfeat = f.u16at(features);
        var idx: [16]u16 = undefined;
        var n_idx: u32 = 0;
        var i: u32 = 0;
        while (i < nfeat) : (i += 1) {
            const rec = features + 2 + 6 * i;
            if (rec + 6 > f.data.len) return;
            const tag = f.data[rec..][0..4];
            const wanted = std.mem.eql(u8, tag, "ccmp") or std.mem.eql(u8, tag, "liga") or
                std.mem.eql(u8, tag, "clig") or std.mem.eql(u8, tag, "rlig");
            if (!wanted) continue;
            const feat = features + f.u16at(rec + 4);
            const n = f.u16at(feat + 2);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                const li = f.u16at(feat + 4 + 2 * k);
                var dup = false;
                for (idx[0..n_idx]) |x| dup = dup or x == li;
                if (!dup and n_idx < idx.len) {
                    idx[n_idx] = li;
                    n_idx += 1;
                }
            }
        }
        // (lookup-list order)
        std.mem.sort(u16, idx[0..n_idx], {}, std.sort.asc(u16));
        for (idx[0..n_idx]) |li| {
            if (li >= f.u16at(lookups)) continue;
            f.lig_lookups[f.lig_lookup_count] = lookups + f.u16at(lookups + 2 + 2 * @as(u32, li));
            f.lig_lookup_count += 1;
        }
    }

    pub const Ligature = struct {
        /// The glyph that stands for the joined ones.
        glyph: u16,
        /// How many of the glyphs given it takes (2 or more).
        len: u32,
    };

    /// The ligature `glyphs` begins with, if the font has one: the first
    /// lookup that joins them wins, and in it the font's own order of
    /// preference (the first ligature whose components all follow).
    pub fn ligature(f: *const Font, glyphs: []const u16) ?Ligature {
        if (glyphs.len < 2) return null;
        for (f.lig_lookups[0..f.lig_lookup_count]) |lookup| {
            const ltype = f.u16at(lookup);
            const nsub = f.u16at(lookup + 4);
            var s: u32 = 0;
            while (s < nsub) : (s += 1) {
                var sub = lookup + f.u16at(lookup + 6 + 2 * s);
                var t = ltype;
                if (t == 7) { // Extension
                    t = f.u16at(sub + 2);
                    sub = sub + f.u32at(sub + 4);
                }
                if (t != 4 or f.u16at(sub) != 1) continue;
                const ci = f.coverageIndex(sub + f.u16at(sub + 2), glyphs[0]) orelse continue;
                if (ci >= f.u16at(sub + 4)) continue;
                const set = sub + f.u16at(sub + 6 + 2 * ci);
                const nlig = f.u16at(set);
                var j: u32 = 0;
                lig: while (j < nlig) : (j += 1) {
                    const lg = set + f.u16at(set + 2 + 2 * j);
                    const count: u32 = f.u16at(lg + 2);
                    if (count < 2 or count > glyphs.len) continue;
                    var m: u32 = 1;
                    while (m < count) : (m += 1) {
                        if (f.u16at(lg + 4 + 2 * (m - 1)) != glyphs[m]) continue :lig;
                    }
                    return .{ .glyph = f.u16at(lg), .len = count };
                }
            }
        }
        return null;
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
            var ltype = f.u16at(lookup);
            const nsub = f.u16at(lookup + 4);
            var s: u32 = 0;
            while (s < nsub) : (s += 1) {
                var sub = lookup + f.u16at(lookup + 6 + 2 * s);
                if (ltype == 9) { // Extension
                    ltype = f.u16at(sub + 2);
                    sub = sub + f.u32at(sub + 4);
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
                    const rec = sub + 16 + (@as(u32, c1) * n2 + c2) * rec_size;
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
        const os2 = table(f.data, "OS/2") orelse return .{};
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
        return nameOf(f.data, &.{ 16, 1 }, out);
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
    if (data.len < 12) return null;
    const n: usize = std.mem.readInt(u16, data[4..6], .big);
    for (0..n) |i| {
        const rec = 12 + 16 * i;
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
    const t = table(data, "name") orelse return out[0..0];
    if (t.len < 6) return out[0..0];
    const count: usize = std.mem.readInt(u16, t[2..4], .big);
    const storage: usize = std.mem.readInt(u16, t[4..6], .big);
    for (ids) |want| {
        var found: ?[]const u8 = null;
        for (0..count) |i| {
            const r = 6 + 12 * i;
            if (r + 12 > t.len) break;
            const platform = std.mem.readInt(u16, t[r..][0..2], .big);
            const enc = std.mem.readInt(u16, t[r + 2 ..][0..2], .big);
            const lang = std.mem.readInt(u16, t[r + 4 ..][0..2], .big);
            const id = std.mem.readInt(u16, t[r + 6 ..][0..2], .big);
            const len: usize = std.mem.readInt(u16, t[r + 8 ..][0..2], .big);
            const off: usize = std.mem.readInt(u16, t[r + 10 ..][0..2], .big);
            if (platform != 3 or (enc != 1 and enc != 10) or id != want) continue;
            if (storage + off + len > t.len) continue;
            if (found == null or lang == 0x409) found = t[storage + off ..][0..len];
            if (lang == 0x409) break;
        }
        const s = found orelse continue;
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

/// TrueType contour → path, handling off-curve runs (implied midpoints).
fn emitContour(path: anytype, flags: []const u8, xs: []const i16, ys: []const i16) void {
    const n = flags.len;
    if (n == 0) return;
    const onc = struct {
        fn f(fl: u8) bool {
            return fl & 1 != 0;
        }
    }.f;
    // Start at an on-curve point (or the midpoint of two off-curve points).
    var first: usize = 0;
    while (first < n and !onc(flags[first])) first += 1;
    var sx: f32 = undefined;
    var sy: f32 = undefined;
    if (first == n) {
        sx = (@as(f32, @floatFromInt(xs[0])) + @as(f32, @floatFromInt(xs[n - 1]))) / 2;
        sy = (@as(f32, @floatFromInt(ys[0])) + @as(f32, @floatFromInt(ys[n - 1]))) / 2;
        first = 0;
    } else {
        sx = @floatFromInt(xs[first]);
        sy = @floatFromInt(ys[first]);
    }
    path.moveTo(sx, sy);
    var have_ctrl = false;
    var cx: f32 = 0;
    var cy: f32 = 0;
    var k: usize = 1;
    while (k <= n) : (k += 1) {
        const idx = (first + k) % n;
        const px: f32 = @floatFromInt(xs[idx]);
        const py: f32 = @floatFromInt(ys[idx]);
        if (onc(flags[idx])) {
            if (have_ctrl) path.quadTo(cx, cy, px, py) else path.lineTo(px, py);
            have_ctrl = false;
        } else {
            if (have_ctrl) {
                const mx = (cx + px) / 2;
                const my = (cy + py) / 2;
                path.quadTo(cx, cy, mx, my);
            }
            cx = px;
            cy = py;
            have_ctrl = true;
        }
    }
    if (have_ctrl) path.quadTo(cx, cy, sx, sy);
    path.close();
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A font of two glyphs written as its tables are laid out: glyph 1 ('A')
/// a triangle, 600 units wide; weight 700, italic; family "Test Sans",
/// typographic family "Test Family". Its length is returned.
fn testFont(buf: []u8) usize {
    return testFontOf(buf, false);
}
/// The test font; with `bitmaps`, colour bitmaps (CBLC/CBDT: glyph 1 a
/// 16-pixel PNG-tagged image at 109 pixels per em) in place of loca/glyf.
fn testFontOf(buf: []u8, bitmaps: bool) usize {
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
    const tags = if (bitmaps) [_]*const [4]u8{ "head", "hhea", "maxp", "cmap", "hmtx", "CBLC", "CBDT", "OS/2", "name" } else [_]*const [4]u8{ "head", "hhea", "maxp", "cmap", "hmtx", "loca", "glyf", "OS/2", "name" };
    const lens = if (bitmaps) [_]usize{ 54, 36, 6, 44, 8, 80, 25, 78, 30 + 18 + 22 } else [_]usize{ 54, 36, 6, 44, 8, 6, 30, 78, 30 + 18 + 22 };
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
    if (bitmaps) {
        // CBLC: one strike (109 ppem, glyphs 1 to 1), one index subtable
        // (format 1, image format 17) at the start of CBDT's data
        const l = at[5];
        w.u32_(l, 0x0003_0000);
        w.u32_(l + 4, 1);
        w.u32_(l + 8, 56);
        w.u32_(l + 16, 1);
        w.u16_(l + 8 + 40, 1);
        w.u16_(l + 8 + 42, 1);
        buf[l + 8 + 44] = 109;
        buf[l + 8 + 45] = 109;
        buf[l + 8 + 46] = 32;
        w.u16_(l + 56, 1);
        w.u16_(l + 58, 1);
        w.u32_(l + 60, 8);
        w.u16_(l + 64, 1);
        w.u16_(l + 66, 17);
        w.u32_(l + 68, 4);
        w.u32_(l + 72, 0);
        w.u32_(l + 76, 21);
        // CBDT: version, then glyph 1: 16 high, 12 wide, bearings 2 and
        // 14, advance 16, and 12 bytes of image
        const t = at[6];
        w.u32_(t, 0x0003_0000);
        buf[t + 4] = 16;
        buf[t + 5] = 12;
        buf[t + 6] = 2;
        buf[t + 7] = 14;
        buf[t + 8] = 16;
        w.u32_(t + 9, 12);
        @memcpy(buf[t + 13 ..][0..12], "\x89PNG-made-up");
    } else {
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
    }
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

test "colour bitmap glyphs, and a font of bitmaps alone" {
    var buf: [1024]u8 = undefined;
    const f = Font.init(buf[0..testFontOf(&buf, true)]) orelse return error.NotAFont;
    try testing.expect(f.hasBitmaps());
    try testing.expectEqual(@as(u16, 1), f.glyphIndex('A'));
    try testing.expectEqual(@as(u16, 600), f.advance(1));
    try testing.expect(f.glyphBox(1) == null);
    var p = TestPath{};
    f.outline(1, &p, TestXf{}, 0);
    try testing.expectEqual(@as(u32, 0), p.moves);
    const bm = f.bitmapGlyph(1, 20) orelse return error.NoBitmap;
    try testing.expectEqual(@as(u8, 109), bm.ppem);
    try testing.expectEqual(@as(u8, 12), bm.width);
    try testing.expectEqual(@as(u8, 16), bm.height);
    try testing.expectEqual(@as(i8, 2), bm.bearing_x);
    try testing.expectEqual(@as(i8, 14), bm.bearing_y);
    try testing.expectEqualStrings("\x89PNG-made-up", bm.png);
    try testing.expect(f.bitmapGlyph(0, 20) == null);
    // the outline font has none
    var buf2: [1024]u8 = undefined;
    const o = Font.init(buf2[0..testFont(&buf2)]) orelse return error.NotAFont;
    try testing.expect(!o.hasBitmaps());
    try testing.expect(o.bitmapGlyph(1, 20) == null);
}

/// A GSUB table at `base` of `buf`: features dlig (lookup 0) and ccmp
/// (lookup 1). Lookup 0 joins 5+6; lookup 1, through an Extension, joins
/// 5+9+7 (glyph 20), 5+9 (glyph 21) and 8+8 (glyph 22; its coverage is
/// format 2). The table's end.
fn testGsub(buf: []u8, base: usize) usize {
    @memset(buf, 0);
    const W = struct {
        b: []u8,
        o: usize,
        fn h(w: @This(), off: usize, v: u16) void {
            std.mem.writeInt(u16, w.b[w.o + off ..][0..2], v, .big);
        }
        fn w32(w: @This(), off: usize, v: u32) void {
            std.mem.writeInt(u32, w.b[w.o + off ..][0..4], v, .big);
        }
        fn tag(w: @This(), off: usize, t: *const [4]u8) void {
            @memcpy(w.b[w.o + off ..][0..4], t);
        }
    };
    const w = W{ .b = buf, .o = base };
    // header: version 1.0, ScriptList 10 (empty), FeatureList 12, LookupList 40
    w.w32(0, 0x0001_0000);
    w.h(4, 10);
    w.h(6, 12);
    w.h(8, 40);
    // FeatureList (12): dlig at +14 (26), ccmp at +20 (32)
    w.h(12, 2);
    w.tag(14, "dlig");
    w.h(18, 14);
    w.tag(20, "ccmp");
    w.h(24, 20);
    w.h(28, 1); // dlig: lookup 0
    w.h(30, 0);
    w.h(34, 1); // ccmp: lookup 1
    w.h(36, 1);
    // LookupList (40): lookup 0 at 46, lookup 1 at 84
    w.h(40, 2);
    w.h(42, 6);
    w.h(44, 44);
    // lookup 0 (46): type 4, one subtable at 54
    w.h(46, 4);
    w.h(50, 1);
    w.h(52, 8);
    // LigatureSubst (54): coverage at 66 (glyph 5), its one set at 72
    w.h(54, 1);
    w.h(56, 12);
    w.h(58, 1);
    w.h(60, 18);
    w.h(66, 1);
    w.h(68, 1);
    w.h(70, 5);
    w.h(72, 1); // the set: one ligature at 76
    w.h(74, 4);
    w.h(76, 30); // 5+6 -> 30
    w.h(78, 2);
    w.h(80, 6);
    // lookup 1 (84): type 7, one subtable at 92: an Extension to 100
    w.h(84, 7);
    w.h(88, 1);
    w.h(90, 8);
    w.h(92, 1);
    w.h(94, 4);
    w.w32(96, 8);
    // LigatureSubst (100): coverage at +10, sets at +26 (glyph 5), +52 (glyph 8)
    const s = 100;
    w.h(s, 1);
    w.h(s + 2, 10);
    w.h(s + 4, 2);
    w.h(s + 6, 26);
    w.h(s + 8, 52);
    // coverage format 2: 5..5 from index 0, 8..8 from index 1
    w.h(s + 10, 2);
    w.h(s + 12, 2);
    w.h(s + 14, 5);
    w.h(s + 16, 5);
    w.h(s + 18, 0);
    w.h(s + 20, 8);
    w.h(s + 22, 8);
    w.h(s + 24, 1);
    // set for 5 (+26): two ligatures, at +6 and +14 from it
    w.h(s + 26, 2);
    w.h(s + 28, 6);
    w.h(s + 30, 14);
    w.h(s + 32, 20); // 5+9+7 -> 20
    w.h(s + 34, 3);
    w.h(s + 36, 9);
    w.h(s + 38, 7);
    w.h(s + 40, 21); // 5+9 -> 21
    w.h(s + 42, 2);
    w.h(s + 44, 9);
    // set for 8 (+52): one ligature at +4
    w.h(s + 52, 1);
    w.h(s + 54, 4);
    w.h(s + 56, 22); // 8+8 -> 22
    w.h(s + 58, 2);
    w.h(s + 60, 8);
    return base + s + 62;
}

test "GSUB ligatures: the text features' lookups, as the font orders them" {
    var buf: [256]u8 = undefined;
    const n = testGsub(&buf, 16);
    var f = Font{ .data = buf[0..n], .gsub = 16 };
    f.findLigatureLookups();
    try testing.expectEqual(@as(u32, 1), f.lig_lookup_count);
    try testing.expectEqual(Font.Ligature{ .glyph = 20, .len = 3 }, f.ligature(&.{ 5, 9, 7, 1 }).?);
    try testing.expectEqual(Font.Ligature{ .glyph = 21, .len = 2 }, f.ligature(&.{ 5, 9, 1 }).?);
    try testing.expectEqual(Font.Ligature{ .glyph = 21, .len = 2 }, f.ligature(&.{ 5, 9 }).?);
    try testing.expectEqual(Font.Ligature{ .glyph = 22, .len = 2 }, f.ligature(&.{ 8, 8 }).?);
    // dlig's lookup is not applied; nothing starts with 6; one glyph is none
    try testing.expect(f.ligature(&.{ 5, 6 }) == null);
    try testing.expect(f.ligature(&.{ 6, 5 }) == null);
    try testing.expect(f.ligature(&.{5}) == null);
    // without GSUB nothing is joined
    var g = Font{ .data = buf[0..n] };
    g.findLigatureLookups();
    try testing.expect(g.ligature(&.{ 5, 9 }) == null);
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
