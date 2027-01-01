//! One font face for the kit's text, on top of zpm's OpenType reader
//! (src/font/opentype.sig: character map, metrics). Added here, because
//! interface text needs it: faces inside a TrueType collection (.ttc),
//! outlines of any number of points, glyph substitution (GSUB types 1, 2, 4,
//! 5, 6 and 7: ligatures, emoji sequences, joined Arabic), pair kerning and
//! mark placement (GPOS types 2, 4, 5, 6 and 9) and layered colour glyphs
//! (COLR version 0 with CPAL). Reads the font's bytes in place; every offset
//! is checked, so a damaged font gives missing glyphs, not a crash.
//!
//! Not here: CFF outlines (a font without `glyf` does not open; `cff.convert`
//! makes one that does), COLR
//! version 1 gradients (Segoe UI Emoji also carries flat version 0 layers),
//! variable font instances other than the default, GPOS type 8, and the
//! syllable reordering of the Indic scripts.

const std = @import("std");
const ttf = @import("opentype");
pub const cff = ttf.cff;
const raster = @import("raster.sig");

pub const MAX_POINTS = 4096;
/// The longest glyph run one `Run` shapes at once.
pub const MAX_RUN = 512;

/// A glyph while a run is shaped.
pub const Info = struct {
    glyph: u16,
    /// Which character of the run it came from (the first, for a ligature).
    cluster: u16,
    /// Which of the masked features apply to it (`Mask`).
    mask: u8 = 0,
};

/// The Arabic forms: a glyph takes at most one.
pub const Mask = struct {
    pub const isol: u8 = 1;
    pub const fina: u8 = 2;
    pub const medi: u8 = 4;
    pub const init: u8 = 8;
};

pub const Run = struct {
    items: [MAX_RUN]Info = undefined,
    n: usize = 0,

    pub fn add(r: *Run, info: Info) bool {
        if (r.n == MAX_RUN) return false;
        r.items[r.n] = info;
        r.n += 1;
        return true;
    }

    fn remove(r: *Run, i: usize) void {
        for (i..r.n - 1) |k| r.items[k] = r.items[k + 1];
        r.n -= 1;
    }

    fn insert(r: *Run, i: usize, info: Info) bool {
        if (r.n == MAX_RUN) return false;
        var k = r.n;
        while (k > i) : (k -= 1) r.items[k] = r.items[k - 1];
        r.items[i] = info;
        r.n += 1;
        return true;
    }
};

/// (fonts for code have one for almost every ligature)
const MAX_LOOKUPS = 160;
const Lookups = struct {
    at: [MAX_LOOKUPS]u32 = undefined,
    n: usize = 0,

    fn slice(l: *const Lookups) []const u32 {
        return l.at[0..l.n];
    }
};

pub const Layer = struct {
    glyph: u16,
    /// Straight RGBA; null: the text's own colour.
    color: ?[4]u8,
};

