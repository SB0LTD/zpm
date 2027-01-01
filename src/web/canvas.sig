//! <canvas> and what a script draws on it in two dimensions.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const svg = @import("svg");
const png = @import("png_encode");
const page = @import("page.sig");
const dom = @import("dom.sig");
const st = @import("style.sig");
const css = @import("css.sig");
const boxes = @import("boxes.sig");
const layout = @import("layout.sig");
const paint = @import("paint.sig");
const tone = @import("tone.sig");
const emoji = @import("emoji.sig");
const Page = page.Page;
const Media = page.Media;
const Node = dom.Node;
const Vm = js.Vm;
const Value = js.Value;
const Object = js.Object;
const Error = js.Error;
const Mat = v.Mat;
const Pt = v.Pt;
const IRect = v.IRect;
const Oom = boxes.Oom;
const arg = js.builtins.arg;

const Op = enum { source_over, source_in, source_out, source_atop, destination_over, destination_in, destination_out, destination_atop, lighter, copy, xor, multiply, screen, overlay, darken, lighten, color_dodge, color_burn, hard_light, soft_light, difference, exclusion, hue, saturation, color, luminosity };
const Base = enum { alphabetic, top, hanging, middle, ideographic, bottom };
const Side = enum { start, end, left, right, center };
const State = struct {
    m: Mat = .{},
    fill: Value,
    stroke: Value,
    fill_c: st.Color = st.black,
    stroke_c: st.Color = st.black,
    width: f32 = 1,
    cap: v.Cap = .butt,
    join: v.Join = .miter,
    miter: f32 = 10,
    dash: [16]f32 = undefined,
    n_dash: usize = 0,
    dash_at: f32 = 0,
    alpha: f32 = 1,
    op: Op = .source_over,
    shadow: st.Color = st.clear,
    blur: f32 = 0,
    sx: f32 = 0,
    sy: f32 = 0,
    font: Value,
    style: st.Style = .{ .size = 10, .family = "sans-serif", .white = .pre, .@"align" = .left, .display = .block },
    side: Side = .start,
    base: Base = .alphabetic,
    smooth: bool = true,
    filters: [6]st.Filter = undefined,
    n_filters: usize = 0,
    /// As it was written; a string.
    filter: Value,
    clip: IRect = .{},
    mask: ?*v.Mask = null,
};
const Core = struct {
    states: js.heap.List(State) = .{},
    path: Path = .{},
    blank: bool = false,
    fn s(c: *Core) *State {
        return &c.states.items[c.states.n - 1];
    }
};
/// Its first field makes it a script's object.
const Ctx = extern struct { obj: Object, node: *Node, c: *Core };

pub fn trace(vm: *Vm, o: *Object) void {
    const x: *Ctx = @ptrCast(@alignCast(o));
    vm.markPtr(@as(?*Node, x.node));
    for (x.c.states.slice()) |*s| {
        vm.markValue(s.fill);
        vm.markValue(s.stroke);
        vm.markValue(s.font);
        vm.markValue(s.filter);
    }
}

// ── The canvas ──────────────────────────────────────────────────────────────

/// Gives it pixels of the size that its attributes say, all clear.
pub fn reset(p: *Page, n: *Node) Error!void {
    if (n.extra == null and n.notes.isUndef()) return;
    const m = try mediaOf(p, n);
    const w: u32 = @intFromFloat(std.math.clamp(n.attrNum("width") orelse 300, 0, 16384));
    const h: u32 = @intFromFloat(std.math.clamp(n.attrNum("height") orelse 150, 0, 16384));
    const need = @as(usize, w) * h * 4;
    if (need > 1 << 28) return p.vm.throw(.RangeError, "This canvas is too large", .{});
    if (m.px.len < need or m.px.len > need * 4 + 65536) {
        if (m.px.len > 0) _ = p.pixels.add(&p.mem, m.px) catch return p.vm.outOfMemory();
        m.px = p.pixelRoom(need) catch return p.vm.outOfMemory();
    }
    m.w = w;
    m.h = h;
    m.nat_w = @floatFromInt(w);
    m.nat_h = @floatFromInt(h);
    @memset(m.px[0..need], 0);
    if (n.notes.object()) |o| {
        const c = @as(*Ctx, @ptrCast(@alignCast(o))).c;
        c.states.n = 1;
        c.states.items[0] = try fresh(&p.vm, m);
        c.path.clear();
    }
    p.doc.soil(.layout);
}
fn fresh(vm: *Vm, m: *const Media) Error!State {
    const black = try vm.key("#000000");
    return .{ .fill = black, .stroke = black, .font = try vm.key("10px sans-serif"), .filter = try vm.key("none"), .clip = IRect.wh(m.w, m.h) };
}
fn mediaOf(p: *Page, n: *Node) Error!*Media {
    if (n.extra) |x| return @ptrCast(@alignCast(x));
    const m = &(p.mem.alloc(Media, 1) catch return p.vm.outOfMemory())[0];
    m.* = .{ .kind = .canvas, .state = .ready };
    n.extra = m;
    return m;
}
pub fn context(vm: *Vm, _: Value, a: []const Value) Error!Value {
    const p = Page.of(vm);
    const n = Node.from(arg(a, 0)) orelse return Value.nil;
    if (n.notes.isObject()) return n.notes;
    const c = &(p.mem.alloc(Core, 1) catch return vm.outOfMemory())[0];
    c.* = .{};
    const first = try fresh(vm, &.{});
    _ = c.states.add(&p.mem, first) catch return vm.outOfMemory();
    const o: *Ctx = @ptrCast(@alignCast(try vm.alloc(.object, @sizeOf(Ctx))));
    o.obj.class = .host;
    o.obj.proto = arg(a, 1).asObj();
    o.node = n;
    o.c = c;
    n.notes = Value.obj(&o.obj);
    try js.object.set(vm, &o.obj, try vm.key("canvas"), n.value(), .{ .writable = false });
    try reset(p, n);
    return n.notes;
}
fn of(vm: *Vm, this: Value) Error!*Ctx {
    if (this.object()) |o| if (o.class == .host and !o.flags.host and !o.flags.exotic) return @ptrCast(@alignCast(o));
    return vm.throw(.TypeError, "Illegal invocation: this is not a canvas context", .{});
}

/// A canvas at work: where it draws and what with.
const Work = struct {
    p: *Page,
    vm: *Vm,
    n: *Node,
    c: *Core,
    s: *State,
    m: *Media,
    cv: v.Canvas,
    mark: usize,
    old: struct { a: *js.heap.Arena, canvas: v.Canvas, m: Mat },

    fn open(vm: *Vm, this: Value) Error!Work {
        const x = try of(vm, this);
        const p = Page.of(vm);
        const m = try mediaOf(p, x.node);
        const w = Work{ .p = p, .vm = vm, .n = x.node, .c = x.c, .s = x.c.s(), .m = m, .cv = v.Canvas.init(m.px, m.w, m.h, @as(usize, m.w) * 4), .mark = p.work.used, .old = .{ .a = p.paint.a, .canvas = p.paint.canvas, .m = p.paint.m } };
        p.paint.a = &p.work;
        p.paint.canvas = w.cv;
        p.paint.m = w.s.m;
        return w;
    }
    fn close(w: *Work) void {
        w.p.paint.a = w.old.a;
        w.p.paint.canvas = w.old.canvas;
        w.p.paint.m = w.old.m;
        w.p.work.used = w.mark;
        w.p.doc.soil(.paint);
    }
    fn region(w: *const Work) paint.Region {
        return .{ .r = w.s.clip, .mask = w.s.mask };
    }
    fn edges(w: *Work) Error![]v.Edge {
        if (w.p.canvas_edges.len == 0) w.p.canvas_edges = w.p.mem.alloc(v.Edge, 1 << 17) catch return w.vm.outOfMemory();
        return w.p.canvas_edges;
    }
};

// ── Paths ───────────────────────────────────────────────────────────────────

