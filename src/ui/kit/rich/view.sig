//! Draws a laid-out message (`document.Layout`) into a canvas list with the
//! kit's text, and says what in it can be used.
//!
//! `Fonts` connects the layout to `text.System`: pass `measure()` to
//! `Layout.update`. `draw` records what shows inside the list's clip, and
//! fills an `Output` with elements: buttons, links, check boxes, pictures,
//! scroll bars, each with an id, a role, a label and its box on the canvas.
//! Nothing here acts: copying, opening and scrolling are the caller's, who
//! finds the block or link in the element, changes the layout's `overrides`
//! or a region's `scroll_x`, and draws again.
//!
//! Ids stay the same while a message grows. All storage is the caller's; an
//! `Output` that is full is an error.

const std = @import("std");
const canvas = @import("../canvas.sig");
const text = @import("../text.sig");
const glass = @import("../glass.sig");
const bidi = @import("../bidi.sig");
const uni = @import("../unicode.sig");
const sysfonts = @import("../sysfonts.sig");
const md = @import("markdown.sig");
const dl = @import("document.sig");
const math = @import("math.sig");
const hl = @import("highlight.sig");
const signs = @import("signs.sig");

const Color = canvas.Color;
const Rect = canvas.Rect;
const Vec2 = canvas.Vec2;
const alpha = canvas.withAlpha;
const NONE = md.NONE;

pub const Error = text.Error || error{
    /// More elements, or more of their text, than the `Output` holds.
    OutputFull,
};

// ── Measuring ────────────────────────────────────────────────────────────

/// A picture the message links to.
pub const Picture = union(enum) {
    loading,
    /// Not shown, and why ("Blocked", "Not found").
    failed: []const u8,
    /// Its size in logical pixels. Large pictures are drawn smaller: hand in
    /// one that was shrunk with `canvas.shrink`.
    ready: struct { id: canvas.ImageId, w: f32, h: f32 },
};
pub const Pictures = struct {
    ctx: *anyopaque,
    /// `link` is an index into `doc.links`.
    get: *const fn (ctx: *anyopaque, link: u32) Picture,
};

/// How a mathematical character is drawn.
const Shape = struct {
    how: enum { glyph, sign, integrals },
    /// What to draw, and in which style (its size is not set).
    cp: u21,
    style: text.Style = .{},
    /// In em.
    advance: f32,
    ascent: f32,
    descent: f32,
};
const ShapeSlot = struct { key: u32 = 0, shape: Shape = undefined };

/// The kit's text as the layout wants it. Measuring cannot return an error;
/// what goes wrong is kept in `failed`, and an estimate is used.
pub const Fonts = struct {
    sys: *text.System,
    pictures: ?Pictures = null,
    /// The first error since it was last cleared, and how many there were.
    failed: ?text.Error = null,
    failures: u32 = 0,
    /// Height of the minus sign over the baseline, in em.
    axis: f32 = 0.35,
    /// A text with a direction mark before it.
    marked: [8192]u8 = undefined,
    shapes: [512]ShapeSlot = @splat(.{}),

    pub fn init(sys: *text.System) Fonts {
        var f: Fonts = .{ .sys = sys };
        const face = &sys.faces[1];
        if (face.font.glyphBox(face.font.glyphIndex('+'))) |b|
            f.axis = @as(f32, @floatFromInt(@as(i32, b[1]) + b[3])) / 2 / face.em();
        return f;
    }

    pub fn measure(f: *Fonts) dl.Measure {
        return .{
            .ctx = f,
            .width = width,
            .metrics = metrics,
            .caret = caret,
            .offset = offset,
            .extents = extents,
            .image = image,
            .math = .{ .ctx = f, .glyph = mathGlyph, .text = mathText, .axis = f.axis, .thick = 0.055 },
        };
    }

    pub fn style(font: dl.Font) text.Style {
        return .{ .size = font.size, .weight = if (font.bold) .bold else .regular, .mono = font.mono, .italic = font.italic, .reading = true };
    }

    fn fail(f: *Fonts, e: text.Error) void {
        if (f.failed == null) f.failed = e;
        f.failures += 1;
    }

    const Marked = struct { str: []const u8, skip: usize };

    /// `s` so that the text module orders it as the layout did: with a mark
    /// before it that sets its direction. Too long a text stays as it is.
    fn mark(f: *Fonts, s: []const u8, font: dl.Font) Marked {
        // RLM and RLO; or LRM where a letter could turn the text round.
        const before = if (font.rtl) "\u{200F}\u{202E}" else if (turns(s)) "\u{200E}" else return .{ .str = s, .skip = 0 };
        if (s.len + before.len > f.marked.len) return .{ .str = s, .skip = 0 };
        @memcpy(f.marked[0..before.len], before);
        @memcpy(f.marked[before.len..][0..s.len], s);
        return .{ .str = f.marked[0 .. before.len + s.len], .skip = before.len };
    }

    fn turns(s: []const u8) bool {
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] < 0xD6) {
                i += 1;
                continue;
            }
            const d = uni.decode(s, i);
            i += d.len;
            switch (bidi.classOf(d.cp)) {
                .R, .AL => return true,
                else => {},
            }
        }
        return false;
    }

    fn of(ctx: *anyopaque) *Fonts {
        return @ptrCast(@alignCast(ctx));
    }

    fn width(ctx: *anyopaque, s: []const u8, font: dl.Font) f32 {
        return of(ctx).sys.measure(s, style(font));
    }

    fn metrics(ctx: *anyopaque, font: dl.Font) dl.Metrics {
        const m = of(ctx).sys.metrics(style(font));
        return .{ .ascent = m.ascent, .descent = m.descent };
    }

    fn caret(ctx: *anyopaque, s: []const u8, at: usize, font: dl.Font) f32 {
        const f = of(ctx);
        // The ends need no layout, whichever way the text reads.
        if (at == 0) return if (font.rtl) f.sys.measure(s, style(font)) else 0;
        if (at >= s.len) return if (font.rtl) 0 else f.sys.measure(s, style(font));
        const m = f.mark(s, font);
        return f.sys.caretX(m.str, .{ 0, m.str.len }, at + m.skip, style(font)) catch |e| {
            f.fail(e);
            const before = f.sys.measure(s[0..at], style(font));
            return if (font.rtl) f.sys.measure(s, style(font)) - before else before;
        };
    }

    fn offset(ctx: *anyopaque, s: []const u8, x: f32, font: dl.Font) usize {
        const f = of(ctx);
        const m = f.mark(s, font);
        const at = f.sys.hitTest(m.str, .{ 0, m.str.len }, x, style(font)) catch |e| {
            f.fail(e);
            const w = f.sys.measure(s, style(font));
            const k = std.math.clamp(if (font.rtl) 1 - x / @max(w, 1) else x / @max(w, 1), 0, 1);
            var i: usize = @intFromFloat(k * @as(f32, @floatFromInt(s.len)));
            while (i > 0 and i < s.len and s[i] & 0xC0 == 0x80) i -= 1;
            return @min(i, s.len);
        };
        if (m.skip == 0) return at;
        // Where the direction changes two positions stand at one place, and
        // one position at two: what counts is the letter under the pointer,
        // and which half of it.
        var best = at;
        var far: f32 = std.math.floatMax(f32);
        for (f.sys.vis[0..f.sys.n_vis]) |v| {
            const c = &f.sys.clusters[v.c];
            if (c.class == .hidden or v.w <= 0) continue;
            const d = @max(0, @max(v.x - x, x - v.x - v.w));
            if (d >= far) continue;
            far = d;
            best = if ((x < v.x + v.w / 2) == v.rtl) c.end else c.at;
        }
        return @min(best -| m.skip, s.len);
    }

    fn extents(ctx: *anyopaque, s: []const u8, a: usize, b: usize, font: dl.Font, out: []dl.Extent) usize {
        const f = of(ctx);
        const m = f.mark(s, font);
        var spans: [32]text.Span = undefined;
        const most = @min(spans.len, out.len);
        const n = f.sys.selection(m.str, .{ 0, m.str.len }, a + m.skip, b + m.skip, style(font), spans[0..most]) catch |e| {
            f.fail(e);
            return 0;
        };
        for (spans[0..n], out[0..n]) |x, *o| o.* = .{ .x = x.x, .w = x.w };
        return n;
    }

    fn image(ctx: *anyopaque, link: u32) ?[2]f32 {
        const p = of(ctx).pictures orelse return null;
        return switch (p.get(p.ctx, link)) {
            .ready => |r| .{ r.w, r.h },
            else => null,
        };
    }

    // ── Formulas ─────────────────────────────────────────────────────────

    fn mathGlyph(ctx: *anyopaque, cp: u21, v: math.Variant, size: f32) math.Metrics {
        const s = of(ctx).shape(cp, v);
        return .{ .advance = s.advance * size, .ascent = s.ascent * size, .descent = s.descent * size };
    }

    fn mathText(ctx: *anyopaque, s: []const u8, v: math.Variant, size: f32) math.Metrics {
        const f = of(ctx);
        var st = variantStyle(v);
        st.size = size;
        var up: f32 = 0;
        var down: f32 = 0;
        var i: usize = 0;
        while (i < s.len) {
            const d = uni.decode(s, i);
            i += d.len;
            const one = f.shape(@intCast(@min(d.cp, 0x10FFFF)), if (v == .roman) .text else v);
            up = @max(up, one.ascent);
            down = @max(down, one.descent);
        }
        return .{ .advance = f.sys.measure(s, st), .ascent = up * size, .descent = down * size };
    }

    fn variantStyle(v: math.Variant) text.Style {
        return switch (v) {
            .roman, .text, .sans => .{},
            .italic, .script => .{ .italic = true },
            .bold, .double, .fraktur => .{ .weight = .bold },
            .bold_italic => .{ .weight = .bold, .italic = true },
            .mono => .{ .mono = true },
        };
    }

    fn shape(f: *Fonts, cp: u21, v: math.Variant) Shape {
        const key = ((@as(u32, cp) << 4) | @backingInt(v)) + 1;
        const slot = &f.shapes[(key *% 0x9E37_79B1) >> 23];
        if (slot.key != key) slot.* = .{ .key = key, .shape = f.findShape(cp, v) };
        return slot.shape;
    }

    /// The bundled fonts first, then strokes, then the system's fonts.
    fn findShape(f: *Fonts, cp: u21, v: math.Variant) Shape {
        if (cp >= 0x222C and cp <= 0x222F) {
            const one = f.shape(0x222B, .roman);
            const more: f32 = switch (cp) {
                0x222C, 0x222F => 1,
                0x222D => 2,
                else => 0,
            };
            var s = one;
            s.how = .integrals;
            s.cp = cp;
            s.advance = one.advance + more * INTEGRAL_STEP;
            return s;
        }
        if (v == .double or v == .script or v == .fraktur) {
            const letter = math.alphabet(cp, v);
            if (letter != cp) {
                if (signShape(f.axis, letter)) |s| return s;
                if (f.sys.hasGlyph(letter)) return f.glyphShape(letter, .{});
            }
        }
        const st = variantStyle(v);
        const own = &f.sys.faces[primary(st)];
        if (cp >= 0x2295 and cp <= 0x2299) return signShape(f.axis, cp).?;
        if (own.font.glyphIndex(cp) == 0 and f.sys.faces[1].font.glyphIndex(cp) == 0) {
            if (signShape(f.axis, cp)) |s| return s;
            if (cp == 0x210F) {
                // h with a bar: the bar is added when it is drawn.
                var s = f.glyphShape('h', .{ .italic = true });
                s.cp = 0x210F;
                return s;
            }
        }
        return f.glyphShape(cp, st);
    }

    fn signShape(axis: f32, cp: u21) ?Shape {
        const s = signs.find(cp) orelse return null;
        return .{ .how = .sign, .cp = cp, .advance = s.advance, .ascent = axis + s.up, .descent = s.down - axis };
    }

    fn glyphShape(f: *Fonts, cp: u21, style_: text.Style) Shape {
        var st = style_;
        st.size = 64;
        var buf: [4]u8 = undefined;
        var s: Shape = .{ .how = .glyph, .cp = cp, .style = style_, .advance = f.sys.measure(buf[0..md.encode(cp, &buf)], st) / 64, .ascent = 0.72, .descent = 0 };
        if (f.boxOf(cp, st)) |b| {
            s.ascent = b[1];
            s.descent = -b[0];
        }
        // Slanted letters lean out at the top.
        if (style_.italic and !style_.mono and s.ascent > 0.6) s.advance += 0.05;
        return s;
    }

    /// Lowest and highest point of a character, in em, from the face the
    /// text module takes it from.
    fn boxOf(f: *Fonts, cp: u21, st: text.Style) ?[2]f32 {
        for ([_]u8{ primary(st), if (st.mono) @backingInt(st.weight) else 4 }) |id| if (inFace(&f.sys.faces[id], cp)) |b| return b;
        for (sysfonts.entries, 0..) |e, i| {
            if (e.role != .text) continue;
            if (f.sys.system.get(i, st.weight == .bold)) |face| if (inFace(face, cp)) |b| return b;
        }
        return null;
    }

    fn inFace(face: anytype, cp: u21) ?[2]f32 {
        const g = face.font.glyphIndex(cp);
        if (g == 0) return null;
        const b = face.font.glyphBox(g) orelse return .{ 0, 0 };
        return .{ @as(f32, @floatFromInt(b[1])) / face.em(), @as(f32, @floatFromInt(b[3])) / face.em() };
    }

    fn primary(st: text.Style) u8 {
        if (st.mono) return 7 + @as(u8, @intFromBool(st.weight == .bold)) + 2 * @as(u8, @intFromBool(st.italic));
        return @backingInt(st.weight);
    }
};

