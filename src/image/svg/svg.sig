//! @zpm/svg — an allocator-free SVG renderer into premultiplied BGRA8.
//!
//! Layer 0: pure computation, no allocator, no platform dependencies.
//!
//!     var doc = try svg.Document.parse(text, &parse_storage);
//!     const size = doc.size();               // intrinsic, in CSS px
//!     _ = try doc.render(.{ .px = pixels, .width = w, .height = h, .stride = w * 4 },
//!                        .{ .current_color = tint }, &scratch);
//!
//! or `svg.render(text, target, options, scratch)` in one call. The
//! document's viewport fills the target (or `Options.viewport`), so any
//! scale is one target size away; the viewBox fits by preserveAspectRatio.
//! All memory is the caller's: `parse` keeps the element tree in
//! `storageFor(text)` bytes, `render` bumps through `scratch` (geometry,
//! edges, coverage band, then one width x height x 4 layer per nesting of
//! group opacity, masks and blend modes, and a width x height byte mask per
//! nesting of clips; `scratchFor` gives a size).
//!
//! Rendered: path data (every command), rect (rx/ry), circle, ellipse,
//! line, polyline, polygon; g, a, switch (first child), defs, nested svg
//! (viewport clip), use (of elements, symbol and svg), symbol; transforms;
//! viewBox and preserveAspectRatio; presentation attributes, the `style`
//! attribute and `<style>` sheets (see css.sig), with !important and
//! `inherit`; fill and stroke (colour, currentColor, url() with fallback),
//! fill/stroke-opacity, fill-rule, stroke-width/linecap/linejoin
//! (miter-clip, arcs as miter)/miterlimit/dasharray/dashoffset,
//! vector-effect: non-scaling-stroke, paint-order; linear and radial
//! gradients (href inheritance, units, gradientTransform, spreadMethod,
//! focal point and fr); patterns (units, content units, viewBox,
//! patternTransform, href); clip-path (clipPathUnits, clip-rule, nested
//! clip-path on the clipPath, use inside), mask (luminance or mask-type
//! alpha, maskUnits, maskContentUnits); opacity; mix-blend-mode; display,
//! visibility, overflow; image with a PNG data: URI (preserveAspectRatio,
//! image-rendering); colours per color.sig.
//!
//! Apple's compiled symbol SVGs (asset-catalog vector glyphs: paths with
//! `monochrome-N`, `hierarchical-N:level` and `multicolor-N:colorName`
//! classes, `-sfsymbols-*` properties in the sheet) render as their layers
//! filled in the symbol rendering mode's colours, whatever fill and stroke
//! the paths carry (they hold a hairline preview stroke); a layer whose
//! class has `-sfsymbols-clear-behind: true` erases what the symbol drew
//! under it. See `Options` for the mode and palette.
//!
//! Not rendered: text, markers, filters, foreignObject, external
//! references, scripting and animation (e.g. `data-*` keyframes).

const vector = @import("vector");
const png = @import("png_decode");
pub const syntax = @import("parse.sig");
const syn = syntax;
pub const color = @import("color.sig");
pub const xml = @import("xml.sig");
pub const css = @import("css.sig");

const Pt = vector.Pt;
const Mat = vector.Mat;
const Rect = vector.Rect;
const IRect = vector.IRect;
const Rgba = color.Rgba;
const Tag = xml.Tag;
const none = xml.none;

pub const Error = xml.Error || error{ NoSvgRoot, OutOfScratch, BadTarget };

/// The caller's pixels: premultiplied BGRA8, rows `stride` bytes apart.
pub const Target = struct {
    px: []u8,
    width: u32,
    height: u32,
    stride: usize,
};

pub const SymbolMode = enum { monochrome, hierarchical, multicolor };

pub const Options = struct {
    /// currentColor, and the colour of symbols and template images.
    current_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    /// Where the SVG viewport goes in the target, in pixels (the whole
    /// target when null).
    viewport: ?Rect = null,
    /// How color(display-p3 ...) is taken.
    p3: color.P3Mode = .convert,
    /// Render every pixel as current_color with the image's alpha (a
    /// template image).
    template: bool = false,
    /// Render Apple symbol SVGs by their layer classes.
    symbols: bool = true,
    symbol_mode: SymbolMode = .monochrome,
    /// multicolor's tintColor (current_color when null) and labelColor.
    tint_color: ?Rgba = null,
    label_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0.85 },
    /// hierarchical's opacity for primary, secondary, tertiary, quaternary.
    hierarchy: [4]f32 = .{ 1, 0.5, 0.25, 0.18 },
    /// Curve flatness in pixels.
    tolerance: f32 = 0.1,
    /// Fixed capacities carved from scratch.
    max_points: u32 = 32768,
    max_contours: u32 = 4096,
    max_edges: u32 = 65536,
    band_floats: u32 = 65536,
};

pub const Stats = struct {
    /// Some geometry did not fit (points or edges): the image is partial.
    truncated: bool = false,
    /// Some effect (layer, mask, clip, image) did not fit in scratch and
    /// was drawn without it or skipped.
    effects_skipped: u32 = 0,
};

/// Bytes `render` needs for its fixed parts plus `layers` full-size
/// layers and masks at width x height.
pub fn scratchFor(width: u32, height: u32, layers: u32) usize {
    const o = Options{};
    const base = @as(usize, o.max_points) * @sizeOf(Pt) + @as(usize, o.max_contours) * @sizeOf(vector.Contour) +
        @as(usize, o.max_edges) * @sizeOf(vector.Edge) + @as(usize, @max(o.band_floats, (width + 2) * 2)) * 4;
    return base + @as(usize, layers) * @as(usize, width) * height * 5 + 64 * 1024;
}

/// Bytes `Document.parse` needs for `src`.
pub fn storageFor(src: []const u8) usize {
    const c = xml.counts(src);
    var braces: usize = 0;
    for (src) |ch| if (ch == '{') {
        braces += 1;
    };
    return c.nodes * @sizeOf(xml.Node) + c.attrs * @sizeOf(xml.Attr) + (braces * 4 + 8) * @sizeOf(css.Rule) + 64;
}

/// Bump allocation inside the caller's buffer, released in LIFO order.
const Arena = struct {
    buf: []u8,
    top: usize = 0,

    fn alloc(a: *Arena, comptime T: type, n: usize) ?[]T {
        const base = @intFromPtr(a.buf.ptr);
        const al = @alignOf(T);
        const start = ((base + a.top + al - 1) & ~@as(usize, al - 1)) - base;
        const bytes = n * @sizeOf(T);
        if (start + bytes > a.buf.len) return null;
        a.top = start + bytes;
        const p: [*]T = @ptrCast(@alignCast(a.buf.ptr + start));
        return p[0..n];
    }
    fn rest(a: *Arena) []u8 {
        return a.buf[a.top..];
    }
};

pub const Size = struct { w: f32, h: f32 };

