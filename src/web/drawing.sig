//! <svg> in a page: its shapes, words and pictures, drawn from the tree with
//! the styles of the cascade, and which of them is at a point.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const svg = @import("svg");
const css = @import("css.sig");
const st = @import("style.sig");
const dom = @import("dom.sig");
const boxes = @import("boxes.sig");
const paint = @import("paint.sig");
const tone = @import("tone.sig");
const canvas = @import("canvas.sig");
const cascade = @import("cascade.sig");
const page = @import("page.sig");
const Page = page.Page;
const Media = page.Media;
const Node = dom.Node;
const Style = st.Style;
const Mat = v.Mat;
const Pt = v.Pt;
const Rect = boxes.Rect;
const IRect = v.IRect;
const Region = paint.Region;
const Oom = boxes.Oom;
const syntax = svg.syntax;

fn attr(p: *Page, n: *const Node, name: []const u8) ?[]const u8 {
    const s = n.attr(name) orelse return null;
    const b = p.work.alloc(u8, s.len * 3) catch return null;
    return css.trim(js.strings.toUtf8(s.chars(), b));
}
fn numOf(n: *const Node, name: []const u8, of: f32, em: f32) ?f32 {
    var b: [64]u8 = undefined;
    const s = n.attr(name) orelse return null;
    if (s.len > 21) return @floatCast(n.attrNum(name) orelse return null);
    const l = syntax.length(js.strings.toUtf8(s.chars(), &b)) orelse return null;
    return l.resolve(of, em);
}
fn viewBox(n: *const Node) ?syntax.ViewBox {
    var b: [200]u8 = undefined;
    const s = n.attr("viewBox") orelse return null;
    return if (s.len > 66) null else syntax.viewBox(js.strings.toUtf8(s.chars(), &b));
}
fn aspect(n: *const Node) syntax.AspectRatio {
    var b: [200]u8 = undefined;
    const s = n.attr("preserveAspectRatio") orelse return .{};
    return if (s.len > 66) .{} else syntax.aspectRatio(js.strings.toUtf8(s.chars(), &b));
}
fn fixed(n: *const Node, name: []const u8) ?f32 {
    var b: [64]u8 = undefined;
    const s = n.attr(name) orelse return null;
    if (s.len == 0 or s.len > 21 or js.strings.toUtf8(s.chars(), &b)[s.len - 1] == '%') return null;
    return numOf(n, name, 0, 16);
}
pub fn natural(n: *const Node) ?boxes.Natural {
    const q = viewBox(n);
    const w = fixed(n, "width");
    const h = fixed(n, "height");
    const r = if (q) |x| x.w / x.h else if (w != null and h != null and h.? > 0) w.? / h.? else 0;
    return .{ .w = w orelse if (h != null and r > 0) h.? * r else 0, .h = h orelse if (w != null and r > 0) w.? / r else 0, .ratio = r };
}
/// The outermost <svg> around a node.
fn topOf(n: *Node) *Node {
    var t = n;
    while (t.parent) |x| : (t = x) if (x.ns != .svg) break;
    return t;
}
fn inner(b: *const boxes.Box) Rect {
    return .{ .x = b.ax + b.left(), .y = b.ay + b.head(), .w = b.innerW(), .h = b.innerH() };
}
fn viewOf(n: *const Node, r: Rect) Mat {
    return if (viewBox(n)) |q| syntax.viewBoxTransform(q, aspect(n), r.x, r.y, r.w, r.h) else Mat.translate(r.x, r.y);
}
fn portOf(n: *const Node, r: Rect) [2]f32 {
    return if (viewBox(n)) |q| .{ q.w, q.h } else .{ r.w, r.h };
}