const Path = struct {
    /// In pixels: a path keeps the transform it was made with.
    poly: v.Poly = v.Poly.init(&.{}, &.{}),
    /// Where the last command ended, in the script's own units.
    at: Pt = .{},
    begun: bool = false,

    fn clear(q: *Path) void {
        q.poly.reset();
        q.begun = false;
    }
    fn move(q: *Path, x: Pt) void {
        q.poly.moveTo(x);
        q.begun = true;
    }
    fn room(q: *Path, a: *js.heap.Arena, more: usize) Oom!void {
        if (q.poly.npts + more > q.poly.pts.len) q.poly.pts = try a.grow(Pt, q.poly.pts, @max(512, (q.poly.pts.len + more) * 2));
        if (q.poly.ncont + 4 > q.poly.contours.len) q.poly.contours = try a.grow(v.Contour, q.poly.contours, @max(32, q.poly.contours.len * 2));
        q.poly.tol = 0.1;
    }
    fn line(q: *Path, m: Mat, x: f32, y: f32) void {
        if (!q.begun) q.move(m.apply(.{ .x = x, .y = y })) else q.poly.lineTo(m.apply(.{ .x = x, .y = y }));
        q.at = .{ .x = x, .y = y };
    }
    fn arc(q: *Path, m: Mat, cx: f32, cy: f32, rx: f32, ry: f32, turn_: f32, a0: f32, a1: f32, back: bool) void {
        const full = 2 * std.math.pi;
        var d = a1 - a0;
        if (!back) {
            d = if (d >= full) full else @mod(d, full);
        } else d = if (d <= -full) -full else -@mod(-d, full);
        const n: u32 = @intFromFloat(std.math.clamp(@ceil(@abs(d) * @sqrt(@max(rx, ry) * m.maxScale() + 1) * 1.6), 1, 400));
        const c = @cos(turn_);
        const s = @sin(turn_);
        for (0..n + 1) |i| {
            const t = a0 + d * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const x = rx * @cos(t);
            const y = ry * @sin(t);
            q.line(m, cx + c * x - s * y, cy + s * x + c * y);
        }
    }
    const Cmd = enum { moveTo, lineTo, quadraticCurveTo, bezierCurveTo, arc, arcTo, ellipse, rect, roundRect, closePath };
    fn add(q: *Path, a: *js.heap.Arena, m: Mat, how: Cmd, f: []const f32) Oom!void {
        try q.room(a, 900);
        for (f) |x| if (!std.math.isFinite(x)) return;
        const need: usize = switch (how) {
            .moveTo, .lineTo => 2,
            .quadraticCurveTo, .rect, .roundRect => 4,
            .bezierCurveTo => 6,
            .arc, .arcTo => 5,
            .ellipse => 7,
            .closePath => 0,
        };
        if (f.len < need) return;
        switch (how) {
            .moveTo => {
                q.move(m.apply(.{ .x = f[0], .y = f[1] }));
                q.at = .{ .x = f[0], .y = f[1] };
            },
            .lineTo => q.line(m, f[0], f[1]),
            .quadraticCurveTo => {
                if (!q.begun) q.line(m, f[0], f[1]);
                q.poly.quadTo(m.apply(.{ .x = f[0], .y = f[1] }), m.apply(.{ .x = f[2], .y = f[3] }));
                q.at = .{ .x = f[2], .y = f[3] };
            },
            .bezierCurveTo => {
                if (!q.begun) q.line(m, f[0], f[1]);
                q.poly.cubicTo(m.apply(.{ .x = f[0], .y = f[1] }), m.apply(.{ .x = f[2], .y = f[3] }), m.apply(.{ .x = f[4], .y = f[5] }));
                q.at = .{ .x = f[4], .y = f[5] };
            },
            .arc => q.arc(m, f[0], f[1], @max(0, f[2]), @max(0, f[2]), 0, f[3], f[4], f.len > 5 and f[5] != 0),
            .ellipse => q.arc(m, f[0], f[1], @max(0, f[2]), @max(0, f[3]), f[4], f[5], f[6], f.len > 7 and f[7] != 0),
            .arcTo => {
                const p1 = Pt{ .x = f[0], .y = f[1] };
                const p2 = Pt{ .x = f[2], .y = f[3] };
                if (!q.begun) q.line(m, p1.x, p1.y);
                const d0 = q.at.sub(p1);
                const d1 = p2.sub(p1);
                const cross = d0.cross(d1);
                if (d0.len() < 1e-6 or d1.len() < 1e-6 or @abs(cross) < 1e-6 or f[4] <= 0) return q.line(m, p1.x, p1.y);
                const a0 = d0.scale(1 / d0.len());
                const a1 = d1.scale(1 / d1.len());
                const half = std.math.acos(std.math.clamp(a0.dot(a1), -1, 1)) / 2;
                const t = f[4] / @tan(half);
                const mid = a0.add(a1);
                const c = p1.add(mid.scale(f[4] / @sin(half) / mid.len()));
                const s0 = p1.add(a0.scale(t)).sub(c);
                const s1 = p1.add(a1.scale(t)).sub(c);
                q.arc(m, c.x, c.y, f[4], f[4], 0, std.math.atan2(s0.y, s0.x), std.math.atan2(s1.y, s1.x), cross > 0);
            },
            .rect => {
                const x = f[0];
                const y = f[1];
                q.move(m.apply(.{ .x = x, .y = y }));
                q.poly.lineTo(m.apply(.{ .x = x + f[2], .y = y }));
                q.poly.lineTo(m.apply(.{ .x = x + f[2], .y = y + f[3] }));
                q.poly.lineTo(m.apply(.{ .x = x, .y = y + f[3] }));
                q.poly.close();
                q.at = .{ .x = x, .y = y };
            },
            .roundRect => {
                var r: [4]f32 = @splat(0);
                const l = f[4..];
                if (l.len == 1) r = @splat(l[0]) else if (l.len == 2) r = .{ l[0], l[1], l[0], l[1] } else if (l.len == 3) r = .{ l[0], l[1], l[2], l[1] } else if (l.len >= 4) r = l[0..4].*;
                const x = @min(f[0], f[0] + f[2]);
                const y = @min(f[1], f[1] + f[3]);
                const w = @abs(f[2]);
                const h = @abs(f[3]);
                var k: f32 = 1;
                for ([_][3]f32{ .{ r[0], r[1], w }, .{ r[1], r[2], h }, .{ r[2], r[3], w }, .{ r[3], r[0], h } }) |z| {
                    if (z[0] + z[1] > z[2] and z[0] + z[1] > 0) k = @min(k, z[2] / (z[0] + z[1]));
                }
                for (&r) |*z| z.* = @max(0, z.*) * k;
                const pi = std.math.pi;
                q.move(m.apply(.{ .x = x + r[0], .y = y }));
                q.arc(m, x + w - r[1], y + r[1], r[1], r[1], 0, -pi / 2.0, 0, false);
                q.arc(m, x + w - r[2], y + h - r[2], r[2], r[2], 0, 0, pi / 2.0, false);
                q.arc(m, x + r[3], y + h - r[3], r[3], r[3], 0, pi / 2.0, pi, false);
                q.arc(m, x + r[0], y + r[0], r[0], r[0], 0, pi, 1.5 * pi, false);
                q.poly.close();
                q.at = .{ .x = x, .y = y };
            },
            .closePath => {
                q.poly.close();
                if (q.begun) q.move(q.poly.start);
            },
        }
    }
};
fn floats(vm: *Vm, a: []const Value, out: []f32) Error![]f32 {
    var n: usize = 0;
    for (a) |x| {
        if (n == out.len) break;
        if (x.as(.array)) |l| {
            for (0..l.d.array.used) |i| if (n < out.len) {
                out[n] = @floatCast(try vm.toNumber(js.object.itemsOf(l)[i]));
                n += 1;
            };
            continue;
        }
        out[n] = @floatCast(try vm.toNumber(x));
        n += 1;
    }
    return out[0..n];
}
fn command(vm: *Vm, this: Value, a: []const Value) Error!Value {
    const x = try of(vm, this);
    var b: [12]f32 = undefined;
    x.c.path.add(&Page.of(vm).mem, x.c.s().m, @enumFromInt(vm.callee.d.native.magic), try floats(vm, a, &b)) catch return vm.outOfMemory();
    return Value.undef;
}
/// What a Path2D has noted down, through a transform.
fn replay(w: *Work, o: *Object, m: Mat, q: *Path, depth: u32) Error!void {
    const vm = w.vm;
    const l = (try vm.getName(Value.obj(o), "l")).as(.array) orelse return;
    if (depth > 20) return;
    for (0..l.d.array.used) |i| {
        const c = js.object.itemsOf(l)[i].as(.array) orelse continue;
        const all = js.object.itemsOf(c);
        if (all.len == 0 or !all[0].isString()) continue;
        const name = all[0].asStr().chars();
        if (name.is("d")) {
            const s = try vm.toFlat(all[1]);
            const t = js.strings.toUtf8(s.chars(), w.p.work.alloc(u8, s.len * 3) catch return vm.outOfMemory());
            var poly = v.Poly.init(w.p.work.alloc(Pt, 1024 + t.len * 12) catch return vm.outOfMemory(), w.p.work.alloc(v.Contour, 64 + t.len / 2) catch return vm.outOfMemory());
            poly.setTolerance(m, 0.1);
            svg.syntax.pathData(t, &poly);
            q.room(&w.p.work, poly.npts + 8) catch return vm.outOfMemory();
            for (0..poly.ncont) |k| {
                q.room(&w.p.work, 8) catch return vm.outOfMemory();
                const pts = poly.contour(k);
                for (pts, 0..) |z, j| if (j == 0) q.move(m.apply(z)) else q.poly.lineTo(m.apply(z));
                if (poly.contours[k].closed) q.poly.close();
                if (pts.len > 0) q.at = pts[pts.len - 1];
            }
        } else if (name.is("p")) {
            var k = m;
            if (all.len > 2) if (all[2].as(.array)) |t| {
                k = m.mul(try matOf(vm, js.object.itemsOf(t)));
            };
            if (all[1].object()) |z| try replay(w, z, k, q, depth + 1);
        } else inline for (@typeInfo(Path.Cmd).@"enum".field_names, 0..) |f, k| if (name.is(f)) {
            var b: [12]f32 = undefined;
            q.add(&w.p.work, m, @enumFromInt(k), try floats(vm, all[1..], &b)) catch return vm.outOfMemory();
        };
    }
}
fn matOf(vm: *Vm, l: []const Value) Error!Mat {
    var b: [6]f32 = .{ 1, 0, 0, 1, 0, 0 };
    _ = try floats(vm, l, &b);
    return .{ .a = b[0], .b = b[1], .c = b[2], .d = b[3], .e = b[4], .f = b[5] };
}