const INTEGRAL_STEP = 0.24;

// ── Colours ──────────────────────────────────────────────────────────────

pub const Look = struct {
    /// What stands behind the message, for edges that fade out.
    surface: Color,
    text: Color,
    muted: Color,
    accent: Color,
    link: Color,
    warn: Color,
    line: Color,
    quote: Color,
    code_fill: Color,
    code_head: Color,
    code_line: Color,
    /// `code_fill` over `surface`, opaque.
    code_solid: Color,
    chip: Color,
    chip_line: Color,
    chip_text: Color,
    table_head: Color,
    marked: Color,
    selection: Color,
    found: Color,
    found_now: Color,
    hover: Color,
    /// By `highlight.Kind`.
    syntax: [std.enums.values(hl.Kind).len]Color,

    const rgb = canvas.rgb;

    pub const dark: Look = .{
        .surface = rgb(0x14122A),
        .text = glass.Theme.text,
        .muted = rgb(0xA9A6CA),
        .accent = glass.Theme.violet,
        .link = rgb(0x8FC7FF),
        .warn = rgb(0xFFB37A),
        .line = .{ 0.62, 0.58, 0.92, 0.26 },
        .quote = alpha(glass.Theme.violet, 0.75),
        .code_fill = alpha(rgb(0x0B0A1A), 0.86),
        .code_head = .{ 1, 1, 1, 0.045 },
        .code_line = .{ 0.62, 0.58, 0.92, 0.24 },
        .code_solid = rgb(0x0C0B1C),
        .chip = .{ 0.66, 0.62, 1, 0.15 },
        .chip_line = .{ 0.66, 0.62, 1, 0.22 },
        .chip_text = rgb(0xE3DDFF),
        .table_head = .{ 0.66, 0.62, 1, 0.10 },
        .marked = .{ 1, 0.80, 0.25, 0.26 },
        .selection = .{ 0.48, 0.40, 1, 0.38 },
        .found = .{ 1, 0.78, 0.22, 0.34 },
        .found_now = .{ 1, 0.60, 0.12, 0.72 },
        .hover = .{ 1, 1, 1, 0.10 },
        .syntax = palette(.{
            0xD9D7EE, 0xC4A5FF, 0x6FDCE6, 0x86B8FF, 0xA8E08A, 0xFFD580, 0xFFB27A, 0xFF9E9E, 0x9391B4, 0xBDBBDA,
            0xB3B1D0, 0xF39BD3, 0x7FD6C2, 0xFFC9A3, 0x9CC9FF, 0xFF9DB0, 0xC4A5FF, 0x8CE0A0, 0xFF9C9C,
        }),
    };

    pub const light: Look = .{
        .surface = rgb(0xF7F6FD),
        .text = rgb(0x1D1A33),
        .muted = rgb(0x5D5979),
        .accent = rgb(0x6A4BE0),
        .link = rgb(0x1A52AC),
        .warn = rgb(0xA34A00),
        .line = .{ 0.30, 0.25, 0.60, 0.22 },
        .quote = alpha(rgb(0x6A4BE0), 0.65),
        .code_fill = alpha(rgb(0xECEAF7), 0.92),
        .code_head = .{ 0.30, 0.25, 0.60, 0.055 },
        .code_line = .{ 0.30, 0.25, 0.60, 0.20 },
        .code_solid = rgb(0xEDEBF7),
        .chip = .{ 0.38, 0.30, 0.80, 0.10 },
        .chip_line = .{ 0.38, 0.30, 0.80, 0.18 },
        .chip_text = rgb(0x3A2C86),
        .table_head = .{ 0.38, 0.30, 0.80, 0.08 },
        .marked = .{ 1, 0.80, 0.10, 0.45 },
        .selection = .{ 0.45, 0.38, 1, 0.30 },
        .found = .{ 1, 0.78, 0.10, 0.50 },
        .found_now = .{ 1, 0.58, 0.05, 0.75 },
        .hover = .{ 0.20, 0.15, 0.50, 0.10 },
        .syntax = palette(.{
            0x24213C, 0x7030C8, 0x0A6470, 0x1D55B8, 0x2C6416, 0x7A5200, 0x9A4300, 0xAD2A2A, 0x5F5C78, 0x47445F,
            0x504D69, 0xA02478, 0x0D6650, 0x8A4410, 0x23589C, 0xAE2546, 0x7030C8, 0x1F6B32, 0xAD2A2A,
        }),
    };

    fn palette(hex: [std.enums.values(hl.Kind).len]u24) [std.enums.values(hl.Kind).len]Color {
        var out: [hex.len]Color = undefined;
        for (&out, hex) |*o, h| o.* = rgb(h);
        return out;
    }
};