pub const Document = struct {
    doc: xml.Doc,
    sheet: css.Sheet,
    root: u32,
    /// An Apple symbol: some element has a `monochrome-N` class.
    is_symbol: bool,

    pub fn parse(src: []const u8, storage: []u8) Error!Document {
        var ar = Arena{ .buf = storage };
        const c = xml.counts(src);
        const nodes = ar.alloc(xml.Node, @max(c.nodes, 1)) orelse return error.OutOfScratch;
        const attrs = ar.alloc(xml.Attr, @max(c.attrs, 1)) orelse return error.OutOfScratch;
        const d = try xml.parseDoc(src, nodes, attrs);
        var root: u32 = none;
        var i: u32 = 0;
        while (i < d.n_nodes) : (i += 1) if (d.node(i).tag == .svg) {
            root = i;
            break;
        };
        if (root == none) return error.NoSvgRoot;
        var braces: usize = 0;
        var is_symbol = false;
        i = 0;
        while (i < d.n_nodes) : (i += 1) {
            if (d.node(i).tag == .style) {
                for (d.inner(i)) |ch| if (ch == '{') {
                    braces += 1;
                };
            }
            if (d.attr(i, "class")) |cl| {
                if (indexOfStr(cl, "monochrome-") != null) is_symbol = true;
            }
        }
        const rules = ar.alloc(css.Rule, braces * 4 + 8) orelse return error.OutOfScratch;
        var sheet = css.Sheet.init(rules);
        i = 0;
        while (i < d.n_nodes) : (i += 1) {
            if (d.node(i).tag != .style) continue;
            if (d.attr(i, "type")) |t| if (!syn.eql(syn.trim(t), "text/css") and syn.trim(t).len > 0) continue;
            sheet.add(d.inner(i));
        }
        return .{ .doc = d, .sheet = sheet, .root = root, .is_symbol = is_symbol };
    }

    /// The intrinsic size: width and height (absolute units), else the
    /// viewBox's, else 100 x 100.
    pub fn size(d: *const Document) Size {
        const vb = if (d.doc.attr(d.root, "viewBox")) |v| syn.viewBox(v) else null;
        var w: ?f32 = null;
        var h: ?f32 = null;
        if (d.doc.attr(d.root, "width")) |s| if (syn.length(s)) |l| if (l.unit != .percent) {
            w = l.resolve(0, 16);
        };
        if (d.doc.attr(d.root, "height")) |s| if (syn.length(s)) |l| if (l.unit != .percent) {
            h = l.resolve(0, 16);
        };
        if (vb) |b| {
            if (w == null and h == null) return .{ .w = b.w, .h = b.h };
            if (w == null) w = h.? * b.w / b.h;
            if (h == null) h = w.? * b.h / b.w;
        }
        return .{ .w = w orelse 100, .h = h orelse 100 };
    }

    pub fn render(d: *const Document, target: Target, opts: Options, scratch: []u8) Error!Stats {
        if (target.width == 0 or target.height == 0) return .{};
        if (target.stride < @as(usize, target.width) * 4 or target.px.len < target.stride * (target.height - 1) + @as(usize, target.width) * 4)
            return error.BadTarget;
        var ar = Arena{ .buf = scratch };
        const pts = ar.alloc(Pt, opts.max_points) orelse return error.OutOfScratch;
        const conts = ar.alloc(vector.Contour, opts.max_contours) orelse return error.OutOfScratch;
        const edges = ar.alloc(vector.Edge, opts.max_edges) orelse return error.OutOfScratch;
        const acc = ar.alloc(f32, @max(opts.band_floats, (target.width + 2) * 2)) orelse return error.OutOfScratch;
        var canvas = vector.Canvas.init(target.px, target.width, target.height, target.stride);
        var r = Renderer{
            .d = d,
            .o = &opts,
            .ar = ar,
            .canvas = &canvas,
            .poly = vector.Poly.init(pts, conts),
            .ras = vector.Raster.init(edges),
            .acc = acc,
            .w = target.width,
            .h = target.height,
            .symbol = opts.symbols and d.is_symbol,
        };
        r.renderRoot();
        return r.stats;
    }
};

/// Parses and renders in one call; the parse storage comes from `scratch`.
pub fn render(src: []const u8, target: Target, opts: Options, scratch: []u8) Error!Stats {
    var ar = Arena{ .buf = scratch };
    const need = storageFor(src);
    const st = ar.alloc(u8, need) orelse return error.OutOfScratch;
    const d = try Document.parse(src, st);
    return d.render(target, opts, ar.rest());
}

fn indexOfStr(s: []const u8, n: []const u8) ?usize {
    if (n.len > s.len) return null;
    var i: usize = 0;
    while (i + n.len <= s.len) : (i += 1) if (syn.eql(s[i..][0..n.len], n)) return i;
    return null;
}

// ── Styles ─────────────────────────────────────────────────────────

const PaintKind = enum { none, color, current, url };

const PaintSpec = struct {
    kind: PaintKind = .none,
    c: Rgba = .{ .r = 0, .g = 0, .b = 0 },
    url: []const u8 = "",
    /// The fallback after url(): none, a colour or currentColor.
    fb: PaintKind = .none,
    fbc: Rgba = .{ .r = 0, .g = 0, .b = 0 },
};

const Style = struct {
    // inherited
    fill: PaintSpec = .{ .kind = .color },
    fill_opacity: f32 = 1,
    fill_rule: vector.Rule = .nonzero,
    stroke: PaintSpec = .{},
    stroke_opacity: f32 = 1,
    stroke_width: f32 = 1,
    cap: vector.Cap = .butt,
    join: vector.Join = .miter,
    miter: f32 = 4,
    dasharray: []const u8 = "",
    dashoffset: f32 = 0,
    col: Rgba = .{ .r = 0, .g = 0, .b = 0 },
    visible: bool = true,
    clip_rule: vector.Rule = .nonzero,
    stroke_first: bool = false,
    font_size: f32 = 16,
    nearest: bool = false,
    // not inherited
    opacity: f32 = 1,
    display: bool = true,
    clip_path: []const u8 = "",
    mask: []const u8 = "",
    blend: vector.Blend = .normal,
    stop_color: Rgba = .{ .r = 0, .g = 0, .b = 0 },
    stop_opacity: f32 = 1,
    overflow_visible: bool = false,
    clear_behind: bool = false,
    mask_alpha: bool = false,
    non_scaling: bool = false,

    fn resetNonInherited(s: *Style) void {
        const d = Style{};
        s.opacity = d.opacity;
        s.display = d.display;
        s.clip_path = d.clip_path;
        s.mask = d.mask;
        s.blend = d.blend;
        s.stop_color = d.stop_color;
        s.stop_opacity = d.stop_opacity;
        s.overflow_visible = d.overflow_visible;
        s.clear_behind = d.clear_behind;
        s.mask_alpha = d.mask_alpha;
        s.non_scaling = d.non_scaling;
    }
};

fn unit01(s: []const u8) ?f32 {
    var sc = syn.Scanner{ .s = syn.trim(s) };
    var v = sc.number() orelse return null;
    if (sc.peek() == '%') {
        v /= 100;
        sc.i += 1;
    }
    if (!sc.eof()) return null;
    return @min(@max(v, 0), 1);
}

/// "url(#id)" → "id".
fn urlId(s_in: []const u8) ?struct { id: []const u8, rest: []const u8 } {
    const s = syn.trim(s_in);
    if (!syn.startsWith(s, "url(")) return null;
    const close = indexOfStr(s, ")") orelse return null;
    var id = syn.trim(s[4..close]);
    if (id.len >= 2 and (id[0] == '"' or id[0] == '\'')) id = id[1 .. id.len - 1];
    if (id.len > 0 and id[0] == '#') id = id[1..] else {
        // url(file.svg#id) is external: unsupported, but keep the id.
        if (indexOfStr(id, "#")) |h| id = id[h + 1 ..] else id = "";
    }
    return .{ .id = id, .rest = syn.trim(s[close + 1 ..]) };
}

// ── The renderer ───────────────────────────────────────────────────