// ── Painting ────────────────────────────────────────────────────────────────

/// A colour for a fill or stroke, a gradient or a pattern.
pub const Source = union(enum) { paint: v.Paint, conic: Conic, tile: Tile };
pub const Conic = struct {
    g: *v.Gradient,
    inv: Mat,
    from: f32,
    cv: *v.Canvas,
    mask: ?*const v.Mask,
    opacity: f32,
    mode: v.Blend,
    pub fn span(q: *Conic, y: i32, x0: i32, cov: []const f32) void {
        for (cov, 0..) |c, i| {
            const x = x0 + @as(i32, @intCast(i));
            const t = q.inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
            const k = @mod((std.math.atan2(t.y, t.x) - q.from) / (2 * std.math.pi), 1);
            dot(q.cv, x, y, q.g.lut[@intFromFloat(k * 255)], c * q.opacity, q.mask, q.mode);
        }
    }
};
pub const Tile = struct {
    m: *const Media,
    inv: Mat,
    again: [2]bool,
    cv: *v.Canvas,
    mask: ?*const v.Mask,
    opacity: f32,
    mode: v.Blend,
    pub fn span(q: *Tile, y: i32, x0: i32, cov: []const f32) void {
        const w: f32 = @floatFromInt(q.m.w);
        const h: f32 = @floatFromInt(q.m.h);
        for (cov, 0..) |c, i| {
            const x = x0 + @as(i32, @intCast(i));
            const t = q.inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
            if ((!q.again[0] and (t.x < 0 or t.x >= w)) or (!q.again[1] and (t.y < 0 or t.y >= h))) continue;
            const u: usize = @intFromFloat(@min(w - 1, @mod(t.x, w)));
            const r: usize = @intFromFloat(@min(h - 1, @mod(t.y, h)));
            const b: v.Color = @floatFromInt(@as(@Vector(4, u8), q.m.px[(r * q.m.w + u) * 4 ..][0..4].*));
            var k = b / @as(v.Color, @splat(255));
            if (q.m.kind == .picture) k = .{ k[2] * k[3], k[1] * k[3], k[0] * k[3], k[3] };
            dot(q.cv, x, y, k, c * q.opacity, q.mask, q.mode);
        }
    }
};
fn dot(cv: *v.Canvas, x: i32, y: i32, c: v.Color, a0: f32, mask: ?*const v.Mask, mode: v.Blend) void {
    if (x < 0 or y < 0 or x >= cv.w or y >= cv.h) return;
    var a = a0;
    if (mask) |m| a *= @as(f32, @floatFromInt(m.px[@as(usize, @intCast(y)) * m.stride + @as(usize, @intCast(x))])) / 255;
    if (a <= 0) return;
    const px = cv.px + @as(usize, @intCast(y)) * cv.stride + @as(usize, @intCast(x)) * 4;
    const d = @as(v.Color, @floatFromInt(@as(@Vector(4, u8), px[0..4].*))) / @as(v.Color, @splat(255));
    px[0..4].* = paint.bytes(v.paint.blend(d, c * @as(v.Color, @splat(a)), mode));
}
fn sourceOf(w: *Work, x: Value, color: st.Color) Error!?Source {
    const vm = w.vm;
    const p = w.p;
    const o = x.object() orelse return .{ .paint = .{ .solid = paint.pre(color) } };
    const g = (try vm.getName(x, "g")).as(.array);
    if (g) |l| {
        var f: [8]f32 = undefined;
        const n = try floats(vm, js.object.itemsOf(l), &f);
        const q = &(p.work.alloc(v.Gradient, 1) catch return vm.outOfMemory())[0];
        q.* = .{};
        const s = (try vm.getName(x, "s")).as(.array) orelse return null;
        const k = s.d.array.used / 2;
        if (k == 0) return null;
        const stops = p.work.alloc(v.Stop, k) catch return vm.outOfMemory();
        for (stops, 0..) |*t, i| {
            const c = try colorOf(vm, js.object.itemsOf(s)[i * 2 + 1]) orelse st.black;
            t.* = .{ .offset = @floatCast(try vm.toNumber(js.object.itemsOf(s)[i * 2])), .r = c[0], .g = c[1], .b = c[2], .a = c[3] };
        }
        std.mem.sort(v.Stop, stops, {}, struct {
            fn f_(_: void, a: v.Stop, b: v.Stop) bool {
                return a.offset < b.offset;
            }
        }.f_);
        if (f[0] == 0 and n.len >= 5) {
            if (!q.linear(.{ .x = f[1], .y = f[2] }, .{ .x = f[3], .y = f[4] }, w.s.m)) return null;
        } else if (f[0] == 1 and n.len >= 7) {
            var stops2 = stops;
            var r0 = f[3];
            var r1 = f[6];
            var c0 = Pt{ .x = f[1], .y = f[2] };
            var c1 = Pt{ .x = f[4], .y = f[5] };
            if (r0 > r1) {
                // From the outer circle to the inner one
                std.mem.swap(f32, &r0, &r1);
                std.mem.swap(Pt, &c0, &c1);
                std.mem.reverse(v.Stop, stops2);
                for (stops2) |*t| t.offset = 1 - t.offset;
            }
            _ = &stops2;
            if (!q.radial(c1, r1, c0, r0, w.s.m)) return null;
        } else if (n.len >= 4) {
            q.setStops(stops, 1);
            const inv = w.s.m.mul(Mat.translate(f[2], f[3])).invert() orelse return null;
            return .{ .conic = .{ .g = q, .inv = inv, .from = f[1], .cv = undefined, .mask = null, .opacity = 1, .mode = .normal } };
        } else return null;
        q.setStops(stops, 1);
        return .{ .paint = .{ .gradient = q } };
    }
    _ = o;
    const n = Node.from(try vm.getName(x, "i")) orelse return null;
    const m: *Media = @ptrCast(@alignCast(n.extra orelse return null));
    if (m.state != .ready or m.w == 0 or m.h == 0) return null;
    const r = (try vm.toFlat(try vm.getName(x, "r"))).chars();
    var t = w.s.m;
    if ((try vm.getName(x, "m")).as(.array)) |l| t = t.mul(try matOf(vm, js.object.itemsOf(l)));
    return .{ .tile = .{ .m = m, .inv = t.invert() orelse return null, .again = .{ r.is("repeat") or r.is("repeat-x"), r.is("repeat") or r.is("repeat-y") }, .cv = undefined, .mask = null, .opacity = 1, .mode = .normal } };
}
fn colorOf(vm: *Vm, x: Value) Error!?st.Color {
    var b: [400]u8 = undefined;
    const s = try js.strings.flat(vm, try vm.toFlat(x));
    if (s.len > 130) return null;
    return st.color(js.strings.toUtf8(s.chars(), &b), &.{ .a = &Page.of(vm).work });
}
fn blendOf(op: Op) ?v.Blend {
    return switch (op) {
        .source_over => .normal,
        .destination_out => .dst_out,
        .lighter => .plus,
        inline .multiply, .screen, .overlay, .darken, .lighten, .color_dodge, .color_burn, .hard_light, .soft_light, .difference, .exclusion => |x| @field(v.Blend, @tagName(x)),
        else => null,
    };
}
/// Draws by `f` right on the canvas, or by way of a layer for what mixes in
/// other ways; its shadow before.
fn draw(w: *Work, ctx: anytype, f: fn (@TypeOf(ctx), *Work, *v.Canvas, paint.Region, f32, v.Blend) Error!void) Error!void {
    const s = w.s;
    if (s.n_filters == 0) return drawn(w, ctx, f);
    if (w.region().r.empty()) return;
    const all = w.cv.bounds();
    const q = &w.p.paint;
    var l = q.layer(all, w.cv) catch return w.vm.outOfMemory();
    try f(ctx, w, &l, .{ .r = all }, 1, .normal);
    for (s.filters[0..s.n_filters]) |x| q.filter(&l, all, x, 1) catch return w.vm.outOfMemory();
    return drawn(w, &l, struct {
        fn put(c: *v.Canvas, _: *Work, cv: *v.Canvas, reg: paint.Region, a: f32, mode: v.Blend) Error!void {
            v.composite(cv, c, a, reg.mask, mode, reg.r);
        }
    }.put);
}
fn drawn(w: *Work, ctx: anytype, f: fn (@TypeOf(ctx), *Work, *v.Canvas, paint.Region, f32, v.Blend) Error!void) Error!void {
    const s = w.s;
    const reg = w.region();
    if (reg.r.empty()) return;
    const mode = blendOf(s.op);
    if (s.shadow[3] > 0 and (s.blur > 0 or s.sx != 0 or s.sy != 0)) try shade(w, ctx, f);
    if (mode) |b| {
        try f(ctx, w, &w.cv, reg, s.alpha, b);
        return;
    }
    const all = w.cv.bounds();
    var l = w.p.paint.layer(all, w.cv) catch return w.vm.outOfMemory();
    try f(ctx, w, &l, .{ .r = all }, s.alpha, .normal);
    if (std.meta.stringToEnum(st.Tone, @tagName(s.op))) |t| tone.lay(&w.cv, &l, 1, reg.mask, t, reg.r) else mix(w, &l, s.op, reg);
}
/// The ways to join two pictures that reach where nothing is drawn.
fn mix(w: *Work, l: *const v.Canvas, op: Op, reg: paint.Region) void {
    const r = reg.r.meet(w.cv.bounds());
    if (r.empty()) return;
    for (@intCast(r.y0)..@intCast(r.y1)) |y| {
        const d = w.cv.px + y * w.cv.stride;
        const s = l.px + y * l.stride;
        for (@intCast(r.x0)..@intCast(r.x1)) |x| {
            const a = d[x * 4 ..][0..4];
            const b = s[x * 4 ..][0..4].*;
            const da: u32 = a[3];
            const sa: u32 = b[3];
            const fs: u32, const fd: u32 = switch (op) {
                .copy => .{ 255, 0 },
                .source_in => .{ da, 0 },
                .source_out => .{ 255 - da, 0 },
                .source_atop => .{ da, 255 - sa },
                .destination_over => .{ 255 - da, 255 },
                .destination_in => .{ 0, sa },
                .destination_atop => .{ 255 - da, sa },
                .xor => .{ 255 - da, 255 - sa },
                else => .{ 255, 255 - sa },
            };
            const k: u32 = if (reg.mask) |m| m.px[y * m.stride + x] else 255;
            for (a, b) |*i, j| {
                const o = @min(255, (@as(u32, j) * fs + @as(u32, i.*) * fd + 127) / 255);
                i.* = @intCast((o * k + @as(u32, i.*) * (255 - k) + 127) / 255);
            }
        }
    }
}
fn shade(w: *Work, ctx: anytype, f: fn (@TypeOf(ctx), *Work, *v.Canvas, paint.Region, f32, v.Blend) Error!void) Error!void {
    const s = w.s;
    const p = &w.p.paint;
    const mark = w.p.work.used;
    defer w.p.work.used = mark;
    const all = w.cv.bounds();
    var l = p.layer(all, w.cv) catch return w.vm.outOfMemory();
    try f(ctx, w, &l, .{ .r = all }, s.alpha, .normal);
    const m = p.newMask(all) catch return w.vm.outOfMemory();
    const dx: i32 = @intFromFloat(std.math.clamp(@round(s.sx), -1e5, 1e5));
    const dy: i32 = @intFromFloat(std.math.clamp(@round(s.sy), -1e5, 1e5));
    var area = IRect{ .x0 = all.x1, .y0 = all.y1, .x1 = 0, .y1 = 0 };
    for (0..w.cv.h) |y| {
        const ty = @as(i32, @intCast(y)) + dy;
        if (ty < 0 or ty >= w.cv.h) continue;
        for (0..w.cv.w) |x| {
            const a = l.px[y * l.stride + x * 4 + 3];
            const tx = @as(i32, @intCast(x)) + dx;
            if (a == 0 or tx < 0 or tx >= w.cv.w) continue;
            m.px[@as(usize, @intCast(ty)) * m.stride + @as(usize, @intCast(tx))] = a;
            area = .{ .x0 = @min(area.x0, tx), .y0 = @min(area.y0, ty), .x1 = @max(area.x1, tx + 1), .y1 = @max(area.y1, ty + 1) };
        }
    }
    if (area.empty()) return;
    const pad: i32 = @intFromFloat(@min(1000, s.blur * 1.5 + 2));
    area = (IRect{ .x0 = area.x0 - pad, .y0 = area.y0 - pad, .x1 = area.x1 + pad, .y1 = area.y1 + pad }).meet(all);
    p.blurMask(m, area, s.blur / 2) catch return w.vm.outOfMemory();
    const reg = w.region();
    if (reg.mask) |x| paint.Paint.meetMask(m, x, area.meet(reg.r));
    p.fillPx(area.meet(reg.r), s.shadow, m);
}
pub const Shape = struct {
    ras: *v.Raster,
    rule: v.Rule,
    source: Source,
    fn go(q: *Shape, w: *Work, cv: *v.Canvas, reg: paint.Region, a: f32, mode: v.Blend) Error!void {
        q.put(w.p.text.acc, cv, reg, a, mode);
    }
    pub fn put(q: *Shape, acc: []f32, cv: *v.Canvas, reg: paint.Region, a: f32, mode: v.Blend) void {
        switch (q.source) {
            .paint => |x| {
                var pt = v.Painter{ .canvas = cv, .paint = x, .mask = reg.mask, .opacity = a, .mode = mode };
                q.ras.fill(q.rule, reg.r, acc, &pt);
            },
            inline .conic, .tile => |*x| {
                x.cv = cv;
                x.mask = reg.mask;
                x.opacity = a;
                x.mode = mode;
                q.ras.fill(q.rule, reg.r, acc, x);
            },
        }
    }
};
fn fillPath(w: *Work, q: *const v.Poly, rule: v.Rule) Error!void {
    var ras = v.Raster.init(try w.edges());
    ras.addPoly(q, .{});
    var s = Shape{ .ras = &ras, .rule = rule, .source = try sourceOf(w, w.s.fill, w.s.fill_c) orelse return };
    try draw(w, &s, Shape.go);
}
fn outline(w: *Work, q: *const v.Poly, ras: *v.Raster) Error!void {
    const s = w.s;
    const inv = s.m.invert() orelse return;
    const own = w.p.work.alloc(Pt, q.npts) catch return w.vm.outOfMemory();
    for (own, q.pts[0..q.npts]) |*o, x| o.* = inv.apply(x);
    var k = q.*;
    k.pts = own;
    v.stroke(&k, .{ .width = s.width, .cap = s.cap, .join = s.join, .miter_limit = s.miter, .dashes = s.dash[0..s.n_dash], .dash_offset = s.dash_at }, s.m, 0.1, ras);
    if (ras.overflow) w.p.once(.warn, "A path on a canvas is too long and was drawn in part.");
}
fn strokePath(w: *Work, q: *const v.Poly) Error!void {
    var ras = v.Raster.init(try w.edges());
    try outline(w, q, &ras);
    var s = Shape{ .ras = &ras, .rule = .nonzero, .source = try sourceOf(w, w.s.stroke, w.s.stroke_c) orelse return };
    try draw(w, &s, Shape.go);
}
/// The path that a call means: a Path2D, or the one being made. And the rule.
fn pathOf(w: *Work, a: []const Value, own: *Path, rule: *v.Rule) Error!*const v.Poly {
    var i: usize = 0;
    var q: *const v.Poly = &w.c.path.poly;
    if (arg(a, 0).isObject()) {
        try replay(w, a[0].asObj(), w.s.m, own, 0);
        q = &own.poly;
        i = 1;
    }
    if (arg(a, i).isString() and arg(a, i).asStr().chars().is("evenodd")) rule.* = .even_odd;
    return q;
}

