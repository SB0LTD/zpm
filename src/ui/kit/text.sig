//! The kit's text: Unicode strings measured, wrapped, drawn into a canvas
//! list, and asked about (carets, clicks, selections). Ported from Galaxy's
//! text.sig and cut loose from it.
//!
//! Faces: Inter (interface text, four weights), Source Code Pro (code; bold
//! and italic) and Rubik (Hebrew) are bundled under the Open Font License.
//! What they lack comes from the system's installed fonts (sysfonts.sig):
//! Arabic (joined), Chinese, Japanese, Korean, Thai, symbols and colour
//! emoji on Windows. A character no font has is drawn as a small box with
//! its hexadecimal number and counted (`missing`): nothing disappears.
//!
//! Not supported: the syllable shaping of the Indic scripts, Khmer, Myanmar
//! and Tibetan (their letters show in typing order, unjoined), vertical
//! text, hyphenation, and flags on Windows, whose emoji font has none (the
//! country's two letters show).
//!
//! Sizes and positions are logical pixels; glyphs are rasterised for the
//! list's scale, so text is sharp at any DPI and zoom. A line is a byte
//! range of a string, as `wrap` makes them; the string around it decides
//! its direction (UAX #9). Everything is caller-owned and fixed in size:
//! one `System` (about 30 MB, static storage) serves a thread's windows.

const std = @import("std");
const canvas = @import("canvas.sig");
const raster = @import("raster.sig");
const bidi = @import("bidi.sig");
const uni = @import("unicode.sig");
const face_mod = @import("face.sig");
const sysfonts = @import("sysfonts.sig");
const emoji_png = @import("emoji_png.sig");
const on_mac = @import("builtin").os.tag == .macos;
const Own = if (on_mac) @import("emoji_mac.sig").Table else void;
const inflate = @import("inflate");

const Face = face_mod.Face;
pub const Color = canvas.Color;
pub const unicode = uni;

pub const Error = canvas.Error || error{
    /// A bundled font did not open.
    FontsMissing,
    /// A single line of more than MAX_LINE characters.
    LineTooLong,
    /// `wrap` has more lines than the caller's array.
    TooManyLines,
    /// More selection parts than the caller's array.
    TooManySpans,
    /// Text too large to rasterise (beyond about 500 device pixels).
    GlyphTooLarge,
};

/// Characters in one laid-out line, and in one paragraph that is reordered
/// as a whole.
pub const MAX_LINE = bidi.MAX;

pub const Weight = enum(u2) { light, regular, medium, bold };

pub const Style = struct {
    size: f32 = 14,
    weight: Weight = .regular,
    /// The code face.
    mono: bool = false,
    italic: bool = false,
    /// Titles: the heading family, when one was chosen with `setFamily`.
    heading: bool = false,
    /// Text of a chat or a document: the reading family, when one was chosen.
    reading: bool = false,
    /// Extra pixels after every character.
    tracking: f32 = 0,
};

/// How one byte of a string with marks differs from the style it is drawn in.
pub const Mark = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    mono: bool = false,
    /// Struck through: for the widget that draws the line.
    strike: bool = false,
    /// One of `Marks.inks`; 0: the colour that was asked for.
    ink: u4 = 0,
};
/// Set on a System while one string is measured and drawn: its characters
/// take the mark at their first byte. All sizes stay as they are.
pub const Marks = struct {
    /// Where the string starts: other strings are not touched.
    of: [*]const u8,
    /// For its first bytes; the rest has none.
    marks: []const Mark,
    inks: [16]Color = @splat(.{ 0, 0, 0, 0 }),
};

pub const Metrics = struct {
    /// Above and below the baseline.
    ascent: f32,
    descent: f32,
    /// From one baseline to the next, as the font likes it.
    line: f32,
    cap_height: f32,
    x_height: f32,
};

/// A laid-out line: bytes [start, end) of the string. Trailing spaces belong
/// to it but do not count in `width`; a newline does not belong to it.
pub const Line = struct {
    start: usize,
    end: usize,
    width: f32,
    /// Ends its paragraph (a newline or the end of the text).
    last: bool,

    pub fn range(l: Line) [2]usize {
        return .{ l.start, l.end };
    }
};

/// Part of a line, from its left edge.
pub const Span = struct { x: f32, w: f32 };

pub const Align = enum {
    /// Left, or right for a paragraph that reads right to left.
    start,
    left,
    center,
    right,
};

const bundled = [_][]const u8{
    @embedFile("assets/fonts/InterDisplay-Light.ttf"),
    @embedFile("assets/fonts/Inter-Regular.ttf"),
    @embedFile("assets/fonts/Inter-Medium.ttf"),
    @embedFile("assets/fonts/Inter-SemiBold.ttf"),
    @embedFile("assets/fonts/Rubik-Regular.ttf"),
    @embedFile("assets/fonts/Rubik-Medium.ttf"),
    @embedFile("assets/fonts/Rubik-Bold.ttf"),
    @embedFile("assets/fonts/SourceCodePro-Regular.ttf"),
    @embedFile("assets/fonts/SourceCodePro-Bold.ttf"),
    @embedFile("assets/fonts/SourceCodePro-It.ttf"),
    @embedFile("assets/fonts/SourceCodePro-BoldIt.ttf"),
};
/// Then the user's own families: interface and headings in four weights,
/// code in two (and two free places), reading in four. After them the system's fallback fonts.
const CHOSEN: usize = bundled.len;
const SYSTEM: usize = CHOSEN + 16;
const NO_FACE: u8 = 0xFF;

/// The bundled colour emoji (Noto, Apache-2.0), for systems without an
/// emoji font. 72 x 72 PNG.
const pictures = [_]struct { cp: u32, png: []const u8 }{
    .{ .cp = 0x2328, .png = @embedFile("assets/emoji/emoji_u2328.png") },
    .{ .cp = 0x23F0, .png = @embedFile("assets/emoji/emoji_u23f0.png") },
    .{ .cp = 0x23F3, .png = @embedFile("assets/emoji/emoji_u23f3.png") },
    .{ .cp = 0x2600, .png = @embedFile("assets/emoji/emoji_u2600.png") },
    .{ .cp = 0x2615, .png = @embedFile("assets/emoji/emoji_u2615.png") },
    .{ .cp = 0x2699, .png = @embedFile("assets/emoji/emoji_u2699.png") },
    .{ .cp = 0x26A0, .png = @embedFile("assets/emoji/emoji_u26a0.png") },
    .{ .cp = 0x26A1, .png = @embedFile("assets/emoji/emoji_u26a1.png") },
    .{ .cp = 0x2705, .png = @embedFile("assets/emoji/emoji_u2705.png") },
    .{ .cp = 0x2708, .png = @embedFile("assets/emoji/emoji_u2708.png") },
    .{ .cp = 0x2709, .png = @embedFile("assets/emoji/emoji_u2709.png") },
    .{ .cp = 0x2728, .png = @embedFile("assets/emoji/emoji_u2728.png") },
    .{ .cp = 0x274C, .png = @embedFile("assets/emoji/emoji_u274c.png") },
    .{ .cp = 0x2764, .png = @embedFile("assets/emoji/emoji_u2764.png") },
    .{ .cp = 0x2B50, .png = @embedFile("assets/emoji/emoji_u2b50.png") },
    .{ .cp = 0x1F310, .png = @embedFile("assets/emoji/emoji_u1f310.png") },
    .{ .cp = 0x1F319, .png = @embedFile("assets/emoji/emoji_u1f319.png") },
    .{ .cp = 0x1F324, .png = @embedFile("assets/emoji/emoji_u1f324.png") },
    .{ .cp = 0x1F355, .png = @embedFile("assets/emoji/emoji_u1f355.png") },
    .{ .cp = 0x1F389, .png = @embedFile("assets/emoji/emoji_u1f389.png") },
    .{ .cp = 0x1F3A4, .png = @embedFile("assets/emoji/emoji_u1f3a4.png") },
    .{ .cp = 0x1F3A7, .png = @embedFile("assets/emoji/emoji_u1f3a7.png") },
    .{ .cp = 0x1F3A8, .png = @embedFile("assets/emoji/emoji_u1f3a8.png") },
    .{ .cp = 0x1F3AC, .png = @embedFile("assets/emoji/emoji_u1f3ac.png") },
    .{ .cp = 0x1F3AE, .png = @embedFile("assets/emoji/emoji_u1f3ae.png") },
    .{ .cp = 0x1F3B5, .png = @embedFile("assets/emoji/emoji_u1f3b5.png") },
    .{ .cp = 0x1F3E0, .png = @embedFile("assets/emoji/emoji_u1f3e0.png") },
    .{ .cp = 0x1F423, .png = @embedFile("assets/emoji/emoji_u1f423.png") },
    .{ .cp = 0x1F425, .png = @embedFile("assets/emoji/emoji_u1f425.png") },
    .{ .cp = 0x1F44B, .png = @embedFile("assets/emoji/emoji_u1f44b.png") },
    .{ .cp = 0x1F44D, .png = @embedFile("assets/emoji/emoji_u1f44d.png") },
    .{ .cp = 0x1F4A1, .png = @embedFile("assets/emoji/emoji_u1f4a1.png") },
    .{ .cp = 0x1F4AC, .png = @embedFile("assets/emoji/emoji_u1f4ac.png") },
    .{ .cp = 0x1F4BB, .png = @embedFile("assets/emoji/emoji_u1f4bb.png") },
    .{ .cp = 0x1F4C2, .png = @embedFile("assets/emoji/emoji_u1f4c2.png") },
    .{ .cp = 0x1F4C4, .png = @embedFile("assets/emoji/emoji_u1f4c4.png") },
    .{ .cp = 0x1F4C5, .png = @embedFile("assets/emoji/emoji_u1f4c5.png") },
    .{ .cp = 0x1F4CA, .png = @embedFile("assets/emoji/emoji_u1f4ca.png") },
    .{ .cp = 0x1F4CC, .png = @embedFile("assets/emoji/emoji_u1f4cc.png") },
    .{ .cp = 0x1F4DD, .png = @embedFile("assets/emoji/emoji_u1f4dd.png") },
    .{ .cp = 0x1F4DE, .png = @embedFile("assets/emoji/emoji_u1f4de.png") },
    .{ .cp = 0x1F4E1, .png = @embedFile("assets/emoji/emoji_u1f4e1.png") },
    .{ .cp = 0x1F4E6, .png = @embedFile("assets/emoji/emoji_u1f4e6.png") },
    .{ .cp = 0x1F4E8, .png = @embedFile("assets/emoji/emoji_u1f4e8.png") },
    .{ .cp = 0x1F4F6, .png = @embedFile("assets/emoji/emoji_u1f4f6.png") },
    .{ .cp = 0x1F4F7, .png = @embedFile("assets/emoji/emoji_u1f4f7.png") },
    .{ .cp = 0x1F4F9, .png = @embedFile("assets/emoji/emoji_u1f4f9.png") },
    .{ .cp = 0x1F4FA, .png = @embedFile("assets/emoji/emoji_u1f4fa.png") },
    .{ .cp = 0x1F507, .png = @embedFile("assets/emoji/emoji_u1f507.png") },
    .{ .cp = 0x1F508, .png = @embedFile("assets/emoji/emoji_u1f508.png") },
    .{ .cp = 0x1F509, .png = @embedFile("assets/emoji/emoji_u1f509.png") },
    .{ .cp = 0x1F50A, .png = @embedFile("assets/emoji/emoji_u1f50a.png") },
    .{ .cp = 0x1F50B, .png = @embedFile("assets/emoji/emoji_u1f50b.png") },
    .{ .cp = 0x1F50C, .png = @embedFile("assets/emoji/emoji_u1f50c.png") },
    .{ .cp = 0x1F50D, .png = @embedFile("assets/emoji/emoji_u1f50d.png") },
    .{ .cp = 0x1F511, .png = @embedFile("assets/emoji/emoji_u1f511.png") },
    .{ .cp = 0x1F512, .png = @embedFile("assets/emoji/emoji_u1f512.png") },
    .{ .cp = 0x1F513, .png = @embedFile("assets/emoji/emoji_u1f513.png") },
    .{ .cp = 0x1F517, .png = @embedFile("assets/emoji/emoji_u1f517.png") },
    .{ .cp = 0x1F5BC, .png = @embedFile("assets/emoji/emoji_u1f5bc.png") },
    .{ .cp = 0x1F5D3, .png = @embedFile("assets/emoji/emoji_u1f5d3.png") },
    .{ .cp = 0x1F5E3, .png = @embedFile("assets/emoji/emoji_u1f5e3.png") },
    .{ .cp = 0x1F605, .png = @embedFile("assets/emoji/emoji_u1f605.png") },
    .{ .cp = 0x1F60A, .png = @embedFile("assets/emoji/emoji_u1f60a.png") },
    .{ .cp = 0x1F64F, .png = @embedFile("assets/emoji/emoji_u1f64f.png") },
    .{ .cp = 0x1F680, .png = @embedFile("assets/emoji/emoji_u1f680.png") },
    .{ .cp = 0x1F697, .png = @embedFile("assets/emoji/emoji_u1f697.png") },
    .{ .cp = 0x1F6D2, .png = @embedFile("assets/emoji/emoji_u1f6d2.png") },
    .{ .cp = 0x1F6DC, .png = @embedFile("assets/emoji/emoji_u1f6dc.png") },
    .{ .cp = 0x1F914, .png = @embedFile("assets/emoji/emoji_u1f914.png") },
    .{ .cp = 0x1F98A, .png = @embedFile("assets/emoji/emoji_u1f98a.png") },
    .{ .cp = 0x1F9E0, .png = @embedFile("assets/emoji/emoji_u1f9e0.png") },
    .{ .cp = 0x1F9EE, .png = @embedFile("assets/emoji/emoji_u1f9ee.png") },
    .{ .cp = 0x1F9FE, .png = @embedFile("assets/emoji/emoji_u1f9fe.png") },
    .{ .cp = 0x1FAAB, .png = @embedFile("assets/emoji/emoji_u1faab.png") },
};
const PICTURE = emoji_png.SIDE;