pub const Face = struct {
    font: ttf.Font,
    gsub: u32 = 0,
    gpos: u32 = 0,
    glyph_classes: u32 = 0,
    colr: u32 = 0,
    cpal: u32 = 0,
    ccmp: Lookups = .{},
    isol: Lookups = .{},
    fina: Lookups = .{},
    medi: Lookups = .{},
    init_: Lookups = .{},
    rlig: Lookups = .{},
    liga: Lookups = .{},
    calt: Lookups = .{},
    kern: Lookups = .{},
    mark: Lookups = .{},
    mkmk: Lookups = .{},
    dist: Lookups = .{},

    /// Open face `index` of a font file (0 unless it is a collection); null
    /// when it is not a TrueType-outline font.
    pub fn open(data: []const u8, index: u32) ?Face {
        var base: u32 = 0;
        if (data.len >= 16 and std.mem.eql(u8, data[0..4], "ttcf")) {
            if (index >= rd32(data, 8)) return null;
            base = rd32(data, 12 + 4 * index);
        } else if (index != 0) return null;
        if (data.len < 12 or base > data.len - 12) return null;
        var f = Face{ .font = .{ .data = data, .base = base } };
        const t = &f.font;
        var head: u32 = 0;
        var hhea: u32 = 0;
        var maxp: u32 = 0;
        var cmap: u32 = 0;
        var gdef: u32 = 0;
        for (0..rd16(data, base + 4)) |i| {
            const rec = base + 12 + 16 * @as(u32, @intCast(i));
            if (@as(usize, rec) + 16 > data.len) return null;
            const off = rd32(data, rec + 8);
            const names = [_][]const u8{ "head", "hhea", "maxp", "cmap", "hmtx", "loca", "glyf", "GSUB", "GPOS", "GDEF", "COLR", "CPAL" };
            const slots = [_]*u32{ &head, &hhea, &maxp, &cmap, &t.hmtx, &t.loca, &t.glyf, &f.gsub, &f.gpos, &gdef, &f.colr, &f.cpal };
            for (names, slots) |name, slot| {
                if (std.mem.eql(u8, data[rec..][0..4], name) and off < data.len) slot.* = off;
            }
        }
        if (head == 0 or hhea == 0 or maxp == 0 or cmap == 0 or t.hmtx == 0 or t.loca == 0 or t.glyf == 0) return null;
        t.units_per_em = rd16(data, head + 18);
        if (t.units_per_em == 0) return null;
        t.loca_long = rd16(data, head + 50) != 0;
        t.ascender = rdi16(data, hhea + 4);
        t.descender = rdi16(data, hhea + 6);
        t.line_gap = rdi16(data, hhea + 8);
        t.num_hmetrics = rd16(data, hhea + 34);
        t.num_glyphs = rd16(data, maxp + 4);
        // The full repertoire (format 12) if it is there, else the BMP (4).
        for (0..rd16(data, cmap + 2)) |i| {
            const rec = cmap + 4 + 8 * @as(u32, @intCast(i));
            const platform = rd16(data, rec);
            const encoding = rd16(data, rec + 2);
            const sub = far(cmap, rd32(data, rec + 4));
            const format = rd16(data, sub);
            if (platform != 0 and !(platform == 3 and (encoding == 1 or encoding == 10))) continue;
            if (format == 12 and @as(u64, rd32(data, sub + 12)) * 12 > data.len) continue;
            if ((format == 12 or format == 4) and format > t.cmap_format) {
                t.cmap_format = format;
                t.cmap_sub = sub;
            }
        }
        if (t.cmap_format == 0) return null;
        if (gdef != 0) {
            const off = rd16(data, gdef + 4);
            if (off != 0) f.glyph_classes = gdef + off;
        }
        if (f.gsub != 0) {
            f.ccmp = f.feature(f.gsub, "ccmp");
            f.isol = f.feature(f.gsub, "isol");
            f.fina = f.feature(f.gsub, "fina");
            f.medi = f.feature(f.gsub, "medi");
            f.init_ = f.feature(f.gsub, "init");
            f.rlig = f.feature(f.gsub, "rlig");
            f.liga = f.feature(f.gsub, "liga");
            f.calt = f.feature(f.gsub, "calt");
        }
        if (f.gpos != 0) {
            f.kern = f.feature(f.gpos, "kern");
            f.mark = f.feature(f.gpos, "mark");
            f.mkmk = f.feature(f.gpos, "mkmk");
            f.dist = f.feature(f.gpos, "dist");
        }
        if (f.cpal == 0) f.colr = 0;
        return f;
    }

    inline fn u(f: *const Face, off: u32) u16 {
        return rd16(f.font.data, off);
    }
    inline fn s16(f: *const Face, off: u32) i16 {
        return rdi16(f.font.data, off);
    }

    pub fn em(f: *const Face) f32 {
        return @floatFromInt(f.font.units_per_em);
    }

    /// The lookups of every feature named `tag`, in lookup order.
    fn feature(f: *const Face, layout: u32, tag: *const [4]u8) Lookups {
        var out = Lookups{};
        const features = layout + f.u(layout + 6);
        const lookups = layout + f.u(layout + 8);
        for (0..f.u(features)) |k| {
            const rec = features + 2 + 6 * @as(u32, @intCast(k));
            if (@as(usize, rec) + 6 > f.font.data.len) break;
            if (!std.mem.eql(u8, f.font.data[rec..][0..4], tag)) continue;
            const feat = features + f.u(rec + 4);
            for (0..f.u(feat + 2)) |m| {
                const index = f.u(feat + 4 + 2 * @as(u32, @intCast(m)));
                const at = lookups + f.u(lookups + 2 + 2 * @as(u32, index));
                var where = out.n;
                while (where > 0 and out.at[where - 1] > at) where -= 1;
                if (where > 0 and out.at[where - 1] == at) continue;
                if (out.n == MAX_LOOKUPS) break;
                var q = out.n;
                while (q > where) : (q -= 1) out.at[q] = out.at[q - 1];
                out.at[where] = at;
                out.n += 1;
            }
        }
        return out;
    }

    // ── Outlines ────────────────────────────────────────────────────────────

    fn glyphRange(f: *const Face, glyph: u16) ?[2]u32 {
        const t = &f.font;
        if (glyph >= t.num_glyphs) return null;
        const g: u32 = glyph;
        const a = if (t.loca_long) @min(rd32(t.data, t.loca + 4 * g), 0x7000_0000) else @as(u32, f.u(t.loca + 2 * g)) * 2;
        const b = if (t.loca_long) @min(rd32(t.data, t.loca + 4 * g + 4), 0x7000_0000) else @as(u32, f.u(t.loca + 2 * g + 2)) * 2;
        if (b <= a or @as(usize, t.glyf) + b > t.data.len) return null;
        return .{ t.glyf + a, t.glyf + b };
    }

    /// The outline of `glyph` appended to `path` through `xf` (font units to
    /// pixels, y flipped by it). A glyph too large for the reader marks the
    /// path as overflowed.
    pub fn outline(f: *const Face, glyph: u16, path: *raster.Path, xf: raster.Transform) void {
        f.outlineAt(glyph, path, xf, 0);
    }

    fn outlineAt(f: *const Face, glyph: u16, path: *raster.Path, xf: raster.Transform, depth: u32) void {
        const r = f.glyphRange(glyph) orelse return;
        const contours = f.s16(r[0]);
        if (contours < 0) {
            if (depth > 6) return;
            return f.composite(r[0] + 10, path, xf, depth);
        }
        if (contours == 0) return;
        const nc: u32 = @intCast(contours);
        const ends = r[0] + 10;
        const npts: u32 = @as(u32, f.u(ends + 2 * (nc - 1))) + 1;
        if (npts > MAX_POINTS) {
            path.overflow = true;
            return;
        }
        const data = f.font.data;
        var p: usize = ends + 2 * nc + 2 + f.u(ends + 2 * nc);
        var flags: [MAX_POINTS]u8 = undefined;
        var xs: [MAX_POINTS]f32 = undefined;
        var ys: [MAX_POINTS]f32 = undefined;
        var k: u32 = 0;
        while (k < npts) {
            if (p + 1 >= data.len) return;
            const fl = data[p];
            p += 1;
            var rep: u32 = 1;
            if (fl & 8 != 0) {
                rep += data[p];
                p += 1;
            }
            while (rep > 0 and k < npts) : (rep -= 1) {
                flags[k] = fl;
                k += 1;
            }
        }
        inline for (.{ .{ &xs, 2, 16 }, .{ &ys, 4, 32 } }) |axis| {
            var v: i32 = 0;
            for (flags[0..npts], axis[0][0..npts]) |fl, *o| {
                if (fl & axis[1] != 0) {
                    if (p >= data.len) return;
                    const d: i32 = data[p];
                    p += 1;
                    v += if (fl & axis[2] != 0) d else -d;
                } else if (fl & axis[2] == 0) {
                    if (p + 2 > data.len) return;
                    v += rdi16(data, @intCast(p));
                    p += 2;
                }
                o.* = @floatFromInt(v);
            }
        }
        const saved = path.xform;
        path.xform = xf;
        defer path.xform = saved;
        var start: u32 = 0;
        for (0..nc) |c| {
            const end: u32 = f.u(ends + 2 * @as(u32, @intCast(c)));
            if (end >= npts or end < start) return;
            contour(path, flags[start .. end + 1], xs[start .. end + 1], ys[start .. end + 1]);
            start = end + 1;
        }
    }

    fn composite(f: *const Face, start: u32, path: *raster.Path, xf: raster.Transform, depth: u32) void {
        var p = start;
        for (0..64) |_| {
            const fl = f.u(p);
            const glyph = f.u(p + 2);
            p += 4;
            var dx: f32 = 0;
            var dy: f32 = 0;
            if (fl & 1 != 0) {
                dx = @floatFromInt(f.s16(p));
                dy = @floatFromInt(f.s16(p + 2));
                p += 4;
            } else {
                const w = f.u(p);
                dx = @floatFromInt(@as(i8, @bitCast(@as(u8, @intCast(w >> 8)))));
                dy = @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(w)))));
                p += 2;
            }
            var m = raster.Transform{};
            if (fl & 8 != 0) {
                m.a = f2dot14(f.s16(p));
                m.d = m.a;
                p += 2;
            } else if (fl & 0x40 != 0) {
                m.a = f2dot14(f.s16(p));
                m.d = f2dot14(f.s16(p + 2));
                p += 4;
            } else if (fl & 0x80 != 0) {
                m.a = f2dot14(f.s16(p));
                m.b = f2dot14(f.s16(p + 2));
                m.c = f2dot14(f.s16(p + 4));
                m.d = f2dot14(f.s16(p + 6));
                p += 8;
            }
            if (fl & 2 != 0) {
                m.tx = dx;
                m.ty = dy;
            }
            f.outlineAt(glyph, path, xf.mul(m), depth + 1);
            if (fl & 0x20 == 0) break;
        }
    }

    // ── Coverage and classes ────────────────────────────────────────────────

    fn coverage(f: *const Face, cov: u32, glyph: u16) ?u32 {
        const format = f.u(cov);
        if (format != 1 and format != 2) return null;
        const size: u32 = if (format == 1) 2 else 6;
        var lo: u32 = 0;
        var hi: u32 = f.u(cov + 2);
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const r = cov + 4 + size * mid;
            const a = f.u(r);
            const b = if (format == 1) a else f.u(r + 2);
            if (glyph < a) hi = mid else if (glyph > b) lo = mid + 1 else return if (format == 1) mid else @as(u32, f.u(r + 4)) + (glyph - a);
        }
        return null;
    }

    fn classIn(f: *const Face, table: u32, glyph: u16) u16 {
        const format = f.u(table);
        if (format == 1) {
            const first = f.u(table + 2);
            if (glyph >= first and glyph - first < f.u(table + 4)) return f.u(table + 6 + 2 * @as(u32, glyph - first));
        } else if (format == 2) {
            var lo: u32 = 0;
            var hi: u32 = f.u(table + 2);
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const r = table + 4 + 6 * mid;
                if (glyph < f.u(r)) hi = mid else if (glyph > f.u(r + 2)) lo = mid + 1 else return f.u(r + 4);
            }
        }
        return 0;
    }

    /// Whether the font itself says `glyph` is a combining mark.
    pub fn isMark(f: *const Face, glyph: u16) bool {
        return f.glyph_classes != 0 and f.classIn(f.glyph_classes, glyph) == 3;
    }

    /// Glyphs a lookup with these flags looks past.
    fn ignored(f: *const Face, flags: u16, glyph: u16) bool {
        if (flags & 0xE == 0 or f.glyph_classes == 0) return false;
        return switch (f.classIn(f.glyph_classes, glyph)) {
            1 => flags & 2 != 0,
            2 => flags & 4 != 0,
            3 => flags & 8 != 0,
            else => false,
        };
    }

    // ── Substitution ────────────────────────────────────────────────────────

    /// Composition and ligatures the font asks for everywhere: decomposed
    /// accents, emoji sequences.
    pub fn compose(f: *const Face, run: *Run) void {
        f.applyAll(&f.ccmp, run, 0);
    }

    /// Arabic: each glyph's form by its mask, then the required ligatures.
    pub fn join(f: *const Face, run: *Run) void {
        f.applyAll(&f.isol, run, Mask.isol);
        f.applyAll(&f.fina, run, Mask.fina);
        f.applyAll(&f.medi, run, Mask.medi);
        f.applyAll(&f.init_, run, Mask.init);
        f.applyAll(&f.rlig, run, 0);
    }

    /// Whether the font draws signs of code as one, for example "=>".
    pub fn joinsSigns(f: *const Face) bool {
        return f.calt.n > 0 or f.liga.n > 0;
    }
    /// The forms the font has for signs next to each other.
    pub fn signs(f: *const Face, run: *Run) void {
        f.applyAll(&f.calt, run, 0);
        f.applyAll(&f.liga, run, 0);
    }

    fn applyAll(f: *const Face, lookups: *const Lookups, run: *Run, mask: u8) void {
        for (lookups.slice()) |lookup| {
            var k: usize = 0;
            while (k < run.n) {
                if (mask == 0 or run.items[k].mask & mask != 0) {
                    const used = f.applyAt(lookup, run, k, 0);
                    k += @max(1, used);
                } else k += 1;
            }
        }
    }

    /// Apply one lookup at `at`; how many glyphs it left behind (0: it did
    /// not apply).
    fn applyAt(f: *const Face, lookup: u32, run: *Run, at: usize, depth: u32) usize {
        if (depth > 4 or at >= run.n) return 0;
        const flags = f.u(lookup + 2);
        if (f.ignored(flags, run.items[at].glyph)) return 0;
        for (0..f.u(lookup + 4)) |s| {
            var kind = f.u(lookup);
            var sub = lookup + f.u(lookup + 6 + 2 * @as(u32, @intCast(s)));
            if (kind == 7) {
                kind = f.u(sub + 2);
                sub = far(sub, rd32(f.font.data, sub + 4));
            }
            const used = switch (kind) {
                1 => f.single(sub, run, at),
                2 => f.multiple(sub, run, at),
                4 => f.ligature(sub, flags, run, at),
                5 => f.context(sub, flags, run, at, depth, false),
                6 => f.context(sub, flags, run, at, depth, true),
                else => 0,
            };
            if (used > 0) return used;
        }
        return 0;
    }

    fn single(f: *const Face, sub: u32, run: *Run, at: usize) usize {
        const g = &run.items[at].glyph;
        const c = f.coverage(sub + f.u(sub + 2), g.*) orelse return 0;
        if (f.u(sub) == 1) {
            g.* +%= f.u(sub + 4);
        } else {
            if (c >= f.u(sub + 4)) return 0;
            g.* = f.u(sub + 6 + 2 * c);
        }
        return 1;
    }

    fn multiple(f: *const Face, sub: u32, run: *Run, at: usize) usize {
        const c = f.coverage(sub + f.u(sub + 2), run.items[at].glyph) orelse return 0;
        if (c >= f.u(sub + 4)) return 0;
        const seq = sub + f.u(sub + 6 + 2 * c);
        const n = f.u(seq);
        if (n == 0 or n > 16) return 0;
        var info = run.items[at];
        run.items[at].glyph = f.u(seq + 2);
        for (1..n) |k| {
            info.glyph = f.u(seq + 2 + 2 * @as(u32, @intCast(k)));
            if (!run.insert(at + k, info)) return k;
        }
        return n;
    }

    /// The next glyph after (step 1) or before (step -1) `at` that the flags
    /// do not look past.
    fn neighbour(f: *const Face, flags: u16, run: *const Run, at: usize, forward: bool) ?usize {
        var k = at;
        while (true) {
            if (forward) {
                k += 1;
                if (k >= run.n) return null;
            } else {
                if (k == 0) return null;
                k -= 1;
            }
            if (!f.ignored(flags, run.items[k].glyph)) return k;
        }
    }

    fn ligature(f: *const Face, sub: u32, flags: u16, run: *Run, at: usize) usize {
        const c = f.coverage(sub + f.u(sub + 2), run.items[at].glyph) orelse return 0;
        if (c >= f.u(sub + 4)) return 0;
        const set = sub + f.u(sub + 6 + 2 * c);
        for (0..f.u(set)) |k| {
            const lig = set + f.u(set + 2 + 2 * @as(u32, @intCast(k)));
            const parts = f.u(lig + 2);
            if (parts == 0 or parts > 16) continue;
            var where: [16]usize = undefined;
            where[0] = at;
            var ok = true;
            for (1..parts) |q| {
                const w = f.neighbour(flags, run, where[q - 1], true) orelse {
                    ok = false;
                    break;
                };
                if (run.items[w].glyph != f.u(lig + 4 + 2 * @as(u32, @intCast(q - 1)))) {
                    ok = false;
                    break;
                }
                where[q] = w;
            }
            if (!ok) continue;
            run.items[at].glyph = f.u(lig);
            // Glyphs looked past stay, after the ligature, as its marks.
            for (at + 1..where[parts - 1] + 1) |w| run.items[w].cluster = run.items[at].cluster;
            var q = parts;
            while (q > 1) {
                q -= 1;
                run.remove(where[q]);
            }
            return 1;
        }
        return 0;
    }

    const By = enum { glyph, class, coverage };

    fn matches(f: *const Face, by: By, table: u32, value: u16, glyph: u16) bool {
        return switch (by) {
            .glyph => value == glyph,
            .class => f.classIn(table, glyph) == value,
            .coverage => f.coverage(table + value, glyph) != null,
        };
    }

    /// Contextual (type 5) and chained contextual (type 6) substitution.
    fn context(f: *const Face, sub: u32, flags: u16, run: *Run, at: usize, depth: u32, chained: bool) usize {
        const g = run.items[at].glyph;
        const format = f.u(sub);
        if (format == 3) {
            // One rule, a coverage table for every position.
            var p = sub + 2;
            var before: u16 = 0;
            const before_at = p + 2;
            if (chained) {
                before = f.u(p);
                p += 2 + 2 * @as(u32, before);
            }
            const input = f.u(p);
            const records_first = !chained;
            var records: u16 = 0;
            if (records_first) {
                records = f.u(p + 2);
                p += 4;
            } else p += 2;
            const input_at = p;
            if (input == 0 or !f.matches(.coverage, sub, f.u(input_at), g)) return 0;
            p += 2 * @as(u32, input);
            var after: u16 = 0;
            const after_at = p + 2;
            if (chained) {
                after = f.u(p);
                p += 2 + 2 * @as(u32, after);
                records = f.u(p);
                p += 2;
            }
            return f.rule(.{ .by = .coverage, .before_table = sub, .input_table = sub, .after_table = sub, .before = before, .before_at = before_at, .input = input, .input_at = input_at + 2, .after = after, .after_at = after_at, .records = records, .records_at = p }, flags, run, at, depth);
        }
        if (format != 1 and format != 2) return 0;
        const c = f.coverage(sub + f.u(sub + 2), g) orelse return 0;
        var tables = [3]u32{ 0, 0, 0 };
        var set_index: u32 = c;
        var sets_at = sub + 4;
        if (format == 2) {
            if (chained) {
                for (&tables, 0..) |*t, k| t.* = sub + f.u(sub + 4 + 2 * @as(u32, @intCast(k)));
                sets_at = sub + 10;
            } else {
                tables[1] = sub + f.u(sub + 4);
                sets_at = sub + 6;
            }
            set_index = f.classIn(tables[1], g);
        }
        if (set_index >= f.u(sets_at)) return 0;
        const set_off = f.u(sets_at + 2 + 2 * set_index);
        if (set_off == 0) return 0;
        const set = sub + set_off;
        for (0..f.u(set)) |k| {
            var p = set + f.u(set + 2 + 2 * @as(u32, @intCast(k)));
            var r = Rule{ .by = if (format == 1) .glyph else .class, .before_table = tables[0], .input_table = tables[1], .after_table = tables[2] };
            if (chained) {
                r.before = f.u(p);
                r.before_at = p + 2;
                p += 2 + 2 * @as(u32, r.before);
                r.input = f.u(p);
                r.input_at = p + 2;
                p += 2 + 2 * @as(u32, r.input -| 1);
                r.after = f.u(p);
                r.after_at = p + 2;
                p += 2 + 2 * @as(u32, r.after);
                r.records = f.u(p);
                r.records_at = p + 2;
            } else {
                r.input = f.u(p);
                r.records = f.u(p + 2);
                r.input_at = p + 4;
                r.records_at = p + 4 + 2 * @as(u32, r.input -| 1);
            }
            const used = f.rule(r, flags, run, at, depth);
            if (used > 0) return used;
        }
        return 0;
    }

    const Rule = struct {
        by: By,
        before_table: u32,
        input_table: u32,
        after_table: u32,
        before: u16 = 0,
        before_at: u32 = 0,
        /// Counts the first glyph; input_at starts at the second.
        input: u16 = 0,
        input_at: u32 = 0,
        after: u16 = 0,
        after_at: u32 = 0,
        records: u16 = 0,
        records_at: u32 = 0,
    };

    fn rule(f: *const Face, r: Rule, flags: u16, run: *Run, at: usize, depth: u32) usize {
        if (r.input == 0 or r.input > 32) return 0;
        var where: [32]usize = undefined;
        where[0] = at;
        for (1..r.input) |k| {
            const w = f.neighbour(flags, run, where[k - 1], true) orelse return 0;
            if (!f.matches(r.by, r.input_table, f.u(r.input_at + 2 * @as(u32, @intCast(k - 1))), run.items[w].glyph)) return 0;
            where[k] = w;
        }
        var w = at;
        for (0..r.before) |k| {
            w = f.neighbour(flags, run, w, false) orelse return 0;
            if (!f.matches(r.by, r.before_table, f.u(r.before_at + 2 * @as(u32, @intCast(k))), run.items[w].glyph)) return 0;
        }
        w = where[r.input - 1];
        for (0..r.after) |k| {
            w = f.neighbour(flags, run, w, true) orelse return 0;
            if (!f.matches(r.by, r.after_table, f.u(r.after_at + 2 * @as(u32, @intCast(k))), run.items[w].glyph)) return 0;
        }
        const lookups = f.gsub + f.u(f.gsub + 8);
        var last = where[r.input - 1] + 1;
        for (0..r.records) |k| {
            const rec = r.records_at + 4 * @as(u32, @intCast(k));
            const index = f.u(rec);
            if (index >= r.input or where[index] >= run.n) continue;
            const had = run.n;
            _ = f.applyAt(lookups + f.u(lookups + 2 + 2 * @as(u32, f.u(rec + 2))), run, where[index], depth + 1);
            // Later positions move with what was joined or split.
            if (run.n != had) {
                const pivot = where[index];
                for (where[0..r.input]) |*q| {
                    if (q.* <= pivot) continue;
                    q.* = if (run.n > had) q.* + (run.n - had) else @max(pivot, q.* -| (had - run.n));
                }
                last = if (run.n > had) last + (run.n - had) else @max(pivot + 1, last -| (had - run.n));
            }
        }
        return @max(1, @min(last, run.n) -| at);
    }

    // ── Positions ───────────────────────────────────────────────────────────

    /// Kerning between two glyphs, the left one first, in font units.
    pub fn kerning(f: *const Face, left: u16, right: u16) i16 {
        for (f.kern.slice()) |lookup| {
            for (0..f.u(lookup + 4)) |s| {
                const sub = f.positioning(lookup, @intCast(s), 2) orelse continue;
                const c = f.coverage(sub + f.u(sub + 2), left) orelse continue;
                const v1 = f.u(sub + 4);
                const v2 = f.u(sub + 6);
                const size = 2 * (@as(u32, @popCount(v1)) + @popCount(v2));
                if (f.u(sub) == 1) {
                    if (c >= f.u(sub + 8)) continue;
                    const set = sub + f.u(sub + 10 + 2 * c);
                    var lo: u32 = 0;
                    var hi: u32 = f.u(set);
                    while (lo < hi) {
                        const mid = (lo + hi) / 2;
                        const rec = set + 2 + mid * (2 + size);
                        const g = f.u(rec);
                        if (right < g) hi = mid else if (right > g) lo = mid + 1 else return f.xAdvance(rec + 2, v1);
                    }
                } else if (f.u(sub) == 2) {
                    const c1 = f.classIn(sub + f.u(sub + 8), left);
                    const c2 = f.classIn(sub + f.u(sub + 10), right);
                    const n2: u32 = f.u(sub + 14);
                    if (c1 >= f.u(sub + 12) or c2 >= n2) continue;
                    // (this subtable covers the glyph: it decides)
                    return f.xAdvance(far(sub + 16, (c1 * n2 +| c2) *| size), v1);
                }
            }
        }
        return 0;
    }

    fn xAdvance(f: *const Face, rec: u32, format: u16) i16 {
        if (format & 4 == 0) return 0;
        return f.s16(rec + 2 * @as(u32, @popCount(format & 3)));
    }

    /// Subtable `s` of a GPOS lookup when it is of type `kind` (looking
    /// through type 9 extensions).
    fn positioning(f: *const Face, lookup: u32, s: u32, kind: u16) ?u32 {
        const sub = lookup + f.u(lookup + 6 + 2 * s);
        const k = f.u(lookup);
        if (k == kind) return sub;
        if (k == 9 and f.u(sub + 2) == kind) return far(sub, rd32(f.font.data, sub + 4));
        return null;
    }

    /// Where `mark` goes on `base` (its origin relative to the base's, font
    /// units, y up), or on another mark when `on_mark`; null when the font
    /// does not say.
    pub fn attach(f: *const Face, base: u16, mark: u16, on_mark: bool) ?[2]i32 {
        const lookups = if (on_mark) &f.mkmk else &f.mark;
        for (lookups.slice()) |lookup| {
            for (0..f.u(lookup + 4)) |s| {
                var on_ligature = false;
                const sub = f.positioning(lookup, @intCast(s), if (on_mark) 6 else 4) orelse blk: {
                    if (on_mark) continue;
                    on_ligature = true;
                    break :blk f.positioning(lookup, @intCast(s), 5) orelse continue;
                };
                const mc = f.coverage(sub + f.u(sub + 2), mark) orelse continue;
                const bc = f.coverage(sub + f.u(sub + 4), base) orelse continue;
                const classes: u32 = f.u(sub + 6);
                const marks = sub + f.u(sub + 8);
                var bases = sub + f.u(sub + 10);
                if (mc >= f.u(marks) or bc >= f.u(bases)) continue;
                const class = f.u(marks + 2 + 4 * mc);
                const mark_anchor = marks + f.u(marks + 4 + 4 * mc);
                if (class >= classes) continue;
                var row = bc;
                if (on_ligature) {
                    // The last component: where a mark typed last belongs.
                    bases += f.u(bases + 2 + 2 * bc);
                    const parts = f.u(bases);
                    if (parts == 0) continue;
                    row = parts - 1;
                }
                const off = f.u(far(bases + 2, 2 *| (row *| classes +| class)));
                if (off == 0) continue;
                const anchor = bases + off;
                return .{
                    @as(i32, f.s16(anchor + 2)) - f.s16(mark_anchor + 2),
                    @as(i32, f.s16(anchor + 4)) - f.s16(mark_anchor + 4),
                };
            }
        }
        return null;
    }

    /// How GPOS moves a glyph of a run, in font units, y up.
    pub const Place = struct {
        dx: i32 = 0,
        dy: i32 = 0,
        /// Added to its advance.
        adv: i32 = 0,
        /// The glyph it sits on: dx and dy count from there.
        on: ?u16 = null,
        /// Left to the caller: where it ended up.
        x: f32 = 0,
        y: f32 = 0,
    };

    /// Emoji sequences drawn from several glyphs (families, couples): where
    /// each goes. `out` has a place per glyph of the run.
    pub fn arrange(f: *const Face, run: *const Run, out: *[MAX_RUN]Place) void {
        for (out[0..run.n]) |*p| p.* = .{};
        // In the order of the font's lookups.
        const marks: u32 = if (f.mark.n > 0) f.mark.at[0] else std.math.maxInt(u32);
        for (f.dist.slice()) |lookup| {
            if (lookup < marks) f.spread(lookup, run, out);
        }
        var base: ?usize = null;
        for (run.items[0..run.n], 0..) |info, k| {
            if (!f.isMark(info.glyph)) {
                base = k;
                continue;
            }
            const b = base orelse continue;
            var to = b;
            var d = f.attach(run.items[b].glyph, info.glyph, false);
            if (k - 1 != b) {
                if (f.attach(run.items[k - 1].glyph, info.glyph, true)) |m| {
                    to = k - 1;
                    d = m;
                }
            }
            const v = d orelse continue;
            out[k] = .{ .dx = v[0], .dy = v[1], .adv = out[k].adv, .on = @intCast(to) };
        }
        for (f.dist.slice()) |lookup| {
            if (lookup >= marks) f.spread(lookup, run, out);
        }
    }

    fn spread(f: *const Face, lookup: u32, run: *const Run, out: *[MAX_RUN]Place) void {
        var k: usize = 0;
        while (k < run.n) : (k += 1) f.moveAt(lookup, run, out, k, 0);
    }

    /// GPOS types 1 (one glyph) and 8 format 3 (by what is around it).
    fn moveAt(f: *const Face, lookup: u32, run: *const Run, out: *[MAX_RUN]Place, at: usize, depth: u32) void {
        if (depth > 2 or at >= run.n) return;
        for (0..f.u(lookup + 4)) |s| {
            if (f.positioning(lookup, @intCast(s), 1)) |sub| {
                const c = f.coverage(sub + f.u(sub + 2), run.items[at].glyph) orelse continue;
                const format = f.u(sub + 4);
                const size = 2 * @as(u32, @popCount(format & 0xFF));
                var rec = sub + 6;
                if (f.u(sub) == 2) {
                    if (c >= f.u(sub + 6)) continue;
                    rec = far(sub + 8, size * c);
                }
                const fields = [_]*i32{ &out[at].dx, &out[at].dy, &out[at].adv };
                for (fields, 0..) |field, bit| {
                    if ((format >> @intCast(bit)) & 1 == 0) continue;
                    field.* += f.s16(rec);
                    rec += 2;
                }
                return;
            }
            const sub = f.positioning(lookup, @intCast(s), 8) orelse continue;
            if (f.u(sub) != 3) continue;
            var o = sub + 2;
            const back = f.u(o);
            var ok = back <= at;
            for (0..back) |i| ok = ok and f.coverage(sub + f.u(o + 2 + 2 * @as(u32, @intCast(i))), run.items[at - 1 - i].glyph) != null;
            o += 2 + 2 * @as(u32, back);
            const input = f.u(o);
            ok = ok and at + input <= run.n;
            for (0..input) |i| ok = ok and f.coverage(sub + f.u(o + 2 + 2 * @as(u32, @intCast(i))), run.items[at + i].glyph) != null;
            o += 2 + 2 * @as(u32, input);
            const ahead = f.u(o);
            ok = ok and at + input + ahead <= run.n;
            for (0..ahead) |i| ok = ok and f.coverage(sub + f.u(o + 2 + 2 * @as(u32, @intCast(i))), run.items[at + input + i].glyph) != null;
            if (!ok) continue;
            o += 2 + 2 * @as(u32, ahead);
            for (0..@min(f.u(o), 16)) |i| {
                const r = o + 2 + 4 * @as(u32, @intCast(i));
                const list = f.gpos + f.u(f.gpos + 8);
                if (f.u(r) >= input or f.u(r + 2) >= f.u(list)) continue;
                f.moveAt(list + f.u(list + 2 + 2 * @as(u32, f.u(r + 2))), run, out, at + f.u(r), depth + 1);
            }
            return;
        }
    }

    // ── Colour ──────────────────────────────────────────────────────────────

    pub const Layers = struct {
        f: *const Face,
        at: u32,
        left: u16,

        pub fn next(l: *Layers) ?Layer {
            if (l.left == 0) return null;
            const f = l.f;
            const glyph = f.u(l.at);
            const entry = f.u(l.at + 2);
            l.at += 4;
            l.left -= 1;
            if (entry == 0xFFFF) return .{ .glyph = glyph, .color = null };
            const first = f.u(f.cpal + 12);
            const rec = far(far(f.cpal, rd32(f.font.data, f.cpal + 8)), 4 * (@as(u32, first) + entry));
            const bgra = rd32(f.font.data, rec);
            return .{ .glyph = glyph, .color = .{ @truncate(bgra >> 8), @truncate(bgra >> 16), @truncate(bgra >> 24), @truncate(bgra) } };
        }
    };

    /// The flat colour layers of `glyph`, bottom first; null: not a colour glyph.
    pub fn layers(f: *const Face, glyph: u16) ?Layers {
        if (f.colr == 0) return null;
        const data = f.font.data;
        const bases = far(f.colr, rd32(data, f.colr + 4));
        var lo: u32 = 0;
        var hi: u32 = f.u(f.colr + 2);
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const r = bases + 6 * mid;
            const g = f.u(r);
            if (glyph < g) hi = mid else if (glyph > g) lo = mid + 1 else return .{
                .f = f,
                .at = far(far(f.colr, rd32(data, f.colr + 8)), 4 * @as(u32, f.u(r + 2))),
                .left = f.u(r + 4),
            };
        }
        return null;
    }
};