const Draw = struct {
    pub fn beginPath(vm: *Vm, this: Value, _: []const Value) Error!Value {
        (try of(vm, this)).c.path.clear();
        return Value.undef;
    }
    pub fn fill(vm: *Vm, this: Value, a: []const Value) Error!Value {
        var w = try Work.open(vm, this);
        defer w.close();
        var own = Path{};
        var rule = v.Rule.nonzero;
        try fillPath(&w, try pathOf(&w, a, &own, &rule), rule);
        return Value.undef;
    }
    pub fn stroke(vm: *Vm, this: Value, a: []const Value) Error!Value {
        var w = try Work.open(vm, this);
        defer w.close();
        var own = Path{};
        var rule = v.Rule.nonzero;
        try strokePath(&w, try pathOf(&w, a, &own, &rule));
        return Value.undef;
    }
    pub fn clip(vm: *Vm, this: Value, a: []const Value) Error!Value {
        var w = try Work.open(vm, this);
        defer w.close();
        var own = Path{};
        var rule = v.Rule.nonzero;
        const q = try pathOf(&w, a, &own, &rule);
        var ras = v.Raster.init(try w.edges());
        ras.addPoly(q, .{});
        const s = w.s;
        const b = ras.bounds();
        const r = s.clip.meet(b);
        // An upright rectangle on whole pixels needs no mask.
        if (q.ncont == 1 and ras.n == 2 and whole(ras.bx0) and whole(ras.by0) and whole(ras.bx1) and whole(ras.by1)) {
            s.clip = r;
            return Value.undef;
        }
        const n = @as(usize, w.m.w) * w.m.h;
        const px = w.p.pixelRoom(n + @sizeOf(v.Mask) + 16) catch return vm.outOfMemory();
        const m: *v.Mask = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(px.ptr) + n, 8));
        m.* = v.Mask.init(px[0..n], w.m.w, w.m.h);
        m.clear(0);
        var k = v.MaskWriter{ .mask = m };
        ras.fill(rule, r, w.p.text.acc, &k);
        if (s.mask) |o| if (!r.empty()) paint.Paint.meetMask(m, o, r);
        s.mask = m;
        s.clip = r;
        return Value.undef;
    }
    pub fn fillRect(vm: *Vm, this: Value, a: []const Value) Error!Value {
        var b: [4]f32 = @splat(0);
        const f = try floats(vm, a, &b);
        if (f.len < 4) return Value.undef;
        var w = try Work.open(vm, this);
        defer w.close();
        const s = w.s;
        if (!s.fill.isObject() and s.op == .source_over and s.shadow[3] == 0 and s.n_filters == 0 and s.m.b == 0 and s.m.c == 0) {
            const t = v.Rect.xywh(b[0], b[1], b[2], b[3]).transform(s.m);
            if (whole(t.x0) and whole(t.y0) and whole(t.x1) and whole(t.y1)) {
                var c = s.fill_c;
                c[3] *= s.alpha;
                w.p.paint.fillPx(s.clip.meet(IRect.around(t)), c, s.mask);
                return Value.undef;
            }
        }
        var own = Path{};
        own.add(&w.p.work, s.m, .rect, &b) catch return vm.outOfMemory();
        try fillPath(&w, &own.poly, .nonzero);
        return Value.undef;
    }
    pub fn strokeRect(vm: *Vm, this: Value, a: []const Value) Error!Value {
        var b: [4]f32 = @splat(0);
        if ((try floats(vm, a, &b)).len < 4) return Value.undef;
        var w = try Work.open(vm, this);
        defer w.close();
        var own = Path{};
        own.add(&w.p.work, w.s.m, .rect, &b) catch return vm.outOfMemory();
        try strokePath(&w, &own.poly);
        return Value.undef;
    }
    pub fn clearRect(vm: *Vm, this: Value, a: []const Value) Error!Value {
        var b: [4]f32 = @splat(0);
        if ((try floats(vm, a, &b)).len < 4) return Value.undef;
        var w = try Work.open(vm, this);
        defer w.close();
        const s = w.s;
        const t = v.Rect.xywh(b[0], b[1], b[2], b[3]).transform(s.m);
        if (s.m.b == 0 and s.m.c == 0 and s.mask == null and whole(t.x0) and whole(t.y0) and whole(t.x1) and whole(t.y1)) {
            const r = s.clip.meet(IRect.around(t)).meet(w.cv.bounds());
            if (!r.empty()) for (@intCast(r.y0)..@intCast(r.y1)) |y| @memset(w.cv.px[y * w.cv.stride + @as(usize, @intCast(r.x0)) * 4 ..][0..@intCast((r.x1 - r.x0) * 4)], 0);
            return Value.undef;
        }
        var own = Path{};
        own.add(&w.p.work, s.m, .rect, &b) catch return vm.outOfMemory();
        var ras = v.Raster.init(try w.edges());
        ras.addPoly(&own.poly, .{});
        var pt = v.Painter{ .canvas = &w.cv, .paint = .{ .solid = .{ 0, 0, 0, 1 } }, .mask = s.mask, .mode = .dst_out };
        ras.fill(.nonzero, s.clip, w.p.text.acc, &pt);
        return Value.undef;
    }
    pub fn save(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const x = try of(vm, this);
        if (x.c.states.n > 5000) return vm.throw(.RangeError, "save() was called too often without restore()", .{});
        const s = x.c.s().*;
        _ = x.c.states.add(&Page.of(vm).mem, s) catch return vm.outOfMemory();
        return Value.undef;
    }
    pub fn restore(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const c = (try of(vm, this)).c;
        if (c.states.n < 2) return Value.undef;
        const m = c.s().mask;
        c.states.n -= 1;
        if (m) |x| if (c.s().mask != m) {
            const n = @as(usize, x.w) * x.h;
            _ = Page.of(vm).pixels.add(&Page.of(vm).mem, x.px[0 .. n + @sizeOf(v.Mask) + 16]) catch {};
        };
        return Value.undef;
    }
    pub fn reset_(vm: *Vm, this: Value, _: []const Value) Error!Value {
        try reset(Page.of(vm), (try of(vm, this)).node);
        return Value.undef;
    }
    pub fn translate(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return turn(vm, this, a, struct {
            fn f(m: Mat, b: [6]f32) Mat {
                return m.mul(Mat.translate(b[0], b[1]));
            }
        }.f);
    }
    pub fn scale(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return turn(vm, this, a, struct {
            fn f(m: Mat, b: [6]f32) Mat {
                return m.mul(Mat.scaling(b[0], b[1]));
            }
        }.f);
    }
    pub fn rotate(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return turn(vm, this, a, struct {
            fn f(m: Mat, b: [6]f32) Mat {
                const c = @cos(b[0]);
                const s = @sin(b[0]);
                return m.mul(.{ .a = c, .b = s, .c = -s, .d = c });
            }
        }.f);
    }
    pub fn transform(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return turn(vm, this, a, struct {
            fn f(m: Mat, b: [6]f32) Mat {
                return m.mul(.{ .a = b[0], .b = b[1], .c = b[2], .d = b[3], .e = b[4], .f = b[5] });
            }
        }.f);
    }
    pub fn setTransform(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const s = (try of(vm, this)).c.s();
        if (arg(a, 0).isObject()) {
            var l: [6]Value = undefined;
            for (&l, [_][]const u8{ "a", "b", "c", "d", "e", "f" }) |*x, k| x.* = try vm.getName(a[0], k);
            s.m = try matOf(vm, &l);
        } else s.m = if (a.len < 6) .{} else try matOf(vm, a);
        return Value.undef;
    }
    pub fn resetTransform(vm: *Vm, this: Value, _: []const Value) Error!Value {
        (try of(vm, this)).c.s().m = .{};
        return Value.undef;
    }
    pub fn setLineDash(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const s = (try of(vm, this)).c.s();
        const f = try floats(vm, a, &s.dash);
        s.n_dash = 0;
        var sum: f32 = 0;
        for (f) |x| {
            if (!(x >= 0) or !std.math.isFinite(x)) return Value.undef;
            sum += x;
        }
        s.n_dash = if (sum > 0) f.len else 0;
        return Value.undef;
    }
    pub fn getLineDash(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const s = (try of(vm, this)).c.s();
        const o = try vm.newArray(4);
        for (0..if (s.n_dash % 2 == 1) s.n_dash * 2 else s.n_dash) |i| try js.object.append(vm, o, Value.num(s.dash[i % s.n_dash]));
        return Value.obj(o);
    }
    pub fn isPointInPath(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return inside(vm, this, a, false);
    }
    pub fn isPointInStroke(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return inside(vm, this, a, true);
    }
    pub fn fillText(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return write(vm, this, a, false);
    }
    pub fn strokeText(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return write(vm, this, a, true);
    }
    pub fn drawImage(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = Node.from(arg(a, 0)) orelse return vm.throw(.TypeError, "Failed to execute 'drawImage' on 'CanvasRenderingContext2D': The provided value is not of a type that can be drawn.", .{});
        const m: *const Media = @ptrCast(@alignCast(n.extra orelse return Value.undef));
        if (m.state == .broken) return vm.throw(.Error, "Failed to execute 'drawImage' on 'CanvasRenderingContext2D': The HTMLImageElement provided is in the 'broken' state.", .{});
        if (m.state != .ready or m.w == 0 or m.h == 0) return Value.undef;
        var b: [8]f32 = undefined;
        const f = try floats(vm, a[1..], &b);
        for (f) |x| if (!std.math.isFinite(x)) return Value.undef;
        // The pixels of a drawing are not its size.
        const kx = @as(f32, @floatFromInt(m.w)) / @max(1, m.nat_w);
        const ky = @as(f32, @floatFromInt(m.h)) / @max(1, m.nat_h);
        var src = boxes.Rect{ .x = 0, .y = 0, .w = m.nat_w, .h = m.nat_h };
        var to: boxes.Rect = undefined;
        switch (f.len) {
            2, 3 => to = .{ .x = f[0], .y = f[1], .w = m.nat_w, .h = m.nat_h },
            4...7 => to = .{ .x = f[0], .y = f[1], .w = f[2], .h = f[3] },
            8 => {
                src = .{ .x = f[0], .y = f[1], .w = f[2], .h = f[3] };
                to = .{ .x = f[4], .y = f[5], .w = f[6], .h = f[7] };
            },
            else => return vm.throw(.TypeError, "Failed to execute 'drawImage' on 'CanvasRenderingContext2D': wrong number of arguments.", .{}),
        }
        if (src.w < 0) src = .{ .x = src.x + src.w, .y = src.y, .w = -src.w, .h = src.h };
        if (src.h < 0) src = .{ .x = src.x, .y = src.y + src.h, .w = src.w, .h = -src.h };
        if (src.w <= 0 or src.h <= 0 or to.w == 0 or to.h == 0) return Value.undef;
        var w = try Work.open(vm, this);
        defer w.close();
        var pic = Pic{ .m = m, .to = to, .src = .{ .x = src.x * kx, .y = src.y * ky, .w = src.w * kx, .h = src.h * ky } };
        var own: Media = undefined;
        if (m == w.m) {
            own = m.*;
            own.px = w.p.work.dupe(m.px) catch return vm.outOfMemory();
            pic.m = &own;
        }
        try draw(&w, &pic, Pic.go);
        return Value.undef;
    }
    pub fn createImageBitmap(_: *Vm, _: Value, _: []const Value) Error!Value {
        return Value.undef;
    }
};
const Pic = struct {
    m: *const Media,
    to: boxes.Rect,
    src: boxes.Rect,
    fn go(q: *Pic, w: *Work, cv: *v.Canvas, reg: paint.Region, a: f32, mode: v.Blend) Error!void {
        const p = &w.p.paint;
        p.m = w.s.m;
        var to = q.to;
        if (to.w < 0) {
            // Mirrored
            p.m = p.m.mul(Mat.translate(2 * to.x, 0)).mul(Mat.scaling(-1, 1));
            to.w = -to.w;
        }
        if (to.h < 0) {
            p.m = p.m.mul(Mat.translate(0, 2 * to.y)).mul(Mat.scaling(1, -1));
            to.h = -to.h;
        }
        defer p.canvas = w.cv;
        if (mode == .normal) {
            p.canvas = cv.*;
            return p.drawMedia(q.m, to, q.src, reg, a, !w.s.smooth) catch w.vm.outOfMemory();
        }
        var l = p.layer(cv.bounds(), cv.*) catch return w.vm.outOfMemory();
        p.canvas = l;
        p.drawMedia(q.m, to, q.src, .{ .r = reg.r }, 1, !w.s.smooth) catch return w.vm.outOfMemory();
        v.composite(cv, &l, a, reg.mask, mode, reg.r);
    }
};
fn whole(x: f32) bool {
    return @abs(x) < 1e6 and @abs(x - @round(x)) < 1e-3;
}
fn turn(vm: *Vm, this: Value, a: []const Value, f: fn (Mat, [6]f32) Mat) Error!Value {
    const s = (try of(vm, this)).c.s();
    var b: [6]f32 = @splat(0);
    for (try floats(vm, a, &b)) |x| if (!std.math.isFinite(x)) return Value.undef;
    s.m = f(s.m, b);
    return Value.undef;
}
fn inside(vm: *Vm, this: Value, a0: []const Value, stroked: bool) Error!Value {
    var w = try Work.open(vm, this);
    defer w.close();
    var own = Path{};
    var rule = v.Rule.nonzero;
    var a = a0;
    var q: *const v.Poly = &w.c.path.poly;
    if (arg(a, 0).isObject()) {
        q = try pathOf(&w, a[0..1], &own, &rule);
        a = a[1..];
    }
    if (arg(a, 2).isString() and arg(a, 2).asStr().chars().is("evenodd")) rule = .even_odd;
    const x: f32 = @floatCast(try vm.toNumber(arg(a, 0)));
    const y: f32 = @floatCast(try vm.toNumber(arg(a, 1)));
    if (!(@abs(x) < 1e6 and @abs(y) < 1e6)) return Value.no;
    var ras = v.Raster.init(try w.edges());
    if (stroked) try outline(&w, q, &ras) else ras.addPoly(q, .{});
    var hit = Hit{};
    // (the point is the middle of the one pixel looked at)
    var k = v.Raster.init(w.p.work.alloc(v.Edge, ras.n) catch return vm.outOfMemory());
    for (ras.edges[0..ras.n]) |e| {
        const s = 8;
        const p0 = Pt{ .x = (e.x0 - x) * s + 1.5, .y = (e.y0 - y) * s + 1.5 };
        const p1 = Pt{ .x = (e.x1 - x) * s + 1.5, .y = (e.y1 - y) * s + 1.5 };
        if (e.w > 0) k.line(p0, p1) else k.line(p1, p0);
    }
    k.fill(rule, .{ .x0 = 1, .y0 = 1, .x1 = 2, .y1 = 2 }, w.p.text.acc, &hit);
    return Value.boolean(hit.cov >= 0.5);
}
pub const Hit = struct {
    cov: f32 = 0,
    x: i32 = 1,
    pub fn span(h: *Hit, _: i32, x0: i32, cov: []const f32) void {
        for (cov, 0..) |c, i| if (x0 + @as(i32, @intCast(i)) == h.x) {
            h.cov = c;
        };
    }
};

