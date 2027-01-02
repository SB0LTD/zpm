//! Fonts and shaping: which face shows a character, which glyphs stand for
//! a run of characters and where, and the pixels of a glyph. The bytes of
//! the font files come from outside.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const face_mod = @import("kit_face");
const bidi = @import("kit_bidi");
const uni = @import("kit_unicode");
const css = @import("css.sig");
const pictures = @import("emoji.sig");
const Style = @import("style.sig").Style;
const Face = face_mod.Face;
/// (the reader's own path of line segments)
const Path = @typeInfo(@typeInfo(@TypeOf(Face.outline)).@"fn".param_types[2].?).pointer.child;
const Arena = js.heap.Arena;

pub const Font = struct {
    family: []const u8,
    weight: f32 = 400,
    italic: bool = false,
    index: u32 = 0,
    bytes: []const u8,
    role: Role = .named,
    /// away: a page's own that was not fetched; `wanted` once a letter asks.
    state: enum { new, open, bad, away } = .new,
    wanted: bool = false,
    /// The characters it is for; none: all.
    range: []const [2]u32 = &.{},
    face: Face = undefined,
    pub const Role = enum(u8) {
        /// Shown only where its name is asked for.
        named,
        /// Also for characters that the others lack.
        fallback,
        emoji,
    };
    pub fn covers(f: *const Font, cp: u32) bool {
        for (f.range) |r| {
            if (cp >= r[0] and cp <= r[1]) return true;
        }
        return f.range.len == 0;
    }
};
pub const max_fonts = 250;

/// The names that pages use, and what stands for them here. The first one
/// that is there counts.
const Alias = struct { []const u8, []const []const u8 };
const aliases = if (@import("builtin").os.tag == .macos) [_]Alias{
    .{ "sans-serif", &.{ "helvetica", "arial" } },
    .{ "serif", &.{ "times new roman", "georgia" } },
    .{ "monospace", &.{ "menlo", "courier new" } },
    .{ "cursive", &.{"comic sans ms"} },
    .{ "fantasy", &.{ "impact", "comic sans ms" } },
    .{ "system-ui", &.{ "sf pro", "helvetica neue" } },
    .{ "ui-sans-serif", &.{ "sf pro", "helvetica neue" } },
    .{ "ui-serif", &.{"times new roman"} },
    .{ "ui-monospace", &.{ "sf mono", "menlo" } },
    .{ "ui-rounded", &.{ "sf pro", "helvetica neue" } },
    .{ "-apple-system", &.{ "sf pro", "helvetica neue" } },
    .{ "blinkmacsystemfont", &.{ "sf pro", "helvetica neue" } },
    .{ "sf pro text", &.{"sf pro"} },
    .{ "sf pro display", &.{"sf pro"} },
    .{ "segoe ui", &.{ "sf pro", "helvetica neue" } },
    .{ "helvetica", &.{"arial"} },
    .{ "times", &.{"times new roman"} },
    .{ "courier", &.{"courier new"} },
    .{ "consolas", &.{"menlo"} },
    .{ "monaco", &.{"menlo"} },
} else [_]Alias{
    .{ "sans-serif", &.{ "arial", "segoe ui", "liberation sans", "dejavu sans" } },
    .{ "serif", &.{ "times new roman", "georgia", "liberation serif", "dejavu serif" } },
    .{ "monospace", &.{ "consolas", "courier new", "liberation mono", "dejavu sans mono" } },
    .{ "cursive", &.{ "comic sans ms", "segoe script" } },
    .{ "fantasy", &.{ "impact", "comic sans ms" } },
    .{ "system-ui", &.{"segoe ui"} },
    .{ "ui-sans-serif", &.{"segoe ui"} },
    .{ "ui-serif", &.{"times new roman"} },
    .{ "ui-monospace", &.{"consolas"} },
    .{ "ui-rounded", &.{"segoe ui"} },
    .{ "-apple-system", &.{"segoe ui"} },
    .{ "blinkmacsystemfont", &.{"segoe ui"} },
    .{ "helvetica", &.{"arial"} },
    .{ "helvetica neue", &.{"arial"} },
    .{ "times", &.{"times new roman"} },
    .{ "courier", &.{"courier new"} },
    .{ "segoe ui emoji", &.{"segoe ui emoji"} },
};

