//! From boxes to pixels, and from a point to the box that is seen there:
//! both go the same way through the page.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const st = @import("style.sig");
const dom = @import("dom.sig");
const boxes = @import("boxes.sig");
const lines = @import("lines.sig");
const layout = @import("layout.sig");
const text = @import("text.sig");
const emoji = @import("emoji.sig");
const forms = @import("forms.sig");
const css = @import("css.sig");
const tone = @import("tone.sig");
const Media = @import("media.sig").Media;
const Box = boxes.Box;
const Rect = boxes.Rect;
const Style = st.Style;
const Color = st.Color;
const Mat = v.Mat;
const IRect = v.IRect;
const Space = @import("space.sig").Space;
const Plane = @import("space.sig").Plane;
const Oom = boxes.Oom;
const Tape = @import("tape.sig").Tape;
const inf = std.math.inf(f32);

/// What a box cuts off from the boxes that hang on it.
const Clip = struct { up: ?*const Clip, r: Rect, rad: [4][2]f32, round: bool, shape: ?*Box = null, x: bool = true, y: bool = true };
pub const Region = struct { r: IRect, mask: ?*v.Mask = null };

pub const Paint = struct {
    a: *js.heap.Arena,
    text: *text.Text,
    l: *layout.Layout,
    root: *Box = undefined,
    canvas: v.Canvas = undefined,
    m: Mat = .{},
    dpr: f32 = 1,
    scroll: [2]f32 = .{ 0, 0 },
    /// Clips from here outwards are in `outer` already.
    stop: ?*const Clip = null,
    outer: Region = .{ .r = .{} },
    last_clip: ?*const Clip = null,
    last_region: Region = .{ .r = .{} },
    last_ok: bool = false,
    points: []v.Pt = &.{},
    contours: []v.Contour = &.{},
    /// Looking for what lies at a point instead of painting.
    probe: ?v.Pt = null,
    found: ?*Box = null,
    found_bar: ?struct { b: *Box, axis: u1 } = null,
    scrollers: js.heap.List(*Box) = .{},
    /// Turns out of the plane that the parent has already made.
    /// Where the box of the moment stands to the plane `base` that its
    /// space belongs to.
    space: Space = .{},
    base: Mat = .{},
    focus: ?*const dom.Node = null,
    caret_on: bool = true,
    dark: bool = false,
    /// What lies behind the page shows through it.
    open: bool = false,
    /// Printing: no scrollbars.
    paper: bool = false,
    /// Takes the words of a sheet; null where they are not painted right on it.
    tape: ?*Tape = null,
    /// How much is left of a color in the layers around; 0: they do more
    /// than fade.
    fade: f32 = 1,
    selection: Color = .{ 0.2, 0.55, 1, 0.45 },
    drawing: ?*const fn (p: *Paint, b: *Box, r: Rect) Oom!void = null,
    /// The picture behind an address, for backgrounds.
    picture: ?*const fn (ctx: ?*anyopaque, url: []const u8) ?*Media = null,
    media: ?*const fn (ctx: ?*anyopaque, n: *dom.Node, w: f32, h: f32) ?*Media = null,
    ctx: ?*anyopaque = null,

    pub fn init(p: *Paint, a: *js.heap.Arena) Oom!void {
        p.points = try a.alloc(v.Pt, 32768);
        p.contours = try a.alloc(v.Contour, 4096);
    }

    // ── Before ──────────────────────────────────────────────────────────────

    /// Places in the page and what cuts what, after layout or scrolling.
    pub fn settle(p: *Paint, root: *Box, a: *js.heap.Arena) Oom!void {
        p.root = root;
        root.ax = 0;
        root.ay = 0;
        root.clip = null;
        p.scrollers = .{};
        try p.settleIn(root, a);
    }
    fn settleIn(p: *Paint, b: *Box, a: *js.heap.Arena) Oom!void {
        if (b.marker) |x| try p.place(x, a);
        var c = b.first;
        while (c) |x| : (c = x.next) {
            if (x.kind == .text or x.kind == .br) continue;
            try p.place(x, a);
            try p.settleIn(x, a);
        }
        if ((b.style.overflow_x == .auto or b.style.overflow_x == .scroll or b.style.overflow_y == .auto or b.style.overflow_y == .scroll) and (b.scrolls(0) or b.scrolls(1)) and b.node != null) _ = try p.scrollers.add(a, b);
    }
    fn place(p: *Paint, x: *Box, a: *js.heap.Arena) Oom!void {
        const s = x.style;
        if (x.kind == .inline_) {
            // Its text stands where the block around it says; x and y are
            // how far it is moved from there.
            const u = x.up orelse x.parent.?;
            var pa = x.parent.?;
            while (pa.kind == .inline_ and pa != u) break;
            const base = if (x.parent.?.kind == .inline_) [2]f32{ x.parent.?.ax, x.parent.?.ay } else [2]f32{ 0, 0 };
            pa = x.parent.?;
            x.ax = base[0];
            x.ay = base[1];
            if (s.position == .relative) {
                x.ax += s.inset[3].get(u.w) orelse -(s.inset[1].or0(u.w));
                x.ay += s.inset[0].get(u.h) orelse -(s.inset[2].or0(u.h));
            }
            x.clip = u.clip;
            return;
        }
        const u = x.up orelse {
            // Fixed to the window
            x.ax = x.x;
            x.ay = x.y;
            x.clip = null;
            return;
        };
        x.ax = u.ax + x.x;
        x.ay = u.ay + x.y;
        // A box inside a moved inline box moves along.
        if (x.parent) |q| if (q.kind == .inline_ and x.out != .absolute) {
            x.ax += q.ax;
            x.ay += q.ay;
        };
        if (u == p.root) {
            x.ax -= p.scroll[0];
            x.ay -= p.scroll[1];
        } else if (u.node) |n| if (u.style.clips() or u.kind == .field) {
            x.ax -= n.scroll_x;
            x.ay -= n.scroll_y;
        };
        if (s.position == .relative) {
            const h = if (u.known != null) u.known else null;
            x.ax += s.inset[3].get(u.innerW()) orelse -(s.inset[1].or0(u.innerW()));
            x.ay += s.inset[0].get(h) orelse -(s.inset[2].get(h) orelse 0);
        } else if (s.position == .sticky) p.stick(x, u);
        x.clip = try p.clipOf(u, a);
    }
    /// The clip for boxes inside u.
    fn clipOf(p: *Paint, u: *Box, a: *js.heap.Arena) Oom!?*const Clip {
        const s = u.style;
        const up: ?*const Clip = @ptrCast(@alignCast(u.clip));
        if (u == p.root) return null;
        if (!s.clips() and u.kind != .field and !u.style.clip) return up;
        // (what is propagated to the window clips nothing here)
        if (u.node) |n| if (n.isEl(.html) or (n.isEl(.body) and p.bodyGives(u))) return up;
        const c = &(try a.alloc(Clip, 1))[0];
        const rad = radii(u, u.w, u.h);
        c.* = .{ .up = up, .r = .{ .x = u.ax + u.b[3], .y = u.ay + u.b[0], .w = u.w - u.b[1] - u.b[3], .h = u.h - u.b[0] - u.b[2] }, .rad = inset(rad, u.b), .round = false, .x = s.overflow_x != .visible or u.kind == .field, .y = s.overflow_y != .visible or u.kind == .field };
        for (c.rad) |q| c.round = c.round or (q[0] > 0.5 and q[1] > 0.5);
        return c;
    }
    pub fn bodyGives(_: *const Paint, b: *const Box) bool {
        const h = b.parent orelse return false;
        return !h.style.clips();
    }
    fn stick(p: *Paint, x: *Box, u: *Box) void {
        // The nearest box that scrolls
        var port: *Box = u;
        while (port != p.root and !(port.style.clips() and port.style.overflow_x != .clip)) port = port.up orelse p.root;
        const top = if (port == p.root) 0 else port.ay + port.b[0];
        const left = if (port == p.root) 0 else port.ax + port.b[3];
        const h = if (port == p.root) p.l.vh else port.h - port.b[0] - port.b[2];
        const w = if (port == p.root) p.l.vw else port.w - port.b[1] - port.b[3];
        const s = x.style;
        const lo_y = u.ay + u.b[0] + u.p[0];
        const hi_y = u.ay + @max(u.h - u.b[2] - u.p[2], if (u == port) u.sh else 0);
        if (s.inset[0].get(h)) |t| {
            if (x.ay < top + t) x.ay = @max(x.ay, @min(top + t, hi_y - x.h - x.m[2]));
        }
        if (s.inset[2].get(h)) |t| {
            if (x.ay + x.h > top + h - t) x.ay = @min(x.ay, @max(top + h - t - x.h, lo_y + x.m[0]));
        }
        if (s.inset[3].get(w)) |t| {
            const hi = u.ax + @max(u.w - u.b[1] - u.p[1], if (u == port) u.sw else 0);
            if (x.ax < left + t) x.ax = @max(x.ax, @min(left + t, hi - x.w - x.m[1]));
        }
        if (s.inset[1].get(w)) |t| {
            if (x.ax + x.w > left + w - t) x.ax = @min(x.ax, @max(left + w - t - x.w, u.ax + u.b[3] + u.p[3] + x.m[3]));
        }
    }

    // ── The order of things ─────────────────────────────────────────────────

    pub fn run(p: *Paint, canvas: v.Canvas, damage: IRect) Oom!void {
        p.canvas = canvas;
        p.m = Mat.scaling(p.dpr, p.dpr);
        p.outer = .{ .r = damage.meet(canvas.bounds()) };
        p.stop = null;
        p.last_ok = false;
        p.space = .{};
        p.base = p.m;
        p.fade = 1;
        if (p.probe == null) try p.ground();
        try p.context(p.root);
        try p.bars();
    }
    /// The box that is seen at a point of the window; null: none.
    pub fn at(p: *Paint, x: f32, y: f32) Oom!?*Box {
        p.probe = .{ .x = x * p.dpr, .y = y * p.dpr };
        p.found = null;
        p.found_bar = null;
        defer p.probe = null;
        try p.run(p.canvas, .{ .x0 = -30000, .y0 = -30000, .x1 = 30000, .y1 = 30000 });
        return p.found;
    }
    /// The background of the root element, or of body, is that of the page.
    fn ground(p: *Paint) Oom!void {
        const all = p.outer.r;
        if (p.open) p.canvas.clear() else p.fillPx(all, if (p.dark) .{ 0.07, 0.07, 0.07, 1 } else .{ 1, 1, 1, 1 }, null);
        const g = p.groundBox() orelse return;
        const doc = Rect{ .x = -p.scroll[0], .y = -p.scroll[1], .w = @max(p.l.vw, p.root.sw), .h = @max(p.l.vh, p.root.sh) };
        try p.background(g, doc, doc, @splat(.{ 0, 0 }), p.outer, false);
    }
    fn groundBox(p: *Paint) ?*Box {
        var h = p.root.first;
        while (h) |x| : (h = x.next) if (x.node) |n| if (n.isEl(.html)) {
            if (x.style.background[3] > 0 or x.style.bg.len > 0) return x;
            var c = x.first;
            while (c) |y| : (c = y.next) if (y.node) |k| if (k.isEl(.body)) return y;
            return null;
        };
        return null;
    }

    const Sorted = struct { b: *Box, z: i32, whole: bool, depth: f32 = 0 };
    const Collected = js.heap.List(Sorted);
    fn isItem(b: *const Box) bool {
        const u = b.parent orelse return false;
        return u.kind == .flex or u.kind == .grid;
    }
    fn whole(b: *const Box) bool {
        if (b.kind == .text or b.kind == .br) return false;
        return b.style.stacks() or (b.style.z != null and isItem(b));
    }
    fn lifted(b: *const Box) bool {
        if (b.kind == .text or b.kind == .br) return false;
        return b.style.position != .static or whole(b);
    }
    fn collect(p: *Paint, b: *Box, list: *Collected) Oom!void {
        var c = b.first;
        while (c) |x| : (c = x.next) {
            const w = whole(x);
            if (lifted(x)) _ = try list.add(p.a, .{ .b = x, .z = if (x.style.position != .static or isItem(x)) x.style.z orelse 0 else 0, .whole = w });
            if (!w) try p.collect(x, list);
        }
    }

    /// A box with everything that belongs to it, as one thing.
    fn context(p: *Paint, b: *Box) Oom!void {
        const s = b.style;
        const keep_m = p.m;
        const keep_stop = p.stop;
        const keep_outer = p.outer;
        const keep_space = p.space;
        const keep_base = p.base;
        defer {
            p.m = keep_m;
            p.stop = keep_stop;
            p.outer = keep_outer;
            p.space = keep_space;
            p.base = keep_base;
            p.last_ok = false;
        }
        if (p.probe == null) if (s.backdrop_el) |q| if (b.node) |n| if (n.is.modal) {
            const all = p.canvas.bounds();
            if (q.backdrop.len > 0) try p.changed(all, q.backdrop, null);
            p.fillPx(all, q.background, null);
        };
        const solid = if (b.parent) |u| u.style.deep() else false;
        const base = if (solid) p.base else p.m;
        var stand = if (solid) p.space else Space{};
        if (solid or s.moves()) {
            const mine: ?*const Clip = @ptrCast(@alignCast(b.clip));
            p.outer = try p.region(mine);
            p.stop = mine;
            p.last_ok = false;
            if (b.parent) |u| stand = stand.mul(eyeOf(u));
            if (s.moves()) stand = stand.mul(spaceOf(b));
            const h = Plane.of(base).mul(stand.flat());
            const r = borderRect(b);
            const away = s.back_hidden and h.back(.{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 });
            p.space = stand;
            p.base = base;
            const m = h.plain();
            if (m) |q| p.m = q;
            if (s.deep()) return p.solidIn(b, h, away);
            if (away or @abs(h.det()) < 1e-9) return;
            if (m == null) return p.slanted(b, h, false);
        } else {
            p.space = .{};
            p.base = base;
            if (s.deep()) return p.solidIn(b, Plane.of(base), false);
        }
        return p.body(b);
    }
    /// A box whose children stand in the same space: each for itself, those
    /// far from the eye first.
    fn solidIn(p: *Paint, b: *Box, h: Plane, away: bool) Oom!void {
        var list = Collected{};
        try p.collect(b, &list);
        const r = borderRect(b);
        const mine = p.space.depth(r.x + r.w / 2, r.y + r.h / 2);
        for (list.slice()) |*x| {
            const q = borderRect(x.b);
            // (z-index decides between those that are equally far)
            var m = p.space.mul(eyeOf(b));
            if (x.b.parent == b and x.b.style.moves()) m = m.mul(spaceOf(x.b));
            x.depth = @round((m.depth(q.x + q.w / 2, q.y + q.h / 2) - mine) * 64) / 64;
        }
        std.mem.sort(Sorted, list.slice(), {}, struct {
            fn less(_: void, x: Sorted, y: Sorted) bool {
                return x.depth < y.depth or (x.depth == y.depth and x.z < y.z);
            }
        }.less);
        const l = list.slice();
        const keep = .{ p.m, p.space, p.base, p.outer, p.stop };
        var i: usize = 0;
        while (i < l.len and (l[i].depth < 0 or (l[i].depth == 0 and l[i].z < 0))) : (i += 1) if (l[i].whole and l[i].b.parent == b) {
            try p.context(l[i].b);
            p.m, p.space, p.base, p.outer, p.stop = keep;
        };
        if (!away and @abs(h.det()) >= 1e-9) {
            if (h.plain() == null) try p.slanted(b, h, true) else try p.ownOf(b);
            p.m, p.space, p.base, p.outer, p.stop = keep;
            p.last_ok = false;
        }
        while (i < l.len) : (i += 1) if (l[i].whole and l[i].b.parent == b) {
            try p.context(l[i].b);
            p.m, p.space, p.base, p.outer, p.stop = keep;
        };
    }
    /// A box without those children.
    fn ownOf(p: *Paint, b: *Box) Oom!void {
        if (!b.style.visible and b.first == null) return;
        try p.deco(b);
        try p.inside(b);
        var list = Collected{};
        try p.collect(b, &list);
        for (list.slice()) |x| if (!x.whole or x.b.parent != b) try p.one(x);
    }
    fn body(p: *Paint, b: *Box) Oom!void {
        const s = b.style;
        const alone = p.probe == null and (s.opacity < 1 or s.filter.len > 0 or s.mixes() or s.clip_path != .none or s.mask.len > 0);
        if (s.opacity <= 0 and p.probe == null) return;
        if (s.backdrop.len > 0 and p.probe == null) try p.behind(b);
        if (s.clip_path != .none and p.probe != null) {
            const inv = p.m.invert() orelse return;
            if (!inShape(b, inv.apply(p.probe.?))) return;
        }
        if (!alone) return p.stack(b);
        // Painted apart, then put on the page.
        const mine: ?*const Clip = if (s.moves()) p.stop else @ptrCast(@alignCast(b.clip));
        const reg = try p.region(mine);
        var room: f32 = 1;
        for (s.filter) |f| room += switch (f.kind) {
            .blur => f.x * 3,
            .shadow => f.shadow.blur * 1.5 + @abs(f.shadow.x) + @abs(f.shadow.y),
            else => 0,
        };
        var bounds = p.boundsOf(b);
        bounds = .{ .x0 = bounds.x0 - room, .y0 = bounds.y0 - room, .x1 = bounds.x1 + room, .y1 = bounds.y1 + room };
        const area = IRect.around(bounds.transform(p.m)).meet(reg.r);
        if (area.empty()) return;
        // (a shadow or blur also takes in what lies outside of the clip)
        const under = p.canvas;
        var mine_canvas = try p.layer(area, under);
        p.canvas = mine_canvas;
        p.outer = .{ .r = area };
        p.stop = mine;
        p.last_ok = false;
        const fade = p.fade;
        p.fade = if (s.filter.len > 0) 0 else fade * s.opacity;
        try p.stack(b);
        p.fade = fade;
        mine_canvas = p.canvas;
        p.canvas = under;
        const scale = p.m.meanScale();
        for (s.filter) |f| try p.filter(&mine_canvas, area, f, scale);
        var mask = reg.mask;
        if (s.clip_path != .none) {
            const q = try p.newMask(area);
            var r = v.Raster.init(p.text.edges);
            p.shape(b, &r);
            var w = v.MaskWriter{ .mask = q };
            r.fill(.nonzero, area, p.text.acc, &w);
            if (mask) |o| meetMask(q, o, area);
            mask = q;
        }
        if (s.mask.len > 0) {
            var c = try p.layer(area, under);
            const keep = p.canvas;
            p.canvas = c;
            const r = borderRect(b);
            for (s.mask) |*g| try p.image(b, g, r, .{ .r = area });
            c = p.canvas;
            p.canvas = keep;
            const q = try p.newMask(area);
            // (not v.alphaMask: that clears from 0, 0, and these begin at the area)
            var y = area.y0;
            while (y < area.y1) : (y += 1) {
                const from = c.px + @as(usize, @intCast(y)) * c.stride;
                const to = maskRow(q, y);
                var x: usize = @intCast(area.x0);
                while (x < area.x1) : (x += 1) to[x] = from[x * 4 + 3];
            }
            if (mask) |o| meetMask(q, o, area);
            mask = q;
        }
        if (s.tone) |t| tone.lay(&p.canvas, &mine_canvas, s.opacity, mask, t, area) else v.composite(&p.canvas, &mine_canvas, s.opacity, mask, s.blend, area);
    }
    fn stack(p: *Paint, b: *Box) Oom!void {
        var list = Collected{};
        try p.collect(b, &list);
        std.mem.sort(Sorted, list.slice(), {}, struct {
            fn less(_: void, x: Sorted, y: Sorted) bool {
                return x.z < y.z;
            }
        }.less);
        try p.deco(b);
        var i: usize = 0;
        const l = list.slice();
        while (i < l.len and l[i].z < 0) : (i += 1) try p.one(l[i]);
        try p.inside(b);
        while (i < l.len) : (i += 1) try p.one(l[i]);
    }
    fn one(p: *Paint, s: Sorted) Oom!void {
        if (s.whole) return p.context(s.b);
        try p.deco(s.b);
        try p.inside(s.b);
    }
    /// What lies in a box without the boxes that are lifted out of it.
    fn inside(p: *Paint, b: *Box) Oom!void {
        try p.blocksIn(b);
        try p.floatsIn(b);
        try p.wordsIn(b);
        if (b.style.outline_s != .none and p.probe == null) try p.outline(b);
    }
    fn atomic(b: *const Box) bool {
        return isItem(b) or b.kind == .cell;
    }
    fn blocksIn(p: *Paint, b: *Box) Oom!void {
        if (b.lined or b.kind == .replaced) return;
        var c = b.first;
        while (c) |x| : (c = x.next) {
            if (x.out != .flow or lifted(x) or x.kind == .text) continue;
            try p.deco(x);
            if (atomic(x)) try p.inside(x) else try p.blocksIn(x);
        }
    }
    fn floatsIn(p: *Paint, b: *Box) Oom!void {
        if (b.kind == .replaced) return;
        var c = b.first;
        while (c) |x| : (c = x.next) {
            if (lifted(x) or x.kind == .text) continue;
            if (x.out == .float) {
                try p.deco(x);
                try p.inside(x);
            } else if (!atomic(x) and !(b.lined and x.kind != .inline_)) try p.floatsIn(x);
        }
    }
    fn wordsIn(p: *Paint, b: *Box) Oom!void {
        if (b.marker) |x| if (b.style.visible) try p.lineBox(x);
        if (b.kind == .replaced) return p.content(b);
        if (b.kind == .field) {
            try p.field(b);
            if (b.first) |x| try p.lineBox(x);
            return;
        }
        if (b.lined) return p.lineBox(b);
        var c = b.first;
        while (c) |x| : (c = x.next) {
            if (x.out != .flow or lifted(x) or atomic(x) or x.kind == .text) continue;
            try p.wordsIn(x);
            if (x.style.outline_s != .none and p.probe == null) try p.outline(x);
        }
    }

    // ── Clips ───────────────────────────────────────────────────────────────

    fn clipFor(p: *Paint, b: *const Box) Oom!Region {
        return p.region(@ptrCast(@alignCast(b.clip)));
    }
    fn region(p: *Paint, c: ?*const Clip) Oom!Region {
        if (p.last_ok and p.last_clip == c) return p.last_region;
        const r = try p.regionNew(c);
        p.last_ok = true;
        p.last_clip = c;
        p.last_region = r;
        return r;
    }
    fn regionNew(p: *Paint, c0: ?*const Clip) Oom!Region {
        const c = c0 orelse return p.outer;
        if (c0 == p.stop) return p.outer;
        // (a clip further out than the box that was moved is no longer asked)
        var out = try p.regionNew(c.up);
        if (out.r.empty()) return out;
        var r = v.Rect.xywh(c.r.x, c.r.y, c.r.w, c.r.h);
        if (!c.x) {
            r.x0 = -1e5;
            r.x1 = 1e5;
        }
        if (!c.y) {
            r.y0 = -1e5;
            r.y1 = 1e5;
        }
        const straight = p.m.b == 0 and p.m.c == 0;
        if (straight and !c.round) {
            const t = r.transform(p.m);
            out.r = out.r.meet(.{ .x0 = round(t.x0), .y0 = round(t.y0), .x1 = round(t.x1), .y1 = round(t.y1) });
            return out;
        }
        out.r = out.r.meet(IRect.around(r.transform(p.m)));
        if (out.r.empty()) return out;
        if (p.probe != null) {
            const q = (p.m.invert() orelse return out).apply(p.probe.?);
            if (q.x < r.x0 or q.x > r.x1 or q.y < r.y0 or q.y > r.y1) out.r = .{};
            return out;
        }
        const mask = try p.newMask(out.r);
        var ras = v.Raster.init(p.text.edges);
        p.roundRect(&ras, c.r, c.rad, false);
        var w = v.MaskWriter{ .mask = mask };
        ras.fill(.nonzero, out.r, p.text.acc, &w);
        if (out.mask) |o| meetMask(mask, o, out.r);
        out.mask = mask;
        return out;
    }
    /// A mask for an area; it is addressed with the pixels of the page.
    pub fn newMask(p: *Paint, area: IRect) Oom!*v.Mask {
        const w: usize = @intCast(area.x1 - area.x0);
        const h: usize = @intCast(area.y1 - area.y0);
        const px = try p.a.alloc(u8, w * h);
        @memset(px, 0);
        const m = &(try p.a.alloc(v.Mask, 1))[0];
        const off = @as(usize, @intCast(area.y0)) * w + @as(usize, @intCast(area.x0));
        m.* = .{ .px = @ptrFromInt(@intFromPtr(px.ptr) -% off), .w = @intCast(area.x1), .h = @intCast(area.y1), .stride = w };
        return m;
    }
    pub fn meetMask(m: *v.Mask, o: *const v.Mask, area: IRect) void {
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            const a = maskRow(m, y);
            const b = maskRow(o, y);
            for (@intCast(area.x0)..@intCast(area.x1)) |x| a[x] = mul8(a[x], b[x]);
        }
    }
    pub fn maskRow(m: *const v.Mask, y: i32) [*]u8 {
        return @ptrFromInt(@intFromPtr(m.px) +% @as(usize, @intCast(y)) *% m.stride);
    }
    pub fn layer(p: *Paint, area: IRect, like: v.Canvas) Oom!v.Canvas {
        const w: usize = @intCast(area.x1 - area.x0);
        const h: usize = @intCast(area.y1 - area.y0);
        const px = try p.a.alloc(u32, w * h);
        @memset(px, 0);
        const off = (@as(usize, @intCast(area.y0)) * w + @as(usize, @intCast(area.x0))) * 4;
        return .{ .px = @ptrFromInt(@intFromPtr(px.ptr) -% off), .w = @min(like.w, @as(u32, @intCast(area.x1))), .h = @min(like.h, @as(u32, @intCast(area.y1))), .stride = w * 4 };
    }

    // ── Moving ──────────────────────────────────────────────────────────────

    pub fn transformOf(b: *Box) Mat {
        const q = spaceOf(b).flat();
        const r = borderRect(b);
        return q.plain() orelse q.near(.{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 });
    }
    /// All that turns and moves a box.
    pub fn spaceOf(b: *Box) Space {
        const s = b.style;
        const r = borderRect(b);
        var m = Space{};
        if (s.translate) |t| m = Space.translate(t[0].or0(r.w), t[1].or0(r.h), 0);
        if (s.rotate != 0) m = m.mul(Space.rotate(0, 0, 1, s.rotate));
        if (s.scale[0] != 1 or s.scale[1] != 1) m = m.mul(Space.scaling(s.scale[0], s.scale[1], 1));
        for (s.transform) |t| m = m.mul(switch (t) {
            .translate => |x| Space.translate(x[0].or0(r.w), x[1].or0(r.h), x[2].or0(0)),
            .scale => |x| Space.scaling(x[0], x[1], x[2]),
            .rotate => |x| Space.rotate(x[0], x[1], x[2], x[3]),
            .skew => |x| Space.of(Mat.skewX(x[0]).mul(Mat.skewY(x[1]))),
            .matrix => |x| Space{ .m = x },
            .eye => |d| Space.eye(d),
        });
        return m.about(r.x + s.origin[0].or0(r.w), r.y + s.origin[1].or0(r.h), s.origin_z);
    }
    /// The eye that looks at what is inside of a box.
    fn eyeOf(b: *Box) Space {
        const s = b.style;
        if (s.perspective <= 0) return .{};
        const r = borderRect(b);
        return Space.eye(s.perspective).about(r.x + s.eye_at[0].or0(r.w), r.y + s.eye_at[1].or0(r.h), 0);
    }
    const Stand = struct { base: Plane = .{}, space: Space = .{}, any: bool = false };
    /// How a box stands to the page; null: no transforms around it.
    pub fn standing(b: *Box) ?Plane {
        const s = standIn(b);
        return if (s.any) s.base.mul(s.space.flat()) else null;
    }
    fn standIn(b: *Box) Stand {
        const u = b.parent orelse return .{};
        var s = standIn(u);
        const solid = u.style.deep();
        if (b.kind == .text or b.kind == .br or (!solid and !b.style.moves())) return s;
        if (!solid) s = .{ .base = s.base.mul(s.space.flat()) };
        s.any = true;
        s.space = s.space.mul(eyeOf(u));
        if (b.style.moves()) s.space = s.space.mul(spaceOf(b));
        return s;
    }

    /// A box that is seen at an angle: painted flat, then put where it is.
    fn slanted(p: *Paint, b: *Box, h: Plane, own: bool) Oom!void {
        const r = p.boundsOf(b);
        if (p.probe) |at_| {
            const q = (h.invert() orelse return).apply(at_) orelse return;
            if (h.apply(q) == null) return;
            p.m = h.near(q);
            return if (own) p.ownOf(b) else p.body(b);
        }
        const reg = p.outer;
        const area = if (h.around(r)) |x| IRect.around(x).meet(reg.r) else reg.r;
        if (area.empty()) return;
        // As large as it is seen at its largest, within bounds
        var k: f32 = 0.1;
        for ([_]v.Pt{ .{ .x = r.x0, .y = r.y0 }, .{ .x = r.x1, .y = r.y0 }, .{ .x = r.x1, .y = r.y1 }, .{ .x = r.x0, .y = r.y1 }, .{ .x = (r.x0 + r.x1) / 2, .y = (r.y0 + r.y1) / 2 } }) |c| if (h.apply(c) != null) {
            k = @max(k, h.near(c).maxScale());
        };
        k = @min(@min(k, 2 * p.dpr + 1), @sqrt(8e6 / @max(1, r.w() * r.h())));
        const all = IRect{ .x1 = @intFromFloat(@ceil(r.w() * k) + 2), .y1 = @intFromFloat(@ceil(r.h() * k) + 2) };
        const keep = .{ p.canvas, p.outer, p.stop, p.m, p.space, p.base };
        const w: usize = @intCast(all.x1);
        const px = try p.a.alloc(u32, w * @as(usize, @intCast(all.y1)));
        @memset(px, 0);
        const c = v.Canvas{ .px = @ptrCast(px.ptr), .w = @intCast(all.x1), .h = @intCast(all.y1), .stride = w * 4 };
        p.canvas = c;
        p.outer = .{ .r = all };
        p.stop = @ptrCast(@alignCast(b.clip));
        p.last_ok = false;
        p.m = Mat.translate(1, 1).mul(Mat.scaling(k, k)).mul(Mat.translate(-r.x0, -r.y0));
        const local = p.m;
        p.space = .{};
        p.base = p.m;
        const tape = p.tape;
        p.tape = null;
        try if (own) p.ownOf(b) else p.body(b);
        p.tape = tape;
        p.canvas, p.outer, p.stop, p.m, p.space, p.base = keep;
        p.last_ok = false;
        const inv = h.mul(Plane.of(local.invert() orelse return)).invert() orelse return;
        // (w of a point there, to leave out what is behind the eye)
        const back = h.mul(Plane.of(local.invert().?));
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            const to = p.canvas.px + @as(usize, @intCast(y)) * p.canvas.stride;
            const cover = if (reg.mask) |m| maskRow(m, y) else null;
            var x = area.x0;
            while (x < area.x1) : (x += 1) {
                const cov = if (cover) |q| q[@intCast(x)] else 255;
                if (cov == 0) continue;
                const fx = @as(f32, @floatFromInt(x)) + 0.5;
                const fy = @as(f32, @floatFromInt(y)) + 0.5;
                const m = &inv.m;
                const d = m[6] * fx + m[7] * fy + m[8];
                if (@abs(d) < 1e-9) continue;
                const q = v.Pt{ .x = (m[0] * fx + m[1] * fy + m[2]) / d, .y = (m[3] * fx + m[4] * fy + m[5]) / d };
                if (!(q.x > 0 and q.y > 0 and q.x < @as(f32, @floatFromInt(all.x1)) and q.y < @as(f32, @floatFromInt(all.y1)))) continue;
                if (back.m[6] * q.x + back.m[7] * q.y + back.m[8] < 1e-4) continue;
                over(to + @as(usize, @intCast(x)) * 4, between4(&c, q.x - 0.5, q.y - 0.5), cov);
            }
        }
    }
    /// The pixel at a place between pixels.
    fn between4(c: *const v.Canvas, x: f32, y: f32) [4]u8 {
        const V = @Vector(4, f32);
        const x0 = @floor(x);
        const y0 = @floor(y);
        const u = x - x0;
        const t = y - y0;
        var s: V = @splat(0);
        for ([_]f32{ 0, 1 }) |j| for ([_]f32{ 0, 1 }) |i| {
            const a = x0 + i;
            const b = y0 + j;
            if (a < 0 or b < 0 or a >= @as(f32, @floatFromInt(c.w)) or b >= @as(f32, @floatFromInt(c.h))) continue;
            const at_: @Vector(4, u8) = (c.px + @as(usize, @intFromFloat(b)) * c.stride + @as(usize, @intFromFloat(a)) * 4)[0..4].*;
            s += @as(V, @floatFromInt(at_)) * @as(V, @splat((if (i == 0) 1 - u else u) * (if (j == 0) 1 - t else t)));
        };
        return @as(@Vector(4, u8), @intFromFloat(s + @as(V, @splat(0.5))));
    }
    fn boundsOf(p: *Paint, b: *Box) v.Rect {
        var r = v.Rect.none;
        if (b.kind == .text or b.kind == .br) return r;
        const s = b.style;
        if (b.kind == .inline_) {
            if (b.up) |u| if (u.para) |q| for (q.pieces) |z| if (z.box == b) {
                r = r.join(v.Rect.xywh(u.ax + z.x + b.ax, u.ay + z.y + b.ay, z.w, z.h));
            };
        } else r = v.Rect.xywh(b.ax, b.ay, b.w, b.h);
        var room: f32 = 2;
        for (s.shadows) |q| if (!q.inside) {
            room = @max(room, q.blur * 1.6 + @abs(q.spread) + @max(@abs(q.x), @abs(q.y)));
        };
        for (s.text_shadows) |q| room = @max(room, q.blur * 1.6 + @max(@abs(q.x), @abs(q.y)));
        if (s.outline_s != .none) room = @max(room, s.outline_w + @max(0, s.outline_offset));
        r = .{ .x0 = r.x0 - room, .y0 = r.y0 - room, .x1 = r.x1 + room, .y1 = r.y1 + room };
        if (b.para) |q| for (q.lines) |n| {
            // (letters may reach out of their line)
            r = r.join(v.Rect.xywh(b.ax + n.x - s.size * 0.3, b.ay + n.y - s.size * 0.3, n.w + s.size * 0.6, n.h + s.size * 0.6));
        };
        if (s.clips() and s.overflow_x != .visible and s.overflow_y != .visible) return r;
        if (b.marker) |x| r = r.join(p.boundsOf(x));
        var c = b.first;
        while (c) |x| : (c = x.next) {
            var q = p.boundsOf(x);
            if (q.isVoid()) continue;
            if (x.kind != .text and x.style.moves()) q = eyeOf(b).mul(spaceOf(x)).flat().around(q) orelse v.Rect.xywh(-1e5, -1e5, 2e5, 2e5);
            r = r.join(q);
        }
        return r;
    }

    // ── Decoration of a box ─────────────────────────────────────────────────

    pub fn borderRect(b: *const Box) Rect {
        if (b.kind == .inline_) if (b.up) |u| if (u.para) |q| for (q.pieces) |z| if (z.box == b) return .{ .x = u.ax + z.x + b.ax, .y = u.ay + z.y + b.ay, .w = z.w, .h = z.h };
        if (b.kind == .table) return .{ .x = b.ax, .y = b.ay + b.grid_y, .w = b.w, .h = b.grid_h };
        return .{ .x = b.ax, .y = b.ay, .w = b.w, .h = b.h };
    }
    fn touch(p: *Paint, b: *Box, r: Rect, rad: [4][2]f32) Oom!void {
        if (b.style.no_pointer or !b.style.visible) return;
        const reg = try p.clipFor(b);
        const d = p.probe.?;
        if (d.x < @as(f32, @floatFromInt(reg.r.x0)) or d.x >= @as(f32, @floatFromInt(reg.r.x1)) or d.y < @as(f32, @floatFromInt(reg.r.y0)) or d.y >= @as(f32, @floatFromInt(reg.r.y1))) return;
        const q = (p.m.invert() orelse return).apply(d);
        if (q.x < r.x or q.x >= r.x + r.w or q.y < r.y or q.y >= r.y + r.h) return;
        // Outside of a round corner
        for (rad, 0..) |c, i| if (c[0] > 1 and c[1] > 1) {
            const right = i == 1 or i == 2;
            const low = i >= 2;
            const cx = if (right) r.x + r.w - c[0] else r.x + c[0];
            const cy = if (low) r.y + r.h - c[1] else r.y + c[1];
            if ((if (right) q.x > cx else q.x < cx) and (if (low) q.y > cy else q.y < cy)) {
                const dx = (q.x - cx) / c[0];
                const dy = (q.y - cy) / c[1];
                if (dx * dx + dy * dy > 1) return;
            }
        };
        p.found = b;
    }
    fn deco(p: *Paint, b: *Box) Oom!void {
        if (b == p.root or b.kind == .text or b.kind == .br or b.kind == .inline_) return;
        const s = b.style;
        const r = borderRect(b);
        const rad = radii(b, r.w, r.h);
        if (p.probe != null) return p.touch(b, r, rad);
        if (!s.visible or b.anon) return;
        const reg = try p.clipFor(b);
        if (reg.r.empty()) return;
        if (native(b)) |f| return p.nativeBox(b, r, f, reg);
        if (b.kind == .field and s.appearance) if (b.node) |n| switch (if (n.isEl(.input)) forms.typeOf(n) else .text) {
            .checkbox, .radio => return,
            else => {},
        };
        if (s.collapse and b.kind == .cell and b.first == null and false) return;
        var q = r;
        if (b.legend) |x| {
            // The border runs through the middle of the title.
            const d = @max(0, (x.h - b.b[0]) / 2);
            q.y += d;
            q.h -= d;
        }
        try p.shadows(b, q, rad, reg, false);
        if (!(b.node != null and b == p.groundBox())) try p.background(b, q, q, rad, reg, true);
        try p.shadows(b, q, rad, reg, true);
        try p.borders(b, q, rad, reg, b.legend);
        if (b.kind == .block and b.style.column_rule_s != .none and b.style.column_rule_w > 0 and (b.style.columns > 0 or b.style.column_w.kind == .px)) try p.rules(b, reg);
    }
    /// The lines between columns, broken by what lies across them.
    fn rules(p: *Paint, b: *Box, reg: Region) Oom!void {
        const s = b.style;
        const n, const w, const gap = layout.Layout.across(s, b.w - b.edges(0));
        const color = s.column_rule_c orelse s.color;
        const end = b.ay + b.h - b.b[2] - b.p[2];
        var y = b.ay + b.head();
        var x = b.first;
        while (true) {
            while (x) |q| : (x = q.next) if (q.style.spans and q.out == .flow) break;
            const to = if (x) |q| q.ay else end;
            var i: f32 = 1;
            while (to > y and i < n) : (i += 1) {
                const at_ = b.ax + b.left() + i * (w + gap) - gap / 2 - s.column_rule_w / 2;
                try p.frame(.{ .x = at_, .y = y, .w = s.column_rule_w, .h = to - y }, @splat(.{ 0, 0 }), .{ 0, 0, 0, s.column_rule_w }, @splat(s.column_rule_s), @splat(color), reg);
            }
            const q = x orelse return;
            y = q.ay + q.h;
            x = q.next;
        }
    }
    fn background(p: *Paint, b: *Box, r: Rect, area: Rect, rad: [4][2]f32, reg: Region, words_: bool) Oom!void {
        const s = b.style;
        const last: ?*const st.Bg = if (s.bg.len > 0) &s.bg[s.bg.len - 1] else null;
        // The words_ themselves as a window onto the background
        var mask: ?Region = null;
        if (words_) for (s.bg) |g| if (g.clip == .text) {
            const m = try p.newMask(reg.r);
            try p.wordsMask(b, m, reg.r);
            if (reg.mask) |o| meetMask(m, o, reg.r);
            mask = .{ .r = reg.r, .mask = m };
            break;
        };
        if (s.background[3] > 0) {
            const clip = if (last) |g| g.clip else .border;
            if (clip == .text) {
                if (mask) |m| p.fillRect(area, s.background, m);
            } else {
                const e = clipEdge(b, clip);
                p.fillRound(shrink(area, e), inset(rad, e), s.background, reg);
            }
        }
        var i = s.bg.len;
        while (i > 0) {
            i -= 1;
            const g = &s.bg[i];
            if (g.image == .none) continue;
            if (g.clip == .text) {
                try p.image(b, g, r, mask orelse continue);
                continue;
            }
            const e = clipEdge(b, g.clip);
            var hard = false;
            for (rad) |c| hard = hard or c[0] > 0.5;
            const c = shrink(area, e);
            if (!hard and p.m.b == 0 and p.m.c == 0) {
                const t = v.Rect.xywh(c.x, c.y, c.w, c.h).transform(p.m);
                const q = Region{ .r = reg.r.meet(.{ .x0 = round(t.x0), .y0 = round(t.y0), .x1 = round(t.x1), .y1 = round(t.y1) }), .mask = reg.mask };
                if (!q.r.empty()) try p.image(b, g, r, q);
                continue;
            }
            const box = reg.r.meet(IRect.around(v.Rect.xywh(c.x, c.y, c.w, c.h).transform(p.m)));
            if (box.empty()) continue;
            const m = try p.newMask(box);
            var ras = v.Raster.init(p.text.edges);
            p.roundRect(&ras, c, inset(rad, e), false);
            var w = v.MaskWriter{ .mask = m };
            ras.fill(.nonzero, box, p.text.acc, &w);
            if (reg.mask) |o| meetMask(m, o, box);
            try p.image(b, g, r, .{ .r = box, .mask = m });
        }
    }
    fn clipEdge(b: *const Box, c: st.Box) [4]f32 {
        return switch (c) {
            .border, .text => @splat(0),
            .padding => b.b,
            .content => .{ b.b[0] + b.p[0], b.b[1] + b.p[1], b.b[2] + b.p[2], b.b[3] + b.p[3] },
        };
    }

    /// One layer of a background inside a region.
    fn image(p: *Paint, b: *const Box, g: *const st.Bg, border: Rect, reg: Region) Oom!void {
        const e = clipEdge(b, g.origin);
        var o = shrink(border, e);
        if (g.fixed) o = .{ .w = p.l.vw, .h = p.l.vh };
        var w = o.w;
        var h = o.h;
        var pic: ?*Media = null;
        var ratio: f32 = 0;
        switch (g.image) {
            .none => return,
            .gradient => {},
            .url => |u| {
                pic = (p.picture orelse return)(p.ctx, u) orelse return;
                if (pic.?.state != .ready or pic.?.nat_h <= 0) return;
                w = pic.?.nat_w;
                h = pic.?.nat_h;
                ratio = w / h;
            },
        }
        switch (g.fit) {
            .given => {
                const sw = g.size[0].get(o.w);
                const sh = g.size[1].get(o.h);
                if (sw) |x| w = x;
                if (sh) |x| h = x;
                if (ratio > 0) {
                    if (sw != null and sh == null) h = w / ratio;
                    if (sh != null and sw == null) w = h * ratio;
                }
            },
            .cover, .contain => if (ratio > 0) {
                const k = if (g.fit == .cover) @max(o.w / w, o.h / h) else @min(o.w / w, o.h / h);
                w *= k;
                h *= k;
            },
        }
        if (!(w > 0.01 and h > 0.01)) return;
        var at_ = [2]f32{ g.pos[0].px + (o.w - w) * g.pos[0].pct / 100, g.pos[1].px + (o.h - h) * g.pos[1].pct / 100 };
        if (g.pos[0].calc != null) at_[0] = g.pos[0].or0(o.w - w);
        if (g.pos[1].calc != null) at_[1] = g.pos[1].or0(o.h - h);
        var step = [2]f32{ w, h };
        for (0..2) |i| {
            const size = if (i == 0) w else h;
            const all = if (i == 0) o.w else o.h;
            switch (g.repeat[i]) {
                .space => {
                    const n = @floor(all / size + 0.001);
                    if (n >= 2) {
                        step[i] = size + (all - n * size) / (n - 1);
                        at_[i] = 0;
                    } else step[i] = 1e6;
                },
                .round => {
                    const n = @max(1, @round(all / size));
                    if (i == 0) w = all / n else h = all / n;
                    step[i] = all / n;
                    at_[i] = 0;
                },
                .no => step[i] = 1e6,
                .repeat => {},
            }
        }
        const x0 = o.x + at_[0];
        const y0 = o.y + at_[1];
        // The part that is to be covered, in the page
        const inv = p.m.invert() orelse return;
        const seen = (v.Rect{ .x0 = @floatFromInt(reg.r.x0), .y0 = @floatFromInt(reg.r.y0), .x1 = @floatFromInt(reg.r.x1), .y1 = @floatFromInt(reg.r.y1) }).transform(inv);
        const in0 = if (step[0] > 9e5) 0 else @floor((seen.x0 - x0) / step[0]);
        const j0 = if (step[1] > 9e5) 0 else @floor((seen.y0 - y0) / step[1]);
        const nx = if (step[0] > 9e5) 1 else @ceil((seen.x1 - x0) / step[0]) - in0;
        const ny = if (step[1] > 9e5) 1 else @ceil((seen.y1 - y0) / step[1]) - j0;
        if (nx <= 0 or ny <= 0) return;
        if (nx * ny > 6 and p.m.b == 0 and p.m.c == 0 and p.probe == null) {
            // Many: one is painted, the others are copies.
            const dw = @max(1, @round(w * p.m.a));
            const dh = @max(1, @round(h * p.m.d));
            const sx = if (step[0] > 9e5) 1e6 else step[0] * p.m.a;
            const sy = if (step[1] > 9e5) 1e6 else step[1] * p.m.d;
            if (dw > 0 and dh > 0 and dw * dh < 4e6 and p.m.a > 0 and p.m.d > 0) {
                const area = IRect{ .x1 = @intFromFloat(dw), .y1 = @intFromFloat(dh) };
                const keep = p.canvas;
                const keep_m = p.m;
                p.canvas = try p.layer(area, .{ .px = keep.px, .w = 1 << 20, .h = 1 << 20, .stride = 0 });
                p.m = Mat.scaling(dw / w, dh / h);
                try p.tile(b, g, pic, .{ .w = w, .h = h }, .{ .r = area });
                const t = p.canvas;
                p.canvas = keep;
                p.m = keep_m;
                const org = p.m.apply(.{ .x = x0, .y = y0 });
                var y = reg.r.y0;
                while (y < reg.r.y1) : (y += 1) {
                    const fy = @as(f32, @floatFromInt(y)) + 0.5 - org.y;
                    const jy = @floor(fy / sy);
                    if (sy > 9e5 and jy != 0) continue;
                    const ty: usize = @intFromFloat(@max(0, @floor(fy - jy * sy)));
                    if (ty >= t.h) continue;
                    const row = p.canvas.px + @as(usize, @intCast(y)) * p.canvas.stride;
                    const mrow: ?[*]u8 = if (reg.mask) |m| maskRow(m, y) else null;
                    for (@intCast(reg.r.x0)..@intCast(reg.r.x1)) |x| {
                        const fx = @as(f32, @floatFromInt(x)) + 0.5 - org.x;
                        const jx = @floor(fx / sx);
                        if (sx > 9e5 and jx != 0) continue;
                        const tx: usize = @intFromFloat(@max(0, @floor(fx - jx * sx)));
                        if (tx >= t.w) continue;
                        over(row + x * 4, (t.px + ty * t.stride + tx * 4)[0..4].*, if (mrow) |q| q[x] else 255);
                    }
                }
                return;
            }
        }
        if (nx * ny > 20000) return;
        var j: f32 = 0;
        while (j < ny) : (j += 1) {
            var i: f32 = 0;
            while (i < nx) : (i += 1) {
                const r = Rect{ .x = x0 + (in0 + i) * step[0], .y = y0 + (j0 + j) * step[1], .w = w, .h = h };
                try p.tile(b, g, pic, r, reg);
            }
        }
    }
    fn tile(p: *Paint, b: *const Box, g: *const st.Bg, pic: ?*Media, r: Rect, reg: Region) Oom!void {
        if (pic) |m| return p.drawMedia(m, r, .{ .w = @floatFromInt(m.w), .h = @floatFromInt(m.h) }, reg, 1, b.style.pixelated);
        try p.gradient(g.image.gradient, r, reg);
    }
    pub fn gradient(p: *Paint, g: *const st.Gradient, r: Rect, reg: Region) Oom!void {
        var q = &(try p.a.alloc(v.Gradient, 1))[0];
        q.* = .{};
        const at_ = v.Pt{ .x = r.x + g.at[0].or0(r.w), .y = r.y + g.at[1].or0(r.h) };
        var len: f32 = 0;
        var a: v.Pt = undefined;
        var z: v.Pt = undefined;
        var squash = Mat{};
        switch (g.kind) {
            .linear => {
                var ang = g.angle * std.math.pi / 180;
                if (g.corner) |c| {
                    // The line at right angles to the other diagonal
                    ang = std.math.atan2(@as(f32, @floatFromInt(c[0])) * r.h, -@as(f32, @floatFromInt(c[1])) * r.w);
                }
                const dx = @sin(ang);
                const dy = -@cos(ang);
                len = @abs(r.w * dx) + @abs(r.h * dy);
                const c = v.Pt{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
                a = .{ .x = c.x - dx * len / 2, .y = c.y - dy * len / 2 };
                z = .{ .x = c.x + dx * len / 2, .y = c.y + dy * len / 2 };
            },
            .radial => {
                const l = @abs(at_.x - r.x);
                const rt = @abs(r.x + r.w - at_.x);
                const t = @abs(at_.y - r.y);
                const bt = @abs(r.y + r.h - at_.y);
                var rx: f32 = undefined;
                var ry: f32 = undefined;
                switch (g.extent) {
                    .given => {
                        rx = g.size[0].or0(r.w);
                        ry = if (g.circle) rx else g.size[1].or0(r.h);
                    },
                    .closest_side, .closest_corner => {
                        rx = @min(l, rt);
                        ry = @min(t, bt);
                    },
                    else => {
                        rx = @max(l, rt);
                        ry = @max(t, bt);
                    },
                }
                if (g.extent == .farthest_corner or g.extent == .closest_corner) {
                    if (g.circle) {
                        rx = @sqrt(rx * rx + ry * ry);
                        ry = rx;
                    } else {
                        rx *= std.math.sqrt2;
                        ry *= std.math.sqrt2;
                    }
                } else if (g.circle and g.extent != .given) {
                    rx = if (g.extent == .closest_side) @min(rx, ry) else @max(rx, ry);
                    ry = rx;
                }
                len = @max(rx, 0.001);
                squash = Mat.translate(at_.x, at_.y).mul(Mat.scaling(1, @max(ry, 0.001) / len));
            },
            .conic => len = 360,
        }
        // Where the stops are
        var pos: [64]f32 = undefined;
        const n = @min(g.stops.len, pos.len);
        if (n == 0) return;
        const stops = g.stops[0..n];
        for (stops, pos[0..n]) |x, *o| o.* = if (x.at) |l| (if (l.kind == .number) l.px * 360 else l.or0(len)) / @max(len, 0.001) else -1e9;
        if (stops[0].at == null) pos[0] = 0;
        if (stops[n - 1].at == null) pos[n - 1] = 1;
        var i: usize = 0;
        while (i < n) {
            if (pos[i] > -1e8) {
                if (i > 0) pos[i] = @max(pos[i], pos[i - 1]);
                i += 1;
                continue;
            }
            var e = i;
            while (e < n and pos[e] < -1e8) e += 1;
            const p0 = pos[i - 1];
            const p1 = @max(p0, pos[@min(e, n - 1)]);
            for (i..e) |k| pos[k] = p0 + (p1 - p0) * @as(f32, @floatFromInt(k - i + 1)) / @as(f32, @floatFromInt(e - i + 1));
            i = e;
        }
        const t0: f32 = if (g.repeating) pos[0] else 0;
        const t1: f32 = if (g.repeating) @max(pos[n - 1], pos[0] + 0.0001) else 1;
        ramp(q, stops, pos[0..n], t0, t1);
        var ok = true;
        switch (g.kind) {
            .linear => {
                const d = z.sub(a);
                ok = q.linear(a.add(d.scale(t0)), a.add(d.scale(t1)), p.m);
            },
            .radial => {
                ok = q.radial(.{}, len * t1, .{}, if (g.repeating) len * t0 else 0, p.m.mul(squash));
                if (g.repeating) q.spread = .repeat;
            },
            .conic => {
                const inv = p.m.invert() orelse return;
                var y = reg.r.y0;
                const start = g.angle / 360;
                while (y < reg.r.y1) : (y += 1) {
                    const row = p.canvas.px + @as(usize, @intCast(y)) * p.canvas.stride;
                    const mrow: ?[*]u8 = if (reg.mask) |m| maskRow(m, y) else null;
                    for (@intCast(reg.r.x0)..@intCast(reg.r.x1)) |x| {
                        const c = inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
                        if (c.x < r.x or c.x > r.x + r.w or c.y < r.y or c.y > r.y + r.h) continue;
                        const cov: u8 = if (mrow) |k| k[x] else 255;
                        if (cov == 0) continue;
                        var t = std.math.atan2(c.x - at_.x, -(c.y - at_.y)) / (2 * std.math.pi) - start;
                        t -= @floor(t);
                        t = (t - t0) / (t1 - t0);
                        t = if (g.repeating) t - @floor(t) else std.math.clamp(t, 0, 1);
                        over(row + x * 4, bytes(q.lut[@intFromFloat(t * 255 + 0.5)]), cov);
                    }
                }
                return;
            },
        }
        if (g.repeating) q.spread = .repeat;
        if (!ok) {
            p.fillRect(r, stops[n - 1].color, reg);
            return;
        }
        var ras = v.Raster.init(p.text.edges);
        var poly = v.Poly.init(p.points, p.contours);
        poly.rect(r.x, r.y, r.w, r.h);
        // (no soft edge where the box ends between two pixels: the box's own edge is rounded too)
        ras.addPoly(&poly, p.m);
        if (p.m.b == 0 and p.m.c == 0) {
            ras.reset();
            const t = v.Rect.xywh(r.x, r.y, r.w, r.h).transform(p.m);
            poly.reset();
            poly.rect(@round(t.x0), @round(t.y0), @max(1, @round(t.x1) - @round(t.x0)), @max(1, @round(t.y1) - @round(t.y0)));
            ras.addPoly(&poly, .{});
        }
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .gradient = q }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    fn ramp(q: *v.Gradient, stops: []const st.Stop, pos: []const f32, t0: f32, t1: f32) void {
        var k: usize = 0;
        for (&q.lut, 0..) |*o, i| {
            const t = t0 + (t1 - t0) * @as(f32, @floatFromInt(i)) / 255;
            while (k + 1 < stops.len and pos[k + 1] <= t) k += 1;
            if (t < pos[0]) {
                o.* = pre(stops[0].color);
                continue;
            }
            if (k + 1 >= stops.len) {
                o.* = pre(stops[stops.len - 1].color);
                continue;
            }
            const u = if (pos[k + 1] > pos[k]) (t - pos[k]) / (pos[k + 1] - pos[k]) else 1;
            const x = pre(stops[k].color);
            const y = pre(stops[k + 1].color);
            o.* = x + (y - x) * @as(v.Color, @splat(u));
        }
    }

    fn shadows(p: *Paint, b: *Box, r: Rect, rad: [4][2]f32, reg: Region, inner: bool) Oom!void {
        const s = b.style;
        var i = s.shadows.len;
        while (i > 0) {
            i -= 1;
            const q = s.shadows[i];
            if (q.inside != inner or q.color[3] <= 0) continue;
            if (!inner) {
                const o = Rect{ .x = r.x + q.x - q.spread, .y = r.y + q.y - q.spread, .w = r.w + 2 * q.spread, .h = r.h + 2 * q.spread };
                if (o.w <= 0 or o.h <= 0) continue;
                var c = rad;
                for (&c) |*x| for (x) |*y| {
                    if (y.* > 0) y.* = @max(0, y.* + q.spread);
                };
                const area = reg.r.meet(IRect.around(grow(o, q.blur * 1.5 + 1).transform(p.m)));
                if (area.empty()) continue;
                const m = try p.newMask(area);
                try p.softRect(m, area, o, c, q.blur * p.m.meanScale() / 2);
                // Not under the box itself
                try p.cutOut(m, area, r, rad);
                if (reg.mask) |x| meetMask(m, x, area);
                p.fillPx(area, q.color, m);
            } else {
                const pad = shrink(r, b.b);
                const area = reg.r.meet(IRect.around(v.Rect.xywh(pad.x, pad.y, pad.w, pad.h).transform(p.m)));
                if (area.empty()) continue;
                const o = Rect{ .x = pad.x + q.x + q.spread, .y = pad.y + q.y + q.spread, .w = @max(0, pad.w - 2 * q.spread), .h = @max(0, pad.h - 2 * q.spread) };
                const m = try p.newMask(area);
                const c = inset(rad, b.b);
                try p.softRect(m, area, o, c, q.blur * p.m.meanScale() / 2);
                var y = area.y0;
                while (y < area.y1) : (y += 1) for (maskRow(m, y)[@intCast(area.x0)..@intCast(area.x1)]) |*x| {
                    x.* = 255 - x.*;
                };
                const k = try p.newMask(area);
                var ras = v.Raster.init(p.text.edges);
                p.roundRect(&ras, pad, c, false);
                var w = v.MaskWriter{ .mask = k };
                ras.fill(.nonzero, area, p.text.acc, &w);
                meetMask(m, k, area);
                if (reg.mask) |x| meetMask(m, x, area);
                p.fillPx(area, q.color, m);
            }
        }
    }
    /// A rectangle with soft edges. Its middle is the same everywhere, so
    /// only a small one is blurred and stretched.
    fn softRect(p: *Paint, m: *v.Mask, area: IRect, r: Rect, rad: [4][2]f32, sigma: f32) Oom!void {
        if (sigma < 0.3 or p.m.b != 0 or p.m.c != 0) {
            var ras = v.Raster.init(p.text.edges);
            p.roundRect(&ras, r, rad, false);
            var w = v.MaskWriter{ .mask = m };
            ras.fill(.nonzero, area, p.text.acc, &w);
            if (sigma >= 0.3) try p.blurMask(m, area, sigma);
            return;
        }
        const t = v.Rect.xywh(r.x, r.y, r.w, r.h).transform(p.m);
        var big: f32 = 0;
        for (rad) |c| big = @max(big, @max(c[0] * p.m.a, c[1] * p.m.d));
        const ext = @ceil(sigma * 3) + 1;
        const side = @ceil(big + ext) + 1;
        const w = @min(t.w(), side * 2 + 1);
        const h = @min(t.h(), side * 2 + 1);
        const wide: f32 = @floatFromInt(area.x1 - area.x0);
        const high: f32 = @floatFromInt(area.y1 - area.y0);
        if ((w + 2 * ext) * (h + 2 * ext) > (wide + 2 * ext) * (high + 2 * ext)) {
            // Large corners make even that one large: only what is seen, then.
            const e: i32 = @intFromFloat(ext);
            const all = IRect{ .x1 = area.x1 - area.x0 + 2 * e, .y1 = area.y1 - area.y0 + 2 * e };
            const o = try p.newMask(all);
            const was = p.m;
            p.m = Mat.translate(@floatFromInt(e - area.x0), @floatFromInt(e - area.y0)).mul(was);
            var ras = v.Raster.init(p.text.edges);
            p.roundRect(&ras, r, rad, false);
            p.m = was;
            var mw = v.MaskWriter{ .mask = o };
            ras.fill(.nonzero, all, p.text.acc, &mw);
            try p.blurMask(o, all, sigma);
            const n: usize = @intCast(area.x1 - area.x0);
            var y = area.y0;
            while (y < area.y1) : (y += 1) @memcpy(maskRow(m, y)[@intCast(area.x0)..][0..n], maskRow(o, y - area.y0 + e)[@intCast(e)..][0..n]);
            return;
        }
        const small = IRect{ .x1 = @intFromFloat(@ceil(w + 2 * ext)), .y1 = @intFromFloat(@ceil(h + 2 * ext)) };
        const q = try p.newMask(small);
        const keep = p.m;
        p.m = Mat.scaling(keep.a, keep.d);
        var ras = v.Raster.init(p.text.edges);
        p.roundRect(&ras, .{ .x = ext / keep.a, .y = ext / keep.d, .w = w / keep.a, .h = h / keep.d }, rad, false);
        p.m = keep;
        var mw = v.MaskWriter{ .mask = q };
        ras.fill(.nonzero, small, p.text.acc, &mw);
        try p.blurMask(q, small, sigma);
        const map = struct {
            fn f(d: f32, all: f32, n: f32, e: f32, max: i32) ?usize {
                // from the near end, from the far end, or the middle
                const far = all - d;
                const x = if (d < (n + 2 * e) / 2 - e or all <= n) d + e else if (far < (n + 2 * e) / 2 - e) n + e - far else n / 2 + e;
                const i: i32 = @intFromFloat(@floor(x));
                return if (i < 0 or i >= max) null else @intCast(i);
            }
        }.f;
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            const sy = map(@as(f32, @floatFromInt(y)) + 0.5 - t.y0, t.h(), h, ext, small.y1) orelse continue;
            const src = maskRow(q, @intCast(sy));
            const dst = maskRow(m, y);
            for (@intCast(area.x0)..@intCast(area.x1)) |x| dst[x] = src[map(@as(f32, @floatFromInt(x)) + 0.5 - t.x0, t.w(), w, ext, small.x1) orelse continue];
        }
    }
    fn cutOut(p: *Paint, m: *v.Mask, area: IRect, r: Rect, rad: [4][2]f32) Oom!void {
        const box = area.meet(IRect.around(v.Rect.xywh(r.x, r.y, r.w, r.h).transform(p.m)));
        if (box.empty()) return;
        const k = try p.newMask(box);
        var ras = v.Raster.init(p.text.edges);
        p.roundRect(&ras, r, rad, false);
        var w = v.MaskWriter{ .mask = k };
        ras.fill(.nonzero, box, p.text.acc, &w);
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            const a = maskRow(m, y);
            const c = maskRow(k, y);
            for (@intCast(box.x0)..@intCast(box.x1)) |x| a[x] = mul8(a[x], 255 - c[x]);
        }
    }

    fn borders(p: *Paint, b: *Box, r: Rect, rad: [4][2]f32, reg0: Region, title: ?*Box) Oom!void {
        const s = b.style;
        const w = b.b;
        if (w[0] + w[1] + w[2] + w[3] <= 0 or (b.kind == .inline_ and false)) return;
        var reg = reg0;
        if (title) |x| {
            // A gap for the title
            const m = try p.newMask(reg.r);
            var y = reg.r.y0;
            const t = v.Rect.xywh(x.ax, x.ay, x.w, x.h).transform(p.m);
            while (y < reg.r.y1) : (y += 1) for (@intCast(reg.r.x0)..@intCast(reg.r.x1)) |i| {
                const fx: f32 = @floatFromInt(i);
                const fy: f32 = @floatFromInt(y);
                maskRow(m, y)[i] = if (fx >= t.x0 and fx < t.x1 and fy >= t.y0 and fy < t.y1) 0 else 255;
            };
            if (reg.mask) |o| meetMask(m, o, reg.r);
            reg.mask = m;
        }
        try p.frame(r, rad, w, s.border_s, .{ s.edgeColor(0), s.edgeColor(1), s.edgeColor(2), s.edgeColor(3) }, reg);
    }
    /// A frame of four sides.
    fn frame(p: *Paint, r: Rect, rad: [4][2]f32, w: [4]f32, how: [4]st.Line, colors: [4]Color, reg: Region) Oom!void {
        var same = true;
        var seen = false;
        for (0..4) |i| {
            if (w[i] <= 0) continue;
            seen = seen or colors[i][3] > 0;
            for (0..4) |j| if (w[j] > 0) {
                same = same and how[i] == how[j] and std.meta.eql(colors[i], colors[j]);
            };
        }
        if (!seen) return;
        var round_ = false;
        for (rad) |c| round_ = round_ or c[0] > 0.3;
        const straight = p.m.b == 0 and p.m.c == 0;
        const first = for (0..4) |i| {
            if (w[i] > 0) break i;
        } else 0;
        const h0 = how[first];
        if (same and (h0 == .solid or h0 == .double)) {
            if (h0 == .double and w[first] >= 3) {
                const third = [4]f32{ @ceil(w[0] / 3), @ceil(w[1] / 3), @ceil(w[2] / 3), @ceil(w[3] / 3) };
                try p.frame(r, rad, third, @splat(.solid), colors, reg);
                const in = [4]f32{ w[0] - third[0], w[1] - third[1], w[2] - third[2], w[3] - third[3] };
                return p.frame(shrink(r, in), inset(rad, in), third, @splat(.solid), colors, reg);
            }
            if (!round_ and straight) {
                const c = colors[first];
                p.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = w[0] }, c, reg);
                p.fillRect(.{ .x = r.x, .y = r.y + r.h - w[2], .w = r.w, .h = w[2] }, c, reg);
                p.fillRect(.{ .x = r.x, .y = r.y + w[0], .w = w[3], .h = r.h - w[0] - w[2] }, c, reg);
                p.fillRect(.{ .x = r.x + r.w - w[1], .y = r.y + w[0], .w = w[1], .h = r.h - w[0] - w[2] }, c, reg);
                return;
            }
            var ras = v.Raster.init(p.text.edges);
            p.roundRect(&ras, snapped(p, r), rad, false);
            p.roundRect(&ras, shrink(snapped(p, r), w), inset(rad, w), true);
            var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(colors[first]) }, .mask = reg.mask };
            ras.fill(.nonzero, reg.r, p.text.acc, &pt);
            return;
        }
        if (same and (h0 == .dashed or h0 == .dotted) and round_) {
            const half = [4]f32{ w[0] / 2, w[1] / 2, w[2] / 2, w[3] / 2 };
            var poly = v.Poly.init(p.points, p.contours);
            poly.setTolerance(p.m, 0.1);
            roundPath(&poly, shrink(r, half), inset(rad, half));
            var ras = v.Raster.init(p.text.edges);
            const u = w[first];
            v.stroke(&poly, .{ .width = u, .cap = if (h0 == .dotted) .round else .butt, .dashes = if (h0 == .dotted) &.{ 0.01, u * 2 } else &.{ u * 2.5, u * 2 } }, p.m, 0.1, &ras);
            var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(colors[first]) }, .mask = reg.mask };
            ras.fill(.nonzero, reg.r, p.text.acc, &pt);
            return;
        }
        // Each side by itself, cut at the corners
        for (0..4) |i| {
            if (w[i] <= 0 or colors[i][3] <= 0) continue;
            var c = colors[i];
            switch (how[i]) {
                .none, .hidden => continue,
                .dashed, .dotted => {
                    try p.dashes(r, w, i, how[i] == .dotted, c, reg);
                    continue;
                },
                .inset => if (i == 0 or i == 3) {
                    c = darker(c);
                },
                .outset => if (i == 1 or i == 2) {
                    c = darker(c);
                },
                .groove, .ridge => {
                    const half = [4]f32{ w[0] / 2, w[1] / 2, w[2] / 2, w[3] / 2 };
                    const a: [4]st.Line = @splat(if (how[i] == .groove) .inset else .outset);
                    const z: [4]st.Line = @splat(if (how[i] == .groove) .outset else .inset);
                    try p.frame(r, rad, half, a, colors, reg);
                    try p.frame(shrink(r, half), inset(rad, half), half, z, colors, reg);
                    return;
                },
                else => {},
            }
            const k = @min(r.w / @max(0.001, w[1] + w[3]), r.h / @max(0.001, w[0] + w[2]));
            const lo_x = r.x + k * w[3];
            const hi_x = r.x + r.w - k * w[1];
            const lo_y = r.y + k * w[0];
            const hi_y = r.y + r.h - k * w[2];
            const q: [4]v.Pt = switch (i) {
                0 => .{ .{ .x = r.x, .y = r.y }, .{ .x = r.x + r.w, .y = r.y }, .{ .x = hi_x, .y = lo_y }, .{ .x = lo_x, .y = lo_y } },
                1 => .{ .{ .x = r.x + r.w, .y = r.y }, .{ .x = r.x + r.w, .y = r.y + r.h }, .{ .x = hi_x, .y = hi_y }, .{ .x = hi_x, .y = lo_y } },
                2 => .{ .{ .x = r.x + r.w, .y = r.y + r.h }, .{ .x = r.x, .y = r.y + r.h }, .{ .x = lo_x, .y = hi_y }, .{ .x = hi_x, .y = hi_y } },
                else => .{ .{ .x = r.x, .y = r.y + r.h }, .{ .x = r.x, .y = r.y }, .{ .x = lo_x, .y = lo_y }, .{ .x = lo_x, .y = hi_y } },
            };
            if (!round_ and straight and w[(i + 1) % 4] == 0 and w[(i + 3) % 4] == 0) {
                p.fillRect(switch (i) {
                    0 => .{ .x = r.x, .y = r.y, .w = r.w, .h = w[0] },
                    1 => .{ .x = r.x + r.w - w[1], .y = r.y, .w = w[1], .h = r.h },
                    2 => .{ .x = r.x, .y = r.y + r.h - w[2], .w = r.w, .h = w[2] },
                    else => .{ .x = r.x, .y = r.y, .w = w[3], .h = r.h },
                }, c, reg);
                continue;
            }
            const area = reg.r.meet(IRect.around(v.Rect.xywh(r.x, r.y, r.w, r.h).transform(p.m)));
            if (area.empty()) return;
            const m = try p.newMask(area);
            var ras = v.Raster.init(p.text.edges);
            p.roundRect(&ras, r, rad, false);
            p.roundRect(&ras, shrink(r, w), inset(rad, w), true);
            var mw = v.MaskWriter{ .mask = m };
            ras.fill(.nonzero, area, p.text.acc, &mw);
            if (reg.mask) |o| meetMask(m, o, area);
            ras.reset();
            ras.addPolygon(&q, p.m, true);
            var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = m };
            ras.fill(.nonzero, area, p.text.acc, &pt);
        }
    }
    fn snapped(p: *const Paint, r: Rect) Rect {
        if (p.m.b != 0 or p.m.c != 0 or p.m.a <= 0 or p.m.d <= 0) return r;
        const x0 = (@round(r.x * p.m.a + p.m.e) - p.m.e) / p.m.a;
        const y0 = (@round(r.y * p.m.d + p.m.f) - p.m.f) / p.m.d;
        const x1 = (@round((r.x + r.w) * p.m.a + p.m.e) - p.m.e) / p.m.a;
        const y1 = (@round((r.y + r.h) * p.m.d + p.m.f) - p.m.f) / p.m.d;
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
    fn dashes(p: *Paint, r: Rect, w: [4]f32, i: usize, dots: bool, c: Color, reg: Region) Oom!void {
        const u = w[i];
        const across = i == 0 or i == 2;
        const len = if (across) r.w else r.h;
        const on = if (dots) u else if (u < 3) u * 3 else u * 2;
        const n = @max(1, @round((len - on) / (on + if (dots) u else on)));
        const step = (len - on) / n;
        var ras = v.Raster.init(p.text.edges);
        var poly = v.Poly.init(p.points, p.contours);
        poly.setTolerance(p.m, 0.1);
        var k: f32 = 0;
        while (k <= n and k < 3000) : (k += 1) {
            const at_ = k * step;
            const x = if (across) r.x + at_ else if (i == 1) r.x + r.w - u else r.x;
            const y = if (!across) r.y + at_ else if (i == 2) r.y + r.h - u else r.y;
            poly.reset();
            if (dots and u >= 2) poly.ellipse(.{ .x = x + u / 2, .y = y + u / 2 }, u / 2, u / 2) else poly.rect(x, y, if (across) on else u, if (across) u else on);
            ras.addPoly(&poly, p.m);
        }
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    fn outline(p: *Paint, b: *Box) Oom!void {
        const s = b.style;
        if (!s.visible or b == p.root) return;
        const reg = try p.clipFor(b);
        const c = s.outline_c orelse s.color;
        const d = s.outline_offset + s.outline_w;
        const r = borderRect(b);
        const o = Rect{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
        var rad = radii(b, r.w, r.h);
        for (&rad) |*q| for (q) |*x| {
            if (x.* > 0) x.* += d;
        };
        try p.frame(o, rad, @splat(s.outline_w), @splat(s.outline_s), @splat(c), reg);
    }

    // ── Shapes and plain colours ────────────────────────────────────────────

    pub fn roundRect(p: *Paint, ras: *v.Raster, r: Rect, rad: [4][2]f32, back: bool) void {
        var poly = v.Poly.init(p.points, p.contours);
        poly.setTolerance(p.m, 0.1);
        if (r.w <= 0 or r.h <= 0) return;
        roundPath(&poly, r, rad);
        if (!back) return ras.addPoly(&poly, p.m);
        // The other way round, to cut it out
        const pts = poly.contour(0);
        std.mem.reverse(v.Pt, poly.pts[0..pts.len]);
        ras.addPolygon(pts, p.m, false);
    }
    fn roundPath(poly: *v.Poly, r: Rect, rad: [4][2]f32) void {
        const h = std.math.pi / 2.0;
        const x1 = r.x + r.w;
        const y1 = r.y + r.h;
        poly.moveTo(.{ .x = r.x + rad[0][0], .y = r.y });
        poly.lineTo(.{ .x = x1 - rad[1][0], .y = r.y });
        if (rad[1][0] > 0 and rad[1][1] > 0) poly.ellipseArc(.{ .x = x1 - rad[1][0], .y = r.y + rad[1][1] }, rad[1][0], rad[1][1], 0, -h, h);
        poly.lineTo(.{ .x = x1, .y = y1 - rad[2][1] });
        if (rad[2][0] > 0 and rad[2][1] > 0) poly.ellipseArc(.{ .x = x1 - rad[2][0], .y = y1 - rad[2][1] }, rad[2][0], rad[2][1], 0, 0, h);
        poly.lineTo(.{ .x = r.x + rad[3][0], .y = y1 });
        if (rad[3][0] > 0 and rad[3][1] > 0) poly.ellipseArc(.{ .x = r.x + rad[3][0], .y = y1 - rad[3][1] }, rad[3][0], rad[3][1], 0, h, h);
        poly.lineTo(.{ .x = r.x, .y = r.y + rad[0][1] });
        if (rad[0][0] > 0 and rad[0][1] > 0) poly.ellipseArc(.{ .x = r.x + rad[0][0], .y = r.y + rad[0][1] }, rad[0][0], rad[0][1], 0, 2 * h, h);
        poly.close();
    }
    pub fn fillRound(p: *Paint, r: Rect, rad: [4][2]f32, c: Color, reg: Region) void {
        var hard = true;
        for (rad) |q| hard = hard and (q[0] < 0.3 or q[1] < 0.3);
        if (hard) return p.fillRect(r, c, reg);
        var ras = v.Raster.init(p.text.edges);
        p.roundRect(&ras, snapped(p, r), rad, false);
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    pub fn fillRect(p: *Paint, r: Rect, c: Color, reg: Region) void {
        if (r.w <= 0 or r.h <= 0 or c[3] <= 0) return;
        if (p.m.b == 0 and p.m.c == 0) {
            const t = v.Rect.xywh(r.x, r.y, r.w, r.h).transform(p.m);
            var q = IRect{ .x0 = round(t.x0), .y0 = round(t.y0), .x1 = round(t.x1), .y1 = round(t.y1) };
            // (a line never vanishes)
            if (q.x1 == q.x0) q.x1 += 1;
            if (q.y1 == q.y0) q.y1 += 1;
            return p.fillPx(reg.r.meet(q), c, reg.mask);
        }
        var poly = v.Poly.init(p.points, p.contours);
        poly.rect(r.x, r.y, r.w, r.h);
        var ras = v.Raster.init(p.text.edges);
        ras.addPoly(&poly, p.m);
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    pub fn fillPx(p: *Paint, area: IRect, c: Color, mask: ?*const v.Mask) void {
        const r = area.meet(p.canvas.bounds());
        if (r.empty()) return;
        const px = bytes(pre(c));
        var y = r.y0;
        while (y < r.y1) : (y += 1) {
            const row = p.canvas.px + @as(usize, @intCast(y)) * p.canvas.stride;
            if (mask) |m| {
                const q = maskRow(m, y);
                for (@intCast(r.x0)..@intCast(r.x1)) |x| if (q[x] != 0) over(row + x * 4, px, q[x]);
            } else if (px[3] == 255) {
                const w: [*]align(1) u32 = @ptrCast(row);
                @memset(w[@intCast(r.x0)..@intCast(r.x1)], @bitCast(px));
            } else for (@intCast(r.x0)..@intCast(r.x1)) |x| over(row + x * 4, px, 255);
        }
    }

    // ── Text ────────────────────────────────────────────────────────────────

    /// The lines of a box: inline boxes, words, and what stands among them.
    fn lineBox(p: *Paint, b: *Box) Oom!void {
        const q = b.para orelse return;
        const reg = try p.clipFor(if (b.style.clips() or b == p.root) blk: {
            // (words are cut by their own box; its clip is that of a child)
            const c = &(try p.a.alloc(Box, 1))[0];
            c.* = b.*;
            c.clip = try p.clipOf(b, p.a);
            break :blk c;
        } else b);
        var ox = b.ax;
        var oy = b.ay;
        if (b.node) |n| if (b.style.clips() and !(n.isEl(.html) or (n.isEl(.body) and p.bodyGives(b)))) {
            ox -= n.scroll_x;
            oy -= n.scroll_y;
        };
        // Lines that can be seen
        const inv = p.m.invert() orelse return;
        const seen = if (p.probe) |d| blk: {
            const c = inv.apply(d);
            break :blk v.Rect{ .x0 = c.x, .y0 = c.y, .x1 = c.x, .y1 = c.y };
        } else (v.Rect{ .x0 = @floatFromInt(reg.r.x0), .y0 = @floatFromInt(reg.r.y0), .x1 = @floatFromInt(reg.r.x1), .y1 = @floatFromInt(reg.r.y1) }).transform(inv);
        const hidden = reg.r.empty();
        if (!hidden) for (q.pieces) |z| {
            const s = z.box.style;
            if (!s.visible and p.probe == null) continue;
            const r = Rect{ .x = ox + z.x + z.box.ax, .y = oy + z.y + z.box.ay, .w = z.w, .h = z.h };
            if (r.y > seen.y1 + 50 or r.y + r.h < seen.y0 - 50) continue;
            var rad = radii(z.box, r.w, r.h);
            const rtl = s.rtl;
            if (!z.first) {
                rad[if (rtl) 1 else 0] = .{ 0, 0 };
                rad[if (rtl) 2 else 3] = .{ 0, 0 };
            }
            if (!z.last) {
                rad[if (rtl) 0 else 1] = .{ 0, 0 };
                rad[if (rtl) 3 else 2] = .{ 0, 0 };
            }
            if (p.probe != null) {
                try p.touch(z.box, r, rad);
                continue;
            }
            const keep = z.box.b;
            if (!z.first) z.box.b[if (rtl) 1 else 3] = 0;
            if (!z.last) z.box.b[if (rtl) 3 else 1] = 0;
            defer z.box.b = keep;
            try p.shadows(z.box, r, rad, reg, false);
            try p.background(z.box, r, r, rad, reg, true);
            try p.borders(z.box, r, rad, reg, null);
            if (s.outline_s != .none) {
                const d = s.outline_offset + s.outline_w;
                try p.frame(.{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d }, rad, @splat(s.outline_w), @splat(s.outline_s), @splat(s.outline_c orelse s.color), reg);
            }
        };
        for (q.lines, 0..) |*ln, li| {
            const near = oy + ln.y - 60 < seen.y1 and oy + ln.y + ln.h + 60 > seen.y0;
            if (p.probe == null and !hidden and near) {
                for (q.finds) |f| p.marks(q, ln, f, if (f[0] == q.found[0] and q.found[1] > 0) .{ 1, 0.5, 0.05, 0.65 } else .{ 1, 0.85, 0.1, 0.45 }, ox, oy, reg);
                if (q.sel[0] < q.sel[1]) p.marks(q, ln, q.sel, null, ox, oy, reg);
            }
            for (q.frags[ln.frag..][0..ln.n]) |f| {
                const r = &q.runs[f.run];
                if (r.kind == .atom) {
                    const x = r.box;
                    if (lifted(x)) continue;
                    try p.deco(x);
                    try p.inside(x);
                    continue;
                }
                if (hidden or !near or (r.kind != .text and !f.dots)) continue;
                const fr = &q.frames[r.frame];
                const s = fr.style;
                if (!s.visible) continue;
                const dx = if (fr.box.kind == .inline_) fr.box.ax else 0;
                const dy = if (fr.box.kind == .inline_) fr.box.ay else 0;
                if (p.probe != null) {
                    // Text without a box of its own belongs to the block.
                    const c = Rect{ .x = ox + f.x, .y = oy + ln.base - fr.raise - fr.fa, .w = f.w, .h = fr.fa + fr.fd };
                    if (fr.box.kind != .inline_ and !b.anon) try p.touch(b, c, @splat(.{ 0, 0 }));
                    if (b.anon and fr.box.kind != .inline_ and b.parent != null and b.parent.?.kind != .field) try p.touch(b.parent.?, c, @splat(.{ 0, 0 }));
                    continue;
                }
                const x = ox + f.x + dx;
                const y = oy + ln.base - snapRaise(fr, ln, q) + dy;
                var i = s.text_shadows.len;
                while (i > 0) {
                    i -= 1;
                    const sh = s.text_shadows[i];
                    if (sh.color[3] <= 0) continue;
                    if (sh.blur <= 0) {
                        p.words(q, ln, &f, s, x + sh.x, y + sh.y, sh.color, reg, null);
                        continue;
                    }
                    const area = reg.r.meet(IRect.around(grow(.{ .x = x + sh.x, .y = y + sh.y - fr.fa, .w = f.w, .h = fr.fa + fr.fd }, sh.blur * 1.5 + s.size * 0.3).transform(p.m)));
                    if (area.empty()) continue;
                    const m = try p.newMask(area);
                    p.words(q, ln, &f, s, x + sh.x, y + sh.y, st.black, .{ .r = area }, m);
                    try p.blurMask(m, area, sh.blur * p.m.meanScale() / 2);
                    if (reg.mask) |o| meetMask(m, o, area);
                    p.fillPx(area, sh.color, m);
                }
                const color = s.fill_text orelse s.color;
                p.decorate(q, r.frame, b, x, y, f.w, reg, false);
                if (!p.taken(q, ln, &f, s, x, y, color, reg) and color[3] > 0) p.words(q, ln, &f, s, x, y, color, reg, null);
                if (s.text_stroke_w > 0) p.wordsStroke(q, ln, &f, s, x, y, reg);
                p.decorate(q, r.frame, b, x, y, f.w, reg, true);
            }
            if (p.probe == null and q.caret != null and p.caret_on and !hidden) {
                const at_ = q.caret.?;
                if (q.lineOf(at_) == li) {
                    const s = b.style;
                    const fr = &q.frames[0];
                    const x = ox + q.caretX(li, at_);
                    p.fillRect(.{ .x = @min(x, @max(ox, ox + b.w - 1)), .y = oy + ln.base - fr.fa, .w = 1, .h = fr.fa + fr.fd }, s.caret orelse s.color, reg);
                }
            }
        }
    }
    fn snapRaise(fr: *const lines.Frame, ln: *const lines.Line, q: *const lines.Para) f32 {
        _ = q;
        return switch (fr.snap) {
            .no => fr.raise,
            .top => ln.base - ln.y - fr.asc,
            .bottom => -(ln.y + ln.h - ln.base - fr.desc),
        };
    }
    /// The marked part of a line; no color: as the page has it for what is selected.
    fn marks(p: *Paint, q: *const lines.Para, ln: *const lines.Line, range: [2]u32, color: ?Color, ox: f32, oy: f32, reg: Region) void {
        for (q.frags[ln.frag..][0..ln.n]) |f| {
            if (f.dots) continue;
            const a = @max(f.from, range[0]);
            const z = @min(f.to, range[1]);
            if (a >= z) continue;
            const s = q.frames[q.runs[f.run].frame].style;
            var x0: f32 = 0;
            for (f.from..a) |k| x0 += q.adv(ln, k);
            var w: f32 = 0;
            for (a..z) |k| w += q.adv(ln, k);
            const c = color orelse if (s.selection) |e| (if (e.background[3] > 0) e.background else p.selection) else p.selection;
            p.fillRect(.{ .x = ox + if (f.rtl) f.x + f.w - x0 - w else f.x + x0, .y = oy + ln.y, .w = w, .h = ln.h }, c, reg);
        }
    }
    /// Lines under, over and through the words, from every box around them.
    fn decorate(p: *Paint, q: *const lines.Para, frame_: u32, b: *Box, x: f32, y: f32, w: f32, reg: Region, through: bool) void {
        if (w <= 0) return;
        var fr = frame_;
        var up: ?*const Box = null;
        while (true) {
            const s = if (up) |u| u.style else q.frames[fr].style;
            const d = s.deco;
            if (d.under or d.over or d.through) {
                const c = s.deco_color orelse s.fill_text orelse s.color;
                const t = @max(1, s.deco_width orelse @round(s.size / 16));
                const base = y;
                if (!through and d.under) p.lineAcross(x, base + (s.deco_offset orelse @max(1, @round(s.size * 0.08))) + t * 0.5, w, t, s, c, reg);
                if (!through and d.over) p.lineAcross(x, base - s.size * 0.9, w, t, s, c, reg);
                if (through and d.through) p.lineAcross(x, base - s.size * 0.28, w, t, s, c, reg);
            }
            if (up == null) {
                if (fr != 0) {
                    fr = q.frames[fr].up;
                    continue;
                }
                up = b;
            }
            // (blocks hand it on to the blocks inside them)
            const u = up.?;
            if (u.out != .flow or u.parent == null or (boxes.Builder.inLine(u) and u.kind != .inline_)) return;
            up = u.parent;
        }
    }
    fn lineAcross(p: *Paint, x: f32, y: f32, w: f32, t: f32, s: *const Style, c: Color, reg: Region) void {
        switch (s.deco_style) {
            .solid => p.fillRect(.{ .x = x, .y = y, .w = w, .h = t }, c, reg),
            .double => {
                p.fillRect(.{ .x = x, .y = y, .w = w, .h = t }, c, reg);
                p.fillRect(.{ .x = x, .y = y + t * 2, .w = w, .h = t }, c, reg);
            },
            .dotted, .dashed => p.dashes(.{ .x = x, .y = y, .w = w, .h = t }, .{ t, 0, 0, 0 }, 0, s.deco_style == .dotted, c, reg) catch {},
            .wavy => {
                var poly = v.Poly.init(p.points, p.contours);
                poly.setTolerance(p.m, 0.1);
                const step = @max(2, t * 2);
                poly.moveTo(.{ .x = x, .y = y + t });
                var k: f32 = 0;
                while (k * step < w and k < 2000) : (k += 1) {
                    const up: f32 = if (@mod(k, 2) == 0) -1 else 1;
                    poly.quadTo(.{ .x = x + (k + 0.5) * step, .y = y + t + up * step }, .{ .x = x + (k + 1) * step, .y = y + t });
                }
                var ras = v.Raster.init(p.text.edges);
                v.stroke(&poly, .{ .width = t }, p.m, 0.1, &ras);
                var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = reg.mask };
                ras.fill(.nonzero, reg.r, p.text.acc, &pt);
            },
        }
    }
    fn taken(p: *Paint, q: *const lines.Para, ln: *const lines.Line, f: *const lines.Frag, s: *const Style, x0: f32, y: f32, c: Color, reg: Region) bool {
        const t = p.tape orelse return false;
        return p.probe == null and t.take(p, q, ln, f, s, x0, y, c, reg);
    }
    /// The glyphs of a piece; into `into` as coverage when it is there.
    pub fn words(p: *Paint, q: *const lines.Para, ln: *const lines.Line, f: *const lines.Frag, s: *const Style, x0: f32, y: f32, c: Color, reg: Region, into: ?*v.Mask) void {
        if (f.dots) {
            for (q.dots) |g| p.glyph(g, s, x0 + g.x, y + g.y, c, reg, into);
            return;
        }
        var x = x0;
        const n = f.to - f.from;
        for (0..n) |k| {
            const i = if (f.rtl) f.to - 1 - k else f.from + k;
            const ch = q.chars[i];
            for (q.glyphs[ch.g..][0..ch.n]) |g| p.glyph(g, s, x + g.x, y + g.y, c, reg, into);
            x += q.adv(ln, i);
        }
    }
    /// The first line of a box that stands nowhere, its start at x and its
    /// letters on y.
    pub fn oneLine(p: *Paint, b: *Box, x: f32, y: f32, c: Color, reg: Region, into: ?*v.Mask, stroked: bool) void {
        const q = b.para orelse return;
        if (q.lines.len == 0) return;
        const ln = &q.lines[0];
        for (q.frags[ln.frag..][0..ln.n]) |f| if (q.runs[f.run].kind == .text) {
            if (stroked) p.wordsStroke(q, ln, &f, b.style, x + f.x, y, reg) else if (into != null or !p.taken(q, ln, &f, b.style, x + f.x, y, c, reg)) p.words(q, ln, &f, b.style, x + f.x, y, c, reg, into);
        };
    }
    fn wordsStroke(p: *Paint, q: *const lines.Para, ln: *const lines.Line, f: *const lines.Frag, s: *const Style, x0: f32, y: f32, reg: Region) void {
        var x = x0;
        const n = f.to - f.from;
        for (0..n) |k| {
            const i = if (f.rtl) f.to - 1 - k else f.from + k;
            const ch = q.chars[i];
            for (q.glyphs[ch.g..][0..ch.n]) |g| p.glyphStroke(g, s, x + g.x, y + g.y, reg);
            x += q.adv(ln, i);
        }
    }
    fn glyphStroke(p: *Paint, g: text.Glyph, s: *const Style, x: f32, y: f32, reg: Region) void {
        var ras = v.Raster.init(p.text.edges);
        const look = p.text.lookOf(g.face, s);
        // Its outline as edges, each drawn as a line
        p.text.outline(&ras, g.face, g.id, s.size, look.slant, .{});
        var poly = v.Poly.init(p.points, p.contours);
        const n = ras.n;
        if (n > 4000) return;
        const edges = p.text.edges[0..n];
        const copy = p.a.alloc(v.Edge, n) catch return;
        @memcpy(copy, edges);
        ras.reset();
        const m = p.m.mul(Mat.translate(x, y));
        for (copy) |e| {
            poly.reset();
            poly.moveTo(.{ .x = e.x0, .y = e.y0 });
            poly.lineTo(.{ .x = e.x1, .y = e.y1 });
            v.stroke(&poly, .{ .width = s.text_stroke_w, .cap = .round }, m, 0.2, &ras);
        }
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(s.text_stroke_c orelse s.color) }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    pub fn glyph(p: *Paint, g: text.Glyph, s: *const Style, x: f32, y: f32, c: Color, reg: Region, into: ?*v.Mask) void {
        if (p.text.drawn(g)) return p.drawnEmoji(g.id, s.size, x, y, c[3], reg, into);
        if (into == null) if (p.text.layers(g.face, g.id)) |ls| {
            var it = ls;
            while (it.next()) |q| {
                const k = q.color;
                const col: Color = if (k) |z| .{ @as(f32, @floatFromInt(z[0])) / 255, @as(f32, @floatFromInt(z[1])) / 255, @as(f32, @floatFromInt(z[2])) / 255, @as(f32, @floatFromInt(z[3])) / 255 * c[3] } else c;
                p.shapeOf(.{ .face = g.face, .id = q.glyph }, s, x, y, col, reg, null);
            }
            return;
        };
        p.shapeOf(g, s, x, y, c, reg, into);
    }
    /// An emoji that the app drew (emoji.sig).
    fn drawnEmoji(p: *Paint, i: u16, size: f32, x: f32, y: f32, opacity: f32, reg: Region, into: ?*v.Mask) void {
        const wide = size * emoji.tall;
        const q = emoji.picture(i, wide * p.m.meanScale()) orelse return;
        const r = Rect{ .x = x + size * emoji.left, .y = y - size * emoji.above, .w = wide, .h = wide };
        const k = wide / @as(f32, @floatFromInt(q.side));
        const inv = p.m.mul(Mat.translate(r.x, r.y)).mul(Mat.scaling(k, k)).invert() orelse return;
        const im = v.Image{ .px = q.px, .w = q.side, .h = q.side, .stride = q.side * 4, .premultiplied = true, .inv = inv };
        var poly = v.Poly.init(p.points, p.contours);
        poly.rect(r.x, r.y, r.w, r.h);
        var ras = v.Raster.init(p.text.edges);
        ras.addPoly(&poly, p.m);
        if (into) |m| {
            var w = Stencil{ .to = .{ .mask = m }, .im = &im };
            ras.fill(.nonzero, reg.r, p.text.acc, &w);
            return;
        }
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .image = &im }, .mask = reg.mask, .opacity = opacity };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    /// Only how much of a picture is there.
    const Stencil = struct {
        to: v.MaskWriter,
        im: *const v.Image,
        pub fn span(q: *Stencil, y: i32, x0: i32, cov: []const f32) void {
            for (cov, 0..) |c, i| {
                const x = x0 + @as(i32, @intCast(i));
                const t = q.im.inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
                const alpha_of = [1]f32{c * @as(f32, @floatFromInt(sample(q.im, t.x, t.y)[3])) / 255};
                q.to.span(y, x, &alpha_of);
            }
        }
    };
    fn shapeOf(p: *Paint, g: text.Glyph, s: *const Style, x: f32, y: f32, c: Color, reg: Region, into: ?*v.Mask) void {
        const m = p.m;
        var look = p.text.lookOf(g.face, s);
        const even = m.b == 0 and m.c == 0 and m.a > 0 and @abs(m.a - m.d) < 1e-4;
        const px = s.size * m.a;
        if (even and px < 200) {
            const d = m.apply(.{ .x = x, .y = y });
            if (d.x > 1e6 or d.x < -1e6 or d.y > 1e6 or d.y < -1e6) return;
            const qx = @floor(d.x * 4 + 0.5);
            const ix = @floor(qx / 4);
            look.sub = @intFromFloat(qx - ix * 4);
            const gm = p.text.glyphMask(g.face, g.id, px, look) orelse return;
            const x0 = @as(i32, @intFromFloat(ix)) + gm.c.left;
            const y0 = @as(i32, @intFromFloat(@round(d.y))) + gm.c.top;
            const r = reg.r.meet(.{ .x0 = x0, .y0 = y0, .x1 = x0 + gm.c.w, .y1 = y0 + gm.c.h });
            if (r.empty()) return;
            const px4 = bytes(pre(c));
            var yy = r.y0;
            while (yy < r.y1) : (yy += 1) {
                const src = gm.px[@as(usize, @intCast(yy - y0)) * gm.c.w ..][0..gm.c.w];
                if (into) |o| {
                    const row = maskRow(o, yy);
                    for (@intCast(r.x0)..@intCast(r.x1)) |xx| {
                        const cov = src[@intCast(@as(i32, @intCast(xx)) - x0)];
                        row[xx] = @max(row[xx], cov);
                    }
                    continue;
                }
                const row = p.canvas.px + @as(usize, @intCast(yy)) * p.canvas.stride;
                const mrow: ?[*]u8 = if (reg.mask) |q| maskRow(q, yy) else null;
                for (@intCast(r.x0)..@intCast(r.x1)) |xx| {
                    var cov = src[@intCast(@as(i32, @intCast(xx)) - x0)];
                    if (cov == 0) continue;
                    if (mrow) |q| cov = mul8(cov, q[xx]);
                    over(row + xx * 4, px4, cov);
                }
            }
            return;
        }
        var ras = v.Raster.init(p.text.edges);
        p.text.outline(&ras, g.face, g.id, s.size, look.slant, m.mul(Mat.translate(x, y)));
        if (look.bold) p.text.outline(&ras, g.face, g.id, s.size, look.slant, m.mul(Mat.translate(x + s.size / 28, y)));
        if (into) |o| {
            var w = v.MaskWriter{ .mask = o };
            ras.fill(.nonzero, reg.r, p.text.acc, &w);
            return;
        }
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    /// All words in a box as coverage.
    fn wordsMask(p: *Paint, b: *Box, m: *v.Mask, area: IRect) Oom!void {
        if (b.kind == .inline_) {
            const u = b.up orelse return;
            const q = u.para orelse return;
            for (q.lines) |*ln| for (q.frags[ln.frag..][0..ln.n]) |f| {
                const r = &q.runs[f.run];
                if (r.kind != .text) continue;
                var fr = r.frame;
                while (fr != 0) : (fr = q.frames[fr].up) if (q.frames[fr].box == b) {
                    p.words(q, ln, &f, q.frames[r.frame].style, u.ax + f.x + b.ax, u.ay + ln.base - q.frames[r.frame].raise + b.ay, st.black, .{ .r = area }, m);
                    break;
                };
            };
            return;
        }
        if (b.lined) if (b.para) |q| for (q.lines) |*ln| for (q.frags[ln.frag..][0..ln.n]) |f| {
            const r = &q.runs[f.run];
            if (r.kind == .atom) try p.wordsMask(r.box, m, area);
            if (r.kind != .text) continue;
            p.words(q, ln, &f, q.frames[r.frame].style, b.ax + f.x, b.ay + ln.base - q.frames[r.frame].raise, st.black, .{ .r = area }, m);
        };
        if (!b.lined) {
            var c = b.first;
            while (c) |x| : (c = x.next) if (x.kind != .text and x.kind != .br) try p.wordsMask(x, m, area);
        }
    }

    // ── Pictures ────────────────────────────────────────────────────────────

    fn content(p: *Paint, b: *Box) Oom!void {
        if (p.probe != null) return;
        const s = b.style;
        const n = b.node orelse return;
        if (!s.visible) return;
        var reg = try p.clipFor(b);
        const r = Rect{ .x = b.ax + b.left(), .y = b.ay + b.head(), .w = b.innerW(), .h = b.innerH() };
        if (r.w <= 0 or r.h <= 0) return;
        const box = IRect.around(v.Rect.xywh(r.x, r.y, r.w, r.h).transform(p.m));
        if (reg.r.meet(box).empty()) return;
        if (s.overflow_x != .visible or n.tag != .svg) {
            const rad = inset(radii(b, b.w, b.h), .{ b.head(), b.p[1] + b.b[1], b.p[2] + b.b[2], b.left() });
            const c = Clip{ .up = @ptrCast(@alignCast(b.clip)), .r = r, .rad = rad, .round = rad[0][0] > 0.5 or rad[1][0] > 0.5 or rad[2][0] > 0.5 or rad[3][0] > 0.5 };
            reg = try p.regionNew(&c);
        }
        if (n.ns == .svg) {
            if (p.drawing) |f| {
                const keep = .{ p.outer, p.stop };
                p.outer = reg;
                p.last_ok = false;
                try f(p, b, r);
                p.outer, p.stop = keep;
                p.last_ok = false;
            }
            return;
        }
        const m = (if (p.media) |f| f(p.ctx, n, r.w, r.h) else null) orelse {
            if (b.str.len > 0) {
                // The words in place of the picture
                try p.frame(r, @splat(.{ 0, 0 }), @splat(1), @splat(.solid), @splat(.{ 0.75, 0.75, 0.75, 1 }), reg);
                p.plain(b.str, s, r.x + 6, r.y + @min(r.h, s.size * 1.1), s.color, reg);
            } else if (n.isEl(.audio)) {
                p.soundStrip(r, &.{}, s, reg);
            } else if (n.isEl(.video)) {
                p.fillRect(r, .{ 0, 0, 0, 1 }, reg);
            } else if (n.isEl(.iframe) or n.isEl(.embed) or n.isEl(.object)) {
                p.fillRect(r, .{ 0.95, 0.95, 0.95, 1 }, reg);
                if (r.h > 24 and r.w > 60) p.plain("Something inside of this page that this viewer does not show.", s, r.x + 8, r.y + 8 + s.size, .{ 0.3, 0.3, 0.3, 1 }, reg);
            }
            return;
        };
        if (m.kind == .sound) return p.soundStrip(r, m, s, reg);
        if (m.state != .ready) return;
        // (its last column and row may be cut)
        if (n.isEl(.iframe)) return p.drawMedia(m, .{ .x = r.x, .y = r.y, .w = m.nat_w, .h = m.nat_h }, .{ .w = @floatFromInt(m.w), .h = @floatFromInt(m.h) }, reg, 1, false);
        var q = r;
        const nw = m.nat_w;
        const nh = m.nat_h;
        if (nw <= 0 or nh <= 0) return;
        const k: ?f32 = switch (s.fit) {
            .fill => null,
            .contain => @min(r.w / nw, r.h / nh),
            .cover => @max(r.w / nw, r.h / nh),
            .none => 1,
            .scale_down => @min(1, @min(r.w / nw, r.h / nh)),
        };
        if (k) |x| {
            q.w = nw * x;
            q.h = nh * x;
            q.x = r.x + (r.w - q.w) * s.fit_pos[0].pct / 100 + s.fit_pos[0].px;
            q.y = r.y + (r.h - q.h) * s.fit_pos[1].pct / 100 + s.fit_pos[1].px;
        }
        try p.drawMedia(m, q, .{ .w = @floatFromInt(m.w), .h = @floatFromInt(m.h) }, reg, 1, s.pixelated);
    }
    /// Where the line of an <audio controls> begins and ends.
    pub fn soundTrack(r: Rect, size: f32) [2]f32 {
        return .{ r.x + 44 + (if (r.w >= 200 + size * 6) size * 6 else 0), r.x + r.w - 46 };
    }
    fn soundStrip(p: *Paint, r: Rect, m: *const Media, s: *const Style, reg: Region) void {
        const ink = Color{ 0.15, 0.15, 0.15, 1 };
        const y = r.y + r.h / 2;
        p.fillRound(r, @splat(.{ @min(27, r.h / 2), @min(27, r.h / 2) }), .{ 0.945, 0.953, 0.957, 1 }, reg);
        if (m.plays) {
            p.fillRect(.{ .x = r.x + 17, .y = y - 7, .w = 4, .h = 14 }, ink, reg);
            p.fillRect(.{ .x = r.x + 25, .y = y - 7, .w = 4, .h = 14 }, ink, reg);
        } else p.fillShape(&.{ .{ .x = r.x + 17, .y = y - 8 }, .{ .x = r.x + 30, .y = y }, .{ .x = r.x + 17, .y = y + 8 } }, ink, reg);
        const t = soundTrack(r, s.size);
        if (t[0] > r.x + 44) {
            var b: [40]u8 = undefined;
            const clock = struct {
                fn f(x: f32) [2]u32 {
                    const n: u32 = if (std.math.isFinite(x)) @intFromFloat(std.math.clamp(x, 0, 1e6)) else 0;
                    return .{ n / 60, n % 60 };
                }
            }.f;
            const a = clock(m.at);
            const z = clock(m.long);
            p.plain(std.fmt.bufPrint(&b, "{d}:{d:0>2} / {d}:{d:0>2}", .{ a[0], a[1], z[0], z[1] }) catch "", s, r.x + 40, y + s.size * 0.36, ink, reg);
        }
        if (t[1] > t[0]) {
            const k = if (m.long > 0 and std.math.isFinite(m.long)) std.math.clamp(m.at / m.long, 0, 1) else 0;
            p.fillRound(.{ .x = t[0], .y = y - 2, .w = t[1] - t[0], .h = 4 }, @splat(.{ 2, 2 }), .{ 0.78, 0.78, 0.78, 1 }, reg);
            p.fillRound(.{ .x = t[0], .y = y - 2, .w = (t[1] - t[0]) * k, .h = 4 }, @splat(.{ 2, 2 }), ink, reg);
            p.fillRound(.{ .x = t[0] + (t[1] - t[0]) * k - 6, .y = y - 6, .w = 12, .h = 12 }, @splat(.{ 6, 6 }), ink, reg);
        }
        const x = r.x + r.w - 34;
        p.fillShape(&.{ .{ .x = x, .y = y - 3 }, .{ .x = x + 5, .y = y - 3 }, .{ .x = x + 11, .y = y - 8 }, .{ .x = x + 11, .y = y + 8 }, .{ .x = x + 5, .y = y + 3 }, .{ .x = x, .y = y + 3 } }, ink, reg);
        if (m.loud > 0) p.fillRound(.{ .x = x + 14, .y = y - 5, .w = 2, .h = 10 }, @splat(.{ 1, 1 }), ink, reg) else p.strokePath(&.{ .{ .x = x + 14, .y = y - 4 }, .{ .x = x + 21, .y = y + 4 } }, 2, ink, reg);
    }
    fn fillShape(p: *Paint, pts: []const v.Pt, c: Color, reg: Region) void {
        var poly = v.Poly.init(p.points, p.contours);
        poly.moveTo(pts[0]);
        for (pts[1..]) |q| poly.lineTo(q);
        poly.lineTo(pts[0]);
        var ras = v.Raster.init(p.text.edges);
        ras.addPoly(&poly, p.m);
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    /// Part `src` of a picture (in its pixels) at r.
    pub fn drawMedia(p: *Paint, m: *const Media, r: Rect, src: Rect, reg: Region, opacity: f32, near: bool) Oom!void {
        if (m.w == 0 or m.h == 0 or src.w <= 0 or src.h <= 0) return;
        const im = &(try p.a.alloc(v.Image, 1))[0];
        const to = Mat.translate(r.x, r.y).mul(Mat.scaling(r.w / src.w, r.h / src.h)).mul(Mat.translate(-src.x, -src.y));
        var px: []const u8 = m.px;
        var w = m.w;
        var h = m.h;
        var k: f32 = 1;
        const full = p.m.mul(to);
        @constCast(m).seen = true;
        if (!near) for (m.halves) |x| {
            if (full.meanScale() * k > 0.6) break;
            px = x orelse break;
            w = @max(1, w / 2);
            h = @max(1, h / 2);
            k *= 2;
        };
        const kx = @as(f32, @floatFromInt(m.w)) / @as(f32, @floatFromInt(w));
        const ky = @as(f32, @floatFromInt(m.h)) / @as(f32, @floatFromInt(h));
        const inv = full.mul(Mat.scaling(kx, ky)).invert() orelse return;
        if (m.kind != .picture and near == false and full.b == 0 and full.c == 0 and @abs(full.a - 1) < 1e-4 and @abs(full.d - 1) < 1e-4 and opacity >= 1 and src.w == @as(f32, @floatFromInt(m.w)) and src.h == @as(f32, @floatFromInt(m.h))) {
            // Pixel for pixel
            const x0: i32 = @intFromFloat(@round(full.e));
            const y0: i32 = @intFromFloat(@round(full.f));
            const a = reg.r.meet(.{ .x0 = x0, .y0 = y0, .x1 = x0 + @as(i32, @intCast(m.w)), .y1 = y0 + @as(i32, @intCast(m.h)) });
            if (a.empty()) return;
            var y = a.y0;
            while (y < a.y1) : (y += 1) {
                const row = p.canvas.px + @as(usize, @intCast(y)) * p.canvas.stride;
                const from = m.px[@as(usize, @intCast(y - y0)) * m.w * 4 ..][0 .. m.w * 4];
                const mrow: ?[*]u8 = if (reg.mask) |q| maskRow(q, y) else null;
                for (@intCast(a.x0)..@intCast(a.x1)) |x| {
                    const o: usize = @intCast(@as(i32, @intCast(x)) - x0);
                    over(row + x * 4, from[o * 4 ..][0..4].*, if (mrow) |q| q[x] else 255);
                }
            }
            return;
        }
        im.* = .{ .px = px, .w = w, .h = h, .stride = w * 4, .premultiplied = m.kind != .picture, .inv = inv, .nearest = near };
        var poly = v.Poly.init(p.points, p.contours);
        poly.rect(r.x, r.y, r.w, r.h);
        var ras = v.Raster.init(p.text.edges);
        ras.addPoly(&poly, p.m);
        if (m.kind != .picture) {
            // (its reds and blues lie the other way round)
            var sw = Swapped{ .canvas = &p.canvas, .im = im, .mask = reg.mask, .opacity = opacity };
            ras.fill(.nonzero, reg.r, p.text.acc, &sw);
            return;
        }
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .image = im }, .mask = reg.mask, .opacity = opacity };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }
    const Swapped = struct {
        canvas: *v.Canvas,
        im: *const v.Image,
        mask: ?*const v.Mask,
        opacity: f32,
        pub fn span(q: *Swapped, y: i32, x0: i32, cov: []const f32) void {
            const row = q.canvas.px + @as(usize, @intCast(y)) * q.canvas.stride;
            const mrow: ?[*]u8 = if (q.mask) |m| maskRow(m, y) else null;
            for (cov, 0..) |c, i| {
                const x = @as(usize, @intCast(x0)) + i;
                const t = q.im.inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
                const s = sample(q.im, t.x, t.y);
                var a: u8 = @intFromFloat(@min(1, c * q.opacity) * 255 + 0.5);
                if (mrow) |m| a = mul8(a, m[x]);
                over(row + x * 4, s, a);
            }
        }
    };

    /// A line of words outside of any box.
    pub fn plain(p: *Paint, str: []const u8, s: *const Style, x0: f32, y: f32, c: Color, reg: Region) void {
        var chars: [256]text.Char = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < str.len and n < chars.len) : (n += 1) chars[n] = .{ .cp = js.strings.decode(str, &i) };
        var out = text.Text.Out{ .a = p.a };
        p.text.shape(chars[0..n], s, &out) catch return;
        var x = x0;
        for (chars[0..n]) |ch| {
            for (out.glyphs.slice()[ch.g..][0..ch.n]) |g| p.glyph(g, s, x + g.x, y + g.y, c, reg, null);
            x += ch.adv;
        }
    }

    // ── Fields as the system would draw them ────────────────────────────────

    const Native = enum { button, input };
    fn native(b: *const Box) ?Native {
        const n = b.node orelse return null;
        const s = b.style;
        if (!s.appearance or !css.isField(n)) return null;
        const button = forms.isButton(n);
        const ua = st.Color{ 0x76.0 / 255.0, 0x76.0 / 255.0, 0x76.0 / 255.0, 1 };
        const line: st.Line = if (button) .outset else if (n.isEl(.input)) .inset else .solid;
        for (0..4) |i| {
            if (s.border_s[i] != line and !(button and s.border_s[i] == .inset)) return null;
            const c = s.edgeColor(i);
            if (@abs(c[0] - ua[0]) > 0.01 or @abs(c[1] - ua[1]) > 0.01) return null;
        }
        for (s.bg) |g| if (g.image != .none) return null;
        if (s.radius[0][0].px != 0) return null;
        const w = s.background;
        if (button) return if (@abs(w[0] - 0.937) < 0.01 and @abs(w[2] - 0.937) < 0.01) .button else null;
        return if ((w[0] == 1 and w[1] == 1 and w[2] == 1) or css.isDisabled(n)) .input else null;
    }
    fn nativeBox(p: *Paint, b: *Box, r: Rect, how: Native, reg: Region) Oom!void {
        const s = b.style;
        try p.shadows(b, r, @splat(.{ 3, 3 }), reg, false);
        const rad: [4][2]f32 = @splat(.{ 3, 3 });
        var c = s.background;
        const down = how == .button and s.border_s[0] == .inset;
        if (down) c = .{ 0.96, 0.96, 0.96, 1 };
        const line: Color = .{ 0.463, 0.463, 0.463, s.edgeColor(0)[3] };
        p.fillRound(r, rad, line, reg);
        p.fillRound(shrink(r, @splat(1)), @splat(.{ 2, 2 }), if (c[3] < 1) .{ 0.97, 0.97, 0.97, 1 } else c, reg);
    }
    fn field(p: *Paint, b: *Box) Oom!void {
        if (p.probe != null) return;
        const s = b.style;
        const n = b.node orelse return;
        if (!s.visible or !s.appearance) return;
        const reg = try p.clipFor(b);
        const r = Rect{ .x = b.ax + b.left(), .y = b.ay + b.head(), .w = b.innerW(), .h = b.innerH() };
        const off = css.isDisabled(n);
        const accent: Color = if (off) .{ 0.8, 0.8, 0.8, 1 } else s.accent orelse .{ 0, 0.459, 1, 1 };
        const line: Color = if (off) .{ 0.8, 0.8, 0.8, 1 } else .{ 0.463, 0.463, 0.463, 1 };
        if (n.isEl(.select)) {
            const x = r.x + r.w - 12;
            const y = r.y + r.h / 2 - 2;
            p.strokePath(&.{ .{ .x = x, .y = y }, .{ .x = x + 4, .y = y + 4 }, .{ .x = x + 8, .y = y } }, 1.5, s.color, reg);
            return;
        }
        if (n.isEl(.progress) or n.isEl(.meter)) {
            const max: f32 = @floatCast(@max(1e-9, n.attrNum("max") orelse 1));
            const min: f32 = @floatCast(n.attrNum("min") orelse 0);
            const val = n.attrNum("value");
            const bar_ = Rect{ .x = r.x, .y = r.y + r.h / 2 - @min(r.h, 8) / 2, .w = r.w, .h = @min(r.h, 8) };
            const k: [4][2]f32 = @splat(.{ bar_.h / 2, bar_.h / 2 });
            p.fillRound(bar_, k, .{ 0.937, 0.937, 0.937, 1 }, reg);
            const part = if (val) |x| std.math.clamp((@as(f32, @floatCast(x)) - min) / @max(1e-9, max - min), 0, 1) else 0.3;
            if (part > 0) p.fillRound(.{ .x = if (s.rtl) bar_.x + bar_.w * (1 - part) else bar_.x, .y = bar_.y, .w = @max(bar_.h, bar_.w * part), .h = bar_.h }, k, if (n.isEl(.meter)) .{ 0.06, 0.62, 0.1, 1 } else accent, reg);
            return;
        }
        if (!n.isEl(.input)) return;
        switch (forms.typeOf(n)) {
            .checkbox => {
                const k: [4][2]f32 = @splat(.{ 2, 2 });
                const q = Rect{ .x = b.ax, .y = b.ay, .w = b.w, .h = b.h };
                const z = @min(b.w, b.h) / 13;
                if (n.is.checked or n.is.mixed) {
                    p.fillRound(q, k, accent, reg);
                    if (n.is.mixed) p.fillRect(.{ .x = q.x + 3 * z, .y = q.y + 5.5 * z, .w = 7 * z, .h = 2 * z }, .{ 1, 1, 1, 1 }, reg) else p.strokePath(&.{ .{ .x = q.x + 2.8 * z, .y = q.y + 6.8 * z }, .{ .x = q.x + 5.3 * z, .y = q.y + 9.3 * z }, .{ .x = q.x + 10.3 * z, .y = q.y + 3.8 * z } }, 1.8 * z, .{ 1, 1, 1, 1 }, reg);
                } else {
                    p.fillRound(q, k, line, reg);
                    p.fillRound(shrink(q, @splat(1)), @splat(.{ 1, 1 }), .{ 1, 1, 1, 1 }, reg);
                }
            },
            .radio => {
                const q = Rect{ .x = b.ax, .y = b.ay, .w = b.w, .h = b.h };
                const full: [4][2]f32 = @splat(.{ b.w / 2, b.h / 2 });
                p.fillRound(q, full, if (n.is.checked) accent else line, reg);
                p.fillRound(shrink(q, @splat(1)), @splat(.{ b.w / 2 - 1, b.h / 2 - 1 }), .{ 1, 1, 1, 1 }, reg);
                if (n.is.checked) {
                    const e = b.w * 0.24;
                    p.fillRound(shrink(q, @splat(e)), @splat(.{ b.w / 2 - e, b.h / 2 - e }), accent, reg);
                }
            },
            .range => {
                const lim = forms.limits(n);
                const at_: f32 = if (lim.max > lim.min) @floatCast((forms.rangeAt(n) - lim.min) / (lim.max - lim.min)) else 0;
                const th: f32 = if (s.range_thumb) |t| (t.width.get(null) orelse 16) else 16;
                const track_h: f32 = if (s.range_track) |t| (t.height.get(null) orelse 6) else if (s.background[3] > 0 or (for (s.bg) |g| {
                    if (g.image != .none) break true;
                } else false)) 0 else 6;
                const y = r.y + r.h / 2;
                const x = r.x + (r.w - th) * (if (s.rtl) 1 - at_ else at_);
                if (track_h > 0) {
                    const t = Rect{ .x = r.x, .y = y - track_h / 2, .w = r.w, .h = track_h };
                    const k: [4][2]f32 = @splat(.{ track_h / 2, track_h / 2 });
                    p.fillRound(t, k, if (s.range_track) |q| q.background else .{ 0.937, 0.937, 0.937, 1 }, reg);
                    if (s.range_track == null) p.fillRound(.{ .x = if (s.rtl) x + th / 2 else t.x, .y = t.y, .w = if (s.rtl) t.x + t.w - x - th / 2 else x - t.x + th / 2, .h = track_h }, k, accent, reg);
                }
                const h: f32 = if (s.range_thumb) |t| (t.height.get(null) orelse th) else th;
                p.fillRound(.{ .x = x, .y = y - h / 2, .w = th, .h = h }, @splat(.{ th / 2, h / 2 }), if (s.range_thumb) |t| (if (t.background[3] > 0) t.background else accent) else accent, reg);
            },
            .color => {
                var buf: [16]u8 = undefined;
                const c: Color = if (n.data) |d| if (d.len == 7) st.color(js.strings.toUtf8(d.chars(), &buf), &.{ .a = p.a, .parent = s }) orelse st.black else st.black else st.black;
                p.fillRect(r, line, reg);
                p.fillRect(shrink(r, @splat(1)), c, reg);
            },
            .file => {
                const w = p.l.width(s, "Choose File") + 14;
                const q = Rect{ .x = r.x, .y = r.y, .w = w, .h = r.h };
                p.fillRound(q, @splat(.{ 3, 3 }), line, reg);
                p.fillRound(shrink(q, @splat(1)), @splat(.{ 2, 2 }), .{ 0.937, 0.937, 0.937, 1 }, reg);
                p.plain("Choose File", s, r.x + 7, r.y + r.h / 2 + s.size * 0.36, st.black, reg);
            },
            .date, .month, .week, .@"datetime-local" => {
                const q = Rect{ .x = r.x + r.w - 14, .y = r.y + r.h / 2 - 5.5, .w = 12, .h = 11 };
                const c = s.color;
                try p.frame(q, @splat(.{ 1.5, 1.5 }), @splat(1.2), @splat(.solid), @splat(c), reg);
                p.fillRect(.{ .x = q.x, .y = q.y + 1, .w = q.w, .h = 2.5 }, c, reg);
            },
            else => {},
        }
    }
    fn strokePath(p: *Paint, pts: []const v.Pt, w: f32, c: Color, reg: Region) void {
        var poly = v.Poly.init(p.points, p.contours);
        poly.moveTo(pts[0]);
        for (pts[1..]) |q| poly.lineTo(q);
        var ras = v.Raster.init(p.text.edges);
        v.stroke(&poly, .{ .width = w, .cap = .round, .join = .round }, p.m, 0.1, &ras);
        var pt = v.Painter{ .canvas = &p.canvas, .paint = .{ .solid = pre(c) }, .mask = reg.mask };
        ras.fill(.nonzero, reg.r, p.text.acc, &pt);
    }

    // ── Scroll bars ─────────────────────────────────────────────────────────

    /// The bar and its handle along an axis; b null: of the window.
    pub fn bar(p: *const Paint, b: ?*const Box, axis: u1) ?[2]Rect {
        const thick: f32 = if (b != null and b.?.style.scrollbar_w == .thin) 8 else 10;
        var r: Rect = undefined;
        var size: f32 = undefined;
        var at_: f32 = undefined;
        if (b) |x| {
            if (!x.scrolls(axis) or x.style.scrollbar_w == .none) return null;
            if ((if (axis == 0) x.style.overflow_x else x.style.overflow_y) == .hidden) return null;
            if (x.style.scrollbar) |q| if (q.display == .none or (q.width.is0() and q.width.kind == .px)) return null;
            r = .{ .x = x.ax + x.b[3], .y = x.ay + x.b[0], .w = x.w - x.b[1] - x.b[3], .h = x.h - x.b[0] - x.b[2] };
            size = if (axis == 0) x.sw else x.sh;
            const n = x.node orelse return null;
            at_ = if (axis == 0) n.scroll_x else n.scroll_y;
        } else {
            r = .{ .w = p.l.vw, .h = p.l.vh };
            size = if (axis == 0) p.root.sw else p.root.sh;
            if (size <= (if (axis == 0) r.w else r.h) + 0.5) return null;
            at_ = p.scroll[axis];
        }
        const len = if (axis == 0) r.w else r.h;
        const k = @max(24, len * len / size);
        const max = size - len;
        const d = if (max > 0) std.math.clamp(@abs(at_) / max, 0, 1) * (len - k) else 0;
        if (axis == 1) {
            const x = r.x + r.w - thick;
            return .{ .{ .x = x, .y = r.y, .w = thick, .h = len }, .{ .x = x + 2, .y = r.y + d + 1, .w = thick - 4, .h = k - 2 } };
        }
        const y = r.y + r.h - thick;
        return .{ .{ .x = r.x, .y = y, .w = len, .h = thick }, .{ .x = r.x + (if (at_ < 0) len - k - d else d) + 1, .y = y + 2, .w = k - 2, .h = thick - 4 } };
    }
    fn bars(p: *Paint) Oom!void {
        if (p.paper) return;
        for (p.scrollers.slice()) |b| for ([_]u1{ 0, 1 }) |axis| {
            // (inside of a box that is moved they are left out)
            var u: ?*Box = b;
            var moved = false;
            while (u) |x| : (u = x.parent) moved = moved or x.style.moves() or (x.kind != .text and x.style.opacity <= 0);
            if (moved or !b.style.visible) continue;
            const q = p.bar(b, axis) orelse continue;
            if (p.probe != null) {
                if (try p.over_(q[0], b)) p.found_bar = .{ .b = b, .axis = axis };
                continue;
            }
            const reg = try p.clipFor(b);
            const c: Color = if (b.style.thumb) |t| (if (t.background[3] > 0) t.background else .{ 0.5, 0.5, 0.5, 0.6 }) else .{ 0.5, 0.5, 0.5, 0.6 };
            if (b.style.track) |t| if (t.background[3] > 0) p.fillRect(q[0], t.background, reg);
            p.fillRound(q[1], @splat(.{ 3, 3 }), c, reg);
        };
        const open = p.windowScrolls();
        for ([_]u1{ 0, 1 }) |axis| {
            if (!open[axis]) continue;
            const q = p.bar(null, axis) orelse continue;
            if (p.probe) |d| {
                if (d.x >= q[0].x * p.dpr and d.x < (q[0].x + q[0].w) * p.dpr and d.y >= q[0].y * p.dpr and d.y < (q[0].y + q[0].h) * p.dpr) p.found_bar = .{ .b = p.root, .axis = axis };
                continue;
            }
            p.fillRound(q[1], @splat(.{ 3, 3 }), .{ 0.5, 0.5, 0.5, 0.6 }, p.outer);
        }
    }
    fn over_(p: *Paint, r: Rect, b: *Box) Oom!bool {
        const reg = try p.clipFor(b);
        const d = p.probe.?;
        const x: i32 = @intFromFloat(d.x);
        const y: i32 = @intFromFloat(d.y);
        if (x < reg.r.x0 or x >= reg.r.x1 or y < reg.r.y0 or y >= reg.r.y1) return false;
        return d.x >= r.x * p.dpr and d.x < (r.x + r.w) * p.dpr and d.y >= r.y * p.dpr and d.y < (r.y + r.h) * p.dpr;
    }
    /// Whether the window may scroll: overflow of html, or of body.
    pub fn windowScrolls(p: *const Paint) [2]bool {
        var h = p.root.first;
        while (h) |x| : (h = x.next) if (x.node) |n| if (n.isEl(.html)) {
            var s = x.style;
            if (!s.clips()) {
                var c = x.first;
                while (c) |y| : (c = y.next) if (y.node) |k| if (k.isEl(.body)) {
                    s = y.style;
                };
            }
            return .{ s.overflow_x != .hidden and s.overflow_x != .clip, s.overflow_y != .hidden and s.overflow_y != .clip };
        };
        return .{ true, true };
    }

    // ── Effects ─────────────────────────────────────────────────────────────

    fn shape(p: *Paint, b: *Box, ras: *v.Raster) void {
        const r = borderRect(b);
        switch (b.style.clip_path) {
            .none => {},
            .inset => |q| {
                const e = [4]f32{ q.d[0].or0(r.h), q.d[1].or0(r.w), q.d[2].or0(r.h), q.d[3].or0(r.w) };
                const k = q.r.or0(r.w);
                p.roundRect(ras, shrink(r, e), fitted(@splat(.{ k, k }), r.w - e[1] - e[3], r.h - e[0] - e[2]), false);
            },
            else => {
                var poly = v.Poly.init(p.points, p.contours);
                poly.setTolerance(p.m, 0.1);
                shapePath(b, r, &poly);
                ras.addPoly(&poly, p.m);
            },
        }
    }
    fn shapePath(b: *const Box, r: Rect, poly: *v.Poly) void {
        switch (b.style.clip_path) {
            .circle, .ellipse => {
                const c = circle(b, r);
                poly.ellipse(.{ .x = c[0], .y = c[1] }, c[2], c[3]);
            },
            .polygon => |l| {
                for (l, 0..) |q, i| {
                    const at_ = v.Pt{ .x = r.x + q[0].or0(r.w), .y = r.y + q[1].or0(r.h) };
                    if (i == 0) poly.moveTo(at_) else poly.lineTo(at_);
                }
                poly.close();
            },
            else => {},
        }
    }
    fn circle(b: *const Box, r: Rect) [4]f32 {
        switch (b.style.clip_path) {
            .circle => |c| {
                const x = c.at[0].or0(r.w);
                const y = c.at[1].or0(r.h);
                const k = if (c.r) |l| l.or0(@sqrt((r.w * r.w + r.h * r.h) / 2)) else @min(@min(x, r.w - x), @min(y, r.h - y));
                return .{ r.x + x, r.y + y, k, k };
            },
            .ellipse => |c| return .{ r.x + c.at[0].or0(r.w), r.y + c.at[1].or0(r.h), c.r[0].or0(r.w), c.r[1].or0(r.h) },
            else => return @splat(0),
        }
    }
    fn inShape(b: *const Box, q: v.Pt) bool {
        const r = borderRect(b);
        switch (b.style.clip_path) {
            .none => return true,
            .inset => |c| return q.x >= r.x + c.d[3].or0(r.w) and q.x < r.x + r.w - c.d[1].or0(r.w) and q.y >= r.y + c.d[0].or0(r.h) and q.y < r.y + r.h - c.d[2].or0(r.h),
            .circle, .ellipse => {
                const c = circle(b, r);
                const dx = (q.x - c[0]) / @max(0.001, c[2]);
                const dy = (q.y - c[1]) / @max(0.001, c[3]);
                return dx * dx + dy * dy <= 1;
            },
            .polygon => |l| {
                var in = false;
                for (l, 0..) |a, i| {
                    const z = l[(i + 1) % l.len];
                    const ax = r.x + a[0].or0(r.w);
                    const ay = r.y + a[1].or0(r.h);
                    const zx = r.x + z[0].or0(r.w);
                    const zy = r.y + z[1].or0(r.h);
                    if ((ay > q.y) != (zy > q.y) and q.x < (zx - ax) * (q.y - ay) / (zy - ay) + ax) in = !in;
                }
                return in;
            },
        }
    }
    /// What lies behind a box, changed (backdrop-filter).
    fn behind(p: *Paint, b: *Box) Oom!void {
        const r = borderRect(b);
        const reg = try p.clipFor(b);
        const area = reg.r.meet(IRect.around(v.Rect.xywh(r.x, r.y, r.w, r.h).transform(p.m))).meet(p.canvas.bounds());
        if (area.empty()) return;
        const m = try p.newMask(area);
        var ras = v.Raster.init(p.text.edges);
        p.roundRect(&ras, r, radii(b, r.w, r.h), false);
        var mw = v.MaskWriter{ .mask = m };
        ras.fill(.nonzero, area, p.text.acc, &mw);
        if (reg.mask) |q| meetMask(m, q, area);
        try p.changed(area, b.style.backdrop, m);
    }
    fn changed(p: *Paint, area: IRect, list: []const st.Filter, m: ?*const v.Mask) Oom!void {
        var c = try p.layer(area, p.canvas);
        var y = area.y0;
        const w: usize = @intCast(area.x1 - area.x0);
        while (y < area.y1) : (y += 1) {
            const o = @as(usize, @intCast(y));
            const x = @as(usize, @intCast(area.x0)) * 4;
            @memcpy((c.px + o * c.stride + x)[0 .. w * 4], (p.canvas.px + o * p.canvas.stride + x)[0 .. w * 4]);
        }
        const scale = p.m.meanScale();
        for (list) |f| {
            // (its edge repeats, so that nothing dark comes in)
            try p.filter(&c, area, f, scale);
        }
        v.composite(&p.canvas, &c, 1, m, .normal, area);
    }
    pub fn filter(p: *Paint, c: *v.Canvas, area: IRect, f: st.Filter, scale: f32) Oom!void {
        const x = f.x;
        switch (f.kind) {
            .blur => return blur4(p.a, c.px, c.stride, area, x * scale),
            .shadow => {
                const under = try p.newMask(area);
                const dx: i32 = @intFromFloat(@round(f.shadow.x * scale));
                const dy: i32 = @intFromFloat(@round(f.shadow.y * scale));
                var y = area.y0;
                while (y < area.y1) : (y += 1) {
                    if (y - dy < area.y0 or y - dy >= area.y1) continue;
                    const from = c.px + @as(usize, @intCast(y - dy)) * c.stride;
                    const to = maskRow(under, y);
                    var i = @max(area.x0, area.x0 + dx);
                    while (i < @min(area.x1, area.x1 + dx)) : (i += 1) to[@intCast(i)] = from[@as(usize, @intCast(i - dx)) * 4 + 3];
                }
                try p.blurMask(under, area, f.shadow.blur * scale / 2);
                const keep = p.canvas;
                p.canvas = try p.layer(area, keep);
                p.fillPx(area, f.shadow.color, under);
                v.composite(&p.canvas, c, 1, null, .normal, area);
                c.* = p.canvas;
                p.canvas = keep;
                return;
            },
            else => {},
        }
        // The rest is a matrix on straight colours.
        var m = [3][4]f32{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 } };
        var alpha: f32 = 1;
        const lum = [3]f32{ 0.2126, 0.7152, 0.0722 };
        switch (f.kind) {
            .brightness => for (0..3) |i| {
                m[i][i] = x;
            },
            .contrast => for (0..3) |i| {
                m[i][i] = x;
                m[i][3] = 0.5 - 0.5 * x;
            },
            .invert => for (0..3) |i| {
                m[i][i] = 1 - 2 * x;
                m[i][3] = x;
            },
            .opacity => alpha = x,
            .grayscale, .saturate => {
                const k = if (f.kind == .grayscale) 1 - @min(1, x) else x;
                for (0..3) |i| for (0..3) |j| {
                    m[i][j] = lum[j] * (1 - k) + if (i == j) k else 0;
                };
            },
            .sepia => {
                const s = [3][3]f32{ .{ 0.393, 0.769, 0.189 }, .{ 0.349, 0.686, 0.168 }, .{ 0.272, 0.534, 0.131 } };
                const k = @min(1, x);
                for (0..3) |i| for (0..3) |j| {
                    m[i][j] = s[i][j] * k + if (i == j) 1 - k else 0;
                };
            },
            .hue => {
                const a = x * std.math.pi / 180;
                const co = @cos(a);
                const si = @sin(a);
                const q = [3][3]f32{ .{ -0.213, -0.715, 0.928 }, .{ 0.143, 0.140, -0.283 }, .{ -0.787, 0.715, 0.072 } };
                const l = [3]f32{ 0.213, 0.715, 0.072 };
                for (0..3) |i| for (0..3) |j| {
                    m[i][j] = l[j] + co * ((if (i == j) @as(f32, 1) else 0) - l[j]) + si * q[i][j];
                };
            },
            else => {},
        }
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            const row = c.px + @as(usize, @intCast(y)) * c.stride;
            for (@intCast(area.x0)..@intCast(area.x1)) |i| {
                const q = row + i * 4;
                if (q[3] == 0) continue;
                const a = @as(f32, @floatFromInt(q[3])) / 255;
                const rgb = [3]f32{ @as(f32, @floatFromInt(q[2])) / 255 / a, @as(f32, @floatFromInt(q[1])) / 255 / a, @as(f32, @floatFromInt(q[0])) / 255 / a };
                const b = a * alpha;
                for (0..3) |j| {
                    const z = m[j][0] * rgb[0] + m[j][1] * rgb[1] + m[j][2] * rgb[2] + m[j][3];
                    q[2 - j] = @intFromFloat(std.math.clamp(z, 0, 1) * b * 255 + 0.5);
                }
                q[3] = @intFromFloat(@min(1, b) * 255 + 0.5);
            }
        }
    }
    pub fn blurMask(p: *Paint, m: *v.Mask, area: IRect, sigma: f32) Oom!void {
        return blurN(1, p.a, m.px, m.stride, area, sigma);
    }
};