// Words

fn lineOf(w: *Work, s: *js.String) Error!*boxes.Box {
    const p = w.p;
    const oom = w.vm;
    const t = js.strings.toUtf8(s.chars(), p.work.alloc(u8, s.len * 3) catch return oom.outOfMemory());
    for (t) |*c| if (css.isSpace(c.*)) {
        c.* = ' ';
    };
    return oneLine(p, t, w.s.style) catch return oom.outOfMemory();
}
/// Words set on one line, for what stands outside of the boxes.
pub fn oneLine(p: *Page, t: []const u8, s: st.Style) Oom!*boxes.Box {
    const two = try p.work.alloc(boxes.Box, 2);
    const style = &(try p.work.alloc(st.Style, 1))[0];
    style.* = s;
    two[0] = .{ .kind = .block, .style = style, .lined = true };
    two[1] = .{ .kind = .text, .style = style, .str = t };
    two[0].append(&two[1]);
    var l = layout.Layout{ .a = &p.work, .text = &p.text, .vw = p.opt.w, .vh = p.opt.h };
    try l.box(&two[0], .{ .w = 1e6 });
    return &two[0];
}
pub fn widthOf(b: *const boxes.Box) f32 {
    const q = b.para orelse return 0;
    return if (q.lines.len == 0) 0 else q.lines[0].w;
}
const Words = struct {
    b: *boxes.Box,
    x: f32,
    y: f32,
    m: Mat,
    stroked: bool,
    source: Source,
    fn go(q: *Words, w: *Work, cv: *v.Canvas, reg: paint.Region, a: f32, mode: v.Blend) Error!void {
        const p = &w.p.paint;
        p.m = q.m;
        defer p.canvas = w.cv;
        const st_ = @constCast(q.b.style);
        if (q.source == .paint and q.source.paint == .solid and mode == .normal) {
            p.canvas = cv.*;
            var c = if (q.stroked) w.s.stroke_c else w.s.fill_c;
            c[3] *= a;
            st_.text_stroke_c = c;
            p.oneLine(q.b, q.x, q.y, c, reg, null, q.stroked);
            return;
        }
        // The letters cut the fill out.
        const m = p.newMask(cv.bounds()) catch return w.vm.outOfMemory();
        if (q.stroked) {
            const l = p.layer(cv.bounds(), cv.*) catch return w.vm.outOfMemory();
            p.canvas = l;
            st_.text_stroke_c = st.black;
            p.oneLine(q.b, q.x, q.y, st.black, .{ .r = reg.r }, null, true);
            for (0..@as(usize, cv.w) * cv.h) |i| m.px[i] = l.px[i * 4 + 3];
        } else p.oneLine(q.b, q.x, q.y, st.black, .{ .r = reg.r }, m, false);
        if (reg.mask) |o| paint.Paint.meetMask(m, o, reg.r);
        var e: [4]v.Edge = undefined;
        var ras = v.Raster.init(&e);
        const h: f32 = @floatFromInt(cv.h);
        ras.line(.{ .x = 0, .y = 0 }, .{ .x = 0, .y = h });
        ras.line(.{ .x = @floatFromInt(cv.w), .y = h }, .{ .x = @floatFromInt(cv.w), .y = 0 });
        var s = Shape{ .ras = &ras, .rule = .nonzero, .source = q.source };
        try s.go(w, cv, .{ .r = reg.r, .mask = m }, a, mode);
    }
};
fn write(vm: *Vm, this: Value, a: []const Value, stroked: bool) Error!Value {
    const str = try js.strings.flat(vm, try vm.toFlat(arg(a, 0)));
    var x: f32 = @floatCast(try vm.toNumber(arg(a, 1)));
    var y: f32 = @floatCast(try vm.toNumber(arg(a, 2)));
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or str.len == 0) return Value.undef;
    var w = try Work.open(vm, this);
    defer w.close();
    const s = w.s;
    const b = try lineOf(&w, str);
    var wide = widthOf(b);
    var m = s.m;
    if (a.len > 3 and !a[3].isUndef()) {
        const most: f32 = @floatCast(try vm.toNumber(a[3]));
        if (!(most > 0)) return Value.undef;
        if (wide > most) {
            m = m.mul(Mat.translate(x, 0)).mul(Mat.scaling(most / wide, 1)).mul(Mat.translate(-x, 0));
            _ = &wide;
        }
    }
    x -= switch (s.side) {
        .left => 0,
        .right => wide,
        .center => wide / 2,
        .start => if (s.style.rtl) wide else 0,
        .end => if (s.style.rtl) 0 else wide,
    };
    y += raise(&w);
    if (stroked) @constCast(b.style).text_stroke_w = s.width;
    var q = Words{ .b = b, .x = x, .y = y, .m = m, .stroked = stroked, .source = try sourceOf(&w, if (stroked) s.stroke else s.fill, if (stroked) s.stroke_c else s.fill_c) orelse return Value.undef };
    try draw(&w, &q, Words.go);
    return Value.undef;
}
/// From the line a script means to the one that letters stand on.
fn raise(w: *Work) f32 {
    const m = w.p.text.metrics(&w.s.style);
    return switch (w.s.base) {
        .alphabetic => 0,
        .top => m.ascent,
        .hanging => m.ascent * 0.8,
        .middle => (m.ascent - m.descent) / 2,
        .ideographic, .bottom => -m.descent,
    };
}
/// Width, height above and below, to the left and right, and of the font.
pub fn measure(vm: *Vm, _: Value, a: []const Value) Error!Value {
    var w = try Work.open(vm, arg(a, 0));
    defer w.close();
    const s = w.s;
    const b = try lineOf(&w, try js.strings.flat(vm, try vm.toFlat(arg(a, 1))));
    const wide = widthOf(b);
    // The ink, by drawing it
    var up: f32 = 0;
    var down: f32 = 0;
    var left: f32 = 0;
    var right: f32 = wide;
    var ras = v.Raster.init(w.p.text.edges);
    if (b.para) |q| if (q.lines.len > 0) {
        const ln = &q.lines[0];
        for (q.frags[ln.frag..][0..ln.n]) |f| {
            var x = f.x;
            for (0..f.to - f.from) |k| {
                const i = if (f.rtl) f.to - 1 - k else f.from + k;
                for (q.glyphs[q.chars[i].g..][0..q.chars[i].n]) |g| if (w.p.text.drawn(g)) {
                    const x0 = x + g.x + s.style.size * emoji.left;
                    const y0 = g.y - s.style.size * emoji.above;
                    const e = s.style.size * emoji.tall;
                    ras.line(.{ .x = x0, .y = y0 }, .{ .x = x0, .y = y0 + e });
                    ras.line(.{ .x = x0 + e, .y = y0 + e }, .{ .x = x0 + e, .y = y0 });
                } else w.p.text.outline(&ras, g.face, g.id, s.style.size, false, Mat.translate(x + g.x, g.y));
                x += q.adv(ln, i);
            }
        }
        if (ras.n > 0) {
            up = -ras.by0;
            down = ras.by1;
            left = -ras.bx0;
            right = ras.bx1;
        }
    };
    const shift = switch (s.side) {
        .left => 0,
        .right => wide,
        .center => wide / 2,
        .start => if (s.style.rtl) wide else 0,
        .end => if (s.style.rtl) 0 else wide,
    };
    const lift = raise(&w);
    const m = w.p.text.metrics(&s.style);
    const o = try vm.newArray(7);
    for ([_]f32{ wide, up - lift, down + lift, left + shift, right - shift, m.ascent - lift, m.descent + lift }) |x| try js.object.append(vm, o, Value.num(x));
    return Value.obj(o);
}