/// A glyph, from the start of its character; y goes down.
pub const Glyph = struct { face: u8, id: u16, x: f32 = 0, y: f32 = 0 };
pub const Char = struct {
    cp: u32,
    adv: f32 = 0,
    /// Its glyphs.
    g: u32 = 0,
    n: u16 = 0,
    level: u8 = 0,
    /// Belongs to the character before it: no caret, no break here.
    part: bool = false,
    /// Which run of its paragraph, and where in the text of that.
    run: u32 = 0,
    src: u32 = 0,
};
pub const Metrics = struct { ascent: f32, descent: f32, gap: f32, x_height: f32 };
const Chain = struct { family: []const u8 = "", hash: u64 = 0, weight: u16 = 0, italic: bool = false, ids: [32]u8 = undefined, n: u8 = 0 };

pub const Cached = struct { key: u64 = 0, at: u32 = 0, w: u16 = 0, h: u16 = 0, left: i16 = 0, top: i16 = 0 };

pub const Text = struct {
    fonts: [max_fonts]Font = undefined,
    n_fonts: usize = 0,
    chains: [128]Chain = @splat(.{}),
    n_chains: usize = 0,
    picks: [4096]struct { key: u32 = 0, face: u8 = 0, glyph: u16 = 0 } = @splat(.{}),
    run: face_mod.Run = .{},
    places: [face_mod.MAX_RUN]Face.Place = undefined,
    path: Path = .{},
    para: bidi.Paragraph = .{},
    // Pixels of glyphs
    cache: [16384]Cached = @splat(.{}),
    n_cached: usize = 0,
    pixels: Arena = .{},
    edges: []v.Edge = &.{},
    acc: []f32 = &.{},

    pub fn init(t: *Text, a: *Arena) error{OutOfMemory}!void {
        t.pixels.region = try js.heap.Region.reserve(64 << 20);
        t.edges = try a.alloc(v.Edge, 32768);
        t.acc = try a.alloc(f32, 65536);
    }
    pub fn add(t: *Text, f: Font) void {
        if (t.n_fonts == max_fonts) return;
        t.fonts[t.n_fonts] = f;
        t.n_fonts += 1;
        t.changed();
    }
    pub fn changed(t: *Text) void {
        t.n_chains = 0;
        t.picks = @splat(.{});
    }
    /// Only the first `n` fonts stay.
    pub fn cut(t: *Text, n: usize) void {
        if (n >= t.n_fonts) return;
        t.n_fonts = n;
        t.n_chains = 0;
        t.picks = @splat(.{});
        t.cache = @splat(.{});
        t.n_cached = 0;
        t.pixels.reset();
    }
    /// The font reader adds these numbers without a look, and a page's font
    /// may hold anything.
    fn sound(x: *const Face) bool {
        const f = &x.font;
        if (f.cmap_format != 12) return true;
        var at: usize = f.cmap_sub + 12;
        if (at + 4 > f.data.len) return false;
        const n = std.mem.readInt(u32, f.data[at..][0..4], .big);
        at += 4;
        for (0..n) |_| {
            if (at + 12 > f.data.len) return true;
            const g = std.mem.readInt(u32, f.data[at + 8 ..][0..4], .big);
            if (g > 0xffff) return false;
            at += 12;
        }
        return true;
    }
    pub fn face(t: *Text, id: u8) ?*const Face {
        const f = &t.fonts[id];
        if (f.state == .new) {
            f.state = .bad;
            if (Face.open(f.bytes, f.index)) |x| if (sound(&x)) {
                f.face = x;
                f.state = .open;
            };
        }
        return if (f.state == .open) &f.face else null;
    }

    // ── Which face ──────────────────────────────────────────────────────────

    /// The best of a family for a weight and slant.
    fn member(t: *Text, name: []const u8, weight: f32, italic: bool) ?u8 {
        var best: ?u8 = null;
        var score: f32 = 1e9;
        for (t.fonts[0..t.n_fonts], 0..) |*f, i| {
            if (f.state == .bad or !css.is(f.family, name)) continue;
            // CSS: from 400 to 500 look up first, lighter ones down, heavier up.
            var d = @abs(f.weight - weight);
            if (weight < 400 and f.weight > weight) d += 500;
            if (weight > 500 and f.weight < weight) d += 500;
            if (f.italic != italic) d += 2000;
            if (d < score) {
                score = d;
                best = @intCast(i);
            }
        }
        return best;
    }
    fn chain(t: *Text, s: *const Style) *const Chain {
        const h = std.hash.Wyhash.hash(0, s.family);
        const w: u16 = @intFromFloat(@round(s.weight));
        for (t.chains[0..t.n_chains]) |*c| if (c.hash == h and c.weight == w and c.italic == s.italic) return c;
        if (t.n_chains == t.chains.len) {
            t.n_chains = 0;
            t.picks = @splat(.{});
        }
        const c = &t.chains[t.n_chains];
        t.n_chains += 1;
        c.* = .{ .hash = h, .weight = w, .italic = s.italic };
        var it = std.mem.splitScalar(u8, s.family, ',');
        while (it.next()) |p| t.link(c, css.unquote(css.trim(p)));
        if (t.firstOf(c) == null) t.link(c, "times new roman");
        if (t.firstOf(c) == null) t.link(c, "sans-serif");
        return c;
    }
    fn link(t: *Text, c: *Chain, name: []const u8) void {
        const id = t.member(name, @floatFromInt(c.weight), c.italic) orelse {
            for (aliases) |a| if (css.is(a[0], name)) for (a[1]) |x| {
                const id = t.member(x, @floatFromInt(c.weight), c.italic) orelse continue;
                return t.put(c, id);
            };
            return;
        };
        t.put(c, id);
        // Pages split a font by the characters that are in it.
        const f = &t.fonts[id];
        if (f.range.len == 0) return;
        for (t.fonts[0..t.n_fonts], 0..) |*g, i| if (i != id and g.weight == f.weight and g.italic == f.italic and css.is(g.family, f.family)) t.put(c, @intCast(i));
    }
    fn put(t: *Text, c: *Chain, id: u8) void {
        if (c.n == c.ids.len or t.fonts[id].role == .emoji or (t.fonts[id].state != .away and t.face(id) == null)) return;
        c.ids[c.n] = id;
        c.n += 1;
    }
    /// The main face of a style.
    pub fn first(t: *Text, s: *const Style) ?u8 {
        return t.firstOf(t.chain(s));
    }
    fn firstOf(t: *Text, c: *const Chain) ?u8 {
        for (c.ids[0..c.n]) |id| if (t.fonts[id].covers(' ') and t.face(id) != null) return id;
        return null;
    }
    pub fn pick(t: *Text, s: *const Style, cp: u32) Glyph {
        const c = t.chain(s);
        const k: u32 = @intCast((@intFromPtr(c) - @intFromPtr(&t.chains)) / @sizeOf(Chain));
        const key = ((k + 1) << 21) | cp;
        const q = &t.picks[(key *% 0x9E37_79B1) >> 20];
        if (q.key == key) return .{ .face = q.face, .id = q.glyph };
        const g = t.look(c, cp);
        q.* = .{ .key = key, .face = g.face, .glyph = g.id };
        return g;
    }
    fn look(t: *Text, c: *const Chain, cp: u32) Glyph {
        for (c.ids[0..c.n]) |id| {
            const f = &t.fonts[id];
            if (!f.covers(cp)) continue;
            if (f.state == .away) f.wanted = true;
            const g = (t.face(id) orelse continue).font.glyphIndex(cp);
            if (g != 0) return .{ .face = id, .id = g };
        }
        for ([_]Font.Role{ .fallback, .emoji }) |role| {
            var other: ?Glyph = null;
            for (t.fonts[0..t.n_fonts], 0..) |*f, i| {
                if (f.role != role) continue;
                const x = t.face(@intCast(i)) orelse continue;
                const g = x.font.glyphIndex(cp);
                if (g == 0) continue;
                // Light and heavy ones of a family stand side by side.
                if ((f.weight >= 600) == (c.weight >= 600)) return .{ .face = @intCast(i), .id = g };
                if (other == null) other = .{ .face = @intCast(i), .id = g };
            }
            if (other) |g| return g;
        }
        return .{ .face = t.firstOf(c) orelse 0, .id = 0 };
    }
    fn emojiFace(t: *Text) ?u8 {
        for (t.fonts[0..t.n_fonts], 0..) |*f, i| if (f.role == .emoji and t.face(@intCast(i)) != null) return @intCast(i);
        return null;
    }
    pub fn metrics(t: *Text, s: *const Style) Metrics {
        const f = t.face(t.first(s) orelse return .{ .ascent = s.size * 0.9, .descent = s.size * 0.25, .gap = 0, .x_height = s.size * 0.5 }).?;
        const k = s.size / f.em();
        return .{
            .ascent = @round(@as(f32, @floatFromInt(f.font.ascender)) * k),
            .descent = @round(-@as(f32, @floatFromInt(f.font.descender)) * k),
            .gap = @as(f32, @floatFromInt(@max(0, f.font.line_gap))) * k,
            .x_height = s.size * 0.5,
        };
    }
    fn advance(t: *Text, g: Glyph, size: f32) f32 {
        const f = t.face(g.face) orelse return size * 0.5;
        return @as(f32, @floatFromInt(f.font.advance(g.id))) * size / f.em();
    }
    pub fn digit(t: *Text, s: *const Style) f32 {
        return t.advance(t.pick(s, '0'), s.size);
    }

    // ── Shaping ─────────────────────────────────────────────────────────────

    pub const Out = struct { a: *Arena, glyphs: js.heap.List(Glyph) = .{} };

    /// Glyphs and widths for characters of one style. Levels are there.
    pub fn shape(t: *Text, chars: []Char, s: *const Style, o: *Out) error{OutOfMemory}!void {
        var i: usize = 0;
        var last: ?struct { at: usize, face: u8, glyph: u16 } = null;
        const spaced = s.letter_space != 0;
        while (i < chars.len) {
            const cp = chars[i].cp;
            // The common case
            if (cp >= 0x20 and cp < 0x300 and cp != 0xAD and (i + 1 >= chars.len or chars[i + 1].cp < 0x300)) {
                const c = &chars[i];
                const g = t.pick(s, if (c.level & 1 == 1) bidi.mirrorOf(cp) else if (cp == 0xA0) ' ' else cp);
                c.adv = t.advance(g, s.size) + s.letter_space + (if (cp == ' ' or cp == 0xA0) s.word_space else 0);
                if (cp != ' ' and cp != 0xA0) {
                    c.g = try o.glyphs.add(o.a, g);
                    c.n = 1;
                }
                if (!spaced) if (last) |p| if (p.face == g.face and p.at + 1 == i and c.level & 1 == 0) if (t.face(g.face)) |f| {
                    const k = f.kerning(p.glyph, g.id);
                    if (k != 0) chars[p.at].adv += @as(f32, @floatFromInt(k)) * s.size / f.em();
                };
                last = .{ .at = i, .face = g.face, .glyph = g.id };
                i += 1;
                continue;
            }
            last = null;
            if (uni.isArabic(cp)) {
                const e = try t.arabic(chars[i..], s, o);
                if (e > 0) {
                    i += e;
                    continue;
                }
            }
            const e = clusterEnd(chars, i);
            for (chars[i + 1 .. e]) |*c| c.part = true;
            try t.cluster(chars[i..e], s, o);
            i = e;
        }
    }
    fn clusterEnd(chars: []const Char, from: usize) usize {
        var i = from + 1;
        if (uni.isRegional(chars[from].cp) and i < chars.len and uni.isRegional(chars[i].cp)) return i + 1;
        while (i < chars.len) : (i += 1) {
            const c = chars[i].cp;
            if (uni.combining(c) != .none or c == uni.ZWJ or c == uni.VS_EMOJI or c == uni.VS_TEXT or c == 0x20E3 or uni.isSkinTone(c) or (c >= 0xE0020 and c <= 0xE007F)) continue;
            if (chars[i - 1].cp == uni.ZWJ and (uni.isPictographic(c) or uni.isEmoji(c))) continue;
            break;
        }
        return @min(i, from + 24);
    }
    fn cluster(t: *Text, chars: []Char, s: *const Style, o: *Out) error{OutOfMemory}!void {
        const c = &chars[0];
        const cp = c.cp;
        c.g = o.glyphs.n;
        if (chars.len == 1) {
            if (uni.blankWidth(cp)) |em| {
                c.adv = (if (em == 0) t.advance(t.pick(s, ' '), s.size) else em * s.size) + s.letter_space;
                return;
            }
            if (uni.isInvisible(cp) or cp < 0x20 or cp == 0xFFFC) return;
        }
        if (wantsEmoji(chars) and try t.emoji(chars, s, o)) {
            c.adv += s.letter_space;
            return;
        }
        const main = t.pick(s, if (c.level & 1 == 1) bidi.mirrorOf(cp) else cp);
        if (chars.len > 1) if (t.face(main.face)) |f| {
            // A letter with its marks
            t.run.n = 0;
            var all = main.id != 0;
            for (chars, 0..) |x, k| {
                if (uni.isInvisible(x.cp)) continue;
                const g = f.font.glyphIndex(x.cp);
                all = all and g != 0;
                _ = t.run.add(.{ .glyph = g, .cluster = @intCast(k) });
            }
            if (all) {
                f.compose(&t.run);
                c.adv = try t.placeRun(main.face, t.run.items[0..t.run.n], chars, s, o) + s.letter_space;
                c.n = @intCast(o.glyphs.n - c.g);
                return;
            }
        };
        for (chars, 0..) |x, k| {
            if (k > 0 and uni.isInvisible(x.cp)) continue;
            var g = if (k == 0) main else t.pick(s, x.cp);
            const adv = t.advance(g, s.size);
            const mark = k > 0 and uni.combining(x.cp) == .mark;
            g.x = if (mark) (c.adv - adv) / 2 else c.adv;
            _ = try o.glyphs.add(o.a, g);
            if (!mark) c.adv += adv;
        }
        c.adv += s.letter_space;
        c.n = @intCast(o.glyphs.n - c.g);
    }
    fn placeRun(t: *Text, id: u8, glyphs: []const face_mod.Info, chars: []const Char, s: *const Style, o: *Out) error{OutOfMemory}!f32 {
        const f = t.face(id).?;
        const k = s.size / f.em();
        var pen: f32 = 0;
        var base: ?struct { glyph: u16, x: f32, adv: f32 } = null;
        var mark: ?struct { glyph: u16, x: f32, y: f32 } = null;
        for (glyphs) |info| {
            const adv = @as(f32, @floatFromInt(f.font.advance(info.glyph))) * k;
            const cp = if (info.cluster < chars.len) chars[info.cluster].cp else 0;
            const is_mark = base != null and (f.isMark(info.glyph) or uni.combining(cp) == .mark);
            if (!is_mark) {
                _ = try o.glyphs.add(o.a, .{ .face = id, .id = info.glyph, .x = pen });
                base = .{ .glyph = info.glyph, .x = pen, .adv = adv };
                mark = null;
                pen += adv;
                continue;
            }
            const b = base.?;
            var x = b.x + (b.adv - adv) / 2;
            var y: f32 = 0;
            var placed = false;
            if (mark) |m| if (f.attach(m.glyph, info.glyph, true)) |d| {
                x = m.x + @as(f32, @floatFromInt(d[0])) * k;
                y = m.y - @as(f32, @floatFromInt(d[1])) * k;
                placed = true;
            };
            if (!placed) if (f.attach(b.glyph, info.glyph, false)) |d| {
                x = b.x + @as(f32, @floatFromInt(d[0])) * k;
                y = -@as(f32, @floatFromInt(d[1])) * k;
                placed = true;
            };
            _ = try o.glyphs.add(o.a, .{ .face = id, .id = info.glyph, .x = x, .y = y });
            if (placed) mark = .{ .glyph = info.glyph, .x = x, .y = y };
        }
        return pen;
    }
    /// Joined letters; how many characters were taken.
    fn arabic(t: *Text, chars: []Char, s: *const Style, o: *Out) error{OutOfMemory}!usize {
        const main = t.pick(s, chars[0].cp);
        if (main.id == 0) return 0;
        const f = t.face(main.face).?;
        t.run.n = 0;
        var n: usize = 0;
        while (n < chars.len and n < 300 and (uni.isArabic(chars[n].cp) or uni.isInvisible(chars[n].cp))) : (n += 1) {
            const cp = chars[n].cp;
            const g = f.font.glyphIndex(cp);
            if (g == 0 and !uni.isInvisible(cp)) break;
            _ = t.run.add(.{ .glyph = g, .cluster = @intCast(n) });
        }
        if (n == 0) return 0;
        const M = face_mod.Mask;
        for (0..n) |k| {
            const j = uni.joining(chars[k].cp);
            if (j == .transparent) continue;
            if (j == .none) {
                t.run.items[k].mask = M.isol;
                continue;
            }
            const before = neighbour(chars[0..n], k, false);
            const after = neighbour(chars[0..n], k, true);
            const prev = before == .dual or before == .cause;
            const next = (j == .dual or j == .cause) and (after == .dual or after == .right or after == .cause);
            t.run.items[k].mask = if (prev and next) M.medi else if (prev) M.fina else if (next) M.init else M.isol;
        }
        f.compose(&t.run);
        f.join(&t.run);
        var k: usize = 0;
        for (chars[0..n], 0..) |*c, i| {
            const from = k;
            while (k < t.run.n and t.run.items[k].cluster <= i) k += 1;
            c.g = o.glyphs.n;
            const mark = uni.combining(c.cp) != .none;
            if (i > 0 and (k == from or mark)) c.part = true;
            if (k == from) continue;
            if (mark and i > 0) {
                // On the letter before: placed with it.
                continue;
            }
            // Marks that follow belong to this letter.
            var e = i + 1;
            while (e < n and uni.combining(chars[e].cp) != .none) e += 1;
            while (k < t.run.n and t.run.items[k].cluster < e) k += 1;
            c.adv = try t.placeRun(main.face, t.run.items[from..k], &.{}, s, o) + s.letter_space;
            c.n = @intCast(o.glyphs.n - c.g);
        }
        return n;
    }
    fn neighbour(chars: []const Char, k: usize, forward: bool) uni.Joining {
        var i = k;
        while (true) {
            if (forward) {
                i += 1;
                if (i >= chars.len) return .none;
            } else {
                if (i == 0) return .none;
                i -= 1;
            }
            const j = uni.joining(chars[i].cp);
            if (j != .transparent) return j;
        }
    }
    fn wantsEmoji(c: []const Char) bool {
        if (c.len == 1) return uni.isEmoji(c[0].cp);
        if (c[1].cp == uni.VS_TEXT) return false;
        for (c[1..]) |x| if (x.cp == uni.VS_EMOJI or x.cp == 0x20E3 or uni.isSkinTone(x.cp)) return true;
        return uni.isEmoji(c[0].cp) or (uni.isPictographic(c[0].cp) and c[1].cp == uni.ZWJ);
    }
    fn emoji(t: *Text, chars: []Char, s: *const Style, o: *Out) error{OutOfMemory}!bool {
        if (t.drawer()) |id| if (chars.len <= 24) {
            var cps: [24]u32 = undefined;
            for (chars, 0..) |x, k| cps[k] = x.cp;
            if (pictures.find(cps[0..chars.len])) |i| {
                _ = try o.glyphs.add(o.a, .{ .face = id, .id = i });
                chars[0].adv += s.size * pictures.wide;
                chars[0].n = 1;
                return true;
            }
        };
        const id = t.emojiFace() orelse return false;
        const f = t.face(id).?;
        const c = &chars[0];
        t.run.n = 0;
        for (chars, 0..) |x, k| {
            if (x.cp == uni.VS_EMOJI or x.cp == uni.VS_TEXT) continue;
            const g = f.font.glyphIndex(x.cp);
            if (g == 0) {
                if (uni.isInvisible(x.cp)) continue;
                return false;
            }
            _ = t.run.add(.{ .glyph = g, .cluster = @intCast(k) });
        }
        f.compose(&t.run);
        const zwj = f.font.glyphIndex(uni.ZWJ);
        var kept: usize = 0;
        for (t.run.items[0..t.run.n]) |info| if (info.glyph != zwj) {
            t.run.items[kept] = info;
            kept += 1;
        };
        t.run.n = kept;
        f.arrange(&t.run, &t.places);
        const k = s.size / f.em();
        for (t.run.items[0..t.run.n], 0..) |info, i| {
            const p = &t.places[i];
            var x = c.adv + @as(f32, @floatFromInt(p.dx)) * k;
            var y = @as(f32, @floatFromInt(p.dy)) * k;
            c.adv += @as(f32, @floatFromInt(@as(i32, f.font.advance(info.glyph)) + p.adv)) * k;
            if (p.on) |on| {
                x = t.places[on].x + @as(f32, @floatFromInt(p.dx)) * k;
                y += t.places[on].y;
            }
            p.x = x;
            p.y = y;
            _ = try o.glyphs.add(o.a, .{ .face = id, .id = info.glyph, .x = x, .y = -y });
        }
        c.n = @intCast(o.glyphs.n - c.g);
        return true;
    }

    /// The font whose emoji the app draws (emoji.sig).
    fn drawer(t: *const Text) ?u8 {
        for (t.fonts[0..t.n_fonts], 0..) |*f, i| if (f.role == .emoji and f.bytes.len == 0) return @intCast(i);
        return null;
    }
    /// Whether a glyph is a picture of the app.
    pub fn drawn(t: *const Text, g: Glyph) bool {
        const f = &t.fonts[g.face];
        return f.role == .emoji and f.bytes.len == 0;
    }

    /// Width of a text on one line, for canvas and the like.
    pub fn width(chars: []const Char) f32 {
        var w: f32 = 0;
        for (chars) |c| w += c.adv;
        return w;
    }

    // ── Pixels ──────────────────────────────────────────────────────────────

    pub const Look = packed struct(u4) { sub: u2 = 0, bold: bool = false, slant: bool = false };
    pub fn lookOf(t: *Text, id: u8, s: *const Style) Look {
        const f = &t.fonts[id];
        if (f.role == .emoji) return .{};
        return .{ .bold = s.weight >= 600 and f.weight < 600, .slant = s.italic and !f.italic };
    }
    /// The outline of a glyph as edges in a raster.
    pub fn outline(t: *Text, r: *v.Raster, id: u8, glyph: u16, size: f32, slant: bool, m: v.Mat) void {
        const f = t.face(id) orelse return;
        const k = size / f.em();
        t.path.reset();
        t.path.tol = std.math.clamp(0.15 / @max(0.01, m.maxScale()), 0.01, 10);
        f.outline(glyph, &t.path, .{ .a = k, .c = if (slant) k * 0.2 else 0, .d = -k });
        for (t.path.segs[0..t.path.count]) |q| r.line(m.apply(.{ .x = q.x0, .y = q.y0 }), m.apply(.{ .x = q.x1, .y = q.y1 }));
    }
    /// Coverage of a glyph at `px` pixels a em, its origin `sub` quarters of
    /// a pixel to the right.
    pub fn glyphMask(t: *Text, id: u8, glyph: u16, px: f32, look_: Look) ?struct { c: Cached, px: []const u8 } {
        if (px > 400) return null;
        const size: u32 = @intFromFloat(@round(px * 16));
        const key = (@as(u64, 1) << 63) | (@as(u64, @as(u4, @bitCast(look_))) << 48) | (@as(u64, id) << 40) | (@as(u64, glyph) << 20) | size;
        var i = (key *% 0x9E37_79B9_7F4A_7C15) >> 50;
        while (t.cache[i].key != 0) : (i = (i + 1) & (t.cache.len - 1)) if (t.cache[i].key == key) {
            const c = t.cache[i];
            return .{ .c = c, .px = t.pixels.region.base[c.at..][0 .. @as(usize, c.w) * c.h] };
        };
        if (t.n_cached > t.cache.len * 3 / 4 or t.pixels.used > 60 << 20) {
            t.cache = @splat(.{});
            t.n_cached = 0;
            t.pixels.reset();
            i = (key *% 0x9E37_79B9_7F4A_7C15) >> 50;
        }
        var r = v.Raster.init(t.edges);
        const sub = @as(f32, @floatFromInt(look_.sub)) / 4;
        t.outline(&r, id, glyph, px, look_.slant, v.Mat.translate(sub, 0));
        if (look_.bold) t.outline(&r, id, glyph, px, look_.slant, v.Mat.translate(sub + @max(0.6, px / 28), 0));
        const b = r.bounds();
        var c = Cached{ .key = key };
        if (!b.empty() and b.x1 - b.x0 < 2000 and b.y1 - b.y0 < 2000) {
            const w: u32 = @intCast(b.x1 - b.x0);
            const h: u32 = @intCast(b.y1 - b.y0);
            const out = t.pixels.alloc(u8, w * h) catch return null;
            @memset(out, 0);
            c = .{ .key = key, .at = @intCast(@intFromPtr(out.ptr) - @intFromPtr(t.pixels.region.base)), .w = @intCast(w), .h = @intCast(h), .left = @intCast(b.x0), .top = @intCast(b.y0) };
            var sink = Sink{ .px = out, .w = w, .x0 = b.x0, .y0 = b.y0 };
            r.fill(.nonzero, b, t.acc, &sink);
        }
        t.cache[i] = c;
        t.n_cached += 1;
        return .{ .c = c, .px = t.pixels.region.base[c.at..][0 .. @as(usize, c.w) * c.h] };
    }
    const Sink = struct {
        px: []u8,
        w: usize,
        x0: i32,
        y0: i32,
        pub fn span(s: *Sink, y: i32, x: i32, cov: []const f32) void {
            const row = s.px[@as(usize, @intCast(y - s.y0)) * s.w ..][0..s.w];
            const at: usize = @intCast(x - s.x0);
            for (cov, 0..) |c, i| if (at + i < s.w) {
                row[at + i] = @intFromFloat(std.math.clamp(c, 0, 1) * 255 + 0.5);
            };
        }
    };
    /// The colour layers of an emoji glyph.
    pub fn layers(t: *Text, id: u8, glyph: u16) ?Face.Layers {
        if (t.fonts[id].role != .emoji) return null;
        return (t.face(id) orelse return null).layers(glyph);
    }
};