const Renderer = struct {
    d: *const Document,
    o: *const Options,
    ar: Arena,
    canvas: *vector.Canvas,
    mask: ?*vector.Mask = null,
    poly: vector.Poly,
    ras: vector.Raster,
    acc: []f32,
    w: u32,
    h: u32,
    vp_w: f32 = 100,
    vp_h: f32 = 100,
    depth: u32 = 0,
    symbol: bool,
    stats: Stats = .{},

    fn doc(r: *const Renderer) *const xml.Doc {
        return &r.d.doc;
    }

    fn baseStyle(r: *const Renderer) Style {
        var s = Style{};
        s.col = r.o.current_color;
        return s;
    }

    fn bounds(r: *const Renderer) IRect {
        return IRect.wh(r.w, r.h);
    }

    // ── cascade ──

    fn computeStyle(r: *Renderer, node: u32, parent: *const Style) Style {
        var st = parent.*;
        st.resetNonInherited();
        const dc = r.doc();
        for (dc.attrsOf(node)) |a| {
            if (syn.eql(a.name, "style") or syn.eql(a.name, "class") or syn.eql(a.name, "id")) continue;
            r.setProp(&st, parent, a.name, a.value);
        }
        const sh = &r.d.sheet;
        var idx: [128]u16 = undefined;
        var k: usize = 0;
        if (sh.n > 0) {
            var i: u32 = 0;
            while (i < sh.n) : (i += 1) {
                if (k < idx.len and css.matches(dc, node, sh.rules[i].sel)) {
                    // Insertion by specificity, stable.
                    var j = k;
                    while (j > 0 and sh.rules[idx[j - 1]].spec > sh.rules[i].spec) : (j -= 1) idx[j] = idx[j - 1];
                    idx[j] = @intCast(i);
                    k += 1;
                }
            }
        }
        const inline_style = dc.attr(node, "style");
        for (idx[0..k]) |ri| r.applyDecls(&st, parent, sh.rules[ri].decls, false);
        if (inline_style) |s| r.applyDecls(&st, parent, s, false);
        for (idx[0..k]) |ri| r.applyDecls(&st, parent, sh.rules[ri].decls, true);
        if (inline_style) |s| r.applyDecls(&st, parent, s, true);
        return st;
    }

    fn applyDecls(r: *Renderer, st: *Style, parent: *const Style, text: []const u8, important: bool) void {
        var it = css.Decls{ .s = text };
        while (it.next()) |dcl| {
            if (dcl.important != important) continue;
            r.setProp(st, parent, dcl.name, dcl.value);
        }
    }

    fn parsePaint(r: *Renderer, v: []const u8, st: *const Style) ?PaintSpec {
        const s = syn.trim(v);
        if (syn.eql(s, "none")) return .{ .kind = .none };
        if (urlId(s)) |u| {
            var p = PaintSpec{ .kind = .url, .url = u.id };
            if (u.rest.len > 0) {
                if (syn.eql(u.rest, "none")) {
                    p.fb = .none;
                } else if (color.parseColor(u.rest, r.o.p3)) |c| switch (c) {
                    .current => p.fb = .current,
                    .rgba => |x| {
                        p.fb = .color;
                        p.fbc = x;
                    },
                };
            }
            return p;
        }
        _ = st;
        const c = color.parseColor(s, r.o.p3) orelse return null;
        return switch (c) {
            .current => .{ .kind = .current },
            .rgba => |x| .{ .kind = .color, .c = x },
        };
    }

    fn diag(r: *const Renderer) f32 {
        return @sqrt((r.vp_w * r.vp_w + r.vp_h * r.vp_h) / 2);
    }

    fn setProp(r: *Renderer, st: *Style, parent: *const Style, name: []const u8, value_in: []const u8) void {
        const v = syn.trim(value_in);
        const inherit = syn.eql(v, "inherit");
        const P = struct {
            fn is(n: []const u8, x: []const u8) bool {
                return syn.eql(n, x);
            }
        };
        if (P.is(name, "fill")) {
            if (inherit) st.fill = parent.fill else if (r.parsePaint(v, st)) |p| {
                st.fill = p;
            }
        } else if (P.is(name, "stroke")) {
            if (inherit) st.stroke = parent.stroke else if (r.parsePaint(v, st)) |p| {
                st.stroke = p;
            }
        } else if (P.is(name, "fill-opacity")) {
            if (inherit) st.fill_opacity = parent.fill_opacity else if (unit01(v)) |x| {
                st.fill_opacity = x;
            }
        } else if (P.is(name, "stroke-opacity")) {
            if (inherit) st.stroke_opacity = parent.stroke_opacity else if (unit01(v)) |x| {
                st.stroke_opacity = x;
            }
        } else if (P.is(name, "opacity")) {
            if (inherit) st.opacity = parent.opacity else if (unit01(v)) |x| {
                st.opacity = x;
            }
        } else if (P.is(name, "fill-rule")) {
            if (inherit) st.fill_rule = parent.fill_rule else if (P.is(v, "evenodd")) {
                st.fill_rule = .even_odd;
            } else if (P.is(v, "nonzero")) st.fill_rule = .nonzero;
        } else if (P.is(name, "clip-rule")) {
            if (inherit) st.clip_rule = parent.clip_rule else if (P.is(v, "evenodd")) {
                st.clip_rule = .even_odd;
            } else if (P.is(v, "nonzero")) st.clip_rule = .nonzero;
        } else if (P.is(name, "stroke-width")) {
            if (inherit) st.stroke_width = parent.stroke_width else if (syn.length(v)) |l| {
                const x = l.resolve(r.diag(), st.font_size);
                if (x >= 0) st.stroke_width = x;
            }
        } else if (P.is(name, "stroke-linecap")) {
            if (inherit) st.cap = parent.cap else if (P.is(v, "butt")) {
                st.cap = .butt;
            } else if (P.is(v, "round")) {
                st.cap = .round;
            } else if (P.is(v, "square")) st.cap = .square;
        } else if (P.is(name, "stroke-linejoin")) {
            if (inherit) st.join = parent.join else if (P.is(v, "miter") or P.is(v, "arcs")) {
                st.join = .miter;
            } else if (P.is(v, "miter-clip")) {
                st.join = .miter_clip;
            } else if (P.is(v, "round")) {
                st.join = .round;
            } else if (P.is(v, "bevel")) st.join = .bevel;
        } else if (P.is(name, "stroke-miterlimit")) {
            if (inherit) st.miter = parent.miter else if (syn.number(v)) |x| {
                if (x >= 1) st.miter = x;
            }
        } else if (P.is(name, "stroke-dasharray")) {
            st.dasharray = if (inherit) parent.dasharray else if (P.is(v, "none")) "" else v;
        } else if (P.is(name, "stroke-dashoffset")) {
            if (inherit) st.dashoffset = parent.dashoffset else if (syn.length(v)) |l| {
                st.dashoffset = l.resolve(r.diag(), st.font_size);
            }
        } else if (P.is(name, "color")) {
            if (inherit) st.col = parent.col else if (color.parseColor(v, r.o.p3)) |c| switch (c) {
                .current => st.col = parent.col,
                .rgba => |x| st.col = x,
            };
        } else if (P.is(name, "display")) {
            st.display = if (inherit) parent.display else !P.is(v, "none");
        } else if (P.is(name, "visibility")) {
            if (inherit) st.visible = parent.visible else if (P.is(v, "visible")) {
                st.visible = true;
            } else if (P.is(v, "hidden") or P.is(v, "collapse")) st.visible = false;
        } else if (P.is(name, "clip-path")) {
            st.clip_path = if (urlId(v)) |u| u.id else "";
        } else if (P.is(name, "mask")) {
            st.mask = if (urlId(v)) |u| u.id else "";
        } else if (P.is(name, "mix-blend-mode")) {
            st.blend = blendOf(v);
        } else if (P.is(name, "stop-color")) {
            if (color.parseColor(v, r.o.p3)) |c| switch (c) {
                .current => st.stop_color = st.col,
                .rgba => |x| st.stop_color = x,
            };
        } else if (P.is(name, "stop-opacity")) {
            if (unit01(v)) |x| st.stop_opacity = x;
        } else if (P.is(name, "overflow")) {
            st.overflow_visible = P.is(v, "visible") or P.is(v, "auto");
        } else if (P.is(name, "paint-order")) {
            if (inherit) st.stroke_first = parent.stroke_first else st.stroke_first = syn.startsWith(v, "stroke");
        } else if (P.is(name, "font-size")) {
            if (syn.length(v)) |l| {
                const x = l.resolve(parent.font_size, parent.font_size);
                if (x > 0) st.font_size = x;
            }
        } else if (P.is(name, "mask-type")) {
            st.mask_alpha = P.is(v, "alpha");
        } else if (P.is(name, "vector-effect")) {
            st.non_scaling = P.is(v, "non-scaling-stroke");
        } else if (P.is(name, "image-rendering")) {
            st.nearest = P.is(v, "pixelated") or P.is(v, "optimizeSpeed") or P.is(v, "crisp-edges");
        } else if (P.is(name, "-sfsymbols-clear-behind")) {
            st.clear_behind = P.is(v, "true");
        }
    }

    // ── lengths ──

    fn lenAttr(r: *const Renderer, node: u32, name: []const u8, ref: f32, def: f32) f32 {
        const s = r.doc().attr(node, name) orelse return def;
        const l = syn.length(s) orelse return def;
        return l.resolve(ref, 16);
    }

    fn lenX(r: *const Renderer, node: u32, name: []const u8, def: f32) f32 {
        return r.lenAttr(node, name, r.vp_w, def);
    }
    fn lenY(r: *const Renderer, node: u32, name: []const u8, def: f32) f32 {
        return r.lenAttr(node, name, r.vp_h, def);
    }

    fn transformOf(r: *const Renderer, node: u32, name: []const u8) Mat {
        const s = r.doc().attr(node, name) orelse return .{};
        return syn.transform(s) orelse .{};
    }

    // ── tree walk ──

    fn renderRoot(r: *Renderer) void {
        const dc = r.doc();
        const root = r.d.root;
        const vp = r.o.viewport orelse Rect.xywh(0, 0, @floatFromInt(r.w), @floatFromInt(r.h));
        const sz = r.d.size();
        const vb = if (dc.attr(root, "viewBox")) |v| syn.viewBox(v) else null;
        const par = syn.aspectRatio(dc.attr(root, "preserveAspectRatio") orelse "");
        var m: Mat = undefined;
        if (vb) |b| {
            m = syn.viewBoxTransform(b, par, vp.x0, vp.y0, vp.w(), vp.h());
            r.vp_w = b.w;
            r.vp_h = b.h;
        } else {
            m = .{ .a = vp.w() / sz.w, .d = vp.h() / sz.h, .e = vp.x0, .f = vp.y0 };
            r.vp_w = sz.w;
            r.vp_h = sz.h;
        }
        var base = r.baseStyle();
        const st = r.computeStyle(root, &base);
        if (!st.display) return;
        // Symbols (which may erase their own pixels) and templates draw
        // into a layer of their own first.
        const own_layer = r.o.template or r.symbol;
        const saved = r.canvas;
        var layer_cv: vector.Canvas = undefined;
        const mark = r.ar.top;
        if (own_layer) {
            if (r.newCanvas(&layer_cv)) r.canvas = &layer_cv else r.stats.effects_skipped += 1;
        }
        // A viewport inside the target clips (unless overflow is visible).
        if (r.o.viewport != null and !st.overflow_visible) {
            const full = Rect.xywh(0, 0, @floatFromInt(r.w), @floatFromInt(r.h));
            if (vp.x0 > full.x0 or vp.y0 > full.y0 or vp.x1 < full.x1 or vp.y1 < full.y1) {
                if (r.rectMask(vp, .{})) |mk| r.mask = mk else r.stats.effects_skipped += 1;
            }
        }
        r.renderWithEffects(root, &st, m, .svg_root);
        r.mask = null;
        if (r.canvas != saved) {
            if (r.o.template) {
                const c = r.o.current_color;
                vector.tint(r.canvas, c.r, c.g, c.b);
            }
            const op: f32 = if (r.o.template) r.o.current_color.a else 1;
            vector.composite(saved, r.canvas, op, null, .normal, r.canvas.dirty);
            r.canvas = saved;
        }
        r.ar.top = mark;
    }

    fn newCanvas(r: *Renderer, cv: *vector.Canvas) bool {
        const px = r.ar.alloc(u8, @as(usize, r.w) * r.h * 4) orelse return false;
        cv.* = vector.Canvas.init(px, r.w, r.h, @as(usize, r.w) * 4);
        cv.clear();
        return true;
    }

    fn newMask(r: *Renderer) ?*vector.Mask {
        const mp = r.ar.alloc(vector.Mask, 1) orelse return null;
        const px = r.ar.alloc(u8, @as(usize, r.w) * r.h) orelse return null;
        mp[0] = vector.Mask.init(px, r.w, r.h);
        mp[0].clear(0);
        return &mp[0];
    }

    const Kind = enum { svg_root, group, shape, image, use };

    fn renderNode(r: *Renderer, node: u32, parent: *const Style, pm: Mat) void {
        const dc = r.doc();
        const tag = dc.node(node).tag;
        const kind: Kind = switch (tag) {
            .g, .a, .switch_, .svg => .group,
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => .shape,
            .image => .image,
            .use => .use,
            else => return,
        };
        const st = r.computeStyle(node, parent);
        if (!st.display) return;
        const m = pm.mul(r.transformOf(node, "transform"));
        r.renderWithEffects(node, &st, m, kind);
    }

    fn children(r: *Renderer, node: u32, st: *const Style, m: Mat) void {
        const dc = r.doc();
        var c = dc.node(node).first_child;
        const is_switch = dc.node(node).tag == .switch_;
        while (c != none) : (c = dc.node(c).next) {
            r.renderNode(c, st, m);
            if (is_switch and dc.node(c).tag != .unknown) break;
        }
    }

    /// Whether the element paints with exactly one paint (so its opacity
    /// can go into that paint instead of a layer).
    fn singlePaint(r: *Renderer, node: u32, st: *const Style, kind: Kind) bool {
        _ = node;
        if (kind == .image) return true;
        if (kind != .shape) return false;
        if (r.symbol) return true;
        const f = st.fill.kind != .none;
        const s = st.stroke.kind != .none and st.stroke_width > 0;
        return !(f and s);
    }

    fn renderWithEffects(r: *Renderer, node: u32, st: *const Style, m: Mat, kind: Kind) void {
        const dc = r.doc();
        const mark = r.ar.top;
        const saved_mask = r.mask;
        const saved_canvas = r.canvas;
        const saved_vp = .{ r.vp_w, r.vp_h };
        defer {
            r.mask = saved_mask;
            r.canvas = saved_canvas;
            r.vp_w = saved_vp[0];
            r.vp_h = saved_vp[1];
            r.ar.top = mark;
        }
        var bbox: ?Rect = null;
        // clip-path
        if (st.clip_path.len > 0) {
            if (dc.byId(st.clip_path)) |cn| if (dc.node(cn).tag == .clipPath) {
                if (bbox == null) bbox = r.bboxOf(node, kind, st, Mat{});
                if (r.buildClip(cn, m, bbox.?, 0)) |cm| {
                    r.mask = cm;
                } else r.stats.effects_skipped += 1;
            };
        }
        const mask_node: ?u32 = if (st.mask.len > 0) blk: {
            const mn = dc.byId(st.mask) orelse break :blk null;
            break :blk if (dc.node(mn).tag == .mask) mn else null;
        } else null;
        // A symbol's layers draw whatever opacity their classes carry
        // (clear-behind layers have opacity 0 and erase).
        var opacity = st.opacity;
        if (r.symbol and kind == .shape and r.doc().attr(node, "class") != null) {
            if (r.symbolLayer(node, st) != null) opacity = 1;
        }
        const single = r.singlePaint(node, st, kind);
        const group_blend = st.blend != .normal and !single;
        const need_layer = mask_node != null or (opacity < 1 and !single) or group_blend;
        var layer_cv: vector.Canvas = undefined;
        var layered = false;
        if (need_layer) {
            if (opacity <= 0) return;
            if (r.newCanvas(&layer_cv)) {
                r.canvas = &layer_cv;
                layered = true;
            } else r.stats.effects_skipped += 1;
        }
        const fold: f32 = if (layered) 1 else opacity;
        if (fold <= 0) return;
        const mode: vector.Blend = if (layered) .normal else st.blend;
        switch (kind) {
            .shape => r.drawShape(node, st, m, fold, mode),
            .image => r.drawImage(node, st, m, fold),
            .group, .svg_root => {
                if (kind == .group and dc.node(node).tag == .svg) {
                    r.nestedSvg(node, st, m, null, null);
                } else r.children(node, st, m);
            },
            .use => r.drawUse(node, st, m),
        }
        if (layered) {
            r.canvas = saved_canvas;
            var lum: ?*vector.Mask = null;
            if (mask_node) |mn| {
                if (bbox == null) bbox = r.bboxOf(node, kind, st, Mat{});
                // Mask content is not clipped by this element's clip (its
                // content already was).
                const clip_mask = r.mask;
                r.mask = saved_mask;
                lum = r.buildMask(mn, m, bbox.?);
                r.mask = clip_mask;
                if (lum == null) {
                    r.stats.effects_skipped += 1;
                    // An unbuildable mask hides the element (as a mask of
                    // nothing would).
                    return;
                }
            }
            vector.composite(saved_canvas, &layer_cv, opacity, lum, st.blend, layer_cv.dirty);
        }
    }

    fn nestedSvg(r: *Renderer, node: u32, st: *const Style, m: Mat, w_over: ?f32, h_over: ?f32) void {
        const dc = r.doc();
        const x = r.lenX(node, "x", 0);
        const y = r.lenY(node, "y", 0);
        const w = w_over orelse r.lenX(node, "width", r.vp_w);
        const h = h_over orelse r.lenY(node, "height", r.vp_h);
        if (!(w > 0 and h > 0)) return;
        r.viewportChildren(node, st, m, x, y, w, h, dc.attr(node, "viewBox"));
    }

    /// The children of an svg or symbol established as a viewport at
    /// (x, y, w, h), clipped to it unless overflow is visible.
    fn viewportChildren(r: *Renderer, node: u32, st: *const Style, m: Mat, x: f32, y: f32, w: f32, h: f32, vb_attr: ?[]const u8) void {
        const dc = r.doc();
        var cm = m;
        const vb = if (vb_attr) |v| syn.viewBox(v) else null;
        if (vb) |b| {
            cm = m.mul(syn.viewBoxTransform(b, syn.aspectRatio(dc.attr(node, "preserveAspectRatio") orelse ""), x, y, w, h));
            r.vp_w = b.w;
            r.vp_h = b.h;
        } else {
            cm = m.mul(Mat.translate(x, y));
            r.vp_w = w;
            r.vp_h = h;
        }
        const saved_mask = r.mask;
        const mark = r.ar.top;
        if (!st.overflow_visible) {
            if (r.rectMask(Rect.xywh(x, y, w, h), m)) |mk| r.mask = mk else r.stats.effects_skipped += 1;
        }
        r.children(node, st, cm);
        r.mask = saved_mask;
        r.ar.top = mark;
    }

    /// A mask of a rectangle through m, inside the current mask.
    fn rectMask(r: *Renderer, rc: Rect, m: Mat) ?*vector.Mask {
        const mk = r.newMask() orelse return null;
        r.poly.reset();
        r.poly.rect(rc.x0, rc.y0, rc.w(), rc.h());
        r.ras.reset();
        r.ras.addPoly(&r.poly, m);
        var mw = vector.MaskWriter{ .mask = mk };
        r.ras.fill(.nonzero, r.bounds(), r.acc, &mw);
        if (r.mask) |pm| mk.intersect(pm);
        return mk;
    }

    fn drawUse(r: *Renderer, node: u32, st: *const Style, m: Mat) void {
        const dc = r.doc();
        const id = dc.hrefId(node) orelse return;
        const t = dc.byId(id) orelse return;
        if (r.depth >= 24) return;
        // A use inside what it references would recurse forever.
        var a = node;
        while (a != none) : (a = dc.node(a).parent) if (a == t) return;
        r.depth += 1;
        defer r.depth -= 1;
        const x = r.lenX(node, "x", 0);
        const y = r.lenY(node, "y", 0);
        const um = m.mul(Mat.translate(x, y));
        switch (dc.node(t).tag) {
            .symbol => {
                const sst = r.computeStyle(t, st);
                if (!sst.display) return;
                const w = r.lenX(node, "width", r.vp_w);
                const h = r.lenY(node, "height", r.vp_h);
                if (!(w > 0 and h > 0)) return;
                const saved = .{ r.vp_w, r.vp_h };
                r.viewportChildren(t, &sst, um.mul(r.transformOf(t, "transform")), 0, 0, w, h, dc.attr(t, "viewBox"));
                r.vp_w = saved[0];
                r.vp_h = saved[1];
            },
            .svg => {
                const sst = r.computeStyle(t, st);
                if (!sst.display) return;
                const w: ?f32 = if (dc.attr(node, "width") != null) r.lenX(node, "width", 0) else null;
                const h: ?f32 = if (dc.attr(node, "height") != null) r.lenY(node, "height", 0) else null;
                const saved = .{ r.vp_w, r.vp_h };
                r.nestedSvg(t, &sst, um.mul(r.transformOf(t, "transform")), w, h);
                r.vp_w = saved[0];
                r.vp_h = saved[1];
            },
            else => r.renderNode(t, st, um),
        }
    }

    // ── bounding boxes (user space of the element) ──

    fn bboxOf(r: *Renderer, node: u32, kind: Kind, st: *const Style, m: Mat) Rect {
        const dc = r.doc();
        switch (kind) {
            .shape => {
                r.poly.reset();
                r.poly.setTolerance(m, 0.5);
                r.geometry(node, st);
                var b = Rect{};
                for (r.poly.pts[0..r.poly.npts]) |p| b.addPt(m.apply(p));
                return b;
            },
            .image => {
                const x = r.lenX(node, "x", 0);
                const y = r.lenY(node, "y", 0);
                const w = r.lenX(node, "width", 0);
                const h = r.lenY(node, "height", 0);
                return Rect.xywh(x, y, w, h).transform(m);
            },
            .use => {
                const id = dc.hrefId(node) orelse return .{};
                const t = dc.byId(id) orelse return .{};
                if (r.depth >= 24) return .{};
                r.depth += 1;
                defer r.depth -= 1;
                const um = m.mul(Mat.translate(r.lenX(node, "x", 0), r.lenY(node, "y", 0)));
                const tst = r.computeStyle(t, st);
                return r.bboxOf(t, kindOf(dc.node(t).tag) orelse return .{}, &tst, um.mul(r.transformOf(t, "transform")));
            },
            .group, .svg_root => {
                var b = Rect{};
                var c = dc.node(node).first_child;
                while (c != none) : (c = dc.node(c).next) {
                    const k = kindOf(dc.node(c).tag) orelse continue;
                    const cst = r.computeStyle(c, st);
                    if (!cst.display) continue;
                    b = b.join(r.bboxOf(c, k, &cst, m.mul(r.transformOf(c, "transform"))));
                }
                return b;
            },
        }
    }

    fn kindOf(t: Tag) ?Kind {
        return switch (t) {
            .g, .a, .switch_, .svg, .symbol => .group,
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => .shape,
            .image => .image,
            .use => .use,
            else => null,
        };
    }

    // ── geometry ──

    fn geometry(r: *Renderer, node: u32, st: *const Style) void {
        const dc = r.doc();
        const p = &r.poly;
        _ = st;
        switch (dc.node(node).tag) {
            .path => syn.pathData(dc.attr(node, "d") orelse "", p),
            .rect => {
                const x = r.lenX(node, "x", 0);
                const y = r.lenY(node, "y", 0);
                const w = r.lenX(node, "width", 0);
                const h = r.lenY(node, "height", 0);
                if (!(w > 0 and h > 0)) return;
                var rx: ?f32 = if (dc.attr(node, "rx")) |s| (if (syn.length(s)) |l| l.resolve(r.vp_w, 16) else null) else null;
                var ry: ?f32 = if (dc.attr(node, "ry")) |s| (if (syn.length(s)) |l| l.resolve(r.vp_h, 16) else null) else null;
                if (rx != null and rx.? < 0) rx = null;
                if (ry != null and ry.? < 0) ry = null;
                if (rx == null) rx = ry;
                if (ry == null) ry = rx;
                const ax = @min(rx orelse 0, w / 2);
                const ay = @min(ry orelse 0, h / 2);
                if (ax <= 0 or ay <= 0) return p.rect(x, y, w, h);
                const hp = vector.geom.pi / 2;
                p.moveTo(.{ .x = x + ax, .y = y });
                p.lineTo(.{ .x = x + w - ax, .y = y });
                p.ellipseArc(.{ .x = x + w - ax, .y = y + ay }, ax, ay, 0, -hp, hp);
                p.lineTo(.{ .x = x + w, .y = y + h - ay });
                p.ellipseArc(.{ .x = x + w - ax, .y = y + h - ay }, ax, ay, 0, 0, hp);
                p.lineTo(.{ .x = x + ax, .y = y + h });
                p.ellipseArc(.{ .x = x + ax, .y = y + h - ay }, ax, ay, 0, hp, hp);
                p.lineTo(.{ .x = x, .y = y + ay });
                p.ellipseArc(.{ .x = x + ax, .y = y + ay }, ax, ay, 0, 2 * hp, hp);
                p.close();
            },
            .circle => {
                const rr = r.lenAttr(node, "r", r.diag(), 0);
                if (!(rr > 0)) return;
                p.ellipse(.{ .x = r.lenX(node, "cx", 0), .y = r.lenY(node, "cy", 0) }, rr, rr);
            },
            .ellipse => {
                var rx: ?f32 = if (dc.attr(node, "rx")) |s| (if (syn.length(s)) |l| l.resolve(r.vp_w, 16) else null) else null;
                var ry: ?f32 = if (dc.attr(node, "ry")) |s| (if (syn.length(s)) |l| l.resolve(r.vp_h, 16) else null) else null;
                if (rx == null) rx = ry;
                if (ry == null) ry = rx;
                const ax = rx orelse 0;
                const ay = ry orelse 0;
                if (!(ax > 0 and ay > 0)) return;
                p.ellipse(.{ .x = r.lenX(node, "cx", 0), .y = r.lenY(node, "cy", 0) }, ax, ay);
            },
            .line => {
                p.moveTo(.{ .x = r.lenX(node, "x1", 0), .y = r.lenY(node, "y1", 0) });
                p.lineTo(.{ .x = r.lenX(node, "x2", 0), .y = r.lenY(node, "y2", 0) });
            },
            .polyline, .polygon => {
                const s = dc.attr(node, "points") orelse return;
                var sc = syn.Scanner{ .s = s };
                var first = true;
                sc.skipWs();
                while (true) {
                    const x = sc.number() orelse break;
                    sc.skipSep();
                    const y = sc.number() orelse break;
                    sc.skipSep();
                    if (first) p.moveTo(.{ .x = x, .y = y }) else p.lineTo(.{ .x = x, .y = y });
                    first = false;
                }
                if (dc.node(node).tag == .polygon) p.close();
            },
            else => {},
        }
    }

    // ── painting ──

    const SymbolLayer = struct { c: Rgba, clear: bool };

    /// The colour a symbol layer paints in the chosen mode.
    fn symbolLayer(r: *Renderer, node: u32, st: *const Style) ?SymbolLayer {
        const cls = r.doc().attr(node, "class") orelse return null;
        var mono = false;
        var level: ?usize = null;
        var named: ?Rgba = null;
        var it = Tokens{ .s = cls };
        while (it.next()) |t| {
            if (syn.startsWith(t, "monochrome-")) mono = true;
            if (syn.startsWith(t, "hierarchical-")) {
                const c = indexOfStr(t, ":") orelse continue;
                const lv = t[c + 1 ..];
                level = if (syn.eql(lv, "primary")) 0 else if (syn.eql(lv, "secondary")) 1 else if (syn.eql(lv, "tertiary")) 2 else if (syn.eql(lv, "quaternary")) 3 else 0;
            }
            if (syn.startsWith(t, "multicolor-")) {
                const c = indexOfStr(t, ":") orelse continue;
                named = r.systemColor(t[c + 1 ..]);
            }
        }
        if (!mono and level == null and named == null) return null;
        var c = r.o.current_color;
        switch (r.o.symbol_mode) {
            .monochrome => {},
            .hierarchical => if (level) |l| {
                c.a *= r.o.hierarchy[l];
            },
            .multicolor => if (named) |n| {
                c = n;
            },
        }
        return .{ .c = c, .clear = st.clear_behind };
    }

    fn systemColor(r: *Renderer, name: []const u8) Rgba {
        if (syn.eql(name, "tintColor") or syn.eql(name, "accentColor")) return r.o.tint_color orelse r.o.current_color;
        if (syn.eql(name, "labelColor")) return r.o.label_color;
        const T = struct { []const u8, u32 };
        const table = [_]T{
            .{ "systemRedColor", 0xFF3B30 },    .{ "systemOrangeColor", 0xFF9500 }, .{ "systemYellowColor", 0xFFCC00 },
            .{ "systemGreenColor", 0x34C759 },  .{ "systemMintColor", 0x00C7BE },   .{ "systemTealColor", 0x30B0C7 },
            .{ "systemCyanColor", 0x32ADE6 },   .{ "systemBlueColor", 0x007AFF },   .{ "systemIndigoColor", 0x5856D6 },
            .{ "systemPurpleColor", 0xAF52DE }, .{ "systemPinkColor", 0xFF2D55 },   .{ "systemBrownColor", 0xA2845E },
            .{ "systemGrayColor", 0x8E8E93 },   .{ "whiteColor", 0xFFFFFF },        .{ "blackColor", 0x000000 },
        };
        for (table) |e| if (syn.eql(e[0], name)) return .{
            .r = @as(f32, @floatFromInt(e[1] >> 16)) / 255.0,
            .g = @as(f32, @floatFromInt((e[1] >> 8) & 255)) / 255.0,
            .b = @as(f32, @floatFromInt(e[1] & 255)) / 255.0,
        };
        return r.o.current_color;
    }

    fn drawShape(r: *Renderer, node: u32, st: *const Style, m: Mat, fold: f32, mode: vector.Blend) void {
        if (!st.visible) return;
        r.poly.reset();
        r.poly.setTolerance(m, r.o.tolerance);
        r.geometry(node, st);
        if (r.poly.overflow) r.stats.truncated = true;
        if (r.poly.ncont == 0) return;
        const bbox = r.poly.bounds();
        if (r.symbol) {
            if (r.symbolLayer(node, st)) |sl| {
                r.ras.reset();
                r.ras.addPoly(&r.poly, m);
                const c = sl.c;
                var painter = vector.Painter{
                    .canvas = r.canvas,
                    .paint = .{ .solid = vector.rgba(c.r, c.g, c.b, c.a) },
                    .mask = r.mask,
                    .mode = if (sl.clear) .dst_out else .normal,
                };
                r.fillRaster(st.fill_rule, &painter);
                return;
            }
        }
        if (st.stroke_first) {
            r.strokePass(node, st, m, fold, mode, bbox);
            r.fillPass(node, st, m, fold, mode, bbox);
        } else {
            r.fillPass(node, st, m, fold, mode, bbox);
            r.strokePass(node, st, m, fold, mode, bbox);
        }
    }

    fn fillRaster(r: *Renderer, rule: vector.Rule, sink: anytype) void {
        if (r.ras.overflow) r.stats.truncated = true;
        r.ras.fill(rule, r.bounds(), r.acc, sink);
    }

    fn fillPass(r: *Renderer, node: u32, st: *const Style, m: Mat, fold: f32, mode: vector.Blend, bbox: Rect) void {
        _ = node;
        if (st.fill.kind == .none) return;
        r.ras.reset();
        r.ras.addPoly(&r.poly, m);
        r.paintRaster(st.fill, st.fill_opacity * fold, st, st.fill_rule, m, bbox, mode);
    }

    fn strokePass(r: *Renderer, node: u32, st: *const Style, m: Mat, fold: f32, mode: vector.Blend, bbox: Rect) void {
        _ = node;
        if (st.stroke.kind == .none or !(st.stroke_width > 0)) return;
        var dashes: [32]f32 = undefined;
        var nd: usize = 0;
        if (st.dasharray.len > 0) {
            var sc = syn.Scanner{ .s = st.dasharray };
            sc.skipWs();
            while (nd < dashes.len) {
                const l = syn.scanLength(&sc) orelse break;
                dashes[nd] = l.resolve(r.diag(), st.font_size);
                nd += 1;
                sc.skipSep();
            }
        }
        var style = vector.Stroke{
            .width = st.stroke_width,
            .cap = st.cap,
            .join = st.join,
            .miter_limit = st.miter,
            .dashes = dashes[0..nd],
            .dash_offset = st.dashoffset,
        };
        r.ras.reset();
        if (st.non_scaling) {
            // The pen in pixels: the path goes through m first.
            const p = &r.poly;
            for (p.pts[0..p.npts]) |*q| q.* = m.apply(q.*);
            vector.stroke(p, style, .{}, r.o.tolerance, &r.ras);
            // Points back to user space for whatever follows.
            if (m.invert()) |inv| {
                for (p.pts[0..p.npts]) |*q| q.* = inv.apply(q.*);
            }
        } else {
            style.width = st.stroke_width;
            vector.stroke(&r.poly, style, m, r.o.tolerance, &r.ras);
        }
        r.paintRaster(st.stroke, st.stroke_opacity * fold, st, .nonzero, m, bbox, mode);
    }

    /// Paints the raster's coverage with a paint spec.
    fn paintRaster(r: *Renderer, spec: PaintSpec, opacity: f32, st: *const Style, rule: vector.Rule, m: Mat, bbox: Rect, mode: vector.Blend) void {
        if (opacity <= 0) return;
        var p = spec;
        var grad: vector.Gradient = undefined;
        var paint: vector.Paint = undefined;
        var resolved = false;
        if (p.kind == .url) {
            const dc = r.doc();
            if (dc.byId(p.url)) |pn| {
                switch (dc.node(pn).tag) {
                    .linearGradient, .radialGradient => {
                        switch (r.gradient(pn, st, m, bbox, opacity, &grad)) {
                            .none => return,
                            .solid => |c| paint = .{ .solid = c },
                            .gradient => paint = .{ .gradient = &grad },
                        }
                        resolved = true;
                    },
                    .pattern => {
                        r.drawPattern(pn, st, rule, m, bbox, opacity, mode);
                        return;
                    },
                    else => {},
                }
            }
            if (!resolved) {
                p = .{ .kind = p.fb, .c = p.fbc };
            }
        }
        if (!resolved) {
            const c = switch (p.kind) {
                .none, .url => return,
                .color => p.c,
                .current => st.col,
            };
            paint = .{ .solid = vector.rgba(c.r, c.g, c.b, c.a * opacity) };
        }
        var painter = vector.Painter{ .canvas = r.canvas, .paint = paint, .mask = r.mask, .mode = mode };
        r.fillRaster(rule, &painter);
    }

    const GradResult = union(enum) { none, solid: vector.Color, gradient };

    /// An attribute of a gradient or pattern, following href to the
    /// elements it inherits from.
    fn refAttr(r: *Renderer, node: u32, name: []const u8) ?[]const u8 {
        const dc = r.doc();
        var n = node;
        var hops: u32 = 0;
        while (hops < 16) : (hops += 1) {
            if (dc.attr(n, name)) |v| return v;
            const id = dc.hrefId(n) orelse return null;
            n = dc.byId(id) orelse return null;
        }
        return null;
    }

    /// The first element of the href chain with element children.
    fn refChildren(r: *Renderer, node: u32, tag: ?Tag) u32 {
        const dc = r.doc();
        var n = node;
        var hops: u32 = 0;
        while (hops < 16) : (hops += 1) {
            var c = dc.node(n).first_child;
            while (c != none) : (c = dc.node(c).next) {
                if (tag == null or dc.node(c).tag == tag.?) return n;
            }
            const id = dc.hrefId(n) orelse return node;
            n = dc.byId(id) orelse return node;
        }
        return node;
    }

    fn gradLen(r: *Renderer, node: u32, name: []const u8, bbox_units: bool, ref: f32, def: f32) f32 {
        const s = r.refAttr(node, name) orelse return def;
        const l = syn.length(s) orelse return def;
        if (bbox_units) return if (l.unit == .percent) l.v / 100 else l.v;
        return l.resolve(ref, 16);
    }

    fn gradient(r: *Renderer, gn: u32, st: *const Style, m: Mat, bbox: Rect, opacity: f32, g: *vector.Gradient) GradResult {
        const dc = r.doc();
        const units_bbox = if (r.refAttr(gn, "gradientUnits")) |u| !syn.eql(syn.trim(u), "userSpaceOnUse") else true;
        // Stops.
        var stops: [64]vector.Stop = undefined;
        var ns: usize = 0;
        const sn = r.refChildren(gn, .stop);
        var base = r.baseStyle();
        base.col = st.col;
        const gst = r.computeStyle(sn, &base);
        var c = dc.node(sn).first_child;
        var last_off: f32 = 0;
        while (c != none and ns < stops.len) : (c = dc.node(c).next) {
            if (dc.node(c).tag != .stop) continue;
            const sst = r.computeStyle(c, &gst);
            var off: f32 = 0;
            if (dc.attr(c, "offset")) |o| off = unit01(o) orelse (syn.number(o) orelse 0);
            off = @min(@max(off, last_off), 1);
            last_off = off;
            const sc = sst.stop_color;
            stops[ns] = .{ .offset = off, .r = sc.r, .g = sc.g, .b = sc.b, .a = sc.a * sst.stop_opacity };
            ns += 1;
        }
        if (ns == 0) return .none;
        if (ns == 1) {
            const s = stops[0];
            return .{ .solid = vector.rgba(s.r, s.g, s.b, s.a * opacity) };
        }
        var to_px = m;
        if (units_bbox) {
            if (!(bbox.w() > 0 and bbox.h() > 0)) return .none;
            to_px = to_px.mul(.{ .a = bbox.w(), .d = bbox.h(), .e = bbox.x0, .f = bbox.y0 });
        }
        if (r.refAttr(gn, "gradientTransform")) |t| to_px = to_px.mul(syn.transform(t) orelse .{});
        g.* = .{};
        g.spread = if (r.refAttr(gn, "spreadMethod")) |s| (if (syn.eql(syn.trim(s), "reflect")) .reflect else if (syn.eql(syn.trim(s), "repeat")) .repeat else .pad) else .pad;
        var ok: bool = undefined;
        if (dc.node(gn).tag == .linearGradient) {
            const x1 = r.gradLen(gn, "x1", units_bbox, r.vp_w, 0);
            const y1 = r.gradLen(gn, "y1", units_bbox, r.vp_h, 0);
            const x2 = r.gradLen(gn, "x2", units_bbox, r.vp_w, if (units_bbox) 1 else r.vp_w);
            const y2 = r.gradLen(gn, "y2", units_bbox, r.vp_h, 0);
            ok = g.linear(.{ .x = x1, .y = y1 }, .{ .x = x2, .y = y2 }, to_px);
        } else {
            const half: f32 = if (units_bbox) 0.5 else 0;
            const cx = r.gradLen(gn, "cx", units_bbox, r.vp_w, if (units_bbox) half else r.vp_w / 2);
            const cy = r.gradLen(gn, "cy", units_bbox, r.vp_h, if (units_bbox) half else r.vp_h / 2);
            const rad = r.gradLen(gn, "r", units_bbox, r.diag(), if (units_bbox) half else r.diag() / 2);
            const fx = r.gradLen(gn, "fx", units_bbox, r.vp_w, cx);
            const fy = r.gradLen(gn, "fy", units_bbox, r.vp_h, cy);
            const fr = r.gradLen(gn, "fr", units_bbox, r.diag(), 0);
            if (!(rad > 0)) {
                const s = stops[ns - 1];
                return .{ .solid = vector.rgba(s.r, s.g, s.b, s.a * opacity) };
            }
            ok = g.radial(.{ .x = cx, .y = cy }, rad, .{ .x = fx, .y = fy }, fr, to_px);
        }
        if (!ok) {
            const s = stops[ns - 1];
            return .{ .solid = vector.rgba(s.r, s.g, s.b, s.a * opacity) };
        }
        g.setStops(stops[0..ns], opacity);
        return .gradient;
    }

    fn drawPattern(r: *Renderer, pn: u32, st: *const Style, rule: vector.Rule, m: Mat, bbox: Rect, opacity: f32, mode: vector.Blend) void {
        if (r.depth >= 8) return;
        const mark = r.ar.top;
        const saved_mask = r.mask;
        const saved_canvas = r.canvas;
        const saved_vp = .{ r.vp_w, r.vp_h };
        defer {
            r.mask = saved_mask;
            r.canvas = saved_canvas;
            r.vp_w = saved_vp[0];
            r.vp_h = saved_vp[1];
            r.ar.top = mark;
        }
        // The shape's coverage becomes the clip for the tiles.
        const area = r.ras.bounds().meet(r.bounds());
        if (area.empty()) return;
        const shape = r.newMask() orelse {
            r.stats.effects_skipped += 1;
            return;
        };
        var mw = vector.MaskWriter{ .mask = shape };
        r.fillRaster(rule, &mw);
        if (saved_mask) |pm| shape.intersect(pm);
        const units_bbox = if (r.refAttr(pn, "patternUnits")) |u| !syn.eql(syn.trim(u), "userSpaceOnUse") else true;
        const content_bbox = if (r.refAttr(pn, "patternContentUnits")) |u| syn.eql(syn.trim(u), "objectBoundingBox") else false;
        var tx = r.gradLen(pn, "x", units_bbox, r.vp_w, 0);
        var ty = r.gradLen(pn, "y", units_bbox, r.vp_h, 0);
        var tw = r.gradLen(pn, "width", units_bbox, r.vp_w, 0);
        var th = r.gradLen(pn, "height", units_bbox, r.vp_h, 0);
        if (units_bbox) {
            tx = bbox.x0 + tx * bbox.w();
            ty = bbox.y0 + ty * bbox.h();
            tw *= bbox.w();
            th *= bbox.h();
        }
        if (!(tw > 0 and th > 0)) return;
        const pm = m.mul(if (r.refAttr(pn, "patternTransform")) |t| syn.transform(t) orelse Mat{} else Mat{});
        var content = Mat{};
        if (r.refAttr(pn, "viewBox")) |v| {
            if (syn.viewBox(v)) |vb| {
                content = syn.viewBoxTransform(vb, syn.aspectRatio(r.refAttr(pn, "preserveAspectRatio") orelse ""), 0, 0, tw, th);
                r.vp_w = vb.w;
                r.vp_h = vb.h;
            }
        } else if (content_bbox) {
            content = .{ .a = bbox.w(), .d = bbox.h() };
        }
        // Tiles covering the shape's pixels.
        const inv = pm.invert() orelse return;
        const dev = Rect{ .x0 = @floatFromInt(area.x0), .y0 = @floatFromInt(area.y0), .x1 = @floatFromInt(area.x1), .y1 = @floatFromInt(area.y1) };
        const ps = dev.transform(inv);
        const ix0 = @floor((ps.x0 - tx) / tw);
        const iy0 = @floor((ps.y0 - ty) / th);
        const ix1 = @ceil((ps.x1 - tx) / tw);
        const iy1 = @ceil((ps.y1 - ty) / th);
        if ((ix1 - ix0) * (iy1 - iy0) > 4096) {
            r.stats.effects_skipped += 1;
            return;
        }
        var layer_cv: vector.Canvas = undefined;
        const layered = opacity < 1 or mode != .normal;
        if (layered) {
            if (!r.newCanvas(&layer_cv)) {
                r.stats.effects_skipped += 1;
                return;
            }
            r.canvas = &layer_cv;
        }
        r.mask = shape;
        const kids = r.refChildren(pn, null);
        var base = r.baseStyle();
        base.col = st.col;
        const pst = r.computeStyle(kids, &base);
        r.depth += 1;
        defer r.depth -= 1;
        var j = iy0;
        while (j < iy1) : (j += 1) {
            var i = ix0;
            while (i < ix1) : (i += 1) {
                const tm = pm.mul(Mat.translate(tx + i * tw, ty + j * th)).mul(content);
                r.children(kids, &pst, tm);
            }
        }
        if (layered) {
            r.canvas = saved_canvas;
            vector.composite(saved_canvas, &layer_cv, opacity, null, mode, layer_cv.dirty);
        }
    }

    // ── clips and masks ──

    fn buildClip(r: *Renderer, cn: u32, m: Mat, bbox: Rect, level: u32) ?*vector.Mask {
        const dc = r.doc();
        const mk = r.newMask() orelse return null;
        const units_bbox = if (dc.attr(cn, "clipPathUnits")) |u| syn.eql(syn.trim(u), "objectBoundingBox") else false;
        var cm = m.mul(r.transformOf(cn, "transform"));
        if (units_bbox) {
            if (!(bbox.w() > 0 and bbox.h() > 0)) return mk;
            cm = cm.mul(.{ .a = bbox.w(), .d = bbox.h(), .e = bbox.x0, .f = bbox.y0 });
        }
        var base = r.baseStyle();
        const cst = r.computeStyle(cn, &base);
        var c = dc.node(cn).first_child;
        while (c != none) : (c = dc.node(c).next) {
            var t = c;
            var tm = cm.mul(r.transformOf(c, "transform"));
            var est = r.computeStyle(c, &cst);
            if (!est.display) continue;
            if (dc.node(c).tag == .use) {
                const id = dc.hrefId(c) orelse continue;
                t = dc.byId(id) orelse continue;
                tm = tm.mul(Mat.translate(r.lenX(c, "x", 0), r.lenY(c, "y", 0))).mul(r.transformOf(t, "transform"));
                est = r.computeStyle(t, &est);
                if (!est.display) continue;
            }
            if (kindOf(dc.node(t).tag) != .shape) continue;
            if (!est.visible) continue;
            r.poly.reset();
            r.poly.setTolerance(tm, r.o.tolerance);
            r.geometry(t, &est);
            r.ras.reset();
            r.ras.addPoly(&r.poly, tm);
            var mw = vector.MaskWriter{ .mask = mk };
            r.fillRaster(est.clip_rule, &mw);
        }
        // A clip-path on the clipPath intersects.
        if (cst.clip_path.len > 0 and level < 8) {
            if (dc.byId(cst.clip_path)) |cn2| if (dc.node(cn2).tag == .clipPath) {
                const saved = r.mask;
                r.mask = null;
                const inner = r.buildClip(cn2, m, bbox, level + 1);
                r.mask = saved;
                if (inner) |im| mk.intersect(im);
            };
        }
        if (r.mask) |pm| mk.intersect(pm);
        return mk;
    }

    fn buildMask(r: *Renderer, mn: u32, m: Mat, bbox: Rect) ?*vector.Mask {
        const dc = r.doc();
        if (r.depth >= 8) return null;
        const units_bbox = if (dc.attr(mn, "maskUnits")) |u| !syn.eql(syn.trim(u), "userSpaceOnUse") else true;
        const content_bbox = if (dc.attr(mn, "maskContentUnits")) |u| syn.eql(syn.trim(u), "objectBoundingBox") else false;
        var region: Rect = undefined;
        if (units_bbox) {
            if (!(bbox.w() > 0 and bbox.h() > 0)) return r.newMask();
            const fx = r.gradLen(mn, "x", true, 0, -0.1);
            const fy = r.gradLen(mn, "y", true, 0, -0.1);
            const fw = r.gradLen(mn, "width", true, 0, 1.2);
            const fh = r.gradLen(mn, "height", true, 0, 1.2);
            region = Rect.xywh(bbox.x0 + fx * bbox.w(), bbox.y0 + fy * bbox.h(), fw * bbox.w(), fh * bbox.h());
        } else {
            region = Rect.xywh(
                r.lenX(mn, "x", -0.1 * r.vp_w),
                r.lenY(mn, "y", -0.1 * r.vp_h),
                r.lenX(mn, "width", 1.2 * r.vp_w),
                r.lenY(mn, "height", 1.2 * r.vp_h),
            );
        }
        const saved_canvas = r.canvas;
        const saved_mask = r.mask;
        defer {
            r.canvas = saved_canvas;
            r.mask = saved_mask;
        }
        r.mask = null;
        const reg = r.rectMask(region, m) orelse return null;
        var cv: vector.Canvas = undefined;
        if (!r.newCanvas(&cv)) return null;
        const out = r.newMask() orelse return null;
        r.canvas = &cv;
        r.mask = reg;
        var cm = m;
        if (content_bbox) cm = cm.mul(.{ .a = bbox.w(), .d = bbox.h(), .e = bbox.x0, .f = bbox.y0 });
        var base = r.baseStyle();
        const mst = r.computeStyle(mn, &base);
        r.depth += 1;
        r.children(mn, &mst, cm);
        r.depth -= 1;
        if (mst.mask_alpha) vector.alphaMask(&cv, out, cv.dirty) else vector.luminance(&cv, out, cv.dirty);
        return out;
    }

    // ── images ──

    fn drawImage(r: *Renderer, node: u32, st: *const Style, m: Mat, fold: f32) void {
        if (!st.visible) return;
        const dc = r.doc();
        const href = dc.attr(node, "href") orelse dc.attr(node, "xlink:href") orelse return;
        const t = syn.trim(href);
        if (!syn.startsWith(t, "data:")) return;
        const comma = indexOfStr(t, ",") orelse return;
        const meta = t[5..comma];
        if (indexOfStr(meta, "base64") == null) return;
        const mark = r.ar.top;
        defer r.ar.top = mark;
        const b64 = t[comma + 1 ..];
        const bytes = r.ar.alloc(u8, b64.len / 4 * 3 + 3) orelse return r.skip();
        const data = base64(b64, bytes);
        const info = png.readInfo(data) catch return;
        if (info.width == 0 or info.height == 0 or info.width > 16384 or info.height > 16384) return;
        const iw: usize = info.width;
        const ih: usize = info.height;
        const scratch = r.ar.alloc(u8, data.len) orelse return r.skip();
        const raw = r.ar.alloc(u8, (iw * 8 + 1) * ih) orelse return r.skip();
        const out = r.ar.alloc(u8, iw * ih * 4) orelse return r.skip();
        const dec = png.decode(data, scratch, raw, out) catch return;
        const fw: f32 = @floatFromInt(info.width);
        const fh: f32 = @floatFromInt(info.height);
        const x = r.lenX(node, "x", 0);
        const y = r.lenY(node, "y", 0);
        var w = r.lenX(node, "width", 0);
        var h = r.lenY(node, "height", 0);
        const auto_w = dc.attr(node, "width") == null;
        const auto_h = dc.attr(node, "height") == null;
        if (auto_w and auto_h) {
            w = fw;
            h = fh;
        } else if (auto_w) {
            w = h * fw / fh;
        } else if (auto_h) h = w * fh / fw;
        if (!(w > 0 and h > 0)) return;
        const par = syn.aspectRatio(dc.attr(node, "preserveAspectRatio") orelse "");
        const place = syn.viewBoxTransform(.{ .x = 0, .y = 0, .w = fw, .h = fh }, par, x, y, w, h);
        const full = m.mul(place);
        const inv = full.invert() orelse return;
        const img = vector.Image{ .px = dec.pixels, .w = info.width, .h = info.height, .stride = iw * 4, .inv = inv, .nearest = st.nearest };
        // The drawn area: the image (meet, none) inside the viewport (slice).
        r.poly.reset();
        if (par.slice) {
            r.poly.rect(x, y, w, h);
            r.ras.reset();
            r.ras.addPoly(&r.poly, m);
        } else {
            r.poly.rect(0, 0, fw, fh);
            r.ras.reset();
            r.ras.addPoly(&r.poly, full);
        }
        var painter = vector.Painter{ .canvas = r.canvas, .paint = .{ .image = &img }, .opacity = fold, .mask = r.mask, .mode = st.blend };
        r.fillRaster(.nonzero, &painter);
    }

    fn skip(r: *Renderer) void {
        r.stats.effects_skipped += 1;
    }
};