const Run = struct { b: *boxes.Box, s: *const Style, n: *Node, x: f32, y: f32, w: f32, up: f32, down: f32 };
const Walk = struct {
    p: *Page,
    q: *paint.Paint,
    port: [2]f32,
    /// Where to look, in pixels; null: draw.
    look: ?Pt = null,
    found: ?*Node = null,
    poly: v.Poly,
    depth: u32 = 0,
    /// Inside of <use>: styles come from what uses it.
    used: bool = false,
    /// Only the shapes, into this mask.
    into: ?*v.Mask = null,

    fn init(p: *Page, port: [2]f32) Oom!Walk {
        return .{ .p = p, .q = &p.paint, .port = port, .poly = .init(try p.work.alloc(Pt, 32768), try p.work.alloc(v.Contour, 4096)) };
    }
    fn styleOf(w: *Walk, n: *Node, up: ?*const Style) ?*const Style {
        if (w.used) if (up) |u| return w.p.cas.compute(n, u) catch null;
        return cascade.Cascade.of(n) orelse (w.p.cas.alone(n) catch null);
    }
    fn lengthOf(w: *const Walk, n: *const Node, name: []const u8, s: *const Style, axis: u2) f32 {
        const of = switch (axis) {
            0 => w.port[0],
            1 => w.port[1],
            else => @sqrt((w.port[0] * w.port[0] + w.port[1] * w.port[1]) / 2),
        };
        return numOf(n, name, of, s.size) orelse 0;
    }

    // ── Geometry ────────────────────────────────────────────────────────────

    /// The outline of a shape in its own units. False: it is none.
    fn path(w: *Walk, n: *Node, s: *const Style, tol: f32) Oom!bool {
        const q = &w.poly;
        q.reset();
        q.tol = tol;
        const f = struct {
            w: *const Walk,
            n: *const Node,
            s: *const Style,
            fn l(k: @This(), name: []const u8, axis: u2) f32 {
                return k.w.lengthOf(k.n, name, k.s, axis);
            }
        }{ .w = w, .n = n, .s = s };
        switch (n.tag) {
            .rect => {
                const x = f.l("x", 0);
                const y = f.l("y", 1);
                // (width and height may come from a style sheet, to move)
                const rw = if (s.width.kind == .px) s.width.or0(w.port[0]) else f.l("width", 0);
                const rh = if (s.height.kind == .px) s.height.or0(w.port[1]) else f.l("height", 1);
                if (rw <= 0 or rh <= 0) return true;
                var rx = if (n.has("rx")) f.l("rx", 0) else f.l("ry", 1);
                var ry = if (n.has("ry")) f.l("ry", 1) else rx;
                rx = std.math.clamp(rx, 0, rw / 2);
                ry = std.math.clamp(ry, 0, rh / 2);
                if (rx == 0 or ry == 0) {
                    q.rect(x, y, rw, rh);
                    return true;
                }
                q.moveTo(.{ .x = x + rx, .y = y });
                q.lineTo(.{ .x = x + rw - rx, .y = y });
                q.arcTo(rx, ry, 0, false, true, .{ .x = x + rw, .y = y + ry });
                q.lineTo(.{ .x = x + rw, .y = y + rh - ry });
                q.arcTo(rx, ry, 0, false, true, .{ .x = x + rw - rx, .y = y + rh });
                q.lineTo(.{ .x = x + rx, .y = y + rh });
                q.arcTo(rx, ry, 0, false, true, .{ .x = x, .y = y + rh - ry });
                q.lineTo(.{ .x = x, .y = y + ry });
                q.arcTo(rx, ry, 0, false, true, .{ .x = x + rx, .y = y });
                q.close();
            },
            .circle => {
                const r = f.l("r", 2);
                if (r > 0) q.ellipse(.{ .x = f.l("cx", 0), .y = f.l("cy", 1) }, r, r);
            },
            .ellipse => {
                const rx = f.l("rx", 0);
                const ry = f.l("ry", 1);
                if (rx > 0 and ry > 0) q.ellipse(.{ .x = f.l("cx", 0), .y = f.l("cy", 1) }, rx, ry);
            },
            .line => {
                q.moveTo(.{ .x = f.l("x1", 0), .y = f.l("y1", 1) });
                q.lineTo(.{ .x = f.l("x2", 0), .y = f.l("y2", 1) });
            },
            .polyline, .polygon => {
                var sc = syntax.Scanner{ .s = attr(w.p, n, "points") orelse return true };
                var one = true;
                while (true) {
                    sc.skipSep();
                    const x = sc.number() orelse break;
                    sc.skipSep();
                    const y = sc.number() orelse break;
                    if (one) q.moveTo(.{ .x = x, .y = y }) else q.lineTo(.{ .x = x, .y = y });
                    one = false;
                }
                if (n.tag == .polygon and !one) q.close();
            },
            .path => syntax.pathData(attr(w.p, n, "d") orelse return true, q),
            else => return false,
        }
        return true;
    }
    fn own(w: *Walk, n: *Node, s: *const Style, m0: Mat) Mat {
        var m = m0;
        if (n.attr("transform")) |_| if (attr(w.p, n, "transform")) |t| if (t.len > 0) if (syntax.transform(t)) |k| {
            if (s.transform.len == 0) m = m.mul(k);
        };
        if (s.moves()) {
            // (percentages are of the whole picture, or of the shape)
            var r = Rect{ .w = w.port[0], .h = w.port[1] };
            if (s.fill_box) if (w.bounds(n, s, false) catch null) |k| {
                r = k;
            };
            var b = boxes.Box{ .kind = .block, .style = s, .ax = r.x, .ay = r.y, .w = r.w, .h = r.h };
            m = m.mul(@TypeOf(w.q.*).transformOf(&b));
        }
        return m;
    }
    /// The box around a shape or group in its own units.
    fn bounds(w: *Walk, n: *Node, s: *const Style, moved: bool) Oom!?Rect {
        w.depth += 1;
        defer w.depth -= 1;
        if (w.depth > 60) return null;
        var r: ?v.Rect = null;
        if (try w.path(n, s, 0.1)) {
            if (w.poly.npts == 0) return null;
            r = w.poly.bounds();
        } else switch (n.tag) {
            .text, .tspan => {
                const mark = w.p.work.used;
                defer w.p.work.used = mark;
                var t = n;
                while (t.tag != .text) t = t.parent orelse return null;
                for (try w.runs(t, w.styleOf(t, null) orelse return null)) |x| if (n.contains(x.n)) {
                    const k = v.Rect.xywh(x.x, x.y - x.up, x.w, x.up + x.down);
                    r = if (r) |o| o.join(k) else k;
                };
            },
            .image, .foreignObject => r = v.Rect.xywh(w.lengthOf(n, "x", s, 0), w.lengthOf(n, "y", s, 1), w.lengthOf(n, "width", s, 0), w.lengthOf(n, "height", s, 1)),
            .g, .svg, .a, .use => {
                if (n.tag == .use) {
                    const t = w.target(n, "href") orelse return null;
                    if (try w.bounds(t, w.styleOf(t, null) orelse return null, true)) |k| r = v.Rect.xywh(k.x + w.lengthOf(n, "x", s, 0), k.y + w.lengthOf(n, "y", s, 1), k.w, k.h);
                }
                var c = n.first;
                while (c) |x| : (c = x.next) if (x.kind == .element) {
                    const z = w.styleOf(x, null) orelse continue;
                    if (z.display == .none) continue;
                    if (try w.bounds(x, z, true)) |k| {
                        const j = v.Rect.xywh(k.x, k.y, k.w, k.h);
                        r = if (r) |o| o.join(j) else j;
                    }
                };
            },
            else => {},
        }
        var k = r orelse return null;
        if (moved and (n.has("transform") or s.moves())) k = k.transform(w.own(n, s, .{}));
        return .{ .x = k.x0, .y = k.y0, .w = k.w(), .h = k.h() };
    }
    fn target(w: *Walk, n: *Node, name: []const u8) ?*Node {
        const a = attr(w.p, n, name) orelse (if (css.is(name, "href")) attr(w.p, n, "xlink:href") else null) orelse return null;
        return w.named(if (std.mem.startsWith(u8, a, "url(")) css.unquote(css.trim(std.mem.trimEnd(u8, a[4..], ")"))) else a);
    }
    fn named(w: *Walk, id: []const u8) ?*Node {
        const i = std.mem.indexOfScalar(u8, id, '#') orelse return null;
        var x: ?*Node = w.p.doc.node;
        while (x) |y| : (x = y.after(w.p.doc.node)) if (y.ns == .svg) if (y.id) |z| if (z.chars().is(id[i + 1 ..])) return y;
        return null;
    }

    // ── Words ───────────────────────────────────────────────────────────────

    fn runs(w: *Walk, t: *Node, s: *const Style) Oom![]Run {
        const a = &w.p.work;
        var l = js.heap.List(Run){};
        var at = [2]f32{ 0, 0 };
        var chunk: usize = 0;
        var space = true;
        try w.words(t, s, &l, &at, &chunk, &space);
        w.anchor(&l, chunk, s);
        _ = a;
        return l.slice();
    }
    fn anchor(_: *Walk, l: *js.heap.List(Run), from: usize, s: *const Style) void {
        if (from == l.n) return;
        const o = l.items[from..l.n];
        const end = o[o.len - 1].x + o[o.len - 1].w;
        const wide = end - o[0].x;
        const d: f32 = switch (s.anchor) {
            .start => if (s.rtl) wide else 0,
            .middle => wide / 2,
            .end => if (s.rtl) 0 else wide,
        };
        for (o) |*x| x.x = if (s.rtl) o[0].x + end - x.x - x.w - d else x.x - d;
    }
    fn words(w: *Walk, n: *Node, s: *const Style, l: *js.heap.List(Run), at: *[2]f32, chunk: *usize, space: *bool) Oom!void {
        const a = &w.p.work;
        if (n.has("x") or n.has("y")) {
            w.anchor(l, chunk.*, s);
            chunk.* = l.n;
            if (n.has("x")) at[0] = w.lengthOf(n, "x", s, 0);
            if (n.has("y")) at[1] = w.lengthOf(n, "y", s, 1);
            if (n.tag == .text) if (n.attr("x") == null) {
                at[0] = 0;
            };
            space.* = true;
        }
        at[0] += w.lengthOf(n, "dx", s, 0);
        at[1] += w.lengthOf(n, "dy", s, 1);
        var c = n.first;
        while (c) |x| : (c = x.next) {
            if (x.kind == .element) {
                if (x.ns != .svg or (x.tag != .tspan and x.tag != .a)) continue;
                const z = w.styleOf(x, s) orelse continue;
                if (z.display != .none) try w.words(x, z, l, at, chunk, space);
                continue;
            }
            if (x.kind != .text) continue;
            const from = js.strings.toUtf8(x.data.?.chars(), try a.alloc(u8, x.data.?.len * 3));
            var k: usize = 0;
            const keep = s.white == .pre or s.white == .pre_wrap;
            for (from) |ch| {
                const sp = css.isSpace(ch);
                if (sp and space.* and !keep) continue;
                from[k] = if (sp) ' ' else ch;
                k += 1;
                space.* = sp;
            }
            // (a space at the very end does not count)
            if (!keep and k > 0 and from[k - 1] == ' ' and x.next == null and n.tag == .text) k -= 1;
            if (k == 0) continue;
            const b = try canvas.oneLine(w.p, from[0..k], .{ .size = s.size, .family = s.family, .weight = s.weight, .italic = s.italic, .small_caps = s.small_caps, .letter_space = s.letter_space, .word_space = s.word_space, .transform_text = s.transform_text, .rtl = s.rtl, .white = .pre, .@"align" = .left, .display = .block, .text_stroke_w = s.stroke_w.or0(1) });
            const m = w.p.text.metrics(s);
            const y = at[1] + switch (s.baseline) {
                .auto => 0,
                .middle => m.x_height / 2,
                .central => (m.ascent - m.descent) / 2,
                .hanging => m.ascent * 0.8,
                .top => m.ascent,
                .bottom => -m.descent,
            };
            const wide = canvas.widthOf(b);
            _ = try l.add(a, .{ .b = b, .s = s, .n = x, .x = at[0], .y = y, .w = wide, .up = m.ascent, .down = m.descent });
            at[0] += wide;
        }
    }

    // ── Drawing ─────────────────────────────────────────────────────────────

    fn walk(w: *Walk, n: *Node, up: ?*const Style, m0: Mat, reg0: Region, alpha0: f32) Oom!void {
        if (n.kind != .element or w.depth > 60) return;
        switch (n.tag) {
            .g, .svg, .a, .use, .text, .image, .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .foreignObject => {},
            .symbol => if (!w.used) return,
            else => return,
        }
        const s = w.styleOf(n, up) orelse return;
        if (s.display == .none or s.opacity <= 0) return;
        w.depth += 1;
        defer w.depth -= 1;
        const mark = w.p.work.used;
        defer w.p.work.used = mark;
        const m = w.own(n, s, m0);
        var reg = reg0;
        if (w.into == null) {
            if (n.has("clip-path")) if (w.target(n, "clip-path")) |c| {
                reg = try w.clip(c, n, s, m, reg);
            };
            if (w.look != null and n.has("clip-path")) if (!w.within(reg)) return;
        }
        var alpha = alpha0;
        const group = switch (n.tag) {
            .g, .svg, .a, .use, .symbol => true,
            else => s.fill != .none and s.stroke != .none,
        };
        const fx = attr(w.p, n, "filter");
        const has_mask = n.has("mask");
        if (w.look == null and w.into == null and ((s.opacity < 1 and group) or s.filter.len > 0 or fx != null or has_mask or s.mixes())) {
            const area = reg.r.meet(w.q.canvas.bounds());
            if (area.empty()) return;
            const keep = w.q.canvas;
            var l = try w.q.layer(area, keep);
            w.q.canvas = l;
            try w.draw(n, s, m, .{ .r = area }, 1);
            l = w.q.canvas;
            for (s.filter) |f| try w.q.filter(&l, area, f, m.meanScale());
            if (fx != null) if (w.target(n, "filter")) |x| try w.effects(x, &l, area, m);
            w.q.canvas = keep;
            var mask = reg.mask;
            if (has_mask) if (w.target(n, "mask")) |x| {
                mask = try w.maskOf(x, n, s, m, area, mask);
            };
            if (s.tone) |t| tone.lay(&w.q.canvas, &l, s.opacity * alpha, mask, t, area) else v.composite(&w.q.canvas, &l, s.opacity * alpha, mask, s.blend, area);
            return;
        }
        alpha *= s.opacity;
        try w.draw(n, s, m, reg, alpha);
    }
    fn within(w: *const Walk, reg: Region) bool {
        const c = w.look.?;
        const x: i32 = @intFromFloat(@floor(c.x));
        const y: i32 = @intFromFloat(@floor(c.y));
        if (x < reg.r.x0 or y < reg.r.y0 or x >= reg.r.x1 or y >= reg.r.y1) return false;
        return if (reg.mask) |k| k.px[@as(usize, @intCast(y)) * k.stride + @as(usize, @intCast(x))] > 127 else true;
    }
    fn draw(w: *Walk, n: *Node, s: *const Style, m: Mat, reg: Region, alpha: f32) Oom!void {
        switch (n.tag) {
            .g, .a => try w.children(n, s, m, reg, alpha),
            .svg => {
                if (n.parent == null or n.parent.?.ns != .svg) return w.children(n, s, m, reg, alpha);
                const r = Rect{ .x = w.lengthOf(n, "x", s, 0), .y = w.lengthOf(n, "y", s, 1), .w = numOf(n, "width", w.port[0], s.size) orelse w.port[0], .h = numOf(n, "height", w.port[1], s.size) orelse w.port[1] };
                try w.port_(n, s, r, m, reg, alpha);
            },
            .use => {
                const t = w.target(n, "href") orelse return;
                const k = m.mul(Mat.translate(w.lengthOf(n, "x", s, 0), w.lengthOf(n, "y", s, 1)));
                const keep = w.used;
                w.used = true;
                defer w.used = keep;
                const z = w.found;
                if (t.tag == .symbol or t.tag == .svg) {
                    const q = w.styleOf(t, s) orelse return;
                    const r = Rect{ .w = numOf(n, "width", w.port[0], s.size) orelse w.port[0], .h = numOf(n, "height", w.port[1], s.size) orelse w.port[1] };
                    try w.port_(t, q, r, k, reg, alpha);
                } else try w.walk(t, s, k, reg, alpha);
                if (w.found != z) w.found = n;
            },
            .symbol => {},
            .text => try w.text(n, s, m, reg, alpha),
            .image => {
                const u = attr(w.p, n, "href") orelse attr(w.p, n, "xlink:href") orelse return;
                const r = Rect{ .x = w.lengthOf(n, "x", s, 0), .y = w.lengthOf(n, "y", s, 1), .w = w.lengthOf(n, "width", s, 0), .h = w.lengthOf(n, "height", s, 1) };
                if (w.look) |c| {
                    const q = (m.invert() orelse return).apply(c);
                    if (q.x >= r.x and q.y >= r.y and q.x < r.x + r.w and q.y < r.y + r.h) w.found = n;
                    return;
                }
                const f = w.q.picture orelse return;
                const o = f(w.q.ctx, u) orelse return;
                if (o.state != .ready) return;
                const keep = w.q.m;
                defer w.q.m = keep;
                w.q.m = m;
                const k = @min(r.w / o.nat_w, r.h / o.nat_h);
                const z = [2]f32{ o.nat_w * k, o.nat_h * k };
                try w.q.drawMedia(o, .{ .x = r.x + (r.w - z[0]) / 2, .y = r.y + (r.h - z[1]) / 2, .w = z[0], .h = z[1] }, .{ .x = 0, .y = 0, .w = @floatFromInt(o.w), .h = @floatFromInt(o.h) }, reg, alpha, false);
            },
            .foreignObject => w.p.once(.warn, "HTML inside of an SVG drawing (foreignObject) is not shown in this viewer."),
            else => try w.shape(n, s, m, reg, alpha),
        }
    }
    fn port_(w: *Walk, n: *Node, s: *const Style, r: Rect, m: Mat, reg0: Region, alpha: f32) Oom!void {
        const keep = w.port;
        defer w.port = keep;
        w.port = portOf(n, r);
        var reg = reg0;
        if (s.overflow_x != .visible or n.tag == .symbol) reg.r = reg.r.meet(IRect.around(v.Rect.xywh(r.x, r.y, r.w, r.h).transform(m)));
        try w.children(n, s, m.mul(viewOf(n, r)), reg, alpha);
    }
    fn children(w: *Walk, n: *Node, s: *const Style, m: Mat, reg: Region, alpha: f32) Oom!void {
        var c = n.first;
        while (c) |x| : (c = x.next) if (x.ns == .svg) try w.walk(x, s, m, reg, alpha);
    }
    fn covers(w: *Walk, ras: *const v.Raster, rule: v.Rule) bool {
        const c = w.look.?;
        const x: i32 = @intFromFloat(@floor(c.x));
        const y: i32 = @intFromFloat(@floor(c.y));
        var h = canvas.Hit{ .x = x };
        ras.fill(rule, .{ .x0 = x, .y0 = y, .x1 = x + 1, .y1 = y + 1 }, w.p.text.acc, &h);
        return h.cov >= 0.3;
    }
    fn shape(w: *Walk, n: *Node, s: *const Style, m: Mat, reg: Region, alpha: f32) Oom!void {
        if (!s.visible) return;
        if (w.look != null and s.no_pointer) return;
        if (!try w.path(n, s, 0.15 / @max(1e-6, m.maxScale()))) return;
        if (w.poly.npts == 0) return;
        const acc = w.p.text.acc;
        var ras = v.Raster.init(w.p.text.edges);
        const rule: v.Rule = if (s.fill_even or (w.into != null and n.attrIs("clip-rule", "evenodd"))) .even_odd else .nonzero;
        const box = w.poly.bounds();
        if ((s.fill != .none or w.into != null) and n.tag != .line) {
            ras.addPoly(&w.poly, m);
            if (w.into) |k| {
                var z = v.MaskWriter{ .mask = k };
                ras.fill(rule, reg.r, acc, &z);
                return;
            }
            if (w.look != null) {
                if (w.covers(&ras, rule)) w.found = n;
            } else if (try w.source(s, s.fill, s.fill_opacity, box, m)) |f| {
                var z = canvas.Shape{ .ras = &ras, .rule = rule, .source = f };
                z.put(acc, &w.q.canvas, reg, alpha, .normal);
            }
        }
        if (w.into != null) return;
        const wide = s.stroke_w.or0(@sqrt((w.port[0] * w.port[0] + w.port[1] * w.port[1]) / 2));
        if (s.stroke != .none and wide > 0) {
            ras.reset();
            var dash: [32]f32 = undefined;
            const nd = @min(dash.len, s.dashes.len);
            var k: f32 = 1;
            if (n.attrNum("pathLength")) |x| if (x > 0) {
                k = along(&w.poly, 0)[0] / @as(f32, @floatCast(x));
            };
            for (dash[0..nd], s.dashes[0..nd]) |*d, x| d.* = x.or0(w.port[0]) * k;
            const how = v.Stroke{ .width = wide, .cap = @enumFromInt(@intFromEnum(s.cap)), .join = switch (s.join) {
                .miter => .miter,
                .round => .round,
                .bevel => .bevel,
            }, .miter_limit = s.miter, .dashes = dash[0..nd], .dash_offset = s.dash_offset.or0(w.port[0]) * k };
            if (n.attrIs("vector-effect", "non-scaling-stroke")) {
                const g = w.q.dpr;
                for (w.poly.pts[0..w.poly.npts]) |*x| x.* = m.apply(x.*).scale(1 / g);
                v.stroke(&w.poly, how, Mat.scaling(g, g), 0.1, &ras);
            } else v.stroke(&w.poly, how, m, 0.1, &ras);
            if (w.look != null) {
                if (w.covers(&ras, .nonzero)) w.found = n;
                return;
            } else if (try w.source(s, s.stroke, s.stroke_opacity, box, m)) |f| {
                var z = canvas.Shape{ .ras = &ras, .rule = .nonzero, .source = f };
                z.put(acc, &w.q.canvas, reg, alpha, .normal);
            }
        }
        if (w.look == null) try w.markers(n, s, m, reg, alpha, wide);
    }
    /// Arrow heads and the like.
    fn markers(w: *Walk, n: *Node, s: *const Style, m: Mat, reg: Region, alpha: f32, wide: f32) Oom!void {
        for ([_][]const u8{ "marker-start", "marker-mid", "marker-end" }, 0..) |name, i| {
            var x: ?*Node = n;
            // (it is inherited from groups)
            while (x) |y| : (x = y.parent) if (y.ns != .svg or y.has(name)) break;
            const holder = x orelse continue;
            if (holder.ns != .svg) continue;
            const k = w.target(holder, name) orelse continue;
            if (!try w.path(n, s, 0.2) or w.poly.npts < 2) continue;
            const l = try w.p.work.alloc(Pt, w.poly.npts);
            @memcpy(l, w.poly.pts[0..l.len]);
            const last = l.len - 1;
            const from: usize = if (i == 0) 0 else if (i == 2) last else 1;
            const to: usize = if (i == 0) 1 else if (i == 2) last + 1 else last;
            for (from..to) |j| {
                const at = l[j];
                const d0 = if (j > 0) at.sub(l[j - 1]) else l[1].sub(at);
                const d1 = if (j < last) l[j + 1].sub(at) else d0;
                const d = d0.unit().add(d1.unit());
                var turn: f32 = @floatCast(k.attrNum("orient") orelse 0);
                if (k.attr("orient")) |o| if (o.chars().is("auto") or o.chars().is("auto-start-reverse")) {
                    turn = std.math.atan2(d.y, d.x) * 180 / std.math.pi + @as(f32, if (i == 0 and o.chars().is("auto-start-reverse")) 180 else 0);
                };
                const units: f32 = if (k.attrIs("markerUnits", "userSpaceOnUse")) 1 else wide;
                const mw: f32 = @floatCast(k.attrNum("markerWidth") orelse 3);
                const mh: f32 = @floatCast(k.attrNum("markerHeight") orelse 3);
                const view = viewOf(k, .{ .w = mw, .h = mh });
                const ref = view.apply(.{ .x = numOf(k, "refX", 0, 0) orelse 0, .y = numOf(k, "refY", 0, 0) orelse 0 });
                const z = m.mul(Mat.translate(at.x, at.y)).mul(Mat.rotate(turn)).mul(Mat.scaling(units, units)).mul(Mat.translate(-ref.x, -ref.y));
                var g = reg;
                g.r = g.r.meet(IRect.around(v.Rect.xywh(0, 0, mw, mh).transform(z)));
                const q = w.styleOf(k, null) orelse continue;
                try w.children(k, q, z.mul(view), g, alpha);
            }
        }
    }
    fn text(w: *Walk, n: *Node, s: *const Style, m: Mat, reg: Region, alpha: f32) Oom!void {
        if (!s.visible) return;
        const l = try w.runs(n, s);
        if (w.look) |c| {
            if (s.no_pointer) return;
            const q = (m.invert() orelse return).apply(c);
            for (l) |x| if (q.x >= x.x and q.x < x.x + x.w and q.y >= x.y - x.up and q.y < x.y + x.down) {
                w.found = x.n.parent;
            };
            return;
        }
        const p = w.q;
        const keep = p.m;
        defer p.m = keep;
        p.m = m;
        if (w.into) |k| {
            for (l) |x| p.oneLine(x.b, x.x, x.y, st.black, .{ .r = reg.r }, k, false);
            return;
        }
        var box: ?v.Rect = null;
        for (l) |x| {
            const k = v.Rect.xywh(x.x, x.y - x.up, x.w, x.up + x.down);
            box = if (box) |o| o.join(k) else k;
        }
        for (l) |x| {
            const z = @constCast(x.b.style);
            if (x.s.stroke == .color) {
                z.text_stroke_c = faded(x.s.stroke.color, x.s.stroke_opacity * alpha);
                p.oneLine(x.b, x.x, x.y, st.black, reg, null, true);
            }
            switch (x.s.fill) {
                .none => {},
                .color => |c| p.oneLine(x.b, x.x, x.y, faded(c, x.s.fill_opacity * alpha), reg, null, false),
                .url => if (try w.source(x.s, x.s.fill, x.s.fill_opacity, box.?, m)) |f| {
                    const k = try p.newMask(reg.r);
                    p.oneLine(x.b, x.x, x.y, st.black, .{ .r = reg.r }, k, false);
                    if (reg.mask) |o| paint.Paint.meetMask(k, o, reg.r);
                    var e: [8]v.Edge = undefined;
                    var ras = v.Raster.init(&e);
                    const h: f32 = @floatFromInt(reg.r.y1);
                    ras.line(.{ .x = 0, .y = 0 }, .{ .x = 0, .y = h });
                    ras.line(.{ .x = @floatFromInt(reg.r.x1), .y = h }, .{ .x = @floatFromInt(reg.r.x1), .y = 0 });
                    var q = canvas.Shape{ .ras = &ras, .rule = .nonzero, .source = f };
                    q.put(w.p.text.acc, &p.canvas, .{ .r = reg.r, .mask = k }, alpha, .normal);
                },
            }
        }
        if (n.first) |c| if (c.next != null) {
            var x: ?*Node = c;
            while (x) |y| : (x = y.next) if (y.tag == .textPath) w.p.once(.warn, "Text along a path is not shown in this viewer.");
        };
    }

    // ── Colours, clips, masks ───────────────────────────────────────────────

    fn source(w: *Walk, s: *const Style, f: st.Paint, opacity: f32, box: v.Rect, m: Mat) Oom!?canvas.Source {
        const u = switch (f) {
            .none => return null,
            .color => |c| return .{ .paint = .{ .solid = paint.pre(faded(c, opacity)) } },
            .url => |u| u,
        };
        const g = w.named(u) orelse return null;
        if (g.tag == .pattern) return w.pattern(g, box, m, opacity);
        if (g.tag != .linearGradient and g.tag != .radialGradient) return null;
        // What it does not say is said by the one it points to.
        var k = g;
        var stops = g;
        var chain: [8]*Node = undefined;
        var nc: usize = 0;
        while (nc < chain.len) {
            chain[nc] = k;
            nc += 1;
            if (hasStops(stops) == false and hasStops(k)) stops = k;
            k = w.target(k, "href") orelse break;
        }
        const get = struct {
            fn f_(c: []*Node, name: []const u8) ?*Node {
                for (c) |x| if (x.has(name)) return x;
                return null;
            }
        }.f_;
        const c = chain[0..nc];
        const user = if (get(c, "gradientUnits")) |x| x.attrIs("gradientUnits", "userSpaceOnUse") else false;
        const wide: f32 = if (user) w.port[0] else 1;
        const high: f32 = if (user) w.port[1] else 1;
        const side: f32 = if (user) @sqrt((wide * wide + high * high) / 2) else 1;
        const num = struct {
            c: []*Node,
            fn of(z: @This(), name: []const u8, r: f32, d: f32) f32 {
                const x = get(z.c, name) orelse return d * r;
                return numOf(x, name, r, 16) orelse (d * r);
            }
        }{ .c = c };
        var t = m;
        if (!user) {
            if (box.w() <= 0 or box.h() <= 0) return null;
            t = t.mul(.{ .a = box.w(), .d = box.h(), .e = box.x0, .f = box.y0 });
        }
        if (get(c, "gradientTransform")) |x| if (syntax.transform(attr(w.p, x, "gradientTransform") orelse "")) |q| {
            t = t.mul(q);
        };
        const q = &(try w.p.work.alloc(v.Gradient, 1))[0];
        q.* = .{};
        if (get(c, "spreadMethod")) |x| q.spread = if (x.attrIs("spreadMethod", "reflect")) .reflect else if (x.attrIs("spreadMethod", "repeat")) .repeat else .pad;
        var l: [64]v.Stop = undefined;
        var n: usize = 0;
        var x = stops.first;
        while (x) |y| : (x = y.next) if (y.tag == .stop and n < l.len) {
            const z = w.styleOf(y, s) orelse continue;
            const o = numOf(y, "offset", 1, 1) orelse 0;
            l[n] = .{ .offset = @max(if (n > 0) l[n - 1].offset else 0, std.math.clamp(o, 0, 1)), .r = z.stop_color[0], .g = z.stop_color[1], .b = z.stop_color[2], .a = z.stop_color[3] * z.stop_opacity };
            n += 1;
        };
        if (n == 0) return null;
        const end = l[n - 1];
        const flat = canvas.Source{ .paint = .{ .solid = paint.pre(.{ end.r, end.g, end.b, end.a * opacity }) } };
        if (g.tag == .linearGradient) {
            if (!q.linear(.{ .x = num.of("x1", wide, 0), .y = num.of("y1", high, 0) }, .{ .x = num.of("x2", wide, 1), .y = num.of("y2", high, 0) }, t)) return flat;
        } else {
            const cx = num.of("cx", wide, 0.5);
            const cy = num.of("cy", high, 0.5);
            const fx = if (get(c, "fx") != null) num.of("fx", wide, 0) else cx;
            const fy = if (get(c, "fy") != null) num.of("fy", high, 0) else cy;
            if (!q.radial(.{ .x = cx, .y = cy }, num.of("r", side, 0.5), .{ .x = fx, .y = fy }, num.of("fr", side, 0), t)) return flat;
        }
        q.setStops(l[0..n], opacity);
        return .{ .paint = .{ .gradient = q } };
    }
    fn hasStops(n: *Node) bool {
        var c = n.first;
        while (c) |x| : (c = x.next) if (x.tag == .stop) return true;
        return false;
    }
    /// One tile drawn at the size it is seen.
    fn pattern(w: *Walk, g: *Node, box: v.Rect, m: Mat, opacity: f32) Oom!?canvas.Source {
        if (w.depth > 20) return null;
        const user = g.attrIs("patternUnits", "userSpaceOnUse");
        const r = if (user) Rect{ .x = numOf(g, "x", w.port[0], 16) orelse 0, .y = numOf(g, "y", w.port[1], 16) orelse 0, .w = numOf(g, "width", w.port[0], 16) orelse 0, .h = numOf(g, "height", w.port[1], 16) orelse 0 } else Rect{ .x = box.x0 + box.w() * (numOf(g, "x", 1, 1) orelse 0), .y = box.y0 + box.h() * (numOf(g, "y", 1, 1) orelse 0), .w = box.w() * (numOf(g, "width", 1, 1) orelse 0), .h = box.h() * (numOf(g, "height", 1, 1) orelse 0) };
        if (r.w <= 0 or r.h <= 0) return null;
        var t = m;
        if (attr(w.p, g, "patternTransform")) |x| if (syntax.transform(x)) |q| {
            t = t.mul(q);
        };
        const k = @max(0.01, t.maxScale());
        const pw: u32 = @intFromFloat(std.math.clamp(@round(r.w * k), 1, 2048));
        const ph: u32 = @intFromFloat(std.math.clamp(@round(r.h * k), 1, 2048));
        const px = try w.p.work.alloc(u8, @as(usize, pw) * ph * 4);
        @memset(px, 0);
        const scale = Mat.scaling(@as(f32, @floatFromInt(pw)) / r.w, @as(f32, @floatFromInt(ph)) / r.h);
        const keep = w.q.canvas;
        const poly = w.poly;
        const edges = w.p.text.edges;
        // (the shape that is being filled keeps its own)
        w.poly = .init(try w.p.work.alloc(Pt, 4096), try w.p.work.alloc(v.Contour, 512));
        w.p.text.edges = try w.p.work.alloc(v.Edge, 8192);
        w.q.canvas = v.Canvas.init(px, pw, ph, @as(usize, pw) * 4);
        const tape = w.q.tape;
        w.q.tape = null;
        defer w.q.tape = tape;
        const s = w.styleOf(g, null) orelse return null;
        const view = if (viewBox(g) != null) viewOf(g, .{ .w = r.w, .h = r.h }) else Mat.translate(-r.x, -r.y);
        try w.children(g, s, scale.mul(view), .{ .r = IRect.wh(pw, ph) }, opacity);
        w.q.canvas = keep;
        w.poly = poly;
        w.p.text.edges = edges;
        const o = &(try w.p.work.alloc(Media, 1))[0];
        o.* = .{ .kind = .canvas, .state = .ready, .w = pw, .h = ph, .px = px };
        const inv = t.mul(Mat.translate(r.x, r.y)).mul(scale.invert().?).invert() orelse return null;
        return .{ .tile = .{ .m = o, .inv = inv, .again = .{ true, true }, .cv = undefined, .mask = null, .opacity = 1, .mode = .normal } };
    }
    fn unit(w: *Walk, c: *Node, name: []const u8, n: *Node, s: *const Style, m: Mat) Oom!Mat {
        if (!c.attrIs(name, "objectBoundingBox")) return m;
        const b = try w.bounds(n, s, false) orelse return m;
        return m.mul(.{ .a = b.w, .d = b.h, .e = b.x, .f = b.y });
    }
    fn clip(w: *Walk, c: *Node, n: *Node, s: *const Style, m0: Mat, reg0: Region) Oom!Region {
        if (c.tag != .clipPath) return reg0;
        const m = try w.unit(c, "clipPathUnits", n, s, m0);
        const area = if (w.look) |k| IRect{ .x0 = toInt(k.x), .y0 = toInt(k.y), .x1 = toInt(k.x) + 1, .y1 = toInt(k.y) + 1 } else reg0.r;
        if (area.empty()) return reg0;
        const k = try w.q.newMask(area);
        var g = Walk{ .p = w.p, .q = w.q, .port = w.port, .poly = .init(try w.p.work.alloc(Pt, 16384), try w.p.work.alloc(v.Contour, 1024)), .into = k, .depth = w.depth };
        try g.children(c, s, m, .{ .r = area }, 1);
        if (reg0.mask) |o| if (w.look == null) paint.Paint.meetMask(k, o, area);
        return .{ .r = area, .mask = k };
    }
    fn maskOf(w: *Walk, c: *Node, n: *Node, s: *const Style, m0: Mat, area: IRect, old: ?*v.Mask) Oom!?*v.Mask {
        const m = try w.unit(c, "maskContentUnits", n, s, m0);
        const keep = w.q.canvas;
        w.q.canvas = try w.q.layer(area, keep);
        const tape = w.q.tape;
        w.q.tape = null;
        defer w.q.tape = tape;
        const z = w.styleOf(c, null) orelse return old;
        try w.children(c, z, m, .{ .r = area }, 1);
        const k = try w.q.newMask(area);
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            const from = w.q.canvas.px + @as(usize, @intCast(y)) * w.q.canvas.stride;
            const to = paint.Paint.maskRow(k, y);
            for (@intCast(area.x0)..@intCast(area.x1)) |x| to[x] = @intCast((@as(u32, from[x * 4]) * 18 + @as(u32, from[x * 4 + 1]) * 183 + @as(u32, from[x * 4 + 2]) * 54 + 127) / 255);
        }
        w.q.canvas = keep;
        if (old) |o| paint.Paint.meetMask(k, o, area);
        return k;
    }

    // ── <filter> ────────────────────────────────────────────────────────────

    fn effects(w: *Walk, f: *Node, l: *v.Canvas, area: IRect, m: Mat) Oom!void {
        const k = m.meanScale();
        const Named = struct { name: []const u8, c: v.Canvas };
        var made: [16]Named = undefined;
        var n: usize = 1;
        made[0] = .{ .name = "SourceGraphic", .c = l.* };
        var last = l.*;
        var c = f.first;
        while (c) |x| : (c = x.next) if (x.kind == .element) {
            const name = (x.name orelse continue).chars();
            const in = struct {
                fn f_(z: []const Named, y: *Node, a: []const u8, d: v.Canvas) v.Canvas {
                    const s = y.attr(a) orelse return d;
                    var i = z.len;
                    while (i > 0) {
                        i -= 1;
                        if (s.chars().is(z[i].name)) return z[i].c;
                    }
                    return d;
                }
            }.f_;
            const from = in(made[0..n], x, "in", last);
            var o = try w.q.layer(area, l.*);
            const blank = o;
            const black = x.attrIs("in", "SourceAlpha");
            const s = w.styleOf(x, null) orelse continue;
            const flood = blk: {
                var cx = st.Ctx{ .a = &w.p.work, .current = s.color };
                const q = st.color(attr(w.p, x, "flood-color") orelse "black", &cx) orelse st.black;
                break :blk faded(q, @floatCast(x.attrNum("flood-opacity") orelse 1));
            };
            if (name.is("feGaussianBlur") or name.is("feOffset") or name.is("feDropShadow")) {
                const d: f32 = @floatCast(x.attrNum("stdDeviation") orelse @as(f64, if (name.is("feDropShadow")) 2 else 0));
                const dx: f32 = @floatCast(x.attrNum("dx") orelse @as(f64, if (name.is("feDropShadow")) 2 else 0));
                const dy: f32 = @floatCast(x.attrNum("dy") orelse @as(f64, if (name.is("feDropShadow")) 2 else 0));
                if (name.is("feDropShadow")) {
                    v.composite(&o, &from, 1, null, .normal, area);
                    try w.q.filter(&o, area, .{ .kind = .shadow, .shadow = .{ .x = dx, .y = dy, .blur = d * 2, .color = flood } }, k);
                } else {
                    const ix = toInt(dx * k);
                    const iy = toInt(dy * k);
                    var y = area.y0;
                    while (y < area.y1) : (y += 1) if (y - iy >= area.y0 and y - iy < area.y1) {
                        const a = from.px + @as(usize, @intCast(y - iy)) * from.stride;
                        const b = o.px + @as(usize, @intCast(y)) * o.stride;
                        var i = @max(area.x0, area.x0 + ix);
                        while (i < @min(area.x1, area.x1 + ix)) : (i += 1) {
                            const q = a[@as(usize, @intCast(i - ix)) * 4 ..][0..4].*;
                            b[@as(usize, @intCast(i)) * 4 ..][0..4].* = if (black) .{ 0, 0, 0, q[3] } else q;
                        }
                    };
                    if (d > 0) try w.q.filter(&o, area, .{ .kind = .blur, .x = d }, k);
                }
            } else if (name.is("feMerge")) {
                var y = x.first;
                while (y) |z| : (y = z.next) if (z.kind == .element) {
                    const q = in(made[0..n], z, "in", last);
                    v.composite(&o, &q, 1, null, .normal, area);
                };
            } else if (name.is("feFlood")) {
                const keep = w.q.canvas;
                w.q.canvas = o;
                w.q.fillPx(area, flood, null);
                w.q.canvas = keep;
            } else if (name.is("feComposite") or name.is("feBlend")) {
                const under = in(made[0..n], x, "in2", last);
                const op = x.attr("operator");
                if (op != null and (op.?.chars().is("in") or op.?.chars().is("out"))) {
                    var y = area.y0;
                    while (y < area.y1) : (y += 1) {
                        const a = from.px + @as(usize, @intCast(y)) * from.stride;
                        const b = under.px + @as(usize, @intCast(y)) * under.stride;
                        const q = o.px + @as(usize, @intCast(y)) * o.stride;
                        for (@intCast(area.x0)..@intCast(area.x1)) |i| for (0..4) |j| {
                            q[i * 4 + j] = paint.mul8(a[i * 4 + j], if (op.?.chars().is("in")) b[i * 4 + 3] else 255 - b[i * 4 + 3]);
                        };
                    }
                } else {
                    v.composite(&o, &under, 1, null, .normal, area);
                    var mode = v.Blend.normal;
                    if (x.attr("mode")) |z| inline for (.{ "multiply", "screen", "overlay", "darken", "lighten" }) |t| if (z.chars().is(t)) {
                        mode = @field(v.Blend, t);
                    };
                    v.composite(&o, &from, 1, null, mode, area);
                }
            } else if (name.is("feColorMatrix")) {
                var t: [20]f32 = .{ 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0 };
                const vals = attr(w.p, x, "values") orelse "";
                const saturate = x.attrIs("type", "saturate");
                const hue = x.attrIs("type", "hueRotate");
                if (!saturate and !hue) _ = syntax.numbers(vals, &t);
                v.composite(&o, &from, 1, null, .normal, area);
                if (saturate or hue) {
                    try w.q.filter(&o, area, .{ .kind = if (hue) .hue else .saturate, .x = syntax.number(vals) orelse 1 }, k);
                } else {
                    var y = area.y0;
                    while (y < area.y1) : (y += 1) {
                        const q = o.px + @as(usize, @intCast(y)) * o.stride;
                        for (@intCast(area.x0)..@intCast(area.x1)) |i| {
                            const e = q[i * 4 ..][0..4];
                            const a = @as(f32, @floatFromInt(e[3])) / 255;
                            const z = if (a > 0) 1 / (a * 255) else 0;
                            const g = [5]f32{ @as(f32, @floatFromInt(e[2])) * z, @as(f32, @floatFromInt(e[1])) * z, @as(f32, @floatFromInt(e[0])) * z, a, 1 };
                            var h: [4]f32 = @splat(0);
                            for (0..4) |r| {
                                for (0..5) |j| h[r] += t[r * 5 + j] * g[j];
                                h[r] = std.math.clamp(h[r], 0, 1);
                            }
                            e.* = paint.bytes(paint.pre(h));
                        }
                    }
                }
            } else {
                o = blank;
                w.p.once(.warn, "Some parts of SVG filters are not supported in this viewer.");
                continue;
            }
            last = o;
            if (n < made.len) if (attr(w.p, x, "result")) |r| {
                made[n] = .{ .name = r, .c = o };
                n += 1;
            };
        };
        l.* = last;
    }
};
fn toInt(x: f32) i32 {
    return @intFromFloat(@floor(std.math.clamp(x, -1e6, 1e6)));
}
fn faded(c: st.Color, a: f32) st.Color {
    return .{ c[0], c[1], c[2], c[3] * a };
}