// ── What can be used ─────────────────────────────────────────────────────

/// Names as the widgets have them.
pub const Role = enum { button, link, toggle, checkbox, image, scrollbar };

pub const Action = enum(u8) {
    copy_code,
    download_code,
    wrap_code,
    /// Show or hide the lines after `max_code_lines`.
    fold_code,
    copy_table,
    download_table,
    /// Show the table in a window of its own.
    enlarge_table,
    /// Sideways, of `region`; see `scrollAt`.
    scroll,
    open_link,
    open_image,
    /// From a reference to its note (`block`), and back (`at`).
    to_footnote,
    from_footnote,
    task,
};

pub const Element = struct {
    id: u64,
    role: Role,
    action: Action,
    label: []const u8,
    /// A link's address, a picture's state, a scroll position in per cent.
    value: []const u8 = "",
    /// On the canvas, in logical pixels, cut to what shows.
    rect: Rect,
    /// Not for links whose address is unsafe, nor for tasks (read only).
    enabled: bool = true,
    /// Drawn only while the pointer is near or it has the focus.
    shown: bool = true,
    checked: ?bool = null,
    expanded: ?bool = null,
    block: u32,
    link: u32 = NONE,
    region: u32 = NONE,
    /// Source offset it belongs to; for `from_footnote` the reference.
    at: u32 = 0,
    /// A link that runs over several lines has a part on each. Only part 0
    /// is a stop of the Tab key.
    part: u16 = 0,
};

pub const Output = struct {
    elements: []Element,
    chars: []u8,
    n: usize = 0,
    n_chars: usize = 0,

    pub fn list(o: *const Output) []const Element {
        return o.elements[0..o.n];
    }

    /// The element at a point of the canvas.
    pub fn at(o: *const Output, x: f32, y: f32) ?*const Element {
        var i = o.n;
        while (i > 0) {
            i -= 1;
            if (o.elements[i].rect.contains(x, y)) return &o.elements[i];
        }
        return null;
    }

    pub fn find(o: *const Output, id: u64) ?*const Element {
        for (o.list()) |*e| if (e.id == id) return e;
        return null;
    }

    fn string(o: *Output, comptime fmt: []const u8, args: anytype) Error![]const u8 {
        const s = std.fmt.bufPrint(o.chars[o.n_chars..], fmt, args) catch return error.OutputFull;
        o.n_chars += s.len;
        return s;
    }
};

pub fn OutputBuffers(comptime elements: usize, comptime chars: usize) type {
    return struct {
        elements: [elements]Element = undefined,
        chars: [chars]u8 = undefined,
        /// Empty; make a new one for every frame.
        pub fn output(b: *@This()) Output {
            return .{ .elements = &b.elements, .chars = &b.chars };
        }
    };
}

/// The id of an element: from its action and its place in the source.
pub fn idOf(action: Action, at: u32, part: u16) u64 {
    const k = (@as(u64, at) << 24) | (@as(u64, part) << 8) | @backingInt(action);
    return ((k +% 1) *% 0x9E37_79B9_7F4A_7C15) | 1;
}

pub const Options = struct {
    /// Where the message's corner stands on the canvas; moves up and out of
    /// sight when the page scrolls.
    x: f32,
    y: f32,
    look: *const Look = &Look.dark,
    /// Selected source range.
    selection: ?[2]u32 = null,
    /// Found places, in order (as `document.find` gives them), and the one the
    /// reader is at.
    matches: []const dl.Match = &.{},
    current: ?usize = null,
    /// How strongly the writing mark at the end shows, 0 to 1; null while
    /// nothing is being written. See `pulse`.
    cursor: ?f32 = null,
    /// Pointer on the canvas, for hovered things.
    pointer: ?Vec2 = null,
    /// Element with the keyboard focus.
    focus: u64 = 0,
    /// Copy button that shows a tick for now.
    done: u64 = 0,
    /// For paper: no buttons.
    still: bool = false,
};

/// The writing mark's strength at a time: a slow blink.
pub fn pulse(now_ms: u64) f32 {
    const t = @as(f32, @floatFromInt(now_ms % 1100)) / 1100;
    return 0.60 + 0.40 * @cos(t * std.math.tau);
}

/// Where a region is scrolled to when its bar (`Element.rect`) is pressed or
/// dragged at `x`.
pub fn scrollAt(r: dl.Region, track: Rect, x: f32) f32 {
    const w = thumbWidth(r, track.w);
    if (track.w <= w) return 0;
    return std.math.clamp((x - track.x - w / 2) / (track.w - w), 0, 1) * r.maxScroll();
}

fn thumbWidth(r: dl.Region, track: f32) f32 {
    return @max(28, track * r.w / @max(r.content_w, 1));
}

/// What is under a point of the canvas.
pub fn hit(lay: *const dl.Layout, o: Options, x: f32, y: f32) ?dl.Hit {
    return lay.hit(x - o.x, y - o.y);
}

/// A name for a code block's file: its title, or "code" with the extension
/// of its language.
pub fn fileName(doc: md.Doc, block: u32, out: []u8) []const u8 {
    const b = doc.blocks[block];
    const title = doc.title(b);
    const path = title[if (std.mem.findScalarLast(u8, title, '/')) |i| i + 1 else 0..];
    var n: usize = 0;
    for (path) |c| {
        if (n == out.len) break;
        out[n] = if (c < 0x20 or std.mem.findScalar(u8, "<>:\"/\\|?*", c) != null) '_' else c;
        n += 1;
    }
    // (Windows drops dots and blanks at the end; a name of dots is none.)
    const name = std.mem.trim(u8, out[0..n], ". ");
    if (name.len > 0 and n < out.len) return name;
    return std.fmt.bufPrint(out, "code.{s}", .{hl.detect(doc.language(b)).extension()}) catch out[0..0];
}

// ── Drawing ──────────────────────────────────────────────────────────────

/// Record the part of the message that shows inside the list's clip. Call
/// after `Layout.update` succeeded or failed with a full table: then what was
/// laid out is drawn.
pub fn draw(l: *canvas.List, f: *Fonts, lay: *dl.Layout, o: Options, out: *Output) Error!void {
    const clip = l.clipRect();
    var p: Painter = .{ .l = l, .f = f, .lay = lay, .o = o, .c = o.look, .out = out, .clip = clip, .y0 = clip.y - o.y, .y1 = clip.bottom() - o.y };
    if (clip.w <= 0 or clip.h <= 0) return;
    try p.backs();
    try p.lights();
    try p.contents();
    try p.frames();
    if (o.cursor) |a| try p.cursor(a);
}

const Icon = enum { copy, tick, download, wrap, down, up, enlarge, picture, broken };