pub const Family = enum(u2) { interface, heading, code, reading };
/// A font file in memory; the bytes must stay in place while it is used.
/// Where a glyph goes, in logical pixels, for writers of files: they place
/// letters themselves instead of drawing pixels.
pub const Placed = struct {
    /// Commands of the list before this one.
    after: usize,
    face: u8,
    glyph: u16,
    /// The character it stands for; 0 for further glyphs of the same one.
    cp: u32,
    x: f32,
    y: f32,
    size: f32,
    slant: bool,
    color: Color,
    clip: canvas.Rect,
    /// A space: it has no shape.
    blank: bool = false,
    /// The file of the face when it came with the kit: free to embed.
    font: ?*const Face = null,
};
pub const Sink = struct { ctx: *anyopaque, take: *const fn (ctx: *anyopaque, g: Placed) void };

pub const FontFile = struct { bytes: []const u8, index: u32 = 0 };

const Kind = enum(u2) { glyph, color, picture, box };

/// One thing to draw, relative to its character's left edge and the
/// baseline (y down), in logical pixels.
const Item = struct {
    kind: Kind,
    face: u8 = 0,
    /// A glyph, a picture's index, or a missing character.
    code: u32,
    x: f32 = 0,
    y: f32 = 0,
};

const Class = enum(u8) { text, blank, tab, hidden };

/// One user-perceived character.
const Cluster = struct {
    at: u32,
    end: u32,
    first: u32,
    n: u16,
    class: Class,
    /// Its letters read right to left.
    rtl: bool,
    adv: f32,
    /// Added between the character before it (in reading order) and this one.
    kern: f32,
    first_cp: u32,
    last_cp: u32,
    /// The face and glyph kerning looks at.
    face: u8,
    glyph: u16,
};

const Vis = struct { c: u32, x: f32, w: f32, rtl: bool };

const Pick = struct { face: u8, glyph: u16 };

const LookupEntry = struct { key: u32 = 0, face: u8 = 0, glyph: u16 = 0 };
const LOOKUPS = 8192;
const KernEntry = struct { key: u64 = 0, value: i16 = 0 };
const KERNS = 8192;

/// A rasterised glyph: where it is in the atlas and where its corner goes
/// relative to the pen.
const Cached = struct {
    key: u64 = 0,
    gen: u32 = 0,
    page: u8 = 0,
    color: bool = false,
    u: u16 = 0,
    v: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
    bx: i16 = 0,
    by: i16 = 0,
};
const CACHE = 16384;
const PROBES = 16;

const MAX_ITEMS = MAX_LINE + 4096;
/// More code points than this in one character start a new one.
const MAX_MARKS = 32;
const MAX_CELL = raster.MAX_W;