fn rd16(data: []const u8, off: u32) u16 {
    if (@as(usize, off) + 2 > data.len) return 0;
    return std.mem.readInt(u16, data[off..][0..2], .big);
}
fn rdi16(data: []const u8, off: u32) i16 {
    return @bitCast(rd16(data, off));
}
fn rd32(data: []const u8, off: u32) u32 {
    if (@as(usize, off) + 4 > data.len) return 0;
    return std.mem.readInt(u32, data[off..][0..4], .big);
}

/// An offset inside a font; a wild one lands past the end of any file (and
/// reads as 0) without overflowing what is added to it.
fn far(base: u32, off: u32) u32 {
    return @min(base +| off, 0x7000_0000);
}

fn f2dot14(v: i16) f32 {
    return @as(f32, @floatFromInt(v)) / 16384;
}

/// One TrueType contour, with the on-curve points it leaves out.
fn contour(path: *raster.Path, flags: []const u8, xs: []const f32, ys: []const f32) void {
    const n = flags.len;
    if (n < 2) return;
    var first: usize = 0;
    while (first < n and flags[first] & 1 == 0) first += 1;
    var sx: f32 = undefined;
    var sy: f32 = undefined;
    var count: usize = n;
    if (first == n) {
        // No on-curve point at all: start between the last and the first.
        sx = (xs[0] + xs[n - 1]) / 2;
        sy = (ys[0] + ys[n - 1]) / 2;
        first = n - 1;
    } else {
        sx = xs[first];
        sy = ys[first];
        count = n - 1;
    }
    path.moveTo(sx, sy);
    var ctrl: ?[2]f32 = null;
    for (1..count + 1) |k| {
        const p = (first + k) % n;
        if (flags[p] & 1 != 0) {
            if (ctrl) |c| path.quadTo(c[0], c[1], xs[p], ys[p]) else path.lineTo(xs[p], ys[p]);
            ctrl = null;
        } else {
            if (ctrl) |c| path.quadTo(c[0], c[1], (c[0] + xs[p]) / 2, (c[1] + ys[p]) / 2);
            ctrl = .{ xs[p], ys[p] };
        }
    }
    if (ctrl) |c| path.quadTo(c[0], c[1], sx, sy);
    path.close();
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const inter = @embedFile("assets/fonts/Inter-Regular.ttf");
const rubik = @embedFile("assets/fonts/Rubik-Regular.ttf");

var test_path: raster.Path = .{};
var test_run: Run = .{};

test "a bundled face opens; its metrics are the reader's" {
    const f = Face.open(inter, 0) orelse return error.NotAFont;
    const r = ttf.Font.init(inter) orelse return error.NotAFont;
    try testing.expectEqual(r.units_per_em, f.font.units_per_em);
    try testing.expectEqual(r.ascender, f.font.ascender);
    for ("Agx@9") |c| try testing.expectEqual(r.glyphIndex(c), f.font.glyphIndex(c));
    try testing.expect(f.kerning(f.font.glyphIndex('A'), f.font.glyphIndex('V')) < 0);
    try testing.expectEqual(@as(i16, 0), f.kerning(f.font.glyphIndex('n'), f.font.glyphIndex('n')));
    f.outline(f.font.glyphIndex('g'), &test_path, .{});
    try testing.expect(test_path.count > 20 and !test_path.overflow);
    try testing.expect(Face.open(inter, 1) == null);
    try testing.expect(Face.open("not a font, really", 0) == null);
}

test "marks attach to their letters" {
    const f = Face.open(inter, 0).?;
    const e = f.font.glyphIndex('e');
    const acute = f.font.glyphIndex(0x301);
    try testing.expect(acute != 0 and f.isMark(acute) and !f.isMark(e));
    const at = f.attach(e, acute, false) orelse return error.NoAnchor;
    try testing.expect(at[0] > -3000 and at[0] < 3000);
    const h = Face.open(rubik, 0).?;
    const shin = h.font.glyphIndex(0x5E9);
    const patah = h.font.glyphIndex(0x5B7);
    try testing.expect(shin != 0 and patah != 0);
    _ = h.attach(shin, patah, false) orelse return error.NoAnchor;
}

test "ccmp composes in place" {
    const f = Face.open(rubik, 0).?;
    test_run = .{};
    // shin + shin dot: Rubik joins them into one glyph.
    for ([_]u32{ 0x5E9, 0x5C1 }, 0..) |cp, k| _ = test_run.add(.{ .glyph = f.font.glyphIndex(cp), .cluster = @intCast(k) });
    f.compose(&test_run);
    try testing.expect(test_run.n >= 1 and test_run.items[0].cluster == 0);
}

test "damaged fonts do not crash the reader" {
    const S = struct {
        var bytes: [rubik.len]u8 = undefined;
    };
    var prng = std.Random.DefaultPrng.init(7);
    for (0..24) |round| {
        @memcpy(&S.bytes, rubik);
        for (0..400) |_| S.bytes[prng.random().uintLessThan(usize, if (round < 12) S.bytes.len else 4096)] = prng.random().int(u8);
        const f = Face.open(&S.bytes, 0) orelse continue;
        for ([_]u32{ 'A', 'g', 0x5D0, 0x5E9 }) |cp| {
            const g = f.font.glyphIndex(cp);
            test_path.reset();
            f.outline(g, &test_path, .{});
            _ = f.kerning(g, 5);
            _ = f.attach(g, f.font.glyphIndex(0x5B8), false);
            test_run = .{};
            _ = test_run.add(.{ .glyph = g, .cluster = 0 });
            _ = test_run.add(.{ .glyph = 40, .cluster = 1 });
            f.compose(&test_run);
        }
    }
}

test "signs of code take the forms of the font" {
    // A substitution table: glyph 6 after glyph 5 becomes 16.
    const words = [_]u16{
        1, 0, 0, 10, 24, // where the features and the lookups are
        1, 0x6361, 0x6C74, 8, 0, 1, 0, // "calt": lookup 0
        2, 6, 44, // two lookups
        6, 0, 1, 8, 3, 0, 2, 18, 24, 0, 1, 1, 1, 1, 1, 5, 1, 1, 6, // 5 then 6: lookup 1 on the second
        1, 0, 1, 8, 1, 6, 10, 1, 1, 6, // 6 becomes 6 + 10
    };
    var bytes: [words.len * 2]u8 = undefined;
    for (words, 0..) |x, k| std.mem.writeInt(u16, bytes[2 * k ..][0..2], x, .big);
    var f = Face{ .font = .{ .data = &bytes } };
    f.calt = f.feature(0, "calt");
    try std.testing.expectEqual(1, f.calt.n);
    const T = struct {
        var run: Run = .{};
    };
    for ([_]u16{ 6, 5, 6, 7 }, 0..) |g, k| _ = T.run.add(.{ .glyph = g, .cluster = @intCast(k) });
    f.signs(&T.run);
    for ([_]u16{ 6, 5, 16, 7 }, T.run.items[0..T.run.n]) |want, got| try std.testing.expectEqual(want, got.glyph);
}