const Painter = struct {
    l: *canvas.List,
    f: *Fonts,
    lay: *dl.Layout,
    o: Options,
    c: *const Look,
    out: *Output,
    clip: Rect,
    /// The band of the document that shows.
    y0: f32,
    y1: f32,
    /// The region whose clip is pushed.
    inside: u32 = NONE,
    clipped: bool = false,

    // ── Regions ──────────────────────────────────────────────────────────

    fn regionRect(p: *Painter, r: dl.Region) Rect {
        var box = Rect.init(p.o.x + r.x, p.o.y + r.y, r.w, r.h);
        if (r.kind == .table) {
            // A narrow table does not fill its region.
            box.w = @min(r.w, r.content_w);
            if (r.rtl) box.x += r.w - box.w;
        }
        return box;
    }

    /// The part of a region its content shows in.
    fn windowRect(p: *Painter, r: dl.Region) Rect {
        var box = p.regionRect(r);
        if (r.kind == .code) {
            const foot = if (r.foldable) p.lay.o.theme.code_footer else 0;
            box.y += r.top;
            box.h = @max(0, box.h - r.top - foot);
            box = .{ .x = box.x + 1, .y = box.y, .w = @max(0, box.w - 2), .h = box.h };
        }
        return box;
    }

    /// Clip to the item's region, if it could reach out of it, and return how
    /// far its content is scrolled.
    fn enter(p: *Painter, region: u32) Error!f32 {
        if (region != p.inside) {
            try p.leave();
            p.inside = region;
            if (region != NONE) {
                const r = p.lay.regions()[region];
                if (r.maxScroll() > 0) {
                    try p.l.pushClip(p.windowRect(r));
                    p.clipped = true;
                }
            }
        }
        return if (region == NONE) 0 else p.lay.regions()[region].scroll_x;
    }

    fn leave(p: *Painter) Error!void {
        if (p.clipped) try p.l.popClip();
        p.clipped = false;
        p.inside = NONE;
    }

    /// The regions that show: they stand in the order of the document.
    fn regions(p: *Painter) [2]usize {
        const all = p.lay.regions();
        var lo: usize = 0;
        var hi = all.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (all[mid].y + all[mid].h <= p.y0) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < all.len and all[end].y < p.y1) end += 1;
        return .{ lo, end };
    }

    // ── Behind the text ──────────────────────────────────────────────────

    fn backs(p: *Painter) Error!void {
        const c = p.c;
        const from, const to = p.regions();
        for (p.lay.regions()[from..to]) |r| if (r.kind == .code) {
            const box = p.regionRect(r);
            try p.l.roundRect(box, RADIUS, c.code_fill);
            try p.l.roundRectEx(.{ .x = box.x, .y = box.y, .w = box.w, .h = r.top }, .{ RADIUS, RADIUS, 0, 0 }, c.code_head);
        };
        var v = p.lay.visible(p.y0, p.y1);
        while (v.next()) |e| {
            const it = e.item.*;
            switch (it.kind) {
                .row_fill => {
                    const r = p.lay.regions()[e.leaf.region];
                    try p.leave();
                    const box = p.regionRect(r);
                    try p.l.roundRectEx(.{ .x = box.x, .y = p.o.y + it.y, .w = box.w, .h = it.h }, .{ RADIUS, RADIUS, 0, 0 }, c.table_head);
                },
                .row_line => {
                    const r = p.lay.regions()[e.leaf.region];
                    if (it.y > r.y + r.h - 1) continue;
                    try p.leave();
                    const box = p.regionRect(r);
                    try p.l.rect(.{ .x = box.x, .y = p.o.y + it.y, .w = box.w, .h = 1 }, c.line);
                },
                .code => {
                    const dx = p.o.x - try p.enter(e.leaf.region);
                    const h = @round(it.font.size * 1.5);
                    const box = Rect.init(dx + it.x + 0.5, p.o.y + it.baseline - @round(it.font.size * 1.08), @max(0, it.w - 1), h);
                    try p.l.roundRect(box, 4.5, c.chip);
                    if (it.style.kbd) {
                        try p.l.outline(box, 4.5, 1, c.chip_line);
                        try p.l.rect(.{ .x = box.x + 3, .y = box.bottom() - 2, .w = @max(0, box.w - 6), .h = 1 }, c.chip_line);
                    }
                },
                else => if (it.style.mark and it.kind.isText()) {
                    const dx = p.o.x - try p.enter(e.leaf.region);
                    try p.l.roundRect(p.band(it, dx + it.x, it.w), 3, c.marked);
                },
            }
        }
        try p.leave();
    }

    /// The height of the letters of an item, a little more all round.
    fn band(p: *Painter, it: dl.Item, x: f32, w: f32) Rect {
        const m = p.f.sys.metrics(Fonts.style(it.font));
        return .{ .x = x, .y = p.o.y + it.baseline - m.ascent, .w = w, .h = m.ascent + m.descent };
    }

    fn lights(p: *Painter) Error!void {
        const c = p.c;
        if (p.o.matches.len > 0) {
            // The source that shows, to skip matches elsewhere.
            var low: u32 = NONE;
            var high: u32 = 0;
            var v = p.lay.visible(p.y0, p.y1);
            while (v.next()) |e| if (e.item.kind.isText()) {
                low = @min(low, e.item.start);
                high = @max(high, e.item.end);
            };
            var lo: usize = 0;
            var hi = p.o.matches.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (p.o.matches[mid].end <= low) lo = mid + 1 else hi = mid;
            }
            while (lo < p.o.matches.len and p.o.matches[lo].start < high) : (lo += 1) {
                const m = p.o.matches[lo];
                const now = p.o.current != null and p.o.current.? == lo;
                // Its own lines only: many matches must not each scan the page.
                const y = p.lay.yOf(m.start);
                try p.light(m.start, m.end, @max(y - 1, p.y0), @min(p.lay.yOf(m.end) + 40, p.y1), if (now) c.found_now else c.found, 3);
            }
        }
        if (p.o.selection) |s| try p.light(@min(s[0], s[1]), @max(s[0], s[1]), p.y0, p.y1, c.selection, 0);
    }

    fn light(p: *Painter, a: u32, b: u32, y0: f32, y1: f32, color: Color, radius: f32) Error!void {
        if (y1 <= y0) return;
        var buf: [1024]dl.Rect = undefined;
        const rects = p.lay.rects(a, b, y0, y1, &buf) orelse return error.TooManySpans;
        for (rects) |r| {
            const dx = p.o.x - try p.enter(r.region);
            const box = Rect.init(dx + r.x, p.o.y + r.y, r.w, r.h);
            if (radius > 0) try p.l.roundRect(.{ .x = box.x - 1, .y = box.y + 1, .w = box.w + 2, .h = box.h - 2 }, radius, color) else try p.l.rect(box, color);
        }
        try p.leave();
    }

    // ── Text ─────────────────────────────────────────────────────────────

    fn contents(p: *Painter) Error!void {
        var v = p.lay.visible(p.y0, p.y1);
        while (v.next()) |e| {
            const it = e.item.*;
            const y = p.o.y + it.baseline;
            if (!it.kind.isText()) {
                try p.leave();
                try p.decoration(e.leaf.*, it, y);
                continue;
            }
            const x = p.o.x + it.x - try p.enter(e.leaf.region);
            switch (it.kind) {
                .text, .code => try p.words(e.leaf.*, it, x, y),
                .math => try p.formula(e.leaf.*, it, x, y),
                .code_line => try p.code(e.leaf.*, it, x, y),
                .image => try p.picture(e.leaf.*, it, x),
                .footnote_ref => try p.reference(e.leaf.*, it, x, y),
                else => unreachable,
            }
            if (it.link != NONE and it.kind != .image) try p.link(e.leaf.*, it, x, v.item - 1);
        }
        try p.leave();
    }

    /// A text in the direction its item has. One too long for the text module
    /// is drawn in parts.
    fn put(p: *Painter, x: f32, y: f32, s: []const u8, font: dl.Font, color: Color) Error!void {
        const m = p.f.mark(s, font);
        const st = Fonts.style(font);
        _ = p.f.sys.drawLine(p.l, x, y, m.str, .{ 0, m.str.len }, st, color) catch |e| {
            if (e != error.LineTooLong) return e;
            var from: usize = 0;
            var at = x + if (font.rtl) p.f.sys.measure(s, st) else 0;
            while (from < s.len) {
                var end = @min(s.len, from + 4096);
                while (end < s.len and s[end] & 0xC0 == 0x80) end += 1;
                const w = p.f.sys.measure(s[from..end], st);
                if (font.rtl) at -= w;
                const part = p.f.mark(s[from..end], font);
                _ = try p.f.sys.drawLine(p.l, at, y, part.str, .{ 0, part.str.len }, st, color);
                if (!font.rtl) at += w;
                from = end;
            }
        };
    }

    fn words(p: *Painter, leaf: dl.Leaf, it: dl.Item, x: f32, y: f32) Error!void {
        var buf: [4]u8 = undefined;
        const s = p.lay.itemText(it, &buf);
        const pad = if (it.kind == .code) p.lay.o.theme.chip_pad else 0;
        const color = if (it.link != NONE) p.c.link else if (it.kind == .code) p.c.chip_text else if (p.quiet(leaf)) p.c.muted else p.c.text;
        try p.put(x + pad, y, s, it.font, color);
        const size = it.font.size;
        const thick = @max(1, size * 0.065);
        if (it.style.underline) try p.l.rect(.{ .x = x, .y = y + size * 0.13, .w = it.w, .h = thick }, color);
        if (it.style.strike) try p.l.rect(.{ .x = x, .y = y - size * 0.29, .w = it.w, .h = thick }, color);
    }

    /// The text of quotes and notes stands back a little.
    fn quiet(p: *Painter, leaf: dl.Leaf) bool {
        const bs = p.lay.doc.blocks;
        var b = bs[leaf.block].parent;
        while (b != NONE) : (b = bs[b].parent) if (bs[b].kind == .quote or bs[b].kind == .footnote) return true;
        return false;
    }

    fn decoration(p: *Painter, leaf: dl.Leaf, it: dl.Item, y: f32) Error!void {
        const c = p.c;
        const l = p.l;
        const size = it.font.size;
        const x = p.o.x + it.x;
        const rtl = it.font.rtl;
        switch (it.kind) {
            .bullet => {
                const r = size * 0.17;
                const cx = if (rtl) x + r + size * 0.12 else x + it.w - r - size * 0.12;
                const cy = y - size * 0.35;
                switch (it.aux % 3) {
                    0 => try l.circle(cx, cy, r, c.accent),
                    1 => try l.outline(.{ .x = cx - r, .y = cy - r, .w = 2 * r, .h = 2 * r }, r, 1.2, c.accent),
                    else => try l.rect(.{ .x = cx - r * 0.85, .y = cy - r * 0.85, .w = r * 1.7, .h = r * 1.7 }, c.accent),
                }
            },
            .number => {
                var buf: [16]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}.", .{it.aux}) catch unreachable;
                var font = it.font;
                font.rtl = false;
                const digits = s[0 .. s.len - 1];
                const w = p.f.sys.measure(s, Fonts.style(font));
                // Long numbers become smaller instead of leaving the page.
                font.size *= @min(1, (it.w + 4) / w);
                const st = Fonts.style(font);
                if (rtl) {
                    // The dot goes to the left of the number.
                    const dot = p.f.sys.measure(".", st);
                    try p.put(x, y, ".", font, c.muted);
                    try p.put(x + dot, y, digits, font, c.muted);
                } else try p.put(x + it.w - p.f.sys.measure(s, st), y, s, font, c.muted);
            },
            .checkbox => {
                const d = @round(size * 0.98);
                const box = Rect.init(if (rtl) x else @max(p.o.x, x + it.w - d), @round(y - size * 0.35 - d / 2), d, d);
                if (it.aux == 1) {
                    try l.roundRect(box, 4, c.accent);
                    try p.icon(.tick, box.x + d / 2, box.y + d / 2, d * 0.86, if (canvas.contrast(c.surface, c.accent) > 4) c.surface else .{ 1, 1, 1, 1 });
                } else try l.outline(box, 4, 1.4, c.muted);
                const item = p.itemOf(leaf.block);
                const at = p.lay.doc.blocks[item].src_start;
                try p.add(.{ .id = idOf(.task, at, 0), .role = .checkbox, .action = .task, .label = p.firstText(leaf), .rect = box, .enabled = false, .checked = it.aux == 1, .block = item, .at = at });
            },
            .footnote_label => {
                const s = p.lay.doc.source[it.start..it.end];
                var font = it.font;
                font.size *= 0.86;
                const st = Fonts.style(font);
                const cut = p.f.sys.fit(s, st, @max(it.w, 12));
                const w = p.f.sys.measure(s[0..cut.len], st);
                const at = if (rtl) x else x + @max(0, it.w - w);
                try p.put(at, y, s[0..cut.len], font, c.link);
                const block = p.noteOf(leaf.block);
                const from = p.referenceTo(s) orelse return;
                try p.add(.{ .id = idOf(.from_footnote, it.start, 0), .role = .link, .action = .from_footnote, .label = try p.out.string("Back to reference {s}", .{s}), .rect = .{ .x = at - 2, .y = p.o.y + it.y, .w = w + 4, .h = it.h }, .block = block, .at = from });
            },
            .rule => try glassLine(l, p.o.x + it.x, y, it.w, c.line),
            .quote_bar => try l.rect(.{ .x = x, .y = p.o.y + it.y, .w = it.w, .h = it.h }, c.quote),
            else => {},
        }
    }

    fn itemOf(p: *Painter, leaf: u32) u32 {
        const bs = p.lay.doc.blocks;
        var b = leaf;
        while (bs[b].kind != .item and bs[b].parent != NONE) b = bs[b].parent;
        return b;
    }
    fn noteOf(p: *Painter, leaf: u32) u32 {
        const bs = p.lay.doc.blocks;
        var b = leaf;
        while (bs[b].kind != .footnote and bs[b].parent != NONE) b = bs[b].parent;
        return b;
    }
    fn firstText(p: *Painter, leaf: dl.Leaf) []const u8 {
        for (p.lay.leafItems(leaf)) |it| if (it.kind == .text or it.kind == .code) return std.mem.trim(u8, p.lay.doc.source[it.start..it.end], " \t");
        return "Task";
    }
    /// Source offset of the first reference to a note.
    fn referenceTo(p: *Painter, label: []const u8) ?u32 {
        const doc = p.lay.doc;
        for (doc.spans) |s| if (s.kind == .footnote_ref and std.ascii.eqlIgnoreCase(doc.source[s.start..s.end], label)) return s.start;
        return null;
    }

    fn reference(p: *Painter, leaf: dl.Leaf, it: dl.Item, x: f32, y: f32) Error!void {
        const s = p.lay.doc.source[it.start..it.end];
        var font = it.font;
        font.rtl = false;
        const box = Rect.init(x - 1, y - it.font.size * 1.1, it.w + 2, it.font.size * 1.5);
        if (p.over(box)) try p.l.roundRect(box, 4, p.c.hover);
        try p.put(x + 1, y, s, font, p.c.link);
        const note = p.lay.doc.footnote(s);
        try p.add(.{ .id = idOf(.to_footnote, it.start, 0), .role = .link, .action = .to_footnote, .label = try p.out.string("Footnote {s}", .{s}), .rect = box, .enabled = note != null, .block = note orelse leaf.block, .region = leaf.region, .at = it.start });
    }

    /// The line under a link, and its element. Pieces of one link that stand
    /// side by side are one element.
    fn link(p: *Painter, leaf: dl.Leaf, it: dl.Item, x: f32, index: u32) Error!void {
        const box = p.band(it, x, it.w);
        const items = p.lay.s.items;
        const from = leaf.first + leaf.decor;
        // How many lines of it came before, and where it starts.
        var part: u16 = 0;
        var i = index;
        while (i > from and items[i - 1].link == it.link) : (i -= 1) part += @intFromBool(items[i - 1].y != items[i].y);
        const start = items[i];
        const id = idOf(.open_link, start.start, part);
        const near = p.o.pointer != null and p.hovered(it.link, x - it.x, leaf);
        try p.l.rect(.{ .x = x, .y = @round((p.o.y + it.baseline + it.font.size * 0.16) * p.l.scale) / p.l.scale, .w = it.w, .h = 1 }, alpha(p.c.link, if (near or p.o.focus == id) 0.95 else 0.36));
        if (p.out.n > 0) {
            const last = &p.out.elements[p.out.n - 1];
            if (last.id == id and p.visible(box) != null) {
                const b = p.visible(box).?;
                const x0 = @min(last.rect.x, b.x);
                const y0 = @min(last.rect.y, b.y);
                last.rect = .{ .x = x0, .y = y0, .w = @max(last.rect.right(), b.right()) - x0, .h = @max(last.rect.bottom(), b.bottom()) - y0 };
                return;
            }
        }
        if (p.visible(box) == null) return;
        // The label is all of its text.
        const doc = p.lay.doc;
        const label_at = p.out.n_chars;
        var k = i;
        while (k < leaf.first + leaf.count and items[k].link == it.link) : (k += 1) {
            var buf: [4]u8 = undefined;
            _ = try p.out.string("{s}", .{p.lay.itemText(items[k], &buf)});
        }
        const label = std.mem.trim(u8, p.out.chars[label_at..p.out.n_chars], " ");
        const url = doc.url(it.link, p.out.chars[p.out.n_chars..]) orelse return error.OutputFull;
        p.out.n_chars += url.len;
        try p.add(.{ .id = id, .role = .link, .action = .open_link, .label = label, .value = url, .rect = box, .enabled = md.safeUrl(url) and !p.lay.doc.links[it.link].open, .block = leaf.block, .link = it.link, .region = leaf.region, .at = start.start, .part = part });
    }

    /// Whether the pointer is on any line of a link.
    fn hovered(p: *Painter, which: u32, dx: f32, leaf: dl.Leaf) bool {
        const m = p.o.pointer.?;
        for (p.lay.leafItems(leaf)) |it| {
            if (it.link == which and p.over(p.band(it, dx + it.x, it.w))) return true;
            if (p.o.y + it.y > m.y) break;
        }
        return false;
    }

    // ── Code ─────────────────────────────────────────────────────────────

    fn code(p: *Painter, leaf: dl.Leaf, it: dl.Item, x: f32, y: f32) Error!void {
        var buf: [512]dl.Layout.Run = undefined;
        const st = Fonts.style(it.font);
        const cell = p.f.sys.monoAdvance(st);
        const clip = p.l.clipRect();
        if (p.lay.o.theme.code_left > 0 and leaf.kind == .code and it.start == p.lay.doc.lines[it.span].start) {
            var digits: [12]u8 = undefined;
            const n = std.fmt.bufPrint(&digits, "{d}", .{it.span - p.lay.doc.blocks[leaf.block].first_line + 1}) catch unreachable;
            // (right-aligned, with a space of one letter before the code)
            try p.put(x - @as(f32, @floatFromInt(n.len + 1)) * cell, y, n, it.font, p.c.muted);
        }
        for (p.lay.codeRuns(leaf, it, &buf)) |r| {
            var s = r.text;
            var at = x + r.x;
            if (at > clip.right()) break;
            // Only the columns that show: a line may be a megabyte long.
            if (s.len > 64 and isAscii(s)) {
                const skip: usize = @intFromFloat(@max(0, @floor((clip.x - at) / cell) - 1));
                if (skip >= s.len) continue;
                const room: usize = @intFromFloat(@max(0, @ceil((clip.right() - at) / cell) + 1));
                at += @as(f32, @floatFromInt(skip)) * cell;
                s = s[skip..@min(s.len, room)];
            }
            if (std.mem.trim(u8, s, " ").len == 0) continue;
            const color = if (leaf.kind == .code) p.c.syntax[@backingInt(r.kind)] else p.c.muted;
            try p.put(at, y, s, it.font, color);
        }
    }

    fn isAscii(s: []const u8) bool {
        for (s) |c| if (c >= 0x80) return false;
        return true;
    }

    // ── Formulas ─────────────────────────────────────────────────────────

    fn formula(p: *Painter, leaf: dl.Leaf, it: dl.Item, x: f32, y: f32) Error!void {
        const r = p.lay.mathPieces(leaf, it) orelse {
            // (it had room when it was laid out)
            return p.put(x, y, p.lay.doc.source[it.start..it.end], .{ .size = it.font.size * 0.88, .mono = true }, p.c.muted);
        };
        const base = if (it.link != NONE) p.c.link else if (p.quiet(leaf)) p.c.muted else p.c.text;
        for (r.pieces) |q| {
            const color = if (q.color == 0) base else canvas.rgb(@truncate(q.color));
            const px = x + q.x;
            const py = y + q.y;
            switch (q.kind) {
                .glyph => try p.mathSign(q, px, py, color),
                .text, .unknown => {
                    var st = Fonts.variantStyle(q.variant);
                    st.size = q.size;
                    _ = try p.f.sys.draw(p.l, px, py, q.text, st, if (q.kind == .unknown) p.c.warn else color);
                },
                .rule => {
                    // At least a pixel, on whole pixels.
                    const s = p.l.scale;
                    const across = q.w >= q.h;
                    const w = if (across) q.w else @max(1, @round(q.w * s)) / s;
                    const h = if (across) @max(1, @round(q.h * s)) / s else q.h;
                    try p.l.rect(.{ .x = if (across) px else @round(px * s) / s, .y = if (across) @round(py * s) / s else py, .w = w, .h = h }, color);
                },
                .stretch, .frame => {
                    const lines = math.strokes(q);
                    for (0..lines.n) |i| {
                        var pts: [72]Vec2 = undefined;
                        const from = lines.line(i);
                        for (pts[0..from.len], from) |*a, b| a.* = .{ .x = x + b.x, .y = y + b.y };
                        try p.l.polyline(pts[0..from.len], if (q.kind == .frame) 1 else lines.width, color);
                    }
                },
            }
        }
    }

    fn mathSign(p: *Painter, q: math.Piece, x: f32, y: f32, color: Color) Error!void {
        const s = p.f.shape(q.cp, q.variant);
        var st = s.style;
        st.size = q.size;
        const e = q.size;
        const mid = y - p.f.axis * e;
        switch (s.how) {
            .glyph => {
                var buf: [4]u8 = undefined;
                const bar = s.cp == 0x210F and p.f.sys.faces[1].font.glyphIndex(0x210F) == 0;
                const n = md.encode(if (bar) 'h' else s.cp, &buf);
                _ = try p.f.sys.draw(p.l, x, y, buf[0..n], st, color);
                if (bar) try p.l.line(x + 0.10 * e, y - 0.55 * e, x + 0.46 * e, y - 0.64 * e, STROKE * 0.8 * e, color);
            },
            .integrals => {
                const count: usize = switch (s.cp) {
                    0x222C, 0x222F => 2,
                    0x222D => 3,
                    else => 1,
                };
                for (0..count) |k| _ = try p.f.sys.draw(p.l, x + INTEGRAL_STEP * e * @as(f32, @floatFromInt(k)), y, "∫", st, color);
                if (s.cp >= 0x222E) {
                    const one = p.f.shape(0x222B, .roman);
                    const wide = INTEGRAL_STEP * @as(f32, @floatFromInt(count - 1));
                    const cx = x + s.advance * e / 2;
                    const cy = y - (one.ascent - one.descent) / 2 * e;
                    const rx = (0.13 + wide / 2) * e;
                    var pts: [41]Vec2 = undefined;
                    for (&pts, 0..) |*o, k| {
                        const a = @as(f32, @floatFromInt(k)) * std.math.tau / 40;
                        o.* = .{ .x = cx + rx * @cos(a), .y = cy + 0.13 * e * @sin(a) };
                    }
                    try p.l.polyline(&pts, STROKE * 0.8 * e, color);
                }
            },
            .sign => {
                var it: signs.Lines = .{ .s = signs.find(s.cp).? };
                var buf: [64]math.Point = undefined;
                while (it.next(&buf)) |line| {
                    if (line.dot > 0) {
                        try p.l.circle(x + line.points[0].x * e, mid + line.points[0].y * e, line.dot * e, color);
                        continue;
                    }
                    var pts: [64]Vec2 = undefined;
                    for (pts[0..line.points.len], line.points) |*a, b| a.* = .{ .x = x + b.x * e, .y = mid + b.y * e };
                    try p.l.polyline(pts[0..line.points.len], STROKE * e, color);
                }
            },
        }
    }

    // ── Pictures ─────────────────────────────────────────────────────────

    fn picture(p: *Painter, leaf: dl.Leaf, it: dl.Item, x: f32) Error!void {
        const c = p.c;
        const alt = p.lay.doc.source[it.start..it.end];
        const state: Picture = if (p.f.pictures) |s| s.get(s.ctx, it.aux) else .loading;
        const top = p.o.y + it.baseline;
        var box: Rect = undefined;
        var value: []const u8 = "";
        switch (state) {
            .ready => |r| {
                const k = @min(1, it.w / @max(r.w, 1));
                const h = r.h * k;
                box = .{ .x = x, .y = top + 4 - h, .w = it.w, .h = h };
                try p.l.image(r.id, box, .{ .radius = 8 });
                if (p.over(box)) try p.l.outline(box, 8, 1.5, c.accent);
            },
            else => {
                const h = it.font.size + 10;
                box = .{ .x = x, .y = top + 4 - h, .w = it.w, .h = h };
                try p.l.roundRect(box, 6, c.chip);
                const broken = state == .failed;
                value = if (broken) state.failed else "Loading";
                try p.icon(if (broken) .broken else .picture, x + 14, box.y + h / 2, 15, if (broken) c.warn else c.muted);
                const words_ = if (alt.len > 0) alt else value;
                try p.f.sys.label(p.l, .{ .x = x + 26, .y = box.y, .w = @max(0, box.w - 32), .h = h }, words_, Fonts.style(it.font), c.muted, .left);
            },
        }
        const at = it.start;
        try p.add(.{ .id = idOf(.open_image, at, 0), .role = .image, .action = .open_image, .label = if (alt.len > 0) alt else "Picture", .value = value, .rect = box, .enabled = state == .ready, .block = leaf.block, .link = it.aux, .region = leaf.region, .at = at });
    }

    // ── Over the text ────────────────────────────────────────────────────

    fn frames(p: *Painter) Error!void {
        const from, const to = p.regions();
        for (from..to) |i| {
            const r = p.lay.regions()[i];
            const index: u32 = @intCast(i);
            const box = p.regionRect(r);
            if (r.maxScroll() > 0) try p.fades(r, if (r.kind == .code) p.c.code_solid else p.c.surface);
            switch (r.kind) {
                .code => {
                    try p.codeHeader(r, index, box);
                    if (r.foldable) try p.codeFooter(r, index, box);
                    try p.l.outline(box, RADIUS, 1, p.c.code_line);
                },
                .table => {
                    try p.l.outline(box, RADIUS, 1, p.c.line);
                    try p.tableTools(r, index, box);
                },
                .math, .figure => {},
            }
            if (r.maxScroll() > 0) try p.scrollbar(r, index);
        }
    }

    /// Content that goes on beyond an edge fades out there.
    fn fades(p: *Painter, r: dl.Region, ground: Color) Error!void {
        const w = p.windowRect(r);
        const d = @min(28, w.w / 3);
        // (not into the round corners of a code block)
        const inner = Rect.init(w.x, w.y + 1, w.w, @max(0, w.h - if (r.kind == .code and !r.foldable) @as(f32, 8) else 2));
        if (r.scroll_x > 0.5) try p.l.gradient(.{ .x = inner.x, .y = inner.y, .w = d, .h = inner.h }, 0, alpha(ground, 0.94), alpha(ground, 0), .right);
        if (r.scroll_x < r.maxScroll() - 0.5) try p.l.gradient(.{ .x = inner.right() - d, .y = inner.y, .w = d, .h = inner.h }, 0, alpha(ground, 0), alpha(ground, 0.94), .right);
    }

    fn scrollbar(p: *Painter, r: dl.Region, index: u32) Error!void {
        if (p.o.still) return;
        const w = p.windowRect(r);
        const track = Rect.init(w.x + 8, w.bottom() - 11, @max(0, w.w - 16), 10);
        const thumb = thumbWidth(r, track.w);
        const k = std.math.clamp(r.scroll_x / r.maxScroll(), 0, 1);
        const at = p.lay.doc.blocks[r.block].src_start;
        const id = idOf(.scroll, at, 0);
        const hot = p.over(track) or p.o.focus == id;
        const h: f32 = if (hot) 6 else 4;
        const y = track.y + (track.h - h) / 2;
        if (hot) try p.l.roundRect(.{ .x = track.x, .y = y, .w = track.w, .h = h }, h / 2, p.c.hover);
        try p.l.roundRect(.{ .x = track.x + (track.w - thumb) * k, .y = y, .w = thumb, .h = h }, h / 2, alpha(p.c.muted, if (hot) 0.9 else 0.55));
        const what = switch (r.kind) {
            .code => "Scroll code sideways",
            .table => "Scroll table sideways",
            .math => "Scroll formula sideways",
            .figure => "Scroll picture sideways",
        };
        try p.add(.{ .id = id, .role = .scrollbar, .action = .scroll, .label = what, .value = try p.out.string("{d}%", .{@as(u32, @intFromFloat(@round(k * 100)))}), .rect = track, .block = r.block, .region = index, .at = at });
    }

    const BUTTON = 26;

    fn tool(p: *Painter, box: Rect, which: Icon, action: Action, role: Role, label: []const u8, r: dl.Region, index: u32, on: ?bool) Error!void {
        if (p.o.still) return;
        const at = p.lay.doc.blocks[r.block].src_start;
        const id = idOf(action, at, 0);
        const done = p.o.done == id;
        if (p.over(box)) try p.l.roundRect(box, 6, p.c.hover) else if (on == true) try p.l.roundRect(box, 6, p.c.chip);
        const color = if (done or on == true) p.c.accent else if (p.over(box)) p.c.text else p.c.muted;
        try p.icon(if (done) .tick else which, box.x + box.w / 2, box.y + box.h / 2, 16, color);
        try p.add(.{ .id = id, .role = role, .action = action, .label = if (done) "Copied" else label, .rect = box, .checked = on, .block = r.block, .region = index, .at = at });
    }

    fn codeHeader(p: *Painter, r: dl.Region, index: u32, box: Rect) Error!void {
        if (!p.l.visible(.{ .x = box.x, .y = box.y, .w = box.w, .h = r.top })) return;
        const doc = p.lay.doc;
        const b = doc.blocks[r.block];
        var x = box.right() - 6;
        const y = box.y + (r.top - BUTTON) / 2;
        // Copying first: it is the last to go when there is no room.
        const tools = [_]struct { Icon, Action, Role, []const u8 }{
            .{ .copy, .copy_code, .button, "Copy code" },
            .{ .download, .download_code, .button, "Download code" },
            .{ .wrap, .wrap_code, .toggle, "Wrap lines" },
        };
        for (tools) |t| {
            if (x - BUTTON < box.x + 6) break;
            x -= BUTTON;
            try p.tool(.{ .x = x, .y = y, .w = BUTTON, .h = BUTTON }, t[0], t[1], t[2], t[3], r, index, if (t[1] == .wrap_code) r.wrapped else null);
            x -= 2;
        }
        const title = doc.title(b);
        const given = doc.language(b);
        const name = if (title.len > 0) title else if (r.lang != .plain) r.lang.label() else if (given.len > 0) given else "Text";
        const pad = p.lay.o.theme.code_pad;
        try p.f.sys.label(p.l, .{ .x = box.x + pad, .y = box.y, .w = @max(0, x - box.x - pad - 4), .h = r.top }, name, .{ .size = p.lay.o.theme.size * 0.84, .weight = .medium }, p.c.muted, .left);
    }

    fn codeFooter(p: *Painter, r: dl.Region, index: u32, box: Rect) Error!void {
        if (p.o.still) return;
        const h = p.lay.o.theme.code_footer;
        const foot = Rect.init(box.x, box.bottom() - h, box.w, h);
        const more = r.hidden > 0;
        if (more) {
            // The last lines fade: there is more below.
            const d = @min(44, box.h - r.top - h);
            try p.l.gradient(.{ .x = box.x + 1, .y = foot.y - d, .w = @max(0, box.w - 2), .h = d }, 0, alpha(p.c.code_solid, 0), alpha(p.c.code_solid, 0.92), .down);
        }
        if (!p.l.visible(foot)) return;
        const at = p.lay.doc.blocks[r.block].src_start;
        const id = idOf(.fold_code, at, 0);
        const hot = p.over(foot) or p.o.focus == id;
        try p.l.roundRectEx(foot, .{ 0, 0, RADIUS, RADIUS }, if (hot) p.c.hover else p.c.code_head);
        const s = if (more) try p.out.string("Show {d} more line{s}", .{ r.hidden, if (r.hidden == 1) "" else "s" }) else "Show fewer lines";
        const st: text.Style = .{ .size = p.lay.o.theme.size * 0.84, .weight = .medium };
        const w = @min(p.f.sys.measure(s, st), @max(0, foot.w - 40));
        const color = if (hot) p.c.text else p.c.muted;
        const x = foot.x + (foot.w - w - 20) / 2;
        try p.f.sys.label(p.l, .{ .x = x, .y = foot.y, .w = w + 1, .h = h }, s, st, color, .left);
        try p.icon(if (more) .down else .up, x + w + 14, foot.y + h / 2, 14, color);
        try p.add(.{ .id = id, .role = .button, .action = .fold_code, .label = s, .rect = foot, .expanded = !more, .block = r.block, .region = index, .at = at });
    }

    /// Buttons over a table's corner, while the pointer is on the table.
    fn tableTools(p: *Painter, r: dl.Region, index: u32, box: Rect) Error!void {
        if (p.o.still) return;
        const at = p.lay.doc.blocks[r.block].src_start;
        const tools = [_]struct { Icon, Action, []const u8 }{
            .{ .copy, .copy_table, "Copy table" },
            .{ .download, .download_table, "Download table" },
            .{ .enlarge, .enlarge_table, "Enlarge table" },
        };
        const w: f32 = BUTTON * tools.len + 4;
        const sheet = Rect.init(@max(box.x, box.right() - w - 6), box.y - 16, w, BUTTON + 4);
        var show = p.over(box) or p.over(sheet);
        for (tools) |t| show = show or p.o.focus == idOf(t[1], at, 0) or p.o.done == idOf(t[1], at, 0);
        if (show) {
            try p.l.shadow(sheet, 8, 8, 0, 3, .{ 0, 0, 0, 0.30 });
            try p.l.roundRect(sheet, 8, p.c.code_solid);
            try p.l.outline(sheet, 8, 1, p.c.line);
        }
        for (tools, 0..) |t, i| {
            const b = Rect.init(sheet.x + 2 + BUTTON * @as(f32, @floatFromInt(i)), sheet.y + 2, BUTTON, BUTTON);
            if (show) try p.tool(b, t[0], t[1], .button, t[2], r, index, null) else try p.add(.{ .id = idOf(t[1], at, 0), .role = .button, .action = t[1], .label = t[2], .rect = b, .shown = false, .block = r.block, .region = index, .at = at });
        }
    }

    // ── The writing mark ─────────────────────────────────────────────────

    fn cursor(p: *Painter, strength: f32) Error!void {
        const all = p.lay.leaves();
        const size = p.lay.o.theme.size;
        var x: f32 = 0;
        var base: f32 = size * 1.15;
        var left = false;
        if (all.len > 0) {
            const leaf = all[all.len - 1];
            const items = p.lay.leafItems(leaf);
            const t = p.lay.o.theme;
            x = leaf.x;
            base = leaf.y + size * 1.15;
            if (items.len > leaf.decor) {
                const it = items[items.len - 1];
                base = it.baseline;
                if (it.style.sup) base += it.font.size * 0.5;
                if (it.style.sub) base -= it.font.size * 0.22;
                left = it.font.rtl;
                x = if (left) it.x - 5 else it.x + it.w + 3;
            } else if (leaf.kind == .code) {
                x = leaf.x + t.code_pad;
                base = leaf.y + t.code_header + t.code_top + size;
            }
            if (leaf.region != NONE) {
                const r = p.lay.regions()[leaf.region];
                x = @min(x - r.scroll_x, r.x + r.w - 6);
                // Lines are arriving that do not show.
                if (r.hidden > 0) base = r.y + r.h - t.code_footer - t.code_pad;
            }
        }
        const box = Rect.init(p.o.x + x, p.o.y + base - size * 0.86, 3, size * 1.08);
        try p.l.glow(box, 1.5, 6, alpha(p.c.accent, 0.30 * strength));
        try p.l.roundRect(box, 1.5, alpha(p.c.accent, strength));
    }

    // ── Small things ─────────────────────────────────────────────────────

    fn over(p: *Painter, r: Rect) bool {
        const m = p.o.pointer orelse return false;
        return r.contains(m.x, m.y) and p.l.clipRect().contains(m.x, m.y);
    }

    /// The part of a box that shows, null if none does.
    fn visible(p: *Painter, r: Rect) ?Rect {
        const v = r.intersect(p.l.clipRect());
        return if (v.w <= 0 or v.h <= 0) null else v;
    }

    /// Note an element that shows, and mark it when it has the focus.
    fn add(p: *Painter, e: Element) Error!void {
        const box = p.visible(e.rect) orelse return;
        if (p.o.focus == e.id) try p.l.outline(e.rect.inset(-2), 6, 1.5, p.c.accent);
        if (p.out.n == p.out.elements.len) return error.OutputFull;
        p.out.elements[p.out.n] = e;
        p.out.elements[p.out.n].rect = box;
        p.out.n += 1;
    }

    fn icon(p: *Painter, which: Icon, cx: f32, cy: f32, size: f32, color: Color) Error!void {
        const k = size / 16;
        const x = cx - size / 2;
        const y = cy - size / 2;
        const lines: []const []const [2]f32 = switch (which) {
            .copy => &.{
                &.{ .{ 6, 5.5 }, .{ 13.2, 5.5 }, .{ 13.2, 13.5 }, .{ 6, 13.5 }, .{ 6, 5.5 } },
                &.{ .{ 3.8, 10.5 }, .{ 2.8, 10.5 }, .{ 2.8, 2.5 }, .{ 10, 2.5 }, .{ 10, 3.3 } },
            },
            .tick => &.{&.{ .{ 3.2, 8.6 }, .{ 6.6, 12 }, .{ 12.8, 4.6 } }},
            .download => &.{
                &.{ .{ 8, 2.4 }, .{ 8, 10 } },
                &.{ .{ 4.8, 7 }, .{ 8, 10.2 }, .{ 11.2, 7 } },
                &.{ .{ 2.8, 11 }, .{ 2.8, 13.4 }, .{ 13.2, 13.4 }, .{ 13.2, 11 } },
            },
            .wrap => &.{
                &.{ .{ 2.5, 3.6 }, .{ 13.5, 3.6 } },
                &.{ .{ 2.5, 8 }, .{ 11.4, 8 }, .{ 13.2, 8.9 }, .{ 13.6, 10.2 }, .{ 13.2, 11.5 }, .{ 11.4, 12.4 }, .{ 8, 12.4 } },
                &.{ .{ 9.8, 10.4 }, .{ 7.8, 12.4 }, .{ 9.8, 14.4 } },
                &.{ .{ 2.5, 12.4 }, .{ 5, 12.4 } },
            },
            .down => &.{&.{ .{ 4, 6.4 }, .{ 8, 10.4 }, .{ 12, 6.4 } }},
            .up => &.{&.{ .{ 4, 9.8 }, .{ 8, 5.8 }, .{ 12, 9.8 } }},
            .enlarge => &.{
                &.{ .{ 9.4, 2.8 }, .{ 13.2, 2.8 }, .{ 13.2, 6.6 } },
                &.{ .{ 13, 3 }, .{ 9.2, 6.8 } },
                &.{ .{ 6.6, 13.2 }, .{ 2.8, 13.2 }, .{ 2.8, 9.4 } },
                &.{ .{ 3, 13 }, .{ 6.8, 9.2 } },
            },
            .picture, .broken => &.{
                &.{ .{ 2.2, 3 }, .{ 13.8, 3 }, .{ 13.8, 13 }, .{ 2.2, 13 }, .{ 2.2, 3 } },
                if (which == .picture) &.{ .{ 2.6, 11.4 }, .{ 6, 7.6 }, .{ 8.6, 10.4 }, .{ 10.4, 8.6 }, .{ 13.4, 11.4 } } else &.{ .{ 5.6, 5.6 }, .{ 10.4, 10.4 } },
                if (which == .picture) &.{ .{ 10.4, 5.8 }, .{ 10.5, 5.8 } } else &.{ .{ 10.4, 5.6 }, .{ 5.6, 10.4 } },
            },
        };
        for (lines) |line| {
            var pts: [8]Vec2 = undefined;
            for (pts[0..line.len], line) |*a, b| a.* = .{ .x = x + b[0] * k, .y = y + b[1] * k };
            try p.l.polyline(pts[0..line.len], 1.35 * k, color);
        }
    }
};

const RADIUS = 10;
/// Thickness of drawn signs, in em: that of the interface font's own.
const STROKE = 0.072;

/// A line that fades out at both ends.
fn glassLine(l: *canvas.List, x: f32, y: f32, w: f32, color: Color) Error!void {
    const strong = alpha(color, @min(1, color[3] * 1.8));
    try l.gradient(.{ .x = x, .y = y, .w = w / 2, .h = 1 }, 0, alpha(color, 0), strong, .right);
    try l.gradient(.{ .x = x + w / 2, .y = y, .w = w / 2, .h = 1 }, 0, strong, alpha(color, 0), .right);
}

test {
    _ = @import("view_test.sig");
}