const Tokens = struct {
    s: []const u8,
    i: usize = 0,
    fn next(t: *Tokens) ?[]const u8 {
        while (t.i < t.s.len and syn.isWs(t.s[t.i])) t.i += 1;
        if (t.i >= t.s.len) return null;
        const s = t.i;
        while (t.i < t.s.len and !syn.isWs(t.s[t.i])) t.i += 1;
        return t.s[s..t.i];
    }
};

fn blendOf(v: []const u8) vector.Blend {
    const T = struct { []const u8, vector.Blend };
    const table = [_]T{
        .{ "multiply", .multiply },       .{ "screen", .screen },         .{ "overlay", .overlay },
        .{ "darken", .darken },           .{ "lighten", .lighten },       .{ "color-dodge", .color_dodge },
        .{ "color-burn", .color_burn },   .{ "hard-light", .hard_light }, .{ "soft-light", .soft_light },
        .{ "difference", .difference },   .{ "exclusion", .exclusion },   .{ "plus-lighter", .plus },
    };
    for (table) |e| if (syn.eql(e[0], v)) return e[1];
    return .normal;
}

/// Standard or URL-safe base64, whitespace ignored; the decoded bytes.
fn base64(s: []const u8, out: []u8) []const u8 {
    var acc: u32 = 0;
    var bits: u5 = 0;
    var n: usize = 0;
    for (s) |c| {
        const v: u32 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            '+', '-' => 62,
            '/', '_' => 63,
            '=' => break,
            else => continue,
        };
        acc = (acc << 6) | v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            if (n < out.len) {
                out[n] = @truncate(acc >> bits);
                n += 1;
            }
        }
    }
    return out[0..n];
}

test {
    _ = syntax;
    _ = color;
    _ = xml;
    _ = css;
    _ = @import("svg_test.sig");
}