pub const System = struct {
    faces: [SYSTEM]Face,
    /// Which families `setFamily` has replaced.
    chosen: [4]bool,
    /// Signs of code that stand together may be drawn as one, where the code
    /// font has such forms. They keep their widths.
    ligatures: bool,
    /// Off: hard edges.
    smooth: bool,
    /// Counts changes of family: widths measured before are out of date.
    fonts: u32,
    system: sysfonts.Set,
    /// Set: glyphs are handed over instead of being rasterised.
    sink: ?Sink,
    marks: ?Marks,
    atlas: canvas.Atlas,
    ras: raster.Raster,
    lookups: [LOOKUPS]LookupEntry,
    kerns: [KERNS]KernEntry,
    cache: [CACHE]Cached,
    /// Tab stops, in widths of a space.
    tab_width: f32,
    /// Another language for the program's own words: given a text, what is
    /// shown for it (the same text when there is nothing else). Whatever
    /// measures, wraps and draws asks it, so that all of them agree; what a
    /// screen reader or a test is told stays as it was written.
    words: ?*const fn (str: []const u8) []const u8,
    /// The list is turned round afterwards (canvas.turnRound): a line begins
    /// at the left whatever its script, as that will be the right.
    turned: bool,
    /// How many characters were drawn as boxes, and the last of them.
    missing: u64,
    last_missing: u32,

    // The characters `shape` last laid out, in reading order.
    clusters: [MAX_LINE]Cluster,
    n_clusters: usize,
    items: [MAX_ITEMS]Item,
    n_items: usize,
    shaped: u64,
    // ... and `layout`, in the order they show.
    vis: [MAX_LINE]Vis,
    n_vis: usize,
    levels: [MAX_LINE]u8,
    cluster_levels: [MAX_LINE]u8,
    order: [MAX_LINE]u16,

    para: bidi.Paragraph,
    para_cps: [MAX_LINE]u32,
    para_at: [MAX_LINE + 1]u32,
    para_n: usize,
    para_key: ParaKey,

    run: face_mod.Run,
    places: [face_mod.MAX_RUN]face_mod.Face.Place,
    quads: [MAX_ITEMS]canvas.Glyph,
    cell: [MAX_CELL * raster.MAX_H]u8,
    pixels: [MAX_CELL * raster.MAX_H * 4]u8,
    picture: [PICTURE * PICTURE * 4]u8,
    picture_raw: [(PICTURE * 4 + 1) * PICTURE]u8,
    inflater: inflate.Inflate,
    /// The system's emoji, where it draws them itself.
    own: Own,

    const ParaKey = struct { hash: u64 = 0, len: usize = 0, dir: bidi.Direction = .auto };

    /// Make a System ready, in place (it is far too large for a stack).
    pub fn init(t: *System) Error!void {
        t.system = .{};
        if (on_mac) t.own = .{};
        t.sink = null;
        t.marks = null;
        t.chosen = @splat(false);
        t.ligatures = true;
        t.smooth = true;
        t.fonts = 0;
        t.atlas.mask_pages = @splat(.{});
        t.atlas.color_pages = @splat(.{});
        t.atlas.frame = 1;
        t.atlas.clock = 0;
        t.atlas.evictions = 0;
        @memset(&t.lookups, .{});
        @memset(&t.kerns, .{});
        @memset(&t.cache, .{});
        t.tab_width = 4;
        t.words = null;
        t.turned = false;
        t.missing = 0;
        t.last_missing = 0;
        t.n_clusters = 0;
        t.n_items = 0;
        t.shaped = 0;
        t.n_vis = 0;
        t.para_n = 0;
        t.para_key = .{};
        t.ras.path = .{};
        for (t.faces[0..bundled.len], bundled) |*f, bytes| f.* = Face.open(bytes, 0) orelse return error.FontsMissing;
    }

    /// Call once before recording a frame, after the frame before was drawn:
    /// glyphs only that frame needed may make room now.
    pub fn beginFrame(t: *System) void {
        t.atlas.beginFrame();
    }

    /// Off: only the bundled fonts, as on a system without any of ours.
    pub fn useSystemFonts(t: *System, on: bool) void {
        t.system.enabled = on;
        @memset(&t.lookups, .{});
    }

    /// Use other fonts for a family: light, regular, medium and bold, where a
    /// missing one is drawn with its neighbour. An empty list goes back to
    /// the bundled fonts. False, and nothing changed, when the regular one is
    /// missing or a file has no outlines this kit can draw.
    pub fn setFamily(t: *System, which: Family, files: []const ?FontFile) bool {
        const at = CHOSEN + 4 * @as(usize, @intFromEnum(which));
        if (files.len != 0) {
            if (files.len != 4) return false;
            const regular = files[1] orelse return false;
            var opened: [4]Face = undefined;
            for (&opened, files, 0..) |*f, maybe, i| {
                const x = maybe orelse if (i == 2 and files[3] != null and which == .code) files[3].? else regular;
                f.* = Face.open(x.bytes, x.index) orelse return false;
            }
            if (which == .code) {
                t.faces[at] = opened[1];
                t.faces[at + 1] = opened[3];
            } else @memcpy(t.faces[at..][0..4], &opened);
        }
        t.chosen[@intFromEnum(which)] = files.len != 0;
        t.forget();
        return true;
    }

    /// Soft edges (the default) or hard ones.
    pub fn setSmooth(t: *System, on: bool) void {
        if (t.smooth == on) return;
        t.smooth = on;
        t.forget();
    }

    /// Joined signs of code (the default), or each by itself.
    pub fn setLigatures(t: *System, on: bool) void {
        if (t.ligatures == on) return;
        t.ligatures = on;
        t.forget();
    }

    /// What was measured and drawn with other faces is of no use any more.
    fn forget(t: *System) void {
        t.fonts +%= 1;
        t.shaped += 1;
        t.n_clusters = 0;
        t.n_items = 0;
        t.n_vis = 0;
        t.para_n = 0;
        t.para_key = .{};
        @memset(&t.lookups, .{});
        @memset(&t.kerns, .{});
        @memset(&t.cache, .{});
    }

    // ── Faces ───────────────────────────────────────────────────────────────

    fn faceOf(t: *System, id: u8) *const Face {
        if (id < SYSTEM) return &t.faces[id];
        const i = (id - SYSTEM) / 2;
        // (only ids `pick` found are asked for, so the face is open)
        return t.system.get(i, (id - SYSTEM) % 2 == 1) orelse &t.faces[1];
    }

    fn primary(t: *const System, style: Style) u8 {
        if (style.mono) return if (t.chosen[2]) @intCast(CHOSEN + 8 + @as(usize, @intFromBool(style.weight == .bold))) else 7 + @as(u8, @intFromBool(style.weight == .bold)) + 2 * @as(u8, @intFromBool(style.italic));
        const family: usize = if (style.heading and t.chosen[1]) 4 else if (style.reading and t.chosen[3]) 12 else if (t.chosen[0]) 0 else return @intFromEnum(style.weight);
        return @intCast(CHOSEN + family + @intFromEnum(style.weight));
    }

    fn hebrew(style: Style) u8 {
        return switch (style.weight) {
            .light, .regular => 4,
            .medium => 5,
            .bold => 6,
        };
    }

    const FaceOrder = struct {
        t: *System,
        style: Style,
        step: usize = 0,

        /// The faces to try for a style, best first.
        fn next(o: *FaceOrder) ?u8 {
            while (true) {
                const s = o.step;
                o.step += 1;
                if (s == 0) return o.t.primary(o.style);
                if (s == 1) return if (o.style.mono) @intFromEnum(o.style.weight) else hebrew(o.style);
                if (s == 2) {
                    if (o.style.mono) return hebrew(o.style);
                    // The bundled face behind the user's own.
                    if (o.t.primary(o.style) >= CHOSEN) return @intFromEnum(o.style.weight);
                    continue;
                }
                const heavy = o.style.weight == .bold;
                // The system's text fonts, then its emoji font.
                const i = s - 3;
                const n = sysfonts.entries.len;
                if (i >= 2 * n) return null;
                const want: sysfonts.Role = if (i < n) .text else .emoji;
                if (sysfonts.entries[i % n].role != want) continue;
                if (o.t.system.get(i % n, heavy) == null) continue;
                return @intCast(SYSTEM + 2 * (i % n) + @intFromBool(heavy));
            }
        }
    };

    /// The face and glyph for `cp`; glyph 0 when no font has it.
    fn pick(t: *System, style: Style, cp: u32) Pick {
        const key = (@as(u32, @intFromBool(style.reading)) << 27) | (@as(u32, @intFromBool(style.heading)) << 26) | (cp << 5) | (@as(u32, @intFromEnum(style.weight)) << 3) | (@as(u32, @intFromBool(style.mono)) << 2) | (@as(u32, @intFromBool(style.italic)) << 1) | 1;
        const e = &t.lookups[(key *% 0x9E37_79B1) >> 19];
        if (e.key == key) return .{ .face = e.face, .glyph = e.glyph };
        var found = Pick{ .face = t.primary(style), .glyph = 0 };
        var o = FaceOrder{ .t = t, .style = style };
        while (o.next()) |id| {
            const g = t.faceOf(id).font.glyphIndex(cp);
            if (g != 0) {
                found = .{ .face = id, .glyph = g };
                break;
            }
        }
        e.* = .{ .key = key, .face = found.face, .glyph = found.glyph };
        return found;
    }

    fn emojiFace(t: *System) ?u8 {
        for (sysfonts.entries, 0..) |e, i| {
            if (e.role == .emoji and t.system.get(i, false) != null) return @intCast(SYSTEM + 2 * i);
        }
        return null;
    }

    /// Whether `cp` shows as itself (not as a numbered box).
    pub fn hasGlyph(t: *System, cp: u32) bool {
        return uni.isInvisible(cp) or uni.blankWidth(cp) != null or cp == '\t' or t.pick(.{}, cp).glyph != 0 or pictureOf(cp) != null;
    }

    pub fn metrics(t: *System, style: Style) Metrics {
        const f = &t.faces[t.primary(style)];
        const k = style.size / f.em();
        const asc = @as(f32, @floatFromInt(f.font.ascender)) * k;
        const desc = -@as(f32, @floatFromInt(f.font.descender)) * k;
        return .{
            .ascent = asc,
            .descent = desc,
            .line = asc + desc + @as(f32, @floatFromInt(f.font.line_gap)) * k,
            .cap_height = topOf(f, 'H', 0.7) * style.size,
            .x_height = topOf(f, 'x', 0.5) * style.size,
        };
    }

    fn topOf(f: *const Face, cp: u32, fallback: f32) f32 {
        const box = f.font.glyphBox(f.font.glyphIndex(cp)) orelse return fallback;
        return @as(f32, @floatFromInt(box[3])) / f.em();
    }

    /// The width of one column of the code face.
    pub fn monoAdvance(t: *System, style: Style) f32 {
        var s = style;
        s.mono = true;
        return t.advanceOf(t.pick(s, '0'), s.size) + s.tracking;
    }

    fn advanceOf(t: *System, p: Pick, size: f32) f32 {
        const f = t.faceOf(p.face);
        return @as(f32, @floatFromInt(f.font.advance(p.glyph))) * size / f.em();
    }

    fn kernOf(t: *System, id: u8, left: u16, right: u16) i16 {
        const key = 1 | (@as(u64, id) << 1) | (@as(u64, left) << 9) | (@as(u64, right) << 25);
        const e = &t.kerns[@intCast((key *% 0x9E37_79B9_7F4A_7C15) >> 51)];
        if (e.key != key) e.* = .{ .key = key, .value = t.faceOf(id).kerning(left, right) };
        return e.value;
    }

    // ── Shaping ─────────────────────────────────────────────────────────────

    /// Lay the characters of str[from..to] out in reading order into
    /// `clusters` and `items`. Returns how far it came: less than `to` when
    /// they do not all fit.
    fn shape(t: *System, str: []const u8, from: usize, to: usize, style: Style) usize {
        t.n_clusters = 0;
        t.n_items = 0;
        t.shaped += 1;
        const s = str[0..to];
        var at = from;
        while (at < to) {
            // (room for the longest run one step adds)
            if (t.n_clusters + face_mod.MAX_RUN > t.clusters.len or t.n_items + 2 * face_mod.MAX_RUN > t.items.len) break;
            const first = uni.decode(s, at).cp;
            var one = style;
            // (letters join only within one kind of mark)
            var reach = s;
            if (t.markAt(str, at)) |m| {
                one = marked(style, m);
                if (uni.isArabic(first)) {
                    var e = at;
                    while (e < to and std.meta.eql(t.markAt(str, e), m)) e = uni.next(s, e);
                    reach = str[0..@max(e, uni.next(s, at))];
                }
            }
            if (uni.isArabic(first)) {
                if (t.shapeArabic(reach, at, one)) |end| {
                    at = end;
                    continue;
                }
            }
            at = t.shapeCharacter(s, at, one);
        }
        if (t.ligatures) t.joinSigns();
        // Kerning, in reading order.
        for (1..@max(1, t.n_clusters)) |k| {
            const a = &t.clusters[k - 1];
            const b = &t.clusters[k];
            if (a.face != b.face or a.face == NO_FACE or a.rtl != b.rtl) continue;
            const units = if (b.rtl) t.kernOf(a.face, b.glyph, a.glyph) else t.kernOf(a.face, a.glyph, b.glyph);
            if (units != 0) b.kern = @as(f32, @floatFromInt(units)) * style.size / t.faceOf(a.face).em();
        }
        return at;
    }

    /// Signs of code next to each other, as the code font joins them. Only
    /// forms that keep one glyph for every character, as such fonts have
    /// them, and only of the same width: the columns stay.
    fn joinSigns(t: *System) void {
        var k: usize = 0;
        while (k < t.n_clusters) {
            const face = t.signAt(k) orelse {
                k += 1;
                continue;
            };
            var n: usize = 1;
            while (k + n < t.n_clusters and n < 32) : (n += 1) if (t.signAt(k + n) != face) break;
            if (n > 1) t.joinRun(k, n, face);
            k += n;
        }
    }
    /// The code face that draws character `k`, when that is a sign.
    fn signAt(t: *System, k: usize) ?u8 {
        const c = &t.clusters[k];
        if (c.face == NO_FACE or c.n != 1 or c.rtl or c.class != .text or c.first_cp != c.last_cp) return null;
        const own = c.face >= CHOSEN + 8 and c.face < CHOSEN + 10;
        if (!own and !(c.face >= 7 and c.face <= 10)) return null;
        if (c.first_cp > 0x7E or std.mem.findScalar(u8, "!#$%&*+-./:;<=>?@\\^_|~()[]{}", @intCast(c.first_cp)) == null) return null;
        return if (t.faceOf(c.face).joinsSigns()) c.face else null;
    }
    fn joinRun(t: *System, from: usize, n: usize, face: u8) void {
        const f = t.faceOf(face);
        t.run.n = 0;
        for (t.clusters[from..][0..n], 0..) |*c, k| _ = t.run.add(.{ .glyph = c.glyph, .cluster = @intCast(k) });
        f.signs(&t.run);
        if (t.run.n != n) return;
        for (t.run.items[0..n], t.clusters[from..][0..n], 0..) |x, *c, k| {
            if (x.cluster != k or f.font.advance(x.glyph) != f.font.advance(c.glyph)) return;
        }
        for (t.run.items[0..n], t.clusters[from..][0..n]) |x, *c| {
            c.glyph = x.glyph;
            t.items[c.first].code = x.glyph;
        }
    }

    fn markAt(t: *const System, str: []const u8, at: usize) ?Mark {
        const m = if (t.marks) |*x| x else return null;
        if (m.of != str.ptr) return null;
        return if (at < m.marks.len) m.marks[at] else .{};
    }
    fn marked(style: Style, m: Mark) Style {
        var s = style;
        if (m.bold) s.weight = .bold;
        if (m.italic) s.italic = true;
        if (m.mono) s.mono = true;
        return s;
    }

    fn addItem(t: *System, item: Item) void {
        t.items[t.n_items] = item;
        t.n_items += 1;
    }

    fn addCluster(t: *System, c: Cluster) void {
        t.clusters[t.n_clusters] = c;
        t.n_clusters += 1;
    }

    /// The character at `at`, whatever it is; returns its end.
    fn shapeCharacter(t: *System, s: []const u8, at: usize, style: Style) usize {
        const whole = uni.next(s, at);
        var cps: [MAX_MARKS]u32 = undefined;
        var n: usize = 0;
        var end = at;
        while (end < whole and n < MAX_MARKS) {
            const d = uni.decode(s, end);
            cps[n] = d.cp;
            n += 1;
            end += d.len;
        }
        var c = Cluster{
            .at = @intCast(at),
            .end = @intCast(end),
            .first = @intCast(t.n_items),
            .n = 0,
            .class = .text,
            .rtl = isRtlClass(cps[0]),
            .adv = 0,
            .kern = 0,
            .first_cp = cps[0],
            .last_cp = cps[n - 1],
            .face = NO_FACE,
            .glyph = 0,
        };
        t.shapeCps(&c, cps[0..n], style);
        c.n = @intCast(t.n_items - c.first);
        if (c.class != .hidden) c.adv += style.tracking;
        t.addCluster(c);
        return end;
    }

    fn shapeCps(t: *System, c: *Cluster, cps: []const u32, style: Style) void {
        const cp = cps[0];
        if (cps.len == 1) {
            if (cp == '\t') {
                c.class = .tab;
                return;
            }
            if (uni.blankWidth(cp)) |em| {
                c.class = .blank;
                const space = t.advanceOf(t.pick(style, ' '), style.size);
                c.adv = if (em == 0 or (style.mono and cp != 0x3000)) space else em * style.size;
                return;
            }
        }
        var visible: usize = 0;
        for (cps) |x| visible += @intFromBool(!uni.isInvisible(x));
        if (visible == 0) {
            c.class = .hidden;
            return;
        }
        if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) {
            for (cps) |x| if (!uni.isInvisible(x)) t.addBox(c, x, style);
            return;
        }
        if (wantsEmoji(cps) and t.shapeEmoji(c, cps, style)) return;
        // Conjoining Hangul letters: their syllable.
        var buf: [MAX_MARKS]u32 = undefined;
        var n: usize = 0;
        for (cps) |x| {
            if (uni.isInvisible(x)) continue;
            buf[n] = x;
            if (n > 0) {
                if (hangul(buf[n - 1], x)) |joined| {
                    buf[n - 1] = joined;
                    continue;
                }
            }
            n += 1;
        }
        const text = buf[0..n];
        const base = t.pick(style, text[0]);
        if (n == 1) {
            if (base.glyph == 0) return t.addBox(c, text[0], style);
            t.addItem(.{ .kind = .glyph, .face = base.face, .code = base.glyph });
            c.adv = t.advanceOf(base, style.size);
            c.face = base.face;
            c.glyph = base.glyph;
            return;
        }
        // A letter with marks: one face that has them all, so that they fit.
        if (t.faceWithAll(style, text)) |id| {
            t.run.n = 0;
            const f = t.faceOf(id);
            for (text, 0..) |x, k| _ = t.run.add(.{ .glyph = f.font.glyphIndex(x), .cluster = @intCast(k) });
            f.compose(&t.run);
            c.face = id;
            c.glyph = t.run.items[0].glyph;
            c.adv = t.placeRun(id, t.run.items[0..t.run.n], text, style);
            return;
        }
        // Otherwise each from where it is found, marks centred on the letter.
        for (text, 0..) |x, k| {
            const p = t.pick(style, x);
            if (p.glyph == 0) {
                t.addBox(c, x, style);
                continue;
            }
            const adv = t.advanceOf(p, style.size);
            const mark = k > 0 and uni.combining(x) == .mark;
            t.addItem(.{ .kind = .glyph, .face = p.face, .code = p.glyph, .x = if (mark) (c.adv - adv) / 2 else c.adv });
            if (!mark) c.adv += adv;
        }
    }

    /// The first face (in the style's order) with a glyph for every one of
    /// `cps`; null if none has.
    fn faceWithAll(t: *System, style: Style, cps: []const u32) ?u8 {
        var o = FaceOrder{ .t = t, .style = style };
        next: while (o.next()) |id| {
            const f = t.faceOf(id);
            for (cps) |cp| {
                if (f.font.glyphIndex(cp) == 0) continue :next;
            }
            return id;
        }
        return null;
    }

    /// Items for shaped glyphs that share one character: letters side by
    /// side, marks on them. Returns the width.
    fn placeRun(t: *System, id: u8, glyphs: []const face_mod.Info, cps: []const u32, style: Style) f32 {
        const f = t.faceOf(id);
        const k = style.size / f.em();
        var pen: f32 = 0;
        var base: ?struct { glyph: u16, x: f32, adv: f32 } = null;
        var last_mark: ?struct { glyph: u16, x: f32, y: f32 } = null;
        for (glyphs) |info| {
            var g = info.glyph;
            const adv = @as(f32, @floatFromInt(f.font.advance(g))) * k;
            const cp = if (info.cluster < cps.len) cps[info.cluster] else 0;
            const is_mark = base != null and (f.isMark(g) or uni.combining(cp) == .mark);
            if (!is_mark) {
                t.addItem(.{ .kind = .glyph, .face = id, .code = g, .x = pen });
                base = .{ .glyph = g, .x = pen, .adv = adv };
                last_mark = null;
                pen += adv;
                continue;
            }
            const b = base.?;
            var x = b.x + (b.adv - adv) / 2;
            var y: f32 = 0;
            var placed = false;
            if (last_mark) |m| {
                if (f.attach(m.glyph, g, true)) |d| {
                    x = m.x + @as(f32, @floatFromInt(d[0])) * k;
                    y = m.y - @as(f32, @floatFromInt(d[1])) * k;
                    placed = true;
                }
            }
            if (!placed) {
                var d = f.attach(b.glyph, g, false);
                if (d == null and cp == 0x5B8) {
                    // (Rubik places qamats only under its other number)
                    const twin = f.font.glyphIndex(0x5C7);
                    d = f.attach(b.glyph, twin, false);
                    if (d != null) g = twin;
                }
                if (d) |v| {
                    x = b.x + @as(f32, @floatFromInt(v[0])) * k;
                    y = -@as(f32, @floatFromInt(v[1])) * k;
                    placed = true;
                }
            }
            t.addItem(.{ .kind = .glyph, .face = id, .code = g, .x = x, .y = y });
            if (placed) last_mark = .{ .glyph = g, .x = x, .y = y };
        }
        return pen;
    }

    /// A run of Arabic letters from `at`, joined; returns its end, or null
    /// when no font has them (then they show one by one).
    fn shapeArabic(t: *System, s: []const u8, at: usize, style: Style) ?usize {
        const id = t.pick(style, uni.decode(s, at).cp).face;
        const f = t.faceOf(id);
        const first_cluster = t.n_clusters;
        t.run.n = 0;
        var cps: [face_mod.MAX_RUN]u32 = undefined;
        var end = at;
        var chars: usize = 0;
        while (end < s.len and chars < 160 and t.run.n + MAX_MARKS < cps.len) {
            const e = uni.next(s, end);
            const d0 = uni.decode(s, end);
            if (!uni.isArabic(d0.cp)) break;
            var i = end;
            var ok = true;
            const had = t.run.n;
            while (i < e) {
                const d = uni.decode(s, i);
                i += d.len;
                if (uni.isInvisible(d.cp) and d.cp != uni.ZWJ) continue;
                const g = f.font.glyphIndex(d.cp);
                if ((g == 0 and d.cp != uni.ZWJ) or t.run.n - had >= MAX_MARKS) {
                    ok = false;
                    break;
                }
                cps[t.run.n] = d.cp;
                _ = t.run.add(.{ .glyph = g, .cluster = @intCast(chars) });
            }
            if (!ok) {
                t.run.n = had;
                break;
            }
            t.addCluster(.{
                .at = @intCast(end),
                .end = @intCast(e),
                .first = 0,
                .n = 0,
                .class = .text,
                .rtl = true,
                .adv = 0,
                .kern = 0,
                .first_cp = d0.cp,
                .last_cp = d0.cp,
                .face = NO_FACE,
                .glyph = 0,
            });
            chars += 1;
            end = e;
        }
        if (chars == 0) return null;
        // Each letter's form, from its neighbours (marks looked through).
        const n = t.run.n;
        for (0..n) |k| {
            const j = uni.joining(cps[k]);
            if (j == .transparent or j == .none) {
                if (j == .none) t.run.items[k].mask = face_mod.Mask.isol;
                continue;
            }
            const before = neighbourJoining(cps[0..n], k, false);
            const after = neighbourJoining(cps[0..n], k, true);
            const to_prev = before == .dual or before == .cause;
            const to_next = (j == .dual or j == .cause) and (after == .dual or after == .right or after == .cause);
            t.run.items[k].mask = if (to_prev and to_next) face_mod.Mask.medi else if (to_prev) face_mod.Mask.fina else if (to_next) face_mod.Mask.init else face_mod.Mask.isol;
        }
        // (from here the marks are told by the font, not by code points)
        f.compose(&t.run);
        f.join(&t.run);
        // Back to characters; one whose glyph went into a ligature joins the
        // character that has it.
        var k: usize = 0;
        var out = first_cluster;
        for (0..chars) |ch| {
            const from = k;
            while (k < t.run.n and t.run.items[k].cluster <= ch) k += 1;
            const src = t.clusters[first_cluster + ch];
            if (k == from) {
                if (out > first_cluster) {
                    t.clusters[out - 1].end = src.end;
                    continue;
                }
            }
            var c = src;
            c.first = @intCast(t.n_items);
            c.adv = t.placeRun(id, t.run.items[from..k], &.{}, style) + style.tracking;
            c.n = @intCast(t.n_items - c.first);
            t.clusters[out] = c;
            out += 1;
        }
        t.n_clusters = out;
        return end;
    }

    fn neighbourJoining(cps: []const u32, k: usize, forward: bool) uni.Joining {
        var i = k;
        while (true) {
            if (forward) {
                i += 1;
                if (i >= cps.len) return .none;
            } else {
                if (i == 0) return .none;
                i -= 1;
            }
            const j = uni.joining(cps[i]);
            if (j != .transparent) return j;
        }
    }

    fn wantsEmoji(cps: []const u32) bool {
        if (cps.len == 1) return uni.isEmoji(cps[0]);
        if (cps[1] == uni.VS_TEXT) return false;
        for (cps[1..]) |x| {
            if (x == uni.VS_EMOJI or x == 0x20E3 or uni.isSkinTone(x)) return true;
        }
        return uni.isEmoji(cps[0]) or (uni.isPictographic(cps[0]) and cps[1] == uni.ZWJ);
    }

    /// An emoji (a sequence is one picture where the font has it).
    fn shapeEmoji(t: *System, c: *Cluster, cps: []const u32, style: Style) bool {
        if (on_mac and t.system.enabled) if (t.own.find(cps)) |i| {
            t.addItem(.{ .kind = .picture, .code = @intCast(pictures.len + i), .x = c.adv });
            c.adv += style.size * PICTURE_EM;
            return true;
        };
        const id = t.emojiFace() orelse {
            // The bundled pictures: each part of a sequence on its own.
            var any = false;
            for (cps) |x| any = any or pictureOf(x) != null;
            if (!any) return false;
            for (cps) |x| {
                if (uni.isInvisible(x) or uni.isSkinTone(x)) continue;
                if (pictureOf(x)) |i| {
                    t.addItem(.{ .kind = .picture, .code = @intCast(i), .x = c.adv });
                    c.adv += style.size * PICTURE_EM;
                } else {
                    const p = t.pick(style, x);
                    if (p.glyph == 0) {
                        t.addBox(c, x, style);
                        continue;
                    }
                    t.addItem(.{ .kind = .glyph, .face = p.face, .code = p.glyph, .x = c.adv });
                    c.adv += t.advanceOf(p, style.size);
                }
            }
            return true;
        };
        const f = t.faceOf(id);
        t.run.n = 0;
        for (cps, 0..) |x, k| {
            if (x == uni.VS_EMOJI or x == uni.VS_TEXT) continue;
            const g = f.font.glyphIndex(x);
            if (g == 0) {
                if (uni.isInvisible(x)) continue;
                return false;
            }
            _ = t.run.add(.{ .glyph = g, .cluster = @intCast(k) });
        }
        f.compose(&t.run);
        // (positioning looks through the joiners that are left)
        const zwj = f.font.glyphIndex(uni.ZWJ);
        var kept: usize = 0;
        for (t.run.items[0..t.run.n]) |info| {
            if (info.glyph == zwj) continue;
            t.run.items[kept] = info;
            kept += 1;
        }
        t.run.n = kept;
        f.arrange(&t.run, &t.places);
        const k = style.size / f.em();
        const start = c.adv;
        var right: f32 = start;
        for (t.run.items[0..t.run.n], 0..) |info, i| {
            const p = &t.places[i];
            const at = c.adv;
            c.adv += @as(f32, @floatFromInt(@as(i32, f.font.advance(info.glyph)) + p.adv)) * k;
            var x = at - start + @as(f32, @floatFromInt(p.dx)) * k;
            var y = @as(f32, @floatFromInt(p.dy)) * k;
            if (p.on) |on| {
                x = t.places[on].x + @as(f32, @floatFromInt(p.dx)) * k;
                y += t.places[on].y;
            }
            p.x = x;
            p.y = y;
            x += start;
            t.addItem(.{ .kind = if (f.layers(info.glyph) != null) .color else .glyph, .face = id, .code = info.glyph, .x = x, .y = -y });
            right = @max(right, c.adv);
        }
        c.adv = right;
        return true;
    }

    fn addBox(t: *System, c: *Cluster, cp: u32, style: Style) void {
        t.addItem(.{ .kind = .box, .code = cp, .x = c.adv });
        c.adv += boxWidth(cp) * style.size;
    }

    // ── Measuring ───────────────────────────────────────────────────────────

    /// What is shown for `str`.
    pub fn shownFor(t: *const System, str: []const u8) []const u8 {
        return if (t.words) |f| f(str) else str;
    }

    /// The width of `str` on one line.
    pub fn measure(t: *System, str_: []const u8, style: Style) f32 {
        const str = t.shownFor(str_);
        var at: usize = 0;
        var x: f32 = 0;
        while (at < str.len) {
            at = t.shape(str, at, str.len, style);
            for (t.clusters[0..t.n_clusters]) |*c| x += c.kern + t.widthAt(c, x, style);
        }
        return x;
    }

    /// A character's width at `x` (a tab's depends on it).
    fn widthAt(t: *System, c: *const Cluster, x: f32, style: Style) f32 {
        if (c.class != .tab) return c.adv;
        const stop = @max(1, t.tab_width * t.advanceOf(t.pick(style, ' '), style.size));
        return (@floor((x + 0.01) / stop) + 1) * stop - x;
    }

    /// The lines of `str` at most `max_w` wide, one after another: words
    /// move whole when they can, a longer one is cut between characters.
    /// Every newline starts a line, also at the very end. Other text calls
    /// may come in between.
    pub fn wrapper(t: *System, str: []const u8, style: Style, max_w: f32) Wrapper {
        return .{ .t = t, .str = t.shownFor(str), .style = style, .max_w = max_w };
    }

    pub const Wrapper = struct {
        t: *System,
        str: []const u8,
        style: Style,
        max_w: f32,
        pos: usize = 0,
        done: bool = false,
        para_end: usize = 0,
        fresh: bool = true,
        shaped: u64 = 0,
        shaped_to: usize = 0,
        k: usize = 0,

        pub fn next(w: *Wrapper) Error!?Line {
            if (w.done) return null;
            const t = w.t;
            if (w.fresh) {
                w.para_end = std.mem.indexOfScalarPos(u8, w.str, w.pos, '\n') orelse w.str.len;
                w.fresh = false;
                // (no count of `shape` calls is this one: nothing is shaped yet)
                w.shaped = std.math.maxInt(u64);
            }
            const start = w.pos;
            if (w.shaped != t.shaped) w.reshape(start);
            while (true) {
                var x: f32 = 0;
                var solid: f32 = 0; // without trailing blanks
                var brk: ?struct { k: usize, width: f32 } = null;
                const first = w.k;
                var k = first;
                while (k < t.n_clusters) : (k += 1) {
                    const c = &t.clusters[k];
                    if (k > first and uni.breakable(t.clusters[k - 1].last_cp, c.first_cp)) brk = .{ .k = k, .width = solid };
                    const x0 = x + if (k > first) c.kern else 0;
                    const adv = t.widthAt(c, x0, w.style);
                    if (c.class == .blank or c.class == .tab or c.class == .hidden) {
                        x = x0 + adv;
                        continue;
                    }
                    if (x0 + adv > w.max_w + 0.01 and k > first) {
                        const cut = brk orelse blk: {
                            // (leading blanks alone are no line)
                            if (solid == 0) {
                                x = x0 + adv;
                                solid = x;
                                continue;
                            }
                            break :blk @TypeOf(brk.?){ .k = k, .width = solid };
                        };
                        w.k = cut.k;
                        w.pos = t.clusters[cut.k].at;
                        return .{ .start = start, .end = w.pos, .width = cut.width, .last = false };
                    }
                    x = x0 + adv;
                    solid = x;
                }
                if (w.shaped_to < w.para_end) {
                    // The rest of a very long paragraph.
                    if (first == 0) return error.LineTooLong;
                    w.reshape(start);
                    continue;
                }
                var end = w.para_end;
                if (end > start and end < w.str.len and w.str[end - 1] == '\r') end -= 1;
                if (w.para_end == w.str.len) w.done = true else {
                    w.pos = w.para_end + 1;
                    w.fresh = true;
                }
                return .{ .start = start, .end = end, .width = solid, .last = true };
            }
        }

        fn reshape(w: *Wrapper, from: usize) void {
            w.shaped_to = w.t.shape(w.str, from, w.para_end, w.style);
            w.shaped = w.t.shaped;
            w.k = 0;
        }
    };

    /// All lines of `str` at most `max_w` wide into `out`; how many.
    pub fn wrap(t: *System, str: []const u8, style: Style, max_w: f32, out: []Line) Error!usize {
        var w = t.wrapper(str, style, max_w);
        var n: usize = 0;
        while (try w.next()) |line| {
            if (n == out.len) return error.TooManyLines;
            out[n] = line;
            n += 1;
        }
        return n;
    }

    pub const Fit = struct { len: usize, cut: bool };

    /// How much of the start of `str` fits in `max_w`, with room for "…"
    /// when it is cut. A newline cuts too.
    pub fn fit(t: *System, str_: []const u8, style: Style, max_w: f32) Fit {
        const str = t.shownFor(str_);
        const one = std.mem.indexOfScalar(u8, str, '\n') orelse str.len;
        const room = max_w - t.measure("…", style);
        var at: usize = 0;
        var x: f32 = 0;
        var keep: usize = 0;
        while (at < one) {
            at = t.shape(str, at, one, style);
            for (t.clusters[0..t.n_clusters]) |*c| {
                x += c.kern + t.widthAt(c, x, style);
                if (x <= room) keep = c.end;
                if (x > max_w + 0.01) return .{ .len = keep, .cut = true };
            }
        }
        return if (one == str.len) .{ .len = one, .cut = false } else .{ .len = keep, .cut = true };
    }

    // ── Lines as they show ──────────────────────────────────────────────────

    const Laid = struct { width: f32, rtl: bool };

    /// Whether the paragraph of `str` that holds byte `at` reads right to
    /// left: its first letter with a direction decides.
    pub fn isRtl(t: *System, str: []const u8, at: usize) bool {
        _ = t;
        const p = paragraphOf(str, at, at);
        return paragraphRtl(str[p[0]..p[1]]);
    }

    /// Lay line str[a..b] out as it shows, left to right, into `vis`.
    fn layout(t: *System, str: []const u8, line: [2]usize, style: Style) Error!Laid {
        const b = @min(line[1], str.len);
        const a = @min(line[0], b);
        if (t.shape(str, a, b, style) < b) return error.LineTooLong;
        const n = t.n_clusters;
        const p = paragraphOf(str, a, b);
        var rtl = false;
        var plain = true;
        if (needsBidi(str[p[0]..p[1]])) {
            plain = false;
            rtl = try t.resolve(str, p, a, b);
            bidi.reorder(t.cluster_levels[0..n], t.order[0..n]);
        }
        var x: f32 = 0;
        for (0..n) |k| {
            const i: usize = if (plain) k else t.order[k];
            const c = &t.clusters[i];
            const odd = !plain and t.cluster_levels[i] & 1 == 1;
            if (k > 0) {
                // The kerning kept with the later one of two neighbours.
                const j: usize = if (plain) k - 1 else t.order[k - 1];
                if (j + 1 == i) x += c.kern else if (i + 1 == j) x += t.clusters[j].kern;
            }
            if (odd) t.mirror(c, if (t.markAt(str, c.at)) |m| marked(style, m) else style);
            const w = t.widthAt(c, x, style);
            t.vis[k] = .{ .c = @intCast(i), .x = x, .w = w, .rtl = odd };
            x += w;
        }
        t.n_vis = n;
        return .{ .width = x, .rtl = rtl };
    }

    /// Brackets and the like show mirrored where text reads right to left.
    fn mirror(t: *System, c: *Cluster, style: Style) void {
        if (c.n != 1 or t.items[c.first].kind != .glyph) return;
        const m = bidi.mirrorOf(c.first_cp);
        if (m == c.first_cp) return;
        const p = t.pick(style, m);
        if (p.glyph == 0) return;
        t.items[c.first].face = p.face;
        t.items[c.first].code = p.glyph;
        c.adv = t.advanceOf(p, style.size) + style.tracking;
    }

    /// The direction levels of the shaped line [a, b) of paragraph `p`, into
    /// cluster_levels; whether the paragraph reads right to left.
    fn resolve(t: *System, str: []const u8, p: [2]usize, a: usize, b: usize) Error!bool {
        var from = p[0];
        var dir: bidi.Direction = .auto;
        if (!t.decodeParagraph(str, p[0], p[1])) {
            // Too long to resolve as a whole: the line alone, in the
            // paragraph's direction.
            dir = if (paragraphRtl(str[p[0]..p[1]])) .rtl else .ltr;
            from = a;
            if (!t.decodeParagraph(str, a, b)) return error.LineTooLong;
        }
        const n = t.para_n;
        const key = ParaKey{ .hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(t.para_cps[0..n])), .len = n, .dir = dir };
        if (n == 0 or !std.meta.eql(key, t.para_key)) {
            t.para.resolve(t.para_cps[0..n], dir);
            t.para_key = key;
        }
        var ia: usize = 0;
        while (ia < n and from + t.para_at[ia] < a) ia += 1;
        var ib = ia;
        while (ib < n and from + t.para_at[ib] < b) ib += 1;
        t.para.lineLevels(ia, ib, t.levels[0 .. ib - ia]);
        var i = ia;
        for (t.clusters[0..t.n_clusters], t.cluster_levels[0..t.n_clusters]) |c, *level| {
            while (i < ib and from + t.para_at[i] < c.at) i += 1;
            level.* = if (i < ib) t.levels[i - ia] else t.para.level;
        }
        return t.para.rtl();
    }

    /// The code points of str[from..to] and where they start (from `from`);
    /// false when there are too many.
    fn decodeParagraph(t: *System, str: []const u8, from: usize, to: usize) bool {
        var at = from;
        var n: usize = 0;
        while (at < to) {
            if (n == t.para_cps.len) return false;
            const d = uni.decode(str[0..to], at);
            t.para_cps[n] = d.cp;
            t.para_at[n] = @intCast(at - from);
            n += 1;
            at += d.len;
        }
        t.para_n = n;
        return true;
    }

    /// The width of a line as drawn, trailing spaces included.
    pub fn lineWidth(t: *System, str: []const u8, line: [2]usize, style: Style) Error!f32 {
        return (try t.layout(str, line, style)).width;
    }

    // ── Drawing ─────────────────────────────────────────────────────────────

    /// Draw `str` as one line from `x`, its baseline at `baseline`; returns
    /// its width.
    pub fn draw(t: *System, l: *canvas.List, x: f32, baseline: f32, str_: []const u8, style: Style, color: Color) Error!f32 {
        const str = t.shownFor(str_);
        return t.drawLine(l, x, baseline, str, .{ 0, str.len }, style, color);
    }

    /// Draw line `line` of `str` from `x`; returns its width.
    pub fn drawLine(t: *System, l: *canvas.List, x: f32, baseline: f32, str_: []const u8, line_: [2]usize, style: Style, color: Color) Error!f32 {
        const str = t.shownFor(str_);
        // (a line comes from `wrap`, which saw the same text)
        const line = [2]usize{ @min(line_[0], str.len), @min(line_[1], str.len) };
        const laid = try t.layout(str, line, style);
        try t.render(l, x, baseline, str, style, color);
        return laid.width;
    }

    /// Where a line starts when it is aligned in [x, x + w]: pass it to
    /// drawLine, and add it to carets, selections and clicks.
    pub fn lineX(t: *System, str_: []const u8, line: Line, style: Style, x: f32, w: f32, how: Align) Error!f32 {
        const str = t.shownFor(str_);
        const laid = try t.layout(str, line.range(), style);
        // Trailing blanks hang outside: on the right, or on the left of a
        // right-to-left line.
        const hang = laid.width - line.width;
        const left = x - if (laid.rtl) hang else 0;
        return switch (how) {
            .left => left,
            .start => if (t.turned) left else if (laid.rtl) x + w - laid.width else x,
            .center => left + (w - line.width) / 2,
            .right => left + w - line.width,
        };
    }

    /// Draw wrapped lines under one another, the first baseline at `y`, each
    /// `line_h` below the last. Lines outside the clip cost nothing.
    pub fn drawLines(t: *System, l: *canvas.List, x: f32, w: f32, y: f32, line_h: f32, str: []const u8, lines: []const Line, style: Style, color: Color, how: Align) Error!void {
        const clip = l.clipRect();
        for (lines, 0..) |line, i| {
            const base = y + line_h * @as(f32, @floatFromInt(i));
            if (base + style.size < clip.y or base - style.size * 1.3 > clip.bottom()) continue;
            _ = try t.drawLine(l, try t.lineX(str, line, style, x, w, how), base, str, line.range(), style, color);
        }
    }

    /// One line of `str` inside `r`, centred from top to bottom, cut with
    /// "…" when it is too wide.
    pub fn label(t: *System, l: *canvas.List, r: canvas.Rect, str_: []const u8, style: Style, color: Color, how: Align) Error!void {
        const str = t.shownFor(str_);
        const m = t.metrics(style);
        const base = r.y + (r.h + m.cap_height) / 2;
        const f = t.fit(str, style, r.w);
        const line = [2]usize{ 0, f.len };
        const laid = try t.layout(str, line, style);
        const dots = if (f.cut) t.measure("…", style) else 0;
        const w = laid.width + dots;
        const x = switch (how) {
            .left => r.x,
            .start => if (laid.rtl and !t.turned) r.right() - w else r.x,
            .center => r.x + (r.w - w) / 2,
            .right => r.right() - w,
        };
        // (the dots stay at the end of the words)
        const own = f.cut and l.enterIsland(x, w);
        defer l.leaveIsland(own);
        _ = try t.drawLine(l, if (laid.rtl) x + dots else x, base, str, line, style, color);
        if (f.cut) _ = try t.draw(l, if (laid.rtl) x else x + laid.width, base, "…", style, color);
    }

    /// Record the laid-out line at (x, baseline).
    fn render(t: *System, l: *canvas.List, x: f32, baseline: f32, str: []const u8, style: Style, color: Color) Error!void {
        const s = l.scale;
        const clip = l.clipRect();
        const slack = style.size * 2;
        if (baseline + slack < clip.y or baseline - slack > clip.bottom()) return;
        if (t.sink) |sink| return t.hand(sink, l, x, baseline, style, color);
        var n: usize = 0;
        var ink: u4 = 0;
        for (t.vis[0..t.n_vis]) |v| {
            const c = &t.clusters[v.c];
            if (c.n == 0) continue;
            var one = style;
            if (t.markAt(str, c.at)) |m| {
                one = marked(style, m);
                if (m.ink != ink) {
                    if (n > 0) try l.glyphRun(t.quads[0..n], if (ink == 0) color else t.marks.?.inks[ink]);
                    n = 0;
                    ink = m.ink;
                }
            }
            const left = x + v.x;
            if (left + v.w + slack < clip.x or left - slack > clip.right()) continue;
            for (t.items[c.first..][0..c.n]) |item| {
                if (item.kind == .box) {
                    t.missing += 1;
                    t.last_missing = item.code;
                }
                const px = (left + item.x) * s;
                const whole = @floor(px + 0.125);
                const color_item = item.kind == .color or item.kind == .picture;
                const sub: u2 = if (color_item) 0 else @intFromFloat(std.math.clamp((px + 0.125 - whole) * 4, 0, 3));
                const e = try t.glyph(item, one, style.size * s, sub);
                if (e.w == 0) continue;
                const corner = if (color_item) @round(px) else whole;
                t.quads[n] = .{
                    .x = @as(i32, @intFromFloat(std.math.clamp(corner, -1e6, 1e6))) + e.bx,
                    .y = @as(i32, @intFromFloat(std.math.clamp(@round((baseline + item.y) * s), -1e6, 1e6))) + e.by,
                    .u = e.u,
                    .v = e.v,
                    .w = e.w,
                    .h = e.h,
                    .gen = e.gen,
                    .page = e.page,
                    .color = e.color,
                };
                n += 1;
            }
        }
        try l.glyphRun(t.quads[0..n], if (ink == 0) color else t.marks.?.inks[ink]);
    }

    fn hand(t: *System, sink: Sink, l: *canvas.List, x: f32, baseline: f32, style: Style, color: Color) void {
        const of = struct {
            fn font(s: *System, id: u8) ?*const Face {
                if (id >= bundled.len or s.faces[id].font.data.ptr != bundled[id].ptr) return null;
                return &s.faces[id];
            }
        }.font;
        var one: Placed = .{ .after = l.n_cmds, .face = 0, .glyph = 0, .cp = 0, .x = 0, .y = baseline, .size = style.size, .slant = style.italic, .color = color, .clip = l.clipRect() };
        for (t.vis[0..t.n_vis]) |v| {
            const c = &t.clusters[v.c];
            if (c.n == 0) {
                const p = t.pick(style, ' ');
                one.face = p.face;
                one.glyph = p.glyph;
                one.cp = ' ';
                one.x = x + v.x;
                one.y = baseline;
                one.blank = true;
                one.font = of(t, p.face);
                sink.take(sink.ctx, one);
                one.blank = false;
                continue;
            }
            for (t.items[c.first..][0..c.n], 0..) |item, k| {
                if (item.kind != .glyph and item.kind != .color) continue;
                one.face = item.face;
                one.glyph = @intCast(item.code);
                one.cp = if (k == 0) c.first_cp else 0;
                one.x = x + v.x + item.x;
                one.y = baseline + item.y;
                one.font = of(t, item.face);
                one.slant = style.italic and !(item.face >= 9 and item.face <= 10);
                sink.take(sink.ctx, one);
            }
        }
    }
    /// The shape of a glyph that was handed over, for one that can not be
    /// embedded: at `size` pixels, y down, from (0, 0).
    pub fn shapeOf(t: *System, face: u8, id: u16, size: f32, slant: bool) *const raster.Path {
        const path = &t.ras.path;
        path.reset();
        const f = t.faceOf(face);
        const k = size / f.em();
        f.outline(id, path, .{ .a = k, .c = if (slant) k * 0.2 else 0, .d = -k });
        return path;
    }

    // ── Rasterising ─────────────────────────────────────────────────────────

    /// The rasterised form of an item at `px` device pixels to the em.
    fn glyph(t: *System, item: Item, style: Style, px: f32, sub: u2) Error!Cached {
        if (!(px > 0) or px > 4000) return error.GlyphTooLarge;
        // Sizes in eighths of a pixel: what is drawn is what the key says.
        const size_q: u16 = @intFromFloat(@max(1, @round(px * 8)));
        const size = @as(f32, @floatFromInt(size_q)) / 8;
        const slant = style.italic and item.kind == .glyph and !(item.face >= 9 and item.face <= 10);
        const key: u64 = 1 | (@as(u64, @intFromEnum(item.kind)) << 1) | (@as(u64, item.face) << 3) | (@as(u64, item.code & 0x1F_FFFF) << 11) |
            (@as(u64, size_q) << 32) | (@as(u64, sub) << 48) | (@as(u64, @intFromBool(slant)) << 50);
        const home: usize = @intCast((key *% 0x9E37_79B9_7F4A_7C15) >> 50);
        var free: ?usize = null;
        for (0..PROBES) |k| {
            const i = (home + k) % CACHE;
            const e = &t.cache[i];
            if (e.key == key) {
                if (e.w == 0) return e.*;
                if (t.atlas.alive(e.color, e.page, e.gen)) {
                    t.atlas.pageOf(e.color, e.page).last_used = t.atlas.frame;
                    return e.*;
                }
                free = i;
                break;
            }
            if (free == null and (e.key == 0 or (e.w != 0 and !t.atlas.alive(e.color, e.page, e.gen)))) free = i;
            if (e.key == 0) break;
        }
        var made = try t.rasterise(item, size, @as(f32, @floatFromInt(sub)) * 0.25, slant);
        made.key = key;
        t.cache[free orelse home] = made;
        return made;
    }

    fn rasterise(t: *System, item: Item, size: f32, dx: f32, slant: bool) Error!Cached {
        const path = &t.ras.path;
        path.reset();
        switch (item.kind) {
            .glyph => {
                const f = t.faceOf(item.face);
                const k = size / f.em();
                f.outline(@intCast(item.code), path, .{ .a = k, .c = if (slant) k * 0.2 else 0, .d = -k, .tx = dx });
            },
            .box => t.outlineBox(item.code, size, dx),
            .color => return t.rasteriseColor(item, size),
            .picture => return t.rasterisePicture(item.code, size),
        }
        const b = boundsOf(path) orelse return .{};
        if (b.w > raster.MAX_W or b.h > raster.MAX_H) return error.GlyphTooLarge;
        shift(path, b);
        t.ras.mask(t.cell[0 .. b.w * b.h], b.w, b.h) catch return error.GlyphTooLarge;
        if (!t.smooth) for (t.cell[0 .. b.w * b.h]) |*c| {
            c.* = if (c.* >= 112) 255 else 0;
        };
        const slot = try t.atlas.alloc(false, b.w, b.h);
        t.atlas.write(false, slot, b.w, b.h, t.cell[0 .. b.w * b.h]);
        return cachedAt(slot, b, false);
    }

    fn rasteriseColor(t: *System, item: Item, size: f32) Error!Cached {
        const f = t.faceOf(item.face);
        const k = size / f.em();
        const xf = raster.Transform{ .a = k, .d = -k };
        const path = &t.ras.path;
        // What all layers cover together.
        var layers = f.layers(@intCast(item.code)) orelse return .{};
        while (layers.next()) |layer| f.outline(layer.glyph, path, xf);
        var b: ?Bounds = null;
        if (path.overflow) {
            // (more outline than a path holds: layer by layer)
            layers = f.layers(@intCast(item.code)).?;
            while (layers.next()) |layer| {
                path.reset();
                f.outline(layer.glyph, path, xf);
                b = unite(b, boundsOf(path));
            }
        } else b = boundsOf(path);
        const box = b orelse return .{};
        if (box.w > MAX_CELL or box.h > raster.MAX_H) return error.GlyphTooLarge;
        const n = @as(usize, box.w) * box.h;
        const px = t.pixels[0 .. n * 4];
        @memset(px, 0);
        layers = f.layers(@intCast(item.code)).?;
        while (layers.next()) |layer| {
            path.reset();
            f.outline(layer.glyph, path, xf);
            if (path.count == 0) continue;
            shift(path, box);
            t.ras.mask(t.cell[0..n], box.w, box.h) catch return error.GlyphTooLarge;
            const c = layer.color orelse [4]u8{ 230, 230, 235, 255 };
            for (t.cell[0..n], 0..) |cov, i| {
                if (cov == 0) continue;
                const a = @as(u32, cov) * c[3] / 255;
                const o = px[i * 4 ..][0..4];
                for (0..3) |ch| o[ch] = @intCast((@as(u32, c[ch]) * a + @as(u32, o[ch]) * (255 - a) + 127) / 255);
                o[3] = @intCast(a + (@as(u32, o[3]) * (255 - a) + 127) / 255);
            }
        }
        const slot = try t.atlas.alloc(true, box.w, box.h);
        t.atlas.write(true, slot, box.w, box.h, px);
        return cachedAt(slot, box, true);
    }

    fn rasterisePicture(t: *System, index: u32, size: f32) Error!Cached {
        const side: u32 = @intFromFloat(std.math.clamp(@round(size * PICTURE_EM * 0.94), 1, raster.MAX_H));
        if (on_mac and index >= pictures.len) {
            if (!t.own.draw(index - pictures.len, PICTURE, &t.picture)) return error.BadImage;
        } else emoji_png.decode(pictures[index].png, &t.inflater, &t.picture_raw, &t.picture) catch return error.BadImage;
        const w: f32 = PICTURE;
        const step = w / @as(f32, @floatFromInt(side));
        const taps: usize = @intFromFloat(@max(1, @ceil(step)));
        for (0..side) |y| {
            for (0..side) |x| {
                // The average of a few points inside the pixel.
                var sum = [4]f32{ 0, 0, 0, 0 };
                for (0..taps) |j| for (0..taps) |i| {
                    const fx = (@as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(taps))) * step;
                    const fy = (@as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(j)) + 0.5) / @as(f32, @floatFromInt(taps))) * step;
                    const sx: usize = @intFromFloat(@min(fx, w - 1));
                    const sy: usize = @intFromFloat(@min(fy, w - 1));
                    const p = t.picture[(sy * PICTURE + sx) * 4 ..][0..4];
                    const a = @as(f32, @floatFromInt(p[3])) / 255;
                    for (0..3) |c| sum[c] += @as(f32, @floatFromInt(p[c])) * a;
                    sum[3] += @floatFromInt(p[3]);
                };
                const o = t.pixels[(y * side + x) * 4 ..][0..4];
                for (o, sum) |*v, total| v.* = @intFromFloat(total / @as(f32, @floatFromInt(taps * taps)) + 0.5);
            }
        }
        const slot = try t.atlas.alloc(true, side, side);
        t.atlas.write(true, slot, side, side, t.pixels[0 .. @as(usize, side) * side * 4]);
        const by = -@round(size * PICTURE_EM * 0.8);
        return cachedAt(slot, .{ .x = @intFromFloat(@round(size * PICTURE_EM * 0.03)), .y = @intFromFloat(by), .w = side, .h = side }, true);
    }

    /// The stand-in for a character without a glyph: a frame with its
    /// number, two rows of digits.
    fn outlineBox(t: *System, cp: u32, size: f32, dx: f32) void {
        const path = &t.ras.path;
        const w = (boxWidth(cp) - 0.1) * size;
        const line = @max(1, size * 0.06);
        const x0 = dx + 0.05 * size;
        const top = -0.74 * size;
        const h = 0.88 * size;
        frame(path, x0, top, w, h, false);
        frame(path, x0 + line, top + line, w - 2 * line, h - 2 * line, true);
        const digits: usize = if (cp > 0xFFFF) 6 else 4;
        const f = &t.faces[8];
        const em = size * 0.42;
        const k = em / f.em();
        const cols = digits / 2;
        const step = (w - 2 * line) / @as(f32, @floatFromInt(cols));
        const adv = @as(f32, @floatFromInt(f.font.advance(f.font.glyphIndex('0')))) * k;
        for (0..digits) |i| {
            const d = (cp >> @intCast(4 * (digits - 1 - i))) & 15;
            const g = f.font.glyphIndex("0123456789ABCDEF"[d]);
            const col: f32 = @floatFromInt(i % cols);
            const y = top + h * @as(f32, if (i < cols) 0.45 else 0.86);
            f.outline(g, path, .{ .a = k, .d = -k, .tx = x0 + line + step * col + (step - adv) / 2, .ty = y });
        }
    }

    // ── Carets, clicks, selections ──────────────────────────────────────────
    // A caret is a byte offset. On screen it sits just after the character
    // before it: on that character's right when it reads left to right, on
    // its left when it reads right to left, so it stays by what was typed.

    /// The x of the caret at byte `at`, from the line's left edge.
    pub fn caretX(t: *System, str: []const u8, line: [2]usize, at: usize, style: Style) Error!f32 {
        const laid = try t.layout(str, line, style);
        return t.edge(at, laid);
    }

    fn edge(t: *const System, at: usize, laid: Laid) f32 {
        const vis = t.vis[0..t.n_vis];
        var pos = at;
        var hops: usize = 0;
        next: while (hops < 16) : (hops += 1) {
            for (vis) |v| {
                const c = &t.clusters[v.c];
                if (c.end != pos) continue;
                if (c.class == .hidden and c.at > 0) {
                    // (nothing to see: beside the character before)
                    for (vis) |o| {
                        if (t.clusters[o.c].end == c.at) {
                            pos = c.at;
                            continue :next;
                        }
                    }
                }
                return if (v.rtl) v.x else v.x + v.w;
            }
            break;
        }
        for (vis) |v| {
            const c = &t.clusters[v.c];
            if (c.at == pos) return if (v.rtl) v.x + v.w else v.x;
            if (c.at < pos and pos < c.end) {
                // Inside a ligature or a sequence: part of the way.
                const part = @as(f32, @floatFromInt(pos - c.at)) / @as(f32, @floatFromInt(c.end - c.at));
                return v.x + v.w * if (v.rtl) 1 - part else part;
            }
        }
        // (not on this line: its end)
        return if (laid.rtl) 0 else laid.width;
    }

    /// Every caret position of the laid-out line, k from 0 to n_vis: the
    /// line's start, then the end of each character in reading order. Null:
    /// no position (a hidden character).
    fn position(t: *const System, line: [2]usize, k: usize) ?usize {
        if (k == 0) return line[0];
        const c = &t.clusters[k - 1];
        return if (c.class == .hidden) null else c.end;
    }

    /// The caret position nearest to `x` (from the line's left edge): where
    /// a click puts it.
    pub fn hitTest(t: *System, str: []const u8, line: [2]usize, x: f32, style: Style) Error!usize {
        const laid = try t.layout(str, line, style);
        // The x of every position: a character's trailing edge.
        var best = line[0];
        var best_d = @abs(t.edge(line[0], laid) - x);
        for (t.vis[0..t.n_vis]) |v| {
            const c = &t.clusters[v.c];
            if (c.class == .hidden) continue;
            const d = @abs((if (v.rtl) v.x else v.x + v.w) - x);
            if (d < best_d or (d == best_d and c.end < best)) {
                best = c.end;
                best_d = d;
            }
        }
        // Where the direction turns, the place before the turn has a second
        // edge: at the first letter of the part that turns.
        for (t.vis[0..t.n_vis], 0..) |v, i| {
            const c = &t.clusters[v.c];
            if (c.class == .hidden or v.c == 0) continue;
            const before = if (!v.rtl) (if (i > 0) i - 1 else null) else if (i + 1 < t.n_vis) i + 1 else null;
            if (before) |k| if (t.vis[k].c + 1 == v.c and t.vis[k].rtl == v.rtl) continue;
            const d = @abs((if (v.rtl) v.x + v.w else v.x) - x);
            if (d < best_d - 0.01) {
                best = c.at;
                best_d = d;
            }
        }
        return best;
    }

    pub const Side = enum { left, right };

    /// Left and Right as the line shows it, across changes of direction
    /// too. Stays where it is at the line's edge.
    pub fn caretStep(t: *System, str: []const u8, line: [2]usize, at: usize, side: Side, style: Style) Error!usize {
        const laid = try t.layout(str, line, style);
        const here = t.edge(at, laid);
        var best = at;
        var best_d: f32 = std.math.floatMax(f32);
        for (0..t.n_vis + 1) |k| {
            const pos = t.position(line, k) orelse continue;
            if (pos == at) continue;
            const x = if (k == 0) t.edge(pos, laid) else blk: {
                const v = t.visOf(k - 1);
                break :blk if (v.rtl) v.x else v.x + v.w;
            };
            const d = if (side == .left) here - x else x - here;
            if (d <= 0.001) continue;
            if (d < best_d - 0.001 or (d < best_d + 0.001 and gap(pos, at) < gap(best, at))) {
                best = pos;
                best_d = d;
            }
        }
        return best;
    }

    /// Where the k-th character in reading order shows.
    fn visOf(t: *const System, k: usize) Vis {
        // (a line without reordering: the same place)
        if (t.vis[k].c == k) return t.vis[k];
        for (t.vis[0..t.n_vis]) |v| {
            if (v.c == k) return v;
        }
        unreachable;
    }

    /// The parts of a line that bytes [a, b) cover, left to right: several
    /// when directions mix. Characters count when any of their bytes do.
    pub fn selection(t: *System, str: []const u8, line: [2]usize, a: usize, b: usize, style: Style, out: []Span) Error!usize {
        _ = try t.layout(str, line, style);
        var n: usize = 0;
        for (t.vis[0..t.n_vis]) |v| {
            const c = &t.clusters[v.c];
            if (c.at >= b or c.end <= a or v.w <= 0) continue;
            if (n > 0 and @abs(out[n - 1].x + out[n - 1].w - v.x) < 0.75) {
                out[n - 1].w = v.x + v.w - out[n - 1].x;
                continue;
            }
            if (n == out.len) return error.TooManySpans;
            out[n] = .{ .x = v.x, .w = v.w };
            n += 1;
        }
        return n;
    }
};