fn blur4(a: *js.heap.Arena, px: [*]u8, stride: usize, area: IRect, sigma: f32) Oom!void {
    return blurN(4, a, px, stride, area, sigma);
}
/// Three passes of a running mean each way are close to a Gaussian.
fn blurN(comptime n: usize, a: *js.heap.Arena, px: [*]u8, stride: usize, area: IRect, sigma: f32) Oom!void {
    if (sigma < 0.3 or area.empty()) return;
    const w: usize = @intCast(area.x1 - area.x0);
    const h: usize = @intCast(area.y1 - area.y0);
    const d = @max(1, @floor(sigma * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
    const r: usize = @intFromFloat(@max(1, @floor(d / 2)));
    const buf = try a.alloc(u8, @max(w, h) * n * 2);
    for (0..2) |axis| {
        const len = if (axis == 0) w else h;
        const count = if (axis == 0) h else w;
        const step = if (axis == 0) n else stride;
        const other = if (axis == 0) stride else n;
        const base = @intFromPtr(px) +% @as(usize, @intCast(area.y0)) *% stride +% @as(usize, @intCast(area.x0)) * n;
        for (0..count) |i| {
            const line: [*]u8 = @ptrFromInt(base + i * other);
            var from = buf[0 .. len * n];
            var to = buf[buf.len / 2 ..][0 .. len * n];
            var any = false;
            for (0..len) |k| for (0..n) |c| {
                from[k * n + c] = line[k * step + c];
                any = any or from[k * n + c] != 0;
            };
            if (!any) continue;
            for (0..3) |_| {
                for (0..n) |c| {
                    var sum: u32 = 0;
                    for (0..@min(r + 1, len)) |k| sum += from[k * n + c];
                    const m: u32 = @intCast((1 << 22) / (2 * r + 1));
                    // (n = 4: what lies outside is like the edge)
                    const lo: u32 = if (n == 4) from[c] else 0;
                    const hi: u32 = if (n == 4) from[(len - 1) * n + c] else 0;
                    sum += lo * @as(u32, @intCast(r)) + if (r + 1 > len) hi * @as(u32, @intCast(r + 1 - len)) else 0;
                    for (0..len) |k| {
                        to[k * n + c] = @intCast(@min(255, (@as(u64, sum) * m + (1 << 21)) >> 22));
                        sum += if (k + r + 1 < len) from[(k + r + 1) * n + c] else hi;
                        sum -= if (k >= r) from[(k - r) * n + c] else lo;
                    }
                }
                std.mem.swap([]u8, &from, &to);
            }
            for (0..len) |k| for (0..n) |c| {
                line[k * step + c] = from[k * n + c];
            };
        }
    }
}

// ── Small things ────────────────────────────────────────────────────────────

pub fn pre(c: Color) v.Color {
    return v.rgba(c[0], c[1], c[2], c[3]);
}
pub fn bytes(c: v.Color) [4]u8 {
    const V = @Vector(4, f32);
    return @as(@Vector(4, u8), @intFromFloat(@min(@max(c, @as(V, @splat(0))), @as(V, @splat(1))) * @as(V, @splat(255)) + @as(V, @splat(0.5))));
}
pub inline fn mul8(a: u8, b: u8) u8 {
    const t: u32 = @as(u32, a) * b + 128;
    return @intCast((t + (t >> 8)) >> 8);
}
/// A premultiplied pixel over another, with coverage.
pub inline fn over(d: [*]u8, s: [4]u8, cov: u8) void {
    if (cov == 255 and s[3] == 255) {
        d[0..4].* = s;
        return;
    }
    const V = @Vector(4, u32);
    var q: V = @as(@Vector(4, u8), s);
    const half: V = @splat(128);
    const eight: V = @splat(8);
    if (cov != 255) {
        const t = q * @as(V, @splat(cov)) + half;
        q = (t + (t >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8));
    }
    _ = eight;
    const b: V = @as(@Vector(4, u8), d[0..4].*);
    const t = b * @as(V, @splat(255 - q[3])) + half;
    const o = q + ((t + (t >> @as(@Vector(4, u5), @splat(8)))) >> @as(@Vector(4, u5), @splat(8)));
    d[0..4].* = @as(@Vector(4, u8), @intCast(@min(o, @as(V, @splat(255)))));
}
fn sample(im: *const v.Image, x: f32, y: f32) [4]u8 {
    const at = struct {
        fn f(i: *const v.Image, a: i32, b: i32) @Vector(4, f32) {
            const cx: usize = @intCast(std.math.clamp(a, 0, @as(i32, @intCast(i.w)) - 1));
            const cy: usize = @intCast(std.math.clamp(b, 0, @as(i32, @intCast(i.h)) - 1));
            const q: @Vector(4, u8) = i.px[cy * i.stride + cx * 4 ..][0..4].*;
            return @floatFromInt(q);
        }
    }.f;
    if (im.nearest) return @as(@Vector(4, u8), @intFromFloat(at(im, @intFromFloat(@floor(x)), @intFromFloat(@floor(y)))));
    const fx = std.math.clamp(x - 0.5, -1e6, 1e6);
    const fy = std.math.clamp(y - 0.5, -1e6, 1e6);
    const ix: i32 = @intFromFloat(@floor(fx));
    const iy: i32 = @intFromFloat(@floor(fy));
    const tx: @Vector(4, f32) = @splat(fx - @floor(fx));
    const ty: @Vector(4, f32) = @splat(fy - @floor(fy));
    const a = at(im, ix, iy);
    const b = at(im, ix + 1, iy);
    const c = at(im, ix, iy + 1);
    const d = at(im, ix + 1, iy + 1);
    const t = a + (b - a) * tx;
    const u = c + (d - c) * tx;
    return @as(@Vector(4, u8), @intFromFloat(t + (u - t) * ty + @as(@Vector(4, f32), @splat(0.5))));
}
fn round(x: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(x, -1e6, 1e6)));
}
fn shrink(r: Rect, e: [4]f32) Rect {
    return .{ .x = r.x + e[3], .y = r.y + e[0], .w = @max(0, r.w - e[1] - e[3]), .h = @max(0, r.h - e[0] - e[2]) };
}
fn grow(r: Rect, d: f32) v.Rect {
    return v.Rect.xywh(r.x - d, r.y - d, r.w + 2 * d, r.h + 2 * d);
}
fn darker(c: Color) Color {
    if (c[0] + c[1] + c[2] < 0.3) return .{ 0.3, 0.3, 0.3, c[3] };
    return .{ c[0] * 0.66, c[1] * 0.66, c[2] * 0.66, c[3] };
}
/// The corners' radii in pixels: top left, top right, bottom right, bottom
/// left; together never more than a side.
pub fn radii(b: *const Box, w: f32, h: f32) [4][2]f32 {
    var r: [4][2]f32 = undefined;
    for (b.style.radius, &r) |q, *o| o.* = .{ @max(0, q[0].or0(w)), @max(0, q[1].or0(h)) };
    return fitted(r, w, h);
}
fn fitted(r0: [4][2]f32, w: f32, h: f32) [4][2]f32 {
    var r = r0;
    var k: f32 = 1;
    const sides = [4][2]f32{ .{ r[0][0] + r[1][0], w }, .{ r[1][1] + r[2][1], h }, .{ r[2][0] + r[3][0], w }, .{ r[3][1] + r[0][1], h } };
    for (sides) |q| if (q[0] > q[1] and q[0] > 0) {
        k = @min(k, @max(0, q[1]) / q[0]);
    };
    if (k < 1) for (&r) |*q| {
        q[0] *= k;
        q[1] *= k;
    };
    return r;
}
fn inset(r: [4][2]f32, e: [4]f32) [4][2]f32 {
    return .{
        .{ @max(0, r[0][0] - e[3]), @max(0, r[0][1] - e[0]) },
        .{ @max(0, r[1][0] - e[1]), @max(0, r[1][1] - e[0]) },
        .{ @max(0, r[2][0] - e[1]), @max(0, r[2][1] - e[2]) },
        .{ @max(0, r[3][0] - e[3]), @max(0, r[3][1] - e[2]) },
    };
}