pub fn paintBox(q: *paint.Paint, b: *boxes.Box, r: Rect) Oom!void {
    const p: *Page = @ptrCast(@alignCast(q.ctx.?));
    const n = b.node.?;
    const mark = p.work.used;
    defer p.work.used = mark;
    const keep = q.a;
    q.a = &p.work;
    defer q.a = keep;
    var w = try Walk.init(p, portOf(n, r));
    // (its own transform, opacity and clip are those of its box)
    try w.children(n, b.style, q.m.mul(viewOf(n, r)), q.outer, 1);
}
/// The shape at a point of the window, else the <svg> itself.
pub fn hit(p: *Page, b: *boxes.Box, x: f32, y: f32) *Node {
    const n = b.node.?;
    const mark = p.work.used;
    defer p.work.used = mark;
    const keep = p.paint.a;
    p.paint.a = &p.work;
    defer p.paint.a = keep;
    const r = inner(b);
    var w = Walk.init(p, portOf(n, r)) catch return n;
    w.look = .{ .x = x, .y = y };
    w.children(n, b.style, (p.matrixOf(b) orelse Mat{}).mul(viewOf(n, r)), .{ .r = .{ .x0 = -30000, .y0 = -30000, .x1 = 30000, .y1 = 30000 } }, 1) catch {};
    return w.found orelse n;
}
/// From the units of an element to the window.
pub fn matrixOf(p: *Page, n: *Node) Mat {
    const t = topOf(n);
    const b = boxes.of(t) orelse return .{};
    const r = inner(b);
    var chain: [64]*Node = undefined;
    var k: usize = 0;
    var x = n;
    while (x != t and k < chain.len) : (x = x.parent orelse break) {
        chain[k] = x;
        k += 1;
    }
    const mark = p.work.used;
    defer p.work.used = mark;
    var m = (p.matrixOf(b) orelse Mat{}).mul(viewOf(t, r));
    var w = Walk.init(p, portOf(t, r)) catch return m;
    while (k > 0) {
        k -= 1;
        m = w.own(chain[k], w.styleOf(chain[k], null) orelse continue, m);
    }
    return m;
}
/// The box around it in its own units.
pub fn boundsOf(p: *Page, n: *Node) ?Rect {
    const mark = p.work.used;
    defer p.work.used = mark;
    const t = topOf(n);
    var w = Walk.init(p, if (boxes.of(t)) |b| portOf(t, inner(b)) else .{ 300, 150 }) catch return null;
    return w.bounds(n, w.styleOf(n, null) orelse return null, false) catch null;
}
/// The same in the window.
pub fn rectOf(p: *Page, n: *Node) ?Rect {
    const r = boundsOf(p, n) orelse return null;
    const k = v.Rect.xywh(r.x, r.y, r.w, r.h).transform(matrixOf(p, n));
    return .{ .x = k.x0, .y = k.y0, .w = k.w(), .h = k.h() };
}
/// How long a path is, and the point `d` along it.
fn along(q: *const v.Poly, d: f32) [3]f32 {
    var sum: f32 = 0;
    var at: ?Pt = null;
    var end = Pt{};
    for (0..q.ncont) |i| {
        const l = q.contour(i);
        if (l.len == 0) continue;
        end = l[0];
        const n = if (q.contours[i].closed) l.len else l.len - 1;
        for (0..n) |j| {
            const a = l[j];
            const b = l[(j + 1) % l.len];
            const k = b.sub(a).len();
            if (at == null and sum + k >= d and k > 0) at = a.lerp(b, @max(0, d - sum) / k);
            sum += k;
            end = b;
        }
    }
    const o = at orelse end;
    return .{ sum, o.x, o.y };
}
pub fn length(p: *Page, n: *Node, d: f64) [3]f32 {
    const mark = p.work.used;
    defer p.work.used = mark;
    var w = Walk.init(p, .{ 300, 150 }) catch return @splat(0);
    if (!(w.path(n, w.styleOf(n, null) orelse return @splat(0), 0.02) catch false)) return @splat(0);
    return along(&w.poly, @floatCast(d));
}