const PICTURE_EM: f32 = 1.25;

fn pictureOf(cp: u32) ?usize {
    for (pictures, 0..) |p, i| {
        if (p.cp == cp) return i;
    }
    return null;
}

fn boxWidth(cp: u32) f32 {
    return if (cp > 0xFFFF) 0.98 else 0.74;
}

fn gap(a: usize, b: usize) usize {
    return if (a > b) a - b else b - a;
}

fn hangul(a: u32, b: u32) ?u32 {
    if (a >= 0x1100 and a <= 0x1112 and b >= 0x1161 and b <= 0x1175) return 0xAC00 + ((a - 0x1100) * 21 + (b - 0x1161)) * 28;
    if (a >= 0xAC00 and a <= 0xD7A3 and (a - 0xAC00) % 28 == 0 and b >= 0x11A8 and b <= 0x11C2) return a + (b - 0x11A7);
    return null;
}

fn isRtlClass(cp: u32) bool {
    if (cp < 0x590) return false;
    return switch (bidi.classOf(cp)) {
        .R, .AL => true,
        else => false,
    };
}

/// The bounds of the paragraph around str[a..b].
fn paragraphOf(str: []const u8, a: usize, b: usize) [2]usize {
    const from = if (std.mem.lastIndexOfScalar(u8, str[0..@min(a, str.len)], '\n')) |i| i + 1 else 0;
    const to = std.mem.indexOfScalarPos(u8, str, @min(b, str.len), '\n') orelse str.len;
    return .{ from, to };
}