// ── What the context remembers ──────────────────────────────────────────────

const Prop = enum { fillStyle, strokeStyle, lineWidth, lineCap, lineJoin, miterLimit, lineDashOffset, globalAlpha, globalCompositeOperation, shadowColor, shadowBlur, shadowOffsetX, shadowOffsetY, font, textAlign, textBaseline, direction, imageSmoothingEnabled, imageSmoothingQuality, filter, letterSpacing, wordSpacing, fontKerning };
fn kebab(vm: *Vm, name: []const u8) Error!Value {
    var b: [40]u8 = undefined;
    @memcpy(b[0..name.len], name);
    for (b[0..name.len]) |*c| if (c.* == '_') {
        c.* = '-';
    };
    return vm.key(b[0..name.len]);
}
fn read(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const which: Prop = @enumFromInt(vm.callee.d.native.magic);
    const s = (try of(vm, this)).c.s();
    return switch (which) {
        .fillStyle => if (s.fill.isObject()) s.fill else colorText(vm, s.fill_c),
        .strokeStyle => if (s.stroke.isObject()) s.stroke else colorText(vm, s.stroke_c),
        .shadowColor => colorText(vm, s.shadow),
        .lineWidth => Value.num(s.width),
        .lineCap => vm.key(@tagName(s.cap)),
        .lineJoin => vm.key(@tagName(s.join)),
        .miterLimit => Value.num(s.miter),
        .lineDashOffset => Value.num(s.dash_at),
        .globalAlpha => Value.num(@round(@as(f64, s.alpha) * 1e6) / 1e6),
        .globalCompositeOperation => kebab(vm, @tagName(s.op)),
        .shadowBlur => Value.num(s.blur),
        .shadowOffsetX => Value.num(s.sx),
        .shadowOffsetY => Value.num(s.sy),
        .font => s.font,
        .textAlign => vm.key(@tagName(s.side)),
        .textBaseline => vm.key(@tagName(s.base)),
        .direction => vm.key(if (s.style.rtl) "rtl" else "ltr"),
        .imageSmoothingEnabled => Value.boolean(s.smooth),
        .imageSmoothingQuality => vm.key("low"),
        .filter => s.filter,
        .letterSpacing => vm.str(blk: {
            var b: [30]u8 = undefined;
            break :blk std.fmt.bufPrint(&b, "{d}px", .{s.style.letter_space}) catch "0px";
        }),
        .wordSpacing => vm.key("0px"),
        .fontKerning => vm.key("auto"),
    };
}
fn colorText(vm: *Vm, c: st.Color) Error!Value {
    var b: [60]u8 = undefined;
    const q: @Vector(3, u8) = @intFromFloat(@round(std.math.clamp(@Vector(3, f32){ c[0], c[1], c[2] }, @as(@Vector(3, f32), @splat(0)), @as(@Vector(3, f32), @splat(1))) * @as(@Vector(3, f32), @splat(255))));
    if (c[3] >= 1) return vm.str(std.fmt.bufPrint(&b, "#{x:0>2}{x:0>2}{x:0>2}", .{ q[0], q[1], q[2] }) catch "");
    return vm.str(std.fmt.bufPrint(&b, "rgba({d}, {d}, {d}, {d})", .{ q[0], q[1], q[2], @round(c[3] * 1000) / 1000 }) catch "");
}
fn put(vm: *Vm, this: Value, a: []const Value) Error!Value {
    const which: Prop = @enumFromInt(vm.callee.d.native.magic);
    const x = arg(a, 0);
    const s = (try of(vm, this)).c.s();
    const p = Page.of(vm);
    switch (which) {
        .fillStyle, .strokeStyle => {
            const stroke = which == .strokeStyle;
            if (x.isObject()) {
                if (stroke) s.stroke = x else s.fill = x;
            } else if (try colorOf(vm, x)) |c| {
                if (stroke) {
                    s.stroke = Value.nil;
                    s.stroke_c = c;
                } else {
                    s.fill = Value.nil;
                    s.fill_c = c;
                }
            }
        },
        .shadowColor => if (try colorOf(vm, x)) |c| {
            s.shadow = c;
        },
        .lineWidth, .miterLimit, .lineDashOffset, .globalAlpha, .shadowBlur, .shadowOffsetX, .shadowOffsetY => {
            const n: f32 = @floatCast(try vm.toNumber(x));
            if (!std.math.isFinite(n)) return Value.undef;
            switch (which) {
                .lineWidth => if (n > 0) {
                    s.width = n;
                },
                .miterLimit => if (n > 0) {
                    s.miter = n;
                },
                .lineDashOffset => s.dash_at = n,
                .globalAlpha => if (n >= 0 and n <= 1) {
                    s.alpha = n;
                },
                .shadowBlur => if (n >= 0) {
                    s.blur = n;
                },
                .shadowOffsetX => s.sx = n,
                else => s.sy = n,
            }
        },
        .lineCap => named(vm, v.Cap, x, &s.cap) catch {},
        .lineJoin => named(vm, v.Join, x, &s.join) catch {},
        .globalCompositeOperation => {
            const old = s.op;
            named(vm, Op, x, &s.op) catch {
                s.op = old;
            };
        },
        .textAlign => named(vm, Side, x, &s.side) catch {},
        .textBaseline => named(vm, Base, x, &s.base) catch {},
        .direction => {
            const c = (try vm.toFlat(x)).chars();
            if (c.is("rtl")) s.style.rtl = true else if (c.is("ltr")) s.style.rtl = false;
        },
        .imageSmoothingEnabled => s.smooth = x.truthy(),
        .imageSmoothingQuality, .wordSpacing, .fontKerning => {},
        .filter => {
            const c = (try vm.toFlat(x)).chars();
            var b: [600]u8 = undefined;
            if (c.len() > 200) return Value.undef;
            var q = st.Ctx{ .a = &p.work, .em = s.style.size, .rem = 16, .vw = p.opt.w, .vh = p.opt.h, .parent = &s.style };
            const l = (st.filters(css.trim(js.strings.toUtf8(c, &b)), &q) catch return vm.outOfMemory()) orelse return Value.undef;
            if (l.len > s.filters.len) return Value.undef;
            @memcpy(s.filters[0..l.len], l);
            s.n_filters = l.len;
            s.filter = Value.str(try js.strings.flat(vm, try vm.toFlat(x)));
        },
        .letterSpacing => {
            var b: [100]u8 = undefined;
            const c = try js.strings.flat(vm, try vm.toFlat(x));
            if (c.len < 30) if (js.strings.decimalPrefix(js.strings.toUtf8(c.chars(), &b))) |n| {
                s.style.letter_space = @floatCast(n.x);
            };
        },
        .font => {
            const c = try js.strings.flat(vm, try vm.toFlat(x));
            if (s.font.isString() and s.font.asStr().chars().eql(c.chars())) return Value.undef;
            if (c.len > 500) return Value.undef;
            const mark = p.work.used;
            defer p.work.used = mark;
            const t = js.strings.toUtf8(c.chars(), p.work.alloc(u8, c.len * 3) catch return vm.outOfMemory());
            var k = s.style;
            var q = st.Ctx{ .a = &p.work, .vw = p.opt.w, .vh = p.opt.h, .parent = &.{ .size = 10 }, .em = 10 };
            k.weight = 400;
            k.italic = false;
            if (!(st.apply(&k, .font, t, &q) catch return vm.outOfMemory())) return Value.undef;
            // Names of families are few and kept.
            k.family = p.keepName(k.family) catch return vm.outOfMemory();
            s.style.weight = k.weight;
            s.style.italic = k.italic;
            s.style.size = k.size;
            s.style.family = k.family;
            s.font = Value.str(c);
        },
    }
    return Value.undef;
}
fn named(vm: *Vm, comptime E: type, x: Value, to: *E) error{ Throw, Stop, Unknown }!void {
    const c = (try vm.toFlat(x)).chars();
    if (c.len() > 30) return error.Unknown;
    var b: [100]u8 = undefined;
    const t = js.strings.toUtf8(c, &b);
    for (t) |*y| if (y.* == '-') {
        y.* = '_';
    };
    to.* = std.meta.stringToEnum(E, t) orelse return error.Unknown;
}