/// Whether anything in `s` could make it read other than left to right.
fn needsBidi(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        // Lead bytes below U+0590's cannot.
        if (s[i] < 0xD6) {
            i += 1;
            continue;
        }
        const d = uni.decode(s, i);
        i += d.len;
        switch (d.cp) {
            0x0590...0x08FF, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFB1D...0xFDFF, 0xFE70...0xFEFE, 0x10800...0x10FFF, 0x1E800...0x1EFFF => return true,
            else => {},
        }
    }
    return false;
}

/// Rules P2 and P3: the first strong character outside isolates decides.
fn paragraphRtl(s: []const u8) bool {
    var i: usize = 0;
    var depth: usize = 0;
    while (i < s.len) {
        const d = uni.decode(s, i);
        i += d.len;
        switch (bidi.classOf(d.cp)) {
            .L => if (depth == 0) return false,
            .R, .AL => if (depth == 0) return true,
            .LRI, .RLI, .FSI => depth += 1,
            .PDI => depth -|= 1,
            else => {},
        }
    }
    return false;
}

const Bounds = struct { x: i32, y: i32, w: u32, h: u32 };

fn boundsOf(path: *const raster.Path) ?Bounds {
    if (path.count == 0) return null;
    var x0: f32 = 1e6;
    var y0: f32 = 1e6;
    var x1: f32 = -1e6;
    var y1: f32 = -1e6;
    for (path.segs[0..path.count]) |g| {
        x0 = @min(x0, @min(g.x0, g.x1));
        y0 = @min(y0, @min(g.y0, g.y1));
        x1 = @max(x1, @max(g.x0, g.x1));
        y1 = @max(y1, @max(g.y0, g.y1));
    }
    if (x1 < x0 or y1 < y0) return null;
    const ax: i32 = @intFromFloat(@floor(x0));
    const ay: i32 = @intFromFloat(@floor(y0));
    return .{
        .x = ax,
        .y = ay,
        .w = @intCast(@max(1, @as(i32, @intFromFloat(@ceil(x1))) - ax)),
        .h = @intCast(@max(1, @as(i32, @intFromFloat(@ceil(y1))) - ay)),
    };
}

fn unite(a: ?Bounds, b: ?Bounds) ?Bounds {
    const p = a orelse return b;
    const q = b orelse return a;
    const x = @min(p.x, q.x);
    const y = @min(p.y, q.y);
    return .{
        .x = x,
        .y = y,
        .w = @intCast(@max(p.x + @as(i32, @intCast(p.w)), q.x + @as(i32, @intCast(q.w))) - x),
        .h = @intCast(@max(p.y + @as(i32, @intCast(p.h)), q.y + @as(i32, @intCast(q.h))) - y),
    };
}

/// Move a path so that `b`'s corner is the origin.
fn shift(path: *raster.Path, b: Bounds) void {
    const dx: f32 = @floatFromInt(b.x);
    const dy: f32 = @floatFromInt(b.y);
    for (path.segs[0..path.count]) |*g| {
        g.x0 -= dx;
        g.x1 -= dx;
        g.y0 -= dy;
        g.y1 -= dy;
    }
}

fn cachedAt(slot: canvas.Slot, b: Bounds, color: bool) Cached {
    return .{ .gen = slot.gen, .page = slot.page, .color = color, .u = slot.u, .v = slot.v, .w = @intCast(b.w), .h = @intCast(b.h), .bx = @intCast(b.x), .by = @intCast(b.y) };
}

/// A rectangle's outline, one way round or (to cut a hole) the other.
fn frame(path: *raster.Path, x: f32, y: f32, w: f32, h: f32, hole: bool) void {
    path.moveTo(x, y);
    if (hole) {
        path.lineTo(x, y + h);
        path.lineTo(x + w, y + h);
        path.lineTo(x + w, y);
    } else {
        path.lineTo(x + w, y);
        path.lineTo(x + w, y + h);
        path.lineTo(x, y + h);
    }
    path.close();
}