pub fn install(vm: *Vm, o: *Object) Error!void {
    inline for (@typeInfo(Draw).@"struct".decl_names) |name| try vm.method(o, if (comptime std.mem.eql(u8, name, "reset_")) "reset" else name, @field(Draw, name), 0);
    inline for (@typeInfo(Path.Cmd).@"enum".field_names, 0..) |name, i| {
        const f = try vm.native(name, command, 0);
        f.d.native.magic = i;
        try vm.setHidden(o, name, Value.obj(f));
    }
    inline for (@typeInfo(Prop).@"enum".field_names, 0..) |name, i| {
        const g = try vm.native(name, read, 0);
        const s = try vm.native(name, put, 1);
        g.d.native.magic = i;
        s.d.native.magic = i;
        try js.object.set(vm, o, try vm.key(name), try js.object.pair(vm, Value.obj(g), Value.obj(s)), .{ .accessor = true, .enumerable = true });
    }
}

// ── Pixels in and out ───────────────────────────────────────────────────────

fn ints(vm: *Vm, a: []const Value, comptime n: usize) Error![n]i32 {
    var o: [n]i32 = undefined;
    for (&o, 0..) |*x, i| x.* = @intFromFloat(std.math.clamp(try vm.toInteger(arg(a, i)), -1e6, 1e6));
    return o;
}
pub fn pixels(vm: *Vm, _: Value, a: []const Value) Error!Value {
    var w = try Work.open(vm, arg(a, 0));
    defer w.close();
    const b = try ints(vm, a[1..], 4);
    const x0 = @min(b[0], b[0] + b[2]);
    const y0 = @min(b[1], b[1] + b[3]);
    const iw: usize = @abs(b[2]);
    const ih: usize = @abs(b[3]);
    if (iw == 0 or ih == 0) return vm.throw(.RangeError, "Failed to execute 'getImageData' on 'CanvasRenderingContext2D': The source width or height is 0.", .{});
    if (iw * ih > 1 << 27) return vm.throw(.RangeError, "Out of memory at ImageData creation", .{});
    const o = try js.typed.new(vm, .u8c, iw * ih * 4);
    const to = js.object.typedBytes(o);
    @memset(to, 0);
    for (0..ih) |y| {
        const sy = y0 + @as(i32, @intCast(y));
        if (sy < 0 or sy >= w.m.h) continue;
        for (0..iw) |x| {
            const sx = x0 + @as(i32, @intCast(x));
            if (sx < 0 or sx >= w.m.w) continue;
            to[(y * iw + x) * 4 ..][0..4].* = straight(w.m.px[(@as(usize, @intCast(sy)) * w.m.w + @as(usize, @intCast(sx))) * 4 ..][0..4].*);
        }
    }
    return Value.obj(o);
}
/// Premultiplied blue first to straight red first.
fn straight(p: [4]u8) [4]u8 {
    const a: u32 = p[3];
    if (a == 0) return .{ 0, 0, 0, 0 };
    if (a == 255) return .{ p[2], p[1], p[0], 255 };
    const f = struct {
        fn f(x: u32, k: u32) u8 {
            return @intCast(@min(255, (x * 255 + k / 2) / k));
        }
    }.f;
    return .{ f(p[2], a), f(p[1], a), f(p[0], a), p[3] };
}
pub fn putPixels(vm: *Vm, _: Value, a: []const Value) Error!Value {
    var w = try Work.open(vm, arg(a, 0));
    defer w.close();
    const t = arg(a, 1).as(.typed) orelse return Value.undef;
    const b = try ints(vm, a[2..], 8);
    const from = js.object.typedBytes(t);
    if (b[0] <= 0 or b[1] <= 0 or from.len < @as(usize, @intCast(b[0])) * @as(usize, @intCast(b[1])) * 4) return Value.undef;
    const x0 = @max(0, @min(b[4], b[4] + b[6]));
    const y0 = @max(0, @min(b[5], b[5] + b[7]));
    const x1 = @min(b[0], @max(b[4], b[4] + b[6]));
    const y1 = @min(b[1], @max(b[5], b[5] + b[7]));
    var y = y0;
    while (y < y1) : (y += 1) {
        const ty = y + b[3];
        if (ty < 0 or ty >= w.m.h) continue;
        var x = x0;
        while (x < x1) : (x += 1) {
            const tx = x + b[2];
            if (tx < 0 or tx >= w.m.w) continue;
            const s = from[@as(usize, @intCast(y * b[0] + x)) * 4 ..][0..4].*;
            w.m.px[(@as(usize, @intCast(ty)) * w.m.w + @as(usize, @intCast(tx))) * 4 ..][0..4].* = .{ paint.mul8(s[2], s[3]), paint.mul8(s[1], s[3]), paint.mul8(s[0], s[3]), s[3] };
        }
    }
    return Value.undef;
}
pub fn matrix(vm: *Vm, _: Value, a: []const Value) Error!Value {
    const m = (try of(vm, arg(a, 0))).c.s().m;
    const o = try vm.newArray(6);
    for ([_]f32{ m.a, m.b, m.c, m.d, m.e, m.f }) |x| try js.object.append(vm, o, Value.num(x));
    return Value.obj(o);
}
pub fn toPng(vm: *Vm, n: *Node) Error!Value {
    const p = Page.of(vm);
    const mark = p.work.used;
    defer p.work.used = mark;
    if (n.extra == null) {
        _ = try mediaOf(p, n);
        try reset(p, n);
    }
    const m = try mediaOf(p, n);
    const k = @as(usize, m.w) * m.h;
    if (k == 0) return Value.obj(try js.typed.new(vm, .u8, 0));
    const px = p.work.alloc(u8, k * 4) catch return vm.outOfMemory();
    for (0..k) |i| px[i * 4 ..][0..4].* = straight(m.px[i * 4 ..][0..4].*);
    const out = p.work.alloc(u8, png.maxSize(m.w, m.h)) catch return vm.outOfMemory();
    const len = png.encodeRGBA(px, m.w, m.h, out) catch return vm.throw(.Error, "The canvas cannot be written as a picture", .{});
    const o = try js.typed.new(vm, .u8, len);
    @memcpy(js.object.typedBytes(o), out[0..len]);
    return Value.obj(o);
}
